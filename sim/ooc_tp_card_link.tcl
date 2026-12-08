# sim/ooc_tp_card_link.tcl -- TP phase 3 Task 8 (docs/superpowers/plans/2026-12-05-jc-tp-phase3.md):
# out-of-context synth + opt + place + phys_opt + ROUTE of rtl/tp_card_link.vhd (with its
# rtl/tp_link.vhd) at the card's generics, N_TX = N_RX = 4, on xcvu35p-fsvh2104-2L-e, pblock SLR0.
#
# Run it through sim/ooc_tp_card_link_run.sh (memory cap, one-Vivado lane check, sentinel gate).
# NO HARDWARE: synth_design / opt / place / phys_opt / route / report_* only.
#
# CLOCKS.  clk (clk_core) 5.000 ns (200 MHz).  Eight lane clocks lclk_in[k], 6.206 ns
# (161.13 MHz, the 64B66B user clock at 10.3125 Gb/s), one per Aurora core, each driving both
# aur_tx_clk(k) and aur_rx_clk(k) (sim/ooc_tp_card_link_top.vhd).  All nine are asynchronous.
#
# CDC.  Every crossing is bounded the way the card bounds jc_tok_top's (hw/jc/link/
# jc_link_timing.tcl): set_max_delay -datapath_only, anchored on netlist cells and the clocked
# startpoints of their D pins (never on a clock name), plus set_bus_skew on the gray pointers.
# No set_clock_groups (it would outrank the bounds).  Crossings, per core k:
#   txf/wp_g_s1 (clk -> lclk k), txf/rp_g_s1 (lclk k -> clk), rxf/wp_g_s1 (lclk k -> clk),
#   rxf/rp_g_s1 (clk -> lclk k): min(periods) = 5.000 ns, bus skew 5.000 ns;
#   clr_r_s1 / clr_a_s1 where they survive synthesis (clr is tied '0'), same bound;
#   ut_rst_s / ur_rst_s first stage (clk -> lclk k): 6.206 ns;
#   s_t / s_r / s_o first stage (lclk k -> clk): 5.000 ns.
# A post-route audit (TPCL_EXC) lists every setup path between any two of the nine clocks that
# does NOT carry a "MaxDelay ... datapath_only" exception and refuses (no TPCL_DONE) on any.
#
# SCOPE.  Internal register-to-register paths plus the bounded crossings.  The top's ports are
# untimed (no input/output delay); every data port is registered once in its own domain by the
# harness top, so the paths into and out of the wrapper ARE timed reg-to-reg (see that file).
#
# THE GATE (plan Task 8, as ruled 2026-12-05: the TP card's clk_core is 125 MHz): routed WNS of the
# clk -> clk group >= 0.300 ns at 8.000 ns.  Printed as ^TPCL_GATE PASS|MISS at that period; at any
# other period (200 MHz is reported, not gated) ^TPCL_GATE NA.  Every other number is context.
#
# ENV:  TPCL_REPO   tree root holding rtl/ and sim/ (a git-archive snapshot)
#       TPCL_OUT    output directory (checkpoints, reports)
#       TPCL_TAG    run tag (default base)
#       TPCL_PART   default xcvu35p-fsvh2104-2L-e
#       TPCL_PERIOD clk_core period in ns (default 8.000 = the card's 125 MHz; 5.000 = 200 MHz);
#                   CYC_PER_US follows it.  The gate is defined at 8.000 ns (125 MHz) only.
#       TPCL_IMPL   default | explore.  explore = the card's -impl explore directives
#                   (hw/jc/card/build_card.tcl): opt ExploreWithRemap, place ExtraTimingOpt,
#                   phys_opt + route AggressiveExplore, post-route phys_opt AggressiveExplore.
#       TPCL_REPORT_ONLY 1: open $TPCL_OUT/routed_<tag>.dcp and only report
#       TPCL_FROM_SYNTH  1: open $TPCL_OUT/synth_<tag>.dcp (skip synthesis; constraints, pblock
#                        and implementation as usual)
#
# Sentinels (line-anchored): ^TPCL_BEGIN, ^TPCL_ROUTE, ^TPCL_WNS, ^TPCL_GATE, ^TPCL_DONE <tag>
# (the LAST line; a Tcl error anywhere ends the run without it).

