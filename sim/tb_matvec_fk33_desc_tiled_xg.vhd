-- sim/tb_matvec_fk33_desc_tiled_xg.vhd -- sim/tb_matvec_fk33_desc_tiled.vhd with x loaded
-- through the descriptor plane's GROUP port (matvec_int4_desc_axi A_X_WIDE, plan
-- docs/superpowers/plans/2026-11-17-a-job-overhead.md F3): 8 elements a write, the last
-- group lane-masked, idle gaps between groups.  The same 22 cases and the same element-
-- exact comparison with ref/matvec_int4.c, so a group write that lands an element in the
-- wrong lane, word or memory fails a case.  A thin wrapper: regress keys a row by name.
entity tb_matvec_fk33_desc_tiled_xg is
end entity;

architecture sim of tb_matvec_fk33_desc_tiled_xg is
begin
  b : entity work.tb_matvec_fk33_desc
    generic map(TRACE => "mv_fk33_tr.txt", DUAL => true, TILED => true, SPLIT => true,
                XG => true);
end architecture;
