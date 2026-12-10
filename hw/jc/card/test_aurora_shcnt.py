"""The Aurora patch levers JC_AUR_SHCNT and JC_AUR_CBPERIOD (2026-12-10,
docs/debugging/2026-12-10_tp-rx-reinit.md): hw/jc/link/aurora_shcnt.tcl's procs and build_card.tcl's
two blocks that use them, run under tclsh with stubbed Vivado commands against a scratch project
tree.  Host only, no Vivado.

The source texts here are synthetic files holding the ONE declaration line each generated file has
(example_design/gt/<core>_wrapper.v:362 and <core>_core.v:73 on jccard_x1), padded with other
lines; a patch must change exactly that literal and nothing else."""
import os
import re
import shutil
import subprocess

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
SHCNT = os.path.join(REPO, "hw", "jc", "link", "aurora_shcnt.tcl")
TCLSH = shutil.which("tclsh")
pytestmark = pytest.mark.skipif(not TCLSH, reason="tclsh not installed")

LINE = ("     localparam SH_CNT_MAX   = EXAMPLE_SIMULATION ? 16'd64 : (BACKWARD_COMP_MODE2) ? "
        "16'd64 : 16'd60000;")
WRAPPER = "\n".join(["// synthetic wrapper", "module x_WRAPPER;", LINE,
                     "     localparam SH_INVALID_CNT_MAX = 16'd16;", "endmodule", ""])
CBLINE = "     parameter   PERIODIC_CB_COUNT =   20'd163839,       // CB SEQ COUNT"
CORE = "\n".join(["// synthetic core", " module x_core #", " (", CBLINE,
                  "      parameter   SIMPLEX_TIMER_VALUE = 12,", " );", "endmodule", ""])
TEXT = {"shcnt": (WRAPPER, "16'd60000;", "16'd%d;"), "cbp": (CORE, "20'd163839,", "20'd%d,")}


def _tcl(script):
    # tclsh on stdin exits 0 on an uncaught error and goes on (test_gtg_eco_block.py): wrap the
    # script in catch and require the explicit OK marker
    body = "source %s\nif {[catch {%s} e]} { puts stderr $e } else { puts -nonewline stderr TCL_OK }\n" % (
        SHCNT, script)
    return subprocess.run(["tclsh"], input=body, capture_output=True, text=True)


def _tcl_str(s):
    return "{" + s.replace("\\", "\\\\").replace("{", "\\{").replace("}", "\\}") + "}"


def _patch(lv, text, v):
    return _tcl("puts -nonewline [jc_lever_patch_text %s %s %s]" % (lv, _tcl_str(text), v))


@pytest.mark.parametrize("lv,v", [("shcnt", 1024), ("cbp", 16383)])
def test_patch_changes_only_the_literal(lv, v):
    text, old, new = TEXT[lv]
    r = _patch(lv, text, v)
    assert r.stderr == "TCL_OK", r.stderr
    a, b = text.split("\n"), r.stdout.split("\n")
    diff = [(x, y) for x, y in zip(a, b) if x != y]
    assert len(a) == len(b) and len(diff) == 1, diff
    assert diff[0][1] == diff[0][0].replace(old, new % v)


@pytest.mark.parametrize("lv,v", [("shcnt", 64), ("shcnt", 1024), ("shcnt", 59999),
                                  ("cbp", 6080), ("cbp", 16383), ("cbp", 163838)])
def test_patch_accepts_the_range(lv, v):
    text, _, new = TEXT[lv]
    r = _patch(lv, text, v)
    assert r.stderr == "TCL_OK" and (new % v) in r.stdout, r.stderr


@pytest.mark.parametrize("lv,v", [("shcnt", "63"), ("shcnt", "60000"), ("shcnt", "65535"), ("shcnt", "0"),
                                  ("shcnt", "x"), ("shcnt", "1e3"), ("shcnt", "-5"), ("shcnt", "01024"),
                                  ("cbp", "6079"), ("cbp", "163839"), ("cbp", "1048576")])
