"""hw/jc/card/test_ooc_b225.py -- plan 2026-11-23-b-lanes-nwide Task 19.

Host-only static assertions on ooc_b225.tcl (the OOC synth+implement+route flow for
gdn_block at one and NB engines, and for the mantissa mover gdn_state_axi) and on the
generics it shares with census_b27.tcl through hw/jc/card/b27_generics.tcl. No Vivado:
create_project/read_vhdl/synth_design all need it, so this checks the SCRIPT TEXT for the
required flow and re-derives the mover's WORD_BITS/N_GRP from the same SHAPE/STORE
generics test_census_b27.py pins, the same arithmetic ooc_b225.tcl itself runs.

    python3 -m pytest -q -p no:asyncio hw/jc/card/test_ooc_b225.py
"""
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
TCL = os.path.join(HERE, "ooc_b225.tcl")
GENERICS = os.path.join(HERE, "b27_generics.tcl")
CENSUS = os.path.join(HERE, "census_b27.tcl")


def _tcl_text():
    with open(TCL) as f:
        return f.read()


def _generics():
    with open(GENERICS) as f:
        s = f.read()
    return dict(re.findall(r"-generic ([A-Z_]+)=([A-Za-z0-9]+)", s))


def test_route_design_present_before_report_timing_summary():
    s = _tcl_text()
    ir = s.find("route_design")
    it = s.find("report_timing_summary")
    assert ir >= 0, "ooc_b225.tcl must call route_design"
    assert it >= 0, "ooc_b225.tcl must call report_timing_summary"
    assert ir < it, "report_timing_summary must come after route_design"


def test_opt_place_phys_opt_present():
    s = _tcl_text()
    for cmd in ("opt_design", "place_design", "phys_opt_design"):
        assert cmd in s, cmd


def test_three_runs_present():
    s = _tcl_text()
    for run, top in (("blk1", "gdn_block"), ("blkN", "gdn_block"), ("mov", "gdn_state_axi")):
        assert re.search(r"oocb_run %s\s+%s\b" % (run, top), s), (run, top)


def test_blkN_uses_arm_on3_per_ruling():
    # Ruling: blkN uses the census arm on3 (NB_ENG 3), overriding Task 18's own card
    # decision (NB_ENG=1, --b-place slr1) -- the placement question (lever H, no URAM
    # site on X7) goes to Oren, and 225 MHz timing at three engines is part of it.
    s = _tcl_text()
    assert "GENS_BLKN [concat $SHAPE $BLOCK" in s
    assert "ON3_LANES" in s and "ON3_NB" in s
    assert re.search(r"oocb_run blkN gdn_block\s+\$GENS_BLKN 4\.444 on3\s+225mhz", s)


def test_blk1_uses_arm_on1():
    s = _tcl_text()
    assert "GENS_BLK1 [concat $SHAPE $BLOCK" in s
    assert "ON1_LANES" in s and "ON1_NB" in s
    assert re.search(r"oocb_run blk1 gdn_block\s+\$GENS_BLK1 4\.444 on1\s+225mhz", s)


def test_mov_clock_is_450mhz_period_225_is_4444ps():
    s = _tcl_text()
    assert re.search(r"oocb_run mov\s+gdn_state_axi\s+\$GENS_MOV\s+2\.222 mover\s+450mhz", s)
    assert "4.444" in s  # blk1/blkN's 225 MHz period


def test_mov_word_bits_and_ngrp_derivation_present_and_match_16_lanes():
    # task-19-brief.md: the mover's "WORD_BITS 256/16 = 16 lanes", "N_GRP 8" -- i.e.
    # WORD_BITS = RECUR_LANES*16, N_GRP = DIM/RECUR_LANES (rtl/gdn_state_axi.vhd's own
    # default relation), at the levered arms' RECUR_LANES=16 and the 27B DIM=128.
    s = _tcl_text()
    assert "MOV_LANES * 16" in s
    assert "MOV_DIM / $MOV_LANES" in s
    g = _generics()
    lanes = 16
    assert int(g["DIM"]) == 128
    assert lanes * 16 == 256
    assert int(g["DIM"]) // lanes == 8


def test_mov_generics_set_pipe_wide_maxout_maxb_from_store():
    s = _tcl_text()
    for name in ("MOV_MAXB", "MOV_MAXOUT", "MOV_PIPE", "MOV_WIDE", "MOV_STRIDE", "MOV_MANT_BYTES"):
        assert name in s, name
    g = _generics()
    assert g["MAXB"] == "16"
    assert g["MAXOUT"] == "8"
    assert g["PIPE"] == "true"
    assert g["WIDE"] == "true"


def test_sentinels_anchored_present():
    s = _tcl_text()
    for sentinel in ("OOCB_NONCE", "OOCB_ROUTE", "OOCB_WNS", "OOCB_DONE"):
        assert sentinel in s, sentinel


def test_route_failure_gates_before_wns():
    # A routing failure must stop the script before any OOCB_WNS is printed (CLAUDE.md:
    # "a completion signal that also fires on failure is not one"; "no WNS before route
    # is a result").
    s = _tcl_text()
    i_route_check = s.index("if {![regexp {routing errors")
    i_wns = s.index("OOCB_WNS $run")
    assert i_route_check < i_wns


def test_sources_b27_generics_not_census():
    s = _tcl_text()
    assert "b27_generics.tcl" in s
    # never SOURCES the census (which runs its own census the moment it is sourced);
    # the file may still mention census_b27.tcl by name in a comment.
    assert "source [file join [file dirname [info script]] census_b27.tcl]" not in s


def test_census_also_sources_b27_generics():
    census = open(CENSUS).read()
    assert "source [file join [file dirname [info script]] b27_generics.tcl]" in census
    assert "source [file join [file dirname [info script]] b27_generics.tcl]" in _tcl_text()


def test_mant_bytes_matches_gb_real_arithmetic():
    # Teeth (shared with test_census_b27.py's own): MANT_BYTES=1572860 in
    # b27_generics.tcl must fail this test exactly as it fails test_census_b27.py's
    # test_mover_sizes_are_gb_real_arithmetic.
    g = _generics()
    kh, vh, dm, kc = (int(g[k]) for k in ("KEY_HEADS", "VAL_HEADS", "DIM", "KCONV"))
    mant = vh * dm * dm * 2
    assert int(g["MANT_BYTES"]) == mant


def test_explore_directives_match_a450_gate():
    # proc oocb_run's own body (not the header comment, which also describes the
    # sequence in prose): exactly the a450 explore branch's five implementation calls.
    s = _tcl_text()
    body = s[s.index("proc oocb_run"):]
    assert "opt_design -directive ExploreWithRemap" in body
    assert "place_design -directive ExtraTimingOpt" in body
    assert body.count("phys_opt_design -directive AggressiveExplore") == 2
    assert "route_design -directive AggressiveExplore" in body
