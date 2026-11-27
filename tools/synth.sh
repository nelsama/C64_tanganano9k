#!/usr/bin/env bash
# Synthesis (and optionally place & route + bitstream) with GowinSynthesis.
#
#   [PNR=1] tools/synth.sh [name] [9k|18k]
#
#   name    output dir under build/ (default: c64)
#   9k      GW1NR-LV9QN88PC6/I5 (Tang Nano 9K, real target)
#   18k     GW2AR-LV18QN88C8/I7 (only for the per-module breakdown when the
#           design does not fit the 9K)
#   PNR=1   place & route with src/board/tn9k_c64.cst / .sdc,
#           bitstream: build/<name>/impl/pnr/c64.fs
#   PLACE_OPT / ROUTE_OPT   Gowin -place_option (default 2: needed to meet
#           timing with the FPGA ~99 % full) / -route_option (default 0)
#
# Sources: every .vhd under src/ except src/sound/netsid (alternative SID,
# not built) and the Verilog of src/c64 (CIA, SID).
set -euo pipefail
GW_SH=${GW_SH:-/c/Gowin/Gowin_V1.9.12.03_x64/IDE/bin/gw_sh.exe}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
NAME=${1:-c64}
case "${2:-9k}" in
  9k)  DEV="GW1NR-LV9QN88PC6/I5" ;;
  18k) DEV="GW2AR-LV18QN88C8/I7" ;;
  *)   echo "unknown device '$2'" >&2; exit 2 ;;
esac
TOP=${TOP:-tn9k_c64_top}
PNR=${PNR:-0}
OUT="$ROOT/build/$NAME"; rm -rf "$OUT"; mkdir -p "$OUT"
WR=$(cd "$ROOT" && pwd -W)
{
  echo "set_device $DEV -device_version C"
  (cd "$ROOT" && find src -name '*.vhd' ! -path 'src/sound/netsid/*' | sort) |
    while read -r f; do echo "add_file -type vhdl $WR/$f"; done
  (cd "$ROOT" && find src/c64 -name '*.v' -o -name '*.sv' | sort) |
    while read -r f; do echo "add_file -type verilog $WR/$f"; done
  echo "set_option -top_module $TOP"
  echo "set_option -vhdl_std vhd2008"
  echo "set_option -verilog_std sysv2017"
  echo "set_option -output_base_name c64"
  if [ "$PNR" = 1 ]; then
    echo "add_file -type cst $WR/src/board/tn9k_c64.cst"
    echo "add_file -type sdc $WR/src/board/tn9k_c64.sdc"
    echo "set_option -use_mspi_as_gpio 1"
    echo "set_option -timing_driven 1"
    echo "set_option -place_option ${PLACE_OPT:-2}"
    echo "set_option -route_option ${ROUTE_OPT:-0}"
    echo "run all"
  else
    echo "run syn"
  fi
} > "$OUT/syn.tcl"
cd "$OUT"; set +e; "$GW_SH" syn.tcl > syn.out 2>&1; rc=$?; set -e
grep -E '^ERROR' syn.out | head -30 || true
RPT=impl/gwsynthesis/c64_syn.rpt.html
if [ -f "$RPT" ]; then
  sed -e 's/<[^>]*>/\n/g' "$RPT" | sed 's/&nbsp//g' | grep -v '^\s*$' |
    grep -A1 -E '^\s*(Logic|Register|BSRAM)\s*$' | grep '/' | tr -s ' ' |
    paste -sd' ' | sed 's/^/resources: /'
fi
echo "warnings: $(grep -c '^WARN' syn.out || true)   exit=$rc   log=$OUT/syn.out"
if [ "$PNR" = 1 ]; then
  PR=impl/pnr/c64.rpt.txt
  [ -f "$PR" ] && grep -E '^\s*(Logic|Register|BSRAM|CLS|PLL|CLKDIV)' "$PR" | head -8 | sed 's/^/pnr: /'
  TR=impl/pnr/c64_tr_content.html
  [ -f "$TR" ] && echo "timing report: $OUT/$TR"
  ls impl/pnr/*.fs 2>/dev/null | sed 's/^/bitstream: /'
fi
exit $rc
