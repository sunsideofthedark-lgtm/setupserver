#!/bin/bash
# ==============================================================================
# setupv4/gui/config-json.sh - Konfiguration und Module als JSON ausgeben
# ==============================================================================
# Die Web-Oberflaeche braucht die Modulliste und die Schalter. Beides ist
# Shell-Logik (die Config ist eine Shell-Datei, die Modul-Metadaten stehen in
# den Moduldateien) - deshalb bleibt diese Uebersetzung in der Shell und wird
# nicht in Python nachgebaut. Sonst gaelten in der Oberflaeche andere Regeln
# als im Setup.
#
# Aufruf:
#   SETUP_HOME=/opt/serversetup bash config-json.sh
#
# Ausgabe: ein JSON-Objekt mit
#   host      - Kurzname des Servers
#   home      - SETUP_HOME
#   modules   - [{id, name, desc, category, switches, order}]
#   switches  - {SCHALTER: true|false}
#   selected  - [Modul-IDs der Standardauswahl]
#   errors    - [Meldungen, falls etwas nicht gelesen werden konnte]
# ==============================================================================

set -o pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETUP_HOME="${SETUP_HOME:-$(cd "$SELF_DIR/.." && pwd)}"

ERR=()

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

json_bool() {
    local value="$1"
    case "$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')" in
        true|1|yes|on|y) printf 'true' ;;
        *) printf 'false' ;;
    esac
}

if [ ! -f "$SETUP_HOME/lib/core.sh" ]; then
    printf '{"error":"lib/core.sh fehlt unter %s"}\n' "$(json_escape "$SETUP_HOME")"
    exit 1
fi

# Die Bibliotheken laden. Reihenfolge wie in setup.sh.
. "$SETUP_HOME/lib/core.sh" 2>/dev/null || ERR+=("lib/core.sh konnte nicht geladen werden")
. "$SETUP_HOME/lib/os.sh" 2>/dev/null || ERR+=("lib/os.sh konnte nicht geladen werden")
. "$SETUP_HOME/lib/config.sh" 2>/dev/null || ERR+=("lib/config.sh konnte nicht geladen werden")
. "$SETUP_HOME/lib/modules.sh" 2>/dev/null || ERR+=("lib/modules.sh konnte nicht geladen werden")

MODULES_DIR="$SETUP_HOME/modules"
CONFIG_DIR="$SETUP_HOME/config"
SERVERS_CONFIG_DIR="$CONFIG_DIR/servers"

# Defaults und - falls vorhanden - die Konfiguration laden.
config_set_defaults 2>/dev/null || ERR+=("config_set_defaults fehlgeschlagen")

if [ -f "$CONFIG_DIR/setup.conf" ]; then
    config_load "$CONFIG_DIR/setup.conf" >/dev/null 2>&1 \
        || ERR+=("config/setup.conf konnte nicht gelesen werden")
fi

# Server-Profil: der Kurzname des Hosts entscheidet.
HOSTNAME_SHORT="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)"
if [ -f "$SERVERS_CONFIG_DIR/${HOSTNAME_SHORT}.conf" ]; then
    config_load "$SERVERS_CONFIG_DIR/${HOSTNAME_SHORT}.conf" >/dev/null 2>&1 \
        || ERR+=("Server-Profil konnte nicht gelesen werden")
fi

# --- Module ---
AVAILABLE_MODULES=()
if [ -d "$MODULES_DIR" ]; then
    discover_modules 2>/dev/null || ERR+=("discover_modules fehlgeschlagen")
else
    ERR+=("Modulverzeichnis fehlt: $MODULES_DIR")
fi

# --- Schalter ---
# Alle Schalter, die die Module deklarieren - dazu die, die die Bibliothek
# als bekannt fuehrt. Der Wert kommt aus der geladenen Konfiguration.
#
# WICHTIG: Hier landen NUR echte Boolsche Schalter. Die Oberflaeche sendet
# jeden Eintrag als "--set NAME=true/false". Ein Schalter, der im Setup
# einen Text oder eine Zahl erwartet (MESH_VPN, ZOT_ENDPOINT, SSH_PORT,
# GIT_SSH_SERVICES ...), darf hier nicht stehen - sonst ueberschreibt die
# Oberflaeche den Wert aus der Config-Datei mit "false".
#
# Dasselbe gilt fuer Secrets: sie wuerden als "--set NAME=false" in der
# Argumentliste landen und dort fuer jeden lokalen Benutzer ueber
# /proc/<pid>/cmdline lesbar sein.
declare -A SWITCH_SEEN=()
SWITCH_LIST=()

