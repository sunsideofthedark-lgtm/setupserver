#!/bin/bash
# ==============================================================================
# Modul: maintenance
# ==============================================================================
# Richtet die wiederkehrenden Wartungsaufgaben ein: Log-Rotation für die
# Systemlogs und ein täglicher Disk-Space-Cronjob, der bei vollen Partitionen
# eine Warnung ins Syslog schreibt.
#
# Beide Teile haben einen eigenen Schalter. Ist keiner gesetzt, ist das Modul
# nicht anwendbar.
#
# Config:
#   MAINTENANCE_LOGROTATE   - Log-Rotation konfigurieren (Default true)
#   MAINTENANCE_DISK_MONITOR - Disk-Space-Monitor + Cronjob (Default true)
# ==============================================================================

MODULE_ID="maintenance"
MODULE_NAME="System-Wartung"
MODULE_DESC="Log-Rotation und täglichen Disk-Space-Monitor per Cronjob einrichten"
MODULE_ORDER=97
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("wartung")

MAINT_LOGROTATE_FILE="/etc/logrotate.d/custom-server"
MAINT_DISK_SCRIPT="/usr/local/bin/disk-space-monitor.sh"
# Täglich um 02:00 - die Nacht ist der ruhigste Zeitpunkt für einen
# Festplattenlauf über alle Partitionen.
MAINT_DISK_CRON_JOB="0 2 * * * /usr/local/bin/disk-space-monitor.sh"
# Ohne MAILTO schickt cron die Ausgabe des Jobs als Mail an root. Der
# Monitor meldet ins Syslog - eine Mail am Tag wäre nur Lärm.
MAINT_DISK_CRON_MAILTO='MAILTO=""'

# Die Systemlogs, für die eine eigene Logrotate-Regel in Frage kommt. Welche
# davon wirklich eine eigene Regel braucht, entscheidet die Funktion
# maint_configure_logrotate zur Laufzeit - es kann bereits eine Regel geben.
MAINT_LOGROTATE_TARGETS="/var/log/auth.log /var/log/secure /var/log/messages"
MAINT_FAIL2BAN_LOG="/var/log/fail2ban.log"

