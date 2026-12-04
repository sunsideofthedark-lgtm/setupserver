#!/bin/bash
# ==============================================================================
# Modul: tuning
# ==============================================================================
# Konservative System-Tuning-Einstellungen fuer Docker-Hosts:
#
#   A) sysctl - eigene Datei mit 99-Praefix; die Zielwerte werden gesetzt
#               und gegen den effektiven Wert geprueft
#   B) Swap   - nur wenn ueberhaupt kein Swap aktiv ist; eine vorhandene
#               Swapdatei wird auf die Zielgroesse gebracht
#   C) journald - Groessenbegrenzung der Systemlogs
#
# Jeder Teil hat einen eigenen Schalter und ist einzeln idempotent: ein zweiter
# Lauf ueberschreibt die eigene Datei, ohne doppelte Eintraege in sysctl.conf
# oder fstab zu erzeugen und ohne einen bereits aktiven Swap anzufassen.
#
# Config:
#   TUNING_SYSCTL            - sysctl-Werte setzen (Default true)
#   TUNING_SWAP              - Swapdatei anlegen, falls kein Swap aktiv (Default true)
#   TUNING_SWAP_SIZE         - Groesse der Swapdatei (Default 2G, max. halbes RAM)
#   TUNING_JOURNALD          - journald begrenzen (Default true)
#   TUNING_JOURNALD_MAXUSE   - SystemMaxUse des Journal (Default 200M)
# ==============================================================================

MODULE_ID="tuning"
MODULE_NAME="System-Tuning"
MODULE_DESC="sysctl-Werte, Swapdatei und journald-Groessenbegrenzung setzen"
MODULE_ORDER=45
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("performance" "system")

TUNING_SYSCTL_FILE="/etc/sysctl.d/99-serversetup.conf"
TUNING_JOURNALD_DIR="/etc/systemd/journald.conf.d"
TUNING_JOURNALD_FILE="${TUNING_JOURNALD_DIR}/99-serversetup.conf"
TUNING_SWAP_FILE="/swapfile"

# Zielwerte "key = value". Bewusst konservativ: sie sind der von Docker
# empfohlene Untere Rand und verhalten sich auch ohne Docker unauffaellig.
TUNING_SYSCTL_DEFAULTS=(
    "vm.swappiness = 1"
    "vm.max_map_count = 262144"
    "fs.file-max = 2097152"
    "fs.inotify.max_user_instances = 8192"
    "fs.inotify.max_user_watches = 524288"
    "net.core.somaxconn = 1024"
    "net.ipv4.tcp_syncookies = 1"
)

# ==============================================================================
# A) sysctl
# ==============================================================================

