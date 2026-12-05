#!/usr/bin/env python3
"""hw/jc/host/jc_pwr.py -- the Jungle Cat idle-power page (host 0x21000, rtl/jc_pwr_ctl.vhd) on
BOTH dies through the broker: the two-die SLEEP / WAKE sequence of the idlepwr2 final review
(2026-12-04, section 6, steps 0-8), as one tool with anchored sentinels and --dry-run.

    jc_pwr.py status          --sock S [--die A] [--die2 B]
    jc_pwr.py clear           --sock S [--dry-run]
    jc_pwr.py cfg             --sock S --never-sleep 0|1 [--gt-pd-en 0|1] [--ilock 0|1] [--dry-run]
    jc_pwr.py sleep           --sock S [--wait-s 5] [--dry-run]
    jc_pwr.py wake            --sock S [--wait-s 5] [--dry-run]
    jc_pwr.py monitors-sample --sock S --expect activity|idle [--samples 200] [--interval-s 0.01]
    jc_pwr.py guard           --sock S [--die2 B | --single] [--wake] [--wait-s 5]

Every write is KEYED ([31:16] = 0x5057, "PW"; an unkeyed write is ignored by the hardware) and
goes to CMD (0x0C: bit 0 SLEEP, 1 WAKE, 3 CLEAR) or CFG (0x10: bit 0 NEVER_SLEEP, 1 GT_PD_EN,
2 VCC_ILOCK_EN). WAKE_RESET (CMD bit 2) is deliberately NOT offered: it resets the USER3
control core 33 us after its B while the host is still reading the frame back over CoE/JTAG
(review I4; rtl/jc_pwr_ctl.vhd's header). Nothing here is retried blindly: CMD bits are pulses,
so a write that answers WindowUnknown is judged by reading the state, never written again.

status   (read-only) per die: ^JCPWR_STATUS die=<d> id=ok state=<AWAKE|ASLEEP|DRAIN|...> cfg=..
         flags=<sticky bits> cause=<names> loop=<IDLE|RUN|STOPPED> n_ent= n_ref= n_wake= n_acc=
         and the monitors' idle words. ^JCPWR_FAIL <why> when a die has no page (ID 0 on a
         bitstream without it), exit 1.
clear    CMD CLEAR on both dies (ENTRY_REFUSED, ACCESS_WHILE_ASLEEP, OV_FAULT, WAKE_REFUSED,
         DIRTY, the cause, the monitors' sticky errors), then reads those bits back: 0.
         ^JCPWR_CLEAR_DONE / ^JCPWR_FAIL.
cfg      CFG on both dies, read back. A first session uses --never-sleep 0 --gt-pd-en 0
         --ilock 0; restore --never-sleep 1 at the end (step 8: a stray SLEEP is then refused).
         ^JCPWR_CFG_DONE / ^JCPWR_FAIL.
sleep    REFUSED, nothing written, unless on BOTH dies: the page answers its ID with the CAPS
         this card is built with; the state is AWAKE with no sticky ENTRY_REFUSED, MON_ERR or
         DIRTY (run `clear`); CFG NEVER_SLEEP is 0 (run `cfg`); and the TOKEN LOOP reads not
         running (tok STATUS 0x20010 [1:0] /= 01) with its ID present. The hardware's own probe
         sees only its die's loop; the peer's live run would lose its link (and its seam) if
         this die slept, so the host checks both, and checks both again before each die's
         SLEEP. Then --die, then --die2: one SLEEP write each, then POLL (never resend: a
         second SLEEP during an entry reads ENTRY_REFUSED/NOT_AWAKE while the first can still
         succeed, review M1) until ASLEEP, or AWAKE with N_REFUSED moved (refused: the cause is
         printed). If the second die refuses after the first slept, the first is WOKEN, so the
         pair is never left half asleep. ^JCPWR_SLEEP_DONE / ^JCPWR_SLEEP_REFUSED / ^JCPWR_FAIL.
wake     WAKE on both dies, poll AWAKE on both. Refused-by-interlock (WAKE_REFUSED) or DIRTY
         (a monitor saw activity while asleep: do not run, investigate) is ^JCPWR_FAIL. With
         GT_PD_EN set the lane was powered down: the line ends `relink_needed` and the host
         runs `jc_relink.py relink` (tok owns the Aurora resets) and requires A 0xD, B 0xF.
         ^JCPWR_WAKE_DONE.
monitors-sample  (read-only) MON_A_IDLE (0x40, 29 bits) and MON_C_IDLE (0x44, 5 bits) on both
         dies, --samples times. --expect activity (during a K1 run): every one of the 34 bits
         must be seen 0 at least once, else that monitor may be VACUOUS (a tied VALID/LAST:
         review I2's silicon teeth check): do not sleep on that bitstream. --expect idle (no
         run): every bit 1 in every sample. ^JCPWR_MON_OK / ^JCPWR_MON_FAIL.

guard    (read-only unless --wake) the token-loop START guard, the same function jc_loop.py
         runs before any write (start_guard): on each die whose page answers its ID, START is
         REFUSED unless STATUS reads AWAKE (bit 0: not DRAIN, PROBE, STOP, ASLEEP, GTUP, RUN,
         SETTLE) with DIRTY clear. A sticky ENTRY_REFUSED on an AWAKE die is no reason to refuse:
         the entry was refused, so the clocks never stopped. --wake (jc_loop.py --pwr-wake): a
         die that is cleanly ASLEEP (no DIRTY, no WAKE_REFUSED) is woken first by `wake`'s own
         sequence, then the guard is read again; under GT_PD_EN the lane is down after a wake, so
         the guard refuses with the relink step. A die whose ID is not the page's (a bitstream
         built without JC_IDLE_PWR: 0x21000 then falls inside tok's 64K s_ctl window, where
         tok_loop_regs answers an unmapped offset 0, OKAY) has no clock gate: it is always awake
         and the guard is a no-op for it (it never writes there). ^JCPWR_GUARD_OK /
         ^JCPWR_GUARD_REFUSED.

--dry-run performs every read and every refusal, then prints each write it would make as
`+ wr32 die=<d> off=0x... val=0x...` and stops before the first one (^JCPWR_DRYRUN).

A broker client like tools/jc/jc_loop.py (one client at a time). NO direct hardware access, and
this tool is never run against the card by a subagent: a real session is the main session's or
Oren's, with llmvhdl_server, jc_loop, rezero and seqreset parked first (a rezero or seqreset
writes the seam, which answers SLVERR while asleep).
"""
import argparse, os, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tools", "jc"))
import jc_loop as L  # noqa: E402

