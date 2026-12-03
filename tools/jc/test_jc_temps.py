"""Tests for the broker's BMC telemetry (coe.CoE.bmc_read, jc_broker.Broker telemetry) and
tools/jc/jc_temps.py. No real socket to a board: the broker drives the REAL coe.CoE client
over test_jc_broker's modelled chain (CtlChainSock), whose fake BMC answers CMD_BMC_I2C
from the stock bridge's captured values and flags any read outside Run-Test/Idle or off
the ten-read table as a violation."""
import json, os, socket, struct, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import pytest
from jc import coe, jc_ctl as C
from jc import coe_load as L
from jc import jc_broker as B
from jc import jc_temps as T
from jc.test_jc_broker import Board, make, ok, DNA_A, DNA_B, _no_real_sockets  # noqa: F401
from jc.test_coe import FakeTransport, make_coe

# the ten 0x80001110 request payloads the stock bridge sent, verbatim from
# /mnt/storage/fk33_builds/jungle_cat/coe.pcap (2026-09-27), in its order
CAPTURED_READS = ["4d0001008d", "4d0002008b", "4d0002008c", "4f0002008b", "4f0002008c",
                  "4d1001008d", "4d1002008b", "4d1002008c", "4f1002008b", "4f1002008c"]


class Logs(list):
    def write(s, x):
        s.append(x)
    def flush(s):
        pass


def tel_broker(secs=5.0, board=None, **kw):
    log = Logs()
    b, board, clock = make(board, telemetry_secs=secs, log=log, **kw)
    return b, board, clock, log


# ---------------------------------------------------------------- decoding

def test_decode_matches_the_bridges_own_printout():
    # tools/jc/fixtures/bridge_scan_2fpga.txt prints VRM 0.848 V, HBMVRM 1.234 V, VRM 1.50 A,
    # HBMVRM 0.75 A / 0.88 A, VRM 48 C; the capture's raw words decode to those
    assert round(T.decode("vrm_v", bytes.fromhex("d900")), 3) == 0.848
    assert round(T.decode("hbm_v", bytes.fromhex("3c01")), 3) == 1.234
    assert T.decode("vrm_a", bytes.fromhex("06f0")) == 1.5
    assert T.decode("hbm_a", bytes.fromhex("06e8")) == 0.75
    assert round(T.decode("hbm_a", bytes.fromhex("07e8")), 2) == 0.88
    assert T.decode("vrm_temp", bytes([48])) == 48.0
    assert T.decode("vrm_temp", bytes([0xF6])) == -10.0          # signed, not 246
    assert T.linear11(0x0803) == 6.0                              # positive exponent
    assert T.linear11(0xF7FF) == -0.25                            # negative mantissa
    with pytest.raises(ValueError):
        T.decode("vrm_v", b"\x01")
    with pytest.raises(ValueError):
        T.decode("vrm_temp", b"")


# ---------------------------------------------------------------- coe.bmc_read

def test_the_read_table_is_exactly_the_bridges_ten_reads():
    assert sorted(v[0].hex() for v in coe.BMC_TELEMETRY_READS.values()) == sorted(CAPTURED_READS)
    # and nothing in the table writes: every request asks for 1 or 2 bytes and carries one
    # command byte, a PMBus READ_* (0x8b..0x8d)
    for p, n in coe.BMC_TELEMETRY_READS.values():
        assert len(p) == 5 and p[2] == n in (1, 2) and p[3] == 0 and p[4] in (0x8B, 0x8C, 0x8D)


def test_bmc_read_sends_the_table_bytes_and_goes_unknown():
    sock = FakeTransport(cmd_data={coe.CMD_BMC_I2C: bytes.fromhex("d900")})
    c = make_coe(sock)
    assert c.bmc_read("A.vrm_v") == bytes.fromhex("d900")
    L_, t, cmd = struct.unpack_from("<HHI", sock.sent[-1])
    assert cmd == coe.CMD_BMC_I2C and sock.sent[-1][8:].hex() == "4d0002008b"
    assert c.tap is coe.BMC_IDLE                                  # park before any TMS move
    with pytest.raises(coe.TapProtocolError):
        c.resync()


