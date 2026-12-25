--
-- c64_cfg_pkg.vhd : video standard of the build (PAL or NTSC).
--
--   NTSC_I = 0 : PAL  (VIC-II 6569, 63 cycles x 312 lines, 50 Hz)
--                clk32 = 27 x 7/3 / 2  = 31.5 MHz (C64 PAL 31.53: -0.06 %)
--                HDMI 720 x 576, 1008 x 624 total (50.08 Hz)
--   NTSC_I = 1 : NTSC (VIC-II 6567R8, 65 cycles x 263 lines, 60 Hz)
--                clk32 = 27 x 12/5 / 2 = 32.4 MHz (C64 NTSC 32.73: -1.0 %;
--                the exact 27 x 40/33 needs a PFD below the rPLL minimum)
--                HDMI 720 x 480, 1040 x 526 total (59.2 Hz)
--
-- tools/video_mode.sh pal|ntsc rewrites the NTSC_I line.
--
library ieee;
use ieee.std_logic_1164.all;

package c64_cfg_pkg is
  constant NTSC_I   : integer := 0;
  constant NTSC     : boolean := NTSC_I = 1;
  constant SL01     : std_logic_vector(0 to 1) := "01";
  constant NTSC_SL  : std_logic := SL01(NTSC_I);     -- ntscMode of the core

  -- clk32 = clk_pix (the C64 core and the HDMI raster)
  constant CLK32_HZ : integer := 31500000 + NTSC_I * 900000;

  -- PLL sys (CLKOUT = memclk = 2 x clk32) and PLL hdmi (CLKOUT = 5 x clk_pix)
  constant SYS_IDIV  : integer := 2 + NTSC_I * 2;      -- 27 x 7/3  | 12/5
  constant SYS_FBDIV : integer := 6 + NTSC_I * 5;
  constant PIX_IDIV  : integer := 5 - NTSC_I * 5;      -- 27 x 35/6 | 6/1
  constant PIX_FBDIV : integer := 34 - NTSC_I * 29;

  -- C64 raster: dots per line, lines per frame
  constant C64_DOTS  : integer := 504 + NTSC_I * 16;   -- 63 | 65 cycles x 8
  constant C64_LINES : integer := 312 - NTSC_I * 49;   -- 312 | 263

  -- HDMI raster: two HDMI lines per C64 line, two pixels per C64 dot
  constant HDMI_HTOT : integer := 2 * C64_DOTS;        -- 1008 | 1040
  constant HDMI_VTOT : integer := 2 * C64_LINES;       -- 624  | 526
  constant HDMI_VACT : integer := 576 - NTSC_I * 96;   -- 576  | 480
  constant HDMI_HS0  : integer := 732 + NTSC_I * 4;    -- hsync start (fp 12 | 16)
  constant HDMI_HS1  : integer := 796 + NTSC_I * 2;    -- hsync end   (64 | 62)
  constant HDMI_VS0  : integer := 581 - NTSC_I * 92;   -- vsync start (fp 5 | 9)
  constant HDMI_VS1  : integer := 586 - NTSC_I * 91;   -- vsync end   (5 | 6)
  constant HDMI_VIC  : integer := 17 - NTSC_I * 15;    -- CEA 576p 4:3 | 480p 4:3
end package;
