"""hw/jc/host/jc_pwr.py against a fake broker on a Unix socket that models both dies' idle-power
pages (rtl/jc_pwr_ctl.vhd's register map) and their token loops' STATUS. No board, no hardware.

    python3 -m pytest -q hw/jc/host/test_jc_pwr.py
"""
import json, os, re, socket, subprocess, sys, tempfile, threading

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "jc_pwr.py")
sys.path.insert(0, HERE)
import jc_pwr as P  # noqa: E402

PG = 0x21000
KEYV = 0x5057
TL_ID, TL_ST = 0x20000, 0x20010
CAPS = 29 | (5 << 8) | (1 << 16) | (2 << 17) | (30 << 20)
S_AWAKE, S_DRAIN, S_ASLEEP, S_RUN = 0, 1, 3, 5


class Die:
    """One die's page, as the controller presents it to a host that polls (not cycle-exact):
    a SLEEP spends `entry_polls` STATUS reads in DRAIN, then ASLEEP or (refuse_cause) back to
    AWAKE with ENTRY_REFUSED; a WAKE spends `wake_polls` reads in RUN, then AWAKE (or stays
    ASLEEP with WAKE_REFUSED when wake_refuse)."""
    def __init__(s, name):
        s.name = name
        s.id, s.caps = 0x50575243, CAPS
        s.cfg = 1                           # NEVER_SLEEP from configuration
        s.st, s.refused, s.dirty, s.wref, s.monerr = S_AWAKE, 0, 0, 0, 0
        s.cause = 0
        s.n_ent = s.n_ref = s.n_wake = 0
        s.loop = 0                          # tok STATUS[1:0]: 0 IDLE, 1 RUN, 2 STOPPED
        s.tl_id = 0x544C5031
        s.entry_polls, s.wake_polls, s.cnt = 3, 2, 0
        s.refuse_cause = 0                  # cause bits the next entry refuses with (bit 8 = LOOP)
        s.dirty_on_wake = 0
        s.wake_refuse = 0
        s.mon_a = [(1 << 29) - 1]
        s.mon_c = [(1 << 5) - 1]
        s.mi = 0
        s.on_asleep = None                  # hook: called once when this die reaches ASLEEP
        s.page = True                       # False: a bitstream without JC_IDLE_PWR, where the
        #                                     page's addresses fall in tok's 64K s_ctl window and
        #                                     read 0 (tok_loop_regs: an unmapped offset is 0)

    def status(s):
        v = (1 if s.st == S_AWAKE else 0) | (2 if s.st == S_ASLEEP else 0)
        v |= s.refused << 2 | s.wref << 7 | s.monerr << 8 | s.dirty << 10 | (s.st << 12)
        v |= (s.cause & 0xFF) << 16 | ((s.cause >> 8) & 1) << 28
        if s.cfg & 2 and s.st == S_ASLEEP:
            v |= 1 << 5
        return v

    def tick(s):
        """a STATUS read: the entry or wake moves on"""
        if s.st == S_DRAIN:
            s.cnt += 1
            if s.cnt >= s.entry_polls:
                c = s.refuse_cause | (0x100 if s.loop == 1 else 0)     # the hardware probe
                if c:
                    s.st, s.refused, s.cause, s.n_ref = S_AWAKE, 1, c, s.n_ref + 1
                else:
                    s.st, s.n_ent = S_ASLEEP, s.n_ent + 1
                    if s.on_asleep:
                        h, s.on_asleep = s.on_asleep, None
                        h()
        elif s.st == S_RUN:
            s.cnt += 1
            if s.cnt >= s.wake_polls:
                s.st, s.n_wake = S_AWAKE, s.n_wake + 1
                s.dirty |= s.dirty_on_wake

    def rd(s, off):
        if not s.page and PG <= off < PG + 0x100:
            return 0
        if off == TL_ID:
            return s.tl_id
        if off == TL_ST:
            return s.loop
        r = off - PG
        if r == 0x14:
            s.tick()
            return s.status()
        if r == 0x40:
            v = s.mon_a[s.mi % len(s.mon_a)]
            return v
        if r == 0x44:
            v = s.mon_c[s.mi % len(s.mon_c)]
            s.mi += 1
            return v
        return {0x00: s.id, 0x04: 1, 0x08: s.caps, 0x0C: 0, 0x10: s.cfg, 0x18: s.n_ent,
                0x1C: s.n_ref, 0x20: s.n_wake, 0x24: 0, 0x28: 0}.get(r, 0)

    def wr(s, off, val):
        if (val >> 16) != KEYV:
            return                          # unkeyed: ignored, as the hardware does
        r, b = off - PG, val & 0xFFFF
        if r == 0x10:
            s.cfg = b & 7
        elif r == 0x0C:
            if b & 8:
                s.refused = s.dirty = s.wref = s.monerr = 0
                s.cause = 0
            if b & 1:
                if s.st != S_AWAKE:
                    s.refused, s.cause, s.n_ref = 1, 2, s.n_ref + 1
                elif s.cfg & 1:
                    s.refused, s.cause, s.n_ref = 1, 1, s.n_ref + 1
                else:
                    s.st, s.cnt = S_DRAIN, 0
            if b & 2 and s.st == S_ASLEEP:
                if s.wake_refuse:
                    s.wref = 1
                else:
                    s.st, s.cnt = S_RUN, 0


