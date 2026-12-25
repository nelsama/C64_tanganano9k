--
-- vic2hdmi.vhd : VIC-II (PAL 6569) pixels -> HDMI 720x576 raster locked to
-- the C64, with a two-line buffer (no frame memory).
--
-- Clocks: clk32 (31.5 MHz, core) and clk_pix (31.5 MHz, HDMI PLL). Both come
-- from the 27 MHz crystal with exact ratios, so they have the same frequency
-- and a fixed phase: the raster is aligned once and stays locked.
--
--   C64 line  = 504 dots x 4 clk32 = 2016 clk32 = 64.0 us
--   HDMI line = 1008 clk_pix = 32.0 us: one C64 line every 2 HDMI lines,
--               each C64 dot is 2 HDMI pixels (exact, no resampling)
--   C64 frame = 312 lines = 624 HDMI lines -> 1008 x 624 at 50.08 Hz
--               (576p: 864 x 625 at 27 MHz; same line and frame rates)
--
-- Window shown: C64 dots X0 .. X0+359, lines Y0 .. Y0+287 (X/Y in the
-- counters below, X ~ VIC rasterX). The defaults centre the 320 x 200 text
-- window with 20 dots / 44 lines of border (checked on the simulated frame).
--
-- Write side: wx counts dots (pix_ena), wx = 396 at the rising edge of
-- hblank (the VIC's rasterX 396); wy counts lines at that edge and is set
-- to 300 on the first line with vblank (VIC rasterY 300). The colour index
-- of dot wx of line wy goes to bank wy(0) of the buffer.
-- Read side: HDMI line pair (vc, vc+1) shows C64 line L = Y0 + vc/2. It
-- starts when line L+1 starts on the write side, so line L is complete and
-- line L+2 (same bank) is not written yet while it is read.
-- Lock: at that rising edge of hblank (line 300) the HDMI raster must be at
-- vc = 2*(299 - Y0), hc = H_LOCK (the synchronizer delay); if not, the
-- counters are reloaded there and 'locked' drops for that frame.
--
-- HDMI timing (negative syncs): H 720 active, 12 fp, 64 sync, 212 bp;
-- V 576 active, 5 fp, 5 sync (581-585), 38 bp. h_cnt / v_cnt go to hdmi_tx
-- 2 clocks before hs / vs / de / rgb.
--
-- NTSC (input ntsc = 1): 520 dots x 263 lines -> 1040 x 526, 720 x 480 active
-- (HDMI fp 16, sync 62; V fp 9, sync 6). The VIC's vblank is line 12, so
-- the write side sets wy = 12 there and counts on without wrapping:
-- VIC lines 0..11 are wy 263..274, and the window (Y0 = 31: 31..270, the
-- text window 51..250 with 20 lines of border) never crosses a wrap, where
-- two consecutive lines would use the same bank (263 lines is odd). wx
-- counts up to 519; dots 512..519 alias dots 0..7 of the buffer, which are
-- written later in the same line and are outside the window.
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.c64_cfg_pkg.all;

entity vic2hdmi is
  generic (
    X0     : integer := 12;
    Y0     : integer := 6;               -- PAL
    Y0_N   : integer := 31;              -- NTSC
    H_LOCK : integer := 4
  );
  port (
    ntsc      : in  std_logic;           -- quasi-static
    -- C64 side
    clk32     : in  std_logic;
    pix_ena   : in  std_logic;
    color     : in  unsigned(3 downto 0);
    hblank    : in  std_logic;
    vblank    : in  std_logic;
    -- HDMI side
    clk_pix   : in  std_logic;
    hdmi_rgb  : out std_logic_vector(23 downto 0);
    hdmi_hs   : out std_logic;
    hdmi_vs   : out std_logic;
    hdmi_de   : out std_logic;
    h_cnt     : out unsigned(10 downto 0);
    v_cnt     : out unsigned(9 downto 0);
    locked    : out std_logic
  );
end entity;

architecture rtl of vic2hdmi is
  constant WY_LAST : integer := 311;     -- wraps to 0 (NTSC: never reached)
  signal h_last  : unsigned(10 downto 0);
  signal v_last  : unsigned(9 downto 0);
  signal vb_line : unsigned(8 downto 0);  -- wy at vblank
  signal wx_last : unsigned(9 downto 0);
  signal v_lock  : unsigned(9 downto 0);
  signal y0_odd  : std_logic;

  type buf_t is array (0 to 1023) of std_logic_vector(3 downto 0);
  signal buf : buf_t;

  -- write side
  signal wx    : unsigned(9 downto 0) := (others => '0');
  signal wy    : unsigned(8 downto 0) := (others => '0');
  signal hb_d  : std_logic := '0';
  signal vb_seen : std_logic := '0';
  signal fsync : std_logic := '0';          -- toggles at the lock point

  -- read side
  signal hc    : unsigned(10 downto 0) := (others => '0');   -- NTSC: 1040
  signal vc    : unsigned(9 downto 0) := (others => '0');
  signal fs_s  : std_logic_vector(2 downto 0) := (others => '0');
  signal lck   : std_logic := '0';
  signal raddr : unsigned(9 downto 0);
  signal in_lock : boolean;
  signal rdat  : std_logic_vector(3 downto 0) := (others => '0');
  signal de0, de1, hs0, hs1, vs0, vs1 : std_logic := '0';
  signal rgb   : std_logic_vector(23 downto 0) := (others => '0');

  function pal(i : std_logic_vector(3 downto 0)) return std_logic_vector is
  begin
    case i is
      when x"0" => return x"000000";
      when x"1" => return x"FFFFFF";
      when x"2" => return x"813338";
      when x"3" => return x"75CEC8";
      when x"4" => return x"8E3C97";
      when x"5" => return x"56AC4D";
      when x"6" => return x"2E2C9B";
      when x"7" => return x"EDF171";
      when x"8" => return x"8E5029";
      when x"9" => return x"553800";
      when x"A" => return x"C46C71";
      when x"B" => return x"4A4A4A";
      when x"C" => return x"7B7B7B";
      when x"D" => return x"A9FF9F";
      when x"E" => return x"706DEB";
      when others => return x"B2B2B2";
    end case;
  end function;
begin
  h_last  <= sel(ntsc, P_HTOT - 1, N_HTOT - 1, 11);
  v_last  <= sel(ntsc, P_VTOT - 1, N_VTOT - 1, 10);
  vb_line <= sel(ntsc, 300, 12, 9);
  wx_last <= sel(ntsc, 503, 519, 10);
  v_lock  <= sel(ntsc, 2 * (299 - Y0), 2 * (274 - Y0_N), 10);
  y0_odd  <= sel(ntsc, Y0 mod 2, Y0_N mod 2, 1)(0);

  ---------------------------------------------------------------- clk32
  process(clk32)
  begin
    if rising_edge(clk32) then
      if pix_ena = '1' then
        hb_d <= hblank;
        buf(to_integer(wy(0) & wx(8 downto 0))) <= std_logic_vector(color);
        if hblank = '1' and hb_d = '0' then
          wx <= to_unsigned(397, 10);      -- this dot is 396
          if vblank = '1' then
            if vb_seen = '0' then
              wy <= vb_line;
              fsync <= not fsync;
            else
              wy <= wy + 1;
            end if;
            vb_seen <= '1';
          else
            vb_seen <= '0';
            if wy = WY_LAST then
              wy <= (others => '0');
            else
              wy <= wy + 1;
            end if;
          end if;
        elsif wx = wx_last then
          wx <= (others => '0');
        else
          wx <= wx + 1;
        end if;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- clk_pix
  -- line L = Y0 + vc/2 (mod 312, even, so its parity is that of Y0 + vc/2)
  raddr <= (y0_odd xor vc(1)) & (to_unsigned(X0, 9) + hc(9 downto 1));

  in_lock <= vc = v_lock and hc >= H_LOCK - 1 and hc <= H_LOCK + 1;

  process(clk_pix)
  begin
    if rising_edge(clk_pix) then
      fs_s <= fs_s(1 downto 0) & fsync;

      -- raster. The synchronizer takes 2 or 3 clocks depending on the phase
      -- of the two PLLs: +-1 pixel is accepted, so a phase near the limit
      -- does not reload the raster every frame.
      if fs_s(2) /= fs_s(1) then
        if in_lock then
          lck <= '1';
        else
          lck <= '0';
          hc  <= to_unsigned(H_LOCK + 1, 11);
          vc  <= v_lock;
        end if;
      end if;
      if not (fs_s(2) /= fs_s(1) and not in_lock) then
        if hc = h_last then
          hc <= (others => '0');
          if vc = v_last then
            vc <= (others => '0');
          else
            vc <= vc + 1;
          end if;
        else
          hc <= hc + 1;
        end if;
      end if;

      -- pipeline: buffer read (1) and palette (2), syncs delayed to match
      rdat <= buf(to_integer(raddr));
      de0  <= '0';
      if hc < 720 and vc < sel(ntsc, P_VACT, N_VACT, 10) then
        de0 <= '1';
      end if;
      hs0 <= '1';
      if hc >= sel(ntsc, P_HS0, N_HS0, 11) and hc < sel(ntsc, P_HS1, N_HS1, 11) then
        hs0 <= '0';
      end if;
      vs0 <= '1';
      if vc >= sel(ntsc, P_VS0, N_VS0, 10) and vc < sel(ntsc, P_VS1, N_VS1, 10) then
        vs0 <= '0';
      end if;
      de1 <= de0; hs1 <= hs0; vs1 <= vs0;
      if de0 = '1' then
        rgb <= pal(rdat);
      else
        rgb <= (others => '0');
      end if;
    end if;
  end process;

  h_cnt    <= hc;
  v_cnt    <= vc;
  hdmi_rgb <= rgb;
  hdmi_de  <= de1;
  hdmi_hs  <= hs1;
  hdmi_vs  <= vs1;
  locked   <= lck;
end architecture;
