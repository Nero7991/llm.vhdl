"""hw/jc/card/test_jccard_post.py -- the post-synthesis audit fix round (2026-10-07,
.superpowers/sdd/2026-10-07-jc-engine-composition/post-synth-audit.md).

Wherever a gate can run without Vivado, the test runs build_card.tcl's OWN text (cut out
by marker and eval'd under plain tclsh, with the handful of Vivado commands it calls
replaced by stubs) against REAL captured Vivado reports, so the thing tested is the build
script, not a copy of its logic. The rest are static checks on the script text; the
netlist-level queries were validated on jccard5's synthesized design (see
post-synth-fix-report.md).

JCCARD_TEST_REV=<rev> runs the same tests against build_card.tcl / jccard_post.tcl /
jc_ctl_timing.tcl as they were at <rev> (`git show`), which is how RED was shown on the
pre-fix code: JCCARD_TEST_REV=4a909a05 python3 -m pytest hw/jc/card/test_jccard_post.py

    python3 -m pytest hw/jc/card/test_jccard_post.py -q
"""
import os
import re
import shutil
import subprocess

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
DATA = os.path.join(HERE, "testdata")
LOADER_FULL = os.path.join(REPO, "hw", "jc", "loader", "results", "2026-10-05", "full")
BUS_LOADER = os.path.join(LOADER_FULL, "bus_skew.rpt")
CDC_LOADER = os.path.join(LOADER_FULL, "cdc.rpt")
BUS_CTL = os.path.join(DATA, "bus_skew_jcctl_ooc4.rpt")
BUS_CARD_SYNTH = os.path.join(DATA, "bus_skew_jccard5_synth.rpt")
# jccard_loop3's routed report_cdc (2026-11-11): two CDC-10 rows into tok's s_pll and s_tx
CDC_LOOP3 = os.path.join(DATA, "cdc_jccard_loop3_routed.rpt")
REV = os.environ.get("JCCARD_TEST_REV", "")


def _src(rel):
    """Repository file text at JCCARD_TEST_REV (or the working tree); None if absent."""
    if REV:
        r = subprocess.run(["git", "-C", REPO, "show", "%s:%s" % (REV, rel)],
                           capture_output=True, text=True)
        return r.stdout if r.returncode == 0 else None
    p = os.path.join(REPO, rel)
    if not os.path.exists(p):
        return None
    with open(p) as f:
        return f.read()


def _build():
    return _src("hw/jc/card/build_card.tcl")


def _code_lines(text):
    return [l for l in text.splitlines() if not l.strip().startswith("#")]


def _seg(text, start, end):
    a = text.index(start)
    b = text.index(end, a)
    return text[a:b]


def _read(p):
    with open(p) as f:
        return f.read()


def _tcl_brace(s):
    """A short name as a Tcl braced word (names here hold [ ] but never braces)."""
    assert "{" not in s and "}" not in s
    return "{" + s + "}"


_NFIX = [0]


def _tcl_file(tmp_path, content):
    """A fixture as a Tcl expression that reads it back from a file (reports hold braces)."""
    _NFIX[0] += 1
    f = tmp_path / ("fix%d.txt" % _NFIX[0])
    f.write_text(content)
    return "[apply {{p} {set fh [open $p]; set t [read $fh]; close $fh; return $t}} {%s}]" % f


def _tclsh(script, tmp_path):
    f = tmp_path / "t.tcl"
    f.write_text(script)
    return subprocess.run(["tclsh", str(f)], capture_output=True, text=True)


def _post_prelude(tmp_path):
    """Source jccard_post.tcl (as of REV) if it exists, as build_card.tcl does at its top."""
    post = _src("hw/jc/card/jccard_post.tcl")
    if post is None:
        return ""
    p = tmp_path / "jccard_post.tcl"
    p.write_text(post)
    return "source {%s}\n" % p


JCC_FAIL = 'proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 1 }\n'
CORES = 'set CORE_LOADER "*u_jc_core/"\nset CORE_CTL "*/jcc_i/ctl/inst/"\nset CORE_TOK "*/jcc_i/tok/inst/"\n'


# ---- WILL-FAIL 1: the halt_or output pin ---------------------------------------------
# Validated on jccard5 synth_1 (post-synth-fix-report.md): `*halt_or*/Res` -> 0;
# `*/jcc_i/halt_or/Res*` && DIRECTION == OUT -> 2 (Res[0] and Res[0]_INST_0/O); the
# output pins of the hierarchical cell -> exactly u_bd/jcc_i/halt_or/Res[0].

def test_halt_or_pin_is_the_hierarchical_cells_one_output():
    code = "\n".join(_code_lines(_build()))
    assert '*halt_or*/Res"' not in code
    assert re.search(r'set halt_cell \[get_cells -quiet -hierarchical -filter '
                     r'\{NAME =~ "\*/jcc_i/halt_or" && IS_PRIMITIVE == 0\}\]', code)
    assert re.search(r'set halt_src \[get_pins -quiet -of_objects \$halt_cell '
                     r'-filter \{DIRECTION == OUT\}\]', code)
    assert re.search(r'llength \$halt_cell\] != 1', code)
    assert re.search(r'llength \$halt_src\] != 1', code)


# ---- PASS-WRONGLY 3 (MEASURED: in fact ERROR Constraints 18-513): the false path -------

HALT_STUBS = r'''
set ::FP {}
proc get_cells {args} { return u_bd/jcc_i/halt_or }
proc get_pins {args} { return {u_bd/jcc_i/halt_or/Res[0]} }
proc set_false_path {args} { lappend ::FP $args }
proc get_timing_paths {args} {
  if {[lsearch -exact [join $::FP] -through] < 0} { return $::PATHS_NOEXC }
  return $::PATHS
}
proc get_property {prop obj} { return [dict get $obj $prop] }
'''


def _halt_run(tmp_path, paths, noexc=None):
    seg = _seg(_build(), "  set halt_cell [get_cells", '  puts "JCCARD_CATTRIP_FALSE_PATH')
    p = lambda ps: "[list " + " ".join(
        "[dict create ENDPOINT_PIN %s EXCEPTION %s]" % (_tcl_brace(e), _tcl_brace(x))
        for e, x in ps) + "]"
    script = (HALT_STUBS + "set ::PATHS %s\nset ::PATHS_NOEXC %s\n" % (p(paths), p(noexc or paths))
              + "if {[catch {\n" + seg + "} err]} { puts \"ERR $err\"; exit 1 }\n"
              + "puts \"FP $::FP\"\nputs OK\n")
    return _tclsh(script, tmp_path)


def test_cattrip_false_path_is_through_and_must_be_seen_to_land(tmp_path):
    code = _code_lines(_build())
    assert not any(re.search(r"set_false_path\s+-from\s+\$halt_src", l) for l in code)
    # landed: every path through the pin is a false path, and there is at least one
    ep = "u_bd/jcc_i/card/inst/u/ga_desc.u_ad/st_reg[0]/CE"
    r = _halt_run(tmp_path, [(ep, "False Path"), ("u_bd/jcc_i/eng/inst/xrdata_reg[2]/D", "False Path")],
                  noexc=[(ep, "")])
    assert r.returncode == 0 and "OK" in r.stdout, r.stdout + r.stderr
    assert "-through {u_bd/jcc_i/halt_or/Res[0]}" in r.stdout
    # teeth: a path still timed, or no path at all, refuses
    r = _halt_run(tmp_path, [(ep, "False Path"), ("u_bd/jcc_i/eng/inst/x_reg/D", "")])
    assert r.returncode == 1 and "did not land" in r.stdout, r.stdout
    r = _halt_run(tmp_path, [])
    assert r.returncode == 1 and "did not land" in r.stdout, r.stdout


# ---- WILL-FAIL 2: the BSCAN / debug-core census ---------------------------------------
# Names MEASURED: card synth_1 cores dbg_hub (C_USER_SCAN_CHAIN listed) and
# u_bd/jcc_i/jtag_hbm (not listed); BSCANE2 u_bd/jcc_i/loader/inst/u_jc_frx/u_jc_bscan
# (4) and u_jc_ctl_rx/u_jc_ctl_bscan (3); the hub's BSCANE2 name from the loader's routed
# full4 (chain 1).

HUB_BSCAN = "dbg_hub/inst/BSCANID.u_xsdbm_id/SWITCH_N_EXT_BSCAN.bscan_inst/SERIES7_BSCAN.bscan_inst"
CARD_BSCANS = [(HUB_BSCAN, 1), ("u_bd/jcc_i/loader/inst/u_jc_frx/u_jc_bscan", 4),
               ("u_jc_ctl_rx/u_jc_ctl_bscan", 3)]
CARD_CORES = [("dbg_hub", "1"), ("u_bd/jcc_i/jtag_hbm", "")]

CENSUS_STUBS = r'''
proc get_cells {args} { return [dict keys $::B] }
proc get_debug_cores {args} { return [dict keys $::D] }
proc list_property {o p} { if {[dict exists $::D $o] && [dict get $::D $o] ne ""} { return $p }; return {} }
proc get_property {p o} {
  switch -- $p { NAME { return $o } JTAG_CHAIN { return [dict get $::B $o] } C_USER_SCAN_CHAIN { return [dict get $::D $o] } }
  error "stub: $p"
}
'''


def _census(tmp_path, bscans, cores):
    seg = _seg(_build(), "proc jccard_bscan_census {} {", "# ==== THE FULL FLOW")
    b = " ".join("%s %s" % (_tcl_brace(n), c) for n, c in bscans)
    d = " ".join("%s %s" % (_tcl_brace(n), _tcl_brace(c)) for n, c in cores)
    script = (JCC_FAIL + _post_prelude(tmp_path) + CENSUS_STUBS
              + "set ::B [dict create %s]\nset ::D [dict create %s]\n" % (b, d)
              + seg + "\njccard_bscan_check post_opt_design\n")
    r = _tclsh(script, tmp_path)
    return r.returncode == 0 and "JCCARD_BSCAN_OK post_opt_design" in r.stdout, r


def test_census_accepts_exactly_the_cards_set_and_refuses_every_other(tmp_path):
    ok, r = _census(tmp_path, CARD_BSCANS, CARD_CORES)
    assert ok, r.stdout + r.stderr
    refused = {
        "loader's set: two JTAG-AXI cores": (CARD_BSCANS, CARD_CORES + [("u_bd/jcc_i/jtag_axi_0", "")]),
        "no jtag_hbm": (CARD_BSCANS, [("dbg_hub", "1")]),
        "a JTAG-AXI core that is not jtag_hbm": (CARD_BSCANS, [("dbg_hub", "1"), ("u_bd/jcc_i/other_axi", "")]),
        "hub on chain 2": (CARD_BSCANS, [("dbg_hub", "2"), ("u_bd/jcc_i/jtag_hbm", "")]),
        "two hubs": (CARD_BSCANS, CARD_CORES + [("dbg_hub_1", "1")]),
        "no hub": (CARD_BSCANS, [("u_bd/jcc_i/jtag_hbm", "")]),
        "extra BSCANE2 on chain 2": (CARD_BSCANS + [("u_bd/jcc_i/eng/x_bscan", 2)], CARD_CORES),
        "ctl BSCANE2 missing": (CARD_BSCANS[:2], CARD_CORES),
        "chain 4 not the loader's": ([CARD_BSCANS[0], ("u_bd/jcc_i/eng/u_jc_bscan", 4), CARD_BSCANS[2]], CARD_CORES),
    }
    for name, (b, d) in refused.items():
        ok, r = _census(tmp_path, b, d)
        assert not ok, name
        assert "JCCARD_FAIL bscan census (post_opt_design)" in r.stdout, name


# ---- PASS-WRONGLY 4 and 6: the post-route report section, run verbatim -----------------

REPORT_STUBS = r'''
proc _rep {name args} {
  set txt ""
  if {$name eq "report_bus_skew"} { set txt $::BUS }
  if {$name eq "report_cdc" && [lsearch -exact $args -details] >= 0} { set txt $::CDC }
  set i [lsearch -exact $args -file]
  if {$i >= 0} { set fh [open [lindex $args [expr {$i + 1}]] w]; puts -nonewline $fh $txt; close $fh; return }
  return $txt
}
foreach n {report_route_status report_utilization report_timing_summary report_clock_interaction
           report_clocks report_cdc report_exceptions report_bus_skew report_methodology
           report_drc report_pulse_width check_timing} { proc $n {args} "_rep $n {*}\$args" }
'''


def _reports(tmp_path, bus, cdc):
    seg = _seg(_build(), "set rp $bd/reports", "set rs [report_route_status -return_string]")
    script = (JCC_FAIL + _post_prelude(tmp_path) + CORES + REPORT_STUBS
              + "set bd {%s}\nset ::BUS %s\nset ::CDC %s\n" % (tmp_path, _tcl_file(tmp_path, bus), _tcl_file(tmp_path, cdc))
              + seg + "\nputs REPORTS_PASSED\n")
    r = _tclsh(script, tmp_path)
    return r.returncode == 0 and "REPORTS_PASSED" in r.stdout, r


def _neg_slack(bus):
    """The first summary row's slack (4.467, MEASURED) made negative."""
    assert "0.533      4.467" in bus
    return bus.replace("0.533      4.467", "5.120     -0.120", 1)


def test_bus_skew_is_gated_on_the_real_report(tmp_path):
    bus, cdc = _read(BUS_LOADER), _read(CDC_LOADER)
    # teeth: one negative slack, a constraint whose numbers did not parse, no constraints
    for name, mutant in {
        "negative slack": _neg_slack(bus),
        "unparsed row": bus.replace("Slow              5.000       0.533      4.467", "Slow              5.000       0.533", 1),
        "empty report": "",
    }.items():
        ok, r = _reports(tmp_path, mutant, cdc)
        assert not ok and "JCCARD_FAIL bus skew" in r.stdout, name + ": " + r.stdout
    ok, r = _reports(tmp_path, bus, cdc)
    assert ok, r.stdout + r.stderr
    assert "JCCARD_BUS_SKEW constraints=22 rows=22 violated=0 worst=4.327" in r.stdout, r.stdout


def _post_tcl(tmp_path, body):
    script = _post_prelude(tmp_path) + body
    return _tclsh(script, tmp_path)


def test_bus_skew_parser_on_three_real_reports(tmp_path):
    body = "".join(
        "set fh [open {%s}]; puts \"%s [jccard_bus_skew_parse [read $fh]]\"; close $fh\n" % (p, tag)
        for tag, p in (("LOADER", BUS_LOADER), ("CTL", BUS_CTL), ("CARD", BUS_CARD_SYNTH)))
    r = _post_tcl(tmp_path, body)
    assert r.returncode == 0, r.stderr
    # loader full4 (routed): 22 constraints (2 own + 8 + 8 jtag_axi FIFOs + 4 dbg_hub)
    assert "LOADER 22 22 0 4.327 0" in r.stdout, r.stdout
    # ctl OOC (routed): 2 constraints, short names
    assert "CTL 2 2 0 4.605 0" in r.stdout, r.stdout
    # the card itself (jccard5, synthesized): 12 constraints, the 8 jtag_hbm XPM ones NA
    assert "CARD 12 4 0 7.580 8" in r.stdout, r.stdout


