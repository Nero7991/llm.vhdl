#!/usr/bin/env python3
"""tools/jc/jc_loop.py -- run decode on the Jungle Cat's on-fabric token loop (spec 2026-11-04,
plan Task 7). The host only starts, answers NEED_ROW (host rows), relays tokens and credits
between the dies (spec 1b.5 phase 1, plan D3), resends on a paused link, and drains OUT.

    jc_loop.py --sock S --die A [--die2 B] --prompt FILE --max-new N --stop ID
               (--mv4i PATH | --synthetic) --ids-out FILE [--ids-stream PATH] [--base 0x20000]
               [--timeout-s 3600] [--dump-xout PATH] [--dump-xout2 PATH] [--fault-polarity-at N]
               [--row-src host|gather (--emb-base ADDR | --emb-manifest M)]
               [--relay legacy|fast] [--phase-log PATH]
               [--resend-policy always|needed [--resend-hold-s S]] [--no-link-preflight]

--relay fast (2026-12-02, spec 2026-12-02-jc-host-relay-design.md; pair only, default legacy):
the decode loop polls die B with ONE bulk read per iteration (OUT_COUNT..RESENDS, 0x060-0x098)
and acts on it at once: a new id goes to die A's NEXT_TOKEN straight from B's LAST_ARGMAX, a
risen CRC_FAILS + LINK_DOWNS while B is paused gets A's RESEND, a new LINK_CONSUMED gets A's
LINK_CREDIT. Everything else (B's drain and OUT_ACK, both dies' STATUS, A's OUT_ACK) runs
after the relay, off the critical path; the drained id must equal the relayed one or the run
fails (JCLOOP_FAIL relay mismatch). The block read's one side effect is OUT_DATA advancing
B's OUT_ADDR, which drain() always re-seeks. Legacy reads 7 registers per iteration and 4-5
more between seeing an id and relaying it (~40 ms/token on the BMC path, DERIVED in the spec).
--phase-log PATH (off by default, either relay): one JSON line per broker call (monotonic t,
duration, die, op, offset, value) and per loop event (tok_seen, next_tok, pause_seen, resend,
housekeep); tools/jc/phase_report.py turns it into the per-token host breakdown.

--resend-policy needed (2026-12-02, docs/debugging/2026-12-02_jc-lane-linkdown-analysis.md;
--relay fast only; default `always`, today's behaviour): die B's lane falls about once per
token on silicon, nearly always between frames, and each fall pauses B and used to cost a
RESEND that re-sent a frame B already held (SEQPOS_BAD). A CRC fail is still answered at once.
A pause on LINK_DOWNS alone is answered only if B may lack a frame: die A can have sent at
most min(LINK_CREDIT written + 1, prompt length + ids relayed) frames (tok_loop_fsm fills
frame p only when LINK_CREDIT >= p, and a decode position needs its relayed id), so when B's
FRAMES_GOOD has reached that bound the RESEND would be a duplicate and is skipped. Below the
bound it is sent, as before. A stall watchdog also RESENDs when B's FRAMES_GOOD is below the
bound and neither FRAMES_GOOD nor the bound has moved for --resend-hold-s (default 1.0 s, above
die A's ~60 ms per position plus the relay): a frame lost with no counter moving (it landed
while B's RX was still down from a fall already handled) otherwise waits for the next fall, or
forever. The watchdog does not look at the paused flag (it stays set exactly when a frame is
lost). FRAMES_GOOD counts only committed frames (rtl/jc_link_rx.vhd: a SEQPOS_BAD refusal
does not move it), so FRAMES_GOOD >= bound proves B holds every frame A can have sent.

--row-src gather (2026-12-02, spec 2026-12-02-jc-embedding-in-hbm-design.md): die A's rows come
from rtl/embed_gather.vhd reading the table tools/emb_gather_place.py placed in its HBM; the
host writes EMB_BASE (checked by read-back, CAPS must show HAS_GATHER) and never sees NEED_ROW.
--mv4i/--synthetic are then not needed (and ignored if given). The default stays `host`.

--temps [--temps-csv PATH] [--temps-run TAG] (2026-12-03): before the run, on this tool's own
broker connection, the broker's telemetry op marks its ring (one fresh sample); after it, one
`JCLOOP_TEMP run=TAG die=D ... vrm_max=.. samples=.. missing=..` line per die
(tools/jc/jc_temps.summary) is printed before the result line, from the samples the broker
took during the run (VCCINT/HBM regulator readings and each die's SYSMON SLR temperatures). A broker
without the op, or any telemetry failure, prints `telemetry=unavailable(...)` and `na`
values; it never changes the ids, the result line or the exit status. Off by default.

--ids-stream PATH (the llmvhdl_server.py loop-mode caller): each id is also written to PATH,
one decimal per line, flushed, as soon as drain() pulls it off OUT -- never twice, since
drain() is the only place `got` grows. A write failure there (BrokenPipeError/OSError, e.g.
a closed ssh pipe) is a stop request: it propagates out of decode() so run()'s finally sees
clean=False and ABORTs both dies. SIGTERM and SIGHUP do the same thing by another route: both
raise SystemExit (not caught by main()'s except tuple), which unwinds through the same finally.

--dump-xout/--dump-xout2 (plan Task 8 Step 1): after a clean finish, die A's / die B's R_X
from the seam's window 3, in run_prompt --dump-xout's format (server/tests/run_prompt.c:319:
`exp E`, then n_embd int16 lines). --fault-polarity-at N (pair, silicon only; the broker model
has no polarity): once N ids are out, invert die A's TX polarity (LINK_CTRL bit 2, plan D5),
wait for die B to pause, restore it, issue exactly one RESEND, and prefix the result line
`FAULT_PAUSED=<0|1> `; a run that never reached N ids fails.

LINK PREFLIGHT (2026-12-03, docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md): a
two-die run reads LINK_STATUS on both dies before any setup write and refuses with
`JCLOOP_FAIL link not up: A=0x.. B=0x.. (A lacks PLL_LOCK; B lacks RX_UP|PLL_LOCK); run
jc_bc_lane.sh relink` unless --die reads TX_UP|GTG_LOCK|PLL_LOCK (0xD in bits 3..0; it has no
RX lane) and --die2 all four (0xF). Nothing is written or started on a refusal.
--no-link-preflight skips the check; a single-die run never makes it.

--continue-at P [--expect-runs N[,M]] (2026-12-03, docs/debugging/
2026-12-03_jc-loop-prompt-cache-needs-rtl.md; needs a bitstream with tok_loop CONTINUE, VERSION
2): append to the sequence the dies already hold instead of starting one. --prompt is then only
the DELTA, fed at positions P .. P+len-1; P must be where the dies stand (the previous run's
prompt length plus its ids, minus one: the last generated id is never fed, so a caller's delta
leads with it). Before ANY write each die's VERSION must read 2 (else JCLOOP_FAIL ... no
CONTINUE: nothing was written) and, with --expect-runs, its RUN_COUNT must read N (--die) and M
(--die2), the counts this tool printed after the run that left the state (JCLOOP_RUNS): another
client's START in between moves it and the continue is refused. The dies then refuse on their
own (stop reason CONT_REFUSED) unless their seam stands at P with no error; this tool reports
that as `JCLOOP_FAIL ... CONT_REFUSED` and ABORTs the other die (a pair is one unit). After a
clean finish on a VERSION 2 bitstream it prints `JCLOOP_RUNS A=<n> B=<m> tag=0x<8 hex> broker=<id>`
just before the result line, whether or not it continued.
RUN_TAG and the broker identity (2026-12-04, pcont review M1 and C1): on a VERSION 2 bitstream
every START (plain or CONTINUE) is preceded by a write of one fresh random non-zero tag to each
die's RUN_TAG (0x0B8), which the START latches; `tag=` is printed only if every die reads it back
after the run (else `tag=none`). `broker=` is the broker's `status` broker_id (pid and a nonce
fresh per broker process) read before the first write, and printed only if it still reads the
same after the run (else `broker=none`). --expect-tag T and --expect-broker ID (with
--continue-at) refuse before any write unless every die's RUN_TAG reads T and the broker's id is
ID: a RUN_COUNT can alias across a reload, and a broker restart is how a rezero (a USER4 zero of
the GDN state that moves no position) happens. The dies also refuse on their own while STATUS
bit 19 HOST_WROTE is set (a host-path seam write since the last START; this tool's own
--dump-xout is one, so a run with it is never continued).

--tp3 --tp-row-base R0,R1 [--tp-ab-mask 0xF] [--tp-ba-mask 0xF] [--tp-epoch E] [--tp-t-hb-us 2]
      [--tp-t-rto-us 20] [--tp-t-fatal-us 100000] [--tp-base 0x30000] [--tp3-json PATH]
      [--emb-base2 ADDR | --emb-manifest2 M]
(--row-src gather: die 1's table base is --emb-base2 or --emb-manifest2's hbm.emb_gather.base; with
--emb-base alone both dies get that base; --emb-manifest without die 1's source is refused.)
(2026-12-05, TP phase 3, plan docs/superpowers/plans/2026-12-05-jc-tp-phase3.md D4 and Task 9;
pair only): both dies run the WHOLE token in ROLE_SINGLE on the same prompt (each embeds every
token itself; tok_loop HAS_LINK false), and the TP link cell (rtl/jc_tp_top.vhd's page at
--tp-base, hw/jc/host/jc_tp3.py's map) carries the partials and the argmax between them. There is
no host relay and no NEED_ROW under the gather. In order, before anything is written: each die's
seam CAPS_FLAGS must show CAP_TP3 (bit 9), its TP page must exist (ID), both GENs must agree,
gtg locked, no RX lane FIFO overflow latched, and every lane the role and masks enable up
(^JCLOOP_FAIL tp3: ...; run jc_tp3.py relink). Then: tok_loop set up on both (ROLE 0); the TP
page written and read back on both (CTRL clear, ROLE 0 on --die / 1 on --die2, one EPOCH for
both that no die has latched, TX_EN/RX_EN from --tp-ab-mask (die 0 TX, die 1 RX) and
--tp-ba-mask (die 1 TX, die 0 RX), CORE_RST 0, T_HB/T_RTO/T_FATAL in cycles of GEN's CLK_MHZ,
ROW_BASE R0 / R1: the LM head split of the programs, required, never assumed); TP START on die 1
then die 0, each proved by the latched epoch and running|ready; tok_loop START on die 1 then
die 0. The loop drains BOTH dies' OUT rings and compares them id for id as they arrive, and
reads both TP STATUS words every iteration: a mismatch, or a latched fatal / peer_abort /
proto_err / ord_err / wrap_err (its werr bits named; bit 6 the RX lane FIFO overflow) /
diverge (DIV_KEY decoded) / err_tp on either die ends the run (JCLOOP_FAIL tp3 ..., both loops
ABORTed). After a clean finish the id lists must be equal and equally long, and the TP STATUS
clean on both. Whatever the outcome, once a TP START was written the counter page of both dies
(jc_tp3.snapshot: registers, STATUS, every counter, per-lane entries with channel and core) goes
to --tp3-json (default <ids-out>.tp3.json) with the run's configuration, ids counts, verdict and
the die temperatures before and after (broker telemetry; --tp3 implies --temps). Under --tp3,
the tok_loop LINK_STATUS preflight is replaced by the TP page's, and --relay fast,
--fault-polarity-at, --continue-at and --resend-policy needed are refused (none of them exists
on this path). --ids-out holds die 0's ids.

Run `run_prompt --jc S --jc-die A [--jc-die2 B] ... --open-only` first: it streams the
programs; this tool never touches them. One broker client at a time.
Prints `timing <n> GOs` (run_prompt's line, so jc_ctxtest.sh's check applies) and ends with
^JCLOOP_DONE ids=<n> reason=<r> or ^JCLOOP_FAIL <why>. NO direct hardware access: it is a
broker client, and a real run is the main session's or Oren's (CLAUDE.md).

IDLE POWER (2026-12-04): before anything else, each die's power page (host 0x21000,
rtl/jc_pwr_ctl.vhd) is read through hw/jc/host/jc_pwr.py's start_guard. A die that is not AWAKE
(ASLEEP, entering sleep, waking) or is DIRTY refuses the run, nothing written:
^JCLOOP_FAIL pwr: JCPWR_GUARD_REFUSED ..., with the `jc_pwr.py wake` hint. --pwr-wake wakes a cleanly ASLEEP
die first (and still refuses under GT_PD_EN, whose wake needs a relink). A bitstream built
without JC_IDLE_PWR reads ID 0 there (tok's s_ctl window answers an unmapped offset 0): no page,
no gate, the guard is a no-op for that die.

FAILURE HANDLING (final review I1, 2026-11-11):
  * before setup, a die whose loop is still RUNNING (an earlier client's run) is ABORTed and
    waited for (up to 5 s; refused if it does not stop): its START would otherwise be ignored
    and it would carry on with the stale run's latched configuration;
  * the run ends as soon as either die stops for a reason other than MAX_NEW or STOP_ID, or
    reads IDLE after its START;
  * every exit other than a clean finish (both dies stopped MAX_NEW/STOP_ID) writes ABORT to
    both dies, so nothing is left running on the card.

WindowUnknown (the broker cannot prove whether a frame ran; ruling 2026-11-11, which reverses
finding 10 for absolute writes):
  * reads, and writes of an ABSOLUTE value (ABSOLUTE below: OUT_ACK, LINK_CREDIT, ROW_EXP,
    ROW_ADDR, OUT_ADDR, PROMPT_ADDR and the configuration registers) are retried: writing the
    same value twice is harmless;
  * CTRL pulses (START, ABORT, RESEND, ROW_READY, CLEAR) are never retried: the state is read
    back, and the run goes on only if the read-back proves the pulse landed, else JCLOOP_FAIL;
  * NEXT_TOKEN (a duplicate re-arms it) is never retried: JCLOOP_FAIL;
  * ROW_DATA / PROMPT_DATA (auto-incrementing windows) keep their re-seek-and-resend loops.
Die B's TMO_LINK is written 0xFFFFFFFF in setup (final review I2): its link wait spans die A's
position and the host relay.
"""
import argparse, json, os, signal, socket, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, ".."))

