#!/usr/bin/env python3
"""Jungle Cat host broker (plan Task 6): the one process that holds the board BMC's CoE
connection, talks the USER3 control protocol (tools/jc/jc_ctl.py) to both dies, and
serves a Unix socket to the C inference server (server/fk33_transport_jc.c).

    jc_broker.py serve --bmc 192.0.2.1 --chain AB --dies DIES.json --sock PATH
                 [--hz 27000000] [--reconnect-secs 270]
                 [--manifest A=MANIFEST.json] [--manifest B=MANIFEST.json]
                 [--allow-image-read] [--telemetry-secs 5] [--telemetry-csv PATH]

(192.0.2.1 is a documentation address; --bmc is required and has no default.)

MAIN SESSION ONLY: this opens the board's JTAG. No subagent runs it against a real
address. The broker and coe_load.py are separate lanes and never hold the BMC at once.

Socket protocol: one JSON object per line each way, one client at a time (a second
client gets {"ok":false,"err":"Busy: ..."} and is closed).

    {"die":"A","op":"rd32","off":N}                    -> {"ok":true,"val":V}
    {"die":"A","op":"wr32","off":N,"val":V}            -> {"ok":true}
    {"die":"A","op":"wrn","off":N,"fix":true,"vals":[...]}   -> {"ok":true}
    {"die":"A","op":"rdn","off":N,"fix":false,"n":K}   -> {"ok":true,"vals":[...]}
    {"die":"A","op":"memrd","addr":A,"n":K}            -> {"ok":true,"hex":"..."}
    {"op":"status"}                                    -> {"ok":true,"broker_id":"<pid>-<16 hex>","dies":{...},"connections":C,...}
    {"op":"telemetry"[,"since":K][,"now":true]}        -> {"ok":true,"next":K2,"samples":[...],...}
    any failure                                        -> {"ok":false,"err":"<class>: <msg>"}

`off` is an AXI-Lite byte offset (4-byte aligned, 32-bit); `fix` selects WR_FIX/RD_FIX
(every item at `off`, the seam's WIN_DATA windows) over WR_INC/RD_INC. `memrd` reads
`n` BYTES of HBM at any `addr` through MEM_RD (the span is widened to whole 32-byte
words on the wire and cut back). `status` answers from what the broker last saw and
never touches the board.

How it drives the board:
  - One coe.CoE connection reaches both dies. Each (die, USER register) pair is a
    coe_load.CoeTransport view of it (user=3 for control, user=4 for identity), made
    with CoeTransport's own constructor; only the first view runs start() (the later
    ones get the same client through _SharedClient, whose start() is a no-op, so
    the handshake runs once per connection). Only one view has a scan open at a time:
    switching closes the open one (exit_dr_to_idle) and opens the other (ir_scan,
    to_shift_dr, filler), all through coe.py's vetted calls and its guard.
  - Die identity: before the first request to a die on every connection (so after every
    reconnect, proactive or reactive), the broker opens that die's USER4 loader and
    runs coe_load._Session's own settle and _identify against the --dies record. A
    mismatch HALTS the broker: every later request is refused until it is restarted.
  - Ops are cut into slots of at most jc_ctl.MAX_ITEMS (496) items. ONE frame is in
    flight per die at a time, so at most one read is outstanding: the broker sends
    the frame, then polls with NOP slots until the die's own status says it is done
    (a write: last_done_seq == its seq; a read: rsp_valid with rsp_seq == its seq and
    rsp_crc matching the words, never a response taken by position), for at most
    CTL_POLLS polls.
  - Host-driven ack (Ruling 2026-10-07): a response stays presented until a PASS frame
    carries ack_valid=1 and ack_seq = its rsp_seq. Every frame the broker sends to a
    die (NOP polls included) carries the ack of the last response it ACCEPTED on that
    die; an ack of an already-acked seq is ignored by the core and seqs are never
    reused, so carrying it again is harmless. A response whose rsp_crc does not match
    is never acked: the broker re-polls (at most RSP_CRC_RETRIES times) and the core
    re-presents it. Before any read the broker polls until the previous response is
    released (rsp_valid = 0 or another seq), so read B never goes out before read A
    is acked. A presented response the broker never accepted and that is not one of the
    current frame's seqs (a read it gave up on, or one left by an earlier process),
    seen before a read or while waiting for one, is acked to release it, logged as
    JCBROKER_DISCARD and counted. A response of the current frame is never acked
    without being accepted: a bad rsp_crc or rsp_count is re-polled (bounded), and when
    the bound runs out the request fails WindowUnknown.
  - Status integrity (Ruling 2026-10-07, after the Task 6 review): every status word
    carries st_crc ([383:352], CRC-32 over bits [351:0]). A status whose st_crc fails is
    discarded before ANY field is used, counted (st_crc_fails) and re-polled.
  - Exactly once. A frame is resent ONLY when it is proven LOST: the frame core's
    crc_fail and desync count every complete failed slot and are latched at each slot
    start with no lag, so the rise between two good statuses is exactly the number of
    failed slots shifted between them (Broker._resolve keeps that per-die slot ledger,
    across reconnects). A frame whose own slot must have failed can never execute and
    is resent once (CRC_RETRIES); a second loss is FrameLost. A frame that PASSED, or
    whose fate cannot be told (its slot's completion at the die is unproven, e.g. the
    link died on the command that would have delivered its last bit), is never resent:
    the broker waits for the die's own completion evidence, across reconnects, for at
    most CTL_POLLS polls; failing that the request fails with WindowUnknown and the
    die's window state is reported UNKNOWN in `status`. Only MEM_RD (a side-effect-free
    HBM read) may be resent when its fate is unknown.
  - axi_err with err_seq == one of the frame's seqs is AxiError, and that frame is NEVER
    resent (Task 3 ruling): the executor stops at the first error with the items before
    it executed, and reports no count. On WR_FIX/RD_FIX the die's window state becomes
    UNKNOWN. axi_resp "01" is the executor refusing the frame outright (a read reusing
    the last published rsp_seq or 0xFFFFFFFF, which _alloc never produces): nothing ran,
    the window stays known. Any other code, a future timeout code included, is partial.
  - Any other failure while a frame that may have executed is in flight (not proven
    LOST, not MEM_RD) marks the window UNKNOWN too. A wrn/rdn that fails reports
    "done_items" (items of the frames confirmed done) and "done_items_exact" (false
    when the failing frame may have partly run); on a fixed window, any done items
    mark it UNKNOWN.
  - Seqs and executor resets (fix round 3): a process's first seq is a uniform random
    32-bit draw (secrets), skipping NONE and the die's current last_done_seq, rsp_seq,
    err_seq; it is never derived from last_done_seq, which an executor reset (MMCM
    unlock) returns to NONE while FIFO-queued frames survive and run afterwards. A NONE
    at this process's first status is a warning (reset or fresh bitstream). A
    last_done_seq that goes BACK to NONE after this process sent frames marks the die's
    window UNKNOWN ("executor reset observed") and fails a frame in flight.
  - A presented response the broker has already accepted is ignored whatever its words:
    the ack slot still shifts its tail after the ack, and a following MEM_RD may
    overwrite words 492-495 in that slot (Task 3).
  - Link loss (coe_load.LinkLost: RST, silence, a poisoned client) closes the
    connection and reconnects (coe_load.RECONNECT_SETTLE_SECS, then up to
    RECONNECT_TRIES dials with RECONNECT_BACKOFF), re-identifies the die and keeps
    waiting for the frame in flight as above. At most LINK_RETRIES link losses per
    request. A bad CoE reply (coe_load.LinkFault) is recovered in place (drain() then
    resync()) the same way.
  - Proactive reconnect: coe_load's rule. Before a request, if the connection is
    --reconnect-secs old (default coe_load.RECONNECT_SECS = 270, under the BMC's
    ~310 s timer), the broker leaves Shift-DR cleanly, closes the socket and dials anew.
  - The JTAG guard's own refusals (coe.IRNotAllowed, coe.TapProtocolError) are never
    retried or recovered around: they halt the broker.

Control-core contract this relies on (now in the plan's status table): a NOP frame
changes no status field except through its ack; axi_err is sticky until the next PASS
non-NOP frame; crc_fail and desync are the frame core's own counters, latched at each
slot start with no lag. Polls use seq 0xFFFFFFFF (jc_ctl.RSP_SEQ_NONE), a value no op frame is ever given.

build_frame()/ctl_status()/rsp_ok() used to carry a temporary shim for the 2026-10-07
rulings' header ack fields ([215:184] ack_seq, [216] ack_valid) and the status's two
CRCs ([212:181] rsp_crc, [383:352] st_crc), from before tools/jc/jc_ctl.py (Task 5)
carried them. jc_ctl.build_slot and jc_ctl.parse_tdo now carry all of it; the three
functions here are thin wrappers kept for the rest of this file's call sites.

Telemetry (2026-12-03, Oren: "in your tests, ideally include temps as well"). With
--telemetry-secs T > 0 (default 5) the broker reads the BMC's regulator telemetry over the
connection it holds (coe.CoE.bmc_read: VCCINT regulator temperature, VCCINT and HBM volts and
amps, both BMC slots) and, unless --no-telemetry-sysmon, each die's SYSMON per SLR
(temperature, VCCINT, VCCAUX, VCCBRAM: coe.CoE.sysmon_read, the bridge's own read scans
replayed byte for byte under IR 0xde4/0x937, Oren's ruling 2026-12-03) at most once every T
seconds, ONLY BETWEEN REQUESTS: before a die op when one is due, and from the serve loop
while idle. A sample closes the open USER3 scan (exit_dr_to_idle, as a die switch does), runs
the 10 regulator reads and 2 dies x 2 SLRs x 4 SYSMON reads, parks the chain in BYPASS
(coe.CoE.park_after_bmc: a resync with SYSMON_DRP loaded would pass an Update-DR under it)
and resyncs; the next request reopens and settles the scan as after any die switch. A link
lost inside a sample makes the next connection park before its resync (park_first). Samples go into a ring of TELEM_KEEP (and, with --telemetry-csv, one
CSV row per slot); the `telemetry` op returns `next` (the seq the next sample will get; a
`now` sample is taken AFTER it is read, so it carries that seq) and, with `since`, every kept
sample with seq >= since (`dropped` when the ring no longer holds since). A failed sample is
kept with ok=false and its error and logged JCBROKER_TELEM_FAIL; its values are null, never
zero. A link loss or a bad reply in a sample is handled as in a request (reconnect, or
drain+resync); a guard refusal halts the broker as it does in a request. After
TELEM_FAIL_LIMIT failures in a row sampling stops for the life of the process
(JCBROKER_TELEM_DISABLED, reported by the `telemetry` op): a BMC that refuses the reads must
not cost every later request a reconnect. Tools: tools/jc/jc_temps.py.

--telemetry-setup (2026-12-03, relink track; default none). On silicon every regulator read
was refused (status 0x8000000e) on a connection that had not sent the bridge's own
per-connection setup, and a bridge session drops the GT PLL lock on both dies
(docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md). This flag sends, once per BMC
connection (so again after every reconnect), at the start of that connection's first sample
and before its first regulator read, exactly the captured setup commands it names
(coe.BMC_SETUP_COMMANDS: the PMBus PAGE=0 write, 0x80001201, 0x80001202, per slot): `bridge`
all six in the capture's order, `bridge2` that twice (as the capture), or a subset such as
`page,1201` or `1202.B` for a bisection on silicon. Each command logs
`JCBROKER_TELEM_SETUP conn=N name=.. cmd=.. req=<hex> status=.. ms=..` (or `... FAIL <why>`),
then `JCBROKER_TELEM_SETUP_DONE conn=N n=K`; startup logs `JCBROKER_TELEM_SETUP_PLAN`. A failed
setup command fails that sample (the usual JCBROKER_TELEM_FAIL path) and is not resent on the
same connection. --no-telemetry-regulators drops the regulator reads from a sample (SYSMON
and/or setup alone), also for the bisection. The chain discipline is unchanged: the setup
runs after the scan is closed, and the sample still ends park + resync.

--no-telemetry-fabric (2026-12-03, sysmon track; default: fabric reads ON). Each sample first
reads every die's fabric SYSMON page (tools/jc/jc_temps.py FABRIC_*, rtl/jc_sysmon_win.vhd: per
SLR temperature, VCCINT, VCCAUX, VCCBRAM, current / max / min, flags) with ONE RD_INC of
FABRIC_WORDS at FABRIC_BASE per die, an ordinary USER3 frame like any rd32: no BMC command, no
JTAG beyond USER3. A die whose page does not answer FABRIC_ID (a bitstream without JC_SYSMON=1)
is recorded `absent`, not as a failure. The page goes in the sample's "fabric"; the SYSMON
fields of "dies" take the fabric's current values where the JTAG replay gave none (it is off
in jc_bc_lane.sh's defaults: the BMC refuses it), with "dies_src" saying which. With the
regulator reads, the JTAG SYSMON reads and --telemetry-setup all off, a sample is the fabric
reads alone: the scan is not closed and nothing is parked or resynced (no BMC command was sent).

memrd and the weight image: --manifest DIE=PATH names the image on each die. A memrd
that touches any of its pieces is Refused unless --allow-image-read; the image record
(the last 512 bytes of the manifest's descriptor arena, server/fk33_imglock.c) is always
allowed, because pl_open reads it there. A die with no --manifest has no known image,
so every memrd on it is Refused unless --allow-image-read.
"""
import argparse, collections, datetime, json, os, secrets, selectors, signal, socket, stat, struct, sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
from jc import coe
from jc import jc_ctl as C
from jc import coe_load as L
from jc import jc_temps as TEMPS

