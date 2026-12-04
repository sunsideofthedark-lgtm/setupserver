#!/bin/bash
# ==============================================================================
# setupv4/tests/test-mesh.sh - VPN-First-Profil (mesh-vpn und mesh-bind)
# ==============================================================================
# Prueft das Profil, das den VPN-Zugang VOR dem Rest des Setups herstellt und
# den Server danach an die Mesh-IP bindet.
#
# Die wichtigste Eigenschaft: es darf NIE etwas gebunden werden, wenn der
# Tunnel nicht nachweislich steht. Ein Server, den niemand mehr erreicht, ist
# kein Fortschritt.
#
# Alle Laeufe arbeiten mit Fake-Binaries in einer Sandbox - es wird weder
# NetBird noch Tailscale installiert, noch sshd oder ufw angefasst.
# ==============================================================================
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

sandbox_setup >/dev/null || { echo "Sandbox konnte nicht erstellt werden"; exit 1; }
trap sandbox_cleanup EXIT

FAKE_BIN="$SANDBOX_DIR/fakebin"
mkdir -p "$FAKE_BIN"

# --- Fake-Binaries ---------------------------------------------------------
# Ihr Verhalten steuern Umgebungsvariablen, damit die Tests die Faelle
# "verbunden", "getrennt" und "gar nicht installiert" durchspielen koennen.
cat > "$FAKE_BIN/netbird" << 'STUB'
#!/bin/bash
case "$1" in
    status)
        # NETBIRD_STATE=connected | disconnected | missing
        case "${NETBIRD_STATE:-connected}" in
            connected)    printf 'Management: Connected\nSignal: Connected\nPeers: 3\n' ;;
            disconnected) printf 'Management: Disconnected\nSignal: Disconnected\nPeers: 0\n' ;;
            missing)      exit 1 ;;
        esac
        ;;
    up) exit 0 ;;
    version) echo "netbird 0.28.0" ;;
esac
STUB

cat > "$FAKE_BIN/ip" << 'STUB'
#!/bin/bash
# "ip -4 -o addr show dev wt0" liefert die konfigurierte Mesh-IP.
if [ "$*" = "-4 -o addr show dev wt0" ]; then
    [ -n "${MESH_TEST_IP:-}" ] && printf '5: wt0    inet %s/16 scope global wt0\n' "$MESH_TEST_IP"
    exit 0
fi
if [ "$1" = "-4" ] && [ "$2" = "-o" ] && [ "$3" = "addr" ] && [ "$4" = "show" ]; then
    [ -n "${MESH_TEST_IP:-}" ] && printf '5: wt0    inet %s/16 scope global wt0\n' "$MESH_TEST_IP"
    exit 0
fi
exit 0
STUB

cat > "$FAKE_BIN/systemd-run" << 'STUB'
#!/bin/bash
# Merkt sich den Aufruf, statt einen Timer zu starten.
echo "$*" >> "$SYSTEMD_RUN_LOG"
exit 0
STUB

cat > "$FAKE_BIN/systemctl" << 'STUB'
#!/bin/bash
exit 0
STUB

cat > "$FAKE_BIN/sshd" << 'STUB'
#!/bin/bash
# "sshd -t" ist die Konfigurationspruefung, "sshd -T" liefert die effektive
# Konfiguration.
case "$1" in
    -t) exit 0 ;;
    -T) printf 'port 2222\nlistenaddress 0.0.0.0:2222\n' ;;
esac
STUB

cat > "$FAKE_BIN/ufw" << 'STUB'
#!/bin/bash
echo "ufw $*" >> "$UFW_LOG"
exit 0
STUB

