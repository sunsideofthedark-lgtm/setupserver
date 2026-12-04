#!/bin/bash
# ==============================================================================
# Modul: git-ssh
# ==============================================================================
# Richtet SSH-Keys für beliebige Git-Dienste ein - GitHub, Forgejo, Gitea
# oder jeder andere Dienst, der über SSH erreichbar ist.
#
# Je Dienst mit eigenem Block entsteht ein eigener Key
# ~/.ssh/id_ed25519_<kurzname> mit dem Kommentar
# "<hostname>@<GIT_KEY_COMMENT_DOMAIN>". Der Kommentar wird IMMER aus dem
# lokalen Hostnamen gebildet: ein kopierter Key trägt auf jedem Server den
# Namen des jeweiligen Servers und bleibt in der Weboberfläche des
# Git-Dienstes wiedererkennbar.
#
# Die ~/.ssh/config bekommt je Dienst einen eigenen "Host"-Block. Der Block
# setzt IdentitiesOnly yes - ohne das bietet SSH dem Host alle gefundenen
# Keys an, was bei MaxAuthTries 3 in "Too many authentication failures"
# endet.
#
# WICHTIG: authorized_keys wird nicht angefasst. Diese Keys dienen
# ausschließlich Git-Zugriffen, nicht dem SSH-Login.
#
# Abweichung zu setupv3: dort stand "GITHUB_USER=${NEW_USER:-root}". v4 kennt
# kein NEW_USER mehr, deshalb wird die Ziel-Auflösung über
# GIT_SSH_USER -> ADMIN_USER -> root gebildet.
#
# Config:
#   INSTALL_GIT_SSH        - SSH-Keys einrichten (Default false)
#   GIT_SSH_USER           - lokaler Benutzer, dessen Keys eingerichtet werden
#                            (Default: $ADMIN_USER, sonst root)
#   GIT_KEY_COMMENT_DOMAIN - Domain für den Key-Kommentar (Default sunriseing.dev)
#   GIT_SSH_SERVICES       - ein Eintrag je Zeile, format:
#                            "<hostname>|<kurzname>|<eigener Block>|<Basis-URL>"
#                            z. B. "github.com|github|1|https://github.com"
#                            "eigener Block" 1 = eigener Key mit eigenem
#                            IdentityFile, 0 = generischer Key, kein Block
# ==============================================================================

MODULE_ID="git-ssh"
MODULE_NAME="Git SSH-Keys"
MODULE_DESC="SSH-Keys für Git-Dienste (GitHub, Forgejo, Gitea) erzeugen"
MODULE_ORDER=94
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("git" "ssh" "github" "forgejo")

# "base" gehoert zum System und laeuft immer mit, "software" ist
# installierbare Software und im Auswahlmenue waehlbar.
MODULE_CATEGORY="software"
MODULE_SWITCH="INSTALL_GIT_SSH"

# GITHUB_HOST - an dieser Stelle ist die GitHub-CLI sinnvoll, weil sie den
# Key für github.com hochladen kann. Forgejo/Gitea bringen keine eigene CLI
# mit, für sie wird dieser Weg komplett übersprungen.
GITS_GITHUB_HOST="github.com"

# Die geparsten Dienste, Format "<hostname>|<kurzname>|<eigener Block>|<URL>"
GITS_SERVICES=()

# Entfernt führende und abschließende Leerzeichen aus $1
gitssh_trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

# Zerlegt GIT_SSH_SERVICES (ein Eintrag je Zeile) in die Einzelservices.
# Ungültige Zeilen werden gemeldet und übersprungen - ein Tippfehler darf
# nicht dazu führen, dass das ganze Modul abbricht.
#
# Wichtig: die Funktion schreibt NICHTS auf stdout - die Meldungen laufen
# ueber warning() nach stderr. Sonst wuerde der Loader (head -n 1) eine
# Warnzeile statt des Status als erste Zeile uebernehmen.
gitssh_parse_services() {
    GITS_SERVICES=()
    local line host short own url

    while IFS= read -r line; do
        line="${line%%#*}"
        line="$(gitssh_trim "$line")"
        [ -z "$line" ] && continue

        IFS='|' read -r host short own url <<< "$line"
        host="$(gitssh_trim "$host")"
        short="$(gitssh_trim "$short")"
        own="$(gitssh_trim "$own")"
        url="$(gitssh_trim "$url")"

        if [ -z "$host" ] || [ -z "$short" ]; then
            warning "Eintrag in GIT_SSH_SERVICES unvollständig, wird übersprungen: '$line'"
            continue
        fi

        case "$own" in
            1|true|yes|on|y) own=1 ;;
            *)                own=0 ;;
        esac

        GITS_SERVICES+=("${host}|${short}|${own}|${url}")
    done <<< "$GIT_SSH_SERVICES"

    return 0
}

# Ist der Dienst mit diesem Hostnamen eingetragen?
gitssh_has_service() {
    local wanted="$1" entry
    for entry in "${GITS_SERVICES[@]}"; do
        [ "${entry%%|*}" = "$wanted" ] && return 0
    done
    return 1
}

# Der Kurzname eines eingetragenen Dienstes (z. B. "github" für github.com).
# Leer, wenn der Dienst nicht in GIT_SSH_SERVICES steht.
gitssh_service_short() {
    local wanted="$1" entry rest
    for entry in "${GITS_SERVICES[@]}"; do
        [ "${entry%%|*}" = "$wanted" ] || continue
        rest="${entry#*|}"
        printf '%s' "${rest%%|*}"
        return 0
    done
    return 1
}

# Löst den Benutzer auf, für den die Keys erzeugt werden. Reihenfolge wie in
# setupv3, wo der neu angelegte Benutzer (NEW_USER) verwendet wurde.
#
# Wichtig: Ein ausdrücklich gesetzter GIT_SSH_USER muss existieren. Vorher
# fiel das Modul stillschweigend auf root zurück - ein Tippfehler erzeugte
# die Keys für root statt für den Admin, ohne jede Fehlermeldung.
gitssh_resolve_user() {
    local configured candidate

    configured="$(config_get GIT_SSH_USER "")"
    if [ -n "$configured" ]; then
        if [ "$configured" = "root" ] || id -u "$configured" >/dev/null 2>&1; then
            echo "$configured"
            return 0
        fi
        error "GIT_SSH_USER ist auf '${configured}' gesetzt, aber dieser Benutzer existiert nicht."
        error "Es wird NICHT auf root zurueckgefallen - bitte den Namen korrigieren."
        return 1
    fi

    for candidate in "$ADMIN_USER" "root"; do
        [ -z "$candidate" ] && continue
        if [ "$candidate" = "root" ] || id -u "$candidate" >/dev/null 2>&1; then
            echo "$candidate"
            return 0
        fi
        debug "Benutzer '$candidate' existiert nicht - wird übersprungen."
    done

    return 1
}

# Git-Identitaet fuer Commits auf diesem Server. Ohne user.name und
# user.email schlaegt "git commit" fehl, deshalb wird sie mitgesetzt.
# Der Standard ist bewusst stabil: <benutzer> und <hostname>@<domain>.
gitssh_git_name() {
    local configured
    configured="$(config_get GIT_AUTHOR_NAME "")"
    [ -n "$configured" ] && { echo "$configured"; return 0; }

    configured="$(config_get GIT_SSH_USER "")"
    [ -z "$configured" ] && configured="$1"
    [ -z "$configured" ] && configured="root"
    echo "$configured"
}

gitssh_git_email() {
    local configured domain
    configured="$(config_get GIT_AUTHOR_EMAIL "")"
    [ -n "$configured" ] && { echo "$configured"; return 0; }

    domain="$(config_get GIT_KEY_COMMENT_DOMAIN "sunriseing.dev")"
    [ -n "$1" ] && echo "$1@$domain" || echo "root@$domain"
}

# Setzt git config fuer den Zielbenutzer, ohne bestehende Werte zu zerstoeren.
#
# $1 = Benutzer, $2 = Kurzname des Git-Dienstes (fuer die E-Mail-Adresse).
# Das Home-Verzeichnis wird bewusst nicht uebergeben: git config --global
# schreibt ohnehin in das Home des Benutzers, in das sudo -u laeuft.
gitssh_set_git_identity() {
    local user="$1" short="$2"
    local git_name git_email

    command -v git >/dev/null 2>&1 || {
        debug "git ist nicht installiert - Git-Identität wird nicht gesetzt."
        return 0
    }

    git_name="$(gitssh_git_name "$user")"
    git_email="$(gitssh_git_email "$short")"

    if [ "$user" = "root" ]; then
        run_eval "git config --global user.name '$git_name'"
        run_eval "git config --global user.email '$git_email'"
    else
        run_cmd sudo -u "$user" git config --global user.name "$git_name"
        run_cmd sudo -u "$user" git config --global user.email "$git_email"
    fi

    debug "git-Identität für $user gesetzt: $git_name <$git_email>"
    return 0
}

