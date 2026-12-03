# hw/jc/card/census_b27_bsplit.tcl -- the split B as ONE synthesis context (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 18, spec 2.6).  census_b27.tcl
# synthesises gdn_block, gdn_state_store and gdn_job_seq one at a time; under CLK_SPLIT
# the card instantiates rtl/gdn_bsplit.vhd, which also holds the adapter's dual-clock
# buffers (act_mem_dp: qkv for two readers, alpha, beta, the 2048-bit z memory u_mz, ybs),
# the three crossings and the bclk capture sequencer.  This run synthesises the whole
# gdn_bsplit (through hw/jc/card/census/gdn_bsplit_census.vhd, which binds the record
# generic SHAPE and keeps every port a port) for the levered arms on1 and on3, and reads
# its three sub-cells back IN THE SAME CONTEXT, so the remainder (bsplit_own) is a
# same-context difference, not a cross-context sum.  Vivado SYNTHESIS and site queries
# only: no implementation, no hardware, no project on disk.
#
#   vivado -mode batch -nojournal -notrace -log <outdir>/bsplit.log \
#     -source hw/jc/card/census_b27_bsplit.tcl -tclargs <repo> <outdir> -nonce <value> \
#     [-arms "on1 on3"]
# -arms picks the levered arms to synthesise (default on1 on3; each is one full-B synthesis).
# The arms on1w and on3w are on1 and on3 with gdn_bsplit's GRP_WIDE on (N1, plan
# 2026-12-02-jc-n1-levers: B_GRP_WIDE on the card); every arm also prints one ^BSMEM line
# per adapter memory, so a memory that leaves block RAM shows as RAMB 0 and LUTRAM/FF > 0.
# The arms on1wg and on3wg are on1w and on3w with gdn_bsplit's BG_MOVE on (N2, plan
# 2026-12-02-jc-n2-b-movers: B_BG_MOVE on the card).
#
# Sentinels (anchored, every line prefixed):
#   ^BSCENSUS_NONCE <v>                                 first line
#   ^BSCENSUS_ARMS <arm list>
#   ^BSCENSUS <arm> <cell> LUT <n> FF <n> RAMB36 <n> RAMB18 <n> URAM <n> DSP <n>
#       cell = gdn_bsplit (the whole top), u_gdn, u_state, u_jobseq (in context),
#       bsplit_own (gdn_bsplit minus the three, DERIVED in one context)
#   ^BSMEM <arm> <cell> LUT <n> LUTRAM <n> FF <n> RAMB36 <n> RAMB18 <n> URAM <n>
#       cell = u_mq_cv, u_mq_q (qkv), u_mb, u_ma, u_mz, u_my (in context)
#   ^BSCENSUS_SITES X7 LUT <n> FF <n> RAMB36 <n> URAM <n> DSP <n>
#   ^BSCENSUS_FIT <on1|on3> X7 <resource> need <n> have <n> pct <p>
#   ^BSCENSUS_VERDICT <on1|on3> X7 fits|no <resource list over 70 %>
#   ^BSCENSUS_DONE                                      last line
# A Tcl error ends the run without BSCENSUS_DONE; gate on that, never on the exit code.

proc bs_fail {m} { puts "BSCENSUS_FAIL $m"; exit 1 }
set repo [file normalize [lindex $argv 0]]
set out  [file normalize [lindex $argv 1]]
set ni [lsearch -exact $argv -nonce]
if {$ni < 0} { bs_fail "no -nonce" }
puts "BSCENSUS_NONCE [lindex $argv [expr {$ni + 1}]]"
set ai [lsearch -exact $argv -arms]
set ARMS [expr {$ai < 0 ? {on1 on3} : [lindex $argv [expr {$ai + 1}]]}]
foreach a $ARMS { if {$a ni {on1 on3 on1w on3w on1wg on3wg}} { bs_fail "unknown arm '$a'" } }
puts "BSCENSUS_ARMS $ARMS"
set part xcvu35p-fsvh2104-2L-e
file mkdir $out

set SRCS {
  rtl/util_pkg.vhd rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/gdn_eng_pkg.vhd
  rtl/model_cfg_pkg.vhd rtl/llama_map_pkg.vhd
  rtl/async_fifo.vhd rtl/mv_tsync.vhd rtl/gdn_bxfer.vhd rtl/act_mem_dp.vhd
  rtl/gdn_conv.vhd rtl/gdn_exp_capture.vhd rtl/gdn_head_emit.vhd rtl/gdn_recur_pipe.vhd
  rtl/gdn_scalar.vhd rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/l2norm_rs.vhd rtl/rmsnorm_bf.vhd
  rtl/gdn_emit_chain.vhd rtl/gdn_block.vhd
  rtl/gdn_conv_tap_mem.vhd rtl/gdn_conv_w_mem.vhd rtl/gdn_exp_mem.vhd rtl/gdn_job_seq.vhd
  rtl/gdn_state_axi.vhd rtl/gdn_state_mem.vhd rtl/gdn_state_store.vhd
  rtl/gdn_bsplit.vhd hw/jc/card/census/gdn_bsplit_census.vhd
}

