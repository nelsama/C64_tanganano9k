-- mos6526_stub.vhd : SIMULATION ONLY stand-in for src/c64/mos6526.v (GHDL
-- has no Verilog). Ports A/B and their DDRs with the timing of mos6526.v
-- (writes / reads on phi2_n, port outputs updated on phi2_p), which is what
-- the KERNAL needs to boot (CIA2 PA0-1 select the VIC bank). No timers,
-- TOD, serial port or interrupts: irq_n stays '1'.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity mos6526 is
  port (
    clk     : in  std_logic;
    mode    : in  std_logic := '0';
    phi2_p  : in  std_logic;
    phi2_n  : in  std_logic;
    res_n   : in  std_logic;
    cs_n    : in  std_logic;
    rw      : in  std_logic;
    rs      : in  unsigned(3 downto 0);
    db_in   : in  unsigned(7 downto 0);
    db_out  : out unsigned(7 downto 0);
    pa_in   : in  unsigned(7 downto 0);
    pa_out  : out unsigned(7 downto 0);
    pa_oe   : out unsigned(7 downto 0);
    pb_in   : in  unsigned(7 downto 0);
    pb_out  : out unsigned(7 downto 0);
    pb_oe   : out unsigned(7 downto 0);
    flag_n  : in  std_logic;
    pc_n    : out std_logic;
    tod     : in  std_logic;
    sp_in   : in  std_logic;
    sp_out  : out std_logic;
    cnt_in  : in  std_logic;
    cnt_out : out std_logic;
    irq_n   : out std_logic
  );
end entity;

architecture sim of mos6526 is
  signal pra, prb, ddra, ddrb : unsigned(7 downto 0) := (others => '0');
  signal dout : unsigned(7 downto 0) := (others => '0');
begin
  pa_oe <= ddra;
  pb_oe <= ddrb;
  db_out <= dout;
  pc_n <= '1'; sp_out <= '1'; cnt_out <= '1'; irq_n <= '1';
  process(clk)
  begin
    if rising_edge(clk) then
      if res_n = '0' then
        pra <= (others => '0'); prb <= (others => '0');
        ddra <= (others => '0'); ddrb <= (others => '0');
        dout <= (others => '0');
      elsif phi2_n = '1' and cs_n = '0' then
        if rw = '1' then
          case to_integer(rs) is
            when 0 => dout <= pa_in;
            when 1 => dout <= pb_in;
            when 2 => dout <= ddra;
            when 3 => dout <= ddrb;
            when others => dout <= (others => '0');
          end case;
        else
          case to_integer(rs) is
            when 0 => pra <= db_in;
            when 1 => prb <= db_in;
            when 2 => ddra <= db_in;
            when 3 => ddrb <= db_in;
            when others => null;
          end case;
        end if;
      end if;
      if phi2_p = '1' then
        pa_out <= pra or not ddra;
        pb_out <= prb or not ddrb;
      end if;
    end if;
  end process;
end architecture;