# Das Home-Verzeichnis des Zielbenutzers. Für Nicht-root kommt es aus der
# passwd-Datenbank, damit auch ein abweichendes Home stimmt.
gitssh_user_home() {
    local user="$1" home=""

    if [ "$user" = "root" ]; then
        echo "/root"
        return 0
    fi

    home="$(getent passwd "$user" 2>/dev/null | cut -d: -f6)"
    [ -z "$home" ] && home="/home/$user"
    echo "$home"
}

# Der Kommentar jedes Keys: <hostname>@<GIT_KEY_COMMENT_DOMAIN>.
# Bewusst immer aus dem lokalen Hostnamen, nie aus der Konfiguration.
gitssh_key_comment() {
    local short_name
    short_name="$(hostname -s 2>/dev/null || hostname)"
    echo "${short_name}@$(config_get GIT_KEY_COMMENT_DOMAIN "sunriseing.dev")"
}

# Setzt Modus und Eigentümer einer Datei im .ssh-Verzeichnis.
# private Keys 600, öffentliche 644, config/known_hosts 600.
gitssh_apply_perms() {
    local target_user="$1" file="$2" mode="$3"

    [ -f "$file" ] || return 0
    run_cmd chmod "$mode" "$file"
    [ "$target_user" != "root" ] && run_cmd chown "$target_user:$target_user" "$file"
    return 0
}

# Ermittelt die Paketarchitektur des Systems.
#
# Wichtig: die Auflösung passiert hier in Bash und NICHT in einer Subshell
# innerhalb eines sh -c-Payloads. Dort ist eine Command-Substitution in
# einfachen Anfuehrungszeichen nie expandiert worden - genau daraus ist der
# apt-Bug entstanden (siehe gitssh_write_apt_source).
#
# Fehlt dpkg (etwa auf einer fremden Distribution), wird auf amd64
# zurueckgefallen - "arch=" wird von apt in jedem Fall erwartet.
gitssh_detect_arch() {
    local arch=""

    if command -v dpkg >/dev/null 2>&1; then
        arch="$(dpkg --print-architecture 2>/dev/null || true)"
    fi

    [ -n "$arch" ] || arch="amd64"
    printf '%s' "$arch"
}

# Prueft eine apt-Quellliste.
#
# apt bricht mit "E: Malformed entry ... ([option] not assignment)" ab,
# wenn die Zeile nicht mit "deb " beginnt oder noch eine unaufgeloeste
# Command-Substitution enthaelt. Genau das hat den Server lahmgelegt:
# JEDER spaetere apt-Lauf scheiterte, damit auch jede Paketinstallation.
#
# Rueckgabe: 0 = gueltig, 1 = ungueltig (Begruendung steht im Debug-Log).
gitssh_apt_source_verify() {
    local target="$1"
    local content=""

    if [ ! -f "$target" ]; then
        debug "apt-Quellliste fehlt: ${target}"
        return 1
    fi

    content="$(cat "$target" 2>/dev/null || true)"

    if [[ "$content" != "deb "* ]]; then
        debug "apt-Quellliste beginnt nicht mit 'deb ': ${target}"
        return 1
    fi

    if [[ "$content" == *'$('* ]]; then
        debug "apt-Quellliste enthaelt noch eine Command-Substitution: ${target}"
        return 1
    fi

    if [[ "$content" == *"arch=\$(dpkg"* ]]; then
        debug "apt-Quellliste enthaelt noch 'arch=\$(dpkg': ${target}"
        return 1
    fi

    return 0
}

# Baut eine apt-Quellliste zurueck: die gesicherte Fassung wird wieder
#hergestellt oder die Datei entfernt. Ein kaputtes Quellenverzeichnis darf
# auf keinem Fall zurueckbleiben - sonst ist apt auf dem Server unbrauchbar.
gitssh_apt_source_rollback() {
    local target="$1"

    if [ -n "${GITS_APT_ROLLBACK:-}" ] && [ -f "$GITS_APT_ROLLBACK" ]; then
        if cp -p "$GITS_APT_ROLLBACK" "$target" 2>/dev/null; then
            rm -f "$GITS_APT_ROLLBACK"
            GITS_APT_ROLLBACK=""
            warning "apt-Quellliste auf die gesicherte Fassung zurueckgesetzt: ${target}"
            return 0
        fi
    fi

    rm -f "$target" 2>/dev/null || true
    if [ -n "${GITS_APT_ROLLBACK:-}" ]; then
        rm -f "$GITS_APT_ROLLBACK"
    fi
    GITS_APT_ROLLBACK=""
    warning "apt-Quellliste entfernt, damit apt weiter funktioniert: ${target}"
    return 0
}

# Entfernt den Rueckbau-Snapshot der apt-Quellliste.
#
# Er wird nur gebraucht, solange die Quelle noch nicht bestaetigt ist -
# die dauerhafte Sicherung liegt im Backup-Verzeichnis. Ohne dieses
# Aufraeumen bliebe eine Datei "github-cli.list.rollback.XXXXXX" im
# Verzeichnis /etc/apt/sources.list.d liegen.
gitssh_apt_source_snapshot_cleanup() {
    if [ -n "${GITS_APT_ROLLBACK:-}" ] && [ -f "$GITS_APT_ROLLBACK" ]; then
        rm -f "$GITS_APT_ROLLBACK"
    fi
    GITS_APT_ROLLBACK=""
}

# Schreibt die apt-Quellliste fuer die GitHub CLI.
#
# REGRESSION (2026-11): die frueherere Variante
#   run_cmd sh -c "echo 'deb [arch=\$(dpkg --print-architecture) ...]' > datei"
# hat wörtlich "arch=$(dpkg --print-architecture)" in die Datei geschrieben,
# weil die Command-Substitution in einfachen Anfuehrungszeichen nicht
# expandiert wird. apt meldete danach bei JEDEM Lauf "Malformed entry" und
# brach alle weiteren Paketinstallationen ab (logrotate, clamav).
#
# Deshalb wird die Architektur vorher in Bash aufgeloest und die fertige
# Zeile ohne jede Substitution geschrieben. Zusaetzlich wird die Datei
# nach dem Schreiben geprueft und im Fehlerfall zurueckgebaut.
#
# $1 = Zieldatei (in Produktion /etc/apt/sources.list.d/github-cli.list)
GITS_APT_ROLLBACK=""

gitssh_write_apt_source() {
    local target="$1"
    local arch line tmp content

    arch="$(gitssh_detect_arch)"
    line="deb [arch=${arch} signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main"

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] wuerde ${target} schreiben:${C_RESET}" >&2
        echo "  ${line}" >&2
        return 0
    fi

    # Vor dem Ueberschreiben sichern - fehlt die Datei, ist das kein Fehler.
    create_backup "$target"

    # Zweite, genau passende Sicherung fuer den Rueckbau: create_backup legt
    # eine zeitgestempelte Datei im Backup-Verzeichnis ab, die sich spaeter
    # nicht mehr eindeutig zuordnen laesst.
    GITS_APT_ROLLBACK=""
    if [ -f "$target" ]; then
        tmp="$(mktemp "${target}.rollback.XXXXXX" 2>/dev/null || true)"
        if [ -n "$tmp" ] && cp -p "$target" "$tmp" 2>/dev/null; then
            GITS_APT_ROLLBACK="$tmp"
        else
            [ -n "$tmp" ] && rm -f "$tmp"
            warning "Kein Rueckbau-Snapshot von ${target} moeglich - im Fehlerfall wird die Datei entfernt."
        fi
    fi

    # Ueber eine Zwischendatei schreiben: so entsteht keine halbe Datei,
    # wenn der Schreibvorgang abbricht.
    tmp="$(mktemp "${target}.XXXXXX" 2>/dev/null || true)"
    if [ -z "$tmp" ]; then
        error "Temporaerdeatei fuer die apt-Quellliste konnte nicht angelegt werden."
        return 1
    fi

    if ! printf '%s\n' "$line" > "$tmp"; then
        rm -f "$tmp"
        error "apt-Quellliste konnte nicht geschrieben werden: ${target}"
        return 1
    fi

    if ! cat "$tmp" > "$target"; then
        rm -f "$tmp"
        error "apt-Quellliste konnte nicht an ${target} uebergeben werden."
        return 1
    fi
    rm -f "$tmp"
    chmod 644 "$target" 2>/dev/null || true

    # Der Inhalt wird noch einmal von der Platte gelesen - geschrieben ist
    # geschrieben. Passt er nicht, bleibt keine kaputte apt-Liste zurueck.
    content="$(cat "$target" 2>/dev/null || true)"
    if ! gitssh_apt_source_verify "$target"; then
        error "apt-Quellliste ist ungueltig - sie wird zurueckgebaut, damit apt nicht kaputt bleibt."
        gitssh_apt_source_rollback "$target"
        return 1
    fi

    debug "apt-Quellliste geschrieben: ${target} (${content})"
    return 0
}

