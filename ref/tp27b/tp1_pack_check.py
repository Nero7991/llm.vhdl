#!/usr/bin/env python3
"""ref/tp27b/tp1_pack_check.py -- the VALUE ORACLE for tools/tp_pack.py (TP phase 1, plan
docs/superpowers/plans/2026-12-03-jc-tp-phase1.md Task 6).

For every split tensor of the chosen blocks, half h's packed file run through ref/matvec_int4.c
(tp_mv_raw, whose bytes reader is get_widx/get_scale and shares no code with tp_pack.py's
decoder) over ALL its rows and blocks must equal, bit for bit, the PP file run through the same
reader on the row list / column-block list THIS FILE derives from ref/tp27b/model.py's head
maps (gdn_heads, head_rows, blocks_of: the phase 0 reference's own split, not tp_pack's).
Inputs: NPOS full-range random int16 vectors per tensor (seeded), so every kept weight and
scale is exercised.  Also checked: each half's qkv segments start on the K = 5120 window
granule (the descriptor refusal ERR_ALIGN otherwise), and the half's header keeps the PP
file's w_exp and out_shift.

    python3 ref/tp27b/tp1_pack_check.py --out SCRATCH [--blocks 0,3,32,33,35,63] [--mutate NAME]

Prints one TP1_PACK line per (tensor, half) and TP1_PACK_PASS / TP1_PACK_FAIL.  With --mutate
the packer runs mutated and the verdict line is TP1_PACK_MUTANT name KILLED|SURVIVED (KILLED
= at least one mismatch or refusal).
"""
import argparse, json, os, sys
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(REPO, "tools"))
import model as M                                       # noqa: E402  the reference's maps
import tp_pack as TP                                    # noqa: E402  the thing under test
import gen_mv4i_desc as MVD                             # noqa: E402

NPOS = 3


def ref_lists(name, h, pp):
    """(kind, row list | column list) of half h from model.py's maps."""
    kind = name.split(".")[2]
    blk = int(name.split(".")[1])
    if kind in ("ffn_gate", "ffn_up"):
        return "rows", np.arange(8704 * h, 8704 * h + 8704)
    if kind == "ffn_down":
        return "cols", np.arange(8704 * h, 8704 * h + 8704)
    if M.is_attn(blk):
        qh = list(range(12 * h, 12 * h + 12)); kvh = [2 * h, 2 * h + 1]
        if kind == "attn_q":
            return "rows", M.head_rows(qh, 2 * M.ATT_HD)
        if kind in ("attn_k", "attn_v"):
            return "rows", M.head_rows(kvh, M.ATT_HD)
        if kind == "attn_output":
            return "cols", M.head_rows(qh, M.ATT_HD)
    kh, vh = M.gdn_heads(h)
    if kind == "attn_qkv":
        q0, _, _ = pp.seg["q"]; k0, _, _ = pp.seg["k"]; v0, _, _ = pp.seg["v"]
        return "rows_file", np.concatenate([q0 + M.head_rows(kh, M.LIN_HD),
                                            k0 + M.head_rows(kh, M.LIN_HD),
                                            v0 + M.head_rows(vh, M.LIN_HD)])
    if kind == "attn_gate":
        return "rows", M.head_rows(vh, M.LIN_HD)
    if kind in ("ssm_beta", "ssm_alpha"):
        return "rows", np.array(vh)
    if kind == "ssm_out":
        return "cols", M.head_rows(vh, M.LIN_HD)
    raise ValueError(name)