def test_bmc_read_refusals_send_nothing():
    for tap in (coe.SHIFT_DR, coe.SHIFT_IR, coe.EXIT1_DR, coe.TEST_LOGIC_RESET):
        sock = FakeTransport()
        c = make_coe(sock, tap=tap)
        with pytest.raises(coe.TapProtocolError):
            c.bmc_read("A.vrm_v")
        assert sock.sent == []
    sock = FakeTransport()
    c = make_coe(sock)
    with pytest.raises(coe.TapProtocolError):
        c.bmc_read("A.vrm_page_write")                            # not a name in the table
    c.tap = coe.SHIFT_DR
    c.send(coe.CMD_TDI, coe.dr_payload(8, bytes(1)))
    c.tap = coe.RUN_TEST_IDLE                                     # (as if) but a reply is owed
    with pytest.raises(coe.TapProtocolError):
        c.bmc_read("A.vrm_v")
    assert len(sock.sent) == 1
    # call() still refuses the tunnel: bmc_read is its only path
    c2 = make_coe(FakeTransport())
    with pytest.raises(coe.TapProtocolError):
        c2.call(coe.CMD_BMC_I2C, bytes.fromhex("4d0002008b"))


def test_bmc_read_wrong_length_and_bad_status_raise_coeerror_framed():
    c = make_coe(FakeTransport(cmd_data={coe.CMD_BMC_I2C: b"\x01"}))
    with pytest.raises(coe.CoEError):
        c.bmc_read("A.vrm_v")                                     # 1 byte for a 2-byte read
    assert c.dead is None and c.tap is coe.UNKNOWN
    c = make_coe(FakeTransport(status={0: 0xDEAD0000}))
    with pytest.raises(coe.CoEError):
        c.bmc_read("A.vrm_temp")
    assert c.dead is None and c.tap is coe.UNKNOWN


# ---------------------------------------------------------------- the broker's sampler

def regs_round_trip(b):
    ok(b.handle({"die": "A", "op": "wr32", "off": 0xE010, "val": 0xDEADBEEF}))
    ok(b.handle({"die": "B", "op": "wr32", "off": 0xE010, "val": 7}))
    vals = [(0x9E3779B9 * i) & 0xFFFFFFFF for i in range(700)]
    ok(b.handle({"die": "A", "op": "wrn", "off": 0x1000, "fix": False, "vals": vals}))
    got = [ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))["val"],
           ok(b.handle({"die": "B", "op": "rd32", "off": 0xE010}))["val"],
           ok(b.handle({"die": "A", "op": "rdn", "off": 0x1000, "fix": False, "n": 700}))["vals"],
           ok(b.handle({"die": "B", "op": "memrd", "addr": 0x40, "n": 96}))["hex"]]
    return got


def test_sampling_reads_the_values_and_leaves_every_request_result_unchanged():
    ref_b, ref_board, _ = make(allow_image_read=True)
    ref = regs_round_trip(ref_b)
    b, board, clock, log = tel_broker(allow_image_read=True)

    real_handle = b.handle
    def handle(req):                       # 6 s between requests: a sample before each op
        clock.t += 6.0
        return real_handle(req)
    b.handle = handle
    got = regs_round_trip(b)
    assert got == ref
    assert board.violations() == [] and ref_board.violations() == []
    assert all(v in coe.IR_ALLOW_BMC_SCAN for k in board.socks for u in k.ir_updates for v in u)
    r = b.telemetry(since=0)
    assert r["ok_count"] == 7 and r["missing_count"] == 0 and len(r["samples"]) == 7
    s0 = r["samples"][0]
    assert s0["ok"] and s0["err"] is None
    assert s0["slots"]["A"] == {"vrm_temp": 58.0, "vrm_v": 0.84765625, "vrm_a": 2.25,
                                "hbm_v": 1.23046875, "hbm_a": 0.0}
    assert s0["slots"]["B"] == {"vrm_temp": 64.0, "vrm_v": 0.84765625, "vrm_a": 3.5,
                                "hbm_v": 1.234375, "hbm_a": 0.75}
    # die A is chain device 0: IR 0xde4 is SLR0, 0x937 SLR1 (the capture's first codes)
    a = s0["dies"]["A"]
    assert round(a["slr0_temp"], 3) == 59.579 and round(a["slr1_temp"], 3) == 59.276
    assert round(a["slr0_vccint"], 3) == 0.855 and round(a["slr0_vccaux"], 3) == 1.791
    assert round(a["slr1_vccbram"], 3) == 0.860
    assert round(s0["dies"]["B"]["slr0_temp"], 3) == 66.449 and round(s0["dies"]["B"]["slr1_temp"], 3) == 66.581
    # 16 SYSMON register reads (4 commands each) per sample, every one from Run-Test/Idle
    assert len(board.scan_cmds) == 7 * 64
    # every read went out from Run-Test/Idle, ten per sample
    assert len(board.bmc_cmds) == 70 and all(st == coe.RUN_TEST_IDLE for _, _, st in board.bmc_cmds)
    assert b.status()["dies"]["A"]["window_state"] == "ok"
    assert b.status()["dies"]["B"]["window_state"] == "ok"
    assert not any("TELEM_FAIL" in x for x in log)


