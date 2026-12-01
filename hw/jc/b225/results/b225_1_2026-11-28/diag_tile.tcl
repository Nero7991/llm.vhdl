# READ-ONLY diagnosis of a placed-floorplan refusal: one A tile's cells outside its column,
# the HBM ports' sites against the clock-region slice spans, B's sites per column, and the
# placed utilisation by SLR.
#   vivado -mode batch -source diag_tile.tcl -tclargs <placed_refused.dcp> <repo> <tile> <outdir>
open_checkpoint [lindex $argv 0]
source [lindex $argv 1]/hw/jc/a450/a450_pblocks.tcl
set tile [lindex $argv 2]
set out [lindex $argv 3]
report_utilization -slr -file $out/util_slr_placed.rpt
foreach n {14 15 17 18 19 20 21 22 23 24 25} {
  set s [get_sites BLI_HBM_AXI_INTF_X${n}Y0]
  puts "DT_SITE SAXI_$n region [get_property CLOCK_REGION $s] RPM_X [get_property RPM_X $s]"
}
foreach r {X3Y0 X4Y0 X5Y0 X6Y0} {
  set sl [get_sites -quiet -of_objects [get_clock_regions $r] -filter {SITE_TYPE =~ SLICE*}]
  set xs [lsort -integer [get_property RPM_X $sl]]
  puts "DT_REGION $r RPM_X [lindex $xs 0]..[lindex $xs end]"
}
set t [get_cells -hierarchical -regexp -filter "NAME =~ .*/g_split\\.u/fast/g_t\\\[$tile\\\]\\.tile"]
puts "DT_TILE $t"
current_instance $t
set leaf [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE && PRIMITIVE_LEVEL != MACRO && LOC != ""}]
current_instance -quiet
set g [dict create]
foreach c $leaf {
  set r [get_property CLOCK_REGION [get_sites -of_objects $c]]
  set rel [string range [get_property NAME $c] [string length "$t/"] end]
  set k [lindex [split $rel /] 0]; regsub {_reg.*$|\[.*$} $k {} k
  dict incr g "$k $r"
}
dict for {k v} $g { puts "DT_TILE_CELLS $k $v" }
set bs [get_cells -hierarchical -filter {NAME =~ */card/inst/u/gb_split.u_bsplit}]
lassign [a450_pb_regions $bs] h p u
foreach x {0 1 2 3 4 5 6 7} { set s 0; foreach y {0 1 2 3} { if {[dict exists $h X${x}Y$y]} { incr s [dict get $h X${x}Y$y] } }; puts "DT_B_SITES_COL X$x $s" }
puts "DT_DONE"
