#!/usr/bin/env bash
# ref/tp27b/mutants.sh -- the TP phase 0 teeth, in one place.  Each line must
# report KILLED; a SURVIVED line is a hole and is reported under its own name.
#   1. VEC_RES3 reference mutants (ref/seq_vec_res3_vec.c, RES3_MUT=1..4)
#   2. head-map check mutants (a GGUF family's heads 0 and 1 swapped, layer 0)
#   3. forward mutants on the DC-DC prompt (23 positions, 64 blocks), judged by
#      the per-block compare and the spec gate against llama.cpp
# Scratch: $TP0_SCRATCH (default /mnt/storage/fk33_builds/scratch/tp0).  Runs
# every heavy step under a 4 GiB memory cap.  No hardware, no Vivado.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
S=${TP0_SCRATCH:-/mnt/storage/fk33_builds/scratch/tp0}
W=$HOME/regress_scratch/tp0
mkdir -p "$S" "$W"
cap() { systemd-run --user --scope -q -p MemoryHigh=4G -p MemoryMax=5G "$@"; }

for m in 1 2 3 4; do
  gcc -O2 -w -DRES3_MUT=$m -o "$W/res3_m$m" "$repo/ref/seq_vec_res3_vec.c"
  if "$W/res3_m$m" 400 >/dev/null 2>"$W/res3_m$m.log"; then echo "SURVIVED res3 RES3_MUT=$m"
  else echo "KILLED   res3 RES3_MUT=$m ($(grep -m1 -oE 'O[0-9][^)]*' "$W/res3_m$m.log"))"; fi
done

for f in v z out alpha beta conv a dt; do
  if cap python3 "$here/headmap_check.py" --layers 0 --no-mv4i --mutate $f 2>&1 | grep -q '^HEADMAP_PASS'; then
    echo "SURVIVED headmap --mutate $f"; else echo "KILLED   headmap --mutate $f"; fi
done

[ -f "$S/seq_dcdc.txt" ] || cp "$repo/hw/fk33/results/goal_dcdc_2026-09-17/prompt_tokens.txt" "$S/seq_dcdc.txt"
cap python3 "$here/run.py" --seq "$S/seq_dcdc.txt" \
  --streams pp,tp,tp:vh_contig,tp:out_wrong,tp:kv_swap,tp:res3_drop1,tp:tie_rev \
  --lout /mnt/storage/fk33_builds/jc27b_silicon_2026-10-09/ref27_lout.r9bs \
  --out "$S/dcdc_mut" > "$S/dcdc_mut.log" 2>&1
[ -f "$S/llama_dcdc.npz" ] || cap python3 "$here/llama_logits.py" \
  /mnt/storage/fk33_builds/jc27b_silicon_2026-10-09/ref27_lout.r9bs --out "$S/llama_dcdc.npz"
python3 "$here/gate.py" --run "$S/dcdc_mut" --llama "0:$S/llama_dcdc.npz" > "$S/gate_dcdc_mut.txt"
grep -E '^GATE_(PASS|FAIL) tp$' "$S/gate_dcdc_mut.txt" | sed 's/^/clean stream: /'
for m in vh_contig out_wrong kv_swap res3_drop1 tie_rev; do
  if grep -qE "^GATE_FAIL tp:$m\$" "$S/gate_dcdc_mut.txt"; then echo "KILLED   forward tp:$m"
  else echo "SURVIVED forward tp:$m"; fi
done
