-- sim/tb_rmsnorm_bf_mem_vec_fuse_l8.vhd -- 2026-12-09, docs/2026-12-09_norm-fuse.md.
--
-- rmsnorm_bf_mem with FUSE_SSQ on the card's face (WIDE_IO, N = 5120, LANES 8): the sum of
-- squares is taken as x is written and pass 1 is skipped.  Every element and o_exp is checked
-- bit-exact against ref/rmsnorm_bf_vec_n5120.c and the real-valued oracle, exactly as
-- tb_rmsnorm_bf_mem_vec_wide_l8 (the unfused row) checks them, so the two rows passing is the
-- unit-level ON == OFF statement.  Case 3 writes its first x beat twice: the unit must fall
-- back to pass 1 (fuse_miss) and still be bit-exact.
-- EXP_DONE 1336, MEASURED 2026-12-09 (first run; the pre-run derivation said 1337 and was one
-- off): the unfused row's 1978 - 642.  Pass 1 (S_ACC) is NB + 3 = 643 states and S_FWAIT is
-- one here (the bench starts two edges after the last write, so the sum has drained), so
-- the saving is NB + 2.  The duplicate-write case measures 1979: the fallback pays S_FWAIT.
library ieee; use ieee.std_logic_1164.all;

entity tb_rmsnorm_bf_mem_vec_fuse_l8 is
end entity;

architecture tb of tb_rmsnorm_bf_mem_vec_fuse_l8 is
begin
  u : entity work.tb_rmsnorm_bf_mem_vec
    generic map(N => 5120, LANES => 8, VECS => "rmsnorm_bf_vec_n5120.txt",
                WIDE_IO => true, FUSE_SSQ => true, FUSE_DUP_CASE => 3,
                EXP_DONE => 1336);
end architecture;
