-- sim/tb_bmover_phases_27b_xr2.vhd -- tb_bmover_phases_27b_x at 450/200 (aclk 2,222 ps,
-- bclk 5,000 ps; spec 3.3, Review Focus 1): the store side slower than half the mover, so the
-- load crossing's mw_room and the save crossing's mr_avail throttle the movers.  Plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 14.  NEEDS AN UNLIMITED STACK,
-- which sim/regress.sh's tb_big_stack gives this row.
library ieee;
use ieee.std_logic_1164.all;

entity tb_bmover_phases_27b_xr2 is
end entity;

architecture sim of tb_bmover_phases_27b_xr2 is
begin
  u : entity work.tb_bmover_phases
    generic map(VAL_HEADS => 48, KEY_HEADS => 16, DIM => 128, LAYERS => 48, LAYER => 39,
                RECUR_LANES => 16, NWIDE => true, MAXOUT => 8, RD_LAT => 144,
                B_RUN => 60000, NB_ENG => 3,
                CLK_SPLIT => true, ACLK_PS => 2222, BCLK_PS => 5000, BOFF_PS => 0);
end architecture;
