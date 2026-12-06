-- sim/tb_tp_link_2l.vhd -- gate row for rtl/tp_link.vhd (TP spec 2026-12-02 phase 2a): two lanes each way, lane skew 8 vs 40 cycles, striping, one lane dead.
-- The bench, its oracle and its checks are sim/tp_link_bench.vhd.
library ieee;
use ieee.std_logic_1164.all;

entity tb_tp_link_2l is
  generic(SOAK : natural := 0; CHECK_MASK : natural := 383);   -- bit 8: D6 (2026-12-05)
end entity;

architecture sim of tb_tp_link_2l is
begin
  b : entity work.tp_link_bench
    generic map(NAME => "tb_tp_link_2l", SUITE => 1, NL => 2, SOAK => SOAK, CHECK_MASK => CHECK_MASK);
end architecture;
