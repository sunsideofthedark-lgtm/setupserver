#!/bin/bash
# ==============================================================================
# Modul: node-exporter
# ==============================================================================
# Installiert den Prometheus Node Exporter als systemd-Dienst und öffnet den
# Port 9100/tcp in der Firewall, damit Prometheus ihn abfragen kann.
#
# Das Binary wird NICHT über den Paketmanager bezogen (nur auf Debian/Ubuntu
# verfügbar), sondern als offizielle Release-Datei geladen. Heruntergeladen
# wird in ein mktemp-Verzeichnis - es bleiben keine Reste im aktuellen
# Arbeitsverzeichnis zurück, auch bei einem Abbruch mitten im Download.
#
# Wichtig:
#   * Die Version wird zur Laufzeit ermittelt (GitHub-API) und ist NICHT
#     fest verdrahtet - eine alte Version wäre schnell veraltet.
#   * Die Architektur wird aus "uname -m" ermittelt - auf arm64 endet ein
#     festes "linux-amd64" mit einem 404.
#   * Das Archiv wird über die mitgelieferte sha256-Prüfsumme verifiziert.
#   * Das Binary gehört root:root (Modus 0755) - der Dienstbenutzer darf es
#     nicht ersetzen können (Persistenz).
#
# Config:
#   INSTALL_NODE_EXPORTER - Node Exporter installieren (Default false)
# ==============================================================================

MODULE_ID="node-exporter"
MODULE_NAME="Prometheus Node Exporter"
MODULE_DESC="Installiert den Prometheus Node Exporter und öffnet Port 9100/tcp"
MODULE_ORDER=90
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("monitoring")

# "base" gehoert zum System und laeuft immer mit, "software" ist
# installierbare Software und im Auswahlmenue waehlbar.
MODULE_CATEGORY="software"
MODULE_SWITCH="INSTALL_NODE_EXPORTER"

NE_SERVICE_FILE="/etc/systemd/system/node_exporter.service"
NE_USER="node_exporter"
NE_PORT="9100"

# Die Release-Datei und ihre Prüfsumme liegen hier.
NE_RELEASE_URL="https://github.com/prometheus/node_exporter/releases/download"

# Ermittelt die Architektur des Hosts und das passende Archiv-Suffix.
#
# Die Releases liefern je Architektur ein eigenes Archiv - auf arm64 endet
# ein festes "linux-amd64" mit einem 404.
ne_detect_arch() {
    local machine arch

    machine="$(uname -m 2>/dev/null || echo "")"

    case "$machine" in
        x86_64|amd64)  arch="linux-amd64" ;;
        aarch64|arm64) arch="linux-arm64" ;;
        armv7l|armv7)  arch="linux-armv7" ;;
        armv6l|armv6)  arch="linux-armv6" ;;
        ppc64le)       arch="linux-ppc64le" ;;
        s390x)         arch="linux-s390x" ;;
        riscv64)       arch="linux-riscv64" ;;
        *)             arch="" ;;
    esac

    [ -n "$arch" ] || return 1
    echo "$arch"
}

# Die aktuellste Version - aus der GitHub-API, ersatzweise aus der
# Umleitung von /releases/latest.
ne_latest_version() {
    local version=""

    if command -v curl >/dev/null 2>&1; then
        version="$(curl -fsSL --max-time 20 \
            https://api.github.com/repos/prometheus/node_exporter/releases/latest 2>/dev/null \
            | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' \
            | head -n1)"
    fi

    case "$version" in
        ''|*[!0-9.]*) version="$(ne_latest_version_redirect)" ;;
    esac

    case "$version" in
        ''|*[!0-9.]*) return 1 ;;
    esac

    echo "$version"
}

# Die Umleitung von /releases/latest zeigt auf das neueste Release.
ne_latest_version_redirect() {
    local location

    command -v curl >/dev/null 2>&1 || return 1

    location="$(curl -fsSL --max-time 20 -o /dev/null -w '%{url_effective}' \
        https://github.com/prometheus/node_exporter/releases/latest 2>/dev/null || true)"
    location="${location##*/}"
    location="${location#v}"

    case "$location" in
        ''|*[!0-9.]*) return 1 ;;
    esac

    echo "$location"
}

