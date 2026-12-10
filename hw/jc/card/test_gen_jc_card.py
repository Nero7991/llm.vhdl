"""hw/jc/card/test_gen_jc_card.py -- structural checks over the GENERATED Jungle Cat
card block design (hw/jc/card/jc_card_bd.tcl, jc_card.xdc, jc_card_top.vhd).

Pure Python over the committed generated text; no Vivado.  Run:
    python3 -m pytest hw/jc/card/test_gen_jc_card.py -q

What these checks are NOT: evidence that the BD validates, synthesises or computes.
They pin the wiring the generator promises (one clock net, the SAXI map, no XDMA, the
BSCAN chains) so a regeneration that breaks one of those fails here, in seconds,
instead of in a --bd-only run.
"""
import getpass
import os
import re
import socket
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
TCL = os.path.join(HERE, "jc_card_bd.tcl")
XDC = os.path.join(HERE, "jc_card.xdc")
TOP = os.path.join(HERE, "jc_card_top.vhd")
LOADER_XDC = os.path.join(REPO, "hw", "jc", "loader", "jc_loader.xdc")
sys.path.insert(0, os.path.join(REPO, "hw", "jc", "link"))


def _import_clean(name, path):
    """Import a generator as a module with no FK33_* in the environment and no
    argv flags, so its module-level code takes the documented defaults."""
    saved_env = {k: v for k, v in os.environ.items() if k.startswith("FK33_")}
    saved_argv = sys.argv
    for k in saved_env:
        del os.environ[k]
    sys.argv = [path]
    sys.path.insert(0, os.path.dirname(path))
    try:
        __import__(name)
        return sys.modules[name]
    finally:
        sys.path.pop(0)
        sys.argv = saved_argv
        os.environ.update(saved_env)


P = _import_clean("gen_pcieep", os.path.join(REPO, "hw", "fk33", "gen_pcieep.py"))
G = _import_clean("gen_jc_card", os.path.join(HERE, "gen_jc_card.py"))


def _read(p):
    with open(p) as f:
        return f.read()


def _code_lines(text, comment="#"):
    """Non-comment lines, with Tcl backslash-newline continuations joined."""
    out, cur = [], ""
    for l in text.splitlines():
        if not cur and (not l.strip() or l.lstrip().startswith(comment)):
            continue
        if l.endswith("\\"):
            cur += l[:-1] + " "
            continue
        out.append(cur + l)
        cur = ""
    if cur:
        out.append(cur)
    return out


_EP = re.compile(r"\[get_bd_(?:pins|ports)\s+([^\]\s]+)\s*\]")
# an interface endpoint may carry one nested Tcl command, e.g. axil2eng/[format M%02d_AXI $n]
_IEP = re.compile(r"\[get_bd_intf_(?:pins|ports)\s+((?:[^\[\]\s]|\[[^\]]*\])+)\s*\]")


def _nets(text):
    """Union-find over every connect_bd_net line (any number of endpoints)."""
    parent = {}

    def find(x):
        parent.setdefault(x, x)
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    for l in _code_lines(text):
        if "connect_bd_net" not in l:
            continue
        eps = _EP.findall(l)
        assert len(eps) >= 2, "connect_bd_net with <2 endpoints: %r" % l
        for e in eps[1:]:
            parent[find(eps[0])] = find(e)
    groups = {}
    for x in list(parent):
        groups.setdefault(find(x), set()).add(x)
    return list(groups.values())


def _net_of(nets, ep):
    for n in nets:
        if ep in n:
            return n
    return set()


def _intf_nets(text):
    out = []
    for l in _code_lines(text):
        if "connect_bd_intf_net" in l:
            eps = _IEP.findall(l)
            assert len(eps) == 2, l
            out.append(tuple(eps))
    return out


@pytest.fixture(scope="module")
def tcl():
    return _read(TCL)


# ---- the SAXI-to-master map, from gen_pcieep.py's own tables ------------------------
def expected_saxi_map():
    m = {0: "%s/%s" % (G.LOADER_CELL, G.LOADER_INTF), 16: "%s/M00_AXI" % G.HBM_SC_CELL}
    for i, port in enumerate(P.ENG_PORT_MAP):
        m[port] = "%s/m%02d_axi" % (P.ENG_CELL, i)
    for k, port in enumerate(P.CARD_SAXI):
        m[port] = "%s/m%d" % (P.GRANT_CELL, k)
    return m


def test_saxi_map_matches_gen_pcieep(tcl):
    exp = expected_saxi_map()
    assert sorted(exp) == list(range(32)), "the expected map itself must cover 0..31"
    got = {}
    for a, b in _intf_nets(tcl):
        for src, dst in ((a, b), (b, a)):
            mm = re.fullmatch(r"hbm/SAXI_(\d\d)", dst)
            if mm:
                n = int(mm.group(1))
                assert n not in got, "SAXI_%02d connected twice" % n
                got[n] = src
    assert got == exp


def test_every_saxi_enabled(tcl):
    for n in range(32):
        assert re.search(r"CONFIG\.USER_SAXI_%02d \{true\}" % n, tcl), "SAXI_%02d" % n
    assert not re.search(r"CONFIG\.USER_SAXI_\d\d \{false\}", tcl)


def test_smartconnect_feeds_saxi16(tcl):
    nets = set(_intf_nets(tcl))
    assert ("jtag_hbm/M_AXI", "%s/S00_AXI" % G.HBM_SC_CELL) in nets
    assert ("%s/%s" % (G.CTL_CELL, G.CTL_MEM_INTF), "%s/S01_AXI" % G.HBM_SC_CELL) in nets


# ---- one clock --------------------------------------------------------------------
def test_one_core_clock_net(tcl):
    nets = _net_of(_nets(tcl), G.CORE_CLK)
    aclks = ["hbm/AXI_%02d_ACLK" % n for n in range(32)]
    for p in aclks:
        assert p in nets, "%s is not on %s" % (p, G.CORE_CLK)
    for p in ("%s/core_clk" % P.ENG_CELL, "%s/hbm_aclk" % P.ENG_CELL,
              "%s/clk" % P.CARD_CELL, "%s/clk" % P.GRANT_CELL, "%s/clk" % P.SEAM_CELL,
              "%s/aclk" % G.LOADER_CELL, "%s/%s" % (G.CTL_CELL, G.CTL_CLK),
              "jtag_hbm/aclk", "%s/aclk" % G.HBM_SC_CELL, "axil2eng/aclk", "engctl/aclk"):
        assert p in nets, "%s is not on %s" % (p, G.CORE_CLK)
    # nothing on that net comes from another clock source
    others = [e for e in nets if e.startswith("clk_wiz_0/") and e != G.CORE_CLK]
    assert others == []
    # every hbm/AXI_nn_ACLK appears in exactly one connect line
    for p in aclks:
        n = sum(1 for l in _code_lines(tcl)
                if "connect_bd_net" in l and p in _EP.findall(l))
        assert n == 1, "%s connected %d times" % (p, n)


def test_user_axi_clk_config_is_core(tcl):
    for k in ("USER_AXI_INPUT_CLK_FREQ", "USER_AXI_INPUT_CLK1_FREQ"):
        vals = re.findall(r"CONFIG\.%s \{(\d+)\}" % k, tcl)
        assert vals == [str(G.CLK_CORE_DEFAULT)], (k, vals)
    sel = dict(re.findall(r"CONFIG\.(USER_CLK_SEL_LIST[01]) \{(AXI_\d\d_ACLK)\}", tcl))
    assert sel == {"USER_CLK_SEL_LIST0": "AXI_00_ACLK", "USER_CLK_SEL_LIST1": "AXI_16_ACLK"}


def test_no_clock_converter_and_single_clock_interconnects(tcl):
    code = "\n".join(_code_lines(tcl))
    assert "axi_clock_converter" not in code
    assert not re.search(r"/aclk[12]\]", code), "a second smartconnect clock is wired"
    for m in re.finditer(r"CONFIG\.NUM_CLKS \{(\d+)\}", code):
        assert m.group(1) == "1"


# ---- no PCIe ------------------------------------------------------------------------
def test_no_xdma_or_pcie(tcl):
    code = "\n".join(_code_lines(tcl)).lower()
    assert "xdma" not in code
    assert "pcie" not in code
    assert not re.search(r"create_bd_cell[^\n]*\bxdma\b", tcl)


# ---- the card cells, with the FK33 connections ---------------------------------------
def test_card_cells_and_seam_connections(tcl):
    for ref, cell in (("fk33_engine", P.ENG_CELL), ("fk33_seam", P.SEAM_CELL),
                      ("fk33_card", P.CARD_CELL), ("fk33_bc_grant", P.GRANT_CELL),
                      ("jc_loader_top", G.LOADER_CELL), (G.CTL_MODULE, G.CTL_CELL)):
        n = len(re.findall(r"^create_bd_cell -type module -reference %s %s$"
                           % (ref, cell), tcl, re.M))
        assert n == 1, (ref, cell, n)
    nets = _nets(tcl)
    pairs = ([("%s/%s" % (P.SEAM_CELL, s), "%s/%s" % (P.CARD_CELL, c))
              for s, c in P.SEAM_FROM_CARD + P.SEAM_TO_CARD]
             + [("%s/%s" % (P.CARD_CELL, c), "%s/%s" % (P.ENG_CELL, e))
                for c, e in P.CARD_SEAM_TO_ENG + P.CARD_SEAM_FROM_ENG])
    for x, y in pairs:
        assert y in _net_of(nets, x), "%s -- %s not connected" % (x, y)


# ---- CLK_CORE_MHZ --------------------------------------------------------------------
def test_clk_core_in_clk_wiz_config(tcl):
    assert "CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {100.000}" in tcl
    assert "CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {200.000}" in tcl
    assert ("CONFIG.CLKOUT3_REQUESTED_OUT_FREQ {%.3f}" % G.CLK_CORE_DEFAULT) in tcl


def test_clk_core_parameter_reaches_clk_wiz_and_hbm():
    """Teeth for the one above: the parameter, not a literal, drives both."""
    t = "\n".join(G.clock_lines(175) + G.hbm_lines(175))
    assert "CONFIG.CLKOUT3_REQUESTED_OUT_FREQ {175.000}" in t
    assert "CONFIG.USER_AXI_INPUT_CLK_FREQ {175}" in t
    assert "CONFIG.USER_AXI_INPUT_CLK1_FREQ {175}" in t
    assert "{200.000}" in t          # HBM_REF_CLK stays 200
    assert "CONFIG.CLKOUT3_REQUESTED_OUT_FREQ {200.000}" not in t


def test_clk_core_refuses_bad_values():
    for bad in ("0", "49", "251", "200.5", "abc"):
        with pytest.raises(SystemExit):
            G.clk_core_mhz({"JC_CLK_CORE_MHZ": bad})
    assert G.clk_core_mhz({}) == 200
    assert G.clk_core_mhz({"JC_CLK_CORE_MHZ": "180"}) == 180


# ---- BSCAN census over the design the top elaborates ----------------------------------
_VHD_DIRS = ("rtl", "hw/jc/loader/rtl", "hw/jc/ctl/rtl", "hw/fk33/rtl")


def _strip_vhdl_comments(t):
    return re.sub(r"--[^\n]*", "", t)


def _entity_index():
    idx = {}
    for d in _VHD_DIRS:
        p = os.path.join(REPO, d)
        if not os.path.isdir(p):
            continue
        for f in sorted(os.listdir(p)):
            if f.endswith(".vhd"):
                t = _strip_vhdl_comments(_read(os.path.join(p, f)))
                for m in re.finditer(r"^\s*entity\s+(\w+)\s+is\b", t, re.M | re.I):
                    idx.setdefault(m.group(1).lower(), os.path.join(p, f))
    return idx


def _bscans(text):
    """[(chain)] for every BSCANE2 instance in VHDL text (default chain 1)."""
    out = []
    for m in re.finditer(r":\s*BSCANE2\b(.*?)\bport\s+map", text, re.I | re.S):
        g = re.search(r"JTAG_CHAIN\s*=>\s*(\d+)", m.group(1))
        out.append(int(g.group(1)) if g else 1)
    return out


def _census(tcl_text):
    idx = _entity_index()
    refs = re.findall(r"^create_bd_cell -type module -reference (\w+) \w+$", tcl_text, re.M)
    top = _strip_vhdl_comments(_read(TOP))
    chains, missing, seen = [], [], set()
    chains += [(c, "jc_card_top") for c in _bscans(top)]
    todo = [e.lower() for e in re.findall(r"entity\s+work\.(\w+)", top, re.I)]
    # the BD wrapper is a component instance in the top; its contents are the BD's
    # module references
    assert re.search(r":\s*%s_wrapper\b" % G.BD_NAME, top, re.I), "top does not instantiate the BD"
    todo += [r.lower() for r in refs]
    while todo:
        e = todo.pop()
        if e in seen:
            continue
        seen.add(e)
        f = idx.get(e)
        if f is None:
            missing.append(e)
            continue
        t = _strip_vhdl_comments(_read(f))
        chains += [(c, e) for c in _bscans(t)]
        todo += [x.lower() for x in re.findall(r"entity\s+work\.(\w+)", t, re.I)]
    return chains, missing


def test_bscan_census_chain4_is_the_loader_only(tcl):
    chains, _ = _census(tcl)
    four = [w for c, w in chains if c == 4]
    assert four == ["jc_frame_rx"], chains
    assert all(c in (3, 4) for c, _ in chains), chains


def test_top_instantiates_ctl_rx_once():
    top = _strip_vhdl_comments(_read(TOP))
    assert len(re.findall(r"entity\s+work\.%s\b" % G.CTL_RX_ENTITY, top, re.I)) == 1


def test_bscan_census_exactly_one_per_chain(tcl):
    chains, missing = _census(tcl)
    if G.CTL_RX_ENTITY in missing or G.CTL_MODULE.lower() in missing:
        pytest.skip("USER3 RTL not landed yet (%s): the chain-3 count cannot be "
                    "read from source" % ", ".join(m for m in missing
                                                  if m.startswith("jc_ctl")))
    assert sorted(c for c, _ in chains) == [3, 4], chains


# ---- xdc and top ports --------------------------------------------------------------
def test_xdc_carries_every_loader_pin_line():
    xdc = _code_lines(_read(XDC))
    for l in _code_lines(_read(LOADER_XDC)):
        assert l in xdc, "loader xdc line missing: %r" % l


def test_top_ports_match_xdc():
    top = _strip_vhdl_comments(_read(TOP))
    ent = re.search(r"entity\s+jc_card_top\s+is(.*?)end\s+entity", top, re.I | re.S).group(1)
    ports = set(re.findall(r"(\w+)\s*:\s*(?:in|out)\b", ent))
    xdc_ports = set(re.findall(r"get_ports\s+\{?([^\]\}]+)", _read(XDC)))
    xp = set()
    for s in xdc_ports:
        xp.update(s.split())
    # the GT serial pins and the refclk's N leg are placed by the GT / IBUFDS_GTE4 site
    gt_free = {n for n, _, _ in G.GT_TOP_PORTS if n != "gt_refclk_clk_p"}
    assert ports - gt_free == xp, (ports, xp)


# ---- GENSTAMP -----------------------------------------------------------------------
def _stamp_block(text, comment):
    lines = text.splitlines()
    i = next(k for k, l in enumerate(lines) if "GENSTAMP" in l)
    j = i
    while j < len(lines) and lines[j].startswith(comment):
        j += 1
    return "\n".join(lines[i:j])


@pytest.mark.parametrize("path,comment", [(TCL, "#"), (XDC, "#"), (TOP, "--")])
def test_genstamp_present_and_clean(path, comment):
    text = _read(path)
    assert "GENSTAMP" in text
    blk = _stamp_block(text, comment)
    assert "python3 hw/jc/card/gen_jc_card.py" in blk
    assert re.search(r"env\s+JC_CLK_CORE_MHZ\s+=", blk)
    assert not re.search(r"\d{4}-\d\d-\d\d[ T]\d\d:\d\d", blk), "timestamp in stamp"
    assert not re.search(r"\b\d\d:\d\d:\d\d\b", blk), "clock time in stamp"
    user, host = getpass.getuser(), socket.gethostname()
    assert user not in blk and host not in blk
    # no absolute path anywhere in the generated file, not only in the stamp
    assert not re.search(r"(?<![\w$])/(home|tmp|mnt|usr|opt|tools)/", text), \
        "absolute path in %s" % os.path.basename(path)
    assert user not in text and host not in text


# ==== fix round 1 (2026-10-07 review) ===================================================
SYSCLK_INTF_PORTS = {"sysclk_clk_p": "in", "sysclk_clk_n": "in"}   # make_bd_intf_pins_external


def _bd_ports(tcl_text):
    """{name: 'in'|'out'} for every BD external port the tcl creates."""
    ports = dict(SYSCLK_INTF_PORTS)
    assert "make_bd_intf_pins_external [get_bd_intf_pins sysclk_buf/CLK_IN_D]" in tcl_text
    # the Aurora GT interfaces made external and renamed: <port>_<member> in the wrapper
    # (the BD-only build reads the wrapper back against GT_TOP_PORTS, build_card.tcl)
    for intf, port, members in (("GT_DIFF_REFCLK1", "gt_refclk", ("clk_p", "clk_n")),
                                ("GT_SERIAL_TX", "gt_tx", ("txp", "txn")),
                                ("GT_SERIAL_RX", "gt_rx", ("rxp", "rxn"))):
        assert "make_bd_intf_pins_external [get_bd_intf_pins %s/%s]" % (G.AUR_CELL, intf) in tcl_text
        assert "set_property name %s [get_bd_intf_ports %s_0]" % (port, intf) in tcl_text
        for m in members:
            ports["%s_%s" % (port, m)] = dict((n, d) for n, d, _ in G.GT_TOP_PORTS)["%s_%s" % (port, m)]
    for d, n in re.findall(r"^create_bd_port -dir ([IO]) (\w+)\s*$", tcl_text, re.M):
        assert n not in ports, "BD port %s created twice" % n
        ports[n] = "in" if d == "I" else "out"
    return ports


def _component_ports(top_text, comp):
    m = re.search(r"component\s+%s\s+is\s+port\s*\((.*?)\)\s*;\s*end\s+component"
                  % comp, top_text, re.I | re.S)
    assert m, "component %s not declared" % comp
    return {n: d.lower() for n, d in re.findall(r"(\w+)\s*:\s*(in|out)\b", m.group(1), re.I)}


def test_bd_port_directions_match_top_component(tcl):
    """CRITICAL 1: every BD port, ctl_* included, has the wrapper component's direction."""
    top = _strip_vhdl_comments(_read(TOP))
    assert _component_ports(top, "%s_wrapper" % G.BD_NAME) == _bd_ports(tcl)


def test_ctl_rx_outputs_drive_bd_inputs(tcl):
    """jc_ctl_rx's *_o pins drive exactly the BD's ctl inputs; its tdo_i reads the BD's
    ctl output.  One driver per signal."""
    bd = _bd_ports(tcl)
    for _, d, port, rx in G.CTL_JTAG:
        assert bd[port] == d, (port, bd[port], d)
        assert rx.endswith("_o") == (d == "in"), (port, rx)


def test_27b_package_sourced_and_card_readback(tcl):
    """IMPORTANT 2: the BD adds the committed 27B package, refuses the 9B one, and reads
    back a width only the 27B card wrapper has."""
    rel = "hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd"
    pkg = os.path.join(REPO, rel)
    assert os.path.isfile(pkg), rel
    ptxt = _read(pkg)
    assert "GENSTAMP" in ptxt and "QWEN38_27B" in ptxt
    assert re.search(r"constant\s+MODEL\s*:\s*model_cfg_t\s*:=\s*QWEN38_27B\s*;", ptxt), \
        "the package does not bind QWEN38_27B"
    code = "\n".join(_code_lines(tcl))
    assert rel in code and "add_files" in code
    assert re.search(r"model_cfg_pkg\.vhd.*\n.*error", code), "the 9B package is not refused"
    # the 27B wrapper's host address ports are 15 bits (HADDR_W 15); the 9B's are 14
    for pin in ("hr_addr", "hw_addr"):
        assert re.search(r"card/%s.*\n.*!= 15" % pin, code) or \
            re.search(r"card/%s\b.*15" % pin, code), pin
    assert re.search(r"JCCARD_27B FAIL", code)
    assert re.search(r"CONFIG\.HADDR_W.*fk33_seam_0", code)


