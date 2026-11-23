#!/usr/bin/env bash
# hw/jc/host/jc_ajob_progset.sh -- the silicon program set of plan
# docs/superpowers/plans/2026-11-17-a-job-overhead.md (Task 10).  HOST ONLY: no broker, no
# board, nothing but tools/gen_layer_program.py and tools/dprog_oracle.py.
#
#   bash hw/jc/host/jc_ajob_progset.sh <outdir>
#
# Per die (A: blocks 0..32 no lm_head, B: blocks 33..63 with lm_head, both pad-free, as
# /mnt/storage/fk33_builds/jc_nopad_2026-11-16), five D tables over ONE arena and ONE rel:
#   p0  --a-narrow xy           control: every A job narrow, no keep (the old datapath)
#   p1  --a-narrow x            F1 only (y wide)
#   p2  --a-narrow x --x-keep   F1 + F2
#   p3  --x-keep                F1 + F2 + F3 (the card's configuration)
#   t1  p3 with FLG_X_KEEP also on the first XN consumer after a norm (F2's silicon teeth)
# Gates, each a line the caller greps (anchored):
#   ^PROGSET_BASE die D == jc_nopad  the unflagged table, rel and arena equal the silicon
#                                    pad-free program byte for byte
#   ^PROGSET_ARENA die D same        every variant's arena and rel equal the base's
#   ^PROGSET_FLAGONLY die D pN ok    every variant differs from the base ONLY in A steps'
#                                    word-0 flag byte (bits 15:8)
#   ^PROGSET_C10 die D pN PASS ...   C10 on every variant, and the flagged counts
#   ^PROGSET_TEETH die D FAIL_AS_EXPECTED  C10 refuses t1 (the program the card must fault on)
#   ^PROGSET_TOKEN die D token.dtbl = p3   token.dtbl/token.rel/token.arena: the card's own program
#   ^PROGSET_OK / ^PROGSET_FAIL <why>
set -uo pipefail
OUT=${1:?usage: jc_ajob_progset.sh <outdir>}
REPO=$(cd "$(dirname "$0")/../../.." && pwd)
G="$REPO/tools/gen_layer_program.py"
O="$REPO/tools/dprog_oracle.py"
MAN0=${MAN0:-/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json}
MAN1=${MAN1:-/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc/manifest.json}
REF=${REF:-/mnt/storage/fk33_builds/jc_nopad_2026-11-16}
fail() { echo "PROGSET_FAIL $*"; exit 1; }
mkdir -p "$OUT" || fail "cannot create $OUT"
for d in A B; do
  if [ $d = A ]; then c=card0; F=(--token --shape 27b --manifest "$MAN0" --blocks-range 0:32 --no-lmhead --x-exp 0)
  else                c=card1; F=(--token --shape 27b --manifest "$MAN1" --blocks-range 33:63 --x-exp 0); fi
  W="$OUT/$c"; mkdir -p "$W" || fail "cannot create $W"
  python3 "$G" "${F[@]}" --d-table "$W/base.dtbl" --rel-file "$W/token.rel" \
      --arena-image "$W/token.arena" > "$W/base.log" 2>&1 || fail "die $d base: see $W/base.log"
  cmp -s "$W/base.dtbl" "$REF/$c/token.dtbl" && cmp -s "$W/token.rel" "$REF/$c/token.rel" \
    && cmp -s "$W/token.arena" "$REF/$c/token.arena" || fail "die $d base differs from $REF/$c"
  echo "PROGSET_BASE die $d == jc_nopad"
  for v in "p0:--a-narrow xy" "p1:--a-narrow x" "p2:--a-narrow x --x-keep" "p3:--x-keep"; do
    n=${v%%:*}; fl=${v#*:}
    # shellcheck disable=SC2086
    python3 "$G" "${F[@]}" $fl --d-table "$W/$n.dtbl" --rel-file "$W/$n.rel" \
        --arena-image "$W/$n.arena" > "$W/$n.log" 2>&1 || fail "die $d $n: see $W/$n.log"
    cmp -s "$W/$n.arena" "$W/token.arena" && cmp -s "$W/$n.rel" "$W/token.rel" \
      || fail "die $d $n: arena or rel differs from the base"
    # each program's arena and rel are kept (about 160 KB each): no rm with a variable path
    python3 - "$W/base.dtbl" "$W/$n.dtbl" <<'PY' || fail "die $d $n: a byte other than an A flag byte differs"
import sys
a = [int(x, 16) for x in open(sys.argv[1]) if x.strip()]
b = [int(x, 16) for x in open(sys.argv[2]) if x.strip()]
assert len(a) == len(b), "length"
for i, (x, y) in enumerate(zip(a, b)):
    if x == y:
        continue
    assert i % 8 == 0 and (x & 0xFF) == 0, "word %d (step %d, word %d)" % (i, i // 8, i % 8)
    assert (x ^ y) & ~0xFF00 == 0, "word %d: bits outside 15:8" % i
PY
    echo "PROGSET_FLAGONLY die $d $n ok"
    r=$(python3 "$O" --d-table "$W/$n.dtbl" --xkeep-only)
    echo "$r" | grep -qE '^DPROG_ORACLE: PASS' || fail "die $d $n: C10 $r"
    echo "PROGSET_C10 die $d $n PASS $(echo "$r" | grep -E '^DPROG_XKEEP')"
  done
  echo "PROGSET_ARENA die $d same"
  # F2's silicon teeth: p3 plus one flag the dataflow forbids
  python3 - "$W/p3.dtbl" "$W/t1.dtbl" "$REPO" <<'PY' || fail "die $d t1"
import sys
sys.path.insert(0, sys.argv[3] + "/tools")
import dprog_oracle as O
w = [int(x, 16) for x in open(sys.argv[1]) if x.strip()]
st = O.decode_d_table(w)
fk = O.rtl_flag("FLG_X_KEEP")
k = next(i for i in range(1, len(st)) if st[i].opcode == O.OP_A_JOB
         and st[i].src == O.RID["R_XN"] and st[i - 1].opcode == O.OP_VEC_NORM
         and not st[i].flags & fk)
w[8 * k] |= fk << 8
open(sys.argv[2], "w").write("".join("%016X\n" % x for x in w))
print("PROGSET_TEETH_STEP %d" % k)
PY
  python3 "$O" --d-table "$W/t1.dtbl" --xkeep-only > "$W/t1.c10" 2>&1 \
    && fail "die $d t1: C10 passed a forbidden flag"
  why=$(grep -m1 -E 'C10-xkeep' "$W/t1.c10") || fail "die $d t1: refused, but not by C10-xkeep (see $W/t1.c10)"
  echo "PROGSET_TEETH die $d FAIL_AS_EXPECTED $why"
  # the card's configuration is the token program jc_ctxtest.sh and run_prompt read
  cp "$W/p3.dtbl" "$W/token.dtbl" || fail "die $d: cannot write token.dtbl"
  echo "PROGSET_TOKEN die $d token.dtbl = p3"
done
echo "PROGSET_OK $OUT"
