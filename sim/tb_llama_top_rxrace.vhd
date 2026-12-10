-- sim/tb_llama_top_rxrace.vhd
-- TP RX-BUFFER ORDERING UNDER AN ASYNCHRONOUS LANDING (2026-12-05, tp1-ledger: the bench
-- that kills P5_no_rx_barrier and P6_free_at_accept, which survive sim/tb_llama_top_tp.vhd).
--
-- tb_llama_top_tp's row exactly (same shape, same committed TP table, same in-bench checks),
-- with llama_top's two SIMULATION-ONLY race stimuli on, which model phase 3, where tp_link
-- lands the peer's partial asynchronously instead of a local A job writing it in program
-- order:
--   * TP_SIM_RX_LAG => 1500: every RX buffer write lands, and the slot becomes VALID with its
--     exponent, 1,500 cycles after the RX job made it.  The VEC_RES3 that consumes the slot
--     is then ISSUED before its operand has landed, so its start must be HELD by the slot's
--     VALID (the P5 guard).  The DUT reports the held cycles at every accept; sim/run_tp1_rows.sh
--     --race requires at least one held > 0, or the stimulus raced nothing.
--   * TP_SIM_REFILL => true: after every VEC_RES3 accept a writer that honours the slot's
--     credit (it waits for NOT VALID, as phase 3's link must before landing the next partial
--     into that slot) inverts every group of the slot.  With the slot freed at VEC_RES3's done
--     this lands after the last read and changes nothing; freed at the accept (P6) it lands
--     while the unit still reads the slot.  The DUT reports "VEC_RES3 running" at each refill
--     start; --race requires '0' on every one in the real design.
-- THE VALUE CHECK is the same as tb_llama_top_tp's: `bash sim/run_tp1_rows.sh --race` reruns
-- this row with TP_CAPTURE and ref/seq_vec_res3_vec.c recomputes every add from the operands
-- the design saw (y1 from the RX observation, which these stimuli do not delay or change).
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_rxrace is
  generic(
    TP_CAPTURE : string := "";
    -- x direct (docs/2026-12-09_xdirect.md): sim/tb_llama_top_xd_rxrace.vhd sets both
    XTAP       : boolean := false;
    DTBL       : string  := "llama_top_dtbl_tp_b4a2h64.hex");
end entity;

architecture tb of tb_llama_top_rxrace is
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS        => 4,
      ATTN_INT      => 2,
      NRUNS         => 2,
      NTOK          => 2,
      C_REAL        => true,
      ATTN_HD       => 64,
      KV_BLOCK      => 16,
      N_ROT         => 16,
      MAXPOS        => 8,
      KV_AXI        => true,
      KV_K_BASE_G   => 16,
      KV_V_BASE_G   => 8192,
      KV_NB_G       => 16384,
      DTBL_FILE     => DTBL,
      A_X_TAP       => XTAP,
      TP_RES3       => true,
      TP_EMU        => true,
      TP_MIN_RES3   => 16,
      TP_CAPTURE    => TP_CAPTURE,
      TP_SIM_RX_LAG => 1500,
      TP_SIM_REFILL => true);
end architecture;
