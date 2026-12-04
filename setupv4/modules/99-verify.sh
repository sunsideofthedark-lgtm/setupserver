#!/bin/bash
# ==============================================================================
# Modul: verify
# ==============================================================================
# Abschlussprüfung: Netzwerk-Konnektivität, Docker-Netzwerk-Tests und die
# Ausgabe der nächsten Schritte.
#
# Zum Thema Neustart: Das Original-Script (setupv3.sh) hat hier am Ende
# reboot ausgeführt. Das ist in v4 NICHT mehr der Fall - das Hauptscript wertet
# REBOOT_AT_END bereits selbst aus und fragt nach dem letzten Modul nach dem
# Neustart. Dieses Modul gibt deshalb nur noch eine Empfehlung aus und löst
# selbst keinen Neustart aus.
#
# Config:
#   (kein eigener Schalter - dieses Modul ist immer aktiv)
# ==============================================================================

MODULE_ID="verify"
MODULE_NAME="Abschlussprüfung"
MODULE_DESC="Prüft Netzwerk-Konnektivität, testet Docker-Netzwerke und zeigt die nächsten Schritte"
MODULE_ORDER=99
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("verify")

VERIFY_TEST_IPV4="8.8.8.8"
VERIFY_TEST_IPV6="ipv6.google.com"
VERIFY_DOCKER_NETWORK="newt_talk"
VERIFY_IMAGE="busybox"

# Netzwerk-Konnektivität prüfen
verify_check_network() {
    debug "Prüfe Netzwerk-Konnektivität"

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] ping -c 1 ${VERIFY_TEST_IPV4}${C_RESET}" >&2
        return 0
    fi

    if ! ping -c 1 "$VERIFY_TEST_IPV4" >/dev/null 2>&1; then
        warning "Keine Internet-Verbindung erkannt. Einige Features könnten nicht funktionieren."
        return 1
    fi

    return 0
}

# Wurde IPv6 in der Docker-Daemon-Konfiguration aktiviert? Ohne diese
# Einstellung schlagen IPv6-Pings in Containern zwangsläufig fehl und der
# Test wäre bedeutungslos.
verify_docker_ipv6_enabled() {
    local daemon_json="/etc/docker/daemon.json"

    if [ -f "$daemon_json" ] && grep -qE '"ipv6"[[:space:]]*:[[:space:]]*true' "$daemon_json" 2>/dev/null; then
        return 0
    fi

    return 1
}

# Holt das Test-Image.
#
# Wichtig: Ein fehlgeschlagener Image-Pull und eine fehlgeschlagene
# Netzwerkverbindung fuehren beide dazu, dass "docker run" nicht laeuft. Ohne
# diese Trennung meldete der Test "IPv4-Verbindung nach auessen ist
# fehlgeschlagen", obwohl das Problem der Registry-Mirror war - der Server
# war dann zwar nicht falsch konfiguriert, die Meldung aber voellig falsch.
#
# Rueckgabe: 0 = Image vorhanden, 1 = Image nicht ladbar
verify_docker_ensure_image() {
    local image="$1"

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] docker pull ${image}${C_RESET}" >&2
        return 0
    fi

    if docker image inspect "$image" >/dev/null 2>&1; then
        debug "Test-Image ${image} ist bereits lokal vorhanden."
        return 0
    fi

    info "Lade Test-Image ${image}..."
    if docker pull "$image" >/dev/null 2>&1; then
        success "Test-Image ${image} geladen."
        return 0
    fi

    error "Test-Image ${image} konnte nicht geladen werden."
    echo "     Der Konnektivitaetstest wird uebersprungen - die Ursache liegt beim"
    echo "     Image-Pull (z. B. Registry-Mirror ohne dieses Image), NICHT beim Netzwerk."
    return 1
}

