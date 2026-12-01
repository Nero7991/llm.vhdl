# READ-ONLY: report_cdc on full_400's routed checkpoint, scanned with the allowed list with and
# without job_layer_lbase_dsp (coordinator ruling 2026-11-30).  No hardware.
#   vivado -mode batch -source cdc_rescan_full_400.tcl -tclargs <routed.dcp> <repo> <outdir>
open_checkpoint [lindex $argv 0]
set repo [lindex $argv 1]
set out [lindex $argv 2]
source $repo/hw/jc/a450/a450_cdc.tcl
source $repo/hw/jc/b225/b225_cdc.tcl
set tc [regsub {/back/go_r_reg/C$} [get_pins -hierarchical -filter {NAME =~ */g_split.u/back/go_r_reg/C}] {}]
set bd [regsub {/top/inst/a/g_split\.u$} $tc {}]
set ::a450_bd $bd
set stub [get_cells -hierarchical -filter {NAME =~ */top/*/stub}]
set bs [get_cells -hierarchical -filter {NAME =~ */card/inst/u/gb_split.u_bsplit}]
puts "CRS_CELLS bd $bd tcore $tc stub $stub bsplit $bs"
report_cdc -details -file $out/cdc_rescan.rpt
set fh [open $out/cdc_rescan.rpt]; set ct [read $fh]; close $fh
set all [concat [a450_cdc_rules $tc $stub] [a450_cdc_ip_rules $bd] [b225_cdc_rules $bs $bd]]
# Vivado's Tcl 8.5 has no lmap
set wo {}
foreach r $all { if {[lindex $r 0] ne "job_layer_lbase_dsp"} { lappend wo $r } }
foreach {tag rules} [list with $all without $wo] {
  lassign [a450_cdc_scan $ct $rules] nsum nrows bad hits
  foreach lab {job_layer job_layer_lbase_dsp static_state_base static_state_base_lb} {
    puts "CRS_$tag RULE $lab [expr {[dict exists $hits $lab] ? [dict get $hits $lab] : 0}]"
  }
  foreach b $bad { puts "CRS_$tag UNLISTED $b" }
  puts "CRS_$tag flagged_summary $nsum flagged_rows $nrows CDC_UNEXPECTED [llength $bad] verdict_failures [llength [a450_cdc_verdict $nsum $nrows $bad $hits]]"
}
puts "CRS_DONE"
