-- sim/tb_llama_top_bwide.vhd -- 2026-12-02, plan 2026-12-02-jc-n1-levers Task 3.
--
-- sim/tb_llama_top_bsplit.vhd with B_GRP_WIDE: subsystem B's adapter (rtl/gdn_bsplit.vhd) on
-- the region file's group ports -- q/k/v paired with z, beta with alpha, y drained a group a
-- cycle.  Its pinned landmarks are tb_llama_top_bsplit's, UNCHANGED: the lever moves cycles,
-- never a number (the step-trace hash covers every B completion's writes and exponent).
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_bwide is
end entity;

architecture tb of tb_llama_top_bwide is
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS        => 4,
      ATTN_INT      => 4,
      NRUNS         => 1,
      NTOK          => 3,
      C_REAL        => true,
      ATTN_HD       => 16,
      NORM_REAL     => true,
      NORM_ANCHOR   => false,
      W_IMAGE       => "llama_top_w_b4_pool.hex",
      MAXPOS        => 8,
      B_STATE_AXI   => true,
      B_SRC_REAL    => true,
      B_CONST_HBM   => true,
      B_CONST_IMAGE => "llama_top_const_b4.hex",
      NORM_W_IMAGE  => "llama_top_nw_b4_ramp.hex",
      NORM_HBM      => true,
      B_NWIDE       => true,
      B_RECUR_LANES => 4,
      B_NB_ENG      => 2,
      B_CLK_SPLIT   => true,
      B_GRP_WIDE    => true,
      ACLK_HALF     => 0.139 ns,
      BCLK_HALF     => 0.278 ns,
      EXP_X0        => 10278,
      EXP_XSUM      => 68620,
      EXP_XALL      => 18522,
      EXP_STEPH     => 61131);
end architecture;