REG = dict(RUN_TAG=0x0B8, ID=0x000, CAPS=0x008, CTRL=0x00C, STATUS=0x010, POS=0x014, N_GEN=0x018,
           PROMPT_LEN=0x01C, MAX_NEW=0x020, ROW_SRC=0x024, ROLE=0x028, TMO_LINK=0x030, RESEND_CAP=0x034,
           ROW_TOK=0x044, NEXT_TOKEN=0x048, ROW_EXP=0x04C, ROW_ADDR=0x050, ROW_DATA=0x054,
           PROMPT_ADDR=0x058, PROMPT_DATA=0x05C, OUT_COUNT=0x060, OUT_ACK=0x064, OUT_ADDR=0x068,
           OUT_DATA=0x06C, LAST_ARGMAX=0x070, LINK_CREDIT=0x074, LINK_CONSUMED=0x078, CRC_FAILS=0x08C,
           LINK_DOWNS=0x094, RESENDS=0x098, STOP_ID0=0x0C0,
           LINK_CTRL=0x07C, LINK_STATUS=0x080, FRAMES_SENT=0x084, FRAMES_GOOD=0x088, SEQPOS_BAD=0x090,
           EMB_BASE_LO=0x0A0, EMB_BASE_HI=0x0A4, VERSION=0x004, START_POS=0x0B0, RUN_COUNT=0x0B4)
SEAM = 0xE000                             # server/fk33_seam.h:227
S_WIN_SEL, S_WIN_ADDR, S_WIN_DATA, S_XEXP_OUT = 0x58, 0x5C, 0x60, 0xA4
# registers whose write is an absolute value: a WindowUnknown write is simply written again
ABSOLUTE = frozenset(["PROMPT_LEN", "MAX_NEW", "ROW_SRC", "ROLE", "TMO_LINK", "RESEND_CAP",
                      "ROW_EXP", "ROW_ADDR", "PROMPT_ADDR", "OUT_ACK", "OUT_ADDR", "LINK_CREDIT",
                      "STOP_ID0", "LINK_CTRL", "EMB_BASE_LO", "EMB_BASE_HI", "START_POS", "RUN_TAG"])
# START_CONT: START with CONTINUE (bit 5, rtl/tok_loop_regs.vhd under the CONTINUE generic)
CTRL_BITS = dict(START=1, ABORT=2, RESEND=4, ROW_READY=8, CLEAR=16, START_CONT=1 | 32)
REASONS = ["none", "MAX_NEW", "STOP_ID", "MAXPOS", "ABORT", "ENGINE_ERR", "ENGINE_TIMEOUT",
           "SEAM_ERR", "LINK_TIMEOUT", "LINK_RETRY_EXHAUSTED", "BAD_CONFIG", "SEQ_RESET_FAIL",
           "GATHER_ERR", "CONT_REFUSED"]
VERSION_CONT = 2                          # rtl/tok_loop_pkg.vhd TL_VERSION_CONT
OK_REASONS = {1, 2}                       # MAX_NEW, STOP_ID
S_IDLE, S_RUN, S_STOPPED = 0, 1, 2
ID_MAGIC = 0x544C5031
TMO_LINK_MAX = 0xFFFFFFFF                 # rtl/tok_loop_pkg.vhd TMO_LINK_DEFAULT
SRC_GATHER, SRC_HOST, SRC_LINK = 0, 1, 2  # rtl/tok_loop_pkg.vhd
CAPS_HAS_GATHER = 1 << 16                 # rtl/tok_loop.vhd CAPS: HAS_LINK 17, HAS_GATHER 16, N_EMBD 15:0
# LINK_STATUS bits 3..0 (rtl/tok_loop_pkg.vhd:87-88): TX_UP 0, RX_UP 1, GTG_LOCK 2, PLL_LOCK 3.
# A good lane reads 0xD on the sending die (it has no RX lane) and 0xF on the receiving one
# (MEASURED 2026-12-03, docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md). Bits 8 and
# up (PAUSED, BAD, DOWN, ...) are sticky run flags, cleared by START: not part of the verdict.
LS_BITS = (("TX_UP", 0), ("RX_UP", 1), ("GTG_LOCK", 2), ("PLL_LOCK", 3))
LINK_NEED_TX = 0xD                        # sender (--die, role A): TX_UP | GTG_LOCK | PLL_LOCK
LINK_NEED_RX = 0xF                        # receiver (--die2, role B): all four
RELINK_HINT = "run jc_bc_lane.sh relink"


def link_missing(val, need):
    """The names of the LINK_STATUS bits in `need` that `val` lacks ([] = good)."""
    return [n for n, b in LS_BITS if need >> b & 1 and not val >> b & 1]


def link_verdict(tx_name, tx_val, rx_name, rx_val):
    """(ok, text) for a sender/receiver pair of LINK_STATUS reads. text names each die's value
    and, when not ok, which bits are clear on which die."""
    vals = "%s=%#x %s=%#x" % (tx_name, tx_val, rx_name, rx_val)
    miss = [(tx_name, link_missing(tx_val, LINK_NEED_TX)), (rx_name, link_missing(rx_val, LINK_NEED_RX))]
    bad = ["%s lacks %s" % (d, "|".join(m)) for d, m in miss if m]
    if not bad:
        return True, vals
    return False, "%s (%s)" % (vals, "; ".join(bad))


def link_preflight(A, B):
    """Two-die runs, before any setup or START: die A (sender) must read 0xD in LINK_STATUS
    bits 3..0 and die B (receiver) 0xF. Returns None, or the JCLOOP_FAIL line. Read-only.
    A dead lane otherwise shows up only as a stream of RESENDs and B's LINK_TIMEOUT
    (2026-12-03: 22 s of RESENDs after a bridge scan unlocked the GT PLL on both dies)."""
    sa, sb = A.rd("LINK_STATUS"), B.rd("LINK_STATUS")
    good, text = link_verdict(A.name, sa, B.name, sb)
    if good:
        print("jc_loop: link preflight %s: up" % text)
        return None
    return "JCLOOP_FAIL link not up: %s; %s" % (text, RELINK_HINT)


class WindowUnknown(RuntimeError):
    """The broker could not prove whether the request ran."""


