#!/usr/bin/env bash
# jc_ctxtest.sh -- the context tests on the Jungle Cat, run after every JC card build.
# Port of hw/fk33/host/fk33_ctxtest.sh with the transport swapped to the JC broker
# (tools/jc/jc_broker.py over a Unix socket, server/fk33_transport_jc.c).
#
#     hw/jc/host/jc_ctxtest.sh pair   <outdir> [N] [--dry-run]   # die A = card 0, die B = card 1
#     hw/jc/host/jc_ctxtest.sh single <outdir> [N] [--dry-run]   # one die (JC_DIE, default A)
#     hw/jc/host/jc_ctxtest.sh pair   <outdir> [N] --tp3 --ref-ids <dir> [--dry-run]
#
# Standing instruction (CLAUDE.md, "AFTER EVERY CARD BUILD"): N = 500, input and output,
# each run twice, gate on ^CTXTEST_PASS.  WHY the repeats and the dumps: see the header of
# hw/fk33/host/fk33_ctxtest.sh (build 19's position-32 hang, 2 in 15 passes).
#
# WHAT IT RUNS, each REPEATS times (default 2):
#   input   a real-text prompt of exactly N ids (tools/ctx_prompt.py), 1 id out.
#   output  a 16-id prompt, then generation with the stop token DISABLED (`--stop -1`)
#           until N GOs have run.
# WHAT IT CHECKS, per run: rc 0, run_prompt's `timing` line reports exactly N GOs, and every
# die's seam shows err=0 afterwards (hw/jc/host/jc_seam.py seam, fk33ctl.py's own report
# read through the broker).  Across the repeats: identical generated ids.  Stops at the
# first failure.
#
# DIFFERENCES FROM THE FK33 SCRIPT, and why:
#   - No fk33_chat2.sh.  That wrapper writes the token program's arena and zeroes the GDN
#     state through H2C DMA; the JC transport refuses every HBM write (mem_write is -EPERM,
#     server/fk33_transport_jc.c) and only coe_load.py writes HBM, on the BMC the broker
#     holds.  So the token programs are generated beforehand (JC_RUN0/JC_RUN1 hold
#     token.dtbl and token.rel) and the arena is loaded by coe_load.py beforehand
#     (docs/superpowers/plans/2026-10-09-jc-silicon-runbook.md).
#   - THE GDN STATE IS RE-ZEROED BEFORE EVERY RUN, as the FK33 does: fk33_ctxtest.sh runs
#     one fk33_chat2.sh per run, and chat2 zeroes hbm.gdn_state_bytes at gdn_state_base on
#     both cards before run_prompt (fk33_chat2.sh:131-135; fk33_chat.sh:168-173).  JC_PREP
#     is run before EVERY run and defaults to `bash hw/jc/host/jc_bc_lane.sh rezero` (stop
#     the broker, coe_load.py side_gdn.json on both dies, verify, restart the broker), which
#     needs that script's environment (JC_BC, JC_BMC, JC_BCW, JC_BC_MAN0/1).  JC_NO_REZERO=1
#     skips it, and the script then says the state is NOT re-zeroed.
#   - run_prompt is invoked directly with `--jc SOCK --jc-die D [--jc-die2 D2]` (added
#     2026-10-09, server/tests/test_run_prompt_jc.py).  A real run still refuses unless
#     `run_prompt --help` lists `--jc`; --dry-run does not need the binary.
#   - The broker serves ONE client: run_prompt and jc_seam.py take turns, never overlap.
#
# ENVIRONMENT
#   JC_SOCK              the broker's Unix socket as seen from THIS host (required)
#   JC_RUN0 / JC_RUN1    token program dirs (token.dtbl, token.rel) for card 0 / card 1
#   JC_MAN0 / JC_MAN1    the manifests of the images resident on card 0's / card 1's die
#   JC_DIE0 / JC_DIE1    pair mode dies (default A / B);  JC_DIE  single mode die (default A)
#   JC_EMBED             token embedding (default the 27B mv4i)
#   JC_QTK               tokenizer (default build_artifacts_tok/qwen35_9b.qtk: the 27B GGUF's
#                        tokens and merges hash identical to the 9B's, checked 2026-10-09)
#   JC_PREP              shell command run before every run (default: the GDN re-zero,
#                        `bash <repo>/hw/jc/host/jc_bc_lane.sh rezero`)
#   JC_NO_REZERO=1       run no JC_PREP at all (the GDN state carries over between runs)
#   RUN_PROMPT           default <repo>/server/run_prompt
#   REPEATS (2), TESTS ("input output")
#   JC_LOOP=1            run the generation on the fabric loop (plan 2026-11-04 Task 7):
#                        run_prompt --open-only streams the programs (its ids go to
#                        <tag>.open.ids), then tools/jc/jc_loop.py drives the run from the same
#                        prompt, embedding (JC_EMBED) and dies; the GO count is jc_loop.py's
#                        `timing` line, and the run also needs ^JCLOOP_DONE in its output.
#   JC_LINK_CHECK (1)    pair mode with JC_LOOP=1: after JC_PREP and before each run, read the
#                        die-to-die lane (tools/jc/jc_relink.py check, read-only) and stop with
#                        `CTXTEST_FAIL <tag>: link not up: A=0x.. B=0x.. (...); run jc_bc_lane.sh
#                        relink` unless it reads ^JCLINK_OK (2026-12-03: a sqrl_bridge session
#                        unlocks the GT PLL on both dies and the lane stays down until an Aurora
#                        reset; docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md).
#                        jc_loop.py makes the same check itself before START; a refusal of its
#                        own is named the same way.  0 skips the check here (jc_loop's stays).
#
# TEMPERATURES (2026-12-03, Oren: "in your tests, ideally include temps as well"), on unless
# JC_TEMPS=0.  Before each run tools/jc/jc_temps.py marks the broker's telemetry ring (one
# fresh sample); after it, before the seam dumps, it collects every sample the broker took
# during the run (one every --telemetry-secs, default 5 s, between requests) into
# <tag>.temps.csv and prints, per die, into the log:
#   CTXTEST_TEMP run=<tag> die=<d> max_slr0=.. max_slr1=.. slr_from=.. vrm_max=.. vrm_a_max=..
#                vccint_min=.. hbm_a_max=.. samples=.. missing=.. span_s=..
# vrm_* are the VCCINT regulator's (temperature, current, volts) during the run; max_slr0/1
# are the dies' own SLR temperatures, read by the broker's SYSMON scans DURING the run
# (slr_from=run(n), Oren's ruling 2026-12-03). Only if the broker has no SYSMON values do they
# fall back to the sqrl_bridge scan jc_bc_lane.sh runs with the broker stopped in this run's
# JC_PREP (JC_BC_BRIDGE set; slr_from=pre(-Ns)). JC_BC_BRIDGE is no longer needed and is best
# left unset: the bridge leaves a SYSMON_DRP IR loaded, and the next CoE client's start()
# resync then passes an Update-DR under it. With it set, the scan in the NEXT run's prep (or,
# for the last run, a final `jc_bc_lane.sh scan`) gives after-run values:
#   CTXTEST_TEMP_POST run=<tag> die=<d> slr0=.. slr1=.. delay_s=<s after the run ended>
# Anything not measured is `na`; telemetry never changes the verdict.
#
# TP PHASE 3 (--tp3 --ref-ids DIR; pair mode only; plan docs/superpowers/plans/2026-12-05-jc-tp-
# phase3.md Task 9 and step S5).  The run goes through the fabric loop (JC_LOOP=1 is implied) with
# `jc_loop.py --tp3 --tp-row-base $JC_TP_ROW_BASE --tp3-json <tag>.tp3.json` (both dies ROLE_SINGLE,
# the TP link cell between them, the cross-die id compare and every TP latch checked by jc_loop
# itself; JC_TP_ROW_BASE=R0,R1 is REQUIRED, the programs' LM head split; JC_TP_MASKS=AB,BA, default
# 0xF,0xF, the lane masks given to both jc_loop.py and the lane check).  DIR is phase 1's
# captured context test (any outdir of this script holding <test>_r1.ids and prompt_<test>.txt for
# every test in TESTS): before any run each reference file must exist, and this run's
# prompt_<test>.txt must equal the reference's byte for byte (same N, same tokenizer); after each
# run its ids must equal DIR/<test>_r1.ids, else CTXTEST_FAIL.  The lane check before each run is
# `hw/jc/host/jc_tp3.py status` on the pair (gate: ^JCTP3_LINK_OK for both dies, the lanes the
# run will configure; a JCTP3_LINK_DOWN line is CTXTEST_FAIL ...; run jc_tp3.py relink).
#
# Sentinels, line-anchored: ^CTXTEST_RUN, ^CTXTEST_PASS, ^CTXTEST_FAIL.  --dry-run prints
# every command prefixed `DRYRUN ` and creates nothing; it never prints a sentinel.
# A real run drives the board through the broker: the main session or Oren runs it,
# never a subagent.
set -uo pipefail
DRY=0
TP3=0
REF=""
ARGS=()
_want_ref=0
for a in "$@"; do
  if [[ $_want_ref == 1 ]]; then REF="$a"; _want_ref=0; continue; fi
  case "$a" in
    --dry-run) DRY=1 ;;
    --tp3) TP3=1 ;;
    --ref-ids) _want_ref=1 ;;
    --ref-ids=*) REF="${a#--ref-ids=}" ;;
    *) ARGS+=("$a") ;;
  esac
