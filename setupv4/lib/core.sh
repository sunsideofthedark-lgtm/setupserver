#!/bin/bash
# ==============================================================================
# setupv4/lib/core.sh - Kern: Ausgabe, Logging, Eingaben, Validierung
# ==============================================================================
# Diese Datei wird vom Hauptscript geladen und stellt die Basisfunktionen für
# alle Module bereit. Sie enthält bewusst KEINE Logik aus einzelnen Modulen.
# ==============================================================================

# --- Farben ---
# Wichtig: echte ESC-Bytes, keine literale Zeichenfolge "\033[36m".
# "printf '%s' "$C_CYAN"" gibt die Zeichenfolge woertlich aus - die
# Terminal-Oberflaeche schreibt ihre Zeilen mit printf und zeigte deshalb
# Escape-Sequenzen als Text. Mit echten ESC-Bytes funktionieren beide Wege:
# "echo -e" reicht sie durch, "printf '%s'" ebenfalls.
C_RESET=$'\033[0m'
C_RED=$'\033[31m'
C_GREEN=$'\033[32m'
C_YELLOW=$'\033[33m'
C_BLUE=$'\033[34m'
C_MAGENTA=$'\033[35m'
C_CYAN=$'\033[36m'
C_WHITE=$'\033[37m'
C_BOLD=$'\033[1m'
C_DIM=$'\033[2m'

# --- Laufzeitflags (vom Hauptscript gesetzt) ---
DEBUG="${DEBUG:-0}"
DRY_RUN="${DRY_RUN:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
ASSUME_YES="${ASSUME_YES:-0}"

# --- Logging ---
setup_logging() {
    mkdir -p "$(dirname "$LOGFILE")" 2>/dev/null || true

    # Log-Rotation: das Logfile wächst sonst über viele Läufe unbegrenzt.
    # Eine Vorgabe Generation genügt - der alte Inhalt wird überschrieben.
    if [ -f "$LOGFILE" ]; then
        local size_kb
        size_kb=$(du -k "$LOGFILE" 2>/dev/null | cut -f1)
        if [ -n "$size_kb" ] && [ "$size_kb" -gt "${LOG_MAX_KB:-2048}" ]; then
            mv -f "$LOGFILE" "$LOGFILE.1" 2>/dev/null || true
            debug "Logfile rotiert: $LOGFILE -> $LOGFILE.1"
        fi
    fi

    if [ ! -f "$LOGFILE" ]; then
        touch "$LOGFILE" 2>/dev/null || true
    fi

    # Rechte bei JEDEM Lauf erzwingen, nicht nur beim Anlegen: die Datei kann
    # durch einen Kopiervorgang oder von einem anderen Nutzer mit zu weiten
    # Rechten übernommen worden sein.
    chmod 600 "$LOGFILE" 2>/dev/null || true

    {
        echo "=== Setup gestartet: $(date) ==="
        echo "Script: $0"
        echo "Arbeitsverzeichnis: ${SETUP_DIR:-unbekannt}"
        echo "Benutzer: $(whoami)"
        echo "OS: $(uname -a)"
        if [ -n "${CONFIG_FILE:-}" ]; then
            echo "Config: $CONFIG_FILE"
        fi
        echo "Modules: ${SELECTED_MODULES[*]:-n/a}"
        echo "==================================================="
    } 2>/dev/null >> "$LOGFILE" || true
}

init_logging() {
    setup_logging
}

log_action() {
    local level="$1"
    local message="$2"

    # Ohne Logfile gibt es nichts zu protokollieren.
    #
    # Wichtig: die Umleitungen werden von links nach rechts abgearbeitet.
    # ">> "$LOGFILE" 2>/dev/null" schreibt deshalb bei fehlender Datei erst
    # die Shell-Fehlermeldung nach stderr - die zweite Umleitung greift erst
    # danach. Mit "2>/dev/null >> ..." landet die Meldung im Nirwana.
    [ -n "${LOGFILE:-}" ] || return 0
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $message" 2>/dev/null >> "$LOGFILE" || true
}

