-- sim/tb_bmover_phases_xrst_sv.vhd -- a reset in the middle of a SAVE under CLK_SPLIT (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 14, Step 5 ruling): xrst's shape
-- and clocks (default shape, NB_ENG 2, aclk 2,222 ps, bclk 4,444 ps), RST_MID 0, and rst for
-- 10 bclk cycles once the first save has moved 100 W beats: the store side fills the save
-- crossing as soon as the save starts, so it holds words at the reset (MEASURED in scratch:
-- see task-14-report.md, "Step 5 ruling").  Then the HBM images are rewritten and the job
-- runs from the top; every value check runs on the restarted job.
-- sim/mutants/b_bsplit_rst.json's R2 runs here.
library ieee;
use ieee.std_logic_1164.all;

entity tb_bmover_phases_xrst_sv is
end entity;

architecture sim of tb_bmover_phases_xrst_sv is
begin
  u : entity work.tb_bmover_phases
    generic map(NB_ENG => 2, RD_LAT => 40,
                CLK_SPLIT => true, ACLK_PS => 2222, BCLK_PS => 4444, BOFF_PS => 0,
                RST_MID => 0, RST_SV => 100);
end architecture;