def test_patch_refuses_values_outside_the_range(lv, v):
    r = _patch(lv, TEXT[lv][0], v)
    assert "TCL_OK" not in r.stderr and "AURORA_SHCNT_FAIL" in r.stderr, (v, r.stdout, r.stderr)


def test_patch_refuses_no_match_two_matches_and_an_already_patched_file():
    # teeth: a file whose line differs (another IP version), a doubled line, a second patch
    for lv, text, why in (("shcnt", WRAPPER.replace("SH_CNT_MAX", "SH_COUNT_MAX"), "0 shcnt lines"),
                          ("shcnt", WRAPPER + LINE + "\n", "2 shcnt lines"),
                          ("shcnt", WRAPPER.replace("16'd60000", "16'd1024"), "literal is 1024, not 60000"),
                          ("cbp", CORE.replace("PERIODIC_CB_COUNT", "PERIODIC_CB_CNT"), "0 cbp lines"),
                          ("cbp", CORE + CBLINE + "\n", "2 cbp lines"),
                          ("cbp", CORE.replace("20'd163839", "20'd16383"), "literal is 16383, not 163839"),
                          ("cbp", WRAPPER, "0 cbp lines")):
        v = 1024 if lv == "shcnt" else 16383
        r = _patch(lv, text, v)
        assert "TCL_OK" not in r.stderr and why in r.stderr, (lv, why, r.stderr)


# ---- build_card.tcl's blocks, under stubs -----------------------------------------------------
def _build_blocks():
    t = open(os.path.join(HERE, "build_card.tcl")).read()
    i = t.index("source $repo/hw/jc/link/aurora_shcnt.tcl")
    j = t.index('puts "JCCARD_AUR_CBPERIOD_STAMP', i)
    j = t.index("\n", j) + 1
    k = t.index("if {[dict size $_aurlev] > 0} {\n  # the Aurora patch levers: each IP run")
    e = t.index("\n}\n", t.index('puts "JCCARD_AUR_LEVER_OK', k)) + 3
    return t[i:j], t[k:e]


STUBS = r'''
proc jcc_fail {m} { puts "JCCARD_FAIL $m"; exit 1 }
proc current_project {} { return jc_card }
proc config_ip_cache {args} { puts "STUB config_ip_cache $args" }
proc get_property {p o} {
  if {$p eq "DIRECTORY" && $o eq "jc_card"} { return $::PROJ }
  if {$p eq "DIRECTORY"} { return [file join $::PROJ jc_card.runs $o] }
  error "get_property $p $o"
}
proc get_runs {args} {
  set n [lindex $args end]
  if {[file isdirectory [file join $::PROJ jc_card.runs $n]]} { return [list $n] }
  return {}
}
'''


def _ipdir(proj, k):
    return proj / "jc_card.gen" / "sources_1" / "bd" / "jcc" / "ip" / ("jcc_aurtp%d_0" % k)


def _wrapper(proj, k):
    return (_ipdir(proj, k) / ("jcc_aurtp%d_0" % k) / "example_design" / "gt"
            / ("jcc_aurtp%d_0_wrapper.v" % k))


def _core(proj, k):
    return _ipdir(proj, k) / ("jcc_aurtp%d_0_core.v" % k)


def _tree(tmp, n=8, text=WRAPPER, core=CORE):
    proj = tmp / "proj"
    for k in range(n):
        _wrapper(proj, k).parent.mkdir(parents=True)
        _wrapper(proj, k).write_text(text)
        _core(proj, k).write_text(core)
        (proj / "jc_card.runs" / ("jcc_aurtp%d_0_synth_1" % k)).mkdir(parents=True)
    return proj


