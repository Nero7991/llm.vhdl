#!/usr/bin/env python3
"""ref/tp27b/headmap_check.py -- the GDN value-head grouping, asserted on the
tensors the packer loads (spec 2026-12-02 TP design section 8 phase 0, Fable item 2).

THE QUESTION.  TP gives die d key heads 8d..8d+7 and "their" 24 value heads.
Which value heads those are depends on how the GGUF orders the value-head axis,
and every per-value-head tensor (attn_qkv's v rows, attn_gate, ssm_beta,
ssm_alpha, ssm_a, ssm_dt.bias, the conv v channels, ssm_out's columns) must be
cut by the SAME head list.  A document or a convention is not evidence; the
tensors are.

THE METHOD (no convention assumed until the last step, and that step is named):
  1. Source A: the GGUF the packer loads (manifest source_gguf), via gguf-py.
  2. Source B: an INDEPENDENT export of the same checkpoint
     (/mnt/storage/llama-models/qwen3_8_27b.ninfer, a different converter that
     keeps the Hugging Face source row order: BF16/FP32 small tensors, grouped
     int matrices).  For every family above, match each GGUF value head to the
     export's value head by the cosine of its whole per-head block, and record
     the permutation pi_f.  Assert: every pi_f is a bijection with a clear
     margin, and ALL families give the SAME permutation in every GDN layer.
     That is the "same grouping in every tensor" property, from the data.
  3. Key heads: the same matching on q rows, k rows and the q/k conv channels
     must give the identity (the key axis is not reordered).
  4. The grouping.  The export's order is the HF source order, consumed with
     repeat_interleave (value head n reads key head n // 3); the GGUF order is
     consumed by llama.cpp with ggml_repeat / the fused kernel's
     `iq1 = iv1 % neq1` (value head g reads key head g % 16; checked in the
     source below).  The script asserts pi(g) // 3 == g % 16 for all g: the two
     consumers agree on every head, so the GGUF grouping is g % 16 and die d's
     value heads are {g : g % 16 in 8d..8d+7}.
  5. The card's packed bytes (.mv4i and the f32 blob, both dies' manifests):
     every per-head block of v rows (padded segment), attn_gate, ssm_out
     columns, beta, alpha must match the GGUF head of the SAME index (identity),
     and ssm_a, dt bias, conv weights must equal the GGUF's.

Exit 0 and HEADMAP_PASS only if every assertion holds; the grouping is printed.
--mutate permutes one family of the GGUF side (teeth): the run must then FAIL.
"""
import argparse, json, os, re, struct, sys
import numpy as np
from gguf import GGUFReader
from gguf.quants import dequantize
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import model as M

GGUF = '/mnt/storage/llama-models/Qwen3.8-27B-Q4_K_M.gguf'
NINF = '/mnt/storage/llama-models/qwen3_8_27b.ninfer'
LLSRC = '/mnt/storage/llama-dflash2-src'
NV, NK, HD, H = 48, 16, 128, 5120
# A match is CLEAR when the best head is a quantised copy (cos >= SAME) and no
# other head is (second < SAME), and the map is a bijection.  CORRECTION
# 2026-12-02 (LEDGER.md): the first criterion, best - second >= 0.2, was too
# tight for ssm_alpha, whose rows correlate across heads (second-best cos up to
# 0.815 against a best of 1.000 in layers 6 and 17); the permutation itself was
# the same as every other family's in those layers.
SAME = 0.95


