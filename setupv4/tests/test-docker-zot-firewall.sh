#!/bin/bash
# ==============================================================================
# setupv4/tests/test-docker-zot-firewall.sh - Docker, Zot und Firewall
# ==============================================================================
# Diese Tests halten die Korrekturen aus der unabhängigen Durchsicht fest:
#
#   A1  Die Firewall ermittelt den SSH-Port vom laufenden Daemon - der
#       Config-Wert ist nur ein Vorschlag, und 22 wird nur blockiert, wenn
#       nachweislich ein anderer SSH-Port läuft.
#   A2  Firewall und Fail2Ban verwenden denselben SSH-Port.
#   A6  Eine ungültige daemon.json führt zum Abbruch (Exit 2) - die kaputte
#       Datei bleibt liegen und es wird kein Erfolg gemeldet.
#   A7  Der Docker-Daemon wird nur neu gestartet, wenn sich die daemon.json
#       tatsächlich geändert hat.
#   A8  Eine fremde hosts.toml wird beim Rückbau wiederhergestellt, nicht
#       gelöscht.
#   A9  Die Mirror-Verifikation läuft je Registry - nur der defekte Mirror
#       wird zurückgerollt.
#   B1/B2  Der Portvergleich ist exakt und normalisiert "port" zu "port/tcp".
#   B3  Die DOCKER-USER-Duplikatprüfung bezieht das Interface ein.
#   B5/B6  Der Docker-Port-Audit misst denselben Zustand wie module_main.
#   B7/B8  Ein defektes ufw wird nicht als "aktiv" gemeldet.
#   B10  Nach ufw enable/reload wird Fail2Ban neu gestartet; das Fail2Ban-
#       Audit prüft die Ketten.
#   B12  CrowdSec installiert die sshd-Collection und legt eine Acquisition an.
#   B14-B17  Der Node Exporter ermittelt Version und Architektur, prüft die
#       Prüfsumme und gehört root.
#   B21  NGINX wird auch im Zweig "bereits installiert" gestartet.
#   B23  Die modprobe-Datei des ZFS-Moduls wird nicht überschrieben.
#
# Das Wirtssystem wird nicht verändert: alle externen Befehle sind
# Fake-Binaries (PATH-Shadowing), alle Dateipfade zeigen in die Sandbox.
# ==============================================================================
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# Ein sauberer Linux-PATH: unter WSL haengen sonst die Windows-Verzeichnisse
# an PATH - dort liegen Programme mit anderen Namen und Optionen.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

sandbox_setup >/dev/null || { echo "Sandbox konnte nicht erstellt werden"; exit 1; }
trap sandbox_cleanup EXIT

BASE_PATH="$PATH"

FAKE_BIN="$SANDBOX_DIR/fakebin"
mkdir -p "$FAKE_BIN"

# Verzeichnisse der Sandbox - dort landen alle Dateien, die die Module
# schreiben würden.
SBX_BACKUPS="$SANDBOX_DIR/backups"
SBX_CERTS="$SANDBOX_DIR/certs.d"
SBX_JAIL_D="$SANDBOX_DIR/jail.d"
SBX_JAIL_CONF="$SANDBOX_DIR/jail.conf"
SBX_ACQUIS="$SANDBOX_DIR/acquis.d"
SBX_SSH_DIR="$SANDBOX_DIR/ssh"
SBX_SSH_D="$SBX_SSH_DIR/sshd_config.d"
SBX_UFW_DEFAULTS="$SANDBOX_DIR/ufw-defaults"
SBX_DOCKER_JSON="$SANDBOX_DIR/docker/daemon.json"
SBX_ZFS_CONF="$SANDBOX_DIR/zfs.conf"
SBX_NE_SERVICE="$SANDBOX_DIR/node_exporter.service"

mkdir -p "$SBX_BACKUPS" "$SBX_CERTS" "$SBX_JAIL_D" "$SBX_ACQUIS" \
         "$SBX_SSH_D" "$SANDBOX_DIR/docker"
printf 'IPV6=yes\n' > "$SBX_UFW_DEFAULTS"

# --- Fake-Binaries -------------------------------------------------------

# Fake-ufw: protokolliert jeden Aufruf und meldet einen vorgegebenen
# Zustand. UFW_FAKE_RULES enthält die Regeln im Format von "ufw status".
cat > "$FAKE_BIN/ufw" << 'STUB'
#!/bin/bash
echo "ufw $*" >> "${UFW_CALL_LOG:-/dev/null}"

case "$1" in
    status)
        case "${UFW_FAKE_STATE:-active}" in
            active)
                echo "Status: active"
                # UFW_FAKE_RULES kann der Inhalt der Regeln sein oder ein
                # Pfad auf eine Datei - beides wird ausgegeben.
                if [ -n "${UFW_FAKE_RULES:-}" ] && [ -f "${UFW_FAKE_RULES}" ]; then
                    cat "${UFW_FAKE_RULES}"
                else
                    printf '%s\n' "${UFW_FAKE_RULES:-}"
                fi
                ;;
            inactive)
                echo "Status: inactive"
                ;;
            empty)
                # Ein Fehler: die Ausgabe bleibt leer. Genau daran muss das
                # Modul einen unbekannten Zustand erkennen.
                ;;
        esac
        ;;
    --version)
        echo "ufw 0.36"
        ;;
esac
exit "${UFW_FAKE_RC:-0}"
STUB

# Fake-ss: liefert die vorgegebenen Listening-Sockets.
cat > "$FAKE_BIN/ss" << 'STUB'
#!/bin/bash
cat "${FAKE_SS_OUTPUT:-/dev/null}"
STUB

# Fake-sshd: "sshd -T" liefert die vorgegebene wirksame Konfiguration.
cat > "$FAKE_BIN/sshd" << 'STUB'
#!/bin/bash
if [ "$1" = "-T" ]; then
    cat "${FAKE_SSHD_T_OUTPUT:-/dev/null}"
fi
exit 0
STUB

# Fake-ip: kein Routing, kein wt0-Interface.
cat > "$FAKE_BIN/ip" << 'STUB'
#!/bin/bash
cat "${FAKE_IP_OUTPUT:-/dev/null}"
exit 0
STUB

# Fake-iptables: liefert die vorgegebenen Chains.
cat > "$FAKE_BIN/iptables" << 'STUB'
#!/bin/bash
echo "iptables $*" >> "${IPTABLES_CALL_LOG:-/dev/null}"
case "$1" in
    -S)
        if [ "$2" = "DOCKER-USER" ]; then
            cat "${FAKE_IPTABLES_DOCKER_USER:-/dev/null}"
        else
            cat "${FAKE_IPTABLES_ALL:-/dev/null}"
        fi
        ;;
