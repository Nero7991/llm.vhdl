#!/usr/bin/env bash
# Analyze and run tb_seq_vec_res3: rtl/seq_vec_res.vhd built with RES3 (VEC_RES3, the
# three-operand residual add of TP phase 1) bit-exact against ref/seq_vec_res3_vec.c,
# over the configuration sweep of sim/run_seq_vec_res.sh (that header says why each row
# exists).  Plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md Task 3.
#
#   bash sim/run_seq_vec_res3.sh            # scratch under $TP1_SCRATCH or the default below
#
# The last row is the ATTRIBUTION CONTROL (CHECK=false: no value compare); it must PASS on
# the clean unit, and sim/mutate_tp1.sh requires every VEC_RES3 mutant to fail CHECK=true
# and pass CHECK=false, i.e. to be killed by the value oracle and nothing else.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
WORK="${TP1_SCRATCH:-/mnt/storage/fk33_builds/scratch/tp1}/run_seq_vec_res3"
mkdir -p "$WORK"
NCASE="${NCASE:-64}"
SEED="${SEED:-20261203}"
avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
[ "$avail" -gt 6 ] || { echo "MemAvailable ${avail} GiB <= 6: refusing to start GHDL"; exit 3; }

cc -O2 -w -o "$WORK/seq_vec_res3_vec" "$REPO/ref/seq_vec_res3_vec.c" -lm
( cd "$WORK" && ./seq_vec_res3_vec seq_vec_res3_vec.txt "$NCASE" "$SEED" )
rm -f "$WORK"/work-obj08.cf
for f in util_pkg model_cfg_pkg seq_vec_res; do
  ghdl -a --std=08 -frelaxed --workdir="$WORK" "$REPO/rtl/$f.vhd"
done
ghdl -a --std=08 -frelaxed --workdir="$WORK" "$REPO/sim/tb_seq_vec_res3.vhd"

run() {
  local name="$1"; shift
  echo "=== $name ==="
  ( cd "$WORK" && ghdl -r --std=08 -frelaxed --workdir="$WORK" tb_seq_vec_res3 \
      -gNCASE="$NCASE" "$@" --max-stack-alloc=0 --stop-time=900ms 2>&1 ) \
    | grep -E "^.*(PASS|FAIL|report error|assertion|MEASURED)" | head -4 || true
  echo
}
run "default (ACK_LAG 4)"
run "done_ack tied HIGH"                            -gACK_LAG=0
run "done_ack lagged 20"                            -gACK_LAG=20
run "start held 3 cycles past the accept"           -gSTART_TAIL=3 -gACK_LAG=0
run "7 idle cycles between jobs"                    -gGAP=7
run "polite memory"                                 -gRD_POISON=false
run "out of place, ack lagged"                      -gIN_PLACE=false -gACK_LAG=20
run "padding poison NEGATIVE"                       -gPOISON=-21846
run "LANES = 4"                                     -gLANES=4 -gACK_LAG=0
run "LANES = 16"                                    -gLANES=16 -gACK_LAG=4
run "SWAP_Y: y0 <-> y1 on every three-operand case" -gSWAP_Y=true
run "SWAP_Y, out of place, ack lagged"              -gSWAP_Y=true -gIN_PLACE=false -gACK_LAG=20
run "SWAP_Y, LANES = 4"                             -gSWAP_Y=true -gLANES=4 -gACK_LAG=0
run "CONTROL: CHECK=false (no value compare)"       -gCHECK=false
