-- sim/tb_llama_top_normwide_lat.vhd -- 2026-12-02, plan 2026-12-02-jc-norm-wide Task 4.
--
-- tb_llama_top_normwide with the bst slave at a pipelined 40-cycle read latency, so the
-- wide gain drain runs against bursts it can outrun (its bubble case, spec section 7).
-- The landmarks are sim/tb_llama_top_normhbm.vhd's, UNCHANGED and not re-measured: NORM_WIDE
-- moves the norm's loads, write-back and gain drain onto wide faces and must not move a value.
-- Re-deriving a landmark from the arm under test would be a round trip against itself.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_normwide_lat is
end entity;

architecture tb of tb_llama_top_normwide_lat is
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
      NORM_WIDE    => true,
      NORM_LANES   => 8,
      BST_RD_LAT   => 40,
      EXP_X0       => -16350,
      EXP_XSUM     => 90889,
      EXP_XALL     => 90889,
      EXP_STEPH    => 18618);
end architecture;
