-- sim/tb_llama_top_xd_nfuse_pair.vhd -- 2026-12-09, docs/2026-12-09_xdirect.md.
--
-- x DIRECT ON on the pair with the card's norm and the norm fuse:
-- sim/tb_llama_top_nfuse_pair_on.vhd with XTAP.  The wide norm's taps break in `ga_real`
-- (no group x port) and their consumers copy; the SwiGLU taps are mirrored.
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_xd_nfuse_pair is
end entity;

architecture tb of tb_llama_top_xd_nfuse_pair is
begin
  u : entity work.tb_llama_top_pair3
    generic map(CARD_NORM => true, NFUSE => true, XTAP => true);
end architecture;