esac
exit 0
STUB

# Fake-docker: meldet den containerd-Snapshotter und die vorgegebenen
# veroeffentlichten Ports. FAKE_DOCKER_PULL_FAIL_PATTERNS listet Images, bei
# denen der Pull fehlschlagen soll (exakter Vergleich).
cat > "$FAKE_BIN/docker" << 'STUB'
#!/bin/bash
echo "docker $*" >> "${DOCKER_CALL_LOG:-/dev/null}"

case "$1" in
    info)
        is_backend=0
        for arg in "$@"; do
            case "$arg" in
                *FirewallBackend*) is_backend=1 ;;
            esac
        done
        if [ "$is_backend" = "1" ]; then
            printf '%s\n' "${FAKE_DOCKER_FIREWALL_BACKEND:-iptables}"
        else
            printf '%s\n' "${FAKE_DOCKER_DRIVER_STATUS:-io.containerd.snapshotter.v1}"
        fi
        exit 0
        ;;
    ps)
        printf '%s\n' "${FAKE_DOCKER_PUBLISHED:-}"
        exit 0
        ;;
    pull)
        for pattern in ${FAKE_DOCKER_PULL_FAIL_PATTERNS:-}; do
            if [ "$2" = "$pattern" ]; then
                echo "Error response from daemon: pull access denied" >&2
                exit 1
            fi
        done
        exit 0
        ;;
esac
exit 0
STUB

# Fake-systemctl: protokolliert die Dienststeuerung.
cat > "$FAKE_BIN/systemctl" << 'STUB'
#!/bin/bash
echo "systemctl $*" >> "${SYSTEMCTL_CALL_LOG:-/dev/null}"
exit 0
STUB

# Fake-cscli: CrowdSec-Befehle.
cat > "$FAKE_BIN/cscli" << 'STUB'
#!/bin/bash
echo "cscli $*" >> "${CSCLI_CALL_LOG:-/dev/null}"
case "$1 $2" in
    "collections list")
        cat "${FAKE_CROWD_SEC_COLLECTIONS:-/dev/null}"
        ;;
    "bouncers list")
        cat "${FAKE_CROWD_SEC_BOUNCERS:-/dev/null}"
        ;;
    "acquis list")
        cat "${FAKE_CROWD_SEC_ACQUIS:-/dev/null}"
        ;;
esac
exit 0
STUB

# Fake-fail2ban-server: Fail2Ban gilt damit als installiert.
cat > "$FAKE_BIN/fail2ban-server" << 'STUB'
#!/bin/bash
exit 0
STUB

# Fake-crowdsec: Paketprüfung.
cat > "$FAKE_BIN/crowdsec" << 'STUB'
#!/bin/bash
exit 0
STUB

# Fake-nginx: NGINX gilt damit als installiert.
cat > "$FAKE_BIN/nginx" << 'STUB'
#!/bin/bash
case "$1" in
    -v) echo "nginx version: nginx/1.24.0" >&2 ;;
esac
exit 0
STUB

# Werkzeuge der Monitoring-Liste (inklusive der DB-Clients).
for tool in htop iotop nethogs ncdu tmux git zip psql mariadb; do
    cat > "$FAKE_BIN/$tool" << 'STUB'
#!/bin/bash
exit 0
STUB
done

# Fake-uname: meldet eine vorgegebene Architektur.
REAL_UNAME="$(command -v uname)"
cat > "$FAKE_BIN/uname" << STUB
#!/bin/bash
if [ "\$1" = "-m" ]; then
    echo "\${FAKE_UNAME_MACHINE:-x86_64}"
    exit 0
fi
exec "$REAL_UNAME" "\$@"
STUB

# Fake-curl: die GitHub-API, die Prüfsummenliste und der Download.
cat > "$FAKE_BIN/curl" << 'STUB'
#!/bin/bash
url=""
out=""
prev=""
for arg in "$@"; do
    case "$arg" in
        http://*|https://*) url="$arg" ;;
    esac
    if [ "$prev" = "-o" ]; then out="$arg"; fi
    prev="$arg"
done

echo "curl $*" >> "${CURL_CALL_LOG:-/dev/null}"

case "$url" in
    *api.github.com*)
        printf '%s\n' "${FAKE_GITHUB_LATEST_JSON:-}"
        ;;
    *sha256sums.txt*)
        printf '%s\n' "${FAKE_SHA256SUMS:-}"
        ;;
    *)
        if [ -n "$out" ]; then
            printf '%s' "${FAKE_ARCHIVE_CONTENT:-dummy}" > "$out"
        fi
        ;;
esac
exit 0
STUB

# Fake-tar: entpackt ein Archiv mit dem erwarteten Aufbau.
cat > "$FAKE_BIN/tar" << 'STUB'
#!/bin/bash
dest=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-C" ]; then dest="$arg"; fi
    prev="$arg"
done

if [ -n "$dest" ]; then
    mkdir -p "${dest}/${FAKE_ARCHIVE_DIR:-node_exporter-1.13.1.linux-amd64}"
    printf '#!/bin/bash\nexit 0\n' \
        > "${dest}/${FAKE_ARCHIVE_DIR:-node_exporter-1.13.1.linux-amd64}/node_exporter"
fi
exit 0
STUB

# Fake-mv/chown/chmod/useradd: sie protokollieren nur.
for tool in mv chown chmod useradd; do
    cat > "$FAKE_BIN/$tool" << 'STUB'
#!/bin/bash
echo "$(basename "$0") $*" >> "${SYSFILE_CALL_LOG:-/dev/null}"
exit 0
STUB
done

