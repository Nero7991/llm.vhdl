#!/usr/bin/env bash
# hw/jc/card/run_card.sh -- Jungle Cat 27B card: the full build, orchestrated.
#
#   run_card.sh [--dry-run] [--allow-scratch-root] [--allow-llama-server] \
#               [--allow-other-part] <root> [part] [allow_neg]
#
# What it does (Task 9 brief, plus fix round 1):
#   0. refuses a root outside /mnt/storage/fk33_builds/ (unless --allow-scratch-root),
#      a part string other than xcvu35p-fsvh2104-2L-e (unless --allow-other-part),
#      a root that already exists and is not empty, another Vivado already running,
#      or llama-server running (unless --allow-llama-server); prints the memory
#      budget (MemAvailable, SwapFree) before doing anything else;
#   1. copies the TRACKED tree into <root>/src via `git archive HEAD`;
#   2. applies hw/jc/card/levers_off.patch there, refusing if it does not apply cleanly;
#   3. records HEAD, the patch's sha256 and (once regenerated) the sha256 of the four
#      regenerated files into <root>/PROVENANCE.txt;
#   4. regenerates the 27B card wrapper and the Jungle Cat BD/XDC/top IN THAT TREE
#      (hw/fk33/gen_fk33_card.py under the pinned JC_CARD_ENV, then
#      hw/jc/card/gen_jc_card.py in place) and checks both ran;
#   5. deletes any stale build log, then runs Vivado under
#      hw/jc/loader/run_capped.sh: MemoryHigh=24G, a 30 GiB swap guard (CLAUDE.md's
#      measured card-build shape: ~47 GB including swap under a tighter cap, so this
#      one is watched the same way), passing this run's own nonce on -tclargs;
#   6. harvests the utilisation, timing, CDC and hierarchical utilisation reports,
#      and the bitstream, into <root>/results;
#   7. writes the JCCARD_DONE or JCCARD_FAIL <reason> sentinel -- anchored
#      (grep -qE '^JCCARD_(DONE|FAIL)'), gated on a log that both contains THIS
#      run's own nonce (JCCARD_NONCE, printed by build_card.tcl before anything
#      else) AND a JCCARD_DONE line AFTER it, never on a timeout or an exit code
#      alone (CLAUDE.md: "a completion signal that also fires on failure is not
#      one") and never on a stale JCCARD_DONE left by an earlier run in a reused log.
#
# --dry-run prints every command this script would run and every parameter binding
# (part, CLK_CORE_MHZ, the memory cap, the swap guard, the nonce, the memory budget)
# and exits 0. It touches NOTHING: no git, no Vivado, no filesystem write, not even
# <root>. The read-only validation checks (root location, root emptiness) DO run
# under --dry-run, since they inspect rather than change anything, and a dry run
# that hides a refusal the real run would hit is not proving what would run. The
# process-presence refusals (another Vivado, llama-server) do NOT run under
# --dry-run: enforcing them would make a dry run's exit code depend on whatever
# else happens to be running on the box at the moment, which is not what a dry run
# is for.
#
# No hardware access, ever: this script only calls Vivado in batch/-source mode on
# a Tcl file that contains no xsdb/hw_server/program/jtag call (global-constraints.md).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)

USAGE="usage: $0 [--dry-run] [--allow-scratch-root] [--allow-llama-server] [--allow-other-part] [--clk-mhz N] [--impl default|congestion|explore] [--overconstrain-ns NS] [--b-place slr1|slr0] [--resume-routed] <root> [part] [allow_neg]"

DRY_RUN=0
ALLOW_SCRATCH_ROOT=0
ALLOW_LLAMA_SERVER=0
ALLOW_OTHER_PART=0
# clk_core in integer MHz (gen_jc_card.py bounds it to 50..250, and the HBM IP's
# USER_AXI_INPUT_CLK_FREQ is an integer). 200 is the spec target; the 27B
# composition routed at 134.6 MHz (jcooc27_2, 2026-10-07), so card builds pass
# a lower value explicitly until timing is fixed.
CLK_CORE_MHZ=200
# implementation strategy: default, or congestion (spread placement, aggressive route and
# phys_opt; jccard7, 2026-10-08, failed 125 MHz on routing congestion), or explore (the
# a450 gate's recipe, hw/jc/a450/build_a450.tcl, which closed A at 450 MHz in run
# a450_hbm_7b_r6).  JC_A_CLK_SPLIT=1 builds use explore and nothing else (a450 Task 9b:
# AltSpreadLogic_high smeared A's tiles; docs/debugging/2026-11-15_a450-card-split-timing.md):
# it is the default there, and any other --impl is refused.
IMPL=
# aclk_a setup over-constraint (plan 2026-11-17-a-job-overhead Task 1): place and route
# time aclk_a at this period (e.g. 2.15 ns, the a450 gate's run a450_hbm_7b_r5); released
# before the checkpoint, the reports, JCCARD_WNS and the bitstream.  Split builds only.
OC=none
# subsystem B's placement (plan 2026-11-23-b-lanes-nwide Task 6): slr1 (with the card, as
# every build before it) or slr0 (pb_b_slr0 beside its HBM port).  Split builds only.  The
# default is slr1, except under JC_B_LEVERS=1, where it is slr0 and slr1 is refused (spec
# rev 4 section 2.8: B in SLR1 is rejected for the levers card; Task 21).
BPLACE=
# --resume-routed (plan 2026-11-23-b-lanes-nwide Task 24c): finish an EXISTING build root from
# its routed checkpoint <root>/proj/jc_card_routed.dcp: build_card.tcl -resume_routed opens
# it, applies the constraints the checkpoint lacks and runs the same post-route checks,
# bitstream and reports.  The script tree is a fresh `git archive HEAD` in
# <root>/resume_src_<unit> (the fixed checks); what was BUILT is read from the original
# build's own generated <root>/src/hw/jc/card/jc_card_bd.tcl stamp; clk_core from its
# PROVENANCE.txt.  Same memory cap, swap guard, unit and nonce gate as a build; its own log.
RESUME=0
CLK_GIVEN=0
OC_GIVEN=0
IMPL_DIRECTIVES_EXPLORE="opt=ExploreWithRemap place=ExtraTimingOpt phys_opt=AggressiveExplore route=AggressiveExplore post_route_phys_opt=AggressiveExplore"
while true; do
  case "${1:-}" in
    --dry-run) DRY_RUN=1; shift ;;
    --allow-scratch-root) ALLOW_SCRATCH_ROOT=1; shift ;;
    --allow-llama-server) ALLOW_LLAMA_SERVER=1; shift ;;
    --allow-other-part) ALLOW_OTHER_PART=1; shift ;;
    --clk-mhz) CLK_GIVEN=1; CLK_CORE_MHZ=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;
    --impl) IMPL=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;
    --overconstrain-ns) OC_GIVEN=1; OC=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;
    --b-place) BPLACE=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;
    --resume-routed) RESUME=1; shift ;;
    *) break ;;
  esac
done
if [ $# -lt 1 ]; then
  echo "$USAGE" >&2
  exit 2
fi
IMPL_GIVEN=$IMPL
BPLACE_GIVEN=$BPLACE
# what was BUILT comes from the build's own record, never from this shell (24c follow-up): a
# build option or a JC_* generator input given to a resume is refused here, before any of the
# build's own option checks can read it
if [ "$RESUME" = 1 ]; then
  [ "$CLK_GIVEN" = 0 ] && [ -z "$IMPL_GIVEN" ] && [ "$OC_GIVEN" = 0 ] && [ -z "$BPLACE_GIVEN" ] \
    || { echo "JCCARD_FAIL --resume-routed takes no --clk-mhz/--impl/--overconstrain-ns/--b-place: the build's PROVENANCE.txt decides"; exit 2; }
  for v in JC_A_TILED JC_A_CLK_SPLIT JC_A_LEVERS JC_B_LEVERS JC_B_NB_ENG JC_SWG_LEVERS JC_NORM_LEVERS JC_BW_LEVERS JC_CW_LEVERS JC_AH_LEVERS JC_BG_LEVERS JC_TP_LEVERS JC_TP_LINK JC_C_LEVERS JC_NFUSE_LEVERS JC_XDIRECT_LEVERS JC_AUR_SHCNT JC_AUR_CBPERIOD JC_APREF_LEVERS JC_TOK_CONT JC_SYSMON JC_IDLE_PWR JC_GT_PD JC_HBM_SR JC_LINK_REFCLK JC_LINK_RATE JC_CLK_CORE_MHZ; do
    [ -z "${!v:-}" ] || { echo "JCCARD_FAIL --resume-routed with $v set: the build's stamp and PROVENANCE.txt decide, not this environment"; exit 2; }
  done
fi
if [ "${JC_A_CLK_SPLIT:-0}" = 1 ]; then
  case "$IMPL" in
    ''|explore) IMPL=explore ;;
    *) echo "JCCARD_FAIL --impl '$IMPL' with JC_A_CLK_SPLIT=1: split builds use explore only (the a450 gate's directives)"; exit 2 ;;
  esac
fi
IMPL=${IMPL:-default}
if [ "${JC_B_LEVERS:-0}" = 1 ]; then
  case "$BPLACE" in
    # without the split the default stays as given, so the JC_B_LEVERS lines below (needs
    # JC_A_TILED, needs JC_A_CLK_SPLIT) refuse by their own names
    '') [ "${JC_A_CLK_SPLIT:-0}" = 1 ] && BPLACE=slr0 ;;
    slr1) echo "JCCARD_FAIL --b-place slr1 with JC_B_LEVERS=1: the levers card places B in SLR0 (spec rev 4 section 2.8; B in SLR1 is rejected)"; exit 2 ;;
  esac
fi
BPLACE=${BPLACE:-slr1}
case "$BPLACE" in slr1|slr0) ;; *) echo "JCCARD_FAIL --b-place takes slr1 or slr0, got '$BPLACE'"; exit 2 ;; esac
if [ "$BPLACE" = slr0 ] && [ "${JC_A_CLK_SPLIT:-0}" != 1 ]; then
  echo "JCCARD_FAIL --b-place slr0 needs JC_A_CLK_SPLIT=1 (B's columns come from the A tile pblocks)"; exit 2
