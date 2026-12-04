#!/bin/bash
# ==============================================================================
# setupv4 - Modulares Server-Setup (Hauptscript)
# ==============================================================================
# Aufbau:
#   setup.sh              dieses Script (Ablaufsteuerung, CLI)
#   lib/core.sh           Ausgabe, Logging, Eingaben, Validierung
#   lib/os.sh             Betriebssystem, Paketmanager, Services
#   lib/config.sh         Config laden, mergen, validieren
#   lib/modules.sh        Module finden, auswählen, ausführen
#   modules/*.sh          ein Modul pro Datei
#   config/               Beispielkonfiguration und Server-Profile
#
# Das Script arbeitet unabhängig davon, von wo es gestartet wurde: Es kopiert
# sich beim ersten Start nach $SETUP_HOME (Standard /opt/serversetup) und
# läuft von dort weiter. Script, Bibliotheken und Logs liegen danach immer
# an derselben Stelle.
#
# Beispiele:
#   sudo bash setup.sh                                  # interaktiv
#   sudo bash setup.sh --init                           # setup.conf erzeugen
#   sudo bash setup.sh --config config/setup.conf       # nicht-interaktiv
#   sudo bash setup.sh --config config/setup.conf --dry-run
#   sudo bash setup.sh --list                           # verfügbare Module
#   sudo /opt/serversetup/setup.sh --status --modules users,firewall
#   ZOT_API_KEY=... sudo -E bash setup.sh -c config/su-001.conf
# ==============================================================================

set -o pipefail

SETUP_VERSION="4.0.0"

# Zielverzeichnis für Script, Bibliotheken, Module und Logs.
# Unabhängig vom Startpfad liegt nach dem ersten Lauf alles hier.
SETUP_HOME="${SETUP_HOME:-/opt/serversetup}"
ORIGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

C_RESET=$'\033[0m'
C_RED=$'\033[31m'

usage() {
    cat << EOF
setupv4 $SETUP_VERSION - Modulares Server-Setup

Verwendung: sudo bash setup.sh [Optionen]

Optionen:
  -c, --config <datei>   Konfigurationsdatei laden (Shell-.conf)
      --modules <liste>  Nur diese Module ausführen (z. B. users,firewall)
      --set KEY=WERT     Einzelne Config-Variable überschreiben (mehrfach)
  -n, --dry-run          Nichts ändern, nur anzeigen
  -y, --yes              Rückfragen automatisch mit "Ja" beantworten
      --non-interactive  Keine Rückfragen - fehlende Werte führen zum Abbruch
      --list             Verfügbare Module auflisten und beenden
      --status           Status der gewählten Module prüfen
      --audit            Ist-Zustand gegen die Zielkonfiguration prüfen
      --check-reboot     Prüfen, ob ein Neustart nötig ist
      --init             Startkonfiguration config/setup.conf erzeugen
      --tui              Terminal-Oberfläche erzwingen
      --no-tui           Klassische Textausgabe statt der Oberfläche
      --no-profile       Server-Profil config/servers/<hostname>.conf ignorieren
      --no-relocate      Nicht nach $SETUP_HOME umziehen, direkt hier laufen
  -h, --help             Diese Hilfe anzeigen

Ohne Optionen startet im Terminal die Vollbild-Oberflaeche: zuerst eine
Checkliste zum Auswaehlen der Software, danach ein Live-Dashboard mit
Fortschrittsbalken und Logfenster. Ohne Terminal (cron, Ansible, CI) laeuft
der klassische Textpfad.

Umgebungsvariablen:
  SETUP_HOME=/opt/serversetup   Zielverzeichnis für Script und Logs
  DEBUG=1                       Ausführliche Debug-Ausgabe
  ZOT_API_KEY=...               Secrets können über die Umgebung gesetzt werden

Beispiele:
  sudo bash setup.sh --init
  sudo bash setup.sh --config config/setup.conf
  sudo bash setup.sh --config config/servers/su-001.conf --dry-run
EOF
}

