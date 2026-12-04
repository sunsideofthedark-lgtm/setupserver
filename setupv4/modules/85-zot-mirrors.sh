#!/bin/bash
# ==============================================================================
# Modul: zot-mirrors
# ==============================================================================
# Leitet Docker-Pulls so um, dass sie zuerst über die eigene Zot-Instanz laufen
# und bei deren Ausfall auf das jeweilige Original-Registry zurückfallen.
#
# VORAUSSETZUNG: Docker wertet die hosts.toml-Dateien nur mit dem containerd
# Image Store aus ("features": {"containerd-snapshotter": true} in daemon.json).
# Ohne ihn bleibt die gesamte Konfiguration wirkungslos.
#
# WICHTIG - fremde hosts.toml-Dateien:
# Existiert für eine der Domains bereits eine hosts.toml (manuell angelegt,
# z. B. für einen Firmen-Mirror), wird sie vor dem Schreiben gesichert. Beim
# Rückbau wird der ORIGINALZUSTAND wiederhergestellt - die Datei wird nicht
# gelöscht. Vorhandene Dateien, die nicht zu dieser Zot-Instanz gehören,
# werden gemeldet.
#
# Die Verifikation läuft je Registry mit einem eigenen kleinen Test-Image.
# Nur die Mirror, deren Test-Pull fehlschlägt, werden zurückgerollt - ein
# Fehlschlag bei einer Registry bedeutet nicht, dass alle Mirrors kaputt sind.
#
# Config:
#   ZOT_MIRRORS     - Mirrors einrichten (Default false)
#   ZOT_ENDPOINT    - URL der Zot-Instanz
#   ZOT_USERNAME    - Benutzername oder API-Key-ID
#   ZOT_API_KEY     - API-Key; besser über Umgebung oder --set übergeben
#   ZOT_DOCKER_LOGIN - docker login ausführen
# ==============================================================================

MODULE_ID="zot-mirrors"
MODULE_NAME="Zot-Registry-Mirrors"
MODULE_DESC="Docker-Pulls über die eigene Zot-Registry leiten (hosts.toml)"
MODULE_ORDER=85
MODULE_REQUIRED_KEYS=()
MODULE_TAGS=("docker" "performance")

# "base" gehoert zum System und laeuft immer mit, "software" ist
# installierbare Software und im Auswahlmenue waehlbar.
MODULE_CATEGORY="software"
MODULE_SWITCH="ZOT_MIRRORS"

# Registry-Mappings: domain|upstream-server|zot-prefix|test-image
#   domain     - Name, wie er im Image-Pfad steht (z. B. ghcr.io/linuxserver/nginx)
#   upstream   - Echter Endpunkt im Internet (Fallback, falls Zot nicht antwortet)
#   prefix     - Ziel-Praefix unter dem Zot die Images ablegt (sync-Sektion config.json)
#   test-image - kleines Image zum Testen des Mirrors - es MUSS in der
#                jeweiligen Registry existieren, sonst gilt der Mirror als
#                defekt und wird zurückgerollt
ZOT_REGISTRIES=(
    "docker.io|https://registry-1.docker.io|docker-images|busybox:latest"
    "ghcr.io|https://ghcr.io|ghcr|ghcr.io/stargz-containers/alpine:3.8-esgz"
    "quay.io|https://quay.io|quay|quay.io/prometheus/busybox:latest"
    "mcr.microsoft.com|https://mcr.microsoft.com|mcr|mcr.microsoft.com/dotnet/runtime-deps:8.0-alpine"
    "registry.k8s.io|https://registry.k8s.io|k8s|registry.k8s.io/pause:3.9"
    "gcr.io|https://gcr.io|gcr|gcr.io/google-containers/pause:3.9"
    "public.ecr.aws|https://public.ecr.aws|ecr|public.ecr.aws/docker/library/busybox:latest"
)

ZOT_CERTS_DIR="/etc/docker/certs.d"
ZOT_DAEMON_JSON="/etc/docker/daemon.json"

# Verzeichnis mit den Originalen der hosts.toml-Dateien. Nur während eines
# Laufes - beim Rückbau wird daraus der Originalzustand wiederhergestellt.
ZOT_BACKUP_DIR=""

