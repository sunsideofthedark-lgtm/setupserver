#!/bin/bash
# ==============================================================================
# Modul: ssh-hardening
# ==============================================================================
# Härtet den SSH-Dienst:
#   - eigener Port (schützt vor einfachen Brute-Force-Automatismen)
#   - Root-Login abgeschaltet
#   - Passwort-Authentifizierung abgeschaltet (nur Schlüssel)
#   - Zugriff nur für die Gruppe 'remotessh'
#   - eine Reihe weiterer Härtungsoptionen
#
# Voraussetzung: die Gruppe 'remotessh' und mindestens ein Benutzer darin -
# sie wird vom Modul 'users' angelegt. Ohne sie sperst du dich selbst aus!
#
# Exportiert für nachfolgende Module:
#   SSH_PORT - der aktive SSH-Port (Standard 22)
#
# Config:
#   SSH_PORT            - Ziel-Port; leer = nachfragen (Vorschlag 2222)
#   DISABLE_ROOT_LOGIN  - PermitRootLogin no setzen (Default true)
# ==============================================================================

MODULE_ID="ssh-hardening"
MODULE_NAME="SSH-Härtung"
MODULE_DESC="SSH-Port ändern, Root-Login deaktivieren, nur Schlüssel-Login über remotessh"
MODULE_ORDER=60
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("sicherheit" "ssh")

# Zusätzliche Sicherheitsoptionen für die sshd_config (aus dem Original)
#
# Bewusst NICHT übernommen: "Protocol 2"
# Die Direktive wurde mit OpenSSH 7.6 aus der sshd_config entfernt, weil die
# Unterstützung für SSHv1 vollständig aus dem Daemon entfernt wurde. Auf jedem
# heute unterstützten System bringt die Zeile keinen zusätzlichen Schutz mehr.
# Ältere sshd-Versionen behandeln unbekannte Direktiven je nach Build
# unterschiedlich - das Risiko eines fehlschlagenden sshd -t (und damit eines
# SSH-Lockouts) ist größer als der Nutzen.
SSH_HARDEN_OPTIONS=(
    "MaxAuthTries 3"
    "ClientAliveInterval 300"
    "ClientAliveCountMax 2"
    "MaxSessions 10"
    "X11Forwarding no"
    "AllowAgentForwarding no"
    "AllowTcpForwarding no"
    "PermitEmptyPasswords no"
    "PermitUserEnvironment no"
    "Compression no"
)

ssh_config_file() {
    echo "${SSH_CONFIG:-/etc/ssh/sshd_config}"
}

# Aktuell konfigurierter SSH-Port (22 ist der Default, wenn nichts gesetzt ist)
ssh_current_port() {
    local config port eff
    config="$(ssh_config_file)"

    # Die effektive Konfiguration ist die Wahrheit - sie berücksichtigt
    # eingebundene Dateien und Match-Blöcke.
    if ssh_read_effective_config "$config"; then
        eff="$(ssh_effective_value port)"
        if [ -n "$eff" ]; then
            echo "$eff"
            return 0
        fi
    fi

    port=$(grep -E "^Port\s+" "$config" 2>/dev/null | awk '{print $2}' | tail -n1)
    echo "${port:-22}"
}

# Die Port-Regeln des Originals: 1024-65535 und keine der bekannten Proxy-Ports
ssh_port_allowed() {
    local port="$1"

    if ! validate_port "$port"; then
        error "Ungültiger Port: $port"
        warning "Port-Regeln:"
        warning "• Bereich: 1024-65535"
        warning "• Vermeiden Sie bekannte Proxy-Ports (1080, 3128, 8080, 8888, 9050, 9051)"
        warning "• Empfohlen: 2222, 2200, 22000, oder andere nicht-standard Ports"
        return 1
    fi

    if [ "$port" -lt 1024 ]; then
        error "Ungültiger Port: $port"
        warning "• Bereich: 1024-65535"
        return 1
    fi

    case "$port" in
        1080|3128|8080|8888|9050|9051)
            error "Ungültiger Port: $port"
            warning "• Vermeiden Sie bekannte Proxy-Ports (1080, 3128, 8080, 8888, 9050, 9051)"
            return 1
            ;;
    esac

    return 0
}