def reason_name(r):
    return REASONS[r] if r < len(REASONS) else "reason%d" % r


class Broker:
    def __init__(s, path, plog=None):
        s.k = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.k.connect(path)
        s.f = s.k.makefile("rwb")
        s.plog = plog                     # --phase-log: an open text file, or None
        s.calls = 0                       # broker requests sent (phase log and tests)

    def event(s, name, **kw):
        """A loop event in the phase log (no-op without --phase-log)."""
        if s.plog is not None:
            kw.update(t=round(time.monotonic(), 6), ev=name, call=s.calls)
            s.plog.write(json.dumps(kw, separators=(",", ":")) + "\n")

    def raw(s, req):
        """One request outside the phase log and the call count (the telemetry op)."""
        s.f.write((json.dumps(req, separators=(",", ":")) + "\n").encode()); s.f.flush()
        line = s.f.readline()
        if not line:
            raise ConnectionError("the broker closed the connection")
        return json.loads(line)

    def _send(s, req):
        # compact separators: fk33_transport_jc.c's form, which the fake broker's parser expects
        t0 = time.monotonic() if s.plog is not None else 0.0
        s.f.write((json.dumps(req, separators=(",", ":")) + "\n").encode()); s.f.flush()
        r = json.loads(s.f.readline())
        s.calls += 1
        if s.plog is not None:
            t1 = time.monotonic()
            e = {"t": round(t0, 6), "dt": round(t1 - t0, 6), "die": req.get("die"), "op": req.get("op"),
                 "off": req.get("off"), "ok": bool(r.get("ok")), "call": s.calls}
            if "val" in req:
                e["wv"] = req["val"]
            if "val" in r:
                e["v"] = r["val"]
            if "vals" in r:
                e["v"] = r["vals"]
            s.plog.write(json.dumps(e, separators=(",", ":")) + "\n")
        return r

    def call(s, req, retries=5, retry_write=False, retry_read=False):
        """A WindowUnknown is retried for rd32, for an rdn the caller says is safe to repeat
        (retry_read: --relay fast's block poll) and, when the caller says the write is of an
        absolute value (retry_write), for wr32; anything else gets exactly one attempt and
        raises WindowUnknown (or RuntimeError for any other failure) for the caller to judge."""
        again = (req.get("op") == "rd32" or (retry_write and req.get("op") == "wr32")
                 or (retry_read and req.get("op") == "rdn"))
        for i in range(retries):
            r = s._send(req)
            if r.get("ok"):
                return r
            err = r.get("err", "")
            if "WindowUnknown" not in err:
                raise RuntimeError("broker: %s -> %s" % (req, err))
            if not again or i == retries - 1:
                raise WindowUnknown("broker: %s -> %s" % (req, err))
            if req.get("op") == "wr32":
                print("jc_loop: die %s wr32 %#x WindowUnknown, written again (absolute value)"
                      % (req.get("die"), req.get("off", 0)))
            time.sleep(0.2)


class Die:
    def __init__(s, br, name, base):
        s.br, s.name, s.base = br, name, base

    def rd(s, reg):
        return s.br.call({"die": s.name, "op": "rd32", "off": s.base + REG[reg]})["val"]

    def wr(s, reg, val):
        if reg == "CTRL":
            raise ValueError("CTRL is a pulse register: use Die.ctrl(), which verifies by read-back")
        s.br.call({"die": s.name, "op": "wr32", "off": s.base + REG[reg], "val": val & 0xFFFFFFFF},
                  retry_write=reg in ABSOLUTE)

    def rdblk(s, reg, n):
        """n consecutive registers from `reg` in one bulk read (RD_INC), retried on WindowUnknown:
        callers use it only over ranges whose read side effects are harmless (see BLK_*)."""
        return s.br.call({"die": s.name, "op": "rdn", "off": s.base + REG[reg], "fix": False, "n": n},
                         retry_read=True)["vals"]

    def wrn_fix(s, reg, vals):
        s.br.call({"die": s.name, "op": "wrn", "off": s.base + REG[reg], "fix": True,
                   "vals": [v & 0xFFFFFFFF for v in vals]})

    def ctrl(s, pulse, landed):
        """Write one CTRL pulse, once. On WindowUnknown, `landed()` reads the state back: the run
        goes on only if it proves the pulse took effect."""
        try:
            s.br.call({"die": s.name, "op": "wr32", "off": s.base + REG["CTRL"], "val": CTRL_BITS[pulse]})
        except WindowUnknown:
            if not landed():
                raise RuntimeError("die %s: CTRL %s answered WindowUnknown and the read-back does not "
                                   "show it landed; not retried" % (s.name, pulse))
            print("jc_loop: die %s CTRL %s answered WindowUnknown; read-back shows it landed" % (s.name, pulse))


def state(st):
    return st & 3, (st >> 8) & 0xFF


def start(d, cont=False):
    """START, or START with CONTINUE. A WindowUnknown is judged by read-back: RUN_COUNT moved on
    a VERSION 2 bitstream (every START it takes counts, refused ones too), else the state."""
    before = d.rd("STATUS")
    runs0 = d.rd("RUN_COUNT") if cont else None

    def landed():
        if cont:
            return d.rd("RUN_COUNT") != runs0
        st = d.rd("STATUS")
        return st & 3 == S_RUN or (st & 3 == S_STOPPED and st != before)
    d.ctrl("START_CONT" if cont else "START", landed)


def start_pair(first, second):
    """START two dies with the least host gap between the two CTRL writes (TP phase 3): both
    STATUS pre-reads first, then the two writes back to back, so the gap is ONE broker round trip
    (the first write's reply) instead of two.  2026-12-07: with start(B); start(A) die B's first TP
    exchange waited 20-25 ms for A in passing runs and 32.43 ms in one failing run, which crossed the
    sequencer watchdog (4.05M cycles at 125 MHz) and wedged both engines (tp1-ledger.md)."""
    before = {d.name: d.rd("STATUS") for d in (first, second)}

    def landed_of(d):
        def landed():
            st = d.rd("STATUS")
            return st & 3 == S_RUN or (st & 3 == S_STOPPED and st != before[d.name])
        return landed
    first.ctrl("START", landed_of(first))
    second.ctrl("START", landed_of(second))


def abort_and_wait(d, wait_s=5.0):
    d.ctrl("ABORT", lambda: d.rd("STATUS") & 3 != S_RUN)
    t0 = time.time()
    while d.rd("STATUS") & 3 == S_RUN:
        if time.time() - t0 > wait_s:
            raise RuntimeError("die %s: still running %.0f s after ABORT; refusing to set it up" % (d.name, wait_s))
        time.sleep(0.05)


def emb_base_of(a):
    """The gather's table base: --emb-base, or hbm.emb_gather.base of --emb-manifest (the die-A
    image tools/emb_gather_place.py wrote). 4 KB aligned and inside the 33-bit HBM map, as
    rtl/embed_gather.vhd requires (a misaligned base is its err_code 1)."""
    if a.emb_manifest:
        g = (json.load(open(a.emb_manifest)).get("hbm") or {}).get("emb_gather")
        if not g:
            raise ValueError("%s has no hbm.emb_gather: not an image with the table placed" % a.emb_manifest)
        base = int(g["base"])
    else:
        base = a.emb_base
    if base % 4096 or not 0 <= base < 1 << 33:
        raise ValueError("EMB_BASE %#x is not a 4 KB-aligned 33-bit HBM address" % base)
    return base


def setup_gather(d, base):
    """Die A on the on-card gather (spec 2026-12-02 option E2): the bitstream must have it, and
    EMB_BASE must read back what was written before START latches the run."""
    caps = d.rd("CAPS")
    if not caps & CAPS_HAS_GATHER:
        raise RuntimeError("die %s: CAPS %#x has no HAS_GATHER; this bitstream cannot gather rows"
                           % (d.name, caps))
    d.wr("EMB_BASE_LO", base & 0xFFFFFFFF); d.wr("EMB_BASE_HI", base >> 32)
    got = d.rd("EMB_BASE_LO") | ((d.rd("EMB_BASE_HI") & 1) << 32)
    if got != base:
        raise RuntimeError("die %s: EMB_BASE reads back %#x, wrote %#x" % (d.name, got, base))
    print("jc_loop: die %s row source gather, EMB_BASE %#x" % (d.name, base))


def row_source(a):
    # getattr: other callers (tools/jc/jc_link_soak.py) build their own Namespace without it
    if getattr(a, "row_src", "host") == "gather":
        return None
    if a.synthetic:
        import tok_loop_model as M
        return lambda tok, n: M.synth_row(tok, n)
    import embed_gather as EG
    pt = EG.PackedTensor(a.mv4i)
    return lambda tok, n: pt.row_bfp(tok, recipe=EG.RECIPE_WIDE)


def send_row(d, row_of, n):
    """Answer NEED_ROW. ROW_DATA auto-increments, so a failed bulk write is redone from
    ROW_ADDR 0; ROW_READY is re-sent only while the same position still needs its row."""
    pos, tok = d.rd("POS"), d.rd("ROW_TOK")
    mant, exp = row_of(tok, n)
    for attempt in range(3):
        try:
            d.wr("ROW_EXP", exp); d.wr("ROW_ADDR", 0)
            d.wrn_fix("ROW_DATA", [m & 0xFFFF for m in mant])
            break
        except RuntimeError:
            if attempt == 2:
                raise
    st = d.rd("STATUS")
    if st & 4 and d.rd("POS") == pos:
        def landed():
            s2 = d.rd("STATUS")
            return not (s2 & 4) or d.rd("POS") != pos or s2 & 3 != S_RUN
        d.ctrl("ROW_READY", landed)


def broker_id(br):
    """The broker's identity (`status` broker_id: pid and a per-process nonce), or None when the
    broker does not report one (an older jc_broker.py)."""
    try:
        r = br.raw({"op": "status"})
    except ValueError:
        return None
    b = r.get("broker_id") if isinstance(r, dict) and r.get("ok") else None
    return b if isinstance(b, str) and b and " " not in b else None


def new_tag():
    """A random non-zero RUN_TAG (0 is what a START latches when nobody wrote one)."""
    while True:
        t = int.from_bytes(os.urandom(4), "little")
        if t:
            return t


