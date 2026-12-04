#!/bin/bash
# ==============================================================================
# Modul: docker
# ==============================================================================
# Installiert Docker inklusive Compose-Plugin und konfiguriert den Daemon:
# IPv6, MTU, Logging-Rotation, getrennte Adress-Pools für IPv4 und IPv6 sowie
# live-restore (außer im Swarm-Modus, da dort nicht kompatibel).
#
# Docker überschreibt die Firewall-Regeln für seine Container - deshalb werden
# hier die Docker-Netze in ufw freigegeben und die Forward-Policy angepasst,
# sonst bleiben die Container nicht erreichbar.
#
# Config:
#   INSTALL_DOCKER - Docker installieren/konfigurieren (Default true)
#   ADMIN_USER     - Benutzer, der zur docker-Gruppe kommt (optional)
#
# DOCKER_FORWARD_POLICY - wie weit die Weiterleitung geöffnet wird:
#   accept (Default) - die globale Forward-Policy wird auf ACCEPT gesetzt.
#                      Das öffnet JEDEN Forward-Verkehr, nicht nur Docker.
#   docker           - die Weiterleitung wird auf die Docker-Netze begrenzt
#                      (ufw route). Wo ufw das nicht kann, wird auf "accept"
#                      zurückgefallen und das gemeldet.
#   drop             - die Forward-Policy wird nicht angefasst.
#
# Hinweis: DOCKER_FORWARD_POLICY ist bewusst eine Modul-Variable. Sie wird
# wie die anderen Schalter aus der Umgebung oder der Config gelesen; für die
# Nutzung in einer setup.conf müsste der Schlüssel in lib/config.sh unter
# CONFIG_KNOWN_KEYS ergänzt werden.
# ==============================================================================

MODULE_ID="docker"
MODULE_NAME="Docker"
MODULE_DESC="Docker mit Compose, daemon.json (IPv6, MTU, Log-Rotation)"
MODULE_ORDER=80
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("docker" "software")

# "base" gehoert zum System und laeuft immer mit, "software" ist
# installierbare Software und im Auswahlmenue waehlbar.
MODULE_CATEGORY="software"
MODULE_SWITCH="INSTALL_DOCKER"

DOCKER_DAEMON_JSON="/etc/docker/daemon.json"
# Verzeichnis der Docker-Konfiguration. Ausgelagert, damit die Tests nicht
# nach /etc/docker schreiben müssen.
DOCKER_CONFIG_DIR="${DOCKER_CONFIG_DIR:-/etc/docker}"
DOCKER_IPV4_POOL_BASE="172.25.0.0/16"
DOCKER_IPV4_POOL_SIZE=24
DOCKER_IPV6_FIXED_CIDR="fd00:db8:1::/64"
DOCKER_IPV6_POOL_BASE="fd00:db8:10::/56"
DOCKER_IPV6_POOL_SIZE=64
DOCKER_MTU=1450

# Wie weit die Forward-Policy geöffnet wird - siehe Kopfzeile.
DOCKER_FORWARD_POLICY="${DOCKER_FORWARD_POLICY:-accept}"

# v3 benutzte hier $VERSION_CODENAME aus dem eigenen OS-Block. detect_os() in v4
# setzt diese Variable nicht, deshalb wird das Codename direkt aus os-release
# gelesen.
docker_os_codename() {
    local codename=""

    if [ -r /etc/os-release ]; then
        codename=$( . /etc/os-release 2>/dev/null && echo "${VERSION_CODENAME:-}" )
    fi

    echo "$codename"
}