def test_samples_are_rate_limited_to_the_interval():
    b, board, clock, _ = tel_broker(secs=5.0)
    for i in range(20):                    # 20 requests over 9.5 s of clock
        ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))
        clock.t += 0.5
    assert b.telemetry()["ok_count"] == 2          # at t=0 and t=5.0
    assert len(board.bmc_cmds) == 20


def test_telemetry_off_sends_nothing():
    b, board, clock, _ = tel_broker(secs=0)
    for i in range(5):
        clock.t += 100
        ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))
    r = ok(b.handle({"op": "telemetry", "since": 0, "now": True}))
    assert board.bmc_cmds == [] and r["samples"] == [] and r["enabled"] is False


def test_a_refused_read_is_missing_never_zero_and_the_request_still_runs(tmp_path):
    csv = str(tmp_path / "tel.csv")
    b, board, clock, log = tel_broker(telemetry_csv=csv)
    board.ctl[0].regs[0xE010] = 0x1234
    board.bmc_bad_status = 1               # the first read of the first sample is refused
    assert ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))["val"] == 0x1234
    r = b.telemetry(since=0)
    s0 = r["samples"][0]
    assert s0["ok"] is False and "CoEError" in s0["err"]
    assert all(v is None for sl in s0["slots"].values() for v in sl.values())
    assert any(x.startswith("JCBROKER_TELEM_FAIL seq 0 ") for x in log)
    rows = open(csv).read().splitlines()
    assert rows[0] == ",".join(T.CSV_HEADER)
    a_row = rows[1].split(",")
    assert a_row[3] == "0" and a_row[4] == "A" and a_row[5:10] == ["", "", "", "", ""]
    # the next sample is good again
    clock.t += 5
    assert ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))["val"] == 0x1234
    assert b.telemetry(since=1)["samples"][0]["ok"] is True
    assert board.violations() == []


def test_a_short_reply_is_missing():
    b, board, clock, _ = tel_broker()
    board.bmc_short = 1
    ok(b.handle({"die": "B", "op": "rd32", "off": 0xE010}))
    s0 = b.telemetry(since=0)["samples"][0]
    assert s0["ok"] is False and ("expected 2" in s0["err"] or "expected 1" in s0["err"])
    assert board.violations() == []


def test_a_link_drop_in_a_sample_reconnects_on_the_next_request():
    b, board, clock, log = tel_broker()
    board.ctl[1].regs[0xE010] = 99
    ok(b.handle({"die": "B", "op": "rd32", "off": 0xE010}))
    assert b.connections == 1
    clock.t += 5
    board.bmc_drop = 1
    assert ok(b.handle({"die": "B", "op": "rd32", "off": 0xE010}))["val"] == 99
    assert b.connections == 2 and b.reconnects == 1
    smp = b.telemetry(since=0)["samples"]
    assert [x["ok"] for x in smp] == [True, False]
    assert board.violations() == []
    assert b.status()["dies"]["B"]["window_state"] == "ok"


def test_three_failures_in_a_row_disable_sampling_and_requests_go_on():
    b, board, clock, log = tel_broker()
    board.bmc_bad_status = 10 ** 6
    for i in range(6):
        ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))
        clock.t += 5
    r = b.telemetry(since=0)
    assert r["missing_count"] == 3 and r["ok_count"] == 0 and r["enabled"] is False
    assert "3 failed samples in a row" in r["disabled"]
    assert any(x.startswith("JCBROKER_TELEM_DISABLED ") for x in log)
    assert len(board.bmc_cmds) == 3          # each failed sample stopped at its first read
    assert b.halted is None


def test_a_guard_refusal_in_a_sample_halts_the_broker(monkeypatch):
    b, board, clock, log = tel_broker()
    monkeypatch.setitem(coe.BMC_TELEMETRY_READS, "A.vrm_temp", (bytes.fromhex("4d00000000"), 1))
    real = coe.CoE.bmc_read
    def strict(c, name):                    # a guard refusal raised from inside the client
        raise coe.TapProtocolError("injected refusal")
    monkeypatch.setattr(coe.CoE, "bmc_read", strict)
    r = b.handle({"die": "A", "op": "rd32", "off": 0xE010})
    assert r["ok"] is False and "Halted" in r["err"]
    assert b.halted and "injected refusal" in b.halted
    assert b.telemetry(since=0)["samples"][0]["ok"] is False


