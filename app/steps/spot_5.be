#- spot.be — gPlug Spot-Einspeisung, Referenz-App v0.16.0 + Schritt 5 (2 Tage, Viertelstunden)
   Tasmota >= 15.3.0, ESP32-C3.

   Funktionen
     F1  BKW-Einspeisepreise laden (stündlicher Cron, nur wenn Preise fehlen), 2-Byte-Ringpuffer
     F2  Einspeisezähler (Smart Meter) alle 15 min lesen, Differenz speichern
     F3  WebUI: 2 Tage mit Viertelstundenwerten (gestern + heute, ab Preisen für morgen heute +
         morgen). Oben Einspeisung (Balken) + Spotpreis (Treppenlinie), unten Vergütung CHF/¼h mit
         Summe. Jetzt-Marke, Cursor mit Werten. Chart über /spot.svg, nicht im 2.3-s-Refresh
     F4  Tageszeile in /spot_YYYY-MM.csv, max. 2 Monatsdateien
     F5  Command SpotPrices [60] — nächste 10 h als JSON (¼ h, mit 60 Stundenmittel)

   Laden:  Br load("spot")     oder   load("spot") in autoexec.be
   Test:   SpotStatus, SpotFetch, SpotFetch file, SpotTick, SpotPrices, SpotPrices 60

   Zeit: alle Zeitstempel intern als "lokale Epoche" (tasmota.rtc("local")).
   Tag = lokale Mitternacht, Slot = Viertelstunde 0..99 (DST-Tage haben 92/100).
   BKW liefert UTC; jeder Preis wird einzeln auf lokalen Tag/Slot abgebildet,
   damit es auch mit falsch konfigurierter Zeitzone konsistent bleibt.
-#

import string
import json
import persist
import path

var SPOT_VERSION = "0.16.0"     # gleich wie VERSION; Titelzeile, Log und WebUI

# ============================ Konfiguration ============================
spot_cfg = {
  "meter_path": ["z", "Eo"],   # JSON-Pfad zum Einspeisezähler in tasmota.read_sensors()
  "url": "https://api.bkw.ch/api/dyntariffs/v1/Tariffs/energyreturn",
  "days": 4,                   # Tage im Ringpuffer (heute, morgen, gestern, vorgestern)
  "csv_dir": "/",              # Ablage der CSV-Dateien
  "dl_file": "/spot_dl.json",  # letzte BKW-Antwort (Download landet im Flash, nicht im RAM)
  "fetch_min_heap": 70,        # kB frei (nach gc), sonst kein HTTPS-Abruf (TLS braucht ~40 kB am Stück)
  "csv_hourly": false          # ERWEITERUNGSPUNKT Bonus CSV: Stundenwerte zusätzlich ablegen
}

# ============================ Zeit-Helfer ===============================
# Alle Teile der App fragen die Zeit über spot_now(), damit Chart, Slots und Abruf dieselbe Zeit sehen.
def spot_now()          return tasmota.rtc("local") end
def spot_day(t)         return t - (t % 86400) end          # lokale Mitternacht
def spot_slot(t)        return (t % 86400) / 900 end         # Viertelstunde 0..99
def spot_round(x)       return x >= 0 ? int(x + 0.5) : int(x - 0.5) end
def spot_time_ok()      return tasmota.rtc("utc") > 1700000000 end

# Zeitzone: Sommerzeit rechnet Tasmota nur mit `Timezone 99` (Regeln TimeDst/TimeStd,
# Standard = CET/CEST). Fester Offset (z.B. +01:00 ab Werk) = im Sommer 1 h falsch
# -> Slots, Chart und CSV-Tag verschoben. Liefert Warntext oder nil.
def spot_tz_warn()
  var r = tasmota.cmd("Timezone", true)
  if r == nil || !r.contains("Timezone") || r["Timezone"] == 99 return nil end
  return string.format("Timezone %s fest, Sommerzeit fehlt: 'Timezone 99' setzen", str(r["Timezone"]))
end

# ============================ Ringpuffer ================================
# Pro Tag 100 Slots x 2 Byte für Preis (1/10000 CHF/kWh) und Energie (0.01 kWh).
# 0x7FFF = ungültig. Tage werden über ihre lokale Mitternacht (Epoche) adressiert.
class SpotStore
  static INVALID = 0x7FFF
  static SLOTS = 100
  var ndays, keys, prices, energy

  def init(ndays)
    self.ndays = ndays
    self.keys = []
    for i:0..ndays-1 self.keys.push(0) end
    self.prices = bytes(-(ndays * self.SLOTS * 2))
    self.energy = bytes(-(ndays * self.SLOTS * 2))
    for i:0..ndays-1 self.clear_day(i) end
  end

  def clear_day(i)
    for s:0..self.SLOTS-1
      self.prices.seti((i * self.SLOTS + s) * 2, self.INVALID, 2)
      self.energy.seti((i * self.SLOTS + s) * 2, self.INVALID, 2)
    end
  end

  # while statt for: jedes `for i:0..n` baut ein Range-Objekt, auf dem C3 ~0.2 ms pro Aufruf
  def day_index(key)
    var i = 0
    while i < self.ndays
      if self.keys[i] == key return i end
      i += 1
    end
    return -1
  end

  # Byte-Offset des Tages in prices/energy oder -1. Für Schleifen über viele Slots: einmal holen,
  # dann buf.geti(off + slot * 2, 2) direkt lesen und mit INVALID vergleichen. get() kostet auf dem
  # C3 ~0.6 ms pro Wert (day_index + zwei Methodenaufrufe), geti() 0.04 ms.
  def day_off(key)
    var i = self.day_index(key)
    return i < 0 ? -1 : i * self.SLOTS * 2
  end

  # Tag finden oder den ältesten Tag dafür freigeben
  def day_alloc(key)
    var i = self.day_index(key)
    if i >= 0 return i end
    i = 0
    for j:1..self.ndays-1
      if self.keys[j] < self.keys[i] i = j end
    end
    self.keys[i] = key
    self.clear_day(i)
    return i
  end

  def get(buf, key, slot)
    var i = self.day_index(key)
    if i < 0 || slot < 0 || slot >= self.SLOTS return nil end
    var v = buf.geti((i * self.SLOTS + slot) * 2, 2)
    return v == self.INVALID ? nil : v
  end

  def set(buf, key, slot, v)
    if slot < 0 || slot >= self.SLOTS return end
    var i = self.day_alloc(key)
    buf.seti((i * self.SLOTS + slot) * 2, v, 2)
  end

  def price(key, slot)     return self.get(self.prices, key, slot) end
  def energy_at(key, slot) return self.get(self.energy, key, slot) end
  def set_price(key, slot, v)  self.set(self.prices, key, slot, v) end
  def set_energy(key, slot, v) self.set(self.energy, key, slot, v) end

  # Anzahl gültiger Werte eines Tages
  def count(buf, key)
    var off = self.day_off(key)
    if off < 0 return 0 end
    var n = 0
    for s:0..self.SLOTS-1
      if buf.geti(off + s * 2, 2) != self.INVALID n += 1 end
    end
    return n
  end
end