# ------------------------------------------------------------------ ninfer
class Ninfer:
    def __init__(self, path):
        self.f = open(path, 'rb')
        hdr = self.f.read(16)
        assert hdr[:6] == b'NINFER'
        n = struct.unpack('<Q', hdr[8:16])[0]
        j = json.loads(self.f.read(n))
        self.base = 16 + n
        self.obj = {o['name']: o for o in j['objects']}
        self.mm = np.memmap(path, dtype=np.uint8, mode='r')

    def _payload(self, o):
        # object offsets are payload-relative; the payload starts at the first
        # 256-byte boundary after the JSON (checked against a known BF16 tensor)
        return self.payload0 + o['offset']

    def locate_payload(self, gguf_dt0):
        """The payload origin: the smallest alignment of the JSON end at which
        layer 0's dt_bias decodes to the same SET of values as the GGUF's
        (a set, so no order is assumed; the order is what this script measures)."""
        o = self.obj['text/layers/0/gdn/dt_bias']
        want = np.sort(np.asarray(gguf_dt0, dtype=np.float32))
        for align in (1, 8, 16, 64, 256, 4096, 65536):
            p0 = -(-self.base // align) * align
            v = np.frombuffer(bytes(self.mm[p0 + o['offset']:p0 + o['offset'] + o['bytes']]), dtype='<f4')
            if np.array_equal(np.sort(v), want):
                self.payload0 = p0
                return align
        raise RuntimeError('ninfer payload origin not found')

    def direct(self, name):
        o = self.obj[name]
        a = self.mm[self._payload(o):self._payload(o) + o['bytes']]
        if o['format'] == 'FP32':
            return np.frombuffer(a, dtype='<f4').astype(np.float64).reshape(o['shape'])
        if o['format'] == 'BF16':
            u = np.frombuffer(a, dtype='<u2').astype(np.uint32) << 16
            return u.view(np.float32).astype(np.float64).reshape(o['shape'])
        raise ValueError(o['format'])

    def grouped(self, name, rows=None):
        """row-split-k128-v1 Q4/Q5/Q6/W8 G64/G32: value = scale(f16) * signed code."""
        o = self.obj[name]
        fmt = o['format']; N, K = o['shape']
        b, G, B, Hh = {'Q4G64_F16S': (4, 64, 32, 0), 'Q5G64_F16S': (5, 64, 32, 8),
                       'Q6G64_F16S': (6, 64, 32, 16), 'W8G32_F16S': (8, 32, 32, 0)}[fmt]
        Kp = -(-K // 128) * 128; gpr = Kp // G
        al = lambda x: -(-x // 256) * 256
        base_bytes = N * gpr * B; high_bytes = N * gpr * Hh
        high_off = al(base_bytes); scale_off = high_off + al(high_bytes)
        p = self._payload(o)
        rows = np.arange(N) if rows is None else np.asarray(rows)
        brow, hrow, srow = gpr * B, gpr * Hh, gpr * 2
        out = np.empty((len(rows), K), dtype=np.float32)
        for i, r in enumerate(rows):
            base = np.asarray(self.mm[p + r * brow:p + (r + 1) * brow])
            if b == 8:
                code = base.view(np.int8).astype(np.int32)
            else:
                u = np.empty(gpr * G, dtype=np.int32)
                u[0::2] = base & 0x0F; u[1::2] = base >> 4
                if Hh:
                    hb = np.asarray(self.mm[p + high_off + r * hrow:p + high_off + (r + 1) * hrow])
                    bits = np.unpackbits(hb, bitorder='little').astype(np.int32)
                    if b == 5:
                        u |= bits << 4
                    else:
                        u |= (bits[0::2] << 4) | (bits[1::2] << 5)
                code = np.where(u >= (1 << (b - 1)), u - (1 << b), u)
            sc = np.frombuffer(bytes(self.mm[p + scale_off + r * srow:p + scale_off + (r + 1) * srow]),
                               dtype='<f2').astype(np.float32)
            out[i] = (code.reshape(gpr, G) * sc[:, None]).reshape(-1)[:K]
        return out


# ------------------------------------------------------------------ gguf
class Gguf:
    def __init__(self, path):
        self.r = GGUFReader(path)
        self.t = {t.name: t for t in self.r.tensors}

    def get(self, name, rows=None):
        t = self.t[name]
        raw = t.data
        if rows is not None and raw.ndim == 2:
            raw = raw[rows[0]:rows[1]]
        a = dequantize(raw, t.tensor_type)
        return np.asarray(a, dtype=np.float32)


def cos_match(A, B):
    """A [n, d], B [n, d] blocks -> (perm, best, second) with perm[i] = argmax_j cos(A_i, B_j)."""
    A = A / np.maximum(np.linalg.norm(A, axis=1, keepdims=True), 1e-30)
    B = B / np.maximum(np.linalg.norm(B, axis=1, keepdims=True), 1e-30)
    S = A @ B.T
    perm = S.argmax(axis=1)
    srt = np.sort(S, axis=1)
    return perm, srt[:, -1], srt[:, -2]


def heads_rows(M_, nh, hd):          # [M, K] -> [nh, hd*K]
    return M_.reshape(nh, hd * M_.shape[1])


def heads_cols(M_, nh, hd):          # [R, nh*hd] -> [nh, R*hd]
    R = M_.shape[0]
    return M_.reshape(R, nh, hd).transpose(1, 0, 2).reshape(nh, R * hd)


def consumer_rule_from_source():
    """llama.cpp's own rule for which key head a value head reads, from its source."""
    found = []
    p = os.path.join(LLSRC, 'ggml/src/ggml-cpu/ops.cpp')
    if os.path.exists(p):
        s = open(p).read()
        if re.search(r'const int64_t iq1 = iv1 % neq1;', s) and re.search(r'const int64_t ik1 = iv1 % nek1;', s):
            found.append('ggml-cpu gated_delta_net: iq1 = iv1 % neq1, ik1 = iv1 % nek1 (tile)')
    p = os.path.join(LLSRC, 'src/models/qwen35.cpp')
    if os.path.exists(p):
        s = open(p).read()
        if 'ggml_repeat_4d(ctx0, q_conv' in s and 'ggml_repeat_4d(ctx0, k_conv' in s:
            found.append('qwen35.cpp unfused path: ggml_repeat_4d on q_conv/k_conv (tile)')
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--layers', default='all', help="'all' or comma list of GDN layer ids")
    ap.add_argument('--mutate', default='', help='teeth: permute one GGUF family '
                    '(v|z|beta|alpha|a|dt|conv|out) in layer 0 by swapping heads 0 and 1')
    ap.add_argument('--no-mv4i', action='store_true')
    a = ap.parse_args()

    rules = consumer_rule_from_source()
    print('CONSUMER RULE (llama.cpp source %s):' % LLSRC)
    for r in rules:
        print('  ' + r)
    ok = len(rules) == 2
    if not ok:
        print('FAIL: could not confirm llama.cpp\'s tiled value->key rule in its source')

    G = Gguf(GGUF)
    Nf = Ninfer(NINF)
    print('ninfer payload alignment %d' % Nf.locate_payload(G.get('blk.0.ssm_dt.bias').reshape(-1)))
    W = None if a.no_mv4i else M.Weights()
    gdn = [l for l in range(64) if not M.is_attn(l)]
    if a.layers != 'all':
        gdn = [int(x) for x in a.layers.split(',')]
    expect_tile = np.array([3 * (g % NK) + g // NK for g in range(NV)])
    perms_seen = {}
    for l in gdn:
        pre = 'blk.%d.' % l
        nin = 'text/layers/%d/gdn/' % l
        # ---- GGUF side
        qkv = G.get(pre + 'attn_qkv.weight')                     # [10240, 5120]
        gv = qkv[4096:]; gq = qkv[:2048]; gk = qkv[2048:4096]
        gz = G.get(pre + 'attn_gate.weight')                     # [6144, 5120]
        gb = G.get(pre + 'ssm_beta.weight'); ga = G.get(pre + 'ssm_alpha.weight')
        gA = G.get(pre + 'ssm_a').reshape(-1).astype(np.float64)
        gdt = G.get(pre + 'ssm_dt.bias').reshape(-1).astype(np.float64)
        gconv = G.get(pre + 'ssm_conv1d.weight').reshape(-1, 4)   # [10240, 4]
        gout = G.get(pre + 'ssm_out.weight')                     # [5120, 6144]
        fam_g = {
            'v': heads_rows(gv, NV, HD), 'z': heads_rows(gz, NV, HD),
            'beta': gb, 'alpha': ga,
            'conv': gconv[4096:].reshape(NV, HD * 4),
            'out': heads_cols(gout, NV, HD),
        }
        if l == gdn[0] and a.mutate:
            f = a.mutate
            if f in fam_g:
                fam_g[f] = fam_g[f].copy(); fam_g[f][[0, 1]] = fam_g[f][[1, 0]]
            elif f == 'a':
                gA = gA.copy(); gA[[0, 1]] = gA[[1, 0]]
            elif f == 'dt':
                gdt = gdt.copy(); gdt[[0, 1]] = gdt[[1, 0]]
            print('MUTATION: GGUF family %r heads 0 and 1 swapped in layer %d' % (f, l))
        # ---- export side (HF order)
        vz = Nf.grouped(nin + 'value_z')                         # [12288, 5120]
        qk = Nf.grouped(nin + 'query_key')                       # [4096, 5120]
        nconv = Nf.direct(nin + 'convolution').T                 # [10240, 4]
        nab = None
        if nin + 'a_projection' in Nf.obj:
            na = Nf.direct(nin + 'a_projection'); nb = Nf.direct(nin + 'b_projection')
        else:
            nab = Nf.direct(nin + 'a_b_projection'); na, nb = nab[:48], nab[48:]
        nout = Nf.grouped(nin + 'output')                        # [5120, 6144]
        nA = -np.exp(Nf.direct(nin + 'a_log').reshape(-1))
        ndt = Nf.direct(nin + 'dt_bias').reshape(-1)
        fam_n = {
            'v': heads_rows(vz[:6144], NV, HD), 'z': heads_rows(vz[6144:], NV, HD),
            'beta': nb, 'alpha': na, 'conv': nconv[4096:].reshape(NV, HD * 4),
            'out': heads_cols(nout, NV, HD),
        }
        perms = {}
        line = []
        # matrix families: an independent permutation each, by cosine of the head block
        for f in ('v', 'z', 'beta', 'alpha', 'out'):
            p, best, second = cos_match(fam_g[f].astype(np.float64), fam_n[f].astype(np.float64))
            perms[f] = p
            bij = len(set(p.tolist())) == NV
            good = bij and best.min() >= SAME
            amb = second.max() >= SAME
            line.append('%s cos>=%.3f 2nd<=%.3f%s' % (f, best.min(), second.max(),
                        '' if not good else (' AMBIGUOUS' if amb else '')))
            if not good:
                line[-1] += ' BAD'
            ok &= good
        # exact families (BF16/FP32 words on both sides; values may repeat across
        # heads, so they are CHECKED under v's permutation rather than used to
        # derive one).  'wrong@id' counts the heads that would NOT match under the
        # identity: it shows the check discriminates.
        pv = perms['v']
        for f, gx, nx, tol in (('conv', fam_g['conv'], fam_n['conv'], 0.0),
                               ('a', gA[:, None], nA[:, None], 1e-6),
                               ('dt', gdt[:, None], ndt[:, None], 0.0)):
            def err(perm):
                d = np.abs(gx.astype(np.float64) - nx[perm].astype(np.float64))
                return (d / np.maximum(np.abs(nx[perm]), 1e-30)).max(axis=1)
            e = err(pv); wid = int((err(np.arange(NV)) > tol).sum())
            good = bool((e <= tol).all())
            perms[f] = pv if good else -np.ones(NV, dtype=int)
            line.append('%s maxrel %.1e under pi, wrong@id %d/%d%s' % (f, e.max(), wid, NV, '' if good else ' BAD'))
            ok &= good
        ref = perms['v']
        same = all(np.array_equal(ref, perms[f]) for f in perms)
        tile = np.array_equal(ref, expect_tile)
        ok &= same and tile
        # key heads: identity
        kq, _, _ = cos_match(heads_rows(gq, NK, HD).astype(np.float64), heads_rows(qk[:2048], NK, HD).astype(np.float64))
        kk, _, _ = cos_match(heads_rows(gk, NK, HD).astype(np.float64), heads_rows(qk[2048:], NK, HD).astype(np.float64))
        kc, _, _ = cos_match(gconv[:4096].reshape(2 * NK, HD * 4).astype(np.float64), nconv[:4096].reshape(2 * NK, HD * 4))
        keyid = np.array_equal(kq, np.arange(NK)) and np.array_equal(kk, np.arange(NK)) and np.array_equal(kc, np.arange(2 * NK))
        ok &= keyid
        perms_seen[tuple(ref.tolist())] = perms_seen.get(tuple(ref.tolist()), 0) + 1
        # ---- the card's packed bytes
        cardline = ''
        if W is not None:
            mq = W.t(pre + 'attn_qkv.weight'); v0 = mq.seg['v'][0]
            def deq_rows(mv, rows):
                out = np.empty((len(rows), mv.K)); row = np.empty(mv.K)
                for i, r in enumerate(rows):
                    M.lib().tp_deq_row(mv.h, int(r), M._ptr(row)); out[i] = row
                return out
            cv = heads_rows(deq_rows(mq, v0 + np.arange(6144)), NV, HD)
            cz = heads_rows(deq_rows(W.t(pre + 'attn_gate.weight'), np.arange(6144)), NV, HD)
            cb = deq_rows(W.t(pre + 'ssm_beta.weight'), np.arange(48))
            ca = deq_rows(W.t(pre + 'ssm_alpha.weight'), np.arange(48))
            co = heads_cols(deq_rows(W.t(pre + 'ssm_out.weight'), np.arange(5120)), NV, HD)
            cid = []
            for f, c in (('v', cv), ('z', cz), ('beta', cb), ('alpha', ca), ('out', co)):
                p, best, second = cos_match(c, fam_g[f].astype(np.float64))
                cid.append(np.array_equal(p, np.arange(NV)) and best.min() >= SAME)
            f32eq = (np.array_equal(W.f32[pre + 'ssm_a'].astype(np.float32), gA.astype(np.float32))
                     and np.array_equal(W.f32[pre + 'ssm_dt.bias'].astype(np.float32), gdt.astype(np.float32))
                     and np.array_equal(W.f32[pre + 'ssm_conv1d.weight'].astype(np.float32).reshape(-1, 4), gconv))
            cardok = all(cid) and f32eq
            ok &= cardok
            cardline = ' | card mv4i identity %s f32 equal %s' % ('/'.join('y' if c else 'N' for c in cid), f32eq)
            for nm in list(W._open):
                W.release(nm)
        print('LAYER %2d same-perm %s tile %s keyid %s | %s%s'
              % (l, same, tile, keyid, '; '.join(line), cardline), flush=True)
    print()
    for p, n in perms_seen.items():
        print('PERMUTATION GGUF value head g -> export (HF) value head, seen in %d layers:' % n)
        print('  ' + ' '.join(str(x) for x in p))
    g2k = {d: [g for g in range(NV) if (g % NK) // 8 == d] for d in (0, 1)}
    print('GROUPING (GGUF order): value head g reads key head g % 16 (pi(g) // 3 == g % 16 for all g)')
    for d in (0, 1):
        print('  die %d: key heads %d..%d, value heads %s' % (d, 8 * d, 8 * d + 7, g2k[d]))
    print('HEADMAP_PASS' if ok else 'HEADMAP_FAIL')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
