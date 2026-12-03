-- sim/tb_seq_desc_fetch_bg_hang.vhd -- sim/tb_seq_desc_fetch.vhd with unit B's background held
-- after each B job (BG_TAIL => 7000, HANG_AT => 0, FAULT_AFTER_B => true; the hang row's DONE_STYLE 1, JOB_LAT 5, TOKENS 1 as run_seq_desc_fetch.sh): a watchdog (S_ABORT) one step after the first B job drains
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 3; addendum section 4.)
library ieee; use ieee.std_logic_1164.all;

entity tb_seq_desc_fetch_bg_hang is
end entity;

architecture tb of tb_seq_desc_fetch_bg_hang is
begin
  u : entity work.tb_seq_desc_fetch generic map(BG_TAIL => 7000, HANG_AT => 0, FAULT_AFTER_B => true,
                                                DONE_STYLE => 1, JOB_LAT => 5, TOKENS => 1);
end architecture;
