#!/usr/bin/env bash
# jc_bc_lane.sh -- the BC-250 side of a Jungle Cat run: start or stop the broker, and re-zero
# the GDN state between sequences, from the workstation over ssh.
#
#     hw/jc/host/jc_bc_lane.sh start  [--dry-run]   # broker up, gate ^JCBROKER_READY
#     hw/jc/host/jc_bc_lane.sh stop   [--dry-run]   # SIGINT the broker (clean close)
#     hw/jc/host/jc_bc_lane.sh rezero [--dry-run]   # stop, [die scan,] zero GDN state on both dies, start, SEQ_RESET
#     hw/jc/host/jc_bc_lane.sh seqreset [--dry-run] # SEQ_RESET|CLR_ERR on both seams, through the broker
#     hw/jc/host/jc_bc_lane.sh scan   [--dry-run]   # stop, die scan, start, relink (temps after a run)
#     hw/jc/host/jc_bc_lane.sh relink [--dry-run]   # Aurora reset of the die-to-die lane, through the broker
#
# THE LANE AFTER A BRIDGE SCAN (2026-12-03, docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md).
# A sqrl_bridge session leaves the GT PLL unlocked on both dies (LINK_STATUS A 0x5, B 0x705) and
# the lane stays down until the Aurora resets are pulsed.  `relink` runs tools/jc/jc_relink.py
# relink on the BC-250 against the running broker (LINK_CTRL 3, 2 s, 1, 1 s, 0 on both dies,
# keeping bit 2, the TX polarity, as read; then LINK_STATUS polled up to 10 s) and prints
# ^JCLANE_DONE relink A=0x.. B=0x.. after=<s> or ^JCLANE_FAIL relink <why>.  JC_DIE0 is the
# sending die (jc_loop.py --die), JC_DIE1 the receiving one.  `scan` and `rezero` run the same
# relink after restarting the broker whenever they ran a bridge scan (JC_BC_BRIDGE set), print
# ^JCLANE_LINK A=0x.. B=0x.. after=<s>, and fail with ^JCLANE_FAIL if the lane does not return.
#
# TEMPERATURES (2026-12-03, Oren: "in your tests, ideally include temps as well").  The broker
# samples the BMC's regulator telemetry itself during a run (--telemetry-secs, default 5;
# JC_TEMP_SECS overrides, 0 turns it off) and appends every sample to $JC_BCW/telemetry_broker.csv;
# tools/jc/jc_temps.py reads them through the broker's `telemetry` op.  The dies' own SLR
# temperatures are also read by the broker itself (SYSMON scans, Oren's ruling 2026-12-03),
# so the bridge scan below is a fallback, best left OFF: sqrl_bridge leaves a SYSMON_DRP IR
# loaded and the next CoE client's start() resync passes an Update-DR under it. With
# JC_BC_BRIDGE set (the bridge binary's path on the BC-250) `rezero` and `scan` run one
# `jc_telemetry.py --once --print-dies` scan while the broker is stopped and echo its
# ^JCTEL_DIE lines.  A scan that fails prints ^JCLANE_NOTE and the lane goes on: a missing
# temperature is reported as missing, it never fails a run.
#
# REZERO ENDS WITH A SEQ_RESET (2026-12-04, pcont review C1).  The USER4 zero rewrites the GDN
# state in HBM and moves no position: the seam's cur_pos and the engine's tok_pos stay where the
# last sequence left them.  A prompt-cache client (llmvhdl_server --jc-loop-cache) holding that
# sequence would then CONTINUE at a position the dies still report, over a zeroed recurrent
# state, and nothing on the card could refuse it.  So after the new broker is up (and the lane
# relinked, when a bridge scan ran) `seq_reset_dies` runs tools/jc/jc_relink.py seqreset: CTRL
# SEQ_RESET|CLR_ERR on both seams over the broker's host path, read back 0/0 with no error,
# ^JCLANE_SEQRESET A=0/0 B=0/0, or ^JCLANE_FAIL.  A zeroed state IS position 0.  `seqreset`
# alone runs the same step against the running broker.
#
# WHY REZERO EXISTS (runbook gap 4, 2026-10-09).  The FK33 host zeroes the WHOLE GDN state
# region (hbm.gdn_state_base, hbm.gdn_state_bytes: recurrent mantissas, exponents and the
# conv-tap reservation, tools/hbm_map.py:437-439) before EVERY question: fk33_chat.sh:168-173
# and fk33_chat2.sh:131-135, which fk33_ctxtest.sh (one chat2 per run) and
# server/llmvhdl_server.py (one chat2 per question) both go through.  run_prompt's
# --seq-reset clears only the seam's and the engine's positions (run_prompt.c, the
# `seq-reset` comment).  The JC must do the same as the FK33, but the JC transport refuses
# HBM writes and the spec keeps HBM writes with the USER4 loader alone
# (docs/superpowers/specs/2026-10-07-jc-engine-composition-design.md, CORRECTION 2026-10-07
# (second)), so the zero goes in through coe_load.py with the broker stopped (one BMC owner,
# spec section 4: "The broker and coe_load.py are separate lanes and never hold the BMC at
# once").  The ssh socket forward on the workstation survives this: it connects to the
# remote path per connection.
#
# ENVIRONMENT (nothing here is committed: addresses and DNAs live outside the repo)
#   JC_BC            ssh target for the BC-250, user@address (required)
#   JC_BMC           the board BMC's address (required)
#   JC_BCW           absolute, non-/tmp work dir on the BC-250 holding card0/ and card1/
#                    (side_gdn.json + gdn_zero.bin from hw/jc/host/jc_side_image.py) (required)
#   JC_BC_MAN0/1     the manifests on the BC-250 of the images on card 0's / card 1's die,
#                    e.g. ~/jc_models/qwen38-27b-card0-b0-32/manifest.json and
#                    ~/jc_models/qwen38-27b-card1-b33-63/manifest.json (required for start)
#   JC_DIE0 / JC_DIE1   card 0's / card 1's die (default A / B)
#   JC_CHAIN         default AB;  JC_BC_DIES  die record on the BC-250 (default ~/jc_dies.json)
#   JC_BC_REPO       the repo on the BC-250 (default /home/orencollaco/GitHub/llama.vhdl)
#   JC_BC_BRIDGE     sqrl_bridge on the BC-250 (optional: enables the die scan in rezero/scan)
#   JC_TEMP_SECS     the broker's --telemetry-secs (default 5; 0 = off)
#   JC_TEMP_SETUP    the broker's --telemetry-setup (default page, none when JC_TEMP_SECS=0; bridge, bridge2, or a comma
#                    list of page,1201,1202[.A|.B]: the bridge's per-connection BMC setup, for
#                    the 2026-12-03 bisection; needs JC_TEMP_SECS > 0)
#   JC_TEMP_SYSMON   1 enables the SYSMON DRP reads (default 0: the BMC refuses them, 2026-12-03)
#   JC_TEMP_REGS     0 adds --no-telemetry-regulators
#
# Sentinels, line-anchored: ^JCLANE_DONE <cmd>, ^JCLANE_FAIL.  --dry-run prints the remote
# script with every line prefixed `DRYRUN| ` and runs nothing; it never prints a sentinel.
# A real run drives the board: the main session or Oren runs it, never a subagent.
set -uo pipefail
DRY=0; CMD=""
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    start|stop|rezero|scan|relink|seqreset) CMD="$a" ;;
    *) echo "usage: jc_bc_lane.sh start|stop|rezero|scan|relink|seqreset [--dry-run]" >&2; exit 2 ;;
  esac