proc envor {name def} { return [expr {[info exists ::env($name)] ? $::env($name) : $def}] }
set repo  [file normalize [envor TPCL_REPO ""]]
set out   [file normalize [envor TPCL_OUT  "."]]
set tag   [envor TPCL_TAG  base]
set part  [envor TPCL_PART xcvu35p-fsvh2104-2L-e]
set ronly [envor TPCL_REPORT_ONLY 0]
set fsyn  [envor TPCL_FROM_SYNTH 0]
set impl  [envor TPCL_IMPL default]
if {$impl ni {default explore}} { error "TPCL_ABORT: TPCL_IMPL '$impl' is not default or explore" }
set PC [envor TPCL_PERIOD 8.000]
set CYC [expr {int(round(1000.0 / $PC))}]
set PL 6.206
set NCORE 8
set GATE 0.300
if {$repo eq "" || ![file isdirectory [file join $repo rtl]]} { error "TPCL_ABORT: TPCL_REPO '$repo' has no rtl/" }
file mkdir $out
puts "TPCL_BEGIN tag=$tag part=$part repo=$repo out=$out clk=$PC cyc_per_us=$CYC lclk=$PL report_only=$ronly"
set_param general.maxThreads 8

# ---------------------------------------------------------------------------- helpers
# Every get_timing_paths / get_property goes through a catch: a reporting mistake after a
# route must cost a re-report from the checkpoint, not the route (sim/ooc_scorehdr_pnr.tcl).
proc tpaths {args} {
  if {[catch {set r [eval get_timing_paths $args]} e]} { puts "TPCL_TPATHS_FAIL args=\"$args\" : $e"; return {} }
  return $r
}
proc pget {p prop} {
  if {[catch {set v [get_property $prop $p]} e]} { return "NOPROP:$prop" }
  return $v
}
proc pathline {p} {
  if {$p eq ""} { return "slack=NONE" }
  return "slack=[pget $p SLACK] levels=[pget $p LOGIC_LEVELS] datapath=[pget $p DATAPATH_DELAY]\
 req=[pget $p REQUIREMENT] skew=[pget $p SKEW] src=[pget $p STARTPOINT_CLOCK] dst=[pget $p ENDPOINT_CLOCK]\
 start=[pget $p STARTPOINT_PIN] end=[pget $p ENDPOINT_PIN]"
}
# Bracket-free patterns only: a literal [k] inside a double-quoted Tcl string is command
# substitution (hw/jc/link/jc_link_timing.tcl finding 2); '?' stands for each bracket.
proc tpc_cells {pat {optional 0}} {
  set c [get_cells -quiet -hierarchical -filter "NAME =~ \"$pat\" && IS_SEQUENTIAL"]
  if {[llength $c] == 0} {
    if {$optional} { puts "TPCL_CONSTRAINT_ABSENT $pat"; return {} }
    error "TPCL_CONSTRAINT_EMPTY cells $pat"
  }
  puts "TPCL_CONSTRAINT_MATCH cells [llength $c] $pat"
  return $c
}
# clocked startpoints of dst's D pins whose clock is NOT dclk (the crossing's source side)
proc tpc_src {dst dclk} {
  set sp [all_fanin -startpoints_only -flat [get_pins -of_objects $dst -filter {REF_PIN_NAME == D}]]
  set dn [get_property NAME $dclk]
  set keep {}
  foreach p $sp {
    set c [get_clocks -quiet -of_objects $p]
    if {[llength $c] == 0} continue
    if {[lsearch -exact [get_property NAME $c] $dn] < 0} { lappend keep $p }
  }
  return $keep
}
proc tpc_bound {pat dclk val {skew 0} {optional 0}} {
  set d [tpc_cells $pat $optional]
  if {[llength $d] == 0} { return 0 }
  set s [tpc_src $d $dclk]
  if {[llength $s] == 0} {
    if {$optional} { puts "TPCL_CONSTRAINT_NOSRC $pat"; return 0 }
    error "TPCL_CONSTRAINT_EMPTY no foreign-clock startpoint into $pat"
  }
  set_max_delay -datapath_only $val -from $s -to $d
  if {$skew} { set_bus_skew $val -from $s -to $d }
  puts "TPCL_CONSTRAINT_SET $pat from=[llength $s] to=[llength $d] max=$val skew=$skew"
  return 1
}

