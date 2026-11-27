-- sid_netsid_top.vhd : NetSID (Jan Derogee, sid6581) behind the port list of
-- the C64Nano/MiSTer sid_top (single SID), so fpga64_sid_iec can use either.
--   - one clock (clk) and the 1 MHz enable ce_1m (NetSID was multi-clock)
--   - 6581 only: mode, cfg, fc_offset, ld_* (filter curve load) are ignored
--   - pots: the 8-bit POTX / POTY values of the core (sid_6581 modified)
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sid_netsid_top is
  generic (
    MULTI_FILTERS : integer := 0;   -- unused, kept for the sid_top generic map
    DUAL          : integer := 0    -- only 0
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
end sid_netsid_top;

architecture rtl of sid_netsid_top is
  signal dout  : std_logic_vector(7 downto 0);
  signal audio : std_logic_vector(17 downto 0);
begin
  u_sid : entity work.sid6581
    port map (
      clk_1MHz   => ce_1m,
      clk32      => clk,
      clk_DAC    => clk,
      reset      => reset,
      cs         => cs,
      we         => we,
      addr       => std_logic_vector(addr),
      di         => std_logic_vector(data_in),
      do         => dout,
      pot_x      => pot_x_l,
      pot_y      => pot_y_l,
      audio_out  => open,
      audio_data => audio,
      env1_out   => open,
      env2_out   => open,
      env3_out   => open
    );
  data_out <= unsigned(dout);
  -- NetSID output is unsigned (offset binary); sid_top's is signed
  audio_l  <= (not audio(17)) & audio(16 downto 0);
  audio_r  <= (not audio(17)) & audio(16 downto 0);
end rtl;
