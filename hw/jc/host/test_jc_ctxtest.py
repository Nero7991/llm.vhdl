"""hw/jc/host/jc_ctxtest.sh --dry-run: what the context test WOULD run, checked without a
board, a broker or a run_prompt binary.

    python3 -m pytest -q hw/jc/host/test_jc_ctxtest.py

The dry run must print every command (the run_prompt pair over the JC broker, each test
twice, a seam dump of every die after every run, the id comparison across repeats) and the
line-anchored verdict gate, must create nothing, and must never print a line that starts
with a CTXTEST_ sentinel: a waiter gating on `^CTXTEST_PASS` must not be able to mistake a
dry run for a pass.
"""
import os, re, subprocess

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "jc_ctxtest.sh")

SOCK = "/nonexistent/jc_broker.sock"


def run(args, tmp_path, **env_over):
    env = dict(os.environ)
    for k in list(env):
        if k.startswith("JC_") or k in ("REPEATS", "TESTS", "RUN_PROMPT", "JC_NO_REZERO"):
            del env[k]
    env.update(JC_SOCK=SOCK,
               JC_RUN0="/nonexistent/run/card0", JC_RUN1="/nonexistent/run/card1",
               JC_MAN0="/nonexistent/m0/manifest.json", JC_MAN1="/nonexistent/m1/manifest.json")
    env.update(env_over)
    p = subprocess.run(["bash", SCRIPT] + args, env=env, capture_output=True, text=True,
                       timeout=60)
    return p


def rp_lines(out):
    return [l for l in out.splitlines() if l.startswith("DRYRUN ") and "run_prompt" in l
            and "--help" not in l]


def test_pair_dry_run_commands(tmp_path):
    out_dir = str(tmp_path / "ctx")
    p = run(["pair", out_dir, "500", "--dry-run"], tmp_path)
    assert p.returncode == 0, p.stdout + p.stderr
    o = p.stdout
    rps = rp_lines(o)
    # input twice, output twice, in that order
    tags = [re.search(r"--ids-out \S*/(\w+)\.ids", l).group(1) for l in rps]
    assert tags == ["input_r1", "input_r2", "output_r1", "output_r2"], rps
    for l in rps:
        assert "--jc %s" % SOCK in l
        assert "--jc-die A" in l and "--jc-die2 B" in l
        assert "--v2" in l and "--seq-reset" in l and "--stop -1" in l
        assert "--dtbl /nonexistent/run/card0/token.dtbl" in l
        assert "--dtbl2 /nonexistent/run/card1/token.dtbl" in l
        assert "--manifest /nonexistent/m0/manifest.json" in l
        assert "--manifest2 /nonexistent/m1/manifest.json" in l
        assert "/dev/xdma" not in l and "--allow-hardware" not in l
    assert all("--max-new 1 " in l and "prompt_input.txt" in l for l in rps[:2])
    # N = 500 GOs: a 16-id prompt, then 500 - 16 + 1 = 485 generated ids
    assert all("--max-new 485 " in l and "prompt_output.txt" in l for l in rps[2:])
    # a seam dump of BOTH dies before the test and after EVERY run
    for tag in ("pre", "input_r1", "input_r2", "output_r1", "output_r2"):
        for d in ("A", "B"):
            assert re.search(r"^DRYRUN .*jc_seam\.py seam --sock %s --die %s .*%s_seam_%s\.txt"
                             % (re.escape(SOCK), d, tag, d), o, re.M), (tag, d)
    # the repeats are compared id for id
    for t in ("input", "output"):
        assert re.search(r"^DRYRUN cmp -s \S*/%s_r1\.ids \S*/%s_r2\.ids$" % (t, t), o, re.M), t
    # the verdict gate is line-anchored
    assert re.search(r"^DRYRUN gate grep -qE '\^CTXTEST_PASS' \S*/ctxtest\.log$", o, re.M), o
    assert re.search(r"^DRYRUN_DONE ", o, re.M)
    # and a dry run is never a verdict
    assert not re.search(r"^CTXTEST_", o, re.M)
    assert not os.path.exists(out_dir), "a dry run created the output directory"