PG = 0x21000
KEY = 0x5057 << 16
ID_PWR = 0x50575243
R = dict(ID=0x00, VERSION=0x04, CAPS=0x08, CMD=0x0C, CFG=0x10, STATUS=0x14, N_ENTRIES=0x18,
         N_REFUSED=0x1C, N_WAKES=0x20, N_ACCESS=0x24, N_WAKE_REF=0x28, MON_A_IDLE=0x40,
         MON_C_IDLE=0x44, PROBE_DATA=0x48, PROBE_RESP=0x4C)
CMD_SLEEP, CMD_WAKE, CMD_CLEAR = 1, 2, 8
CFG_NEVER_SLEEP, CFG_GT_PD_EN, CFG_ILOCK = 1, 2, 4
# STATUS bits (rtl/jc_pwr_ctl.vhd register map)
ST_AWAKE, ST_ASLEEP, ST_REFUSED, ST_ACC, ST_VOK, ST_GTDOWN, ST_OV, ST_WREF, ST_MONERR, ST_RSTP, ST_DIRTY = (
    1 << 0, 1 << 1, 1 << 2, 1 << 3, 1 << 4, 1 << 5, 1 << 6, 1 << 7, 1 << 8, 1 << 9, 1 << 10)
STICKY = ST_REFUSED | ST_ACC | ST_OV | ST_WREF | ST_DIRTY
STATES = ["AWAKE", "DRAIN", "STOP", "ASLEEP", "GTUP", "RUN", "SETTLE", "PROBE"]   # st_t'pos
CAUSES = ["NEVER_SLEEP", "NOT_AWAKE", "CARD_BUSY", "HBM", "CDC", "HOST", "SEAM", "MON_ERR", "LOOP"]
# what this card is built with: NMON_A 29, NMON_C 5, NSLR 2 (tools/gen_jc_pwr_top.py MONITORS)
CAPS_NMON_A, CAPS_NMON_C, CAPS_NSLR = 29, 5, 2
TL_STATUS = 0x20000 + L.REG["STATUS"]
TL_ID = 0x20000 + L.REG["ID"]
POLL_S = 0.05


