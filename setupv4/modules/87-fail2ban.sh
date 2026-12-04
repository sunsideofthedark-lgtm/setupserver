#!/bin/bash
# ==============================================================================
# Modul: fail2ban
# ==============================================================================
# Installiert Fail2Ban und aktiviert den Schutz gegen SSH-Bruteforce-Angriffe.
# Der Jail-Block steht in einer eigenen Datei unter /etc/fail2ban/jail.d/.
# Nicht in der jail.local: Fail2Bans Parser ist strikt und verweigert doppelte
# Sektionen - die jail.local entsteht als Kopie der jail.conf, ein dort
# angehängter [sshd]-Block wäre ein zweiter [sshd]-Abschnitt und die Jails
# würden gar nicht erst geladen.
#
# Der überwachte Port ist der Port, auf dem der SSH-Daemon TATSÄCHLICH läuft
# - nicht der aus der Config. Sonst überwacht der Jail einen Port, auf dem
# niemand zuhört (Brute-Force-Schutz ohne Wirkung), während der echte
# SSH-Port ungeschützt bleibt.
#
# Config:
#   INSTALL_FAIL2BAN - Fail2Ban installieren/konfigurieren (Default false)
#   SSH_PORT         - Port, auf dem der SSH-Daemon lauscht (Default 22)
# ==============================================================================

MODULE_ID="fail2ban"
MODULE_NAME="Fail2Ban"
MODULE_DESC="Installiert Fail2Ban und aktiviert den SSH-Bruteforce-Schutz"
MODULE_ORDER=87
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("sicherheit")

# "base" gehoert zum System und laeuft immer mit, "software" ist
# installierbare Software und im Auswahlmenue waehlbar.
MODULE_CATEGORY="software"
MODULE_SWITCH="INSTALL_FAIL2BAN"

F2B_JAIL_CONF="/etc/fail2ban/jail.conf"
# Standardpfad von Fail2Ban - wird nicht mehr beschrieben, der Jail steht
# in der eigenen Datei unter jail.d/.
F2B_JAIL_LOCAL="/etc/fail2ban/jail.local"
F2B_JAIL_D_DIR="/etc/fail2ban/jail.d"
F2B_SSHD_JAIL_FILE="/etc/fail2ban/jail.d/99-sshd.local"

# Schwellwerte des Jails.
#
# maxretry=3 war zu aggressiv: der eigene Admin wurde bei drei Tippfehlern
# gesperrt. Mit ignoreip (Loopback und Mesh) und einem Zeitfenster von 10
# Minuten ist ein Fehlklick kein Grund für eine Sperre mehr.
F2B_MAXRETRY=5
F2B_FINDTIME=600
F2B_BANTIME=3600

# ---------------------------------------------------------------------------
# SSH-Port ermitteln
#
# Diese Funktionen sind bewusst eine Kopie der gleichnamigen Funktionen in
# 70-firewall.sh (dort mit dem Präfix fw_). Beide Module MÜSSEN denselben
# Port verwenden: die Firewall öffnet den einen, der Fail2Ban-Jail
# überwacht den anderen - dann gibt es Brute-Force-Schutz ohne Wirkung.
# Eine gemeinsame Quelle würde in lib/ liegen und damit außerhalb des
# Modul-Scopes; deshalb wird die Kopie hier gepflegt.
#
# Reihenfolge der Quellen:
#   1. der laufende Daemon (ss -tlnp)
#   2. die wirksame Daemon-Konfiguration (sshd -T, sonst sshd_config inkl.
#      der Drop-ins unter sshd_config.d)
#   3. 22 als Notfallwert
# ---------------------------------------------------------------------------

f2b_ssh_config_main() {
    echo "${SSH_CONFIG:-/etc/ssh/sshd_config}"
}

f2b_ssh_config_files() {
    local main pattern file

    main="$(f2b_ssh_config_main)"
    [ -f "$main" ] || return 0

    while IFS= read -r pattern; do
        pattern="$(echo "$pattern" | xargs)"
        [ -z "$pattern" ] && continue
        # shellcheck disable=SC2086
        for file in $pattern; do
            [ -f "$file" ] && echo "$file"
        done
    done < <(grep -iE '^[[:space:]]*Include[[:space:]]+' "$main" 2>/dev/null \
        | sed -E 's/^[[:space:]]*[Ii]nclude[[:space:]]+//')

    echo "$main"
}

