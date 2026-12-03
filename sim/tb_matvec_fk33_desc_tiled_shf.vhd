-- sim/tb_matvec_fk33_desc_tiled_shf.vhd -- sim/tb_matvec_fk33_desc_tiled.vhd with the
-- descriptor shape check's bit-serial search (matvec_int4_desc_axi SHAPE_FAST, plan
-- docs/superpowers/plans/2026-12-02-jc-n1-levers.md Task 10) on both DUTs: the card geometry
-- and the GRP = 2 arm the shape sweep drives.  The same 22 cases, the same refusal codes, the
-- same element-exact comparison with ref/matvec_int4.c; S_SHAPE's dwell is checked by the
-- DUT's own SHAPE_CYC assertion.  A thin wrapper: regress keys a row by name.
entity tb_matvec_fk33_desc_tiled_shf is
end entity;

architecture sim of tb_matvec_fk33_desc_tiled_shf is
begin
  b : entity work.tb_matvec_fk33_desc
    generic map(TRACE => "mv_fk33_tr.txt", DUAL => true, TILED => true, SPLIT => true,
                SHF => true);
end architecture;