debug() {
    local message="[DEBUG $(date '+%H:%M:%S')] $1"
    if [ "$DEBUG" = "1" ]; then
        echo -e "${C_MAGENTA}$message${C_RESET}" >&2
    fi
    [ -n "${LOGFILE:-}" ] || return 0
    echo "$message" 2>/dev/null >> "$LOGFILE" || true
}

# Alle Ausgabe-Funktionen schreiben nach stderr.
#
# Warum: stdout ist fuer maschinenlesbare Ausgabe reserviert - vor allem fuer
# module_status() und module_audit(), die im Vertrag "genau eine Zeile auf
# stdout" liefern. Laegt eine Meldung auf stdout, landet sie in
# "$(...)"-Auswertungen im zurueckgegebenen Wert und verfaelscht das Ergebnis.
# Beispiel aus dem Tuning-Modul:
#     size_mb="$(tuning_swap_size_mb)"   # <- die Warnung landet im Wert
# Der alte Aufruf mit "read -p" geht bewusst auch nach stderr, das ist hier
# konsistent umgesetzt.
info() {
    echo -e "${C_BLUE}[INFO] $1${C_RESET}" >&2
    log_action "INFO" "$1"
}

success() {
    echo -e "${C_GREEN}[SUCCESS] $1${C_RESET}" >&2
    log_action "SUCCESS" "$1"
}

warning() {
    echo -e "${C_YELLOW}[WARNING] $1${C_RESET}" >&2
    log_action "WARNING" "$1"
}

error() {
    echo -e "${C_RED}[ERROR] $1${C_RESET}" >&2
    log_action "ERROR" "$1"
}

# Bricht das Setup kontrolliert ab
fatal() {
    error "$1"
    log_action "FATAL" "Setup abgebrochen"
    exit 1
}

# Hinweis + Skip eines Moduls
skip() {
    info "⏭️  $1"
    log_action "SKIP" "$1"
}

error_with_debug() {
    local exit_code=$?
    local line_no="$1"
    local command="$2"
    echo -e "${C_RED}[FEHLER] Zeile $line_no (Exit $exit_code): $command${C_RESET}" >&2
    if [ "$DEBUG" = "1" ]; then
        echo -e "${C_MAGENTA}[DEBUG] OS_ID=${OS_ID:-?} PKG_MANAGER=${PKG_MANAGER:-?} SSH_PORT=${SSH_PORT:-?}${C_RESET}" >&2
    fi
    return $exit_code
}

# --- Eingaben ---

# Ja/Nein-Abfrage mit Vorgabe. Verwendet stderr, damit die Ausgabe auch bei
# umgeleiteter stdout-Umgebung sichtbar bleibt.
#
# EOF (Ctrl-D) oder ein geschlossenes stdin ist KEINE Antwort: die Vorgabe
# darf in dem Fall nicht greifen. Sonst beantwortet ein Lauf aus Cron, einer
# Pipeline oder "</dev/null" die Sicherheitsfragen automatisch mit "Ja" -
# bis hin zum Neustart des Servers.
ask_yes_no() {
    local prompt="$1"
    local default_answer="$2"   # "y" oder "n"
    local answer

    # Im nicht-interaktiven Modus gibt es keine Rückfrage-Möglichkeit
    if [ "$NON_INTERACTIVE" = "1" ]; then
        [ "$default_answer" = "y" ] && return 0
        return 1
    fi

    while true; do
        case "$default_answer" in
            y) echo -e "${C_CYAN}${prompt} [J/n]: ${C_RESET}" >&2 ;;
            n) echo -e "${C_CYAN}${prompt} [j/N]: ${C_RESET}" >&2 ;;
            *) echo -e "${C_CYAN}${prompt} [j/n]: ${C_RESET}" >&2 ;;
        esac
        if ! read -r answer; then
            # "read" meldet EOF mit einem Status ungleich 0. Eine Eingabe ohne
            # abschliessenden Zeilenumbruch ist aber eine gueltige Antwort -
            # entscheidend ist deshalb der Inhalt, nicht der Status.
            if [ -z "$answer" ]; then
                echo "" >&2
                error "Keine Eingabe mehr verfügbar (EOF) - Abfrage abgebrochen."
                return 1
            fi
        fi
        answer="${answer:-$default_answer}"
        case $answer in
            [Yy]*|[Jj]*) return 0 ;;
            [Nn]*|"")    return 1 ;;
            *)           warning "Bitte 'y' oder 'n' eingeben." ;;
        esac
    done
}

