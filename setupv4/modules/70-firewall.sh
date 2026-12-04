#!/bin/bash
# ==============================================================================
# Modul: firewall
# ==============================================================================
# Konfiguriert und aktiviert die Firewall des Systems (ufw oder firewalld) und
# öffnet nur die Ports, die für die gewählte Rolle wirklich nötig sind.
#
# Der SSH-Port wird zuerst freigegeben und danach - falls er nicht 22 ist - der
# Standard-Port 22 ausdrücklich blockiert.
#
# WICHTIG - der SSH-Port kommt NICHT blind aus der Config:
# Maßgeblich ist der Port, auf dem der SSH-Daemon tatsächlich läuft:
#
#   1. der laufende Daemon (ss -tlnp)
#   2. die wirksame Daemon-Konfiguration (sshd -T, sonst sshd_config inkl. der
#      Drop-ins unter sshd_config.d)
#   3. der Wert aus der Setup-Config - der gilt nur als Vorschlag
#   4. 22
#
# Grund: Ubuntu/Debian legen "Include /etc/ssh/sshd_config.d/*.conf" an den
# Anfang der sshd_config. Laut sshd_config(5) gilt "the first obtained value
# will be used" - das Drop-in gewinnt also gegen die Hauptdatei. Eine Firewall,
# die den Config-Port öffnet und 22 blockiert, kappt bei einem Drop-in-Port
# den einzigen SSH-Zugang. Deshalb wird 22 nur blockiert, wenn nachweislich ein
# anderer SSH-Port läuft.
#
# Config:
#   FIREWALL_OPEN_WEB_PORTS  - 80/tcp und 443/tcp öffnen (Default true)
#   FIREWALL_HOSTS_PANGOLIN  - 51820/udp und 21820/udp öffnen (Default false)
#   FIREWALL_HOSTS_KOMODO    - 8120/tcp öffnen (Default false)
#   FIREWALL_EXTRA_PORTS     - weitere Ports, z. B. "51820/udp,21820/udp"
#   SSH_PORT                 - freizugebender SSH-Port (leer = aus sshd ermitteln)
# ==============================================================================

MODULE_ID="firewall"
MODULE_NAME="Firewall"
MODULE_DESC="Firewall (ufw/firewalld) konfigurieren und aktivieren"
MODULE_ORDER=70
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("sicherheit" "netzwerk")

# Konfigurationsdatei von ufw. Überschreibbar, damit die Tests die
# IPv6-Logik prüfen können, ohne /etc/default/ufw anzufassen.
FW_UFW_DEFAULTS="${FW_UFW_DEFAULTS:-/etc/default/ufw}"

# Die Ports, auf denen der SSH-Daemon tatsächlich lauscht. Wird von
# fw_detect_ssh_ports gefüllt.
FW_SSH_PORTS=()

# 1 = die Ports konnten ermittelt werden, 0 = nur der Notfallwert 22.
FW_SSH_PORTS_KNOWN=0

# ---------------------------------------------------------------------------
# SSH-Port ermitteln
# ---------------------------------------------------------------------------

# Die Hauptkonfiguration des SSH-Daemons.
fw_ssh_config_main() {
    echo "${SSH_CONFIG:-/etc/ssh/sshd_config}"
}

# Die Dateien, die der SSH-Daemon liest - in der Reihenfolge, in der er sie
# liest.
#
# Wichtig: ein "Include" am Anfang der sshd_config bedeutet, dass die
# Drop-ins VOR der Hauptdatei gelesen werden. Laut sshd_config(5) gilt "the
# first obtained value will be used" - die Drop-ins gewinnen also.
fw_ssh_config_files() {
    local main pattern file

    main="$(fw_ssh_config_main)"
    [ -f "$main" ] || return 0

    while IFS= read -r pattern; do
        pattern="$(echo "$pattern" | xargs)"
        [ -z "$pattern" ] && continue
        # Der Include ist ein Glob - er wird hier aufgelöst. shellcheck disable=SC2086
        for file in $pattern; do
            [ -f "$file" ] && echo "$file"
        done
    done < <(grep -iE '^[[:space:]]*Include[[:space:]]+' "$main" 2>/dev/null \
        | sed -E 's/^[[:space:]]*[Ii]nclude[[:space:]]+//')

    echo "$main"
}

