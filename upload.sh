#!/bin/sh
# upload.sh – Dateien in den gPlug-Emulator laden, Grösse prüfen, danach BrRestart.
#   ./upload.sh app/spot.be [weitere Dateien...]   neuer Build (Emulator: alte .be-Dateien weg,
#                                                   app/autoexec.be kommt automatisch mit)
#   ./upload.sh --no-restart app/hello_agent.be     Datei zum aktuellen Build dazu, kein BrRestart
# Ziel: gPlug-Emulator; Ausnahme Umgebungsvariable GPLUG oder Datei .gplug (IP oder emu).
set -eu

dev="${GPLUG:-}"
[ -z "$dev" ] && [ -f "$(dirname "$0")/.gplug" ] && dev=$(tr -d ' \r\n' < "$(dirname "$0")/.gplug")
# Standard: gPlug-Emulator (docker compose up -d emulator). Auf den echten gPlug lädt der Mensch
# aus dem Bedienfeld (http://localhost:8080/emu). GPLUG/.gplug mit IP nur für die Kursleitung.
[ -z "$dev" ] && dev=emu
if [ "$dev" = "emu" ]; then
  if getent hosts emulator >/dev/null 2>&1; then dev="emulator:8080"          # Agent-Container im Netz gplug-emu
  elif [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then dev="host.docker.internal:${EMU_PORT:-8080}"
  else dev="localhost:${EMU_PORT:-8080}"; fi
fi
H="http://$dev"

restart=1
if [ "${1:-}" = "--no-restart" ]; then restart=0; shift; fi
[ $# -eq 0 ] && { echo "Aufruf: $0 [--no-restart] <datei> [...]" >&2; exit 2; }

# Emulator: jeder Upload mit BrRestart ist ein neuer Build. Die Dateien des vorherigen Builds
# verschwinden; was dann im Emulator liegt, überträgt der Mensch mit "Auf gPlug hochladen".
emu=0
curl -s -m 3 -o /dev/null -f "$H/emu/api/gen" && emu=1
if [ $emu -eq 1 ] && [ $restart -eq 1 ]; then
  auto="$(dirname "$0")/app/autoexec.be"
  mit=1
  for f in "$@"; do [ "$(basename "$f")" = "autoexec.be" ] && mit=0; done
  [ $mit -eq 1 ] && [ -f "$auto" ] && set -- "$@" "$auto"
fi

for f in "$@"; do
  [ -f "$f" ] || { echo "FEHLER: $f nicht gefunden" >&2; exit 1; }
  case "$(basename "$f")" in
    persist.be|path.be|webserver.be|desktop_harness.be)
      echo "FEHLER: $f ist ein Desktop-Stub und gehört nicht aufs Gerät" >&2; exit 1 ;;
  esac
done

# Upload-Modus Datei (nach jedem Neustart nötig, sonst wird der Upload als Firmware behandelt)
curl -s -m 10 -o /dev/null "$H/ufsd" || { echo "FEHLER: $H nicht erreichbar" >&2; exit 1; }

if [ $emu -eq 1 ] && [ $restart -eq 1 ]; then
  curl -s -m 10 -o /dev/null -f -X POST "$H/emu/api/build/neu" \
    || { echo "FEHLER: Emulator konnte den alten Build nicht entfernen" >&2; exit 1; }
  echo "OK  neuer Build im Emulator (vorherige Dateien entfernt)"
fi

for f in "$@"; do
  name=$(basename "$f")
  code=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -F "ufsu=@$f" "$H/ufsu")
  [ "$code" = "200" ] || { echo "FEHLER: Upload $name HTTP $code" >&2; exit 1; }
  want=$(wc -c < "$f" | tr -d ' ')
  got=$(curl -s -m 10 -G "$H/cm" \
    --data-urlencode "cmnd=Br var f=open(\"/$name\") var n=f.size() f.close() return n" \
    | sed -n 's/.*"Br":"\([0-9]*\)".*/\1/p')
  [ "$got" = "$want" ] || { echo "FEHLER: $name auf Gerät $got Byte, lokal $want Byte" >&2; exit 1; }
  echo "OK  /$name ($want Byte)"
done

if [ $restart -eq 1 ]; then
  curl -s -m 15 -o /dev/null "$H/cm?cmnd=BrRestart"
  echo "OK  BrRestart – jetzt ./log.sh lesen"
  # Jeder BrRestart-Zyklus kostet ~1 kB Heap, der erst ein Neustart zurückgibt (Tasmota 15.3).
  # Unter MIN_HEAP kB (Standard 100) wird das Gerät neu gestartet, sonst scheitern TLS-Abrufe.
  # Erst nach dem ersten Preis-Abruf messen (TLS belegt kurz ~20 kB)
  sleep 12
  heap=$(curl -s -m 10 -G "$H/cm" --data-urlencode 'cmnd=Br tasmota.gc() return tasmota.memory("heap_free")' \
    | sed -n 's/.*"Br":"\([0-9]*\)".*/\1/p')
  if [ $emu -eq 1 ]; then
    # Emulator: Heap ist nur eine Schätzung (Desktop-Berry), kein Neustart nötig
    echo "OK  heap_free ~${heap} kB (Emulator-Schätzung, verbindlich ist nur der Wert auf dem gPlug)"
    echo "    Auf den gPlug lädt der Mensch im Bedienfeld: http://localhost:${EMU_PORT:-8080}/emu"
  elif [ -n "$heap" ] && [ "$heap" -lt "${MIN_HEAP:-100}" ]; then
    echo "!!  heap_free ${heap} kB < ${MIN_HEAP:-100} kB: Gerät wird neu gestartet (Restart 1), ca. 20 s"
    curl -s -m 10 -o /dev/null "$H/cm?cmnd=Restart%201"
    sleep 12
    i=0
    until curl -s -m 3 -o /dev/null "$H/cm?cmnd=Status%2011"; do
      i=$((i + 1)); [ $i -ge 20 ] && { echo "FEHLER: Gerät nach Neustart nicht erreichbar" >&2; exit 1; }
      sleep 2
    done
    sleep 12
    heap=$(curl -s -m 10 -G "$H/cm" --data-urlencode 'cmnd=Br tasmota.gc() return tasmota.memory("heap_free")' \
      | sed -n 's/.*"Br":"\([0-9]*\)".*/\1/p')
    echo "OK  Neustart fertig, heap_free ${heap} kB – ./log.sh lesen"
  else
    echo "OK  heap_free ${heap} kB"
  fi
fi
