-- sim/tb_gdn_bxfer_rfast.vhd -- sim/tb_gdn_bxfer.vhd at aclk 225 MHz, bclk 450 MHz (bclk faster than aclk: the ratio inverted) (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 3.3).  Pins generics only.
-- AVAIL_FALLS => false (fix round 1, I1): here the mover's own clock (aclk) is slower than
-- the store's (bclk), so the save queue is fed faster than the mover can ever drain it and
-- mr_avail genuinely never falls while beats remain (MEASURED in review: avail_mid 0); the
-- other three rows keep the check at its default true.
library ieee;
use ieee.std_logic_1164.all;

entity tb_gdn_bxfer_rfast is
end entity;

architecture sim of tb_gdn_bxfer_rfast is
begin
  u : entity work.tb_gdn_bxfer
    generic map(APS => 4444, BPS => 2222, AVAIL_FALLS => false);
end architecture;
