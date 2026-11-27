--
-- c64_cart.vhd : cartridge emulation of the TN9K C64 (CRT images stored in
-- PSRAM die 1 by the menu, see c64_io / c64_mem).
--
-- Storage layout in die 1 (the menu writes every CHIP packet there):
--   bank b, ROML ($8000) half : b * 16K + 0K .. 8K
--   bank b, ROMH ($A000/$E000): b * 16K + 8K .. 16K
-- (a 16K CHIP at $8000 fills both halves). cart_addr is that address for
-- the current CPU access of ROML / ROMH, bank from the mapper below.
--
-- Hardware types (CRT header numbers):
--    0 normal 8K / 16K / Ultimax  lines from the CRT header, no banking
--    5 Ocean type 1               $DE00 write: bank (bits 5:0)
--   15 C64 Game System, System 3  $DE00+n write: bank n; $DE00 read: bank 0
--   19 Magic Desk, Domark, HES    $DE00 write: bank (bits 6:0), bit 7 = off
--   32 EasyFlash                  $DE00 bank (5:0); $DE02 bit 2 mode, bit 1
--                                 EXROM, bit 0 GAME (1 = line low); RAM
--                                 256 bytes at $DF00 (IO2). Boots Ultimax.
--                                 Flash chips emulated for EAPI saving (below).
--
-- EasyFlash flash (two AM29F040, ROML and ROMH, 8 sectors of 64K each):
-- one command state machine per chip (EAPIInit interleaves the autoselect
-- sequences of both chips), one shared erase engine. CPU writes to ROML /
-- ROMH: reset (F0), autoselect (AA 55 90:
-- manufacturer 01, device A4), program (AA 55 A0, then the byte), sector /
-- chip erase (AA 55 80 AA 55 30 / 10). Unlock addresses $555 / $2AA on
-- A10..A0. Programming writes the byte to die 1 at once; erasing fills the
-- sector with $FF in the background (one die-1 write every 6 clk, 12 ms per
-- sector). While that chip erases or is in autoselect, CPU reads of it
-- return the status (DQ7 = 0, DQ6 toggling, DQ3 = 1) or the ID: flash_ovr tells
-- c64_sys to use flash_q instead of the memory. 'dirty' marks every
-- programmed or erased sector (bit = chip * 8 + sector) for the menu, which
-- saves them to EFSAVES.DAT; it survives S1 and is cleared at power-on, at
-- launch and by dirty_clr.
--   other: as type 0 (the menu refuses unknown types).
--
-- The lines start from the CRT header values (exrom0 / game0, '0' = low).
-- Everything is reset by hard_reset only (power, S1), so a running
-- cartridge survives the C64 resets (the soft reset that starts it, or
-- SYS 64738).
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity c64_cart is
  port (
    clk        : in  std_logic;               -- clk32
    hard_reset : in  std_logic;
    -- start (from c64_io, menu mode)
    launch     : in  std_logic;               -- one clk pulse
    crt_type   : in  std_logic_vector(7 downto 0);
    exrom0     : in  std_logic;
    game0      : in  std_logic;
    active     : out std_logic;               -- a CRT is running
    -- C64 bus
    ioe, iof   : in  std_logic;
    phi2_n     : in  std_logic;
    we         : in  std_logic;
    addr       : in  unsigned(15 downto 0);
    din        : in  unsigned(7 downto 0);
    dout       : out unsigned(7 downto 0);    -- IO1 / IO2 read data
    roml, romh : in  std_logic;
    exrom      : out std_logic;
    game       : out std_logic;
    cart_addr  : out std_logic_vector(21 downto 0);
    -- EasyFlash flash emulation
    por        : in  std_logic;
    flash_ovr  : out std_logic;               -- CPU reads from flash_q
    flash_q    : out unsigned(7 downto 0);
    fl_wr      : out std_logic;               -- die 1 write (program / erase)
    fl_addr    : out std_logic_vector(21 downto 0);
    fl_data    : out std_logic_vector(7 downto 0);
    dirty      : out std_logic_vector(15 downto 0);
    dirty_clr  : in  std_logic
  );
end entity;