M32 = 0xFFFFFFFF
NOP_SEQ = C.RSP_SEQ_NONE
READ_OPS = (C.OP_RD_INC, C.OP_RD_FIX, C.OP_MEM_RD)
FIX_OPS = (C.OP_WR_FIX, C.OP_RD_FIX)
AXI_RESP_REJECTED = 1     # "01": the executor refused the frame, nothing executed (Task 3)

CTL_POLLS = 64            # NOP polls waiting for one frame's result
RSP_CRC_RETRIES = 8       # re-polls of one response whose rsp_crc/rsp_count does not check
CRC_RETRIES = 1           # a frame proven LOST is resent this many times
LINK_RETRIES = 3          # link losses or bad replies survived inside one request
SETTLE_EQUAL = 1          # good statuses after a scan open (see Broker._settle)
IDENTIFY_TRIES = 3        # USER4 settles tried before a timeout halts the broker
ACCEPTED_KEEP = 64        # accepted response seqs remembered per die (never re-acted on)
SEQ_DRAWS = 64            # random draws allowed to find a first seq clear of the avoid set
SETTLE_POLLS = L.MAX_POLLS
MAX_N = 1 << 16           # items per rdn/wrn request (a residual is 5,120)
MAX_MEMRD = 1 << 20       # bytes per memrd request
IMGLOCK_BYTES = 512       # FK33_IMGLOCK_BYTES, server/fk33_imglock.h
LINE_MAX = 4 << 20        # bytes of one request line
TELEM_KEEP = 8192         # telemetry samples kept in the ring (11 h at 5 s)
TELEM_FAIL_LIMIT = 3      # failed samples in a row before sampling stops for good


class BrokerError(Exception):
    pass

class AxiError(BrokerError):
    """axi_err on one of the frame's seqs. `partial`: the op may have executed some
    items before the error (every code except the "01" rejection)."""
    def __init__(s, msg, resp=None, partial=True):
        BrokerError.__init__(s, msg)
        s.resp, s.partial = resp, partial

class FrameLost(BrokerError):
    pass

class CtlTimeout(BrokerError):
    pass

class Refused(BrokerError):
    pass

class Halted(BrokerError):
    pass

class WindowUnknown(BrokerError):
    """A frame may or may not have executed and the broker cannot tell: the die's window
    state is UNKNOWN (reported in status) and the request fails."""

BAD_ST = C.BAD_ST      # ctl_status: a status word whose st_crc does not check


def err_reply(e):
    r = {"ok": False, "err": "%s: %s" % (type(e).__name__, e)}
    if getattr(e, "done_items", None) is not None:
        r["done_items"] = e.done_items
        r["done_items_exact"] = e.done_items_exact
    return r


def build_frame(seq, op, addr, items, count, ack=None):
    """jc_ctl.build_slot, with the header's ack fields ([215:184] ack_seq, [216]
    ack_valid) set by build_slot itself when `ack` is a seq. Replaces the former
    shim, which patched those bits into an already-built slot and recomputed its
    CRC by hand; build_slot now does both in one pass."""
    if ack is None:
        return C.build_slot(seq, op, addr, items, count)
    return C.build_slot(seq, op, addr, items, count, ack_seq=ack, ack_valid=1)


