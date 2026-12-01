# READ-ONLY: run the extended jcc_b_cells (rulings (a) and (c)) on full_iphard2 placed_refused.dcp
# from the repository root; prints the groups it adds to pb_b_slr0.
open_checkpoint [lindex $argv 0]
proc jcc_fail {m} { puts "JCCFAIL $m"; exit 1 }
source hw/jc/a450/a450_pblocks.tcl
source hw/jc/card/jccard_bplace.tcl
set ::a450_bd b225_i
set ::jcc_b_levers 1
set cells [jcc_b_cells]
puts "CHECK hier {$cells} leaves [llength $::jcc_b_leaves]"
set refs {}
foreach c $::jcc_b_leaves { dict incr refs "[get_property REF_NAME $c] [lindex [split [get_property NAME $c] /] 2]" }
dict for {k v} $refs { puts "CHECK_LEAF $k $v" }
puts "CHECK_DONE"