fi
if [ "$OC" != none ]; then
  echo "$OC" | grep -qE '^[0-9]+\.[0-9]+$' \
    || { echo "JCCARD_FAIL --overconstrain-ns takes a period in ns, e.g. 2.15"; exit 2; }
  # m4 (fix round 1): the N.N regex above accepts "0.0" and other non-positive values
  # that still match the format; refuse those here too, before Vivado launches, rather
  # than leaving it to build_card.tcl's $ocns <= 0 check after a wasted launch.
  awk -v v="$OC" 'BEGIN{exit !(v+0>0)}' \
    || { echo "JCCARD_FAIL --overconstrain-ns must be a positive period in ns, got $OC"; exit 2; }
  [ "${JC_A_CLK_SPLIT:-0}" = 1 ] \
    || { echo "JCCARD_FAIL --overconstrain-ns needs JC_A_CLK_SPLIT=1 (it constrains aclk_a)"; exit 2; }
fi
case "$IMPL" in default|congestion|explore) ;; *) echo "JCCARD_FAIL --impl '$IMPL' must be default, congestion or explore"; exit 2 ;; esac
case "$IMPL" in
  explore) IMPL_DIRECTIVES=$IMPL_DIRECTIVES_EXPLORE ;;
  congestion) IMPL_DIRECTIVES="opt=ExploreWithRemap place=AltSpreadLogic_high phys_opt=AggressiveExplore route=AggressiveExplore post_route_phys_opt=AggressiveExplore_if_negative" ;;
  *) IMPL_DIRECTIVES="opt=Default place=Default phys_opt=Default route=Default" ;;
esac
if ! [[ "$CLK_CORE_MHZ" =~ ^[0-9]+$ ]] || [ "$CLK_CORE_MHZ" -lt 50 ] || [ "$CLK_CORE_MHZ" -gt 250 ]; then
  echo "JCCARD_FAIL --clk-mhz '$CLK_CORE_MHZ' must be an integer in 50..250" 
  exit 2
fi
ROOT=$1
PART=${2:-xcvu35p-fsvh2104-2L-e}
ALLOW_NEG=${3:-}
if [ -n "$ALLOW_NEG" ] && [ "$ALLOW_NEG" != "allow_neg" ]; then
  echo "$USAGE" >&2
  exit 2
fi

jccard_fail() {
  echo "JCCARD_FAIL $1"
  exit 1
}

# 2026-12-04 (pcont review M8): the tok loop's CONTINUE check line, gated like SYSMON's census
# below: anchored, the exact line for what PROVENANCE.txt says was built (jc_tok_cont=1: every
# module bound 1; anything else: JC_TOK_CONT=0 with no module bound 1), and AFTER this run's
# nonce. build_card.tcl's jcc_fail already stops a wrong trace before JCCARD_DONE; this makes
# the verdict not depend on every build_card path reaching that block.
# A resumed build (--resume-routed, $4 = 1) never runs build_card.tcl's lever block (no synthesis
# log to read generics from); its resume branch prints JCCARD_TOK_CONT_RESUMED JC_TOK_CONT=<stamp>
# instead, and that is what is gated then: the stamp must say what PROVENANCE.txt says.
# $1 the build log, $2 the line number of this run's JCCARD_NONCE, $3 PROVENANCE.txt, $4 RESUME.
jccard_tok_cont_gate() {
  local want pat line tag=JCCARD_TOK_CONT_OK
  if [ "$(sed -n 's/^jc_tok_cont=//p' "$3" | head -1)" = 1 ]; then
    want=1
    pat='^JCCARD_TOK_CONT_OK JC_TOK_CONT=1 jc_tok_top\.TOK_CONTINUE=1 tok_loop_fsm\.CONTINUE=1 tok_loop_regs\.CONTINUE=1$'
  else
    want=0
    pat='^JCCARD_TOK_CONT_OK JC_TOK_CONT=0( [a-z_]+\.[A-Z_]+=0)*$'
  fi
  if [ "${4:-0}" = 1 ]; then
    tag=JCCARD_TOK_CONT_RESUMED
    pat="^JCCARD_TOK_CONT_RESUMED JC_TOK_CONT=$want \\(resume: "
  fi
  line=$(grep -nE "$pat" "$1" | awk -F: -v n="$2" '$1 > n { print $1; exit }')
  if [ -z "$line" ]; then
    echo "JCCARD_FAIL no $tag JC_TOK_CONT=$want after this run's nonce in $1"
    return 1
  fi
  echo "JCCARD_TOK_CONT_CHECKED $(sed -n "${line}p" "$1")"
}

# ---- I4: the root must live on the project's build-root tree, never /tmp or
#      anywhere else (CLAUDE.md: "nothing expensive under /tmp"; every other fk33
#      build's root, swap guard and results sit under /mnt/storage/fk33_builds/,
#      and this one is no exception). --allow-scratch-root exists for this
#      script's own tests, which must use a scratch directory, never a real build
#      root. --------------------------------------------------------------------
case "$ROOT" in
  /mnt/storage/fk33_builds/*) ;;
  *)
    if [ "$ALLOW_SCRATCH_ROOT" != 1 ]; then
      jccard_fail "root $ROOT is not under /mnt/storage/fk33_builds/ (pass --allow-scratch-root to override, for a test or a dry run only)"
    fi
    ;;
esac

# ---- minor 7: the part is pinned to the silicon in hand unless told otherwise. ----
if [ "$PART" != "xcvu35p-fsvh2104-2L-e" ] && [ "$ALLOW_OTHER_PART" != 1 ]; then
  jccard_fail "part $PART is not xcvu35p-fsvh2104-2L-e (pass --allow-other-part to build for a different part)"
fi

# ---- I3: refuse a root that already exists and is not empty. A stale build.log
#      left in a reused root can otherwise read as JCCARD_DONE when Vivado never
#      starts this run at all (the nonce gate below is the second line of defence;
#      this is the first -- never let it happen in the first place). ---------------
if [ "$RESUME" = 1 ]; then
  # a resume needs the build's own routed checkpoint, generated BD stamp and provenance; its
  # log, source tree and record are new files named by this run's unit (below), so the root's
  # existing contents are not reused as this run's evidence
  RESUME_DCP="$ROOT/proj/jc_card_routed.dcp"
  RESUME_STAMP="$ROOT/src/hw/jc/card/jc_card_bd.tcl"
  [ -s "$RESUME_DCP" ] || jccard_fail "--resume-routed: no routed checkpoint $RESUME_DCP"
  [ -s "$RESUME_STAMP" ] || jccard_fail "--resume-routed: no generated BD stamp $RESUME_STAMP"
  [ -s "$ROOT/PROVENANCE.txt" ] || jccard_fail "--resume-routed: no $ROOT/PROVENANCE.txt"
  RESUME_CLK=$(sed -n 's/^clk_core_mhz=//p' "$ROOT/PROVENANCE.txt" | head -1)
  [[ "$RESUME_CLK" =~ ^[0-9]+$ ]] || jccard_fail "--resume-routed: no clk_core_mhz in $ROOT/PROVENANCE.txt"
  CLK_CORE_MHZ=$RESUME_CLK
  RESUME_BLEV=$(sed -n 's/^#[[:space:]]*env[[:space:]]*JC_B_LEVERS[[:space:]]*=[[:space:]]*//p' "$RESUME_STAMP" | head -1)
  RESUME_SHA=$(sha256sum "$RESUME_DCP" | awk '{print $1}')
  # impl, b_place and overconstrain_ns from PROVENANCE.txt like clk_core_mhz (24c follow-up)
  _prov() { sed -n "s/^$1=//p" "$ROOT/PROVENANCE.txt" | head -1; }
  IMPL=$(_prov impl); IMPL_DIRECTIVES=$(_prov impl_directives); OC=$(_prov overconstrain_ns); BPLACE=$(_prov b_place)
  [ -n "$IMPL" ] && [ -n "$OC" ] && [ -n "$BPLACE" ] || jccard_fail "--resume-routed: impl, overconstrain_ns or b_place missing from $ROOT/PROVENANCE.txt"
  RESUME_STAMP_SHA=$(sha256sum "$RESUME_STAMP" | awk '{print $1}')
  PROV_STAMP_SHA=$(_prov jc_card_bd.tcl_sha256)
  [ -z "$PROV_STAMP_SHA" ] || [ "$PROV_STAMP_SHA" = "$RESUME_STAMP_SHA" ] \
    || jccard_fail "--resume-routed: $RESUME_STAMP sha256 $RESUME_STAMP_SHA is not PROVENANCE.txt's $PROV_STAMP_SHA"
elif [ -e "$ROOT" ] && [ -n "$(ls -A "$ROOT" 2>/dev/null)" ]; then
  jccard_fail "root $ROOT already exists and is not empty; give a fresh root (a stale build.log in a reused root can read as done when Vivado never ran)"
fi

# build 20's four levers off (hw/fk33/results/card_build20_2026-09-24/build12_levers_off.patch),
# re-cut for the tree where gdn_state_store's NWIDE is the top generic B_NWIDE (plan
# 2026-11-23-b-lanes-nwide Task 1): build 20's own patch no longer applies.
PATCH="$REPO/hw/jc/card/levers_off.patch"
# fix round 2: a stub run_capped.sh for tests, honoured by this env override;
# the default is unchanged (the real script). fix round 3, IMPORTANT: a BARE
# `RUN_CAPPED` (e.g. a stray `export RUN_CAPPED=...` left over in a shell)
# must not silently launch the real card build without the 24G cap and the
# 30 GiB swap guard -- that guard exists because of the 2026-08-30 hard hang
# (CLAUDE.md: "THE MEMORY BUDGET IS GLOBAL"). A non-default value is refused
# unless JC_TEST_ALLOW_RUN_CAPPED_OVERRIDE=1 is ALSO set, which only this
# script's own tests set.
RUN_CAPPED_DEFAULT="$REPO/hw/jc/loader/run_capped.sh"
RUN_CAPPED="${RUN_CAPPED:-$RUN_CAPPED_DEFAULT}"
if [ "$RUN_CAPPED" != "$RUN_CAPPED_DEFAULT" ] && [ "${JC_TEST_ALLOW_RUN_CAPPED_OVERRIDE:-}" != 1 ]; then
  jccard_fail "RUN_CAPPED=$RUN_CAPPED overrides the real $RUN_CAPPED_DEFAULT; this is refused unless JC_TEST_ALLOW_RUN_CAPPED_OVERRIDE=1 is also set (test-only: a bare override would launch Vivado with no memory cap and no swap guard)"
