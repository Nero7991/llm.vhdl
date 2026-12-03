"""Direct SQRL CoE client for the Jungle Cat BMC (no sqrl_bridge).

Protocol: docs/debugging/2026-10-05_jc-jtag-axi-host-path-is-latency-bound.md S12.
Only commands observed from the stock bridge are sent. The IR allowlist is the one
guard against shifting JPROGRAM or an eFUSE opcode (xcvu35p_fsvh2104.bsd); keep it. Two
allowlists since 2026-12-03: IR_ALLOW for this client's own TMS-driven ir_scan (BYPASS,
IDCODE, USER3, USER4), and check_bmc_scan for the BMC's compound scans (those four plus
SYSMON_DRP 0x937 and 0xde4, DRP READS of the captured addresses only, never a DRP write),
Oren's ruling.

Fix round 1: round 1's guard moved the IR allowlist down to `send()`, backed by a
shadow 16-state TAP machine advanced by every TMS bit transmitted.

Fix round 2 closed three gaps in that guard: an untokened CMD_TMS could enter
Capture-IR or latch Update-IR from the IR side with no real shift at all; the shadow
could desync (it started at an assumed Test-Logic-Reset and committed a predicted
state even on a failed reply); and the two per-call tokens were a bare identity check,
not bound to what was actually under them.

Fix round 3 (re-review, 2026-10-05) found the shadow could STILL desync, through a
path round 2 left wide open on purpose: the then-public `send()` validated a CMD_TMS
against the shadow but deferred the actual commit to `_call_token`, so calling the
public `send()` directly (as the old `CoE.call()` itself did not, but nothing stopped
a caller from doing) and reading `reply()` separately left the shadow exactly where it
started -- while the REAL TAP had moved. A second `send()`/`call()` then validated
against that stale shadow and could walk the real TAP into Capture-IR/Update-IR
believing it was still safe. Round 3's ruling, applied below:

  A. The public `send()` now accepts ONLY `CMD_TDI`. A TDI-only shift's wire form
     (`flags=0x20`, see `_require_tdi_shape`) holds TMS at 0 for the entire shift --
     there is no "last bit TMS=1" variant anywhere in `dr_payload`/`_require_tdi_shape`
     -- so a TDI-only shift cannot leave Shift-DR by construction. That is exactly why
     it is safe to leave public: there is nothing to predict and later confirm, unlike
     every CMD_TMS move. `send()` requires the shadow to already be Shift-DR (reached
     via `to_shift_dr()`) and refuses every other command, including CMD_TMS.
  B. Every CMD_TMS now goes through a synchronous vetted method -- `resync`, `ir_scan`,
     `to_shift_dr`, `exit_dr_to_idle`, `ir_shift_all_ones` -- and nothing else; there is
     no public way to send a CMD_TMS payload at all. Each one sets `s.tap = UNKNOWN`
     BEFORE the bytes go out, and restores the predicted end state only once the reply
     is confirmed good, inside a `try`/`finally` so a `BaseException` (Ctrl-C) leaves
     UNKNOWN rather than resurrecting a stale guess.
  C. `reply()` now takes the expected txn, checks it AND the status itself, forces
     `s.tap = UNKNOWN` on either failure (or on any exception at all, `BaseException`
     included), and always raises rather than returning silently on a mismatch.
  D. Every vetted method's step is bound to the state it must start from (`_TO_IR`
     only from Run-Test/Idle, the opcode/all-ones shift only from Shift-IR, `_EXIT_IR`
     only from Exit1-IR, the resync payload from any state at all) as well as to its
     exact payload shape; the private token that selects which binding applies is not
     a parameter of any public method.
  E. The handshake commands (`CMD_IDCODES`, `CMD_MODE`, and by the same reasoning every
     other one) can drive the real TAP by mechanisms this shadow does not model, so
     they now force `s.tap = UNKNOWN` unconditionally -- `start()` already resyncs
     afterward, which is now load-bearing rather than a courtesy.
  F. Minors: the unused padding bits in a CMD_TMS/CMD_TDI body's last byte must be zero
     (checked, not just ignored); UNKNOWN is a dedicated sentinel object, compared with
     `is`, not the integer `-1` (which merely happened not to collide with a real
     state). `resync()`'s own docstring now says plainly that it passes one Update-DR,
     under whatever instruction was active before, from 10 of the 16 starting states
     (see `tools/jc/derive_resync.py`'s `resync_check`-style analysis) -- harmless to
     `jc_frame_core`, which never acts on Update-DR, but it does mean any frame that was
     only partially shifted in before `resync()` was called is abandoned, not completed.

Task 9 (Task 8 final review, items N1-N3, 2026-10-05):

  N1. `send()` records every CMD_TDI txn in `s.outstanding` (send order) and `reply()`
      removes the oldest one when it reads a reply. Every vetted TMS move (resync
      included) and every handshake `call()` is refused while any are unread: the
      move's own reply() would otherwise read a pipelined CMD_TDI reply as its own and
      commit a TAP state on the strength of it. `drain()` reads every outstanding
      reply, forcing UNKNOWN on any bad one (exactly as reply() does) but reading the
      rest regardless, so the reply stream is clean afterwards. A reply() for a txn
      that is not the oldest outstanding one is refused without reading anything.
  N2. Recovery after a pipelined failure is `drain()` then `resync()`.
  N3. A CMD_TDI with nbits=0 is refused (the BMC's behaviour for it is not measured).

  Also: a reply whose bytes stop arriving part-way (socket closed, timeout, Ctrl-C
  inside the read) or whose header is malformed leaves the byte stream unframed, so
  no later reply can be matched to its command. That POISONS the connection (`s.dead`):
  every later write and read raises ConnectionError, nothing more is sent, and the
  caller must open a new connection and start() again. Same for a failed write.
  `CoE(ip, sock=...)` takes an already-made socket-like object (tests only; it never
  dials when one is given).
"""
import socket
import time, struct

IR_BYPASS, IR_IDCODE, IR_USER3, IR_USER4 = 0xFFF, 0x249, 0x8A4, 0x8E4
IR_ALLOW = {IR_BYPASS, IR_IDCODE, IR_USER3, IR_USER4}
IR_LEN = 12
CHAIN_DEVICES = 2                        # IR lengths 0x0c 0x0c read by start(): 2 devices
CMD_HELLO, CMD_SPEED, CMD_MODE = 0x80001000, 0x8000100C, 0x80001001
CMD_IDCODES, CMD_IRLEN = 0x80001010, 0x80001011
CMD_TMS, CMD_TDI = 0x8000100E, 0x8000100F
STATUS_OK = 0x8000000A