# Ist der Schluessel in einer bestehenden sysctl-Datei gesetzt?
#
# Wird NICHT mehr zum Ueberspringen von Werten benutzt: die alte Logik
# uebersprang jeden Wert, der irgendwo anders gesetzt war - unabhaengig
# vom Wert. "vm.swappiness = 60" (der Systemd-Standard) haette bedeutet,
# dass das Modul seinen Zielwert nie setzt. Unsere eigene Datei hat das
# 99-Praefix und gewinnt damit gegen alle anderen sysctl.d-Dateien.
#
# Die Funktion bleibt erhalten, um OTHER-Konflikte zu finden (siehe
# tuning_sysctl_conflict_in_sysctl_conf).
tuning_sysctl_set_elsewhere() {
    local key="$1" file
    for file in /etc/sysctl.conf /etc/sysctl.d/*.conf; do
        [ -f "$file" ] || continue
        [ "$file" = "$TUNING_SYSCTL_FILE" ] && continue
        if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$file" 2>/dev/null; then
            echo "$file"
            return 0
        fi
    done
    return 1
}

# Steht der Zielwert in /etc/sysctl.conf?
#
# Diese Datei wird als LETZTE ausgewertet - ein Wert dort schlaegt unsere
# eigene Datei bei jedem Boot. Deshalb wird die Datei bereinigt: die
# widersprechende Zeile wird auskommentiert (mit Backup) und danach wird
# der Wert noch einmal gesetzt.
tuning_sysctl_conflict_in_sysctl_conf() {
    local key="$1" value="$2"

    [ -f /etc/sysctl.conf ] || return 1
    grep -qE "^[[:space:]]*${key}[[:space:]]*=" /etc/sysctl.conf 2>/dev/null
}

# Kommentiert die widersprechende Zuweisung in /etc/sysctl.conf aus.
tuning_sysctl_comment_conflict() {
    local key="$1"
    local conf="/etc/sysctl.conf"
    local tmp

    [ -f "$conf" ] || return 1

    tmp="$(mktemp)" || return 1
    KEY="$key" awk '
        BEGIN { k=ENVIRON["KEY"] }
        {
            line=$0
            if (line ~ "^[[:space:]]*" k "[[:space:]]*=") {
                print "# [setupv4] " line
                next
            }
            print line
        }
    ' "$conf" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }

    create_backup "$conf"
    if ! cat "$tmp" > "$conf"; then
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
    return 0
}

# Erzeugt die Liste der Zeilen, die in unsere Datei gehoeren - ohne Kommentar,
# damit sie sowohl gezaehlt als auch geschrieben werden kann.
#
# Es sind IMMER alle Zielwerte: die eigene Datei hat das 99-Praefix und
# gewinnt damit gegen die anderen sysctl.d-Dateien. Der Ist-Zustand wird
# anschliessend gegen das Ziel geprueft (M10).
tuning_sysctl_plan() {
    local line key value

    for line in "${TUNING_SYSCTL_DEFAULTS[@]}"; do
        key="${line%%=*}"
        key="${key// /}"
        value="${line#*=}"
        value="${value// /}"
        echo "${key} = ${value}"
    done

    # IP-Forwarding nur, wenn Docker vorhanden ist - ohne Docker ist es eine
    # Firewall-Aenderung, die niemand bestellt hat.
    if command -v docker >/dev/null 2>&1; then
        echo "net.ipv4.ip_forward = 1"
    fi

    return 0
}

# Aktueller effektiver Wert eines sysctl-Schluessels
tuning_sysctl_effective() {
    local key="$1" value

    value="$(sysctl -n "$key" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$value" ] || return 1
    echo "$value"
}

tuning_apply_sysctl() {
    local plan count=0 line key value effective

    plan="$(tuning_sysctl_plan)"

    if [ -z "$plan" ]; then
        info "Keine Zielwerte ermittelt."
        return 0
    fi

    while IFS= read -r line; do
        [ -n "$line" ] && count=$((count + 1))
    done <<< "$plan"

    if [ "$DRY_RUN" = "1" ]; then
        info "[Trockenlauf] würde ${TUNING_SYSCTL_FILE} mit $count Werten schreiben:"
        while IFS= read -r line; do
            [ -n "$line" ] && info "    $line"
        done <<< "$plan"
        return 0
    fi

    mkdir -p /etc/sysctl.d 2>/dev/null || true
    create_backup "$TUNING_SYSCTL_FILE"

    {
        echo "# Von setupv4 (Modul tuning) erzeugt - conservative Docker-Werte."
        echo "# Diese Datei hat das 99-Praefix und gewinnt damit gegen alle"
        echo "# anderen sysctl.d-Dateien."
        echo "$plan"
    } > "$TUNING_SYSCTL_FILE" || {
        error "sysctl-Datei konnte nicht geschrieben werden: $TUNING_SYSCTL_FILE"
        return 1
    }

    chmod 0644 "$TUNING_SYSCTL_FILE" 2>/dev/null || true
    log_action "TUNING" "sysctl-Werte geschrieben: $TUNING_SYSCTL_FILE ($count)"

    if ! run_cmd sysctl --system; then
        warning "sysctl --system meldet einen Fehler - Werte gelten erst nach dem naechsten Boot."
    else
        success "$count sysctl-Werte geschrieben und aktiviert."
    fi

    # Ist-Zustand gegen das Ziel pruefen. /etc/sysctl.conf wird als LETZTE
    # Datei ausgewertet - ein dort gesetzter Wert schlaegt unsere Datei.
    # Deshalb wird die widersprechende Zeile auskommentiert und der Wert
    # noch einmal gesetzt.
    local conflicts=""
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        key="${line%%=*}"
        key="${key// /}"
        value="${line#*=}"
        value="${value// /}"

        effective="$(tuning_sysctl_effective "$key" 2>/dev/null)"
        if [ "$effective" = "$value" ]; then
            continue
        fi

        if tuning_sysctl_conflict_in_sysctl_conf "$key" "$value"; then
            conflicts="$conflicts $key"
            if tuning_sysctl_comment_conflict "$key"; then
                warning "Der Wert für '$key' wurde in /etc/sysctl.conf auskommentiert (gesichert)."
            else
                error "Der Wert für '$key' in /etc/sysctl.conf konnte nicht bereinigt werden."
            fi
        fi
    done <<< "$plan"

    if [ -n "$conflicts" ]; then
        run_cmd sysctl --system
    fi

    # Erneut pruefen - jetzt muss der effektive Wert dem Ziel entsprechen.
    local failed=""
    local conflict_file
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        key="${line%%=*}"
        key="${key// /}"
        value="${line#*=}"
        value="${value// /}"

        effective="$(tuning_sysctl_effective "$key" 2>/dev/null)"
        if [ "$effective" != "$value" ]; then
            failed="$failed $key"
            conflict_file="$(tuning_sysctl_set_elsewhere "$key" 2>/dev/null)"
            if [ -n "$conflict_file" ]; then
                warning "Der Wert für '$key' wird evtl. von $conflict_file ueberschrieben."
            fi
            # Der Wert wird direkt gesetzt - sonst bliebe die Abweichung
            # bis zum naechsten Boot bestehen.
            run_cmd sysctl -w "${key}=${value}" >/dev/null 2>&1
        fi
    done <<< "$plan"

    if [ -n "$failed" ]; then
        error "Folgende sysctl-Werte weichen vom Ziel ab:$failed"
        warning "Die Werte wurden zusätzlich direkt gesetzt - die Abweichung ist bis zum naechsten Boot zu pruefen."
        return 1
    fi

    success "$count sysctl-Werte entsprechen dem Zielzustand."
    return 0
}

# ==============================================================================
# B) Swap
# ==============================================================================

# Ist der Swap bereits aktiv? Leerer swapon-Ausgabe = kein Swap.
tuning_swap_active() {
    swapon --show 2>/dev/null | grep -q "$TUNING_SWAP_FILE"
}

# Ist ueberhaupt irgendein Swap aktiv? Das Modul fasst keinen bestehenden
# Swap an - also ist das der Zustand, den der Audit bewerten muss.
tuning_any_swap_active() {
    swapon --show 2>/dev/null | grep -q .
}

tuning_ram_mb() {
    local mb
    mb=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
    case "$mb" in
        ''|*[!0-9]*) mb=0 ;;
    esac
    echo "$mb"
}

# "2G" / "512M" / "1048576" (Bytes) -> Megabyte
tuning_size_to_mb() {
    local size="$1" num unit

    case "$size" in
        ''|*[!0-9KMGkmg]*) return 1 ;;
    esac

    num="${size%%[KMGkmg]*}"
    unit="${size#"$num"}"
    [ -n "$num" ] || return 1

    case "${unit^^}" in
        G)  echo $((num * 1024)) ;;
        M)  echo "$num" ;;
        K)  echo $((num / 1024)) ;;
        "") echo $((num / 1048576)) ;;
        *)  return 1 ;;
    esac
    return 0
}

# Gewuenschte Groesse, aber nie mehr als die Haelfte des RAM
# (bei sehr kleinem RAM bleibt es bei 1G).
tuning_swap_size_mb() {
    local wanted ram_mb half
    local configured

    configured="$(config_get TUNING_SWAP_SIZE 2G)"
    if ! wanted="$(tuning_size_to_mb "$configured")" || [ "$wanted" -le 0 ]; then
        warning "Ungueltige TUNING_SWAP_SIZE: '$configured' - verwende 2G."
        wanted=2048
    fi

    ram_mb="$(tuning_ram_mb)"
    if [ "$ram_mb" -gt 0 ]; then
        half=$((ram_mb / 2))
        [ "$half" -lt 1024 ] && half=1024
        if [ "$wanted" -gt "$half" ]; then
            warning "TUNING_SWAP_SIZE (${wanted}MB) ist groesser als die Haelfte des RAM - verwende ${half}MB."
            wanted="$half"
        fi
    fi

    echo "$wanted"
}

# Aktuelle Groesse einer Datei in MB (aufgerundet)
tuning_file_size_mb() {
    local file="$1" bytes
    bytes="$(stat -c %s "$file" 2>/dev/null)"
    case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
    echo $(( (bytes + 1048575) / 1048576 ))
}

tuning_apply_swap() {
    local size_mb size_arg created=0 current_mb

    if swapon --show 2>/dev/null | grep -q .; then
        info "Swap bereits vorhanden - keine Aktion."
        debug "$(swapon --show 2>/dev/null | tr '\n' ';')"
        # Der Zielzustand (Swap ist aktiv) ist damit bereits erfuellt. Das
        # wird als Erfolg gewertet - sonst meldet module_main nur "2 von 3
        # Teilen eingerichtet", obwohl der Swap-Zielzustand stimmt.
        return 0
    fi

    size_mb="$(tuning_swap_size_mb)"
    size_arg="${size_mb}M"
    info "Kein Swap aktiv - lege ${TUNING_SWAP_FILE} mit ${size_arg} an."

    if [ -f "$TUNING_SWAP_FILE" ]; then
        # Die Datei existiert schon. Sie wird NICHT nur formatiert - ihre
        # Groesse wird auf den Zielwert gebracht. Vorher blieb eine
        # 512-MiB-Datei bei 512 MiB, obwohl 2G angefordert waren.
        current_mb="$(tuning_file_size_mb "$TUNING_SWAP_FILE")"
        if [ "$current_mb" -eq "$size_mb" ]; then
            info "Swapdatei existiert bereits mit ${current_mb}MB - Groesse passt."
        else
            info "Swapdatei existiert bereits mit ${current_mb}MB - bringe sie auf ${size_arg}."
            if command -v fallocate >/dev/null 2>&1; then
                if ! run_cmd fallocate -l "$size_arg" "$TUNING_SWAP_FILE"; then
                    warning "fallocate konnte die Datei nicht vergroessern - weiche auf dd aus."
                    run_cmd rm -f "$TUNING_SWAP_FILE"
                fi
            fi
            if [ ! -f "$TUNING_SWAP_FILE" ]; then
                run_cmd dd if=/dev/zero of="$TUNING_SWAP_FILE" bs=1M count="$size_mb"
            fi
            current_mb="$(tuning_file_size_mb "$TUNING_SWAP_FILE")"
            if [ "$current_mb" -ne "$size_mb" ]; then
                error "Swapdatei hat ${current_mb}MB statt ${size_mb}MB."
                return 1
            fi
        fi
    elif command -v fallocate >/dev/null 2>&1; then
        if run_cmd fallocate -l "$size_arg" "$TUNING_SWAP_FILE"; then
            created=1
        else
            # fallocate legt die Datei an und meldet danach EOPNOTSUPP
            # (z. B. auf btrfs/XFS). Die 0-Byte-Datei muss wieder entfernt
            # werden, sonst greift der dd-Rueckfall darunter nicht.
            warning "fallocate konnte die Swapdatei nicht anlegen - weiche auf dd aus."
            run_cmd rm -f "$TUNING_SWAP_FILE"
        fi
    fi

    # Auf Dateisystemen ohne fallocate-Unterstuetzung (z. B. btrfs) oder nach
    # einem fehlgeschlagenen Aufruf bleibt dd als Rueckfall.
    if [ "$created" = "0" ] && [ ! -f "$TUNING_SWAP_FILE" ]; then
        run_cmd dd if=/dev/zero of="$TUNING_SWAP_FILE" bs=1M count="$size_mb"
    fi

    if [ "$DRY_RUN" != "1" ] && [ ! -f "$TUNING_SWAP_FILE" ]; then
        error "Swapdatei $TUNING_SWAP_FILE konnte nicht angelegt werden."
        return 1
    fi

    run_cmd chmod 600 "$TUNING_SWAP_FILE"

    # Der fstab-Eintrag entsteht erst nach erfolgreichem mkswap. Sonst
    # bleibt bei btrfs/XFS ein dauerhaft defekter Boot-Eintrag zurueck, der
    # eine nicht existente bzw. kaputte Swapdatei aktivieren soll.
    if ! run_cmd mkswap "$TUNING_SWAP_FILE"; then
        error "Swapdatei $TUNING_SWAP_FILE konnte nicht formatiert werden."
        return 1
    fi

    # fstab: genau eine Zeile, und nur wenn /swapfile dort noch nicht steht
    if grep -qE "^${TUNING_SWAP_FILE}[[:space:]]" /etc/fstab 2>/dev/null; then
        debug "fstab enthaelt bereits einen Eintrag fuer $TUNING_SWAP_FILE."
    else
        [ "$DRY_RUN" != "1" ] && create_backup /etc/fstab
        run_eval "printf '${TUNING_SWAP_FILE} none swap sw 0 0\n' >> /etc/fstab"
    fi

    if tuning_swap_active; then
        info "Swap ist bereits aktiv - kein erneutes swapon."
    else
        run_cmd swapon "$TUNING_SWAP_FILE"
    fi

    # swappiness nur hier setzen, wenn Teil A nicht sowieso laeuft
    if ! config_bool TUNING_SYSCTL; then
        run_cmd sysctl -w vm.swappiness=1
    fi

    if [ "$DRY_RUN" != "1" ] && ! tuning_swap_active; then
        warning "Swap wurde angelegt, ist aber nicht aktiv - siehe 'swapon --show'."
        return 1
    fi

    # Die Erfolgsmeldung nennt die tatsaechliche Groesse - nicht die
    # angeforderte.
    current_mb="$(tuning_file_size_mb "$TUNING_SWAP_FILE")"
    success "Swap eingerichtet: ${TUNING_SWAP_FILE} (${current_mb}MB)"
    return 0
}

# ==============================================================================
# C) journald
# ==============================================================================

# Laeuft systemd als PID 1? Ohne das ist journald nicht konfigurierbar.
tuning_systemd_running() {
    [ -d /run/systemd/system ]
}

# Holt die letzte Sicherung einer Datei zurueck.
tuning_restore_file() {
    local file="$1"
    local backup_dir="${BACKUP_DIR:-/var/backups/serversetup}"
    local newest

    newest=$(ls -1t "$backup_dir"/$(echo "$file" | tr '/' '_').*.bak 2>/dev/null | head -n1)
    if [ -z "$newest" ]; then
        error "Keine Sicherung für $file gefunden - bitte manuell prüfen!"
        return 1
    fi

    if cp -p "$newest" "$file" 2>/dev/null; then
        success "$file aus $newest wiederhergestellt."
        return 0
    fi

    error "Wiederherstellung von $file fehlgeschlagen!"
    return 1
}

tuning_apply_journald() {
    local maxuse

    if ! tuning_systemd_running; then
        info "systemd laeuft nicht - journald wird nicht konfiguriert."
        return 1
    fi

    maxuse="$(config_get TUNING_JOURNALD_MAXUSE 200M)"

    # Der Wert landet ungeprueft in "SystemMaxUse=" - ein Tippfehler
    # ("200MB") macht die journald-Konfiguration unparsbar. Deshalb wird das
    # Format hier streng geprueft.
    if ! [[ "$maxuse" =~ ^[0-9]+[KMG]?$ ]]; then
        error "Ungültiger TUNING_JOURNALD_MAXUSE-Wert: '$maxuse'"
        warning "Erlaubt sind eine Zahl mit optionalem K, M oder G (z. B. 200M, 2G, 500000)."
        return 2
    fi

    run_cmd mkdir -p "$TUNING_JOURNALD_DIR"

    if [ "$DRY_RUN" = "1" ]; then
        info "[Trockenlauf] würde ${TUNING_JOURNALD_FILE} schreiben:"
        info "    [Journal] SystemMaxUse=${maxuse} RuntimeMaxUse=50M MaxRetentionSec=2week ForwardToSyslog=yes"
    else
        create_backup "$TUNING_JOURNALD_FILE"

        cat > "$TUNING_JOURNALD_FILE" << EOF
# Von setupv4 (Modul tuning) erzeugt - begrenzt den Platz fuer Systemlogs.
[Journal]
SystemMaxUse=${maxuse}
RuntimeMaxUse=50M
MaxRetentionSec=2week
ForwardToSyslog=yes
EOF

        chmod 0644 "$TUNING_JOURNALD_FILE" 2>/dev/null || true
        log_action "TUNING" "journald konfiguriert: $TUNING_JOURNALD_FILE"

        # Nach dem Schreiben pruefen: die Datei muss den Zielwert wirklich
        # enthalten. Sonst wird sie zurueckgerollt.
        if ! grep -q "^SystemMaxUse=${maxuse}$" "$TUNING_JOURNALD_FILE" 2>/dev/null; then
            error "journald-Konfiguration enthält den Zielwert nicht - die Datei wird zurückgerollt."
            tuning_restore_file "$TUNING_JOURNALD_FILE"
            return 2
        fi
    fi

    manage_service restart systemd-journald
    # --flush schreibt die noch nicht persistierten Logs in /var/log/journal
    run_cmd journalctl --flush

    if [ "$DRY_RUN" != "1" ]; then
        success "journald auf SystemMaxUse=${maxuse} begrenzt."
    fi

    return 0
}

# ==============================================================================
# Modulschnittstelle
# ==============================================================================

module_main() {
    local do_sysctl=0 do_swap=0 do_journald=0 done_count=0
    local requested=0
    local done_parts=""

    config_bool TUNING_SYSCTL && do_sysctl=1
    config_bool TUNING_SWAP && do_swap=1
    config_bool TUNING_JOURNALD && do_journald=1

    if [ "$do_sysctl" = "0" ] && [ "$do_swap" = "0" ] && [ "$do_journald" = "0" ]; then
        skip "Weder TUNING_SYSCTL noch TUNING_SWAP noch TUNING_JOURNALD gesetzt."
        return 1
    fi

    # Wie viele Teile wurden angefordert? Der Erfolgstext und der
    # Rückgabewert beziehen sich darauf - nicht auf eine feste Zahl 3.
    [ "$do_sysctl" = "1" ] && requested=$((requested + 1))
    [ "$do_swap" = "1" ] && requested=$((requested + 1))
    [ "$do_journald" = "1" ] && requested=$((requested + 1))

    if [ "$do_sysctl" = "1" ]; then
        info "Setze sysctl-Werte..."
        if tuning_apply_sysctl; then
            done_count=$((done_count + 1))
            done_parts="${done_parts:+$done_parts, }sysctl"
        fi
    fi

    if [ "$do_swap" = "1" ]; then
        echo ""
        info "Pruefe Swap..."
        if tuning_apply_swap; then
            done_count=$((done_count + 1))
            done_parts="${done_parts:+$done_parts, }Swap"
        fi
    fi

    if [ "$do_journald" = "1" ]; then
        echo ""
        info "Begrenze journald..."
        if tuning_apply_journald; then
            done_count=$((done_count + 1))
            done_parts="${done_parts:+$done_parts, }journald"
        fi
    fi

    echo ""
    if [ "$done_count" -eq "$requested" ]; then
        success "System-Tuning abgeschlossen - alle $requested Teile eingerichtet: $done_parts"
    else
        warning "System-Tuning abgeschlossen - $done_count von $requested Teilen eingerichtet: $done_parts"
        [ "$done_count" -eq 0 ] && info "Kein Teil wurde eingerichtet."
        # Mindestens ein angeforderter Teil ist fehlgeschlagen - das ist ein
        # echter Fehler und kein "nicht anwendbar".
        return 2
    fi
    return 0
}

module_status() {
    local parts=""

    if [ -f "$TUNING_SYSCTL_FILE" ]; then
        parts="${parts}sysctl"
    fi
    if tuning_any_swap_active; then
        parts="${parts:+, }Swap aktiv"
    fi
    if [ -f "$TUNING_JOURNALD_FILE" ]; then
        local maxuse
        maxuse=$(awk -F= '/^SystemMaxUse=/ {print $2}' "$TUNING_JOURNALD_FILE" 2>/dev/null)
        [ -n "$maxuse" ] || maxuse="?"
        parts="${parts:+, }journald ${maxuse}"
    fi

    if [ -z "$parts" ]; then
        echo "nichts eingerichtet"
    else
        echo "${parts# }"
    fi
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|IST|SOLL" aus und sonst nichts.
# Bewertet wird nur, was die Konfiguration anfordert - ein nicht gesetzter
# Schalter ist kein Ziel und damit keine Abweichung.
#
# Die sysctl-Werte werden gegen den EFFEKTIVEN Wert geprueft
# ("sysctl -n <key>"), nicht nur gegen das Vorhandensein der Datei: eine
# Datei kann existieren, während der Wert durch eine andere Datei
# ueberschrieben wird.
module_audit() {
    local do_sysctl=0 do_swap=0 do_journald=0 missing=""
    local line key value effective

    config_bool TUNING_SYSCTL && do_sysctl=1
    config_bool TUNING_SWAP && do_swap=1
    config_bool TUNING_JOURNALD && do_journald=1

    if [ "$do_sysctl" = "1" ]; then
        if [ ! -f "$TUNING_SYSCTL_FILE" ]; then
            missing="sysctl-Datei"
        else
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                key="${line%%=*}"
                key="${key// /}"
                value="${line#*=}"
                value="${value// /}"

                effective="$(tuning_sysctl_effective "$key" 2>/dev/null)"
                if [ "$effective" != "$value" ]; then
                    missing="${missing}${missing:+, }$key ist '$effective' statt $value"
                fi
            done <<< "$(tuning_sysctl_plan)"
        fi
    fi

    if [ "$do_swap" = "1" ] && ! tuning_any_swap_active; then
        missing="${missing}${missing:+, }aktiver Swap"
    fi

    if [ "$do_journald" = "1" ]; then
        if [ ! -f "$TUNING_JOURNALD_FILE" ]; then
            missing="${missing}${missing:+, }journald-Limit"
        elif ! grep -q '^SystemMaxUse=' "$TUNING_JOURNALD_FILE" 2>/dev/null; then
            missing="${missing}${missing:+, }SystemMaxUse"
        fi
    fi

    if [ "$do_sysctl" = "0" ] && [ "$do_swap" = "0" ] && [ "$do_journald" = "0" ]; then
        echo "info|kein Tuning angefordert|TUNING_SYSCTL, TUNING_SWAP und TUNING_JOURNALD sind nicht gesetzt"
        return 0
    fi

    if [ -n "$missing" ]; then
        echo "abweichung|fehlt: ${missing}|sysctl-Werte, aktiver Swap und journald-Limit gesetzt"
        return 0
    fi

    echo "ok|sysctl, Swap und journald-Limit eingerichtet"
    return 0
}