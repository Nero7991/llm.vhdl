-- sim/tb_llama_top_nfuse_off.vhd -- 2026-12-09, docs/2026-12-09_norm-fuse.md.
--
-- THE NORM FUSE LEVER'S TOP-LEVEL CONTROL ARM (NORM_FUSE false) and the parameterised core of
-- its ON arm (sim/tb_llama_top_nfuse_on.vhd sets NFUSE).  tb_llama_top_tp's TP phase 1 row
-- exactly (the half shape, hidden 64, BLOCKS 4 at ATTN_INT 2, ATTN_HD 64, the real
-- attn_kv_axi, TP_RES3 + TP_EMU, the committed TP table and re-keyed weights, SMP_EN, 2 tokens
-- x 2 latency points) with the card's NORM instead of the behavioural stand-in: the real
-- rmsnorm_bf_mem (NORM_REAL), its gain read from HBM (NORM_HBM, the 9-row ramp image), on the
-- group ports at eight lanes (NORM_WIDE, NORM_LANES 8), as the JC card builds it.  So every
-- one of the 9 norms per token follows the residual add it would follow on the card, and 8 of
-- them follow a VEC_RES3.
--
-- THE ORACLE.  RX_REF `sim/llama_top_nfuse_rxref_b4a2h64.txt` is run 0's R_X after every token
-- and the token id (RX_DUMP of THIS row, NORM_FUSE false, on the tree before the lever's RTL
-- was exercised: the levers-off path is today's RTL), element for element.  The ON arm checks
-- the same file, so ON == OFF is a bench verdict, not a diff someone has to remember to run.
-- STIM_FATAL false: with the real norm this stimulus discards residual operands (24 exponent gaps
-- over 14) and writes KV records equal to the previous position's (16, P12b), MEASURED 2026-12-09
-- on the levers-off tree, in both arms alike; the verdict here is the RX_REF equality, so they
-- are counted (RESGAP_COUNTED, P12B_COUNTED) and not failed.  The PP card rows
-- (sim/tb_llama_top_nfuse_n2_on.vhd) carry every property at full strength.
-- The NORM_FUSE arm also refuses any norm op that did not take the load-time sum (llama_top's
-- NORMFUSE_OP check), so an ON arm that silently fell back to pass 1 cannot pass as ON.
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_nfuse_off is
  generic(
    NFUSE   : boolean := false;
    RX_REF  : string  := "llama_top_nfuse_rxref_b4a2h64.txt";
    RX_DUMP : string  := "";
    WKEY    : string  := "llama_top_wkey_tp_b4a2h64.txt";
    -- x direct (docs/2026-12-09_xdirect.md): sim/tb_llama_top_xd_nfuse.vhd sets both
    XTAP    : boolean := false;
    DTBL    : string  := "llama_top_dtbl_tp_b4a2h64.hex");
end entity;

architecture tb of tb_llama_top_nfuse_off is
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS       => 4,
      ATTN_INT     => 2,
      NRUNS        => 2,
      NTOK         => 2,
      C_REAL       => true,
      ATTN_HD      => 64,
      KV_BLOCK     => 16,
      N_ROT        => 16,
      MAXPOS       => 8,
      KV_AXI       => true,
      KV_K_BASE_G  => 16,
      KV_V_BASE_G  => 8192,
      KV_NB_G      => 16384,
      DTBL_FILE    => DTBL,
      A_X_TAP      => XTAP,
      TP_RES3      => true,
      TP_EMU       => true,
      TP_MIN_RES3  => 16,
      SMP_EN       => true,
      WKEY_FILE    => WKEY,
      NORM_REAL    => true,
      NORM_ANCHOR  => false,
      NORM_W_IMAGE => "llama_top_nw_b4_ramp.hex",
      NORM_HBM     => true,
      NORM_WIDE    => true,
      NORM_LANES   => 8,
      NORM_FUSE    => NFUSE,
      STIM_FATAL   => false,
      RX_REF       => RX_REF,
      RX_DUMP      => RX_DUMP);
end architecture;
