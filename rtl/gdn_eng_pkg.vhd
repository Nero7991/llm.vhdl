-- rtl/gdn_eng_pkg.vhd -- subsystem B's head engines (lever H, plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 7, spec 2.3).
--   eng_nx   the width of the ports added for engines 1..NB_ENG-1 (ruling R22): never zero,
--            so no null-range port reaches Vivado; at NB_ENG 1 the one slot is unused.
--   head_of  the n-th value head the SHARED emit chain serves, and the order every z producer
--            must present z in (ruling R20): a fixed round robin over the engines, engine e
--            owning the contiguous heads e*G .. e*G+G-1, G = vh/nb.  At nb = 1 it is n.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;
package gdn_eng_pkg is
  type nat_arr is array (natural range <>) of natural;
  type s8_arr  is array (natural range <>) of signed(7 downto 0);
  function eng_nx(nb : positive) return positive;
  function head_of(n : natural; nb, vh : positive) return natural;
end package;

package body gdn_eng_pkg is
  function eng_nx(nb : positive) return positive is
  begin
    if nb > 1 then return nb - 1; else return 1; end if;
  end function;
  function head_of(n : natural; nb, vh : positive) return natural is
  begin
    return (n mod nb) * (vh / nb) + n / nb;
  end function;
end package body;
