"""hw/jc/host/test_jc_tp3.py -- jc_tp3.py (TP phase 3 host tools, plan Task 9): its register and
counter maps against the RTL (with teeth), its decoders against recorded fixtures, and its
commands over server/jc_sim_broker behind tp3_sim.Proxy (the page model takes every address from
the RTL, never from jc_tp3). NO HARDWARE.

    python3 -m pytest -q hw/jc/host/test_jc_tp3.py
"""
import json, os, re, subprocess, sys, tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
TOOL = os.path.join(HERE, "jc_tp3.py")
sys.path.insert(0, HERE)
import jc_tp3 as T  # noqa: E402
import tp3_sim as S  # noqa: E402

SIM = os.path.join(REPO, "server", "jc_sim_broker")
SCRATCH = os.path.expanduser("~/regress_scratch")

# The tool's names for the RTL's signals: this table is the test's statement of meaning, the
# RTL supplies the positions.
STATUS_SIG = dict(running="running", ready="ready", fatal="fatal", peer_abort="peer_abort",
                  proto_err="proto_err", ord_err="ord_err", wrap_err="wrap_err", soak_done="soak_done",
                  diverge="tpl_diverge", err_tp="err_tp", gtg_locked="gtg_locked_s")
CPS_SIG = dict(running="run_r", ready="rdy_r", fatal="tl_fatal", peer_abort="tl_pab", proto_err="tl_perr",
               ord_err="tl_oerr", cfg_err="cfg_err", role="role_l", soak="soak_l", soak_done="sdone_r",
               tx_idle="tl_tx_idle", wrap_err="werr_r")
CPW_SIG = dict(rto="k_rto", hb="k_hb", failover="k_fo", proto="k_pro", third_cu="k_tcu", msg_tx="k_mtx",
               msg_rx="k_mrx", ex_max="k_exm", ord_err="k_oer", argx_tx="k_axt", argx_rx="k_axr",
               fatal_key="tl_fkey", lag_max="c_lag", copies="c_copy", soak_ok="c_sok", soak_bad="c_sbad",
               soak_tx="c_stx")
TXF_SIG = dict(frames="k_txf", data="k_txd", resent="k_txr", acks="k_txa", falls="k_txfl", dn_coinc="c_coinc",
               dn_edges="k_dne")
# version 3 (LINK DIAG): the die-wide words in lane 7's slots
CPW3_SIG = dict(rxdn_n="k_rxon", rxdn_cyc="k_rxoc", rxdn_max="k_rxom", txdn_n="k_txon", txdn_cyc="k_txoc",
                txdn_max="k_txom", rs_rto="k_rsto", rs_failover="k_rsfo", rs_reup="k_rsru", rs_txdrop="k_rsdr")
RXF_SIG = dict(falls="k_rxf", crc="k_rxc", commit="k_rxm", dup="k_rxd", stale="k_rxs", dn_coinc="c_coinc(N_TX+i)")
DIAG_SIG = dict(hard_err="dg_h", lane_up_falls="dg_l", soft_err_cycles="dg_s", rxbuf_err="dg_r")
# what each werr bit's setting line sits next to in rtl/tp_card_link.vhd
WERR_CTX = dict(tap_overrun="oqn < 2", done_without_tap="skey(i2)", gearbox_incomplete="sage(eh) >= 4",
                arm_overflow="aqn := aqn + 1", free_without_copy="rs_busy(s)", role_changed_running="cfg_role /= role_l",
                rx_fifo_overflow="s_ovf(k)", argx_while_pending="if axp then")


