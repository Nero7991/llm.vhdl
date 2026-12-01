# READ-ONLY diagnosis of b225_3_2026-11-28/full2's refusal (non-B card in SLR0 0.0553): the
# non-B card primitives placed in SLR0 (B, gnmx and the hoisted cells excluded, as
# jcc_b_placed does), grouped by hierarchy and REF_NAME, with their region and how many of
# each group's signal-net neighbours are inside B.
#   vivado -mode batch -source diag_nonb_full2.tcl -tclargs <placed_refused.dcp> <repo>
open_checkpoint [lindex $argv 0]
set repo [lindex $argv 1]
source $repo/hw/jc/a450/a450_pblocks.tcl
source $repo/hw/jc/card/jccard_bplace.tcl
set ::a450_bd b225_i
set ::jcc_b_levers 1
set bc [jcc_b_cells]
lassign [jcc_b_leaf_objects $::jcc_b_leaves] lvo nrm
set isl [dict create]
foreach c $lvo { dict set isl [get_property NAME $c] 1 }
set excl ""
foreach c $bc { append excl " && NAME !~ \"[get_property NAME $c]/*\"" }
set cl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ \"b225_i/card/*\"$excl && LOC != \"\""]
set g [dict create]; set gr [dict create]; set gb [dict create]; set go [dict create]
set n0 0
foreach c $cl {
  set n [get_property NAME $c]
  if {[dict exists $isl $n]} { continue }
  set r [get_property CLOCK_REGION [get_sites -of_objects $c]]
  if {![regexp {^X\d+Y(\d+)$} $r -> y] || $y > 3} { continue }
  incr n0
  set k [join [lrange [split $n /] 0 5] /]
  regsub {_reg.*$|\[.*$|_i_\d+.*$} $k {} k
  set k "$k [get_property REF_NAME $c]"
  dict incr g $k
  dict lappend gr $k $r
  foreach net [get_nets -quiet -of_objects [get_pins -quiet -of_objects $c] -filter {TYPE == SIGNAL}] {
    foreach o [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $net]] {
      set on [get_property NAME $o]
      if {$on eq $n} { continue }
      if {[string match "b225_i/card/inst/u/gb_split.u_bsplit/*" $on] || [dict exists $isl $on]} { dict incr gb $k } else { dict incr go $k }
    }
  }
}
puts "DN_NONB_SLR0_PRIMS $n0 removed_by_opt $nrm"
foreach k [dict keys $g] {
  set nb [expr {[dict exists $gb $k] ? [dict get $gb $k] : 0}]
  set no [expr {[dict exists $go $k] ? [dict get $go $k] : 0}]
  puts "DN_NONB $k prims [dict get $g $k] regions {[lsort -unique [dict get $gr $k]]} nbr_in_B $nb nbr_other $no"
}
puts "DN_DONE"
