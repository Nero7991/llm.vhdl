-- sim/tb_llama_top_nfuse_pair_off.vhd -- 2026-12-09, docs/2026-12-09_norm-fuse.md.
--
-- TP phase 3 on two integration tops (sim/tb_llama_top_pair3.vhd, faults on, the gate row's
-- link) with the card's norm on both dies (CARD_NORM) and NORM_FUSE OFF.  Both dies' R_X
-- after every token and the token id must equal sim/llama_top_nfuse_rxref_b4a2h64.txt, which
-- is phase 1 (sim/tb_llama_top_nfuse_off.vhd) with the same norm and NORM_FUSE off: the two
-- dies equal each other, phase 1, and the unfused path.
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_nfuse_pair_off is
end entity;

architecture tb of tb_llama_top_nfuse_pair_off is
begin
  u : entity work.tb_llama_top_pair3
    generic map(CARD_NORM => true, NFUSE => false);
end architecture;