ssh_port_in_use() {
    local port="$1"

    if netstat -tuln 2>/dev/null | grep -q ":$port " || ss -tuln 2>/dev/null | grep -q ":$port "; then
        return 0
    fi
    return 1
}

# Ermittelt den Ziel-Port: aus der Config, sonst interaktiv mit Schleife
ssh_choose_port() {
    local current="$1"

    if [ -n "$SSH_PORT" ]; then
        if ! ssh_port_allowed "$SSH_PORT"; then
            return 1
        fi
        return 0
    fi

    if [ "$NON_INTERACTIVE" = "1" ]; then
        warning "SSH_PORT ist nicht gesetzt - nicht-interaktiver Modus behält den aktuellen Port $current."
        SSH_PORT="$current"
        return 0
    fi

    while true; do
        ask_value "Geben Sie einen neuen SSH-Port ein (1024-65535, Enter für 2222)" "2222" SSH_PORT || return 1
        debug "Benutzer-Eingabe für SSH-Port: '$SSH_PORT'"

        if ! ssh_port_allowed "$SSH_PORT"; then
            continue
        fi

        # Überprüfen, ob der Port schon belegt ist - außer er ist ohnehin der
        # aktuelle SSH-Port.
        debug "Prüfe Port-Verfügbarkeit: $SSH_PORT"
        if [ "$SSH_PORT" -eq "$current" ] 2>/dev/null; then
            info "Port $SSH_PORT ist bereits der aktuelle SSH-Port."
            return 0
        elif ssh_port_in_use "$SSH_PORT"; then
            error "Port $SSH_PORT wird bereits von einem anderen Dienst verwendet. Bitte wählen Sie einen anderen Port."
            continue
        fi

        return 0
    done
}

# Marker für den von diesem Modul verwalteten Block in der sshd_config.
# Der Block wird bei jedem Lauf ERSETZT statt angehängt - vorher wuchs die
# Datei bei jedem Lauf (empirisch: 3 Zeilen Start, 9 Zeilen nach 3 Läufen).
SSH_BLOCK_BEGIN="# --- BEGIN setupv4 SSH-Härtung (wird bei jedem Lauf ersetzt) ---"
SSH_BLOCK_END="# --- END setupv4 SSH-Härtung ---"

# Schreibt den verwalteten Block in die sshd_config.
#
# Der Block steht VOR der ersten aktiven Zeile: bei sshd gilt "first
# obtained value wins", nur so schlägt er auch die eingebundenen Dateien
# (/etc/ssh/sshd_config.d/*.conf), die sonst zuerst ausgewertet würden.
#
# Rückgabe: 0 = Block geschrieben
#            1 = Fehler
ssh_write_managed_block() {
    local config="$1"
    shift
    local tmp

    if [ "$#" -eq 0 ]; then
        error "Kein Inhalt für den verwalteten SSH-Block."
        return 1
    fi

    tmp="$(mktemp)" || {
        error "Temporäre Datei konnte nicht angelegt werden."
        return 1
    }

    BLOCK_BEGIN="$SSH_BLOCK_BEGIN" \
    BLOCK_END="$SSH_BLOCK_END" \
    BLOCK_CONTENT="$(printf '%s\n' "$@")" \
    awk '
        BEGIN {
            bb=ENVIRON["BLOCK_BEGIN"]; be=ENVIRON["BLOCK_END"]
            n=split(ENVIRON["BLOCK_CONTENT"], lines, "\n")
            skip=0; inserted=0
        }
        $0 == bb { skip=1; next }
        $0 == be { skip=0; next }
        !skip {
            if (inserted == 0 && $0 !~ /^[[:space:]]*#/ && $0 !~ /^[[:space:]]*$/) {
                print bb
                for (i = 1; i <= n; i++) print lines[i]
                print be
                print ""
                inserted=1
            }
            print
        }
        END {
            if (inserted == 0) {
                print bb
                for (i = 1; i <= n; i++) print lines[i]
                print be
            }
        }
    ' "$config" > "$tmp" 2>/dev/null || {
        rm -f "$tmp"
        error "Verwalteter SSH-Block konnte nicht erzeugt werden."
        return 1
    }

    if ! cat "$tmp" > "$config"; then
        rm -f "$tmp"
        error "SSH-Konfiguration konnte nicht geschrieben werden: $config"
        return 1
    fi
    rm -f "$tmp"
    return 0
}

