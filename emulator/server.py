#!/usr/bin/env python3
"""gPlug-Emulator (vereinfacht) für den Workshop: ersetzt den gPlug, bis das eigene
Gerät läuft. Ein Python-Webserver spielt die Tasmota-WebUI nach, die Berry-App läuft in
einem Berry-Prozess (runner.be) mit nachgebildeter Tasmota-API (mock/emu.be).

Grundlage: gPlug-Emulator von Michael Bieri,
https://github.com/proBieri/glue-workshop-smart-energy (MIT, siehe LICENSE).
Vereinfacht: kein build.sh/.tapp, keine Tests. Dafür wie auf dem Gerät: Dateien per
/ufsu hochladen, /autoexec.be beim Start ausführen, BrRestart, Konsole über /cs.

  http://localhost:8080/       Tasmota-Hauptseite (wie auf dem gPlug)
  http://localhost:8080/emu    Bedienfeld: Uhr, Zeitraffer, Zähler, Konsole, Dateien
  http://localhost:8080/ufsd   Dateisystem verwalten (Upload)
  Bedienfeld «Auf gPlug übertragen»: App aus dem Emulator auf den echten gPlug laden (geraet.py)
  http://localhost:8080/cm?cmnd=Status%2010     Befehle wie auf dem Gerät

Wie ein gPlug am Smart Meter, der schon zwei Tage läuft: Bei jedem Start der App (Upload,
BrRestart, Neustart) spielt der Emulator die letzten zwei Tage im Zeitraffer vor (Vorlauf), damit
Chart und Vortage gefüllt sind. Der Zähler (read_sensors) und die BKW-Preise sind simuliert; jede
BKW-Antwort bekommt ein Mittagstief < 0 von 12 bis 15 Uhr (Testfall Schritt 2, abschaltbar).
Die App selbst enthält keinen Simulator und läuft unverändert auf dem gPlug.

Umgebungsvariablen:
  BKW_MODE   auto | live | fixture | error (Standard: auto)
  BKW_DIP    1 | 0  Mittagstief < 0 in BKW-Antworten (Standard: 1)
  VORLAUF    Tage Vorlauf beim Start der App (Standard: 2, 0 = aus)
  EMU_FS     Dateisystem des Emulators (Standard: emulator/fs)
  PORT       Standard: 8080
"""

import calendar
import shutil
import zipfile
import collections
import email.parser
import email.policy
import html
import json
import os
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from geraet import Fehler, Geraet       # App aus dem Emulator auf einen echten gPlug übertragen

HERE = os.path.dirname(os.path.abspath(__file__))
os.chdir(HERE)

FS = os.path.abspath(os.environ.get("EMU_FS") or "fs")
APP = os.path.join(FS, "autoexec.be")
DATA = os.path.abspath(os.environ.get("EMU_DATA") or "data")   # Einstellungen des Emulators (nicht Gerät)
PORT = int(os.environ.get("PORT", "8080"))
WEB = "web"
MAX_UPLOAD = 256 * 1024             # grösser passt auch auf dem gPlug kaum
VORLAUF = int(os.environ.get("VORLAUF", "2"))


def mez_offset(utc):
    """Sekunden MEZ/MESZ zu UTC (gleiche Regel wie der Emulator, Tasmota Timezone 99)."""
    y = time.gmtime(utc).tm_year
    def last_sunday(m):
        d = max(w[6] for w in calendar.monthcalendar(y, m))
        return calendar.timegm((y, m, d, 1, 0, 0))
    return 7200 if last_sunday(3) <= utc < last_sunday(10) else 3600


def vorlauf_start(utc, tage):
    """UTC der lokalen Mitternacht vor `tage` Tagen."""
    loc = utc + mez_offset(utc)
    t = loc - loc % 86400 - tage * 86400
    return t - mez_offset(t - 3600)


class Log:
    def __init__(self):
        self.lines = collections.deque(maxlen=3000)
        self.seq = 0
        self.lock = threading.Lock()

    def add(self, text):
        with self.lock:
            for line in str(text).rstrip("\n").split("\n"):
                self.seq += 1
                self.lines.append((self.seq, line))
        print(text, flush=True)

    def since(self, seq):
        with self.lock:
            return [{"n": n, "t": t} for n, t in self.lines if n > seq]


log = Log()


