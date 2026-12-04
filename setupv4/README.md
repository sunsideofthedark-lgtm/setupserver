# setupv4 — Modulares Server-Setup

Die modulare Nachfolgerin von `setupv3.sh`. Gleiche Aufgaben, aber aufgeteilt
in eigenständige Module, die einzeln getestet, einzeln aktiviert und einzeln
weiterentwickelt werden können.

`setupv3.sh` bleibt unverändert erhalten und läuft weiter — beide Systeme
können parallel genutzt werden.

---

## Wo die Dateien liegen

Egal von wo du `setup.sh` startest: Beim ersten Lauf kopiert sich das Script
nach **`/opt/serversetup`** und läuft von dort weiter.

```
/opt/serversetup/
├── setup.sh              Einstiegspunkt: CLI, Ablaufsteuerung
├── lib/
│   ├── core.sh           Ausgabe, Logging, Eingaben, Validierung
│   ├── os.sh             Betriebssystem, Paketmanager, Services
│   ├── config.sh         Config laden, mergen, validieren
│   └── modules.sh        Module finden, auswählen, ausführen
├── modules/
│   └── <ORDNER>-<ID>.sh  ein Modul pro Datei
├── config/
│   ├── setup.conf
│   └── servers/
│       └── <hostname>.conf   Server-Profil, automatisch erkannt
└── logs/
    └── setup.log              Logfile (Modus 600, mit Rotation)
```

Ein alternatives Ziel lässt sich mit `SETUP_HOME=/pfad` setzen. Wer nicht
umziehen möchte, startet mit `--no-relocate`.

Die Ordnernummer im Dateinamen (`10-system-update.sh`) ist zugleich die
Ausführungsreihenfolge. Neue Module brauchen keine Registrierung — der Loader
findet jede `.sh` in `modules/` anhand ihrer Metadaten.

---

## Schnellstart

```bash
# 1. Interaktiv starten - Setup stellt Fragen
sudo bash setup.sh

# 2. Konfigurationsdatei erzeugen (ausfüllen)
sudo bash setup.sh --init
#    -> legt /opt/serversetup/config/setup.conf an

# 3. Nicht-interaktiv mit Config laufen
sudo bash setup.sh --config config/setup.conf

# 4. Ab hier geht es immer vom festen Ort
sudo /opt/serversetup/setup.sh --status
```

`--init` schreibt nach `config/setup.conf` — genau die Datei, die Schritt 3
lädt. Existiert sie schon, wird sie **nicht** überschrieben (Exit 1 mit
Hinweis). Ein relativer `--config`-Pfad wird notfalls unter
`/opt/serversetup/config/` gesucht, damit der Pfad auch nach der
Selbstinstallation stimmt.

`SETUP_HOME` muss ein **absoluter** Pfad sein (`/opt/serversetup`). Ein
relativer Pfad wird abgewiesen — sonst legt das Setup im aktuellen
Arbeitsverzeichnis ein Verzeichnis an.

### Menü

Start ohne Argumente öffnet ein Menü mit fünf Punkten:

```
  30 Module verfügbar.

  1. Komplettes Setup      alle Module in Ausführungsreihenfolge
  2. Modulare Auswahl    einzelne Schritte selbst wählen
  3. Nur prüfen          Zustand prüfen, nichts ändern (Audit)
  4. Beenden
  5. Web-Oberfläche      Auswahl im Browser (nur lokal/private IP)
```

Bei Punkt 2 wird jedes Modul mit Nummer und Kurzbeschreibung gelistet.
Auswählbar sind Bereiche und Einzelausgaben:

```
Welche Module ausführen?
  alle | keine | Nummern, z. B. 1-4,7 oder einzelne wie 3,9,15
  (Enter ohne Eingabe = alle)

  > 1-3,15
```

Ohne Terminal (cron, Ansible, CI) startet das Menü nicht — der Lauf bricht
dann ab und verweist auf `--modules` bzw. `--non-interactive`, statt zu hängen.

### Die zwei Bedienwege

Es gibt zwei Wege zum Setup — beide starten dasselbe Skript:

