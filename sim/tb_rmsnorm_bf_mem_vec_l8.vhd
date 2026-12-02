-- sim/tb_rmsnorm_bf_mem_vec_l8.vhd -- 2026-12-02, plan 2026-12-02-jc-norm-wide Task 1.
--
-- rmsnorm_bf_mem at the Qwen3.8-27B hidden size, N = 5120, at LANES 8: the unit width the JC
-- card's NORM_WIDE lever binds (spec 2026-12-02-jc-norm-wide-design section 5).  The bench is
-- sim/tb_rmsnorm_bf_mem_vec.vhd unchanged: bit-exact against ref/rmsnorm_bf_vec_n5120.c, plus
-- the real-valued oracle.  The VECS literal is here on purpose: sim/regress.sh stages vector
-- files from literals in the bench source, and a wrapper without it cannot open the file
-- (MEASURED in the spike).
--
-- MEASURED 2026-12-02 in the spike: done latency 1,978 cycles (3N/8 + 58; LANES 4 is 3,897),
-- PASS, 204,840 checks, 88 s through regress.sh.
library ieee; use ieee.std_logic_1164.all;

entity tb_rmsnorm_bf_mem_vec_l8 is
end entity;

architecture tb of tb_rmsnorm_bf_mem_vec_l8 is
begin
  u : entity work.tb_rmsnorm_bf_mem_vec
    generic map(N => 5120, LANES => 8, VECS => "rmsnorm_bf_vec_n5120.txt", EXP_DONE => 1978);
end architecture;
