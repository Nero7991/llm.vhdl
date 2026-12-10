-- sim/tb_llama_top_xd_pair3.vhd -- 2026-12-09, docs/2026-12-09_xdirect.md.
--
-- x DIRECT ON on the TP phase 3 pair: sim/tb_llama_top_pair3.vhd with XTAP (A_X_TAP on both
-- dies, each die's program generated with --x-keep --x-tap norm_swg), against the same
-- reference (both dies must reproduce phase 1's R_X and token ids).
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_xd_pair3 is
end entity;

architecture tb of tb_llama_top_xd_pair3 is
begin
  u : entity work.tb_llama_top_pair3
    generic map(XTAP => true);
end architecture;
