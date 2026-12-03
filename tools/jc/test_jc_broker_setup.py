"""Tests for the broker's opt-in replay of the stock bridge's per-connection BMC setup
(jc_broker.py --telemetry-setup, coe.BMC_SETUP_COMMANDS / coe.CoE.bmc_setup), 2026-12-03.
The broker drives the REAL coe.CoE client over test_jc_broker's modelled chain; its fake BMC
answers the setup commands as the capture shows (STATUS_OK, no data) and, with
board.bmc_needs_setup, refuses regulator reads with status 0x8000000e until those commands
were sent on the same connection (the silicon symptom; a MODEL of the hypothesis, not
evidence for it). NO HARDWARE.

    python3 -m pytest -q tools/jc/test_jc_broker_setup.py
"""
import os, struct, sys
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import pytest
from jc import coe
from jc import jc_broker as B
from jc.test_jc_broker import Board, make, ok, _no_real_sockets  # noqa: F401
from jc.test_coe import FakeTransport, make_coe  # noqa: F401
from jc.test_jc_temps import Logs, tel_broker

PCAP = "/mnt/storage/fk33_builds/jungle_cat/coe.pcap"
# requests 5..10 of the stock bridge's session in coe.pcap (2026-09-27), verbatim; requests
# 13..18 repeat them byte for byte after a second IDCODES/IRLEN. Every reply: STATUS_OK, 0 bytes.
CAPTURED_SETUP = [(0x80001110, "4d0000000000"), (0x80001201, "0001"), (0x80001202, "0000000040420f00"),
                  (0x80001110, "4d1000000000"), (0x80001201, "1001"), (0x80001202, "1000000040420f00")]
NEED_ALL = set(coe.BMC_SETUP_ORDER)


# ---------------------------------------------------------------- the bytes

def test_the_setup_table_is_the_captured_bytes_in_the_captured_order():
    got = [(coe.BMC_SETUP_COMMANDS[n][0], coe.BMC_SETUP_COMMANDS[n][1].hex()) for n in coe.BMC_SETUP_ORDER]
    assert got == CAPTURED_SETUP
    assert coe.BMC_SETUP_ORDER == ["page.A", "1201.A", "1202.A", "page.B", "1201.B", "1202.B"]
    assert all(coe.BMC_SETUP_COMMANDS[n][2] == 0 for n in coe.BMC_SETUP_ORDER)
    # the PAGE write is a write of PAGE (0x00) = 0 and nothing else: nread 0, cmd 0, data 0
    for n in ("page.A", "page.B"):
        p = coe.BMC_SETUP_COMMANDS[n][1]
        assert p[0] == 0x4D and p[2:] == b"\x00\x00\x00\x00"


def _pcap_requests(path):
    """(cmd, payload) of every CoE request in the capture (one TCP stream to port 21363)."""
    f = open(path, "rb").read()
    assert struct.unpack("<I", f[:4])[0] == 0xA1B2C3D4
    lt = struct.unpack("<I", f[20:24])[0]
    off, segs, syn = 24, {}, None
    while off < len(f):
        _, _, il, _ = struct.unpack("<IIII", f[off:off + 16]); off += 16
        p = f[off:off + il]; off += il
        p = p[14:] if lt == 1 else p[16:]
        if p[0] >> 4 != 4 or p[9] != 6:
            continue
        ihl, tl = (p[0] & 15) * 4, struct.unpack(">H", p[2:4])[0]
        t = p[ihl:tl]
        dp, seq = struct.unpack(">H", t[2:4])[0], struct.unpack(">I", t[4:8])[0]
        if dp != 21363:
            continue
        if t[13] & 2:
            syn = seq + 1
        d = t[(t[12] >> 4) * 4:]
        if d:
            segs.setdefault(seq, d)
    buf = bytearray()
    for seq in sorted(segs):
        o = seq - syn
        if o < len(buf):
            d = segs[seq][len(buf) - o:]
        else:
            assert o == len(buf), "gap in the capture"
            d = segs[seq]
        buf += d
    out, o = [], 0
    while o + 8 <= len(buf):
        L_, _, c = struct.unpack("<HHI", buf[o:o + 8])
        out.append((c, bytes(buf[o + 8:o + L_]).hex())); o += L_
    return out


