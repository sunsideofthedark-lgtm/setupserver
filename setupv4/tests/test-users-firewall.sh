#!/bin/bash
# ==============================================================================
# setupv4/tests/test-users-firewall.sh - Benutzerverwaltung und Firewall
# ==============================================================================
# Prüft die drei Korrekturen aus dem Serverlauf:
#
#   1. Das Modul users gibt ADMIN_USER an die nachfolgenden Module weiter -
#      sonst wird "sftp-sudoers" als "fehlende Konfiguration" übersprungen.
#   2. Die Firewall warnt nur, wenn die Firewall wirklich aktiv ist.
#   3. fw_configure_ufw aktiviert die Firewall VOR dem Reload.
#
# Das Wirtssystem bleibt unberührt: ufw und sshd werden per PATH-Shadowing
# durch Stubs ersetzt, alle Dateipfade zeigen auf die Sandbox, und die
# Benutzerverwaltung läuft mit protokollierten statt ausgeführten Kommandos
# (kein useradd, kein usermod, kein userdel).
# ==============================================================================
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

sandbox_setup >/dev/null || { echo "Sandbox konnte nicht erstellt werden"; exit 1; }
trap sandbox_cleanup EXIT

STUB_DIR="$SANDBOX_DIR/stub"
mkdir -p "$STUB_DIR"

# ==============================================================================
# Hilfsskripte für die Harnessen
# ==============================================================================

# Stubs der Laufzeitumgebung. Die Bibliotheken des Projekts (core.sh, os.sh,
# config.sh) werden zuerst geladen - diese Datei überschreibt danach nur die
# Eingaben und die Systemkommandos.
cat > "$SANDBOX_DIR/harness-stubs.sh" << 'STUBS'
# Rückfragen werden beantwortet, ohne auf die Konsole zu gehen.
ask_yes_no() { return 0; }

ask_value() {
    local prompt="$1" default_value="$2" varname="$3" value="$2"

    case "$prompt" in
        *Benutzernamen*) value="${ASK_USERNAME:-testadmin}" ;;
    esac
    printf -v "$varname" '%s' "$value"
    return 0
}

validate_username() {
    [[ "$1" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]]
}

# Systemkommandos werden nur protokolliert - es wird nichts ausgeführt.
run_cmd() { echo "[CMD] $*" >> "$LOGFILE"; return 0; }
run_eval() { echo "[EVAL] $1" >> "$LOGFILE"; return 0; }
STUBS

# Harness 1: Modul users mit gestubpten Eingaben ausführen.
cat > "$SANDBOX_DIR/harness-users.sh" << 'HARNESS'
#!/bin/bash
# Führt das Modul users aus und gibt den ermittelten Admin-Benutzer aus.
# Zusätzlich wird der Wert ausgegeben, den ein Kindprozess sieht - das
# beweist, dass ADMIN_USER wirklich exportiert wurde.
SBX="$1"

LOGFILE="$SBX/harness-users.log"
: > "$LOGFILE"

DRY_RUN=1
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
DEBUG=0
OS_ID=ubuntu

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/harness-stubs.sh"

. "$SBX/modules/50-users.sh"

# Der Benutzer existiert nur, wenn USER_EXISTS=1 - so lassen sich beide
# Zweige des Moduls (neu / bestehend) durchspielen.
users_user_exists() { [ "${USER_EXISTS:-0}" = "1" ]; }

module_main >/dev/null 2>&1
rc=$?

echo "RC=$rc"
echo "ADMIN_USER=${ADMIN_USER:-}"
echo "EXPORTED=$(bash -c 'echo "${ADMIN_USER:-}"')"
HARNESS

# Harness 2: Modul users ausführen und danach die Pflichtprüfung des
# Loaders für sftp-sudoers auswerten - genau diese Prüfung hat im Serverlauf
# den Sprung des Moduls ausgelöst.
cat > "$SANDBOX_DIR/harness-modules.sh" << 'HARNESS'
#!/bin/bash
# Simuliert die Modulausführung des Loaders: erst users, danach die
# Pflichtprüfung für sftp-sudoers (lib/modules.sh).
SBX="$1"

LOGFILE="$SBX/harness-modules.log"
: > "$LOGFILE"

DRY_RUN=1
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
DEBUG=0
OS_ID=ubuntu

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/lib/modules.sh"
. "$SBX/harness-stubs.sh"

# Das Modul users läuft zuerst - es ermittelt den Admin-Benutzer.
. "$SBX/modules/50-users.sh"
users_user_exists() { [ "${USER_EXISTS:-0}" = "1" ]; }
module_main >/dev/null 2>&1

# Danach das Modul sftp-sudoers - es setzt MODULE_REQUIRED_KEYS=(ADMIN_USER).
. "$SBX/modules/55-sftp-sudoers.sh"

if validate_module_requirements "sftp-sudoers"; then
    echo "REQUIREMENT=ok"
else
    echo "REQUIREMENT=skip"
fi

echo "ADMIN_USER=${ADMIN_USER:-}"
HARNESS

# Harness 3: fw_configure_ufw mit einem gefaelschten ufw ausführen.
cat > "$SANDBOX_DIR/harness-firewall.sh" << 'HARNESS'
#!/bin/bash
# Führt fw_configure_ufw aus. Das echte ufw wird per PATH-Shadowing durch
# einen Stub ersetzt - das Wirtssystem bleibt unberührt.
SBX="$1"

LOGFILE="$SBX/harness-firewall.log"
: > "$LOGFILE"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"

. "$SBX/modules/70-firewall.sh"

fw_configure_ufw "${TEST_SSH_PORT:-22}"
HARNESS

# Harness 4: Modul ssh-hardening in der Sandbox ausführen.
# ufw, sshd, systemctl, id und getent werden per PATH-Shadowing durch Stubs
# ersetzt - das Wirtssystem bleibt unberührt.
cat > "$SANDBOX_DIR/harness-ssh.sh" << 'HARNESS'
#!/bin/bash
# Führt das Modul ssh-hardening aus und gibt den Rückgabewert sowie den
# Zustand der sshd_config aus.
SBX="$1"

LOGFILE="$SBX/harness-ssh.log"
: > "$LOGFILE"

