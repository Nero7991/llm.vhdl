#!/usr/bin/env python3
"""ref/tp27b/tp1_interp.py -- execute a TP phase 1 PROGRAM (tools/gen_layer_program.py
--tp-emu step list) with the phase 0 reference's primitives, and compare it with the
reference's own TP stream after every block (plan docs/superpowers/plans/2026-12-03-jc-tp-
phase1.md Task 7).

WHAT IS UNDER TEST: the program (which tensor, which region, which ordinal, which slot, which
flags, in which order) and the packed half tensors it names.  WHAT IT IS COMPARED WITH:
model.Stream(..., 'tp').layer(), which computes the TP split from the PP tensors with the
reference's head maps (phase 0).  Both sides use the same arithmetic (tp_mv, pack_job,
reg_put, gdn_core, vec_res3), so a correct program over a correct pack is BIT-IDENTICAL to
the reference, and any wiring error (an ordinal naming the other half's heads, a slot that
does not meet, a partial into the wrong place, a tensor of the other half, a two-operand add)
changes numbers or is refused.

Execution model (the card's, at the level the program can express):
  regions     a region holds segments {dst_off: Reg}; produced -> VALID, consumed by a step
              whose rel bit is set -> FREE; consuming a FREE region is refused (ERR_LOCK).
  A job       half tensor via tp_mv on the job's LOGICAL row window (mapped through the half
              file's segments), BFP-packed over the job's rows (pack_job).  FLG_TP with
              dst = R_NONE needs FLG_TO_E and fills RX slot ordinal&1 (refused if the slot is
              VALID); FLG_TP with dst = R_ER also records the TX tap; FLG_TP elsewhere refused.
  B job       ordinal o -> GDN ordinal o // 2, half o % 2 (ORDMAP, a parameter: phase 3 maps
              o -> (o, die)); gdn_core on that half's heads (model.gdn_heads).
  C job       ordinal o -> attention ordinal o // 2, half o % 2; model.layer_attn's arithmetic.
  VEC_RES     FLG_TP: vec_res3(X, ER, RX[ordinal&1]), the slot then FREE; refused if empty.

    python3 ref/tp27b/tp1_interp.py --tpset DIR --seq FILE --blocks LO:HI [--maxlen N]
            [--mutate NAME]
Prints TP1_INTERP BLOCK lines and TP1_INTERP_PASS / FAIL (or TP1_INTERP_MUTANT name
KILLED|SURVIVED with --mutate).
"""
import argparse, json, math, os, sys, time
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(REPO, "tools"))
import model as M                                      # noqa: E402
import gen_layer_program as G                          # noqa: E402

PROG_MUTANTS = ("swap_ord", "slot_mismatch", "h1_to_er", "res_no_tp", "wrong_half_tensor",
                "b_before_alpha", "c_swap_ord", "c_same_ord", "b_same_ord")


class InterpError(Exception):
    pass


def ordmap_emu(o):
    return o // 2, o % 2


def mutate_program(steps, name):
    """Program mutants, applied to the generator's step list (then rel is recomputed, as the
    generator would).  Each is a plausible generator slip."""
    st = [s for s in steps]
    if name == "swap_ord":            # the two halves' B ordinals exchanged
        for s in st:
            if s.opcode == G.OP_B_JOB:
                s.ordinal ^= 1
    elif name == "c_swap_ord":
        for s in st:
            if s.opcode == G.OP_C_JOB:
                s.ordinal ^= 1
    elif name == "c_same_ord":        # both halves' C calls on ONE KV arena (2a)
        for s in st:
            if s.opcode == G.OP_C_JOB:
                s.ordinal &= ~1
    elif name == "b_same_ord":        # both halves' B calls on ONE state arena (2g)
        for s in st:
            if s.opcode == G.OP_B_JOB:
                s.ordinal &= ~1
    elif name == "slot_mismatch":     # the RX job and VEC_RES3 disagree on the slot
        for s in st:
            if s.opcode == G.OP_A_JOB and (s.flags & G.FLG_TP) and s.dst == G.R_NONE:
                s.ordinal ^= 1
                break
    elif name == "h1_to_er":          # half 1's partial into R_ER instead of RX
        for s in st:
            if s.opcode == G.OP_A_JOB and (s.flags & G.FLG_TP) and s.dst == G.R_NONE:
                s.dst = G.R_ER
                s.flags = G.FLG_TP
                break
    elif name == "res_no_tp":         # VEC_RES3 emitted as a two-operand add
        for s in st:
            if s.opcode == G.OP_VEC_RES and (s.flags & G.FLG_TP):
                s.flags &= ~G.FLG_TP
                break
    elif name == "wrong_half_tensor": # half 1's ffn_down names half 0's tensor
        for s in st:
            if s.tensor and s.tensor.endswith("ffn_down.h1.weight"):
                s.tensor = s.tensor.replace(".h1.", ".h0.")
                break
    elif name == "b_before_alpha":    # B issued before its alpha input exists
        for i, s in enumerate(st):
            if s.opcode == G.OP_B_JOB:
                st[i - 1], st[i] = st[i], st[i - 1]
                break
    for i, s in enumerate(st):
        s.idx = i
    G.build_rel(st)
    return st


