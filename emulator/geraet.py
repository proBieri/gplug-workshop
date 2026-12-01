"""geraet.py — App aus dem Emulator als ein .tapp auf einen echten gPlug übertragen.

Überträgt immer den aktuellen Build (alle .be-Dateien im Emulator-Dateisystem; upload.sh räumt
den vorherigen Build weg, siehe server.py /emu/api/build/neu), keine Auswahl. Daraus entsteht
EIN Paket /spot.tapp (ZIP ohne Kompression, wie Tasmota es verlangt):
  autoexec.be   load(tasmota.wd + "spot.be")
  spot.be       kompakt (minify_be.py); weitere .be des Builds ebenso, sie laden nicht von selbst
Kompakt heisst ohne Kommentare und Einrückung (ca. 40 % kleiner). Der Berry-Compiler prüft, dass der
Bytecode gleich bleibt; sonst kommt das Original ins Paket.

Tasmota lädt bei jedem Berry-Start (Boot und BrRestart) alle /*.tapp, vor /autoexec.be
(Tasmota-Modul tapp). Ablauf: Upload-Modus (/ufsd), /spot.tapp hochladen (/ufsu), Grösse prüfen,
alte Einzeldateien /spot.be bzw. /spot.bec vom Workshop entfernen (sonst liefe die App doppelt),
BrRestart, Heap prüfen (unter 100 kB: Restart 1), letzte Konsolenzeilen ins Emulator-Log.
/autoexec.be auf dem gPlug bleibt unverändert (eigene Zeilen des Menschen).

IP und Benutzer stehen in data/geraet.json, das Passwort nur im Speicher (nie auf Disk,
nie zurück an den Browser). Tasmota mit WebPassword: Benutzer "admin", HTTP Basic Auth.
"""

import base64
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zipfile
import io

from minify_be import minify

MIN_HEAP = 100            # kB, wie upload.sh
TAPP = "spot.tapp"        # fester Name: ersetzt eine frühere Fassung (auch das Release-Paket)
TAPP_AUTOEXEC = (b'# autoexec.be im .tapp - Tasmota f\xc3\xbchrt sie beim Start aus (tasmota.wd = "/spot.tapp#").\n'
                 b'load(tasmota.wd + "spot.be")\n')
HERE = os.path.dirname(os.path.abspath(__file__))
HOST = re.compile(r"^[A-Za-z0-9.\-]+(:[0-9]{1,5})?$")


class Fehler(Exception):
    pass


