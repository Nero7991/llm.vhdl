-- sim/tb_seq_desc_fetch_bg_abort.vhd -- sim/tb_seq_desc_fetch.vhd with unit B's background held
-- after each B job (BG_TAIL => 3000, ABORT_AT => 0, FAULT_AFTER_B => true, TOKENS 1: the bench times its abort from steps_done, which still holds the previous token's count on the cycle after `go`): a host abort one step after the first B job drains
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 3; addendum section 4.)
library ieee; use ieee.std_logic_1164.all;

entity tb_seq_desc_fetch_bg_abort is
end entity;

architecture tb of tb_seq_desc_fetch_bg_abort is
begin
  u : entity work.tb_seq_desc_fetch generic map(BG_TAIL => 3000, ABORT_AT => 0, FAULT_AFTER_B => true,
                                                TOKENS => 1);
end architecture;
