#!/usr/bin/env python3
"""tools/test_tp_program.py -- TP phase 1 program generator tests (plan
docs/superpowers/plans/2026-12-03-jc-tp-phase1.md Task 7).  pytest, or run directly.

1. LEVERS-OFF IDENTITY: with tp_emu off, build_plan's steps (every field the encoder reads)
   are identical to the generator at the base commit (568de9bb, jc-card), for the 9B, the
   27B whole and both 27B card ranges, and the sim shape.
2. The TP program's shape per block: half 0 then half 1, ordinals 2*ord + h, the partials'
   routes and flags, one VEC_RES3 per exchange with the slot the policy names, and the rel
   (liveness) of the TP regions.
The VALUE oracle for the program is ref/tp27b/tp1_interp.py (numbers against the reference).
"""
import importlib.util, os, subprocess, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gen_layer_program as G   # noqa: E402

BASE = "568de9bb"
FIELDS = ("opcode", "src", "src2", "dst", "dst_off", "n_rows", "n_cols", "blk", "ordinal",
          "const_base", "tensor", "row_start", "flags", "out_mode", "rel")


def _base_module():
    src = subprocess.check_output(["git", "-C", HERE, "show", BASE + ":tools/gen_layer_program.py"])
    d = tempfile.mkdtemp(prefix="glp_base_")
    p = os.path.join(d, "gen_layer_program_base.py")
    open(p, "wb").write(src)
    spec = importlib.util.spec_from_file_location("gen_layer_program_base", p)
    m = importlib.util.module_from_spec(spec)
    sys.path.insert(0, HERE)
    spec.loader.exec_module(m)
    return m


def _rows(steps):
    return [tuple(getattr(s, f) for f in FIELDS) for s in steps]


def test_levers_off_identity():
    B = _base_module()
    cases = [(G.QWEN35_9B, B.QWEN35_9B, {}), (G.QWEN38_27B, B.QWEN38_27B, {}),
             (G.QWEN38_27B, B.QWEN38_27B, dict(blocks=(0, 32), lmhead=False)),
             (G.QWEN38_27B, B.QWEN38_27B, dict(blocks=(33, 63))),
             (G.mk_shape_scaled(4, 4), B.mk_shape_scaled(4, 4), {})]
    for s, sb, kw in cases:
        lm = G.lmhead_windows(s)
        a = G.build_plan(s, lm_windows=lm, **kw)
        b = B.build_plan(sb, lm_windows=B.lmhead_windows(sb), **kw)
        assert _rows(a) == _rows(b), (s.blocks, kw)