class Refused(Exception):
    """A precondition failed: nothing was written."""


class DryRunStop(Exception):
    """--dry-run reached its first write."""


def cause_names(st):
    c = ((st >> 16) & 0xFF) | (((st >> 28) & 1) << 8)
    return ",".join(n for i, n in enumerate(CAUSES) if c >> i & 1) or "none"


def state_name(st):
    k = (st >> 12) & 0xF
    return STATES[k] if k < len(STATES) else "state%d" % k


def flag_names(st):
    names = [("ENTRY_REFUSED", ST_REFUSED), ("ACCESS_WHILE_ASLEEP", ST_ACC), ("VCCINT_OK", ST_VOK),
             ("GT_DOWN", ST_GTDOWN), ("OV_FAULT", ST_OV), ("WAKE_REFUSED", ST_WREF),
             ("MON_ERR", ST_MONERR), ("RST_PENDING", ST_RSTP), ("DIRTY", ST_DIRTY)]
    return ",".join(n for n, b in names if st & b) or "none"


class Pwr:
    """One die's pwr page and its token loop's STATUS, through the broker."""
    def __init__(s, br, name, dry=False, say=print):
        s.br, s.name, s.dry, s.say = br, name, dry, say

    def rd(s, off):
        return s.br.call({"die": s.name, "op": "rd32", "off": off})["val"]

    def reg(s, r):
        return s.rd(PG + R[r])

    def wr_keyed(s, r, bits, absolute):
        """One keyed write. CFG is an absolute value (a WindowUnknown is written again); CMD bits
        are pulses: a WindowUnknown is returned to the caller, which judges by reading."""
        val = KEY | (bits & 0xFFFF)
        if s.dry:
            s.say("+ wr32 die=%s off=%#x val=%#010x" % (s.name, PG + R[r], val))
            raise DryRunStop()
        try:
            s.br.call({"die": s.name, "op": "wr32", "off": PG + R[r], "val": val}, retry_write=absolute)
            return True
        except L.WindowUnknown:
            if absolute:
                raise
            s.say("jc_pwr: die %s CMD %#x answered WindowUnknown: judged by read-back, not resent"
                  % (s.name, bits))
            return False

    def loop_state(s):
        if s.rd(TL_ID) != L.ID_MAGIC:
            return None
        return s.rd(TL_STATUS) & 3


LOOP_NAMES = {L.S_IDLE: "IDLE", L.S_RUN: "RUN", L.S_STOPPED: "STOPPED", 3: "state3"}


def page_check(d):
    idv = d.reg("ID")
    if idv != ID_PWR:
        raise Refused("die %s: no idle-power page at %#x (ID %#x; a bitstream without JC_IDLE_PWR "
                      "reads 0)" % (d.name, PG, idv))
    caps = d.reg("CAPS")
    na, nc, ns = caps & 0xFF, (caps >> 8) & 0xFF, (caps >> 17) & 7
    if (na, nc, ns) != (CAPS_NMON_A, CAPS_NMON_C, CAPS_NSLR):
        raise Refused("die %s: CAPS %#x (NMON_A %d NMON_C %d NSLR %d), not this card's %d/%d/%d"
                      % (d.name, caps, na, nc, ns, CAPS_NMON_A, CAPS_NMON_C, CAPS_NSLR))
    return caps