def test_telemetry_op_next_since_now_and_dropped(monkeypatch):
    monkeypatch.setattr(B, "TELEM_KEEP", 4)
    b, board, clock, _ = tel_broker()
    r = ok(b.handle({"op": "telemetry"}))
    assert r["next"] == 0 and "samples" not in r and board.bmc_cmds == []   # no board traffic
    r = ok(b.handle({"op": "telemetry", "now": True}))
    assert r["next"] == 0 and len(board.bmc_cmds) == 10                    # the now sample is seq 0
    r = ok(b.handle({"op": "telemetry", "since": 0, "now": True}))
    assert r["next"] == 1 and [x["seq"] for x in r["samples"]] == [0, 1]
    for _ in range(4):
        ok(b.handle({"op": "telemetry", "now": True}))
    r = ok(b.handle({"op": "telemetry", "since": 1}))
    assert r["dropped"] is True and r["oldest"] == 2 and [x["seq"] for x in r["samples"]] == [2, 3, 4, 5]
    for bad in ({"op": "telemetry", "since": -1}, {"op": "telemetry", "since": "0"},
                {"op": "telemetry", "now": 1}):
        assert b.handle(bad)["ok"] is False


def test_the_idle_serve_loop_samples(tmp_path):
    b, board, clock, _ = tel_broker(secs=5.0)
    path = str(tmp_path / "b.sock")
    lst = B.listen(path)
    n = [0]
    def stop():
        n[0] += 1
        clock.t += 3.0                       # 3 s of fake clock per idle loop
        return n[0] > 8
    B.Server(b).serve(lst, stop=stop, timeout=0.01)
    lst.close()
    assert b.telemetry()["ok_count"] >= 3 and board.violations() == []


# ---------------------------------------------------------------- mutants (attribution)

def test_mutant_no_scan_close_is_refused_by_the_guard(monkeypatch):
    """Teeth: the sampler's scan close is what keeps the reads out of Shift-DR. A sampler
    that skips it is refused by coe.bmc_read's own guard (and halts the broker): the fake
    BMC never sees a read in Shift-DR."""
    b, board, clock, _ = tel_broker()
    ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))      # scan open after this
    clock.t += 5
    real = B.Broker._tel_read
    def no_close(s, rec):
        c = s.conn
        for sl in coe.BMC_SLOT_BUS:
            for f in T.FIELDS:
                rec["slots"][sl][f] = T.decode(f, c.client.bmc_read("%s.%s" % (sl, f)))
        c.client.resync()
    monkeypatch.setattr(B.Broker, "_tel_read", no_close)
    r = b.handle({"die": "A", "op": "rd32", "off": 0xE010})
    assert r["ok"] is False and b.halted and "TapProtocolError" in b.halted
    assert all(st == coe.RUN_TEST_IDLE for _, _, st in board.bmc_cmds)


def test_mutant_no_park_is_refused_and_the_chain_shows_why(monkeypatch):
    """Teeth: a sampler that resyncs straight after the SYSMON reads (no park) is refused by
    the client guard (the broker halts, the chain sees nothing). Attribution: with that guard
    removed too, the modelled chain records the Update-DR under SYSMON_DRP the guard exists
    to prevent."""
    for guard in (True, False):
        b, board, clock, _ = tel_broker()
        ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))
        clock.t += 5
        with monkeypatch.context() as m:
            m.setattr(coe.CoE, "park_after_bmc", lambda c, assume_idle=False: None)
            if not guard:
                real = coe.CoE._call_token
                def unguarded(c, cmd, payload, token):
                    saved, c.tap, c.bmc_ir = c.bmc_ir, (coe.RUN_TEST_IDLE if c.tap is coe.BMC_IDLE else c.tap), {}
                    return real(c, cmd, payload, token)
                m.setattr(coe.CoE, "_call_token", unguarded)
            b.handle({"die": "A", "op": "rd32", "off": 0xE010})
        if guard:
            assert b.halted and "park_after_bmc() before any other TMS move" in b.halted
            assert board.violations() == []
        else:
            assert any("Update-DR with SYSMON_DRP loaded" in v for v in board.violations())


def test_mutant_zero_for_missing_is_caught_by_the_summary():
    """Teeth for "missing is never zero": a sample with ok=false must not lower vrm_max or
    count as a sample, and a zero written in place of a missing value would show."""
    good = {"seq": 0, "t": 1.0, "ok": True, "slots": {"A": dict(vrm_temp=50.0, vrm_v=0.85,
            vrm_a=9.0, hbm_v=1.2, hbm_a=1.0)}}
    bad = {"seq": 1, "t": 6.0, "ok": False, "err": "x", "slots": {"A": dict.fromkeys(T.FIELDS)}}
    line = T.summary("CTXTEST", "r", "A", [good, bad])
    assert "vrm_max=50 " in line and "vccint_min=0.850 " in line
    assert "samples=1 missing=1" in line
    zero = {"seq": 1, "t": 6.0, "ok": True, "slots": {"A": dict.fromkeys(T.FIELDS, 0.0)}}
    assert "vccint_min=0.000" in T.summary("CTXTEST", "r", "A", [good, zero])


