--
-- c64_sys.vhd : the whole C64 system of the Tang Nano 9K port except the
-- Gowin clock primitives and the TMDS serialisers (tn9k_c64_top), so it can
-- be simulated (sim/tb_c64.vhd). See tn9k_c64_top for the clocks.
--
-- Clocks (all from the 27 MHz crystal):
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
use work.c64_menu_pkg.all;
use work.c64_cfg_pkg.all;

entity c64_sys is
  generic (
    -- true : ROMs built into the bitstream (BSRAM as ROM, tools/make_roms.py);
    --        the SPI flash is not used (free for other applications)
    -- false: ROMs copied at boot from the SPI flash, FLASH_ADDR
    --        (tools/make_flash.py) to the PSRAM
    ROMS_IN_BSRAM : boolean := true;
    FLASH_ADDR    : integer := 16#000000#;
    -- uart_tx: false = echo of the characters typed in the terminal (CR is
    -- echoed as CR LF); true = debug report every ~1 s (see below)
    DEBUG_REPORT  : boolean := false
  );
  port (
    memclk      : in    std_logic;      -- 63 MHz
    memclk_p    : in    std_logic;      -- 63 MHz, 90 degrees
    clk32       : in    std_logic;      -- memclk / 2
    sys_lock    : in    std_logic;
    clk_pix     : in    std_logic;      -- = clk32, HDMI PLL
    pix_lock    : in    std_logic;      -- HDMI PLL locked
    vid_req     : out   std_logic;      -- menu key V: switch PAL / NTSC
    ntsc        : in    std_logic;      -- 0 PAL, 1 NTSC; changes with the PLLs in reset
    btn_s1_n    : in    std_logic;      -- reset
    btn_s2_n    : in    std_logic;      -- RESTORE
    led_n       : out   std_logic_vector(5 downto 0);

    -- TMDS symbols (to hdmi_phy) and the raster before encoding (debug / sim)
    q0, q1, q2  : out   std_logic_vector(9 downto 0);
    dbg_rgb     : out   std_logic_vector(23 downto 0);
    dbg_de, dbg_hs, dbg_vs : out std_logic;
    -- core memory bus (debug / sim)
    dbg_ram_ce, dbg_ram_we, dbg_c64_rstn : out std_logic;
    dbg_ram_addr : out unsigned(15 downto 0);
    dbg_rom_sel  : out std_logic_vector(1 downto 0);
    dbg_ram_din, dbg_ram_dout : out unsigned(7 downto 0);

    flash_cs_n  : out   std_logic;
    flash_clk   : out   std_logic;
    flash_mosi  : out   std_logic;
    flash_miso  : in    std_logic;

    uart_rx     : in    std_logic;
    uart_tx     : out   std_logic;

    -- IEC serial bus (disk drive port): open drain, '0' or released ('Z'),
    -- through a 5 V <-> 3.3 V open-drain level shifter
    iec_atn     : inout std_logic;
    iec_clk     : inout std_logic;
    iec_data    : inout std_logic;
    iec_reset   : inout std_logic;

    -- microSD (SPI mode), read by the menu cartridge through $DE00
    sd_sck      : out   std_logic;
    sd_mosi     : out   std_logic;
    sd_cs_n     : out   std_logic;
    sd_miso     : in    std_logic;

    joy_up, joy_down, joy_left, joy_right, joy_fire : in std_logic;
    joy_sel     : out   std_logic;      -- Genesis SELECT (DB9 pin 7)
    reconfig_n  : out   std_logic;      -- low: the FPGA reloads its own flash
    joy_fire2   : in    std_logic;      -- second button (POTX), active low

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

architecture rtl of c64_sys is

  -- resets
  signal por_cnt   : unsigned(7 downto 0) := (others => '0');
  signal mem_rstn  : std_logic := '0';
  signal ld_rst    : std_logic := '1';
  signal c64_rstn  : std_logic := '0';
  signal btn_s     : std_logic_vector(1 downto 0) := (others => '1');

  -- memory
  signal mem_ready, mem_ovr : std_logic;
  signal ram_addr  : unsigned(15 downto 0);
  signal ram_din, ram_dout : unsigned(7 downto 0);
  signal ram_ce, ram_we : std_logic;
  signal rom_sel   : std_logic_vector(1 downto 0);
  signal ld_act, ld_wr, ld_done, ld_seen : std_logic;
  signal ld_addr   : std_logic_vector(21 downto 0);
  signal ld_data   : std_logic_vector(7 downto 0);

  -- video / audio
  signal vic_color : unsigned(3 downto 0);
  signal pix_ena, hblank, vblank : std_logic;
  signal rgb       : std_logic_vector(23 downto 0);
  signal hs, vs, de, vlock : std_logic;
  signal hcnt : unsigned(10 downto 0);
  signal pix_rn : std_logic_vector(1 downto 0) := "00";
  signal vcnt : unsigned(9 downto 0);
  signal sid_l, sid_r : std_logic_vector(17 downto 0);
  signal a_req     : std_logic;
  signal a_req_s   : std_logic_vector(2 downto 0) := (others => '0');
  signal a_smp     : std_logic_vector(15 downto 0) := (others => '0');
  signal sd_acc    : unsigned(16 downto 0) := (others => '0');

  -- input
  signal usb_key   : std_logic_vector(7 downto 0);
  signal kbd_stb   : std_logic;
  signal joy       : std_logic_vector(6 downto 0);
  signal freeze_key : std_logic;

  component c64_pad
    port (
      clk : in std_logic;
      pin_up, pin_down, pin_left, pin_right, pin_6, pin_9 : in std_logic;
      sel : out std_logic;
      ukey : in std_logic_vector(5 downto 0);
      uon, ushift : in std_logic;
      kcode : out std_logic_vector(5 downto 0);
      kon, kshift : out std_logic;
      joy : out std_logic_vector(4 downto 0);
      menu, leave : out std_logic;
      fire2 : out std_logic;
      tick : out std_logic;
      kb_open : out std_logic;
      kb_idx : out std_logic_vector(2 downto 0));
  end component;
  signal uart_key  : std_logic_vector(5 downto 0);
  signal uart_on, uart_shift : std_logic;
  signal pad_joy   : std_logic_vector(4 downto 0);
  signal pad_menu, pad_leave, kb_open : std_logic;
  signal kb_idx    : std_logic_vector(2 downto 0);
  signal pad_tick  : std_logic;
  signal pad_fire2 : std_logic;

  -- cartridge port: menu cartridge and $DE00 I/O (c64_io)
  signal c64_reset : std_logic;              -- hard: power, loader, S1
  signal core_rstn : std_logic;              -- C64 core: hard or soft
  signal soft_cnt  : unsigned(7 downto 0) := (others => '0');
  signal launch    : std_logic;
  signal crt_type  : std_logic_vector(7 downto 0);
  signal exrom0, game0 : std_logic;
  signal crt_act   : std_logic;
  signal cart_dout : unsigned(7 downto 0);
  signal crt_exrom, crt_game : std_logic;
  signal cart_addr : std_logic_vector(21 downto 0);
  signal cart_rd   : std_logic;
  signal menu_h    : std_logic;
  signal romh, iof : std_logic;
  signal d1_wr     : std_logic;
  signal d1_addr   : std_logic_vector(21 downto 0);
  signal d1_data   : std_logic_vector(7 downto 0);
  -- die 1 traffic: menu (c64_io) or EasyFlash flash emulation (c64_cart)
  signal io_wr, fl_wr, d1_rd, d1_qv, dclr, flash_ovr : std_logic;
  signal io_addr, fl_addr : std_logic_vector(21 downto 0);
  signal io_data, fl_data, d1_q : std_logic_vector(7 downto 0);
  signal dirty     : std_logic_vector(15 downto 0);
  signal flash_q   : unsigned(7 downto 0);
  signal core_din  : unsigned(7 downto 0);
  signal c_exrom, c_game : std_logic;
  signal c_iodata  : unsigned(7 downto 0);
  signal dsk_mode, stub_sel : std_logic := '0';
  -- REU (1750, 512 KB in die 1 at 0x200000; src/c64/reu_lite.v)
  signal io_rd, reu_on, reu_rst, reu_cs, ff00_wr : std_logic;
  signal reu_req, reu_we, reu_done, reu_irq : std_logic;
  signal dma_req, dma_cycle, dma_we : std_logic;
  signal reu_addr  : std_logic_vector(18 downto 0);
  signal reu_wdat, reu_dout, dma_dout : std_logic_vector(7 downto 0);
  signal dma_din   : unsigned(7 downto 0);
  signal dma_addr  : std_logic_vector(15 downto 0);
  signal reu_wcnt  : unsigned(5 downto 0) := (others => '0');
  signal stub_q    : unsigned(7 downto 0) := (others => '0');
  signal joy_swap  : std_logic;
  signal joy_p1, joy_p2 : std_logic_vector(6 downto 0);
  signal iec_atn_o, iec_clk_o, iec_data_o : std_logic;
  signal iec_clk_s, iec_data_s : std_logic_vector(1 downto 0);
  signal pot_p1, pot_p2 : std_logic_vector(7 downto 0);
  signal phi2_n    : std_logic;
  signal ioe, roml : std_logic;
  signal io_dout   : unsigned(7 downto 0);
  signal cart_en   : std_logic;
  signal menu_rd   : std_logic;
  signal io_dstart : std_logic;
  signal io_ddata  : std_logic_vector(7 downto 0);
  signal dbg_busy  : std_logic;
  signal restore_s : std_logic_vector(1 downto 0) := (others => '0');

  signal hb_cnt    : unsigned(24 downto 0) := (others => '0');

  -- UART debug report
  signal phi_cpu   : std_logic;
  signal fl_first  : std_logic_vector(7 downto 0) := (others => '0');
  signal fl_got    : std_logic := '0';
  signal fl_sum    : unsigned(15 downto 0) := (others => '0');
  signal cpu_a     : unsigned(15 downto 0) := (others => '0');
  signal cpu_d     : unsigned(7 downto 0) := (others => '0');
  signal cpu_pend  : std_logic := '0';
  signal vframes   : unsigned(7 downto 0) := (others => '0');
  signal vb_d      : std_logic := '0';
  signal st        : std_logic_vector(7 downto 0);

  -- terminal echo
  signal rx_data   : std_logic_vector(7 downto 0);
  signal rx_valid  : std_logic;
  signal echo_off  : std_logic;
  signal e_start, e_busy, e_lf : std_logic := '0';
  signal e_data    : std_logic_vector(7 downto 0) := (others => '0');
begin
  ---------------------------------------------------------------- resets
  process(clk32, sys_lock)
  begin
    if sys_lock = '0' then
      por_cnt  <= (others => '0');
      mem_rstn <= '0';
      ld_rst   <= '1';
      c64_rstn <= '0';
    elsif rising_edge(clk32) then
      btn_s <= btn_s(0) & (btn_s1_n and not pad_menu);
      if por_cnt /= 255 then
        por_cnt <= por_cnt + 1;
      end if;
      mem_rstn <= '1';
      if por_cnt = 255 then
        ld_rst <= '0';
      end if;
      c64_rstn <= ld_done and mem_ready and btn_s(1);
    end if;
  end process;

  ---------------------------------------------------------------- memory
  u_mem : entity work.c64_mem
    generic map (FREQ => MEMCLK_MAX, LATENCY => 3, ROMS_IN_BSRAM => ROMS_IN_BSRAM)
    port map (
      clk => memclk, clk_p => memclk_p, clk32 => clk32, resetn => mem_rstn,
      ready => mem_ready, overrun => mem_ovr,
      ram_ce => ram_ce, ram_we => ram_we, ram_addr => ram_addr,
      ram_dout => ram_dout, rom_sel => rom_sel, menu_rd => menu_rd, menu_h => menu_h,
      ram_din => ram_din,
      cart_rd => cart_rd, cart_addr => cart_addr,
      d1_wr => d1_wr, d1_addr => d1_addr, d1_data => d1_data,
      d1_rd => d1_rd, d1_q => d1_q, d1_qv => d1_qv,
      ld_act => ld_act, ld_wr => ld_wr, ld_addr => ld_addr, ld_data => ld_data,
      O_psram_ck => O_psram_ck, O_psram_ck_n => O_psram_ck_n,
      IO_psram_rwds => IO_psram_rwds, IO_psram_dq => IO_psram_dq,
      O_psram_reset_n => O_psram_reset_n, O_psram_cs_n => O_psram_cs_n);

  g_ld : if not ROMS_IN_BSRAM generate
  u_ld : entity work.flash_loader
    generic map (FLASH_ADDR => FLASH_ADDR, PSRAM_ADDR => 16#010000#, LEN => 16#5000#)
    port map (
      clk => clk32, rst => ld_rst, mem_ready => mem_ready,
      ld_act => ld_act, ld_wr => ld_wr, ld_addr => ld_addr, ld_data => ld_data,
      done => ld_done, seen => ld_seen,
      flash_cs_n => flash_cs_n, flash_clk => flash_clk,
      flash_mosi => flash_mosi, flash_miso => flash_miso);
  end generate;

  -- ROMs in BSRAM: no boot copy, the flash stays deselected
  g_nold : if ROMS_IN_BSRAM generate
    ld_act  <= '0';
    ld_wr   <= '0';
    ld_addr <= (others => '0');
    ld_data <= (others => '0');
    ld_done <= not ld_rst;
    ld_seen <= '0';
    flash_cs_n <= '1';
    flash_clk  <= '0';
    flash_mosi <= '1';
  end generate;

  ---------------------------------------------------------------- C64
  -- joystick in port 2 (CIA1 PA): bit 0 up, 1 down, 2 left, 3 right, 4 fire
  u_pad : c64_pad
    port map (clk => clk32, pin_up => joy_up, pin_down => joy_down,
              pin_left => joy_left, pin_right => joy_right, pin_6 => joy_fire,
              pin_9 => joy_fire2, sel => joy_sel,
              ukey => uart_key, uon => uart_on, ushift => uart_shift,
              kcode => usb_key(5 downto 0), kon => kbd_stb, kshift => usb_key(6),
              joy => pad_joy, menu => pad_menu, leave => pad_leave,
              kb_open => kb_open, kb_idx => kb_idx, tick => pad_tick, fire2 => pad_fire2);
  reconfig_n <= '0' when pad_leave = '1' else 'Z';
  joy <= "00" & pad_joy;

  process(clk32)
  begin
    if rising_edge(clk32) then
      restore_s <= restore_s(0) & not btn_s2_n;
    end if;
  end process;

  -- port 2 (CIA1 PA, joyB) by default, port 1 (CIA1 PB, joyA) when the
  -- menu sets JOYSWAP ($DE0B)
  joy_p1 <= joy when joy_swap = '1' else (others => '0');
  joy_p2 <= (others => '0') when joy_swap = '1' else joy;

  -- POT lines (the core reads them inverted: x"00" = nothing connected).
  -- Second button (C of the pad) on POTX, the same on both ports: picking the
  -- joystick's port costs logic the chip does not have
  pot_p2 <= (others => pad_fire2);
  pot_p1 <= (others => pad_fire2);

  -- IEC bus: no external drive is ever used (disks come from the SD card
  -- through the disk-mode LOAD). The pins float and the weak pull-ups let
  -- CLK / DATA read low at random, so the KERNAL saw a "present" device 8 and
  -- games with their own drive detection (Sonic) started an IEC fast loader
  -- and hung. The core sees an empty bus: each line reads back only what the
  -- C64 itself drives, and the pins stay high impedance.
  iec_atn   <= 'Z';
  iec_clk   <= 'Z';
  iec_data  <= 'Z';
  iec_reset <= 'Z';
  iec_clk_s  <= iec_clk_o  & iec_clk_o;
  iec_data_s <= iec_data_o & iec_data_o;

  u_c64 : entity work.fpga64_sid_iec
    port map (
      clk32 => clk32, reset_n => core_rstn, bios => "00",
      pause => '0', pause_out => open,
      usb_key => usb_key, kbd_strobe => kbd_stb, kbd_reset => '0', shift_mod => "00",
      ramAddr => ram_addr, ramDin => core_din, ramDout => ram_dout,
      ramCE => ram_ce, ramWE => ram_we, rom_sel => rom_sel,
      io_cycle => open, ext_cycle => open, refresh => open,
      cia_mode => '0', turbo_mode => "00", turbo_speed => "00",
      vic_variant => "00", ntscMode => ntsc,
      hsync => hblank, vsync => vblank, vic_color => vic_color, pix_ena => pix_ena,
      phi => phi_cpu, phi2_p => open, phi2_n => phi2_n,
      -- 8K cartridge (EXROM low) while the menu is enabled; $DE00 I/O
      game => c_game, exrom => c_exrom, io_rom => '0', io_ext => '1', io_data => c_iodata,
      irq_n => '1', nmi_n => not (freeze_key or restore_s(1)), nmi_ack => open,
      romL => roml, romH => romh, UMAXromH => open,
      IO7 => open, IOE => ioe, IOF => iof,
      freeze_key => freeze_key, mod_key => open, tape_play => open,
      dma_req => dma_req, dma_cycle => dma_cycle, dma_addr => unsigned(dma_addr),
      dma_dout => unsigned(dma_dout), dma_din => dma_din, dma_we => dma_we,
      irq_ext_n => not reu_irq,
      joyA => joy_p1, joyB => joy_p2,
      pot1 => pot_p1, pot2 => x"00", pot3 => pot_p2, pot4 => x"00",
      audio_l => sid_l, audio_r => sid_r,
      sid_filter => "11", sid_ver => "00", sid_mode => "000", sid_cfg => "0000",
      sid_fc_off_l => (others => '0'), sid_fc_off_r => (others => '0'),
      sid_ld_clk => clk32, sid_ld_addr => (others => '0'),
      sid_ld_data => (others => '0'), sid_ld_wr => '0', sid_digifix => '0',
      pb_i => x"FF", pb_o => open, pa2_i => '1', pa2_o => open, pc2_n_o => open,
      flag2_n_i => '1', sp2_i => '1', sp2_o => open, sp1_i => '1', sp1_o => open,
      cnt2_i => '1', cnt2_o => open, cnt1_i => '1', cnt1_o => open,
      iec_data_o => iec_data_o, iec_data_i => iec_data_s(1),
      iec_clk_o => iec_clk_o, iec_clk_i => iec_clk_s(1),
      iec_atn_o => iec_atn_o,
      c64rom_addr => (others => '0'), c64rom_data => (others => '0'), c64rom_wr => '0',
      cass_motor => open, cass_write => open, cass_sense => '1', cass_read => '1');

  ---------------------------------------------------------------- cartridge
  -- Hard reset (power, loader, S1): back to the menu. Soft reset (LAUNCH):
  -- only the C64 core, 255 clk32, the cartridge set-up survives.
  c64_reset <= not c64_rstn;
  process(clk32)
  begin
    if rising_edge(clk32) then
      if launch = '1' then
        soft_cnt <= (others => '1');
      elsif soft_cnt /= 0 then
        soft_cnt <= soft_cnt - 1;
      end if;
    end if;
  end process;
  core_rstn <= '1' when c64_rstn = '1' and soft_cnt = 0 else '0';

  -- menu cartridge: 16K mode (ROML $8000 8K + ROMH $A000 4K) from BSRAM,
  -- CPU reads only; writes go to the RAM below
  menu_rd <= (roml or romh) and cart_en and not crt_act and not ram_we;
  menu_h  <= romh;
  -- CRT: CPU reads of ROML / ROMH from PSRAM die 1
  cart_rd <= (roml or romh) and crt_act and not ram_we and not flash_ovr;
  -- EasyFlash flash busy / autoselect: the CPU reads status or ID
  core_din <= flash_q when flash_ovr = '1' and (roml = '1' or romh = '1') else ram_din;

  -- die 1: the menu (image, menu mode), the flash (CRT mode), the REU
  d1_wr   <= io_wr or fl_wr or (reu_req and reu_we);
  d1_rd   <= io_rd or (reu_req and not reu_we);
  d1_addr <= fl_addr when fl_wr = '1' else
             "100" & reu_addr when reu_req = '1' else io_addr;
  d1_data <= fl_data when fl_wr = '1' else
             reu_wdat when reu_req = '1' else io_data;

  c_exrom  <= crt_exrom when crt_act = '1' else not cart_en;
  c_game   <= crt_game  when crt_act = '1' else not cart_en;
  c_iodata <= cart_dout when crt_act = '1' else
              stub_q    when stub_sel = '1' else
              unsigned(reu_dout) when reu_on = '1' and iof = '1' else io_dout;

  -- disk mode: the KERNAL LOAD stub (32 bytes, menu crt0.s) at $DFE0, read
  -- on the CPU access pulse like the c64_io registers
  process(clk32)
  begin
    if rising_edge(clk32) then
      if phi2_n = '1' then
        stub_sel <= iof and dsk_mode and ram_addr(7) and ram_addr(6) and ram_addr(5);
        stub_q   <= unsigned(STUB_ROM(to_integer(ram_addr(4 downto 0))));
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- REU
  -- on while a program runs (not in the menu, not with a CRT: EasyFlash RAM
  -- is at $DF00 too); $DFE0-$DFFF belong to the disk-mode stub
  reu_on  <= not cart_en and not crt_act;
  reu_rst <= not core_rstn or not reu_on;
  reu_cs  <= iof and reu_on and not (dsk_mode and ram_addr(7) and ram_addr(6) and ram_addr(5));
  ff00_wr <= '1' when phi2_n = '1' and ram_we = '1' and ram_addr = x"FF00" else '0';
  -- REU RAM done: reads when the byte is back, writes after 40 clk (die 1
  -- takes one request at a time)
  process(clk32)
  begin
    if rising_edge(clk32) then
      if reu_req = '1' and reu_we = '1' then
        reu_wcnt <= to_unsigned(40, 6);
      elsif reu_wcnt /= 0 then
        reu_wcnt <= reu_wcnt - 1;
      end if;
    end if;
  end process;
  reu_done <= '1' when d1_qv = '1' or reu_wcnt = 1 else '0';

  u_reu : entity work.reu_lite
    port map (
      clk => clk32, reset => reu_rst,
      dma_req => dma_req, dma_cycle => dma_cycle, dma_addr => dma_addr,
      dma_dout => dma_dout, dma_din => std_logic_vector(dma_din), dma_we => dma_we,
      ram_req => reu_req, ram_we => reu_we, ram_done => reu_done,
      ram_addr => reu_addr, ram_dout => reu_wdat, ram_din => d1_q,
      cpu_addr => std_logic_vector(ram_addr(4 downto 0)), cpu_cs => reu_cs,
      cpu_we => ram_we, cpu_dout => std_logic_vector(ram_dout), cpu_din => reu_dout,
      ff00_wr => ff00_wr, irq => reu_irq);

  u_io : entity work.c64_io
    port map (
      clk => clk32, hard_reset => c64_reset, por => ld_rst, crt_active => crt_act,
      ioe => ioe, phi2_n => phi2_n, we => ram_we, addr => ram_addr(7 downto 0),
      din => ram_dout, dout => io_dout,
      cart_en => cart_en, joy_swap => joy_swap, vid_req => vid_req, disk_mode => dsk_mode,
      launch => launch, crt_type => crt_type, exrom0 => exrom0, game0 => game0,
      d1_wr => io_wr, d1_addr => io_addr, d1_data => io_data,
      d1_rd => io_rd, d1_q => d1_q, d1_qv => d1_qv,
      dirty => dirty, dirty_clr => dclr,
      sd_sck => sd_sck, sd_mosi => sd_mosi, sd_cs_n => sd_cs_n, sd_miso => sd_miso,
      dbg_start => io_dstart, dbg_data => io_ddata,
      rx_data => rx_data, rx_valid => rx_valid, echo_off => echo_off, dbg_busy => dbg_busy);

  u_cart : entity work.c64_cart
    port map (
      clk => clk32, hard_reset => c64_reset,
      launch => launch, crt_type => crt_type, exrom0 => exrom0, game0 => game0,
      active => crt_act,
      ioe => ioe, iof => iof, phi2_n => phi2_n, we => ram_we, addr => ram_addr,
      din => ram_dout, dout => cart_dout,
      roml => roml, romh => romh, exrom => crt_exrom, game => crt_game,
      cart_addr => cart_addr,
      por => ld_rst, flash_ovr => flash_ovr, flash_q => flash_q,
      fl_wr => fl_wr, fl_addr => fl_addr, fl_data => fl_data,
      dirty => dirty, dirty_clr => dclr);

  u_kbd : entity work.uart_c64key
    generic map (CLK_HZ => UART_HZ, BAUD => 115200)
    port map (clk => clk32, rx => uart_rx, tick => pad_tick,
              key_code => uart_key, key_on => uart_on, key_shift => uart_shift,
              rx_data => rx_data, rx_valid => rx_valid);
  usb_key(7) <= '0';

  ---------------------------------------------------------------- debug
  -- One line every 2^25 clk32 (~1.07 s) on uart_tx (the USB serial port of
  -- the board, the same one as the keyboard), 115200 8N1:
  --   C64 ST=ss FB=ff CK=cccc A=aaaa D=dd VF=vv
  --   ST bit 0 flash answered, 1 ROMs copied, 2 PSRAM ready, 3 PSRAM overrun
  --      (error), 4 HDMI raster locked, 5 C64 out of reset
  --   FB first byte copied from the flash (BASIC $A000: 94 with stock ROMs)
  --   CK 16-bit sum of the bytes copied (tools/make_flash.py prints it)
  --   (with ROMS_IN_BSRAM there is no copy: ST bit 0, FB and CK stay 0, bit 1
  --   is set when the reset ends)
  --   A / D  last CPU-half memory request and the byte read for it
  --   VF VIC frames (vblank count)
  process(clk32)
  begin
    if rising_edge(clk32) then
      if ld_act = '1' and ld_wr = '1' then
        fl_sum <= fl_sum + unsigned(ld_data);
        if fl_got = '0' then
          fl_first <= ld_data;
          fl_got <= '1';
        end if;
      end if;
      -- CPU half request (phi = 1); its data is on ram_din at the next
      -- request, in the VIC half
      if ram_ce = '1' then
        if phi_cpu = '1' then
          cpu_a <= ram_addr;
          cpu_pend <= '1';
        elsif cpu_pend = '1' then
          cpu_d <= ram_din;
          cpu_pend <= '0';
        end if;
      end if;
      vb_d <= vblank;
      if vblank = '1' and vb_d = '0' then
        vframes <= vframes + 1;
      end if;
      if ld_rst = '1' then
        fl_sum <= (others => '0');
        fl_got <= '0';
      end if;
    end if;
  end process;

  st <= "00" & c64_rstn & vlock & mem_ovr & mem_ready & ld_done & ld_seen;

  g_rep : if DEBUG_REPORT generate
  dbg_busy <= '0';
  u_rep : entity work.uart_report
    generic map (
      TPL => "C64 ST=## FB=## CK=#### A=#### D=## VF=##" & CR & LF,
      NNIB => 16, CLKS_PER_BIT => UART_HZ / 115200, PERIOD_BITS => 25)
    port map (
      clk  => clk32,
      snap => st & fl_first & std_logic_vector(fl_sum) & std_logic_vector(cpu_a)
              & std_logic_vector(cpu_d) & std_logic_vector(vframes),
      tx   => uart_tx);
  end generate;

  -- echo: each received character back; after a CR, an LF. Typing is far
  -- slower than 115200 bauds, so a character never arrives while busy.
  -- Also the bytes the menu writes to $DE09 (it waits while dbg_busy).
  g_echo : if not DEBUG_REPORT generate
    dbg_busy <= e_busy or e_start or e_lf;

    process(clk32)
    begin
      if rising_edge(clk32) then
        e_start <= '0';
        if io_dstart = '1' then
          e_data  <= io_ddata;
          e_start <= '1';
        elsif rx_valid = '1' and echo_off = '0' then
          e_data  <= rx_data;
          e_start <= '1';
          e_lf    <= '0';
          if rx_data = x"0D" then
            e_lf <= '1';
          end if;
        elsif e_lf = '1' and e_busy = '0' and e_start = '0' then
          e_data  <= x"0A";
          e_start <= '1';
          e_lf    <= '0';
        end if;
      end if;
    end process;

    u_echo : entity work.uart_tx
      generic map (CLKS_PER_BIT => UART_HZ / 115200)
      port map (clk => clk32, start => e_start, data => e_data, busy => e_busy,
                tx => uart_tx);
  end generate;

  ---------------------------------------------------------------- video
  process(clk_pix, pix_lock)
  begin
    if pix_lock = '0' then
      pix_rn <= "00";
    elsif rising_edge(clk_pix) then
      pix_rn <= pix_rn(0) & '1';
    end if;
  end process;

  u_v2h : entity work.vic2hdmi
    port map (
      ntsc => ntsc,
      clk32 => clk32, pix_ena => pix_ena, color => vic_color,
      hblank => hblank, vblank => vblank,
      kb_open => kb_open, kb_idx => kb_idx,
      clk_pix => clk_pix, hdmi_rgb => rgb, hdmi_hs => hs, hdmi_vs => vs,
      hdmi_de => de, h_cnt => hcnt, v_cnt => vcnt, locked => vlock);

  u_tx : entity work.hdmi_tx
    generic map (FULL => true, H_ACT => 720)
    port map (
      clk => clk_pix, rst_n => pix_rn(1), ntsc => ntsc, h_cnt => hcnt, v_cnt => vcnt, hs => hs, vs => vs, de => de,
      rgb => rgb, audio_req => a_req, audio => a_smp, q0 => q0, q1 => q1, q2 => q2);

  dbg_rgb <= rgb;
  dbg_ram_ce <= ram_ce; dbg_ram_we <= ram_we; dbg_c64_rstn <= c64_rstn;
  dbg_ram_addr <= ram_addr; dbg_rom_sel <= rom_sel;
  dbg_ram_din <= ram_din; dbg_ram_dout <= ram_dout;
  dbg_de  <= de;
  dbg_hs  <= hs;
  dbg_vs  <= vs;

  ---------------------------------------------------------------- audio
  -- HDMI: a new sample is taken right after each audio_req toggle and stays
  -- stable until hdmi_tx reads it at its next 48 kHz tick.
  -- PWM: first-order sigma-delta of the same sample at 31.5 MHz.
  process(clk32)
  begin
    if rising_edge(clk32) then
      a_req_s <= a_req_s(1 downto 0) & a_req;
      if a_req_s(2) /= a_req_s(1) then
        a_smp <= sid_l(17 downto 2);
      end if;
      sd_acc <= ('0' & sd_acc(15 downto 0))
                + unsigned(not sid_l(17) & sid_l(16 downto 2));
    end if;
  end process;
  audio_l <= sd_acc(16);
  audio_r <= sd_acc(16);

  ---------------------------------------------------------------- LEDs
  process(clk32)
  begin
    if rising_edge(clk32) then
      hb_cnt <= hb_cnt + 1;
    end if;
  end process;

  led_n(0) <= not ld_seen;
  led_n(1) <= not mem_ovr;
  led_n(2) <= mem_ready;
  led_n(3) <= not ld_done;
  led_n(4) <= not vlock;
  led_n(5) <= not hb_cnt(24);
end architecture;
