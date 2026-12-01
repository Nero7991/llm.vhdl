# hw/jc/b225/build_b225.tcl -- the B gate design (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 20, spec 3.5 step 5): A and the
# split B routed together, as the levers card will place them (spec 2.6 rev 3: A's 24 tile
# pblocks and the aclk_a-side IP pblocks, the card face in pb_card_slr1, B's gdn_bsplit in
# pb_b_slr0 over all of SLR0 with every A pblock nested, by hw/jc/card/jccard_bplace.tcl's
# own procs), then the routed WNS on the three clocks, the CDC bounds read back and
# report_cdc against the allowed list.  Synthesis and implementation only: nothing here
# opens a hardware target.
#
#   vivado -mode batch -source build_b225.tcl -tclargs <src_tree> <build_dir> -nonce <n>
#          [-directives explore|default] [-cdc-only off|none|nosync]
#
# -cdc-only none|nosync stops after synthesis and report_cdc (Step 3's teeth): `none` is
# the real wiring (the attribution control), `nosync` builds the block design with the
# grant's c_req from C's clk_core VALIDs (b225_bd.tcl ::b225_creq nosync).
#
# Sentinels (anchored): B225HBM_NONCE, B225HBM_MODE, B225HBM_SYNTH_DONE,
# B225HBM_GENERIC <name> <value> <count>, B225HBM_CDC_RULE, B225HBM_CDC_UNLISTED,
# B225HBM_CDC_UNEXPECTED <n>, B225HBM_CDC_TEETH <n> (rows into bcgrant among the unlisted),
# B225HBM_CDC_ONLY_DONE (cdc-only runs end here); B225HBM_PBLOCKS, B225HBM_IP_PBLOCKS,
# JCCARD_B_PBLOCK / JCCARD_B_PLACED (the card's procs, verbatim), B225HBM_PLACED,
# B225HBM_ROUTE, B225HBM_WNS_CORE, B225HBM_WNS_ACLK, B225HBM_WNS_BCLK, B225HBM_FAILING_<clk>,
# B225HBM_WHS, B225HBM_TOP_<clk>, B225HBM_BCDC, B225HBM_UTIL, B225HBM_DONE.
# A failure BEFORE routing prints B225HBM_FAIL <reason> and exits 1.  A post-route check
# that fails prints B225HBM_CHECK_FAIL <what>; the run still writes every report and
# B225HBM_DONE, and run_b225.sh refuses a PASS on any CHECK_FAIL.
set src   [file normalize [lindex $argv 0]]
set bd    [file normalize [lindex $argv 1]]
set ::bd  $bd
proc argval {k d} {
  set i [lsearch -exact $::argv $k]
  return [expr {$i >= 0 ? [lindex $::argv [expr {$i + 1}]] : $d}]
}
set nonce [argval -nonce ""]
proc b2_fail {msg} { puts "B225HBM_FAIL $msg"; exit 1 }
proc b2_check_fail {msg} { puts "B225HBM_CHECK_FAIL $msg" }
# jccard_bplace.tcl's procs refuse through jcc_fail (build_card.tcl's); here it is ours
proc jcc_fail {msg} { b2_fail "jccard_bplace: $msg" }
if {$nonce eq ""} { b2_fail "no -nonce on -tclargs" }
puts "B225HBM_NONCE $nonce"
set dirs [argval -directives explore]
if {$dirs ni {default explore}} { b2_fail "-directives '$dirs' is not default or explore" }
set cdco [argval -cdc-only off]
if {$cdco ni {off none nosync}} { b2_fail "-cdc-only '$cdco' is not off, none or nosync" }
set ::b225_creq [expr {$cdco eq "nosync" ? "nosync" : "conv"}]
# -ip-hard (Oren, 2026-11-28): a comma list of SLR0 columns (x6,x7) whose A pblock (the
# tile pblock pb_a450_x<N> if the column has one, else pb_a450_ip_x<N>) is made HARD,
# IS_SOFT 0, after jcc_b_pblock nests it: the cells assigned to it (A's tiles and the
# SAXI_29..31 IP chains) can then not be placed or moved outside its column.  IS_SOFT 0,
# not EXCLUDE_PLACEMENT: EXCLUDE_PLACEMENT would keep B (pb_b_slr0's own cells) out of the
# whole X6/X7 column, a quarter of SLR0, which at 95.6 % CLB sites (MEASURED, the first
# full run) cannot fit; the failure was the chain leaving, so the chain is pinned in.
# `none` (default) is the card's floorplan unchanged.
set iph [argval -ip-hard none]
if {$iph ne "none" && ![regexp {^x[0-7](,x[0-7])*$} $iph]} { b2_fail "-ip-hard '$iph' is not none or a list like x6,x7" }
# -nb-eng (Oren's decision tree, 2026-11-28): B's engine count, 3 (default) or 1; b225_bd.tcl
# sets it on the card cell and the generic check below requires every bind line equal to it
set ::b225_nb_eng [argval -nb-eng 3]
if {$::b225_nb_eng ni {1 3}} { b2_fail "-nb-eng '$::b225_nb_eng' is not 1 or 3" }
# -clocks (spec rev 4 section 2.8, Task 20d): aclk_a/bclk in MHz, 400/200 (default, the levers
# card's: gen_jc_card.aclk_a_mhz/bclk_mhz under JC_B_LEVERS=1) or 450/225 (the claw-back)
set clks [argval -clocks 400/200]
if {$clks ni {400/200 450/225}} { b2_fail "-clocks '$clks' is not 400/200 or 450/225" }
lassign [split $clks /] ::b225_aclk_mhz ::b225_bclk_mhz
# -hbmsc-pin (Task 20d): a directory holding a pinned out-of-context synthesis of hbm_sc (the
# HBM SmartConnect), or none.  The SmartConnect's internal slave numbering (C_MEP_IDENTIFIER
# of its s00..s02 transaction regulators) is chosen per Vivado PROCESS, not by the .xci
# (MEASURED, hw/jc/b225/results/b225_3_2026-11-29/run_divergence.txt: 2 of 7 runs {1 2 3},
# 5 of 7 {3 1 2}; regenerating inside one process never changed it), and it changes the
# netlist, so two runs of one command did not compare like with like.  With a pin, after
# synthesis the pin's dcp and stubs replace this run's hbm_sc output, provided the pin's .xci
# is byte-identical to this run's (same IP configuration, clocks included) and its files
# match its SHA256SUMS and the dcp hash below; the numbering is then read back from the
# linked netlist (B225HBM_HBMSC_MEP) and refused unless it is the pin's.
set hbmsc_pin [argval -hbmsc-pin none]
puts "B225HBM_MODE directives $dirs cdc_only $cdco creq $::b225_creq ip_hard $iph nb_eng $::b225_nb_eng clocks $clks hbmsc_pin $hbmsc_pin"
set part xcvu35p-fsvh2104-2L-e
set here $src/hw/jc/b225
puts "B225HBM_PART $part"

