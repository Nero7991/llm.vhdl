-- sim/tb_bmover_phases_27b_h3.vhd -- subsystem B's state mover for ONE job at the 27B shape with
-- three head engines: the state and exponent stores banked per engine group
-- (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 10, lever H).
-- sim/tb_bmover_phases_27b.vhd with NB_ENG 3: VAL_HEADS 48 in three banks of 16 heads, 16
-- lanes, NWIDE, MAXOUT 8, RD_LAT 80, layer 39.  The stand-in walks each bank through its own
-- engine's ports in lockstep, and the load and save checks are over the global image, so a
-- beat routed to the wrong bank, or an engine served from the wrong bank, is a value
-- mismatch.  NEEDS AN UNLIMITED STACK, which sim/regress.sh's tb_big_stack gives this row.
library ieee;
use ieee.std_logic_1164.all;

entity tb_bmover_phases_27b_h3 is
end entity;

architecture sim of tb_bmover_phases_27b_h3 is
begin
  u : entity work.tb_bmover_phases
    generic map(VAL_HEADS => 48, KEY_HEADS => 16, DIM => 128, LAYERS => 48, LAYER => 39,
                RECUR_LANES => 16, NWIDE => true, MAXOUT => 8, RD_LAT => 80,
                B_RUN => 60000, NB_ENG => 3);
end architecture;
