--
-- c64_mem.vhd : C64 memory on the Tang Nano 9K embedded PSRAM (die 0).
--
-- clk   = memclk (63 MHz), clk32 = memclk / 2 (31.5 MHz) from the same PLL
--         (rising edges of clk32 coincide with rising edges of clk).
--
-- Core port (clk32 domain), FPGA64 timing as patched for the TN9K:
--   ram_ce is a one-slot (one clk32) pulse at CYCLE_EXT1 (VIC half) or
--   CYCLE_CPU1 (CPU half), with ram_addr / ram_we / ram_dout / rom_sel valid.
--   It is registered here (end of the slot) and the read is issued on the
--   memclk side in the next slot. A fixed-latency read takes 8 + 2*LATENCY =
--   14 memclk = 7 slots after it is accepted; the byte is registered back in
--   the clk32 domain: ram_din is valid from slot 12 / CPU12 (simulated in
--   sim/tb_mem), 3 slots before the VIC (end of VIC3 / CPUF) and the CPU
--   (end of CPUE) take it. ram_din keeps the last read byte until the next
--   read completes.
--
-- ROMs: with ROMS_IN_BSRAM (default) they are read from c64_roms (BSRAM,
-- contents in the bitstream), ram_din valid 3 clk32 after ram_ce.
-- Otherwise from the PSRAM:
--
-- PSRAM map (byte addresses of die 0):
--   0x000000-0x00FFFF  C64 RAM (64 KB)
--   0x010000-0x011FFF  BASIC   (rom_sel 01)
--   0x012000-0x013FFF  KERNAL  (rom_sel 10)
--   0x014000-0x014FFF  CHARGEN (rom_sel 11)
--   (0x100000-...      cartridge images, later)
--
-- Loader port (clk32 domain): ld_act = '1' while the boot loader owns the
-- memory (the core requests are ignored), ld_wr is a one-clk32 pulse with
-- ld_addr / ld_data; pulses must be at least 8 clk32 apart.
--
-- ready   = '1' once the PSRAM is configured (~160 us after resetn).
-- overrun = sticky '1' if a request arrived while the channel was busy.
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity c64_mem is
  generic (
    FREQ    : integer := 63000000;
    LATENCY : integer := 3;
    -- true : BASIC / KERNAL / CHARGEN in BSRAM used as ROM (c64_roms, built
    --        into the bitstream); rom_sel /= 00 reads do not use the PSRAM
    -- false: ROMs in the PSRAM at 0x010000 (copied from the SPI flash)
    ROMS_IN_BSRAM : boolean := true
  );
  port (
    clk         : in    std_logic;     -- memclk
    clk_p       : in    std_logic;     -- memclk, 90 degrees
    clk32       : in    std_logic;     -- memclk / 2
    resetn      : in    std_logic;
    ready       : out   std_logic;
    overrun     : out   std_logic;

    -- core (clk32)
    ram_ce      : in    std_logic;
    ram_we      : in    std_logic;
    ram_addr    : in    unsigned(15 downto 0);
    ram_dout    : in    unsigned(7 downto 0);   -- from the core
    rom_sel     : in    std_logic_vector(1 downto 0);
    menu_rd     : in    std_logic := '0';       -- read of the menu cartridge
    menu_h      : in    std_logic := '0';       -- ... in ROMH ($A000), BSRAM
    ram_din     : out   unsigned(7 downto 0);   -- to the core

    -- cartridge (die 1, see c64_cart): with ram_ce, a CPU read of the CRT
    -- ROM at cart_addr; d1_wr writes the image (menu), pulses >= 4 clk32
    -- apart, never together with cart reads
    cart_rd     : in    std_logic := '0';
    cart_addr   : in    std_logic_vector(21 downto 0) := (others => '0');
    d1_wr       : in    std_logic := '0';
    d1_addr     : in    std_logic_vector(21 downto 0) := (others => '0');
    d1_data     : in    std_logic_vector(7 downto 0) := (others => '0');
    -- die 1 read for the menu (c64_io read-ahead): result on d1_q, d1_qv
    -- one clk32 pulse; never together with cartridge reads (menu mode)
    d1_rd       : in    std_logic := '0';
    d1_q        : out   std_logic_vector(7 downto 0);
    d1_qv       : out   std_logic;

    -- boot loader (clk32)
    ld_act      : in    std_logic;
    ld_wr       : in    std_logic;
    ld_addr     : in    std_logic_vector(21 downto 0);
    ld_data     : in    std_logic_vector(7 downto 0);

    -- embedded PSRAM: die 0 C64 RAM (and ROMs in flash mode), die 1 CRT
    O_psram_ck      : out   std_logic_vector(1 downto 0);
    O_psram_ck_n    : out   std_logic_vector(1 downto 0);
    IO_psram_rwds   : inout std_logic_vector(1 downto 0);
    IO_psram_dq     : inout std_logic_vector(15 downto 0);
    O_psram_reset_n : out   std_logic_vector(1 downto 0);
    O_psram_cs_n    : out   std_logic_vector(1 downto 0)
  );