# ---------------------------------------------------------------- jc_temps against a served broker

class Served:
    """The real broker's Server on a Unix socket in tmp_path, in a thread."""
    def __init__(s, tmp_path, b):
        s.path = str(tmp_path / "broker.sock")
        s.lst = B.listen(s.path)
        s.done = False
        s.th = threading.Thread(target=B.Server(b).serve, args=(s.lst,),
                                kwargs=dict(stop=lambda: s.done, timeout=0.02), daemon=True)
        s.th.start()
    def close(s):
        s.done = True
        s.th.join(5)
        s.lst.close()


def test_mark_collect_over_the_socket(tmp_path, capsys):
    b, board, clock, _ = tel_broker(secs=5.0)
    srv = Served(tmp_path, b)
    try:
        k = T.mark(srv.path)
        assert k == 0
        # "the run": requests by another client, 12 s of clock
        for i in range(4):
            clock.t += 3.0
            assert T.request(srv.path, {"die": "A", "op": "rd32", "off": 0xE010})["ok"]
        csv = str(tmp_path / "run.csv")
        lines = T.main(["collect", "--sock", srv.path, "--since", str(k), "--csv", csv,
                        "--run", "input_r1", "--prefix", "CTXTEST"]) or capsys.readouterr().out
    finally:
        srv.close()
    out = capsys.readouterr().out if isinstance(lines, int) else lines
    la = [l for l in out.splitlines() if l.startswith("CTXTEST_TEMP run=input_r1 die=A ")]
    lb = [l for l in out.splitlines() if l.startswith("CTXTEST_TEMP run=input_r1 die=B ")]
    assert len(la) == 1 and len(lb) == 1, out
    assert "vrm_max=58 " in la[0] and "vrm_a_max=2.25 " in la[0]
    assert "max_slr0=59.6 max_slr1=59.3 slr_from=run(4) " in la[0] and "sysmon_vccint_min=0.855 " in la[0]
    assert "vrm_max=64 " in lb[0] and "hbm_a_max=0.75 " in lb[0]
    # mark's now sample (0), the samples due at t=+6 and +12 (two between requests), collect's now
    assert "samples=4 missing=0" in la[0]
    rows = open(csv).read().splitlines()
    assert len(rows) == 1 + 2 * 4


def test_collect_against_a_broker_without_the_op_prints_unavailable_not_zero(tmp_path, capsys):
    path = str(tmp_path / "old.sock")
    lst = socket.socket(socket.AF_UNIX)
    lst.bind(path)
    lst.listen(4)
    def serve():                             # jc_sim_broker's reply to an unknown op
        for _ in range(2):
            c, _ = lst.accept()
            c.recv(4096)
            c.sendall(b'{"ok":false,"err":"ValueError: unknown op"}\n')
            c.close()
    th = threading.Thread(target=serve, daemon=True)
    th.start()
    T.main(["mark", "--sock", path])
    out = capsys.readouterr().out
    assert out.startswith("JCTEMP_MARK none err=RuntimeError:_ValueError:_unknown_op")
    T.main(["collect", "--sock", path, "--since", "3", "--run", "r1", "--die", "A",
            "--prefix", "CTXTEST", "--csv", str(tmp_path / "r1.csv")])
    out = capsys.readouterr().out
    th.join(5)
    lst.close()
    assert out.startswith("CTXTEST_TEMP run=r1 die=A max_slr0=na max_slr1=na slr_from=na "
                          "vrm_max=na vrm_a_max=na vccint_min=na sysmon_vccint_min=na hbm_a_max=na samples=0 "
                          "missing=0 span_s=na telemetry=unavailable(RuntimeError:")
    assert open(str(tmp_path / "r1.csv")).read().splitlines() == [",".join(T.CSV_HEADER)]


def test_collect_with_no_mark(tmp_path, capsys):
    T.main(["collect", "--sock", "/nonexistent/x.sock", "--since", "none", "--run", "r",
            "--die", "B", "--prefix", "P"])
    out = capsys.readouterr().out
    assert out.startswith("P_TEMP run=r die=B ") and "telemetry=unavailable(no_mark_before_the_run)" in out


