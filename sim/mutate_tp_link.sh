#!/usr/bin/env bash
# sim/mutate_tp_link.sh -- mutation teeth for rtl/tp_link.vhd (TP spec 2026-12-02 phase 2a; plan
# tplink-plan.md). Each mutant rewrites the line(s) of rtl/tp_link.vhd tagged "-- MUT:<id>" (every
# anchor must match exactly once) in a copy, analyzes the closure into a fresh per-mutant
# directory and runs the named bench rows. A row is KILLED if GHDL's own
# "(report note): PASS: <tb> checks=" line is missing or any failure marker appears.
# Every row carries an EXPECTED outcome; the script exits 1 if any row mismatches.
# GHDL only, one process at a time. No rm anywhere: every run writes a new directory.
#
#   bash sim/mutate_tp_link.sh            # all rows
#   ONLY=M5 bash sim/mutate_tp_link.sh    # rows whose tag contains M5
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
GHDL=${GHDL:-ghdl}
ROOT=${MUT_ROOT:-$HOME/regress_scratch/tplink}
RUNROOT=$ROOT/mutate_$(date +%Y%m%d_%H%M%S)_$$
mkdir -p "$RUNROOT"
ulimit -s unlimited 2>/dev/null || true
SRC_PRE="rtl/jc_loader_pkg.vhd rtl/jc_link_pkg.vhd rtl/tp_link_pkg.vhd"
SRC_POST="sim/tp_link_tb_pkg.vhd sim/tp_link_chan_model.vhd sim/tp_link_bench.vhd sim/tb_tp_link.vhd sim/tb_tp_link_2l.vhd sim/tb_tp_link_7l.vhd sim/tb_tp_link_full.vhd sim/tb_tp_link_fallstall.vhd"
FAIL_RE='\(assertion (error|failure)\)|\(report (error|failure)\)|FAIL'
NMIS=0; NROW=0

# mutant id -> python dict of {anchor tag: replacement line}
mut_spec() {
  case "$1" in
    NONE) echo '{}' ;;
    M1)  echo '{"M1a": "                    elsif false then", "M1b": "                        elsif false then"}' ;;
    M2a) echo '{"M2a": "                      null;"}' ;;
    M2b) echo '{"M2b": "                          null;"}' ;;
    M3)  echo '{"M3": "  constant NRXBUF  : positive := 1;"}' ;;
    M4)  echo '{"M4": "                else hb_due(l) := false;"}' ;;
    M5)  echo '{"M5": "          frz(l) := '"'"'0'"'"';"}' ;;
    M5b) echo '{"M5": "          frz(l) := lane_dn(l);"}' ;;
    M6)  echo '{"M6": "                elsif false then"}' ;;
    M7)  echo '{"M7": "              if false then"}' ;;
    M8)  echo '{"M8": "                elsif false"}' ;;
    M9)  echo '{"M9": "      rd_data <= rd_q(32*((rdb_w+1) mod W)+31 downto 32*((rdb_w+1) mod W));"}' ;;
    M10) echo '{"M10": "              elsif false then"}' ;;
    # TP phase 3 Task 3 (2026-12-05)
    M11) echo '{"M11": "                null;"}' ;;
    M12) echo '{"M12": "      rd_beat <= rd_q(31 downto 0) & rd_q(63 downto 32);"}' ;;
    M13) echo '{"M13": "        if false then"}' ;;
    M14) echo '{"M6": "                elsif rhdr(l)(0)(23 downto 16) /= ep and rhdr(l)(0)(31 downto 24) /= TP_T_ARGX then"}' ;;
    # Task 8 RXBK (2026-12-05)
    M15) echo '{"M15": "                  null;"}' ;;
    # 2026-12-05 'U' audit: the metavalue guard's tooth (sim/tp_link_chan_model.vhd).  M11's anchor
    # with the ARGX ack key in the ACK header replaced by 'U': a CRC input left undefined.
    MU)  echo '{"M11": "                if ar_v then ln_hdr(l)(5)(6) := '"'"'1'"'"'; ln_hdr(l)(6) := (others => '"'"'U'"'"'); end if;"}' ;;
    # 2026-12-05 D6 (tb_tp_link_2l / _7l): the parallel ARGX accept rule's lower-lane comparison
    M17)  echo '{"LINE:if j < l and axv(j) and axk(l) <= axk(j) then axa(l) := false; end if;": "            if false then axa(l) := false; end if;"}' ;;
    M17e) echo '{"LINE:if j < l and axv(j) and axk(l) <= axk(j) then axa(l) := false; end if;": "            if j < l and axv(j) and axk(l) < axk(j) then axa(l) := false; end if;"}' ;;
    M16) echo '{"M16": "        arb_go := hb_tmr(0)(5 downto 0) = \"000000\";"}' ;;
    # 2026-12-09 LINK DIAG counters (tb_tp_link_fallstall CHECK_MASK bit 2): each counter broken alone
    D1)  echo '{"D1": "            null;"}' ;;
    D2)  echo '{"D2": "          null;"}' ;;
    D3)  echo '{"D3": "          k_rxom := dg_rxc;"}' ;;
    D4)  echo '{"D4": "            null;"}' ;;
    D5)  echo '{"D5": "          null;"}' ;;
    D6)  echo '{"D6": "          k_txom := dg_txc;"}' ;;
    D7)  echo '{"D7": "        dg_ed := lane_dn;"}' ;;
    D7b) echo '{"D7": "        dg_ed := (not tx_up) and not dn_d;"}' ;;
    D8)  echo '{"D8": "                  n_rto := n_rto + 1;"}' ;;
    D9)  echo '{"D9": "                null;"}' ;;
    D10) echo '{"D10": "                null;"}' ;;
    D11) echo '{"D11": "              if not ck_ack(ix) then ck_pend(ix) := true; end if;"}' ;;
    D12) echo '{"D9": "                ck_why(ix) := 1;"}' ;;
  esac
}