DRY_RUN=0
NON_INTERACTIVE=1
ASSUME_YES=1
DEBUG=0
OS_ID=ubuntu
# Der Dienststeuerer - ohne ihn findet manage_service keine Aktion und das
# Modul bricht mit Exit 2 ab. systemctl ist per PATH-Shadowing gestubbt.
SERVICE_MANAGER=systemctl
BACKUP_DIR="$SBX/backups"
# SSH_CONFIG darf der Test setzen (z. B. eine Konfiguration mit
# Match-Block). Ohne diese Ausnahme wuerde der Testfall immer die
# Standarddatei pruefen und der Match-Block nie auffallen.
SSH_CONFIG="${SSH_CONFIG:-$SBX/sshd_config}"
SSH_SERVICE="ssh"
LOGIN_USER="testadmin"
SSH_PORT="${SSH_PORT:-2222}"
export LOGIN_USER SSH_CONFIG SSH_PORT

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/modules/60-ssh-hardening.sh"

module_main >/dev/null 2>"$SBX/harness-ssh.err"
echo "RC=$?"

if [ -n "${SHOW_HARNESS_ERRORS:-}" ]; then
    echo "--- ERR ---"
    sed 's/^/ERR: /' "$SBX/harness-ssh.err" 2>/dev/null
fi

# Der Zustand wird aus der Datei gelesen, die das Modul bearbeitet hat -
# das ist nicht immer die Standarddatei (der Test kann eine Konfiguration
# mit Match-Block uebergeben).
echo "LINES=$(wc -l < "$SSH_CONFIG" 2>/dev/null || echo 0)"
echo "BLOCKS=$(grep -c 'BEGIN setupv4' "$SSH_CONFIG" 2>/dev/null || echo 0)"
echo "PORTLINE=$(grep -E '^Port ' "$SSH_CONFIG" 2>/dev/null | head -n1 | awk '{print $2}')"
echo "PWLINE=$(grep -E '^PasswordAuthentication ' "$SSH_CONFIG" 2>/dev/null | head -n1 | awk '{print $2}')"

audit_out="$(module_audit 2>/dev/null)"
echo "AUDIT=$audit_out"
HARNESS

# Harness 5: authorized_keys ergänzen (Benutzermodul)
cat > "$SANDBOX_DIR/harness-users-keys.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"

LOGFILE="$SBX/harness-users-keys.log"
: > "$LOGFILE"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu
BACKUP_DIR="$SBX/backups"

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/modules/50-users.sh"

HOME_DIR="$SBX/home/keytest"
mkdir -p "$HOME_DIR/.ssh"

# Erster Schlüssel: die authorized_keys existiert noch nicht
users_authorized_keys_add "testadmin" "$HOME_DIR" "ssh-ed25519 AAAAKEYOLD alt@alt" >/dev/null 2>&1
echo "RC1=$?"

# Zweiter Schlüssel: der erste MUSS erhalten bleiben
users_authorized_keys_add "testadmin" "$HOME_DIR" "ssh-ed25519 AAAAKEYNEU neu@neu" >/dev/null 2>&1
echo "RC2=$?"

# Derselbe Schlüssel noch einmal: darf nicht dupliziert werden
users_authorized_keys_add "testadmin" "$HOME_DIR" "ssh-ed25519 AAAAKEYNEU neu@neu" >/dev/null 2>&1
echo "RC3=$?"

echo "KEYS=$(grep -c '^ssh-' "$HOME_DIR/.ssh/authorized_keys" 2>/dev/null || echo 0)"
echo "OLD=$(grep -c 'alt@alt' "$HOME_DIR/.ssh/authorized_keys" 2>/dev/null || echo 0)"
echo "NEW=$(grep -c 'neu@neu' "$HOME_DIR/.ssh/authorized_keys" 2>/dev/null || echo 0)"
HARNESS

# Harness 6: Benutzer löschen - vollständige Gruppenbereinigung
cat > "$SANDBOX_DIR/harness-delete-user.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"

LOGFILE="$SBX/harness-delete-user.log"
: > "$LOGFILE"

DRY_RUN=1
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/modules/50-users.sh"

# Der Benutzer existiert nicht - der Löschschritt wird übersprungen
users_user_exists() { return 1; }

users_delete_user "testadmin" >/dev/null 2>&1
echo "RC=$?"
HARNESS

# Harness 7: geteiltes Verzeichnis - Pfadvalidierung
cat > "$SANDBOX_DIR/harness-shared-dir.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"

LOGFILE="$SBX/harness-shared.log"
: > "$LOGFILE"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu
BACKUP_DIR="$SBX/backups"

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/modules/50-users.sh"

# Systemkommandos werden nur protokolliert - es wird nichts ausgeführt.
run_cmd() { echo "[CMD] $*" >> "$LOGFILE"; return 0; }
run_eval() { echo "[EVAL] $1" >> "$LOGFILE"; return 0; }

for p in "/" "/etc" "/opt/../etc" "/usr" "/var" "/root" "/bin" "/sbin" "/lib" "/boot"; do
    if users_shared_dir_valid "$p"; then echo "VALID=$p"; else echo "INVALID=$p"; fi
done

for p in "/srv" "/srv/projekte" "/opt" "/opt/apps" "/home/admin"; do
    if users_shared_dir_valid "$p"; then echo "VALID=$p"; else echo "INVALID=$p"; fi
done

# Nicht-interaktiver Lauf: ein ungültiger Pfad aus der Config muss abgelehnt
# werden - und es darf nichts an den Rechten geändert werden.
CREATE_SHARED_DIR=true
SHARED_DIR="/"
SHARED_GROUP="opt-admins"
NEW_USER="testadmin"
users_setup_shared_dir >/dev/null 2>&1
echo "RC_SHARED=$?"
echo "RECHTE_CMDS=$(grep -cE 'chmod|chown|setfacl' "$LOGFILE" 2>/dev/null || echo 0)"
HARNESS

# Harness 8: /etc/hosts aktualisieren
cat > "$SANDBOX_DIR/harness-hosts.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"

LOGFILE="$SBX/harness-hosts.log"
: > "$LOGFILE"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu
BACKUP_DIR="$SBX/backups"
# HOSTS_TEST erlaubt dem Test, eine eigene hosts-Datei zu verwenden - sonst
# wuerde der zweite Testfall dieselbe Datei noch einmal bearbeiten.
HOSTS_FILE="${HOSTS_TEST:-$SBX/hosts}"

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/modules/30-hostname.sh"

hostname_update_hosts "newname" "myserver" >/dev/null 2>&1
echo "RC=$?"
echo "---"
cat "$HOSTS_FILE"
HARNESS

# Harness 9: Zeitzone setzen
cat > "$SANDBOX_DIR/harness-timezone.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"

LOGFILE="$SBX/harness-timezone.log"
: > "$LOGFILE"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu
BACKUP_DIR="$SBX/backups"

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/modules/40-timezone.sh"

timezone_apply "Europe/Vienna" >/dev/null 2>&1
echo "RC=$?"
HARNESS