done
[[ $_want_ref == 0 ]] || { echo "jc_ctxtest.sh: --ref-ids needs a directory" >&2; exit 2; }
MODE="${ARGS[0]:-}"
OUT="${ARGS[1]:-}"
NARG="${ARGS[2]:-}"
[[ -n "$MODE" && -n "$OUT" ]] || { echo "usage: jc_ctxtest.sh pair|single <outdir> [N] [--dry-run]" >&2; exit 2; }
REPEATS="${REPEATS:-2}"
TESTS="${TESTS:-input output}"
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
SEAM="$REPO/hw/jc/host/jc_seam.py"
TEMPS="$REPO/tools/jc/jc_temps.py"
RUN_PROMPT="${RUN_PROMPT:-$REPO/server/run_prompt}"
QTK="${JC_QTK:-$REPO/build_artifacts_tok/qwen35_9b.qtk}"
EMB="${JC_EMBED:-/mnt/storage/llama-models/qwen38-27b-mv4i/token_embd.weight.mv4i}"
SOCK="${JC_SOCK:-}"
OUTPROMPT=16
LOG="$OUT/ctxtest.log"
if [[ "${JC_NO_REZERO:-0}" == 1 ]]; then
  JC_PREP=""
else
  JC_PREP="${JC_PREP:-bash $REPO/hw/jc/host/jc_bc_lane.sh rezero}"
