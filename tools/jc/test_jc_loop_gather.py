"""tools/jc/test_jc_loop_gather.py -- jc_loop.py --row-src gather over jc_sim_broker --loop
--loop-gather (plan docs/superpowers/plans/2026-12-02-jc-embedding-in-hbm.md task 4).

THE ORACLE: the same prompt run with host rows (--row-src host --mv4i, NEED_ROW answered by
tools/embed_gather.py) and with the gather (the sim's loop model serves server/embed_mv4i.c's
pl_embed_mv4i rows only while EMB_BASE is the placed base). Ids and die A's final X_OUT must be
identical, and the gather run must never write ROW_DATA. Not an oracle for embed_gather.vhd
(sim/tb_embed_gather_reloc.vhd is): it tests the driver's configuration of the gather.

Needs the real 9B table (n_embd 4096, the sim's default die) at MV4I; skipped without it.
NO HARDWARE. Scratch under ~/regress_scratch.
"""
import json, os, signal, subprocess, sys, tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gen_tok_loop_vec as GV  # noqa: E402

SCRATCH = os.path.expanduser("~/regress_scratch")
MV4I = "/mnt/storage/llama-models/qwen35-9b-mv4i/token_embd.weight.mv4i"
BASE = 0x10FCA8000                          # the -emb image's emb_base (any 4 KB-aligned value works)
ROW_DATA = 0x20000 + 0x054

pytestmark = pytest.mark.skipif(not os.path.exists(MV4I), reason="no 9B mv4i table on this host")