# Harness 10: Tuning - Rückgabewerte und Werteprüfung
cat > "$SANDBOX_DIR/harness-tuning.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"

LOGFILE="$SBX/harness-tuning.log"
: > "$LOGFILE"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu
BACKUP_DIR="$SBX/backups"
TUNING_JOURNALD_DIR="$SBX/journald.d"
TUNING_JOURNALD_FILE="$SBX/journald.d/99-serversetup.conf"

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/modules/45-tuning.sh"

# Teil A schlägt fehl - das Modul muss einen Fehler melden (return 2).
#
# Die Originalfunktion wird gesichert: Teil B braucht die ECHTE Funktion, um
# den ungueltigen journald-Wert zu pruefen. Ohne die Sicherung wuerde der
# Stub weiterlaufen und der Test waere gruen, ohne etwas zu pruefen.
REAL_JOURNALD="$(declare -f tuning_apply_journald)"
tuning_apply_sysctl() { return 1; }
tuning_apply_swap() { return 0; }
tuning_apply_journald() { return 0; }
TUNING_SYSCTL=true
TUNING_SWAP=true
TUNING_JOURNALD=true
module_main >/dev/null 2>&1
echo "RC_MAIN=$?"

# Ein ungültiger journald-Wert muss abgelehnt werden
eval "$REAL_JOURNALD"
tuning_systemd_running() { return 0; }
TUNING_JOURNALD_MAXUSE="200MB"
tuning_apply_journald >/dev/null 2>&1
echo "RC_JOURNALD=$?"
if [ -f "$TUNING_JOURNALD_FILE" ]; then
    echo "JOURNALD_FILE=vorhanden"
else
    echo "JOURNALD_FILE=fehlt"
fi

# Der sysctl-Plan muss ALLE Zielwerte enthalten - unabhaengig davon, ob sie
# anderswo gesetzt sind. Geprueft wird deshalb je Zielwert, nicht die
# Zeilenzahl: das IP-Forwarding kommt nur mit Docker dazu, die Zahl der
# Zielwerte haengt also von der Maschine ab.
plan="$(tuning_sysctl_plan)"
echo "PLAN_LINES=$(printf '%s\n' "$plan" | grep -c '=')"
echo "PLAN_SWAPPINESS=$(printf '%s\n' "$plan" | grep -c 'vm.swappiness = 1')"
echo "PLAN_KEYS=$(printf '%s\n' "$plan" | sed -E 's/[[:space:]]*=.*//' | sort | tr '\n' ',')"
HARNESS

# Harness 11: SSH-Schlüssel mit Passphrase erzeugen
cat > "$SANDBOX_DIR/harness-keygen.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"

LOGFILE="$SBX/harness-keygen.log"
: > "$LOGFILE"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu
BACKUP_DIR="$SBX/backups"

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/modules/50-users.sh"

HOME_DIR="$SBX/home/keytest"
mkdir -p "$HOME_DIR/.ssh"

users_generate_ssh_key "keytest" "$HOME_DIR" "ed25519" "id_ed25519" "keytest@host" "geheim-passwort-123"
echo "RC=$?"

# Chiffrename aus dem dekodierten OpenSSH-Format ermitteln.
# "none" = unverschlüsselt, "aes256-ctr" = verschlüsselt.
cipher="$(sed -n '2,$p' "$HOME_DIR/.ssh/id_ed25519" 2>/dev/null \
    | grep -v -- '-----' | base64 -d 2>/dev/null \
    | head -c 64 | strings -n 3 | sed -n '2p')"
echo "CIPHER=$cipher"
HARNESS

# ==============================================================================
# 1. Das Modul users gibt ADMIN_USER weiter
# ==============================================================================
section "1. users setzt ADMIN_USER - sftp-sudoers läuft danach"

# 1a: Der Benutzer wird interaktiv angelegt (ADMIN_USER steht in keiner
# Config) - genau der Fall aus dem Serverlauf.
out_new=$(env -u ADMIN_USER ASK_USERNAME=testadmin USER_EXISTS=0 NON_INTERACTIVE=0 \
    bash "$SANDBOX_DIR/harness-users.sh" "$SANDBOX_DIR" </dev/null 2>&1)

rc_new=$(echo "$out_new" | sed -n 's/^RC=//p')
admin_new=$(echo "$out_new" | sed -n 's/^ADMIN_USER=//p')
exported_new=$(echo "$out_new" | sed -n 's/^EXPORTED=//p')

assert_exit 0 "$rc_new" "Modul users läuft im Zweig 'neu' fehlerfrei durch"
assert_eq "testadmin" "$admin_new" "ADMIN_USER wird auf den neu angelegten Benutzer gesetzt"
assert_eq "testadmin" "$exported_new" "ADMIN_USER wird exportiert (für nachfolgende Module sichtbar)"

# 1b: Der Benutzer existiert bereits und steht in der Config - die Config
# muss gewinnen, der Benutzer darf nicht ersetzt werden.
out_old=$(env ADMIN_USER=cfgadmin USER_EXISTS=1 NON_INTERACTIVE=1 \
    bash "$SANDBOX_DIR/harness-users.sh" "$SANDBOX_DIR" </dev/null 2>&1)

rc_old=$(echo "$out_old" | sed -n 's/^RC=//p')
admin_old=$(echo "$out_old" | sed -n 's/^ADMIN_USER=//p')
exported_old=$(echo "$out_old" | sed -n 's/^EXPORTED=//p')

assert_exit 0 "$rc_old" "Modul users läuft im Zweig 'bestehend' fehlerfrei durch"
assert_eq "cfgadmin" "$admin_old" "ADMIN_USER aus der Config bleibt im Zweig 'bestehend' erhalten"
assert_eq "cfgadmin" "$exported_old" "ADMIN_USER aus der Config wird exportiert"

# 1c: Die Pflichtprüfung des Loaders darf sftp-sudoers nicht mehr überspringen.
out_req=$(env -u ADMIN_USER ASK_USERNAME=testadmin USER_EXISTS=0 NON_INTERACTIVE=0 \
    bash "$SANDBOX_DIR/harness-modules.sh" "$SANDBOX_DIR" </dev/null 2>&1)

req_result=$(echo "$out_req" | sed -n 's/^REQUIREMENT=//p')
req_admin=$(echo "$out_req" | sed -n 's/^ADMIN_USER=//p')

assert_eq "ok" "$req_result" "sftp-sudoers wird nach dem Modul users nicht mehr übersprungen"
assert_eq "testadmin" "$req_admin" "ADMIN_USER steht auch dem Modul sftp-sudoers zur Verfügung"