# Die installierte Version (leer, wenn das Binary nicht lauffähig ist).
ne_installed_version() {
    local version

    [ -x /usr/local/bin/node_exporter ] || return 1
    version="$(/usr/local/bin/node_exporter --version 2>/dev/null | head -n1)"
    version="${version%% *}"
    version="${version#v}"

    case "$version" in
        ''|*[!0-9.]*) return 1 ;;
    esac

    echo "$version"
}

# Prüft die Prüfsumme des geladenen Archivs.
#
# Die Releases liefern eine sha256sums.txt - ohne diese Prüfung wird ein
# Binary als root aus dem Netz geladen und installiert.
ne_verify_checksum() {
    local archive="$1" version="$2" arch="$3"
    local sums expected found

    command -v curl >/dev/null 2>&1 || return 1
    command -v sha256sum >/dev/null 2>&1 || return 1

    sums="$(curl -fsSL --max-time 30 \
        "${NE_RELEASE_URL}/v${version}/sha256sums.txt" 2>/dev/null)" || return 1
    [ -n "$sums" ] || return 1

    expected="$(printf '%s\n' "$sums" \
        | grep -F "node_exporter-${version}.${arch}.tar.gz" \
        | awk '{print $1}' | head -n1)"
    [ -n "$expected" ] || return 1

    found="$(sha256sum "$archive" 2>/dev/null | awk '{print $1}')"
    [ -n "$found" ] || return 1

    if [ "$expected" != "$found" ]; then
        error "Die Prüfsumme des Archivs stimmt nicht überein."
        error "  erwartet: $expected"
        error "  erhalten: $found"
        return 1
    fi

    echo "$found"
    return 0
}

# Erzeugt die systemd-Unit für den Node Exporter
nodeexporter_write_service() {
    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde schreiben: ${NE_SERVICE_FILE}${C_RESET}" >&2
        return 0
    fi

    create_backup "$NE_SERVICE_FILE"

    if ! cat > "$NE_SERVICE_FILE" << 'EOF'
[Unit]
Description=Prometheus Node Exporter
Wants=network-online.target
After=network-online.target
[Service]
User=node_exporter
Group=node_exporter
Type=simple
ExecStart=/usr/local/bin/node_exporter
[Install]
WantedBy=multi-user.target
EOF
    then
        error "Die Unit-Datei ${NE_SERVICE_FILE} konnte nicht geschrieben werden."
        return 1
    fi

    return 0
}

# Die Quelle, von der der Exporter abgefragt werden darf.
#
# Der Exporter liefert sensible Systemmetriken - ohne Beschränkung ist er
# aus dem Internet erreichbar. Bevorzugt wird das NetBird-Netz (dort läuft
# der Prometheus-Server); fehlt es, wird nach einer Quelle gefragt.
ne_source_restriction() {
    local cidr

    if command -v ip >/dev/null 2>&1; then
        cidr="$(ip -o -4 addr show wt0 2>/dev/null | awk '{print $4}' | head -n1)"
        [ -n "$cidr" ] && { echo "$cidr"; return 0; }
    fi

    return 1
}

# Öffnet den Exporter-Port in der aktiven Firewall
nodeexporter_open_firewall() {
    local restriction=""

    if [ "$NON_INTERACTIVE" != "1" ]; then
        if ! ask_value "Von welcher IP bzw. welchem Netz darf der Exporter abgefragt werden? (leer = weltweit)" "" restriction; then
            restriction=""
        fi
    fi

    if [ -z "$restriction" ]; then
        restriction="$(ne_source_restriction || true)"
    fi

    case "$FIREWALL_CMD" in
        ufw)
            if [ -n "$restriction" ]; then
                info "Exporter-Port ${NE_PORT}/tcp wird nur für ${restriction} geöffnet."
                run_cmd ufw allow from "$restriction" to any port "${NE_PORT}/tcp"
            else
                warning "Der Exporter-Port ${NE_PORT}/tcp wird weltweit geöffnet - die Systemmetriken sind dann auch von aussen abrufbar."
                run_cmd ufw allow "${NE_PORT}/tcp"
            fi
            ;;
        firewall-cmd)
            if [ -n "$restriction" ]; then
                info "Exporter-Port ${NE_PORT}/tcp wird nur für ${restriction} geöffnet."
                run_cmd firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=${restriction} port port=${NE_PORT} protocol=tcp accept"
                run_cmd firewall-cmd --reload
            else
                warning "Der Exporter-Port ${NE_PORT}/tcp wird weltweit geöffnet - die Systemmetriken sind dann auch von aussen abrufbar."
                run_cmd firewall-cmd --permanent --add-port="${NE_PORT}/tcp"
                run_cmd firewall-cmd --reload
            fi
            ;;
        *)
            warning "Unbekannte Firewall (${FIREWALL_CMD}) - Port ${NE_PORT}/tcp wurde nicht geöffnet."
            ;;
    esac
}

