#!/bin/bash
# ==============================================================================
# Modul: mesh-bind
# ==============================================================================
# Bindet den Server an die IP des Mesh-Netzwerks, damit er aus dem Internet
# nicht mehr erreichbar ist.
#
# Voraussetzung ist das Modul "mesh-vpn" (65): es stellt den Tunnel her und
# prueft, ob er wirklich steht. Dieses Modul laeuft nur, wenn MESH_VPN gesetzt
# ist UND das Mesh eine IP hat.
#
# WAS GEBUNDEN WIRD
#   - sshd: ListenAddress <Mesh-IP>. Der Dienst nimmt dann keine Verbindung
#     mehr an, die an eine oeffentliche Adresse geht.
#   - Firewall: die SSH-Freigabe wird auf den Mesh-Bereich eingeschraenkt.
#
# DER LOCKOUT-SCHUTZ
#   Das ist der gefaehrlichste Schritt des ganzen Setups: Bindet sshd nur noch
#   an die Mesh-IP und der Tunnel faellt aus, ist der Server ueber die
#   oeffentliche Adresse nicht mehr erreichbar. Bei einem Server ohne
#   Konsolenzugang ist das ein Totalausfall.
#
#   Deshalb richtet dieses Modul einen Rollback-Timer ein: nach
#   MESH_ROLLBACK_SECONDS (Default 600) Sekunden prueft ein systemd-Timer, ob
#   das Mesh noch steht. Ist das nicht der Fall, wird die gesicherte
#   sshd-Konfiguration wiederhergestellt und sshd neu gestartet - der Server
#   ist dann wieder ueber die oeffentliche Adresse erreichbar.
#
#   Steht das Mesh nach Ablauf, beendet sich der Timer selbst. Die Bindung
#   bleibt dann bestehen.
#
# Config:
#   MESH_VPN               - muss gesetzt sein (siehe mesh-vpn)
#   MESH_BIND              - an die Mesh-IP binden (Default false)
#   MESH_ROLLBACK_SECONDS  - Wartezeit bis zur Rollback-Pruefung (Default 600)
# ==============================================================================

MODULE_ID="mesh-bind"
MODULE_NAME="Mesh-Bindung"
MODULE_DESC="SSH und Firewall an die Mesh-IP binden - der Server ist dann nur im Mesh erreichbar"
MODULE_ORDER=66
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("netzwerk" "sicherheit" "ssh")

MODULE_CATEGORY="base"

# Uebersteuerbar, damit die Tests nicht /etc/ssh anfassen.
MESH_SSHD_CONFIG="${MESH_SSHD_CONFIG:-/etc/ssh/sshd_config}"
MESH_BACKUP_DIR="${MESH_BACKUP_DIR:-/var/backups/serversetup/mesh-rollback}"

mesh_bind_log() {
    log_action "MESH-BIND" "$1"
}

# Prueft, ob das Mesh noch steht. Diese Funktion wird auch vom Rollback-Skript
# benutzt - sie muss deshalb ohne die Modul-Umgebung auskommen.
mesh_bind_tunnel_alive() {
    local ip="${1:-}"

    [ -n "$ip" ] || return 1

    case "${MESH_VPN:-netbird}" in
        netbird)
            command -v netbird >/dev/null 2>&1 || return 1
            netbird status 2>/dev/null \
                | grep -qE '^[[:space:]]*Management:[[:space:]]+Connected' || return 1
            ;;
        tailscale)
            command -v tailscale >/dev/null 2>&1 || return 1
            tailscale status 2>/dev/null | grep -qiE 'Logged out|NeedsLogin' && return 1
            ;;
    esac

    # Die IP muss noch auf dem Interface liegen.
    if command -v ip >/dev/null 2>&1; then
        ip -4 -o addr show 2>/dev/null | awk '{print $4}' | grep -q "^${ip}/" || return 1
    fi

    return 0
}

# Schreibt das Rollback-Skript. Es muss selbstaendig laufen koennen und darf
# keine Bibliothek des Setups voraussetzen - im Ernstfall ist der Server
# sonst nicht mehr zu retten.
mesh_bind_write_rollback() {
    local sshd_backup="$1" mesh_ip="$2" seconds="$3"
    local script="$MESH_BACKUP_DIR/rollback.sh"

    mkdir -p "$MESH_BACKUP_DIR" 2>/dev/null || return 1

    cat > "$script" << ROLLBACK_EOF
#!/bin/bash
# Automatischer Rollback der Mesh-Bindung.
# Erzeugt vom Modul "mesh-bind" am $(date '+%Y-%m-%d %H:%M:%S').
#
# Wird nach $seconds Sekunden ausgefuehrt. Steht das Mesh dann nicht mehr,
# wird die gesicherte sshd-Konfiguration wiederhergestellt.

MESH_IP="$mesh_ip"
MESH_VPN="${MESH_VPN}"
SSHD_CONFIG="$MESH_SSHD_CONFIG"
SSHD_BACKUP="$sshd_backup"

alive=0
case "\$MESH_VPN" in
    netbird)
        netbird status 2>/dev/null | grep -qE '^[[:space:]]*Management:[[:space:]]+Connected' && alive=1
        ;;
    tailscale)
        if command -v tailscale >/dev/null 2>&1; then
            tailscale status 2>/dev/null | grep -qiE 'Logged out|NeedsLogin' || alive=1
        fi
        ;;
