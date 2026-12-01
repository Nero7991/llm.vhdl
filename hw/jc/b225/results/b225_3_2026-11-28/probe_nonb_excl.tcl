# READ-ONLY probe on full2's placed_refused.dcp: jcc_b_placed with no exclusion (the card's
# call) and with the gate's bstub exclusion.  Writes nothing (write_checkpoint stubbed).
open_checkpoint [lindex $argv 0]
set repo [lindex $argv 1]
source $repo/hw/jc/a450/a450_pblocks.tcl
source $repo/hw/jc/card/jccard_bplace.tcl
set ::a450_bd b225_i
set ::bd /nonexistent
set ::jcc_b_levers 1
set ::JCCB_MIN_IN 0.80
set ::JCCB_NONB_SLR0_MAX 0.01
proc jcc_fail {m} { puts "PROBE_JCC_FAIL $m" }
proc write_checkpoint {args} { puts "PROBE_SKIP write_checkpoint" }
set ::jcc_b_region CLOCKREGION_X0Y0:CLOCKREGION_X7Y3
set ::jcc_b_cells [jcc_b_cells]
puts "PROBE_CASE default"
jcc_b_placed
puts "PROBE_CASE gate"
jcc_b_placed [list "b225_i/card/inst/u/bstub"]
puts "PROBE_DONE"
