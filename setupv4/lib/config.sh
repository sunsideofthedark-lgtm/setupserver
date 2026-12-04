#!/bin/bash
# ==============================================================================
# setupv4/lib/config.sh - Konfiguration laden, mergen, validieren
# ==============================================================================
# Die Konfiguration ist eine Shell-.conf, die gesourct wird. Damit können
# Bedingungen, Listen und Schleifen verwendet werden, z. B.:
#
#   if [[ "$ROLE" == "web" ]]; then
#       NGINX=true
#   fi
#
# Ladereihenfolge (spätere Definition gewinnt):
#   1. Defaults aus dieser Datei
#   2. config/setup.conf
#   3. config/servers/<hostname>.conf  (Server-Profil, falls vorhanden)
#   4. Umgebungsvariablen (z. B. ZOT_API_KEY) - haben Vorrang vor der
#      Config-Datei, damit eine gesetzte Umgebung nicht stillschweigend
#      von der Datei ueberschrieben wird
#   5. --set KEY=WERT Argumente der Kommandozeile
#
# Punkt 4 wird in config_load umgesetzt: vor dem Sourcen werden die Werte
# der umgebungsrelevanten Schluessel gesichert (config_capture_env) und
# danach wiederhergestellt (config_restore_env). --set wird erst in
# setup.sh angewendet und hat damit die hoechste Prioritaet.
# ==============================================================================

CONFIG_FILE=""
CONFIG_LOADED=false
CONFIG_FILES_LOADED=()
CONFIG_PROFILE_LOADED=""

# Alle Schlüssel, die eine Konfiguration setzen darf. Wird gegen die tatsächlich
# in der Datei vorkommenden Zuweisungen geprüft, damit Tippfehler wie
# "INSAL_DOCKER=true" nicht stillschweigend ins Leere laufen.
# Der Test tests/test-modules.sh gleicht diese Liste mit den Defaults aus
# config_set_defaults() ab - neue Defaults müssen hier ergänzt werden.
CONFIG_KNOWN_KEYS=(
    MODULES
    SETUP_ROLE SERVER_ROLE SERVER_HOSTNAME TIMEZONE ADMIN_USER BACKUP_DIR
    DISABLE_ROOT_LOGIN REBOOT_AT_END
    SYSTEM_UPDATE AUTO_UPDATES SET_HOSTNAME SET_TIMEZONE
    SSH_PORT SSH_ALLOWED_USERS SSH_NETBIRD_ONLY SSH_KEY_TYPE
    CREATE_BACKUP_USER DB_BACKUP_USER CREATE_SHARED_DIR SHARED_DIR SHARED_GROUP
    SFTP_SUDOERS
    FIREWALL_OPEN_WEB_PORTS FIREWALL_HOSTS_PANGOLIN FIREWALL_HOSTS_KOMODO
    FIREWALL_EXTRA_PORTS
    FIREWALL_DOCKER_AUDIT FIREWALL_DOCKER_USER FIREWALL_DOCKER_PORTS
    FIREWALL_DOCKER_EXT_IF
    INSTALL_DOCKER INSTALL_NODEJS NODEJS_MAJOR INSTALL_TAILSCALE INSTALL_ZFS_ARC
    INSTALL_NGINX INSTALL_FAIL2BAN INSTALL_CROWDSEC INSTALL_NODE_EXPORTER
    INSTALL_NCUDU INSTALL_HTOP INSTALL_IOTOP INSTALL_NETHOGS INSTALL_TMUX
    INSTALL_GIT INSTALL_ZIP INSTALL_DB_CLIENTS INSTALL_CLAMAV INSTALL_NETBIRD
    NETBIRD_MGMT_URL NETBIRD_SETUP_KEY NETBIRD_CONFIGURE
    MESH_VPN MESH_BIND MESH_ROLLBACK_SECONDS MESH_VPN_HOST TAILSCALE_AUTH_KEY
    INSTALL_KOMODO KOMODO_PASSKEY KOMODO_ENDPOINT
    INSTALL_PANGOLIN PANGOLIN_SPK
    INSTALL_OMNISIGHT OMNISIGHT_URL OMNISIGHT_TOKEN OMNISIGHT_ROLE OMNISIGHT_INSTALL_URL
    INSTALL_GIT_SSH GIT_SSH_USER GIT_KEY_COMMENT_DOMAIN GIT_SSH_SERVICES
    GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL
    GIT_SSH_TOKEN_GITHUB GIT_SSH_TOKEN_FORGEJO
    ZOT_MIRRORS ZOT_ENDPOINT ZOT_USERNAME ZOT_API_KEY ZOT_DOCKER_LOGIN
    MAINTENANCE_DISK_MONITOR MAINTENANCE_LOGROTATE
    TUNING_SYSCTL TUNING_SWAP TUNING_SWAP_SIZE TUNING_JOURNALD TUNING_JOURNALD_MAXUSE
)

# Interne Namen des Setup. Sie steuern den Ablauf des Scripts selbst und
# duerfen nicht von aussen gesetzt werden: ein gesetztes PATH aendert, worauf
# run_cmd und manage_service zugreifen, ein gesetztes LOGFILE schreibt das
# Protokoll an eine fremde Stelle, ein gesetztes SETUP_DIR laesst die Module
# an einem anderen Ort suchen.
CONFIG_INTERNAL_KEYS=(
    SETUP_HOME SETUP_DIR SETUP_TARGET_HOME SETUP_VERSION ORIGIN_DIR
    MODULES_DIR LIB_DIR CONFIG_DIR SERVERS_CONFIG_DIR LOG_DIR LOGFILE
    PATH IFS
    DEBUG DRY_RUN NON_INTERACTIVE ASSUME_YES
    SETUPV4_RELOCATED SETUPV4_TUI_CHILD TUI_LOG TUI_PROGRESS
    TUI_CHILD TUI_CHILD_PID TUI_KEY TUI_LINES TUI_COLS TUI_ENTERED
    CONFIG_FILE CONFIG_LOADED CONFIG_FILES_LOADED
    AVAILABLE_MODULES SELECTED_MODULES EXPLICIT_MODULES MODULE_RESULTS
    CURRENT_MODULE
    REBOOT_REASONS REBOOT_SOURCE REBOOT_NEEDED
    OS_ID OS_VERSION OS_NAME PKG_MANAGER PKG_UPDATE PKG_UPGRADE PKG_INSTALL
    PKG_AUTOREMOVE SERVICE_MANAGER FIREWALL_CMD SSH_CONFIG SSH_SERVICE
    ORIGINAL_ARGS
)