docker_write_daemon_json() {
    local live_restore="$1"
    local fragment

    # Rückgabe:
    #   0 - die Datei ist geschrieben (oder war bereits korrekt)
    #   1 - Fehler: die Datei konnte nicht geschrieben werden
    #   2 - Blocker: die Datei blieb unangetastet, der Lauf darf aber keinen
    #       Erfolg melden (fehlendes python3 bei vorhandener Datei)
    #
    # Im Dry-Run darf nicht geschrieben werden - sonst würde die echte
    # daemon.json beim Testlauf überschrieben.
    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde schreiben: ${DOCKER_DAEMON_JSON}${C_RESET}" >&2
        echo "             mtu=${DOCKER_MTU}, live-restore=${live_restore}, ipv6=true"
        return 0
    fi

    if ! mkdir -p "$DOCKER_CONFIG_DIR"; then
        error "Das Verzeichnis $DOCKER_CONFIG_DIR konnte nicht angelegt werden."
        return 1
    fi

    # Die Modulwerte als JSON-Fragment. Sie werden mit der vorhandenen Datei
    # zusammengeführt statt sie zu überschreiben - sonst gingen fremde
    # Schlüssel (data-root, registry-mirrors, insecure-registries,
    # default-runtime, log-level ...) verloren.
    fragment="$(cat << EOF
{
  "mtu": ${DOCKER_MTU},
  "live-restore": ${live_restore},
  "metrics-addr": "127.0.0.1:9323",
  "experimental": true,
  "ipv6": true,
  "fixed-cidr-v6": "${DOCKER_IPV6_FIXED_CIDR}",
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  },
  "default-address-pools": [
    {
      "base": "${DOCKER_IPV4_POOL_BASE}",
      "size": ${DOCKER_IPV4_POOL_SIZE}
    },
    {
      "base": "${DOCKER_IPV6_POOL_BASE}",
      "size": ${DOCKER_IPV6_POOL_SIZE}
    }
  ]
}
EOF
)"

    # Ohne python3 lässt sich die vorhandene Datei nicht parsen. Sie wird
    # dann nicht ungefragt überschrieben - der Benutzer entscheidet.
    #
    # Bleibt die Datei unangetastet, ist das ein BLOCKER und kein Erfolg:
    # der Docker-Daemon liefe dann ohne die erwartete Konfiguration (IPv6,
    # MTU, Log-Rotation). "Unverändert" zu melden wäre eine falsche
    # Zusage.
    if ! command -v python3 >/dev/null 2>&1; then
        if [ -s "$DOCKER_DAEMON_JSON" ]; then
            error "python3 ist nicht installiert - '$DOCKER_DAEMON_JSON' kann nicht zusammengeführt werden."
            if ! ask_yes_no "Soll '$DOCKER_DAEMON_JSON' trotzdem durch die Modulwerte ersetzt werden?" "n"; then
                info "'$DOCKER_DAEMON_JSON' bleibt unverändert - die Docker-Konfiguration ist damit unvollständig."
                return 2
            fi
        fi
        if ! printf '%s\n' "$fragment" > "$DOCKER_DAEMON_JSON"; then
            error "'$DOCKER_DAEMON_JSON' konnte nicht geschrieben werden."
            return 1
        fi
        debug "'$DOCKER_DAEMON_JSON' neu angelegt."
        return 0
    fi

    if DOCKER_JSON_FRAGMENT="$fragment" python3 - "$DOCKER_DAEMON_JSON" << 'DOCKERPYEOF'
import json, os, shutil, sys

path = sys.argv[1]

try:
    with open(path) as f:
        data = json.load(f)
except FileNotFoundError:
    data = {}
except json.JSONDecodeError as e:
    print(f"FEHLER: {path} enthaelt kein gueltiges JSON: {e}", file=sys.stderr)
    sys.exit(1)

if not isinstance(data, dict):
    print("FEHLER: unerwarteter Aufbau in daemon.json", file=sys.stderr)
    sys.exit(1)

try:
    fragment = json.loads(os.environ["DOCKER_JSON_FRAGMENT"])
except (KeyError, json.JSONDecodeError) as e:
    print(f"FEHLER: Modulwerte sind kein gueltiges JSON: {e}", file=sys.stderr)
    sys.exit(1)

# Die Modulwerte gewinnen bei den von ihnen verwalteten Schluesseln - alle
# anderen vorhandenen Schluessel bleiben erhalten.
data.update(fragment)

tmp = path + ".docker-tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.chmod(tmp, 0o644)
shutil.move(tmp, path)
DOCKERPYEOF
    then
        debug "Bestehende Einstellungen in '$DOCKER_DAEMON_JSON' wurden erhalten."
        return 0
    fi

    # Bei ungültigem JSON bricht der Python-Block ab, BEVOR geschrieben wird.
    # Die kaputte Datei bleibt liegen und wird nicht überschrieben - der
    # Aufrufer bricht ab, statt Erfolg zu melden.
    error "Aktualisierung von '$DOCKER_DAEMON_JSON' fehlgeschlagen."
    error "Die Datei wurde nicht überschrieben - bitte den Inhalt prüfen."
    return 1
}

# Der Fingerabdruck der daemon.json.
#
# Damit wird erkannt, ob sich die Datei tatsächlich geändert hat. Nur dann
# muss der Docker-Daemon neu gestartet werden - ein Neustart bricht laufende
# Container ab und ist auf einem Produktivserver ein unkontrollierter Ausfall.
docker_daemon_json_hash() {
    local file="$1"

    if [ ! -f "$file" ]; then
        echo ""
        return 0
    fi

    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" 2>/dev/null | awk '{print $1}'
    elif command -v md5sum >/dev/null 2>&1; then
        md5sum "$file" 2>/dev/null | awk '{print $1}'
    else
        stat -c '%Y:%s' "$file" 2>/dev/null || echo ""
    fi
}

