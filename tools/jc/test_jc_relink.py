"""tools/jc/test_jc_relink.py -- the lane preflight in jc_loop.py and tools/jc/jc_relink.py
(check / relink), over jc_sim_broker --loop with --loop-link-dead (the 2026-12-03 state after a
bridge scan: GT PLL unlocked on both dies, LINK_STATUS A 0x5 B 0x705, every frame lost with no
counter moving, until an Aurora reset through LINK_CTRL). NO HARDWARE.

    python3 -m pytest -q tools/jc/test_jc_relink.py
"""
import os, re, subprocess, sys, tempfile, time
import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import jc_loop as L  # noqa: E402
import jc_relink as R  # noqa: E402
import test_jc_loop as TL  # noqa: E402
from test_jc_loop import build, loop_ids, ref_ids, done  # noqa: E402,F401  (build: module fixture)

RELINK = os.path.join(HERE, "jc_relink.py")
LS = 0x20000 + L.REG["LINK_STATUS"]
LC = 0x20000 + L.REG["LINK_CTRL"]
DEAD_LINE = ("JCLOOP_FAIL link not up: A=0x5 B=0x705 (A lacks PLL_LOCK; B lacks RX_UP|PLL_LOCK); "
             "run jc_bc_lane.sh relink")


def relink_cli(sock, *extra):
    return subprocess.run([sys.executable, RELINK] + list(extra[:1]) + ["--sock", sock] + list(extra[1:]),
                          capture_output=True, text=True, timeout=60)


def sentinel(out, prefix):
    m = [l for l in out.splitlines() if re.match(r"^%s( |$)" % prefix, l)]
    return m[-1] if m else None


class SimBroker:
    """jc_sim_broker --loop --loop-pair A,B with extra options, for register-level tests."""
    def __init__(s, extra):
        s.tmp = tempfile.TemporaryDirectory(dir=TL.SCRATCH)
        s.b, s.sock = TL.broker(s.tmp.name, ["--loop", "--loop-pair", "A,B"] + list(extra))

    def dies(s):
        """(A, B) on ONE new client connection (the sim broker serves one client at a time):
        call s.hang_up() before any other client (jc_relink.py, jc_loop.py) connects."""
        s.hang_up()
        s.br = L.Broker(s.sock)
        return L.Die(s.br, "A", 0x20000), L.Die(s.br, "B", 0x20000)

    def hang_up(s):
        br, s.br = getattr(s, "br", None), None
        if br is not None:
            br.f.close(); br.k.close()

    def log(s):
        return open(os.path.join(s.tmp.name, "b.log")).read()

    def close(s):
        s.hang_up()
        s.b.terminate(); s.b.wait(timeout=10); s.tmp.cleanup()


@pytest.fixture
def dead():
    sb = SimBroker(["--loop-link-dead", "0"])
    yield sb
    sb.close()


# ---------------------------------------------------------------- the verdict

def test_verdict_masks_sender_0xd_receiver_0xf_and_ignores_sticky_bits():
    assert L.link_verdict("A", 0xD, "B", 0xF) == (True, "A=0xd B=0xf")
    assert L.link_verdict("A", 0xF, "B", 0x70F)[0] is True          # sticky PAUSED|BAD|DOWN: not the verdict
    ok, t = L.link_verdict("A", 0x5, "B", 0x705)
    assert not ok and t == "A=0x5 B=0x705 (A lacks PLL_LOCK; B lacks RX_UP|PLL_LOCK)"
    assert L.link_verdict("A", 0xD, "B", 0xD) == (False, "A=0xd B=0xd (B lacks RX_UP)")
    assert L.link_verdict("A", 0x9, "B", 0xF) == (False, "A=0x9 B=0xf (A lacks GTG_LOCK)")
    assert L.link_verdict("B", 0xC, "A", 0xF) == (False, "B=0xc A=0xf (B lacks TX_UP)")   # swapped roles


# ---------------------------------------------------------------- the sim's lane model

def test_sim_reads_silicons_values(dead):
    A, B = dead.dies()
    assert (A.rd("LINK_STATUS"), B.rd("LINK_STATUS")) == (0x5, 0x705)
    sb = SimBroker([])
    try:
        A, B = sb.dies()
        assert (A.rd("LINK_STATUS"), B.rd("LINK_STATUS")) == (0xD, 0xF)
    finally:
        sb.close()


# ---------------------------------------------------------------- the jc_loop preflight

def test_pair_on_a_dead_lane_is_refused_by_name_before_any_write():
    o = loop_ids([1, 2, 3], 5, True, ["--loop-link-dead", "0"], timeout_s=60)
    assert o.last == DEAD_LINE, o.stdout
    assert o.ids is None and o.wall < 10, o.stdout
    tail = o.log[o.log.index("A loop rd32 0x20080"):]
    assert not re.search(r"^[AB] (loop wr32|wrn)", tail, re.M), "jc_loop wrote after refusing:\n" + tail
    assert re.findall(r"^[AB] loop rd32 \S+", tail, re.M) == ["A loop rd32 0x20080", "B loop rd32 0x20080"]


