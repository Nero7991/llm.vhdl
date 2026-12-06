#!/usr/bin/env bash
# sim/ooc_tp_card_link_run.sh -- TP phase 3 Task 8: run sim/ooc_tp_card_link.tcl (OOC synth through
# route_design of rtl/tp_card_link.vhd + rtl/tp_link.vhd, 4x4, 200 MHz, pblock SLR0) on THIS box.
#
#   sim/ooc_tp_card_link_run.sh <build_root> [tag] [commit]
#
# <build_root>  e.g. /mnt/storage/fk33_builds/scratch/tp1/ooc_tpcl/<run>; never under /tmp
# tag           default base
# commit        the tree to build, default HEAD; exported with `git archive` into <build_root>/src
#               (a snapshot: a live edit of the worktree cannot reach the run)
# Env: TPCL_CAP (default 11G), TPCL_PERIOD (clk_core ns, default 5.000), TPCL_IMPL (default / explore), TPCL_FROM_SYNTH=1 / TPCL_REPORT_ONLY=1 reuse <build_root>/out's
#      checkpoints and the existing src/ (no re-export).
#
# ONE Vivado per box: waits while any process whose /proc/PID/exe is a Vivado binary exists
# (presence, never a count, never a command line).  The run is under
# `systemd-run --user --scope -p MemoryHigh=<cap>`; the scope's cgroup is written to a file by the
# process itself and the cap is READ BACK from memory.high before anything else is trusted.
# memory.peak and the maximum memory.swap.current are sampled every 5 s.
# Gate: ^TPCL_DONE <tag> in the run's own log (line-anchored), never the exit code alone.
# NO HARDWARE.
set -u
BR="${1:?usage: $0 <build_root> [tag] [commit]}"
TAG="${2:-base}"
COMMIT="${3:-HEAD}"
CAP="${TPCL_CAP:-11G}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
VIV=/tools/Xilinx/2023.2/Vivado/2023.2/settings64.sh
case "$BR" in /tmp/*) echo "TPCLRUN_ABORT: build root under /tmp"; exit 2;; esac
mkdir -p "$BR/out"
OUT="$BR/out"

vivado_present() {
  local p e
  for p in $(ls /proc | grep -E '^[0-9]+$'); do
    e=$(readlink /proc/$p/exe 2>/dev/null) || continue
    case "$e" in *unwrapped/lnx64.o/vivado*) return 0;; esac
  done
  return 1
}
rss_now() {
  local p e
  for p in $(ls /proc | grep -E '^[0-9]+$'); do
    e=$(readlink /proc/$p/exe 2>/dev/null) || continue
    case "$e" in *unwrapped/lnx64.o/vivado*)
      awk '/VmRSS/{s+=$2} END{print s}' /proc/$p/status;; esac
  done | awk '{s+=$1} END {printf "%.2f", s/1048576}'
}

if [ "${TPCL_FROM_SYNTH:-0}" != 1 ] && [ "${TPCL_REPORT_ONLY:-0}" != 1 ]; then
  if [ -e "$BR/src" ]; then echo "TPCLRUN_ABORT: $BR/src exists; use a fresh build root"; exit 2; fi
  mkdir -p "$BR/src"
  SHA=$(git -C "$REPO" rev-parse "$COMMIT") || { echo "TPCLRUN_ABORT: bad commit $COMMIT"; exit 2; }
  git -C "$REPO" archive "$SHA" | tar -x -C "$BR/src"
  echo "$SHA" > "$BR/src/TREE_SHA.txt"
fi
echo "TPCLRUN_TREE $(cat "$BR/src/TREE_SHA.txt" 2>/dev/null || echo unknown)"

while vivado_present; do
  echo "TPCLRUN_WAIT $(date -Is): a Vivado is present ($(rss_now) GB); re-check in 120 s"
  sleep 120
done
. "$VIV"
command -v vivado >/dev/null || { echo "TPCLRUN_ABORT: no vivado on PATH"; exit 9; }
echo "TPCLRUN_ENV host=$(hostname) cap=$CAP out=$OUT tag=$TAG"
free -m | head -3

LOG="$OUT/run_$TAG.log"
CGF="$OUT/cgroup_$TAG.txt"
rm -f "$CGF"
unit="tpcl_${TAG}_$$"
( cd "$OUT" && env TPCL_REPO="$BR/src" TPCL_OUT="$OUT" TPCL_TAG="$TAG" TPCL_PERIOD="${TPCL_PERIOD:-5.000}" TPCL_IMPL="${TPCL_IMPL:-default}" \
    systemd-run --user --scope --quiet --unit="$unit" -p MemoryHigh="$CAP" \
    bash -c "cat /proc/self/cgroup > '$CGF'; exec vivado -mode batch -nojournal -log '$OUT/vivado_$TAG.log' -source '$BR/src/sim/ooc_tp_card_link.tcl'" ) > "$LOG" 2>&1 &
pid=$!
t0=$(date +%s)
cgdir=""; cgpeak=NA; cgswap=0; capchk=""
while kill -0 $pid 2>/dev/null; do
  if [ -z "$cgdir" ] && [ -s "$CGF" ]; then
    cgdir="/sys/fs/cgroup$(sed -n 's/^0::\(.*\)$/\1/p' "$CGF")"
    capchk=$(cat "$cgdir/memory.high" 2>/dev/null || echo unreadable)
    echo "TPCLRUN_CAP_READBACK $cgdir memory.high=$capchk"
    if [ "$capchk" != "$(numfmt --from=iec "$CAP")" ]; then
      echo "TPCLRUN_ABORT: the cap did not apply (memory.high=$capchk); stopping pid $pid"
      kill $pid; wait $pid; exit 3
    fi
  fi
  if [ -n "$cgdir" ] && [ -r "$cgdir/memory.peak" ]; then
    cgpeak=$(cat "$cgdir/memory.peak")
    s=$(cat "$cgdir/memory.swap.current" 2>/dev/null || echo 0)
    [ "$s" -gt "$cgswap" ] && cgswap=$s
  fi
  sleep 5
done
wait $pid; rc=$?
wall=$(( $(date +%s) - t0 ))
capb=$(numfmt --from=iec "$CAP")
atcap=no
if [ "$cgpeak" != NA ]; then
  [ $(( cgpeak * 100 )) -ge $(( capb * 99 )) ] && atcap=YES
  cgpeak=$(( cgpeak / 1048576 ))
fi
echo "TPCLRUN_MEM tag=$TAG cgroup_peak_mb=$cgpeak swap_max_mb=$(( cgswap / 1048576 )) at_cap=$atcap wall_s=$wall rc=$rc" | tee "$OUT/mem_$TAG.txt"
grep -E '^TPCL_' "$LOG" > "$OUT/sentinels_$TAG.txt"
if grep -qE "^TPCL_DONE $TAG\$" "$LOG"; then
  echo "TPCLRUN_OK $TAG"
  grep -E '^TPCL_(GATE|WNS|WNS_ALL|WHS_ALL|EXC_AUDIT|UTIL|ROUTE|PBLOCK|CDC_APPLIED)' "$LOG"
  exit 0
fi
echo "TPCLRUN_FAIL $TAG: no TPCL_DONE (rc=$rc)"
grep -E '^ERROR|^CRITICAL WARNING|^TPCL_' "$OUT/vivado_$TAG.log" 2>/dev/null | tail -20
exit 1