# Kann diese ufw-Version Route-Regeln? ("ufw route" gibt es ab 0.35)
docker_ufw_supports_route() {
    local version major minor

    command -v ufw >/dev/null 2>&1 || return 1

    version="$(ufw --version 2>/dev/null | head -n1)"
    version="${version##* }"
    major="${version%%.*}"
    minor="${version#*.}"
    minor="${minor%%.*}"

    case "$major" in
        ''|*[!0-9]*) return 1 ;;
    esac
    case "$minor" in
        ''|*[!0-9]*) minor=0 ;;
    esac

    [ "$major" -gt 0 ] && return 0
    [ "$minor" -ge 35 ] && return 0
    return 1
}

# Forward-Policy: global ACCEPT (öffnet JEDEN Forward-Verkehr).
docker_forward_policy_accept() {
    if [ -f /etc/default/ufw ]; then
        create_backup /etc/default/ufw
        run_eval "sed -i 's/^DEFAULT_FORWARD_POLICY=\"DROP\"/DEFAULT_FORWARD_POLICY=\"ACCEPT\"/' /etc/default/ufw"
    fi
}

# Forward-Policy: Weiterleitung nur fuer die Docker-Netze.
docker_forward_policy_docker_nets() {
    local cidr

    for cidr in "$DOCKER_IPV4_POOL_BASE" "$DOCKER_IPV6_FIXED_CIDR" "$DOCKER_IPV6_POOL_BASE"; do
        # Verkehr vom Container nach aussen
        run_eval "ufw route allow from ${cidr} to any"
        # Verkehr von aussen zu einem Container (veroeffentlichte Ports) -
        # das Paket ist im Filter bereits per DNAT auf die Container-IP
        # umgeschrieben.
        run_eval "ufw route allow to ${cidr}"
    done
}

docker_configure_ufw() {
    [ "$FIREWALL_CMD" = "ufw" ] || return 0

    info "Konfiguriere UFW für Docker..."

    case "$DOCKER_FORWARD_POLICY" in
        accept)
            warning "Forward-Policy: global ACCEPT - das öffnet JEDEN Forward-Verkehr, nicht nur Docker."
            warning "Mit DOCKER_FORWARD_POLICY=docker bleibt die Weiterleitung auf die Docker-Netze begrenzt."
            docker_forward_policy_accept
            ;;
        drop)
            info "Forward-Policy: unverändert (DOCKER_FORWARD_POLICY=drop)."
            ;;
        docker)
            if docker_ufw_supports_route; then
                info "Forward-Policy: Weiterleitung auf die Docker-Netze begrenzt."
                docker_forward_policy_docker_nets
            else
                warning "Diese ufw-Version kennt keine Route-Regeln - es wird global freigegeben."
                docker_forward_policy_accept
            fi
            ;;
        *)
            warning "Unbekannter Wert für DOCKER_FORWARD_POLICY: '$DOCKER_FORWARD_POLICY' - die Forward-Policy bleibt unverändert."
            ;;
    esac

    run_eval "ufw allow from ${DOCKER_IPV4_POOL_BASE} to any"
    run_eval "ufw allow from ${DOCKER_IPV6_FIXED_CIDR} to any"
    run_eval "ufw allow from ${DOCKER_IPV6_POOL_BASE} to any"
    run_eval "ufw reload"

    success "UFW für Docker konfiguriert."
    return 0
}

docker_create_newt_network() {
    if ! ask_yes_no "Möchten Sie das Docker-Netzwerk 'newt_talk' erstellen? (Empfohlen für Container-Isolation mit IPv6)" "y"; then
        info "Docker-Netzwerk 'newt_talk' wird übersprungen."
        return 0
    fi

    info "Erstelle Docker-Netzwerk 'newt_talk'..."
    run_eval "docker network rm newt_talk 2>/dev/null || true"

    if run_eval "docker network create \
            --opt com.docker.network.driver.mtu=${DOCKER_MTU} \
            --ipv6 \
            --subnet=172.25.0.0/24 \
            --subnet=fd00:db8:10:0::/64 \
            newt_talk"; then
        success "Docker-Netzwerk 'newt_talk' erstellt."
    else
        warning "Docker-Netzwerk 'newt_talk' konnte nicht erstellt werden."
    fi

    return 0
}

