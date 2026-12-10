-- sim/tb_llama_top_xd_n2.vhd -- 2026-12-09, docs/2026-12-09_xdirect.md.
--
-- x DIRECT ON in the N2 card's configuration: sim/tb_llama_top_n2_jc.vhd's generics exactly,
-- plus A_X_TAP and the PP table generated with --x-keep --x-tap norm_swg
-- (sim/llama_top_dtbl_pp_xd_b4a4.hex; the levers-off table of this shape is the one
-- sim/tb_llama_top_dtbl.vhd proves equal to build_table word for word).  Pinned to the SAME
-- landmarks as the OFF row.  Every producer here writes through the group port (wide norm and
-- SwiGLU), which `ga_real` cannot mirror: every tap breaks and every consumer copies.  This
-- row is the fallback's bit-exactness, not a saving; the card's group tap is sim/tb_a_io_xtap.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_xd_n2 is
  generic(
    -- the table (a measurement run may point it at a --x-tap all table)
    DTBL : string := "llama_top_dtbl_pp_xd_b4a4.hex");
end entity;

architecture tb of tb_llama_top_xd_n2 is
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
      B_GRP_WIDE    => true,
      C_GRP_WIDE    => true,
      ACLK_HALF     => 0.139 ns,
      BCLK_HALF     => 0.278 ns,
      B_BG_MOVE     => true,
      BG_EXP_FAST   => 4,
      -- DERIVED (plan Task 7): the LOAD a hit no longer waits for, at one beat per aclk
      -- cycle: 388 beats (mantissas 256, exponents 4, conv 48, constants 80) x 0.278 ns (aclk)
      -- / 1 ns (clk) = 107.9 core cycles.  Only the load: under the lever the token-0 job this
      -- is compared with has no save in its window either (gdn_bsplit's bgacct refuses one).
      BG_SHED_MIN   => 107,
      -- MEASURED 2026-12-02 from tb_llama_top_n1_jc0 (N1 off), tree n1 + the Task 3-8 RTL:
      -- "P14 landmarks measured -- EXP_X0 => 9948, EXP_XSUM => 83169, EXP_XALL => 48981,
      -- EXP_STEPH => 71249".
      DTBL_FILE     => DTBL,
      A_X_TAP       => true,
      EXP_X0        => 9948,
      EXP_XSUM      => 83169,
      EXP_XALL      => 48981,
      EXP_STEPH     => 71249);
end architecture;
