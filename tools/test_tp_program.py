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
TABLES = {
    "sim/llama_top_dtbl_pp_b4a4.hex": ["--blocks", "4", "--attn-int", "4"],
    "sim/llama_top_dtbl_tp_b4a2h64.hex": ["--blocks", "4", "--attn-int", "2", "--attn-hd", "64",
                                          "--tp-emu"],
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


def test_cli_refusals():
    for argv in (["--shape", "9b", "--tp-emu", "--no-a"], ["--shape", "27b_tp2", "--no-a"],
                 ["--shape", "sim", "--tp-emu", "--tp-slots", "0,2", "--no-a"]):
        try:
            G.main(argv + ["--token"])
        except SystemExit as e:
            assert e.code not in (0, None), argv
        else:
            raise AssertionError("not refused: %r" % argv)


if __name__ == "__main__":
    for n, f in list(globals().items()):
        if n.startswith("test_"):
            f()
            print("PASS", n)
