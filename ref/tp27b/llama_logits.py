#!/usr/bin/env python3
"""ref/tp27b/llama_logits.py -- llama.cpp's logits per position from a
tools/ref9b/dump_llamacpp capture, as the gate's oracle (1).

Two sources, in order of preference:
  * `result_output` records (llama.cpp's own logits, n = 248320): used as is.
  * `l_out-63` records only: llama.cpp's final residual, then rmsnorm x
    output_norm.weight and output.weight (Q6_K) dequantised by gguf-py, in
    float64 (the CPU lm_head instrument of hw/jc/card/results/
    jc27b_first_token_2026-10-09/lmhead_from_x.py, validated there against
    llama-server to its top-5 order and ~0.16 logprob).  The output says which.

usage: llama_logits.py CAPTURE.r9bs OUT.npz [--seqlen N ...]
OUT.npz: top_id [P,5], top_v [P,5], logits [P, VOCAB] float32, source.
Multiple captures (one per sequence) are concatenated in argument order."""
import argparse, os, sys
import numpy as np
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'tools', 'ref9b'))
import r9bs

GG = '/mnt/storage/llama-models/Qwen3.8-27B-Q4_K_M.gguf'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('captures', nargs='+')
    ap.add_argument('--out', required=True)
    a = ap.parse_args()
    rows_logits, rows_x, src = [], [], []
    for cap in a.captures:
        lg, lx = {}, {}
        for r in r9bs.read(cap, want={'result_output', 'l_out-63'}):
            if r.name == 'result_output':
                lg[r.tok] = r.value.astype(np.float32)
            elif r.name == 'l_out-63':
                lx[r.tok] = r.value
        if lg:
            for t in sorted(lg):
                rows_logits.append(lg[t].astype(np.float32))
            src.append('%s: llama.cpp result_output (%d positions)' % (cap, len(lg)))
        else:
            for t in sorted(lx):
                rows_x.append(lx[t])
            src.append('%s: llama.cpp l_out-63 + float64 Q6_K lm_head (%d positions)' % (cap, len(lx)))
    if rows_x:
        assert not rows_logits, 'mixing sources across captures is not supported'
        from gguf import GGUFReader
        from gguf.quants import dequantize
        R = GGUFReader(GG); T = {t.name: t for t in R.tensors}
        eps = float(R.fields['qwen35.attention.layer_norm_rms_epsilon'].parts[-1][0])
        w = np.asarray(T['output_norm.weight'].data, dtype=np.float64).reshape(-1)
        X = np.stack(rows_x)
        Xn = X / np.sqrt((X * X).mean(axis=1, keepdims=True) + eps) * w
        ow = T['output.weight']; raw = ow.data; nv = raw.shape[0]
        L = np.empty((X.shape[0], nv), dtype=np.float32)
        for s in range(0, nv, 8192):
            Wc = dequantize(raw[s:s + 8192], ow.tensor_type).astype(np.float64)
            L[:, s:s + Wc.shape[0]] = (Xn @ Wc.T).astype(np.float32)
    else:
        L = np.stack(rows_logits).astype(np.float32)
    top = np.argsort(-L, axis=1, kind='stable')[:, :5]
    np.savez(a.out, top_id=top, top_v=np.take_along_axis(L, top, axis=1), logits=L,
             source=np.array(src))
    for s in src:
        print(s)
    print('top1 ids:', ' '.join(str(x) for x in top[:, 0]))
    print('LLAMA_LOGITS_DONE %d positions' % L.shape[0])


if __name__ == '__main__':
    main()
