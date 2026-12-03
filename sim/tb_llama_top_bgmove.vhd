-- sim/tb_llama_top_bgmove.vhd -- 2026-12-02, plan 2026-12-02-jc-n2-b-movers Task 7.
--
-- tb_llama_top_bsplit with B_BG_MOVE ON: unit B's save and the next layer's load behind the
-- sequencer.  Pinned to tb_llama_top_bsplit's landmarks UNCHANGED (the lever moves no number).
-- 3 GDN layers + 1 attention per token, NTOK 3: token 0 cold (nothing seen yet), tokens 1 and 2
-- hit on layers 1 and 2, so FOUR B jobs must beat their token-0 ordinal by BG_SHED_MIN.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_bgmove is
end entity;

architecture tb of tb_llama_top_bgmove is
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
      B_BG_MOVE     => true,
      BG_EXP_FAST   => 4,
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
