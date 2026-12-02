-- sim/tb_embed_gather_reloc.vhd -- gate row: embed_gather reading the 27B-geometry table (K 5120)
-- with its 27 sub-regions RELOCATED through the header's offsets, as tools/emb_gather_place.py
-- places the real table in die A's HBM (plan docs/superpowers/plans/2026-12-02-jc-embedding-in-hbm.md
-- task 6). Vectors: tools/jc/gen_embed_gather_reloc_vec.py. VEC is a generic so the mutant vectors
-- (--mutant offset|swap, written to scratch) run on the same bench with -gVEC=...
entity tb_embed_gather_reloc is
  generic(VEC : string := "embed_gather_reloc_k5120_vec.txt");
end entity;
architecture sim of tb_embed_gather_reloc is
begin
  tc : entity work.embed_gather_reloc_tc
    generic map(N_EMBD => 5120, VEC => VEC, TB_NAME => "tb_embed_gather_reloc");
end architecture;
