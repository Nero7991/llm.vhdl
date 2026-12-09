"""hw/jc/host/jc_seam.py against a fake broker on a Unix socket (no board).

    python3 -m pytest -q hw/jc/host/test_jc_seam.py
"""
import json, os, socket, subprocess, sys, tempfile, threading

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "jc_seam.py")


class FakeBroker:
    """Answers rd32/wr32/memrd/status like tools/jc/jc_broker.py's Broker.handle()."""
    def __init__(s, regs, util, halted=None):
        s.dir = tempfile.mkdtemp(prefix="jcs")
        s.path = os.path.join(s.dir, "b.sock")
        s.regs, s.util, s.halted = dict(regs), dict(util), halted
        s.sel, s.writes = 0, []
        s.lst = socket.socket(socket.AF_UNIX)
        s.lst.bind(s.path)
        s.lst.listen(1)
        s.t = threading.Thread(target=s.serve, daemon=True)
        s.t.start()

    def answer(s, q):
        op = q.get("op")
        if op == "status":
            return {"ok": True, "dies": {}, "halted": s.halted}
        if op == "rd32":
            off = q["off"]
            if off == 0x12044:
                i, hi = s.sel >> 1, s.sel & 1
                v = s.util.get(i, 0)
                return {"ok": True, "val": (v >> 32) & 0xFFFF if hi else v & 0xFFFFFFFF}
            return {"ok": True, "val": s.regs.get(off, 0)}
        if op == "wr32":
            s.writes.append((q["off"], q["val"]))
            if q["off"] == 0x12040:
                s.sel = q["val"]
            return {"ok": True}
        if op == "memrd":
            return {"ok": True, "hex": "00" * q["n"]}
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


SEAM = {0xE000: 0x4C4C4D32, 0xE004: 2, 0xE008: 248320, 0xE00C: (64 << 16) | 5120,
        0xE010: 16384, 0xE04C: 0xFD, 0xE018: 0x1, 0xE040: 123456}
ENG = {0x12014: 0x4D563449, 0x1201C: 24 | (3 << 8) | (48 << 16) | (32 << 24)}


def tool(*args):
    return subprocess.run([sys.executable, TOOL] + list(args), capture_output=True, text=True,
                          timeout=60)


def test_util_reads_every_counter_48_bits():
    jobcyc = (1 << 32) + 1000
    util = {i: (i + 1) * 1000 for i in range(27)}
    util[5] = (1 << 32) + 500            # high half must be read and used
    util[27] = jobcyc
    fb = FakeBroker({**SEAM, **ENG}, util)
    p = tool("util", "--sock", fb.path, "--die", "B")
    assert p.returncode == 0, p.stdout + p.stderr
    o = p.stdout
    assert "JCUTIL die B nports_w 24 nports_s 3 jobcyc %d seam_cycles_last_go 123456" % jobcyc in o
    assert "JCUTIL die B port 05 w beats %d ratio %.4f" % ((1 << 32) + 500, ((1 << 32) + 500) / jobcyc) in o
    assert "JCUTIL die B port 26 s beats 27000" in o
    assert o.count(" w beats ") == 24 and o.count(" s beats ") == 3
    assert "JCUTIL_DONE die B" in o
    # selector writes only: 2 per counter, never UTIL_CLR
    assert len(fb.writes) == 56 and all(off == 0x12040 for off, _ in fb.writes)


def test_util_split_reads_the_job_counter_and_derives_the_cadence():
    """a450 final review I1: a split-on card (UTIL_SEL[31] set) builds only the job-cycle
    counter, in clk_core cycles.  The tool reads that one counter (index NPORTS_W+NPORTS_S,
    48 bits), never a per-port index (a 0 there would look like an idle port), prints it
    with seam_cycles, and derives aclk cycles per word from the layout's per-port beats."""
    jobcyc = (1 << 32) + 2_000_000          # high half must be read and used
    util = {i: 999 for i in range(27)}
    util[27] = jobcyc
    fb = FakeBroker({**SEAM, **ENG, 0x12040: 0x80000000}, util)
    p = tool("util", "--sock", fb.path, "--die", "A", "--tokens", "3")
    assert p.returncode == 0, p.stdout + p.stderr
    o = p.stdout
    assert ("JCUTIL_SPLIT die A nports_w 24 nports_s 3 jobcyc_core %d seam_cycles_last_go 123456"
            % jobcyc) in o
    want = jobcyc * (450.0 / 125.0) / (8192096 * 3)
    assert "JCUTIL_CADENCE die A aclk_c_per_word %.4f DERIVED" % want in o
    assert "port_beats_per_token 8192096 * tokens 3" in o and "not measured" in o
    assert "JCUTIL_DONE die A" in o
    assert " beats 999" not in o and "JCUTIL die A nports_w" not in o
    # selector writes for index 27 only, low then high; no UTIL_CLR
    assert fb.writes == [(0x12040, 27 << 1), (0x12040, (27 << 1) | 1)]