# Lädt den Keyring der GitHub CLI herunter und prüft ihn.
#
# SICHERHEIT: Der Keyring wird von apt benutzt, um die Pakete der GitHub CLI
# zu prüfen. Ein ungeprüft geladener Keyring wäre eine Einfalltür: Wer ihn
# austauscht, kann eigene Pakete einschleusen. Geprüft wird deshalb der
# Fingerprint - die offiziell von GitHub dokumentierten Werte sind:
#   2C6106201985B60E6C7AC87323F3D4EA75716059
#   7F38BBB59D064DBCB3D84D725612B36462313325
# (Der Keyring kann beide Schluessel enthalten - die Rotation von 2026 hat
# einen zweiten hinzugefuegt.)
GITS_CLI_KEYRING_URL="https://cli.github.com/packages/githubcli-archive-keyring.gpg"
GITS_CLI_KEYRING_FILE="/usr/share/keyrings/githubcli-archive-keyring.gpg"
GITS_CLI_KEY_FINGERPRINTS="2C6106201985B60E6C7AC87323F3D4EA75716059 7F38BBB59D064DBCB3D84D725612B36462313325"

gitssh_fetch_cli_keyring() {
    local tmp fingerprints fingerprint known found=0

    tmp="$(mktemp 2>/dev/null)" || tmp=""
    if [ -z "$tmp" ]; then
        error "Temporärdatei für den Keyring konnte nicht angelegt werden."
        return 1
    fi

    if ! curl -fsSL "$GITS_CLI_KEYRING_URL" -o "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        error "Der Keyring der GitHub CLI konnte nicht geladen werden: ${GITS_CLI_KEYRING_URL}"
        return 1
    fi

    # Ohne gpg laesst sich der Fingerprint nicht bestimmen. Dann wird
    # gewarnt - apt prueft die Pakete immerhin mit dem Keyring selbst.
    if ! command -v gpg >/dev/null 2>&1; then
        warning "gpg ist nicht installiert - der Fingerprint des Keyrings konnte nicht geprüft werden."
        warning "Offiziell dokumentierte Fingerprints: ${GITS_CLI_KEY_FINGERPRINTS}"
    else
        fingerprints="$(gpg --show-keys --with-colons "$tmp" 2>/dev/null \
            | grep -E '^fpr:::::::::[0-9A-F]+:' \
            | cut -d: -f10 | sort -u)"

        if [ -z "$fingerprints" ]; then
            rm -f "$tmp"
            error "Der geladene Keyring enthält keinen lesbaren Fingerprint - er wird nicht verwendet."
            return 1
        fi

        for fingerprint in $fingerprints; do
            known=0
            for candidate in $GITS_CLI_KEY_FINGERPRINTS; do
                [ "$fingerprint" = "$candidate" ] && known=1
            done
            if [ "$known" != "1" ]; then
                rm -f "$tmp"
                error "Unbekannter Fingerprint im Keyring der GitHub CLI: ${fingerprint}"
                error "Erwartet wird einer von: ${GITS_CLI_KEY_FINGERPRINTS}"
                error "Der Keyring wird nicht verwendet - bitte die Verbindung pruefen."
                return 1
            fi
            found=1
        done

        if [ "$found" = "1" ]; then
            success "Fingerprint des Keyrings geprüft: $(printf '%s' "$fingerprints" | tr '\n' ' ')"
        fi
    fi

    if ! run_cmd mkdir -p "$(dirname "$GITS_CLI_KEYRING_FILE")"; then
        rm -f "$tmp"
        return 1
    fi

    if ! run_cmd cp "$tmp" "$GITS_CLI_KEYRING_FILE"; then
        rm -f "$tmp"
        error "Der Keyring konnte nicht nach ${GITS_CLI_KEYRING_FILE} kopiert werden."
        return 1
    fi
    rm -f "$tmp"

    run_cmd chmod go+r "$GITS_CLI_KEYRING_FILE"
    return 0
}

# Installiert die GitHub CLI je nach Distribution - nur für github.com
gitssh_install_cli() {
    local apt_list
    install_package "curl" || return 1

    case "$OS_ID" in
        ubuntu|debian)
            apt_list="/etc/apt/sources.list.d/github-cli.list"

            gitssh_fetch_cli_keyring || return 1

            # Die Architektur ist bereits aufgeloest - die Zeile entsteht
            # ohne Command-Substitution und damit ohne "Malformed entry".
            if ! gitssh_write_apt_source "$apt_list"; then
                error "Die apt-Quellliste fuer die GitHub CLI konnte nicht geschrieben werden."
                return 1
            fi

            # Ein fehlgeschlagener apt-Lauf darf nicht auf dem System
            # bleiben: die Quelle wird zurueckgebaut, damit apt benutzbar
            # bleibt und die naechsten Module nicht scheitern.
            if ! run_eval "$PKG_UPDATE"; then
                error "apt update ist fehlgeschlagen - die GitHub-CLI-Quelle wird zurueckgebaut."
                gitssh_apt_source_rollback "$apt_list"
                return 1
            fi

            # Die Quelle ist bestaetigt - der Rueckbau-Snapshot wird nicht
            # mehr gebraucht und kann verschwinden.
            gitssh_apt_source_snapshot_cleanup

            install_package "gh" || return 1
            ;;
        centos|rhel|rocky|almalinux|fedora|opensuse*|sles|arch)
            install_package "gh" || return 1
            ;;
        *)
            warning "Automatische Installation für $OS_ID nicht verfügbar."
            echo "Installiere gh manuell: https://github.com/cli/cli/blob/trunk/docs/install_linux.md"
            return 1
            ;;
    esac

    command -v gh >/dev/null 2>&1
}

# Verbindungsprobe zum Git-Dienst
gitssh_test_connection() {
    local target_user="$1"
    local host="${2:-$GITS_GITHUB_HOST}"

    # Im Dry-Run wird nichts ausgeführt - run_cmd liefert dann nur die
    # angezeigte Zeile auf stderr, die Pipe-Auswertung ergäbe also einen
    # irreführenden Fehler.
    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] Verbindungstest zu ${host} würde laufen${C_RESET}" >&2
        return 0
    fi

    # BatchMode=yes verhindert, dass ssh auf eine Passwortabfrage wartet -
    # ohne das blieb der Aufruf haengen, wenn der Benutzer den ssh-keyscan
    # abgelehnt hat und der Host-Key deshalb nicht in known_hosts steht.
    # StrictHostKeyChecking=yes bricht in dem Fall sofort ab, statt den
    # Host-Key ungeprueft zu uebernehmen.
    sudo -u "$target_user" ssh -T \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=yes \
        -o ConnectTimeout=15 \
        "git@${host}" 2>&1 | grep -q "successfully authenticated"
}

# Entfernt den zu <host> gehörenden Block aus einer ssh_config-Datei und
# schreibt das Ergebnis auf stdout: von der "Host <host>"-Zeile bis zur
# nächsten "Host"-Zeile bzw. bis zum Dateiende. Der Aufrufer ersetzt damit
# atomar, statt zu duplizieren.
#
# $1 = Datei; "-" liest aus stdin
gitssh_strip_host_block() {
    local config_file="$1"
    local host="$2"

    awk -v want="$host" '
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            if (line ~ /^Host([ \t]|=)/) {
                sub(/^Host([ \t]|=)[ \t]*/, "", line)
                sub(/[ \t]+$/, "", line)
                skip = 0
                count = split(line, patterns, /[ \t]+/)
                for (i = 1; i <= count; i++) {
                    if (patterns[i] == want) { skip = 1 }
                }
            }
            if (!skip) { print }
        }
    ' "$config_file"
}

