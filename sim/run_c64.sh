#!/usr/bin/env bash
# Whole-system simulation (sim/tb_c64.vhd) with GHDL (msys2 ucrt64).
#   sim/run_c64.sh [flash image] [ms]
#   e.g. FASTBOOT=1 sim/run_c64.sh build/flash/c64_flash.bin 300
#   (the flash image is only used with ROMS_IN_BSRAM = false)
# Output: build/sim/c64/run.log (boot state + screen every 10 ms) and
#         build/sim/c64/frame.ppm (last full HDMI frame).
set -euo pipefail
export PATH=/c/msys64/ucrt64/bin:$PATH
ROOT=$(cd "$(dirname "$0")/.." && pwd)
IMG=$(cd "$(dirname "${1:-$ROOT/build/flash/c64_flash.bin}")" && pwd)/$(basename "${1:-c64_flash.bin}")
SIM_MS=${2:-50}
OUT="${OUT:-$ROOT/build/sim/c64}"; mkdir -p "$OUT"; cd "$OUT"
# ROMs: the design reads them from c64_roms_pkg (BSRAM, tools/make_roms.py).
# FASTBOOT=1 compiles instead a copy with the KERNAL RAM test (RAMTAS, ~2 s)
# starting at page $9F (LDA #$03 at $FD68 -> LDA #$9E): same detected memory
# size, boot in ~0.1 s. Needs ROMS=dir with the three VICE ROM files.
ROMPKG="$ROOT/src/c64/c64_roms_pkg.vhd"
if [ "${FASTBOOT:-0}" = 1 ]; then
  R=${ROMS:-/d/Emuladores/C64/SDL2VICE-3.9-win64/C64}
  python -I "$ROOT/tools/make_roms.py" --fastboot --basic "$R/basic-901226-01.bin"     --kernal "$R/kernal-901227-03.bin" --chargen "$R/chargen-901225-01.bin"     -o "$OUT/c64_roms_pkg.vhd"
  ROMPKG="$OUT/c64_roms_pkg.vhd"
fi
F="--std=08 -frelaxed -fsynopsys"
# real sources minus the PSRAM channel (model) and the Gowin-only top
FILES=$(cd "$ROOT" && find src -name '*.vhd' ! -path 'src/sound/netsid/*' \
          ! -name psram_chan.vhd ! -name tn9k_c64_top.vhd ! -name gw_rpll.vhd \
          ! -name hdmi_phy.vhd ! -name c64_roms_pkg.vhd | sed "s#^#$ROOT/#")
rm -f work-obj08.cf
ghdl -i $F "$ROOT/sim/psram_chan_model.vhd" "$ROOT"/sim/stubs/*.vhd "$ROMPKG" $FILES "$ROOT/sim/tb_c64.vhd"
ghdl -m $F -O2 tb_c64
ghdl -r $F tb_c64 -gIMAGE="$IMG" -gSIM_MS="$SIM_MS" -gNTSC="${NTSC:-0}" -gCAP="$OUT/frame.ppm" \
  -gTRACE="${TRACE:-0}" --ieee-asserts=disable 2>&1 | tee run.log
