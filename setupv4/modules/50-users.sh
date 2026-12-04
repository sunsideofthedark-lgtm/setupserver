#!/bin/bash
# ==============================================================================
# Modul: users
# ==============================================================================
# Legt den administrativen Benutzer an, richtet seinen SSH-Schlüssel ein und
# konfiguriert die Verzeichnisse, in denen er ohne sudo arbeiten kann:
#
#   ~/projects, ~/scripts, ~/backups   Arbeitsverzeichnisse
#   /srv, /opt                         Gruppenberechtigungen (Modus 2775)
#
# Optional: ein gesperrter Backup-Benutzer (nur SSH-Key) und ein geteiltes
# Verzeichnis für mehrere administrative Benutzer.
#
# Die SFTP-Sudoers-Regel macht Modul 55 - dieses Modul ruft sie NICHT auf.
#
# Exportiert für nachfolgende Module:
#   NEW_USER    - der angelegte bzw. ausgewählte Admin-Benutzer
#   LOGIN_USER  - der Benutzer, für den der SSH-Zugang einzurichten ist
#   ADMIN_USER  - der Admin-Benutzer zur Laufzeit. Nachfolgende Module
#                 (55-sftp-sudoers, 80-docker, 94-git-ssh) brauchen ihn zur
#                 Laufzeit: ohne diesen Export wird z. B. "sftp-sudoers" als
#                 "fehlende Konfiguration" übersprungen, obwohl der
#                 Benutzer gerade angelegt wurde.
#
# Config:
#   ADMIN_USER         - Benutzername des Admin-Accounts (Pflicht für nicht-interaktiv)
#   SSH_KEY_TYPE       - Typ des erzeugten Schlüssels (Default ed25519)
#   CREATE_BACKUP_USER - Backup-Benutzer anlegen (Default false)
#   DB_BACKUP_USER     - Name des Backup-Benutzers (Default dbbackup)
#   CREATE_SHARED_DIR  - geteiltes Verzeichnis einrichten (Default false)
#   SHARED_DIR         - Pfad des geteilten Verzeichnisses (Default /opt)
#   SHARED_GROUP       - Gruppe des geteilten Verzeichnisses (Default opt-admins)
# ==============================================================================

MODULE_ID="users"
MODULE_NAME="Benutzerverwaltung"
MODULE_DESC="Admin-Benutzer mit SSH-Schlüssel anlegen und /srv sowie /opt freigeben"
MODULE_ORDER=50
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("benutzer" "sicherheit")

# Vom Modul gesetzte Werte (bewusst global - alle Module werden in dieselbe
# Shell gesourct, die Namen sind deshalb mit users_ präfixt).
NEW_USER=""            # wird exportiert
LOGIN_USER=""          # wird exportiert
users_backup_created=0 # 1 = Backup-Benutzer wurde in diesem Lauf angelegt
users_backup_unusable=0 # 1 = Backup-Benutzer existiert, ist aber nicht nutzbar
users_passphrase=""    # nur während der Schlüsselerzeugung, danach unset

# ADMIN_USER setzt dieses Modul zur Laufzeit und exportiert es. Bewusst KEINE
# Initialisierung an dieser Stelle: die Datei wird nach dem Laden der Config
# gesourct - ein "ADMIN_USER=" hier würde den Config-Wert überschreiben und
# den interaktiven Zweig (Benutzer selbst wählen) unerreichbar machen.

# --- Hilfsfunktionen ---

users_user_exists() {
    id "$1" >/dev/null 2>&1
}

users_home_dir() {
    local home
    home=$(getent passwd "$1" 2>/dev/null | cut -d: -f6)
    if [ -z "$home" ]; then
        # Kein eval: der Benutzername wäre sonst eine Befehlsinjektion.
        # Der Fallback ist auf /home/<user> begrenzt.
        if [[ "$1" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]]; then
            home="/home/$1"
        fi
    fi
    echo "$home"
}

# Ergänzt einen öffentlichen SSH-Schlüssel in der authorized_keys-Datei.
#
# Bestehende Einträge werden niemals blind überschrieben: die Datei wird
# gelesen, der neue Schlüssel wird auf ein Duplikat geprüft und nur
# ergänzt. Nachgefragt wird nur bei einer echten Kollision - also wenn
# genau derselbe Schlüssel schon hinterlegt ist. Ein vorhandener Schlüssel
# mit anderem Schlüsselmaterial bleibt immer stehen.
#
# Rückgabe: 0 = Schlüssel hinterlegt (oder war schon vorhanden)
#            1 = Fehler
users_authorized_keys_add() {
    local user="$1"
    local home="$2"
    local pubkey="$3"
    local auth_keys="$home/.ssh/authorized_keys"
    local key_type key_blob dup_count tmp source_file

    # Auf eine Zeile normalisieren
    pubkey="$(printf '%s\n' "$pubkey" | head -n1 | tr -d '\r')"
    if [ -z "$pubkey" ]; then
        error "Leerer SSH-Schlüssel für '$user' - authorized_keys bleibt unverändert."
        return 1
    fi

    key_type="$(printf '%s\n' "$pubkey" | awk '{print $1}')"
    key_blob="$(printf '%s\n' "$pubkey" | awk '{print $2}')"

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde ${auth_keys} um den Schlüssel für '$user' ergänzen${C_RESET}" >&2
        return 0
    fi

    # Kollision prüfen: nur Schlüsseltyp und Schlüsselmaterial zählen, der
    # Kommentar darf abweichen.
    dup_count=0
    if [ -s "$auth_keys" ]; then
        dup_count="$(KEY_TYPE="$key_type" KEY_BLOB="$key_blob" awk '
            BEGIN { kt=ENVIRON["KEY_TYPE"]; kb=ENVIRON["KEY_BLOB"]; n=0 }
            /^[[:space:]]*#/ { next }
            {
                split($0, f, /[[:space:]]+/)
                if (f[1] == kt && f[2] == kb) n++
            }
            END { print n }
        ' "$auth_keys" 2>/dev/null)"
        case "$dup_count" in ''|*[!0-9]*) dup_count=0 ;; esac
    fi

    if [ "$dup_count" -gt 0 ]; then
        warning "Für '$user' ist dieser SSH-Schlüssel bereits hinterlegt."
        if ! ask_yes_no "Soll der bestehende Eintrag durch den neuen ersetzt werden?" "n"; then
            debug "Bestehender Eintrag in $auth_keys bleibt unverändert."
            return 0
        fi
    fi

    tmp="$(mktemp)" || {
        error "Temporäre Datei konnte nicht angelegt werden."
        return 1
    }

    source_file="$auth_keys"
    [ -f "$source_file" ] || source_file="/dev/null"

    KEY_TYPE="$key_type" KEY_BLOB="$key_blob" NEW_KEY="$pubkey" awk '
        BEGIN { kt=ENVIRON["KEY_TYPE"]; kb=ENVIRON["KEY_BLOB"]; nk=ENVIRON["NEW_KEY"]; found=0 }
        {
            line=$0
            if (found == 0 && line !~ /^[[:space:]]*#/) {
                split(line, f, /[[:space:]]+/)
                if (f[1] == kt && f[2] == kb) { print nk; found=1; next }
            }
            print line
        }
        END { if (found == 0) print nk }
    ' "$source_file" > "$tmp" 2>/dev/null

    if [ ! -s "$tmp" ]; then
        error "authorized_keys für '$user' konnte nicht zusammengestellt werden."
        rm -f "$tmp"
        return 1
    fi

    create_backup "$auth_keys"
    if ! cat "$tmp" > "$auth_keys"; then
        error "authorized_keys für '$user' konnte nicht geschrieben werden."
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"

    chmod 600 "$auth_keys" 2>/dev/null || true
    chown "$user:$user" "$auth_keys" 2>/dev/null || true
    debug "SSH-Schlüssel in $auth_keys hinterlegt (vorhandene Einträge bleiben erhalten)."
    return 0
}

