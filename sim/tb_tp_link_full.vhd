-- sim/tb_tp_link_full.vhd -- gate row for rtl/tp_link.vhd (TP spec 2026-12-02 phase 2a): the spec geometry, 2,048 B chunks, T_HB 250, T_RTO 2500.
-- The bench, its oracle and its checks are sim/tp_link_bench.vhd.
library ieee;
use ieee.std_logic_1164.all;

entity tb_tp_link_full is
  generic(SOAK : natural := 0; CHECK_MASK : natural := 127);
end entity;

architecture sim of tb_tp_link_full is
begin
  b : entity work.tp_link_bench
    generic map(NAME => "tb_tp_link_full", SUITE => 2, NL => 1, CB => 256, THB => 250, TRTO => 2500, SOAK => SOAK, CHECK_MASK => CHECK_MASK);
end architecture;