# ============================ App ======================================
class SpotApp
  var cfg, store
  var cnt, cnt_t           # letzter Zählerstand kWh (real) und Zeitpunkt (lokal)
  var last_fetch           # Text für UI / SpotStatus
  var tz_warn              # Zeitzonen-Warnung (String) oder nil, stündlich geprüft
  var busy
  var time_tries          # Wartezyklen auf gültige Uhrzeit nach Kaltstart
  var legend_html         # Legende + CSS, aus chart_curves() gebaut
  var bw                  # Breite eines Werts in SVG-Einheiten (CH_W / CH_N)
  var hp, he, hv          # Werte des Charts (Preis, Energie, Vergütung), siehe fill_values
  var sums, sums_key      # Tagessummen von heute (day_sums) und ihr Tag, siehe today_sums
  var chart_gen           # Stand der Chartdaten; data-v des Platzhalters #spotchart, siehe F3

  def init(cfg)
    self.cfg = cfg
    self.store = SpotStore(cfg["days"])
    self.last_fetch = "noch kein Abruf"
    self.busy = false
    self.time_tries = 0
    self.bw = self.CH_W / self.CH_N
    self.hp = bytes(-(self.CH_N * 4))
    self.he = bytes(-(self.CH_N * 4))
    self.hv = bytes(-(self.CH_N * 4))
    self.chart_gen = 0
    self.legend_html = self.build_legend()
    self.cnt = persist.find("spot_cnt", nil)
    self.cnt_t = persist.find("spot_cnt_t", 0)
    if tasmota.version() < 0x0F030000
      log("SPOT: Tasmota < 15.3.0, nicht getestet", 2)
    end
    self.tz_warn = spot_tz_warn()
    if self.tz_warn != nil log("SPOT: " + self.tz_warn, 2) end
    tasmota.add_cron("0 */15 * * * *", /-> self.on_quarter(), "spot_q")
    tasmota.add_cron("0 5 * * * *", /-> self.on_hour(), "spot_h")
    tasmota.when_network_up(/-> self.on_net())
  end

  # ---------------------------------------------------------------- F1
  # Nach Kaltstart/Restart ist die Uhr beim Laden noch nicht gestellt (NTP kommt erst nach
  # dem WLAN). Die Regel Time#Initialized feuert oft, bevor sie registriert ist (Race:
  # kein Abruf bis zum nächsten Stunden-Cron). Darum pollen.
  def on_net()
    tasmota.set_timer(2000, /-> self.on_time(), "spot_t")
  end

  def on_time()
    if !spot_time_ok()
      self.time_tries += 1
      if self.time_tries < 150                     # max. 5 min, danach übernimmt on_hour
        tasmota.set_timer(2000, /-> self.on_time(), "spot_t")
      end
      return
    end
    self.fetch_if_needed()
  end

  def on_hour()
    self.tz_warn = spot_tz_warn()
    self.fetch_if_needed()
  end

  # Abrufen, wenn der aktuelle Preis, der Preis in 6 h oder (ab 17 Uhr) der
  # Preis morgen Mittag fehlt. BKW liefert den Folgetag ab ca. 17 Uhr.
  def need_fetch()
    var now = spot_now()
    if self.store.price(spot_day(now), spot_slot(now)) == nil return true end
    var t6 = now + 6 * 3600
    if self.store.price(spot_day(t6), spot_slot(t6)) == nil return true end
    if tasmota.time_dump(now)["hour"] >= 17
      var tm = spot_day(now) + 86400 + 12 * 3600
      if self.store.price(spot_day(tm), spot_slot(tm)) == nil return true end
    end
    return false
  end

  def fetch_if_needed()
    if spot_time_ok() && self.need_fetch() self.fetch() end
  end

  def fetch()
    if self.busy return end
    tasmota.gc()
    var heap0 = tasmota.memory("heap_free")
    if heap0 < self.cfg["fetch_min_heap"]           # TLS-Handshake bei knappem Heap: Absturz
      self.last_fetch = string.format("übersprungen, heap %d kB", heap0)
      log(string.format("SPOT: fetch übersprungen, heap %d < %d kB", heap0, self.cfg["fetch_min_heap"]), 2)
      return
    end
    self.busy = true
    var n = 0
    try
      var wc = webclient()
      wc.begin(self.cfg["url"])
      wc.add_header("accept", "application/json")
      wc.set_timeouts(10000, 5000)
      var rc = wc.GET()
      if rc == 200
        # Nicht get_string(): bei fragmentiertem Heap liefert es die (chunked) Antwort still
        # abgeschnitten (65 kB frei: 8.7 von 21 kB). write_file streamt ins Flash.
        if wc.write_file(self.cfg["dl_file"]) > 0
          n = self.parse_file(self.cfg["dl_file"])
        else
          self.last_fetch = "Download fehlgeschlagen"
        end
      else
        self.last_fetch = "HTTP " + str(rc)
      end
      wc.close()
      wc = nil
    except .. as e, m
      self.last_fetch = "Fehler " + str(e)
      log("SPOT: fetch " + str(e) + " " + str(m), 2)
    end
    tasmota.gc()
    if n > 0
      self.last_fetch = string.format("%d Werte um %s", n, tasmota.strftime("%H:%M", spot_now()))
    end
    self.data_changed()
    log(string.format("SPOT: fetch %s, heap %d -> %d kB", self.last_fetch, heap0, tasmota.memory("heap_free")), 2)
    self.busy = false
  end

  # Offline-Fallback: gespeicherte BKW-Antwort aus dem Dateisystem parsen (SpotFetch file)
  def fetch_file(name)
    var n = 0
    try
      n = self.parse_file(name)
    except .. as e, m
      self.last_fetch = "Datei: " + str(m)
    end
    tasmota.gc()
    if n > 0
      self.last_fetch = string.format("%d Werte aus %s", n, name)
      self.data_changed()
    end
    return n
  end

  # BKW-Antwort blockweise aus einer Datei parsen: nie mehr als ca. 2.5 kB Text im RAM.
  # Ein am Blockende abgeschnittener Eintrag wird mit dem nächsten Block fertig gelesen.
  # readbytes statt f.read(n): f.read(n) verliert in Tasmota 15.3 pro Durchlauf ~1.5 x n
  # Byte Berry-Heap, readbytes()/readline() nicht.
  def parse_file(name)
    var n = 0
    var rest = ""
    var f = open(name, "r")
    while true
      var chunk = f.readbytes(2048)
      if size(chunk) == 0 break end
      var s = rest + chunk.asstring()
      chunk = nil
      var r = self.parse(s)
      n += r[0]
      rest = s[r[1]..]
      if size(rest) > 4096 break end             # kein Eintrag in 4 kB: kein BKW-Format
    end
    f.close()
    return n
  end

  # Werte direkt aus dem JSON-Text ziehen (kein json.load).
  # Jeder Eintrag: "start_timestamp": "2026-10-17T22:00:00Z" ... "value": 0.194
  # Leerzeichen/Zeilenumbrüche nach den Doppelpunkten sind erlaubt.
  # Liefert [Anzahl Werte, Position nach dem letzten vollständigen Eintrag].
  def parse(s)
    var tz = tasmota.rtc("timezone") * 60
    var n = 0
    var pos = 0
    var done = 0
    while true
      var p = string.find(s, '"start_timestamp"', pos)
      if p < 0 break end
      var a = string.find(s, '"', p + 17)          # öffnendes " des Zeitstempels
      if a < 0 || a + 19 >= size(s) break end
      var ts = s[a+1..a+19]                        # 19 Zeichen ohne 'Z'
      var q = string.find(s, '"value"', a)
      if q < 0 break end
      var b = q + 7
      while b < size(s) && (s[b] == ":" || s[b] == " " || s[b] == "\n" || s[b] == "\r" || s[b] == "\t") b += 1 end
      var e = b
      while e < size(s) && string.find("-0123456789.", s[e]) >= 0 e += 1 end
      if e >= size(s) break end                    # Zahl evtl. am Blockende abgeschnitten
      var val = real(s[b..e-1])
      var t = tasmota.strptime(ts, "%Y-%m-%dT%H:%M:%S")   # Epoche UTC
      if t != nil
        var tl = t["epoch"] + tz                           # lokale Epoche
        self.store.set_price(spot_day(tl), spot_slot(tl), spot_round(val * 10000))
        n += 1
      end
      pos = e
      done = e
    end
    return [n, done]
  end

  # ---------------------------------------------------------------- F2
  # Zählerstand kWh oder nil. Pfad konfigurierbar, Meter-Ausfall = nil.
  def read_counter()
    var j = json.load(tasmota.read_sensors())
    if j == nil return nil end
    var v = j
    for k: self.cfg["meter_path"]
      if !isinstance(v, map) || !v.contains(k) return nil end
      v = v[k]
    end
    v = real(v)
    return v > 0 ? v : nil          # 0.0 = Meter nicht verbunden
  end

  # Alle 15 min: Differenz der letzten Viertelstunde speichern, Tagesende abschliessen
  def on_quarter()
    if !spot_time_ok() return end
    var now = spot_now()
    var c = self.read_counter()
    if c != nil
      var age = now - self.cnt_t
      if self.cnt != nil && age > 600 && age < 1500       # genau eine Viertelstunde alt
        var d = spot_round(c * 100) - spot_round(self.cnt * 100)   # Einheit 0.01 kWh
        if d < 0 d = 0 end
        if d > 32000 d = 32000 end
        var t = now - 900                                   # Slot, der gerade endete
        self.store.set_energy(spot_day(t), spot_slot(t), d)
      end
      self.cnt = c
      self.cnt_t = now
      persist.spot_cnt = c
      persist.spot_cnt_t = now
    end
    if spot_slot(now) == 0                                  # erster Slot des neuen Tages
      self.day_end(spot_day(now) - 86400)
      persist.save()
    end
    self.data_changed()                                     # Summen neu, Chart neu (Jetzt-Marke wandert)
  end

  # ---------------------------------------------------------------- F4
  # Summen eines Tages: [kWh, CHF, Anzahl Slots mit Energie]. Liest die Puffer direkt (day_off).
  def day_sums(key)
    var off = self.store.day_off(key)
    if off < 0 return [0.0, 0.0, 0] end
    var pb = self.store.prices
    var eb = self.store.energy
    var inv = self.store.INVALID
    var e = 0
    var v = 0.0
    var n = 0
    for s:0..self.store.SLOTS-1
      var en = eb.geti(off + s * 2, 2)
      if en == inv continue end
      e += en
      n += 1
      var p = pb.geti(off + s * 2, 2)
      if p != inv v += en * p end             # 0.01 kWh * 1/10000 CHF/kWh = 1e-6 CHF, real wegen Überlauf
    end
    return [e / 100.0, v / 1000000.0, n]
  end

  # Summen von heute, gecacht: WebUI und Telemetrie fragen sie alle paar Sekunden, ändern tun sie
  # sich nur alle 15 min. Wer Energie oder Preise schreibt, ruft data_changed().
  def today_sums(key)
    if self.sums == nil || self.sums_key != key
      self.sums = self.day_sums(key)
      self.sums_key = key
    end
    return self.sums
  end

  # Energie oder Preise haben sich geändert: Summen-Cache leeren, Chart-Stand erhöhen (data-v,
  # der Browser holt dann /spot.svg neu)
  def data_changed()
    self.sums = nil
    self.chart_gen += 1
  end

  def day_end(key)
    var sums = self.day_sums(key)
    if sums[2] == 0 return end
    try
      var name = self.cfg["csv_dir"] + "spot_" + tasmota.strftime("%Y-%m", key) + ".csv"
      var fresh = !path.exists(name)
      var f = open(name, "a")
      if fresh f.write("Datum;Energie_kWh;Verguetung_CHF\n") end
      f.write(string.format("%s;%.2f;%.2f\n", tasmota.strftime("%Y-%m-%d", key), sums[0], sums[1]))
      f.close()
      self.csv_keep_newest("spot_", 2)
      log(string.format("SPOT: CSV %s %.2f kWh %.2f CHF", tasmota.strftime("%Y-%m-%d", key), sums[0], sums[1]), 2)
    except .. as e, m
      log("SPOT: csv " + str(e) + " " + str(m), 2)
    end
    # ERWEITERUNGSPUNKT Bonus CSV: wenn cfg["csv_hourly"], 24 Stundenzeilen in
    # spot_h_YYYY-MM.csv schreiben und self.csv_keep_newest("spot_h_", 2) aufrufen.
  end

  # Nur die n neuesten Dateien mit Präfix behalten (Namen sind chronologisch sortierbar)
  def csv_keep_newest(prefix, n)
    var names = []
    for f: path.listdir(self.cfg["csv_dir"])
      if size(f) > size(prefix) && f[0..size(prefix)-1] == prefix && f[-4..] == ".csv" names.push(f) end
    end
    while names.size() > n
      var oldest = 0
      for i:1..names.size()-1
        if names[i] < names[oldest] oldest = i end
      end
      path.remove(self.cfg["csv_dir"] + names[oldest])
      names.remove(oldest)
    end
  end

  # ---------------------------------------------------------------- F5
  # SpotPrices      -> 40 Viertelstundenwerte ab der laufenden Viertelstunde (wie BKW publiziert)
  # SpotPrices 60   -> 10 Stundenwerte ab der laufenden Stunde (Mittel der Viertelstunden)
  def cmd_prices(cmd, idx, payload)
    if !spot_time_ok()
      tasmota.resp_cmnd('{"SpotPrices":{"Error":"no time"}}')
      return
    end
    var res = int(payload) == 60 ? 60 : 15
    var now = spot_now()
    var start = now - (now % (res * 60))
    var out = ""
    var n = 0
    var t = start
    while t < start + 10 * 3600
      var val = nil
      if res == 60
        var sum = 0
        var k = 0
        for q:0..3
          var p = self.store.price(spot_day(t + q * 900), spot_slot(t + q * 900))
          if p != nil
            sum += p
            k += 1
          end
        end
        if k > 0 val = sum / k end
      else
        val = self.store.price(spot_day(t), spot_slot(t))
      end
      if val == nil break end
      out += (n > 0 ? "," : "") + string.format("%.4f", val / 10000.0)
      n += 1
      t += res * 60
    end
    if n == 0
      tasmota.resp_cmnd('{"SpotPrices":{"Error":"no data"}}')
      return
    end
    tasmota.resp_cmnd(string.format('{"SpotPrices":{"Start":"%s","Res":%d,"Unit":"CHF/kWh","Prices":[%s]}}',
      tasmota.time_str(start), res, out))
  end

  # SpotFetch        -> BKW-API abrufen
  # SpotFetch file   -> /bkw.json aus dem Dateisystem (Workshop ohne Internet)
  # HTTPS-Abruf nicht im Command-Handler: aus Berry verschachtelt aufgerufen
  # (Br tasmota.cmd("SpotFetch"), z.B. über brcmd.sh) stürzte der Abruf ab. Darum per Timer aus der Hauptschleife starten;
  # Resultat danach mit SpotStatus oder im Log.
  def cmd_fetch(cmd, idx, payload)
    if payload == "file"
      self.fetch_file("/bkw.json")
      tasmota.resp_cmnd(string.format('{"SpotFetch":"%s"}', self.last_fetch))
    else
      tasmota.remove_timer("spot_f")
      tasmota.set_timer(100, /-> self.fetch(), "spot_f")
      tasmota.resp_cmnd('{"SpotFetch":"gestartet, Resultat in SpotStatus"}')
    end
  end

  def cmd_tick(cmd, idx, payload)
    self.on_quarter()
    tasmota.resp_cmnd_done()
  end

  def cmd_status(cmd, idx, payload)
    var days = ""
    for i:0..self.store.ndays-1
      var k = self.store.keys[i]
      if k == 0 continue end
      days += string.format('%s{"day":"%s","prices":%d,"energy":%d}', size(days) > 0 ? "," : "",
        tasmota.strftime("%Y-%m-%d", k), self.store.count(self.store.prices, k), self.store.count(self.store.energy, k))
    end
    tasmota.resp_cmnd(string.format('{"SpotStatus":{"Now":"%s","Counter":%s,"CounterTime":"%s","LastFetch":"%s","Warn":%s,"HeapFree":%d,"Days":[%s]}}',
      spot_time_ok() ? tasmota.time_str(spot_now()) : "", self.cnt == nil ? "null" : string.format("%.3f", self.cnt),
      self.cnt_t > 0 ? tasmota.time_str(self.cnt_t) : "", self.last_fetch,
      self.tz_warn == nil ? "null" : '"' + self.tz_warn + '"', tasmota.memory("heap_free"), days))
  end

  # ---------------------------------------------------------------- F3  Chart
  # Sensorbereich = Kopfzeilen -> Platzhalter #spotchart -> Legende -> Fusszeilen. Tasmota ruft
  # web_sensor() bei jedem WebRefresh (2.3 s), darum steht das Chart nicht darin: der Platzhalter
  # trägt data-v (Stand der Daten, chart_gen); das Cursor-Script holt /spot.svg (page_svg) einmal
  # pro Seite und neu, wenn data-v wechselt (jede Viertelstunde, nach Abruf), und setzt es nach jedem
  # Refresh wieder ein. Mit dem Chart im Refresh kostete jeder Refresh ~1.2 s Berry-Zeit: Load > 100 %,
  # Abstürze am Kamstrup-gPlug.
  # page_svg sendet das SVG in Häppchen (ein Durchlauf pro Kurve, tasmota.web_send), nie als ein
  # String. web_send nur aus web_sensor(), page_svg() und den send_*-Helfern, nirgends sonst.
  #
  # Das SVG enthält zwei Charts mit gemeinsamer x-Achse (192 Viertelstunden = 2 Tage):
  #   oben   Einspeisung kWh/¼h als Balken (orange bei Preis < 0), Spotpreis Rp/kWh als
  #          Treppenlinie (jeder ¼-h-Preis waagrecht über seine Breite), Bereich unter 0 Rp
  #          schattiert. Achse links kWh, rechts Rp; 0 kWh liegt auf 0 Rp.
  #   unten  Vergütung CHF/¼h als Balken (gelb, rot bei < 0), Achse links CHF, Summe oben rechts.
  # Tage: gestern (Verlauf) + heute; sobald Preise für morgen da sind (BKW ab ca. 17 Uhr) heute + morgen.
  # Werte einmal pro Aufruf rechnen (fill_values), je CH_Q Viertelstunden pro Wert: Preis
  # 1/10000 CHF/kWh (Mittel), Energie 0.01 kWh (Summe), Vergütung 1e-6 CHF (Summe von Energie x
  # Preis). CH_Q = 4 ergäbe wieder Stundenwerte wie Schritt 3/4. nil = Lücke im Chart.
  # Tage mit 92/100 Viertelstunden (DST) werden als 96 gezeichnet, der Rest fällt weg.

  # Geometrie des SVG (viewBox 0 -8 340 254; y < 0 ist Platz für die Cursor-Werte):
  static CH_X0 = 30.0
  static CH_W = 270.0
  static CH_Y_TOP = 10.0         # oberes Chart
  static CH_Y_BASE = 130.0
  static CH_H = 120.0
  static CV_Y_TOP = 180.0        # unteres Chart (Vergütung)
  static CV_Y_BASE = 232.0
  static CV_H = 52.0
  static CH_DAYS = 2             # Tage im Chart
  static CH_Q = 1                # Viertelstunden pro Wert (1 = ¼ h; 4 = Stunde wie Schritt 3/4)
  static CH_N = 192              # Werte im Chart: CH_DAYS * 96 / CH_Q
  static CH_MIN = 15             # Minuten pro Wert: CH_Q * 15
  static PATH_MAX = 600          # send_bars: Pfad senden, sobald er so lang ist (Byte)
  static CH_SEND_EVERY = 24      # nach so vielen Werten wird der Teilstring gesendet
  static INV = 0x7FFFFFFF        # ungültiger Wert in den Puffern von fill_values
  static DAY_NAMES = ["So", "Mo", "Di", "Mi", "Do", "Fr", "Sa"]
  static E_STEPS = [5, 10, 20, 25, 50, 100, 200, 250, 500, 1000]   # Achsenstufen kWh (0.01 kWh)
  static P_STEPS = [100, 200, 500, 1000, 2000, 5000, 10000]          # Achsenstufen Rp (1/10000 CHF)

  # Farben (Legende, Kurven, Kopfzeilen, Cursor-Script)
  static COL_ENERGY = "#7bc96f"
  static COL_NEG = "#f0a35e"
  static COL_PRICE = "#5bc8f5"
  static COL_PAY = "#f5d04c"
  static COL_COST = "#ff6b6b"
  static COL_NOW = "#bbb"
  static COL_AXIS = "#aaa"
  static COL_GRID = "#444"
  static COL_ZERO = "#888"

  # Kurven des Charts, eine Zeile pro Kurve: [Kurzbuchstabe k, Legenden-HTML].
  # Daraus folgen: SVG-Gruppe id='s<k>', Legenden-Span id='l<k>', Body-Klasse 'h<k>' = ausgeblendet.
  def chart_curves()
    return [
      ["e", string.format("<span style='color:%s'>&#9632;</span> Einspeisung &nbsp; "
                          "<span style='color:%s'>&#9632;</span> bei Preis &lt; 0", self.COL_ENERGY, self.COL_NEG)],
      ["p", string.format("<span style='color:%s'>&#8212;</span> Spotpreis", self.COL_PRICE)],
      ["v", string.format("<span style='color:%s'>&#9632;</span> Vergütung", self.COL_PAY)],
      ["n", string.format("<span style='color:%s'>&#9478;</span> jetzt", self.COL_NOW)]
    ]
  end

  # Legende + CSS aus chart_curves(), einmal in init() gebaut (self.legend_html).
  # Klick auf einen Eintrag schaltet die Body-Klasse 'h<k>' um; das CSS blendet dann die SVG-Gruppe
  # aus und dimmt den Eintrag. Zustand auf <body>, weil Tasmota den Sensorbereich alle paar
  # Sekunden per AJAX ersetzt; Scripts darin laufen nicht, Klassen auf <body> überleben.
  def build_legend()
    var hide = []
    var dim = []
    var spans = []
    for c: self.chart_curves()
      hide.push(string.format("body.h%s #s%s", c[0], c[0]))
      dim.push(string.format("body.h%s #l%s", c[0], c[0]))
      spans.push(string.format("<span id='l%s' onclick=\"document.body.classList.toggle('h%s')\">%s</span>", c[0], c[0], c[1]))
    end
    return "<style>" + hide.concat(",") + "{display:none}" + dim.concat(",") + "{opacity:.35}</style>"
      "<div style='font-size:.9em;color:#aaa;text-align:center;margin:2px 0 8px;cursor:pointer;user-select:none'>"
      + spans.concat(" &nbsp; ") + "</div>"
  end

  # ---- Werte und Skalen
  # Erster Tag des Charts: CH_DAYS Tage bis heute, oder bis morgen, sobald Preise für morgen da sind.
  # Mit CH_DAYS = 2: gestern + heute, ab ca. 17 Uhr heute + morgen.
  def chart_start(now)
    var key = spot_day(now)
    var last = self.store.count(self.store.prices, key + 86400) > 0 ? key + 86400 : key
    return last - (self.CH_DAYS - 1) * 86400
  end

  # Die CH_N Werte ab start in hp/he/hv schreiben (je 4 Byte pro Wert), je CH_Q Viertelstunden
  # pro Wert. Ein Durchlauf über die Viertelstunden; alle Kurven lesen danach nur noch val_*().
  # Liest die Puffer direkt (day_off, einmal pro Tag): 576 store.price/energy_at kosteten ~350 ms.
  def fill_values(start)
    var pb = self.store.prices
    var eb = self.store.energy
    var inv = self.store.INVALID
    var q = self.CH_Q
    var vpd = self.CH_N / self.CH_DAYS               # Werte pro Tag
    var off = -1
    for i:0..self.CH_N-1
      if i % vpd == 0 off = self.store.day_off(start + (i / vpd) * 86400) end
      var s0 = (i % vpd) * q
      var ps = 0  var pn = 0  var es = 0  var en = 0  var vs = 0.0  var vn = 0
      var s = s0
      while off >= 0 && s < s0 + q
        var p = pb.geti(off + s * 2, 2)
        var e = eb.geti(off + s * 2, 2)
        if p != inv  ps += p  pn += 1 end
        if e != inv  es += e  en += 1 end
        if p != inv && e != inv  vs += e * p  vn += 1 end
        s += 1
      end
      self.hp.seti(i * 4, pn > 0 ? spot_round(ps / real(pn)) : self.INV, 4)
      self.he.seti(i * 4, en > 0 ? es : self.INV, 4)
      self.hv.seti(i * 4, vn > 0 ? spot_round(vs) : self.INV, 4)
    end
  end

  def val_get(buf, i)
    var v = buf.geti(i * 4, 4)
    return v == self.INV ? nil : v
  end
  def val_p(i) return self.val_get(self.hp, i) end
  def val_e(i) return self.val_get(self.he, i) end
  def val_v(i) return self.val_get(self.hv, i) end

  # Wertebereich [lo, hi] der Chart-Werte: lo <= 0, hi >= floor, damit die Achse nie entartet.
  # value_at(i) liefert den Rohwert (int) oder nil.
  def value_range(value_at, floor)
    var lo = 0
    var hi = floor
    for i:0..self.CH_N-1
      var v = value_at(i)
      if v == nil continue end
      if v < lo lo = v end
      if v > hi hi = v end
    end
    return [lo, hi]
  end

  # Achse mit runden Stufen: [lo, hi] auf ein Vielfaches von step erweitern, höchstens 4 Stufen.
  # steps: aufsteigende Kandidaten in der Einheit der Werte. 0 liegt immer auf einer Stufe.
  def nice_range(r, steps)
    var step = steps[-1]
    for c: steps
      if (r[1] - r[0]) <= 4 * c  step = c  break end
    end
    var lo = -((-r[0] + step - 1) / step) * step
    var hi = ((r[1] + step - 1) / step) * step
    return [lo, hi, step]
  end

  # Lineare y-Skala: Wert lo -> base (unten), hi -> base - h (oben). Liefert eine Funktion.
  # x-Position eines Werts i: linker Rand CH_X0 + i * bw, Mitte CH_X0 + (i + 0.5) * bw.
  def y_scale(lo, hi, base, h)
    return / v -> base - (v - lo) * h / (hi - lo)
  end

  # ---- Sensorbereich
  def web_sensor()
    if !spot_time_ok() return end
    try
      var now = spot_now()
      var key = spot_day(now)
      self.send_header(key, spot_slot(now), self.today_sums(key))
      tasmota.web_send(string.format("<div id='spotchart' data-v='%d'></div>", self.chart_gen))
      tasmota.web_send(self.legend_html)
      self.send_footer(now)
    except .. as e, m
      log("SPOT: web_sensor " + str(e) + " " + str(m), 2)
    end
  end

  # ---- Chart-Handler /spot.svg (siehe F3 oben)
  def web_add_handler()
    import webserver
    webserver.on("/spot.svg", /-> self.page_svg(), webserver.HTTP_GET)
  end

  def page_svg()
    import webserver
    try
      webserver.content_open(200, "image/svg+xml")
      if spot_time_ok()
        var now = spot_now()
        var start = self.chart_start(now)
        self.fill_values(start)
        self.send_svg(start, now)
      end
      webserver.content_close()
    except .. as e, m
      log("SPOT: page_svg " + str(e) + " " + str(m), 2)
    end
  end

  # Kopfzeilen oberhalb des Tasmota-Hauptmenüs. Tasmota rendert web_sensor() in der Tabelle #l1;
  # wir schliessen sie, machen #l1 zur Flex-Spalte und setzen unseren Block mit order:-1 davor.
  # send_footer() öffnet mit {t} wieder eine Tabelle für die restlichen Sensoren.
  def send_header(key, slot, sums)
    var pnow = self.store.price(key, slot)
    tasmota.web_send("</table><style>#l1{display:flex;flex-direction:column}</style><div style='order:-1;width:100%'>")
    tasmota.web_send("<table style='width:100%;font-size:1.25em;margin:4px 0 2px'>")
    tasmota.web_send(string.format("<tr><th>Spotpreis jetzt</th><td style='color:%s'>%s</td></tr>",
      self.COL_PRICE, pnow == nil ? "–" : string.format("%.1f Rp/kWh", pnow / 100.0)))
    tasmota.web_send(string.format("<tr><th>Einspeisung heute</th><td style='color:%s'>%.2f kWh</td></tr>", self.COL_ENERGY, sums[0]))
    tasmota.web_send(string.format("<tr><th>Vergütung heute</th><td style='color:%s'>%.2f CHF</td></tr>",
      sums[1] >= 0 ? self.COL_PAY : self.COL_COST, sums[1]))
    tasmota.web_send("</table>")
  end

  # Fusszeilen im Tasmota-Tabellenformat ({s} Name {m} Wert {e}), dann Trennlinie.
  def send_footer(now)
    tasmota.web_send("{t}")
    var pnext = self.store.price(spot_day(now + 3600), spot_slot(now + 3600))
    tasmota.web_send(string.format("{s}Nächste Stunde{m}%s{e}", pnext == nil ? "–" : string.format("%.1f Rp/kWh", pnext / 100.0)))
    tasmota.web_send(string.format("{s}Preise{m}%s{e}", self.last_fetch))
    tasmota.web_send(string.format("{s}Zähler Einspeisung{m}%s{e}",
      self.cnt == nil ? "–" : string.format("%.3f kWh", self.cnt)))
    if self.tz_warn != nil
      tasmota.web_send(string.format("{s}<span style='color:%s'>&#9888; Zeitzone</span>{m}<span style='color:%s'>%s</span>{e}",
        self.COL_COST, self.COL_COST, self.tz_warn))
    end
    tasmota.web_send("{s}App{m}v" + SPOT_VERSION + "{e}")
    tasmota.web_send(string.format("</table><hr style='border:0;border-top:1px solid %s;margin:8px 0'></div>{t}", self.COL_AXIS))
  end

  # ---- SVG
  # Beide Charts in einem SVG, damit Cursor und x-Achse gemeinsam sind. Jede Kurve ist eine
  # SVG-Gruppe id='s<k>' (siehe chart_curves).
  def send_svg(start, now)
    var er = self.nice_range(self.value_range(/ i -> self.val_e(i), 10), self.E_STEPS)    # 0.01 kWh
    var pr = self.nice_range(self.value_range(/ i -> self.val_p(i), 100), self.P_STEPS)   # 1/10000 CHF/kWh
    var vr = self.value_range(/ i -> self.val_v(i), 10000)     # 1e-6 CHF, mind. 0.01 CHF
    var py = self.y_scale(pr[0], pr[1], self.CH_Y_BASE, self.CH_H)
    var y0 = py(0)
    var ey = self.y_scale(0, er[1], y0, y0 - self.CH_Y_TOP)    # 0 kWh auf der 0-Rp-Linie
    var vy = self.y_scale(vr[0], vr[1], self.CV_Y_BASE, self.CV_H)
    self.send_svg_open(start)
    self.send_axes(ey, py, er, pr)
    self.send_bars("e", / i -> self.val_e(i), / i, v -> self.energy_color(i), ey)
    self.send_polyline("p", self.COL_PRICE, / i -> self.val_p(i), py)
    self.send_x_axis(start)
    self.send_pay_axes(vy, vr)
    self.send_bars("v", / i -> self.val_v(i), / i, v -> v < 0 ? self.COL_COST : self.COL_PAY, vy)
    self.send_now_marker("n", start, now)
    tasmota.web_send("</svg>")
  end

  # Einspeisung bei negativem Preis kostet: orange statt grün
  def energy_color(i)
    var p = self.val_p(i)
    return p != nil && p < 0 ? self.COL_NEG : self.COL_ENERGY
  end

  # Tagesbezeichnung "Do 11.06." für den Tag key (lokale Mitternacht; 1.1.1970 war ein Donnerstag)
  def day_label(key)
    return self.DAY_NAMES[(key / 86400 + 4) % 7] + " " + tasmota.strftime("%d.%m.", key)
  end

  # Öffnendes <svg>. Vertrag mit dem Cursor-Script (web_add_main_button): #spotsvg trägt
  # data-x0, data-bw (SVG-Einheiten), data-n (Anzahl Werte), data-m (Minuten pro Wert), data-y2
  # (Unterkante des Cursor-Bands), data-d (Tagesbezeichnungen) und data-p / data-e / data-v (Werte oder '-').
  # Das Script zeigt Zeit und jeden vorhandenen Wert: data-p Rp/kWh, data-e kWh, data-v CHF.
  def send_svg_open(start)
    tasmota.web_send(string.format("<svg id='spotsvg' viewBox='0 -8 340 254' style='width:100%%;display:block;margin:24px 0 6px' "
      "xmlns='http://www.w3.org/2000/svg' data-x0='%.0f' data-bw='%.4f' data-n='%d' data-m='%d' data-y2='%.0f'",
      self.CH_X0, self.bw, self.CH_N, self.CH_MIN, self.CV_Y_BASE))
    var d = []
    for k:0..self.CH_DAYS-1 d.push(self.day_label(start + k * 86400)) end
    tasmota.web_send(" data-d='" + d.concat(",") + "'")
    self.send_data_attr("p", / i -> self.val_p(i))
    self.send_data_attr("e", / i -> self.val_e(i))
    self.send_data_attr("v", / i -> self.val_v(i))
    tasmota.web_send(">")
  end

  # Ein Attribut data-<name>='w0,w1,...' mit allen Werten ('-' = keiner). In Häppchen von
  # CH_SEND_EVERY Werten gesendet, damit nie die ganze Liste als String im RAM liegt.
  def send_data_attr(name, value_at)
    var s = " data-" + name + "='"
    for i:0..self.CH_N-1
      var v = value_at(i)
      s += (v == nil ? "-" : str(v)) + (i < self.CH_N-1 ? "," : "'")
      if i % self.CH_SEND_EVERY == self.CH_SEND_EVERY - 1
        tasmota.web_send(s)
        s = ""
      end
    end
  end

  # Gitter und Preisachse rechts in runden Stufen (nice_range), Nulllinie, kWh-Achse links,
  # Einheiten oben. Weitere Achsen nur nach Rückfrage (AGENTS.md).
  def send_axes(ey, py, er, pr)
    var x0 = self.CH_X0
    var x1 = self.CH_X0 + self.CH_W
    var y0 = py(0)
    var s = ""
    if pr[0] < 0
      s += string.format("<rect x='%.0f' y='%.1f' width='%.0f' height='%.1f' fill='%s' fill-opacity='.12'/>", x0, y0, self.CH_W, self.CH_Y_BASE - y0, self.COL_COST)
      s += string.format("<text x='%.0f' y='%.0f' fill='%s' font-size='8'>negativer Preis</text>", x0 + 4, self.CH_Y_BASE - 4, self.COL_COST)
    end
    var p = pr[0]
    while p <= pr[1]
      s += string.format("<line x1='%.0f' y1='%.1f' x2='%.0f' y2='%.1f' stroke='%s' stroke-width='0.5'/>", x0, py(p), x1, py(p), self.COL_GRID)
      s += string.format("<text x='%.0f' y='%.1f' fill='%s' font-size='10'>%.0f</text>", x1 + 4, py(p) + 3.5, self.COL_PRICE, p / 100.0)
      p += pr[2]
    end
    s += string.format("<line x1='%.0f' y1='%.1f' x2='%.0f' y2='%.1f' stroke='%s' stroke-width='0.7'/>", x0, py(0), x1, py(0), self.COL_ZERO)
    var e = 0
    while e <= er[1]
      s += string.format("<text x='%.0f' y='%.1f' fill='%s' font-size='10' text-anchor='end'>%s</text>", x0 - 4, ey(e) + 3.5, self.COL_ENERGY,
        e == 0 ? "0" : string.format(er[2] % 10 == 0 ? "%.1f" : "%.2f", e / 100.0))
      e += er[2]
    end
    s += string.format("<text x='%.0f' y='4' fill='%s' font-size='8' text-anchor='end'>kWh</text>", x0 - 4, self.COL_ENERGY)
    s += string.format("<text x='%.0f' y='4' fill='%s' font-size='8'>Rp.</text>", x1 + 4, self.COL_PRICE)
    tasmota.web_send(s)
  end

  # Unteres Chart: Titel, Summe über alle Werte, Achse links (Max, 0, Min), Nulllinie, Hinweis
  # bei negativen Werten.
  def send_pay_axes(vy, vr)
    var x0 = self.CH_X0
    var x1 = self.CH_X0 + self.CH_W
    var sum = 0.0
    for i:0..self.CH_N-1
      var v = self.val_v(i)
      if v != nil sum += v end
    end
    var s = string.format("<text x='%.0f' y='%.0f' font-size='10'><tspan fill='%s' font-weight='bold'>Vergütung</tspan>"
      "<tspan fill='%s' font-size='8'> CHF/¼h</tspan></text>", x0, self.CV_Y_TOP - 8, self.COL_PAY, self.COL_AXIS)
    s += string.format("<text x='%.0f' y='%.0f' fill='#fff' font-size='10' text-anchor='end'>&#931; %.2f CHF</text>", x1, self.CV_Y_TOP - 8, sum / 1000000.0)
    for v: vr[0] < 0 ? [vr[1], 0, vr[0]] : [vr[1], 0]
      s += string.format("<text x='%.0f' y='%.1f' fill='%s' font-size='9' text-anchor='end'>%.2f</text>", x0 - 4, vy(v) + 3, v < 0 ? self.COL_COST : self.COL_PAY, v / 1000000.0)
    end
    s += string.format("<line x1='%.0f' y1='%.1f' x2='%.0f' y2='%.1f' stroke='%s' stroke-width='0.7'/>", x0, vy(0), x1, vy(0), self.COL_ZERO)
    if vr[0] < 0
      s += string.format("<text x='%.0f' y='%.0f' fill='%s' font-size='8'>negativ = Einspeisung kostet</text>", x0, self.CV_Y_BASE + 10, self.COL_COST)
    end
    tasmota.web_send(s)
  end

  # Balken pro Wert in der Gruppe id='s<cid>': ab der Nulllinie y_of(0) nach oben bzw. unten.
  # value_at(i) -> Rohwert oder nil (kein Balken), color_at(i, v) -> Farbe.
  # Pfade pro Farbe, jeder Balken ein dicker Strich "M x y0 V y" (stroke-width = Balkenbreite):
  # 16 statt 67 Byte und 2 statt 4 Zahlen pro Balken (ein <rect> kostete auf dem C3 1.5 ms).
  # 192 Balken ergäben ~3 kB pro Pfad: ab PATH_MAX Byte wird der Pfad gesendet und ein neuer begonnen.
  def send_bars(cid, value_at, color_at, y_of)
    var bw = self.bw
    var y0 = y_of(0)
    var y0s = string.format("%.1f", y0)
    var paths = {}                                   # Farbe -> Pfaddaten, noch nicht gesendet
    tasmota.web_send(string.format("<g id='s%s' fill='none' stroke-width='%.2f'>", cid, bw * 0.8))
    for i:0..self.CH_N-1
      var v = value_at(i)
      if v == nil continue end
      var y = y_of(v)
      if v >= 0 && y > y0 - 0.3 y = y0 - 0.3 end     # mindestens ein sichtbarer Strich
      if v < 0 && y < y0 + 0.3 y = y0 + 0.3 end
      var c = color_at(i, v)
      var d = paths.find(c, "") + string.format("M%.1f %sV%.1f", self.CH_X0 + (i + 0.5) * bw, y0s, y)
      if size(d) >= self.PATH_MAX
        tasmota.web_send(string.format("<path stroke='%s' d='%s'/>", c, d))
        d = ""
      end
      paths[c] = d
    end
    for c: paths.keys()
      if paths[c] != "" tasmota.web_send(string.format("<path stroke='%s' d='%s'/>", c, paths[c])) end
    end
    tasmota.web_send("</g>")
  end

  # Eine Kurve als Treppenlinie in der Gruppe id='s<cid>': jeder Wert waagrecht über seine Breite
  # (diskrete ¼-h-Preise). value_at(i) -> Rohwert oder nil, y_of(wert)
  # -> SVG-y. Bei nil endet die Polyline, die nächste beginnt beim nächsten Wert (Lücke). Nach je
  # CH_SEND_EVERY Werten wird gesendet, der String bleibt klein. attrs: weitere SVG-Attribute als
  # String, z.B. "stroke-dasharray='4,2'" (weglassen oder nil = keine).
  def send_polyline(cid, color, value_at, y_of, attrs)
    if attrs == nil attrs = "" end
    var s = string.format("<g id='s%s'>", cid)
    var bw = self.bw
    var open_line = false
    for i:0..self.CH_N-1
      var v = value_at(i)
      if v == nil
        if open_line
          s += "'/>"
          open_line = false
        end
        continue
      end
      if !open_line
        s += string.format("<polyline fill='none' stroke='%s' stroke-width='1.5'%s points='", color, attrs)
        open_line = true
      end
      var x = self.CH_X0 + i * bw
      var y = y_of(v)
      s += string.format("%.1f,%.1f %.1f,%.1f ", x, y, x + bw, y)
      if i % self.CH_SEND_EVERY == self.CH_SEND_EVERY - 1
        tasmota.web_send(s)
        s = ""
      end
    end
    if open_line s += "'/>" end
    tasmota.web_send(s + "</g>")
  end

  # Gestrichelte Marke "jetzt" in beiden Charts.
  def send_now_marker(cid, start, now)
    var xn = self.CH_X0 + (now - start) * self.bw / (self.CH_MIN * 60)
    if xn < self.CH_X0 || xn > self.CH_X0 + self.CH_W return end
    var s = string.format("<g id='s%s' stroke='%s' stroke-dasharray='3,2'>", cid, self.COL_NOW)
    s += string.format("<line x1='%.1f' y1='%.0f' x2='%.1f' y2='%.0f'/>", xn, self.CH_Y_TOP, xn, self.CH_Y_BASE)
    s += string.format("<line x1='%.1f' y1='%.0f' x2='%.1f' y2='%.0f'/>", xn, self.CV_Y_TOP, xn, self.CV_Y_BASE)
    s += string.format("<text x='%.1f' y='%.0f' fill='%s' stroke='none' font-size='7' text-anchor='middle'>jetzt</text></g>", xn, self.CH_Y_TOP - 3, self.COL_NOW)
    tasmota.web_send(s)
  end

  # Grundlinie, Marken 00/06/12/18, Tagesgrenzen gestrichelt über beide Charts, Tagesbezeichnung.
  def send_x_axis(start)
    var x0 = self.CH_X0
    var y = self.CH_Y_BASE
    var dw = self.CH_W / self.CH_DAYS                # Breite eines Tages
    var s = string.format("<line x1='%.0f' y1='%.0f' x2='%.0f' y2='%.0f' stroke='%s'/>", x0, y, x0 + self.CH_W, y, self.COL_AXIS)
    for d:0..self.CH_DAYS-1
      var x = x0 + d * dw
      if d > 0                                       # nicht durch die Beschriftung, darum zwei Stücke
        s += string.format("<line x1='%.1f' y1='%.0f' x2='%.1f' y2='%.0f' stroke='%s' stroke-dasharray='2,3'/>", x, self.CH_Y_TOP, x, self.CH_Y_BASE, self.COL_AXIS)
        s += string.format("<line x1='%.1f' y1='%.0f' x2='%.1f' y2='%.0f' stroke='%s' stroke-dasharray='2,3'/>", x, self.CV_Y_TOP, x, self.CV_Y_BASE, self.COL_AXIS)
      end
      for h: [0, 6, 12, 18]
        var xh = x + h * dw / 24
        s += string.format("<text x='%.1f' y='%.0f' fill='%s' font-size='9' text-anchor='middle'>%02d</text>", xh, y + 11, self.COL_AXIS, h)
      end
      s += string.format("<text x='%.1f' y='%.0f' fill='#fff' font-size='10' text-anchor='middle'>%s</text>", x + dw / 2, y + 24, self.day_label(start + d * 86400))
    end
    tasmota.web_send(s)
  end

  # ---- Cursor-Script
  # Cursor-Band (halbtransparente Spalte über den Wert, mind. 2 Einheiten breit) mit Werten beim
  # Überfahren/Antippen des Charts. Das Script steht ausserhalb des Sensorbereichs
  # (web_add_main_button rendert unterhalb der Sensoren) und läuft einmal pro Seitenaufruf; im
  # Sensorbereich liefe es nie, weil Tasmota den per AJAX ersetzt. Ablauf:
  #   1. bei jeder Mausbewegung das aktuelle #spotsvg suchen (nach jedem Refresh ein neues Element)
  #   2. einmal eine Gruppe <g id='cur'> mit Band und Text anhängen
  #   3. Mausposition -> SVG-x -> Wert i (data-x0, data-bw, data-n)
  #   4. Zeit aus i und data-m (mit Tag aus data-d, falls vorhanden), dazu jeder vorhandene Wert:
  #      data-p Rp/kWh, data-e kWh, data-v CHF. Neue Werte brauchen nur ihr data-Attribut.
  #   5. Chart-Lader c(): nach jedem AJAX-Refresh (MutationObserver auf #l1) das gemerkte SVG in den
  #      leeren Platzhalter #spotchart setzen; hat sich data-v geändert, /spot.svg holen und einsetzen
  #      (ein Fehlschlag setzt V zurück, der nächste Refresh versucht es erneut)
  #   6. danach letzte Mausposition erneut anwenden
  # Gleich in allen Ausbaustufen. Der String ist absichtlich kompakt; Änderungen nur mit Test im Browser.
  def web_add_main_button()
    import webserver
    webserver.content_send(string.format("<script>(function(){var N='http://www.w3.org/2000/svg',L=null;"
      "function f(ev){var s=document.getElementById('spotsvg');if(!s)return;var d=s.dataset;"
      "var g=s.getElementById('cur');if(!g){g=document.createElementNS(N,'g');g.id='cur';"
      "g.innerHTML=\"<rect y='10' height='\"+(d.y2-10)+\"' fill='#fff' fill-opacity='.2' pointer-events='none'/><text x='170' y='-1' font-size='9' fill='#fff' text-anchor='middle'></text>\";s.appendChild(g);}"
      "var t=ev.touches?ev.touches[0]:ev;L={clientX:t.clientX,clientY:t.clientY};"
      "var el=document.elementFromPoint(t.clientX,t.clientY);if(!el||!el.closest('#spotsvg')){g.style.display='none';return;}"
      "var r=s.getBoundingClientRect(),x=(t.clientX-r.left)*340/r.width,x0=+d.x0,bw=+d.bw,i=Math.floor((x-x0)/bw);"
      "if(i<0||i>=+d.n){g.style.display='none';return;}g.style.display='';"
      "var xc=x0+(i+.5)*bw,w=Math.max(bw,2),l=g.firstChild,tx=g.lastChild;l.setAttribute('x',xc-w/2);l.setAttribute('width',w);"
      "function a(k){return d[k]?d[k].split(',')[i]:'-'}var p=a('p'),e=a('e'),v=a('v'),mm=i*d.m;"
      "var h=(d.d?d.d.split(',')[Math.floor(mm/1440)]+' ':'')+('0'+Math.floor(mm%%1440/60)).slice(-2)+':'+('0'+mm%%60).slice(-2);"
      "tx.innerHTML=h+'  <tspan fill=\"%s\">'+(p=='-'?'–':(p/100).toFixed(1)+' Rp/kWh')+'</tspan>'"
      "+(e=='-'?'':' · <tspan fill=\"%s\">'+(e/100).toFixed(2)+' kWh</tspan>')"
      "+(v=='-'?'':' · <tspan fill=\"'+(v<0?'%s':'%s')+'\">'+(v/1e6).toFixed(3)+' CHF</tspan>');}"
      "document.addEventListener('mousemove',f);document.addEventListener('touchstart',f,{passive:true});document.addEventListener('touchmove',f,{passive:true});"
      "var V=null,S='';function c(){var d=document.getElementById('spotchart');if(!d)return;if(S&&!d.firstChild)d.innerHTML=S;"
      "if(d.dataset.v!==V){V=d.dataset.v;fetch('spot.svg').then(function(r){if(!r.ok)throw 0;return r.text()}).then(function(t){S=t;"
      "var e=document.getElementById('spotchart');if(e)e.innerHTML=S;if(L)f(L);}).catch(function(){V=null});}if(L)f(L);}c();"
      "var l1=document.getElementById('l1');if(l1)new MutationObserver(c).observe(l1,{childList:true});})();</script>",
      self.COL_PRICE, self.COL_ENERGY, self.COL_COST, self.COL_PAY))
  end

  # Telemetrie (tele/SENSOR, Status 10): ERWEITERUNGSPUNKT Bonus Shelly/MQTT (Drittsysteme)
  def json_append()
    if !spot_time_ok() return end
    var now = spot_now()
    var key = spot_day(now)
    var p = self.store.price(key, spot_slot(now))
    var sums = self.today_sums(key)
    tasmota.response_append(string.format(',"Spot":{"Price":%s,"EnergyToday":%.2f,"RevenueToday":%.2f}',
      p == nil ? "null" : string.format("%.4f", p / 10000.0), sums[0], sums[1]))
  end

  def save_before_restart()
    persist.save()
  end
