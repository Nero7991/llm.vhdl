-- sim/tb_seq_desc_fetch_bg.vhd -- sim/tb_seq_desc_fetch.vhd with unit B's background held
-- after each B job (BG_TAIL => 4500): END_TOKEN, no fault: the token is released only once the background ends
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 3; addendum section 4.)
library ieee; use ieee.std_logic_1164.all;

entity tb_seq_desc_fetch_bg is
end entity;

architecture tb of tb_seq_desc_fetch_bg is
begin
  u : entity work.tb_seq_desc_fetch generic map(BG_TAIL => 4500);
end architecture;
