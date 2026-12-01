open_checkpoint /mnt/storage/fk33_builds/b225_3_2026-11-26/full/proj/placed_refused.dcp
report_utilization -slr -file /mnt/storage/fk33_builds/b225_3_2026-11-26/placed_util/util_slr_placed.rpt
report_utilization -file /mnt/storage/fk33_builds/b225_3_2026-11-26/placed_util/util_placed.rpt
set bs [get_cells -hierarchical -filter {NAME =~ */card/inst/u/gb_split.u_bsplit}]
report_utilization -cells $bs -file /mnt/storage/fk33_builds/b225_3_2026-11-26/placed_util/util_b_placed.rpt
source /mnt/storage/fk33_builds/b225_3_2026-11-26/full/src/hw/jc/a450/a450_pblocks.tcl
set tot 0; set in 0
lassign [a450_pb_regions $bs] h p u
dict for {r k} $h { incr tot $k; if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} { incr in $k } }
puts "PU_B primitives $p unplaced $u sites $tot slr0 $in share [format %.3f [expr {double($in)/$tot}]]"
puts "PU_B_REGIONS $h"
foreach c {d_cdc d_rs} {
  lassign [a450_pb_regions [get_cells b225_i/$c]] h p u
  puts "PU_IP $c $h"
}
puts "PU_DONE"