# Der Port aus der sshd-Konfiguration. Der erste gefundene Wert gewinnt -
# genau wie beim Daemon.
#
# Die Direktive darf eingerückt sein ("  Port 2222") - das alte Muster
# "^Port[[:space:]]+" hat solche Zeilen nicht gefunden und ist deshalb auf
# den Standard-Port 22 zurückgefallen.
fw_ssh_config_port() {
    local file port

    while IFS= read -r file; do
        [ -f "$file" ] || continue
        port="$(grep -iE '^[[:space:]]*Port[[:space:]]+[0-9]+' "$file" 2>/dev/null \
            | head -n1 | awk '{print $2}')"
        if [ -n "$port" ]; then
            echo "$port"
            return 0
        fi
    done < <(fw_ssh_config_files)

    return 0
}

# Der Port aus der wirksamen Konfiguration des Daemons ("sshd -T"). Das ist
# die beste Quelle, weil der Daemon dort Include und Defaults bereits
# aufgelöst hat.
fw_sshd_effective_port() {
    command -v sshd >/dev/null 2>&1 || return 0
    sshd -T 2>/dev/null | awk 'tolower($1) == "port" {print $2; exit}'
}

# Die Ports, auf denen der SSH-Daemon wirklich lauscht (ss -tlnp).
#
# Das ist der wichtigste Nachweis: nur ein wirklich laufender SSH-Port darf
# die Firewall-Regel bestimmen - sonst wird der Zugang abgeschnitten.
fw_ssh_listen_ports() {
    local line port

    command -v ss >/dev/null 2>&1 || return 0

    while IFS= read -r line; do
        case "$line" in *sshd*) ;; *) continue ;; esac
        # Lokale Adresse: "0.0.0.0:22" bzw. "[::]:22"
        port="$(echo "$line" | awk '{print $4}')"
        port="${port##*:}"
        port="${port%]}"
        case "$port" in
            ''|*[!0-9]*) continue ;;
        esac
        echo "$port"
    done < <(ss -tlnp 2>/dev/null)
}

