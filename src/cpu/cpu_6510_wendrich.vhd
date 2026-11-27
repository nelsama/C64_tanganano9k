-- cpu_6510_wendrich.vhd : drop-in replacement of the C64Nano cpu_6510 (T65)
-- using the table-driven cpu65xx core of FPGA64 (Peter Wendrich), as in the
-- original FPGA64. Same entity name and ports: compile one or the other.
--
--   rdy     : cpu65xx has no RDY input, so it is done here as on the 6510:
--             while rdy (VIC BA) is low the CPU stops on its next READ cycle
--             (enable masked), write cycles go on. fpga64_sid_iec does NOT
--             gate enableCpu by itself: without this the CPU runs its read
--             cycles during bad lines with the VIC's data (BRK at the first
--             bad line, found in simulation).
--   nmi_ack : one enable pulse when the CPU reads the NMI vector low byte
--             ($FFFA), used by freezer cartridges only.
--   I/O port at $0000/$0001: same logic as the T65 wrapper.
--   ALU pipeline registers on (see the generic map): needs >= 3 clk
--   between enables (32 in the C64 core, no turbo).
library IEEE;
use ieee.std_logic_1164.ALL;
use ieee.numeric_std.ALL;

entity cpu_6510 is
	port (
		clk     : in  std_logic;
		enable  : in  std_logic;
		reset   : in  std_logic;
		nmi_n   : in  std_logic;
		nmi_ack : out std_logic;
		irq_n   : in  std_logic;
		rdy     : in  std_logic;

		di      : in  unsigned(7 downto 0);
		do      : out unsigned(7 downto 0);
		addr    : out unsigned(15 downto 0);
		we      : out std_logic;

		diIO    : in  unsigned(7 downto 0);
		doIO    : out unsigned(7 downto 0)
	);
end cpu_6510;

architecture rtl of cpu_6510 is
	signal localA    : unsigned(15 downto 0);
	signal localDi   : unsigned(7 downto 0);
	signal localDo   : unsigned(7 downto 0);
	signal localWe   : std_logic;   -- '1' = write

	signal currentIO : unsigned(7 downto 0);
	signal ioDir     : unsigned(7 downto 0);
	signal ioData    : unsigned(7 downto 0);
	signal accessIO  : std_logic;
	signal ena       : std_logic;   -- enable masked by RDY on read cycles
begin
	ena <= enable and (rdy or localWe);

	cpu: entity work.cpu65xx(fast)
	generic map (
		-- ALU input / output registers on the free-running clk: the ALU only
		-- sees A, X, Y, S, T and opcInfo, all updated on 'enable', which comes
		-- once every 32 clk (or less often while BA stalls the CPU), so the
		-- registered values are ready 2 clk after an enable. Needed to meet
		-- 31.5 MHz on the GW1NR-9 (18 levels opcInfo -> ALU -> A/X/Y).
		-- pipelineOpcode stays off: it changes when the opcode is taken.
		pipelineOpcode => false,
		pipelineAluMux => true,
		pipelineAluOut => true
	)
	port map (
		clk    => clk,
		enable => ena,
		reset  => reset,
		nmi_n  => nmi_n,
		irq_n  => irq_n,
		so_n   => '1',
		di     => localDi,
		do     => localDo,
		addr   => localA,
		we     => localWe,
		debugOpcode => open,
		debugPc => open,
		debugA => open,
		debugX => open,
		debugY => open,
		debugS => open
	);

	accessIO <= '1' when localA(15 downto 1) = 0 else '0';
	localDi  <= localDo when localWe = '1' else di when accessIO = '0'
	            else ioDir when localA(0) = '0' else currentIO;

	process(clk)
	begin
		if rising_edge(clk) then
			if accessIO = '1' and localWe = '1' and ena = '1' then
				if localA(0) = '0' then
					ioDir <= localDo;
				else
					ioData <= localDo;
				end if;
			end if;

			currentIO <= (ioData and ioDir) or (diIO and not ioDir);

			nmi_ack <= '0';
			if ena = '1' and localWe = '0' and localA = x"FFFA" then
				nmi_ack <= '1';
			end if;

			if reset = '1' then
				ioDir <= (others => '0');
				ioData <= (others => '1');
				currentIO <= "00111111";
			end if;
		end if;
	end process;

	addr <= localA;
	do   <= localDo;
	we   <= localWe;
	doIO <= currentIO;
end architecture;
