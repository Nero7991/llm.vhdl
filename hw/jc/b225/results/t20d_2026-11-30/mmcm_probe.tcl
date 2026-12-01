# READ-ONLY, no hardware: clk_wiz 6.0 MMCM parameters for 200 MHz in -> 400/200 and 450/225
create_project -in_memory -part xcvu35p-fsvh2104-2L-e
create_bd_design p
foreach {a b} {400.000 200.000 450.000 225.000} {
  set c [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 cw_[expr {int($a)}]]
  set_property -dict [list CONFIG.PRIM_IN_FREQ.VALUE_SRC USER] $c
  set_property -dict [list CONFIG.PRIM_SOURCE {Global_buffer} CONFIG.PRIM_IN_FREQ {200.000} CONFIG.USE_RESET {false} \
    CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ $a \
    CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ $b] $c
  set l {}
  foreach k {PRIMITIVE MMCM_DIVCLK_DIVIDE MMCM_CLKFBOUT_MULT_F MMCM_CLKOUT0_DIVIDE_F MMCM_CLKOUT1_DIVIDE CLKOUT1_REQUESTED_OUT_FREQ CLKOUT2_REQUESTED_OUT_FREQ CLKOUT1_JITTER CLKOUT2_JITTER} {
    lappend l $k [get_property CONFIG.$k $c]
  }
  puts "MMCMP $a/$b $l"
}
puts "MMCMP_DONE"