end entity;

architecture rtl of c64_mem is
  -- clk32 side: registered request (toggle = new request)
  signal q_tgl   : std_logic := '0';
  signal q_wr    : std_logic := '0';
  signal q_adr   : std_logic_vector(21 downto 0) := (others => '0');
  signal q_dat   : std_logic_vector(7 downto 0) := (others => '0');

  -- memclk side
  signal t_s, t_d : std_logic := '0';
  signal rd, wr  : std_logic := '0';
  signal adr     : std_logic_vector(21 downto 0) := (others => '0');
  signal din     : std_logic_vector(15 downto 0) := (others => '0');
  signal dout    : std_logic_vector(15 downto 0);
  signal busy    : std_logic;
  signal ready_i : std_logic := '0';
  signal ovr     : std_logic := '0';
  type st_t is (S_IDLE, S_ISSUE, S_BUSY);
  signal st      : st_t := S_IDLE;
  signal is_rd   : std_logic := '0';
  signal rbyte   : std_logic_vector(7 downto 0) := (others => '1');
  signal rdone   : std_logic := '0';     -- toggles when rbyte is updated

  -- back in clk32
  signal r_s, r_d : std_logic := '0';
  signal din_i   : unsigned(7 downto 0) := (others => '1');

  -- BSRAM ROMs: address registered on ram_ce, data 1 clk later, to din_i
  -- 2 clk after ram_ce (slot EXT3 / CPU3)
  signal rom_a   : unsigned(12 downto 0) := (others => '0');
  signal rom_s   : std_logic_vector(2 downto 0) := "000";
  signal is_rom  : std_logic;
  signal rom_go  : std_logic_vector(1 downto 0) := "00";
  signal rom_q   : std_logic_vector(7 downto 0);

  -- die 1 (cartridge): same scheme as die 0
  signal q1_tgl, q1_wr : std_logic := '0';
  signal q1_adr  : std_logic_vector(21 downto 0) := (others => '0');
  signal q1_dat  : std_logic_vector(7 downto 0) := (others => '0');
  signal t1_s, t1_d : std_logic := '0';
  signal rd1, wr1 : std_logic := '0';
  signal adr1    : std_logic_vector(21 downto 0) := (others => '0');
  signal din1    : std_logic_vector(15 downto 0) := (others => '0');
  signal dout1   : std_logic_vector(15 downto 0);
  signal busy1   : std_logic;
  signal st1     : st_t := S_IDLE;
  signal is_rd1  : std_logic := '0';
  signal rbyte1  : std_logic_vector(7 downto 0) := (others => '1');
  signal rdone1, r1_s, r1_d : std_logic := '0';
  signal q1_io, io1  : std_logic := '0';     -- request from d1_rd (menu)
  signal d1_q_i  : std_logic_vector(7 downto 0) := (others => '1');
  signal d1_qv_i : std_logic := '0';