fi

if [[ $TP3 == 1 ]]; then
  [[ "$MODE" == pair ]] || { echo "jc_ctxtest.sh: --tp3 is a pair test" >&2; exit 2; }
  [[ -n "$REF" ]] || { echo "jc_ctxtest.sh: --tp3 needs --ref-ids <dir> (phase 1's captured ids)" >&2; exit 2; }
  [[ -n "${JC_TP_ROW_BASE:-}" ]] || { echo "jc_ctxtest.sh: --tp3 needs JC_TP_ROW_BASE=R0,R1 (the programs' LM head split)" >&2; exit 2; }
  TPM="${JC_TP_MASKS:-0xF,0xF}"
  [[ "$TPM" =~ ^(0x[0-9a-fA-F]+|[0-9]+),(0x[0-9a-fA-F]+|[0-9]+)$ ]] \
    || { echo "jc_ctxtest.sh: JC_TP_MASKS must be AB,BA (lane masks, e.g. 0x3,0x3)" >&2; exit 2; }
  TP_AB="${TPM%,*}"; TP_BA="${TPM#*,}"
  JC_LOOP=1
elif [[ -n "$REF" ]]; then
  echo "jc_ctxtest.sh: --ref-ids belongs to --tp3" >&2; exit 2
fi
TP3PY="$REPO/hw/jc/host/jc_tp3.py"

case "$MODE" in
  pair)   DIES="${JC_DIE0:-A} ${JC_DIE1:-B}" ;;
  single) DIES="${JC_DIE:-A}" ;;
  *) echo "jc_ctxtest.sh: mode must be pair or single" >&2; exit 2 ;;
esac
read -r -a DIE <<< "$DIES"
MANS=("${JC_MAN0:-}" "${JC_MAN1:-}")
RUNS=("${JC_RUN0:-}" "${JC_RUN1:-}")

if [[ $DRY == 1 ]]; then
  say() { echo "DRYRUN say $*"; }
else
  say() { echo "$*" | tee -a "$LOG"; }
