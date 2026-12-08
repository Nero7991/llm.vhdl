#!/usr/bin/env bash
# sim/mutate_tp_card_link.sh -- mutation teeth for rtl/tp_card_link.vhd (TP phase 3 plan
# docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 4). Each mutant rewrites the line(s) of
# rtl/tp_card_link.vhd tagged "-- MUT:<id>" (every anchor must match exactly once) in a copy,
# analyzes the closure into a fresh per-mutant directory and runs sim/tb_tp_card_link.vhd. A row is
# KILLED if GHDL's own "(report note): PASS: tb_tp_card_link checks=" line is missing or any
# failure marker appears. Every row carries an EXPECTED outcome, declared before the first run; the
# script exits 1 if any row mismatches. The A rows are the attribution controls: the mutant with
# the check that should kill it disabled (the bench's CHECK_MASK bits).
# GHDL only, one process at a time. No rm anywhere: every run writes a new directory.
#
#   MUT_ROOT=<dir> bash sim/mutate_tp_card_link.sh      # all rows
#   ONLY=W5 bash sim/mutate_tp_card_link.sh              # rows whose tag contains W5
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
GHDL=${GHDL:-ghdl}
ROOT=${MUT_ROOT:-$HOME/regress_scratch/tpcl}
RUNROOT=$ROOT/mutate_$(date +%Y%m%d_%H%M%S)_$$
mkdir -p "$RUNROOT"
ulimit -s unlimited 2>/dev/null || true
SRC_PRE="rtl/util_pkg.vhd rtl/jc_loader_pkg.vhd rtl/jc_link_pkg.vhd rtl/tp_link_pkg.vhd rtl/async_fifo.vhd rtl/tp_link.vhd rtl/tp_rx_diag.vhd"
SRC_POST="sim/tp_link_tb_pkg.vhd sim/tp_link_chan_model.vhd sim/tb_tp_card_link.vhd"
TB=tb_tp_card_link
FAIL_RE='\(assertion (error|failure)\)|\(report (error|failure)\)|FAIL'
NMIS=0; NROW=0

# mutant id -> python dict of {anchor tag: replacement line}
mut_spec() {
  case "$1" in
    NONE) echo '{}' ;;
    W1) echo '{"W1": "          if pi(2) = MB - 1 - CHUNK_BEATS then cset := true; end if;"}' ;;
    W2) echo '{"W2": "                then"}' ;;
    W3) echo '{"W3a": "  en_tx <= (others => '"'"'1'"'"');", "W3b": "  en_rx <= (others => '"'"'1'"'"');"}' ;;
    # W4 ZEROES the odd beat (2026-12-05): the first form (null: the odd beat never written) left
    # tp_link's TX RAM words 'U' in GHDL, and crc32_bit treats a 'U'/'X' data bit as a match, so
    # each one erases a bit of CRC state; a frame's trailer then no longer depended on its header,
    # a burst-corrupted DATA key passed the CRC, took an RX buffer and A4 died of "beyond k+1"
    # (9a736a23).  That is a simulator artefact, not a property of the gearbox; zeros are a real
    # wrong value that the CRC covers.
    W4) echo '{"W4": "          if fw and fb = 1 then tl_fill_bwe <= '"'"'1'"'"'; tl_fill_beat <= (others => '"'"'0'"'"'); end if;"}' ;;
    # W4U is W4's first (null) form, kept ONLY as the metavalue guard's tooth (2026-12-05): the odd
    # beats of tp_link's TX RAM stay 'U' and reach the lanes, so the guard must be its first kill.
    W4U) echo '{"W4": "          null;"}' ;;
    W5) echo '{"W5": "        role_l <= '"'"'0'"'"';"}' ;;
    W6) echo '{"W6": "  constant WIN  : natural := 0;"}' ;;
    W7) echo '{"W7": "              peer := role_l;"}' ;;
    W8) echo '{"W8": "  constant CHK_RX : natural range 0 to 0 := 0;"}' ;;
    W10) echo '{"W10": "              if true then"}' ;;
    W89) echo '{"W8": "  constant CHK_RX : natural range 0 to 0 := 0;", "W9": "  tl_ffat <= '"'"'0'"'"';"}' ;;
  esac
}

