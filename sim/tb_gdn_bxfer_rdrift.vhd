-- sim/tb_gdn_bxfer_rdrift.vhd -- sim/tb_gdn_bxfer.vhd at aclk_a 450 MHz, bclk 224.97 MHz, first bclk edge 700 ps late (phase drift through every alignment) (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 3.3).  Pins generics only.
library ieee;
use ieee.std_logic_1164.all;

entity tb_gdn_bxfer_rdrift is
end entity;

architecture sim of tb_gdn_bxfer_rdrift is
begin
  u : entity work.tb_gdn_bxfer
    generic map(APS => 2222, BPS => 4445, BOFF => 700);
end architecture;