def test_compute_halt_is_hbm_cattrip_or(tcl):
    """IMPORTANT 3: eng/compute_halt = DRAM_0_STAT_CATTRIP or DRAM_1_STAT_CATTRIP."""
    nets = _nets(tcl)
    halt = _net_of(nets, "%s/compute_halt" % P.ENG_CELL)
    res = [e for e in halt if e.endswith("/Res")]
    assert len(res) == 1, halt
    cell = res[0].split("/")[0]
    assert "create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 %s" % cell in tcl
    assert re.search(r"CONFIG\.C_SIZE \{1\} CONFIG\.C_OPERATION \{or\}\] \[get_bd_cells %s\]"
                     % cell, tcl)
    ops = {_net_of(nets, "%s/Op1" % cell).__contains__("hbm/DRAM_0_STAT_CATTRIP"),
           _net_of(nets, "%s/Op2" % cell).__contains__("hbm/DRAM_1_STAT_CATTRIP")}
    assert ops == {True}
    # the loader's own CATTRIP inputs are unchanged
    assert "%s/hbm_cattrip0" % G.LOADER_CELL in _net_of(nets, "hbm/DRAM_0_STAT_CATTRIP")
    assert "%s/hbm_cattrip1" % G.LOADER_CELL in _net_of(nets, "hbm/DRAM_1_STAT_CATTRIP")
    assert "halt_z" not in tcl


def test_fast_pop_read_back_not_set(tcl):
    """Minor 6: build 20's patch sets eng's FAST_POP false; the BD reads it back and
    refuses otherwise, and does NOT set it (setting it would hide an unpatched tree)."""
    code = "\n".join(_code_lines(tcl))
    assert re.search(r"get_property CONFIG\.FAST_POP \[get_bd_cells %s\]" % P.ENG_CELL, code)
    assert re.search(r"CONFIG\.FAST_POP[^\n]*\n[^\n]*string is false[^\n]*\n[^\n]*error", code)
    assert not re.search(r"set_property[^\n]*CONFIG\.FAST_POP", code)


def test_grant_masters_read_back_as_axi3(tcl):
    """Minor 9: bcgrant m0/m1 PROTOCOL read back as AXI3 before they reach SAXI_30/31."""
    for k, port in enumerate(P.CARD_SAXI):
        chk = tcl.find("get_property CONFIG.PROTOCOL [get_bd_intf_pins %s/m%d]" % (P.GRANT_CELL, k))
        con = tcl.find("connect_bd_intf_net [get_bd_intf_pins %s/m%d] [get_bd_intf_pins hbm/SAXI_%02d]"
                       % (P.GRANT_CELL, k, port))
        assert 0 <= chk < con, (k, chk, con)


def test_no_stale_fk33_clock_comments(tcl):
    """Minor 7: no comment claims the FK33's two-domain axil2eng on this board."""
    for l in tcl.splitlines():
        if l.lstrip().startswith("#"):
            assert "xdma/axi_aclk" not in l, l
            assert "NUM_CLKS 2" not in l, l
            assert "xdma's domain" not in l, l


def test_populate_reads_git_not_working_tree():
    """Minor 5: the scratch copy comes from `git archive <rev>`, so an old revision's
    generator text appears there, not the working tree's."""
    import subprocess
    rev = "68439b0"
    scratch = os.path.join(os.path.expanduser("~"), "regress_scratch", "t8_populate_test")
    G._populate(scratch, rev=rev)
    want = subprocess.run(["git", "show", "%s:hw/jc/card/gen_jc_card.py" % rev], cwd=REPO,
                          stdout=subprocess.PIPE, check=True).stdout.decode()
    got = _read(os.path.join(scratch, "hw", "jc", "card", "gen_jc_card.py"))
    assert got == want
    assert got != _read(os.path.join(HERE, "gen_jc_card.py"))
    assert os.path.isfile(os.path.join(scratch, "sim", "check_bd_ports.py"))
    assert not os.path.exists(os.path.join(scratch, "hw", "fk33", "results"))


# ---- the token loop and the link (plan 2026-11-04 Task 7) -------------------------------
def test_link_cells(tcl):
    for kind, ref, cell in (("module -reference", G.TOK_MODULE, G.TOK_CELL),
                            ("module -reference", G.GTG_MODULE, G.GTG_CELL),
                            ("ip -vlnv", G.AUR_VLNV, G.AUR_CELL)):
        n = len(re.findall(r"^create_bd_cell -type %s %s %s$" % (kind, re.escape(ref), cell), tcl, re.M))
        assert n == 1, (ref, cell, n)


def test_seam_sits_behind_the_loop(tcl):
    flat = [set(n) for n in _intf_nets(tcl)]
    assert {"%s/m_seam" % G.TOK_CELL, "%s/s_axi" % P.SEAM_CELL} in flat
    assert not any("%s/s_axi" % P.SEAM_CELL in n and any(e.startswith("axil2eng/") for e in n) for n in flat)
    assert any("%s/s_host" % G.TOK_CELL in n and any(e.startswith("axil2eng/") for e in n) for n in flat)


def test_loop_ctl_and_hbm_ports(tcl):
    flat = [set(n) for n in _intf_nets(tcl)]
    assert {"%s/m_hbm" % G.TOK_CELL, "%s/S02_AXI" % G.HBM_SC_CELL} in flat
    assert {"%s/s_ctl" % G.TOK_CELL, "axil2eng/M%02d_AXI" % G.TOK_CTL_MI} in flat
    assert re.search(r"CONFIG\.NUM_SI \{3\} CONFIG\.NUM_MI \{1\} CONFIG\.NUM_CLKS \{1\}\] \[get_bd_cells %s\]"
                     % G.HBM_SC_CELL, tcl)
    assert {"%s/m_axis_tx" % G.TOK_CELL, "%s/USER_DATA_S_AXIS_TX" % G.AUR_CELL} in flat
    assert {"%s/USER_DATA_M_AXIS_RX" % G.AUR_CELL, "%s/s_axis_rx" % G.TOK_CELL} in flat


def test_loop_address_map(tcl):
    assert re.search(r"assign_bd_address -offset 0x0000E000 -range 4K .*\{%s/s_host/reg0\}" % G.TOK_CELL, tcl)
    assert re.search(r"assign_bd_address -offset 0x00020000 -range 64K .*\{%s/s_ctl/reg0\}" % G.TOK_CELL, tcl)
    assert re.search(r"get_bd_addr_spaces %s/m_seam\] \[get_bd_addr_segs \{%s/s_axi/reg0\}\]"
                     % (G.TOK_CELL, P.SEAM_CELL), tcl)
    assert "%s/m_hbm 16" % G.TOK_CELL in tcl
    for sp, n in (("%s/%s" % (G.CTL_CELL, G.CTL_AXIL_INTF), 4), ("%s/m_hbm" % G.TOK_CELL, 32),
                  ("%s/m_seam" % G.TOK_CELL, 1)):
        assert "%s %d" % (sp, n) in tcl, (sp, n)


def test_every_aurora_input_is_driven(tcl):
    import aurora_ties as T
    flat = _nets(tcl)
    intf = {"s_axi_tx_tdata", "s_axi_tx_tkeep", "s_axi_tx_tlast", "s_axi_tx_tvalid",
            "gt_refclk1_p", "gt_refclk1_n", "rxp", "rxn"}       # through BD interfaces
    seen = 0
    for name, d, w in G.aurora_core_ports():
        if d != "in":
            continue
        seen += 1
        if name in intf:
            continue
        net = _net_of(flat, "%s/%s" % (G.AUR_CELL, name))
        if name in T.MAPPED:
            assert len(net) >= 2, name          # a real net, from tok or gtgclk
            continue
        v = T.tie_value(name, w or 1, G.LINK_NLANES)
        assert v is not None, name
        cell = "tie_%s" % name
        m = re.search(r"CONFIG.CONST_WIDTH \{%d\} CONFIG.CONST_VAL \{0x([0-9A-F]+)\}\] \[get_bd_cells %s\]"
                      % (w or 1, cell), tcl)
        assert m and int(m.group(1), 16) == int(v, 2), (name, v)
        assert "%s/dout" % cell in net, name
    assert seen > 30, seen


def test_aurora_resets_and_init_clk(tcl):
    """Task 5 rulings: TX/RX_Simplex has tx_reset_pb and rx_reset_pb, both from aur_reset_pb;
    init_clk of the core and of tok's init domain is jc_gtg_clk's init_clk, not sclk."""
    flat = _nets(tcl)
    rpb = _net_of(flat, "%s/aur_reset_pb" % G.TOK_CELL)
    assert {"%s/tx_reset_pb" % G.AUR_CELL, "%s/rx_reset_pb" % G.AUR_CELL} <= rpb
    ic = _net_of(flat, "%s/init_clk" % G.GTG_CELL)
    assert {"%s/init_clk" % G.AUR_CELL, "%s/init_clk" % G.TOK_CELL} <= ic
    assert not _net_of(flat, "%s/sclk" % G.GTG_CELL) & {"%s/init_clk" % G.AUR_CELL}
    assert "CONFIG.INIT_DIV [jc_init_div 10.3125]" in tcl


def test_diffctrl_is_the_measured_swing(tcl):
    m = re.search(r"CONFIG.CONST_VAL \{0x([0-9A-F]+)\}\] \[get_bd_cells tie_gt_txdiffctrl\]", tcl)
    assert m and int(m.group(1), 16) == 0b11000


def test_module_ref_count_includes_link(tcl):
    assert "if {$_nmr != %d}" % G.N_MODULE_REFS in tcl and G.N_MODULE_REFS == 8


def test_link_stamp_and_refusals():
    assert G.link_refclk({}) == "gtg" and G.link_rate({}) == "10.3125"
    with pytest.raises(SystemExit):
        G.link_refclk({"JC_LINK_REFCLK": "mmcm"})
    for bad in ("5.0", "1.25"):          # 1.25: Task 5 ruling, not wired into the card
        with pytest.raises(SystemExit):
            G.link_rate({"JC_LINK_RATE": bad})
    with pytest.raises(SystemExit):
        G.stamp_inputs({"JC_LINK_RATE": "1.25"})
    names = {n for _, n, _ in G.stamp_inputs({})}
    assert {"JC_LINK_REFCLK", "JC_LINK_RATE"} <= names


def test_link_refclk_pin_is_refused_citing_the_undriven_pins(capsys):
    """Final ruling 2026-11-11: AK38/AK39 (the IP's nominal MGTREFCLK0 of quad X0Y0) are not
    driven on the Jungle Cat board, so a `pin` card's link could never lock. Refused, with the
    pins named; the stamp path refuses it too."""
    for env in ({"JC_LINK_REFCLK": "pin"},):
        with pytest.raises(SystemExit) as e:
            G.link_refclk(env)
        msg = str(e.value)
        assert "AK38" in msg and "AK39" in msg and "undriven" in msg, msg
        with pytest.raises(SystemExit):
            G.stamp_inputs(env)
    assert G.link_refclk({"JC_LINK_REFCLK": "gtg"}) == "gtg"


def test_gt_ports_in_top_and_refclk_pin():
    top = _strip_vhdl_comments(_read(TOP))
    for n, d, w in G.GT_TOP_PORTS:
        want = r"%s\s*:\s*%s\s+std_logic%s" % (n, d, r"_vector\(0 downto 0\)" if w else r"\b")
        assert len(re.findall(want, top)) == 2, n          # entity and component
    xdc = _read(XDC)
    assert G.refclk_pins() == ["AK38", "AK39"]
    assert re.search(r"^set_property PACKAGE_PIN AK38 \[get_ports gt_refclk_clk_p\]$", xdc, re.M)
    assert re.search(r"^create_clock -name gt_refclk -period 6.400 \[get_ports gt_refclk_clk_p\]$", xdc, re.M)


def test_gtg_mmcm_has_a_site_and_a_dedicated_route():
    """finding 3 with the Task 5 ruling's pattern: in a BD the module reference sits under
    `inst`, so *gtgclk/u_mmcm matches nothing; *gtgclk/*u_mmcm matches one. BACKBONE on the
    BUFG -> MMCM net (IBERT G's form)."""
    xdc = _read(XDC)
    assert re.search(r"^set_property LOC MMCM_X0Y2 \[get_cells -hier -filter "
                     r"\{NAME =~ \*gtgclk/\*u_mmcm\}\]$", xdc, re.M)
    assert re.search(r"^set_property CLOCK_DEDICATED_ROUTE BACKBONE \[get_nets -of_objects \[get_pins -hier "
                     r"-filter \{NAME =~ \*gtgclk/\*u_mmcm/CLKIN1\}\]\]$", xdc, re.M)


# ---- A_TILED / A_CLK_SPLIT (a450 plan, Tasks 8 and 9) ---------------------------------
_SPLIT = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}


def _render(env):
    return "\n".join(_code_lines(G.render_tcl(P, G.CLK_CORE_DEFAULT, env)))


def test_a_flags_default_off_and_refusals():
    assert not G.a_tiled({}) and not G.a_split({})
    for bad in ("2", "yes", "true"):
        with pytest.raises(SystemExit):
            G.a_tiled({"JC_A_TILED": bad})
    with pytest.raises(SystemExit):
        G.a_split({"JC_A_CLK_SPLIT": "1"})         # split without tiled
    names = {n for _, n, _ in G.stamp_inputs({})}
    assert {"JC_A_TILED", "JC_A_CLK_SPLIT"} <= names


# ---- JC_A_LEVERS (plan 2026-11-17-a-job-overhead, Task 8) -----------------------------
_LEVERS = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_A_LEVERS": "1"}


def test_levers_default_off_need_tiled_and_are_stamped():
    assert not G.a_levers({})
    with pytest.raises(SystemExit):
        G.a_levers({"JC_A_LEVERS": "1"})                  # untiled: no group port
    for bad in ("2", "yes"):
        with pytest.raises(SystemExit):
            G.a_levers({"JC_A_TILED": "1", "JC_A_LEVERS": bad})
    assert "JC_A_LEVERS" in {n for _, n, _ in G.stamp_inputs({})}
    assert G.jc_card_env({})["FK33_A_LEVERS"] is None
    assert G.jc_card_env(_LEVERS)["FK33_A_LEVERS"] == "1"
    assert {k: v for k, v in G.jc_card_env(_LEVERS).items() if k != "FK33_A_LEVERS"} == \
        {k: v for k, v in G.JC_CARD_ENV.items() if k != "FK33_A_LEVERS"}


def test_levers_set_and_read_back_a_x_wide_and_wire_the_group_port():
    off, on = _render({}), _render(_LEVERS)
    # one -dict line with A_TILED and A_CLK_SPLIT, the a450 precedent
    assert re.search(r"^set_property -dict \[list CONFIG\.A_TILED \{false\} CONFIG\.A_CLK_SPLIT "
                     r"\{false\} CONFIG\.A_X_WIDE \{false\}\] \[get_bd_cells eng\]$", off, re.M)
    assert re.search(r"^jcc_want eng A_X_WIDE false$", off, re.M)
    assert re.search(r"^set_property -dict \[list CONFIG\.A_TILED \{true\} CONFIG\.A_CLK_SPLIT "
                     r"\{true\} CONFIG\.A_X_WIDE \{true\}\] \[get_bd_cells eng\]$", on, re.M)
    assert re.search(r"^jcc_want eng A_X_WIDE true$", on, re.M)
    # review M4: the four pairs and their widths, hardcoded rather than read from
    # P.CARD_SEAM_XG, so dropping or mis-pairing an entry in that table cannot pass by
    # construction.  Widths verified by hand against fk33_card.vhd:179-182 (card side,
    # std_logic / std_logic_vector(15:0) / (127:0) / (7:0)) and fk33_engine.vhd:277-280
    # (engine side, same four widths): 1, 16, 128, 8.
    _XG_PAIRS_WIDTHS = [
        ("a_x_gwe",   "d_x_gwe",   1),
        ("a_x_gaddr", "d_x_gaddr", 16),
        ("a_x_gdata", "d_x_gdata", 128),
        ("a_x_gbe",   "d_x_gbe",   8),
    ]
    card_src = _read(os.path.join(REPO, "hw", "fk33", "rtl", "fk33_card.vhd"))
    eng_src = _read(os.path.join(REPO, "hw", "fk33", "rtl", "fk33_engine.vhd"))
    for cp, ep, width in _XG_PAIRS_WIDTHS:
        if width == 1:
            cre = r"^\s*%s\s*:\s*out\s+std_logic\s*;" % cp
            ere = r"^\s*%s\s*:\s*in\s+std_logic\s*:=" % ep
        else:
            cre = r"^\s*%s\s*:\s*out\s+std_logic_vector\(%d downto 0\)\s*;" % (cp, width - 1)
            ere = r"^\s*%s\s*:\s*in\s+std_logic_vector\(%d downto 0\)\s*:=" % (ep, width - 1)
        assert re.search(cre, card_src, re.M), "%s not declared width %d on the card" % (cp, width)
        assert re.search(ere, eng_src, re.M), "%s not declared width %d on the engine" % (ep, width)
    for t in (off, on):           # the nets exist either way; the engine reads them only when true
        for cp, ep, _ in _XG_PAIRS_WIDTHS:
            assert "connect_bd_net [get_bd_pins card/%s] [get_bd_pins eng/%s]" % (cp, ep) in t
        assert "connect_bd_net [get_bd_pins fk33_seam_0/f_xkeep_ref] [get_bd_pins card/err_xkeep_ref]" in t


def test_a_x_wide_tracks_levers_not_tiled_or_split():
    """review I2: tiled alone must not turn A_X_WIDE on (that would set the engine's group
    port live while the card writes only the element port: A on stale x), and levers alone
    (split unset) must turn it on regardless of split.  Kills both A_X_WIDE-taken-from-tiled
    and jcc_want-A_X_WIDE-checked-against-split."""
    tiled_only = _render({"JC_A_TILED": "1"})
    assert re.search(r"^set_property -dict \[list CONFIG\.A_TILED \{true\} CONFIG\.A_CLK_SPLIT "
                     r"\{false\} CONFIG\.A_X_WIDE \{false\}\] \[get_bd_cells eng\]$",
                     tiled_only, re.M)
    assert re.search(r"^jcc_want eng A_X_WIDE false$", tiled_only, re.M)
    tiled_levers_no_split = _render({"JC_A_TILED": "1", "JC_A_LEVERS": "1"})
    assert re.search(r"^set_property -dict \[list CONFIG\.A_TILED \{true\} CONFIG\.A_CLK_SPLIT "
                     r"\{false\} CONFIG\.A_X_WIDE \{true\}\] \[get_bd_cells eng\]$",
                     tiled_levers_no_split, re.M)
    assert re.search(r"^jcc_want eng A_X_WIDE true$", tiled_levers_no_split, re.M)


def test_card_is_jc_tracks_the_levers_env(tmp_path):
    """review M2: card_is_jc must compare the GENSTAMP env rows against jc_card_env(env),
    not the static JC_CARD_ENV, or a levers build's own wrapper reads as foreign and gets
    refused by --in-place's safety check."""
    def _stamped(env):
        text = "-- DO NOT HAND-EDIT; edit the generator.\n"
        inputs = [("env", k, v) for k, v in G.jc_card_env(env).items()]
        return G.genstamp.insert_after(text, "DO NOT HAND-EDIT",
                                       G.genstamp.stamp(["x"], inputs))
    p = tmp_path / "fk33_card.vhd"
    p.write_text(_stamped(_LEVERS))
    ok, got = G.card_is_jc(str(p), _LEVERS)
    assert ok, got
    ok_off, got_off = G.card_is_jc(str(p), {})
    assert not ok_off, got_off           # a levers stamp is not the default card


def test_refuse_conflicting_env_pins_fk33_a_levers_under_the_flag():
    """review M2: _refuse_conflicting_env must pin FK33_A_LEVERS through jc_card_env(env),
    not the static JC_CARD_ENV (which always pins it unset), or a caller env that sets
    FK33_A_LEVERS=1 consistently with JC_A_LEVERS=1 gets ABORTed for no reason, and one
    that sets it inconsistently is let through."""
    env = {k: v for k, v in os.environ.items()
           if not (k.startswith("FK33_") or k.startswith("JC_"))}
    env.update(_LEVERS)
    env["FK33_A_LEVERS"] = "1"            # consistent with JC_A_LEVERS=1: must not raise
    G._refuse_conflicting_env(G.CLK_CORE_DEFAULT, env)
    env["FK33_A_LEVERS"] = "0"            # inconsistent: must raise
    with pytest.raises(SystemExit):
        G._refuse_conflicting_env(G.CLK_CORE_DEFAULT, env)


