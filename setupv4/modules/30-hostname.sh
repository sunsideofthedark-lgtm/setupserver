#!/bin/bash
# ==============================================================================
# Modul: hostname
# ==============================================================================
# Setzt den Server-Hostnamen und pflegt den passenden Eintrag in /etc/hosts nach.
# Ohne diesen Abgleich löst der Server nach einem Neustart seinen eigenen Namen
# unter Umständen nicht mehr sauber auf.
#
# Config:
#   SET_HOSTNAME     - Hostname setzen (Default true)
#   SERVER_HOSTNAME  - Ziel-Hostname; leer = nachfragen bzw. Hostname behalten
# ==============================================================================

MODULE_ID="hostname"
MODULE_NAME="Server-Hostname"
MODULE_DESC="Hostname setzen und /etc/hosts entsprechend anpassen"
MODULE_ORDER=30
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("system")

# Ziel-Hostname - von der Hilfsfunktion gesetzt (bewusst global, damit kein
# Command-Substitution die Ausgaben der Fragefunktionen verschluckt).
NEW_HOSTNAME=""

# Die Datei mit den Hosts-Einträgen. Überschreibbar, damit die Tests ohne
# Eingriff in /etc/hosts arbeiten können.
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"

# Fragt interaktiv nach einem neuen Hostnamen. Die Schleife entspricht dem
# Original: leere Eingabe und ungültige Namen werden erneut nachgefragt.
hostname_ask_new() {
    local current="$1"

    while true; do
        if ! ask_value "Bitte geben Sie den neuen Hostname ein" "" NEW_HOSTNAME; then
            return 1
        fi
        debug "Benutzer-Eingabe für neuen Hostname: '$NEW_HOSTNAME'"

        if [ -z "$NEW_HOSTNAME" ]; then
            warning "Hostname darf nicht leer sein."
            continue
        fi

        if [ "$NEW_HOSTNAME" = "$current" ]; then
            warning "Neuer Hostname ist identisch mit dem aktuellen Hostname."
            return 0
        fi

        if validate_hostname "$NEW_HOSTNAME"; then
            return 0
        fi

        error "Ungültiger Hostname: '$NEW_HOSTNAME'"
        warning "Hostname-Regeln:"
        warning "• Nur Buchstaben (a-z), Zahlen (0-9) und Bindestriche (-)"
        warning "• Muss mit Buchstabe oder Zahl beginnen und enden"
        warning "• Maximal 63 Zeichen lang"
        warning "• Keine aufeinanderfolgenden Bindestriche"
    done
}