def continue_preflight(dies, at, expect_runs, expect_tag=None, expect_broker=None, broker_now=None,
                       vers=None):
    """--continue-at, before any write: every die must be a CONTINUE bitstream (VERSION 2) and,
    with --expect-runs / --expect-tag / --expect-broker, read the RUN_COUNT and RUN_TAG the caller
    recorded, behind the same broker. None, or the JCLOOP_FAIL line."""
    for k, d in enumerate(dies):
        v = vers[k] if vers is not None else d.rd("VERSION")
        if v < VERSION_CONT:
            return ("JCLOOP_FAIL --continue-at %d: die %s tok_loop VERSION %d has no CONTINUE (needs %d); "
                    "nothing was written" % (at, d.name, v, VERSION_CONT))
    if expect_runs is not None:
        for d, want in zip(dies, expect_runs):
            got = d.rd("RUN_COUNT")
            if got != want:
                return ("JCLOOP_FAIL --continue-at %d: die %s RUN_COUNT %d, expected %d (another START "
                        "since the held run); CONT_REFUSED by the host, nothing was written"
                        % (at, d.name, got, want))
    if expect_tag is not None:
        for d in dies:
            got = d.rd("RUN_TAG")
            if got != expect_tag:
                return ("JCLOOP_FAIL --continue-at %d: die %s RUN_TAG %#010x, expected %#010x (another "
                        "START, or a reset, since the held run); CONT_REFUSED by the host, nothing was "
                        "written" % (at, d.name, got, expect_tag))
    if expect_broker is not None and broker_now != expect_broker:
        return ("JCLOOP_FAIL --continue-at %d: broker changed (%s, expected %s: a restart, e.g. a "
                "rezero, since the held run); CONT_REFUSED by the host, nothing was written"
                % (at, broker_now, expect_broker))
    return None


def setup(d, prompt, max_new, stop, role, src, cap, start_pos=None, tag=None):
    if d.rd("ID") != ID_MAGIC:
        raise RuntimeError("die %s: no tok_loop at %#x (ID %#x)" % (d.name, d.base, d.rd("ID")))
    if tag is not None:
        d.wr("RUN_TAG", tag)              # latched (and consumed) by the START below
    if start_pos is not None:
        d.wr("START_POS", start_pos)
        if d.rd("START_POS") != start_pos:
            raise RuntimeError("die %s: START_POS reads back %d, wrote %d" % (d.name, d.rd("START_POS"), start_pos))
    d.wr("PROMPT_LEN", len(prompt)); d.wr("MAX_NEW", max_new)
    d.wr("STOP_ID0", stop if stop >= 0 else 0xFFFFFFFF)
    d.wr("ROLE", role); d.wr("ROW_SRC", src); d.wr("RESEND_CAP", cap)
    if role == 2:
        d.wr("TMO_LINK", TMO_LINK_MAX)
    if role == 1:
        d.wr("LINK_CREDIT", 0)
    for attempt in range(3):   # re-seek PROMPT_ADDR and resend the whole prompt, never a blind
        try:                   # retry of a bulk write that may have partly landed
            d.wr("PROMPT_ADDR", 0)
            d.wrn_fix("PROMPT_DATA", prompt)
            break
        except RuntimeError:
            if attempt == 2:
                raise


def _event(d, name, **kw):
    """A phase-log event through d's broker, if it has one (unit tests pass bare fakes)."""
    ev = getattr(getattr(d, "br", None), "event", None)
    if ev is not None:
        ev(name, **kw)


def drain(d, got, stream=None):
    """The one place `got` grows: streaming here (if `stream` is set) writes each newly
    drained id exactly once, in order, as soon as it is known. A write failure
    (BrokenPipeError/OSError) is not swallowed: it propagates so run()'s finally treats it
    as a stop request and aborts both dies."""
    n = d.rd("OUT_COUNT")
    if n > len(got):
        _event(d, "tok_seen", die=getattr(d, "name", None), n=n)
    while len(got) < n:
        d.wr("OUT_ADDR", len(got))
        v = d.rd("OUT_DATA")
        got.append(v)
        if stream is not None:
            stream.write("%d\n" % v)
            stream.flush()
    d.wr("OUT_ACK", len(got))


def resend(A):
    r0 = A.rd("RESENDS")

    def landed():
        st = A.rd("STATUS")
        return A.rd("RESENDS") != r0 or state(st)[1] == 9
    A.ctrl("RESEND", landed)


def dump_xout(br, die, n, path):
    """run_prompt --dump-xout's file from the seam's window 3, after the loop stopped and
    released the seam. WIN_SEL/WIN_ADDR are absolute (retried); a failed bulk read of the
    auto-incrementing WIN_DATA is redone from WIN_ADDR 0, never resumed."""
    for attempt in range(3):
        try:
            br.call({"die": die, "op": "wr32", "off": SEAM + S_WIN_SEL, "val": 3}, retry_write=True)
            br.call({"die": die, "op": "wr32", "off": SEAM + S_WIN_ADDR, "val": 0}, retry_write=True)
            vals = br.call({"die": die, "op": "rdn", "off": SEAM + S_WIN_DATA, "fix": True, "n": n})["vals"]
            break
        except WindowUnknown:
            if attempt == 2:
                raise
    e = br.call({"die": die, "op": "rd32", "off": SEAM + S_XEXP_OUT})["val"]
    e = e - (1 << 32) if e >= (1 << 31) else e
    with open(path, "w") as f:
        f.write("exp %d\n" % e)
        f.write("".join("%d\n" % ((v & 0xFFFF) - 0x10000 if v & 0x8000 else v & 0xFFFF) for v in vals))


def polarity_fault(A, B):
    """Plan Task 8 Step 1(a): invert A's TX polarity until B pauses (or 10 s), restore it,
    wait for B's rx_channel_up (or 10 s). Returns (paused, handled) where `handled` is one
    less than B's CRC_FAILS + LINK_DOWNS, so the relay issues exactly one RESEND."""
    A.wr("LINK_CTRL", 4)
    t1 = time.time()
    while not (B.rd("STATUS") & 0x10) and time.time() - t1 < 10:
        pass
    paused = bool(B.rd("STATUS") & 0x10)
    print("jc_loop: fault: TX polarity inverted on %s; %s paused=%d crc_fails=%d link_downs=%d"
          % (A.name, B.name, paused, B.rd("CRC_FAILS"), B.rd("LINK_DOWNS")))
    A.wr("LINK_CTRL", 0)
    t1 = time.time()
    while not (B.rd("LINK_STATUS") & 2) and time.time() - t1 < 10:
        pass
    return paused, B.rd("CRC_FAILS") + B.rd("LINK_DOWNS") - 1


def decode(a, A, B, prompt, stream=None):
    """The run proper. Returns (line, clean)."""
    n = A.rd("CAPS") & 0xFFFF
    row_of = row_source(a)
    for d in [A] + ([B] if B else []):       # I1: an earlier client's run still going
        st = d.rd("STATUS")
        if st & 3 == S_RUN:
            print("jc_loop: die %s was running (position %d); ABORT and wait" % (d.name, d.rd("POS")))
            abort_and_wait(d)
    src_a = SRC_GATHER if getattr(a, "row_src", "host") == "gather" else SRC_HOST
    cont_at = getattr(a, "continue_at", None)
    dies = [A] + ([B] if B else [])
    vers = [d.rd("VERSION") for d in dies]
    bid0 = broker_id(A.br)
    if cont_at is not None:
        refused = continue_preflight(dies, cont_at, getattr(a, "expect_runs", None),
                                     getattr(a, "expect_tag", None), getattr(a, "expect_broker", None),
                                     bid0, vers)
        if refused:
            return refused, False
    tag = new_tag() if all(v >= VERSION_CONT for v in vers) else None
    if src_a == SRC_GATHER:
        setup_gather(A, emb_base_of(a))
    if B:
        setup(A, prompt, a.max_new, a.stop, 1, src_a, a.resend_max, cont_at, tag)
        setup(B, prompt, a.max_new, a.stop, 2, SRC_LINK, a.resend_max, cont_at, tag)
        start(B, cont_at is not None)
        if cont_at is not None:
            # B checks its seam in a few cycles, far inside one broker round trip: a B that
            # refused is seen here, before A is started and feeds position P (which would
            # leave the two dies one position apart)
            sb, rb_ = state(B.rd("STATUS"))
            if sb == S_STOPPED and rb_ not in OK_REASONS:
                return ("JCLOOP_FAIL die %s stopped %s at --continue-at %d; die %s not started; "
                        "reason A=- B=%s ids=0" % (B.name, reason_name(rb_), cont_at, A.name,
                                                   reason_name(rb_))), False
    else:
        setup(A, prompt, a.max_new, a.stop, 0, src_a, a.resend_max, cont_at, tag)
    start(A, cont_at is not None)
    out, ids = (B or A), []
    relayed = credit = handled = 0
    fault_done = fault_paused = False
    t0 = time.time()
    fast = B is not None and getattr(a, "relay", "legacy") == "fast"
    if fast:
        r = relay_fast(a, A, B, stream, row_of, n, len(prompt))
        if isinstance(r, tuple):
            return r
        ids = r
    while not fast:
        sa = A.rd("STATUS")
        sb = B.rd("STATUS") if B else sa
        bad = []
        for d, st in ((A, sa), (B, sb)) if B else ((A, sa),):
            s, r = state(st)
            if s == S_IDLE:
                bad.append("die %s reads IDLE after START" % d.name)
            elif s == S_STOPPED and r not in OK_REASONS:
                bad.append("die %s stopped %s" % (d.name, reason_name(r)))
        if bad:
            drain(out, ids, stream)
            ra, rb = state(sa)[1], state(sb)[1]
            return ("JCLOOP_FAIL %s; reason A=%s B=%s ids=%d"
                    % ("; ".join(bad), reason_name(ra), reason_name(rb) if B else "-", len(ids))), False
        if sa & 4:
            if row_of is None:
                raise RuntimeError("die %s raised NEED_ROW under --row-src gather" % A.name)
            send_row(A, row_of, n)
        drain(out, ids, stream)
        if B:
            c = B.rd("LINK_CONSUMED")
            if c != credit:
                credit = c; A.wr("LINK_CREDIT", c)
            while relayed < len(ids):
                A.wr("NEXT_TOKEN", ids[relayed]); relayed += 1
                A.br.event("next_tok", n=relayed)
            A.wr("OUT_ACK", A.rd("OUT_COUNT"))       # A's ring holds the relayed ids: keep it drained
            if a.fault_polarity_at and not fault_done and len(ids) >= a.fault_polarity_at:
                fault_paused, handled = polarity_fault(A, B)
                fault_done = True
                sb = B.rd("STATUS")
            if sb & 0x10:
                fails = B.rd("CRC_FAILS") + B.rd("LINK_DOWNS")
                if fails > handled:
                    handled = fails
                    A.br.event("pause_seen", fails=fails)
                    bpos = B.rd("POS")
                    resend(A)
                    A.br.event("resend", pos=bpos)
                    print("jc_loop: die %s paused at position %d, RESEND on %s" % (B.name, bpos, A.name))
            if (sa & 3) == S_STOPPED and (sb & 3) == S_RUN:
                abort_and_wait(B)
        if (sa & 3) == S_STOPPED and (sb & 3) == S_STOPPED:
            break
        if time.time() - t0 > a.timeout_s:
            raise RuntimeError("timeout after %d s at position %d" % (a.timeout_s, A.rd("POS")))
    drain(out, ids, stream)
    sa = A.rd("STATUS"); sb = B.rd("STATUS") if B else sa
    if B:   # the run's link counters, for the drop-cause record (spec section 3); no side effects
        fg, crc, spb, dn = B.rdblk("FRAMES_GOOD", 4)
        fs = A.rd("FRAMES_SENT"); rs = A.rd("RESENDS")
        print("jc_loop: link %s frames_sent %d resends %d; %s frames_good %d crc_fails %d seqpos_bad %d "
              "link_downs %d" % (A.name, fs, rs, B.name, fg, crc, spb, dn))
    ra, rb = state(sa)[1], state(sb)[1]
    with open(a.ids_out, "w") as f:
        f.write("".join("%d\n" % t for t in ids))
    print("timing %d GOs" % (len(prompt) + len(ids) - 1 if ids else len(prompt)))
    pre = "FAULT_PAUSED=%d " % fault_paused if a.fault_polarity_at else ""
    if ra not in OK_REASONS or rb not in OK_REASONS:
        return pre + "JCLOOP_FAIL reason A=%s B=%s ids=%d" % (reason_name(ra), reason_name(rb) if B else "-",
                                                               len(ids)), False
    if a.fault_polarity_at and not fault_done:
        return pre + "JCLOOP_FAIL the fault was never injected (%d ids < %d)" % (len(ids), a.fault_polarity_at), False
    if a.dump_xout:
        dump_xout(A.br, A.name, n, a.dump_xout)
    if a.dump_xout2 and B:
        dump_xout(B.br, B.name, n, a.dump_xout2)
    runs_line(A, B, tag, bid0)
    return pre + "JCLOOP_DONE ids=%d reason=%s" % (len(ids), reason_name(rb if B else ra)), True