# Ping-Test in einem Container. $1 = Netzwerk (leer = Default), $2 = Ziel,
# $3 = Label, $4 = Protokoll (IPv4 oder IPv6)
verify_docker_ping() {
    local network="$1"
    local target="$2"
    local label="$3"
    local proto="${4:-IPv4}"
    local -a docker_args=()

    [ -n "$network" ] && docker_args=(--network "$network")

    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] docker run --rm ${docker_args[*]} ${VERIFY_IMAGE} ping -c 3 ${target}${C_RESET}" >&2
        return 0
    fi

    if docker run --rm "${docker_args[@]}" "$VERIFY_IMAGE" ping -c 3 "$target" >/dev/null 2>&1; then
        success "  -> [${label}] ${proto}-Verbindung nach außen ist erfolgreich!"
        return 0
    fi

    error "  -> [${label}] ${proto}-Verbindung nach außen ist fehlgeschlagen!"
    return 1
}

# Docker-Netzwerk-Konnektivitätstest
verify_docker_network() {
    local ipv6=0

    # Ohne Test-Image sagt der Test nichts ueber die Konnektivitaet aus.
    if ! verify_docker_ensure_image "$VERIFY_IMAGE"; then
        return 1
    fi

    if verify_docker_ipv6_enabled; then
        ipv6=1
    fi

    # --- Default Bridge ---
    info "Teste IPv4-Konnektivität (Default Bridge)..."
    verify_docker_ping "" "$VERIFY_TEST_IPV4" "Default" "IPv4"

    if [ "$ipv6" = "1" ]; then
        info "Teste IPv6-Konnektivität (Default Bridge)..."
        verify_docker_ping "" "$VERIFY_TEST_IPV6" "Default" "IPv6"
    else
        info "⏭️  Überspringe IPv6-Test (in daemon.json deaktiviert)"
    fi

    # --- newt_talk ---
    if [ "$DRY_RUN" = "1" ] || docker network inspect "$VERIFY_DOCKER_NETWORK" >/dev/null 2>&1; then
        echo ""
        info "Teste IPv4-Konnektivität ('${VERIFY_DOCKER_NETWORK}' Netzwerk)..."
        verify_docker_ping "$VERIFY_DOCKER_NETWORK" "$VERIFY_TEST_IPV4" "$VERIFY_DOCKER_NETWORK" "IPv4" || \
            warning "Bitte überprüfen Sie Ihre Docker-Netzwerkkonfiguration und Firewall-Regeln."

        if [ "$ipv6" = "1" ]; then
            info "Teste IPv6-Konnektivität ('${VERIFY_DOCKER_NETWORK}' Netzwerk)..."
            verify_docker_ping "$VERIFY_DOCKER_NETWORK" "$VERIFY_TEST_IPV6" "$VERIFY_DOCKER_NETWORK" "IPv6"
        fi
    else
        warning "Docker-Netzwerk '${VERIFY_DOCKER_NETWORK}' existiert nicht - Test wird übersprungen."
    fi
}

