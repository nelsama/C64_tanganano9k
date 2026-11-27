#!/usr/bin/env bash
# Phase 0: synthesis-only of the FPGA64 core (C64Nano sources in ext/c64nano)
# for the GW1NR-9, to measure LUT usage.
#   tools/synth_phase0.sh [name] [9k|18k]     (DUAL=0|1, MULTI=0|1 env)
set -euo pipefail
GW_SH=${GW_SH:-/c/Gowin/Gowin_V1.9.12.03_x64/IDE/bin/gw_sh.exe}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
NAME=${1:-phase0}
case "${2:-9k}" in
  9k)  DEV="GW1NR-LV9QN88PC6/I5" ;;
  18k) DEV="GW2AR-LV18QN88C8/I7" ;;
esac
DUAL=${DUAL:-0}; MULTI=${MULTI:-1}; SID=${SID:-mister}; CPU=${CPU:-t65}   # SID=mister|netsid  CPU=t65|wendrich
S=$ROOT/ext/c64nano/src
OUT=$ROOT/build/$NAME; rm -rf "$OUT"; mkdir -p "$OUT"
sed -E "s/(DUAL : integer := )[0-9]/\1$DUAL/; s/(MULTI_FILTERS => )[0-9]/\1$MULTI/g" \
  "$S/fpga64_sid_iec.vhd" > "$OUT/fpga64_sid_iec.vhd"
if [ "$SID" = netsid ]; then sed -i "0,/sid : entity work.sid_top$/s//sid : entity work.sid_netsid_top/" "$OUT/fpga64_sid_iec.vhd"; fi
W() { (cd "$(dirname "$1")" && echo "$(pwd -W)/$(basename "$1")"); }
{
  echo "set_device $DEV -device_version C"
  if [ "$CPU" = wendrich ]; then
    for f in cpu65xx_fast cpu_6510_wendrich; do echo "add_file -type vhdl $(W "$ROOT/src/cpu/$f.vhd")"; done
    CPUF=""
  else
    CPUF="t65/T65_Pack.vhd t65/T65_ALU.vhd t65/T65_MCode.vhd t65/T65.vhd cpu_6510.vhd"
  fi
  for f in $CPUF video_vicII_656x.vhd fpga64_rgbcolor.vhd fpga64_keyboard.vhd fpga64_buslogic.vhd \
           gowin_sp/gowin_sp_cram.vhd gowin_prom/gowin_prom_basic.vhd \
           gowin_prom/gowin_prom_chargen.vhd gowin_sdpb/gowin_sdpb_kernal_8k.vhd; do
    echo "add_file -type vhdl $(W "$S/$f")"
  done
  if [ "$SID" = netsid ]; then
    for f in sid_components sid_coeffs sid_filters netsid_voice sid_6581 sid_netsid_top; do
      echo "add_file -type vhdl $(W "$ROOT/src/sound/netsid/$f.vhd")"
    done
  fi
  for f in mos6526.v sid/sid_tables.sv sid/sid_dac.sv sid/sid_envelope.sv sid/sid_voice.sv \
           sid/sid_filter.sv sid/sid_top.sv; do
    echo "add_file -type verilog $(W "$S/$f")"
  done
  echo "add_file -type vhdl $(W "$OUT/fpga64_sid_iec.vhd")"
  echo "set_option -top_module fpga64_sid_iec"
  echo "set_option -vhdl_std vhd2008"
  echo "set_option -verilog_std sysv2017"
  echo "set_option -output_base_name c64"
  echo "run syn"
} > "$OUT/syn.tcl"
cd "$OUT"; set +e; "$GW_SH" syn.tcl > syn.out 2>&1; rc=$?; set -e
grep -E '^ERROR' syn.out | head -20 || true
RPT=impl/gwsynthesis/c64_syn.rpt.html
[ -f "$RPT" ] && sed -e 's/<[^>]*>/\n/g' "$RPT" | sed 's/&nbsp//g' | grep -v '^\s*$' |
  grep -A1 -E '^\s*(Logic|Register|BSRAM|DSP|MULT[A-Z0-9]*)\s*$' | grep '/' | tr -s ' ' | paste -sd' ' | sed 's/^/resources: /'
echo "warnings: $(grep -c '^WARN' syn.out || true) exit=$rc log=$OUT/syn.out"
exit $rc