# BMC telemetry (2026-12-03, temps track). 0x80001110 is the BMC's I2C/PMBus tunnel to the
# board's voltage regulators, NOT a JTAG command: request `u8 i2c_addr, u8 bus, u8 nread,
# u8 0, write bytes` and the reply carries the `nread` bytes read. Decoded from the stock
# bridge's capture (/mnt/storage/fk33_builds/jungle_cat/coe.pcap, 2026-09-27; the bridge
# polls these ten requests once a second on the socket it holds, 194 polls in 21.9 s, reply
# median 0.24 ms, max 0.36 ms). Address 0x4d is the VCCINT regulator, 0x4f the HBM one; bus
# 0x00 is BMC slot "FPGA A" (polled after JTAG device 0's scans), 0x10 slot "FPGA B". The
# command bytes are PMBus READ_TEMPERATURE_1 (0x8d, 1 byte, degrees C), READ_VOUT (0x8b,
# LINEAR16 with exponent -8) and READ_IOUT (0x8c, LINEAR11). Checked against the bridge's
# own printout (tools/jc/fixtures/bridge_scan_2fpga.txt): d900 -> 0.848 V, 3c01 -> 1.234 V,
# f006 -> 1.50 A, e806 -> 0.75 A.
#
# ONLY these exact ten request payloads can be sent (bmc_read takes a name, never bytes).
# The bridge also sends, once per connection, `4d 00 00 00 00 00` (a PMBus PAGE=0 WRITE)
# and the unidentified 0x80001201/0x80001202 commands; this client sends none of them: a
# write to a voltage regulator is a voltage change in waiting (CLAUDE.md: VCCINT is Oren's).
# The die temperatures the bridge prints come from 0x80001012, a BMC-side JTAG IR+DR scan of
# the SYSMON_DRP opcodes (IR 0x937 / 0xde4). Since Oren's ruling of 2026-12-03 this client
# replays exactly those read scans (sysmon_read below, guarded by check_bmc_scan); ir_scan()'s
# own allowlist (IR_ALLOW) is unchanged.
CMD_BMC_I2C = 0x80001110
BMC_SLOT_BUS = {"A": 0x00, "B": 0x10}
BMC_VRM_ADDR = {"vrm": 0x4D, "hbm": 0x4F}
# name -> (payload, reply bytes)
BMC_TELEMETRY_READS = {}
for _slot, _bus in BMC_SLOT_BUS.items():
    for _name, _addr, _pm, _n in (("vrm_temp", 0x4D, 0x8D, 1), ("vrm_v", 0x4D, 0x8B, 2),
                                  ("vrm_a", 0x4D, 0x8C, 2), ("hbm_v", 0x4F, 0x8B, 2),
                                  ("hbm_a", 0x4F, 0x8C, 2)):
        BMC_TELEMETRY_READS["%s.%s" % (_slot, _name)] = (bytes([_addr, _bus, _n, 0, _pm]), _n)
del _slot, _bus, _name, _addr, _pm, _n

# The bridge's PER-CONNECTION SETUP (2026-12-03, relink track), opt-in only (jc_broker.py
# --telemetry-setup). On silicon the broker's regulator reads were all refused (status
# 0x8000000e at the first read) on a connection that never sent these; the stock bridge sends
# them once per slot after its IDCODES/IRLEN handshake, before its first regulator read. The
# capture (/mnt/storage/fk33_builds/jungle_cat/coe.pcap, 2026-09-27, requests 5-10 and again,
# identical, 13-18 after a second IDCODES/IRLEN) has, per slot, in this order:
#   1110  4d <bus> 00 00 00 00   PMBus WRITE of PAGE (cmd 0x00) = 0 to address 0x4d on the
#                                slot's bus, nread 0; reply 0 bytes, 0.24-0.30 ms
#   1201  <bus> 01               UNIDENTIFIED; reply 0 bytes after 83-99 ms (the only slow
#                                reply in the capture: the BMC does real work here)
#   1202  <bus> 00 00 00 40 42 0f 00   UNIDENTIFIED; a u32 LE 1000000 at offset 4 (an I2C clock
#                                in Hz, or a timeout in us: a GUESS, not decoded); reply
#                                0 bytes, 0.14 ms
# Every reply was STATUS_OK with no data. Nothing else in the capture is per-connection and
# non-JTAG. The bridge's session ALSO scans FUSE_DNA (IR 0xca4), FUSE_USER (0xce4),
# FUSE_USER_128 (0x664), SAMPLE/PRELOAD (0x041, a 1858-bit DR) and USERCODE (0x224) on each
# device once, through 0x80001012; none of those is on this client's allowlists and none is
# replayed (they are candidates for the GT PLL drop that only Oren can allow testing).
# Sent only by name (bmc_setup), byte for byte, never built from arguments.
CMD_BMC_SETUP_1201, CMD_BMC_SETUP_1202 = 0x80001201, 0x80001202
# name -> (command, payload, reply bytes); BMC_SETUP_ORDER is the capture's order
BMC_SETUP_COMMANDS = {}
BMC_SETUP_ORDER = []
for _slot, _bus in BMC_SLOT_BUS.items():
    for _name, _cmd, _payload in (("page", CMD_BMC_I2C, bytes([0x4D, _bus, 0, 0, 0x00, 0x00])),
                                  ("1201", CMD_BMC_SETUP_1201, bytes([_bus, 0x01])),
                                  ("1202", CMD_BMC_SETUP_1202, bytes([_bus, 0, 0, 0]) + (1000000).to_bytes(4, "little"))):
        BMC_SETUP_COMMANDS["%s.%s" % (_name, _slot)] = (_cmd, _payload, 0)
        BMC_SETUP_ORDER.append("%s.%s" % (_name, _slot))
del _slot, _bus, _name, _cmd, _payload


def parse_bmc_setup(spec):
    """--telemetry-setup: `none`, `bridge` (the capture's six commands, in its order),
    `bridge2` (that twice, as the capture has it), or a comma list of page / 1201 / 1202 (both
    slots) and page.A / 1201.B ... (one slot). A list is sent in the capture's order whatever
    order it is written in. Returns the list of names; raises ValueError on anything else."""
    spec = (spec or "none").strip()
    if spec == "none":
        return []
    if spec == "bridge":
        return list(BMC_SETUP_ORDER)
    if spec == "bridge2":
        return list(BMC_SETUP_ORDER) * 2
    want = set()
    for tok in spec.split(","):
        tok = tok.strip()
        hit = [n for n in BMC_SETUP_ORDER if n == tok or n.split(".")[0] == tok]
        if not hit:
            raise ValueError("--telemetry-setup: %r is not none, bridge, bridge2 or one of "
                             "page, 1201, 1202[.A|.B]" % tok)
        want.update(hit)
    return [n for n in BMC_SETUP_ORDER if n in want]