# Ist der Name ein interner Name des Setup (und damit gesperrt)?
config_is_internal_key() {
    local wanted="$1"
    local key
    for key in "${CONFIG_INTERNAL_KEYS[@]}"; do
        [ "$key" = "$wanted" ] && return 0
    done
    return 1
}

# --- Defaults ---
# Das Muster "${VAR:-wert}" sorgt dafür, dass Werte aus der Umgebung
# (z. B. ZOT_API_KEY=... sudo -E bash setup.sh) die Defaults überschreiben,
# aber nicht von der Config-Datei wieder gelöscht werden.
config_set_defaults() {
    # --- Allgemein ---
    SETUP_ROLE="${SETUP_ROLE:-standard}"
    ADMIN_USER="${ADMIN_USER:-}"
    SERVER_HOSTNAME="${SERVER_HOSTNAME:-}"
    TIMEZONE="${TIMEZONE:-}"
    SERVER_ROLE="${SERVER_ROLE:-}"
    BACKUP_DIR="${BACKUP_DIR:-/var/backups/serversetup}"
    DISABLE_ROOT_LOGIN="${DISABLE_ROOT_LOGIN:-true}"
    REBOOT_AT_END="${REBOOT_AT_END:-false}"

    # --- Modulschalter: Basissystem ---
    SYSTEM_UPDATE="${SYSTEM_UPDATE:-true}"
    AUTO_UPDATES="${AUTO_UPDATES:-true}"
    SET_HOSTNAME="${SET_HOSTNAME:-true}"
    SET_TIMEZONE="${SET_TIMEZONE:-true}"

    # --- SSH ---
    SSH_PORT="${SSH_PORT:-}"
    SSH_ALLOWED_USERS="${SSH_ALLOWED_USERS:-}"
    SSH_NETBIRD_ONLY="${SSH_NETBIRD_ONLY:-false}"
    SSH_KEY_TYPE="${SSH_KEY_TYPE:-ed25519}"

    # --- Benutzerverwaltung ---
    CREATE_BACKUP_USER="${CREATE_BACKUP_USER:-false}"
    DB_BACKUP_USER="${DB_BACKUP_USER:-dbbackup}"
    CREATE_SHARED_DIR="${CREATE_SHARED_DIR:-false}"
    SHARED_DIR="${SHARED_DIR:-/opt}"
    SHARED_GROUP="${SHARED_GROUP:-opt-admins}"
    SFTP_SUDOERS="${SFTP_SUDOERS:-false}"

    # --- Firewall ---
    FIREWALL_OPEN_WEB_PORTS="${FIREWALL_OPEN_WEB_PORTS:-true}"
    FIREWALL_HOSTS_PANGOLIN="${FIREWALL_HOSTS_PANGOLIN:-false}"
    FIREWALL_HOSTS_KOMODO="${FIREWALL_HOSTS_KOMODO:-false}"
    FIREWALL_EXTRA_PORTS="${FIREWALL_EXTRA_PORTS:-}"
    FIREWALL_DOCKER_AUDIT="${FIREWALL_DOCKER_AUDIT:-true}"
    FIREWALL_DOCKER_USER="${FIREWALL_DOCKER_USER:-false}"
    FIREWALL_DOCKER_PORTS="${FIREWALL_DOCKER_PORTS:-}"
    FIREWALL_DOCKER_EXT_IF="${FIREWALL_DOCKER_EXT_IF:-eth0}"

    # --- Software ---
    # Docker ist die Grundlage fuer Komodo, Pangolin, NetBird und das
    # Docker-Port-Audit. Es ist deshalb standardmaessig aktiv - im
    # Software-Menue des Setup bleibt es aber abwaehlbar.
    INSTALL_DOCKER="${INSTALL_DOCKER:-true}"
    INSTALL_NODEJS="${INSTALL_NODEJS:-false}"
    # Major-Version der Node.js-LTS-Reihe festnageln (z. B. "22"). Leer =
    # die aktuellste LTS wird zur Laufzeit ermittelt (Default).
    NODEJS_MAJOR="${NODEJS_MAJOR:-}"
    INSTALL_TAILSCALE="${INSTALL_TAILSCALE:-false}"
    INSTALL_ZFS_ARC="${INSTALL_ZFS_ARC:-false}"
    INSTALL_NGINX="${INSTALL_NGINX:-false}"
    INSTALL_FAIL2BAN="${INSTALL_FAIL2BAN:-false}"
    INSTALL_CROWDSEC="${INSTALL_CROWDSEC:-false}"
    INSTALL_NODE_EXPORTER="${INSTALL_NODE_EXPORTER:-false}"
    INSTALL_NCUDU="${INSTALL_NCUDU:-false}"
    INSTALL_HTOP="${INSTALL_HTOP:-false}"
    INSTALL_IOTOP="${INSTALL_IOTOP:-false}"
    INSTALL_NETHOGS="${INSTALL_NETHOGS:-false}"
    INSTALL_TMUX="${INSTALL_TMUX:-false}"
    INSTALL_GIT="${INSTALL_GIT:-false}"
    INSTALL_ZIP="${INSTALL_ZIP:-false}"
    INSTALL_DB_CLIENTS="${INSTALL_DB_CLIENTS:-false}"
    INSTALL_CLAMAV="${INSTALL_CLAMAV:-false}"
    INSTALL_NETBIRD="${INSTALL_NETBIRD:-false}"
    NETBIRD_MGMT_URL="${NETBIRD_MGMT_URL:-}"
    NETBIRD_SETUP_KEY="${NETBIRD_SETUP_KEY:-}"
    NETBIRD_CONFIGURE="${NETBIRD_CONFIGURE:-}"

    # --- Mesh-VPN (VPN-First-Profil) ---
    # MESH_VPN waehlt das Mesh: "netbird", "tailscale" oder leer (kein Profil).
    # MESH_BIND schaltet die Bindung auf die Mesh-IP frei - erst wenn der
    # Tunnel nachweislich steht, darf sshd auf die Mesh-IP gebunden werden.
    MESH_VPN="${MESH_VPN:-}"
    MESH_BIND="${MESH_BIND:-false}"
    # Wartezeit, bis der Rollback-Timer die Bindung zuruecknimmt, falls sich
    # niemand nach der Umstellung meldet (z. B. 600 = 10 Minuten).
    MESH_ROLLBACK_SECONDS="${MESH_ROLLBACK_SECONDS:-600}"
    # Management-Server, ueber den die Erreichbarkeit im Mesh geprueft wird.
    MESH_VPN_HOST="${MESH_VPN_HOST:-}"
    # Auth-Key ist ein Secret - bewusst NICHT in die Config-Datei schreiben,
    # sondern ueber die Umgebung, --set oder die verdeckte Abfrage setzen.
    TAILSCALE_AUTH_KEY="${TAILSCALE_AUTH_KEY:-}"
    INSTALL_KOMODO="${INSTALL_KOMODO:-false}"
    KOMODO_PASSKEY="${KOMODO_PASSKEY:-}"
    KOMODO_ENDPOINT="${KOMODO_ENDPOINT:-}"
    INSTALL_PANGOLIN="${INSTALL_PANGOLIN:-false}"
    PANGOLIN_SPK="${PANGOLIN_SPK:-}"
    INSTALL_OMNISIGHT="${INSTALL_OMNISIGHT:-false}"
    OMNISIGHT_URL="${OMNISIGHT_URL:-https://omnisight.sunriseing.dev}"
    # Das Token ist ein Secret - es wird bewusst NICHT in die Config-Datei
    # geschrieben. Es wird zur Laufzeit ueber die Umgebung, --set oder die
    # verdeckte Abfrage gesetzt.
    OMNISIGHT_TOKEN="${OMNISIGHT_TOKEN:-}"
    OMNISIGHT_ROLE="${OMNISIGHT_ROLE:-linux}"
    # Leer = vom Modul aus OMNISIGHT_URL abgeleitet (Standard: <url>/agent/install.sh).
    OMNISIGHT_INSTALL_URL="${OMNISIGHT_INSTALL_URL:-}"
    INSTALL_GIT_SSH="${INSTALL_GIT_SSH:-false}"
    GIT_SSH_USER="${GIT_SSH_USER:-}"
    GIT_KEY_COMMENT_DOMAIN="${GIT_KEY_COMMENT_DOMAIN:-sunriseing.dev}"
    GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-}"
    GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-}"
    # API-Tokens je Dienst: GIT_SSH_TOKEN_<KURZNAME>, z. B. GIT_SSH_TOKEN_GITHUB.
    # Bewusst NICHT in die Datei schreiben - über die Umgebung oder --set setzen.
    GIT_SSH_TOKEN_GITHUB="${GIT_SSH_TOKEN_GITHUB:-}"
    GIT_SSH_TOKEN_FORGEJO="${GIT_SSH_TOKEN_FORGEJO:-}"
    # Ein Eintrag je Zeile: "<hostname>|<kurzname>|<eigener Block>|<Basis-URL>"
    GIT_SSH_SERVICES="${GIT_SSH_SERVICES:-github.com|github|1|https://github.com
