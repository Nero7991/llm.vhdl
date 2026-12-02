#!/usr/bin/env python3
"""ref/tp27b/selftest.py -- the batched A kernel (tp_mv.c) against mv4i_matvec
itself (ref/matvec_int4.c, RAW mode), bit for bit, on every tensor class the
forward uses, on row subsets AND column-block subsets.  Exit 0 only if every
comparison is exact and the teeth check (a perturbed input) is detected.

A column-block subset is checked as mv4i_matvec on the full-K input with every
other block zeroed: a zero block's partial is 0 and floor(0 * sc) = 0, so the
subset accumulator is exact."""
import sys, os
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import model as M

rng = np.random.default_rng(7)


def ref_rows(mv, x, nrows):
    y = np.empty(nrows, dtype=np.int32)
    rc = M.lib().tp_ref_raw(mv.h, M._ptr(np.ascontiguousarray(x, dtype=np.int16)), nrows, M._ptr(y))
    assert rc == 0, rc
    return y


def check(W, name, rows, cblk, npos=3, xscale=32767):
    mv = W.t(name)
    K = mv.K
    X = rng.integers(-xscale, xscale + 1, size=(npos, K)).astype(np.int16)
    keep = np.zeros(K, dtype=bool)
    for b in cblk:
        keep[b * 32:(b + 1) * 32] = True
    Xc = np.stack([X[p][np.concatenate([np.arange(b * 32, b * 32 + 32) for b in cblk])] for p in range(npos)])
    Y, _ = mv.raw(rows, cblk, Xc)
    nmax = int(np.max(rows)) + 1
    bad = 0
    for p in range(npos):
        xm = np.where(keep, X[p], 0).astype(np.int16)
        yr = ref_rows(mv, xm, nmax)
        bad += int((yr[rows] != Y[p]).sum())
    print('SELFTEST %-28s rows %-6d blocks %-4d pos %d  mismatches %d  %s'
          % (name, len(rows), len(cblk), npos, bad, 'exact' if bad == 0 else 'NOT EXACT'))
    return bad, mv, rows, cblk, X, Xc, Y


def main():
    W = M.Weights()
    total = 0
    cases = [
        ('blk.0.ssm_beta.weight', np.arange(48), np.arange(160)),
        ('blk.0.ssm_alpha.weight', np.array([h for h in range(48) if h % 16 < 8]), np.arange(160)),
        ('blk.0.attn_qkv.weight', np.concatenate([np.arange(0, 64), 4224 + np.arange(128), 2112 + np.arange(64)]), np.arange(160)),
        ('blk.0.ssm_out.weight', rng.choice(5120, 200, replace=False), np.array(sorted(rng.choice(192, 96, replace=False)))),
        ('blk.0.ffn_down.weight', np.arange(0, 5120, 37), np.arange(272, 544)),
        ('blk.3.attn_output.weight', np.arange(100), np.arange(96, 192)),
        ('blk.3.attn_q.weight', 6144 + np.arange(200), np.arange(160)),
        ('blk.40.ffn_gate.weight', 8704 + np.arange(150), np.arange(160)),
        ('output.weight', np.array([0, 1, 2, 124159, 124160, 248319]), np.arange(160)),
    ]
    first = None
    for c in cases:
        r = check(W, *c)
        total += r[0]
        if first is None:
            first = r
    # teeth: perturb ONE input mantissa of position 0 by one LSB in a used block;
    # the kernel output must change in at least one row.
    bad, mv, rows, cblk, X, Xc, Y = first
    Xc2 = Xc.copy(); Xc2[0, 5] += 1
    Y2, _ = mv.raw(rows, cblk, Xc2)
    teeth = int((Y2[0] != Y[0]).sum())
    print('SELFTEST teeth: one-LSB input change moved %d of %d rows (must be > 0)' % (teeth, len(rows)))
    if total == 0 and teeth > 0:
        print('TP27B_SELFTEST_PASS')
        return 0
    print('TP27B_SELFTEST_FAIL')
    return 1


if __name__ == '__main__':
    sys.exit(main())