def test_generate_via_scratch_passes_fk33_a_levers_to_gen_fk33_card(tmp_path, monkeypatch):
    """review M2: generate_via_scratch's cenv must come from jc_card_env(env), not the
    static JC_CARD_ENV, or a JC_A_LEVERS=1 scratch run silently drops FK33_A_LEVERS and
    gen_fk33_card.py builds the card without the levers."""
    for k in list(os.environ):
        if k.startswith("FK33_") or k.startswith("JC_"):
            monkeypatch.delenv(k, raising=False)
    monkeypatch.setenv("JC_A_TILED", "1")
    monkeypatch.setenv("JC_A_CLK_SPLIT", "1")
    monkeypatch.setenv("JC_A_LEVERS", "1")
    calls = []

    def _fake_run(cmd, cwd=None, env=None, **kw):
        calls.append((cmd, env))
        class R:
            returncode = 0
        return R()

    monkeypatch.setattr(G, "_populate",
                        lambda scratch, rev="HEAD": os.makedirs(scratch, exist_ok=True))
    monkeypatch.setattr(G.subprocess, "run", _fake_run)
    outdir, pkg, scratch = (str(tmp_path / n) for n in ("out", "pkg", "scratch"))
    G.generate_via_scratch(outdir, pkg, scratch)
    assert len(calls) == 2
    cmd0, env0 = calls[0]
    assert "gen_fk33_card.py" in cmd0[-1], cmd0
    assert env0.get("FK33_A_LEVERS") == "1", env0


def test_x_pipe_defaults_agree_between_engine_and_card_top():
    """rtl/a_io.vhd raises x_done X_PIPE cycles after its last group write, so the card
    top's A_X_PIPE must equal the engine's X_PIPE.  Neither is set in the BD, so the two
    defaults are what the card runs."""
    eng = _read(os.path.join(REPO, "hw", "fk33", "rtl", "fk33_engine.vhd"))
    top = _read(os.path.join(REPO, "rtl", "fk33_llama_top.vhd"))
    e = re.search(r"^\s*X_PIPE\s*:\s*natural\s*:=\s*(\d+)\s*;", eng, re.M)
    c = re.search(r"^\s*A_X_PIPE\s*:\s*natural\s*:=\s*(\d+)", top, re.M)
    assert e and c and e.group(1) == c.group(1), (e and e.group(1), c and c.group(1))
    assert "X_PIPE" not in _render(_LEVERS).replace("A_X_PIPE", "")


# ---- JC_B_LEVERS (plan 2026-11-23-b-lanes-nwide, Task 5) -------------------------------
_BLEVERS = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1"}


def test_b_levers_default_off_need_tiled_and_are_stamped():
    assert not G.b_levers({})
    with pytest.raises(SystemExit):
        G.b_levers({"JC_B_LEVERS": "1"})                  # untiled: refused
    for bad in ("2", "yes"):
        with pytest.raises(SystemExit):
            G.b_levers({"JC_A_TILED": "1", "JC_B_LEVERS": bad})
    assert "JC_B_LEVERS" in {n for _, n, _ in G.stamp_inputs({})}
    assert G.jc_card_env({})["FK33_B_LEVERS"] is None
    on = G.jc_card_env(_BLEVERS)
    assert on["FK33_B_LEVERS"] == "1" and on["FK33_A_LEVERS"] is None   # independent of A's
    both = G.jc_card_env(dict(_BLEVERS, JC_A_LEVERS="1"))
    assert both["FK33_A_LEVERS"] == "1" and both["FK33_B_LEVERS"] == "1"
    # Task 16 (R31): the split is required.  Task 21 (spec rev 4 section 2.8): JC_B_NB_ENG
    # defaults to 1 under the levers and an explicit 3 is refused by name, passed on
    with pytest.raises(SystemExit):
        G.b_levers({"JC_A_TILED": "1", "JC_B_LEVERS": "1"})
    assert on["FK33_B_NB_ENG"] == "1"
    assert G.jc_card_env(dict(_BLEVERS, JC_B_NB_ENG="1"))["FK33_B_NB_ENG"] == "1"
    with pytest.raises(SystemExit, match=r"JC_B_NB_ENG='2'; the levers card takes 1 only"):
        G.jc_card_env(dict(_BLEVERS, JC_B_NB_ENG="2"))
    with pytest.raises(SystemExit, match=r"JC_B_NB_ENG=3 is retired on the levers card \(spec 2026-11-23 rev 4 section 2\.8\)"):
        G.jc_card_env(dict(_BLEVERS, JC_B_NB_ENG="3"))
    assert {k: v for k, v in on.items() if k not in ("FK33_B_LEVERS", "FK33_B_NB_ENG")} == \
        {k: v for k, v in G.JC_CARD_ENV.items() if k not in ("FK33_B_LEVERS", "FK33_B_NB_ENG")}


def test_b_levers_bd_adds_bclk_converters_and_moves_the_grant():
    """Task 16: the B levers card's BD gains bclk (clk_wiz_a/clk_out2 at 225), C's three
    clock converters, and the grant on aclk_a (no bc_cdc*).  build_card.tcl reads
    JC_B_LEVERS from this stamp (Task 6)."""
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    on, off = _render(_BLEVERS), _render(split)
    # bclk at 200 on the levers card (spec rev 4 section 2.8, Task 20d)
    for s in ("CLKOUT2_REQUESTED_OUT_FREQ {200.000}] [get_bd_cells clk_wiz_a]", "bc_cc0", "bc_cc1", "bc_ccw"):
        assert s in on and s not in off, s
    assert "bc_cdc0" not in on and "bc_cdc0" in off
    assert re.search(r"^#\s+env\s+JC_B_LEVERS\s*=\s*1$", G.stamp_block("#", _BLEVERS), re.M)
    assert re.search(r"^#\s+env\s+JC_B_LEVERS\s*=\s*\(unset\)$", G.stamp_block("#", split), re.M)


def test_refuse_conflicting_env_pins_fk33_b_levers_under_the_flag():
    env = {k: v for k, v in os.environ.items()
           if not (k.startswith("FK33_") or k.startswith("JC_"))}
    env.update(_BLEVERS)
    env["FK33_B_LEVERS"] = "1"            # consistent with JC_B_LEVERS=1: must not raise
    env["FK33_B_NB_ENG"] = "1"            # consistent with JC_B_NB_ENG's default 1 (Task 21)
    G._refuse_conflicting_env(G.CLK_CORE_DEFAULT, env)
    env["FK33_B_NB_ENG"] = "3"            # inconsistent (JC_B_NB_ENG unset): must raise
    with pytest.raises(SystemExit):
        G._refuse_conflicting_env(G.CLK_CORE_DEFAULT, env)
    env["FK33_B_NB_ENG"] = "1"
    env["FK33_B_LEVERS"] = "0"            # inconsistent: must raise
    with pytest.raises(SystemExit):
        G._refuse_conflicting_env(G.CLK_CORE_DEFAULT, env)


def test_generate_via_scratch_passes_fk33_b_levers_to_gen_fk33_card(tmp_path, monkeypatch):
    for k in list(os.environ):
        if k.startswith("FK33_") or k.startswith("JC_"):
            monkeypatch.delenv(k, raising=False)
    for k, v in _BLEVERS.items():
        monkeypatch.setenv(k, v)
    calls = []

    def _fake_run(cmd, cwd=None, env=None, **kw):
        calls.append((cmd, env))
        class R:
            returncode = 0
        return R()

    monkeypatch.setattr(G, "_populate",
                        lambda scratch, rev="HEAD": os.makedirs(scratch, exist_ok=True))
    monkeypatch.setattr(G.subprocess, "run", _fake_run)
    outdir, pkg, scratch = (str(tmp_path / n) for n in ("out", "pkg", "scratch"))
    G.generate_via_scratch(outdir, pkg, scratch)
    cmd0, env0 = calls[0]
    assert "gen_fk33_card.py" in cmd0[-1], cmd0
    assert env0.get("FK33_B_LEVERS") == "1" and "FK33_A_LEVERS" not in env0, env0
    assert env0.get("FK33_B_NB_ENG") == "1", env0


def test_tiled_split_off_renders_today_s_clocking():
    t = _render({"JC_A_TILED": "1"})
    assert "clk_wiz_a" not in t and "axi_clock_converter" not in t
    assert re.search(r"CONFIG\.A_TILED \{true\}", t)
    assert re.search(r"CONFIG\.A_CLK_SPLIT \{false\}", t)


def test_split_on_puts_hbm_and_engine_ports_on_aclk_a():
    t = _render(_SPLIT)
    assert "clk_wiz_a" in t and "aclk_reset" in t
    assert "CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {450.000}" in t
    assert "CONFIG.USER_AXI_INPUT_CLK_FREQ {450}" in t
    assert "CONFIG.USER_AXI_INPUT_CLK1_FREQ {450}" in t
    assert re.search(r"CONFIG\.A_CLK_SPLIT \{true\}", t)
    nets = _nets(t)
    hbm_clk = _net_of(nets, "hbm/AXI_00_ACLK")
    assert G.ACLK_A in hbm_clk, "SAXI_00 is not on aclk_a"
    for s in list(range(1, 16)) + list(range(17, 32)):
        assert G.ACLK_A in _net_of(nets, "hbm/AXI_%02d_ACLK" % s), s
    assert "%s/hbm_aclk" % P.ENG_CELL in _net_of(nets, G.ACLK_A)


def test_split_on_crosses_read_write_masters_with_converters():
    t = _render(_SPLIT)
    n = len(re.findall(r"create_bd_cell[^\n]*axi_clock_converter", t))
    assert n == 4, "loader + two grant masters + A's descriptor fetch (Task 9b) need a converter each, got %d" % n
    assert re.search(r"CONFIG\.NUM_CLKS \{2\}", t), "SAXI_16 smartconnect is not two-clock"


# ---- a450 Task 9b: the descriptor fetch behind d_cdc, register slices on aclk_a ---------
_CHAINS = [("loader/m_axi", "ld_cdc", "ld_rs", 0), ("eng/m27_axi", "d_cdc", "d_rs", 29),
           ("bcgrant/m0", "bc_cdc0", "bc_rs0", 30), ("bcgrant/m1", "bc_cdc1", "bc_rs1", 31),
           ("jtag_hbm/M_AXI", "hbm_sc", "sc_rs", 16)]


def test_split_on_every_aclk_a_master_reaches_hbm_through_cdc_then_slice():
    """Each non-tile master: source -> converter (or hbm_sc) -> register slice -> its SAXI,
    with nothing else on the slice's or the port's interface, the slice on aclk_a."""
    t = _render(_SPLIT)
    pairs = _intf_nets(t)

    def peer(ep):
        got = [b if a == ep else a for a, b in pairs if ep in (a, b)]
        assert len(got) == 1, (ep, got)
        return got[0]
    nets = _nets(t)
    for src, cc, rs, port in _CHAINS:
        assert peer("hbm/SAXI_%02d" % port) == "%s/M_AXI" % rs, port
        assert peer("%s/S_AXI" % rs) == ("%s/M00_AXI" % cc if cc == "hbm_sc" else "%s/M_AXI" % cc)
        if cc != "hbm_sc":
            assert peer("%s/S_AXI" % cc) == src, cc
            assert G.CORE_CLK in _net_of(nets, "%s/s_axi_aclk" % cc)
            assert G.ACLK_A in _net_of(nets, "%s/m_axi_aclk" % cc)
        assert G.ACLK_A in _net_of(nets, "%s/aclk" % rs), rs
        assert G.ACLK_A_RSTN in _net_of(nets, "%s/aresetn" % rs), rs
        assert re.search(r"axi_register_slice:2\.1 %s$" % rs, t, re.M), rs
        for k, v in G.RS_CONFIG:
            assert re.search(r"CONFIG\.%s \{%s\}[^\n]*\[get_bd_cells %s\]" % (k, v, rs), t), (rs, k)
    assert peer("hbm_sc/S00_AXI") == "jtag_hbm/M_AXI"


def test_split_on_descriptor_interface_belongs_to_core_clk():
    """rtl/matvec_int4_desc_axi.vhd D_DUAL: under the split the descriptor master runs on
    core_clk, so m27_axi moves to core_clk's ASSOCIATED_BUSIF (read back), and nothing
    connects it straight to the HBM.  Split off, both are as before."""
    on = G.render_tcl(P, G.CLK_CORE_DEFAULT, _SPLIT)
    a_if = ":".join("m%02d_axi" % i for i in range(27))
    assert "set_property CONFIG.ASSOCIATED_BUSIF {s_axi:s_axix:m27_axi} [get_bd_pins eng/core_clk]" in on
    assert "set_property CONFIG.ASSOCIATED_BUSIF {%s} [get_bd_pins eng/hbm_aclk]" % a_if in on
    assert "list eng/core_clk {s_axi:s_axix:m27_axi} eng/hbm_aclk {%s}" % a_if in on
    assert on.index("{s_axi:s_axix:m27_axi} [get_bd_pins eng/core_clk]") > on.index(
        "set_property CONFIG.ASSOCIATED_BUSIF {s_axi:s_axix} [get_bd_pins eng/core_clk]")
    direct = "[get_bd_intf_pins eng/m27_axi] [get_bd_intf_pins hbm/SAXI_29]"
    assert direct not in on
    for env in ({}, {"JC_A_TILED": "1"}):
        off = G.render_tcl(P, G.CLK_CORE_DEFAULT, env)
        assert direct in off and "d_cdc" not in off and "axi_register_slice" not in off
        assert "m27_axi} [get_bd_pins eng/core_clk]" not in off


def test_split_off_default_render_is_unchanged_by_the_flags():
    assert _render({}) == _render({"JC_A_TILED": "0", "JC_A_CLK_SPLIT": "0"})


# ---- the HBM port reset into A (a450 Task 8, carry C1) --------------------------------
# rtl/mv_rdfsm.vhd's never-reset `owed` count is cleared only by a synchronised copy of
# the HBM AXI port reset; the engine's hbm_aresetn must be on the SAME net as the
# ARESET_N of every HBM port its 28 masters use, in either clocking.
def test_engine_hbm_aresetn_is_the_engine_ports_areset():
    for env in ({}, {"JC_A_TILED": "1"}, _SPLIT):
        nets = _nets(_render(env))
        net = _net_of(nets, "%s/hbm_aresetn" % P.ENG_CELL)
        for port in P.ENG_PORT_MAP:
            assert "hbm/AXI_%02d_ARESET_N" % port in net, (env, port)


def test_split_on_hbm_switch_clock_ports_are_on_aclk_a():
    """Carry C3 (Task 7 finding): the HBM switch clock is taken from the ports named in
    USER_CLK_SEL_LIST0/1 (AXI_00, AXI_16).  With the split on, both must be on aclk_a,
    the clock every engine port runs on, not on clk_core."""
    t = _render(_SPLIT)
    assert re.search(r"CONFIG\.USER_CLK_SEL_LIST0 \{AXI_00_ACLK\} CONFIG\.USER_CLK_SEL_LIST1 "
                     r"\{AXI_16_ACLK\}", t)
    nets = _nets(t)
    for s in (0, 16):
        assert G.ACLK_A in _net_of(nets, "hbm/AXI_%02d_ACLK" % s), s
        assert G.ACLK_A_RSTN in _net_of(nets, "hbm/AXI_%02d_ARESET_N" % s), s


def test_hbm_aresetn_forwarded_engine_to_tiled_array():
    """Task 8 review m5: the two hbm_aresetn links above mv4i_tiled have no bench (the
    descriptor benches leave the port at '1'), so a dropped map line would survive every
    row and leave the clear disconnected behind a default.  Pin both map lines."""
    def code(p):
        return "\n".join(l.split("--", 1)[0] for l in open(os.path.join(REPO, p)))
    eng = code("hw/fk33/rtl/fk33_engine.vhd")
    m = re.search(r"^\s*eng\s*:\s*entity work\.matvec_int4_desc_axi\b(.*?);", eng, re.M | re.S)
    assert m and re.search(r"\bhbm_aresetn\s*=>\s*hbm_aresetn\b", m.group(1))
    desc = code("rtl/matvec_int4_desc_axi.vhd")
    g = re.search(r"^\s*g_tiled\s*:\s*if A_TILED generate(.*?)end generate", desc, re.M | re.S)
    assert g and re.search(r"\bhbm_aresetn\s*=>\s*hbm_aresetn\b", g.group(1))


# ---- the STRAY-NEXTJOB reset guard on every render (a450 Task 9 fix) -------------------
# generate_in_place runs gen_pcieep.check_reset_topology on the emitted text before it
# writes anything.  Task 8 rendered the split-on BD in these tests but never ran that
# guard on it, so the split-on build's refusal was first seen by the build.  Run it here
# on the full render (comments included, as the generator does) for every clocking.
_RENDERS = [({}, "default"), ({"JC_A_TILED": "1"}, "split_off"), (_SPLIT, "split_on"),
            (_BLEVERS, "b_levers")]


@pytest.mark.parametrize("env", [e for e, _ in _RENDERS], ids=[n for _, n in _RENDERS])
def test_reset_topology_guard_accepts_every_render(env, capsys):
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, env)
    P.check_reset_topology(t)          # SystemExit on a refusal
    out = capsys.readouterr().out
    assert re.search(r"^FK33_RESETGUARD %s/core_aresetn " % P.ENG_CELL, out, re.M), out


# Teeth for the above on the split-on render: each mutation re-opens one way for the
# engine's reset to assert while aclk_reset (every HBM port's ARESET_N) stays released.
_SPLIT_RESET_MUTANTS = [
    ("sibling_ext_reset",
     "[get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins core_reset/ext_reset_in]",
     "[get_bd_pins one/dout] [get_bd_pins core_reset/ext_reset_in]"),
    ("core_lock_on_clk_wiz_0",
     "[get_bd_pins one/dout] [get_bd_pins core_reset/dcm_locked]",
     "[get_bd_pins clk_wiz_0/locked] [get_bd_pins core_reset/dcm_locked]"),
    ("aux_reset_driven",
     "[get_bd_pins one/dout] [get_bd_pins core_reset/dcm_locked]",
     "[get_bd_pins one/dout] [get_bd_pins core_reset/dcm_locked]\n"
     "connect_bd_net [get_bd_pins clk_wiz_0/locked] [get_bd_pins core_reset/aux_reset_in]"),
]


@pytest.mark.parametrize("name,old,new", _SPLIT_RESET_MUTANTS,
                         ids=[m[0] for m in _SPLIT_RESET_MUTANTS])
def test_reset_topology_guard_refuses_split_on_mutants(name, old, new, capsys):
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, _SPLIT)
    assert t.count(old) == 1, "anchor moved: this row would test nothing"
    with pytest.raises(SystemExit):
        P.check_reset_topology(t.replace(old, new))


# ---- Task 16 (plan 2026-11-23-b-lanes-nwide R28, R29): the B levers card's grant, C's
# converters, bclk, and STRAY-NEXTJOB's extension to them -----------------------------
_GRANT_RSTN_LINE = "[get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins bcgrant/rstn]"


def test_b_levers_split_topology_guard_accepts_the_render(capsys):
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, _BLEVERS)
    assert G.check_b_split_topology(P, t, _BLEVERS)
    assert re.search(r"^JCCARD_BSPLIT_RESETGUARD ", capsys.readouterr().out, re.M)
    # levers off: a no-op on every other render
    for env, _ in _RENDERS[:3]:
        assert G.check_b_split_topology(P, G.render_tcl(P, G.CLK_CORE_DEFAULT, env), env) == []


def test_split_grant_reset_on_core_refused():
    """The grant on aclk_a reset by clk_core's core_reset: a sibling of its HBM ports'
    reset.  check_b_split_topology refuses it; gen_pcieep.check_reset_topology alone (the
    engine's rule) does not see the grant, which is why the new check exists."""
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, _BLEVERS)
    assert t.count(_GRANT_RSTN_LINE) == 1, "anchor moved: this row would test nothing"
    m = t.replace(_GRANT_RSTN_LINE,
                  "[get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins bcgrant/rstn]")
    with pytest.raises(SystemExit):
        G.check_b_split_topology(P, m, _BLEVERS)
    P.check_reset_topology(m)            # attribution: the engine's guard passes it


def test_split_grant_reset_on_core_attribution_control():
    """The same grant reset with the split off (levers off: the grant IS on clk_core, and
    core_reset is its correct reset) passes."""
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, _SPLIT)
    assert "[get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins bcgrant/rstn]" in t
    assert G.check_b_split_topology(P, t, _SPLIT) == []


