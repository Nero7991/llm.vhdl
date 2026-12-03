-- sim/tb_gdn_job_seq_bg_err.vhd -- sim/tb_gdn_job_seq_bg.vhd with ERR_PF => 6: a store error on load 6 (the first prefetch of token 1); no run may see that buffer
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 1).
library ieee; use ieee.std_logic_1164.all;

entity tb_gdn_job_seq_bg_err is
end entity;

architecture tb of tb_gdn_job_seq_bg_err is
begin
  u : entity work.tb_gdn_job_seq_bg generic map(ERR_PF => 6);
end architecture;
