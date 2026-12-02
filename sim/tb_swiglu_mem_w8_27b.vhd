-- sim/tb_swiglu_mem_w8_27b.vhd -- 2026-12-01.  SWGW (spec 2026-12-01-jc-swiglu-wide-design).
--
-- sim/tb_swiglu_mem_w8_9b.vhd AT THE 27B SHAPE: N = 17408 = Qwen3.8-27B's
-- FFN width, LANES 8, WIDE FACE.  This is the swiglu_mem instance the Jungle
-- Cat card elaborates under JC_SWG_LEVERS=1 (SWG_WIDE => true, SWG_LANES =>
-- 8), and the one the cycle claim is made about: MEASURED 2026-12-01,
-- SWGFAST_CYCLES 4373 = 2*NB + 21 at NB = 2176, checks=696341 bad=0 live=19.
--
-- N = 17408 is not a power of two (17 * 1024), unlike every earlier row's N:
-- the bank depth 2176 leaves most of the 2**12-word bank address space
-- unused, so a bank-offset or last-beat fault that a power-of-two N would
-- hide by wrapping is exposed here.
--
-- It is a SLOW row: about 1,280 s quiet on the workstation (and the 9B row
-- took 878 s under load), so it has its own `tb_timeout` entry in
-- sim/regress.sh.  NWILD => 2 for the reason sim/tb_swiglu_mem_9b.vhd gives.
-- Every value check is the bench's own: the DUT against swiglu -> vec_mem ->
-- bfp_pack.  No vector files.
library ieee; use ieee.std_logic_1164.all;

entity tb_swiglu_mem_w8_27b is
end entity;

architecture tb of tb_swiglu_mem_w8_27b is
begin
  u : entity work.tb_swiglu_mem
    generic map(N => 17408, LANES => 8, WIDE_IO => true, NWILD => 2);
end architecture;