fi
# systemd-run resolves a bare executable name against the USER MANAGER's PATH,
# not this shell's, so a bare `vivado` fails under run_capped.sh ("Failed to
# find executable vivado", jcooc27_1, 2026-10-07). Resolve it here, from the
# caller's PATH, before anything is mutated, and pass the absolute path.
VIVADO_BIN=$(command -v vivado 2>/dev/null || true)
if [ -z "$VIVADO_BIN" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    VIVADO_BIN=vivado
  else
    jccard_fail "vivado is not on PATH; source /tools/Xilinx/2023.2/Vivado/2023.2/settings64.sh first"
  fi
fi
MEM_HIGH=24G
SWAP_KILL_BYTES=32212254720   # 30 GiB, the project's standing card-build swap guard
UNIT="jccard_$(date +%s)_$$"
[ "$RESUME" = 1 ] && UNIT="jccard_resume_$(date +%s)_$$"
NONCE="$UNIT"                 # this run's identity, printed first by build_card.tcl
SRC="$ROOT/src"
PROJDIR="$ROOT/proj"
RESULTS="$ROOT/results"
BUILD_LOG="$ROOT/build.log"
if [ "$RESUME" = 1 ]; then
  SRC="$ROOT/resume_src_$UNIT"
  BUILD_LOG="$ROOT/resume_$UNIT.log"
  echo "JCCARD_RESUMED_FROM $RESUME_DCP $RESUME_SHA"
  # the built configuration, from the build's PROVENANCE.txt (the environment echo lines of a
  # build are not printed for a resume: they would describe this shell, not the build)
  echo "JCCARD_RESUME_BUILD $(for k in head jc_a_tiled jc_a_clk_split jc_a_levers jc_b_levers jc_b_nb_eng b_place impl overconstrain_ns clk_core_mhz aclk_a_mhz bclk_mhz; do printf '%s=%s ' "$k" "$(_prov "$k")"; done)(PROVENANCE.txt)"
  echo "JCCARD_RESUME_PLAN dcp=$RESUME_DCP stamp=$RESUME_STAMP jc_b_levers=${RESUME_BLEV:-(none)} clk_core_mhz=$CLK_CORE_MHZ src=$SRC (git archive HEAD) log=$BUILD_LOG checks=post-route(link_exc,a450_start,b_bcdc,bus_skew,report_cdc+B scan,route_status,WNS/WHS,WNS_CLK,bscan) then write_bitstream+ltx+reports, sentinel JCCARD_DONE after this nonce"
fi

# ---- I5 (print only; the budget itself is a read, never a refusal): state the
#      memory numbers out loud before doing anything, exactly as CLAUDE.md's THE
#      MEMORY BUDGET IS GLOBAL section requires of every Vivado dispatch. ---------
MEMAVAIL=$(awk '/^MemAvailable:/{print $2*1024}' /proc/meminfo 2>/dev/null || echo "")
SWAPFREE=$(awk '/^SwapFree:/{print $2*1024}' /proc/meminfo 2>/dev/null || echo "")

echo "JCCARD_RUN root=$ROOT part=$PART clk_core_mhz=$CLK_CORE_MHZ mem_high=$MEM_HIGH swap_kill_bytes=$SWAP_KILL_BYTES allow_neg=${ALLOW_NEG:-no} nonce=$NONCE"
# the link's two generator inputs (plan 2026-11-04 Task 7): they reach gen_jc_card.py through
# this environment and are stamped into jc_card_bd.tcl; build_card.tcl reads JC_LINK_REFCLK
# from that stamp (systemd-run --user does not pass this environment on to Vivado).
[ "$RESUME" = 1 ] || echo "JCCARD_LINK_ENV JC_LINK_REFCLK=${JC_LINK_REFCLK:-(unset)} JC_LINK_RATE=${JC_LINK_RATE:-(unset)}"
# the a450 tiled A (plan 2026-11-12 Tasks 8-9): generator inputs like the two above
[ "$RESUME" = 1 ] || echo "JCCARD_A_ENV JC_A_TILED=${JC_A_TILED:-(unset)} JC_A_CLK_SPLIT=${JC_A_CLK_SPLIT:-(unset)}"
# plan 2026-11-17-a-job-overhead: unit A's F1-F3 (FK33_A_LEVERS=1 for gen_fk33_card.py,
# CONFIG.A_X_WIDE on the engine); needs the tiled A
[ "$RESUME" = 1 ] || echo "JCCARD_A_LEVERS JC_A_LEVERS=${JC_A_LEVERS:-(unset)}"
case "${JC_A_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_A_LEVERS=${JC_A_LEVERS} is 0 or 1" ;; esac
if [ "${JC_A_LEVERS:-0}" = 1 ] && [ "${JC_A_TILED:-0}" != 1 ]; then
  jccard_fail "JC_A_LEVERS=1 needs JC_A_TILED=1 (F3's x group port exists in the tiled A only)"
fi
# plan 2026-11-23-b-lanes-nwide: B at 16 lanes with wide narrow movers (FK33_B_LEVERS=1
# for gen_fk33_card.py: B_RECUR_LANES=16, B_NWIDE=true); built on the tiled card only
[ "$RESUME" = 1 ] || echo "JCCARD_B_LEVERS JC_B_LEVERS=${JC_B_LEVERS:-(unset)}"
case "${JC_B_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_B_LEVERS=${JC_B_LEVERS} is 0 or 1" ;; esac
if [ "${JC_B_LEVERS:-0}" = 1 ] && [ "${JC_A_TILED:-0}" != 1 ]; then
  jccard_fail "JC_B_LEVERS=1 needs JC_A_TILED=1 (the B levers are built on the tiled card only)"
fi
# Task 16 (R31): the split B runs on aclk_a and bclk (clk_wiz_a), so the A clock split too;
# checked after the two above so their messages stand.  JC_B_NB_ENG: lever H's head engines,
# 1 under the switch (default 1; 3 is retired for this card by spec rev 4 section 2.8 and
# refused by name, Task 21); FK33_B_NB_ENG for gen_fk33_card.py.
if [ "${JC_B_LEVERS:-0}" = 1 ] && [ "${JC_A_CLK_SPLIT:-0}" != 1 ]; then
  jccard_fail "JC_B_LEVERS=1 needs JC_A_CLK_SPLIT=1 (the split B runs on aclk_a and bclk, from clk_wiz_a)"
fi
JC_B_NB_ENG_EFF=
if [ "${JC_B_LEVERS:-0}" = 1 ]; then
  JC_B_NB_ENG_EFF=${JC_B_NB_ENG:-1}
  case "$JC_B_NB_ENG_EFF" in
    1) ;;
    3) jccard_fail "JC_B_NB_ENG=3 is retired on the levers card (spec rev 4 section 2.8): NB_ENG 1 only" ;;
    *) jccard_fail "JC_B_NB_ENG=${JC_B_NB_ENG_EFF} is not 1 (the levers card's only engine count)" ;;
  esac
  echo "JCCARD_B_NB_ENG $JC_B_NB_ENG_EFF"
elif [ -n "${JC_B_NB_ENG:-}" ]; then
  jccard_fail "JC_B_NB_ENG=${JC_B_NB_ENG} needs JC_B_LEVERS=1"
fi
# spec 2026-12-01-jc-swiglu-wide-design: the SwiGLU on the group ports (FK33_SWG_LEVERS=1 for
# gen_fk33_card.py: SWG_WIDE=true, SWG_LANES=8); built on the levers card only
[ "$RESUME" = 1 ] || echo "JCCARD_SWG_LEVERS JC_SWG_LEVERS=${JC_SWG_LEVERS:-(unset)}"
case "${JC_SWG_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_SWG_LEVERS=${JC_SWG_LEVERS} is 0 or 1" ;; esac
if [ "${JC_SWG_LEVERS:-0}" = 1 ] && [ "${JC_B_LEVERS:-0}" != 1 ]; then
  jccard_fail "JC_SWG_LEVERS=1 needs JC_B_LEVERS=1 (the SwiGLU lever is built on the levers card only)"
fi
if [ "${JC_SWG_LEVERS:-0}" = 1 ]; then
  echo "JCCARD_SWG_PLAN generics=SWG_WIDE:1,SWG_LANES:8 check=every_occurrence(refuse) swiglu_mem=LANES:8,WIDE_IO:1"
fi
# spec 2026-12-02-jc-norm-wide-design: the norm on the group ports (FK33_NORM_LEVERS=1 for
# gen_fk33_card.py: NORM_WIDE=true, NORM_LANES=8); built on top of the SwiGLU lever
[ "$RESUME" = 1 ] || echo "JCCARD_NORM_LEVERS JC_NORM_LEVERS=${JC_NORM_LEVERS:-(unset)}"
case "${JC_NORM_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_NORM_LEVERS=${JC_NORM_LEVERS} is 0 or 1" ;; esac
if [ "${JC_NORM_LEVERS:-0}" = 1 ] && [ "${JC_SWG_LEVERS:-0}" != 1 ]; then
  jccard_fail "JC_NORM_LEVERS=1 needs JC_SWG_LEVERS=1 (the norm lever is built on top of the SwiGLU lever)"
fi
if [ "${JC_NORM_LEVERS:-0}" = 1 ]; then
  echo "JCCARD_NORM_PLAN generics=NORM_WIDE:1,NORM_LANES:8 check=every_occurrence(refuse) rmsnorm_bf_mem=LANES:8,WIDE_IO:1"