architecture rtl of c64_cart is
  signal act    : std_logic := '0';
  signal typ    : unsigned(7 downto 0) := (others => '0');
  signal ex0, gm0 : std_logic := '1';
  signal bank   : unsigned(6 downto 0) := (others => '0');
  signal md_off : std_logic := '0';
  signal efctl  : std_logic_vector(2 downto 0) := (others => '0');
  signal dout_r : unsigned(7 downto 0) := (others => '1');

  type ram_t is array (0 to 255) of std_logic_vector(7 downto 0);
  signal efram  : ram_t;
  signal efq    : std_logic_vector(7 downto 0);

  -- flash command state machine
  type fst_t is (F_READ, F_U1, F_U2, F_PROG, F_E1, F_E2, F_E3, F_ID);
  type fsts_t is array (0 to 1) of fst_t;      -- 0 ROML chip, 1 ROMH chip
  signal fst    : fsts_t := (others => F_READ);
  signal ers    : std_logic := '0';            -- erase engine running
  signal fchip  : std_logic := '0';            -- chip being erased
  signal cst    : fst_t;                       -- state of the accessed chip
  signal busy   : boolean;
  signal esec   : unsigned(2 downto 0) := (others => '0');   -- sector
  signal eall   : std_logic := '0';                          -- chip erase
  signal ecnt   : unsigned(15 downto 0) := (others => '0');  -- byte in sector
  signal epace  : unsigned(2 downto 0) := (others => '0');
  signal dq6    : std_logic := '0';
  signal fwr    : std_logic := '0';
  signal faddr  : std_logic_vector(21 downto 0) := (others => '0');
  signal fdat   : std_logic_vector(7 downto 0) := (others => '0');
  signal dirt   : std_logic_vector(15 downto 0) := (others => '0');
  signal is_ef  : std_logic;
  signal ul1, ul2 : boolean;
