-- rtl/tp_rx_diag.vhd -- per-core Aurora RX diagnostics and lock flags for rtl/tp_card_link.vhd
-- (jccard_tp3h; spec docs/superpowers/specs/2026-12-07-jc-tp3h-link-diagnostics.md).  Hand-maintained.
--
-- tp_lock_flag: an unclocked lock level (a QPLL lock, the GTG MMCM's LOCKED) through a two-register
--   synchroniser into clk (first stage lk_s1 takes the input port), its level (lvl) and a sticky
--   "fell since the last start" flag (fell), cleared by rst and by start.
--
-- tp_rx_diag: four event counters of one core's RX side, counted in the core's user clock (uclk)
--   and read in clk:
--     0 herr  rising edges of rx_hard_err (RX buffer error: CBCC FIFO or the GT elastic buffer)
--     1 lupf  falling edges of rx_lane_up (the lane state machine left READY: block sync loss etc.)
--     2 serr  cycles with rx_soft_err high (invalid sync headers / blocks below the hard threshold)
--     3 rbuf  rising edges of gt_rxbufstatus(2), first synchronised into uclk (rb_s, two registers;
--             its source is the GT's RX clock).  A pulse shorter than ~2 uclk cycles can be missed;
--             the GT holds the status until its buffer is reset, and herr carries it as well.
--   CROSSING.  Each counter is a binary register in uclk, copied each cycle into a Gray register
--   (ug); a binary counter moves by at most one per cycle, so ug changes at most one bit per
--   counter per uclk cycle and any sample of it is the old or the new value of each counter.  ug
--   crosses into clk through two ASYNC_REG registers (dg1 takes the register ug, never logic), is
--   converted back to binary, and the outputs are (count - base) mod 2**W, where base is the count
--   latched at the last `start`: clear-on-START without any crossing from clk into uclk.  The uclk
--   counters reset only on urst (the cell's reset, synchronised into uclk by the caller); a reset
--   that lands while ug is non-zero changes several bits at once, so the first clk samples after a
--   card reset may be wrong (rst also clears base; counts are read after a START).
--   Bounds (hw/jc/link/jc_link_timing.tcl jlk_tp_cdc): dg1 datapath-only and bus-skewed at
--   min(clk, uclk) periods; rb_s from any clock other than uclk at the uclk period (optional).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tp_lock_flag is
  port(
    clk, rst, start : in  std_logic;
    lck             : in  std_logic;     -- no clock
    fell            : out std_logic;     -- clk: lck fell since the last start / rst (sticky)
    lvl             : out std_logic);    -- clk: lck now (synchronised)
end entity;

architecture rtl of tp_lock_flag is
  signal lk_s1, lk_s2 : std_logic := '0';
  signal lk_d, f_r : std_logic := '0';
  attribute ASYNC_REG : string;
  attribute ASYNC_REG of lk_s1, lk_s2 : signal is "TRUE";
begin
  process(clk)
  begin
    if rising_edge(clk) then
      lk_s1 <= lck;
      lk_s2 <= lk_s1;
      lk_d <= lk_s2;
      if rst = '1' or start = '1' then
        f_r <= '0';
      elsif lk_d = '1' and lk_s2 = '0' then
        f_r <= '1';
      end if;
    end if;
  end process;
  fell <= f_r;
  lvl <= lk_s2;
end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tp_rx_diag is
  generic(W : positive := 32);
  port(
    uclk  : in  std_logic;               -- the core's user clock
    urst  : in  std_logic;               -- reset, already synchronised into uclk
    herr  : in  std_logic;               -- rx_hard_err (uclk)
    serr  : in  std_logic;               -- rx_soft_err (uclk)
    lup   : in  std_logic;               -- rx_lane_up (uclk)
    rbuf  : in  std_logic;               -- gt_rxbufstatus(2) (the GT's RX clock)
    clk   : in  std_logic;
    rst   : in  std_logic;
    start : in  std_logic;               -- clk: re-base every counter to 0
    c_herr, c_lupf, c_serr, c_rbuf : out unsigned(W-1 downto 0));   -- clk, since the last start
end entity;

architecture rtl of tp_rx_diag is
  type cnt_arr is array (0 to 3) of unsigned(W-1 downto 0);
  signal ub : cnt_arr := (others => (others => '0'));
  signal ug : std_logic_vector(4*W-1 downto 0) := (others => '0');
  signal dg1, dg2 : std_logic_vector(4*W-1 downto 0) := (others => '0');
  signal rb_s : std_logic_vector(1 downto 0) := "00";
  signal he_r, se_r, lu_r, he_d, lu_d, rb_d : std_logic := '0';
  signal cb, base, cv : cnt_arr := (others => (others => '0'));
  attribute ASYNC_REG : string;
  attribute ASYNC_REG of dg1, dg2, rb_s : signal is "TRUE";

  function g2b(g : std_logic_vector) return unsigned is
    variable gg : std_logic_vector(g'length-1 downto 0) := g;
    variable b : unsigned(g'length-1 downto 0);
  begin
    b(b'high) := gg(gg'high);
    for i in b'high-1 downto 0 loop
      b(i) := b(i+1) xor gg(i);
    end loop;
    return b;
  end function;
begin
  u : process(uclk)
    variable inc : std_logic_vector(0 to 3);
  begin
    if rising_edge(uclk) then
      rb_s <= rb_s(0) & rbuf;
      he_r <= herr; se_r <= serr; lu_r <= lup;
      he_d <= he_r; lu_d <= lu_r; rb_d <= rb_s(1);
      inc(0) := he_r and not he_d;
      inc(1) := lu_d and not lu_r;
      inc(2) := se_r;
      inc(3) := rb_s(1) and not rb_d;
      for j in 0 to 3 loop
        if urst = '1' then
          ub(j) <= (others => '0');
        elsif inc(j) = '1' then
          ub(j) <= ub(j) + 1;
        end if;
        ug(W*j+W-1 downto W*j) <= std_logic_vector(ub(j) xor shift_right(ub(j), 1));
      end loop;
    end if;
  end process;

  c : process(clk)
  begin
    if rising_edge(clk) then
      dg1 <= ug;
      dg2 <= dg1;
      for j in 0 to 3 loop
        cb(j) <= g2b(dg2(W*j+W-1 downto W*j));
        cv(j) <= cb(j) - base(j);
      end loop;
      if rst = '1' then
        base <= (others => (others => '0'));
      elsif start = '1' then
        base <= cb;
      end if;
    end if;
  end process;
  c_herr <= cv(0);  c_lupf <= cv(1);  c_serr <= cv(2);  c_rbuf <= cv(3);
end architecture;