git.sunriseing.dev|forgejo|1|https://git.sunriseing.dev}"

    # --- Zot-Mirrors ---
    ZOT_MIRRORS="${ZOT_MIRRORS:-false}"
    ZOT_ENDPOINT="${ZOT_ENDPOINT:-https://zot.sunriseing.dev}"
    ZOT_USERNAME="${ZOT_USERNAME:-admin}"
    ZOT_API_KEY="${ZOT_API_KEY:-}"
    ZOT_DOCKER_LOGIN="${ZOT_DOCKER_LOGIN:-true}"

    # --- Wartung ---
    # MAINTENANCE_DAILY_BACKUP gab es hier als Schluessel, wurde aber von
    # keinem Modul ausgewertet - ein Schalter, der nichts tut. Er ist
    # entfernt: eine Config, die ihn setzt, meldet jetzt ueber
    # config_check_unknown_keys, dass es ihn nicht gibt. Ein taegliches
    # Backup ist eine eigene Funktion und gehoert in ein eigenes Modul.
    MAINTENANCE_DISK_MONITOR="${MAINTENANCE_DISK_MONITOR:-true}"
    MAINTENANCE_LOGROTATE="${MAINTENANCE_LOGROTATE:-true}"

    # --- System-Tuning (Modul tuning) ---
    TUNING_SYSCTL="${TUNING_SYSCTL:-true}"
    TUNING_SWAP="${TUNING_SWAP:-true}"
    TUNING_SWAP_SIZE="${TUNING_SWAP_SIZE:-2G}"
    TUNING_JOURNALD="${TUNING_JOURNALD:-true}"
    TUNING_JOURNALD_MAXUSE="${TUNING_JOURNALD_MAXUSE:-200M}"

    # MODULES darf aus der Umgebung kommen, sonst leer
    if [ -z "${MODULES+x}" ]; then
        MODULES=()
    fi
}

# --- Vorrang der Umgebung ---
# Die Umgebung hat Vorrang vor der Config-Datei. Damit das gilt, werden die
# Werte der umgebungsrelevanten Schluessel VOR dem Laden der Config gesichert
# und nach dem Sourcen wiederhergestellt.
#
# Gesichert werden nur Schluessel, die eine Config ueberhaupt setzen darf -
# alles andere ist eine lokale Variable des Skripts und darf von der Config
# nicht betroffen sein.
CONFIG_ENV_SNAPSHOT=()
CONFIG_ENV_MODULES_SET=0
CONFIG_ENV_MODULES=""