class Berry:
    """Ein Berry-Prozess mit der App; Anfragen laufen strikt nacheinander."""

    def __init__(self):
        self.proc = None
        self.lock = threading.RLock()
        self.fetch_mode = os.environ.get("BKW_MODE", "auto")
        self.dip = os.environ.get("BKW_DIP", "1") != "0"
        self.speed = 1
        self.utc = int(time.time())
        self.load_ok = False
        self.berry_mode = None
        self.gen = 0          # zählt App-Starts; die Tasmota-Seite lädt sich bei Änderung neu

    def start(self, utc=None, meter=None):
        self.stop()
        os.makedirs(FS, exist_ok=True)
        if utc is not None:
            self.utc = utc
        ziel = self.utc
        tapps = self._tapps_entpacken()
        # Vorlauf: App ab Mitternacht (MEZ) vor VORLAUF Tagen starten, dann bis jetzt vorspulen
        t0 = vorlauf_start(ziel, VORLAUF) if VORLAUF > 0 and (os.path.isfile(APP) or tapps) else ziel
        cmd = ["stdbuf", "-oL", "berry", "-m", "mock", "runner.be", "mock", APP, FS, str(t0), json.dumps(tapps)]
        log.add(f"EMU: Starte Berry (/autoexec.be, Uhr {time.strftime('%Y-%m-%d %H:%M', time.gmtime(t0))} UTC)")
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, text=True, bufsize=1)
        self.berry_mode = None
        self.gen += 1
        ready = self._read_reply()
        self.load_ok = bool(ready and ready.get("load_ok"))
        if meter:
            self.request({"op": "meter", "ei_wh": meter["ei_wh"], "eo_wh": meter["eo_wh"],
                          "enabled": meter["enabled"], "pv_peak": meter["pv_peak"]})
        if t0 < ziel and self.load_ok:
            # Vergangenheit: BKW-Fixture (die echte API kennt nur heute/morgen)
            self.request({"op": "config", "fetch_mode": "fixture", "fallback": False, "dip": self.dip})
            self.berry_mode = None
            log.add(f"EMU: Vorlauf {VORLAUF} Tage bis jetzt (Zähler und Preise simuliert) …")
            t = time.time()
            self.request({"op": "tick", "ms": (ziel - t0) * 1000})
            log.add(f"EMU: Vorlauf fertig ({time.time() - t:.1f} s)")
        elif t0 < ziel:
            self.request({"op": "tick", "ms": (ziel - t0) * 1000})
        self.utc = ziel
        self.sync_fetch_mode()

    def _tapps_entpacken(self):
        """/*.tapp wie Tasmota laden: Inhalt nach DATA/tapp/<name>/ entpacken (Archiv bleibt im FS)."""
        out = {}
        basis = os.path.join(DATA, "tapp")
        shutil.rmtree(basis, ignore_errors=True)
        for f in sorted(os.listdir(FS)) if os.path.isdir(FS) else []:
            if not f.endswith(".tapp"):
                continue
            ziel = os.path.join(basis, f)
            try:
                with zipfile.ZipFile(os.path.join(FS, f)) as z:
                    for m in z.infolist():
                        if m.compress_type != zipfile.ZIP_STORED:
                            raise ValueError(f"{m.filename} komprimiert (Tasmota liest nur ZIP ohne Kompression)")
                        name = os.path.basename(m.filename)
                        if name and name == m.filename:
                            os.makedirs(ziel, exist_ok=True)
                            with open(os.path.join(ziel, name), "wb") as o:
                                o.write(z.read(m))
                if os.path.isfile(os.path.join(ziel, "autoexec.be")):
                    out[f] = ziel
                else:
                    log.add(f"EMU: /{f} ohne autoexec.be, wird nicht geladen")
            except (zipfile.BadZipFile, ValueError, OSError) as e:
                log.add(f"EMU: /{f} nicht lesbar: {e}")
        return out

    def stop(self):
        if self.proc and self.proc.poll() is None:
            try:
                self.proc.stdin.write('{"op":"quit"}\n')
                self.proc.stdin.flush()
                self.proc.wait(timeout=2)
            except Exception:
                self.proc.kill()
        self.proc = None

    def _read_reply(self):
        while True:
            line = self.proc.stdout.readline()
            if line == "":
                log.add("EMU: Berry-Prozess beendet (Absturz?) — im Bedienfeld 'Neustart'")
                return None
            line = line.rstrip("\n")
            if line.startswith("\x01"):
                return json.loads(line[1:])
            if line.startswith("\x02FETCH "):
                self._fetch(json.loads(line[7:]))
                continue
            # Traceback-Zeilen aus dem Emulator selbst sind für die App nur Rauschen
            s = line.strip()
            if s.startswith("<native>") or s.startswith("mock/") or s.startswith("runner.be"):
                continue
            log.add(line.replace(FS + "/", "/"))

    def _fetch(self, req):
        reply = {"code": -1}
        try:
            r = urllib.request.Request(req["url"], method=req.get("method", "GET"),
                                       data=(req.get("payload") or "").encode() or None,
                                       headers=req.get("headers") or {})
            with urllib.request.urlopen(r, timeout=15) as resp:
                body = resp.read()
                reply["code"] = resp.status
        except urllib.error.HTTPError as e:
            body = e.read()
            reply["code"] = e.code
        except Exception as e:
            log.add(f"EMU: Abruf fehlgeschlagen: {e}")
            body = b""
        fd, path = tempfile.mkstemp(prefix="fetch_")
        with os.fdopen(fd, "wb") as f:
            f.write(body)
        reply["file"] = path
        self.proc.stdin.write(json.dumps(reply) + "\n")
        self.proc.stdin.flush()

    def request(self, obj):
        with self.lock:
            if not self.proc or self.proc.poll() is not None:
                return {"error": "Berry läuft nicht"}
            try:
                self.proc.stdin.write(json.dumps(obj) + "\n")
                self.proc.stdin.flush()
            except BrokenPipeError:
                return {"error": "Berry läuft nicht"}
            r = self._read_reply()
            if r is None:
                return {"error": "Berry-Prozess beendet"}
            if "utc" in r and obj.get("op") == "tick":
                self.utc = r["utc"]
            return r

    def sync_fetch_mode(self, jump=False):
        mode = self.fetch_mode
        if mode == "auto":
            live = abs(self.utc - time.time()) < 120 and self.speed == 1 and not jump
            mode = "proxy" if live else "fixture"
        elif mode == "live":
            mode = "proxy"
        fallback = self.fetch_mode == "auto"
        if (mode, fallback, self.dip) != self.berry_mode:
            self.request({"op": "config", "fetch_mode": mode, "fallback": fallback, "dip": self.dip})
            self.berry_mode = (mode, fallback, self.dip)
            log.add(f"EMU: BKW-API-Modus: {mode}" + (", Mittagstief < 0" if self.dip else ""))

    def advance(self, ms):
        self.sync_fetch_mode(jump=ms > 5000)
        return self.request({"op": "tick", "ms": int(ms)})

    def restart(self, reset=False, grund="Neustart"):
        with self.lock:
            st = self.request({"op": "state"})
            meter = st.get("meter") if isinstance(st, dict) else None
            if not reset:
                self.request({"op": "restart"})
            utc = self.utc
            if reset:
                for f in os.listdir(FS) if os.path.isdir(FS) else []:
                    p = os.path.join(FS, f)
                    if os.path.isfile(p):
                        os.remove(p)
                utc = int(time.time())
                self.speed = 1
                meter = None
                log.add("EMU: Dateisystem geleert, Uhr auf Echtzeit")
            log.add(f"EMU: {grund}")
            self.start(utc, meter)


