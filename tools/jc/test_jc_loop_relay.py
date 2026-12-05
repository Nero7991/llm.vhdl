"""tools/jc/test_jc_loop_relay.py -- jc_loop.py --relay fast and --phase-log over jc_sim_broker
--loop (spec docs/superpowers/specs/2026-12-02-jc-host-relay-design.md). NO HARDWARE.

THE ORACLES:
  * ids: run_prompt over the same sim without --loop (as tools/jc/test_jc_loop.py), and the
    legacy relay over the same broker options; with --loop-drop-every the RESEND count too.
  * the critical path, read from the SIM BROKER'S OWN LOG (not from jc_loop's): between the
    die-B read that first shows a new OUT_COUNT and die A's NEXT_TOKEN write, and between the
    die-B read that shows a new drop and die A's CTRL RESEND write, fast sends NO other request.
    Legacy sends 3 or more (its relay) and 4 or more (its RESEND path).
TEETH: mutant copies of jc_loop.py (the fast path switched off; the relayed id taken from the
wrong register; the drain cross-check removed) must each fail a test here.
"""
import json, os, re, signal, subprocess, sys, tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gen_tok_loop_vec as GV  # noqa: E402

SCRATCH = os.path.expanduser("~/regress_scratch")
SCRIPT = os.path.join(HERE, "jc_loop.py")
NEXT_TOKEN_WR = "A loop wr32 0x20048"
RESEND_WR = re.compile(r"^A loop wr32 0x2000c val=0x4$")
B_COUNT_RD = re.compile(r"^B (loop rd32 0x20060|loop rd32 0x20018|rdn 0x20060 \d+)$")
FAST = ["--relay", "fast", "--resend-max", "1000"]
PROMPT, MAXN = [1, 2, 3], 9


