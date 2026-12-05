"""tools/jc/test_jc_loop_continue.py -- jc_loop.py --continue-at over jc_sim_broker --loop
--loop-continue (server/tests/jc_sim_loop.c's model of rtl/tok_loop's CONTINUE generic).

ORACLE: a turn run as --continue-at S with only the delta must give the ids of run_prompt's FULL
--seq-reset run of the concatenated sequence over a fresh broker without the loop model (the
same reference tools/jc/gen_tok_loop_cont_vec.py gives the GHDL bench). Teeth: a delta without
its leading last-generated id, or continued at the wrong position, must not match / must be
refused. NO HARDWARE: the sim broker only; scratch under ~/regress_scratch.

THE REZERO (pcont review C1, 2026-12-04). hw/jc/host/jc_bc_lane.sh rezero stops the broker,
zeroes the GDN state in HBM over USER4 (no seam write: no position moves) and starts a new
broker. It is modelled here as it happens on a card: jc_sim_broker's `sim_zero` on each die (the
state chain reset, positions kept) and `sim_restart` (a new broker identity, the dies keep their
state). The card cannot see it (RUN_COUNT, SEQ_POS, TOK_POS and HOST_WROTE are all unchanged);
jc_loop refuses it on --expect-broker, and the rezero itself now ends with a SEQ_RESET
(tools/jc/jc_relink.py seqreset), which the card refuses on by position."""
import os, re, signal, subprocess, sys, tempfile
import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gen_tok_loop_vec as GV  # noqa: E402
import jc_loop as L  # noqa: E402

SCRATCH = os.path.expanduser("~/regress_scratch")
P1 = [1, 2, 3]
JC_LOOP = os.environ.get("JC_LOOP_UNDER_TEST", os.path.join(HERE, "jc_loop.py"))
RUNS_RE = r"^JCLOOP_RUNS A=(\d+)(?: B=(\d+))? tag=(0x[0-9a-f]{8}|none) broker=(\d+-[0-9a-f]{16}|none)$"


def held_args(runs):
    """--expect-runs/--expect-tag/--expect-broker from a JCLOOP_RUNS line (the server's use)."""
    m = re.match(RUNS_RE, runs or "")
    assert m, runs
    counts = ",".join(x for x in m.groups()[:2] if x is not None)
    return ["--expect-runs", counts, "--expect-tag", m.group(3), "--expect-broker", m.group(4)]