berry = Berry()
geraet = Geraet(FS, os.path.join(DATA, "geraet.json"), log)


def clock():
    last = time.time()
    while True:
        time.sleep(1)
        now = time.time()
        dt = now - last
        last = now
        if berry.speed > 0 and berry.proc:
            berry.advance(dt * 1000 * berry.speed)


def safe_name(name):
    """Dateiname ohne Pfad; None, wenn unbrauchbar."""
    name = os.path.basename(str(name or "").replace("\\", "/")).strip()
    if not name or name.startswith(".") or "#" in name:
        return None
    return name


def file_list():
    out = []
    if os.path.isdir(FS):
        for f in sorted(os.listdir(FS)):
            p = os.path.join(FS, f)
            if os.path.isfile(p) and not f.startswith("."):
                out.append({"name": f, "size": os.path.getsize(p)})
    return out


# Tasmota-Hauptseite (vereinfacht, gleiche Mechanik: #l1 wird per /?m=1 ersetzt)
STYLE = """<style>
div,fieldset,input,select{padding:5px;font-size:1em}p{margin:.5em 0}
body{text-align:center;font-family:verdana,sans-serif;background:#252525;color:#eaeaea}
td{padding:0}th{text-align:left;font-weight:normal}
button{border:0;border-radius:.3rem;background:#1fa3ec;color:#faffff;line-height:2.4rem;font-size:1.2rem;width:100%;cursor:pointer}
button:hover{background:#0e70a4}a{color:#1fa3ec;text-decoration:none}
input{background:#dddddd;color:#000000}
</style>"""