class FakeBroker:
    def __init__(s, dies, unknown_on=None):
        s.dir = tempfile.mkdtemp(prefix="jcp")
        s.path = os.path.join(s.dir, "b.sock")
        s.dies = dies
        s.writes = []
        s.unknown_on = set(unknown_on or ())   # (die, off, val): performed, then answered WindowUnknown
        s.stop_on = set()                      # (die, off, val): performed, then answered ValueError
        s.lst = socket.socket(socket.AF_UNIX)
        s.lst.bind(s.path)
        s.lst.listen(1)
        threading.Thread(target=s.serve, daemon=True).start()

    def answer(s, q):
        if q.get("die") not in s.dies:      # broker-level ops (identity, telemetry): not modelled
            return {"ok": False, "err": "ValueError: unknown op"}
        d = s.dies[q["die"]]
        if q["op"] == "rd32":
            return {"ok": True, "val": d.rd(q["off"])}
        if q["op"] == "wr32":
            s.writes.append((q["die"], q["off"], q["val"]))
            d.wr(q["off"], q["val"])
            if (q["die"], q["off"], q["val"]) in s.unknown_on:
                return {"ok": False, "err": "WindowUnknown: frame lost"}
            if (q["die"], q["off"], q["val"]) in s.stop_on:
                return {"ok": False, "err": "ValueError: the fake stops here"}
            return {"ok": True}
        if q["op"] == "wrn":                # jc_loop's prompt window (fix: one address)
            for v in q["vals"]:
                s.writes.append((q["die"], q["off"], v))
                d.wr(q["off"], v)
            return {"ok": True}
        if q["op"] == "rdn":
            return {"ok": True, "vals": [d.rd(q["off"] + (0 if q.get("fix") else 4 * k))
                                         for k in range(q["n"])]}
        return {"ok": False, "err": "ValueError: unknown op"}

    def serve(s):
        while True:
            try:
                c, _ = s.lst.accept()
            except OSError:
                return
            f = c.makefile("rwb")
            for line in f:
                f.write((json.dumps(s.answer(json.loads(line))) + "\n").encode())
                f.flush()
            c.close()


def run(fb, *args):
    r = subprocess.run([sys.executable, TOOL] + list(args[:1]) + ["--sock", fb.path] + list(args[1:]),
                       capture_output=True, text=True, timeout=60)
    return r.returncode, r.stdout


def last(out, prefix):
    m = [l for l in out.splitlines() if re.match(r"^%s( |$)" % prefix, l)]
    return m[-1] if m else None