fi
fail_early() { if [[ $DRY == 1 ]]; then echo "jc_ctxtest.sh: $*" >&2; else say "CTXTEST_FAIL $*"; fi; exit 1; }

# ex OUTFILE ERRFILE cmd...   ERRFILE "=" means 2>&1 into OUTFILE, "-" means no redirection.
ex() {
  local o="$1" e="$2"; shift 2
  local q; q=$(printf '%q ' "$@"); q="${q% }"
  if [[ $DRY == 1 ]]; then
    case "$e" in
      =) echo "DRYRUN $q > $o 2>&1" ;;
      -) echo "DRYRUN $q" ;;
      *) echo "DRYRUN $q > $o 2> $e" ;;
    esac
    return 0
  fi
  case "$e" in
    =) "$@" > "$o" 2>&1 ;;
    -) "$@" ;;
    *) "$@" > "$o" 2> "$e" ;;
  esac
}

[[ -n "$SOCK" ]] || fail_early "JC_SOCK is not set: give the broker's Unix socket path as seen from this host"
need=("$QTK" "$EMB")
for i in "${!DIE[@]}"; do
  [[ -n "${MANS[$i]}" && -n "${RUNS[$i]}" ]] || fail_early "JC_MAN$i and JC_RUN$i must be set for die ${DIE[$i]}"
  need+=("${MANS[$i]}" "${RUNS[$i]}/token.dtbl" "${RUNS[$i]}/token.rel")
done
if [[ $TP3 == 1 ]]; then
  for T in $TESTS; do need+=("$REF/${T}_r1.ids" "$REF/prompt_$T.txt"); done
fi

if [[ $DRY == 0 ]]; then
  mkdir -p "$OUT"
  for f in "${need[@]}"; do [[ -e "$f" ]] || fail_early "missing $f"; done
  [[ -x "$RUN_PROMPT" ]] || fail_early "no run_prompt at $RUN_PROMPT (make -C server run_prompt)"
  "$RUN_PROMPT" --help 2>&1 | grep -qE -- '--jc[ ]' \
    || fail_early "$RUN_PROMPT has no --jc option: the JC transport is not reachable from run_prompt yet (see this script's header)"
  python3 "$SEAM" status --sock "$SOCK" > "$OUT/broker_status.txt" 2>&1 \
    && grep -qE '^JCSEAM_STATUS ok' "$OUT/broker_status.txt" \
    || fail_early "the broker at $SOCK does not answer, or is halted (see $OUT/broker_status.txt)"
else
  for f in "${need[@]}"; do echo "DRYRUN check exists $f"; done
  echo "DRYRUN $(printf '%q' "$RUN_PROMPT") --help | grep -qE -- '--jc[ ]'"
  echo "DRYRUN python3 $(printf '%q' "$SEAM") status --sock $(printf '%q' "$SOCK") > $OUT/broker_status.txt 2>&1"
fi

seams() {   # $1 = tag; dump every die's seam, return 1 if any has err=1
  local bad=0 i d f
  for i in "${!DIE[@]}"; do
    d="${DIE[$i]}"; f="$OUT/$1_seam_$d.txt"
    ex "$f" = timeout 300 python3 "$SEAM" seam --sock "$SOCK" --die "$d" --manifest "${MANS[$i]}"
    if [[ $DRY == 0 ]] && grep -qE '^status .* err=1' "$f"; then bad=1; fi
  done
  return $bad
}

# ---- N: the context capacity, from the dies and the manifests -----------------------
if [[ -z "$NARG" ]]; then
  N=0
  for i in "${!DIE[@]}"; do
    k=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['hbm']['max_context_tokens'])" "${MANS[$i]}" 2>/dev/null)
    if [[ $DRY == 1 ]]; then
      ex "$OUT/cap_seam_${DIE[$i]}.txt" = timeout 300 python3 "$SEAM" seam --sock "$SOCK" --die "${DIE[$i]}" --manifest "${MANS[$i]}"
      c="$k"   # the seam's CAPS_CTX is unknowable without the board
    else
      c=$(timeout 300 python3 "$SEAM" seam --sock "$SOCK" --die "${DIE[$i]}" --manifest "${MANS[$i]}" 2>/dev/null \
          | sed -n 's/^caps .* ctx \([0-9]*\) tokens.*/\1/p')
    fi
    [[ -n "$c" && -n "$k" ]] || fail_early "cannot read the context capacity of die ${DIE[$i]} (seam ctx '$c', manifest '${MANS[$i]}' max_context_tokens '$k')"
    v=$(( c < k ? c : k ))
    if [[ $N -eq 0 || $v -lt $N ]]; then N=$v; fi
    say "capacity die ${DIE[$i]}  seam ctx $c  manifest max_context_tokens $k  (${MANS[$i]})"
  done
  FULL=1
