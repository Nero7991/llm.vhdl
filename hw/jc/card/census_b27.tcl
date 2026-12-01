# hw/jc/card/census_b27.tcl -- does subsystem B at the 27B shape, with JC_B_LEVERS's
# generics, fit the SLR0 column its pblock would take (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 18, spec 2.6 and 3.5)?  Vivado SYNTHESIS
# and site queries only: no implementation, no hardware, no project on disk.
#
#   vivado -mode batch -nojournal -notrace -log <outdir>/census.log \
#     -source hw/jc/card/census_b27.tcl -tclargs <repo> <outdir> -nonce <value>
#
# B's three cells are synthesised out of context, one at a time, at the 27B card's shape
# (KEY_HEADS 16, VAL_HEADS 48, DIM 128, KCONV 4, 48 GDN layers; the mover's sizes are the
# ones rtl/llama_top.vhd's gb_real computes, written out below and checked against
# sim/elab_check_run.sh's s_nw27 row by hw/jc/card/test_census_b27.py), in three arms:
#   off : RECUR_LANES 4,  NWIDE false, NB_ENG 1, CLK_SPLIT false (today's card)
#   on1 : RECUR_LANES 16, NWIDE true,  NB_ENG 1, CLK_SPLIT true  (JC_B_LEVERS=1 JC_B_NB_ENG=1)
#   on3 : RECUR_LANES 16, NWIDE true,  NB_ENG 3, CLK_SPLIT true  (JC_B_LEVERS=1, the default)
# on3 fitting X7 is H's placement; on1 fitting is the spec 2.6 fallback (NB_ENG 1 in SLR0).
# Parts do not sum across synthesis contexts (CLAUDE.md): the per-cell figures here are an
# upper-bound ESTIMATE of the in-context B, the same-tree same-script on/off DELTA is the
# result, and the routed card's hierarchical utilisation (Task 24) is the authority.
#
# Then the part's own site counts for clock regions X7Y0..X7Y3 (the column jcc_b_pblock
# 30 sizes, SAXI_30's region) and for SLR0, and one nested-pblock probe (PBPROBE): a child
# pblock given a PARENT, read back.  build_card.tcl's -bplace slr0 relies on that property.
#
# Sentinels (anchored, every line prefixed):
#   ^BCENSUS_NONCE <v>                                 first line
#   ^BCENSUS <arm> <cell> LUT <n> FF <n> RAMB36 <n> RAMB18 <n> URAM <n> DSP <n>
#   ^BCENSUS_SUM <arm> LUT <n> FF <n> RAMB36 <n> RAMB18 <n> URAM <n> DSP <n>
#   ^BCENSUS_SITES <region|X7|SLR0> LUT <n> FF <n> RAMB36 <n> URAM <n> DSP <n>
#   ^BCENSUS_FIT <on1|on3> X7 <resource> need <n> have <n> pct <p>  (one per resource)
#   ^BCENSUS_VERDICT <on1|on3> X7 fits|no <resource list over 70 %>
#   ^PBPROBE ok|FAIL <what>
#   ^BCENSUS_DONE                                      last line
# A Tcl error ends the run without BCENSUS_DONE; gate on that, never on the exit code.

proc bc_fail {m} { puts "BCENSUS_FAIL $m"; exit 1 }
set repo [file normalize [lindex $argv 0]]
set out  [file normalize [lindex $argv 1]]
set ni [lsearch -exact $argv -nonce]
if {$ni < 0} { bc_fail "no -nonce" }
puts "BCENSUS_NONCE [lindex $argv [expr {$ni + 1}]]"
set part xcvu35p-fsvh2104-2L-e
file mkdir $out

# SRCS, SHAPE, STORE, BLOCK and the arm table: hw/jc/card/b27_generics.tcl (Task 19,
# moved out of here so hw/jc/card/ooc_b225.tcl can source the same lists without
# re-running this file's own census-on-load).
source [file join [file dirname [info script]] b27_generics.tcl]

proc bc_count {} {
  set u [report_utilization -return_string]
  set r {}
  foreach {k pat} {LUT {CLB LUTs\*?} FF {CLB Registers} RAMB36 {RAMB36/FIFO\*?}
                   RAMB18 {RAMB18} URAM {URAM} DSP {DSPs}} {
    if {![regexp "\\|\\s*${pat}\\s*\\|\\s*(\[0-9.\]+)" $u -> v]} { bc_fail "no '$k' row in report_utilization" }
    lappend r $k [expr {int($v)}]
  }
  return $r
}