create_project -force b225 $bd -part $part
set_param general.maxThreads 8
# A: hw/jc/a450/build_a450.tcl's RTL08 list.  B: hw/jc/card/census_b27_bsplit.tcl's SRCS
# (the closure of rtl/gdn_bsplit.vhd), plus gnmx's rtl/b_nfx.vhd, the grant, the stub and
# the generated core.  All VHDL-2008; the three module-reference faces are VHDL-93.
set RTL08 {
  rtl/util_pkg.vhd rtl/mv4i_arith_pkg.vhd rtl/stream_fifo.vhd rtl/async_fifo.vhd
  rtl/mv_rdfsm.vhd rtl/mv_rdport.vhd rtl/mv_lfifo.vhd rtl/mv_tile.vhd
  rtl/mv_xbcast.vhd rtl/act_mem_dp.vhd rtl/mv_dist.vhd rtl/mv_rlink.vhd rtl/mv_rchain.vhd
  rtl/mv_rcross.vhd rtl/mv_tsync.vhd rtl/mv_afast.vhd rtl/mv_back.vhd rtl/mv4i_tcore.vhd
  rtl/mv4i_tiled.vhd rtl/a450_stub_seq.vhd hw/jc/a450/a450_tg.vhd
  rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/gdn_eng_pkg.vhd
  rtl/model_cfg_pkg.vhd rtl/llama_map_pkg.vhd rtl/gdn_bxfer.vhd
  rtl/gdn_conv.vhd rtl/gdn_exp_capture.vhd rtl/gdn_head_emit.vhd rtl/gdn_recur_pipe.vhd
  rtl/gdn_scalar.vhd rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/l2norm_rs.vhd rtl/rmsnorm_bf.vhd
  rtl/gdn_emit_chain.vhd rtl/gdn_block.vhd
  rtl/gdn_conv_tap_mem.vhd rtl/gdn_conv_w_mem.vhd rtl/gdn_exp_mem.vhd rtl/gdn_job_seq.vhd
  rtl/gdn_state_axi.vhd rtl/gdn_state_mem.vhd rtl/gdn_state_store.vhd
  rtl/gdn_bsplit.vhd rtl/b_nfx.vhd rtl/bc_port_grant.vhd
  rtl/b225_stub_seq.vhd hw/jc/b225/b225_core.vhd
}
set RTL93 {hw/jc/b225/b225_atop.vhd hw/jc/b225/b225_top.vhd hw/fk33/rtl/fk33_bc_grant.vhd}
foreach f $RTL08 {
  if {![file exists $src/$f]} { b2_fail "missing source $f" }
  add_files -norecurse $src/$f
  set_property file_type {VHDL 2008} [get_files $src/$f]
}
foreach f $RTL93 {
  if {![file exists $src/$f]} { b2_fail "missing source $f" }
  add_files -norecurse $src/$f
}
update_compile_order -fileset sources_1
if {[catch {source $here/b225_bd.tcl} err]} { b2_fail "bd: $err" }
generate_target all [get_files b225.bd]
make_wrapper -files [get_files b225.bd] -top -import
add_files -fileset constrs_1 -norecurse $here/b225.xdc
set_property top b225_wrapper [current_fileset]
update_compile_order -fileset sources_1

