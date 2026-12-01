#!/usr/bin/env bash
# sim/bphase27x.sh -- one B job at the 27B shape with the rev 2 levers, at the JC levers
# card's real clocks (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 22, spec
# 3.1 and 3.6, clocks and engines per spec rev 4 section 2.8).  GHDL and cc only: no Vivado,
# no hardware.  Not a gate row (it is not sim/tb_*.vhd); it is the measurement the cycle
# prediction (hw/jc/host/jc_blanes_predict.py --to X1) reads.  sim/bphase27.sh is the rev 1
# profile (one clock, today's card); this is that script with the two loops and the
# sentinels changed.
#
#   bash sim/bphase27x.sh <outdir>     <outdir> must not exist and must not be under /tmp
#
# CLOCKS (spec rev 4 section 2.8): aclk_a 400 MHz (ACLK_PS 2500), bclk 200 MHz (BCLK_PS
# 5000).  NOT the plan's 450/225 (2222/4444): every row carries `a2500_b5000` so it cannot
# be read as one of those.  NB_ENG 1 only (NB_ENG 3 is retired for this card).
#
# 1. The block oracle at the 27B GDN shape: ref/gdn_block_vec.c at KEY_HEADS 16, VAL_HEADS
#    48, DIM 128, 2 tokens, 2 layers, kmap mod -> <outdir>/run/gdn_block_vec_27b.txt.
# 2. sim/tb_gdn_block_vec.vhd at that shape, RECUR_LANES 16, NB_ENG 1.  Must be bit-exact
#    against step 1 (the bench's own PASS), else BPHASE_FAIL.  Its token-1 block run, in
#    bclk cycles, is read from Task 3's one format by Task 3's regex verbatim (P3):
#      BPHASE_BLOCK lanes=<n> [engines=<e> ]token=<t> cycles=<c>
# 3. sim/tb_bmover_phases.vhd at the 27B shape with the card's mover (MAXOUT 8, PIPE, WIDE),
#    RECUR_LANES 16, NWIDE, NB_ENG 1, CLK_SPLIT with ACLK_PS 2500 and BCLK_PS 5000, RD_LAT
#    0/128/256 aclk_a cycles (0/320/640 ns), B_RUN step 2's block run (bclk cycles).  The
#    whole job's length is a time (three clocks), so the row's total is BMOVER_TOTAL_NS.
#    Each row must PASS its own value checks.
# Prints, anchored, and copies into <outdir>/bphase27x.txt:
#   BPHASE_CLOCKS a2500_b5000 aclk_a_ps 2500 bclk_ps 5000 nb_eng 1
#   BPHASE_BLOCK_VALUES lanes=16 engines=1 PASS cycles=<token-1 block run, bclk>
#   BPHASE X1_lat<ns>ns <phase> <aclk_a cycles>     (the bench's phase account)
#   BPHASE_RUN_BCLK X1_lat<ns>ns <bclk cycles>      (the run phase on bclk; = the block run)
#   BPHASE_TOTAL_ACLK X1_lat<ns>ns <aclk_a cycles>  (BMOVER_TOTAL, for the record)
#   BPHASE_TOTAL_NS X1_lat<ns>ns <ns> clocks=a2500_b5000
#   BPHASE_DONE <outdir>/bphase27x.txt    or    BPHASE_FAIL <why>
set -uo pipefail
OUT=${1:-}
fail() { echo "BPHASE_FAIL $*"; exit 1; }
[ -n "$OUT" ] || { echo "usage: bash sim/bphase27x.sh <outdir>"; exit 2; }
case "$OUT" in /tmp/*) fail "<outdir> $OUT is under /tmp (CLAUDE.md: nothing expensive under /tmp)";; esac
[ -e "$OUT" ] && fail "$OUT exists; give a fresh directory"
REPO=$(cd "$(dirname "$0")/.." && pwd)
ulimit -s unlimited || fail "ulimit -s unlimited refused (both benches segfault at 8 MB here)"
mkdir -p "$OUT/work" "$OUT/run" || fail "mkdir $OUT"
ACLK_PS=2500; BCLK_PS=5000; NB=1; CLK=a${ACLK_PS}_b${BCLK_PS}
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
  echo "BPHASE_CLOCKS $CLK aclk_a_ps $ACLK_PS bclk_ps $BCLK_PS nb_eng $NB"
  L=16
  ( cd "$OUT/run" && ghdl -r --std=08 -frelaxed --workdir="$OUT/work" tb_gdn_block_vec \
      -gKEY_HEADS=16 -gVAL_HEADS=48 -gDIM=128 -gLAYERS=2 -gTOKENS=2 -gRECUR_LANES=$L \
      -gNB_ENG=$NB -gVECFILE=gdn_block_vec_27b.txt --max-stack-alloc=0 --stop-time=1000ms ) \
      > "$OUT/block_L${L}_X$NB.log" 2>&1
  rc=$?
  { [ $rc = 0 ] && grep -qE '\(report note\): tb_gdn_block_vec: PASS, ' "$OUT/block_L${L}_X$NB.log"; } \
    || fail "the 27B block oracle at RECUR_LANES $L NB_ENG $NB (rc=$rc, see $OUT/block_L${L}_X$NB.log)"
  c=$(grep -oE 'BPHASE_BLOCK lanes=[0-9]+( engines=[0-9]+)? token=1 cycles=[0-9]+' "$OUT/block_L${L}_X$NB.log" | grep -oE '[0-9]+$')
  [ -n "$c" ] || fail "no BPHASE_BLOCK token=1 line in $OUT/block_L${L}_X$NB.log"
  echo "BPHASE_BLOCK_VALUES lanes=$L engines=$NB PASS cycles=$c"
  for LAT in 0 128 256; do
    ns=$(( LAT * ACLK_PS / 1000 ))
    name=X${NB}_lat${ns}ns
    ( cd "$OUT/run" && ghdl -r --std=08 -frelaxed --workdir="$OUT/work" tb_bmover_phases \
        -gVAL_HEADS=48 -gKEY_HEADS=16 -gDIM=128 -gLAYERS=48 -gRECUR_LANES=$L -gNWIDE=true \
        -gNB_ENG=$NB -gCLK_SPLIT=true -gACLK_PS=$ACLK_PS -gBCLK_PS=$BCLK_PS \
        -gMAXOUT=8 -gRD_LAT=$LAT -gB_RUN=$c --max-stack-alloc=0 --stop-time=10sec ) \
        > "$OUT/mover_$name.log" 2>&1
    rc=$?
    { [ $rc = 0 ] && grep -qE '\(report note\): tb_bmover_phases: PASS, checks=' "$OUT/mover_$name.log"; } \
      || fail "mover row $name (rc=$rc, see $OUT/mover_$name.log)"
    grep -qE "BMOVER_CLK split ACLK_PS=$ACLK_PS BCLK_PS=$BCLK_PS " "$OUT/mover_$name.log" \
      || fail "mover row $name did not run at ACLK_PS $ACLK_PS BCLK_PS $BCLK_PS"
    grep -qE "BMOVER_CFG .* RD_LAT=$LAT .* NWIDE=true B_RUN=$c\b" "$OUT/mover_$name.log" \
      || fail "mover row $name: BMOVER_CFG does not read back RD_LAT $LAT, NWIDE, B_RUN $c"
    grep -oE 'BMOVER_PHASE [a-z_]+ [0-9]+' "$OUT/mover_$name.log" | while read -r _ ph cy; do
      echo "BPHASE $name $ph $cy"
    done
    rb=$(grep -oE 'run_bclk=[0-9]+' "$OUT/mover_$name.log" | head -1 | grep -oE '[0-9]+$')
    [ "$rb" = "$c" ] || fail "mover row $name: run_bclk=$rb, not the block run $c"
    echo "BPHASE_RUN_BCLK $name $rb"
    t=$(grep -oE 'BMOVER_TOTAL [0-9]+' "$OUT/mover_$name.log" | head -1 | grep -oE '[0-9]+$')
    [ -n "$t" ] || fail "no BMOVER_TOTAL in $OUT/mover_$name.log"
    echo "BPHASE_TOTAL_ACLK $name $t"
    tn=$(grep -oE 'BMOVER_TOTAL_NS [0-9]+' "$OUT/mover_$name.log" | head -1 | grep -oE '[0-9]+$')
    [ -n "$tn" ] && [ "$tn" -gt 0 ] || fail "no BMOVER_TOTAL_NS in $OUT/mover_$name.log"
    echo "BPHASE_TOTAL_NS $name $tn clocks=$CLK"
  done
} | tee "$OUT/bphase27x.txt"
[ "${PIPESTATUS[0]}" = 0 ] || exit 1
grep -qE "^BPHASE_TOTAL_NS X${NB}_lat640ns [0-9]+ clocks=$CLK\$" "$OUT/bphase27x.txt" \
  || fail "incomplete: no X${NB}_lat640ns row"
echo "BPHASE_DONE $OUT/bphase27x.txt"