def ready():
    """both dies awake, NEVER_SLEEP cleared, loops idle"""
    A, B = Die("A"), Die("B")
    A.cfg = B.cfg = 0
    return A, B


CMD, CFG = PG + 0x0C, PG + 0x10
SLEEP, WAKE, CLEAR = (KEYV << 16) | 1, (KEYV << 16) | 2, (KEYV << 16) | 8


def keyed_only(fb):
    for d, off, v in fb.writes:
        assert v >> 16 == KEYV, (d, hex(off), hex(v))
        assert not (off == CMD and v & 4), "WAKE_RESET written"


# ---- status ------------------------------------------------------------------------------
def test_status_reads_both_dies_and_writes_nothing():
    A, B = ready()
    B.loop = 2
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "status")
    assert rc == 0, out
    assert re.search(r"^JCPWR_STATUS die=A id=ok state=AWAKE cfg=0x0 flags=none cause=none loop=IDLE ", out, re.M), out
    assert re.search(r"^JCPWR_STATUS die=B id=ok state=AWAKE .* loop=STOPPED ", out, re.M), out
    assert fb.writes == []


def test_status_without_the_page_fails():
    A, B = ready()
    B.id = 0                                   # a bitstream without JC_IDLE_PWR
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "status")
    assert rc == 1 and re.search(r"^JCPWR_FAIL status refused, nothing written: die B: no idle-power page", out, re.M), out


# ---- sleep: refusals before any write -------------------------------------------------------
def test_sleep_refused_unless_both_loops_read_stopped():
    for die in ("A", "B"):
        A, B = ready()
        {"A": A, "B": B}[die].loop = 1
        fb = FakeBroker({"A": A, "B": B})
        rc, out = run(fb, "sleep", "--wait-s", "2")
        assert rc == 1, out
        assert re.search(r"^JCPWR_FAIL sleep refused, nothing written: die %s: the token loop is RUNNING" % die,
                         out, re.M), out
        assert fb.writes == []
        assert A.st == S_AWAKE and B.st == S_AWAKE


def test_sleep_refusals_nothing_written():
    cases = []
    A, B = ready(); B.cfg = 1
    cases.append(((A, B), "die B CFG NEVER_SLEEP is 1"))
    A, B = ready(); A.refused = 1
    cases.append(((A, B), "die A STATUS has ENTRY_REFUSED set: run `jc_pwr.py clear` first"))
    A, B = ready(); B.dirty = 1
    cases.append(((A, B), "die B STATUS has DIRTY set"))
    A, B = ready(); B.monerr = 1
    cases.append(((A, B), "die B STATUS has MON_ERR set"))
    A, B = ready(); A.st = S_ASLEEP
    cases.append(((A, B), "die A is not AWAKE"))
    A, B = ready(); B.caps = CAPS & ~0xFF | 28
    cases.append(((A, B), "die B: CAPS"))
    A, B = ready(); A.tl_id = 0
    cases.append(((A, B), "die A: no token loop"))
    for (A, B), msg in cases:
        fb = FakeBroker({"A": A, "B": B})
        rc, out = run(fb, "sleep", "--wait-s", "2")
        assert rc == 1 and last(out, "JCPWR_FAIL") and msg in out, (msg, out)
        assert fb.writes == [], msg


def test_sleep_dry_run_reads_and_stops_before_the_first_write():
    A, B = ready()
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "sleep", "--dry-run")
    assert rc == 0, out
    assert re.search(r"^\+ wr32 die=A off=0x2100c val=0x50570001$", out, re.M), out
    assert last(out, "JCPWR_DRYRUN") == "JCPWR_DRYRUN sleep: preflight passed, stopped before the first write"
    assert fb.writes == []
    # a dry run refuses exactly as the real one does
    A.loop = 1
    rc, out = run(FakeBroker({"A": A, "B": B}), "sleep", "--dry-run")
    assert rc == 1 and "the token loop is RUNNING" in out


