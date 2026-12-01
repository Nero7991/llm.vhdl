-- sim/tb_gdn_block_vec_h3c.vhd -- subsystem B's block VALUE ORACLE with one engine, the control (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 9, spec 2.3 and 3.2).
-- sim/tb_gdn_block_vec.vhd at KH 2, VH 6, DIM 128, 16 lanes, 2 tokens, against
-- ref/gdn_block_vec.c's vectors (gdn_block_vec_h6.txt, generated from ref/gdn_block_vec_h6.c).
-- The NB_ENG 3 row (tb_gdn_block_vec_h3) and the NB_ENG 1 row (tb_gdn_block_vec_h3c) read the
-- SAME vector file, so both bit-exact is the statement that three engines give the y, final
-- state and state exponents of one.  STRICT_PRODUCER is on (the default): a refused column
-- fails the row (Review Focus 3).  This file pins generics and nothing else.
library ieee;
use ieee.std_logic_1164.all;

entity tb_gdn_block_vec_h3c is
end entity;

architecture sim of tb_gdn_block_vec_h3c is
begin
  u : entity work.tb_gdn_block_vec
    generic map(KEY_HEADS => 2, VAL_HEADS => 6, DIM => 128, LAYERS => 2, TOKENS => 2,
                RECUR_LANES => 16, NB_ENG => 1, VECFILE => "gdn_block_vec_h6.txt");
end architecture;