module_main() {
    local ssh_port admin_user

    # --- Netzwerk-Konnektivität ---
    echo ""
    verify_check_network

    # --- Docker-Netzwerk-Test ---
    if command -v docker >/dev/null 2>&1; then
        echo ""
        info "🧪 Finaler Docker-Netzwerk-Konnektivitätstest..."
        verify_docker_network
    else
        debug "Docker ist nicht installiert - Netzwerktest wird übersprungen."
    fi

    # --- Nächste Schritte ---
    ssh_port="$(config_get SSH_PORT 22)"
    admin_user="$(config_get ADMIN_USER "")"
    [ -n "$admin_user" ] || admin_user="<ADMIN_USER>"

    echo ""
    echo -e "${C_GREEN}🔗 SSH-Verbindung:${C_RESET}"
    echo -e "     ${C_BLUE}ssh -i /pfad/zum/privaten/schlüssel -p ${ssh_port} ${admin_user}@<IHRE_SERVER_IP>${C_RESET}"
    echo ""
    echo -e "${C_YELLOW}📝 Nächste Schritte:${C_RESET}"
    echo -e "     1. Testen Sie die SSH-Verbindung in einem NEUEN Terminal"
    echo -e "     2. Verwenden Sie den gespeicherten privaten SSH-Schlüssel"
    # Der Neustart wird nur empfohlen, wenn er wirklich noetig ist - die
    # Entscheidung faellt reboot_required.
    if reboot_required; then
        echo -e "     3. Starten Sie den Server neu: ${C_BLUE}sudo reboot${C_RESET}"
    fi
    echo ""
    echo -e "${C_RED}⚠️  KRITISCH: Testen Sie die SSH-Verbindung BEVOR Sie sich abmelden!${C_RESET}"
    echo ""

    info "📋 Setup-Log wurde gespeichert unter: ${LOGFILE:-nicht gesetzt}"

    echo ""
    echo -e "${C_YELLOW}===================================================================${C_RESET}"
    # reboot_required liefert 0 zurück, wenn KEIN Neustart nötig ist -
    # die Begründung gehört also in den Zweig, in dem ein Neustart nötig ist.
    if reboot_required; then
        echo -e "${C_YELLOW}Ein Neustart ist erforderlich: ${REBOOT_REASONS}${C_RESET}"
        echo -e "${C_YELLOW}(erkannt über ${REBOOT_SOURCE})${C_RESET}"
    else
        echo -e "${C_GREEN}Kein Neustart erforderlich - alle Änderungen sind bereits aktiv.${C_RESET}"
        echo -e "${C_YELLOW}Ein Neustart ist optional und kann später erfolgen.${C_RESET}"
    fi
    echo -e "${C_YELLOW}===================================================================${C_RESET}"
    echo ""

    # Bewusst KEIN Reboot hier - das Hauptscript prüft am Ende selbst
    # (reboot_required + REBOOT_AT_END) und startet nur dort neu.
    info "Ein Neustart erfolgt nur über das Hauptscript (REBOOT_AT_END)."

    # Die Prüfungen sind Diagnostik: ein fehlgeschlagener Test ist ein Hinweis,
    # aber kein Fehler des Setups - der Server bleibt nutzbar.
    return 0
}

module_status() {
    local net="offline"
    local docker="nicht installiert"
    local reboot="nicht nötig"

    ping -c 1 "$VERIFY_TEST_IPV4" >/dev/null 2>&1 && net="online"
    command -v docker >/dev/null 2>&1 && docker="vorhanden"
    # reboot_required liefert 0 zurück, wenn KEIN Neustart nötig ist.
    reboot_required || reboot="nötig"

    echo "Netzwerk ${net}, Docker ${docker}, Reboot ${reboot}"
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|ZIELZUSTAND|BEGRUENDUNG" aus und sonst nichts:
# show_audit ruft diese Funktion per $( ) auf, jedes zusaetzliche Output wuerde
# die Tabelle zerreissen.
module_audit() {
    local net="offline"
    local docker_state="fehlt"

    if ! command -v ping >/dev/null 2>&1; then
        echo "info|Konnektivität nicht prüfbar|ping ist nicht installiert"
        return 0
    fi

    ping -c 1 "$VERIFY_TEST_IPV4" >/dev/null 2>&1 && net="online"

    if command -v docker >/dev/null 2>&1; then
        if docker info >/dev/null 2>&1; then
            docker_state="erreichbar"
        else
            docker_state="Daemon antwortet nicht"
        fi
    fi

    if [ "$net" != "online" ] || [ "$docker_state" != "erreichbar" ]; then
        # Feld 2 ist der Ist-Zustand, Feld 3 der Zielzustand - show_audit
        # druckt "ist: <Feld 2>" und "soll: <Feld 3>".
        echo "abweichung|Netzwerk ${net}, Docker ${docker_state}|Netzwerk online, Docker erreichbar"
        return 0
    fi

    echo "ok|Netzwerk online, Docker erreichbar"
    return 0
}