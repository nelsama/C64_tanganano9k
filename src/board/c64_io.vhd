--
-- c64_io.vhd : menu I/O of the TN9K C64 at $DE00-$DEFF (IO1). Only while no
-- CRT is running (crt_active = '0'): a running cartridge owns IO1 / IO2.
--
--   $DE00  RX_DATA  (R)  received byte, reading it clears RRDY
--   $DE01  TX_DATA  (W)  byte to send, starts the transfer
--   $DE02  STATUS   (R)  bit 6 RRDY, bit 5 TRDY, bit 4 TMT, bit 3 BURST busy
--   $DE03  CTRL     (RW) bit 0: 0 = SCK ~250 kHz (SD init), 1 = ~3.9 MHz
--   $DE04  SS_MASK  (RW) bit 0 = SD card
--   $DE05  CS_EN    (RW) bit 0 = 1 asserts the selected CS
--     Same map and status bits as the 6502 library spi-6502-cc65 (spi.s),
--     with base $DE00 instead of $C040. SPI mode 0, MSB first.
--   $DE08  CART     (RW) bit 0 = 1: menu cartridge visible (16K, EXROM and
--                        GAME low). 1 after a hard reset; the menu writes 0
--                        before running a PRG.
--   $DE09  DEBUG    (W)  byte to the debug UART (115200 8N1)
--                   (R)  bit 0 = 1 while the UART is sending, bit 7 = 1: a
--                        received byte waits in $DE0E
--   $DE0E  UARTRX   (R)  last byte received, clears bit 7 of $DE09. One byte
--                        only: read it within 87 us. The first read turns the
--                        terminal echo off until the next reset.
--   $DE0A  ID       (R)  $64 ('d'): this hardware is present
--   $DE0B  JOYSWAP  (RW) bit 0 = 1: the joystick goes to port 1 instead of
--                        port 2. Kept over S1 and cartridge resets, cleared
--                        only at power-on.
--
--   Cartridge image in PSRAM die 1 (c64_cart for the layout):
--   $DE10-$DE12  DADDR (W) die 1 byte address, low / mid / high (21:16)
--   $DE0C  DIRTY_L  (R)  EasyFlash sectors written by the running game
--   $DE0D  DIRTY_H  (R)  (bit = chip * 8 + sector, ROML chip in DIRTY_L);
--                        writing $DE0C clears them
--   $DE13  DDATA    (W)  writes the byte at DADDR, DADDR + 1
--                   (R)  the byte at DADDR, DADDR + 1 (read ahead after
--                        every DADDR write and every DDATA access: reads
--                        must be >= 1 us apart, always true for the CPU)
--   $DE14  BCNT_LO  (W)  burst length - 1, low byte
--   $DE15  BCNT_HI  (W)  bits 1:0 = burst length - 1, high; writing it
--                        starts the burst: length SPI transfers (0xFF sent)
--                        whose received bytes go to die 1 at DADDR++
--                        (STATUS bit 3 = 1 until done)
--   $DE18  CRTTYPE  (W)  CRT hardware type
--   $DE19  CRTLINES (W)  bit 0 EXROM, bit 1 GAME, as in the CRT header
--                        (0 = line low)
--   $DE1A  LAUNCH   (W)  start the cartridge: c64_cart takes over, the menu
--                        cartridge goes away and the C64 is reset
--   $DE1B  DSKMODE  (W)  bit 0: disk mode, the KERNAL LOAD stub shows at
--                        $DFE0 (c64_sys, menu crt0.s); cleared by reset
--   Other addresses of $DE00-$DEFF read $FF.
--
-- Bus timing (FPGA64 core, clk32): register writes and reads happen on the
-- phi2_n pulse (CYCLE_CPUD) of a CPU access with IOE; the read data is
-- registered there and stays on io_data until the CPU takes it (CPUE).
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity c64_io is
  port (
    clk        : in  std_logic;              -- clk32
    hard_reset : in  std_logic;              -- power / S1
    por        : in  std_logic;              -- power-on only
    crt_active : in  std_logic;
    -- C64 bus
    ioe        : in  std_logic;              -- $DE00-$DEFF selected
    phi2_n     : in  std_logic;              -- one clk32 pulse per CPU cycle
    we         : in  std_logic;
    addr       : in  unsigned(7 downto 0);
    din        : in  unsigned(7 downto 0);
    dout       : out unsigned(7 downto 0);
    -- menu cartridge
    cart_en    : out std_logic;
    joy_swap   : out std_logic;
    vid_req    : out std_logic;              -- $DE0B bit 7: other video standard
    disk_mode  : out std_logic;
    -- cartridge start (to c64_cart and the reset logic)
    launch     : out std_logic;
    crt_type   : out std_logic_vector(7 downto 0);
    exrom0     : out std_logic;
    game0      : out std_logic;
    -- die 1 writes (to c64_mem), one clk pulse, >= 32 clk apart
    d1_wr      : out std_logic;
    d1_rd      : out std_logic;              -- read ahead of DDATA
    d1_q       : in  std_logic_vector(7 downto 0);
    d1_qv      : in  std_logic;              -- d1_q valid (one clk pulse)
    -- EasyFlash sectors written (c64_cart)
    dirty      : in  std_logic_vector(15 downto 0);
    dirty_clr  : out std_logic;
    d1_addr    : out std_logic_vector(21 downto 0);
    d1_data    : out std_logic_vector(7 downto 0);
    -- SD card (SPI)
    sd_sck     : out std_logic;
    sd_mosi    : out std_logic;
    sd_cs_n    : out std_logic;
    sd_miso    : in  std_logic;
    -- debug UART
    dbg_start  : out std_logic;
    dbg_data   : out std_logic_vector(7 downto 0);
    rx_data    : in  std_logic_vector(7 downto 0);
    rx_valid   : in  std_logic;              -- one clk pulse
    echo_off   : out std_logic;
    dbg_busy   : in  std_logic
  );