proc bs_parse {u} {
  set r {}
  foreach {k pat} {LUT {CLB LUTs\*?} FF {CLB Registers} RAMB36 {RAMB36/FIFO\*?}
                   RAMB18 {RAMB18} URAM {URAM} DSP {DSPs}} {
    if {![regexp "\\|\\s*${pat}\\s*\\|\\s*(\[0-9.\]+)" $u -> v]} { bs_fail "no '$k' row in report_utilization" }
    lappend r $k [expr {int($v)}]
  }
  return $r
}
# the per-memory row: LUT as Memory added, so a memory that left block RAM is visible
proc bs_parse_mem {u} {
  set r {}
  foreach {k pat} {LUT {CLB LUTs\*?} LUTRAM {LUT as Memory} FF {CLB Registers}
                   RAMB36 {RAMB36/FIFO\*?} RAMB18 {RAMB18} URAM {URAM}} {
    if {![regexp "\\|\\s*${pat}\\s*\\|\\s*(\[0-9.\]+)" $u -> v]} { bs_fail "no '$k' row in report_utilization" }
    lappend r $k [expr {int($v)}]
  }
  return $r
}

set x7 {}
foreach arm $ARMS {
  set nb [dict get {on1 1 on3 3 on1w 1 on3w 3 on1wg 1 on3wg 3} $arm]
  set gw [dict get {on1 false on3 false on1w true on3w true on1wg true on3wg true} $arm]
  set bg [dict get {on1 false on3 false on1w false on3w false on1wg true on3wg true} $arm]
  close_project -quiet
  create_project -in_memory -part $part
  foreach f $SRCS {
    if {![file exists $repo/$f]} { bs_fail "missing $repo/$f" }
    read_vhdl -vhdl2008 $repo/$f
  }
  synth_design -top gdn_bsplit_census -part $part -mode out_of_context -generic NB_ENG=$nb \
    -generic GRP_WIDE=$gw -generic BG_MOVE=$bg
  write_checkpoint -force $out/${arm}_gdn_bsplit.dcp
  report_utilization -hierarchical -file $out/${arm}_gdn_bsplit_hier.rpt
  set top [bs_parse [report_utilization -return_string]]
  puts "BSCENSUS $arm gdn_bsplit [join $top { }]"
  set own $top
  foreach sub {u_gdn u_state u_jobseq} {
    set c [get_cells -quiet u/$sub]
    if {[llength $c] != 1} { bs_fail "no cell u/$sub in $arm" }
    set s [bs_parse [report_utilization -cells $c -return_string]]
    puts "BSCENSUS $arm $sub [join $s { }]"
    dict for {k v} $s { dict incr own $k [expr {-$v}] }
  }
  puts "BSCENSUS $arm bsplit_own [join $own { }]"
  foreach m {u_mq_cv u_mq_q u_mb u_ma u_mz u_my} {
    set c [get_cells -quiet u/$m]
    if {[llength $c] != 1} { puts "BSMEM $arm $m MISSING"; continue }
    puts "BSMEM $arm $m [join [bs_parse_mem [report_utilization -cells $c -return_string]] { }]"
  }
  set tot_$arm $top
  if {$x7 eq {}} {
    foreach y {0 1 2 3} {
      set s [get_sites -quiet -of_objects [get_clock_regions X7Y$y]]
      set sl [llength [filter $s {SITE_TYPE =~ SLICE*}]]
      foreach {k v} [list LUT [expr {8*$sl}] FF [expr {16*$sl}] \
          RAMB36 [llength [filter $s {SITE_TYPE == RAMBFIFO36}]] \
          URAM [llength [filter $s {SITE_TYPE =~ URAM288*}]] \
          DSP [llength [filter $s {SITE_TYPE =~ DSP48E2*}]]] { dict incr x7 $k $v }
    }
    puts "BSCENSUS_SITES X7 [join $x7 { }]"
  }
}
foreach arm $ARMS {
  set over {}
  foreach k {LUT FF RAMB36 URAM DSP} {
    set need [dict get [set tot_$arm] $k]
    if {$k eq "RAMB36"} { set need [expr {$need + ([dict get [set tot_$arm] RAMB18] + 1) / 2}] }
    set have [dict get $x7 $k]
    set pct [expr {$have > 0 ? 100.0 * $need / $have : ($need > 0 ? 1e9 : 0.0)}]
    puts [format "BSCENSUS_FIT %s X7 %s need %d have %d pct %.1f" $arm $k $need $have $pct]
    if {$pct > 70.0} { lappend over $k }
  }
  puts "BSCENSUS_VERDICT $arm X7 [expr {[llength $over] ? "no $over" : "fits"}]"
}
puts "BSCENSUS_DONE"