chmod +x "$FAKE_BIN"/*

# --- Harness --------------------------------------------------------------
# Führt ein Modul in einem eigenen Prozess aus und liefert dessen Ausgabe
# sowie den Rückgabewert.
cat > "$SANDBOX_DIR/harness.sh" << 'HARNESS'
#!/bin/bash
# Aufruf: harness.sh <setup-dir> <moduldatei> "<kommando>" [KEY=WERT ...]
SETUP_DIR="$1"
MODULE_FILE="$2"
CMD="$3"
shift 3

export SETUP_DIR
export LOGFILE="${LOGFILE:-${TMPDIR:-/tmp}/setupv4-dzf.log}"
export DRY_RUN="${DRY_RUN:-0}"
export NON_INTERACTIVE="${NON_INTERACTIVE:-1}"
export DEBUG=0
export SERVICE_MANAGER="systemctl"
export FIREWALL_CMD="${FIREWALL_CMD:-ufw}"
export BACKUP_DIR="${BACKUP_DIR:-${TMPDIR:-/tmp}/setupv4-dzf-backups}"

MODULES_DIR="$SETUP_DIR/modules"

# shellcheck disable=SC1090
. "$SETUP_DIR/lib/core.sh"
# shellcheck disable=SC1090
. "$SETUP_DIR/lib/os.sh"
# shellcheck disable=SC1090
. "$SETUP_DIR/lib/config.sh"
# shellcheck disable=SC1090
. "$SETUP_DIR/lib/modules.sh"

config_set_defaults

if [ -n "$MODULE_FILE" ]; then
    # shellcheck disable=SC1090
    . "$MODULE_FILE"
fi

# Die uebergebenen Variablen zuletzt setzen - sie sollen die Modulvariablen
# ueberschreiben (z. B. die Pfade, in die geschrieben wird).
for pair in "$@"; do
    key="${pair%%=*}"
    value="${pair#*=}"
    printf -v "$key" '%s' "$value"
done

rc=0
eval "$CMD" || rc=$?
printf 'RC=%s\n' "$rc"
exit $rc
HARNESS

run_harness() {
    local module_file="$1" cmd="$2"
    shift 2

    timeout 60 env \
        PATH="$FAKE_BIN:$BASE_PATH" \
        bash "$SANDBOX_DIR/harness.sh" "$SANDBOX_DIR" "$module_file" "$cmd" "$@" 2>&1
}

FW_MODULE="$SANDBOX_DIR/modules/70-firewall.sh"
F2B_MODULE="$SANDBOX_DIR/modules/87-fail2ban.sh"
DOCKER_MODULE="$SANDBOX_DIR/modules/80-docker.sh"
DOCKERFW_MODULE="$SANDBOX_DIR/modules/81-docker-firewall.sh"
ZOT_MODULE="$SANDBOX_DIR/modules/85-zot-mirrors.sh"
CROWD_MODULE="$SANDBOX_DIR/modules/88-crowdsec.sh"
ZFS_MODULE="$SANDBOX_DIR/modules/82-zfs-arc.sh"
NGINX_MODULE="$SANDBOX_DIR/modules/89-nginx.sh"
NE_MODULE="$SANDBOX_DIR/modules/90-node-exporter.sh"
MON_MODULE="$SANDBOX_DIR/modules/91-monitoring-tools.sh"

# --- Protokolle -----------------------------------------------------------
UFW_LOG="$SANDBOX_DIR/ufw-calls.log"
IPTABLES_LOG="$SANDBOX_DIR/iptables-calls.log"
SYSTEMCTL_LOG="$SANDBOX_DIR/systemctl-calls.log"
CSCLI_LOG="$SANDBOX_DIR/cscli-calls.log"
DOCKER_LOG="$SANDBOX_DIR/docker-calls.log"
CURL_LOG="$SANDBOX_DIR/curl-calls.log"
SYSFILE_LOG="$SANDBOX_DIR/sysfile-calls.log"

export UFW_CALL_LOG="$UFW_LOG"
export IPTABLES_CALL_LOG="$IPTABLES_LOG"
export SYSTEMCTL_CALL_LOG="$SYSTEMCTL_LOG"
export CSCLI_CALL_LOG="$CSCLI_LOG"
export DOCKER_CALL_LOG="$DOCKER_LOG"
export CURL_CALL_LOG="$CURL_LOG"
export SYSFILE_CALL_LOG="$SYSFILE_LOG"

: > "$UFW_LOG"
: > "$IPTABLES_LOG"
: > "$SYSTEMCTL_LOG"
: > "$CSCLI_LOG"
: > "$DOCKER_LOG"
: > "$CURL_LOG"
: > "$SYSFILE_LOG"

# ==============================================================================
section "1. Die Firewall nimmt den SSH-Port vom laufenden Daemon"
# ==============================================================================
# Der Config-Wert ist nur ein Vorschlag: laeuft der Daemon auf einem
# anderen Port, muss die Firewall den laufenden Port oeffnen.

printf 'Port 2222\n' > "$SBX_SSH_DIR/sshd_config"

export FAKE_SS_OUTPUT=""
export FAKE_SSHD_T_OUTPUT=""

# 1a: Der Daemon laeuft auf 2222, die Config sagt ebenfalls 2222.
cat > "$SANDBOX_DIR/ss-2222" << 'EOF'
LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:(("sshd",pid=100,fd=3))
EOF
FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$FW_MODULE" 'fw_detect_ssh_ports; echo "PORTS=$(fw_ssh_ports_summary)"' \
    "SSH_PORT=2222" "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" > "$SANDBOX_DIR/out1a"
out1a="$(cat "$SANDBOX_DIR/out1a")"

assert_contains "$out1a" "PORTS=2222" \
    "Der laufende SSH-Port (2222) wird erkannt"

# 1b: Der Config sagt 2222, der Daemon laeuft aber auf 22.
cat > "$SANDBOX_DIR/ss-22" << 'EOF'
LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=100,fd=3))
EOF
FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-22" \
    run_harness "$FW_MODULE" 'fw_detect_ssh_ports; echo "PORTS=$(fw_ssh_ports_summary)"' \
    "SSH_PORT=2222" "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" > "$SANDBOX_DIR/out1b"
out1b="$(cat "$SANDBOX_DIR/out1b")"

assert_contains "$out1b" "PORTS=22" \
    "Der laufende Daemon (22) schlaegt den Config-Wert (2222)"

# 1c: Eine eingerueckte Direktive wird gefunden (das alte Muster
# "^Port[[:space:]]+" hat sie nicht gefunden).
printf '  Port 2200\n' > "$SANDBOX_DIR/sshd_config-eingerueckt"
FAKE_SS_OUTPUT="" \
    run_harness "$FW_MODULE" 'fw_detect_ssh_ports; echo "PORTS=$(fw_ssh_ports_summary)"' \
    "SSH_CONFIG=$SANDBOX_DIR/sshd_config-eingerueckt" > "$SANDBOX_DIR/out1c"
out1c="$(cat "$SANDBOX_DIR/out1c")"

assert_contains "$out1c" "PORTS=2200" \
    "Eine eingerueckte Port-Direktive wird gefunden"

# ==============================================================================
section "2. Ein Drop-in in sshd_config.d gewinnt gegen die Hauptdatei"
# ==============================================================================
# Ubuntu/Debian legen "Include /etc/ssh/sshd_config.d/*.conf" an den Anfang
# der sshd_config - laut sshd_config(5) gewinnt der erste gefundene Wert.

printf 'Include %s/*.conf\nPort 22\n' "$SBX_SSH_D" > "$SANDBOX_DIR/sshd_config-dropin"
printf 'Port 2222\n' > "$SBX_SSH_D/50-port.conf"

FAKE_SS_OUTPUT="" \
    run_harness "$FW_MODULE" 'fw_detect_ssh_ports; echo "PORTS=$(fw_ssh_ports_summary)"' \
    "SSH_CONFIG=$SANDBOX_DIR/sshd_config-dropin" > "$SANDBOX_DIR/out2"
out2="$(cat "$SANDBOX_DIR/out2")"

assert_contains "$out2" "PORTS=2222" \
    "Das Drop-in in sshd_config.d gewinnt gegen die Hauptdatei"

# ==============================================================================
section "3. Port 22 wird nur blockiert, wenn ein anderer SSH-Port laeuft"
# ==============================================================================

: > "$UFW_LOG"
FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$FW_MODULE" 'fw_configure_ufw 2222' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "FW_UFW_DEFAULTS=$SBX_UFW_DEFAULTS" > /dev/null
calls="$(cat "$UFW_LOG")"

assert_contains "$calls" "allow 2222/tcp" "Der tatsächliche SSH-Port wird freigegeben"
assert_contains "$calls" "deny 22/tcp" "Port 22 wird blockiert, weil ein anderer SSH-Port läuft"

: > "$UFW_LOG"
FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-22" \
    run_harness "$FW_MODULE" 'fw_configure_ufw 22' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "FW_UFW_DEFAULTS=$SBX_UFW_DEFAULTS" > /dev/null
calls="$(cat "$UFW_LOG")"

assert_contains "$calls" "allow 22/tcp" "Port 22 wird freigegeben, wenn er der SSH-Port ist"
assert_not_contains "$calls" "deny 22/tcp" \
    "Port 22 wird NICHT blockiert, wenn er der SSH-Port ist"

# Ohne jede Ermittlung wird gar nichts blockiert.
: > "$UFW_LOG"
FAKE_SS_OUTPUT="" FAKE_SSHD_T_OUTPUT="" \
    run_harness "$FW_MODULE" 'fw_configure_ufw 22' \
    "SSH_CONFIG=$SANDBOX_DIR/gibtsnicht" \
    "FW_UFW_DEFAULTS=$SBX_UFW_DEFAULTS" > /dev/null
calls="$(cat "$UFW_LOG")"

assert_not_contains "$calls" "deny 22/tcp" \
    "Ohne ermittelbaren SSH-Port wird nichts blockiert"

# ==============================================================================
section "4. Firewall und Fail2Ban verwenden denselben SSH-Port"
# ==============================================================================
# Sonst schuetzt der Fail2Ban-Jail einen Port, auf dem niemand zuhört.

FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$F2B_MODULE" 'f2b_detect_ssh_ports; echo "PORT=${F2B_SSH_PORTS[0]}"' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" > "$SANDBOX_DIR/out4a"
out4a="$(cat "$SANDBOX_DIR/out4a")"

assert_contains "$out4a" "PORT=2222" \
    "Der Fail2Ban-Jail bekommt denselben Port wie die Firewall"

# Der Jail-Port muss auch im Audit gegen den laufenden Daemon geprüft werden.
mkdir -p "$SBX_JAIL_D"
cat > "$SBX_JAIL_D/99-sshd.local" << 'EOF'
[sshd]
enabled = true
port = 22
EOF

export FAKE_IPTABLES_ALL=""
FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$F2B_MODULE" 'module_audit' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "INSTALL_FAIL2BAN=true" \
    "F2B_SSHD_JAIL_FILE=$SBX_JAIL_D/99-sshd.local" > "$SANDBOX_DIR/out4b"
out4b="$(cat "$SANDBOX_DIR/out4b")"

assert_contains "$out4b" "abweichung" \
    "Der Audit meldet einen Jail, der den falschen Port überwacht"
assert_contains "$out4b" "überwacht Port 22" \
    "Der Audit nennt den überwachten und den laufenden Port"

cat > "$SBX_JAIL_D/99-sshd.local" << 'EOF'
[sshd]
enabled = true
port = 2222
EOF

# Fuer den "ok"-Fall muessen auch die Fail2Ban-Ketten stehen - sonst meldet
# der Audit zuerst die fehlenden Ketten und nie den Port.
export FAKE_IPTABLES_ALL="$SANDBOX_DIR/iptables-chains"
printf -- '-N f2b-sshd\n' > "$SANDBOX_DIR/iptables-chains"

FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$F2B_MODULE" 'module_audit' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "INSTALL_FAIL2BAN=true" \
    "F2B_SSHD_JAIL_FILE=$SBX_JAIL_D/99-sshd.local" > "$SANDBOX_DIR/out4c"
out4c="$(cat "$SANDBOX_DIR/out4c")"

assert_contains "$out4c" "ok|" \
    "Der Audit ist ok, wenn der Jail den laufenden Port überwacht"

# ==============================================================================
section "5. Das Fail2Ban-Audit prüft die Ketten, nicht nur den Dienst"
# ==============================================================================

export FAKE_IPTABLES_ALL=""
FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$F2B_MODULE" 'module_audit' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "INSTALL_FAIL2BAN=true" \
    "F2B_SSHD_JAIL_FILE=$SBX_JAIL_D/99-sshd.local" > "$SANDBOX_DIR/out5a"
out5a="$(cat "$SANDBOX_DIR/out5a")"

assert_contains "$out5a" "abweichung" \
    "Fehlende Fail2Ban-Ketten werden als Abweichung gemeldet"
assert_contains "$out5a" "Ketten fehlen" \
    "Der Audit nennt die fehlenden Ketten"

export FAKE_IPTABLES_ALL="$SANDBOX_DIR/iptables-chains"
printf -- '-N f2b-sshd\n-A DOCKER-USER -i eth0 -p tcp -m tcp --dport 8080 -j DROP\n' \
    > "$SANDBOX_DIR/iptables-chains"
FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$F2B_MODULE" 'module_audit' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "INSTALL_FAIL2BAN=true" \
    "F2B_SSHD_JAIL_FILE=$SBX_JAIL_D/99-sshd.local" > "$SANDBOX_DIR/out5b"
out5b="$(cat "$SANDBOX_DIR/out5b")"

assert_contains "$out5b" "ok|" "Mit vorhandenen Ketten ist der Audit ok"

# Der Jail muss ignoreip und findtime bekommen - sonst sperrt Fail2Ban den
# Admin selbst aus.
rm -f "$SBX_JAIL_D/99-sshd.local"
DRY_RUN=1 FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$F2B_MODULE" 'f2b_write_sshd_jail 2222' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "F2B_SSHD_JAIL_FILE=$SBX_JAIL_D/99-sshd.local" > "$SANDBOX_DIR/out5c"
out5c="$(cat "$SANDBOX_DIR/out5c")"

assert_contains "$out5c" "ignoreip" "Der Jail bekommt eine ignoreip-Liste"
assert_contains "$out5c" "findtime" "Der Jail bekommt ein findtime"
assert_contains "$out5c" "maxretry=5" "maxretry ist nicht mehr auf 3 gesetzt"

# ==============================================================================
section "6. Ungültige Zusatzports werden abgewiesen"
# ==============================================================================

out6a="$(run_harness "$FW_MODULE" 'fw_check_extra_ports; echo "RC=$?"' \
    'FIREWALL_EXTRA_PORTS=80/tcp;beliebig')"
assert_contains "$out6a" "RC=1" \
    "Ein Zusatzport mit einem Schmierzeichen wird abgewiesen"
assert_contains "$out6a" "ungültigen Eintrag" \
    "Der ungültige Zusatzport wird gemeldet"

out6b="$(run_harness "$FW_MODULE" 'fw_check_extra_ports; echo "RC=$?"' \
    'FIREWALL_EXTRA_PORTS=51820/udp,8080,8000-8010/tcp')"
assert_contains "$out6b" "RC=0" \
    "Gültige Zusatzports werden akzeptiert"

# ==============================================================================
section "7. Ein fehlgeschlagenes ufw wird als Fehler gemeldet"
# ==============================================================================

UFW_FAKE_RC=1 FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$FW_MODULE" 'module_main' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "FW_UFW_DEFAULTS=$SBX_UFW_DEFAULTS" > "$SANDBOX_DIR/out7"
out7="$(cat "$SANDBOX_DIR/out7")"

assert_contains "$out7" "RC=2" "Ein fehlgeschlagenes ufw führt zum Exit 2"
assert_not_contains "$out7" "Firewall ist aktiv und konfiguriert." \
    "Bei einem fehlgeschlagenen ufw wird kein Erfolg gemeldet"

# ==============================================================================
section "8. Nach ufw enable/reload wird Fail2Ban neu gestartet"
# ==============================================================================

: > "$SYSTEMCTL_LOG"
: > "$UFW_LOG"
FAKE_SS_OUTPUT="$SANDBOX_DIR/ss-2222" \
    run_harness "$FW_MODULE" 'fw_configure_ufw 2222' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" \
    "FW_UFW_DEFAULTS=$SBX_UFW_DEFAULTS" > /dev/null

calls="$(cat "$UFW_LOG")"
syscalls="$(cat "$SYSTEMCTL_LOG")"

assert_contains "$calls" "--force enable" "Die Firewall wird aktiviert"
assert_contains "$calls" "--force reload" "Die Firewall-Regeln werden neu angewendet"
assert_contains "$syscalls" "restart fail2ban" \
    "Nach dem ufw-Reload wird Fail2Ban neu gestartet"

# ==============================================================================
section "9. Der Firewall-Status meldet keinen Zustand als 'aktiv'"
# ==============================================================================
# Bei einem Fehler ist die Ausgabe von "ufw status" leer - das ist nicht
# "aktiv", sondern unbekannt.

UFW_FAKE_STATE=empty FAKE_SS_OUTPUT="" \
    run_harness "$FW_MODULE" 'module_status' \
    "SSH_CONFIG=$SBX_SSH_DIR/sshd_config" > "$SANDBOX_DIR/out9"
out9="$(cat "$SANDBOX_DIR/out9")"

assert_contains "$out9" "Status unbekannt" \
    "Ein leerer Firewall-Status wird als unbekannt gemeldet"
assert_not_contains "$out9" "ufw aktiv" \
    "Ein leerer Firewall-Status wird nicht als 'aktiv' gemeldet"

# ==============================================================================
section "10. Eine ungültige daemon.json bricht ab und wird nicht überschrieben"
# ==============================================================================

printf '{ this is not json' > "$SBX_DOCKER_JSON"
before="$(cat "$SBX_DOCKER_JSON")"

out10="$(run_harness "$DOCKER_MODULE" 'module_main' \
    "DOCKER_DAEMON_JSON=$SBX_DOCKER_JSON" \
    "DOCKER_CONFIG_DIR=$SANDBOX_DIR/docker" \
    "BACKUP_DIR=$SBX_BACKUPS" \
    "FIREWALL_CMD=firewalld")"

assert_contains "$out10" "RC=2" \
    "Eine ungültige daemon.json führt zum Exit 2"
assert_not_contains "$out10" "Docker daemon.json konfiguriert." \
    "Bei einer ungültigen daemon.json wird kein Erfolg gemeldet"
assert_eq "$before" "$(cat "$SBX_DOCKER_JSON")" \
    "Die kaputte daemon.json wird nicht überschrieben"

# ==============================================================================
section "11. Der Docker-Daemon wird nur bei einer Änderung neu gestartet"
# ==============================================================================

rm -f "$SBX_DOCKER_JSON"
: > "$SYSTEMCTL_LOG"

run_harness "$DOCKER_MODULE" 'module_main' \
    "DOCKER_DAEMON_JSON=$SBX_DOCKER_JSON" \
    "DOCKER_CONFIG_DIR=$SANDBOX_DIR/docker" \
    "BACKUP_DIR=$SBX_BACKUPS" \
    "FIREWALL_CMD=firewalld" > /dev/null

syscalls="$(cat "$SYSTEMCTL_LOG")"
assert_contains "$syscalls" "restart docker" \
    "Beim ersten Lauf wird der Docker-Daemon neu gestartet"
if [ -f "$SBX_DOCKER_JSON" ]; then
    pass "Die daemon.json wurde beim ersten Lauf geschrieben"
else
    fail "Die daemon.json wurde beim ersten Lauf nicht geschrieben"
fi

: > "$SYSTEMCTL_LOG"
run_harness "$DOCKER_MODULE" 'module_main' \
    "DOCKER_DAEMON_JSON=$SBX_DOCKER_JSON" \
    "DOCKER_CONFIG_DIR=$SANDBOX_DIR/docker" \
    "BACKUP_DIR=$SBX_BACKUPS" \
    "FIREWALL_CMD=firewalld" > /dev/null

syscalls="$(cat "$SYSTEMCTL_LOG")"
assert_not_contains "$syscalls" "restart docker" \
    "Ohne Änderung der daemon.json wird der Daemon NICHT neu gestartet"

# ==============================================================================
section "12. Der Portvergleich ist exakt und normalisiert das Protokoll"
# ==============================================================================

export FAKE_DOCKER_PUBLISHED=""
export UFW_FAKE_RULES=""

# 12a: "53/tcp" deckt "53/udp" NICHT ab.
out12a="$(run_harness "$DOCKERFW_MODULE" \
    'dockerfw_uncovered_ports "53/udp"; echo "ENDE"' \
    'FIREWALL_EXTRA_PORTS=53/tcp' \
    'FIREWALL_OPEN_WEB_PORTS=false' \
    'FIREWALL_HOSTS_PANGOLIN=false' \
    'FIREWALL_HOSTS_KOMODO=false')"

assert_contains "$out12a" "53/udp" \
    "Ein erlaubtes 53/tcp gilt nicht als Abdeckung für 53/udp"

# 12b: Ein Zusatzport ohne Protokoll wird wie die Firewall auf tcp
# normalisiert ("8080" -> "8080/tcp").
out12b="$(run_harness "$DOCKERFW_MODULE" \
    'dockerfw_uncovered_ports "8080/tcp"; echo "ENDE"' \
    'FIREWALL_EXTRA_PORTS=8080' \
    'FIREWALL_OPEN_WEB_PORTS=false' \
    'FIREWALL_HOSTS_PANGOLIN=false' \
    'FIREWALL_HOSTS_KOMODO=false' \
    'FIREWALL_CMD=firewalld')"

assert_contains "$out12b" "ENDE" "Die Auswertung läuft durch"
assert_not_contains "$out12b" "8080/tcp" \
    "Ein Zusatzport '8080' deckt 8080/tcp ab (wie die Firewall es normalisiert)"

# 12c: Der Protokollvergleich in der Firewall-Normalisierung.
out12c="$(run_harness "$DOCKERFW_MODULE" \
    'dockerfw_normalize_entry "8080"; dockerfw_normalize_entry "8080/udp"')"

assert_contains "$out12c" "8080/tcp" "Ein Port ohne Protokoll wird zu port/tcp"
assert_contains "$out12c" "8080/udp" "Ein Port mit Protokoll bleibt unverändert"

# ==============================================================================
section "13. Die DOCKER-USER-Prüfung bezieht das Interface ein"
# ==============================================================================

export FAKE_IPTABLES_DOCKER_USER=""

printf -- '-A DOCKER-USER -i eth1 -p tcp -m tcp --dport 8080 -j DROP\n' \
    > "$SANDBOX_DIR/docker-user-eth1"
printf -- '-A DOCKER-USER -i eth0 -p tcp -m tcp --dport 8080 -j DROP\n' \
    > "$SANDBOX_DIR/docker-user-eth0"

FAKE_IPTABLES_DOCKER_USER="$SANDBOX_DIR/docker-user-eth1" \
    run_harness "$DOCKERFW_MODULE" 'dockerfw_user_rule_exists 8080 tcp; echo "RC=$?"' \
    'FIREWALL_DOCKER_EXT_IF=eth0' > "$SANDBOX_DIR/out13a"
out13a="$(cat "$SANDBOX_DIR/out13a")"

assert_contains "$out13a" "RC=1" \
    "Eine Regel auf einem fremden Interface deckt die benötigte Regel nicht ab"

FAKE_IPTABLES_DOCKER_USER="$SANDBOX_DIR/docker-user-eth0" \
    run_harness "$DOCKERFW_MODULE" 'dockerfw_user_rule_exists 8080 tcp; echo "RC=$?"' \
    'FIREWALL_DOCKER_EXT_IF=eth0' > "$SANDBOX_DIR/out13b"
out13b="$(cat "$SANDBOX_DIR/out13b")"

assert_contains "$out13b" "RC=0" \
    "Die vorhandene Regel auf dem richtigen Interface wird erkannt"

# ==============================================================================
section "14. Ein Portbereich wird als iptables-Bereich geschrieben"
# ==============================================================================

out14="$(run_harness "$DOCKERFW_MODULE" 'dockerfw_iptables_dport 8000-8010')"
assert_contains "$out14" "8000:8010" \
    "Ein Portbereich wird in die iptables-Notation übersetzt"

out14b="$(run_harness "$DOCKERFW_MODULE" 'dockerfw_iptables_dport 8080')"
assert_contains "$out14b" "8080" "Ein einfacher Port bleibt unverändert"

# ==============================================================================
section "15. Der Docker-Port-Audit misst denselben Zustand wie module_main"
# ==============================================================================

export FAKE_DOCKER_PUBLISHED="0.0.0.0:8080->8080/tcp"
export UFW_FAKE_RULES=""
export FAKE_IPTABLES_DOCKER_USER=""

out15a="$(run_harness "$DOCKERFW_MODULE" 'module_audit' \
    'FIREWALL_OPEN_WEB_PORTS=false' \
    'FIREWALL_HOSTS_PANGOLIN=false' \
    'FIREWALL_HOSTS_KOMODO=false')"

assert_contains "$out15a" "abweichung" \
    "Ein veroeffentlichter Port ohne Firewall-Abdeckung wird gemeldet"
assert_contains "$out15a" "8080/tcp" "Der Audit nennt den offenen Port"

# Mit einer DOCKER-USER-Regel ist der Port abgedeckt - der Audit muss das
# genauso sehen wie module_main.
FAKE_IPTABLES_DOCKER_USER="$SANDBOX_DIR/docker-user-eth0" \
    run_harness "$DOCKERFW_MODULE" 'module_audit' \
    'FIREWALL_OPEN_WEB_PORTS=false' \
    'FIREWALL_HOSTS_PANGOLIN=false' \
    'FIREWALL_HOSTS_KOMODO=false' \
    'FIREWALL_DOCKER_EXT_IF=eth0' > "$SANDBOX_DIR/out15b"
out15b="$(cat "$SANDBOX_DIR/out15b")"

assert_contains "$out15b" "ok|" \
    "Mit einer DOCKER-USER-Regel meldet der Audit keine Abweichung"

# Ein manuell geoeffneter Port gilt als abgedeckt - der Audit misst den
# Firewall-Zustand, nicht die Absicht aus der Config.
export UFW_FAKE_RULES="$SANDBOX_DIR/ufw-rules"
printf '8080/tcp                     ALLOW       IN    Anywhere\n' \
    > "$SANDBOX_DIR/ufw-rules"
export FAKE_IPTABLES_DOCKER_USER=""

out15c="$(run_harness "$DOCKERFW_MODULE" 'module_audit' \
    'FIREWALL_OPEN_WEB_PORTS=false' \
    'FIREWALL_HOSTS_PANGOLIN=false' \
    'FIREWALL_HOSTS_KOMODO=false')"

assert_contains "$out15c" "ok|" \
    "Ein manuell geoeffneter Port gilt als abgedeckt"

# ==============================================================================
section "16. Eine fremde hosts.toml wird wiederhergestellt, nicht gelöscht"
# ==============================================================================

rm -rf "$SBX_CERTS"
mkdir -p "$SBX_CERTS/docker.io"
cat > "$SBX_CERTS/docker.io/hosts.toml" << 'EOF'
server = "https://firmen-mirror.example.com"

[host."https://firmen-mirror.example.com/v2/docker-images"]
  capabilities = ["pull", "resolve"]
  override_path = true
EOF

export FAKE_DOCKER_PULL_FAIL_PATTERNS="busybox:latest"

out16="$(run_harness "$ZOT_MODULE" 'module_main' \
    'ZOT_ENDPOINT=https://zot.example.invalid' \
    'ZOT_USERNAME=admin' \
    'ZOT_API_KEY=test-api-key' \
    'NON_INTERACTIVE=1' \
    "ZOT_CERTS_DIR=$SBX_CERTS" \
    "ZOT_DAEMON_JSON=$SANDBOX_DIR/daemon.json")"

assert_contains "$out16" "RC=2" "Der fehlgeschlagene Mirror-Pull führt zum Exit 2"
assert_contains "$out16" "fremde hosts.toml" \
    "Die fremde hosts.toml wird erkannt und gemeldet"

if [ -f "$SBX_CERTS/docker.io/hosts.toml" ]; then
    if grep -q "firmen-mirror.example.com" "$SBX_CERTS/docker.io/hosts.toml"; then
        pass "Die fremde hosts.toml ist nach dem Rückbau wiederhergestellt"
    else
        fail "Die fremde hosts.toml wurde nicht wiederhergestellt" \
            "Inhalt: $(cat "$SBX_CERTS/docker.io/hosts.toml")"
    fi
else
    fail "Die fremde hosts.toml wurde gelöscht" "Datei existiert nicht mehr"
fi

# Nur der defekte Mirror wird zurückgerollt - die anderen bleiben.
if [ -f "$SBX_CERTS/ghcr.io/hosts.toml" ]; then
    pass "Der funktionierende Mirror bleibt erhalten"
else
    fail "Der funktionierende Mirror wurde mit zurückgerollt" \
        "ghcr.io/hosts.toml fehlt"
fi

# ==============================================================================
section "17. Im Dry-Run meldet das Zot-Modul kein erfolgreiches docker login"
# ==============================================================================

DRY_RUN=1 run_harness "$ZOT_MODULE" 'module_main' \
    'ZOT_ENDPOINT=https://zot.example.invalid' \
    'ZOT_USERNAME=admin' \
    'ZOT_API_KEY=test-api-key' \
    'NON_INTERACTIVE=1' \
    "ZOT_CERTS_DIR=$SBX_CERTS" \
    "ZOT_DAEMON_JSON=$SANDBOX_DIR/daemon.json" > "$SANDBOX_DIR/out17"
out17="$(cat "$SANDBOX_DIR/out17")"

assert_not_contains "$out17" "docker login erfolgreich." \
    "Im Dry-Run wird kein erfolgreicher docker login gemeldet"
assert_contains "$out17" "würde" "Im Dry-Run wird angezeigt, was passieren würde"

# ==============================================================================
section "18. Der Node Exporter ermittelt Version und Architektur"
# ==============================================================================

export FAKE_UNAME_MACHINE="aarch64"
out18a="$(run_harness "$NE_MODULE" 'ne_detect_arch')"
assert_contains "$out18a" "linux-arm64" \
    "Auf arm64 wird das arm64-Archiv gewählt (kein 404 durch linux-amd64)"

export FAKE_UNAME_MACHINE="x86_64"
out18b="$(run_harness "$NE_MODULE" 'ne_detect_arch')"
assert_contains "$out18b" "linux-amd64" "Auf x86_64 wird das amd64-Archiv gewählt"

export FAKE_GITHUB_LATEST_JSON='{"tag_name": "v1.13.1"}'
out18c="$(run_harness "$NE_MODULE" 'ne_latest_version')"
assert_contains "$out18c" "1.13.1" \
    "Die Version wird zur Laufzeit ermittelt (nicht fest verdrahtet)"
assert_not_contains "$out18c" "1.7.0" "Die alte, fest verdrahtete Version ist weg"

# ==============================================================================
section "19. Der Node Exporter prüft die Prüfsumme"
# ==============================================================================

printf 'dummy' > "$SANDBOX_DIR/archive.tar.gz"
sum="$(sha256sum "$SANDBOX_DIR/archive.tar.gz" | awk '{print $1}')"

export FAKE_SHA256SUMS="${sum}  node_exporter-1.13.1.linux-amd64.tar.gz"
out19a="$(run_harness "$NE_MODULE" \
    'ne_verify_checksum "$1" 1.13.1 linux-amd64; echo "RC=$?"' \
    "NE_ARCHIVE=$SANDBOX_DIR/archive.tar.gz" 2>/dev/null)"
# Der Pfad muss als Argument übergeben werden - deshalb ein zweiter Lauf
# mit explizitem Pfad.
out19a="$(run_harness "$NE_MODULE" \
    "ne_verify_checksum '$SANDBOX_DIR/archive.tar.gz' 1.13.1 linux-amd64; echo \"RC=\$?\"" 2>/dev/null)"

assert_contains "$out19a" "RC=0" "Die Prüfsumme wird bestätigt"

export FAKE_SHA256SUMS="0000000000000000000000000000000000000000000000000000000000000000  node_exporter-1.13.1.linux-amd64.tar.gz"
out19b="$(run_harness "$NE_MODULE" \
    "ne_verify_checksum '$SANDBOX_DIR/archive.tar.gz' 1.13.1 linux-amd64; echo \"RC=\$?\"" 2>/dev/null)"

assert_contains "$out19b" "RC=1" "Eine falsche Prüfsumme wird abgewiesen"
assert_contains "$out19b" "stimmt nicht überein" \
    "Die falsche Prüfsumme wird gemeldet"

# ==============================================================================
section "20. Der Node Exporter gehört root und der Download nutzt -f"
# ==============================================================================

: > "$SYSFILE_LOG"
: > "$CURL_LOG"
rm -f /usr/local/bin/node_exporter 2>/dev/null || true

export FAKE_ARCHIVE_CONTENT="dummy"
export FAKE_ARCHIVE_DIR="node_exporter-1.13.1.linux-amd64"
export FAKE_SHA256SUMS="${sum}  node_exporter-1.13.1.linux-amd64.tar.gz"

run_harness "$NE_MODULE" 'module_main' \
    "NE_SERVICE_FILE=$SBX_NE_SERVICE" \
    'INSTALL_NODE_EXPORTER=true' \
    'NON_INTERACTIVE=1' > "$SANDBOX_DIR/out20"
out20="$(cat "$SANDBOX_DIR/out20")"

syscalls="$(cat "$SYSFILE_LOG")"
curlcalls="$(cat "$CURL_LOG")"

assert_contains "$syscalls" "chown root:root /usr/local/bin/node_exporter" \
    "Das Binary gehört root - der Dienstbenutzer darf es nicht ersetzen"
assert_contains "$syscalls" "chmod 0755 /usr/local/bin/node_exporter" \
    "Das Binary hat den Modus 0755"
assert_contains "$curlcalls" "curl -fsSL" \
    "Der Download nutzt -f - eine 404-Seite landet nicht mehr im Archiv"
assert_contains "$out20" "RC=0" "Die Installation läuft durch"

# ==============================================================================
section "21. CrowdSec installiert die sshd-Collection und legt eine Acquisition an"
# ==============================================================================

: > "$CSCLI_LOG"
export FAKE_CROWD_SEC_COLLECTIONS="$SANDBOX_DIR/cscli-collections"
printf 'crowdsecurity/sshd\ncrowdsecurity/docker\n' > "$SANDBOX_DIR/cscli-collections"
export FAKE_CROWD_SEC_BOUNCERS="$SANDBOX_DIR/cscli-bouncers"
printf 'crowdsec-firewall-bouncer-iptables\n' > "$SANDBOX_DIR/cscli-bouncers"
export FAKE_CROWD_SEC_ACQUIS="$SANDBOX_DIR/cscli-acquis"
printf '%s/setupv4-sshd.yaml\n' "$SBX_ACQUIS" > "$SANDBOX_DIR/cscli-acquis"

rm -rf "$SBX_ACQUIS"
mkdir -p "$SBX_ACQUIS"

out21="$(run_harness "$CROWD_MODULE" 'module_main' \
    'INSTALL_CROWDSEC=true' \
    "CROWDSEC_ACQUIS_DIR=$SBX_ACQUIS")"

cscli_calls="$(cat "$CSCLI_LOG")"
assert_contains "$cscli_calls" "collections install crowdsecurity/sshd" \
    "Die sshd-Collection wird installiert"
assert_contains "$out21" "RC=0" "Das CrowdSec-Modul läuft durch"

if [ -f "$SBX_ACQUIS/setupv4-sshd.yaml" ]; then
    pass "Eine Acquisition für die SSH-Logs wird angelegt"
else
    fail "Es wurde keine Acquisition für die SSH-Logs angelegt" \
        "Inhalt von $SBX_ACQUIS: $(ls "$SBX_ACQUIS" 2>/dev/null)"
fi

# Der Audit muss die sshd-Collection prüfen - nicht nur irgendeine.
out21b="$(run_harness "$CROWD_MODULE" 'module_audit' \
    'INSTALL_CROWDSEC=true' \
    "CROWDSEC_ACQUIS_DIR=$SBX_ACQUIS")"
assert_contains "$out21b" "ok|" "Mit sshd-Collection und Acquisition ist der Audit ok"

export FAKE_CROWD_SEC_COLLECTIONS="$SANDBOX_DIR/cscli-collections-ohne-sshd"
printf 'crowdsecurity/docker\n' > "$SANDBOX_DIR/cscli-collections-ohne-sshd"

out21c="$(run_harness "$CROWD_MODULE" 'module_audit' \
    'INSTALL_CROWDSEC=true' \
    "CROWDSEC_ACQUIS_DIR=$SBX_ACQUIS")"
assert_contains "$out21c" "abweichung" \
    "Fehlt die sshd-Collection, meldet der Audit eine Abweichung"
assert_contains "$out21c" "crowdsecurity/sshd" \
    "Der Audit nennt die fehlende sshd-Collection"

# ==============================================================================
section "22. Das ZFS-Modul überschreibt die modprobe-Datei nicht"
# ==============================================================================

printf 'options zfs zfs_arc_max=123\noptions other modul=1\n' > "$SBX_ZFS_CONF"

out22="$(run_harness "$ZFS_MODULE" \
    "zfs_write_modprobe_conf '$SBX_ZFS_CONF' 999; echo \"RC=\$?\"; cat '$SBX_ZFS_CONF'")"

assert_contains "$out22" "RC=0" "Die modprobe-Datei wird angepasst"
assert_contains "$out22" "zfs_arc_max=999" "Der ARC-Wert wird aktualisiert"
assert_contains "$out22" "options other modul=1" \
    "Die übrigen Optionen des Admins bleiben erhalten"

# ==============================================================================
section "23. NGINX wird auch im Zweig 'bereits installiert' gestartet"
# ==============================================================================

: > "$SYSTEMCTL_LOG"
run_harness "$NGINX_MODULE" 'module_main' 'INSTALL_NGINX=true' > /dev/null
syscalls="$(cat "$SYSTEMCTL_LOG")"

assert_contains "$syscalls" "enable nginx" "NGINX wird aktiviert"
assert_contains "$syscalls" "start nginx" \
    "NGINX wird auch im Zweig 'bereits installiert' gestartet"

# ==============================================================================
section "24. Der Monitoring-Status zählt die DB-Clients mit"
# ==============================================================================

out24="$(run_harness "$MON_MODULE" 'module_status')"
assert_contains "$out24" "8/8 vorhanden" \
    "Der Status kann '8/8 vorhanden' zeigen - die DB-Clients werden mitgezählt"

test_summary