# Legt die Blöcke in die ssh_config: je Dienst mit eigenem Block ein
# "Host <hostname>"-Eintrag mit eigenem IdentityFile und IdentitiesOnly yes.
# Ein zum gleichen Host vorhandener Block wird ersetzt, nicht dupliziert.
#
# Wichtig: Die neuen Blöcke stehen VOR dem vorhandenen Inhalt. OpenSSH gilt
# "first obtained value wins" - ein "Host *"-Block, der weiter oben steht,
# würde sonst mit seinem "User" oder "IdentityFile" gewinnen und die Werte
# des Modul-Blocks (User git, eigener IdentityFile) aushebeln.
gitssh_write_ssh_config() {
    local ssh_dir="$1"
    local target_user="$2"
    local key_comment="$3"
    local config_file="$ssh_dir/config"
    local entry host short own url block tmp rest
    local written=0
    local blocks="" hosts=""

    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own url <<< "$entry"

        # "eigener Block" 0 = der Dienst nutzt den generischen Key und
        # bekommt deshalb bewusst keinen Eintrag in die ssh_config.
        [ "$own" = "1" ] || continue

        # Der Kommentar steht INNERHALB des Blocks. gitssh_strip_host_block
        # entfernt den Bereich ab der "Host"-Zeile - ein Kommentar davor
        # wuerde bei jedem Lauf stehen bleiben und sich verdoppeln.
        block="Host ${host}
    # ${host} - Git-Zugriff, Key-Kommentar: ${key_comment}
    HostName ${host}
    User git
    IdentityFile ~/.ssh/id_ed25519_${short}
    IdentitiesOnly yes"

        blocks="${blocks}${block}"$'\n\n'
        hosts="${hosts}${host}"$'\n'
        written=1
    done

    if [ "$written" = "0" ]; then
        debug "Kein Dienst mit eigenem Block - die ssh_config bleibt unverändert."
        return 0
    fi

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde in ${config_file} die Blöcke voranstellen:${C_RESET}"
        printf '%s\n' "$blocks"
        return 0
    fi

    create_backup "$config_file"

    # Bestehende Blöcke der betroffenen Hosts entfernen (Ersetzen, nicht
    # Verdoppeln) - der Rest der Datei bleibt unangetastet.
    rest=""
    if [ -f "$config_file" ]; then
        rest="$(cat "$config_file" 2>/dev/null || true)"
    fi

    for host in $hosts; do
        if ! rest="$(printf '%s\n' "$rest" | gitssh_strip_host_block - "$host")"; then
            error "ssh_config konnte nicht gelesen werden: ${config_file}"
            return 2
        fi
    done

    tmp="$(mktemp "${config_file}.XXXXXX" 2>/dev/null)" || tmp=""
    if [ -z "$tmp" ]; then
        error "Temporärdatei für die ssh_config konnte nicht angelegt werden."
        return 2
    fi

    if ! { printf '%s\n' "$blocks"; printf '%s\n' "$rest"; } > "$tmp"; then
        rm -f "$tmp"
        error "ssh_config konnte nicht geschrieben werden: ${config_file}"
        return 2
    fi

    if ! cat "$tmp" > "$config_file"; then
        rm -f "$tmp"
        error "ssh_config konnte nicht an ${config_file} uebergeben werden."
        return 2
    fi
    rm -f "$tmp"

    gitssh_apply_perms "$target_user" "$config_file" 600
    success "ssh_config: Blöcke für ${written} Dienst(e) gesetzt (IdentitiesOnly yes)"
    log_action "GIT_SSH" "ssh_config blocks written for ${written} service(s)"
    return 0
}

# Die Weboberfläche, in der der öffentliche Key eingetragen wird.
gitssh_settings_url() {
    local host="$1" url="$2"

    if [ "$host" = "$GITS_GITHUB_HOST" ]; then
        echo "https://github.com/settings/keys"
    elif [ -n "$url" ]; then
        echo "${url%/}/user/settings/keys"
    else
        echo "die SSH-Key-Einstellungen von ${host}"
    fi
}

# Ergänzt known_hosts um den Host-Key des Dienstes, falls dort noch keiner
# steht. Vertrauen auf erstes Mal ist eine Entscheidung, deshalb ist die
# Vorgabe "n".
gitssh_known_hosts_add() {
    local ssh_dir="$1"
    local target_user="$2"
    local host="$3"
    local known_hosts="$ssh_dir/known_hosts"

    if [ -f "$known_hosts" ] && grep -qF "$host" "$known_hosts" 2>/dev/null; then
        debug "known_hosts enthält bereits einen Eintrag für ${host}."
        return 0
    fi

    if ! ask_yes_no "Host-Key von ${host} per ssh-keyscan übernehmen?" "n"; then
        warning "known_hosts bleibt für ${host} unverändert - der erste Verbindungsversuch fragt dann nach."
        return 0
    fi

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde 'ssh-keyscan -H ${host}' an ${known_hosts} anhängen${C_RESET}"
        return 0
    fi

    create_backup "$known_hosts"
    run_cmd mkdir -p "$ssh_dir"
    run_eval "ssh-keyscan -H ${host} >> '${known_hosts}' 2>/dev/null"
    gitssh_apply_perms "$target_user" "$known_hosts" 600
    return 0
}

# Erzeugt einen Key, sofern noch keiner existiert. Ein vorhandener Key wird
# nur auf ausdrückliche Zustimmung ersetzt und vorher gesichert - sonst
# hätte der Benutzer seinen Schlüssel wörtlich nicht mehr.
gitssh_ensure_key() {
    local ssh_dir="$1"
    local target_user="$2"
    local key_file="$3"
    local key_comment="$4"
    local generate=0

    if [ -f "$key_file" ]; then
        if ask_yes_no "SSH-Key ${key_file} existiert bereits - neu erzeugen?" "n"; then
            info "Sichere den vorhandenen Key..."
            create_backup "$key_file"
            [ -f "${key_file}.pub" ] && create_backup "${key_file}.pub"

            # ssh-keygen fragt bei einer vorhandenen Datei selbst nach
            # ("Overwrite (y/n)?") - das ist eine zweite, unangekuendigte
            # Rueckfrage im TUI-Kindprozess (sie liest /dev/tty). Die
            # Sicherung existiert, also wird die alte Datei entfernt und der
            # Key ohne weitere Rueckfrage neu erzeugt.
            run_cmd rm -f "$key_file" "${key_file}.pub"
            generate=1
        else
            info "Vorhandener Key bleibt unverändert: ${key_file}"
            log_action "GIT_SSH" "existing key kept: $key_file"
        fi
    else
        generate=1
    fi

    if [ "$generate" != "1" ]; then
        return 0
    fi

    info "Generiere ed25519 SSH-Key: ${key_comment}"
    echo "  Datei: ${key_file}"

    run_cmd mkdir -p "$ssh_dir"
    run_cmd chmod 700 "$ssh_dir"

    # -q unterdrueckt den Fortschrittstext von ssh-keygen.
    if ! run_cmd ssh-keygen -q -t ed25519 -C "$key_comment" -f "$key_file" -N ""; then
        error "SSH-Key konnte nicht erzeugt werden: ${key_file}"
        return 2
    fi

    gitssh_apply_perms "$target_user" "$key_file" 600
    gitssh_apply_perms "$target_user" "${key_file}.pub" 644
    [ "$target_user" != "root" ] && run_cmd chown "$target_user:$target_user" "$ssh_dir"

    if [ "$DRY_RUN" = "1" ]; then
        info "[DRY-RUN] Key-Kommentar: ${key_comment}"
        info "[DRY-RUN] Key-Datei:    ${key_file}"
    else
        success "✅ SSH-Key erzeugt: ${key_comment} (${key_file})"
    fi
    log_action "GIT_SSH" "SSH key generated: $key_comment ($key_file)"
    return 0
}

# ==============================================================================
# API-Upload-Helfer (Top-Level, damit sie in module_main() verfuegbar sind)
# ==============================================================================
    # ==============================================================================
