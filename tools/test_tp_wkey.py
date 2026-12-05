"""tools/test_tp_wkey.py -- the committed weight-key files (sim/llama_top_wkey_*_b4a2h64.txt) are
tools/gen_tp_wkey.py's output byte for byte, and the keys mean what the pair bench needs: the
same (tensor, half, row) has the same key and offset in phase 1's program and in the die program
that owns it (TP phase 3 Task 6)."""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gen_tp_wkey as K  # noqa: E402

REPO = os.path.normpath(os.path.join(HERE, ".."))
BASE = ["--blocks", "4", "--attn-int", "2", "--attn-hd", "64"]
FILES = {
    "sim/llama_top_wkey_tp_b4a2h64.txt": ["--tp-emu"],
    "sim/llama_top_wkey_tp3_d0_b4a2h64.txt": ["--tp-die", "0"],
    "sim/llama_top_wkey_tp3_d1_b4a2h64.txt": ["--tp-die", "1"],
    "sim/llama_top_wkey_tp_tie_b4a2h64.txt": ["--tp-emu", "--lm-tie"],
    "sim/llama_top_wkey_tp3_d0_tie_b4a2h64.txt": ["--tp-die", "0", "--lm-tie"],
    "sim/llama_top_wkey_tp3_d1_tie_b4a2h64.txt": ["--tp-die", "1", "--lm-tie"],
}


def test_committed_wkeys():
    d = tempfile.mkdtemp(prefix="tp_wkey_")
    for rel, extra in FILES.items():
        out = os.path.join(d, os.path.basename(rel))
        K.main(["--out", out] + BASE + extra)
        assert open(out).read() == open(os.path.join(REPO, rel)).read(), rel


def _pairs(args):
    steps, tie = K.plan_for(BASE + args)
    lines = K.wkey_lines(steps, tie)
    return {(s.tensor, s.row_start or 0): ln for s, ln in zip(steps, lines) if s.tensor}


def test_dies_read_phase1_weights():
    p1 = _pairs(["--tp-emu"])
    for die in (0, 1):
        for (name, rs), ln in _pairs(["--tp-die", str(die)]).items():
            if name == "output.weight":
                continue          # re-tiled windows: checked below
            assert ".h%d." % die in name, name
            assert p1[(name, rs)] == ln, (name, rs)
    # the LM rows: die 1's window starts half way through phase 1's one job
    key, woff, soff, _, _ = map(int, _pairs(["--tp-die", "1"])[("output.weight", 64)].split())
    k1, w1, s1, _, _ = map(int, p1[("output.weight", 0)].split())
    assert key == k1 and (w1, s1) == (0, 0) and (woff, soff) == (32, 16)
