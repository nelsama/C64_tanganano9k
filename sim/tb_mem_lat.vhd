-- tb_mem_lat.vhd : read latency of c64_mem, in clk32 slots after the ram_ce
-- slot, with clk32 a little before or after memclk (generic SKEW_PS > 0:
-- clk32 edges late). The FPGA64 slots: the request is in CPU1 (slot 1 of
-- the half), the CPU takes ram_din at the end of CPUF (slot 15).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_mem_lat is
  generic (SKEW_PS : integer := 0);
end entity;

architecture sim of tb_mem_lat is
  constant TM : time := 15873 ps;            -- memclk 63 MHz
  signal clk, clk_p, clk32 : std_logic := '0';
  signal resetn : std_logic := '0';
  signal ready, overrun : std_logic;
  signal ram_ce, ram_we : std_logic := '0';
  signal ram_addr : unsigned(15 downto 0) := (others => '0');
  signal ram_dout, ram_din : unsigned(7 downto 0) := (others => '0');
  signal ck, ckn, rst_n, cs_n : std_logic_vector(1 downto 0);
  signal rwds : std_logic_vector(1 downto 0);
  signal dq : std_logic_vector(15 downto 0);
  signal slot : integer := 0;
  signal done : boolean := false;
begin
  clk   <= not clk after TM / 2 when not done;
  clk_p <= clk after TM / 4;
  process
  begin
    wait for TM / 2 + SKEW_PS * 1 ps;        -- clk32 rises with every 2nd
    while not done loop                      -- memclk rise, + skew
      clk32 <= '1'; wait for TM;
      clk32 <= '0'; wait for TM;
    end loop;
    wait;
  end process;

  dut : entity work.c64_mem
    port map (clk => clk, clk_p => clk_p, clk32 => clk32, resetn => resetn,
      ready => ready, overrun => overrun,
      ram_ce => ram_ce, ram_we => ram_we, ram_addr => ram_addr,
      ram_dout => ram_dout, rom_sel => "00", ram_din => ram_din,
      ld_act => '0', ld_wr => '0', ld_addr => (others => '0'),
      ld_data => (others => '0'),
      O_psram_ck => ck, O_psram_ck_n => ckn, IO_psram_rwds => rwds,
      IO_psram_dq => dq, O_psram_reset_n => rst_n, O_psram_cs_n => cs_n);

  process
    variable v : unsigned(7 downto 0);
  begin
    for i in 1 to 10 loop wait until rising_edge(clk32); end loop;
    resetn <= '1';
    wait until ready = '1';
    for i in 1 to 20 loop wait until rising_edge(clk32); end loop;
    for n in 0 to 7 loop
      v := to_unsigned(16#A0# + n, 8);
      -- write (one 32-slot bus cycle)
      ram_addr <= to_unsigned(16#1000# + n, 16); ram_dout <= v; ram_we <= '1';
      ram_ce <= '1'; wait until rising_edge(clk32);
      ram_ce <= '0'; ram_we <= '0';
      for i in 1 to 15 loop wait until rising_edge(clk32); end loop;
      -- read of another byte first, so ram_din holds something else
      ram_addr <= to_unsigned(16#2000#, 16);
      ram_ce <= '1'; wait until rising_edge(clk32);
      ram_ce <= '0';
      for i in 1 to 15 loop wait until rising_edge(clk32); end loop;
      -- the read: count slots until ram_din = v (slot 1 = the ram_ce slot)
      ram_addr <= to_unsigned(16#1000# + n, 16);
      ram_ce <= '1'; wait until rising_edge(clk32);
      ram_ce <= '0';
      for s in 2 to 20 loop
        wait until rising_edge(clk32);
        if ram_din = v then
          report "skew " & integer'image(SKEW_PS) & " ps: byte " &
                 integer'image(n) & " valid in slot " & integer'image(s) &
                 " (the CPU takes it at the end of slot 15)";
          exit;
        end if;
        if s = 20 then report "byte " & integer'image(n) & " NEVER" severity warning; end if;
      end loop;
      for i in 1 to 12 loop wait until rising_edge(clk32); end loop;
    end loop;
    done <= true;
    wait;
  end process;
end architecture;