def test_scan_lines_give_the_pre_slr_temps_and_the_post_line(tmp_path, capsys):
    prep = tmp_path / "input_r1.prep"
    prep.write_text("noise\nJCTEL_DIE ts=2026-12-03T10:00:00-05:00 die=A slr0_temp=55.1 slr1_temp=54.2 slr0_vccint=0.85\n"
                    "JCTEL_DIE ts=2026-12-03T10:00:00-05:00 die=B slr0_temp=61.0 slr1_temp=bad\n"
                    "  JCTEL_DIE junk\n")
    nxt = tmp_path / "input_r2.prep"
    nxt.write_text("JCTEL_DIE ts=2026-12-03T10:05:00-05:00 die=A slr0_temp=70.5 slr1_temp=69.0\n")
    import datetime
    start = datetime.datetime.fromisoformat("2026-12-03T10:00:30-05:00").timestamp()
    scans = T.parse_scans([str(prep), str(nxt), str(tmp_path / "missing.prep")])
    la = T.summary("CTXTEST", "input_r1", "A", [], scans, start)
    assert "max_slr0=55.1 max_slr1=54.2 slr_from=pre(-30s)" in la
    lb = T.summary("CTXTEST", "input_r1", "B", [], scans, start)
    assert "max_slr0=61.0 max_slr1=na " in lb
    end = datetime.datetime.fromisoformat("2026-12-03T10:04:50-05:00").timestamp()
    T.main(["post", "--run", "input_r1", "--end-epoch", str(end), "--prefix", "CTXTEST",
            "--scan", str(prep), "--scan", str(nxt)])
    out = capsys.readouterr().out.splitlines()
    assert out == ["CTXTEST_TEMP_POST run=input_r1 die=A slr0=70.5 slr1=69.0 delay_s=10",
                   "CTXTEST_TEMP_POST run=input_r1 die=B slr0=na slr1=na delay_s=na"]


def test_wrap_returns_the_commands_status(tmp_path, capsys):
    b, board, clock, _ = tel_broker(secs=5.0)
    srv = Served(tmp_path, b)
    try:
        rc = T.main(["wrap", "--sock", srv.path, "--run", "k1", "--prefix", "K1",
                     "--csv", str(tmp_path / "k1.csv"), "--", "sh", "-c", "exit 3"])
    finally:
        srv.close()
    out = capsys.readouterr().out
    assert rc == 3
    assert [l.split()[2] for l in out.splitlines() if l.startswith("K1_TEMP ")] == ["die=A", "die=B"]
    assert "samples=2 missing=0" in out                     # mark's and collect's now samples


# ---------------------------------------------------------------- SYSMON (Oren's ruling 2026-12-03)

# every SYSMON register read in /mnt/storage/fk33_builds/jungle_cat/coe.pcap: 16 distinct
# four-command groups (1012 IR scan, 1012 DRP read command, 100f idle, 1012 read-back)
CAPTURED_SYSMON = {
    (dev, ir, addr): [(0x80001012, "%02x090000%s" % (dev, irb)),
                      (0x80001012, "%02x1120000000%02x04" % (dev, addr)),
                      (0x8000100F, "00190c00"),
                      (0x80001012, "%02x31200000000000" % dev)]
    for dev in (0, 1) for ir, irb in ((0xDE4, "e40d"), (0x937, "3709")) for addr in (0, 1, 2, 6)}


def test_sysmon_commands_are_the_captured_bytes():
    regs = {"temp": 0, "vccint": 1, "vccaux": 2, "vccbram": 6}
    for dev in (0, 1):
        for slr, ir in ((0, 0xDE4), (1, 0x937)):
            for reg, addr in regs.items():
                got = [(c, p.hex()) for c, p, _ in coe.sysmon_read_commands(dev, slr, reg)]
                assert got == CAPTURED_SYSMON[(dev, ir, addr)], (dev, slr, reg)
    assert [n for _, _, n in coe.sysmon_read_commands(0, 0, "temp")] == [0, 0, 0, 4]
    with pytest.raises(coe.TapProtocolError):
        coe.sysmon_read_commands(2, 0, "temp")
    with pytest.raises(coe.TapProtocolError):
        coe.sysmon_read_commands(0, 0, "vccpint")


def test_the_scan_guard_allows_exactly_six_ir_values():
    allowed = []
    for ir in range(1 << 12):
        p = bytes([0, 0x09, 0, 0]) + ir.to_bytes(2, "little")
        try:
            coe.check_bmc_scan(coe.CMD_BMC_SCAN, p, {})
            allowed.append(ir)
        except coe.IRNotAllowed:
            pass
    assert sorted(allowed) == sorted([0xFFF, 0x249, 0x8A4, 0x8E4, 0x937, 0xDE4])


