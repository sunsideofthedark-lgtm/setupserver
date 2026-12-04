#!/bin/bash
# ==============================================================================
# Modul: root-disable
# ==============================================================================
# Letzte Härtungsstufe: der Root-Account wird für den Login gesperrt, die
# sudoers-Regeln werden verschärft und alte sudoers-Dateien mit Wildcards
# werden entfernt.
#
# VORAUSSETZUNG: Es muss ein nicht-root Benutzer existieren, der sudo benutzen
# kann, und PermitRootLogin muss auf "no" oder "prohibit-password" stehen.
# Beides prueft das Modul selbst, bevor es den Root-Account sperrt - es
# verlaesst sich nicht darauf, dass das Benutzermodul gelaufen ist. Wer sich
# hier aussperrt, kommt nur noch ueber die Konsole zurueck.
#
# SICHERHEIT: Die sudoers-Datei wird vor dem Schreiben gesichert, mit
# 'visudo -c' geprüft und bei einem Syntaxfehler aus der Sicherung
# zurückgerollt.
#
# Config:
#   DISABLE_ROOT_LOGIN - Root-Login deaktivieren (Default true)
# ==============================================================================

MODULE_ID="root-disable"
MODULE_NAME="Root-Deaktivierung"
MODULE_DESC="Sperrt den Root-Account, verschärft sudo und räumt alte sudoers-Dateien auf"
MODULE_ORDER=98
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("sicherheit")

ROOTDIS_SECURITY_FILE="/etc/sudoers.d/90-admin-security"

# Prüft, ob ein Nicht-Root-Benutzer existiert, der sudo benutzen kann.
#
# Ohne diesen Benutzer wäre der Server nach dem Sperren von root über die
# Konsole nicht mehr erreichbar - wer keinen zweiten Zugang hat, muss den
# Server neu aufsetzen. Geprüft werden die sudoers-Dateien und die
# Mitgliedschaft in den Admin-Gruppen (sudo auf Debian/Ubuntu, wheel auf
# RHEL, admin auf SUSE).
rootdis_sudo_user() {
    local user group members

    # 1. Ein Benutzer, der in sudoers oder in einer sudoers.d-Datei direkt
    #    sudo benutzen darf. Gruppen-Eintraege ("%sudo") werden hier
    #    bewusst nicht genommen - die laufen ueber die Gruppen-Pruefung.
    for user in $(grep -hoE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_-]*[[:space:]]+ALL=' \
            /etc/sudoers /etc/sudoers.d/* 2>/dev/null | awk '{print $1}' | sort -u); do
        [ "$user" = "root" ] && continue
        id -u "$user" >/dev/null 2>&1 || continue
        echo "$user"
        return 0
    done

    # 2. Mitglieder der Admin-Gruppen.
    for group in sudo wheel admin; do
        getent group "$group" >/dev/null 2>&1 || continue
        members="$(getent group "$group" 2>/dev/null | cut -d: -f4 | tr ',' ' ')"
        for user in $members; do
            [ -z "$user" ] && continue
            [ "$user" = "root" ] && continue
            id -u "$user" >/dev/null 2>&1 || continue
            echo "$user"
            return 0
        done
    done

    return 1
}

# Der wirksame Wert von PermitRootLogin.
#
# "sshd -T" liefert die wirksame Konfiguration - inklusive aller
# Include-Dateien und der Voreinstellungen. Ohne sshd -T wird die Datei
# ausgewertet (die erste Angabe gewinnt, wie bei sshd auch).
rootdis_permit_root_login() {
    local value=""

    if command -v sshd >/dev/null 2>&1; then
        value="$(sshd -T 2>/dev/null | grep -i '^permitrootlogin' | head -n1 | awk '{print tolower($2)}')"
    fi

    if [ -z "$value" ]; then
        value="$(grep -ihE '^[[:space:]]*PermitRootLogin[[:space:]]+' \
            /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
            | head -n1 | awk '{print tolower($2)}')"
    fi

    # Ist der Wert nirgends gesetzt, gilt der Vorgabewert von OpenSSH:
    # "prohibit-password" (Key-Login fuer root bleibt moeglich).
    [ -n "$value" ] || value="prohibit-password"

    printf '%s' "$value"
}