# SYSMON die telemetry (Oren's ruling 2026-12-03, CLAUDE.md "Jungle Cat JTAG"): IR 0x937 and
# 0xde4 are allowed for READ-ONLY die temperature/supply reads that replay sqrl_bridge's own
# read scans byte for byte; no write scans, no other opcode. The scans, from coe.pcap:
# 0x80001012 is the BMC's compound JTAG scan on ONE chain device (`u8 dev`, the BMC puts the
# other device in BYPASS itself). Each SYSMON register read is exactly these four commands
# (all 16 groups the capture holds: dev 0/1 x IR 0xde4/0x937 x DRP address 0/1/2/6):
#   1012  dev 09 0000 <IR, 12 bits LE>         IR scan                          reply 0 bytes
#   1012  dev 11 2000 <0x04000000|addr<<16>    32-bit DR shift: DRP READ command reply 0 bytes
#   100f  00 19 0c00                           12 idle TCKs (dev byte 00 always) reply 0 bytes
#   1012  dev 31 2000 00000000                 32-bit DR capture/shift, TDI 0    reply 4 bytes
# The 4-byte reply is the DRP data in [15:0] ([31:16] were 0 in all 168 captured reads).
# The DRP JTAG word is cmd [29:26] (0001 read, 0010 write), addr [25:16], data [15:0].
# IR 0xde4 is the BSDL's SYSMON_DRP (xcvu35p_fsvh2104.bsd, 110111_100100: the master SLR0's
# opcode in the high half); 0x937 (100100_110111) is the SLR1 form, the same split as every
# *_SLR1 opcode in that BSDL (e.g. CFG_OUT_SLR0 000100_100100 / CFG_OUT_SLR1 100100_000100).
CMD_BMC_SCAN = 0x80001012
IR_SYSMON_DRP = {0: 0xDE4, 1: 0x937}          # SLR -> IR
IR_ALLOW_BMC_SCAN = frozenset(IR_ALLOW | set(IR_SYSMON_DRP.values()))
SYSMON_REGS = {"temp": 0x00, "vccint": 0x01, "vccaux": 0x02, "vccbram": 0x06}
DRP_CMD_READ = 0x1
BMC_IDLE_TCKS = bytes.fromhex("00190c00")      # the 0x8000100f idle, verbatim


def sysmon_read_commands(dev, slr, reg):
    """The four (cmd, payload, reply bytes) of one SYSMON register read, built from the
    captured templates. Pinned byte for byte against coe.pcap by test_jc_temps.py."""
    if dev not in range(CHAIN_DEVICES) or slr not in IR_SYSMON_DRP or reg not in SYSMON_REGS:
        raise TapProtocolError("sysmon read: dev %r slr %r reg %r" % (dev, slr, reg))
    word = DRP_CMD_READ << 26 | SYSMON_REGS[reg] << 16
    return [(CMD_BMC_SCAN, bytes([dev, 0x09, 0, 0]) + IR_SYSMON_DRP[slr].to_bytes(2, "little"), 0),
            (CMD_BMC_SCAN, bytes([dev, 0x11]) + (32).to_bytes(2, "little") + word.to_bytes(4, "little"), 0),
            (CMD_TDI, BMC_IDLE_TCKS, 0),
            (CMD_BMC_SCAN, bytes([dev, 0x31]) + (32).to_bytes(2, "little") + bytes(4), 4)]


def check_bmc_scan(cmd, payload, ir_now):
    """The guard for every BMC compound scan this client sends (Oren's ruling 2026-12-03).
    `ir_now` is {dev: the IR this client last loaded on it through a BMC scan}. Refuses
    (IRNotAllowed / TapProtocolError, nothing sent): an IR scan of any value outside BYPASS,
    IDCODE, USER3, USER4, 0x937, 0xde4; any DR scan unless the device's IR is a SYSMON_DRP
    value; a DR command word that is not a DRP READ of a captured address with zero data
    (a DRP WRITE above all); a read-back scan whose TDI is not all zero; anything else.
    Returns the IR an IR scan loads (or None)."""
    if cmd == CMD_TDI:
        if payload != BMC_IDLE_TCKS:
            raise TapProtocolError("BMC idle must be %s, got %s" % (BMC_IDLE_TCKS.hex(), payload.hex()))
        return None
    if cmd != CMD_BMC_SCAN:
        raise TapProtocolError("not a BMC scan command: %#x" % cmd)
    if len(payload) < 4 or payload[0] not in range(CHAIN_DEVICES):
        raise TapProtocolError("BMC scan: bad header %s" % payload.hex())
    dev, flags = payload[0], payload[1]
    if flags == 0x09:
        if len(payload) != 6 or payload[2:4] != b"\0\0" or payload[5] & 0xF0:
            raise TapProtocolError("BMC IR scan shape %s" % payload.hex())
        ir = int.from_bytes(payload[4:6], "little")
        if ir not in IR_ALLOW_BMC_SCAN:
            raise IRNotAllowed("BMC IR scan of %#05x: only BYPASS/IDCODE/USER3/USER4 and the "
                               "SYSMON_DRP values 0x937/0xde4 are allowed" % ir)
        return ir
    if flags not in (0x11, 0x31):
        raise TapProtocolError("BMC scan flags %#x are not a captured read form" % flags)
    if len(payload) != 8 or payload[2:4] != (32).to_bytes(2, "little"):
        raise TapProtocolError("BMC DR scan shape %s" % payload.hex())
    if ir_now.get(dev) not in IR_SYSMON_DRP.values():
        raise TapProtocolError("BMC DR scan on dev %d without a SYSMON_DRP IR loaded" % dev)
    w = int.from_bytes(payload[4:8], "little")
    if flags == 0x31:
        if w:
            raise TapProtocolError("BMC DRP read-back must shift zeros, got %#010x" % w)
        return None
    if (w >> 26) & 0xF != DRP_CMD_READ or w & ~(0x3FF << 16) != DRP_CMD_READ << 26 \
            or (w >> 16) & 0x3FF not in SYSMON_REGS.values():
        raise TapProtocolError("DRP command %#010x refused: only a READ of SYSMON address "
                               "0/1/2/6 with zero data (no DRP write, ever)" % w)
    return None
VU35P_X2_IDCODES = bytes.fromhex("9310b7149310b714")

# The commands start() issues. All five can drive the real TAP by mechanisms this
# shadow does not model (fix round 3, item E), so a call to any of them forces UNKNOWN.
_HANDSHAKE_CMDS = {CMD_HELLO, CMD_SPEED, CMD_MODE, CMD_IDCODES, CMD_IRLEN}

# IEEE 1149.1 TAP controller states (Fig. 6-3). TAP_NEXT[state] = (next_on_tms0, next_on_tms1).
(TEST_LOGIC_RESET, RUN_TEST_IDLE, SELECT_DR, CAPTURE_DR, SHIFT_DR, EXIT1_DR, PAUSE_DR,
 EXIT2_DR, UPDATE_DR, SELECT_IR, CAPTURE_IR, SHIFT_IR, EXIT1_IR, PAUSE_IR, EXIT2_IR,
 UPDATE_IR) = range(16)

TAP_NEXT = {
    TEST_LOGIC_RESET: (RUN_TEST_IDLE, TEST_LOGIC_RESET),
    RUN_TEST_IDLE:    (RUN_TEST_IDLE, SELECT_DR),
    SELECT_DR:        (CAPTURE_DR, SELECT_IR),
    CAPTURE_DR:       (SHIFT_DR, EXIT1_DR),
    SHIFT_DR:         (SHIFT_DR, EXIT1_DR),
    EXIT1_DR:         (PAUSE_DR, UPDATE_DR),
    PAUSE_DR:         (PAUSE_DR, EXIT2_DR),
    EXIT2_DR:         (SHIFT_DR, UPDATE_DR),
    UPDATE_DR:        (RUN_TEST_IDLE, SELECT_DR),
    SELECT_IR:        (CAPTURE_IR, TEST_LOGIC_RESET),
    CAPTURE_IR:       (SHIFT_IR, EXIT1_IR),
    SHIFT_IR:         (SHIFT_IR, EXIT1_IR),
    EXIT1_IR:         (PAUSE_IR, UPDATE_IR),
    PAUSE_IR:         (PAUSE_IR, EXIT2_IR),
    EXIT2_IR:         (SHIFT_IR, UPDATE_IR),
    UPDATE_IR:        (RUN_TEST_IDLE, SELECT_DR),
}

