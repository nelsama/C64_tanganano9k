--
-- c64_cfg_pkg.vhd : the two video standards, selected at run time by the
-- signal 'ntsc' (tn9k_c64_top: key V in the menu, or S2 + S1).
--
--   PAL  : VIC-II 6569, 63 cycles x 312 lines
--          clk32 = 27 x 7/3 / 2  = 31.5 MHz (C64 PAL 31.53: -0.06 %)
--          HDMI 720 x 576, 1008 x 624 total (50.08 Hz)
--   NTSC : VIC-II 6567R8, 65 cycles x 263 lines
--          clk32 = 27 x 12/5 / 2 = 32.4 MHz (C64 NTSC 32.73: -1.0 %; the
--          exact 27 x 40/33 needs a PFD below the rPLL minimum)
--          HDMI 720 x 480, 1040 x 526 total (59.2 Hz)
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package c64_cfg_pkg is
  -- the fastest clocks (NTSC): PSRAM power-up time
  constant MEMCLK_MAX : integer := 64800000;
  -- one UART divider for both modes: 277 clocks, -1.3 % (PAL) / +1.5 % (NTSC)
  constant UART_HZ    : integer := 31950000;

  -- HDMI raster (two lines per C64 line, two pixels per dot)
  constant P_HTOT : integer := 1008;   constant N_HTOT : integer := 1040;
  constant P_VTOT : integer := 624;    constant N_VTOT : integer := 526;
  constant P_VACT : integer := 576;    constant N_VACT : integer := 480;
  constant P_HS0  : integer := 732;    constant N_HS0  : integer := 736;
  constant P_HS1  : integer := 796;    constant N_HS1  : integer := 798;
  constant P_VS0  : integer := 581;    constant N_VS0  : integer := 489;
  constant P_VS1  : integer := 586;    constant N_VS1  : integer := 495;

  -- p (PAL) or n (NTSC) as an unsigned of w bits
  function sel(ntsc : std_logic; p, n, w : integer) return unsigned;
end package;

package body c64_cfg_pkg is
  function sel(ntsc : std_logic; p, n, w : integer) return unsigned is
  begin
    if ntsc = '1' then
      return to_unsigned(n, w);
    end if;
    return to_unsigned(p, w);
  end function;
end package body;
