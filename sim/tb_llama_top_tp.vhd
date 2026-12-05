-- sim/tb_llama_top_tp.vhd
-- TP PHASE 1 ON THE INTEGRATION TOP (2026-12-03, plan
-- docs/superpowers/plans/2026-12-03-jc-tp-phase1.md Task 10): the single-die emulation
-- program from the generator, on `rtl/llama_top.vhd` with TP_RES3 and TP_EMU.
--
-- THE SHAPE.  tb_llama_top_seq's scaled shape at ATTN_HD 64 (4 q heads, 2 KV heads, KV_BLOCK
-- 16, the real attn_kv_axi with the bench's AXI KV slave; 2 key / 4 value GDN heads, hidden 64)
-- is THE HALF SHAPE: what one die holds of a model with twice the heads.
-- Every block runs both halves on this die (B and C at ordinal 2*ord + h, half 0's
-- row-parallel partial into R_ER with the TX tap, half 1's into the RX buffer) and closes
-- with VEC_RES3.  BLOCKS 4 at ATTN_INT 2 gives two GDN and two attention blocks, so both
-- mixers' exchanges and both slots run; NTOK 2 runs the second token over the first
-- token's B state and KV for every ordinal.
--
-- WHY NOT ATTN_HD 16 (tb_llama_top_real's).  MEASURED 2026-12-03: with the arithmetic weight
-- image every residual add after the first attention block discards an operand (exponent gaps
-- 23-47 against a 16-bit mantissa, "degenerate residuals" 12 per run) on the PP table too, at
-- ATTN_INT 2 and 4 alike (PP control runs of tb_llama_top at those generics): a stimulus
-- artefact of that shape, not TP.  tb_llama_top_seq's shape has no such add, and its KV is the
-- real AXI path.
--
-- THE TABLE is `sim/llama_top_dtbl_tp_b4a2h64.hex`, `tools/gen_layer_program.py --shape sim
-- --blocks 4 --attn-int 2 --attn-hd 64 --token --stamp sched --tp-emu`, committed and
-- pinned byte-identical to the generator by tools/test_tp_program.py.  The loader and
-- decoder are proven on a levers-off table by sim/tb_llama_top_dtbl.vhd.
--
-- WHAT THIS ROW CHECKS (with the base bench's P1-P5 on the decoded plan):
--   * err_tp stays clear and no lock / descriptor / gate fault fires over 2 tokens x 2
--     latency points (P3, and err_tp folded into the verdict);
--   * at every VEC_RES3 the TX tap's shadow of that slot equals R_ER element for element
--     and in exponent, and exactly one TX job fed it (the phase 3 hook carries what the
--     region file holds);
--   * every residual add's x exponent equals the last R_X's;
--   * at least TP_MIN_RES3 three-operand adds ran in run 0 (16 = 8 per token).
-- THE VALUE CHECK of every add is sim/run_tp1_rows.sh: it reruns this row with TP_CAPTURE
-- and `ref/seq_vec_res3_vec.c --check` recomputes every add from the operands the design
-- saw (y1 from the RX observation, i.e. what half 1's A job produced, not what the RX
-- buffer returned), so a mis-stored, mis-read or mis-aligned third operand is a value
-- mismatch there.  This row alone is not that check.
--
-- NO LANDMARKS ARE PINNED: the arithmetic weight image is per step, so no earlier
-- landmark applies; P14 prints this row's measured values.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_tp is
  generic(
    -- sim/run_tp1_rows.sh sets it; "" (the gate row) captures nothing
    TP_CAPTURE : string := "");
end entity;

architecture tb of tb_llama_top_tp is
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS      => 4,
      ATTN_INT    => 2,
      NRUNS       => 2,
      NTOK        => 2,
      C_REAL      => true,
      ATTN_HD     => 64,
      KV_BLOCK    => 16,
      N_ROT       => 16,
      MAXPOS      => 8,
      KV_AXI      => true,
      -- TP_EMU doubles C's layers, so each KV region is 320 chunks (5,120 B), twice
      -- tb_llama_top_seq's; the V base and the modelled HBM move to keep K and V disjoint
      KV_K_BASE_G => 16,
      KV_V_BASE_G => 8192,
      KV_NB_G     => 16384,
      DTBL_FILE   => "llama_top_dtbl_tp_b4a2h64.hex",
      TP_RES3     => true,
      TP_EMU      => true,
      TP_MIN_RES3 => 16,
      TP_CAPTURE  => TP_CAPTURE);
end architecture;
