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
#   bash sim/mutate_tp1.sh [--only NAME]   |   --part2 [NAME]   |   --part2-race [NAME]   |   --part3 [NAME]
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
S="${TP1_SCRATCH:-/mnt/storage/fk33_builds/scratch/tp1}/mutate_tp1"
mkdir -p "$S"
ONLY="${2:-}"
[ "${1:-}" = "--only" ] || ONLY=""
# ---------------------------------------------------------------------------------------------
# Part 3 (TP phase 3 Task 6, 2026-12-05), `bash sim/mutate_tp1.sh --part3 [NAME]`: llama_top's
# TP_LINK logic on sim/tb_llama_top_pair3.vhd (two dies over the faulted link, NO simulation-only
# stimulus: the link lands the peer's partial asynchronously).  Each mutant in its own snapshot
# tree through `sim/run_tp1_rows.sh --pair [VARIANT]`: GATE = the pair's own verdict (both dies'
# R_X and ids against phase 1's reference, the wrappers' errors, the CRC divergence latch, phase
# 1's TP checks), VALUE = ref/seq_vec_res3_vec.c --check over both dies' captured adds.  Verdicts
# as part 2.  Row format: name|anchors|replacements|variant generics|declared expectation (the
# expectation is written BEFORE the run; the table prints it beside the outcome).  RX-job rows
# (T4*) are judged by the refusal itself: REFUSED = the log carries llama_top's "refused an FLG_TP
# A job" report.  Memory floor 3 GiB (the dispatcher's figure for this lane, 2026-12-05).
# 2026-12-05 follow-up: the declared expectation's FIRST WORD is compared with the verdict
# (AS_DECLARED / MISMATCH, and a `mismatches N` total).  T4r* rows (tb_llama_top_pair3
# PEER_HOLD_NS: die 1's TX lanes stalled, so die 0's phase 1 RX job meets rx_valid 0):
# T4r_clean is REFUSED_V0 when a refusal reports "RX slot valid '0'" (the stimulus reached the
# `or TP_LINK` clause alone); a T4r mutant is REFUSED_V0 (not live) or its gate / value verdict
# plus +<first error> (CRC = the residual CRC divergence latch, REF_V1 = a refusal on a VALID slot,
# RXSET = rx_set on a VALID slot, OTHER) plus +REF_V1 / +NOREF (whether any refusal fired at all).
# 2026-12-05 'U' audit (docs/debugging/2026-12-05_soak-beyond-k1-x-crc.md): every row prints
# meta=N, the number of "CRC input metavalue" error reports in every simulation log the row made
# (the lane guard in sim/tp_link_chan_model.vhd and tb_llama_top's residual CRC input check).  A
# metavalue on a CRC input makes the CRC agree on data nobody defined (GHDL only), so meta > 0 on
# any row that is not a declared tooth is a MISMATCH whatever its verdict.  Optional sixth field
# NEED: the row is a tooth (meta > 0 allowed) and its FIRST error line (report / assertion error or
# failure) must contain NEED, or, written `!text`, must NOT contain text (an attribution control).
if [ "${1:-}" = "--part3" ]; then
  ONLY3="${2:-}"
  avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  [ "$avail" -ge 3 ] || { echo "MemAvailable ${avail} GiB < 3: refusing to start GHDL"; exit 3; }
  read -r -d '' P3_MUTANTS <<'MUT'