docker_add_user_to_group() {
    local user
    user="$(config_get ADMIN_USER)"

    if [ -z "$user" ]; then
        debug "ADMIN_USER nicht gesetzt - docker-Gruppe wird nicht verändert."
        return 0
    fi

    if ! id "$user" >/dev/null 2>&1; then
        warning "Benutzer '$user' existiert nicht - docker-Gruppe bleibt unverändert."
        return 0
    fi

    run_cmd usermod -aG docker "$user"
    success "Benutzer '$user' zur docker-Gruppe hinzugefügt."
    warning "Neuanmeldung erforderlich für docker-Gruppe."
    return 0
}

docker_install() {
    case "$OS_ID" in
        ubuntu|debian)
            info "Installiere Docker über offizielles Repository..."
            install_package "apt-transport-https ca-certificates curl gnupg lsb-release" || return 1

            local codename repo_line
            codename="$(docker_os_codename)"
            if [ -z "$codename" ]; then
                warning "VERSION_CODENAME konnte nicht gelesen werden - Repository-Eintrag wird übersprungen."
                return 1
            fi
            debug "VERSION_CODENAME: $codename"

            run_eval "curl -fsSL https://download.docker.com/linux/${OS_ID}/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg" || return 1

            repo_line="deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/${OS_ID} ${codename} stable"
            run_eval "echo '${repo_line}' > /etc/apt/sources.list.d/docker.list" || return 1

            run_eval "$PKG_UPDATE" || return 1
            install_package "docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin" || return 1
            ;;
        centos|rhel|rocky|almalinux)
            info "Installiere Docker über yum/dnf Repository..."
            if [ "$PKG_MANAGER" = "dnf" ]; then
                run_eval "dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo" || return 1
            else
                run_eval "yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo" || return 1
            fi
            install_package "docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin" || return 1
            ;;
        fedora)
            info "Installiere Docker über dnf Repository..."
            run_eval "dnf config-manager --add-repo https://download.docker.com/linux/fedora/docker-ce.repo" || return 1
            install_package "docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin" || return 1
            ;;
        *)
            warning "Docker-Installation für $OS_ID nicht über offizielles Repo unterstützt. Versuche Standard-Paket."
            install_package "docker.io docker-compose" || install_package "docker" || return 1
            ;;
    esac

    return 0
}

module_main() {
    local swarm_mode=false live_restore
    local daemon_rc=0
    local hash_before="" hash_after=""

    if ! module_switch_enabled INSTALL_DOCKER; then
        skip "Docker ist nicht aktiviert (INSTALL_DOCKER=false)."
        return 1
    fi

    info "Prüfe Docker-Installation..."

    if command -v docker >/dev/null 2>&1; then
        success "Docker ist bereits installiert: $(docker --version)"
        # Prüfe ob IPv6 in daemon.json aktiviert ist
        if [ -f "$DOCKER_DAEMON_JSON" ] && grep -q '"ipv6": true' "$DOCKER_DAEMON_JSON" 2>/dev/null; then
            debug "IPv6 in Docker daemon.json ist aktiviert"
        else
            debug "IPv6 in Docker nicht aktiviert"
        fi
        # Nur die Installation selbst wird übersprungen - die Konfiguration
        # (daemon.json) und die ufw-Integration laufen auch hier. Sonst
        # bliebe /etc/default/ufw auf DEFAULT_FORWARD_POLICY="DROP", obwohl
        # genau das dieses Modul reparieren soll.
    else
        info "Installiere Docker und Docker Compose automatisch..."
        debug "Starte Docker-Installation"
        log_action "DOCKER" "Starting automatic Docker installation"

        docker_install
        if [ $? -ne 0 ]; then
            error "Docker-Installation fehlgeschlagen"
            log_action "DOCKER" "Docker installation failed"
            return 2
        fi

        manage_service enable docker
        manage_service start docker

        # Docker-Installation verifizieren
        if ! command -v docker >/dev/null 2>&1; then
            error "Docker-Installation fehlgeschlagen"
            log_action "DOCKER" "Docker installation failed"
            return 2
        fi

        success "✅ Docker erfolgreich installiert: $(docker --version)"
        log_action "DOCKER" "Docker installed successfully"
    fi

    # --- Docker-Konfiguration (daemon.json) ---
    info "Konfiguriere Docker Daemon..."
    create_backup "$DOCKER_DAEMON_JSON"

    # Docker Swarm Abfrage
    if ask_yes_no "Wird dieser Server Teil eines Docker Swarm Clusters?" "n"; then
        swarm_mode=true
        warning "Docker Swarm Modus: live-restore wird deaktiviert (nicht kompatibel mit Swarm)"
        log_action "DOCKER" "Docker Swarm mode enabled"
    fi

    # live-restore nur wenn KEIN Swarm
    if [ "$swarm_mode" = true ]; then
        live_restore="false"
    else
        live_restore="true"
    fi

    # Der Fingerabdruck VOR dem Schreiben - nur bei einer tatsächlichen
    # Änderung muss der Docker-Daemon neu gestartet werden.
    hash_before="$(docker_daemon_json_hash "$DOCKER_DAEMON_JSON")"

    docker_write_daemon_json "$live_restore"
    daemon_rc=$?

    hash_after="$(docker_daemon_json_hash "$DOCKER_DAEMON_JSON")"

    case "$daemon_rc" in
        0)
            success "Docker daemon.json konfiguriert."
            ;;
        2)
            # Blocker: die Datei blieb unangetastet. Ein Erfolg wäre hier
            # eine falsche Zusage - der Daemon liefe ohne die erwartete
            # Konfiguration.
            error "Docker daemon.json konnte nicht konfiguriert werden - die Datei blieb unverändert."
            return 2
            ;;
        *)
            error "Docker daemon.json konnte nicht geschrieben werden."
            return 2
            ;;
    esac

    if [ "$swarm_mode" = true ]; then
        info "Swarm-Modus: live-restore=false gesetzt"
    fi

    # UFW für Docker konfigurieren
    docker_configure_ufw

    # Docker neu starten - aber NUR wenn sich die daemon.json geändert hat.
    # Ein Neustart bricht alle laufenden Container ab; auf einem Server mit
    # vielen Containern ist das ein unkontrollierter Ausfall pro Setup-Lauf.
    if [ "$DRY_RUN" = "1" ]; then
        # Im Trockenlauf wird nichts geschrieben - der Neustart ist trotzdem
        # zu sehen, weil er beim echten Lauf nötig wäre.
        manage_service restart docker
    elif [ "$hash_before" != "$hash_after" ]; then
        info "daemon.json hat sich geändert - Docker wird neu gestartet..."
        manage_service restart docker
    else
        debug "daemon.json ist unverändert - kein Docker-Neustart."
    fi

    # newt_talk Netzwerk erstellen (optional)
    docker_create_newt_network

    # Benutzer zur docker-Gruppe hinzufügen
    docker_add_user_to_group

    return 0
}