def runs_line(A, B, tag=None, bid0=None):
    """After a clean finish on a VERSION 2 bitstream: JCLOOP_RUNS, the RUN_COUNT, RUN_TAG and
    broker identity a later --continue-at --expect-runs/--expect-tag/--expect-broker must find
    (llmvhdl_server.py records them with the held ids). tag=none / broker=none when the dies do
    not read back this run's tag or the broker is not the one the run started on."""
    dies = [A] + ([B] if B else [])
    if all(d.rd("VERSION") >= VERSION_CONT for d in dies):
        counts = " ".join("%s=%d" % (d.name, d.rd("RUN_COUNT")) for d in dies)
        tag_ok = tag is not None and all(d.rd("RUN_TAG") == tag for d in dies)
        bid1 = broker_id(A.br)
        print("JCLOOP_RUNS %s tag=%s broker=%s" % (counts, ("%#010x" % tag) if tag_ok else "none",
                                                 bid1 if (bid1 is not None and bid1 == bid0) else "none"))


# --relay fast's block poll of die B: OUT_COUNT (0x060) through RESENDS (0x098), one rdn. Its
# only read side effect is OUT_DATA (0x06C) advancing B's OUT_ADDR; drain() seeks OUT_ADDR before
# every OUT_DATA read, so nothing depends on it. PROMPT_DATA (0x05C) is outside the range.
BLK_FIRST, BLK_LAST = "OUT_COUNT", "RESENDS"
BLK_N = (REG[BLK_LAST] - REG[BLK_FIRST]) // 4 + 1
assert BLK_N == 15
BI = {k: (REG[k] - REG[BLK_FIRST]) // 4 for k in ("OUT_COUNT", "LAST_ARGMAX", "LINK_CONSUMED",
                                                   "LINK_STATUS", "CRC_FAILS", "LINK_DOWNS",
                                                   "SEQPOS_BAD", "FRAMES_GOOD")}
LS_PAUSED = 1 << 8                        # rtl/tok_loop_pkg.vhd LS_PAUSED: LINK_STATUS bit 8 = STATUS bit 4
HK_SECS = 0.25                            # --relay fast: both dies' STATUS at least this often while idle


def relay_fast(a, A, B, stream, row_of=None, n_embd=0, plen=0):
    """--relay fast's decode loop (spec 2026-12-02-jc-host-relay-design.md). Returns the drained
    ids on a clean finish (both dies STOPPED MAX_NEW/STOP_ID), or (line, False) on a failure.

    Per iteration: one block read of die B. Then, only if something happened, die A at once:
    NEXT_TOKEN from B's LAST_ARGMAX (tok_loop_fsm sets last_arg before F_PUSH bumps n_gen, so a
    block that shows the new OUT_COUNT already holds its id), RESEND if CRC_FAILS + LINK_DOWNS
    rose while B is paused, LINK_CREDIT if LINK_CONSUMED moved. Then the housekeeping that legacy
    does every iteration (both dies' STATUS, A's OUT_ACK, B's drain and OUT_ACK), after a relay
    or every HK_SECS, off the critical path. The drained ids must equal the relayed ones.
    With host rows (row_of set) die A's STATUS is also read every iteration for NEED_ROW: that
    costs a die switch per poll, so the fast path proper is --row-src gather.

    --resend-policy needed: see the module docstring. `bound` is the most frames die A can
    have sent; a LINK_DOWNS-only pause with FRAMES_GOOD >= bound is skipped (resend_skip)."""
    needed = getattr(a, "resend_policy", "always") == "needed"
    hold = float(getattr(a, "resend_hold_s", 1.0))
    handled_crc = 0                       # CRC_FAILS at the last answered pause (needed policy)
    wd_key, wd_t = None, time.time()      # watchdog: (FRAMES_GOOD, bound) and when it last moved
    relayed, sent = 0, []                 # ids written to A's NEXT_TOKEN, in order
    ids = []                              # ids drained from B's OUT ring (drain() is the only writer)
    credit = handled = 0
    prev_c = (0, 0, 0, 0)                 # B's CRC_FAILS, LINK_DOWNS, SEQPOS_BAD, FRAMES_GOOD at the last pause
    acked_a = 0
    t0 = time.time()
    t_hk = 0.0
    while True:
        v = B.rdblk(BLK_FIRST, BLK_N)
        ngen, last = v[BI["OUT_COUNT"]], v[BI["LAST_ARGMAX"]]
        consumed, lstat = v[BI["LINK_CONSUMED"]], v[BI["LINK_STATUS"]]
        fails = v[BI["CRC_FAILS"]] + v[BI["LINK_DOWNS"]]
        hk = False
        if ngen > relayed:
            A.br.event("tok_seen", die=B.name, n=ngen)
            if ngen != relayed + 1:       # each id needs our NEXT_TOKEN first: a step of 2 means
                return ("JCLOOP_FAIL relay: die %s OUT_COUNT went %d -> %d in one poll; the "
                        "LAST_ARGMAX ordering argument does not hold" % (B.name, relayed, ngen)), False
            tok = last
            A.wr("NEXT_TOKEN", tok); relayed += 1; sent.append(tok)
            A.br.event("next_tok", n=relayed)
            hk = True
        good = v[BI["FRAMES_GOOD"]]
        bound = min(credit + 1, plen + relayed)       # frames die A can have sent so far
        if needed:
            key = (good, bound)                       # restarts on a new frame or a relay/credit
            if key != wd_key:
                wd_key, wd_t = key, time.time()
            elif good < bound and time.time() - wd_t >= hold:
                A.br.event("resend_watchdog", frames_good=good, bound=bound)
                resend_fast(A)
                A.br.event("resend", pos=consumed)
                print("jc_loop: die %s holds %d frames of %d with no counter moving for %.1f s, RESEND on %s"
                      % (B.name, good, bound, hold, A.name))
                wd_t = time.time()
        if fails > handled and lstat & LS_PAUSED:
            handled = fails
            c = (v[BI["CRC_FAILS"]], v[BI["LINK_DOWNS"]], v[BI["SEQPOS_BAD"]], v[BI["FRAMES_GOOD"]])
            A.br.event("pause_seen", fails=fails, crc=c[0], downs=c[1], seqpos_bad=c[2], frames_good=c[3])
            crc_rose = c[0] > handled_crc
            handled_crc = c[0]
            d = [x - y for x, y in zip(c, prev_c)]
            prev_c = c
            if needed and not crc_rose and good >= bound:
                A.br.event("resend_skip", frames_good=good, bound=bound)
                print("jc_loop: die %s paused at position %d on a link-down with every frame held (%d of %d), "
                      "no RESEND (crc_fails +%d link_downs +%d seqpos_bad +%d frames_good +%d)"
                      % (B.name, consumed, good, bound, d[0], d[1], d[2], d[3]))
            else:
                resend_fast(A)
                A.br.event("resend", pos=consumed)
                # the counter deltas since the last pause settle whether drops hit the frame in flight
                # (spec section 3): SEQPOS_BAD rising after a RESEND means it re-sent a frame B had
                print("jc_loop: die %s paused at position %d, RESEND on %s (crc_fails +%d link_downs +%d "
                      "seqpos_bad +%d frames_good +%d)" % (B.name, consumed, A.name, d[0], d[1], d[2], d[3]))
        if consumed != credit:
            credit = consumed; A.wr("LINK_CREDIT", consumed)
        if row_of is not None and A.rd("STATUS") & 4:   # after the relay: off its critical path
            send_row(A, row_of, n_embd)
        now = time.time()
        if not (hk or now - t_hk >= HK_SECS):
            if now - t0 > a.timeout_s:
                raise RuntimeError("timeout after %d s at position %d" % (a.timeout_s, A.rd("POS")))
            continue
        # ---- housekeeping (legacy's every-iteration work), A first: we are on A after a relay
        t_hk = now
        A.br.event("housekeep")
        sa, _posa, ngen_a = A.rdblk("STATUS", 3)
        if ngen_a != acked_a:
            A.wr("OUT_ACK", ngen_a); acked_a = ngen_a   # A's ring holds the relayed ids
        drain(B, ids, stream)
        sb = B.rd("STATUS")
        k = min(len(ids), len(sent))     # B may have pushed an id after the block read: relayed next poll
        if ids[:k] != sent[:k]:
            return ("JCLOOP_FAIL relay mismatch: relayed %s, die %s's OUT holds %s"
                    % (sent[-4:], B.name, ids[-4:])), False
        bad = []
        for d, st in ((A, sa), (B, sb)):
            st_, r = state(st)
            if st_ == S_IDLE:
                bad.append("die %s reads IDLE after START" % d.name)
            elif st_ == S_STOPPED and r not in OK_REASONS:
                bad.append("die %s stopped %s" % (d.name, reason_name(r)))
        if bad:
            return ("JCLOOP_FAIL %s; reason A=%s B=%s ids=%d"
                    % ("; ".join(bad), reason_name(state(sa)[1]), reason_name(state(sb)[1]), len(ids))), False
        if (sa & 3) == S_STOPPED and (sb & 3) == S_RUN:
            abort_and_wait(B)
        if (sa & 3) == S_STOPPED and (sb & 3) == S_STOPPED:
            return ids
        if time.time() - t0 > a.timeout_s:
            raise RuntimeError("timeout after %d s at position %d" % (a.timeout_s, A.rd("POS")))


