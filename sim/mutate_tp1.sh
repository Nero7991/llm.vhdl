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

# ---------------------------------------------------------------------------------------------
# Part 2 (Task 10 / 18), `bash sim/mutate_tp1.sh --part2 [NAME]`: the llama_top TP integration
# (rtl/llama_top.vhd gtp and the A route) on sim/tb_llama_top_tp.vhd.  Each mutant runs in its
# own snapshot tree (rtl sim tools ref mem tb copied; the live tree is never edited) through
# sim/run_tp1_rows.sh's two checks: GATE = the row's in-bench checks (schedule, skew, err_tp,
# TX tap vs R_ER, the three-operand count) and VALUE = ref/seq_vec_res3_vec.c --check over every
# residual add's captured operands.  KILLED_VALUE = GATE passes and VALUE fails (the C oracle
# is what kills it: GATE is its attribution control); KILLED_GATE = GATE fails; SURVIVED = both
# pass.  One GHDL at a time.
# `--part2-race [NAME]` (2026-12-05): the same mutants on sim/tb_llama_top_rxrace.vhd through
# `sim/run_tp1_rows.sh --race` (the RX landing lag and the credit-honouring refill, the
# P5/P6 stimulus), same GATE / VALUE classification; its attribution control is --part2 (the
# same mutant without the stimulus).  Run with a NAME, or the default list P0, P5, P6.
P2ROWOPT=--tp-only; P2ROW=tb_llama_top_tp; P2RACE=0
if [ "${1:-}" = "--part2-race" ]; then set -- --part2 "${2:-}"; P2ROWOPT=--race; P2ROW=tb_llama_top_rxrace; P2RACE=1; fi
if [ "${1:-}" = "--part2" ]; then
  ONLY2="${2:-}"
  read -r -d '' TP_MUTANTS <<'MUT'