def loops_stopped(dies):
    """Both token loops present and not running, else Refused."""
    for d in dies:
        ls = d.loop_state()
        if ls is None:
            raise Refused("die %s: no token loop at 0x20000 (ID); the hardware probe would refuse "
                          "too" % d.name)
        if ls == L.S_RUN:
            raise Refused("die %s: the token loop is RUNNING (tok STATUS[1:0] = 01): a SLEEP now "
                          "would stop the pair's run (its peer waits on the link); stop it first"
                          % d.name)


def status(dies):
    out = []
    for d in dies:
        page_check(d)
        st, cfg = d.reg("STATUS"), d.reg("CFG")
        ls = d.loop_state()
        out.append("JCPWR_STATUS die=%s id=ok state=%s cfg=%#x flags=%s cause=%s loop=%s n_ent=%d "
                   "n_ref=%d n_wake=%d n_acc=%d mon_a=%#010x mon_c=%#04x"
                   % (d.name, state_name(st), cfg & 7, flag_names(st), cause_names(st),
                      "none" if ls is None else LOOP_NAMES[ls], d.reg("N_ENTRIES"), d.reg("N_REFUSED"),
                      d.reg("N_WAKES"), d.reg("N_ACCESS"), d.reg("MON_A_IDLE"), d.reg("MON_C_IDLE")))
    return True, out


def clear(dies):
    for d in dies:
        page_check(d)
    for d in dies:
        d.wr_keyed("CMD", CMD_CLEAR, absolute=False)
    bad = []
    for d in dies:
        st = d.reg("STATUS")
        if st & (STICKY | ST_MONERR):
            bad.append("%s=%s" % (d.name, flag_names(st & (STICKY | ST_MONERR))))
    if bad:
        return False, ["JCPWR_FAIL clear: still set after CLEAR: " + " ".join(bad)]
    return True, ["JCPWR_CLEAR_DONE " + " ".join("%s=ok" % d.name for d in dies)]


def cfg(dies, never_sleep, gt_pd_en, ilock):
    bits = (CFG_NEVER_SLEEP if never_sleep else 0) | (CFG_GT_PD_EN if gt_pd_en else 0) | (CFG_ILOCK if ilock else 0)
    for d in dies:
        page_check(d)
    for d in dies:
        d.wr_keyed("CFG", bits, absolute=True)
    for d in dies:
        v = d.reg("CFG") & 7
        if v != bits:
            return False, ["JCPWR_FAIL cfg: die %s CFG reads %#x after writing %#x" % (d.name, v, bits)]
    return True, ["JCPWR_CFG_DONE cfg=%#x never_sleep=%d gt_pd_en=%d ilock=%d %s"
                  % (bits, never_sleep, gt_pd_en, ilock, " ".join("%s=ok" % d.name for d in dies))]


def sleep_preflight(dies):
    for d in dies:
        page_check(d)
    for d in dies:
        st = d.reg("STATUS")
        if not st & ST_AWAKE:
            raise Refused("die %s is not AWAKE (state %s)" % (d.name, state_name(st)))
        if st & (ST_REFUSED | ST_MONERR | ST_DIRTY):
            raise Refused("die %s STATUS has %s set: run `jc_pwr.py clear` first"
                          % (d.name, flag_names(st & (ST_REFUSED | ST_MONERR | ST_DIRTY))))
        if d.reg("CFG") & CFG_NEVER_SLEEP:
            raise Refused("die %s CFG NEVER_SLEEP is 1: run `jc_pwr.py cfg --never-sleep 0` first" % d.name)
    # both token loops: checked in do_sleep right before EACH die's SLEEP (the first check is
    # before any write, so it is also the preflight's)


