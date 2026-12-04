#!/bin/bash
# ==============================================================================
# Modul: crowdsec
# ==============================================================================
# Installiert die CrowdSec Security Engine samt Firewall-Bouncer und richtet die
# Collections ein, die auf diesem Server Sinn ergeben.
#
# Die sshd-Collection ist Pflicht: ohne sie gibt es KEINE Erkennung von
# SSH-Bruteforce-Angriffen - die Docker- und NGINX-Collections erkennen
# nichts auf dem SSH-Port. Ebenso braucht die Engine eine Acquisition, also
# eine Quelle, aus der sie die Logzeilen liest; ohne sie bleiben die Logs
# unberuehrt.
#
# Hinweis: Der Firewall-Bouncer ist distributionabhängig. Der Paketname
# "crowdsec-firewall-bouncer-iptables" existiert auf Debian/Ubuntu; auf
# RPM-Distributionen muss der Bouncer über das CrowdSec-Repository bezogen
# werden. Ein Fehlschlag wird gemeldet - und die Erfolgsmeldung des Moduls
# sagt dann auch, dass der Bouncer fehlt.
#
# Config:
#   INSTALL_CROWDSEC - CrowdSec installieren/konfigurieren (Default false)
# ==============================================================================

MODULE_ID="crowdsec"
MODULE_NAME="CrowdSec"
MODULE_DESC="Installiert CrowdSec Security Engine mit Firewall-Bouncer und Collections"
MODULE_ORDER=88
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("sicherheit")

# "base" gehoert zum System und laeuft immer mit, "software" ist
# installierbare Software und im Auswahlmenue waehlbar.
MODULE_CATEGORY="software"
MODULE_SWITCH="INSTALL_CROWDSEC"

CROWDSEC_INSTALL_URL="https://install.crowdsec.net"

# Verzeichnis der Acquiring-Dateien (die Quellen, aus denen CrowdSec liest).
CROWDSEC_ACQUIS_DIR="/etc/crowdsec/acquis.d"

# Die Collection, ohne die es keine SSH-Erkennung gibt.
CROWDSEC_SSHD_COLLECTION="crowdsecurity/sshd"

# Installiert eine Collection - ein Fehlschlag ist nicht kritisch, die Engine
# läuft auch ohne sie. Deshalb wird das Ergebnis nur protokolliert.
crowdsec_install_collection() {
    local collection="$1"

    if ! command -v cscli >/dev/null 2>&1; then
        debug "cscli nicht vorhanden - Collection ${collection} wird übersprungen."
        return 1
    fi

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] cscli collections install ${collection}${C_RESET}" >&2
        return 0
    fi

    if cscli collections install "$collection" 2>/dev/null; then
        debug "Collection installiert: ${collection}"
        return 0
    fi

    warning "Collection konnte nicht installiert werden: ${collection}"
    return 1
}

# Ist die Collection installiert?
# Rückgabe: 0 = ja, 1 = nein, 2 = nicht prüfbar
crowdsec_has_collection() {
    local collection="$1" list

    command -v cscli >/dev/null 2>&1 || return 2

    list="$(cscli collections list -o raw 2>/dev/null)" || return 2
    printf '%s\n' "$list" | grep -q "^${collection}\$"
}

# Legt die Acquiring-Dateien an.
#
# Ohne Acquisition hat die Engine keine Quelle: die Logzeilen werden nicht
# gelesen und es gibt keine Erkennungen - die Collections allein bringen
# nichts.
crowdsec_write_acquisitions() {
    local dir="$1"
    local written=0

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde Acquiring-Dateien in ${dir} anlegen${C_RESET}" >&2
        return 0
    fi

    if ! mkdir -p "$dir"; then
        error "Das Verzeichnis ${dir} konnte nicht angelegt werden."
        return 1
    fi

    # --- SSH ---
    if [ -f /var/log/auth.log ]; then
        if ! cat > "${dir}/setupv4-sshd.yaml" << 'EOF'
filename: /var/log/auth.log
labels:
  type: syslog
EOF
        then
            error "Die Acquiring-Datei für SSH konnte nicht geschrieben werden."
        else
            written=$((written + 1))
        fi
    else
        # Ohne auth.log (systemd-only) kommt das Log aus dem Journal.
        if ! cat > "${dir}/setupv4-sshd.yaml" << 'EOF'
journalctl_filters:
  - journalctl -t sshd
labels:
  type: syslog
EOF
        then
            error "Die Acquiring-Datei für SSH konnte nicht geschrieben werden."
        else
            written=$((written + 1))
        fi
    fi

    # --- NGINX ---
    if [ -f /var/log/nginx/access.log ]; then
        if ! cat > "${dir}/setupv4-nginx.yaml" << 'EOF'
filename: /var/log/nginx/access.log
labels:
  type: nginx
EOF
        then
            error "Die Acquiring-Datei für NGINX konnte nicht geschrieben werden."
        else
            written=$((written + 1))
        fi
    fi

    if [ "$written" -gt 0 ]; then
        success "Acquiring-Dateien angelegt (${written} in ${dir})."
    else
        warning "Es konnte keine Acquiring-Datei angelegt werden - CrowdSec hat damit keine Quelle."
    fi

    return 0
}