# Liest die effektive Konfiguration von sshd.
#
# "sshd -T" liefert die Konfiguration so, wie der Dienst sie tatsächlich
# auswertet - inklusive "Match"-Blöcken und eingebundener Dateien. Ein
# Regex auf die Datei sieht dagegen nur das, was dort wörtlich steht, und
# meldet "ok", obwohl ein Match-Block die globale Direktive überschreibt.
#
# Rückgabe: 0 = effektive Konfiguration gelesen
#            1 = nicht auswertbar
SSH_EFFECTIVE=""
SSH_EFFECTIVE_READY=0

ssh_read_effective_config() {
    local config="$1"

    SSH_EFFECTIVE=""
    SSH_EFFECTIVE_READY=0

    if ! command -v sshd >/dev/null 2>&1; then
        return 1
    fi

    SSH_EFFECTIVE="$(sshd -T -f "$config" 2>/dev/null)" || SSH_EFFECTIVE=""
    if [ -z "$SSH_EFFECTIVE" ]; then
        return 1
    fi

    SSH_EFFECTIVE_READY=1
    return 0
}

# Effektiver Wert einer Direktive (leer, wenn nicht gesetzt)
ssh_effective_value() {
    local key="$1"

    [ "$SSH_EFFECTIVE_READY" = "1" ] || return 1
    printf '%s\n' "$SSH_EFFECTIVE" \
        | awk -v k="$key" 'tolower($1) == tolower(k) { $1=""; sub(/^[ \t]+/, ""); print; exit }'
}

# Erkennt Konflikte in der sshd_config, die eine Härtung unterlaufen.
#
# 1. Match-Blöcke: dort gilt "first obtained value wins" - ein
#    "Match Address ... / PasswordAuthentication yes" schlägt die globale
#    Direktive und die Härtung bliebe wirkungslos.
# 2. Eingerückte Direktiven: sie gehören praktisch immer zu einem
#    Match-Block.
#
# Rückgabe: 0 = kein Konflikt
#            1 = Konflikt (Art in SSH_CONFIG_CONFLICT)
SSH_CONFIG_CONFLICT=""

ssh_check_config_conflicts() {
    local config="$1"

    SSH_CONFIG_CONFLICT=""

    if grep -qiE '^[[:space:]]*match[[:space:]]' "$config" 2>/dev/null; then
        SSH_CONFIG_CONFLICT="Match-Block"
        return 1
    fi

    if grep -qE '^[[:space:]]+[A-Za-z]' "$config" 2>/dev/null; then
        SSH_CONFIG_CONFLICT="eingerückte Direktive"
        return 1
    fi

    return 0
}

# Hat der Login-Benutzer einen nutzbaren SSH-Schlüssel?
#
# Ohne authorized_keys wäre die Härtung (Passwort-Authentifizierung
# abgeschaltet, AllowGroups gesetzt) ein Lockout: nach dem Neustart des
# Dienstes käme niemand mehr auf den Server - nur noch per Konsole.
ssh_login_user_has_key() {
    local user="$1"
    local home auth_keys

    [ -n "$user" ] || return 1

    home="$(getent passwd "$user" 2>/dev/null | cut -d: -f6)"
    [ -n "$home" ] || return 1

    auth_keys="$home/.ssh/authorized_keys"
    [ -s "$auth_keys" ] || return 1

    # Die Datei muss mindestens einen echten Schlüsseleintrag enthalten -
    # eine Datei mit nur Kommentaren ist kein nutzbarer Schlüssel.
    grep -qE '^[[:space:]]*(ssh-|ecdsa-|sk-ssh-|sk-ecdsa-)' "$auth_keys" 2>/dev/null
}

