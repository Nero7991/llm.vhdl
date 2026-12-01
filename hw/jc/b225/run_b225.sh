#!/usr/bin/env bash
# hw/jc/b225/run_b225.sh -- run the B gate design (build_b225.tcl) once, capped (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 20).  hw/jc/a450/run_a450.sh's
# shape.
#
#   run_b225.sh [--dry-run] [--directives explore|default] [--cdc-only none|nosync]
#               [--ip-hard none|x6,x7] [--nb-eng 3|1] [--clocks 400/200|450/225]
#               [--hbmsc-pin DIR|none] <root>
# --hbmsc-pin (Task 20d): a pinned hbm_sc synthesis (build_b225.tcl -hbmsc-pin); default the
# pin for the chosen clocks under /mnt/storage/fk33_builds/pinned/ (b225_hbm_sc_mep123_400
# for 400/200, b225_hbm_sc_mep123 for 450/225, both with full_nb1's numbering {1 2 3})
#
# --nb-eng (Oren's decision tree, 2026-11-28): B's engine count, 3 (default) or 1, set on
# the card cell by the block design and checked against synthesis's bind lines.
#
# --ip-hard (Oren, 2026-11-28): the A pblocks of the listed SLR0 columns made HARD (IS_SOFT
# 0) after the card's floorplan, so placement cannot pull A's SAXI_29..31 IP chains out of
# their column (build_b225.tcl -ip-hard; the gate only, Task 21 carries it to the card).
#
# Full run (no --cdc-only): synthesis, the card's floorplan, explore directives, route,
# reports.  THE CARD-BUILD REGIME (CLAUDE.md, coordinator ruling 2026-11-26), not the a450
# gate's: run alone, run_capped.sh with MemoryHigh 24G, the unit killed when ITS swap
# reaches 30 GiB (the card build's swap guard, build20/swapguard.sh's 30 G), refused below
# 18 GiB MemAvailable.  Why: synthesis of A plus the 27B split B alone sits at about 20 GB
# (MEASURED, Step 3), so the a450 gate's 8 GiB swap kill would likely kill a run about to
# finish.  B225_MIN_AVAIL_GIB=<n> overrides the floor (the value used is printed).
# llama-server stopped is Oren's call, never this script's.  The cap is READ BACK from
# the unit's cgroup (run_capped.sh's `readback memory.high=` line) and a run whose cap did
# not take is refused.
# --cdc-only none|nosync (Step 3, the CDC teeth): synthesis and report_cdc only, MemoryHigh
# 20G, the same swap kill, refused below 16 GiB MemAvailable.  `none` is the real wiring
# (expected B225HBM_CDC_UNEXPECTED 0), `nosync` drives the grant's c_req from C's clk_core
# VALIDs (expected >= 1 unlisted row into bcgrant: KILLED by report_cdc).
#
# <root> must be a fresh directory under /mnt/storage/fk33_builds/ (never /tmp).  The
# TRACKED tree at HEAD is copied to <root>/src (git archive), so the run is reproducible
# from the commit.  Refuses if another Vivado runs (by /proc/PID/exe, never by command
# line) or if MemAvailable is below the floor.  --dry-run makes every refusal and prints the
# commands without running them.  The verdict is read from Vivado's own log, after this
# run's nonce:
#   full      ^B225HBM_DONE, then B225HBM_WNS_CORE, _ACLK, _BCLK, B225HBM_WHS each >= 0,
#             B225HBM_CDC_UNEXPECTED 0 and no ^B225HBM_CHECK_FAIL:
#             B225RUN_PASS <core> <aclk> <bclk> <whs>, B225RUN_TIMING_FAIL ... or
#             B225RUN_FAIL <reason>
#   cdc-only  ^B225HBM_CDC_ONLY_DONE, then B225RUN_CDC <mutant> unexpected <n> teeth <t>
#             and B225RUN_CDC_CLEAN | B225RUN_CDC_DIRTY (none), B225RUN_CDC_KILLED |
#             B225RUN_CDC_SURVIVED (nosync)
# Test hooks (test_b225.py only): B225_PROC_ROOT (default /proc) and B225_MEMINFO (default
# /proc/meminfo).  No hardware access of any kind.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
fail() { echo "B225RUN_FAIL $1"; exit 1; }
DRY=0
DIRS=explore
CDC=off
IPH=none
NBE=3
# --clocks (spec rev 4 section 2.8, Task 20d): aclk_a/bclk MHz, 400/200 default, 450/225 selectable
CLKS=400/200
HBMSC_PIN=
PIN_ROOT=/mnt/storage/fk33_builds/pinned
while [ $# -gt 1 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --directives)
      case "${2:-}" in explore|default) DIRS=$2 ;; *) fail "--directives takes: explore or default" ;; esac
      shift 2 ;;
    --cdc-only)
      case "${2:-}" in none|nosync) CDC=$2 ;; *) fail "--cdc-only takes: none or nosync" ;; esac
      shift 2 ;;
    --clocks)
      case "${2:-}" in 400/200|450/225) CLKS=$2 ;; *) fail "--clocks takes: 400/200 or 450/225" ;; esac
      shift 2 ;;
    --hbmsc-pin)
      [ -n "${2:-}" ] || fail "--hbmsc-pin takes: a directory or none"
      HBMSC_PIN=$2; shift 2 ;;
    --nb-eng)
      case "${2:-}" in 1|3) NBE=$2 ;; *) fail "--nb-eng takes: 1 or 3" ;; esac
      shift 2 ;;
    --ip-hard)
      echo "${2:-}" | grep -qE '^(none|x[0-7](,x[0-7])*)$' || fail "--ip-hard takes: none or a column list like x6,x7"
      IPH=$2; shift 2 ;;
    *) fail "unknown option $1" ;;
  esac