# Entfernt führende/abschließende Schrägstriche. Das http(s)://-Schema bleibt
# erhalten, da es in der hosts.toml zwingend benötigt wird.
zot_normalize_endpoint() {
    local url="$1"
    url="${url#/}"
    url="${url%/}"
    echo "$url"
}

# Entfernt das http(s):// für Aufrufe, die nur den Hostnamen erwarten
zot_strip_scheme() {
    local url="$1"
    url="${url#http://}"
    url="${url#https://}"
    echo "$url"
}

zot_validate_endpoint() {
    local url="$1"
    [[ "$url" =~ ^https?:// ]] || return 1
    local host
    host="$(zot_strip_scheme "$url")"
    host="${host%%/*}"
    host="${host%%:*}"
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] || return 1
    return 0
}

zot_validate_domain() {
    local domain="$1"
    [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] || return 1
    return 0
}

zot_containerd_store_active() {
    local driver_status
    driver_status=$(docker info -f '{{ .DriverStatus }}' 2>/dev/null || true)
    debug "Docker DriverStatus: $driver_status"
    [[ "$driver_status" == *"io.containerd.snapshotter.v1"* ]]
}

# Wartet darauf, dass der Docker-Daemon wieder ansprechbar ist.
#
# Nach einem Neustart ist der Daemon nicht sofort bereit. Ohne diese
# Wartezeit endet das Modul mit Exit 2, obwohl der Neustart funktioniert
# hat - ein klassischer Race.
zot_wait_for_docker() {
    local waited=0
    local timeout="${1:-60}"

    while [ "$waited" -lt "$timeout" ]; do
        if docker info >/dev/null 2>&1; then
            debug "Docker-Daemon ist nach ${waited}s wieder bereit."
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done

    return 1
}

# Aktiviert den containerd Image Store, ohne bestehende Einstellungen zu verlieren
zot_enable_containerd_store() {
    # Wichtig: Im Dry-Run darf hier nichts geschrieben werden - das Python
    # darunter würde die echte daemon.json sonst wirklich verändern.
    if [ "$DRY_RUN" = "1" ]; then
        echo -e "${C_MAGENTA}[DRY-RUN] würde \"containerd-snapshotter\": true in ${ZOT_DAEMON_JSON} eintragen${C_RESET}" >&2
        log_action "DRY-RUN" "enable containerd-snapshotter in ${ZOT_DAEMON_JSON}"
        return 0
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        warning "python3 ist nicht installiert - '$ZOT_DAEMON_JSON' wird nicht automatisch geändert."
        echo "     Bitte von Hand in '$ZOT_DAEMON_JSON' ergänzen:"
        echo '     { "features": { "containerd-snapshotter": true } }'
        echo "     Danach: systemctl restart docker"
        return 1
    fi

    info "Aktiviere containerd Image Store in '$ZOT_DAEMON_JSON' ..."
    if python3 - "$ZOT_DAEMON_JSON" << 'ZOTPYEOF'
import json, os, shutil, sys

path = sys.argv[1]
try:
    with open(path) as f:
        data = json.load(f)
except FileNotFoundError:
    data = {}
except json.JSONDecodeError as e:
    print(f"FEHLER: {path} enthaelt kein gueltiges JSON: {e}")
    sys.exit(1)

if not isinstance(data, dict):
    print("FEHLER: unerwarteter Aufbau in daemon.json")
    sys.exit(1)

features = data.get("features")
if not isinstance(features, dict):
    features = {}
features["containerd-snapshotter"] = True
data["features"] = features

tmp = path + ".zot-tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.chmod(tmp, 0o644)
shutil.move(tmp, path)
ZOTPYEOF
    then
        success "daemon.json aktualisiert (bestehende Einstellungen erhalten)."
        return 0
    fi

    error "Aktualisierung von '$ZOT_DAEMON_JSON' fehlgeschlagen."
    return 1
}

# ---------------------------------------------------------------------------
# hosts.toml: sichern, schreiben, zurueckbauen
# ---------------------------------------------------------------------------

# Sichert eine vorhandene hosts.toml, damit beim Rückbau der
# Originalzustand wiederhergestellt werden kann.
#
# Gibt 0 zurück, wenn gesichert wurde (oder es nichts zu sichern gab).
zot_backup_hosts_toml() {
    local target_file="$1"
    local backup_file

    [ -f "$target_file" ] || return 0

    if [ -z "$ZOT_BACKUP_DIR" ]; then
        ZOT_BACKUP_DIR="$(mktemp -d /tmp/zot-mirrors.XXXXXX 2>/dev/null)" || {
            error "Es konnte kein temporäres Verzeichnis für die Sicherung angelegt werden."
            return 1
        }
    fi

    backup_file="${ZOT_BACKUP_DIR}/$(echo "$target_file" | tr '/' '_')"
    if ! cp -p "$target_file" "$backup_file" 2>/dev/null; then
        error "Die vorhandene Datei '$target_file' konnte nicht gesichert werden."
        return 1
    fi

    return 0
}

# Gehört die vorhandene hosts.toml zu dieser Zot-Instanz?
zot_hosts_toml_is_ours() {
    local target_file="$1" endpoint="$2"

    [ -f "$target_file" ] || return 1
    grep -qF "$endpoint" "$target_file" 2>/dev/null
}

# Der Server-Eintrag einer vorhandenen hosts.toml (für die Meldung).
zot_hosts_toml_server() {
    local target_file="$1"

    [ -f "$target_file" ] || return 0
    sed -n 's/^[[:space:]]*server[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' \
        "$target_file" 2>/dev/null | head -n1
}

# Entfernt die Mirror-Konfiguration wieder - oder stellt den vorherigen
# Zustand wieder her.
#
# Wird gebraucht, wenn die Verifikation zeigt, dass ein Mirror keine Images
# liefert: dann würde jeder weitere Pull auf dem Server über den Mirror
# laufen und fehlschlagen - der Server könnte keine Images mehr ziehen.
#
# Wichtig: Eine Datei, die vorher schon da war (z. B. ein manuell
# konfigurierter Firmen-Mirror), wird NICHT gelöscht, sondern aus der
# Sicherung wiederhergestellt. Nur Dateien, die dieses Modul selbst
# angelegt hat, werden entfernt.
#
# Ohne Argument werden alle Registries zurückgebaut.
zot_remove_mirrors() {
    local item domain target_dir target_file backup_file
    local restored=0 removed=0
    local -a targets=()

    if [ $# -gt 0 ]; then
        targets=("$@")
    else
        for item in "${ZOT_REGISTRIES[@]}"; do
            IFS="|" read -r domain _ _ _ <<< "$item"
            targets+=("$domain")
        done
    fi

    for domain in "${targets[@]}"; do
        target_dir="${ZOT_CERTS_DIR}/${domain}"
        target_file="${target_dir}/hosts.toml"
        [ -f "$target_file" ] || continue

        backup_file=""
        if [ -n "$ZOT_BACKUP_DIR" ]; then
            backup_file="${ZOT_BACKUP_DIR}/$(echo "$target_file" | tr '/' '_')"
        fi

        if [ -n "$backup_file" ] && [ -f "$backup_file" ]; then
            if cp -p "$backup_file" "$target_file" 2>/dev/null; then
                restored=$((restored + 1))
                success "  ${domain}: urspruengliche hosts.toml wiederhergestellt"
                continue
            fi
            warning "  ${domain}: die urspruengliche hosts.toml konnte nicht wiederhergestellt werden."
        fi

        # Kein Original vorhanden - die Datei stammt aus diesem Lauf.
        if rm -f "$target_file" 2>/dev/null; then
            removed=$((removed + 1))
        fi
        rmdir "$target_dir" 2>/dev/null || true
    done

    if [ "$restored" -gt 0 ] || [ "$removed" -gt 0 ]; then
        success "Mirror-Konfiguration zurueckgerollt (${restored} wiederhergestellt, ${removed} entfernt) - Images werden wieder direkt geholt."
    else
        debug "Keine Mirror-Dateien zum Entfernen vorhanden."
    fi

    return 0
}

# Entfernt die Sicherungsverzeichnis - die Originale werden nur während
# eines Laufes gebraucht.
zot_cleanup_backups() {
    [ -n "$ZOT_BACKUP_DIR" ] || return 0
    rm -rf "$ZOT_BACKUP_DIR" 2>/dev/null || true
    ZOT_BACKUP_DIR=""
}

# Verifiziert die Mirrors - je Registry ein eigenes Test-Image.
#
# Nur die Mirror, deren Test-Pull fehlschlägt, werden zurückgerollt.
# Rückgabe: 0 = alle Mirrors liefern, 1 = mindestens ein Mirror ist defekt.
zot_verify_mirrors() {
    local item domain upstream prefix test_image
    local -a failed=()

    for item in "${ZOT_REGISTRIES[@]}"; do
        IFS="|" read -r domain upstream prefix test_image <<< "$item"
        [ -n "$domain" ] || continue

        if [ -z "$test_image" ]; then
            warning "Für ${domain} ist kein Test-Image hinterlegt - die Registry wird nicht geprüft."
            continue
        fi

        info "Teste ${domain} mit ${test_image}..."
        if docker pull "$test_image" >/dev/null 2>&1; then
            success "  ${domain}: Mirror liefert Images."
        else
            error "  ${domain}: Test-Pull fehlgeschlagen - der Mirror liefert keine Images."
            failed+=("$domain")
        fi
    done

    if [ ${#failed[@]} -eq 0 ]; then
        return 0
    fi

    echo "     Ursache ist meist eines von:"
    echo "       * der Sync-Job auf der Zot-Instanz laeuft nicht oder haengt"
    echo "       * der API-Key hat keine Leseberechtigung fuer das Repository"
    echo "       * der Pfad-Prefix passt nicht zur Sync-Konfiguration (${ZOT_REGISTRIES[0]})"
    warning "Die Mirror-Konfiguration wird zurueckgerollt, damit der Server"
    echo "     weiterhin Images ziehen kann."
    zot_remove_mirrors "${failed[@]}"

    return 1
}

module_main() {
    local endpoint hostname username api_key item domain upstream prefix test_image
    local target_dir target_file do_login=0
    local existing_server

    if ! command -v docker >/dev/null 2>&1; then
        skip "Docker ist nicht installiert - Zot-Mirrors können nicht eingerichtet werden."
        return 1
    fi

    # --- containerd Image Store prüfen (Voraussetzung) ---
    echo ""
    info "Prüfe containerd Image Store..."
    if zot_containerd_store_active; then
        success "containerd Image Store ist aktiv - hosts.toml wird ausgewertet."
    else
        warning "containerd Image Store ist NICHT aktiv."
        warning "Ohne ihn ignoriert Docker die hosts.toml-Dateien komplett."
        if ! ask_yes_no "Soll der containerd Image Store jetzt aktiviert werden? (erfordert Docker-Neustart)" "y"; then
            skip "Zot-Mirrors werden übersprungen."
            return 1
        fi
        if ! zot_enable_containerd_store; then
            return 2
        fi
        warning "Docker muss neu gestartet werden - laufende Container werden dabei unterbrochen."
        if ! ask_yes_no "Docker jetzt neu starten?" "y"; then
            warning "Docker wurde nicht neu gestartet."
            echo "     Ohne Neustart bleibt die Mirror-Konfiguration ohne Wirkung."
            return 1
        fi
        run_cmd systemctl restart docker
        if [ "$DRY_RUN" = "1" ]; then
            success "containerd Image Store würde nach dem Neustart aktiv sein."
        else
            # Auf die Bereitschaft warten - nach dem Neustart ist der
            # Daemon nicht sofort ansprechbar.
            if ! zot_wait_for_docker 60; then
                error "Der Docker-Daemon war nach dem Neustart nicht bereit."
                return 2
            fi
            if zot_containerd_store_active; then
                success "containerd Image Store ist jetzt aktiv."
            else
                error "containerd Image Store ist nach dem Neustart nicht aktiv."
                return 2
            fi
        fi
    fi

    # --- Zielwerte bestimmen ---
    endpoint="$ZOT_ENDPOINT"

    if ! zot_validate_endpoint "$endpoint"; then
        warning "ZOT_ENDPOINT aus der Config ist ungültig: '$endpoint'"
        if ! ask_value "Zot-Endpoint" "https://zot.sunriseing.dev" endpoint; then
            return 2
        fi
    fi
    endpoint="$(zot_normalize_endpoint "$endpoint")"
    hostname="$(zot_strip_scheme "$endpoint")"

    username="$ZOT_USERNAME"
    if [ -z "$username" ]; then
        ask_value "Zot-Benutzername" "admin" username || return 2
    fi

    # --- API-Key: aus Config, Umgebung oder interaktiv ---
    if [ -z "$ZOT_API_KEY" ] && config_bool ZOT_DOCKER_LOGIN; then
        warning "Kein Zot-API-Key gesetzt (Config, Umgebung oder --set)."
        if [ "$NON_INTERACTIVE" = "1" ]; then
            skip "docker login wird übersprungen - nicht-interaktiver Modus ohne Secret."
        elif ! ask_secret "Zot-API-Key (optional, Enter überspringt, bleibt verborgen)" api_key optional; then
            return 2
        else
            ZOT_API_KEY="$api_key"
        fi
    fi

    if [ -n "$ZOT_API_KEY" ]; then
        debug "API-Key empfangen: $(mask_secret "$ZOT_API_KEY")"
        do_login=1
    else
        warning "docker login wird übersprungen - Anmeldung muss später manuell erfolgen."
    fi

    # --- hosts.toml-Dateien schreiben ---
    echo ""
    info "Erstelle hosts.toml für ${#ZOT_REGISTRIES[@]} Registries..."

    for item in "${ZOT_REGISTRIES[@]}"; do
        IFS="|" read -r domain upstream prefix test_image <<< "$item"

        if ! zot_validate_domain "$domain"; then
            error "Ungültiger Registry-Domain: '$domain' - wird übersprungen."
            continue
        fi
        if [ -z "$upstream" ] || [ -z "$prefix" ]; then
            error "Unvollständiger Registry-Eintrag: '$item' - wird übersprungen."
            continue
        fi

        target_dir="${ZOT_CERTS_DIR}/${domain}"
        target_file="${target_dir}/hosts.toml"

        if [ "$DRY_RUN" = "1" ]; then
            echo -e "${C_MAGENTA}[DRY-RUN] würde schreiben: ${target_file}${C_RESET}" >&2
            continue
        fi

        # Vorhandene Datei sichern - beim Rückbau wird der Originalzustand
        # wiederhergestellt. Eine fremde hosts.toml (z. B. ein Firmen-Mirror)
        # wird gemeldet, bevor sie ersetzt wird.
        if [ -f "$target_file" ]; then
            if zot_hosts_toml_is_ours "$target_file" "$endpoint"; then
                debug "Vorhandene hosts.toml für ${domain} gehört zu dieser Zot-Instanz."
            else
                existing_server="$(zot_hosts_toml_server "$target_file")"
                warning "Für ${domain} existiert bereits eine fremde hosts.toml${existing_server:+ (server = ${existing_server})}."
                warning "Sie wird gesichert und durch den Zot-Mirror ersetzt - beim Rückbau kommt der Originalzustand zurück."
            fi
            if ! zot_backup_hosts_toml "$target_file"; then
                error "Für ${domain} kann keine Sicherung angelegt werden - die Datei bleibt unverändert."
                continue
            fi
        fi

        if ! mkdir -p "$target_dir"; then
            error "Das Verzeichnis ${target_dir} konnte nicht angelegt werden - ${domain} wird übersprungen."
            continue
        fi

        if ! cat > "$target_file" << EOFZOT
server = "${upstream}"

[host."${endpoint}/v2/${prefix}"]
  capabilities = ["pull", "resolve"]
  override_path = true
EOFZOT
        then
            error "Die Datei ${target_file} konnte nicht geschrieben werden - ${domain} wird übersprungen."
            continue
        fi

        if ! chmod 644 "$target_file"; then
            warning "Die Rechte der Datei ${target_file} konnten nicht gesetzt werden."
        fi

        debug "hosts.toml geschrieben: $target_file"
        success "  ${domain} → ${endpoint}/v2/${prefix} (Fallback: ${upstream})"
    done

    # --- docker login ---
    if [ "$do_login" = "1" ]; then
        echo ""
        info "Melde '$hostname' als '$username' an..."
        # Docker kann keine Browser-Weiterleitung fuer OpenID Connect - Zot
        # akzeptiert API-Tokens deshalb direkt via HTTP Basic Authentication.
        # --password-stdin haelt den Key aus Bash-History und Prozessliste heraus.
        if printf '%s' "$ZOT_API_KEY" | run_eval "docker login '$hostname' -u '$username' --password-stdin"; then
            if [ "$DRY_RUN" = "1" ]; then
                # Im Trockenlauf wurde gar nicht angemeldet - eine
                # Erfolgsmeldung waere hier schlicht falsch.
                info "docker login würde für '$hostname' ausgeführt."
            else
                success "docker login erfolgreich."
            fi
        else
            error "docker login fehlgeschlagen - Benutzername und API-Key prüfen."
        fi
    fi

    unset api_key

    echo ""
    success "Zot-Registry-Mirrors eingerichtet."

    # --- Verifikation ---
    # Der Mirror muss wirklich Images liefern. Ist das nicht der Fall, laeuft
    # jeder kuenftige Pull ueber den Mirror und schlaegt fehl - der Server
    # koennte dann gar keine Images mehr ziehen. Geprueft wird deshalb JEDE
    # Registry mit einem eigenen kleinen Image - nur die defekten Mirror
    # werden zurueckgerollt.
    if [ "$DRY_RUN" != "1" ]; then
        echo ""
        info "Verifiziere die Mirrors (je Registry ein Test-Image)..."
        if ! zot_verify_mirrors; then
            zot_cleanup_backups
            return 2
        fi
        success "Alle Mirrors liefern Images."
    fi

    # Die Sicherungen werden nur für die Dauer des Laufs gebraucht.
    zot_cleanup_backups

    info "Weitere Images pruefen Sie mit: docker pull ghcr.io/linuxserver/nginx:latest"
    return 0
}

module_status() {
    local count=0
    local item domain
    for item in "${ZOT_REGISTRIES[@]}"; do
        IFS="|" read -r domain _ _ _ <<< "$item"
        if [ -f "${ZOT_CERTS_DIR}/${domain}/hosts.toml" ]; then
            count=$((count + 1))
        fi
    done

    if zot_containerd_store_active; then
        echo "${count}/${#ZOT_REGISTRIES[@]} konfiguriert, containerd aktiv"
    else
        echo "${count}/${#ZOT_REGISTRIES[@]} konfiguriert, containerd INAKTIV"
    fi
}

# --- Audit ---
# Gibt genau eine Zeile "ZUSTAND|ZIELZUSTAND|BEGRUENDUNG" aus und sonst nichts:
# show_audit ruft diese Funktion per $( ) auf, jedes zusaetzliche Output wuerde
# die Tabelle zerreissen.
module_audit() {
    local count=0
    local item domain total
    total="${#ZOT_REGISTRIES[@]}"

    if ! config_bool ZOT_MIRRORS; then
        echo "info|Keine Zot-Mirrors angefordert|ZOT_MIRRORS ist nicht gesetzt"
        return 0
    fi

    if ! command -v docker >/dev/null 2>&1; then
        echo "info|hosts.toml nicht bewertbar|Docker ist nicht installiert - die Mirror-Dateien wuerden ohnehin ignoriert"
        return 0
    fi

    for item in "${ZOT_REGISTRIES[@]}"; do
        IFS="|" read -r domain _ _ _ <<< "$item"
        if [ -f "${ZOT_CERTS_DIR}/${domain}/hosts.toml" ]; then
            count=$((count + 1))
        fi
    done

    # Ohne containerd Image Store ist die Konfiguration wirkungslos - das ist
    # der schwerwiegendere Befund und steht deshalb vorn.
    if ! zot_containerd_store_active; then
        echo "abweichung|containerd Image Store inaktiv|${count}/${total} hosts.toml vorhanden, aber Docker wertet sie ohne containerd-Snapshotter nicht aus"
        return 0
    fi

    if [ "$count" -eq 0 ]; then
        echo "abweichung|keine hosts.toml|ZOT_MIRRORS ist gesetzt, unter ${ZOT_CERTS_DIR} liegt keine einzige hosts.toml"
        return 0
    fi

    if [ "$count" -lt "$total" ]; then
        echo "abweichung|nur ${count}/${total} hosts.toml|$((total - count)) Registry-Mirror(s) fehlen unter ${ZOT_CERTS_DIR}"
        return 0
    fi

    echo "ok|${count}/${total} hosts.toml, containerd aktiv"
    return 0
}
