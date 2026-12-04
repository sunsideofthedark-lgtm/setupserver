#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
setupv4 - Web-Oberflaeche fuer das Server-Setup.

Startet einen lokalen Webserver, der die Modulliste und die Schalter aus der
Shell-Konfiguration liest (siehe config-json.sh) und das Setup mit den
gewaehlten Schaltern startet. Die Ausgabe wird live in die Oberflaeche
gestreamt.

SICHERHEIT
    Der Server fuehrt das Setup als root aus. Er lauscht deshalb
    ausschliesslich auf einer lokalen Adresse (127.0.0.1 oder eine Adresse aus
    einem privaten Netz wie der NetBird-IP) und verlangt ein Zugriffstoken,
    das beim Start ausgegeben wird. Eine Bindung an 0.0.0.0 oder eine
    oeffentliche Adresse wird verweigert.

Aufruf:
    sudo python3 server.py [--bind 127.0.0.1] [--port 8443] [--setup-home PFAD]
"""

import argparse
import html
import http.server
import json
import os
import queue
import secrets
import subprocess
import sys
import threading
import time
import urllib.parse

SELF_DIR = os.path.dirname(os.path.abspath(__file__))
SETUP_HOME = os.environ.get("SETUP_HOME", os.path.dirname(SELF_DIR))
CONFIG_JSON = os.path.join(SELF_DIR, "config-json.sh")
SETUP_SH = os.path.join(SETUP_HOME, "setup.sh")

TOKEN = secrets.token_urlsafe(24)

# Laufender Setup-Prozess und seine Ausgabe.
RUN_LOCK = threading.Lock()
RUN_PROC = None
RUN_QUEUE = queue.Queue()
RUN_STATE = {"running": False, "exit": None, "started": None, "log": []}


def is_private_address(addr):
    """Nur lokale und private Adressen zulassen."""
    if addr in ("127.0.0.1", "::1", "localhost"):
        return True
    if addr.startswith("10."):
        return True
    if addr.startswith("192.168."):
        return True
    if addr.startswith("127."):
        return True
    if addr.startswith("169.254."):
        return True
    # 172.16.0.0 - 172.31.255.255
    parts = addr.split(".")
    if len(parts) == 4 and parts[0] == "172":
        try:
            second = int(parts[1])
            if 16 <= second <= 31:
                return True
        except ValueError:
            pass
    # IPv6 Unique Local Addresses (fd00::/8)
    if addr.lower().startswith("fd") or addr.lower().startswith("fc"):
        return True
    return False


def read_config():
    """Laedt die Konfiguration ueber das Shell-Skript."""
    env = dict(os.environ)
    env["SETUP_HOME"] = SETUP_HOME
    try:
        out = subprocess.run(
            ["bash", CONFIG_JSON],
            capture_output=True, text=True, timeout=60, env=env,
        )
    except Exception as exc:  # noqa: BLE001
        return {"error": "config-json.sh konnte nicht ausgefuehrt werden: %s" % exc}
    if out.returncode != 0:
        return {"error": "config-json.sh endete mit %d: %s" % (out.returncode, out.stderr.strip())}
    try:
        return json.loads(out.stdout)
    except json.JSONDecodeError as exc:
        return {"error": "Antwort von config-json.sh ist kein gueltiges JSON: %s" % exc}


def known_switch_keys():
    """Die Schluessel, die im Setup wirklich boolesche Schalter sind.

    config-json.sh trennt die echten Schalter bereits von den Text- und
    Zahlenschluesseln. Diese Liste ist die zweite, unabhaengige Sperre im
    Server: ein Schalter, der dort nicht steht, wird gar nicht erst in die
    Argumentliste uebernommen.
    """
    config = read_config()
    if "error" in config:
        return set()
    return set((config.get("switches") or {}).keys())


def start_run(payload):
    """Startet das Setup mit den gewaehlten Schaltern."""
    global RUN_PROC

    with RUN_LOCK:
        if RUN_STATE["running"]:
            return {"error": "Es laeuft bereits ein Lauf."}

        switches = payload.get("switches", {}) or {}
        values = payload.get("values", {}) or {}
        secrets_map = payload.get("secrets", {}) or {}
        dry_run = bool(payload.get("dry_run"))

        # Nur echte Schalter duerfen als "--set NAME=true/false" auf die
        # Argumentliste. Sonst wuerde ein Textschalter (ZOT_ENDPOINT,
        # GIT_SSH_SERVICES, MESH_VPN ...) mit "false" ueberschrieben - und
        # ein Geheimnis laege als Klartext in /proc/<pid>/cmdline.
        allowed = known_switch_keys()
        rejected = [k for k in switches if allowed and k not in allowed]

        args = ["bash", SETUP_SH, "--non-interactive", "--no-tui", "--no-relocate"]
        if dry_run:
            args.append("--dry-run")
        for key, value in sorted(switches.items()):
            if allowed and key not in allowed:
                continue
            args += ["--set", "%s=%s" % (key, "true" if value else "false")]
        for key, value in sorted(values.items()):
            if value is None or value == "":
                continue
            args += ["--set", "%s=%s" % (key, value)]

        env = dict(os.environ)
        env["SETUP_HOME"] = SETUP_HOME
        # Geheimnisse gehoeren in die Umgebung des Kindprozesses, nicht in
        # die Argumentliste - dort waeren sie fuer jeden lokalen Benutzer
        # ueber /proc/<pid>/cmdline lesbar.
        for key, value in secrets_map.items():
            if value:
                env[key] = str(value)

        try:
            proc = subprocess.Popen(
                args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, bufsize=1, env=env, cwd=SETUP_HOME,
            )
        except Exception as exc:  # noqa: BLE001
            return {"error": "Das Setup konnte nicht gestartet werden: %s" % exc}

        RUN_PROC = proc
        RUN_STATE["running"] = True
        RUN_STATE["exit"] = None
        RUN_STATE["started"] = time.time()
        RUN_STATE["log"] = []

        # Ausgabe des Prozesses in die Queue und das Log schreiben.
        def reader():
            try:
                for line in proc.stdout:
                    line = line.rstrip("\n")
                    RUN_QUEUE.put(line)
                    RUN_STATE["log"].append(line)
            except Exception:  # noqa: BLE001
                pass
            finally:
                try:
                    proc.wait(timeout=5)
                except Exception:  # noqa: BLE001
                    pass
                RUN_STATE["running"] = False
                RUN_STATE["exit"] = proc.returncode
                RUN_QUEUE.put(None)

        threading.Thread(target=reader, daemon=True).start()

    return {"ok": True, "args": [a for a in args if not a.startswith("--set")],
            "rejected": rejected}


def stop_run():
    """Bricht einen laufenden Setup-Prozess ab."""
    global RUN_PROC
    with RUN_LOCK:
        if RUN_PROC is None or not RUN_STATE["running"]:
            return {"error": "Es laeuft kein Lauf."}
        try:
            RUN_PROC.terminate()
        except Exception as exc:  # noqa: BLE001
            return {"error": "Abbruch fehlgeschlagen: %s" % exc}
    return {"ok": True}


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "setupv4-gui/1.0"

    def log_message(self, fmt, *args):  # noqa: A003
        # Keine Ausgabe pro Anfrage - der Server laeuft im Vordergrund des
        # Setups und soll dessen Ausgabe nicht ueberlagern.
        pass

    def _send(self, code, body, content_type="application/json; charset=utf-8", extra=None):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj, ensure_ascii=False))

    def _authorized(self, query):
        token = (query.get("token") or [""])[0]
        if not token:
            token = self.headers.get("X-Setup-Token", "")
        return secrets.compare_digest(token, TOKEN)

    def _page(self):
        try:
            with open(os.path.join(SELF_DIR, "index.html"), encoding="utf-8") as fh:
                return fh.read()
        except OSError as exc:
            return "<h1>index.html fehlt</h1><p>%s</p>" % html.escape(str(exc))

    def do_GET(self):  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        query = urllib.parse.parse_qs(parsed.query)

        if path in ("/", "/index.html"):
            self._send(200, self._page(), "text/html; charset=utf-8")
            return

        if not self._authorized(query):
            self._json(403, {"error": "Zugriff verweigert - Token fehlt oder ist falsch."})
            return

        if path == "/api/config":
            self._json(200, read_config())
            return

        if path == "/api/state":
            self._json(200, {
                "running": RUN_STATE["running"],
                "exit": RUN_STATE["exit"],
                "lines": len(RUN_STATE["log"]),
            })
            return

        if path == "/api/stream":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "keep-alive")
            self.end_headers()

            sent = 0
            try:
                while True:
                    log = RUN_STATE["log"]
                    while sent < len(log):
                        line = log[sent]
                        sent += 1
                        self.wfile.write(("data: %s\n\n" % line).encode("utf-8"))
                        self.wfile.flush()
                    if not RUN_STATE["running"] and sent >= len(RUN_STATE["log"]):
                        self.wfile.write(("event: done\ndata: %s\n\n" % json.dumps(
                            {"exit": RUN_STATE["exit"]})).encode("utf-8"))
                        self.wfile.flush()
                        break
                    time.sleep(0.25)
            except (BrokenPipeError, ConnectionResetError):
                return
            return

        self._json(404, {"error": "Unbekannter Pfad: %s" % path})

    def do_POST(self):  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        query = urllib.parse.parse_qs(parsed.query)

        if not self._authorized(query):
            self._json(403, {"error": "Zugriff verweigert - Token fehlt oder ist falsch."})
            return

        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            payload = json.loads(raw.decode("utf-8") or "{}")
        except json.JSONDecodeError:
            self._json(400, {"error": "Anfrage ist kein gueltiges JSON."})
            return

        if path == "/api/start":
            self._json(200, start_run(payload))
            return

        if path == "/api/stop":
            self._json(200, stop_run())
            return

        self._json(404, {"error": "Unbekannter Pfad: %s" % path})


def main():
    global SETUP_HOME

    parser = argparse.ArgumentParser(description="setupv4 Web-Oberflaeche")
    parser.add_argument("--bind", default="127.0.0.1",
                        help="Adresse, auf der der Server lauscht (Standard 127.0.0.1)")
    parser.add_argument("--port", type=int, default=8443,
                        help="Port (Standard 8443)")
    parser.add_argument("--setup-home", default=SETUP_HOME,
                        help="Verzeichnis des Setups (Standard: das Elternverzeichnis)")
    args = parser.parse_args()

    SETUP_HOME = os.path.abspath(args.setup_home)
    if not os.path.isfile(os.path.join(SETUP_HOME, "setup.sh")):
        print("FEHLER: %s enthaelt keine setup.sh" % SETUP_HOME, file=sys.stderr)
        return 1
    if not os.path.isfile(CONFIG_JSON):
        print("FEHLER: %s fehlt" % CONFIG_JSON, file=sys.stderr)
        return 1

    if not is_private_address(args.bind):
        print("FEHLER: Der Server laeuft das Setup als root und darf nur auf einer "
              "lokalen oder privaten Adresse lauschen.", file=sys.stderr)
        print("       '%s' ist keine private Adresse." % args.bind, file=sys.stderr)
        print("       Beispiele: 127.0.0.1 (nur dieser Server) oder die "
              "NetBird-IP (nur im Mesh).", file=sys.stderr)
        return 2

    if os.geteuid() != 0:
        print("WARNUNG: Der Server laeuft nicht als root - das Setup wird "
              "abbrechen.", file=sys.stderr)

    server = http.server.ThreadingHTTPServer((args.bind, args.port), Handler)
    url = "http://%s:%d/?token=%s" % (args.bind, args.port, TOKEN)

    # Ungepuffert ausgeben: der Server laeuft im Vordergrund, und wer ihn
    # startet, braucht das Token sofort - nicht erst, wenn der Puffer voll ist.
    print("")
    print("  setupv4 - Web-Oberflaeche")
    print("  " + "-" * 56)
    print("  Adresse:  %s" % url)
    print("  Bindung:  %s:%d" % (args.bind, args.port))
    print("  Setup:    %s" % SETUP_HOME)
    print("")
    if args.bind in ("127.0.0.1", "::1", "localhost"):
        print("  Nur von diesem Server erreichbar. Fuer den Zugriff von")
        print("  aussen einen SSH-Tunnel benutzen:")
        print("      ssh -L %d:127.0.0.1:%d <benutzer>@<server>" % (args.port, args.port))
        print("")
    print("  Beenden mit Strg+C")
    print("")
    sys.stdout.flush()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n  Beendet.")
        stop_run()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