def compare(t, m):
    """Every difference between the tool module `t`'s tables and the RTL map `m`, as strings."""
    bad = []
    hdr = {n: o for n, (o, _) in m["header"].items()}
    if t.REG != hdr:
        bad.append("REG %s != header %s" % (t.REG, hdr))
    if set(t.RW) != {n for n, (_, a) in m["header"].items() if a == "RW"}:
        bad.append("RW set")
    if sorted(o // 4 for o in hdr.values()) != m["read_words"]:
        bad.append("header offsets %s != read decode words %s" % (sorted(o // 4 for o in hdr.values()), m["read_words"]))
    if sorted(o // 4 for n, (o, a) in m["header"].items() if a == "RW") != m["write_words"]:
        bad.append("RW offsets != write decode words %s" % m["write_words"])
    if t.ID_MAGIC != m["id"]:
        bad.append("ID")
    if t.CTRL_BIT != m["ctrl_bits"]:
        bad.append("CTRL %s != %s" % (t.CTRL_BIT, m["ctrl_bits"]))
    if {STATUS_SIG[n]: b for n, b in t.STATUS_BIT.items()} != m["status_bits"]:
        bad.append("STATUS %s != %s" % (t.STATUS_BIT, m["status_bits"]))
    lk = T.decode_link((0x5A << m["link"]["tx_up"][1]) | (0xC3 << m["link"]["rx_up"][1])
                       | (0x81 << m["link"]["core_rst_o"][1]))
    if lk != dict(tx_up=0x5A, rx_up=0xC3, core_rst=0x81) or any(h - l != 7 for h, l in m["link"].values()):
        bad.append("LINK %s" % m["link"])
    c = m["top_consts"]
    g = m["gen"]
    gw = (77 << g["clk_shift"]) | (c["N_TX"] + g["n_rx_mul"] * c["N_RX"] + g["ncore_mul"] * c["NCORE"])
    if t.decode_gen(gw) != dict(n_tx=c["N_TX"], n_rx=c["N_RX"], ncore=c["NCORE"], clk_mhz=77):
        bad.append("GEN decode %s" % t.decode_gen(gw))
    if {k[2:].lower(): v for k, v in t.T_RESET_US.items()} != m["reset_us"]:
        bad.append("timer reset values")
    if (t.EPOCH_BITS, t.SOAK_N_BITS, t.CP_ADDR_BITS) != (m["widths"]["epoch"], m["widths"]["soak_n"],
                                                       m["widths"]["cp_addr"]):
        bad.append("widths %s" % m["widths"])
    if t.TXPOL_RESET != m["txpol_reset"]:
        bad.append("TXPOL reset %r != RTL %r" % (t.TXPOL_RESET, m["txpol_reset"]))
    if t.N_EXCH_DEFAULT != m["top_generics"]["N_EXCH"]:
        bad.append("N_EXCH")
    ch = m["chan"]
    if (t.TX_CH[0], t.RX_CH[0], t.TX_CH[1], t.RX_CH[1]) != (ch["TX_CH0"], ch["RX_CH0"], ch["TX_CH1"], ch["RX_CH1"]):
        bad.append("lane channels")
    if t.CP_MAGIC != m["cp_magic"]:
        bad.append("CP magic")
    if {CPS_SIG[n]: b for n, b in t.CPS_BIT.items()} != m["cp_status_bits"] or t.CPS_OVF_LSB != m["cp_ovf_lsb"]:
        bad.append("counter page status word %s" % m["cp_status_bits"])
    sw = {a: CPW_SIG[n] for n, a in t.CP_WORD.items() if n in CPW_SIG}
    sw.update({a: CPW3_SIG[n] for n, a in t.CP_WORD3.items()})
    if sw != m["cp_words"]:
        bad.append("counter words %s != %s" % (sw, m["cp_words"]))
    if t.CP_WORD["fatal_bm"] != 15 or m["cp_15"].get("ep_l") != (23, 16) or m["cp_15"].get("tl_ftxbm") != (7, 0) \
            or m["cp_15"].get("tl_frxbm") != (15, 8):
        bad.append("word 15 %s" % m["cp_15"])
    if t.CP_WORD["fatal_lanes"] != 16 or m["cp_16"] != {"tl_flanes": (23, 0)}:
        bad.append("word 16")
    if t.CP_WORD["werr"] != 22 or m["cp_22"] != {"werr_bits": (7, 0)}:
        bad.append("word 22")
    # jccard_tp3h: the GT registers' reset and layout, the lock word, the RX diagnostics range
    if t.GT_RESET != m["gt_reset"] or not m["gt_layout"]:
        bad.append("GT reset %r / layout %r" % (m["gt_reset"], m["gt_layout"]))
    if t.GT_FIELD != dict(txdiff=(0, 5), txpre=(8, 5), txpost=(16, 5), rxlpmen=(24, 1)):
        bad.append("GT fields")
    if t.ID_VERSIONS.get(m["id"]) != 4:
        bad.append("ID version")
    lk = {"q_fell": t.LOCK_BIT["qpll_fell"], "q_lvl": t.LOCK_BIT["qpll_lvl"],
          "gtg_fell": t.LOCK_BIT["gtg_fell"], "gtg_lvl": t.LOCK_BIT["gtg_lvl"]}
    if t.CP_LOCK != 23 or m["cp_23"] != lk:
        bad.append("word 23 %s" % m["cp_23"])
    rg = m["cp_ranges"]
    dg = rg.get((t.CP_DIAG, 255))
    if dg is None or dg["stride"] != t.DIAG_STRIDE or dg["fields"] != dict(enumerate(DIAG_SIG[f] for f in t.DIAG_FIELDS)):
        bad.append("RX diagnostics range %s" % dg)
    rg = {k: v for k, v in rg.items() if k != (t.CP_DIAG, 255)}
    want = {(t.CP_EXH, t.CP_EXH + 7): "hist",
            (t.CP_TX, t.CP_TX + 7 * t.CP_STRIDE - 1): "tx", (t.CP_RX, t.CP_RX + 7 * t.CP_STRIDE - 1): "rx",
            (t.CP_DNH, t.CP_DNH + 63): "dnh"}
    if set(rg) != set(want):
        bad.append("page ranges %s != %s" % (sorted(rg), sorted(want)))
    else:
        if rg[(t.CP_EXH, t.CP_EXH + 7)]["hist"] != "k_exh":
            bad.append("ex hist")
        tk, rk = (t.CP_TX, t.CP_TX + 7 * t.CP_STRIDE - 1), (t.CP_RX, t.CP_RX + 7 * t.CP_STRIDE - 1)
        if rg[tk]["fields"] != {i: TXF_SIG[f] for i, f in enumerate(t.TX_FIELDS3)} or rg[tk]["stride"] != t.CP_STRIDE:
            bad.append("TX lane fields %s" % rg[tk])
        if rg[rk]["fields"] != {i: RXF_SIG[f] for i, f in enumerate(t.RX_FIELDS)} or rg[rk]["stride"] != t.CP_STRIDE:
            bad.append("RX lane fields %s" % rg[rk])
        if not rg[(t.CP_DNH, t.CP_DNH + 63)]["dnh"] or rg[(t.CP_DNH, t.CP_DNH + 63)]["stride"] != t.CP_STRIDE:
            bad.append("down histogram range")
    if set(t.WERR_BIT.values()) != set(m["werr_bits"]):
        bad.append("werr bits %s" % sorted(m["werr_bits"]))
    for n, b in t.WERR_BIT.items():
        if not any(WERR_CTX[n] in ctx for ctx in m["werr_bits"].get(b, [])):
            bad.append("werr bit %d (%s) is not set next to %r" % (b, n, WERR_CTX[n]))
    if (t.DN_EDGES, t.EX_EDGES) != (m["edges"]["DN_EDGES"], m["edges"]["EX_EDGES"]):
        bad.append("histogram edges")
    return bad


# ---------------------------------------------------------------- the map against the RTL

def test_map_equals_the_rtl():
    assert compare(T, S.rtl_map()) == []


def test_tooth_a_shifted_address_in_the_rtl_header_fails():
    top = open(os.path.join(REPO, "rtl", "jc_tp_top.vhd")).read()
    mut = top.replace("--   0x030 ROW_BASE", "--   0x034 ROW_BASE", 1)
    assert mut != top
    bad = compare(T, S.rtl_map(top_text=mut))
    assert any(b.startswith("REG ") for b in bad), bad


def test_tooth_a_shifted_status_bit_in_the_rtl_decode_fails():
    top = open(os.path.join(REPO, "rtl", "jc_tp_top.vhd")).read()
    mut = top.replace("d(8) := tpl_diverge", "d(11) := tpl_diverge", 1)
    assert mut != top
    assert any(b.startswith("STATUS") for b in compare(T, S.rtl_map(top_text=mut)))


def test_tooth_txpol_reset_and_address():
    # jccard_tp3a fix: TXPOL (0x048) is in the header and both decodes; its reset is the tool's
    top = open(os.path.join(REPO, "rtl", "jc_tp_top.vhd")).read()
    assert S.rtl_map()["txpol_reset"] == 0 and T.REG["TXPOL"] == 0x048 and "TXPOL" in T.RW
    mut = top.replace("        r_txpol <= (others => '0');", "        r_txpol <= (others => '1');", 1)
    assert mut != top
    assert any(b.startswith("TXPOL reset") for b in compare(T, S.rtl_map(top_text=mut)))
    mut = top.replace("            when 18 => d(NCORE-1 downto 0) := r_txpol;\n", "", 1)
    assert mut != top
    assert any(b.startswith("header offsets") for b in compare(T, S.rtl_map(top_text=mut)))
    mut = top.replace("--   0x048 TXPOL     RW", "--   0x04C TXPOL     RW", 1)
    assert mut != top
    assert any(b.startswith("REG ") for b in compare(T, S.rtl_map(top_text=mut)))


def test_tooth_txpol_reset_in_the_tool_fails(monkeypatch):
    monkeypatch.setattr(T, "TXPOL_RESET", 0x01)
    assert any(b.startswith("TXPOL reset") for b in compare(T, S.rtl_map()))


def test_tooth_a_shifted_address_in_the_tool_fails(monkeypatch):
    monkeypatch.setitem(T.REG, "ROW_BASE", 0x034)
    assert any(b.startswith("REG ") for b in compare(T, S.rtl_map()))


@pytest.mark.parametrize("table,key,val", [("CP_WORD", "soak_ok", 20), ("WERR_BIT", "rx_fifo_overflow", 5),
                                           ("CPS_BIT", "wrap_err", 10), ("STATUS_BIT", "diverge", 9)])
def test_tooth_each_tool_table_is_checked(monkeypatch, table, key, val):
    monkeypatch.setitem(getattr(T, table), key, val)
    assert compare(T, S.rtl_map()), (table, key)


def test_tooth_lane_channels_and_edges(monkeypatch):
    monkeypatch.setitem(T.RX_CH, 0, (14, 12, 8, 10, 9, 11, 13))
    assert "lane channels" in compare(T, S.rtl_map())
    monkeypatch.undo()
    monkeypatch.setattr(T, "EX_EDGES", (1, 4, 16, 64, 256, 1024, 100000))
    assert "histogram edges" in compare(T, S.rtl_map())


# ---------------------------------------------------------------- decoders on the fixtures

def test_decode_page_reads_every_field_at_its_rtl_address():
    m = S.rtl_map()
    w = S.load_fixture("page_soak_d1.json")
    d = T.decode_page(w, 4, 4, 125, role=1)
    inv = {v: k for k, v in CPW_SIG.items()}
    words = {a: sig for a, sig in m["cp_words"].items() if sig in inv}     # version 3 words: below
    assert set(m["cp_words"].values()) - set(inv) == set(CPW3_SIG.values())
    for a, sig in words.items():
        n = inv[sig]
        got = d[n]["key"] if n == "fatal_key" else d[n]
        want = ("%#010x" % w.get(a, 0)) if n == "fatal_key" else w.get(a, 0)
        assert got == want, (n, a)
    assert d["shape"] == dict(n_tx=4, n_rx=4, nck=5, tpng=640) and d["magic_ok"]
    for i in range(4):
        rx, tx = d["rx_lanes"][i], d["tx_lanes"][i]
        for f, n in enumerate(T.RX_FIELDS):
            assert rx[n] == w[96 + 8 * i + f]
        for f, n in enumerate(T.TX_FIELDS):
            assert tx[n] == w[32 + 8 * i + f]
        assert list(rx["dn_hist"].values()) == [w[160 + 8 * i + b] for b in range(8)]
        assert (rx["ch"], rx["core"]) == (m["chan"]["RX_CH1"][i], m["chan"]["RX_CH1"][i] // 2)
        assert (tx["ch"], tx["core"]) == (m["chan"]["TX_CH1"][i], m["chan"]["TX_CH1"][i] // 2)
    assert list(d["ex_hist"].values()) == [w[24 + b] for b in range(8)]
    assert d["ex_max_us"] == round(w[10] / 125, 3)


def test_lane_cores_and_link_missing():
    # role 0: TX on cores 0..3 (channels 0,2,4,6), RX on cores 6,7,4,5 (channels 12,14,8,10)
    assert T.lane_cores(0, 4, 0xF, True) == [(0, 0, 0), (1, 2, 1), (2, 4, 2), (3, 6, 3)]
    assert T.lane_cores(0, 4, 0x3, False) == [(0, 12, 6), (1, 14, 7)]
    assert T.lane_cores(1, 4, 0x5, True) == [(0, 12, 6), (2, 8, 4)]
    up = 0x0F | (0xF0 << 8)                        # die 0: TX cores 0-3 up, RX cores 4-7 up
    assert T.link_missing(0, 4, 4, 0xF, 0xF, up) == []
    assert T.link_missing(0, 4, 4, 0xF, 0xF, up & ~(1 << 15)) == ["rx1(ch14,core7)"]
    assert T.link_missing(0, 4, 4, 0xF, 0xD, up & ~(1 << 15)) == []      # the masked lane does not count
    assert T.link_missing(1, 4, 4, 0xF, 0xF, up) != []                   # the other role needs other cores


class _FakeTp:
    def __init__(s, name, ep):
        s.name, s.ep = name, ep

    def page(s, addrs):
        return {a: (s.ep << 16) if a == T.CP_WORD["fatal_bm"] else 0 for a in addrs}


def test_pick_epoch_never_returns_a_latched_one():
    """Every epoch but 77 is latched on one die or the other: 77 is the only answer."""
    for _ in range(20):
        tps = [_FakeTp("A", 0)]
        latched = set(range(1, 256)) - {77}
        tps = [_FakeTp("x%d" % e, e) for e in latched]
        assert T.pick_epoch(tps) == 77
    with pytest.raises(ValueError):
        T.pick_epoch([_FakeTp("A", 9)], want=9)
    assert T.pick_epoch([_FakeTp("A", 9)], want=10) == 10


# ---------------------------------------------------------------- the commands over the sim

@pytest.fixture(scope="module", autouse=True)
def _build():
    r = subprocess.run(["make", "-C", os.path.join(REPO, "server"), "jc_sim_broker"], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    os.makedirs(SCRATCH, exist_ok=True)


class Rig:
    """jc_sim_broker --loop (dies A, B) behind a tp3_sim.Proxy with a TpPage per die."""
    def __init__(s, pages=("infer", "infer"), **proxy_kw):
        import tp3_sim
        s.tmp = tempfile.TemporaryDirectory(dir=SCRATCH, prefix="tp3_")
        d = s.tmp.name
        s.up = os.path.join(d, "up.sock")
        s.b = subprocess.Popen([SIM, s.up, os.path.join(d, "b.log"), "--dies", "A,B", "--loop"],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        assert s.b.stdout.readline().startswith("JCSIMBROKER_READY")
        s.m = S.rtl_map()
        s.pages = {n: S.TpPage(s.m, n, 125, page=S.load_fixture("page_%s_d%d.json" % (k, i)))
                   for i, (n, k) in enumerate(zip("AB", pages))}
        s.sock = os.path.join(d, "s.sock")
        s.px = tp3_sim.Proxy(s.sock, s.up, s.pages, **proxy_kw)

    def run(s, *args, timeout=120, tool=None):
        """tool: a mutant's source path, executed as if it were jc_tp3.py (its __file__ is TOOL)."""
        head = [sys.executable, TOOL] if tool is None else [
            sys.executable, "-c", "import sys; sys.argv[0] = %r; exec(compile(open(%r).read(), %r, 'exec'), "
            "{'__name__': '__main__', '__file__': %r})" % (TOOL, tool, TOOL, TOOL)]
        r = subprocess.run(head + list(args[:1]) + ["--sock", s.sock] + list(args[1:]),
                           capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout + r.stderr

    def writes(s, die=None):
        return [(n, v) for p in s.pages.values() if die in (None, p.name) for op, n, v in p.log if op == "wr"]

    def close(s):
        s.px.close()
        s.b.terminate(); s.b.wait(timeout=10)
        s.tmp.cleanup()


@pytest.fixture
def rig():
    rs = []

    def make(**kw):
        r = Rig(**kw)
        rs.append(r)
        return r
    yield make
    for r in rs:
        r.close()


def last(out, pre):
    m = [l for l in out.splitlines() if re.match(r"^%s( |$)" % pre, l)]
    return m[-1] if m else None


def test_status_clean_pair(rig, tmp_path):
    r = rig()
    rc, out = r.run("status", "--die", "A", "--die2", "B", "--json", str(tmp_path / "s.json"))
    assert rc == 0 and last(out, "JCTP3_STATUS_OK"), out
    assert re.search(r"^JCTP3_LINK_OK die=A link=", out, re.M) and re.search(r"^JCTP3_LINK_OK die=B ", out, re.M)
    assert r.writes() == [("CP_ADDR", a) for a in T.page_addrs(4, 4)] * 2      # status writes only CP_ADDR
    j = json.load(open(str(tmp_path / "s.json")))
    assert [d["die"] for d in j["dies"]] == ["A", "B"]
    assert j["dies"][0]["timers_us"] == {"T_HB": 2.0, "T_RTO": 20.0, "T_FATAL": 100000.0}


def test_status_names_a_latched_divergence_and_its_key(rig):
    r = rig()
    p = r.pages["B"]
    p.lat["tpl_diverge"] = 1
    p.div_key = (17 << 9) | (5 << 2) | 1
    rc, out = r.run("status", "--die", "A", "--die2", "B")
    assert rc == 1, out
    l = last(out, "JCTP3_STATUS_BAD")
    assert l and "die B diverge" in l and "pos=17,blk=5,slot=1" in l, out


def test_status_names_the_werr_bits_and_overflowed_cores(rig):
    r = rig()
    p = r.pages["A"]
    p.werr = (1 << 6) | (1 << 2)
    p.ovf = 0x30
    rc, out = r.run("status", "--die", "A")
    l = last(out, "JCTP3_STATUS_BAD")
    assert rc == 1 and l and "wrap_err(gearbox_incomplete,rx_fifo_overflow)" in l and "rx_fifo_overflow_cores=0x30" in l, out


def test_status_rides_out_a_transient_fall(rig):
    # silicon 2026-12-08 s7f r256: die A ch12 was down at the one LINK read, up at every later one
    r = rig()
    r.pages["A"].blip, r.pages["A"].blip_reads = 1 << 6, 2     # role 0 RX lane 0 is core 6
    rc, out = r.run("status", "--die", "A", "--die2", "B")
    assert rc == 0 and last(out, "JCTP3_STATUS_OK"), out
    assert re.search(r"^JCTP3_LINK_OK die=A link=\S+ lanes_from=intent link_reads=3$", out, re.M), out


def test_status_lane_down(rig):
    r = rig()
    r.pages["B"].dead = 1 << 0                      # role 1 RX lane 0 is core 0
    rc, out = r.run("status", "--die", "A", "--die2", "B")
    assert rc == 1 and re.search(r"^JCTP3_LINK_DOWN die=B link=\S+ missing=rx0\(ch0,core0\) lanes_from=intent$",
                                 out, re.M), out
    # the pair's intent, not die B's reset ROLE 0 (which would name cores 6,7,4,5 for RX), and the mask
    rc, out = r.run("status", "--die", "A", "--die2", "B", "--ab-mask", "0xE")
    assert rc == 0 and last(out, "JCTP3_STATUS_OK"), out
    rc, out = r.run("status", "--die", "B")         # one die: its own registers (ROLE 0 after reset: core 0 is TX)
    assert rc == 1 and re.search(r"^JCTP3_LINK_DOWN die=B link=\S+ missing=tx0\(ch0,core0\) lanes_from=registers$",
                                 out, re.M), out


def soak_args(*extra):
    return ("soak", "--die", "A", "--die2", "B", "--positions", "10", "--poll-s", "0.001") + extra


def test_soak_passes_and_reports_per_lane_ber_and_the_exchange_histogram(rig, tmp_path):
    r = rig(pages=("soak", "soak"))
    js = str(tmp_path / "soak.json")
    rc, out = r.run(*soak_args("--ab-mask", "0x3", "--ba-mask", "0x1", "--json", js))
    assert rc == 0 and last(out, "JCTP3_SOAK_PASS"), out
    # configuration on both dies, from the model's own view of the registers
    for n, role, tx, rx in (("A", 0, 0x3, 0x1), ("B", 1, 0x1, 0x3)):
        p = r.pages[n]
        assert (p.role, p.tx_en, p.rx_en, p.soak_n, p.soak, p.starts) == (role, tx, rx, 10, 1, 1), n
        assert p.t == dict(hb=250, rto=2500, fatal=12500000)
    assert r.pages["A"].ep_l == r.pages["B"].ep_l != 0
    w = S.load_fixture("page_soak_d1.json")
    for i in range(4):
        crc, com = w[96 + 8 * i + 1], w[96 + 8 * i + 2]
        bits = com * (2 * 640 // 5) * 64
        l = re.search(r"^JCTP3_SOAK_RX die=B lane=%d ch=(\d+) core=(\d+) commit=(\d+) crc=(\d+) crc_per_commit=(\S+) "
                      r"ber_est=(\S+) " % i, out, re.M)
        assert l, out
        assert int(l.group(1)) == (0, 2, 4, 6)[i] and int(l.group(3)) == com and int(l.group(4)) == crc
        assert l.group(5) == ("%.3g" % (crc / com)) and l.group(6) == ("%.3g" % (crc / bits))
    assert re.search(r"^JCTP3_SOAK_EXHIST die=A lt1us=100 lt4us=200 lt16us=300 lt64us=400 lt256us=500 lt1024us=0 "
                     r"lt10000us=0 ge10000us=0 max_us=", out, re.M), out
    j = json.load(open(js))
    assert j["verdict"] == "pass" and j["runs"] == 1 and j["totals"]["B"]["rx"][3]["crc"] == w[96 + 24 + 1]


def test_soak_runs_repeat_with_fresh_epochs_until_the_duration(rig, tmp_path):
    r = rig(pages=("soak", "soak"))
    js = str(tmp_path / "s.json")
    rc, out = r.run(*soak_args("--duration-s", "0.5", "--json", js))
    j = json.load(open(js))
    assert rc == 0 and j["runs"] >= 2, out
    assert all(j["epochs"][k] != j["epochs"][k + 1] for k in range(len(j["epochs"]) - 1))
    assert j["totals"]["A"]["rx"][0]["commit"] == j["runs"] * S.load_fixture("page_soak_d0.json")[98]


@pytest.mark.parametrize("case", ["bad_payload", "fatal", "short", "peer_tx"])
def test_soak_refusals(rig, case):
    r = rig(pages=("soak", "soak"))
    p = r.pages["B"]
    if case == "bad_payload":
        p.page_fixture["20"] = 1                    # c_soak_bad
        p.page_fixture = {int(k): v for k, v in p.page_fixture.items()}
    elif case == "fatal":
        p.sched.append((0, ["fatal"], 0, None))
        orig = p.do_start

        def start_then_fatal():
            orig(); p.tick_ids(0)
        p.do_start = start_then_fatal
    elif case == "short":
        p.n_exch = 127                              # the model's soak counts one exchange short
    elif case == "peer_tx":
        orig = p.do_start

        def start_short_tx():
            orig(); p.cp[21] -= 1
        p.do_start = start_short_tx
    rc, out = r.run(*soak_args())
    l = last(out, "JCTP3_SOAK_FAIL")
    assert rc == 1 and l, out
    assert {"bad_payload": "c_soak_bad 1", "fatal": "fatal", "short": "positions x (N_EXCH+1)",
            "peer_tx": "!= die B c_soak_tx"}[case] in l, l
    assert not last(out, "JCTP3_SOAK_PASS")


def test_soak_refuses_before_writing_on_a_dead_lane_or_a_latched_overflow(rig):
    r = rig(pages=("soak", "soak"))
    r.pages["A"].dead = 1 << 6                      # role 0 RX lane 0 is core 6
    rc, out = r.run(*soak_args())
    assert rc == 1 and "rx0(ch12,core6)" in (last(out, "JCTP3_SOAK_FAIL") or ""), out
    assert "nothing was written" in last(out, "JCTP3_SOAK_FAIL")
    assert all(n == "CP_ADDR" for n, v in r.writes()), r.writes()
    r2 = rig(pages=("soak", "soak"))
    r2.pages["B"].ovf = 0x01
    rc, out = r2.run(*soak_args())
    assert rc == 1 and "overflow latched on cores 0x1" in (last(out, "JCTP3_SOAK_FAIL") or ""), out
    assert all(n == "CP_ADDR" for n, v in r2.writes())


def test_soak_refuses_while_a_token_loop_runs(rig):
    r = rig(pages=("soak", "soak"), tok_status={"B": 1})
    rc, out = r.run(*soak_args())
    assert rc == 1 and "token loop is RUNNING" in (last(out, "JCTP3_SOAK_FAIL") or ""), out
    assert r.writes() == []


@pytest.mark.parametrize("mode", ["lost", "ran"])
def test_soak_start_window_unknown_is_judged_by_the_latched_epoch(rig, mode):
    r = rig(pages=("soak", "soak"))
    r.pages["A"].ctrl_fail = mode
    rc, out = r.run(*soak_args())
    if mode == "ran":
        assert rc == 0 and "read-back shows it landed" in out and last(out, "JCTP3_SOAK_PASS"), out
    else:
        assert rc == 1 and "does not show it landed" in (last(out, "JCTP3_SOAK_FAIL") or ""), out
    starts = [c for c in r.px.calls if c[0] == "A" and c[1] == "wr32" and c[2] == 0x30008 and c[3] & 1]
    assert len(starts) == 1, "a START pulse was retried: %s" % starts


def test_soak_holds_and_pulses_core_resets(rig, tmp_path):
    r = rig(pages=("soak", "soak"))
    r.pages["A"].soak_polls = r.pages["B"].soak_polls = 40
    rc, out = r.run(*soak_args("--no-link-preflight", "--core-rst", "A=0xF0", "--pulse-core", "B=0x01@0+0.01"))
    assert rc == 0, out
    assert ("CORE_RST", 0xF0) in r.writes("A")
    b = [v for n, v in r.writes("B") if n == "CORE_RST"]
    assert b == [0, 1, 0], b                        # configure 0, held, released
    assert r.pages["B"].core_rst == 0 and r.pages["A"].core_rst == 0xF0


# ---- --mask-at (S2: lanes out of a running soak, through CORE_RST because TX_EN/RX_EN are latched)
MASK_AT = ("--mask-at", "A:ab=0x7,ba=0xE@0.1", "--mask-at", "B:ab=0xB@0.25")


def mask_at_expect(m):
    """{die: {(dir, lane, core)}} the two events must take down, from the RTL's channel generics
    (rtl_map), never from jc_tp3's tables: A is role 0 (ab = its TX, ba = its RX), B role 1."""
    ch = m["chan"]
    return {"A": {("tx", 3, ch["TX_CH0"][3] // 2), ("rx", 0, ch["RX_CH0"][0] // 2)},
            "B": {("rx", 2, ch["RX_CH1"][2] // 2)}}


def mask_at_problems(r, rc, out, js):
    """Everything wrong with a --mask-at run (MASK_AT) over the sim; [] when right."""
    bad = []
    if rc != 0 or not last(out, "JCTP3_SOAK_PASS"):
        bad.append("not a pass: %s" % (last(out, "JCTP3_SOAK_FAIL") or out[-300:]))
    want = mask_at_expect(r.m)
    for n, p in r.pages.items():
        downs = {(d, i, c) for pl, done, k, d, i, c in p.lane_events if k == "down"}
        if downs != want[n]:
            bad.append("die %s lanes taken down %s, want %s" % (n, sorted(downs), sorted(want[n])))
        if any(done or pl == 0 for pl, done, k, d, i, c in p.lane_events if k == "down"):
            bad.append("die %s: a lane went down outside the running soak: %s" % (n, p.lane_events))
        if {(d, i, c) for pl, done, k, d, i, c in p.lane_events if k == "up"} != want[n]:
            bad.append("die %s: lanes not released at the run's end: %s" % (n, p.lane_events))
        if p.core_rst != 0:
            bad.append("die %s left CORE_RST %#x" % (n, p.core_rst))
        st = [j for j, (op, nm, v) in enumerate(p.log) if op == "wr" and nm == "CTRL" and v & 1]
        late = [(nm, v) for op, nm, v in p.log[st[-1]:] if op == "wr" and nm in ("TX_EN", "RX_EN")] if st else []
        if late:
            bad.append("die %s: TX_EN/RX_EN written while running (latched, a no-op): %s" % (n, late))
    try:
        j = json.load(open(js))
    except (OSError, ValueError) as e:
        return bad + ["no json: %s" % e]
    ev = j.get("mask_events", [])
    if [(e["die"], e["at_s"]) for e in ev] != [("A", 0.1), ("B", 0.25)]:
        bad.append("json events %s" % [(e["die"], e["at_s"]) for e in ev])
        return bad
    a, b = ev
    if not (a["t_write_s"] >= 0.1 and b["t_write_s"] >= 0.25 and b["t_write_s"] > a["t_write_s"]):
        bad.append("event times %s %s" % (a["t_write_s"], b["t_write_s"]))
    if (a["old"], a["new"], b["old"], b["new"]) != (dict(ab=0xF, ba=0xF), dict(ab=0x7, ba=0xE),
                                                    dict(ab=0xF, ba=0xF), dict(ab=0xB, ba=0xF)):
        bad.append("json masks %s" % [(e["old"], e["new"]) for e in ev])
    for e in ev:
        cr = sum(1 << c for d, i, c in want[e["die"]])
        if (e["core_rst_old"], e["core_rst_new"]) != (0, cr):
            bad.append("die %s core_rst %#x->%#x, want 0->%#x" % (e["die"], e["core_rst_old"], e["core_rst_new"], cr))
        bf, af = e["before"][e["die"]], e["after"][e["die"]]
        if (bf["link"]["core_rst"], af["link"]["core_rst"]) != (0, cr) or set(e["before"]) != {"A", "B"} \
                or "page" not in af or set(e["after"]) != {"A", "B"}:
            bad.append("die %s snapshots before/after do not bracket the write" % e["die"])
    lines = [l for l in out.splitlines() if l.startswith("JCTP3_SOAK_MASK ")]
    if len(lines) != 2 or "die=A" not in lines[0] or "ab=0xf->0x7 ba=0xf->0xe" not in lines[0]:
        bad.append("JCTP3_SOAK_MASK lines %s" % lines)
    return bad


def _mask_run(r, tmp_path, tool=None):
    for p in r.pages.values():
        p.soak_polls = 400                          # ~0.8 s of polling: the events land mid-run
    js = str(tmp_path / "mask.json")
    rc, out = r.run(*soak_args("--poll-s", "0.002", "--json", js, *MASK_AT), tool=tool)
    return mask_at_problems(r, rc, out, js), out


def test_soak_mask_at_takes_the_named_lanes_down_mid_run_and_records_it(rig, tmp_path):
    r = rig(pages=("soak", "soak"))
    bad, out = _mask_run(r, tmp_path)
    assert bad == [], "\n".join(bad) + "\n" + out


# Teeth: the same check on mutants of the TOOL (its MUT:MA lines): the rewrite dropped, applied to
# the other die, or done the way the brief first proposed (TX_EN/RX_EN mid-run, which the RTL
# latches at START and the sim models so).
MASK_MUTANTS = {
    "dropped": ('tp.wr_check("CORE_RST", cr_new, 0xFF); cur[n] = cr_new            # MUT:MA1',
                'cur[n] = cr_new'),
    "wrong_die": ('tp = tpby[n]                                                      # MUT:MA2',
                  'tp = tpby[[t.name for t in tps if t.name != n][0]]'),
    "tx_en_mid_run": ('tp.wr_check("CORE_RST", cr_new, 0xFF); cur[n] = cr_new            # MUT:MA1',
                      'tp.wr_check("TX_EN", mst[n]["ab"] if roles[n] == 0 else mst[n]["ba"], 0xFF); '
                      'tp.wr_check("RX_EN", mst[n]["ba"] if roles[n] == 0 else mst[n]["ab"], 0xFF); cur[n] = cr_new'),
}


@pytest.mark.parametrize("mut", sorted(MASK_MUTANTS))
def test_tooth_mask_at_mutants_fail(rig, tmp_path, mut):
    old, new = MASK_MUTANTS[mut]
    src = open(TOOL).read()
    assert src.count(old) == 1, "mutation anchor %s gone" % mut
    mp = tmp_path / ("jc_tp3_%s.py" % mut)
    mp.write_text(src.replace(old, new))
    r = rig(pages=("soak", "soak"))
    bad, out = _mask_run(r, tmp_path, tool=str(mp))
    assert bad, "mutant %s survived:\n%s" % (mut, out)


@pytest.mark.parametrize("spec", ["A:ab=0x7", "A=0x7@1", "C:ab=0x7@1", "A:ab=0x7,ab=0x3@1", "A:xx=1@1",
                                  "A:ab=0x7@", "A:ab=0x7@-1", "A:@1", "A:ab=0x1F@1", "A:ab=0xF@1",
                                  "A:ab=0x0@1", "A:ab=0x7,ba=0x7@1x"])
def test_soak_mask_at_bad_syntax_is_refused_before_anything_is_written(rig, spec):
    r = rig(pages=("soak", "soak"))
    rc, out = r.run(*soak_args("--mask-at", spec))
    l = last(out, "JCTP3_SOAK_FAIL") or ""
    assert rc == 1 and "--mask-at" in l, out
    assert r.writes() == []


def test_soak_mask_at_refuses_a_direction_left_with_no_lane_across_both_dies(rig):
    r = rig(pages=("soak", "soak"))
    rc, out = r.run(*soak_args("--mask-at", "A:ab=0x3@1", "--mask-at", "B:ab=0xC@2"))
    assert rc == 1 and "leaves direction ab with no lane" in (last(out, "JCTP3_SOAK_FAIL") or ""), out
    assert r.writes() == []
    # a later event restoring lanes makes the same removal legal (cumulative, in time order)
    rc, out = r.run(*soak_args("--mask-at", "A:ab=0x3@1", "--mask-at", "A:ab=0xF@1.5",
                               "--mask-at", "B:ab=0xC@2", "--run-timeout-s", "0.01"))
    assert "leaves direction" not in out


def test_soak_mask_at_fails_a_run_that_ends_before_the_event(rig):
    r = rig(pages=("soak", "soak"))
    rc, out = r.run(*soak_args("--mask-at", "A:ab=0x7@30"))
    assert rc == 1 and "not reached" in (last(out, "JCTP3_SOAK_FAIL") or ""), out
    assert r.pages["A"].lane_events == [] and r.pages["A"].core_rst == 0


def test_soak_writes_txpol_only_for_the_named_die(rig):
    r = rig(pages=("soak", "soak"))
    r.pages["A"].txpol = 0x10                       # e.g. a relink --txpol: left as it is
    rc, out = r.run(*soak_args("--txpol", "B=0x24"))
    assert rc == 0, out
    assert [v for n, v in r.writes("A") if n == "TXPOL"] == []
    assert [v for n, v in r.writes("B") if n == "TXPOL"] == [0x24]
    assert r.pages["B"].txpol == 0x24 and r.pages["A"].txpol == 0x10
    rc, out = r.run(*soak_args("--txpol", "B=0x100"))
    assert rc == 1 and "bad --txpol" in (last(out, "JCTP3_SOAK_FAIL") or ""), out


def test_relink_txpol_is_written_before_the_reset(rig):
    r = rig()
    rc, out = r.run("relink", "--die", "A", "--all", "--txpol", "A=0x81", "--time-scale", "0", "--wait-s", "1")
    assert rc == 0, out
    w = [n for n, _ in r.writes("A")]
    assert w[0] == "TXPOL" and w[1:] == ["CTRL"] * 3, w
    assert r.pages["A"].txpol == 0x81
    rc, out = r.run("relink", "--die", "A", "--all", "--txpol", "C=1", "--time-scale", "0")
    assert rc == 1 and "nothing was written" in (last(out, "JCTP3_RELINK_FAIL") or ""), out


def test_relink_all_brings_dead_lanes_back(rig):
    r = rig()
    r.pages["B"].role = 1
    r.pages["A"].dead = r.pages["B"].dead = 0xFF
    rc, out = r.run("relink", "--die", "A", "--die2", "B", "--all", "--time-scale", "0", "--wait-s", "1")
    assert rc == 0 and last(out, "JCTP3_RELINK_DONE"), out
    ctrl = [v for n, v in r.writes("A") if n == "CTRL"]
    assert ctrl == [0xC, 0x4, 0x0], ctrl            # LINK_RST|PMA_INIT, LINK_RST, released


def test_relink_all_keeps_soak(rig):
    r = rig()
    r.pages["A"].soak = 1
    rc, out = r.run("relink", "--die", "A", "--all", "--time-scale", "0", "--wait-s", "1")
    assert rc == 0, out
    assert [v for n, v in r.writes("A") if n == "CTRL"] == [0xE, 0x6, 0x2]


def test_relink_cores_pulses_only_those_and_fails_if_the_lane_stays_down(rig):
    r = rig()
    r.pages["A"].dead = 1 << 1
    rc, out = r.run("relink", "--die", "A", "--cores", "0x2", "--hold-s", "0", "--wait-s", "1")
    assert rc == 0 and last(out, "JCTP3_RELINK_DONE cores 0x2"), out
    assert [v for n, v in r.writes("A") if n == "CORE_RST"] == [0x2, 0x0]
    r2 = rig()
    r2.pages["A"].dead = 1 << 2                     # core 2 dead, but core 1 is reset: no help
    rc, out = r2.run("relink", "--die", "A", "--cores", "0x2", "--hold-s", "0", "--wait-s", "0.5")
    assert rc == 1 and "tx2(ch4,core2)" in (last(out, "JCTP3_RELINK_FAIL") or ""), out


def test_relink_hold_and_release(rig):
    r = rig()
    rc, out = r.run("relink", "--die", "A", "--cores", "0xF0", "--hold")
    assert rc == 0 and last(out, "JCTP3_RELINK_HELD"), out
    assert r.pages["A"].core_rst == 0xF0 and T.decode_link(r.pages["A"].link())["core_rst"] == 0xF0
    rc, out = r.run("relink", "--die", "A", "--cores", "0xF0", "--release", "--wait-s", "1")
    assert rc == 0 and r.pages["A"].core_rst == 0, out


def test_relink_refused_while_the_token_loop_runs(rig):
    r = rig(tok_status={"A": 1})
    rc, out = r.run("relink", "--die", "A", "--all", "--time-scale", "0")
    assert rc == 1 and "token loop is RUNNING" in (last(out, "JCTP3_RELINK_FAIL") or ""), out
    assert r.writes() == []
    rc, out = r.run("relink", "--die", "A", "--all", "--time-scale", "0", "--force", "--wait-s", "1")
    assert rc == 0, out


def test_no_page_is_named(rig):
    r = rig()
    r.pages["B"].m = dict(r.pages["B"].m, id=0)
    rc, out = r.run("status", "--die", "B")
    assert rc == 1 and "die B has no TP3 page" in (last(out, "JCTP3_STATUS_BAD") or ""), out
    rc, out = r.run(*soak_args())
    assert rc == 1 and "no TP3 link page" in (last(out, "JCTP3_SOAK_FAIL") or ""), out


# ---------------------------------------------------------------- jccard_tp3h

def test_page_addrs_reads_the_falls_last_and_the_diag_only_on_version_2():
    a2, a1 = T.page_addrs(4, 4), T.page_addrs(4, 4, version=1)
    fa = T.falls_addrs(4, 4)
    assert a2[-len(fa):] == fa and a1[-len(fa):] == fa
    assert all(a in a2[:-len(fa)] for a in fa)                 # read twice: once in place, once last
    for a in fa:
        assert max(i for i, x in enumerate(a2) if x == a) > max(i for i, x in enumerate(a2) if 160 <= x < 192)
    assert 23 in a2 and 23 not in a1
    assert [x for x in a2 if x >= 224] == list(range(224, 256))
    assert not any(x >= 224 for x in a1)


class _SkewTp:
    """A page read while the link keeps dropping: every read is one tick; RX lane falls = ticks so far,
    and the down histogram (bin 0) holds every fall but the one still open."""
    def __init__(s):
        s.t = 0

    def page(s, addrs):
        w = {}
        for a in addrs:
            s.t += 1
            if 96 <= a < 128 and (a - 96) % 8 == 0:
                w[a] = s.t
            elif 160 <= a < 192 and (a - 160) % 8 == 0:
                w[a] = s.t - 1
            else:
                w[a] = 0
        return w


def test_the_read_skew_fix_makes_open_non_negative_and_the_old_order_fails():
    # the fix: falls read again after the bins, so falls >= binned on the same snapshot
    d = T.decode_page(_SkewTp().page(T.page_addrs(4, 4)), 4, 4, 125, role=0, version=2)
    assert all(e["open"] >= 0 for e in d["rx_lanes"]), [e["open"] for e in d["rx_lanes"]]
    # teeth: the pre-tp3h order (falls read once, before the bins) shows binned > falls
    old = T.page_addrs(4, 4, version=1)[:-len(T.falls_addrs(4, 4))]
    d = T.decode_page(_SkewTp().page(old), 4, 4, 125, role=0, version=1)
    assert all(e["open"] < 0 for e in d["rx_lanes"])


def test_decode_page_version_2_reads_the_diagnostics_and_locks():
    w = {23: (0x2 << 0) | (0xD << 8) | (1 << 17)}
    for k in range(8):
        for j in range(4):
            w[224 + 4 * k + j] = 1000 * k + j
    d = T.decode_page(w, 4, 4, 125, role=0, version=2)
    assert d["locks"] == dict(qpll_fell=0x2, qpll_lvl=0xD, gtg_fell=0, gtg_lvl=1)
    assert d["rx_diag"][6] == dict(core=6, hard_err=6000, lane_up_falls=6001, soft_err_cycles=6002, rxbuf_err=6003)
    # role 0 RX lane 0 is channel 12 = core 6
    assert d["rx_lanes"][0]["core"] == 6 and d["rx_lanes"][0]["diag"]["lane_up_falls"] == 6001
    assert "rx_diag" not in T.decode_page(w, 4, 4, 125, role=0, version=1)


def test_decode_page_version_3_reads_the_link_diag_at_its_rtl_address():
    # every LINK DIAG word at the address the RTL's counter page decode gives its signal
    m = S.rtl_map()
    addr = {sig: a for a, sig in m["cp_words"].items()}
    w = {addr[sig]: 1000 + i for i, sig in enumerate(CPW3_SIG.values())}
    for i in range(4):
        w[32 + 8 * i + 6] = 70 + i                                  # TX lane i field 6
        w[32 + 8 * i + 2] = 5                                       # resent
    d = T.decode_page(w, 4, 4, 125, role=0, version=3)
    for i, (n, sig) in enumerate(CPW3_SIG.items()):
        assert d["link_diag"][n] == 1000 + i, n
    assert d["link_diag"]["rxdn_max_us"] == round(w[addr["k_rxom"]] / 125, 3)
    assert [e["dn_edges"] for e in d["tx_lanes"]] == [70, 71, 72, 73]
    assert "link_diag" not in T.decode_page(w, 4, 4, 125, role=0, version=2)
    assert "dn_edges" not in T.decode_page(w, 4, 4, 125, role=0, version=2)["tx_lanes"][0]
    a3, a2 = T.page_addrs(4, 4, version=3), T.page_addrs(4, 4, version=2)
    assert set(a3) - set(a2) == set(T.CP_WORD3.values()) | {32 + 8 * i + 6 for i in range(4)}


def test_tooth_link_diag_word_moved_in_the_tool_fails(monkeypatch):
    monkeypatch.setitem(T.CP_WORD3, "rs_reup", 154)
    assert any("counter words" in b for b in compare(T, S.rtl_map()))


def test_status_prints_the_link_diag_on_version_3(rig):
    r = rig()
    rc, out = r.run("status", "--die", "A")
    assert rc == 0, out
    assert re.search(r"^JCTP3_OUTAGE die=A rxdn_n=\d+ rxdn_cyc=\d+ ", out, re.M), out
    assert re.search(r"^JCTP3_RESEND die=A resent=\d+ rto=\d+ failover=\d+ reup=\d+ txdrop=\d+ unattributed=-?\d+$",
                     out, re.M), out
    assert re.search(r"^JCTP3_DNEDGE die=A lane0=\d+ lane1=\d+ lane2=\d+ lane3=\d+$", out, re.M), out


def test_status_prints_the_diagnostics_and_refuses_a_qpll_low(rig):
    r = rig()
    r.pages["A"].page_fixture = dict(r.pages["A"].page_fixture)
    rc, out = r.run("status", "--die", "A")
    assert rc == 0, out
    assert len(re.findall(r"^JCTP3_RXDIAG die=A core=\d ", out, re.M)) == 8
    assert re.search(r"^JCTP3_LOCKS die=A qpll_lvl=0xf qpll_fell=0x0 gtg_lvl=1 gtg_fell=0$", out, re.M), out
    assert re.search(r"^JCTP3_RX die=A lane=0 ch=12 core=6 falls=\d+ binned=\d+ open=-?\d+ ", out, re.M), out
    r.pages["A"].qpll_lvl = 0xB
    rc, out = r.run("status", "--die", "A")
    assert rc == 1 and "QPLL unlocked on quads 0x4" in (last(out, "JCTP3_STATUS_BAD") or ""), out


def test_gt_reads_writes_one_core_and_asks_for_a_relink_on_rxlpmen(rig):
    r = rig()
    rc, out = r.run("gt", "--die", "A")
    assert rc == 0 and len(re.findall(r"^JCTP3_GT die=A core=\d ch=\d+ txdiff=24 txpre=0 txpost=0 rxlpmen=0 ", out, re.M)) == 8, out
    assert r.writes() == []
    rc, out = r.run("gt", "--die", "A", "--cores", "0x8", "--txdiff", "20", "--txpost", "3")
    assert rc == 0 and "JCTP3_GT_NEEDS_RELINK" not in out, out
    assert r.pages["A"].gt[3] == 20 | (3 << 16) and r.pages["A"].gt[2] == 0x18 and r.pages["B"].gt[3] == 0x18
    assert r.writes("A") == [("GT3", 20 | (3 << 16))]
    rc, out = r.run("gt", "--die", "A", "--die2", "B", "--rxlpmen", "1")
    assert rc == 0 and last(out, "JCTP3_GT_NEEDS_RELINK"), out
    assert all(g >> 24 & 1 for p in r.pages.values() for g in p.gt)
    assert r.pages["A"].gt[3] == 20 | (3 << 16) | (1 << 24)                 # other fields kept


def test_gt_refused_on_a_version_1_page_and_while_running(rig):
    r = rig()
    r.pages["A"].m = dict(r.pages["A"].m, id=0x54503301)
    rc, out = r.run("gt", "--die", "A", "--txdiff", "20")
    assert rc == 1 and "needs version 2" in (last(out, "JCTP3_GT_FAIL") or ""), out
    assert r.writes() == []
    # a version 1 page still reads (status), without the diagnostics
    rc, out = r.run("status", "--die", "A")
    assert rc == 0 and "JCTP3_RXDIAG" not in out, out
    r2 = rig(tok_status={"B": 1})
    rc, out = r2.run("gt", "--die", "B", "--txdiff", "20")
    assert rc == 1 and "RUNNING" in (last(out, "JCTP3_GT_FAIL") or ""), out
    assert r2.writes() == []


def test_soak_sums_the_diagnostics_per_core(rig, tmp_path):
    r = rig(pages=("soak", "soak"))
    for p in r.pages.values():
        p.page_fixture = dict(p.page_fixture, **{str(224 + 4 * 6 + 1): 5, str(224 + 4 * 7): 2})
    rc, out = r.run(*soak_args(), "--duration-s", "0", "--json", str(tmp_path / "s.json"))
    assert rc == 0, out
    assert re.search(r"^JCTP3_SOAK_RXDIAG die=A core=6 ch=12 hard_err=0 lane_up_falls=5 ", out, re.M), out
    assert re.search(r"^JCTP3_SOAK_RXDIAG die=B core=7 ch=14 hard_err=2 ", out, re.M), out
    assert re.search(r"^JCTP3_SOAK_LOCKS die=A qpll_fell_any_run=0x0 gtg_fell_any_run=0$", out, re.M), out


def test_down_histogram_edges_follow_the_page_version():
    # 2026-12-10: version 4 (0x54503304) bins RX downs at 50, 250, 500, 750, 1000, 1800, 2600 us;
    # versions 1-3 at 1 us .. 100 ms.  The same raw words decode under the version's own names.
    w = {T.CP_DNH + b: 10 + b for b in range(8)}
    for ver, edges in ((3, T.DN_EDGES_V3), (4, T.DN_EDGES)):
        d = T.decode_page(w, 4, 4, 125, role=0, version=ver)
        h = d["rx_lanes"][0]["dn_hist"]
        assert list(h) == T.bin_names(edges), (ver, list(h))
        assert [h[b] for b in T.bin_names(edges)] == [10 + b for b in range(8)]
    assert T.dn_edges(4) == (50, 250, 500, 750, 1000, 1800, 2600)
    assert T.dn_edges(3) == (1, 4, 16, 100, 1000, 10000, 100000)
    assert T.ID_VERSIONS[0x54503304] == 4 and T.ID_MAGIC == 0x54503304