# Ermittelt die SSH-Ports und legt sie in FW_SSH_PORTS ab.
#
# Reihenfolge: laufender Daemon -> wirksame Daemon-Konfiguration ->
# Konfigurationsdatei. Der Wert aus der Setup-Config ist nur ein Vorschlag
# und wird deshalb NICHT als Port verwendet - er kann vom laufenden Daemon
# abweichen (Drop-in, Modul 60 nicht gelaufen).
fw_detect_ssh_ports() {
    local p

    FW_SSH_PORTS=()
    FW_SSH_PORTS_KNOWN=0

    while IFS= read -r p; do
        [ -n "$p" ] && FW_SSH_PORTS+=("$p")
    done < <(fw_ssh_listen_ports | sort -u)

    if [ ${#FW_SSH_PORTS[@]} -eq 0 ]; then
        p="$(fw_sshd_effective_port)"
        [ -n "$p" ] && FW_SSH_PORTS+=("$p")
    fi

    if [ ${#FW_SSH_PORTS[@]} -eq 0 ]; then
        p="$(fw_ssh_config_port)"
        [ -n "$p" ] && FW_SSH_PORTS+=("$p")
    fi

    # Doppelte entfernen
    if [ ${#FW_SSH_PORTS[@]} -gt 0 ]; then
        local -a unique=()
        local seen=""
        for p in "${FW_SSH_PORTS[@]}"; do
            case ",$seen," in
                *",$p,"*) continue ;;
            esac
            seen="${seen:+$seen,}$p"
            unique+=("$p")
        done
        FW_SSH_PORTS=("${unique[@]}")
    fi

    if [ ${#FW_SSH_PORTS[@]} -gt 0 ]; then
        FW_SSH_PORTS_KNOWN=1
    else
        # Nichts ermittelbar - 22 als Notfallwert. In diesem Fall wird 22
        # aber NICHT blockiert: ohne Nachweis darf kein Port gesperrt werden.
        FW_SSH_PORTS=(22)
        FW_SSH_PORTS_KNOWN=0
    fi
}

# Die SSH-Ports als kurze Liste für Status- und Fehlermeldungen.
fw_ssh_ports_summary() {
    local p result=""

    for p in ${FW_SSH_PORTS[@]+"${FW_SSH_PORTS[@]}"}; do
        result="${result}${result:+,}${p}"
    done

    echo "${result:-22}"
}

# Weicht der Config-Wert vom ermittelten Port ab?
# Rückgabe: 0 = Abweichung, 1 = keine Abweichung.
fw_ssh_port_mismatch() {
    local configured="$1" p

    [ -n "$configured" ] || return 1

    for p in ${FW_SSH_PORTS[@]+"${FW_SSH_PORTS[@]}"}; do
        [ "$p" = "$configured" ] && return 1
    done

    return 0
}

# ---------------------------------------------------------------------------
# Ports aus der Config
# ---------------------------------------------------------------------------

# Prüft einen Eintrag aus FIREWALL_EXTRA_PORTS.
#
# Erlaubt sind "port", "port/proto" und "port-port/proto". Alles andere wird
# abgewiesen: der Wert landet in einer Firewall-Regel - eine fehlerhafte
# Angabe erzeugt entweder eine kaputte Regel oder schlimmeres.
fw_validate_extra_port() {
    local entry="$1" proto=""

    case "$entry" in
        */*) proto="${entry##*/}"; entry="${entry%%/*}" ;;
    esac

    case "$(echo "$proto" | tr '[:upper:]' '[:lower:]')" in
        ''|tcp|udp) ;;
        *) return 1 ;;
    esac

    [[ "$entry" =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]] || return 1
    return 0
}

# Wandelt "51820/udp,21820/udp" in eine Liste von Port/Proto-Paaren.
# Ohne Angabe des Protokolls wird tcp angenommen - genau so, wie die
# Firewall-Regel später entsteht.
fw_extra_ports_list() {
    local spec entry

    spec="$(config_get FIREWALL_EXTRA_PORTS)"
    [ -n "$spec" ] || return 0

    for entry in ${spec//,/ }; do
        entry="$(echo "$entry" | xargs)"
        [ -z "$entry" ] && continue
        case "$entry" in
            */*) echo "$entry" ;;
            *)   echo "${entry}/tcp" ;;
        esac
    done
}

# Prüft alle Zusatzports. Bei einem ungültigen Eintrag wird gemeldet und
# abgebrochen - der Eintrag würde sonst ungeprüft in den Firewall-Befehl.
fw_check_extra_ports() {
    local spec entry errors=0

    spec="$(config_get FIREWALL_EXTRA_PORTS)"
    [ -n "$spec" ] || return 0

    for entry in ${spec//,/ }; do
        entry="$(echo "$entry" | xargs)"
        [ -z "$entry" ] && continue
        if ! fw_validate_extra_port "$entry"; then
            error "FIREWALL_EXTRA_PORTS enthält einen ungültigen Eintrag: '$entry'"
            info "     Erlaubt sind: port, port/proto und port-port/proto (z. B. 8080, 51820/udp, 8000-8010/tcp)"
            errors=$((errors + 1))
        fi
    done

    return $errors
}

# Das externe Interface des Hosts (für die firewalld-Zone).
fw_default_interface() {
    local detected=""

    if command -v ip >/dev/null 2>&1; then
        detected="$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"
        [ -z "$detected" ] && detected="$(ip route show default 2>/dev/null | awk '/^default/ {for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"
    fi

    [ -n "$detected" ] || return 1
    echo "$detected"
}

# Die Firewall-Zone, in der das externe Interface liegt.
#
# Ohne diese Angabe landen die Regeln nur in der Default-Zone. Ist das
# Interface einer anderen Zone zugeordnet, greifen sie dort nicht.
fw_firewalld_zone() {
    local iface="$1" zone=""

    command -v firewall-cmd >/dev/null 2>&1 || return 1

    zone="$(firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null || true)"
    if [ -z "$zone" ]; then
        zone="$(firewall-cmd --get-default-zone 2>/dev/null || true)"
    fi

    [ -n "$zone" ] || return 1
    echo "$zone"
}

# ---------------------------------------------------------------------------
# Fail2Ban
# ---------------------------------------------------------------------------

# Nach jedem "ufw enable" und "ufw reload" muss Fail2Ban neu gestartet
# werden: ufw schreibt die Filter-Tabelle per iptables-restore neu - die von
# Fail2Ban erzeugten Ketten verschwinden dabei und werden nicht neu angelegt.
# Fail2Ban-Doku: "after every ufw enable, ufw disable or ufw reload:
# systemctl restart fail2ban".
fw_restart_fail2ban() {
    if ! is_package_installed "fail2ban" "fail2ban-server"; then
        debug "Fail2Ban ist nicht installiert - kein Neustart nötig."
        return 0
    fi

    info "Starte Fail2Ban neu (ufw hat die Filter-Tabelle neu geschrieben)..."
    if ! manage_service restart fail2ban; then
        warning "Fail2Ban konnte nicht neu gestartet werden."
        warning "Die Fail2Ban-Ketten fehlen, bis der Dienst neu gestartet wird."
        return 1
    fi

    return 0
}

# ---------------------------------------------------------------------------
# ufw
# ---------------------------------------------------------------------------

fw_configure_ufw() {
    local entry port
    local -a ssh_ports=()

    if ! command -v ufw >/dev/null 2>&1; then
        info "Installiere 'ufw' Paket..."
        install_package "ufw" || return 1
    fi

    info "Konfiguriere UFW-Firewall"

    # Ungültige Zusatzports werden abgewiesen, bevor eine Regel entsteht.
    if ! fw_check_extra_ports; then
        error "Firewall-Konfiguration abgebrochen - die Zusatzports sind ungültig."
        return 1
    fi

    # IPv6-Unterstützung in UFW aktivieren
    if [ -f "$FW_UFW_DEFAULTS" ]; then
        create_backup "$FW_UFW_DEFAULTS"
        if ! run_eval "sed -i 's/IPV6=no/IPV6=yes/' \"$FW_UFW_DEFAULTS\""; then
            error "IPv6-Unterstützung in '$FW_UFW_DEFAULTS' konnte nicht aktiviert werden."
            return 1
        fi
        info "IPv6-Unterstützung in UFW aktiviert."
    else
        info "Keine ufw-Defaults unter '$FW_UFW_DEFAULTS' - die IPv6-Einstellung bleibt unverändert."
    fi

    # --- Die SSH-Ports freigeben ---
    # Der übergebene Wert ist nur ein Vorschlag - maßgeblich ist der Port,
    # auf dem der SSH-Daemon tatsächlich läuft.
    fw_detect_ssh_ports
    ssh_ports=(${FW_SSH_PORTS[@]+"${FW_SSH_PORTS[@]}"})

    if ! run_eval "ufw default deny incoming"; then
        error "ufw default deny incoming fehlgeschlagen."
        return 1
    fi
    if ! run_eval "ufw default allow outgoing"; then
        error "ufw default allow outgoing fehlgeschlagen."
        return 1
    fi

    for port in "${ssh_ports[@]}"; do
        if ! run_eval "ufw allow ${port}/tcp"; then
            error "SSH-Port ${port}/tcp konnte nicht freigegeben werden."
            return 1
        fi
    done

    # 22 nur blockieren, wenn nachweislich ein anderer SSH-Port läuft.
    # Ohne Nachweis (FW_SSH_PORTS_KNOWN=0) wird nichts gesperrt - ein
    # versehentlich gesperrter SSH-Port ist der teuerste Fehler hier.
    if [ "$FW_SSH_PORTS_KNOWN" = "1" ]; then
        local block22=1
        for port in "${ssh_ports[@]}"; do
            [ "$port" = "22" ] && block22=0
        done
        if [ "$block22" = "1" ]; then
            # Standard-SSH explizit blockieren, falls der SSH-Port nicht 22 ist
            if ! run_eval "ufw deny 22/tcp"; then
                error "Port 22/tcp konnte nicht blockiert werden."
                return 1
            fi
        fi
    else
        warning "Der SSH-Port konnte nicht ermittelt werden - Port 22 wird vorsichtshalber NICHT blockiert."
    fi

    # Konditionale Regeln
    if config_bool FIREWALL_OPEN_WEB_PORTS; then
        run_eval "ufw allow 80/tcp" || return 1
        run_eval "ufw allow 443/tcp" || return 1
        info "Firewall: HTTP (80) und HTTPS (443) freigegeben."
    fi

    if config_bool FIREWALL_HOSTS_PANGOLIN; then
        run_eval "ufw allow 51820/udp" || return 1   # Pangolin VPN
        run_eval "ufw allow 21820/udp" || return 1   # Pangolin zusätzlich
        info "Firewall: Pangolin (51820/udp, 21820/udp) freigegeben."
    fi

    if config_bool FIREWALL_HOSTS_KOMODO; then
        run_eval "ufw allow 8120/tcp" || return 1    # Komodo
        info "Firewall: Komodo (8120/tcp) freigegeben."
    fi

    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        # ufw erwartet Bereiche als "8000:8010".
        local ufw_entry="${entry/-/:}"
        run_eval "ufw allow ${ufw_entry}" || return 1
    done < <(fw_extra_ports_list)
    if [ -n "$(config_get FIREWALL_EXTRA_PORTS)" ]; then
        info "Firewall: Zusatzports freigegeben ($(config_get FIREWALL_EXTRA_PORTS))."
    fi

    # --- Firewall aktivieren ---
    # Das Aktivieren muss VOR dem Reload passieren: "ufw --force reload"
    # meldet bei einer noch nicht aktiven Firewall "Firewall not enabled
    # (skipping reload)" und tut nichts. Wer zuerst neu anwendet und danach
    # aktiviert, laesst die Firewall mit IPv4-only-Regeln stehen.
    if ! run_eval "ufw --force enable"; then
        error "Firewall konnte nicht aktiviert werden."
        return 1
    fi

    # --- IPv6 wirksam machen ---
    # Das Setzen von IPV6=yes in /etc/default/ufw wirkt sich erst auf die
    # REGELN aus, die ufw neu schreibt. Bereits vorhandene Regeln bleiben
    # IPv4-only, bis ufw die Ruleset neu anwendet. Ohne dieses Reload laeuft
    # der Server mit einer Firewall, die IPv6 nicht abdeckt - bei
    # Dual-Stack genau die Haelfe, die niemand erwartet.
    # Das Reload setzt eine aktive Firewall voraus - deshalb oben aktiviert.
    #
    # Das Reload ist NICHT an die Defaults-Datei gekoppelt: fehlt die Datei,
    # müssen die Regeln trotzdem neu angewendet werden - sonst bliebe eine
    # Firewall stehen, die ihre IPv6-Regeln nie bekommen hat.
    if ! run_eval "ufw --force reload"; then
        error "Firewall-Regeln konnten nicht neu angewendet werden."
        return 1
    fi

    # ufw schreibt die Filter-Tabelle neu - die Fail2Ban-Ketten sind dabei
    # verschwunden und müssen neu angelegt werden.
    fw_restart_fail2ban || warning "Fail2Ban-Ketten könnten nicht wiederhergestellt werden."

    # --- IPv6-Abdeckung pruefen ---
    # Die Pruefung liest den Zustand der Firewall und laeuft deshalb erst
    # nach dem Aktivieren. Sie warnt nur, wenn die Firewall wirklich aktiv
    # ist - bei einer inaktiven Firewall gibt es keine IPv6-Regeln, die
    # man pruefen koennte, und die Warnung waere irrefuehrend.
    if command -v ufw >/dev/null 2>&1 && [ "$DRY_RUN" != "1" ]; then
        local fw_state v6_rules

        fw_state="$(ufw status 2>/dev/null | head -n1)"
        if printf '%s' "$fw_state" | grep -qi 'Status: active'; then
            # ufw schreibt IPv6-Regeln als "(v6)" - das alte Muster 'v6\.\|::\)'
            # war als BRE ungueltig ("Unmatched ) or \)") und lieferte deshalb
            # immer 0: die Warnung unten kam bei jedem Firewall-Zustand.
            v6_rules="$(ufw status 2>/dev/null | grep -c '(v6)' || true)"
            if [ "${v6_rules:-0}" -gt 0 ]; then
                success "Firewall deckt IPv6 ab ($v6_rules IPv6-Regeln)."
            else
                warning "Keine IPv6-Regeln in der Firewall gefunden - bitte 'ufw status verbose' prüfen."
            fi
        else
            info "Firewall ist nicht aktiv (${fw_state:-Status unbekannt}) - IPv6-Abdeckung wird nicht geprueft."
        fi
    fi

    return 0
}

# ---------------------------------------------------------------------------
# firewalld
# ---------------------------------------------------------------------------

fw_configure_firewalld() {
    local entry port zone ext_if
    local -a ssh_ports=()

    if ! command -v firewall-cmd >/dev/null 2>&1; then
        info "Installiere 'firewalld' Paket..."
        install_package "firewalld" || return 1
    fi

    info "Konfiguriere firewalld (Regeln gelten für IPv4 & IPv6)"

    # Ungültige Zusatzports werden abgewiesen, bevor eine Regel entsteht.
    if ! fw_check_extra_ports; then
        error "Firewall-Konfiguration abgebrochen - die Zusatzports sind ungültig."
        return 1
    fi

    manage_service enable firewalld
    manage_service start firewalld

    # Die Zone des externen Interfaces. Ohne diese Angabe landen die Regeln
    # nur in der Default-Zone - gehoert das Interface zu einer anderen Zone,
    # greifen sie dort nicht.
    ext_if="$(fw_default_interface || true)"
    zone=""
    if [ -n "$ext_if" ]; then
        zone="$(fw_firewalld_zone "$ext_if" || true)"
    fi
    if [ -z "$zone" ]; then
        zone="$(firewall-cmd --get-default-zone 2>/dev/null || true)"
    fi
    if [ -z "$zone" ]; then
        error "Die Firewall-Zone konnte nicht ermittelt werden."
        return 1
    fi
    info "Firewall-Zone: ${zone}${ext_if:+ (Interface ${ext_if})}"

    # Der SSH-Port wird zuerst freigegeben und der Standard-SSH-Port
    # danach entfernt - der Standard-Service "ssh" steht immer auf 22.
    fw_detect_ssh_ports
    ssh_ports=(${FW_SSH_PORTS[@]+"${FW_SSH_PORTS[@]}"})

    # Den Standard-SSH-Service nur entfernen, wenn 22 nachweislich NICHT
    # der SSH-Port ist - sonst wäre der Zugang weg.
    local remove_ssh=1
    for port in "${ssh_ports[@]}"; do
        [ "$port" = "22" ] && remove_ssh=0
    done
    if [ "$FW_SSH_PORTS_KNOWN" != "1" ]; then
        remove_ssh=0
        warning "Der SSH-Port konnte nicht ermittelt werden - der Standard-SSH-Dienst wird nicht entfernt."
    fi

    if [ "$remove_ssh" = "1" ]; then
        run_eval "firewall-cmd --permanent --zone=${zone} --remove-service=ssh" || return 1
    fi

    for port in "${ssh_ports[@]}"; do
        if ! run_eval "firewall-cmd --permanent --zone=${zone} --add-port=${port}/tcp"; then
            error "SSH-Port ${port}/tcp konnte nicht freigegeben werden."
            return 1
        fi
    done

    # Konditionale Regeln
    if config_bool FIREWALL_OPEN_WEB_PORTS; then
        run_eval "firewall-cmd --permanent --zone=${zone} --add-service=http" || return 1
        run_eval "firewall-cmd --permanent --zone=${zone} --add-service=https" || return 1
        info "Firewall: HTTP und HTTPS (Services) freigegeben."
    fi

    if config_bool FIREWALL_HOSTS_PANGOLIN; then
        run_eval "firewall-cmd --permanent --zone=${zone} --add-port=51820/udp" || return 1  # Pangolin VPN
        run_eval "firewall-cmd --permanent --zone=${zone} --add-port=21820/udp" || return 1  # Pangolin zusätzlich
        info "Firewall: Pangolin (51820/udp, 21820/udp) freigegeben."
    fi

    if config_bool FIREWALL_HOSTS_KOMODO; then
        run_eval "firewall-cmd --permanent --zone=${zone} --add-port=8120/tcp" || return 1   # Komodo
        info "Firewall: Komodo (8120/tcp) freigegeben."
    fi

    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        run_eval "firewall-cmd --permanent --zone=${zone} --add-port=${entry}" || return 1
    done < <(fw_extra_ports_list)
    if [ -n "$(config_get FIREWALL_EXTRA_PORTS)" ]; then
        info "Firewall: Zusatzports freigegeben ($(config_get FIREWALL_EXTRA_PORTS))."
    fi

    if ! run_eval "firewall-cmd --reload"; then
        error "Firewall-Regeln konnten nicht neu geladen werden."
        return 1
    fi

    return 0
}

# Firewall-Funktionen je nach System (Port aus v3)
fw_configure() {
    local ssh_port="$1"

    info "Konfiguration der Firewall-Regeln..."

    case "$FIREWALL_CMD" in
        ufw)
            fw_configure_ufw "$ssh_port" || return 1
            ;;
        firewall-cmd)
            fw_configure_firewalld "$ssh_port" || return 1
            ;;
        *)
            warning "Unbekannte Firewall: $FIREWALL_CMD"
            return 1
            ;;
    esac

    return 0
}

# Läuft die Firewall wirklich? Ein fehlgeschlagener ufw-Aufruf darf nicht
# als "Firewall ist aktiv" durchgehen.
fw_verify_active() {
    local state

    case "$FIREWALL_CMD" in
        ufw)
            command -v ufw >/dev/null 2>&1 || return 1
            state="$(ufw status 2>/dev/null | head -n1)"
            printf '%s' "$state" | grep -qi 'Status: active'
            ;;
        firewall-cmd)
            command -v firewall-cmd >/dev/null 2>&1 || return 1
            firewall-cmd --state >/dev/null 2>&1
            ;;
        *)
            return 1
            ;;
    esac
}