else
  N=$NARG; FULL=0
fi
[[ "$N" =~ ^[0-9]+$ && $N -gt $OUTPROMPT ]] || fail_early "N=$N is not above the $OUTPROMPT-id output prompt"
say "context test (JC): mode $MODE, dies ${DIES}, N $N ($([[ $FULL == 1 ]] && echo FULL || echo 'SHORT, not the full context')), $REPEATS repeats, $(date '+%F %T')"

ex "$OUT/ctx_prompt.log" = python3 "$REPO/tools/ctx_prompt.py" --qtk "$QTK" --n "$N" --out "$OUT/prompt_input.txt" \
  || fail_early "tools/ctx_prompt.py failed (see $OUT/ctx_prompt.log)"
if [[ $DRY == 1 ]]; then
  echo "DRYRUN head -n $OUTPROMPT $OUT/prompt_input.txt > $OUT/prompt_output.txt"
else
  cat "$OUT/ctx_prompt.log" >> "$LOG"
  head -n "$OUTPROMPT" "$OUT/prompt_input.txt" > "$OUT/prompt_output.txt"
fi
if [[ $TP3 == 1 ]]; then   # the reference is only an oracle for the same prompt
  for T in $TESTS; do
    if [[ $DRY == 1 ]]; then echo "DRYRUN cmp -s $OUT/prompt_$T.txt $REF/prompt_$T.txt"
    else cmp -s "$OUT/prompt_$T.txt" "$REF/prompt_$T.txt" \
      || fail_early "--tp3: $OUT/prompt_$T.txt differs from the reference's $REF/prompt_$T.txt (another N or tokenizer): the reference ids are not an oracle for this run"
    fi
  done
  say "tp3: reference ids $REF ($TESTS), row base $JC_TP_ROW_BASE, lanes A->B $TP_AB B->A $TP_BA"
fi

seams pre || fail_early "a die already holds a sticky error before the test (see $OUT/pre_seam_*.txt); clear or reload it first"
[[ -n "${JC_PREP:-}" ]] || say "NOTE JC_NO_REZERO=1: the GDN state is NOT re-zeroed between runs (SEQ_RESET only), unlike the FK33 flow"

# The run_prompt command for one run: $1 = test, $2 = max-new, $3 = tag
rp_cmd() {
  RP=("$RUN_PROMPT" --jc "$SOCK" --jc-die "${DIE[0]}")
  if [[ $MODE == pair ]]; then RP+=(--jc-die2 "${DIE[1]}"); fi
  RP+=(--seq-reset --v2 --dtbl "${RUNS[0]}/token.dtbl" --rel "${RUNS[0]}/token.rel")
  if [[ $MODE == pair ]]; then RP+=(--dtbl2 "${RUNS[1]}/token.dtbl" --rel2 "${RUNS[1]}/token.rel"); fi
  RP+=(--manifest "${MANS[0]}")
  if [[ $MODE == pair ]]; then RP+=(--manifest2 "${MANS[1]}"); fi
  if [[ ${JC_LOOP:-0} == 1 ]]; then
    RP+=(--prompt "$OUT/prompt_$1.txt" --qtk "$QTK" --stream --max-new "$2" --mv4i "$EMB" --quiet
         --stop -1 --ids-out "$OUT/$3.open.ids" --open-only)
    LP=(python3 "$REPO/tools/jc/jc_loop.py" --sock "$SOCK" --die "${DIE[0]}")
    if [[ $MODE == pair ]]; then LP+=(--die2 "${DIE[1]}"); fi
    LP+=(--prompt "$OUT/prompt_$1.txt" --max-new "$2" --stop -1 --mv4i "$EMB" --ids-out "$OUT/$3.ids")
    if [[ $TP3 == 1 ]]; then
      LP+=(--tp3 --tp-row-base "$JC_TP_ROW_BASE" --tp-ab-mask "$TP_AB" --tp-ba-mask "$TP_BA"
           --tp3-json "$OUT/$3.tp3.json")
    fi
    # JC_LOOP_ARGS: extra jc_loop.py options, e.g. "--resend-max 1000" while a lane drops
    # (jccard_loop5 silicon 2026-11-12: die B's link drops every 2-4 s, each costs a RESEND).
    # Single mode drops `--relay X` / `--relay=X` (2026-12-03): it is the B-to-A relay and
    # jc_loop.py refuses it without --die2, so one JC_LOOP_ARGS can serve both modes.
    if [[ -n "${JC_LOOP_ARGS:-}" ]]; then
      read -r -a _xa <<< "$JC_LOOP_ARGS"
      if [[ $MODE == single ]]; then
        _ya=(); _k=0
        while (( _k < ${#_xa[@]} )); do
          case "${_xa[_k]}" in
            --relay) echo "ctxtest: single mode drops pair-only jc_loop option --relay ${_xa[_k+1]:-}" >&2; _k=$((_k+2)) ;;
            --relay=*) echo "ctxtest: single mode drops pair-only jc_loop option ${_xa[_k]}" >&2; _k=$((_k+1)) ;;
            *) _ya+=("${_xa[_k]}"); _k=$((_k+1)) ;;
          esac
        done
        _xa=("${_ya[@]}")
      fi
      LP+=("${_xa[@]}")
    fi
  else
    RP+=(--prompt "$OUT/prompt_$1.txt" --qtk "$QTK" --stream --max-new "$2" --mv4i "$EMB" --quiet
         --stop -1 --ids-out "$OUT/$3.ids")
  fi
}