module_main() {
    local tmpdir url tarball version arch archive_name checksum

    if ! module_switch_enabled INSTALL_NODE_EXPORTER; then
        skip "INSTALL_NODE_EXPORTER ist nicht gesetzt - Node Exporter wird nicht angefasst."
        return 1
    fi

    echo ""
    info "Installiere Prometheus Node Exporter..."

    # Idempotenz: geprüft wird die EIGENE Installation, nicht der
    # Paketmanager. Ein Distributionspaket (prometheus-node-exporter) ist
    # etwas anderes als die eigene Installation - mit der Paketmanager-
    # Prüfung meldete das Modul "bereits installiert", obwohl das Binary
    # fehlte (und umgekehrt).
    if [ -x /usr/local/bin/node_exporter ]; then
        success "Prometheus Node Exporter ist bereits installiert: $(ne_installed_version || echo 'Version unbekannt')"
        debug "Kein erneuter Download - die Datei wird nur bei Bedarf ersetzt."

        if ! nodeexporter_write_service; then
            return 2
        fi
        manage_service daemon-reload
        manage_service enable node_exporter
        if ! manage_service restart node_exporter; then
            error "Der Node-Exporter-Dienst konnte nicht gestartet werden."
            return 2
        fi

        nodeexporter_open_firewall
        success "Prometheus Node Exporter ist aktiv. Port ${NE_PORT}/tcp geöffnet."
        return 0
    fi

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde die aktuellste Version von GitHub laden und nach /usr/local/bin/node_exporter installieren${C_RESET}" >&2
        nodeexporter_write_service
        nodeexporter_open_firewall
        success "Prometheus Node Exporter würde installiert, Port ${NE_PORT}/tcp geöffnet."
        return 0
    fi

    # --- Architektur und Version ermitteln ---
    if ! arch="$(ne_detect_arch)"; then
        error "Die Architektur des Hosts (uname -m) konnte nicht ermittelt werden."
        return 2
    fi

    if ! version="$(ne_latest_version)"; then
        error "Die aktuelle Version des Node Exporters konnte nicht ermittelt werden."
        warning "Ohne Netzwerk oder bei einer API-Drosselung geht das nicht - das Binary wird nicht geladen."
        return 2
    fi

    archive_name="node_exporter-${version}.${arch}.tar.gz"

    # --- Download in ein temporäres Verzeichnis ---
    tmpdir="$(mktemp -d /tmp/node_exporter.XXXXXX)"
    if [ -z "$tmpdir" ] || [ ! -d "$tmpdir" ]; then
        error "Temporäres Verzeichnis konnte nicht angelegt werden."
        return 2
    fi

    url="${NE_RELEASE_URL}/v${version}/${archive_name}"
    tarball="${tmpdir}/${archive_name}"

    info "Lade Node Exporter ${version} (${arch})..."
    # -f: bei einem 404 bricht curl ab - ohne das landet die Fehlerseite im
    # Archiv und die Meldung lautet "Entpacken fehlgeschlagen" statt
    # "Download fehlgeschlagen".
    if ! run_cmd curl -fsSL -o "$tarball" "$url"; then
        rm -rf "$tmpdir"
        error "Download fehlgeschlagen: $url"
        return 2
    fi

    # --- Integrität prüfen ---
    if ! checksum="$(ne_verify_checksum "$tarball" "$version" "$arch")"; then
        rm -rf "$tmpdir"
        error "Die Prüfsumme des Archivs konnte nicht bestätigt werden - die Installation wird abgebrochen."
        return 2
    fi
    success "Prüfsumme bestätigt (${checksum})."

    if ! run_cmd tar -xzf "$tarball" -C "$tmpdir"; then
        rm -rf "$tmpdir"
        error "Entpacken des Archivs fehlgeschlagen."
        return 2
    fi

    if [ ! -f "${tmpdir}/node_exporter-${version}.${arch}/node_exporter" ]; then
        rm -rf "$tmpdir"
        error "Binary node_exporter im Archiv nicht gefunden - Pfadaufbau hat sich geändert."
        return 2
    fi

    if ! run_cmd mv "${tmpdir}/node_exporter-${version}.${arch}/node_exporter" /usr/local/bin/node_exporter; then
        rm -rf "$tmpdir"
        error "node_exporter konnte nicht nach /usr/local/bin installiert werden."
        return 2
    fi

    # Aufräumen, bevor es weitergeht - das Archiv ist nicht mehr gebraucht
    rm -rf "$tmpdir"

    # --- Systembenutzer ---
    # Der Benutzer kann aus einem früheren Lauf schon existieren.
    if ! id -u "$NE_USER" >/dev/null 2>&1; then
        run_cmd useradd --no-create-home --shell /bin/false "$NE_USER"
    else
        debug "Benutzer ${NE_USER} existiert bereits."
    fi

    # Das Binary gehört root - der Dienstbenutzer darf es NICHT ersetzen
    # können. Sonst könnte der Dienst Persistenz erlangen.
    if ! run_cmd chown root:root /usr/local/bin/node_exporter; then
        error "Die Rechte von /usr/local/bin/node_exporter konnten nicht gesetzt werden."
        return 2
    fi
    if ! run_cmd chmod 0755 /usr/local/bin/node_exporter; then
        error "Der Modus von /usr/local/bin/node_exporter konnte nicht gesetzt werden."
        return 2
    fi

    # --- systemd ---
    if ! nodeexporter_write_service; then
        return 2
    fi

    manage_service daemon-reload
    manage_service enable node_exporter
    if ! manage_service start node_exporter; then
        error "Der Node-Exporter-Dienst konnte nicht gestartet werden."
        return 2
    fi

    # --- Firewall ---
    nodeexporter_open_firewall

    success "Prometheus Node Exporter ${version} installiert. Port ${NE_PORT}/tcp geöffnet."
    return 0
}

