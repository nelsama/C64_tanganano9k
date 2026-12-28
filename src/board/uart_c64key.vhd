--
-- uart_c64key.vhd : C64 keyboard from a serial terminal (115200 8N1).
--
-- Each received character is translated to the C64 key that produces it
-- (matrix column / row, plus SHIFT) and "typed" on c64_keymatrix:
-- [SHIFT down, 30 ms], key down 50 ms, key up, 30 ms, [SHIFT up, 30 ms]:
-- 80 ms per key, 140 ms with SHIFT.
-- Letters of both cases give the unshifted key (upper case on the screen).
-- Control: CR = RETURN, BS / DEL = INST/DEL, ESC (alone) or ^C = RUN/STOP,
-- ^L = CLR (SHIFT+HOME), ESC [ A/B/C/D = cursor keys.
-- Every received byte is also output (rx_data / rx_valid) for the echo.
-- Designed for typing by hand: no FIFO, characters arriving while a key is
-- being typed are dropped.
--
-- C64 matrix (column = PA bit, row = PB bit):
--   PA0 DEL RETURN CRSR-RT F7 F1 F3 F5 CRSR-DN   PA4 9 I J 0 M K O N
--   PA1 3 W A 4 Z S E LSHIFT                     PA5 + P L - . : @ ,
--   PA2 5 R D 6 C F T X                          PA6 POUND * ; HOME RSHIFT = ^ /
--   PA3 7 Y G 8 B H U V                          PA7 1 <- CTRL 2 SPACE C= Q STOP
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity uart_c64key is
  generic (
    CLK_HZ : integer := 31500000;
    BAUD   : integer := 115200
  );
  port (
    clk       : in  std_logic;
    rx        : in  std_logic;
    tick      : in  std_logic;                      -- one clk every ~4.2 ms
    key_code  : out std_logic_vector(5 downto 0);   -- column & row
    key_on    : out std_logic;
    key_shift : out std_logic;
    rx_data   : out std_logic_vector(7 downto 0);
    rx_valid  : out std_logic
  );
end entity;

architecture rtl of uart_c64key is
  constant CPB    : integer := CLK_HZ / BAUD;
  -- times in ticks (a long counter costs logic the chip does not have)
  constant T_HOLD : integer := 12;              -- 50 ms key down
  constant T_GAP  : integer := 8;               -- 30 ms between steps
  constant T_ESC  : integer := 6;               -- 25 ms for "ESC [ x"

  -- receiver
  signal rx_s    : std_logic_vector(2 downto 0) := (others => '1');
  signal rcnt    : integer range 0 to CPB * 3 / 2 := 0;
  signal rbit    : integer range 0 to 9 := 0;
  signal rsh     : std_logic_vector(7 downto 0) := (others => '0');
  signal rbusy   : std_logic := '0';
  signal rvalid  : std_logic := '0';
  signal rbyte   : std_logic_vector(7 downto 0) := (others => '0');

  -- typer
  type st_t is (S_IDLE, S_ESC, S_CSI, S_SDN, S_KDN, S_HOLD, S_KUP, S_GAP);
  signal st      : st_t := S_IDLE;
  signal tmr     : integer range 0 to T_HOLD := 0;
  signal code    : std_logic_vector(5 downto 0) := (others => '0');
  signal shf     : std_logic := '0';
  signal kon     : std_logic := '0';
  signal kshift  : std_logic := '0';

  -- ASCII -> valid & shift & column(3) & row(3); "00000000" = no key
  function k(s : std_logic; c, r : integer) return std_logic_vector is
  begin
    return '1' & s & std_logic_vector(to_unsigned(c, 3)) & std_logic_vector(to_unsigned(r, 3));
  end function;

  function xlat(ch : std_logic_vector(7 downto 0)) return std_logic_vector is
    variable n : integer := to_integer(unsigned(ch));
  begin
    if n >= 16#61# and n <= 16#7A# then n := n - 32; end if;   -- a..z -> A..Z
    case n is
      when 16#41# => return k('0', 1, 2);   -- A
      when 16#42# => return k('0', 3, 4);   -- B
      when 16#43# => return k('0', 2, 4);   -- C
      when 16#44# => return k('0', 2, 2);   -- D
      when 16#45# => return k('0', 1, 6);   -- E
      when 16#46# => return k('0', 2, 5);   -- F
      when 16#47# => return k('0', 3, 2);   -- G
      when 16#48# => return k('0', 3, 5);   -- H
      when 16#49# => return k('0', 4, 1);   -- I
      when 16#4A# => return k('0', 4, 2);   -- J
      when 16#4B# => return k('0', 4, 5);   -- K
      when 16#4C# => return k('0', 5, 2);   -- L
      when 16#4D# => return k('0', 4, 4);   -- M
      when 16#4E# => return k('0', 4, 7);   -- N
      when 16#4F# => return k('0', 4, 6);   -- O
      when 16#50# => return k('0', 5, 1);   -- P
      when 16#51# => return k('0', 7, 6);   -- Q
      when 16#52# => return k('0', 2, 1);   -- R
      when 16#53# => return k('0', 1, 5);   -- S
      when 16#54# => return k('0', 2, 6);   -- T
      when 16#55# => return k('0', 3, 6);   -- U
      when 16#56# => return k('0', 3, 7);   -- V
      when 16#57# => return k('0', 1, 1);   -- W
      when 16#58# => return k('0', 2, 7);   -- X
      when 16#59# => return k('0', 3, 1);   -- Y
      when 16#5A# => return k('0', 1, 4);   -- Z
      when 16#31# => return k('0', 7, 0);   -- 1
      when 16#32# => return k('0', 7, 3);   -- 2
      when 16#33# => return k('0', 1, 0);   -- 3
      when 16#34# => return k('0', 1, 3);   -- 4
      when 16#35# => return k('0', 2, 0);   -- 5
      when 16#36# => return k('0', 2, 3);   -- 6
      when 16#37# => return k('0', 3, 0);   -- 7
      when 16#38# => return k('0', 3, 3);   -- 8
      when 16#39# => return k('0', 4, 0);   -- 9
      when 16#30# => return k('0', 4, 3);   -- 0
      when 16#21# => return k('1', 7, 0);   -- !
      when 16#22# => return k('1', 7, 3);   -- "
      when 16#23# => return k('1', 1, 0);   -- #
      when 16#24# => return k('1', 1, 3);   -- $
      when 16#25# => return k('1', 2, 0);   -- %
      when 16#26# => return k('1', 2, 3);   -- &
      when 16#27# => return k('1', 3, 0);   -- '
      when 16#28# => return k('1', 3, 3);   -- (
      when 16#29# => return k('1', 4, 0);   -- )
      when 16#20# => return k('0', 7, 4);   -- space
      when 16#0D# => return k('0', 0, 1);   -- RETURN
      when 16#08# | 16#7F# => return k('0', 0, 0);   -- INST/DEL
      when 16#03# => return k('0', 7, 7);   -- ^C: RUN/STOP
      when 16#0C# => return k('1', 6, 3);   -- ^L: CLR
      when 16#2B# => return k('0', 5, 0);   -- +
      when 16#2D# => return k('0', 5, 3);   -- -
      when 16#2E# => return k('0', 5, 4);   -- .
      when 16#3A# => return k('0', 5, 5);   -- :
      when 16#40# => return k('0', 5, 6);   -- @
      when 16#2C# => return k('0', 5, 7);   -- ,
      when 16#5C# => return k('0', 6, 0);   -- \ (pound)
      when 16#2A# => return k('0', 6, 1);   -- *
      when 16#3B# => return k('0', 6, 2);   -- ;
      when 16#3D# => return k('0', 6, 5);   -- =
      when 16#5E# => return k('0', 6, 6);   -- ^ (up arrow)
      when 16#2F# => return k('0', 6, 7);   -- /
      when 16#5F# => return k('0', 7, 1);   -- _ (left arrow)
      when 16#3C# => return k('1', 5, 7);   -- <
      when 16#3E# => return k('1', 5, 4);   -- >
      when 16#3F# => return k('1', 6, 7);   -- ?
      when 16#5B# => return k('1', 5, 5);   -- [
      when 16#5D# => return k('1', 6, 2);   -- ]
      when others => return x"00";
    end case;
  end function;
begin
  key_code  <= code;
  key_on    <= kon;
  key_shift <= kshift;
  rx_data   <= rbyte;
  rx_valid  <= rvalid;

  -- 8N1 receiver, sampled in the middle of each bit
  process(clk)
  begin
    if rising_edge(clk) then
      rx_s   <= rx_s(1 downto 0) & rx;
      rvalid <= '0';
      if rbusy = '0' then
        if rx_s(2) = '0' then
          rbusy <= '1';
          rcnt  <= CPB * 3 / 2 - 2;
          rbit  <= 0;
        end if;
      elsif rcnt /= 0 then
        rcnt <= rcnt - 1;
      else
        rcnt <= CPB - 1;
        if rbit = 8 then
          rbusy <= '0';
          if rx_s(2) = '1' then
            rbyte  <= rsh;
            rvalid <= '1';
          end if;
        else
          rsh  <= rx_s(2) & rsh(7 downto 1);
          rbit <= rbit + 1;
        end if;
      end if;
    end if;
  end process;

  -- typer
  process(clk)
    variable x : std_logic_vector(7 downto 0);
  begin
    if rising_edge(clk) then
      if tick = '1' and tmr /= 0 then
        tmr <= tmr - 1;
      end if;
      case st is
        when S_IDLE =>
          if rvalid = '1' then
            if rbyte = x"1B" then
              tmr <= T_ESC;
              st  <= S_ESC;
            else
              x := xlat(rbyte);
              if x(7) = '1' then
                shf  <= x(6);
                code <= x(5 downto 0);
                st   <= S_SDN;
              end if;
            end if;
          end if;
        when S_ESC =>                            -- ESC alone = RUN/STOP
          if rvalid = '1' and rbyte = x"5B" then
            tmr <= T_ESC;
            st  <= S_CSI;
          elsif rvalid = '1' or tmr = 0 then
            shf <= '0'; code <= "111111";        -- PA7 / PB7
            st  <= S_SDN;
          end if;
        when S_CSI =>
          if rvalid = '1' then
            st <= S_SDN;
            case rbyte is
              when x"41" => shf <= '1'; code <= "000111";   -- up: SHIFT + CRSR DN
              when x"42" => shf <= '0'; code <= "000111";   -- down
              when x"43" => shf <= '0'; code <= "000010";   -- right
              when x"44" => shf <= '1'; code <= "000010";   -- left: SHIFT + CRSR RT
              when others => st <= S_IDLE;
            end case;
          elsif tmr = 0 then
            st <= S_IDLE;
          end if;
        when S_SDN =>                            -- SHIFT first, if needed
          kshift <= shf;
          if shf = '1' then tmr <= T_GAP; else tmr <= 0; end if;
          st  <= S_KDN;
        when S_KDN =>
          if tmr = 0 then
            kon <= '1';
            tmr <= T_HOLD;
            st  <= S_HOLD;
          end if;
        when S_HOLD =>
          if tmr = 0 then
            kon <= '0';
            tmr <= T_GAP;
            st  <= S_KUP;
          end if;
        when S_KUP =>
          if tmr = 0 then
            kshift <= '0';
            if shf = '1' then tmr <= T_GAP; else tmr <= 0; end if;
            st  <= S_GAP;
          end if;
        when S_GAP =>
          if tmr = 0 then
            st <= S_IDLE;
          end if;
      end case;
    end if;
  end process;
end architecture;