def test_util_split_die_b_uses_its_own_layout_beats_and_the_clock_flags():
    util = {27: 9_000_000}
    fb = FakeBroker({**SEAM, **ENG, 0x12040: 0x80000000}, util)
    p = tool("util", "--sock", fb.path, "--die", "B", "--core-mhz", "100", "--aclk-mhz", "400")
    assert p.returncode == 0, p.stdout + p.stderr
    want = 9_000_000 * (400.0 / 100.0) / 8520192
    assert "JCUTIL_CADENCE die B aclk_c_per_word %.4f DERIVED" % want in p.stdout
    assert "port_beats_per_token 8520192 * tokens 1" in p.stdout


def test_util_split_with_no_job_says_so():
    fb = FakeBroker({**SEAM, **ENG, 0x12040: 0x80000000}, {27: 0})
    p = tool("util", "--sock", fb.path, "--die", "A")
    assert p.returncode == 0 and "JCUTIL_CADENCE die A jobcyc_core 0: no A job ran" in p.stdout


def test_util_split_refuses_a_dead_counter_and_bad_tokens():
    fb = FakeBroker({**SEAM, **ENG, 0x12040: 0x80000000}, {27: 0xDEADDEAD})
    p = tool("util", "--sock", fb.path, "--die", "A")
    assert p.returncode == 2 and "JCSEAM_ERROR" in p.stdout and "DEADDEAD" in p.stdout
    fb = FakeBroker({**SEAM, **ENG, 0x12040: 0x80000000}, {27: 5})
    p = tool("util", "--sock", fb.path, "--die", "A", "--tokens", "0")
    assert p.returncode == 2 and "JCSEAM_ERROR" in p.stdout and fb.writes == []


def test_util_clear_on_a_split_card_clears_the_job_counter():
    """a450 final review I1: the split-on card now builds the job-cycle counter, so
    util-clear writes UTIL_CLR there too and says what it cleared."""
    fb = FakeBroker({**ENG, 0x12040: 0x80000000}, {})
    p = tool("util-clear", "--sock", fb.path, "--die", "B")
    assert p.returncode == 0, p.stdout + p.stderr
    assert "JCUTIL_CLEARED die B (split: the job-cycle counter" in p.stdout
    assert fb.writes == [(0x12048, 1)]


def test_util_refuses_a_dead_engine():
    fb = FakeBroker({**SEAM, 0x12014: 0xFFFFFFFF}, {})
    p = tool("util", "--sock", fb.path, "--die", "A")
    assert p.returncode == 1 and "JCUTIL_FAIL" in p.stdout


def test_util_clear_writes_clr():
    fb = FakeBroker(ENG, {})
    p = tool("util-clear", "--sock", fb.path, "--die", "A")
    assert p.returncode == 0 and "JCUTIL_CLEARED die A" in p.stdout
    assert fb.writes == [(0x12048, 1)]


def test_seam_is_fk33ctls_report_and_read_only():
    fb = FakeBroker(SEAM, {})
    p = tool("seam", "--sock", fb.path, "--die", "A")
    o = p.stdout
    assert "seam id    0x4c4c4d32" in o, o + p.stderr
    assert "caps       n_vocab 248320  n_embd 5120  n_layer 64  ctx 16384 tokens" in o
    assert any(l.startswith("status ") and "err=0" in l for l in o.splitlines())
    assert "JCSEAM_DONE die A" in o
    assert fb.writes == []