# ---- temperatures: mark before a run, collect after it (see the header) ---------------
temp_mark() {   # sets TMARK
  TMARK=none
  [[ "${JC_TEMPS:-1}" == 1 ]] || return 0
  if [[ $DRY == 1 ]]; then echo "DRYRUN python3 $(printf '%q' "$TEMPS") mark --sock $(printf '%q' "$SOCK")"; return 0; fi
  local m; m=$(timeout 60 python3 "$TEMPS" mark --sock "$SOCK" 2>&1)
  echo "$m" >> "$LOG"
  TMARK=$(sed -n 's/^JCTEMP_MARK next=\([0-9][0-9]*\)$/\1/p' <<< "$m" | head -1)
  [[ -n "$TMARK" ]] || TMARK=none
}
temp_collect() {   # $1 = tag, $2 = run start epoch
  [[ "${JC_TEMPS:-1}" == 1 ]] || return 0
  local dargs=() d
  for d in "${DIE[@]}"; do dargs+=(--die "$d"); done
  ex "$OUT/$1.temps.out" = timeout 60 python3 "$TEMPS" collect --sock "$SOCK" --since "$TMARK" \
     --csv "$OUT/$1.temps.csv" --run "$1" --prefix CTXTEST --start-epoch "$2" --scan "$OUT/$1.prep" "${dargs[@]}"
  [[ $DRY == 1 ]] || grep -E '^CTXTEST_TEMP ' "$OUT/$1.temps.out" | tee -a "$LOG"
}
temp_post() {   # $1 = previous tag, $2 = its end epoch, $3 = the scan log after it
  [[ "${JC_TEMPS:-1}" == 1 && -n "$1" && -n "${JC_BC_BRIDGE:-}" ]] || return 0   # only scans give POST values
  local dargs=() d
  for d in "${DIE[@]}"; do dargs+=(--die "$d"); done
  ex "$OUT/$1.temps_post.out" = python3 "$TEMPS" post --run "$1" --end-epoch "$2" --prefix CTXTEST --scan "$3" "${dargs[@]}"
  [[ $DRY == 1 ]] || grep -E '^CTXTEST_TEMP_POST ' "$OUT/$1.temps_post.out" | tee -a "$LOG"
}
PREV_TAG=""; PREV_END=0