# ---- sleep: the sequence ------------------------------------------------------------------
def test_sleep_both_one_write_each_polled_never_resent():
    A, B = ready()
    A.entry_polls = B.entry_polls = 8       # a long DRAIN: polled, never resent (review M1)
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "sleep", "--wait-s", "3")
    assert rc == 0, out
    assert last(out, "JCPWR_SLEEP_DONE") == "JCPWR_SLEEP_DONE A=ASLEEP B=ASLEEP"
    assert fb.writes == [("A", CMD, SLEEP), ("B", CMD, SLEEP)]
    keyed_only(fb)


def test_sleep_second_die_refused_wakes_the_first():
    A, B = ready()
    B.refuse_cause = 1 << 3                 # HBM outstanding on die B
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "sleep", "--wait-s", "3")
    assert rc == 1, out
    assert last(out, "JCPWR_SLEEP_REFUSED") == \
        "JCPWR_SLEEP_REFUSED die=B cause=HBM STATUS=0x00080005 (woken: A:AWAKE)", out
    assert fb.writes == [("A", CMD, SLEEP), ("B", CMD, SLEEP), ("A", CMD, WAKE)]
    assert A.st == S_AWAKE and B.st == S_AWAKE
    keyed_only(fb)


def test_sleep_hardware_probe_refusal_is_reported_as_loop():
    A, B = ready()
    A.refuse_cause = 1 << 8                 # the die's own probe refused (LOOP, STATUS[28])
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "sleep", "--wait-s", "3")
    assert rc == 1 and last(out, "JCPWR_SLEEP_REFUSED").startswith("JCPWR_SLEEP_REFUSED die=A cause=LOOP "), out
    assert fb.writes == [("A", CMD, SLEEP)]


def test_sleep_peer_loop_started_after_the_first_die_slept():
    A, B = ready()
    A.on_asleep = lambda: setattr(B, "loop", 1)   # a client STARTs die B meanwhile
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "sleep", "--wait-s", "3")
    assert rc == 1, out
    assert re.search(r"^JCPWR_SLEEP_REFUSED die=B cause=host_loop_check: die B: the token loop is RUNNING.*"
                     r"\(woken: A:AWAKE\)$", out, re.M), out
    assert fb.writes == [("A", CMD, SLEEP), ("A", CMD, WAKE)]   # nothing to B


def test_sleep_windowunknown_is_judged_by_polling_not_resent():
    A, B = ready()
    fb = FakeBroker({"A": A, "B": B}, unknown_on=[("A", CMD, SLEEP)])
    rc, out = run(fb, "sleep", "--wait-s", "3")
    assert rc == 0, out
    assert "answered WindowUnknown: judged by read-back, not resent" in out
    assert fb.writes == [("A", CMD, SLEEP), ("B", CMD, SLEEP)]


def test_sleep_timeout_wakes_nothing_twice_and_fails():
    A, B = ready()
    A.entry_polls = 10 ** 9                 # never settles
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "sleep", "--wait-s", "0.5")
    assert rc == 1 and re.search(r"^JCPWR_FAIL sleep: die A neither ASLEEP nor refused after 0.5 s \(state DRAIN",
                                 out, re.M), out
    assert fb.writes == [("A", CMD, SLEEP)]


# ---- wake ---------------------------------------------------------------------------------
def asleep_pair():
    A, B = ready()
    A.st = B.st = S_ASLEEP
    return A, B


def test_wake_both():
    A, B = asleep_pair()
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "wake", "--wait-s", "3")
    assert rc == 0, out
    assert last(out, "JCPWR_WAKE_DONE") == "JCPWR_WAKE_DONE A=AWAKE n_wake=1 B=AWAKE n_wake=1"
    assert fb.writes == [("A", CMD, WAKE), ("B", CMD, WAKE)]
    keyed_only(fb)


