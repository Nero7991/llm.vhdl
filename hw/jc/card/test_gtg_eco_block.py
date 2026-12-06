"""Execute build_card.tcl's gtg ECO setup block under stubbed Vivado commands in which a cell or
pin is an OBJECT ("OBJ:<name>") and get_property refuses a bare name string, as Vivado does
(jccard_tp3e died on `Invalid option value 'u_bd/jcc_i/aurtp0' specified for 'object'`)."""
import os
import shutil
import subprocess

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
TCLSH = shutil.which("tclsh")

STUBS = r'''
proc jcc_fail {m} { puts "JCCARD_FAIL $m"; exit 1 }
proc get_cells {args} {
  set f [lsearch -exact $args -filter]
  if {$f >= 0} {
    set flt [lindex $args [expr {$f + 1}]]
    foreach n $::CELLS { if {[regexp {NAME =~ "\*/jcc_i/([a-z0-9]+)"} $flt -> want] && [string match "*/jcc_i/$want" $n]} { return [list "OBJ:$n"] } }
    return {}
  }
  set n [lindex $args end]
  if {[lsearch -exact $::CELLS $n] < 0} { error "no cell $n" }
  return [list "OBJ:$n"]
}
proc get_pins {args} { return [list "OBJ:u_bd/jcc_i/gtgclk/inst/u_gbg/O"] }
proc get_property {p o} {
  if {![string match OBJ:* $o]} { error "Invalid option value '$o' specified for 'object'." }
  return [string range $o 4 end]
}
proc source {f} { puts "ECO_SOURCED cell=$::JC_AUR_CELL pin=$::JC_GTG_PIN cells=[expr {[info exists ::JC_AUR_CELLS] ? $::JC_AUR_CELLS : {-}}]" }
'''


def _block():
    t = open(os.path.join(HERE, "build_card.tcl")).read()
    i = t.index('if {$_lr eq "gtg"} {')
    body = i + len('if {$_lr eq "gtg"} ')     # the body's opening brace
    depth = 0
    for j in range(body, len(t)):
        if t[j] == "{":
            depth += 1
        elif t[j] == "}":
            depth -= 1
            if depth == 0 and t[j - 1] != "\\":
                return t[i:j + 1]
    raise AssertionError("unbalanced")


def _run(block, tplink, cells):
    script = STUBS + "set ::CELLS {%s}\nset ::tplink %d\nset _lr gtg\nset repo /x\n" % (
        " ".join(cells), tplink) + block + "\n"
    return subprocess.run(["tclsh"], input=script, capture_output=True, text=True)


TP_CELLS = ["u_bd/jcc_i/aurtp%d" % k for k in range(8)]


@pytest.mark.skipif(not TCLSH, reason="tclsh not installed")
def test_gtg_block_tp_link_passes_objects():
    r = _run(_block(), 1, TP_CELLS)
    assert r.stderr == "", r.stdout + r.stderr
    assert "ECO_SOURCED cell=u_bd/jcc_i/aurtp0 pin=u_bd/jcc_i/gtgclk/inst/u_gbg/O" in r.stdout
    assert "u_bd/jcc_i/aurtp6" in r.stdout


@pytest.mark.skipif(not TCLSH, reason="tclsh not installed")
def test_gtg_block_pp_passes():
    r = _run(_block(), 0, ["u_bd/jcc_i/aur"])
    assert r.stderr == "", r.stdout + r.stderr
    assert "ECO_SOURCED cell=u_bd/jcc_i/aur " in r.stdout


@pytest.mark.skipif(not TCLSH, reason="tclsh not installed")
def test_old_block_fails_like_vivado():
    # the jccard_tp3e text: `set _ac [lindex $_ac 0]` hands get_property a name string
    b = _block().replace("set _ac [get_cells [lindex $_ac 0]]", "set _ac [lindex $_ac 0]")
    assert b != _block()
    r = _run(b, 1, TP_CELLS)
    assert "ECO_SOURCED" not in r.stdout      # tclsh on stdin exits 0 on an uncaught error
    assert "Invalid option value 'u_bd/jcc_i/aurtp0' specified for 'object'" in r.stderr