class _UnknownTap(object):
    """A dedicated sentinel, not the integer -1: fix round 3 item F. Compare with
    `is`/`is not`, never `==`; nothing about it is meant to look like a real state."""
    __slots__ = ()
    def __repr__(self):
        return "UNKNOWN"

# The real TAP's position is not known. CoE starts here; every vetted method sets this
# BEFORE transmitting and only clears it once a reply confirms success; `resync()` is
# the only method willing to run from here (or from any other state).
UNKNOWN = _UnknownTap()

class _BmcIdle(object):
    __slots__ = ()
    def __repr__(s):
        return "BMC_IDLE"

# A BMC-side command (a regulator read or a compound SYSMON scan) was the last thing on the
# chain and its reply came back good: the TAP is where the BMC leaves it (Run-Test/Idle on the
# capture's evidence: the bridge follows a DRP command scan with idle TCKs) and a device's IR
# may hold SYSMON_DRP. From here the ONLY legal TMS move is park_after_bmc(): resync() from
# Run-Test/Idle would pass an Update-DR under SYSMON_DRP with ones in the DR (a DRP command
# nobody captured), so it is refused until the park has loaded BYPASS.
BMC_IDLE = _BmcIdle()

# Private tokens, each selecting a fixed list of (content check, required start state,
# end state) steps in _TOKEN_STEPS below. Not reachable from any public signature
# (fix round 3 item D): send() takes no token at all now, and _call_token is the only
# place that consumes one.
_IR_TOKEN = object()
_ALL_ONES_TOKEN = object()
_RESYNC_TOKEN = object()
_TO_DR_TOKEN = object()
_PARK_TOKEN = object()
_EXIT_DR_TOKEN = object()

class IRNotAllowed(Exception):
    pass

class TapProtocolError(Exception):
    """A send/call would violate the shadow TAP state machine, the CoE payload shape,
    or the reply contract. Raised before anything is written to the socket, except
    where noted (a transmit or reply failure forces the shadow to UNKNOWN as part of
    raising)."""
    pass

class CoEError(Exception):
    """A reply failed the protocol's own contract (short header, txn mismatch, a
    status other than STATUS_OK)."""
    pass

def _require_tms_shape(payload):
    """CMD_TMS body: dev=0, flags=0, count, then exactly ceil(count/8) (TDI,TMS) byte
    pairs -- no more, no less -- and the unused padding bits in the last byte, if
    count is not a multiple of 8, must be zero (fix round 3 item F). Returns
    (count, tdi_bits, tms_bits)."""
    if len(payload) < 4:
        raise TapProtocolError("CMD_TMS payload shorter than its 4-byte header")
    dev, flags, n = struct.unpack_from("<BBH", payload, 0)
    if dev != 0 or flags != 0:
        raise TapProtocolError("CMD_TMS requires dev=0, flags=0, got dev=%d flags=%#x"
                                % (dev, flags))
    need = 4 + 2 * ((n + 7) // 8)
    if len(payload) != need:
        raise TapProtocolError("CMD_TMS count=%d needs exactly %d payload bytes, got %d"
                                % (n, need, len(payload)))
    if n % 8:
        pad_mask = (~((1 << (n % 8)) - 1)) & 0xFF
        if payload[-2] & pad_mask or payload[-1] & pad_mask:
            raise TapProtocolError("CMD_TMS has nonzero padding bits beyond its count=%d" % n)
    tdi_bits, tms_bits = [], []
    off = 4
    for k in range(0, n, 8):
        m = min(8, n - k)
        tb, mb = payload[off], payload[off + 1]
        off += 2
        for j in range(m):
            tdi_bits.append((tb >> j) & 1)
            tms_bits.append((mb >> j) & 1)
    return n, tdi_bits, tms_bits

def _require_tdi_shape(payload):
    """CMD_TDI body: dev=0, flags=0x20, nbits, then exactly ceil(nbits/8) TDI bytes --
    no more, no less -- and, same as CMD_TMS, zero padding bits beyond nbits in the
    last byte. flags=0x20 is the ONLY form this client builds or accepts: it holds TMS
    at 0 for the whole shift, so a TDI-only command can never leave Shift-DR -- there
    is no "last bit TMS=1" variant to model. Returns nbits."""
    if len(payload) < 4:
        raise TapProtocolError("CMD_TDI payload shorter than its 4-byte header")
    dev, flags, n = struct.unpack_from("<BBH", payload, 0)
    if dev != 0 or flags != 0x20:
        raise TapProtocolError("CMD_TDI requires dev=0, flags=0x20, got dev=%d flags=%#x"
                                % (dev, flags))
    if n == 0:
        raise TapProtocolError("CMD_TDI with nbits=0 is refused (Task 9 N3)")
    need = 4 + (n + 7) // 8
    if len(payload) != need:
        raise TapProtocolError("CMD_TDI nbits=%d needs exactly %d payload bytes, got %d"
                                % (n, need, len(payload)))
    if n % 8:
        pad_mask = (~((1 << (n % 8)) - 1)) & 0xFF
        if payload[-1] & pad_mask:
            raise TapProtocolError("CMD_TDI has nonzero padding bits beyond its nbits=%d" % n)
    return n

def pair_payload(tdi_bits, tms_bits):
    """0x8000100e body: dev 0, flags 0, count, then (TDI byte, TMS byte) pairs."""
    if len(tdi_bits) != len(tms_bits):
        raise ValueError("tdi_bits and tms_bits must be the same length: %d != %d"
                          % (len(tdi_bits), len(tms_bits)))
    for b in tdi_bits:
        if b not in (0, 1):
            raise ValueError("tdi bit must be 0 or 1, got %r" % (b,))
    for b in tms_bits:
        if b not in (0, 1):
            raise ValueError("tms bit must be 0 or 1, got %r" % (b,))
    n = len(tdi_bits)
    out = bytearray(struct.pack("<BBH", 0, 0, n))
    for k in range(0, n, 8):
        m = min(8, n - k)
        out += bytes([sum(tdi_bits[k + j] << j for j in range(m)),
                      sum(tms_bits[k + j] << j for j in range(m))])
    return bytes(out)

def tms_payload(tms_bits):
    return pair_payload([0] * len(tms_bits), tms_bits)

def ir_scan_payload(ops_tdi_to_tdo):
    """IR bits for a chain listed from TDI to TDO. The TDO-side device's opcode is shifted
    first. TMS rises on the last bit (Shift-IR -> Exit1-IR).

    This is a pure builder: it validates the opcodes and the chain length, and raises
    IRNotAllowed before building anything, but building a valid payload here is NOT
    sufficient to send it -- the only path that ever transmits a CMD_TMS payload is the
    private, state-bound `_call_token`, reached from `CoE.ir_scan` and nowhere else for
    this exact shape."""
    if len(ops_tdi_to_tdo) != CHAIN_DEVICES:
        raise IRNotAllowed("ir_scan needs exactly %d ops (one per chain device), got %d"
                            % (CHAIN_DEVICES, len(ops_tdi_to_tdo)))
    for op in ops_tdi_to_tdo:
        if op not in IR_ALLOW:
            raise IRNotAllowed("IR value %#05x is not BYPASS/IDCODE/USER3/USER4" % op)
    bits = []
    for op in reversed(ops_tdi_to_tdo):
        bits += [(op >> i) & 1 for i in range(IR_LEN)]
    tms = [0] * (len(bits) - 1) + [1]
    return pair_payload(bits, tms)

def dr_payload(nbits, tdi):
    need = (nbits + 7) // 8
    if len(tdi) != need:
        raise ValueError("dr_payload(%d, ...) needs %d bytes of tdi, got %d"
                          % (nbits, need, len(tdi)))
    return struct.pack("<BBH", 0, 0x20, nbits) + tdi

# Fixed payloads for every legal TMS move this client ever makes, each byte-identical
# to what the pre-guard, hand-rolled TMS dance used to send.
_TO_IR = tms_payload([1, 1, 0, 0])              # Run-Test/Idle -> Shift-IR
_EXIT_IR = tms_payload([1, 0])                  # Exit1-IR -> Run-Test/Idle
_TO_DR_PAYLOAD = tms_payload([1, 0, 0])          # Run-Test/Idle -> Shift-DR ("toDR")
_EXIT_DR_PAYLOAD = tms_payload([1, 1, 0])        # Shift-DR -> Run-Test/Idle ("exit")

def _ir_scan_ops_from_bits(tdi_bits):
    """Reverse of ir_scan_payload's own bit-packing. None if the length is wrong for a
    CHAIN_DEVICES-op scan."""
    if len(tdi_bits) != CHAIN_DEVICES * IR_LEN:
        return None
    ops = []
    for d in range(CHAIN_DEVICES):
        v = 0
        for i in range(IR_LEN):
            v |= tdi_bits[d * IR_LEN + i] << i
        ops.append(v)
    ops.reverse()
    return ops

def _is_ir_scan_shift(payload, tdi_bits, tms_bits, n):
    ops = _ir_scan_ops_from_bits(tdi_bits)
    if ops is None:
        return False
    try:
        return payload == ir_scan_payload(ops)
    except IRNotAllowed:
        return False

def _is_all_ones_shift(payload, tdi_bits, tms_bits, n):
    if n < CHAIN_DEVICES * IR_LEN:
        return False
    if any(b != 1 for b in tdi_bits):
        return False
    return tms_bits == [0] * (n - 1) + [1]

def _matches(expected):
    return lambda payload, tdi_bits, tms_bits, n: payload == expected

# Derived by tools/jc/derive_resync.py (exhaustive BFS over all 16 starting states); see
# that file's docstring for the exact safety property. Length 55.
# test_coe.py::test_resync_derivation_matches_the_committed_sequence re-derives and
# compares this exact list, so a hand transcription error cannot drift silently.
_RESYNC_TMS = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
               0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
               0, 0, 1, 1, 0]