def test_wake_with_gt_pd_needs_relink():
    A, B = asleep_pair()
    A.cfg = B.cfg = 2
    rc, out = run(FakeBroker({"A": A, "B": B}), "wake", "--wait-s", "3")
    assert rc == 0 and last(out, "JCPWR_WAKE_DONE").endswith(" relink_needed"), out


def test_wake_dirty_and_refused_fail():
    A, B = asleep_pair()
    B.dirty_on_wake = 1
    rc, out = run(FakeBroker({"A": A, "B": B}), "wake", "--wait-s", "3")
    assert rc == 1 and re.search(r"^JCPWR_FAIL wake: die B DIRTY: .*do not run", out, re.M), out
    A, B = asleep_pair()
    A.wake_refuse = 1
    rc, out = run(FakeBroker({"A": A, "B": B}), "wake", "--wait-s", "1")
    assert rc == 1 and re.search(r"^JCPWR_FAIL wake: die A WAKE_REFUSED", out, re.M), out


def test_wake_refuses_a_die_mid_entry():
    A, B = asleep_pair()
    B.st = S_DRAIN; B.entry_polls = 10 ** 9
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "wake", "--wait-s", "1")
    assert rc == 1 and "die B is in DRAIN, neither ASLEEP nor AWAKE" in out, out
    assert fb.writes == []


def test_wake_dry_run():
    A, B = asleep_pair()
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "wake", "--dry-run")
    assert rc == 0 and re.search(r"^\+ wr32 die=A off=0x2100c val=0x50570002$", out, re.M), out
    assert fb.writes == []


# ---- clear, cfg ------------------------------------------------------------------------------
def test_clear_both_keyed_and_read_back():
    A, B = ready()
    A.refused, B.dirty = 1, 1
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "clear")
    assert rc == 0 and last(out, "JCPWR_CLEAR_DONE") == "JCPWR_CLEAR_DONE A=ok B=ok", out
    assert fb.writes == [("A", CMD, CLEAR), ("B", CMD, CLEAR)]


def test_cfg_first_session_and_restore():
    A, B = Die("A"), Die("B")
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "cfg", "--never-sleep", "0")
    assert rc == 0 and last(out, "JCPWR_CFG_DONE").startswith("JCPWR_CFG_DONE cfg=0x0 never_sleep=0 gt_pd_en=0 ilock=0"), out
    rc, out = run(fb, "cfg", "--never-sleep", "1")
    assert rc == 0 and A.cfg == 1 and B.cfg == 1
    assert fb.writes == [("A", CFG, KEYV << 16), ("B", CFG, KEYV << 16),
                         ("A", CFG, (KEYV << 16) | 1), ("B", CFG, (KEYV << 16) | 1)]
    rc, out = run(fb, "cfg", "--dry-run", "--never-sleep", "0", "--gt-pd-en", "1")
    assert rc == 0 and re.search(r"^\+ wr32 die=A off=0x21010 val=0x50570002$", out, re.M), out
    assert len(fb.writes) == 4


def test_cfg_readback_mismatch_fails():
    A, B = Die("A"), Die("B")
    B.wr = lambda off, val: None           # a die that ignores the write
    rc, out = run(FakeBroker({"A": A, "B": B}), "cfg", "--never-sleep", "0")
    assert rc == 1 and "JCPWR_FAIL cfg: die B CFG reads 0x1 after writing 0x0" in out, out


# ---- monitors-sample ------------------------------------------------------------------------
FULL_A, FULL_C = (1 << 29) - 1, (1 << 5) - 1


def test_monitors_activity_every_bit_seen_busy():
    A, B = ready()
    for d in (A, B):
        d.mon_a = [FULL_A & ~(1 << i) for i in range(29)]
        d.mon_c = [FULL_C & ~(1 << (i % 5)) for i in range(29)]
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "monitors-sample", "--expect", "activity", "--samples", "29", "--interval-s", "0")
    assert rc == 0 and last(out, "JCPWR_MON_OK") == "JCPWR_MON_OK expect=activity samples=29 dies=A,B", out
    assert fb.writes == []