@pytest.fixture(scope="module", autouse=True)
def build():
    r = subprocess.run(["make", "-C", os.path.join(GV.REPO, "server"), "run_prompt", "jc_sim_broker"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    os.makedirs(SCRATCH, exist_ok=True)


def run(prompt, max_new, pair, broker_extra, loop_args, dump=True):
    """(last line, ids or None, stdout, broker log, X_OUT dump of die A or None)."""
    with tempfile.TemporaryDirectory(dir=SCRATCH) as work:
        GV.write_programs(work)
        sock = os.path.join(work, "s.sock")
        b = subprocess.Popen([GV.BROKER, sock, os.path.join(work, "b.log"), "--kv-maxpos", "16384",
                              "--dies", "A,B", "--loop"] + (["--loop-pair", "A,B"] if pair else [])
                             + list(broker_extra), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        line = b.stdout.readline()
        assert line.startswith("JCSIMBROKER_READY"), line + b.stderr.read()
        try:
            with open(os.path.join(work, "p.txt"), "w") as f:
                f.write(" ".join(map(str, prompt)) + "\n")
            args = [GV.RUN_PROMPT, "--jc", sock, "--jc-die", "A", "--prompt", "p.txt", "--v2", "--seq-reset",
                    "--dtbl", "a.dtbl", "--rel", "a.rel", "--manifest", GV.MAN_A, "--max-new", "1",
                    "--stop", "-1", "--ids-out", "open.txt", "--open-only"]
            if pair:
                args += ["--jc-die2", "B", "--dtbl2", "b.dtbl", "--rel2", "b.rel", "--manifest2", GV.MAN_B]
            r = subprocess.run(args, cwd=work, capture_output=True, text=True, timeout=300)
            assert r.returncode == 0, r.stdout + r.stderr
            x = os.path.join(work, "xa.txt")
            cmd = [sys.executable, os.path.join(HERE, "jc_loop.py"), "--sock", sock, "--die", "A",
                   "--prompt", os.path.join(work, "p.txt"), "--max-new", str(max_new),
                   "--ids-out", os.path.join(work, "ids.txt"), "--timeout-s", "300"] + list(loop_args)
            if dump:
                cmd += ["--dump-xout", x]
            if pair:
                cmd += ["--die2", "B"]
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
            lines = r.stdout.strip().splitlines()
            idf = os.path.join(work, "ids.txt")
            ids = [int(v) for v in open(idf).read().split()] if os.path.exists(idf) else None
            xo = open(x).read() if os.path.exists(x) else None
            log = open(os.path.join(work, "b.log")).read()
            return (lines[-1] if lines else ""), ids, r.stdout + r.stderr, log, xo
        finally:
            b.send_signal(signal.SIGTERM); b.wait(timeout=10)


def row_data_writes(log):
    return sum(1 for l in log.splitlines() if "0x%x" % ROW_DATA in l and " wrn " in l)


@pytest.mark.parametrize("pair", [False, True])
def test_gather_equals_host_rows(pair):
    prompt = [9707, 11, 1879, 0, 248319]           # includes the first and the last row
    h = run(prompt, 6, pair, [], ["--row-src", "host", "--mv4i", MV4I])
    g = run(prompt, 6, pair, ["--loop-gather", "A:%s:%#x" % (MV4I, BASE)],
            ["--row-src", "gather", "--emb-base", hex(BASE)])
    assert h[0].startswith("JCLOOP_DONE"), h[2]
    assert g[0].startswith("JCLOOP_DONE"), g[2]
    assert g[1] == h[1] and len(h[1]) == 6, (g[1], h[1])
    assert g[4] == h[4] and h[4], "die A's X_OUT differs between gather and host rows"
    assert row_data_writes(h[3]) > 0, "the control run never pushed a row: the comparison is empty"
    assert row_data_writes(g[3]) == 0, "the gather run pushed rows"
    assert "row source gather, EMB_BASE %#x" % BASE in g[2]


def test_emb_manifest_supplies_the_base(tmp_path):
    m = tmp_path / "m.json"
    m.write_text(json.dumps({"hbm": {"emb_gather": {"base": BASE}}}))
    g = run([1, 2, 3], 3, False, ["--loop-gather", "A:%s:%#x" % (MV4I, BASE)],
            ["--row-src", "gather", "--emb-manifest", str(m)], dump=False)
    assert g[0].startswith("JCLOOP_DONE"), g[2]


def test_a_wrong_base_stops_with_gather_err():
    """Teeth: the same run with EMB_BASE one 4 KB page off must not produce ids."""
    g = run([1, 2, 3], 3, False, ["--loop-gather", "A:%s:%#x" % (MV4I, BASE)],
            ["--row-src", "gather", "--emb-base", hex(BASE + 4096)], dump=False)
    assert g[0].startswith("JCLOOP_FAIL") and "GATHER_ERR" in g[0], g[2]


def test_a_bitstream_without_the_gather_is_refused_before_start():
    g = run([1, 2, 3], 3, False, [], ["--row-src", "gather", "--emb-base", hex(BASE)], dump=False)
    assert g[0].startswith("JCLOOP_FAIL") and "no HAS_GATHER" in g[0], g[2]
    # refused in setup_gather, before setup(): no PROMPT_LEN write and so no START (the only CTRL
    # write in the log is abort_all's ABORT from the unclean exit)
    assert "wr32 0x2001c" not in g[3].lower(), "the run was set up"


@pytest.mark.parametrize("args,why", [
    (["--row-src", "gather"], "needs --emb-base or --emb-manifest"),
    (["--row-src", "host", "--synthetic", "--emb-base", "0x1000"], "belong to --row-src gather"),
    (["--row-src", "host"], "needs --mv4i or --synthetic"),
])
def test_argument_refusals(args, why):
    r = subprocess.run([sys.executable, os.path.join(HERE, "jc_loop.py"), "--sock", "/nonexistent",
                        "--die", "A", "--prompt", "/nonexistent", "--max-new", "1", "--ids-out", "x"] + args,
                       capture_output=True, text=True)
    assert r.returncode == 2 and why in r.stderr, r.stderr


def test_a_misaligned_base_is_refused():
    g = run([1, 2, 3], 3, False, ["--loop-gather", "A:%s:%#x" % (MV4I, BASE)],
            ["--row-src", "gather", "--emb-base", hex(BASE + 512)], dump=False)
    assert g[0].startswith("JCLOOP_FAIL") and "not a 4 KB-aligned" in g[0], g[2]