# -jobs 1 (MEASURED, 2026-11-26 exploratory run: at -jobs 2 the card face's B and A's OOC
# syntheses ran together, sat at a 20G cap and passed 8 GiB of swap; the split B alone
# synthesises in about 15 GB, docs/debugging/2026-11-26_b-census-27b.md)
launch_runs synth_1 -jobs 1
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { b2_fail "synth_1 [get_property STATUS [get_runs synth_1]]" }
puts "B225HBM_SYNTH_DONE"

# the generics B was synthesised with (build_card.tcl's method and procs, jccard_levers.tcl):
# every synthesis run's .vds (the module-reference cells are synthesised OUT OF CONTEXT, so
# B's bind lines are in b225_card_0_synth_1, not synth_1; runme.log has none), booleans
# spelled 0/1, every occurrence equal, a missing line refused: the gate must time the
# card's B (NWIDE on, RECUR_LANES 16, NB_ENG 3, CLK_SPLIT on; SWEEP_PIPE/SCORE_EARLY are C's
# and C is not here)
source $src/hw/jc/card/jccard_levers.tcl
set logtxt ""
set nlog 0
foreach r [get_runs -filter {IS_SYNTHESIS}] {
  foreach f [glob -nocomplain -directory [get_property DIRECTORY $r] *.vds] {
    set fh [open $f]; append logtxt [read $fh] "\n"; close $fh; incr nlog
  }
}
if {$nlog == 0} { b2_fail "generics: no synthesis .vds trace in any synthesis run" }
set gbad {}
foreach {g want} {NWIDE on CLK_SPLIT on} {
  lassign [jccard_lever_status $g $logtxt] st det
  puts "B225HBM_GENERIC $g $st ($det)"
  if {$st ne $want} { lappend gbad "$g $st, expected $want ($det)" }
}
foreach {g want} [list RECUR_LANES 16 NB_ENG $::b225_nb_eng B_NB_ENG $::b225_nb_eng] {
  lassign [jccard_param_check $g $want $logtxt] st det
  puts "B225HBM_GENERIC $g $st ($det)"
  if {$st ne "ok"} { lappend gbad "$g: $det" }
}
if {[llength $gbad] > 0} { b2_fail "generics: [join $gbad {; }]" }