def test_status_and_halt():
    fb = FakeBroker({}, {})
    p = tool("status", "--sock", fb.path)
    assert p.returncode == 0 and p.stdout.startswith("JCSEAM_STATUS ok ")
    fb2 = FakeBroker({}, {}, halted="LoadAborted: DNA mismatch")
    p = tool("status", "--sock", fb2.path)
    assert p.returncode == 1 and p.stdout.startswith("JCSEAM_STATUS halted ")


def _brk(regs, n):
    fb = FakeBroker(regs, {})
    r = subprocess.run([sys.executable, TOOL, "brk", "--sock", fb.path, "--die", "B", "--n", str(n)],
                       capture_output=True, text=True)
    return r, fb


def test_brk_accepts_its_own_row_and_is_read_only():
    regs = {0xE040: 9000, 0xE080: 8000, 0xE07C: 7, 0xE050: 8, 0x12034: 650, 0xE018: 1, 0xE01C: 0}
    r, fb = _brk(regs, 7)
    assert r.returncode == 0, r.stdout + r.stderr
    assert r.stdout.splitlines()[0] == ("BRK die B n 7 cycles 9000 issue_cyc 8000 steps_iss 7 "
                                        "tbl_len 8 eng_cyc 650 status 0x00000001 err_info 0x00000000")
    assert "BRK_REJECT" not in r.stdout
    assert fb.writes == []


def test_brk_rejects_a_stale_or_failed_row():
    # the seam still holds N=7's program, the driver asked for N=8 (a refused open): T3
    regs = {0xE040: 9000, 0xE080: 8000, 0xE07C: 7, 0xE050: 8, 0x12034: 650, 0xE018: 1, 0xE01C: 0}
    r, _ = _brk(regs, 8)
    assert r.returncode == 3
    assert "BRK_REJECT die B n 8 tbl_len 8 != n+1 9; steps_iss 7 != n 8" in r.stdout
    # the GO errored part way (err set, fewer steps issued)
    regs.update({0xE018: 5, 0xE07C: 3})
    r, _ = _brk(regs, 7)
    assert r.returncode == 3 and "steps_iss 3 != n 7" in r.stdout and "not done-without-err" in r.stdout


# ---- 2026-12-08 (c-levers): the C hang word ---------------------------------------------------
import re
REPO = os.path.join(HERE, "..", "..", "..")
BLK = os.path.join(REPO, "rtl", "attn_block.vhd")
sys.path.insert(0, HERE)
import jc_seam as S


def _rtl_layout(text=None):
    """entity c_hang_tap's `@layout` table in rtl/attn_block.vhd, the one definition."""
    t = text or open(BLK).read()
    m = re.search(r"^-- @layout begin.*?\n(.*?)^-- @layout end", t, re.S | re.M)
    out = []
    for line in m.group(1).splitlines():
        f = line[2:].split()
        if len(f) >= 4:
            out.append((f[0], int(f[1]), int(f[2]), f[3]))
    return out


def test_chang_layout_copy_is_the_rtl_table():
    assert S.C_HANG_FIELDS == _rtl_layout()
    # no field overlaps another, every field inside its 64-bit word
    for w in "AK":
        used = 0
        for ww, hi, lo, n in S.C_HANG_FIELDS:
            if ww != w:
                continue
            m = ((1 << (hi - lo + 1)) - 1) << lo
            assert hi < 64 and not used & m, n
            used |= m


def test_chang_layout_teeth_a_moved_field_in_the_rtl_table_is_refused():
    t = open(BLK).read()
    assert t.count("--   A 16 16 pk_en ") == 1
    assert _rtl_layout(t.replace("--   A 16 16 pk_en ", "--   A 17 17 pk_en ")) != S.C_HANG_FIELDS


def test_chang_phase_names_and_sweep_codes_are_attn_blocks():
    t = open(BLK).read()
    m = re.search(r"type ph_t is \((.*?)\);", t, re.S)
    assert S.C_PH_NAMES == [n.strip() for n in m.group(1).replace("\n", " ").split(",")]
    codes = dict((int(v, 16), n) for n, v in re.findall(
        r'constant SWPH_(\w+)\s*:\s*swph_t\s*:=\s*x"([0-9A-F])";', t))
    assert S.C_SWPH == codes and len(codes) == 11
    # the field is 6 bits wide and every phase fits
    ph = [f for f in S.C_HANG_FIELDS if f[3] == "ph"][0]
    assert len(S.C_PH_NAMES) <= 1 << (ph[1] - ph[2] + 1)