_RESYNC_PAYLOAD = pair_payload([1] * len(_RESYNC_TMS), _RESYNC_TMS)

# Every CMD_TMS payload this client will ever transmit, grouped by the private token
# that vouches for it, as (content check, required start state or None, end state).
# `_call_token` is the only consumer: it looks up `token`, finds the step whose check
# matches the given payload, requires the shadow to already be in that step's start
# state (None means any state at all, including UNKNOWN -- only resync's step uses
# this), and on a confirmed-good reply commits the shadow to that step's end state.
_TOKEN_STEPS = {
    _IR_TOKEN: [
        (_matches(_TO_IR), RUN_TEST_IDLE, SHIFT_IR),
        (_is_ir_scan_shift, SHIFT_IR, EXIT1_IR),
        (_matches(_EXIT_IR), EXIT1_IR, RUN_TEST_IDLE),
    ],
    _ALL_ONES_TOKEN: [
        (_matches(_TO_IR), RUN_TEST_IDLE, SHIFT_IR),
        (_is_all_ones_shift, SHIFT_IR, EXIT1_IR),
        (_matches(_EXIT_IR), EXIT1_IR, RUN_TEST_IDLE),
    ],
    _TO_DR_TOKEN: [
        (_matches(_TO_DR_PAYLOAD), RUN_TEST_IDLE, SHIFT_DR),
    ],
    _EXIT_DR_TOKEN: [
        (_matches(_EXIT_DR_PAYLOAD), SHIFT_DR, RUN_TEST_IDLE),
    ],
    _RESYNC_TOKEN: [
        (_matches(_RESYNC_PAYLOAD), None, RUN_TEST_IDLE),
    ],
    # park_after_bmc: ir_scan(BYPASS, BYPASS) whose first move starts from BMC_IDLE
    _PARK_TOKEN: [
        (_matches(_TO_IR), BMC_IDLE, SHIFT_IR),
        (_matches(ir_scan_payload([IR_BYPASS] * CHAIN_DEVICES)), SHIFT_IR, EXIT1_IR),
        (_matches(_EXIT_IR), EXIT1_IR, RUN_TEST_IDLE),
    ],
}