# 1d: Komplettlauf im Trockenlauf - das Modul sftp-sudoers darf nicht als
# "fehlende Konfiguration" übersprungen werden.
FAKE_SFTP="$SANDBOX_DIR/fake-sftp-server"
printf '#!/bin/sh\nexit 0\n' > "$FAKE_SFTP"
chmod +x "$FAKE_SFTP"

cat > "$STUB_DIR/sshd" << STUB
#!/bin/bash
# Gefaelschtes sshd: liefert nur den Pfad zum SFTP-Server.
echo "subsystem sftp $FAKE_SFTP"
STUB
chmod +x "$STUB_DIR/sshd"

cat > "$SANDBOX_DIR/users.conf" << 'EOF'
SERVER_HOSTNAME="su-test"
TIMEZONE="Europe/Vienna"
ADMIN_USER="sugo"
SFTP_SUDOERS=true
MODULES=(users sftp-sudoers)
EOF

PATH="$STUB_DIR:$PATH" run_setup --config users.conf --non-interactive --dry-run --yes

assert_exit 0 "$EXIT_CODE" "Lauf mit users + sftp-sudoers endet mit Exit 0"
assert_not_contains "$OUTPUT" "benötigt die Config-Variable ADMIN_USER" \
    "Kein Modul meldet eine fehlende Config-Variable ADMIN_USER"
assert_not_contains "$OUTPUT" "übersprungen (fehlende Konfiguration)" \
    "sftp-sudoers wird nicht mehr als fehlende Konfiguration übersprungen"
assert_contains "$OUTPUT" "92-sftp-nopasswd-sugo" \
    "Die Sudoers-Regel zielt auf den Admin-Benutzer aus der Config"

# ==============================================================================
# 2. Die IPv6-Prüfung warnt nur bei aktiver Firewall
# ==============================================================================
section "2. Firewall: keine IPv6-Warnung bei inaktiver Firewall"

cat > "$STUB_DIR/ufw" << 'STUB'
#!/bin/bash
# Gefaelschtes ufw: protokolliert jeden Aufruf und meldet einen
# vorgegebenen Zustand ("active" oder "inactive").
echo "ufw $*" >> "$UFW_CALL_LOG"

case "$1" in
    status)
        if [ "$UFW_FAKE_STATE" = "active" ]; then
            echo "Status: active"
            echo "To                         Action      From"
            echo "--                         ------      ----"
            echo "22/tcp                     ALLOW       IN    Anywhere                   (v6)"
        else
            echo "Status: inactive"
        fi
        ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/ufw"

# ufw-Defaults in der Sandbox: IPV6 ist aktiv, damit der Reload-Zweig
# überhaupt erreicht wird.
UFW_DEFAULTS="$SANDBOX_DIR/ufw-defaults"
printf 'IPV6=yes\n' > "$UFW_DEFAULTS"

CALL_LOG="$SANDBOX_DIR/ufw-calls.log"
: > "$CALL_LOG"

fw_inactive=$(PATH="$STUB_DIR:$PATH" \
    UFW_CALL_LOG="$CALL_LOG" UFW_FAKE_STATE=inactive \
    FW_UFW_DEFAULTS="$UFW_DEFAULTS" BACKUP_DIR="$SANDBOX_DIR/backups" \
    bash "$SANDBOX_DIR/harness-firewall.sh" "$SANDBOX_DIR" 2>&1)

assert_not_contains "$fw_inactive" "Keine IPv6-Regeln in der Firewall gefunden" \
    "Keine IPv6-Warnung, wenn die Firewall nicht aktiv ist"
assert_contains "$fw_inactive" "IPv6-Abdeckung wird nicht geprueft" \
    "Info statt Warnung, wenn die Firewall nicht aktiv ist"

# Gegenprobe: bei aktiver Firewall ohne IPv6-Regeln ist die Warnung richtig.
: > "$CALL_LOG"

fw_active_nov6=$(PATH="$STUB_DIR:$PATH" \
    UFW_CALL_LOG="$CALL_LOG" UFW_FAKE_STATE=active \
    FW_UFW_DEFAULTS="$UFW_DEFAULTS" BACKUP_DIR="$SANDBOX_DIR/backups" \
    bash "$SANDBOX_DIR/harness-firewall.sh" "$SANDBOX_DIR" 2>&1)

assert_contains "$fw_active_nov6" "Firewall deckt IPv6 ab" \
    "Bei aktiver Firewall mit IPv6-Regeln wird kein Fehler gemeldet"
assert_not_contains "$fw_active_nov6" "Keine IPv6-Regeln in der Firewall gefunden" \
    "Bei aktiver Firewall mit IPv6-Regeln kommt keine Warnung"

# ==============================================================================
# 3. Reihenfolge: aktivieren vor neu anwenden
# ==============================================================================
section "3. Firewall: 'enable' läuft vor 'reload'"

: > "$CALL_LOG"

PATH="$STUB_DIR:$PATH" \
    UFW_CALL_LOG="$CALL_LOG" UFW_FAKE_STATE=active \
    FW_UFW_DEFAULTS="$UFW_DEFAULTS" BACKUP_DIR="$SANDBOX_DIR/backups" \
    bash "$SANDBOX_DIR/harness-firewall.sh" "$SANDBOX_DIR" >/dev/null 2>&1

calls=$(cat "$CALL_LOG")
enable_line=$(grep -n -- '--force enable' "$CALL_LOG" | head -n1 | cut -d: -f1)
reload_line=$(grep -n -- '--force reload' "$CALL_LOG" | head -n1 | cut -d: -f1)

assert_contains "$calls" "--force enable" "Die Firewall wird aktiviert"
assert_contains "$calls" "--force reload" "Die Firewall-Regeln werden neu angewendet"

if [ -n "$enable_line" ] && [ -n "$reload_line" ] && [ "$enable_line" -lt "$reload_line" ]; then
    assert_true 0 "ufw --force enable wird vor ufw --force reload ausgeführt"
else
    fail "ufw --force enable wird vor ufw --force reload ausgeführt" \
        "enable: Zeile ${enable_line:-?} | reload: Zeile ${reload_line:-?}"
fi

# ==============================================================================
# 4. sftp-sudoers: der Schalter entscheidet, ob die Root-Regel entsteht
# ==============================================================================
section "4. sftp-sudoers schreibt ohne gesetzten Schalter keine Root-Regel"

# Regression: module_main pruefte den Schalter SFTP_SUDOERS nicht - bei
# jedem Komplett-Setup wurde eine NOPASSWD-Root-Regel geschrieben, auch wenn
# der Schalter auf false stand. Wer den SSH-Key des Benutzers haelt, kann
# damit per SFTP alle Dateien des Servers als root lesen und loeschen.
cat > "$SANDBOX_DIR/harness-sftp.sh" << 'HARNESS'
#!/bin/bash
SBX="$1"