end entity;

architecture rtl of c64_io is
  constant DIV_FAST : integer := 4;         -- SCK half period in clk: 3.94 MHz
  constant DIV_SLOW : integer := 63;        -- 250 kHz

  signal rxd, txsh, rxsh : std_logic_vector(7 downto 0) := (others => '0');
  signal rrdy, busy  : std_logic := '0';
  signal fast        : std_logic := '0';
  signal ssm         : std_logic_vector(3 downto 0) := (others => '0');
  signal csen        : std_logic := '0';
  signal cart        : std_logic := '1';
  signal divc        : integer range 0 to DIV_SLOW := 0;
  signal edges       : integer range 0 to 16 := 0;
  signal sck         : std_logic := '0';
  signal miso_s      : std_logic_vector(1 downto 0) := (others => '1');
  signal dout_r      : unsigned(7 downto 0) := (others => '1');
  signal start       : std_logic := '0';
  signal dstart      : std_logic := '0';
  signal ddata       : std_logic_vector(7 downto 0) := (others => '0');
  -- die 1 writes and burst
  signal daddr       : unsigned(21 downto 0) := (others => '0');
  signal bcnt        : unsigned(9 downto 0) := (others => '0');
  signal burst       : std_logic := '0';
  signal wr1         : std_logic := '0';
  signal wdat        : std_logic_vector(7 downto 0) := (others => '0');
  signal waddr       : std_logic_vector(21 downto 0) := (others => '0');
  -- cartridge start
  signal ctype       : std_logic_vector(7 downto 0) := (others => '0');
  signal clines      : std_logic_vector(1 downto 0) := "11";
  signal lnch        : std_logic := '0';
  signal rd1, dclr    : std_logic := '0';
  signal rbq         : std_logic_vector(7 downto 0) := (others => '1');
  signal jswap       : std_logic := '0';
  signal rxf, srv    : std_logic := '0';     -- UART byte waiting; $DE0E in use
  signal vreq        : std_logic := '0';     -- stays until the reset it causes
  signal dsk         : std_logic := '0';
