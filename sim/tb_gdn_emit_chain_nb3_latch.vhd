-- sim/tb_gdn_emit_chain_nb3_latch.vhd -- gdn_emit_chain's RESULT_LATCH at NB_ENG 3, gated
-- (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 8b, review I2).
-- sim/tb_gdn_emit_chain_nb3.vhd in its LATCH MODE: elastic producers at COL_GAP 4, each z
-- 1,500 cycles late, RMS_LANES 1, one block.  The columns run ahead, so the served engine's
-- next head is reduced while rmsnorm_bf is still reading the head just picked up; only the
-- chain's own copy of the result keeps the norm's input stable.  MEASURED (Task 8b review):
-- with the latch bypassed, 1850 of 3072 y are wrong; with it, all 3072 are equal.  The
-- RESULT_LATCH generic is passed through so the teeth run is -gRESULT_LATCH=false.
-- This file pins generics and nothing else.
library ieee;
use ieee.std_logic_1164.all;

entity tb_gdn_emit_chain_nb3_latch is
  generic( RESULT_LATCH : boolean := true );
end entity;

architecture sim of tb_gdn_emit_chain_nb3_latch is
begin
  u : entity work.tb_gdn_emit_chain_nb3
    generic map ( NBE => 3, NBLK => 1, COL_GAP => 4, SILU_LANES => 8, RMS_LANES => 1,
                  EMIT_PAD => 0, RESULT_LATCH => RESULT_LATCH,
                  ELASTIC => true, Z_DELAY => 1500 );
end architecture;