# Prüft die Voraussetzungen für das Sperren des Root-Accounts.
#
# Beides muss stimmen:
#   * es gibt einen Nicht-Root-Benutzer mit sudo - sonst ist der Server
#     über die Konsole nicht mehr erreichbar, wenn root gesperrt ist
#   * PermitRootLogin steht auf "no" oder "prohibit-password" - sonst
#     bleibt root per SSH erreichbar und die Sperre waere unvollstaendig
rootdis_check_prerequisites() {
    local sudo_user permit

    if ! sudo_user="$(rootdis_sudo_user)" || [ -z "$sudo_user" ]; then
        error "Es existiert kein Nicht-Root-Benutzer mit sudo-Rechten."
        error "Der Root-Account wird NICHT gesperrt - der Server waere ueber die Konsole nicht mehr erreichbar."
        return 1
    fi
    info "Sudo-faehiger Benutzer gefunden: ${sudo_user}"

    permit="$(rootdis_permit_root_login)"
    case "$permit" in
        no|prohibit-password|without-password)
            debug "PermitRootLogin steht auf ${permit}."
            ;;
        *)
            error "PermitRootLogin steht auf '${permit}' (erwartet: no oder prohibit-password)."
            error "Der Root-Account wird NICHT gesperrt - das richtet das SSH-Haertungsmodul ein."
            return 1
            ;;
    esac

    return 0
}

# Schreibt die verschärften sudo-Defaults und prüft sie sofort mit visudo.
# Bei einem Syntaxfehler wird die Datei wieder entfernt - eine kaputte
# sudoers-Konfiguration darf unter keinen Umständen liegen bleiben.
rootdis_write_security_sudoers() {
    if [ ! -d /etc/sudoers.d ]; then
        warning "/etc/sudoers.d nicht vorhanden - sudo-Sicherheit wird übersprungen."
        return 1
    fi

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde schreiben: ${ROOTDIS_SECURITY_FILE}${C_RESET}" >&2
        return 0
    fi

    # Die Sicherung ist Pflicht: schlaegt sie fehl, wird nicht geschrieben.
    # Sonst stuende spaeter eine fehlerhafte Datei ohne Rueckbau-Möglichkeit
    # da - genau das vermeiden die Kommentare weiter unten.
    if ! create_backup "$ROOTDIS_SECURITY_FILE"; then
        error "Backup von ${ROOTDIS_SECURITY_FILE} fehlgeschlagen - die Datei wird nicht ueberschrieben."
        return 1
    fi

    cat > "$ROOTDIS_SECURITY_FILE" << 'EOF'
Defaults timestamp_timeout=15
Defaults passwd_timeout=5
Defaults pwfeedback
# Defaults logfile="/var/log/sudo.log" # Deaktiviert wegen Inkompatibilität mit manchen Sudo-Parsern (z.B. sudo-rs)
# Defaults log_input, log_output       # Deaktiviert wegen Inkompatibilität mit manchen Sudo-Parsern (z.B. sudo-rs)
EOF

    # sudo akzeptiert Dateien in sudoers.d nur mit den Rechten 0440 und
    # Besitz root - ohne das schlägt die Prüfung von sudo fehl.
    run_cmd chmod 0440 "$ROOTDIS_SECURITY_FILE"
    run_cmd chown root:root "$ROOTDIS_SECURITY_FILE"

    # Sudoers-Syntax für diese spezifische Datei prüfen
    if command -v visudo >/dev/null 2>&1 && ! visudo -c -f "$ROOTDIS_SECURITY_FILE" >/dev/null 2>&1; then
        error "Sudoers-Syntaxprüfung nach Schreiben von ${ROOTDIS_SECURITY_FILE} fehlerhaft! Konfiguration wird zurückgerollt..."
        # Nicht einfach löschen: eine zuvor gültige Datei mit gleichem Namen
        # wäre damit endgültig weg. Stattdessen die letzte Sicherung zurück.
        if ! rootdis_restore_security_sudoers; then
            rm -f "$ROOTDIS_SECURITY_FILE"
            warning "Keine Sicherung vorhanden - die fehlerhafte Datei wurde entfernt."
        fi
        return 1
    fi

    debug "Sudoers-Sicherheitskonfiguration geschrieben: $ROOTDIS_SECURITY_FILE"
    return 0
}