# API-Upload: öffentlichen Schlüssel beim Dienst registrieren
# ==============================================================================
# Löst das Token für einen Dienst auf. Reihenfolge:
#   1. GIT_SSH_TOKEN_<KURZNAME> aus der Umgebung oder --set
#   2. interaktive verdeckte Abfrage
# Gibt das Token auf stdout aus, legt den Status in $GITS_TOKEN_STATE ab
# (found / asked / missing / empty).
# "empty" = der Benutzer wollte die API-Registrierung, hat aber keinen
# Token abgegeben - das Modul bricht in dem Fall ab.
GITS_TOKEN_STATE=""
GITS_RESOLVED_TOKEN=""

# Liest einen API-Token verdeckt ein (nie im Log, nie in der History).
#
# Anders als der Helfer ask_secret bricht diese Abfrage bei leerer Eingabe
# sofort ab: ein leerer Token darf nicht bis zum API-Aufruf durchrutschen.
# Dort wuerde er als HTTP 401 ("Berechtigung oder Token falsch") gemeldet
# und die eigentliche Ursache - es wurde gar kein Token abgegeben -
# verschleiert.
#
# $1 = Prompt, $2 = Name der Zielvariablen
gitssh_ask_token() {
    local prompt="$1" varname="$2"
    local input="" confirm_input="" attempt=0

    while [ "$attempt" -lt 3 ]; do
        attempt=$((attempt + 1))
        echo -e "${C_CYAN}${prompt}: ${C_RESET}" >&2
        if ! read -rs input; then
            echo "" >&2
            error "Keine Eingabe mehr verfuegbar (EOF) - Abfrage abgebrochen."
            return 1
        fi
        echo "" >&2

        if [ -z "$input" ]; then
            # Leerer Token: hier abbrechen, nicht weiterfragen.
            return 1
        fi

        echo -e "${C_CYAN}${prompt} (wiederholen): ${C_RESET}" >&2
        if ! read -rs confirm_input; then
            echo "" >&2
            error "Keine Eingabe mehr verfuegbar (EOF) - Abfrage abgebrochen."
            return 1
        fi
        echo "" >&2

        if [ "$input" = "$confirm_input" ]; then
            printf -v "$varname" '%s' "$input"
            unset confirm_input
            return 0
        fi

        warning "Die Eingaben stimmen nicht ueberein - bitte erneut eingeben."
    done

    error "Der Token wurde dreimal nicht bestaetigt - Abfrage abgebrochen."
    return 1
}

gitssh_resolve_token() {
    local short="$1"
    # Grossschreibung: der Dienst heisst "github", die Variable
    # GIT_SSH_TOKEN_GITHUB. Ohne ${short^^} wuerde nie ein Token gefunden.
    local var_name="GIT_SSH_TOKEN_${short^^}"
    GITS_RESOLVED_TOKEN="${!var_name:-}"
    GITS_TOKEN_STATE="missing"

    if [ -n "$GITS_RESOLVED_TOKEN" ]; then
        GITS_TOKEN_STATE="found"
        return 0
    fi

    if [ "$NON_INTERACTIVE" = "1" ]; then
        debug "Kein Token fuer $short ($var_name) gesetzt - nicht-interaktiv."
        return 1
    fi

    echo ""
    if ask_yes_no "Soll der Key automatisch über die API bei $short registriert werden? (Token erforderlich)" "n"; then
        if ! gitssh_ask_token "API-Token für $short" GITS_RESOLVED_TOKEN; then
            # Leerer Token (oder abgebrochene Eingabe): es darf kein
            # API-Aufruf mit leerem Token erfolgen. Der Zustand "empty"
            # unterscheidet diesen Fall von "der Benutzer will die API
            # gar nicht" - nur dort bricht das Modul ab.
            GITS_RESOLVED_TOKEN=""
            GITS_TOKEN_STATE="empty"
            return 1
        fi
        GITS_TOKEN_STATE="asked"
        return 0
    fi

    GITS_RESOLVED_TOKEN=""
    GITS_TOKEN_STATE="missing"
    return 1
}

# Baut API-Endpunkt und Auth-Header für einen Dienst.
# GitHub: eigenes API-Host, Bearer. Forgejo/Gitea: <basis>/api/v1, "token".
gitssh_api_endpoint() {
    local host="$1" base_url="$2"
    if [ "$host" = "github.com" ]; then
        echo "https://api.github.com/user/keys"
    else
        echo "${base_url%/}/api/v1/user/keys"
    fi
}

# Maskiert einen Wert für eine curl-Konfiguration.
#
# In einer curl-Konfiguration stehen die Werte in doppelten Anführungszeichen.
# Ein Backslash oder ein Anführungszeichen darin muss mit einem Backslash
# maskiert werden, sonst endet der Wert an der falschen Stelle. Zeilenumbrüche
# gibt es in einer Konfiguration nicht - sie würden sie zerreißen und werden
# deshalb zu Leerzeichen.
gitssh_curl_escape() {
    local value="$1"

    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//$'\n'/ }"

    printf '%s' "$value"
}

# Baut eine curl-Konfiguration für einen API-Aufruf.
#
# SICHERHEIT: Der Authorization-Header steht in dieser Konfiguration und damit
# weder in der Kommandozeile (argv - jeder lokale Benutzer kann sie über
# /proc/<pid>/cmdline auslesen) noch im Logfile. Die Konfiguration wird dem
# curl-Prozess über stdin ("--config -") übergeben.
#
# $1 = Methode, $2 = URL, $3 = Authorization-Header, $4 = optionaler JSON-Body
gitssh_curl_config() {
    local method="$1" url="$2" auth="$3" body="${4:-}"

    printf 'silent\n'
    printf 'show-error\n'
    printf 'max-time = 30\n'
    printf 'request = "%s"\n' "$(gitssh_curl_escape "$method")"
    printf 'url = "%s"\n' "$(gitssh_curl_escape "$url")"
    printf 'header = "%s"\n' "$(gitssh_curl_escape "$auth")"

    if [ -n "$body" ]; then
        printf 'header = "Content-Type: application/json"\n'
        printf 'data = "%s"\n' "$(gitssh_curl_escape "$body")"
    fi
}

# Listen-Endpunkt zum Auflisten vorhandener Keys (GET ohne ID)
gitssh_list_endpoint() {
    local host="$1" base_url="$2"
    gitssh_api_endpoint "$host" "$base_url"
}

gitssh_auth_header() {
    local host="$1" token="$2"
    # Forgejo verlangt historisch das Wort "token" vor dem Wert; GitHub
    # erwartet Bearer. Beides wird von den jeweiligen Diensten akzeptiert.
    if [ "$host" = "github.com" ]; then
        echo "Authorization: Bearer $token"
    else
        echo "Authorization: token $token"
    fi
}

# Nennt die passende Token-Berechtigung. Gerade weil GitHub fehlende Rechte
# hinter 404 versteckt, ist der Hinweis hier das Einzige, was weiterhilft.
gitssh_hint_scope() {
    local host="$1"
    echo ""
    echo -e "  ${host} benötigt am Token:"
    if [ "$host" = "github.com" ]; then
        echo "    admin:public_key  (\"Full control of user public keys\")"
        echo ""
        echo "  ACHTUNG: Nicht 'write:admin:ssh_signing_key' vergeben - das gilt"
        echo "  fuer Signier-Keys (Commit-Signaturen), nicht fuer Anmelde-Keys."
        echo "  Ein Token mit nur diesem Scope liefert bei /user/keys HTTP 404."
    else
        echo "    fine-grained: Kategorie \"user\" auf \"Lesen und Schreiben\""
        echo "                  (entspricht dem klassischen Scope write:user)"
        echo "    klassisch:     Scope \"write:user\""
        echo ""
        echo "  Repository-Zugriff NICHT auf \"Bestimmte Repositories\" stellen:"
        echo "  damit sind laut Forgejo-Doku ausschliesslich die Scopes"
        echo "  read/write:repository und read/write:issue erlaubt - \"user\""
        echo "  waere damit gar nicht erst auswaehlbar."
        echo ""
        echo "  Der Authorization-Header muss 'Authorization: token <token>'"
        echo "  sein, Forgejo verlangt das Wort 'token' davor."
    fi
    echo ""
}