def settle(d, n_ref0, wait_s, sleep, now, want):
    """Poll until `want` (ASLEEP or AWAKE) or a refusal (AWAKE with N_REFUSED moved past n_ref0,
    for an entry). Returns (outcome, STATUS); never writes."""
    t0 = now()
    while True:
        st = d.reg("STATUS")
        if want == "ASLEEP":
            if st & ST_ASLEEP:
                return "ASLEEP", st
            if st & ST_AWAKE and d.reg("N_REFUSED") != n_ref0:
                return "REFUSED", st
        else:
            if st & ST_AWAKE:
                return "AWAKE", st
            if st & ST_WREF:
                return "WAKE_REFUSED", st
        if now() - t0 >= wait_s:
            return "TIMEOUT", st
        sleep(POLL_S)


def wake_one(d, wait_s, sleep, now):
    d.wr_keyed("CMD", CMD_WAKE, absolute=False)
    return settle(d, None, wait_s, sleep, now, "AWAKE")


def do_sleep(dies, wait_s=5.0, sleep=time.sleep, now=time.monotonic, say=print):
    sleep_preflight(dies)
    slept = []

    def undo():
        u = []
        for s in slept:                            # never leave the pair half asleep
            o, _ = wake_one(s, wait_s, sleep, now)
            u.append("%s:%s" % (s.name, o))
        return (" (woken: %s)" % " ".join(u)) if u else ""

    for d in dies:
        try:
            loops_stopped(dies)                   # again, right before this die's SLEEP
        except Refused as e:
            if not slept:
                raise
            tail = undo()
            return False, ["JCPWR_SLEEP_REFUSED die=%s cause=host_loop_check: %s%s" % (d.name, e, tail)]
        n_ref0 = d.reg("N_REFUSED")
        d.wr_keyed("CMD", CMD_SLEEP, absolute=False)
        out, st = settle(d, n_ref0, wait_s, sleep, now, "ASLEEP")
        say("jc_pwr: die %s SLEEP -> %s (STATUS %#010x)" % (d.name, out, st))
        if out == "ASLEEP":
            slept.append(d)
            continue
        tail = undo()
        if out == "REFUSED":
            return False, ["JCPWR_SLEEP_REFUSED die=%s cause=%s STATUS=%#010x%s"
                           % (d.name, cause_names(st), st, tail)]
        return False, ["JCPWR_FAIL sleep: die %s neither ASLEEP nor refused after %.1f s (state %s, "
                       "STATUS %#010x)%s" % (d.name, wait_s, state_name(st), st, tail)]
    return True, ["JCPWR_SLEEP_DONE " + " ".join("%s=ASLEEP" % d.name for d in dies)]


def do_wake(dies, wait_s=5.0, sleep=time.sleep, now=time.monotonic, say=print):
    for d in dies:
        page_check(d)
    gt = any(d.reg("CFG") & CFG_GT_PD_EN for d in dies)
    for d in dies:
        st = d.reg("STATUS")
        if st & ST_AWAKE:
            say("jc_pwr: die %s already AWAKE" % d.name)
            continue
        if not st & ST_ASLEEP:
            raise Refused("die %s is in %s, neither ASLEEP nor AWAKE: poll `status` until it settles"
                          % (d.name, state_name(st)))
    for d in dies:
        if d.reg("STATUS") & ST_ASLEEP:
            d.wr_keyed("CMD", CMD_WAKE, absolute=False)
    res = []
    for d in dies:
        out, st = settle(d, None, wait_s, sleep, now, "AWAKE")
        if out != "AWAKE":
            return False, ["JCPWR_FAIL wake: die %s %s (STATUS %#010x, flags %s)"
                           % (d.name, out, st, flag_names(st))]
        if st & ST_DIRTY:
            return False, ["JCPWR_FAIL wake: die %s DIRTY: a monitor saw activity while asleep; do "
                           "not run, investigate (STATUS %#010x)" % (d.name, st)]
        res.append("%s=AWAKE n_wake=%d" % (d.name, d.reg("N_WAKES")))
    return True, ["JCPWR_WAKE_DONE " + " ".join(res) + (" relink_needed" if gt else "")]


