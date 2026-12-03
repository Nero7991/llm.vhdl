-- sim/tb_gdn_job_seq_bg_wrong.vhd -- sim/tb_gdn_job_seq_bg.vhd with WRONG => true: the order 0,2,1,3 (misses or skipped prefetches; values right)
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 1).
library ieee; use ieee.std_logic_1164.all;

entity tb_gdn_job_seq_bg_wrong is
end entity;

architecture tb of tb_gdn_job_seq_bg_wrong is
begin
  u : entity work.tb_gdn_job_seq_bg generic map(WRONG => true);
end architecture;
