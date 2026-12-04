#!/bin/bash
# ==============================================================================
# Modul: zfs-arc
# ==============================================================================
# Setzt die Obergrenze des ZFS ARC (Adaptive Replacement Cache).
# Standardmäßig nutzt ZFS bis zu 50% des RAMs als Cache. Auf Servern mit
# genug RAM und wenig Durchsatz ist eine kleinere, feste Grenze sinnvoller,
# weil der Speicher dann für Anwendungen zur Verfügung steht.
#
# Einstellung wird sofort gesetzt (/sys) und dauerhaft hinterlegt
# (/etc/modprobe.d/zfs.conf), damit sie einen Reboot übersteht.
#
# Die Persistenzdatei wird NICHT überschrieben: die Zeile mit der
# ARC-Option wird angepasst, alle anderen Optionen des Admins bleiben
# erhalten.
#
# Config:
#   INSTALL_ZFS_ARC - ARC-Cache konfigurieren (Default false)
#
# Die Cache-Größe wird interaktiv abgefragt (Vorgabe: 8 GB). Bewusst kein
# Config-Schalter: die Größe hängt vom RAM des jeweiligen Servers ab und ist
# damit kein Wert, der sinnvoll in eine gemeinsame setup.conf gehört.
# ==============================================================================

MODULE_ID="zfs-arc"
MODULE_NAME="ZFS ARC-Cache"
MODULE_DESC="ZFS-ARC-Cache auf einen festen Wert begrenzen"
MODULE_ORDER=82
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("zfs" "performance")

# "base" gehoert zum System und laeuft immer mit, "software" ist
# installierbare Software und im Auswahlmenue waehlbar.
MODULE_CATEGORY="software"
MODULE_SWITCH="INSTALL_ZFS_ARC"

ZFS_ARC_PARAM="/sys/module/zfs/parameters/zfs_arc_max"
ZFS_ARC_CONF="/etc/modprobe.d/zfs.conf"

zfs_available() {
    command -v zpool >/dev/null 2>&1 && zpool list >/dev/null 2>&1
}

zfs_show_memory() {
    local total_ram_mb total_ram_gb
    total_ram_mb=$(awk '/MemTotal/ {printf "%.0f", $2/1024}' /proc/meminfo)
    total_ram_gb=$((total_ram_mb / 1024))
    info "Verfügbarer Arbeitsspeicher: ${total_ram_gb}GB (${total_ram_mb}MB)"
}

zfs_show_current() {
    local current_arc_max current_arc_gb
    current_arc_max=$(cat "$ZFS_ARC_PARAM" 2>/dev/null || echo "nicht gesetzt")

    if [ "$current_arc_max" != "nicht gesetzt" ] && [ "$current_arc_max" -gt 0 ] 2>/dev/null; then
        current_arc_gb=$((current_arc_max / 1024 / 1024 / 1024))
        info "Aktueller zfs_arc_max: ${current_arc_gb}GB"
    else
        info "Aktueller zfs_arc_max: nicht gesetzt (Standard: 50% des RAMs)"
    fi
}

# Der RAM in GB (0 = nicht ermittelbar).
zfs_total_ram_gb() {
    local mb
    mb="$(awk '/MemTotal/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null)"
    case "$mb" in
        ''|*[!0-9]*) echo 0; return 0 ;;
    esac
    echo $((mb / 1024))
}