def _vds(proj, k, wpath=None, cpath=None, age=0):
    f = proj / "jc_card.runs" / ("jcc_aurtp%d_0_synth_1" % k) / ("jcc_aurtp%d_0.vds" % k)
    f.write_text("INFO: [Synth 8-6157] synthesizing module 'jcc_aurtp%d_0_core' [%s:68]\n"
                 "INFO: [Synth 8-6157] synthesizing module 'jcc_aurtp%d_0_WRAPPER' [%s:64]\n"
                 % (k, cpath or _core(proj, k), k, wpath or _wrapper(proj, k)))
    if age:
        st = os.stat(f)
        os.utime(f, (st.st_atime - age, st.st_mtime - age))


def _stamp_file(tmp, stamps):
    here = tmp / "here"
    here.mkdir(exist_ok=True)
    lines = "".join("#     env  %-15s = %s\n" % (n, v) for n, v in stamps.items())
    (here / "jc_card_bd.tcl").write_text("# GENSTAMP\n" + lines)
    return here


def _run(tmp, proj, stamps, tplink=1, patch=True, verify=True):
    here = _stamp_file(tmp, stamps)
    pb, vb = _build_blocks()
    script = STUBS + "set ::PROJ %s\nset here %s\nset repo %s\nset ::tplink %d\n" % (proj, here, REPO, tplink)
    if patch:
        script += pb
    else:
        # the verify block alone: the patch block's state for the stamps, without touching files
        script += pb.split("set _shgen")[0].replace("source $repo/hw/jc/link/aurora_shcnt.tcl\n",
                                                     "source $repo/hw/jc/link/aurora_shcnt.tcl\n")
        script += "set _shgen [file join $::PROJ jc_card.gen]\n"
    if verify:
        script += "\n" + vb
    script += "\nputs BLOCKS_DONE\n"
    return subprocess.run(["tclsh"], input=script, capture_output=True, text=True)


def test_build_off_touches_nothing_and_keeps_the_cache(tmp_path):
    proj = _tree(tmp_path)
    before = {k: (_wrapper(proj, k).read_text(), _core(proj, k).read_text()) for k in range(8)}
    r = _run(tmp_path, proj, {})
    assert r.returncode == 0 and "BLOCKS_DONE" in r.stdout, r
    assert "JCCARD_AUR_SHCNT_STAMP off" in r.stdout and "JCCARD_AUR_CBPERIOD_STAMP off" in r.stdout
    assert "AURORA_SHCNT_PATCHED" not in r.stdout and "config_ip_cache" not in r.stdout
    assert all((_wrapper(proj, k).read_text(), _core(proj, k).read_text()) == before[k] for k in range(8))


@pytest.mark.parametrize("stamps,files", [
    ({"JC_AUR_SHCNT": "1024"}, ("wrapper",)),
    ({"JC_AUR_CBPERIOD": "16383"}, ("core",)),
    ({"JC_AUR_SHCNT": "1024", "JC_AUR_CBPERIOD": "16383"}, ("wrapper", "core"))])
def test_build_on_patches_disables_the_cache_and_verifies(tmp_path, stamps, files):
    proj = _tree(tmp_path)
    r = _run(tmp_path, proj, stamps, verify=False)
    assert "BLOCKS_DONE" in r.stdout and "JCCARD_FAIL" not in r.stdout, r
    assert "STUB config_ip_cache -disable_cache" in r.stdout and "JCCARD_AUR_IP_CACHE disabled" in r.stdout
    assert len(re.findall(r"^AURORA_SHCNT_PATCHED ", r.stdout, re.M)) == 8 * len(files), r.stdout
    for k in range(8):
        w, c = _wrapper(proj, k).read_text(), _core(proj, k).read_text()
        assert ("16'd1024;" in w) == ("wrapper" in files) and ("16'd60000;" in w) != ("wrapper" in files)
        assert ("20'd16383," in c) == ("core" in files) and ("20'd163839," in c) != ("core" in files)
        _vds(proj, k)
    r = _run(tmp_path, proj, stamps, patch=False)
    assert "BLOCKS_DONE" in r.stdout and "JCCARD_FAIL" not in r.stdout, r
    assert len(re.findall(r"^JCCARD_AUR_LEVER_OK ", r.stdout, re.M)) == len(files), r.stdout
    assert ("JCCARD_AUR_SHCNT_OK SH_CNT_MAX=1024 cores=8" in r.stdout) == ("wrapper" in files)