prep() {   # prep <mutant> <dir>: patch and analyze; prints BADMUT on an anchor problem
  local m="$1" d="$2"
  mkdir -p "$d/work"
  MUTSPEC="$(mut_spec "$m")" python3 - "$REPO/rtl/tp_link.vhd" "$d/tp_link.vhd" <<'PY' || return 1
import json, os, sys, re
spec = json.loads(os.environ["MUTSPEC"])
src = open(sys.argv[1]).read().split("\n")
for tag, new in spec.items():
    # "LINE:<text>" anchors on the one line whose text (stripped) is exactly <text>: a mutant on an
    # untagged line, without editing rtl/tp_link.vhd (2026-12-05, D6's M17 / M17e)
    if tag.startswith("LINE:"):
        hits = [i for i, l in enumerate(src) if l.strip() == tag[5:]]
    else:
        hits = [i for i, l in enumerate(src) if re.search(r"-- MUT:%s$" % re.escape(tag), l)]
    if len(hits) != 1:
        print("BADMUT anchor %s matched %d lines" % (tag, len(hits))); sys.exit(1)
    src[hits[0]] = new + "   -- MUTATED:" + tag
open(sys.argv[2], "w").write("\n".join(src))
PY
  ( cd "$d/work" && for f in $SRC_PRE; do $GHDL -a --std=08 -frelaxed "$REPO/$f" || exit 1; done \
      && $GHDL -a --std=08 -frelaxed "$d/tp_link.vhd" \
      && for f in $SRC_POST; do $GHDL -a --std=08 -frelaxed "$REPO/$f" || exit 1; done ) > "$d/analyze.log" 2>&1
}

row() {    # row <tag> <mutant> <tb> <generics> <expected> <desc>
  local tag="$1" m="$2" tb="$3" gen="$4" exp="$5" desc="$6" d res log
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
    ( cd "$d/work" && timeout -k 5 1800 $GHDL -r --std=08 -frelaxed "$tb" $gen ) > "$log" 2>&1
    if grep -aqF "(report note): PASS: $tb checks=" "$log" && ! grep -aqE "$FAIL_RE" "$log"; then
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
  printf '%-8s %-5s %-16s %-16s expected %-9s %-8s meta=%-3s %s\n' "$tag" "$m" "$tb" "$res" "$exp" "$ok" "$nmeta" "$desc"
  if [ -f "$log" ]; then
    grep -aE "(report|assertion) error" "$log" | sed -E 's/^.*\((report|assertion) error\): //' | head -3 | sed 's/^/           first kill: /'
    grep -aE "resend thrash count" "$log" | sed 's/^.*(report note): //' | sed 's/^/           /'
  fi
}

