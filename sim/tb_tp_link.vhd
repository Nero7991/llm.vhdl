-- sim/tb_tp_link.vhd -- gate row for rtl/tp_link.vhd (TP spec 2026-12-02 phase 2a): one lane each way, CB 32, the fault cases C1-C10.
-- The bench, its oracle and its checks are sim/tp_link_bench.vhd.
library ieee;
use ieee.std_logic_1164.all;

entity tb_tp_link is
  generic(SOAK : natural := 0; CHECK_MASK : natural := 255);
end entity;

architecture sim of tb_tp_link is
begin
  b : entity work.tp_link_bench
    generic map(NAME => "tb_tp_link", SUITE => 0, NL => 1, SOAK => SOAK, CHECK_MASK => CHECK_MASK);
end architecture;
