-- sim/tb_llama_top_xd_nfuse.vhd -- 2026-12-09, docs/2026-12-09_xdirect.md.
--
-- x DIRECT ON with the card's norm and the norm fuse: sim/tb_llama_top_nfuse_on.vhd (NORM_REAL,
-- NORM_HBM, NORM_WIDE at 8 lanes, NORM_FUSE) with A_X_TAP and the --x-keep --x-tap norm_swg
-- table, against the nfuse rows' RX_REF.  The wide norm writes R_XN through the group port,
-- which `ga_real` (no group x port) cannot mirror: every norm tap breaks and its consumer
-- copies (the fallback, bit-exact); the SwiGLU stand-in's element writes are mirrored.
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_xd_nfuse is
end entity;

architecture tb of tb_llama_top_xd_nfuse is
begin
  u : entity work.tb_llama_top_nfuse_off
    generic map(NFUSE => true, XTAP => true, DTBL => "llama_top_dtbl_tp_xd_b4a2h64.hex");
end architecture;