# Gibt es eine Acquisition für die SSH-Logs?
crowdsec_sshd_acquisition_present() {
    local list

    if [ -f "${CROWDSEC_ACQUIS_DIR}/setupv4-sshd.yaml" ]; then
        return 0
    fi

    command -v cscli >/dev/null 2>&1 || return 1

    list="$(cscli acquis list -o raw 2>/dev/null)" || return 1
    printf '%s\n' "$list" | grep -qi 'sshd'
}

module_main() {
    local bouncer_ok=0
    local collection_missing=""
    local bouncer_hint_shown=0

    if ! module_switch_enabled INSTALL_CROWDSEC; then
        skip "INSTALL_CROWDSEC ist nicht gesetzt - CrowdSec wird nicht angefasst."
        return 1
    fi

    echo ""
    info "Installiere CrowdSec Security Engine..."
    log_action "CROWDSEC" "Starting CrowdSec installation"

    if ! is_package_installed "crowdsec" "crowdsec"; then
        # --- Neuinstallation ---
        info "Füge CrowdSec Repository hinzu..."

        if ! install_package "curl"; then
            return 2
        fi

        if [ "$DRY_RUN" = "1" ]; then
            echo -e "${C_MAGENTA}[DRY-RUN] curl -s ${CROWDSEC_INSTALL_URL} | sh${C_RESET}" >&2
        elif ! run_eval "curl -s '${CROWDSEC_INSTALL_URL}' | sh"; then
            error "Installation über ${CROWDSEC_INSTALL_URL} fehlgeschlagen."
            log_action "CROWDSEC" "Repository installation failed"
            return 2
        fi

        run_eval "$PKG_UPDATE" || true

        info "Installiere CrowdSec Security Engine und Firewall-Bouncer..."
        if ! install_package "crowdsec"; then
            log_action "CROWDSEC" "Installation of crowdsec failed"
            return 2
        fi

        # Fehlschlag ist nicht fatal - die Engine läuft auch ohne Bouncer.
        # Der Erfolg wird aber danach an den tatsächlichen Zustand
        # gekoppelt: ohne Bouncer darf der Lauf nicht als "Bouncer
        # erfolgreich installiert" gemeldet werden.
        if install_package "crowdsec-firewall-bouncer-iptables"; then
            bouncer_ok=1
        else
            warning "Firewall-Bouncer konnte nicht als Paket installiert werden (RPM-Distribution?)."
            bouncer_hint_shown=1
        fi

        manage_service enable crowdsec 2>/dev/null || true
        manage_service start crowdsec 2>/dev/null || true
    else
        # --- CrowdSec ist bereits vorhanden ---
        warning "CrowdSec ist bereits installiert."

        # Ein Bouncer kann auch nachträglich fehlen - dann wird er hier
        # nachinstalliert.
        if command -v cscli >/dev/null 2>&1 \
            && [ "$(cscli bouncers list -o raw 2>/dev/null | grep -c .)" = "0" ]; then
            warning "Es ist kein Firewall-Bouncer registriert."
            if install_package "crowdsec-firewall-bouncer-iptables"; then
                bouncer_ok=1
            else
                bouncer_hint_shown=1
            fi
        else
            bouncer_ok=1
        fi
    fi

    if [ "$bouncer_hint_shown" = "1" ]; then
        warning "Der Bouncer muss aus dem CrowdSec-Repository bezogen werden:"
        echo "     cscli bouncers install crowdsecurity/firewall-bouncer-iptables"
        echo "     cscli bouncers add <name> -t iptables"
    fi

    # --- Collections und Acquiring ---
    if command -v cscli >/dev/null 2>&1; then
        info "Installiere CrowdSec Collections..."

        # Die sshd-Collection ist Pflicht - ohne sie gibt es keine
        # SSH-Bruteforce-Erkennung.
        if ! crowdsec_install_collection "$CROWDSEC_SSHD_COLLECTION"; then
            collection_missing="${collection_missing:+$collection_missing, }$CROWDSEC_SSHD_COLLECTION"
        fi

        if command -v docker >/dev/null 2>&1; then
            crowdsec_install_collection "crowdsecurity/docker" \
                || collection_missing="${collection_missing:+$collection_missing, }crowdsecurity/docker"
        fi
        if is_package_installed "nginx" "nginx"; then
            crowdsec_install_collection "crowdsecurity/nginx" \
                || collection_missing="${collection_missing:+$collection_missing, }crowdsecurity/nginx"
        fi

        # Ohne Acquisition hat die Engine keine Quelle.
        crowdsec_write_acquisitions "$CROWDSEC_ACQUIS_DIR"

        manage_service reload crowdsec 2>/dev/null || true
    else
        warning "cscli ist nicht verfügbar - es werden keine Collections eingerichtet."
        collection_missing="$CROWDSEC_SSHD_COLLECTION"
    fi

    if [ -n "$collection_missing" ]; then
        warning "Nicht installierte Collections: ${collection_missing}"
    fi

    # Die Erfolgsmeldung sagt genau das, was tatsächlich erreicht wurde.
    if [ "$bouncer_ok" = "1" ] && [ -z "$collection_missing" ]; then
        success "✅ CrowdSec und Firewall-Bouncer installiert und konfiguriert."
        log_action "CROWDSEC" "CrowdSec installed successfully"
    elif [ "$bouncer_ok" = "1" ]; then
        success "✅ CrowdSec installiert und konfiguriert - der Firewall-Bouncer ist vorhanden."
        warning "Nicht vollständig: ${collection_missing} fehlt."
        log_action "CROWDSEC" "CrowdSec installed, collections incomplete"
    else
        success "✅ CrowdSec installiert und konfiguriert."
        warning "Der Firewall-Bouncer fehlt - ohne ihn blockiert die Engine nichts."
        log_action "CROWDSEC" "CrowdSec installed, bouncer missing"
    fi

    return 0
}

