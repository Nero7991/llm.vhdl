#!/usr/bin/env python3
"""ref/tp27b/tp3_interp.py -- execute the two TP phase 3 die PROGRAMS (tools/gen_layer_program.py
build_plan tp_die=0 and tp_die=1) TOGETHER, with the phase 0 reference's primitives, and compare
(plan docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 1):
  (a) each die's residual after every block with the reference TP stream (model.Stream 'tp'),
  (b) the same with ref/tp27b/tp1_interp.py's Interp running phase 1's program (tp_emu) over the
      same half tensors, and the two dies' residuals with each other,
all bit for bit; and with --lmhead, the argmax exchange: each die's local first-max over its LM
windows, merged by gen_layer_program.tp3_argmax_merge, equal on both dies and equal to the
first-max over the whole lm_head row (model.argmax_first) at every position.

THE PAIR EXECUTION MODEL (phase 3's, at the level the program can express):
  die d       tp1_interp.Interp with ordmap o -> (o, d): B / C ordinal g is die d's own half's
              arena (no doubling); the half implied must be the half of the A jobs that fed it.
  TX          an A job with FLG_TP and dst R_ER: its partial is message k (recorded with its
              ordinal).  FLG_TP with dst R_NONE (phase 1's RX job) is REFUSED: in phase 3 the RX
              slot is filled by the link only.
  exchange k  both dies reach a VEC_RES (FLG_TP); each must hold exactly one unsent TX whose
              ordinal equals its VEC_RES3's; the two dies' ordinals must be equal and equal the
              exchange counter (2*lo at the first block, +1 per exchange, reset per token: the
              tp_link check, addendum 2.2).  Then die d's RX slot (ordinal & 1) := the PEER's TX,
              and die d adds VEC_RES3(X, own partial, peer partial).  On die 1 that is
              (X, y1, y0) where phase 1 added (X, y0, y1): the C reference's operand symmetry is
              what (a) and (b) then test (the RTL's is Task 5's).
  END_TOKEN   with FLG_TP: the argmax hold (exchange 2*blocks, a register pair).  A die whose
              program has LM windows and whose END_TOKEN lacks FLG_TP is REFUSED (a token end
              without the peer's argmax).
  parity      a structural pass over NTOK consecutive tokens of both programs: data exchange j
              (counted continuously across tokens, the argmax not counted) must use slot j mod 2,
              so that at most messages k and k+1 are ever outstanding (spec 5.3's two buffers).

    python3 ref/tp27b/tp3_interp.py --tpset DIR [--tpset DIR2] --seq FILE --blocks LO:HI
            [--maxlen N] [--lmhead] [--mutate NAME] [--no-ordinal-check] [--no-parity-check]
Prints TP3_INTERP BLOCK lines and TP3_INTERP_PASS / FAIL (or TP3_INTERP_MUTANT name
KILLED|SURVIVED with --mutate).
"""
import argparse, json, os, sys, time
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(REPO, "tools"))
import gen_layer_program as G                          # noqa: E402

PROG_MUTANTS = ("halves_swapped", "ord_off_by_block", "odd_xchg", "no_hold", "rx_job",
                "tie_rev")
InterpError = None   # bound to tp1_interp.InterpError on import of the model (see _lazy)


def _lazy():
    """model.py loads the C library at first use; the structural parts of this file (programs,
    mutants, parity, merge) import without it so tools/test_tp_program.py can run them."""
    import model as M                                  # noqa: E402
    import tp1_interp as T1                            # noqa: E402
    global InterpError
    InterpError = T1.InterpError
    return M, T1


class Refused(Exception):
    pass


def programs(blocks, lmhead, shape=None, lm_windows=None):
    s = shape or G.QWEN38_27B_TP2
    lmw = lm_windows or G.lmhead_windows(s)
    return [G.build_plan(s, lm_windows=lmw, blocks=blocks, lmhead=lmhead, tp_die=d)
            for d in (0, 1)]


