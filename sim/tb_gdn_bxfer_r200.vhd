-- sim/tb_gdn_bxfer_r200.vhd -- sim/tb_gdn_bxfer.vhd at aclk_a 450 MHz, bclk 200 MHz (a slower bclk than the card's) (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 3.3).  Pins generics only.
library ieee;
use ieee.std_logic_1164.all;

entity tb_gdn_bxfer_r200 is
end entity;

architecture sim of tb_gdn_bxfer_r200 is
begin
  u : entity work.tb_gdn_bxfer
    generic map(APS => 2222, BPS => 5000);
end architecture;