f2b_ssh_config_port() {
    local file port

    while IFS= read -r file; do
        [ -f "$file" ] || continue
        port="$(grep -iE '^[[:space:]]*Port[[:space:]]+[0-9]+' "$file" 2>/dev/null \
            | head -n1 | awk '{print $2}')"
        if [ -n "$port" ]; then
            echo "$port"
            return 0
        fi
    done < <(f2b_ssh_config_files)

    return 0
}

f2b_sshd_effective_port() {
    command -v sshd >/dev/null 2>&1 || return 0
    sshd -T 2>/dev/null | awk 'tolower($1) == "port" {print $2; exit}'
}

f2b_ssh_listen_ports() {
    local line port

    command -v ss >/dev/null 2>&1 || return 0

    while IFS= read -r line; do
        case "$line" in *sshd*) ;; *) continue ;; esac
        port="$(echo "$line" | awk '{print $4}')"
        port="${port##*:}"
        port="${port%]}"
        case "$port" in
            ''|*[!0-9]*) continue ;;
        esac
        echo "$port"
    done < <(ss -tlnp 2>/dev/null)
}

# Füllt F2B_SSH_PORTS. F2B_SSH_PORTS_KNOWN sagt, ob der Port belegt belegt
# ermittelt wurde (0 = nur der Notfallwert 22).
F2B_SSH_PORTS=()
F2B_SSH_PORTS_KNOWN=0

