-- sid_top_stub.vhd : SIMULATION ONLY stand-in for src/c64/sid/sid_top.sv
-- (GHDL has no Verilog), single SID port list as used by fpga64_sid_iec.
-- Silent; reads return 0.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sid_top is
  generic (
    MULTI_FILTERS : integer := 1;
    DUAL          : integer := 0
  );
  port (
    reset       : in  std_logic;
    clk         : in  std_logic;
    ce_1m       : in  std_logic;
    cs          : in  std_logic;
    we          : in  std_logic;
    addr        : in  unsigned(4 downto 0);
    data_in     : in  unsigned(7 downto 0);
    data_out    : out unsigned(7 downto 0);
    fc_offset_l : in  std_logic_vector(12 downto 0);
    pot_x_l     : in  std_logic_vector(7 downto 0);
    pot_y_l     : in  std_logic_vector(7 downto 0);
    ext_in_l    : in  std_logic_vector(17 downto 0);
    audio_l     : out std_logic_vector(17 downto 0);
    fc_offset_r : in  std_logic_vector(12 downto 0);
    pot_x_r     : in  std_logic_vector(7 downto 0);
    pot_y_r     : in  std_logic_vector(7 downto 0);
    ext_in_r    : in  std_logic_vector(17 downto 0);
    audio_r     : out std_logic_vector(17 downto 0);
    filter_en   : in  std_logic;
    mode        : in  std_logic;
    cfg         : in  std_logic_vector(1 downto 0);
    ld_clk      : in  std_logic;
    ld_addr     : in  std_logic_vector(11 downto 0);
    ld_data     : in  std_logic_vector(15 downto 0);
    ld_wr       : in  std_logic
  );
end entity;

architecture sim of sid_top is
begin
  data_out <= (others => '0');
  audio_l  <= (others => '0');
  audio_r  <= (others => '0');
end architecture;