if {!$ronly} {
# ---------------------------------------------------------------------------- sources
# Explicit list, never globbed: the dependency closure of tp_card_link (util_pkg for async_fifo,
# jc_loader_pkg under jc_link_pkg under tp_link).
if {$fsyn} {
  open_checkpoint [file join $out synth_$tag.dcp]
  puts "TPCL_FROM_SYNTH tag=$tag"
} else {
set VHDL_FILES [list rtl/util_pkg.vhd rtl/jc_loader_pkg.vhd rtl/jc_link_pkg.vhd rtl/tp_link_pkg.vhd \
  rtl/async_fifo.vhd rtl/tp_link.vhd rtl/tp_rx_diag.vhd rtl/tp_card_link.vhd sim/ooc_tp_card_link_top.vhd]
create_project -in_memory -part $part
foreach f $VHDL_FILES {
  set p [file join $repo $f]
  if {![file exists $p]} { error "TPCL_ABORT missing source $p" }
  read_vhdl -vhdl2008 $p
}
puts "TPCL_SOURCES [llength $VHDL_FILES]"
set x [file join $out clocks_$tag.xdc]
set fh [open $x w]
puts $fh "create_clock -name clk -period $PC \[get_ports clk_in\]"
for {set k 0} {$k < $NCORE} {incr k} {
  puts $fh "create_clock -name lclk$k -period $PL \[get_ports \{lclk_in\[$k\]\}\]"
}
close $fh
read_xdc -mode out_of_context $x

set t0 [clock seconds]
synth_design -mode out_of_context -top ooc_tp_card_link_top -part $part -flatten_hierarchy rebuilt -generic CYC=$CYC
puts "TPCL_SYNTH_SECONDS [expr {[clock seconds] - $t0}]"
set nbufg [llength [get_cells -quiet -hier -filter {REF_NAME =~ BUFG*}]]
puts "TPCL_BUFG $nbufg"
if {$nbufg != $NCORE + 1} { error "TPCL_ABORT $nbufg BUFG cells, expected [expr {$NCORE + 1}]" }
report_utilization -file [file join $out util_synth_$tag.rpt]
write_checkpoint -force [file join $out synth_$tag.dcp]
}

# ---------------------------------------------------------------------------- CDC bounds
set clk [get_clocks clk]
set n 0
for {set k 0} {$k < $NCORE} {incr k} {
  set lk [get_clocks lclk$k]
  set g "*gcore?${k}?"
  incr n [tpc_bound "${g}.txf/wp_g_s1_reg*" $lk $PC 1]
  incr n [tpc_bound "${g}.txf/rp_g_s1_reg*" $clk $PC 1]
  incr n [tpc_bound "${g}.rxf/wp_g_s1_reg*" $clk $PC 1]
  incr n [tpc_bound "${g}.rxf/rp_g_s1_reg*" $lk $PC 1]
  incr n [tpc_bound "${g}.txf/clr_r_s1_reg*" $lk $PC 0 1]
  incr n [tpc_bound "${g}.txf/clr_a_s1_reg*" $clk $PC 0 1]
  incr n [tpc_bound "${g}.rxf/clr_r_s1_reg*" $clk $PC 0 1]
  incr n [tpc_bound "${g}.rxf/clr_a_s1_reg*" $lk $PC 0 1]
  incr n [tpc_bound "${g}.ut_rst_s_reg*" $lk $PL]
  incr n [tpc_bound "${g}.ur_rst_s_reg*" $lk $PL]
  incr n [tpc_bound "${g}.s_t_reg*" $clk $PC]
  incr n [tpc_bound "${g}.s_r_reg*" $clk $PC]
  incr n [tpc_bound "${g}.s_o_reg*" $clk $PC]
  # jccard_tp3h RX diagnostics (optional: the OOC top leaves their inputs at the quiet defaults)
  incr n [tpc_bound "${g}.u_dg/dg1_reg*" $clk $PC 1 1]
}
puts "TPCL_CDC_APPLIED $n"

# ---------------------------------------------------------------------------- pblock SLR0
set crs {}
if {[catch {set crs [get_clock_regions -quiet -of_objects [get_slrs SLR0]]} e]} { puts "TPCL_CR_OF_SLR_FAIL $e" }
if {[llength $crs] == 0} {
  foreach cr [get_clock_regions] {
    if {[catch {set si [get_property SLR_INDEX $cr]}]} continue
    if {$si == 0} { lappend crs $cr }
  }
}
if {[llength $crs] == 0} { error "TPCL_ABORT no clock regions found in SLR0" }
set c0 999; set c1 -1; set r0 999; set r1 -1
foreach cr $crs {
  set c [get_property COLUMN_INDEX $cr]; set r [get_property ROW_INDEX $cr]
  if {$c < $c0} { set c0 $c }; if {$c > $c1} { set c1 $c }
  if {$r < $r0} { set r0 $r }; if {$r > $r1} { set r1 $r }
}
set PB_RANGE "CLOCKREGION_X${c0}Y${r0}:CLOCKREGION_X${c1}Y${r1}"
create_pblock pb_tpcl
add_cells_to_pblock [get_pblocks pb_tpcl] [get_cells -quiet -filter {IS_PRIMITIVE == 0}] -clear_locs
add_cells_to_pblock [get_pblocks pb_tpcl] [get_cells -quiet -filter {IS_PRIMITIVE == 1 && REF_NAME !~ BUFG*}]
resize_pblock [get_pblocks pb_tpcl] -add $PB_RANGE
puts "TPCL_PBLOCK [get_property GRID_RANGES [get_pblocks pb_tpcl]] clock_regions=[llength $crs]"

# ---------------------------------------------------------------------------- implement
set t0 [clock seconds]
puts "TPCL_IMPL $impl"
if {$impl eq "explore"} { opt_design -directive ExploreWithRemap; place_design -directive ExtraTimingOpt } else { opt_design; place_design }
puts "TPCL_PLACE_SECONDS [expr {[clock seconds] - $t0}]"
write_checkpoint -force [file join $out placed_$tag.dcp]
if {$impl eq "explore"} { phys_opt_design -directive AggressiveExplore } else { phys_opt_design }
set t1 [clock seconds]
if {$impl eq "explore"} {
  route_design -directive AggressiveExplore
  puts "TPCL_ROUTED_WNS_BEFORE_POSTPHYSOPT [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]"
  phys_opt_design -directive AggressiveExplore
} else { route_design }
puts "TPCL_ROUTE_SECONDS [expr {[clock seconds] - $t1}]"
write_checkpoint -force [file join $out routed_$tag.dcp]
} else {
  open_checkpoint [file join $out routed_$tag.dcp]
  puts "TPCL_REPORT_ONLY tag=$tag"
}

