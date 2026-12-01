#!/usr/bin/env bash
# sim/bdeadline.sh -- the shared emit chain's per-head margin at NB_ENG 3 (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 11, spec 2.3 and 5.4, ruling R35).
#   bash sim/bdeadline.sh <outdir> [jobs]   (outdir not under /tmp and must not exist; jobs
#                                            default 6, about 0.8 GB of GHDL each)
# sim/tb_gdn_block_vec at KH 2, DIM 128, 16 lanes, 2 layers, 2 tokens, STRICT_PRODUCER on.
# EMIT_PAD adds p idle cycles to every head the chain serves.  Four arms, each a parallel
# k-ary search over p in [0, 1024] (monotone predicate assumed, and checked):
#
#   R  refusals, VH 6, NB_ENG 3 and 1 (the brief's bisection).  A run passes only on the
#      bench's PASS line.  At NB_ENG 3 and VH 6 each engine owns G = 2 heads per token, which
#      gdn_head_emit's two column banks always hold, and gdn_block waits in P_WAITY for the
#      chain's done before the next token: this arm CANNOT fail at NB_ENG 3 (Task 11 record).
#   S  cycles, VH 6, NB_ENG 3.  BPHASE_BLOCK cycles per token against p.  flat_max is the
#      largest p whose cycles equal pad 0's.  Past it the cycles rise at the tail slope s,
#      the cost of the pads between the last round's back-to-back services, measured as
#      c(B+1) - c(B) at B = flat_max + 1; knee is the largest p with c(p) = c(B) + s*(p - B),
#      i.e. the largest p at which no round carries backlog into the next.
#      Above the knee the backlog grows with every round, so with enough heads per engine a
#      non-stallable producer is refused: the knee is the sustainable margin.
#   G  refusals, VH 12, NB_ENG 3 (G = 4 heads per engine): the refusal margin at a shape
#      where a third head can meet two occupied banks.  Teeth for the knee.
#   T  a table of cycles at fixed pads.
# GHDL and cc only; no hardware, no Vivado.
set -uo pipefail
OUT=${1:-}
JOBS=${2:-6}
fail() { echo "BDEADLINE_FAIL $*"; exit 1; }
[ -n "$OUT" ] || { echo "usage: bash sim/bdeadline.sh <outdir> [jobs]"; exit 2; }
case "$OUT" in /tmp/*) fail "$OUT is under /tmp";; esac
[ -e "$OUT" ] && fail "$OUT exists"
case "$JOBS" in ''|*[!0-9]*) fail "jobs must be a number";; esac
[ "$JOBS" -ge 1 ] || fail "jobs must be at least 1"
avail_kb=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
need_kb=$(( (JOBS + 2) * 1048576 ))
[ "$avail_kb" -ge "$need_kb" ] || fail "MemAvailable ${avail_kb} kB < ${need_kb} kB for $JOBS jobs"
REPO=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$OUT/work" "$OUT/run" || fail "mkdir"
SRCS="rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/util_pkg.vhd rtl/gdn_eng_pkg.vhd rtl/gdn_conv.vhd
      rtl/gdn_exp_capture.vhd rtl/gdn_head_emit.vhd rtl/gdn_recur_pipe.vhd rtl/gdn_scalar.vhd
      rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/l2norm_rs.vhd rtl/rmsnorm_bf.vhd
      rtl/gdn_emit_chain.vhd rtl/gdn_block.vhd sim/tb_gdn_block_vec.vhd"
for f in $SRCS; do
  ghdl -a --std=08 -frelaxed --workdir="$OUT/work" "$REPO/$f" >> "$OUT/analyse.log" 2>&1 || fail "analysis of $f"
done
cc -O2 -w -I "$REPO/ref" -o "$OUT/gen" "$REPO/ref/gdn_block_vec.c" -lm || fail "cc"
for VH in 6 12; do
  ( cd "$OUT/run" && "$OUT/gen" gdn_block_vec_h$VH.txt 2 $VH 128 2 2 mod ) >> "$OUT/gen.log" 2>&1 \
    || fail "vectors h$VH"
done

# ---- one run, cached by its log: h<vh>_nb<nb>_pad<p>.log --------------------------------
run1() {   # run1 <vh> <nb> <pad>
  local log="$OUT/h$1_nb$2_pad$3.log"
  [ -e "$log" ] && return 0
  ( cd "$OUT/run" && ghdl -r --std=08 -frelaxed --workdir="$OUT/work" tb_gdn_block_vec \
      -gKEY_HEADS=2 -gVAL_HEADS=$1 -gDIM=128 -gLAYERS=2 -gTOKENS=2 -gRECUR_LANES=16 \
      -gNB_ENG=$2 -gEMIT_PAD=$3 -gVECFILE=gdn_block_vec_h$1.txt --max-stack-alloc=0 \
      --stop-time=800ms ) > "$log.part" 2>&1
  mv "$log.part" "$log"
}
export -f run1; export OUT
runs() {   # runs <vh> <nb> <pad>...   all in parallel, JOBS at a time
  local vh=$1 nb=$2; shift 2
  printf '%s\n' "$@" | xargs -P "$JOBS" -I{} bash -c "run1 $vh $nb {}"
}
passed() { grep -qE '\(report note\): tb_gdn_block_vec: PASS, ' "$OUT/h$1_nb$2_pad$3.log"; }
cycles() {   # token 0's BPHASE_BLOCK cycles; empty if the run did not finish token 0
  local f="$OUT/h$1_nb$2_pad$3.log" c0 c1
  c0=$(grep -oE 'BPHASE_BLOCK lanes=[0-9]+ engines=[0-9]+ token=0 cycles=[0-9]+' "$f" | sed 's/.*cycles=//')
  c1=$(grep -oE 'BPHASE_BLOCK lanes=[0-9]+ engines=[0-9]+ token=1 cycles=[0-9]+' "$f" | sed 's/.*cycles=//')
  [ -n "$c0" ] && [ -n "$c1" ] && [ "$c0" != "$c1" ] && echo "BDEADLINE_WARN tokens differ $f $c0 $c1" >> "$OUT/warn.log"
  echo "$c0"
}

# ---- k-ary search: largest p in [lo, hi] with pred true, pred(lo) known true ------------
# pred is a function name taking (vh nb pad).  Prints "<last_true> <first_false|none>".
ksearch() {   # ksearch <pred> <vh> <nb> <lo> <hi>
  local pred=$1 vh=$2 nb=$3 lo=$4 hi=$5 pts p k n
  runs "$vh" "$nb" "$hi"
  if "$pred" "$vh" "$nb" "$hi"; then echo "$hi none"; return; fi
  while [ $((hi - lo)) -gt 1 ]; do
    n=$(( hi - lo - 1 )); [ "$n" -gt "$JOBS" ] && n=$JOBS
    pts=""
    for k in $(seq 1 "$n"); do pts="$pts $(( lo + (hi - lo) * k / (n + 1) ))"; done
    pts=$(printf '%s\n' $pts | sort -nu | tr '\n' ' ')
    runs "$vh" "$nb" $pts
    local nlo=$lo nhi=$hi seenfalse=0
    for p in $pts; do
      if "$pred" "$vh" "$nb" "$p"; then
        [ "$seenfalse" = 1 ] && echo "BDEADLINE_WARN nonmonotone $pred h$vh nb$nb pad $p true above a false" >> "$OUT/warn.log"
        [ "$seenfalse" = 0 ] && nlo=$p
      else
        [ "$seenfalse" = 0 ] && nhi=$p
        seenfalse=1
      fi
    done
    lo=$nlo; hi=$nhi
  done
  echo "$lo $hi"
}

detector() {   # the first STRICT_PRODUCER line of a failing run
  grep -hE 'refused while STRICT_PRODUCER|offered a column' "$OUT/h$1_nb$2_pad$3.log" | head -1 \
    | sed "s|^.*/rtl/|rtl/|"
}

