#!/usr/bin/env python3
"""ref/tp27b/run.py -- teacher-forced PP and TP (and TP mutant) forwards of the 27B
in one layer loop (each tensor decoded once for every stream), with:

  * the PER-BLOCK COMPARE: every TP stream's residual against the PP stream's
    after every block, relative RMS per position (bound declared in
    ref/tp27b/LEDGER.md before the first run: PERBLOCK_MAX = 0.05);
  * optionally, PP against llama.cpp's own l_out-<il> (an r9bs capture);
  * per position: each stream's top-5 ids and logits, the logit at llama.cpp's
    top-1 id (if given), and for each TP stream the max |logit - PP logit|.

usage: run.py --seq FILE [--seq FILE ...] --streams pp,tp,tp:vh_contig,...
              --out DIR [--lout R9BS] [--llama-top NPZ] [--layers N]
FILE: whitespace-separated token ids.  Results: DIR/result.npz, DIR/blocks.txt.
"""
import argparse, os, sys, time
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import model as M

PERBLOCK_MAX = 0.05


def relrms(a, b):
    num = np.sqrt(((a - b) ** 2).mean(axis=1))
    den = np.sqrt((b ** 2).mean(axis=1))
    return num / np.maximum(den, 1e-30)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--seq', action='append', required=True)
    ap.add_argument('--maxlen', type=int, default=0)
    ap.add_argument('--streams', default='pp,tp')
    ap.add_argument('--out', required=True)
    ap.add_argument('--lout', default=None, help='llama.cpp l_out r9bs (single-sequence runs)')
    ap.add_argument('--layers', type=int, default=M.N_LAYER)
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)

    seqs = []
    for f in a.seq:
        t = [int(x) for x in open(f).read().split()]
        if a.maxlen:
            t = t[:a.maxlen]
        seqs.append(t)
    W = M.Weights()
    names = a.streams.split(',')
    streams = []
    for n in names:
        mode, _, mut = n.partition(':')
        streams.append(M.Stream(W, seqs, mode, [mut] if mut else []))
    assert names[0] == 'pp', 'the first stream must be pp (the compare reference)'
    # streams named pp:<x> are PP controls and are compared to pp like TP streams
    N = streams[0].N
    log = open(os.path.join(a.out, 'blocks.txt'), 'w')

    def say(s):
        print(s, flush=True)
        log.write(s + '\n'); log.flush()

    say('TP27B run: %d sequences, %d positions, streams %s, layers %d'
        % (len(seqs), N, names, a.layers))
    lout = None
    if a.lout:
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'tools', 'ref9b'))
        import r9bs
        lout = {}
        for r in r9bs.read(a.lout):
            if r.name.startswith('l_out-'):
                lout[(int(r.name.split('-')[1]), r.tok)] = r.value
    emb = W.embed([t for s in seqs for t in s])
    X0 = M.reg_put(emb)
    Xs = [X0 for _ in streams]
    blockmax = {n: [] for n in names[1:]}
    t0 = time.time()
    for il in range(a.layers):
        tl = time.time()
        Xs = [s.layer(il, X) for s, X in zip(streams, Xs)]
        for nm in list(W._open):
            if nm.startswith('blk.%d.' % il):
                W.release(nm)
        ref = Xs[0].v
        parts = []
        for n, X in zip(names[1:], Xs[1:]):
            r = relrms(X.v, ref)
            blockmax[n].append(r)
            parts.append('%s max %.2e mean %.2e%s' % (n, r.max(), r.mean(),
                                                     ' OVER' if r.max() > PERBLOCK_MAX else ''))
        extra = ''
        if lout is not None and len(seqs) == 1:
            L = np.stack([lout[(il, p)] for p in range(N)])
            c = [np.corrcoef(ref[p], L[p])[0, 1] for p in (0, N - 1)]
            rr = relrms(ref, L)
            extra = ' | PP vs llama.cpp l_out: corr p0 %.5f pLast %.5f relrms p0 %.4f pLast %.4f' % (
                c[0], c[1], rr[0], rr[-1])
        say('BLOCK %2d %s %6.1fs | %s%s' % (il, 'attn' if M.is_attn(il) else 'gdn ',
                                            time.time() - tl, ' | '.join(parts), extra))
    say('layers done in %.0f s' % (time.time() - t0))

    # LM head for every stream, chunked over positions
    K5 = 5
    top_id = np.zeros((len(streams), N, K5), dtype=np.int64)
    top_v = np.zeros((len(streams), N, K5))
    maxdiff = np.zeros((len(streams), N))
    tie_ok = np.zeros((len(streams), N), dtype=bool)
    gens = [s.logits_raw(X) for s, X in zip(streams, Xs)]
    for chunks in zip(*gens):
        a0 = chunks[0][0]
        vals = [Y.astype(np.float64) * np.ldexp(1.0, -e)[:, None] for (_, Y, e) in chunks]
        for p in range(vals[0].shape[0]):
            ref = vals[0][p]
            for si, v in enumerate(vals):
                n = names[si]
                if n.endswith(':tie_rev') or (n == 'tp'):
                    idx = M.tp_argmax(v[p], tie_rev=n.endswith(':tie_rev'))
                else:
                    idx = M.argmax_first(v[p])
                o = np.argsort(-v[p], kind='stable')[:K5]
                o[0] = idx
                top_id[si, a0 + p] = o
                top_v[si, a0 + p] = v[p][o]
                maxdiff[si, a0 + p] = np.abs(v[p] - ref).max()
                # constructed tie: copy die 0's maximum to a die-1 index and
                # require the exchange to return die 0's (the first) index
                if n == 'pp' or n.startswith('tp'):
                    w = v[p].copy()
                    i0 = int(np.argmax(w[:M.VOCAB // 2]))
                    w[:] = np.minimum(w, w[i0]); w[M.VOCAB // 2 + 17] = w[i0]
                    got = (M.tp_argmax(w, tie_rev=n.endswith(':tie_rev')) if n.startswith('tp')
                           else M.argmax_first(w))
                    tie_ok[si, a0 + p] = (got == M.argmax_first(w))
    np.savez(os.path.join(a.out, 'result.npz'), names=np.array(names), top_id=top_id,
             top_v=top_v, maxdiff=maxdiff, tie_ok=tie_ok,
             seqlens=np.array([len(s) for s in seqs]),
             blockmax=np.array([np.stack(blockmax[n]) for n in names[1:]]) if names[1:] else np.zeros(0),
             sat32=np.array([s.stats.get('sat32', 0) for s in streams]))
    for si, n in enumerate(names):
        agree = (top_id[si, :, 0] == top_id[0, :, 0]).mean()
        say('STREAM %-16s top1==PP %.4f  mean|top1 logit - PP top1| %.4f  max|dlogit| mean %.4f max %.4f'
            '  constructed-tie ok %d/%d  sat32 %d'
            % (n, agree, np.abs(top_v[si, :, 0] - top_v[0, :, 0]).mean(), maxdiff[si].mean(),
               maxdiff[si].max(), tie_ok[si].sum(), N, streams[si].stats.get('sat32', 0)))
    say('TP27B_RUN_DONE')


if __name__ == '__main__':
    main()