# Wie ask_yes_no, überschreibt aber eine vorhandene Antwort nur mit --yes
confirm() {
    if [ "$ASSUME_YES" = "1" ]; then
        return 0
    fi
    ask_yes_no "$1" "${2:-n}"
}

# Fragt einen Wert ab, übernimmt bei leerer Eingabe den Standard
ask_value() {
    local prompt="$1"
    local default_value="$2"
    local varname="$3"
    local input=""

    # Im nicht-interaktiven Modus wird nicht gelesen. Sonst blockiert die
    # Abfrage in einem Terminal und faellt ohne TTY still auf den Standard
    # zurueck - beides passt nicht zu einem unattended Lauf.
    if [ "$NON_INTERACTIVE" = "1" ]; then
        if [ -z "$default_value" ]; then
            error "Kein Wert für '${varname}' - im nicht-interaktiven Modus nicht abfragbar."
            return 1
        fi
        debug "ask_value (nicht-interaktiv): ${varname} = ${default_value}"
        printf -v "$varname" '%s' "$default_value"
        return 0
    fi

    if [ -n "$default_value" ]; then
        echo -e "${C_CYAN}${prompt} [${C_RESET}${default_value}${C_CYAN}]: ${C_RESET}" >&2
    else
        echo -e "${C_CYAN}${prompt}: ${C_RESET}" >&2
    fi

    read -r input || input=""
    [ -z "$input" ] && input="$default_value"

    if [ -z "$input" ]; then
        error "Kein Wert für '${varname}' - Eingabe erforderlich."
        return 1
    fi

    printf -v "$varname" '%s' "$input"
    return 0
}

# Fragt ein Secret verdeckt ab (nie in History, nie im Log)
#
# $3 = "optional" - dann ist eine leere Eingabe erlaubt: Enter ueberspringt
#      die Abfrage und der Aufrufer bekommt einen leeren Wert. Ohne diesen
#      Parameter wird bei leerer Eingabe nachgefragt.
#
# Im nicht-interaktiven Modus wird nicht gelesen: dort muss der Wert aus der
# Umgebung oder aus --set kommen. Sonst wuerde eine Pipe stillschweigend
# verbraucht - der Wert waere danach weg und trotzdem gesetzt.
ask_secret() {
    local prompt="$1"
    local varname="$2"
    local optional="${3:-}"
    local input="" confirm_input=""

    # Nicht-interaktiver Modus: der Wert muss bereits vorliegen.
    if [ "$NON_INTERACTIVE" = "1" ]; then
        if [ -n "${!varname:-}" ]; then
            debug "ask_secret (nicht-interaktiv): ${varname} aus der Umgebung uebernommen"
            return 0
        fi
        if [ "$optional" = "optional" ]; then
            # Ein optionales Secret darf fehlen - der Wert bleibt leer.
            printf -v "$varname" '%s' ""
            debug "Optionales Secret '${varname}' ist im nicht-interaktiven Modus nicht gesetzt."
            return 0
        fi
        error "Kein Wert für '${varname}' - im nicht-interaktiven Modus nicht abfragbar."
        echo "        Wert über die Umgebung setzen: ${varname}=... (sudo -E)" >&2
        echo "        oder über die Kommandozeile: --set ${varname}=..." >&2
        return 1
    fi

    while true; do
        echo -e "${C_CYAN}${prompt}: ${C_RESET}" >&2
        # EOF (Ctrl-D) oder geschlossenes stdin: abbrechen statt endlos
        # nachfragen. Ohne diese Pruefung laeuft die Schleife bei leerer
        # Eingabe unendlich.
        if ! read -rs input; then
            echo "" >&2
            error "Keine Eingabe mehr verfügbar (EOF) - Abfrage abgebrochen."
            return 1
        fi
        echo "" >&2
        if [ -z "$input" ]; then
            if [ "$optional" = "optional" ]; then
                # Optionales Secret: eine leere Eingabe ist eine gueltige
                # Antwort und ueberspringt die Abfrage.
                printf -v "$varname" '%s' ""
                debug "Optionales Secret '${varname}' wurde uebersprungen."
                return 0
            fi
            warning "Eingabe darf nicht leer sein."
            continue
        fi
        echo -e "${C_CYAN}${prompt} (wiederholen): ${C_RESET}" >&2
        if ! read -rs confirm_input; then
            echo "" >&2
            error "Keine Eingabe mehr verfügbar (EOF) - Abfrage abgebrochen."
            return 1
        fi
        echo "" >&2
        if [ "$input" != "$confirm_input" ]; then
            warning "Die Eingaben stimmen nicht überein."
            continue
        fi
        break
    done

    printf -v "$varname" '%s' "$input"
    unset confirm_input
    return 0
}