def resend_fast(A):
    """One RESEND pulse with no read before it. On WindowUnknown it is pulsed once more instead of
    proved by read-back (ruling 2026-12-02, spec section 5, departing from the 2026-11-11 rule for
    this pulse only): a duplicate RESEND re-sends a frame die B already holds, which B refuses as
    SEQPOS_BAD; that raises its `bad` flag, which gates only the link timeout counter, and the next
    good frame clears it. It costs one count against RESEND_CAP. A read-back proof would need a
    RESENDS baseline read before every pulse (~5.4 ms on the critical path) and is still wrong
    when A drops a pulse with no frame held. A second WindowUnknown fails the run."""
    try:
        A.br.call({"die": A.name, "op": "wr32", "off": A.base + REG["CTRL"], "val": CTRL_BITS["RESEND"]})
    except WindowUnknown:
        print("jc_loop: die %s CTRL RESEND answered WindowUnknown; pulsed once more (a duplicate is "
              "refused by die B as SEQPOS_BAD)" % A.name)
        A.br.call({"die": A.name, "op": "wr32", "off": A.base + REG["CTRL"], "val": CTRL_BITS["RESEND"]})


def _say(msg):
    """print(), but a broken stdout (the ids-stream case, or a dropped ssh pipe) must not
    stop the rest of abort_all's work."""
    try:
        print(msg)
    except OSError:
        pass


def abort_all(dies):
    """I1: on any exit but a clean finish, ABORT every die (best effort: one failure must not
    stop the next die's ABORT). An ABORT to a die that is not running does nothing."""
    for d in dies:
        try:
            d.ctrl("ABORT", lambda d=d: d.rd("STATUS") & 3 != S_RUN)
            _say("jc_loop: ABORT sent to die %s" % d.name)
        except Exception as e:                   # report, keep going: the other die still needs it
            _say("jc_loop: ABORT to die %s failed: %s" % (d.name, e))


def _jc_pwr():
    """hw/jc/host/jc_pwr.py, imported on first use. It imports this module as `jc_loop`; when
    this file runs as __main__, that name is pointed at this very module first, so both share
    one WindowUnknown class (jc_pwr judges a CMD write's WindowUnknown by read-back). Found
    beside this file's repo, else beside any tools/jc on sys.path (a copy of this file run from
    elsewhere, as the relay tests' mutants are, with PYTHONPATH at the repo's tools/jc)."""
    sys.modules.setdefault("jc_loop", sys.modules[__name__])
    for base in [HERE] + [p for p in sys.path if p]:
        host = os.path.normpath(os.path.join(base, "..", "..", "hw", "jc", "host"))
        if os.path.isfile(os.path.join(host, "jc_pwr.py")):
            if host not in sys.path:
                sys.path.insert(0, host)
            break
    import jc_pwr
    return jc_pwr


def pwr_guard(br, names, wake=False, say=None):
    """Idle power (2026-12-04): before anything is written, every die's power page
    (hw/jc/host/jc_pwr.py start_guard: its register map, its reads). A die that is not AWAKE
    (asleep, entering sleep, waking) or is DIRTY refuses the run with the wake hint; with
    `wake` (--pwr-wake) a cleanly ASLEEP die is woken first. No-op on a die without the page
    (a bitstream built without JC_IDLE_PWR reads ID 0 there). Returns None, or the
    JCLOOP_FAIL line."""
    P = _jc_pwr()
    ok, line = P.start_guard([P.Pwr(br, n) for n in names], wake=wake, say=say or _say)
    _say("jc_loop: pwr " + line)
    return None if ok else "JCLOOP_FAIL pwr: " + line


def _jc_tp3():
    """hw/jc/host/jc_tp3.py (the TP3 page's map and helpers), imported on first use, the way
    _jc_pwr() finds jc_pwr.py."""
    sys.modules.setdefault("jc_loop", sys.modules[__name__])
    for base in [HERE] + [p for p in sys.path if p]:
        host = os.path.normpath(os.path.join(base, "..", "..", "hw", "jc", "host"))
        if os.path.isfile(os.path.join(host, "jc_tp3.py")):
            if host not in sys.path:
                sys.path.insert(0, host)
            break
    import jc_tp3
    return jc_tp3


S_CAPS_FLAGS = 0x4C                       # server/fk33_seam.h FK33_SEAM_CAPS_FLAGS
CAP_TP3 = 1 << 9                          # FK33_CAP_TP3 (rtl/fk33_seam.vhd CAP_TP3)


def tp3_cfg(a, T):
    """(roles, masks) of the pair: die 0 role 0, die 1 role 1; masks (TX_EN, RX_EN) per die."""
    roles = {a.die: 0, a.die2: 1}
    masks = {a.die: (a.tp_ab_mask, a.tp_ba_mask), a.die2: (a.tp_ba_mask, a.tp_ab_mask)}
    return roles, masks


def tp3_preflight(a, br):
    """Read-only, before any write: CAP_TP3 on both seams, then jc_tp3.preflight on both pages.
    Returns (tps, gens, None) or (None, None, the JCLOOP_FAIL line)."""
    T = _jc_tp3()
    roles, masks = tp3_cfg(a, T)
    for n in (a.die, a.die2):
        c = br.call({"die": n, "op": "rd32", "off": SEAM + S_CAPS_FLAGS})["val"]
        if not c & CAP_TP3:
            return None, None, ("JCLOOP_FAIL tp3: die %s seam CAPS_FLAGS %#x has no CAP_TP3 (bit 9): not a "
                                "phase 3 card; nothing was written" % (n, c))
    tps = [T.Tp(br, n, a.tp_base) for n in (a.die, a.die2)]
    gens, shape = {}, None
    for tp in tps:
        g, why = T.preflight(tp, roles[tp.name], *masks[tp.name], shape=shape)
        if why:
            return None, None, "JCLOOP_FAIL tp3: %s; nothing was written" % why
        gens[tp.name], shape = g, g
    print("jc_loop: tp3 preflight: CAP_TP3, pages, shape %s, lanes up" % shape)
    return tps, gens, None


def tp3_bad(T, tps):
    """[(die, reasons)] of the dies whose TP STATUS shows a latched error (one read each; the
    counter page is read only for a die that has one, to name werr bits / overflowed cores)."""
    bad = []
    for tp in tps:
        st = tp.rd("STATUS")
        if any(st >> T.STATUS_BIT[b] & 1 for b in T.REFUSE):
            bad.append((tp.name, T.refusals(T.snapshot(tp))))
    return bad