def ctl_status(tdo, offset):
    """The control status of one TDO, `offset` bits in (CoeTransport.status_offset):
    None if it carries none (no JCST magic), BAD_ST if its st_crc ([383:352], CRC-32
    over bits [351:0] as shifted) does not check, else the fields with rsp_crc
    ([212:181]). No field of a BAD_ST status is ever used. jc_ctl.parse_tdo now does
    the st_crc check itself (returning C.BAD_ST, aliased here as BAD_ST) and already
    carries rsp_crc, so this is a thin wrapper over it, replacing the former shim."""
    v = int.from_bytes(tdo, "little") >> offset
    b = (v & ((1 << C.SLOT_BITS) - 1)).to_bytes(C.SLOT_BYTES, "little")
    try:
        return C.parse_tdo(b)
    except ValueError:
        return None


def rsp_ok(st):
    """rsp_crc checks: jc_ctl.parse_tdo already computed and exposed this as
    st["rsp_crc_ok"] (same CRC-32 convention, same gate on a legal rsp_count); this
    is now a one-line reader, replacing the former shim's own recomputation."""
    return st["rsp_crc_ok"]


# ---------------------------------------------------------------- the weight-image fence

class ImageFence:
    """The HBM extents of one die's weight image, and its image record's address."""
    def __init__(s, extents, record=None):
        merged = []
        for a, b in sorted(extents):
            if merged and a <= merged[-1][1]:
                merged[-1][1] = max(merged[-1][1], b)
            else:
                merged.append([a, b])
        s.extents = [tuple(x) for x in merged]
        s.record = record

    def check(s, lo, hi, allow):
        if s.record is not None and s.record[0] <= lo and hi <= s.record[1]:
            return
        if allow:
            return
        for a, b in s.extents:
            if lo < b and a < hi:
                raise Refused("HBM %#x..%#x overlaps the weight image (%#x..%#x); the "
                              "broker serves only the image record there unless started "
                              "with --allow-image-read" % (lo, hi, a, b))


def load_fence(path):
    """An ImageFence from a manifest: every piece of every object (coe_load._entries,
    pieces through fk33_load_weights.pieces_of, i.e. tools/hbm_map.file_pieces), and
    the image record at desc_arena_base + desc_arena_bytes - 512."""
    with open(path) as f:
        mani = json.load(f)
    ext = []
    for e in L._entries(mani):
        for p in L.FLW.pieces_of(e):
            a = int(p["hbm_offset"])
            ext.append((a, a + int(p["nbytes"])))
    hbm = mani.get("hbm") or {}
    base, nb = int(hbm.get("desc_arena_base") or 0), int(hbm.get("desc_arena_bytes") or 0)
    rec = (base + nb - IMGLOCK_BYTES, base + nb) if base and nb >= IMGLOCK_BYTES else None
    return ImageFence(ext, rec)


# ---------------------------------------------------------------- one BMC connection

class _SharedClient:
    """The connection's coe.CoE, for every view after the first: start() already ran
    on it (in the first view's constructor), so here it is a no-op; everything else is
    the client itself, guard and shadow TAP included."""
    def __init__(s, c):
        object.__setattr__(s, "_c", c)
    def start(s, hz=None):
        return None
    def __getattr__(s, k):
        return getattr(s._c, k)
    def __setattr__(s, k, v):
        setattr(s._c, k, v)


class _Conn:
    def __init__(s, client, chain, hz, t0):
        s.client, s.chain, s.hz, s.t0 = client, chain, hz, t0
        s.views, s.open, s.identified = {}, None, set()
        s.setup_sent = False      # --telemetry-setup: sent once on this connection (tried or done)

    def view(s, die, user):
        k = (die, user)
        if k not in s.views:
            c = s.client if not s.views else _SharedClient(s.client)
            s.views[k] = L._Guarded(L.CoeTransport(None, die, s.chain, hz=s.hz, client=c,
                                                   user=user))
        return s.views[k]

    def select(s, die, user):
        """The view for (die, user) with its scan open; True if it was opened now."""
        k = (die, user)
        if s.open == k:
            return s.views[k], False
        if s.open is not None:
            v, s.open = s.views[s.open], None
            v.close_scan()
        v = s.view(die, user)
        v.open_scan()
        s.open = k
        return v, True

    def close(s, clean):
        if s.open is not None:
            v, s.open = s.views[s.open], None
            if clean:
                try:
                    v.close_scan()
                except Exception:
                    v.abort_close()
            else:
                v.abort_close()
        for v in s.views.values():
            v.close()
            break


# ---------------------------------------------------------------- the broker