@pytest.mark.skipif(not os.path.isfile(PCAP), reason="the capture is not on this machine")
def test_the_table_matches_the_capture_itself():
    req = _pcap_requests(PCAP)
    assert len(req) == 902
    assert req[5:11] == CAPTURED_SETUP and req[13:19] == CAPTURED_SETUP
    # nothing else in the session is a setup command or a non-read 0x80001110
    setup_cmds = {0x80001201, 0x80001202}
    others = [r for i, r in enumerate(req) if (r[0] in setup_cmds or (r[0] == 0x80001110 and r[1][4:6] == "00"))
              and not (5 <= i < 11 or 13 <= i < 19)]
    assert others == []


def test_parse_setup_specs():
    P = coe.parse_bmc_setup
    assert P("none") == [] and P(None) == [] and P("") == []
    assert P("bridge") == coe.BMC_SETUP_ORDER
    assert P("bridge2") == coe.BMC_SETUP_ORDER * 2
    assert P("page") == ["page.A", "page.B"]
    assert P("1202,page") == ["page.A", "1202.A", "page.B", "1202.B"]          # capture order
    assert P("1201.B") == ["1201.B"]
    assert P("page,1201,1202") == coe.BMC_SETUP_ORDER
    for bad in ("pagex", "1203", "page.C", "bridge,page", "4d0000000000"):
        with pytest.raises(ValueError):
            P(bad)


# ---------------------------------------------------------------- coe.CoE.bmc_setup

def test_bmc_setup_refusals_send_nothing():
    for tap in (coe.SHIFT_DR, coe.SHIFT_IR, coe.EXIT1_DR, coe.TEST_LOGIC_RESET):
        sock = FakeTransport()
        c = make_coe(sock, tap=tap)
        with pytest.raises(coe.TapProtocolError):
            c.bmc_setup("page.A")
        assert sock.sent == []
    sock = FakeTransport()
    c = make_coe(sock)
    for bad in ("4d0000000000", "page.C", "A.vrm_v"):
        with pytest.raises(coe.TapProtocolError):
            c.bmc_setup(bad)
    c.tap = coe.SHIFT_DR
    c.send(coe.CMD_TDI, coe.dr_payload(8, bytes(1)))
    c.tap = coe.RUN_TEST_IDLE                                     # (as if) but a reply is owed
    with pytest.raises(coe.TapProtocolError):
        c.bmc_setup("1201.A")
    assert len(sock.sent) == 1
    # call() still refuses both commands and the tunnel: bmc_setup is their only path
    for cmd, payload in CAPTURED_SETUP:
        with pytest.raises(coe.TapProtocolError):
            make_coe(FakeTransport()).call(cmd, bytes.fromhex(payload))
    # and bmc_read cannot send the PAGE write: it is not a read
    with pytest.raises(coe.TapProtocolError):
        make_coe(FakeTransport()).bmc_read("page.A")


# ---------------------------------------------------------------- the broker

def sample_once(b, clock, die="A"):
    clock.t += 6.0
    return ok(b.handle({"die": die, "op": "rd32", "off": 0xE010}))


def test_without_setup_a_bmc_that_needs_it_refuses_every_read():
    """The control (and the silicon symptom, as modelled): no setup, every sample refused with
    status 0x8000000e at its first read, sampling disabled after three; requests unaffected."""
    b, board, clock, log = tel_broker()
    board.bmc_needs_setup = set(NEED_ALL)
    board.ctl[0].regs[0xE010] = 0x55
    for _ in range(4):
        assert sample_once(b, clock)["val"] == 0x55
    r = b.telemetry(since=0)
    assert r["ok_count"] == 0 and r["enabled"] is False
    assert all("status 0x8000000e" in s["err"] for s in r["samples"])
    assert board.setup_cmds == [] and board.violations() == []


