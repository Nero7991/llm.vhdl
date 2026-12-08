# env_tp3.sh -- sourced by every TP phase 3 silicon script in this directory (S0-S5).
# Plan: llama.vhdl-tp1 docs/superpowers/plans/2026-12-05-jc-tp-phase3.md, section S.
# Shape copied from /mnt/storage/fk33_builds/jccard_tp1b/silicon/env_tp1b.sh.
#
# The caller sets DRY=1 (--dry-run) or DRY=0 BEFORE sourcing.  In dry-run nothing here touches
# the network: the BC-250 address is a placeholder and every command goes through `x`, which
# prints it.  Nothing is written outside $W, and in dry-run nothing is written at all except the
# caller's own dry-run transcript.
: "${DRY:=0}"
P=/mnt/storage/fk33_builds/jccard_tp3_silicon_prep          # scripts (this directory)
W=$P                                                         # run outputs (same dir, as phase 1; fixed: rm paths are literal)
REPO=/home/orencollaco/GitHub/llama.vhdl-tp1                 # the tp1 worktree: jc_tp3.py, jc_loop --tp3
MAINREPO=/home/orencollaco/GitHub/llama.vhdl

# ---- the bitstream: SET WHEN THE BUILD LANDS (one image on both dies) ----------------------
# e.g. BIT=/mnt/storage/fk33_builds/jccard_tp3d/<...>.bit  (copied to the BC-250 as $BCW/jccard_tp3.bit)
BIT=/mnt/storage/fk33_builds/jccard_tp3g/proj/jc_card.bit
BC_BIT_NAME=jccard_tp3.bit
# the smallest design on hand, for parking the dies after a temperature trip (2026-12-05 record)
CENSUS_BIT_NAME=jc_census.bit

# ---- images (plan Task 2, tp1-ledger "sixth agent: phase 3 Task 2") ------------------------
M=/mnt/storage/llama-models
MAN0=$M/qwen38-27b-tp3-die0-emb-r2/manifest.json      # die 0 (role 0, die A): half 0, LM rows 0..120,959
MAN1=$M/qwen38-27b-tp3-die1-emb-r2/manifest.json      # die 1 (role 1, die B): half 1, LM rows 120,960..248,319
# Both dies take the -emb manifest: under phase 3 each die embeds every token itself (plan D4),
# so both need the gather table (side_emb.json) and the KV layout that leaves room for it.
PROG0=/mnt/storage/fk33_builds/scratch/tp1/recslot/prog/die0_fromemb   # token.dtbl/.rel/.arena (985 steps, 599 A jobs)
PROG1=/mnt/storage/fk33_builds/scratch/tp1/recslot/prog/die1_fromemb   # (986 steps, 600 A jobs)
RUN0=$W/card0; RUN1=$W/card1                       # programs + side images (prep_side_tp3.sh)
TP_ROW_BASE=0,120960                               # ROW_BASE per die (Task 7 / Task 9 rulings)
# Expected JCVERIFY_PASS piece counts: coe_load.plan_frames(manifest, die) range frames,
# computed offline by count_pieces.py (piece_counts.txt, 2026-12-05).
PIECES0=13946; PIECES1=13946
EMB=$M/qwen38-27b-mv4i/token_embd.weight.mv4i
QTK=$MAINREPO/build_artifacts_tok/qwen35_9b.qtk

# ---- the board and the BC-250 ---------------------------------------------------------------
BMC=198.51.100.85
BCW=/home/labuser/jctp3                            # BC-250 run dir: card0/ card1/ broker.sock telemetry_broker.csv
BC_MAN0='~/jc_models/qwen38-27b-tp3-die0-emb-r2/manifest.json'
BC_MAN1='~/jc_models/qwen38-27b-tp3-die1-emb-r2/manifest.json'
DIE0=A; DIE1=B
SOCK=$W/broker.sock                                 # the ssh forward of $BCW/broker.sock
FWD=$W/fwd.ctl
BC_USER=labuser

