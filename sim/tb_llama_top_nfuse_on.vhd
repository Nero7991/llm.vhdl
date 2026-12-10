-- sim/tb_llama_top_nfuse_on.vhd -- 2026-12-09, docs/2026-12-09_norm-fuse.md.
--
-- THE NORM FUSE LEVER'S TOP-LEVEL ON ARM: sim/tb_llama_top_nfuse_off.vhd with NORM_FUSE on,
-- against the SAME RX_REF (the OFF arm's R_X and token ids), so the row passing is the
-- statement that the lever moves cycles and no value.  llama_top refuses any norm op that did
-- not take the load-time sum, so this row cannot pass on the fallback path.
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_nfuse_on is
end entity;

architecture tb of tb_llama_top_nfuse_on is
begin
  u : entity work.tb_llama_top_nfuse_off
    generic map(NFUSE => true);
end architecture;