_BSPLIT_MUTANTS = [
    ("port30_reset_on_core",
     "[get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins hbm/AXI_30_ARESET_N]",
     "[get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins hbm/AXI_30_ARESET_N]"),
    ("cc0_m_reset_on_core",
     "[get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins bc_cc0/m_axi_aresetn]",
     "[get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins bc_cc0/m_axi_aresetn]"),
    ("ccw_s_reset_on_aclk",
     "[get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins bc_ccw/s_axi_aresetn]",
     "[get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins bc_ccw/s_axi_aresetn]"),
    ("b_bclk_on_aclk",
     "[get_bd_pins clk_wiz_a/clk_out2] [get_bd_pins card/b_bclk]",
     "[get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins card/b_bclk]"),
    ("b_aclk_on_core",
     "[get_bd_pins clk_wiz_a/clk_out1] [get_bd_pins card/b_aclk]",
     "[get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins card/b_aclk]"),
    ("card_rst_aux_driven",
     "[get_bd_pins one/dout] [get_bd_pins core_reset/dcm_locked]",
     "[get_bd_pins one/dout] [get_bd_pins core_reset/dcm_locked]\n"
     "connect_bd_net [get_bd_pins clk_wiz_0/locked] [get_bd_pins core_reset/aux_reset_in]"),
]


@pytest.mark.parametrize("name,old,new", _BSPLIT_MUTANTS, ids=[m[0] for m in _BSPLIT_MUTANTS])
def test_b_split_topology_guard_refuses_mutants(name, old, new):
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, _BLEVERS)
    assert t.count(old) == 1, "anchor moved: this row would test nothing"
    with pytest.raises(SystemExit):
        G.check_b_split_topology(P, t.replace(old, new), _BLEVERS)


def test_b_levers_grant_and_c_wiring():
    t = _render(_BLEVERS)
    nets = _nets(t)
    assert G.ACLK_A in _net_of(nets, "bcgrant/clk")
    assert G.ACLK_A_RSTN in _net_of(nets, "bcgrant/rstn")
    assert G.ACLK_A in _net_of(nets, "card/b_aclk") and G.BCLK in _net_of(nets, "card/b_bclk")
    assert G.CORE_CLK in _net_of(nets, "card/clk")
    # c_req (R28): the converters' M-side VALIDs, not the card's
    assert _net_of(nets, "c_req_or0/Op1") == {"c_req_or0/Op1", "bc_cc0/m_axi_arvalid", "bcgrant/c0_arvalid"}
    assert _net_of(nets, "c_req_or0/Op2") == {"c_req_or0/Op2", "bc_cc1/m_axi_arvalid", "bcgrant/c1_arvalid"}
    assert _net_of(nets, "c_req_or1/Op2") == {"c_req_or1/Op2", "bc_ccw/m_axi_awvalid", "bcgrant/c_awvalid"}
    assert "card/bst_arvalid" in _net_of(nets, "b_req_or/Op1")
    for i, cc in ((0, "bc_cc0"), (1, "bc_cc1")):
        for s in P.GRANT_CRD:
            assert _net_of(nets, "bcgrant/c%d_%s" % (i, s)) >= {"%s/m_axi_%s" % (cc, s)}, s
    for s in P.GRANT_CWR:
        assert _net_of(nets, "bcgrant/c_%s" % s) >= {"bc_ccw/m_axi_%s" % s}, s
    # no card C pin reaches the grant directly
    assert not re.search(r"card/kv[01]?_\w+\] \[get_bd_pins bcgrant|bcgrant/c[01]?_\w+\] \[get_bd_pins card/kv", t)
    ints = _intf_nets(t)
    for cc, intf in G.C_CC:
        assert re.search(r"set_property -dict \[list CONFIG\.PROTOCOL \{AXI4\}\] \[get_bd_cells %s\]" % cc, t)
        assert any({"card/%s" % intf, "%s/S_AXI" % cc} == set(n) for n in ints), intf
    for i in (0, 1):
        assert any({"bcgrant/m%d" % i, "bc_rs%d/S_AXI" % i} == set(n) for n in ints)
    assert "axi_clock_converter:2.1 bc_cdc" not in t
    # after validation: widths read back
    assert t.index("validate_bd_design -force") < t.index("jcc_want bc_cc0 $k $v")


def test_split_on_slave_reset_waits_for_both_locks():
    """The guard grades core_reset against aclk_reset but cannot see aclk_reset's own
    inputs.  core_reset's dcm_locked is a constant on the split-on card, so clk_wiz_0's
    lock reaches the core domain ONLY through aclk_reset: pin lock_and = both locks."""
    t = _render(_SPLIT)
    nets = _nets(t)
    assert _net_of(nets, "aclk_reset/dcm_locked") == _net_of(nets, "lock_and/Res")
    assert "clk_wiz_0/locked" in _net_of(nets, "lock_and/Op1")
    assert "clk_wiz_a/locked" in _net_of(nets, "lock_and/Op2")
    assert re.search(r"CONFIG\.C_SIZE \{1\} CONFIG\.C_OPERATION \{and\}\] "
                     r"\[get_bd_cells lock_and\]", t)
    assert G.ACLK_A_RSTN in _net_of(nets, "core_reset/ext_reset_in")
    assert "lock_and" not in _render({"JC_A_TILED": "1"})


def test_split_on_reads_back_ext_reset_polarity_after_validation():
    """Fix round 1 (m4): C_EXT_RESET_HIGH is BD-propagated, so it is read back AFTER
    validate_bd_design and refused unless 0, for core_reset and aclk_reset."""
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, _SPLIT)
    code = "\n".join(_code_lines(t))
    m = re.search(r"^foreach _rc \{core_reset aclk_reset\} \{\n"
                  r"  set _erh \[get_property CONFIG\.C_EXT_RESET_HIGH \[get_bd_cells \$_rc\]\]\n"
                  r"  if \{\$_erh ne \"0\"\} \{\n"
                  r"    error \"JCCARD_RESET FAIL: [^\n]*\n"
                  r"  \}\n"
                  r"  puts \"JCCARD_RESET \$_rc C_EXT_RESET_HIGH \$_erh\"\n\}$", code, re.M)
    assert m, "no polarity readback in the split-on render"
    v = code.index("validate_bd_design -force")
    assert v < m.start() < code.index("save_bd_design")
    for env in ({}, {"JC_A_TILED": "1"}):
        assert "C_EXT_RESET_HIGH" not in "\n".join(_code_lines(_render(env)))


def test_core_reset_comment_matches_each_render():
    """Fix round 1 (m5): the split-on render must not claim ext_reset_in is tied high."""
    tied = "Its ext_reset_in is tied high"
    assert tied in G.render_tcl(P, G.CLK_CORE_DEFAULT, {"JC_A_TILED": "1"})
    on = G.render_tcl(P, G.CLK_CORE_DEFAULT, _SPLIT)
    assert tied not in on
    assert "its ext_reset_in is aclk_reset's" in on


# ---- a450 Task 9b fix round 1 (review I1): d_cdc's two resets -------------------------
# A's descriptor fetch reaches SAXI_29 through d_cdc, so the STRAY-NEXTJOB guard's view of
# that port (its ARESET_N) no longer covers the converter.  Pin both converter resets: the
# s side (clk_core) on the engine's own core reset net, the m side (aclk_a) on the HBM
# ports' ARESET_N net (the same net as eng/hbm_aresetn).
def _d_cdc_reset_problems(text):
    nets = _nets("\n".join(_code_lines(text)))
    bad = []
    s = _net_of(nets, "d_cdc/s_axi_aresetn")
    m = _net_of(nets, "d_cdc/m_axi_aresetn")
    if "%s/core_aresetn" % P.ENG_CELL not in s:
        bad.append("d_cdc/s_axi_aresetn is not on eng/core_aresetn's net: %s" % sorted(s))
    for ep in ("hbm/AXI_29_ARESET_N", "%s/hbm_aresetn" % P.ENG_CELL):
        if ep not in m:
            bad.append("d_cdc/m_axi_aresetn is not on %s's net: %s" % (ep, sorted(m)))
    return bad


_DCDC_S = "connect_bd_net [get_bd_pins core_reset/peripheral_aresetn] [get_bd_pins d_cdc/s_axi_aresetn]"
_DCDC_M = "connect_bd_net [get_bd_pins aclk_reset/peripheral_aresetn] [get_bd_pins d_cdc/m_axi_aresetn]"
_DCDC_MUTANTS = [
    ("swap", lambda t: t.replace(_DCDC_S, "@S@").replace(_DCDC_M, _DCDC_S.replace("d_cdc/s_", "d_cdc/m_"))
                        .replace("@S@", _DCDC_M.replace("d_cdc/m_", "d_cdc/s_"))),
    ("s_reroot_one", lambda t: t.replace(_DCDC_S, "connect_bd_net [get_bd_pins one/dout] [get_bd_pins d_cdc/s_axi_aresetn]")),
    ("s_reroot_aclk", lambda t: t.replace(_DCDC_S, _DCDC_S.replace("core_reset/", "aclk_reset/"))),
    ("m_reroot_core", lambda t: t.replace(_DCDC_M, _DCDC_M.replace("aclk_reset/", "core_reset/"))),
    ("m_reroot_one", lambda t: t.replace(_DCDC_M, "connect_bd_net [get_bd_pins one/dout] [get_bd_pins d_cdc/m_axi_aresetn]")),
]


def test_split_on_d_cdc_resets_are_the_engine_and_hbm_port_resets():
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, _SPLIT)
    assert t.count(_DCDC_S) == 1 and t.count(_DCDC_M) == 1, "anchor moved: the mutants would test nothing"
    assert _d_cdc_reset_problems(t) == []


@pytest.mark.parametrize("name,mut", _DCDC_MUTANTS, ids=[m[0] for m in _DCDC_MUTANTS])
def test_d_cdc_reset_check_refuses_mutants(name, mut):
    t = G.render_tcl(P, G.CLK_CORE_DEFAULT, _SPLIT)
    m = mut(t)
    assert m != t, name
    assert _d_cdc_reset_problems(m), name


# ---- Task 20d: aclk_a 400 / bclk 200 on the levers card only (spec rev 4 section 2.8) ----
_BLEV1 = dict(_BLEVERS, JC_A_LEVERS="1", JC_B_NB_ENG="1")
_OFF_ENVS = {"default": {}, "tiled": {"JC_A_TILED": "1"}, "split": _SPLIT, "alev": _LEVERS}

# sha256 of the generator's output for every JC_B_LEVERS-unset configuration, taken from the
# generator BEFORE Task 20d (ancestor of this change, 2bbd507c): the levers-off cards are
# byte-identical across the change.  A change that moves any of them fails here.
_OFF_SHA = {
    ("default", "tcl"): "78b9e38fce2c1379", ("default", "xdc"): "b9aa751a82a77ab2", ("default", "top"): "bb623c75844b314a",
    ("tiled", "tcl"): "0a1df22977ffcc6c", ("tiled", "xdc"): "b0a825fed6565429", ("tiled", "top"): "d3b15acc6ebb2d22",
    ("split", "tcl"): "8c576ad4bd0414ca", ("split", "xdc"): "071e8fc4805066e8", ("split", "top"): "66eeaf6d8047b8df",
    ("alev", "tcl"): "9707989d456bd596", ("alev", "xdc"): "3c83f1253d9c5cd4", ("alev", "top"): "4445285d0ef57f95",
}


def _sha16(t):
    import hashlib
    return hashlib.sha256(t.encode()).hexdigest()[:16]


def _outputs(env, gen=None):
    gen = gen or G
    return {"tcl": gen.render_tcl(P, gen.CLK_CORE_DEFAULT, env), "xdc": gen.render_xdc(env),
            "top": gen.render_top(env)}


def test_20d_levers_off_cards_are_byte_identical_to_before():
    for name, env in _OFF_ENVS.items():
        for kind, t in _outputs(env).items():
            assert _sha16(t) == _OFF_SHA[(name, kind)], (name, kind)


def test_20d_levers_off_identity_teeth_the_check_sees_a_450_to_400_change(monkeypatch):
    # attribution control: if levers-off cards took the new clocks, the identity check fails
    monkeypatch.setattr(G, "aclk_a_mhz", lambda env=None: 400)
    t = _outputs(_SPLIT)["tcl"]
    assert _sha16(t) != _OFF_SHA[("split", "tcl")]
    assert "CLKOUT1_REQUESTED_OUT_FREQ {400.000}" in t


def test_20d_clock_values_follow_jc_b_levers():
    assert (G.aclk_a_mhz({}), G.bclk_mhz({})) == (450, 225)
    assert (G.aclk_a_mhz(_SPLIT), G.bclk_mhz(_SPLIT)) == (450, 225)
    assert (G.aclk_a_mhz(_BLEVERS), G.bclk_mhz(_BLEVERS)) == (400, 200)
    assert (G.aclk_a_mhz(_BLEV1), G.bclk_mhz(_BLEV1)) == (400, 200)


def test_20d_levers_card_bd_runs_400_200_everywhere():
    for env in (_BLEVERS, _BLEV1):
        t = _render(env)
        assert "CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {400.000}" in t
        assert "CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {200.000}] [get_bd_cells clk_wiz_a]" in t
        assert "CLKOUT1_REQUESTED_OUT_FREQ 400.000" in t and "CLKOUT2_REQUESTED_OUT_FREQ 200.000} {" in t
        assert "CONFIG.USER_AXI_INPUT_CLK_FREQ {400}" in t and "CONFIG.USER_AXI_INPUT_CLK1_FREQ {400}" in t
        assert "USER_AXI_INPUT_CLK_FREQ 400 USER_AXI_INPUT_CLK1_FREQ 400" in t
        assert "450" not in "\n".join(l for l in t.splitlines() if not l.lstrip().startswith("#"))
        assert "jcc_mmcm clk_wiz_a 200.000 400.000 200.000" in t
        assert "JCCARD_MMCM FAIL" in t and "$vco < 800.0 || $vco > 1600.0" in t


def test_20d_mmcm_readback_is_on_the_levers_card_only():
    assert "jcc_mmcm" not in _render(_SPLIT) and "jcc_mmcm" not in _render(_LEVERS)


def test_20d_mmcm_readback_tcl_refuses_a_wrong_achieved_frequency():
    import subprocess as sp
    lines = G.mmcm_readback_lines("cw", 200.0, 400, 200, "pm", "PM")
    body = "\n".join(lines[:-1])
    stub = """
proc get_bd_cells {c} { return $c }
proc get_property {k c} { return [dict get $::CFG [string range $k 7 end]] }
%s
foreach {name cfg} {
  ok    {MMCM_DIVCLK_DIVIDE 1 MMCM_CLKFBOUT_MULT_F 6.000 MMCM_CLKOUT0_DIVIDE_F 3.000 MMCM_CLKOUT1_DIVIDE 6}
  off   {MMCM_DIVCLK_DIVIDE 1 MMCM_CLKFBOUT_MULT_F 5.625 MMCM_CLKOUT0_DIVIDE_F 2.500 MMCM_CLKOUT1_DIVIDE 5}
  vco   {MMCM_DIVCLK_DIVIDE 1 MMCM_CLKFBOUT_MULT_F 10.000 MMCM_CLKOUT0_DIVIDE_F 5.000 MMCM_CLKOUT1_DIVIDE 10}
} {
  set ::CFG $cfg
  puts "R $name [catch {pm cw 200.0 400 200}]"
}
""" % body
    r = sp.run(["tclsh"], input=stub, capture_output=True, text=True)
    assert "R ok 0" in r.stdout and "R off 1" in r.stdout and "R vco 1" in r.stdout, r.stdout + r.stderr
    assert "PM cw vco 1200.000 divclk 1 mult 6.000 clkout1 400.000 (/3.000) clkout2 200.000 (/6) want 400 200" in r.stdout


def test_20d_run_card_records_the_clocks():
    t = open(os.path.join(HERE, "run_card.sh")).read()
    assert "print(G.aclk_a_mhz(), G.bclk_mhz())" in t
    assert 'echo "JCCARD_CLOCKS aclk_a_mhz=$ACLK_A_MHZ_EFF bclk_mhz=$BCLK_MHZ_EFF"' in t
    assert 'echo "aclk_a_mhz=${ACLK_A_MHZ_EFF:-(unsplit)}"' in t and 'echo "bclk_mhz=${BCLK_MHZ_EFF:-(unsplit)}"' in t


# ---- spec 2026-12-01-jc-swiglu-wide-design section 2 item 1: JC_SWG_LEVERS --------------
# sha256[:16] of every output for the two B-levers configurations, taken from the generator
# BEFORE this change (fafbdbf2); with _OFF_SHA (Task 20d's four) they pin every levers-off card.
_SWG_OFF_SHA = {
    ("blev", "tcl"): "ce5ce359985e0111", ("blev", "xdc"): "3f9f31e0c59c0836", ("blev", "top"): "3db719cf5740ac5e",
    ("ablev", "tcl"): "dbabd7df9d6c5cb4", ("ablev", "xdc"): "c2f2adedd0ac932f", ("ablev", "top"): "38e9a01e90d6edb7",
}
_SWG_OFF_ENVS = {"blev": _BLEVERS, "ablev": _BLEV1}
_SWGON = dict(_BLEV1, JC_SWG_LEVERS="1")


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_swg_levers_off_cards_are_byte_identical_to_before(value):
    for name, env in list(_OFF_ENVS.items()) + list(_SWG_OFF_ENVS.items()):
        e = dict(env) if value is None else dict(env, JC_SWG_LEVERS=value)
        for kind, t in _outputs(e).items():
            want = _OFF_SHA.get((name, kind)) or _SWG_OFF_SHA[(name, kind)]
            assert _sha16(t) == want, (name, kind, value)


def test_swg_levers_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch):
    # attribution control: the convention the lever departs from (an "(unset)" row for every
    # input) would move each levers-off output by one line, and the identity check sees it
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs", lambda env=None: real(env) + [("env", "JC_SWG_LEVERS", None)])
    for kind, t in _outputs(_BLEV1).items():
        assert _sha16(t) != _SWG_OFF_SHA[("ablev", kind)], kind
        assert re.search(r"^(#|--)\s+env\s+JC_SWG_LEVERS\s*=\s*\(unset\)$", t, re.M), kind


def test_swg_levers_on_differs_only_in_the_stamp():
    on, off = _outputs(_SWGON), _outputs(_BLEV1)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert len(added) == 2 and len(removed) == 1, (kind, added, removed)
        assert re.search(r"env\s+JC_SWG_LEVERS\s*=\s*1$", added[1]) or \
            re.search(r"env\s+JC_SWG_LEVERS\s*=\s*1$", added[0]), (kind, added)
        assert any("JC_SWG_LEVERS=1" in l and "gen_jc_card.py" in l for l in added), kind


def test_swg_levers_reach_jc_card_env_and_need_b_levers():
    assert G.swg_levers({}) is False and G.swg_levers(_BLEV1) is False
    assert G.swg_levers(_SWGON) is True
    assert "FK33_SWG_LEVERS" not in G.jc_card_env(_BLEV1)
    assert "FK33_SWG_LEVERS" not in G.jc_card_env({})
    on = G.jc_card_env(_SWGON)
    assert on["FK33_SWG_LEVERS"] == "1" and on["FK33_B_LEVERS"] == "1"
    assert {k: v for k, v in on.items() if k != "FK33_SWG_LEVERS"} == G.jc_card_env(_BLEV1)
    assert ("env", "JC_SWG_LEVERS", "1") in G.stamp_inputs(_SWGON)
    assert all(n != "JC_SWG_LEVERS" for _, n, _ in G.stamp_inputs(_BLEV1))
    for bad, msg in ((dict(_SPLIT, JC_SWG_LEVERS="1"), "JC_SWG_LEVERS=1 needs JC_B_LEVERS=1"),
                     ({"JC_SWG_LEVERS": "1"}, "JC_SWG_LEVERS=1 needs JC_B_LEVERS=1"),
                     (dict(_BLEV1, JC_SWG_LEVERS="2"), "JC_SWG_LEVERS='2'; it is 0 or 1")):
        with pytest.raises(SystemExit) as e:
            G.swg_levers(bad)
        assert msg in str(e.value), (bad, e.value)
    with pytest.raises(SystemExit):
        G.stamp_inputs(dict(_SPLIT, JC_SWG_LEVERS="1"))