# ---- the die-to-die lane: pair runs on the fabric loop need it up (see JC_LINK_CHECK) ----
link_check() {   # $1 = tag; returns 1 (after saying CTXTEST_FAIL) when the lane is not up
  [[ $MODE == pair && ${JC_LOOP:-0} == 1 && "${JC_LINK_CHECK:-1}" == 1 ]] || return 0
  if [[ $TP3 == 1 ]]; then   # the TP link cell's lanes (tok_loop has no link under phase 3)
    ex "$OUT/$1.link" = timeout 120 python3 "$TP3PY" status --sock "$SOCK" --die "${DIE[0]}" --die2 "${DIE[1]}" \
       --json "$OUT/$1.link.json" --ab-mask "$TP_AB" --ba-mask "$TP_BA"
    [[ $DRY == 1 ]] && return 0
    local ok dn
    ok=$(grep -cE '^JCTP3_LINK_OK die=' "$OUT/$1.link")
    dn=$(grep -E '^JCTP3_LINK_DOWN ' "$OUT/$1.link" | tr '\n' ';')
    if [[ "$ok" == 2 && -z "$dn" ]]; then say "link $1: tp3 lanes up on ${DIE[0]} and ${DIE[1]}"; return 0; fi
    if [[ -n "$dn" ]]; then say "CTXTEST_FAIL $1: tp3 link not up: ${dn}; run jc_tp3.py relink (see $OUT/$1.link)"
    else say "CTXTEST_FAIL $1: the tp3 lane check could not read the dies (see $OUT/$1.link)"; fi
    return 1
  fi
  ex "$OUT/$1.link" = timeout 60 python3 "$REPO/tools/jc/jc_relink.py" check --sock "$SOCK" \
     --die "${DIE[0]}" --die2 "${DIE[1]}"
  [[ $DRY == 1 ]] && return 0
  local l; l=$(grep -E '^JCLINK_(OK|DOWN|ERR)( |$)' "$OUT/$1.link" | tail -1)
  case "$l" in
    "JCLINK_OK "*) say "link $1: ${l#JCLINK_OK }"; return 0 ;;
    "JCLINK_DOWN "*) say "CTXTEST_FAIL $1: link not up: ${l#JCLINK_DOWN }; run jc_bc_lane.sh relink (see $OUT/$1.link)" ;;
    *) say "CTXTEST_FAIL $1: the lane check could not read the dies: ${l:-no JCLINK_ line} (see $OUT/$1.link)" ;;
  esac
  return 1
}

