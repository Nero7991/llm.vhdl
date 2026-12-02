-- sim/tb_llama_top_normhbm_lat.vhd -- 2026-12-02, plan 2026-12-02-jc-norm-wide Task 3.
--
-- sim/tb_llama_top_normhbm.vhd with the bench's `bst_*` slave at a PIPELINED 40-cycle read
-- latency (BST_RD_LAT).  Same four landmarks: a latency moves cycles, never values.  It is the
-- control for the NORM_WIDE `_lat` rows (the narrow norm under the same slave) and the teeth
-- for BST_RD_LAT itself (the probe-free cycle count must move; see the plan's Task 3 record).
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_normhbm_lat is
end entity;

architecture tb of tb_llama_top_normhbm_lat is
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
      BST_RD_LAT   => 40,
      EXP_X0       => -16350,
      EXP_XSUM     => 90889,
      EXP_XALL     => 90889,
      EXP_STEPH    => 18618);
end architecture;
