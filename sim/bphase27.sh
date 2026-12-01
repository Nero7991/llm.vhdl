#!/usr/bin/env bash
# sim/bphase27.sh -- one B job at the 27B shape, phase by phase (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 3, spec 3.1).  GHDL and cc only:
# no Vivado, no hardware.  Not a gate row (it is not sim/tb_*.vhd); it is the measurement
# the cycle prediction (hw/jc/host/jc_blanes_predict.py) reads.
#
#   bash sim/bphase27.sh <outdir>      <outdir> must not exist and must not be under /tmp
#
# 1. The block oracle at the 27B GDN shape: ref/gdn_block_vec.c at KEY_HEADS 16, VAL_HEADS
#    48, DIM 128 (model_cfg_pkg QWEN38_27B's lin_key_heads, lin_val_heads, lin_head_dim),
#    2 tokens, 2 layers, kmap mod -> <outdir>/run/gdn_block_vec_27b.txt.
# 2. sim/tb_gdn_block_vec.vhd at that shape, RECUR_LANES 4 and 16.  Both must be bit-exact
#    against step 1 (y, final state, state exponents, the four flags), else BPHASE_FAIL: one
#    oracle, so the two lane counts agree with each other too.  Each prints its block run
#    per token (BPHASE_BLOCK, token 1 is used: token 0 runs with tk0).
#    THE ONE BPHASE_BLOCK FORMAT (pre-flight ruling P3; Tasks 9 and 22 use it verbatim):
#      BPHASE_BLOCK lanes=<n> [engines=<e> ]token=<t> cycles=<c>
#    sim/tb_gdn_block_vec.vhd prints `engines=` from Task 9 on; the regex below accepts the
#    line with or without it, so this script reads the bench before and after Task 9.
# 3. sim/tb_bmover_phases.vhd at the 27B shape with the card's mover (MAXOUT 8, PIPE, WIDE;
#    rtl/fk33_llama_top.vhd's u_state), RECUR_LANES 4/16 x NWIDE off/on, HBM read latency
#    (RD_LAT) 0/40/80 on every NWIDE row and on L4 NWIDE-off (today's card, so the
#    prediction compares like with like), 40 on L16 NWIDE-off.  B_RUN is step 2's token-1
#    block run at that lane count, so each BMOVER_TOTAL is one whole job: gdn_job_seq runs
#    load, block, tap refill and save strictly in series (rtl/gdn_job_seq.vhd).  Each row
#    must PASS its own value checks (every word loaded equals the image, every word saved
#    is reloaded and checked on the bench's second, stalling pass).
# Prints, anchored, and copies into <outdir>/bphase.txt:
#   BPHASE_BLOCK_VALUES lanes=<n> PASS cycles=<token-1 block run>
#   BPHASE <row> <phase> <cycles>      row L<lanes>_N<0|1>_lat<RD_LAT>, phase as the bench
#   BPHASE_TOTAL <row> <cycles>
#   BPHASE_DONE <outdir>/bphase.txt    or    BPHASE_FAIL <why>
# MEASURED in planning (2026-11-23, workstation): about 5 GB RSS per GHDL process, both
# benches segfault at the default 8 MB stack at this shape (hence ulimit), the mover rows
# about 30 s each.  The block runs are the long ones (see the plan's Task 3 Expected).
set -uo pipefail
OUT=${1:-}
fail() { echo "BPHASE_FAIL $*"; exit 1; }
[ -n "$OUT" ] || { echo "usage: bash sim/bphase27.sh <outdir>"; exit 2; }
case "$OUT" in /tmp/*) fail "<outdir> $OUT is under /tmp (CLAUDE.md: nothing expensive under /tmp)";; esac
[ -e "$OUT" ] && fail "$OUT exists; give a fresh directory"
REPO=$(cd "$(dirname "$0")/.." && pwd)
ulimit -s unlimited || fail "ulimit -s unlimited refused (both benches segfault at 8 MB here)"
mkdir -p "$OUT/work" "$OUT/run" || fail "mkdir $OUT"
SRCS="rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/util_pkg.vhd rtl/mv_tsync.vhd rtl/async_fifo.vhd rtl/gdn_bxfer.vhd rtl/gdn_eng_pkg.vhd rtl/gdn_conv.vhd
      rtl/gdn_exp_capture.vhd rtl/gdn_head_emit.vhd rtl/gdn_recur_pipe.vhd rtl/gdn_scalar.vhd
      rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/l2norm_rs.vhd rtl/rmsnorm_bf.vhd
      rtl/gdn_emit_chain.vhd rtl/gdn_block.vhd sim/tb_gdn_block_vec.vhd
      rtl/gdn_conv_tap_mem.vhd rtl/gdn_conv_w_mem.vhd rtl/gdn_exp_mem.vhd rtl/gdn_job_seq.vhd
      rtl/gdn_state_axi.vhd rtl/gdn_state_mem.vhd rtl/gdn_state_store.vhd
      sim/tb_bmover_phases.vhd"
for f in $SRCS; do
  ghdl -a --std=08 -frelaxed --workdir="$OUT/work" "$REPO/$f" >> "$OUT/analyse.log" 2>&1 \
    || fail "analysis of $f (see $OUT/analyse.log)"
done
cc -O2 -w -I "$REPO/ref" -o "$OUT/gen_gbv" "$REPO/ref/gdn_block_vec.c" -lm \
  || fail "cc ref/gdn_block_vec.c"
( cd "$OUT/run" && "$OUT/gen_gbv" gdn_block_vec_27b.txt 16 48 128 2 2 mod ) > "$OUT/gen.log" 2>&1 \
  || fail "ref/gdn_block_vec.c at 16 48 128 (see $OUT/gen.log)"
{
  for L in 4 16; do
    ( cd "$OUT/run" && ghdl -r --std=08 -frelaxed --workdir="$OUT/work" tb_gdn_block_vec \
        -gKEY_HEADS=16 -gVAL_HEADS=48 -gDIM=128 -gLAYERS=2 -gTOKENS=2 -gRECUR_LANES=$L \
        -gVECFILE=gdn_block_vec_27b.txt --max-stack-alloc=0 --stop-time=1000ms ) \
        > "$OUT/block_L$L.log" 2>&1
    rc=$?
    { [ $rc = 0 ] && grep -qE '\(report note\): tb_gdn_block_vec: PASS, ' "$OUT/block_L$L.log"; } \
      || fail "the 27B block oracle at RECUR_LANES $L (rc=$rc, see $OUT/block_L$L.log)"
    c=$(grep -oE 'BPHASE_BLOCK lanes=[0-9]+( engines=[0-9]+)? token=1 cycles=[0-9]+' "$OUT/block_L$L.log" | grep -oE '[0-9]+$')
    [ -n "$c" ] || fail "no BPHASE_BLOCK token=1 line in $OUT/block_L$L.log"
    printf -v "BLK_$L" '%s' "$c"
    echo "BPHASE_BLOCK_VALUES lanes=$L PASS cycles=$c"
  done
  for row in "4 0 0" "4 0 40" "4 0 80" "16 0 40" "4 1 0" "4 1 40" "4 1 80" "16 1 0" "16 1 40" "16 1 80"; do
    set -- $row
    L=$1; N=$2; LAT=$3; nb=false; [ "$N" = 1 ] && nb=true
    brun=BLK_$L
    name=L${L}_N${N}_lat${LAT}
    ( cd "$OUT/run" && ghdl -r --std=08 -frelaxed --workdir="$OUT/work" tb_bmover_phases \
        -gVAL_HEADS=48 -gKEY_HEADS=16 -gDIM=128 -gLAYERS=48 -gRECUR_LANES=$L -gNWIDE=$nb \
        -gMAXOUT=8 -gRD_LAT=$LAT -gB_RUN=${!brun} --max-stack-alloc=0 --stop-time=10sec ) \
        > "$OUT/mover_$name.log" 2>&1
    rc=$?
    { [ $rc = 0 ] && grep -qE '\(report note\): tb_bmover_phases: PASS, checks=' "$OUT/mover_$name.log"; } \
      || fail "mover row $name (rc=$rc, see $OUT/mover_$name.log)"
    grep -oE 'BMOVER_PHASE [a-z_]+ [0-9]+' "$OUT/mover_$name.log" | while read -r _ ph c; do
      echo "BPHASE $name $ph $c"
    done
    t=$(grep -oE 'BMOVER_TOTAL [0-9]+' "$OUT/mover_$name.log" | head -1 | grep -oE '[0-9]+$')
    [ -n "$t" ] || fail "no BMOVER_TOTAL in $OUT/mover_$name.log"
    echo "BPHASE_TOTAL $name $t"
  done
} | tee "$OUT/bphase.txt"
[ "${PIPESTATUS[0]}" = 0 ] || exit 1
grep -qE '^BPHASE_TOTAL L16_N1_lat80 ' "$OUT/bphase.txt" || fail "incomplete: no L16_N1_lat80 row"
echo "BPHASE_DONE $OUT/bphase.txt"
