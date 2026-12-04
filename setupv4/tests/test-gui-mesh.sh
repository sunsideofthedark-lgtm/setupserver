#!/bin/bash
# ==============================================================================
# setupv4/tests/test-gui-mesh.sh - Web-Oberflaeche und VPN-First-Profil
# ==============================================================================
# Prueft die beiden neuen Bedienwege:
#
#   1. --mesh <netbird|tailscale> setzt das VPN-First-Profil.
#   2. --gui startet die Web-Oberflaeche, die nur auf privaten Adressen
#      lauscht.
#
# Dazu die Schluessel, die config-json.sh an die Oberflaeche meldet: nur
# echte Boolsche Schalter duerfen dort stehen. Ein Textschalter (ZOT_ENDPOINT,
# GIT_SSH_SERVICES, MESH_VPN) oder ein Geheimnis (TAILSCALE_AUTH_KEY) waere
# sonst als "--set NAME=false" in der Argumentliste gelandet - und haette
# entweder den Wert aus der Config-Datei zerstoert oder das Geheimnis
# unter /proc/<pid>/cmdline offengelegt.
#
# Der Server wird nicht gestartet - geprueft wird die JSON-Ausgabe, die
# Grundlage fuer seine Argumente ist.
# ==============================================================================
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

sandbox_setup >/dev/null || { echo "Sandbox konnte nicht erstellt werden"; exit 1; }
trap sandbox_cleanup EXIT

# ==============================================================================
section "CLI: --mesh"
# ==============================================================================

run_setup --mesh netbird --modules system-update --non-interactive --dry-run
assert_exit 0 "$EXIT_CODE" "--mesh netbird laeuft durch"
assert_contains "$OUTPUT" "MESH_VPN=netbird" "--mesh netbird setzt MESH_VPN"
assert_contains "$OUTPUT" "MESH_BIND=true" "--mesh netbird setzt MESH_BIND"

run_setup --mesh tailscale --modules system-update --non-interactive --dry-run
assert_exit 0 "$EXIT_CODE" "--mesh tailscale laeuft durch"
assert_contains "$OUTPUT" "MESH_VPN=tailscale" "--mesh tailscale setzt MESH_VPN"
assert_contains "$OUTPUT" "MESH_BIND=true" "--mesh tailscale setzt MESH_BIND"

run_setup --mesh wireguard --modules system-update --non-interactive --dry-run
assert_exit 2 "$EXIT_CODE" "--mesh mit unbekanntem Wert bricht mit Exit 2 ab"
assert_contains "$OUTPUT" "netbird" "die Fehlermeldung nennt die erlaubten Werte"

run_setup --mesh --modules system-update --non-interactive --dry-run
assert_exit 2 "$EXIT_CODE" "--mesh ohne Wert bricht mit Exit 2 ab"

# --mesh hat denselben Vorrang wie --set: es muss eine Config-Datei
# ueberschreiben, nicht umgekehrt.
cat > "$SANDBOX_DIR/mesh.conf" << 'EOF'
MESH_VPN=""
MESH_BIND=false
EOF
run_setup --config mesh.conf --mesh netbird --modules system-update --non-interactive --dry-run
assert_exit 0 "$EXIT_CODE" "--mesh mit Config laeuft durch"
assert_contains "$OUTPUT" "MESH_VPN=netbird" "--mesh schlaegt die Config-Datei"

# ==============================================================================
section "CLI: --gui und --gui-bind/--gui-port"
# ==============================================================================

run_setup --gui --gui-bind
assert_exit 2 "$EXIT_CODE" "--gui-bind ohne Wert bricht mit Exit 2 ab"

run_setup --gui --gui-port
assert_exit 2 "$EXIT_CODE" "--gui-port ohne Wert bricht mit Exit 2 ab"

run_setup --help
assert_exit 0 "$EXIT_CODE" "--help endet mit Exit 0"
assert_contains "$OUTPUT" "--gui" "die Hilfe nennt --gui"
assert_contains "$OUTPUT" "--mesh" "die Hilfe nennt --mesh"

# Der Start muss an einem gueltigen Pfad liegen - sonst bricht der Aufruf
# mit einer klaren Meldung ab, statt mit "command not found".
run_setup --gui --no-relocate
assert_exit 1 "$EXIT_CODE" "ein Lauf ohne gui/server.py bricht mit Exit 1 ab"
assert_contains "$OUTPUT" "server.py" "die Meldung nennt die fehlende Datei"

# ==============================================================================
section "Config: die Mesh-Schluessel sind bekannt"
# ==============================================================================

cat > "$SANDBOX_DIR/meshkeys.conf" << 'EOF'
MESH_VPN="netbird"
MESH_BIND=true
MESH_ROLLBACK_SECONDS=900
MESH_VPN_HOST="net.example.org"
EOF

run_setup --config meshkeys.conf --modules system-update --non-interactive --dry-run
assert_exit 0 "$EXIT_CODE" "die Mesh-Schluessel werden akzeptiert"
assert_not_contains "$OUTPUT" "Unbekannter Config-Schlüssel" "kein unbekannter Schluessel gemeldet"
assert_contains "$OUTPUT" "MESH_VPN=netbird" "MESH_VPN aus der Config uebernommen"
assert_contains "$OUTPUT" "MESH_ROLLBACK_SECONDS=900" "MESH_ROLLBACK_SECONDS aus der Config uebernommen"

# ==============================================================================
section "GUI-Datenquelle: nur echte Schalter"
# ==============================================================================