P0_clean||||PASSES (control: GATE PASS, VALUE PASS)
P5_no_rx_barrier|    tp_gate  <= '0' when tp_v3 = '1' and rx_valid(slot_i(tp_v_slot)) = '0' else '1';|    tp_gate  <= '1';||KILLED_GATE (the accept assertion; VEC_RES3 runs before the peer's partial lands)
P5b_no_barrier_no_assert|    tp_gate  <= '0' when tp_v3 = '1' and rx_valid(slot_i(tp_v_slot)) = '0' else '1';@@            assert rx_valid(slot_i(tp_v_slot)) = '1'|    tp_gate  <= '1';@@            assert true||KILLED_GATE (RX_REF, inside the gate, and VALUE: adds on a stale slot)
P6_free_at_accept|            if TP_LINK then rxfree_r(slot_i(tp_v_slot)) <= '1'; end if;@@          if v_taken(V_RES) = '1' and tp_v3 = '1' then\n            v_pend <= '1';|            null;@@          if v_taken(V_RES) = '1' and tp_v3 = '1' then\n            v_pend <= '1'; rx_valid(slot_i(tp_v_slot)) <= '0'; if TP_LINK then rxfree_r(slot_i(tp_v_slot)) <= '1'; end if;||SURVIVED (equivalent: the slot's next message needs this add's output first)
T1_tx_gate_removed|    tp_a_hold <= '1' when TP_LINK and tp_a_tx = '1' and tpl_tx_free(slot_i(tp_a_slot)) = '0'\n                 else '0';|    tp_a_hold <= '0';||SURVIVED (equivalent: the wrapper's emitter waits for tp_link's tx_free, and message k is emitted before k+2 can be tapped)
T2c_tie_clean|||LM_TIE=true|PASSES (control on the tie weights)
T2_tie_reversed|if peer_v > own_v or (peer_v = own_v and peer_i < own_i) then   -- MUT:T6TIE|if peer_v > own_v or (peer_v = own_v and peer_i > own_i) then   -- MUT:T6TIE|LM_TIE=true|KILLED_GATE (RX_REF id: the upper die's index wins a tie)
T2a_tie_reversed_no_tie|if peer_v > own_v or (peer_v = own_v and peer_i < own_i) then   -- MUT:T6TIE|if peer_v > own_v or (peer_v = own_v and peer_i > own_i) then   -- MUT:T6TIE||SURVIVED (attribution: no tie on the default weights)
T3_end_hold_removed|STRICT_PROTO => STRICT, END_HOLD => TP_LINK)|STRICT_PROTO => STRICT, END_HOLD => false)||KILLED_GATE (RX_REF id: no ARGX is exchanged, the id is not the merge)
T3a_end_hold_removed_no_ref|STRICT_PROTO => STRICT, END_HOLD => TP_LINK)|STRICT_PROTO => STRICT, END_HOLD => false)|RXREF_ON=false|KILLED_GATE (VALUE FAIL too; corrected 2026-12-05 from SURVIVED, which eff561f3 measured wrong: with no END_TOKEN hold each die takes its own local argmax, so token 1's input differs between the dies and their adds diverge; RXREF_ON off does not hide that)
T4c_rx_job_clean|||D0_TBL=llama_top_dtbl_tp_b4a2h64.hex|REFUSED (control: phase 1's RX job on a TP_LINK die is refused)
T4_rx_job_accepted|                   or rx_valid(slot_i(job_ordinal(0))) = '1' or TP_LINK then|                   or rx_valid(slot_i(job_ordinal(0))) = '1' then|D0_TBL=llama_top_dtbl_tp_b4a2h64.hex|REFUSED (corrected 2026-12-05 from NOT_REFUSED, which eff561f3 measured wrong: the neighbouring clause `rx_valid(slot) = '1'` refuses it, because under TP_LINK go no longer clears rx_valid and the peer's copy had already landed; this row does NOT isolate `or TP_LINK`, the T4r rows do)
T4r_clean|||D0_TBL=llama_top_dtbl_tp_b4a2h64.hex PEER_HOLD_NS=12000|REFUSED_V0 (control: die 1's TX lanes stalled 0..12 us, so phase 1's RX job reaches the A issue with rx_valid 0 and only `or TP_LINK` refuses it)
T4r_rx_job_accepted|                   or rx_valid(slot_i(job_ordinal(0))) = '1' or TP_LINK then|                   or rx_valid(slot_i(job_ordinal(0))) = '1' then|D0_TBL=llama_top_dtbl_tp_b4a2h64.hex PEER_HOLD_NS=12000|KILLED_GATE+CRC+REF_V1 (VALUE FAIL: the RX job is accepted, its done makes slot 0 VALID with no peer partial in it, VEC_RES3 adds a stale slot; first error the residual CRC divergence latch; a later RX job meets rx_valid 1 and is refused, after the kill)
T4ra_no_rx_refusal_at_all|                   or rx_valid(slot_i(job_ordinal(0))) = '1' or TP_LINK then|                   then|D0_TBL=llama_top_dtbl_tp_b4a2h64.hex PEER_HOLD_NS=12000|KILLED_GATE+CRC+NOREF (attribution: both RX-job clauses removed, so no refusal can fire; the kill stands on the residual CRC divergence latch and VALUE FAIL, not on the neighbouring clause)
U1_res_word_U|  signal vw_data : std_logic_vector(LANES*MANT_W-1 downto 0);@@w_we => vw_we, w_addr => vw_addr, w_be => vw_be, w_data => vw_data,@@      tpl_p : process(clk) is|  signal vw_data : std_logic_vector(LANES*MANT_W-1 downto 0);\n  signal vw_data_m : std_logic_vector(LANES*MANT_W-1 downto 0);@@w_we => vw_we, w_addr => vw_addr, w_be => vw_be, w_data => vw_data_m,@@      vw_data <= vw_data_m(LANES*MANT_W-1 downto MANT_W) & std_logic_vector'(MANT_W-1 downto 0 => 'U') when crc_on = '1' else vw_data_m;   -- MUT:U1\n      tpl_p : process(clk) is||KILLED_GATE (TOOTH of tb_llama_top's residual CRC input check: lane 0 of every residual write is 'U' while the D5 CRC runs; both dies erase CRC state alike, so the divergence latch stays quiet; the check must be the first error)|residual CRC input metavalue
U1a_res_word_U_check_off|  signal vw_data : std_logic_vector(LANES*MANT_W-1 downto 0);@@w_we => vw_we, w_addr => vw_addr, w_be => vw_be, w_data => vw_data,@@      tpl_p : process(clk) is|  signal vw_data : std_logic_vector(LANES*MANT_W-1 downto 0);\n  signal vw_data_m : std_logic_vector(LANES*MANT_W-1 downto 0);@@w_we => vw_we, w_addr => vw_addr, w_be => vw_be, w_data => vw_data_m,@@      vw_data <= vw_data_m(LANES*MANT_W-1 downto MANT_W) & std_logic_vector'(MANT_W-1 downto 0 => 'U') when crc_on = '1' else vw_data_m;   -- MUT:U1\n      tpl_p : process(clk) is|RES_META_CHK=false|KILLED_GATE (attribution control of U1, check off: ESTIMATE the 'U' reaches RX_REF or the lane guard later; the first error must not be the residual check)|!residual CRC input metavalue
MUT
  p3_apply() {
    python3 -c '
import sys
f, a, r = sys.argv[1:4]
a = a.encode().decode("unicode_escape"); r = r.encode().decode("unicode_escape")
t = open(f).read()
for a1, r1 in zip(a.split("@@"), r.split("@@")):
    n = t.count(a1)
    if n != 1:
        sys.stderr.write("ANCHOR matched %d times: %r\n" % (n, a1)); sys.exit(4)
    t = t.replace(a1, r1)
open(f, "w").write(t)
' "$1" "$2" "$3"
  }
  P3RUN=$(date +%Y%m%d_%H%M%S)
  nrow=0; nmis=0
  echo "MUTATE_TP1 part3 run $S/p3/$P3RUN"
  while IFS='|' read -r name anchor repl var expect need; do
    [ -n "$name" ] || continue
    [ -z "$ONLY3" ] || [ "$ONLY3" = "$name" ] || continue
    avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
    [ "$avail" -ge 3 ] || { echo "MemAvailable ${avail} GiB < 3: stopping before $name"; exit 3; }
    d="$S/p3/$P3RUN/$name"
    [ -e "$d" ] && { echo "MUT $name HARNESS_ERROR ($d exists)"; continue; }
    mkdir -p "$d/tree" "$d/out"
    for x in rtl sim tools ref mem tb; do cp -r "$REPO/$x" "$d/tree/"; done
    if [ -n "$anchor" ]; then
      p3_apply "$d/tree/rtl/llama_top.vhd" "$anchor" "$repl" || { echo "MUT $name HARNESS_ERROR (anchor)"; continue; }
    fi
    # shellcheck disable=SC2086
    REGRESS_SCRATCH="$d/out" bash "$d/tree/sim/run_tp1_rows.sh" --pair $var > "$d/rows.log" 2>&1
    g=$(grep -qE '^PAIR3_GATE PASS' "$d/rows.log" && echo PASS || echo FAIL)
    v=$( [ "$(grep -cE '^RES3_CHECK_PASS die' "$d/rows.log")" = 2 ] && echo PASS || echo FAIL)
    lg=$( { ls "$d"/out/variant_run.log 2>/dev/null; find "$d/out" -path '*sim_tb_llama_top_pair3/log' 2>/dev/null; } | head -1)
    case "$name" in
      T4r_clean) if [ -n "$lg" ] && grep -qE "TP_RES3 refused an FLG_TP A job .*RX slot valid '0'" "$lg"; then w=REFUSED_V0
                 elif [ -n "$lg" ] && grep -qE 'TP_RES3 refused an FLG_TP A job' "$lg"; then w=REFUSED_V1
                 else w=NOT_REFUSED; fi ;;
      T4r*) # a refusal with rx_valid 0 means `or TP_LINK` is still in force: the mutant is not live
         if [ -n "$lg" ] && grep -qE "TP_RES3 refused an FLG_TP A job .*RX slot valid '0'" "$lg"; then w=REFUSED_V0
         else
           if [ "$g" = PASS ] && [ "$v" = PASS ]; then w=SURVIVED
           elif [ "$g" = PASS ]; then w=KILLED_VALUE
           else w=KILLED_GATE; fi
           fe=$(grep -vE 'assertion warning' "$lg" 2>/dev/null | grep -m1 -E '\((report|assertion) (error|failure)\)')
           case "$fe" in
             *"residual CRC mismatch"*) w="$w+CRC" ;;
             *"refused an FLG_TP A job"*) w="$w+REF_V1" ;;
             *"rx_set on slot"*) w="$w+RXSET" ;;
             *) w="$w+OTHER" ;;
           esac
           if grep -qE 'TP_RES3 refused an FLG_TP A job' "$lg" 2>/dev/null; then w="$w+REF_V1"; else w="$w+NOREF"; fi
           echo "MUT $name first error: ${fe##*(report }" | cut -c1-240
         fi ;;
      T4*) if [ -n "$lg" ] && grep -qE 'TP_RES3 refused an FLG_TP A job' "$lg"; then w=REFUSED; else w=NOT_REFUSED; fi ;;
      *) if [ "$g" = PASS ] && [ "$v" = PASS ]; then w=SURVIVED
         elif [ "$g" = PASS ]; then w=KILLED_VALUE
         else w=KILLED_GATE; fi
         case "$name" in P0_clean|T2c_tie_clean) [ "$w" = SURVIVED ] && w=PASSES ;; esac ;;
    esac
    dw=${expect%% *}
    if [ "$dw" = "$w" ]; then m=AS_DECLARED; else m=MISMATCH; fi
    # meta: "CRC input metavalue" error reports in every log this row made (gate run and variant)
    nmeta=0
    for f in "$d"/out/variant_run.log $(find "$d/out" -path '*sim_tb_llama_top_pair3/log' 2>/dev/null); do
      [ -f "$f" ] || continue
      nmeta=$((nmeta + $(grep -acE '\((report|assertion) error\): [a-z_0-9]+: (residual )?CRC input metavalue' "$f")))
    done
    if [ -z "$need" ] && [ "$nmeta" != 0 ]; then m=MISMATCH; fi
    if [ -n "$need" ]; then
      fe1=$(grep -avE 'assertion warning' "$lg" 2>/dev/null | grep -am1 -E '\((report|assertion) (error|failure)\)')
      case "$need" in
        !*) case "$fe1" in *"${need#!}"*) m=MISMATCH ;; esac ;;
        *)  case "$fe1" in *"$need"*) ;; *) m=MISMATCH ;; esac ;;
      esac
      echo "MUT $name first error: ${fe1##*(report }" | cut -c1-300
    fi
    [ "$m" = MISMATCH ] && nmis=$((nmis+1))
    nrow=$((nrow+1))
    echo "MUT $name GATE $g VALUE $v $w $m meta=$nmeta | declared: $expect${need:+ | NEED: $need}"
  done <<< "$P3_MUTANTS"
  echo "MUTATE_TP1 part3 rows $nrow mismatches $nmis"
  echo "MUTATE_TP1 part3 done"
  exit 0
fi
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
