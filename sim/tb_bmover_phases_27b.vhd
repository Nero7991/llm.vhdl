-- sim/tb_bmover_phases_27b.vhd -- subsystem B's state mover for ONE job at the 27B shape: the JC_B_LEVERS card (16 lanes, NWIDE), at the slowest HBM read latency swept
-- (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 3, spec 3.1 and 3.2).
-- sim/tb_bmover_phases.vhd with VAL_HEADS 48, KEY_HEADS 16, DIM 128 (model_cfg_pkg
-- QWEN38_27B), 48 GDN layers, layer 39 (its arena near the top of the bench's state
-- window, so the layer-stride arithmetic is exercised), and the card's mover (MAXOUT 8; PIPE
-- and WIDE at the bench's true defaults, as rtl/fk33_llama_top.vhd's u_state).  B_RUN is a
-- stand-in length here, not the block's run: it must exceed the stand-in's check walk
-- (VAL_HEADS*DIM*DIM/RECUR_LANES + 3 cycles).  The phase profile with the measured block
-- run is sim/bphase27.sh.  NEEDS AN UNLIMITED STACK (MEASURED in planning: a segfault at
-- the default 8 MB), which sim/regress.sh's tb_big_stack gives this row.
library ieee;
use ieee.std_logic_1164.all;

entity tb_bmover_phases_27b is
end entity;

architecture sim of tb_bmover_phases_27b is
begin
  u : entity work.tb_bmover_phases
    generic map(VAL_HEADS => 48, KEY_HEADS => 16, DIM => 128, LAYERS => 48, LAYER => 39,
                RECUR_LANES => 16, NWIDE => true, MAXOUT => 8, RD_LAT => 80,
                B_RUN => 60000);
end architecture;