MAIN = """<!DOCTYPE html><html lang="de"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>gPlug - Hauptmenü</title>
<script>
var x=null,lt,to,tp,pc='';var sn=0,id=0,ft,ltm=2345;
function eb(s){return document.getElementById(s);}
function la(p){a=p||'';clearTimeout(ft);clearTimeout(lt);if(x!=null){x.abort()}x=new XMLHttpRequest();
x.onreadystatechange=()=>{if(x.readyState==4&&x.status==200){var s=x.responseText.replace(/{t}/g,"<table style='width:100%'>")
.replace(/{s}/g,"<tr><th>").replace(/{m}/g,"</th><td style='width:20px;white-space:nowrap'>").replace(/{e}/g,"</td></tr>");
eb('l1').innerHTML=s;clearTimeout(ft);clearTimeout(lt);lt=setTimeout(la,ltm);}};
x.open('GET','.?m=1'+a,true);x.send();ft=setTimeout(la,2e4);}
window.onload=function(){la();emu();};
/* Nur im Emulator: Seite neu laden, wenn die App neu gestartet wurde (Upload, BrRestart).
   Auf dem Gerät gibt es das nicht: dort lädt man die Seite selbst neu. */
var eg=%GEN%;
function emu(){fetch('/emu/api/gen').then(function(r){return r.json();}).then(function(s){
  if(s.gen!==eg){location.reload();return;}
}).catch(function(){}).then(function(){setTimeout(emu,2000);});}
</script>
%STYLE%</head><body>
<div style='text-align:left;display:inline-block;color:#eaeaea;min-width:340px;max-width:420px'>
<div style='text-align:center;color:#eaeaea'><noscript>JavaScript aktivieren<br></noscript>
<h3>gPlug Emulator</h3><h2>gPlug</h2></div>
<div style='padding:0' id='l1' name='l1'></div><div></div>
%MAIN%
<p></p><form action='/ufsd' method='get' target='_top'><button>Dateisystem verwalten</button></form>
<p></p><form action='/emu' method='get' target='_top'><button>Emulator-Bedienfeld (Konsole)</button></form>
<div style='text-align:right;font-size:11px'><hr><a href='https://tasmota.github.io' target='_blank' style='color:#aaa'>Tasmota 15.3.0 (Emulator)</a></div>
</div></body></html>"""

UFSD = """<!DOCTYPE html><html lang="de"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>gPlug - Dateisystem verwalten</title>%STYLE%</head><body>
<div style='text-align:left;display:inline-block;color:#eaeaea;min-width:340px;max-width:420px'>
<div style='text-align:center'><h3>gPlug Emulator</h3><h2>Dateisystem verwalten</h2></div>
<fieldset><legend><b>&nbsp;Datei hochladen&nbsp;</b></legend>
<form method='post' action='/ufsu' enctype='multipart/form-data'>
<input type='file' name='ufsu'><br><br><button type='submit'>Start Upload</button></form></fieldset>
<p>%MSG%</p>
<table style='width:100%'>%FILES%</table>
<p></p><form action='/' method='get'><button>Hauptmenü</button></form>
</div></body></html>"""