prep() {   # prep <mutant> <dir>: patch and analyze; prints BADMUT on an anchor problem
  local m="$1" d="$2"
  mkdir -p "$d/work"
  MUTSPEC="$(mut_spec "$m")" python3 - "$REPO/rtl/tp_card_link.vhd" "$d/tp_card_link.vhd" <<'PY' || return 1
import json, os, sys, re
spec = json.loads(os.environ["MUTSPEC"])
src = open(sys.argv[1]).read().split("\n")
for tag, new in spec.items():
    hits = [i for i, l in enumerate(src) if re.search(r"-- MUT:%s$" % re.escape(tag), l)]
    if len(hits) != 1:
        print("BADMUT anchor %s matched %d lines" % (tag, len(hits))); sys.exit(1)
    src[hits[0]] = new + "   -- MUTATED:" + tag
open(sys.argv[2], "w").write("\n".join(src))
PY
  ( cd "$d/work" && for f in $SRC_PRE; do $GHDL -a --std=08 -frelaxed "$REPO/$f" || exit 1; done \
      && $GHDL -a --std=08 -frelaxed "$d/tp_card_link.vhd" \
      && for f in $SRC_POST; do $GHDL -a --std=08 -frelaxed "$REPO/$f" || exit 1; done ) > "$d/analyze.log" 2>&1
}

row() {    # row <tag> <mutant> <generics> <expected> <desc>
  local tag="$1" m="$2" gen="$3" exp="$4" desc="$5" d res log
  case "$tag" in *"${ONLY:-}"*) ;; *) return ;; esac
  NROW=$((NROW+1))
  d="$RUNROOT/mut_$m"
  if [ ! -f "$d/analyze.ok" ] && [ ! -f "$d/analyze.bad" ]; then
    if prep "$m" "$d"; then touch "$d/analyze.ok"; else touch "$d/analyze.bad"; fi
  fi
  log="$RUNROOT/$tag.log"
  if [ -f "$d/analyze.bad" ]; then
    res="DID_NOT_ANALYZE"
  else
    ( cd "$d/work" && timeout -k 5 1800 $GHDL -r --std=08 -frelaxed "$TB" $gen ) > "$log" 2>&1
    if grep -aqF "(report note): PASS: $TB checks=" "$log" && ! grep -aqE "$FAIL_RE" "$log"; then
      res="SURVIVED"
    else
      res="KILLED"
    fi
  fi
  local ok=OK
  if [ "$m" = NONE ]; then
    [ "$res" = SURVIVED ] && res=PASS
  fi
  [ "$res" = "$exp" ] || { ok=MISMATCH; NMIS=$((NMIS+1)); }
  # NEED (optional, set on the row's call): the row's FIRST error line must contain this text,
  # i.e. the declared kill is attributed to that check and not to anything that fired earlier.
  if [ -n "${NEED:-}" ] && [ "$ok" = OK ]; then
    if ! grep -aE "\((report|assertion) error\)" "$log" | head -1 | grep -aqF "$NEED"; then
      ok=MISMATCH; NMIS=$((NMIS+1))
    fi
  fi
  # the metavalue guard (sim/tp_link_chan_model.vhd): count its reports in every row.  Only a row
  # declared as the guard's tooth (NEED names the guard) may show one; on any other row a metavalue
  # on a CRC input is a MISMATCH whatever the outcome (the 'U' audit, 2026-12-05).
  local nmeta=0
  [ -f "$log" ] && nmeta=$(grep -acF "CRC input metavalue" "$log")
  if [ "$nmeta" != 0 ] && [ "${NEED:-}" != "CRC input metavalue" ] && [ "$ok" = OK ]; then
    ok=MISMATCH; NMIS=$((NMIS+1))
  fi
  printf '%-6s %-5s %-18s %-9s expected %-9s %-8s meta=%-3s %s\n' "$tag" "$m" "${gen:--}" "$res" "$exp" "$ok" "$nmeta" "$desc"
  if [ -f "$log" ]; then
    grep -aE "(report|assertion) error" "$log" | sed -E 's/^.*\((report|assertion) error\): //' | head -3 | sed 's/^/           first kill: /'
  fi
}