echo "run root: $RUNROOT"
row C1     NONE tb_tp_link      ""                 PASS      "unmutated, one lane each way"
row C2     NONE tb_tp_link_2l   ""                 PASS      "unmutated, two lanes each way"
row C3     NONE tb_tp_link_full ""                 PASS      "unmutated, spec geometry"
row M1     M1   tb_tp_link      ""                 KILLED    "no duplicate drop (bitmap and completed-key checks off)"
row M1_2l  M1   tb_tp_link_2l   ""                 SURVIVED  "  same, 2-lane bench (no duplicate-heavy case there)"
row M2a    M2a  tb_tp_link      ""                 KILLED    "no re-ACK of a completed (released) XID"
row M2b    M2b  tb_tp_link      ""                 KILLED    "no re-ACK of a duplicate on an allocated buffer"
row M3     M3   tb_tp_link      ""                 KILLED    "one RX buffer"
row M4     M4   tb_tp_link      ""                 KILLED    "heartbeat off (ACK on commit kept)"
row M5     M5   tb_tp_link      ""                 KILLED    "timers not frozen while down (no freeze at all)"
row M5b    M5b  tb_tp_link      ""                 KILLED    "freeze on the outgoing lane only (spec text, ledger R3)"
row M6     M6   tb_tp_link      ""                 KILLED    "no epoch check (stale chunk injected after an abort)"
row M7     M7   tb_tp_link_2l   ""                 KILLED    "failover off, one lane dead"
row M7_1l  M7   tb_tp_link      ""                 SURVIVED  "  same, one-lane bench (no lane to fail over to)"
row M8     M8   tb_tp_link      ""                 KILLED    "trailer CRC not checked"
row M9     M9   tb_tp_link      ""                 KILLED    "RX read port returns the other word of the beat (oracle teeth)"
row M10    M10  tb_tp_link      ""                 KILLED    "no resend at re-up (waits for T_RTO)"
# attribution controls: the killing check disabled
# A1's premise (2026-12-05): on 57c2881f it was KILLED by C9's cut SENTINEL, not by any heartbeat
# check: with no heartbeat the run moved and C9's periodic downs met no frame (cut=0).  C9's cut is
# now FORCED (sim/tp_link_bench.vhd C9: B's RX-only down raised inside one of A's DATA frames), so
# the sentinel no longer depends on the draw sequence.  Intent unchanged: the heartbeat's job is
# closing the lost-ACK hole, and only the heartbeat checks (bit 2: C4 no-RTO, C1 counter) see M4.
row A1     M4   tb_tp_link      "-gCHECK_MASK=27"  SURVIVED  "ATTR M4 with the heartbeat checks off (C4 no-RTO, C1 counter)"
row A2     M5   tb_tp_link      "-gCHECK_MASK=13"  SURVIVED  "ATTR M5 with the thrash bound and C6's no-RTO check off"
row A3     M2b  tb_tp_link      "-gCHECK_MASK=23"  SURVIVED  "ATTR M2b with C5b's ordering check off"
row A4     M10  tb_tp_link      "-gCHECK_MASK=15"  SURVIVED  "ATTR M10 with C6's no-RTO check off"
row A5     M6   tb_tp_link      "-gCHECK_MASK=30"  KILLED    "ATTR M6 with the payload oracle off (the stale counter still sees it)"
# TP phase 3 Task 3 (2026-12-05): rd_beat, the ARGX pair, the exchange ordinal check
row M11    M11  tb_tp_link      ""                 KILLED    "ARGX never acknowledged (hangs to T_FATAL: a gate kill)"
row M12    M12  tb_tp_link      ""                 KILLED    "rd_beat returns the beat with its two words swapped"
row M13    M13  tb_tp_link      ""                 KILLED    "exchange ordinal check disabled (C14 skips a step)"
row M14    M14  tb_tp_link      ""                 KILLED    "epoch check skipped for ARGX (C13 replays a stale ARGX)"
row A6     M12  tb_tp_link      "-gCHECK_MASK=126" SURVIVED  "ATTR M12 with the payload oracle off"
row A7     M13  tb_tp_link      "-gCHECK_MASK=63"  SURVIVED  "ATTR M13 with C14's ordinal check off"
row A8     M14  tb_tp_link      "-gCHECK_MASK=95"  SURVIVED  "ATTR M14 with the ARGX checks off"
# Task 8 RXBK (2026-12-05): the chunk timer's last-beat restart (a coverage gap until C15) and the
# bookkeeping unit's no-loss bound (the overflow assertion)
row M15    M15  tb_tp_link      ""                 KILLED    "no RTO restart at the end of a send (C15 sees an early RTO)"
row A9     M15  tb_tp_link      "-gCHECK_MASK=127" SURVIVED  "ATTR M15 with C15's no-RTO check off"
row M16    M16  tb_tp_link      ""                 KILLED    "RXBK unit served only when hb_tmr(0) mod 64 = 0 (the overflow assertion)"
# 2026-12-05 D6: ARGX frames on several RX lanes in ONE cycle (the parallel accept rule).  M17 drops
# the lower-lane comparison (S1: lane 1's lower key also taken and latched); M17e makes it strict
# (S2: equal keys both taken).  The bench's D6 oracle is CHECK_MASK bit 8 (2l / 7l default 383).
row M17    M17  tb_tp_link_2l   ""                 KILLED    "ARGX accept: lower-lane comparison removed"
row M17e   M17e tb_tp_link_2l   ""                 KILLED    "ARGX accept: lower-lane comparison strict (equal keys both taken)"
row M17_7  M17  tb_tp_link_7l   ""                 KILLED    "  same as M17, seven lanes (S6: three lanes in one cycle)"
row A10    M17  tb_tp_link_2l   "-gCHECK_MASK=127" SURVIVED  "ATTR M17 with D6's oracle (bit 8) off"
row A11    M17e tb_tp_link_2l   "-gCHECK_MASK=127" SURVIVED  "ATTR M17e with D6's oracle (bit 8) off"
row M17_1l M17  tb_tp_link      ""                 SURVIVED  "  CONTROL M17 on one lane (no lower lane exists)"
# 2026-12-05 'U' audit: the metavalue guard fires on MU as its FIRST error; every other row must
# show meta=0 (row() enforces it).
NEED="CRC input metavalue" \
row MU     MU   tb_tp_link      ""                 KILLED    "TOOTH: ACK header word 6 'U' (a CRC input undefined): the metavalue guard"
# 2026-12-09 LINK DIAG (docs/2026-12-09_link-diag-counters.md): the counters' oracle and cause checks
# (tb_tp_link_fallstall CHECK_MASK bit 2, default 7).  Not a mutant here: lane_dn FALLING edges instead
# of rising (over a run that starts and ends with every lane up the two counts are equal per lane, so
# no end-of-case comparison can see it; the field is defined as rising edges and that is all it can
# distinguish).  D12 books failovers as RTO (the bound c_rs_rto <= c_rto).  A-rows: bit 2 off.
row CD     NONE tb_tp_link_fallstall ""            PASS      "unmutated, fall-stall bench with the LINK DIAG oracle"
row D1     D1   tb_tp_link_fallstall ""            KILLED    "all-RX-down entries not counted"
row D2     D2   tb_tp_link_fallstall ""            KILLED    "all-RX-down cycles not summed"
row D3     D3   tb_tp_link_fallstall ""            KILLED    "all-RX-down max = the last outage, not the longest (D3 case)"
row D4     D4   tb_tp_link_fallstall ""            KILLED    "no-TX-lane entries not counted"
row D5     D5   tb_tp_link_fallstall ""            KILLED    "no-TX-lane cycles not summed"
row D6     D6   tb_tp_link_fallstall ""            KILLED    "no-TX-lane max = the last outage, not the longest (D3 case)"
row D7     D7   tb_tp_link_fallstall ""            KILLED    "lane_dn counted as a level (cycles down), not rising edges"
row D7b    D7b  tb_tp_link_fallstall ""            KILLED    "lane_dn edges from the local TX channel_up only (peer-reported downs lost)"
row D8     D8   tb_tp_link_fallstall ""            KILLED    "RTO resend cause not tagged"
row D9     D9   tb_tp_link_fallstall ""            KILLED    "failover resend cause not tagged"
row D10    D10  tb_tp_link_fallstall ""            KILLED    "re-up resend cause not tagged"
row D11    D11  tb_tp_link_fallstall ""            KILLED    "TX-drop resend cause not tagged"
row D12    D12  tb_tp_link_fallstall ""            KILLED    "failover resends booked as RTO"
row AD1    D1   tb_tp_link_fallstall "-gCHECK_MASK=3" SURVIVED "ATTR D1 with the LINK DIAG checks (bit 2) off"
row AD8    D8   tb_tp_link_fallstall "-gCHECK_MASK=3" SURVIVED "ATTR D8 with the LINK DIAG checks (bit 2) off"
echo "rows=$NROW mismatches=$NMIS"
[ "$NMIS" = 0 ]
