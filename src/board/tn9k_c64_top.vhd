--
-- tn9k_c64_top.vhd : Commodore 64 (FPGA64 / C64Nano core) on the Sipeed
-- Tang Nano 9K (GW1NR-LV9QN88PC6/I5), HDMI output, PSRAM memory, ROMs
-- loaded from the on-board SPI flash.
--
-- Clocks (all from the 27 MHz crystal; PAL, for NTSC see c64_cfg_pkg):
--   PLL sys : 27 x 7/3 = 63 MHz memclk (VCO 504), CLKOUTP 90 deg for the
--             PSRAM clock, CLKOUTD / 2 = 31.5 MHz clk32 (C64 core, PAL:
--             dot clock 7.875 MHz, 0.06 % slow)
--   PLL hdmi: 27 x 35/6 = 157.5 MHz (TMDS bit clock / 2, OSER10 FCLK),
--             CLKDIV / 5 = 31.5 MHz pixel clock
-- clk32 and the pixel clock have the same frequency: vic2hdmi locks the
-- 1008 x 624 (720 x 576 active, 50 Hz) raster to the VIC with a two-line
-- buffer.
--
-- Boot: PSRAM init (~160 us), flash_loader copies BASIC / KERNAL / CHARGEN
-- (flash 0x000000, 20 KB) to the PSRAM (0x010000), then the C64 leaves
-- reset.
--
-- LEDs (on = '0'):
--   0 the flash answered          1 ERROR: PSRAM request overrun
--   2 ERROR: PSRAM not ready      3 ROMs loaded
--   4 HDMI raster locked          5 heartbeat (clk32)
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.c64_cfg_pkg.all;

entity tn9k_c64_top is
  port (
    clk27       : in    std_logic;
    btn_s1_n    : in    std_logic;      -- reset
    btn_rst_n   : in    std_logic;      -- external reset button (= S1)
    btn_s2_n    : in    std_logic;      -- RESTORE
    led_n       : out   std_logic_vector(5 downto 0);

    tmds_ck_p, tmds_ck_n : out std_logic;
    tmds_d_p    : out   std_logic_vector(2 downto 0);
    tmds_d_n    : out   std_logic_vector(2 downto 0);

    flash_cs_n  : out   std_logic;
    flash_clk   : out   std_logic;
    flash_mosi  : out   std_logic;
    flash_miso  : in    std_logic;

    uart_rx     : in    std_logic;
    uart_tx     : out   std_logic;

    -- IEC serial bus (disk drive), open drain, needs a level shifter
    iec_atn     : inout std_logic;
    iec_clk     : inout std_logic;
    iec_data    : inout std_logic;
    iec_reset   : inout std_logic;

    -- microSD slot (SPI mode)
    sd_sck      : out   std_logic;
    sd_cmd      : out   std_logic;      -- MOSI
    sd_cs       : out   std_logic;      -- CS, active low
    sd_dat0     : in    std_logic;      -- MISO

    joy_up, joy_down, joy_left, joy_right, joy_fire : in std_logic;
    joy_fire2   : in    std_logic;      -- DB9 pin 9, active low
    joy_sel     : out   std_logic;      -- DB9 pin 7, Genesis SELECT
    reconfig_n  : out   std_logic;      -- wired to the FPGA's own pin

    audio_l     : out   std_logic;
    audio_r     : out   std_logic;

    O_psram_ck      : out   std_logic_vector(1 downto 0);
    O_psram_ck_n    : out   std_logic_vector(1 downto 0);
    IO_psram_rwds   : inout std_logic_vector(1 downto 0);
    IO_psram_dq     : inout std_logic_vector(15 downto 0);
    O_psram_reset_n : out   std_logic_vector(1 downto 0);
    O_psram_cs_n    : out   std_logic_vector(1 downto 0)
  );
end entity;

architecture rtl of tn9k_c64_top is
  component CLKDIV
    generic (
      DIV_MODE : string := "2";
      GSREN    : string := "false"
    );
    port (
      CLKOUT : out std_logic;
      HCLKIN : in  std_logic;
      RESETN : in  std_logic;
      CALIB  : in  std_logic
    );
  end component;

  signal memclk, memclk_p, clk32, sys_lock : std_logic;
  signal clk157, clk_pix, hdmi_lock : std_logic;
  signal sys_pll_lock, hdmi_pll_lock, s1_n : std_logic;
  -- PAL / NTSC switch (clk27, the only clock that never stops)
  signal ntsc    : std_logic := '0';
  signal pll_rst : std_logic := '0';
  signal deb     : unsigned(16 downto 0) := (others => '0');   -- 4.9 ms
  signal vid_req : std_logic;
  signal ask, ask_s, ask_p : std_logic := '0';
  signal sys_id, sys_fb, pix_id, pix_fb : std_logic_vector(5 downto 0);
  signal q0, q1, q2 : std_logic_vector(9 downto 0);