def test_repeats_and_single(tmp_path):
    p = run(["single", str(tmp_path / "s"), "64", "--dry-run"], tmp_path, REPEATS="3",
            JC_DIE="B")
    assert p.returncode == 0, p.stdout + p.stderr
    rps = rp_lines(p.stdout)
    assert len(rps) == 6
    for l in rps:
        assert "--jc-die B" in l and "--jc-die2" not in l and "--dtbl2" not in l
    assert sum(1 for l in rps if "--max-new 49 " in l) == 3      # 64 - 16 + 1
    for r in (2, 3):
        assert re.search(r"^DRYRUN cmp -s \S*/input_r1\.ids \S*/input_r%d\.ids$" % r,
                         p.stdout, re.M)


def test_prep_hook_runs_before_every_run(tmp_path):
    p = run(["pair", str(tmp_path / "c"), "100", "--dry-run"], tmp_path,
            JC_PREP="echo zero-gdn")
    assert p.returncode == 0, p.stdout + p.stderr
    lines = p.stdout.splitlines()
    preps = [i for i, l in enumerate(lines) if l == "DRYRUN prep echo zero-gdn"]
    rps = [i for i, l in enumerate(lines) if l in rp_lines(p.stdout)]
    assert len(preps) == 4 and all(a < b for a, b in zip(preps, rps))


def test_gdn_rezero_is_the_default_prep(tmp_path):
    """Gap 4: the FK33 flow zeroes the GDN state before EVERY sequence (fk33_chat2.sh:131-135,
    one chat2 per ctxtest run).  Unset JC_PREP must mean the same on the JC: the BC-250 lane's
    rezero (stop broker, coe_load side_gdn.json on both dies, start broker) before every run."""
    p = run(["pair", str(tmp_path / "c"), "100", "--dry-run"], tmp_path)
    assert p.returncode == 0, p.stdout + p.stderr
    lines = p.stdout.splitlines()
    preps = [i for i, l in enumerate(lines)
             if re.match(r"^DRYRUN prep bash \S*/hw/jc/host/jc_bc_lane\.sh rezero$", l)]
    rps = [i for i, l in enumerate(lines) if l in rp_lines(p.stdout)]
    assert len(preps) == 4 and all(a < b for a, b in zip(preps, rps)), lines
    assert "GDN state is NOT re-zeroed" not in p.stdout


def test_no_rezero_only_when_asked(tmp_path):
    p = run(["pair", str(tmp_path / "c"), "100", "--dry-run"], tmp_path, JC_NO_REZERO="1")
    assert p.returncode == 0, p.stdout + p.stderr
    assert not any(l.startswith("DRYRUN prep") for l in p.stdout.splitlines())
    assert "GDN state is NOT re-zeroed" in p.stdout


def test_refusals(tmp_path):
    assert run(["triple", str(tmp_path / "x"), "500", "--dry-run"], tmp_path).returncode == 2
    p = run(["pair", str(tmp_path / "x"), "16", "--dry-run"], tmp_path)
    assert p.returncode != 0 and "not above" in p.stdout + p.stderr
    p = run(["pair", str(tmp_path / "x"), "500", "--dry-run"], tmp_path, JC_SOCK="")
    assert p.returncode != 0 and "JC_SOCK" in p.stdout + p.stderr


def test_real_path_gates_on_anchored_sentinel():
    src = open(SCRIPT).read()
    assert "grep -qE '^CTXTEST_PASS' \"$LOG\"" in src
    assert "grep -qE '^status .* err=1'" in src
    assert "/dev/xdma" not in src


def test_loop_mode_runs_open_only_then_jc_loop(tmp_path):
    """JC_LOOP=1 (plan 2026-11-04 Task 7): every run is run_prompt --open-only (the programs),
    then tools/jc/jc_loop.py on the same dies, prompt and embedding with --stop -1; the
    generated ids are jc_loop.py's, run_prompt's go to <tag>.open.ids."""
    out_dir = str(tmp_path / "loop")
    p = run(["pair", out_dir, "500", "--dry-run"], tmp_path, JC_LOOP="1",
            JC_EMBED="/nonexistent/emb.mv4i")
    assert p.returncode == 0, p.stdout + p.stderr
    o = p.stdout
    rps = rp_lines(o)
    assert len(rps) == 4, rps
    for l in rps:
        assert "--open-only" in l and re.search(r"--ids-out \S*/\w+\.open\.ids", l), l
    lps = [l for l in o.splitlines() if l.startswith("DRYRUN ") and "jc_loop.py" in l]
    assert len(lps) == 4, lps
    tags = [re.search(r"--ids-out \S*/(\w+)\.ids", l).group(1) for l in lps]
    assert tags == ["input_r1", "input_r2", "output_r1", "output_r2"], lps
    for l in lps:
        assert "--sock %s" % SOCK in l and "--die A" in l and "--die2 B" in l, l
        assert "--stop -1" in l and "--mv4i /nonexistent/emb.mv4i" in l, l
        assert re.search(r"> \S*/\w+\.loop\.out 2> \S*/\w+\.loop\.err$", l), l
    assert all("--max-new 1 " in l and "prompt_input.txt" in l for l in lps[:2])
    assert all("--max-new 485 " in l and "prompt_output.txt" in l for l in lps[2:])
    # each loop command follows its own run_prompt --open-only
    lines = [l for l in o.splitlines() if l in rps or l in lps]
    assert [("jc_loop.py" in l) for l in lines] == [False, True] * 4
    assert not re.search(r"^(CTXTEST_|JCLOOP_)", o, re.M)