# Registriert den öffentlichen Key per API beim Dienst.
#
# WICHTIG: Der Token darf weder im Log noch in der Kommandozeile stehen.
#   * run_eval protokolliert sein Argument im Logfile - deshalb wird der
#     Aufruf hier direkt ausgeführt und nicht über run_eval.
#   * Ein Argument im argv steht lesbar in /proc/<pid>/cmdline - deshalb
#     geht der Authorization-Header über eine curl-Konfiguration auf stdin
#     ("--config -") und nicht über "-H".
gitssh_upload_key_via_api() {
    local host="$1" short="$2" base_url="$3"
    local pub_file="$4" comment="$5" token="$6"
    local endpoint auth payload payload_key title code body response_file

    endpoint="$(gitssh_api_endpoint "$host" "$base_url")"
    auth="$(gitssh_auth_header "$host" "$token")"
    title="$comment"

    if ! command -v curl >/dev/null 2>&1; then
        warning "curl ist nicht installiert - Key muss manuell hochgeladen werden."
        return 1
    fi

    payload_key="$(tr -d '\n' < "$pub_file" 2>/dev/null || true)"
    [ -n "$payload_key" ] || payload_key="ssh-ed25519 <wird bei der Ausführung erzeugt>"
    payload=$(printf '{"title":"%s","key":"%s"}' "$title" "$payload_key")

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde POST ${endpoint} (Titel: ${title}, Token: $(mask_secret "$token"))${C_RESET}" >&2
        log_action "DRY-RUN" "upload public key to ${endpoint}"
        return 0
    fi

    response_file=$(mktemp)
    code=$(gitssh_curl_config POST "$endpoint" "$auth" "$payload" \
        | curl --config - --output "$response_file" --write-out '%{http_code}' 2>/dev/null)
    # curl schreibt bei einem Verbindungsfehler selbst "000" - ein zusaetzliches
    # "|| echo 000" haengte ein zweites an ("000000") und passte in keinen Fall.
    code="${code:-000}"

    case "$code" in
        200|201)
            success "Key bei $host registriert (Titel: $title)"
            rm -f "$response_file"
            return 0
            ;;
        422)
            # 422 ist mehrdeutig. Live gemessen liefern beide Dienste bei
            # "Key existiert schon" HTTP 422 mit komplett unterschiedlichem Text:
            #   GitHub:  "key is already in use"
            #   Forgejo: "Key content has been used as non-deploy key"
            # Und bei einem kaputten Key:
            #   GitHub:  "key is invalid. You must supply a key in ..."
            # Deshalb wird die Meldung ausgewertet statt 422 pauschal als
            # Erfolg zu werten - sonst wuerde ein ungueltiger Key als Erfolg
            # gemeldet, und bei Forgejo wuerde der Normalfall als Fehler.
            body=$(head -c 400 "$response_file" 2>/dev/null)
            if printf '%s' "$body" | grep -qiE 'already|been used|in use|existiert'; then
                success "Key bei $host bereits registriert"
                rm -f "$response_file"
                return 0
            fi
            error "Key bei $host abgelehnt - der oeffentliche Key ist ungueltig."
            if printf '%s' "$body" | grep -qi 'message'; then
                local reason
                reason=$(printf '%s' "$body" | sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
                [ -n "$reason" ] && echo "     Grund: $reason"
            fi
            debug "Antwort: $body"
            rm -f "$response_file"
            return 1
            ;;
        401|403)
            error "Token für $host abgelehnt (HTTP $code) - Berechtigung oder Token falsch."
            gitssh_hint_scope "$host"
            body=$(head -c 200 "$response_file" 2>/dev/null)
            debug "Antwort: $body"
            rm -f "$response_file"
            return 1
            ;;
        404)
            # GitHub verbirgt fehlende Berechtigungen hinter 404 statt 403.
            # Ein gueltiger Token ohne public_key-Scope landet hier.
            error "HTTP 404 von $host - der Token hat sehr wahrscheinlich die falsche Berechtigung."
            gitssh_hint_scope "$host"
            body=$(head -c 200 "$response_file" 2>/dev/null)
            debug "Antwort: $body"
            rm -f "$response_file"
            return 1
            ;;
        *)
            error "Key-Upload zu $host fehlgeschlagen (HTTP $code)"
            body=$(head -c 200 "$response_file" 2>/dev/null)
            debug "Antwort: $body"
            rm -f "$response_file"
            return 1
            ;;
    esac
}
# ============================================================================
# API-Rotation: veraltete Keys desselben Titels aufspueren und entfernen
# ============================================================================
# Gibt die IDs von Keys aus, die zwar denselben Titel tragen, aber ein anderes
# Key-Material haben als das, was lokal gerade benutzt wird. Das sind genau die
# Reste aus frueheren Laeufen - die werden beim Rotieren entsorgt.
#
# Der aktuelle Key wird NIE geloescht: waere er weg, waere der Zugang weg.
gitssh_find_stale_key_ids() {
    local host="$1" base_url="$2" token="$3"
    local comment="$4" current_key="$5"
    local endpoint auth listing

    if ! command -v python3 >/dev/null 2>&1; then
        debug "python3 fehlt - veraltete Keys koennen nicht erkannt werden."
        return 1
    fi

    endpoint="$(gitssh_list_endpoint "$host" "$base_url")"
    auth="$(gitssh_auth_header "$host" "$token")"

    # Der Token geht über die curl-Konfiguration auf stdin - er darf weder im
    # argv noch im Log stehen.
    listing=$(gitssh_curl_config GET "$endpoint" "$auth" \
        | curl --config - 2>/dev/null) || return 1

    printf '%s' "$listing" | python3 -c '
import json, sys
current = sys.argv[1]
comment = sys.argv[2]

def key_material(value):
    """Nur Typ und Base64-Anteil vergleichen.

    Der Teil hinter dem Key ist ein Kommentar ("ssh-ed25519 AAAA... mein-host")
    und wird von manchen Diensten gar nicht zurueckgegeben. Wurde der ganze
    String verglichen, gaebe der Dienst einen Key ohne Kommentar zurueck und
    der gerade benutzte Key wuerde als "fremd" eingestuft und geloescht.
    """
    return " ".join(str(value).split()[:2])

if not current.strip():
    # Ohne bekannten aktuellen Key wird nichts geloescht - im Zweifel halten.
    sys.exit(0)

try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)

if isinstance(data, dict):
    data = [data]

wanted = key_material(current)

for entry in data:
    if not isinstance(entry, dict):
        continue
    if entry.get("title") == comment and key_material(entry.get("key", "")) != wanted:
        key_id = entry.get("id")
        if key_id is not None:
            print(key_id)
' "$current_key" "$comment" 2>/dev/null
}

# Loescht genau einen Key beim Dienst.
gitssh_delete_key() {
    local host="$1" base_url="$2" token="$3" key_id="$4"
    local endpoint auth code

    endpoint="$(gitssh_api_endpoint "$host" "$base_url")"
    auth="$(gitssh_auth_header "$host" "$token")"

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde DELETE ${endpoint}/${key_id}${C_RESET}" >&2
        log_action "DRY-RUN" "delete stale key ${key_id} at ${host}"
        return 0
    fi

    code=$(gitssh_curl_config DELETE "${endpoint}/${key_id}" "$auth" \
        | curl --config - --output /dev/null --write-out '%{http_code}' 2>/dev/null)
    # Siehe gitssh_upload_key_via_api: curl schreibt "000" selbst, ein
    # zusaetzliches "|| echo 000" ergaebe "000000".
    code="${code:-000}"

    case "$code" in
        200|204)
            success "  Veralteten Key ${key_id} bei $host entfernt."
            return 0
            ;;
        404)
            debug "Key ${key_id} bei $host existiert nicht mehr."
            return 0
            ;;
        *)
            error "  Löschen von Key ${key_id} bei $host fehlgeschlagen (HTTP $code)."
            return 1
            ;;
    esac
}