# Ist der Port in der Firewall (ufw) freigegeben?
# Rückgabe: 0 = ja, 1 = nein, 2 = nicht prüfbar
fw_ufw_port_allowed() {
    local port="$1" status

    command -v ufw >/dev/null 2>&1 || return 2
    status="$(ufw status 2>/dev/null)" || return 2
    [ -n "$status" ] || return 2

    printf '%s\n' "$status" | awk -v p="$port" '
        $1 == p "/tcp" || $1 == p "/udp" { if ($2 == "ALLOW") found = 1 }
        END { exit(found ? 0 : 1) }
    '
}

# Ist der Port in der Firewall (firewalld) freigegeben?
# Rückgabe: 0 = ja, 1 = nein, 2 = nicht prüfbar
fw_firewalld_port_allowed() {
    local port="$1" zone="$2" ports

    command -v firewall-cmd >/dev/null 2>&1 || return 2
    ports="$(firewall-cmd --zone="$zone" --list-ports 2>/dev/null)" || return 2
    [ -n "$ports" ] || return 2

    printf '%s\n' "$ports" | grep -qxE "${port}/(tcp|udp)"
}

module_main() {
    local ssh_port configured

    # In v3 wurde die Firewall nur innerhalb des Modul-Schalters konfiguriert.
    # In v4 entspricht die Modulauswahl dieser Entscheidung - die Rückfrage
    # "Soll die Firewall konfiguriert werden?" wäre damit doppelt.
    fw_detect_ssh_ports
    ssh_port="$(fw_ssh_ports_summary)"
    configured="$(config_get SSH_PORT)"

    if [ -z "$configured" ]; then
        debug "SSH_PORT war nicht gesetzt - der ermittelte Port $ssh_port wird verwendet"
    elif fw_ssh_port_mismatch "$configured"; then
        warning "SSH_PORT aus der Config ist $configured, der SSH-Daemon lauscht aber auf $ssh_port."
        warning "Die Firewall folgt dem laufenden Daemon - Port $configured wird nicht geöffnet."
    fi

    if [ "$FW_SSH_PORTS_KNOWN" != "1" ]; then
        warning "Der SSH-Port konnte nicht ermittelt werden - es wird $ssh_port angenommen und nichts blockiert."
    fi

    debug "Konfiguriere Firewall mit $FIREWALL_CMD, SSH-Port $ssh_port"

    if ! fw_configure "$ssh_port"; then
        error "Firewall-Konfiguration fehlgeschlagen"
        return 2
    fi

    # Die Firewall muss danach wirklich laufen - sonst darf der Lauf nicht
    # als Erfolg gemeldet werden.
    if [ "$DRY_RUN" != "1" ] && ! fw_verify_active; then
        error "Die Firewall ist nach der Konfiguration nicht aktiv."
        return 2
    fi

    success "Firewall ist aktiv und konfiguriert."

    echo ""
    info "Aktueller Firewall-Status:"
    case "$FIREWALL_CMD" in
        ufw)
            run_cmd ufw status verbose
            ;;
        firewall-cmd)
            run_cmd firewall-cmd --list-all
            ;;
    esac

    return 0
}