def test_no_loop_mode_by_default(tmp_path):
    p = run(["single", str(tmp_path / "s"), "64", "--dry-run"], tmp_path)
    assert p.returncode == 0
    assert "jc_loop.py" not in p.stdout and "--open-only" not in p.stdout


# ---- temperatures (2026-12-03) ---------------------------------------------------------

def test_temps_mark_before_and_collect_after_every_run_dry(tmp_path):
    p = run(["pair", str(tmp_path / "c"), "100", "--dry-run"], tmp_path, JC_BC_BRIDGE="/x/bridge")
    assert p.returncode == 0, p.stdout + p.stderr
    lines = p.stdout.splitlines()
    rps = rp_lines(p.stdout)
    seq = []
    for l in lines:
        if "jc_temps.py mark" in l: seq.append("mark")
        elif "jc_temps.py collect" in l: seq.append("collect:" + re.search(r"--run (\S+)", l).group(1))
        elif "jc_temps.py post" in l: seq.append("post:" + re.search(r"--run (\S+)", l).group(1))
        elif l in rps: seq.append("run")
        elif "jc_seam.py seam" in l and "pre_seam" not in l: seq.append("seam")
        elif "jc_bc_lane.sh scan" in l: seq.append("final_scan")
    one = lambda t: ["mark", "run", "collect:" + t, "seam", "seam"]
    assert seq == (one("input_r1") + ["post:input_r1"] + one("input_r2") + ["post:input_r2"]
                   + one("output_r1") + ["post:output_r1"] + one("output_r2")
                   + ["final_scan", "post:output_r2"]), seq
    for l in lines:
        if "jc_temps.py collect" in l:
            t = re.search(r"--run (\S+)", l).group(1)
            assert "--csv %s/c/%s.temps.csv" % (tmp_path, t) in l and "--scan %s/c/%s.prep" % (tmp_path, t) in l
            assert "--prefix CTXTEST" in l and "--die A --die B" in l
    assert not re.search(r"^CTXTEST_", p.stdout, re.M)


def test_temps_off_and_no_final_scan_without_a_bridge(tmp_path):
    p = run(["pair", str(tmp_path / "c"), "100", "--dry-run"], tmp_path, JC_TEMPS="0")
    assert p.returncode == 0 and "jc_temps.py" not in p.stdout and "jc_bc_lane.sh scan" not in p.stdout
    p = run(["pair", str(tmp_path / "c"), "100", "--dry-run"], tmp_path)
    assert "jc_temps.py collect" in p.stdout and "jc_bc_lane.sh scan" not in p.stdout
    assert "jc_temps.py post" not in p.stdout       # no scans, so no POST lines


