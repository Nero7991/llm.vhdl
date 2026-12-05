-- sim/jc_sysmon_model_pkg.vhd -- the code sequence sim/jc_sysmon_prim_model.vhd answers with,
-- shared with the benches that check what the readout made of it (2026-12-03).
-- Channel c: 0 temperature, 1 VCCINT, 2 VCCAUX, 3 VCCBRAM (DRP 0x00, 0x01, 0x02, 0x06);
-- 4..7 the SYSMON's max registers 0x20..0x23, 8..11 its min registers 0x24..0x27.
-- Base codes are the capture-derived ones of the temps report (0xAACD 59.6 C, 0x48F9
-- 0.855 V, 0x98CE 1.791 V, 0x4946 0.859 V), SLR1 one LSB-block apart, plus a deterministic
-- wobble in -40..+39 that differs per SLR, channel and read so max, min and current differ.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package jc_sysmon_model_pkg is
  constant SM_NCH : positive := 4;
  constant SM_NRD : positive := 12;
  function sm_channel(a : std_logic_vector(7 downto 0)) return integer;
  function sm_model_code(s, c, k : natural) return unsigned;
end package;

package body jc_sysmon_model_pkg is
  function sm_channel(a : std_logic_vector(7 downto 0)) return integer is
  begin
    case a is
      when x"00" => return 0;
      when x"01" => return 1;
      when x"02" => return 2;
      when x"06" => return 3;
      when x"20" => return 4;
      when x"21" => return 5;
      when x"22" => return 6;
      when x"23" => return 7;
      when x"24" => return 8;
      when x"25" => return 9;
      when x"26" => return 10;
      when x"27" => return 11;
      when others => return -1;
    end case;
  end function;

  function sm_model_code(s, c, k : natural) return unsigned is
    type base_t is array (0 to SM_NCH-1) of natural;
    constant BASE : base_t := (16#AACD#, 16#48F9#, 16#98CE#, 16#4946#);
    variable w : integer;
  begin
    w := ((k * 37 + s * 11 + c * 5 + (k * k) mod 13) mod 80) - 40;
    return to_unsigned(BASE(c mod SM_NCH) + 64 * s + 16 * (c / SM_NCH) + w, 16);
  end function;
end package body;