# ---------------------------------------------------------------------------- route status
set rs [report_route_status -return_string]
set fh [open [file join $out route_status_$tag.rpt] w]; puts $fh $rs; close $fh
if {[regexp {routing errors[ .]*:\s*(\d+)} $rs -> nerr]} {
  puts "TPCL_ROUTE routing_errors $nerr"
  if {$nerr != 0} { error "TPCL_ROUTE_FAIL $nerr routing errors" }
} else {
  error "TPCL_ROUTE_FAIL could not parse the routing error count"
}

# ---------------------------------------------------------------------------- reports
report_utilization -file [file join $out util_routed_$tag.rpt]
report_utilization -hierarchical -hierarchical_depth 4 -file [file join $out util_routed_hier_$tag.rpt]
catch {report_utilization -pblocks [get_pblocks pb_tpcl] -file [file join $out util_pblock_$tag.rpt]}
report_timing_summary -max_paths 10 -report_unconstrained -file [file join $out timing_summary_$tag.rpt]
report_clock_interaction -file [file join $out clock_interaction_$tag.rpt]
catch {report_cdc -details -file [file join $out cdc_$tag.rpt]}
catch {report_bus_skew -file [file join $out bus_skew_$tag.rpt]}
check_timing -file [file join $out check_timing_$tag.rpt]