def test_the_scan_guard_refuses_drp_writes_and_off_capture_shapes():
    sys_ir = {0: 0xDE4}
    def dr(flags, w, dev=0, ir=sys_ir):
        return coe.check_bmc_scan(coe.CMD_BMC_SCAN, bytes([dev, flags, 32, 0]) + w.to_bytes(4, "little"), ir)
    for addr in (0, 1, 2, 6):
        dr(0x11, 0x04000000 | addr << 16)                         # the captured reads pass
    dr(0x31, 0)
    refused = [0x08000000,                                        # DRP WRITE of address 0
               0x08000000 | 0x40 << 16 | 0x1234,                  # a config-register write
               0x04000000 | 0x0001,                               # a read carrying data bits
               0x04000000 | 0x03 << 16,                           # a read of an uncaptured address
               0x0C000000, 0x3C000000, 0x00000000, 0xFFFFFFFF, 0xC4000000]
    for w in refused:
        with pytest.raises(coe.TapProtocolError):
            dr(0x11, w)
    with pytest.raises(coe.TapProtocolError):
        dr(0x31, 1)                                               # read-back must shift zeros
    with pytest.raises(coe.TapProtocolError):
        dr(0x11, 0x04000000, ir={0: coe.IR_USER3})                # DR scan without SYSMON_DRP
    with pytest.raises(coe.TapProtocolError):
        dr(0x11, 0x04000000, dev=1)                               # no IR loaded on dev 1
    with pytest.raises(coe.TapProtocolError):
        dr(0x15, 0x04000000)                                      # an uncaptured flags byte
    with pytest.raises(coe.TapProtocolError):
        coe.check_bmc_scan(coe.CMD_TDI, bytes.fromhex("00190d00"), {})
    with pytest.raises(coe.TapProtocolError):
        coe.check_bmc_scan(0x80001013, bytes(6), {})


def test_mutant_write_builder_is_refused_before_anything_is_sent(monkeypatch):
    """Teeth for "no DRP write": a sysmon_read whose command builder is mutated to a DRP
    WRITE is refused by check_bmc_scan and sends nothing after the IR scan. Attribution:
    with the guard also mutated to pass everything, the same write reaches the modelled
    BMC, which records it."""
    real_cmds = coe.sysmon_read_commands
    def write_cmds(dev, slr, reg):
        out = real_cmds(dev, slr, reg)
        c, p, n = out[1]
        out[1] = (c, p[:4] + (0x08000000 | (p[6] << 16) | 0xBEEF).to_bytes(4, "little"), n)
        return out
    for guard in (True, False):
        board = Board()
        c = board.connect()
        c.start()
        with monkeypatch.context() as m:
            m.setattr(coe, "sysmon_read_commands", write_cmds)
            if not guard:
                m.setattr(coe, "check_bmc_scan", lambda cmd, p, irs: (int.from_bytes(p[4:6], "little")
                                                                       if p[1] == 9 and cmd == coe.CMD_BMC_SCAN else None))
            if guard:
                with pytest.raises(coe.TapProtocolError, match="no DRP write"):
                    c.sysmon_read(0, 0, "temp")
                assert [x[2][1] for x in board.scan_cmds] == [0x09]    # the IR scan only
                assert board.violations() == []
            else:
                c.sysmon_read(0, 0, "temp")
                assert any("is not a read" in v for v in board.violations())