def test_bridge_setup_goes_once_per_connection_before_the_first_read():
    b, board, clock, log = tel_broker(telemetry_setup=coe.parse_bmc_setup("bridge"))
    board.bmc_needs_setup = set(NEED_ALL)
    board.ctl[0].regs[0xE010] = 0x55
    for _ in range(3):
        assert sample_once(b, clock)["val"] == 0x55
    r = b.telemetry(since=0)
    assert r["ok_count"] == 3 and r["missing_count"] == 0
    assert [n for _, n, _ in board.setup_cmds] == coe.BMC_SETUP_ORDER
    assert all(c == 1 and st == coe.RUN_TEST_IDLE for c, _, st in board.setup_cmds)
    assert r["samples"][0]["setup"] == coe.BMC_SETUP_ORDER and "setup" not in r["samples"][1]
    lines = [x.strip() for x in log if x.startswith("JCBROKER_TELEM_SETUP")]
    assert len(lines) == 7 and lines[-1] == "JCBROKER_TELEM_SETUP_DONE conn=1 n=6"
    assert lines[1].startswith("JCBROKER_TELEM_SETUP conn=1 name=1201.A cmd=0x80001201 req=0001 status=0x8000000a ms=")
    # the setup went before the connection's first regulator read
    assert board.bmc_cmds[0][0] == 1
    assert board.violations() == []
    # a reconnect (proactive, past --reconnect-secs) sends it again, once
    clock.t += 300
    sample_once(b, clock)
    sample_once(b, clock)
    assert b.connections == 2
    assert [(c, n) for c, n, _ in board.setup_cmds][6:] == [(2, n) for n in coe.BMC_SETUP_ORDER]
    assert b.telemetry(since=0)["missing_count"] == 0
    assert b.status()["telemetry"]["setup"] == coe.BMC_SETUP_ORDER


def test_a_subset_is_sent_alone_in_capture_order_and_a_wrong_subset_still_fails():
    b, board, clock, log = tel_broker(telemetry_setup=coe.parse_bmc_setup("1202,1201"))
    board.bmc_needs_setup = {"page.A"}
    sample_once(b, clock)
    assert [n for _, n, _ in board.setup_cmds] == ["1201.A", "1202.A", "1201.B", "1202.B"]
    s0 = b.telemetry(since=0)["samples"][0]
    assert s0["ok"] is False and "0x8000000e" in s0["err"]
    # the right one alone makes the reads good (in the model): a bisection can tell them apart
    b, board, clock, log = tel_broker(telemetry_setup=coe.parse_bmc_setup("page.A"))
    board.bmc_needs_setup = {"page.A"}
    sample_once(b, clock)
    assert [n for _, n, _ in board.setup_cmds] == ["page.A"]
    assert b.telemetry(since=0)["samples"][0]["ok"] is True
    assert board.violations() == []


def test_a_refused_setup_command_fails_the_sample_once_and_requests_go_on():
    b, board, clock, log = tel_broker(telemetry_setup=coe.parse_bmc_setup("bridge"))
    board.setup_bad = {"1201.A"}
    board.ctl[1].regs[0xE010] = 9
    assert sample_once(b, clock, "B")["val"] == 9
    assert [n for _, n, _ in board.setup_cmds] == ["page.A", "1201.A"]      # stopped at the refusal
    assert any(x.startswith("JCBROKER_TELEM_SETUP conn=1 name=1201.A cmd=0x80001201 req=0001 FAIL ")
               for x in log), log
    assert not any(x.startswith("JCBROKER_TELEM_SETUP_DONE") for x in log)
    assert sample_once(b, clock, "B")["val"] == 9
    assert len(board.setup_cmds) == 2                    # not resent on the same connection
    smp = b.telemetry(since=0)["samples"]
    assert [x["ok"] for x in smp] == [False, True]
    assert board.violations() == [] and b.halted is None