# Schreibt die ARC-Option in die modprobe-Datei.
#
# Die Datei wird NICHT überschrieben: eine bestehende "options zfs"-Zeile
# wird um zfs_arc_max ergänzt (oder der vorhandene Wert ersetzt), alle
# anderen Zeilen bleiben unverändert. Ohne vorhandene Datei wird eine Zeile
# angelegt.
zfs_write_modprobe_conf() {
    local conf="$1" bytes="$2"
    local tmp

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde ${conf} anpassen (options zfs zfs_arc_max=${bytes})${C_RESET}" >&2
        return 0
    fi

    if ! mkdir -p "$(dirname "$conf")"; then
        error "Das Verzeichnis $(dirname "$conf") konnte nicht angelegt werden."
        return 1
    fi

    tmp="$(mktemp "${conf}.XXXXXX" 2>/dev/null)" || {
        error "Es konnte keine temporäre Datei für ${conf} angelegt werden."
        return 1
    }

    if [ -f "$conf" ]; then
        if ! awk -v bytes="$bytes" '
            /^[[:space:]]*options[[:space:]]+zfs/ {
                if (!done) {
                    line = $0
                    if (line ~ /zfs_arc_max[[:space:]]*=/) {
                        sub(/zfs_arc_max[[:space:]]*=[[:space:]]*[0-9]+/, "zfs_arc_max=" bytes, line)
                    } else {
                        line = line " zfs_arc_max=" bytes
                    }
                    print line
                    done = 1
                }
                next
            }
            { print }
        ' "$conf" > "$tmp"; then
            rm -f "$tmp"
            error "Die bestehende Datei ${conf} konnte nicht gelesen werden."
            return 1
        fi
    else
        printf 'options zfs zfs_arc_max=%s\n' "$bytes" > "$tmp" || {
            rm -f "$tmp"
            error "Die Datei ${conf} konnte nicht geschrieben werden."
            return 1
        }
    fi

    # Es muss eine "options zfs"-Zeile vorhanden sein - sonst fehlt die
    # Option nach dem Reboot völlig.
    if ! grep -qE '^[[:space:]]*options[[:space:]]+zfs' "$tmp"; then
        printf 'options zfs zfs_arc_max=%s\n' "$bytes" >> "$tmp" || {
            rm -f "$tmp"
            error "Die Datei ${conf} konnte nicht ergänzt werden."
            return 1
        }
    fi

    if ! cat "$tmp" > "$conf"; then
        rm -f "$tmp"
        error "Die Datei ${conf} konnte nicht geschrieben werden."
        return 1
    fi

    rm -f "$tmp"
    return 0
}

module_main() {
    local zfs_cache_gb cache_bytes effective_bytes total_ram_gb

    if ! module_switch_enabled INSTALL_ZFS_ARC; then
        skip "ZFS ARC-Cache ist nicht aktiviert (INSTALL_ZFS_ARC=false)."
        return 1
    fi

    info "Prüfe ZFS-Dateisystem..."

    if ! zfs_available; then
        info "Kein ZFS-Dateisystem erkannt - überspringe ZFS-Cache-Konfiguration."
        return 1
    fi

    success "ZFS-Dateisystem erkannt."

    if ! ask_yes_no "Möchten Sie einen ZFS ARC-Cache konfigurieren?" "n"; then
        info "ZFS ARC-Cache-Konfiguration übersprungen."
        return 1
    fi

    zfs_show_memory
    zfs_show_current

    # Im nicht-interaktiven Modus wird die Vorgabe verwendet
    if ! ask_value "Gewünschte Cache-Größe in GB" "8" zfs_cache_gb; then
        return 2
    fi

    if [[ ! "$zfs_cache_gb" =~ ^[0-9]+$ ]] || [ "$zfs_cache_gb" -le 0 ]; then
        error "Ungültige Eingabe. Cache-Größe muss eine positive Zahl sein."
        return 2
    fi

    cache_bytes=$((zfs_cache_gb * 1024 * 1024 * 1024))

    # Temporär setzen
    if ! run_eval "echo '${cache_bytes}' > ${ZFS_ARC_PARAM}"; then
        error "zfs_arc_max konnte nicht gesetzt werden (Modul 'zfs' nicht geladen?)."
        return 2
    fi

    if [ "$DRY_RUN" != "1" ]; then
        # Der WIRKLICHE Wert wird geprüft - ein Schreibfehler (z. B. weil
        # das Modul nicht geladen ist) darf nicht als Erfolg gemeldet
        # werden.
        effective_bytes="$(cat "$ZFS_ARC_PARAM" 2>/dev/null || echo "")"
        if [ "$effective_bytes" != "$cache_bytes" ]; then
            error "zfs_arc_max wurde nicht übernommen (erwartet ${cache_bytes}, gesetzt ${effective_bytes:-unbekannt})."
            return 2
        fi

        success "ZFS ARC-Cache temporär auf ${zfs_cache_gb}GB gesetzt."

        # ZFS begrenzt den ARC standardmäßig auf 50 % des RAMs - ein
        # größerer Wert hätte keine Wirkung und wäre eine falsche Zusage.
        total_ram_gb="$(zfs_total_ram_gb)"
        if [ "$total_ram_gb" -gt 0 ] && [ "$zfs_cache_gb" -gt $((total_ram_gb / 2)) ]; then
            warning "Der gewünschte Wert (${zfs_cache_gb}GB) liegt über 50 % des RAMs (${total_ram_gb}GB)."
            warning "ZFS begrenzt den ARC ohnehin auf 50 % - der Wert hat also keine Wirkung."
        fi
    fi

    # Permanent in /etc/modprobe.d/zfs.conf - die übrigen Optionen des
    # Admins bleiben erhalten.
    create_backup "$ZFS_ARC_CONF"
    if ! zfs_write_modprobe_conf "$ZFS_ARC_CONF" "$cache_bytes"; then
        error "Die Persistenzdatei ${ZFS_ARC_CONF} konnte nicht angepasst werden."
        return 2
    fi
    if [ "$DRY_RUN" != "1" ]; then
        success "ZFS ARC-Cache permanent in ${ZFS_ARC_CONF} konfiguriert."
    fi

    # Initramfs aktualisieren (wichtig für ZFS-Root-Systeme)
    if command -v update-initramfs >/dev/null 2>&1; then
        info "Aktualisiere Initramfs..."
        run_cmd update-initramfs -u
        if [ "$DRY_RUN" != "1" ]; then
            success "Initramfs aktualisiert - Cache-Einstellung wird beim Boot geladen."
        fi
    fi

    log_action "ZFS" "ARC cache configured to ${zfs_cache_gb}GB"
    return 0
}

