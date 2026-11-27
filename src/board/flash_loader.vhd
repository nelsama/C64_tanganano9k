--
-- flash_loader.vhd : boot copy from the Tang Nano 9K SPI flash (P25Q32) to
-- the PSRAM, while the C64 is held in reset.
--
--   1. wait for the PSRAM (mem_ready)
--   2. 0xAB "release from deep power-down", then >= 3 us (tRES1)
--   3. 0x03 READ from FLASH_ADDR, LEN bytes, each one written to the PSRAM
--      at PSRAM_ADDR + i through the c64_mem loader port
--   4. done = '1' (sticky until rst)
--
-- SPI mode 0, SCK = clk / 4 (7.9 MHz at 31.5 MHz): a byte every 32 clk.
-- MISO is sampled on the clk edge that raises SCK (data shifted out by the
-- flash after the previous falling edge).
--
-- seen = '1' once MISO was low during the read (the flash answered).
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity flash_loader is
  generic (
    FLASH_ADDR : integer := 16#000000#;
    PSRAM_ADDR : integer := 16#010000#;
    LEN        : integer := 16#5000#     -- BASIC 8K + KERNAL 8K + CHARGEN 4K
  );
  port (
    clk        : in  std_logic;           -- clk32
    rst        : in  std_logic;
    mem_ready  : in  std_logic;
    -- c64_mem loader port
    ld_act     : out std_logic;
    ld_wr      : out std_logic;
    ld_addr    : out std_logic_vector(21 downto 0);
    ld_data    : out std_logic_vector(7 downto 0);
    done       : out std_logic;
    seen       : out std_logic;
    -- SPI flash
    flash_cs_n : out std_logic;
    flash_clk  : out std_logic;
    flash_mosi : out std_logic;
    flash_miso : in  std_logic
  );
end entity;

architecture rtl of flash_loader is
  type st_t is (S_WAIT, S_WAKE, S_GAP, S_CMD, S_DATA, S_DONE);
  signal st    : st_t := S_WAIT;
  signal ph    : unsigned(1 downto 0) := (others => '0');   -- SCK phase
  signal bitn  : unsigned(5 downto 0) := (others => '0');   -- bit in the shift
  signal sh    : std_logic_vector(31 downto 0) := (others => '0');
  signal rx    : std_logic_vector(7 downto 0) := (others => '0');
  signal cnt   : unsigned(15 downto 0) := (others => '0');
  signal gap   : unsigned(8 downto 0) := (others => '0');
  signal cs_i, ck_i : std_logic := '1';
  signal wr_i  : std_logic := '0';
  signal done_i, seen_i : std_logic := '0';
  signal adr_i : unsigned(21 downto 0) := (others => '0');
  constant CMD_READ : std_logic_vector(31 downto 0) :=
    x"03" & std_logic_vector(to_unsigned(FLASH_ADDR, 24));
begin
  flash_cs_n <= cs_i;
  flash_clk  <= ck_i;
  flash_mosi <= sh(31);
  ld_act  <= not done_i;
  ld_wr   <= wr_i;
  ld_addr <= std_logic_vector(adr_i);
  ld_data <= rx;
  done    <= done_i;
  seen    <= seen_i;

  process(clk)
  begin
    if rising_edge(clk) then
      wr_i <= '0';
      -- SCK phases while CS is active: 0,1 low, 2,3 high
      if cs_i = '0' then
        ph <= ph + 1;
        if ph = 1 then
          ck_i <= '1';
          rx <= rx(6 downto 0) & flash_miso;     -- sampled as SCK rises
          if flash_miso = '0' and st = S_DATA then
            seen_i <= '1';
          end if;
        elsif ph = 3 then
          ck_i <= '0';
          sh <= sh(30 downto 0) & '1';           -- next MOSI bit
          bitn <= bitn + 1;
        end if;
      else
        ph <= (others => '0');
        ck_i <= '0';
      end if;

      case st is
        when S_WAIT =>
          cs_i <= '1';
          if mem_ready = '1' then
            sh   <= x"AB" & x"FFFFFF";
            bitn <= (others => '0');
            cs_i <= '0';
            st   <= S_WAKE;
          end if;
        when S_WAKE =>
          if ph = 3 and bitn = 7 then
            cs_i <= '1';
            gap  <= (others => '0');
            st   <= S_GAP;
          end if;
        when S_GAP =>                            -- 512 clk = 16 us > tRES1
          gap <= gap + 1;
          if gap = 511 then
            sh   <= CMD_READ;
            bitn <= (others => '0');
            cs_i <= '0';
            st   <= S_CMD;
          end if;
        when S_CMD =>
          if ph = 3 and bitn = 31 then
            bitn  <= (others => '0');
            cnt   <= (others => '0');
            adr_i <= to_unsigned(PSRAM_ADDR, 22) - 1;
            st    <= S_DATA;
          end if;
        when S_DATA =>
          if ph = 3 and bitn(2 downto 0) = 7 then  -- rx holds a full byte
            wr_i  <= '1';
            adr_i <= adr_i + 1;
            cnt   <= cnt + 1;
            if cnt = LEN - 1 then
              cs_i <= '1';
              st   <= S_DONE;
            end if;
          end if;
        when S_DONE =>
          cs_i   <= '1';
          done_i <= '1';
      end case;

      if rst = '1' then
        st <= S_WAIT;
        cs_i <= '1';
        done_i <= '0';
        seen_i <= '0';
      end if;
    end if;
  end process;
end architecture;