DRY_RUN=0
NON_INTERACTIVE=1
DEBUG=0
OS_ID=ubuntu
LOGFILE="$SBX/harness-sftp.log"
: > "$LOGFILE"

# Die Zielverzeichnisse in die Sandbox legen - es wird nie nach /etc
# geschrieben.
SFTP_SUDOERS_DIR="$SBX/sudoers.d"
mkdir -p "$SFTP_SUDOERS_DIR"

. "$SBX/lib/core.sh"
. "$SBX/lib/os.sh"
. "$SBX/lib/config.sh"
. "$SBX/lib/modules.sh"

# Ein Admin-Benutzer steht bereit - sonst wuerde das Modul ohnehin
# ueberspringen und der Test waere aussagelos.
ADMIN_USER="testadmin"
export ADMIN_USER

. "$SBX/modules/55-sftp-sudoers.sh"

# Der sftp-server wird nicht gesucht: der Test prueft nur, ob die Regel
# geschrieben wird.
module_sftp_path() { printf '%s' "/usr/lib/openssh/sftp-server"; }

module_main >/dev/null 2>&1
echo "RC=$?"

# Was liegt nach dem Lauf im Sudoers-Verzeichnis?
count=$(find "$SFTP_SUDOERS_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')
echo "FILES=$count"

audit_out=$(module_audit 2>/dev/null)
echo "AUDIT=$audit_out"
HARNESS

# --- Schalter aus: es darf keine Regel entstehen ---
out_off=$(SFTP_SUDOERS=false bash "$SANDBOX_DIR/harness-sftp.sh" "$SANDBOX_DIR" 2>&1)

assert_contains "$out_off" "RC=1" "Ohne gesetzten Schalter endet das Modul als 'nicht anwendbar'"
assert_contains "$out_off" "FILES=0" "Ohne gesetzten Schalter wird KEINE Sudoers-Datei geschrieben"
assert_contains "$out_off" "AUDIT=info" "Der Audit meldet ohne Schalter und ohne Datei 'info'"

# --- Schalter an: die Regel entsteht ---
out_on=$(SFTP_SUDOERS=true bash "$SANDBOX_DIR/harness-sftp.sh" "$SANDBOX_DIR" 2>&1)

assert_contains "$out_on" "RC=0" "Mit gesetztem Schalter laeuft das Modul durch"
assert_contains "$out_on" "FILES=1" "Mit gesetztem Schalter wird genau eine Sudoers-Datei geschrieben"

# --- Der gefaehrliche Zustand: Schalter aus, Regel liegt aber schon da ---
# Genau das ist auf einem Server passiert, auf dem das Modul vorher ohne
# Schalterpruefung lief. Der Audit muss das als Abweichung melden.
SFTP_DIR_ON="$SANDBOX_DIR/sudoers.d"
if [ -d "$SFTP_DIR_ON" ] && [ -f "$SFTP_DIR_ON/92-sftp-nopasswd-testadmin" ]; then
    out_stale=$(SFTP_SUDOERS=false bash "$SANDBOX_DIR/harness-sftp.sh" "$SANDBOX_DIR" 2>&1)
    assert_contains "$out_stale" "AUDIT=abweichung" \
        "Liegt eine Regel vor, obwohl der Schalter aus ist, meldet der Audit eine Abweichung"
else
    fail "Voraussetzung fehlt: die Sudoers-Datei aus dem vorherigen Lauf liegt nicht vor"
fi

# ==============================================================================
# 5. SSH-Härtung: kein Lockout ohne SSH-Schlüssel (K1)
# ==============================================================================
section "5. SSH-Härtung wird ohne SSH-Schlüssel nicht angewendet"

# Stubs: getent (Home-Verzeichnis des Testbenutzers), id (Gruppen),
# systemctl (Dienststeuerung) und sshd (effektive Konfiguration).
cat > "$STUB_DIR/getent" << 'STUB'
#!/bin/bash
if [ "$1" = "passwd" ] && [ -n "$2" ]; then
    echo "$2:x:1000:1000::${FAKE_HOME:-/nonexistent}:/bin/bash"
    exit 0
fi
exec /usr/bin/getent "$@"
STUB
chmod +x "$STUB_DIR/getent"

cat > "$STUB_DIR/id" << 'STUB'
#!/bin/bash
if [ "$1" = "-nG" ]; then
    echo "${FAKE_GROUPS:-sudo wheel remotessh}"
    exit 0
fi
exec /usr/bin/id "$@"
STUB
chmod +x "$STUB_DIR/id"

cat > "$STUB_DIR/systemctl" << 'STUB'
#!/bin/bash
echo "systemctl $*" >> "$SYSTEMCTL_CALL_LOG"
exit 0
STUB
chmod +x "$STUB_DIR/systemctl"

cat > "$STUB_DIR/sshd" << 'STUB'
#!/bin/bash
# Minimaler sshd-Stub:
#   sshd -t -f <config>  -> Syntaxpruefung (immer erfolgreich)
#   sshd -T -f <config>  -> effektive Konfiguration
#
# Die effektive Konfiguration wird von oben nach unten gelesen - der erste
# Treffer gewinnt (wie bei sshd). Über SSHD_STUB_EXTRA können zusätzliche
# Zeilen simuliert werden (z. B. ein Match-Block, der eine globale Direktive
# überschreibt).
mode=""
config=""
while [ $# -gt 0 ]; do
    case "$1" in
        -T) mode="T" ;;
        -t) mode="t" ;;
        -f) shift; config="$1" ;;
    esac
    shift
done

if [ "$mode" = "t" ]; then
    exit 0
fi

port=""
pw=""
grp=""
root=""
while IFS= read -r line; do
    case "$line" in
        "Port "*)                [ -z "$port" ] && port="${line#Port }" ;;
        "PasswordAuthentication "*) [ -z "$pw" ] && pw="${line#PasswordAuthentication }" ;;
        "AllowGroups "*)         [ -z "$grp" ] && grp="${line#AllowGroups }" ;;
        "PermitRootLogin "*)     [ -z "$root" ] && root="${line#PermitRootLogin }" ;;
    esac
done < "$config"

if [ -n "${SSHD_STUB_EXTRA:-}" ] && [ -f "$SSHD_STUB_EXTRA" ]; then
    while IFS= read -r line; do
        case "$line" in
            "passwordauthentication "*) pw="${line#passwordauthentication }" ;;
            "port "*)                  port="${line#port }" ;;
        esac
    done < "$SSHD_STUB_EXTRA"
