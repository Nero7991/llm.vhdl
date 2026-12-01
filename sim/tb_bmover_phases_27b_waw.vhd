-- sim/tb_bmover_phases_27b_waw.vhd -- the state mover's AW-before-W order on the narrow
-- movers' PIPE save path, at the 27B shape, reached on every run.
-- docs/debugging/2026-11-25_bmover-w-before-aw.md: sim/bphase27.sh's row L16_N0_lat40
-- (RECUR_LANES 16, NWIDE false, RD_LAT 40, B_RUN 73158) failed with "W beat with no
-- outstanding AW" because rtl/gdn_state_axi.vhd's PIPE save path raised W beat 0 of the
-- conv-tap save ~20 cycles after the save started without waiting for AW 0, and the
-- bench's random 48-cycle AW stall happened to cover that phase start.  AW_HOLD 64 holds
-- AW at the start of every save phase on the stalling pass, so the order is checked on
-- every run instead of by PRNG alignment.  MEASURED: fails on the unfixed mover, passes
-- on the fixed one.  NWIDE false is the configuration every card build ships today
-- (hw/jc/card/levers_off.patch); RECUR_LANES 16 is the failing row's.  NEEDS AN
-- UNLIMITED STACK, which sim/regress.sh's tb_big_stack gives this row.
library ieee;
use ieee.std_logic_1164.all;

entity tb_bmover_phases_27b_waw is
end entity;

architecture sim of tb_bmover_phases_27b_waw is
begin
  u : entity work.tb_bmover_phases
    generic map(VAL_HEADS => 48, KEY_HEADS => 16, DIM => 128, LAYERS => 48, LAYER => 39,
                RECUR_LANES => 16, NWIDE => false, MAXOUT => 8, RD_LAT => 40,
                B_RUN => 60000, AW_HOLD => 64);
end architecture;
