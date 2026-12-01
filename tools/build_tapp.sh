#!/bin/sh
# build_tapp.sh – Referenz-App (app/steps/spot_4.be) als Tasmota-App dist/spot.tapp packen.
#   tools/build_tapp.sh [ausgabe-ordner]     (Standard: dist)
# Die App liest den echten Smart Meter; einen Simulator gibt es nur im Emulator (emulator/).
#
# Kompakt: spot.be kommt ohne Kommentare, Leerzeilen und Einrückung ins Paket (emulator/minify_be.py,
# ~46 -> ~27 kB; Tasmota liest das .tapp unkomprimiert). Zeilennummern in Fehlermeldungen gibt es
# auf dem Gerät ohnehin nicht (BE_DEBUG_SOURCE_FILE 0).
# Prüfung: Original und kompakte Fassung mit dem Berry-Compiler aus Tasmota 15.3 übersetzen
# (emulator/bytecode.be); der Bytecode muss Byte für Byte gleich sein, sonst bricht das Skript ab.
# Berry: $BERRY, sonst `berry` im PATH, sonst das Emulator-Image (docker compose build emulator).
#
# Tasmota liest nur unkomprimierte Archive, deshalb zip -0. Fester Dateiname ohne Version:
# ein Update überschreibt die alte Datei auf dem Gerät, sonst liefen zwei Fassungen parallel.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-dist}
case "$out" in /*) ;; *) out="$root/$out" ;; esac
src="$root/app/steps/spot_4.be"
version=$(cat "$root/VERSION")

tmp=$(mktemp -d "$root/.tapp.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
rel=${tmp#"$root"/}
mkdir -p "$out" "$tmp/orig" "$tmp/kompakt" "$tmp/pkg"

# --- 1. kompakte Fassung
cp "$src" "$tmp/orig/spot.be"
python3 -I "$root/emulator/minify_be.py" "$src" "$tmp/kompakt/spot.be" \
  "# spot.be v$version kompakt, Quelltext mit Kommentaren: github.com/jluthiger/gplug-workshop"

# --- 2. Prüfung über den Bytecode (gleicher Dateiname spot.be, damit nur der Code zählt)
if [ -n "${BERRY:-}" ] || command -v berry >/dev/null 2>&1; then
  bec() {
    (cd "$tmp/$1" && "${BERRY:-berry}" -g -m "$root/emulator/mock" "$root/emulator/bytecode.be" "$root/emulator/mock" spot.be spot.bec)
  }
elif docker image inspect gplug-workshop-emulator >/dev/null 2>&1; then
  bec() {
    docker run --rm -v "$root":/r -w "/r/$rel/$1" gplug-workshop-emulator \
      berry -g -m /r/emulator/mock /r/emulator/bytecode.be /r/emulator/mock spot.be spot.bec
  }
else
  echo "FEHLER: kein Berry-Compiler (BERRY=..., berry im PATH oder 'docker compose build emulator')" >&2
  exit 1
fi
bec orig
bec kompakt
cmp -s "$tmp/orig/spot.bec" "$tmp/kompakt/spot.bec" \
  || { echo "FEHLER: kompakte Fassung ergibt anderen Bytecode als $src" >&2; exit 1; }
echo "OK  kompakt $(wc -c < "$src" | tr -d ' ') -> $(wc -c < "$tmp/kompakt/spot.be" | tr -d ' ') Byte, Bytecode gleich"

# --- 3. Paket
cp "$root/LICENSE" "$root/VERSION" "$tmp/kompakt/spot.be" "$tmp/pkg/"
cat > "$tmp/pkg/autoexec.be" <<'BE'
# autoexec.be im .tapp – Tasmota führt sie beim Start aus.
# tasmota.wd = Pfad des Archivs, z.B. "/spot.tapp#".
load(tasmota.wd + "spot.be")
BE
rm -f "$out/spot.tapp"
(cd "$tmp/pkg" && zip -q -0 -X -D "$out/spot.tapp" autoexec.be spot.be VERSION LICENSE)
[ "$(unzip -Zv "$out/spot.tapp" | grep -c 'compression method: *none (stored)')" = 4 ] \
  || { echo "FEHLER: spot.tapp enthält komprimierte Dateien" >&2; exit 1; }
echo "OK  $out/spot.tapp ($(wc -c < "$out/spot.tapp" | tr -d ' ') Byte)"