def test_swg_levers_card_is_jc_compares_with_the_stamp_row_present_only_when_on(tmp_path):
    # card_is_jc() against a wrapper stamped by gen_fk33_card.py: FK33_SWG_LEVERS appears
    # only when on, so the levers-off comparison is the one it always was
    import genstamp
    rows_on = [("env", k, v) for k, v in sorted(G.jc_card_env(_SWGON).items())]
    rows_off = [("env", k, v) for k, v in sorted(G.jc_card_env(_BLEV1).items())]
    for rows, env, want in ((rows_on, _SWGON, True), (rows_off, _BLEV1, True),
                            (rows_off, _SWGON, False), (rows_on, _BLEV1, False)):
        f = tmp_path / "c.vhd"
        f.write_text("-- GENERATED\n" + genstamp.stamp(["python3", "x"], rows, comment="--") + "\n")
        assert G.card_is_jc(str(f), env)[0] is want, (env, want)


# ---- spec 2026-12-02-jc-norm-wide-design section 2 item 7: JC_NORM_LEVERS ---------------
# sha256[:16] of every output with the SwiGLU lever on and the norm lever off, from the
# generator BEFORE this change (cf1eacfc, MEASURED 2026-12-02 in a git-archive snapshot);
# with _OFF_SHA and _SWG_OFF_SHA they pin every norm-levers-off card.
_NORM_OFF_SHA = {("swgon", "tcl"): "6e8f60cbee7e2a85", ("swgon", "xdc"): "1606453dbf4406ee",
                 ("swgon", "top"): "c95a676eacb425fa"}
_NORMON = dict(_SWGON, JC_NORM_LEVERS="1")


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_norm_levers_off_cards_are_byte_identical_to_before(value):
    envs = list(_OFF_ENVS.items()) + list(_SWG_OFF_ENVS.items()) + [("swgon", _SWGON)]
    for name, env in envs:
        e = dict(env) if value is None else dict(env, JC_NORM_LEVERS=value)
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


def test_norm_levers_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch):
    # attribution control: an "(unset)" JC_NORM_LEVERS row on a levers-off card would move
    # every output, and the identity pin sees it
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs", lambda env=None: real(env) + [("env", "JC_NORM_LEVERS", None)])
    for kind, t in _outputs(_SWGON).items():
        assert _sha16(t) != _NORM_OFF_SHA[("swgon", kind)], kind
        assert re.search(r"^(#|--)\s+env\s+JC_NORM_LEVERS\s*=\s*\(unset\)$", t, re.M), kind


def test_norm_levers_on_differs_only_in_the_stamp():
    on, off = _outputs(_NORMON), _outputs(_SWGON)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        # the row, the reproduce line, and (the name being the longest) the realigned rows:
        # every changed line is a stamp comment line
        assert all(re.match(r"^(#|--)", l) for l in added + removed), (kind, added, removed)
        assert any(re.search(r"env\s+JC_NORM_LEVERS\s*=\s*1$", l) for l in added), (kind, added)
        assert any("JC_NORM_LEVERS=1" in l and "gen_jc_card.py" in l for l in added), kind


def test_norm_levers_reach_jc_card_env_and_need_swg_levers():
    assert G.norm_levers({}) is False and G.norm_levers(_SWGON) is False
    assert G.norm_levers(_NORMON) is True
    assert "FK33_NORM_LEVERS" not in G.jc_card_env(_SWGON)
    on = G.jc_card_env(_NORMON)
    assert on["FK33_NORM_LEVERS"] == "1" and on["FK33_SWG_LEVERS"] == "1"
    assert {k: v for k, v in on.items() if k != "FK33_NORM_LEVERS"} == G.jc_card_env(_SWGON)
    assert ("env", "JC_NORM_LEVERS", "1") in G.stamp_inputs(_NORMON)
    assert all(n != "JC_NORM_LEVERS" for _, n, _ in G.stamp_inputs(_SWGON))
    for bad, msg in ((dict(_BLEV1, JC_NORM_LEVERS="1"), "JC_NORM_LEVERS=1 needs JC_SWG_LEVERS=1"),
                     ({"JC_NORM_LEVERS": "1"}, "JC_NORM_LEVERS=1 needs JC_SWG_LEVERS=1"),
                     (dict(_SWGON, JC_NORM_LEVERS="2"), "JC_NORM_LEVERS='2'; it is 0 or 1")):
        with pytest.raises(SystemExit) as e:
            G.norm_levers(bad)
        assert msg in str(e.value), (bad, e.value)
    with pytest.raises(SystemExit):
        G.stamp_inputs(dict(_BLEV1, JC_NORM_LEVERS="1"))


def test_norm_levers_card_is_jc_compares_with_the_stamp_row_present_only_when_on(tmp_path):
    import genstamp
    rows_on = [("env", k, v) for k, v in sorted(G.jc_card_env(_NORMON).items())]
    rows_off = [("env", k, v) for k, v in sorted(G.jc_card_env(_SWGON).items())]
    for rows, env, want in ((rows_on, _NORMON, True), (rows_off, _SWGON, True),
                            (rows_off, _NORMON, False), (rows_on, _SWGON, False)):
        f = tmp_path / "c.vhd"
        f.write_text("-- GENERATED\n" + genstamp.stamp(["python3", "x"], rows, comment="--") + "\n")
        assert G.card_is_jc(str(f), env)[0] is want, (env, want)


# ---- plan 2026-12-02-jc-n1-levers Task 15: JC_BW_LEVERS / JC_CW_LEVERS / JC_AH_LEVERS -----
# sha256[:16] of every output with the norm lever on and the N1 knobs off, from the generator
# BEFORE this change (e7e1fc7e, the merge base of branch n1, MEASURED 2026-12-02 in a
# git-archive snapshot that also reproduced _NORM_OFF_SHA); with the pins above they pin every
# N1-levers-off card.
_N1_OFF_SHA = {("normon", "tcl"): "a8745624769992b9", ("normon", "xdc"): "9d810156e30a03a8",
               ("normon", "top"): "38bff90ee58ea59c"}
_N1_KNOBS = ("JC_BW_LEVERS", "JC_CW_LEVERS", "JC_AH_LEVERS")


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_n1_levers_off_cards_are_byte_identical_to_before(value):
    envs = (list(_OFF_ENVS.items()) + list(_SWG_OFF_ENVS.items()) + [("swgon", _SWGON)]
            + [("normon", _NORMON)])
    for name, env in envs:
        e = dict(env) if value is None else dict(env, **{k: value for k in _N1_KNOBS})
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA.get((name, kind)) or _N1_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


@pytest.mark.parametrize("knob", _N1_KNOBS)
def test_n1_levers_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch, knob):
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs", lambda env=None: real(env) + [("env", knob, None)])
    for kind, t in _outputs(_NORMON).items():
        assert _sha16(t) != _N1_OFF_SHA[("normon", kind)], kind


@pytest.mark.parametrize("knob", ["JC_BW_LEVERS", "JC_CW_LEVERS"])
def test_n1_bw_cw_on_differs_only_in_the_stamp(knob):
    # B and C reach the card top's generics through gen_fk33_card.py (FK33_BW/CW_LEVERS); in
    # gen_jc_card.py's own outputs they are stamp rows and nothing else
    on, off = _outputs(dict(_NORMON, **{knob: "1"})), _outputs(_NORMON)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in added + removed), (kind, added, removed)
        assert any(re.search(r"env\s+%s\s*=\s*1$" % knob, l) for l in added), (kind, added)


def test_n1_ah_on_sets_and_reads_back_shape_fast_and_nothing_else():
    on, off = _outputs(dict(_NORMON, JC_AH_LEVERS="1")), _outputs(_NORMON)
    for kind in ("xdc", "top"):
        a, b = off[kind].split("\n"), on[kind].split("\n")
        assert all(re.match(r"^(#|--)", l) for l in b if l not in a), kind
    a, b = off["tcl"].split("\n"), on["tcl"].split("\n")
    code = [l for l in b if l not in a and not l.startswith("#")]
    assert code == ["set_property CONFIG.SHAPE_FAST {true} [get_bd_cells %s]" % P.ENG_CELL,
                    "jcc_want %s SHAPE_FAST true" % P.ENG_CELL], code
    assert [l for l in a if l not in b and not l.startswith("#")] == []
    assert "SHAPE_FAST" not in off["tcl"]


@pytest.mark.parametrize("knob,fk33", [("JC_BW_LEVERS", "FK33_BW_LEVERS"),
                                       ("JC_CW_LEVERS", "FK33_CW_LEVERS"),
                                       ("JC_AH_LEVERS", None)])
def test_n1_levers_reach_jc_card_env_and_need_norm_levers(knob, fk33):
    fn = {"JC_BW_LEVERS": G.bw_levers, "JC_CW_LEVERS": G.cw_levers,
          "JC_AH_LEVERS": G.ah_levers}[knob]
    on_env = dict(_NORMON, **{knob: "1"})
    assert fn({}) is False and fn(_NORMON) is False and fn(on_env) is True
    on = G.jc_card_env(on_env)
    if fk33:
        assert on[fk33] == "1"
        assert {k: v for k, v in on.items() if k != fk33} == G.jc_card_env(_NORMON)
    else:
        assert on == G.jc_card_env(_NORMON)     # the hoist is the engine's, not the card top's
    assert ("env", knob, "1") in G.stamp_inputs(on_env)
    assert all(n != knob for _, n, _ in G.stamp_inputs(_NORMON))
    for bad, msg in ((dict(_SWGON, **{knob: "1"}), "%s=1 needs JC_NORM_LEVERS=1" % knob),
                     ({knob: "1"}, "needs"),
                     (dict(_NORMON, **{knob: "2"}), "%s='2'; it is 0 or 1" % knob)):
        with pytest.raises(SystemExit) as e:
            fn(bad)
        assert msg in str(e.value), (bad, e.value)


def test_n1_levers_card_is_jc_compares_with_the_stamp_rows_present_only_when_on(tmp_path):
    import genstamp
    on_env = dict(_NORMON, JC_BW_LEVERS="1", JC_CW_LEVERS="1")
    rows_on = [("env", k, v) for k, v in sorted(G.jc_card_env(on_env).items())]
    rows_off = [("env", k, v) for k, v in sorted(G.jc_card_env(_NORMON).items())]
    for rows, env, want in ((rows_on, on_env, True), (rows_off, _NORMON, True),
                            (rows_off, on_env, False), (rows_on, _NORMON, False)):
        f = tmp_path / "c.vhd"
        f.write_text("-- GENERATED\n" + genstamp.stamp(["python3", "x"], rows, comment="--") + "\n")
        assert G.card_is_jc(str(f), env)[0] is want, (env, want)


# ---- plan 2026-12-02-jc-n2-b-movers Task 11: JC_BG_LEVERS -----------------------------------
# sha256[:16] of every output of the N1 card (norm lever and the three N1 knobs on) with the N2
# knob off, from the generator BEFORE this change (n2's base eca7c473 = n1, MEASURED 2026-12-02
# in a git-archive snapshot that also reproduced _N1_OFF_SHA's normon rows); with the pins above
# they pin every N2-lever-off card.
_N1ON = dict(_NORMON, JC_BW_LEVERS="1", JC_CW_LEVERS="1", JC_AH_LEVERS="1")
_N2_OFF_SHA = {("n1on", "tcl"): "ecc9be0b8d9f0ffb", ("n1on", "xdc"): "20e46ac70a72fc03",
               ("n1on", "top"): "b0007e337ebe413f"}


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_n2_lever_off_cards_are_byte_identical_to_before(value):
    envs = (list(_OFF_ENVS.items()) + list(_SWG_OFF_ENVS.items()) + [("swgon", _SWGON)]
            + [("normon", _NORMON), ("n1on", _N1ON)])
    for name, env in envs:
        e = dict(env) if value is None else dict(env, JC_BG_LEVERS=value)
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA.get((name, kind)) or _N1_OFF_SHA.get((name, kind))
                    or _N2_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


def test_n2_lever_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch):
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs",
                        lambda env=None: real(env) + [("env", "JC_BG_LEVERS", None)])
    for kind, t in _outputs(_N1ON).items():
        assert _sha16(t) != _N2_OFF_SHA[("n1on", kind)], kind


def test_n2_lever_on_differs_only_in_the_stamp():
    # B_BG_MOVE reaches the card top's generics through gen_fk33_card.py (FK33_BG_LEVERS); in
    # gen_jc_card.py's own outputs it is a stamp row and nothing else
    on, off = _outputs(dict(_N1ON, JC_BG_LEVERS="1")), _outputs(_N1ON)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in added + removed), (kind, added, removed)
        assert any(re.search(r"env\s+JC_BG_LEVERS\s*=\s*1$", l) for l in added), (kind, added)


def test_n2_lever_reaches_jc_card_env_and_needs_norm_levers():
    on_env = dict(_N1ON, JC_BG_LEVERS="1")
    assert G.bg_levers({}) is False and G.bg_levers(_N1ON) is False
    assert G.bg_levers(on_env) is True and G.bg_levers(dict(_NORMON, JC_BG_LEVERS="1")) is True
    on = G.jc_card_env(on_env)
    assert on["FK33_BG_LEVERS"] == "1"
    assert {k: v for k, v in on.items() if k != "FK33_BG_LEVERS"} == G.jc_card_env(_N1ON)
    assert ("env", "JC_BG_LEVERS", "1") in G.stamp_inputs(on_env)
    assert all(n != "JC_BG_LEVERS" for _, n, _ in G.stamp_inputs(_N1ON))
    for bad, msg in ((dict(_SWGON, JC_BG_LEVERS="1"), "JC_BG_LEVERS=1 needs JC_NORM_LEVERS=1"),
                     ({"JC_BG_LEVERS": "1"}, "needs"),
                     (dict(_NORMON, JC_BG_LEVERS="2"), "JC_BG_LEVERS='2'; it is 0 or 1")):
        with pytest.raises(SystemExit) as e:
            G.bg_levers(bad)
        assert msg in str(e.value), (bad, e.value)


def test_n2_lever_card_is_jc_compares_with_the_stamp_row_present_only_when_on(tmp_path):
    import genstamp
    on_env = dict(_N1ON, JC_BG_LEVERS="1")
    rows_on = [("env", k, v) for k, v in sorted(G.jc_card_env(on_env).items())]
    rows_off = [("env", k, v) for k, v in sorted(G.jc_card_env(_N1ON).items())]
    for rows, env, want in ((rows_on, on_env, True), (rows_off, _N1ON, True),
                            (rows_off, on_env, False), (rows_on, _N1ON, False)):
        f = tmp_path / "c.vhd"
        f.write_text("-- GENERATED\n" + genstamp.stamp(["python3", "x"], rows, comment="--") + "\n")
        assert G.card_is_jc(str(f), env)[0] is want, (env, want)


# ---- 2026-12-03: JC_SYSMON, the fabric SYSMON readout -----------------------------------------
# sha256[:16] of the N2 card (every lever on, JC_BG_LEVERS=1), MEASURED 2026-12-03 from the
# generator BEFORE this change (git archive 568de9bb into a scratch tree, the same _outputs()); with
# every pin above they pin each card configuration this repo builds, with JC_SYSMON off.
_N2ON = dict(_N1ON, JC_BG_LEVERS="1")
_SYSMON_OFF_SHA = {("n2on", "tcl"): "5e2e291e1c0d56a3", ("n2on", "xdc"): "0a384216064f0e61",
                   ("n2on", "top"): "2cff8cfe73de4854"}


def _all_pinned_envs():
    return (list(_OFF_ENVS.items()) + list(_SWG_OFF_ENVS.items()) + [("swgon", _SWGON)]
            + [("normon", _NORMON), ("n1on", _N1ON), ("n2on", _N2ON)])


def _pin(name, kind):
    for tab in (_OFF_SHA, _SWG_OFF_SHA, _NORM_OFF_SHA, _N1_OFF_SHA, _N2_OFF_SHA, _SYSMON_OFF_SHA):
        if (name, kind) in tab:
            return tab[(name, kind)]
    raise KeyError((name, kind))


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_sysmon_off_cards_are_byte_identical_to_before(value):
    for name, env in _all_pinned_envs():
        e = dict(env) if value is None else dict(env, JC_SYSMON=value)
        for kind, t in _outputs(e).items():
            assert _sha16(t) == _pin(name, kind), (name, kind, value)


def test_sysmon_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch):
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs",
                        lambda env=None: real(env) + [("env", "JC_SYSMON", None)])
    for kind, t in _outputs(_N2ON).items():
        assert _sha16(t) != _SYSMON_OFF_SHA[("n2on", kind)], kind


@pytest.mark.parametrize("name", ["default", "split", "n2on"])
def test_sysmon_on_adds_exactly_the_bd_config_and_the_two_locs(name):
    base = dict(_all_pinned_envs())[name]
    on, off = _outputs(dict(base, JC_SYSMON="1")), _outputs(base)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        code = [l for l in added if l.strip() and not re.match(r"^(#|--)", l)]
        assert all(re.match(r"^(#|--)", l) for l in removed), (kind, removed)
        assert any(re.search(r"env\s+JC_SYSMON\s*=\s*1$", l) for l in added), (kind, added)
        if kind == "tcl":
            assert code == [
                "set_property -dict [list CONFIG.HAS_SYSMON {true} CONFIG.SM_CLK_MHZ {200}] [get_bd_cells tok]",
                "foreach {k v} {HAS_SYSMON true SM_CLK_MHZ 200} { jcc_want tok $k $v }"], code
        elif kind == "xdc":
            assert code == [
                "set_property LOC SYSMONE4_X0Y0 [get_cells -hier -filter {NAME =~ *tok/*u_sm0 && "
                "REF_NAME == SYSMONE4}]   ;# SLR0, master",
                "set_property LOC SYSMONE4_X0Y1 [get_cells -hier -filter {NAME =~ *tok/*u_sm1 && "
                "REF_NAME == SYSMONE4}]   ;# SLR1, SSIT slave 0"], code
        else:
            assert code == [], code


def test_sysmon_clock_reaches_the_bd():
    t = G.render_tcl(P, 250, {"JC_SYSMON": "1"})
    assert "CONFIG.SM_CLK_MHZ {250}" in t and "SM_CLK_MHZ 250} { jcc_want tok" in t
    assert "HAS_SYSMON" not in G.render_tcl(P, 250, {})


def test_sysmon_knob_values_and_stamp():
    assert G.sysmon_on({}) is False and G.sysmon_on({"JC_SYSMON": "0"}) is False
    assert G.sysmon_on({"JC_SYSMON": "1"}) is True
    assert ("env", "JC_SYSMON", "1") in G.stamp_inputs({"JC_SYSMON": "1"})
    assert all(n != "JC_SYSMON" for _, n, _ in G.stamp_inputs({}))
    # no FK33_* consequence: the card top's generics are not touched
    assert G.jc_card_env({"JC_SYSMON": "1"}) == G.jc_card_env({})
    with pytest.raises(SystemExit) as e:
        G.sysmon_on({"JC_SYSMON": "2"})
    assert "JC_SYSMON='2'; it is 0 or 1" in str(e.value)


def test_sysmon_sites_and_census_pattern_agree_with_build_card():
    # the census proc (hw/jc/card/jccard_sysmon.tcl) and the XDC must name the same cells and sites
    t = open(os.path.join(os.path.dirname(os.path.abspath(G.__file__)), "jccard_sysmon.tcl")).read()
    for inst, site, _ in G.SYSMON_SITES:
        assert G.sysmon_cell_pat(inst) in t, inst
        assert site in t, site
    # and the RTL instance labels are the ones the patterns end in
    prim = open(os.path.join(G.REPO, "hw", "jc", "sysmon", "rtl", "jc_sysmon_prim.vhd")).read()
    for inst, _, _ in G.SYSMON_SITES:
        assert re.search(r"^\s*%s\s*:\s*SYSMONE4\b" % inst, prim, re.M), inst


# ---- 2026-12-03: JC_TOK_CONT, the token loop's CONTINUE mode (the prompt cache) -------------
# The N2 card's pin is _SYSMON_OFF_SHA's (the same generator before both knobs, 568de9bb; the
# pcont track MEASURED the same three hashes independently). With every pin above they pin each
# card this repo builds with JC_TOK_CONT off, and with JC_SYSMON off too.
@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_tok_cont_off_cards_are_byte_identical_to_before(value):
    for name, env in _all_pinned_envs():
        e = dict(env) if value is None else dict(env, JC_TOK_CONT=value)
        for kind, t in _outputs(e).items():
            assert _sha16(t) == _pin(name, kind), (name, kind, value)


def test_tok_cont_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch):
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs", lambda env=None: real(env) + [("env", "JC_TOK_CONT", None)])
    for kind, t in _outputs(_N2ON).items():
        assert _sha16(t) != _pin("n2on", kind), kind


