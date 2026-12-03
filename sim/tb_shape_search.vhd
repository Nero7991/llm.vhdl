-- sim/tb_shape_search.vhd -- rtl/shape_search.vhd, EXHAUSTIVE over n = 0..MAXN, against two
-- independent oracles: integer ceiling division, and the multiply-up loop
-- rtl/matvec_int4_desc_axi.vhd's S_SHAPE runs today (written out here as that loop, not as
-- the search).  Both shapes the A engine searches at the card's geometry: D = 48 (ROWS_IF)
-- and D = 32 (BLK) up to 17,408.  Also checks the cycle contract: busy for exactly NB cycles.
-- Plan docs/superpowers/plans/2026-12-02-jc-n1-levers.md Task 4.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_shape_search is
end entity;

architecture tb of tb_shape_search is
  constant MAXN : positive := 17408;
  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal st48, st32 : std_logic := '0';
  signal n : natural range 0 to MAXN := 0;
  signal bz48, bz32 : std_logic;
  signal q48, q32 : natural range 0 to MAXN;
  signal fin : boolean := false;

  -- the A engine's multiply-up loop, as it is written there (S_SHAPE), run to its fixpoint
  function loop_tiles(nn : natural; d : positive) return natural is
    variable acc, t : natural := 0;
  begin
    while acc < nn loop
      acc := acc + d; t := t + 1;
    end loop;
    return t;
  end function;
begin
  clk <= not clk after 5 ns when not fin;

  u48 : entity work.shape_search
    generic map(D => 48, MAXN => MAXN, NB => 9)
    port map(clk => clk, rst => rst, start => st48, n => n, busy => bz48, q => q48);
  u32 : entity work.shape_search
    generic map(D => 32, MAXN => MAXN, NB => 10)
    port map(clk => clk, rst => rst, start => st32, n => n, busy => bz32, q => q32);

  stim : process is
    variable bad, checks, c48, c32 : natural := 0;
  begin
    wait until rising_edge(clk);
    rst <= '0';
    wait until rising_edge(clk);
    for i in 0 to MAXN loop
      n <= i; st48 <= '1'; st32 <= '1';
      wait until rising_edge(clk);
      st48 <= '0'; st32 <= '0';
      c48 := 0; c32 := 0;
      loop
        wait until rising_edge(clk);
        if bz48 = '1' then c48 := c48 + 1; end if;
        if bz32 = '1' then c32 := c32 + 1; end if;
        exit when bz48 = '0' and bz32 = '0';
      end loop;
      checks := checks + 1;
      if q48 /= (i + 47) / 48 or q48 /= loop_tiles(i, 48)
         or q32 /= (i + 31) / 32 or q32 /= loop_tiles(i, 32)
         or c48 /= 9 or c32 /= 10 then
        bad := bad + 1;
        if bad < 10 then
          report "tb_shape_search: n " & integer'image(i) & " q48 " & integer'image(q48)
               & " q32 " & integer'image(q32) & " cycles " & integer'image(c48) & "/"
               & integer'image(c32) severity error;
        end if;
      end if;
    end loop;
    if bad = 0 and checks = MAXN + 1 then
      report "tb_shape_search RESULT: PASS -- " & integer'image(checks)
           & " values of n, D 48 and D 32, both oracles, NB cycles each";
    else
      report "tb_shape_search RESULT: FAIL -- " & integer'image(bad) & " of "
           & integer'image(checks) severity failure;
    end if;
    fin <= true;
    wait;
  end process;
end architecture;