class CoE:
    def __init__(s, ip, port=21363, timeout=10.0, sock=None):
        if sock is None:
            s.s = socket.create_connection((ip, port), timeout=timeout)
            s.s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        else:
            s.s = sock                   # a fake transport (tests): never dials
        s.txn = 1
        s.tap = UNKNOWN                  # the real TAP's position is not known yet
        s.outstanding = []               # CMD_TDI txns sent, replies not yet read (N1)
        s.dead = None                    # reason, once the reply stream is unframed
        s.bmc_ir = {}                    # dev -> IR last loaded by a BMC scan (SYSMON reads)
        s.park_first = False             # start(): park before resync (a SYSMON IR may be loaded)

    def _poison(s, why):
        """The byte stream can no longer be framed: nothing later can be trusted."""
        s.tap = UNKNOWN
        s.outstanding = []
        if not s.dead:
            s.dead = why

    def _require_alive(s):
        if s.dead:
            raise ConnectionError("CoE connection is unusable (%s); open a new one and "
                                  "start() again" % s.dead)

    def _require_no_outstanding(s, what):
        if s.outstanding:
            raise TapProtocolError(
                "%s refused: %d CMD_TDI repl%s still unread (txn %s); drain() first"
                % (what, len(s.outstanding), "y" if len(s.outstanding) == 1 else "ies",
                   ", ".join("%#06x" % t for t in s.outstanding)))

    def _raw_send(s, cmd, payload):
        """The only place that actually writes to the socket. No validation, no shadow
        update of its own beyond the universal rule: if the write itself fails (bytes
        may have partially gone out), the shadow can no longer be trusted, and neither
        can the reply stream (the BMC may or may not answer a half-written command), so
        the connection is poisoned."""
        s._require_alive()
        t = s.txn
        s.txn = s.txn + 1 if s.txn < 0x7FFF else 1
        try:
            s.s.sendall(struct.pack("<HHI", 8 + len(payload), t, cmd) + payload)
        except BaseException:
            s._poison("a write failed part-way")
            raise
        return t

    def send(s, cmd, payload=b""):
        """PUBLIC. Accepts ONLY CMD_TDI -- the bulk, pipelined DR-shift command this
        exists for (coe_stream.py's throughput loop, and the loader's frame writes).
        Every CMD_TDI payload holds TMS at 0 for its entire shift (fix round 3 item A:
        flags=0x20 is the only form `dr_payload`/`_require_tdi_shape` build or accept;
        there is no "last bit TMS=1" variant), so a TDI-only shift cannot leave
        Shift-DR by construction -- there is nothing here to predict and later confirm,
        unlike every CMD_TMS move. Requires the shadow to already be Shift-DR (reached
        via `to_shift_dr()`) and refuses every other command, CMD_TMS included: there
        is no public way to send a CMD_TMS payload at all -- use a vetted method
        (resync, ir_scan, to_shift_dr, exit_dr_to_idle, ir_shift_all_ones)."""
        if cmd != CMD_TDI:
            raise TapProtocolError(
                "send() accepts only CMD_TDI; every CMD_TMS move goes through a vetted "
                "method (resync, ir_scan, to_shift_dr, exit_dr_to_idle, ir_shift_all_ones)")
        _require_tdi_shape(payload)
        if s.tap != SHIFT_DR:
            raise TapProtocolError(
                "CMD_TDI sent while the shadow TAP is %r, not Shift-DR" % (s.tap,))
        t = s._raw_send(cmd, payload)           # tap unchanged: flags=0x20 cannot move it
        s.outstanding.append(t)                 # N1: its reply is now owed
        return t

    def _recv(s, n):
        b = bytearray()
        while len(b) < n:
            # TCP_QUICKACK before every recv (Linux clears it): the BMC answers a CMD_TMS move
            # in two small writes, and the second waits for our ACK of the first. With delayed
            # ACK that is ~40 ms per move and ~207 ms per die switch (5 moves); measured
            # 2026-11-12 on the BC-250, alternating A/B reads 214 -> 7.2 ms.
            if hasattr(socket, "TCP_QUICKACK") and hasattr(s.s, "setsockopt"):
                s.s.setsockopt(socket.IPPROTO_TCP, socket.TCP_QUICKACK, 1)
            c = s.s.recv(n - len(b))
            if not c:
                raise ConnectionError("CoE closed")
            b += c
        return bytes(b)

    def reply(s, expect_txn):
        """Reads one reply and validates it completely: a short header, a txn other
        than `expect_txn`, a status other than STATUS_OK, or any other exception
        (BaseException included -- Ctrl-C must not look like success) all force
        `s.tap = UNKNOWN` and raise. There is no silent return on a mismatch (fix
        round 3 item C).

        N1: while CMD_TDI replies are outstanding, replies arrive in send order, so
        `expect_txn` must be the oldest outstanding txn; anything else is refused
        before reading (forcing UNKNOWN). A reply that is read completely removes the
        oldest outstanding txn whatever it says. A read that fails part-way, or a
        malformed header, poisons the connection (see the module docstring)."""
        s._require_alive()
        if s.outstanding and expect_txn != s.outstanding[0]:
            s.tap = UNKNOWN
            raise TapProtocolError(
                "reply(%#06x) out of order: the oldest unread CMD_TDI reply is txn %#06x"
                % (expect_txn, s.outstanding[0]))
        try:
            hdr = s._recv(8)
            L, t, st = struct.unpack("<HHI", hdr)
            if L < 8:
                raise CoEError("reply length %d is less than the 8-byte header" % L)
            data = s._recv(L - 8)
        except BaseException:
            s._poison("a reply read failed part-way or was malformed")
            raise
        if s.outstanding:
            s.outstanding.pop(0)
        if t != expect_txn:
            s.tap = UNKNOWN
            raise CoEError("txn mismatch: expected %#06x, reply carried %#06x" % (expect_txn, t))
        if st != STATUS_OK:
            s.tap = UNKNOWN
            raise CoEError("status %#010x, expected STATUS_OK %#010x" % (st, STATUS_OK))
        return st, data

    def drain(s):
        """N1/N2: read every outstanding CMD_TDI reply, oldest first. A bad one (txn
        mismatch, non-OK status) forces UNKNOWN exactly as reply() does, and the rest
        are still read, so afterwards no reply is owed and the next vetted move's reply
        is its own. Returns (good, bad): good is [(txn, status, data)], bad is
        [(txn, CoEError)]. Never restores a known state: after any bad reply the
        shadow stays UNKNOWN and only resync() may run (N2: recovery after a pipelined
        failure is drain() then resync()). A framing loss raises ConnectionError (the
        connection is poisoned and nothing further can be read)."""
        s._require_alive()
        good, bad = [], []
        while s.outstanding:
            t = s.outstanding[0]
            try:
                st, data = s.reply(t)
                good.append((t, st, data))
            except CoEError as e:
                if s.dead:
                    raise ConnectionError("CoE reply framing lost during drain(): %s" % e)
                bad.append((t, e))
        return good, bad

    def _call_token(s, cmd, payload, token):
        """The only place a CMD_TMS payload is ever transmitted. Looks up which of
        `token`'s recognized steps `payload` matches (shape first, then content);
        requires the shadow to already be in that step's required start state (or
        tolerates any state, UNKNOWN included, when the step's start is None -- only
        resync's step does this); sets the shadow to UNKNOWN BEFORE transmitting; and,
        inside try/finally so a BaseException leaves UNKNOWN rather than resurrecting a
        stale guess, restores the step's end state only once the reply has confirmed
        success (fix round 3 items B and D)."""
        if cmd != CMD_TMS:
            raise TapProtocolError("_call_token is for CMD_TMS only")
        s._require_alive()
        s._require_no_outstanding("a vetted TMS move")
        n, tdi_bits, tms_bits = _require_tms_shape(payload)
        steps = _TOKEN_STEPS.get(token)
        if steps is None:
            raise TapProtocolError("not a recognized vetted-method token")
        match = None
        for check, start, end in steps:
            if check(payload, tdi_bits, tms_bits, n):
                match = (start, end)
                break
        if match is None:
            raise TapProtocolError("token payload does not match any of its vetted steps")
        start, end = match
        if (s.tap is BMC_IDLE or getattr(s, "bmc_ir", None)) and token is not _PARK_TOKEN:
            raise TapProtocolError("the BMC's own scan ran last (a SYSMON_DRP IR may be loaded): "
                                   "park_after_bmc() before any other TMS move, resync() included")
        if start is not None and s.tap != start:
            raise TapProtocolError(
                "this vetted step requires shadow state %r, shadow is %r" % (start, s.tap))
        s.tap = UNKNOWN
        done = False
        try:
            t = s._raw_send(cmd, payload)
            result = s.reply(t)
            done = True
        finally:
            if done:
                s.tap = end
            # else: already UNKNOWN; nothing to restore
        return result

    def _call_handshake(s, cmd, payload=b""):
        """CMD_HELLO/SPEED/MODE/IDCODES/IRLEN. Forces UNKNOWN unconditionally, before
        transmitting, and never restores anything -- these can drive the real TAP by
        means this shadow does not model (fix round 3 item E), so start()'s closing
        resync() is load-bearing, not a courtesy."""
        s._require_alive()
        s._require_no_outstanding("a handshake call()")
        s.tap = UNKNOWN
        t = s._raw_send(cmd, payload)
        return s.reply(t)

    def call(s, cmd, payload=b""):
        """PUBLIC. Accepts ONLY the handshake commands. CMD_TMS has no public path at
        all (use a vetted method); CMD_TDI uses the public send()/reply() pair instead
        (it is pipelined -- call()'s one-send-one-reply shape does not fit it)."""
        if cmd not in _HANDSHAKE_CMDS:
            raise TapProtocolError(
                "call() accepts only the handshake commands %s; a CMD_TMS move goes "
                "through a vetted method, CMD_TDI through send()/reply()"
                % sorted(hex(c) for c in _HANDSHAKE_CMDS))
        return s._call_handshake(cmd, payload)

    def bmc_read(s, name):
        """One BMC regulator telemetry read (CMD_BMC_I2C), by NAME from BMC_TELEMETRY_READS
        (e.g. "A.vrm_temp"): the payload is that table's exact bytes, so nothing else can be
        sent this way. Returns the raw reply bytes (decode with jc_temps.decode).

        It is not a JTAG command, but the rule for every non-TMS command stands (fix round 3
        item E): the shadow goes UNKNOWN before the bytes go out and stays UNKNOWN, so the
        caller must resync() before the next scan. Refused (nothing sent) with a CMD_TDI
        reply unread, or with the shadow in Shift-DR or Shift-IR: a scan is open and the
        caller must close it first (the bridge polls only from Run-Test/Idle). A reply with
        a bad status or txn raises CoEError (reply()); one of the wrong length raises
        CoEError too, with the stream still framed."""
        if name not in BMC_TELEMETRY_READS:
            raise TapProtocolError("bmc_read: %r is not one of the BMC telemetry reads" % (name,))
        payload, n = BMC_TELEMETRY_READS[name]
        s._require_alive()
        s._require_no_outstanding("a BMC telemetry read")
        if s.tap is not UNKNOWN and s.tap is not BMC_IDLE and s.tap != RUN_TEST_IDLE:
            raise TapProtocolError("bmc_read with the shadow TAP in %r: close the scan "
                                   "(Run-Test/Idle) first" % (s.tap,))
        was = s.tap
        s.tap = UNKNOWN
        t = s._raw_send(CMD_BMC_I2C, payload)
        _, data = s.reply(t)
        if len(data) != n:
            raise CoEError("BMC read %s: %d reply bytes, expected %d" % (name, len(data), n))
        if was is not UNKNOWN:
            s.tap = BMC_IDLE             # a good reply: the BMC finished; the chain is not moved
        return data

    def bmc_setup(s, name):
        """One of the bridge's per-connection setup commands (BMC_SETUP_COMMANDS), by NAME:
        the payload is that table's exact bytes. The same discipline as bmc_read: refused
        (nothing sent) with a CMD_TDI reply unread or a scan open; the shadow is UNKNOWN while
        it is out and BMC_IDLE after a good reply (whether 0x1201/0x1202 touch the chain is not
        known, so the caller parks and resyncs after it as after any BMC command). A reply
        with data, or a bad status, raises CoEError with the stream still framed. Returns
        (status, reply_ms)."""
        if name not in BMC_SETUP_COMMANDS:
            raise TapProtocolError("bmc_setup: %r is not one of the bridge's setup commands" % (name,))
        cmd, payload, n = BMC_SETUP_COMMANDS[name]
        s._require_alive()
        s._require_no_outstanding("a BMC setup command")
        if s.tap is not UNKNOWN and s.tap is not BMC_IDLE and s.tap != RUN_TEST_IDLE:
            raise TapProtocolError("bmc_setup with the shadow TAP in %r: close the scan "
                                   "(Run-Test/Idle) first" % (s.tap,))
        was = s.tap
        s.tap = UNKNOWN
        t0 = time.perf_counter()
        t = s._raw_send(cmd, payload)
        st, data = s.reply(t)
        ms = (time.perf_counter() - t0) * 1e3
        if len(data) != n:
            raise CoEError("BMC setup %s: %d reply bytes, expected %d" % (name, len(data), n))
        if was is not UNKNOWN:
            s.tap = BMC_IDLE
        return st, ms

    def _bmc_scan(s, cmd, payload, n):
        """One BMC compound scan (or its idle), through check_bmc_scan. Requires the shadow
        at Run-Test/Idle or BMC_IDLE and no CMD_TDI reply owed. UNKNOWN while it is out;
        BMC_IDLE once its reply is good."""
        s._require_alive()
        s._require_no_outstanding("a BMC scan")
        if s.tap is not BMC_IDLE and s.tap != RUN_TEST_IDLE:
            raise TapProtocolError("a BMC scan with the shadow TAP in %r: close the scan and "
                                   "be at Run-Test/Idle first" % (s.tap,))
        if not hasattr(s, "bmc_ir"):
            s.bmc_ir = {}
        ir = check_bmc_scan(cmd, payload, s.bmc_ir)
        s.tap = UNKNOWN
        if ir is not None:
            s.bmc_ir[payload[0]] = ir    # before sending: from here the IR may be loaded
        t = s._raw_send(cmd, payload)
        _, data = s.reply(t)
        if len(data) != n:
            raise CoEError("BMC scan %#x %s: %d reply bytes, expected %d"
                           % (cmd, payload.hex(), len(data), n))
        s.tap = BMC_IDLE
        return data

    def sysmon_read(s, dev, slr, reg):
        """One SYSMON register of chain device `dev`, SLR `slr` ("temp", "vccint", "vccaux",
        "vccbram"), by replaying the bridge's captured four-command read (see
        sysmon_read_commands). Returns the 16-bit DRP data; a reply with [31:16] set is a
        CoEError (never seen in the capture). Leaves the shadow BMC_IDLE: park_after_bmc()
        must follow before any TMS move."""
        data = b""
        for cmd, payload, n in sysmon_read_commands(dev, slr, reg):
            data = s._bmc_scan(cmd, payload, n)
        w = int.from_bytes(data, "little")
        if w >> 16:
            raise CoEError("SYSMON read dev %d slr %d %s: %#010x has bits above [15:0]"
                           % (dev, slr, reg, w))
        return w

    def park_after_bmc(s, assume_idle=False):
        """After BMC commands: ir_scan(BYPASS, BYPASS) from BMC_IDLE, so no device is left
        under SYSMON_DRP and the next resync()/ir_scan is the ordinary one. From Run-Test/Idle,
        Test-Logic-Reset, Select-DR/IR or Update-DR/IR this loads BYPASS with no Update-DR
        on the way (tools/jc/test_jc_temps.py checks all 16 starts). `assume_idle`: the
        shadow went UNKNOWN on a BAD but framed reply to a BMC command; the BMC answered, so
        its command ended and the chain is where the BMC leaves it. Refused on a dead
        connection or with replies owed."""
        if assume_idle:
            s._require_alive()
            s._require_no_outstanding("park_after_bmc")
            if s.tap is UNKNOWN:
                s.tap = BMC_IDLE
        if s.tap is RUN_TEST_IDLE and not getattr(s, "bmc_ir", None):
            return                      # nothing to park
        if s.tap is RUN_TEST_IDLE:
            s.tap = BMC_IDLE            # an IR may be loaded; the park is valid from RTI too
        s._call_token(CMD_TMS, _TO_IR, _PARK_TOKEN)
        s._call_token(CMD_TMS, ir_scan_payload([IR_BYPASS] * CHAIN_DEVICES), _PARK_TOKEN)
        s._call_token(CMD_TMS, _EXIT_IR, _PARK_TOKEN)
        s.bmc_ir = {}

    def ir_scan(s, ops):
        """The one vetted way to shift an IR opcode into every device on the chain:
        validates against the allowlist and the chain's device count FIRST (raises
        IRNotAllowed, nothing sent), then drives Run-Test/Idle -> Shift-IR -> (ops) ->
        Run-Test/Idle, each of the three sub-calls bound to its own required start
        state by `_call_token`, byte-identical to the old hand-rolled
        toIR/shift/exitIR sequence."""
        payload = ir_scan_payload(ops)
        s._call_token(CMD_TMS, _TO_IR, _IR_TOKEN)
        s._call_token(CMD_TMS, payload, _IR_TOKEN)
        s._call_token(CMD_TMS, _EXIT_IR, _IR_TOKEN)

    def ir_shift_all_ones(s, n):
        """The raw-throughput measurement tool's own pattern (coe_stream.py): shifting
        n >= the chain's IR length (24 bits: two 12-bit devices) of all-ones loads
        BYPASS into every device regardless of IR length, independent of the allowlist
        (there is no opcode to check -- the bit pattern is fixed and always safe).
        Fewer than 24 bits would not necessarily clear every device's IR, so that is
        refused outright."""
        if n < CHAIN_DEVICES * IR_LEN:
            raise ValueError("ir_shift_all_ones needs at least %d bits (the chain's IR "
                              "length), got %d" % (CHAIN_DEVICES * IR_LEN, n))
        s._call_token(CMD_TMS, _TO_IR, _ALL_ONES_TOKEN)
        s._call_token(CMD_TMS, pair_payload([1] * n, [0] * (n - 1) + [1]), _ALL_ONES_TOKEN)
        s._call_token(CMD_TMS, _EXIT_IR, _ALL_ONES_TOKEN)

    def to_shift_dr(s):
        """Run-Test/Idle -> Shift-DR: the move needed before a run of CMD_TDI shifts.
        Not IR-side, so it needs no opcode validation, only the same state-bound,
        set-UNKNOWN-then-confirm discipline as every other CMD_TMS move."""
        s._call_token(CMD_TMS, _TO_DR_PAYLOAD, _TO_DR_TOKEN)

    def exit_dr_to_idle(s):
        """Shift-DR -> Run-Test/Idle: the move after the last CMD_TDI shift of a run."""
        s._call_token(CMD_TMS, _EXIT_DR_PAYLOAD, _EXIT_DR_TOKEN)

    def resync(s):
        """The one way to bring the shadow (and the real TAP) to a known state from ANY
        starting condition, including a genuinely UNKNOWN shadow and a TAP stranded in
        Shift-IR. Holds TDI=1 throughout and plays the fixed sequence derived by
        tools/jc/derive_resync.py: safe (never reaches Update-IR before at least 24
        fresh ones have been shifted into the IR register) and convergent (ends at
        Run-Test/Idle) from every one of the TAP's 16 possible starting states.

        Not modelled, and not a defect this client can do anything about: from 10 of
        those 16 starting states the sequence passes exactly one Update-DR under
        whatever instruction was active before resync() was called. jc_frame_core never
        acts on Update-DR, so this is harmless to the loader's own correctness -- but it
        means a frame that was only partially shifted in when resync() was called is
        abandoned, not completed. Calling resync() mid-load discards that one frame;
        the resend-from-last-committed-seq design (Task 9) is what recovers it."""
        s._call_token(CMD_TMS, _RESYNC_PAYLOAD, _RESYNC_TOKEN)

    def _flush_stale(s, quiet=0.3, cap=3.0):
        """Discard bytes the BMC still holds from a PREVIOUS connection before this one
        sends anything. MEASURED 2026-10-05: after a sqrl_bridge session was stopped,
        the next connection's HELLO got a reply carrying txn 0x0000 and the load
        aborted on the txn check (the bridge's own log shows the mirror case,
        "Orphaned Transaction 0000"). Reads until `quiet` seconds pass with nothing
        arriving, at most `cap` seconds; no JTAG command has been sent yet and the
        shadow TAP is UNKNOWN, so nothing here can move the TAP. A fake transport
        without settimeout() is skipped."""
        s.flushed = 0
        if not hasattr(s.s, "settimeout"):
            return
        old = s.s.gettimeout() if hasattr(s.s, "gettimeout") else None
        t_end = time.monotonic() + cap
        try:
            s.s.settimeout(quiet)
            while time.monotonic() < t_end:
                try:
                    c = s.s.recv(4096)
                except socket.timeout:
                    break
                if not c:
                    s._poison("the BMC closed the connection before the handshake")
                    raise ConnectionError("CoE closed")
                s.flushed += len(c)
        finally:
            s.s.settimeout(old)

    def start(s, hz=27_000_000):
        s._flush_stale()
        s.call(CMD_HELLO)
        s.call(CMD_SPEED, struct.pack("<II", 0, hz))
        s.call(CMD_MODE, bytes.fromhex("0002"))
        _, ids = s.call(CMD_IDCODES, bytes.fromhex("0000"))
        if ids != VU35P_X2_IDCODES:
            raise RuntimeError("unexpected IDCODEs %s" % ids.hex())
        s.call(CMD_IRLEN, bytes.fromhex("000c0c"))
        s.call(CMD_MODE, bytes.fromhex("0001"))
        if getattr(s, "park_first", False):
            # the previous connection died with a SYSMON_DRP IR possibly loaded: the BMC has
            # since ended its command, so park (no Update-DR from the BMC's idle) first
            s.tap = BMC_IDLE
            s.park_after_bmc()
            s.park_first = False
        s.resync()
        return ids

# Backward-compatible aliases: short names used by the TAP checks above, kept at module
# scope under both spellings so a test can refer to either coe.SHIFT_IR or the full name.
TLR, RTI = TEST_LOGIC_RESET, RUN_TEST_IDLE