_TC_CODE = ["set_property CONFIG.TOK_CONTINUE {true} [get_bd_cells tok]", "jcc_want tok TOK_CONTINUE true"]


@pytest.mark.parametrize("name", ["default", "n2on"])
def test_tok_cont_on_adds_the_stamp_row_and_the_tok_cell_config_only(name):
    base = dict(_all_pinned_envs())[name]
    on, off = _outputs(dict(base, JC_TOK_CONT="1")), _outputs(base)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in removed), (kind, removed)
        code = [l for l in added if l.strip() and not re.match(r"^\s*(#|--)", l)]
        assert any(re.search(r"env\s+JC_TOK_CONT\s*=\s*1$", l) for l in added), (kind, added)
        if kind == "tcl":
            assert code == _TC_CODE, code
            k = b.index(_TC_CODE[1])
            assert b[k - 1] == _TC_CODE[0] and b[k - 4].startswith("foreach {k v} {N_EMBD"), b[k - 4:k + 1]
        else:
            assert code == [], (kind, code)


def test_tok_cont_and_sysmon_together_add_both_and_nothing_else():
    base = _N2ON
    both = _outputs(dict(base, JC_TOK_CONT="1", JC_SYSMON="1"))["tcl"].split("\n")
    sm = _outputs(dict(base, JC_SYSMON="1"))["tcl"].split("\n")
    code = [l for l in both if l not in sm and l.strip() and not re.match(r"^\s*#", l)]
    assert code == _TC_CODE, code
    assert "CONFIG.HAS_SYSMON {true}" in "\n".join(both)


def test_tok_cont_flag_values():
    assert G.tok_cont({}) is False and G.tok_cont({"JC_TOK_CONT": "0"}) is False
    assert G.tok_cont({"JC_TOK_CONT": "1"}) is True
    assert ("env", "JC_TOK_CONT", "1") in G.stamp_inputs({"JC_TOK_CONT": "1"})
    assert all(n != "JC_TOK_CONT" for _, n, _ in G.stamp_inputs({}))
    with pytest.raises(SystemExit) as e:
        G.tok_cont({"JC_TOK_CONT": "2"})
    assert "JC_TOK_CONT='2'; it is 0 or 1" in str(e.value)
    # it reaches nothing of gen_fk33_card.py's: the card wrapper's environment is unchanged
    assert G.jc_card_env(dict(_N2ON, JC_TOK_CONT="1")) == G.jc_card_env(_N2ON)


# ---- 2026-12-03: JC_IDLE_PWR / JC_GT_PD / JC_HBM_SR, the idle-power levers -----------------
# (spec docs/superpowers/specs/2026-12-03-jc-idle-power-design.md section 3). Off, every pinned
# card is byte-identical (the pins above); on, the changes are the ones named here.
_IP_KNOBS = ("JC_IDLE_PWR", "JC_GT_PD", "JC_HBM_SR")
_IPON = dict(_N2ON, JC_SYSMON="1", JC_IDLE_PWR="1")


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_idle_pwr_off_cards_are_byte_identical_to_before(value):
    for name, env in _all_pinned_envs():
        e = dict(env) if value is None else dict(env, **{k: value for k in _IP_KNOBS})
        for kind, t in _outputs(e).items():
            assert _sha16(t) == _pin(name, kind), (name, kind, value)


@pytest.mark.parametrize("knob", _IP_KNOBS)
def test_idle_pwr_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch, knob):
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs", lambda env=None: real(env) + [("env", knob, None)])
    for kind, t in _outputs(_N2ON).items():
        assert _sha16(t) != _pin("n2on", kind), (knob, kind)


def test_idle_pwr_knob_values_refusals_and_stamp():
    assert G.idle_pwr({}) is False and G.gt_pd({}) is False and G.hbm_sr({}) is False
    assert G.idle_pwr(_IPON) is True and G.hbm_sr({"JC_HBM_SR": "1"}) is True
    assert G.gt_pd(dict(_IPON, JC_GT_PD="1")) is True
    for bad, fn, msg in ((dict(_N2ON, JC_IDLE_PWR="1"), G.idle_pwr, "JC_IDLE_PWR=1 needs JC_SYSMON=1"),
                         ({"JC_SYSMON": "1", "JC_IDLE_PWR": "1"}, G.idle_pwr, "JC_IDLE_PWR=1 needs JC_B_LEVERS=1"),
                         (dict(_N2ON, JC_SYSMON="1", JC_GT_PD="1"), G.gt_pd, "JC_GT_PD=1 needs JC_IDLE_PWR=1"),
                         (dict(_IPON, JC_IDLE_PWR="2"), G.idle_pwr, "it is 0 or 1"),
                         ({"JC_HBM_SR": "yes"}, G.hbm_sr, "it is 0 or 1")):
        with pytest.raises(SystemExit) as e:
            fn(bad)
        assert msg in str(e.value), (bad, e.value)
    on = dict(_IPON, JC_GT_PD="1", JC_HBM_SR="1")
    rows = G.stamp_inputs(on)
    for k in _IP_KNOBS:
        assert ("env", k, "1") in rows, k
        assert all(n != k for _, n, _ in G.stamp_inputs(_N2ON)), k
    # no FK33_* consequence: the card wrapper's environment is unchanged
    assert G.jc_card_env(on) == G.jc_card_env(_N2ON)


def _code(t):
    return [l for l in t.split("\n") if l.strip() and not re.match(r"^\s*(#|--)", l)]


def test_hbm_sr_alone_adds_the_timer_on_all_16_controllers_and_nothing_else():
    for base in (dict(_all_pinned_envs())["default"], _N2ON):
        on, off = _outputs(dict(base, JC_HBM_SR="1")), _outputs(base)
        for kind in on:
            a, b = _code(off[kind]), _code(on[kind])
            added = [l for l in b if l not in a]
            assert [l for l in a if l not in b] == [], kind
            if kind != "tcl":
                assert added == [], (kind, added)
                continue
            assert len(added) == 4, added
            sp = added[0]
            for m in range(16):
                assert ("CONFIG.USER_MC%d_IDLE_ENTR_SELF_REFRESH_MODE {0x00100000} "
                        "CONFIG.USER_MC%d_TEMP_CTRL_SELF_REF_INTVL {true}" % (m, m)) in sp, m
            assert sp.endswith("[get_bd_cells hbm]")
            assert "  jcc_want hbm USER_MC${m}_IDLE_ENTR_SELF_REFRESH_MODE 0x00100000" in added


def test_idle_pwr_on_moves_exactly_the_six_gated_pins_and_adds_the_controller():
    on = G.render_tcl(P, G.CLK_CORE_DEFAULT, _IPON)
    off = G.render_tcl(P, G.CLK_CORE_DEFAULT, dict(_N2ON, JC_SYSMON="1"))
    con, coff = _code(on), _code(off)
    removed = [l for l in coff if l not in con]
    # the six always-on clock lines, the constant into the reset root, ctl->axil2eng, tok->seam
    want_removed = {"connect_bd_net [get_bd_pins %s] [get_bd_pins %s]" % (a, s)
                    for a, _, s in G.gated_pins()}
    assert want_removed <= set(removed), sorted(want_removed - set(removed))
    # + the reset constant, ctl->axil2eng, tok->seam, the five address lines, the segment-count
    # table and the module_ref count (2 lines): 17 in all
    assert len(removed) == len(want_removed) + 11, removed
    for l in ("connect_bd_net [get_bd_pins one/dout] [get_bd_pins aclk_reset/ext_reset_in]",
              "connect_bd_intf_net [get_bd_intf_pins ctl/m_axil] [get_bd_intf_pins axil2eng/S00_AXI]",
              "connect_bd_intf_net [get_bd_intf_pins tok/m_seam] [get_bd_intf_pins fk33_seam_0/s_axi]"):
        assert l in removed, l
    # the host map: pwr takes ctl's whole 256K window and re-serves the four segments unmoved
    asp = "-target_address_space [get_bd_addr_spaces %s] [get_bd_addr_segs {%s}]"
    for off_, rng, sp, seg in (("0x00000000", "256K", "ctl/m_axil", "pwr/s_axil/reg0"),
                               ("0x00012000", "4K", "pwr/m_axil", "eng/s_axi/reg0"),
                               ("0x00013000", "4K", "pwr/m_axil", "eng/s_axix/reg0"),
                               ("0x0000E000", "4K", "pwr/m_axil", "tok/s_host/reg0"),
                               ("0x00020000", "64K", "pwr/m_axil", "tok/s_ctl/reg0"),
                               ("0x00000000", "4K", "tok/m_seam", "pwr/s_seam/reg0"),
                               ("0x00000000", "4K", "pwr/m_seam", "fk33_seam_0/s_axi/reg0")):
        assert ("assign_bd_address -offset %s -range %s " % (off_, rng) + asp % (sp, seg)) in con, (sp, seg)
    assert "if {$_nmr != 9} {" in con and "if {$_nmr != 8} {" in coff
    for a, g, s in G.gated_pins():
        assert "connect_bd_net [get_bd_pins %s] [get_bd_pins %s]" % (g, s) in con, (g, s)
    # the three enables, each to its own twin
    for ce, pin in (("ce_core", G.GCORE), ("ce_a", G.GACLK_A), ("ce_b", G.GBCLK)):
        assert "connect_bd_net [get_bd_pins pwr/%s] [get_bd_pins %s_ce]" % (ce, pin) in con
    # the twins: three, Buffer_with_CE, each checked against its source CLKOUT
    # (cell, outputs used before, always-on CLKOUT, gated CLKOUT): jccard_idlepwr.tcl's pairs
    assert re.findall(r"^jcc_twin (\S+) \$_mr (\d) (\d) (\d)$", on, re.M) == \
        [("clk_wiz_0", "3", "2", "3"), ("clk_wiz_a", "2", "0", "2"), ("clk_wiz_a", "3", "1", "3")]
    assert len(re.findall(r"CLKOUT\d_DRIVES \{Buffer_with_CE\}", on)) == 3
    # every monitor joins a net, the controller sits in both AXI-Lite paths, 1 ms window at clk_core
    import gen_jc_pwr_top
    for intf, _, _, pin, _ in gen_jc_pwr_top.MONITORS:
        assert "connect_bd_intf_net [get_bd_intf_pins pwr/%s] [get_bd_intf_pins %s]" % (intf, pin) in con
    assert "connect_bd_intf_net [get_bd_intf_pins pwr/m_axil] [get_bd_intf_pins axil2eng/S00_AXI]" in con
    assert re.search(r"^set_property -dict \[list CONFIG\.WIN \{%d\} CONFIG\.VOK_WIN \{%d\} "
                     r"CONFIG\.HAS_GT \{false\}\] \[get_bd_cells pwr\]$"
                     % (G.CLK_CORE_DEFAULT * 1000, G.CLK_CORE_DEFAULT * 1000), on, re.M)
    assert "connect_bd_net [get_bd_pins pwr/ext_rstn] [get_bd_pins aclk_reset/ext_reset_in]" in con
    # no power_down rewire without JC_GT_PD; with it, the tie goes and pwr drives the pin
    assert "tie_power_down" not in "\n".join(l for l in con if l.startswith("delete_bd_objs"))
    gt = G.render_tcl(P, G.CLK_CORE_DEFAULT, dict(_IPON, JC_GT_PD="1"))
    assert "CONFIG.HAS_GT {true}" in gt
    assert re.search(r"^delete_bd_objs .*\[get_bd_cells tie_power_down\]$", gt, re.M)
    assert re.search(r"^connect_bd_net \[get_bd_pins pwr/gt_pd\] \[get_bd_pins \S+/power_down\]$", gt, re.M)


def test_idle_pwr_xdc_and_top_unchanged_but_for_the_stamp():
    on, off = _outputs(_IPON), _outputs(dict(_N2ON, JC_SYSMON="1"))
    for kind in ("xdc", "top"):
        a, b = on[kind].split("\n"), off[kind].split("\n")
        assert all(re.match(r"^(#|--)", l) for l in a if l not in b), kind
        assert all(re.match(r"^(#|--)", l) for l in b if l not in a), kind


def test_idle_pwr_with_tok_cont_adds_both_and_nothing_else():
    both = _code(G.render_tcl(P, G.CLK_CORE_DEFAULT, dict(_IPON, JC_TOK_CONT="1")))
    ip = _code(G.render_tcl(P, G.CLK_CORE_DEFAULT, _IPON))
    assert [l for l in both if l not in ip] == _TC_CODE
    assert [l for l in ip if l not in both] == []


def test_pwr_top_is_current():
    import subprocess
    r = subprocess.run([sys.executable, os.path.join(REPO, "tools", "gen_jc_pwr_top.py"), "--check"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr


def test_pwr_monitor_id_widths_match_the_watched_masters():
    # BD validation refuses an ID_WIDTH mismatch (BD 41-237 ERROR, MEASURED 2026-12-03): each
    # monitor's ID width must be its master's, read from the RTL that declares the master
    import gen_jc_pwr_top as T
    eng = _read(os.path.join(REPO, "hw", "fk33", "rtl", "fk33_engine.vhd"))
    for intf, _, kind, pin, _ in T.MONITORS:
        idw = T.KINDS[kind][8]
        cell, port = pin.split("/")
        if cell == "eng":
            m = re.search(r"^\s*%s_arid\s*:\s*out\s+std_logic_vector\((\d+) downto 0\)" % port, eng, re.M)
            assert m and int(m.group(1)) + 1 == idw, (intf, pin, idw)
        else:
            assert idw == 0, (intf, pin)


# ---- plan 2026-12-03-jc-tp-phase1 Task 13: JC_TP_LEVERS ----------------------------------------
# sha256[:16] of every output of the N2 card (_N1ON + JC_BG_LEVERS=1) with the TP knob off, from
# the generator BEFORE this change (tp1's base 568de9bb, MEASURED 2026-12-03 in a detached
# worktree of that commit, through that commit's own test helpers); with the pins above they pin
# every TP-lever-off card.
_TP_OFF_SHA = {("n2on", "tcl"): "5e2e291e1c0d56a3", ("n2on", "xdc"): "0a384216064f0e61",
               ("n2on", "top"): "2cff8cfe73de4854"}


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_tp_lever_off_cards_are_byte_identical_to_before(value):
    envs = (list(_OFF_ENVS.items()) + list(_SWG_OFF_ENVS.items()) + [("swgon", _SWGON)]
            + [("normon", _NORMON), ("n1on", _N1ON), ("n2on", _N2ON)])
    for name, env in envs:
        e = dict(env) if value is None else dict(env, JC_TP_LEVERS=value)
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA.get((name, kind)) or _N1_OFF_SHA.get((name, kind))
                    or _N2_OFF_SHA.get((name, kind)) or _TP_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


def test_tp_lever_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch):
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs",
                        lambda env=None: real(env) + [("env", "JC_TP_LEVERS", None)])
    for kind, t in _outputs(_N2ON).items():
        assert _sha16(t) != _TP_OFF_SHA[("n2on", kind)], kind


# 2026-12-05: the TP card's seam windows and CAPS bit 8 (gen_jc_card.seam_tp_lines), set and
# read back on the seam cell, under the lever only
_TP_SEAM = ["set_property CONFIG.DESC_WORDS {8192} [get_bd_cells fk33_seam_0]",
            "set_property CONFIG.REL_ENT {1024} [get_bd_cells fk33_seam_0]",
            "set_property CONFIG.CAP_TP {1} [get_bd_cells fk33_seam_0]",
            "jcc_want fk33_seam_0 DESC_WORDS 8192",
            "jcc_want fk33_seam_0 REL_ENT 1024",
            "jcc_want fk33_seam_0 CAP_TP 1"]


def test_tp_lever_on_differs_in_the_stamp_the_model_package_and_the_seam_windows_only():
    # TP_RES3 / TP_EMU reach the card top through gen_fk33_card.py (FK33_TP_LEVERS); in
    # gen_jc_card.py's own outputs the lever is a stamp row, the BD's model package, which
    # is the TP die's half shape (model_cfg_pkg_QWEN38_27B_TP2.vhd), and the seam's program
    # windows plus CAP_TP (2026-12-05)
    on, off = _outputs(dict(_N2ON, JC_TP_LEVERS="1")), _outputs(_N2ON)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        code = [l for l in added + removed if not re.match(r"^(#|--)", l)]
        if kind == "tcl":
            pkg = [l for l in code if l not in _TP_SEAM]
            assert pkg and all("model_cfg_pkg_QWEN38_27B" in l for l in pkg), pkg
            assert any("model_cfg_pkg_QWEN38_27B_TP2.vhd" in l for l in added), added
            assert [l for l in added if l in _TP_SEAM] == _TP_SEAM, added
            # the read-back follows the seam's creation and the window settings
            assert b.index(_TP_SEAM[3]) > b.index(_TP_SEAM[0]) > min(
                i for i, l in enumerate(b) if "create_bd_cell -type module -reference fk33_seam" in l)
        else:
            assert code == [], (kind, code)
        assert any(re.search(r"env\s+JC_TP_LEVERS\s*=\s*1$", l) for l in added), (kind, added)


def test_tp_lever_reaches_jc_card_env_and_pcieep_env_and_needs_bg_levers():
    on_env = dict(_N2ON, JC_TP_LEVERS="1")
    assert G.tp_levers({}) is False and G.tp_levers(_N2ON) is False
    assert G.tp_levers(on_env) is True
    on = G.jc_card_env(on_env)
    assert on["FK33_TP_LEVERS"] == "1" and on["FK33_MODEL"] == "QWEN38_27B_TP2"
    assert ({k: v for k, v in on.items() if k not in ("FK33_TP_LEVERS", "FK33_MODEL")}
            == {k: v for k, v in G.jc_card_env(_N2ON).items() if k != "FK33_MODEL"})
    assert G.jc_card_env(_N2ON)["FK33_MODEL"] == "QWEN38_27B"
    assert G.pcieep_env(200, on_env)["FK33_MODEL"] == "QWEN38_27B_TP2"
    assert G.pcieep_env(200, _N2ON)["FK33_MODEL"] == "QWEN38_27B"
    assert G.pkg_rel(on_env) == "hw/fk33/gen/model_cfg_pkg_QWEN38_27B_TP2.vhd"
    assert G.pkg_rel(_N2ON) == G.PKG_REL
    assert ("env", "JC_TP_LEVERS", "1") in G.stamp_inputs(on_env)
    assert all(n != "JC_TP_LEVERS" for _, n, _ in G.stamp_inputs(_N2ON))
    for bad, msg in ((dict(_N1ON, JC_TP_LEVERS="1"), "JC_TP_LEVERS=1 needs JC_BG_LEVERS=1"),
                     ({"JC_TP_LEVERS": "1"}, "needs"),
                     (dict(_N2ON, JC_TP_LEVERS="2"), "JC_TP_LEVERS='2'; it is 0 or 1")):
        with pytest.raises(SystemExit) as e:
            G.tp_levers(bad)
        assert msg in str(e.value), (bad, e.value)


# ---- 2026-12-05: the TP card's capacities, pinned to the program the generator emits ---------
def _tp_programs():
    sys.path.insert(0, os.path.join(REPO, "tools"))
    import gen_layer_program as GL
    s = GL.QWEN38_27B_TP2
    out = []
    for rng, lm in (((0, 32), False), ((33, 63), True)):
        st = GL.build_plan(s, lm_windows=GL.lmhead_windows(s), blocks=rng, lmhead=lm, tp_emu=True)
        out.append((len(st), sum(1 for x in st if x.opcode == GL.OP_A_JOB)))
    return out


def test_tp_seam_windows_hold_both_dies_tp_programs_and_the_default_does_not():
    progs = _tp_programs()
    assert progs == [(877, 612), (837, 587)], progs          # MEASURED 2026-12-05
    steps = max(n for n, _ in progs)
    assert steps <= G.TP_SEAM_STEPS < 2 ** 11                # STEP_W 11 (rtl/fk33_seam.vhd)
    assert 8 * G.TP_SEAM_STEPS * 2 < 2 ** 16                 # WIN_ADDR / d_raddr are 16 bits
    # the default seam (REL_ENT 576, rtl/fk33_seam.vhd) would refuse the TP program at GO
    seam = _read(os.path.join(REPO, "rtl", "fk33_seam.vhd"))
    rel = int(re.search(r"REL_ENT\s*:\s*positive\s*:=\s*(\d+)", seam).group(1))
    dw = int(re.search(r"DESC_WORDS\s*:\s*positive\s*:=\s*(\d+)", seam).group(1))
    assert (rel, dw) == (576, 4608) and steps > rel


