#!/bin/bash
# ==============================================================================
# setupv4/lib/os.sh - Betriebssystem, Paketmanager, Services
# ==============================================================================
# Stellt die distributionsabhängigen Funktionen bereit. Alle Module, die Pakete
# installieren oder Services steuern, greifen ausschliesslich auf diese Datei zu.
# ==============================================================================

# --- Reboot-Erkennung ---
# Prüft, ob ein Neustart nötig ist - der typische Fall ist ein durch
# unattended-upgrades installierter neuer Kernel, der ohne Neustart
# nicht aktiv wird.
#
# ACHTUNG: die Funktion ist ein invertiertes Praedikat. 0 heisst "KEIN
# Neustart noetig", 1 heisst "Neustart noetig". Jede Verwendung muss die
# Inversion mitdenken - der Name darf nicht umgedeutet werden, weil
# setup.sh und das Verify-Modul die alte Semantik verwenden.
#
# Rückgabe:  0 = kein Neustart nötig
#            1 = Neustart nötig, Begründung in $REBOOT_REASONS
REBOOT_REASONS=""
REBOOT_SOURCE=""

reboot_required() {
    REBOOT_REASONS=""
    REBOOT_SOURCE=""

    # Signal 1: expliziter Marker von needrestart / unattended-upgrades
    # (Debian, Ubuntu). /var/run ist meist ein Symlink auf /run.
    local marker=""
    for marker in /run/reboot-required /var/run/reboot-required; do
        if [ -f "$marker" ]; then
            REBOOT_SOURCE="Marker $marker"
            local pkgs=""
            for pkgs in /run/reboot-required.pkgs /var/run/reboot-required.pkgs; do
                if [ -f "$pkgs" ]; then
                    REBOOT_REASONS=$(tr '\n' ' ' < "$pkgs" 2>/dev/null | xargs)
                    break
                fi
            done
            [ -z "$REBOOT_REASONS" ] && REBOOT_REASONS="Systemaktualisierung"
            return 1
        fi
    done

    # Signal 2: laufender Kernel weicht vom neuesten installierten ab.
    # Funktioniert distributionsübergreifend, im Gegensatz zum Marker oben.
    local running newest highest
    running="$(uname -r)"
    newest="$(ls -1 /lib/modules/ 2>/dev/null | sort -V | tail -n 1)"
    if [ -n "$newest" ] && [ "$running" != "$newest" ]; then
        highest="$(printf '%s\n%s\n' "$running" "$newest" | sort -V | tail -n 1)"
        # Nur melden, wenn die installierte Version auch die neuere ist -
        # ein bewusst zurückgesetzter Kernel ist keine Reboot-Aufforderung.
        if [ "$highest" = "$newest" ]; then
            REBOOT_SOURCE="Kernelvergleich /lib/modules"
            REBOOT_REASONS="Kernel ${running} läuft, ${newest} ist installiert"
            return 1
        fi
    fi

    return 0
}

# Maskiert Geheimnisse in einer Befehlszeile, bevor sie protokolliert wird.
# Ohne das landen Passphrasen (ssh-keygen -N ...), Setup-Keys
# (netbird up --setup-key ...) und API-Tokens im Klartext im Logfile.
#
# Abgedeckt sind:
#   * "--schluessel wert"      (getrenntes Wort)
#   * "--schluessel=wert"      (Wert haengt am Schluessel)
#   * "-Nwert"                 (Kurzoption mit angeklebtem Wert)
#   * "NAME=wert"             (Umgebungszuweisung vor dem Kommando)
#   * "docker login -p wert"  (Kurzoption mit eigenem Wertewort)
mask_command_secrets() {
    local cmd="$1"
    local -a parts=()
    local part mask_next=0 base_cmd="" seen_cmd=0

    read -ra parts <<< "$cmd"

    for part in "${parts[@]}"; do
        # 1) Umgebungszuweisung vor dem Kommando: NAME=wert
        if [ "$seen_cmd" = "0" ]; then
            case "$part" in
                [A-Za-z_]*=*)
                    if secret_variable_name "${part%%=*}"; then
                        part="${part%%=*}=****"
                    fi
                    printf '%s ' "$part"
                    continue
                    ;;
                -*)
                    : # noch kein Kommando - eine Option direkt vorne
                    ;;
                *)
                    seen_cmd=1
                    base_cmd="$(basename -- "$part" 2>/dev/null)"
                    ;;
            esac
        fi

        # 2) Der Wert des vorigen Schluessels wird maskiert
        if [ "$mask_next" = "1" ]; then
            part="****"
            mask_next=0
        fi

        # 3) "--schluessel=wert"
        case "$part" in
            --password=*|--passphrase=*|--token=*|--setup-key=*|--api-key=*|\
            --secret=*|--key=*|--pass=*)
                part="${part%%=*}=****"
                ;;
        esac

        # 4) Kurzoption mit angeklebtem Wert: "-Nwert", "-pwert"
        case "$part" in
            -N?*)
                part="-N****"
                ;;
            -p?*)
                # "-p" traegt nur bei docker ein Geheimnis (docker login -p).
                # Bei iptables ("-p tcp") waere das Maskieren falsch.
                if [ "$base_cmd" = "docker" ]; then
                    part="-p****"
                fi
                ;;
        esac

        # 5) Schluessel, dessen Wert im naechsten Wort steht
        case "$part" in
            -N|--password|--passphrase|--token|--setup-key|--api-key|\
            --secret|--key|--pass)
                mask_next=1
                ;;
            -p)
                if [ "$base_cmd" = "docker" ]; then
                    mask_next=1
                fi
                ;;
        esac

        printf '%s ' "$part"
    done | sed 's/ $//'
}

