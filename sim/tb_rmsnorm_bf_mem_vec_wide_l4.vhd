-- sim/tb_rmsnorm_bf_mem_vec_wide_l4.vhd -- 2026-12-02, plan 2026-12-02-jc-norm-wide Task 2.
--
-- rmsnorm_bf_mem's WIDE_IO face at N = 5120, LANES 4: x and w loaded 4 elements per beat
-- through x_g*/w_g*, the result read back through o_gdata, every element checked bit-exact
-- against ref/rmsnorm_bf_vec_n5120.c and the real-valued oracle (sim/tb_rmsnorm_bf_mem_vec.vhd).
-- EXP_DONE pins the narrow unit's MEASURED done latency (3897 cycles, spike 2026-12-02): the wide
-- face moves the loads, never the unit, so the latency must not move.
library ieee; use ieee.std_logic_1164.all;

entity tb_rmsnorm_bf_mem_vec_wide_l4 is
end entity;

architecture tb of tb_rmsnorm_bf_mem_vec_wide_l4 is
begin
  u : entity work.tb_rmsnorm_bf_mem_vec
    generic map(N => 5120, LANES => 4, VECS => "rmsnorm_bf_vec_n5120.txt",
                WIDE_IO => true, EXP_DONE => 3897);
end architecture;