def test_tp_a_n_jobs_covers_the_tp_program_and_the_card_default_does_not():
    import importlib.util
    progs = _tp_programs()
    src = _read(os.path.join(REPO, "hw", "fk33", "gen_fk33_card.py"))
    n = int(re.search(r"^TP_A_N_JOBS = (\d+)$", src, re.M).group(1))
    assert n == max(j for _, j in progs) == 612
    top = _read(os.path.join(REPO, "tools", "gen_cardtop.py"))
    assert re.search(r"A_N_JOBS : positive := 311;", top)        # the levers-off default
    assert '"--generic", "A_N_JOBS=%d" % TP_A_N_JOBS' in src
    # bound only under the lever: the line sits inside the `if TP_LEVERS_ENV == "1":` block
    blk = src[src.index("TP_A_N_JOBS = 612"):]
    blk = blk[:blk.index("\n\n")]
    assert 'if TP_LEVERS_ENV == "1":' in blk and "A_N_JOBS=%d" in blk


# ---- plan 2026-12-05-jc-tp-phase3 Task 7: JC_TP_LINK -------------------------------------------
# sha256[:16] of every output of the TP phase 1 card (_N2ON + JC_TP_LEVERS=1) with the phase 3 knob
# off, from the generator BEFORE this change (tp1 efcabcaf, MEASURED 2026-12-05 in a detached
# worktree of that commit through its own helpers); with every pin above they pin each
# JC_TP_LINK-off card.
_TP1ON = dict(_N2ON, JC_TP_LEVERS="1")
_TPL_OFF_SHA = {("tp1on", "tcl"): "bdf2376818d71653", ("tp1on", "xdc"): "a136cb8423461fd0",
                ("tp1on", "top"): "3ac7f5d78d0e2a20"}
_TPLON = dict(_TP1ON, JC_TP_LINK="1")


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_tp_link_off_cards_are_byte_identical_to_before(value):
    envs = (list(_OFF_ENVS.items()) + list(_SWG_OFF_ENVS.items()) + [("swgon", _SWGON)]
            + [("normon", _NORMON), ("n1on", _N1ON), ("n2on", _N2ON), ("tp1on", _TP1ON)])
    for name, env in envs:
        e = dict(env) if value is None else dict(env, JC_TP_LINK=value)
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA.get((name, kind)) or _N1_OFF_SHA.get((name, kind))
                    or _N2_OFF_SHA.get((name, kind)) or _TP_OFF_SHA.get((name, kind))
                    or _TPL_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


def test_tp_link_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch):
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs",
                        lambda env=None: real(env) + [("env", "JC_TP_LINK", None)])
    for kind, t in _outputs(_TP1ON).items():
        assert _sha16(t) != _TPL_OFF_SHA[("tp1on", kind)], kind


def test_tp_link_reaches_jc_card_env_and_the_stamp_and_needs_tp_levers_and_50_mhz(monkeypatch):
    assert G.tp_link({}) is False and G.tp_link(_TP1ON) is False
    assert G.tp_link(_TPLON) is True
    on, off = G.jc_card_env(_TPLON), G.jc_card_env(_TP1ON)
    assert on.pop("FK33_TP_LINK") == "1" and on == off
    assert ("env", "JC_TP_LINK", "1") in G.stamp_inputs(_TPLON)
    assert all(n != "JC_TP_LINK" for _, n, _ in G.stamp_inputs(_TP1ON))
    # 2026-12-05 floor ruling: 50 MHz (the lowest clock the RX backlog bench measured; the card's
    # 125 MHz passes; below 50 the clock range itself refuses)
    assert G.TP_LINK_MIN_MHZ == 50
    for ok in ("50", "125", "166", "200"):
        assert G.tp_link(dict(_TPLON, JC_CLK_CORE_MHZ=ok)) is True, ok
    for bad, msg in ((dict(_N2ON, JC_TP_LINK="1"), "JC_TP_LINK=1 needs JC_TP_LEVERS=1"),
                     ({"JC_TP_LINK": "1"}, "needs"),
                     (dict(_TPLON, JC_CLK_CORE_MHZ="49"), "JC_CLK_CORE_MHZ=49 is outside 50..250"),
                     (dict(_TP1ON, JC_TP_LINK="2"), "JC_TP_LINK='2'; it is 0 or 1")):
        with pytest.raises(SystemExit) as e:
            G.tp_link(bad)
        assert msg in str(e.value), (bad, e.value)
    # teeth for the TP floor itself (it coincides with the range today): raised above 125 it
    # refuses the card clock with its own message, and the clock at the floor passes
    monkeypatch.setattr(G, "TP_LINK_MIN_MHZ", 126)
    with pytest.raises(SystemExit) as e:
        G.tp_link(dict(_TPLON, JC_CLK_CORE_MHZ="125"))
    assert "JC_TP_LINK=1 needs JC_CLK_CORE_MHZ >= 126 (got 125)" in str(e.value), e.value
    assert G.tp_link(dict(_TPLON, JC_CLK_CORE_MHZ="126")) is True


def test_tp_link_seam_lines_add_cap_tp3_only_under_the_knob():
    on, off = G.seam_tp_lines(P, _TPLON), G.seam_tp_lines(P, _TP1ON)
    assert [l for l in on if l not in off] == [
        "# JC_TP_LINK=1: CAPS_FLAGS bit 9 reports a TP phase 3 card (CAP_TP3).",
        "set_property CONFIG.CAP_TP3 {1} [get_bd_cells fk33_seam_0]",
        "jcc_want fk33_seam_0 CAP_TP3 1"]
    assert [l for l in off if l not in on] == []
    assert all("CAP_TP3" not in l for l in off)


def _tp3_programs():
    sys.path.insert(0, os.path.join(REPO, "tools"))
    import gen_layer_program as GL
    s = GL.QWEN38_27B_TP2
    out = []
    for d in (0, 1):
        st = GL.build_plan(s, lm_windows=GL.lmhead_windows(s), blocks=(0, s.blocks - 1),
                           lmhead=True, tp_emu=False, tp_die=d)
        out.append((len(st), sum(1 for x in st if x.opcode == GL.OP_A_JOB)))
    return out


def test_tp_link_seam_windows_hold_both_dies_phase3_programs():
    # plan Task 7 "the seam windows from Task 1's MEASURED step count": 985 / 986 steps, 599 / 600
    # A jobs (MEASURED 2026-12-05, tp1-ledger fifth agent); the phase 1 windows (1024) hold them
    progs = _tp3_programs()
    assert progs == [(985, 599), (986, 600)], progs
    assert max(n for n, _ in progs) <= G.TP_SEAM_STEPS
    src = _read(os.path.join(REPO, "hw", "fk33", "gen_fk33_card.py"))
    assert max(j for _, j in progs) <= int(re.search(r"^TP_A_N_JOBS = (\d+)$", src, re.M).group(1))


# ---- Task 7: the phase 3 card's block design (eight cores, tpl, tok without its link) -----------
_BSDL = "/tools/Xilinx/2023.2/Vivado/2023.2/data/parts/xilinx/virtexuplusHBM/public/bsdl/xcvu35p_fsvh2104.bsd"


def test_tp_link_bd_replaces_the_pp_core_with_tpl_and_eight_cores():
    on, off = _outputs(_TPLON), _outputs(_TP1ON)
    tcl = on["tcl"]
    assert "create_bd_cell -type ip -vlnv xilinx.com:ip:aurora_64b66b:12.0 aur\n" in off["tcl"]
    assert "create_bd_cell -type ip -vlnv xilinx.com:ip:aurora_64b66b:12.0 aur\n" not in tcl
    assert re.findall(r"^create_bd_cell -type ip -vlnv xilinx\.com:ip:aurora_64b66b:12\.0 (\S+)$", tcl, re.M) \
        == ["aurtp%d" % k for k in range(8)]
    assert tcl.count("create_bd_cell -type module -reference jc_tp_top tpl\n") == 1
    assert "set_property CONFIG.HAS_LINK {false} [get_bd_cells tok]" in tcl
    assert "jcc_want tok HAS_LINK false" in tcl
    # jccard_tp3d (2026-12-06): tok's user_clk and init_clk on its own aclk (clk_out3), never on the
    # GTG init_clk, so its dead link side crosses nothing (the PP card keeps both on the link clocks)
    # (the TP text has a variable-endpoint connect line, so _nets cannot parse it: read the lines)
    def drv(text, pin):
        return re.findall(r"^connect_bd_net \[get_bd_pins (\S+)\] \[get_bd_pins %s\]$" % re.escape(pin),
                          text, re.M)
    for pin in ("tok/aclk", "tok/user_clk", "tok/init_clk"):
        assert drv(tcl, pin) == [G.CORE_CLK], (pin, drv(tcl, pin))
    assert drv(off["tcl"], "tok/user_clk") == ["%s/user_clk_out" % G.AUR_CELL]
    assert drv(off["tcl"], "tok/init_clk") == ["%s/init_clk" % G.GTG_CELL]
    assert "set_property -dict [list CONFIG.CLK_MHZ {200} CONFIG.GADDR_W {11}] [get_bd_cells tpl]" in tcl
    # each SupportLevel-0 core shares the COMMON and clocks of its quad's SupportLevel-1 core
    for k in range(1, 8, 2):
        assert "# aurtp%d (SupportLevel 0) takes aurtp%d's COMMON, refclk and user clock" % (k, k - 1) in tcl
    for k in range(8):
        sl1 = k - k % 2
        assert "connect_bd_net [get_bd_pins aurtp%d/user_clk_out] [get_bd_pins tpl/aur%d_user_clk]" % (sl1, k) in tcl
        assert "set _acfg [jc_tp_aurora_config %d 10.3125 card]" % k in tcl
        assert "set_property name gt_tx%d [get_bd_intf_ports GT_SERIAL_TX_0]" % k in tcl
    assert [int(q) for q in re.findall(r"set_property name gt_refclk(\d) \[get_bd_intf_ports GT_DIFF_REFCLK1_0\]", tcl)] \
        == [0, 1, 2, 3]
    # the host page and the module-reference count
    assert "set_property CONFIG.NUM_MI 5 [get_bd_cells axil2eng]" in tcl
    assert "connect_bd_intf_net [get_bd_intf_pins axil2eng/M04_AXI] [get_bd_intf_pins tpl/s_ctl]" in tcl
    assert re.search(r"assign_bd_address -offset 0x00030000 -range 4K .*\{tpl/s_ctl/reg0\}", tcl)
    assert re.search(r"foreach \{sp want\} \{[^\n]* ctl/m_axil 5 ", tcl)
    assert "if {$_nmr != %d} {" % (G.N_MODULE_REFS + 1) in tcl
    assert "set_property CONFIG.CAP_TP3 {1} [get_bd_cells fk33_seam_0]" in tcl
    # the face after the card cell, before the address map
    i = tcl.index("# ---- TP phase 3: the card's TP face")
    assert tcl.index("create_bd_cell -type module -reference fk33_card") < i < tcl.index("# ---- address map")


def test_tp_link_face_is_the_card_tops_and_jc_tp_tops_and_the_wrappers():
    face = G.tp_face()
    jct = _read(os.path.join(REPO, "rtl", "jc_tp_top.vhd"))
    for n, d in face:
        assert re.search(r"^\s+%s\s*:\s*%s\b" % (n, "in" if d == "out" else "out"), jct, re.M), n
    tcl = _outputs(_TPLON)["tcl"]
    assert ("foreach n {%s} {" % " ".join(n for n, _ in face)) in tcl
    assert len(face) == 36 and G.tp_gaddr_w(P) == 11


def test_tp_link_top_and_xdc_have_eight_cores_and_four_refclks():
    on = _outputs(_TPLON)
    names = [n for n, _, _ in G.gt_top_ports(_TPLON)]
    assert len(names) == 8 * 4 + 4 * 2
    for n in names:
        assert re.search(r"^\s+%s\s+: (in|out)\s+std_logic" % n, on["top"], re.M), n
    assert "gt_refclk_clk_p" not in on["top"] and "gt_tx_txp" not in on["top"]
    pins = re.findall(r"^set_property PACKAGE_PIN (\w+) \[get_ports gt_refclk(\d)_clk_p\]$", on["xdc"], re.M)
    assert [q for _, q in pins] == ["0", "1", "2", "3"]
    if os.path.exists(_BSDL):
        # the oracle: Xilinx's own pin map, read here independently of aurora_cfg.tcl
        bsd = _read(_BSDL)
        for pin, q in pins:
            assert re.search(r'"MGTREFCLK0P_%d:%s,' % (124 + int(q), pin), bsd), (q, pin)
    assert "[get_ports gt_refclk_clk_p]" not in on["xdc"]


# ---- jccard_tp3a (2026-12-05) refused at the BD: "aurtp0 inputs with no net: gt_txpolarity" ----
# gt_txpolarity is in aurora_ties.MAPPED (the PP card drives it from tok), so the tie loop skipped it
# and nothing in tp_core_lines connected it.  The oracle below enumerates the Aurora core's inputs
# (aurora_core_ports: the committed wrapper, generated from the IP's own stub) and requires every one
# to be either tied (aurora_ties), driven by a connect line on EVERY core, or an interface member.
_TP_INTF_IN = {"gt_refclk1_p", "gt_refclk1_n", "rxp", "rxn",
               "s_axi_tx_tdata", "s_axi_tx_tkeep", "s_axi_tx_tlast", "s_axi_tx_tvalid"}
# the Task 7 IP generation's SupportLevel 0 stub (scratch, not committed): read when present
_SL0_STUB = ("/mnt/storage/fk33_builds/scratch/tp1/t7/ipgen/out/prj/aur.gen/sources_1/ip/aur_y2_sl0/"
             "aur_y2_sl0_stub.vhdl")


def _tp_core_open_inputs(tcl, ports, sl0=False):
    """Per core k, the inputs of `ports` that no tie and no connect line in `tcl` drives."""
    import importlib
    T = importlib.import_module("aurora_ties")
    share_in = [i for _, i in G.TP_SHARE]
    bad = []
    for k in range(8):
        cell = G.TP_AUR % k
        for name, d, w in ports:
            if d != "in" or name in _TP_INTF_IN or name.startswith("s_axi_"):
                continue
            if name not in T.MAPPED and T.tie_value(name, w or 1, 1) is not None \
                    and ("create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 tie_tp_%s\n" % name) in tcl:
                continue
            if re.search(r"^connect_bd_net \[get_bd_pins [\w/]+\] \[get_bd_pins %s/%s\]$" % (cell, name), tcl, re.M):
                continue
            if sl0 and k % 2 and any(re.fullmatch(i.replace("*", r"\w*"), name) for i in share_in):
                continue
            bad.append("%s/%s" % (cell, name))
    return bad


def test_tp_link_every_aurora_input_is_tied_or_connected_on_every_core():
    sys.path.insert(0, os.path.join(REPO, "hw", "jc", "link"))
    tcl = _outputs(_TPLON)["tcl"]
    ports = G.aurora_core_ports()
    assert "gt_txpolarity" in [n for n, d, _ in ports if d == "in"]
    assert _tp_core_open_inputs(tcl, ports) == []
    # attribution control: the pre-fix BD (no txpolarity connect) names exactly gt_txpolarity on all eight
    pre = re.sub(r"^connect_bd_net \[get_bd_pins tpl/aur\d_txpol\] \[get_bd_pins aurtp\d/gt_txpolarity\]\n", "",
                 tcl, flags=re.M)
    assert pre != tcl
    assert _tp_core_open_inputs(pre, ports) == ["aurtp%d/gt_txpolarity" % k for k in range(8)]


@pytest.mark.skipif(not os.path.exists(_SL0_STUB), reason="Task 7's SupportLevel 0 stub not on this machine")
def test_tp_link_sl0_stub_inputs_are_all_driven():
    sys.path.insert(0, os.path.join(REPO, "hw", "jc", "link"))
    stub = _read(_SL0_STUB)
    ports = [(m.group(1), m.group(2), None if m.group(3) is None else abs(int(m.group(3)) - int(m.group(4))) + 1)
             for m in re.finditer(r"^\s+(\w+) : (in|out) STD_LOGIC(?:_VECTOR \( (\d+) (?:downto|to) (\d+) \))?", stub, re.M)]
    assert len([p for p in ports if p[1] == "in"]) == 50
    tcl = _outputs(_TPLON)["tcl"]
    # only the odd (SupportLevel 0) cores carry these pins; the even ones are the committed wrapper's
    odd_open = [b for b in _tp_core_open_inputs(tcl, ports, sl0=True) if int(b[5]) % 2]
    assert odd_open == [], odd_open


def test_tp_link_txpol_register_drives_each_core_and_the_lane_table_must_match_its_reset():
    tcl = _outputs(_TPLON)["tcl"]
    jct = _read(os.path.join(REPO, "rtl", "jc_tp_top.vhd"))
    for k in range(8):
        assert tcl.count("connect_bd_net [get_bd_pins tpl/aur%d_txpol] [get_bd_pins aurtp%d/gt_txpolarity]\n"
                         % (k, k)) == 1
        assert re.search(r"^\s+aur%d_txpol\s+: out std_logic;" % k, jct, re.M), k
    assert "tie_tp_gt_txpolarity" not in tcl
    assert re.search(r"^--\s+0x048 TXPOL\s+RW\b", jct, re.M)
    # the emitted refusal, run in tclsh against the real aurora_cfg.tcl: passes as committed, refuses
    # a table with core 5 inverted (the tooth)
    import subprocess
    chk = tcl[tcl.index("if {[jc_tp_txpol_mask] != 0} {"):]
    chk = chk[:chk.index("\n}\n") + 3]
    src = "source %s\n" % os.path.join(REPO, "hw", "jc", "link", "aurora_cfg.tcl")
    def run(pre):
        s = src + pre + "if {[catch {\n" + chk + "} e]} { puts \"REFUSED $e\"; exit 1 }\nputs TXPOL_OK\n"
        return subprocess.run(["tclsh"], input=s, capture_output=True, text=True)
    ok = run("")
    assert ok.returncode == 0 and "TXPOL_OK" in ok.stdout, (ok.stdout, ok.stderr)
    r = run("dict set JC_TP_CORES 5 {10 1 0}\n")
    assert r.returncode == 1 and "REFUSED JCCARD_TP_LINK FAIL" in r.stdout and "mask is 32" in r.stdout, r.stdout


def test_tp_link_txpol_crossing_is_bounded_under_the_rtls_names():
    # jc_tp_top's gpol[k].tpol_s (aclk -> core k's user clock) is bounded and allowed by name; the
    # names must be the RTL's, and build_card's bound floor counts one TXPOL bound per core
    jct = _read(os.path.join(REPO, "rtl", "jc_tp_top.vhd"))
    assert re.search(r"^\s+gpol : for k in 0 to NCORE-1 generate\n\s+signal tpol_s : std_logic_vector\(1 downto 0\)",
                     jct, re.M)
    assert re.search(r"^\s+process\(aur_clk\(k\)\) is$", jct, re.M)
    lt = _read(os.path.join(REPO, "hw", "jc", "link", "jc_link_timing.tcl"))
    cdc = lt[lt.index("proc jlk_tp_cdc "):lt.index("proc jlk_tp_allowed ")]
    alw = lt[lt.index("proc jlk_tp_allowed "):lt.index("proc jlk_tp_exc_audit ")]
    assert 'incr n [jlk_tp_bound "${pre}gpol?${k}?.tpol_s_reg*" $clk_a $pu]' in cdc
    assert 'lappend ok "${pre}gpol?${k}?.tpol_s_reg*"' in alw
    bc = _read(os.path.join(HERE, "build_card.tcl"))
    assert "if {$::tp_bounds < 8 * 10 + 2}" in bc


def test_tp_link_refuses_idle_power():
    with pytest.raises(SystemExit) as e:
        G.tp_link(dict(_TPLON, JC_IDLE_PWR="1"))
    assert "JC_IDLE_PWR=1" in str(e.value)


