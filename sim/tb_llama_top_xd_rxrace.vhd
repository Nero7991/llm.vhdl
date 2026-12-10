-- sim/tb_llama_top_xd_rxrace.vhd -- 2026-12-09, docs/2026-12-09_xdirect.md.
--
-- x DIRECT ON under the RX race stimulus: sim/tb_llama_top_rxrace.vhd (RX lag 1500, refill)
-- with A_X_TAP and the --x-keep --x-tap norm_swg table.  Same verdicts as the OFF row.
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_xd_rxrace is
end entity;

architecture tb of tb_llama_top_xd_rxrace is
begin
  u : entity work.tb_llama_top_rxrace
    generic map(XTAP => true, DTBL => "llama_top_dtbl_tp_xd_b4a2h64.hex");
end architecture;