# Ist der Name ein Schluessel, den eine Config setzen darf?
config_env_key_is_relevant() {
    local name="$1"

    config_is_known_key "$name" && return 0

    # Dynamische Namen: GIT_SSH_TOKEN_<DIENST> werden von den Modulen zur
    # Laufzeit gebildet (GIT_SSH_TOKEN_${kurz^^}). Sie sind gueltig, auch
    # wenn sie nicht in der Liste stehen.
    case "$name" in
        GIT_SSH_TOKEN_*) return 0 ;;
    esac

    return 1
}

# Sichert die Werte der umgebungsrelevanten Schluessel.
config_capture_env() {
    CONFIG_ENV_SNAPSHOT=()
    CONFIG_ENV_MODULES_SET=0
    CONFIG_ENV_MODULES=""

    local name decl
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        config_env_key_is_relevant "$name" || continue

        decl="$(declare -p "$name" 2>/dev/null)" || continue
        case "$decl" in
            "declare -a"*)
                # MODULES ist das einzige Array in der Liste.
                if [ "$name" = "MODULES" ]; then
                    CONFIG_ENV_MODULES_SET=1
                    CONFIG_ENV_MODULES="$(printf '%s\n' "${MODULES[@]}")"
                fi
                continue
                ;;
        esac

        # Nur gesetzte Werte merken: ein nicht gesetzter Schluessel darf von
        # der Config ueberschrieben werden.
        [ -n "${!name:-}" ] || continue
        CONFIG_ENV_SNAPSHOT+=("${name}=${!name}")
    done < <(compgen -v)
}