foreach {arm lanes nwide nb split} {off 4 false 1 false on1 16 true 1 true on3 16 true 3 true} {
  foreach {cell gens} [list \
      gdn_block       [concat $SHAPE $BLOCK -generic RECUR_LANES=$lanes -generic NB_ENG=$nb] \
      gdn_state_store [concat $SHAPE $STORE -generic RECUR_LANES=$lanes -generic NWIDE=$nwide \
                         -generic NB_ENG=$nb -generic CLK_SPLIT=$split] \
      gdn_job_seq     $SHAPE] {
    close_project -quiet
    create_project -in_memory -part $part
    foreach f $SRCS {
      if {![file exists $repo/$f]} { bc_fail "missing $repo/$f" }
      read_vhdl -vhdl2008 $repo/$f
    }
    synth_design -top $cell -part $part -mode out_of_context {*}$gens
    write_checkpoint -force $out/${arm}_$cell.dcp
    report_utilization -hierarchical -file $out/${arm}_${cell}_hier.rpt
    set c [bc_count]
    dict for {k v} $c { dict incr sum_$arm $k $v }
    puts "BCENSUS $arm $cell [join $c { }]"
  }
  puts "BCENSUS_SUM $arm [join [set sum_$arm] { }]"
}

# Site capacity of the column, on the last synthesised design (sites are the part's).
# 36 Kb block RAM sites are SITE_TYPE RAMBFIFO36 (MEASURED 2026-11-26: `=~ RAMB36*`, as first
# written, matched none and printed RAMB36 0 for every region, SLR0 included).
proc bc_sites {objs} {
  set s [get_sites -quiet -of_objects $objs]
  set sl [llength [filter $s {SITE_TYPE =~ SLICE*}]]
  return [list LUT [expr {8*$sl}] FF [expr {16*$sl}] \
               RAMB36 [llength [filter $s {SITE_TYPE == RAMBFIFO36}]] \
               URAM [llength [filter $s {SITE_TYPE =~ URAM288*}]] \
               DSP [llength [filter $s {SITE_TYPE =~ DSP48E2*}]]]
}
set x7 {}
foreach y {0 1 2 3} {
  set cr [get_clock_regions X7Y$y]
  if {[llength $cr] != 1} { bc_fail "no clock region X7Y$y on $part" }
  set c [bc_sites $cr]
  puts "BCENSUS_SITES X7Y$y [join $c { }]"
  dict for {k v} $c { dict incr x7 $k $v }
}
puts "BCENSUS_SITES X7 [join $x7 { }]"
puts "BCENSUS_SITES SLR0 [join [bc_sites [get_slrs SLR0]] { }]"
foreach arm {on1 on3} {
  set over {}
  foreach k {LUT FF RAMB36 URAM DSP} {
    set need [dict get [set sum_$arm] $k]
    if {$k eq "RAMB36"} { set need [expr {$need + ([dict get [set sum_$arm] RAMB18] + 1) / 2}] }
    set have [dict get $x7 $k]
    set pct [expr {$have > 0 ? 100.0 * $need / $have : ($need > 0 ? 1e9 : 0.0)}]
    puts [format "BCENSUS_FIT %s X7 %s need %d have %d pct %.1f" $arm $k $need $have $pct]
    if {$pct > 70.0} { lappend over $k }
  }
  puts "BCENSUS_VERDICT $arm X7 [expr {[llength $over] ? "no $over" : "fits"}]"
}

# PBPROBE: does a pblock accept a PARENT, and read it back (build_card.tcl -bplace slr0
# nests pb_a450_ip_x7 under pb_b_slr0)?
set pp [create_pblock pb_probe_parent]
resize_pblock $pp -add {CLOCKREGION_X7Y0:CLOCKREGION_X7Y3}
set pc [create_pblock pb_probe_child]
resize_pblock $pc -add {CLOCKREGION_X7Y0:CLOCKREGION_X7Y0}
if {[catch {set_property PARENT pb_probe_parent $pc} e]} {
  puts "PBPROBE FAIL set_property PARENT: $e"
} elseif {[get_property PARENT $pc] ne "pb_probe_parent"} {
  puts "PBPROBE FAIL PARENT reads back '[get_property PARENT $pc]'"
} else {
  puts "PBPROBE ok PARENT pb_probe_parent"
}
puts "BCENSUS_DONE"
