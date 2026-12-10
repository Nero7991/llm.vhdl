-- sim/tb_rmsnorm_bf_mem_vec_fuse_n4.vhd -- 2026-12-09, docs/2026-12-09_norm-fuse.md.
--
-- rmsnorm_bf_mem with FUSE_SSQ on the NARROW face (one word per write, LANES 4, N = 5120):
-- the narrow arm of the load-time sum (word in lane 0, zeros elsewhere).  Bit-exact against
-- ref/rmsnorm_bf_vec_n5120.c and the real-valued oracle; case 3 writes element 0 twice and
-- must fall back to pass 1.  EXP_DONE 2615, MEASURED 2026-12-09: the unfused LANES 4
-- latency 3897 - (NB + 2) = 3897 - 1282 (see tb_rmsnorm_bf_mem_vec_fuse_l8).  The duplicate-
-- write case measures 3898.
library ieee; use ieee.std_logic_1164.all;

entity tb_rmsnorm_bf_mem_vec_fuse_n4 is
end entity;

architecture tb of tb_rmsnorm_bf_mem_vec_fuse_n4 is
begin
  u : entity work.tb_rmsnorm_bf_mem_vec
    generic map(N => 5120, LANES => 4, VECS => "rmsnorm_bf_vec_n5120.txt",
                FUSE_SSQ => true, FUSE_DUP_CASE => 3, EXP_DONE => 2615);
end architecture;