def test_temps_real_run_against_a_served_model_broker(tmp_path):
    """The real (non-dry) path: run_prompt and jc_seam are stubs, the broker is the REAL
    jc_broker Server over the modelled board with telemetry on, and JC_PREP prints the die
    scan lines jc_bc_lane.sh would. The run must pass exactly as without telemetry and log
    one CTXTEST_TEMP line per die per run, plus the POST lines."""
    import sys, threading
    sys.path.insert(0, os.path.join(HERE, "..", "..", "..", "tools"))
    from jc import jc_broker as B
    from jc.test_jc_broker import make
    b, board, clock = make(telemetry_secs=0.001)
    sock = str(tmp_path / "b.sock")
    lst = B.listen(sock)
    done = [False]
    th = threading.Thread(target=B.Server(b).serve, args=(lst,),
                          kwargs=dict(stop=lambda: done[0], timeout=0.02), daemon=True)
    th.start()
    bindir = tmp_path / "bin"; bindir.mkdir()
    real_py = sys.executable
    (bindir / "python3").write_text("""#!/usr/bin/env bash
case "$1" in
  */jc_seam.py)
    if [ "$2" = status ]; then echo "JCSEAM_STATUS ok"; else echo "status die x err=0"; fi ;;
  */ctx_prompt.py)
    while [ $# -gt 0 ]; do if [ "$1" = --out ]; then o=$2; fi; shift; done
    seq 1 40 > "$o" ;;
  *) exec %s "$@" ;;
esac
""" % real_py)
    (bindir / "run_prompt").write_text("""#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "  --jc SOCK"; exit 0; fi
while [ $# -gt 0 ]; do if [ "$1" = --ids-out ]; then o=$2; fi; shift; done
echo 7 > "$o"; echo "timing 40 GOs"
""")
    for f in ("python3", "run_prompt"):
        os.chmod(str(bindir / f), 0o755)
    for f in ("qtk", "emb", "m0", "m1"):
        (tmp_path / f).write_text("x")
    for r in ("r0", "r1"):
        (tmp_path / r).mkdir()
        (tmp_path / r / "token.dtbl").write_text("x"); (tmp_path / r / "token.rel").write_text("x")
    prep = ("d=$(date +%Y-%m-%dT%H:%M:%S.%3N%:z); echo \"JCTEL_DIE ts=$d die=A slr0_temp=55.5 slr1_temp=54.5\"; "
            "echo \"JCTEL_DIE ts=$d die=B slr0_temp=60.5 slr1_temp=61.5\"")
    out = tmp_path / "out"
    try:
        p = run(["pair", str(out), "40"], tmp_path, JC_SOCK=sock, JC_RUN0=str(tmp_path / "r0"),
                JC_RUN1=str(tmp_path / "r1"), JC_MAN0=str(tmp_path / "m0"), JC_MAN1=str(tmp_path / "m1"),
                JC_QTK=str(tmp_path / "qtk"), JC_EMBED=str(tmp_path / "emb"),
                RUN_PROMPT=str(bindir / "run_prompt"), JC_PREP=prep, REPEATS="1",
                JC_BC_BRIDGE="/fake/bridge",     # POST lines; the final scan then fails: a NOTE
                PATH=str(bindir) + ":" + os.environ["PATH"])
    finally:
        done[0] = True
        th.join(5)
        lst.close()
    log = (out / "ctxtest.log").read_text()
    assert p.returncode == 0 and re.search(r"^CTXTEST_PASS ", log, re.M), p.stdout + p.stderr + log
    # max_slr0/1 now come from the broker's SYSMON reads during the run (the model's codes),
    # not from the pre-run scan lines (55.5/60.5), which are only the fallback
    temps = re.findall(r"^CTXTEST_TEMP run=(\S+) die=(\S) max_slr0=(\S+) max_slr1=(\S+) slr_from=run\(\d+\) "
                       r"vrm_max=(\S+) vrm_a_max=\S+ vccint_min=\S+ sysmon_vccint_min=\S+ hbm_a_max=\S+ "
                       r"samples=(\d+) missing=0", log, re.M)
    assert [(r, d, s0, s1, v) for r, d, s0, s1, v, n in temps] == [
        ("input_r1", "A", "59.6", "59.3", "58"), ("input_r1", "B", "66.4", "66.6", "64"),
        ("output_r1", "A", "59.6", "59.3", "58"), ("output_r1", "B", "66.4", "66.6", "64")], log
    assert all(int(n) >= 2 for *_, n in temps)
    assert re.search(r"^CTXTEST_TEMP_POST run=input_r1 die=A slr0=55.5 slr1=54.5 delay_s=\d+$", log, re.M), log
    assert (out / "input_r1.temps.csv").read_text().startswith("seq,ts,t,ok,slot,vrm_temp")
    assert board.violations() == []


# ---- the die-to-die lane check (2026-12-03, docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md)

