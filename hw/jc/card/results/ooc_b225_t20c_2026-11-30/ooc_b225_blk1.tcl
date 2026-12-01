# hw/jc/card/ooc_b225.tcl -- Task 19 (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md,
# spec 3.5's OOC rows): routed out-of-context runs of `gdn_block` at one engine and at NB
# engines at 225 MHz, and of the mantissa mover (`gdn_state_axi`) at 450 MHz, on
# xcvu35p-fsvh2104-2L-e.  Synthesis and implementation only: no project kept on disk after
# this script exits (`-in_memory`), no block design, no HBM IP, no hardware access of any
# kind.
#
#   vivado -mode batch -nojournal -notrace -log <outdir>/ooc_b225.log \
#     -source hw/jc/card/ooc_b225.tcl -tclargs <repo> <outdir> -nonce <value>
#
# Three runs, serial, each the full `synth_design -mode out_of_context` / `opt_design` /
# `place_design` / `phys_opt_design` / `route_design` flow with the a450 gate's explore
# directives (hw/jc/a450/build_a450.tcl's `-directives explore` branch, verbatim:
# `opt_design -directive ExploreWithRemap`, `place_design -directive ExtraTimingOpt`,
# `phys_opt_design -directive AggressiveExplore`, `route_design -directive
# AggressiveExplore`, `phys_opt_design -directive AggressiveExplore` again), one clock
# constraint on the cell's own `clk` port, and `report_timing_summary` after route:
#
#   run    top            generics                                   clock
#   blk1   gdn_block      hw/jc/card/b27_generics.tcl's arm on1       clk 4.444 ns (225 MHz)
#   blkN   gdn_block      arm on3 (RULING, not Task 18's NB_ENG       clk 4.444 ns (225 MHz)
#                          decision: Task 18 chose NB_ENG=1, --b-place
#                          slr1 for the CARD; this run answers the
#                          placement question itself -- X7 has no URAM,
#                          so lever H needs a wider SLR0 pblock, and
#                          225 MHz timing at three engines is part of
#                          what Oren decides on)
#   mov    gdn_state_axi  the mantissa mover's own generics: RECUR_LANES clk 2.222 ns
#                          16 (WORD_BITS = RECUR_LANES*16 = 256, N_GRP =  (450 MHz)
#                          DIM/RECUR_LANES = 8), PIPE and WIDE from
#                          b27_generics.tcl's STORE, MAXOUT 8, MAXB 16,
#                          VAL_HEADS/DIM/LAYERS/MANT_BYTES/LAYER_STRIDE
#                          from the same 27B SHAPE/STORE the census used
#
# SRCS, SHAPE, STORE, BLOCK and the on1/on3 arm table are read from
# hw/jc/card/b27_generics.tcl (Task 19 Step 1): that file holds no `create_project` or
# `synth_design` of its own, so sourcing it here does not re-run census_b27.tcl's census
# (census_b27.tcl runs its census the moment it is `-source`d, which is exactly why these
# lists had to move out of it rather than being sourced from it directly).
#
# Sentinels (anchored, every line prefixed):
#   ^OOCB_NONCE <v>                                    first line
#   ^OOCB_ROUTE <run> routing_errors <n>                else OOCB_FAIL, before any WNS
#   ^OOCB_WNS <run> <arm> <clock> <ns>                  after route_design (CLAUDE.md: no
#                                                        WNS before route is a result).
#                                                        run in {blk1, blkN, mov}; arm in
#                                                        {on1, on3, mover}; clock in
#                                                        {225mhz, 450mhz}.
#   ^OOCB_DONE                                          last line
# A Tcl error ends the run without OOCB_DONE; gate on that, never on the exit code
# (CLAUDE.md: "a completion signal that also fires on failure is not one").
#
# Routed WNS differences under about 0.75 ns are not results (CLAUDE.md, global-
# constraints.md): a negative WNS on blkN with blk1 positive is the engine count's cost
# to record and take to Oren alongside the census, not a result to act on by itself.

proc oocb_fail {m} { puts "OOCB_FAIL $m"; exit 1 }
set repo [file normalize [lindex $argv 0]]
set out  [file normalize [lindex $argv 1]]
set ni [lsearch -exact $argv -nonce]
if {$ni < 0} { oocb_fail "no -nonce" }
puts "OOCB_NONCE [lindex $argv [expr {$ni + 1}]]"
set part xcvu35p-fsvh2104-2L-e
file mkdir $out
set_param general.maxThreads 8

source [file join [file dirname [info script]] b27_generics.tcl]

# ---- generic sets, derived from b27_generics.tcl so none of these numbers is a second,
#      independently-drifting copy of what the census already measured --------------
proc oocb_gget {lst key} {
  foreach tok $lst {
    if {[regexp "^${key}=(.*)\$" $tok -> v]} { return $v }
  }
  error "generic $key not found in: $lst"
}

lassign $B27_ARMS(on1) ON1_LANES ON1_NWIDE ON1_NB ON1_SPLIT
lassign $B27_ARMS(on3) ON3_LANES ON3_NWIDE ON3_NB ON3_SPLIT