# Versionsangabe fuer Status und Erfolgsmeldung.
# Das Binary kann vorhanden sein, ohne dass eine Versionsausgabe entsteht
# (etwa ein nicht integrierter Docker-Desktop-Stub im PATH). Manche Wrapper
# schreiben dabei mehrzeilige Texte auf stdout - die Statuszeile darf aber
# genau eine Zeile sein, deshalb wird nur die erste Zeile ausgewertet und
# gegen das erwartete Muster geprueft.
docker_version() {
    local version
    version="$(docker --version 2>/dev/null | head -n1)"

    if [[ "$version" == Docker\ version* ]]; then
        echo "$version"
    else
        echo "Docker installiert (Version nicht abfragbar)"
    fi
}

module_status() {
    if ! command -v docker >/dev/null 2>&1; then
        echo "nicht installiert"
    elif [ -f "$DOCKER_DAEMON_JSON" ] && grep -q '"ipv6": true' "$DOCKER_DAEMON_JSON" 2>/dev/null; then
        echo "$(docker_version), IPv6 aktiv"
    else
        echo "$(docker_version), IPv6 nicht aktiviert"
    fi
}

# Ziel: Docker ist installiert und die daemon.json aktiviert IPv6 - ohne die
# beiden nächsten Module (Pangolin/NetBird) laeuft auf diesem Server nichts.
module_audit() {
    if ! module_switch_enabled INSTALL_DOCKER; then
        echo "info|Docker mit daemon.json (IPv6)|INSTALL_DOCKER ist nicht gesetzt"
        return 0
    fi

    if ! command -v docker >/dev/null 2>&1; then
        echo "abweichung|docker ist nicht installiert|Docker mit daemon.json (IPv6)"
        return 0
    fi

    if [ ! -f "$DOCKER_DAEMON_JSON" ]; then
        echo "abweichung|$DOCKER_DAEMON_JSON fehlt|Docker mit daemon.json (IPv6)"
        return 0
    fi

    if grep -q '"ipv6": true' "$DOCKER_DAEMON_JSON" 2>/dev/null; then
        echo "ok|$(docker_version), daemon.json mit IPv6"
    else
        echo "abweichung|$(docker_version), aber keine IPv6-Konfiguration|Docker mit daemon.json (IPv6)"
    fi
    return 0
}