def test_park_is_clean_from_every_idle_state_and_resync_is_not():
    """Why park_after_bmc exists: from Run-Test/Idle with SYSMON_DRP loaded, resync() passes
    an Update-DR (with ones in the DR); the park (ir_scan BYPASS from BMC_IDLE) then resync
    passes none from any state a finished BMC command can leave (TLR, RTI, Select-DR/IR,
    Update-DR/IR) and ends at RTI with BYPASS loaded."""
    def bits(p):
        n = int.from_bytes(p[2:4], "little")
        return [((p[4 + 2 * (k // 8)] >> (k % 8)) & 1, (p[5 + 2 * (k // 8)] >> (k % 8)) & 1) for k in range(n)]
    park = (bits(coe._TO_IR) + bits(coe.ir_scan_payload([coe.IR_BYPASS] * 2)) + bits(coe._EXIT_IR)
            + bits(coe._RESYNC_PAYLOAD))
    def run(seq, st):
        ir, sr, updr = "SYSMON", [], 0
        for tdi, tms in seq:
            if st == coe.CAPTURE_IR:
                sr = []
            if st == coe.SHIFT_IR:
                sr.append(tdi)
            nxt = coe.TAP_NEXT[st][tms]
            if nxt == coe.UPDATE_DR and ir == "SYSMON":
                updr += 1
            if nxt == coe.UPDATE_IR:
                ir = "BYPASS" if len(sr) >= 24 and all(sr[-24:]) else "OTHER"
            if nxt == coe.TEST_LOGIC_RESET:
                ir = "IDCODE"
            st = nxt
        return st, ir, updr
    for st in (coe.TEST_LOGIC_RESET, coe.RUN_TEST_IDLE, coe.SELECT_DR, coe.UPDATE_DR,
               coe.SELECT_IR, coe.UPDATE_IR):
        assert run(park, st) == (coe.RUN_TEST_IDLE, "BYPASS", 0), st
    assert run(bits(coe._RESYNC_PAYLOAD), coe.RUN_TEST_IDLE)[2] == 1


def test_decode_sysmon():
    assert round(T.decode_sysmon("temp", 0xAACD), 3) == 59.579
    # the bridge's fixture temperatures are 10-bit codes: 663 x 64 decodes to 49.530, it printed
    # 49.531 (tools/jc/fixtures/bridge_scan_2fpga.txt, Device 0 SLR 0)
    assert abs(T.decode_sysmon("temp", 663 * 64) - 49.531) < 0.002
    assert round(T.decode_sysmon("vccint", 0x48F9), 3) == 0.855
    assert round(T.decode_sysmon("vccaux", 0x98CE), 3) == 1.791
    with pytest.raises(ValueError):
        T.decode_sysmon("temp", 0x10000)
    with pytest.raises(ValueError):
        T.decode_sysmon("vccpint", 1)


def test_a_bad_sysmon_reply_parks_then_resyncs_and_requests_go_on():
    b, board, clock, log = tel_broker()
    board.ctl[0].regs[0xE010] = 5
    n = {"k": 0}
    from jc import test_jc_broker as TB
    # 5 scans in: IR(de4) DRcmd idle read | IR(937): the 6th scan (dev 0 SLR1 DR command) fails
    orig_scan = TB.CtlChainSock._bmc_scan
    def failing(sock, bb):
        n["k"] += 1
        if n["k"] == 6:
            board.scan_bad_status = 1
        return orig_scan(sock, bb)
    TB.CtlChainSock._bmc_scan = failing
    try:
        assert ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))["val"] == 5
    finally:
        TB.CtlChainSock._bmc_scan = orig_scan
    s0 = b.telemetry(since=0)["samples"][0]
    assert s0["ok"] is False and "CoEError" in s0["err"]
    assert s0["dies"]["A"]["slr1_temp"] is None and s0["dies"]["B"]["slr0_temp"] is None
    assert board.violations() == [] and b.halted is None
    clock.t += 5
    assert ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))["val"] == 5
    assert b.telemetry(since=1)["samples"][0]["ok"] is True
    assert board.violations() == []


def test_a_link_drop_mid_sysmon_parks_on_the_next_connection():
    """The connection dies with die A's IR at SYSMON_DRP: the next connection's start()
    parks before its resync, so the modelled chain never sees an Update-DR under it."""
    b, board, clock, log = tel_broker()
    from jc import test_jc_broker as TB
    n = {"k": 0}
    orig_scan = TB.CtlChainSock._bmc_scan
    def dropping(sock, bb):
        n["k"] += 1
        if n["k"] == 7:
            board.scan_drop = 1
        return orig_scan(sock, bb)
    TB.CtlChainSock._bmc_scan = dropping
    try:
        board.ctl[1].regs[0xE010] = 9
        assert ok(b.handle({"die": "B", "op": "rd32", "off": 0xE010}))["val"] == 9
    finally:
        TB.CtlChainSock._bmc_scan = orig_scan
    assert b.connections == 2 and b.park_pending is False
    assert b.telemetry(since=0)["samples"][0]["ok"] is False
    assert board.violations() == []
    # attribution: the same drop with park_first ignored shows the Update-DR
    b2, board2, clock2, _ = tel_broker()
    n["k"] = 0
    def dropping2(sock, bb):
        n["k"] += 1
        if n["k"] == 7:
            board2.scan_drop = 1
        return orig_scan(sock, bb)
    TB.CtlChainSock._bmc_scan = dropping2
    real_connect = b2.connect_fn
    def no_park():
        c = real_connect()
        type(c).park_first = property(lambda s: False, lambda s, v: None)
        return c
    b2.connect_fn = no_park
    try:
        b2.handle({"die": "B", "op": "rd32", "off": 0xE010})
    finally:
        TB.CtlChainSock._bmc_scan = orig_scan
        del coe.CoE.park_first
    assert any("Update-DR with SYSMON_DRP loaded" in v for v in board2.violations())


def test_sysmon_off_sends_no_scans():
    b, board, clock, _ = tel_broker(telemetry_sysmon=False)
    ok(b.handle({"die": "A", "op": "rd32", "off": 0xE010}))
    s0 = b.telemetry(since=0)["samples"][0]
    assert s0["ok"] and board.scan_cmds == [] and s0["dies"]["A"]["slr0_temp"] is None
    line = T.summary("K1", "k1", "A", [s0])
    assert "max_slr0=na max_slr1=na slr_from=na " in line and "samples=1 missing=0" in line