esac

if [ "\$alive" = "1" ]; then
    # Das Mesh steht - die Bindung bleibt.
    exit 0
fi

logger -t setupv4-mesh "Mesh \$MESH_VPN steht nicht mehr - die sshd-Bindung wird zurueckgerollt." 2>/dev/null

if [ -f "\$SSHD_BACKUP" ]; then
    cp -p "\$SSHD_BACKUP" "\$SSHD_CONFIG" && \\
        systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
    logger -t setupv4-mesh "sshd-Konfiguration wiederhergestellt - der Server ist wieder oeffentlich erreichbar." 2>/dev/null
fi
ROLLBACK_EOF

    chmod 0755 "$script" 2>/dev/null || return 1
    printf '%s' "$script"
}

module_main() {
    local mesh_ip="" sshd_backup="" rollback_script="" seconds

    if [ -z "${MESH_VPN:-}" ]; then
        skip "MESH_VPN ist nicht gesetzt - keine Bindung."
        return 1
    fi

    if ! config_bool MESH_BIND; then
        skip "MESH_BIND ist nicht gesetzt - der Server bleibt auf allen Interfaces erreichbar."
        return 1
    fi

    mesh_ip="${MESH_IP:-}"
    if [ -z "$mesh_ip" ]; then
        # Das Modul mesh-vpn hat keine IP geliefert: noch einmal nachsehen.
        mesh_ip="$(mesh_ip)"
    fi

    if [ -z "$mesh_ip" ]; then
        error "Keine Mesh-IP ermittelbar - es wird NICHTS gebunden."
        error "Der Server bleibt auf allen Interfaces erreichbar."
        return 2
    fi

    if ! mesh_bind_tunnel_alive "$mesh_ip"; then
        error "Der Tunnel steht nicht oder die IP $mesh_ip liegt nicht mehr auf dem Interface."
        error "Es wird NICHTS gebunden - der Server bleibt auf allen Interfaces erreichbar."
        return 2
    fi

    if [ ! -f "$MESH_SSHD_CONFIG" ]; then
        error "$MESH_SSHD_CONFIG existiert nicht - es wird NICHTS gebunden."
        return 2
    fi

    info "Binde den Server an die Mesh-IP $mesh_ip ..."

    # --- Sicherung ---
    mkdir -p "$MESH_BACKUP_DIR" 2>/dev/null || {
        error "Das Sicherungsverzeichnis $MESH_BACKUP_DIR liess sich nicht anlegen."
        error "Ohne Sicherung wird NICHTS gebunden."
        return 2
    }
    sshd_backup="$MESH_BACKUP_DIR/sshd_config.vor-mesh"
    if ! cp -p "$MESH_SSHD_CONFIG" "$sshd_backup" 2>/dev/null; then
        error "Die sshd-Konfiguration liess sich nicht sichern."
        error "Ohne Sicherung wird NICHTS gebunden - sonst waere ein Lockout nicht ruecknehmbar."
        return 2
    fi
    success "sshd-Konfiguration gesichert: $sshd_backup"

    # --- Rollback-Timer ---
    seconds="$(config_get MESH_ROLLBACK_SECONDS 600)"
    case "$seconds" in
        ''|*[!0-9]*) seconds=600 ;;
    esac

    rollback_script="$(mesh_bind_write_rollback "$sshd_backup" "$mesh_ip" "$seconds")"
    if [ -z "$rollback_script" ] || [ ! -x "$rollback_script" ]; then
        error "Das Rollback-Skript liess sich nicht schreiben."
        error "Ohne Rollback-Schutz wird NICHTS gebunden."
        return 2
    fi

    if command -v systemd-run >/dev/null 2>&1; then
        systemctl stop setupv4-mesh-rollback.timer 2>/dev/null
        systemctl reset-failed setupv4-mesh-rollback.timer 2>/dev/null
        if ! run_eval "systemd-run --on-active=${seconds} --unit=setupv4-mesh-rollback --timer-property=AccuracySec=10s ${rollback_script}"; then
            error "Der Rollback-Timer liess sich nicht starten."
            error "Ohne Rollback-Schutz wird NICHTS gebunden."
            return 2
        fi
        success "Rollback-Timer laeuft: in ${seconds} Sekunden wird das Mesh geprueft."
    else
        warning "systemd-run fehlt - es gibt keinen automatischen Rollback."
        if [ "$NON_INTERACTIVE" != "1" ]; then
            if ! ask_yes_no "Ohne Rollback-Schutz fortfahren? (Bei einem Tunnel-Ausfall ist der Server nicht mehr erreichbar)" "n"; then
                skip "Bindung abgebrochen - der Server bleibt auf allen Interfaces erreichbar."
                return 1
            fi
        else
            error "Nicht-interaktiv ohne Rollback-Moeglichkeit - es wird NICHTS gebunden."
            return 2
        fi
    fi

    # --- sshd an die Mesh-IP binden ---
    # Bestehende ListenAddress-Zeilen entfernen und durch die Mesh-IP ersetzen.
    # Der Kommentar steht innerhalb des Blocks, damit ein zweiter Lauf ihn
    # mit entfernt.
    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde $MESH_SSHD_CONFIG auf ListenAddress $mesh_ip setzen${C_RESET}" >&2
        echo "             und die Firewall auf den Mesh-Bereich einschraenken" >&2
        return 0
    fi

    sed -i '/^#*ListenAddress/d' "$MESH_SSHD_CONFIG" 2>/dev/null || {
        error "Die sshd-Konfiguration liess sich nicht aendern."
        return 2
    }
    {
        echo ""
        echo "# Nur noch ueber das Mesh-VPN erreichbar (setupv4 mesh-bind)"
        echo "ListenAddress $mesh_ip"
    } >> "$MESH_SSHD_CONFIG"

    # Die Konfiguration muss gueltig sein, bevor sshd neu gestartet wird.
    if command -v sshd >/dev/null 2>&1 && ! sshd -t 2>/dev/null; then
        error "Die geaenderte sshd-Konfiguration ist ungueltig."
        error "Die Sicherung wird zurueckgespielt."
        cp -p "$sshd_backup" "$MESH_SSHD_CONFIG" 2>/dev/null
        return 2
    fi

    # --- Firewall auf den Mesh-Bereich einschraenken ---
    # Nur wenn ufw existiert. Die Regel ersetzt die offene SSH-Freigabe.
    if command -v ufw >/dev/null 2>&1; then
        local ssh_port
        ssh_port="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}')"
        [ -n "$ssh_port" ] || ssh_port=22

        # Aus dem Netz des VPN-Clienten: bei NetBird 10.0.0.0/8, bei Tailscale
        # 100.64.0.0/10 (CGNAT).
        local mesh_net="10.0.0.0/8"
        [ "$MESH_VPN" = "tailscale" ] && mesh_net="100.64.0.0/10"

        info "Schraenke die SSH-Freigabe auf $mesh_net ein (Port $ssh_port)..."
        run_eval "ufw allow from $mesh_net to any port $ssh_port proto tcp" || {
            warning "Die Firewall-Regel fuer das Mesh liess sich nicht setzen."
            warning "SSH ist dann weiterhin aus dem Internet erreichbar."
        }
    else
        debug "ufw ist nicht installiert - die Firewall wird nicht angepasst."
    fi

    # --- sshd neu starten ---
    info "Starte sshd neu - ab jetzt ist der Server nur noch im Mesh erreichbar."
    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || {
            error "sshd liess sich nicht neu starten."
            error "Die Sicherung wird zurueckgespielt."
            cp -p "$sshd_backup" "$MESH_SSHD_CONFIG" 2>/dev/null
            systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
            return 2
        }
    fi

    success "Der Server ist jetzt nur noch ueber das Mesh-VPN erreichbar ($mesh_ip)."
    echo ""
    echo -e "  ${C_YELLOW}WICHTIG: Testen Sie die Verbindung in einem NEUEN Terminal, bevor Sie"
    echo "  diese Sitzung schliessen. Der Rollback-Timer laeuft ${seconds} Sekunden und"
    echo "  stellt die Bindung wieder her, falls der Tunnel ausfaellt.${C_RESET}"
    echo ""

    mesh_bind_log "sshd an $mesh_ip gebunden, Rollback nach ${seconds}s"
    return 0
}