# ---- hbm_sc pin (-hbmsc-pin, Task 20d), before the netlist is linked -----------------------
# the pins this script accepts: directory basename -> {dcp sha256, numbering s00 s01 s02}
set HBMSC_PINS {
  b225_hbm_sc_mep123     {fac3164e9135aeeded7edd158ef3cf9fab4cd414409fe610c0bd09a48057084c {2'b01 2'b10 2'b11}}
  b225_hbm_sc_mep123_400 {f8b1884b351218a1e9f89e4cffdee0a052196e9fcf82c168d707d2c423c3aa01 {2'b01 2'b10 2'b11}}
}
proc b2_sha {f} { return [lindex [exec sha256sum $f] 0] }
set hbmsc_want {}
if {$hbmsc_pin ne "none"} {
  set pk [file tail [file normalize $hbmsc_pin]]
  if {![dict exists $HBMSC_PINS $pk]} { b2_fail "hbmsc pin '$hbmsc_pin': '$pk' is not a known pin ([dict keys $HBMSC_PINS])" }
  lassign [dict get $HBMSC_PINS $pk] want_sha hbmsc_want
  set fh [open $hbmsc_pin/SHA256SUMS]; set sums [read $fh]; close $fh
  foreach {h f} $sums {
    if {[b2_sha $hbmsc_pin/$f] ne $h} { b2_fail "hbmsc pin: $f does not match its SHA256SUMS" }
  }
  if {[b2_sha $hbmsc_pin/b225_hbm_sc_0.dcp] ne $want_sha} { b2_fail "hbmsc pin: dcp sha256 is not the pinned $want_sha" }
  set xci [get_files -all -filter {NAME =~ */b225_hbm_sc_0.xci}]
  if {[llength $xci] != 1} { b2_fail "hbmsc pin: [llength $xci] b225_hbm_sc_0.xci files" }
  if {[b2_sha $xci] ne [b2_sha $hbmsc_pin/b225_hbm_sc_0.xci]} {
    b2_fail "hbmsc pin: this run's b225_hbm_sc_0.xci differs from the pin's (another IP configuration or clock); pin it again for this configuration"
  }
  set gdir [glob -nocomplain $bd/b225.gen/sources_1/bd/b225/ip/b225_hbm_sc_0]
  set rdir [glob -nocomplain $bd/b225.runs/b225_hbm_sc_0_synth_1]
  if {[llength $gdir] != 1 || [llength $rdir] != 1 || ![file exists $gdir/b225_hbm_sc_0.dcp] || ![file exists $rdir/b225_hbm_sc_0.dcp]} {
    b2_fail "hbmsc pin: this run's hbm_sc output (gen and run dcp) not found"
  }
  puts "B225HBM_HBMSC_PIN replacing [b2_sha $gdir/b225_hbm_sc_0.dcp] with $pk [b2_sha $hbmsc_pin/b225_hbm_sc_0.dcp]"
  foreach f {b225_hbm_sc_0.dcp b225_hbm_sc_0_stub.v b225_hbm_sc_0_stub.vhdl} { file copy -force $hbmsc_pin/$f $gdir/$f }
  file copy -force $hbmsc_pin/b225_hbm_sc_0.dcp $rdir/b225_hbm_sc_0.dcp
} else {
  puts "B225HBM_HBMSC_PIN none"
}
open_run synth_1 -name synth_1
# the SmartConnect numbering actually linked (C_MEP_IDENTIFIER on the regulators, MEASURED
# readable on the netlist: full_nb1 2'b01 2'b10 2'b11, full3 2'b11 2'b01 2'b10)
set hbmsc_got {}
foreach i {0 1 2} {
  set c [get_cells -quiet -hierarchical -filter "NAME =~ */hbm_sc/inst/s0${i}_entry_pipeline/s0${i}_transaction_regulator/inst"]
  if {[llength $c] != 1} { b2_fail "hbmsc: [llength $c] s0${i} transaction regulators" }
  lappend hbmsc_got [get_property C_MEP_IDENTIFIER $c]
}
puts "B225HBM_HBMSC_MEP s00 [lindex $hbmsc_got 0] s01 [lindex $hbmsc_got 1] s02 [lindex $hbmsc_got 2] pin $hbmsc_pin"
if {$hbmsc_pin ne "none" && $hbmsc_got ne $hbmsc_want} { b2_fail "hbmsc: linked numbering {$hbmsc_got} is not the pin's {$hbmsc_want}" }

source $src/hw/jc/a450/a450_cdc.tcl
source $src/hw/jc/a450/a450_pblocks.tcl
source $src/hw/jc/card/jccard_bplace.tcl
source $here/b225_cdc.tcl
if {[catch {
  lassign [a450_cdc "*/g_split.u/back/go_r_reg/C" "*/g_split.u/fast/dist/s_start_reg/C"] cc ca
  set bs [get_cells -quiet -hierarchical -filter {NAME =~ */card/inst/u/gb_split.u_bsplit}]
  if {[llength $bs] != 1} { error "gdn_bsplit: [llength $bs] cells named */card/inst/u/gb_split.u_bsplit" }
  set cb [b225_cdc $bs $cc $ca]
  # the synthesised clocks' periods, read back against -clocks (to 1 ps)
  set pa_got [get_property PERIOD $ca]
  set pb_got [get_property PERIOD $cb]
  puts "B225HBM_CLOCKS aclk $ca period $pa_got ([format %.3f [expr {1000.0 / $pa_got}]] MHz) bclk $cb period $pb_got ([format %.3f [expr {1000.0 / $pb_got}]] MHz) want $::b225_aclk_mhz/$::b225_bclk_mhz"
  if {abs($pa_got - 1000.0 / $::b225_aclk_mhz) > 0.001 || abs($pb_got - 1000.0 / $::b225_bclk_mhz) > 0.001} {
    error "clock periods $pa_got/$pb_got ns are not -clocks $::b225_aclk_mhz/$::b225_bclk_mhz MHz"
  }
} err]} { b2_fail "cdc bounds: $err" }
set tc [regsub {/back/go_r_reg/C$} [get_pins -hierarchical -filter {NAME =~ */g_split.u/back/go_r_reg/C}] {}]
set ::a450_bd [regsub {/top/inst/a/g_split\.u$} $tc {}]
if {$::a450_bd eq $tc} { b2_fail "block design instance not found above $tc" }
set stub [get_cells -hierarchical -filter {NAME =~ */top/*/stub}]
if {[llength $stub] != 1} { b2_fail "A's stub matches [llength $stub] cells" }
puts "B225HBM_CELLS bd $::a450_bd tcore $tc stub $stub bsplit $bs clocks core $cc aclk $ca bclk $cb"

# report_cdc against the allowed list: A's rules (a450_cdc_rules, a450_cdc_ip_rules) and B's
proc b2_cdc {tag rpt} {
  global tc stub bs
  report_cdc -details -file $rpt
  set fh [open $rpt r]; set ct [read $fh]; close $fh
  set rules [concat [a450_cdc_rules $tc $stub] [a450_cdc_ip_rules $::a450_bd] [b225_cdc_rules $bs $::a450_bd]]
  lassign [a450_cdc_scan $ct $rules] nsum nrows bad hits
  foreach lab [lsort [dict keys $hits]] { puts "B225HBM_CDC_RULE $lab [dict get $hits $lab]" }
  foreach b [lrange $bad 0 199] { puts "B225HBM_CDC_UNLISTED $b" }
  set nt 0
  foreach b $bad { if {[regexp {/bcgrant/} [lindex [split $b >] end]]} { incr nt } }
  puts "B225HBM_CDC $tag flagged_summary $nsum flagged_rows $nrows unlisted [llength $bad]"
  puts "B225HBM_CDC_TEETH $nt"
  puts "B225HBM_CDC_UNEXPECTED [llength $bad]"
  set f [a450_cdc_verdict $nsum $nrows $bad $hits]
  foreach need [b225_cdc_need] {
    if {![dict exists $hits $need]} { lappend f "report_cdc: no $need row (vacuous or the crossing moved)" }
  }
  return $f
}

if {$cdco ne "off"} {
  set f [b2_cdc synth [file join $bd cdc_synth.rpt]]
  foreach x $f { puts "B225HBM_CDC_VERDICT $x" }
  write_checkpoint -force [file join $bd synth_cdc.dcp]
  puts "B225HBM_CDC_ONLY_DONE $cdco"
  exit 0
}

# ---- the floorplan: the card's (build_card.tcl, -bplace slr0) ---------------------------
set ::jcc_b_levers 1
if {[catch {
  set npb [a450_pblocks {.*/g_split\.u/fast} "$::a450_bd/hbm/*" \
           {1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 17 18 19 20 21 22 23 24 25}]
  set nip [a450_ip_pblocks [b225_ip_chains [a450_re_quote $::a450_bd]]]
  puts "B225HBM_PBLOCKS column_pblocks $npb tiles [llength $::a450_pb_expect] ip $nip"
  if {$npb < 2 || [llength $::a450_pb_expect] != 24 || $nip != 12} {
    error "floorplan: $npb column pblocks, [llength $::a450_pb_expect] tiles, $nip IP cells (want >= 2, 24, 12)"
  }
  set ccell [get_cells -quiet "$::a450_bd/card"]
  if {[llength $ccell] != 1} { error "card pblock: [llength $ccell] cells named $::a450_bd/card" }
  set pbc [create_pblock pb_card_slr1]
  add_cells_to_pblock $pbc $ccell
  resize_pblock $pbc -add "CLOCKREGION_X0Y4:CLOCKREGION_X7Y7"
  puts "B225HBM_CARD_PBLOCK pb_card_slr1 cell $ccell range [get_property GRID_RANGES $pbc]"
  jcc_b_pblock
  if {$iph ne "none"} {
    # the shared proc (hw/jc/card/jccard_bplace.tcl jcc_ip_hard; the card calls it too, Task 24b):
    # set_property IS_SOFT FALSE $pb on each column's A pblock, read back and refused there
    jcc_ip_hard [split $iph ,] B225HBM_IP_HARD
  }
} err]} { b2_fail "floorplan: $err" }

proc b2_placed {} {
  set vb [a450_pblocks_verify]
  lassign [a450_pblocks_placed] bad npb nt ni smin
  set bad [concat $vb $bad]
  puts "B225HBM_PLACED pblocks $npb tiles_inside $nt ip_inside $ni min_in_column [format %.3f $smin] failures [llength $bad]"
  foreach b $bad { puts "B225HBM_PLACED_BAD $b" }
  foreach w $::a450_pb_warn { puts "B225HBM_PLACED_WARN $w" }
  if {[llength $bad] > 0 || $nt != 24 || $ni != 12} {
    write_checkpoint -force $::bd/placed_refused.dcp
    b2_fail "A floorplan after placement: [llength $bad] failure(s), $nt/24 tiles, $ni/12 IP cells inside"
  }
  # a Tcl error inside the B check must not lose the placement (MEASURED,
  # b225_3_2026-11-28/full: an error there exited Vivado with no checkpoint, 1.5 h lost)
  # the gate's stand-in job source bstub (rtl/b225_stub_seq.vhd) is gate-only logic: the card
  # has no stub, so it is excluded from the non-B card SLR0 count here, by name, and printed
  # (JCCARD_CARD_SLR_NONB_EXCLUDED); the card's own call passes nothing (coordinator ruling
  # 2026-11-29, after full2: all 33 non-B SLR0 primitives were bstub's)
  if {[catch {jcc_b_placed [list "$::a450_bd/card/inst/u/bstub"]} e]} {
    write_checkpoint -force $::bd/placed_refused.dcp
    b2_fail "B placement check raised an error: $e"
  }
}
if {$dirs eq "explore"} {
  opt_design -directive ExploreWithRemap
  place_design -directive ExtraTimingOpt
  b2_placed
  phys_opt_design -directive AggressiveExplore
  route_design -directive AggressiveExplore
  phys_opt_design -directive AggressiveExplore
} else {
  opt_design
  place_design
  b2_placed
  phys_opt_design
  route_design
}
write_checkpoint -force [file join $bd routed.dcp]
report_route_status -file [file join $bd route_status.rpt]
report_timing_summary -max_paths 20 -report_unconstrained -file [file join $bd timing_routed.rpt]
report_clock_interaction -file [file join $bd clock_interaction.rpt]
report_exceptions -file [file join $bd exceptions.rpt]
report_utilization -file [file join $bd util_routed.rpt]
report_utilization -hierarchical -file [file join $bd util_routed_hier.rpt]
if {[catch {report_utilization -slr -file [file join $bd util_slr.rpt]} e]} { puts "B225HBM_NOTE report_utilization -slr: $e" }
set pbf [file join $bd util_pblocks.rpt]
file delete -force $pbf
foreach pb [lsort [get_pblocks *]] { report_utilization -pblocks $pb -append -file $pbf }
report_design_analysis -logic_level_distribution -file [file join $bd levels_routed.rpt]
report_design_analysis -congestion -file [file join $bd congestion_routed.rpt]

set rs [report_route_status -return_string]
if {[regexp {routing errors[ .]*:\s*(\d+)} $rs -> nerr]} {
  puts "B225HBM_ROUTE routing_errors $nerr"
  if {$nerr != 0} { b2_check_fail "route status: $nerr routing error(s)" }
} else { b2_check_fail "route status: could not parse the routing error count" }

proc b2_path {tag p} {
  set d [get_property DATAPATH_DELAY $p]
  set nd [get_property DATAPATH_NET_DELAY $p]
  set share [expr {$d > 0 ? round(100.0 * $nd / $d) : 0}]
  puts "$tag SLACK [get_property SLACK $p] REQ [get_property REQUIREMENT $p] DELAY $d ROUTE_PCT $share LEVELS [get_property LOGIC_LEVELS $p] START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
}
foreach {tag clk} [list CORE $cc ACLK $ca BCLK $cb] {
  set p [get_timing_paths -quiet -setup -max_paths 1 -to $clk]
  if {[llength $p] != 1} { b2_check_fail "no setup path into $clk"; puts "B225HBM_WNS_$tag none"; continue }
  puts "B225HBM_WNS_$tag [get_property SLACK $p] LEVELS [get_property LOGIC_LEVELS $p] START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
  set nf [llength [get_timing_paths -quiet -setup -to $clk -max_paths 100000 -nworst 1 -slack_lesser_than 0]]
  puts "B225HBM_FAILING_$tag $nf"
  set i 0
  foreach q [get_timing_paths -quiet -setup -max_paths 10 -nworst 1 -to $clk] { b2_path "B225HBM_TOP_$tag [incr i]" $q }
  report_timing -to $clk -max_paths 10 -nworst 1 -file [file join $bd timing_[string tolower $tag]_top10.rpt]
}
puts "B225HBM_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
puts "B225HBM_WHS [get_property SLACK [get_timing_paths -hold -max_paths 1]]"
set u [report_utilization -return_string]
proc used {u row} { if {[regexp "\\| $row +\\| +(\[0-9.\]+)" $u -> v]} { return $v }; return -1 }
set dsp [used $u DSPs]
puts "B225HBM_UTIL LUT [used $u {CLB LUTs}] FF [used $u {CLB Registers}] BRAM [used $u {Block RAM Tile}] URAM [used $u URAM] DSP $dsp"
set ub [report_utilization -cells $bs -return_string]
puts "B225HBM_UTIL_B LUT [used $ub {CLB LUTs}] FF [used $ub {CLB Registers}] BRAM [used $ub {Block RAM Tile}] URAM [used $ub URAM] DSP [used $ub DSPs]"
# teeth: a trimmed datapath meets any clock.  A: 24 tiles x 66 DSP (a450 gate).  B: the
# resident store's 48 URAM (Task 18 census: the split B at 27B holds 50).
if {$dsp < 1584} { b2_check_fail "DSP $dsp < 1584 = 24 tiles x 66: A's tiles were trimmed" }
if {[used $ub URAM] < 48} { b2_check_fail "B URAM [used $ub URAM] < 48: the resident store was trimmed" }

# A's start crossing (a450_cdc's bounds), read back as the a450 gate does
lassign [a450_start_readback $tc] prst ptog pa_ns rskew sfails
if {$prst ne ""} {
  b2_path B225HBM_RSTAR1 $prst
  b2_path B225HBM_TOGS1 $ptog
  puts "B225HBM_RSTSKEW $rskew PERIOD $pa_ns"
}
foreach f $sfails { b2_check_fail $f }
# B's bounds, read back
lassign [b225_cdc_readback $bs $cc $cb $ca] bl bf
foreach l $bl { puts "B225HBM_BCDC $l" }
foreach f $bf { b2_check_fail "B cdc bound: $f" }
set vb [a450_pblocks_verify]
if {[llength $vb] > 0} { b2_check_fail "pblock site assumption: $vb" }

foreach f [b2_cdc routed [file join $bd cdc.rpt]] { b2_check_fail $f }

# B's 450 MHz read path through gnmx / b_nfx (on the card it sits in pb_card_slr1 while B
# and the grant are in SLR0): the SLR of each gnmx primitive, and for the worst routed path
# of each leg, the SLR crossings counted along the path's cells in order
proc b2_slr {c} {
  set s [get_sites -quiet -of_objects $c]
  if {$s eq ""} { return "?" }
  if {[regexp {^X\d+Y(\d+)$} [get_property CLOCK_REGION $s] -> y]} { return [expr {$y <= 3 ? 0 : 1}] }
  return "?"
}
set gx [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ $::a450_bd/card/inst/u/gnmx.*"]
set n0 0; set n1 0
foreach r [get_property CLOCK_REGION [get_sites -quiet -of_objects $gx]] {
  if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} { incr n0 } else { incr n1 }
}
puts "B225HBM_GNMX_SLR primitives [llength $gx] sites_slr0 $n0 sites_slr1 $n1"
set gseq [get_cells -quiet -hierarchical -filter "IS_SEQUENTIAL && NAME =~ $::a450_bd/card/inst/u/gnmx.*"]
set gr [get_cells -quiet -hierarchical -filter "IS_SEQUENTIAL && NAME =~ $::a450_bd/bcgrant/*"]
set bseq [get_cells -quiet -hierarchical -filter "IS_SEQUENTIAL && NAME =~ $bs/*"]
set legs [list bsplit_to_gnmx $bseq $gseq gnmx_to_grant $gseq $gr grant_to_gnmx $gr $gseq gnmx_to_bsplit $gseq $bseq bsplit_to_grant $bseq $gr]
foreach {nm f t} $legs {
  if {[llength $f] == 0 || [llength $t] == 0} { puts "B225HBM_BPATH $nm none"; continue }
  set p [get_timing_paths -quiet -setup -max_paths 1 -from $f -to $t]
  if {[llength $p] != 1} { puts "B225HBM_BPATH $nm none"; continue }
  set prev ""; set x 0
  foreach c [get_cells -quiet -of_objects $p] {
    set s [b2_slr $c]
    if {$s eq "?"} { continue }
    if {$prev ne "" && $s ne $prev} { incr x }
    set prev $s
  }
  puts "B225HBM_BPATH $nm SLACK [get_property SLACK $p] REQ [get_property REQUIREMENT $p] slr_crossings $x START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
}
puts "B225HBM_DONE"
