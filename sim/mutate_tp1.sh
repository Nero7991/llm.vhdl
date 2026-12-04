#!/usr/bin/env bash
# sim/mutate_tp1.sh -- teeth for TP phase 1 (plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md
# Tasks 4 and 18), with an ATTRIBUTION CONTROL per mutant.
#
# Part 1, VEC_RES3 (rtl/seq_vec_res.vhd RES3) on sim/tb_seq_vec_res3.vhd: each mutant is run
# with CHECK=true (the value oracle against ref/seq_vec_res3_vec.c) and CHECK=false (every
# structural check, no value compare).  KILLED = fails CHECK=true AND passes CHECK=false,
# i.e. the value oracle is what kills it.  KILLED_STRUCT = fails both (a structural check or a
# crash kills it; reported under its own name, not counted as the oracle's).  SURVIVED =
# passes CHECK=true.  Each mutant is an exact-once text substitution on a scratch copy; an
# anchor that does not match exactly once is a harness error, never a silent no-op.
#
#   bash sim/mutate_tp1.sh [--only NAME]
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
S="${TP1_SCRATCH:-/mnt/storage/fk33_builds/scratch/tp1}/mutate_tp1"
mkdir -p "$S"
ONLY="${2:-}"
[ "${1:-}" = "--only" ] || ONLY=""
avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
[ "$avail" -gt 6 ] || { echo "MemAvailable ${avail} GiB <= 6: refusing to start GHDL"; exit 3; }

cc -O2 -w -o "$S/seq_vec_res3_vec" "$REPO/ref/seq_vec_res3_vec.c" -lm
( cd "$S" && ./seq_vec_res3_vec seq_vec_res3_vec.txt 64 20261203 2>/dev/null ) || { echo "VECTORGEN_FAILED"; exit 2; }

# name|anchor|replacement   (python literal strings; \n allowed)
read -r -d '' RES3_MUTANTS <<'MUT'
R1_shmax3_15|            if t_spr > to_signed(SHMAX3, EXP_W+2) then j_c <= SHMAX3;|            if t_spr > to_signed(SHMAX3+1, EXP_W+2) then j_c <= SHMAX3+1;
R2_drop_y|                a_y(i) <= resize(yin(i), ACC_W) + bias_y;|                a_y(i) <= (others => '0');
R3_y_from_e|            yin := unpack(y_rdata);|            yin := unpack(e_rdata);
R4_ey_from_ee|                j_ey    <= i_exp_y;|                j_ey    <= i_exp_e;
R5_y_bias_missing|            if syr > 0 then bias_y <= shift_left(to_signed(1, ACC_W), syr - 1);|            if false then bias_y <= shift_left(to_signed(1, ACC_W), syr - 1);
R6_three_live|              if j_three = '1' then\n                a_y(i)|              if i_three = '1' then\n                a_y(i)
R7_two_op_takes_res3_path|            elsif RES3 and j_three = '1' then\n              state <= S_T1;|            elsif RES3 then\n              state <= S_T1;
R8_sum_drops_y|              acc3_v := resize(c_x(i), ACC_W+2) + resize(c_e(i), ACC_W+2)\n                        + resize(c_y(i), ACC_W+2);|              acc3_v := resize(c_x(i), ACC_W+2) + resize(c_e(i), ACC_W+2);
R9_y_left_shift_missing|              b_y(i) <= shift_left(a_y(i), syl);|              b_y(i) <= a_y(i);
R10_y_right_clamp_early|              if -d_v > to_signed(RMAX, EXP_W+2) then syr <= RMAX;\n              else syr <= to_integer(-d_v); end if;|              if -d_v > to_signed(RMAX-2, EXP_W+2) then syr <= RMAX-2;\n              else syr <= to_integer(-d_v); end if;
R11_qmin_ignores_ey|            if j_ey < j_qmin then t_qmin <= j_ey; else t_qmin <= j_qmin; end if;|            t_qmin <= j_qmin;
R12_qmax_ignores_ey|            if j_ey > t_m then t_qmax <= j_ey; else t_qmax <= t_m; end if;|            t_qmax <= t_m;
MUT

apply() {   # src dst anchor repl
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import sys
src, dst, a, r = sys.argv[1:5]
a = a.encode().decode('unicode_escape'); r = r.encode().decode('unicode_escape')
t = open(src).read()
n = t.count(a)
if n != 1:
    sys.stderr.write("ANCHOR matched %d times: %r\n" % (n, a)); sys.exit(4)
open(dst, 'w').write(t.replace(a, r))
PY
}

res3_run() {   # dir check -> prints PASS|FAIL
  ( cd "$1" && ghdl -r --std=08 -frelaxed --workdir="$1" tb_seq_vec_res3 -gCHECK="$2" \
      --max-stack-alloc=0 --stop-time=900ms 2>&1 ) > "$1/run_$2.log"
  if grep -qE "^.*\(report note\): tb_seq_vec_res3: PASS" "$1/run_$2.log" \
     && ! grep -qE "\(report (error|failure)\)|\(assertion (error|failure)\)|bound check|ghdl:error" "$1/run_$2.log"; then
    echo PASS; else echo FAIL; fi
}

res3_build() {   # dir rtl_file
  rm -f "$1/work-obj08.cf"
  for f in util_pkg model_cfg_pkg; do ghdl -a --std=08 -frelaxed --workdir="$1" "$REPO/rtl/$f.vhd" || return 1; done
  ghdl -a --std=08 -frelaxed --workdir="$1" "$2" || return 1
  ghdl -a --std=08 -frelaxed --workdir="$1" "$REPO/sim/tb_seq_vec_res3.vhd" || return 1
  cp "$S/seq_vec_res3_vec.txt" "$1/"
}

nk=0; ns=0; nst=0; bad=0
d="$S/S0"; mkdir -p "$d"; res3_build "$d" "$REPO/rtl/seq_vec_res.vhd" > "$d/build.log" 2>&1 || { echo "S0 BUILD FAILED"; exit 2; }
c1=$(res3_run "$d" true); c0=$(res3_run "$d" false)
echo "MUT S0_clean CHECK=true $c1 CHECK=false $c0"
[ "$c1" = PASS ] && [ "$c0" = PASS ] || { echo "CONTROL FAILED: the clean unit must pass both"; exit 2; }
while IFS='|' read -r name anchor repl; do
  [ -n "$name" ] || continue
  [ -z "$ONLY" ] || [ "$ONLY" = "$name" ] || continue
  d="$S/$name"; mkdir -p "$d"
  if ! apply "$REPO/rtl/seq_vec_res.vhd" "$d/seq_vec_res.vhd" "$anchor" "$repl"; then
    echo "MUT $name HARNESS_ERROR (anchor)"; bad=$((bad+1)); continue
  fi
  if ! res3_build "$d" "$d/seq_vec_res.vhd" > "$d/build.log" 2>&1; then
    echo "MUT $name KILLED_BUILD"; nst=$((nst+1)); continue
  fi
  c1=$(res3_run "$d" true); c0=$(res3_run "$d" false)
  if [ "$c1" = PASS ]; then v=SURVIVED; ns=$((ns+1))
  elif [ "$c0" = PASS ]; then v=KILLED; nk=$((nk+1))
  else v=KILLED_STRUCT; nst=$((nst+1)); fi
  echo "MUT $name CHECK=true $c1 CHECK=false $c0 $v"
done <<< "$RES3_MUTANTS"
echo "MUTATE_TP1 part1: killed $nk killed_struct $nst survived $ns harness_errors $bad"
