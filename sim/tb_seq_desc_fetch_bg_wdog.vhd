-- sim/tb_seq_desc_fetch_bg_wdog.vhd -- sim/tb_seq_desc_fetch.vhd with unit B's background held
-- after each B job (BG_TAIL => 20000): a background that outlives the drain's watchdog: ERR_WDOG and released
-- (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 3; addendum section 4.)
library ieee; use ieee.std_logic_1164.all;

entity tb_seq_desc_fetch_bg_wdog is
end entity;

architecture tb of tb_seq_desc_fetch_bg_wdog is
begin
  u : entity work.tb_seq_desc_fetch generic map(BG_TAIL => 20000, BG_EXPECT_WDOG => true);
end architecture;
