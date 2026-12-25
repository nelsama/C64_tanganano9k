#!/usr/bin/env bash
# Select the video standard of the next FPGA build: PAL (default) or NTSC.
#   bash tools/video_mode.sh pal | ntsc
# Rewrites NTSC_I in src/board/c64_cfg_pkg.vhd and the clock periods of
# src/board/tn9k_c64.sdc (PAL: clk32 31.5 MHz, NTSC: 32.4 MHz).
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/src/board/c64_cfg_pkg.vhd"
SDC="$ROOT/src/board/tn9k_c64.sdc"

case "$1" in
  pal)  N=0; M=15.873; MH=7.937; MP="3.968 11.905"; C=31.746; CH=15.873; F=6.349; FH=3.175 ;;
  ntsc) N=1; M=15.432; MH=7.716; MP="3.858 11.574"; C=30.864; CH=15.432; F=6.173; FH=3.086 ;;
  *) echo "uso: $0 pal|ntsc" >&2; exit 1 ;;
esac

sed -i -E "s/^(  constant NTSC_I   : integer := )[01];/\1$N;/" "$PKG"
sed -i -E \
  -e "s#^(create_clock -name memclk   -period )[0-9.]+ +-waveform \{0 [0-9.]+\}#\1$M -waveform {0 $MH}#" \
  -e "s#^(create_clock -name memclk_p -period )[0-9.]+ +-waveform \{[0-9. ]+\}#\1$M -waveform {$MP}#" \
  -e "s#^(create_clock -name clk32    -period )[0-9.]+ +-waveform \{0 [0-9.]+\}#\1$C -waveform {0 $CH}#" \
  -e "s#^(create_clock -name clk157   -period )[0-9.]+ +-waveform \{0 [0-9.]+\}#\1$F  -waveform {0 $FH}#" \
  -e "s#^(create_clock -name clk_pix  -period )[0-9.]+ +-waveform \{0 [0-9.]+\}#\1$C -waveform {0 $CH}#" \
  "$SDC"

grep -n "constant NTSC_I" "$PKG"
grep -n "^create_clock" "$SDC"