set GENS_BLK1 [concat $SHAPE $BLOCK [list -generic RECUR_LANES=$ON1_LANES -generic NB_ENG=$ON1_NB]]
set GENS_BLKN [concat $SHAPE $BLOCK [list -generic RECUR_LANES=$ON3_LANES -generic NB_ENG=$ON3_NB]]

set MOV_DIM        [oocb_gget $SHAPE DIM]
set MOV_VAL_HEADS  [oocb_gget $SHAPE VAL_HEADS]
set MOV_LAYERS     [oocb_gget $SHAPE LAYERS]
set MOV_MANT_BYTES [oocb_gget $STORE MANT_BYTES]
set MOV_STRIDE     [oocb_gget $STORE LAYER_STRIDE]
set MOV_MAXB       [oocb_gget $STORE MAXB]
set MOV_MAXOUT     [oocb_gget $STORE MAXOUT]
set MOV_PIPE       [oocb_gget $STORE PIPE]
set MOV_WIDE       [oocb_gget $STORE WIDE]
# the mover's own lane count (ON1_LANES/ON3_LANES agree: both levered arms are 16): it
# sets WORD_BITS = RECUR_LANES*16 = 256 and N_GRP = DIM/RECUR_LANES = 8, the entity's own
# default relation (rtl/gdn_state_axi.vhd), given explicitly rather than relied on.
set MOV_LANES    $ON1_LANES
set MOV_WORD_BITS [expr {$MOV_LANES * 16}]
set MOV_NGRP      [expr {$MOV_DIM / $MOV_LANES}]
set GENS_MOV [list \
  -generic VAL_HEADS=$MOV_VAL_HEADS -generic DIM=$MOV_DIM -generic RECUR_LANES=$MOV_LANES \
  -generic LAYERS=$MOV_LAYERS -generic WORD_BITS=$MOV_WORD_BITS -generic N_GRP=$MOV_NGRP \
  -generic LAYER_STRIDE=$MOV_STRIDE -generic MANT_BYTES=$MOV_MANT_BYTES \
  -generic MAXB=$MOV_MAXB -generic MAXOUT=$MOV_MAXOUT -generic PIPE=$MOV_PIPE -generic WIDE=$MOV_WIDE]

# ---- one run: synth OOC, implement with the a450 explore directives, route, report ----
proc oocb_run {run top gens clk_ns arm clock_label} {
  global repo out part SRCS
  close_project -quiet
  create_project -in_memory -part $part
  foreach f $SRCS {
    if {![file exists $repo/$f]} { oocb_fail "missing $repo/$f" }
    read_vhdl -vhdl2008 $repo/$f
  }
  set x [file join $out ${run}_clock.xdc]
  set fh [open $x w]
  puts $fh "create_clock -name clk -period $clk_ns \[get_ports clk\]"
  close $fh
  read_xdc -mode out_of_context $x

  synth_design -top $top -part $part -mode out_of_context {*}$gens
  write_checkpoint -force [file join $out ${run}_synth.dcp]
  report_utilization -file [file join $out ${run}_util_synth.rpt]

  opt_design -directive ExploreWithRemap
  place_design -directive ExtraTimingOpt
  phys_opt_design -directive AggressiveExplore
  route_design -directive AggressiveExplore
  phys_opt_design -directive AggressiveExplore
  write_checkpoint -force [file join $out ${run}_routed.dcp]

  report_route_status -file [file join $out ${run}_route_status.rpt]
  report_utilization -file [file join $out ${run}_util_routed.rpt]
  report_utilization -hierarchical -file [file join $out ${run}_util_routed_hier.rpt]
  report_timing_summary -max_paths 20 -report_unconstrained -file [file join $out ${run}_timing_routed.rpt]

  set rs [report_route_status -return_string]
  if {![regexp {routing errors[ .]*:\s*(\d+)} $rs -> nerr]} { oocb_fail "$run: could not parse route status" }
  puts "OOCB_ROUTE $run routing_errors $nerr"
  if {$nerr != 0} { oocb_fail "$run: route status: $nerr routing error(s)" }

  set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
  puts "OOCB_WNS $run $arm $clock_label $wns"
}

oocb_run blk1 gdn_block      $GENS_BLK1 4.444 on1    225mhz
# Task 20c: blk1 only, plus the levels of the worst routed paths and of the two paths the fix
# targets (u_l2 into gkq k/q registers, and into l2_x).
foreach p [get_timing_paths -setup -max_paths 10 -nworst 1] {
  puts "OOCB_TOP SLACK [get_property SLACK $p] LEVELS [get_property LOGIC_LEVELS $p] START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
}
foreach {lab pat} {l2_kq {*u_l2/gkq*} l2_x {*l2_x_reg*} l2_ss {*u_l2/ss_*}} {
  set c [get_cells -quiet -hierarchical -filter "IS_SEQUENTIAL && NAME =~ $pat"]
  if {[llength $c] == 0} { puts "OOCB_PATH $lab none"; continue }
  set p [get_timing_paths -setup -max_paths 1 -nworst 1 -to $c]
  puts "OOCB_PATH $lab cells [llength $c] SLACK [get_property SLACK $p] LEVELS [get_property LOGIC_LEVELS $p] START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
}

puts "OOCB_DONE"