# --- Secrets ---
# Maskiert ein Secret für die Ausgabe.
#
# Ab 17 Zeichen werden die ersten und die letzten vier Zeichen gezeigt.
# Kuerzere Secrets werden vollstaendig verdeckt: bei zehn Zeichen waeren
# vier plus vier Zeichen 80 % des Geheimnisses - das ist keine Maskierung
# mehr, sondern eine Andeutung.
mask_secret() {
    local secret="$1"
    local len=${#secret}
    if [ "$len" -lt 17 ]; then
        echo "****"
    else
        echo "${secret:0:4}****${secret: -4}"
    fi
}

# --- Validierung ---

validate_hostname() {
    local hostname="$1"
    # RFC 1123: Labels aus Buchstaben, Ziffern und Bindestrich, max. 63 Zeichen
    if [[ ${#hostname} -gt 63 ]]; then
        return 1
    fi
    if [[ ! "$hostname" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
        return 1
    fi
    return 0
}

validate_username() {
    local username="$1"
    if [[ ! "$username" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]]; then
        return 1
    fi
    return 0
}

validate_port() {
    local port="$1"
    if [[ ! "$port" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        return 1
    fi
    return 0
}

validate_cidr() {
    local cidr="$1"

    if [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
        local ip="${cidr%/*}"
        local prefix="${cidr#*/}"

        IFS='.' read -ra octets <<< "$ip"
        for octet in "${octets[@]}"; do
            [ "$octet" -gt 255 ] && return 1
        done

        if [ "$prefix" -lt 0 ] || [ "$prefix" -gt 32 ]; then
            return 1
        fi
        return 0
    fi
    return 1
}

validate_tags() {
    local tags="$1"
    local IFS=','
    for tag in $tags; do
        tag=$(echo "$tag" | xargs)
        if [[ ! "$tag" =~ ^tag:[a-zA-Z0-9_-]+$ ]]; then
            return 1
        fi
    done
    return 0
}

validate_passkey() {
    local passkey="$1"
    local min_length=20

    if [ ${#passkey} -lt $min_length ]; then
        return 1
    fi
    return 0
}

# --- Backups ---
# Legt vor jeder Änderung an Systemdateien eine Sicherung an
create_backup() {
    local file="$1"
    local backup_dir="${BACKUP_DIR:-/var/backups/serversetup}"

    if [ ! -f "$file" ]; then
        debug "Kein Backup nötig, '$file' existiert nicht"
        return 0
    fi

    mkdir -p "$backup_dir" 2>/dev/null || true
    local backup_file="$backup_dir/$(echo "$file" | tr '/' '_').$(date +%Y%m%d_%H%M%S).bak"

    if cp -p "$file" "$backup_file" 2>/dev/null; then
        debug "Backup erstellt: $backup_file"
        return 0
    fi

    warning "Backup von '$file' fehlgeschlagen"
    return 1
}