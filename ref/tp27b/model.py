#!/usr/bin/env python3
"""ref/tp27b/model.py -- the Qwen3.8-27B forward, pipeline (PP) and two-die tensor
parallel (TP), on the card's packed bytes, teacher-forced over whole sequences.

Spec: docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md, sections 3
(the split), 4 (numerics: BFP16 partials + VEC_RES3) and 8 (phase 0).

WHAT IS COMPOSED FROM WHAT
  * every subsystem A job: ref/matvec_int4.c's 7.4 arithmetic on the .mv4i bytes
    (ref/tp27b/tp_mv.c, checked bit-exact against mv4i_matvec by --selftest),
    then the per-JOB BFP scan of ref/run9b.c's a_job (ns over the job's rows);
  * the residual add: PP uses ref/seq_vec_res_vec.c's two-operand recipe
    unmodified (OP_VEC_RES); TP uses ref/seq_vec_res3_vec.c (VEC_RES3);
  * everything between A jobs (norms, conv, SiLU, softplus, the delta rule,
    attention, SwiGLU) is ref/run9b.c's rung-3 model transcribed to numpy:
    computed in double and re-packed to the region format by run9b's reg_put
    rule.  It is NOT the card's fixed-point B or C; run9b states the same gap.

THE TP SPLIT (die d in {0,1})
  GDN block: key heads KH_d = 8d..8d+7; value heads VH_d = the value heads whose
  key head (by the GGUF consumer rule, value head h reads key head h % 16; see
  headmap_check.py, which asserts it on the loaded tensors) is in KH_d.
  Column-parallel jobs (q, k, v, z, beta, alpha, ffn_gate, ffn_up) keep the die's
  rows and pack over THEIR OWN rows (own block exponent).  Row-parallel jobs
  (ssm_out, attn_output, ffn_down) keep the die's 32-column blocks, run in BFP
  output mode over all 5,120 rows (own exponent): the partial y_d.  The residual
  is VEC_RES3(x, y_0, y_1), operands in that fixed order.  Attention: q heads
  12d..12d+11, KV heads 2d, 2d+1 (q head h reads KV head h // 6).  LM head: rows
  124,160d.. per die, local first-max argmax, exchange, lower index wins a tie.

MUTANTS (TP only; each must fail the gate or the per-block compare):
  vh_contig   value heads 24d..24d+23 assigned contiguously (the GGUF tiles them)
  out_wrong   row-parallel ssm_out reads the OTHER die's column blocks
  kv_swap     die d's KV heads 2d and 2d+1 swapped
  res3_drop1  VEC_RES3 drops y_1
  tie_rev     argmax exchange: the HIGHER index wins a tie
RESOLUTION PROBES (not defects; what the gate can and cannot see):
  pbits12, pbits10, pbits8   each die's partial keeps only 12 / 10 / 8 mantissa bits
"""
import ctypes, json, math, os, sys
import numpy as np

HIDDEN, FFN, VOCAB, N_LAYER = 5120, 17408, 248320, 64
LIN_KH, LIN_VH, LIN_HD, KCONV = 16, 48, 128, 4
KEY_DIM, VAL_DIM = LIN_KH * LIN_HD, LIN_VH * LIN_HD
CONV_DIM = 2 * KEY_DIM + VAL_DIM
ATT_QH, ATT_KVH, ATT_HD, N_ROT = 24, 4, 256, 64
RMS_EPS, ROPE_BASE = 1e-6, 1.0e7
NDIE = 2

PACK_A = '/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc'
PACK_B = '/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc'
PACK_ALL = '/mnt/storage/llama-models/qwen38-27b-mv4i'
LIB = os.environ.get('TP27B_LIB', os.path.expanduser('~/regress_scratch/tp0/libtp27b.so'))
NTHREADS = int(os.environ.get('TP27B_THREADS', '10'))


def is_attn(il):
    return (il + 1) % 4 == 0


# ------------------------------------------------------------------ library
_lib = None