def test_pair_exit_status_is_1_on_refusal(dead):
    p = subprocess.run([sys.executable, os.path.join(HERE, "jc_loop.py"), "--sock", dead.sock, "--die", "A",
                        "--die2", "B", "--prompt", os.devnull, "--max-new", "1", "--synthetic",
                        "--ids-out", os.path.join(dead.tmp.name, "ids.txt")], capture_output=True, text=True, timeout=60)
    assert p.returncode == 1 and p.stdout.strip().splitlines()[-1] == DEAD_LINE, p.stdout + p.stderr


def test_single_die_on_a_dead_lane_is_not_refused():
    # the broker's pair lane is dead (as after a bridge scan); a die-A-only run never uses it
    o = loop_ids([1, 2, 3], 5, False, ["--loop-pair", "A,B", "--loop-link-dead", "0"])
    done(o, ref_ids([1, 2, 3], 5, False))
    assert "link preflight" not in o.stdout and not re.search(r"^A loop rd32 0x20080", o.log, re.M)


def test_attribution_without_the_preflight_a_dead_lane_is_only_a_timeout():
    """The control: the same dead lane with --no-link-preflight runs into the lane and fails on
    the timeout, naming nothing. So the sim really blocks frames, and the named refusal is the
    preflight's doing."""
    o = loop_ids([1, 2, 3], 5, True, ["--loop-link-dead", "0"], ["--no-link-preflight"], timeout_s=3)
    assert o.last.startswith("JCLOOP_FAIL") and "timeout" in o.last and "link not up" not in o.last, o.stdout


def test_mutant_preflight_without_pll_lock_lets_a_dead_lane_through(monkeypatch):
    # teeth: with PLL_LOCK dropped from both masks the 2026-12-03 values pass the verdict
    monkeypatch.setattr(L, "LINK_NEED_TX", 0x5)
    monkeypatch.setattr(L, "LINK_NEED_RX", 0x5)
    assert L.link_verdict("A", 0x5, "B", 0x705)[0] is True


def test_mutant_preflight_wanting_rx_on_the_sender_refuses_a_good_lane():
    sb = SimBroker([])
    try:
        A, B = sb.dies()
        assert L.link_preflight(A, B) is None
        old = L.LINK_NEED_TX
        try:
            L.LINK_NEED_TX = 0xF                      # the mutant: die A has no RX lane on silicon
            assert L.link_preflight(A, B).startswith("JCLOOP_FAIL link not up: A=0xd B=0xf (A lacks RX_UP)")
        finally:
            L.LINK_NEED_TX = old
    finally:
        sb.close()


# ---------------------------------------------------------------- jc_relink.py

def test_check_names_a_dead_lane_and_relink_brings_it_back_then_the_pair_runs():
    def relink_then_check(sock):
        c0 = relink_cli(sock, "check")
        r = relink_cli(sock, "relink")
        c1 = relink_cli(sock, "check")
        return c0, r, c1
    o = loop_ids([1, 2, 3], 5, True, ["--loop-link-dead", "0"], before=lambda s: RES.append(relink_then_check(s)))
    c0, r, c1 = RES.pop()
    assert c0.returncode == 1 and sentinel(c0.stdout, "JCLINK_DOWN") == \
        "JCLINK_DOWN A=0x5 B=0x705 (A lacks PLL_LOCK; B lacks RX_UP|PLL_LOCK)", c0.stdout
    assert r.returncode == 0 and re.match(r"^JCRELINK_DONE A=0xd B=0x70f after=\d+\.\ds$",
                                          sentinel(r.stdout, "JCRELINK_DONE") or ""), r.stdout + r.stderr
    assert c1.returncode == 0 and sentinel(c1.stdout, "JCLINK_OK") == "JCLINK_OK A=0xd B=0x70f", c1.stdout
    done(o, ref_ids([1, 2, 3], 5, True))


RES = []


def test_relink_preserves_tx_polarity_and_other_bits(dead):
    A, B = dead.dies()
    A.wr("LINK_CTRL", 0x104)                         # bit 2 TX polarity plus an unrelated bit
    B.wr("LINK_CTRL", 0x0)
    dead.hang_up()
    r = relink_cli(dead.sock, "relink")
    assert r.returncode == 0, r.stdout + r.stderr
    A, B = dead.dies()
    assert (A.rd("LINK_CTRL"), B.rd("LINK_CTRL")) == (0x104, 0)
    writes = re.findall(r"^([AB]) loop wr32 0x2007c val=(\S+)", dead.log(), re.M)
    assert writes == [("A", "0x104"), ("B", "0x0"),
                      ("A", "0x107"), ("B", "0x3"), ("A", "0x105"), ("B", "0x1"), ("A", "0x104"), ("B", "0x0")], writes