end

# ============================ Start ====================================
# Erneutes load("spot") (Entwicklung): alte Instanz abmelden, sonst doppelte UI/Crons.
import global
var spot_reload = global.contains("spot") && global.spot != nil   # strict: kein direkter Zugriff auf undeklariertes `spot`
if spot_reload
  tasmota.remove_driver(global.spot)
  tasmota.remove_cron("spot_q")
  tasmota.remove_cron("spot_h")
  tasmota.remove_timer("spot_t")
  tasmota.remove_timer("spot_f")
end
spot = SpotApp(spot_cfg)
tasmota.add_driver(spot)
# web_add_handler ruft Tasmota nur beim Start des Webservers auf. Beim Neuladen (load("spot"))
# die Route /spot.svg selbst auf die neue Instanz umhängen, sonst liefert die alte App das Chart
# und bleibt im Speicher.
if spot_reload spot.web_add_handler() end
tasmota.add_cmd("SpotPrices", /c, i, p -> spot.cmd_prices(c, i, p))
tasmota.add_cmd("SpotFetch",  /c, i, p -> spot.cmd_fetch(c, i, p))
tasmota.add_cmd("SpotTick",   /c, i, p -> spot.cmd_tick(c, i, p))
tasmota.add_cmd("SpotStatus", /c, i, p -> spot.cmd_status(c, i, p))
log(string.format("SPOT: v%s geladen, heap_free=%d kB", SPOT_VERSION, tasmota.memory("heap_free")), 2)
