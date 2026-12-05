#!/usr/bin/env python3
"""ref/tp27b/gate.py -- the TP numerics gate of the 2026-12-02 TP spec, section 8,
evaluated offline on ref/tp27b/run.py results.  Bounds DECLARED IN THE SPEC
before any run:
  (1) vs llama.cpp, teacher-forced: TP top-1 agreement >= PP's - 0.5 pp, and
      mean |top-1 logit - llama.cpp top-1 logit| for TP <= 1.25 x PP's;
      the same two per 100-position window: no window may break a bound
      where PP does not;
  (2) vs the PP card's own ids (ctxtest captures): TP top-1 agreement >= PP's
      - 0.5 pp (the rate bound; the card publishes no logits).
Also reported, no bound: TP vs PP directly (top-1 agreement, |d top-1 logit|,
max |d logit|), and the reference's per-block compare (PERBLOCK_MAX, run.py).

usage: gate.py --run DIR [--llama SEQIDX:NPZ ...] [--card SEQIDX:FIRSTPOS:IDS ...]
SEQIDX is the sequence's index in run.py's --seq order.  --card FIRSTPOS is the
position whose prediction is the first id in IDS (prompt length - 1).
Prints GATE_PASS / GATE_FAIL per stream (every non-pp stream)."""
import argparse, os, sys
import numpy as np

RATE_PP = 0.005
LOGIT_X = 1.25
WIN = 100
D_LOGIT = 0.05     # leg D, LEDGER T0-1
D_MARGIN = 0.25


def windows(n):
    return [(a, min(a + WIN, n)) for a in range(0, n, WIN)]


