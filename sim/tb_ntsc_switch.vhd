--
-- tb_ntsc_switch.vhd : PAL <-> NTSC at run time. A synthetic VIC feeds
-- vic2hdmi + hdmi_tx; checks the lock, the HDMI line and frame lengths, the
-- active pixels, the picture position and the 48 kHz audio rate.
--   ghdl: c64_cfg_pkg, vic2hdmi, tmds_encoder_2, hdmi_tx, this file
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.c64_cfg_pkg.all;

entity tb_ntsc_switch is
  generic (FROM_N : integer := 0; TO_N : integer := 1);   -- standard before / after
end entity;

architecture sim of tb_ntsc_switch is
  signal ntsc, rst_n, clk, pix_ena, hb, vb : std_logic := '0';
  signal color : unsigned(3 downto 0) := x"0";
  signal rgb : std_logic_vector(23 downto 0);
  signal hs, vs, de, lck, req : std_logic;
  signal hc : unsigned(10 downto 0);
  signal vc : unsigned(9 downto 0);
  signal done : boolean := false;
  signal x : integer := 0;
  signal y : integer := 0;
  signal dv : integer := 0;
begin
  process begin
    while not done loop
      clk <= '1'; wait for 15 ns; clk <= '0'; wait for 15 ns;
    end loop; wait;
  end process;

  -- VIC: x = rasterX, y = rasterY; white dot at x 100, line 60
  process(clk)
    variable dots, lines, vbl : integer;
  begin
    if rising_edge(clk) and rst_n = '1' then
      dots := 504; lines := 312; vbl := 300;
      if ntsc = '1' then dots := 520; lines := 263; vbl := 12; end if;
      pix_ena <= '0';
      dv <= (dv + 1) mod 4;
      if dv = 0 then
        pix_ena <= '1';
        if x >= dots - 1 then
          x <= 0;
          if y >= lines - 1 then y <= 0; else y <= y + 1; end if;
        else x <= x + 1; end if;
      end if;
      hb <= '0'; if x >= 396 and x < 496 then hb <= '1'; end if;
      vb <= '0'; if y = vbl then vb <= '1'; end if;
      color <= x"0"; if x = 100 and y = 60 then color <= x"1"; end if;
    end if;
  end process;

  u_v : entity work.vic2hdmi port map (ntsc => ntsc, clk32 => clk, pix_ena => pix_ena,
    color => color, hblank => hb, vblank => vb, clk_pix => clk, hdmi_rgb => rgb,
    hdmi_hs => hs, hdmi_vs => vs, hdmi_de => de, h_cnt => hc, v_cnt => vc, locked => lck);
  u_t : entity work.hdmi_tx port map (clk => clk, rst_n => rst_n, ntsc => ntsc, h_cnt => hc,
    v_cnt => vc, hs => hs, vs => vs, de => de, rgb => rgb, audio_req => req,
    audio => x"1234", q0 => open, q1 => open, q2 => open);

  process
    procedure frame(name : string; tot, act, fhz : integer) is
      variable n, a, w, r, px, py, wx, wy : integer := 0;
      variable hd, vd, dd, rd : std_logic := '1';
      variable hl, hmin, hmax : integer := 0;
    begin
      for i in 1 to 2 loop                       -- settle
        wait until rising_edge(clk) and vs = '0'; wait until rising_edge(clk) and vs = '1';
      end loop;
      wait until rising_edge(clk) and vs = '0';
      hmin := 9999; vd := '0'; hd := hs; dd := de; rd := req; hl := -9999;
      loop
        wait until rising_edge(clk);
        n := n + 1; hl := hl + 1;
        if hs = '0' and hd = '1' then
          if hl > 0 then
            if hl < hmin then hmin := hl; end if;
            if hl > hmax then hmax := hl; end if;
          end if; hl := 0; end if;
        if de = '1' then
          a := a + 1;
          if rgb = x"FFFFFF" then w := w + 1; if w = 1 then wx := px; wy := py; end if; end if;
          px := px + 1;
        elsif dd = '1' then px := 0; py := py + 1; end if;
        if req /= rd then r := r + 1; end if;
        exit when vs = '0' and vd = '1';
        hd := hs; vd := vs; dd := de; rd := req;
      end loop;
      report name & ": frame " & integer'image(n) & " clk, line " & integer'image(hmin) & ".." &
        integer'image(hmax) & ", active " & integer'image(a / 720) & " lines, white " & integer'image(w)
        & " px at " & integer'image(wx) & "," & integer'image(wy) & ", audio " &
        integer'image(integer(real(r) * real(fhz) / real(n))) & " Hz, lock " & std_logic'image(lck);
      assert n = tot and hmin = hmax and a = 720 * act and w = 4 and lck = '1'
        report name & " FAILED" severity error;
    end procedure;
  begin
    if FROM_N = 1 then ntsc <= '1'; end if;
    wait for 1 us; rst_n <= '1';
    wait for 12 ms;                              -- somewhere in the frame
    rst_n <= '0'; ntsc <= '0';
    if TO_N = 1 then ntsc <= '1'; end if;
    wait for 5 us; rst_n <= '1';
    if TO_N = 1 then
      frame("NTSC", 1040 * 526, 480, 32400000);
    else
      frame("PAL", 1008 * 624, 576, 31500000);
    end if;
    done <= true; wait;
  end process;
end architecture;
