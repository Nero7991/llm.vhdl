#!/bin/bash
# sim/run_tp1_rows.sh -- TP phase 1 Task 10: the llama_top TP rows and the VEC_RES3 value
# check against the C reference (plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md).
#
#   REGRESS_SCRATCH=<dir> bash sim/run_tp1_rows.sh [--tp-only | --race]
#
# --race (2026-12-05) runs sim/tb_llama_top_rxrace.vhd instead (the same row with llama_top's
# simulation-only RX landing lag and credit-honouring refill, the P5/P6 stimulus) through the
# same capture, value check and control, and adds two STIMULUS checks read from the DUT's
# notes: at least one VEC_RES3 start was held for its RX slot (held > 0; else the lag raced
# nothing), and no refill started while VEC_RES3 was running.  Without the first the row
# proves nothing about P5; the second is the P6 symptom stated directly, reported beside the
# value check, which is the verdict.
#
# 1. the gate rows tb_llama_top_dtbl (table control) and tb_llama_top_tp, through
#    sim/regress.sh, one at a time, --jobs 1;
# 2. tb_llama_top_tp re-run from the kept work library with TP_CAPTURE: every residual add
#    of run 0 (operands as the design saw them, y1 from the RX observation) is written in
#    ref/seq_vec_res3_vec.c's vector format and `--check` recomputes each one bit for bit;
# 3. the attribution control: the same capture with one output element flipped must FAIL
#    the check (the check reads the capture, not a constant).
# Sentinels (anchored): ^TP1_ROWS_PASS / ^TP1_ROWS_FAIL.
#
# --pair [GENERIC=VALUE ...] (TP phase 3 Task 6, 2026-12-05): sim/tb_llama_top_pair3.vhd, the two
# phase 3 dies over the faulted link, through sim/regress.sh (GATE: its own verdict, which holds
# both dies' R_X / ids against phase 1's reference); then each die's capture (written by that
# same run into its run directory: one simulation) through ref/seq_vec_res3_vec.c --check, and
# the flipped-capture control on die 0.  With GENERIC=VALUE pairs (mutate_tp1.sh part 3's
# variants) the row is run from the kept work library with those generics instead of the gate's
# defaults.  Sentinels: ^PAIR3_GATE (PASS|FAIL), ^RES3_CHECK_PASS / FAIL per die, ^TP1_PAIR_PASS /
# ^TP1_PAIR_FAIL.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
SCR=${REGRESS_SCRATCH:?set REGRESS_SCRATCH to a scratch directory (not /tmp)}
mkdir -p "$SCR"
fail=0
if [ "${1:-}" = "--pair" ]; then
  shift
  R=tb_llama_top_pair3
  REGRESS_SCRATCH="$SCR/$R" bash "$REPO/sim/regress.sh" --suite sim --only "$R" --jobs 1 --keep \
    > "$SCR/$R.log" 2>&1
  v=$(grep -E '^ OVERALL' "$SCR/$R.log")
  d=$(find "$SCR/$R" -maxdepth 3 -type d -name "sim_$R" | head -1)
  if [ -z "$d" ]; then echo "TP1_PAIR_FAIL no kept work library"; exit 1; fi
  if [ $# -gt 0 ]; then
    # a variant: re-run from the kept work library with the given generics (the gate run above
    # analysed the tree; its own verdict is not this variant's)
    g=(); for x in "$@"; do g+=("-g$x"); done
    ( cd "$d/run" && ghdl -r --std=08 -frelaxed --workdir="$d/work" "$R" "${g[@]}" \
        --max-stack-alloc=0 ) > "$SCR/variant_run.log" 2>&1
    LOG="$SCR/variant_run.log"
    if grep -qE "tb_llama_top_pair3 RESULT: PASS" "$LOG" \
       && ! grep -qE "\(report (error|failure)\)|\(assertion (error|failure)\)|bound check|ghdl:error" "$LOG"; then
      echo "PAIR3_GATE PASS (variant $*)"
    else
      echo "PAIR3_GATE FAIL (variant $*)"; fail=1
    fi
  else
    LOG="$d/log"
    echo "PAIR3_ROW $v"
    if echo "$v" | grep -qE 'PASS 1 +FAIL 0'; then echo "PAIR3_GATE PASS"; else echo "PAIR3_GATE FAIL"; fail=1; fi
  fi
  grep -E 'tb_llama_top_pair3: frames|TP_LINK die|RX_REF token|RESULT' "$LOG" | sed 's/^.*(report note): /  /' | cut -c1-220
  cc -O2 -Wall -Wextra -o "$SCR/res3" "$REPO/ref/seq_vec_res3_vec.c" || { echo "TP1_PAIR_FAIL cc"; exit 1; }
  ( cd "$SCR" && ./res3 hdr_probe.txt 1 > /dev/null 2>&1 )
  hdr=$(head -1 "$SCR/hdr_probe.txt" | cut -d' ' -f2-)
  for die in 0 1; do
    CAP="$d/run/pair3_cap_d$die"
    if [ ! -s "$CAP.body" ]; then echo "RES3_CHECK_FAIL die $die: no capture"; fail=1; continue; fi
    n=$(( $(wc -l < "$CAP.body") / 5 ))
    { echo "$n $hdr"; cat "$CAP.body"; } > "$SCR/cap_d$die.txt"
    "$SCR/res3" --check "$SCR/cap_d$die.txt" 16 > "$SCR/check_d$die.log" 2>&1
    if grep -qE '^RES3_CHECK_PASS' "$SCR/check_d$die.log"; then
      echo "RES3_CHECK_PASS die $die ($n adds) $(grep -E '^RES3_CHECK_PASS' "$SCR/check_d$die.log" | head -1)"
    else
      echo "RES3_CHECK_FAIL die $die ($n adds)"; fail=1
    fi
  done
  python3 - "$SCR/cap_d0.txt" "$SCR/cap_d0.flip.txt" <<'PY2'
import sys, os
if not os.path.exists(sys.argv[1]): sys.exit(0)
L = open(sys.argv[1]).read().split("\n")
i = 1
while i < len(L):
    f = L[i].split()
    if len(f) == 9 and f[1] == "1":
        o = L[i + 4].split(); o[0] = str(int(o[0]) ^ 1); L[i + 4] = " ".join(o) + " "
        break
    i += 5
open(sys.argv[2], "w").write("\n".join(L))
PY2
  if [ -s "$SCR/cap_d0.flip.txt" ]; then
    "$SCR/res3" --check "$SCR/cap_d0.flip.txt" 16 > "$SCR/check_flip.log" 2>&1
    if grep -qE '^RES3_CHECK_FAIL' "$SCR/check_flip.log"; then
      echo "TP1_CONTROL flipped capture FAILS the check (as it must)"
    else
      echo "TP1_CONTROL flipped capture PASSED: the check has no teeth"; fail=1
    fi
  fi
  [ $fail = 0 ] && echo "TP1_PAIR_PASS" || echo "TP1_PAIR_FAIL"
  exit 0
fi
ROWS="tb_llama_top_dtbl tb_llama_top_tp"
CROW=tb_llama_top_tp
[ "${1:-}" = "--tp-only" ] && ROWS="tb_llama_top_tp"   # sim/mutate_tp1.sh --part2
if [ "${1:-}" = "--race" ]; then ROWS="tb_llama_top_rxrace"; CROW=tb_llama_top_rxrace; fi
for r in $ROWS; do
  REGRESS_SCRATCH="$SCR/$r" bash "$REPO/sim/regress.sh" --suite sim --only "$r" --jobs 1 --keep \
    > "$SCR/$r.log" 2>&1
  v=$(grep -E '^ OVERALL' "$SCR/$r.log")
  echo "TP1_ROW $r $v"
  echo "$v" | grep -qE 'PASS 1 +FAIL 0' || fail=1
done
d=$(ls -d "$SCR/$CROW"/*/"sim_$CROW" 2>/dev/null | head -1)
[ -z "$d" ] && d=$(find "$SCR/$CROW" -maxdepth 3 -type d -name "sim_$CROW" | head -1)
if [ -z "$d" ]; then echo "TP1_ROWS_FAIL no kept work library for $CROW"; exit 1; fi
CAP="$SCR/tp_res_capture"
( cd "$d/run" && ghdl -r --std=08 -frelaxed --workdir="$d/work" "$CROW" \
    -gTP_CAPTURE="$CAP" --max-stack-alloc=0 ) > "$SCR/capture_run.log" 2>&1
grep -E 'tb_llama_top RESULT|TP run 0' "$SCR/capture_run.log" | sed 's/^/  /'
cc -O2 -Wall -Wextra -o "$SCR/res3" "$REPO/ref/seq_vec_res3_vec.c" || { echo "TP1_ROWS_FAIL cc"; exit 1; }
( cd "$SCR" && ./res3 hdr_probe.txt 1 > /dev/null 2>&1 )
hdr=$(head -1 "$SCR/hdr_probe.txt" | cut -d' ' -f2-)
n=$(( $(wc -l < "$CAP.body") / 5 ))
{ echo "$n $hdr"; cat "$CAP.body"; } > "$CAP.txt"
"$SCR/res3" --check "$CAP.txt" 16 | tee "$SCR/check.log"
grep -qE '^RES3_CHECK_PASS' "$SCR/check.log" || fail=1
# attribution control: flip one output element of the first three-operand case
python3 - "$CAP.txt" "$CAP.flip.txt" <<'PY'
import sys
L = open(sys.argv[1]).read().split("\n")
i = 1
while i < len(L):
    f = L[i].split()
    if len(f) == 9 and f[1] == "1":
        o = L[i + 4].split(); o[0] = str(int(o[0]) ^ 1); L[i + 4] = " ".join(o) + " "
        break
    i += 5
open(sys.argv[2], "w").write("\n".join(L))
PY
"$SCR/res3" --check "$CAP.flip.txt" 16 > "$SCR/check_flip.log" 2>&1
if grep -qE '^RES3_CHECK_FAIL' "$SCR/check_flip.log"; then
  echo "TP1_CONTROL flipped capture FAILS the check (as it must)"
else
  echo "TP1_CONTROL flipped capture PASSED: the check has no teeth"; fail=1
fi
if [ "$CROW" = tb_llama_top_rxrace ]; then
  nh=$(grep -cE 'TP_SIM_RX_LAG VEC_RES3 on slot [01] held [0-9]+ cycles' "$SCR/capture_run.log")
  nhp=$(grep -cE 'TP_SIM_RX_LAG VEC_RES3 on slot [01] held [1-9][0-9]* cycles' "$SCR/capture_run.log")
  nr=$(grep -cE 'TP_SIM_REFILL slot [01] refill starts' "$SCR/capture_run.log")
  nrb=$(grep -cE "TP_SIM_REFILL slot [01] refill starts .*VEC_RES3 running '1'" "$SCR/capture_run.log")
  echo "TP1_RACE accepts $nh held_gt0 $nhp refills $nr refills_while_running $nrb"
  [ "$nhp" -ge 1 ] || { echo "TP1_RACE no VEC_RES3 start was held: the lag raced nothing"; fail=1; }
  [ "$nr" -ge 1 ] || { echo "TP1_RACE no refill ran"; fail=1; }
  [ "$nrb" = 0 ] || { echo "TP1_RACE a refill started while VEC_RES3 was running (the slot was freed before its done)"; fail=1; }
fi
[ $fail = 0 ] && echo "TP1_ROWS_PASS" || echo "TP1_ROWS_FAIL"
