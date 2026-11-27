--
-- c64_roms.vhd : ROMs in BSRAM used as ROM, contents built into the
-- bitstream:
--   BASIC 8K, KERNAL 8K, CHARGEN 4K  (c64_roms_pkg, tools/make_roms.py)
--   menu cartridge 16K               (c64_menu_pkg, tools/build_menu.sh):
--                                    8K ROML $8000 + 8K ROMH $A000
-- Stored as 18 separate 2K x 8 blocks (one BSRAM each): as one array per
-- ROM, GowinSynthesis used 8K x 2 blocks and wasted half a group on the 4K
-- CHARGEN (12 BSRAM for 20K).
--
--   sel 001 BASIC (addr 12:0), 010 KERNAL (addr 12:0), 011 CHARGEN
--   (addr 11:0), 100 menu ROML (addr 12:0), 101 menu ROMH (addr 12:0).
--   q is valid one clk after addr / sel.
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.c64_roms_pkg.all;
use work.c64_menu_pkg.all;

entity c64_roms is
  port (
    clk  : in  std_logic;
    addr : in  unsigned(12 downto 0);
    sel  : in  std_logic_vector(2 downto 0);
    q    : out std_logic_vector(7 downto 0)
  );
end entity;

architecture rtl of c64_roms is
  constant ALL_ROMS : rom_t(0 to 18 * 2048 - 1) :=
    BASIC_ROM & KERNAL_ROM & CHAR_ROM & MENU_ROM;

  type q_t is array (0 to 17) of std_logic_vector(7 downto 0);
  signal qs    : q_t;
  signal blk   : unsigned(4 downto 0);
  signal blk_r : unsigned(4 downto 0) := (others => '0');
begin
  -- block of the access: BASIC 0-3, KERNAL 4-7, CHARGEN 8-9, menu ROML
  -- 10-13, menu ROMH 14-17
  blk <= "000" & addr(12 downto 11)           when sel = "001" else
         "001" & addr(12 downto 11)           when sel = "010" else
         "0100" & addr(11)                    when sel = "011" else
         to_unsigned(14, 5) + addr(12 downto 11) when sel = "101" else
         to_unsigned(10, 5) + addr(12 downto 11);

  g_blk : for b in 0 to 17 generate
    constant BLKROM : rom_t(0 to 2047) := ALL_ROMS(b * 2048 to b * 2048 + 2047);
  begin
    process(clk)
    begin
      if rising_edge(clk) then
        qs(b) <= BLKROM(to_integer(addr(10 downto 0)));
      end if;
    end process;
  end generate;

  process(clk)
  begin
    if rising_edge(clk) then
      blk_r <= blk;
    end if;
  end process;
  q <= qs(to_integer(blk_r));
end architecture;
