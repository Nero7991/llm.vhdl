# READ-ONLY diagnosis of the full_iphard3 refusal (tile 22 in_column 0.704 < 0.80).
open_checkpoint [lindex $argv 0]
source [lindex $argv 1]/hw/jc/a450/a450_pblocks.tcl
# where the HBM ports of the X5/X6 boundary sit
foreach n {20 21 22 23 24 25 26 27 28 29} {
  set s [get_sites BLI_HBM_AXI_INTF_X${n}Y0]
  puts "D3_SITE SAXI_$n region [get_property CLOCK_REGION $s] RPM_X [get_property RPM_X $s]"
}
foreach r {X5Y0 X6Y0} {
  set cr [get_clock_regions $r]
  set sl [get_sites -quiet -of_objects $cr -filter {SITE_TYPE =~ SLICE*}]
  set xs [lsort -integer [get_property RPM_X $sl]]
  puts "D3_REGION $r slices [llength $sl] RPM_X [lindex $xs 0]..[lindex $xs end]"
}
# tile 22's cells outside X5, by sub-hierarchy
set t [get_cells -hierarchical -filter {NAME =~ "*/g_split.u/fast/g_t[22].tile"}]
if {[llength $t] != 1} { set t [get_cells -hierarchical -regexp -filter {NAME =~ .*/g_split\.u/fast/g_t\[22\]\.tile}] }
puts "D3_TILE $t"
current_instance $t
set leaf [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE && PRIMITIVE_LEVEL != MACRO && LOC != ""}]
current_instance -quiet
set g [dict create]
foreach c $leaf {
  set r [get_property CLOCK_REGION [get_sites -of_objects $c]]
  if {[string match X5* $r]} continue
  set rel [string range [get_property NAME $c] [string length "$t/"] end]
  dict incr g "[lindex [split $rel /] 0] $r [get_property REF_NAME $c]"
}
dict for {k v} $g { puts "D3_TILE22_OUT $k $v" }
# occupancy of the two columns, and who is there
foreach pb {pb_a450_x5 pb_a450_x6 pb_a450_ip_x7} {
  set u [report_utilization -pblocks $pb -return_string]
  if {[regexp {\| CLB\s+\|\s+(\d+)\s+\|\s+\d+\s+\|\s+\d+\s+\|\s+(\d+)\s+\|\s+([0-9.]+)} $u -> a b c]} { puts "D3_PBUTIL $pb CLB used $a avail $b pct $c" } else { puts "D3_PBUTIL $pb (unparsed)" }
}
set bs [get_cells -hierarchical -filter {NAME =~ */card/inst/u/gb_split.u_bsplit}]
lassign [a450_pb_regions $bs] h p u
foreach r {X5Y0 X5Y1 X5Y2 X5Y3 X6Y0 X6Y1 X6Y2 X6Y3} { puts "D3_B_SITES $r [expr {[dict exists $h $r] ? [dict get $h $r] : 0}]" }
puts "D3_DONE"