def test_bus_skew_gate_refuses_constraints_without_paths(tmp_path):
    """The card's real synthesized report has 8 NA (no-path) constraints: the gate, run
    verbatim, must refuse it rather than count only the 4 rows that have numbers."""
    ok, r = _reports(tmp_path, _read(BUS_CARD_SYNTH), _read(CDC_LOADER))
    assert not ok and "JCCARD_FAIL bus skew: constraints=12 rows=4" in r.stdout, r.stdout
    assert "no_paths=8" in r.stdout, r.stdout


CRIT_SUMMARY = "CDC-1   Critical      %d  1-bit unknown CDC circuitry\n"
# a detail row in the exact column layout of the loader's real report (tck_user4 ->
# aclk table, row 3), severity made Critical, destination substituted
ROW = ("  9  CDC-1  Critical  1-bit unknown CDC circuitry                       0  None                     "
       "u_bd/jcc_i/loader/inst/u_jc_core/sync/ack_reg/C        %s")


def _cdc_with(rows):
    cdc = _read(CDC_LOADER)
    head = "CDC-3   Info         14  1-bit synchronized with ASYNC_REG property\n"
    assert head in cdc
    cdc = cdc.replace(head, (CRIT_SUMMARY % len(rows)) + head, 1)
    anchor = "  3  CDC-3  Info      1-bit synchronized with ASYNC_REG property          2  Max Delay Datapath Only  jcl_i/loader/inst/u_jc_core/sync/ack_reg/C        jcl_i/loader/inst/u_jc_core/sync/ack_s1_reg/D\n"
    assert anchor in cdc
    return cdc.replace(anchor, anchor + "".join(ROW % d + "\n" for d in rows), 1)


def test_report_cdc_critical_rows_are_judged_by_destination_only(tmp_path):
    bus = _read(BUS_LOADER)
    # a Critical crossing INTO a named synchroniser's first stage is allowed
    ok, r = _reports(tmp_path, bus, _cdc_with(["u_bd/jcc_i/loader/inst/u_jc_core/sync/ack_s1_reg/D",
                                               "u_bd/jcc_i/ctl/inst/rak_s1_reg/D"]))
    assert ok and "summary=2 rows=2 unknown=0" in r.stdout, r.stdout
    ok, r = _reports(tmp_path, bus, _read(CDC_LOADER))
    assert ok and "JCCARD_CDC_REPORT_CRITICAL summary=0 rows=0 unknown=0" in r.stdout, r.stdout
    refused = {
        # source is a synchroniser register, destination is not: the old scan passed it
        "source-only match": _cdc_with(["u_bd/jcc_i/eng/inst/eng/halt_q_reg/D"]),
        # engctl (a smartconnect) shares "ctl/inst/": the anchored prefix refuses it
        "engctl is not ctl": _cdc_with(["u_bd/jcc_i/engctl/inst/rak_s1_reg/D"]),
        # the summary says 2, one row parsed
        "row count mismatch": _cdc_with(["u_bd/jcc_i/ctl/inst/rak_s1_reg/D"]).replace(
            CRIT_SUMMARY % 1, CRIT_SUMMARY % 2, 1),
    }
    for name, cdc in refused.items():
        ok, r = _reports(tmp_path, bus, cdc)
        assert not ok and "JCCARD_FAIL report_cdc" in r.stdout, name + ": " + r.stdout


LOOP3_PLL = ("u_bd/jcc_i/aur/inst/jcc_aur_0_core_i/jcc_aur_0_wrapper_i/u_cdc_tx_fsm_resetdone_i/"
             "s_level_out_d5_reg/C  u_bd/jcc_i/tok/inst/s_pll_reg[0]/D")
LOOP3_TX = ("u_bd/jcc_i/aur/inst/jcc_aur_0_core_i/simplex_tx_global_logic_i/simplex_tx_channel_init_sm_i/"
            "counter2_r_reg[1]/C  u_bd/jcc_i/tok/inst/s_tx_reg[0]/D")


def _loop3_rows(cdc):
    """The two CDC-10 detail lines of the real loop3 report, by their source/destination."""
    rows = [l for l in cdc.split("\n") if "CDC-10  Critical" in l and not l.startswith("CDC-10")]
    assert len(rows) == 2 and any(LOOP3_PLL in l for l in rows) and any(LOOP3_TX in l for l in rows), rows
    return rows


def test_report_cdc_refuses_loop3_cdc10_by_name(tmp_path):
    """jccard_loop3's real report: both CDC-10 rows land on tok synchronisers the gate now
    names, and the gate refuses them AS NAMED (not as unknown destinations)."""
    bus, cdc = _read(BUS_LOADER), _read(CDC_LOOP3)
    rows = _loop3_rows(cdc)
    ok, r = _reports(tmp_path, bus, cdc)
    assert not ok, r.stdout
    assert "summary=2 rows=2 unknown=0 named=2 named_refused=2" in r.stdout, r.stdout
    assert "JCCARD_FAIL report_cdc: 2 critical crossing(s) at a named synchroniser" in r.stdout, r.stdout
    assert "JCCARD_CDC_REPORT_NAMED REFUSED CDC-10 at */jcc_i/tok/inst/s_pll_reg*" in r.stdout, r.stdout
    assert "JCCARD_CDC_REPORT_NAMED REFUSED CDC-10 at */jcc_i/tok/inst/s_tx_reg*" in r.stdout, r.stdout
    assert "JCCARD_CDC_REPORT_UNKNOWN" not in r.stdout, r.stdout
    # the same two rows as another Critical rule at the same named synchronisers: allowed
    # (so the refusal above is the CDC-10 rule, not the destination)
    c1 = cdc.replace("CDC-10  Critical      2  Combinational", "CDC-1   Critical      2  Combinational", 1)
    for l in rows:
        c1 = c1.replace(l, l.replace("CDC-10  Critical", "CDC-1   Critical", 1), 1)
    ok, r = _reports(tmp_path, bus, c1)
    assert ok and "summary=2 rows=2 unknown=0 named=2 named_refused=0" in r.stdout, r.stdout
    # the fixed state (no Critical rows): passes
    c0 = cdc.replace("CDC-10  Critical      2  Combinational", "CDC-10  Critical      0  Combinational", 1)
    for l in rows:
        c0 = c0.replace(l + "\n", "", 1)
    ok, r = _reports(tmp_path, bus, c0)
    assert ok and "summary=0 rows=0 unknown=0 named=0 named_refused=0" in r.stdout, r.stdout
    # teeth: a CDC-10 into a tok register that is NOT a named synchroniser is still unknown
    cx = cdc.replace("tok/inst/s_tx_reg[0]/D", "tok/inst/u_txup_reg/D", 1)
    ok, r = _reports(tmp_path, bus, cx)
    assert not ok and "unknown=1 named=1 named_refused=1" in r.stdout, r.stdout


# ---- PASS-WRONGLY 5: jctl_syncs in the card flow ---------------------------------------

def test_jctl_syncs_runs_in_the_card_flow_before_opt_design():
    text = _build()
    code = "\n".join(_code_lines(text))
    assert re.search(r"^\s*jctl_syncs \$CORE_CTL\s*$", code, re.M)
    i = code.index("jctl_syncs $CORE_CTL")
    first_opt = re.search(r"^\s*opt_design\b", code, re.M).start()
    assert code.index("open_run synth_1") < i < first_opt
    # inside the constraints catch, so a JCCTL_SYNC error becomes JCCARD_FAIL
    block = _seg(code, "if {[catch {", '} err]} { jcc_fail "constraints: $err" }')
    assert "jctl_syncs $CORE_CTL" in block


