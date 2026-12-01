-- sim/tb_llama_top_bsplit_rst.vhd
-- B ON THREE CLOCKS (B_CLK_SPLIT, rtl/gdn_bsplit.vhd), plan 2026-11-23-b-lanes-nwide Task 15.
-- tb_llama_top_bsplit's clocks, TWO runs, the second preceded by a ONE-cycle clk_core reset
-- (RST_PULSE_AT 1) with B idle: shorter than gdn_bsplit's bclk and aclk synchronisers'
-- delay, the case their stretched resets exist for (Review Focus 5).  Run 1 must
-- reproduce run 0 (the bench's P2) and run 0 the landmarks.
--
-- sim/tb_llama_top_bconst_normhbm.vhd's generics (B's state tiered, real inputs, the model's
-- constants from HBM, the norm gain fetch sharing bst_*, NTOK 3), plus B_NWIDE and 2 engines
-- (R19: the bench's KH 2, VH 4).  B_RECUR_LANES stays 4: at this shape (DIM 32) 16 lanes are
-- refused by gdn_recur_pipe (SLOTS 16 below the 22 columns in flight, MEASURED).  Its four
-- pinned landmarks are VALUES and must hold BIT FOR BIT: the split moves no number.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_bsplit_rst is
  -- A generic of the WRAPPER so a mutation table can move it from the command line
  -- (sim/mutants/b_bsplit_top_rst_attr.json runs -gRST_PULSE_AT=0).  The row is 1.
  generic(RST_PULSE_AT : natural := 1);
end entity;

architecture tb of tb_llama_top_bsplit_rst is
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS        => 4,
      ATTN_INT      => 4,
      NRUNS         => 2,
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
      RST_PULSE_AT  => RST_PULSE_AT,
      EXP_X0        => 10278,
      EXP_XSUM      => 68620,
      EXP_XALL      => 18522,
      EXP_STEPH     => 61131);
end architecture;