echo "run root: $RUNROOT"
row C0  NONE ""                 PASS     "unmutated"
row W1  W1   ""                 KILLED   "rx_set one chunk early (the copy's last chunk lands after rx_valid)"
row W2  W2   ""                 KILLED   "copy started before tp_link shows the message committed (rx_done ignored)"
row W3  W3   ""                 KILLED   "lane masks ignored (a masked lane carries frames / commits)"
row W4  W4   ""                 KILLED   "gearbox zeroes the odd beat of every group"
row W5  W5   ""                 KILLED   "role mux stuck at role 0 (die 1 transmits on die 0's channels)"
row W6  W6   ""                 KILLED   "dn_coinc window 0"
row W7  W7   ""                 KILLED   "SOAK checker regenerates its OWN stream, not the peer's"
# attribution controls: the killing check(s) disabled (CHECK_MASK bits in sim/tb_tp_card_link.vhd)
row A1  W1   "-gCHECK_MASK=124" SURVIVED "ATTR W1 with the rxm oracle (bit 0) and the write-after-set check (bit 1) off"
row A2  W2   "-gCHECK_MASK=126" KILLED   "ATTR W2 with the rxm oracle off: still killed (releasing an uncommitted message is a protocol error, bit 3)"
row A2b W2   "-gCHECK_MASK=22"  SURVIVED "ATTR W2 with the value oracles (0, 5), liveness (3) and the page (6) off"
row A3  W3   "-gCHECK_MASK=123" SURVIVED "ATTR W3 with the mask checks (bit 2) off"
row A4  W4   "-gCHECK_MASK=94"  SURVIVED "ATTR W4 with both value oracles off (bench rxm bit 0, SOAK checker bit 5)"
row A5  W5   "-gCHECK_MASK=71"  SURVIVED "ATTR W5 with liveness/sentinels (3), dn_coinc (4) and SOAK (5) off"
row A6  W6   "-gCHECK_MASK=111" SURVIVED "ATTR W6 with the dn_coinc counts (bit 4) off"
row A7  W7   "-gCHECK_MASK=95"  SURVIVED "ATTR W7 with the SOAK counters (bit 5) off"
# 2026-12-05 floor ruling (tp1-ledger.md): the RX depth guarantee, the overflow is fatal, the ARGX
# count is a bound.  Generics: sim/tb_tp_card_link.vhd header.  Bits: 3 liveness/sentinels, 7 zero
# lane FIFO overflow and peak RX within LFIFO_DEPTH + RX_MARGIN, 8 an overflow is caught (fatal,
# wrap_err with werr bit 6, the peer's peer_abort).
BK="-gCLK_MHZ=125 -gBKLOG=1"
row B0  NONE "$BK"                             PASS     "C7 backlog burst at the card shape (TPNG 640, 256-beat chunks), clk_core 125 MHz, RX 512"
row B50 NONE "-gCLK_MHZ=50 -gBKLOG=1"          PASS     "C7 at clk_core 50 MHz (the new floor, the lowest measured clock)"
row E8  NONE "$BK -gRX_DEPTH=256"              KILLED   "unmutated, RX 256 < LFIFO_DEPTH + RX_MARGIN = 342: elaboration refused (CHK_RX)"
row W8  W8   "$BK -gNPOS=2 -gRX_DEPTH=64"      KILLED   "CHK_RX bypassed, RX 64: the backlog overflows (bit 7; bit 8 sees it caught)"
row A8  W8   "$BK -gNPOS=2 -gRX_DEPTH=64 -gCHECK_MASK=375" SURVIVED "ATTR W8 with bits 3 and 7 off: the overflow is caught (bit 8 holds), nothing else fires"
row W9  W89  "$BK -gNPOS=2 -gRX_DEPTH=64 -gCHECK_MASK=375" KILLED   "CHK_RX bypassed AND the overflow not fatal (force_fatal tied 0): bit 8 kills it"
row A9  W89  "$BK -gNPOS=2 -gRX_DEPTH=64 -gCHECK_MASK=119" SURVIVED "ATTR W9 with bits 3, 7, 8 off: an overflow that is not fatal passes every value check"
row C125 NONE "-gCLK_MHZ=125"                  PASS     "C1-C5 at clk_core 125 MHz with the ARGX bound"
# X125's first premise (C2 die 1 sends exactly 5 ARGX frames at 125 MHz) was one resend count, which
# moved with timing (4 on b4e4748e).  Now (2026-12-05) the resend is FORCED: ARGX_LOSE=1 drops every
# ACK chunk to die 1 for 2 x T_RTO from its first ARGX send in C1, so die 1 sends > NPOS ARGX frames
# in C1 whatever the timing (the bench's C1 sentinel checks it).  The old exact check must fail there
# and the bound must not.
# X200's first premise (the old exact check PASSES at 200 MHz) was the same class: it held only
# because C2's faults happened not to cost die 1 an ARGX resend at 200.  Now (2026-12-05) X200 is
# X125's forced loss at the default 200 MHz: the old exact check fails at either clock once an ARGX
# ack is lost, so the 125/200 difference was never a clock property.  NEED: each X row's FIRST
# error is C1's exact check on die 1 (the forced loss), not a count from C2's random faults.
NEED="C1 clean 4x4: die 1 page c_argx_tx" \
row X125 NONE "-gCLK_MHZ=125 -gARGX_EXACT=1 -gARGX_LOSE=1" KILLED "125 MHz, OLD exact c_argx_tx check, die 1's first ARGX ack forced lost in C1"
row L125 NONE "-gCLK_MHZ=125 -gARGX_LOSE=1"   PASS     "125 MHz, the bound, die 1's first ARGX ack forced lost in C1 (the dropped ACKs are counted)"
NEED="C1 clean 4x4: die 1 page c_argx_tx" \
row X200 NONE "-gARGX_EXACT=1 -gARGX_LOSE=1"   KILLED   "200 MHz, OLD exact c_argx_tx check, die 1's first ARGX ack forced lost in C1"
row L200 NONE "-gARGX_LOSE=1"                  PASS     "200 MHz, the bound, die 1's first ARGX ack forced lost in C1"
# 2026-12-05 SOAK pacing (rtl/tp_card_link.vhd header, PACING): C8 runs SOAK with die 1's clk_core
# SLOWF (3) times slower.  W10 removes the pacing (the source taps k+1 without waiting for the peer's
# k; only the 2-deep arm queue bounds it): die 1 then receives die 0's k+2 while it still holds k and
# k+1 (tp_link "beyond k+1", proto_err).  Bit 5 is the SOAK counters, bit 3 protocol / liveness.
row W10  W10 ""                                KILLED   "SOAK pacing removed"
row W10b W10 "-gCHECK_MASK=479"                KILLED   "W10 with the SOAK counters (bit 5) off: C8's protocol check (bit 3) still kills it"
row S10  W10 "-gCHECK_MASK=479 -gSLOWF=1"      SURVIVED "CONTROL W10, bit 5 off, C8 at equal clocks: the slow die is what exposes the protocol error"
row A10  W10 "-gCHECK_MASK=471"                SURVIVED "ATTR W10 with bits 3 and 5 off"
# 2026-12-05 'U' audit: the metavalue guard (sim/tp_link_chan_model.vhd) fires on W4U, as its FIRST
# error, before any bench check runs; every other row must show meta=0 (row() enforces it).
NEED="CRC input metavalue" \
row U4   W4U ""                                KILLED   "TOOTH: odd beat never written ('U' on the lanes): the metavalue guard"
echo "rows=$NROW mismatches=$NMIS"
[ "$NMIS" = 0 ]
