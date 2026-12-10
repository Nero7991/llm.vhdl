#!/usr/bin/env python3
"""tools/test_xdirect_program.py -- x direct (docs/2026-12-09_xdirect.md): the generator's
--x-tap, the oracle's C11 and their mutation rows.  pytest, or run directly.

1. --x-keep without --x-tap is byte-identical to the generator at the merge base x1
   (366224ef), for the PP, TP phase 1 and TP phase 3 sim tables: the lever adds flags only
   when asked.
2. Every FLG_X_TAP is on a norm or SwiGLU writing a region, and the next A job of the token
   reads that region with n_cols = the producer's n_rows and carries FLG_X_KEEP; with
   --x-tap the only bytes that change are bit 4 of the flags.
3. tools/dprog_oracle.py passes every committed xd table, and tools/dprog_mutate.py's C10/C11
   rows each fail their own clause on it (XKEEP_MUTANTS killed n not_killed 0).
4. --x-tap without --x-keep is refused.
"""
import contextlib, io, os, subprocess, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
import gen_layer_program as G   # noqa: E402
import dprog_oracle as O        # noqa: E402
import dprog_mutate as M        # noqa: E402

BASE = "366224ef"
SIM = ["--shape", "sim", "--token", "--stamp", "sched"]
SHAPES = {
    "pp": ["--blocks", "4", "--attn-int", "4", "--attn-hd", "16"],
    "tp": ["--blocks", "4", "--attn-int", "2", "--attn-hd", "64", "--tp-emu"],
    "tp3d0": ["--blocks", "4", "--attn-int", "2", "--attn-hd", "64", "--tp-die", "0"],
    "tp3d1": ["--blocks", "4", "--attn-int", "2", "--attn-hd", "64", "--tp-die", "1"],
}
COMMITTED = ["sim/llama_top_dtbl_pp_xd_b4a4.hex", "sim/llama_top_dtbl_tp_xd_b4a2h64.hex",
             "sim/llama_top_dtbl_tp3_d0_xd_b4a2h64.hex", "sim/llama_top_dtbl_tp3_d1_xd_b4a2h64.hex"]


def _gen(args):
    d = tempfile.mkdtemp(prefix="xd_dtbl_")
    out = os.path.join(d, "t.hex")
    with contextlib.redirect_stderr(io.StringIO()):
        G.main(SIM + ["--d-table", out] + args)
    return out


def _steps(path):
    return O.decode_d_table(O.load_hex_words(path))


def test_x_keep_alone_matches_base():
    d = tempfile.mkdtemp(prefix="glp_xd_base_")
    arc = subprocess.check_output(["git", "-C", REPO, "archive", BASE, "tools",
                                   "sim/seq_tbl_pkg.vhd", "rtl/llama_map_pkg.vhd",
                                   "server/fk33_seam.h"])
    subprocess.run(["tar", "-x", "-C", d], input=arc, check=True)
    for name, args in SHAPES.items():
        out = os.path.join(d, name + ".hex")
        subprocess.check_call([sys.executable, os.path.join(d, "tools", "gen_layer_program.py")]
                              + SIM + ["--d-table", out, "--x-keep"] + args,
                              cwd=d, stderr=subprocess.DEVNULL)
        assert open(out, "rb").read() == open(_gen(args + ["--x-keep"]), "rb").read(), name


def test_tap_shape():
    ft, fk = O.rtl_flag("FLG_X_TAP"), O.rtl_flag("FLG_X_KEEP")
    want = {"pp": 13, "tp": 17, "tp3d0": 13, "tp3d1": 13}
    for name, args in SHAPES.items():
        st = _steps(_gen(args + ["--x-keep", "--x-tap", "norm_swg"]))
        plain = _steps(_gen(args + ["--x-keep"]))
        assert len(st) == len(plain)
        taps = 0
        for k, d in enumerate(st):
            p = plain[k]
            assert (d.flags & ~ft, d.opcode, d.src, d.dst, d.n_rows, d.n_cols) == \
                   ((p.flags | (d.flags & fk if d.opcode == O.OP_A_JOB else 0)) & ~ft,
                    p.opcode, p.src, p.dst, p.n_rows, p.n_cols), (name, k)
            if d.opcode != O.OP_A_JOB and d.flags & ft:
                taps += 1
                assert d.opcode in (O.OP_VEC_NORM, O.OP_VEC_SWG) and d.dst < len(O.RNAME)
                a = next(x for x in st[k + 1:] if x.opcode == O.OP_A_JOB)
                assert a.src == d.dst and a.n_cols == d.n_rows and a.flags & fk, (name, k)
        assert taps == want[name], (name, taps)


def test_committed_xd_tables_oracle_and_mutants():
    for rel in COMMITTED:
        p = os.path.join(REPO, rel)
        c = O._Ck()
        nt = []
        O.check_xkeep(_steps(p), c.ck, taps=nt)
        assert not c.fails and nt[0] > 0, (rel, c.fails[:3])
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = M.xkeep_main(p)
        assert rc == 0 and "not_killed 0" in buf.getvalue(), (rel, buf.getvalue())


def test_x_tap_needs_x_keep():
    try:
        with contextlib.redirect_stderr(io.StringIO()):
            G.main(SIM + ["--d-table", os.devnull, "--x-tap", "norm_swg"] + SHAPES["tp"])
    except SystemExit as e:
        assert e.code not in (0, None)
    else:
        raise AssertionError("--x-tap without --x-keep was not refused")


if __name__ == "__main__":
    for n, f in sorted(globals().items()):
        if n.startswith("test_"):
            f()
            print("ok", n)
