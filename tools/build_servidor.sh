#!/usr/bin/env bash
# Builds build/servidor/SERVIDOR.PRG (servidor/, cc65): the C64 side of
# tools/c64sd.py. CC65_HOME: default D:/cc65
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export CC65_HOME=${CC65_HOME:-/d/cc65}
export PATH="$CC65_HOME/bin:$PATH"
OUT="$ROOT/build/servidor"; mkdir -p "$OUT"
cd "$ROOT/servidor"
for c in servidor ../menu/lib/sdcard; do
  cc65 -t c64 -Os -r -I ../menu -o "$OUT/$(basename $c).s" $c.c
  ca65 -t c64 -o "$OUT/$(basename $c).o" "$OUT/$(basename $c).s"
done
for c in fs shell; do                   # ASCII strings
  cc65 -t none -Os -r -Cl -o "$OUT/$c.s" $c.c
  ca65 -t none -o "$OUT/$c.o" "$OUT/$c.s"
done
for s in srv ../menu/lib/spi; do
  ca65 -t c64 -o "$OUT/$(basename $s).o" $s.s
done
ld65 -t c64 -m "$OUT/servidor.map" -o "$OUT/SERVIDOR.PRG" \
  "$OUT"/{servidor,srv,fs,shell,sdcard,spi}.o c64.lib
ls -l "$OUT/SERVIDOR.PRG"
grep -E "^(CODE|BSS) " "$OUT/servidor.map"   # BSS below $6000: see 'P'
