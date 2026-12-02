-- sim/tb_llama_top_normw_jc0.vhd -- 2026-12-02, plan 2026-12-02-jc-norm-wide Task 4.
--
-- The JC levers card's group-port clients together: the norm gain from HBM (NORM_HBM), the
-- SwiGLU on the group ports at eight lanes (SWG_WIDE, SWG_LANES 8) and A's wide drain
-- (A_DRAIN_WIDE), with the norm's wide face (NORM_WIDE) OFF.  Four group-port clients share
-- wgmux/rgmux here, which is the composition the card builds.
-- This row is the CONTROL: NORM_WIDE false.  Its landmarks were MEASURED from this row (an unpinned run) and
-- are the ones tb_llama_top_normw_jc must reproduce with NORM_WIDE true.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_normw_jc0 is
end entity;

architecture tb of tb_llama_top_normw_jc0 is
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS       => 4,
      ATTN_INT     => 4,
      NRUNS        => 2,
      C_REAL       => true,
      ATTN_HD      => 16,
      NORM_REAL    => true,
      NORM_ANCHOR  => false,
      W_IMAGE      => "llama_top_w_b4_pool.hex",
      NORM_W_IMAGE => "llama_top_nw_b4_mean.hex",
      NORM_HBM     => true,
      NORM_WIDE    => false,
      NORM_LANES   => 4,
      SWG_REAL     => true,
      SWG_LANES    => 8,
      SWG_WIDE     => true,
      A_DRAIN_WIDE => true,
      -- MEASURED 2026-12-02 from tb_llama_top_normw_jc0 (NORM_WIDE false), unpinned run,
      -- tree ad0d0f46 + the Task 3/4 benches: "P14 landmarks measured".
      EXP_X0       => -32675,
      EXP_XSUM     => 91472,
      EXP_XALL     => 91472,
      EXP_STEPH    => 47801);
end architecture;