@pytest.fixture(scope="module", autouse=True)
def build():
    r = subprocess.run(["make", "-C", GV.SERVER, "run_prompt", "jc_sim_broker"], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    os.makedirs(SCRATCH, exist_ok=True)


def ref_ids(prompt, max_new, pair):
    with tempfile.TemporaryDirectory(dir=SCRATCH) as work:
        GV.write_programs(work)
        ids, _ = GV.run_case(work, prompt, max_new, -1, pair, None)
        return ids


class Card:
    """One sim broker (the dies' state lives across clients, as a card's does) and jc_loop runs
    against it, each a fresh client."""

    def __init__(s, work, pair, cont=True):
        s.work, s.pair = work, pair
        GV.write_programs(work)
        s.sock = os.path.join(work, "s.sock")
        extra = ["--loop"] + (["--loop-continue"] if cont else []) + (["--loop-pair", "A,B"] if pair else [])
        s.b = subprocess.Popen([GV.BROKER, s.sock, os.path.join(work, "b.log"), "--kv-maxpos", "16384",
                                "--dies", "A,B"] + extra, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        line = s.b.stdout.readline()
        assert line.startswith("JCSIMBROKER_READY"), line + s.b.stderr.read()
        args = [GV.RUN_PROMPT, "--jc", s.sock, "--jc-die", "A", "--prompt", "o.txt", "--v2", "--seq-reset",
                "--dtbl", "a.dtbl", "--rel", "a.rel", "--manifest", GV.MAN_A, "--max-new", "1",
                "--stop", "-1", "--ids-out", "open.txt", "--open-only"]
        if pair:
            args += ["--jc-die2", "B", "--dtbl2", "b.dtbl", "--rel2", "b.rel", "--manifest2", GV.MAN_B]
        open(os.path.join(work, "o.txt"), "w").write("1\n")
        r = subprocess.run(args, cwd=work, capture_output=True, text=True, timeout=300)
        assert r.returncode == 0, r.stdout + r.stderr
        s.n = 0

    def loop(s, prompt, max_new, extra=()):
        s.n += 1
        pf = os.path.join(s.work, "p%d.txt" % s.n)
        idf = os.path.join(s.work, "ids%d.txt" % s.n)
        open(pf, "w").write(" ".join(map(str, prompt)) + "\n")
        cmd = [sys.executable, JC_LOOP, "--sock", s.sock, "--die", "A",
               "--prompt", pf, "--max-new", str(max_new), "--synthetic", "--ids-out", idf,
               "--timeout-s", "300"] + list(extra)
        if s.pair:
            cmd += ["--die2", "B"]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
        out = r.stdout + r.stderr
        last = r.stdout.strip().splitlines()[-1] if r.stdout.strip() else ""
        ids = [int(x) for x in open(idf).read().split()] if os.path.exists(idf) else None
        runs = [l for l in r.stdout.splitlines() if l.startswith("JCLOOP_RUNS ")]
        return last, ids, out, (runs[-1] if runs else None)

    def dies(s):
        return ["A", "B"] if s.pair else ["A"]

    def rezero(s):
        """jc_bc_lane.sh rezero as a card sees it: the GDN state zeroed over USER4 on each die (no
        seam write, no position moved) and a new broker process; the dies keep everything else."""
        br = L.Broker(s.sock)
        for d in s.dies():
            assert br.raw({"die": d, "op": "sim_zero"}).get("ok")
        assert br.raw({"op": "sim_restart"}).get("ok")
        br.f.close(); br.k.close()

    def host_write(s, dies=None):
        """A host-path client (run_prompt) writes the seams: N_STEP 1, which moves no position."""
        br = L.Broker(s.sock)
        for d in dies or s.dies():
            br.call({"die": d, "op": "wr32", "off": 0xE024, "val": 1})
        br.f.close(); br.k.close()

    def close(s):
        s.b.send_signal(signal.SIGTERM)
        s.b.wait(timeout=10)


@pytest.fixture
def work():
    with tempfile.TemporaryDirectory(dir=SCRATCH) as d:
        yield d


def turns(card, relay=()):
    """Three turns: a START, then two --continue-at. Returns [(held_before, delta, ids)]."""
    last, ids1, out, runs = card.loop(P1, 5, relay)
    assert last.startswith("JCLOOP_DONE"), out
    held = P1 + ids1[:-1]
    d2 = [ids1[-1], 11, 12]
    last, ids2, out, runs2 = card.loop(d2, 4, ["--continue-at", str(len(held))] + list(relay))
    assert last.startswith("JCLOOP_DONE"), out
    f2 = held + d2
    held2 = f2 + ids2[:-1]
    d3 = [ids2[-1], 21, 22, 23]
    last, ids3, out, _ = card.loop(d3, 3, ["--continue-at", str(len(held2))] + list(relay))
    assert last.startswith("JCLOOP_DONE"), out
    return [(f2, ids2), (held2 + d3, ids3)], (runs, runs2)


@pytest.mark.parametrize("pair,relay", [(True, ()), (True, ("--relay", "fast")), (False, ())],
                         ids=["pair-legacy", "pair-fast", "single"])
def test_continuation_equals_a_full_run_of_the_concatenation(work, pair, relay):
    card = Card(work, pair)
    try:
        got, (runs1, runs2) = turns(card, relay)
    finally:
        card.close()
    for full, ids in got:
        assert ids == ref_ids(full, len(ids), pair), (len(full), ids)
    m1, m2 = re.match(RUNS_RE, runs1 or ""), re.match(RUNS_RE, runs2 or "")
    assert m1 and m2, (runs1, runs2)
    want = ("1", "1") if pair else ("1", None)
    assert m1.groups()[:2] == want and m2.groups()[:2] == tuple(x and "2" for x in want), (runs1, runs2)
    # each START latched its own fresh tag; both runs on one broker
    assert m1.group(3) != "none" and m2.group(3) != "none" and m1.group(3) != m2.group(3), (runs1, runs2)
    assert m1.group(4) != "none" and m1.group(4) == m2.group(4), (runs1, runs2)


def test_teeth_a_delta_without_its_leading_last_id_differs(work):
    # the mutant the server must not make: skip the last generated id (never fed) in the delta
    card = Card(work, True)
    try:
        last, ids1, out, _ = card.loop(P1, 5)
        held = P1 + ids1[:-1]
        last, bad, out, _ = card.loop([11, 12], 4, ["--continue-at", str(len(held))])
        assert last.startswith("JCLOOP_DONE"), out
    finally:
        card.close()
    assert bad != ref_ids(held + [ids1[-1], 11, 12], 4, True)


def test_wrong_position_is_refused_and_leaves_the_state_intact(work):
    card = Card(work, True)
    try:
        last, ids1, out, _ = card.loop(P1, 5)
        held = P1 + ids1[:-1]
        d2 = [ids1[-1], 11, 12]
        for at in (len(held) + 1, len(held) - 1):
            last, ids, out, _ = card.loop(d2, 4, ["--continue-at", str(at)])
            assert last.startswith("JCLOOP_FAIL") and "CONT_REFUSED" in last, out
            assert "not started" in last, out          # B refused first: A was never started
        last, ids2, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held))])
        assert last.startswith("JCLOOP_DONE"), out
    finally:
        card.close()
    assert ids2 == ref_ids(held + d2, 4, True)


