# READ-ONLY on full_400's routed.dcp: the three CDC-14 crossings j_layer -> lbase_* DSPs.
# Are the endpoints DSP input registers (AREG/BREG) on bclk, absorbing a bclk copy of the
# layer register, and are the paths under the jobvals max-delay bound with positive slack?
open_checkpoint [lindex $argv 0]
set bs b225_i/card/inst/u/gb_split.u_bsplit
foreach d {gsplit1.lbase_k_reg gsplit1.lbase_m1 gsplit1.lbase_m_reg} {
  set c [get_cells -quiet -hierarchical -filter "NAME =~ $bs/u_state/$d*" ]
  foreach x $c {
    if {[get_property IS_PRIMITIVE $x]} {
      set k ""
      foreach p {REF_NAME AREG BREG ACASCREG BCASCREG A_INPUT B_INPUT} { catch { append k " $p=[get_property $p $x]" } }
      puts "DC14_CELL $x$k"
    }
  }
}
foreach d {gsplit1.lbase_k_reg gsplit1.lbase_m1 gsplit1.lbase_m_reg} {
  set p [get_timing_paths -quiet -from [get_cells $bs/j_layer_reg*] -to [get_cells -quiet -hierarchical -filter "NAME =~ $bs/u_state/$d*"] -max_paths 1 -nworst 1]
  if {[llength $p] == 0} { puts "DC14_PATH $d none"; continue }
  puts "DC14_PATH $d slack [get_property SLACK $p] req [get_property REQUIREMENT $p] exception [get_property EXCEPTION $p] start [get_property STARTPOINT_PIN $p] end [get_property ENDPOINT_PIN $p] endclk [get_property ENDPOINT_CLOCK $p]"
}
set bl [get_cells -quiet $bs/bj_layer_reg*]
puts "DC14_BJ_LAYER cells [llength $bl]"
foreach x $bl { puts "DC14_BJ $x loads [llength [get_cells -quiet -of_objects [get_pins -quiet -leaf -filter {DIRECTION == IN} -of_objects [get_nets -of_objects [get_pins $x/Q]]]]]" }
set wp [get_timing_paths -to [get_clocks clk_out2_b225_clk_wiz_a_0] -max_paths 3 -nworst 1]
foreach p $wp { puts "DC14_WBCLK slack [get_property SLACK $p] levels [get_property LOGIC_LEVELS $p] start [get_property STARTPOINT_PIN $p] end [get_property ENDPOINT_PIN $p]" }
foreach pat {*u_scal*} {
  set p [get_timing_paths -quiet -through [get_cells -quiet -hierarchical -filter "NAME =~ $bs/u_gdn/u_scal/*"] -to [get_clocks clk_out2_b225_clk_wiz_a_0] -max_paths 1]
  if {[llength $p]} { puts "DC14_USCAL slack [get_property SLACK $p] levels [get_property LOGIC_LEVELS $p] start [get_property STARTPOINT_PIN $p] end [get_property ENDPOINT_PIN $p]" }
}
puts "DC14_DONE"