def test_relink_fails_loudly_when_the_lane_does_not_return():
    sb = SimBroker(["--loop-link-dead", "stuck"])
    try:
        t0 = time.time()
        r = relink_cli(sb.sock, "relink", "--wait-s", "1")
        line = sentinel(r.stdout, "JCRELINK_FAIL")
        assert r.returncode == 1 and line == "JCRELINK_FAIL link did not return in 1 s: A=0x5 B=0x705 " \
            "(A lacks PLL_LOCK; B lacks RX_UP|PLL_LOCK)", r.stdout
        assert time.time() - t0 < 15
        A, B = sb.dies()
        assert (A.rd("LINK_CTRL"), B.rd("LINK_CTRL")) == (0, 0)   # released
    finally:
        sb.close()


def test_relink_polls_until_the_lane_is_up():
    sb = SimBroker(["--loop-link-dead", "12"])        # down for 12 more reads per die after the reset
    try:
        r = relink_cli(sb.sock, "relink")
        assert r.returncode == 0 and sentinel(r.stdout, "JCRELINK_DONE"), r.stdout
        polls = re.findall(r"^A loop rd32 0x20080", sb.log(), re.M)
        assert len(polls) >= 13, len(polls)
    finally:
        sb.close()


def test_mutant_relink_without_pma_init_does_not_restore(monkeypatch):
    """Teeth for the sequence (and for the sim's model of it): with the pma_init step left out
    (LINK_CTRL 1, 1, 0) the lane stays down and relink fails."""
    sb = SimBroker(["--loop-link-dead", "0"])
    try:
        monkeypatch.setattr(R, "RESET_BOTH", 1)
        monkeypatch.setattr(R, "HOLD_BOTH_S", 0.0)
        monkeypatch.setattr(R, "HOLD_PB_S", 0.0)
        ok, line = R.relink(*sb.dies(), wait_s=0.5, say=lambda m: None)
        assert not ok and line.startswith("JCRELINK_FAIL link did not return"), line
    finally:
        sb.close()


class FakeDie:
    def __init__(s, name, status=0, ident=L.ID_MAGIC, ctrl=0, ls=0xF, fail_on=None):
        s.name, s.base, s.writes = name, 0x20000, []
        s.regs = dict(ID=ident, STATUS=status, LINK_CTRL=ctrl, LINK_STATUS=ls)
        s.fail_on = fail_on

    def rd(s, reg):
        return s.regs[reg]

    def wr(s, reg, val):
        if s.fail_on is not None and len(s.writes) == s.fail_on:
            s.writes.append(("FAIL", val))
            s.fail_on = None
            raise RuntimeError("broker: injected")
        s.writes.append((reg, val))
        s.regs[reg] = val


def test_relink_refuses_a_running_loop_and_a_missing_loop_writing_nothing():
    A, B = FakeDie("A"), FakeDie("B", status=1)
    ok, line = R.relink(A, B, sleep=lambda s: None, say=lambda m: None)
    assert not ok and "die B is running a loop" in line and A.writes == B.writes == []
    A, B = FakeDie("A", ident=0), FakeDie("B")
    ok, line = R.relink(A, B, sleep=lambda s: None, say=lambda m: None)
    assert not ok and "die A: no tok_loop" in line and A.writes == B.writes == []
    A, B = FakeDie("A", ls=0xD), FakeDie("B", status=1)
    ok, line = R.relink(A, B, force=True, sleep=lambda s: None, say=lambda m: None)
    assert ok and line.startswith("JCRELINK_DONE A=0xd B=0xf"), line


def test_a_failed_write_mid_sequence_still_releases_the_reset():
    A, B = FakeDie("A", ctrl=4), FakeDie("B", fail_on=1)     # B's second write (the reset_pb step) fails
    with pytest.raises(RuntimeError):
        R.relink(A, B, sleep=lambda s: None, say=lambda m: None)
    assert A.regs["LINK_CTRL"] == 4 and B.regs["LINK_CTRL"] == 0, (A.writes, B.writes)
    assert A.writes[-1] == ("LINK_CTRL", 4) and B.writes[-1] == ("LINK_CTRL", 0)


def test_relink_cli_without_a_broker_fails_with_the_sentinel(tmp_path):
    r = relink_cli(str(tmp_path / "none.sock"), "relink")
    assert r.returncode == 1 and sentinel(r.stdout, "JCRELINK_FAIL"), r.stdout
    c = relink_cli(str(tmp_path / "none.sock"), "check")
    assert c.returncode == 1 and sentinel(c.stdout, "JCLINK_ERR") and not sentinel(c.stdout, "JCLINK_DOWN")