fi

echo "port ${port:-22}"
echo "passwordauthentication ${pw:-yes}"
echo "allowgroups $grp"
echo "permitrootlogin ${root:-prohibit-password}"
STUB
chmod +x "$STUB_DIR/sshd"

SSHD_BASE_CONFIG="$SANDBOX_DIR/sshd_config"
cat > "$SSHD_BASE_CONFIG" << 'EOF'
# Testkonfiguration
Port 22
#PasswordAuthentication yes
X11Forwarding yes
EOF

FAKE_HOME="$SANDBOX_DIR/home/testadmin"
mkdir -p "$FAKE_HOME/.ssh"

# 5a: Der Login-Benutzer hat KEINE authorized_keys - die Härtung darf nicht
# angewendet werden (sonst kein Login mehr möglich).
out_nokey=$(PATH="$STUB_DIR:$PATH" \
    FAKE_HOME="$FAKE_HOME" \
    SYSTEMCTL_CALL_LOG="$SANDBOX_DIR/systemctl.log" \
    bash "$SANDBOX_DIR/harness-ssh.sh" "$SANDBOX_DIR" </dev/null 2>&1)

rc_nokey=$(echo "$out_nokey" | sed -n 's/^RC=//p')
pw_nokey=$(echo "$out_nokey" | sed -n 's/^PWLINE=//p')

assert_exit 1 "$rc_nokey" "Ohne SSH-Schlüssel endet die SSH-Härtung als 'nicht anwendbar' (kein Lockout)"
assert_eq "" "$pw_nokey" "Ohne SSH-Schlüssel wird PasswordAuthentication NICHT auf no gesetzt"

# 5b: Die Konfiguration ist unverändert geblieben.
if grep -q "^#PasswordAuthentication yes" "$SSHD_BASE_CONFIG"; then
    assert_true 0 "Die sshd_config bleibt ohne SSH-Schlüssel unverändert"
else
    fail "Die sshd_config bleibt ohne SSH-Schlüssel unverändert" \
        "$(cat "$SSHD_BASE_CONFIG")"
fi

# 5c: Mit authorized_keys wird die Härtung angewendet.
printf 'ssh-ed25519 AAAAKEYTEST test@host\n' > "$FAKE_HOME/.ssh/authorized_keys"

out_key=$(PATH="$STUB_DIR:$PATH" \
    FAKE_HOME="$FAKE_HOME" \
    SHOW_HARNESS_ERRORS=1 \
    SYSTEMCTL_CALL_LOG="$SANDBOX_DIR/systemctl.log" \
    bash "$SANDBOX_DIR/harness-ssh.sh" "$SANDBOX_DIR" </dev/null 2>&1)

rc_key=$(echo "$out_key" | sed -n 's/^RC=//p')
pw_key=$(echo "$out_key" | sed -n 's/^PWLINE=//p')
port_key=$(echo "$out_key" | sed -n 's/^PORTLINE=//p')

assert_exit 0 "$rc_key" "Mit SSH-Schlüssel läuft die SSH-Härtung durch"
assert_eq "no" "$pw_key" "PasswordAuthentication wird auf no gesetzt"
assert_eq "2222" "$port_key" "Der SSH-Port wird auf 2222 gesetzt"

# ==============================================================================
# 6. SSH-Härtung: Match-Blöcke und wiederholte Läufe (M5)
# ==============================================================================
section "6. SSH-Härtung: Match-Block wird erkannt, Config wächst nicht"

# 6a: Ein Match-Block unterläuft die Härtung - die Härtung muss abbrechen.
SSHD_MATCH_CONFIG="$SANDBOX_DIR/sshd_match_config"
cat > "$SSHD_MATCH_CONFIG" << 'EOF'
# Testkonfiguration mit Match-Block
Port 22
PasswordAuthentication yes

Match Address 10.0.0.0/8
    PasswordAuthentication yes
EOF

out_match=$(PATH="$STUB_DIR:$PATH" \
    FAKE_HOME="$FAKE_HOME" \
    SSH_CONFIG="$SSHD_MATCH_CONFIG" \
    SYSTEMCTL_CALL_LOG="$SANDBOX_DIR/systemctl.log" \
    bash "$SANDBOX_DIR/harness-ssh.sh" "$SANDBOX_DIR" </dev/null 2>&1)

rc_match=$(echo "$out_match" | sed -n 's/^RC=//p')
pw_match=$(echo "$out_match" | sed -n 's/^PWLINE=//p')
blocks_match=$(echo "$out_match" | sed -n 's/^BLOCKS=//p' | head -n1)
port_match=$(echo "$out_match" | sed -n 's/^PORTLINE=//p' | head -n1)

assert_exit 2 "$rc_match" "Ein Match-Block führt zum Abbruch (echter Fehler)"

# Bei einem Match-Block darf die Härtung NICHT angewendet werden. Gemessen
# wird das am verwalteten Block: er darf nicht in der Datei stehen, und der
# SSH-Port muss unveraendert bleiben. (PWLINE ist hier nicht brauchbar - die
# Testkonfiguration enthaelt selbst "PasswordAuthentication yes".)
assert_eq "0" "$blocks_match" \
    "Bei einem Match-Block wird kein verwalteter Block geschrieben"
assert_eq "22" "$port_match" \
    "Bei einem Match-Block bleibt der SSH-Port unveraendert"

# 6b: Die sshd_config darf bei wiederholten Läufen nicht wachsen.
before_lines=$(wc -l < "$SSHD_BASE_CONFIG")
for _ in 1 2; do
    PATH="$STUB_DIR:$PATH" \
        FAKE_HOME="$FAKE_HOME" \
        SYSTEMCTL_CALL_LOG="$SANDBOX_DIR/systemctl.log" \
        bash "$SANDBOX_DIR/harness-ssh.sh" "$SANDBOX_DIR" </dev/null >/dev/null 2>&1
done
after_lines=$(wc -l < "$SSHD_BASE_CONFIG")
blocks=$(grep -c 'BEGIN setupv4' "$SSHD_BASE_CONFIG" 2>/dev/null || echo 0)

if [ "$before_lines" = "$after_lines" ]; then
    assert_true 0 "Die sshd_config wächst bei wiederholten Läufen nicht"
else
    fail "Die sshd_config wächst bei wiederholten Läufen nicht" \
        "vorher: $before_lines Zeilen, nachher: $after_lines Zeilen"
fi

assert_eq "1" "$blocks" "Der verwaltete Block existiert genau einmal"

