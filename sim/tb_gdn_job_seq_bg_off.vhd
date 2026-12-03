-- sim/tb_gdn_job_seq_bg_off.vhd -- sim/tb_gdn_job_seq_bg.vhd with BGM => false: the same schedule without BG (the control: a load and a save in every job)
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 1).
library ieee; use ieee.std_logic_1164.all;

entity tb_gdn_job_seq_bg_off is
end entity;

architecture tb of tb_gdn_job_seq_bg_off is
begin
  u : entity work.tb_gdn_job_seq_bg generic map(BGM => false);
end architecture;