| Weg | Aufruf | Oberfläche |
|---|---|---|
| **Konsole** | `sudo bash setup.sh` | Vollbild-Oberfläche (TUI) bzw. Textmenü |
| **Browser** | `sudo bash setup.sh --gui` | Web-Oberfläche auf `127.0.0.1:8443` |

Die Vollbild-Oberfläche ist der Default, sobald ein Terminal zur Verfügung
steht. Wer lieber im Browser klickt, nimmt `--gui`; Punkt 5 im Textmenü
startet dieselbe Web-Oberfläche.

#### Web-Oberfläche (`--gui`)

`--gui` startet einen lokalen Webserver (`gui/server.py`), der die Modulliste
und alle Schalter aus der Konfiguration liest und das Setup mit der gewählten
Einstellung startet. Die Ausgabe läuft live in die Seite.

```bash
sudo bash setup.sh --gui                       # 127.0.0.1:8443
sudo bash setup.sh --gui --gui-port 9000       # anderer Port
sudo bash setup.sh --gui --gui-bind 10.0.0.5   # private Adresse (NetBird-IP)
```

**Sicherheitsregeln.** Der Server führt das Setup als root aus und darf
deshalb nur auf `127.0.0.1` oder einer privaten Adresse lauschen. Eine Bindung
an `0.0.0.0` oder eine öffentliche IP wird **verweigert** (Exit 2). Zusätzlich
gilt ein Zugriffstoken: es wird beim Start ausgegeben und muss in der URL
mitgeschickt werden. Die HTML-Seite selbst lädt auch ohne Token, enthält aber
keine Daten — jede API-Antwort prüft den Token und antwortet sonst mit 403
(„Zugriff verweigert"). Für den Zugriff von einem anderen Rechner:

```bash
ssh -L 8443:127.0.0.1:8443 <benutzer>@<server>
```

Secrets (Zot-API-Key, Komodo-Passkey, Tailscale-Auth-Key …) werden **nicht**
in der Konfigurationsdatei gespeichert, sondern in der Oberfläche eingegeben
und über die Umgebung an den Kindprozess gereicht — nie über die
Argumentliste, die sonst unter `/proc/<pid>/cmdline` lesbar wäre.

Voraussetzung ist `python3` (aus den Paketquellen des Servers). Die
Oberfläche liegt unter `setupv4/gui/` und wird bei der Selbstinstallation
mit nach `/opt/serversetup/gui/` kopiert.

### Terminal-Oberfläche

Sobald ein Terminal zur Verfügung steht, startet das Setup mit einer
**Vollbild-Oberfläche** — ohne externe Abhängigkeit, nur ANSI-Steuerzeichen
(funktioniert über SSH in MobaXterm, PuTTY, tmux und jedem xterm-kompatiblen
Terminal). Ohne Terminal (cron, Ansible, CI) läuft der klassische Textpfad.

**Phase 1 — Auswahl.** Eine Checkliste der installierbaren Software:

```
  setupv4 · Software-Auswahl                    Host: su-010   22:34
════════════════════════════════════════════════════════════════════

  Welche Software soll eingerichtet werden?  (Enter = bestätigen)

   1  [✓]  Docker                           docker
   2  [ ]  Node.js                          nodejs
   3  [ ]  Zot-Registry-Mirrors              zot-mirrors
  ...

  5 von 15 Paketen ausgewählt · 13 Systemmodule laufen immer mit

  ↑↓ bewegen · Leertaste umschalten · Enter bestätigen · g Web-Oberfläche · q abbrechen
```

Die Taste **g** startet die Web-Oberfläche statt des Konsolen-Wegs — so
lässt sich der Bedienweg auch aus der Vollbild-Oberfläche heraus wechseln.

**Phase 2 — Ausführung.** Ein Live-Dashboard mit Fortschrittsbalken, der
Tabelle aller Module und einem Logfenster:

```
  setupv4 · Ausführung                         su-010   22:34:12   1m07s

  ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░  8/28 Module

  ✓  system-update        Systemaktualisierung        OK    69s
  ✓  auto-updates         Automatische Updates         OK     2s
  ▸  fail2ban             Fail2Ban                 läuft    12s
  ○  crowdsec             CrowdSec                wartet     –

  ── Log ──────────────────────────────────────────────────────────
  [INFO] Installiere Fail2Ban...
```

Die Rückfragen der Module (Admin-Benutzername, Passphrase, Tokens) stehen
unten im Logfenster und werden dort beantwortet — der Setup-Prozess liest
sie direkt vom Terminal.

**Phase 3 — Ergebnis.** Eine Karte mit dem Ergebnis je Modul und dem Hinweis
auf das Logfile.

Die beiden Optionen `--tui` und `--no-tui` stehen auch in der
[Optionsübersicht](#optionen).

### Software-Auswahl im Textmodus

Punkt 1 („Komplettes Setup“) fragt zuerst ab, **welche Software** eingerichtet
werden soll. Die Systemmodule (Systemupdate, Hostname, Zeitzone, Benutzer,
SSH-Härtung, Firewall, Wartung …) laufen immer mit — auswählbar ist nur die
installierbare Software:

```
  Software-Auswahl
============================================================

  Welche Software soll eingerichtet werden?

   1) [x] Docker                         docker
   2) [ ] ZFS ARC-Cache                  zfs-arc
   3) [ ] Node.js                        nodejs
   4) [ ] Zot-Registry-Mirrors           zot-mirrors
   5) [ ] NetBird                        netbird
   6) [ ] Fail2Ban                       fail2ban
   7) [ ] CrowdSec                       crowdsec
   8) [ ] NGINX Webserver                nginx
   9) [ ] Prometheus Node Exporter       node-exporter
  10) [ ] Monitoring- und Alltagswerkzeuge monitoring-tools
  11) [ ] Komodo Periphery Agent         komodo
  12) [ ] Pangolin SPK Provisioning      pangolin
  13) [ ] Git SSH-Keys                   git-ssh
  14) [ ] ClamAV Antivirus               clamav
  15) [ ] Omnisight Agent                omnisight

  Nummern zum Umschalten (z. B. 2,5,7-9) | alle | keine
  (Enter ohne Eingabe = Auswahl unveraendert lassen)
  >
```

Die Voreinstellung kommt aus der Konfiguration: ein gesetzter `INSTALL_*`-Schalter
ist angehakt. **Docker ist standardmäßig aktiv**, weil Komodo, Pangolin,
NetBird und das Docker-Port-Audit es voraussetzen — es bleibt aber abwählbar.

Die Auswahl gilt für den laufenden Durchgang. Ist eine Konfigurationsdatei
geladen, fragt das Setup danach, ob die Auswahl in die Datei zurückgeschrieben
werden soll (mit Sicherung der Originaldatei). Ohne geladene Config gilt die
Auswahl nur für diesen Lauf.

Die Softwaremodule, die nicht angehakt sind, erscheinen im Modulplan als
„nicht ausgewählt — wird übersprungen“ und laufen nicht.

## Optionen

| Option | Bedeutung |
|--------|-----------|
| `-c, --config <datei>` | Konfigurationsdatei laden || `--modules <liste>` | Nur diese Module (`users,firewall`) |
| `--set KEY=WERT` | Einzelne Variable überschreiben, mehrfach möglich |
| `-n, --dry-run` | Nichts ändern, nur anzeigen |
| `-y, --yes` | Rückfragen automatisch mit Ja beantworten |
| `--non-interactive` | Keine Rückfragen — fehlende Werte brechen ab |
| `--list` | Verfügbare Module auflisten |
| `--status` | Status der gewählten Module prüfen |
| `--audit` | Ist-Zustand gegen die Zielkonfiguration prüfen |
| `--init` | Startkonfiguration `config/setup.conf` erzeugen |
| `--tui` | Terminal-Oberfläche erzwingen |
| `--no-tui` | Klassische Textausgabe statt der Oberfläche |
| `--gui` | Web-Oberfläche im Browser starten (nur `127.0.0.1` oder private IP) |
| `--gui-bind <addr>` | Adresse der Web-Oberfläche (Standard `127.0.0.1`) |
| `--gui-port <port>` | Port der Web-Oberfläche (Standard `8443`) |
| `--mesh <vpn>` | VPN-First: `netbird` oder `tailscale` — Mesh zuerst, dann Bindung |
| `--no-profile` | Server-Profil ignorieren |
| `--no-relocate` | Nicht nach `/opt/serversetup` umziehen |
| `DEBUG=1` | Ausführliche Debug-Ausgabe |

---

## Konfiguration

Die Config ist eine **Shell-Datei** und wird gesourct. Damit sind Bedingungen,
Schleifen und Listen möglich:

```bash
# config/servers/su-004.conf
SERVER_ROLE="web"
INSTALL_NGINX=true

if [[ "$SERVER_ROLE" == "pangolin" ]]; then
    FIREWALL_EXTRA_PORTS="51820/udp,21820/udp"
fi
```

### Ladereihenfolge

Spätere Angaben gewinnen:

1. Defaults aus `lib/config.sh`
2. Umgebungsvariablen (`ZOT_API_KEY` usw.) — überschreiben nur die Defaults
3. `config/setup.conf`
4. `config/servers/<hostname>.conf` — automatisch geladen
5. `--set KEY=WERT`

Ein Tippfehler in der Config fällt auf: `INSAL_DOCKER=true` erzeugt eine
Warnung, statt stillschweigend nichts zu tun.

### Mehrere Server

```bash
for server in su-001 su-002 su-003 su-004; do
    ssh "root@$server" "sudo bash setup.sh --config config/setup.conf"
done
```

Jeder Server nimmt sein eigenes Profil, weil `config/servers/<hostname>.conf`
automatisch anhand des Hostnamens geladen wird.

### Secrets

Nicht in die Config schreiben, sondern zur Laufzeit übergeben:

```bash
ZOT_API_KEY=... sudo -E bash setup.sh --config config/setup.conf
sudo bash setup.sh --config c.conf --set ZOT_API_KEY=...
```

Wichtig: Ein **leeres** `ZOT_API_KEY=""` in der Config überschreibt den Wert
aus der Umgebung wieder. Die Vorlage lässt die Zeile deshalb auskommentiert.

Werte aus der Umgebung erscheinen im Log nur maskiert (`abcd****wxyz`).

---

## Module

| # | ID | Name | Art | Schalter |
|---|-----|------|-----|----------|
| 10 | `system-update` | Systemaktualisierung | System | `SYSTEM_UPDATE` |
| 20 | `auto-updates` | Automatische Sicherheitsupdates | System | `AUTO_UPDATES` |
| 30 | `hostname` | Server-Hostname | System | `SET_HOSTNAME`, `SERVER_HOSTNAME` |
| 40 | `timezone` | Zeitzone + NTP | System | `SET_TIMEZONE`, `TIMEZONE` |
| 45 | `tuning` | System-Tuning | System | `TUNING_SYSCTL`, `TUNING_SWAP`, `TUNING_JOURNALD` |
| 50 | `users` | Benutzerverwaltung | System | `ADMIN_USER`, `CREATE_BACKUP_USER`, `CREATE_SHARED_DIR` |
| 55 | `sftp-sudoers` | SFTP-Sudoers-Regel | System | `SFTP_SUDOERS`, `ADMIN_USER` |
| 60 | `ssh-hardening` | SSH-Härtung | System | `SSH_PORT`, `DISABLE_ROOT_LOGIN`, `SSH_ALLOWED_USERS` |
| 70 | `firewall` | Firewall | System | `FIREWALL_OPEN_WEB_PORTS`, `FIREWALL_EXTRA_PORTS`, … |
| 80 | `docker` | Docker + `daemon.json` | **Software** | `INSTALL_DOCKER` (Standard: an) |
| 81 | `docker-firewall` | Docker-Port-Audit | System | `FIREWALL_DOCKER_USER`, `FIREWALL_DOCKER_PORTS` |
| 82 | `zfs-arc` | ZFS ARC-Cache | **Software** | `INSTALL_ZFS_ARC` |
| 84 | `nodejs` | Node.js / npm | **Software** | `INSTALL_NODEJS`, `NODEJS_MAJOR` |
| 85 | `zot-mirrors` | Zot-Registry-Mirrors | **Software** | `ZOT_MIRRORS`, `ZOT_ENDPOINT`, `ZOT_API_KEY` |
| 86 | `netbird` | NetBird Mesh-VPN | **Software** | `INSTALL_NETBIRD`, `NETBIRD_MGMT_URL`, `NETBIRD_SETUP_KEY`, `NETBIRD_CONFIGURE` |
| 87 | `fail2ban` | Fail2Ban | **Software** | `INSTALL_FAIL2BAN` |
| 88 | `crowdsec` | CrowdSec + Bouncer | **Software** | `INSTALL_CROWDSEC` |
| 89 | `nginx` | NGINX | **Software** | `INSTALL_NGINX` |
| 90 | `node-exporter` | Prometheus Node Exporter | **Software** | `INSTALL_NODE_EXPORTER` |
| 91 | `monitoring-tools` | htop, iotop, nethogs, ncdu, tmux, git, zip | **Software** | `INSTALL_HTOP`, `INSTALL_NCUDU`, … |
| 92 | `komodo` | Komodo Periphery | **Software** | `INSTALL_KOMODO`, `KOMODO_PASSKEY` |
| 93 | `pangolin` | Pangolin SPK / Newt | **Software** | `INSTALL_PANGOLIN`, `PANGOLIN_SPK` |
| 94 | `git-ssh` | Git SSH-Keys (GitHub, Forgejo, Gitea) | **Software** | `INSTALL_GIT_SSH`, `GIT_SSH_SERVICES`, `GIT_KEY_COMMENT_DOMAIN` |
| 95 | `clamav` | ClamAV | **Software** | `INSTALL_CLAMAV` |
| 96 | `omnisight` | Omnisight Agent | **Software** | `INSTALL_OMNISIGHT`, `OMNISIGHT_URL`, `OMNISIGHT_TOKEN`, `OMNISIGHT_ROLE` |
| 97 | `maintenance` | Wartung + Cron | System | `MAINTENANCE_LOGROTATE`, `MAINTENANCE_DISK_MONITOR` |
| 98 | `root-disable` | Root deaktivieren | System | `DISABLE_ROOT_LOGIN` |
| 99 | `verify` | Netzwerk-/Docker-Verifikation | System | — |

Die Spalte **Art** entscheidet, was im Software-Auswahlmenü erscheint: nur die
Softwaremodule sind wählbar, die Systemmodule laufen immer mit.

`--list` zeigt die Liste immer aktuell an, `--status` prüft den Zustand.

### Was die Softwaremodule nach der Auswahl tun

Eine Auswahl im Menü bedeutet mehr als „Paket installieren" — die Module
fragen anschließend ihre Zugangsdaten ab:

| Modul | Was nach der Auswahl passiert |
|---|---|
| `netbird` | Fragt Management-URL und Setup-Key ab und verbindet den Agenten. Ohne Setup-Key geht nur die Installation — der Agent tritt dann nicht bei. `NETBIRD_CONFIGURE=false` überspringt die Verbindung ganz. |
| `nodejs` | Installiert die **aktuellste LTS** von Node.js — die Version wird zur Laufzeit ermittelt (nodejs.org/dist/index.json), nichts ist fest verdrahtet. Ist ein älteres Node installiert, fragt das Modul nach einem Update. `NODEJS_MAJOR=22` nagelt eine bestimmte Reihe fest. |
| `zot-mirrors` | Meldet sich an der Registry an und **prüft den Mirror mit einem echten Pull**. Schlägt der fehl, wird die Mirror-Konfiguration zurückgerollt — ein defekter Mirror blockiert sonst jeden weiteren Image-Pull auf dem Server. |
| `komodo`, `pangolin` | Fragen nach Onboarding-Key bzw. Site Provisioning Key. |
| `git-ssh` | Fragt den API-Token je Git-Dienst ab. Ohne Token bleibt der manuelle Weg. |
| `omnisight` | Prüft zuerst, ob das Installationsskript erreichbar ist, und fragt dann das Token ab. |

Optionale Secrets lassen sich mit **Enter überspringen** — die Abfrage fragt
sonst endlos nach.

### Wann läuft ein Modul?

Ein Modul mit eigenem `INSTALL_*`-Schalter (z. B. `INSTALL_DOCKER`) läuft, wenn
der Schalter gesetzt ist. Bei einer **Sammelauswahl** — Menüpunkt „Komplettes
Setup“, „alle“, oder die `MODULES`-Liste aus der Config — entscheidet der
Schalter: ein Modul ohne gesetzten Schalter wird übersprungen, nicht
aufgerufen.

Wer ein Modul **gesondert und namentlich** benennt, bypassst den Schalter:

```bash
sudo bash setup.sh --modules git-ssh        # läuft auch ohne INSTALL_GIT_SSH=true
```

Das gilt für `--modules` auf der Kommandozeile und für die Nummer in der
interaktiven Modulauswahl. Der Unterschied ist wichtig: beim Komplett-Setup
hat der Benutzer gerade kein einzelnes Modul ausgewählt — dort darf ein
Modul nicht laufen, das in der Konfiguration gar nicht aktiviert ist.

Eine fehlende Voraussetzung (z. B. Docker für Komodo) ist kein Fehler, sondern
heißt „nicht anwendbar“: Das Modul wird übersprungen und in der Zusammenfassung
als **ÜBERSPRUNGEN** gezählt, nicht als **FEHLER**.

### Status und Audit

`--status` beantwortet „was ist gerade eingerichtet?". `--audit` geht einen
Schritt weiter und vergleicht das mit dem, was die **Konfiguration** will:

```
$ sudo bash setup.sh --audit --config config/setup.conf

  hostname               Server-Hostname          ABWEICHUNG
                                                  ist:  aktuell: su-004
                                                  soll: Hostname su-007
  timezone               Zeitzone                 ABWEICHUNG
                                                  ist:  aktuell: Europe/Berlin
                                                  soll: Zeitzone Europe/Vienna
  firewall               Firewall                 nicht prüfbar: ufw aktiv
                                                  ufw ist nicht installiert
------------------------------------------------------------
  Im Zielzustand: 2 | Abweichungen: 2 | Nicht prüfbar: 1
```

Drei Zustände: `ok` (Ziel erreicht), `abweichung` (Ziel nicht erreicht) und
`info` (nicht bewertbar, z. B. weil das Paket auf dieser Distribution nicht
vorhanden ist). Der Exit-Code ist `1`, sobald mindestens eine Abweichung
gemeldet wird — damit lässt sich der Audit in eine Prüf-Pipeline einhängen.

Der Audit liest nur und verändert nichts. Er ist damit das Werkzeug für die
Frage „was ist auf diesem Server veraltet?" — etwa um einen mit `setupv3.sh`
eingerichteten Server auf `setupv4` umzuschätzen, ohne etwas anzufassen.

---

## Tests

```bash
sudo bash tests/run-tests.sh              # alles
sudo bash tests/run-tests.sh framework    # nur ein Bereich
```

Die Tests laufen in einer Kopie unter `/tmp` und fassen weder das Repository
noch `/opt/serversetup` an. Es gibt drei Bereiche:

| Bereich | Prüft |
|---------|-------|
| `framework` | Syntax, Zeilenenden, CLI, Config-Merge, Verlagerung |
| `modules` | Modulkonventionen, Metadaten, Ausführbarkeit, Statustabelle |
| `safety` | Dry-Run schreibt nichts, keine Secrets im Log, Idempotenz |

Bei jedem Push läuft die Suite in der CI (`.github/workflows/setup.yml`).

---

## Docker und die Firewall

Eine von Docker veröffentlichte Port-Weiterleitung läuft über die **FORWARD**-Kette,
nicht über INPUT. Die ufw-Regeln greifen für sie also nicht — Docker setzt eigene
Regeln, die vor der Forward-Policy ausgewertet werden.

Docker-Doku: *„By default, any remote host can connect to ports published to the
Docker host's external addresses."*

Das Modul `docker-firewall` vergleicht deshalb die veröffentlichten Ports mit
denen, die die Firewall freigibt, und meldet die Abweichungen. Mit
`FIREWALL_DOCKER_USER=true` setzt es passende Regeln in die `DOCKER-USER`-Kette.

> Die `DOCKER-USER`-Kette wirkt **nur beim iptables-Backend**. Läuft Docker mit
> nftables, braucht es eine eigene nftables-Tabelle mit einer `forward`-Kette
> und niedrigerer Priorität — das Modul weist in dem Fall mit einer Fehlermeldung
> darauf hin, statt wirkungslose Regeln zu schreiben.

### Die bessere Lösung: an die NetBird-IP binden

Die Firewall-Regeln zu verbiegen ist die Notlösung. Sauberer ist es, den
Container von vornherein nur an eine interne Adresse zu binden:

```yaml
# ports: "8000:8000"          -> 0.0.0.0 und ::  -> aus dem Internet erreichbar
ports:
  - "10.0.0.1:8000:8000"       # nur auf der NetBird-IP -> nur im Mesh erreichbar
```

Dann greift die Firewall für diesen Port gar nicht erst, weil der Port aus dem
Internet gar nicht erreichbar ist. Das Audit-Modul unterscheidet deshalb
zwischen zwei Sorten und meldet nur die offenen als Abweichung:

```
Von Docker auf ALLEN Adressen veröffentlicht (aus dem Internet erreichbar):
     8120/tcp
An eine bestimmte Adresse gebunden (nur im Mesh erreichbar, unkritisch):
     10.0.0.1:8000/tcp
```

Ausnahme: Dienste, die wirklich aus dem Internet erreichbar sein müssen —
etwa der Pangolin-Newt für deine öffentlichen Domains — bleiben auf allen
Adressen. Die schützt dann die Anwendung selbst (TLS, Authentifizierung).

---

## VPN-First: erst das Mesh, dann die Bindung

Der sicherste Weg, einen frisch aufgesetzten Server zu betreiben, ist die
Reihenfolge **erst das Mesh, dann die Bindung**. Das Setup richtet zuerst
Tailscale oder NetBird ein, prüft, dass der Tunnel wirklich steht, und
bindet **danach** den SSH-Server auf die Mesh-IP. Damit ist der Server von
Beginn an nicht öffentlich erreichbar.

Zwei Module arbeiten zusammen:

| Modul | Aufgabe |
|---|---|
| `mesh-vpn` (65) | Installiert NetBird/Tailscale, verbindet, **prüft** den Tunnel |
| `mesh-bind` (66) | Bindet `sshd` per `ListenAddress` auf die Mesh-IP |

### Der Weg

```bash
# Kurzform: setzt MESH_VPN und MESH_BIND=true
sudo bash setup.sh --mesh netbird
sudo bash setup.sh --mesh tailscale

# Ausführlich über die Config
sudo bash setup.sh --config config/setup.conf
```

In der Config:

```bash
MESH_VPN="netbird"       # "netbird", "tailscale" oder leer (kein Profil)
MESH_BIND=true           # SSH danach nur noch auf der Mesh-IP
MESH_ROLLBACK_SECONDS=600
MESH_VPN_HOST=""         # Management-Server für die Erreichbarkeitsprüfung
```

### Die Schutzmechanismen

**Guard vor der Bindung.** `mesh-vpn` bricht mit Exit 2 ab, wenn der Tunnel
nicht steht — die Interface-IP fehlt, die Management-Verbindung meldet nicht
`Connected`, oder der Ping durch den Tunnel geht nicht durch. In dem Fall
läuft `mesh-bind` gar nicht erst, und **der Server bleibt auf allen
Interfaces erreichbar**. Ein fehlgeschlagener Mesh-Aufbau macht den Server
also nicht unerreichbar — er lässt ihn erreichbar.

**Rollback-Timer.** Vor der Bindung startet das Setup einen systemd-Timer
(`setupv4-mesh-rollback`), der nach `MESH_ROLLBACK_SECONDS` (Standard 600
Sekunden) prüft, ob die Mesh-IP noch steht. Wenn nicht — etwa weil der
Mesh-Agent abgestürzt ist — nimmt der Timer die Bindung selbständig zurück
und der Server ist wieder über alle Interfaces erreichbar. Das Skript dazu
liegt unter `/var/backups/serversetup/mesh-rollback/rollback.sh`. Wer die
Umstellung bestätigt hat, deaktiviert den Timer:

```bash
sudo systemctl stop setupv4-mesh-rollback.timer
```

**Firewall.** Die SSH-Regel wird zusätzlich auf das Mesh-Netz eingeschränkt:
`10.0.0.0/8` für NetBird, `100.64.0.0/10` für Tailscale.

### Secrets

Tailscale-Auth-Key und NetBird-Setup-Key sind Secrets. Sie gehören **nicht**
in die Config-Datei, sondern in die Umgebung oder über `--set`:

```bash
TAILSCALE_AUTH_KEY=... sudo -E bash setup.sh --mesh tailscale
NETBIRD_SETUP_KEY=... NETBIRD_MGMT_URL=https://... sudo -E bash setup.sh --mesh netbird
```

---

## Ein Modul schreiben

Jede Datei in `modules/` definiert Metadaten und Funktionen — beim Laden darf
kein Code ausgeführt werden:

```bash
MODULE_ID="firewall"
MODULE_NAME="Firewall"
MODULE_DESC="UFW/firewalld konfigurieren"
MODULE_ORDER=70
MODULE_REQUIRED_KEYS=(SSH_PORT)
MODULE_TAGS=("sicherheit")

module_main() {
    info "Firewall wird eingerichtet..."
    return 0
}

module_status() {
    echo "aktiv"
}
```

**Rückgabewerte von `module_main()`:**

| Wert | Bedeutung |
|------|-----------|
| `0` | Erfolgreich |
| `1` | Nicht anwendbar — wird als „Übersprungen" protokolliert |
| `2` | Echter Fehler — die übrigen Module laufen weiter, am Ende Exit-Code 1 |

**Verfügbare Helfer** aus `lib/core.sh`:
`info`, `success`, `warning`, `error`, `skip`, `debug`, `fatal`, `ask_yes_no`,
`ask_value`, `ask_secret`, `confirm`, `mask_secret`, `validate_hostname`,
`validate_username`, `validate_port`, `validate_cidr`, `validate_tags`,
`validate_passkey`, `create_backup`

Aus `lib/os.sh`:
`detect_os`, `install_package`, `is_package_installed`, `manage_service`,
`run_cmd`, `run_eval`

`run_cmd` und `run_eval` respektieren `--dry-run` — für eigene Befehle immer
die beiden nehmen, dann funktioniert der Trockenlauf automatisch.

Funktionsnamen brauchen ein Modul-Präfix (`fw_`, `zot_`, …), weil alle Module
in dieselbe Shell geladen werden.

---

## Sicherheit

- Secrets werden verdeckt abgefragt und nie im Klartext protokolliert
- Das Logfile hat Modus 600 und rotiert bei `LOG_MAX_KB` (Standard 2 MB)
- Config-Werte werden vor der Ausführung validiert (Hostname, Port, Benutzername, Zeitzone, Ports)
- Benutzernamen werden vor dem Schreiben in `/etc/sudoers.d` geprüft (Sudoers-Injection)
- Jede erzeugte Sudoers-Datei wird mit `visudo -c` geprüft und bei Fehlern zurückgerollt
- Änderungen an Systemdateien werden vorher mit `create_backup` gesichert
- Das System startet keine Module, wenn die Konfiguration fehlerhaft ist
- Ungültige Modulnamen führen zu einem Abbruch, nie zu einem stillen Ausweichen
- Ohne Terminal bricht der Lauf ab, statt auf eine Eingabe zu warten
- `--dry-run` verändert nichts — auch nicht die `docker daemon.json`

---

## Verhältnis zu setupv3.sh

| | setupv3.sh | setupv4 |
|---|---|---|
| Struktur | eine Datei, ~4.700 Zeilen | Hauptscript + Bibliotheken + Module |
| Konfiguration | nur interaktiv | interaktiv **oder** per Config-Datei |
| Wiederholbar | eher einmalig | idempotent getestet, für mehrere Server |
| Trockenlauf | nein | `--dry-run` für alles |
| Ablageort | neben dem Aufrufordner | fest `/opt/serversetup` |
| Tests | keine | Testsuite + CI |
| Erweiterung | große Datei anfassen | neue Datei in `modules/` |

Neue Funktionen gehen in v4. `setupv3.sh` bleibt als Referenz und Rückfallebene
bestehen, wird aber nicht mehr erweitert.