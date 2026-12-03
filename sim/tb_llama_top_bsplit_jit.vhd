-- sim/tb_llama_top_bsplit_jit.vhd -- 2026-12-02, plan 2026-12-02-jc-n2-b-movers Task 7.
--
-- tb_llama_top_bsplit (B_BG_MOVE OFF) under tb_llama_top_bgmove_jit's latency and jitter: the
-- control.  The jitter moves no value (same landmarks), and with the lever off NO B job sheds
-- the store traffic (BG_EXP_FAST 0), so the four fast jobs of the lever's rows are the lever's.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_bsplit_jit is
end entity;

architecture tb of tb_llama_top_bsplit_jit is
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
      ACLK_HALF     => 0.139 ns,
      BCLK_HALF     => 0.278 ns,
      BST_RD_LAT    => 40,
      BST_JIT       => 24,
      BG_EXP_FAST   => 0,
      -- DERIVED (plan Task 7): the LOAD a hit no longer waits for, at one beat per aclk
      -- cycle: 388 beats (mantissas 256, exponents 4, conv 48, constants 80) x 0.278 ns (aclk)
      -- / 1 ns (clk) = 107.9 core cycles.  Only the load: under the lever the token-0 job this
      -- is compared with has no save in its window either (gdn_bsplit's bgacct refuses one).
      BG_SHED_MIN   => 107,
      EXP_X0        => 10278,
      EXP_XSUM      => 68620,
      EXP_XALL      => 18522,
      EXP_STEPH     => 61131);
end architecture;