def _split(a, k, quiet=7):
    return [S.C_HANG_MAGIC, quiet] + [(a >> (16 * i)) & 0xFFFF for i in range(4)] \
        + [(k >> (16 * i)) & 0xFFFF for i in range(4)]


def test_chang_decodes_words_the_rtl_produced():
    # the oracle: real dbg_hang / dbg_kv words from a GHDL run, each beside the source signals
    # GHDL's VCD writer dumped (hw/jc/host/fixtures/chang_spse_samples.json)
    fx = json.load(open(os.path.join(HERE, "fixtures", "chang_spse_samples.json")))
    assert len(fx["samples"]) >= 8
    moved = set()
    for s in fx["samples"]:
        ok, quiet, a, k, f = S.decode_chang(_split(int(s["a"], 16), int(s["k"], 16)))
        assert ok and quiet == 7
        assert f == s["src"], {n: (f[n], s["src"][n]) for n in f if f[n] != s["src"].get(n)}
        moved |= {n for n, v in f.items() if v}
    for n in ("pk_en", "pk_act", "se_rdy", "se_sent", "kvh", "pos_i", "flushing", "w_outst",
              "k_c_max", "v_c_max"):
        assert n in moved, n


def test_chang_decode_masks_the_seams_sign_extension_and_refuses_a_missing_magic():
    hw = _split(0, 0)
    sx = [x | 0xFFFF0000 if x & 0x8000 else x for x in hw]      # the seam sign-extends hr_data
    assert S.decode_chang(sx)[0] is True
    assert S.decode_chang([0] * 10)[0] is False
    p = tool("chang", "--halfwords", ",".join(str(x) for x in [0] * 10))
    assert p.returncode == 3 and "CHANG_FAIL die - halfword 0 reads 0x0000" in p.stdout


def test_chang_offline_prints_the_phase_and_every_field():
    a = (14 << 9) | 2 | (1 << 15) | (31 << 32) | (1 << 19)     # P_HDR, sweep HDR, sq_hdrv, pos 31, pk_act
    p = tool("chang", "--halfwords", ",".join(hex(x) for x in _split(a, 3 << 10)))
    assert p.returncode == 0, p.stdout
    assert "CHANG_PHASE die - P_HDR sweep HDR kr_pos 32" in p.stdout
    assert "CHANG_F die - k_outst 3" in p.stdout and "CHANG_F die - sq_hdrv 1" in p.stdout
    assert p.stdout.count("CHANG_F ") == len(S.C_HANG_FIELDS)


class ChangBroker(FakeBroker):
    """WIN_DATA (0xE060) answers the next halfword of `hws`, sign-extended as the seam does."""
    def __init__(s, regs, hws):
        s.hws = list(hws)
        FakeBroker.__init__(s, regs, {})

    def answer(s, q):
        if q.get("op") == "rd32" and q["off"] == 0xE060:
            v = s.hws.pop(0)
            return {"ok": True, "val": v | 0xFFFF0000 if v & 0x8000 else v}
        return FakeBroker.answer(s, q)


def test_chang_over_the_broker_writes_only_the_window_and_restores_it():
    regs = dict(SEAM); regs.update({0xE058: 1, 0xE05C: 77})
    fb = ChangBroker(regs, _split((13 << 9) | 1, 0, quiet=0xFFFF))
    p = tool("chang", "--sock", fb.path, "--die", "A")
    assert p.returncode == 0, p.stdout + p.stderr
    assert "CHANG_BASE die A caps_embd 5120" in p.stdout
    assert "CHANG die A magic ok quiet 65535 (saturated)" in p.stdout
    assert "CHANG_PHASE die A P_RECK sweep RECK" in p.stdout
    assert fb.writes == [(0xE058, 3), (0xE05C, 5120), (0xE058, 1), (0xE05C, 77)], fb.writes
    assert fb.hws == []
