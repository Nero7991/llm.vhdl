"""tools/jc/test_jc_loop_linkdown.py -- jc_loop.py --resend-policy needed over jc_sim_broker --loop
(docs/debugging/2026-12-02_jc-lane-linkdown-analysis.md). NO HARDWARE.

THE ORACLES: the ids from run_prompt over the same sim without --loop (as test_jc_loop_relay.py),
and the counters the sim's die B model keeps (FRAMES_GOOD, SEQPOS_BAD, LINK_DOWNS) read from
jc_loop's own end-of-run `link` line, which reads them from the model, not from jc_loop state.
The three lane faults the sim injects:
  --loop-down-every K     a link-down on B right after every Kth good frame, nothing lost
                          (silicon's common case: the lane falls between frames)
  --loop-swallow-every K  every Kth frame A sends is lost to a link-down (B counts the down)
  --loop-lose-silent N    A's Nth frame is lost with no counter moving
TEETH: mutant copies of jc_loop.py (the bound ignored, the bound one low, the watchdog removed)
must each fail a test here; a mutation that survives is reported by name in the record.
"""
import os, re, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from test_jc_loop_relay import (build, run, ref, done, pauses, mutant, SCRATCH, SCRIPT,  # noqa: E402,F401
                                PROMPT, MAXN, FAST)

NEEDED = FAST + ["--resend-policy", "needed"]
LINK = re.compile(r"^jc_loop: link A frames_sent (\d+) resends (\d+); B frames_good (\d+) crc_fails (\d+) "
                  r"seqpos_bad (\d+) link_downs (\d+)$", re.M)


def link(o):
    m = LINK.search(o.stdout)
    assert m, o.stdout
    return dict(zip(("sent", "resends", "good", "crc", "spb", "downs"), map(int, m.groups())))


def skips(o):
    return sum(1 for l in o.stdout.splitlines() if "with every frame held" in l)


def test_harmless_downs_always_resend_duplicates():
    """Today's policy: every link-down between frames costs a RESEND that B refuses (SEQPOS_BAD)."""
    o = run(PROMPT, MAXN, ["--loop-down-every", "2"], FAST)
    done(o, ref(PROMPT, MAXN))
    c = link(o)
    assert c["downs"] > 0 and c["resends"] == pauses(o) == c["downs"], c
    assert c["spb"] == c["resends"], c                 # every one a duplicate


def test_harmless_downs_needed_skips_every_resend():
    o = run(PROMPT, MAXN, ["--loop-down-every", "2"], NEEDED)
    done(o, ref(PROMPT, MAXN))
    c = link(o)
    assert c["downs"] > 0 and skips(o) == c["downs"], (c, skips(o))
    assert c["resends"] == 0 and c["spb"] == 0 and c["sent"] == c["good"], c


def test_swallowed_frames_needed_still_recovers():
    """A down that loses the frame in flight leaves FRAMES_GOOD below the bound: the RESEND is
    sent, as before, and every one is needed (no duplicate)."""
    o = run(PROMPT, MAXN, ["--loop-swallow-every", "3"], NEEDED)
    done(o, ref(PROMPT, MAXN))
    c = link(o)
    assert c["downs"] > 0 and c["resends"] == c["downs"] and c["spb"] == 0 and skips(o) == 0, c


def test_crc_fail_is_answered_at_once_under_needed():
    o = run(PROMPT, MAXN, ["--loop-drop-every", "3"], NEEDED)
    done(o, ref(PROMPT, MAXN))
    c = link(o)
    assert c["crc"] > 0 and c["resends"] == c["crc"] == pauses(o) and skips(o) == 0, c


def test_silent_loss_hangs_today_and_the_watchdog_recovers_it():
    """No counter moves, so no pause: `always` never RESENDs (the latent hang the lane's own
    later falls hide on silicon); `needed` RESENDs once the hold expires."""
    o = run(PROMPT, MAXN, ["--loop-lose-silent", "2"], FAST + ["--timeout-s", "5"])
    assert not o.last.startswith("JCLOOP_DONE"), o.stdout
    o = run(PROMPT, MAXN, ["--loop-lose-silent", "2"], NEEDED + ["--resend-hold-s", "0.3"])
    done(o, ref(PROMPT, MAXN))
    c = link(o)
    assert c["resends"] == 1 and "no counter moving" in o.stdout and c["downs"] == 0, c


def test_needed_refused_without_fast():
    o = subprocess.run([sys.executable, SCRIPT, "--sock", "/nonexistent", "--die", "A", "--die2", "B",
                        "--prompt", "/dev/null", "--max-new", "1", "--synthetic", "--ids-out", "/dev/null",
                        "--resend-policy", "needed"], capture_output=True, text=True)
    assert o.returncode == 2 and "--resend-policy needed runs on --relay fast only" in o.stderr, o.stderr


# ---------------------------------------------------------------- teeth


def _mut(old, new, broker, args):
    with tempfile.TemporaryDirectory(dir=SCRATCH) as w:
        p = mutant(w, old, new)
        return run(PROMPT, MAXN, broker, args + ["--timeout-s", "5"], script=p)


def test_mutant_bound_ignored_hangs_on_a_swallowed_frame():
    o = _mut("if needed and not crc_rose and good >= bound:", "if needed and not crc_rose:",
             ["--loop-swallow-every", "3"], NEEDED + ["--resend-hold-s", "100"])
    assert not o.last.startswith("JCLOOP_DONE"), o.stdout


def test_mutant_bound_one_low_hangs_on_a_swallowed_frame():
    o = _mut("bound = min(credit + 1, plen + relayed)", "bound = min(credit + 1, plen + relayed) - 1",
             ["--loop-swallow-every", "3"], NEEDED + ["--resend-hold-s", "100"])
    assert not o.last.startswith("JCLOOP_DONE"), o.stdout


def test_mutant_bound_one_high_resends_duplicates():
    """One high is the safe direction (it only skips less): the harmless-down case must see it."""
    o = _mut("bound = min(credit + 1, plen + relayed)", "bound = min(credit + 2, plen + relayed + 1)",
             ["--loop-down-every", "2"], NEEDED)
    done(o, ref(PROMPT, MAXN))
    assert link(o)["resends"] > 0, o.stdout


def test_mutant_watchdog_removed_hangs_on_a_silent_loss():
    o = _mut("elif good < bound and time.time() - wd_t >= hold:", "elif False:",
             ["--loop-lose-silent", "2"], NEEDED + ["--resend-hold-s", "0.3"])
    assert not o.last.startswith("JCLOOP_DONE"), o.stdout
