"""hw/jc/card/test_jccard_sysmon.py -- the SYSMONE4 census (hw/jc/card/jccard_sysmon.tcl) under
plain tclsh, and its place in build_card.tcl / run_card.sh (2026-12-03, JC_SYSMON).

    python3 -m pytest hw/jc/card/test_jccard_sysmon.py -q
"""
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
TCL = os.path.join(HERE, "jccard_sysmon.tcl")
P0 = "u_bd/jcc_i/tok/inst/g_sm.prim/u_sm0"
P1 = "u_bd/jcc_i/tok/inst/g_sm.prim/u_sm1"


def _eval(want, need_loc, *cells):
    args = ["tclsh", TCL, "eval", str(want), str(need_loc)]
    for n, l in cells:
        args += [n, l or "-"]
    r = subprocess.run(args, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    m = re.match(r"^RESULT (\d) (.*)$", r.stdout.strip())
    assert m, r.stdout
    return m.group(1) == "1", m.group(2)


def test_on_two_cells_at_their_sites():
    ok, s = _eval(1, 1, (P0, "SYSMONE4_X0Y0"), (P1, "SYSMONE4_X0Y1"))
    assert ok and s == "want=1 n=2 u_sm0=SYSMONE4_X0Y0 u_sm1=SYSMONE4_X0Y1"


def test_on_unplaced_is_accepted_only_before_placement():
    ok, s = _eval(1, 0, (P0, None), (P1, None))
    assert ok and "u_sm0=unplaced" in s
    ok, s = _eval(1, 1, (P0, None), (P1, "SYSMONE4_X0Y1"))
    assert not ok and "has no LOC" in s


def test_on_refusals():
    for cells, msg in (
            ([], "exactly 2"),
            ([(P0, "SYSMONE4_X0Y0")], "exactly 2"),
            ([(P0, "SYSMONE4_X0Y0"), (P1, "SYSMONE4_X0Y1"), ("x/u_sm2", "")], "exactly 2"),
            ([(P0, "SYSMONE4_X0Y1"), (P1, "SYSMONE4_X0Y0")], "not SYSMONE4_X0Y0"),   # swapped SLRs
            ([(P0, "SYSMONE4_X0Y0"), (P0 + "_b", "SYSMONE4_X0Y1")], "u_sm1"),
            ([("other/u_sm0", "SYSMONE4_X0Y0"), (P1, "SYSMONE4_X0Y1")], "u_sm0")):
        ok, s = _eval(1, 0, *cells)
        assert not ok and msg in s, (cells, s)


def test_off_needs_none():
    ok, s = _eval(0, 1)
    assert ok and s == "want=0 n=0"
    ok, s = _eval(0, 0, (P0, ""))
    assert not ok and "JC_SYSMON off but 1" in s


def test_stamp(tmp_path):
    f = tmp_path / "bd.tcl"
    for text, want in (("# GENSTAMP\n#     env  JC_SYSMON       = 1\n", "STAMP 1"),
                       ("# GENSTAMP\n#     env  JC_B_LEVERS     = (unset)\n", "STAMP 0"),
                       ("#     env  JC_SYSMON = 2\n", "ERROR")):
        f.write_text(text)
        r = subprocess.run(["tclsh", TCL, "stamp", str(f)], capture_output=True, text=True)
        assert r.stdout.startswith(want), (text, r.stdout)


def _text(name):
    return open(os.path.join(HERE, name)).read()


def test_build_card_runs_the_census_at_three_stages_with_the_stamp():
    t = _text("build_card.tcl")
    assert "source $here/jccard_sysmon.tcl" in t
    assert "if {[catch {jccard_sysmon_stamp $_bdlev} _smw]} { jcc_fail $_smw }" in t
    assert "regexp -line {^#\\s+env\\s+JC_SYSMON\\s*=\\s*(\\S+)} $_st -> _smv" in t   # the resume path
    calls = re.findall(r"^\s*jccard_sysmon_check (\w+) \$_smw ([01])$", t, re.M)
    assert calls == [("synth", "0"), ("post_opt_design", "0"), ("pre_write_bitstream", "1")], calls
    # each sits right after the BSCAN census of the same stage (or open_run, for synth)
    assert t.index("jccard_sysmon_check synth") > t.index("open_run synth_1 -name synth_1")
    assert t.index("jccard_sysmon_check post_opt_design") > t.index("jccard_bscan_check post_opt_design")
    assert t.index("jccard_sysmon_check pre_write_bitstream") > t.index("jccard_bscan_check pre_write_bitstream")
    assert t.index("jccard_sysmon_check pre_write_bitstream") < t.index('puts "JCCARD_DONE"')
    # the sources: the window at VHDL-2008, the primitive wrapper at plain VHDL
    assert "rtl/jc_sysmon_win.vhd" in t and "hw/jc/sysmon/rtl/jc_sysmon_prim.vhd" in t


def test_run_card_gates_on_the_anchored_census_line():
    t = _text("run_card.sh")
    assert "grep -qE \"^JCCARD_SYSMON_OK stage=pre_write_bitstream want=${SM_WANT} n=${SM_N}( |\\$)\" \"$BUILD_LOG\"" in t
    assert 'echo "jc_sysmon=${JC_SYSMON:-(unset)}"' in t


# ---- run_card.sh --dry-run: the knob's lines and refusals ----------------------------------
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
RUN_CARD = os.path.join(HERE, "run_card.sh")


def _dry(root, env):
    e = dict(os.environ)
    for k in ("JC_A_TILED", "JC_A_CLK_SPLIT", "JC_A_LEVERS", "JC_B_LEVERS", "JC_SWG_LEVERS",
              "JC_NORM_LEVERS", "JC_BW_LEVERS", "JC_CW_LEVERS", "JC_AH_LEVERS", "JC_BG_LEVERS",
              "JC_SYSMON"):
        e.pop(k, None)
    e.update(env)
    return subprocess.run(["bash", RUN_CARD, "--dry-run", "--allow-scratch-root", root],
                          cwd=REPO, capture_output=True, text=True, env=e)


def test_dry_run_plan_line_on_and_off(tmp_path):
    r = _dry(str(tmp_path / "on"), {"JC_SYSMON": "1"})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_SYSMON JC_SYSMON=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_SYSMON_PLAN bd=HAS_SYSMON:true,SM_CLK_MHZ:200 "
                     r"xdc=u_sm0:SYSMONE4_X0Y0,u_sm1:SYSMONE4_X0Y1 check=census\(SYSMONE4==2,refuse\) "
                     r"page=0x2F000$", r.stdout, re.M), r.stdout
    r = _dry(str(tmp_path / "off"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_SYSMON JC_SYSMON=\(unset\)$", r.stdout, re.M)
    assert "JCCARD_SYSMON_PLAN" not in r.stdout


def test_dry_run_refuses_a_bad_value(tmp_path):
    r = _dry(str(tmp_path / "bad"), {"JC_SYSMON": "2"})
    assert r.returncode != 0
    assert re.search(r"^JCCARD_FAIL JC_SYSMON=2 is 0 or 1", r.stdout, re.M), r.stdout
    assert "gen_fk33_card.py" not in r.stdout


def test_resume_refuses_the_knob_in_the_environment():
    t = open(RUN_CARD).read()
    assert re.search(r"for v in [^\n]*\bJC_SYSMON\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)