module_status() {
    local ssh_port state

    fw_detect_ssh_ports
    ssh_port="$(fw_ssh_ports_summary)"

    case "$FIREWALL_CMD" in
        ufw)
            if ! command -v ufw >/dev/null 2>&1; then
                echo "ufw nicht installiert"
            else
                state="$(ufw status 2>/dev/null | head -n1)"
                if [ -z "$state" ]; then
                    # Bei einem Fehler ist die Ausgabe leer - das ist kein
                    # "aktiv", sondern ein unbekannter Zustand.
                    echo "ufw installiert, Status unbekannt (SSH-Port $ssh_port)"
                elif printf '%s' "$state" | grep -qi 'Status: active'; then
                    echo "ufw aktiv (SSH-Port $ssh_port)"
                else
                    echo "ufw installiert, aber inaktiv (SSH-Port $ssh_port)"
                fi
            fi
            ;;
        firewall-cmd)
            if ! command -v firewall-cmd >/dev/null 2>&1; then
                echo "firewalld nicht installiert"
            elif firewall-cmd --state >/dev/null 2>&1; then
                echo "firewalld aktiv (SSH-Port $ssh_port)"
            else
                echo "firewalld gestoppt (SSH-Port $ssh_port)"
            fi
            ;;
        *)
            echo "unbekanntes Firewall-Backend: ${FIREWALL_CMD:-nicht ermittelt}"
            ;;
    esac
}