def amended(R, controls):
    """The spec section 14 amended gate (TP phase 1 Task 8; declared in tp1-ledger.md before the
    run).  Statistics of stream s vs pp: F top-1 flips, D mean |d top-1 logit|, R median over
    positions of the final block's relative RMS.  (a) X(s) <= max(X(c1), X(c2)) + |X(c1) -
    X(c2)| for every X, c1/c2 the two dither-seed controls; (b) zero flips where PP's top-1/top-2
    margin > 0.25; (c) NOT RUN (the 4 x 500 llama.cpp capture).  Returns {stream: verdict}."""
    names = [str(x) for x in R['names']]
    top_id, top_v = R['top_id'], R['top_v']
    bm = R['blockmax']
    marg = top_v[0, :, 0] - top_v[0, :, 1]

    def stats(n):
        si = names.index(n)
        flips = top_id[si, :, 0] != top_id[0, :, 0]
        return {'F': int(flips.sum()),
                'D': float(np.abs(top_v[si, :, 0] - top_v[0, :, 0]).mean()),
                'R': float(np.median(bm[si - 1][-1])),
                'hard': int((flips & (marg > D_MARGIN)).sum())}
    c1, c2 = controls
    if c1 == c2 or c1 not in names or c2 not in names:
        sys.exit('gate.py --amended needs two DIFFERENT dither-seed control streams in the run, '
                 'got %r of %r' % (controls, names))
    S1, S2 = stats(c1), stats(c2)
    bound = {k: max(S1[k], S2[k]) + abs(S1[k] - S2[k]) for k in ('F', 'D', 'R')}
    for c, S in ((c1, S1), (c2, S2)):
        print('AMENDED CONTROL %-14s F %d  D %.4f  R %.3e  (hard flips %d)'
              % (c, S['F'], S['D'], S['R'], S['hard']))
    print('AMENDED BOUND (a) F <= %d  D <= %.4f  R <= %.3e   (max of the seeds + their spread)'
          % (bound['F'], bound['D'], bound['R']))
    out = {}
    for n in names[1:]:
        if n in controls:
            continue
        S = stats(n)
        oka = all(S[k] <= bound[k] for k in ('F', 'D', 'R'))
        okb = S['hard'] == 0
        print('AMENDED %-14s F %d  D %.4f  R %.3e  (a) %s  (b) hard flips %d %s  (c) NOT RUN'
              % (n, S['F'], S['D'], S['R'], 'ok' if oka else 'FAIL', S['hard'],
                 'ok' if okb else 'FAIL'))
        out[n] = oka and okb
    for n, v in out.items():
        print('%s %s' % ('GATE_AMENDED_PASS' if v else 'GATE_AMENDED_FAIL', n))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--run', required=True)
    ap.add_argument('--amended', action='store_true',
                    help='the spec section 14 amended gate only (legs a and b; c NOT RUN)')
    ap.add_argument('--controls', default='pp:lsb,pp:lsb4321',
                    help='--amended: the two dither-seed control streams')
    ap.add_argument('--llama', action='append', default=[])
    ap.add_argument('--card', action='append', default=[])
    a = ap.parse_args()
    R = np.load(os.path.join(a.run, 'result.npz'))
    if a.amended:
        amended(R, a.controls.split(','))
        return
    names = [str(x) for x in R['names']]
    top_id, top_v, maxdiff = R['top_id'], R['top_v'], R['maxdiff']
    lens = R['seqlens']; off = np.concatenate([[0], np.cumsum(lens)])
    verdict = {n: True for n in names[1:]}
    print('run %s: streams %s, sequences %s (%d positions)' % (a.run, names, list(lens), off[-1]))

    # ---- TP vs PP directly
    for si, n in enumerate(names[1:], 1):
        agree = top_id[si, :, 0] == top_id[0, :, 0]
        print('DIRECT %-16s vs pp: top-1 agree %d/%d (%.4f)  mean|d top-1 logit| %.4f  '
              'max|d logit| mean %.4f max %.4f'
              % (n, agree.sum(), len(agree), agree.mean(),
                 np.abs(top_v[si, :, 0] - top_v[0, :, 0]).mean(), maxdiff[si].mean(), maxdiff[si].max()))
    # ---- leg D (LEDGER T0-1): direct TP vs PP, bounds declared before reading
    for si, n in enumerate(names[1:], 1):
        flips = top_id[si, :, 0] != top_id[0, :, 0]
        marg = top_v[0, :, 0] - top_v[0, :, 1]
        hard = flips & (marg > D_MARGIN)
        dl = np.abs(top_v[si, :, 0] - top_v[0, :, 0]).mean()
        okd = (hard.sum() == 0) and dl <= D_LOGIT
        print('GATE(D) %-16s flips %d (at PP margin > %.2f: %d)  mean|d top-1 logit| %.4f (<= %.2f)  %s'
              % (n, flips.sum(), D_MARGIN, hard.sum(), dl, D_LOGIT, 'ok' if okd else 'FAIL'))
        verdict[n] &= okd
    if 'blockmax' in R and R['blockmax'].size:
        for si, n in enumerate(names[1:]):
            bm = R['blockmax'][si]
            print('PERBLOCK %-16s worst rel RMS vs pp %.3e (block %d)%s'
                  % (n, bm.max(), int(bm.max(axis=1).argmax()), '  OVER 0.05' if bm.max() > 0.05 else ''))
            if bm.max() > 0.05:
                verdict[n] = False
    if 'tie_ok' in R:
        for si, n in enumerate(names):
            if not R['tie_ok'][si].all():
                print('TIE %-16s constructed tie resolved wrongly at %d/%d positions'
                      % (n, (~R['tie_ok'][si]).sum(), R['tie_ok'].shape[1]))
                if si:
                    verdict[n] = False

    # ---- oracle 1: llama.cpp
    for spec in a.llama:
        sidx, path = spec.split(':', 1); sidx = int(sidx)
        L = np.load(path)
        lid, lv = L['top_id'][:, 0], L['top_v'][:, 0]
        a0, a1 = off[sidx], off[sidx + 1]
        n_ = min(a1 - a0, len(lid))
        print('ORACLE llama.cpp seq %d (%s), %d positions' % (sidx, str(L['source'][0])[-60:], n_))
        res = {}
        for si, n in enumerate(names):
            ids = top_id[si, a0:a0 + n_, 0]; v = top_v[si, a0:a0 + n_, 0]
            hit = ids == lid[:n_]; dl = np.abs(v - lv[:n_])
            res[n] = (hit, dl)
            print('  %-16s top-1 == llama.cpp %d/%d (%.4f)  mean|top-1 logit - llama top-1| %.4f'
                  % (n, hit.sum(), n_, hit.mean(), dl.mean()))
        php, pdl = res['pp']
        for n in names[1:]:
            hit, _ = res[n]
            d = hit != php
            print('  PAIRED %-16s TP/PP disagree on %d positions: llama.cpp sides with TP %d, PP %d'
                  % (n, d.sum(), (hit & d).sum(), (php & d).sum()))
        for n in names[1:]:
            hit, dl = res[n]
            ok_rate = hit.mean() >= php.mean() - RATE_PP
            ok_l = dl.mean() <= LOGIT_X * pdl.mean()
            wins = []
            for w0, w1 in windows(n_):
                pr, pl = php[w0:w1].mean(), pdl[w0:w1].mean()
                tr, tl = hit[w0:w1].mean(), dl[w0:w1].mean()
                bad = (tr < pr - RATE_PP) or (tl > LOGIT_X * pl)
                wins.append('[%d,%d) %s' % (w0, w1, 'BREAK' if bad else 'ok'))
                if bad:
                    ok_rate = False
            print('  GATE(1) %-16s rate %s  logit %s  windows %s'
                  % (n, 'ok' if ok_rate else 'FAIL', 'ok' if ok_l else 'FAIL', ', '.join(wins)))
            verdict[n] &= ok_rate and ok_l

    # ---- oracle 2: the PP card's ids
    for spec in a.card:
        sidx, first, path = spec.split(':', 2); sidx, first = int(sidx), int(first)
        ids = np.array([int(x) for x in open(path).read().split()])
        a0 = off[sidx]
        npos = min(len(ids), lens[sidx] - first)
        res = {}
        for si, n in enumerate(names):
            pred = top_id[si, a0 + first:a0 + first + npos, 0]
            hit = pred == ids[:npos]
            res[n] = hit
        print('ORACLE card ids seq %d (%s), %d positions' % (sidx, path, npos))
        for n in names:
            print('  %-16s top-1 == card id %d/%d (%.4f)' % (n, res[n].sum(), npos, res[n].mean()))
        for n in names[1:]:
            ok = res[n].mean() >= res['pp'].mean() - RATE_PP
            wins = []
            for w0, w1 in windows(npos):
                bad = res[n][w0:w1].mean() < res['pp'][w0:w1].mean() - RATE_PP
                wins.append('[%d,%d) %s' % (w0, w1, 'BREAK' if bad else 'ok'))
                ok &= not bad
            print('  GATE(2) %-16s rate %s  windows %s' % (n, 'ok' if ok else 'FAIL', ', '.join(wins)))
            verdict[n] &= ok
    for n in names[1:]:
        print('%s %s' % ('GATE_PASS' if verdict[n] else 'GATE_FAIL', n))


if __name__ == '__main__':
    main()
