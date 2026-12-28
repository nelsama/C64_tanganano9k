// C64 on the Tang Nano 9K - timing constraints (tn9k_c64_top)
//
// PAL / NTSC at run time (c64_cfg_pkg): the clocks are those of NTSC, the
// fastest; the frequencies of PAL in brackets. TA1123 warnings are normal
// (the static PLL parameters are those of PAL).
//
//   clk27     27 MHz             crystal: the two rPLLs, the PAL/NTSC switch
//   memclk    64.8 (63) MHz     PLL sys CLKOUT (PSRAM controller)
//   memclk_p  64.8 (63) MHz     PLL sys CLKOUTP, 90 degrees (PSRAM CK)
//   clk32     32.4 (31.5) MHz PLL sys CLKOUTD /2 (C64 core)
//   clk157    162 (157.5) MHz PLL hdmi (OSER10 FCLK)
//   clk_pix   32.4 (31.5) MHz CLKDIV /5 of clk157 (HDMI raster, OSER10 PCLK)
//
// memclk / memclk_p / clk32 come from the same VCO and are synchronous
// (c64_mem crosses between memclk and clk32 with plain registers). clk_pix
// is only related to them through the dual-clock line buffer of vic2hdmi,
// the frame-lock toggle and the audio request toggle (synchronisers).

create_clock -name clk27    -period 37.037 -waveform {0 18.518} [get_ports {clk27}]
create_clock -name memclk   -period 15.432 -waveform {0 7.716}      [get_nets {memclk}]
create_clock -name memclk_p -period 15.432 -waveform {3.858 11.574} [get_nets {memclk_p}]
create_clock -name clk32    -period 30.864 -waveform {0 15.432}     [get_nets {clk32}]
create_clock -name clk157   -period 6.173  -waveform {0 3.086}      [get_nets {clk157}]
create_clock -name clk_pix  -period 30.864 -waveform {0 15.432}     [get_nets {clk_pix}]

set_clock_groups -asynchronous -group [get_clocks {clk27}] -group [get_clocks {memclk memclk_p clk32}] -group [get_clocks {clk157 clk_pix}]

// asynchronous inputs (sampled / synchronised)
set_false_path -from [get_ports {btn_s1_n btn_s2_n uart_rx flash_miso sd_dat0 iec_clk iec_data iec_atn iec_reset}]
set_false_path -from [get_ports {joy_up joy_down joy_left joy_right joy_fire joy_fire2}]
set_false_path -to [get_ports {joy_sel reconfig_n}]