def lib():
    global _lib
    if _lib is None:
        L = ctypes.CDLL(LIB)
        P = ctypes.POINTER
        L.tp_open.argtypes = [ctypes.c_char_p, P(ctypes.c_void_p)]
        L.tp_hdr.argtypes = [ctypes.c_void_p] + [P(ctypes.c_int)] * 4
        L.tp_mv_raw.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int,
                                ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p,
                                ctypes.c_int, ctypes.c_void_p, ctypes.c_int,
                                P(ctypes.c_int64)]
        L.tp_ref_raw.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
        L.tp_deq_row.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
        L.tp_drop.argtypes = [ctypes.c_void_p]
        L.vec_res3.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p,
                               ctypes.c_int, ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p,
                               P(ctypes.c_int), P(ctypes.c_int)]
        L.vec_res2.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p,
                               ctypes.c_int, ctypes.c_void_p, P(ctypes.c_int), P(ctypes.c_int)]
        _lib = L
    return _lib


def _ptr(a):
    return a.ctypes.data_as(ctypes.c_void_p)


class MV:
    """One packed tensor: the handle, its header, its qkv segment plan."""

    def __init__(self, path, entry=None):
        h = ctypes.c_void_p()
        rc = lib().tp_open(path.encode(), ctypes.byref(h))
        if rc:
            raise RuntimeError('tp_open %s rc %d' % (path, rc))
        self.h, self.path = h, path
        M, K, we, os_ = (ctypes.c_int() for _ in range(4))
        lib().tp_hdr(h, ctypes.byref(M), ctypes.byref(K), ctypes.byref(we), ctypes.byref(os_))
        self.M, self.K, self.w_exp, self.out_shift = M.value, K.value, we.value, os_.value
        if entry is not None:
            for k_, v_ in (('M', self.M), ('K', self.K), ('w_exp', self.w_exp),
                           ('out_shift', self.out_shift)):
                if int(entry[k_]) != v_:
                    raise RuntimeError('manifest disagrees with header on %s: %s' % (k_, path))
        self.seg = {}
        for s in (entry or {}).get('segments', []) or []:
            self.seg[s['name']] = (int(s['row_start']), int(s['n_rows']), int(s['logical_row']))

    def raw(self, rows, cblk, Xc):
        """Raw int32 [N, len(rows)] for compacted input mantissas Xc [N, 32*len(cblk)]."""
        rows = np.ascontiguousarray(rows, dtype=np.int32)
        cblk = np.ascontiguousarray(cblk, dtype=np.int32)
        Xc = np.ascontiguousarray(Xc, dtype=np.int16)
        N = Xc.shape[0]
        assert Xc.shape[1] == 32 * len(cblk)
        Y = np.empty((N, len(rows)), dtype=np.int32)
        sat = ctypes.c_int64(0)
        rc = lib().tp_mv_raw(self.h, _ptr(rows), len(rows), _ptr(cblk), len(cblk),
                             _ptr(Xc), N, _ptr(Y), NTHREADS, ctypes.byref(sat))
        if rc:
            raise RuntimeError('tp_mv_raw %s rc %d (width discipline)' % (self.path, rc))
        return Y, sat.value

    def drop(self):
        lib().tp_drop(self.h)


class Weights:
    def __init__(self):
        self.mv, self.f32 = {}, {}
        for d in (PACK_A, PACK_B):
            man = json.load(open(os.path.join(d, 'manifest.json')))
            for f in man['files']:
                if f['kind'] == 'mv4i':
                    self.mv.setdefault(f['tensor'], (os.path.join(d, f['file']), f))
                elif f['kind'] == 'f32blob':
                    blob = np.memmap(os.path.join(d, f['file']), dtype='<f4', mode='r')
                    for e in f['entries']:
                        if e['name'] not in self.f32:
                            o, n = e['offset'] // 4, e['nbytes'] // 4
                            self.f32[e['name']] = np.asarray(blob[o:o + n], dtype=np.float64)
        self.mv.setdefault('token_embd.weight', (os.path.join(PACK_ALL, 'token_embd.weight.mv4i'), None))
        self._open = {}

    def t(self, name):
        if name not in self._open:
            p, e = self.mv[name]
            self._open[name] = MV(p, e)
        return self._open[name]

    def release(self, name):
        m = self._open.pop(name, None)
        if m is not None:
            m.drop()

    def embed(self, toks):
        m = self.t('token_embd.weight')
        out = np.empty((len(toks), HIDDEN))
        row = np.empty(HIDDEN)
        for i, t in enumerate(toks):
            lib().tp_deq_row(m.h, int(t), _ptr(row))
            out[i] = row
        return out