# Heisst der Name einer Umgebungsvariablen nach einem Geheimnis?
#
# Bewusst nicht jede Variable mit "KEY" im Namen: SSH_KEY_TYPE oder
# GIT_KEY_COMMENT_DOMAIN sind keine Geheimnisse und sollen im Log lesbar
# bleiben.
secret_variable_name() {
    local name="$1"
    case "$name" in
        *TOKEN*|*SECRET*|*PASSWORD*|*PASSWD*|*PASSKEY*|*CREDENTIAL*|\
        *API_KEY*|*ACCESS_KEY*|*PRIVATE_KEY*|*SETUP_KEY*|*SPK*)
            return 0
            ;;
    esac
    return 1
}

# Führt einen Befehl aus - im Dry-Run-Modus wird nur angezeigt.
run_cmd() {
    if [ "$DRY_RUN" = "1" ]; then
        local safe
        safe="$(mask_command_secrets "$*")"
        echo -e "${C_MAGENTA}[DRY-RUN] ${safe}${C_RESET}" >&2
        log_action "DRY-RUN" "$safe"
        return 0
    fi
    "$@"
}

# Wie run_cmd, aber für Zeichenketten (wird intern evaluiert)
run_eval() {
    if [ "$DRY_RUN" = "1" ]; then
        local safe
        safe="$(mask_command_secrets "$1")"
        echo -e "${C_MAGENTA}[DRY-RUN] ${safe}${C_RESET}" >&2
        log_action "DRY-RUN" "$safe"
        return 0
    fi
    eval "$1"
}

detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS_ID="$ID"
        OS_VERSION="$VERSION_ID"
        OS_NAME="$PRETTY_NAME"
        debug "OS erkannt über /etc/os-release: $OS_NAME"
    elif [ -f /etc/redhat-release ]; then
        # Praktisch unerreichbar: /etc/os-release gibt es auf allen
        # unterstuetzten Distributionen. Der Zweig bleibt als Reserve.
        OS_ID="rhel"
        OS_NAME=$(cat /etc/redhat-release)
        debug "OS erkannt über /etc/redhat-release: $OS_NAME"
    elif [ -f /etc/debian_version ]; then
        # Ebenfalls praktisch unerreichbar - Reserve fuer minimale Systeme.
        OS_ID="debian"
        OS_NAME="Debian $(cat /etc/debian_version)"
        debug "OS erkannt über /etc/debian_version: $OS_NAME"
    else
        error "Betriebssystem konnte nicht erkannt werden"
        return 1
    fi

    case "$OS_ID" in
        ubuntu|debian)
            PKG_MANAGER="apt"
            PKG_UPDATE="apt update"
            PKG_UPGRADE="apt upgrade -y"
            PKG_INSTALL="apt install -y"
            PKG_AUTOREMOVE="apt autoremove -y"
            SERVICE_MANAGER="systemctl"
            FIREWALL_CMD="ufw"
            SSH_CONFIG="/etc/ssh/sshd_config"
            SSH_SERVICE="ssh"
            ;;
        centos|rhel|rocky|almalinux)
            PKG_MANAGER="yum"
            if command -v dnf >/dev/null 2>&1; then
                PKG_MANAGER="dnf"
                PKG_UPDATE="dnf check-update || true"
                PKG_UPGRADE="dnf upgrade -y"
                PKG_INSTALL="dnf install -y"
                PKG_AUTOREMOVE="dnf autoremove -y"
            else
                PKG_UPDATE="yum check-update || true"
                PKG_UPGRADE="yum update -y"
                PKG_INSTALL="yum install -y"
                PKG_AUTOREMOVE="yum autoremove -y"
            fi
            SERVICE_MANAGER="systemctl"
            FIREWALL_CMD="firewall-cmd"
            SSH_CONFIG="/etc/ssh/sshd_config"
            SSH_SERVICE="sshd"
            ;;
        fedora)
            PKG_MANAGER="dnf"
            PKG_UPDATE="dnf check-update || true"
            PKG_UPGRADE="dnf upgrade -y"
            PKG_INSTALL="dnf install -y"
            PKG_AUTOREMOVE="dnf autoremove -y"
            SERVICE_MANAGER="systemctl"
            FIREWALL_CMD="firewall-cmd"
            SSH_CONFIG="/etc/ssh/sshd_config"
            SSH_SERVICE="sshd"
            ;;
        opensuse*|sles)
            PKG_MANAGER="zypper"
            PKG_UPDATE="zypper refresh"
            PKG_UPGRADE="zypper update -y"
            PKG_INSTALL="zypper install -y"
            PKG_AUTOREMOVE="zypper remove --clean-deps -y"
            SERVICE_MANAGER="systemctl"
            FIREWALL_CMD="firewall-cmd"
            SSH_CONFIG="/etc/ssh/sshd_config"
            SSH_SERVICE="sshd"
            ;;
        arch)
            PKG_MANAGER="pacman"
            PKG_UPDATE="pacman -Sy"
            PKG_UPGRADE="pacman -Syu --noconfirm"
            PKG_INSTALL="pacman -S --noconfirm"
            PKG_AUTOREMOVE="pacman -Rs --noconfirm"
            SERVICE_MANAGER="systemctl"
            FIREWALL_CMD="ufw"
            SSH_CONFIG="/etc/ssh/sshd_config"
            SSH_SERVICE="sshd"
            ;;
        *)
            error "Nicht unterstützte Distribution: $OS_ID"
            info "Unterstützt: Ubuntu, Debian, CentOS, RHEL, Rocky, Alma, Fedora, openSUSE, SLES, Arch"
            # Kein Abbruch des Skripts: die Funktion meldet den Fehler und
            # gibt ihn zurueck. So bleibt sie aufrufbar und testbar.
            return 1
            ;;
    esac

    debug "Paketmanager: $PKG_MANAGER"
    debug "Service-Manager: $SERVICE_MANAGER"
    debug "Firewall: $FIREWALL_CMD"
    debug "SSH-Service: $SSH_SERVICE"

    success "Betriebssystem erkannt: $OS_NAME"
}

manage_service() {
    local action=$1
    local service=$2

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] $SERVICE_MANAGER $action $service${C_RESET}" >&2
        log_action "DRY-RUN" "$SERVICE_MANAGER $action $service"
        return 0
    fi

    case "$SERVICE_MANAGER" in
        systemctl) systemctl $action $service ;;
        # Der Zweig ist derzeit unerreichbar: detect_os setzt den
        # Service-Manager in jedem Distributionszweig auf systemctl.
        # Er bleibt als Reserve fuer Systeme ohne systemd.
        service)   service $service $action ;;
        *)
            error "Unbekannter Service-Manager: $SERVICE_MANAGER"
            return 1
            ;;
    esac
}

# Prüft, ob ein Paket installiert ist. Zweites Argument ist eine alternative
# Prüfmethode (z. B. ein Kommandoname), falls das Paket anders heißt.
#
# Wichtig: KEIN "dpkg -l | grep -q". Unter "set -o pipefail" (setup.sh) ist
# die Ausgabe von "dpkg -l" auf einem normalen Server groesser als der
# 64-KiB-Pipe-Puffer. "grep -q" steigt beim ersten Treffer aus, dpkg
# bekommt SIGPIPE (Exit 141) - und die Pipeline gilt als fehlgeschlagen,
# obwohl das Paket installiert ist. Gemessen: "bash" und "coreutils"
# wurden als "nicht installiert" gemeldet.
#
# Ausserdem matchte das alte Muster "^ii.*$package " auf Namenspraefixe:
# "libdocker.io" galt als Treffer fuer "docker.io".
is_package_installed() {
    local package="$1"
    local alternative_check="$2"
    local status

    debug "Prüfe Installation von: $package"

    case "$PKG_MANAGER" in
        apt)
            # dpkg-query liefert nur die Statuszeile - kein Pipe-Problem und
            # eine exakte Namenspruefung.
            status="$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null)"
            [ "$status" = "install ok installed" ] && return 0
            ;;
        yum|dnf)
            $PKG_MANAGER list installed "$package" >/dev/null 2>&1 && return 0
            ;;
        zypper)
            # zypper sucht ohne --match-exact nach Teilstrings.
            zypper se -i --match-exact "$package" >/dev/null 2>&1 && return 0
            ;;
        pacman)
            pacman -Q "$package" >/dev/null 2>&1 && return 0
            ;;
    esac

    if [ -n "$alternative_check" ] && command -v "$alternative_check" >/dev/null 2>&1; then
        return 0
    fi

    return 1
}

