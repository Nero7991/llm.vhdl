-- sim/tb_vres3_swapy.vhd
-- Gate row for VEC_RES3 OPERAND SYMMETRY (TP phase 3 plan
-- docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 5, addendum open item 1):
-- sim/tb_seq_vec_res3.vhd with SWAP_Y = true, i.e. every three-operand vector loaded with y0 and
-- y1 (memories and exponents) exchanged and compared with the UNSWAPPED golden of
-- ref/seq_vec_res3_vec.c.  With the default row (tb_seq_vec_res3, SWAP_Y = false) passing on the
-- same vector file, this row passing means the RTL's output, exponent, shift and saturation are
-- bit-identical under the swap, which phase 3's die 1 (it adds (X, own = half 1, peer = half 0))
-- needs for the bit-for-bit oracle against phase 1.  Named so that no other row's --only
-- substring matches it.  Same configuration as the regress default of the base row.
library ieee; use ieee.std_logic_1164.all;

entity tb_vres3_swapy is
end entity;

architecture sim of tb_vres3_swapy is
begin
  u : entity work.tb_seq_vec_res3
    generic map( SWAP_Y => true, VECS => "seq_vec_res3_vec.txt" );
end architecture;
