-- simulation stub of src/c64/c64_pad.v (Verilog): plain joystick, no pad
library ieee;
use ieee.std_logic_1164.all;

entity c64_pad is
  port (
    clk : in std_logic;
    pin_up, pin_down, pin_left, pin_right, pin_6, pin_9 : in std_logic;
    sel : out std_logic;
    ukey : in std_logic_vector(5 downto 0);
    uon, ushift : in std_logic;
    kcode : out std_logic_vector(5 downto 0);
    kon, kshift : out std_logic;
    joy : out std_logic_vector(4 downto 0);
    menu, leave, tick, fire2 : out std_logic;
    kb_open : out std_logic;
    kb_idx : out std_logic_vector(2 downto 0));
end entity;

architecture stub of c64_pad is
begin
  sel <= '1';
  kcode <= ukey; kon <= uon; kshift <= ushift;
  joy <= not (pin_6 & pin_right & pin_left & pin_down & pin_up);
  menu <= '0'; leave <= '0'; tick <= '0'; fire2 <= '0';
  kb_open <= '0'; kb_idx <= "000";
end architecture;