def test_monitors_activity_names_a_vacuous_monitor():
    A, B = ready()
    for d in (A, B):
        d.mon_a = [FULL_A & ~(1 << i) for i in range(29) if i != 17]   # bit 17 never busy
        d.mon_c = [FULL_C & ~(1 << (i % 5)) for i in range(28)]
    B.mon_c = [FULL_C & ~(1 << (i % 4)) for i in range(28)]           # B's kv write never busy
    rc, out = run(FakeBroker({"A": A, "B": B}), "monitors-sample", "--expect", "activity", "--samples", "28",
                  "--interval-s", "0")
    assert rc == 1, out
    line = last(out, "JCPWR_MON_FAIL")
    assert "VACUOUS" in line and "A.a never_busy=0x20000" in line and "B.a never_busy=0x20000" in line
    assert "B.c never_busy=0x10" in line and "A.c" not in line, line


def test_monitors_idle():
    A, B = ready()
    rc, out = run(FakeBroker({"A": A, "B": B}), "monitors-sample", "--expect", "idle", "--samples", "5",
                  "--interval-s", "0")
    assert rc == 0, out
    B.mon_a = [FULL_A, FULL_A & ~4]
    rc, out = run(FakeBroker({"A": A, "B": B}), "monitors-sample", "--expect", "idle", "--samples", "5",
                  "--interval-s", "0")
    assert rc == 1 and "B.a busy=0x4" in last(out, "JCPWR_MON_FAIL"), out


# ---- the tool never offers WAKE_RESET, and every write is keyed ------------------------------
def test_no_wake_reset_and_keyed_constants():
    t = open(TOOL).read()
    assert "CMD_WAKE_RESET" not in t and "WAKE_RESET" in t       # named only to say why not
    assert P.KEY == 0x50570000 and (P.CMD_SLEEP, P.CMD_WAKE, P.CMD_CLEAR) == (1, 2, 8)
    assert P.STATES[P.S_ASLEEP if hasattr(P, "S_ASLEEP") else 3] == "ASLEEP"
    assert P.cause_names((1 << 19) | (1 << 28)) == "HBM,LOOP"


# ---- guard: the token-loop START guard (jc_loop.py and llmvhdl_server.py run it) ------------
GUARD_HINT_RE = r"nothing was started: run `hw/jc/host/jc_pwr.py wake --sock <broker>`"


def test_guard_both_awake_reads_only():
    A, B = ready()
    A.refused = 1                           # a sticky ENTRY_REFUSED on an AWAKE die: no reason
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "guard")
    assert rc == 0 and last(out, "JCPWR_GUARD_OK") == "JCPWR_GUARD_OK A=AWAKE B=AWAKE", out
    assert fb.writes == []


def test_guard_refuses_every_state_but_awake_and_dirty():
    for st in (S_DRAIN, 2, S_ASLEEP, 4, S_RUN, 6, 7):     # DRAIN STOP ASLEEP GTUP RUN SETTLE PROBE
        A, B = ready()
        B.st = st
        B.cnt = -10 ** 9                    # hold the transient state across the guard's reads
        fb = FakeBroker({"A": A, "B": B})
        rc, out = run(fb, "guard")
        name = P.STATES[st]
        assert rc == 1 and re.search(r"^JCPWR_GUARD_REFUSED die B state %s, not AWAKE .*%s"
                                     % (name, GUARD_HINT_RE), out, re.M), (name, out)
        assert "die A" not in last(out, "JCPWR_GUARD_REFUSED"), out
        assert fb.writes == [], name
    A, B = ready()
    A.dirty = 1
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "guard")
    assert rc == 1 and re.search(r"^JCPWR_GUARD_REFUSED die A DIRTY: a monitor saw activity", out, re.M), out
    assert fb.writes == []