# Stellt die gesicherten Umgebungswerte wieder her.
config_restore_env() {
    local entry key value item

    if [ "$CONFIG_ENV_MODULES_SET" = "1" ]; then
        MODULES=()
        while IFS= read -r item; do
            [ -n "$item" ] || continue
            MODULES+=("$item")
        done <<< "$CONFIG_ENV_MODULES"
    fi

    [ ${#CONFIG_ENV_SNAPSHOT[@]} -gt 0 ] || return 0

    for entry in "${CONFIG_ENV_SNAPSHOT[@]}"; do
        key="${entry%%=*}"
        value="${entry#*=}"
        printf -v "$key" '%s' "$value"
        export "$key"
    done

    return 0
}

# --- Pfadauflösung für --config ---
# Ein relativer Pfad wird zuerst gegen das aktuelle Arbeitsverzeichnis
# geprüft - das ist das Verzeichnis, aus dem der Benutzer setup.sh gestartet
# hat. Danach wird unter $SETUP_DIR und $CONFIG_DIR gesucht.
#
# Warum das nötig ist: setup.sh verlagert sich nach /opt/serversetup und läuft
# von dort weiter, das Arbeitsverzeichnis bleibt aber das des Aufruforts.
# Der Aufruf "config/setup.conf" wird sonst gegen das alte Verzeichnis
# aufgelöst und dort nicht gefunden - obwohl die Datei direkt daneben liegt.
#
# Gibt den gefundenen Pfad auf stdout aus und liefert 0 zurück. Wird nichts
# gefunden, bleibt die Ausgabe leer und der Rückgabewert ist 1.
config_resolve_path() {
    local requested="$1"
    local setup_dir="${SETUP_DIR:-}"
    local config_dir="${CONFIG_DIR:-}"
    local candidate
    local -a candidates=()

    [ -n "$requested" ] || return 1

    # Absolute Pfade: es gibt nur eine mögliche Stelle.
    case "$requested" in
        /*)
            [ -f "$requested" ] || return 1
            printf '%s\n' "$requested"
            return 0
            ;;
    esac

    # 1. Relativ zum Arbeitsverzeichnis des Aufrufers
    if [ -f "$requested" ]; then
        printf '%s\n' "$requested"
        return 0
    fi

    # 2. Relativ zum Setup- und zum Configverzeichnis
    [ -n "$setup_dir" ] && candidates+=("$setup_dir/$requested")
    [ -n "$config_dir" ] && candidates+=("$config_dir/$requested")
    [ -n "$config_dir" ] && candidates+=("$config_dir/$(basename "$requested")")

    if [ ${#candidates[@]} -gt 0 ]; then
        for candidate in "${candidates[@]}"; do
            if [ -f "$candidate" ]; then
                printf '%s\n' "$candidate"
                return 0
            fi
        done
    fi

    return 1
}

# Macht aus einem Pfad einen absoluten Pfad - für Fehlermeldungen, damit der
# Benutzer sieht, wo genau gesucht wurde.
config_absolute_path() {
    local path="$1"

    # Führendes "./" entfernen
    while [ "${path#./}" != "$path" ]; do
        path="${path#./}"
    done

    case "$path" in
        /*) printf '%s\n' "$path" ;;
        "")  printf '%s\n' "$PWD" ;;
        *)  printf '%s\n' "$PWD/$path" ;;
    esac
}

# Listet alle Stellen auf, an denen eine Config-Datei gesucht wird.
config_candidate_paths() {
    local requested="$1"
    local setup_dir="${SETUP_DIR:-}"
    local config_dir="${CONFIG_DIR:-}"
    local candidate known
    local -a candidates=()
    local -a printed=()

    case "$requested" in
        /*)
            printf '%s\n' "$requested"
            return 0
            ;;
    esac

    candidates+=("$(config_absolute_path "$requested")")
    [ -n "$setup_dir" ] && candidates+=("$setup_dir/$requested")
    [ -n "$config_dir" ] && candidates+=("$config_dir/$requested")
    [ -n "$config_dir" ] && candidates+=("$config_dir/$(basename "$requested")")

    # Doppelte Pfade nur einmal nennen
    for candidate in "${candidates[@]}"; do
        local duplicate=0
        for known in "${printed[@]}"; do
            if [ "$known" = "$candidate" ]; then
                duplicate=1
                break
            fi
        done
        [ "$duplicate" -eq 1 ] && continue
        printed+=("$candidate")
        printf '%s\n' "$candidate"
    done

    return 0
}

# --- Software-Auswahl zurueckschreiben ---
# Schreibt die im Auswahlmenue getroffene Software-Auswahl in die geladene
# Konfigurationsdatei zurueck. Damit verhaelt sich der naechste Lauf genauso
# wie dieser.
#
# Ohne geladene Config gibt es nichts zu schreiben - dann weist der Hinweis
# auf "--init" hin. Das Rueckschreiben aendert eine Datei des Benutzers,
# deshalb wird vorher gefragt und die Datei gesichert.
config_save_software_selection() {
    local entry key value file

    if [ ${#SOFTWARE_SELECTION[@]} -eq 0 ]; then
        return 0
    fi

    if [ -z "$CONFIG_FILE" ] || [ ! -f "$CONFIG_FILE" ]; then
        info "Keine Konfigurationsdatei geladen - die Auswahl gilt nur fuer diesen Lauf."
        echo "     Mit 'sudo bash setup.sh --init' laesst sich eine dauerhafte Config erzeugen."
        return 0
    fi

    file="$CONFIG_FILE"

    if [ "$NON_INTERACTIVE" = "1" ]; then
        skip "Keine Rueckfrage moeglich - die Auswahl wird nicht gespeichert."
        return 0
    fi

    if ! ask_yes_no "Auswahl in $file speichern?" "y"; then
        info "Auswahl nicht gespeichert - sie gilt nur fuer diesen Lauf."
        return 0
    fi

    create_backup "$file"

    for entry in "${SOFTWARE_SELECTION[@]}"; do
        key="${entry%%=*}"
        value="${entry#*=}"
        if ! config_set_value_in_file "$file" "$key" "$value"; then
            error "Schalter '$key' konnte nicht in $file geschrieben werden."
            return 1
        fi
    done

    success "Software-Auswahl in $file gespeichert."
    return 0
}

# Setzt eine Variable in einer Shell-Konfigurationsdatei: eine vorhandene
# Zeile wird ersetzt, sonst wird die Zuweisung angehaengt.
config_set_value_in_file() {
    local file="$1" key="$2" value="$3"
    local tmp

    if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$file" 2>/dev/null; then
        tmp="$(mktemp "${file}.XXXXXX" 2>/dev/null)" || return 1
        if sed -E "s|^([[:space:]]*(export[[:space:]]+)?)${key}=.*$|\1${key}=${value}|" \
            "$file" > "$tmp" 2>/dev/null; then
            # Ueber die Zieldatei kopieren statt mv - so bleiben Rechte und
            # Eigentuemer der Config erhalten.
            if cat "$tmp" > "$file" 2>/dev/null; then
                rm -f "$tmp"
                return 0
            fi
        fi
        rm -f "$tmp"
        return 1
    fi

    printf '\n# Auswahl aus dem Setup-Menue\n%s=%s\n' "$key" "$value" >> "$file" 2>/dev/null || return 1
    return 0
}

# --- Laden ---
config_load() {
    local file="$1"

    if [ ! -f "$file" ]; then
        error "Config-Datei nicht gefunden: $file"
        return 1
    fi

    # Eine nicht von root besessene Config könnte beliebigen Code einschleusen
    if [ "$(stat -c '%U' "$file" 2>/dev/null)" != "root" ] && [ -w "$file" ]; then
        warning "Config '$file' ist nicht im Besitz von root - bitte Rechte prüfen."
    fi

    debug "Lade Config: $file"
    # shellcheck disable=SC1090
    . "$file" || {
        error "Config '$file' konnte nicht gelesen werden (Syntaxfehler?)."
        return 1
    }

    # Die Umgebung hat Vorrang vor der Config-Datei: die vor dem Sourcen
    # gesicherten Werte werden wiederhergestellt. Ohne diesen Schritt
    # wuerde eine setup.conf, die alle INSTALL_*-Schalter ausdruecklich
    # setzt, einen in der Umgebung gesetzten Schalter wieder ueberschreiben.
    config_restore_env

    CONFIG_FILE="$file"
    CONFIG_LOADED=true
    CONFIG_FILES_LOADED+=("$file")
    success "Config geladen: $file"

    config_check_unknown_keys "$file"
}

# Prüft die in der Datei vorkommenden Zuweisungen gegen CONFIG_KNOWN_KEYS.
# Unbekannte Namen sind fast immer Tippfehler - ein stillschweigend
# wirkungsloser Schalter wäre bei einer Config für mehrere Server die
# ungünstigste Eigenschaft des ganzen Systems.
#
# Wichtig: die Meldung sagt nicht "wird ignoriert". Die Datei wird gesourct,
# der Wert gilt also sehr wohl - nur wertet ihn kein Modul aus.
config_check_unknown_keys() {
    local file="$1"
    local assignments key read_vars

    assignments=$(grep -oE '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$file" 2>/dev/null \
        | sed -E 's/^[[:space:]]*//; s/^export[[:space:]]+//; s/=$//' \
        | sort -u)

    [ -z "$assignments" ] && return 0

    # Die Namen, die im Code gelesen werden. Ein Schluessel, den nirgends
    # gelesen wird, ist ein Tippfehler. Ein Schluessel, der gelesen wird,
    # aber nicht in der Liste steht (z. B. ein Modul-eigener Schalter), ist
    # kein Tippfehler und wird nicht gemeldet.
    read_vars="$(config_read_variable_names)"

    for key in $assignments; do
        config_is_known_key "$key" && continue

        case "$read_vars" in
            *" $key "*) continue ;;
        esac

        warning "Unbekannter Config-Schlüssel in $file: '$key'"
        echo "     Der Wert wird gesetzt, aber von keinem Modul ausgewertet. Prüfe die Schreibweise."
    done

    return 0
}