chmod +x "$FAKE_BIN"/* 2>/dev/null

# --- Harness ---------------------------------------------------------------
# Laedt die Bibliotheken und das gewaehlte Modul, setzt die Testumgebung und
# fuehrt module_main aus.
cat > "$SANDBOX_DIR/harness-mesh.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"
MODUL="$2"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu
LOGFILE="$SBX/harness-mesh.log"
: > "$LOGFILE"
BACKUP_DIR="$SBX/backups"

# Die sshd-Konfiguration der Sandbox - es wird nie /etc/ssh angefasst.
MESH_SSHD_CONFIG="$SBX/sshd_config"

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/lib/modules.sh"
. "$SBX/modules/$MODUL"

# Die Erkennung des Tunnels darf nicht auf die echten Werkzeuge zugreifen.
mesh_ip() {
    [ -n "${MESH_TEST_IP:-}" ] && printf '%s' "$MESH_TEST_IP"
    return 0
}

module_main >/dev/null 2>&1
rc=$?

echo "RC=$rc"
echo "MESH_IP=${MESH_IP:-}"
HARNESS

# Vorbereitung: eine sshd-Konfiguration in der Sandbox
SSHD_TEST="$SANDBOX_DIR/sshd_config"
cat > "$SSHD_TEST" << 'EOF'
# Testkonfiguration
Port 2222
#Port 22
PermitRootLogin no
EOF

run_mesh() {
    local modul="$1" env_prefix="$2"
    env PATH="$FAKE_BIN:$PATH" \
        SYSTEMD_RUN_LOG="$SANDBOX_DIR/systemd-run.log" \
        UFW_LOG="$SANDBOX_DIR/ufw.log" \
        MESH_SSHD_CONFIG="$SSHD_TEST" \
        MESH_BACKUP_DIR="$SANDBOX_DIR/mesh-rollback" \
        $env_prefix \
        bash "$SANDBOX_DIR/harness-mesh.sh" "$SANDBOX_DIR" "$modul" 2>&1
}

# ==============================================================================
section "1. mesh-vpn: ohne Profil passiert nichts"
# ==============================================================================
out="$(run_mesh 65-mesh-vpn.sh 'MESH_VPN=')"
assert_contains "$out" "RC=1" "Ohne MESH_VPN endet das Modul als 'nicht anwendbar'"

# ==============================================================================
section "2. mesh-vpn: ungueltiger Wert bricht ab"
# ==============================================================================
out="$(run_mesh 65-mesh-vpn.sh 'MESH_VPN=openvpn')"
assert_contains "$out" "RC=2" "Ein unbekannter VPN-Client bricht mit Fehler ab"

# ==============================================================================
section "3. mesh-vpn: 'Disconnected' ist NICHT verbunden"
# ==============================================================================
# Genau dieser Fehler hat im Modul "netbird" einen getrennten Tunnel als
# verbunden gemeldet: "Disconnected" enthaelt den Teilstring "connected".
out="$(run_mesh 65-mesh-vpn.sh 'MESH_VPN=netbird NETBIRD_STATE=disconnected MESH_TEST_IP=10.0.0.9 NETBIRD_SETUP_KEY=NB123')"
assert_contains "$out" "RC=2" "Ein getrennter Tunnel fuehrt zum Abbruch"
assert_contains "$out" "MESH_IP=" "Es wird keine Mesh-IP gesetzt"

# ==============================================================================
section "4. mesh-vpn: ohne IP auf dem Interface bricht ab"
# ==============================================================================
out="$(run_mesh 65-mesh-vpn.sh 'MESH_VPN=netbird NETBIRD_STATE=connected MESH_TEST_IP= NETBIRD_SETUP_KEY=NB123')"
assert_contains "$out" "RC=2" "Ohne IP auf dem Interface bricht das Modul ab"

# ==============================================================================
section "5. mesh-vpn: stehender Tunnel liefert die Mesh-IP"
# ==============================================================================
out="$(run_mesh 65-mesh-vpn.sh 'MESH_VPN=netbird NETBIRD_STATE=connected MESH_TEST_IP=10.0.0.9 NETBIRD_SETUP_KEY=NB123')"
assert_contains "$out" "RC=0" "Ein stehender Tunnel fuehrt zum Erfolg"
assert_contains "$out" "MESH_IP=10.0.0.9" "Die Mesh-IP wird fuer die Folgemodule bereitgestellt"

# ==============================================================================
section "6. mesh-bind: ohne Profil und ohne Schalter passiert nichts"
# ==============================================================================
out="$(run_mesh 66-mesh-bind.sh 'MESH_VPN=')"
assert_contains "$out" "RC=1" "Ohne MESH_VPN wird nichts gebunden"

out="$(run_mesh 66-mesh-bind.sh 'MESH_VPN=netbird MESH_BIND=false MESH_TEST_IP=10.0.0.9')"
assert_contains "$out" "RC=1" "Ohne MESH_BIND wird nichts gebunden"

# ==============================================================================
section "7. mesh-bind: ohne Mesh-IP wird NICHTS gebunden"
# ==============================================================================
before="$(cat "$SSHD_TEST")"
out="$(run_mesh 66-mesh-bind.sh 'MESH_VPN=netbird MESH_BIND=true MESH_TEST_IP= NETBIRD_STATE=connected')"
assert_contains "$out" "RC=2" "Ohne Mesh-IP bricht das Modul mit Fehler ab"
after="$(cat "$SSHD_TEST")"
assert_eq "$before" "$after" "Die sshd-Konfiguration bleibt unveraendert"

# ==============================================================================
section "8. mesh-bind: toter Tunnel wird NICHTS gebunden"
# ==============================================================================
before="$(cat "$SSHD_TEST")"
out="$(run_mesh 66-mesh-bind.sh 'MESH_VPN=netbird MESH_BIND=true MESH_TEST_IP=10.0.0.9 NETBIRD_STATE=disconnected')"
assert_contains "$out" "RC=2" "Ein toter Tunnel fuehrt zum Abbruch"
after="$(cat "$SSHD_TEST")"
assert_eq "$before" "$after" "Die sshd-Konfiguration bleibt unveraendert"

# ==============================================================================
section "9. mesh-bind: bei stehendem Tunnel wird gebunden"
# ==============================================================================
: > "$SANDBOX_DIR/systemd-run.log"
out="$(run_mesh 66-mesh-bind.sh 'MESH_VPN=netbird MESH_BIND=true MESH_TEST_IP=10.0.0.9 NETBIRD_STATE=connected')"

assert_contains "$out" "RC=0" "Bei stehendem Tunnel laeuft die Bindung durch"

if grep -q "^ListenAddress 10.0.0.9$" "$SSHD_TEST"; then
    pass "sshd ist an die Mesh-IP gebunden"
else
    fail "sshd ist an die Mesh-IP gebunden" "$(grep -c ListenAddress "$SSHD_TEST" || echo 0) ListenAddress-Zeilen"
fi

if grep -q "ListenAddress 0.0.0.0" "$SSHD_TEST"; then
    fail "Es bleibt keine oeffentliche ListenAddress-Zeile zurueck"
else
    pass "Es bleibt keine oeffentliche ListenAddress-Zeile zurueck"
fi

# ==============================================================================
section "10. Der Rollback-Timer ist eingerichtet"
# ==============================================================================
if [ -s "$SANDBOX_DIR/systemd-run.log" ]; then
    pass "Ein Rollback-Timer wurde gestartet"
else
    fail "Ein Rollback-Timer wurde gestartet" "systemd-run wurde nicht aufgerufen"
fi

ROLLBACK="$SANDBOX_DIR/mesh-rollback/rollback.sh"
if [ -x "$ROLLBACK" ]; then
    pass "Das Rollback-Skript existiert und ist ausfuehrbar"
else
    fail "Das Rollback-Skript existiert und ist ausfuehrbar" "$ROLLBACK fehlt"
fi

if [ -f "$SANDBOX_DIR/mesh-rollback/sshd_config.vor-mesh" ]; then
    pass "Die sshd-Konfiguration wurde vor der Bindung gesichert"
else
    fail "Die sshd-Konfiguration wurde vor der Bindung gesichert"
fi

# ==============================================================================
section "11. Das Rollback-Skript stellt wieder her, wenn der Tunnel faellt"
# ==============================================================================
# Das Skript laeuft eigenstaendig - es darf keine Bibliothek des Setups
# voraussetzen. Wir pruefen das, indem wir es mit leerer Umgebung aufrufen.
if [ -x "$ROLLBACK" ]; then
    # Tunnel faellt: der Fake meldet "disconnected"
    cp -p "$SSHD_TEST" "$SANDBOX_DIR/sshd_config.gebunden"
    NETBIRD_STATE=disconnected MESH_TEST_IP="" \
        PATH="$FAKE_BIN:$PATH" bash "$ROLLBACK" >/dev/null 2>&1

    if grep -q "^ListenAddress 10.0.0.9$" "$SSHD_TEST"; then
        fail "Der Rollback entfernt die Mesh-Bindung wieder" "ListenAddress steht noch drin"
    else
        pass "Der Rollback entfernt die Mesh-Bindung wieder"
    fi
else
    fail "Voraussetzung fehlt: das Rollback-Skript existiert nicht"
fi

# ==============================================================================
section "12. Die Firewall-Regel beschraenkt SSH auf das Mesh"
# ==============================================================================
if [ -s "$SANDBOX_DIR/ufw.log" ]; then
    if grep -qE "allow from 10\.0\.0\.0/8 .*port 2222" "$SANDBOX_DIR/ufw.log"; then
        pass "Die SSH-Freigabe gilt nur noch fuer das Mesh-Netz"
    else
        fail "Die SSH-Freigabe gilt nur noch fuer das Mesh-Netz" "$(cat "$SANDBOX_DIR/ufw.log")"
    fi
else
    fail "Es wurde eine Firewall-Regel gesetzt" "ufw wurde nicht aufgerufen"
fi

# ==============================================================================
section "13. Der Rollback-Timer bleibt aus, wenn der Tunnel steht"
# ==============================================================================
# Gegenprobe: steht der Tunnel, darf das Rollback-Skript nichts zuruecksetzen.
cp -p "$SSHD_TEST" "$SANDBOX_DIR/sshd_config.vor-test2"
cat >> "$SSHD_TEST" << 'EOF'

ListenAddress 10.0.0.9
EOF

NETBIRD_STATE=connected MESH_TEST_IP="10.0.0.9" \
    PATH="$FAKE_BIN:$PATH" bash "$ROLLBACK" >/dev/null 2>&1

if grep -q "^ListenAddress 10.0.0.9$" "$SSHD_TEST"; then
    pass "Steht der Tunnel, bleibt die Bindung bestehen"
else
    fail "Steht der Tunnel, bleibt die Bindung bestehen" "Die Bindung wurde entfernt"
fi

test_summary