class Broker:
    """Requests in, frames out. `connect()` dials the BMC and returns a coe.CoE (the
    CLI's is coe.CoE(--bmc); tests pass a modelled chain). `dies` is {name: DNA}, from
    the --dies record; `fences` {name: ImageFence}."""
    def __init__(s, connect, chain, dies, *, hz=27_000_000, reconnect_secs=L.RECONNECT_SECS,
                 fences=None, allow_image_read=False, dies_label="the die record",
                 now=time.monotonic, sleep=time.sleep, log=None, seq_rng=None,
                 telemetry_secs=0.0, telemetry_csv=None, wall=time.time, telemetry_sysmon=True,
                 telemetry_setup=(), telemetry_regulators=True, telemetry_fabric=True):
        if len(chain) != coe.CHAIN_DEVICES or sorted(chain) != sorted(L.DIE_NAMES):
            raise ValueError("chain must be AB or BA")
        for d in chain:
            if d not in dies:
                raise L.LoadAborted("die %s is not in %s: run `coe_load.py identify` for "
                                    "it once at bring-up" % (d, dies_label))
        s.connect_fn, s.chain, s.dies, s.hz = connect, chain, dict(dies), hz
        # this broker process's identity in `status` (2026-12-04, pcont review C1): a restart
        # (jc_bc_lane.sh rezero, scan) gives a new one, so a prompt-cache client can tell that
        # the dies' state may have been rewritten over USER4 while no broker was up
        s.broker_id = "%d-%s" % (os.getpid(), secrets.token_hex(8))
        s.reconnect_secs, s.fences = reconnect_secs, dict(fences or {})
        s.allow_image_read, s.dies_label = allow_image_read, dies_label
        s.now, s.sleep, s.log = now, sleep, log
        # The first seq of a process is drawn uniformly from the 32-bit space (fix round
        # 3, Task 4 review): an executor reset shows last_done_seq = NONE and keeps
        # FIFO-queued frames, so anything derived from last_done_seq would start every
        # post-reset process on the same seqs as a dead one's queued frames.
        s.seq_rng = seq_rng if seq_rng is not None else (lambda: secrets.randbits(32))
        s.saw_done = {d: False for d in chain}   # a status showed last_done_seq != NONE
        s.issued = {d: False for d in chain}     # this process sent an op frame to the die
        s.conn, s.halted = None, None
        s.connections = s.reconnects = s.crc_retries = 0
        s.rsp_crc_mismatches = s.rsp_count_mismatches = s.st_crc_fails = s.discarded = 0
        s.identify_retries = 0
        s.seq = {d: None for d in chain}
        # s.st[die]: the last GOOD control status (st_crc checked) the die's USER3 core
        # sent. It is the baseline for the slot ledger and survives reconnects: the
        # die's counters do.
        s.st = {d: None for d in chain}
        s.ledger = {d: [] for d in chain}   # slots whose verdict s.st[die] does not yet show
        s.gen = {d: 0 for d in chain}       # count of USER3 scan opens per die
        s.verdict = {}                      # frame seq -> PASSED / NOTFAILED / LOST / AMBIGUOUS
        s.ack = {d: None for d in chain}    # last response accepted (or released) per die
        s.accepted = {d: collections.deque(maxlen=ACCEPTED_KEEP) for d in chain}
        s.inflight = {d: None for d in chain}
        s.rejected = 0
        s.unknown = {d: None for d in chain}
        if telemetry_secs < 0:
            raise ValueError("telemetry_secs must be >= 0")
        s.tel_secs, s.tel_csv, s.wall = float(telemetry_secs), telemetry_csv, wall
        s.tel = collections.deque(maxlen=TELEM_KEEP)
        s.tel_next, s.tel_last, s.tel_fail_run, s.tel_disabled = 0, None, 0, None
        s.tel_ok = s.tel_missing = 0
        s.tel_sysmon = bool(telemetry_sysmon)
        s.tel_regs = bool(telemetry_regulators)
        s.tel_fabric = bool(telemetry_fabric)
        for n in telemetry_setup:
            if n not in coe.BMC_SETUP_COMMANDS:
                raise ValueError("telemetry_setup: %r is not a bridge setup command" % (n,))
        s.tel_setup = list(telemetry_setup)
        s.park_pending = False
        s.tel_cost_sum = s.tel_cost_max = 0.0

    def _say(s, msg):
        if s.log is not None:
            print(msg, file=s.log, flush=True)

    # ---- connection lifecycle

    def _connect(s):
        last = None
        for k in range(L.RECONNECT_TRIES):
            if k:
                s.sleep(k * L.RECONNECT_BACKOFF)
            try:
                client = s.connect_fn()
                if s.park_pending:
                    client.park_first = True          # start(): park, then resync
                conn = _Conn(client, s.chain, s.hz, s.now())
                conn.view(s.chain[0], 3)                  # start(): handshake, resync
                s.park_pending = False
            except (OSError, L.LinkFault) as e:
                last = e
                continue
            s.conn = conn
            s.connections += 1
            s._say("JCBROKER_CONNECT %d" % s.connections)
            return conn
        raise L.LinkLost(last)

    def _drop(s, clean):
        c, s.conn = s.conn, None
        if c is not None:
            c.close(clean)

    def _maybe_rotate(s):
        c = s.conn
        if c is None or not s.reconnect_secs:
            return
        secs = s.now() - c.t0
        if secs >= s.reconnect_secs:
            s._say("JCBROKER_RECONNECT %d proactive %.0f" % (s.reconnects + 1, secs))
            s.reconnects += 1
            s._drop(clean=True)

    def _link_lost(s, e):
        secs = s.now() - s.conn.t0 if s.conn is not None else 0.0
        s.reconnects += 1
        s._say("JCBROKER_RECONNECT %d %s %.0f" % (s.reconnects, e, secs))
        s._drop(clean=False)
        s.sleep(L.RECONNECT_SETTLE_SECS)

    def _halt(s, e):
        s.halted = "%s: %s" % (type(e).__name__, e)
        s._say("JCBROKER_HALT %s" % s.halted)
        try:
            s._drop(clean=False)
        except Exception:
            pass

    def _mark_unknown(s, die, why):
        s.unknown[die] = why
        s._say("JCBROKER_UNKNOWN die %s: %s" % (die, why))
        return WindowUnknown("%s; die %s window state is UNKNOWN (a window op may or may "
                             "not have executed: do not trust its windows)" % (why, die))

    # ---- identity and the control scan

    def _identify(s, c, die):
        """coe_load._Session's settle and _identify on the die's USER4 loader. A settle
        that times out ("no status word", "never settled") is retried up to
        IDENTIFY_TRIES times on a reopened scan; a DNA mismatch or an invalid DNA is not
        (it propagates as LoadAborted and halts the broker)."""
        for k in range(IDENTIFY_TRIES):
            v, _ = c.select(die, 4)
            sess = L._Session(v, s.dies[die], dna_label=s.dies_label, health=False)
            try:
                st = sess._poll_settled()
            except L.LoadAborted as e:
                if k + 1 == IDENTIFY_TRIES:
                    raise
                s.identify_retries += 1
                s._say("JCBROKER_IDENTIFY_RETRY die %s: %s" % (die, e))
                c.open = None
                v.close_scan()
                continue
            sess._identify(st)
            c.identified.add(die)
            return

    def _ensure(s, die):
        """Connected, `die` identified on this connection, its USER3 scan open, and a
        good status read on it since it opened. Returns the view."""
        if s.conn is None:
            s._connect()
        c = s.conn
        if die not in c.identified:
            s._identify(c, die)
        if c.open == (die, 3):
            return c.views[(die, 3)]
        s.gen[die] += 1
        try:
            v, _ = c.select(die, 3)
        except BaseException:
            # the open's filler may or may not have reached the die: 0 or 1 desync
            s.ledger[die].append([0, 1, None, False, s.gen[die]])
            raise
        # the filler (16384 - lead bits after `lead` BYPASS zeros) is one whole slot of
        # zeros at the die by the end of its own command: always exactly one desync
        s.ledger[die].append([1, 1, None, True, s.gen[die]])
        s._settle(v, die)
        return v

    def _settle(s, v, die):
        """One good status after a scan open. SETTLE_EQUAL (1) is enough, unlike the
        loader's 2 x depth: every status here is self-checked (st_crc), the counters a
        loss is judged on (crc_fail, desync) are the frame core's own TCK-domain values
        latched at the slot start with no lag, and nothing is ever decided from a status
        staying the same. EXEC fields (last_done_seq, rsp_*) may lag; they are matched
        by seq, never by timing."""
        run = 0
        for _ in range(SETTLE_POLLS):
            if s._poll(v, die) is not None:
                run += 1
                if run >= SETTLE_EQUAL:
                    return s.st[die]
        raise BrokerError("no good USER3 control status from die %s in %d polls: is the "
                          "bitstream the composed card with the control core, and is "
                          "--chain right?" % (die, SETTLE_POLLS))

    def _xfer(s, v, die, slot, tag=None):
        """Shift one slot on the die's control scan. Records the slot in the die's ledger
        BEFORE it goes out (a link failure leaves it 'uncertain'); a good status resolves
        every earlier ledger slot (see _resolve). Returns the good status or None."""
        g = s.gen[die]
        e = [0, 1, tag, False, g]
        s.ledger[die].append(e)
        v.send(slot)
        tdo = v.recv()
        # A slot is complete at the die (has a verdict) once its LAST bit is in. With
        # `lead` BYPASS bits ahead of the die, that bit only arrives with the NEXT
        # command on the same scan; with lead 0, by the end of its own. A slot whose
        # completion is not proven may have been abandoned part-shifted (no verdict,
        # never executes) or not: 'uncertain'.
        for x in s.ledger[die][:-1]:
            if x[4] == g:
                x[3] = True
        e[3] = v.lead == 0
        st = ctl_status(tdo, v.status_offset)
        if st is None:
            return None
        if st is BAD_ST:
            s.st_crc_fails += 1
            return None
        s._resolve(die, st, s.ledger[die][:-1])
        s.ledger[die] = [e]
        first = s.st[die] is None
        s.st[die] = st
        s._reset_check(die, st, first)
        return st

    def _reset_check(s, die, st, first):
        """rtl/jc_ctl_core.vhd: after an executor reset last_done_seq reads NONE again and
        frames still queued execute afterwards. At this process's first status a NONE is
        only a warning (a fresh bitstream looks the same). Later, last_done_seq going
        BACK to NONE after this process sent frames is a reset: every frame it had in
        flight or completed is suspect, so the die's window state is UNKNOWN and a frame
        in flight fails."""
        if st["last_done_seq"] != NOP_SEQ:
            s.saw_done[die] = True
            return
        if first:
            s._say("JCBROKER_WARN die %s: last_done_seq is none: executor reset or fresh "
                   "bitstream; queued frames from a previous host may still execute" % die)
            return
        if s.saw_done[die] and s.issued[die]:
            s.saw_done[die] = False
            w = s._mark_unknown(die, "executor reset observed (last_done_seq went back to "
                                     "none)")
            if s.inflight[die] is not None:
                raise w

    def _poll(s, v, die):
        return s._xfer(v, die, s._nop(die))

    def _resolve(s, die, st, entries):
        """The frame core's crc_fail and desync count every complete slot that failed,
        and are latched at each slot's start with no lag, so between two good statuses
        their rise D is exactly the number of failed slots among `entries` (the slots
        shifted in between). Each entry may contribute [lo, hi] failures: a NOP or frame
        0..1, the open filler exactly 1 (0..1 if the open itself failed). For an op
        frame in the window: if only 'it passed' fits D it PASSED (it will execute;
        NOTFAILED if its completion at the die is not proven, see _xfer); if only 'it
        failed' fits, it is LOST and can never execute; otherwise AMBIGUOUS. A rising ovf makes a pass AMBIGUOUS
        (the FIFO may have dropped it)."""
        prev = s.st[die]
        if prev is None:
            for e in entries:
                if e[2] is not None:
                    s.verdict[e[2]] = "AMBIGUOUS"
            return
        D = ((st["crc_fail"] - prev["crc_fail"]) & 0xFFFF) + \
            ((st["desync"] - prev["desync"]) & 0xFFFF)
        ovf_rose = st["ovf"] and not prev["ovf"]
        for i, e in enumerate(entries):
            if e[2] is None:
                continue
            lo = sum(x[0] for j, x in enumerate(entries) if j != i)
            hi = sum(x[1] for j, x in enumerate(entries) if j != i)
            passed, failed = lo <= D <= hi, lo <= D - 1 <= hi
            if passed and not failed:
                v = "PASSED" if e[3] else "NOTFAILED"
                if ovf_rose:
                    v = "AMBIGUOUS"
            elif failed and not passed:
                v = "LOST"
            else:
                v = "AMBIGUOUS"
            s.verdict[e[2]] = v

    def _nop(s, die):
        return build_frame(NOP_SEQ, C.OP_NOP, 0, None, 1, s.ack[die])

    def _alloc(s, die):
        st = s.st[die]
        n = s.seq[die]
        # The executor REJECTS ("01") a read whose seq is 0xFFFFFFFF or the last published
        # rsp_seq; the broker's seqs only ever move forward, and these are skipped too.
        avoid = {NOP_SEQ, st["last_done_seq"], st["rsp_seq"], st["err_seq"], s.ack[die]}
        avoid.update(s.accepted[die])
        if n is None:
            # first frame of this process: a uniform random draw, never a function of
            # last_done_seq (see __init__)
            for _ in range(SEQ_DRAWS):
                n = s.seq_rng() & M32
                if n not in avoid:
                    break
        s.issued[die] = True
        while n in avoid:
            n = (n + 1) & M32
        s.seq[die] = (n + 1) & M32
        return n

    def _take(s, die, st, mine, count):
        """The response in `st` if its seq is one of this frame's (`mine`), its count is
        the one asked for and its rsp_crc checks: accepted, and acked from the next frame
        on. None if no response of ours is presented; False if one is but it does not
        check (counted, never acked: the core re-presents it)."""
        if not (st["rsp_valid"] and st["rsp_seq"] in mine):
            return None
        if st["rsp_count"] != count:
            s.rsp_count_mismatches += 1
            s._say("JCBROKER_RSP_COUNT die %s seq %d: %d items, asked for %d; re-polling"
                   % (die, st["rsp_seq"], st["rsp_count"], count))
            return False
        if not rsp_ok(st):
            s.rsp_crc_mismatches += 1
            s._say("JCBROKER_RSP_CRC die %s seq %d: mismatch, re-polling"
                   % (die, st["rsp_seq"]))
            return False
        s.ack[die] = st["rsp_seq"]
        s.accepted[die].append(st["rsp_seq"])
        return st["rsp"][:count]

    def _discard(s, die, x):
        """Ack a presented response this broker never accepted and that is not one of the
        current frame's seqs, so the core releases it (a read given up on, or an earlier
        process's). A seq the core is not presenting makes the ack a no-op there."""
        s.discarded += 1
        s._say("JCBROKER_DISCARD die %s: response seq %d was never accepted; acking it "
               "to release the buffer" % (die, x))
        s.ack[die] = x

    def _seen(s, die, x):
        """A presented response seq the broker has already accepted (or released): it is
        ignored, whatever its words. The ack slot still shifts the tail of the response
        after the ack, and a following MEM_RD may overwrite words 492-495 in that very
        slot (Task 3), so such a presentation can fail rsp_crc: it is never acted on."""
        return x == s.ack[die] or x in s.accepted[die]

    def _frame(s, die, op, addr, items, count):
        """_frame_once, plus: ANY failure while a frame that may have executed is in
        flight (not proven LOST, not MEM_RD) marks the die's window state UNKNOWN, and an
        AXI error on a fixed-window op (other than a "01" rejection, which executed
        nothing) does too: the op stops at the first error, part-done."""
        s.inflight[die] = None
        try:
            return s._frame_once(die, op, addr, items, count)
        except WindowUnknown:
            raise
        except AxiError as e:
            if op in FIX_OPS and e.partial:
                s._mark_unknown(die, str(e))
                e.args = ("%s; die %s window state is UNKNOWN (the op stops at its first "
                          "error, part-done)" % (e, die),)
            raise
        except Exception as e:
            cur = s.inflight[die]
            if cur is None or op == C.OP_MEM_RD or s.verdict.get(cur) == "LOST":
                raise
            w = s._mark_unknown(die, "seq %d in flight when %s: %s" % (cur, type(e).__name__, e))
            if isinstance(e, (coe.IRNotAllowed, coe.TapProtocolError, L.LoadAborted)):
                e.args = ("%s; %s" % (e, w),)
                raise                                  # still halts the broker
            raise w from e
        finally:
            s.inflight[die] = None

    def _frame_once(s, die, op, addr, items, count):
        """One frame on `die`, confirmed exactly once. Returns the read items, or None.

        The frame is (re)sent only when it has never gone out or the ledger proved it
        LOST (its own slot failed CRC or desynced, so it can never execute). Every other
        outcome waits for the die's own evidence of completion (last_done_seq or a
        checked response of one of its seqs), across reconnects; if that does not come,
        the request fails and, for anything but MEM_RD, the die's window state is
        UNKNOWN. MEM_RD (a plain HBM read) may be resent when its fate is unknown."""
        read = op in READ_OPS
        mine = []
        cur = None                   # the seq in flight
        lost_left, link_left = CRC_RETRIES, LINK_RETRIES
        polls = bad = 0
        while True:
            try:
                v = s._ensure(die)
                if cur is None:
                    if read:
                        got = s._release(v, die, mine, count)
                        if got is not None:
                            return got
                    cur = s._alloc(die)
                    s.inflight[die] = cur
                    mine.append(cur)
                    polls = 0
                    s.verdict[cur] = None
                    st = s._xfer(v, die, build_frame(cur, op, addr, items, count, s.ack[die]),
                                 tag=cur)
                else:
                    st = s._poll(v, die)
                while True:
                    if st is not None:
                        if st["axi_err"] and st["err_seq"] in mine:
                            # Never resent, whatever the op or code (Task 3 ruling): the
                            # executor stops at the first error with the items before it
                            # done, and reports no count. "01" is the executor refusing
                            # the frame outright (nothing ran); a timeout code is
                            # treated like any other error.
                            resp = st["axi_resp"]
                            if resp == AXI_RESP_REJECTED:
                                s.rejected += 1
                                raise AxiError("die %s seq %d (op %d at %#x): rejected by the "
                                               "executor (axi_resp 01), nothing executed"
                                               % (die, st["err_seq"], op, addr), resp=resp,
                                               partial=False)
                            raise AxiError("die %s seq %d (op %d at %#x): AXI error, resp %d; "
                                           "items may have partly executed (done_items is "
                                           "a lower bound)" % (die, st["err_seq"], op, addr,
                                                               resp), resp=resp, partial=True)
                        if read:
                            got = s._take(die, st, mine, count)
                            if got is False:
                                bad += 1
                                if bad > RSP_CRC_RETRIES:
                                    raise s._mark_unknown(die, "seq %d: its response failed "
                                                          "rsp_crc/rsp_count %d times"
                                                          % (st["rsp_seq"], bad))
                            elif got is not None:
                                return got
                            elif (st["rsp_valid"] and st["rsp_seq"] not in mine
                                    and not s._seen(die, st["rsp_seq"])):
                                s._discard(die, st["rsp_seq"])
                        elif st["last_done_seq"] in mine:
                            return None
                    vd = s.verdict.get(cur)
                    if vd == "LOST":
                        if lost_left == 0:
                            raise FrameLost("die %s seq %d: its own slot failed CRC or "
                                            "desynced (not executed); already resent %d "
                                            "time(s)" % (die, cur, CRC_RETRIES))
                        lost_left -= 1
                        s.crc_retries += 1
                        s._say("JCBROKER_RETRY die %s seq %d lost (own slot failed)"
                               % (die, cur))
                        cur = s.inflight[die] = None
                        break
                    if polls >= CTL_POLLS:
                        if op == C.OP_MEM_RD and vd != "PASSED" and lost_left > 0:
                            lost_left -= 1
                            s.crc_retries += 1
                            cur = s.inflight[die] = None
                            break
                        why = ("die %s seq %d (op %d at %#x): not done after %d polls, "
                               "verdict %s" % (die, cur, op, addr, CTL_POLLS, vd))
                        if op == C.OP_MEM_RD:
                            raise CtlTimeout(why)        # an HBM read touches no window
                        raise s._mark_unknown(die, why)
                    polls += 1
                    st = s._poll(v, die)
            except L.LinkFault as e:
                if link_left == 0:
                    raise s._link_unknown(die, cur, op, e)
                link_left -= 1
                s._recover(e)
            except L.LinkLost as e:
                if link_left == 0:
                    s._drop(clean=False)
                    raise s._link_unknown(die, cur, op, e)
                link_left -= 1
                s._link_lost(e)

    def _link_unknown(s, die, cur, op, e):
        if cur is None or s.verdict.get(cur) == "LOST" or op == C.OP_MEM_RD:
            return e
        return s._mark_unknown(die, "seq %d in flight when the link was given up (%s)"
                               % (cur, e))

    def _release(s, v, die, mine, count):
        """Before a read: poll (each NOP carrying the ack) until no response is
        presented, so the next read can never go out ahead of the last one's ack. A
        presented response of one of THIS frame's seqs is accepted, never released."""
        bad = 0
        for _ in range(CTL_POLLS):
            st = s.st[die]
            if not st["rsp_valid"]:
                return None
            x = st["rsp_seq"]
            if x in mine:
                got = s._take(die, st, mine, count)
                if got:
                    return got
                bad += 1
                if bad > RSP_CRC_RETRIES:
                    raise s._mark_unknown(die, "seq %d: its response failed rsp_crc/"
                                          "rsp_count %d times" % (x, bad))
            elif not s._seen(die, x):
                s._discard(die, x)
            s._poll(v, die)
        raise CtlTimeout("die %s: response seq %d still presented after %d acked polls"
                         % (die, s.st[die]["rsp_seq"], CTL_POLLS))

    def _recover(s, e):
        """A bad CoE reply on a still-framed connection: drain() then resync() through
        the open view, then reopen on the next _ensure."""
        c = s.conn
        s._say("JCBROKER_RECOVER %s" % e)
        k, c.open = c.open, None
        try:
            if k is not None:
                c.views[k].recover()
        except L.LinkLost as e2:
            s._link_lost(e2)

    # ---- ops

    def rd32(s, die, off):
        return s._frame(die, C.OP_RD_INC, off, None, 1)[0]

    def wr32(s, die, off, val):
        s._frame(die, C.OP_WR_INC, off, [val], 1)

    def _partial(s, die, fix, done, total, e):
        """A wrn/rdn failed after `done` of `total` items completed (frames confirmed).
        The reply carries done_items. On a fixed window anything done means the window
        moved and the request did not finish: UNKNOWN, if the failure itself has not
        already said so."""
        if fix and done and not isinstance(e, WindowUnknown) and \
                "window state is UNKNOWN" not in str(e):
            w = s._mark_unknown(die, "%d of %d items done when %s: %s"
                                % (done, total, type(e).__name__, e))
            if isinstance(e, (coe.IRNotAllowed, coe.TapProtocolError, L.LoadAborted)):
                e.args = ("%s; %s" % (e, w),)
            else:
                e = w
        e.done_items = done
        # exact only if the failing frame provably ran nothing
        e.done_items_exact = (isinstance(e, AxiError) and not e.partial) or \
            (not isinstance(e, (AxiError, WindowUnknown)) and "window state is UNKNOWN" not in str(e))
        return e

    def wrn(s, die, off, fix, vals):
        op = C.OP_WR_FIX if fix else C.OP_WR_INC
        done = 0
        try:
            for i in range(0, len(vals), C.MAX_ITEMS):
                chunk = vals[i:i + C.MAX_ITEMS]
                s._frame(die, op, off if fix else off + 4 * i, chunk, len(chunk))
                done += len(chunk)
        except Exception as e:
            raise s._partial(die, fix, done, len(vals), e)

    def rdn(s, die, off, fix, n):
        op = C.OP_RD_FIX if fix else C.OP_RD_INC
        out = []
        try:
            for i in range(0, n, C.MAX_ITEMS):
                k = min(C.MAX_ITEMS, n - i)
                out += s._frame(die, op, off if fix else off + 4 * i, None, k)
        except Exception as e:
            raise s._partial(die, fix, len(out), n, e)
        return out

    def memrd(s, die, addr, n):
        lo = addr - addr % C.WORD_BYTES
        hi = (addr + n + C.WORD_BYTES - 1) // C.WORD_BYTES * C.WORD_BYTES
        fence = s.fences.get(die)
        if fence is not None:
            fence.check(lo, hi, s.allow_image_read)
        elif not s.allow_image_read:
            raise Refused("no --manifest for die %s, so its weight image is unknown; memrd "
                          "is refused on it unless the broker runs with --allow-image-read"
                          % die)
        out = bytearray()
        a = lo
        while a < hi:
            nb = min(C.MAX_PAYLOAD_BYTES, hi - a)
            words = s._frame(die, C.OP_MEM_RD, a, None, nb // 4)
            out += b"".join(struct.pack("<I", w) for w in words)
            a += nb
        return bytes(out[addr - lo:addr - lo + n])

    def status(s):
        dies = {}
        for d in s.chain:
            st = s.st[d] or {}
            dies[d] = dict(dna=L.dna_mask(s.dies[d]),
                           identified=bool(s.conn and d in s.conn.identified),
                           manifest=d in s.fences,
                           window_state="UNKNOWN: %s" % s.unknown[d] if s.unknown[d] else "ok",
                           **{k: st.get(k) for k in ("last_done_seq", "crc_fail", "desync",
                                                     "ovf", "axi_err", "err_seq")})
        return {"ok": True, "broker_id": s.broker_id, "dies": dies, "connections": s.connections,
                "connected": s.conn is not None,
                "secs_on_connection": (s.now() - s.conn.t0) if s.conn else None,
                "reconnects": s.reconnects, "crc_retries": s.crc_retries,
                "rsp_crc_mismatches": s.rsp_crc_mismatches,
                "rsp_count_mismatches": s.rsp_count_mismatches,
                "st_crc_fails": s.st_crc_fails, "identify_retries": s.identify_retries,
                "rejected": s.rejected,
                "responses_discarded": s.discarded, "halted": s.halted,
                "telemetry": {"secs": s.tel_secs, "disabled": s.tel_disabled,
                              "ok": s.tel_ok, "missing": s.tel_missing,
                              "setup": s.tel_setup, "regulators": s.tel_regs,
                              "sysmon": s.tel_sysmon, "fabric": s.tel_fabric,
                              "setup_sent": bool(s.conn is not None and s.conn.setup_sent)}}

    # ---- telemetry (BMC regulator reads between requests)

    def telemetry_tick(s):
        """Take a sample if one is due. Called before every die op and from the serve
        loop; never raises (a failed sample is recorded, not propagated)."""
        if (s.tel_secs > 0 and s.tel_disabled is None and not s.halted
                and (s.tel_last is None or s.now() - s.tel_last >= s.tel_secs)):
            s._tel_sample()

    def _tel_sample(s):
        seq, s.tel_next = s.tel_next, s.tel_next + 1
        s.tel_last = s.now()
        t = s.wall()
        rec = {"seq": seq, "t": round(t, 3),
               "ts": datetime.datetime.fromtimestamp(t).astimezone().isoformat(timespec="milliseconds"),
               "ok": False, "err": None,
               "slots": {sl: {f: None for f in TEMPS.FIELDS} for sl in coe.BMC_SLOT_BUS},
               "dies": {d: {f: None for f in TEMPS.SYSMON_FIELDS} for d in s.chain},
               "fabric": {}, "dies_src": {d: None for d in s.chain}}
        p0 = time.perf_counter()
        try:
            s._tel_read(rec)
            rec["ok"] = True
        except (coe.IRNotAllowed, coe.TapProtocolError, L.LoadAborted) as e:
            rec["err"] = "%s: %s" % (type(e).__name__, e)
            s._halt(e)
        except Exception as e:
            rec["err"] = "%s: %s" % (type(e).__name__, e)
        cost = (time.perf_counter() - p0) * 1e3
        rec["cost_ms"] = round(cost, 3)
        s.tel_cost_sum += cost
        s.tel_cost_max = max(s.tel_cost_max, cost)
        if rec["ok"]:
            s.tel_ok += 1
            s.tel_fail_run = 0
        else:
            s.tel_missing += 1
            s.tel_fail_run += 1
            s._say("JCBROKER_TELEM_FAIL seq %d %s" % (seq, rec["err"]))
            if s.tel_fail_run >= TELEM_FAIL_LIMIT and s.tel_disabled is None:
                s.tel_disabled = "%d failed samples in a row, last: %s" % (s.tel_fail_run, rec["err"])
                s._say("JCBROKER_TELEM_DISABLED %s" % s.tel_disabled)
        s.tel.append(rec)
        if s.tel_csv:
            try:
                new = not os.path.exists(s.tel_csv)
                with open(s.tel_csv, "a") as f:
                    if new:
                        f.write(",".join(TEMPS.CSV_HEADER) + "\n")
                    for r in TEMPS.csv_rows([rec]):
                        f.write(",".join(r) + "\n")
            except OSError as e:
                s._say("JCBROKER_TELEM_CSV %s" % e)
        return rec

    def _tel_read(s, rec):
        """The ten reads on a connection with no scan open, then resync(). Link losses
        and bad replies are handled as in a request; the exception still propagates so
        the sample is recorded as failed."""
        s._maybe_rotate()
        if s.tel_fabric:
            # ordinary USER3 frames, BEFORE the scan is closed for the BMC: their failures are
            # handled exactly as a request's (_frame), and propagate to fail the sample
            s._tel_fabric(rec)
            if not (s.tel_regs or s.tel_sysmon or s.tel_setup):
                s._tel_fill(rec)
                return
        if s.conn is None:
            s._connect()
        c = s.conn
        try:
            if c.open is not None:
                v, c.open = c.views[c.open], None
                v.close_scan()
            if s.tel_setup and not c.setup_sent:
                c.setup_sent = True       # once per connection, sent or failed: never per sample
                rec["setup"] = s._tel_setup(c)
            if s.tel_regs:
                for sl in coe.BMC_SLOT_BUS:
                    for f in TEMPS.FIELDS:
                        rec["slots"][sl][f] = TEMPS.decode(f, c.client.bmc_read("%s.%s" % (sl, f)))
            if s.tel_sysmon:
                for die in s.chain:
                    dev = s.chain.index(die)
                    for f in TEMPS.SYSMON_FIELDS:
                        slr, reg = int(f[3]), f[5:]
                        rec["dies"][die][f] = TEMPS.decode_sysmon(reg, c.client.sysmon_read(dev, slr, reg))
            c.client.park_after_bmc()
            c.client.resync()
            s._tel_fill(rec)
        except L.LinkLost as e:
            s._tel_park_later(c)
            s._link_lost(e)
            raise
        except (coe.IRNotAllowed, coe.TapProtocolError):
            raise
        except OSError as e:
            s._tel_park_later(c)
            s._link_lost(L.LinkLost(e))
            raise
        except (coe.CoEError, L.LinkFault, ValueError) as e:
            s._say("JCBROKER_RECOVER telemetry %s" % e)
            try:
                c.client.drain()
                if getattr(c.client, "bmc_ir", None) or c.client.tap is coe.BMC_IDLE:
                    # the BMC answered (a framed reply), so its command ended: park first,
                    # never a resync with a SYSMON_DRP IR possibly loaded
                    c.client.park_after_bmc(assume_idle=True)
                c.client.resync()
            except OSError as e2:
                s._link_lost(L.LinkLost(e2))
            except (coe.IRNotAllowed, coe.TapProtocolError):
                raise
            except Exception:
                s._drop(clean=False)
            raise

    def _tel_fabric(s, rec):
        """One RD_INC of the fabric SYSMON page per die (jc_temps.FABRIC_*). A page without
        FABRIC_ID is `absent` (an older bitstream), recorded and not an error."""
        for die in s.chain:
            words = s._frame(die, C.OP_RD_INC, TEMPS.FABRIC_BASE, None, TEMPS.FABRIC_WORDS)
            f, why = TEMPS.parse_fabric(words)
            rec["fabric"][die] = f if f is not None else {"absent": why}

    def _tel_fill(s, rec):
        """The per-die SYSMON fields: the JTAG replay's where it gave them, else the fabric's
        current values; dies_src says which (None: neither)."""
        for die in s.chain:
            g, f = rec["dies"][die], rec["fabric"].get(die) or {}
            if any(g[k] is not None for k in TEMPS.SYSMON_FIELDS):
                rec["dies_src"][die] = "jtag"
            elif "version" in f and any(f.get(k) is not None for k in TEMPS.SYSMON_FIELDS):
                for k in TEMPS.SYSMON_FIELDS:
                    g[k] = f.get(k)
                rec["dies_src"][die] = "fabric"

    def _tel_setup(s, c):
        """--telemetry-setup: the bridge's per-connection setup commands (coe.BMC_SETUP_COMMANDS,
        by name, byte for byte), once per BMC connection, before that connection's first
        telemetry read. One JCBROKER_TELEM_SETUP line per command sent, ok or not; a failure
        raises out of the sample (recorded failed, handled as any bad reply in a sample) and
        is not retried on this connection. Returns the names sent."""
        sent = []
        for name in s.tel_setup:
            cmd, payload, _ = coe.BMC_SETUP_COMMANDS[name]
            what = "conn=%d name=%s cmd=%#x req=%s" % (s.connections, name, cmd, payload.hex())
            try:
                st, ms = c.client.bmc_setup(name)
            except coe.CoEError as e:
                s._say("JCBROKER_TELEM_SETUP %s FAIL %s" % (what, e))
                raise
            sent.append(name)
            s._say("JCBROKER_TELEM_SETUP %s status=%#010x ms=%.2f" % (what, st, ms))
        s._say("JCBROKER_TELEM_SETUP_DONE conn=%d n=%d" % (s.connections, len(sent)))
        return sent

    def _tel_park_later(s, c):
        """The link died inside a sample: if a SYSMON_DRP IR may be loaded, the next
        connection parks before its resync (coe.CoE.park_first)."""
        if getattr(c.client, "bmc_ir", None) or getattr(c.client, "tap", None) is coe.BMC_IDLE:
            s.park_pending = True

    def telemetry(s, since=None, now=False):
        nxt = s.tel_next
        if now and s.tel_secs > 0 and s.tel_disabled is None and not s.halted:
            s._tel_sample()
        r = {"ok": True, "enabled": s.tel_secs > 0 and s.tel_disabled is None,
             "secs": s.tel_secs, "disabled": s.tel_disabled, "next": nxt,
             "ok_count": s.tel_ok, "missing_count": s.tel_missing,
             "cost_ms_mean": round(s.tel_cost_sum / max(1, s.tel_ok + s.tel_missing), 3),
             "cost_ms_max": round(s.tel_cost_max, 3), "csv": s.tel_csv}
        if since is not None:
            oldest = s.tel[0]["seq"] if s.tel else s.tel_next
            r["oldest"] = oldest
            r["dropped"] = since < oldest
            r["samples"] = [x for x in s.tel if x["seq"] >= since]
        return r

    # ---- requests

    def handle(s, req):
        try:
            if not isinstance(req, dict):
                raise ValueError("a request is a JSON object")
            op = req.get("op")
            if op == "status":
                return s.status()
            if op == "telemetry":
                since = req.get("since")
                if since is not None and (type(since) is not int or since < 0):
                    raise ValueError("since must be an integer >= 0, got %r" % (since,))
                now = req.get("now", False)
                if type(now) is not bool:
                    raise ValueError("now must be true or false, got %r" % (now,))
                return s.telemetry(since, now)
            if s.halted:
                raise Halted(s.halted)
            die = req.get("die")
            if die not in s.chain:
                raise ValueError("die must be one of %s, got %r" % ("/".join(s.chain), die))
            if op == "rd32":
                off = _off(req, 1)
                return s._run(lambda: {"ok": True, "val": s.rd32(die, off)})
            if op == "wr32":
                off, val = _off(req, 1), _u(req, "val", 32)
                return s._run(lambda: (s.wr32(die, off, val), {"ok": True})[1])
            if op == "wrn":
                fix, vals = _bool(req, "fix"), req.get("vals")
                if (not isinstance(vals, list) or not 1 <= len(vals) <= MAX_N
                        or any(type(x) is not int or not 0 <= x <= M32 for x in vals)):
                    raise ValueError("vals must be a list of 1..%d integers 0..2^32-1" % MAX_N)
                off = _off(req, 1 if fix else len(vals))
                return s._run(lambda: (s.wrn(die, off, fix, vals), {"ok": True})[1])
            if op == "rdn":
                fix, n = _bool(req, "fix"), _u(req, "n", 32)
                if not 1 <= n <= MAX_N:
                    raise ValueError("n must be 1..%d, got %d" % (MAX_N, n))
                off = _off(req, 1 if fix else n)
                return s._run(lambda: {"ok": True, "vals": s.rdn(die, off, fix, n)})
            if op == "memrd":
                addr, n = _u(req, "addr", 64), _u(req, "n", 32)
                if not 1 <= n <= MAX_MEMRD or addr + n > L.HBM_SIZE:
                    raise ValueError("memrd needs 1..%d bytes inside the %d GiB HBM map"
                                     % (MAX_MEMRD, L.HBM_SIZE >> 30))
                return s._run(lambda: {"ok": True, "hex": s.memrd(die, addr, n).hex()})
            raise ValueError("unknown op %r" % (op,))
        except (coe.IRNotAllowed, coe.TapProtocolError, L.LoadAborted) as e:
            s._halt(e)
            return err_reply(e)
        except Exception as e:
            return err_reply(e)

    def _run(s, fn):
        s.telemetry_tick()
        if s.halted:
            raise Halted(s.halted)
        s._maybe_rotate()
        return fn()

    def close(s):
        s._drop(clean=True)


def _u(req, k, bits):
    v = req.get(k)
    if type(v) is not int or not 0 <= v < 1 << bits:
        raise ValueError("%s must be an integer 0..2^%d-1, got %r" % (k, bits, v))
    return v

def _off(req, n_items):
    v = _u(req, "off", 32)
    if v % 4:
        raise ValueError("off must be 4-byte aligned, got %#x" % v)
    if v + 4 * n_items > 1 << 32:
        raise ValueError("off %#x + %d items runs past the 32-bit AXI-Lite space" % (v, n_items))
    return v

def _bool(req, k):
    v = req.get(k)
    if type(v) is not bool:
        raise ValueError("%s must be true or false, got %r" % (k, v))
    return v


# ---------------------------------------------------------------- the Unix socket

def _line(obj):
    return (json.dumps(obj, separators=(",", ":")) + "\n").encode()


class Server:
    """One client at a time; requests are served in order, one line each way."""
    def __init__(s, broker):
        s.b, s.client, s.buf, s.refused = broker, None, bytearray(), 0

    def offer(s, conn):
        if s.client is not None:
            s.refused += 1
            try:
                conn.sendall(_line({"ok": False, "err": "Busy: the broker already has a "
                                    "client and serves one at a time"}))
            except OSError:
                pass
            conn.close()
            return False
        conn.setblocking(True)
        s.client, s.buf = conn, bytearray()
        return True

    def _end(s):
        c, s.client, s.buf = s.client, None, bytearray()
        if c is not None:
            try:
                c.close()
            except OSError:
                pass

    def pump(s):
        """Read what the client sent (one recv) and answer every complete line."""
        try:
            data = s.client.recv(1 << 20)
        except OSError:
            data = b""
        if not data:
            s._end()
            return
        s.buf += data
        while s.client is not None:
            i = s.buf.find(b"\n")
            if i < 0:
                if len(s.buf) > LINE_MAX:
                    s._send(err_reply(ValueError("request line over %d bytes" % LINE_MAX)))
                    s._end()
                return
            line, s.buf = bytes(s.buf[:i]), s.buf[i + 1:]
            if not line.strip():
                continue
            try:
                req = json.loads(line)
            except Exception as e:          # ValueError, RecursionError on deep nesting
                rsp = err_reply(e)
            else:
                rsp = s.b.handle(req)
            s._send(rsp)

    def _send(s, rsp):
        try:
            s.client.sendall(_line(rsp))
        except OSError:
            s._end()

    def serve(s, listener, stop=lambda: False, timeout=1.0):
        sel = selectors.DefaultSelector()
        sel.register(listener, selectors.EVENT_READ, None)
        reg = None
        try:
            while not stop():
                events = sel.select(timeout)
                if not events:
                    tick = getattr(s.b, "telemetry_tick", None)
                    if tick is not None:
                        tick()
                for key, _ in events:
                    if key.data is None:
                        conn, _ = listener.accept()
                        if s.offer(conn):
                            # the previous client may have ended earlier in THIS round (pump),
                            # and its closed fd number can come straight back as `conn`'s:
                            # unregister it first, or register() raises KeyError and kills
                            # serve (MEASURED 2026-12-03: jc_temps wrap's back-to-back clients)
                            if reg is not None:
                                sel.unregister(reg)
                                reg = None
                            sel.register(conn, selectors.EVENT_READ, "client")
                            reg = conn
                    else:
                        s.pump()
                if reg is not None and s.client is not reg:
                    sel.unregister(reg)
                    reg = None
        finally:
            sel.close()


def listen(path):
    """Bind the broker's Unix socket at `path`, mode 0600. A socket file already there
    is refused if something answers on it (another broker), else replaced."""
    if os.path.lexists(path):
        if not stat.S_ISSOCK(os.lstat(path).st_mode):
            raise L.LoadAborted("%s exists and is not a socket" % path)
        probe = socket.socket(socket.AF_UNIX)
        try:
            probe.connect(path)
        except OSError:
            os.unlink(path)
        else:
            probe.close()
            raise L.LoadAborted("another broker is serving %s" % path)
    lst = socket.socket(socket.AF_UNIX)
    old = os.umask(0o177)
    try:
        lst.bind(path)
    finally:
        os.umask(old)
    os.chmod(path, 0o600)
    lst.listen(2)
    return lst


# ---------------------------------------------------------------- CLI

def _manifest_arg(v):
    die, sep, path = v.partition("=")
    if not sep or die not in L.DIE_NAMES or not path:
        raise argparse.ArgumentTypeError("--manifest takes DIE=PATH with DIE A or B, got %r" % v)
    return die, path


def main(argv=None):
    # SIGINT must stop the broker however it was started (2026-10-09: it ignored SIGINT on
    # the BC-250). A non-interactive shell starts `cmd &` with SIGINT set to SIG_IGN
    # (hw/jc/host/jc_bc_lane.sh: `nohup python3 ... &`), and Python installs its
    # KeyboardInterrupt handler only when SIGINT is SIG_DFL at startup, so the broker
    # inherited SIG_IGN and only SIGTERM (no clean close) could end it.
    signal.signal(signal.SIGINT, signal.default_int_handler)
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("serve", help="hold the BMC and serve the Unix socket")
    p.add_argument("--bmc", required=True, help="the board BMC's address (no default)")
    p.add_argument("--chain", required=True, choices=["AB", "BA"])
    p.add_argument("--dies", required=True, help="die record from coe_load.py identify")
    p.add_argument("--sock", required=True, help="Unix socket path to serve")
    p.add_argument("--hz", type=L._hz_type, default=27_000_000)
    p.add_argument("--reconnect-secs", type=L._reconnect_secs_type, default=L.RECONNECT_SECS)
    p.add_argument("--manifest", type=_manifest_arg, action="append", default=[],
                   help="DIE=PATH: the weight image on that die (fences memrd)")
    p.add_argument("--allow-image-read", action="store_true")
    p.add_argument("--telemetry-secs", type=float, default=5.0,
                   help="BMC regulator telemetry between requests, at most once per this many "
                        "seconds (0: off)")
    p.add_argument("--telemetry-csv", help="append every telemetry sample to this CSV")
    p.add_argument("--no-telemetry-sysmon", action="store_true",
                   help="regulator reads only: no SYSMON_DRP die scans in a sample")
    p.add_argument("--no-telemetry-fabric", action="store_true",
                   help="no fabric SYSMON page reads (rd32 of 0x2F000) in a sample")
    p.add_argument("--no-telemetry-regulators", action="store_true",
                   help="no BMC regulator reads in a sample (SYSMON and/or setup only; bisection)")
    p.add_argument("--telemetry-setup", default="none",
                   help="the bridge's per-connection setup, once per BMC connection before its first "
                        "sample: none (default), bridge, bridge2, or a comma list of page, 1201, 1202 "
                        "(optionally .A/.B); see coe.BMC_SETUP_COMMANDS")
    a = ap.parse_args(argv)
    if a.telemetry_secs < 0:
        ap.error("--telemetry-secs must be >= 0")
    try:
        setup = coe.parse_bmc_setup(a.telemetry_setup)
    except ValueError as e:
        ap.error(str(e))
    if setup and a.telemetry_secs == 0:
        ap.error("--telemetry-setup is sent before a telemetry sample: it needs --telemetry-secs > 0")
    try:
        dies = {d: L.dna_for(a.dies, d) for d in a.chain}
        fences = {}
        for d, path in a.manifest:
            if d in fences:
                raise L.LoadAborted("--manifest given twice for die %s" % d)
            fences[d] = load_fence(path)
        br = Broker(lambda: coe.CoE(a.bmc), a.chain, dies, hz=a.hz,
                    reconnect_secs=a.reconnect_secs, fences=fences,
                    allow_image_read=a.allow_image_read, dies_label=a.dies, log=sys.stderr,
                    telemetry_secs=a.telemetry_secs, telemetry_csv=a.telemetry_csv,
                    telemetry_sysmon=not a.no_telemetry_sysmon, telemetry_setup=setup,
                    telemetry_regulators=not a.no_telemetry_regulators,
                    telemetry_fabric=not a.no_telemetry_fabric)
        lst = listen(a.sock)
    except (L.LoadAborted, OSError, ValueError, KeyError) as e:
        print("JCBROKER_ABORT %s: %s" % (type(e).__name__, e), flush=True)
        return 1
    print("JCBROKER_TELEM_SETUP_PLAN %s regulators=%d sysmon=%d secs=%g"
          % (",".join(setup) or "none", not a.no_telemetry_regulators, not a.no_telemetry_sysmon,
             a.telemetry_secs), file=sys.stderr, flush=True)
    print("JCBROKER_TELEM_FABRIC_PLAN fabric=%d base=%#x words=%d"
          % (not a.no_telemetry_fabric, TEMPS.FABRIC_BASE, TEMPS.FABRIC_WORDS), file=sys.stderr, flush=True)
    print("JCBROKER_READY %s" % a.sock, flush=True)
    try:
        Server(br).serve(lst)
    except KeyboardInterrupt:
        pass
    finally:
        br.close()
        lst.close()
        try:
            os.unlink(a.sock)
        except OSError:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