def test_old_bitstream_is_refused_before_any_write(work):
    card = Card(work, True, cont=False)
    try:
        last, ids1, out, runs = card.loop(P1, 5)
        assert last.startswith("JCLOOP_DONE") and runs is None, out     # VERSION 1: no JCLOOP_RUNS
        last, ids, out, _ = card.loop([ids1[-1], 11], 2, ["--continue-at", "7"])
    finally:
        card.close()
    assert last.startswith("JCLOOP_FAIL --continue-at 7: die A tok_loop VERSION 1 has no CONTINUE"), out


def test_expect_runs_refuses_after_another_start(work):
    card = Card(work, True)
    try:
        last, ids1, out, runs = card.loop(P1, 5)
        assert re.match(r"^JCLOOP_RUNS A=1 B=1 tag=0x", runs or ""), runs
        held = P1 + ids1[:-1]
        d2 = [ids1[-1], 11, 12]
        last, ids, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held)), "--expect-runs", "2,2"])
        assert last.startswith("JCLOOP_FAIL") and "RUN_COUNT 1, expected 2" in last, out
        last, ids2, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held)), "--expect-runs", "1,1"])
        assert last.startswith("JCLOOP_DONE"), out
    finally:
        card.close()
    assert ids2 == ref_ids(held + d2, 4, True)


def test_a_real_rezero_is_refused_on_the_broker_identity(work):
    """C1: the rezero moves nothing the card checks. The continue with every expectation the
    server passes must be refused before any write; the right continue after a START matches."""
    card = Card(work, True)
    try:
        last, ids1, out, runs = card.loop(P1, 5)
        assert last.startswith("JCLOOP_DONE"), out
        held = P1 + ids1[:-1]
        d2 = [ids1[-1], 11, 12]
        card.rezero()
        last, ids, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held))] + held_args(runs))
        assert last.startswith("JCLOOP_FAIL") and "broker changed" in last and "nothing was written" in last, out
        # the same continue run AFTER a fresh START is accepted and matches the full run
        last, ids1b, out, runs = card.loop(P1, 5)
        assert ids1b == ids1, (ids1b, ids1)
        last, ids2, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held))] + held_args(runs))
        assert last.startswith("JCLOOP_DONE"), out
    finally:
        card.close()
    assert ids2 == ref_ids(held + d2, 4, True)


