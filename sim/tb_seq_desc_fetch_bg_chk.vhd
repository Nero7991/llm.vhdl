-- sim/tb_seq_desc_fetch_bg_chk.vhd -- sim/tb_seq_desc_fetch.vhd with unit B's background held
-- after each B job (BG_TAIL => 3000, CHK_BAD_AT => 0, FAULT_AFTER_B => true): a region-check refusal one step after the first B job (S_CHECK's chk_bad path) drains
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 3; addendum section 4.)
library ieee; use ieee.std_logic_1164.all;

entity tb_seq_desc_fetch_bg_chk is
end entity;

architecture tb of tb_seq_desc_fetch_bg_chk is
begin
  u : entity work.tb_seq_desc_fetch generic map(BG_TAIL => 3000, CHK_BAD_AT => 0, FAULT_AFTER_B => true);
end architecture;