module_main() {
    local config current_port option key
    local login_user
    local allowed_users user_list user_name
    local netbird_ip=""
    local eff_port eff_pw eff_groups eff_root
    local verify_failed=0
    local -a block_lines=()
    local -a managed_keys=()

    # Der Benutzer, mit dem anschließend gearbeitet wird - für die Abschluss-
    # Meldung und als Kontrollwert, dass jemand zugreifen kann.
    login_user="${LOGIN_USER:-${NEW_USER:-${ADMIN_USER:-}}}"

    config="$(ssh_config_file)"
    if [ ! -f "$config" ]; then
        warning "SSH-Konfiguration '$config' nicht gefunden - SSH-Härtung wird übersprungen."
        SSH_PORT="$(ssh_current_port)"
        export SSH_PORT
        return 1
    fi

    # Ohne Benutzer in der remotessh-Gruppe wäre nach der Härtung kein Login
    # mehr möglich - vorher prüfen und abbrechen.
    if [ -z "$login_user" ] || ! id -nG "$login_user" 2>/dev/null | tr ' ' '\n' | grep -qx remotessh; then
        warning "Es ist kein Benutzer in der Gruppe 'remotessh' bekannt - es könnte der Zugang verloren gehen."
        if [ "$NON_INTERACTIVE" = "1" ] || ! ask_yes_no "Trotzdem fortfahren?" "n"; then
            skip "SSH-Härtung übersprungen."
            SSH_PORT="$(ssh_current_port)"
            export SSH_PORT
            return 1
        fi
    fi

    # K1: Der Login-Benutzer braucht einen nutzbaren SSH-Schlüssel.
    #
    # Die Härtung schaltet die Passwort-Authentifizierung ab UND verlangt
    # die Gruppe 'remotessh'. Fehlt dem Login-Benutzer eine nutzbare
    # authorized_keys (Cloud-Init-Key, manuell, nie installiert), ist nach
    # dem Neustart des Dienstes KEIN Login mehr möglich - nur noch per
    # Konsole. Deshalb wird die Härtung in diesem Fall NICHT angewendet.
    #
    # Das ist keine Fehlfunktion des Moduls, sondern eine fehlende
    # Voraussetzung - deshalb Rückgabe 1 (nicht anwendbar) und nicht 2.
    if ! ssh_login_user_has_key "$login_user"; then
        error "Benutzer '$login_user' hat keine nutzbare authorized_keys."
        warning "Ohne SSH-Schlüssel führt die Härtung zum Lockout - Passwort-Authentifizierung und AllowGroups bleiben unverändert."
        warning "Bitte zuerst einen SSH-Schlüssel für '$login_user' hinterlegen und das Setup wiederholen."
        skip "SSH-Härtung übersprungen - fehlende Voraussetzung (SSH-Schlüssel für '$login_user')."
        SSH_PORT="$(ssh_current_port)"
        export SSH_PORT
        return 1
    fi

    if ! confirm "Soll der SSH-Dienst gehärtet werden (Port ändern, Key-Auth erzwingen)?" "n"; then
        warning "SSH-Härtung übersprungen."
        SSH_PORT="$(ssh_current_port)"
        export SSH_PORT
        return 0
    fi

    # M5: Match-Blöcke und eingerückte Direktiven unterlaufen die Härtung.
    # In einem Match-Block gilt "first obtained value wins" - die globale
    # Direktive ginge dort unter. Ohne diese Prüfung meldete der Audit
    # fälschlich "ok", obwohl die Passwort-Authentifizierung aktiv blieb.
    if ! ssh_check_config_conflicts "$config"; then
        error "Die sshd_config enthält ein $SSH_CONFIG_CONFLICT - die Härtung wird nicht angewendet."
        warning "In einem Match-Block gilt 'first obtained value wins': die globale Direktive würde dort untergehen."
        warning "Bitte die Konfiguration bereinigen - die sshd_config bleibt unverändert."
        SSH_PORT="$(ssh_current_port)"
        export SSH_PORT
        return 2
    fi

    # --- SSH-Port ändern ---
    current_port="$(ssh_current_port)"
    info "Aktueller SSH-Port: $current_port"
    debug "Aktueller SSH-Port: $current_port"

    if ! ssh_choose_port "$current_port"; then
        error "Kein gültiger SSH-Port bestimmt - SSH-Härtung wird abgebrochen."
        SSH_PORT="$current_port"
        export SSH_PORT
        return 2
    fi

    info "Ändere SSH-Port von $current_port auf $SSH_PORT..."

    # Backup der SSH-Konfiguration erstellen
    create_backup "$config"

    # --- SSH-Konfiguration härten ---
    info "Konfiguriere erweiterte SSH-Sicherheit..."

    # Alle Direktiven, die dieses Modul setzt, stehen in EINEM verwalteten
    # Block. Der Block ersetzt einen vorhandenen Block - die Datei wächst
    # dadurch nicht mehr bei jedem Lauf.
    block_lines=("Port $SSH_PORT")

    if config_bool DISABLE_ROOT_LOGIN; then
        debug "Deaktiviere SSH Root-Login"
        block_lines+=("PermitRootLogin no")
    else
        warning "DISABLE_ROOT_LOGIN ist nicht gesetzt - Root-Login bleibt in der sshd_config unverändert."
    fi

    debug "Deaktiviere SSH Passwort-Authentifizierung"
    block_lines+=("PasswordAuthentication no")

    # SSH-Zugriff nur für remotessh-Gruppe erlauben
    info "Beschränke SSH-Zugriff auf die 'remotessh'-Gruppe..."
    debug "Konfiguriere AllowGroups für remotessh"
    block_lines+=("AllowGroups remotessh")

    # --- Benutzerbezogene Beschränkung (AllowUsers) ---
    # AllowGroups und AllowUsers wirken zusammen (UND): Ein Benutzer muss in
    # der Gruppe sein UND in der Liste stehen. Das ist die strengste Form.
    #
    # Sicherheitsregel: Der Admin-Benutzer wird IMMER mit aufgenommen. Ohne
    # diese Absicherung koennte ein Tippfehler in der Liste den einzigen
    # SSH-Zugang des Servers abschneiden.
    allowed_users="$(config_get SSH_ALLOWED_USERS "")"
    if [ -n "$allowed_users" ]; then
        user_list=""
        for user_name in ${allowed_users//,/ }; do
            user_name="$(echo "$user_name" | xargs)"
            [ -z "$user_name" ] && continue
            case ",$user_list," in
                *",$user_name,"*) continue ;;
            esac
            user_list="${user_list:+$user_list,}$user_name"
        done

        # Den Admin-Benutzer zwingend mit aufnehmen - Lockout verhindern.
        # AllowGroups und AllowUsers wirken gemeinsam (UND): ohne den
        # Admin-Benutzer in der Liste waere der einzige SSH-Zugang weg.
        if [ -n "$login_user" ]; then
            case ",$user_list," in
                *",$login_user,"*) ;;
                *) user_list="${user_list:+$user_list,}$login_user" ;;
            esac
        fi

        if [ -n "$user_list" ]; then
            info "Beschränke SSH-Zugriff auf Benutzer: $user_list"
            block_lines+=("AllowUsers $user_list")
        fi
    else
        debug "SSH_ALLOWED_USERS nicht gesetzt - Zugriff regelt allein die Gruppe remotessh"
    fi

    # --- SSH nur über das NetBird-Interface erreichbar machen ---
    # Der Dienst bindet dann nur an die NetBird-IP. Aus dem Internet ist der
    # SSH-Port damit nicht erreichbar - automatische Scanner sehen nichts.
    if config_bool SSH_NETBIRD_ONLY; then
        netbird_ip="$(ssh_netbird_ip)"
        if [ -n "$netbird_ip" ]; then
            info "Binde SSH an das NetBird-Interface ($netbird_ip) - nur im Mesh erreichbar."
            block_lines+=("ListenAddress $netbird_ip")
        else
            warning "SSH_NETBIRD_ONLY ist gesetzt, aber es laeuft kein NetBird - SSH bleibt auf allen Interfaces erreichbar."
        fi
    fi

    # Zusätzliche SSH-Härtungs-Optionen
    info "Aktiviere zusätzliche SSH-Sicherheitsoptionen..."
    debug "Erweiterte SSH-Härtung"
    block_lines+=("${SSH_HARDEN_OPTIONS[@]}")

    # Liste der Direktiven, die dieses Modul verwaltet. Ihre aktiven
    # Vorkommen werden vorher aus der Datei entfernt - der verwaltete
    # Block setzt sie neu. Ohne dieses Entfernen gewinnt die erste
    # Fundstelle ("first obtained value wins") und die Härtung bliebe
    # wirkungslos.
    #
    # Auskommentierte Zeilen bleiben unangetastet - sshd ignoriert sie.
    managed_keys=(Port PermitRootLogin PasswordAuthentication AllowGroups AllowUsers)
    for option in "${SSH_HARDEN_OPTIONS[@]}"; do
        managed_keys+=("$(echo "$option" | cut -d' ' -f1)")
    done
    if [ -n "$netbird_ip" ]; then
        managed_keys+=("ListenAddress")
    fi

    debug "Entferne alte Vorkommen der verwalteten Direktiven: ${managed_keys[*]}"
    for key in "${managed_keys[@]}"; do
        run_eval "sed -i -E '/^[[:space:]]*${key}[[:space:]]/d' '$config'"
    done

    # Verwalteten Block schreiben (ersetzt einen vorhandenen Block)
    if ! ssh_write_managed_block "$config" "${block_lines[@]}"; then
        error "SSH-Konfiguration konnte nicht geschrieben werden."
        ssh_restore_config "$config"
        SSH_PORT="$(ssh_current_port)"
        export SSH_PORT
        return 2
    fi

    success "SSH-Port wurde auf $SSH_PORT geändert."

    # --- Konfiguration prüfen, BEVOR der Dienst neu gestartet wird ---
    # Das ist der wichtigste Schritt des ganzen Moduls: Eine syntaktisch
    # kaputte sshd_config macht der Neustart den Server unerreichbar. Also
    # erst prüfen, dann starten, und bei einem Fehler die alte Konfiguration
    # zurückholen.
    info "Prüfe SSH-Konfiguration..."
    ssh_validate_config "$config"
    local validate_rc=$?
    if [ $validate_rc -eq 1 ]; then
        error "Die neue SSH-Konfiguration ist fehlerhaft - der Dienst wird NICHT neu gestartet."
        ssh_restore_config "$config"
        # Nach dem Rollback lauscht sshd wieder auf dem alten Port. Ohne dieses
        # Zuruecksetzen wuerde das Firewall-Modul den neuen Port oeffnen und den
        # alten sperren - SSH waere dann tot.
        SSH_PORT="$(ssh_current_port)"
        export SSH_PORT
        return 2
    elif [ $validate_rc -eq 2 ]; then
        warning "Konfiguration konnte nicht geprüft werden - der Neustart wird trotzdem versucht."
    else
        success "SSH-Konfiguration ist gültig."
    fi

    # Ist-Zustand gegen den Zielzustand prüfen.
    #
    # "sshd -T" liefert die Konfiguration so, wie der Dienst sie tatsächlich
    # auswertet. Nur so wird bemerkt, wenn eine eingebundene Datei oder ein
    # Match-Block die Härtung unterläuft - der Dienst wird in diesem Fall
    # nicht neu gestartet.
    if ssh_read_effective_config "$config"; then
        eff_port="$(ssh_effective_value port)"
        eff_pw="$(ssh_effective_value passwordauthentication)"
        eff_groups="$(ssh_effective_value allowgroups)"
        eff_root="$(ssh_effective_value permitrootlogin)"

        [ "$eff_port" = "$SSH_PORT" ] || {
            error "Der effektive SSH-Port ist '$eff_port' statt '$SSH_PORT'."
            verify_failed=1
        }
        [ "$eff_pw" = "no" ] || {
            error "Die effektive Passwort-Authentifizierung ist '$eff_pw' statt 'no'."
            verify_failed=1
        }
        [ "$eff_groups" = "remotessh" ] || {
            error "Die effektive AllowGroups-Liste ist '$eff_groups' statt 'remotessh'."
            verify_failed=1
        }
        if config_bool DISABLE_ROOT_LOGIN && [ "$eff_root" != "no" ]; then
            error "Der effektive Root-Login ist '$eff_root' statt 'no'."
            verify_failed=1
        fi

        if [ "$verify_failed" = "1" ]; then
            error "Die effektive SSH-Konfiguration entspricht nicht dem Zielzustand - der Dienst wird NICHT neu gestartet."
            ssh_restore_config "$config"
            SSH_PORT="$(ssh_current_port)"
            export SSH_PORT
            return 2
        fi
        success "Effektive SSH-Konfiguration entspricht dem Zielzustand."
    else
        warning "Die effektive SSH-Konfiguration konnte nicht ausgewertet werden (sshd -T)."
    fi

    info "Starte SSH-Dienst neu, um Änderungen zu übernehmen..."
    debug "Neustarten des SSH-Dienstes: $SSH_SERVICE"

    if ! manage_service restart "$SSH_SERVICE"; then
        error "SSH-Dienst-Neustart fehlgeschlagen - Konfiguration wird zurückgerollt."
        ssh_restore_config "$config"
        manage_service restart "$SSH_SERVICE" >/dev/null 2>&1
        error "Die alte SSH-Konfiguration wurde wiederhergestellt."
        # Nach dem Rollback lauscht sshd wieder auf dem alten Port. Ohne dieses
        # Zuruecksetzen wuerde das Firewall-Modul den neuen Port oeffnen und den
        # alten sperren - SSH waere dann tot.
        SSH_PORT="$(ssh_current_port)"
        export SSH_PORT
        return 2
    fi

    export SSH_PORT

    success "SSH-Dienst wurde gehärtet und neugestartet."
    if [ -n "$login_user" ]; then
        warning "Zukünftige SSH-Verbindungen müssen über Port $SSH_PORT mit dem Benutzer '$login_user' und SSH-Schlüssel erfolgen."
    else
        warning "Zukünftige SSH-Verbindungen müssen über Port $SSH_PORT mit SSH-Schlüssel erfolgen."
    fi

    return 0
}

