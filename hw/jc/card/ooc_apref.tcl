# hw/jc/card/ooc_apref.tcl -- lever 2 (A front-end prefetch, docs/2026-12-10_a-prefetch.md): the
# JC card's A engine cell (fk33_engine, the BD's `eng`) out of context, SYNTHESIS ONLY, at the
# card's two clocks, for DESC_PREFETCH false (the control) or true.  An AREA row: no
# opt/place/route, so nothing here is a timing result (CLAUDE.md: no WNS before route_design).
# The post-synthesis logic levels it prints are structure, for ranking where the lever's new
# paths sit, not slack.  Vivado synthesis only: nothing here opens a hardware target.
#
#   vivado -mode batch -nojournal -notrace -log <out>/<arm>.log -source ooc_apref.tcl \
#     -tclargs <tree> <out> <off|apf> -nonce <v> [-core_ns 8.0] [-aclk_ns 2.5]
#
# THE CONFIGURATION is hw/jc/card/ooc_ah_shape.tcl's (the card's `eng`: CB_STYLE distributed,
# USE_XEXP_PORT, A_TILED, A_CLK_SPLIT, A_X_WIDE, FAST_POP false) with SHAPE_FAST true (JC_AH_LEVERS,
# which JC_APREF_LEVERS requires) and DESC_PREFETCH per arm.
#
# Sentinels (anchored):
#   ^APREF_NONCE <v>, ^APREF_ARM <arm> DESC_PREFETCH <bool>
#   ^APREF_SYNTH_DONE
#   ^APREF_UTIL LUT <n> FF <n> RAMB36 <n> RAMB18 <n> DSP <n>
#   ^APREF_CELLS <name> <n>       registers of the lever's state, by RTL name (0 when not built)
#   ^APREF_LEVELS <to> <n> START <pin> END <pin>   worst post-synthesis setup path into <to>
#   ^APREF_DONE
# Gate on APREF_DONE, never on the exit code.

proc ap_fail {m} { puts "APREF_FAIL $m"; exit 1 }
set src [file normalize [lindex $argv 0]]
set out [file normalize [lindex $argv 1]]
set arm [lindex $argv 2]
set ni [lsearch -exact $argv -nonce]
if {$ni < 0} { ap_fail "no -nonce" }
puts "APREF_NONCE [lindex $argv [expr {$ni + 1}]]"
proc argval {name def} {
  global argv
  set i [lsearch -exact $argv $name]
  return [expr {$i < 0 ? $def : [lindex $argv [expr {$i + 1}]]}]
}
set core_ns [argval -core_ns 8.0]
set aclk_ns [argval -aclk_ns 2.5]
if {$arm eq "off"} { set apf false } elseif {$arm eq "apf"} { set apf true } else { ap_fail "arm '$arm'" }
puts "APREF_ARM $arm DESC_PREFETCH $apf core_ns $core_ns aclk_ns $aclk_ns"
set part xcvu35p-fsvh2104-2L-e
file mkdir $out
set_param general.maxThreads 8

set SRCS {
  rtl/util_pkg.vhd rtl/async_fifo.vhd rtl/axi_rd_fsm.vhd rtl/stream_fifo.vhd
  rtl/axi_rd_port.vhd rtl/weight_streamer.vhd rtl/act_mem_striped.vhd rtl/mv4i_arith_pkg.vhd
  rtl/matvec_core.vhd rtl/matvec_int4.vhd rtl/mv_tsync.vhd rtl/act_mem_dp.vhd
  rtl/matvec_int4_desc_pkg.vhd rtl/a_util_ctr.vhd rtl/shape_search.vhd
  rtl/matvec_int4_desc_axi.vhd rtl/mv_back.vhd rtl/mv_rdfsm.vhd rtl/mv_rdport.vhd
  rtl/mv_dist.vhd rtl/mv_xbcast.vhd rtl/mv_lfifo.vhd rtl/mv_tile.vhd rtl/mv_rlink.vhd
  rtl/mv_rchain.vhd rtl/mv_afast.vhd rtl/mv_rcross.vhd rtl/mv4i_tcore.vhd rtl/mv4i_tiled.vhd
}
create_project -in_memory -part $part
foreach f $SRCS {
  if {![file exists $src/$f]} { ap_fail "missing $src/$f" }
  read_vhdl -vhdl2008 $src/$f
}
read_vhdl $src/hw/fk33/rtl/fk33_engine.vhd

set x [file join $out ${arm}_clocks.xdc]
set fh [open $x w]
puts $fh "create_clock -name core_clk -period $core_ns \[get_ports core_clk\]"
puts $fh "create_clock -name hbm_aclk -period $aclk_ns \[get_ports hbm_aclk\]"
puts $fh "set_clock_groups -asynchronous -group core_clk -group hbm_aclk"
close $fh
read_xdc -mode out_of_context $x

synth_design -top fk33_engine -part $part -mode out_of_context \
  -generic CB_STYLE=distributed -generic USE_XEXP_PORT=true -generic A_TILED=true \
  -generic A_CLK_SPLIT=true -generic A_X_WIDE=true -generic FAST_POP=false \
  -generic SHAPE_FAST=true -generic DESC_PREFETCH=$apf
puts "APREF_SYNTH_DONE"
catch {report_utilization -file $out/${arm}_util_synth.rpt}
set u [report_utilization -return_string]
set r {}
foreach {k pat} {LUT {CLB LUTs\*?} FF {CLB Registers} RAMB36 {RAMB36/FIFO\*?} RAMB18 {RAMB18} DSP {DSPs}} {
  if {[regexp "\\|\\s*${pat}\\s*\\|\\s*(\[0-9.\]+)" $u -> v]} { lappend r $k [expr {int($v)}] } else { lappend r $k NA }
}
puts "APREF_UTIL [join $r { }]"
foreach nm {dws_reg dw_reg pf_tag_reg cb_last_reg d_base_q_reg dptr_reg} {
  set c [get_cells -quiet -hier -filter "NAME =~ *eng/${nm}* && IS_SEQUENTIAL"]
  puts "APREF_CELLS $nm [llength $c]"
}
foreach to {dw_reg st_reg d_base_q_reg dptr_reg pf_valid_reg} {
  set e [get_cells -quiet -hier -filter "NAME =~ *eng/${to}* && IS_SEQUENTIAL"]
  if {[llength $e] == 0} { puts "APREF_LEVELS $to none"; continue }
  if {[catch {
    set p [get_timing_paths -quiet -setup -max_paths 1 -to $e]
    puts "APREF_LEVELS $to [get_property LOGIC_LEVELS $p] START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
  } err]} { puts "APREF_LEVELS $to ERROR $err" }
}
puts "APREF_DONE"