begin
  d1_q  <= d1_q_i;
  d1_qv <= d1_qv_i;
  -- served by c64_roms: a ROM region, or the menu cartridge
  is_rom  <= '1' when ROMS_IN_BSRAM and (rom_sel /= "00" or menu_rd = '1') else '0';

  ready   <= ready_i;
  overrun <= ovr;
  ram_din <= din_i;

  ---------------------------------------------------------------- clk32
  process(clk32)
    variable a : unsigned(21 downto 0);
  begin
    if rising_edge(clk32) then
      if ld_act = '1' then
        if ld_wr = '1' then
          q_adr <= ld_addr;
          q_dat <= ld_data;
          q_wr  <= '1';
          q_tgl <= not q_tgl;
        end if;
      elsif ram_ce = '1' and is_rom = '1' then
        rom_a <= ram_addr(12 downto 0);
        if menu_rd = '1' then rom_s <= "10" & menu_h; else rom_s <= '0' & rom_sel; end if;
      elsif ram_ce = '1' and cart_rd = '1' then
        null;                                   -- die 1, below
      elsif ram_ce = '1' then
        case rom_sel is
          when "01"   => a := to_unsigned(16#010000#, 22) + ram_addr(12 downto 0);
          when "10"   => a := to_unsigned(16#012000#, 22) + ram_addr(12 downto 0);
          when "11"   => a := to_unsigned(16#014000#, 22) + ram_addr(11 downto 0);
          when others => a := resize(ram_addr, 22);
        end case;
        q_adr <= std_logic_vector(a);
        q_dat <= std_logic_vector(ram_dout);
        q_wr  <= ram_we and not (rom_sel(1) or rom_sel(0));
        q_tgl <= not q_tgl;
      end if;

      -- die 1: image writes, cartridge reads
      if d1_wr = '1' then
        q1_adr <= d1_addr;
        q1_dat <= d1_data;
        q1_wr  <= '1';
        q1_io  <= '0';
        q1_tgl <= not q1_tgl;
      elsif d1_rd = '1' then
        q1_adr <= d1_addr;
        q1_wr  <= '0';
        q1_io  <= '1';
        q1_tgl <= not q1_tgl;
      elsif ram_ce = '1' and cart_rd = '1' and ld_act = '0' and is_rom = '0' then
        q1_adr <= cart_addr;
        q1_wr  <= '0';
        q1_io  <= '0';
        q1_tgl <= not q1_tgl;
      end if;

      -- read data back. rdone / rbyte change on a memclk edge that can be
      -- the same instant as this clk32 edge. The timing analysis assumes no
      -- skew between memclk and clk32 (CLKOUT / CLKOUTD of the PLL), but on
      -- the chip a few hundred ps decide if the toggle is seen at this edge
      -- or the next one, and a register that saw it while its neighbour did
      -- not lost the read (the byte never reached the CPU). Which registers
      -- were at risk changed with the placement: small unrelated changes
      -- broke the disk loads. Now the toggle first goes through r_s: it is
      -- detected exactly once (r_s /= r_d), one or two clk32 later, and
      -- rbyte has been stable for at least one clk32 by then.
      r_s <= rdone;
      r_d <= r_s;
      if r_s /= r_d then
        din_i <= unsigned(rbyte);
      end if;
      r1_s <= rdone1;
      r1_d <= r1_s;
      d1_qv_i <= '0';
      if r1_s /= r1_d then
        if io1 = '1' then                       -- menu read-ahead
          d1_q_i  <= rbyte1;
          d1_qv_i <= '1';
        else                                    -- cartridge read: to the CPU
          din_i <= unsigned(rbyte1);
        end if;
      end if;

      rom_go <= rom_go(0) & '0';
      if ld_act = '0' and ram_ce = '1' and is_rom = '1' then
        rom_go(0) <= '1';
      end if;
      if rom_go(1) = '1' then
        din_i <= unsigned(rom_q);
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- memclk
  process(clk)
  begin
    if rising_edge(clk) then
      rd <= '0';
      wr <= '0';
      -- q_tgl: clk32 register, can change at this very edge (see r_s):
      -- one more stage, so q_adr / q_dat / q_wr are stable when taken
      t_s <= q_tgl;
      t_d <= t_s;
      if busy = '0' and busy1 = '0' then
        ready_i <= '1';
      end if;

      case st is
        when S_IDLE =>
          if t_s /= t_d and ready_i = '1' then
            adr   <= q_adr;
            din   <= q_dat & q_dat;
            is_rd <= not q_wr;
            if q_wr = '1' then wr <= '1'; else rd <= '1'; end if;
            st <= S_ISSUE;
          end if;
        when S_ISSUE =>               -- accepted by the channel at this edge
          st <= S_BUSY;
        when S_BUSY =>
          if busy = '0' then
            if is_rd = '1' then
              if adr(0) = '0' then
                rbyte <= dout(7 downto 0);
              else
                rbyte <= dout(15 downto 8);
              end if;
              rdone <= not rdone;
            end if;
            st <= S_IDLE;
          end if;
      end case;
      if st /= S_IDLE and t_s /= t_d then
        ovr <= '1';
      end if;

      if resetn = '0' then
        st <= S_IDLE;
        ready_i <= '0';
        ovr <= '0';
      end if;
    end if;
  end process;

  -- die 1, same state machine as die 0
  process(clk)
  begin
    if rising_edge(clk) then
      rd1 <= '0';
      wr1 <= '0';
      t1_s <= q1_tgl;                 -- one more stage, as t_s
      t1_d <= t1_s;
      case st1 is
        when S_IDLE =>
          if t1_s /= t1_d and ready_i = '1' then
            adr1   <= q1_adr;
            din1   <= q1_dat & q1_dat;
            is_rd1 <= not q1_wr;
            io1    <= q1_io;
            if q1_wr = '1' then wr1 <= '1'; else rd1 <= '1'; end if;
            st1 <= S_ISSUE;
          end if;
        when S_ISSUE =>
          st1 <= S_BUSY;
        when S_BUSY =>
          if busy1 = '0' then
            if is_rd1 = '1' then
              if adr1(0) = '0' then
                rbyte1 <= dout1(7 downto 0);
              else
                rbyte1 <= dout1(15 downto 8);
              end if;
              rdone1 <= not rdone1;
            end if;
            st1 <= S_IDLE;
          end if;
      end case;
      if resetn = '0' then
        st1 <= S_IDLE;
      end if;
    end if;
  end process;

  g_roms : if ROMS_IN_BSRAM generate
    u_roms : entity work.c64_roms
      port map (clk => clk32, addr => rom_a, sel => rom_s, q => rom_q);
  end generate;
  g_noroms : if not ROMS_IN_BSRAM generate
    rom_q <= (others => '1');
  end generate;

  u_die0 : entity work.psram_chan
    generic map (FREQ => FREQ, LATENCY => LATENCY, FIXED => true, DIE => 0)
    port map (
      clk => clk, clk_p => clk_p, resetn => resetn,
      read => rd, write => wr, addr => adr, din => din, byte_write => '1',
      dout => dout, busy => busy,
      psram_ck => O_psram_ck(0), psram_cs_n => O_psram_cs_n(0),
      psram_rwds => IO_psram_rwds(0), psram_dq => IO_psram_dq(7 downto 0));

  u_die1 : entity work.psram_chan
    generic map (FREQ => FREQ, LATENCY => LATENCY, FIXED => true, DIE => 1)
    port map (
      clk => clk, clk_p => clk_p, resetn => resetn,
      read => rd1, write => wr1, addr => adr1, din => din1, byte_write => '1',
      dout => dout1, busy => busy1,
      psram_ck => O_psram_ck(1), psram_cs_n => O_psram_cs_n(1),
      psram_rwds => IO_psram_rwds(1), psram_dq => IO_psram_dq(15 downto 8));
  O_psram_ck_n    <= (others => '0');   -- single-ended clock (as zf3)
  O_psram_reset_n <= (others => resetn);
end architecture;