def half_rows_file(rec):
    """The half file's rows in LOGICAL order (its own segment map)."""
    if not rec.get("segments"):
        return np.arange(rec["M"])
    return np.concatenate([s["row_start"] + np.arange(s["n_rows"]) for s in rec["segments"]])


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--blocks", default="0,3,32,33,35,63")
    ap.add_argument("--mutate", default=None, choices=TP.MUTANTS)
    ap.add_argument("--tp-dir", default=None,
                    help="check the half files of an EXISTING TP die image (pack_model_fk33.py "
                         "--tp-emu-from; its tp_halves.json) instead of packing into --out")
    a = ap.parse_args(argv)
    tpidx = None
    if a.tp_dir:
        if a.mutate:
            ap.error("--tp-dir checks files on disk; --mutate needs the packer")
        tpidx = json.load(open(os.path.join(a.tp_dir, "tp_halves.json")))
    rng = np.random.default_rng(20261203)
    blocks = [int(b) for b in a.blocks.split(",")]
    nbad = nrun = 0
    refused = None
    tp3 = tpidx is not None and tpidx.get("die") is not None     # a phase 3 die image
    for b in blocks:
        pp_dir = M.PACK_A if b <= 32 else M.PACK_B
        if tpidx is not None:
            # phase 3: each record names its PP source (two PP images feed one die)
            pp_dir = tpidx["pp_dir"] if not tp3 else next(
                (r["pp_dir"] for r in tpidx["files"]
                 if r.get("tp_half") is not None and r["tp_source"].startswith("blk.%d." % b)),
                None)
            lo_hi = tpidx["blocks"]
            if pp_dir is None or not lo_hi[0] <= b <= lo_hi[1]:
                continue
        man = json.load(open(os.path.join(pp_dir, "manifest.json")))
        ents = {f["tensor"]: f for f in man["files"] if f.get("kind") == "mv4i"}
        out = os.path.join(a.out, "b%d" % b)
        try:
            if tpidx is not None:
                out = a.tp_dir
                recs = [r for r in tpidx["files"] if r["tp_source"].startswith("blk.%d." % b)
                        and r.get("tp_half") is not None]
                if not recs:
                    raise SystemExit("no half tensors of blk.%d in %s" % (b, a.tp_dir))
            else:
                recs = TP.pack_dir(pp_dir, out, b, b, mutate=a.mutate, log=lambda s: None)
        except SystemExit as e:
            refused = str(e)
            print("TP1_PACK blk.%d REFUSED by the packer: %s" % (b, refused))
            nbad += 1
            continue
        for rec in recs:
            src = rec["tp_source"]; h = rec["tp_half"]
            pp = M.MV(os.path.join(pp_dir, ents[src]["file"]), ents[src])
            half = M.MV(os.path.join(out, rec["file"]))
            kind, lst = ref_lists(src, h, pp)
            bad = 0
            why = []
            if (half.w_exp, half.out_shift) != (pp.w_exp, pp.out_shift):
                bad += 1; why.append("header w_exp/out_shift differ")
            if rec.get("segments"):
                g = MVD.window_granule(48, 256, half.K)
                if any(s["row_start"] % g for s in rec["segments"]):
                    bad += 1; why.append("segment start off the %d-row granule" % g)
            if kind in ("rows", "rows_file"):
                X = rng.integers(-32768, 32768, size=(NPOS, pp.K)).astype(np.int16)
                rows_pp = lst if kind == "rows_file" else TP.logical_to_padded(
                    np.asarray(lst, dtype=np.int64), ents[src].get("segments"))
                Yp, _ = pp.raw(np.asarray(rows_pp, dtype=np.int32), np.arange(pp.K // 32), X)
                if half.K != pp.K:
                    bad += 1; why.append("K %d != %d" % (half.K, pp.K))
                    Yh = None
                else:
                    Yh, _ = half.raw(half_rows_file(rec).astype(np.int32),
                                     np.arange(half.K // 32), X)
            else:
                cols = np.asarray(lst)
                Xfull = rng.integers(-32768, 32768, size=(NPOS, pp.K)).astype(np.int16)
                Xc = np.ascontiguousarray(Xfull[:, cols])
                Yp, _ = pp.raw(np.arange(pp.M, dtype=np.int32), M.blocks_of(cols).astype(np.int32), Xc)
                if half.K != len(cols):
                    bad += 1; why.append("K %d != %d" % (half.K, len(cols)))
                    Yh = None
                else:
                    Yh, _ = half.raw(np.arange(half.M, dtype=np.int32),
                                     np.arange(half.K // 32, dtype=np.int32), Xc)
            if Yh is not None:
                if Yh.shape != Yp.shape:
                    bad += 1; why.append("shape %r != %r" % (Yh.shape, Yp.shape))
                else:
                    mm = int((Yh != Yp).sum())
                    if mm:
                        bad += 1; why.append("%d of %d outputs differ" % (mm, Yp.size))
            nrun += 1
            nbad += (bad > 0)
            print("TP1_PACK %-28s h%d %-4s M=%-5d K=%-5d %s%s"
                  % (src, h, kind[:4], half.M, half.K, "exact" if not bad else "MISMATCH",
                     (": " + "; ".join(why)) if why else ""))
            half.drop(); pp.drop()
    if tp3:
        # the lm_head row slice: every row against the PP file's GLOBAL rows (the record's
        # source_file, hash-checked by the arena check) through the same C reader
        for rec in [r for r in tpidx["files"] if r.get("tp_half") is None]:
            lo, hi = rec["tp_rows"]
            pp = M.MV(rec["source_file"])
            half = M.MV(os.path.join(a.tp_dir, rec["file"]))
            X = rng.integers(-32768, 32768, size=(NPOS, pp.K)).astype(np.int16)
            bad, why = 0, []
            if (half.w_exp, half.out_shift, half.K, half.M) != (pp.w_exp, pp.out_shift, pp.K, hi - lo):
                bad += 1; why.append("header / shape")
            else:
                for c0 in range(lo, hi, 17280):               # by window, to bound memory
                    c1 = min(hi, c0 + 17280)
                    Yp, _ = pp.raw(np.arange(c0, c1, dtype=np.int32), np.arange(pp.K // 32, dtype=np.int32), X)
                    Yh, _ = half.raw(np.arange(c0 - lo, c1 - lo, dtype=np.int32),
                                     np.arange(half.K // 32, dtype=np.int32), X)
                    mm = int((Yh != Yp).sum())
                    if mm:
                        bad += 1; why.append("rows %d..%d: %d outputs differ" % (c0, c1 - 1, mm))
            nrun += 1
            nbad += (bad > 0)
            print("TP1_PACK %-28s rows %d..%d %s%s" % (rec["name"], lo, hi - 1,
                  "exact" if not bad else "MISMATCH", (": " + "; ".join(why[:3])) if why else ""))
            half.drop(); pp.drop()
    if a.mutate:
        print("TP1_PACK_MUTANT %s %s (%d of %d half tensors wrong)"
              % (a.mutate, "KILLED" if nbad else "SURVIVED", nbad, nrun))
        return 0
    print("TP1_PACK_%s %d half tensors, %d wrong" % ("PASS" if nbad == 0 and nrun else "FAIL",
                                                    nrun, nbad))
    return 0 if nbad == 0 and nrun else 1


if __name__ == "__main__":
    sys.exit(main())