fi
# plan 2026-12-02-jc-n1-levers Task 16: the N1 levers, one knob each, each built on top of the
# norm lever.  BW: unit B's adapter on the group ports (FK33_BW_LEVERS=1: B_GRP_WIDE=true).
# CW: unit C's (FK33_CW_LEVERS=1: C_GRP_WIDE=true).  AH: A's descriptor shape check by
# bit-serial search (the engine cell's CONFIG.SHAPE_FAST, set by gen_jc_card.py's BD tcl).
# plan 2026-12-02-jc-n2-b-movers Task 12: BG, unit B's background state movers
# (FK33_BG_LEVERS=1: B_BG_MOVE=true), the same shape, built on the N1 card (the norm lever).
for _n1 in BW CW AH BG; do
  _v="JC_${_n1}_LEVERS"
  [ "$RESUME" = 1 ] || echo "JCCARD_${_n1}_LEVERS $_v=${!_v:-(unset)}"
  case "${!_v:-0}" in 0|1) ;; *) jccard_fail "$_v=${!_v} is 0 or 1" ;; esac
  if [ "${!_v:-0}" = 1 ] && [ "${JC_NORM_LEVERS:-0}" != 1 ]; then
    jccard_fail "$_v=1 needs JC_NORM_LEVERS=1 (the N1 levers are built on top of the norm lever)"
  fi
done
# plan 2026-12-03-jc-tp-phase1 Task 14: TP, phase 1's single-die emulation (FK33_TP_LEVERS=1:
# TP_RES3=true TP_EMU=true at FK33_MODEL=QWEN38_27B_TP2, the TP die's half shape), built on the N2
# card.  A TP card runs ONLY a TP program (gen_layer_program --tp-emu) and its numerics are judged
# by the spec's section 14 gate, not by bit identity with PP.
[ "$RESUME" = 1 ] || echo "JCCARD_TP_LEVERS JC_TP_LEVERS=${JC_TP_LEVERS:-(unset)}"
case "${JC_TP_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_TP_LEVERS=${JC_TP_LEVERS} is 0 or 1" ;; esac
if [ "${JC_TP_LEVERS:-0}" = 1 ] && [ "${JC_BG_LEVERS:-0}" != 1 ]; then
  jccard_fail "JC_TP_LEVERS=1 needs JC_BG_LEVERS=1 (the TP phase 1 lever is built on top of the N2 card)"
fi
FK33_MODEL_EFF=QWEN38_27B
if [ "${JC_TP_LEVERS:-0}" = 1 ]; then
  # The 2026-12-03 refusal of a real TP build is REMOVED (2026-12-05, tp1 ledger): the card
  # now takes the TP program (A_N_JOBS 612 from gen_fk33_card.py TP_A_N_JOBS; the seam's
  # windows 1024 steps and CAP_TP from gen_jc_card.py seam_tp_lines, read back in the BD) and
  # the die images exist (pack_model_fk33.py --tp-emu-from, tp_pack.py --gdn-const; the
  # program from gen_layer_program.py --shape 27b_tp2 --tp-emu with the TP manifest).
  FK33_MODEL_EFF=QWEN38_27B_TP2
  if [ "${JC_TP_LINK:-0}" != 1 ]; then
    echo "JCCARD_TP_PLAN model=QWEN38_27B_TP2 generics=TP_RES3:1,TP_EMU:1,A_N_JOBS:612 seam=DESC_WORDS:8192,REL_ENT:1024,CAP_TP:1 check=every_occurrence(refuse) seq_vec_res=RES3:1"
  fi
fi
# plan 2026-12-05-jc-tp-phase3 Task 7: TP phase 3, the card link (FK33_TP_LINK=1: TP_LINK=true
# INSTEAD OF TP_EMU on the half shape; eight Aurora 64B66B cores on GT channels 0..14 even, the
# card link wrapper rtl/tp_card_link.vhd; tok_loop without its link).  Needs JC_TP_LEVERS=1 and
# clk_core >= 50 MHz (2026-12-05 floor ruling, was 166: the RX lane FIFO depth guarantee in
# rtl/tp_card_link.vhd, DERIVED minimum 4 MHz, floor at the lowest clock the backlog bench measured;
# the same as the 50..250 bound above, kept so a wider range cannot drop it).  A phase 3 card runs ONLY a phase 3 program
# (gen_layer_program --tp-die d; pl_open refuses the rest by CAPS_FLAGS bit 9).
[ "$RESUME" = 1 ] || echo "JCCARD_TP_LINK JC_TP_LINK=${JC_TP_LINK:-(unset)}"
case "${JC_TP_LINK:-0}" in 0|1) ;; *) jccard_fail "JC_TP_LINK=${JC_TP_LINK} is 0 or 1" ;; esac
if [ "${JC_TP_LINK:-0}" = 1 ]; then
  [ "${JC_TP_LEVERS:-0}" = 1 ] || jccard_fail "JC_TP_LINK=1 needs JC_TP_LEVERS=1 (the phase 3 card is the TP die's half shape with TP_RES3)"
  [ "$CLK_CORE_MHZ" -ge 50 ] || jccard_fail "JC_TP_LINK=1 needs clk_core >= 50 MHz (got $CLK_CORE_MHZ): the lowest clock the RX lane FIFO backlog bench measured (tb_tp_card_link BKLOG)"
  echo "JCCARD_TP_LINK_PLAN model=QWEN38_27B_TP2 generics=TP_RES3:1,TP_LINK:1,TP_EMU:absent,A_N_JOBS:612 seam=DESC_WORDS:8192,REL_ENT:1024,CAP_TP:1,CAP_TP3:1 aurora=8 channels=0,2,4,6,8,10,12,14 tok=HAS_LINK:false check=every_occurrence(refuse)"
fi
# 2026-12-08 (c-levers): unit C's sweep levers and the C hang word (FK33_C_LEVERS=1:
# C_SWEEP_PIPE=true, C_SCORE_EARLY=false, C_SCORE_HDR_TREE=1, C_DBG_WIN=true on the card top).
# 0/1, independent of every other lever.  build_card.tcl refuses the build unless every
# attn_block elaboration binds SWEEP_PIPE/SCORE_EARLY/SCORE_HDR_TREE as stated, every
# attn_score_q12 binds HDR_TREE to the same tree, and the card top binds C_DBG_WIN.
[ "$RESUME" = 1 ] || echo "JCCARD_C_LEVERS JC_C_LEVERS=${JC_C_LEVERS:-(unset)}"
case "${JC_C_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_C_LEVERS=${JC_C_LEVERS} is 0 or 1" ;; esac
if [ "${JC_C_LEVERS:-0}" = 1 ]; then
  echo "JCCARD_C_PLAN generics=C_SWEEP_PIPE:1,C_SCORE_EARLY:0,C_SCORE_HDR_TREE:1,C_DBG_WIN:1 check=every_occurrence(refuse) attn_block=SWEEP_PIPE:1,SCORE_EARLY:0,SCORE_HDR_TREE:1 attn_score_q12=HDR_TREE:1 hang_word=R_X@CAPS_EMBD(10 halfwords)"
fi
# 2026-12-09 (norm-fuse, docs/2026-12-09_norm-fuse.md): the norm's sum of squares taken as x is
# loaded, so rmsnorm_bf_mem skips its pass 1 (FK33_NFUSE_LEVERS=1: NORM_FUSE=true on the card top).
# 0/1, needs JC_NORM_LEVERS=1.  build_card.tcl refuses the build unless the card top binds
# NORM_FUSE and every rmsnorm_bf_mem elaboration binds FUSE_SSQ as stated.
[ "$RESUME" = 1 ] || echo "JCCARD_NFUSE_LEVERS JC_NFUSE_LEVERS=${JC_NFUSE_LEVERS:-(unset)}"
case "${JC_NFUSE_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_NFUSE_LEVERS=${JC_NFUSE_LEVERS} is 0 or 1" ;; esac
if [ "${JC_NFUSE_LEVERS:-0}" = 1 ]; then
  [ "${JC_NORM_LEVERS:-0}" = 1 ] || jccard_fail "JC_NFUSE_LEVERS=1 needs JC_NORM_LEVERS=1: the norm fuse lever is built on top of the norm lever"
  echo "JCCARD_NFUSE_PLAN generics=NORM_FUSE:1 check=every_occurrence(refuse) rmsnorm_bf_mem=FUSE_SSQ:1"
fi
# 2026-12-09 (xdirect, docs/2026-12-09_xdirect.md): a FLG_X_TAP step (norm, SwiGLU) also writes
# A's x memory as it writes its region; its consumer keeps x (FK33_XDIRECT_LEVERS=1: A_X_TAP=true
# on the card top, rtl/a_io.vhd).  0/1, needs JC_A_LEVERS=1.  build_card.tcl refuses the build
# unless the card top and every a_io bind A_X_TAP as stated and, under the lever, the netlist's
# region-file banks and A's x memory all keep live write enables.  The program must be generated
# with --x-keep --x-tap norm_swg.
[ "$RESUME" = 1 ] || echo "JCCARD_XDIRECT_LEVERS JC_XDIRECT_LEVERS=${JC_XDIRECT_LEVERS:-(unset)}"
case "${JC_XDIRECT_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_XDIRECT_LEVERS=${JC_XDIRECT_LEVERS} is 0 or 1" ;; esac
if [ "${JC_XDIRECT_LEVERS:-0}" = 1 ]; then
  [ "${JC_A_LEVERS:-0}" = 1 ] || jccard_fail "JC_XDIRECT_LEVERS=1 needs JC_A_LEVERS=1: x direct is built on the A levers (A_X_KEEP, A_X_WIDE)"
  echo "JCCARD_XDIRECT_PLAN generics=A_X_TAP:1 check=every_occurrence(refuse) a_io=A_X_TAP:1 we_census=regmem,xmem(refuse) program=--x-keep --x-tap norm_swg"