done
ROOT=${1:-}
[ -n "$ROOT" ] || fail "usage: $0 [--dry-run] [--directives explore|default] [--cdc-only none|nosync] <root>"
case "$ROOT" in /mnt/storage/fk33_builds/?*) ;; *) fail "root $ROOT is not under /mnt/storage/fk33_builds/" ;; esac
case "$ROOT" in *..*) fail "root $ROOT contains .." ;; esac
if [ -e "$ROOT" ] && [ -n "$(ls -A "$ROOT" 2>/dev/null)" ]; then fail "root $ROOT exists and is not empty"; fi
if [ "$CDC" = off ]; then MEM_HIGH=24G; DEF_MIN_GIB=18; SWAP_KILL=32212254720
else MEM_HIGH=20G; DEF_MIN_GIB=16; SWAP_KILL=8589934592; fi
# the default pin follows the clocks; a pin given must exist (build_b225.tcl checks its hashes)
if [ -z "$HBMSC_PIN" ]; then
  case "$CLKS" in 400/200) HBMSC_PIN=$PIN_ROOT/b225_hbm_sc_mep123_400 ;; 450/225) HBMSC_PIN=$PIN_ROOT/b225_hbm_sc_mep123 ;; esac
fi
if [ "$HBMSC_PIN" != none ] && [ "$DRY" != 1 ]; then
  [ -f "$HBMSC_PIN/SHA256SUMS" ] || fail "--hbmsc-pin $HBMSC_PIN has no SHA256SUMS (pin it first, or pass none)"
fi
NONCE="b225hbm_$(date +%s)_$$"
MEMINFO=${B225_MEMINFO:-/proc/meminfo}
PROCROOT=${B225_PROC_ROOT:-/proc}
MEMAVAIL=$(awk '/^MemAvailable:/{print $2*1024}' "$MEMINFO")
[ -n "$MEMAVAIL" ] || fail "no MemAvailable in $MEMINFO"
MIN_GIB=${B225_MIN_AVAIL_GIB:-$DEF_MIN_GIB}
case "$MIN_GIB" in *[!0-9]*|'') fail "B225_MIN_AVAIL_GIB must be a whole number of GiB" ;; esac
MIN_AVAIL=$(( MIN_GIB * 1073741824 ))
echo "B225RUN_BUDGET MemAvailable=$MEMAVAIL min_avail=$MIN_AVAIL cap=$MEM_HIGH swap_kill=$SWAP_KILL nonce=$NONCE directives=$DIRS cdc_only=$CDC ip_hard=$IPH nb_eng=$NBE clocks=$CLKS hbmsc_pin=$HBMSC_PIN"
[ "$MEMAVAIL" -ge "$MIN_AVAIL" ] \
  || fail "MemAvailable $MEMAVAIL is below $MIN_AVAIL (stopping llama-server is Oren's call)"
for p in "$PROCROOT"/[0-9]*; do
  e=$(readlink "$p/exe" 2>/dev/null) || continue
  case "$e" in */unwrapped/lnx64.o/vivado*) fail "another Vivado is running (${p##*/}): one per box" ;; esac
done
VIVADO_BIN=$(command -v vivado 2>/dev/null || true)
CMD=(bash "$REPO/hw/jc/loader/run_capped.sh" "$NONCE" "$MEM_HIGH" "$SWAP_KILL" "$ROOT"
     "${VIVADO_BIN:-vivado}" -mode batch -nojournal -log "$ROOT/build.log"
     -source "$ROOT/src/hw/jc/b225/build_b225.tcl" -tclargs "$ROOT/src" "$ROOT/proj"
     -nonce "$NONCE" -directives "$DIRS" -cdc-only "$CDC" -ip-hard "$IPH" -nb-eng "$NBE" -clocks "$CLKS" -hbmsc-pin "$HBMSC_PIN")
if [ "$DRY" = 1 ]; then
  echo "+ git -C $REPO archive HEAD | tar -x -C $ROOT/src"
  echo "+ ${CMD[*]}"
  echo "B225RUN_DRY"
  exit 0