{
# ---- arm R: refusals, VH 6, NB_ENG 3 and 1 --------------------------------------------
for NB in 3 1; do
  runs 6 $NB 0
  if ! passed 6 $NB 0; then echo "BDEADLINE nb=$NB pass_max=-1 fail_min=0"; continue; fi
  read -r lo hi < <(ksearch passed 6 $NB 0 1024)
  [ "$hi" != none ] && echo "BDEADLINE_DETECTOR nb=$NB pad=$hi $(detector 6 $NB "$hi")"
  echo "BDEADLINE nb=$NB pass_max=$lo fail_min=$hi"
done

# ---- arm S: cycles, VH 6, NB_ENG 3 --------------------------------------------------------
runs 6 3 0 1
C0=$(cycles 6 3 0); C1=$(cycles 6 3 1)
[ -n "$C0" ] && [ -n "$C1" ] || fail "no BPHASE_BLOCK cycles at pad 0 or 1"
passed 6 3 0 && passed 6 3 1 || fail "pad 0 or 1 did not PASS at NB_ENG 3"
flat() { local c; passed "$@" || return 1; c=$(cycles "$@"); [ "$c" = "$C0" ]; }
read -r fmax fmin < <(ksearch flat 6 3 0 1024)
echo "BDEADLINE_SLOW nb=3 flat_max=$fmax slow_min=$fmin cycles_at_0=$C0"
if [ "$fmin" = none ]; then
  echo "BDEADLINE_KNEE nb=3 tail_slope=none knee=$fmax off_slope_min=none"
else
  # The slope is measured from the first two slow pads, not from 0 and 1: the first pad
  # cycle can hide under the z refill (MEASURED: c(1) = c(0) at VH 6).
  B=$fmin
  runs 6 3 $(( B + 1 ))
  CB=$(cycles 6 3 "$B"); CB1=$(cycles 6 3 $(( B + 1 )))
  [ -n "$CB" ] && [ -n "$CB1" ] || fail "no cycles at pad $B or $(( B + 1 ))"
  SLOPE=$(( CB1 - CB ))
  onslope() { local c; passed "$@" || return 1; c=$(cycles "$@"); [ "$c" = "$(( CB + SLOPE * ($3 - B) ))" ]; }
  read -r kmax kmin < <(ksearch onslope 6 3 $(( B + 1 )) 1024)
  echo "BDEADLINE_KNEE nb=3 tail_slope=$SLOPE from_pad=$B knee=$kmax off_slope_min=$kmin"
fi

# ---- arm G: refusals, VH 12, NB_ENG 3 (G = 4) --------------------------------------------
runs 12 3 0
if passed 12 3 0; then
  read -r glo ghi < <(ksearch passed 12 3 0 1024)
  [ "$ghi" != none ] && echo "BDEADLINE_DETECTOR_G4 nb=3 pad=$ghi $(detector 12 3 "$ghi")"
  echo "BDEADLINE_G4 nb=3 vh=12 pass_max=$glo fail_min=$ghi"
else
  echo "BDEADLINE_G4 nb=3 vh=12 pass_max=-1 fail_min=0"
fi

# ---- arm T: the table -------------------------------------------------------------------
TPADS="0 1 2 16 32 40 42 43 44 45 46 48 64 128 1024"
runs 6 3 $TPADS
for p in $TPADS; do
  c=$(cycles 6 3 "$p"); v=FAIL; passed 6 3 "$p" && v=PASS
  if [ -n "${SLOPE:-}" ] && [ "$p" -ge "$B" ] && [ -n "$c" ]; then
    x=$(( c - CB - SLOPE * (p - B) ))
  else
    x=na
  fi
  echo "BDEADLINE_TABLE nb=3 vh=6 pad=$p cycles=${c:-none} delta=$(( ${c:-0} - C0 )) off_slope=$x $v"
done
} | tee "$OUT/bdeadline.txt"

# The decision is the knee, not flat_max: flat_max only says how many pad cycles hide under
# the z refill in the tail's back-to-back services, which says nothing about the deadline.
k3=$(awk '/^BDEADLINE_KNEE nb=3 /{for(i=1;i<=NF;i++) if($i ~ /^knee=/){sub("knee=","",$i); print $i}}' "$OUT/bdeadline.txt")
[ -n "$k3" ] || fail "no BDEADLINE_KNEE line"
if [ "$k3" -ge 0 ]; then d="BDEADLINE_DECISION shared margin=$k3"; else d="BDEADLINE_DECISION per_engine margin=$k3"; fi
echo "$d" | tee -a "$OUT/bdeadline.txt"
[ -e "$OUT/warn.log" ] && cat "$OUT/warn.log" | tee -a "$OUT/bdeadline.txt"
echo "BDEADLINE_DONE $OUT/bdeadline.txt"
