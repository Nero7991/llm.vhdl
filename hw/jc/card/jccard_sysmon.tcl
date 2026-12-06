# hw/jc/card/jccard_sysmon.tcl -- the SYSMONE4 census of a Jungle Cat card netlist (2026-12-03,
# the fabric SYSMON readout, JC_SYSMON=1 in gen_jc_card.py).  Sourced by build_card.tcl, which
# calls jccard_sysmon_check at three stages (synthesized, post opt_design, before
# write_bitstream).  A generic that was BOUND is not a primitive that EXISTS: this counts the
# SYSMONE4 cells in the netlist itself and refuses anything but
#   JC_SYSMON=1: exactly two, one named *tok/*u_sm0 and one *tok/*u_sm1 (rtl/jc_tok_top.vhd's
#                g_sm.prim, hw/jc/sysmon/rtl/jc_sysmon_prim.vhd), and where a LOC is set (always
#                once placed) u_sm0 on SYSMONE4_X0Y0 (SLR0) and u_sm1 on SYSMONE4_X0Y1 (SLR1);
#   off:         none at all.
# Prints one JCCARD_SYSMON_CELL line per cell and, on success, the anchored
#   JCCARD_SYSMON_OK stage=<stage> want=<0|1> n=<n> [u_sm0=<site> u_sm1=<site>]
# that run_card.sh gates on (stage pre_write_bitstream).  The pure proc jccard_sysmon_eval is
# run under plain tclsh by hw/jc/card/test_jccard_sysmon.py.

# cells: a list of {name loc} pairs.  need_loc: a missing LOC is refused too (placed stages).
# Returns {ok summary}.
proc jccard_sysmon_eval {want cells need_loc} {
  set n [llength $cells]
  if {!$want} {
    if {$n == 0} { return [list 1 "want=0 n=0"] }
    set _sn {}; foreach c $cells { lappend _sn [lindex $c 0] }
    return [list 0 "JC_SYSMON off but $n SYSMONE4 cell(s): [join $_sn { }]"]
  }
  if {$n != 2} { return [list 0 "JC_SYSMON=1 needs exactly 2 SYSMONE4 cells, the netlist has $n"] }
  set sum "want=1 n=2"
  # the patterns and sites are gen_jc_card.py's (sysmon_cell_pat, SYSMON_SITES; pinned equal by
  # test_gen_jc_card.py)
  foreach {inst pat site} {u_sm0 *tok/*u_sm0 SYSMONE4_X0Y0 u_sm1 *tok/*u_sm1 SYSMONE4_X0Y1} {
    set m {}
    foreach c $cells { if {[string match $pat [lindex $c 0]]} { lappend m $c } }
    if {[llength $m] != 1} { return [list 0 "no single SYSMONE4 named $pat ([llength $m])"] }
    set loc [lindex $m 0 1]
    if {$loc eq "" && $need_loc} { return [list 0 "$inst ([lindex $m 0 0]) has no LOC"] }
    if {$loc ne "" && $loc ne $site} { return [list 0 "$inst is on $loc, not $site"] }
    append sum " $inst=[expr {$loc eq {} ? {unplaced} : $loc}]"
  }
  return [list 1 $sum]
}

# Vivado side: the census of the open design.
proc jccard_sysmon_check {stage want need_loc} {
  set cells {}
  foreach c [get_cells -quiet -hierarchical -filter {REF_NAME == SYSMONE4}] {
    set loc [get_property LOC $c]
    puts "JCCARD_SYSMON_CELL stage=$stage $c LOC=[expr {$loc eq {} ? {-} : $loc}]"
    lappend cells [list [get_property NAME $c] $loc]
  }
  lassign [jccard_sysmon_eval $want $cells $need_loc] ok summary
  if {!$ok} { jcc_fail "sysmon census ($stage): $summary" }
  puts "JCCARD_SYSMON_OK stage=$stage $summary"
}

# The stamp: JC_SYSMON in jc_card_bd.tcl's GENSTAMP (stamped only when set; absent = off).
proc jccard_sysmon_stamp {bdtext} {
  if {[regexp -line {^#\s+env\s+JC_SYSMON\s*=\s*(\S+)} $bdtext -> v]} {
    if {$v ni {0 1 (unset)}} { error "jc_card_bd.tcl stamps JC_SYSMON='$v', not 0/1" }
    return [expr {$v eq "1"}]
  }
  return 0
}

# CLI, for the test only: `tclsh jccard_sysmon.tcl eval <want> <need_loc> <name> <loc> ...`
# prints "RESULT <ok> <summary>"; `tclsh jccard_sysmon.tcl stamp <file>` prints "STAMP <0|1>"
# or "ERROR <message>".  Guarded so build_card.tcl's source never runs it.
if {[info exists ::argv0] && [file normalize $::argv0] eq [file normalize [info script]]} {
  set cmd [lindex $argv 0]
  if {$cmd eq "eval"} {
    set cells {}
    foreach {nm lc} [lrange $argv 3 end] { lappend cells [list $nm [expr {$lc eq "-" ? "" : $lc}]] }
    lassign [jccard_sysmon_eval [lindex $argv 1] $cells [lindex $argv 2]] ok s
    puts "RESULT $ok $s"
  } elseif {$cmd eq "stamp"} {
    set fh [open [lindex $argv 1]]; set t [read $fh]; close $fh
    if {[catch {jccard_sysmon_stamp $t} v]} { puts "ERROR $v" } else { puts "STAMP $v" }
  }
  exit 0
}
