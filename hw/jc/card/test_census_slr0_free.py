"""hw/jc/card/test_census_slr0_free.py -- plan 2026-11-23-b-lanes-nwide Task 18b.

census_slr0_free.tcl counts SLR0's free sites on a routed card and applies spec 2.6 rev 3's
rule (need <= FREE / 1.15; NB_ENG 3, else 1 in SLR0, else SLR1).  Its site classification,
BEL classification, block RAM arithmetic and decision are pure Tcl procs on the measurement
path (the Vivado run feeds them the real site-type histogram and BEL names), so these tests
run them under plain tclsh.  Host only, no Vivado.
"""
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
TCL = os.path.join(HERE, "census_slr0_free.tcl")
RESULTS = os.path.join(HERE, "results", "census_b27_2026-11-26.txt")

# Site NAMES, as Vivado's get_sites returns them.  The classification is by name because a
# PLACED site reports the type of its occupant (MEASURED 2026-11-26, census_slr0_free.tcl's
# first run on jccard_ajob1d: SLR0's 672 36 Kb block RAM sites read RAMBFIFO36 421, RAMB36
# 250, FIFO36 1), so no SITE_TYPE filter counts used and unused sites alike.
def _names(slices=3, r36=5, r18=10, uram=2, dsp=4):
    n = ["SLICE_X%dY0" % i for i in range(slices)]
    n += ["RAMB36_X0Y%d" % i for i in range(r36)]
    n += ["RAMB18_X0Y%d" % i for i in range(r18)]
    n += ["URAM288_X0Y%d" % i for i in range(uram)]
    n += ["DSP48E2_X0Y%d" % i for i in range(dsp)]
    # other sites in the same regions, none of them a counted resource
    n += ["LAGUNA_X0Y0", "BLI_HBM_AXI_INTF_X0Y0", "BUFCE_LEAF_X0Y0", "GTYE4_CHANNEL_X0Y0",
          "RAMB36E2_X0Y0", "SLICEL_X0Y0", "URAM288_X0Y0_X", "DSP48E2_X0",
          "X_RAMB36_X0Y0"]
    return " ".join(n)


def _tcl(*args):
    r = subprocess.run(["tclsh", TCL, *args], capture_output=True, text=True, timeout=60)
    assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
    return r.stdout


def _dict(line, tag):
    assert line.startswith(tag + " "), line
    v = line[len(tag) + 1:].split()
    return {v[i]: float(v[i + 1]) for i in range(0, len(v), 2)}


def test_site_filter_counts_exactly_the_36kb_block_ram_sites():
    # teeth: a `RAMB*` filter also counts the 10 RAMB18 halves (15); a SITE_TYPE filter
    # cannot be fed names at all
    d = _dict(_tcl("sites", _names()).strip(), "SITES")
    assert d == {"SLICE": 3, "RAMB36": 5, "URAM": 2, "DSP": 4, "LUT": 24, "FF": 48}


def test_slr0_site_counts_at_slr0_scale(tmp_path):
    # VU35P SLR0 (MEASURED, Task 18 and this task): 54960 slices, 672 RAMB36, 1344 RAMB18
    # halves, 320 URAM288, 2880 DSP48E2
    f = tmp_path / "names.txt"
    f.write_text(_names(54960, 672, 1344, 320, 2880))
    d = _dict(_tcl("sitesfile", str(f)).strip(), "SITES")
    assert d["RAMB36"] == 672 and d["URAM"] == 320 and d["DSP"] == 2880
    assert d["LUT"] == 439680 and d["FF"] == 879360


def test_bel_kinds():
    cases = {
        "SLICE_X10Y20/A6LUT": "LUT A", "SLICE_X10Y20/A5LUT": "LUT A",
        "SLICEM.H6LUT": "LUT H", "H5LUT": "LUT H",
        "SLICE_X1Y2/AFF": "FF AFF", "SLICEL.GFF2": "FF GFF2",
        "SLICE_X1Y2/CARRY8": "", "SLICE_X1Y2/F7MUX_AB": "", "SLICE_X1Y2/A6LUT_O6": "",
        "SLICE_X1Y2/AFF2_X": "",
    }
    for bel, want in cases.items():
        assert _tcl("bel", bel).strip() == ("BEL " + want).strip(), bel


def test_ramb18_counts_half_a_site():
    assert _tcl("ram", "251", "7").strip() == "RAM 254.5"
    assert _tcl("ram", "10", "4").strip() == "RAM 12"


def test_needs_are_the_bsplit_one_context_lines():
    res = open(RESULTS).read()
    src = open(TCL).read()
    for arm in ("on1", "on3"):
        m = re.search(r"^BSCENSUS %s gdn_bsplit LUT (\d+) FF (\d+) RAMB36 (\d+) RAMB18 (\d+) "
                      r"URAM (\d+) DSP (\d+)$" % arm, res, re.M)
        assert m, arm
        lut, ff, r36, r18, uram, dsp = m.groups()
        want = ("%s [dict create LUT %s FF %s RAMB36 [expr {%s + %s / 2.0}] URAM %s DSP %s]"
                % (arm, lut, ff, r36, r18, uram, dsp))
        assert want in src, want


def _decide(free):
    out = _tcl("decide", " ".join("%s %s" % kv for kv in free.items())).splitlines()
    fits = [l for l in out if l.startswith("SLR0FIT ")]
    dec = [l for l in out if l.startswith("SLR0_DECISION ")]
    assert len(fits) == 10 and len(dec) == 1, out
    return fits, dec[0]


ROOMY = {"LUT": 309897, "FF": 723076, "RAMB36": 417.5, "URAM": 319, "DSP": 1284}


def test_decision_three_engines_when_on3_fits():
    fits, dec = _decide(ROOMY)
    assert dec == "SLR0_DECISION JC_B_NB_ENG 3 --b-place slr0"
    assert all(l.endswith(" ok") for l in fits)


def test_decision_one_engine_in_slr0_when_only_on1_fits():
    # on3 DSP 323 > 300 / 1.15 = 260.9; on1 DSP 193 <= 260.9
    fits, dec = _decide(dict(ROOMY, DSP=300))
    assert dec == "SLR0_DECISION JC_B_NB_ENG 1 --b-place slr0"
    assert "SLR0FIT on3 DSP need 323 free 300 pct 123.8 no" in fits


def test_decision_slr1_when_neither_fits():
    _, dec = _decide(dict(ROOMY, URAM=40))
    assert dec == "SLR0_DECISION JC_B_NB_ENG 1 --b-place slr1"


def test_headroom_boundary_and_provisional():
    # on3 LUT 144733: free 144733 * 1.15 = 166442.95 -> 166443 fits at 100.0 %, PROVISIONAL
    fits, dec = _decide(dict(ROOMY, LUT=166443))
    assert dec == "SLR0_DECISION JC_B_NB_ENG 3 --b-place slr0 PROVISIONAL LUT"
    # one site fewer and on3 LUT no longer fits
    _, dec = _decide(dict(ROOMY, LUT=166442))
    assert dec == "SLR0_DECISION JC_B_NB_ENG 1 --b-place slr0"
    # need >= 90 % of the limit marks it: free <= 144733 * 1.15 / 0.90 = 184936.6
    _, dec = _decide(dict(ROOMY, LUT=184936))
    assert dec == "SLR0_DECISION JC_B_NB_ENG 3 --b-place slr0 PROVISIONAL LUT", dec
    _, dec = _decide(dict(ROOMY, LUT=184937))
    assert dec == "SLR0_DECISION JC_B_NB_ENG 3 --b-place slr0", dec
