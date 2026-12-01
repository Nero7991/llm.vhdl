# READ-ONLY follow-up to diag_nonb_slr0.tcl: list every primitive under b225_i/card that is
# NOT under card/inst (cells the card OOC netlist names at card level), and gnmx placement.
open_checkpoint [lindex $argv 0]
foreach c [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE && NAME =~ "b225_i/card/*" && NAME !~ "b225_i/card/inst/*"}] {
  set st [get_sites -quiet -of_objects $c]
  puts "DIAG_OUTSIDE_INST [get_property REF_NAME $c] [expr {$st eq "" ? "-" : [get_property CLOCK_REGION [lindex $st 0]]}] [get_property NAME $c]"
}
set gx [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE && NAME =~ "b225_i/card/inst/u/gnmx.*"}]
set r0 0; set r1 0
foreach c $gx { set st [get_sites -quiet -of_objects $c]; if {$st eq ""} continue; set r [get_property CLOCK_REGION [lindex $st 0]]; if {[regexp {Y(\d+)$} $r -> y] && $y <= 3} {incr r0} else {incr r1} }
puts "DIAG_GNMX primitives [llength $gx] cells_slr0 $r0 cells_slr1 $r1"
set aside [get_cells -quiet -hierarchical -filter {IS_SEQUENTIAL && NAME =~ "b225_i/card/inst/u/gnmx.*"}]
set ac 0; set cc 0
foreach c $aside { set k [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $c -filter {IS_CLOCK}]]; if {[string match *clk_wiz_a* $k]} {incr ac} else {incr cc} }
puts "DIAG_GNMX_SEQ aclk $ac other $cc"
puts "DIAG2_DONE"