fail=0
for T in $TESTS; do
  if [[ $T == input ]]; then MAXNEW=1; else MAXNEW=$(( N - OUTPROMPT + 1 )); fi
  for r in $(seq 1 "$REPEATS"); do
    tag="${T}_r$r"
    if [[ -n "${JC_PREP:-}" ]]; then
      if [[ $DRY == 1 ]]; then echo "DRYRUN prep $JC_PREP"
      elif ! bash -c "$JC_PREP" >> "$OUT/${tag}.prep" 2>&1; then
        say "CTXTEST_FAIL $tag: JC_PREP failed (see $OUT/${tag}.prep)"; fail=1; break 2
      fi
      temp_post "$PREV_TAG" "$PREV_END" "$OUT/${tag}.prep"
    fi
    if ! link_check "$tag"; then fail=1; break 2; fi
    temp_mark
    say "CTXTEST_RUN $tag start $(date +%T): prompt $([[ $DRY == 1 ]] && echo '?' || wc -l < "$OUT/prompt_$T.txt") ids, max-new $MAXNEW, want $N GOs"
    t0=$(date +%s)
    t0f=$(date +%s.%N)
    rp_cmd "$T" "$MAXNEW" "$tag"
    ex "$OUT/$tag.out" "$OUT/$tag.err" "${RP[@]}"
    rc=$?
    if [[ ${JC_LOOP:-0} == 1 && $rc -eq 0 ]]; then
      ex "$OUT/$tag.loop.out" "$OUT/$tag.loop.err" "${LP[@]}"; rc=$?
      [[ $DRY == 1 ]] || cat "$OUT/$tag.loop.out" >> "$OUT/$tag.out"
      [[ $DRY == 1 ]] || grep -qE '^JCLOOP_DONE' "$OUT/$tag.loop.out" || rc=1
    fi
    PREV_END=$(date +%s.%N); PREV_TAG=$tag
    temp_collect "$tag" "$t0f"
    seams "$tag"; serr=$?
    [[ $DRY == 1 ]] && continue
    gos=$(sed -n 's/^timing *\([0-9]*\) GOs.*/\1/p' "$OUT/$tag.out" | tail -1)
    say "CTXTEST_RUN $tag end $(date +%T): rc $rc, $gos GOs, $(( $(date +%s) - t0 )) s, seam error $serr"
    if [[ $rc -ne 0 || "$gos" != "$N" || $serr -ne 0 ]]; then
      lnk=$(grep -E '^JCLOOP_FAIL (link not up|tp3): ' "$OUT/$tag.out" 2>/dev/null | tail -1)
      [[ -z "$lnk" ]] || say "CTXTEST_FAIL $tag: ${lnk#JCLOOP_FAIL }"
      say "CTXTEST_FAIL $tag: rc $rc, GOs '$gos' (want $N), seam error $serr.  Evidence: $OUT/$tag.{out,err} and $OUT/${tag}_seam_*.txt"
      # Name each die by its IMAGE record, not by its letter alone.
      for d in "${DIE[@]}"; do
        say "  die $d"
        grep -h -E "^image|^status|D's own code|^last job|^progress" "$OUT/${tag}_seam_$d.txt" | sed 's/^/    /' | tee -a "$LOG"
      done
      fail=1; break 2
    fi
    if [[ $TP3 == 1 ]] && ! cmp -s "$OUT/$tag.ids" "$REF/${T}_r1.ids"; then
      say "CTXTEST_FAIL $tag: tp3 ids differ from the reference ($OUT/$tag.ids vs $REF/${T}_r1.ids: $(wc -l < "$OUT/$tag.ids") vs $(wc -l < "$REF/${T}_r1.ids") ids)"
      fail=1; break 2
    fi
    [[ $TP3 == 1 ]] && say "$tag: tp3 ids equal the reference ($REF/${T}_r1.ids)"
  done
  if [[ $REPEATS -gt 1 ]]; then
    for r in $(seq 2 "$REPEATS"); do
      if [[ $DRY == 1 ]]; then echo "DRYRUN cmp -s $OUT/${T}_r1.ids $OUT/${T}_r$r.ids"; continue; fi
      if ! cmp -s "$OUT/${T}_r1.ids" "$OUT/${T}_r$r.ids"; then
        say "CTXTEST_FAIL $T: run $r's generated ids differ from run 1's ($OUT/${T}_r1.ids vs ${T}_r$r.ids); the dies are not deterministic"
        fail=1; break 2
      fi
    done
    [[ $DRY == 1 ]] || say "$T: all $REPEATS runs produced identical ids ($(wc -l < "$OUT/${T}_r1.ids") ids)"
  fi
done

# the last run's after-run die scan: only where the lane can scan (JC_BC_BRIDGE, and a JC_PREP
# that uses jc_bc_lane.sh), and never a reason to fail
if [[ "${JC_TEMPS:-1}" == 1 && -n "${JC_BC_BRIDGE:-}" && -n "${JC_PREP:-}" && -n "$PREV_TAG" ]]; then
  if [[ $DRY == 1 ]]; then echo "DRYRUN bash $REPO/hw/jc/host/jc_bc_lane.sh scan > $OUT/final_scan.log 2>&1"
  else bash "$REPO/hw/jc/host/jc_bc_lane.sh" scan > "$OUT/final_scan.log" 2>&1 || say "NOTE the final die scan failed (see $OUT/final_scan.log)"
  fi
  temp_post "$PREV_TAG" "$PREV_END" "$OUT/final_scan.log"
fi

if [[ $DRY == 1 ]]; then
  if [[ $TP3 == 1 ]]; then for T in $TESTS; do for r in $(seq 1 "$REPEATS"); do
    echo "DRYRUN cmp -s $OUT/${T}_r$r.ids $REF/${T}_r1.ids"; done; done; fi
  echo "DRYRUN gate grep -qE '^CTXTEST_PASS' $LOG"
  echo "DRYRUN_DONE mode $MODE dies $DIES N $N repeats $REPEATS tests '$TESTS': nothing was run"
  exit 0
fi
if [[ $fail -eq 0 ]]; then
  say "CTXTEST_PASS mode $MODE dies $DIES N $N $([[ $FULL == 1 ]] && echo FULL || echo SHORT) repeats $REPEATS tests '$TESTS': every run reached $N GOs with no die error, ids identical across runs$([[ $TP3 == 1 ]] && echo " and equal to the reference $REF (tp3)")"
  grep -qE '^CTXTEST_PASS' "$LOG" || exit 1
  exit 0
fi
exit 1