def decode_tp3(a, A, B, prompt, tps, gens, rec, stream=None):
    """--tp3's run proper (see the module docstring). Returns (line, clean); fills `rec` (the
    counter dump's record) as it goes, so a run that raises still has one."""
    T = _jc_tp3()
    roles, masks = tp3_cfg(a, T)
    n = A.rd("CAPS") & 0xFFFF
    row_of = row_source(a)
    rec.update(mode="tp3", dies=[a.die, a.die2], roles=roles,
               masks={k: dict(tx_en=v[0], rx_en=v[1]) for k, v in masks.items()},
               row_base={a.die: a.tp_row_base[0], a.die2: a.tp_row_base[1]}, prompt_len=len(prompt),
               max_new=a.max_new, tp_base=a.tp_base)
    for d in (A, B):                         # I1: an earlier client's run still going
        if d.rd("STATUS") & 3 == S_RUN:
            print("jc_loop: die %s was running (position %d); ABORT and wait" % (d.name, d.rd("POS")))
            abort_and_wait(d)
    src = SRC_GATHER if getattr(a, "row_src", "host") == "gather" else SRC_HOST
    vers = [d.rd("VERSION") for d in (A, B)]
    tag = new_tag() if all(v >= VERSION_CONT for v in vers) else None
    if src == SRC_GATHER:
        setup_gather(A, emb_base_of(a))
        two = bool(a.emb_manifest2) or a.emb_base2 is not None     # die 1's own table, else die 0's
        setup_gather(B, emb_base_of(argparse.Namespace(
            emb_manifest=a.emb_manifest2 if two else a.emb_manifest,
            emb_base=a.emb_base2 if two else a.emb_base)))
    for d in (A, B):
        setup(d, prompt, a.max_new, a.stop, 0, src, a.resend_max, None, tag)
    epoch = T.pick_epoch(tps, a.tp_epoch)
    rec["epoch"] = epoch
    for tp, rb in zip(tps, a.tp_row_base):
        g = gens[tp.name]
        timers = T.timers_cycles(g["clk_mhz"], dict(T_HB=a.tp_t_hb_us, T_RTO=a.tp_t_rto_us,
                                                    T_FATAL=a.tp_t_fatal_us))
        rec.setdefault("timers_cycles", {})[tp.name] = timers
        T.configure(tp, roles[tp.name], epoch, masks[tp.name][0], masks[tp.name][1], 0, timers, rb)
    rec["started"] = True
    for tp in reversed(tps):
        T.start(tp, epoch)
    print("jc_loop: tp3 link started on %s and %s, epoch %d, A->B %#x B->A %#x"
          % (B.name, A.name, epoch, a.tp_ab_mask, a.tp_ba_mask))
    start_pair(B, A)
    ids = {A.name: [], B.name: []}
    t0 = time.time()
    while True:
        sts = {}
        for d in (A, B):
            st = d.rd("STATUS")
            sts[d.name] = st
            if st & 4:
                if row_of is None:
                    raise RuntimeError("die %s raised NEED_ROW under --row-src gather" % d.name)
                send_row(d, row_of, n)
            drain(d, ids[d.name], stream if d is A else None)
        x, y = ids[A.name], ids[B.name]
        k = min(len(x), len(y))
        if x[:k] != y[:k]:
            i = next(j for j in range(k) if x[j] != y[j])
            rec.update(ids={d: len(v) for d, v in ids.items()}, first_mismatch=i)
            return ("JCLOOP_FAIL tp3: ids differ across dies at index %d: %s=%d %s=%d"
                    % (i, A.name, x[i], B.name, y[i])), False
        bad = tp3_bad(T, tps)
        if bad:
            rec["ids"] = {d: len(v) for d, v in ids.items()}
            return ("JCLOOP_FAIL tp3: link latched %s; ids=%d"
                    % ("; ".join("die %s %s" % (dn, ",".join(r)) for dn, r in bad), len(x))), False
        badl = []
        for d in (A, B):
            s, r = state(sts[d.name])
            if s == S_IDLE:
                badl.append("die %s reads IDLE after START" % d.name)
            elif s == S_STOPPED and r not in OK_REASONS:
                badl.append("die %s stopped %s" % (d.name, reason_name(r)))
        if badl:
            rec["ids"] = {d: len(v) for d, v in ids.items()}
            return ("JCLOOP_FAIL tp3: %s; reason A=%s B=%s ids=%d"
                    % ("; ".join(badl), reason_name(state(sts[A.name])[1]),
                       reason_name(state(sts[B.name])[1]), len(x))), False
        if all(sts[d.name] & 3 == S_STOPPED for d in (A, B)):
            break
        if time.time() - t0 > a.timeout_s:
            raise RuntimeError("timeout after %d s at position %d" % (a.timeout_s, A.rd("POS")))
    for d in (A, B):
        drain(d, ids[d.name], stream if d is A else None)
    x, y = ids[A.name], ids[B.name]
    rec["ids"] = {d: len(v) for d, v in ids.items()}
    reasons = {d.name: state(d.rd("STATUS"))[1] for d in (A, B)}
    rec["reasons"] = {k: reason_name(v) for k, v in reasons.items()}
    if x != y:
        return ("JCLOOP_FAIL tp3: ids differ across dies: %s has %d, %s has %d"
                % (A.name, len(x), B.name, len(y))), False
    bad = tp3_bad(T, tps)
    if bad:
        return ("JCLOOP_FAIL tp3: link latched %s; ids=%d"
                % ("; ".join("die %s %s" % (dn, ",".join(r)) for dn, r in bad), len(x))), False
    with open(a.ids_out, "w") as f:
        f.write("".join("%d\n" % t for t in x))
    print("timing %d GOs" % (len(prompt) + len(x) - 1 if x else len(prompt)))
    if any(r not in OK_REASONS for r in reasons.values()):
        return ("JCLOOP_FAIL reason A=%s B=%s ids=%d" % (reason_name(reasons[A.name]),
                                                        reason_name(reasons[B.name]), len(x))), False
    runs_line(A, B, tag, None)
    return "JCLOOP_DONE ids=%d reason=%s tp3=ok" % (len(x), reason_name(reasons[B.name])), True


def run_tp3(a, br, mark=None, twhy=None):
    """--tp3: preflight, decode_tp3, and the counter dump (written whatever the outcome once a TP
    START was written). Returns the result line."""
    T = _jc_tp3()
    prompt = [int(x) for x in open(a.prompt).read().split()]
    A, B = Die(br, a.die, a.base), Die(br, a.die2, a.base)
    refused = pwr_guard(br, [a.die, a.die2], getattr(a, "pwr_wake", False))
    if refused:
        return refused
    tps, gens, refused = tp3_preflight(a, br)
    if refused:
        return refused
    clean, rec = False, {}
    line = "JCLOOP_FAIL no verdict (an exception ended the run)"
    stream = open(a.ids_stream, "w") if a.ids_stream else None
    try:
        line, clean = decode_tp3(a, A, B, prompt, tps, gens, rec, stream)
        return line
    except Exception as e:
        line = "JCLOOP_FAIL %s" % e
        raise
    finally:
        if stream is not None:
            try:
                stream.close()
            except OSError:
                pass
        if not clean:
            abort_all([A, B])
        if rec.get("started"):
            try:
                rec["counters"] = {tp.name: T.snapshot(tp, rec["roles"][tp.name]) for tp in tps}
            except Exception as e:                 # the dump must not hide the run's own verdict
                rec["counters_error"] = "%s: %s" % (type(e).__name__, e)
            try:
                tl, trec = T.temps_end(br, mark, twhy, "JCLOOP", getattr(a, "temps_run", "loop"), [a.die, a.die2])
                rec["temps"], rec["temps_lines"] = trec, tl
            except Exception as e:
                rec["temps_error"] = "%s: %s" % (type(e).__name__, e)
            rec["verdict"] = line
            path = a.tp3_json or (a.ids_out + ".tp3.json")
            try:
                with open(path, "w") as f:
                    json.dump(rec, f, indent=1, sort_keys=True)
                _say("jc_loop: tp3 counters -> %s" % path)
            except OSError as e:
                _say("jc_loop: tp3 counters not written: %s" % e)


def run(a, br):
    prompt = [int(x) for x in open(a.prompt).read().split()]
    A = Die(br, a.die, a.base)
    B = Die(br, a.die2, a.base) if a.die2 else None
    refused = pwr_guard(br, [a.die] + ([a.die2] if a.die2 else []), getattr(a, "pwr_wake", False))
    if refused:                           # before the link preflight: an asleep die is the cause
        return refused
    if B is not None and getattr(a, "link_preflight", True):
        refused = link_preflight(A, B)    # before anything is written: nothing to ABORT
        if refused:
            return refused
    clean = False
    stream = open(a.ids_stream, "w") if a.ids_stream else None
    try:
        line, clean = decode(a, A, B, prompt, stream)
        return line
    finally:
        if stream is not None:
            try:
                stream.close()
            except OSError:
                pass
        if not clean:
            abort_all([A] + ([B] if B else []))


def temps_mark(br):
    """--temps: the broker's telemetry mark before the run, (seq or None, why)."""
    try:
        r = br.raw({"op": "telemetry", "now": True})
        if r.get("ok") and "next" in r:
            return int(r["next"]), None
        return None, r.get("err", "no `next` in the reply")
    except Exception as e:
        return None, "%s: %s" % (type(e).__name__, e)


def temps_lines(a, br, mark, why):
    """--temps: one JCLOOP_TEMP line per die (tools/jc/jc_temps.summary) from the samples the
    broker took during the run. Never raises: telemetry never changes the run's verdict."""
    from jc import jc_temps
    samples = []
    if mark is not None:
        try:
            r = br.raw({"op": "telemetry", "since": mark, "now": True})
            if r.get("ok"):
                samples = r.get("samples") or []
                if r.get("dropped"):
                    why = "ring overflow"
                elif not r.get("enabled", True):
                    why = "broker telemetry disabled: %s" % (r.get("disabled") or "off")
            else:
                why = r.get("err", "telemetry op failed")
        except Exception as e:
            why = "%s: %s" % (type(e).__name__, e)
    if a.temps_csv:
        try:
            jc_temps.write_csv(a.temps_csv, samples)
        except OSError as e:
            why = (why + "; " if why else "") + "csv %s" % e
    reason = why or (None if samples else "no samples")
    return [jc_temps.summary("JCLOOP", a.temps_run, d, samples, unavailable=reason)
            for d in [a.die] + ([a.die2] if a.die2 else [])]


