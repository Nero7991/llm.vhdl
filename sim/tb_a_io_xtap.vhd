-- sim/tb_a_io_xtap.vhd -- 2026-12-09, docs/2026-12-09_xdirect.md.
--
-- sim/tb_a_io.vhd with A_X_TAP on (x direct): the card's levers (wide drain, keep, wide x
-- copy, X_PIPE 1) plus the tap, so the producer cases' keeps are confirmed by the tap and
-- skipped, and every skipped job's x is compared element for element with its region.  The
-- base row (TAP false) runs the same cases and requires every one of those keeps refused.
library ieee;
use ieee.std_logic_1164.all;

entity tb_a_io_xtap is
end entity;

architecture tb of tb_a_io_xtap is
begin
  u : entity work.tb_a_io
    generic map(TAP => true);
end architecture;
