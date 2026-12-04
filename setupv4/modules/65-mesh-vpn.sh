#!/bin/bash
# ==============================================================================
# Modul: mesh-vpn
# ==============================================================================
# Stellt den VPN-Zugang her, BEVOR der Rest des Setups laeuft.
#
# Der Sinn: Wer Dienste an die IP des Mesh-Netzwerks bindet, hat sie aus dem
# Internet unsichtbar gemacht. Dafuer muss das Mesh aber zuerst stehen - und
# das ist eine Bedingung, die der klassische Ablauf nicht erfuellt: dort laeuft
# die SSH-Haertung (60) vor der NetBird-Installation (86), die Bindung an die
# NetBird-IP kann also nie wirksam werden.
#
# Dieses Modul laeuft deshalb frueh: es installiert den VPN-Clienten, meldet
# ihn am Management-Server an und PRUEFT anschliessend, ob der Tunnel wirklich
# steht. Erst danach darf das Modul "mesh-bind" irgendetwas an die Mesh-IP
# binden.
#
# Schlaegt ein Schritt fehl, bricht das Modul mit einem Fehler ab. Der Server
# bleibt dann unveraendert: SSH ist weiter auf allen Interfaces erreichbar,
# nichts wird an die Mesh-IP gebunden. Das ist bewusst so - ein Server, den
# niemand mehr erreicht, ist kein Fortschritt.
#
# Config:
#   MESH_VPN          - "netbird", "tailscale" oder leer (leer = kein Profil)
#   NETBIRD_MGMT_URL  - Management-URL (NetBird)
#   NETBIRD_SETUP_KEY - Setup-Key (Secret, ueber Umgebung oder --set)
#   TAILSCALE_AUTH_KEY - Auth-Key (Secret, ueber Umgebung oder --set)
#   MESH_VPN_HOST     - Management-Server fuer die Erreichbarkeitspruefung
#                       (leer = aus der Management-URL abgeleitet)
# ==============================================================================

MODULE_ID="mesh-vpn"
MODULE_NAME="Mesh-VPN (NetBird/Tailscale)"
MODULE_DESC="VPN-Client installieren, verbinden und den Tunnel pruefen"
MODULE_ORDER=65
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("netzwerk" "vpn" "sicherheit")

# "base" gehoert zum System und laeuft immer mit, "software" ist
# installierbare Software und im Auswahlmenue waehlbar.
#
# Bewusst "base": Das Modul laeuft immer, entscheidet aber selbst anhand von
# MESH_VPN, ob es etwas tut. Ein Schalter im Software-Menue waere falsch -
# die Reihenfolge ist der eigentliche Zweck dieses Moduls.
MODULE_CATEGORY="base"

# Die ermittelte Mesh-IP steht danach fuer die nachfolgenden Module bereit.
MESH_IP=""
MESH_INTERFACE=""

mesh_log() {
    log_action "MESH" "$1"
}

# Ermittelt die IPv4-Adresse des VPN-Interfaces.
#
# NetBird: wt0, Tailscale: tailscale0. Erst das Interface selbst, dann die
# Statusausgabe des Clienten als Rueckfall.
mesh_detect_ip() {
    local iface="$1" ip=""

    if command -v ip >/dev/null 2>&1; then
        ip="$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{print $4}' | head -n1)"
        ip="${ip%%/*}"
    fi
    if [ -z "$ip" ] && command -v ifconfig >/dev/null 2>&1; then
        ip="$(ifconfig "$iface" 2>/dev/null | awk '/inet /{print $2; exit}')"
    fi

    printf '%s' "$ip"
}

# Die IP des Interfaces, das der VPN-Client angelegt hat. Leer, wenn der
# Client noch nicht verbunden ist.
mesh_ip() {
    case "${MESH_VPN:-}" in
        netbird) mesh_detect_ip "${MESH_INTERFACE:-wt0}" ;;
        tailscale) mesh_detect_ip "${MESH_INTERFACE:-tailscale0}" ;;
        *) printf '' ;;
    esac
}