module_status() {
    if ! command -v cscli >/dev/null 2>&1; then
        echo "nicht installiert"
        return 0
    fi

    local collections="-"
    collections="$(cscli collections list -o raw 2>/dev/null | grep -c '^crowdsecurity/')"
    [ -z "$collections" ] && collections="0"

    echo "installiert, ${collections} CrowdSec-Collections"
}

# Ziel: CrowdSec ist installiert, ein Firewall-Bouncer ist registriert, die
# sshd-Collection ist vorhanden und eine Acquisition liefert die SSH-Logs.
#
# Ohne Bouncer blockiert die Engine nichts, ohne sshd-Collection gibt es
# keine SSH-Erkennung und ohne Acquisition werden die Logs nicht gelesen -
# "irgendeine Collection" reicht nicht.
module_audit() {
    local bouncers collections missing=""

    if ! module_switch_enabled INSTALL_CROWDSEC; then
        echo "info|CrowdSec mit Bouncer, sshd-Collection und Acquiring|INSTALL_CROWDSEC ist nicht gesetzt"
        return 0
    fi

    if ! command -v cscli >/dev/null 2>&1; then
        echo "abweichung|CrowdSec ist nicht installiert (kein cscli)|CrowdSec mit Bouncer, sshd-Collection und Acquiring"
        return 0
    fi

    bouncers="$(cscli bouncers list -o raw 2>/dev/null | grep -c .)"
    collections="$(cscli collections list -o raw 2>/dev/null | grep -c '^crowdsecurity/')"

    [ "${bouncers:-0}" -gt 0 ] || missing="kein Firewall-Bouncer registriert"
    [ "${collections:-0}" -gt 0 ] || missing="${missing:+$missing, }keine Collections installiert"

    if ! crowdsec_has_collection "$CROWDSEC_SSHD_COLLECTION"; then
        missing="${missing:+$missing, }die Collection ${CROWDSEC_SSHD_COLLECTION} fehlt"
    fi

    if ! crowdsec_sshd_acquisition_present; then
        missing="${missing:+$missing, }keine Acquisition für die SSH-Logs"
    fi

    if [ -z "$missing" ]; then
        echo "ok|CrowdSec mit $bouncers Bouncer(s), $collections Collections und SSH-Erkennung"
    else
        echo "abweichung|$missing|CrowdSec mit Bouncer, sshd-Collection und Acquiring"
    fi
    return 0
}
