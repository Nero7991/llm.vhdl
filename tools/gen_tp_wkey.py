#!/usr/bin/env python3
"""tools/gen_tp_wkey.py -- the per-step WEIGHT KEY files for sim/tb_llama_top.vhd's re-keyed
arithmetic weight image (TP phase 3 plan docs/superpowers/plans/2026-12-05-jc-tp-phase3.md
Task 6, "trap to fix first").

WHY.  tb_llama_top's synthetic weight image answers an A read by its address, and llama_top's
sim A adapter forms that address from the STEP index (A_MEM_BASE + step * A_JOB_STRIDE), so the
image is keyed per step.  Phase 3's die programs are not phase 1's step sequence, so on the
per-step image the same tensor half would get different weights on the two benches and no R_X
comparison between them would mean anything.  The key file maps every step of a program to
(tensor key, weight-beat offset, scale-beat offset), so the bench serves the weights of
(tensor, half, row) whatever step reads them:

  key      crc32 of the step's tensor name (half names `.h0` / `.h1` are distinct tensors) mod
           65521, 0 for a step that is not an A job.  Programs sharing a tensor name share its
           weights.
  woff     the job's first row as a weight-beat offset: (row_start / ROWS_IF) * nblk, nblk =
           ceil(n_cols / BLK).  A port's beats are tile-major (beat = tile * nblk + blk).
  soff     the same for the scale port: one ROWS_IF x 16-bit group per (tile, blk), 128 / (16 *
           ROWS_IF) groups per beat, so woff * ROWS_IF * 2 / 16 beats.

  wmod / smod  0, or (--lm-tie) for output.weight the beat count of HALF the vocabulary's rows
           (weights / scales): the bench reads beat (b + off) mod wmod, so the second half of
           the LM rows repeats the first and every token's best logit TIES across the two dies'
           windows (the argmax tie rule's stimulus, mutate_tp1.sh part 3).  The half is the
           shape's vocab_shard / 2, the same in every program.

One line per step: `key woff soff wmod smod`.  ROWS_IF 4 and BLK 32 are llama_top's sim defaults
(A_ROWS_IF, A_BLK); a window whose offset is not a whole scale beat is refused.

  python3 tools/gen_tp_wkey.py --out FILE GEN_LAYER_PROGRAM_ARGS...   (the --shape sim ones)
"""
import os
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gen_layer_program as G  # noqa: E402

ROWS_IF = 4
BLK = 32


def wkey_lines(steps, lm_tie_rows=0):
    out = []
    for st in steps:
        if st.opcode != G.OP_A_JOB:
            out.append("0 0 0 0 0")
            continue
        if st.tensor is None:
            raise SystemExit("gen_tp_wkey: step %d is an A job with no tensor name" % st.idx)
        key = zlib.crc32(st.tensor.encode()) % 65521 + 1
        rs = st.row_start or 0
        if rs % ROWS_IF:
            raise SystemExit("gen_tp_wkey: step %d row_start %d is not a tile boundary" % (st.idx, rs))
        nblk = (st.n_cols + BLK - 1) // BLK
        woff = (rs // ROWS_IF) * nblk
        if (woff * ROWS_IF * 2) % 16:
            raise SystemExit("gen_tp_wkey: step %d row offset is not a whole scale beat" % st.idx)
        wmod = smod = 0
        if lm_tie_rows and st.tensor == "output.weight":
            wmod = (lm_tie_rows // ROWS_IF) * nblk
            smod = wmod * ROWS_IF * 2 // 16
        out.append("%d %d %d %d %d" % (key, woff, woff * ROWS_IF * 2 // 16, wmod, smod))
    return out


def plan_for(args):
    """The steps gen_layer_program.main would emit for these --shape sim arguments."""
    a = dict(blocks=4, attn_int=4, attn_hd=16, tp_emu=False, tp_die=None, lm_tie=False)
    i = 0
    while i < len(args):
        k = args[i]
        if k in ("--blocks", "--attn-int", "--attn-hd", "--tp-die"):
            a[k[2:].replace("-", "_")] = int(args[i + 1])
            i += 2
        elif k == "--tp-emu":
            a["tp_emu"] = True
            i += 1
        elif k == "--lm-tie":
            a["lm_tie"] = True
            i += 1
        else:
            raise SystemExit("gen_tp_wkey: unsupported argument %r" % k)
    s = G.mk_shape_scaled(a["blocks"], a["attn_int"], a["attn_hd"])
    tie = s.vocab_shard // 2 if a["lm_tie"] else 0
    lmw = G.lmhead_windows(s)
    if a["tp_die"] is not None:
        if len(lmw) == 1:          # the re-tiling gen_layer_program.main applies (Task 1)
            h = s.vocab_shard // 2
            lmw = [(0, h), (h, s.vocab_shard - h)]
        return G.build_plan(s, lm_windows=lmw, tp_die=a["tp_die"]), tie
    if a["tp_emu"]:
        return G.build_plan(s, lm_windows=lmw, tp_emu=True), tie
    return G.build_plan(s, lm_windows=lmw), tie


def main(argv):
    if len(argv) < 2 or argv[0] != "--out":
        raise SystemExit(__doc__)
    steps, tie = plan_for(argv[2:])
    lines = wkey_lines(steps, tie)
    with open(argv[1], "w") as f:
        f.write("\n".join(lines) + "\n")
    print("wrote %s (%d steps)" % (argv[1], len(lines)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