# Alle Variablennamen, die in den Modulen und Bibliotheken gelesen werden.
# Das ist die Referenz fuer die Frage "wird dieser Schluessel irgendwo
# ausgewertet?".
config_read_variable_names() {
    local -a dirs=()

    [ -n "${MODULES_DIR:-}" ] && [ -d "${MODULES_DIR}" ] && dirs+=("$MODULES_DIR")
    [ -n "${LIB_DIR:-}" ] && [ -d "${LIB_DIR}" ] && dirs+=("$LIB_DIR")

    if [ ${#dirs[@]} -eq 0 ]; then
        echo ""
        return 0
    fi

    grep -rhoE '\$\{?[A-Za-z_][A-Za-z0-9_]*' "${dirs[@]}" 2>/dev/null \
        | sed -E 's/^\$\{?//' | sort -u | tr '\n' ' '
}

config_is_known_key() {
    local wanted="$1"
    local key
    for key in "${CONFIG_KNOWN_KEYS[@]}"; do
        [ "$key" = "$wanted" ] && return 0
    done

    # Dynamische Namen: die Module bilden den Schluessel zur Laufzeit aus dem
    # Dienstnamen (GIT_SSH_TOKEN_${kurz^^}). Sie sind gueltig, auch wenn der
    # konkrete Dienst nicht in der Liste steht.
    case "$wanted" in
        GIT_SSH_TOKEN_*) return 0 ;;
    esac

    return 1
}

# Lädt zusätzlich ein Server-Profil config/servers/<hostname>.conf
config_load_host_profile() {
    local servers_dir="$1"
    local hostname_short profile
    hostname_short=$(hostname -s 2>/dev/null || hostname)
    profile="$servers_dir/${hostname_short}.conf"

    if [ -f "$profile" ]; then
        info "Server-Profil gefunden: $profile"
        CONFIG_PROFILE_LOADED="$profile"
        config_load "$profile"
        # Auch das Profil darf einen Wert aus der Umgebung nicht
        # ueberschreiben - dieselbe Regel wie fuer die Basis-Config.
        config_restore_env
    else
        debug "Kein Server-Profil für '$hostname_short' (erwartet: $profile)"
    fi
}

# --- Zugriff ---
config_get() {
    local key="$1"
    local default_value="${2:-}"
    local value="${!key:-}"

    if [ -z "$value" ]; then
        echo "$default_value"
    else
        echo "$value"
    fi
}

# Gibt 0 zurück, wenn eine Boolesche Config true/1/yes/on ist
config_bool() {
    local key="$1"
    local default_value="${2:-false}"
    local value="${!key:-$default_value}"

    case "$(echo "$value" | tr '[:upper:]' '[:lower:]')" in
        true|1|yes|on|y) return 0 ;;
        *) return 1 ;;
    esac
}