def test_loop_pair_checks_the_lane_before_every_run_dry(tmp_path):
    p = run(["pair", str(tmp_path / "c"), "100", "--dry-run"], tmp_path, JC_LOOP="1", JC_EMBED="/nonexistent/e")
    assert p.returncode == 0, p.stderr
    lines = [l for l in p.stdout.splitlines() if l.startswith("DRYRUN ") and
             ("jc_relink.py" in l or ("run_prompt" in l and "--help" not in l) or l.startswith("DRYRUN prep"))]
    kinds = ["prep" if l.startswith("DRYRUN prep") else "link" if "jc_relink.py" in l else "rp" for l in lines]
    assert kinds == ["prep", "link", "rp"] * 4, kinds              # after the prep, before the run
    link = [l for l in lines if "jc_relink.py" in l][0]
    assert re.search(r"jc_relink\.py check --sock %s --die A --die2 B > \S+/input_r1\.link 2>&1$" % re.escape(SOCK), link), link
    assert not re.search(r"^(CTXTEST_|JCLINK_)", p.stdout, re.M)
    for args, over in ((["single", str(tmp_path / "s"), "100", "--dry-run"], dict(JC_LOOP="1")),
                       (["pair", str(tmp_path / "n"), "100", "--dry-run"], {}),
                       (["pair", str(tmp_path / "o"), "100", "--dry-run"], dict(JC_LOOP="1", JC_LINK_CHECK="0"))):
        q = run(args, tmp_path, **over)
        assert q.returncode == 0 and "jc_relink.py" not in q.stdout, (args, over)


REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
SIM = os.path.join(REPO, "server", "jc_sim_broker")