done
[[ -n "$CMD" ]] || { echo "usage: jc_bc_lane.sh start|stop|rezero|scan|relink|seqreset [--dry-run]" >&2; exit 2; }
need() { [[ -n "${!1:-}" ]] || { echo "jc_bc_lane.sh: $1 is not set" >&2; exit 2; }; }
need JC_BC; need JC_BMC; need JC_BCW
[[ "$JC_BCW" == /* && "$JC_BCW" != /tmp* ]] || { echo "jc_bc_lane.sh: JC_BCW must be absolute and not under /tmp" >&2; exit 2; }
if [[ $CMD != stop && $CMD != relink && $CMD != seqreset ]]; then need JC_BC_MAN0; need JC_BC_MAN1; fi
DIE0="${JC_DIE0:-A}"; DIE1="${JC_DIE1:-B}"; CHAIN="${JC_CHAIN:-AB}"
[[ "$DIE0" =~ ^[AB]$ && "$DIE1" =~ ^[AB]$ && "$DIE0" != "$DIE1" ]] || { echo "jc_bc_lane.sh: JC_DIE0/JC_DIE1 must be A and B in some order" >&2; exit 2; }
[[ "$CHAIN" =~ ^(AB|BA)$ ]] || { echo "jc_bc_lane.sh: JC_CHAIN must be AB or BA" >&2; exit 2; }
BREPO="${JC_BC_REPO:-/home/orencollaco/GitHub/llama.vhdl}"
TSECS="${JC_TEMP_SECS:-5}"
[[ "$TSECS" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "jc_bc_lane.sh: JC_TEMP_SECS must be a number of seconds" >&2; exit 2; }
# default: the PMBus PAGE write alone, which the BMC needs before it answers regulator reads
# (silicon bisection 2026-12-03: none -> 0x8000000e on every sample; page -> 37/37 samples, link
# untouched); none when telemetry is off
if [[ -n "${JC_TEMP_SETUP:-}" ]]; then TSETUP=$JC_TEMP_SETUP
elif [[ "$TSECS" == 0 ]]; then TSETUP=none; else TSETUP=page; fi
[[ "$TSETUP" =~ ^[A-Za-z0-9.,]+$ ]] || { echo "jc_bc_lane.sh: JC_TEMP_SETUP must be none, bridge, bridge2 or a list like page,1201,1202.B" >&2; exit 2; }
if [[ "$TSETUP" != none && "$TSECS" =~ ^0+([.]0+)?$ ]]; then
  echo "jc_bc_lane.sh: JC_TEMP_SETUP is sent before a telemetry sample: it needs JC_TEMP_SECS > 0" >&2; exit 2
fi
TFLAGS="--telemetry-setup $TSETUP"
# SYSMON DRP reads default OFF: on silicon (2026-12-03) the BMC refuses them (0x8000000e) even
# after the PAGE setup, and each refusal costs a connection reset; JC_TEMP_SYSMON=1 to retry
case "${JC_TEMP_SYSMON:-0}" in 1) ;; 0) TFLAGS+=" --no-telemetry-sysmon" ;; *) echo "jc_bc_lane.sh: JC_TEMP_SYSMON must be 0 or 1" >&2; exit 2 ;; esac
case "${JC_TEMP_REGS:-1}" in 1) ;; 0) TFLAGS+=" --no-telemetry-regulators" ;; *) echo "jc_bc_lane.sh: JC_TEMP_REGS must be 0 or 1" >&2; exit 2 ;; esac
DIESF="${JC_BC_DIES:-\$HOME/jc_dies.json}"
q() { printf '%q' "$1"; }
# A remote path: a leading ~/ becomes the BC-250's "$HOME"/ (a quoted ~ would not expand there).
rq() { if [[ "$1" == "~/"* ]]; then printf '"$HOME"/%q' "${1#\~/}"; else q "$1"; fi; }

# ---- the remote script (bash on the BC-250; its login shell is fish, hence `bash -s`) ----
remote() {
cat <<EOF
set -uo pipefail
REPO=$(rq "$BREPO"); W=$(q "$JC_BCW"); BMC=$(q "$JC_BMC"); CHAIN=$CHAIN; DIES="$DIESF"
BRIDGE=$(if [[ -n "${JC_BC_BRIDGE:-}" ]]; then rq "$JC_BC_BRIDGE"; fi)
cd "\$REPO" || { echo "JCLANE_FAIL no repo at \$REPO"; exit 1; }
# The broker is identified by its pid file AND by /proc/PID/exe (python) AND /proc/PID/cwd
# (the repo), never by a command-line match (CLAUDE.md).
broker_pid() {
  local p; p=\$(cat "\$W/broker.pid" 2>/dev/null) || return 1
  [[ "\$p" =~ ^[0-9]+\$ && -d /proc/\$p ]] || return 1
  [[ "\$(readlink /proc/\$p/exe)" == *python* && "\$(readlink /proc/\$p/cwd)" == "\$REPO" ]] || return 1
  echo "\$p"
}
foreign_broker() {   # a live broker from another tree is invisible to broker_pid: refuse loudly (2026-12-02)
  local p c; p=\$(cat "\$W/broker.pid" 2>/dev/null) || return 0
  [[ "\$p" =~ ^[0-9]+\$ && -d /proc/\$p ]] || return 0
  [[ "\$(readlink /proc/\$p/exe)" == *python* ]] || return 0
  c=\$(readlink /proc/\$p/cwd)
  [[ "\$c" == "\$REPO" ]] && return 0
  echo "JCLANE_FAIL broker pid \$p (\$W/broker.pid) runs from \$c, not \$REPO: stop it with JC_BC_REPO=\$c first"; exit 1
}
stop_broker() {
  foreign_broker
  local p; p=\$(broker_pid) || { echo "broker: none running (pid file \$W/broker.pid)"; return 0; }
  kill -INT "\$p"
  for i in \$(seq 1 30); do [[ -d /proc/\$p ]] || break; sleep 1; done
  if [[ -d /proc/\$p ]]; then echo "JCLANE_FAIL broker pid \$p did not exit 30 s after SIGINT"; exit 1; fi
  echo "broker: pid \$p stopped"
}
start_broker() {
  foreign_broker
  if broker_pid > /dev/null; then echo "JCLANE_FAIL a broker is already running (pid \$(broker_pid))"; exit 1; fi
  nohup python3 tools/jc/jc_broker.py serve --bmc "\$BMC" --chain \$CHAIN --dies "\$DIES" \\
      --sock "\$W/broker.sock" --manifest $DIE0=$(rq "${JC_BC_MAN0:-}") --manifest $DIE1=$(rq "${JC_BC_MAN1:-}") \\
      --telemetry-secs $TSECS --telemetry-csv "\$W/telemetry_broker.csv" $TFLAGS \\
      > "\$W/broker.out" 2> "\$W/broker.err" < /dev/null &
  echo \$! > "\$W/broker.pid"
  for i in \$(seq 1 30); do grep -qE '^JCBROKER_(READY|ABORT)' "\$W/broker.out" && break; sleep 1; done
  cat "\$W/broker.out"
  grep -qE '^JCBROKER_READY ' "\$W/broker.out" || { echo "JCLANE_FAIL the broker did not print JCBROKER_READY (see \$W/broker.out, broker.err)"; exit 1; }
}
scan_dies() {  # one sqrl_bridge scan with the broker stopped: the dies' SLR temperatures
  if [[ -z "\$BRIDGE" ]]; then echo "JCLANE_NOTE no JC_BC_BRIDGE: no die temperature scan"; return 0; fi
  mkdir -p "\$W/telemetry"
  timeout 90 python3 tools/jc/jc_telemetry.py --bmc "\$BMC" --bridge "\$BRIDGE" --dies "\$DIES" \\
      --out "\$W/telemetry" --once --print-dies > "\$W/scan.log" 2>&1
  grep -hE '^(JCTEL_DIE|ALARM|SKIP) ' "\$W/scan.log"
  grep -qE '^JCTEL_DIE ' "\$W/scan.log" || echo "JCLANE_NOTE die temperature scan gave no JCTEL_DIE line (see \$W/scan.log): temperatures missing"
  return 0
}
relink_link() {  # \$1 = what the lines name ("relink", or "scan: after the bridge scan")
  local out d f
  out=\$(timeout 60 python3 tools/jc/jc_relink.py relink --sock "\$W/broker.sock" --die $DIE0 --die2 $DIE1 2>&1)
  printf '%s\n' "\$out" >> "\$W/relink.log"
  grep -hE '^jc_relink: ' <<< "\$out"
  d=\$(grep -E '^JCRELINK_DONE ' <<< "\$out" | tail -1)
  if [[ -n "\$d" ]]; then
    if [[ "\$1" == relink ]]; then echo "JCLANE_DONE relink \${d#JCRELINK_DONE }"; else echo "JCLANE_LINK \${d#JCRELINK_DONE }"; fi
    return 0
  fi
  f=\$(grep -E '^JCRELINK_FAIL' <<< "\$out" | tail -1)
  echo "JCLANE_FAIL \$1: the lane did not come back: \${f:-jc_relink.py printed no JCRELINK_ line (see \$W/relink.log)}"
  exit 1
}
relink_after_scan() {  # a bridge session drops the GT PLL on both dies: always reset the lane after one
  if [[ -z "\$BRIDGE" ]]; then return 0; fi
  relink_link "\$1: after the bridge scan"
}
seq_reset_dies() {  # \$1 = what the lines name ("rezero" or "seqreset"); needs the broker up
  local out d f
  out=\$(timeout 60 python3 tools/jc/jc_relink.py seqreset --sock "\$W/broker.sock" --die $DIE0 --die2 $DIE1 2>&1)
  printf '%s\n' "\$out" >> "\$W/seqreset.log"
  d=\$(grep -E '^JCSEQRESET_DONE ' <<< "\$out" | tail -1)
  if [[ -n "\$d" ]]; then
    if [[ "\$1" == seqreset ]]; then echo "JCLANE_DONE seqreset \${d#JCSEQRESET_DONE }"; else echo "JCLANE_SEQRESET \${d#JCSEQRESET_DONE }"; fi
    return 0
  fi
  f=\$(grep -E '^JCSEQRESET_FAIL' <<< "\$out" | tail -1)
  echo "JCLANE_FAIL \$1: SEQ_RESET after the zero: \${f:-jc_relink.py printed no JCSEQRESET_ line (see \$W/seqreset.log)}"
  exit 1
}
zero_die() {   # \$1 = card number, \$2 = die
  local s="\$W/card\$1/side_gdn.json"
  [[ -f "\$s" ]] || { echo "JCLANE_FAIL missing \$s (hw/jc/host/jc_side_image.py, runbook 3.2)"; exit 1; }
  # --append: the die already holds the image (and earlier side loads), so this plan's
  # frames go on the wire after the die's last seq; --ckpt: the default checkpoint dir
  # (/mnt/storage/fk33_builds/jc_load) does not exist on the BC-250 (PermissionError,
  # 2026-10-09)
  # The BMC drops CoE connections every ~290 s; an append cannot --resume, so a lost
  # link reruns the whole append (31 s), at most three times (2026-12-02)
  local t
  for t in 1 2 3; do
    python3 tools/jc/coe_load.py load "\$s" --bmc "\$BMC" --chain \$CHAIN --die \$2 --dies "\$DIES" \\
        --append --ckpt "\$W/ckpt/rezero_\$2.json" > "\$W/rezero_load_\$2.log" 2>&1
    grep -hE '^(JCLOAD_DONE|JCLOAD_ABORT)' "\$W/rezero_load_\$2.log"
    grep -qE '^JCLOAD_ABORT connection lost' "\$W/rezero_load_\$2.log" || break
  done
  grep -qE '^JCLOAD_DONE ' "\$W/rezero_load_\$2.log" || { echo "JCLANE_FAIL GDN zero load on die \$2 (see \$W/rezero_load_\$2.log)"; exit 1; }
  for t in 1 2 3; do
    python3 tools/jc/coe_load.py verify "\$s" --bmc "\$BMC" --chain \$CHAIN --die \$2 --dies "\$DIES" \\
        --ckpt "\$W/ckpt/rezero_verify_\$2.json" > "\$W/rezero_verify_\$2.log" 2>&1
    grep -qE '^JCLOAD_ABORT connection lost' "\$W/rezero_verify_\$2.log" || break
  done
  grep -hE '^JCVERIFY_(PASS|FAIL)' "\$W/rezero_verify_\$2.log"
  grep -qE '^JCVERIFY_PASS [0-9]+ pieces, 0 bad' "\$W/rezero_verify_\$2.log" || { echo "JCLANE_FAIL GDN zero verify on die \$2 (see \$W/rezero_verify_\$2.log)"; exit 1; }
}
EOF
case "$CMD" in
  start)  echo "start_broker" ;;
  stop)   echo "stop_broker" ;;
  rezero) printf '%s\n' "stop_broker" "scan_dies" "zero_die 0 $DIE0" "zero_die 1 $DIE1" "start_broker" "relink_after_scan rezero" "seq_reset_dies rezero" ;;
  scan)   printf '%s\n' "stop_broker" "scan_dies" "start_broker" "relink_after_scan scan" ;;
  relink) echo "relink_link relink" ;;
  seqreset) echo "seq_reset_dies seqreset" ;;
esac
[[ $CMD == relink || $CMD == seqreset ]] || echo "echo \"JCLANE_DONE $CMD\""
}

if [[ $DRY == 1 ]]; then
  echo "DRYRUN ssh $(q "$JC_BC") bash -s <<REMOTE"
  remote | sed 's/^/DRYRUN| /'
  echo "DRYRUN REMOTE"
  exit 0
fi
OUT=$(remote | ssh "$JC_BC" 'bash -s' 2>&1)
printf '%s\n' "$OUT"
if grep -qE "^JCLANE_DONE $CMD( |\$)" <<< "$OUT" && ! grep -qE '^JCLANE_FAIL' <<< "$OUT"; then
  exit 0
fi
grep -qE '^JCLANE_FAIL' <<< "$OUT" || echo "JCLANE_FAIL $CMD: the remote script ended without JCLANE_DONE (ssh or bash failed)"
exit 1
