# hw/jc/b225/results/b225_3_2026-11-26/diag_nonb_slr0.tcl -- READ-ONLY diagnosis of the
# full_iphard2 refusal (JCCARD_CARD_SLR_NONB share_slr0 0.0844): open the refused placed
# checkpoint and list every non-B primitive under b225_i/card, grouped by hierarchy below
# card/inst (to depth 2, generate labels kept), with its placed sites per SLR.
# Counts sites as jcc_b_placed does (get_sites of the primitives, CLOCK_REGION Y<=3 = SLR0).
# Usage: vivado -mode batch -source diag_nonb_slr0.tcl -tclargs <placed_refused.dcp>
open_checkpoint [lindex $argv 0]
set bs b225_i/card/inst/u/gb_split.u_bsplit
set cl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ \"b225_i/card/*\" && NAME !~ \"$bs/*\""]
puts "DIAG_NONB primitives [llength $cl]"
array set g0 {}; array set g1 {}; array set gp {}
set s0 0; set s1 0; set nloc 0
foreach c $cl {
  set n [get_property NAME $c]
  set rel [string range $n [string length "b225_i/card/inst/"] end]
  set parts [split $rel /]
  set grp [join [lrange $parts 0 [expr {[llength $parts] > 2 ? 1 : 0}]] /]
  if {[llength $parts] <= 2} { set grp [lindex $parts 0] }
  incr gp($grp)
  set st [get_sites -quiet -of_objects $c]
  if {$st eq ""} { continue }
  incr nloc
  foreach s $st {
    set key "$grp|$s"
    if {[info exists seen($key)]} { continue }
    set seen($key) 1
    set r [get_property CLOCK_REGION $s]
    if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} { incr g0($grp) } else { incr g1($grp) }
  }
}
foreach r [get_property CLOCK_REGION [get_sites -quiet -of_objects $cl]] {
  if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} { incr s0 } else { incr s1 }
}
puts "DIAG_NONB_SITES slr0 $s0 slr1 $s1 primitives_with_site $nloc"
foreach grp [lsort [array names gp]] {
  set a [expr {[info exists g0($grp)] ? $g0($grp) : 0}]
  set b [expr {[info exists g1($grp)] ? $g1($grp) : 0}]
  puts "DIAG_GROUP $grp primitives $gp($grp) sites_slr0 $a sites_slr1 $b"
}
# where the SLR0 ones are, by clock region, and what kind
foreach c $cl {
  set st [get_sites -quiet -of_objects $c]
  if {$st eq ""} { continue }
  set r [get_property CLOCK_REGION [lindex $st 0]]
  if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} {
    puts "DIAG_SLR0_CELL $r [get_property REF_NAME $c] [get_property NAME $c]"
  }
}
set bcl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ \"$bs/*\""]
puts "DIAG_B primitives [llength $bcl]"
puts "DIAG_DONE"