# ==============================================================================
# Verlagerung nach $SETUP_HOME
# ==============================================================================
# Ziel: egal von wo gestartet wird, arbeiten Script und Logs ab sofort an
# einer festen Stelle. Das ist wichtig für spätere Läufe und Backups.
relocate_to_setup_home() {
    local reloc_flag="SETUPV4_RELOCATED"

    # Bereits am Zielort oder Relokation abgeschaltet
    if [ "$ORIGIN_DIR" = "$SETUP_HOME" ]; then
        return 0
    fi
    if [ "${!reloc_flag:-0}" = "1" ]; then
        return 0
    fi

    # Sicherheitsprüfung: weiter unten wird "rm -rf $SETUP_HOME/lib" ausgeführt.
    # Ein leeres oder "/" als Ziel würde damit Systemverzeichnisse löschen.
    case "$SETUP_HOME" in
        ""|"/"|"/etc"|"/usr"|"/var"|"/bin"|"/sbin"|"/lib"|"/home"|"/root")
            echo -e "${C_RED}[ERROR] Ungültiges SETUP_HOME: '$SETUP_HOME'${C_RESET}" >&2
            echo "        Das Ziel darf weder leer noch ein Systemverzeichnis sein." >&2
            echo "        Mit --no-relocate direkt am aktuellen Ort laufen." >&2
            return 1
            ;;
    esac

    # Das Ziel muss ein absoluter Pfad sein. Sonst legt das Setup im
    # Arbeitsverzeichnis ein Verzeichnis an - bei einem Pfad wie " " sogar
    # eines, das nur aus einem Leerzeichen besteht. Solche Krümel landen
    # später im Repository und storen jeden git-Aufruf.
    case "$SETUP_HOME" in
        /*) ;;
        *)
            echo -e "${C_RED}[ERROR] SETUP_HOME muss ein absoluter Pfad sein: '$SETUP_HOME'${C_RESET}" >&2
            echo "        Beispiel: SETUP_HOME=/opt/serversetup" >&2
            echo "        Mit --no-relocate direkt am aktuellen Ort laufen." >&2
            return 1
            ;;
    esac

    mkdir -p "$SETUP_HOME/lib" "$SETUP_HOME/modules" \
             "$SETUP_HOME/config" "$SETUP_HOME/logs" 2>/dev/null || {
        echo -e "${C_RED}[ERROR] $SETUP_HOME konnte nicht angelegt werden.${C_RESET}" >&2
        echo "        Mit --no-relocate direkt am aktuellen Ort laufen." >&2
        return 1
    }

    # Programmcode wird immer aktualisiert, damit keine alten Module
    # zurückbleiben, die es in der neuen Version nicht mehr gibt.
    #
    # WICHTIG: lib/ und modules/ werden NUR gelöscht, wenn es unser eigener
    # Baum ist. Zeigt SETUP_HOME auf ein fremdes Verzeichnis (z. B. /opt),
    # lagen dort bisher auch fremde Dateien - und die wurden mitgeloescht.
    # Der Marker ".serversetup-managed" entsteht beim ersten Aufbau und
    # kennzeichnet den Baum als unseren.
    local managed_marker="$SETUP_HOME/.serversetup-managed"
    local tree_is_ours=0
    if [ -f "$managed_marker" ]; then
        tree_is_ours=1
    elif [ ! -e "$SETUP_HOME/lib" ] && [ ! -e "$SETUP_HOME/modules" ]; then
        # Frisches Ziel - noch nichts Fremdes da.
        tree_is_ours=1
    else
        echo -e "${C_YELLOW}[WARNING] $SETUP_HOME enthält bereits lib/ oder modules/, ist aber kein Setup-Baum.${C_RESET}" >&2
        echo "        Vorhandene Dateien werden NICHT gelöscht, nur ergänzt." >&2
        echo "        Bei $SETUP_HOME/lib und $SETUP_HOME/modules können alte Einträge zurückbleiben." >&2
    fi

    cp -f "$ORIGIN_DIR/setup.sh" "$SETUP_HOME/setup.sh" 2>/dev/null

    if [ -d "$ORIGIN_DIR/lib" ]; then
        if [ "$tree_is_ours" = "1" ]; then
            rm -rf "$SETUP_HOME/lib" 2>/dev/null
            cp -r "$ORIGIN_DIR/lib" "$SETUP_HOME/lib" 2>/dev/null
        else
            cp -rf "$ORIGIN_DIR/lib/." "$SETUP_HOME/lib/" 2>/dev/null
        fi
    fi
    if [ -d "$ORIGIN_DIR/modules" ]; then
        if [ "$tree_is_ours" = "1" ]; then
            rm -rf "$SETUP_HOME/modules" 2>/dev/null
            cp -r "$ORIGIN_DIR/modules" "$SETUP_HOME/modules" 2>/dev/null
        else
            cp -rf "$ORIGIN_DIR/modules/." "$SETUP_HOME/modules/" 2>/dev/null
        fi
    fi

    # Ab jetzt ist der Baum unser eigener - beim naechsten Lauf darf er
    # wieder komplett ersetzt werden.
    : > "$managed_marker" 2>/dev/null

    # Konfiguration wird nur ergänzt, nie überschrieben - sie kann
    # Server-spezifische Profile enthalten, die sonst verloren gingen.
    if [ -d "$ORIGIN_DIR/config" ]; then
        cp -rn "$ORIGIN_DIR/config/." "$SETUP_HOME/config/" 2>/dev/null
    fi

    # Der Aufruf wird mit unveränderten Argumenten dort wiederholt
    printf "Installiere nach %s und führe dort fort...\n" "$SETUP_HOME"
    export SETUPV4_RELOCATED=1
    exec bash "$SETUP_HOME/setup.sh" "$@"
}

# --- Argumentauswertung ---
DO_INIT=""
SHOW_LIST=""
SHOW_STATUS=""
SHOW_AUDIT=""
CHECK_REBOOT=""
USE_PROFILE=1
DO_RELOCATE=1
DO_TUI=0
TUI_EXPLICIT=0

# Der Kindprozess der Oberflaeche fuehrt das Setup ohne weitere Oberflaeche
# aus - die Auswahl steht bereits in der Umgebung.
# Wichtig: Der Elternprozess exportiert SETUPV4_TUI_CHILD - der Name muss
# hier derselbe sein, sonst erkennt das Kind sich nicht als Kind.
TUI_CHILD="${SETUPV4_TUI_CHILD:-0}"

# Die Oberflaeche ist der Default, sobald ein Terminal zur Verfuegung steht.
# Ohne Terminal (cron, Ansible, CI) bleibt der klassische Textpfad.
if [ "$TUI_CHILD" != "1" ] && [ -t 0 ] && [ -t 1 ]; then
    DO_TUI=1
fi

# Argumente vormerken: die Parse-Schleife unten arbeitet mit shift und würde
# "$@" danach leeren. Für die Verlagerung brauchen wir aber genau die
# ursprüngliche Aufrufzeile.
ORIGINAL_ARGS=("$@")

while [ $# -gt 0 ]; do
    case "$1" in
        -c|--config)        CLI_CONFIG="$2"; shift 2 ;;
        --modules)          CLI_MODULES="$2"; shift 2 ;;
        --set)              CLI_SET+=("$2"); shift 2 ;;
        -n|--dry-run)       DRY_RUN=1; shift ;;
        -y|--yes)           ASSUME_YES=1; shift ;;
        --non-interactive)  NON_INTERACTIVE=1; shift ;;
        --no-profile)       USE_PROFILE=0; shift ;;
        --no-relocate)      DO_RELOCATE=0; shift ;;
        --list)             SHOW_LIST=1; shift ;;
        --status)           SHOW_STATUS=1; shift ;;
      --audit)            SHOW_AUDIT=1; shift ;;
        --check-reboot)     CHECK_REBOOT=1; shift ;;
        --init)             DO_INIT=1; shift ;;
        --tui)              DO_TUI=1; TUI_EXPLICIT=1; shift ;;
        --no-tui)           DO_TUI=0; shift ;;
        -h|--help)          usage; exit 0 ;;
        *)                  echo "Unbekannte Option: $1" >&2; usage; exit 1 ;;
    esac
done

# --- Root-Prüfung ---
# Muss vor der Verlagerung passieren: als normaler Benutzer würde das
# Script sonst erst an sein Ziel kopieren und dort Dateien mit fremdem
# Eigentum ablegen - die Fehlermeldung würde dann auf den falschen Pfad
# zeigen.
if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    echo -e "${C_RED}[ERROR] Dieses Script muss als Root ausgeführt werden.${C_RESET}" >&2
    echo "Verwende: sudo bash $0 ${ORIGINAL_ARGS[*]}" >&2
    exit 1
fi

if [ "$DO_RELOCATE" = "1" ]; then
    relocate_to_setup_home "${ORIGINAL_ARGS[@]}" || exit 1
else
    # Ohne Verlagerung bleibt alles am Aufrufort - sonst würden die
    # Bibliotheken weiterhin unter $SETUP_HOME gesucht und nicht gefunden.
    SETUP_HOME="$ORIGIN_DIR"
fi

# Ab hier ist der Pfad fest
SETUP_DIR="$SETUP_HOME"
MODULES_DIR="$SETUP_DIR/modules"
LIB_DIR="$SETUP_DIR/lib"
CONFIG_DIR="$SETUP_DIR/config"
SERVERS_CONFIG_DIR="$CONFIG_DIR/servers"
LOGFILE="$SETUP_DIR/logs/setup.log"

# Logfile anlegen, BEVOR die Bibliotheken geladen sind: die debug()-Aufrufe
# beim Konfig-Laden schreiben bereits ins Log, und bis setup_logging läuft,
# würde die Datei sonst mit zu weiten Rechten entstehen.
mkdir -p "$SETUP_DIR/logs" 2>/dev/null || true
touch "$LOGFILE" 2>/dev/null || true
chmod 600 "$LOGFILE" 2>/dev/null || true

# --- Bibliotheken laden ---
# Reihenfolge ist bedeutsam: core definiert die Ausgabe-Funktionen, auf die
# sich die anderen beiden beim Laden beziehen.
for lib in core os config modules tui; do
    if [ ! -f "$LIB_DIR/$lib.sh" ]; then
        echo "[ERROR] Bibliothek fehlt: $LIB_DIR/$lib.sh" >&2
        exit 1
    fi
    # shellcheck disable=SC1090
    . "$LIB_DIR/$lib.sh" || {
        echo "[ERROR] Bibliothek konnte nicht geladen werden: $lib.sh" >&2
        exit 1
    }
done

# --- Reboot-Prüfung ---
# Braucht keine Konfiguration und läuft deshalb vor allem anderen.
# Exit-Code 1 = Neustart nötig, 0 = nicht nötig. So direkt in eine Prüf-Pipeline
# einbindbar.
if [ -n "$CHECK_REBOOT" ]; then
    echo ""
    # reboot_required gibt 0 zurück, wenn KEIN Neustart nötig ist
    if reboot_required; then
        echo -e "${C_GREEN}[REBOOT] Kein Neustart erforderlich${C_RESET}"
        echo "  Laufender Kernel: $(uname -r)"
        exit 0
    fi
    echo -e "${C_YELLOW}[REBOOT] Neustart erforderlich${C_RESET}"
    echo "  Grund:         ${REBOOT_REASONS:-unbekannt}"
    echo "  Erkannt über:  ${REBOOT_SOURCE:-unbekannt}"
    exit 1
fi

# --- Startkonfiguration erzeugen ---
# Kommt nach der Modul-Discovery, damit die erzeugte Config auch wirklich
# alle vorhandenen Module auflistet.
config_set_defaults

[ -d "$MODULES_DIR" ] || fatal "Modulverzeichnis nicht gefunden: $MODULES_DIR"
discover_modules

if [ ${#AVAILABLE_MODULES[@]} -eq 0 ]; then
    fatal "Keine Module gefunden in $MODULES_DIR"
fi

if [ -n "$DO_INIT" ]; then
    # --init erzeugt die Startkonfiguration unter $CONFIG_DIR/setup.conf -
    # genau die Datei, die danach mit "--config config/setup.conf" geladen
    # wird. Die versionierte Vorlage config/setup.conf.example bleibt
    # unangetastet; sie wird bei der Verlagerung nur mitkopiert.
    #
    # Der Rückgabewert zählt: config_write_example liefert 1, wenn die Datei
    # schon existiert und deshalb nichts geschrieben wurde.
    config_write_example "$CONFIG_DIR/setup.conf" || exit 1
    exit 0
fi

# --- Config laden ---
if [ -n "$CLI_CONFIG" ]; then
    # Relative Pfade werden aufgelöst: zuerst gegen das Arbeitsverzeichnis,
    # aus dem der Benutzer gestartet hat, danach unter $SETUP_DIR und
    # $CONFIG_DIR. Nach der Verlagerung liegt die Config in
    # /opt/serversetup/config - der Aufruf "config/setup.conf" darf daran
    # nicht scheitern.
    CONFIG_PATH="$(config_resolve_path "$CLI_CONFIG")"
    if [ -z "$CONFIG_PATH" ]; then
        error "Config-Datei nicht gefunden: $(config_absolute_path "$CLI_CONFIG")"
        echo "        Geprüfte Stellen:" >&2
        config_candidate_paths "$CLI_CONFIG" | sed 's/^/          /' >&2
        info "Hinweis: die Standardkonfiguration liegt unter $CONFIG_DIR/setup.conf"
        exit 1
    fi
    if [ "$CONFIG_PATH" != "$CLI_CONFIG" ]; then
        info "Config '$CLI_CONFIG' im Arbeitsverzeichnis nicht gefunden - verwende: $CONFIG_PATH"
    fi
    config_load "$CONFIG_PATH" || exit 1
else
    if [ -f "$CONFIG_DIR/setup.conf" ]; then
        info "Keine Config angegeben - verwende $CONFIG_DIR/setup.conf"
        config_load "$CONFIG_DIR/setup.conf" || exit 1
    fi
fi

# Server-Profil (config/servers/<hostname>.conf) überschreibt die Basis-Config.
# Das Profil ist unabhängig von einer Basis-Config gültig - deshalb hängt die
# Bedingung nur an --no-profile und nicht an einer geladenen Config-Datei.
if [ "$USE_PROFILE" = "1" ]; then
    config_load_host_profile "$SERVERS_CONFIG_DIR"
fi

# --set hat die höchste Priorität
if [ ${#CLI_SET[@]} -gt 0 ]; then
    for pair in "${CLI_SET[@]}"; do
        key="${pair%%=*}"
        value="${pair#*=}"
        if [ "$key" = "$pair" ]; then
            error "--set erwartet KEY=WERT, erhalten: '$pair'"
            exit 1
        fi
        if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            error "--set: ungültiger Variablenname '$key'"
            exit 1
        fi
        printf -v "$key" '%s' "$value"
        debug "Config-Override: $key gesetzt"
    done
fi

# --- Auslisten ---
if [ -n "$SHOW_LIST" ]; then
    echo ""
    info "Verfügbare Module:"
    show_module_list
    echo ""
    exit 0
fi

# --- Oberflaeche (TUI) ---
# Der Elternprozess uebernimmt die Auswahl und startet das Setup als Kind.
# Das Kind laeuft mit TUI_CHILD=1 und ueberspringt die Menues - die Auswahl
# steht bereits in den Schalter-Variablen der Umgebung.
#
# WICHTIG: Die Oberflaeche darf NUR laufen, wenn wirklich ein kompletter,
# interaktiver Durchlauf gewollt ist. Die reinen Abfragemodi (--status,
# --audit, --list, --init, --check-reboot) und eine explizite Modulauswahl
# (--modules) muessen sie immer umgehen - sonst wartet eine Statusabfrage
# ploetzlich auf Tastatureingaben.
#
# --non-interactive verspricht "keine Rueckfragen". Die Automatik startet
# deshalb keine Oberflaeche; ein ausdrueckliches --tui hat Vorrang - dann
# gilt die Zusage fuer die Module im Kindprozess, und die Checkliste ist die
# gewollte Bedienung.
if [ "$DO_TUI" = "1" ] && [ "$TUI_CHILD" != "1" ] \
   && [ -z "$SHOW_STATUS" ] && [ -z "$SHOW_AUDIT" ] && [ -z "$SHOW_LIST" ] \
   && [ -z "$DO_INIT" ] && [ -z "$CHECK_REBOOT" ] && [ -z "$CLI_MODULES" ] \
   && { [ "$TUI_EXPLICIT" = "1" ] || [ "$NON_INTERACTIVE" != "1" ]; }; then
    # ORIGINAL_ARGS, nicht "$@" - die Argument-Schleife hat "$@" bereits
    # leer gepoppt. Ohne die Originalargumente laeuft das Kind ohne
    # --config, ohne --dry-run und ohne Modulauswahl.
    tui_main "${ORIGINAL_ARGS[@]}"
    exit $?
fi

# --- Modulauswahl bestimmen ---
# Im Kindprozess der Oberflaeche kommt die Auswahl aus der Kommandozeile
# oder aus der MODULES-Liste der Config. Gibt es keine davon, laufen alle
# Module - das ist der Komplett-Setup-Ablauf der Oberflaeche.
if [ "$TUI_CHILD" = "1" ]; then
    resolve_module_selection "$CLI_MODULES"
    selection_rc=$?
    if [ $selection_rc -eq 2 ]; then
        mapfile -t SELECTED_MODULES < <(
            printf '%s\n' "${AVAILABLE_MODULES[@]}" | cut -d'|' -f2
        )
        selection_rc=0
    fi
else
    resolve_module_selection "$CLI_MODULES"
    selection_rc=$?
fi

if [ $selection_rc -eq 1 ]; then
    # Ungültige Auswahl - niemals stillschweigend auf etwas anderes ausweichen
    fatal "Die gewünschte Modulauswahl ist ungültig."
fi

if [ $selection_rc -eq 2 ]; then
    # Keine Auswahlquelle - nur hier ist eine interaktive Frage sinnvoll.
    # Ohne TTY (cron, ansible, CI) würde der read-Aufruf hängen bleiben,
    # deshalb wird in dem Fall klar abgebrochen.
    if [ "$NON_INTERACTIVE" = "1" ]; then
        fatal "Keine Module angegeben und nicht-interaktiver Modus aktiv.
  Bitte --modules <liste> oder --config <datei> verwenden."
    fi

    if [ ! -t 0 ]; then
        fatal "Keine Module angegeben und kein Terminal für die interaktive Auswahl.
  Bitte --modules <liste> oder --config <datei> verwenden.
  Für Automatisierung zusätzlich --non-interactive setzen."
    fi

    # --- Hauptmenü ---
    while true; do
        show_main_menu
        printf "  Ihre Wahl [1-4]: " >&2
        menu_choice=""
        read -r menu_choice || menu_choice=""

        case "$menu_choice" in
            1|alle)
                mapfile -t SELECTED_MODULES < <(
                    printf '%s\n' "${AVAILABLE_MODULES[@]}" | cut -d'|' -f2
                )
                # Vor dem Lauf entscheidet der Benutzer, welche Software
                # eingerichtet wird. Die Schalter der Auswahl gelten fuer
                # diesen Durchgang und koennen in die Config zurueckgeschrieben
                # werden.
                select_software
                config_save_software_selection
                break
                ;;
            2)
                select_modules_interactive
                break
                ;;
            3)
                # Nur prüfen - der Durchlauf endet nach dem Audit
                detect_os
                show_audit
                exit $?
                ;;
            4|beenden|quit|q|exit)
                skip "Abgebrochen - es wurde nichts geändert."
                exit 0
                ;;
            "")
                # Bei einfachem Enter die Modular-Auswahl nehmen, das ist
                # der häufigste Weg und führt nie versehentlich zum Abbruch.
                select_modules_interactive
                break
                ;;
            *)
                warning "Ungültige Auswahl. Bitte 1, 2, 3 oder 4 eingeben."
                ;;
        esac
    done
fi

[ ${#SELECTED_MODULES[@]} -eq 0 ] && fatal "Keine Module zum Ausführen ausgewählt."

# Die Ausfuehrungsreihenfolge ist immer die der Moduldateien - unabhaengig
# davon, in welcher Reihenfolge die Module benannt wurden. "--modules
# pangolin,komodo" startete sonst Pangolin vor Komodo, und dem fehlte dann
# das Netzwerk newt_talk.
sort_selected_modules

# --- Modulplan fuer die Oberflaeche ---
# Der Elternprozess braucht die Liste, um die Tabelle zeichnen zu koennen -
# er kennt die Auswahl des Kindes sonst nicht.
if [ "$TUI_CHILD" = "1" ] && [ -n "${TUI_PROGRESS:-}" ]; then
    printf 'plan|%s\n' "$(IFS='|'; echo "${SELECTED_MODULES[*]}")" \
        >> "$TUI_PROGRESS" 2>/dev/null
fi

# --- Konfiguration prüfen ---
if ! config_validate; then
    fatal "Konfiguration enthält Fehler - bitte korrigieren und erneut starten."
fi

# --- Status ---
if [ -n "$SHOW_STATUS" ]; then
    # Das OS muss erkannt sein - sonst melden alle OS-abhaengigen Module
    # "nicht ermittelt".
    detect_os
    show_module_status
    exit 0
fi

# --- Audit: Ist-Zustand gegen Ziel aus der Konfiguration ---
if [ -n "$SHOW_AUDIT" ]; then
    detect_os
    show_audit
    exit $?
fi

# --- Zusammenfassung ---
echo ""
info "setupv4 $SETUP_VERSION"
if [ "$DRY_RUN" = "1" ]; then
    warning "TROCKENLAUF - es werden keine Änderungen am System vorgenommen."
fi
if [ "$NON_INTERACTIVE" = "1" ]; then
    info "Nicht-interaktiver Modus - fehlende Werte führen zum Abbruch."
fi
echo "     Arbeitsverzeichnis: $SETUP_DIR"
echo "     Logdatei:           $LOGFILE"
config_summary
echo ""
info "Geplante Module:"
for m in "${SELECTED_MODULES[@]}"; do
    m_name="$(module_name_for "$m")"
    # Software-Module ohne gesetzten Schalter werden uebersprungen. Der Plan
    # soll das sagen - sonst laeuft man in ein "warum ist das passiert".
    m_hint=""
    if [ "$(module_category_for "$m")" = "software" ]; then
        m_switches="$(module_switches_for "$m")"
        if ! software_switch_state "$m_switches"; then
            m_hint="  (nicht ausgewählt - wird übersprungen)"
        fi
    fi
    echo "  • $m - $m_name$m_hint"
done

# --- Sicherheitsabfrage ---
# Im Kindprozess der Oberflaeche ist die Auswahl bereits bestaetigt - eine
# zweite Rueckfrage waere nur ein weiterer Text im Logfenster.
if [ "$DRY_RUN" != "1" ] && [ "$TUI_CHILD" != "1" ]; then
    echo ""
    if ! ask_yes_no "Setup jetzt ausführen?" "y"; then
        skip "Abgebrochene Ausführung"
        exit 0
    fi
fi

# --- Betriebssystem erkennen ---
echo ""
detect_os

# --- Ausführung ---
init_logging

FAILED_MODULES=()
for m in "${SELECTED_MODULES[@]}"; do
    if ! run_module "$m"; then
        FAILED_MODULES+=("$m")
        warning "Modul '$m' hatte einen Fehler - fahre mit den restlichen fort."
    fi
done

# --- Abschluss ---
show_run_summary

if [ ${#FAILED_MODULES[@]} -gt 0 ]; then
    echo ""
    error "Fehlgeschlagene Module: ${FAILED_MODULES[*]}"
    exit 1
fi

if [ "$DRY_RUN" = "1" ]; then
    echo ""
    success "Trockenlauf abgeschlossen - es wurde nichts am System geändert."
    exit 0
fi

# --- Neustart ---
# Ein Neustart kann auch dann nötig sein, wenn REBOOT_AT_END=false ist:
# unattended-upgrades installiert im Hintergrund neue Kernel, die erst nach
# einem Neustart aktiv werden. Genau diese Falle wird hier aufgedeckt.
if reboot_required; then
    REBOOT_NEEDED=0
else
    REBOOT_NEEDED=1
    echo ""
    warning "Ein Neustart wäre erforderlich: $REBOOT_REASONS"
    echo "        Erkannt über: $REBOOT_SOURCE"
    if config_bool REBOOT_AT_END; then
        echo "        REBOOT_AT_END ist gesetzt - siehe unten."
    else
        echo "        Neustart später manuell: sudo systemctl reboot"
        echo "        jederzeit nachprüfbar mit: sudo bash setup.sh --check-reboot"
    fi
fi

if [ "$REBOOT_NEEDED" = "1" ] && config_bool REBOOT_AT_END; then
    echo ""
    if ask_yes_no "Server jetzt neu starten?" "y"; then
        info "Server wird neu gestartet..."
        run_cmd reboot
    else
        skip "Neustart übersprungen"
    fi
elif config_bool REBOOT_AT_END; then
    echo ""
    skip "REBOOT_AT_END ist gesetzt, aber es ist kein Neustart erforderlich"
fi

echo ""
success "Setup abgeschlossen."
exit 0