GUARD_HINT = ("run `hw/jc/host/jc_pwr.py wake --sock <broker>` (jc_pwr.py status shows the state), "
              "or pass jc_loop.py --pwr-wake / llmvhdl_server.py --jc-pwr-wake to wake first")


def guard_why(st):
    """Why a die with this STATUS must not take a START ("" if it may)."""
    if not st & ST_AWAKE:
        return "state %s, not AWAKE" % state_name(st)
    if st & ST_DIRTY:
        return ("DIRTY: a monitor saw activity while it was asleep; investigate before running, then "
                "`jc_pwr.py clear`")
    return ""


def start_guard(dies, wake=False, wait_s=5.0, sleep=time.sleep, now=time.monotonic, say=print):
    """The token-loop START guard (see `guard` in the module docstring). Returns (ok, line);
    reads only, unless `wake` and every refused die is cleanly ASLEEP. A broker failure
    propagates (the caller fails closed)."""
    present, absent = [], []
    for d in dies:
        (present if d.reg("ID") == ID_PWR else absent).append(d)

    def check():
        return [(d, st, guard_why(st)) for d in present for st in (d.reg("STATUS"),)]

    def refused(bad, extra=""):
        return False, ("JCPWR_GUARD_REFUSED " + "; ".join(
            "die %s %s (STATUS %#010x, flags %s)" % (d.name, why, st, flag_names(st))
            for d, st, why in bad) + extra + "; nothing was started: " + GUARD_HINT)

    bad = [b for b in check() if b[2]]
    if bad and wake:
        unclean = [(d, st, why) for d, st, why in bad
                   if not st & ST_ASLEEP or st & (ST_DIRTY | ST_WREF)]
        if unclean:
            return refused(unclean, " (--pwr-wake wakes only a cleanly ASLEEP die)")
        try:
            ok, lines = do_wake(present, wait_s, sleep, now, say)
        except Refused as e:
            return refused(bad, " (wake refused: %s)" % e)
        if not ok:
            return refused(bad, " (wake failed: %s)" % lines[-1])
        say("jc_pwr: guard woke %s: %s" % (",".join(d.name for d, _, _ in bad), lines[-1]))
        if lines[-1].endswith("relink_needed"):
            return False, ("JCPWR_GUARD_REFUSED woken with GT_PD_EN set: the lane was powered down; "
                           "nothing was started: run `tools/jc/jc_relink.py relink` (A 0xD, B 0xF), "
                           "then retry")
        bad = [b for b in check() if b[2]]
    if bad:
        return refused(bad)
    return True, " ".join(["JCPWR_GUARD_OK"] + ["%s=AWAKE" % d.name for d in present]
                          + (["no_page=" + ",".join(d.name for d in absent)] if absent else []))


