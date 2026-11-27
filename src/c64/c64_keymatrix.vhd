--
-- c64_keymatrix.vhd : C64 keyboard matrix and joysticks on the CIA1 ports,
-- for one key at a time plus SHIFT (the TN9K types from a serial terminal,
-- uart_c64key). Replaces fpga64_keyboard (USB HID decoding of the C64Nano),
-- ~1/3 of its size.
--
--   key_code = column (PA bit, 5:3) & row (PB bit, 2:0) of the pressed key
--   key_on   = '1' while it is pressed; key_shift = LEFT SHIFT (PA1 / PB7)
--
-- Like the original, both directions are emulated: a key connects PAc and
-- PBr, a low on either side pulls the other one low (forward and backwards
-- reading). Joysticks: port 2 (joyB) on PA, port 1 (joyA) on PB, active low.
-- Outputs registered (one clk32).
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity c64_keymatrix is
  port (
    clk       : in  std_logic;
    key_code  : in  std_logic_vector(5 downto 0);
    key_on    : in  std_logic;
    key_shift : in  std_logic;
    joyA      : in  unsigned(6 downto 0);    -- port 1, active low
    joyB      : in  unsigned(6 downto 0);    -- port 2, active low
    pai       : in  unsigned(7 downto 0);    -- CIA1 port A output
    pbi       : in  unsigned(7 downto 0);    -- CIA1 port B output
    pao       : out unsigned(7 downto 0);    -- to CIA1 port A input
    pbo       : out unsigned(7 downto 0)     -- to CIA1 port B input
  );
end entity;

architecture rtl of c64_keymatrix is
begin
  process(clk)
    variable kc, kr : integer range 0 to 7;
    variable a, b   : unsigned(7 downto 0);
  begin
    if rising_edge(clk) then
      kc := to_integer(unsigned(key_code(5 downto 3)));
      kr := to_integer(unsigned(key_code(2 downto 0)));
      a := pai;
      b := pbi;
      -- joysticks (bits 0-4)
      a(4 downto 0) := a(4 downto 0) and joyB(4 downto 0);
      b(4 downto 0) := b(4 downto 0) and joyA(4 downto 0);
      -- the key: column kc <-> row kr
      if key_on = '1' then
        if pai(kc) = '0' then b(kr) := '0'; end if;
        if pbi(kr) = '0' then a(kc) := '0'; end if;
      end if;
      -- LEFT SHIFT: column 1 <-> row 7
      if key_shift = '1' then
        if pai(1) = '0' then b(7) := '0'; end if;
        if pbi(7) = '0' then a(1) := '0'; end if;
      end if;
      pao <= a;
      pbo <= b;
    end if;
  end process;
end architecture;
