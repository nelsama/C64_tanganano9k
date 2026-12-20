-- Simulation stand-in for src/c64/reu_lite.v (Verilog, not seen by GHDL):
-- no REU, the bus is never requested.
library ieee;
use ieee.std_logic_1164.all;

entity reu_lite is
  port (
    clk       : in  std_logic;
    reset     : in  std_logic;
    dma_req   : out std_logic;
    dma_cycle : in  std_logic;
    dma_addr  : out std_logic_vector(15 downto 0);
    dma_dout  : out std_logic_vector(7 downto 0);
    dma_din   : in  std_logic_vector(7 downto 0);
    dma_we    : out std_logic;
    ram_req   : out std_logic;
    ram_we    : out std_logic;
    ram_done  : in  std_logic;
    ram_addr  : out std_logic_vector(18 downto 0);
    ram_dout  : out std_logic_vector(7 downto 0);
    ram_din   : in  std_logic_vector(7 downto 0);
    cpu_addr  : in  std_logic_vector(4 downto 0);
    cpu_cs    : in  std_logic;
    cpu_we    : in  std_logic;
    cpu_dout  : in  std_logic_vector(7 downto 0);
    cpu_din   : out std_logic_vector(7 downto 0);
    ff00_wr   : in  std_logic;
    irq       : out std_logic
  );
end entity;

architecture stub of reu_lite is
begin
  dma_req  <= '0';
  dma_addr <= (others => '0');
  dma_dout <= (others => '0');
  dma_we   <= '0';
  ram_req  <= '0';
  ram_we   <= '0';
  ram_addr <= (others => '0');
  ram_dout <= (others => '0');
  cpu_din  <= (others => '1');
  irq      <= '0';
end architecture;