# ------------------------------------------------------------------ regions
class Reg:
    """int16 mantissas [N, n] with one exponent per row (per position);
    value = m * 2^-e (tools/pack_int4.py's sign convention)."""

    def __init__(self, m, e):
        self.m = np.ascontiguousarray(m, dtype=np.int16)
        self.e = np.asarray(e, dtype=np.int64)

    @property
    def v(self):
        return self.m.astype(np.float64) * np.ldexp(1.0, -self.e)[:, None]

    def cols(self, idx):
        return Reg(self.m[:, idx], self.e)


def reg_put(v):
    """ref/run9b.c reg_put: shift so the max magnitude lands in bit 14, round half
    toward +inf, saturate.  Per row.  floor(log2(amax)) is taken exactly (frexp)."""
    v = np.asarray(v, dtype=np.float64)
    amax = np.abs(v).max(axis=1)
    _, k = np.frexp(amax)                     # amax = f * 2^k, f in [0.5, 1)
    e = np.where(amax > 0, 14 - (k - 1), 0).astype(np.int64)
    s = v * np.ldexp(1.0, e)[:, None]
    m = np.clip(np.floor(s + 0.5), -32768, 32767)
    m[amax == 0] = 0
    return Reg(m.astype(np.int16), e)


def _msb(a):
    a = np.asarray(a, dtype=np.int64)
    out = np.zeros(a.shape, dtype=np.int64)
    nz = a > 0
    out[nz] = np.floor(np.log2(a[nz].astype(np.float64))).astype(np.int64)
    # exact correction near powers of two
    hi = nz & ((np.int64(1) << (out + 1)) <= a)
    out[hi] += 1
    lo = nz & ((np.int64(1) << out) > a)
    out[lo] -= 1
    return out


def pack_job(Y, x_exp, mvt):
    """run9b a_job's scan: ns over the JOB's rows (per position), round half up,
    sat16; exponent w_exp + x_exp - out_shift - ns."""
    Y = Y.astype(np.int64)
    amax = np.abs(Y).max(axis=1)
    ns = np.maximum(_msb(amax) - 14, 0)
    bias = np.where(ns > 0, np.int64(1) << np.maximum(ns - 1, 0), 0)
    m = np.right_shift(Y + bias[:, None], ns[:, None])
    m = np.clip(m, -32768, 32767).astype(np.int16)
    return Reg(m, mvt.w_exp + x_exp - mvt.out_shift - ns)


