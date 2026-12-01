-- sim/tb_bmover_phases_xrst.vhd -- a reset in the middle of a load under CLK_SPLIT (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 14, Review Focus 5's mid-job
-- form): the bench's default shape at NB_ENG 2, aclk 2,222 ps and bclk 4,444 ps, rst for 10
-- bclk cycles once the first load has moved 37 beats, then the job from the top; every value
-- check runs on the restarted job.  sim/mutants/b_bsplit_rst.json's rows run here.
library ieee;
use ieee.std_logic_1164.all;

entity tb_bmover_phases_xrst is
end entity;

architecture sim of tb_bmover_phases_xrst is
begin
  u : entity work.tb_bmover_phases
    generic map(NB_ENG => 2, RD_LAT => 40,
                CLK_SPLIT => true, ACLK_PS => 2222, BCLK_PS => 4444, BOFF_PS => 0,
                RST_MID => 37);
end architecture;