def _raise_on_signal(signum, frame):
    """SIGTERM/SIGHUP handler: raise SystemExit, which is not in main()'s except tuple, so it
    unwinds through run()'s finally (clean is False there) and aborts both dies."""
    raise SystemExit(1)


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--sock", required=True)
    ap.add_argument("--die", required=True)
    ap.add_argument("--die2")
    ap.add_argument("--prompt", required=True)
    ap.add_argument("--max-new", type=int, required=True)
    ap.add_argument("--stop", type=int, default=-1)
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--mv4i")
    g.add_argument("--synthetic", action="store_true")
    # 2026-12-02: die A's row source. `host` (the default until silicon proves the gather) answers
    # NEED_ROW from --mv4i/--synthetic; `gather` has rtl/embed_gather.vhd read the table that
    # tools/emb_gather_place.py placed in die A's HBM, at --emb-base or the manifest's base.
    ap.add_argument("--row-src", choices=("host", "gather"), default="host")
    eg = ap.add_mutually_exclusive_group()
    eg.add_argument("--emb-base", type=lambda s: int(s, 0))
    eg.add_argument("--emb-manifest")
    ap.add_argument("--ids-out", required=True)
    ap.add_argument("--ids-stream")
    ap.add_argument("--base", type=lambda s: int(s, 0), default=0x20000)
    ap.add_argument("--resend-max", type=int, default=3)
    ap.add_argument("--timeout-s", type=int, default=3600)
    ap.add_argument("--dump-xout")
    ap.add_argument("--dump-xout2")
    ap.add_argument("--fault-polarity-at", type=int, default=0)
    # 2026-12-02 (spec 2026-12-02-jc-host-relay-design.md): `fast` polls die B with one block read
    # and relays B's id to A before any other register traffic. Off by default until silicon.
    ap.add_argument("--relay", choices=("legacy", "fast"), default="legacy")
    ap.add_argument("--phase-log", help="per-call and per-event timestamps, JSON lines (off by default)")
    # 2026-12-02 (docs/debugging/2026-12-02_jc-lane-linkdown-analysis.md): `needed` skips the RESEND
    # on a LINK_DOWNS-only pause when B already holds every frame A can have sent, and adds a
    # stall watchdog. Off by default until silicon.
    ap.add_argument("--resend-policy", choices=("always", "needed"), default="always")
    ap.add_argument("--resend-hold-s", type=float, default=1.0)
    # 2026-12-03: temperatures during the run (tools/jc/jc_temps.py): JCLOOP_TEMP lines from the
    # broker's telemetry ring, read on this tool's own connection before and after the run
    ap.add_argument("--temps", action="store_true", help="print JCLOOP_TEMP lines (broker telemetry)")
    ap.add_argument("--temps-csv", help="also write the run's telemetry samples here (implies --temps)")
    ap.add_argument("--temps-run", default="loop", help="the run= label of the JCLOOP_TEMP lines")
    # 2026-12-03 (docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md): two-die runs read
    # LINK_STATUS on both dies before setup and refuse a lane that is not up. Single-die runs
    # never read it; this option skips it for pairs too (soak or fault experiments).
    ap.add_argument("--no-link-preflight", dest="link_preflight", action="store_false",
                    help="two-die runs: do not refuse on LINK_STATUS before START")
    # 2026-12-04 idle power: every run reads each die's power page first (hw/jc/host/jc_pwr.py
    # start_guard) and refuses a die that is not AWAKE; this wakes a cleanly ASLEEP die instead
    ap.add_argument("--pwr-wake", action="store_true",
                    help="wake a cleanly ASLEEP die (jc_pwr.py wake's sequence) before the run "
                         "instead of refusing it")
    # 2026-12-03: CONTINUE (needs tok_loop VERSION 2): --prompt is the delta, fed from position P
    ap.add_argument("--continue-at", type=int, default=None,
                    help="append to the held sequence at position P (VERSION 2 bitstreams only)")
    ap.add_argument("--expect-runs", default=None,
                    help="with --continue-at: N[,M], each die's RUN_COUNT after the held run (JCLOOP_RUNS)")
    ap.add_argument("--expect-tag", type=lambda x: int(x, 0), default=None,
                    help="with --continue-at: the RUN_TAG every die must read (JCLOOP_RUNS tag=)")
    ap.add_argument("--expect-broker", default=None,
                    help="with --continue-at: the broker identity the held run ran on (JCLOOP_RUNS broker=)")
    # 2026-12-05 TP phase 3 (plan Task 9): both dies ROLE_SINGLE, the TP link cell between them
    ap.add_argument("--tp3", action="store_true", help="TP phase 3 pair run (see the module docstring)")
    ap.add_argument("--tp-base", type=lambda s: int(s, 0), default=0x30000)
    ap.add_argument("--tp-row-base", default=None, help="R0,R1: each die's first LM head row (required)")
    ap.add_argument("--tp-ab-mask", type=lambda s: int(s, 0), default=0xF)
    ap.add_argument("--tp-ba-mask", type=lambda s: int(s, 0), default=0xF)
    ap.add_argument("--tp-epoch", type=int, default=None)
    ap.add_argument("--tp-t-hb-us", type=float, default=2.0)
    ap.add_argument("--tp-t-rto-us", type=float, default=20.0)
    ap.add_argument("--tp-t-fatal-us", type=float, default=100000.0)
    ap.add_argument("--tp3-json", default=None)
    e2 = ap.add_mutually_exclusive_group()
    e2.add_argument("--emb-base2", type=lambda s: int(s, 0), default=None)
    e2.add_argument("--emb-manifest2", default=None)
    a = ap.parse_args(argv)
    if a.tp3:
        if not a.die2:
            ap.error("--tp3 needs --die2 (a pair)")
        if a.die == a.die2:
            ap.error("--tp3: --die and --die2 must differ")
        for bad, why in ((a.relay == "fast", "--relay fast"), (a.fault_polarity_at, "--fault-polarity-at"),
                         (a.continue_at is not None, "--continue-at"),
                         (a.resend_policy == "needed", "--resend-policy needed")):
            if bad:
                ap.error("--tp3 has no %s (there is no host relay or tok_loop link on this path)" % why)
        if a.tp_row_base is None:
            ap.error("--tp3 needs --tp-row-base R0,R1 (the programs' LM head split)")
        try:
            a.tp_row_base = [int(x, 0) for x in a.tp_row_base.split(",")]
        except ValueError:
            ap.error("--tp-row-base R0,R1")
        if len(a.tp_row_base) != 2 or not 0 <= a.tp_row_base[0] < a.tp_row_base[1] < 1 << 32:
            ap.error("--tp-row-base R0,R1 with 0 <= R0 < R1")
        # the row base against the images' own LM split (tp3.lm_rows in the die manifests, written
        # by the image packer): a wrong base applied to both dies merges consistently and finishes
        # clean with wrong ids (test_tp3_argx_wrong_row_base_finishes_clean_with_wrong_ids)
        for i, m in enumerate((a.emb_manifest, a.emb_manifest2)):
            if not m:
                continue
            try:
                lr = (json.load(open(m)).get("tp3") or {}).get("lm_rows")
            except (OSError, ValueError) as e:
                ap.error("--emb-manifest%s %s: %s" % ("2" if i else "", m, e))
            if lr is not None and int(lr[0]) != a.tp_row_base[i]:
                ap.error("--tp-row-base R%d=%d but %s tp3.lm_rows starts at %d (the image's LM split)"
                         % (i, a.tp_row_base[i], m, int(lr[0])))
        # an --emb-manifest is die 0's image record; die 1's table is at ITS image's base (the r2
        # images' hbm.emb_gather.base differ), so die 0's is never assumed for die 1 from a manifest
        if a.row_src == "gather" and a.emb_manifest and not a.emb_manifest2 and a.emb_base2 is None:
            ap.error("--tp3 --emb-manifest is die 0's image: give die 1's with --emb-manifest2 "
                     "(each image places its own embedding table)")
        for m in ("tp_ab_mask", "tp_ba_mask"):
            if not 0 < getattr(a, m) < 256:
                ap.error("--%s must enable at least one lane" % m.replace("_", "-"))
        a.temps = True                    # Oren 2026-12-03: temperatures in every silicon test
    elif (a.tp_row_base is not None or a.tp3_json or a.tp_epoch is not None
          or a.emb_base2 is not None or a.emb_manifest2):
        ap.error("--tp-row-base/--tp3-json/--tp-epoch/--emb-*2 belong to --tp3")
    if a.continue_at is not None and a.continue_at < 1:
        ap.error("--continue-at must be >= 1 (a run from position 0 is a START)")
    if (a.expect_tag is not None or a.expect_broker is not None) and a.continue_at is None:
        ap.error("--expect-tag/--expect-broker belong to --continue-at")
    if a.expect_runs is not None:
        if a.continue_at is None:
            ap.error("--expect-runs belongs to --continue-at")
        try:
            a.expect_runs = [int(x) for x in a.expect_runs.split(",")]
        except ValueError:
            ap.error("--expect-runs N[,M]")
        if len(a.expect_runs) != (2 if a.die2 else 1):
            ap.error("--expect-runs needs one count per die")
    if a.relay == "fast" and not a.die2:
        ap.error("--relay fast needs --die2 (it is the B-to-A relay)")
    if a.resend_policy == "needed" and a.relay != "fast":
        ap.error("--resend-policy needed runs on --relay fast only")
    if a.resend_hold_s <= 0:
        ap.error("--resend-hold-s must be > 0")
    if a.relay == "fast" and a.fault_polarity_at:
        ap.error("--fault-polarity-at runs on --relay legacy only")
    if a.fault_polarity_at and not a.die2:
        ap.error("--fault-polarity-at needs --die2 (a pair)")
    if a.row_src == "host" and not (a.mv4i or a.synthetic):
        ap.error("--row-src host needs --mv4i or --synthetic")
    if a.row_src == "host" and (a.emb_base is not None or a.emb_manifest):
        ap.error("--emb-base/--emb-manifest belong to --row-src gather")
    if a.row_src == "gather" and a.emb_base is None and not a.emb_manifest:
        ap.error("--row-src gather needs --emb-base or --emb-manifest")

    signal.signal(signal.SIGTERM, _raise_on_signal)
    signal.signal(signal.SIGHUP, _raise_on_signal)

    plog = None
    br = None
    tmark, twhy = None, "the broker was not reached"
    try:
        if a.phase_log:
            plog = open(a.phase_log, "w")
        br = Broker(a.sock, plog)
        if a.temps or a.temps_csv:
            tmark, twhy = temps_mark(br)
        line = run_tp3(a, br, tmark, twhy) if a.tp3 else run(a, br)
    except (RuntimeError, OSError, ValueError, KeyError, ImportError) as e:
        line = "JCLOOP_FAIL %s" % e
    finally:
        if plog is not None:
            try:
                plog.close()
            except OSError:
                pass
    if a.temps or a.temps_csv:
        for t in (temps_lines(a, br, tmark, twhy) if br is not None
                  else temps_lines(a, None, None, twhy)):
            _say(t)
    print(line)
    return 0 if "JCLOOP_DONE" in line else 1   # finding 15: a FAULT_PAUSED= prefix moves this off startswith


if __name__ == "__main__":
    sys.exit(main())