# Setzt Eigentümer, Modus und ACL für ein gemeinsam genutztes Verzeichnis.
#
# Bewusst an genau EINER Stelle im Modul: /srv, /opt und das geteilte
# Verzeichnis wurden vorher an zwei Stellen mit unterschiedlichen Gruppen
# konfiguriert. Dadurch hing der Endzustand von der Ausführungsreihenfolge
# ab.
#
# Rückgabe: 0 = Rechte gesetzt
#            1 = Fehler
users_set_group_dir() {
    local dir="$1"
    local group="$2"

    # Der Gruppenname landet in einem Shell-Kommando (setfacl) - deshalb
    # wird er hier streng geprüft.
    if ! [[ "$group" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
        error "Ungültiger Gruppenname für '$dir': '$group'"
        return 1
    fi

    if ! run_cmd mkdir -p "$dir"; then
        error "Verzeichnis '$dir' konnte nicht angelegt werden."
        return 1
    fi
    if ! run_cmd chown "root:$group" "$dir"; then
        error "Gruppenzugehörigkeit von '$dir' konnte nicht gesetzt werden."
        return 1
    fi
    if ! run_cmd chmod 2775 "$dir"; then
        error "Rechte von '$dir' konnten nicht gesetzt werden."
        return 1
    fi
    if command -v setfacl &>/dev/null; then
        run_eval "setfacl -m g:$group:rwx,d:g:$group:rwx '$dir' 2>/dev/null || true"
    fi
    return 0
}

# Prüft den Pfad des geteilten Verzeichnisses.
#
# Ein ungeprüfter Pfad ist gefährlich: "chmod 2775 /" macht das
# Wurzelverzeichnis gruppen-schreibbar und weltlesbar, "chown
# root:opt-admins /etc" gibt der Admin-Gruppe /etc. Der Pfad wird deshalb
# normalisiert und gegen eine Positivliste geprüft.
#
# Symlinks werden bewusst nicht aufgelöst: sonst würde ein symlinked /opt
# (gibt es auf manchen Systemen) fälschlich abgelehnt.
users_shared_dir_valid() {
    local dir="$1"
    local normalized

    if [ -z "$dir" ]; then
        error "Der Pfad des geteilten Verzeichnisses darf nicht leer sein."
        return 1
    fi

    normalized="$(realpath -m -s -- "$dir" 2>/dev/null)" || normalized=""
    if [ -z "$normalized" ]; then
        error "Der Pfad '$dir' konnte nicht normalisiert werden."
        return 1
    fi

    case "$normalized" in
        /srv|/srv/*|/opt|/opt/*|/home|/home/*)
            ;;
        *)
            error "Der Pfad '$dir' (normalisiert: '$normalized') ist für ein geteiltes Verzeichnis nicht zulässig."
            warning "Erlaubt sind ausschließlich Pfade unter /srv, /opt und /home."
            return 1
            ;;
    esac

    if [ -L "$normalized" ]; then
        error "'$normalized' ist ein symbolischer Link - geteilte Verzeichnisse dürfen kein Symlink sein."
        return 1
    fi

    return 0
}

# Administrative Gruppe der Distribution
users_admin_group() {
    case "$OS_ID" in
        ubuntu|debian) echo "sudo" ;;
        *)             echo "wheel" ;;
    esac
}

# Dateiname des privaten Schlüssels zum gewählten Schlüsseltyp
users_key_suffix() {
    case "$1" in
        ed25519) echo "ed25519" ;;
        rsa)     echo "rsa" ;;
        ecdsa)   echo "ecdsa" ;;
        *)       echo "$1" ;;
    esac
}

# Erzeugt die SSH-Zugriffsgruppe - sie ist die Grundlage für AllowGroups
users_ensure_remotessh_group() {
    info "Erstelle spezielle SSH-Zugriffs-Gruppe 'remotessh'..."
    debug "Erstelle remotessh-Gruppe"

    if getent group remotessh >/dev/null 2>&1; then
        warning "Gruppe 'remotessh' existiert bereits."
        return 0
    fi

    if ! run_cmd groupadd remotessh; then
        error "Erstellung der remotessh-Gruppe fehlgeschlagen"
        return 1
    fi

    if [ "$DRY_RUN" = "1" ]; then
        success "Gruppe 'remotessh' würde erstellt."
    else
        success "Gruppe 'remotessh' wurde erstellt."
    fi
    return 0
}

# adduser gibt es nur auf Debian/Ubuntu und fragt dort interaktiv nach
# vollständigem Namen und Passwort ab - genau dieses Verhalten wird beibehalten.
#
# Im nicht-interaktiven Modus darf adduser NICHT interaktiv werden: ohne
# TTY fragt es endlos nach dem Passwort oder bricht bei EOF ab - das Modul
# meldet danach Erfolg, obwohl der Benutzer gar nicht existiert.
users_add_user() {
    local user="$1"

    if [ "$NON_INTERACTIVE" = "1" ]; then
        debug "Nicht-interaktiver Modus - Benutzer '$user' ohne Passwortabfrage anlegen"
        if command -v adduser >/dev/null 2>&1; then
            run_cmd adduser --disabled-password --gecos "" "$user"
        else
            run_cmd useradd -m -s /bin/bash "$user"
        fi
        return $?
    fi

    if command -v adduser >/dev/null 2>&1; then
        run_cmd adduser "$user"
    else
        run_cmd useradd -m -s /bin/bash "$user"
    fi
}

# Löscht einen Benutzer samt Home-Verzeichnis und aller Spuren
users_delete_user() {
    local user="$1"

    # Bestehenden Benutzer komplett löschen mit vollständiger Bereinigung
    debug "Lösche Benutzer '$user' und alle zugehörigen Daten"

    # Benutzer-Prozesse beenden (falls vorhanden)
    debug "Beende alle Prozesse von Benutzer '$user'"
    run_cmd pkill -u "$user" 2>/dev/null || true
    run_cmd sleep 1

    # Benutzer aus ALLEN Gruppen entfernen. Vorher wurden nur vier fest
    # verdrahtete Gruppen bereinigt - andere Mitgliedschaften (opt-admins,
    # docker, lxd) blieben in /etc/group stehen und der neu angelegte
    # Benutzer erbte deren Rechte.
    debug "Entferne Benutzer aus allen Gruppen"
    local group
    local user_groups=""
    user_groups="$(id -nG "$user" 2>/dev/null | tr ' ' '\n')"
    for group in $user_groups; do
        [ -z "$group" ] && continue
        # Die Primärgruppe kann nicht entfernt werden - gpasswd meldet
        # einen Fehler, das ist harmlos.
        run_cmd gpasswd -d "$user" "$group" 2>/dev/null || true
    done

    if [ "$DRY_RUN" != "1" ]; then
        # Benutzer und Home-Verzeichnis löschen
        if userdel -r "$user" 2>/dev/null; then
            success "Bestehender Benutzer '$user' wurde komplett gelöscht."
        else
            warning "Benutzer-Löschung teilweise fehlgeschlagen, bereinige manuell..."

            # Manuelle Bereinigung
            if [ -d "/home/$user" ]; then
                debug "Entferne Home-Verzeichnis manuell"
                rm -rf "/home/$user"
            fi

            # Mail-Spool bereinigen
            [ -f "/var/mail/$user" ] && rm -f "/var/mail/$user"
            [ -f "/var/spool/mail/$user" ] && rm -f "/var/spool/mail/$user"

            # Cron-Jobs bereinigen
            crontab -r -u "$user" 2>/dev/null || true
        fi
    fi

    # Sicherstellen, dass Benutzer nicht mehr existiert
    if users_user_exists "$user"; then
        error "Benutzer '$user' konnte nicht vollständig entfernt werden."
        return 1
    fi

    success "Alter Benutzer wurde erfolgreich bereinigt. Erstelle nun neuen Benutzer..."
    return 0
}

# Fragt den Namen des neu anzulegenden Benutzers ab und bereinigt einen
# eventuell vorhandenen Altbestand (Schleife wie im Original).
users_ask_new_username() {
    while true; do
        if ! ask_value "Bitte geben Sie den Benutzernamen für den neuen Benutzer ein" "" NEW_USER; then
            return 1
        fi
        debug "Benutzer-Eingabe für neuen Benutzer: '$NEW_USER'"

        if [ -z "$NEW_USER" ]; then
            warning "Benutzername darf nicht leer sein."
            continue
        fi

        if ! validate_username "$NEW_USER"; then
            error "Ungültiger Benutzername: '$NEW_USER'"
            warning "Benutzername-Regeln:"
            warning "• Nur Kleinbuchstaben (a-z), Zahlen (0-9), Unterstriche (_) und Bindestriche (-)"
            warning "• Muss mit Buchstabe oder Unterstrich beginnen"
            warning "• Maximal 32 Zeichen lang"
            warning "• Keine reservierten Systemnamen"
            continue
        fi

        if users_user_exists "$NEW_USER"; then
            warning "Benutzer '$NEW_USER' existiert bereits."
            if ask_yes_no "Soll der bestehende Benutzer gelöscht und neu erstellt werden?" "n"; then
                info "Lösche bestehenden Benutzer und erstelle ihn neu mit frischem SSH-Schlüssel..."
                users_delete_user "$NEW_USER" || return 1
            else
                error "Benutzererstellung abgebrochen."
                # Abbruch statt 'continue': die Schleife würde den
                # Benutzernamen erneut fragen und der Abbruch wäre damit
                # praktisch unmöglich.
                return 1
            fi
        fi

        break
    done
    return 0
}

users_ask_existing_username() {
    if ! ask_value "Bitte geben Sie den Namen eines existierenden sudo-Benutzers an, für den SSH konfiguriert werden soll" "" NEW_USER; then
        return 1
    fi
    debug "Benutzer-Eingabe für existierenden Benutzer: '$NEW_USER'"

    if ! users_user_exists "$NEW_USER"; then
        error "Benutzer '$NEW_USER' nicht gefunden."
        return 1
    fi
    return 0
}

users_ask_passphrase() {
    local confirm_input=""

    users_passphrase=""
    if [ "$NON_INTERACTIVE" = "1" ]; then
        info "SSH-Schlüssel wird ohne Passwort erstellt (für automatische Verbindungen)."
        return 0
    fi

    if ! ask_yes_no "Soll der SSH-Schlüssel mit einem Passwort geschützt werden?" "n"; then
        info "SSH-Schlüssel wird ohne Passwort erstellt (für automatische Verbindungen)."
        return 0
    fi

    info "Ein Passwort erhöht die Sicherheit, erfordert aber eine Eingabe bei jeder SSH-Verbindung."
    while true; do
        echo -e "${C_CYAN}SSH-Schlüssel Passwort eingeben: ${C_RESET}" >&2
        # EOF (Ctrl-D) oder geschlossenes stdin: abbrechen statt endlos
        # nachzufragen. Ohne diese Pruefung laeuft die Schleife bei leerer
        # Eingabe unendlich.
        if ! read -rs users_passphrase; then
            echo "" >&2
            error "Keine Eingabe mehr verfügbar (EOF) - Abfrage abgebrochen."
            return 1
        fi
        echo "" >&2
        echo -e "${C_CYAN}Passwort bestätigen: ${C_RESET}" >&2
        if ! read -rs confirm_input; then
            echo "" >&2
            error "Keine Eingabe mehr verfügbar (EOF) - Abfrage abgebrochen."
            return 1
        fi
        echo "" >&2

        if [ "$users_passphrase" != "$confirm_input" ]; then
            error "Passwörter stimmen nicht übereen."
            continue
        fi

        if [ ${#users_passphrase} -ge 8 ]; then
            success "Passwort akzeptiert."
            break
        fi

        error "Passwort muss mindestens 8 Zeichen lang sein."
    done

    unset confirm_input
    return 0
}

# Zeigt den erzeugten Schlüssel an und löscht den privaten Teil wieder
users_show_ssh_keys() {
    local user="$1"
    local home="$2"
    local key_file="$3"
    local private_key="$home/.ssh/$key_file"
    local public_key="$private_key.pub"

    if [ "$DRY_RUN" = "1" ] || [ ! -f "$private_key" ]; then
        warning "Schlüssel-Details werden im Trockenlauf nicht angezeigt (es wurde kein Schlüssel erzeugt)."
        return 0
    fi

    info "=== SSH-Schlüssel-Information ==="

    # PuTTY-ähnliche Darstellung
    echo -e "${C_BLUE}SSH-Schlüssel-Details (ähnlich PuTTY-Format):${C_RESET}"
    echo "============================================================"
    echo "Key-Type: $(awk '{print $1}' "$public_key" 2>/dev/null)"
    echo "OS: $OS_NAME"
    echo "Comment: ${user}@$(hostname)-$(date +%Y%m%d)"
    echo "Public-Key:"
    awk '{print $2}' "$public_key" | fold -w 64
    echo ""
    echo "Key-Fingerprint:"
    ssh-keygen -lf "$public_key"
    echo "Key-Randomart:"
    ssh-keygen -lvf "$public_key" | tail -n +2
    echo "============================================================"
    echo ""

    echo -e "${C_BLUE}Öffentlicher SSH-Schlüssel (für authorized_keys):${C_RESET}"
    echo "------------------------------------------------------------"
    cat "$public_key"
    echo "------------------------------------------------------------"
    echo ""

    echo -e "${C_BLUE}Privater SSH-Schlüssel (OpenSSH-Format):${C_RESET}"
    echo -e "${C_RED}⚠️ WARNUNG: Kopieren Sie diesen Schlüssel SOFORT an einen sicheren Ort!${C_RESET}"
    echo "------------------------------------------------------------"
    cat "$private_key"
    echo "------------------------------------------------------------"
    echo ""

    # Zusätzliche Informationen für Windows/PuTTY-Benutzer
    echo -e "${C_YELLOW}💡 Für Windows/PuTTY-Benutzer:${C_RESET}"
    echo "     1. Kopieren Sie den privaten Schlüssel (oben)"
    echo "     2. Speichern Sie ihn als Textdatei (z.B. server_key.pem)"
    echo "     3. Verwenden Sie PuTTYgen: Load → Conversions → Export OpenSSH key"
    echo "     4. Oder nutzen Sie den privaten Schlüssel direkt mit modernen SSH-Clients"
    echo ""

    warning "WICHTIG: Notieren oder kopieren Sie den privaten Schlüssel JETZT!"

    # Bei umgeleiteter Ausgabe (Pipe, Automation) existiert die einzige
    # Kopie des privaten Schluessels nur im Pipe-Puffer. Wird er trotzdem
    # geloescht, bleibt der Admin-Benutzer ohne nutzbaren Schluessel -
    # deshalb wird ohne Terminal nicht geloescht.
    if [ ! -t 1 ]; then
        warning "Ausgabe ist umgeleitet - der private Schlüssel wird deshalb NICHT gelöscht."
        warning "Bitte den privaten Schlüssel manuell entfernen: $private_key"
        return 0
    fi

    echo -e "${C_RED}Der private Schlüssel wird nach dieser Anzeige aus Sicherheitsgründen gelöscht!${C_RESET}"

    if ! confirm "Haben Sie den privaten Schlüssel gesichert und möchten fortfahren?" "n"; then
        error "Setup wird abgebrochen. Privater Schlüssel bleibt temporär erhalten."
        return 1
    fi

    # Privaten Schlüssel aus Home-Verzeichnis löschen (Sicherheit)
    debug "Lösche privaten Schlüssel aus Sicherheitsgründen"
    rm -f "$private_key"
    success "Privater Schlüssel wurde aus Sicherheitsgründen vom Server gelöscht."
    warning "Sie können sich nur noch mit dem kopierten privaten Schlüssel anmelden!"
    return 0
}

# Erzeugt das SSH-Schlüsselpaar, ohne die Passphrase als Argument zu
# übergeben.
#
# Warum das wichtig ist: "ssh-keygen -N <passphrase>" legt die Passphrase
# in der Prozessliste offen - jeder Prozess auf dem Server kann sie mit
# "ps -eo args" auslesen. Stattdessen wird die Passphrase in eine Datei mit
# restriktiven Rechten geschrieben und über SSH_ASKPASS an ssh-keygen
# gereicht. In der Prozessliste steht danach nur noch der Pfad der Datei.
#
# Damit askpass auf jeder unterstützten OpenSSH-Version benutzt wird:
#   - stdin kommt aus /dev/null (kein TTY) - ssh-keygen fragt dann den
#     askpass-Helfer statt das Terminal
#   - DISPLAY ist gesetzt - OpenSSH vor 8.4 benutzt askpass nur mit DISPLAY
#   - SSH_ASKPASS_REQUIRE=force - ab OpenSSH 8.4 wird askpass auch dann
#     benutzt, wenn ein Terminal vorhanden ist
#
# Rückgabe: 0 = Schlüssel erzeugt und nachweislich mit der Passphrase
#            geschützt
#            1 = Fehler
users_generate_ssh_key() {
    local user="$1"
    local home="$2"
    local key_type="$3"
    local key_file="$4"
    local comment="$5"
    local passphrase="$6"
    local key_path="$home/.ssh/$key_file"
    local tmpdir passfile wrongfile askpass rc=0

    if [ "$DRY_RUN" = "1" ]; then
        info "[Trockenlauf] würde SSH-Schlüsselpaar für '$user' erzeugen (Typ $key_type)."
        return 0
    fi

    if [ -z "$passphrase" ]; then
        # Ohne Passphrase gibt es nichts zu verbergen - das Argument ist leer.
        run_cmd ssh-keygen -t "$key_type" -f "$key_path" -N "" -C "$comment"
        return $?
    fi

    tmpdir="$(mktemp -d)" || {
        error "Temporäres Verzeichnis für die Schlüsselerzeugung konnte nicht angelegt werden."
        return 1
    }
    chmod 700 "$tmpdir"

    passfile="$tmpdir/passphrase"
    wrongfile="$tmpdir/pruefpassphrase"
    askpass="$tmpdir/askpass.sh"

    # printf ist ein Shell-Builtin - die Passphrase erscheint deshalb in
    # keiner Prozessliste.
    printf '%s\n' "$passphrase" > "$passfile"
    chmod 600 "$passfile"
    printf '%s\n' "setupv4-pruefpassphrase" > "$wrongfile"
    chmod 600 "$wrongfile"

    cat > "$askpass" << 'ASKPASS_ENDE'
#!/bin/sh
# Gibt die Passphrase aus der Datei aus, die in SSHPASS_FILE steht.
cat "$SSHPASS_FILE"
ASKPASS_ENDE
    chmod 700 "$askpass"

    DISPLAY="${DISPLAY:-:0}" \
    SSH_ASKPASS="$askpass" \
    SSH_ASKPASS_REQUIRE=force \
    SSHPASS_FILE="$passfile" \
        ssh-keygen -t "$key_type" -f "$key_path" -C "$comment" < /dev/null
    rc=$?

    if [ "$rc" -ne 0 ]; then
        error "SSH-Schlüssel-Generierung fehlgeschlagen"
        rm -f "$passfile" "$wrongfile" "$askpass"
        rmdir "$tmpdir" 2>/dev/null || true
        return 1
    fi

    # Gegenprobe 1: Mit der richtigen Passphrase muss sich der Schlüssel
    # öffnen lassen.
    if ! DISPLAY="${DISPLAY:-:0}" SSH_ASKPASS="$askpass" SSH_ASKPASS_REQUIRE=force \
        SSHPASS_FILE="$passfile" ssh-keygen -y -f "$key_path" < /dev/null > /dev/null 2>&1; then
        error "Der erzeugte Schlüssel lässt sich mit der Passphrase nicht öffnen."
        rm -f "$passfile" "$wrongfile" "$askpass"
        rmdir "$tmpdir" 2>/dev/null || true
        return 1
    fi

    # Gegenprobe 2: Mit einer falschen Passphrase muss es scheitern - sonst
    # wäre der Schlüssel ungeschützt und die Passphrase wirkungslos.
    if DISPLAY="${DISPLAY:-:0}" SSH_ASKPASS="$askpass" SSH_ASKPASS_REQUIRE=force \
        SSHPASS_FILE="$wrongfile" ssh-keygen -y -f "$key_path" < /dev/null > /dev/null 2>&1; then
        error "Der erzeugte Schlüssel ist NICHT mit der Passphrase geschützt."
        rm -f "$passfile" "$wrongfile" "$askpass"
        rmdir "$tmpdir" 2>/dev/null || true
        return 1
    fi

    rm -f "$passfile" "$wrongfile" "$askpass"
    rmdir "$tmpdir" 2>/dev/null || true
    return 0
}

users_setup_ssh_key() {
    local user="$1"
    local home key_type key_file comment

    home="$(users_home_dir "$user")"

    # Im Dry-Run wurde der Benutzer nicht wirklich angelegt - das Home-
    # Verzeichnis existiert dann zwangsläufig noch nicht. Ohne diesen Zweig
    # würde der Trockenlauf hier abbruch.
    if [ "$DRY_RUN" = "1" ] && { [ -z "$home" ] || [ ! -d "$home" ]; }; then
        home="/home/$user"
        echo -e "${C_MAGENTA}[DRY-RUN] würde SSH-Schlüssel in ${home}/.ssh erzeugen${C_RESET}" >&2
        return 0
    fi

    if [ -z "$home" ] || [ ! -d "$home" ]; then
        error "Home-Verzeichnis für '$user' konnte nicht ermittelt werden."
        return 1
    fi

    key_type="$(config_get SSH_KEY_TYPE ed25519)"
    key_file="id_$(users_key_suffix "$key_type")"

    info "Generiere SSH-Schlüsselpaar für Benutzer '$user'..."
    debug "Benutzer-Home-Verzeichnis: $home"

    # SSH-Verzeichnis erstellen falls nicht vorhanden
    debug "Erstelle SSH-Verzeichnis: $home/.ssh"
    run_cmd sudo -u "$user" mkdir -p "$home/.ssh"
    run_cmd sudo -u "$user" chmod 700 "$home/.ssh"

    # Ein vorhandener Schlüssel wird nie überschrieben - der Benutzer soll
    # entscheiden, was mit dem alten Schlüssel passiert.
    if [ -f "$home/.ssh/$key_file" ]; then
        error "Es existiert bereits ein Schlüssel: $home/.ssh/$key_file"
        echo "     Der Schlüssel wird nicht überschrieben. Bitte zuerst sichern und entfernen."
        return 1
    fi

    debug "Generiere ${key_type}-Schlüsselpaar"
    # Bricht die Passwortabfrage ab (z. B. EOF), wird kein Schlüssel erzeugt -
    # sonst entstuende ungefragt ein ungeschuetzter Schluessel.
    users_ask_passphrase || return 1

    comment="$user@$(hostname)"

    # Die Passphrase wird nicht als Argument übergeben - sie landet sonst
    # in der Prozessliste. Details in users_generate_ssh_key.
    if ! users_generate_ssh_key "$user" "$home" "$key_type" "$key_file" "$comment" "$users_passphrase"; then
        error "SSH-Schlüssel-Generierung fehlgeschlagen"
        unset users_passphrase
        return 1
    fi
    unset users_passphrase

    # Der Schlüssel wurde als root erzeugt - jetzt dem Benutzer übereignen.
    run_cmd chown "$user:$user" "$home/.ssh/$key_file"
    run_cmd chown "$user:$user" "$home/.ssh/$key_file.pub"

    # Öffentlichen Schlüssel zu authorized_keys hinzufügen.
    # Bestehende Schlüssel bleiben erhalten - die Datei wird ergänzt und
    # nicht überschrieben.
    debug "Füge öffentlichen Schlüssel zu authorized_keys hinzu"
    if ! users_authorized_keys_add "$user" "$home" "$(cat "$home/.ssh/$key_file.pub" 2>/dev/null)"; then
        error "Authorized_keys-Konfiguration fehlgeschlagen"
        return 1
    fi

    # Korrekte Berechtigungen setzen
    debug "Setze SSH-Verzeichnis-Berechtigungen"
    run_cmd sudo -u "$user" chmod 700 "$home/.ssh"
    run_cmd sudo -u "$user" chmod 600 "$home/.ssh/$key_file"
    run_cmd sudo -u "$user" chmod 644 "$home/.ssh/$key_file.pub"
    run_cmd sudo -u "$user" chmod 600 "$home/.ssh/authorized_keys"

    users_show_ssh_keys "$user" "$home" "$key_file" || return 1
    return 0
}

users_prepare_workdirs() {
    local user="$1"
    local home dir
    local work_dirs=()

    home="$(users_home_dir "$user")"
    work_dirs=("$home/projects" "$home/scripts" "$home/backups")

    info "Erstelle sichere Arbeitsverzeichnisse für Benutzer '$user'..."

    for dir in "${work_dirs[@]}"; do
        debug "Erstelle Arbeitsverzeichnis: $dir"
        run_cmd sudo -u "$user" mkdir -p "$dir"
        run_cmd sudo -u "$user" chmod 755 "$dir"
    done
    return 0
}

# Gruppenberechtigung für /srv und /opt - bewusst über die Gruppenzugehörigkeit
# des Benutzers statt über sudoers-Regeln.
#
# Die Rechte werden über users_set_group_dir gesetzt - damit gibt es nur
# noch EINE Stelle im Modul, die Verzeichnisrechte setzt. Vorher wurden
# /srv und /opt hier und das geteilte Verzeichnis in users_setup_shared_dir
# mit unterschiedlichen Gruppen konfiguriert - der Endzustand hing von der
# Ausführungsreihenfolge ab.
users_setup_srv_opt() {
    local user="$1"

    info "Konfiguriere direkte Gruppenberechtigungen für /srv..."
    if ! users_set_group_dir /srv "$user"; then
        error "Berechtigungen für '/srv' konnten nicht gesetzt werden."
        return 2
    fi

    info "Konfiguriere direkte Gruppenberechtigungen für /opt..."
    if ! users_set_group_dir /opt "$user"; then
        error "Berechtigungen für '/opt' konnten nicht gesetzt werden."
        return 2
    fi

    # Alte/fehlerhafte sudoers-Dateien aufräumen, um Sudo-Parserfehler zu beheben
    if [ -d /etc/sudoers.d ]; then
        run_cmd rm -f /etc/sudoers.d/91-*-srv
        run_cmd rm -f /etc/sudoers.d/91-*-opt
    fi

    success "✅ Berechtigungen für '/srv' konfiguriert (Gruppe '$user', Mode 2775)"
    info "     Benutzer kann nun 'mkdir -p /srv/projektname' direkt ohne sudo verwenden"

    success "✅ Berechtigungen für '/opt' konfiguriert (Gruppe '$user', Mode 2775)"
    info "     Benutzer kann nun in '/opt' Dateien/Ordner erstellen, bearbeiten und löschen (ohne sudo)"
    return 0
}

users_create_new() {
    local user="$1"
    local admin_group

    debug "Erstelle neuen Benutzer: $user"
    if ! users_add_user "$user"; then
        error "Benutzer-Erstellung fehlgeschlagen"
        return 2
    fi

    if [ "$DRY_RUN" = "1" ]; then
        success "Benutzer '$user' würde erstellt."
    else
        success "Neuer Benutzer '$user' wurde erfolgreich erstellt."
    fi

    # SSH-Gruppe erstellen für erweiterte Sicherheit
    users_ensure_remotessh_group || return 2

    # Zur entsprechenden Admin-Gruppe hinzufügen (je nach Distribution)
    admin_group="$(users_admin_group)"

    debug "Füge Benutzer zur $admin_group-Gruppe hinzu"
    if ! run_cmd usermod -aG "$admin_group" "$user"; then
        error "Hinzufügung zur $admin_group-Gruppe fehlgeschlagen"
        return 2
    fi

    debug "Füge Benutzer zur remotessh-Gruppe hinzu"
    if ! run_cmd usermod -aG remotessh "$user"; then
        error "Hinzufügung zur remotessh-Gruppe fehlgeschlagen"
        return 2
    fi

    success "Benutzer '$user' wurde erstellt und zu den Gruppen '$admin_group' und 'remotessh' hinzugefügt."

    # Passwort für den Benutzer setzen (optional)
    # Auf Debian/Ubuntu wird das Passwort bereits interaktiv von 'adduser' abgefragt.
    if [ "$OS_ID" != "ubuntu" ] && [ "$OS_ID" != "debian" ]; then
        if ask_yes_no "Möchten Sie ein Passwort für den Benutzer '$user' setzen?" "n"; then
            info "Setzen Sie ein starkes Passwort für '$user':"
            if ! run_cmd passwd "$user"; then
                error "Passwort-Setzung fehlgeschlagen"
                return 2
            fi
            success "Passwort für '$user' wurde gesetzt."
        else
            info "Kein Passwort gesetzt. Benutzer kann sich nur mit SSH-Schlüssel anmelden."
        fi
    else
        debug "Überspringe separate Passwortabfrage (wurde von 'adduser' erledigt)"
    fi

    # Root-Benutzer wird am Ende des Setups automatisch deaktiviert
    info "Root-Benutzer wird am Ende der Konfiguration automatisch deaktiviert."
    warning "WICHTIG: Nach der SSH-Konfiguration wird der Root-Zugang vollständig gesperrt."

    users_setup_ssh_key "$user" || return 2

    # Sichere Arbeitsverzeichnisse erstellen
    users_prepare_workdirs "$user"

    # /srv- und /opt-Berechtigungen
    users_setup_srv_opt "$user" || return 2

    success "✅ Arbeitsverzeichnisse für '$user' wurden eingerichtet:"
    echo "     • ~/projects/ - Für Entwicklungsprojekte"
    echo "     • ~/scripts/  - Für persönliche Scripts"
    echo "     • ~/backups/  - Für lokale Backups"
    echo "     • /srv/       - Direkt beschreibbar für Projekte (ohne sudo)"
    echo "     • /opt/       - Direkt beschreibbar für Anwendungen & Software (ohne sudo)"
    return 0
}

# Zweig "Benutzer existiert bereits": kein neuer Schlüssel, aber Admin-Gruppe,
# remotessh und die Verzeichnisberechtigungen werden gesetzt.
users_use_existing() {
    local user="$1"
    local admin_group home
    local auth_keys

    home="$(users_home_dir "$user")"

    users_ensure_remotessh_group || return 2

    # Zur entsprechenden Admin-Gruppe hinzufügen (je nach Distribution) - genau
    # wie im Zweig "neu". Ohne das bleibt der Benutzer ohne sudo-Rechte und
    # der Audit meldet eine Abweichung.
    admin_group="$(users_admin_group)"

    debug "Füge existierenden Benutzer zur $admin_group-Gruppe hinzu"
    if ! run_cmd usermod -aG "$admin_group" "$user"; then
        error "Hinzufügung zur $admin_group-Gruppe fehlgeschlagen"
        return 2
    fi

    # Bestehenden Benutzer zur remotessh-Gruppe hinzufügen
    debug "Füge existierenden Benutzer zur remotessh-Gruppe hinzu"
    if ! run_cmd usermod -aG remotessh "$user"; then
        error "Hinzufügung zur remotessh-Gruppe fehlgeschlagen"
        return 2
    fi

    success "Benutzer '$user' wurde zu den Gruppen '$admin_group' und 'remotessh' hinzugefügt."

    # Direktzugriff auf /srv und /opt für bestehenden Benutzer konfigurieren.
    # Dieselbe Funktion wie im Zweig "neu" - so gibt es nur eine Stelle,
    # die Verzeichnisrechte setzt.
    info "Konfiguriere direkte Gruppenberechtigungen für /srv und /opt..."
    if ! users_set_group_dir /srv "$user"; then
        error "Berechtigungen für '/srv' konnten nicht gesetzt werden."
        return 2
    fi
    if ! users_set_group_dir /opt "$user"; then
        error "Berechtigungen für '/opt' konnten nicht gesetzt werden."
        return 2
    fi
    success "✅ Berechtigungen für '/srv' und '/opt' für Benutzer '$user' konfiguriert."

    # K1: In diesem Zweig wird KEIN SSH-Schlüssel erzeugt. Fehlt dem
    # Benutzer eine authorized_keys, kann er sich später nicht per
    # Schlüssel anmelden - die SSH-Härtung wird dann bewusst nicht
    # angewendet (Modul 60). Der Operator soll das aber wissen.
    auth_keys="$home/.ssh/authorized_keys"
    if [ ! -s "$auth_keys" ]; then
        warning "Benutzer '$user' hat keine authorized_keys - ein SSH-Login per Schlüssel ist damit nicht möglich."
        warning "Die SSH-Härtung (Modul ssh-hardening) wird deshalb nicht angewendet."
    fi
    return 0
}

# Fragt den SSH-Public-Key für den Backup-Benutzer ab. Das Ergebnis wird in
# users_db_key abgelegt (bewusst global) - eine Command-Substitution würde die
# Ausgaben der Fragefunktionen mit einsammeln.
users_db_key=""

users_ask_dbbackup_key() {
    local user="$1"
    local key=""

    users_db_key=""
    while true; do
        # Ohne TTY gibt es keine sinnvolle Frage - dann überspringen statt
        # endlos nachzufragen.
        if [ "$NON_INTERACTIVE" = "1" ]; then
            warning "Kein SSH-Public-Key für '$user' angegeben - nicht-interaktiver Modus ohne Schlüssel."
            return 1
        fi

        echo -e "${C_CYAN}Bitte kopieren Sie den SSH Public Key für '$user' (z.B. ssh-ed25519 AAA...):${C_RESET}" >&2
        # EOF (Ctrl-D) oder geschlossenes stdin: abbrechen statt endlos
        # nachzufragen. Ohne diese Pruefung laeuft die Schleife endlos.
        if ! read -r key; then
            error "Keine Eingabe mehr verfügbar (EOF) - Abfrage abgebrochen."
            return 1
        fi

        if [ -z "$key" ]; then
            warning "Der SSH Public Key darf nicht leer sein."
            continue
        fi

        # Einfache Validierung (sollte mit ssh- oder ecdsa- beginnen)
        if [[ "$key" =~ ^(ssh-|ecdsa-|sk-ssh-|sk-ecdsa-) ]]; then
            users_db_key="$key"
            return 0
        fi

        warning "Ungültiges SSH-Key-Format. Bitte stellen Sie sicher, dass der Key mit einem gültigen Typ beginnt (z.B. ssh-ed25519 oder ssh-rsa)."
    done
}

users_setup_backup_user() {
    local db_user db_home auth_keys

    db_user="$(config_get DB_BACKUP_USER dbbackup)"
    echo ""

    if ! config_bool CREATE_BACKUP_USER; then
        if [ "$NON_INTERACTIVE" = "1" ]; then
            skip "CREATE_BACKUP_USER ist nicht gesetzt - kein Backup-Benutzer."
            users_backup_created=0
            return 0
        fi
        if ! ask_yes_no "Soll ein Backup-Benutzer '$db_user' (nur SSH-Key-Authentifizierung) erstellt werden?" "n"; then
            users_backup_created=0
            return 0
        fi
    fi

    info "Erstelle Backup-Benutzer '$db_user'..."

    # Falls Benutzer bereits existiert, optional neu anlegen
    if users_user_exists "$db_user"; then
        warning "Benutzer '$db_user' existiert bereits."
        if ask_yes_no "Soll der bestehende Benutzer '$db_user' gelöscht und neu erstellt werden?" "n"; then
            run_cmd pkill -u "$db_user" 2>/dev/null || true
            run_cmd sleep 1
            run_cmd userdel -r "$db_user" 2>/dev/null || true
            success "Bestehender Benutzer '$db_user' wurde gelöscht."
        fi
    fi

    if ! users_user_exists "$db_user"; then
        # Benutzer ohne Passwort erstellen (gesperrter Account für Passwort-Login)
        if ! run_cmd useradd -m -s /bin/bash -p '*' "$db_user"; then
            error "Erstellung des Benutzers '$db_user' fehlgeschlagen"
            return 2
        fi
        success "Benutzer '$db_user' wurde erfolgreich erstellt."
    fi

    # Zur remotessh-Gruppe hinzufügen
    if ! run_cmd usermod -aG remotessh "$db_user"; then
        error "Hinzufügen von '$db_user' zur remotessh-Gruppe fehlgeschlagen"
        return 2
    fi
    success "Benutzer '$db_user' zur 'remotessh'-Gruppe hinzugefügt."

    # SSH-Verzeichnis konfigurieren
    db_home="$(users_home_dir "$db_user")"
    if [ -z "$db_home" ]; then
        # Der Benutzer existiert, ist aber nicht nutzbar. Das wird als
        # Teilerfolg gemeldet: der Admin-Benutzer ist fertig eingerichtet,
        # der Backup-Benutzer kann aber nicht verwendet werden.
        error "Backup-Benutzer '$db_user' existiert, ist aber nicht nutzbar - sein Home-Verzeichnis wurde nicht gefunden."
        users_backup_created=0
        users_backup_unusable=1
        return 0
    fi

    run_cmd mkdir -p "$db_home/.ssh"
    run_cmd chmod 700 "$db_home/.ssh"
    run_cmd chown "$db_user:$db_user" "$db_home/.ssh"

    # SSH Public Key abfragen
    if ! users_ask_dbbackup_key "$db_user"; then
        # Der Benutzer existiert, ist aber nicht nutzbar: das Passwort ist
        # gesperrt und ohne Schlüssel gibt es keinen Login. Vorher endete
        # der Pfad mit return 0, ohne dass der Operator den Zustand
        # erkennen konnte.
        error "Backup-Benutzer '$db_user' existiert, ist aber nicht nutzbar - es wurde kein SSH-Schlüssel hinterlegt."
        warning "Das Passwort des Backup-Benutzers ist gesperrt: ohne SSH-Schlüssel kann er sich nicht anmelden."
        users_backup_created=0
        users_backup_unusable=1
        return 0
    fi
    auth_keys="$db_home/.ssh/authorized_keys"

    # Gleiche Funktion wie im Zweig "neu": der Schlüssel wird ERGÄNZT,
    # bestehende Einträge bleiben erhalten. Nur bei einem echten Duplikat
    # wird nachgefragt.
    if ! users_authorized_keys_add "$db_user" "$db_home" "$users_db_key"; then
        error "SSH Public Key für '$db_user' konnte nicht hinterlegt werden."
        return 2
    fi

    success "SSH Public Key für '$db_user' wurde erfolgreich hinterlegt."

    users_backup_created=1
    return 0
}

users_setup_shared_dir() {
    local shared_dir shared_group group_user db_user
    local u skip_user already add_user
    local group_users=()
    local system_users available_users=()
    local add_users_input additional

    echo ""

    if ! config_bool CREATE_SHARED_DIR; then
        if [ "$NON_INTERACTIVE" = "1" ]; then
            skip "CREATE_SHARED_DIR ist nicht gesetzt - kein geteiltes Verzeichnis."
            return 0
        fi
        if ! ask_yes_no "Soll ein geteiltes Verzeichnis für administrative Benutzergruppen eingerichtet werden?" "n"; then
            return 0
        fi
    fi

    info "Konfiguriere geteiltes Verzeichnis..."

    # Verzeichnispfad und Gruppenname aus der Config, sonst nachfragen
    shared_dir="$(config_get SHARED_DIR /opt)"
    shared_group="$(config_get SHARED_GROUP opt-admins)"

    if [ "$NON_INTERACTIVE" != "1" ]; then
        while true; do
            ask_value "Bitte geben Sie den Pfad des geteilten Verzeichnisses an" "$shared_dir" shared_dir || return 1
            # Der Pfad wird normalisiert und gegen eine Positivliste
            # geprüft - sonst wären "/" oder "/etc" möglich.
            if users_shared_dir_valid "$shared_dir"; then
                break
            fi
            warning "Bitte einen Pfad unter /srv, /opt oder /home angeben."
        done

        while true; do
            ask_value "Bitte geben Sie den Namen der neuen Admin-Gruppe an" "$shared_group" shared_group || return 1
            if [[ "$shared_group" =~ ^[a-zA-Z0-9_-]+$ ]]; then
                break
            fi
            warning "Ungültiger Gruppenname. Nur Buchstaben, Zahlen, Bindestriche und Unterstriche erlaubt."
        done
    else
        # Dieselbe Prüfung muss auch im nicht-interaktiven Zweig laufen -
        # sonst käme ein ungeprüfter Pfad aus der Config direkt in die
        # Rechteverwaltung.
        if ! users_shared_dir_valid "$shared_dir"; then
            error "Der Pfad des geteilten Verzeichnisses aus der Config ist nicht zulässig."
            return 2
        fi
        if ! [[ "$shared_group" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            error "Ungültiger Gruppenname aus der Config: '$shared_group'"
            return 2
        fi
    fi

    # Gruppe erstellen
    if ! getent group "$shared_group" >/dev/null; then
        if ! run_cmd groupadd "$shared_group"; then
            error "Erstellung der Gruppe '$shared_group' fehlgeschlagen"
            return 2
        fi
        success "Gruppe '$shared_group' wurde erfolgreich erstellt."
    else
        warning "Gruppe '$shared_group' existiert bereits."
    fi

    # Standardbenutzer hinzufügen
    db_user="$(config_get DB_BACKUP_USER dbbackup)"
    group_users=("root" "$NEW_USER")
    if [ "$users_backup_created" = "1" ] || users_user_exists "$db_user"; then
        group_users+=("$db_user")
    fi

    # Weitere Benutzer abfragen
    # Liste aller Systembenutzer mit UID >= 1000 ermitteln (ohne nobody)
    if [ "$NON_INTERACTIVE" != "1" ]; then
        system_users=($(awk -F: '$3 >= 1000 && $1 != "nobody" {print $1}' /etc/passwd))
        # Bereits ausgewählte Benutzer ausschließen
        for u in "${system_users[@]}"; do
            skip_user=0
            for already in "${group_users[@]}"; do
                if [ "$u" = "$already" ]; then
                    skip_user=1
                    break
                fi
            done
            [ "$skip_user" = "0" ] && available_users+=("$u")
        done

        if [ ${#available_users[@]} -gt 0 ]; then
            echo -e "${C_BLUE}Verfügbare zusätzliche Systembenutzer:${C_RESET} ${available_users[*]}"
            ask_value "Möchten Sie zusätzliche Benutzer zur Gruppe '$shared_group' hinzufügen? (kommagetrennt, leer lassen für keine)" "" add_users_input || return 1
            if [ -n "$add_users_input" ]; then
                IFS=',' read -ra additional <<< "$add_users_input"
                for add_user in "${additional[@]}"; do
                    # Whitespace trimmen
                    add_user="$(echo "$add_user" | xargs)"
                    if users_user_exists "$add_user"; then
                        group_users+=("$add_user")
                    else
                        warning "Benutzer '$add_user' existiert nicht und wird übersprungen."
                    fi
                done
            fi
        fi
    fi

    # Benutzer der Gruppe hinzufügen
    info "Füge Benutzer zur Gruppe '$shared_group' hinzu..."
    for group_user in "${group_users[@]}"; do
        debug "Füge $group_user zu $shared_group hinzu"
        if run_cmd usermod -aG "$shared_group" "$group_user"; then
            success "Benutzer '$group_user' zur Gruppe '$shared_group' hinzugefügt."
        else
            warning "Fehler beim Hinzufügen von '$group_user' zur Gruppe '$shared_group'."
        fi
    done

    # Verzeichnis erstellen falls nicht vorhanden
    # Rechte des geteilten Verzeichnisses setzen - dieselbe Funktion wie
    # für /srv und /opt (M9): damit gibt es nur eine Stelle im Modul, die
    # Verzeichnisrechte setzt, und der Endzustand ist nicht mehr von der
    # Ausführungsreihenfolge abhängig.
    #
    # Liegt das geteilte Verzeichnis auf /srv oder /opt, gilt dort ab jetzt
    # die Shared-Gruppe - sie enthält den Admin-Benutzer.
    info "Setze Eigentümer von $shared_dir auf root:$shared_group..."
    if ! users_set_group_dir "$shared_dir" "$shared_group"; then
        error "Berechtigungen für '$shared_dir' konnten nicht gesetzt werden."
        return 2
    fi

    success "✅ Geteiltes Verzeichnis '$shared_dir' wurde für die Gruppe '$shared_group' konfiguriert."
    info "     Mitglieder: ${group_users[*]}"
    info "     Berechtigungen: Besitzer: root, Gruppe: $shared_group, Mode: 2775 (SGID)"
    return 0
}

# --- Modul ---

module_main() {
    local mode=""

    NEW_USER="$(config_get ADMIN_USER "")"

    if [ -n "$NEW_USER" ]; then
        if users_user_exists "$NEW_USER"; then
            info "Benutzer '$NEW_USER' (ADMIN_USER) existiert bereits."
            if [ "$NON_INTERACTIVE" = "1" ] \
               || ! ask_yes_no "Soll der bestehende Benutzer '$NEW_USER' gelöscht und neu erstellt werden? (Es wird ein neuer SSH-Schlüssel erzeugt)" "n"; then
                mode="bestehend"
            else
                users_delete_user "$NEW_USER" || return 2
                mode="neu"
            fi
        else
            info "Zielbenutzer aus der Config: '$NEW_USER'"
            mode="neu"
        fi
    else
        if [ "$NON_INTERACTIVE" = "1" ]; then
            skip "ADMIN_USER ist nicht gesetzt - nicht-interaktiver Modus ohne Benutzerangabe."
            return 1
        fi

        if ask_yes_no "Soll ein neuer Benutzer mit sudo-Rechten angelegt werden?" "n"; then
            info "Neuen administrativen Benutzer anlegen"
            users_ask_new_username || return 2
            mode="neu"
        else
            warning "Erstellung eines neuen Benutzers übersprungen."
            # Fallback, falls kein neuer Benutzer erstellt wird
            users_ask_existing_username || return 2
            mode="bestehend"
        fi
    fi

    # Der Admin-Benutzer steht jetzt fest - im Zweig "neu" (frisch angelegt)
    # ebenso wie im Zweig "bestehend" (dort existiert der Benutzer bereits).
    # ADMIN_USER wird deshalb an die nachfolgenden Module weitergegeben: sie
    # prüfen die Variable zur Laufzeit (MODULE_REQUIRED_KEYS) und würden ohne
    # diesen Export "sftp-sudoers" als "fehlende Konfiguration" überspringen.
    # Ein in der Config gesetzter ADMIN_USER bleibt dabei unverändert -
    # NEW_USER wurde oben genau aus diesem Wert initialisiert.
    ADMIN_USER="$NEW_USER"
    export ADMIN_USER

    case "$mode" in
        neu)
            users_create_new "$NEW_USER" || return $?
            ;;
        bestehend)
            users_use_existing "$NEW_USER" || return $?
            ;;
    esac

    # Für nachfolgende Module bereitstellen
    LOGIN_USER="$NEW_USER"
    export NEW_USER LOGIN_USER
    debug "NEW_USER=$NEW_USER LOGIN_USER=$LOGIN_USER ADMIN_USER=$ADMIN_USER"

    # Backup-Benutzer und geteiltes Verzeichnis
    users_setup_backup_user || return $?
    users_setup_shared_dir || return $?

    echo ""
    success "✅ Benutzerverwaltung abgeschlossen für '$NEW_USER'."

    # Der Backup-Benutzer existiert, ist aber nicht nutzbar - das muss der
    # Operator wissen, sonst rechnet er mit einer funktionierenden
    # Backup-Anmeldung.
    if [ "$users_backup_unusable" = "1" ]; then
        warning "⚠️  Der Backup-Benutzer existiert, ist aber NICHT nutzbar (kein SSH-Schlüssel)."
        warning "    Bitte einen öffentlichen SSH-Schlüssel hinterlegen und das Setup wiederholen."
    fi
    return 0
}

module_status() {
    local user admin_group shared_group
    local details=""

    user="$(config_get ADMIN_USER "")"
    if [ -z "$user" ]; then
        echo "kein ADMIN_USER gesetzt"
        return 0
    fi

    if ! users_user_exists "$user"; then
        echo "$user existiert nicht"
        return 0
    fi

    admin_group="$(users_admin_group)"
    id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx "$admin_group" \
        && details="$admin_group" || details="kein $admin_group"

    id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx remotessh \
        && details="$details+remotessh" || details="$details, kein remotessh"

    shared_group="$(config_get SHARED_GROUP opt-admins)"
    if id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx "$shared_group"; then
        details="$details+$shared_group"
    fi

    echo "$user: $details"
}

# Ziel: ADMIN_USER existiert und ist Mitglied in der Admin-Gruppe der
# Distribution sowie in 'remotessh' - Letzteres ist die Voraussetzung für
# AllowGroups in der SSH-Härtung. Fehlende Gruppen sammeln sich im Detail.
module_audit() {
    local user admin_group missing=""

    user="$(config_get ADMIN_USER "")"
    if [ -z "$user" ]; then
        echo "info|Admin-Benutzer mit sudo und remotessh|ADMIN_USER ist nicht in der Config gesetzt"
        return 0
    fi

    admin_group="$(users_admin_group)"

    if ! users_user_exists "$user"; then
        echo "abweichung|Benutzer existiert nicht|Benutzer $user in $admin_group + remotessh"
        return 0
    fi

    id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx "$admin_group" \
        || missing="$admin_group"
    id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx remotessh \
        || missing="${missing:+$missing, }remotessh"

    if [ -z "$missing" ]; then
        echo "ok|Benutzer $user in $admin_group + remotessh"
    else
        echo "abweichung|nicht Mitglied in: $missing|Benutzer $user in $admin_group + remotessh"
    fi
    return 0
}