# Stellt die letzte Sicherung der sudoers-Datei wieder her. create_backup legt
# sie als "<BACKUP_DIR>/<pfad mit _>.<timestamp>.bak" ab. Gibt es keine
# Sicherung, wird nichts wiederhergestellt - dann muss die fehlerhafte Datei
# entfernt werden, damit keine kaputte sudoers-Konfiguration liegen bleibt.
rootdis_restore_security_sudoers() {
    local backup_dir="${BACKUP_DIR:-/var/backups/serversetup}"
    local prefix newest

    prefix="$(echo "$ROOTDIS_SECURITY_FILE" | tr '/' '_')"

    # Die neueste Sicherung ermitteln. Bewusst mit "find" und nicht mit
    # "ls -1t": die Ausgabe von ls ist nicht eindeutig, wenn der Name
    # Leerzeichen enthaelt - dann waere $newest mehrzeilig und "cp" wuerde
    # stillschweigend scheitern.
    newest="$(find "$backup_dir" -maxdepth 1 -type f -name "${prefix}.*.bak" \
        -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n1 | cut -d' ' -f2-)"

    if [ -z "$newest" ]; then
        debug "Keine Sicherung für $ROOTDIS_SECURITY_FILE unter $backup_dir gefunden."
        return 1
    fi

    if cp -p "$newest" "$ROOTDIS_SECURITY_FILE" 2>/dev/null; then
        success "Sudoers-Datei aus $newest wiederhergestellt."
        return 0
    fi

    error "Wiederherstellung der Sudoers-Datei fehlgeschlagen!"
    return 1
}

# Entfernt die alten sudoers-Dateien mit Wildcards (91-*-srv).
#
# Jede Datei wird vorher gesichert und ihr Inhalt protokolliert - die
# Dateien enthalten Rechtevergaben, ihr Inhalt gehört nicht ungefragt weg.
rootdis_cleanup_wildcard_sudoers() {
    local file

    for file in /etc/sudoers.d/91-*-srv; do
        [ -f "$file" ] || continue

        if ! create_backup "$file"; then
            warning "Backup von ${file} fehlgeschlagen - die Datei bleibt erhalten."
            continue
        fi

        log_action "ROOT_DISABLE" "removing wildcard sudoers file: $file"
        debug "Inhalt von ${file}: $(tr '\n' ' ' < "$file" 2>/dev/null)"
        run_cmd rm -f "$file"
    done

    return 0
}