def a_job(W, name, X, rows=None, cblk=None, stats=None):
    """One subsystem A job.  rows: file row indices (None = all M); cblk: the
    32-column blocks the input region X holds, in X's column order (None = all)."""
    m = W.t(name)
    if rows is None:
        rows = np.arange(m.M)
    if cblk is None:
        cblk = np.arange(m.K // 32)
    assert X.m.shape[1] == 32 * len(cblk)
    Y, sat = m.raw(rows, cblk, X.m)
    if stats is not None and sat:
        stats['sat32'] = stats.get('sat32', 0) + sat
    return pack_job(Y, X.e, m)


def vec_res2(x, y):
    N, n = x.m.shape
    out = np.empty((N, n), dtype=np.int16)
    oe = np.empty(N, dtype=np.int64)
    a, s = ctypes.c_int(), ctypes.c_int()
    for i in range(N):
        xi, yi, oi = (np.ascontiguousarray(z[i]) for z in (x.m, y.m, out))
        rc = lib().vec_res2(n, _ptr(xi), int(x.e[i]), _ptr(yi), int(y.e[i]), _ptr(oi),
                            ctypes.byref(a), ctypes.byref(s))
        if rc:
            raise RuntimeError('vec_res2 rc %d' % rc)
        out[i] = oi
        oe[i] = a.value
    return Reg(out, oe)


def vec_res3(x, y0, y1):
    N, n = x.m.shape
    out = np.empty((N, n), dtype=np.int16)
    oe = np.empty(N, dtype=np.int64)
    a, s = ctypes.c_int(), ctypes.c_int()
    for i in range(N):
        xi, y0i, y1i = (np.ascontiguousarray(z[i]) for z in (x.m, y0.m, y1.m))
        oi = np.empty(n, dtype=np.int16)
        rc = lib().vec_res3(n, _ptr(xi), int(x.e[i]), _ptr(y0i), int(y0.e[i]), _ptr(y1i),
                            int(y1.e[i]), _ptr(oi), ctypes.byref(a), ctypes.byref(s))
        if rc:
            raise RuntimeError('vec_res3 rc %d (accumulator overflow: clamp defect)' % rc)
        out[i] = oi
        oe[i] = a.value
    return Reg(out, oe)


# ------------------------------------------------------------------ float stages
def rmsnorm(x, w):
    s = (x * x).sum(axis=-1, keepdims=True)
    return x / np.sqrt(s / x.shape[-1] + RMS_EPS) * w


def l2norm(x):
    d = np.sqrt((x * x).sum(axis=-1, keepdims=True))
    return x / np.maximum(d, RMS_EPS)


def silu(x):
    return x / (1.0 + np.exp(-x))


def sigmoid(x):
    return 1.0 / (1.0 + np.exp(-x))


def softplus(x):
    return np.where(x > 20.0, x, np.log1p(np.exp(np.minimum(x, 20.0))))


# ------------------------------------------------------------------ head maps
def gdn_heads(die, mut=()):
    """(key heads, value heads) of a die, global indices, ascending."""
    kh = list(range(8 * die, 8 * die + 8))
    if 'vh_contig' in mut:
        vh = list(range(24 * die, 24 * die + 24))
    else:
        vh = [h for h in range(LIN_VH) if (h % LIN_KH) in kh]
    return kh, vh


def blocks_of(cols):
    cols = np.asarray(cols)
    assert len(cols) % 32 == 0 and np.all(cols.reshape(-1, 32) == cols.reshape(-1, 32)[:, :1] + np.arange(32))
    return cols.reshape(-1, 32)[:, 0] // 32


def head_rows(heads, hd, base=0):
    return np.concatenate([base + h * hd + np.arange(hd) for h in heads])


# ------------------------------------------------------------------ the model
class Stream:
    """One forward over a set of sequences: mode 'pp' or 'tp' (with mutants)."""

    def __init__(self, W, seqs, mode, mut=()):
        self.W, self.mode, self.mut = W, mode, set(mut)
        self.seqs = seqs                                   # list of token lists
        self.off = np.cumsum([0] + [len(s) for s in seqs])
        self.N = int(self.off[-1])
        self.pos = np.concatenate([np.arange(len(s)) for s in seqs])
        self.stats = {}

    # ---- residual add
    def res_add(self, X, parts):
        if self.mode == 'pp':
            y = parts[0]
            lsb = [m for m in self.mut if m == 'lsb' or (m.startswith('lsb') and m[3:].isdigit())]
            if lsb:
                # ATTRIBUTION CONTROL, not a TP mutant: PP with a seeded dither of
                # {-1, 0, +1} LSB (p 1/4, 1/2, 1/4) on the row-parallel output's
                # mantissas, a perturbation of the same order as P16's extra
                # rounding but unrelated to any split.  If PP-vs-this diverges
                # where PP-vs-TP does, the divergence is the model's sensitivity.
                # 'lsb' is seed 1234 (phase 0); 'lsb<N>' is seed N (TP phase 1's second
                # dither seed, the control's own run-to-run spread, spec section 14 (a)).
                seed = 1234 if lsb[0] == 'lsb' else int(lsb[0][3:])
                self._rng = getattr(self, '_rng', np.random.default_rng(seed))
                d = self._rng.integers(0, 2, y.m.shape) - self._rng.integers(0, 2, y.m.shape)
                y = Reg(np.clip(y.m.astype(np.int64) + d, -32768, 32767), y.e)
            return vec_res2(X, y)
        y0, y1 = parts
        if 'res3_drop1' in self.mut:
            y1 = Reg(np.zeros_like(y1.m), y1.e)
        for b in (12, 10, 8):
            if 'pbits%d' % b in self.mut:
                # RESOLUTION PROBE, not a listed mutant: each partial keeps only
                # b of its 16 mantissa bits (round half up), i.e. a reduction
                # 2^(16-b) coarser than P16.  Measures what the gate can see.
                sh = 16 - b
                y0, y1 = (Reg(np.clip(((z.m.astype(np.int64) + (1 << (sh - 1))) >> sh) << sh,
                                      -32768, 32767), z.e) for z in (y0, y1))
        return vec_res3(X, y0, y1)

    # ---- the conv + delta rule for a set of channels / heads, per sequence
    def gdn_core(self, il, qv, kv, vv, zv, bv, av, kh, vh):
        """qv,kv: [N, len(kh)*128]; vv,zv: [N, len(vh)*128]; bv,av: [N, len(vh)].
        kh, vh: global head lists.  Returns y [N, len(vh)*128] (pre-pack)."""
        W = self.W
        cw = W.f32['blk.%d.ssm_conv1d.weight' % il].reshape(CONV_DIM, KCONV)
        ch = np.concatenate([head_rows(kh, LIN_HD), KEY_DIM + head_rows(kh, LIN_HD),
                             2 * KEY_DIM + head_rows(vh, LIN_HD)])
        w = cw[ch]                                           # [C, 4]
        mixed = np.concatenate([qv, kv, vv], axis=1)
        conv = np.empty_like(mixed)
        for s in range(len(self.seqs)):
            a, b = self.off[s], self.off[s + 1]
            mp = np.concatenate([np.zeros((KCONV - 1, mixed.shape[1])), mixed[a:b]])
            acc = np.zeros((b - a, mixed.shape[1]))
            for i in range(KCONV):
                acc += mp[i:i + (b - a)] * w[:, i]
            conv[a:b] = silu(acc)
        nk = len(kh) * LIN_HD
        qc = l2norm(conv[:, :nk].reshape(-1, len(kh), LIN_HD))
        kc = l2norm(conv[:, nk:2 * nk].reshape(-1, len(kh), LIN_HD))
        vc = conv[:, 2 * nk:].reshape(-1, len(vh), LIN_HD)
        ssm_a = W.f32['blk.%d.ssm_a' % il][vh]
        dt_b = W.f32['blk.%d.ssm_dt.bias' % il][vh]
        beta = sigmoid(bv)
        gdec = softplus(av + dt_b) * ssm_a
        # value head h (global) reads key head h % 16, located in kh
        kpos = {g: i for i, g in enumerate(kh)}
        if 'vh_contig' in self.mut:
            # the contiguous (HF-order) assumption: local value head i reads key i // 3
            kmap = np.array([i // (len(vh) // len(kh)) for i in range(len(vh))])
        else:
            kmap = np.array([kpos[h % LIN_KH] for h in vh])
        out = np.empty((self.N, len(vh), LIN_HD))
        qscale = 1.0 / math.sqrt(LIN_HD)
        for s in range(len(self.seqs)):
            S = np.zeros((len(vh), LIN_HD, LIN_HD))
            for t in range(self.off[s], self.off[s + 1]):
                K = kc[t][kmap]; Q = qc[t][kmap]
                S *= np.exp(gdec[t])[:, None, None]
                sk = np.einsum('hij,hi->hj', S, K)
                delta = (vc[t] - sk) * beta[t][:, None]
                S += K[:, :, None] * delta[:, None, :]
                out[t] = np.einsum('hij,hi->hj', S, Q) * qscale
        sn = W.f32['blk.%d.ssm_norm.weight' % il]
        y = rmsnorm(out, sn) * silu(zv.reshape(-1, len(vh), LIN_HD))
        return y.reshape(self.N, -1)

    def layer_gdn(self, il, X):
        W, mut = self.W, self.mut
        qkv = 'blk.%d.attn_qkv.weight' % il
        m = W.t(qkv)
        q0, nq, _ = m.seg['q']; k0, nk, _ = m.seg['k']; v0, nv, _ = m.seg['v']
        xn = reg_put(rmsnorm(X.v, W.f32['blk.%d.attn_norm.weight' % il]))
        dies = [None] if self.mode == 'pp' else range(NDIE)
        parts = []
        for d in dies:
            if d is None:
                kh, vh = list(range(LIN_KH)), list(range(LIN_VH))
            else:
                kh, vh = gdn_heads(d, mut)
            Q = a_job(W, qkv, xn, q0 + head_rows(kh, LIN_HD), stats=self.stats)
            K = a_job(W, qkv, xn, k0 + head_rows(kh, LIN_HD), stats=self.stats)
            V = a_job(W, qkv, xn, v0 + head_rows(vh, LIN_HD), stats=self.stats)
            Z = a_job(W, 'blk.%d.attn_gate.weight' % il, xn, head_rows(vh, LIN_HD), stats=self.stats)
            B = a_job(W, 'blk.%d.ssm_beta.weight' % il, xn, np.array(vh), stats=self.stats)
            A = a_job(W, 'blk.%d.ssm_alpha.weight' % il, xn, np.array(vh), stats=self.stats)
            y = self.gdn_core(il, Q.v, K.v, V.v, Z.v, B.v, A.v, kh, vh)
            RY = reg_put(y)
            cols_heads = vh
            if d is not None and 'out_wrong' in mut:
                cols_heads = gdn_heads(1 - d, mut)[1]
            cblk = blocks_of(head_rows(cols_heads, LIN_HD))
            parts.append(a_job(W, 'blk.%d.ssm_out.weight' % il, RY, None, cblk, stats=self.stats))
        X = self.res_add(X, parts)
        return self.ffn(il, X)

    def layer_attn(self, il, X):
        W, mut = self.W, self.mut
        xn = reg_put(rmsnorm(X.v, W.f32['blk.%d.attn_norm.weight' % il]))
        qn = W.f32['blk.%d.attn_q_norm.weight' % il]
        kn = W.f32['blk.%d.attn_k_norm.weight' % il]
        dies = [None] if self.mode == 'pp' else range(NDIE)
        parts = []
        inv = ROPE_BASE ** (-2.0 * np.arange(N_ROT // 2) / N_ROT)
        th = self.pos[:, None] * inv[None, :]
        cs, sn = np.cos(th), np.sin(th)
        for d in dies:
            qh = list(range(ATT_QH)) if d is None else list(range(12 * d, 12 * d + 12))
            kvh = list(range(ATT_KVH)) if d is None else [2 * d, 2 * d + 1]
            kv_used = list(kvh)
            if d is not None and 'kv_swap' in mut:
                kv_used = kv_used[::-1]
            QG = a_job(W, 'blk.%d.attn_q.weight' % il, xn, head_rows(qh, 2 * ATT_HD), stats=self.stats)
            KI = a_job(W, 'blk.%d.attn_k.weight' % il, xn, head_rows(kv_used, ATT_HD), stats=self.stats)
            VI = a_job(W, 'blk.%d.attn_v.weight' % il, xn, head_rows(kv_used, ATT_HD), stats=self.stats)
            qg = QG.v.reshape(self.N, len(qh), 2 * ATT_HD)
            q = rmsnorm(qg[:, :, :ATT_HD], qn)
            g = qg[:, :, ATT_HD:]
            k = rmsnorm(KI.v.reshape(self.N, len(kvh), ATT_HD), kn)
            v = VI.v.reshape(self.N, len(kvh), ATT_HD)

            def rope(z):
                z = z.copy()
                a, b = z[..., :N_ROT // 2].copy(), z[..., N_ROT // 2:N_ROT].copy()
                c, s_ = cs[:, None, :], sn[:, None, :]
                z[..., :N_ROT // 2] = a * c - b * s_
                z[..., N_ROT // 2:N_ROT] = a * s_ + b * c
                return z
            q, k = rope(q), rope(k)
            t = np.empty((self.N, len(qh), ATT_HD))
            scale = 1.0 / math.sqrt(ATT_HD)
            for s in range(len(self.seqs)):
                a_, b_ = self.off[s], self.off[s + 1]
                L = b_ - a_
                mask = np.triu(np.ones((L, L), dtype=bool), 1)
                for j, h in enumerate(qh):
                    kvi = kvh.index(h // (ATT_QH // ATT_KVH))
                    sc = (q[a_:b_, j] @ k[a_:b_, kvi].T) * scale
                    sc[mask] = -np.inf
                    sc -= sc.max(axis=1, keepdims=True)
                    p = np.exp(sc)
                    t[a_:b_, j] = (p @ v[a_:b_, kvi]) / p.sum(axis=1, keepdims=True)
            t = t * sigmoid(g)
            RY = reg_put(t.reshape(self.N, -1))
            cblk = blocks_of(head_rows(qh, ATT_HD))
            parts.append(a_job(W, 'blk.%d.attn_output.weight' % il, RY, None, cblk, stats=self.stats))
        X = self.res_add(X, parts)
        return self.ffn(il, X)

    def ffn(self, il, X):
        W = self.W
        xn = reg_put(rmsnorm(X.v, W.f32['blk.%d.post_attention_norm.weight' % il]))
        dies = [None] if self.mode == 'pp' else range(NDIE)
        parts = []
        for d in dies:
            rows = np.arange(FFN) if d is None else np.arange(8704 * d, 8704 * d + 8704)
            G = a_job(W, 'blk.%d.ffn_gate.weight' % il, xn, rows, stats=self.stats)
            U = a_job(W, 'blk.%d.ffn_up.weight' % il, xn, rows, stats=self.stats)
            H = reg_put(silu(G.v) * U.v)
            parts.append(a_job(W, 'blk.%d.ffn_down.weight' % il, H, None, blocks_of(rows),
                               stats=self.stats))
        return self.res_add(X, parts)

    def layer(self, il, X):
        return self.layer_attn(il, X) if is_attn(il) else self.layer_gdn(il, X)

    # ---- token ends
    def logits_raw(self, X, chunk=128):
        """Raw s32 logits and their exponent per position (LM head, one A job
        per position chunk; rows independent, so identical to 15 windows)."""
        W = self.W
        xo = reg_put(rmsnorm(X.v, W.f32['output_norm.weight']))
        m = W.t('output.weight')
        rows = np.arange(VOCAB)
        for a in range(0, self.N, chunk):
            Y, _ = m.raw(rows, np.arange(HIDDEN // 32), xo.m[a:a + chunk])
            yield a, Y, m.w_exp + xo.e[a:a + chunk] - m.out_shift


def argmax_first(v):
    return int(np.argmax(v))          # numpy returns the FIRST maximum


def tp_argmax(v, tie_rev=False):
    """Die-local first-max over each half, then the 8-byte exchange: larger value
    wins, a tie goes to the lower index (die 0's) -- or, mutant, the higher."""
    h = VOCAB // 2
    i0 = argmax_first(v[:h]); i1 = h + argmax_first(v[h:])
    if v[i0] > v[i1]:
        return i0
    if v[i1] > v[i0]:
        return i1
    return i1 if tie_rev else i0