# Prüft die SSH-Konfiguration mit dem echten sshd - genau so, wie es der
# Dienst selbst tun würde. "sshd -t" bricht bei Syntaxfehlern, unbekannten
# Direktiven und fehlerhaften Pfaden ab, ohne den Dienst anzufassen.
#
# Rückgabe:  0 = gültig
#            1 = fehlerhaft -> abbrechen und zurücksetzen
#            2 = nicht prüfbar (z. B. fehlende Host-Keys auf einem frischen
#                Server) -> warnen, aber weitermachen
ssh_validate_config() {
    local config="$1"
    local output

    if ! command -v sshd >/dev/null 2>&1; then
        warning "sshd-Binary nicht gefunden - Konfiguration kann nicht geprüft werden."
        return 2
    fi

    output="$(sshd -t -f "$config" 2>&1)"
    if [ $? -eq 0 ]; then
        debug "sshd -t: Konfiguration ist gültig"
        return 0
    fi

    # Fehlende Host-Keys heißen: es läuft noch kein sshd, es kann also auch
    # nichts kaputtgemacht werden. Das ist kein Konfigurationsfehler.
    if printf '%s' "$output" | grep -qiE 'no hostkeys|host key'; then
        warning "sshd -t kann nicht prüfen (keine Host-Keys vorhanden - es läuft noch kein sshd)."
        debug "sshd -t Ausgabe: $output"
        return 2
    fi

    error "sshd -t meldet einen Fehler:"
    echo "$output" | sed 's/^/     /'
    return 1
}

