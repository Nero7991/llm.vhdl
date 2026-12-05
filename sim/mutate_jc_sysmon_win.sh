#!/bin/bash
# mutation teeth for tb_jc_sysmon_win: each mutant must FAIL the bench
# usage: MUT_SCRATCH=/mnt/storage/fk33_builds/scratch/<run> bash sim/mutate_jc_sysmon_win.sh
# A fresh mktemp directory per mutant (nothing is deleted). Expect every line KILLED.
R=$(cd "$(dirname "$0")/.." && pwd)
M=${MUT_SCRATCH:?set MUT_SCRATCH to a scratch directory (not /tmp)}
ulimit -s unlimited
run() {
  name=$1; shift
  d=$(mktemp -d "$M/w_${name}_XXXX"); cp $R/rtl/jc_sysmon_win.vhd $d/dut.vhd
  python3 - "$d/dut.vhd" "$@" <<'PY'
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
t = open(p).read()
assert t.count(a) >= 1, ("pattern not found", a)
open(p, "w").write(t.replace(a, b, 1))
PY
  [ $? = 0 ] || { echo "MUT $name PATTERN-MISSING"; return; }
  ( cd $d && for f in $R/sim/axil_bfm_pkg.vhd $R/sim/jc_sysmon_model_pkg.vhd $d/dut.vhd $R/sim/tb_jc_sysmon_win.vhd; do ghdl -a --std=08 $f || exit 3; done
    timeout 600 ghdl -r --std=08 tb_jc_sysmon_win > run.log 2>&1; echo "rc=$?" >> run.log )
  if grep -q '^.*PASS: tb_jc_sysmon_win' $d/run.log; then echo "MUT $name SURVIVED"; else echo "MUT $name KILLED ($(grep -c 'report error' $d/run.log) errors)"; fi
}
run max_cmp 'code > mx(s, f)' 'code < mx(s, f)'
run min_cmp 'code < mn(s, f)' 'code > mn(s, f)'
run addr_swap 'x"02", x"06"' 'x"06", x"02"'
run no_drain 'st(s) <= S_DRAIN;' 'st(s) <= S_GAP;'
run page_wide 'return to_integer(unsigned(a(15 downto 8))) = PAGE;' 'return to_integer(unsigned(a(15 downto 12))) = PAGE / 16;'
run no_key 'and s_wdata(31 downto 8) = CLR_KEY then' 'then'
run no_jtag_gate "if sm_jtag(s) = '1' or jt_r(s) = '1' then" "if false then"
run no_valid_gate "if v = '1' then r(31) := '1';" "if true then r(31) := v;"
run hw_swap 'else rv := vword(cur_v(s, c - 8), cur(s, c - 8));' 'else rv := vword(cur_v(s, c - 4), cur(s, c - 4));'
run clear_noop 'clear <= s_wdata(0);' "clear <= '0';"
run sticky_noop 'ot_k <= ot_k or ot_s2;' 'ot_k <= ot_s2;'
run vcc_any_channel 'if k = 1 then vcode_r' 'if true then vcode_r'
run vcc_no_strobe "vnew_r(s) <= '1'; end if;" "null; end if;"
run vcc_wrong_slr 'vcode_r(16*s+15 downto 16*s) <= std_logic_vector(code)' 'vcode_r(16*(1-s)+15 downto 16*(1-s)) <= std_logic_vector(code)'