P1_rx_slot_ignored|        sl := slot_i(tp_a_slot) * TPNG;|        sl := 0;
P2_rx_exp_zero|              rx_exp(s)   <= signed(u_y_exp((U_A+1)*EXP_W-1 downto U_A*EXP_W));|              rx_exp(s)   <= (others => '0');
P3_rx_read_slot0|          tp_rx_rdata <= rxm(slot_i(tp_v_slot) * TPNG + to_integer(r_addr));|          tp_rx_rdata <= rxm(to_integer(r_addr));
P4_never_three|              tp_v3 <= '1';|              tp_v3 <= '0';
P5_no_rx_barrier|    tp_gate  <= '0' when tp_v3 = '1' and rx_valid(slot_i(tp_v_slot)) = '0' else '1';|    tp_gate  <= '1';
P5b_no_barrier_no_assert|    tp_gate  <= '0' when tp_v3 = '1' and rx_valid(slot_i(tp_v_slot)) = '0' else '1';@@            assert rx_valid(slot_i(tp_v_slot)) = '1'|    tp_gate  <= '1';@@            assert true
P6_free_at_accept|          if v_taken(V_RES) = '1' and tp_v3 = '1' then\n            v_pend <= '1';|          if v_taken(V_RES) = '1' and tp_v3 = '1' then\n            v_pend <= '1'; rx_valid(slot_i(tp_v_slot)) <= '0';
P7_rx_steer_off|    elsif TP_RES3 and (tp_el_rx = '1' or uw_reg(act_port) >= NREGION) then|    elsif false then
P8_tx_tap_drops_elements|            elsif uw_en(U_A) = '1' then\n              tx_we_r <= '1';|            elsif false then\n              tx_we_r <= '1';
P9_rx_wrong_lane|              if i = wa mod LANES then rx_be(i) <= '1'; else rx_be(i) <= '0'; end if;|              if i = (wa + 1) mod LANES then rx_be(i) <= '1'; else rx_be(i) <= '0'; end if;
P10_ey_slot0|    tp_ey    <= rx_exp(slot_i(tp_v_slot));|    tp_ey    <= rx_exp(0);
MUT
  p2_apply() {
    python3 - "$1" "$2" "$3" <<'PY'
import sys
f, a, r = sys.argv[1:4]
a = a.encode().decode('unicode_escape'); r = r.encode().decode('unicode_escape')
t = open(f).read()
# several substitutions in one mutant: anchors and replacements joined by @@, applied in order
for a1, r1 in zip(a.split('@@'), r.split('@@')):
    n = t.count(a1)
    if n != 1:
        sys.stderr.write("ANCHOR matched %d times: %r\n" % (n, a1)); sys.exit(4)
    t = t.replace(a1, r1)
open(f, 'w').write(t)
PY
  }
  p2_run() {   # name [anchor repl]
    # a fresh directory per harness run (P2RUN), never a deletion: nothing here calls rm
    local d="$S/p2/$P2RUN/$1"
    [ -e "$d" ] && { echo "MUT $1 HARNESS_ERROR ($d exists)"; return 1; }
    mkdir -p "$d/tree" "$d/out"
    for x in rtl sim tools ref mem tb; do cp -r "$REPO/$x" "$d/tree/"; done
    if [ -n "${2:-}" ]; then
      p2_apply "$d/tree/rtl/llama_top.vhd" "$2" "$3" || { echo "MUT $1 HARNESS_ERROR (anchor)"; return 1; }
    fi
    REGRESS_SCRATCH="$d/out" bash "$d/tree/sim/run_tp1_rows.sh" "$P2ROWOPT" > "$d/rows.log" 2>&1
    local g v
    g=$(grep -qE "^TP1_ROW $P2ROW .*PASS 1 +FAIL 0" "$d/rows.log" && echo PASS || echo FAIL)
    v=$(grep -qE '^RES3_CHECK_PASS' "$d/rows.log" && echo PASS || echo FAIL)
    echo "$g $v"
  }
  avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  [ "$avail" -gt 6 ] || { echo "MemAvailable ${avail} GiB <= 6: refusing to start GHDL"; exit 3; }
  nk=0; nkg=0; ns=0; bad=0
  P2RUN=$(date +%Y%m%d_%H%M%S)
  [ "$P2RACE" = 1 ] && P2RUN="race_$P2RUN"
  echo "MUTATE_TP1 part2 run $S/p2/$P2RUN"
  if [ -z "$ONLY2" ]; then
    r=$(p2_run P0_clean)
    echo "MUT P0_clean GATE ${r% *} VALUE ${r#* }"
    [ "$r" = "PASS PASS" ] || { echo "CONTROL FAILED: the clean tree must pass both"; exit 2; }
  fi
  while IFS='|' read -r name anchor repl; do
    [ -n "$name" ] || continue
    [ -z "$ONLY2" ] || [ "$ONLY2" = "$name" ] || continue
    if [ "$P2RACE" = 1 ] && [ -z "$ONLY2" ]; then
      case "$name" in P5_*|P5b_*|P6_*) ;; *) continue ;; esac
    fi
    r=$(p2_run "$name" "$anchor" "$repl") || { echo "$r"; bad=$((bad+1)); continue; }
    g=${r% *}; v=${r#* }
    if [ "$g" = PASS ] && [ "$v" = PASS ]; then w=SURVIVED; ns=$((ns+1))
    elif [ "$g" = PASS ]; then w=KILLED_VALUE; nk=$((nk+1))
    else w=KILLED_GATE; nkg=$((nkg+1)); fi
    echo "MUT $name GATE $g VALUE $v $w"
  done <<< "$TP_MUTANTS"
  echo "MUTATE_TP1 part2: killed_value $nk killed_gate $nkg survived $ns harness_errors $bad"
  exit 0
fi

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
  ghdl --remove --std=08 --workdir="$1" 2>/dev/null   # fresh library, without rm on a variable path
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