module_status() {
    local active="inaktiv" version="unbekannt"

    if [ ! -x /usr/local/bin/node_exporter ] && ! command -v node_exporter >/dev/null 2>&1; then
        echo "nicht installiert"
        return 0
    fi

    version="$(ne_installed_version || echo 'unbekannt')"

    manage_service is-active node_exporter >/dev/null 2>&1 && active="aktiv"

    echo "${version}, ${active} auf Port ${NE_PORT}/tcp"
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|ZIELZUSTAND|BEGRUENDUNG" aus und sonst nichts:
# show_audit ruft diese Funktion per $( ) auf, jedes zusaetzliche Output wuerde
# die Tabelle zerreissen.
#
# Geprüft wird exakt das, was module_main erzeugt: das Binary an der
# erwarteten Stelle und der laufende Dienst.
module_audit() {
    local active="inaktiv"

    if ! module_switch_enabled INSTALL_NODE_EXPORTER; then
        echo "info|Node Exporter nicht angefordert|INSTALL_NODE_EXPORTER ist nicht gesetzt"
        return 0
    fi

    if [ ! -x /usr/local/bin/node_exporter ] && ! command -v node_exporter >/dev/null 2>&1; then
        echo "abweichung|INSTALL_NODE_EXPORTER ist gesetzt, /usr/local/bin/node_exporter liegt nicht vor|Binary fehlt"
        return 0
    fi

    manage_service is-active node_exporter >/dev/null 2>&1 && active="aktiv"

    if [ "$active" != "aktiv" ]; then
        echo "abweichung|INSTALL_NODE_EXPORTER ist gesetzt, node_exporter laeuft nicht|Binary vorhanden, Dienst inaktiv"
        return 0
    fi

    echo "ok|Node Exporter aktiv auf Port ${NE_PORT}/tcp"
    return 0
}