# Paket-Installation mit OS-spezifischen Besonderheiten und Wiederholungsversuchen
#
# Rueckgabe: 0 = Paket installiert, 1 = Installation nicht moeglich oder
#            fehlgeschlagen. Der Wert 1 bedeutet "nicht anwendbar" fuer den
#            Aufrufer - das Modul entscheidet dann ueber Skip oder Fehler.
install_package() {
    local package="$1"
    local alt_package="$2"
    local max_retries=3
    local retry_count=0

    debug "Installiere Paket: $package"
    log_action "INSTALL" "Starting installation of package: $package"

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] $PKG_INSTALL ${alt_package:-$package}${C_RESET}" >&2
        log_action "DRY-RUN" "$PKG_INSTALL ${alt_package:-$package}"
        return 0
    fi

    while [ $retry_count -lt $max_retries ]; do
        case "$OS_ID" in
            ubuntu|debian)
                # Auch hier wird der Alternativname ausgewertet - sonst
                # waere der Zweig inkonsistent zu den anderen Distributionen.
                if eval "$PKG_INSTALL ${alt_package:-$package}"; then
                    log_action "INSTALL" "Successfully installed: ${alt_package:-$package}"
                    return 0
                fi
                ;;
            centos|rhel|rocky|almalinux)
                case "$package" in
                    ufw)
                        # Reserve: die Firewall- und Auto-Update-Module
                        # verzweigen selbst nach der Distribution und
                        # fragen hier nicht an. Der Fall bleibt als
                        # Rueckfall fuer direkte Aufrufe.
                        warning "UFW ist nicht verfügbar. Verwende firewalld."
                        if eval "$PKG_INSTALL firewalld"; then
                            log_action "INSTALL" "Successfully installed: firewalld (instead of ufw)"
                            return 0
                        fi
                        ;;
                    unattended-upgrades)
                        # Ebenfalls Reserve - das Modul installiert unter
                        # CentOS direkt yum-cron.
                        if eval "$PKG_INSTALL yum-cron"; then
                            log_action "INSTALL" "Successfully installed: yum-cron"
                            return 0
                        fi
                        ;;
                    *)
                        if eval "$PKG_INSTALL ${alt_package:-$package}"; then
                            log_action "INSTALL" "Successfully installed: ${alt_package:-$package}"
                            return 0
                        fi
                        ;;
                esac
                ;;
            fedora)
                case "$package" in
                    unattended-upgrades)
                        if eval "$PKG_INSTALL dnf-automatic"; then
                            log_action "INSTALL" "Successfully installed: dnf-automatic"
                            return 0
                        fi
                        ;;
                    *)
                        if eval "$PKG_INSTALL ${alt_package:-$package}"; then
                            log_action "INSTALL" "Successfully installed: ${alt_package:-$package}"
                            return 0
                        fi
                        ;;
                esac
                ;;
            opensuse*|sles)
                case "$package" in
                    ufw)
                        warning "UFW ist nicht verfügbar. Verwende firewalld."
                        if eval "$PKG_INSTALL firewalld"; then
                            log_action "INSTALL" "Successfully installed: firewalld (instead of ufw)"
                            return 0
                        fi
                        ;;
                    unattended-upgrades)
                        if eval "$PKG_INSTALL yast2-online-update-configuration"; then
                            log_action "INSTALL" "Successfully installed: yast2-online-update-configuration"
                            return 0
                        fi
                        ;;
                    *)
                        if eval "$PKG_INSTALL ${alt_package:-$package}"; then
                            log_action "INSTALL" "Successfully installed: ${alt_package:-$package}"
                            return 0
                        fi
                        ;;
                esac
                ;;
            arch)
                case "$package" in
                    unattended-upgrades)
                        # Unter Arch gibt es das Paket nicht. Das ist kein
                        # Erfolg - das Modul ueberspringt die Einrichtung.
                        warning "Automatische Updates sind unter Arch nicht verfügbar. Überspringe."
                        return 1
                        ;;
                    *)
                        if eval "$PKG_INSTALL ${alt_package:-$package}"; then
                            log_action "INSTALL" "Successfully installed: ${alt_package:-$package}"
                            return 0
                        fi
                        ;;
                esac
                ;;
        esac

        retry_count=$((retry_count + 1))
        if [ $retry_count -lt $max_retries ]; then
            warning "Installation fehlgeschlagen. Neuer Versuch ($retry_count/$max_retries)..."
            sleep 2
        fi
    done

    log_action "ERROR" "Failed to install package after $max_retries attempts: $package"
    error "Paket '$package' konnte nicht installiert werden."
    return 1
}