def monitors_sample(dies, expect, samples, interval_s, sleep=time.sleep):
    for d in dies:
        page_check(d)
    seen0 = {d.name: [0, 0] for d in dies}
    seen1 = {d.name: [0, 0] for d in dies}
    full = ((1 << CAPS_NMON_A) - 1, (1 << CAPS_NMON_C) - 1)
    for k in range(samples):
        for d in dies:
            for i, r in enumerate(("MON_A_IDLE", "MON_C_IDLE")):
                v = d.reg(r) & full[i]
                seen0[d.name][i] |= ~v & full[i]
                seen1[d.name][i] |= v
        if k + 1 < samples:
            sleep(interval_s)
    bad = []
    for d in dies:
        for i, tag in enumerate(("a", "c")):
            if expect == "activity":
                never = full[i] & ~seen0[d.name][i]
                if never:
                    bad.append("%s.%s never_busy=%#x" % (d.name, tag, never))
            else:
                busy = seen0[d.name][i]
                if busy:
                    bad.append("%s.%s busy=%#x" % (d.name, tag, busy))
    if bad:
        why = ("monitor(s) never left idle: possibly VACUOUS (a tied VALID/LAST); do not sleep on "
               "this bitstream" if expect == "activity" else "monitor(s) not idle with no run")
        return False, ["JCPWR_MON_FAIL expect=%s samples=%d %s: %s" % (expect, samples, why, " ".join(bad))]
    return True, ["JCPWR_MON_OK expect=%s samples=%d dies=%s"
                  % (expect, samples, ",".join(d.name for d in dies))]


def main(argv=None, sleep=time.sleep, now=time.monotonic):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("cmd", choices=("status", "clear", "cfg", "sleep", "wake", "monitors-sample", "guard"))
    ap.add_argument("--sock", required=True)
    ap.add_argument("--die", default="A")
    ap.add_argument("--die2", default="B")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--wait-s", type=float, default=5.0)
    ap.add_argument("--never-sleep", type=int, choices=(0, 1))
    ap.add_argument("--gt-pd-en", type=int, choices=(0, 1), default=0)
    ap.add_argument("--ilock", type=int, choices=(0, 1), default=0)
    ap.add_argument("--expect", choices=("activity", "idle"))
    ap.add_argument("--samples", type=int, default=200)
    ap.add_argument("--interval-s", type=float, default=0.01)
    ap.add_argument("--wake", action="store_true", help="guard: wake a cleanly ASLEEP die first")
    ap.add_argument("--single", action="store_true", help="guard: --die only (a single-die run)")
    a = ap.parse_args(argv)
    if a.die == a.die2:
        ap.error("--die and --die2 must differ")
    if a.cmd == "cfg" and a.never_sleep is None:
        ap.error("cfg needs --never-sleep 0|1")
    if a.cmd != "guard" and (a.wake or a.single):
        ap.error("--wake and --single belong to guard")
    if a.cmd == "monitors-sample" and a.expect is None:
        ap.error("monitors-sample needs --expect activity|idle")
    if a.wait_s <= 0 or a.samples < 1:
        ap.error("--wait-s must be > 0 and --samples >= 1")
    try:
        br = L.Broker(a.sock)
        dies = [Pwr(br, a.die, a.dry_run), Pwr(br, a.die2, a.dry_run)]
        if a.cmd == "guard" and a.single:
            dies = dies[:1]
        if a.cmd == "status":
            ok, lines = status(dies)
        elif a.cmd == "clear":
            ok, lines = clear(dies)
        elif a.cmd == "cfg":
            ok, lines = cfg(dies, a.never_sleep, a.gt_pd_en, a.ilock)
        elif a.cmd == "sleep":
            ok, lines = do_sleep(dies, a.wait_s, sleep, now)
        elif a.cmd == "wake":
            ok, lines = do_wake(dies, a.wait_s, sleep, now)
        elif a.cmd == "guard":
            ok, line = start_guard(dies, a.wake, a.wait_s, sleep, now)
            lines = [line]
        else:
            ok, lines = monitors_sample(dies, a.expect, a.samples, a.interval_s, sleep)
    except DryRunStop:
        ok, lines = True, ["JCPWR_DRYRUN %s: preflight passed, stopped before the first write" % a.cmd]
    except Refused as e:
        ok, lines = False, ["JCPWR_FAIL %s refused, nothing written: %s" % (a.cmd, e)]
    except (RuntimeError, OSError, ValueError, KeyError) as e:
        ok, lines = False, ["JCPWR_FAIL %s %s: %s" % (a.cmd, type(e).__name__, e)]
    for line in lines:
        print(line, flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