begin
  ---------------------------------------------------------------- PAL / NTSC
  -- Key V in the menu, or S1 (reset) pressed while S2 is held (also if the
  -- monitor shows nothing): the other standard. Both PLLs are
  -- held in reset for 4.9 ms while their dividers change; the loss of lock
  -- resets everything, as at power-up. S1 alone keeps the standard.
  s1_n <= btn_s1_n and btn_rst_n;
  process(clk27)
  begin
    if rising_edge(clk27) then
      ask   <= vid_req or not (s1_n or btn_s2_n);
      ask_s <= ask;
      deb  <= deb + 1;
      if deb = 0 then
        ask_p   <= ask_s;
        pll_rst <= '0';
        if ask_s = '1' and ask_p = '0' then
          ntsc    <= not ntsc;
          pll_rst <= '1';
        end if;
      end if;
    end if;
  end process;

  -- 64 - divider:  PAL 27 x 7/3, 27 x 35/6    NTSC 27 x 12/5, 27 x 6/1
  sys_id <= std_logic_vector(sel(ntsc, 64 - 3, 64 - 5, 6));
  sys_fb <= std_logic_vector(sel(ntsc, 64 - 7, 64 - 12, 6));
  pix_id <= std_logic_vector(sel(ntsc, 64 - 6, 64 - 1, 6));
  pix_fb <= std_logic_vector(sel(ntsc, 64 - 35, 64 - 6, 6));
  sys_lock  <= sys_pll_lock and not pll_rst;
  hdmi_lock <= hdmi_pll_lock and not pll_rst;

  ---------------------------------------------------------------- clocks
  u_pll_sys : entity work.gw_rpll
    generic map (FCLKIN => "27", IDIV => 2, FBDIV => 6, ODIV => 8,
                 PSDA => "0100", SDIV => 2, DYN => "true")
    port map (clkin => clk27, reset => pll_rst, idsel => sys_id, fbdsel => sys_fb,
              clkout => memclk, clkoutp => memclk_p,
              clkoutd => clk32, lock => sys_pll_lock);

  u_pll_hdmi : entity work.gw_rpll
    generic map (FCLKIN => "27", IDIV => 5, FBDIV => 34, ODIV => 4,
                 PSDA => "0000", SDIV => 2, DYN => "true")
    port map (clkin => clk27, reset => pll_rst, idsel => pix_id, fbdsel => pix_fb,
              clkout => clk157, clkoutp => open,
              clkoutd => open, lock => hdmi_pll_lock);

  u_div_pix : CLKDIV
    generic map (DIV_MODE => "5", GSREN => "false")
    port map (CLKOUT => clk_pix, HCLKIN => clk157, RESETN => hdmi_lock, CALIB => '0');

  u_sys : entity work.c64_sys
    port map (
      memclk => memclk, memclk_p => memclk_p, clk32 => clk32, sys_lock => sys_lock,
      clk_pix => clk_pix, pix_lock => hdmi_lock, ntsc => ntsc, vid_req => vid_req,
      btn_s1_n => s1_n, btn_s2_n => btn_s2_n, led_n => led_n,
      q0 => q0, q1 => q1, q2 => q2,
      dbg_rgb => open, dbg_de => open, dbg_hs => open, dbg_vs => open,
      flash_cs_n => flash_cs_n, flash_clk => flash_clk,
      flash_mosi => flash_mosi, flash_miso => flash_miso,
      uart_rx => uart_rx, uart_tx => uart_tx,
      sd_sck => sd_sck, sd_mosi => sd_cmd, sd_cs_n => sd_cs, sd_miso => sd_dat0,
      iec_atn => iec_atn, iec_clk => iec_clk, iec_data => iec_data, iec_reset => iec_reset,
      joy_up => joy_up, joy_down => joy_down, joy_left => joy_left,
      joy_right => joy_right, joy_fire => joy_fire, joy_fire2 => joy_fire2,
      joy_sel => joy_sel, reconfig_n => reconfig_n,
      audio_l => audio_l, audio_r => audio_r,
      O_psram_ck => O_psram_ck, O_psram_ck_n => O_psram_ck_n,
      IO_psram_rwds => IO_psram_rwds, IO_psram_dq => IO_psram_dq,
      O_psram_reset_n => O_psram_reset_n, O_psram_cs_n => O_psram_cs_n);

  u_phy : entity work.hdmi_phy
    port map (
      clk_135 => clk157, clk_pix => clk_pix, lock => hdmi_lock,
      q0 => q0, q1 => q1, q2 => q2,
      tmds_c0_p => tmds_d_p(0), tmds_c0_n => tmds_d_n(0),
      tmds_c1_p => tmds_d_p(1), tmds_c1_n => tmds_d_n(1),
      tmds_c2_p => tmds_d_p(2), tmds_c2_n => tmds_d_n(2),
      tmds_ck_p => tmds_ck_p, tmds_ck_n => tmds_ck_n);
end architecture;
