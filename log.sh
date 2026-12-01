#!/bin/sh
# log.sh – letzte Zeilen der Tasmota-Konsole (Emulator) holen.
#   ./log.sh        letzte 40 Zeilen, ohne periodische SENSOR/STATE-Telemetrie
#   ./log.sh 100    letzte 100 Zeilen
#   ./log.sh -a     alles, ungefiltert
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

n=40 all=0
case "${1:-}" in
  -a) all=1 ;;
  '') ;;
  *)  n=$1 ;;
esac

# /cs?c2=0 liefert "<index>}1<reset>}1<zeilen...>}1" (Web-Konsole von Tasmota)
raw=$(curl -s -m 10 "http://$dev/cs?c2=0") || { echo "FEHLER: http://$dev nicht erreichbar" >&2; exit 1; }
lines=$(printf '%s\n' "$raw" | sed -e '1s/^[0-9]*}1[0-9]*}1//' -e '$s/}1$//')

if [ $all -eq 1 ]; then
  printf '%s\n' "$lines"
else
  printf '%s\n' "$lines" | grep -Ev 'RSL: (SENSOR|STATE) = ' | tail -n "$n"
fi