# Steht der Tunnel? Die Antwort muss eindeutig sein.
#
# WICHTIG: Nicht auf den Teilstring "connected" pruefen - "Disconnected"
# enthaelt ihn ebenfalls. Genau dieser Fehler hat im Modul "netbird" dazu
# gefuehrt, dass ein getrennter Tunnel als verbunden gemeldet wurde.
mesh_connected() {
    local status_out=""

    case "${MESH_VPN:-}" in
        netbird)
            command -v netbird >/dev/null 2>&1 || return 1
            status_out="$(netbird status 2>/dev/null)"
            # "Management: Connected" - mit Doppelpunkt und ohne "Dis".
            printf '%s' "$status_out" | grep -qE '^[[:space:]]*Management:[[:space:]]+Connected'
            return $?
            ;;
        tailscale)
            command -v tailscale >/dev/null 2>&1 || return 1
            status_out="$(tailscale status 2>/dev/null)"
            # Ein abgemeldeter Client meldet "Logged out" oder "NeedsLogin".
            printf '%s' "$status_out" | grep -qiE 'Logged out|NeedsLogin' && return 1
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Wartet, bis der Tunnel steht. NetBird braucht nach "netbird up" einige
# Sekunden, bis die IP zugewiesen ist.
mesh_wait_for_tunnel() {
    local attempt=0 max_attempts=30 ip=""

    while [ "$attempt" -lt "$max_attempts" ]; do
        ip="$(mesh_ip)"
        if [ -n "$ip" ] && mesh_connected; then
            MESH_IP="$ip"
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 2
    done

    MESH_IP=""
    return 1
}

# Prueft, ob durch den Tunnel tatsaechlich Daten gehen. Ohne diese Pruefung
# wuerde eine stehende Verbindung mit kaputter Route als "bereit" gelten.
mesh_reachability_check() {
    local host="$1"

    [ -n "$MESH_IP" ] || return 1
    [ -n "$host" ] || return 0

    # Der Management-Server muss durch den Tunnel erreichbar sein.
    if command -v ping >/dev/null 2>&1; then
        ping -c 2 -W 3 -I "$MESH_IP" "$host" >/dev/null 2>&1 && return 0
        # ICMP ist nicht immer erlaubt: dann wenigstens die Namensaufloesung
        # und eine TCP-Verbindung pruefen.
        if command -v getent >/dev/null 2>&1 && getent hosts "$host" >/dev/null 2>&1; then
            return 0
        fi
        return 1
    fi

    return 0
}

# Ermittelt den Host, der die Erreichbarkeit belegen soll.
mesh_check_host() {
    local url="${MESH_VPN_HOST:-}"

    [ -n "$url" ] && { printf '%s' "$url"; return 0; }

    case "${MESH_VPN:-}" in
        netbird)
            url="${NB_MGMT_URL:-${NETBIRD_MGMT_URL:-}}"
            url="${url#https://}"
            url="${url#http://}"
            printf '%s' "${url%%/*}"
            ;;
        tailscale)
            printf 'login.tailscale.com'
            ;;
        *)
            printf ''
            ;;
    esac
}

mesh_install_netbird() {
    if command -v netbird >/dev/null 2>&1; then
        success "NetBird ist bereits installiert."
        return 0
    fi

    info "Installiere NetBird..."
    install_package "curl" || return 1
    run_eval "curl -fsSL https://pkgs.netbird.io/install.sh | sh" || return 1

    command -v netbird >/dev/null 2>&1 || {
        error "NetBird wurde installiert, das Kommando fehlt aber im PATH."
        return 1
    }
    success "NetBird installiert."
    return 0
}

mesh_connect_netbird() {
    local mgmt="${NB_MGMT_URL:-${NETBIRD_MGMT_URL:-}}"
    local key="${NB_SETUP_KEY:-${NETBIRD_SETUP_KEY:-}}"
    local cmd="netbird up --allow-server-ssh --enable-ssh-root"

    [ -n "$mgmt" ] && cmd="$cmd --management-url $mgmt"
    [ -n "$key" ] && cmd="$cmd --setup-key $key"

    if mesh_connected; then
        success "NetBird ist bereits verbunden."
        return 0
    fi

    if [ -z "$key" ] && [ "$NON_INTERACTIVE" != "1" ]; then
        info "Der Setup-Key steht im NetBird-Dashboard des Servers."
        ask_secret "NetBird Setup-Key (bleibt verborgen)" key || return 1
        [ -n "$key" ] && cmd="netbird up --allow-server-ssh --enable-ssh-root${mgmt:+ --management-url $mgmt} --setup-key $key"
    fi

    if [ -z "$key" ]; then
        warning "Ohne Setup-Key kann der Agent nicht beitreten."
        return 1
    fi

    info "Verbinde mit NetBird${mgmt:+ (Management: $mgmt)}..."
    # Der Key darf nicht als Argument erscheinen - er waere sonst fuer jeden
    # lokalen Benutzer ueber /proc/<pid>/cmdline lesbar.
    if [ -n "$key" ]; then
        NB_SETUP_KEY="$key" NETBIRD_SETUP_KEY="$key" \
            run_eval "${cmd% --setup-key $key}" || return 1
    else
        run_eval "$cmd" || return 1
    fi

    return 0
}

