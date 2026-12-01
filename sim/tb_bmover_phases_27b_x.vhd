-- sim/tb_bmover_phases_27b_x.vhd -- subsystem B's state mover under CLK_SPLIT at the card's
-- clock ratio (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 14, spec 2.4,
-- Review Focus 1): the movers on aclk_a (2,222 ps, 450 MHz), the memories on bclk (4,444 ps,
-- 225 MHz), phase-aligned, through rtl/gdn_bxfer.vhd.  tb_bmover_phases_27b_h3's 27B shape
-- (VAL_HEADS 48 in three banks, 16 lanes, NWIDE, MAXOUT 8, layer 39) with RD_LAT 144 aclk
-- cycles (R30: 144 at 450 MHz is the 40 cycles at 125).  Every value check is the unsplit
-- row's.  NEEDS AN UNLIMITED STACK, which sim/regress.sh's tb_big_stack gives this row.
library ieee;
use ieee.std_logic_1164.all;

entity tb_bmover_phases_27b_x is
end entity;

architecture sim of tb_bmover_phases_27b_x is
begin
  u : entity work.tb_bmover_phases
    generic map(VAL_HEADS => 48, KEY_HEADS => 16, DIM => 128, LAYERS => 48, LAYER => 39,
                RECUR_LANES => 16, NWIDE => true, MAXOUT => 8, RD_LAT => 144,
                B_RUN => 60000, NB_ENG => 3,
                CLK_SPLIT => true, ACLK_PS => 2222, BCLK_PS => 4444, BOFF_PS => 0);
end architecture;
