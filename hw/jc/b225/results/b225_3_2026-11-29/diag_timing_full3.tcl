# READ-ONLY census of the routed failing setup endpoints of b225_3_2026-11-29/full3, per clock:
# endpoint hierarchy (first levels under the BD cell) with count and worst slack; and for
# aclk_a, the SLR of start and end cells.  Writes nothing.
#   vivado -mode batch -source diag_timing_full3.tcl -tclargs <routed.dcp>
open_checkpoint [lindex $argv 0]
proc key {n} {
  set p [split $n /]
  if {[string match "b225_i/top/inst/a/g_split.u/fast/*" $n]} { set k [join [lrange $p 0 7] /] } \
  elseif {[string match "b225_i/card/inst/u/gb_split.u_bsplit/*" $n]} { set k [join [lrange $p 0 7] /] } \
  else { set k [join [lrange $p 0 4] /] }
  regsub {_reg.*$|\[\d+\]\[.*$} $k {} k
  regsub {g_t\[\d+\]} $k {g_t[*]} k
  return $k
}
foreach {tag clk} {ACLK clk_out1_b225_clk_wiz_a_0 BCLK clk_out2_b225_clk_wiz_a_0} {
  set ps [get_timing_paths -setup -to [get_clocks $clk] -max_paths 40000 -nworst 1 -slack_lesser_than 0 -unique_pins]
  set n [dict create]; set w [dict create]; set gs [dict create]; set ge [dict create]
  set xs 0
  foreach p $ps {
    set e [get_property NAME [get_cells -of_objects [get_property ENDPOINT_PIN $p]]]
    set s [get_property SLACK $p]
    set k "[get_property NAME [get_property STARTPOINT_CLOCK $p]] [key $e]"
    dict incr n $k
    if {![dict exists $w $k] || $s < [dict get $w $k]} { dict set w $k $s }
    if {$tag eq "ACLK" && [regexp {g_t\[(\d+)\]\.tile} $e -> t]} { dict incr gs $t }
    if {$tag eq "ACLK" && [regexp {g_t\[(\d+)\]\.tile} $e -> t] && $s < -0.2} { dict incr ge $t }
  }
  puts "DTM_$tag paths [llength $ps]"
  foreach k [dict keys $n] { puts "DTM_$tag [dict get $n $k] worst [format %.3f [dict get $w $k]] $k" }
  foreach t [lsort -integer [dict keys $gs]] { puts "DTM_ACLK_TILE $t failing [dict get $gs $t] below_m0.2 [expr {[dict exists $ge $t] ? [dict get $ge $t] : 0}]" }
}
puts "DTM_DONE"