module_main() {
    local target_user home_dir ssh_dir key_comment entry host short own url
    local generic_key generic_needed=0 github_authed=0
    local short_name

    # Der Schalter entscheidet, ob das Modul laeuft. module_switch_enabled
    # gibt auch dann 0 zurueck, wenn der Benutzer das Modul gesondert
    # benannt hat (--modules oder Nummer) - dann laeuft es auch ohne
    # gesetzten Schalter.
    if ! module_switch_enabled INSTALL_GIT_SSH; then
        skip "INSTALL_GIT_SSH ist nicht gesetzt - Git-SSH-Keys werden nicht eingerichtet."
        return 1
    fi

    echo ""
    info "Richte Git SSH-Keys ein..."
    debug "Starte Git SSH-Key Setup"
    log_action "GIT_SSH" "Starting git ssh key setup"

    gitssh_parse_services
    if [ ${#GITS_SERVICES[@]} -eq 0 ]; then
        warning "GIT_SSH_SERVICES enthält keinen gültigen Eintrag - es gibt nichts einzurichten."
        return 1
    fi

    # --- git installieren falls nicht vorhanden ---
    if ! command -v git >/dev/null 2>&1; then
        info "Installiere git..."
        if ! install_package "git"; then
            error "git Installation fehlgeschlagen."
            return 2
        fi
    fi

    # --- Ziel-User bestimmen ---
    if ! target_user="$(gitssh_resolve_user)"; then
        error "Kein gültiger Zielbenutzer gefunden - bitte GIT_SSH_USER prüfen."
        return 2
    fi

    home_dir="$(gitssh_user_home "$target_user")"
    ssh_dir="$home_dir/.ssh"
    key_comment="$(gitssh_key_comment)"
    short_name="$(hostname -s 2>/dev/null || hostname)"

    echo ""
    echo -e "${C_CYAN}===========================================${C_RESET}"
    echo -e "${C_CYAN}  Git SSH-Key Setup${C_RESET}"
    echo -e "${C_CYAN}===========================================${C_RESET}"
    echo ""
    echo -e "${C_BLUE}Zielbenutzer:${C_RESET} $target_user"
    echo -e "${C_BLUE}SSH-Key Kommentar:${C_RESET} ${key_comment}"
    echo -e "${C_BLUE}Git-Identitaet:${C_RESET} $(gitssh_git_name "$target_user") <$(gitssh_git_email "$short_name")>"

    # Der Plan steht bewusst auf stdout - so sieht man auch im Dry-Run, wie
    # die Keys auf den Servern heißen.
    echo ""
    echo "Geplante Dienste:"
    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own url <<< "$entry"
        if [ "$own" = "1" ]; then
            echo "  ${host} -> ${ssh_dir}/id_ed25519_${short} (eigener Block)"
        else
            echo "  ${host} -> ${ssh_dir}/id_ed25519 (generischer Key, kein eigener Block)"
            generic_needed=1
        fi
    done

    # Die benoetigte Token-Berechtigung steht hier bewusst VOR dem Lauf, nicht
    # erst im Fehlerfall. Wer einen Token anlegen will, soll die Anforderung
    # vorab sehen und nicht erst nach einem HTTP 404.
    echo ""
    echo "Benoetigte Token-Berechtigung (nur wenn die Keys automatisch registriert werden sollen):"
    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own url <<< "$entry"
        [ "$own" = "1" ] || continue
        if [ "$host" = "github.com" ]; then
            echo "  ${host}: GitHub-PAT mit admin:public_key"
        else
            echo "  ${host}: Forgejo-Token, Kategorie 'user' auf 'Lesen und Schreiben'"
        fi
        echo "    übergeben als GIT_SSH_TOKEN_$(printf '%s' "$short" | tr '[:lower:]' '[:upper:]')"
    done
    echo "    ohne Token werden die Keys nur ausgegeben und sind manuell zu hinterlegen."
    echo ""

    # --- GitHub CLI: nur für github.com, bei Forgejo/Gitea gibt es sie nicht ---
    if gitssh_has_service "$GITS_GITHUB_HOST"; then
        if command -v gh >/dev/null 2>&1; then
            echo -e "${C_GREEN}GitHub CLI (gh) ist installiert!${C_RESET}"
            echo ""

            # 'gh auth login' ist ein interaktiver Dialog - im Dry-Run und im
            # nicht-interaktiven Modus wird er nicht ausgeführt.
            local do_login=0
            if [ "$NON_INTERACTIVE" = "1" ] || [ "$DRY_RUN" = "1" ]; then
                info "GitHub CLI Login würde jetzt interaktiv gestartet."
            elif ask_yes_no "Möchtest du die GitHub CLI für das Setup verwenden? (Empfohlen - Key wird danach automatisch hochgeladen)" "y"; then
                do_login=1
            fi

            if [ "$do_login" = "1" ]; then
                echo ""
                echo -e "${C_YELLOW}=== GitHub CLI Login ===${C_RESET}"
                echo ""
                echo "Wähle im folgenden Dialog:"
                echo "  1. Account: GitHub.com"
                echo "  2. Protocol: SSH"
                echo "  3. Generate new SSH key: No   (der Key wird unten mit dem Namen dieses Servers erzeugt)"
                echo "  4. Authenticate: Login with a web browser"
                echo ""

                if sudo -u "$target_user" gh auth login; then
                    success "✅ GitHub CLI Authentifizierung erfolgreich!"
                    log_action "GIT_SSH" "GitHub CLI auth successful"
                    github_authed=1
                else
                    warning "GitHub CLI Login fehlgeschlagen - der Key wird manuell eingetragen."
                fi
            fi
        else
            echo -e "${C_YELLOW}GitHub CLI (gh) ist nicht installiert.${C_RESET}"
            echo ""

            local install_cli=0
            if [ "$NON_INTERACTIVE" = "1" ] || [ "$DRY_RUN" = "1" ]; then
                info "GitHub CLI würde jetzt installiert."
                install_cli=1
            elif ask_yes_no "Möchtest du die GitHub CLI installieren? (Empfohlen für einfachere Einrichtung)" "y"; then
                install_cli=1
            fi

            if [ "$install_cli" = "1" ]; then
                info "Installiere GitHub CLI..."
                if gitssh_install_cli && command -v gh >/dev/null 2>&1; then
                    success "GitHub CLI installiert."
                else
                    warning "GitHub CLI konnte nicht installiert werden."
                fi
            fi
        fi
    fi

    # --- Keys erzeugen ---
    echo ""
    echo -e "${C_YELLOW}=== SSH-Key Einrichtung ===${C_RESET}"
    echo ""

    run_cmd mkdir -p "$ssh_dir"
    run_cmd chmod 700 "$ssh_dir"
    [ "$target_user" != "root" ] && run_cmd chown "$target_user:$target_user" "$ssh_dir"

    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own url <<< "$entry"
        [ "$own" = "1" ] || continue

        if ! gitssh_ensure_key "$ssh_dir" "$target_user" \
                "${ssh_dir}/id_ed25519_${short}" "$key_comment"; then
            return 2
        fi
    done

    # Dienste ohne eigenen Block brauchen den generischen Key - sonst gäbe es
    # für sie gar keinen verwendbaren Schlüssel.
    if [ "$generic_needed" = "1" ]; then
        if ! gitssh_ensure_key "$ssh_dir" "$target_user" "${ssh_dir}/id_ed25519" "$key_comment"; then
            return 2
        fi
    fi

    # --- Öffentliche Keys anzeigen ---
    if [ "$DRY_RUN" != "1" ]; then
        for entry in "${GITS_SERVICES[@]}"; do
            IFS='|' read -r host short own url <<< "$entry"
            [ "$own" = "1" ] || continue

            if [ -f "${ssh_dir}/id_ed25519_${short}.pub" ]; then
                echo ""
                echo -e "${C_GREEN}=== ${host}: öffentlicher SSH-Key ===${C_RESET}"
                echo ""
                cat "${ssh_dir}/id_ed25519_${short}.pub"
                echo ""
                echo -e "${C_YELLOW}Bei ${host} unter den SSH-Keys eintragen:${C_RESET}"
                echo -e "  ${C_BLUE}$(gitssh_settings_url "$host" "$url")${C_RESET}"
                echo ""
            fi
        done
    fi

    # --- ~/.ssh/config ---
    gitssh_write_ssh_config "$ssh_dir" "$target_user" "$key_comment" || return 2

    # --- known_hosts ---
    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own url <<< "$entry"
        gitssh_known_hosts_add "$ssh_dir" "$target_user" "$host"
    done

# --- GitHub CLI: fertigen Key hochladen ---
    # Der Keyname folgt dem konfigurierten Kurznamen. Vorher war "github"
    # fest verdrahtet - konfigurierte der Benutzer "github.com|gh|1|...",
    # erzeugte das Modul "id_ed25519_gh.pub" und der CLI-Upload griff nie.
    local github_short=""
    github_short="$(gitssh_service_short "$GITS_GITHUB_HOST")" || github_short=""

    if [ "$github_authed" = "1" ] && [ -n "$github_short" ] \
        && [ -f "${ssh_dir}/id_ed25519_${github_short}.pub" ]; then
        echo ""
        info "Lade den Key über die GitHub CLI hoch..."
        run_cmd sudo -u "$target_user" gh ssh-key add \
            "${ssh_dir}/id_ed25519_${github_short}.pub" -t "$key_comment"

        if gitssh_test_connection "$target_user" "$GITS_GITHUB_HOST"; then
            success "✅ SSH-Verbindung zu $GITS_GITHUB_HOST funktioniert!"
        else
            warning "Verbindung zu $GITS_GITHUB_HOST nicht bestätigt - bitte den Key in der Weboberfläche prüfen."
        fi
    fi

    # --- Key über die API registrieren ---
    # Ohne Token bleibt der manuelle Weg: der öffentliche Key wird ausgegeben
    # und muss in der Weboberfläche hinterlegt werden.
    echo ""
    local uploaded=0 manual=0 token_failed=0
    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own url <<< "$entry"
        [ "$own" = "1" ] || continue

        local pub_file="${ssh_dir}/id_ed25519_${short}.pub"
        if [ ! -f "$pub_file" ] && [ "$DRY_RUN" != "1" ]; then
            debug "Kein oeffentlicher Key fuer $host vorhanden - Upload uebersprungen."
            manual=$((manual + 1))
            continue
        fi

        # Ohne Basis-URL laesst sich kein API-Endpunkt bilden - bei GitHub ist
        # die Basis fest eingebaut, bei allen anderen Diensten nicht. Ohne
        # diese Pruefung wuerde curl gegen "/api/v1/user/keys" laufen.
        if [ "$host" != "$GITS_GITHUB_HOST" ] && [ -z "$url" ]; then
            warning "Keine Basis-URL fuer $host - der Key kann nicht per API registriert werden."
            manual=$((manual + 1))
            continue
        fi

        if ! gitssh_resolve_token "$short"; then
            if [ "$GITS_TOKEN_STATE" = "empty" ]; then
                # Der Benutzer wollte die API-Registrierung, hat aber keinen
                # Token abgegeben. Es darf kein API-Aufruf mit leerem Token
                # erfolgen - der waere als HTTP 401 gemeldet worden und haette
                # die eigentliche Ursache verschleiert. Das Modul bricht ab;
                # ohne Token bleibt nur der manuelle Weg.
                skip "Kein API-Token fuer $short - ohne Token ist nur die manuelle Variante moeglich."
                skip "Bitte den oeffentlichen Key in der Weboberflaeche von $short hinterlegen."
                # Der Abbruch gilt nur fuer DIESEN Dienst: die uebrigen
                # Dienste werden weiter bearbeitet. Vorher brach das Modul
                # komplett ab - der zweite Dienst wurde nie bearbeitet.
                manual=$((manual + 1))
                token_failed=1
                continue
            fi
            manual=$((manual + 1))
            continue
        fi

        if gitssh_upload_key_via_api "$host" "$short" "$url" \
                "$pub_file" "$key_comment" "$GITS_RESOLVED_TOKEN"; then
            uploaded=$((uploaded + 1))

            # Erst jetzt - wo der aktuelle Key sicher registriert ist - werden
            # Reste aus frueheren Laeufen entfernt. Die Reihenfolge ist
            # bewusst: ansonsten gaebe es zwischen DELETE und POST kein
            # Fenster mit irgendeinem gueltigen Key.
            stale_ids=$(gitssh_find_stale_key_ids "$host" "$url" \
                "$GITS_RESOLVED_TOKEN" "$key_comment" \
                "$(tr -d '\n' < "$pub_file" 2>/dev/null || echo '')")
            for stale_id in $stale_ids; do
                gitssh_delete_key "$host" "$url" "$GITS_RESOLVED_TOKEN" "$stale_id"
            done
        else
            manual=$((manual + 1))
        fi
        GITS_RESOLVED_TOKEN=""
    done

    if [ "$uploaded" -gt 0 ]; then
        success "✅ $uploaded Schlüssel per API registriert."
    fi
    if [ "$manual" -gt 0 ]; then
        info "$manual Schlüssel müssen noch von Hand in der Weboberfläche hinterlegt werden."
        for entry in "${GITS_SERVICES[@]}"; do
            IFS='|' read -r host short own url <<< "$entry"
            [ "$own" = "1" ] || continue
            pub_file="${ssh_dir}/id_ed25519_${short}.pub"
            [ -f "$pub_file" ] || continue
            echo ""
            echo -e "  ${host} (Titel: ${key_comment}):"
            echo "    $(cat "$pub_file")"
        done
    fi

    # --- Git-Identität ---
    # Ohne user.name/user.email schlägt "git commit" auf dem Server fehl.
    gitssh_set_git_identity "$target_user" "$short_name"

    # Ein leerer Token war ein Fehler des Benutzers. Die übrigen Dienste
    # wurden trotzdem bearbeitet - der Auftrag ist aber für mindestens einen
    # Dienst unerfüllt. Das Modul meldet das als Skip (Exit 1).
    if [ "$token_failed" = "1" ]; then
        error "Für mindestens einen Dienst fehlte der API-Token - die manuelle Registrierung ist noch offen."
    fi

    # --- Zusammenfassung ---
    echo ""
    echo -e "${C_GREEN}===========================================${C_RESET}"
    echo -e "${C_GREEN}  Setup abgeschlossen!${C_RESET}"
    echo -e "${C_GREEN}===========================================${C_RESET}"
    echo ""
    echo -e "${C_BLUE}SSH-Key Kommentar:${C_RESET} ${key_comment} (${short_name})"
    echo -e "${C_BLUE}Git-Dienste:${C_RESET}"
    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own url <<< "$entry"
        if [ "$own" = "1" ]; then
            echo "  git clone git@${host}:<benutzer>/<repository>.git"
        else
            echo "  git clone git@${host}:<benutzer>/<repository>.git   (generischer Key)"
        fi
    done
    echo ""
    echo "authorized_keys wurde nicht verändert - diese Keys gelten nur für Git-Zugriffe."
    echo ""

    log_action "GIT_SSH" "Setup completed for ${#GITS_SERVICES[@]} service(s): $key_comment"

    # Mindestens ein Dienst blieb ohne API-Registrierung - das Modul ist dann
    # nicht vollständig abgeschlossen (Skip), aber kein Fehler.
    [ "$token_failed" = "1" ] && return 1

    return 0
}

module_status() {
    local target_user ssh_dir entry host short own
    local have=0 total=0

    if ! target_user="$(gitssh_resolve_user)"; then
        echo "kein Zielbenutzer ermittelbar"
        return 0
    fi

    ssh_dir="$(gitssh_user_home "$target_user")/.ssh"
    gitssh_parse_services

    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own _ <<< "$entry"
        [ "$own" = "1" ] || continue
        total=$((total + 1))
        [ -f "${ssh_dir}/id_ed25519_${short}" ] && have=$((have + 1))
    done

    if [ "$total" -eq 0 ]; then
        echo "kein Dienst mit eigenem Block konfiguriert"
    else
        echo "${have}/${total} eigene Git-Keys für '${target_user}'"
    fi
    return 0
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|IST|SOLL" aus und sonst nichts:
# show_audit ruft diese Funktion per $( ) auf, jedes zusaetzliche Output wuerde
# die Tabelle zerreissen.
module_audit() {
    local target_user ssh_dir entry host short own missing=""
    local have=0 total=0

    if ! module_switch_enabled INSTALL_GIT_SSH; then
        echo "info|Keine Git-SSH-Keys angefordert|INSTALL_GIT_SSH ist nicht gesetzt"
        return 0
    fi

    if ! target_user="$(gitssh_resolve_user)"; then
        echo "info|SSH-Keys nicht bewertbar|kein Zielbenutzer ermittelbar - GIT_SSH_USER, ADMIN_USER und root passen nicht"
        return 0
    fi

    ssh_dir="$(gitssh_user_home "$target_user")/.ssh"
    gitssh_parse_services

    for entry in "${GITS_SERVICES[@]}"; do
        IFS='|' read -r host short own _ <<< "$entry"
        [ "$own" = "1" ] || continue
        total=$((total + 1))
        if [ -f "${ssh_dir}/id_ed25519_${short}" ]; then
            have=$((have + 1))
        else
            missing="${missing:+$missing, }id_ed25519_${short} (${host})"
        fi
    done

    if [ "$total" -eq 0 ]; then
        echo "info|Keine Dienste mit eigenem Block|GIT_SSH_SERVICES enthält keinen Eintrag mit 'eigener Block'=1"
        return 0
    fi

    if [ "$have" -eq "$total" ]; then
        echo "ok|${have}/${total} Git-Keys für '${target_user}'"
    else
        echo "abweichung|${have}/${total} Git-Keys für '${target_user}'|${total}/${total} Git-Keys: ${missing}"
    fi
    return 0
}