# Resolve the BC-250's address every time (DHCP; CLAUDE.md "the second machine").
tp3_resolve_bc() {
  if [[ $DRY == 1 ]]; then
    echo "DRYRUN ssh labuser@192.0.2.1 grep -i cachyos /var/lib/misc/dnsmasq.leases  (address resolved at run time)"
    BC=$BC_USER@BC_ADDR_RESOLVED_AT_RUN_TIME
  else
    local ip
    ip=$(ssh -o ConnectTimeout=5 labuser@192.0.2.1 "grep -i cachyos /var/lib/misc/dnsmasq.leases" 2>/dev/null \
         | awk '{print $3}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | tail -1)
    [[ -n "$ip" ]] || { echo "TP3_ENV_FAIL cannot resolve the BC-250 address from the dnsmasq leases"; return 1; }
    BC=$BC_USER@$ip
  fi
  export BC JC_BC=$BC
}

export REPO W SOCK BMC BCW
export JC_SOCK=$SOCK JC_BMC=$BMC JC_BCW=$BCW JC_BC_MAN0=$BC_MAN0 JC_BC_MAN1=$BC_MAN1
export JC_DIE0=$DIE0 JC_DIE1=$DIE1
export JC_BC_REPO=/home/labuser/relay_tree           # TODO: must hold the tp1 branch's tools/jc (sync first)

# ---- helpers --------------------------------------------------------------------------------
STATE=$W/.tp3_run_state       # read by tempwatch_tp3.sh: "<run|broker_down|idle> <step/why> <epoch> <step pid>"
# The step's identity, inherited by children (jc_ctxtest's JC_PREP runs prep_rezero_tp3.sh in a
# subshell, whose $$ is not the step's): set once by each step, exported.
: "${TP3_STEP:=none}"; : "${TP3_STEP_PID:=$$}"; export TP3_STEP TP3_STEP_PID
TRIPPED=$W/.tp3_tripped       # written by tempwatch_tp3.sh on a trip; every step refuses while it exists

# x CMD...  run it, or print it in dry-run
x() {
  if [[ $DRY == 1 ]]; then echo "DRYRUN $(printf '%q ' "$@")"; return 0; fi
  "$@"
}
# xo OUT CMD...  run with stdout+stderr to OUT, or print it
xo() {
  local o="$1"; shift
  if [[ $DRY == 1 ]]; then echo "DRYRUN $(printf '%q ' "$@")> $o 2>&1"; return 0; fi
  "$@" > "$o" 2>&1
}
# say: one line to stdout and the step log ($LOG, set by the step)
say() { if [[ $DRY == 1 ]]; then echo "DRYRUN say $*"; else echo "$*" | tee -a "${LOG:-/dev/null}"; fi; }

# Written whole to a temp name and renamed, so tempwatch never reads half a line.
_state() {
  if [[ $DRY == 1 ]]; then echo "DRYRUN state: $1 $2 <epoch> $TP3_STEP_PID > $STATE"; return 0; fi
  echo "$1 $2 $(date +%s) $TP3_STEP_PID" > "$STATE.new" && mv -f "$STATE.new" "$STATE"
}
state_run()         { _state run "$TP3_STEP"; trap state_idle EXIT; }   # the trap only once a run is declared
state_broker_down() { _state broker_down "$1"; }      # $1 = why
state_idle()        { _state idle "$TP3_STEP"; }
# Every step: tp3_step NAME at the top (after sourcing); state_run later declares the run and arms
# the EXIT trap that returns the state to idle (a refusal before state_run leaves the state alone).
tp3_step() {
  TP3_STEP=$1; TP3_STEP_PID=$$; export TP3_STEP TP3_STEP_PID
  LOG=$W/$1.log
  if [[ $DRY == 0 ]]; then cd "$W" || exit 1; fi   # tempwatch identifies the step by /proc/PID/cwd == $W
}

# The preflight every step runs before it touches the board.
tp3_preflight() {   # $1 = step name
  if [[ -e "$TRIPPED" ]]; then
    echo "TP3_REFUSED $1: $TRIPPED exists (tempwatch tripped: $(head -1 "$TRIPPED")); read it, park or cool the dies, remove it by hand"
    return 1
  fi
  if [[ $DRY == 1 ]]; then echo "DRYRUN check tempwatch_tp3.sh runs (pid file $W/tempwatch.pid, /proc/PID/cwd == $W)"; return 0; fi
  local p; p=$(cat "$W/tempwatch.pid" 2>/dev/null)
  if [[ ! "$p" =~ ^[0-9]+$ || ! -d /proc/$p || "$(readlink /proc/$p/cwd)" != "$W" ]]; then
    echo "TP3_REFUSED $1: tempwatch_tp3.sh is not running (start it first: nohup bash $P/tempwatch_tp3.sh > $W/tempwatch.out 2>&1 &)"
    return 1
  fi
  [[ -S "$SOCK" ]] || { echo "TP3_REFUSED $1: no broker socket forward at $SOCK (s0_link.sh sets it up)"; return 1; }
  return 0
}

# A temperature line for the log (broker telemetry; never part of a verdict).
tp3_temps() {   # $1 = label
  if [[ $DRY == 1 ]]; then echo "DRYRUN python3 $REPO/tools/jc/jc_temps.py --sock $SOCK | tail -4   ($1)"; return 0; fi
  echo "TEMPS $1 $(date -Is)" | tee -a "${LOG:-/dev/null}"
  [[ -n "${BC:-}" ]] || tp3_resolve_bc > /dev/null || return 0
  # the broker's own samples (columns by header name); jc_temps.py has no one-shot read mode
  timeout 30 ssh -o ConnectTimeout=10 "$BC" "head -1 $BCW/telemetry_broker.csv; tail -4 $BCW/telemetry_broker.csv" 2>&1 \
    | awk -F, 'NR==1{for(i=1;i<=NF;i++)c[$i]=i; next}
               {printf "TEMP die=%s ts=%s slr0=%s slr1=%s vrm=%s vrm_a=%s\n", $c["slot"],$c["ts"],$c["slr0_temp"],$c["slr1_temp"],$c["vrm_temp"],$c["vrm_a"]}' \
    | tail -2 | tee -a "${LOG:-/dev/null}"
}

# The GDN re-zero between sequences, with the broker-down window declared to tempwatch.
# Used as jc_ctxtest's JC_PREP (through prep_rezero_tp3.sh) and by s4.
tp3_rezero() {   # $1 = log file; the state returns to `run` afterwards, whatever the outcome
  state_broker_down rezero
  local rc=0
  if [[ $DRY == 1 ]]; then
    echo "DRYRUN bash $REPO/hw/jc/host/jc_bc_lane.sh rezero > $1 2>&1"
  else
    bash "$REPO/hw/jc/host/jc_bc_lane.sh" rezero > "$1" 2>&1 || rc=1
    grep -qE '^JCLANE_DONE rezero' "$1" && ! grep -qE '^JCLANE_FAIL' "$1" || rc=1
  fi
  _state run "$TP3_STEP"     # back to run, WITHOUT arming an EXIT trap (prep_rezero_tp3.sh is a child)
  return $rc
}