def mutate_programs(progs, name):
    """Program mutants on the pair (rel recomputed, as the generator would)."""
    p0, p1 = ([s for s in p] for p in progs)
    if name == "halves_swapped":            # die 0 runs die 1's program and the reverse
        p0, p1 = p1, p0
    elif name == "ord_off_by_block":        # 2*(blk+1) + slot on every FLG_TP step, both dies
        for p in (p0, p1):
            for s in p:
                if s.flags & G.FLG_TP and s.opcode in (G.OP_A_JOB, G.OP_VEC_RES):
                    s.ordinal += 2
    elif name == "odd_xchg":                # one extra data exchange per token (both dies),
        for p in (p0, p1):                  # stamped at the next block's mixer ordinal
            i = max(j for j, s in enumerate(p) if s.opcode == G.OP_VEC_RES)
            last_tx = max(j for j, s in enumerate(p[:i]) if s.opcode == G.OP_A_JOB
                          and s.flags & G.FLG_TP)
            b = p[i].blk
            tx = G.Step(**{k: getattr(p[last_tx], k) for k in G.Step.__slots__})
            rs = G.Step(**{k: getattr(p[i], k) for k in G.Step.__slots__})
            tx.ordinal = rs.ordinal = 2 * (b + 1)
            tx.blk = rs.blk = b + 1           # in the token's tail, after the last block
            k = next((j for j, s in enumerate(p) if s.blk > b), len(p))
            p[k:k] = [tx, rs]
    elif name == "no_hold":                 # END_TOKEN without the argmax hold
        for p in (p0, p1):
            for s in p:
                if s.opcode == G.OP_END_TOKEN:
                    s.flags &= ~G.FLG_TP
    elif name == "rx_job":                  # phase 1's RX job left in (die 1's first exchange)
        i = next(j for j, s in enumerate(p1) if s.opcode == G.OP_VEC_RES)
        tx = next(s for s in reversed(p1[:i]) if s.opcode == G.OP_A_JOB and s.flags & G.FLG_TP)
        rx = G.Step(**{k: getattr(tx, k) for k in G.Step.__slots__})
        rx.dst, rx.flags = G.R_NONE, G.FLG_TO_E | G.FLG_TP
        p1.insert(i, rx)
    elif name == "tie_rev":
        pass                                # a merge-rule mutant: see merge()
    else:
        raise ValueError(name)
    for p in (p0, p1):
        for i, s in enumerate(p):
            s.idx = i
        G.build_rel(p)
    return [p0, p1]


def merge(own, peer, tie_rev=False):
    """(val, idx) pairs; the reference rule, or the mutant (a tie to the HIGHER index)."""
    if tie_rev:
        if peer[0] > own[0] or (peer[0] == own[0] and peer[1] > own[1]):
            return peer
        return own
    return G.tp3_argmax_merge(own[0], own[1], peer[0], peer[1])


def parity_check(progs, ntok=2, lo=0):
    """Data exchange j, counted over `ntok` back-to-back tokens, uses slot j mod 2 on both dies,
    and the dies agree on every exchange's ordinal.  Returns the number of data exchanges per
    token; raises Refused."""
    seqs = []
    for p in progs:
        seqs.append([s.ordinal for s in p if s.opcode == G.OP_VEC_RES and s.flags & G.FLG_TP])
    if seqs[0] != seqs[1]:
        raise Refused("parity: the dies' exchange ordinals differ (%d vs %d exchanges)"
                      % (len(seqs[0]), len(seqs[1])))
    j = 0
    for t in range(ntok):
        for o in seqs[0]:
            if (o & 1) != (j & 1):
                raise Refused("parity: token %d, data exchange %d (global %d) on slot %d, "
                              "expected %d: three messages would share two buffers"
                              % (t, j - t * len(seqs[0]), j, o & 1, j & 1))
            j += 1
    return len(seqs[0])