begin
  is_ef <= '1' when act = '1' and typ = 32 else '0';
  ul1   <= addr(10 downto 0) = "10101010101";   -- $555
  ul2   <= addr(10 downto 0) = "01010101010";   -- $2AA
  cst   <= fst(1) when romh = '1' else fst(0);
  busy  <= ers = '1' and fchip = romh;
  flash_ovr <= is_ef when cst = F_ID or busy else '0';
  flash_q   <= "0" & dq6 & "001000" when busy else   -- erasing: DQ7 0, DQ6, DQ3
               x"01" when addr(7 downto 0) = 0 else  -- autoselect: AMD
               x"A4" when addr(7 downto 0) = 1 else  -- Am29F040
               x"00";                                -- not protected
  fl_wr   <= fwr;
  fl_addr <= faddr;
  fl_data <= fdat;
  dirty   <= dirt;
  active <= act;
  dout   <= dout_r;
  efq    <= efram(to_integer(addr(7 downto 0)));

  cart_addr <= '0' & std_logic_vector(bank) & romh & std_logic_vector(addr(12 downto 0));

  process(act, typ, ex0, gm0, md_off, efctl)
  begin
    exrom <= ex0;
    game  <= gm0;
    if act = '0' then
      exrom <= '1'; game <= '1';
    elsif typ = 19 and md_off = '1' then
      exrom <= '1'; game <= '1';
    elsif typ = 32 then
      exrom <= not efctl(1);
      if efctl(2) = '0' then
        game <= '0';                          -- boot jumper: GAME low
      else
        game <= not efctl(0);
      end if;
    end if;
  end process;

  process(clk)
  begin
    if rising_edge(clk) then
      if launch = '1' then
        act <= '1';
        typ <= unsigned(crt_type);
        ex0 <= exrom0;
        gm0 <= game0;
        bank <= (others => '0');
        md_off <= '0';
        efctl <= (others => '0');
      end if;

      if act = '1' and phi2_n = '1' then
        if ioe = '1' then
          if we = '1' then
            case to_integer(typ) is
              when 5  => if addr(7 downto 0) = 0 then bank <= '0' & din(5 downto 0); end if;
              when 15 => bank <= '0' & addr(5 downto 0);
              when 19 => if addr(7 downto 0) = 0 then
                           bank <= din(6 downto 0); md_off <= din(7);
                         end if;
              -- only $DE00 / $DE02 exactly (as KungFu Flash): CRTs saved
              -- by a KFF carry its EAPI, which talks to $DE09 / $DE0A; a
              -- mirrored decode made $DE0A a mode write (-> Ultimax, crash)
              when 32 => if addr(7 downto 0) = 0 then bank <= '0' & din(5 downto 0);
                         elsif addr(7 downto 0) = 2 then efctl <= std_logic_vector(din(2 downto 0));
                         end if;
              when others => null;
            end case;
          else
            dout_r <= x"FF";
            if typ = 15 then bank <= (others => '0'); end if;
          end if;
        elsif iof = '1' then
          if we = '1' then
            if typ = 32 then efram(to_integer(addr(7 downto 0))) <= std_logic_vector(din); end if;
          else
            if typ = 32 then dout_r <= unsigned(efq); else dout_r <= x"FF"; end if;
          end if;
        end if;
      end if;

      -- ---- EasyFlash flash emulation ----
      fwr <= '0';
      if is_ef = '1' and phi2_n = '1' and (roml = '1' or romh = '1') then
        if we = '0' then
          if busy then dq6 <= not dq6; end if;     -- toggle bit
        elsif not busy then
          if din = x"F0" then
            fst(to_integer(unsigned'("" & romh))) <= F_READ;
          else
            case cst is
              when F_READ | F_ID =>
                if ul1 and din = x"AA" then
                  fst(to_integer(unsigned'("" & romh))) <= F_U1;
                end if;
              when F_U1 =>
                if ul2 and din = x"55" then fst(to_integer(unsigned'("" & romh))) <= F_U2;
                else fst(to_integer(unsigned'("" & romh))) <= F_READ; end if;
              when F_U2 =>
                fst(to_integer(unsigned'("" & romh))) <= F_READ;
                if ul1 then
                  if din = x"A0" then fst(to_integer(unsigned'("" & romh))) <= F_PROG;
                  elsif din = x"80" then fst(to_integer(unsigned'("" & romh))) <= F_E1;
                  elsif din = x"90" then fst(to_integer(unsigned'("" & romh))) <= F_ID;
                  end if;
                end if;
              when F_PROG =>                       -- the byte: to die 1
                faddr <= '0' & std_logic_vector(bank) & romh & std_logic_vector(addr(12 downto 0));
                fdat  <= std_logic_vector(din);
                fwr   <= '1';
                dirt(to_integer(romh & bank(5 downto 3))) <= '1';
                fst(to_integer(unsigned'("" & romh))) <= F_READ;
              when F_E1 =>
                if ul1 and din = x"AA" then fst(to_integer(unsigned'("" & romh))) <= F_E2;
                else fst(to_integer(unsigned'("" & romh))) <= F_READ; end if;
              when F_E2 =>
                if ul2 and din = x"55" then fst(to_integer(unsigned'("" & romh))) <= F_E3;
                else fst(to_integer(unsigned'("" & romh))) <= F_READ; end if;
              when F_E3 =>
                fst(to_integer(unsigned'("" & romh))) <= F_READ;
                if ers = '0' then
                  fchip <= romh;
                  ecnt  <= (others => '0');
                  if din = x"30" then                -- sector erase
                    esec <= bank(5 downto 3); eall <= '0'; ers <= '1';
                  elsif din = x"10" and ul1 then     -- chip erase
                    esec <= "000"; eall <= '1'; ers <= '1';
                  end if;
                end if;
            end case;
          end if;
        end if;
      end if;

      -- erase engine: $FF to the sector, one die-1 write every 6 clk
      if ers = '1' then
        if epace = 5 then
          epace <= (others => '0');
          faddr <= '0' & '0' & std_logic_vector(esec) & std_logic_vector(ecnt(15 downto 13))
                   & fchip & std_logic_vector(ecnt(12 downto 0));
          fdat  <= x"FF";
          fwr   <= '1';
          dirt(to_integer(fchip & esec)) <= '1';
          ecnt  <= ecnt + 1;
          if ecnt = x"FFFF" then
            if eall = '1' and esec /= 7 then
              esec <= esec + 1;
            else
              ers <= '0';
            end if;
          end if;
        else
          epace <= epace + 1;
        end if;
      end if;

      if launch = '1' or dirty_clr = '1' then
        dirt <= (others => '0');
      end if;
      if launch = '1' then
        fst <= (others => F_READ);
        ers <= '0';
      end if;
      if por = '1' then
        dirt <= (others => '0');
      end if;

      if hard_reset = '1' then
        act <= '0';
        fst <= (others => F_READ);
        ers <= '0';
      end if;
    end if;
  end process;
end architecture;