# Wird die Logdatei bereits von einer bestehenden Logrotate-Regel betreut?
#
# Auf Ubuntu rotiert /etc/logrotate.d/rsyslog bereits /var/log/auth.log, auf
# RHEL /var/log/messages und /var/log/secure. Eine eigene Regel darüber würde
# dieselbe Datei ein zweites Mal rotieren - das verkürzt die Aufbewahrung und
# erzeugt unnötige I/O.
#
# Die eigene Datei des Moduls wird nicht mitgeprüft - sonst erkannte der
# zweite Lauf die eigene Regel als "bereits vorhanden".
maint_logrotate_covered() {
    local target="$1" file

    for file in /etc/logrotate.d/*; do
        [ -f "$file" ] || continue
        case "$file" in
            "$MAINT_LOGROTATE_FILE"|"$MAINT_LOGROTATE_FILE".*) continue ;;
        esac
        if grep -qF -- "$target" "$file" 2>/dev/null; then
            debug "Log-Rotation für ${target} ist bereits vorhanden (${file})."
            return 0
        fi
    done

    return 1
}

# Erzeugt eine Logrotate-Regel für eine Logdatei.
#
# $1 = Logdatei, $2 = Anzahl rotierter Dateien, $3 = maxage (leer = keins)
maint_logrotate_rule() {
    local target="$1" rotate="$2" maxage="${3:-}"

    printf '%s {\n' "$target"
    printf '    weekly\n'
    printf '    missingok\n'
    printf '    rotate %s\n' "$rotate"
    printf '    compress\n'
    printf '    delaycompress\n'
    printf '    notifempty\n'
    printf '    copytruncate\n'
    if [ -n "$maxage" ]; then
        printf '    maxage %s\n' "$maxage"
    fi
    printf '}\n'
}

# Log-Rotation für die Systemlogs
#
# Es wird nur ergänzt, was fehlt: eine bereits vorhandene Logrotate-Regel
# (etwa /etc/logrotate.d/rsyslog) bleibt allein für ihre Dateien zuständig.
maint_configure_logrotate() {
    local target tmp rules="" missing=0

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde schreiben: ${MAINT_LOGROTATE_FILE}${C_RESET}" >&2
        return 0
    fi

    for target in $MAINT_LOGROTATE_TARGETS; do
        if maint_logrotate_covered "$target"; then
            continue
        fi
        missing=1
        rules="${rules}$(maint_logrotate_rule "$target" "12" "365")"$'\n'
    done

    if ! maint_logrotate_covered "$MAINT_FAIL2BAN_LOG"; then
        missing=1
        rules="${rules}$(maint_logrotate_rule "$MAINT_FAIL2BAN_LOG" "8" "")"$'\n'
    fi

    create_backup "$MAINT_LOGROTATE_FILE"

    # Über eine Zwischendatei schreiben: so entsteht keine halbe Datei,
    # wenn der Schreibvorgang abbricht.
    tmp="$(mktemp "${MAINT_LOGROTATE_FILE}.XXXXXX" 2>/dev/null)" || tmp=""
    if [ -z "$tmp" ]; then
        error "Temporärdatei für die Logrotate-Regel konnte nicht angelegt werden."
        return 1
    fi

    {
        printf '# Log-Rotation des Server-Setups (setupv4, Modul 97).\n'
        printf '# Erzeugt am %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        if [ "$missing" = "0" ]; then
            printf '# Alle relevanten Logdateien werden bereits von bestehenden\n'
            printf '# Logrotate-Regeln betreut - es gibt keine eigene Regel.\n'
        fi
        printf '%s' "$rules"
    } > "$tmp" || {
        rm -f "$tmp"
        error "Logrotate-Regel konnte nicht in die Temporärdatei geschrieben werden."
        return 1
    }

    if ! cat "$tmp" > "$MAINT_LOGROTATE_FILE"; then
        rm -f "$tmp"
        error "Logrotate-Regel konnte nicht nach ${MAINT_LOGROTATE_FILE} geschrieben werden."
        return 1
    fi
    rm -f "$tmp"
    run_cmd chmod 644 "$MAINT_LOGROTATE_FILE"

    if [ "$missing" = "0" ]; then
        info "Alle relevanten Logdateien werden bereits rotiert - es wurde keine eigene Regel ergänzt."
    else
        debug "Log-Rotation geschrieben: $MAINT_LOGROTATE_FILE"
    fi
    return 0
}

# Erstellt das Monitoring-Skript für den Festplattenfüllstand
#
# Die Warnung geht ins Syslog (daemon.warning) - nicht per echo in die
# Cron-Mail. Im Syslog liegen auch die Firewall- und Fail2Ban-Meldungen;
# nur dort ist die Warnung überhaupt auffällig.
maint_write_disk_monitor() {
    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde schreiben: ${MAINT_DISK_SCRIPT}${C_RESET}" >&2
        return 0
    fi

    create_backup "$MAINT_DISK_SCRIPT"

    cat > "$MAINT_DISK_SCRIPT" << 'EOF'
#!/bin/bash
# Disk-Space-Monitor des Server-Setups (setupv4, Modul 97).
#
# Die Warnung geht ins Syslog (daemon.warning) und nicht per echo in die
# Cron-Mail - dort läge sie bei den Firewall- und Fail2Ban-Meldungen.
THRESHOLD=90

df -H | grep -vE '^Filesystem|tmpfs|cdrom' | awk '{ print $5 " " $1 }' | while read -r output; do
    usep=$(echo "$output" | awk '{ print $1 }' | cut -d'%' -f1)
    partition=$(echo "$output" | awk '{ print $2 }')
    case "$usep" in
        ''|*[!0-9]*) continue ;;
    esac
    if [ "$usep" -ge "$THRESHOLD" ]; then
        message="Partition ${partition} ist auf $(hostname) mit ${usep}% belegt ($(date))"
        if command -v logger >/dev/null 2>&1; then
            logger -p daemon.warning -t disk-space-monitor "$message"
        else
            echo "WARNING: $message"
        fi
    fi
done
EOF

    if ! run_cmd chmod +x "$MAINT_DISK_SCRIPT"; then
        return 1
    fi

    debug "Disk-Space-Monitor geschrieben: $MAINT_DISK_SCRIPT"
    return 0
}

# Stellt sicher, dass überhaupt ein Cron-Daemon vorhanden ist
#
# Wichtig: Fehlt der Cron-Daemon danach immer noch, wird das als Fehler
# gemeldet und nicht geschluckt. Vorher endete die Funktion immer mit 0 -
# der Disk-Monitor wurde dann als eingerichtet gemeldet, lief aber nie.
maint_ensure_cron() {
    if command -v crontab >/dev/null 2>&1; then
        return 0
    fi

    info "Installiere 'cron' Paket..."
    case "${OS_ID:-}" in
        centos|rhel|rocky|almalinux|fedora)
            install_package "cronie" || install_package "cron" || true
            ;;
        *)
            install_package "cron" || install_package "vixie-cron" || true
            ;;
    esac

    manage_service enable cron 2>/dev/null || manage_service enable crond 2>/dev/null || true
    manage_service start cron 2>/dev/null || manage_service start crond 2>/dev/null || true

    if command -v crontab >/dev/null 2>&1; then
        return 0
    fi

    error "Es ist weiterhin kein 'crontab' verfügbar - der Cronjob kann nicht eingetragen werden."
    return 1
}

# Trägt den Cronjob ein - ein bereits vorhandener Eintrag wird nicht verdoppelt
maint_install_cronjob() {
    local current_cron updated=0

    if ! command -v crontab >/dev/null 2>&1; then
        warning "crontab nicht verfügbar - Cronjob wurde nicht eingerichtet."
        return 1
    fi

    current_cron="$(crontab -l 2>/dev/null || true)"

    # Der Monitor meldet ins Syslog - eine Mail an root waere nur Laerm.
    # Die Zeile wird deshalb immer gesetzt.
    if ! printf '%s\n' "$current_cron" | grep -qxF "$MAINT_DISK_CRON_MAILTO"; then
        current_cron="${MAINT_DISK_CRON_MAILTO}"$'\n'"${current_cron}"
        updated=1
    fi

    # Auf die vollstaendige Job-Zeile matchen, nicht nur auf den Pfad: ein
    # auskommentierter Eintrag ("#0 2 * * * /usr/local/bin/disk-space-monitor.sh")
    # enthaelt den Pfad ebenfalls - der Job waere dann nie eingetragen und der
    # Disk-Monitor liefe nie.
    if ! printf '%s\n' "$current_cron" | grep -qxF "$MAINT_DISK_CRON_JOB"; then
        current_cron="${current_cron}"$'\n'"${MAINT_DISK_CRON_JOB}"
        updated=1
    fi

    if [ "$updated" != "1" ]; then
        debug "Cronjob für Disk-Space-Monitor existiert bereits."
        return 0
    fi

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] crontab-Eintrag: ${MAINT_DISK_CRON_JOB}${C_RESET}" >&2
        return 0
    fi

    if ! printf '%s\n' "$current_cron" | run_eval "crontab -"; then
        warning "Cronjob konnte nicht eingetragen werden."
        return 1
    fi

    debug "Cronjob für Disk-Space-Monitor hinzugefügt."
    return 0
}

module_main() {
    local do_logrotate=0 do_disk=0

    config_bool MAINTENANCE_LOGROTATE && do_logrotate=1
    config_bool MAINTENANCE_DISK_MONITOR && do_disk=1

    if [ "$do_logrotate" = "0" ] && [ "$do_disk" = "0" ]; then
        skip "Weder MAINTENANCE_LOGROTATE noch MAINTENANCE_DISK_MONITOR gesetzt."
        return 1
    fi

    # --- Log-Rotation ---
    if [ "$do_logrotate" = "1" ]; then
        info "Konfiguriere Log-Rotation..."
        install_package "logrotate" || warning "logrotate konnte nicht installiert werden."
        if ! maint_configure_logrotate; then
            return 2
        fi
        success "Log-Rotation für Systemlogs konfiguriert."
    fi

    # --- Disk-Space-Monitoring ---
    if [ "$do_disk" = "1" ]; then
        echo ""
        info "Erstelle Disk-Space-Monitoring..."
        if ! maint_write_disk_monitor; then
            return 2
        fi

        maint_ensure_cron || {
            error "Der Cron-Daemon fehlt - der Disk-Space-Monitor kann nicht eingerichtet werden."
            return 2
        }

        if ! maint_install_cronjob; then
            # Der Cronjob IST die Einrichtung - ohne ihn laeuft der Monitor
            # nie. Das wird als Fehler gemeldet und nicht als Warnung:
            # sonst glaubt der Benutzer, der Disk-Monitor laeufe taeglich.
            error "Der Cronjob fuer den Disk-Space-Monitor konnte nicht eingetragen werden."
            return 2
        fi

        success "Disk-Space-Monitor eingerichtet (Cronjob täglich 02:00)."
    fi

    echo ""
    success "System-Wartung konfiguriert."
    return 0
}

module_status() {
    local parts=""

    [ -f "$MAINT_LOGROTATE_FILE" ] && parts="${parts} Logrotation"
    [ -x "$MAINT_DISK_SCRIPT" ] && parts="${parts} Disk-Monitor"

    if crontab -l 2>/dev/null | grep -qxF "$MAINT_DISK_CRON_JOB"; then
        parts="${parts} (Cronjob 02:00 aktiv)"
    fi

    if [ -z "$parts" ]; then
        echo "nichts eingerichtet"
        return 0
    fi

    echo "${parts# }"
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|ZIELZUSTAND|BEGRUENDUNG" aus und sonst nichts:
# show_audit ruft diese Funktion per $( ) auf, jedes zusaetzliche Output wuerde
# die Tabelle zerreissen.
# Bewertet wird nur, was die Konfiguration anfordert - ein nicht gesetzter
# Schalter ist kein Ziel und damit keine Abweichung.
module_audit() {
    local do_logrotate=0 do_disk=0
    local missing=""

    config_bool MAINTENANCE_LOGROTATE && do_logrotate=1
    config_bool MAINTENANCE_DISK_MONITOR && do_disk=1

    if [ "$do_logrotate" = "1" ] && [ ! -f "$MAINT_LOGROTATE_FILE" ]; then
        missing="Logrotation"
    fi

    if [ "$do_disk" = "1" ]; then
        if [ ! -x "$MAINT_DISK_SCRIPT" ]; then
            missing="${missing}${missing:+, }Monitor-Skript"
        elif ! crontab -l 2>/dev/null | grep -qxF "$MAINT_DISK_CRON_JOB"; then
            missing="${missing}${missing:+, }Disk-Monitor-Cronjob"
        fi
    fi

    if [ "$do_logrotate" = "0" ] && [ "$do_disk" = "0" ]; then
        echo "info|Keine Wartung angefordert|MAINTENANCE_LOGROTATE und MAINTENANCE_DISK_MONITOR sind nicht gesetzt"
        return 0
    fi

    if [ -n "$missing" ]; then
        # Feld 2 ist der Ist-Zustand, Feld 3 der Zielzustand - show_audit
        # druckt "ist: <Feld 2>" und "soll: <Feld 3>".
        echo "abweichung|fehlt: ${missing}|Logrotation und Disk-Monitor-Cronjob (02:00) aktiv"
        return 0
    fi

    echo "ok|Logrotation und Disk-Monitor-Cronjob (02:00) aktiv"
    return 0
}