# 6c: Der Audit muss die effektive Konfiguration auswerten (sshd -T) und
# nicht die Datei per Regex lesen.
SSHD_STUB_EXTRA_FILE="$SANDBOX_DIR/sshd-extra"
printf 'passwordauthentication yes\n' > "$SSHD_STUB_EXTRA_FILE"

out_audit=$(PATH="$STUB_DIR:$PATH" \
    FAKE_HOME="$FAKE_HOME" \
    SSHD_STUB_EXTRA="$SSHD_STUB_EXTRA_FILE" \
    SYSTEMCTL_CALL_LOG="$SANDBOX_DIR/systemctl.log" \
    bash "$SANDBOX_DIR/harness-ssh.sh" "$SANDBOX_DIR" </dev/null 2>&1)

audit_line=$(echo "$out_audit" | sed -n 's/^AUDIT=//p')

assert_contains "$audit_line" "abweichung" \
    "Der Audit meldet eine Abweichung, wenn sshd -T eine andere Konfiguration liefert"

# ==============================================================================
# 7. authorized_keys wird ergänzt, nicht überschrieben (H1)
# ==============================================================================
section "7. authorized_keys: vorhandene Schlüssel bleiben erhalten"

out_keys=$(bash "$SANDBOX_DIR/harness-users-keys.sh" "$SANDBOX_DIR" </dev/null 2>&1)

rc1=$(echo "$out_keys" | sed -n 's/^RC1=//p')
rc2=$(echo "$out_keys" | sed -n 's/^RC2=//p')
rc3=$(echo "$out_keys" | sed -n 's/^RC3=//p')
keys_count=$(echo "$out_keys" | sed -n 's/^KEYS=//p')
old_count=$(echo "$out_keys" | sed -n 's/^OLD=//p')
new_count=$(echo "$out_keys" | sed -n 's/^NEW=//p')

assert_exit 0 "$rc1" "Der erste Schlüssel wird hinterlegt"
assert_exit 0 "$rc2" "Der zweite Schlüssel wird ergänzt"
assert_exit 0 "$rc3" "Derselbe Schlüssel wird ohne Fehler erneut angeboten"
assert_eq "2" "$keys_count" "Die authorized_keys enthält genau zwei Schlüssel"
assert_eq "1" "$old_count" "Der vorhandene Schlüssel bleibt erhalten (kein Datenverlust)"
assert_eq "1" "$new_count" "Der neue Schlüssel wurde ergänzt"

# ==============================================================================
# 8. Die Passphrase landet nicht in der Prozessliste (H2)
# ==============================================================================
section "8. SSH-Passphrase wird nicht als Argument übergeben"

# Der Quelltext darf die Passphrase nicht mehr als Argument enthalten.
if grep -q 'ssh-keygen.*-N "\$users_passphrase"' "$SANDBOX_DIR/modules/50-users.sh"; then
    fail "Die Passphrase wird nicht als ssh-keygen-Argument übergeben" \
        "ssh-keygen -N \"\$users_passphrase\" ist noch im Quelltext"
else
    assert_true 0 "Die Passphrase wird nicht als ssh-keygen-Argument übergeben"
fi

out_keygen=$(bash "$SANDBOX_DIR/harness-keygen.sh" "$SANDBOX_DIR" </dev/null 2>&1)

rc_keygen=$(echo "$out_keygen" | sed -n 's/^RC=//p')
cipher=$(echo "$out_keygen" | sed -n 's/^CIPHER=//p')

assert_exit 0 "$rc_keygen" "Der SSH-Schlüssel wird mit Passphrase erzeugt"

if [ -n "$cipher" ] && [ "$cipher" != "none" ]; then
    assert_true 0 "Der erzeugte Schlüssel ist mit der Passphrase geschützt ($cipher)"
else
    fail "Der erzeugte Schlüssel ist mit der Passphrase geschützt" \
        "Chiffrname: '$cipher' (none = unverschlüsselt)"
fi

# ==============================================================================
# 9. SHARED_DIR wird geprüft (H3)
# ==============================================================================
section "9. Geteiltes Verzeichnis: ungültige Pfade werden abgelehnt"

out_shared=$(bash "$SANDBOX_DIR/harness-shared-dir.sh" "$SANDBOX_DIR" </dev/null 2>&1)

invalid_list="$SANDBOX_DIR/invalid_paths"
valid_list="$SANDBOX_DIR/valid_paths"
echo "$out_shared" | grep '^INVALID=' | sed 's/^INVALID=//' > "$invalid_list"
echo "$out_shared" | grep '^VALID=' | sed 's/^VALID=//' > "$valid_list"

for bad_path in "/" "/etc" "/opt/../etc" "/usr" "/var" "/root" "/bin" "/sbin" "/lib" "/boot"; do
    if grep -qxF "$bad_path" "$invalid_list"; then
        assert_true 0 "Der Pfad '$bad_path' wird abgelehnt"
    else
        fail "Der Pfad '$bad_path' wird abgelehnt" \
            "erwartet: INVALID=$bad_path"
    fi
done

for good_path in "/srv" "/srv/projekte" "/opt" "/opt/apps" "/home/admin"; do
    if grep -qxF "$good_path" "$valid_list"; then
        assert_true 0 "Der Pfad '$good_path' wird akzeptiert"
    else
        fail "Der Pfad '$good_path' wird akzeptiert" \
            "erwartet: VALID=$good_path"
    fi
done

rc_shared=$(echo "$out_shared" | sed -n 's/^RC_SHARED=//p')
rechte_cmds=$(echo "$out_shared" | sed -n 's/^RECHTE_CMDS=//p')

assert_exit 2 "$rc_shared" "Der nicht-interaktive Lauf lehnt einen ungültigen SHARED_DIR ab"
assert_eq "0" "$rechte_cmds" "Bei einem ungültigen SHARED_DIR werden keine Rechte geändert"

# ==============================================================================
# 10. /etc/hosts: IP-Zuordnung und Aliase bleiben erhalten (H5)
# ==============================================================================
section "10. /etc/hosts: statische IP und Aliase bleiben erhalten"

HOSTS_TEST="$SANDBOX_DIR/hosts"
cat > "$HOSTS_TEST" << 'EOF'
127.0.0.1 localhost
10.0.0.5 myserver othername
::1 localhost ip6-localhost
EOF

out_hosts=$(bash "$SANDBOX_DIR/harness-hosts.sh" "$SANDBOX_DIR" </dev/null 2>&1)
rc_hosts=$(echo "$out_hosts" | sed -n 's/^RC=//p')

assert_exit 0 "$rc_hosts" "Die Aktualisierung von /etc/hosts gelingt"

