// C64 on the Tang Nano 9K - timing constraints (tn9k_c64_top)
//
//   clk27     27 MHz     crystal, only feeds the two rPLLs
//   memclk    63 MHz     PLL sys CLKOUT (PSRAM controller)
//   memclk_p  63 MHz     PLL sys CLKOUTP, 90 degrees (PSRAM CK)
//   clk32     31.5 MHz   PLL sys CLKOUTD /2 (C64 core)
//   clk157    157.5 MHz  PLL hdmi (OSER10 FCLK)
//   clk_pix   31.5 MHz   CLKDIV /5 of clk157 (HDMI raster, OSER10 PCLK)
//
// memclk / memclk_p / clk32 come from the same VCO and are synchronous
// (c64_mem crosses between memclk and clk32 with plain registers). clk_pix
// is only related to them through the dual-clock line buffer of vic2hdmi,
// the frame-lock toggle and the audio request toggle (synchronisers).

create_clock -name clk27    -period 37.037 -waveform {0 18.518} [get_ports {clk27}]
create_clock -name memclk   -period 15.873 -waveform {0 7.937}      [get_nets {memclk}]
create_clock -name memclk_p -period 15.873 -waveform {3.968 11.905} [get_nets {memclk_p}]
create_clock -name clk32    -period 31.746 -waveform {0 15.873}     [get_nets {clk32}]
create_clock -name clk157   -period 6.349  -waveform {0 3.175}      [get_nets {clk157}]
create_clock -name clk_pix  -period 31.746 -waveform {0 15.873}     [get_nets {clk_pix}]

set_clock_groups -asynchronous -group [get_clocks {clk27}] -group [get_clocks {memclk memclk_p clk32}] -group [get_clocks {clk157 clk_pix}]

// asynchronous inputs (sampled / synchronised)
set_false_path -from [get_ports {btn_s1_n btn_s2_n uart_rx flash_miso sd_dat0 iec_clk iec_data iec_atn iec_reset}]
set_false_path -from [get_ports {joy_up joy_down joy_left joy_right joy_fire joy_fire2}]