fi
# 2026-12-10 (link-rxinit, docs/debugging/2026-12-10_tp-rx-reinit.md): the TP cores' RX block-sync
# window SH_CNT_MAX, 60000 as generated, n under JC_AUR_SHCNT=n (64 <= n < 60000; unset = off).
# No RTL: build_card.tcl patches the literal in the eight generated wrappers after generate_target
# and refuses the build unless every IP synthesis run read the patched file (hw/jc/link/aurora_shcnt.tcl).
[ "$RESUME" = 1 ] || echo "JCCARD_AUR_SHCNT JC_AUR_SHCNT=${JC_AUR_SHCNT:-(unset)}"
if [ -n "${JC_AUR_SHCNT:-}" ]; then
  case "$JC_AUR_SHCNT" in ''|*[!0-9]*|0*) jccard_fail "JC_AUR_SHCNT=${JC_AUR_SHCNT} is a decimal integer 64..59999" ;; esac
  { [ "$JC_AUR_SHCNT" -ge 64 ] && [ "$JC_AUR_SHCNT" -lt 60000 ]; } || jccard_fail "JC_AUR_SHCNT=${JC_AUR_SHCNT} outside 64..59999"
  [ "${JC_TP_LINK:-0}" = 1 ] || jccard_fail "JC_AUR_SHCNT needs JC_TP_LINK=1: it patches the eight TP link cores"
  echo "JCCARD_AUR_SHCNT_PLAN SH_CNT_MAX=${JC_AUR_SHCNT} cores=aurtp0..7 check=patched_after_generate,verified_after_ip_synth(refuse) ip_cache=disabled"
fi
# JC_AUR_CBPERIOD (2026-12-10, the same record): the TP cores' TX PERIODIC_CB_COUNT, 163839 as
# generated, n under JC_AUR_CBPERIOD=n (6080 <= n < 163839; unset = off).  Same patch and checks.
[ "$RESUME" = 1 ] || echo "JCCARD_AUR_CBPERIOD JC_AUR_CBPERIOD=${JC_AUR_CBPERIOD:-(unset)}"
if [ -n "${JC_AUR_CBPERIOD:-}" ]; then
  case "$JC_AUR_CBPERIOD" in ''|*[!0-9]*|0*) jccard_fail "JC_AUR_CBPERIOD=${JC_AUR_CBPERIOD} is a decimal integer 6080..163838" ;; esac
  { [ "$JC_AUR_CBPERIOD" -ge 6080 ] && [ "$JC_AUR_CBPERIOD" -lt 163839 ]; } || jccard_fail "JC_AUR_CBPERIOD=${JC_AUR_CBPERIOD} outside 6080..163838"
  [ "${JC_TP_LINK:-0}" = 1 ] || jccard_fail "JC_AUR_CBPERIOD needs JC_TP_LINK=1: it patches the eight TP link cores"
  echo "JCCARD_AUR_CBPERIOD_PLAN PERIODIC_CB_COUNT=${JC_AUR_CBPERIOD} cores=aurtp0..7 ip_cache=disabled check=patched_after_generate,verified_after_ip_synth(refuse)"
fi
# 2026-12-10 (a-prefetch, docs/2026-12-10_a-prefetch.md): lever 2, A prepares job n+1 while job n
# runs: the engine cell's CONFIG.DESC_PREFETCH (set by gen_jc_card.py's BD tcl) and the card top's
# A_PREFETCH (FK33_APREF_LEVERS=1: rtl/a_desc_adapter.vhd PTR_SKIP), one lever.  0/1, needs
# JC_A_LEVERS=1 and JC_AH_LEVERS=1.  build_card.tcl refuses the build unless the card top's
# A_PREFETCH, every a_desc_adapter's PTR_SKIP and every matvec_int4_desc_axi's DESC_PREFETCH are
# bound as stated.  No program change.
[ "$RESUME" = 1 ] || echo "JCCARD_APREF_LEVERS JC_APREF_LEVERS=${JC_APREF_LEVERS:-(unset)}"
case "${JC_APREF_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_APREF_LEVERS=${JC_APREF_LEVERS} is 0 or 1" ;; esac
if [ "${JC_APREF_LEVERS:-0}" = 1 ]; then
  [ "${JC_A_LEVERS:-0}" = 1 ] || jccard_fail "JC_APREF_LEVERS=1 needs JC_A_LEVERS=1: the A prefetch was verified on the A levers"
  [ "${JC_AH_LEVERS:-0}" = 1 ] || jccard_fail "JC_APREF_LEVERS=1 needs JC_AH_LEVERS=1: the shadow's shape search is SHAPE_FAST's"
  echo "JCCARD_APREF_PLAN bd=DESC_PREFETCH:true generics=A_PREFETCH:1 check=every_occurrence(refuse) a_desc_adapter=PTR_SKIP:1 matvec_int4_desc_axi=DESC_PREFETCH:1"
fi
# 2026-12-03 (docs/debugging/2026-12-03_jc-loop-prompt-cache-needs-rtl.md): the token loop's
# CONTINUE mode (tok_loop VERSION 2: START_POS, CTRL bit 5, RUN_COUNT; the prompt cache), the
# tok cell's CONFIG.TOK_CONTINUE, set by gen_jc_card.py's BD tcl. Independent of the other levers.
[ "$RESUME" = 1 ] || echo "JCCARD_TOK_CONT JC_TOK_CONT=${JC_TOK_CONT:-(unset)}"
case "${JC_TOK_CONT:-0}" in 0|1) ;; *) jccard_fail "JC_TOK_CONT=${JC_TOK_CONT} is 0 or 1" ;; esac
if [ "${JC_TOK_CONT:-0}" = 1 ]; then
  echo "JCCARD_TC_PLAN bd=TOK_CONTINUE:true check=every_occurrence(refuse) jc_tok_top=TOK_CONTINUE:1 tok_loop_fsm=CONTINUE:1 tok_loop_regs=CONTINUE:1"
fi
# 2026-12-03: JC_SYSMON, the fabric SYSMON readout (gen_jc_card.py: HAS_SYSMON and SM_CLK_MHZ on
# the tok cell, two SYSMONE4 LOCs in the XDC).  0/1, independent of every lever; reaches
# gen_jc_card.py through the environment, build_card.tcl through the BD's GENSTAMP.
[ "$RESUME" = 1 ] || echo "JCCARD_SYSMON JC_SYSMON=${JC_SYSMON:-(unset)}"
case "${JC_SYSMON:-0}" in 0|1) ;; *) jccard_fail "JC_SYSMON=${JC_SYSMON} is 0 or 1" ;; esac
if [ "${JC_SYSMON:-0}" = 1 ]; then
  echo "JCCARD_SYSMON_PLAN bd=HAS_SYSMON:true,SM_CLK_MHZ:$CLK_CORE_MHZ xdc=u_sm0:SYSMONE4_X0Y0,u_sm1:SYSMONE4_X0Y1 check=census(SYSMONE4==2,refuse) page=0x2F000"
fi
# 2026-12-03: the idle-power knobs (spec 2026-12-03-jc-idle-power-design section 3; gen_jc_card.py
# JC_IDLE_PWR / JC_GT_PD / JC_HBM_SR). Each 0/1; JC_IDLE_PWR needs JC_B_LEVERS=1 and JC_SYSMON=1,
# JC_GT_PD needs JC_IDLE_PWR=1 (gen_jc_card.py refuses the same, by name).
for _ip in JC_IDLE_PWR JC_GT_PD JC_HBM_SR; do
  [ "$RESUME" = 1 ] || echo "JCCARD_IDLEPWR_KNOB $_ip=${!_ip:-(unset)}"
  case "${!_ip:-0}" in 0|1) ;; *) jccard_fail "$_ip=${!_ip} is 0 or 1" ;; esac
done
if [ "${JC_IDLE_PWR:-0}" = 1 ]; then
  [ "${JC_B_LEVERS:-0}" = 1 ] || jccard_fail "JC_IDLE_PWR=1 needs JC_B_LEVERS=1 (the split card)"
  [ "${JC_SYSMON:-0}" = 1 ] || jccard_fail "JC_IDLE_PWR=1 needs JC_SYSMON=1 (the VCCINT interlock)"
  echo "JCCARD_IDLEPWR_PLAN bd=pwr(jc_pwr_top),twins:clk_wiz_0/clk_out4,clk_wiz_a/clk_out3,clk_wiz_a/clk_out4 check=census(BUFGCE gated by pwr==3,refuse) page=0x21000 NEVER_SLEEP=1"
fi
if [ "${JC_GT_PD:-0}" = 1 ] && [ "${JC_IDLE_PWR:-0}" != 1 ]; then
  jccard_fail "JC_GT_PD=1 needs JC_IDLE_PWR=1"
fi
if [ "${JC_BG_LEVERS:-0}" = 1 ]; then
  echo "JCCARD_BG_PLAN generics=B_BG_MOVE:1 check=every_occurrence(refuse) gdn_bsplit=BG_MOVE:1 gdn_job_seq=BG:1"
fi
if [ "${JC_BW_LEVERS:-0}" = 1 ]; then
  echo "JCCARD_BW_PLAN generics=B_GRP_WIDE:1 check=every_occurrence(refuse) gdn_bsplit=GRP_WIDE:1"
fi
if [ "${JC_CW_LEVERS:-0}" = 1 ]; then
  echo "JCCARD_CW_PLAN generics=C_GRP_WIDE:1 check=every_occurrence(refuse)"
fi
if [ "${JC_AH_LEVERS:-0}" = 1 ]; then
  echo "JCCARD_AH_PLAN bd=SHAPE_FAST:true check=every_occurrence(refuse) matvec_int4_desc_axi=SHAPE_FAST:1"
fi
# aclk_a / bclk (spec rev 4 section 2.8): 400/200 under JC_B_LEVERS=1, 450/225 otherwise;
# read from gen_jc_card.py (aclk_a_mhz, bclk_mhz), the one place they are set
ACLK_A_MHZ_EFF=; BCLK_MHZ_EFF=
if [ "${JC_A_CLK_SPLIT:-0}" = 1 ]; then
  read -r ACLK_A_MHZ_EFF BCLK_MHZ_EFF < <(cd "$REPO" && python3 -c \
    'import sys; sys.path.insert(0, "hw/jc/card"); import gen_jc_card as G; print(G.aclk_a_mhz(), G.bclk_mhz())') \
    || jccard_fail "gen_jc_card.py aclk_a_mhz/bclk_mhz"
  [ "${JC_B_LEVERS:-0}" = 1 ] || BCLK_MHZ_EFF=none
  echo "JCCARD_CLOCKS aclk_a_mhz=$ACLK_A_MHZ_EFF bclk_mhz=$BCLK_MHZ_EFF"
