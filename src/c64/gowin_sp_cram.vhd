-- gowin_sp_cram.vhd : C64 colour RAM, 1K x 4.
--
-- TN9K port: inferred replacement of the Gowin SP IP of the C64Nano
-- (generated for the GW2AR-18), same entity and ports, so it is portable and
-- simulates with GHDL. Same behaviour as the SP with READ_MODE '0'
-- (bypass: one register), WRITE_MODE "00" (normal: dout = din on a write)
-- and synchronous reset. GowinSynthesis maps it to one BSRAM.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity Gowin_SP_cram is
    port (
        dout: out std_logic_vector(3 downto 0);
        clk: in std_logic;
        oce: in std_logic;
        ce: in std_logic;
        reset: in std_logic;
        wre: in std_logic;
        ad: in std_logic_vector(9 downto 0);
        din: in std_logic_vector(3 downto 0)
    );
end Gowin_SP_cram;

architecture rtl of Gowin_SP_cram is
    type mem_t is array (0 to 1023) of std_logic_vector(3 downto 0);
    signal mem : mem_t := (others => (others => '0'));
    signal q   : std_logic_vector(3 downto 0) := (others => '0');
begin
    process(clk)
    begin
        if rising_edge(clk) then
            if ce = '1' then
                if wre = '1' then
                    mem(to_integer(unsigned(ad))) <= din;
                    q <= din;
                else
                    q <= mem(to_integer(unsigned(ad)));
                end if;
            end if;
            if reset = '1' then
                q <= (others => '0');
            end if;
        end if;
    end process;
    dout <= q;
end rtl;