f2b_detect_ssh_ports() {
    local p

    F2B_SSH_PORTS=()
    F2B_SSH_PORTS_KNOWN=0

    while IFS= read -r p; do
        [ -n "$p" ] && F2B_SSH_PORTS+=("$p")
    done < <(f2b_ssh_listen_ports | sort -u)

    if [ ${#F2B_SSH_PORTS[@]} -eq 0 ]; then
        p="$(f2b_sshd_effective_port)"
        [ -n "$p" ] && F2B_SSH_PORTS+=("$p")
    fi

    if [ ${#F2B_SSH_PORTS[@]} -eq 0 ]; then
        p="$(f2b_ssh_config_port)"
        [ -n "$p" ] && F2B_SSH_PORTS+=("$p")
    fi

    if [ ${#F2B_SSH_PORTS[@]} -gt 0 ]; then
        local -a unique=()
        local seen=""
        for p in "${F2B_SSH_PORTS[@]}"; do
            case ",$seen," in
                *",$p,"*) continue ;;
            esac
            seen="${seen:+$seen,}$p"
            unique+=("$p")
        done
        F2B_SSH_PORTS=("${unique[@]}")
        F2B_SSH_PORTS_KNOWN=1
    else
        F2B_SSH_PORTS=(22)
        F2B_SSH_PORTS_KNOWN=0
    fi
}

# Der erste SSH-Port - der, den der Jail überwachen soll.
f2b_ssh_port() {
    f2b_detect_ssh_ports
    echo "${F2B_SSH_PORTS[0]:-22}"
}

# ---------------------------------------------------------------------------
# ignoreip
# ---------------------------------------------------------------------------

# Die Netze, die NICHT gesperrt werden dürfen.
#
# Ohne ignoreip sperrt Fail2Ban den Admin selbst aus - besonders dann, wenn
# er sich über das NetBird-Mesh verbindet. Das Mesh-Netz (wt0) wird deshalb
# mit aufgenommen, zusätzlich der Loopback.
f2b_ignore_ips() {
    local result="127.0.0.1/8 ::1" cidr

    if command -v ip >/dev/null 2>&1; then
        cidr="$(ip -o -4 addr show wt0 2>/dev/null | awk '{print $4}' | head -n1)"
        [ -n "$cidr" ] && result="${result} ${cidr}"

        cidr="$(ip -o -6 addr show wt0 2>/dev/null | awk '{print $4}' | head -n1)"
        [ -n "$cidr" ] && result="${result} ${cidr}"
    fi

    echo "$result"
}

# ---------------------------------------------------------------------------
# Ketten
# ---------------------------------------------------------------------------

# Sind die Fail2Ban-Ketten in der Firewall vorhanden?
#
# ufw schreibt die Filter-Tabelle per iptables-restore neu - dabei
# verschwinden die von Fail2Ban erzeugten Ketten. Der Dienst läuft dann
# zwar, sperrt aber niemanden.
#
# Rückgabe: 0 = vorhanden, 1 = fehlen, 2 = nicht prüfbar
f2b_chains_state() {
    local checked=0

    if command -v iptables >/dev/null 2>&1; then
        checked=1
        if iptables -S 2>/dev/null | grep -q 'f2b-'; then
            return 0
        fi
    fi

    if command -v nft >/dev/null 2>&1; then
        checked=1
        if nft list chains 2>/dev/null | grep -q 'f2b-'; then
            return 0
        fi
    fi

    [ "$checked" = "1" ] && return 1
    return 2
}

# Schreibt den SSH-Jail in die eigene Datei unter jail.d/.
f2b_write_sshd_jail() {
    local ssh_port="$1"
    local ignore_ips
    ignore_ips="$(f2b_ignore_ips)"

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde schreiben: ${F2B_SSHD_JAIL_FILE}${C_RESET}" >&2
        echo "             Inhalt: [sshd] enabled=true port=${ssh_port} maxretry=${F2B_MAXRETRY} findtime=${F2B_FINDTIME} bantime=${F2B_BANTIME} ignoreip=${ignore_ips}" >&2
        return 0
    fi

    # Das Verzeichnis jail.d gibt es nicht in jeder Fail2Ban-Installation
    if ! mkdir -p "$F2B_JAIL_D_DIR"; then
        error "Verzeichnis ${F2B_JAIL_D_DIR} konnte nicht angelegt werden."
        return 1
    fi

    # Die eigene Datei ist eine Systemdatei und kann eigene Anpassungen
    # enthalten - deshalb vor dem Überschreiben sichern.
    create_backup "$F2B_SSHD_JAIL_FILE"

    if ! cat > "$F2B_SSHD_JAIL_FILE" << EOF
[sshd]
enabled = true
port = ${ssh_port}
ignoreip = ${ignore_ips}
findtime = ${F2B_FINDTIME}
maxretry = ${F2B_MAXRETRY}
bantime = ${F2B_BANTIME}
EOF
    then
        error "Die Jail-Datei ${F2B_SSHD_JAIL_FILE} konnte nicht geschrieben werden."
        return 1
    fi

    return 0
}

module_main() {
    local ssh_port configured

    if ! module_switch_enabled INSTALL_FAIL2BAN; then
        skip "INSTALL_FAIL2BAN ist nicht gesetzt - Fail2Ban wird nicht angefasst."
        return 1
    fi

    echo ""
    info "Installiere oder konfiguriere Fail2Ban..."

    # Der Jail muss den Port überwachen, auf dem der SSH-Daemon wirklich
    # läuft. Der Config-Wert ist nur ein Vorschlag - er kann vom laufenden
    # Daemon abweichen (Drop-in in sshd_config.d, Modul 60 nicht gelaufen).
    f2b_detect_ssh_ports
    ssh_port="${F2B_SSH_PORTS[0]:-22}"
    configured="$(config_get SSH_PORT)"

    if [ -n "$configured" ] && [ "$configured" != "$ssh_port" ]; then
        warning "SSH_PORT aus der Config ist $configured, der SSH-Daemon läuft aber auf $ssh_port."
        warning "Der Jail wird auf den tatsächlichen Port $ssh_port gesetzt."
    fi
    if [ "$F2B_SSH_PORTS_KNOWN" != "1" ]; then
        warning "Der SSH-Port konnte nicht ermittelt werden - es wird ${ssh_port} angenommen."
    fi

    if ! is_package_installed "fail2ban" "fail2ban-server"; then
        if ! install_package "fail2ban"; then
            return 2
        fi
    else
        debug "Fail2Ban ist bereits installiert - es wird nur konfiguriert."
    fi

    # Im Trockenlauf wurde das Paket nicht wirklich installiert, die jail.conf
    # existiert dann also noch gar nicht. Deshalb hier nur anzeigen, was
    # passieren würde - sonst würde jeder Trockenlauf als Fehler enden.
    if [ "$DRY_RUN" = "1" ]; then
        f2b_write_sshd_jail "$ssh_port"
        manage_service enable fail2ban
        manage_service restart fail2ban
        success "Fail2Ban würde für Port ${ssh_port} konfiguriert."
        return 0
    fi

    # Fehlt die mitgelieferte jail.conf, gibt es keine Grundlage für die
    # Konfiguration - wie im Original wird dann nichts geschrieben.
    if [ ! -f "$F2B_JAIL_CONF" ]; then
        warning "Keine jail.conf unter ${F2B_JAIL_CONF} - Fail2Ban wird nicht konfiguriert."
        return 1
    fi

    if ! f2b_write_sshd_jail "$ssh_port"; then
        return 2
    fi

    manage_service enable fail2ban
    if ! manage_service restart fail2ban; then
        error "Fail2Ban-Dienst konnte nicht neu gestartet werden."
        return 2
    fi

    success "Fail2Ban konfiguriert (sshd, Port ${ssh_port}, ${F2B_MAXRETRY} Fehlversuche in ${F2B_FINDTIME}s, 1h Sperre)."
    return 0
}

# Liest den Port aus der eigenen Jail-Datei.
f2b_jail_port() {
    local jail_file="$1"

    [ -f "$jail_file" ] || return 0

    awk '/^\[sshd\]/{f=1;next} /^\[/{f=0} f&&/^[[:space:]]*port/{print $3;exit}' \
        "$jail_file" 2>/dev/null
}

module_status() {
    local jail_port="-"

    if ! command -v fail2ban-server >/dev/null 2>&1 && [ ! -f "$F2B_SSHD_JAIL_FILE" ]; then
        echo "nicht installiert"
        return 0
    fi

    # Den im Jail hinterlegten Port ausgeben, falls ermittelbar. Gelesen wird
    # aus der eigenen Datei - in der jail.conf steht "port = ssh", das ist der
    # Wert der Distribution und nicht der hier konfigurierte Port.
    jail_port="$(f2b_jail_port "$F2B_SSHD_JAIL_FILE")"
    [ -z "$jail_port" ] && jail_port="-"

    echo "installiert, sshd-Jail auf Port ${jail_port}"
}

# Ziel: Fail2Ban ist installiert, der sshd-Jail in der jail.d-Datei ist
# aktiviert, überwacht den Port, auf dem der SSH-Daemon wirklich läuft, und
# die Fail2Ban-Ketten stehen in der Firewall.
#
# Der Audit prüft bewusst den Firewall-Zustand: ufw schreibt die
# Filter-Tabelle bei jedem enable/reload neu - danach läuft der Dienst
# zwar, sperrt aber niemanden.
module_audit() {
    local jail_port ssh_port chains_rc missing=""

    if ! module_switch_enabled INSTALL_FAIL2BAN; then
        echo "info|Fail2Ban mit aktivem sshd-Jail|INSTALL_FAIL2BAN ist nicht gesetzt"
        return 0
    fi

    if ! command -v fail2ban-server >/dev/null 2>&1; then
        echo "abweichung|Fail2Ban ist nicht installiert|Fail2Ban mit aktivem sshd-Jail"
        return 0
    fi

    if [ ! -f "$F2B_SSHD_JAIL_FILE" ]; then
        echo "abweichung|$F2B_SSHD_JAIL_FILE fehlt|Fail2Ban mit aktivem sshd-Jail"
        return 0
    fi

    jail_port="$(f2b_jail_port "$F2B_SSHD_JAIL_FILE")"

    if ! awk '/^\[sshd\]/{f=1;next} /^\[/{f=0} f' "$F2B_SSHD_JAIL_FILE" 2>/dev/null \
        | grep -qiE '^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true'; then
        echo "abweichung|sshd-Jail fehlt oder ist nicht aktiviert|Fail2Ban mit aktivem sshd-Jail"
        return 0
    fi

    # Der Jail muss den Port überwachen, auf dem der SSH-Daemon läuft.
    f2b_detect_ssh_ports
    ssh_port="${F2B_SSH_PORTS[0]:-22}"

    if [ -z "$jail_port" ]; then
        missing="der Jail nennt keinen Port"
    elif [ "$jail_port" != "$ssh_port" ]; then
        missing="der Jail überwacht Port ${jail_port}, der SSH-Daemon läuft aber auf ${ssh_port}"
    fi

    # Den Dienst nur bewerten, wenn wirklich systemd läuft - in Containern und
    # ohne systemd sagt is-active nichts über die Konfiguration aus.
    if [ -z "$missing" ] && [ -d /run/systemd/system ] \
        && ! systemctl is-active --quiet fail2ban 2>/dev/null; then
        missing="der Dienst läuft nicht"
    fi

    if [ -z "$missing" ]; then
        f2b_chains_state
        chains_rc=$?
        if [ "$chains_rc" = "1" ]; then
            missing="die Fail2Ban-Ketten fehlen in der Firewall"
        fi
    fi

    if [ -n "$missing" ]; then
        echo "abweichung|$missing|Fail2Ban mit aktivem sshd-Jail auf Port ${ssh_port}"
        return 0
    fi

    echo "ok|Fail2Ban mit aktivem sshd-Jail auf Port ${jail_port:-$ssh_port}"
    return 0
}
