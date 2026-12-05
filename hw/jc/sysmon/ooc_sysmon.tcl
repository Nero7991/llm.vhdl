# hw/jc/sysmon/ooc_sysmon.tcl -- OOC synthesis, placement and routing of the fabric SYSMON
# readout (2026-12-03): hw/jc/sysmon/rtl/jc_sysmon_ooc.vhd (rtl/jc_sysmon_win.vhd + the two
# SYSMONE4s) on the card's part at clk_core. NO HARDWARE: synth/place/route and report_* only.
#
#   OOC_OUT=<dir> [OOC_MHZ=200] vivado -mode batch -nojournal -source hw/jc/sysmon/ooc_sysmon.tcl
#
# Anchored lines: OOCSM_CENSUS <stage> SYSMONE4=<n> ..., OOCSM_LOC <cell> <site>, OOCSM_WNS
# <ns> (routed), OOCSM_PASS / OOCSM_FAIL <why>. PASS needs, after route: exactly two SYSMONE4,
# u_sm0 on SYSMONE4_X0Y0 and u_sm1 on SYSMONE4_X0Y1 (the card XDC's sites), routing complete,
# WNS >= 0 and WHS >= 0 at OOC_MHZ. The 200 MHz clock goes to the SYSMONs' DCLK as in the card.
set here [file normalize [file dirname [info script]]]
set repo [file normalize [file join $here .. .. ..]]
set out  $::env(OOC_OUT)
set mhz  [expr {[info exists ::env(OOC_MHZ)] ? $::env(OOC_MHZ) : 200}]
set part xcvu35p-fsvh2104-2L-e
file mkdir $out
proc fail {m} { puts "OOCSM_FAIL $m"; exit 1 }
proc census {stage} {
  set c [get_cells -quiet -hierarchical -filter {REF_NAME == SYSMONE4}]
  puts "OOCSM_CENSUS $stage SYSMONE4=[llength $c] [lsort $c]"
  return $c
}
puts "OOCSM_BEGIN part=$part mhz=$mhz repo=$repo"
read_vhdl -vhdl2008 [file join $repo rtl jc_sysmon_win.vhd]
read_vhdl [file join $repo hw jc sysmon rtl jc_sysmon_prim.vhd]
read_vhdl [file join $repo hw jc sysmon rtl jc_sysmon_ooc.vhd]
if {[catch {synth_design -mode out_of_context -top jc_sysmon_ooc -part $part -generic CLK_MHZ=$mhz} e]} { fail "synth: $e" }
set c [census synth]
if {[llength $c] != 2} { fail "synth: [llength $c] SYSMONE4 cells, not 2" }
create_clock -name clk -period [format %.3f [expr {1000.0 / $mhz}]] [get_ports clk]
set_property LOC SYSMONE4_X0Y0 [get_cells -hier -filter {NAME =~ *u_sm0 && REF_NAME == SYSMONE4}]
set_property LOC SYSMONE4_X0Y1 [get_cells -hier -filter {NAME =~ *u_sm1 && REF_NAME == SYSMONE4}]
report_utilization -file $out/util_synth.rpt
opt_design
census opt
place_design
route_design
census routed
foreach {inst site} {u_sm0 SYSMONE4_X0Y0 u_sm1 SYSMONE4_X0Y1} {
  set cl [get_cells -hier -filter "NAME =~ *$inst && REF_NAME == SYSMONE4"]
  set got [get_property LOC $cl]
  puts "OOCSM_LOC $cl $got SLR=[get_slrs -of_objects [get_sites $got]]"
  if {$got ne $site} { fail "$inst on $got, not $site" }
}
report_utilization -file $out/util_routed.rpt
report_timing_summary -max_paths 20 -file $out/timing_routed.rpt
report_route_status -file $out/route_status.rpt
set rs [report_route_status -return_string]
if {![regexp {nets with routing errors[ .]*:\s*(\d+)} $rs -> nerr] || $nerr != 0} { fail "route status: errors ([expr {[info exists nerr] ? $nerr : {unparsed}}])" }
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "OOCSM_WNS $wns"
puts "OOCSM_WHS $whs"
report_timing -max_paths 5 -nworst 1 -file $out/worst_paths.rpt
write_checkpoint -force $out/jc_sysmon_ooc_routed.dcp
if {$wns eq "" || $wns < 0} { fail "WNS $wns" }
if {$whs eq "" || $whs < 0} { fail "WHS $whs" }
puts "OOCSM_PASS"