def test_teeth_the_card_alone_does_not_see_a_rezero(work):
    """Why the host check exists: without --expect-broker the zeroed state is continued at
    positions that still match, and the ids are not the full run's (the hole C1 named)."""
    card = Card(work, True)
    try:
        last, ids1, out, runs = card.loop(P1, 5)
        held = P1 + ids1[:-1]
        d2 = [ids1[-1], 11, 12]
        card.rezero()
        a = held_args(runs)
        last, ids, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held))] + a[:4])
        assert last.startswith("JCLOOP_DONE"), out
    finally:
        card.close()
    assert ids != ref_ids(held + d2, 4, True)


def test_a_broker_restart_that_keeps_the_card_is_refused(work):
    card = Card(work, True)
    try:
        last, ids1, out, runs = card.loop(P1, 5)
        held = P1 + ids1[:-1]
        br = L.Broker(card.sock)
        assert br.raw({"op": "sim_restart"}).get("ok")
        br.f.close(); br.k.close()
        last, ids, out, _ = card.loop([ids1[-1], 11], 2, ["--continue-at", str(len(held))] + held_args(runs))
    finally:
        card.close()
    assert last.startswith("JCLOOP_FAIL") and "broker changed" in last, out


def test_run_tag_refuses_an_aliased_run_count(work):
    """M1: a reset (reload) and exactly as many STARTs by another client bring RUN_COUNT back to
    the held value; RUN_TAG does not alias (each START latches its own random tag)."""
    card = Card(work, True)
    try:
        last, ids1, out, runs = card.loop(P1, 5)
        held = P1 + ids1[:-1]
        a = held_args(runs)
        last, _, out, runs2 = card.loop([7, 8, 9], 5)          # another client's START
        a2 = held_args(runs2)
        aliased = a[:1] + [a2[1]] + a[2:]                       # its RUN_COUNT, our tag and broker
        last, ids, out, _ = card.loop([ids1[-1], 11], 2, ["--continue-at", str(len(held))] + aliased)
    finally:
        card.close()
    assert last.startswith("JCLOOP_FAIL") and "RUN_TAG" in last and "nothing was written" in last, out


def test_a_host_path_write_is_refused_by_the_card(work):
    """M2: run_prompt over the host path writes the seams and moves no position: the dies refuse
    on HOST_WROTE (die B first: die A is never started), and a START clears it."""
    card = Card(work, True)
    try:
        last, ids1, out, runs = card.loop(P1, 5)
        held = P1 + ids1[:-1]
        d2 = [ids1[-1], 11, 12]
        card.host_write()
        last, ids, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held))] + held_args(runs))
        assert last.startswith("JCLOOP_FAIL") and "CONT_REFUSED" in last and "not started" in last, out
        last, ids1b, out, runs = card.loop(P1, 5)
        last, ids2, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held))] + held_args(runs))
        assert last.startswith("JCLOOP_DONE"), out
    finally:
        card.close()
    assert ids2 == ref_ids(held + d2, 4, True)


def test_a_host_path_write_to_die_a_only_aborts_die_b(work):
    """M2, one-sided: only die A's seam was written. B accepts and waits for frames; A refuses;
    the pair is one unit, so B is ABORTed, and neither seam moved (the next continue on both,
    after a START, still matches)."""
    card = Card(work, True)
    try:
        last, ids1, out, runs = card.loop(P1, 5)
        held = P1 + ids1[:-1]
        d2 = [ids1[-1], 11, 12]
        card.host_write(["A"])
        last, ids, out, _ = card.loop(d2, 4, ["--continue-at", str(len(held))] + held_args(runs))
        assert last.startswith("JCLOOP_FAIL") and "CONT_REFUSED" in last, out
    finally:
        card.close()