def test_tp_aurora_config_proc_places_core_k_on_channel_2k_with_alternating_support_levels():
    tcl = ("source %s\n" % os.path.join(REPO, "hw", "jc", "link", "aurora_cfg.tcl")
           + "for {set k 0} {$k < 8} {incr k} { set d [jc_tp_aurora_config $k 10.3125 card]; "
           "puts \"$k [dict get $d CONFIG.C_START_LANE] [dict get $d CONFIG.C_START_QUAD] "
           "[dict get $d CONFIG.SupportLevel] [llength [lsearch -all -glob $d CONFIG.C_GT_LOC_*]]\" }\n")
    import subprocess
    r = subprocess.run(["tclsh"], input=tcl, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    rows = [l.split() for l in r.stdout.splitlines()]
    assert rows == [[str(k), "X0Y%d" % (2 * k), "Quad_X0Y%d" % (k // 2), str(1 - k % 2), "0"]
                    for k in range(8)], rows


def test_tp_link_stamp_regex_of_build_card_reads_the_real_bds_and_the_unanchored_mutant_does_not():
    # build_card.tcl's jcc_tp_link_on regex, run in tclsh on REAL rendered BDs: on for the phase 3
    # BD, off for the phase 1 BD and for a phase 1 BD that merely MENTIONS the knob in a comment
    # (the reproduce-line shape); the unanchored mutant reads that one as on
    import subprocess
    bc = _read(os.path.join(HERE, "build_card.tcl"))
    m = re.search(r"regexp -line (\{\^#[^\n]*?JC_TP_LINK[^\n]*?\$\}) \$t", bc)
    assert m, "jcc_tp_link_on's regex not found"
    rx = m.group(1)
    mut = "{JC_TP_LINK\\s*=\\s*1}"
    on, off = _outputs(_TPLON)["tcl"], _outputs(_TP1ON)["tcl"]
    decoy = off.replace("create_bd_design jcc\n",
                        "create_bd_design jcc\n# a TP card would be built with JC_TP_LINK=1 (not this one)\n")
    import tempfile
    def run(regex, text):
        with tempfile.NamedTemporaryFile("w", suffix=".tcl", delete=False) as f:
            f.write(text)
        r = subprocess.run(["tclsh"], input="set fh [open %s]; set t [read $fh]; close $fh\n"
                           "puts [regexp -line %s $t]\n" % (f.name, regex), capture_output=True, text=True)
        os.unlink(f.name)
        assert r.returncode == 0, r.stderr
        return r.stdout.strip()
    assert (run(rx, on), run(rx, off), run(rx, decoy)) == ("1", "0", "0")
    assert run(mut, decoy) == "1"          # the mutant is fooled: the anchor is what refuses it


# ---- jccard_tp3h: the GT settings from tpl, the RX diagnostics and the QPLL locks into tpl ----------
def test_tp3h_gt_settings_and_diagnostics_are_wired_and_not_tied():
    tcl = _outputs(_TPLON)["tcl"]
    for k in range(8):
        for pin, suf in G.TP_GT_DRIVEN:
            assert "connect_bd_net [get_bd_pins tpl/aur%d_%s] [get_bd_pins aurtp%d/%s]" % (k, suf, k, pin) in tcl
        for pin, suf in G.TP_DIAG_IN:
            assert "connect_bd_net [get_bd_pins aurtp%d/%s] [get_bd_pins tpl/aur%d_%s]" % (k, pin, k, suf) in tcl
    for q in range(4):
        assert "connect_bd_net [get_bd_pins aurtp%d/gt_qplllock] [get_bd_pins tpl/qpll%d_lock]" % (2 * q, q) in tcl
    for k in (1, 3, 5, 7):
        assert "[get_bd_pins aurtp%d/gt_qplllock]" % k not in tcl
    for pin, _ in G.TP_GT_DRIVEN:
        assert "tie_tp_%s " % pin not in tcl and "tie_tp_%s\n" % pin not in tcl, pin
    # the other ties stay
    assert "create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 tie_tp_gt_rxcdrhold" in tcl


def test_tp3h_gt_reset_constants_equal_the_tp3g_ties(tmp_path):
    assert G.tp_gt_reset_check() == {"gt_txdiffctrl": "11000", "gt_txprecursor": "00000",
                                     "gt_txpostcursor": "00000", "gt_rxlpmen": "0"}
    top = _read(os.path.join(REPO, "rtl", "jc_tp_top.vhd"))
    for old, new in (('TXDIFF_RST  : std_logic_vector(4 downto 0) := "11000"',
                      'TXDIFF_RST  : std_logic_vector(4 downto 0) := "11001"'),
                     ("RXLPMEN_RST : std_logic := '0'", "RXLPMEN_RST : std_logic := '1'")):
        mut = top.replace(old, new, 1)
        assert mut != top
        p = tmp_path / "jc_tp_top.vhd"
        p.write_text(mut)
        with pytest.raises(SystemExit) as e:
            G.tp_gt_reset_check(str(p))
        assert "power-up would differ" in str(e.value)


# ---- 2026-12-08 (c-levers): JC_C_LEVERS -----------------------------------------------------
# sha256[:16] of every output of the TP phase 3 card (_TPLON) and of jccard_tp3h's own environment
# (_TPLON + JC_SYSMON, the gtg refclk, 10.3125 Gb/s) with JC_C_LEVERS off, from the generator
# BEFORE this change (HEAD 971c9d4e's gen_jc_card.py and gen_pcieep.py swapped into this tree,
# the same _outputs(); MEASURED 2026-12-08, and unchanged after).  With every pin above they pin
# each JC_C_LEVERS-off card this repo builds.
_TP3H = dict(_TPLON, JC_SYSMON="1", JC_LINK_REFCLK="gtg", JC_LINK_RATE="10.3125")
_C_OFF_SHA = {("tplon", "tcl"): "b763bc6c0d009126", ("tplon", "xdc"): "825a69196a587663",
              ("tplon", "top"): "de9763bfe8fb2f94",
              ("tp3h", "tcl"): "39c991ab129dadab", ("tp3h", "xdc"): "1272598f032c6730",
              ("tp3h", "top"): "3bff91ed0cfe070e"}


@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_c_levers_off_cards_are_byte_identical_to_before(value):
    envs = (list(_OFF_ENVS.items()) + [("swgon", _SWGON), ("normon", _NORMON), ("n1on", _N1ON),
            ("n2on", _N2ON), ("tp1on", _TP1ON), ("tplon", _TPLON), ("tp3h", _TP3H)])
    for name, env in envs:
        e = dict(env) if value is None else dict(env, JC_C_LEVERS=value)
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA.get((name, kind)) or _N1_OFF_SHA.get((name, kind))
                    or _N2_OFF_SHA.get((name, kind)) or _TP_OFF_SHA.get((name, kind))
                    or _TPL_OFF_SHA.get((name, kind)) or _C_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


def test_c_levers_off_identity_teeth_an_unset_stamp_row_moves_every_output(monkeypatch):
    real = G.stamp_inputs
    monkeypatch.setattr(G, "stamp_inputs",
                        lambda env=None: real(env) + [("env", "JC_C_LEVERS", None)])
    for kind, t in _outputs(_TP3H).items():
        assert _sha16(t) != _C_OFF_SHA[("tp3h", kind)], kind


@pytest.mark.parametrize("base", ["tp3h", "plain"])
def test_c_levers_on_differs_only_in_the_stamp(base):
    # the four generics reach the card top through gen_fk33_card.py (FK33_C_LEVERS); in
    # gen_jc_card.py's own outputs the lever is a stamp row and nothing else
    env = _TP3H if base == "tp3h" else {}
    on, off = _outputs(dict(env, JC_C_LEVERS="1")), _outputs(env)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in added + removed), (kind, added, removed)
        assert any(re.search(r"env\s+JC_C_LEVERS\s*=\s*1$", l) for l in added), (kind, added)


def test_c_levers_reach_jc_card_env_and_the_stamp_and_need_nothing_else():
    assert G.c_levers({}) is False and G.c_levers(_TP3H) is False
    for env in ({}, _TP3H, _N2ON):
        on_env = dict(env, JC_C_LEVERS="1")
        assert G.c_levers(on_env) is True
        on, off = G.jc_card_env(on_env), G.jc_card_env(env)
        assert on.pop("FK33_C_LEVERS") == "1" and on == off
        assert ("env", "JC_C_LEVERS", "1") in G.stamp_inputs(on_env)
        assert all(n != "JC_C_LEVERS" for _, n, _ in G.stamp_inputs(env))
    with pytest.raises(SystemExit) as e:
        G.c_levers({"JC_C_LEVERS": "2"})
    assert "JC_C_LEVERS='2'; it is 0 or 1" in str(e.value), e.value


def test_c_levers_card_is_jc_compares_with_the_stamp_row_present_only_when_on(tmp_path):
    import genstamp
    on_env = dict(_TP3H, JC_C_LEVERS="1")
    rows_on = [("env", k, v) for k, v in sorted(G.jc_card_env(on_env).items())]
    rows_off = [("env", k, v) for k, v in sorted(G.jc_card_env(_TP3H).items())]
    for rows, env, want in ((rows_on, on_env, True), (rows_off, _TP3H, True),
                            (rows_off, on_env, False), (rows_on, _TP3H, False)):
        f = tmp_path / "c.vhd"
        f.write_text("-- GENERATED\n" + genstamp.stamp(["python3", "x"], rows, comment="--") + "\n")
        assert G.card_is_jc(str(f), env)[0] is want, (env, want)


# ---- 2026-12-09 (norm-fuse): JC_NFUSE_LEVERS ------------------------------------------------
@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_nfuse_off_cards_are_byte_identical_to_before(value):
    envs = (list(_OFF_ENVS.items()) + [("swgon", _SWGON), ("normon", _NORMON), ("n1on", _N1ON),
            ("n2on", _N2ON), ("tp1on", _TP1ON), ("tplon", _TPLON), ("tp3h", _TP3H)])
    for name, env in envs:
        e = dict(env) if value is None else dict(env, JC_NFUSE_LEVERS=value)
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA.get((name, kind)) or _N1_OFF_SHA.get((name, kind))
                    or _N2_OFF_SHA.get((name, kind)) or _TP_OFF_SHA.get((name, kind))
                    or _TPL_OFF_SHA.get((name, kind)) or _C_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


def test_nfuse_on_differs_only_in_the_stamp():
    on, off = _outputs(dict(_TP3H, JC_NFUSE_LEVERS="1")), _outputs(_TP3H)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in added + removed), (kind, added, removed)
        assert any(re.search(r"env\s+JC_NFUSE_LEVERS\s*=\s*1$", l) for l in added), (kind, added)


def test_nfuse_reaches_jc_card_env_and_the_stamp_and_needs_the_norm_lever():
    assert G.nfuse_levers({}) is False and G.nfuse_levers(_TP3H) is False
    for env in (_TP3H, _N2ON, _NORMON):
        on_env = dict(env, JC_NFUSE_LEVERS="1")
        assert G.nfuse_levers(on_env) is True
        on, off = G.jc_card_env(on_env), G.jc_card_env(env)
        assert on.pop("FK33_NFUSE_LEVERS") == "1" and on == off
        assert ("env", "JC_NFUSE_LEVERS", "1") in G.stamp_inputs(on_env)
        assert all(n != "JC_NFUSE_LEVERS" for _, n, _ in G.stamp_inputs(env))
    with pytest.raises(SystemExit) as e:
        G.nfuse_levers({"JC_NFUSE_LEVERS": "2"})
    assert "JC_NFUSE_LEVERS='2'; it is 0 or 1" in str(e.value), e.value
    with pytest.raises(SystemExit) as e:
        G.nfuse_levers({"JC_NFUSE_LEVERS": "1"})
    assert "needs JC_NORM_LEVERS=1" in str(e.value), e.value


# ---- 2026-12-09 (xdirect): JC_XDIRECT_LEVERS ------------------------------------------------
@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_xdirect_off_cards_are_byte_identical_to_before(value):
    envs = (list(_OFF_ENVS.items()) + [("swgon", _SWGON), ("normon", _NORMON), ("n1on", _N1ON),
            ("n2on", _N2ON), ("tp1on", _TP1ON), ("tplon", _TPLON), ("tp3h", _TP3H)])
    for name, env in envs:
        e = dict(env) if value is None else dict(env, JC_XDIRECT_LEVERS=value)
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA.get((name, kind)) or _N1_OFF_SHA.get((name, kind))
                    or _N2_OFF_SHA.get((name, kind)) or _TP_OFF_SHA.get((name, kind))
                    or _TPL_OFF_SHA.get((name, kind)) or _C_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


def test_xdirect_on_differs_only_in_the_stamp():
    on, off = _outputs(dict(_TP3H, JC_XDIRECT_LEVERS="1")), _outputs(_TP3H)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in added + removed), (kind, added, removed)
        assert any(re.search(r"env\s+JC_XDIRECT_LEVERS\s*=\s*1$", l) for l in added), (kind, added)


def test_xdirect_reaches_jc_card_env_and_the_stamp_and_needs_the_a_levers():
    assert G.xdirect_levers({}) is False and G.xdirect_levers(_TP3H) is False
    for env in (_TP3H, _N2ON, _NORMON):
        on_env = dict(env, JC_XDIRECT_LEVERS="1")
        assert G.xdirect_levers(on_env) is True
        on, off = G.jc_card_env(on_env), G.jc_card_env(env)
        assert on.pop("FK33_XDIRECT_LEVERS") == "1" and on == off
        assert ("env", "JC_XDIRECT_LEVERS", "1") in G.stamp_inputs(on_env)
        assert all(n != "JC_XDIRECT_LEVERS" for _, n, _ in G.stamp_inputs(env))
    with pytest.raises(SystemExit) as e:
        G.xdirect_levers({"JC_XDIRECT_LEVERS": "2"})
    assert "JC_XDIRECT_LEVERS='2'; it is 0 or 1" in str(e.value), e.value
    with pytest.raises(SystemExit) as e:
        G.xdirect_levers({"JC_XDIRECT_LEVERS": "1"})
    assert "needs JC_A_LEVERS=1" in str(e.value), e.value


# ---- 2026-12-10 (link-rxinit): JC_AUR_SHCNT ---------------------------------------------------
def test_aur_shcnt_unset_cards_are_byte_identical_to_before():
    # the lever off is "no variable": every TP-link output equals the same env's without it
    for env in (_TPLON, _TP3H):
        a, b = _outputs(dict(env)), _outputs(dict(env, JC_AUR_SHCNT=""))
        assert a == b


def test_aur_shcnt_on_differs_only_in_the_stamp():
    on, off = _outputs(dict(_TP3H, JC_AUR_SHCNT="1024")), _outputs(_TP3H)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in added + removed), (kind, added, removed)
        assert any(re.search(r"env\s+JC_AUR_SHCNT\s*=\s*1024$", l) for l in added), (kind, added)


def test_aur_shcnt_validation():
    assert G.aur_shcnt({}) is None and G.aur_shcnt(_TP3H) is None
    assert G.aur_shcnt(dict(_TP3H, JC_AUR_SHCNT="64")) == 64
    assert G.aur_shcnt(dict(_TP3H, JC_AUR_SHCNT="59999")) == 59999
    assert ("env", "JC_AUR_SHCNT", "1024") in G.stamp_inputs(dict(_TP3H, JC_AUR_SHCNT="1024"))
    assert all(n != "JC_AUR_SHCNT" for _, n, _ in G.stamp_inputs(_TP3H))
    for bad, why in (("63", "outside 64..59999"), ("60000", "outside 64..59999"),
                     ("1e3", "decimal integer"), ("01024", "decimal integer"), ("-1", "decimal integer")):
        with pytest.raises(SystemExit) as e:
            G.aur_shcnt(dict(_TP3H, JC_AUR_SHCNT=bad))
        assert why in str(e.value), (bad, e.value)
    with pytest.raises(SystemExit) as e:
        G.aur_shcnt({"JC_AUR_SHCNT": "1024"})
    assert "needs JC_TP_LINK=1" in str(e.value), e.value


def test_aur_cbperiod_stamp_and_validation():
    on, off = _outputs(dict(_TP3H, JC_AUR_CBPERIOD="16383")), _outputs(_TP3H)
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in added + removed), (kind, added, removed)
        assert any(re.search(r"env\s+JC_AUR_CBPERIOD\s*=\s*16383$", l) for l in added), (kind, added)
    assert _outputs(dict(_TP3H, JC_AUR_CBPERIOD="")) == off
    assert G.aur_cbperiod(_TP3H) is None
    assert G.aur_cbperiod(dict(_TP3H, JC_AUR_CBPERIOD="6080")) == 6080
    assert G.aur_cbperiod(dict(_TP3H, JC_AUR_CBPERIOD="163838")) == 163838
    both = dict(_TP3H, JC_AUR_CBPERIOD="16383", JC_AUR_SHCNT="1024")
    ins = G.stamp_inputs(both)
    assert ("env", "JC_AUR_CBPERIOD", "16383") in ins and ("env", "JC_AUR_SHCNT", "1024") in ins
    for bad, why in (("6079", "outside 6080..163838"), ("163839", "outside 6080..163838"),
                     ("16k", "decimal integer"), ("016383", "decimal integer")):
        with pytest.raises(SystemExit) as e:
            G.aur_cbperiod(dict(_TP3H, JC_AUR_CBPERIOD=bad))
        assert why in str(e.value), (bad, e.value)
    with pytest.raises(SystemExit) as e:
        G.aur_cbperiod({"JC_AUR_CBPERIOD": "16383"})
    assert "needs JC_TP_LINK=1" in str(e.value), e.value


# ---- 2026-12-10 (a-prefetch): JC_APREF_LEVERS ------------------------------------------------
@pytest.mark.parametrize("value", [None, "0"], ids=["unset", "zero"])
def test_apref_off_cards_are_byte_identical_to_before(value):
    envs = (list(_OFF_ENVS.items()) + [("swgon", _SWGON), ("normon", _NORMON), ("n1on", _N1ON),
            ("n2on", _N2ON), ("tp1on", _TP1ON), ("tplon", _TPLON), ("tp3h", _TP3H)])
    for name, env in envs:
        e = dict(env) if value is None else dict(env, JC_APREF_LEVERS=value)
        for kind, t in _outputs(e).items():
            want = (_OFF_SHA.get((name, kind)) or _SWG_OFF_SHA.get((name, kind))
                    or _NORM_OFF_SHA.get((name, kind)) or _N1_OFF_SHA.get((name, kind))
                    or _N2_OFF_SHA.get((name, kind)) or _TP_OFF_SHA.get((name, kind))
                    or _TPL_OFF_SHA.get((name, kind)) or _C_OFF_SHA[(name, kind)])
            assert _sha16(t) == want, (name, kind, value)


def test_apref_on_adds_the_stamp_and_the_engine_config_only():
    on, off = _outputs(dict(_TP3H, JC_APREF_LEVERS="1")), _outputs(_TP3H)
    code = []
    for kind in on:
        a, b = off[kind].split("\n"), on[kind].split("\n")
        added = [l for l in b if l not in a]
        removed = [l for l in a if l not in b]
        assert all(re.match(r"^(#|--)", l) for l in removed), (kind, removed)
        assert any(re.search(r"env\s+JC_APREF_LEVERS\s*=\s*1$", l) for l in added), (kind, added)
        code += [(kind, l) for l in added if l.strip() and not re.match(r"^\s*(#|--)", l)]
    assert [k for k, _ in code] == ["tcl", "tcl"], code
    assert re.match(r"^set_property CONFIG\.DESC_PREFETCH \{true\} \[get_bd_cells \S+\]$", code[0][1])
    assert re.match(r"^jcc_want \S+ DESC_PREFETCH true$", code[1][1])
    assert P.ENG_CELL in code[0][1] and P.ENG_CELL in code[1][1]


def test_apref_reaches_jc_card_env_and_the_stamp_and_needs_a_and_ah():
    assert G.apref_levers({}) is False and G.apref_levers(_TP3H) is False
    for env in (_TP3H, _N2ON, _N1ON):
        on_env = dict(env, JC_A_LEVERS="1", JC_APREF_LEVERS="1")
        assert G.apref_levers(on_env) is True
        on, off = G.jc_card_env(on_env), G.jc_card_env(dict(env, JC_A_LEVERS="1"))
        assert on.pop("FK33_APREF_LEVERS") == "1" and on == off
        assert ("env", "JC_APREF_LEVERS", "1") in G.stamp_inputs(on_env)
        assert all(n != "JC_APREF_LEVERS" for _, n, _ in G.stamp_inputs(env))
    with pytest.raises(SystemExit) as e:
        G.apref_levers({"JC_APREF_LEVERS": "2"})
    assert "JC_APREF_LEVERS='2'; it is 0 or 1" in str(e.value), e.value
    with pytest.raises(SystemExit) as e:
        G.apref_levers({"JC_APREF_LEVERS": "1"})
    assert "needs JC_A_LEVERS=1" in str(e.value), e.value
    with pytest.raises(SystemExit) as e:
        G.apref_levers(dict(_NORMON, JC_A_LEVERS="1", JC_APREF_LEVERS="1"))
    assert "needs JC_AH_LEVERS=1" in str(e.value), e.value
