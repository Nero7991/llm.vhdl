#!/usr/bin/env python3
"""ref/tp27b/tp1_const_check.py -- the value oracle for the TP_EMU GDN constant image
(tools/tp_pack.py tp_emu_const_image; plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md
Task 6; Fable consult 1 item 4).

Decodes every record of the TP_EMU image with tools/pack_gdn_consts.decode_layer at the TP2
half layout, and the PP image's records at the 27B layout, and requires, for GDN ordinal g and
half h at ordinal 2g+h, bit for bit: the six exponents equal PP record g's; the conv taps of
the half's q, k and v channels equal PP's at the channel lists model.py derives (gdn_heads,
head_rows); dt and a equal PP's at the half's value heads; the ssm_norm gain equals PP's; the
scalar pad is zero; and the norm rows after the GDN part equal the PP image's norm rows.

    python3 ref/tp27b/tp1_const_check.py [--pp PATH/gdn_const.bin] [--mutate NAME]
"""
import argparse, os, sys
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "..", "tools"))
import model as M                    # noqa: E402
import tp_pack as TP                 # noqa: E402
import pack_gdn_consts as PGC        # noqa: E402

PP_DEFAULT = os.path.join(M.PACK_A, "gdn_const.bin")


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--pp", default=PP_DEFAULT)
    ap.add_argument("--mutate", default=None, choices=TP.MUTANTS + ("const_other_half",))
    ap.add_argument("--tp", default=None,
                    help="check this TP_EMU image FILE (tools/tp_pack.py --gdn-const) instead "
                         "of computing one; its norm offset from its manifest beside it")
    ap.add_argument("--tp3-die", type=int, default=None, choices=(0, 1),
                    help="TP phase 3 (2026-12-05): the image is die D's, ordinal g = half D of "
                         "PP record g (48 records), norm rows at align4k(48 x record)")
    a = ap.parse_args(argv)
    pp = open(a.pp, "rb").read()
    if a.tp:
        import json
        img = open(a.tp, "rb").read()
        hb = json.load(open(os.path.join(os.path.dirname(os.path.abspath(a.tp)),
                                         "manifest.json")))["hbm"]
        off = int(hb["norm_const_offset"])
        nlen = len(img) - off
        if int(hb["gdn_const_bytes"]) != len(img):
            print("TP1_CONST FAIL manifest gdn_const_bytes %s, file %d B" % (hb["gdn_const_bytes"], len(img)))
            return 1
    elif a.tp3_die is not None:
        img, off, nlen = TP.tp3_const_image(pp, a.tp3_die,
                                            "const_other_half" if a.mutate == "const_other_half"
                                            else None)
    else:
        img, off, nlen = TP.tp_emu_const_image(pp, a.mutate)
    lp, lh = TP.const_layouts()
    bad = []
    for g in range(lp.layers):
        conv, dt, aa, nw, exps, _ = PGC.decode_layer(pp[g * lp.bytes_per_layer:(g + 1) * lp.bytes_per_layer], lp)
        for h in ((0, 1) if a.tp3_die is None else (a.tp3_die,)):
            o = 2 * g + h if a.tp3_die is None else g
            rec = img[o * lh.bytes_per_layer:(o + 1) * lh.bytes_per_layer]
            hc, hdt, ha, hnw, hexps, hpad = PGC.decode_layer(rec, lh)
            kh, vh = M.gdn_heads(h)
            ch = np.concatenate([M.head_rows(kh, M.LIN_HD), M.KEY_DIM + M.head_rows(kh, M.LIN_HD),
                                 2 * M.KEY_DIM + M.head_rows(vh, M.LIN_HD)])
            why = []
            if hexps != exps: why.append("exponents %r != PP %r" % (hexps, exps))
            if not np.array_equal(hc, conv[ch]): why.append("conv")
            if not np.array_equal(hdt, dt[vh]): why.append("dt")
            if not np.array_equal(ha, aa[vh]): why.append("a")
            if not np.array_equal(hnw, nw): why.append("ssm_norm")
            if np.any(hpad != 0): why.append("pad")
            if why:
                bad.append("ordinal %d (gdn %d half %d): %s" % (o, g, h, ", ".join(why)))
    pp_noff = -(-lp.layers * lp.bytes_per_layer // 4096) * 4096
    if img[off:] != pp[pp_noff:]:
        bad.append("norm rows differ")
    nrec = (2 if a.tp3_die is None else 1) * lp.layers
    if off != -(-nrec * lh.bytes_per_layer // 4096) * 4096:
        bad.append("norm offset %d is not align4k(%d x %d)" % (off, nrec, lh.bytes_per_layer))
    for b in bad[:6]:
        print("TP1_CONST FAIL " + b)
    if a.mutate:
        print("TP1_CONST_MUTANT %s %s (%d findings)" % (a.mutate, "KILLED" if bad else "SURVIVED", len(bad)))
        return 0
    print("TP1_CONST_%s %d records (%s) of %d B, norm rows %d B at +%d; %d findings"
          % ("PASS" if not bad else "FAIL", nrec,
             "48 GDN layers x 2 halves" if a.tp3_die is None else "48 GDN layers, half %d" % a.tp3_die,
             lh.bytes_per_layer, nlen, off, len(bad)))
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
