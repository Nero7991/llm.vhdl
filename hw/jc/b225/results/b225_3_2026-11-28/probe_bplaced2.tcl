# READ-ONLY probe 2 on full_iphard3's placed checkpoint: (1) jcc_b_placed old vs fixed with
# one leaf name that is not in the netlist (the opt_design-removed case); (2) the non-B card
# primitives in SLR0 after B, gnmx and the hoisted cells are excluded, grouped by hierarchy.
open_checkpoint [lindex $argv 0]
set repo [lindex $argv 1]
set ::bd [lindex $argv 2]
source $repo/hw/jc/a450/a450_pblocks.tcl
set ::a450_bd b225_i
set ::jcc_b_levers 1
set ::JCCB_MIN_IN 0.80
set ::JCCB_NONB_SLR0_MAX 0.01
proc jcc_fail {m} { puts "PROBE_JCC_FAIL $m" }
proc write_checkpoint {args} { puts "PROBE_SKIP write_checkpoint" }
foreach v {old new} {
  source $::bd/jccard_bplace_$v.tcl
  set ::jcc_b_region CLOCKREGION_X0Y0:CLOCKREGION_X7Y3
  set ::jcc_b_cells [jcc_b_cells]
  lappend ::jcc_b_leaves b225_i/card/inst/u/gnmx.removed_probe_reg
  if {[catch {jcc_b_placed} e]} { puts "PROBE_$v ERROR $e" } else { puts "PROBE_$v OK" }
}
# (2) non-B card primitives in SLR0
set excl ""
foreach c $::jcc_b_cells { append excl " && NAME !~ \"[get_property NAME $c]/*\"" }
set cl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ \"b225_i/card/*\"$excl && LOC != \"\""]
set isl [dict create]
foreach n $::jcc_b_leaves { dict set isl $n 1 }
set g [dict create]
set n0 0
foreach c $cl {
  set n [get_property NAME $c]
  if {[dict exists $isl $n]} { continue }
  set r [get_property CLOCK_REGION [get_sites -of_objects $c]]
  if {![regexp {^X\d+Y(\d+)$} $r -> y] || $y > 3} { continue }
  incr n0
  set k [join [lrange [split $n /] 0 5] /]
  regsub {_reg.*$|\[.*$} $k {} k
  dict incr g "$k [get_property REF_NAME $c]"
}
puts "PROBE_NONB_SLR0_PRIMS $n0"
foreach {k v} [lsort -stride 2 -index 1 -integer -decreasing $g] { puts "PROBE_NONB $k $v" }
puts "PROBE_DONE"