begin
  joy_swap  <= jswap;
  vid_req   <= vreq;
  echo_off  <= srv;
  disk_mode <= dsk;
  dout      <= dout_r;
  cart_en   <= cart;
  sd_sck    <= sck;
  sd_mosi   <= txsh(7);
  sd_cs_n   <= not (csen and ssm(0));
  dbg_start <= dstart;
  dbg_data  <= ddata;
  d1_wr     <= wr1;
  d1_rd     <= rd1;
  dirty_clr <= dclr;
  d1_addr   <= waddr;
  d1_data   <= wdat;
  launch    <= lnch;
  crt_type  <= ctype;
  exrom0    <= clines(0);
  game0     <= clines(1);

  process(clk)
    variable a : integer range 0 to 255;
  begin
    if rising_edge(clk) then
      miso_s <= miso_s(0) & sd_miso;
      start  <= '0';
      dstart <= '0';
      wr1    <= '0';
      lnch   <= '0';
      rd1    <= '0';
      dclr   <= '0';
      if d1_qv = '1' then
        rbq <= d1_q;
      end if;

      -- CPU access (menu mode only)
      if ioe = '1' and phi2_n = '1' and crt_active = '0' then
        a := to_integer(addr);
        if we = '1' then
          case a is
            when 1  => txsh <= std_logic_vector(din); start <= '1';
            when 3  => fast <= din(0);
            when 4  => ssm  <= std_logic_vector(din(3 downto 0));
            when 5  => csen <= din(0);
            when 8  => cart <= din(0);
            when 9  => ddata <= std_logic_vector(din); dstart <= '1';
            when 11 => jswap <= din(0); vreq <= din(7) and cart;   -- (not from a game)
            when 27 => dsk   <= din(0);
            when 12 => dclr <= '1';
            when 16 => daddr(7 downto 0)   <= din;
                       waddr <= std_logic_vector(daddr(21 downto 8)) & std_logic_vector(din); rd1 <= '1';
            when 17 => daddr(15 downto 8)  <= din;
                       waddr <= std_logic_vector(daddr(21 downto 16)) & std_logic_vector(din)
                                & std_logic_vector(daddr(7 downto 0)); rd1 <= '1';
            when 18 => daddr(21 downto 16) <= din(5 downto 0);
                       waddr <= std_logic_vector(din(5 downto 0)) & std_logic_vector(daddr(15 downto 0));
                       rd1 <= '1';
            when 19 => waddr <= std_logic_vector(daddr); wdat <= std_logic_vector(din);
                       wr1 <= '1'; daddr <= daddr + 1;
            when 20 => bcnt(7 downto 0) <= din;
            when 21 => bcnt(9 downto 8) <= din(1 downto 0);
                       burst <= '1'; txsh <= x"FF"; start <= '1';
            when 24 => ctype <= std_logic_vector(din);
            when 25 => clines <= std_logic_vector(din(1 downto 0));
            when 26 => lnch <= '1'; cart <= '0';
            when others => null;
          end case;
        else
          case a is
            when 0  => dout_r <= unsigned(rxd); rrdy <= '0';
            when 2  => dout_r <= '0' & rrdy & (not busy) & (not busy) & burst & "000";
            when 3  => dout_r <= "0000000" & fast;
            when 4  => dout_r <= "0000" & unsigned(ssm);
            when 5  => dout_r <= "0000000" & csen;
            when 8  => dout_r <= "0000000" & cart;
            when 9  => dout_r <= rxf & "000000" & dbg_busy;
            when 14 => dout_r <= unsigned(rx_data); rxf <= '0'; srv <= '1';
            when 10 => dout_r <= x"64";
            when 11 => dout_r <= "0000000" & jswap;
            when 12 => dout_r <= unsigned(dirty(7 downto 0));
            when 13 => dout_r <= unsigned(dirty(15 downto 8));
            when 19 => dout_r <= unsigned(rbq);       -- byte at DADDR, then
                       daddr <= daddr + 1;            -- read ahead the next
                       waddr <= std_logic_vector(daddr + 1); rd1 <= '1';
            when others => dout_r <= x"FF";
          end case;
        end if;
      end if;

      if rx_valid = '1' then
        rxf <= '1';
      end if;

      -- SPI engine (mode 0): 16 SCK edges per byte, sample MISO on rising
      if start = '1' and busy = '0' then
        busy  <= '1';
        edges <= 0;
        divc  <= 0;
      elsif busy = '1' then
        if (fast = '1' and divc = DIV_FAST - 1) or (fast = '0' and divc = DIV_SLOW - 1) then
          divc <= 0;
          if edges = 16 then
            busy <= '0';
            if burst = '1' then
              -- burst: byte to die 1, next transfer until the count is done
              waddr <= std_logic_vector(daddr);
              wdat  <= rxsh;
              wr1   <= '1';
              daddr <= daddr + 1;
              if bcnt = 0 then
                burst <= '0';
              else
                bcnt  <= bcnt - 1;
                txsh  <= x"FF";
                start <= '1';
              end if;
            else
              rxd  <= rxsh;
              rrdy <= '1';
            end if;
          else
            edges <= edges + 1;
            if sck = '0' then
              sck  <= '1';
              rxsh <= rxsh(6 downto 0) & miso_s(1);
            else
              sck  <= '0';
              txsh <= txsh(6 downto 0) & '1';
            end if;
          end if;
        else
          divc <= divc + 1;
        end if;
      end if;

      if hard_reset = '1' then
        busy <= '0'; sck <= '0'; rrdy <= '0'; fast <= '0'; burst <= '0';
        ssm <= (others => '0'); csen <= '0'; cart <= '1'; dsk <= '0';
        srv <= '0';
      end if;
      if por = '1' then
        jswap <= '0';
        vreq  <= '0';
      end if;
    end if;
  end process;
end architecture;