class Handler(BaseHTTPRequestHandler):
    server_version = "gPlugEmu/1.0"

    def log_message(self, fmt, *args):
        pass

    def send(self, code, body, mime="text/html; charset=utf-8", headers=None):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def json(self, obj, code=200):
        self.send(code, json.dumps(obj), "application/json")

    def raw_body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def ufsd(self, msg=""):
        rows = "".join(
            f"<tr><td><a href='/emu/fs/{urllib.parse.quote(f['name'])}' target='_blank'>/{html.escape(f['name'])}</a>"
            f"</td><td style='text-align:right'>{f['size']}</td></tr>" for f in file_list()) or "<tr><td>leer</td></tr>"
        return self.send(200, UFSD.replace("%STYLE%", STYLE).replace("%FILES%", rows).replace("%MSG%", msg))

    def run_cmd(self, line):
        """Befehl wie /cm?cmnd=… ausführen; Neustart-Befehle startet der Server selbst."""
        word = line.strip().split(" ")[0].lower()
        if word == "brrestart":
            berry.restart(grund="BrRestart — /autoexec.be wird neu ausgeführt")
            return '{"BrRestart":"Berry VM restarted"}'
        if word == "restart":
            threading.Thread(target=berry.restart, kwargs={"grund": "Restart"}, daemon=True).start()
            return '{"Restart":"Restarting"}'
        r = berry.request({"op": "cmd", "line": line})
        return r.get("resp", json.dumps(r))

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query, keep_blank_values=True).items()}
        p = u.path

        if p in ("/", "/index.html"):
            if "m" in q:
                r = berry.request({"op": "sensor", "args": q})
                return self.send(200, "{t}" + r.get("html", "") + "</table>")
            with berry.lock:                     # Seite und App-Start gehören zusammen
                r = berry.request({"op": "main", "args": q})
                gen = berry.gen
                ok = berry.load_ok
            body = r.get("html", "") if ok else \
                "<p style='color:#f66'>App nicht geladen — Fehler in der Konsole (Bedienfeld)</p>"
            return self.send(200, MAIN.replace("%STYLE%", STYLE).replace("%MAIN%", body).replace("%GEN%", str(gen)))
        if p == "/cm":
            return self.send(200, self.run_cmd(q.get("cmnd", "")), "application/json")
        if p == "/cs":
            # Web-Konsole wie Tasmota: "<index>}1<reset>}1<zeilen>}1"; c1 = Befehl, c2 = ab Index
            if q.get("c1"):
                log.add(f"CMD: {q['c1']}")
                log.add("RSL: RESULT = " + self.run_cmd(q["c1"]))
            seit = int(q.get("c2") or 0)
            zeilen = log.since(seit)
            reset = 1 if seit == 0 else 0
            return self.send(200, f"{log.seq}}}1{reset}}}1" + "\n".join(z["t"] for z in zeilen) + "}1",
                             "text/plain; charset=utf-8")
        if p == "/ufsd":
            return self.ufsd()
        if p == "/ufsu":
            return self.ufsd()
        if p in ("/emu", "/emu/"):
            with open(os.path.join(WEB, "emu.html"), encoding="utf-8") as f:
                return self.send(200, f.read())
        if p == "/emu/api/state":
            st = berry.request({"op": "state"})
            st.update({"speed": berry.speed, "bkw_mode": berry.fetch_mode, "bkw_dip": berry.dip, "app": "/autoexec.be",
                       "load_ok": berry.load_ok, "real_utc": int(time.time())})
            return self.json(st)
        if p == "/emu/api/gen":
            return self.json({"gen": berry.gen, "hour": (berry.utc + 3600) // 3600})
        if p == "/emu/api/log":
            return self.json(log.since(int(q.get("seit", "0"))))
        if p == "/emu/api/files":
            return self.json(file_list())
        if p == "/emu/api/geraet":
            return self.json(dict(geraet.info(), build=geraet.build()))
        if p == "/emu/build/spot.tapp":
            # aktueller Build als .tapp (gleiches Paket wie "Auf gPlug hochladen"), zum Herunterladen
            try:
                data, _ = geraet.paket()
            except Fehler as e:
                return self.send(404, str(e), "text/plain; charset=utf-8")
            return self.send(200, data, "application/zip",
                             {"Content-Disposition": 'attachment; filename="spot.tapp"'})
        if p.startswith("/emu/fs/"):
            name = safe_name(urllib.parse.unquote(p[8:]))
            path = os.path.join(FS, name) if name else ""
            if not name or not os.path.isfile(path):
                return self.send(404, "fehlt", "text/plain")
            with open(path, "rb") as f:
                mime = "text/csv; charset=utf-8" if name.endswith(".csv") else "text/plain; charset=utf-8"
                return self.send(200, f.read(), mime)
        r = berry.request({"op": "http", "path": p, "method": "GET", "args": q})
        mime = r.get("mime") or "text/html"
        if mime.startswith("text/") and "charset" not in mime:
            mime += "; charset=utf-8"
        return self.send(r.get("code", 500), r.get("body", ""), mime)

    def upload(self):
        """Multipart-Upload wie Tasmota /ufsu (Feld 'ufsu'), Datei landet im Dateisystem."""
        if int(self.headers.get("Content-Length") or 0) > MAX_UPLOAD:
            return self.send(413, "Datei zu gross", "text/plain")
        raw = self.raw_body()
        msg = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
            b"Content-Type: " + (self.headers.get("Content-Type") or "").encode() + b"\r\n\r\n" + raw)
        saved = []
        if msg.is_multipart():
            for part in msg.iter_parts():
                name = safe_name(part.get_filename())
                if not name:
                    continue
                with open(os.path.join(FS, name), "wb") as f:
                    f.write(part.get_payload(decode=True) or b"")
                saved.append(name)
                log.add(f"EMU: Datei /{name} hochgeladen")
        if not saved:
            return self.send(400, "Keine Datei im Feld 'ufsu'", "text/plain")
        return self.ufsd("Upload erfolgreich: " + ", ".join("/" + html.escape(n) for n in saved))

    def geraet_api(self, act, a):
        # Nur aus dem Bedienfeld im Browser: Leitplanke gegen Agenten (curl) und fremde Webseiten.
        # Den gPlug beschreibt nur der Mensch (AGENTS.md).
        if self.headers.get("Sec-Fetch-Site") != "same-origin":
            return self.json({"error": "nur aus dem Bedienfeld /emu im Browser"}, 403)
        try:
            if act == "geraet":
                return self.json(geraet.set(a.get("ip"), a.get("user"), a.get("password")))
            if act == "geraet/test":
                return self.json({"ok": True, "text": geraet.test()})
            if act == "geraet/upload":
                geraet.upload()
                return self.json({"ok": True})
        except Fehler as e:
            return self.json({"ok": False, "error": str(e)})
        return self.json({"error": "unbekannt"}, 404)

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        p = u.path
        if p == "/ufsu":
            return self.upload()
        if not p.startswith("/emu/api/"):
            r = berry.request({"op": "http", "path": p, "method": "POST", "args": {}})
            return self.send(r.get("code", 500), r.get("body", ""), r.get("mime") or "text/html")
        try:
            a = json.loads(self.raw_body().decode() or "{}")
        except ValueError:
            a = {}
        act = p[9:]
        if act.startswith("geraet"):
            return self.geraet_api(act, a)
        if act == "build/neu":
            # upload.sh vor einem neuen Build: Dateien des vorherigen Builds (.be, .bec, .tapp) entfernen.
            # Daten der App (CSV, _persist.json, spot_dl.json) bleiben wie auf dem Gerät.
            weg = []
            for f in sorted(os.listdir(FS)) if os.path.isdir(FS) else []:
                pfad = os.path.join(FS, f)
                if os.path.isfile(pfad) and f.endswith((".be", ".bec", ".tapp")):
                    os.remove(pfad)
                    weg.append(f)
            log.add("EMU: neuer Build" + (", entfernt: " + ", ".join("/" + f for f in weg) if weg else ""))
            return self.json({"entfernt": weg})
        if act == "speed":
            berry.speed = max(0, int(a.get("speed", 1)))
            berry.sync_fetch_mode()
            return self.json({"speed": berry.speed})
        if act == "advance":
            return self.json(berry.advance(int(a.get("s", 0)) * 1000))
        if act == "meter":
            return self.json(berry.request(dict(a, op="meter")))
        if act == "bkw":
            if "mode" in a:
                berry.fetch_mode = a["mode"]
            if "dip" in a:
                berry.dip = bool(a["dip"])
            berry.sync_fetch_mode()
            return self.json({"bkw_mode": berry.fetch_mode, "bkw_dip": berry.dip})
        if act == "cmd":
            line = a.get("line", "")
            resp = self.run_cmd(line)
            log.add(f"CMD: {line} → {resp}")
            return self.json({"resp": resp})
        if act == "restart":
            berry.restart()
            return self.json({"ok": berry.load_ok})
        if act == "reset":
            berry.restart(reset=True, grund="Zurückgesetzt")
            return self.json({"ok": berry.load_ok})
        return self.json({"error": "unbekannt"}, 404)


def main():
    os.makedirs(FS, exist_ok=True)
    berry.start(int(time.time()))
    threading.Thread(target=clock, daemon=True).start()
    log.add(f"EMU: bereit — http://localhost:{PORT}/ (Bedienfeld: http://localhost:{PORT}/emu)")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