def test_guard_without_the_page_is_a_no_op():
    """A bitstream without JC_IDLE_PWR: ID reads 0 and so does STATUS (bit 0 AWAKE clear). The
    guard must decide by the ID, not by STATUS, and write nothing there."""
    A, B = ready()
    A.page = B.page = False
    A.st = B.st = S_ASLEEP                 # what STATUS would say if it were (wrongly) read
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "guard", "--wake")
    assert rc == 0 and last(out, "JCPWR_GUARD_OK") == "JCPWR_GUARD_OK no_page=A,B", out
    assert fb.writes == []
    A, B = ready()
    B.page = False
    rc, out = run(FakeBroker({"A": A, "B": B}), "guard")
    assert rc == 0 and last(out, "JCPWR_GUARD_OK") == "JCPWR_GUARD_OK A=AWAKE no_page=B", out


def test_guard_wake_opt_in_wakes_only_the_asleep_die():
    A, B = ready()
    B.st = S_ASLEEP
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "guard", "--wake", "--wait-s", "3")
    assert rc == 0 and last(out, "JCPWR_GUARD_OK") == "JCPWR_GUARD_OK A=AWAKE B=AWAKE", out
    assert "jc_pwr: guard woke B: JCPWR_WAKE_DONE" in out
    assert fb.writes == [("B", CMD, WAKE)]
    keyed_only(fb)


def test_guard_wake_refuses_an_unclean_die_and_the_relink_case():
    for setup, msg in ((lambda d: setattr(d, "dirty", 1), "DIRTY"),
                       (lambda d: setattr(d, "wref", 1), "WAKE_REFUSED"),
                       (lambda d: (setattr(d, "st", S_DRAIN), setattr(d, "cnt", -10 ** 9)), "state DRAIN")):
        A, B = ready()
        B.st = S_ASLEEP
        setup(B)
        fb = FakeBroker({"A": A, "B": B})
        rc, out = run(fb, "guard", "--wake", "--wait-s", "2")
        assert rc == 1 and msg in out and "--pwr-wake wakes only a cleanly ASLEEP die" in out, (msg, out)
        assert fb.writes == [], msg
    A, B = asleep_pair()
    A.cfg = B.cfg = 2                       # GT_PD_EN: the lane is down after the wake
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "guard", "--wake", "--wait-s", "3")
    assert rc == 1 and re.search(r"^JCPWR_GUARD_REFUSED woken with GT_PD_EN set: .*jc_relink.py relink", out, re.M), out
    assert fb.writes == [("A", CMD, WAKE), ("B", CMD, WAKE)]


def test_guard_single_reads_one_die():
    A, B = ready()
    B.st = S_ASLEEP
    fb = FakeBroker({"A": A, "B": B})
    rc, out = run(fb, "guard", "--single")
    assert rc == 0 and last(out, "JCPWR_GUARD_OK") == "JCPWR_GUARD_OK A=AWAKE", out


# ---- the guard inside jc_loop.py (tools/jc), before anything is written --------------------
sys.path.insert(0, os.path.join(HERE, "..", "..", "..", "tools", "jc"))
import jc_loop as L  # noqa: E402

JC_LOOP = os.path.join(HERE, "..", "..", "..", "tools", "jc", "jc_loop.py")
TL_CTRL = 0x20000 + L.REG["CTRL"]


def loop_args(fb, work, *extra):
    pf = os.path.join(work, "p.txt")
    with open(pf, "w") as f:
        f.write("1 2 3\n")
    return ["--sock", fb.path, "--die", "A", "--die2", "B", "--prompt", pf, "--max-new", "2",
            "--synthetic", "--ids-out", os.path.join(work, "ids.txt"), "--timeout-s", "5",
            "--no-link-preflight"] + list(extra)


def stop_at_start(fb):
    """The fake has no token loop: a run that gets as far as START is stopped there (the START
    is recorded first, then answered ValueError, so jc_loop fails at once and ABORTs)."""
    fb.stop_on |= {(n, TL_CTRL, L.CTRL_BITS["START"]) for n in fb.dies}
    return fb


