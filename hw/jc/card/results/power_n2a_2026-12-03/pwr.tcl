# Idle power split of jccard_n2a (routed DCP), report_power only.  No hardware.
set o /mnt/storage/fk33_builds/idlepwr_n2a
open_checkpoint /mnt/storage/fk33_builds/jccard_n2a/proj/jc_card_routed.dcp
puts "PWR_OPENED"
report_operating_conditions -all -file $o/opcond.rpt
# the clocks we will stop
set wa  u_bd/jcc_i/clk_wiz_a/inst/mmcme4_adv_inst
set w0  u_bd/jcc_i/clk_wiz_0/inst/mmcme4_adv_inst
proc setclk {a b c} {
  # a: aclk_a divisor extra (1 = running), b: bclk, c: clk_core
  global wa w0
  create_generated_clock -name clk_out1_jcc_clk_wiz_a_0 -source [get_pins $wa/CLKIN1] -multiply_by 2 -divide_by $a [get_pins $wa/CLKOUT0]
  create_generated_clock -name clk_out2_jcc_clk_wiz_a_0 -source [get_pins $wa/CLKIN1] -multiply_by 1 -divide_by $b [get_pins $wa/CLKOUT1]
  create_generated_clock -name clk_out3_jcc_clk_wiz_0_0 -source [get_pins $w0/CLKIN1] -multiply_by 5 -divide_by [expr {8 * $c}] [get_pins $w0/CLKOUT2]
  foreach n {clk_out1_jcc_clk_wiz_a_0 clk_out2_jcc_clk_wiz_a_0 clk_out3_jcc_clk_wiz_0_0} {
    puts "PWR_PERIOD $n [get_property PERIOD [get_clocks $n]]"
  }
}
proc rp {tag} {
  global o
  puts "PWR_STAGE $tag"
  report_power -file $o/p_$tag.rpt
  puts "PWR_STAGE_DONE $tag"
}
# HBM primitive power-model properties, for the record
set hb [get_cells -hier -filter {REF_NAME =~ HBM_*STACK_INTF}]
puts "PWR_HBM_CELL $hb [get_property REF_NAME $hb]"
set i 0
foreach c $hb { report_property $c -file $o/hbm_cell_props_$i.rpt; incr i }
# 0. vectorless default, as found
rp default
# 1. idle: every non-clock net at zero toggle, all clocks running
set nets [get_nets -hier -filter {TYPE != GLOBAL_CLOCK}]
puts "PWR_NETS [llength $nets]"
set_switching_activity -toggle_rate 0 -static_probability 0 $nets
rp idle
set S 1000000
setclk $S 1 1 ; rp stop_aclka
setclk 1 $S 1 ; rp stop_bclk
setclk 1 1 $S ; rp stop_core
setclk $S $S $S ; rp stop_all3
# junction temperature sweep at idle with all3 stopped and running
foreach tj {56 79} {
  if {[catch {set_operating_conditions -junction_temp $tj} e]} { puts "PWR_TJ_FAIL $tj $e" } else { rp stop_all3_tj$tj }
}
setclk 1 1 1
foreach tj {56 79} {
  if {[catch {set_operating_conditions -junction_temp $tj} e]} { puts "PWR_TJ_FAIL $tj $e" } else { rp idle_tj$tj }
}
catch {set_operating_conditions -junction_temp auto}
# HBM model: try zero read/write percentages (power-model attributes only)
set hp [list]
foreach p [list_property [lindex $hb 0]] { if {[string match -nocase "*_PERCENT*" $p]} { lappend hp $p } }
puts "PWR_HBM_PCT_PROPS [llength $hp] [lrange $hp 0 5]"
set ok 0
foreach p $hp { if {![catch {set_property $p 0 [lindex $hb 0]} e]} { incr ok } else { puts "PWR_HBM_SETFAIL $p $e"; break } }
puts "PWR_HBM_SET_OK $ok"
if {$ok > 0} { setclk $S $S $S ; rp stop_all3_hbm0 ; setclk 1 1 1 ; rp idle_hbm0 }
puts "PWR_DONE"