json_out="$(SETUP_HOME="$SANDBOX_DIR" bash "$SANDBOX_DIR/gui/config-json.sh" 2>/dev/null)"
assert_eq "0" "$?" "config-json.sh endet mit Exit 0"
assert_contains "$json_out" '"modules"' "die Modulliste ist enthalten"
assert_contains "$json_out" '"values"' "die Wertesammlung ist enthalten"

# Ein Schalter, der ein Text oder eine Zahl erwartet, darf NICHT in den
# Schaltern stehen - er wuerde als "--set NAME=false" das Setup zerstoeren.
for key in MESH_VPN MESH_ROLLBACK_SECONDS ZOT_ENDPOINT GIT_SSH_SERVICES \
           SSH_PORT ADMIN_USER TIMEZONE NODEJS_MAJOR; do
    assert_not_contains "$json_out" "\"$key\": true" "$key wird nicht als Schalter gemeldet"
    assert_not_contains "$json_out" "\"$key\": false" "$key wird nicht als Schalter gemeldet"
done

# Geheimnisse gehoeren weder in die Schalter noch in die Werte - dort
# wuerden sie fuer jeden lokalen Benutzer lesbar.
for key in TAILSCALE_AUTH_KEY NETBIRD_SETUP_KEY ZOT_API_KEY KOMODO_PASSKEY \
           PANGOLIN_SPK OMNISIGHT_TOKEN; do
    assert_not_contains "$json_out" "\"$key\"" "$key wird nicht gemeldet"
done

# Echte Schalter stehen drin.
assert_contains "$json_out" '"INSTALL_DOCKER"' "INSTALL_DOCKER wird als Schalter gemeldet"
assert_contains "$json_out" '"MESH_BIND"' "MESH_BIND wird als Schalter gemeldet"

# Die Wertesammlung traegt die Textschluessel - mit ihrem echten Wert.
assert_contains "$json_out" '"MESH_VPN": ""' "MESH_VPN steht in den Werten"
assert_contains "$json_out" '"MESH_ROLLBACK_SECONDS": "600"' "MESH_ROLLBACK_SECONDS steht in den Werten"

# ==============================================================================
section "GUI-Datenquelle: Werte aus der Config uebernehmen"
# ==============================================================================

mkdir -p "$SANDBOX_DIR/config"
cat > "$SANDBOX_DIR/config/setup.conf" << 'EOF'
MESH_VPN="tailscale"
MESH_BIND=true
MESH_ROLLBACK_SECONDS=1200
EOF

json_out="$(SETUP_HOME="$SANDBOX_DIR" bash "$SANDBOX_DIR/gui/config-json.sh" 2>/dev/null)"
assert_contains "$json_out" '"MESH_VPN": "tailscale"' "MESH_VPN kommt aus der Config"
assert_contains "$json_out" '"MESH_ROLLBACK_SECONDS": "1200"' "MESH_ROLLBACK_SECONDS kommt aus der Config"
assert_contains "$json_out" '"MESH_BIND": true' "MESH_BIND kommt aus der Config"

# ==============================================================================
section "GUI-Server: nur private Adressen"
# ==============================================================================

if command -v python3 >/dev/null 2>&1; then
    out="$(cd "$SANDBOX_DIR" && SETUP_HOME="$SANDBOX_DIR" python3 gui/server.py --bind 0.0.0.0 --port 18443 2>&1)"
    rc=$?
    assert_exit 2 "$rc" "eine oeffentliche Bindung wird verweigert"
    assert_contains "$out" "private" "die Meldung erklaert die Regel"

    out="$(cd "$SANDBOX_DIR" && SETUP_HOME="$SANDBOX_DIR" python3 gui/server.py --bind 8.8.8.8 --port 18443 2>&1)"
    rc=$?
    assert_exit 2 "$rc" "eine oeffentliche IP wird verweigert"
else
    echo "    (python3 fehlt - die Bindungspruefung wird uebersprungen)"
fi

# ==============================================================================
section "TUI: die Taste g startet die Web-Oberflaeche"
# ==============================================================================
# Der TUI bietet die Wahl zwischen den beiden Bedienwegen an. Geprueft wird
# die Verdrahtung: die Taste "g" liefert den Rueckgabewert 2, und setup.sh
# stellt dafuer run_gui bereit.
if grep -q 'g Web-Oberfläche' "$SANDBOX_DIR/lib/tui.sh"; then
    pass "Die Checkliste nennt die Taste fuer die Web-Oberflaeche"
else
    fail "Die Checkliste nennt die Taste fuer die Web-Oberflaeche"
fi

if grep -A4 'g|G)' "$SANDBOX_DIR/lib/tui.sh" | grep -q 'return 2'; then
    pass "Die Taste g liefert den Rueckgabewert 2"
else
    fail "Die Taste g liefert den Rueckgabewert 2"
fi

if grep -q 'run_gui' "$SANDBOX_DIR/setup.sh"; then
    pass "setup.sh stellt run_gui bereit"
else
    fail "setup.sh stellt run_gui bereit"
fi

# Und die Vollbild-Oberflaeche startet sie, wenn sie zurueckgerufen wird.
if grep -q 'tui_select_rc" = "2"' "$SANDBOX_DIR/lib/tui.sh"; then
    pass "Die Oberflaeche wertet den Rueckgabewert 2 aus"
else
    fail "Die Oberflaeche wertet den Rueckgabewert 2 aus"
fi

test_summary