# Schreibt den /etc/hosts-Eintrag für den neuen Hostnamen.
#
# Die alte Implementation ersetzte die GESAMTE Zeile - damit gingen die
# statische IP und alle Aliase verloren: aus "10.0.0.5 myserver othername"
# wurde "127.0.1.1 myserver". Jetzt wird der Ist-Zustand geparst:
#
#   - die 127.0.1.1-Zeile behält ihre IP und ihre Namensliste; der alte
#     Hostname verschwindet, der neue kommt dazu
#   - steht der neue Hostname auf einer anderen IP, wird er dort entfernt
#     und bekommt eine eigene Zeile "127.0.1.1 <name>"
#
# Rückgabe: 0 = /etc/hosts aktualisiert
#            1 = Fehler
hostname_update_hosts() {
    local name="$1"
    local old="$2"
    local file="$HOSTS_FILE"
    local tmp line ip rest n
    local saw_loopback=0 has_name=0 removed
    local -a names=() newnames=()

    tmp="$(mktemp)" || {
        error "Temporäre Datei konnte nicht angelegt werden."
        return 1
    }

    : > "$tmp"

    while IFS= read -r line || [ -n "$line" ]; do
        # Kommentar- und Leerzeilen unveraendert uebernehmen
        if [ -z "${line//[[:space:]]/}" ] || [[ "$line" =~ ^[[:space:]]*# ]]; then
            printf '%s\n' "$line" >> "$tmp"
            continue
        fi

        read -r ip rest <<< "$line"
        names=()
        read -ra names <<< "$rest"

        if [ "$ip" = "127.0.1.1" ]; then
            # Die kanonische Loopback-Zeile: die IP bleibt, der alte
            # Hostname verschwindet, alle anderen Namen bleiben erhalten.
            saw_loopback=1
            newnames=()
            for n in "${names[@]}"; do
                [ -n "$n" ] || continue
                [ "$n" = "$old" ] && continue
                newnames+=("$n")
            done
            if [ ${#newnames[@]} -gt 0 ]; then
                printf '127.0.1.1 %s\n' "${newnames[*]}" >> "$tmp"
            else
                printf '127.0.1.1\n' >> "$tmp"
            fi
            continue
        fi

        # Andere IP: kommt der neue Hostname dort vor, wird er entfernt -
        # die IP und die anderen Namen dieser Zeile bleiben erhalten.
        newnames=()
        removed=0
        for n in "${names[@]}"; do
            [ -n "$n" ] || continue
            if [ "$n" = "$name" ]; then
                removed=1
                continue
            fi
            newnames+=("$n")
        done

        if [ "$removed" = "1" ]; then
            if [ ${#newnames[@]} -gt 0 ]; then
                printf '%s %s\n' "$ip" "${newnames[*]}" >> "$tmp"
            else
                printf '%s\n' "$ip" >> "$tmp"
            fi
            continue
        fi

        printf '%s\n' "$line" >> "$tmp"
    done < "$file"

    # Steht der neue Hostname schon auf der 127.0.1.1-Zeile, ist er
    # gesetzt. Andernfalls bekommt er eine eigene Zeile.
    if [ "$saw_loopback" = "1" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            if [[ "$line" =~ ^127\.0\.1\.1[[:space:]]+ ]] \
               && [[ " $line " == *" $name "* ]]; then
                has_name=1
                break
            fi
        done < "$tmp"
    fi

    if [ "$has_name" = "0" ]; then
        printf '127.0.1.1 %s\n' "$name" >> "$tmp"
    fi

    if ! cat "$tmp" > "$file"; then
        error "/etc/hosts konnte nicht geschrieben werden."
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
    return 0
}

# Holt die letzte Sicherung von /etc/hosts zurueck.
hostname_restore_hosts() {
    local file="$HOSTS_FILE"
    local backup_dir="${BACKUP_DIR:-/var/backups/serversetup}"
    local newest

    newest=$(ls -1t "$backup_dir"/$(echo "$file" | tr '/' '_').*.bak 2>/dev/null | head -n1)
    if [ -z "$newest" ]; then
        error "Keine Sicherung für $file gefunden - bitte manuell prüfen!"
        return 1
    fi

    if cp -p "$newest" "$file" 2>/dev/null; then
        success "/etc/hosts aus $newest wiederhergestellt."
        return 0
    fi

    error "Wiederherstellung von /etc/hosts fehlgeschlagen!"
    return 1
}

hostname_apply() {
    local current="$1"
    local new="$2"

    info "Ändere Hostname von '$current' zu '$new'..."

    # Backup von /etc/hosts erstellen
    create_backup "$HOSTS_FILE"

    debug "Ausführung: hostnamectl set-hostname '$new'"
    if ! run_cmd hostnamectl set-hostname "$new"; then
        error "Hostname-Änderung fehlgeschlagen"
        return 1
    fi

    # /etc/hosts aktualisieren
    debug "Aktualisiere /etc/hosts"

    if ! hostname_update_hosts "$new" "$current"; then
        error "Aktualisierung von /etc/hosts fehlgeschlagen - die Datei wird zurückgerollt."
        hostname_restore_hosts
        return 1
    fi

    # Der neue Hostname muss in /etc/hosts stehen. Geprüft wird deshalb auf
    # den Hostnamen selbst - eine 127.0.1.1-Zeile, die einen anderen Namen
    # trägt (z. B. "localhost" oder den alten Hostnamen), löst den Server
    # nicht unter dem neuen Namen auf.
    if ! grep -qE "(^|[[:space:]])${new}([[:space:]]|$)" "$HOSTS_FILE" 2>/dev/null; then
        error "Der neue Hostname '$new' steht nicht in /etc/hosts - die Datei wird zurückgerollt."
        hostname_restore_hosts
        return 1
    fi

    success "Hostname wurde erfolgreich auf '$new' geändert."
    warning "Neustart erforderlich, damit alle Änderungen wirksam werden."
    return 0
}

module_main() {
    local current

    if ! config_bool SET_HOSTNAME; then
        skip "SET_HOSTNAME ist nicht gesetzt - Hostname bleibt unverändert."
        return 1
    fi

    current=$(hostname)
    info "Aktueller Hostname: $current"
    debug "Aktueller Hostname: $current"

    # Aus der Config gesetzter Hostname hat Vorrang vor der Rückfrage
    NEW_HOSTNAME="$(config_get SERVER_HOSTNAME "")"

    if [ -z "$NEW_HOSTNAME" ]; then
        if [ "$NON_INTERACTIVE" = "1" ]; then
            skip "SERVER_HOSTNAME ist nicht gesetzt - nicht-interaktiver Modus ohne Ziel-Hostname."
            return 1
        fi

        if ! ask_yes_no "Soll der Server-Hostname geändert werden?" "n"; then
            warning "Hostname-Konfiguration übersprungen."
            return 0
        fi

        hostname_ask_new "$current" || return 2
    else
        if ! validate_hostname "$NEW_HOSTNAME"; then
            error "Ungültiger Hostname aus der Config: '$NEW_HOSTNAME'"
            return 2
        fi
    fi

    if [ -n "$NEW_HOSTNAME" ] && [ "$NEW_HOSTNAME" != "$current" ]; then
        hostname_apply "$current" "$NEW_HOSTNAME" || return 2
    else
        warning "Kein gültiger Hostname eingegeben oder Hostname unverändert."
    fi

    return 0
}

module_status() {
    local current target
    current="$(hostname 2>/dev/null || echo unbekannt)"
    target="$(config_get SERVER_HOSTNAME "")"

    if [ -z "$target" ]; then
        echo "aktuell: $current"
    elif [ "$target" = "$current" ]; then
        echo "aktuell: $current"
    else
        echo "aktuell: $current, Ziel: $target"
    fi
}

# Ziel: der gesetzte Hostname entspricht SERVER_HOSTNAME aus der Config.
module_audit() {
    local current target
    current="$(hostname 2>/dev/null || echo unbekannt)"
    target="$(config_get SERVER_HOSTNAME "")"

    if [ -z "$target" ]; then
        echo "info|Hostname $current|SERVER_HOSTNAME ist nicht in der Config gesetzt"
        return 0
    fi

    if [ "$target" = "$current" ]; then
        echo "ok|Hostname $target"
    else
        echo "abweichung|aktuell: $current|Hostname $target"
    fi
    return 0
}