def loop_in_process(fb, capsys, *extra):
    with tempfile.TemporaryDirectory(dir=fb.dir) as work:
        rc = L.main(loop_args(fb, work, *extra))
    out = capsys.readouterr().out
    return rc, out, out.strip().splitlines()[-1]


def assert_refused_before_any_write(fb, rc, lastline, die, state):
    assert rc == 1, lastline
    assert lastline.startswith("JCLOOP_FAIL pwr: JCPWR_GUARD_REFUSED die %s state %s, not AWAKE"
                               % (die, state)), lastline
    assert "jc_pwr.py wake" in lastline, lastline
    assert fb.writes == [], fb.writes


def test_jc_loop_refuses_an_asleep_die_before_any_write(capsys):
    A, B = ready()
    B.st = S_ASLEEP
    fb = FakeBroker({"A": A, "B": B})
    rc, out, ln = loop_in_process(fb, capsys)
    assert_refused_before_any_write(fb, rc, ln, "B", "ASLEEP")


def test_jc_loop_guard_teeth(capsys, monkeypatch):
    """The attribution control: the same run with the guard disabled goes on to START the
    asleep pair, and the refusal check above fails on it."""
    monkeypatch.setattr(L, "pwr_guard", lambda *a, **k: None)
    A, B = ready()
    B.st = S_ASLEEP
    fb = stop_at_start(FakeBroker({"A": A, "B": B}))
    rc, out, ln = loop_in_process(fb, capsys)
    assert any(off == TL_CTRL and v & 1 for _, off, v in fb.writes), (fb.writes, out)   # a START went out
    with pytest.raises(AssertionError):
        assert_refused_before_any_write(fb, rc, ln, "B", "ASLEEP")


def test_jc_loop_pwr_wake_wakes_first_then_runs(capsys):
    A, B = ready()
    B.st = S_ASLEEP
    fb = stop_at_start(FakeBroker({"A": A, "B": B}))
    rc, out, ln = loop_in_process(fb, capsys, "--pwr-wake")
    assert "jc_loop: pwr JCPWR_GUARD_OK A=AWAKE B=AWAKE" in out, out
    assert fb.writes[0] == ("B", CMD, WAKE), fb.writes
    assert B.st == S_AWAKE
    assert any(off == TL_CTRL and v & 1 for _, off, v in fb.writes[1:]), fb.writes   # then the run


def test_jc_loop_entrypoint_refusal_and_its_windowunknown_class():
    """jc_loop.py as __main__ (the server's path): the refusal line and exit 1; and jc_pwr
    shares __main__'s WindowUnknown (a WAKE answered WindowUnknown is judged by read-back,
    not raised past the guard)."""
    A, B = ready()
    B.st = S_ASLEEP
    fb = FakeBroker({"A": A, "B": B})
    with tempfile.TemporaryDirectory(dir=fb.dir) as work:
        r = subprocess.run([sys.executable, JC_LOOP] + loop_args(fb, work), capture_output=True,
                           text=True, timeout=60)
    ln = r.stdout.strip().splitlines()[-1]
    assert_refused_before_any_write(fb, r.returncode, ln, "B", "ASLEEP")
    A, B = ready()
    B.st = S_ASLEEP
    fb = stop_at_start(FakeBroker({"A": A, "B": B}, unknown_on=[("B", CMD, WAKE)]))
    with tempfile.TemporaryDirectory(dir=fb.dir) as work:
        r = subprocess.run([sys.executable, JC_LOOP] + loop_args(fb, work, "--pwr-wake"),
                           capture_output=True, text=True, timeout=60)
    assert "answered WindowUnknown: judged by read-back, not resent" in r.stdout, r.stdout + r.stderr
    assert "jc_loop: pwr JCPWR_GUARD_OK A=AWAKE B=AWAKE" in r.stdout, r.stdout + r.stderr
    assert [w for w in fb.writes if w[1] == CMD] == [("B", CMD, WAKE)], fb.writes