def test_ctl_consumer_trace_accepts_the_card_netlist(tmp_path):
    """hw/jc/ctl/test_jc_ctl_timing.tcl (the mock-netlist unit check) with the card's
    measured shape (rak_s2 -> a top-level s_rvalid LUT feeding ex/), run against
    jc_ctl_timing.tcl as of REV."""
    d = tmp_path / "ctl"
    d.mkdir()
    shutil.copy(os.path.join(REPO, "hw", "jc", "ctl", "test_jc_ctl_timing.tcl"), d)
    (d / "jc_ctl_timing.tcl").write_text(_src("hw/jc/ctl/jc_ctl_timing.tcl"))
    r = subprocess.run(["tclsh", str(d / "test_jc_ctl_timing.tcl")], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout[-3000:]
    assert "JCCTL_TCLTEST_PASS 13 FAIL 0" in r.stdout


def test_ctl_fifo_clear_ack_crossing_is_constrained_and_audited():
    """Found by this round's validation (not one of the six): the card's IP synthesis keeps
    the ctl FIFO's clear-acknowledge chain (KEEP on every ASYNC_REG flop), so
    fifo/clr_ack_r (aclk) -> fifo/clr_a_s1_reg (tck) is a real crossing, and the ctl audit
    printed JCCTL_CDC_UNEXPECTED a2t u_bd/jcc_i/ctl/inst/fifo/clr_a_s1_reg/D (jccard5)."""
    t = _src("hw/jc/ctl/jc_ctl_timing.tcl")
    cdc = t[t.index("proc jctl_cdc {"):t.index("proc jctl_cdc_audit")]
    assert re.search(r'fifo/clr_a_s1_reg', cdc)
    assert re.search(r'set_max_delay -datapath_only \$aclk_p -from \$clk_a -to \$ca', cdc)
    audit = t[t.index("proc jctl_cdc_audit"):t.index("proc jctl_we_live")]
    ok_at = audit[audit.index("set ok_at"):audit.index("set ok_ta")]
    assert '"${core}fifo/clr_a_s1_reg"' in ok_at
    syncs = t[t.index("proc jctl_syncs"):t.index("proc jctl_tdi")]
    assert 'jctl_sync_chain "${core}fifo/clr_a_s1_reg" "${core}fifo/clr_a_s2_reg"' in syncs


AUDIT_STUBS = r'''
proc get_timing_paths {args} {
  set from [lindex $args [expr {[lsearch -exact $args -from] + 1}]]
  if {$from eq "A"} { return $::A2T }
  return $::T2A
}
proc get_property {p o} { return $o }
proc get_pins {p} { return $p }
proc get_cells {args} { return [join [lrange [split [lindex $args end] /] 0 end-1] /] }
'''


def _audit(tmp_path, a2t, t2a):
    t = tmp_path / "jc_ctl_timing.tcl"
    t.write_text(_src("hw/jc/ctl/jc_ctl_timing.tcl"))
    lst = lambda ps: "[list " + " ".join(_tcl_brace(x) for x in ps) + "]"
    script = (AUDIT_STUBS + "source {%s}\nset ::A2T %s\nset ::T2A %s\n" % (t, lst(a2t), lst(t2a))
              + 'puts "BAD [jctl_cdc_audit {*/jcc_i/ctl/inst/} A T]"\n')
    return _tclsh(script, tmp_path)


def test_ctl_cdc_audit_runs_and_names_the_clear_ack(tmp_path):
    """jctl_cdc_audit EXECUTED (stubbed paths), not grepped: the jccard5 endpoint list
    with the clear-ack crossing must count 0, and an unnamed endpoint must still count."""
    pre = "u_bd/jcc_i/ctl/inst/"
    a2t = [pre + "sync/st_r_reg[5]/D", pre + "sync/tgl_s1_reg/D", pre + "fifo/rp_g_s1_reg[3]/D",
           pre + "fifo/clr_a_s1_reg/D"]
    t2a = [pre + "sync/ack_s1_reg/D", pre + "rak_s1_reg/D", pre + "fifo/wp_g_s1_reg[0]/D"]
    r = _audit(tmp_path, a2t, t2a)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "BAD 0" in r.stdout, r.stdout
    r = _audit(tmp_path, a2t + [pre + "ex/s_rvalid_reg/D"], t2a + ["u_bd/jcc_i/engctl/inst/rak_s1_reg/D"])
    assert r.returncode == 0 and "BAD 2" in r.stdout, r.stdout + r.stderr


# ---- minor: CORE_CTL anchored ---------------------------------------------------------

def test_core_ctl_is_anchored_on_the_bd_cell():
    code = "\n".join(_code_lines(_build()))
    assert re.search(r'^set CORE_CTL\s+"\*/jcc_i/ctl/inst/"\s*$', code, re.M)


# ---- a450 Task 9b (fix 6): the split-on card's report_cdc allowed list ----------------
# build_card.tcl's OWN split-on block, cut out by marker and run under tclsh against the
# REAL Critical rows of the split-on card build jccard_a450s1b (before Task 9b's fixes):
# the a450 gate's rules plus jccard_a450_rules must allow the 29 CDC-13 job_rows_r rows and
# the core_reset -> ar1 fan-out, REFUSE the CDC-10 row by id, and leave every other row
# (the 16 u_sel_h -> uctr rows, the two reset fan-outs into dfetch and the counters, which
# the split no longer builds) unknown.
CDC_S1B = os.path.join(DATA, "cdc_jccard_a450s1b_critical.rpt")
A450_CDC = os.path.join(REPO, "hw", "jc", "a450", "a450_cdc.tcl")
TC_CARD = "u_bd/jcc_i/eng/inst/eng/g_tiled.dut/g_split.u"
SPLIT_START = "# a450 Task 9b (fix 6)"
SPLIT_END = 'foreach l $crit_unknown { puts "JCCARD_CDC_REPORT_UNKNOWN $l" }'


def _split_cdc_run(tmp_path, txt):
    blk = _seg(_build(), SPLIT_START, SPLIT_END)
    script = (_post_prelude(tmp_path) + "source {%s}\n" % A450_CDC +
              'proc jcc_fail {msg} { puts "JCCARD_FAIL $msg" }\n'
              "set ::a450_split 1\nset ::a450_bd u_bd/jcc_i\nset ::a450_tc %s\n" % _tcl_brace(TC_CARD) +
              "set cdc_txt %s\n" % _tcl_file(tmp_path, txt) +
              "lassign [jccard_cdc_scan $cdc_txt {}] crit_sum crit_rows crit_unknown crit_named\n" +
              blk + "\n" + SPLIT_END + "\n")
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


def _rule_counts(out):
    return {m.group(1): int(m.group(2))
            for m in re.finditer(r"^JCCARD_CDC_A450_RULE (\S+) (\d+)$", out, re.M)}


def test_split_cdc_list_on_the_real_split_on_rows(tmp_path):
    out = _split_cdc_run(tmp_path, _read(CDC_S1B))
    assert re.search(r"^JCCARD_CDC_A450 allowed 30 refused 1 unknown 18$", out, re.M), out
    assert _rule_counts(out) == {"job_rows_r": 29, "core_reset_fanout_ar1": 1}, out
    ref = re.findall(r"^JCCARD_CDC_A450_REFUSED (.*)$", out, re.M)
    assert len(ref) == 1 and "CDC-10" in ref[0] and "dfetch/g_dc.run_s1_reg/D" in ref[0]
    unk = re.findall(r"^JCCARD_CDC_REPORT_UNKNOWN (.*)$", out, re.M)
    assert len(unk) == 18
    assert sum("gu.gdc.uctr/hi_q_reg" in u for u in unk) == 16
    assert sum("dfetch/g_dc.rst_s1_reg/D" in u for u in unk) == 1
    assert sum("gu.gdc.rst_s_reg[0]/D" in u for u in unk) == 1
    assert re.search(r"^JCCARD_FAIL .*CDC-10", out, re.M)


def _s1b_rows(pred):
    """The real report with only the Critical detail rows `pred` keeps, the summary
    recounted to match (jccard_cdc_scan refuses a summary/row mismatch)."""
    lines = _read(CDC_S1B).splitlines()
    rows = [l for l in lines if re.match(r"^\s*\d+\s+CDC-\d+\s+Critical\s", l) and pred(l)]
    head = [l for l in lines if l.startswith(" Row  ID")]
    cnt = {}
    for l in rows:
        i = l.split()[1]
        cnt[i] = cnt.get(i, 0) + 1
    summ = ["%-7s Critical  %5d  x" % (i, n) for i, n in sorted(cnt.items())]
    return "\n".join(summ + head + rows) + "\n"


def test_split_cdc_list_passes_the_post_fix_rows(tmp_path):
    """What the split-on card keeps after fixes 4 and 5: only the job_rows_r rows and the
    ar1 fan-out.  All allowed, nothing refused, nothing unknown, no failure."""
    txt = _s1b_rows(lambda l: "rows_r_reg" in l or "g_split.u/ar1_reg/D" in l)
    out = _split_cdc_run(tmp_path, txt)
    assert re.search(r"^JCCARD_CDC_A450 allowed 30 refused 0 unknown 0$", out, re.M), out
    assert "JCCARD_FAIL" not in out


def test_split_cdc_list_refuses_cdc10_even_on_a_listed_pin_and_an_unknown_row(tmp_path):
    """Teeth.  (1) The CDC-10 row moved onto ar1's D pin, a destination a rule allows: still
    refused, by id.  Attribution control: the same row with refuse_ids empty is allowed by
    a rule, so it is the id refusal, not a rule miss, that refuses it.  (2) A row no rule
    names (a job register into a tile, the near-miss of job_rows_r) stays unknown."""
    cdc10 = [l for l in _read(CDC_S1B).splitlines() if re.match(r"^\s*\d+\s+CDC-10\s", l)]
    assert len(cdc10) == 1
    moved = cdc10[0].replace("u_bd/jcc_i/eng/inst/eng/dfetch/g_dc.run_s1_reg/D",
                             TC_CARD + "/ar1_reg/D")
    assert moved != cdc10[0]
    near = cdc10[0].replace(" CDC-10 ", " CDC-13 ").replace(
        "u_bd/jcc_i/eng/inst/eng/dfetch/g_dc.fsm/st_reg[0]_replica_2/C", TC_CARD + "/back/rows_r_reg[3]/C").replace(
        "u_bd/jcc_i/eng/inst/eng/dfetch/g_dc.run_s1_reg/D", TC_CARD + "/fast/g_t[3].tile/foo_reg/D")
    txt = "CDC-10  Critical      1  x\nCDC-13  Critical      1  x\n%s\n%s\n" % (moved, near)
    out = _split_cdc_run(tmp_path, txt)
    assert re.search(r"^JCCARD_CDC_A450 allowed 0 refused 1 unknown 1$", out, re.M), out
    assert re.search(r"^JCCARD_CDC_REPORT_UNKNOWN .*g_t\[3\]\.tile/foo_reg/D", out, re.M)
    # the control: no id refusal -> the moved CDC-10 row matches a rule
    ctl = (_post_prelude(tmp_path) + "source {%s}\n" % A450_CDC +
           "set r [concat [jccard_a450_rules u_bd/jcc_i %s] [a450_cdc_rules %s x]]\n"
           % (_tcl_brace(TC_CARD), _tcl_brace(TC_CARD)) +
           "lassign [jccard_a450_cdc_split [list %s] $r {}] h f u\n" % _tcl_brace(moved) +
           'puts "CTL [dict keys $h] [llength $f] [llength $u]"\n')
    r = _tclsh(ctl, tmp_path)
    assert re.search(r"^CTL (rst_ar1|core_reset_fanout_ar1) 0 0$", r.stdout, re.M), r.stdout + r.stderr


def test_build_card_split_floorplan_directives_and_cdc_wiring():
    """Static: under the split, build_card.tcl floorplans A with the gate's call and port
    map, floorplans the 10 IP cells, checks the floorplan as placed before routing, refuses
    any -impl but explore, and runs the split-on CDC list."""
    import sys
    sys.path.insert(0, os.path.join(REPO, "hw", "fk33"))
    saved = sys.argv
    sys.argv = ["gen_pcieep.py"]
    import gen_pcieep as P
    sys.argv = saved
    code = "\n".join(_code_lines(_build()))
    m = re.search(r"a450_pblocks \{\.\*/g_split\\\.u/fast\} \"\$::a450_bd/hbm/\*\" \\\s*\{([^}]*)\}", code)
    assert m and [int(x) for x in m.group(1).split()] == list(P.ENG_PORT_MAP[:24])
    assert "a450_ip_pblocks [a450_ip_chains [a450_re_quote $::a450_bd]]" in code
    ex = _seg(code, 'if {$impl eq "explore"} {', "} elseif")
    order = [ex.index(s) for s in ("place_design -directive ExtraTimingOpt", "jcc_a450_placed",
                                   "route_design -directive AggressiveExplore")]
    assert order == sorted(order), ex
    assert "AltSpreadLogic_high" not in ex
    assert re.search(r'if \{\$::a450_split && \$impl ne "explore"\} \{ jcc_fail', code)
    assert "a450_pblocks_verify" in _seg(code, "proc jcc_a450_placed", "\n}")
    assert re.search(r"^\s*lassign \[jccard_a450_cdc_split \$crit_unknown \$a4r\]", code, re.M)


# ---- plan 2026-11-23-b-lanes-nwide Task 21: the levers card's B report_cdc scan ---------
# The REAL B rows of the B gate's routed run full_400 (hw/jc/card/testdata/
# cdc_b225_full_400_brows.rpt, every Critical/Warning row on B, the grant or C's
# converters), read by jccard_b_cdc_eval with the gate's own rules (b225_cdc_rules, sourced
# from hw/jc/b225/b225_cdc.tcl).  Two prefixes: the gate's (b225_i, the stub as the static
# base source), and the card's (u_bd/jcc_i, the seam's r_bst_base / r_bcb_base), the latter
# made from the same rows by renaming, since no levers card has been built.
B225_CDC = os.path.join(REPO, "hw", "jc", "b225", "b225_cdc.tcl")
CDC_B400 = os.path.join(DATA, "cdc_b225_full_400_brows.rpt")
BS_GATE = "b225_i/card/inst/u/gb_split.u_bsplit"
BS_CARD = "u_bd/jcc_i/card/inst/u/gb_split.u_bsplit"
# the gate's own B rule counts on full_400 (cdc_rescan_full_400.txt CRS_with and the run's
# B225HBM_CDC_RULE lines, restricted to B's labels)
B400_HITS = {"done_yexp": 8, "job_alpe": 8, "job_bete": 8, "job_layer": 6, "job_layer_lbase_dsp": 3,
             "job_qexp": 24, "job_srst": 1, "job_tadv": 1, "job_tk0": 1, "job_zexp": 8,
             "nfx_ar_rp_gray": 1, "nfx_ar_wp_gray": 1, "nfx_r_rp_gray": 1, "nfx_r_wp_gray": 1,
             "static_state_base_lb": 128}


def _card_rows(txt, const_lb_k=True):
    """The gate's rows renamed to the card: the BD prefix, and the stub's bst_state_base
    register to the seam's r_bst_base (or, for the lbase_k rows, r_bcb_base: on the card
    bst_const_base is its own seam register)."""
    out = []
    for l in txt.splitlines():
        l = l.replace("b225_i/", "u_bd/jcc_i/")
        if "bstub/bst_state_base_reg" in l:
            reg = "r_bcb_base_reg" if (const_lb_k and "lbase_k_reg" in l) else "r_bst_base_reg"
            l = l.replace("u_bd/jcc_i/card/inst/u/bstub/bst_state_base_reg", "u_bd/jcc_i/fk33_seam_0/inst/" + reg)
        out.append(l)
    return "\n".join(out) + "\n"


def _summ(txt, delta=0):
    """The report's summary table for the detail rows of `txt` (Critical and Warning counts by
    id), as report_cdc writes it, prepended; `delta` mis-states the first count."""
    cnt = {}
    for l in txt.splitlines():
        m = re.match(r"^\s*\d+\s+(CDC-\d+)\s+(Critical|Warning)\s", l)
        if m:
            cnt[m.groups()] = cnt.get(m.groups(), 0) + 1
    summ = []
    for i, ((cid, sev), n) in enumerate(sorted(cnt.items())):
        summ.append("%-7s %-8s  %5d  x" % (cid, sev, n + (delta if i == 0 else 0)))
    return "\n".join(summ) + "\n" + txt


def _b_eval(tmp_path, txt, bs, bd, base="card", drop=(), drop_dst_sub=None):
    """`drop` removes rules by label; `drop_dst_sub` removes the rules whose destination
    regexp contains that substring (one entry of a label that has several)."""
    base_expr = {"card": "[jccard_b_base_src %s]" % _tcl_brace(bd), "stub": "{}"}[base]
    dsub = "" if drop_dst_sub is None else drop_dst_sub
    script = (_post_prelude(tmp_path) + "source {%s}\nsource {%s}\n" % (A450_CDC, B225_CDC) +
              "set rules {}\n"
              "foreach r [b225_cdc_rules %s %s %s] { if {[lindex $r 0] ni {%s} && "
              "({%s} eq {} || [string first {%s} [lindex $r 2]] < 0)} { lappend rules $r } }\n"
              % (_tcl_brace(bs), _tcl_brace(bd), base_expr, " ".join(drop), dsub, dsub) +
              "lassign [jccard_b_cdc_eval %s $rules [jccard_b_touch_re %s] [b225_cdc_need]] u m h c\n"
              % (_tcl_file(tmp_path, txt), _tcl_brace(bd)) +
              'foreach l $u { puts "UNEXP $l" }\nputs "MISS $m"\nputs "CNT [llength $c]"\n'
              'foreach k [lsort [dict keys $h]] { puts "HIT $k [dict get $h $k]" }\n')
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    unexp = re.findall(r"^UNEXP (.*)$", r.stdout, re.M)
    miss = re.search(r"^MISS ?(.*)$", r.stdout, re.M).group(1).split()
    hits = {m.group(1): int(m.group(2)) for m in re.finditer(r"^HIT (\S+) (\d+)$", r.stdout, re.M)}
    _b_eval.cnt = int(re.search(r"^CNT (\d+)$", r.stdout, re.M).group(1))
    return unexp, miss, hits


def test_21_b_cdc_gate_prefix_reproduces_the_gate_on_its_own_rows(tmp_path):
    unexp, miss, hits = _b_eval(tmp_path, _read(CDC_B400), BS_GATE, "b225_i", base="stub")
    assert unexp == [] and miss == []
    assert {k: v for k, v in hits.items() if k in B400_HITS} == B400_HITS


def test_21_b_cdc_card_prefix_with_the_seam_source_passes_the_card_rows(tmp_path):
    unexp, miss, hits = _b_eval(tmp_path, _card_rows(_read(CDC_B400)), BS_CARD, "u_bd/jcc_i")
    assert unexp == [] and miss == []
    assert {k: v for k, v in hits.items() if k in B400_HITS} == B400_HITS


def test_21_b_cdc_teeth_prefix_and_base_source(tmp_path):
    card = _card_rows(_read(CDC_B400))
    # the card's rows against the GATE's prefix: no rule matches, every row is B's (the card
    # touch regexp), so all are unexpected and nothing needed is hit
    nrows = len([l for l in card.splitlines() if re.match(r"^\s*\d+\s+CDC-\d+\s+(Critical|Warning)\s", l)])
    unexp, miss, hits = _b_eval(tmp_path, card, BS_GATE, "b225_i", base="stub")
    assert len(unexp) == 0 and len(miss) == 6        # gate touch regexp sees none of the card's rows
    # card prefix but the gate's (stub) base source: the 128 static rows are refused
    unexp, miss, hits = _b_eval(tmp_path, card, BS_CARD, "u_bd/jcc_i", base="stub")
    assert len(unexp) == 128 and all("fk33_seam_0/inst/r_b" in u for u in unexp), unexp[:3]
    assert nrows == 202


# ---- Task 24d: the jccard_blanes2 resume's 66 seam -> *_psdsp rows ------------------------
# The REAL B rows of the levers card's routed report_cdc (jccard_blanes2, testdata/
# cdc_jccard_blanes2_brows.rpt).  The resume refused 66 CDC-1 rows from the seam's
# r_bst_base / r_bcb_base into j_layer_reg[5]_psdsp[_N]/D: phys_opt's push-outs of the
# lbase_k / lbase_m DSP P registers (MEASURED on the routed checkpoint, Task 24d probe).
# static_state_base_lb's source-scoped psdsp entry lists them.
CDC_BL2 = os.path.join(DATA, "cdc_jccard_blanes2_brows.rpt")


def test_24d_b_cdc_blanes2_rows_pass_with_the_psdsp_entry(tmp_path):
    unexp, miss, hits = _b_eval(tmp_path, _read(CDC_BL2), BS_CARD, "u_bd/jcc_i")
    assert unexp == [] and miss == [], unexp[:3]
    # the resume's own JCCARD_B_CDC_RULE counts for B's labels, plus the 66 push-out rows
    assert {k: v for k, v in hits.items() if k in B400_HITS} == dict(B400_HITS, static_state_base_lb=66 + 66), hits


def test_24d_b_cdc_blanes2_teeth_without_the_psdsp_entry_refuses_exactly_the_66(tmp_path):
    unexp, miss, hits = _b_eval(tmp_path, _read(CDC_BL2), BS_CARD, "u_bd/jcc_i", drop_dst_sub="_psdsp")
    assert len(unexp) == 66, len(unexp)
    assert all(re.match(r"^CDC-1 Critical u_bd/jcc_i/fk33_seam_0/inst/r_(bst|bcb)_base_reg\[\d+\]/C -> "
                        r"u_bd/jcc_i/card/inst/u/gb_split\.u_bsplit/j_layer_reg\[5\]_psdsp(_\d+)?/D$", u)
               for u in unexp), unexp[:3]
    # the same rows with the gate's (stub) base source: the source scope refuses them too
    unexp, miss, hits = _b_eval(tmp_path, _read(CDC_BL2), BS_CARD, "u_bd/jcc_i", base="stub")
    assert sum(1 for u in unexp if "_psdsp" in u and "fk33_seam_0" in u) == 66, unexp[:3]


def test_24d_b_cdc_blanes2_teeth_another_source_into_a_psdsp_still_refuses(tmp_path):
    rows = [l for l in _read(CDC_BL2).splitlines() if "fk33_seam_0/inst/r_bst_base_reg[3]/C" in l and "_psdsp" in l]
    assert len(rows) == 1, rows
    hdr = [l for l in _read(CDC_BL2).splitlines() if l.lstrip().startswith("Row  ID")]
    src = "u_bd/jcc_i/fk33_seam_0/inst/r_bst_base_reg[3]/C"
    alts = ["u_bd/jcc_i/fk33_seam_0/inst/r_bst_len_reg[3]/C", BS_CARD + "/j_tk0_reg/C",
            BS_CARD + "/j_layer_reg[3]/C", BS_CARD + "/u_state/gsplit1.lbase_e_reg[3]/C",
            "u_bd/jcc_i/card/inst/u/bstub/bst_state_base_reg[3]/C"]
    txt = "\n".join(hdr + [rows[0].replace(src, a) for a in alts]) + "\n"
    unexp, miss, hits = _b_eval(tmp_path, txt, BS_CARD, "u_bd/jcc_i")
    assert len(unexp) == len(alts), unexp
    # and the seam into a non-push-out endpoint under the split B, or into a push-out
    # outside it, is not listed by this entry either
    dst = BS_CARD + "/j_layer_reg[5]_psdsp_1/D"
    row = [l for l in _read(CDC_BL2).splitlines() if l.rstrip().endswith(dst) and "r_bst_base_reg[3]/C" in l]
    row = row or [rows[0].replace(rows[0].split()[-1], dst)]
    bad_dsts = [BS_CARD + "/bj_layer_reg[0]/D", BS_CARD + "/j_layer_reg[5]_psdspx/D",
                BS_CARD + "/j_layer_reg[5]_psdsp_1/Q", "u_bd/jcc_i/card/inst/u/gnmx.u_nfx/x_psdsp_1/D"]
    txt = "\n".join(hdr + [row[0].replace(row[0].split()[-1], d) for d in bad_dsts]) + "\n"
    unexp, miss, hits = _b_eval(tmp_path, txt, BS_CARD, "u_bd/jcc_i")
    assert len(unexp) == len(bad_dsts), unexp


# ---- N2 (B_BG_MOVE): the jccard_n2a build's 92 j_srst / j_tadv -> bq rows ------------------
# The REAL B rows of the N2 card's routed report_cdc (jccard_n2a, testdata/
# cdc_jccard_n2a_brows.rpt).  The build refused 92 rows (n2a-cdc-unlisted): the sticky job
# flags into bq's state and the z handshake hanging off it (bq's C_IDLE start-class branch
# and C_BGW, rtl/gdn_bsplit.vhd).  job_flags_bq lists them, source-scoped to the two flags
# and scoped to exactly those destination registers (docs/debugging/2026-12-03_n2-cdc-unlisted.md).
CDC_N2A = os.path.join(DATA, "cdc_jccard_n2a_brows.rpt")
N2A_FLAG_DSTS = re.compile(r"^u_bd/jcc_i/card/inst/u/gb_split\.u_bsplit/(b_hz_reg/D|js_inval_reg/D|"
                           r"z_valid_reg/D|bq\.(cs|h|zph)_reg\[\d+\]/D|zra_reg\[\d+\](_rep)?/(D|CE|R)|"
                           r"u_mz/mem_reg_\d+/REGCEAREGCE)$")


def test_n2_b_cdc_n2a_rows_pass_with_job_flags_bq(tmp_path):
    unexp, miss, hits = _b_eval(tmp_path, _read(CDC_N2A), BS_CARD, "u_bd/jcc_i")
    assert unexp == [] and miss == [], unexp[:3]
    assert hits["job_flags_bq"] == 92 and hits["job_srst"] == 1 and hits["job_tadv"] == 1, hits


def test_n2_b_cdc_n2a_teeth_without_job_flags_bq_refuses_exactly_the_build_s_92(tmp_path):
    unexp, miss, hits = _b_eval(tmp_path, _read(CDC_N2A), BS_CARD, "u_bd/jcc_i", drop=("job_flags_bq",))
    assert len(unexp) == 92, len(unexp)
    # the same 92 lines the build printed as JCCARD_B_CDC_UNLISTED
    built = [l[len("JCCARD_B_CDC_UNLISTED "):] for l in _read(os.path.join(DATA, "jccard_n2a_b_cdc_unlisted.txt")).splitlines()
             if l.startswith("JCCARD_B_CDC_UNLISTED ")]
    assert sorted(unexp) == sorted(built)
    for u in unexp:
        m = re.match(r"^CDC-\d+ (Critical|Warning) (\S+) -> (\S+)$", u)
        assert m and m.group(2) in (BS_CARD + "/j_srst_reg/C", BS_CARD + "/j_tadv_reg/C"), u
        assert N2A_FLAG_DSTS.match(m.group(3)), u


def test_n2_b_cdc_job_flags_bq_is_scoped_both_ways(tmp_path):
    rows = _read(CDC_N2A).splitlines()
    hdr = [l for l in rows if l.lstrip().startswith("Row  ID")]
    one = [l for l in rows if l.rstrip().endswith(BS_CARD + "/bq.cs_reg[1]/D") and "/j_srst_reg/C" in l]
    assert len(one) == 1, one
    src = BS_CARD + "/j_srst_reg/C"
    # another job value, the clk side's sticky flags, or a bclk register into a listed destination
    alts = [BS_CARD + "/j_layer_reg[3]/C", BS_CARD + "/j_tk0_reg/C", BS_CARD + "/j_qexp_reg[0][3]/C",
            BS_CARD + "/f_srst_reg/C", BS_CARD + "/f_tadv_reg/C", BS_CARD + "/j_srst_reg_rep/C",
            "u_bd/jcc_i/fk33_seam_0/inst/r_bst_base_reg[3]/C"]
    txt = "\n".join(hdr + [one[0].replace(src, a) for a in alts]) + "\n"
    unexp, miss, hits = _b_eval(tmp_path, txt, BS_CARD, "u_bd/jcc_i")
    assert len(unexp) == len(alts) and "job_flags_bq" not in hits, unexp
    # the flags into anything else under the split B
    dst = BS_CARD + "/bq.cs_reg[1]/D"
    bad = [BS_CARD + "/bj_layer_reg[0]/D", BS_CARD + "/bq.seg_reg[0]/D", BS_CARD + "/bq.ycnt_reg[0]/D",
           BS_CARD + "/u_my/mem_reg_0/REGCEAREGCE", BS_CARD + "/u_mz/mem_reg_0/WEA[0]",
           BS_CARD + "/zra_reg[0]_rep__0/D", BS_CARD + "/zra_reg[0]/Q", BS_CARD + "/b_hz_reg/CE",
           BS_CARD + "/u_jseq/inval_q_reg/D", BS_CARD + "/bq.cs_reg/D"]
    txt = "\n".join(hdr + [one[0].replace(dst, d) for d in bad]) + "\n"
    unexp, miss, hits = _b_eval(tmp_path, txt, BS_CARD, "u_bd/jcc_i")
    assert len(unexp) == len(bad) and "job_flags_bq" not in hits, unexp


def test_n2_names_pass_on_n2a_cells_and_refuse_without_a_destination(tmp_path):
    # n2a's rows name no lbase DSP input (no job_layer_lbase_dsp row on n2a), so the cells are
    # n2a's together with full_400's card cells, as a synthesised netlist has both
    real = sorted(set(_cells_from_rows(_read(CDC_N2A))) | set(_cells_from_rows(_card_rows(_read(CDC_B400)))))
    lines, fails = _names_run(tmp_path, real)
    assert fails == [], fails
    assert "rule job_flags_bq src 1 dst 1" in lines, lines
    # no bq destination cell at all (z_valid and every other one gone): refused by name
    gone = [c for c in real if not re.search(r"gb_split\.u_bsplit/(b_hz_reg|js_inval_reg|z_valid_reg|"
                                             r"bq\.|zra_reg|u_mz/mem_reg)", c)]
    lines, fails = _names_run(tmp_path, gone)
    assert [f.split(":")[0] for f in fails] == ["rule job_flags_bq"], fails


def test_21_b_cdc_teeth_dropped_rule_and_vacuous(tmp_path):
    card = _card_rows(_read(CDC_B400))
    # full_400's refusal, on the card: without job_layer_lbase_dsp the 3 CDC-14 rows are unexpected
    unexp, miss, hits = _b_eval(tmp_path, card, BS_CARD, "u_bd/jcc_i", drop=("job_layer_lbase_dsp",))
    assert len(unexp) == 3 and all(u.startswith("CDC-14 Critical") and "lbase_" in u for u in unexp), unexp
    # b_nfx's four pointers gone from the report: a vacuous scan, refused by name
    nonfx = "\n".join(l for l in card.splitlines() if "gnmx.u_nfx" not in l) + "\n"
    unexp, miss, hits = _b_eval(tmp_path, nonfx, BS_CARD, "u_bd/jcc_i")
    assert unexp == [] and sorted(miss) == ["nfx_ar_rp_gray", "nfx_ar_wp_gray", "nfx_r_rp_gray", "nfx_r_wp_gray"]
    # a row off B (A's tile) that no rule names is not B's to count; the same kind of row
    # INTO B is
    off = ("  1  CDC-1  Critical  1-bit unknown CDC circuitry  0  Max Delay Datapath Only  "
           "u_bd/jcc_i/eng/inst/eng/x_reg/C  u_bd/jcc_i/eng/inst/eng/y_reg/D\n")
    on = off.replace("u_bd/jcc_i/eng/inst/eng/y_reg/D", BS_CARD + "/u_gdn/y_reg/D")
    unexp, miss, hits = _b_eval(tmp_path, card + off, BS_CARD, "u_bd/jcc_i")
    assert unexp == []
    unexp, miss, hits = _b_eval(tmp_path, card + on, BS_CARD, "u_bd/jcc_i")
    assert len(unexp) == 1 and "u_gdn/y_reg/D" in unexp[0]


# build_card.tcl's OWN B-scan block, cut out by marker and run under tclsh on the card rows
B_SCAN_START = "# the B scan (Task 21)"
B_SCAN_END = "set crit_bad [llength $crit_unknown]"


def _b_block_run(tmp_path, txt):
    blk = _seg(_build(), B_SCAN_START, B_SCAN_END)
    txt = _summ(txt)
    script = (_post_prelude(tmp_path) + "source {%s}\nsource {%s}\n" % (A450_CDC, B225_CDC) +
              'proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 0 }\n'
              "set ::jcc_b_levers 1\nset ::a450_bd u_bd/jcc_i\nset ::jcc_bs %s\n" % _tcl_brace(BS_CARD) +
              "set cdc_txt %s\n" % _tcl_file(tmp_path, txt) + blk + '\nputs "BLOCK_END"\n')
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


def test_21_build_card_b_scan_block_passes_and_refuses(tmp_path):
    card = _card_rows(_read(CDC_B400))
    out = _b_block_run(tmp_path, card)
    assert re.search(r"^JCCARD_B_CDC_UNEXPECTED 0$", out, re.M) and "JCCARD_FAIL" not in out, out
    assert re.search(r"^JCCARD_B_CDC_RULE job_layer_lbase_dsp 3$", out, re.M), out
    assert "BLOCK_END" in out
    bad = card + ("  1  CDC-1  Critical  1-bit unknown CDC circuitry  0  Max Delay Datapath Only  "
                  "u_bd/jcc_i/eng/inst/eng/x_reg/C  %s/u_gdn/y_reg/D\n" % BS_CARD)
    out = _b_block_run(tmp_path, bad)
    assert re.search(r"^JCCARD_B_CDC_UNEXPECTED 1$", out, re.M), out
    assert re.search(r"^JCCARD_FAIL B report_cdc: 1 crossing", out, re.M) and "BLOCK_END" not in out
    nonfx = "\n".join(l for l in card.splitlines() if "gnmx.u_nfx" not in l) + "\n"
    out = _b_block_run(tmp_path, nonfx)
    assert re.search(r"^JCCARD_FAIL B report_cdc: no row for nfx_", out, re.M), out


# ---- Task 21 follow-up: the summary count, and the allowed list's names after synthesis ---
def test_21f_b_cdc_summary_count_is_the_gate_s_rule(tmp_path):
    card = _card_rows(_read(CDC_B400))
    _b_eval(tmp_path, _summ(card), BS_CARD, "u_bd/jcc_i")
    assert _b_eval.cnt == 0                                  # stated == parsed
    _b_eval(tmp_path, _summ(card, delta=1), BS_CARD, "u_bd/jcc_i")
    assert _b_eval.cnt == 1                                  # one more stated than parsed
    _b_eval(tmp_path, card, BS_CARD, "u_bd/jcc_i")
    assert _b_eval.cnt == 1                                  # no summary table at all


def test_21f_build_card_b_scan_refuses_a_count_mismatch(tmp_path):
    card = _card_rows(_read(CDC_B400))
    blk = _seg(_build(), B_SCAN_START, B_SCAN_END)
    script = (_post_prelude(tmp_path) + "source {%s}\nsource {%s}\n" % (A450_CDC, B225_CDC) +
              'proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 0 }\n'
              "set ::jcc_b_levers 1\nset ::a450_bd u_bd/jcc_i\nset ::jcc_bs %s\n" % _tcl_brace(BS_CARD) +
              "set cdc_txt %s\n" % _tcl_file(tmp_path, _summ(card, delta=-1)) + blk + '\nputs "BLOCK_END"\n')
    r = _tclsh(script, tmp_path)
    assert re.search(r"^JCCARD_B_CDC_COUNT report_cdc: summary counts 201 Critical\+Warning, parsed 202 rows$",
                     r.stdout, re.M), r.stdout + r.stderr
    assert re.search(r"^JCCARD_FAIL B report_cdc: report_cdc: summary counts", r.stdout, re.M)


def _cells_from_rows(txt, base_q=True):
    """The cell names the gate's own report rows name: each pin's owner (the last path element
    dropped), a compressed bus [i:j] read as its bit [i]."""
    cells = set()
    for l in txt.splitlines():
        if not re.match(r"^\s*\d+\s+CDC-\d+\s+(Critical|Warning)\s", l):
            continue
        f = re.findall(r"\S+(?: \S+)*", l.strip())
        for pin in f[-2:]:
            c = pin.rsplit("/", 1)[0]
            cells.add(re.sub(r"\[(\d+):\d+\]", r"[\1]", c))
    # the movers' base_q DSP: no full_400 row names it (static_state_base raised none), but
    # the cell exists (MEASURED: full_400's own B225HBM_WNS_ACLK START pin
    # .../gsplit1.u_edma/base_q_reg/DSP_OUTPUT_INST/CLK), and rule lbase_base_q (Task 24c)
    # names it as its destination
    if base_q:
        pre = "u_bd/jcc_i/" if any(c.startswith("u_bd/jcc_i/") for c in cells) else "b225_i/"
        cells.add(pre + "card/inst/u/gb_split.u_bsplit/u_state/gsplit1.u_edma/base_q_reg/DSP_OUTPUT_INST")
    # rule job_flags_bq (N2): its source j_srst_reg is named by full_400's job_srst row; its
    # destinations by none of full_400's rows (before B_BG_MOVE the flags reached only
    # b_srst_p / b_tadv_p), but bq's z handshake register z_valid exists in every split B
    # (MEASURED: jccard_n2a's routed rows name .../gb_split.u_bsplit/z_valid_reg/D)
    pre = "u_bd/jcc_i/" if any(c.startswith("u_bd/jcc_i/") for c in cells) else "b225_i/"
    cells.add(pre + "card/inst/u/gb_split.u_bsplit/z_valid_reg")
    return sorted(cells)


def _names_run(tmp_path, cells, bd="u_bd/jcc_i", bs=BS_CARD):
    roots = [bs, bd + "/card/inst/u/gnmx.u_nfx", bd + "/fk33_seam_0"] + \
            ["%s/%s" % (bd, c) for c in ("ld_cdc", "d_cdc", "bc_cc0", "bc_cc1", "bc_ccw")]
    # the stub: get_cells <name> -> that cell if it exists; -hierarchical -filter
    # {NAME =~ "<root>/*"} -> every cell below <root>
    stub = ("set ::CELLS %s\n" % _tcl_file(tmp_path, "\n".join(cells)) +
            "set ::CELLS [split [string trim $::CELLS] \\n]\n"
            "proc get_cells {args} {\n"
            "  set i [lsearch -exact $args -filter]\n"
            "  if {$i >= 0} {\n"
            "    regexp {NAME =~ \"(.*)/\\*\"} [lindex $args [expr {$i + 1}]] -> r\n"
            "    set o {}; foreach c $::CELLS { if {[string first \"$r/\" $c] == 0} { lappend o $c } }; return $o\n"
            "  }\n"
            "  set n [lindex $args end]; if {[lsearch -exact $::CELLS $n] >= 0} { return [list $n] }; return {}\n"
            "}\n")
    script = (_post_prelude(tmp_path) + "source {%s}\nsource {%s}\n" % (A450_CDC, B225_CDC) + stub +
              "lassign [jccard_b_cdc_names [b225_cdc_rules %s %s [jccard_b_base_src %s]] %s {%s}] f l\n"
              % (_tcl_brace(bs), _tcl_brace(bd), _tcl_brace(bd), _tcl_brace(bd), " ".join(roots)) +
              'foreach x $l { puts "LINE $x" }\nforeach x $f { puts "FAIL $x" }\n')
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    return (re.findall(r"^LINE (.*)$", r.stdout, re.M), re.findall(r"^FAIL (.*)$", r.stdout, re.M))


def test_21f_names_pass_on_the_cells_the_gate_rows_name(tmp_path):
    cells = _cells_from_rows(_card_rows(_read(CDC_B400)))
    lines, fails = _names_run(tmp_path, cells)
    assert fails == [], fails
    rl = [l for l in lines if l.startswith("rule ") and "skipped" not in l]
    assert len(rl) == 19 and all(l.endswith("src 1 dst 1") for l in rl), rl
    assert "base r_bst_base" in " ".join(lines) and "base r_bcb_base" in " ".join(lines)
    # the DSP and LUTRAM forms also pass as the MACRO cell (synthesis may not show the
    # internal cell): drop every */DSP_*_INST and */DP cell, keep their parents
    macro = sorted({re.sub(r"/(DSP_OUTPUT_INST|DSP_A_B_DATA_INST|DP)$", "", c) for c in cells})
    lines, fails = _names_run(tmp_path, macro)
    assert fails == [], fails


def test_24d_names_pass_on_a_fresh_build_with_no_psdsp_cells(tmp_path):
    """A fresh synthesis has no phys_opt push-outs: the psdsp entry of static_state_base_lb
    names its cells by its own 4th/5th elements (the seam base and the lbase registers), so
    the name check must pass with every *_psdsp* cell absent.  And on the levers card's real
    routed rows (jccard_blanes2, which do have them) it passes too."""
    cells = [c for c in _cells_from_rows(_card_rows(_read(CDC_B400))) if "_psdsp" not in c]
    assert not any("_psdsp" in c for c in cells)
    lines, fails = _names_run(tmp_path, cells)
    assert fails == [], fails
    rl = [l for l in lines if l.startswith("rule static_state_base_lb ")]
    assert len(rl) == 2 and all(l.endswith("src 1 dst 1") for l in rl), rl
    real = _cells_from_rows(_read(CDC_BL2))
    assert sum(1 for c in real if "_psdsp" in c) >= 66
    lines, fails = _names_run(tmp_path, real)
    assert fails == [], fails


def test_21f_names_refuse_a_renamed_seam_register_and_a_missing_dsp(tmp_path):
    cells = _cells_from_rows(_card_rows(_read(CDC_B400)))
    # the seam's state base named otherwise: its base line and nothing else on r_bst fails
    ren = [c.replace("/r_bst_base_reg", "/r_bst_base_q_reg") for c in cells]
    lines, fails = _names_run(tmp_path, ren)
    assert any(f.startswith("base r_bst_base: no cell matches") for f in fails), fails
    assert not any("r_bcb_base" in f for f in fails), fails
    # both seam registers renamed: the two static rules' sources fail too
    ren2 = [re.sub(r"/r_(bst|bcb)_base_reg", r"/r_\1_q_reg", c) for c in cells]
    lines, fails = _names_run(tmp_path, ren2)
    assert {f.split(":")[0] for f in fails} == {"rule static_state_base_lb",
                                                "base r_bst_base", "base r_bcb_base"}, fails
    # the lbase DSPs gone (synthesis kept fabric registers): job_layer_lbase_dsp's destination
    nodsp = [c for c in cells if not re.search(r"gsplit1\.(lbase_k_reg|lbase_m_reg|lbase_m1)/DSP_", c)]
    lines, fails = _names_run(tmp_path, nodsp)
    assert len(fails) == 1 and fails[0].startswith("rule job_layer_lbase_dsp: no cell matches the destination "), fails
    # the gate's prefix on the card's cells: everything fails
    lines, fails = _names_run(tmp_path, cells, bd="b225_i", bs=BS_GATE)
    assert len(fails) == 2 * 19 + 2, len(fails)


def test_21f_cell_re_refuses_an_unknown_pin_form(tmp_path):
    script = (_post_prelude(tmp_path) + "source {%s}\n" % A450_CDC +
              "puts [catch {jccard_b_cell_re {^a/b_reg/Q$}} e]\nputs $e\nputs [jccard_b_cell_re {^a/b_reg/C$}]\n")
    r = _tclsh(script, tmp_path)
    out = r.stdout.splitlines()
    assert out[0] == "1" and "no known pin form" in out[1] and out[2] == "^a/b_reg$", r.stdout + r.stderr


def test_21f_base_drivers_report_the_real_driving_cells(tmp_path):
    stub = (
        "proc get_pins {args} {\n"
        "  if {[lsearch -exact $args -leaf] >= 0} {\n"
        "    return {u_bd/jcc_i/fk33_seam_0/inst/r_bst_base_reg[0]/Q u_bd/jcc_i/fk33_seam_0/inst/r_bst_base_reg[1]/Q}\n"
        "  }\n"
        "  return {B/bst_state_base[0] B/bst_state_base[1]}\n"
        "}\n"
        "proc get_nets {args} { return {n0 n1} }\n")
    script = (_post_prelude(tmp_path) + stub + "puts [jccard_b_base_drivers B]\n")
    r = _tclsh(script, tmp_path)
    assert r.stdout.strip() == ("bst_state_base {{u_bd/jcc_i/fk33_seam_0/inst/r_bst_base_reg[*]}} "
                                "bst_const_base {{u_bd/jcc_i/fk33_seam_0/inst/r_bst_base_reg[*]}}"), r.stdout + r.stderr


def test_21f_build_card_runs_the_names_check_before_placement():
    t = _build()
    i = t.index("jccard_b_cdc_names [b225_cdc_rules $::jcc_bs $::a450_bd [jccard_b_base_src $::a450_bd]]")
    assert t.index("set ::jcc_cb [b225_cdc $::jcc_bs $::a450_cc $::a450_ca]") < i < t.index('jcc_fail "constraints: $err"')
    assert i < t.index("place_design -directive ExtraTimingOpt")
    assert 'error "JCCARD_B_CDC_NAMES: [llength $bn_fail]' in t
    assert 'puts "JCCARD_B_CDC_NAMES driver $port {$drv}"' in t
    assert t.index('puts "JCCARD_B_CDC_NAMES driver') < t.index('error "JCCARD_B_CDC_NAMES:')


NAMES_START = "# Task 21 follow-up: the allowed list's names"
NAMES_END = 'puts "JCCARD_B_CDC_NAMES OK"'


def _names_block_run(tmp_path, cells):
    blk = _seg(_build(), NAMES_START, NAMES_END) + NAMES_END + "\n"
    stub = ("set ::CELLS %s\n" % _tcl_file(tmp_path, "\n".join(cells)) +
            "set ::CELLS [split [string trim $::CELLS] \\n]\n"
            "proc get_cells {args} {\n"
            "  set i [lsearch -exact $args -filter]\n"
            "  if {$i >= 0} {\n"
            "    regexp {NAME =~ \"(.*)/\\*\"} [lindex $args [expr {$i + 1}]] -> r\n"
            "    set o {}; foreach c $::CELLS { if {[string first \"$r/\" $c] == 0} { lappend o $c } }; return $o\n"
            "  }\n"
            "  set n [lindex $args end]; if {[lsearch -exact $::CELLS $n] >= 0} { return [list $n] }; return {}\n"
            "}\n"
            "proc get_pins {args} { return {} }\nproc get_nets {args} { return {} }\n")
    script = (_post_prelude(tmp_path) + "source {%s}\nsource {%s}\n" % (A450_CDC, B225_CDC) + stub +
              "set ::a450_bd u_bd/jcc_i\nset ::jcc_bs %s\n" % _tcl_brace(BS_CARD) +
              "if {[catch {\n" + blk + "} err]} { puts \"JCCARD_FAIL constraints: $err\" }\n")
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


def test_21f_build_card_names_block_passes_and_refuses(tmp_path):
    cells = _cells_from_rows(_card_rows(_read(CDC_B400)))
    out = _names_block_run(tmp_path, cells)
    assert re.search(r"^JCCARD_B_CDC_NAMES OK$", out, re.M) and "JCCARD_FAIL" not in out, out
    assert re.search(r"^JCCARD_B_CDC_NAMES driver bst_state_base \{\}$", out, re.M), out
    ren = [c.replace("/r_bcb_base_reg", "/r_bcb_q_reg") for c in cells]
    out = _names_block_run(tmp_path, ren)
    assert re.search(r"^JCCARD_B_CDC_NAMES FAIL base r_bcb_base: no cell matches", out, re.M), out
    assert re.search(r"^JCCARD_FAIL constraints: JCCARD_B_CDC_NAMES: 1 allowed-list name\(s\)", out, re.M), out
    assert "JCCARD_B_CDC_NAMES OK" not in out



def test_21r_names_check_skips_exactly_static_state_base(tmp_path):
    """Review minor 1: the name check skips static_state_base (0 rows since Task 20c) and no
    other rule; the rule itself stays on the allowed list."""
    cells = _cells_from_rows(_card_rows(_read(CDC_B400)))
    lines, fails = _names_run(tmp_path, cells)
    sk = [l for l in lines if "skipped" in l]
    assert sk == ["rule static_state_base skipped (0 rows since Task 20c; still on the allowed list)"], sk
    assert fails == []
    script = (_post_prelude(tmp_path) + "source {%s}\nsource {%s}\n" % (A450_CDC, B225_CDC) +
              "puts \"SKIP $::JCCARD_B_NAMES_SKIP\"\n"
              "puts \"LABELS [lmap r [b225_cdc_rules B D x] {lindex $r 0}]\"\n")
    r = _tclsh(script, tmp_path)
    assert re.search(r"^SKIP static_state_base$", r.stdout, re.M), r.stdout + r.stderr
    assert "static_state_base" in re.search(r"^LABELS (.*)$", r.stdout, re.M).group(1).split()
    # teeth, on cells WITHOUT the base_q DSP (so static_state_base's destination is absent;
    # lbase_base_q, Task 24c, then fails on it too): with the skip list emptied, static_state_base
    # is refused as well; with the skip, only lbase_base_q
    cells = _cells_from_rows(_card_rows(_read(CDC_B400)), base_q=False)
    lines, fails = _names_run(tmp_path, cells)
    assert [f.split(":")[0] for f in fails] == ["rule lbase_base_q"], fails
    post = _src("hw/jc/card/jccard_post.tcl")
    mut = post.replace("set JCCARD_B_NAMES_SKIP {static_state_base}", "set JCCARD_B_NAMES_SKIP {}")
    assert mut != post
    f = tmp_path / "jccard_post_mut.tcl"
    f.write_text(mut)
    stub = ("set ::CELLS %s\n" % _tcl_file(tmp_path, "\n".join(cells)) +
            "set ::CELLS [split [string trim $::CELLS] \\n]\n"
            "proc get_cells {args} {\n"
            "  set i [lsearch -exact $args -filter]\n"
            "  if {$i >= 0} {\n"
            "    regexp {NAME =~ \"(.*)/\\*\"} [lindex $args [expr {$i + 1}]] -> r\n"
            "    set o {}; foreach c $::CELLS { if {[string first \"$r/\" $c] == 0} { lappend o $c } }; return $o\n"
            "  }\n"
            "  return {}\n"
            "}\n")
    script = ("source {%s}\nsource {%s}\nsource {%s}\n" % (A450_CDC, B225_CDC, f) + stub +
              "lassign [jccard_b_cdc_names [b225_cdc_rules %s u_bd/jcc_i [jccard_b_base_src u_bd/jcc_i]] u_bd/jcc_i {%s}] f l\n"
              % (_tcl_brace(BS_CARD), " ".join([BS_CARD, "u_bd/jcc_i/card/inst/u/gnmx.u_nfx", "u_bd/jcc_i/fk33_seam_0",
                                                "u_bd/jcc_i/ld_cdc", "u_bd/jcc_i/d_cdc", "u_bd/jcc_i/bc_cc0",
                                                "u_bd/jcc_i/bc_cc1", "u_bd/jcc_i/bc_ccw"])) +
              'foreach x $f { puts "FAIL $x" }\n')
    r = _tclsh(script, tmp_path)
    fl = re.findall(r"^FAIL (.*)$", r.stdout, re.M)
    assert [x.split(":")[0] for x in fl] == ["rule static_state_base", "rule lbase_base_q"], r.stdout + r.stderr


# ---- review minor 2: build_card's per-clock WNS block, run under tclsh ---------------------
WCLK_START = "set wclk_neg {}"
WCLK_END = 'if {$whs eq "" || $whs < 0}'


def _wclk_run(tmp_path, slacks, allow_neg=0):
    """slacks: tag -> slack or None (no path in that group)."""
    blk = _seg(_build(), WCLK_START, WCLK_END)
    wl = " ".join("%s CLK_%s" % (t, t) for t in slacks)
    sl = " ".join("CLK_%s %s" % (t, "NONE" if v is None else v) for t, v in slacks.items())
    script = ('proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 0 }\n'
              "set ::SL [dict create %s]\n" % sl +
              "proc get_property {p o} { if {$p eq \"NAME\"} { return $o }; return [lindex [split $o =] 1] }\n"
              "proc get_timing_paths {args} {\n"
              "  set g [lindex $args [expr {[lsearch -exact $args -group] + 1}]]\n"
              "  set v [dict get $::SL $g]; if {$v eq \"NONE\"} { return {} }; return [list PATH=$v]\n"
              "}\n"
              "set ::jcc_wclk {%s}\nset allow_neg %d\n" % (wl, allow_neg) + blk + '\nputs "BLOCK_END"\n')
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


def test_21r_wns_clk_block_passes_and_refuses(tmp_path):
    ok = {"clk_core": "0.710", "aclk_a": "0.005", "bclk": "0.000"}
    out = _wclk_run(tmp_path, ok)
    got = re.findall(r"^JCCARD_WNS_CLK (\S+) (\S+)$", out, re.M)
    assert [(t, float(v)) for t, v in got] == [(t, float(v)) for t, v in ok.items()], out
    assert "JCCARD_FAIL" not in out and "BLOCK_END" in out
    # no path in a clock group: refused, allow_neg or not
    for an in (0, 1):
        out = _wclk_run(tmp_path, dict(ok, bclk=None), allow_neg=an)
        assert re.search(r"^JCCARD_WNS_CLK bclk none$", out, re.M), out
        assert re.search(r"^JCCARD_FAIL timing: no setup path in clock group bclk \(CLK_bclk\)$", out, re.M), out
        assert "BLOCK_END" not in out
    # a negative clock: refused by the per-clock check itself (the block ends before the
    # card-wide WNS check), unless allow_neg
    out = _wclk_run(tmp_path, dict(ok, aclk_a="-0.244"))
    assert re.search(r"^JCCARD_FAIL timing per clock: aclk_a -0.244 < 0", out, re.M), out
    assert "BLOCK_END" not in out
    out = _wclk_run(tmp_path, dict(ok, aclk_a="-0.244"), allow_neg=1)
    assert re.search(r"^JCCARD_WNS_CLK_NEGATIVE_ALLOWED aclk_a -0.244$", out, re.M) and "BLOCK_END" in out, out


# ---- review minor 3: -bplace slr1 refused from the BD stamp, in build_card itself ----------
BPL_START = "set _bdt [open $here/jc_card_bd.tcl]; set _bdlev"
BPL_END = 'puts "JCCARD_B_PLACE_LEVERS_OK $bplace"'


def _bpl_run(tmp_path, levers, bplace):
    blk = _seg(_build(), BPL_START, BPL_END) + BPL_END + "\n"
    (tmp_path / "jc_card_bd.tcl").write_text("#     env  JC_B_LEVERS     = %s\n" % levers)
    script = ('proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 0 }\n'
              "set here {%s}\nset bplace %s\n" % (tmp_path, bplace) + blk)
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


def test_21r_build_card_refuses_slr1_on_a_levers_bd(tmp_path):
    out = _bpl_run(tmp_path, "1", "slr1")
    assert re.search(r"^JCCARD_FAIL -bplace slr1 on a JC_B_LEVERS=1 BD: the levers card places B in SLR0", out, re.M), out
    assert "JCCARD_B_PLACE_LEVERS_OK" not in out
    out = _bpl_run(tmp_path, "1", "slr0")
    assert re.search(r"^JCCARD_B_PLACE_LEVERS_OK slr0$", out, re.M) and "JCCARD_FAIL" not in out, out
    for bp in ("slr1", "slr0"):                  # levers off: either, as before
        out = _bpl_run(tmp_path, "(unset)", bp)
        assert re.search(r"^JCCARD_B_PLACE_LEVERS_OK %s$" % bp, out, re.M) and "JCCARD_FAIL" not in out, out


# ---- Task 24c: resume from a routed checkpoint ------------------------------------------
_SPLIT_TCL = r'''
proc tl_cmds {txt} {
  set out {}; set cur ""
  foreach line [split $txt "\n"] {
    if {$cur eq "" && [regexp {^\s*(#|$)} $line]} continue
    append cur $line "\n"
    if {[info complete $cur]} { lappend out [string trim $cur]; set cur "" }
  }
  if {$cur ne ""} { error "incomplete tail" }
  return $out
}
set fh [open [lindex $argv 0]]; set t [read $fh]; close $fh
set cs [tl_cmds $t]
set n 0; set k -1
for {set i 0} {$i < [llength $cs]} {incr i} {
  if {[string match {if {$resume eq ""}*} [lindex $cs $i]]} { incr n; set k $i }
}
puts "NIF $n"
if {$n == 1} {
  set c [lindex $cs $k]
  set fo [open [lindex $argv 1]/then.tcl w]; puts $fo [lindex $c 2]; close $fo
  set fo [open [lindex $argv 1]/else.tcl w]; puts $fo [lindex $c 4]; close $fo
  set fo [open [lindex $argv 1]/post.tcl w]; puts $fo [join [lrange $cs [expr {$k + 1}] end] "\n"]; close $fo
  puts "WORDS [llength $c] [lindex $c 3]"
}
'''


def _parts(tmp_path, text=None):
    f = tmp_path / "bc.tcl"
    f.write_text(text if text is not None else _build())
    s = tmp_path / "split.tcl"
    s.write_text(_SPLIT_TCL)
    r = subprocess.run(["tclsh", str(s), str(f), str(tmp_path)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "NIF 1" in r.stdout and "WORDS 5 else" in r.stdout, r.stdout
    return [(tmp_path / n).read_text() for n in ("then.tcl", "else.tcl", "post.tcl")]


# every post-route check of the full flow, by the sentinel or refusal it prints
POST_CHECKS = ["JCCARD_LINK_EXC_AUDIT", "JCCARD_A450_START_FAIL", "JCCARD_B_BCDC", "JCCARD_BUS_SKEW",
               "JCCARD_CDC_A450", "JCCARD_B_CDC_UNEXPECTED", "JCCARD_B_CDC_COUNT", "JCCARD_CDC_REPORT_CRITICAL",
               "route status", "JCCARD_WNS ", "JCCARD_WHS", "JCCARD_WNS_CLK ", "timing per clock",
               "pre_write_bitstream", "write_bitstream", "write_debug_probes", "report_cdc -details",
               "report_timing_summary", "JCCARD_BIT", "JCCARD_DONE"]


def test_24c_resume_and_full_flow_share_one_post_route_section(tmp_path):
    then, els, post = _parts(tmp_path)
    assert then.rstrip().endswith("write_checkpoint -force $bd/jc_card_routed.dcp")
    assert els.rstrip().endswith('puts "JCCARD_RESUME_SETUP_DONE"')
    code = lambda x: "\n".join(l for l in x.splitlines() if not l.lstrip().startswith("#"))
    for c in POST_CHECKS:
        assert c in code(post), c                               # run after both branches
        assert c not in code(then) and c not in code(els), c     # and in neither branch alone
    assert not re.search(r"^\s*exit\b", els, re.M)
    assert post.rstrip().endswith('puts "JCCARD_DONE"')
    # every global the post-route section reads is set by the resume branch (or before the if)
    head = _build()[:_build().index("# ==== THE FULL FLOW")]
    for v in sorted(set(re.findall(r"\$::([A-Za-z_][A-Za-z_0-9]*)", post))):
        assert re.search(r"(set|lassign .*) ::%s\b" % v, els) or ("::%s" % v) in head and "set ::%s" % v in head \
            or re.search(r"\bset ::%s\b" % v, _build()[_build().index("proc jcc_wclk_setup"):_build().index("# BSCAN census")]), v
    for v in ("aclk_clk",):
        assert re.search(r"^\s*set %s " % v, els, re.M), v


def test_24c_teeth_a_check_in_one_mode_only_is_caught(tmp_path):
    t = _build()
    # mutant: the B read-back moved into the full flow (before its checkpoint): resume would skip it
    blk_start = t.index("# B's crossings (Task 21), read back on the routed design")
    blk_end = t.index("set rp $bd/reports")
    blk = t[blk_start:blk_end]
    mut = t[:blk_start] + t[blk_end:]
    mut = mut.replace("write_checkpoint -force $bd/jc_card_routed.dcp\n} else {",
                      blk + "write_checkpoint -force $bd/jc_card_routed.dcp\n} else {", 1)
    assert mut != t
    then, els, post = _parts(tmp_path, mut)
    code = lambda x: "\n".join(l for l in x.splitlines() if not l.lstrip().startswith("#"))
    assert "JCCARD_B_BCDC" in code(then) and "JCCARD_B_BCDC" not in code(post)   # what the test above refuses


# the resume branch itself, run under tclsh with a stub Vivado
_RESUME_STUB = r'''
set ::PA 2.5; set ::W0 0.136; set ::W1 0.136; set ::UNC_SET 0; set ::MD {}
proc open_checkpoint {f} { puts "STUB open_checkpoint $f" }
rename source ::real_source
proc source {f} {
  if {[string match */b225_cdc.tcl $f] || [string match */a450_cdc.tcl $f]} { uplevel #0 [list ::real_source $f] }
}
proc jcl_pins {p} { return [list "u_bd/jcc_i/loader/inst/u_jc_core/sync/pub_reg/C"] }
proc clk_of {p} {
  foreach {pat ck} {*pub_reg* core *go_r_reg* core *s_start_reg* aclk_a *br1_reg* bclk *j_layer_reg\[3\]* core *lbase* bclk *psdsp* bclk} {
    if {[string match $pat $p]} { return $ck }
  }
  return none
}
proc get_clocks {args} { return [clk_of [lindex [lindex $args end] 0]] }
proc get_pins {args} {
  set i [lsearch -exact $args -of_objects]
  if {$i >= 0} { return [list "[lindex [lindex $args [expr {$i + 1}]] 0]/C"] }
  set f [lindex $args end]
  if {[string match *go_r_reg* $f]} { return {u_bd/jcc_i/eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C} }
  if {[string match *s_start_reg* $f]} { return {u_bd/jcc_i/eng/inst/eng/g_tiled.dut/g_split.u/fast/dist/s_start_reg/C} }
  if {[string match *br1_reg* $f]} { return [list "$::BS/br1_reg/C"] }
  return {}
}
proc get_cells {args} {
  set f [lindex $args end]
  if {[string match *clk_wiz_a* $f]} { return $::MMCM }
  if {[string match *lbase* $f]} { return [list "$::BS/u_state/gsplit1.lbase_e_reg\[0\]" "$::BS/j_layer_reg\[5\]_psdsp_1" "$::BS/j_layer_reg\[3\]"] }
  if {$f eq $::BS} { return [list $::BS] }
  return {}
}
proc get_property {p o} {
  switch -- $p {
    PERIOD { return [dict get [list core 8.0 aclk_a $::PA bclk 5.0] $o] }
    NAME { return $o }
    SLACK { return [lindex [split $o :] 1] }
    REQUIREMENT { return [lindex [split $o :] 2] }
    ENDPOINT_PIN { return "$::BS/u_state/gsplit1.u_edma/base_q_reg/DSP_OUTPUT_INST/ALU_OUT\[0\]" }
    default { return x }
  }
}
proc set_clock_uncertainty {args} { set ::UNC_SET 1 }
proc set_max_delay {args} { lappend ::MD $args }
proc get_timing_paths {args} {
  set f [lindex $args [expr {[lsearch -exact $args -from] + 1}]]
  set t [lindex $args [expr {[lsearch -exact $args -to] + 1}]]
  if {$f eq "aclk_a" && $t eq "aclk_a"} { return [list "P:[expr {$::UNC_SET ? $::W1 : $::W0}]:2.5"] }
  set req 2.5
  foreach m $::MD { if {[lindex $m end] == 5.0 && [lindex $m end-1] eq "aclk_a"} { set req 5.0 } }
  return [list "P:0.4:$req"]
}
proc get_path_groups {args} { return [list [lindex $args end]] }
proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 0 }
'''


def _resume_run(tmp_path, w1="0.136", levers="1", mmcm="yes", pa="2.5", text=None):
    then, els, post = _parts(tmp_path, text)
    t = text if text is not None else _build()
    procs = t[t.index("proc jcc_aclk_a_check {ca} {"):t.index("# BSCAN census")]
    dcp = tmp_path / "jc_card_routed.dcp"
    dcp.write_text("not a real checkpoint")
    stamp = tmp_path / "jc_card_bd.tcl"
    stamp.write_text("#     env  JC_B_LEVERS     = %s\n" % levers)
    script = (_post_prelude(tmp_path) + "source {%s}\n" % A450_CDC +
              "set repo {%s}\nset resume {%s}\nset bdstamp {%s}\nset clk_mhz 125\n" % (REPO, dcp, stamp) +
              'set CORE_LOADER "*u_jc_core/"\nset ::BS u_bd/jcc_i/card/inst/u/gb_split.u_bsplit\n' +
              "set ::MMCM {%s}\n" % ("u_bd/jcc_i/clk_wiz_a/inst/mmcme4_adv_inst" if mmcm == "yes" else "") +
              _RESUME_STUB + "set ::W1 %s\nset ::PA %s\n" % (w1, pa) + procs + "\n" + els +
              '\nforeach v {::jcc_b_levers ::a450_split ::a450_cc ::a450_ca ::a450_tc ::a450_bd ::jcc_bs ::jcc_cb ::jcc_wclk aclk_clk} {'
              ' if {[info exists $v]} { puts "VAR $v [set $v]" } else { puts "VAR $v UNSET" } }\nputs "MD $::MD"\n')
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


def test_24c_resume_branch_sets_every_global_and_applies_the_lbase_bound(tmp_path):
    out = _resume_run(tmp_path)
    assert "JCCARD_FAIL" not in out, out
    assert re.search(r"^JCCARD_RESUMED_FROM \S+jc_card_routed\.dcp [0-9a-f]{64}$", out, re.M), out
    assert re.search(r"^JCCARD_RESUME_REAL_PERIODS aclk_a slack 0.136 as checkpointed, 0.136 with setup uncertainty 0$", out, re.M), out
    assert re.search(r"^B225CDC bound lbase 2 cells .* REQ 5.0 ", out, re.M), out          # j_layer_reg[3] (core) left out
    assert re.search(r"^JCCARD_WNS_CLK_GROUPS 3 clk_core core aclk_a aclk_a bclk bclk$", out, re.M), out
    assert "JCCARD_RESUME_SETUP_DONE" in out
    vs = dict(re.findall(r"^VAR (\S+) (.*)$", out, re.M))
    assert vs["::a450_bd"] == "u_bd/jcc_i" and vs["::a450_tc"] == "u_bd/jcc_i/eng/inst/eng/g_tiled.dut/g_split.u", vs
    assert vs["::jcc_bs"].endswith("gb_split.u_bsplit") and vs["::jcc_cb"] == "bclk" and vs["::jcc_b_levers"] == "1", vs
    assert "UNSET" not in vs.values(), vs


def test_24c_resume_refuses_an_over_constrained_checkpoint_and_a_levers_stamp_without_split(tmp_path):
    out = _resume_run(tmp_path, w1="0.486")
    assert re.search(r"^JCCARD_FAIL resume: the checkpoint is not at the real aclk_a period \(slack 0.136 -> 0.486\)$", out, re.M), out
    out = _resume_run(tmp_path, mmcm="no")
    assert re.search(r"^JCCARD_FAIL resume: JC_B_LEVERS=1 needs the a450 split", out, re.M), out
    # levers off: no B setup, no lbase bound, two clocks
    out = _resume_run(tmp_path, levers="(unset)", pa="2.222")
    assert "JCCARD_FAIL" not in out and "B225CDC bound lbase" not in out, out
    assert re.search(r"^JCCARD_WNS_CLK_GROUPS 2 ", out, re.M), out


def test_24c_teeth_resume_without_the_lbase_bound_is_caught(tmp_path):
    # mutant: the resume branch does not apply the bound -> no B225CDC lbase line
    t = _build()
    old = "    b225_cdc_lbase $::jcc_bs $::jcc_cb $::a450_ca\n"
    assert t.count(old) == 1
    out = _resume_run(tmp_path, text=t.replace(old, ""))
    assert "JCCARD_RESUME_SETUP_DONE" in out and "B225CDC bound lbase" not in out, out   # the run test's assertion fails
    assert "B225CDC bound lbase" in _resume_run(tmp_path)                                 # control                        # what the run test above would miss


# ---- Task 24c follow-up: every variable the post-route section reads, set in BOTH modes ---
_ID = r"(?:::)?([A-Za-z_][A-Za-z0-9_]*)"


def _code_only(t):
    t = "\n".join(l for l in t.splitlines() if not l.lstrip().startswith("#"))
    return t.replace("\\\n", " ")                         # line continuations joined


_WORD = r"(\[[^\]\n]*\]|\{[^}\n]*\}|\$\S+|\S+)"


def _word_end(t, i):
    """The end of the Tcl word starting at t[i], brackets and braces balanced."""
    if t[i] in "[{":
        op, cl = t[i], "]" if t[i] == "[" else "}"
        d = 0
        for k in range(i, len(t)):
            if t[k] == "\\":
                continue
            if t[k] == op:
                d += 1
            elif t[k] == cl:
                d -= 1
                if d == 0:
                    return k + 1
        return len(t)
    m = re.match(r"\S+", t[i:])
    return i + m.end()


def _assign_events(t):
    """(position, name) for every assignment in the (comment-free) text: set/incr/append/
    lappend, lassign targets, foreach variables (each var-list pair), catch result vars,
    regexp match vars (after ->), upvar locals.  `name` and `::name` are one global."""
    ev = []
    for m in re.finditer(r"\b(?:set|incr|append|lappend)\s+" + _ID, t):
        ev.append((m.start(), m.group(1)))
    for m in re.finditer(r"\blassign\s+", t):
        k = _word_end(t, m.end())
        tail = re.match(r"((?:[ \t]+(?:::)?[A-Za-z_][A-Za-z0-9_]*)+)", t[k:])
        if tail:
            ev += [(m.start(), n) for n in re.findall(_ID, tail.group(1))]
    # foreach <vars> <list> [<vars2> <list2>]: the variables only, nothing consumed past them
    for m in re.finditer(r"\bforeach\s+(\{[^}\n]*\}|(?:::)?[A-Za-z_][A-Za-z0-9_]*)\s+", t):
        ev += [(m.start(), n) for n in re.findall(_ID, m.group(1))]
        k = _word_end(t, m.end())
        m2 = re.match(r"[ \t]+((?:::)?[A-Za-z_][A-Za-z0-9_]*)[ \t]+[\[{$]", t[k:])
        if m2:
            ev.append((m.start(), m2.group(1).lstrip(":")))
    for m in re.finditer(r"\bcatch\s+\{.*?\}\s+" + _ID + r"\]", t, re.S):
        ev.append((m.end(), m.group(1)))
    for m in re.finditer(r"->\s+([A-Za-z_:][A-Za-z0-9_: ]*)\]", t):
        ev += [(m.start(), n) for n in re.findall(_ID, m.group(1))]
    for m in re.finditer(r"\bupvar\s+(?:#?\d+\s+)?\S+\s+" + _ID, t):
        ev.append((m.start(), m.group(1)))
    return ev


def _assigned(t):
    return {n for _, n in _assign_events(_code_only(t))}


def _reads_before_set(t):
    """Names the text reads ($name, ${name}, $::name, info exists name) before any assignment
    of its own, in text order."""
    t = _code_only(t)
    ev = [(p, 1, n) for p, n in _assign_events(t)]
    ev += [(m.start(), 0, m.group(1)) for m in re.finditer(r"\$\{?" + _ID, t)]
    ev += [(m.start(), 0, m.group(1)) for m in re.finditer(r"\binfo\s+exists\s+" + _ID, t)]
    seen, need = set(), set()
    for pos, k, n in sorted(ev):
        if k:
            seen.add(n)
        elif n not in seen:
            need.add(n)
    return need


def _post_needs(text=None, tmp_path=None):
    t = text if text is not None else _build()
    head = t[:t.index("# ==== THE FULL FLOW")]
    i = t.index('if {$resume eq ""} {')
    j = t.index("# ==== POST-ROUTE")
    k = t.index("} else {\n# ==== RESUME")
    full, res, post = t[i:k], t[k:j], t[j:]
    # the procs defined in the head run with their own locals; only top-level text counts there
    head_top = re.sub(r"(?ms)^proc \S+ \{[^\n]*\} \{\n.*?^\}\n", "", head)
    pre = _assigned(head_top)
    # globals a head proc sets for its caller (set ::name) count too
    pre |= set(re.findall(r"\bset ::([A-Za-z_][A-Za-z0-9_]*)", head))
    need = _reads_before_set(post)
    miss_full = sorted(n for n in need if n not in pre and n not in _assigned(full))
    miss_res = sorted(n for n in need if n not in pre and n not in _assigned(res))
    return need, miss_full, miss_res


def test_24cf_every_post_route_read_is_set_in_both_modes():
    need, miss_full, miss_res = _post_needs()
    assert {"bd", "allow_neg", "aclk_clk", "CORE_TOK", "CORE_LOADER", "CORE_CTL", "a450_split", "jcc_bs",
            "jcc_wclk", "a450_cc"} <= need, sorted(need)
    assert miss_full == [], miss_full
    assert miss_res == [], miss_res


def test_24cf_teeth_the_analyzer_fails_on_the_63808760_tree():
    """The tree the coordinator's resume ran (commit 63808760) had CORE_TOK set only inside
    the full flow; the analyzer must name it."""
    r = subprocess.run(["git", "-C", REPO, "show", "63808760:hw/jc/card/build_card.tcl"], capture_output=True, text=True)
    if r.returncode != 0:
        pytest.skip("commit 63808760 not in this repository")
    need, miss_full, miss_res = _post_needs(r.stdout)
    assert miss_full == [] and "CORE_TOK" in miss_res, (miss_full, miss_res)


# ---- Task 24c follow-up: the resume, prologue and post-route section, executed end to end
#      under tclsh with a stub Vivado, to JCCARD_DONE -------------------------------------
_DRY_STUB = r'''
set ::RES {}
set ::MD {}
set ::UNC 0
rename source ::real_source
proc source {f} {
  set b [file tail $f]
  if {$b in {jc_loader_timing.tcl jc_ctl_timing.tcl jc_link_timing.tcl}} { return }
  if {![dict exists $::SRCMAP $b]} { error "dry stub: unexpected source $f" }
  uplevel #0 [list ::real_source [dict get $::SRCMAP $b]]
  if {$b eq "jccard_post.tcl"} {
    proc ::jccard_bus_skew_parse {t} { return {4 4 0 0.100 0} }
    proc ::jccard_census_eval {b c} { return {1 stub_census} }
  }
  if {$b eq "a450_cdc.tcl"} {
    proc ::a450_start_readback {tc} { if {$tc eq ""} { error "a450_start_readback: empty tcore" }; return [list "" "" 2.5 0 {}] }
  }
}
proc open_checkpoint {f} { puts "STUB open_checkpoint $f" }
proc jcl_pins {p} { return [list "u_bd/jcc_i/loader/inst/u_jc_core/sync/pub_reg/C"] }
proc jlk_clocks {pre} { if {$pre eq ""} { error "jlk_clocks: empty prefix" }; return {user init} }
proc jlk_exc_audit {a u i} { foreach x [list $a $u $i] { if {$x eq ""} { error "jlk_exc_audit: empty clock" } }; return 0 }
proc clk_of {p} {
  foreach {pat ck} {*pub_reg* core *go_r_reg* core *s_start_reg* aclk_a *br1_reg* bclk *j_layer_reg\[3\]* core *lbase* bclk *psdsp* bclk *u_bsplit/* bclk} {
    if {[string match $pat $p]} { return $ck }
  }
  return none
}
proc argval {args k} { set i [lsearch -exact $args $k]; return [expr {$i >= 0 ? [lindex $args [expr {$i + 1}]] : ""}] }
proc get_clocks {args} {
  set o [argval $args -of_objects]
  if {$o ne ""} { return [clk_of [lindex $o 0]] }
  return [lindex $args end]
}
proc get_nets {args} { return [list "net:[lindex [argval $args -of_objects] 0]"] }
proc get_pins {args} {
  set o [argval $args -of_objects]
  if {[lsearch -exact $args -leaf] >= 0} { return {} }
  if {$o ne ""} { return [list "[lindex $o 0]/C"] }
  set f [argval $args -filter]
  set pat [expr {$f ne "" ? [regsub {^NAME =~ } $f {}] : [lindex $args end]}]
  set out {}
  foreach p $::PINS { if {[string match $pat $p]} { lappend out $p } }
  return $out
}
proc get_cells {args} {
  set f [argval $args -filter]
  if {[lsearch -exact $args -hierarchical] >= 0} {
    if {[string match *clk_wiz_a* $f]} { return {u_bd/jcc_i/clk_wiz_a/inst/mmcme4_adv_inst} }
    if {[string match *lbase* $f]} { return $::LB }
    return {}
  }
  set pat [lindex $args end]; set out {}
  foreach c $::CELLS { if {[string match $pat $c]} { lappend out $c } }
  return $out
}
proc get_property {p o} {
  switch -- $p {
    PERIOD { return [dict get {core 8.0 aclk_a 2.5 bclk 5.0 user 6.4 init 10.0} $o] }
    NAME { return $o }
    SLACK - REQUIREMENT - DATAPATH_DELAY - STARTPOINT_PIN - ENDPOINT_PIN {
      set i [lsearch -exact {SLACK REQUIREMENT DATAPATH_DELAY STARTPOINT_PIN ENDPOINT_PIN} $p]
      return [lindex [split $o :] [expr {$i + 1}]]
    }
    default { return x }
  }
}
proc set_clock_uncertainty {args} { set ::UNC 1 }
proc set_max_delay {args} { lappend ::MD $args }
proc get_path_groups {args} { return [list [lindex $args end]] }
proc get_timing_paths {args} {
  set f [argval $args -from]; set t [argval $args -to]; set g [argval $args -group]
  if {$f eq "aclk_a" && $t eq "aclk_a"} { return [list "P:0.136:2.5:1.0:s:e"] }
  if {$g ne ""} { return [list "P:0.050:x:1.0:s:e"] }
  if {[lsearch -exact $args -hold] >= 0} { return [list "P:0.010:x:1.0:s:e"] }
  if {$t eq "aclk_a"} {
    set req 2.5
    foreach m $::MD { if {[lindex $m end] == 5.0 && [lindex $m end-1] eq "aclk_a"} { set req 5.0 } }
    return [list "P:3.2:$req:1.0:s:$::BS/u_state/gsplit1.u_edma/base_q_reg/DSP_OUTPUT_INST/ALU_OUT\[0\]"]
  }
  if {$f ne "" || $t ne ""} { return [list "P:4.7:5.0:0.3:s:e"] }
  return [list "P:0.000:x:1.0:s:e"]
}
proc get_debug_cores {args} { return {} }
proc list_property {args} { return {} }
proc _w {args} { set f [argval $args -file]; if {$f ne ""} { set h [open $f w]; close $h } }
foreach c {report_utilization report_timing_summary report_clock_interaction report_clocks report_exceptions
           report_methodology report_drc report_pulse_width check_timing} { proc $c {args} { _w {*}$args } }
proc report_route_status {args} {
  if {[lsearch -exact $args -return_string] >= 0} { return "routing errors . . . . . . . . . . . : 0" }
  _w {*}$args
}
proc report_bus_skew {args} { if {[lsearch -exact $args -return_string] >= 0} { return "" }; _w {*}$args }
proc report_cdc {args} {
  set f [argval $args -file]
  set h [open $f w]
  if {[lsearch -exact $args -details] >= 0} { puts -nonewline $h $::CDCTXT }
  close $h
}
proc write_bitstream {args} { set h [open [lindex $args end] w]; puts $h bit; close $h }
proc write_debug_probes {args} { set h [open [lindex $args end] w]; puts $h ltx; close $h }
proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 1 }
'''


def _dry_resume(tmp_path, text=None):
    bc = tmp_path / "build_card_under_test.tcl"
    bc.write_text(text if text is not None else _build())
    srcmap = {
        "jccard_post.tcl": os.path.join(HERE, "jccard_post.tcl"),
        "jccard_bplace.tcl": os.path.join(HERE, "jccard_bplace.tcl"),
        "jccard_sysmon.tcl": os.path.join(HERE, "jccard_sysmon.tcl"),   # 2026-12-03, JC_SYSMON
        "jccard_idlepwr.tcl": os.path.join(HERE, "jccard_idlepwr.tcl"),  # 2026-12-03, JC_IDLE_PWR
        "a450_cdc.tcl": A450_CDC,
        "b225_cdc.tcl": B225_CDC,
    }
    proj = tmp_path / "proj"
    proj.mkdir()
    dcp = proj / "jc_card_routed.dcp"
    dcp.write_text("routed")
    stamp = tmp_path / "jc_card_bd.tcl"
    stamp.write_text("#     env  JC_B_LEVERS     = 1\n#     env  JC_B_NB_ENG     = (unset)\n")
    bs = BS_CARD
    cells = [bs, "%s/u_tgo/tog_reg" % bs, "%s/u_tdn/tog_reg" % bs] + \
            ["%s/%s_reg[0]" % (bs, n) for n in ("j_layer", "j_tk0", "j_qexp", "j_zexp", "j_alpe", "j_bete", "j_srst", "j_tadv", "byexp")]
    pins = ["u_bd/jcc_i/eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C",
            "u_bd/jcc_i/eng/inst/eng/g_tiled.dut/g_split.u/fast/dist/s_start_reg/C",
            "%s/br1_reg/C" % bs, "%s/u_tgo/s1_reg/D" % bs, "%s/u_tdn/s1_reg/D" % bs, "%s/bst_done_i" % bs]
    lb = ["%s/u_state/gsplit1.lbase_e_reg[0]" % bs, "%s/j_layer_reg[5]_psdsp_1" % bs, "%s/j_layer_reg[3]" % bs]
    cdc = _summ(_card_rows(_read(CDC_B400)))
    tcl = lambda xs: " ".join("{%s}" % x for x in xs)
    script = ("set ::SRCMAP [dict create %s]\n" % " ".join("%s {%s}" % kv for kv in srcmap.items()) +
              "set ::BS {%s}\nset ::CELLS {%s}\nset ::PINS {%s}\nset ::LB {%s}\n" % (bs, tcl(cells), tcl(pins), tcl(lb)) +
              "set ::CDCTXT %s\n" % _tcl_file(tmp_path, cdc) + _DRY_STUB +
              "set argv {%s xcvu35p-fsvh2104-2L-e -clk_mhz 125 -impl explore -nonce jccard_resume_dry -overconstrain 2.15 -bplace slr0 -resume_routed %s -bdstamp %s}\n"
              % (proj, dcp, stamp) + "set argc [llength $argv]\nset argv0 x\n::real_source {%s}\n" % bc)
    r = _tclsh(script, tmp_path)
    return r, proj


def test_24cf_resume_dry_execution_reaches_jccard_done(tmp_path):
    r, proj = _dry_resume(tmp_path)
    out = r.stdout + r.stderr
    assert r.returncode == 0 and re.search(r"^JCCARD_DONE$", r.stdout, re.M), out
    for pat in (r"^JCCARD_RESUMED_FROM ", r"^JCCARD_RESUME_SETUP_DONE$", r"^JCCARD_LINK_EXC_AUDIT bad=0$",
                r"^JCCARD_B_BCDC done_tsd ABSENT ", r"^JCCARD_B_BCDC lbase REQ 5.0 ", r"^JCCARD_B_CDC_UNEXPECTED 0$",
                r"^JCCARD_CDC_REPORT_CRITICAL summary=\d+ rows=\d+ unknown=0 ", r"^JCCARD_WNS_CLK clk_core ",
                r"^JCCARD_WNS_CLK aclk_a ", r"^JCCARD_WNS_CLK bclk ", r"^JCCARD_BIT \S+jc_card\.bit$",
                r"^JCCARD_BSCAN_OK pre_write_bitstream$"):
        assert re.search(pat, r.stdout, re.M), (pat, out)
    assert (proj / "jc_card.bit").exists() and (proj / "reports" / "cdc.rpt").exists()


def test_24cf_teeth_the_dry_execution_fails_on_the_63808760_tree(tmp_path):
    r = subprocess.run(["git", "-C", REPO, "show", "63808760:hw/jc/card/build_card.tcl"], capture_output=True, text=True)
    if r.returncode != 0:
        pytest.skip("commit 63808760 not in this repository")
    rr, proj = _dry_resume(tmp_path, r.stdout)
    assert rr.returncode != 0 and re.search(r'^JCCARD_FAIL link exception audit: can\'t read "CORE_TOK": no such variable$',
                                            rr.stdout, re.M), rr.stdout + rr.stderr


def test_24cf_teeth_core_tok_moved_into_the_full_flow(tmp_path):
    """The mutant the review asked for: CORE_TOK set inside the full flow (where it was at
    63808760), not deleted.  The static check names it for the resume only, and the dry
    execution of the resume dies on it."""
    t = _build()
    top = 'set CORE_TOK    "*/jcc_i/tok/inst/"\n'
    assert t.count(top) == 1
    anchor = "source $repo/hw/jc/link/jc_link_timing.tcl\nif {[catch {"
    assert t.count(anchor) == 1
    mut = t.replace(top, "").replace(anchor, "source $repo/hw/jc/link/jc_link_timing.tcl\n" + top + "if {[catch {")
    need, miss_full, miss_res = _post_needs(mut)
    assert miss_full == [] and miss_res == ["CORE_TOK"], (miss_full, miss_res)
    r, proj = _dry_resume(tmp_path, mut)
    assert r.returncode != 0 and 'can\'t read "CORE_TOK"' in r.stdout, r.stdout


# ---- 2026-12-05: the CATTRIP halt's report_cdc rows (jccard_ip5) -----------------------
CDC_IP5_CATTRIP = os.path.join(REPO, "hw", "jc", "card", "testdata", "cdc_ip5_cattrip.txt")
_CT_SRC_RE = r"^u_bd/jcc_i/hbm/inst/\S+/HBM_SNGLBLI_INTF_APB_INST/PCLK$"


def _cattrip_run(tmp_path, rows, dst):
    script = (_post_prelude(tmp_path) +
              "set rows [split [string trimright %s \\n] \\n]\n" % _tcl_file(tmp_path, rows) +
              "lassign [jccard_cattrip_cdc_split $rows {%s} [list %s]] ok un\n"
              % (_CT_SRC_RE, " ".join(_tcl_brace(d) for d in dst)) +
              'puts "CT [llength $ok] [llength $un]"\n'
              'foreach l $un { puts "UN $l" }\n')
    r = _tclsh(script, tmp_path)
    m = re.search(r"^CT (\d+) (\d+)$", r.stdout, re.M)
    assert m, r.stdout + r.stderr
    return int(m.group(1)), int(m.group(2)), r.stdout


def test_cattrip_cdc_split_allows_ip5_rows_and_refuses_near_misses(tmp_path):
    """The 6 Critical CATTRIP rows of jccard_ip5's real report_cdc are allowed when their
    destination is a halt_or endpoint; teeth: the same rows are unknown when the endpoint set
    lacks them, when the exception is not False Path, when the id is CDC-10, and when the
    source is not the HBM APB PCLK."""
    crit = [l for l in _read(CDC_IP5_CATTRIP).splitlines() if " Critical " in l]
    assert len(crit) == 6
    dst = [l.split()[-1] for l in crit]
    rows = "\n".join(crit) + "\n"
    assert _cattrip_run(tmp_path, rows, dst)[:2] == (6, 0)
    # teeth 1: destination not among the halt's endpoints
    assert _cattrip_run(tmp_path, rows, dst[1:])[:2] == (5, 1)
    # teeth 2: a timed (max delay) row is not the false-pathed halt
    md = crit[0].replace("  False Path  ", "  Max Delay Datapath Only  ")
    assert md != crit[0]
    assert _cattrip_run(tmp_path, md + "\n", dst)[:2] == (0, 1)
    # teeth 3: CDC-10 (logic before a synchroniser) is never the halt's kind
    c10 = crit[0].replace(" CDC-1   ", " CDC-10  ")
    assert c10 != crit[0]
    assert _cattrip_run(tmp_path, c10 + "\n", dst)[:2] == (0, 1)
    # teeth 4: a different source clock pin
    oth = crit[0].replace("HBM_SNGLBLI_INTF_APB_INST/PCLK", "HBM_SNGLBLI_INTF_AXI_INST/ACLK")
    assert oth != crit[0]
    assert _cattrip_run(tmp_path, oth + "\n", dst)[:2] == (0, 1)


def test_build_card_cattrip_rows_checked_before_unknown_refusal():
    """Static: build_card.tcl runs the CATTRIP check on crit_unknown before printing and
    refusing the unknown rows."""
    code = "\n".join(_code_lines(_build()))
    a = code.index("lassign [jccard_cattrip_cdc_check $crit_unknown] ct_ok ct_dst crit_unknown")
    b = code.index('foreach l $crit_unknown { puts "JCCARD_CDC_REPORT_UNKNOWN $l" }')
    c = code.index("set crit_bad [llength $crit_unknown]")
    assert a < b < c


_CT_STUBS = r"""
proc jcc_fail {msg} { puts "JCCARD_FAIL $msg" }
proc get_cells {args} { return [list u_bd/jcc_i/halt_or] }
proc get_pins {args} {
  if {[lsearch -exact $args -of_objects] >= 0} { return [list {u_bd/jcc_i/halt_or/Res[0]}] }
  return [list [lindex $args end]]
}
proc all_fanout {args} { return $::CT_FANOUT }
proc get_property {name obj} {
  if {$name eq "NAME"} { return $obj }
  if {$name eq "EXCEPTION"} { return $::CT_EXC }
}
proc get_timing_paths {args} { return $::CT_PATHS }
"""


def _cattrip_check_run(tmp_path, rows, fanout, exc="False Path", paths="p1"):
    seg = _seg(_build(), "lassign [jccard_cattrip_cdc_check", "foreach l $crit_unknown")
    script = (_post_prelude(tmp_path) + _CT_STUBS +
              "set ::CT_FANOUT [list %s]\nset ::CT_EXC {%s}\nset ::CT_PATHS {%s}\n"
              % (" ".join(_tcl_brace(d) for d in fanout), exc, paths) +
              "set crit_unknown [split [string trimright %s \\n] \\n]\n" % _tcl_file(tmp_path, rows) +
              seg + '\nputs "LEFT [llength $crit_unknown]"\n')
    r = _tclsh(script, tmp_path)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


def test_cattrip_cdc_check_executes_on_ip5_rows(tmp_path):
    """build_card.tcl's own lines, executed under stubbed Vivado queries on jccard_ip5's six
    real Critical rows plus one unrelated row: 6 allowed, the other left. Teeth: a path that
    is not False Path, or no path through halt_or, is a JCCARD_FAIL; rows with no APB PCLK
    source make no Vivado query at all (get_cells stub would be needed otherwise)."""
    crit = [l for l in _read(CDC_IP5_CATTRIP).splitlines() if " Critical " in l]
    dst = [l.split()[-1] for l in crit]
    other = ("  9  CDC-1   Critical  1-bit unknown CDC circuitry  0  False Path  "
             "u_bd/jcc_i/x/a_reg/C  u_bd/jcc_i/y/b_reg/D")
    rows = "\n".join(crit + [other]) + "\n"
    out = _cattrip_check_run(tmp_path, rows, dst)
    assert re.search(r"^JCCARD_CDC_CATTRIP_ALLOWED 6 endpoints=6$", out, re.M), out
    assert re.search(r"^LEFT 1$", out, re.M) and "JCCARD_FAIL" not in out, out
    out = _cattrip_check_run(tmp_path, rows, dst, exc="Max Delay Datapath Only")
    assert "JCCARD_FAIL cattrip cdc: path not false-pathed" in out, out
    out = _cattrip_check_run(tmp_path, rows, dst, paths="")
    assert "JCCARD_FAIL cattrip cdc: no setup path" in out, out
    script = (_post_prelude(tmp_path) +
              "lassign [jccard_cattrip_cdc_check [list {%s}]] a d u\n" % other.strip() +
              'puts "NOQ [llength $a] [llength $u]"\n')
    r = _tclsh(script, tmp_path)
    assert re.search(r"^NOQ 0 1$", r.stdout, re.M), r.stdout + r.stderr


# ---- 2026-12-05: the 27B package check names the TP package on a TP card (jccard_tp1a) ---
def _pkg_check_run(tmp_path, stamp_tp, files):
    seg = _seg(_build(), "set _pkt [open $here/jc_card_bd.tcl]", 'puts "JCCARD_27B package $pkgf"')
    (tmp_path / "jc_card_bd.tcl").write_text(
        "# GENSTAMP\n#     env  JC_TP_LEVERS    = %s\n" % ("1" if stamp_tp else "(unset)"))
    script = ('proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 1 }\n'
              "proc get_files {args} { set g [lindex $args end]; set r {}\n"
              "  foreach f [list %s] { if {[string match $g $f]} { lappend r $f } }; return $r }\n"
              % " ".join("{%s}" % f for f in files) +
              "set here {%s}\n" % tmp_path + seg + '\nputs "PKG_OK [file tail $pkgf]"\n')
    return _tclsh(script, tmp_path).stdout


def test_27b_package_check_follows_the_tp_stamp(tmp_path):
    base = "/s/hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd"
    tp = "/s/hw/fk33/gen/model_cfg_pkg_QWEN38_27B_TP2.vhd"
    assert "PKG_OK model_cfg_pkg_QWEN38_27B.vhd" in _pkg_check_run(tmp_path, False, [base])
    assert "PKG_OK model_cfg_pkg_QWEN38_27B_TP2.vhd" in _pkg_check_run(tmp_path, True, [tp])
    # teeth: the wrong package for the stamp, both packages, none
    assert "the BD stamp wants model_cfg_pkg_QWEN38_27B_TP2.vhd" in _pkg_check_run(tmp_path, True, [base])
    assert "the BD stamp wants model_cfg_pkg_QWEN38_27B.vhd" in _pkg_check_run(tmp_path, False, [tp])
    assert "got 2" in _pkg_check_run(tmp_path, True, [base, tp])
    assert "got 0" in _pkg_check_run(tmp_path, True, [])
