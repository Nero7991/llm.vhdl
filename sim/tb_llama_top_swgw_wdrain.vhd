-- sim/tb_llama_top_swgw_wdrain.vhd -- 2026-12-01.  SWGW SPIKE (JC 27B).
--
-- THE TWO GROUP-WRITE CLIENTS TOGETHER.  `sim/tb_llama_top_swgw.vhd` puts the
-- SwiGLU adapter on the region file's group ports (SWG_WIDE) and
-- `sim/tb_llama_top_wdrain.vhd` puts unit A's drain on the group WRITE port
-- (A_DRAIN_WIDE).  Each row enables ONE extra client of `wgmux`, so before
-- this file the three-client mux (A drain, SwiGLU write-back, seq_vec_res)
-- had never been elaborated with both wide clients live.  The Jungle Cat card
-- binds A_DRAIN_WIDE (FK33_A_LEVERS=1), so SWG_WIDE on that card is exactly
-- this combination.
--
-- WHAT IT CHANGES.  `sim/tb_llama_top_swgw.vhd`'s generic map, character for
-- character, plus ONE generic: A_DRAIN_WIDE => true.  So this row and
-- tb_llama_top_swgw are a one-variable pair, and this row and
-- tb_llama_top_swg (the NARROW SwiGLU, narrow drain) differ in exactly the
-- three wide-path generics.
--
-- THE FOUR LANDMARKS ARE tb_llama_top_swg's, UNCHANGED AND NOT RE-DERIVED.
-- Both levers claim bit-exactness, so the combination has to reproduce the
-- narrow row's numbers; re-measuring them from this row would be a round
-- trip against itself.  EXP_STEPH hashes every region write, region-tagged,
-- address by address, so a drain beat or a SwiGLU beat routed to the wrong
-- client, region or lane moves it even when R_X survives.
--
-- No checks here: every property and the PASS line belong to
-- `sim/tb_llama_top.vhd` (see tb_llama_top_wdrain for why a configuration
-- needs its own top to be gated).  No vector files beyond the two the
-- sibling rows already use.
library ieee; use ieee.std_logic_1164.all;

entity tb_llama_top_swgw_wdrain is
end entity;

architecture tb of tb_llama_top_swgw_wdrain is
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS      => 4,
      ATTN_INT    => 4,
      NRUNS       => 1,
      NTOK        => 3,
      C_REAL      => true,
      ATTN_HD     => 16,
      NORM_REAL   => true,
      NORM_ANCHOR => false,
      W_IMAGE     => "llama_top_w_b4_pool.hex",
      MAXPOS      => 8,
      SWG_REAL    => true,
      SWG_LANES   => 8,
      SWG_WIDE    => true,
      -- THE ONE VARIABLE against tb_llama_top_swgw.
      A_DRAIN_WIDE => true,
      EXP_X0      => 10238,
      EXP_XSUM    => 87031,
      EXP_XALL    => 65159,
      EXP_STEPH   => 35900);
end architecture;
