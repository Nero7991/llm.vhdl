"""Vivado 2023.2 embeds Tcl 8.5.14 (MEASURED 2026-12-06: `info patchlevel` in vivado -mode tcl).
jccard_tp3c died at the constraints stage on `invalid command name "lmap"` (an 8.6 command in
jc_link_timing.tcl and build_card.tcl). Every Tcl file Vivado sources must stay inside 8.5."""
import glob
import os
import re

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
# files Vivado sources (card flow, link, B/A blocks, OOC and elaboration harnesses); tclsh-only
# unit tests (test_*.tcl) and archived results are excluded.
GLOBS = ["hw/jc/card/*.tcl", "hw/jc/link/*.tcl", "hw/jc/b225/*.tcl", "hw/jc/a450/*.tcl",
         "hw/jc/idlepwr_hx/*.tcl", "sim/*.tcl"]
TCL86 = re.compile(r"(\blmap\b|\bdict\s+map\b|\bstring\s+cat\b|\blpop\b|\btailcall\b|"
                   r"\bcoroutine\b|^\s*try\s*\{|\bthrow\b|\bzlib\b)")


def _files():
    out = []
    for g in GLOBS:
        out += [f for f in glob.glob(os.path.join(REPO, g)) if not os.path.basename(f).startswith("test_")]
    return sorted(set(out))


def _hits(text):
    bad = []
    for i, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        code = line.split(";#", 1)[0]
        if TCL86.search(code):
            bad.append((i, line.strip()))
    return bad


def test_vivado_tcl_has_no_tcl86_commands():
    files = _files()
    assert len(files) > 20, files
    found = {}
    for f in files:
        h = _hits(open(f, errors="replace").read())
        if h:
            found[os.path.relpath(f, REPO)] = h
    assert found == {}, found


def test_scanner_has_teeth():
    assert _hits('  puts [lmap c $x {set c}]\n') != []
    assert _hits('set y [dict map {k v} $d {set v}]\n') != []
    assert _hits('# lmap in a comment is fine\n') == []
    assert _hits('foreach c $x { lappend y $c }\n') == []
