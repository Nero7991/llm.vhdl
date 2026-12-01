# READ-ONLY probe: jcc_b_placed with leaves, old vs fixed, on full_iphard3's placed checkpoint
# (that run's B cells: split, gnmx 31 leaves, 30 hoisted accepted).  Writes only under probe/.
#   vivado -mode batch -source probe_bplaced.tcl -tclargs <dcp> <repo> <probedir>
open_checkpoint [lindex $argv 0]
set repo [lindex $argv 1]
set ::bd [lindex $argv 2]
source $repo/hw/jc/a450/a450_pblocks.tcl
set ::a450_bd b225_i
set ::jcc_b_levers 1
set ::JCCB_MIN_IN 0.80
set ::JCCB_NONB_SLR0_MAX 0.01
proc jcc_fail {m} { puts "PROBE_JCC_FAIL $m" }
proc write_checkpoint {args} { puts "PROBE_SKIP write_checkpoint $args" }
foreach v {old new} {
  source $::bd/jccard_bplace_$v.tcl
  set ::jcc_b_region CLOCKREGION_X0Y0:CLOCKREGION_X7Y3
  set ::jcc_b_cells [jcc_b_cells]
  puts "PROBE_$v leaves [llength $::jcc_b_leaves] first [lindex $::jcc_b_leaves 0]"
  puts "PROBE_$v filter_on_leaves [llength [filter -quiet $::jcc_b_leaves {LOC != ""}]]"
  if {[catch {jcc_b_placed} e]} { puts "PROBE_$v ERROR $e" } else { puts "PROBE_$v OK" }
}
puts "PROBE_DONE"