module_status() {
    local current_arc_max current_arc_gb

    if ! zfs_available; then
        echo "kein ZFS-Dateisystem"
        return 0
    fi

    current_arc_max=$(cat "$ZFS_ARC_PARAM" 2>/dev/null || echo "")
    if [ -n "$current_arc_max" ] && [ "$current_arc_max" -gt 0 ] 2>/dev/null; then
        current_arc_gb=$((current_arc_max / 1024 / 1024 / 1024))
        echo "zfs_arc_max auf ${current_arc_gb}GB begrenzt"
    else
        echo "zfs_arc_max nicht gesetzt (Standard: 50% des RAMs)"
    fi
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|ZIELZUSTAND|BEGRUENDUNG" aus und sonst nichts:
# show_audit ruft diese Funktion per $( ) auf, jedes zusaetzliche Output wuerde
# die Tabelle zerreissen.
#
# Geprüft werden BEIDES: der Laufzeitwert UND die Persistenzdatei. Ein
# gesetzter Wert, der den Reboot nicht übersteht, ist kein Zielzustand.
module_audit() {
    local current_arc_max current_arc_gb missing=""

    if ! zfs_available; then
        echo "info|ARC-Cache nicht anwendbar|kein ZFS-Dateisystem auf diesem Server"
        return 0
    fi

    if ! module_switch_enabled INSTALL_ZFS_ARC; then
        echo "info|ARC-Cache nicht angefordert|INSTALL_ZFS_ARC ist nicht gesetzt"
        return 0
    fi

    current_arc_max=$(cat "$ZFS_ARC_PARAM" 2>/dev/null || echo "")
    if [ -z "$current_arc_max" ] || ! [ "$current_arc_max" -gt 0 ] 2>/dev/null; then
        echo "abweichung|INSTALL_ZFS_ARC ist gesetzt, ZFS laeuft mit dem Standard von 50% des RAMs|zfs_arc_max nicht gesetzt"
        return 0
    fi

    current_arc_gb=$((current_arc_max / 1024 / 1024 / 1024))

    # Die Persistenz: nach einem Reboot muss derselbe Wert wieder da sein.
    if [ ! -f "$ZFS_ARC_CONF" ]; then
        missing="die Einstellung übersteht den Reboot nicht (${ZFS_ARC_CONF} fehlt)"
    elif ! grep -qE "zfs_arc_max[[:space:]]*=[[:space:]]*${current_arc_max}([^0-9]|$)" "$ZFS_ARC_CONF" 2>/dev/null; then
        missing="die Einstellung übersteht den Reboot nicht (${ZFS_ARC_CONF} enthält zfs_arc_max=${current_arc_max} nicht)"
    fi

    if [ -n "$missing" ]; then
        echo "abweichung|$missing|zfs_arc_max auf ${current_arc_gb}GB begrenzt (auch persistent)"
        return 0
    fi

    echo "ok|zfs_arc_max auf ${current_arc_gb}GB begrenzt (auch persistent)"
    return 0
}