fi
echo "JCCARD_IMPL_DIRECTIVES impl=$IMPL $IMPL_DIRECTIVES"
echo "JCCARD_OVERCONSTRAIN ns=$OC"
echo "JCCARD_B_PLACE b_place=$BPLACE"
# a450 Task 9b: what build_card.tcl does under the split, stated before it runs (it prints
# JCCARD_A450_PBLOCKS after placement and JCCARD_CDC_A450 after report_cdc)
if [ "${JC_A_CLK_SPLIT:-0}" = 1 ]; then
  if [ "${JC_B_LEVERS:-0}" = 1 ]; then
    echo "JCCARD_A450_PLAN floorplan=a450_pblocks(24 tiles)+a450_ip_pblocks(a450_ip_chains_bsplit, 12 IP cells) verify=post_place(refuse) cdc=a450_cdc_rules+jccard_a450_rules+b225_cdc_rules(CDC-10 refused) uctr=job_cycles_only_on_clk_core dfetch=clk_core+d_cdc start_readback=a450_start_readback(refuse)"
    # Task 21: the B levers' own checks, stated before Vivado runs
    echo "JCCARD_B_PLAN generics=NWIDE:on,RECUR_LANES:16,NB_ENG:$JC_B_NB_ENG_EFF,CLK_SPLIT:on clocks=aclk_a:2.500ns,bclk:5.000ns(refuse) b_cdc=b225_cdc+b225_cdc_readback+b225_cdc_rules(JCCARD_B_CDC_UNEXPECTED,refuse) wns=JCCARD_WNS_CLK(clk_core,aclk_a,bclk;refuse<0) b_place=$BPLACE"
    # Task 24b: the X6/X7 A pblocks made hard after B's pblock nests them (the gate's -ip-hard)
    echo "JCCARD_IP_HARD_PLAN ip_hard=x6,x7 (IS_SOFT 0 on pb_a450_x6 / pb_a450_ip_x7 after jcc_b_pblock; refused unless read back)"
  else
    echo "JCCARD_A450_PLAN floorplan=a450_pblocks(24 tiles)+a450_ip_pblocks(10 IP cells) verify=post_place(refuse) cdc=a450_cdc_rules+jccard_a450_rules(CDC-10 refused) uctr=job_cycles_only_on_clk_core dfetch=clk_core+d_cdc start_readback=a450_start_readback(refuse)"
  fi
fi
echo "JCCARD_MEMORY_BUDGET MemAvailable=$MEMAVAIL SwapFree=$SWAPFREE requested_cap=$MEM_HIGH swap_kill=$SWAP_KILL_BYTES run_capped=$RUN_CAPPED vivado=$VIVADO_BIN"

# ---- fix round 2, CRITICAL: run() now ONLY PRINTS. The original version
# executed "$@" here AND the caller then executed the same command AGAIN in
# its own `if [ "$DRY_RUN" != 1 ]` block -- so every real (non-dry) run
# double-executed every step that used `run`: `git apply` twice (the second
# fails outright), both generators once in THIS SCRIPT'S OWN CALLER'S CWD
# (via run()'s unguarded "$@", with no `cd "$SRC"` at all -- a real
# invocation from the repo root would have overwritten the LIVE repo's
# hw/fk33/rtl/fk33_card.vhd, hw/jc/card/jc_card_bd.tcl/.xdc/jc_card_top.vhd
# with the 27B regeneration) and once more, correctly, in the companion
# block, and Vivado launched twice under one unit name. Every command below
# now has EXACTLY ONE execution site, inside the single `if/else` that both
# prints (via `run`, for an accurate --dry-run transcript) and, in the real
# branch only, executes.
run() {
  printf '+'; printf ' %q' "$@"; printf '\n'
}

# ---- 1. the tracked tree -----------------------------------------------------------
if [ "$DRY_RUN" = 1 ]; then
  echo "+ mkdir -p $SRC"
  echo "+ git -C $REPO archive HEAD | tar -x -C $SRC"
else
  mkdir -p "$SRC" || jccard_fail "mkdir $SRC"
  git -C "$REPO" archive HEAD | tar -x -C "$SRC" \
    || jccard_fail "git archive HEAD into $SRC"
fi

# ---- 2-4 are a build's: under --resume-routed there is no synthesis, so no patch and no
#      generator; the resume's own record is written instead (the else-branch below) -----
if [ "$RESUME" != 1 ]; then
# ---- 2. the levers patch, refusing on anything but a clean apply -------------------
if [ "$DRY_RUN" = 1 ]; then
  run git -C "$SRC" apply --check "$PATCH"
  run git -C "$SRC" apply "$PATCH"
else
  run git -C "$SRC" apply --check "$PATCH"
  git -C "$SRC" apply --check "$PATCH" \
    || jccard_fail "levers_off.patch does not apply cleanly to $SRC"
  run git -C "$SRC" apply "$PATCH"
  git -C "$SRC" apply "$PATCH" \
    || jccard_fail "levers_off.patch apply (after a clean --check) at $SRC"
fi

# ---- 3. provenance: HEAD and the patch's sha256 (the four regenerated files' own
#      sha256 are appended after step 4, once they exist -- minor 8) ---------------
if [ "$DRY_RUN" = 1 ]; then
  run git -C "$REPO" rev-parse HEAD
  run sha256sum "$PATCH"
else
  run git -C "$REPO" rev-parse HEAD
  HEAD_SHA=$(git -C "$REPO" rev-parse HEAD) || jccard_fail "git rev-parse HEAD"
  run sha256sum "$PATCH"
  PATCH_SHA=$(sha256sum "$PATCH" | awk '{print $1}')
  {
    echo "head=$HEAD_SHA"
    echo "patch=$PATCH"
    echo "patch_sha256=$PATCH_SHA"
    echo "part=$PART"
    echo "clk_core_mhz=$CLK_CORE_MHZ"
    echo "nonce=$NONCE"
    echo "jc_link_refclk=${JC_LINK_REFCLK:-(unset)}"
    echo "jc_link_rate=${JC_LINK_RATE:-(unset)}"
    echo "jc_a_tiled=${JC_A_TILED:-(unset)}"
    echo "jc_a_clk_split=${JC_A_CLK_SPLIT:-(unset)}"
    echo "jc_a_levers=${JC_A_LEVERS:-(unset)}"
    echo "jc_b_levers=${JC_B_LEVERS:-(unset)}"
    echo "jc_b_nb_eng=${JC_B_NB_ENG_EFF:-(unset)}"
    echo "jc_swg_levers=${JC_SWG_LEVERS:-(unset)}"
    echo "jc_norm_levers=${JC_NORM_LEVERS:-(unset)}"
    echo "jc_bw_levers=${JC_BW_LEVERS:-(unset)}"
    echo "jc_cw_levers=${JC_CW_LEVERS:-(unset)}"
    echo "jc_ah_levers=${JC_AH_LEVERS:-(unset)}"
    echo "jc_bg_levers=${JC_BG_LEVERS:-(unset)}"
    echo "jc_tp_levers=${JC_TP_LEVERS:-(unset)}"
    echo "jc_tp_link=${JC_TP_LINK:-(unset)}"
    echo "jc_c_levers=${JC_C_LEVERS:-(unset)}"
    echo "jc_nfuse_levers=${JC_NFUSE_LEVERS:-(unset)}"
    echo "jc_xdirect_levers=${JC_XDIRECT_LEVERS:-(unset)}"
    echo "jc_aur_shcnt=${JC_AUR_SHCNT:-(unset)}"
    echo "jc_aur_cbperiod=${JC_AUR_CBPERIOD:-(unset)}"
    echo "jc_apref_levers=${JC_APREF_LEVERS:-(unset)}"
    echo "jc_tok_cont=${JC_TOK_CONT:-(unset)}"
    echo "jc_sysmon=${JC_SYSMON:-(unset)}"
    echo "jc_idle_pwr=${JC_IDLE_PWR:-(unset)}"
    echo "jc_gt_pd=${JC_GT_PD:-(unset)}"
    echo "jc_hbm_sr=${JC_HBM_SR:-(unset)}"
    echo "impl=$IMPL"
    echo "impl_directives=$IMPL_DIRECTIVES"
    echo "overconstrain_ns=$OC"
    echo "b_place=$BPLACE"
    echo "aclk_a_mhz=${ACLK_A_MHZ_EFF:-(unsplit)}"
    echo "bclk_mhz=${BCLK_MHZ_EFF:-(unsplit)}"
  } > "$ROOT/PROVENANCE.txt"
fi