# Holt die zuletzt von create_backup() erzeugte Sicherung zurück.
ssh_restore_config() {
    local config="$1"
    local backup_dir="${BACKUP_DIR:-/var/backups/serversetup}"
    local newest

    newest=$(ls -1t "$backup_dir"/$(echo "$config" | tr '/' '_').*.bak 2>/dev/null | head -n1)
    if [ -z "$newest" ]; then
        error "Keine Sicherung für $config gefunden - bitte manuell prüfen!"
        return 1
    fi

    if cp -p "$newest" "$config" 2>/dev/null; then
        success "SSH-Konfiguration aus $newest wiederhergestellt."
        return 0
    fi

    error "Wiederherstellung der SSH-Konfiguration fehlgeschlagen!"
    return 1
}

# Ermittelt die IP-Adresse des NetBird-Interfaces (wt0).
ssh_netbird_ip() {
    local ip
    ip="$(ip -4 -o addr show dev wt0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
    [ -n "$ip" ] && echo "$ip"
    return 0
}

module_status() {
    local config port eff_pw eff_groups eff_root

    config="$(ssh_config_file)"
    port="$(ssh_current_port)"

    if [ ! -f "$config" ]; then
        echo "keine sshd_config gefunden"
        return 0
    fi

    local details="Port $port"

    # Ist-Zustand aus der effektiven Konfiguration - ein Regex auf die
    # Datei übersieht Match-Blöcke und eingebundene Dateien.
    if ssh_read_effective_config "$config"; then
        eff_root="$(ssh_effective_value permitrootlogin)"
        eff_pw="$(ssh_effective_value passwordauthentication)"
        eff_groups="$(ssh_effective_value allowgroups)"
    else
        eff_root=""
        eff_pw=""
        eff_groups=""
    fi

    if [ "$eff_root" = "no" ]; then
        details="$details, Root-Login aus"
    else
        details="$details, Root-Login AN"
    fi
    if [ "$eff_pw" = "no" ]; then
        details="$details, nur Schlüssel"
    else
        details="$details, Passwort ERLAUBT"
    fi
    if [ "$eff_groups" = "remotessh" ]; then
        details="$details, nur remotessh"
    fi

    echo "$details"
}

