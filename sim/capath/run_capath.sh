#!/usr/bin/env bash
# sim/capath/run_capath.sh -- gate row sim:capath, and the driver of every card A path run.
# docs/2026-12-10_card-apath-bench.md.  The card's unit A path (the card top's ga_desc arm cut
# verbatim, a_io, a_desc_adapter, the generated engine cell fk33_engine with the JC card's
# generics) through the TP3 die-0 token, against ref/matvec_int4.c.  See
# sim/capath/tb_card_apath.vhd for what is real and what is modelled.
#
#   run_capath.sh                      the gate (CONFIGS below): lever 2 and x direct ON (the
#                                      whole token), lever 2 off, both off (first 30 steps:
#                                      both mixer kinds and both FFNs), and lever 2 on two
#                                      codebooks over two tokens; all against the same
#                                      reference; about 25 minutes (GHDL runs the engine at
#                                      ~120 core cycles a second)
#   CAPATH_CONFIGS="name:generics;..." other runs (generics as ghdl -g arguments, space
#                                      separated; VEC=capath_rogue_vec.txt for the rogue variant)
#
# Env: CAPATH_WORK=<dir>   an EMPTY directory to build in (default: a fresh mktemp -d under
#                          $REGRESS_SCRATCH, else /mnt/storage/fk33_builds/scratch/cardapath).
#                          Nothing is ever removed by this script.
#      CAPATH_OVR="<repo path>=<file> ..."  analyse <file> in place of <repo path> (mutants)
# Prints CAPATH_ROW PASS when every configuration printed `CAPATH_RESULT PASS` and exited 0.
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ -n "${CAPATH_WORK:-}" ]; then
  W="$CAPATH_WORK"; mkdir -p "$W"
else
  B="${REGRESS_SCRATCH:-/mnt/storage/fk33_builds/scratch/cardapath}"
  mkdir -p "$B"
  W="$(mktemp -d "$B/capath.XXXXXX")" || exit 2
fi
mkdir -p "$W/work" "$W/gen" "$W/run"

ovr() {   # the file to analyse for a repo path
  local p="$1" kv
  for kv in ${CAPATH_OVR:-}; do
    if [ "${kv%%=*}" = "$p" ]; then echo "${kv#*=}"; return; fi
  done
  echo "$REPO/$p"
}

cc -O2 -w -I "$REPO/ref" -o "$W/card_apath_ref" "$REPO/ref/card_apath_ref.c" -lm \
  || { echo "CAPATH_ROW FAIL: ref/card_apath_ref.c did not build"; exit 3; }
python3 "$REPO/sim/capath/gen_capath.py" --repo "$REPO" --out "$W/gen" \
  --top "$(ovr rtl/fk33_llama_top.vhd)" --engine "$(ovr hw/fk33/rtl/fk33_engine.vhd)" \
  --cref "$W/card_apath_ref" || { echo "CAPATH_ROW FAIL: generation"; exit 3; }
ln -sfn "$W/gen/capath_vec.txt" "$W/run/capath_vec.txt"
ln -sfn "$W/gen/capath_rogue_vec.txt" "$W/run/capath_rogue_vec.txt"
ln -sfn "$W/gen/capath_cbv_vec.txt" "$W/run/capath_cbv_vec.txt"

G="${GHDL:-ghdl}"; O="--std=08 -frelaxed"
FILES="rtl/util_pkg.vhd rtl/model_cfg_pkg.vhd rtl/llama_map_pkg.vhd rtl/gdn_eng_pkg.vhd
  rtl/a_util_ctr.vhd rtl/act_mem_dp.vhd rtl/act_mem_striped.vhd rtl/async_fifo.vhd
  rtl/axi_rd_fsm.vhd rtl/matvec_int4_desc_pkg.vhd rtl/mv4i_arith_pkg.vhd rtl/mv_back.vhd
  rtl/mv_lfifo.vhd rtl/mv_rcross.vhd rtl/mv_rdfsm.vhd rtl/mv_rlink.vhd rtl/mv_tsync.vhd
  rtl/mv_xbcast.vhd rtl/shape_search.vhd rtl/stream_fifo.vhd rtl/axi_rd_port.vhd
  rtl/matvec_core.vhd rtl/mv_rchain.vhd rtl/mv_rdport.vhd rtl/mv_tile.vhd
  rtl/weight_streamer.vhd rtl/matvec_int4.vhd rtl/mv_dist.vhd rtl/mv_afast.vhd
  rtl/mv4i_tcore.vhd rtl/mv4i_tiled.vhd rtl/matvec_int4_desc_axi.vhd
  hw/fk33/rtl/fk33_engine.vhd rtl/region_mem.vhd rtl/a_io.vhd rtl/a_job_counter.vhd
  rtl/a_desc_adapter.vhd"
for f in $FILES; do
  "$G" -a $O --workdir="$W/work" "$(ovr "$f")" > "$W/ana.log" 2>&1 \
    || { cat "$W/ana.log"; echo "CAPATH_ROW FAIL: analysis $f"; exit 4; }
done
for f in "$W/gen/card_ga_desc.vhd" "$W/gen/capath_eng.vhd" "$(ovr sim/capath/tb_card_apath.vhd)"; do
  "$G" -a $O --workdir="$W/work" "$f" > "$W/ana.log" 2>&1 \
    || { cat "$W/ana.log"; echo "CAPATH_ROW FAIL: analysis $f"; exit 4; }
done

# The gate: lever 2 (APREF) and x direct ON over the whole token (the next card's A path); x
# direct on and lever 2 OFF over the first 30 steps (today's card); both off over the first 30
# steps; and lever 2 on the two-codebook vectors for two tokens of 12 steps with the engine's
# CHECK_JOB_INDEX (codebook switches, the token boundary, the stamped index).
CONFIGS="${CAPATH_CONFIGS:-on:-gXTAP=true -gPROG_TAP=true -gAPREF=true;apoff:-gXTAP=true -gPROG_TAP=true -gAPREF=false -gSTEPS=30;off:-gXTAP=false -gPROG_TAP=false -gSTEPS=30;cbv2:-gXTAP=true -gPROG_TAP=true -gAPREF=true -gVEC=capath_cbv_vec.txt -gTOKENS=2 -gSTEPS=12 -gCHKIDX=true}"
rc=0
IFS=';' read -ra CF <<< "$CONFIGS"
for c in "${CF[@]}"; do
  name="${c%%:*}"; gens="${c#*:}"
  t0=$(date +%s)
  # shellcheck disable=SC2086
  ( cd "$W/run" && timeout -k 5 "${CAPATH_TIMEOUT:-1500}" "$G" -r $O --workdir="$W/work" \
      tb_card_apath $gens --max-stack-alloc=0 ) > "$W/run_$name.log" 2>&1
  e=$?
  t1=$(date +%s)
  res=$(grep -E '^CAPATH_RESULT ' "$W/run_$name.log" | tail -1)
  echo "CAPATH_CONFIG $name exit $e secs $((t1 - t0)) | ${res:-no CAPATH_RESULT line}"
  if [ $e -ne 0 ] || ! grep -qE '^CAPATH_RESULT PASS' "$W/run_$name.log"; then
    rc=1
    grep -E 'CAPATH_FAIL' "$W/run_$name.log" | head -5
  fi
done
echo "CAPATH_WORK $W"
if [ $rc -eq 0 ]; then echo "CAPATH_ROW PASS"; exit 0; fi
echo "CAPATH_ROW FAIL"; exit 1
