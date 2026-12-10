-- sim/tb_llama_top_xd_tp.vhd -- 2026-12-09, docs/2026-12-09_xdirect.md.
--
-- x DIRECT ON: sim/tb_llama_top_tp.vhd (the TP phase 1 row: half shape, TP_EMU, 2 runs x 2
-- tokens) with llama_top's A_X_TAP and the table generated with --x-keep --x-tap norm_swg
-- (sim/llama_top_dtbl_tp_xd_b4a2h64.hex: the same 103 steps, FLG_X_TAP on the 17 norms and
-- SwiGLUs whose output is the next A job's x, FLG_X_KEEP on 53 A jobs), against the SAME
-- RX_REF as the OFF row (run 0's R_X and token id after every token, element for element).
-- So the row passing is the statement that the lever moves cycles and no value.  The bench's
-- TOKCYC lines are the cycle measurement.
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_xd_tp is
end entity;

architecture tb of tb_llama_top_xd_tp is
begin
  u : entity work.tb_llama_top_tp
    generic map(XTAP => true, DTBL => "llama_top_dtbl_tp_xd_b4a2h64.hex");
end architecture;