module_main() {
    if ! config_bool DISABLE_ROOT_LOGIN; then
        skip "DISABLE_ROOT_LOGIN ist nicht gesetzt - Root-Account bleibt aktiv."
        warning "⚠️  Root-Benutzer bleibt aktiv - Sicherheitsrisiko!"
        return 1
    fi

    echo ""
    info "Deaktiviere Root-Benutzer für maximale Sicherheit..."

    # --- Voraussetzungen prüfen ---
    # Ohne zweiten Zugang sperrt sich der Benutzer sonst aus: über die
    # Konsole ist root dann nicht mehr erreichbar. "sshd -t" am Ende
    # prueft nur die Syntax - nicht, ob root danach noch hineinkommt.
    if ! rootdis_check_prerequisites; then
        skip "Root-Account bleibt aktiv - die Voraussetzungen für die Sperre fehlen."
        return 1
    fi

    # --- Root-Account sperren (verhindert Login) ---
    debug "Sperre Root-Account"
    if ! run_cmd usermod --lock root; then
        error "Root-Account-Sperrung fehlgeschlagen"
        return 2
    fi

    # --- Alte/fehlerhafte sudoers-Dateien mit Wildcards aufräumen ---
    # Dateien dieser Form gewähren pauschal Rechte und sind der häufigste
    # Grund für unbeabsichtigte Rechteausweitung.
    #
    # Vor dem Löschen wird jede Datei gesichert und protokolliert - die
    # Dateien enthalten Rechtevergaben, ihr Inhalt gehört also nicht
    # ungefragt weg.
    debug "Räume alte sudoers-Dateien auf"
    rootdis_cleanup_wildcard_sudoers

    # --- Erweiterte sudo-Konfiguration für bessere Sicherheit ---
    debug "Konfiguriere erweiterte sudo-Sicherheit"
    if ! rootdis_write_security_sudoers; then
        # Bewusst Abbruch: die weiteren Schritte würden die Sicherheitskonfiguration
        # in einem halb angewandten Zustand zurücklassen.
        error "Root-Deaktivierung abgebrochen - bitte sudoers-Dateien prüfen."
        return 2
    fi
    success "✅ Erweiterte sudo-Sicherheit konfiguriert"

    # --- Root-Passwort bewusst NICHT leeren ---
    # "usermod --lock" stellt dem Passwort-Hash ein "!" vor und sperrt den
    # Account damit vollständig. Ein leeres Passwortfeld wäre auf Ubuntu
    # (pam_unix.so nullok) ein Einfallstor: "su root" ginge dann ohne
    # Passwort. Das Lock von usermod genügt also aus.
    debug "Root-Account ist gesperrt - der Passwort-Hash bleibt unverändert."

    # --- SSH-Konfiguration validieren ---
    info "Validiere SSH-Konfiguration..."
    if ! run_cmd sshd -t; then
        error "SSH-Konfiguration ist fehlerhaft!"
        return 2
    fi

    success "✅ Root-Benutzer wurde sicher deaktiviert!"
    warning "🔒 SSH-Zugriff ist jetzt nur noch für Mitglieder der 'remotessh'-Gruppe möglich!"
    return 0
}

module_status() {
    local locked="frei"
    local sudoers="fehlt"

    # 'passwd -S root' meldet den Status im zweiten Feld (L = gesperrt)
    if passwd -S root 2>/dev/null | awk '{print $2}' | grep -q '^L'; then
        locked="gesperrt"
    fi

    if [ -f "$ROOTDIS_SECURITY_FILE" ]; then
        sudoers="aktiv"
    fi

    echo "Root ${locked}, sudoers ${sudoers}"
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|ZIELZUSTAND|BEGRUENDUNG" aus und sonst nichts:
# show_audit ruft diese Funktion per $( ) auf, jedes zusaetzliche Output wuerde
# die Tabelle zerreissen.
module_audit() {
    local locked="nein"
    local missing=""

    if ! config_bool DISABLE_ROOT_LOGIN; then
        echo "info|Root nicht angefordert|DISABLE_ROOT_LOGIN ist nicht gesetzt"
        return 0
    fi

    # 'passwd -S root' meldet den Status im zweiten Feld (L = gesperrt)
    passwd -S root 2>/dev/null | awk '{print $2}' | grep -q '^L' && locked="ja"

    [ "$locked" = "ja" ] || missing="Root-Sperre"
    [ -f "$ROOTDIS_SECURITY_FILE" ] || missing="${missing}${missing:+, }$(basename "$ROOTDIS_SECURITY_FILE")"

    if [ -n "$missing" ]; then
        # Feld 2 ist der Ist-Zustand, Feld 3 der Zielzustand - show_audit
        # druckt "ist: <Feld 2>" und "soll: <Feld 3>".
        echo "abweichung|fehlt: ${missing}|Root gesperrt, sudoers-Regel aktiv"
        return 0
    fi

    echo "ok|Root gesperrt, sudoers-Regel aktiv"
    return 0
}