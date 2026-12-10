"""hw/jc/card/test_jccard_levers.py -- Task 9 fix round 1, CRITICAL C1.

Runs hw/jc/card/jccard_levers.tcl's pure parsing proc (no Vivado, no project) under
plain `tclsh` against real excerpts of Vivado's own synthesis trace
(hw/jc/card/testdata/*.txt, copied verbatim from three real builds' bd_wrapper.vds),
proving the proc classifies both the OFF and the ON spelling Vivado actually uses
for a boolean generic ("0"/"false" and "1"/"true"), not just the word "false" the
original build_card.tcl compared against (which would have refused build20 itself).

    python3 -m pytest hw/jc/card/test_jccard_levers.py -q
"""
import os
import subprocess

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
TCL = os.path.join(HERE, "jccard_levers.tcl")
DATA = os.path.join(HERE, "testdata")


def _status(name, fixture):
    r = subprocess.run(["tclsh", TCL, name, os.path.join(DATA, fixture)],
                        capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    lines = r.stdout.splitlines()
    status = next(l.split(" ", 1)[1] for l in lines if l.startswith("STATUS "))
    detail = next(l.split(" ", 1)[1] for l in lines if l.startswith("DETAIL "))
    return status, detail


# ---- the OFF spelling: build20, every lever off, real excerpt ---------------------

@pytest.mark.parametrize("lever", ["NWIDE", "SWEEP_PIPE", "SCORE_EARLY"])
def test_build20_excerpt_is_off(lever):
    status, _ = _status(lever, "vds_build20_off.txt")
    assert status == "off"


# ---- the ON spelling: build21 (SWEEP_PIPE/SCORE_EARLY on, NWIDE untouched) and
#      build27b_1 (every lever on, including FAST_POP) -- both real excerpts --------

def test_build21_excerpt_nwide_is_off():
    status, _ = _status("NWIDE", "vds_build21_mixed.txt")
    assert status == "off"


@pytest.mark.parametrize("lever", ["SWEEP_PIPE", "SCORE_EARLY"])
def test_build21_excerpt_c_levers_are_on(lever):
    status, _ = _status(lever, "vds_build21_mixed.txt")
    assert status == "on"


@pytest.mark.parametrize("lever", ["NWIDE", "SWEEP_PIPE", "SCORE_EARLY", "FAST_POP"])
def test_build27b1_excerpt_everything_is_on(lever):
    status, _ = _status(lever, "vds_build27b1_on.txt")
    assert status == "on"


# ---- a missing bind line is refused exactly like a wrong value, never a pass ------

def test_missing_bind_line_is_missing_not_off():
    status, detail = _status("NWIDE", "vds_no_levers.txt")
    assert status == "missing"
    assert "no bind line found" in detail


# ---- the word spelling must still work (a non-bool-typed future lever) ------------

def test_word_false_is_off(tmp_path):
    f = tmp_path / "word.txt"
    f.write_text("\tParameter FOO bound to: false - type: bool \n")
    status, _ = _status("FOO", str(f))
    assert status == "off"


def test_word_true_is_on(tmp_path):
    f = tmp_path / "word.txt"
    f.write_text("\tParameter FOO bound to: true - type: bool \n")
    status, _ = _status("FOO", str(f))
    assert status == "on"


def test_unrecognised_value_is_mixed_not_silently_passed(tmp_path):
    f = tmp_path / "word.txt"
    f.write_text("\tParameter FOO bound to: regs - type: string \n")
    status, detail = _status("FOO", str(f))
    assert status == "mixed"
    assert "regs" in detail


def test_inconsistent_occurrences_are_mixed(tmp_path):
    f = tmp_path / "two.txt"
    f.write_text(
        "\tParameter FOO bound to: 0 - type: bool \n"
        "\tParameter FOO bound to: 1 - type: bool \n"
    )
    status, _ = _status("FOO", str(f))
    assert status == "mixed"


# ---- plan 2026-11-23-b-lanes-nwide Task 6: RECUR_LANES, an integer generic --------------
def _param(name, fixture, want):
    r = subprocess.run(["tclsh", TCL, name, os.path.join(DATA, fixture), str(want)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return next(l.split(" ", 1)[1] for l in r.stdout.splitlines() if l.startswith("STATUS "))


def test_ajob1d_recur_lanes_is_4_everywhere():
    assert _param("RECUR_LANES", "vds_jccard_ajob1d_b.txt", 4) == "ok"


def test_ajob1d_recur_lanes_is_not_16():
    # what JC_B_LEVERS=1 demands, against today's card: refused
    assert _param("RECUR_LANES", "vds_jccard_ajob1d_b.txt", 16) == "bad"


def test_recur_lanes_missing_is_bad():
    assert _param("RECUR_LANES", "vds_no_levers.txt", 4) == "bad"


def test_ajob1d_nwide_is_off():
    status, _ = _status("NWIDE", "vds_jccard_ajob1d_b.txt")
    assert status == "off"


# ---- plan 2026-11-23-b-lanes-nwide Task 21: NB_ENG and CLK_SPLIT --------------------------
def _bchk(tmp_path, levers, stamp, text):
    f = tmp_path / "b.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", TCL, "b_checks", str(levers), stamp, str(f)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    if r.stdout.startswith("ERROR"):
        return r.stdout.strip()
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    return out


def _vds(nb, cs):
    t = "".join("\tParameter NB_ENG bound to: %s - type: integer \n" % n for n in nb)
    t += "".join("\tParameter CLK_SPLIT bound to: %s - type: bool \n" % c for c in cs)
    # the card top's own generics must not be read as the inner ones
    t += "\tParameter B_NB_ENG bound to: 3 - type: integer \n\tParameter B_CLK_SPLIT bound to: 0 - type: bool \n"
    t += "\tParameter A_CLK_SPLIT bound to: 1 - type: bool \n"
    return t


def test_21_levers_nb_eng_1_and_clk_split_on_pass(tmp_path):
    c = _bchk(tmp_path, 1, "(unset)", _vds("111", "1"))
    assert c["NB_ENG"][:2] == ("1", True) and c["CLK_SPLIT"][:2] == ("on", True), c
    c = _bchk(tmp_path, 1, "1", _vds("111", "1"))
    assert c["NB_ENG"][1] and c["CLK_SPLIT"][1], c


def test_21_teeth_one_nb_eng_differs_among_the_rest_is_refused(tmp_path):
    # the brief's teeth: one `NB_ENG bound to: 1` among threes, against an expected 3
    assert _param("NB_ENG", _write(tmp_path, _vds("313", "1")), 3) == "bad"
    assert _param("NB_ENG", _write(tmp_path, _vds("333", "1")), 3) == "ok"
    # and the card's case: one 3 among ones, against the expected 1
    c = _bchk(tmp_path, 1, "(unset)", _vds("131", "1"))
    assert not c["NB_ENG"][1] and "{1 3 1}" in c["NB_ENG"][2], c


def test_21_levers_refuse_missing_or_off_clk_split_and_missing_nb_eng(tmp_path):
    c = _bchk(tmp_path, 1, "(unset)", _vds("111", ""))
    assert c["CLK_SPLIT"][:2] == ("missing", False), c
    c = _bchk(tmp_path, 1, "(unset)", _vds("111", "10"))
    assert c["CLK_SPLIT"][:2] == ("mixed", False), c
    c = _bchk(tmp_path, 1, "(unset)", _vds("", "1"))
    assert not c["NB_ENG"][1] and "no bind line" in c["NB_ENG"][2], c


def test_21_levers_off_allows_absent_but_not_wrong(tmp_path):
    c = _bchk(tmp_path, 0, "(unset)", _vds("", ""))
    assert c["NB_ENG"][1] and c["CLK_SPLIT"] == ("off", True, "no bind line (levers off: allowed)"), c
    c = _bchk(tmp_path, 0, "(unset)", _vds("11", "00"))
    assert c["NB_ENG"][1] and c["CLK_SPLIT"][:2] == ("off", True), c
    c = _bchk(tmp_path, 0, "(unset)", _vds("11", "1"))
    assert c["CLK_SPLIT"][:2] == ("on", False), c
    c = _bchk(tmp_path, 0, "(unset)", _vds("13", ""))
    assert not c["NB_ENG"][1], c
    # the real levers-off card excerpt (jccard_ajob1d): neither name bound there, allowed
    c = _bchk(tmp_path, 0, "(unset)", open(os.path.join(DATA, "vds_jccard_ajob1d_b.txt")).read())
    assert c["NB_ENG"][1] and c["CLK_SPLIT"][1], c


def test_21_stamped_nb_eng_3_on_a_levers_card_is_an_error(tmp_path):
    r = _bchk(tmp_path, 1, "3", _vds("333", "1"))
    assert isinstance(r, str) and r.startswith("ERROR JC_B_NB_ENG stamp '3' on a levers card"), r


def _write(tmp_path, text):
    f = tmp_path / "p.txt"
    f.write_text(text)
    return str(f)


# ---- spec 2026-12-01-jc-swiglu-wide-design section 2 item 2: the SwiGLU on the group ports ---
def _swg(tmp_path, levers, text):
    f = tmp_path / "s.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", TCL, "swg_checks", str(levers), str(f)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    return out


_REAL_OFF = os.path.join(DATA, "vds_jccard_blanes2_swg_off.txt")


def _swg_vds(wide=("1",), lanes=("8",), units=(("8", "1"),)):
    """A synthesis trace in the real one's shape (vds_jccard_blanes2_swg_off.txt): the top's
    bind lines under fk33_llama_top, one swiglu_mem block per (LANES, WIDE_IO), and a
    region_mem whose LANES 8 must not be read as swiglu_mem's."""
    t = "INFO: [Synth 8-638] synthesizing module 'fk33_llama_top' [x.vhd:1]\n"
    t += "\tParameter SWG_REAL bound to: 1 - type: bool \n"
    t += "".join("\tParameter SWG_WIDE bound to: %s - type: bool \n" % w for w in wide)
    t += "".join("\tParameter SWG_LANES bound to: %s - type: integer \n" % n for n in lanes)
    t += "INFO: [Synth 8-638] synthesizing module 'region_mem' [r.vhd:1]\n"
    t += "\tParameter LANES bound to: 8 - type: integer \n"
    for k, (ln, wio) in enumerate(units):
        name = "swiglu_mem" if k == 0 else "swiglu_mem__parameterized%d" % k
        t += "INFO: [Synth 8-638] synthesizing module '%s' [s.vhd:370]\n" % name
        t += "\tParameter N bound to: 17408 - type: integer \n"
        t += "\tParameter LANES bound to: %s - type: integer \n" % ln
        t += "\tParameter WIDE_IO bound to: %s - type: bool \n" % wio
        t += "INFO: [Synth 8-638] synthesizing module 'vec_mem' [v.vhd:29]\n"
        t += "\tParameter LANES bound to: 1 - type: integer \n"
        t += "INFO: [Synth 8-256] done synthesizing module 'vec_mem' (0#1) [v.vhd:29]\n"
        # the unit's own done line, as the real trace has it (jcc_card_0.vds line 164)
        t += "INFO: [Synth 8-256] done synthesizing module '%s' (0#1) [s.vhd:370]\n" % name
    return t


def test_swg_real_levers_off_trace_passes_off_and_is_refused_on(tmp_path):
    text = open(_REAL_OFF).read()
    c = _swg(tmp_path, 0, text)
    assert all(v[1] for v in c.values()), c
    assert c["swiglu_mem"][:2] == ("LANES:1,WIDE_IO:0", True), c
    c = _swg(tmp_path, 1, text)
    assert not c["SWG_WIDE"][1] and not c["SWG_LANES"][1] and not c["swiglu_mem"][1], c
    assert "LANES={1}" in c["swiglu_mem"][2], c


def test_swg_levers_on_trace_passes(tmp_path):
    c = _swg(tmp_path, 1, _swg_vds())
    assert c["SWG_WIDE"][:2] == ("on", True) and c["SWG_LANES"][:2] == ("8", True), c
    assert c["swiglu_mem"][:2] == ("LANES:8,WIDE_IO:1", True), c
    c = _swg(tmp_path, 1, _swg_vds(wide=("1", "true"), lanes=("8", "8"), units=(("8", "1"), ("8", "1"))))
    assert all(v[1] for v in c.values()), c


def test_swg_teeth_one_occurrence_at_one_lane_is_refused(tmp_path):
    # the brief's teeth: one SWG_LANES bound to 1 among eights
    c = _swg(tmp_path, 1, _swg_vds(lanes=("8", "1", "8")))
    assert not c["SWG_LANES"][1] and "{8 1 8}" in c["SWG_LANES"][2], c
    assert c["SWG_WIDE"][1] and c["swiglu_mem"][1], c
    # one swiglu_mem elaboration at one lane among eights
    c = _swg(tmp_path, 1, _swg_vds(units=(("8", "1"), ("1", "1"))))
    assert not c["swiglu_mem"][1] and "LANES={1}" in c["swiglu_mem"][2], c
    # one at the narrow face
    c = _swg(tmp_path, 1, _swg_vds(units=(("8", "0"),)))
    assert not c["swiglu_mem"][1] and "WIDE_IO={0}" in c["swiglu_mem"][2], c
    # one SWG_WIDE bound to 0 among ones
    c = _swg(tmp_path, 1, _swg_vds(wide=("1", "0")))
    assert c["SWG_WIDE"][:2] == ("mixed", False), c


def test_swg_levers_missing_lines_are_refused_on(tmp_path):
    c = _swg(tmp_path, 1, _swg_vds(wide=(), lanes=()))
    assert c["SWG_WIDE"][:2] == ("missing", False) and not c["SWG_LANES"][1], c
    c = _swg(tmp_path, 1, _swg_vds(units=()))
    assert c["swiglu_mem"][:2] == ("none", False), c
    # the region_mem / vec_mem LANES lines are not read as swiglu_mem's (attribution control:
    # with no swiglu_mem block those 8s and 1s must not satisfy or fail the unit check)
    assert "no swiglu_mem elaboration" in c["swiglu_mem"][2], c


def test_swg_levers_off_refuses_an_on_trace(tmp_path):
    c = _swg(tmp_path, 0, _swg_vds())
    assert not c["SWG_WIDE"][1] and not c["SWG_LANES"][1] and not c["swiglu_mem"][1], c
    c = _swg(tmp_path, 0, _swg_vds(wide=("0",), lanes=("1",), units=(("1", "0"),)))
    assert all(v[1] for v in c.values()), c


# ---- review 2026-12-01 (docs/superpowers/swgw-review.md): the `done synthesizing module` line ---
# The first version of jccard_module_params matched `synthesizing module '...'` unanchored, so
# Vivado's `done synthesizing module 'swiglu_mem'` opened a phantom elaboration with no bind
# lines and every real log was refused, lever on or off.  The fixture then lacked the done line
# (real line 164), so no test saw it.  It has it now; these pin the anchored form.
_ANCHORED = "if {[regexp {\\] synthesizing module '([^']+)'} $line -> m]} {"
_UNANCHORED = "if {[regexp {synthesizing module '([^']+)'} $line -> m]} {"


def _swg_with(tmp_path, tcl_text, levers, fixture_text):
    t = tmp_path / "lv.tcl"
    t.write_text(tcl_text)
    f = tmp_path / "s.txt"
    f.write_text(fixture_text)
    r = subprocess.run(["tclsh", str(t), "swg_checks", str(levers), str(f)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    return out


def test_swg_real_off_fixture_carries_the_units_done_line():
    text = open(_REAL_OFF).read()
    assert "INFO: [Synth 8-256] done synthesizing module 'swiglu_mem' (0#1)" in text


def test_swg_teeth_the_unanchored_regex_refuses_the_real_off_trace(tmp_path):
    src = open(TCL).read()
    assert src.count(_ANCHORED) == 1, "anchor moved: the mutant would test nothing"
    real = open(_REAL_OFF).read()
    mutant = src.replace(_ANCHORED, _UNANCHORED)
    c = _swg_with(tmp_path, mutant, 0, real)
    assert not c["swiglu_mem"][1] and "2 elaboration(s)" in c["swiglu_mem"][2], c
    # the control: the shipped (anchored) proc passes the same real trace
    c = _swg_with(tmp_path, src, 0, real)
    assert all(v[1] for v in c.values()), c
    assert "1 elaboration(s)" in c["swiglu_mem"][2], c


def _real_on(text):
    """The real off trace with the lever's bind lines: SWG_WIDE / SWG_LANES under
    fk33_llama_top (after SWG_REAL, where the wrapper's generics put them) and the unit at
    LANES 8 / WIDE_IO 1; every other line, the done lines included, verbatim."""
    real_swg = "\tParameter SWG_REAL bound to: 1 - type: bool \n"
    assert text.count(real_swg) == 1
    text = text.replace(real_swg, real_swg + "\tParameter SWG_WIDE bound to: 1 - type: bool \n"
                        "\tParameter SWG_LANES bound to: 8 - type: integer \n")
    unit = ("\tParameter LANES bound to: 1 - type: integer \n"
            "\tParameter WIDE_IO bound to: 0 - type: bool \n")
    assert text.count(unit) == 1
    return text.replace(unit, "\tParameter LANES bound to: 8 - type: integer \n"
                              "\tParameter WIDE_IO bound to: 1 - type: bool \n")


def test_swg_real_shaped_on_trace_with_done_lines_passes_on_and_is_refused_off(tmp_path):
    on = _real_on(open(_REAL_OFF).read())
    assert "done synthesizing module 'swiglu_mem'" in on
    c = _swg(tmp_path, 1, on)
    assert all(v[1] for v in c.values()), c
    assert c["swiglu_mem"][:2] == ("LANES:8,WIDE_IO:1", True) and "1 elaboration(s)" in c["swiglu_mem"][2], c
    c = _swg(tmp_path, 0, on)
    assert not c["SWG_WIDE"][1] and not c["SWG_LANES"][1] and not c["swiglu_mem"][1], c
    # and the unanchored mutant refuses the on trace too (the review's "every real log")
    c = _swg_with(tmp_path, open(TCL).read().replace(_ANCHORED, _UNANCHORED), 1, on)
    assert not c["swiglu_mem"][1], c


# ---- spec 2026-12-02-jc-norm-wide-design section 2 item 7: the norm on the group ports -----
def _norm(tmp_path, levers, text, tcl=None):
    f = tmp_path / "n.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", tcl or TCL, "norm_checks", str(levers), str(f)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    return out


_REAL_NORM_OFF = os.path.join(DATA, "vds_jccard_swgw1_norm_off.txt")


def _real_norm_on(text):
    """The real swgw1 trace with the norm lever's bind lines: NORM_WIDE / NORM_LANES under
    fk33_llama_top (after NORM_HBM, where gen_fk33_card.py puts them) and rmsnorm_bf_mem at
    LANES 8 with WIDE_IO 1.  attn_block's own NORM_LANES 1 and every done line verbatim."""
    hbm = "\tParameter NORM_HBM bound to: 1 - type: bool \n"
    assert text.count(hbm) == 1
    text = text.replace(hbm, hbm + "\tParameter NORM_WIDE bound to: 1 - type: bool \n"
                        "\tParameter NORM_LANES bound to: 8 - type: integer \n")
    unit = ("\tParameter N bound to: 5120 - type: integer \n"
            "\tParameter LANES bound to: 4 - type: integer \n"
            "\tParameter Q bound to: 12 - type: integer \n")
    assert text.count(unit) == 1
    return text.replace(unit, "\tParameter N bound to: 5120 - type: integer \n"
                              "\tParameter LANES bound to: 8 - type: integer \n"
                              "\tParameter Q bound to: 12 - type: integer \n"
                              "\tParameter WIDE_IO bound to: 1 - type: bool \n")


def test_norm_real_off_trace_passes_off_and_is_refused_on(tmp_path):
    text = open(_REAL_NORM_OFF).read()
    assert "done synthesizing module 'rmsnorm_bf_mem'" in text
    assert "\tParameter NORM_LANES bound to: 1" in text      # attn_block's, the trap
    c = _norm(tmp_path, 0, text)
    assert all(v[1] for v in c.values()), c
    assert c["rmsnorm_bf_mem"][:2] == ("LANES:4,WIDE_IO:0", True), c
    c = _norm(tmp_path, 1, text)
    assert not c["NORM_WIDE"][1] and not c["NORM_LANES"][1] and not c["rmsnorm_bf_mem"][1], c


def test_norm_real_shaped_on_trace_passes_on_and_is_refused_off(tmp_path):
    on = _real_norm_on(open(_REAL_NORM_OFF).read())
    c = _norm(tmp_path, 1, on)
    assert all(v[1] for v in c.values()), c
    assert c["rmsnorm_bf_mem"][:2] == ("LANES:8,WIDE_IO:1", True), c
    c = _norm(tmp_path, 0, on)
    assert not c["NORM_WIDE"][1] and not c["NORM_LANES"][1] and not c["rmsnorm_bf_mem"][1], c


def test_norm_teeth_a_global_norm_lanes_read_refuses_the_real_on_trace(tmp_path):
    # attribution control for the scoping: the SWG check's global form (every bind line of
    # the name, jccard_param_check) sees attn_block's NORM_LANES 1 and refuses a correct trace
    on = _real_norm_on(open(_REAL_NORM_OFF).read())
    f = tmp_path / "g.txt"
    f.write_text(on)
    r = subprocess.run(["tclsh", TCL, "NORM_LANES", str(f), "8"], capture_output=True, text=True)
    assert "STATUS" in r.stdout, r.stdout
    assert "STATUS ok" not in r.stdout, r.stdout


def test_norm_teeth_each_wrong_line_is_refused_on(tmp_path):
    on = _real_norm_on(open(_REAL_NORM_OFF).read())
    for old, new, key in (
            ("NORM_LANES bound to: 8", "NORM_LANES bound to: 4", "NORM_LANES"),
            ("NORM_WIDE bound to: 1", "NORM_WIDE bound to: 0", "NORM_WIDE"),
            ("\tParameter WIDE_IO bound to: 1 - type: bool \n", "", "rmsnorm_bf_mem"),
            ("\tParameter LANES bound to: 8 - type: integer \n\tParameter Q",
             "\tParameter LANES bound to: 4 - type: integer \n\tParameter Q", "rmsnorm_bf_mem")):
        assert on.count(old) == 1, old
        c = _norm(tmp_path, 1, on.replace(old, new))
        assert not c[key][1], (old, c)
        assert all(v[1] for k, v in c.items() if k != key), (old, c)


def test_norm_levers_missing_lines_are_refused_on(tmp_path):
    on = _real_norm_on(open(_REAL_NORM_OFF).read())
    c = _norm(tmp_path, 1, on.replace("\tParameter NORM_WIDE bound to: 1 - type: bool \n", "")
                             .replace("\tParameter NORM_LANES bound to: 8 - type: integer \n", ""))
    assert not c["NORM_WIDE"][1] and not c["NORM_LANES"][1], c
    no_unit = "\n".join(l for l in on.split("\n") if "rmsnorm_bf_mem" not in l)
    c = _norm(tmp_path, 1, no_unit)
    assert c["rmsnorm_bf_mem"][:2] == ("none", False), c


def test_norm_teeth_the_unanchored_regex_refuses_the_real_off_trace(tmp_path):
    # the 0c6646b6 trap, on this check: rmsnorm_bf_mem's `done synthesizing module` line
    src = open(TCL).read()
    assert src.count(_ANCHORED) == 1
    t = tmp_path / "lv.tcl"
    t.write_text(src.replace(_ANCHORED, _UNANCHORED))
    c = _norm(tmp_path, 0, open(_REAL_NORM_OFF).read(), tcl=str(t))
    assert not c["rmsnorm_bf_mem"][1] and "2 elaboration(s)" in c["rmsnorm_bf_mem"][2], c


# ---- plan 2026-12-02-jc-n1-levers Task 17: the N1 levers' build-log check ------------------
_REAL_N1_OFF = os.path.join(DATA, "vds_jccard_swgw1_n1_off.txt")
_N1_NAMES = ("fk33_llama_top.B_GRP_WIDE", "gdn_bsplit.GRP_WIDE", "fk33_llama_top.C_GRP_WIDE",
             "matvec_int4_desc_axi.SHAPE_FAST")


def _n1(tmp_path, bw, cw, ah, text):
    f = tmp_path / "n1.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", TCL, "n1_checks", str(bw), str(cw), str(ah), str(f)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == set(_N1_NAMES), out
    return out


def _real_n1(text, bw="1", cw="1", ah="1"):
    """The real swgw1 trace with the N1 bind lines as a tree with the generics prints them:
    under fk33_llama_top (after B_CLK_SPLIT's neighbours, B_SRC_REAL), gdn_bsplit (after
    B_NB_ENG, its last generic before GRP_WIDE) and matvec_int4_desc_axi (after A_X_WIDE)."""
    def put(t, mod, after, line):
        # the first `after` line under module `mod`'s own synthesizing line
        i = t.index("] synthesizing module '%s'" % mod)
        j = t.index(after, i)
        return t[:j + len(after)] + line + t[j + len(after):]
    top = "\tParameter B_SRC_REAL bound to: 1 - type: bool \n"
    i = text.index("synthesizing module 'fk33_llama_top'")
    head, tail = text[:i], text[i:]
    j = tail.index(top)
    tail = tail[:j + len(top)] + ("\tParameter B_GRP_WIDE bound to: %s - type: bool \n"
                                  "\tParameter C_GRP_WIDE bound to: %s - type: bool \n"
                                  % (bw, cw)) + tail[j + len(top):]
    text = head + tail
    text = put(text, "gdn_bsplit", "\tParameter B_NB_ENG bound to: 1 - type: integer \n",
               "\tParameter GRP_WIDE bound to: %s - type: bool \n" % bw)
    text = put(text, "matvec_int4_desc_axi", "\tParameter A_X_WIDE bound to: 1 - type: bool \n",
               "\tParameter SHAPE_FAST bound to: %s - type: bool \n" % ah)
    return text


def test_n1_real_off_trace_passes_off_and_is_refused_on(tmp_path):
    text = open(_REAL_N1_OFF).read()
    assert "done synthesizing module 'matvec_int4_desc_axi'" in text
    c = _n1(tmp_path, 0, 0, 0, text)
    assert all(v[1] for v in c.values()), c
    for k in range(3):                 # each lever alone refuses the real off trace
        lv = [0, 0, 0]; lv[k] = 1
        c = _n1(tmp_path, *lv, text)
        assert not all(v[1] for v in c.values()), (lv, c)


def test_n1_shaped_on_trace_passes_on_and_is_refused_off(tmp_path):
    on = _real_n1(open(_REAL_N1_OFF).read())
    c = _n1(tmp_path, 1, 1, 1, on)
    assert all(v[1] for v in c.values()), c
    c = _n1(tmp_path, 0, 0, 0, on)
    assert not any(v[1] for v in c.values()), c


def test_n1_shaped_tree_with_generics_at_zero_passes_off(tmp_path):
    # a tree that HAS the generics, built with the levers off, prints them as 0
    off = _real_n1(open(_REAL_N1_OFF).read(), "0", "0", "0")
    c = _n1(tmp_path, 0, 0, 0, off)
    assert all(v[1] for v in c.values()), c


def test_n1_each_lever_is_its_own_check(tmp_path):
    # bw on alone: only the two B checks flip; the top's B line must agree with gdn_bsplit's
    t = _real_n1(open(_REAL_N1_OFF).read(), "1", "0", "0")
    c = _n1(tmp_path, 1, 0, 0, t)
    assert all(v[1] for v in c.values()), c
    mixed = _real_n1(open(_REAL_N1_OFF).read(), "1", "0", "0").replace(
        "\tParameter GRP_WIDE bound to: 1 - type: bool \n",
        "\tParameter GRP_WIDE bound to: 0 - type: bool \n")
    c = _n1(tmp_path, 1, 0, 0, mixed)
    assert c["fk33_llama_top.B_GRP_WIDE"][1] and not c["gdn_bsplit.GRP_WIDE"][1], c


def test_n1_teeth_the_unanchored_module_regex_would_count_the_done_line(tmp_path):
    # attribution control: with the `] synthesizing module` anchor dropped, the done line
    # opens a second (empty) matvec elaboration and the lever-on check must refuse
    src = open(TCL).read()
    anchor = "{\\] synthesizing module '([^']+)'}"
    assert src.count(anchor) == 1
    mut = tmp_path / "mut.tcl"
    mut.write_text(src.replace(anchor, "{synthesizing module '([^']+)'}"))
    on = _real_n1(open(_REAL_N1_OFF).read())
    f = tmp_path / "on.txt"
    f.write_text(on)
    r = subprocess.run(["tclsh", str(mut), "n1_checks", "1", "1", "1", str(f)],
                       capture_output=True, text=True)
    lines = [l for l in r.stdout.splitlines() if "SHAPE_FAST" in l]
    assert lines and lines[0].split(" ")[3] == "0", r.stdout


# ---- plan 2026-12-02-jc-n2-b-movers Task 13: the N2 lever's build-log check ------------------
_REAL_N2_OFF = os.path.join(DATA, "vds_jccard_n1a_n2_off.txt")
_N2_NAMES = ("fk33_llama_top.B_BG_MOVE", "gdn_bsplit.BG_MOVE", "gdn_job_seq.BG")


def _n2(tmp_path, bg, text, tcl=None):
    f = tmp_path / "n2.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", tcl or TCL, "n2_checks", str(bg), str(f)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == set(_N2_NAMES), out
    return out


def _real_n2(text, bg="1"):
    """The real jccard_n1a trace with the N2 bind lines as a tree with the generics prints
    them: under fk33_llama_top (after C_GRP_WIDE), gdn_bsplit (after GA_W, its last generic)
    and gdn_job_seq (after LAYERS, its last)."""
    def put(t, mod, after, line):
        i = t.index("] synthesizing module '%s'" % mod)
        j = t.index(after, i)
        return t[:j + len(after)] + line + t[j + len(after):]
    text = put(text, "fk33_llama_top", "\tParameter C_GRP_WIDE bound to: 1 - type: bool \n",
               "\tParameter B_BG_MOVE bound to: %s - type: bool \n" % bg)
    text = put(text, "gdn_bsplit", "\tParameter GA_W bound to: 12 - type: integer \n",
               "\tParameter BG_MOVE bound to: %s - type: bool \n" % bg)
    text = put(text, "gdn_job_seq", "\tParameter LAYERS bound to: 48 - type: integer \n",
               "\tParameter BG bound to: %s - type: bool \n" % bg)
    return text


def test_n2_real_off_trace_passes_off_and_is_refused_on(tmp_path):
    text = open(_REAL_N2_OFF).read()
    assert "done synthesizing module 'gdn_job_seq'" in text
    c = _n2(tmp_path, 0, text)
    assert all(v[1] for v in c.values()), c
    c = _n2(tmp_path, 1, text)
    assert not any(v[1] for v in c.values()), c


def test_n2_shaped_on_trace_passes_on_and_is_refused_off(tmp_path):
    on = _real_n2(open(_REAL_N2_OFF).read())
    c = _n2(tmp_path, 1, on)
    assert all(v[1] for v in c.values()), c
    c = _n2(tmp_path, 0, on)
    assert not any(v[1] for v in c.values()), c


def test_n2_shaped_tree_with_generics_at_zero_passes_off(tmp_path):
    off = _real_n2(open(_REAL_N2_OFF).read(), "0")
    c = _n2(tmp_path, 0, off)
    assert all(v[1] for v in c.values()), c


def test_n2_each_module_is_its_own_check(tmp_path):
    # the top bound on but gdn_job_seq's BG off (a generic not threaded through): refused there
    mixed = _real_n2(open(_REAL_N2_OFF).read()).replace(
        "\tParameter BG bound to: 1 - type: bool \n", "\tParameter BG bound to: 0 - type: bool \n")
    c = _n2(tmp_path, 1, mixed)
    assert c["fk33_llama_top.B_BG_MOVE"][1] and c["gdn_bsplit.BG_MOVE"][1], c
    assert not c["gdn_job_seq.BG"][1], c


def test_n2_teeth_the_unanchored_module_regex_would_count_the_done_line(tmp_path):
    # attribution control: with the `] synthesizing module` anchor dropped, gdn_job_seq's done
    # line opens a second (empty) elaboration and the lever-on check must refuse it
    src = open(TCL).read()
    anchor = "{\\] synthesizing module '([^']+)'}"
    assert src.count(anchor) == 1
    mut = tmp_path / "mut.tcl"
    mut.write_text(src.replace(anchor, "{synthesizing module '([^']+)'}"))
    c = _n2(tmp_path, 1, _real_n2(open(_REAL_N2_OFF).read()), tcl=str(mut))
    assert not c["gdn_job_seq.BG"][1], c


# ---- 2026-12-03: JC_TOK_CONT (tc_checks) ------------------------------------------------------
_TC_NAMES = ("jc_tok_top.TOK_CONTINUE", "tok_loop_fsm.CONTINUE", "tok_loop_regs.CONTINUE")


def _tc_trace(v, fsm=True):
    """The tok cell's OOC .vds as Vivado prints a module's bind lines under its synthesizing line."""
    t = ("INFO: [Synth 8-638] synthesizing module 'jc_tok_top' [/x/jc_tok_top.vhd:99]\n"
         "\tParameter N_EMBD bound to: 5120 - type: integer \n"
         "\tParameter TOK_CONTINUE bound to: %s - type: bool \n"
         "INFO: [Synth 8-638] synthesizing module 'tok_loop_regs' [/x/tok_loop_regs.vhd:47]\n"
         "\tParameter OUT_DEPTH bound to: 1024 - type: integer \n"
         "\tParameter CONTINUE bound to: %s - type: bool \n"
         "INFO: [Synth 8-256] done synthesizing module 'tok_loop_regs'\n") % (v, v)
    if fsm:
        t += ("INFO: [Synth 8-638] synthesizing module 'tok_loop_fsm' [/x/tok_loop_fsm.vhd:62]\n"
              "\tParameter SEAM_TMO bound to: 65536 - type: integer \n"
              "\tParameter CONTINUE bound to: %s - type: bool \n"
              "INFO: [Synth 8-256] done synthesizing module 'tok_loop_fsm'\n") % v
    return t


def _tc(tmp_path, tc, text):
    f = tmp_path / "tc.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", TCL, "tc_checks", str(tc), str(f)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == set(_TC_NAMES), out
    return out


def test_tc_checks_pass_on_a_matching_trace(tmp_path):
    assert all(ok for _, ok, _ in _tc(tmp_path, 1, _tc_trace(1)).values())
    assert all(ok for _, ok, _ in _tc(tmp_path, 0, _tc_trace(0)).values())
    assert all(ok for _, ok, _ in _tc(tmp_path, 0, "no tok cell here\n").values())   # off: absent is off


def test_tc_checks_refuse_a_mismatch_and_a_missing_module(tmp_path):
    assert not any(ok for _, ok, _ in _tc(tmp_path, 1, _tc_trace(0)).values())
    assert not any(ok for _, ok, _ in _tc(tmp_path, 0, _tc_trace(1)).values())
    r = _tc(tmp_path, 1, _tc_trace(1, fsm=False))           # the lever on, the FSM never elaborated
    assert r["tok_loop_fsm.CONTINUE"][1] is False and r["tok_loop_regs.CONTINUE"][1] is True


# ---- plan 2026-12-03-jc-tp-phase1 Task 15: the TP phase 1 lever's build-log check -------------
_REAL_TP_OFF = os.path.join(DATA, "vds_jccard_n2a_tp_off.txt")
_TP_NAMES = ("fk33_llama_top.TP_RES3", "fk33_llama_top.TP_EMU", "seq_vec_res.RES3")


def _tp(tmp_path, tp, text, tcl=None):
    f = tmp_path / "tp.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", tcl or TCL, "tp_checks", str(tp), str(f)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == set(_TP_NAMES), out
    return out


def _real_tp(text, tp="1"):
    """The real jccard_n2a trace with the TP bind lines as a tree with the generics prints them:
    under fk33_llama_top (after B_BG_MOVE) and seq_vec_res (after STRICT, its last)."""
    def put(t, mod, after, line):
        i = t.index("] synthesizing module '%s'" % mod)
        j = t.index(after, i)
        return t[:j + len(after)] + line + t[j + len(after):]
    text = put(text, "fk33_llama_top", "\tParameter B_BG_MOVE bound to: 1 - type: bool \n",
               "\tParameter TP_RES3 bound to: %s - type: bool \n"
               "\tParameter TP_EMU bound to: %s - type: bool \n" % (tp, tp))
    text = put(text, "seq_vec_res", "\tParameter STRICT bound to: 1 - type: bool \n",
               "\tParameter RES3 bound to: %s - type: bool \n" % tp)
    return text


def test_tp_real_off_trace_passes_off_and_is_refused_on(tmp_path):
    text = open(_REAL_TP_OFF).read()
    assert "done synthesizing module 'seq_vec_res'" in text
    c = _tp(tmp_path, 0, text)
    assert all(v[1] for v in c.values()), c
    c = _tp(tmp_path, 1, text)
    assert not any(v[1] for v in c.values()), c


def test_tp_shaped_on_trace_passes_on_and_is_refused_off(tmp_path):
    on = _real_tp(open(_REAL_TP_OFF).read())
    c = _tp(tmp_path, 1, on)
    assert all(v[1] for v in c.values()), c
    c = _tp(tmp_path, 0, on)
    assert not any(v[1] for v in c.values()), c


def test_tp_shaped_tree_with_generics_at_zero_passes_off(tmp_path):
    c = _tp(tmp_path, 0, _real_tp(open(_REAL_TP_OFF).read(), "0"))
    assert all(v[1] for v in c.values()), c


def test_tp_each_module_is_its_own_check(tmp_path):
    # the top bound on but seq_vec_res's RES3 off (a generic not threaded through): refused there
    mixed = _real_tp(open(_REAL_TP_OFF).read()).replace(
        "\tParameter RES3 bound to: 1 - type: bool \n", "\tParameter RES3 bound to: 0 - type: bool \n")
    c = _tp(tmp_path, 1, mixed)
    assert c["fk33_llama_top.TP_RES3"][1] and c["fk33_llama_top.TP_EMU"][1], c
    assert not c["seq_vec_res.RES3"][1], c


def test_tp_teeth_the_unanchored_module_regex_would_count_the_done_line(tmp_path):
    # attribution control: with the `] synthesizing module` anchor dropped, seq_vec_res's done
    # line opens a second (empty) elaboration and the lever-on check must refuse it
    src = open(TCL).read()
    anchor = "{\\] synthesizing module '([^']+)'}"
    assert src.count(anchor) == 1
    mut = tmp_path / "mut.tcl"
    mut.write_text(src.replace(anchor, "{synthesizing module '([^']+)'}"))
    c = _tp(tmp_path, 1, _real_tp(open(_REAL_TP_OFF).read()), tcl=str(mut))
    assert not c["seq_vec_res.RES3"][1], c


# ---- plan 2026-12-05-jc-tp-phase3 Task 7: JCCARD_TP_LINK_OK's synthesis-log checks -------------
# Real traces: the phase 1 card's top (vds_jccard_n2a_tp_off.txt + _real_tp) and its token loop
# (vds_jccard_tp1b_tok.txt: jccard_tp1b's jcc_tok_0.vds, jc_tok_top and tok_loop with HAS_LINK 1,
# MEASURED 2026-12-05, paths shortened to SRC).  The phase 3 shape is built from them by the binds
# the phase 3 generators make: TP_LINK under fk33_llama_top (no TP_EMU), HAS_LINK 0 under tok_loop,
# and a tp_card_link elaboration in the shape Vivado prints a module's binds.
_REAL_TOK = os.path.join(DATA, "vds_jccard_tp1b_tok.txt")
_TPL_ON_NAMES = {"fk33_llama_top.TP_LINK", "fk33_llama_top.TP_EMU", "tok_loop.HAS_LINK",
                 "tp_card_link.NCORE", "tp_card_link.N_TX", "tp_card_link.N_RX",
                 "tp_card_link.CYC_PER_US"}
_TPL_OFF_NAMES = {"fk33_llama_top.TP_LINK", "tok_loop.HAS_LINK", "tp_card_link.count"}
_TCL_ELAB = ("INFO: [Synth 8-638] synthesizing module 'tp_card_link' [SRC/rtl/tp_card_link.vhd:80]\n"
             "\tParameter N_TX bound to: 4 - type: integer \n"
             "\tParameter N_RX bound to: 4 - type: integer \n"
             "\tParameter NCORE bound to: 8 - type: integer \n"
             "\tParameter TPNG bound to: 640 - type: integer \n"
             "\tParameter CYC_PER_US bound to: %d - type: integer \n"
             "INFO: [Synth 8-638] synthesizing module 'tp_link' [SRC/rtl/tp_link.vhd:60]\n"
             "\tParameter N_TX bound to: 4 - type: integer \n"
             "INFO: [Synth 8-256] done synthesizing module 'tp_card_link' (0#1) [SRC/rtl/tp_card_link.vhd:80]\n")


def _tpl(tmp_path, tpl, mhz, text, tcl=None):
    f = tmp_path / "tpl.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", tcl or TCL, "tp_link_checks", str(tpl), str(mhz), str(f)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == (_TPL_ON_NAMES if tpl else _TPL_OFF_NAMES), out
    return out


def _tp3_trace(mhz=200, link=True, tok_link="0", emu=None, tcl=True):
    top = _real_tp(open(_REAL_TP_OFF).read())
    top = top.replace("\tParameter TP_EMU bound to: 1 - type: bool \n",
                      "" if emu is None else "\tParameter TP_EMU bound to: %s - type: bool \n" % emu)
    if link:
        top = top.replace("\tParameter TP_RES3 bound to: 1 - type: bool \n",
                          "\tParameter TP_RES3 bound to: 1 - type: bool \n"
                          "\tParameter TP_LINK bound to: 1 - type: bool \n")
    tok = open(_REAL_TOK).read().replace("\tParameter HAS_LINK bound to: 1 - type: bool \n",
                                         "\tParameter HAS_LINK bound to: %s - type: bool \n" % tok_link)
    return top + tok + ((_TCL_ELAB % mhz) if tcl else "")


def test_tp_link_real_phase1_traces_pass_off_and_are_refused_on(tmp_path):
    text = _real_tp(open(_REAL_TP_OFF).read()) + open(_REAL_TOK).read()
    c = _tpl(tmp_path, 0, 125, text)
    assert all(v[1] for v in c.values()), c
    c = _tpl(tmp_path, 1, 200, text)
    assert not c["fk33_llama_top.TP_LINK"][1] and not c["tok_loop.HAS_LINK"][1], c
    assert not c["tp_card_link.NCORE"][1] and not c["fk33_llama_top.TP_EMU"][1], c


def test_tp_link_shaped_on_trace_passes_on_and_is_refused_off(tmp_path):
    on = _tp3_trace()
    c = _tpl(tmp_path, 1, 200, on)
    assert all(v[1] for v in c.values()), c
    c = _tpl(tmp_path, 0, 200, on)
    assert not any(v[1] for v in c.values()), c


def test_tp_link_each_bind_is_its_own_check(tmp_path):
    for kw, name in ((dict(tok_link="1"), "tok_loop.HAS_LINK"),
                     (dict(emu="1"), "fk33_llama_top.TP_EMU"),
                     (dict(link=False), "fk33_llama_top.TP_LINK")):
        c = _tpl(tmp_path, 1, 200, _tp3_trace(**kw))
        assert [n for n, v in c.items() if not v[1]] == [name], (kw, c)
    # clk_core: CYC_PER_US must be the card's clk_core MHz
    c = _tpl(tmp_path, 1, 125, _tp3_trace(mhz=200))
    assert [n for n, v in c.items() if not v[1]] == ["tp_card_link.CYC_PER_US"], c
    # no tp_card_link at all: every wrapper check refuses (an absence proves nothing)
    c = _tpl(tmp_path, 1, 200, _tp3_trace(tcl=False))
    assert sorted(n for n, v in c.items() if not v[1]) == sorted(
        n for n in _TPL_ON_NAMES if n.startswith("tp_card_link.")), c
    # TP_EMU bound to 0 is allowed (absent is the wrapper's form)
    assert all(v[1] for v in _tpl(tmp_path, 1, 200, _tp3_trace(emu="0")).values())


def test_tp_link_teeth_the_unanchored_module_regex_would_count_the_done_line(tmp_path):
    # attribution control: with the `] synthesizing module` anchor dropped, tp_card_link's done
    # line opens a second (empty) elaboration and the lever-on check must refuse it; and tok_loop's
    # done line one with HAS_LINK missing
    src = open(TCL).read()
    anchor = "{\\] synthesizing module '([^']+)'}"
    assert src.count(anchor) == 1
    mut = tmp_path / "mut.tcl"
    mut.write_text(src.replace(anchor, "{synthesizing module '([^']+)'}"))
    c = _tpl(tmp_path, 1, 200, _tp3_trace(), tcl=str(mut))
    assert not c["tp_card_link.NCORE"][1] and not c["tok_loop.HAS_LINK"][1], c
    # control: the real proc passes the same trace
    assert all(v[1] for v in _tpl(tmp_path, 1, 200, _tp3_trace()).values())


# ---- Task 7: the GT placement rule (jccard_gt_loc_verdict) ------------------------------------
def _gt(tpl, chs, cms, tcl=None):
    r = subprocess.run(["tclsh", tcl or TCL, "gt_loc", str(tpl), ",".join(chs), ",".join(cms)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    line = r.stdout.strip()
    assert line.startswith("VERDICT "), line
    return line.split()[1] == "1"


_TP_CH = ["GTYE4_CHANNEL_X0Y%d" % (2 * k) for k in range(8)]
_TP_CM = ["GTYE4_COMMON_X0Y%d" % q for q in range(4)]


def test_gt_loc_pp_card_one_channel_at_x0y0():
    assert _gt(0, ["GTYE4_CHANNEL_X0Y0"], ["GTYE4_COMMON_X0Y0"])
    assert not _gt(0, ["GTYE4_CHANNEL_X0Y2"], ["GTYE4_COMMON_X0Y0"])
    assert not _gt(0, _TP_CH, _TP_CM)


def test_gt_loc_tp_card_eight_measured_channels_and_four_commons():
    assert _gt(1, list(reversed(_TP_CH)), _TP_CM)               # order does not matter
    assert not _gt(1, ["GTYE4_CHANNEL_X0Y0"], ["GTYE4_COMMON_X0Y0"])
    assert not _gt(1, _TP_CH[:7] + ["GTYE4_CHANNEL_X0Y15"], _TP_CM)   # one channel off the set
    assert not _gt(1, _TP_CH[:7] + ["GTYE4_CHANNEL_X0Y1"], _TP_CM)
    assert not _gt(1, _TP_CH, _TP_CM + ["GTYE4_COMMON_X0Y4"])          # a fifth COMMON
    assert not _gt(1, _TP_CH, _TP_CM[:3])                                # a quad without one
    assert not _gt(1, _TP_CH + ["GTYE4_CHANNEL_X0Y1"], _TP_CM)          # nine channels


# ---- 2026-12-08 (c-levers): JC_C_LEVERS -----------------------------------------------------
# Two REAL traces: jccard_tp3h's (C levers off; the tree before u_attn named SCORE_HDR_TREE and
# before c_hang_tap) and sim/elab_check_run.sh's c_tree_tp row (attn_block alone at the JC TP
# geometry with the lever set, MEASURED 2026-12-08).  The second has no card top and no
# c_hang_tap, so the full lever-on trace is that real excerpt plus the two lines a card with
# C_DBG_WIN prints (CONSTRUCTED below, in the format of the real fk33_llama_top lines).
_C_NAMES = ("attn_block.SWEEP_PIPE", "attn_block.SCORE_EARLY", "attn_block.SCORE_HDR_TREE",
            "attn_score_q12.HDR_TREE", "fk33_llama_top.C_DBG_WIN", "c_hang_tap.count")
_REAL_C_OFF = os.path.join(DATA, "vds_jccard_tp3h_c_off.txt")
_REAL_C_ON = os.path.join(DATA, "vds_c_tree_tp_on.txt")


def _c(tmp_path, c, text, tcl=None):
    f = tmp_path / "c.txt"
    f.write_text(text)
    r = subprocess.run(["tclsh", tcl or TCL, "c_checks", str(c), str(f)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == set(_C_NAMES), out
    return out


def _c_on_card():
    """The real c_tree_tp excerpt plus what a JC_C_LEVERS=1 card adds around it: the card top's
    C_DBG_WIN bind line (the wrapper binds it explicitly) and the c_hang_tap elaboration."""
    return ("INFO: [Synth 8-638] synthesizing module 'fk33_llama_top' [x/rtl/fk33_llama_top.vhd:1]\n"
            "\tParameter C_GRP_WIDE bound to: 1 - type: bool \n"
            "\tParameter C_DBG_WIN bound to: 1 - type: bool \n"
            + open(_REAL_C_ON).read() +
            "INFO: [Synth 8-638] synthesizing module 'c_hang_tap' [x/rtl/attn_block.vhd (entity c_hang_tap):94]\n"
            "\tParameter BASE bound to: 5120 - type: integer \n"
            "INFO: [Synth 8-256] done synthesizing module 'c_hang_tap' (0#1) [x/rtl/attn_block.vhd (entity c_hang_tap):94]\n")


def test_c_real_off_trace_passes_off_and_the_unit_rows_refuse_it_on(tmp_path):
    text = open(_REAL_C_OFF).read()
    c = _c(tmp_path, 0, text)
    assert all(v[1] for v in c.values()), c
    c = _c(tmp_path, 1, text)
    for n in ("attn_block.SWEEP_PIPE", "attn_block.SCORE_HDR_TREE", "attn_score_q12.HDR_TREE",
              "fk33_llama_top.C_DBG_WIN", "c_hang_tap.count"):
        assert not c[n][1], (n, c)
    assert c["attn_block.SCORE_EARLY"][1], c          # off on every JC card, both ways


def test_c_real_on_trace_passes_its_unit_rows_on_and_is_refused_off(tmp_path):
    text = open(_REAL_C_ON).read()
    c = _c(tmp_path, 1, text)
    for n in ("attn_block.SWEEP_PIPE", "attn_block.SCORE_EARLY", "attn_block.SCORE_HDR_TREE",
              "attn_score_q12.HDR_TREE"):
        assert c[n][1], (n, c)
    # no card top and no hang word in a unit-only elaboration: refused, never assumed
    assert not c["fk33_llama_top.C_DBG_WIN"][1] and not c["c_hang_tap.count"][1], c
    c = _c(tmp_path, 0, text)
    assert not c["attn_block.SWEEP_PIPE"][1] and not c["attn_score_q12.HDR_TREE"][1], c
    assert not c["attn_block.SCORE_HDR_TREE"][1], c


def test_c_card_trace_passes_on_and_every_lever_row_refuses_it_off(tmp_path):
    on = _c_on_card()
    c = _c(tmp_path, 1, on)
    assert all(v[1] for v in c.values()), c
    c = _c(tmp_path, 0, on)
    for n in _C_NAMES:
        if n != "attn_block.SCORE_EARLY":
            assert not c[n][1], (n, c)


@pytest.mark.parametrize("old,new,row", [
    ("Parameter SWEEP_PIPE bound to: 1", "Parameter SWEEP_PIPE bound to: 0", "attn_block.SWEEP_PIPE"),
    ("Parameter SCORE_EARLY bound to: 0", "Parameter SCORE_EARLY bound to: 1", "attn_block.SCORE_EARLY"),
    ("Parameter SCORE_HDR_TREE bound to: 1", "Parameter SCORE_HDR_TREE bound to: 0",
     "attn_block.SCORE_HDR_TREE"),
    ("Parameter SCORE_HDR_TREE bound to: 1 - type: integer \n", "", "attn_block.SCORE_HDR_TREE"),
    ("Parameter HDR_TREE bound to: 1", "Parameter HDR_TREE bound to: 0", "attn_score_q12.HDR_TREE"),
    ("Parameter C_DBG_WIN bound to: 1", "Parameter C_DBG_WIN bound to: 0", "fk33_llama_top.C_DBG_WIN"),
    ("] synthesizing module 'c_hang_tap'", "] synthesizing module 'c_hang_tab'", "c_hang_tap.count"),
], ids=["sweep_off", "early_on", "tree_0", "tree_missing", "q12_tree_0", "dbg_off", "no_tap"])
def test_c_teeth_one_wrong_generic_refuses_exactly_its_row(tmp_path, old, new, row):
    on = _c_on_card()
    assert on.count(old) == 1, old
    c = _c(tmp_path, 1, on.replace(old, new))
    assert not c[row][1], (row, c)
    assert all(v[1] for n, v in c.items() if n != row), c


def test_c_build_card_reads_the_stamp_and_refuses_on_a_bad_row():
    t = open(os.path.join(HERE, "build_card.tcl")).read()
    assert 'regexp -line "^#\\\\s+env\\\\s+JC_C_LEVERS\\\\s*=\\\\s*(\\\\S+)" $_bdlev' in t
    assert "set sp_want [expr {$_c ? \"on\" : \"off\"}]" in t
    assert "foreach {lv want} [list NWIDE $nw_want SWEEP_PIPE $sp_want SCORE_EARLY off]" in t
    i = t.index("foreach chk [jccard_c_lever_checks $_c $logtxt]")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers:', i)
    assert 'lappend lever_bad "$g: want $v ($det)"' in t[i:j]
    assert 'puts "JCCARD_C_LEVERS_OK JC_C_LEVERS=$_c [join $c_ok { }]"' in t


# ---- 2026-12-09 (norm-fuse): JC_NFUSE_LEVERS ------------------------------------------------
# The REAL off trace: jccard_n2a's (fk33_llama_top's bind lines, no NORM_FUSE: the tree before the
# generic existed; one rmsnorm_bf_mem elaboration).  The on trace is CONSTRUCTED from it in the
# real line format: the card top's NORM_FUSE bind line and the unit's bind lines with FUSE_SSQ.
_NF_NAMES = ("fk33_llama_top.NORM_FUSE", "rmsnorm_bf_mem.FUSE_SSQ")
_REAL_NF_OFF = os.path.join(DATA, "vds_jccard_n2a_tp_off.txt")


def _nf(tmp_path, f, text):
    p = tmp_path / "nf.txt"
    p.write_text(text)
    r = subprocess.run(["tclsh", TCL, "nfuse_checks", str(f), str(p)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == set(_NF_NAMES), out
    return out


def _nf_on_card():
    t = open(_REAL_NF_OFF).read()
    t = t.replace("\tParameter NORM_HBM bound to: 1 - type: bool \n",
                  "\tParameter NORM_HBM bound to: 1 - type: bool \n"
                  "\tParameter NORM_FUSE bound to: 1 - type: bool \n", 1)
    t = t.replace("rmsnorm_bf_mem.vhd:279]\n",
                  "rmsnorm_bf_mem.vhd:279]\n"
                  "\tParameter N bound to: 5120 - type: integer \n"
                  "\tParameter LANES bound to: 8 - type: integer \n"
                  "\tParameter WIDE_IO bound to: 1 - type: bool \n"
                  "\tParameter FUSE_SSQ bound to: 1 - type: bool \n", 1)
    assert t.count("NORM_FUSE") == 1 and t.count("FUSE_SSQ") == 1
    return t


def test_nfuse_real_off_trace_passes_off_and_is_refused_on(tmp_path):
    text = open(_REAL_NF_OFF).read()
    c = _nf(tmp_path, 0, text)
    assert all(v[1] for v in c.values()), c
    c = _nf(tmp_path, 1, text)
    assert not any(v[1] for v in c.values()), c


def test_nfuse_card_trace_passes_on_and_both_rows_refuse_it_off(tmp_path):
    on = _nf_on_card()
    c = _nf(tmp_path, 1, on)
    assert all(v[1] for v in c.values()), c
    c = _nf(tmp_path, 0, on)
    assert not any(v[1] for v in c.values()), c


@pytest.mark.parametrize("old,new,row", [
    ("Parameter NORM_FUSE bound to: 1", "Parameter NORM_FUSE bound to: 0", "fk33_llama_top.NORM_FUSE"),
    ("\tParameter NORM_FUSE bound to: 1 - type: bool \n", "", "fk33_llama_top.NORM_FUSE"),
    ("Parameter FUSE_SSQ bound to: 1", "Parameter FUSE_SSQ bound to: 0", "rmsnorm_bf_mem.FUSE_SSQ"),
    ("\tParameter FUSE_SSQ bound to: 1 - type: bool \n", "", "rmsnorm_bf_mem.FUSE_SSQ"),
], ids=["top_0", "top_missing", "unit_0", "unit_missing"])
def test_nfuse_teeth_one_wrong_line_refuses_exactly_its_row(tmp_path, old, new, row):
    on = _nf_on_card()
    assert on.count(old) == 1, old
    c = _nf(tmp_path, 1, on.replace(old, new))
    assert not c[row][1], (row, c)
    assert all(v[1] for n, v in c.items() if n != row), c


def test_nfuse_build_card_reads_the_stamp_and_refuses_on_a_bad_row():
    t = open(os.path.join(HERE, "build_card.tcl")).read()
    assert "regexp -line {^#\\s+env\\s+JC_NFUSE_LEVERS\\s*=\\s*(\\S+)} $_bdlev" in t
    i = t.index("foreach chk [jccard_nfuse_lever_checks $_nfu $logtxt]")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers:', i)
    assert 'lappend lever_bad "$g: want $v ($det)"' in t[i:j]
    assert 'puts "JCCARD_NFUSE_LEVERS_OK JC_NFUSE_LEVERS=$_nfu [join $nfu_ok { }]"' in t


# ---- 2026-12-09 (xdirect): JC_XDIRECT_LEVERS ------------------------------------------------
# The REAL off trace (jccard_n2a: no A_X_TAP generic, no a_io elaboration in that excerpt) and an
# on trace CONSTRUCTED from it in the real line format: the card top's A_X_TAP bind line after
# A_X_WIDE (its place in the generic list) and one a_io elaboration that binds A_X_TAP.
_XD_NAMES = ("fk33_llama_top.A_X_TAP", "a_io.A_X_TAP")


def _xd(tmp_path, x, text):
    p = tmp_path / "xd.txt"
    p.write_text(text)
    r = subprocess.run(["tclsh", TCL, "xdirect_checks", str(x), str(p)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == set(_XD_NAMES), out
    return out


def _xd_on_card():
    t = open(_REAL_NF_OFF).read()
    t = t.replace("\tParameter A_X_WIDE bound to: 1 - type: bool \n",
                  "\tParameter A_X_WIDE bound to: 1 - type: bool \n"
                  "\tParameter A_X_TAP bound to: 1 - type: bool \n", 1)
    t = t.replace("\tParameter A_X_KEEP bound to: 1 - type: bool \n",
                  "\tParameter A_X_KEEP bound to: 1 - type: bool \n"
                  "INFO: [Synth 8-638] synthesizing module 'a_io' [/x/src/rtl/a_io.vhd:150]\n"
                  "\tParameter NREGION bound to: 14 - type: integer \n"
                  "\tParameter A_X_WIDE bound to: 1 - type: bool \n"
                  "\tParameter A_X_KEEP bound to: 1 - type: bool \n"
                  "\tParameter A_X_TAP bound to: 1 - type: bool \n"
                  "\tParameter X_PIPE bound to: 1 - type: integer \n", 1)
    assert t.count("A_X_TAP") == 2
    return t


def test_xdirect_real_off_trace_passes_off_and_is_refused_on(tmp_path):
    text = open(_REAL_NF_OFF).read()
    assert all(v[1] for v in _xd(tmp_path, 0, text).values())
    assert not any(v[1] for v in _xd(tmp_path, 1, text).values())


def test_xdirect_card_trace_passes_on_and_both_rows_refuse_it_off(tmp_path):
    on = _xd_on_card()
    assert all(v[1] for v in _xd(tmp_path, 1, on).values())
    assert not any(v[1] for v in _xd(tmp_path, 0, on).values())


@pytest.mark.parametrize("old,new,row", [
    ("Parameter A_X_WIDE bound to: 1 - type: bool \n\tParameter A_X_TAP bound to: 1",
     "Parameter A_X_WIDE bound to: 1 - type: bool \n\tParameter A_X_TAP bound to: 0",
     "fk33_llama_top.A_X_TAP"),
    ("\tParameter A_X_WIDE bound to: 1 - type: bool \n\tParameter A_X_TAP bound to: 1 - type: bool \n",
     "\tParameter A_X_WIDE bound to: 1 - type: bool \n", "fk33_llama_top.A_X_TAP"),
    ("\tParameter A_X_TAP bound to: 1 - type: bool \n\tParameter X_PIPE",
     "\tParameter A_X_TAP bound to: 0 - type: bool \n\tParameter X_PIPE", "a_io.A_X_TAP"),
    ("\tParameter A_X_TAP bound to: 1 - type: bool \n\tParameter X_PIPE", "\tParameter X_PIPE",
     "a_io.A_X_TAP"),
], ids=["top_0", "top_missing", "unit_0", "unit_missing"])
def test_xdirect_teeth_one_wrong_line_refuses_exactly_its_row(tmp_path, old, new, row):
    on = _xd_on_card()
    assert on.count(old) == 1, old
    c = _xd(tmp_path, 1, on.replace(old, new))
    assert not c[row][1], (row, c)
    assert all(v[1] for n, v in c.items() if n != row), c


@pytest.mark.parametrize("cells,ok", [
    ([], False), (["b0:4", "b1:4"], True), (["b0:4", "b1:0"], False), (["b0:0"], False),
], ids=["none_found", "all_live", "one_dead", "only_dead"])
def test_xdirect_we_verdict(cells, ok):
    r = subprocess.run(["tclsh", TCL, "xdirect_we", "xmem"] + cells, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    v = r.stdout.split()
    assert v[0] == "VERDICT" and v[1] == str(int(ok)), r.stdout


def test_xdirect_build_card_reads_the_stamp_refuses_and_censuses_under_the_lever():
    t = open(os.path.join(HERE, "build_card.tcl")).read()
    assert "regexp -line {^#\\s+env\\s+JC_XDIRECT_LEVERS\\s*=\\s*(\\S+)} $_bdlev" in t
    i = t.index("foreach chk [jccard_xdirect_lever_checks $_xd $logtxt]")
    k = t.index("foreach c [jccard_xdirect_we_census]", i)
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers:', k)
    assert 'lappend lever_bad "$g: want $v ($det)"' in t[i:k]
    assert 'if {!$ok} { lappend lever_bad "x direct write-enable census: $det" }' in t[k:j]
    assert t.index("open_run synth_1 -name synth_1") < k
    assert 'puts "JCCARD_XDIRECT_LEVERS_OK JC_XDIRECT_LEVERS=$_xd [join $xd_ok { }]"' in t


# ---- 2026-12-10 (a-prefetch): JC_APREF_LEVERS ------------------------------------------------
# The REAL off trace (jccard_swgw1: the card top's bind lines and the engine's
# matvec_int4_desc_axi, no A_PREFETCH / DESC_PREFETCH generic, no a_desc_adapter in the excerpt)
# and an on trace CONSTRUCTED from it in the real line format: A_PREFETCH after the top's
# A_X_WIDE, one a_desc_adapter elaboration binding PTR_SKIP, DESC_PREFETCH after the engine's
# A_X_WIDE.
_APF_NAMES = ("fk33_llama_top.A_PREFETCH", "a_desc_adapter.PTR_SKIP",
              "matvec_int4_desc_axi.DESC_PREFETCH")


def _apf(tmp_path, a, text):
    p = tmp_path / "apf.txt"
    p.write_text(text)
    r = subprocess.run(["tclsh", TCL, "apref_checks", str(a), str(p)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    out = {}
    for l in r.stdout.splitlines():
        _, name, val, ok, det = l.split(" ", 4)
        out[name] = (val, ok == "1", det)
    assert set(out) == set(_APF_NAMES), out
    return out


def _apf_on_card(v="1"):
    t = open(_REAL_N1_OFF).read()
    xw = "\tParameter A_X_WIDE bound to: 1 - type: bool \n"
    i = t.index("synthesizing module 'fk33_llama_top'")
    j = t.index(xw, i) + len(xw)
    t = t[:j] + "\tParameter A_PREFETCH bound to: %s - type: bool \n" % v + t[j:]
    i = t.index("synthesizing module 'matvec_int4_desc_axi'")
    j = t.index(xw, i) + len(xw)
    t = t[:j] + "\tParameter DESC_PREFETCH bound to: %s - type: bool \n" % v + t[j:]
    t += ("INFO: [Synth 8-638] synthesizing module 'a_desc_adapter' [/x/src/rtl/a_desc_adapter.vhd:97]\n"
          "\tParameter ADDR_W bound to: 40 - type: integer \n"
          "\tParameter N_JOBS bound to: 612 - type: integer \n"
          "\tParameter EPOCH_W bound to: 4 - type: integer \n"
          "\tParameter PTR_SKIP bound to: %s - type: bool \n" % v)
    return t


def test_apref_real_off_trace_passes_off_and_is_refused_on(tmp_path):
    text = open(_REAL_N1_OFF).read()
    assert all(v[1] for v in _apf(tmp_path, 0, text).values())
    assert not any(v[1] for v in _apf(tmp_path, 1, text).values())


def test_apref_card_trace_passes_on_and_every_row_refuses_it_off(tmp_path):
    on = _apf_on_card()
    assert all(v[1] for v in _apf(tmp_path, 1, on).values())
    assert not any(v[1] for v in _apf(tmp_path, 0, on).values())


@pytest.mark.parametrize("old,new,row", [
    ("\tParameter A_PREFETCH bound to: 1", "\tParameter A_PREFETCH bound to: 0",
     "fk33_llama_top.A_PREFETCH"),
    ("\tParameter A_PREFETCH bound to: 1 - type: bool \n", "", "fk33_llama_top.A_PREFETCH"),
    ("\tParameter PTR_SKIP bound to: 1", "\tParameter PTR_SKIP bound to: 0",
     "a_desc_adapter.PTR_SKIP"),
    ("\tParameter PTR_SKIP bound to: 1 - type: bool \n", "", "a_desc_adapter.PTR_SKIP"),
    ("\tParameter DESC_PREFETCH bound to: 1", "\tParameter DESC_PREFETCH bound to: 0",
     "matvec_int4_desc_axi.DESC_PREFETCH"),
    ("\tParameter DESC_PREFETCH bound to: 1 - type: bool \n", "",
     "matvec_int4_desc_axi.DESC_PREFETCH"),
], ids=["top_0", "top_missing", "adapter_0", "adapter_missing", "engine_0", "engine_missing"])
def test_apref_teeth_one_wrong_line_refuses_exactly_its_row(tmp_path, old, new, row):
    on = _apf_on_card()
    assert on.count(old) == 1, old
    c = _apf(tmp_path, 1, on.replace(old, new))
    assert not c[row][1], (row, c)
    assert all(v[1] for n, v in c.items() if n != row), c


def test_apref_build_card_reads_the_stamp_and_refuses_before_levers_ok():
    t = open(os.path.join(HERE, "build_card.tcl")).read()
    assert "regexp -line {^#\\s+env\\s+JC_APREF_LEVERS\\s*=\\s*(\\S+)} $_bdlev" in t
    i = t.index("foreach chk [jccard_apref_lever_checks $_apf $logtxt]")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers:', i)
    assert 'lappend lever_bad "$g: want $v ($det)"' in t[i:j]
    assert 'puts "JCCARD_APREF_LEVERS_OK JC_APREF_LEVERS=$_apf [join $apf_ok { }]"' in t