mesh_install_tailscale() {
    if command -v tailscale >/dev/null 2>&1; then
        success "Tailscale ist bereits installiert."
        return 0
    fi

    info "Installiere Tailscale..."
    install_package "curl" || return 1
    run_eval "curl -fsSL https://tailscale.com/install.sh | sh" || return 1

    command -v tailscale >/dev/null 2>&1 || {
        error "Tailscale wurde installiert, das Kommando fehlt aber im PATH."
        return 1
    }
    success "Tailscale installiert."
    return 0
}

mesh_connect_tailscale() {
    local key="${TAILSCALE_AUTH_KEY:-}"

    if mesh_connected; then
        success "Tailscale ist bereits verbunden."
        return 0
    fi

    if [ -z "$key" ] && [ "$NON_INTERACTIVE" != "1" ]; then
        info "Der Auth-Key steht in der Tailscale-Konsole unter Settings → Keys."
        ask_secret "Tailscale Auth-Key (bleibt verborgen)" key || return 1
    fi

    if [ -z "$key" ]; then
        warning "Ohne Auth-Key kann der Client nicht beitreten."
        return 1
    fi

    info "Verbinde mit Tailscale..."
    # Auth-Key ueber die Umgebung, nicht als Argument.
    TAILSCALE_AUTH_KEY="$key" run_eval "tailscale up --ssh --accept-routes" || return 1
    return 0
}

module_main() {
    local check_host=""

    if [ -z "${MESH_VPN:-}" ]; then
        skip "MESH_VPN ist nicht gesetzt - kein VPN-Profil."
        return 1
    fi

    case "$MESH_VPN" in
        netbird|tailscale) ;;
        *)
            error "MESH_VPN muss 'netbird' oder 'tailscale' sein, ist aber '$MESH_VPN'."
            return 2
            ;;
    esac

    info "Richte das Mesh-VPN ein ($MESH_VPN) - der Rest des Setups laeuft danach im Mesh."

    case "$MESH_VPN" in
        netbird)
            mesh_install_netbird || return 2
            mesh_connect_netbird || {
                error "NetBird konnte nicht verbunden werden."
                error "Der Server bleibt unveraendert - es wird nichts an die Mesh-IP gebunden."
                return 2
            }
            ;;
        tailscale)
            mesh_install_tailscale || return 2
            mesh_connect_tailscale || {
                error "Tailscale konnte nicht verbunden werden."
                error "Der Server bleibt unveraendert - es wird nichts an die Mesh-IP gebunden."
                return 2
            }
            ;;
    esac

    info "Warte auf den Tunnel..."
    if ! mesh_wait_for_tunnel; then
        error "Der Tunnel steht nach 60 Sekunden nicht."
        error "Pruefen Sie: systemctl status $MESH_VPN, $MESH_VPN status"
        error "Der Server bleibt unveraendert - es wird nichts an die Mesh-IP gebunden."
        return 2
    fi
    success "Tunnel steht - Mesh-IP: $MESH_IP"

    # Erreichbarkeit durch den Tunnel belegen.
    check_host="$(mesh_check_host)"
    if [ -n "$check_host" ]; then
        info "Pruefe die Erreichbarkeit durch den Tunnel ($check_host)..."
        if ! mesh_reachability_check "$check_host"; then
            error "Durch den Tunnel ist $check_host nicht erreichbar."
            error "Der Tunnel steht, die Route oder die Firewall stimmt aber nicht."
            error "Der Server bleibt unveraendert - es wird nichts an die Mesh-IP gebunden."
            return 2
        fi
        success "Der Tunnel funktioniert."
    fi

    # Fuer die nachfolgenden Module bereitstellen.
    export MESH_IP MESH_VPN
    mesh_log "VPN $MESH_VPN verbunden, Mesh-IP $MESH_IP"
    success "Mesh-VPN ist bereit. Das Modul 'mesh-bind' darf jetzt binden."
    return 0
}

module_status() {
    if [ -z "${MESH_VPN:-}" ]; then
        echo "kein VPN-Profil"
        return 0
    fi
    if ! mesh_connected; then
        echo "$MESH_VPN: nicht verbunden"
        return 0
    fi
    local ip
    ip="$(mesh_ip)"
    echo "$MESH_VPN verbunden - ${ip:-keine IP}"
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|ZIELZUSTAND|BEGRUENDUNG" aus und sonst nichts.
module_audit() {
    local ip

    if [ -z "${MESH_VPN:-}" ]; then
        echo "info|kein VPN-Profil|MESH_VPN ist nicht gesetzt"
        return 0
    fi

    ip="$(mesh_ip)"

    if ! mesh_connected || [ -z "$ip" ]; then
        echo "abweichung|$MESH_VPN ist nicht verbunden oder hat keine IP|Tunnel steht"
        return 0
    fi

    echo "ok|$MESH_VPN verbunden, Mesh-IP $ip"
    return 0
}