# Ist das Modul mit der angegebenen ID aktiviert?
config_module_enabled() {
    local module_id="$1"
    local key="MODULE_${module_id//-/_}"
    local value="${!key:-}"

    if [ -n "$value" ]; then
        config_bool "$key"
        return $?
    fi

    local m
    [ ${#MODULES[@]} -gt 0 ] || return 1
    for m in "${MODULES[@]}"; do
        [ "$m" = "$module_id" ] && return 0
    done

    return 1
}

# --- Validierung ---
config_validate() {
    local errors=0

    if [ -n "$SERVER_HOSTNAME" ] && ! validate_hostname "$SERVER_HOSTNAME"; then
        error "SERVER_HOSTNAME ist ungültig: '$SERVER_HOSTNAME' (erlaubt: Buchstaben, Ziffern, Bindestrich, max. 63 Zeichen)"
        errors=$((errors + 1))
    fi

    if [ -n "$SSH_PORT" ] && ! validate_port "$SSH_PORT"; then
        error "SSH_PORT ist ungültig: '$SSH_PORT' (erlaubt: 1-65535)"
        errors=$((errors + 1))
    fi

    if [ -n "$ADMIN_USER" ] && ! validate_username "$ADMIN_USER"; then
        error "ADMIN_USER ist ungültig: '$ADMIN_USER'"
        errors=$((errors + 1))
    fi

    if [ -n "$TIMEZONE" ]; then
        if [ ! -e "/usr/share/zoneinfo/$TIMEZONE" ] && [ ! -f "/etc/zoneinfo/$TIMEZONE" ]; then
            error "TIMEZONE ist unbekannt: '$TIMEZONE' (z. B. Europe/Vienna)"
            errors=$((errors + 1))
        fi
    fi

    if [ -n "$FIREWALL_EXTRA_PORTS" ]; then
        local port portnum
        for port in ${FIREWALL_EXTRA_PORTS//,/ }; do
            portnum="${port%%/*}"
            if ! validate_port "$portnum"; then
                error "FIREWALL_EXTRA_PORTS enthält einen ungültigen Port: '$port'"
                errors=$((errors + 1))
            fi
        done
    fi

    # Rueckgabewert: 0 = alles in Ordnung, 1 = mindestens ein Fehler.
    # Keine Fehlerzahl - das ist ein Praedikat, kein Zaehler.
    if [ "$errors" -gt 0 ]; then
        return 1
    fi
    return 0
}

# --- Ausgabe ---
config_summary() {
    info "Wirksame Konfiguration:"
    if [ ${#CONFIG_FILES_LOADED[@]} -gt 0 ]; then
        local f
        for f in "${CONFIG_FILES_LOADED[@]}"; do
            echo "     Quelle: $f"
        done
    else
        echo "     Quelle: nur Defaults (keine Config-Datei geladen)"
    fi

    local key value
    for key in SETUP_ROLE SERVER_ROLE SERVER_HOSTNAME TIMEZONE ADMIN_USER SSH_PORT \
               DISABLE_ROOT_LOGIN INSTALL_DOCKER INSTALL_NODEJS INSTALL_NGINX \
               INSTALL_FAIL2BAN INSTALL_CROWDSEC INSTALL_NETBIRD INSTALL_TAILSCALE \
               INSTALL_KOMODO INSTALL_PANGOLIN INSTALL_GIT_SSH INSTALL_CLAMAV \
               CREATE_BACKUP_USER CREATE_SHARED_DIR SFTP_SUDOERS ZOT_MIRRORS \
               ZOT_ENDPOINT MAINTENANCE_DISK_MONITOR REBOOT_AT_END \
               MESH_VPN MESH_BIND MESH_ROLLBACK_SECONDS; do
        value="${!key:-}"
        [ -z "$value" ] && continue
        echo "     ${key}=${value}"
    done

    if [ -n "$ZOT_API_KEY" ]; then
        echo "     ZOT_API_KEY=$(mask_secret "$ZOT_API_KEY") (gesetzt)"
    fi
}

# --- Startkonfiguration erzeugen ---
# Erzeugt $CONFIG_DIR/setup.conf - genau die Datei, die danach mit
# "--config config/setup.conf" geladen wird. Existiert sie schon, wird sie
# NICHT überschrieben: der Rückgabewert ist dann 1.
config_write_example() {
    local target="$1"

    if [ -f "$target" ]; then
        warning "Datei existiert bereits, wird nicht überschrieben: $target"
        info "Zum Neuerzeugen zuerst entfernen: rm $target"
        return 1
    fi

    mkdir -p "$(dirname "$target")" 2>/dev/null || true

    # Modulliste dynamisch aus der Discovery holen
    local module_list=""
    if [ ${#AVAILABLE_MODULES[@]} -gt 0 ]; then
        module_list=$(printf '%s\n' "${AVAILABLE_MODULES[@]}" | cut -d'|' -f2 | sed 's/^/    /')
    fi
    [ -z "$module_list" ] && module_list="    # keine Module gefunden"

    cat > "$target" << CONFEOF
# ==============================================================================
# setupv4 - Startkonfiguration
# ==============================================================================
# Diese Datei ist config/setup.conf - anpassen und mit --config config/setup.conf
# verwenden.
#
# Erzeugt mit: sudo bash setup.sh --init
#
# Die Datei ist normales Bash und wird gesourct - Bedingungen, Schleifen und
# Variablen sind erlaubt.
#
# Pro Server lässt sich zusätzlich config/servers/<hostname>.conf anlegen,
# die nach dieser Datei geladen wird und deren Werte gewinnen.
# ==============================================================================

# Welche Module laufen sollen (Reihenfolge = Ausführungsreihenfolge).
# Entfernen = Modul überspringen.
MODULES=(
$module_list
)

# --- Allgemein ---
SETUP_ROLE="standard"
SERVER_ROLE=""                # frei wählbare Rolle, z. B. "web"
SERVER_HOSTNAME=""            # leer = aktuellen Hostnamen behalten
TIMEZONE="Europe/Vienna"
ADMIN_USER=""                 # Admin-Account, wird bei Bedarf angelegt
BACKUP_DIR="/var/backups/serversetup"
DISABLE_ROOT_LOGIN=true
REBOOT_AT_END=false

# --- Basissystem ---
SYSTEM_UPDATE=true
AUTO_UPDATES=true
SET_HOSTNAME=true
SET_TIMEZONE=true

# --- SSH ---
SSH_PORT=2222
SSH_ALLOWED_USERS=""          # z. B. "sugo,deploy"
# SSH nur ueber das NetBird-Interface erreichbar machen. Voraussetzung:
# NetBird laeuft bereits - danach ist SSH nur noch im Mesh erreichbar.
SSH_NETBIRD_ONLY=false
SSH_KEY_TYPE="ed25519"

# --- Benutzerverwaltung ---
CREATE_BACKUP_USER=false
DB_BACKUP_USER="dbbackup"
CREATE_SHARED_DIR=false
SHARED_DIR="/opt"
SHARED_GROUP="opt-admins"
# NOPASSWD-Regel fuer den sftp-server. Beachten: wer den SSH-Key haelt, kann
# dann alle Dateien per SFTP als root lesen/schreiben/loeschen. Nur setzen,
# wenn das eingesetzte Backup-Tool die sudo-Variante wirklich braucht.
SFTP_SUDOERS=false

# --- Firewall ---
FIREWALL_OPEN_WEB_PORTS=true
FIREWALL_HOSTS_PANGOLIN=false
FIREWALL_HOSTS_KOMODO=false
FIREWALL_EXTRA_PORTS=""       # z. B. "51820/udp,21820/udp"
# Docker-veroeffentlichte Ports laufen ueber die FORWARD-Kette, nicht ueber
# INPUT - die ufw-Regeln greifen fuer sie NICHT. Das Audit-Modul
# "docker-firewall" vergleicht die veroeffentlichten Ports mit der Firewall.
FIREWALL_DOCKER_AUDIT=true    # Abweichungen immer melden
FIREWALL_DOCKER_USER=false    # DOCKER-USER-Regeln setzen (nur iptables-Backend!)
FIREWALL_DOCKER_PORTS=""      # Ports, die trotz Docker offen bleiben duerfen
FIREWALL_DOCKER_EXT_IF="eth0" # externes Interface fuer die DOCKER-USER-Regeln

# --- Software ---
INSTALL_DOCKER=true
INSTALL_NODEJS=false
# Node.js: Leer = die aktuellste LTS wird zur Laufzeit ermittelt und
# installiert. Eine Zahl nagelt eine feste Major-Version fest (z. B. "22"),
# wenn eine Anwendung auf einer aelteren LTS bleiben muss.
#NODEJS_MAJOR=""
INSTALL_ZFS_ARC=false
INSTALL_NGINX=false
INSTALL_FAIL2BAN=true
INSTALL_CROWDSEC=false
INSTALL_NETBIRD=false
INSTALL_TAILSCALE=false
INSTALL_KOMODO=false
INSTALL_PANGOLIN=false
INSTALL_GIT_SSH=true
INSTALL_NODE_EXPORTER=false
INSTALL_CLAMAV=false
INSTALL_OMNISIGHT=false

# --- Monitoring- und Werkzeug-Pakete ---
INSTALL_HTOP=false
INSTALL_IOTOP=false
INSTALL_NETHOGS=false
INSTALL_NCUDU=false
INSTALL_TMUX=false
INSTALL_GIT=false
INSTALL_ZIP=false
INSTALL_DB_CLIENTS=false

# --- System-Tuning ---
TUNING_SYSCTL=true
TUNING_SWAP=true
TUNING_SWAP_SIZE="2G"
TUNING_JOURNALD=true
TUNING_JOURNALD_MAXUSE="200M"

# --- Git-SSH ---
# Domain fuer den SSH-Key-Kommentar - der Kommentar selbst ist immer
# "<hostname>@<domain>", also auf su-001 z. B. su-001@sunriseing.dev
GIT_KEY_COMMENT_DOMAIN="sunriseing.dev"
GIT_SSH_USER=""               # leer = $ADMIN_USER oder root
GIT_AUTHOR_NAME=""
GIT_AUTHOR_EMAIL=""
# Pro Zeile ein Git-Dienst: "<hostname>|<kurzname>|<eigener Block>|<Basis-URL>".
# Der Key heisst ~/.ssh/id_ed25519_<kurzname>. "eigener Block" 1 = eigener
# Key mit eigenem IdentityFile, 0 = generischer Key ohne ssh_config-Block.
# Domain und Basis-URL je Dienst. Bei einer anderen Instanz anpassen oder
# die Zeile loeschen.
GIT_SSH_SERVICES="github.com|github|1|https://github.com
git.sunriseing.dev|forgejo|1|https://git.sunriseing.dev"
# API-Token, um die oeffentlichen Keys automatisch zu registrieren. Pro Dienst
# GIT_SSH_TOKEN_<DIENST> in GROSSBUCHSTABEN. Bewusst NICHT hier eintragen,
# sondern ueber die Umgebung uebergeben:
#   GIT_SSH_TOKEN_GITHUB=... GIT_SSH_TOKEN_FORGEJO=... sudo -E bash setup.sh --config ...
#
# Ohne Token bleibt der manuelle Weg: der oeffentliche Key wird ausgegeben und
# muss in der Weboberflaeche hinterlegt werden.

# --- NetBird ---
NETBIRD_MGMT_URL=""
# Verbindung zum Management-Server. Leer = im interaktiven Lauf wird nach
# Management-URL und Setup-Key gefragt und der Agent verbindet sich; im
# nicht-interaktiven Lauf wird uebersprungen.
# "true" = immer verbinden, "false" = immer ueberspringen.
#NETBIRD_CONFIGURE=""
# Setup-Key ist ein Secret - NICHT hier eintragen, sondern zur Laufzeit:
#   NETBIRD_SETUP_KEY=... sudo -E bash setup.sh --config config/setup.conf
#NETBIRD_SETUP_KEY=""

# --- Mesh-VPN: erst das Mesh, dann die Bindung ---
# Damit der Server nach dem Setup NICHT oeffentlich erreichbar ist, laeuft
# zuerst das Mesh-Modul (65-mesh-vpn) und bindet danach das Modul
# 66-mesh-bind den SSH-Server auf die Mesh-IP.
#
# MESH_VPN      "netbird" oder "tailscale" - leer = kein Mesh-Profil.
# MESH_BIND     "true" = sshd hoert danach nur noch auf der Mesh-IP.
#               "false" = der Server bleibt auf allen Interfaces erreichbar.
# MESH_ROLLBACK_SECONDS
#               Wartezeit bis zur automatischen Ruecknahme der Bindung, falls
#               sich niemand meldet. Ohne diesen Schutz waere ein Fehler bei
#               der Umstellung ein Totalausfall (kein SSH mehr).
#
# Die Bindung erfolgt nur, wenn der Tunnel nachweislich steht (Modul 65
# bricht sonst ab). Ohne bestaetigten Tunnel bleibt der Server erreichbar.
#
#MESH_VPN=""
#MESH_BIND=false
#MESH_ROLLBACK_SECONDS=600
# Management-Server fuer die Erreichbarkeitspruefung im Mesh.
#MESH_VPN_HOST=""
# Auth-Key ist ein Secret - NICHT hier eintragen, sondern zur Laufzeit:
#   TAILSCALE_AUTH_KEY=... sudo -E bash setup.sh --config config/setup.conf
#TAILSCALE_AUTH_KEY=""

# --- Komodo ---
KOMODO_ENDPOINT=""
# Passkey ist ein Secret - NICHT hier eintragen, sondern zur Laufzeit:
#   KOMODO_PASSKEY=... sudo -E bash setup.sh --config config/setup.conf
#KOMODO_PASSKEY=""

# --- Pangolin ---
# SPK ist ein Secret - NICHT hier eintragen, sondern zur Laufzeit:
#   PANGOLIN_SPK=... sudo -E bash setup.sh --config config/setup.conf
#PANGOLIN_SPK=""

# --- Omnisight ---
OMNISIGHT_URL="https://omnisight.sunriseing.dev"
OMNISIGHT_ROLE="linux"
# Leer = vom Modul aus OMNISIGHT_URL abgeleitet (Standard: <url>/agent/install.sh)
OMNISIGHT_INSTALL_URL=""
# Token ist ein Secret - NICHT hier eintragen, sondern zur Laufzeit:
#   OMNISIGHT_TOKEN=... sudo -E bash setup.sh --config config/setup.conf
#OMNISIGHT_TOKEN=""

# --- Zot-Mirrors ---
ZOT_MIRRORS=false
ZOT_ENDPOINT="https://zot.sunriseing.dev"
ZOT_USERNAME="admin"
ZOT_DOCKER_LOGIN=true
# API-Key NICHT hier zuweisen - eine leere Zuweisung wuerde den Wert aus der
# Umgebung wieder ueberschreiben. Stattdessen zur Laufzeit uebergeben:
#   ZOT_API_KEY=... sudo -E bash setup.sh --config config/setup.conf
# oder via --set ZOT_API_KEY=...
#ZOT_API_KEY=""

# --- Wartung ---
MAINTENANCE_DISK_MONITOR=true
MAINTENANCE_LOGROTATE=true

# --- Beispiel:bedingte Konfiguration ---
# if [[ "\$SETUP_ROLE" == "web" ]]; then
#     INSTALL_NGINX=true
#     FIREWALL_OPEN_WEB_PORTS=true
# fi
# if [[ "\$SETUP_ROLE" == "pangolin" ]]; then
#     FIREWALL_EXTRA_PORTS="51820/udp,21820/udp"
# fi

# ==============================================================================
# Vor dem ersten Lauf anpassen, dann:
#
#   sudo bash setup.sh --config config/setup.conf
#
# Vollstaendiger Pfad dieser Datei auf diesem Server:
#
#   $target
# ==============================================================================
CONFEOF

    success "Startkonfiguration erstellt: $target"
    info "Vor dem ersten Lauf anpassen, dann:"
    info "  sudo bash setup.sh --config $target"
}