class Pair(object):
    def __init__(self, W, tpsets, toks, check_ord=True, tie_rev=False, lmhead=False,
                 images=None):
        M, T1 = _lazy()
        self.M, self.T1 = M, T1
        recs = {}
        for d in tpsets:
            for r in json.load(open(os.path.join(d, "tp_halves.json")))["files"]:
                r = dict(r)
                r["file"] = os.path.join(d, r["file"])
                recs.setdefault(r["name"], r)
        self.dies = []
        for die in (0, 1):
            I = T1.Interp.__new__(T1.Interp)
            T1.Interp.__init__(I, W, tpsets[0], M.Stream(W, [toks], "tp"),
                               ordmap=(lambda o, die=die: (o, die)))
            I.recs = recs           # absolute file paths: os.path.join(tpset, abs) == abs
            I.die = die
            self.dies.append(I)
        # --tp3-image (Task 2, 2026-12-05): each die reads ONLY its own phase 3 die image: its
        # half files (tp_halves.json records with tp_half == die) and its lm_head row slice
        # (file row = global row - tp3_row_base)
        self.lm = None
        if images:
            self.lm = []
            for die, d in enumerate(images):
                idx = json.load(open(os.path.join(d, "tp_halves.json")))
                if idx.get("die") != die:
                    raise SystemExit("tp3_interp: %s is not die %d's phase 3 image" % (d, die))
                own = {}
                lm = None
                for r in idx["files"]:
                    r = dict(r)
                    r["file"] = os.path.join(d, r["file"])
                    if r.get("tp_half") is not None:
                        if r["tp_half"] != die:
                            raise SystemExit("tp3_interp: %s holds half %d" % (d, r["tp_half"]))
                        own[r["name"]] = r
                    elif r["name"] == "output.weight":
                        lm = r
                self.dies[die].recs = own
                self.lm.append((M.MV(lm["file"]), int(lm["tp3_row_base"])) if lm else None)
        self.W, self.check_ord, self.tie_rev, self.lmhead = W, check_ord, tie_rev, lmhead
        self.k = None
        self.smp = [None, None]     # (val array per position, global idx array)
        self.argmax = None

    def run_die_step(self, I, st):
        M = self.M
        if st.opcode == G.OP_A_JOB and (st.flags & G.FLG_TP):
            if st.dst != G.R_ER:
                raise Refused("die %d step %d: FLG_TP A job to %s: phase 3 has no RX job (the "
                              "link fills RX)" % (I.die, st.idx, G.rname(st.dst)))
            n0 = len(I.tx)
            I.step(st, None)
            slot, y = I.tx.pop()
            assert len(I.tx) == n0
            I.tx.append((st.ordinal, y))
            return
        if st.opcode == G.OP_A_JOB and (st.flags & G.FLG_TO_SMP):
            xn = I.get(st.src)
            m = self.W.t("output.weight")
            rows = np.arange(st.row_start, st.row_start + st.n_rows)
            if self.lm is not None:
                if self.lm[I.die] is None:
                    raise Refused("die %d: its image holds no lm_head" % I.die)
                m, base = self.lm[I.die]
                rows = rows - base
                if rows[0] < 0 or rows[-1] >= m.M:
                    raise Refused("die %d step %d: lm rows %d..%d are not in its image's slice"
                                  % (I.die, st.idx, st.row_start, st.row_start + st.n_rows - 1))
            Y, _ = m.raw(rows.astype(np.int32), np.arange(m.K // 32, dtype=np.int32), xn.m)
            I.release(st)
            loc = np.argmax(Y, axis=1)                       # first max within the window
            val = Y[np.arange(Y.shape[0]), loc].astype(np.int64)
            gidx = st.row_start + loc
            yexp = m.w_exp + xn.e - m.out_shift
            if self.smp[I.die] is None:
                self.smp[I.die] = (val, gidx, yexp)
            else:
                v0, i0, e0 = self.smp[I.die]
                if not np.array_equal(e0, yexp):
                    raise Refused("die %d: LM windows report different exponents" % I.die)
                take = val > v0                              # strict: the earlier window wins
                self.smp[I.die] = (np.where(take, val, v0), np.where(take, gidx, i0), e0)
            return
        I.step(st, None)

    def exchange(self, b0, b1):
        """Both dies at a VEC_RES3: deliver each die's TX to the peer's RX slot."""
        I0, I1 = self.dies
        for I, b in ((I0, b0), (I1, b1)):
            if len(I.tx) != 1:
                raise Refused("die %d step %d: %d unsent partials at the exchange"
                              % (I.die, b.idx, len(I.tx)))
            if I.tx[0][0] != b.ordinal:
                raise Refused("die %d step %d: TX ordinal %d, VEC_RES3 ordinal %d"
                              % (I.die, b.idx, I.tx[0][0], b.ordinal))
        if b0.ordinal != b1.ordinal:
            raise Refused("exchange: die 0 at ordinal %d, die 1 at %d" % (b0.ordinal, b1.ordinal))
        if self.check_ord and b0.ordinal != self.k:
            raise Refused("exchange %d stamped ordinal %d (tp_link's ordinal check)"
                          % (self.k, b0.ordinal))
        self.k += 1
        (o0, y0), (o1, y1) = I0.tx.pop(), I1.tx.pop()
        for I, y in ((I0, y1), (I1, y0)):
            slot = b0.ordinal & 1
            if slot in I.rx:
                raise Refused("die %d: RX slot %d still VALID when the link lands" % (I.die, slot))
            I.rx[slot] = y

    def end_token(self, e0, e1):
        have = [self.smp[d] is not None for d in (0, 1)]
        for d, e in ((0, e0), (1, e1)):
            if have[d] and not (e.flags & G.FLG_TP):
                raise Refused("die %d: END_TOKEN without FLG_TP: the token ends without the "
                              "peer's argmax" % d)
        if not (have[0] or have[1]):
            return
        if not (have[0] and have[1]):
            raise Refused("only one die has LM windows")
        v0, i0, x0 = self.smp[0]
        v1, i1, x1 = self.smp[1]
        if not np.array_equal(x0, x1):
            raise Refused("the dies' LM exponents differ: XN is not replicated")
        out = []
        for p in range(len(v0)):
            a = merge((v0[p], i0[p]), (v1[p], i1[p]), self.tie_rev)
            b = merge((v1[p], i1[p]), (v0[p], i0[p]), self.tie_rev)
            if a != b:
                raise Refused("position %d: die 0 merges to %r, die 1 to %r" % (p, a, b))
            out.append(int(a[1]))
        self.argmax = out

    def run_block(self, s0, s1):
        """Execute two dies' step lists in lockstep from barrier to barrier."""
        i = j = 0
        while i < len(s0) or j < len(s1):
            while i < len(s0) and not self._barrier(s0[i]):
                self.run_die_step(self.dies[0], s0[i]); i += 1
            while j < len(s1) and not self._barrier(s1[j]):
                self.run_die_step(self.dies[1], s1[j]); j += 1
            if (i < len(s0)) != (j < len(s1)):
                raise Refused("one die reached a barrier the other never does")
            if i == len(s0):
                break
            b0, b1 = s0[i], s1[j]
            if b0.opcode != b1.opcode:
                raise Refused("barrier mismatch: %s vs %s" % (G.OPNAME[b0.opcode],
                                                               G.OPNAME[b1.opcode]))
            if b0.opcode == G.OP_VEC_RES:
                self.exchange(b0, b1)
                self.dies[0].step(b0, None)
                self.dies[1].step(b1, None)
            else:
                self.end_token(b0, b1)
            i += 1; j += 1

    @staticmethod
    def _barrier(st):
        return (st.opcode == G.OP_VEC_RES and st.flags & G.FLG_TP) or st.opcode == G.OP_END_TOKEN


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--tpset", action="append", required=True,
                    help="phase 1 TP die image dir(s) holding the half tensors (tp_halves.json)")
    ap.add_argument("--seq", required=True)
    ap.add_argument("--maxlen", type=int, default=6)
    ap.add_argument("--blocks", default="0:7")
    ap.add_argument("--lmhead", action="store_true",
                    help="after block HI, run the token's tail (output norm, each die's LM "
                         "windows, the argmax exchange) on that residual and compare the merged "
                         "id with the whole row's first max")
    ap.add_argument("--tp3-image", nargs=2, default=None, metavar=("DIE0", "DIE1"),
                    help="run each die from its phase 3 die image (pack_model_fk33.py "
                         "--tp3-die): its own half files and lm_head row slice only")
    ap.add_argument("--mutate", default=None, choices=PROG_MUTANTS)
    ap.add_argument("--no-ordinal-check", action="store_true")
    ap.add_argument("--no-parity-check", action="store_true")
    a = ap.parse_args(argv)
    M, T1 = _lazy()
    lo, hi = (int(v) for v in a.blocks.split(":"))
    progs = programs((lo, hi), lmhead=False)
    if a.lmhead:
        # the tail of the full programs (norm, windows, END_TOKEN), re-keyed to follow block hi
        full = programs(None, lmhead=True)
        for d in (0, 1):
            tail = [s for s in full[d] if s.blk == G.QWEN38_27B_TP2.blocks]
            progs[d] = [s for s in progs[d] if s.opcode != G.OP_END_TOKEN] + tail
            for i, s in enumerate(progs[d]):
                s.idx = i
            G.build_rel(progs[d])
    if a.mutate:
        progs = mutate_programs(progs, a.mutate)
    toks = [int(x) for x in open(a.seq).read().split()][:a.maxlen]
    nbad, killed = 0, None
    try:
        if not a.no_parity_check:
            nx = parity_check(progs, ntok=2)
            print("TP3_INTERP parity: %d data exchanges per token, slots alternate over 2 tokens"
                  % nx, flush=True)
    except Refused as e:
        print("TP3_INTERP PARITY REFUSED %s" % e, flush=True)
        nbad, killed = 1, "parity: %s" % e
    W = M.Weights()
    ref = M.Stream(W, [toks], "tp")
    p1 = T1.Interp(W, a.tpset[0], M.Stream(W, [toks], "tp"))
    p1steps = G.build_plan(G.QWEN38_27B_TP2, blocks=(lo, hi), lmhead=False, tp_emu=True)
    recs = {}
    for d in a.tpset:
        for r in json.load(open(os.path.join(d, "tp_halves.json")))["files"]:
            r = dict(r)
            r["file"] = os.path.join(d, r["file"])
            recs.setdefault(r["name"], r)
    p1.recs = recs
    X = M.reg_put(W.embed(toks))
    t0 = time.time()
    for il in range(lo):
        X = ref.layer(il, X)
        for nm in [n for n in W._open if n.startswith("blk.%d." % il)]:
            W.release(nm)
    if lo:
        print("TP3_INTERP warm-up through block %d in %.0f s" % (lo - 1, time.time() - t0),
              flush=True)
    P = Pair(W, a.tpset, toks, check_ord=not a.no_ordinal_check, tie_rev=(a.mutate == "tie_rev"),
             lmhead=a.lmhead, images=a.tp3_image)
    P.k = 2 * lo
    for I in P.dies + [p1]:
        I.put(G.R_X, 0, X)
    Xref = X
    by = [{}, {}]
    for d in (0, 1):
        for st in progs[d]:
            by[d].setdefault(st.blk, []).append(st)
    p1by = {}
    for st in p1steps:
        p1by.setdefault(st.blk, []).append(st)
    blist = sorted(set(by[0]) | set(by[1]))
    for b in blist:
        if nbad and a.mutate:
            break
        tb = time.time()
        try:
            P.run_block(by[0].get(b, []), by[1].get(b, []))
        except (Refused, T1.InterpError) as e:
            killed = killed or "refused at block %d: %s" % (b, e)
            print("TP3_INTERP BLOCK %2d REFUSED %s" % (b, e), flush=True)
            nbad += 1
            break
        if b > hi:
            continue                                         # the tail: argmax below
        for st in p1by.get(b, []):
            p1.step(st, None)
        p1.tx = []
        Xref = ref.layer(b, Xref)
        Xs = [I.get(G.R_X) for I in P.dies] + [p1.get(G.R_X)]
        same = [np.array_equal(x.m, Xref.m) and np.array_equal(x.e, Xref.e) for x in Xs]
        dm = [int((x.m != Xref.m).sum()) for x in Xs]
        left = [len(I.rx) + len(I.tx) for I in P.dies]
        print("TP3_INTERP BLOCK %2d %s die0 %s die1 %s phase1 %s  mantissas differing %s, "
              "rx/tx left %s, xchg %d, %.1f s"
              % (b, "attn" if M.is_attn(b) else "gdn ", *("EXACT" if v else "DIFFER" for v in same),
                 dm, left, P.k, time.time() - tb), flush=True)
        if not all(same) or any(left):
            nbad += 1
            killed = killed or "block %d: exact %s, left %s" % (b, same, left)
        for nm in [n for n in W._open if n.startswith("blk.%d." % b)]:
            W.release(nm)
        for I in P.dies + [p1]:
            I.drop_block(b)
    if a.lmhead and not (nbad and a.mutate):
        if P.argmax is None:
            nbad += 1
            killed = killed or "no argmax exchange ran"
        else:
            full = []
            for at, Y, _ in ref.logits_raw(Xref):
                full.extend(int(M.argmax_first(Y[r])) for r in range(Y.shape[0]))
            ok = full == P.argmax
            print("TP3_INTERP ARGMAX %s merged %s, whole-row first max %s"
                  % ("EXACT" if ok else "DIFFER", P.argmax, full), flush=True)
            if not ok:
                nbad += 1
                killed = killed or "argmax differs"
    if a.mutate:
        print("TP3_INTERP_MUTANT %s %s (%s)" % (a.mutate, "KILLED" if nbad else "SURVIVED",
                                               killed or "no difference"))
        return 0
    print("TP3_INTERP_%s blocks %d..%d%s, %d positions, %d wrong"
          % ("PASS" if nbad == 0 else "FAIL", lo, hi, " + lm tail" if a.lmhead else "",
             len(toks), nbad))
    return 0 if nbad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
