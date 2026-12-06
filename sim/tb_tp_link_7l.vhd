-- sim/tb_tp_link_7l.vhd -- gate row for rtl/tp_link.vhd at SEVEN lanes each way (2026-12-04, the
-- configurable lane set; tp1-ledger.md ruling): SUITE 1's cases (clean striped, faults, the LAST
-- lane dead TX-visible, the last lane dead RX-only reported by the peer, a 1 ms RX-only down).
-- At NL 7 the last lane is lane 6, whose RX channel_up bit rides header w5 bit 23
-- (tp_link_pkg.tp_upbit), so D4 is the case that proves the seventh lane's report reaches the
-- sender.  The bench, its oracle and its checks are sim/tp_link_bench.vhd.
library ieee;
use ieee.std_logic_1164.all;

entity tb_tp_link_7l is
  generic(SOAK : natural := 0; CHECK_MASK : natural := 383);   -- bit 8: D6 (2026-12-05)
end entity;

architecture sim of tb_tp_link_7l is
begin
  b : entity work.tp_link_bench
    generic map(NAME => "tb_tp_link_7l", SUITE => 1, NL => 7, SOAK => SOAK, CHECK_MASK => CHECK_MASK);
end architecture;
