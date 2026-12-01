-- sim/tb_bmover_phases_27b_xdrift.vhd -- tb_bmover_phases_27b_x with bclk at 4,445 ps
-- (450/224.97) and its first edge 700 ps late, so the two clocks drift through every phase
-- alignment over the job (Review Focus 1: a 2:1 that stops being 2:1).  Plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 14.  NEEDS AN UNLIMITED STACK,
-- which sim/regress.sh's tb_big_stack gives this row.
library ieee;
use ieee.std_logic_1164.all;

entity tb_bmover_phases_27b_xdrift is
end entity;

architecture sim of tb_bmover_phases_27b_xdrift is
begin
  u : entity work.tb_bmover_phases
    generic map(VAL_HEADS => 48, KEY_HEADS => 16, DIM => 128, LAYERS => 48, LAYER => 39,
                RECUR_LANES => 16, NWIDE => true, MAXOUT => 8, RD_LAT => 144,
                B_RUN => 60000, NB_ENG => 3,
                CLK_SPLIT => true, ACLK_PS => 2222, BCLK_PS => 4445, BOFF_PS => 700);
end architecture;