def test_tp_program_shape():
    s = G.QWEN38_27B_TP2
    st = G.build_plan(s, blocks=(0, 7), lmhead=False, tp_emu=True, tp_slots=(0, 1))
    for b in range(8):
        bs = [x for x in st if x.blk == b]
        tens = [x.tensor for x in bs if x.opcode == G.OP_A_JOB]
        halves = [".h0." in t for t in tens]
        # all half-0 tensors of the mixer precede the half-1 ones, and the same in the FFN
        assert all(t and (".h0." in t or ".h1." in t) for t in tens)
        kinds = [x for x in bs if x.opcode in (G.OP_B_JOB, G.OP_C_JOB)]
        assert len(kinds) == 2
        o = (b - (b + 1) // 4) if not s.is_attn(b) else (b - 3) // 4
        assert [k.ordinal for k in kinds] == [2 * o, 2 * o + 1]
        res = [x for x in bs if x.opcode == G.OP_VEC_RES]
        assert len(res) == 2 and all(x.flags & G.FLG_TP for x in res)
        assert [x.ordinal for x in res] == [0, 1]
        parts = [x for x in bs if x.opcode == G.OP_A_JOB and x.flags & G.FLG_TP]
        assert len(parts) == 4
        for i, p in enumerate(parts):
            h = i % 2
            if h == 0:
                assert p.dst == G.R_ER and p.flags == G.FLG_TP and ".h0." in p.tensor
            else:
                assert p.dst == G.R_NONE and p.flags == G.FLG_TO_E | G.FLG_TP and ".h1." in p.tensor
            assert p.ordinal == (0 if i < 2 else 1)
        # the half-1 partial precedes its VEC_RES3, which follows the half-0 partial
        idx = [x.idx for x in bs]
        assert parts[1].idx < res[0].idx < parts[2].idx < parts[3].idx < res[1].idx
        # every VEC_RES3 consumes R_ER and releases it
        assert all(x.rel & (1 << G.R_ER) for x in res)


def test_tp_slot_policy_parameter():
    st = G.build_plan(G.QWEN38_27B_TP2, blocks=(0, 1), lmhead=False, tp_emu=True, tp_slots=(1, 0))
    res = [x.ordinal for x in st if x.opcode == G.OP_VEC_RES]
    assert res == [1, 0, 1, 0]


REPO = os.path.normpath(os.path.join(HERE, ".."))
XD = ["--x-keep", "--x-tap", "norm_swg"]
TABLES = {
    "sim/llama_top_dtbl_pp_b4a4.hex": ["--blocks", "4", "--attn-int", "4"],
    "sim/llama_top_dtbl_tp_b4a2h64.hex": ["--blocks", "4", "--attn-int", "2", "--attn-hd", "64",
                                          "--tp-emu"],
    "sim/llama_top_dtbl_tp3_d0_b4a2h64.hex": ["--blocks", "4", "--attn-int", "2", "--attn-hd",
                                              "64", "--tp-die", "0"],
    "sim/llama_top_dtbl_tp3_d1_b4a2h64.hex": ["--blocks", "4", "--attn-int", "2", "--attn-hd",
                                              "64", "--tp-die", "1"],
    # x direct (docs/2026-12-09_xdirect.md): the same tables with --x-keep --x-tap norm_swg
    "sim/llama_top_dtbl_pp_xd_b4a4.hex": ["--blocks", "4", "--attn-int", "4"] + XD,
    "sim/llama_top_dtbl_tp_xd_b4a2h64.hex": ["--blocks", "4", "--attn-int", "2", "--attn-hd",
                                             "64", "--tp-emu"] + XD,
    "sim/llama_top_dtbl_tp3_d0_xd_b4a2h64.hex": ["--blocks", "4", "--attn-int", "2",
                                                 "--attn-hd", "64", "--tp-die", "0"] + XD,
    "sim/llama_top_dtbl_tp3_d1_xd_b4a2h64.hex": ["--blocks", "4", "--attn-int", "2",
                                                 "--attn-hd", "64", "--tp-die", "1"] + XD,
}


def test_committed_tables():
    """The D tables sim/tb_llama_top_dtbl.vhd and sim/tb_llama_top_tp.vhd load are the
    generator's output, byte for byte (Task 10)."""
    d = tempfile.mkdtemp(prefix="tp1_dtbl_")
    for rel, extra in TABLES.items():
        out = os.path.join(d, os.path.basename(rel))
        hd = [] if "--attn-hd" in extra else ["--attn-hd", "16"]
        G.main(["--shape", "sim", "--token", "--stamp", "sched", "--d-table", out] + hd + extra)
        assert open(out, "rb").read() == open(os.path.join(REPO, rel), "rb").read(), rel


def test_committed_tp_card_program():
    """sim/tb_tp_capacity.vhd loads die A's TP card program (27b_tp2, --tp-emu, blocks 0:32,
    no lm_head): the D table and the release masks are the generator's output byte for byte
    (2026-12-05), so the bench's 877 steps are the program the card will run."""
    d = tempfile.mkdtemp(prefix="tp1_cap_")
    dt, rl = os.path.join(d, "a.hex"), os.path.join(d, "a.txt")
    G.main(["--token", "--shape", "27b_tp2", "--tp-emu", "--blocks-range", "0:32", "--no-lmhead",
            "--no-a", "--d-table", dt, "--rel-file", rl])
    assert open(dt, "rb").read() == open(os.path.join(REPO, "sim/tp_cap_dtbl_a.hex"), "rb").read()
    assert open(rl, "rb").read() == open(os.path.join(REPO, "sim/tp_cap_rel_a.txt"), "rb").read()
    assert len(open(rl).read().split()) == 877


def _hex_stamps(rel):
    """Per step of a committed D table: (opcode, w_exp, out_shift), word 2 of each 8-word step."""
    w = [int(x, 16) for x in open(os.path.join(REPO, rel)).read().split()]
    def s32(v):
        return v - (1 << 32) if v >= (1 << 31) else v
    return [(w[8 * k] & 0xFF, s32(w[8 * k + 2] & 0xFFFFFFFF), s32(w[8 * k + 2] >> 32))
            for k in range(len(w) // 8)]


def test_tp3_die_tables_stamp_like_phase1():
    """The pair bench (sim/tb_llama_top_pair3.vhd) holds both dies to phase 1's row
    (sim/tb_llama_top_tp.vhd) on the same weights, so every A job of a die table must carry
    the w_exp / out_shift phase 1's table gives the same (tensor, half, row) job.  `--stamp
    sched` stamps them from the STEP INDEX, and a die program's steps are not phase 1's: before
    2026-12-05 they differed on 28 of die 0's 35 A jobs and all 35 of die 1's, and the pair
    computed another function
    (docs/debugging/2026-12-05_tp3-pair-rx-mismatch.md).  Read from the COMMITTED tables."""
    a = ["--blocks", "4", "--attn-int", "2", "--attn-hd", "64"]
    import gen_tp_wkey as W
    emu, _ = W.plan_for(a + ["--tp-emu"])
    p1 = _hex_stamps("sim/llama_top_dtbl_tp_b4a2h64.hex")
    for d in (0, 1):
        die, _ = W.plan_for(a + ["--tp-die", str(d)])
        dt = _hex_stamps("sim/llama_top_dtbl_tp3_d%d_b4a2h64.hex" % d)
        assert len(dt) == len(die)
        n = 0
        for st in die:
            if st.opcode != G.OP_A_JOB:
                continue
            m = [e for e in emu if e.opcode == G.OP_A_JOB and e.tensor == st.tensor
                 and e.row_start <= st.row_start < e.row_start + e.n_rows]
            assert len(m) == 1, (d, st.idx, st.tensor)
            assert dt[st.idx][1:] == p1[m[0].idx][1:], (
                "die %d step %d (%s rows %d+) stamps %r, phase 1 step %d stamps %r"
                % (d, st.idx, st.tensor, st.row_start, dt[st.idx][1:], m[0].idx,
                   p1[m[0].idx][1:]))
            n += 1
        assert n == 35, (d, n)


def test_cli_refusals():
    for argv in (["--shape", "9b", "--tp-emu", "--no-a"], ["--shape", "27b_tp2", "--no-a"],
                 ["--shape", "sim", "--tp-emu", "--tp-slots", "0,2", "--no-a"]):
        try:
            G.main(argv + ["--token"])
        except SystemExit as e:
            assert e.code not in (0, None), argv
        else:
            raise AssertionError("not refused: %r" % argv)


# ------------------------------------------------------------------ TP phase 3 (tp_die)
sys.path.insert(0, os.path.join(REPO, "ref", "tp27b"))


def _tp3(d, **kw):
    s = G.QWEN38_27B_TP2
    return G.build_plan(s, lm_windows=G.lmhead_windows(s), tp_die=d, **kw)


def test_tp3_counts_fit_the_seam_window():
    """MEASURED 2026-12-05: 985 / 986 steps (window 1,024) and 599 / 600 A jobs (A_N_JOBS 612);
    the plan's ESTIMATE was ~1,040 steps."""
    want = {0: (985, 599, 7), 1: (986, 600, 8)}
    for d in (0, 1):
        st = _tp3(d)
        a = [x for x in st if x.opcode == G.OP_A_JOB]
        lm = [x for x in a if x.flags & G.FLG_TO_SMP]
        assert (len(st), len(a), len(lm)) == want[d], d
        assert len(st) <= 1024 and len(a) <= 612


def test_tp3_program_shape():
    s = G.QWEN38_27B_TP2
    for d in (0, 1):
        st = _tp3(d)
        assert not any(x.opcode == G.OP_A_JOB and x.flags & G.FLG_TP and x.dst == G.R_NONE
                       for x in st), "RX job in a phase 3 program"
        for b in range(s.blocks):
            bs = [x for x in st if x.blk == b]
            tens = [x.tensor for x in bs if x.opcode == G.OP_A_JOB]
            assert tens and all(".h%d." % d in t for t in tens), (d, b)
            kinds = [x for x in bs if x.opcode in (G.OP_B_JOB, G.OP_C_JOB)]
            o = (b - (b + 1) // 4) if not s.is_attn(b) else (b - 3) // 4
            assert [k.ordinal for k in kinds] == [o]
            res = [x for x in bs if x.opcode == G.OP_VEC_RES]
            parts = [x for x in bs if x.opcode == G.OP_A_JOB and x.flags & G.FLG_TP]
            assert [x.ordinal for x in res] == [2 * b, 2 * b + 1]
            assert [x.ordinal for x in parts] == [2 * b, 2 * b + 1]
            assert all(x.flags == G.FLG_TP for x in res + parts)
            assert all(x.dst == G.R_ER for x in parts)
            assert parts[0].idx < res[0].idx < parts[1].idx < res[1].idx
        e = st[-1]
        assert e.opcode == G.OP_END_TOKEN and e.flags == G.FLG_TP and e.ordinal == 128
    # the two dies' LM windows are phase 1's windows, partitioned
    lmw = G.lmhead_windows(s)
    got = sorted((x.row_start, x.n_rows) for d in (0, 1) for x in _tp3(d)
                 if x.flags & G.FLG_TO_SMP)
    assert got == sorted(lmw)


def test_tp3_lm_split_refusals():
    lmw = G.lmhead_windows(G.QWEN38_27B_TP2)
    assert G.tp_lm_split_default(lmw) == 120960
    for bad in (121000, 0, 248320, 124160):
        try:
            _tp3(0, tp_lm_split=bad)
        except G.LayerError:
            pass
        else:
            raise AssertionError("split %d not refused" % bad)
    assert _tp3(1, tp_lm_split=138240)[-2].row_start == 241920


def test_tp3_refusals():
    s = G.QWEN38_27B_TP2
    for kw in (dict(tp_die=0, tp_emu=True), dict(tp_die=1, tp_slots=(1, 0)), dict(tp_die=2)):
        try:
            G.build_plan(s, lm_windows=G.lmhead_windows(s), **kw)
        except G.LayerError:
            pass
        else:
            raise AssertionError("not refused: %r" % kw)
    for argv in (["--shape", "9b", "--tp-die", "0", "--no-a"],
                 ["--shape", "27b_tp2", "--tp-die", "0", "--tp-emu", "--no-a"],
                 ["--shape", "27b_tp2", "--tp-lm-split", "120960", "--no-a"],
                 ["--shape", "27b_tp2", "--tp-die", "0", "--tp-lm-split", "121000", "--no-a"],
                 ["--shape", "sim", "--tp-die", "1", "--tp-slots", "1,0"]):
        try:
            G.main(argv + ["--token"])
        except SystemExit as e:
            assert e.code not in (0, None), argv
        else:
            raise AssertionError("not refused: %r" % argv)


def test_tp3_argmax_merge_tie():
    """A constructed tie: the lower global index wins on BOTH dies; the tie_rev mutant (the
    higher index) must fail this (it survives on real logits, which have no tie)."""
    import tp3_interp as T3
    d0, d1 = (100, 5), (100, 130000)
    for tie_rev, want in ((False, 5), (True, 130000)):
        a = T3.merge(d0, d1, tie_rev)[1]
        b = T3.merge(d1, d0, tie_rev)[1]
        assert a == b == want
    assert T3.merge((7, 9), (8, 200000)) == (8, 200000)
    assert T3.merge((8, 9), (7, 3)) == (8, 9)


def test_tp3_structural_mutants():
    """The parity pass over two tokens (the interpreter's, without the model): clean passes,
    odd_xchg is refused, and the pair's other mutants change what the pass sees."""
    import tp3_interp as T3
    progs = T3.programs((0, 7), lmhead=False)
    assert T3.parity_check(progs, ntok=2) == 16
    try:
        T3.parity_check(T3.mutate_programs(T3.programs((0, 7), lmhead=False), "odd_xchg"))
    except T3.Refused:
        pass
    else:
        raise AssertionError("odd_xchg not refused by the parity pass")
    full = T3.programs(None, lmhead=True)
    assert T3.parity_check(full, ntok=3) == 128


if __name__ == "__main__":
    for n, f in list(globals().items()):
        if n.startswith("test_"):
            f()
            print("PASS", n)