@pytest.fixture(scope="module", autouse=True)
def build():
    r = subprocess.run(["make", "-C", os.path.join(GV.REPO, "server"), "run_prompt", "jc_sim_broker"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    os.makedirs(SCRATCH, exist_ok=True)


class Run:
    pass


def run(prompt, max_new, broker_extra=(), jc_args=(), script=SCRIPT, plog=False, pair=True):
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
            pl = os.path.join(work, "phase.jsonl")
            cmd = [sys.executable, script, "--sock", sock, "--die", "A", "--prompt", os.path.join(work, "p.txt"),
                   "--max-new", str(max_new), "--synthetic", "--ids-out", os.path.join(work, "ids.txt"),
                   "--timeout-s", "120"] + list(jc_args) + (["--phase-log", pl] if plog else [])
            if pair:
                cmd += ["--die2", "B"]
            env = dict(os.environ, PYTHONPATH=HERE + os.pathsep + os.environ.get("PYTHONPATH", ""))
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=300, env=env)
            o = Run()
            o.stdout = r.stdout + r.stderr
            lines = r.stdout.strip().splitlines()
            o.last = lines[-1] if lines else ""
            idf = os.path.join(work, "ids.txt")
            o.ids = [int(x) for x in open(idf).read().split()] if os.path.exists(idf) else None
            o.log = open(os.path.join(work, "b.log")).read().splitlines()
            o.phase = open(pl).read() if plog and os.path.exists(pl) else None
            return o
        finally:
            b.send_signal(signal.SIGTERM); b.wait(timeout=10)


_ref = {}


def ref(prompt, max_new):
    k = (tuple(prompt), max_new)
    if k not in _ref:
        with tempfile.TemporaryDirectory(dir=SCRATCH) as work:
            GV.write_programs(work)
            _ref[k], _ = GV.run_case(work, prompt, max_new, -1, True, None)
    return _ref[k]


def done(o, want):
    assert o.last.startswith("JCLOOP_DONE"), o.stdout
    assert o.ids == want, o.stdout


def pauses(o):
    return sum(1 for l in o.stdout.splitlines() if l.startswith("jc_loop: die B paused at position"))


def gaps(log, is_target):
    """For each target line, the number of broker requests logged between it and the last die-B
    count read before it (the read that can have shown the new id or drop)."""
    out, last = [], None
    for i, l in enumerate(log):
        if B_COUNT_RD.match(l):
            last = i
        elif is_target(l) and last is not None:
            out.append(i - last - 1)
    return out


def relay_gaps(log):
    return gaps(log, lambda l: l.startswith(NEXT_TOKEN_WR))


def resend_gaps(log):
    return gaps(log, lambda l: bool(RESEND_WR.match(l)))


def mutant(work, old, new):
    src = open(SCRIPT).read()
    assert src.count(old) == 1, old
    p = os.path.join(work, "jc_loop_mutant.py")
    open(p, "w").write(src.replace(old, new))
    return p


# ---------------------------------------------------------------- ids


def test_fast_pair_ids_equal_run_prompt_and_legacy():
    want = ref(PROMPT, MAXN)
    done(run(PROMPT, MAXN, jc_args=FAST), want)
    done(run(PROMPT, MAXN, jc_args=["--resend-max", "1000"]), want)


def test_fast_with_dropped_frames_resends_like_legacy_and_matches():
    """Every 3rd frame A sends is corrupted (resends included): both relays must recover every
    one, with the same number of RESENDs and the same ids."""
    want = ref(PROMPT, MAXN)
    f = run(PROMPT, MAXN, ["--loop-drop-every", "3"], FAST)
    g = run(PROMPT, MAXN, ["--loop-drop-every", "3"], ["--resend-max", "1000"])
    done(f, want); done(g, want)
    assert pauses(f) > 0 and pauses(f) == pauses(g), (pauses(f), pauses(g))
    # the end-of-run link line (both relays): every corrupted frame is a CRC fail and a RESEND
    for o in (f, g):
        m = re.search(r"^jc_loop: link A frames_sent (\d+) resends (\d+); B frames_good (\d+) crc_fails (\d+) "
                      r"seqpos_bad (\d+) link_downs (\d+)$", o.stdout, re.M)
        assert m, o.stdout
        sent, rs, good, crc, spb, dn = map(int, m.groups())
        assert crc == rs == pauses(o) and sent == good + crc and spb == 0 and dn == 0, m.group(0)
    # fast's pause lines carry the counter deltas: here every RESEND was needed (one CRC fail each)
    pl = [l for l in f.stdout.splitlines() if l.startswith("jc_loop: die B paused")]
    assert pl and all(re.search(r"\(crc_fails \+1 link_downs \+0 seqpos_bad \+0 frames_good \+\d+\)$", l)
                      for l in pl), pl


def test_fast_needs_a_pair():
    o = subprocess.run([sys.executable, SCRIPT, "--sock", "/nonexistent", "--die", "A", "--prompt", "/dev/null",
                        "--max-new", "1", "--synthetic", "--ids-out", "/dev/null", "--relay", "fast"],
                       capture_output=True, text=True)
    assert o.returncode == 2 and "--relay fast needs --die2" in o.stderr


# ---------------------------------------------------------------- the critical path


def test_fast_relays_with_no_request_between_seeing_the_id_and_next_token():
    o = run(PROMPT, MAXN, jc_args=FAST)
    done(o, ref(PROMPT, MAXN))
    g = relay_gaps(o.log)
    assert len(g) == MAXN and max(g) == 0, g


def test_fast_resends_with_no_request_between_seeing_the_drop_and_the_pulse():
    o = run(PROMPT, MAXN, ["--loop-drop-every", "3"], FAST)
    done(o, ref(PROMPT, MAXN))
    g = resend_gaps(o.log)
    assert len(g) == pauses(o) > 0 and max(g) <= 1, g      # 1: a NEXT_TOKEN in the same poll


def test_legacy_is_what_the_bounds_exclude():
    """The two bounds above discriminate: legacy's relay and RESEND paths break them."""
    o = run(PROMPT, MAXN, ["--loop-drop-every", "3"], ["--resend-max", "1000"])
    done(o, ref(PROMPT, MAXN))
    assert min(relay_gaps(o.log)) >= 3, relay_gaps(o.log)
    assert min(resend_gaps(o.log)) >= 4, resend_gaps(o.log)


# ---------------------------------------------------------------- teeth: mutants of jc_loop.py


def test_mutant_fast_path_off_fails_the_relay_bound():
    with tempfile.TemporaryDirectory(dir=SCRATCH) as w:
        p = mutant(w, 'fast = B is not None and getattr(a, "relay", "legacy") == "fast"', "fast = False")
        o = run(PROMPT, MAXN, jc_args=FAST, script=p)
        done(o, ref(PROMPT, MAXN))                       # still correct ids, only slow
        assert max(relay_gaps(o.log)) > 0, relay_gaps(o.log)


def test_mutant_wrong_register_is_caught():
    """Relaying the previous id instead of LAST_ARGMAX: the drain cross-check (or the ids)
    must catch it."""
    with tempfile.TemporaryDirectory(dir=SCRATCH) as w:
        p = mutant(w, "            tok = last\n", "            tok = sent[-1] if sent else last\n")
        o = run(PROMPT, MAXN, jc_args=FAST, script=p)
        assert not (o.last.startswith("JCLOOP_DONE") and o.ids == ref(PROMPT, MAXN)), o.stdout
        assert "relay mismatch" in o.last, o.last


def test_mutant_no_cross_check_still_fails_on_ids():
    """With the cross-check removed AND the wrong register, the ids differ from run_prompt's:
    the cross-check is a faster, louder net, not the only one."""
    with tempfile.TemporaryDirectory(dir=SCRATCH) as w:
        p = mutant(w, "            tok = last\n", "            tok = sent[-1] if sent else last\n")
        src = open(p).read().replace("        if ids[:k] != sent[:k]:\n", "        if False:\n")
        open(p, "w").write(src)
        o = run(PROMPT, MAXN, jc_args=FAST, script=p)
        assert o.ids != ref(PROMPT, MAXN), o.stdout


def test_mutant_resend_skipped_on_pause_hangs_out():
    """The fast loop must answer a drop: with its RESEND removed the run cannot finish."""
    with tempfile.TemporaryDirectory(dir=SCRATCH) as w:
        # the pause path's pulse (2026-12-02: the --resend-policy watchdog has its own, unused here)
        p = mutant(w, "                resend_fast(A)\n                A.br.event(\"resend\", pos=consumed)\n                # the",
                   "                pass\n                A.br.event(\"resend\", pos=consumed)\n                # the")
        o = run(PROMPT, MAXN, ["--loop-drop-every", "3"], FAST + ["--timeout-s", "5"], script=p)
        assert not o.last.startswith("JCLOOP_DONE"), o.stdout


# ---------------------------------------------------------------- --phase-log and its report


@pytest.mark.parametrize("relay", ["legacy", "fast"])
def test_phase_log_events_and_report(relay):
    o = run(PROMPT, MAXN, ["--loop-drop-every", "3"], ["--relay", relay, "--resend-max", "1000"], plog=True)
    done(o, ref(PROMPT, MAXN))
    rows = [json.loads(l) for l in o.phase.splitlines()]
    calls = [r for r in rows if "ev" not in r]
    evs = [r for r in rows if "ev" in r]
    # jc_loop's first request: the idle-power guard's ID read of die A's page (2026-12-04; 0x21000
    # falls in the sim's tok window, which answers 0: no page); before it, run_prompt's
    first = o.log.index("A loop rd32 0x21000")
    req = [l for l in o.log[first:] if re.match(r"^[AB] (loop (rd32|wr32)|rdn|wrn|rd32|wr32) ", l)]
    assert len(calls) == len(req), (len(calls), len(req))   # one phase line per request the broker saw
    assert sum(1 for e in evs if e["ev"] == "next_tok") == MAXN
    assert sum(1 for e in evs if e["ev"] == "resend") == pauses(o) > 0
    assert all(c["dt"] >= 0 for c in calls) and [c["call"] for c in calls] == list(range(1, len(calls) + 1))
    import phase_report as PR
    import io
    buf = io.StringIO()
    r = PR.report(calls, evs, fabric_ms=1.0, out=buf)
    txt = buf.getvalue()
    for k in ("PHASE_CALLS", "PHASE_TOKENS", "PHASE_MS_PER_TOKEN", "PHASE_RELAY_MS", "PHASE_RESEND_MS",
              "PHASE_HOST_MS"):
        assert re.search(r"^%s " % k, txt, re.M), txt
    assert r["tokens"] == MAXN and len(r["relay"]) == MAXN and len(r["resend"]) == pauses(o)


def test_no_phase_log_by_default():
    o = run(PROMPT, 3, jc_args=FAST)
    assert o.phase is None
    assert "--phase-log" not in o.stdout


# ---------------------------------------------------------------- RESEND answered WindowUnknown


@pytest.mark.parametrize("mode", ["lost", "ran"])
def test_fast_resend_window_unknown_is_pulsed_once_more(mode):
    """The broker cannot tell whether the first RESEND ran: fast pulses it again (spec section 5).
    `lost`: the second pulse is the one that recovers. `ran`: the second re-sends a frame B
    already holds, which B must refuse as SEQPOS_BAD, and the run still matches."""
    probe = run(PROMPT, MAXN, ["--loop-drop-every", "3"], FAST)
    ctrl = [l for l in probe.log if l.startswith("A loop wr32 0x2000c")]
    nth = 1 + next(i for i, l in enumerate(ctrl) if RESEND_WR.match(l))
    o = run(PROMPT, MAXN, ["--loop-drop-every", "3", "--fail-wr", "A:0x2000c:%d:%s" % (nth, mode)], FAST)
    done(o, ref(PROMPT, MAXN))
    assert "pulsed once more" in o.stdout, o.stdout
    m = re.search(r"seqpos_bad (\d+) link_downs", o.stdout)
    assert m and int(m.group(1)) == (1 if mode == "ran" else 0), o.stdout


def test_mutant_no_second_pulse_fails_the_lost_case():
    with tempfile.TemporaryDirectory(dir=SCRATCH) as w:
        p = mutant(w, '''              "refused by die B as SEQPOS_BAD)" % A.name)
        A.br.call(''', '''              "refused by die B as SEQPOS_BAD)" % A.name)
        raise RuntimeError("mutant: no second pulse")
        A.br.call(''')
        probe = run(PROMPT, MAXN, ["--loop-drop-every", "3"], FAST)
        ctrl = [l for l in probe.log if l.startswith("A loop wr32 0x2000c")]
        nth = 1 + next(i for i, l in enumerate(ctrl) if RESEND_WR.match(l))
        o = run(PROMPT, MAXN, ["--loop-drop-every", "3", "--fail-wr", "A:0x2000c:%d:lost" % nth],
                FAST + ["--timeout-s", "5"], script=p)
        assert not o.last.startswith("JCLOOP_DONE"), o.stdout