class Geraet:
    def __init__(self, fs, cfg_path, log):
        self.fs = fs
        self.cfg_path = cfg_path
        self.log = log
        self.ip = ""
        self.user = "admin"
        self.password = ""
        self.busy = False
        try:
            with open(cfg_path, encoding="utf-8") as f:
                c = json.load(f)
            self.ip = str(c.get("ip", ""))
            self.user = str(c.get("user", "admin")) or "admin"
        except (OSError, ValueError):
            pass

    # --- Einstellungen --------------------------------------------------------

    def info(self):
        return {"ip": self.ip, "user": self.user, "password_set": bool(self.password), "busy": self.busy}

    def set(self, ip=None, user=None, password=None):
        if ip is not None:
            ip = str(ip).strip()
            for p in ("http://", "https://"):
                if ip.startswith(p):
                    ip = ip[len(p):]
            ip = ip.rstrip("/")
            if ip and not HOST.match(ip):
                raise Fehler("IP-Adresse ungültig (Beispiel: 192.168.1.50)")
            self.ip = ip
        if user is not None:
            self.user = str(user).strip() or "admin"
        if password is not None:          # leer = kein Passwort; None = unverändert
            self.password = str(password)
        os.makedirs(os.path.dirname(self.cfg_path), exist_ok=True)
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            json.dump({"ip": self.ip, "user": self.user}, f)
        return self.info()

    # --- HTTP zum gPlug -------------------------------------------------------

    def _req(self, path, params=None, data=None, headers=None, timeout=10):
        if not self.ip:
            raise Fehler("keine IP-Adresse eingetragen")
        url = f"http://{self.ip}{path}"
        if params:
            url += "?" + urllib.parse.urlencode(params)
        hdr = dict(headers or {})
        if self.password:
            tok = base64.b64encode(f"{self.user}:{self.password}".encode()).decode()
            hdr["Authorization"] = "Basic " + tok
        req = urllib.request.Request(url, data=data, headers=hdr, method="POST" if data is not None else "GET")
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            if e.code == 401:
                raise Fehler("Zugangsdaten falsch oder fehlen (HTTP 401)")
            return e.code, e.read()
        except (urllib.error.URLError, OSError) as e:
            raise Fehler(f"http://{self.ip} nicht erreichbar ({getattr(e, 'reason', e)})")

    def cmd(self, line, timeout=15):
        params = {"cmnd": line}
        if self.password:
            params.update({"user": self.user, "password": self.password})
        code, body = self._req("/cm", params, timeout=timeout)
        if code != 200:
            raise Fehler(f"Befehl '{line.split(' ')[0]}' HTTP {code}")
        try:
            return json.loads(body.decode("utf-8", "replace"))
        except ValueError:
            return {}

    def br(self, expr):
        r = self.cmd("Br " + expr)
        return r.get("Br") if isinstance(r, dict) else None

    def br_int(self, expr):
        try:
            return int(self.br(expr))
        except (TypeError, ValueError):
            return None

    # --- Aktionen ---------------------------------------------------------------

    def test(self):
        """Verbindung prüfen; gibt Text für das Bedienfeld zurück."""
        r = self.cmd("Status 2")
        ver = (r.get("StatusFWR") or {}).get("Version", "?") if isinstance(r, dict) else "?"
        if self.br_int("1+1") != 2:
            raise Fehler(f"Tasmota {ver} antwortet, aber Berry nicht (Br)")
        return f"verbunden, Tasmota {ver}"

    def dateien(self):
        """Aktueller Build: .be-Dateien im Emulator-Dateisystem, autoexec.be zuletzt."""
        if not os.path.isdir(self.fs):
            return []
        n = [f for f in os.listdir(self.fs) if f.endswith(".be") and os.path.isfile(os.path.join(self.fs, f))]
        return sorted(n, key=lambda f: (f == "autoexec.be", f))

    def build(self):
        """Für das Bedienfeld: Dateien des aktuellen Builds mit Grösse und Zeit."""
        out = []
        for f in self.dateien():
            st = os.stat(os.path.join(self.fs, f))
            out.append({"name": f, "size": st.st_size, "mtime": int(st.st_mtime)})
        return out

    def upload(self):
        if self.busy:
            raise Fehler("Übertragung läuft schon")
        if "spot.be" not in self.dateien():
            raise Fehler("kein Build im Emulator (zuerst ./upload.sh app/spot.be)")
        self.busy = True
        threading.Thread(target=self._upload, daemon=True).start()

    def _log(self, text):
        self.log.add("GPLUG: " + text)

    def paket(self):
        """spot.tapp aus dem aktuellen Build: (Bytes, Liste von Textzeilen fürs Log)."""
        names = [n for n in self.dateien() if n != "autoexec.be"]
        if "spot.be" not in names:
            raise Fehler("kein spot.be im Build (zuerst ./upload.sh app/spot.be)")
        buf = io.BytesIO()
        info = []
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as z:
            z.writestr(zipfile.ZipInfo("autoexec.be", (2026, 1, 1, 0, 0, 0)), TAPP_AUTOEXEC)
            for n in names:
                with open(os.path.join(self.fs, n), "rb") as f:
                    data = f.read()
                klein = self._kompakt(n, data)
                if klein is not None:
                    info.append(f"{n} {len(klein)} Byte (kompakt aus {len(data)}, Bytecode gleich)")
                    data = klein
                else:
                    info.append(f"{n} {len(data)} Byte")
                z.writestr(zipfile.ZipInfo(n, (2026, 1, 1, 0, 0, 0)), data)
        return buf.getvalue(), info

    def _upload(self):
        try:
            self._log(f"Übertrage den aktuellen Build als /{TAPP} nach http://{self.ip}")
            self._log(self.test())
            data, info = self.paket()
            for z in info:
                self._log("    " + z)
            # Upload-Modus Datei (sonst behandelt Tasmota den Upload als Firmware)
            self._req("/ufsd")
            self._datei(TAPP, data)
            self._alte_dateien()
            self.cmd("BrRestart")
            self._log("OK  BrRestart, warte 12 s auf den ersten Preisabruf")
            time.sleep(12)
            self._heap()
            self._konsole()
            self._log("fertig — WebUI des gPlug neu laden: http://" + self.ip + "/")
        except Fehler as e:
            self._log("FEHLER: " + str(e))
        except Exception as e:                  # nie den Server mitreissen
            self._log(f"FEHLER: {type(e).__name__}: {e}")
        finally:
            self.busy = False

    def _alte_dateien(self):
        """Einzeldateien früherer Uploads entfernen: mit /spot.tapp liefe die App sonst doppelt."""
        for n in ("spot.be", "spot.bec"):
            if self.br(f'import path return path.exists("/{n}")') == "true":
                self.br(f'import path return path.remove("/{n}")')
                self._log(f"OK  alte /{n} entfernt (die App kommt jetzt aus /{TAPP})")
        s = self.br('import path if !path.exists("/autoexec.be") return "" end '
                    'var f=open("/autoexec.be") var s=f.read() f.close() return s') or ""
        if 'load("spot")' in s:
            self._log('Hinweis: /autoexec.be enthält noch load("spot"); die Zeile lädt nichts mehr und kann weg')

    def _kompakt(self, name, data):
        """Kompakte Fassung, wenn der Bytecode gleich bleibt; sonst None."""
        if not name.endswith(".be") or name == "autoexec.be" or not shutil.which("berry"):
            return None
        try:
            klein = minify(data.decode("utf-8")).encode("utf-8")
        except UnicodeDecodeError:
            return None
        mock = os.path.join(HERE, "mock")
        bec = []
        with tempfile.TemporaryDirectory() as tmp:
            for teil, inhalt in (("orig", data), ("kompakt", klein)):
                d = os.path.join(tmp, teil)
                os.mkdir(d)
                with open(os.path.join(d, name), "wb") as f:
                    f.write(inhalt)
                r = subprocess.run(["berry", "-g", "-m", mock, os.path.join(HERE, "bytecode.be"), mock, name, "x.bec"],
                                   cwd=d, capture_output=True, text=True, timeout=30)
                if r.returncode != 0 or not os.path.isfile(os.path.join(d, "x.bec")):
                    return None          # kompiliert nicht: Original senden, Fehler zeigt der gPlug
                with open(os.path.join(d, "x.bec"), "rb") as f:
                    bec.append(f.read())
        if bec[0] != bec[1]:
            self._log(f"{name}: kompakte Fassung ergibt anderen Bytecode, übertrage das Original")
            return None
        return klein

    def _datei(self, name, data):
        b = uuid.uuid4().hex
        body = (f"--{b}\r\nContent-Disposition: form-data; name=\"ufsu\"; filename=\"{name}\"\r\n"
                f"Content-Type: application/octet-stream\r\n\r\n").encode() + data + f"\r\n--{b}--\r\n".encode()
        code, _ = self._req("/ufsu", data=body, timeout=30,
                            headers={"Content-Type": f"multipart/form-data; boundary={b}"})
        if code != 200:
            raise Fehler(f"Upload {name} HTTP {code}")
        got = self.br_int(f'var f=open("/{name}") var n=f.size() f.close() return n')
        if got != len(data):
            raise Fehler(f"{name} auf dem gPlug {got} Byte, erwartet {len(data)} Byte")
        self._log(f"OK  /{name} ({len(data)} Byte)")

    def _heap(self):
        expr = 'tasmota.gc() return tasmota.memory("heap_free")'
        heap = self.br_int(expr)
        if heap is None or heap >= MIN_HEAP:
            self._log(f"OK  heap_free {heap} kB")
            return
        # jeder BrRestart kostet ~1 kB, nur ein Neustart gibt ihn zurück (siehe upload.sh)
        self._log(f"heap_free {heap} kB < {MIN_HEAP} kB: gPlug wird neu gestartet (Restart 1), ca. 30 s")
        try:
            self.cmd("Restart 1", timeout=5)
        except Fehler:
            pass
        time.sleep(12)
        for _ in range(20):
            try:
                self.cmd("Status 11", timeout=3)
                break
            except Fehler:
                time.sleep(2)
        else:
            raise Fehler("gPlug nach dem Neustart nicht erreichbar")
        time.sleep(12)
        self._log(f"OK  Neustart fertig, heap_free {self.br_int(expr)} kB")

    def _konsole(self):
        """Letzte relevante Konsolenzeilen des gPlug ins Emulator-Log."""
        try:
            code, body = self._req("/cs", {"c2": "0"})
        except Fehler:
            return
        if code != 200:
            return
        text = body.decode("utf-8", "replace")
        parts = text.split("}1", 2)
        zeilen = parts[2].rstrip("}1").split("\n") if len(parts) == 3 else []
        wichtig = [z for z in zeilen if re.search(r"BRY|TAP|SPOT|HELLO|ERR|Exception", z)
                   and "RSL: SENSOR" not in z and "RSL: STATE" not in z]
        for z in wichtig[-12:]:
            self.log.add("GPLUG> " + z)