# Ziel: Port aus der Config, Root-Login aus, nur Schlüssel-Login und Zugriff
# ausschliesslich über 'remotessh'. Alle Einzelabweichungen sammeln sich im
# Detailfeld, damit genau eine Zeile entsteht.
#
# Der Ist-Zustand kommt aus "sshd -T" - das ist die Konfiguration, wie der
# Dienst sie tatsächlich auswertet (inklusive Match-Blöcken und
# eingebundenen Dateien). Ein Regex auf der Datei meldete fälschlich "ok",
# obwohl ein Match-Block mit "PasswordAuthentication yes" die globale
# Direktive überschrieb.
module_audit() {
    local config port missing="" source="sshd_config (Datei)"
    local eff_port="" eff_pw="" eff_groups="" eff_root=""

    config="$(ssh_config_file)"
    if [ ! -f "$config" ]; then
        echo "info|SSH gehärtet auf Port ${SSH_PORT:-?} über remotessh|sshd_config nicht gefunden: $config"
        return 0
    fi

    if [ -z "$SSH_PORT" ]; then
        echo "info|SSH gehärtet, Port aus der Config|SSH_PORT ist nicht gesetzt"
        return 0
    fi

    if ssh_read_effective_config "$config"; then
        source="sshd -T"
        eff_port="$(ssh_effective_value port)"
        eff_pw="$(ssh_effective_value passwordauthentication)"
        eff_groups="$(ssh_effective_value allowgroups)"
        eff_root="$(ssh_effective_value permitrootlogin)"
    else
        # Rückfall auf die Datei. Der Ist-Zustand ist dann nur eingeschränkt
        # bekannt - Match-Blöcke werden nicht ausgewertet.
        eff_port="$(grep -E '^[[:space:]]*Port[[:space:]]+' "$config" 2>/dev/null | awk '{print $2}' | tail -n1)"
        eff_pw="$(grep -E '^[[:space:]]*PasswordAuthentication[[:space:]]+' "$config" 2>/dev/null | awk '{print $2}' | head -n1)"
        eff_groups="$(grep -E '^[[:space:]]*AllowGroups[[:space:]]+' "$config" 2>/dev/null | head -n1 | awk '{$1=""; print}' | xargs)"
        eff_root="$(grep -E '^[[:space:]]*PermitRootLogin[[:space:]]+' "$config" 2>/dev/null | awk '{print $2}' | head -n1)"
    fi

    port="${eff_port:-$(ssh_current_port)}"
    if [ "$port" != "$SSH_PORT" ]; then
        missing="Port $port statt $SSH_PORT"
    fi

    if config_bool DISABLE_ROOT_LOGIN && [ "$eff_root" != "no" ]; then
        missing="${missing:+$missing, }PermitRootLogin ist '$eff_root' statt no"
    fi

    if [ "$eff_pw" != "no" ]; then
        missing="${missing:+$missing, }PasswordAuthentication ist '$eff_pw' statt no"
    fi

    if [ "$eff_groups" != "remotessh" ]; then
        missing="${missing:+$missing, }AllowGroups ist '$eff_groups' statt remotessh"
    fi

    # Der Auswertungsweg wird genannt - bei der Datei-Auswertung können
    # Match-Blöcke nicht berücksichtigt werden.
    if [ "$source" != "sshd -T" ]; then
        missing="${missing:+$missing, }nur $source ausgewertet"
    fi

    if [ -z "$missing" ]; then
        echo "ok|Port $SSH_PORT, nur Schlüssel über remotessh"
    else
        echo "abweichung|$missing|Port $SSH_PORT, nur Schlüssel über remotessh"
    fi
    return 0
}