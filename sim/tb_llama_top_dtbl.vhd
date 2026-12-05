-- sim/tb_llama_top_dtbl.vhd
-- THE TABLE CONTROL FOR THE TP PHASE 1 ROWS (2026-12-03, plan
-- docs/superpowers/plans/2026-12-03-jc-tp-phase1.md Task 10).
--
-- `sim/tb_llama_top_tp.vhd` runs a descriptor table written by
-- `tools/gen_layer_program.py --tp-emu` and loaded from a file (DTBL_FILE), with the plan P1
-- checks issues against DECODED from that table.  This row proves that path is sound on a
-- table whose answer is already pinned: it is tb_llama_top_real's generic set, the same
-- landmarks, with the table loaded from `sim/llama_top_dtbl_pp_b4a4.hex` (the generator's
-- LEVERS-OFF table for this shape, `--shape sim --blocks 4 --attn-int 4 --attn-hd 16 --token
-- --stamp sched`) and DTBL_CHECK_PLAN on: the file must equal `build_table` word for word,
-- its decoded plan must equal `build_plan` in every field (release masks included), and the
-- run must reproduce tb_llama_top_real's four landmarks.  A loader, decoder or generator
-- drift fails here, before the TP row can read as a TP result.
--
-- `tools/test_tp_program.py` regenerates both committed tables and requires them
-- byte-identical, so the committed files cannot drift from the generator.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_dtbl is
end entity;

architecture tb of tb_llama_top_dtbl is
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS      => 4,
      ATTN_INT    => 4,
      NRUNS       => 2,
      C_REAL      => true,
      ATTN_HD     => 16,
      NORM_REAL   => true,
      NORM_ANCHOR => false,
      W_IMAGE     => "llama_top_w_b4_pool.hex",
      EXP_X0      => -16364,
      EXP_XSUM    => 91622,
      EXP_XALL    => 91622,
      EXP_STEPH   => 17333,
      DTBL_FILE       => "llama_top_dtbl_pp_b4a4.hex",
      DTBL_CHECK_PLAN => true);
end architecture;