def _real_loop_run(tmp_path, sim_extra, stub_loop, **over):
    """The real script (not dry), JC_LOOP=1 pair, against jc_sim_broker --loop with the given
    lane; run_prompt, jc_seam and ctx_prompt are stubs, jc_loop.py is real unless stub_loop."""
    import sys
    r = subprocess.run(["make", "-C", os.path.join(REPO, "server"), "jc_sim_broker"], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    scratch = os.path.expanduser("~/regress_scratch")
    os.makedirs(scratch, exist_ok=True)
    import tempfile
    wdir = tempfile.mkdtemp(prefix="ctxlink", dir=scratch)
    sock = os.path.join(wdir, "s.sock")
    b = subprocess.Popen([SIM, sock, os.path.join(wdir, "b.log"), "--dies", "A,B", "--loop", "--loop-pair", "A,B"]
                         + sim_extra, stdout=subprocess.PIPE, text=True)
    assert b.stdout.readline().startswith("JCSIMBROKER_READY")
    bindir = tmp_path / "bin"; bindir.mkdir()
    loop_case = """  */jc_loop.py)
    while [ $# -gt 0 ]; do if [ "$1" = --ids-out ]; then o=$2; fi; shift; done
    echo 7 > "$o"; echo "timing 40 GOs"; echo "JCLOOP_DONE ids=1 reason=MAX_NEW" ;;
""" if stub_loop else ""
    (bindir / "python3").write_text("""#!/usr/bin/env bash
case "$1" in
  */jc_seam.py)
    if [ "$2" = status ]; then echo "JCSEAM_STATUS ok"; else echo "status die x err=0"; fi ;;
  */ctx_prompt.py)
    while [ $# -gt 0 ]; do if [ "$1" = --out ]; then o=$2; fi; shift; done
    seq 1 40 > "$o" ;;
%s  *) exec %s "$@" ;;
esac
""" % (loop_case, sys.executable))
    (bindir / "run_prompt").write_text("""#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "  --jc SOCK"; exit 0; fi
while [ $# -gt 0 ]; do if [ "$1" = --ids-out ]; then o=$2; fi; shift; done
echo 7 > "$o"; echo "timing 40 GOs"
""")
    for f in ("python3", "run_prompt"):
        os.chmod(str(bindir / f), 0o755)
    for f in ("qtk", "emb", "m0", "m1"):
        (tmp_path / f).write_text("x")
    for d in ("r0", "r1"):
        (tmp_path / d).mkdir()
        (tmp_path / d / "token.dtbl").write_text("x"); (tmp_path / d / "token.rel").write_text("x")
    out = tmp_path / "out"
    try:
        p = run(["pair", str(out), "40"], tmp_path, JC_SOCK=sock, JC_RUN0=str(tmp_path / "r0"),
                JC_RUN1=str(tmp_path / "r1"), JC_MAN0=str(tmp_path / "m0"), JC_MAN1=str(tmp_path / "m1"),
                JC_QTK=str(tmp_path / "qtk"), JC_EMBED=str(tmp_path / "emb"), RUN_PROMPT=str(bindir / "run_prompt"),
                JC_NO_REZERO="1", JC_TEMPS="0", JC_LOOP="1", REPEATS="1", TESTS="input",
                PATH=str(bindir) + ":" + os.environ["PATH"], **over)
    finally:
        b.terminate(); b.wait(timeout=10)
        import shutil
        shutil.rmtree(wdir, ignore_errors=True)
    return p, (out / "ctxtest.log").read_text() if (out / "ctxtest.log").exists() else "", out


DEAD = "A=0x5 B=0x705 (A lacks PLL_LOCK; B lacks RX_UP|PLL_LOCK)"


def test_a_dead_lane_stops_the_test_before_the_run(tmp_path):
    p, log, out = _real_loop_run(tmp_path, ["--loop-link-dead", "0"], stub_loop=True)
    assert p.returncode == 1, p.stdout + p.stderr
    assert re.search(r"^CTXTEST_FAIL input_r1: link not up: %s; run jc_bc_lane\.sh relink " % re.escape(DEAD), log, re.M), log
    assert not (out / "input_r1.out").exists(), "the run went ahead on a dead lane"
    assert not re.search(r"^CTXTEST_PASS", log, re.M)


def test_a_good_lane_runs_and_passes(tmp_path):
    p, log, out = _real_loop_run(tmp_path, [], stub_loop=True)
    assert p.returncode == 0 and re.search(r"^CTXTEST_PASS ", log, re.M), p.stdout + p.stderr + log
    assert re.search(r"^link input_r1: A=0xd B=0xf$", log, re.M), log


def test_jc_loops_own_refusal_is_named_when_the_check_is_off(tmp_path):
    """JC_LINK_CHECK=0: the real jc_loop.py meets the dead lane and refuses before setup; the
    ctxtest names it the same way."""
    p, log, out = _real_loop_run(tmp_path, ["--loop-link-dead", "0"], stub_loop=False, JC_LINK_CHECK="0")
    assert p.returncode == 1
    assert re.search(r"^CTXTEST_FAIL input_r1: link not up: %s; run jc_bc_lane\.sh relink$" % re.escape(DEAD), log, re.M), log


def test_single_mode_drops_pair_only_loop_args(tmp_path):
    """JC_LOOP_ARGS shared by a pair and a single run (2026-12-03): `--relay fast` is the
    B-to-A relay and jc_loop.py refuses it without --die2, so single mode drops `--relay X`
    (both spellings) with a note and keeps every other option; pair mode keeps it."""
    xa = "--relay fast --resend-policy needed --relay=legacy --resend-max 9"
    p = run(["single", str(tmp_path / "s"), "64", "--dry-run"], tmp_path, JC_LOOP="1",
            JC_EMBED="/nonexistent/emb.mv4i", JC_LOOP_ARGS=xa)
    assert p.returncode == 0, p.stdout + p.stderr
    lps = [l for l in p.stdout.splitlines() if l.startswith("DRYRUN ") and "jc_loop.py" in l]
    assert lps
    for l in lps:
        assert "--relay" not in l and "--die2" not in l, l
        assert "--resend-policy needed" in l and "--resend-max 9" in l, l
    assert re.search(r"^ctxtest: single mode drops pair-only jc_loop option", p.stdout + p.stderr, re.M)
    p = run(["pair", str(tmp_path / "p"), "64", "--dry-run"], tmp_path, JC_LOOP="1",
            JC_EMBED="/nonexistent/emb.mv4i", JC_LOOP_ARGS=xa)
    assert p.returncode == 0, p.stdout + p.stderr
    lps = [l for l in p.stdout.splitlines() if l.startswith("DRYRUN ") and "jc_loop.py" in l]
    assert lps and all("--relay fast" in l and "--relay=legacy" in l for l in lps), lps


# ---- TP phase 3 (--tp3 --ref-ids DIR; plan 2026-12-05-jc-tp-phase3.md Task 9, step S5)

def test_tp3_dry_run_commands(tmp_path):
    ref = str(tmp_path / "ref")
    p = run(["pair", str(tmp_path / "c"), "100", "--tp3", "--ref-ids", ref, "--dry-run"], tmp_path,
            JC_TP_ROW_BASE="0,120960", JC_TP_MASKS="0x3,0x1", JC_EMBED="/nonexistent/e")
    assert p.returncode == 0, p.stdout + p.stderr
    o = p.stdout
    lps = [l for l in o.splitlines() if l.startswith("DRYRUN ") and "jc_loop.py" in l]
    assert len(lps) == 4
    for l in lps:
        assert re.search(r"--tp3 --tp-row-base 0\\?,120960 --tp-ab-mask 0x3 --tp-ba-mask 0x1 --tp3-json \S+/\w+_r\d\.tp3\.json", l), l
        assert "--die A --die2 B" in l
    links = [l for l in o.splitlines() if l.startswith("DRYRUN ") and "jc_tp3.py" in l]
    assert len(links) == 4 and all("status --sock %s --die A --die2 B" % SOCK in l and "--ab-mask 0x3 --ba-mask 0x1" in l
                                   for l in links), links
    assert "jc_relink.py" not in o                    # tok_loop has no link under phase 3
    for t in ("input", "output"):
        assert re.search(r"^DRYRUN check exists %s/%s_r1\.ids$" % (re.escape(ref), t), o, re.M), t
        assert re.search(r"^DRYRUN cmp -s \S+/prompt_%s\.txt %s/prompt_%s\.txt$" % (t, re.escape(ref), t), o, re.M), t
        for r in (1, 2):
            assert re.search(r"^DRYRUN cmp -s \S+/%s_r%d\.ids %s/%s_r1\.ids$" % (t, r, re.escape(ref), t), o, re.M), (t, r)
    assert not re.search(r"^(CTXTEST_|JCTP3_)", o, re.M)


@pytest.mark.parametrize("args,env,msg", [
    (["pair", "X", "100", "--tp3", "--dry-run"], dict(JC_TP_ROW_BASE="0,1"), "--tp3 needs --ref-ids"),
    (["pair", "X", "100", "--tp3", "--ref-ids", "R", "--dry-run"], {}, "needs JC_TP_ROW_BASE"),
    (["single", "X", "100", "--tp3", "--ref-ids", "R", "--dry-run"], dict(JC_TP_ROW_BASE="0,1"), "--tp3 is a pair test"),
    (["pair", "X", "100", "--ref-ids", "R", "--dry-run"], {}, "--ref-ids belongs to --tp3"),
    (["pair", "X", "100", "--tp3", "--ref-ids", "R", "--dry-run"], dict(JC_TP_ROW_BASE="0,1", JC_TP_MASKS="3"),
     "JC_TP_MASKS must be AB,BA"),
    (["pair", "X", "100", "--tp3", "--dry-run", "--ref-ids"], dict(JC_TP_ROW_BASE="0,1"), "--ref-ids needs a directory"),
])
def test_tp3_refusals(tmp_path, args, env, msg):
    args = [str(tmp_path / a) if a in ("X", "R") else a for a in args]
    p = run(args, tmp_path, **env)
    assert p.returncode == 2 and msg in p.stderr, p.stdout + p.stderr


def _tp3_real(tmp_path, ref_ids="7\n8\n", run_ids="7\n8\n", ref_prompt=None, link_down=False, loop_fail=None):
    """The real script, --tp3, with stubs for run_prompt, jc_seam, ctx_prompt, jc_tp3 and jc_loop
    (no broker is reached). Returns (proc, log, outdir, the jc_loop stub's argv file)."""
    import sys
    bindir = tmp_path / "bin"; bindir.mkdir()
    argv = tmp_path / "loop_argv.txt"
    loop = ('    echo "%s"; exit 1 ;;' % loop_fail) if loop_fail else \
        '    printf "%s" "$STUB_IDS" > "$o"; echo "timing 40 GOs"; echo "JCLOOP_DONE ids=2 reason=MAX_NEW tp3=ok" ;;'
    link = ('    echo "JCTP3_LINK_OK die=A link=0x0 lanes_from=intent"; '
            'echo "JCTP3_LINK_DOWN die=B link=0x0 missing=rx0(ch0,core0) lanes_from=intent" ;;') if link_down else \
        '    echo "JCTP3_LINK_OK die=A link=0xf00f lanes_from=intent"; echo "JCTP3_LINK_OK die=B link=0xf0f lanes_from=intent" ;;'
    (bindir / "python3").write_text("""#!/usr/bin/env bash
case "$1" in
  */jc_seam.py)
    if [ "$2" = status ]; then echo "JCSEAM_STATUS ok"; else echo "status die x err=0"; fi ;;
  */ctx_prompt.py)
    while [ $# -gt 0 ]; do if [ "$1" = --out ]; then o=$2; fi; shift; done
    seq 1 40 > "$o" ;;
  */jc_tp3.py)
%s
  */jc_loop.py)
    echo "$@" > %s
    while [ $# -gt 0 ]; do if [ "$1" = --ids-out ]; then o=$2; fi; shift; done
%s
  *) exec %s "$@" ;;
esac
""" % (link, argv, loop, sys.executable))
    (bindir / "run_prompt").write_text("""#!/usr/bin/env bash
if [ "$1" = --help ]; then echo "  --jc SOCK"; exit 0; fi
while [ $# -gt 0 ]; do if [ "$1" = --ids-out ]; then o=$2; fi; shift; done
echo 7 > "$o"; echo "timing 40 GOs"
""")
    for f in ("python3", "run_prompt"):
        os.chmod(str(bindir / f), 0o755)
    for f in ("qtk", "emb", "m0", "m1"):
        (tmp_path / f).write_text("x")
    for d in ("r0", "r1"):
        (tmp_path / d).mkdir()
        (tmp_path / d / "token.dtbl").write_text("x"); (tmp_path / d / "token.rel").write_text("x")
    ref = tmp_path / "ref"; ref.mkdir()
    (ref / "input_r1.ids").write_text(ref_ids)
    (ref / "prompt_input.txt").write_text(ref_prompt if ref_prompt is not None else
                                          "".join("%d\n" % i for i in range(1, 41)))
    out = tmp_path / "out"
    p = run(["pair", str(out), "40", "--tp3", "--ref-ids", str(ref)], tmp_path, JC_SOCK="/nonexistent/s",
            JC_RUN0=str(tmp_path / "r0"), JC_RUN1=str(tmp_path / "r1"), JC_MAN0=str(tmp_path / "m0"),
            JC_MAN1=str(tmp_path / "m1"), JC_QTK=str(tmp_path / "qtk"), JC_EMBED=str(tmp_path / "emb"),
            RUN_PROMPT=str(bindir / "run_prompt"), JC_NO_REZERO="1", JC_TEMPS="0", REPEATS="1", TESTS="input",
            JC_TP_ROW_BASE="0,120960", STUB_IDS=run_ids, PATH=str(bindir) + ":" + os.environ["PATH"])
    log = (out / "ctxtest.log").read_text() if (out / "ctxtest.log").exists() else ""
    return p, log, out, argv


def test_tp3_ids_equal_to_the_reference_pass(tmp_path):
    p, log, out, argv = _tp3_real(tmp_path)
    assert p.returncode == 0 and re.search(r"^CTXTEST_PASS .*and equal to the reference \S+ \(tp3\)$", log, re.M), \
        p.stdout + p.stderr + log
    assert re.search(r"^input_r1: tp3 ids equal the reference ", log, re.M)
    a = argv.read_text()
    assert "--tp3 --tp-row-base 0,120960 --tp-ab-mask 0xF --tp-ba-mask 0xF --tp3-json" in a, a


def test_tp3_ids_that_differ_from_the_reference_fail(tmp_path):
    p, log, out, argv = _tp3_real(tmp_path, run_ids="7\n9\n")
    assert p.returncode == 1 and re.search(r"^CTXTEST_FAIL input_r1: tp3 ids differ from the reference ", log, re.M), log
    assert not re.search(r"^CTXTEST_PASS", log, re.M)


def test_tp3_a_reference_for_another_prompt_is_refused_before_any_run(tmp_path):
    p, log, out, argv = _tp3_real(tmp_path, ref_prompt="1\n2\n")
    assert p.returncode == 1 and re.search(r"^CTXTEST_FAIL --tp3: \S+prompt_input\.txt differs from the reference's", log, re.M), log
    assert not argv.exists(), "a run went ahead"


def test_tp3_a_down_lane_stops_before_the_run(tmp_path):
    p, log, out, argv = _tp3_real(tmp_path, link_down=True)
    assert p.returncode == 1 and re.search(
        r"^CTXTEST_FAIL input_r1: tp3 link not up: JCTP3_LINK_DOWN die=B .*; run jc_tp3\.py relink ", log, re.M), log
    assert not argv.exists()


def test_tp3_jc_loops_own_refusal_is_named(tmp_path):
    p, log, out, argv = _tp3_real(tmp_path, loop_fail="JCLOOP_FAIL tp3: link latched die B diverge; ids=3")
    assert p.returncode == 1 and re.search(r"^CTXTEST_FAIL input_r1: tp3: link latched die B diverge; ids=3$", log, re.M), log
