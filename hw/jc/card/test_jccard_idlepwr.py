"""hw/jc/card/test_jccard_idlepwr.py -- the idle-power BUFGCE census (hw/jc/card/jccard_idlepwr.tcl)
under plain tclsh, its place in build_card.tcl / run_card.sh, and run_card.sh's knob refusals
(2026-12-03, JC_IDLE_PWR / JC_GT_PD / JC_HBM_SR).

    python3 -m pytest hw/jc/card/test_jccard_idlepwr.py -q
"""
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
TCL = os.path.join(HERE, "jccard_idlepwr.tcl")
DRV = "u_bd/jcc_i/pwr/inst/u_ctl/ce_c_r_reg"
B0, B1, B2 = ("u_bd/jcc_i/clk_wiz_0/inst/clkout4_buf", "u_bd/jcc_i/clk_wiz_a/inst/clkout3_buf",
              "u_bd/jcc_i/clk_wiz_a/inst/clkout4_buf")


def _eval(want, has_pwr, *cells):
    args = ["tclsh", TCL, "eval", str(want), str(has_pwr)]
    for n, d, p in cells:
        args += [n, d, str(p)]
    r = subprocess.run(args, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    m = re.match(r"^RESULT (\d) (.*)$", r.stdout.strip())
    assert m, r.stdout
    return m.group(1) == "1", m.group(2)


def test_on_three_twins_gated_by_pwr():
    ok, s = _eval(1, 1, (B0, DRV, 0), (B1, DRV, 1), (B2, DRV, 2),
                  ("u_bd/jcc_i/other/bufgce", "u_bd/jcc_i/one/dout", -1))
    assert ok and s == "want=1 n=3 pairs=0 1 2", s
    # the line run_card.sh gates on
    assert re.match(r"^want=1 n=3( |$)", s)


def test_on_refusals():
    for has, cells, msg in (
            (0, [(B0, DRV, 0), (B1, DRV, 1), (B2, DRV, 2)], "no pwr cell"),
            (1, [(B0, DRV, 0), (B1, DRV, 1)], "the netlist has 2"),
            (1, [(B0, DRV, 0), (B1, DRV, 1), (B2, DRV, 2), ("x/b", DRV, -1)], "the netlist has 4"),
            (1, [(B0, DRV, 0), (B1, DRV, 1), (B2, DRV, -1)], "fed by no twin CLKOUT"),
            (1, [(B0, DRV, 0), (B1, DRV, 1), (B2, DRV, 1)], "two gated BUFGCEs on twin pair 1"),
            (1, [(B0, DRV, 0), (B1, DRV, 1), (B2, "u_bd/jcc_i/one/dout", 2)], "the netlist has 2")):
        ok, s = _eval(1, has, *cells)
        assert not ok and msg in s, (cells, s)


def test_off_needs_none():
    ok, s = _eval(0, 0, ("x/b", "u_bd/jcc_i/one/dout", -1))
    assert ok and s == "want=0 n=0"
    ok, s = _eval(0, 1)
    assert not ok and "pwr cell present=1" in s
    ok, s = _eval(0, 0, (B0, DRV, 0))
    assert not ok and "JC_IDLE_PWR off but 1" in s


def test_stamp(tmp_path):
    f = tmp_path / "bd.tcl"
    for text, want in (("# GENSTAMP\n#     env  JC_IDLE_PWR     = 1\n#     env  JC_GT_PD = 1\n", "STAMP 1 1 0"),
                       ("# GENSTAMP\n#     env  JC_HBM_SR       = 1\n", "STAMP 0 0 1"),
                       ("# GENSTAMP\n#     env  JC_B_LEVERS     = (unset)\n", "STAMP 0 0 0"),
                       ("#     env  JC_IDLE_PWR = 2\n", "ERROR")):
        f.write_text(text)
        r = subprocess.run(["tclsh", TCL, "stamp", str(f)], capture_output=True, text=True)
        assert r.stdout.startswith(want), (text, r.stdout)


def test_pairs_match_the_generator():
    import sys
    sys.path.insert(0, HERE)
    import gen_jc_card as G
    t = open(TCL).read()
    # (MMCM, always-on CLKOUT index, gated CLKOUT index) for the three twins
    want = {("clk_wiz_0", 2, 3), ("clk_wiz_a", 0, 2), ("clk_wiz_a", 1, 3)}
    got = set((w, int(a), int(g)) for w, a, g in
              re.findall(r"\{\*(clk_wiz_\w+)/inst/mmcme4_adv_inst (\d) (\d)\}", t))
    assert got == want, got
    # clk_outN is CLKOUT(N-1): the gated pins the generator wires are the gated CLKOUTs above
    pins = {G.GCORE, G.GACLK_A, G.GBCLK}
    assert pins == {"clk_wiz_0/clk_out4", "clk_wiz_a/clk_out3", "clk_wiz_a/clk_out4"}, pins


def _text(name):
    return open(os.path.join(HERE, name)).read()


def test_build_card_runs_the_census_at_three_stages_and_constrains_before_placement():
    t = _text("build_card.tcl")
    assert "source $here/jccard_idlepwr.tcl" in t
    assert "if {[catch {jccard_idlepwr_stamp $_bdlev} _ipst]} { jcc_fail $_ipst }" in t
    assert "regexp -line {^#\\s+env\\s+JC_IDLE_PWR\\s*=\\s*(\\S+)} $_st -> _ipv" in t   # the resume path
    calls = re.findall(r"^\s*jccard_idlepwr_check (\w+) \$_ipw$", t, re.M)
    assert calls == ["synth", "post_opt_design", "pre_write_bitstream"], calls
    assert t.index("jccard_idlepwr_check synth") > t.index("open_run synth_1 -name synth_1")
    assert t.index("jccard_idlepwr_check post_opt_design") > t.index("jccard_bscan_check post_opt_design")
    assert t.index("jccard_idlepwr_check pre_write_bitstream") < t.index("write_bitstream -force")
    k = t.index("if {$_ipw} { jccard_idlepwr_constrain }")
    assert t.index("jccard_idlepwr_check synth") < k < t.index("jccard_idlepwr_check post_opt_design")
    for f in ("rtl/jc_axi_ost_mon.vhd", "rtl/jc_axil_sleep_shim.vhd", "rtl/jc_axil_sleep_guard.vhd",
              "rtl/jc_pwr_ctl.vhd", "rtl/jc_pwr_top.vhd"):
        assert f.split("/")[-1].split(".")[0] in t, f


def test_run_card_gates_on_the_anchored_census_line():
    t = _text("run_card.sh")
    assert ('grep -nE "^JCCARD_IDLEPWR_OK stage=pre_write_bitstream want=${IP_WANT} n=${IP_N}${IP_TAIL}" '
            '"$BUILD_LOG"') in t
    assert 'IP_WANT=1; IP_N=3; IP_TAIL=" pairs=0 1 2 loads=0:[0-9]+ 1:[0-9]+ 2:[0-9]+ ce=single_cycle slack="' in t
    assert 'IP_WANT=0; IP_N=0; IP_TAIL="( |\\$)"' in t
    assert 'IP_MON="^JCCARD_IDLEPWR_MON_OK monitors=34 handshakes=383 "' in t


# ---- run_card.sh --dry-run: the knobs' lines and refusals ----------------------------------
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
RUN_CARD = os.path.join(HERE, "run_card.sh")
_KNOBS = ("JC_A_TILED", "JC_A_CLK_SPLIT", "JC_A_LEVERS", "JC_B_LEVERS", "JC_SWG_LEVERS",
          "JC_NORM_LEVERS", "JC_BW_LEVERS", "JC_CW_LEVERS", "JC_AH_LEVERS", "JC_BG_LEVERS",
          "JC_SYSMON", "JC_TOK_CONT", "JC_IDLE_PWR", "JC_GT_PD", "JC_HBM_SR")
_BASE = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_A_LEVERS": "1", "JC_B_LEVERS": "1"}


def _dry(root, env):
    e = dict(os.environ)
    for k in _KNOBS:
        e.pop(k, None)
    e.update(env)
    return subprocess.run(["bash", RUN_CARD, "--dry-run", "--allow-scratch-root", root],
                          cwd=REPO, capture_output=True, text=True, env=e)


def test_dry_run_plan_line_on_and_off(tmp_path):
    r = _dry(str(tmp_path / "on"), dict(_BASE, JC_SYSMON="1", JC_IDLE_PWR="1", JC_GT_PD="1", JC_HBM_SR="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    for k in ("JC_IDLE_PWR", "JC_GT_PD", "JC_HBM_SR"):
        assert re.search(r"^JCCARD_IDLEPWR_KNOB %s=1$" % k, r.stdout, re.M), (k, r.stdout)
    assert re.search(r"^JCCARD_IDLEPWR_PLAN bd=pwr\(jc_pwr_top\)", r.stdout, re.M), r.stdout
    r = _dry(str(tmp_path / "off"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_IDLEPWR_KNOB JC_IDLE_PWR=\(unset\)$", r.stdout, re.M)
    assert "JCCARD_IDLEPWR_PLAN" not in r.stdout


def test_dry_run_refusals(tmp_path):
    for env, msg in (({"JC_IDLE_PWR": "2"}, "JC_IDLE_PWR=2 is 0 or 1"),
                     ({"JC_HBM_SR": "x"}, "JC_HBM_SR=x is 0 or 1"),
                     (dict(JC_SYSMON="1", JC_IDLE_PWR="1"), "needs JC_B_LEVERS=1"),
                     (dict(_BASE, JC_IDLE_PWR="1"), "needs JC_SYSMON=1"),
                     (dict(_BASE, JC_SYSMON="1", JC_GT_PD="1"), "JC_GT_PD=1 needs JC_IDLE_PWR=1")):
        r = _dry(str(tmp_path / "bad"), env)
        assert r.returncode != 0, env
        assert re.search(r"^JCCARD_FAIL .*%s" % re.escape(msg), r.stdout, re.M), (env, r.stdout)
        assert "gen_fk33_card.py" not in r.stdout


def test_resume_refuses_the_knobs_in_the_environment():
    t = open(RUN_CARD).read()
    m = re.search(r"for v in ([^\n]*); do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                  r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)
    assert m
    for k in ("JC_IDLE_PWR", "JC_GT_PD", "JC_HBM_SR"):
        assert k in m.group(1).split(), k


# ---- review 2026-12-04: the CE form (I1), the gated nets' loads, the monitor inputs (I2) ----
def _rows(tmp_path, cmd, rows, *pre):
    f = tmp_path / ("%s.rows" % cmd)
    f.write_text(rows)
    r = subprocess.run(["tclsh", TCL, cmd] + [str(p) for p in pre] + [str(f)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    m = re.match(r"^RESULT (\d) (.*)$", r.stdout.strip())
    assert m, r.stdout
    return m.group(1) == "1", m.group(2)


def _tl(x):
    """a Python nested list of str/number -> a Tcl list literal"""
    if isinstance(x, (list, tuple)):
        return "{" + " ".join(_tl(e) for e in x) + "}"
    s = str(x)
    return "{%s}" % s if (s == "" or " " in s) else s


def _ce_row(b, T, sr=None, hr=0.0, ss=0.3, hs=0.1, es="", eh="", ty="SYNC", ns=1, nh=1):
    return [b, ty, T, ns, nh, T if sr is None else sr, hr, ss, hs, es, eh]


_CE_GOOD = [_ce_row(B0, 8.0), _ce_row(B1, 2.5), _ce_row(B2, 5.0)]


def _ce(tmp_path, routed, rows):
    return _rows(tmp_path, "ce", " ".join(_tl(r) for r in rows), routed)


def test_ce_form_single_cycle_passes(tmp_path):
    ok, s = _ce(tmp_path, 1, _CE_GOOD)
    assert ok and s.startswith("ce=single_cycle slack="), s
    # unrouted: a negative estimate is not a result (the routed stage decides)
    ok, s = _ce(tmp_path, 0, [_ce_row(B0, 8.0, hs=-0.56)] + _CE_GOOD[1:])
    assert ok, s


def test_ce_form_refusals(tmp_path):
    mcp43 = "MultiCycle Path   Setup -end   4    Hold  -start 3"
    for rows, msg in (
            # the old form: -setup 4 / -hold 3 (setup at edge 4, hold at edge 0)
            ([_ce_row(B1, 2.5, sr=10.0, hr=0.0, es=mcp43, eh=mcp43)] + _CE_GOOD[1:], "timing exception"),
            # -setup 2 alone: the exception is refused too (the router padded the CE net, probe2)
            ([_ce_row(B1, 2.5, sr=5.0, hr=2.5, es="MultiCycle Path   Setup -end   2",
                      eh="MultiCycle Path   Setup -end   2")] + _CE_GOOD[1:], "timing exception"),
            # a requirement that is not one period with no exception named (a clock-level bound)
            ([_ce_row(B0, 8.0, sr=10.0)] + _CE_GOOD[1:], "not one period"),
            ([_ce_row(B0, 8.0, hr=2.5)] + _CE_GOOD[1:], "not one period"),
            ([_ce_row(B0, 8.0, ty="ASYNC")] + _CE_GOOD[1:], "CE_TYPE ASYNC"),
            ([_ce_row(B0, 8.0, ty="HARDSYNC")] + _CE_GOOD[1:], "CE_TYPE HARDSYNC"),
            ([_ce_row(B0, 8.0, ns=0, nh=0)] + _CE_GOOD[1:], "untimed CE"),
            ([_ce_row(B0, 8.0, es="False Path", eh="False Path")] + _CE_GOOD[1:], "timing exception"),
            (_CE_GOOD[:2], "2 gated BUFGCEs")):
        ok, s = _ce(tmp_path, 1, rows)
        assert not ok and msg in s, (rows, s)
    for ss, hs in ((-0.01, 0.1), (0.3, -0.02)):
        ok, s = _ce(tmp_path, 1, [_ce_row(B2, 5.0, ss=ss, hs=hs)] + _CE_GOOD[:2])
        assert not ok and "routed setup slack" in s, s


ENG = "u_bd/jcc_i/eng/inst/u_core/r_reg[0]"
CARD = "u_bd/jcc_i/card/inst/u_b/q_reg"
BCG = "u_bd/jcc_i/bcgrant/inst/arb_reg"
_LOADS_GOOD = [[0, [ENG, CARD, ENG]], [1, [ENG, BCG, CARD]], [2, [CARD]]]


def _loads(tmp_path, pairs):
    return _rows(tmp_path, "loads", " ".join(_tl(p) for p in pairs))


def test_loads_gated_set_passes(tmp_path):
    ok, s = _loads(tmp_path, _LOADS_GOOD)
    assert ok and s == "loads=0:3 1:3 2:1", s


def test_loads_refusals(tmp_path):
    for pairs, msg in (
            ([[0, [ENG, CARD, "u_bd/jcc_i/hbm/inst/TWO_STACK.u_hbm_top/hbm_two_stack_intf"]]] + _LOADS_GOOD[1:],
             "outside the gated set"),
            ([[0, [ENG, CARD, "u_bd/jcc_i/core_reset/U0/EXT_LPF/lpf_int_reg"]]] + _LOADS_GOOD[1:],
             "outside the gated set"),
            ([_LOADS_GOOD[0], [1, [ENG, BCG, CARD, "u_bd/jcc_i/tok/inst/u_loop/st_reg"]], _LOADS_GOOD[2]],
             "outside the gated set"),
            ([[0, [ENG, CARD, BCG]]] + _LOADS_GOOD[1:], "outside the gated set"),   # grant is on aclk_a
            ([_LOADS_GOOD[0], [1, [ENG, CARD]], _LOADS_GOOD[2]], "drives nothing in bcgrant"),
            ([_LOADS_GOOD[0], _LOADS_GOOD[1], [2, [CARD, ENG]]], "outside the gated set"),
            ([_LOADS_GOOD[0], _LOADS_GOOD[1], [2, []]], "drives nothing in card"),
            ([[0, [ENG, CARD, "u_bd/jcc_i/pwr/inst/u_ctl/ce_c_r_reg"]]] + _LOADS_GOOD[1:], "outside the gated set"),
            (_LOADS_GOOD[:2], "2 gated nets")):
        ok, s = _loads(tmp_path, pairs)
        assert not ok and msg in s, (pairs, s)


def test_load_sets_match_the_generator():
    import sys
    sys.path.insert(0, HERE)
    import gen_jc_card as G
    t = open(TCL).read()
    m = re.search(r"set ::JCC_IDLEPWR_LOADS \{\{([a-z ]+)\} \{([a-z ]+)\} \{([a-z ]+)\}\}", t)
    assert m, "JCC_IDLEPWR_LOADS"
    tcl = [set(m.group(i).split()) for i in (1, 2, 3)]
    gen = [set(), set(), set()]
    for _, gated, sink in G.gated_pins():
        gen[{G.GCORE: 0, G.GACLK_A: 1, G.GBCLK: 2}[gated]].add(sink.split("/")[0])
    assert tcl == gen, (tcl, gen)


# the monitor inputs ---------------------------------------------------------------------------
def _gen_pwr():
    import sys
    sys.path.insert(0, os.path.join(REPO, "tools"))
    import gen_jc_pwr_top as P
    return P


_HS = ("arvalid", "arready", "rvalid", "rready", "rlast", "awvalid", "awready", "wvalid", "wready",
       "wlast", "bvalid", "bready")
_MASTER_HS = ("arvalid", "rready", "awvalid", "wvalid", "wlast", "bready")


def _const_by_design(intf, hs):
    """what reading the masters' RTL says is tied (the expectation the census encodes)"""
    if re.match(r"^mon_(e\d+|d)$", intf):
        if hs in ("awvalid", "wvalid", "wlast"):
            return "GROUND"
        if hs == "bready":
            return "POWER"
    if re.match(r"^mon_kv[01]$", intf) and hs == "rready":
        return "POWER"
    if intf == "mon_kv" and hs == "bready":
        return "POWER"
    return None


def _mon_rows(edit=None, drop=None):
    """every input pin of the pwr cell (handshakes and the rest), as the Vivado side lists them"""
    P = _gen_pwr()
    rows = []
    for intf, _, kind, pin, _ in P.MONITORS:
        if drop == intf:
            continue
        master = pin.split("/")[0]
        for pn, ln, _ in P.mon_ports(intf, kind):
            hs = pn[len(intf) + 1:]
            if hs not in _HS:
                rows.append([pn, "GROUND", "", ""])       # address/data/len/id: may float
                continue
            c = _const_by_design(intf, hs)
            if c:
                row = [pn, c, "", ""]
            elif hs in _MASTER_HS:
                row = [pn, "SIGNAL", "u_bd/jcc_i/%s/inst/u_x/%s_reg" % (master, hs), "FDRE"]
            else:
                row = [pn, "SIGNAL", "u_bd/jcc_i/hbm/inst/u_y/%s" % hs, "HBM_ONE_STACK_INTF"]
            if edit and pn in edit:
                row = [pn] + list(edit[pn])
            rows.append(row)
    rows += [["card_busy", "SIGNAL", "u_bd/jcc_i/card/inst/busy_reg", "FDRE"],
             ["s_axil_awprot", "GROUND", "", ""]]
    return rows


def _mon(tmp_path, rows):
    return _rows(tmp_path, "mon", " ".join(_tl(r) for r in rows))


def test_mon_counts_match_the_generator():
    P = _gen_pwr()
    t = open(TCL).read()
    n_hs = sum(1 for intf, _, kind, _, _ in P.MONITORS for pn, _, _ in P.mon_ports(intf, kind)
               if pn[len(intf) + 1:] in _HS)
    assert len(P.MONITORS) == 34 and n_hs == 383, (len(P.MONITORS), n_hs)
    assert "set ::JCC_IDLEPWR_NMON 34" in t and "set ::JCC_IDLEPWR_NHS 383" in t
    # the master map gives every monitor the module its MONITORS row names
    pairs = re.search(r"set ::JCC_IDLEPWR_MON_MASTER \{(.*?)\}\n\s*# handshake", t, re.S)
    assert pairs
    toks = re.findall(r"\{([^}]*)\}\s+(\w+)", pairs.group(1))
    for intf, _, _, pin, _ in P.MONITORS:
        got = [m for rx, m in toks if re.match(rx, intf)]
        assert got[:1] == [pin.split("/")[0]], (intf, got)


def test_mon_census_passes_the_expected_netlist(tmp_path):
    ok, s = _mon(tmp_path, _mon_rows())
    # const by design: 28 A ports x (awvalid wvalid wlast bready) + kv0/kv1 rready + kv bready
    assert ok and s == "monitors=34 handshakes=383 const_by_design=115", s


def test_mon_census_refusals(tmp_path):
    for edit, msg in (
            ({"mon_e05_arvalid": ("GROUND", "", "")}, "mon_e05_arvalid:GROUND"),       # vacuous monitor
            ({"mon_g0_rlast": ("GROUND", "", "")}, "mon_g0_rlast:GROUND"),             # sleep blocked forever
            ({"mon_g1_awvalid": ("GROUND", "", "")}, "mon_g1_awvalid:GROUND"),         # the grant writes
            ({"mon_kv_wlast": ("GROUND", "", "")}, "mon_kv_wlast:GROUND"),
            ({"mon_kv0_rready": ("GROUND", "", "")}, "mon_kv0_rready:GROUND"),         # wrong polarity
            ({"mon_e00_bready": ("GROUND", "", "")}, "mon_e00_bready:GROUND"),
            ({"mon_e00_awvalid": ("POWER", "", "")}, "mon_e00_awvalid:POWER"),
            ({"mon_d_rready": ("POWER", "", "")}, "mon_d_rready:POWER"),               # not on the list
            ({"mon_e04_rready": ("GROUND", "", "")}, "mon_e04_rready:GROUND"),         # wrong polarity
            ({"mon_a_bready": ("GROUND", "", "")}, "mon_a_bready:GROUND"),             # wrong polarity
            ({"mon_d_rlast": ("SIGNAL", "u_bd/jcc_i/c/VCC", "VCC")}, "mon_d_rlast:POWER"),  # a VCC driver
            ({"mon_e03_rvalid": ("NONE", "", "")}, "mon_e03_rvalid:no_net"),
            ({"mon_e03_arready": ("SIGNAL", "", "")}, "mon_e03_arready:no_driver"),
            ({"mon_e07_arvalid": ("SIGNAL", "u_bd/jcc_i/card/inst/x_reg", "FDRE")}, "driver_not_in_eng"),
            ({"mon_kv1_arvalid": ("SIGNAL", "u_bd/jcc_i/eng/inst/x_reg", "FDRE")}, "driver_not_in_card"),
            ({"mon_g0_wvalid": ("SIGNAL", "u_bd/jcc_i/card/inst/x_reg", "FDRE")}, "driver_not_in_bcgrant"),
            ({"mon_e01_rvalid": ("SIGNAL", "u_bd/jcc_i/pwr/inst/u_e01/idle_r_reg", "FDRE")}, "driven_by_pwr")):
        ok, s = _mon(tmp_path, _mon_rows(edit=edit))
        assert not ok and msg in s, (edit, s)
        assert s.startswith("1 monitor input(s) refused"), s
    ok, s = _mon(tmp_path, _mon_rows(drop="mon_kv1"))
    assert not ok and "count:33_monitors_378_handshakes" in s, s


def test_build_card_runs_the_mon_census_after_the_input_census():
    t = _text("build_card.tcl")
    i = t.index('if {[llength $total_bad] > 0} { jcc_fail "netlist:')
    k = t.index("if {[lindex $_ipmon 0]} { jccard_idlepwr_mon_check } else { puts \"JCCARD_IDLEPWR_MON_OK want=0\" }")
    assert i < k < t.index("source $here/jccard_levers.tcl")
    assert "if {[catch {jccard_idlepwr_stamp $_bdmon} _ipmon]} { jcc_fail $_ipmon }" in t
    assert t.index("source $here/jccard_idlepwr.tcl") < k


def test_constrain_sets_no_exception_on_the_ce_pins():
    t = open(TCL).read()
    body = t[t.index("proc jccard_idlepwr_constrain"):t.index("# CLI, for the test only")]
    assert "set_multicycle_path" not in body and "set_false_path" not in body
    # the census reads the form at post_opt_design and pre_write_bitstream (routed slacks)
    assert 'if {$stage ne "synth"} {' in t
    assert 'jccard_idlepwr_ce_eval [expr {$stage eq "pre_write_bitstream"}] $rows' in t


def test_mon_census_accepts_jccard_ip1_ties(tmp_path):
    # jccard_ip1 (2026-12-05) synthesized every mon_eNN_rready and mon_a_bready to VCC:
    # mv_rdport rready <= '1', a_desc_adapter m_bready <= '1'. Both are ties by design.
    edit = {f"mon_e{i:02d}_rready": ("POWER", "", "") for i in range(27)}
    edit["mon_a_bready"] = ("POWER", "", "")
    ok, s = _mon(tmp_path, _mon_rows(edit=edit))
    assert ok, s
