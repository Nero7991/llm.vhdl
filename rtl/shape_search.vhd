-- rtl/shape_search.vhd -- q = ceil(n / D) for a synthesis-constant D, by bit-serial search.
-- Plan docs/superpowers/plans/2026-12-02-jc-n1-levers.md Task 10 (spec
-- 2026-12-02-jc-next-fabric-lever-design section 3.3, the descriptor shape-check hoist).
--
-- WHY.  rtl/matvec_int4_desc_axi.vhd's S_SHAPE finds tiles = ceil(n_rows / ROWS_IF) and
-- nblk = ceil(n_cols / BLK) by "multiplying up": one addition of the constant per cycle until
-- the accumulator covers the dimension, max(tiles, nblk) cycles per A job (76,854 cycles per
-- token on JC die A, spec section 2.4).  It refuses a divider on purpose (a divide by 48 was
-- once that file's whole critical path).  This keeps the rule -- adders and comparators
-- against constants only, no divider and no reciprocal -- and walks the quotient's bits from
-- the top instead: t is the largest integer with t*D < n, built one bit a cycle, so the
-- search takes NB cycles whatever n is, and q = t + 1 (0 for n = 0).
--
-- THE CONTRACT.  `start` (one cycle) latches n; `busy` is high from the edge after it for
-- exactly NB cycles; `q` is valid and held from the edge `busy` falls until the next start.
-- NB must satisfy 2**NB >= ceil(MAXN / D) (elaboration pin below), so every n in 0..MAXN is
-- covered.  Each step adds the constant D * 2**b (b the bit) and compares: one adder and one
-- comparator, the multiply-up loop's own hardware, with a mux of NB constants.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity shape_search is
  generic(
    D    : positive := 48;
    MAXN : positive := 17408;
    NB   : positive := 9
  );
  port(
    clk   : in  std_logic;
    rst   : in  std_logic;
    start : in  std_logic;
    n     : in  natural range 0 to MAXN;
    busy  : out std_logic := '0';
    q     : out natural range 0 to MAXN := 0
  );
end entity;

architecture rtl of shape_search is
  -- 2**NB must reach ceil(MAXN/D): a negative natural otherwise (an elaboration error in GHDL
  -- and in Vivado, which drops asserts)
  constant CHK_NB : natural := 2**NB - (MAXN + D - 1) / D;
  type step_t is array (0 to NB-1) of natural;
  function steps return step_t is
    variable r : step_t;
  begin
    for b in 0 to NB-1 loop r(b) := D * 2**b; end loop;
    return r;
  end function;
  constant STEP : step_t := steps;
  signal bz : std_logic := '0';
begin
  busy <= bz;

  p : process(clk) is
    variable nn   : natural range 0 to MAXN := 0;
    variable acc  : natural := 0;              -- t * D, always < nn (or 0)
    variable t    : natural := 0;
    variable b    : natural range 0 to NB-1 := 0;
    variable cand : natural;
  begin
    if rising_edge(clk) then
      if rst = '1' then
        bz <= '0';
      elsif start = '1' then
        nn := n; acc := 0; t := 0; b := NB-1;
        bz <= '1';
      elsif bz = '1' then
        cand := acc + STEP(b);
        if cand < nn then
          acc := cand;
          t   := t + 2**b;
        end if;
        if b = 0 then
          bz <= '0';
          if nn = 0 then q <= 0; else q <= t + 1; end if;
        else
          b := b - 1;
        end if;
      end if;
    end if;
  end process;
end architecture;
