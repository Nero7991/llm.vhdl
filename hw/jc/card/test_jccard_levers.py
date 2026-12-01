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