# ---- 4. regenerate the 27B card wrapper and the JC card BD/XDC/top, in $SRC -------
# JC_CARD_ENV (hw/jc/card/gen_jc_card.py), build 27B-1's generics: FK33_A_ROWS_IF
# unset, FK33_C_KV_BLOCK=16, FK33_C_MAXPOS=16384, FK33_MODEL=QWEN38_27B. This makes
# hw/fk33/rtl/fk33_card.vhd's GENSTAMP equal JC_CARD_ENV, which gen_jc_card.py then
# runs IN PLACE (card_is_jc() becomes true) instead of its scratch-copy path.
# Both generators run with cwd=$SRC (never the caller's cwd: each writes its
# output relative to its OWN cwd, not an argument, so the wrong cwd here is
# exactly what would regenerate the LIVE repo's committed files instead).
# JC_A_LEVERS=1 adds FK33_A_LEVERS=1 (gen_jc_card.py's jc_card_env()).
FK33_A_LEVERS_SET=()
[ "${JC_A_LEVERS:-0}" = 1 ] && FK33_A_LEVERS_SET=(FK33_A_LEVERS=1)
# JC_B_LEVERS=1 adds FK33_B_LEVERS=1 and FK33_B_NB_ENG=<JC_B_NB_ENG, default 1>
# (gen_jc_card.py's jc_card_env()).
FK33_B_LEVERS_SET=()
[ "${JC_B_LEVERS:-0}" = 1 ] && FK33_B_LEVERS_SET=(FK33_B_LEVERS=1 FK33_B_NB_ENG="$JC_B_NB_ENG_EFF")
# JC_SWG_LEVERS=1 adds FK33_SWG_LEVERS=1 (gen_jc_card.py's jc_card_env())
FK33_SWG_LEVERS_SET=()
[ "${JC_SWG_LEVERS:-0}" = 1 ] && FK33_SWG_LEVERS_SET=(FK33_SWG_LEVERS=1)
# JC_NORM_LEVERS=1 adds FK33_NORM_LEVERS=1 (gen_jc_card.py's jc_card_env())
FK33_NORM_LEVERS_SET=()
[ "${JC_NORM_LEVERS:-0}" = 1 ] && FK33_NORM_LEVERS_SET=(FK33_NORM_LEVERS=1)
# JC_BW_LEVERS=1 / JC_CW_LEVERS=1 add FK33_BW_LEVERS=1 / FK33_CW_LEVERS=1 (jc_card_env());
# JC_AH_LEVERS reaches gen_jc_card.py through the environment (it is the BD's, not the top's)
FK33_N1_LEVERS_SET=()
[ "${JC_BW_LEVERS:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_BW_LEVERS=1)
[ "${JC_CW_LEVERS:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_CW_LEVERS=1)
# JC_BG_LEVERS=1 adds FK33_BG_LEVERS=1 (plan 2026-12-02-jc-n2-b-movers Task 12)
[ "${JC_BG_LEVERS:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_BG_LEVERS=1)
# JC_TP_LEVERS=1 adds FK33_TP_LEVERS=1 and the half-shape model (plan 2026-12-03-jc-tp-phase1)
[ "${JC_TP_LEVERS:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_TP_LEVERS=1)
# JC_TP_LINK=1 adds FK33_TP_LINK=1 (plan 2026-12-05-jc-tp-phase3 Task 7)
[ "${JC_TP_LINK:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_TP_LINK=1)
# JC_C_LEVERS=1 adds FK33_C_LEVERS=1 (2026-12-08, c-levers)
[ "${JC_C_LEVERS:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_C_LEVERS=1)
# JC_NFUSE_LEVERS=1 adds FK33_NFUSE_LEVERS=1 (2026-12-09, norm-fuse)
[ "${JC_NFUSE_LEVERS:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_NFUSE_LEVERS=1)
# JC_XDIRECT_LEVERS=1 adds FK33_XDIRECT_LEVERS=1 (2026-12-09, xdirect)
[ "${JC_XDIRECT_LEVERS:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_XDIRECT_LEVERS=1)
# JC_APREF_LEVERS=1 adds FK33_APREF_LEVERS=1 (2026-12-10, a-prefetch); the BD half reaches
# gen_jc_card.py through the environment, as JC_AH_LEVERS does
[ "${JC_APREF_LEVERS:-0}" = 1 ] && FK33_N1_LEVERS_SET+=(FK33_APREF_LEVERS=1)
GEN_FK33_CARD_CMD=(env -u FK33_CARD -u FK33_CB_STYLE -u FK33_ENG -u FK33_ENG_CORE_MHZ \
  -u FK33_ENG_FAST_MHZ -u FK33_ENG_SPLIT_CLK -u FK33_FLATTEN -u FK33_SYNTH_JOBS \
  -u FK33_SYNTH_THREADS -u FK33_A_ROWS_IF -u FK33_A_LEVERS -u FK33_B_LEVERS -u FK33_B_NB_ENG \
  -u FK33_SWG_LEVERS -u FK33_NORM_LEVERS -u FK33_BW_LEVERS -u FK33_CW_LEVERS -u FK33_BG_LEVERS \
  -u FK33_TP_LEVERS -u FK33_TP_LINK -u FK33_C_LEVERS -u FK33_NFUSE_LEVERS -u FK33_XDIRECT_LEVERS -u FK33_APREF_LEVERS \
  FK33_C_KV_BLOCK=16 FK33_C_MAXPOS=16384 FK33_MODEL=$FK33_MODEL_EFF "${FK33_A_LEVERS_SET[@]}" \
  "${FK33_B_LEVERS_SET[@]}" "${FK33_SWG_LEVERS_SET[@]}" "${FK33_NORM_LEVERS_SET[@]}" \
  "${FK33_N1_LEVERS_SET[@]}" \
  python3 hw/fk33/gen_fk33_card.py)
GEN_JC_CARD_CMD=(env -u FK33_CARD -u FK33_CB_STYLE -u FK33_ENG -u FK33_ENG_CORE_MHZ \
  -u FK33_ENG_FAST_MHZ -u FK33_ENG_SPLIT_CLK -u FK33_FLATTEN -u FK33_SYNTH_THREADS \
  -u FK33_A_ROWS_IF -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL -u FK33_A_LEVERS \
  -u FK33_B_LEVERS -u FK33_B_NB_ENG -u FK33_SWG_LEVERS -u FK33_NORM_LEVERS \
  -u FK33_BW_LEVERS -u FK33_CW_LEVERS -u FK33_BG_LEVERS -u FK33_TP_LEVERS -u FK33_TP_LINK \
  -u FK33_C_LEVERS -u FK33_NFUSE_LEVERS -u FK33_XDIRECT_LEVERS -u FK33_APREF_LEVERS JC_CLK_CORE_MHZ="$CLK_CORE_MHZ" python3 hw/jc/card/gen_jc_card.py)
if [ "$DRY_RUN" = 1 ]; then
  echo "+ ( cd $SRC && $(printf '%q ' "${GEN_FK33_CARD_CMD[@]}")) > $ROOT/gen_fk33_card.log 2>&1"
  echo "+ ( cd $SRC && $(printf '%q ' "${GEN_JC_CARD_CMD[@]}")) > $ROOT/gen_jc_card.log 2>&1"
else
  echo "+ ( cd $SRC && $(printf '%q ' "${GEN_FK33_CARD_CMD[@]}")) > $ROOT/gen_fk33_card.log 2>&1"
  ( cd "$SRC" && "${GEN_FK33_CARD_CMD[@]}" ) > "$ROOT/gen_fk33_card.log" 2>&1 \
    || jccard_fail "gen_fk33_card.py (see $ROOT/gen_fk33_card.log)"
  echo "+ ( cd $SRC && $(printf '%q ' "${GEN_JC_CARD_CMD[@]}")) > $ROOT/gen_jc_card.log 2>&1"
  ( cd "$SRC" && "${GEN_JC_CARD_CMD[@]}" ) > "$ROOT/gen_jc_card.log" 2>&1 \
    || jccard_fail "gen_jc_card.py (see $ROOT/gen_jc_card.log)"
  GENERATED_FILES="hw/jc/card/jc_card_bd.tcl hw/jc/card/jc_card.xdc hw/jc/card/jc_card_top.vhd hw/fk33/rtl/fk33_card.vhd"
  for f in $GENERATED_FILES; do
    [ -s "$SRC/$f" ] || jccard_fail "gen_jc_card.py did not (re)write $f in $SRC"
  done
  grep -q "^wrote " "$ROOT/gen_jc_card.log" \
    || jccard_fail "gen_jc_card.py printed no 'wrote' line (see $ROOT/gen_jc_card.log)"
  # minor 8: the regenerated files' own sha256, so a later diff of two builds'
  # PROVENANCE.txt can tell "same patch, same HEAD" apart from "same patch, same
  # HEAD, but a different generated card" (a non-deterministic generator, or one
  # run with a different JC_CLK_CORE_MHZ, would otherwise look identical).
  {
    for f in $GENERATED_FILES; do
      echo "$(basename "$f")_sha256=$(sha256sum "$SRC/$f" | awk '{print $1}')"
    done
  } >> "$ROOT/PROVENANCE.txt"
fi

else
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ write $ROOT/RESUME_$UNIT.txt (head, dcp sha256, stamp sha256, clk_core_mhz)"
    echo "+ append to $ROOT/PROVENANCE.txt: resumed_from=$RESUME_DCP dcp_sha256=$RESUME_SHA nonce=$NONCE head=<HEAD> log=$BUILD_LOG"
  else
    {
      echo "head=$(git -C "$REPO" rev-parse HEAD)"
      echo "nonce=$NONCE"
      echo "dcp=$RESUME_DCP"
      echo "dcp_sha256=$RESUME_SHA"
      echo "stamp=$RESUME_STAMP"
      echo "stamp_sha256=$(sha256sum "$RESUME_STAMP" | awk '{print $1}')"
      echo "clk_core_mhz=$CLK_CORE_MHZ"
      echo "jc_b_levers=${RESUME_BLEV:-(none)}"
    } > "$ROOT/RESUME_$UNIT.txt"
    # the build's own record says it was resumed (24c follow-up); its build lines stay as they are
    echo "resumed_from=$RESUME_DCP dcp_sha256=$RESUME_SHA nonce=$NONCE head=$(git -C "$REPO" rev-parse HEAD) log=$BUILD_LOG" >> "$ROOT/PROVENANCE.txt"
  fi
fi

# ---- I5: refuse if another Vivado is already running (one Vivado per box) or if
#      llama-server is running (a full build needs it stopped, unless overridden),
#      identified by /proc/PID/exe -- NEVER pgrep -f or a /proc loop matching
#      cmdline (CLAUDE.md: both have matched a script's own text on this project
#      and killed the wrong thing; a presence CHECK built the same way would
#      equally match this very script's text in `ps`/`pgrep -f` output and refuse
#      itself for no reason). Not enforced under --dry-run: see the file header. --
_exe_matches() {
  # prints "<pid> <exe>" for every process whose /proc/PID/exe resolves to a path
  # matching the glob $1; silently skips a PID that raced away mid-scan.
  local pat="$1" p e
  for p in /proc/[0-9]*; do
    p=${p#/proc/}
    e=$(readlink "/proc/$p/exe" 2>/dev/null) || continue
    case "$e" in $pat) echo "$p $e" ;; esac
  done
}
if [ "$DRY_RUN" = 1 ]; then
  echo "+ check /proc/*/exe for */unwrapped/lnx64.o/vivado* (refuse if any) and */llama-server (refuse unless --allow-llama-server)"
else
  VIVADO_HITS=$(_exe_matches '*/unwrapped/lnx64.o/vivado*')
  if [ -n "$VIVADO_HITS" ]; then
    jccard_fail "another Vivado is already running (one Vivado per box): $VIVADO_HITS"
  fi
  LLAMA_HITS=$(_exe_matches '*/llama-server')
  if [ -n "$LLAMA_HITS" ] && [ "$ALLOW_LLAMA_SERVER" != 1 ]; then
    jccard_fail "llama-server is running (a full build needs it stopped; pass --allow-llama-server to override): $LLAMA_HITS"
  fi
fi

# ---- 5. Vivado, capped -------------------------------------------------------------
BUILD_CARD_TCL="$SRC/hw/jc/card/build_card.tcl"
VIVADO_ARGS=("$PROJDIR" "$PART")
if [ -n "$ALLOW_NEG" ]; then VIVADO_ARGS+=(allow_neg); fi
VIVADO_ARGS+=(-clk_mhz "$CLK_CORE_MHZ")
VIVADO_ARGS+=(-impl "$IMPL")
VIVADO_ARGS+=(-nonce "$NONCE")
VIVADO_ARGS+=(-overconstrain "$OC")
VIVADO_ARGS+=(-bplace "$BPLACE")
[ "$RESUME" = 1 ] && VIVADO_ARGS+=(-resume_routed "$RESUME_DCP" -bdstamp "$RESUME_STAMP")
# I3: delete (never append to) any stale log before this run's Vivado writes one.
# The non-empty-root refusal above already makes this unreachable in the normal
# case; this is the second, independent layer, and it is unconditional because a
# log Vivado is about to overwrite with -log is not one worth preserving anyway.
VIVADO_CMD=(bash "$RUN_CAPPED" "$UNIT" "$MEM_HIGH" "$SWAP_KILL_BYTES" "$ROOT" \
  "$VIVADO_BIN" -mode batch -nojournal -log "$BUILD_LOG" -source "$BUILD_CARD_TCL" \
  -tclargs "${VIVADO_ARGS[@]}")
if [ "$DRY_RUN" = 1 ]; then
  run rm -f "$BUILD_LOG"
  run "${VIVADO_CMD[@]}"
else
  rm -f "$BUILD_LOG"
  run "${VIVADO_CMD[@]}"
  "${VIVADO_CMD[@]}"
  RC=$?
  # The sentinel is read from Vivado's OWN log, anchored, never from $RC alone: a
  # killed unit (the swap guard) and a timed-out waiter both exit non-zero with no
  # JCCARD_DONE line, and that absence is what this gates on, not the number.
  # I3: ALSO gated on the log carrying THIS run's own nonce, with JCCARD_DONE
  # appearing AFTER it -- a log that somehow survived from an earlier run (or was
  # concatenated with one) cannot satisfy both conditions in order.
  NONCE_LINE=$(grep -nE "^JCCARD_NONCE ${NONCE}\$" "$BUILD_LOG" 2>/dev/null | head -1 | cut -d: -f1)
  DONE_LINE=$(grep -nE '^JCCARD_DONE' "$BUILD_LOG" 2>/dev/null | head -1 | cut -d: -f1)
  if [ -n "$NONCE_LINE" ] && [ -n "$DONE_LINE" ] && [ "$DONE_LINE" -gt "$NONCE_LINE" ]; then
    SENTINEL_OK=1
  else
    SENTINEL_OK=0
  fi
  if [ "$SENTINEL_OK" != 1 ]; then
    REASON=$(grep -E '^JCCARD_FAIL' "$BUILD_LOG" | tail -1)
    if [ -z "$REASON" ]; then
      REASON="JCCARD_FAIL no JCCARD_DONE after this run's JCCARD_NONCE ($NONCE) in $BUILD_LOG (vivado rc=$RC; check the swap guard log)"
    fi
    echo "$REASON"
    exit 1
  fi
  # 2026-12-03: the SYSMONE4 census at pre_write_bitstream, anchored and AFTER this run's nonce:
  # two cells under JC_SYSMON=1 (from PROVENANCE.txt, so a resumed build checks what it built),
  # none otherwise.  A bound generic is not a primitive that exists; this line counts cells.
  if [ "$(sed -n 's/^jc_sysmon=//p' "$ROOT/PROVENANCE.txt" | head -1)" = 1 ]; then SM_WANT=1; SM_N=2; else SM_WANT=0; SM_N=0; fi
  SM_LINE=$(grep -nE "^JCCARD_SYSMON_OK stage=pre_write_bitstream want=${SM_WANT} n=${SM_N}( |\$)" "$BUILD_LOG" | head -1 | cut -d: -f1)
  if ! grep -qE "^JCCARD_SYSMON_OK stage=pre_write_bitstream want=${SM_WANT} n=${SM_N}( |\$)" "$BUILD_LOG" \
     || [ -z "$SM_LINE" ] || [ "$SM_LINE" -lt "$NONCE_LINE" ]; then
    echo "JCCARD_FAIL no JCCARD_SYSMON_OK stage=pre_write_bitstream want=$SM_WANT n=$SM_N after this run's nonce in $BUILD_LOG"
    exit 1
  fi
  echo "JCCARD_SYSMON_CHECKED $(sed -n "${SM_LINE}p" "$BUILD_LOG")"
  # 2026-12-03: the idle-power census at pre_write_bitstream, the same way: three BUFGCEs gated by
  # pwr under JC_IDLE_PWR=1 (from PROVENANCE.txt), none and no pwr cell otherwise. A build root
  # from before the knob has no jc_idle_pwr line: that is the knob off.
  # With the knob on, the line must also carry the gated nets' load census and the CE pins'
  # single-cycle timing form with routed slacks (review 2026-12-04, I1), and a full (not
  # resumed) build must have passed the monitor-input census after synthesis (I2).
  if [ "$(sed -n 's/^jc_idle_pwr=//p' "$ROOT/PROVENANCE.txt" | head -1)" = 1 ]; then
    IP_WANT=1; IP_N=3; IP_TAIL=" pairs=0 1 2 loads=0:[0-9]+ 1:[0-9]+ 2:[0-9]+ ce=single_cycle slack="
    IP_MON="^JCCARD_IDLEPWR_MON_OK monitors=34 handshakes=383 "
  else
    IP_WANT=0; IP_N=0; IP_TAIL="( |\$)"; IP_MON="^JCCARD_IDLEPWR_MON_OK want=0\$"
  fi
  IP_LINE=$(grep -nE "^JCCARD_IDLEPWR_OK stage=pre_write_bitstream want=${IP_WANT} n=${IP_N}${IP_TAIL}" "$BUILD_LOG" | head -1 | cut -d: -f1)
  if [ -z "$IP_LINE" ] || [ "$IP_LINE" -lt "$NONCE_LINE" ]; then
    echo "JCCARD_FAIL no JCCARD_IDLEPWR_OK stage=pre_write_bitstream want=$IP_WANT n=$IP_N (with loads and ce form when on) after this run's nonce in $BUILD_LOG"
    exit 1
  fi
  echo "JCCARD_IDLEPWR_CHECKED $(sed -n "${IP_LINE}p" "$BUILD_LOG")"
  if [ "$RESUME" != 1 ]; then
    IP_MLINE=$(grep -nE "$IP_MON" "$BUILD_LOG" | head -1 | cut -d: -f1)
    if [ -z "$IP_MLINE" ] || [ "$IP_MLINE" -lt "$NONCE_LINE" ]; then
      echo "JCCARD_FAIL no $IP_MON line after this run's nonce in $BUILD_LOG"
      exit 1
    fi
    echo "JCCARD_IDLEPWR_MON_CHECKED $(sed -n "${IP_MLINE}p" "$BUILD_LOG")"
  fi
  jccard_tok_cont_gate "$BUILD_LOG" "$NONCE_LINE" "$ROOT/PROVENANCE.txt" "$RESUME" || exit 1
fi

# ---- 6. harvest ---------------------------------------------------------------------
if [ "$DRY_RUN" = 1 ]; then
  echo "+ mkdir -p $RESULTS"
  echo "+ cp $PROJDIR/reports/{utilization,utilization_hier,timing_summary,cdc,cdc_summary}.rpt $RESULTS/"
  echo "+ cp $PROJDIR/jc_card.bit $PROJDIR/jc_card.ltx $RESULTS/"
else
  mkdir -p "$RESULTS" || jccard_fail "mkdir $RESULTS"
  for f in utilization.rpt utilization_hier.rpt timing_summary.rpt cdc.rpt cdc_summary.rpt \
           route_status.rpt clock_interaction.rpt clocks.rpt exceptions.rpt \
           exceptions_ignored.rpt bus_skew.rpt methodology.rpt drc.rpt pulse_width.rpt \
           check_timing.rpt; do
    [ -f "$PROJDIR/reports/$f" ] && cp "$PROJDIR/reports/$f" "$RESULTS/"
  done
  [ -f "$PROJDIR/jc_card.bit" ] && cp "$PROJDIR/jc_card.bit" "$RESULTS/"
  [ -f "$PROJDIR/jc_card.ltx" ] && cp "$PROJDIR/jc_card.ltx" "$RESULTS/"
  cp "$BUILD_LOG" "$RESULTS/" 2>/dev/null || true
fi

# ---- 7. the sentinel, anchored ------------------------------------------------------
# minor 9: a dry run must never print a line beginning with JCCARD_DONE -- that
# string, at the start of a line, is this script's OWN completion sentinel, and an
# automated caller greping for it must never read a dry run as a real one.
if [ "$DRY_RUN" = 1 ]; then
  echo "DRYRUN would write: JCCARD_DONE"
  exit 0
fi
echo "JCCARD_DONE"
exit 0
