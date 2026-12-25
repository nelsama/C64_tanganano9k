--
-- tb_c64.vhd : whole-system simulation of the Tang Nano 9K C64 (c64_sys)
-- with GHDL. sim/run_c64.sh compiles it with:
--   sim/psram_chan_model.vhd  instead of src/memory/psram_chan.vhd
--   sim/stubs/*.vhd           instead of the Verilog CIA and SID
--
-- Generics:
--   IMAGE   flash image (tools/make_flash.py), at flash address 0
--   SIM_MS  simulated time in ms
--   CAP     file for the last full HDMI frame (PPM, 720 x 576 or 480)
--
-- Every 10 ms it prints the boot state and the C64 screen ($0400, 40 x 25
-- screen codes shown as ASCII) read from the PSRAM model.
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use work.psram_sim_pkg.all;
use work.c64_cfg_pkg.all;

entity tb_c64 is
  generic (
    IMAGE  : string  := "c64_flash.bin";
    SIM_MS : integer := 50;
    NTSC   : integer := 0;
    CAP    : string  := "frame.ppm";
    TRACE  : integer := 0
  );
end entity;

architecture sim of tb_c64 is
  constant T_PIX : time := 1 sec / (31500000 + NTSC * 900000);     -- 31.5 MHz (PAL), 32.4 (NTSC)
  constant HDMI_VACT : integer := P_VACT - NTSC * (P_VACT - N_VACT);
  constant NTSC_V : std_logic_vector(0 to 1) := "01";
  constant T_MEM : time := T_PIX / 2;

  signal memclk, memclk_p, clk32, clk_pix : std_logic := '0';
  signal sys_lock : std_logic := '0';
  signal led_n    : std_logic_vector(5 downto 0);
  signal fl_cs, fl_ck, fl_di : std_logic;
  signal fl_do    : std_logic := '1';
  signal rgb      : std_logic_vector(23 downto 0);
  signal de, hs, vs : std_logic;
  signal done     : boolean := false;
  signal iec      : std_logic_vector(3 downto 0) := (others => 'H');   -- pull-ups
  signal d_ce, d_we, d_rstn : std_logic;
  signal d_addr   : unsigned(15 downto 0);
  signal d_sel    : std_logic_vector(1 downto 0);
  signal d_din, d_dout : unsigned(7 downto 0);

  signal psram_ck, psram_ck_n, psram_rwds, psram_rst, psram_cs : std_logic_vector(1 downto 0);
  signal psram_dq : std_logic_vector(15 downto 0);

  function scr2asc(c : integer) return character is
    variable v : integer := c mod 128;
  begin
    if v = 0 then return '@';
    elsif v <= 26 then return character'val(64 + v);
    elsif v = 27 then return '[';
    elsif v = 29 then return ']';
    elsif v >= 32 and v <= 63 then return character'val(v);
    else return '.';
    end if;
  end function;
begin
  -- memclk and clk32 from one process: their rising edges coincide in the
  -- same delta, as with the PLL CLKOUT / CLKOUTD
  process
  begin
    while not done loop
      memclk <= '1'; clk32 <= '1';
      wait for T_MEM / 2;
      memclk <= '0';
      wait for T_MEM / 2;
      memclk <= '1'; clk32 <= '0';
      wait for T_MEM / 2;
      memclk <= '0';
      wait for T_MEM / 2;
    end loop;
    wait;
  end process;
  memclk_p <= memclk'delayed(T_MEM / 4);

  process
  begin
    wait for 7 ns;                             -- arbitrary phase
    while not done loop
      clk_pix <= '1'; wait for T_PIX / 2;
      clk_pix <= '0'; wait for T_PIX / 2;
    end loop;
    wait;
  end process;

  sys_lock <= '0', '1' after 200 ns;

  dut : entity work.c64_sys
    port map (
      memclk => memclk, memclk_p => memclk_p, clk32 => clk32, sys_lock => sys_lock,
      clk_pix => clk_pix, pix_lock => sys_lock, ntsc => NTSC_V(NTSC), vid_req => open,
      btn_s1_n => '1', btn_s2_n => '1', led_n => led_n,
      q0 => open, q1 => open, q2 => open,
      dbg_rgb => rgb, dbg_de => de, dbg_hs => hs, dbg_vs => vs,
      dbg_ram_ce => d_ce, dbg_ram_we => d_we, dbg_c64_rstn => d_rstn,
      dbg_ram_addr => d_addr, dbg_rom_sel => d_sel, dbg_ram_din => d_din, dbg_ram_dout => d_dout,
      flash_cs_n => fl_cs, flash_clk => fl_ck, flash_mosi => fl_di, flash_miso => fl_do,
      uart_rx => '1', uart_tx => open,
      sd_sck => open, sd_mosi => open, sd_cs_n => open, sd_miso => '1',
      iec_atn => iec(0), iec_clk => iec(1), iec_data => iec(2), iec_reset => iec(3),
      joy_up => '1', joy_down => '1', joy_left => '1', joy_right => '1', joy_fire => '1',
      joy_fire2 => '1',
      audio_l => open, audio_r => open,
      O_psram_ck => psram_ck, O_psram_ck_n => psram_ck_n,
      IO_psram_rwds => psram_rwds, IO_psram_dq => psram_dq,
      O_psram_reset_n => psram_rst, O_psram_cs_n => psram_cs);

  -- SPI flash model (mode 0/3): MOSI sampled on rising SCK, MISO shifted
  -- out on falling SCK. 0x03 READ (24-bit address); other commands: 0xFF.
  -- (from the One Chip MSX port, sim/tb_sys.vhd)
  process
    type img_t is array (0 to 65535) of std_logic_vector(7 downto 0);
    type char_file_t is file of character;
    file f : char_file_t;
    variable img : img_t := (others => x"FF");
    variable c : character;
    variable n : integer := 0;
    variable st : file_open_status;
    variable cmd, a : integer;
    variable sh : std_logic_vector(7 downto 0);
    variable bitn, byten : integer;
    variable obyte : std_logic_vector(7 downto 0);
    variable l : line;
  begin
    file_open(st, f, IMAGE, read_mode);
    assert st = open_ok report "cannot open " & IMAGE severity failure;
    while not endfile(f) and n < 65536 loop
      read(f, c);
      img(n) := std_logic_vector(to_unsigned(character'pos(c), 8));
      n := n + 1;
    end loop;
    file_close(f);
    write(l, string'("flash model: ") & integer'image(n) & " bytes"); writeline(output, l);
    loop
      fl_do <= 'Z';
      wait until fl_cs = '0';
      bitn := 0; byten := 0; cmd := -1; a := 0; obyte := x"FF";
      while fl_cs = '0' loop
        wait until rising_edge(fl_ck) or fl_cs = '1';
        exit when fl_cs = '1';
        sh := sh(6 downto 0) & fl_di;
        bitn := bitn + 1;
        if bitn = 8 then
          bitn := 0;
          if byten = 0 then
            cmd := to_integer(unsigned(sh));
          elsif byten <= 3 and cmd = 3 then
            a := a * 256 + to_integer(unsigned(sh));
          end if;
          byten := byten + 1;
          if cmd = 3 and byten >= 4 then
            obyte := img((a + byten - 4) mod 65536);
          else
            obyte := x"FF";
          end if;
        end if;
        wait until falling_edge(fl_ck) or fl_cs = '1';
        exit when fl_cs = '1';
        if cmd = 3 and byten >= 4 then
          fl_do <= obyte(7 - bitn);
        else
          fl_do <= '1';
        end if;
      end loop;
      write(l, string'("flash: cmd ") & integer'image(cmd) & ", " & integer'image(byten)
            & " bytes, ends at " & time'image(now));
      writeline(output, l);
    end loop;
  end process;

  -- memory requests of the C64: with TRACE > 0, the last TRACE ones before
  -- the end of the simulation (address, R/W, data 14 slots later, region)
  process
    variable l : line;
    function hx(v : unsigned) return string is
      constant H : string(1 to 16) := "0123456789ABCDEF";
      variable r : string(1 to v'length / 4);
      variable x : unsigned(v'length - 1 downto 0) := v;
    begin
      for i in r'range loop
        r(i) := H(to_integer(x(x'left - 4 * (i - 1) downto x'left - 4 * (i - 1) - 3)) + 1);
      end loop;
      return r;
    end function;
    type ent_t is record
      t : time; a : unsigned(15 downto 0); w : std_logic; d : unsigned(7 downto 0);
      sl : std_logic_vector(1 downto 0);
    end record;
    type ring_t is array (0 to 1023) of ent_t;
    variable ring : ring_t;
    variable n : integer := 0;
    variable e : ent_t;
  begin
    if TRACE = 0 then wait; end if;
    wait until d_rstn = '1';
    while not done loop
      wait until (rising_edge(clk32) and d_ce = '1') or done;
      exit when done;
      e.t := now; e.a := d_addr; e.w := d_we; e.sl := d_sel; e.d := d_dout;
      for k in 1 to 14 loop wait until rising_edge(clk32) or done; exit when done; end loop;
      if e.w = '0' then e.d := d_din; end if;
      ring(n mod 1024) := e;
      n := n + 1;
      -- stop at the first IRQ / BRK vector fetch
      exit when e.w = '0' and e.sl = "10" and e.a = x"FFFE";
    end loop;
    for i in maximum(0, n - TRACE) to n - 1 loop
      e := ring(i mod 1024);
      write(l, time'image(e.t) & " " & hx(e.a));
      if e.w = '1' then write(l, string'(" W ")); else write(l, string'(" R ")); end if;
      write(l, hx(e.d) & " sel " & std_logic'image(e.sl(1)) & std_logic'image(e.sl(0)));
      writeline(output, l);
    end loop;
    wait;
  end process;

  -- with TRACE > 0: every CPU write to the screen ($0400-$07FF) and every
  -- interrupt vector fetch ($FFFA-$FFFF), as they happen (max 3000 lines)
  process
    variable l : line;
    variable n : integer := 0;
  begin
    if TRACE = 0 then wait; end if;
    wait until d_rstn = '1';
    while not done and n < 3000 loop
      wait until (rising_edge(clk32) and d_ce = '1') or done;
      exit when done;
      if (d_we = '1' and d_addr(15 downto 10) = "000001")
         or (d_we = '0' and d_sel = "10" and d_addr(15 downto 3) = "1111111111111" and d_addr(2 downto 1) /= "00") then
        write(l, string'("EV ") & time'image(now) & " " & integer'image(to_integer(d_addr))
              & " " & std_logic'image(d_we) & " " & integer'image(to_integer(d_dout)));
        writeline(output, l);
        n := n + 1;
      end if;
    end loop;
    wait;
  end process;

  -- check of the boot copy, once the loader is done (LED 3)
  process
    type char_file_t is file of character;
    file f : char_file_t;
    variable c : character;
    variable st : file_open_status;
    variable n, bad : integer := 0;
    variable w : std_logic_vector(15 downto 0);
    variable v : integer;
    variable l : line;
  begin
    wait until led_n(3) = '0';
    wait for 1 us;                     -- the last PSRAM write is still in flight
    file_open(st, f, IMAGE, read_mode);
    while not endfile(f) and n < 16#5000# loop
      read(f, c);
      w := psram_read(0, (16#10000# + n) / 2);
      if n mod 2 = 0 then v := to_integer(unsigned(w(7 downto 0)));
      else v := to_integer(unsigned(w(15 downto 8))); end if;
      if v /= character'pos(c) then
        if bad < 4 then
          write(l, string'("  ROM byte ") & integer'image(n) & ": PSRAM " & integer'image(v)
                & ", image " & integer'image(character'pos(c)));
          writeline(output, l);
        end if;
        bad := bad + 1;
      end if;
      n := n + 1;
    end loop;
    file_close(f);
    write(l, string'("ROMs in PSRAM at ") & time'image(now) & ": " & integer'image(bad)
          & " of " & integer'image(n) & " bytes differ from the image"); writeline(output, l);
    wait;
  end process;

  -- boot state and screen dump every 10 ms
  process
    variable l : line;
    variable w, b : integer;
  begin
    for t in 1 to SIM_MS / 10 loop
      wait for 10 ms;
      write(l, string'("--- ") & integer'image(t * 10) & " ms  LEDs (1 = on) flash "
            & std_logic'image(not led_n(0)) & " overrun " & std_logic'image(not led_n(1))
            & " notready " & std_logic'image(not led_n(2)) & " roms " & std_logic'image(not led_n(3))
            & " hdmi_lock " & std_logic'image(not led_n(4)));
      writeline(output, l);
      for r in 0 to 24 loop
        write(l, string'("|"));
        for col in 0 to 39 loop
          w := 16#400# + r * 40 + col;
          b := to_integer(unsigned(psram_read(0, w / 2)));
          if w mod 2 = 1 then b := b / 256; else b := b mod 256; end if;
          write(l, scr2asc(b));
        end loop;
        write(l, string'("|"));
        writeline(output, l);
      end loop;
    end loop;
    done <= true;
    wait;
  end process;

  -- last full HDMI frame -> PPM (P6, 720 x HDMI_VACT), rewritten every frame
  process(clk_pix)
    type frame_t is array (0 to 720 * HDMI_VACT - 1) of std_logic_vector(23 downto 0);
    variable fr : frame_t;
    variable idx : integer := -1;
    variable vs_d : std_logic := '1';
    type char_file_t is file of character;
    file f : char_file_t;
    variable st : file_open_status;
    variable nfr : integer := 0;
    variable hdr : string(1 to 15) := "P6 720 " & integer'image(HDMI_VACT) & " 255" & LF;
  begin
    if rising_edge(clk_pix) then
      if vs = '0' and vs_d = '1' then          -- VSYNC starts: frame done
        if idx = 720 * HDMI_VACT then
          nfr := nfr + 1;
          file_open(st, f, CAP, write_mode);
          for i in hdr'range loop write(f, hdr(i)); end loop;
          for i in fr'range loop
            write(f, character'val(to_integer(unsigned(fr(i)(23 downto 16)))));
            write(f, character'val(to_integer(unsigned(fr(i)(15 downto 8)))));
            write(f, character'val(to_integer(unsigned(fr(i)(7 downto 0)))));
          end loop;
          file_close(f);
        end if;
        idx := 0;
      elsif de = '1' and idx >= 0 and idx < 720 * HDMI_VACT then
        fr(idx) := rgb;
        idx := idx + 1;
      end if;
      vs_d := vs;
    end if;
  end process;
end architecture;