fi
[ -n "$VIVADO_BIN" ] || fail "vivado is not on PATH (source /tools/Xilinx/2023.2/Vivado/2023.2/settings64.sh)"
mkdir -p "$ROOT/src" || fail "mkdir $ROOT/src"
git -C "$REPO" archive HEAD | tar -x -C "$ROOT/src" || fail "git archive"
"${CMD[@]}"
SAMP="$ROOT/${NONCE}.samples.log"
WANT_HIGH=$(numfmt --from=iec "$MEM_HIGH")
GOT_HIGH=$(grep -E '^readback memory.high=' "$SAMP" 2>/dev/null | head -1 | cut -d= -f2)
[ "$GOT_HIGH" = "$WANT_HIGH" ] || fail "the cap did not take: cgroup memory.high '$GOT_HIGH', wanted $WANT_HIGH ($MEM_HIGH)"
echo "B225RUN_CAP memory.high=$GOT_HIGH"
if grep -qE '^JCL_SWAPGUARD_KILL' "$SAMP"; then
  fail "swap guard killed the unit: $(grep -E '^(JCL_SWAPGUARD_KILL|sampled_peak)' "$SAMP" | tr '\n' ' ')"
fi
LOG="$ROOT/build.log"
[ -f "$LOG" ] || fail "no $LOG (see the swap guard log in $ROOT)"
NL=$(grep -nE "^B225HBM_NONCE ${NONCE}\$" "$LOG" | head -1 | cut -d: -f1)
num() { echo "$1" | grep -qE '^-?[0-9]+(\.[0-9]+)?$'; }
if [ "$CDC" != off ]; then
  DL=$(grep -nE '^B225HBM_CDC_ONLY_DONE' "$LOG" | tail -1 | cut -d: -f1)
  if [ -z "$NL" ] || [ -z "$DL" ] || [ "$DL" -le "$NL" ]; then
    R=$(grep -E '^B225HBM_FAIL' "$LOG" | tail -1)
    fail "${R:-no B225HBM_CDC_ONLY_DONE after the nonce of this run (see $LOG and the swap guard log)}"
  fi
  U=$(grep -E '^B225HBM_CDC_UNEXPECTED ' "$LOG" | tail -1 | awk '{print $2}')
  T=$(grep -E '^B225HBM_CDC_TEETH ' "$LOG" | tail -1 | awk '{print $2}')
  num "$U" && num "$T" || fail "unparsed CDC counts: unexpected '$U' teeth '$T'"
  echo "B225RUN_CDC $CDC unexpected $U teeth $T"
  if [ "$CDC" = none ]; then
    NV=$(grep -cE '^B225HBM_CDC_VERDICT' "$LOG")
    if [ "$U" -eq 0 ] && [ "$NV" -eq 0 ]; then echo "B225RUN_CDC_CLEAN"; else echo "B225RUN_CDC_DIRTY ($NV verdict line(s))"; fi
  else
    if [ "$T" -ge 1 ]; then echo "B225RUN_CDC_KILLED"; else echo "B225RUN_CDC_SURVIVED"; fi
  fi
  exit 0
fi
DL=$(grep -nE '^B225HBM_DONE' "$LOG" | tail -1 | cut -d: -f1)
if [ -z "$NL" ] || [ -z "$DL" ] || [ "$DL" -le "$NL" ]; then
  R=$(grep -E '^B225HBM_FAIL' "$LOG" | tail -1)
  fail "${R:-no B225HBM_DONE after the nonce of this run (see $LOG and the swap guard log)}"
fi
WC=$(grep -E '^B225HBM_WNS_CORE ' "$LOG" | tail -1 | awk '{print $2}')
WA=$(grep -E '^B225HBM_WNS_ACLK ' "$LOG" | tail -1 | awk '{print $2}')
WB=$(grep -E '^B225HBM_WNS_BCLK ' "$LOG" | tail -1 | awk '{print $2}')
WH=$(grep -E '^B225HBM_WHS ' "$LOG" | tail -1 | awk '{print $2}')
U=$(grep -E '^B225HBM_CDC_UNEXPECTED ' "$LOG" | tail -1 | awk '{print $2}')
num "$WC" && num "$WA" && num "$WB" && num "$WH" && num "$U" \
  || fail "unparsed: WNS_CORE '$WC' WNS_ACLK '$WA' WNS_BCLK '$WB' WHS '$WH' CDC_UNEXPECTED '$U'"
CF=$(grep -cE '^B225HBM_CHECK_FAIL' "$LOG")
if [ "$CF" -gt 0 ]; then
  fail "$CF post-route check(s) failed (WNS core $WC aclk $WA bclk $WB whs $WH): $(grep -E '^B225HBM_CHECK_FAIL' "$LOG" | head -1)"
fi
[ "$U" -eq 0 ] || fail "B225HBM_CDC_UNEXPECTED $U"
if awk -v a="$WC" -v b="$WA" -v c="$WB" -v h="$WH" 'BEGIN { exit !(a >= 0 && b >= 0 && c >= 0 && h >= 0) }'; then
  echo "B225RUN_PASS $WC $WA $WB $WH"
else
  echo "B225RUN_TIMING_FAIL core $WC aclk $WA bclk $WB whs $WH"
fi
