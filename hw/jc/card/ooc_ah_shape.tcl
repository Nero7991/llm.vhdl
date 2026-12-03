# hw/jc/card/ooc_ah_shape.tcl -- N1's shape-check hoist (SHAPE_FAST, plan
# docs/superpowers/plans/2026-12-02-jc-n1-levers.md, Vivado row 3): the JC card's A engine
# cell (fk33_engine, the BD's `eng`) out of context, synthesis THEN opt/place/phys_opt/
# ROUTE in this process, at the card's two clocks, for SHAPE_FAST false (the control) or
# true.  Vivado synthesis and implementation only: nothing here opens a hardware target.
#
#   vivado -mode batch -nojournal -notrace -log <out>/<arm>.log -source ooc_ah_shape.tcl \
#     -tclargs <tree> <out> <off|shf> -nonce <v> [-core_ns 8.0] [-aclk_ns 2.5]
#
# THE CONFIGURATION is the card's `eng` (jccard_normw1: jcc_eng_0_synth_1 `Parameter ...
# bound to` lines and jc_card_bd.tcl): CB_STYLE distributed, USE_XEXP_PORT, A_TILED,
# A_CLK_SPLIT, A_X_WIDE true, FAST_POP false (the levers patch's default, read back by the
# BD), the rest fk33_engine's constants.  shape_search runs on s_axi_aclk = core_clk
# (matvec_int4_desc_axi gshf), so its paths are core_clk paths: clk_core is 125 MHz on the
# card (8.0 ns); hbm_aclk is aclk_a (400 MHz, 2.5 ns).  The two are asynchronous on the card
# (separate MMCM outputs) and are grouped so here; the tiled A's CDC is not this row's.
#
# Sentinels (anchored):
#   ^AHSHAPE_NONCE <v>, ^AHSHAPE_ARM <arm> SHAPE_FAST <bool> core_ns <n> aclk_ns <n>
#   ^AHSHAPE_SYNTH_DONE
#   ^AHSHAPE_ROUTE status <fully routed|...> unrouted_nets <n>
#   ^AHSHAPE_WNS <clock> <ns> WHS <ns> FAILING <n>     per clock, ROUTED
#   ^AHSHAPE_SS cells <n> WNS <ns> DATAPATH <ns> LEVELS <n> START <pin> END <pin>
#       the worst routed setup path through any shape_search cell (cells 0: none built)
#   ^AHSHAPE_UTIL LUT <n> FF <n> RAMB36 <n> RAMB18 <n> DSP <n>
#   ^AHSHAPE_DONE
# Gate on AHSHAPE_DONE, never on the exit code.

proc ah_fail {m} { puts "AHSHAPE_FAIL $m"; exit 1 }
set src [file normalize [lindex $argv 0]]
set out [file normalize [lindex $argv 1]]
set arm [lindex $argv 2]
set ni [lsearch -exact $argv -nonce]
if {$ni < 0} { ah_fail "no -nonce" }
puts "AHSHAPE_NONCE [lindex $argv [expr {$ni + 1}]]"
proc argval {name def} {
  global argv
  set i [lsearch -exact $argv $name]
  return [expr {$i < 0 ? $def : [lindex $argv [expr {$i + 1}]]}]
}
set core_ns [argval -core_ns 8.0]
set aclk_ns [argval -aclk_ns 2.5]
if {$arm eq "off"} { set shf false } elseif {$arm eq "shf"} { set shf true } else { ah_fail "arm '$arm'" }
puts "AHSHAPE_ARM $arm SHAPE_FAST $shf core_ns $core_ns aclk_ns $aclk_ns"
set part xcvu35p-fsvh2104-2L-e
file mkdir $out
set_param general.maxThreads 8

# jccard_normw1's jcc_eng_0 synthesis source list in its order, plus rtl/shape_search.vhd
# (N1: matvec_int4_desc_axi's component; read whatever the arm, as the card build does)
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
  if {![file exists $src/$f]} { ah_fail "missing $src/$f" }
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
  -generic SHAPE_FAST=$shf
puts "AHSHAPE_SYNTH_DONE"
opt_design
place_design
phys_opt_design
route_design
write_checkpoint -force $out/${arm}_routed.dcp

catch {report_timing_summary -max_paths 20 -file $out/${arm}_timing_routed.rpt}
catch {report_utilization -file $out/${arm}_util_routed.rpt}
catch {report_route_status -file $out/${arm}_route_status.rpt}
set rs [report_route_status -return_string]
set st [expr {[regexp {fully routed} $rs] ? "fully_routed" : "NOT_fully_routed"}]
set unr [llength [get_nets -quiet -hier -filter {ROUTE_STATUS == UNROUTED || ROUTE_STATUS == CONFLICTS}]]
puts "AHSHAPE_ROUTE status $st unrouted_nets $unr"
foreach c {core_clk hbm_aclk} {
  if {[catch {
    set p [get_timing_paths -quiet -setup -max_paths 1 -group $c]
    set h [get_timing_paths -quiet -hold -max_paths 1 -group $c]
    set nf [llength [get_timing_paths -quiet -setup -max_paths 100000 -slack_lesser_than 0 -group $c]]
    puts "AHSHAPE_WNS $c [get_property SLACK $p] WHS [get_property SLACK $h] FAILING $nf"
  } e]} { puts "AHSHAPE_WNS $c ERROR $e" }
}
set ss [get_cells -quiet -hier -filter {NAME =~ *u_ssr* || NAME =~ *u_ssc*}]
if {[llength $ss] == 0} {
  puts "AHSHAPE_SS cells 0"
} elseif {[catch {
  set p [get_timing_paths -quiet -setup -max_paths 1 -through $ss]
  puts "AHSHAPE_SS cells [llength $ss] WNS [get_property SLACK $p] DATAPATH [get_property DATAPATH_DELAY $p] LEVELS [get_property LOGIC_LEVELS $p] START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
} e]} { puts "AHSHAPE_SS cells [llength $ss] ERROR $e" }
set u [report_utilization -return_string]
set r {}
foreach {k pat} {LUT {CLB LUTs\*?} FF {CLB Registers} RAMB36 {RAMB36/FIFO\*?} RAMB18 {RAMB18} DSP {DSPs}} {
  if {[regexp "\\|\\s*${pat}\\s*\\|\\s*(\[0-9.\]+)" $u -> v]} { lappend r $k [expr {int($v)}] } else { lappend r $k NA }
}
puts "AHSHAPE_UTIL [join $r { }]"
puts "AHSHAPE_DONE"