def test_requests_are_byte_identical_with_the_setup():
    def round_trip(b):
        out = []
        for i in range(6):
            d = "AB"[i % 2]
            ok(b.handle({"die": d, "op": "wr32", "off": 0xE010 + 4 * i, "val": 0x1000 + i}))
            out.append(ok(b.handle({"die": d, "op": "rd32", "off": 0xE010 + 4 * i}))["val"])
        out.append(ok(b.handle({"die": "A", "op": "rdn", "off": 0xE010, "fix": False, "n": 5}))["vals"])
        return out
    ref, ref_board, _ = make()
    want = round_trip(ref)
    b, board, clock, _ = tel_broker(telemetry_setup=coe.parse_bmc_setup("bridge2"))
    real = b.handle
    def handle(req):
        clock.t += 6.0
        return real(req)
    b.handle = handle
    assert round_trip(b) == want
    assert len(board.setup_cmds) == 12 and board.violations() == []
    assert all(v in coe.IR_ALLOW_BMC_SCAN for k in board.socks for u in k.ir_updates for v in u)


def test_no_regulators_sends_no_regulator_read():
    b, board, clock, _ = tel_broker(telemetry_setup=["1202.B"], telemetry_regulators=False)
    sample_once(b, clock)
    s0 = b.telemetry(since=0)["samples"][0]
    assert s0["ok"] and board.bmc_cmds == [] and len(board.scan_cmds) == 64
    assert all(v is None for sl in s0["slots"].values() for v in sl.values())
    assert s0["dies"]["A"]["slr0_temp"] is not None
    b, board, clock, _ = tel_broker(telemetry_regulators=False, telemetry_sysmon=False)
    sample_once(b, clock)
    assert board.bmc_cmds == [] and board.scan_cmds == [] and board.violations() == []


def test_mutant_setup_every_sample_is_caught(monkeypatch):
    """Teeth for once-per-connection: with the connection's flag never set, the second sample
    resends the setup, which the count in the test above refuses."""
    monkeypatch.setattr(B._Conn, "setup_sent", property(lambda s: False, lambda s, v: None), raising=False)
    b, board, clock, log = tel_broker(telemetry_setup=coe.parse_bmc_setup("bridge"))
    sample_once(b, clock); sample_once(b, clock)
    assert len(board.setup_cmds) == 12                  # the real broker sends 6


def test_mutant_setup_before_closing_the_scan_is_a_violation(monkeypatch):
    """Teeth for the chain discipline: the fake BMC flags a setup command that goes out with
    a USER3 scan still open. The guard refuses it first (bmc_setup's shadow check), so the
    mutant here bypasses the guard as well."""
    b, board, clock, log = tel_broker(telemetry_setup=["page.A"])
    ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))     # sample 0, then the scan is open
    c = b.conn
    assert c.open is not None
    monkeypatch.setattr(coe.CoE, "_require_no_outstanding", lambda s, w: None)
    tap = c.client.tap
    c.client.tap = coe.RUN_TEST_IDLE                              # lie past the guard
    c.client.bmc_setup("page.A")
    c.client.tap = tap
    assert any("BMC setup page.A with the real TAP in state" in v for v in board.violations())


def test_cli_refusals(tmp_path):
    base = ["serve", "--bmc", "192.0.2.1", "--chain", "AB", "--dies", str(tmp_path / "d.json"),
            "--sock", str(tmp_path / "s.sock")]
    for extra, msg in ((["--telemetry-setup", "nope"], "is not none, bridge"),
                       (["--telemetry-setup", "bridge", "--telemetry-secs", "0"], "needs --telemetry-secs > 0")):
        with pytest.raises(SystemExit) as e:
            B.main(base + extra)
        assert e.value.code == 2