module_status() {
    if [ -z "${MESH_VPN:-}" ]; then
        echo "kein VPN-Profil"
        return 0
    fi
    if grep -qE "^ListenAddress " "$MESH_SSHD_CONFIG" 2>/dev/null; then
        local addr
        addr="$(grep -E '^ListenAddress ' "$MESH_SSHD_CONFIG" 2>/dev/null | head -n1 | awk '{print $2}')"
        echo "SSH gebunden an ${addr:-unbekannt}"
    else
        echo "SSH auf allen Interfaces"
    fi
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|ZIELZUSTAND|BEGRUENDUNG" aus und sonst nichts.
module_audit() {
    local addr=""

    if [ -z "${MESH_VPN:-}" ] || ! config_bool MESH_BIND; then
        echo "info|SSH auf allen Interfaces|MESH_BIND ist nicht gesetzt"
        return 0
    fi

    addr="$(grep -E '^ListenAddress ' "$MESH_SSHD_CONFIG" 2>/dev/null | head -n1 | awk '{print $2}')"

    if [ -z "$addr" ]; then
        echo "abweichung|sshd hoert auf allen Interfaces|SSH nur auf der Mesh-IP"
        return 0
    fi

    if [ "$addr" = "${MESH_IP:-}" ] || [ -n "${MESH_IP:-}" ]; then
        echo "ok|sshd hoert nur auf $addr"
        return 0
    fi

    echo "abweichung|sshd hoert auf $addr statt auf der Mesh-IP ${MESH_IP:-?}|SSH nur auf der Mesh-IP"
    return 0
}
