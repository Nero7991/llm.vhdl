-- sim/tb_llama_top_n1_jc0.vhd -- 2026-12-02, plan 2026-12-02-jc-n1-levers Task 3.
--
-- The JC levers card's composition with B on three clocks: tb_llama_top_bsplit's generics plus
-- the SwiGLU and the norm on the group ports at eight lanes and A's wide drain, with the N1
-- levers (B_GRP_WIDE, C_GRP_WIDE) OFF.  The CONTROL for tb_llama_top_n1_jc: its landmarks are
-- MEASURED here and pinned in both rows.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_n1_jc0 is
end entity;

architecture tb of tb_llama_top_n1_jc0 is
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
      SWG_REAL      => true,
      SWG_LANES     => 8,
      SWG_WIDE      => true,
      NORM_WIDE     => true,
      NORM_LANES    => 8,
      A_DRAIN_WIDE  => true,
      ACLK_HALF     => 0.139 ns,
      BCLK_HALF     => 0.278 ns,
      -- MEASURED 2026-12-02 from tb_llama_top_n1_jc0 (N1 off), tree n1 + the Task 3-8 RTL:
      -- "P14 landmarks measured -- EXP_X0 => 9948, EXP_XSUM => 83169, EXP_XALL => 48981,
      -- EXP_STEPH => 71249".
      EXP_X0        => 9948,
      EXP_XSUM      => 83169,
      EXP_XALL      => 48981,
      EXP_STEPH     => 71249);
end architecture;