def _patched_tree(tmp_path):
    return _tree(tmp_path, text=WRAPPER.replace("16'd60000", "16'd1024"),
                 core=CORE.replace("20'd163839", "20'd16383"))


BOTH = {"JC_AUR_SHCNT": "1024", "JC_AUR_CBPERIOD": "16383"}


def test_verify_passes_on_a_good_tree(tmp_path):
    # the control for the refusals below: the same tree with nothing wrong passes
    proj = _patched_tree(tmp_path)
    for k in range(8):
        _vds(proj, k)
    r = _run(tmp_path, proj, BOTH, patch=False)
    assert "BLOCKS_DONE" in r.stdout and r.stdout.count("JCCARD_AUR_LEVER_OK") == 2, r


def test_verify_refuses_a_regenerated_file(tmp_path):
    proj = _patched_tree(tmp_path)
    _wrapper(proj, 5).write_text(WRAPPER)
    _core(proj, 2).write_text(CORE)
    for k in range(8):
        _vds(proj, k)
    r = _run(tmp_path, proj, BOTH, patch=False)
    assert "JCCARD_FAIL" in r.stdout and "core 5" in r.stdout and "holds 60000" in r.stdout, r
    r = _run(tmp_path, proj, {"JC_AUR_CBPERIOD": "16383"}, patch=False)
    assert "JCCARD_FAIL" in r.stdout and "cbp core 2" in r.stdout and "holds 163839" in r.stdout, r


def test_verify_refuses_a_run_that_synthesized_another_file(tmp_path):
    proj = _patched_tree(tmp_path)
    for k in range(8):
        _vds(proj, k, cpath=(tmp_path / "elsewhere.v") if k == 6 else None)
    r = _run(tmp_path, proj, BOTH, patch=False)
    assert "JCCARD_FAIL" in r.stdout and "core 6" in r.stdout and "does not synthesize jcc_aurtp6_0_core" in r.stdout, r


def test_verify_refuses_a_log_older_than_the_patch(tmp_path):
    # a cached or stale IP run: the .vds predates the patched file
    proj = _patched_tree(tmp_path)
    for k in range(8):
        _vds(proj, k, age=3600 if k == 3 else 0)
    r = _run(tmp_path, proj, BOTH, patch=False)
    assert "JCCARD_FAIL" in r.stdout and "core 3" in r.stdout and "older than the patch" in r.stdout, r


@pytest.mark.parametrize("stamps,tplink,why", [({"JC_AUR_SHCNT": "60000"}, 1, "outside 64..59999"),
                                               ({"JC_AUR_SHCNT": "abc"}, 1, "not an integer"),
                                               ({"JC_AUR_SHCNT": "1024"}, 0, "without JC_TP_LINK=1"),
                                               ({"JC_AUR_CBPERIOD": "163839"}, 1, "outside 6080..163838"),
                                               ({"JC_AUR_CBPERIOD": "16383"}, 0, "without JC_TP_LINK=1")])
def test_build_refuses_bad_stamps(tmp_path, stamps, tplink, why):
    proj = _tree(tmp_path)
    r = _run(tmp_path, proj, stamps, tplink=tplink)
    assert "JCCARD_FAIL" in r.stdout and why in r.stdout and "BLOCKS_DONE" not in r.stdout, r
    assert all("16'd60000;" in _wrapper(proj, k).read_text() and "20'd163839," in _core(proj, k).read_text()
               for k in range(8))


def test_build_refuses_a_missing_core(tmp_path):
    proj = _tree(tmp_path, n=7)
    r = _run(tmp_path, proj, {"JC_AUR_SHCNT": "1024"}, verify=False)
    assert "JCCARD_FAIL" in r.stdout and "core 7" in r.stdout, r