if echo "$out_hosts" | grep -q "^10.0.0.5 myserver othername$"; then
    assert_true 0 "Die statische IP-Zeile mit Alias bleibt unverändert erhalten"
else
    fail "Die statische IP-Zeile mit Alias bleibt unverändert erhalten" \
        "$(echo "$out_hosts" | tr '\n' '|')"
fi

if echo "$out_hosts" | grep -q "^127.0.1.1 newname$"; then
    assert_true 0 "Der neue Hostname bekommt eine eigene 127.0.1.1-Zeile"
else
    fail "Der neue Hostname bekommt eine eigene 127.0.1.1-Zeile" \
        "$(echo "$out_hosts" | tr '\n' '|')"
fi

if echo "$out_hosts" | grep -q "^127.0.0.1 localhost$"; then
    assert_true 0 "Der localhost-Eintrag bleibt erhalten"
else
    fail "Der localhost-Eintrag bleibt erhalten" \
        "$(echo "$out_hosts" | tr '\n' '|')"
fi

# 10b: Die 127.0.1.1-Zeile wird in der Namensliste angepasst, nicht ersetzt.
HOSTS_TEST2="$SANDBOX_DIR/hosts2"
cat > "$HOSTS_TEST2" << 'EOF'
127.0.1.1 myserver localhost
10.0.0.5 othername
EOF

out_hosts2=$(HOSTS_TEST="$HOSTS_TEST2" bash "$SANDBOX_DIR/harness-hosts.sh" "$SANDBOX_DIR" </dev/null 2>&1)

if echo "$out_hosts2" | grep -q "^127.0.1.1 localhost$"; then
    assert_true 0 "Die Namensliste der 127.0.1.1-Zeile wird angepasst (Alias bleibt)"
else
    fail "Die Namensliste der 127.0.1.1-Zeile wird angepasst (Alias bleibt)" \
        "$(echo "$out_hosts2" | tr '\n' '|')"
fi

if echo "$out_hosts2" | grep -q "^10.0.0.5 othername$"; then
    assert_true 0 "Die Zeile mit der statischen IP bleibt unverändert"
else
    fail "Die Zeile mit der statischen IP bleibt unverändert" \
        "$(echo "$out_hosts2" | tr '\n' '|')"
fi

# ==============================================================================
# 11. Benutzer-Löschung entfernt alle Gruppenmitgliedschaften (M1)
# ==============================================================================
section "11. Benutzer-Löschung entfernt alle Gruppenmitgliedschaften"

DELETE_LOG="$SANDBOX_DIR/harness-delete-user.log"
rm -f "$DELETE_LOG"

out_delete=$(PATH="$STUB_DIR:$PATH" \
    FAKE_GROUPS="sudo wheel remotessh opt-admins docker lxd" \
    bash "$SANDBOX_DIR/harness-delete-user.sh" "$SANDBOX_DIR" </dev/null 2>&1)

for g in opt-admins docker lxd; do
    if grep -q "gpasswd -d testadmin $g" "$DELETE_LOG" 2>/dev/null; then
        assert_true 0 "Die Mitgliedschaft in '$g' wird entfernt"
    else
        fail "Die Mitgliedschaft in '$g' wird entfernt" \
            "$(cat "$DELETE_LOG" 2>/dev/null | tr '\n' '|')"
    fi
done

# ==============================================================================
# 12. Tuning und Zeitzone melden Fehler korrekt (M3, M4, M6, M10)
# ==============================================================================
section "12. Tuning und Zeitzone: Fehler werden als Fehler gemeldet"

out_tuning=$(bash "$SANDBOX_DIR/harness-tuning.sh" "$SANDBOX_DIR" </dev/null 2>&1)

rc_main=$(echo "$out_tuning" | sed -n 's/^RC_MAIN=//p')
rc_journald=$(echo "$out_tuning" | sed -n 's/^RC_JOURNALD=//p')
journald_file=$(echo "$out_tuning" | sed -n 's/^JOURNALD_FILE=//p')
plan_lines=$(echo "$out_tuning" | sed -n 's/^PLAN_LINES=//p')
plan_swappiness=$(echo "$out_tuning" | sed -n 's/^PLAN_SWAPPINESS=//p')
plan_keys=$(echo "$out_tuning" | sed -n 's/^PLAN_KEYS=//p')

assert_exit 2 "$rc_main" "Das Tuning meldet einen Fehler, wenn ein angeforderter Teil fehlschlägt"
assert_exit 2 "$rc_journald" "Ein ungültiger journald-Wert wird abgelehnt"
assert_eq "fehlt" "$journald_file" "Bei einem ungültigen journald-Wert wird keine Datei geschrieben"
assert_eq "1" "$plan_swappiness" "vm.swappiness = 1 steht im Plan (nicht übersprungen)"

# Der Plan muss jeden Zielwert enthalten. Geprueft wird je Schluessel - die
# Zeilenzahl taugt nicht als Mass, weil das IP-Forwarding nur mit Docker
# dazukommt und die Zahl damit vom Rechner abhaengt.
for key in vm.swappiness vm.max_map_count fs.file-max \
           fs.inotify.max_user_instances fs.inotify.max_user_watches \
           net.core.somaxconn net.ipv4.tcp_syncookies; do
    if printf '%s' "$plan_keys" | tr ',' '\n' | grep -qxF "$key"; then
        assert_true 0 "Der sysctl-Plan enthaelt $key"
    else
        fail "Der sysctl-Plan enthaelt $key" "Plan: $plan_keys"
    fi
done

# Und er darf nicht leer sein.
if [ "${plan_lines:-0}" -ge 7 ]; then
    assert_true 0 "Der sysctl-Plan hat mindestens sieben Zielwerte ($plan_lines)"
else
    fail "Der sysctl-Plan hat mindestens sieben Zielwerte" "nur $plan_lines"
fi

# Zeitzone: ein fehlgeschlagener timedatectl-Aufruf muss abbrechen.
cat > "$STUB_DIR/timedatectl" << 'STUB'
#!/bin/bash
case "$*" in
    *set-timezone*) exit 1 ;;
    *) exit 0 ;;
esac
STUB
chmod +x "$STUB_DIR/timedatectl"

out_tz=$(PATH="$STUB_DIR:$PATH" \
    bash "$SANDBOX_DIR/harness-timezone.sh" "$SANDBOX_DIR" </dev/null 2>&1)
rc_tz=$(echo "$out_tz" | sed -n 's/^RC=//p')

assert_exit 1 "$rc_tz" "Ein fehlgeschlagenes Setzen der Zeitzone bricht ab"

test_summary