set urpt [report_utilization -return_string]
proc uget {rpt label} {
  foreach line [split $rpt "\n"] {
    if {[string index [string trim $line] 0] ne "|"} continue
    set f [split $line "|"]
    if {[llength $f] < 4} continue
    if {[string trim [lindex $f 1]] eq $label} { return [string trim [lindex $f 2]] }
  }
  return "NA"
}
foreach l {{CLB LUTs} {LUT as Logic} {LUT as Memory} {CLB Registers} CARRY8 {F7 Muxes} {F8 Muxes} CLB {Block RAM Tile} RAMB36/FIFO* RAMB18 URAM DSPs} {
  puts "TPCL_UTIL [string map {{ } _} $l]=[uget $urpt $l]"
}

# ---------------------------------------------------------------------------- per-clock WNS / WHS
set clks [list clk]
for {set k 0} {$k < $NCORE} {incr k} { lappend clks lclk$k }
set wns_core "NONE"
foreach c $clks {
  set ps [lindex [tpaths -setup -from [get_clocks $c] -to [get_clocks $c] -max_paths 1 -nworst 1] 0]
  set ph [lindex [tpaths -hold  -from [get_clocks $c] -to [get_clocks $c] -max_paths 1 -nworst 1] 0]
  set s [expr {$ps eq "" ? "NONE" : [pget $ps SLACK]}]
  set h [expr {$ph eq "" ? "NONE" : [pget $ph SLACK]}]
  puts "TPCL_WNS clk=$c intra_setup=$s intra_hold=$h"
  if {$c eq "clk"} { set wns_core $s }
}
set gs [lindex [tpaths -setup -max_paths 1 -nworst 1] 0]
set gh [lindex [tpaths -hold  -max_paths 1 -nworst 1] 0]
puts "TPCL_WNS_ALL setup [pathline $gs]"
puts "TPCL_WHS_ALL hold [pathline $gh]"

# ---------------------------------------------------------------------------- worst 10 by group
set groups {}
if {[catch {set groups [get_path_groups]} e]} { puts "TPCL_GROUPS_FAIL $e" }
set fh [open [file join $out worst10_$tag.txt] w]
foreach grp $groups {
  set ps [tpaths -setup -group $grp -max_paths 10 -nworst 1]
  set i 0
  foreach p $ps {
    incr i
    set l "TPCL_WORST10 group=$grp rank=$i [pathline $p]"
    puts $l; puts $fh $l
  }
  if {[catch {report_timing -setup -group $grp -max_paths 10 -nworst 1 -input_pins \
        -file [file join $out paths_[string map {/ _ * x} $grp]_$tag.rpt]} e]} { puts "TPCL_RPT_FAIL $grp $e" }
}
close $fh

# ---------------------------------------------------------------------------- exception audit
# Every setup path between two different clocks must carry a datapath-only MaxDelay.
set bad 0
foreach f $clks {
  foreach t $clks {
    if {$f eq $t} continue
    set ps [tpaths -setup -from [get_clocks $f] -to [get_clocks $t] -max_paths 20000 -nworst 1]
    if {[llength $ps] == 0} continue
    set nx 0; set w ""
    foreach p $ps {
      set e [pget $p EXCEPTION]
      if {![string match "MaxDelay*datapath_only*" $e]} {
        incr nx
        if {$nx <= 10} { puts "TPCL_EXC_UNBOUND $f -> $t [pget $p ENDPOINT_PIN] slack=[pget $p SLACK] exception=<$e>" }
      }
      set s [pget $p SLACK]
      if {[string is double -strict $s] && ($w eq "" || $s < $w)} { set w $s }
    }
    puts "TPCL_EXC $f -> $t paths=[llength $ps] unbound=$nx wns=$w"
    incr bad $nx
  }
}
puts "TPCL_EXC_AUDIT unbound=$bad"
if {$bad != 0} { error "TPCL_EXC_FAIL $bad inter-clock paths carry no datapath-only bound" }

# ---------------------------------------------------------------------------- the gate
if {![string is double -strict $wns_core]} {
  puts "TPCL_GATE MISS clk intra WNS is '$wns_core' (no clk -> clk path?)"
} elseif {abs($PC - 8.0) > 0.001} {
  puts "TPCL_GATE NA clk_wns=$wns_core at period $PC (the gate is defined at 8.000 ns)"
} elseif {$wns_core >= $GATE} {
  puts "TPCL_GATE PASS clk_wns=$wns_core >= $GATE"
} else {
  puts "TPCL_GATE MISS clk_wns=$wns_core < $GATE"
}
puts "TPCL_DONE $tag"