# Schluessel, die einen Text oder eine Zahl erwarten - keine Schalter.
VALUE_KEYS=(
    MODULES SETUP_ROLE SERVER_ROLE SERVER_HOSTNAME TIMEZONE ADMIN_USER BACKUP_DIR
    SSH_PORT SSH_ALLOWED_USERS SSH_KEY_TYPE
    DB_BACKUP_USER SHARED_DIR SHARED_GROUP
    FIREWALL_EXTRA_PORTS FIREWALL_DOCKER_PORTS FIREWALL_DOCKER_EXT_IF
    NODEJS_MAJOR
    NETBIRD_MGMT_URL NETBIRD_CONFIGURE
    KOMODO_ENDPOINT
    OMNISIGHT_URL OMNISIGHT_ROLE OMNISIGHT_INSTALL_URL
    GIT_SSH_USER GIT_KEY_COMMENT_DOMAIN GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL
    GIT_SSH_SERVICES
    ZOT_ENDPOINT ZOT_USERNAME
    TUNING_SWAP_SIZE TUNING_JOURNALD_MAXUSE
    MESH_VPN MESH_ROLLBACK_SECONDS MESH_VPN_HOST
)

# Geheimnisse - nie als Schalter, nie in der Argumentliste.
SECRET_KEYS=(
    NETBIRD_SETUP_KEY KOMODO_PASSKEY PANGOLIN_SPK OMNISIGHT_TOKEN
    ZOT_API_KEY TAILSCALE_AUTH_KEY
)

is_value_key() {
    local wanted="$1" key
    for key in "${VALUE_KEYS[@]}"; do
        [ "$key" = "$wanted" ] && return 0
    done
    return 1
}

is_secret_key() {
    local wanted="$1" key
    for key in "${SECRET_KEYS[@]}"; do
        [ "$key" = "$wanted" ] && return 0
    done
    # Die Tokens der Git-Dienste werden dynamisch benannt.
    case "$wanted" in
        GIT_SSH_TOKEN_*) return 0 ;;
    esac
    return 1
}

collect_switches() {
    local key

    for key in "${CONFIG_KNOWN_KEYS[@]}"; do
        is_value_key "$key" && continue
        is_secret_key "$key" && continue
        case "$key" in
            MODULES) continue ;;
        esac
        [ -n "${SWITCH_SEEN[$key]:-}" ] && continue
        SWITCH_SEEN[$key]=1
        SWITCH_LIST+=("$key")
    done
}

collect_switches

# --- Ausgabe ---
printf '{\n'
printf '  "host": "%s",\n' "$(json_escape "$HOSTNAME_SHORT")"
printf '  "home": "%s",\n' "$(json_escape "$SETUP_HOME")"
printf '  "version": "%s",\n' "$(json_escape "${SETUP_VERSION:-4.0.0}")"

printf '  "modules": [\n'
first=1
for entry in "${AVAILABLE_MODULES[@]}"; do
    order="$(printf '%s' "$entry" | cut -d'|' -f1)"
    id="$(printf '%s' "$entry" | cut -d'|' -f2)"
    name="$(printf '%s' "$entry" | cut -d'|' -f3)"
    desc="$(printf '%s' "$entry" | cut -d'|' -f4)"
    category="$(printf '%s' "$entry" | cut -d'|' -f6)"
    switches="$(printf '%s' "$entry" | cut -d'|' -f7)"

    [ "$first" = "1" ] || printf ',\n'
    first=0
    printf '    {"id":"%s","name":"%s","desc":"%s","category":"%s","order":%s,"switches":"%s"}' \
        "$(json_escape "$id")" "$(json_escape "$name")" "$(json_escape "$desc")" \
        "$(json_escape "${category:-base}")" "${order:-999}" "$(json_escape "$switches")"
done
printf '\n  ],\n'

printf '  "switches": {\n'
first=1
for key in "${SWITCH_LIST[@]}"; do
    value="${!key:-}"
    [ "$first" = "1" ] || printf ',\n'
    first=0
    printf '    "%s": %s' "$(json_escape "$key")" "$(json_bool "$value")"
done
printf '\n  },\n'

# Die Text- und Zahlenschluessel mit ihrem aktuellen Wert. Die Oberflaeche
# braucht sie, um die Eingabefelder vorzubelegen (z. B. MESH_VPN).
printf '  "values": {\n'
first=1
for key in "${VALUE_KEYS[@]}"; do
    case "$key" in
        MODULES) continue ;;
    esac
    value="${!key:-}"
    [ "$first" = "1" ] || printf ',\n'
    first=0
    printf '    "%s": "%s"' "$(json_escape "$key")" "$(json_escape "$value")"
done
printf '\n  },\n'

printf '  "errors": ['
first=1
for e in "${ERR[@]}"; do
    [ "$first" = "1" ] || printf ','
    first=0
    printf '"%s"' "$(json_escape "$e")"
done
printf ']\n'
printf '}\n'

exit 0