class Interp(object):
    def __init__(self, W, tpset, stream, ordmap=ordmap_emu):
        self.W, self.stream, self.ordmap = W, stream, ordmap
        idx = json.load(open(os.path.join(tpset, "tp_halves.json")))
        self.recs = {r["name"]: r for r in idx["files"]}
        self.tpset = tpset
        self.reg = {}            # region -> {off: Reg}
        self.valid = set()
        self.rx = {}             # slot -> Reg
        self.tx = []             # (slot, Reg) the TX tap saw
        self.gdn_blocks = [b for b in range(M.N_LAYER) if not M.is_attn(b)]
        self._mv = {}
        # ARENA OWNERSHIP.  B's state and C's KV cache persist across tokens in the arena the
        # ordinal names, which this teacher-forced batch does not model; so the contract is
        # checked instead: every (kind, ordinal) is used by exactly one (block, half), and the
        # half an ordinal implies is the half of the A jobs that fed the call (their tensors'
        # .hN. names).  An ordinal shared by two halves (one arena, two owners) is refused.
        self.owner = {}
        self.cur_half = None

    def own(self, st, kind, blk, h):
        key = (kind, st.ordinal)
        who = (blk, h)
        if self.owner.setdefault(key, who) != who:
            raise InterpError("step %d: %s ordinal %d is used by (block, half) %r and %r: two "
                              "owners of one persistent arena" % (st.idx, kind, st.ordinal,
                                                                  self.owner[key], who))
        if self.cur_half is not None and h != self.cur_half:
            raise InterpError("step %d: %s ordinal %d implies half %d, its inputs came from "
                              "half %d's tensors" % (st.idx, kind, st.ordinal, h, self.cur_half))

    def mv(self, name):
        if name not in self._mv:
            r = self.recs.get(name)
            if r is None:
                raise InterpError("tensor %s is not in the TP set" % name)
            self._mv[name] = (M.MV(os.path.join(self.tpset, r["file"])), r)
        return self._mv[name]

    def drop_block(self, b):
        for n in [n for n in self._mv if n.startswith("blk.%d." % b)]:
            self._mv.pop(n)[0].drop()

    def get(self, r):
        if r not in self.valid:
            raise InterpError("consumed region %s that is not VALID (ERR_LOCK)" % G.rname(r))
        segs = self.reg[r]
        if len(segs) == 1:
            return next(iter(segs.values()))
        return segs

    def put(self, r, off, reg):
        if r not in self.valid or off == 0:
            self.reg[r] = {}
        self.reg[r][off] = reg
        self.valid.add(r)

    def release(self, st):
        for r in range(G.NREGION):
            if st.rel & (1 << r):
                self.valid.discard(r)

    # ---- one step
    def step(self, st, X):
        op = st.opcode
        if op == G.OP_VEC_NORM:
            xr = self.get(G.R_X)
            row = st.const_base
            if row == 2 * M.N_LAYER:
                w = self.W.f32["output_norm.weight"]
            elif row % 2 == 0:
                w = self.W.f32["blk.%d.attn_norm.weight" % (row // 2)]
            else:
                w = self.W.f32["blk.%d.post_attention_norm.weight" % (row // 2)]
            self.release(st)
            self.put(G.R_XN, 0, M.reg_put(M.rmsnorm(xr.v, w)))
        elif op == G.OP_A_JOB:
            if st.flags & G.FLG_TO_SMP:
                return
            x = self.get(st.src)
            mv, rec = self.mv(st.tensor)
            if ".h0." in st.tensor:
                self.cur_half = 0
            elif ".h1." in st.tensor:
                self.cur_half = 1
            rows = np.arange(st.n_rows) + st.row_start
            if rec.get("segments"):
                hit = [s for s in rec["segments"]
                       if s["logical_row"] == st.row_start and s["n_rows"] == st.n_rows]
                if len(hit) != 1:
                    raise InterpError("step %d: no segment of %s at logical row %d"
                                      % (st.idx, st.tensor, st.row_start))
                rows = np.arange(st.n_rows) + hit[0]["row_start"]
            if x.m.shape[1] != mv.K or st.n_cols != mv.K:
                raise InterpError("step %d: %s has K %d, x has %d columns, n_cols %d"
                                  % (st.idx, st.tensor, mv.K, x.m.shape[1], st.n_cols))
            Y, _ = mv.raw(rows.astype(np.int32), np.arange(mv.K // 32, dtype=np.int32), x.m)
            y = M.pack_job(Y, x.e, mv)
            self.release(st)
            if st.flags & G.FLG_TP:
                slot = st.ordinal & 1
                if st.dst == G.R_NONE:
                    if not (st.flags & G.FLG_TO_E):
                        raise InterpError("step %d: FLG_TP no-region job without FLG_TO_E" % st.idx)
                    if slot in self.rx:
                        raise InterpError("step %d: RX slot %d written while VALID" % (st.idx, slot))
                    self.rx[slot] = y
                    return
                if st.dst != G.R_ER:
                    raise InterpError("step %d: FLG_TP on an A job to %s" % (st.idx, G.rname(st.dst)))
                self.tx.append((slot, y))
            if st.dst == G.R_NONE:
                return
            self.put(st.dst, st.dst_off, y)
        elif op == G.OP_B_JOB:
            q = self.get(G.R_QKV)
            if not isinstance(q, dict) or len(q) != 3:
                raise InterpError("step %d: R_QKV holds %s segments, B needs q|k|v"
                                  % (st.idx, len(q) if isinstance(q, dict) else 1))
            z, bb, aa = self.get(G.R_Z), self.get(G.R_BETA), self.get(G.R_ALPHA)
            g, h = self.ordmap(st.ordinal)
            il = self.gdn_blocks[g]
            if il != st.blk:
                raise InterpError("step %d: B ordinal %d names block %d, the step is block %d"
                                  % (st.idx, st.ordinal, il, st.blk))
            self.own(st, "B", il, h)
            kh, vh = M.gdn_heads(h)
            offs = sorted(q)
            Q, K, V = (q[o] for o in offs)
            y = self.stream.gdn_core(il, Q.v, K.v, V.v, z.v, bb.v, aa.v, kh, vh)
            self.release(st)
            self.put(G.R_Y, 0, M.reg_put(y))
        elif op == G.OP_C_JOB:
            QG, KI, VI = self.get(G.R_QG), self.get(G.R_KIN), self.get(G.R_VIN)
            a, h = self.ordmap(st.ordinal)
            il = 4 * a + 3
            if il != st.blk:
                raise InterpError("step %d: C ordinal %d names block %d, the step is block %d"
                                  % (st.idx, st.ordinal, il, st.blk))
            self.own(st, "C", il, h)
            t = self.attention(il, h, QG, KI, VI)
            self.release(st)
            self.put(G.R_Y, 0, M.reg_put(t))
        elif op == G.OP_VEC_SWG:
            gg, uu = self.get(G.R_G), self.get(G.R_U)
            self.release(st)
            self.put(G.R_H, 0, M.reg_put(M.silu(gg.v) * uu.v))
        elif op == G.OP_VEC_RES:
            xr, er = self.get(G.R_X), self.get(G.R_ER)
            if st.flags & G.FLG_TP:
                slot = st.ordinal & 1
                if slot not in self.rx:
                    raise InterpError("step %d: VEC_RES3 on an empty RX slot %d (the exchange "
                                      "never arrives: a hang on the card)" % (st.idx, slot))
                out = M.vec_res3(xr, er, self.rx.pop(slot))
            else:
                out = M.vec_res2(xr, er)
            self.release(st)
            self.put(G.R_X, 0, out)
        elif op == G.OP_END_TOKEN:
            pass
        else:
            raise InterpError("step %d: opcode %d" % (st.idx, op))

    def attention(self, il, h, QG, KI, VI):
        """model.Stream.layer_attn's per-die arithmetic, for half h (qh, kvh global)."""
        s = self.stream
        W = self.W
        qn = W.f32["blk.%d.attn_q_norm.weight" % il]
        kn = W.f32["blk.%d.attn_k_norm.weight" % il]
        qh = list(range(12 * h, 12 * h + 12))
        kvh = [2 * h, 2 * h + 1]
        inv = M.ROPE_BASE ** (-2.0 * np.arange(M.N_ROT // 2) / M.N_ROT)
        th = s.pos[:, None] * inv[None, :]
        cs, sn = np.cos(th), np.sin(th)
        qg = QG.v.reshape(s.N, len(qh), 2 * M.ATT_HD)
        q = M.rmsnorm(qg[:, :, :M.ATT_HD], qn)
        g = qg[:, :, M.ATT_HD:]
        k = M.rmsnorm(KI.v.reshape(s.N, len(kvh), M.ATT_HD), kn)
        v = VI.v.reshape(s.N, len(kvh), M.ATT_HD)

        def rope(z):
            z = z.copy()
            a_, b_ = z[..., :M.N_ROT // 2].copy(), z[..., M.N_ROT // 2:M.N_ROT].copy()
            c, s_ = cs[:, None, :], sn[:, None, :]
            z[..., :M.N_ROT // 2] = a_ * c - b_ * s_
            z[..., M.N_ROT // 2:M.N_ROT] = a_ * s_ + b_ * c
            return z
        q, k = rope(q), rope(k)
        t = np.empty((s.N, len(qh), M.ATT_HD))
        scale = 1.0 / math.sqrt(M.ATT_HD)
        for sq in range(len(s.seqs)):
            a0, b0 = s.off[sq], s.off[sq + 1]
            L = b0 - a0
            mask = np.triu(np.ones((L, L), dtype=bool), 1)
            for j, hq in enumerate(qh):
                kvi = kvh.index(hq // (M.ATT_QH // M.ATT_KVH))
                sc = (q[a0:b0, j] @ k[a0:b0, kvi].T) * scale
                sc[mask] = -np.inf
                sc -= sc.max(axis=1, keepdims=True)
                p = np.exp(sc)
                t[a0:b0, j] = (p @ v[a0:b0, kvi]) / p.sum(axis=1, keepdims=True)
        t = t * M.sigmoid(g)
        return t.reshape(s.N, -1)


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--tpset", required=True)
    ap.add_argument("--seq", required=True)
    ap.add_argument("--maxlen", type=int, default=6)
    ap.add_argument("--blocks", default="0:7")
    ap.add_argument("--mutate", default=None, choices=PROG_MUTANTS)
    ap.add_argument("--slots", default="0,1")
    a = ap.parse_args(argv)
    lo, hi = (int(v) for v in a.blocks.split(":"))
    toks = [int(x) for x in open(a.seq).read().split()][:a.maxlen]
    W = M.Weights()
    ref = M.Stream(W, [toks], "tp")
    tps = M.Stream(W, [toks], "tp")
    slots = tuple(int(v) for v in a.slots.split(","))
    steps = G.build_plan(G.QWEN38_27B_TP2, blocks=(lo, hi), lmhead=False, tp_emu=True,
                         tp_slots=slots)
    if a.mutate:
        steps = mutate_program(steps, a.mutate)
    # the residual entering block lo: the reference TP stream from the embedding
    X = M.reg_put(W.embed(toks))
    t0 = time.time()
    for il in range(lo):
        X = ref.layer(il, X)
        for nm in [n for n in W._open if n.startswith("blk.%d." % il)]:
            W.release(nm)
    if lo:
        print("TP1_INTERP warm-up through block %d in %.0f s" % (lo - 1, time.time() - t0), flush=True)
    I = Interp(W, a.tpset, tps)
    I.put(G.R_X, 0, X)
    Xref = X
    nbad = 0
    killed = None
    by_blk = {}
    for st in steps:
        by_blk.setdefault(st.blk, []).append(st)
    for b in range(lo, hi + 1):
        tb = time.time()
        try:
            for st in by_blk.get(b, []):
                I.step(st, None)
        except InterpError as e:
            killed = "refused at block %d: %s" % (b, e)
            print("TP1_INTERP BLOCK %2d REFUSED %s" % (b, e), flush=True)
            nbad += 1
            break
        Xref = ref.layer(b, Xref)
        Xi = I.get(G.R_X)
        same = np.array_equal(Xi.m, Xref.m) and np.array_equal(Xi.e, Xref.e)
        dm = int((Xi.m != Xref.m).sum())
        rr = float(np.max(np.abs(Xi.v - Xref.v)) / max(np.max(np.abs(Xref.v)), 1e-30))
        # TX tap: every exchange's tap must equal the Y0 that went into R_ER
        txs = len(I.tx)
        I.tx = []
        print("TP1_INTERP BLOCK %2d %s %s  mantissas differing %d, max rel %.2e, tx taps %d, "
              "rx left %d, %.1f s" % (b, "attn" if M.is_attn(b) else "gdn ",
                                       "EXACT" if same else "DIFFER", dm, rr, txs,
                                       len(I.rx), time.time() - tb), flush=True)
        if not same:
            nbad += 1
            killed = killed or "block %d differs" % b
        if txs != 2 or I.rx:
            nbad += 1
            killed = killed or "block %d: %d tx taps, %d rx slots left" % (b, txs, len(I.rx))
        for nm in [n for n in W._open if n.startswith("blk.%d." % b)]:
            W.release(nm)
        I.drop_block(b)
    if a.mutate:
        print("TP1_INTERP_MUTANT %s %s (%s)" % (a.mutate, "KILLED" if nbad else "SURVIVED",
                                               killed or "no difference"))
        return 0
    print("TP1_INTERP_%s blocks %d..%d, %d positions, %d blocks wrong"
          % ("PASS" if nbad == 0 else "FAIL", lo, hi, len(toks), nbad))
    return 0 if nbad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