# Ziel: die Firewall der Distribution ist aktiv und der SSH-Port, auf dem der
# Daemon wirklich läuft, ist freigegeben. Beides prüft der Audit am
# tatsächlichen Firewall-Zustand - nicht an der Absicht aus der Config.
module_audit() {
    local state="" ssh_port port zone ext_if rc missing=""

    fw_detect_ssh_ports
    ssh_port="$(fw_ssh_ports_summary)"

    case "$FIREWALL_CMD" in
        ufw)
            if ! command -v ufw >/dev/null 2>&1; then
                echo "info|ufw aktiv, SSH-Port ${ssh_port} offen|ufw ist nicht installiert"
                return 0
            fi

            state="$(ufw status 2>/dev/null | head -n1)"
            if [ -z "$state" ]; then
                echo "info|ufw aktiv, SSH-Port ${ssh_port} offen|ufw status lieferte keinen Zustand"
                return 0
            elif ! printf '%s' "$state" | grep -qi 'Status: active'; then
                echo "abweichung|Firewall ist installiert, aber inaktiv|ufw aktiv, SSH-Port ${ssh_port} offen"
                return 0
            fi

            for port in ${FW_SSH_PORTS[@]+"${FW_SSH_PORTS[@]}"}; do
                fw_ufw_port_allowed "$port"
                rc=$?
                if [ "$rc" = "2" ]; then
                    missing="SSH-Port ${port} nicht prüfbar"
                    break
                elif [ "$rc" != "0" ]; then
                    missing="SSH-Port ${port}/tcp ist nicht freigegeben"
                fi
            done

            if [ -n "$missing" ]; then
                echo "abweichung|$missing|ufw aktiv, SSH-Port ${ssh_port} offen"
            else
                echo "ok|ufw aktiv, SSH-Port ${ssh_port} offen"
            fi
            ;;
        firewall-cmd)
            if ! command -v firewall-cmd >/dev/null 2>&1; then
                echo "info|firewalld aktiv, SSH-Port ${ssh_port} offen|firewalld ist nicht installiert"
                return 0
            fi

            if ! firewall-cmd --state >/dev/null 2>&1; then
                echo "abweichung|firewalld läuft nicht|firewalld aktiv, SSH-Port ${ssh_port} offen"
                return 0
            fi

            ext_if="$(fw_default_interface || true)"
            zone="$(fw_firewalld_zone "$ext_if" 2>/dev/null || true)"
            [ -n "$zone" ] || zone="$(firewall-cmd --get-default-zone 2>/dev/null || true)"

            for port in ${FW_SSH_PORTS[@]+"${FW_SSH_PORTS[@]}"}; do
                if [ -z "$zone" ]; then
                    missing="SSH-Port ${port} nicht prüfbar (Zone unbekannt)"
                    break
                fi
                fw_firewalld_port_allowed "$port" "$zone"
                rc=$?
                if [ "$rc" = "2" ]; then
                    missing="SSH-Port ${port} nicht prüfbar"
                    break
                elif [ "$rc" != "0" ]; then
                    missing="SSH-Port ${port}/tcp ist nicht freigegeben"
                fi
            done

            if [ -n "$missing" ]; then
                echo "abweichung|$missing|firewalld aktiv, SSH-Port ${ssh_port} offen"
            else
                echo "ok|firewalld aktiv, SSH-Port ${ssh_port} offen"
            fi
            ;;
        *)
            echo "info|Firewall aktiv, SSH-Port ${ssh_port} offen|unbekanntes Backend: ${FIREWALL_CMD:-nicht ermittelt}"
            ;;
    esac
    return 0
}
