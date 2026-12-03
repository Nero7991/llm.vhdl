-- sim/tb_seq_desc_fetch_bg_err.vhd -- sim/tb_seq_desc_fetch.vhd with unit B's background held
-- after each B job (BG_TAIL => 4500, BG_ERR_AT => 0): the background's own error: ERR_BG (9) at the drain
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 3; addendum section 4.)
library ieee; use ieee.std_logic_1164.all;

entity tb_seq_desc_fetch_bg_err is
end entity;

architecture tb of tb_seq_desc_fetch_bg_err is
begin
  u : entity work.tb_seq_desc_fetch generic map(BG_TAIL => 4500, BG_ERR_AT => 0);
end architecture;
