# hw/jc/card/build_card.tcl -- Jungle Cat (VU35P, no PCIe) Qwen3.8-27B inference card.
# Synthesis, implementation and reports only: nothing here opens a hardware target.
#
#   vivado -mode batch -source build_card.tcl -tclargs <build_dir> [part] [bd_only] [allow_neg] -nonce <value>
#
# Called by run_card.sh, never directly: run_card.sh has already copied the TRACKED
# tree into <build_dir>/../src (git archive HEAD), applied build12_levers_off.patch
# there, and regenerated the 27B hw/fk33/rtl/fk33_card.vhd and the three
# hw/jc/card/gen_jc_card.py outputs IN PLACE in that tree.  This script's `here` is
# that tree's hw/jc/card, so every path below resolves inside the copy, never the
# live repository.
#
# Flow: project mode for the block design and synthesis (synth_1), then the
# implementation runs IN THIS PROCESS on the opened synthesized design, so the
# timing/CDC constraints (jc_loader_timing.tcl, hw/jc/ctl/jc_ctl_timing.tcl) are
# applied by Tcl that stops the build when a query matches nothing, and every check
# below is a hard error, not a warning.  Modelled on hw/jc/loader/build_loader.tcl
# (same anchored-sentinel, open_run-then-constrain, report-everything shape).
#
# PART: default xcvu35p-fsvh2104-2L-e (global-constraints.md; the silicon in hand).
# CLK_CORE_MHZ: 200, the one clock (global-constraints.md): every enabled HBM AXI
# port, the engine and the ctl/loader cores are all on it, with no AXI clock
# converter anywhere, so aclk's period must read back as 5.000 ns or the BD was
# built for a different clock than this script constrains.
#
# Anchored sentinels: JCCARD_BD_DONE, JCCARD_SYNTH_DONE, JCCARD_LEVERS_OK,
# JCCARD_BSCAN_SUMMARY, JCCARD_WNS, JCCARD_WNS_CLK <clock> <ns>, JCCARD_WHS, JCCARD_BIT,
# JCCARD_DONE; under JC_B_LEVERS=1 also JCCARD_CLOCKS_OK, JCCARD_B_CDC_BOUNDS,
# JCCARD_B_BCDC, JCCARD_B_CDC_UNEXPECTED <n> (plan 2026-11-23-b-lanes-nwide Task 21); any failure
# prints JCCARD_FAIL <reason> and exits 1.  A waiter gates on these lines in THIS
# script's own stdout/log, never on Vivado's exit code alone (CLAUDE.md: "a
# completion signal that also fires on failure is not one").
set here  [file normalize [file dirname [info script]]]
set repo  [file normalize $here/../../..]
set bd    [file normalize [lindex $argv 0]]
set part  [expr {[llength $argv] > 1 ? [lindex $argv 1] : "xcvu35p-fsvh2104-2L-e"}]
set bdonly    [expr {[lsearch -exact $argv bd_only]   >= 0}]
set allow_neg [expr {[lsearch -exact $argv allow_neg] >= 0}]
set nonce_idx [lsearch -exact $argv -nonce]
set nonce     [expr {$nonce_idx >= 0 ? [lindex $argv [expr {$nonce_idx + 1}]] : ""}]
# clk_core in integer MHz from run_card.sh (--clk-mhz, default 200); gen_jc_card.py
# already emitted the clk_wiz and HBM AXI frequencies from the same value.
set clk_idx   [lsearch -exact $argv -clk_mhz]
set clk_mhz   [expr {$clk_idx >= 0 ? [lindex $argv [expr {$clk_idx + 1}]] : 200}]
# implementation strategy from run_card.sh --impl (default | congestion | explore)
set impl_idx  [lsearch -exact $argv -impl]
set impl      [expr {$impl_idx >= 0 ? [lindex $argv [expr {$impl_idx + 1}]] : "default"}]
# aclk_a setup over-constraint from run_card.sh --overconstrain-ns (plan 2026-11-17-a-job-
# overhead Task 1; the a450 gate's option, hw/jc/a450/build_a450.tcl): `none` or a period
# in ns.  Placement and routing see aclk_a's setup paths at that period (added setup
# uncertainty on aclk_a -> aclk_a); it is RELEASED before the routed checkpoint, so every
# report, the JCCARD_WNS gate and the bitstream are timed at the real period.
set oc_idx    [lsearch -exact $argv -overconstrain]
set ocns      [expr {$oc_idx >= 0 ? [lindex $argv [expr {$oc_idx + 1}]] : "none"}]
# B's placement from run_card.sh --b-place (plan 2026-11-23-b-lanes-nwide Task 6): slr1,
# with the card in pb_card_slr1 (as every build before it), or slr0, B in its own pblock
# pb_b_slr0 beside its HBM port (hw/jc/card/jccard_bplace.tcl).  Split builds only.
set bp_idx    [lsearch -exact $argv -bplace]
set bplace    [expr {$bp_idx >= 0 ? [lindex $argv [expr {$bp_idx + 1}]] : "slr1"}]
# RESUME (Task 24c): -resume_routed <dcp> -bdstamp <jc_card_bd.tcl>: skip everything up to
# and including the routed checkpoint, open <dcp>, re-establish the clocks and cells the
# post-route checks read, apply the constraints the checkpoint does not carry, and run the
# post-route section below unchanged (the same code, so the same checks, refusals and
# sentinels, ending in JCCARD_DONE).  <bdstamp> is the ORIGINAL build's generated
# jc_card_bd.tcl, whose GENSTAMP says what was built (JC_B_LEVERS).
set rs_idx    [lsearch -exact $argv -resume_routed]
set resume    [expr {$rs_idx >= 0 ? [lindex $argv [expr {$rs_idx + 1}]] : ""}]
set st_idx    [lsearch -exact $argv -bdstamp]
set bdstamp   [expr {$st_idx >= 0 ? [lindex $argv [expr {$st_idx + 1}]] : ""}]
set TCK_P 37.037
set DNA_DIV 10
set CORE_LOADER "*u_jc_core/"
# anchored: "*ctl/inst/" also prefixes u_bd/jcc_i/engctl/inst/ (a smartconnect)
set CORE_CTL    "*/jcc_i/ctl/inst/"
# the token loop's hierarchy; set here, before the full flow and the resume branch, because the
# shared post-route section reads it (Task 24c: the resume of jccard_blanes2 died on it when
# it was set inside the full flow only)
set CORE_TOK    "*/jcc_i/tok/inst/"
set CORE_TPL    "*/jcc_i/tpl/inst/"
proc jcc_fail {msg} { puts "JCCARD_FAIL $msg"; exit 1 }
# plan 2026-12-05-jc-tp-phase3 Task 7: JC_TP_LINK from the BD's GENSTAMP, for the netlist and timing
# steps of the full flow and the resume alike (the levers section reads it again with its refusals)
# A resume reads the ORIGINAL build's stamp (-bdstamp): $::here is then the fresh git-archive
# tree, whose jc_card_bd.tcl is the committed one, not what was built (jccard_x2b resume,
# 2026-12-10: TP_LINK_ON 0 on a TP-link checkpoint, refused by the single-link exception audit).
proc jcc_tp_link_on {} {
  set f [expr {$::resume ne "" ? $::bdstamp : "$::here/jc_card_bd.tcl"}]
  set fh [open $f]; set t [read $fh]; close $fh
  return [expr {[regexp -line {^#\s+env\s+JC_TP_LINK\s*=\s*1\s*$} $t] ? 1 : 0}]
}
set ::tplink [jcc_tp_link_on]
puts "JCCARD_TP_LINK_ON $::tplink"
# pure census / bus-skew / report_cdc evaluators (tested stand-alone: test_jccard_post.py)
source $here/jccard_post.tcl
# subsystem B's SLR0 pblock and its post-placement check (plan 2026-11-23-b-lanes-nwide)
source $here/jccard_bplace.tcl
# Task 9 fix round 1, IMPORTANT I3: the VERY FIRST thing this script prints (ahead
# of JCCARD_PART, ahead of create_project) is this run's own nonce, so run_card.sh
# can gate JCCARD_DONE on a log that actually carries THIS run's identity, not a
# stale file left by an earlier run in a reused root (Vivado's own startup banner
# still precedes it in the raw -log file, which is why run_card.sh gates on the
# first JCCARD_* line carrying the nonce, not literally byte 0 of the file).
# run_card.sh always passes -nonce; a direct invocation without one is refused.
if {$nonce eq ""} { jcc_fail "no -nonce given on -tclargs (run_card.sh always passes one)" }
puts "JCCARD_NONCE $nonce"
puts "JCCARD_PART $part"
if {![string is integer -strict $clk_mhz] || $clk_mhz < 50 || $clk_mhz > 250} { jcc_fail "-clk_mhz $clk_mhz is not an integer in 50..250" }
puts "JCCARD_CLK_CORE_MHZ $clk_mhz"
if {$impl ni {default congestion explore}} { jcc_fail "-impl $impl is not default, congestion or explore" }
puts "JCCARD_IMPL $impl"
if {$ocns ne "none" && (![string is double -strict $ocns] || $ocns <= 0)} {
  jcc_fail "-overconstrain '$ocns' is not none or a positive period in ns"
}
puts "JCCARD_OVERCONSTRAIN_ARG $ocns"
if {$bplace ni {slr1 slr0}} { jcc_fail "-bplace $bplace is not slr1 or slr0" }
puts "JCCARD_B_PLACE_ARG $bplace"
if {$resume ne "" && $bdstamp eq ""} { jcc_fail "-resume_routed needs -bdstamp <the original build's jc_card_bd.tcl>" }
puts "JCCARD_RESUME_ARG [expr {$resume eq "" ? "none" : "$resume stamp $bdstamp"}]"

# the split's aclk_a period, read back (Task 21; 20d review M10): 2.500 ns under
# JC_B_LEVERS=1 (400 MHz, spec rev 4 section 2.8), else 450 MHz.  Shared by the full flow and
# the resume.
proc jcc_aclk_a_check {ca} {
  set ::jcc_aclk_a_mhz [expr {$::jcc_b_levers ? 400 : 450}]
  set pa_got [get_property PERIOD $ca]
  puts "JCCARD_CLOCK aclk_a [get_property NAME $ca] period $pa_got want [format %.3f [expr {1000.0 / $::jcc_aclk_a_mhz}]]"
  if {abs($pa_got - 1000.0 / $::jcc_aclk_a_mhz) > 0.001} {
    error "aclk_a period $pa_got ns is not [format %.3f [expr {1000.0 / $::jcc_aclk_a_mhz}]] ($::jcc_aclk_a_mhz MHz)"
  }
  return $pa_got
}

# the clocks JCCARD_WNS_CLK reports after route (Task 21, R32): clk_core always, aclk_a
# under the split, bclk under JC_B_LEVERS=1.  Each is read from its own path group by
# name, so a missing group is refused before placement (or, on a resume, before any check),
# not after route.  Shared by the full flow and the resume.
proc jcc_wclk_setup {aclk_clk} {
  set ::jcc_wclk [list clk_core $aclk_clk]
  if {$::a450_split} { lappend ::jcc_wclk aclk_a $::a450_ca }
  if {[info exists ::jcc_cb]} { lappend ::jcc_wclk bclk $::jcc_cb }
  foreach {tag ck} $::jcc_wclk {
    if {[llength [get_path_groups -quiet [get_property NAME $ck]]] != 1} {
      error "no timing path group named [get_property NAME $ck] ($tag; JCCARD_WNS_CLK reads it after route)"
    }
  }
  puts "JCCARD_WNS_CLK_GROUPS [expr {[llength $::jcc_wclk] / 2}] [join $::jcc_wclk { }]"
}

# BSCAN census, as a proc so it can be run twice (Task 9 fix round 1, CRITICAL C2):
# once right after opt_design (cheap: the design is not yet placed or routed) and
# again right before write_bitstream, rather than once after route_design. Running
# it early means a wrong census is caught before paying for placement and routing,
# not after hours of routing; running it again before the bitstream catches anything
# place/route itself might have changed.
#
# C2: jtag_hbm (an IP-packaged jtag_axi core, the card's own JTAG-over-HBM debug
# master) makes Vivado insert exactly one debug hub on JTAG chain 1, exactly as
# hw/jc/loader/README.md's own measured BSCAN census records for the loader's
# jtag_axi_0 and jtag_hbm cores ("Debug cores (ltx): ... both on user chain 1"). The
# original "no debug hub" refusal (`$nhub != 0`) would have refused every correct
# build, including a bitstream that is otherwise exactly right, for the same reason
# the loader's own bitstream has one. One debug hub, and only on chain 1, is allowed;
# more than one, or one anywhere else, is still refused.
# Fix round 2026-10-07 (post-synth-audit.md WILL-FAIL 2): get_debug_cores returns the
# debug HUB (dbg_hub, created inside opt_design, the only core with C_USER_SCAN_CHAIN)
# AND every JTAG-AXI core (here u_bd/jcc_i/jtag_hbm). The previous census counted both
# as hubs, read 2, and refused every correct card. They are now counted apart and the
# set is exact: one hub, dbg_hub, on chain 1, and one JTAG-AXI core, jtag_hbm
# (jccard_census_eval in jccard_post.tcl, tested by test_jccard_post.py).
proc jccard_bscan_census {} {
  set bscans {}
  foreach c [get_cells -hierarchical -filter {REF_NAME == BSCANE2}] {
    set ch [get_property JTAG_CHAIN $c]
    puts "JCCARD_BSCAN $c JTAG_CHAIN=$ch"
    lappend bscans [list [get_property NAME $c] $ch]
  }
  set cores {}
  foreach d [get_debug_cores -quiet] {
    if {[llength [list_property $d C_USER_SCAN_CHAIN]]} {
      set chv [get_property C_USER_SCAN_CHAIN $d]
      puts "JCCARD_DEBUGCORE hub $d C_USER_SCAN_CHAIN=$chv"
    } else {
      set chv ""
      puts "JCCARD_DEBUGCORE jtag_axi $d"
    }
    lappend cores [list [get_property NAME $d] $chv]
  }
  lassign [jccard_census_eval $bscans $cores] ok summary
  puts "JCCARD_BSCAN_SUMMARY $summary"
  return [list $ok $summary]
}

proc jccard_bscan_check {stage} {
  lassign [jccard_bscan_census] ok summary
  if {!$ok} { jcc_fail "bscan census ($stage): $summary" }
  puts "JCCARD_BSCAN_OK $stage"
}

# ==== THE FULL FLOW: project, block design, synthesis, implementation, routed checkpoint ====
# the SYSMONE4 census (2026-12-03, JC_SYSMON): jccard_sysmon_check <stage> <want> <need_loc>,
# want from jc_card_bd.tcl's GENSTAMP (jccard_sysmon_stamp), at synth, post_opt_design and
# pre_write_bitstream; JCCARD_SYSMON_OK at the last is what run_card.sh gates on.
source $here/jccard_sysmon.tcl
# the idle-power clock gate (2026-12-03, JC_IDLE_PWR): jccard_idlepwr_check <stage> <want> at the
# same three stages, jccard_idlepwr_constrain before opt_design; JCCARD_IDLEPWR_OK at
# pre_write_bitstream is what run_card.sh gates on
source $here/jccard_idlepwr.tcl
# (a braced body at the top level: its variables and procs are global, exactly as before;
# skipped under -resume_routed, whose own setup is the else-branch below)
if {$resume eq ""} {
create_project -force jc_card $bd -part $part
set_param general.maxThreads 8
set_param synth.maxThreads 8

# ---- RTL sources ------------------------------------------------------------------
# Every path is listed explicitly, in dependency order, never globbed (the project's
# own rule: a glob would pull in whichever half-edited file another track has open).
# hw/fk33/gen_pcieep.py's own ENG_SRCS / CARD_SRCS are the source of truth for this
# list (hw/fk33/CLAUDE.md); this duplicates them in Tcl because the Jungle Cat card
# is not built from gen_pcieep.py's own Tcl text (build_fk33_pcieep.tcl is the FK33's
# PCIe endpoint, not this card), only from its imported section functions
# (gen_jc_card.py, via jc_card_bd.tcl). Keep the two lists in step by hand; Task 9's
# test file pins the load-bearing entries (a_util_ctr.vhd, jc_ctl_core.vhd) so a
# silent drop is caught red before any Vivado run.

# -- the USER4 loader (rtl/jc_loader_*.vhd, hw/jc/loader/rtl/*: UNCHANGED, never
#    edited; global-constraints.md).  VHDL-2008: the loader's own build sets these.
set LOADER_2008 {
  rtl/util_pkg.vhd rtl/jc_loader_pkg.vhd rtl/async_fifo.vhd rtl/jc_frame_core.vhd
  rtl/jc_hbm_writer.vhd rtl/jc_hbm_crc.vhd rtl/jc_status_sync.vhd
  rtl/jc_dna_reader.vhd rtl/jc_loader_core.vhd
}
foreach f $LOADER_2008 { add_files -norecurse $repo/$f }
# the loader's own tops: VHDL-93 (module-reference / BSCANE2 wrapper, no 2008 construct)
add_files -norecurse $repo/hw/jc/loader/rtl/jc_frame_rx.vhd
add_files -norecurse $repo/hw/jc/loader/rtl/jc_loader_top.vhd
update_compile_order -fileset sources_1

# -- the USER3 ctl core (rtl/jc_ctl_core.vhd and what it instantiates; plan Task 4).
#    jc_ctl_core.vhd itself is VHDL-93 (a module-reference top); jc_ctl_pkg.vhd,
#    jc_ctl_frame_core.vhd and jc_ctl_exec.vhd are VHDL-2008 underneath it (brief).
set CTL_2008 { rtl/jc_ctl_pkg.vhd rtl/jc_ctl_frame_core.vhd rtl/jc_ctl_exec.vhd }
foreach f $CTL_2008 { add_files -norecurse $repo/$f }
add_files -norecurse $repo/rtl/jc_ctl_core.vhd
add_files -norecurse $repo/hw/jc/ctl/rtl/jc_ctl_rx.vhd
update_compile_order -fileset sources_1

# -- subsystem A (gen_pcieep.ENG_SRCS, the engine's own RTL). The FK33 build leaves these
#    at VHDL-93; HERE every one is set to VHDL 2008 and read back (the VHDL2008 list
#    below), which the tiled files need: rtl/mv_tile.vhd and rtl/mv_dist.vhd read their
#    own out ports.  rtl/a_util_ctr.vhd is Task 1's addition: it must be
#    here, or the engine elaborates against stale port counts.
# rtl/shape_search.vhd (plan 2026-12-02-jc-n1-levers Task 11): matvec_int4_desc_axi's
# SHAPE_FAST searches, a component bound only under JC_AH_LEVERS=1; unread otherwise.
# The a450 tiled A (plan 2026-11-12, Task 8): matvec_int4_desc_axi instantiates
# mv4i_tiled as a component under A_TILED, so its files are listed here; with A_TILED
# false Vivado never elaborates them.
set ENG_SRCS {
  rtl/mv4i_arith_pkg.vhd rtl/matvec_int4_desc_pkg.vhd rtl/stream_fifo.vhd
  rtl/axi_rd_fsm.vhd rtl/axi_rd_port.vhd rtl/weight_streamer.vhd
  rtl/act_mem_striped.vhd rtl/matvec_core.vhd rtl/matvec_int4.vhd
  rtl/mv_rdfsm.vhd rtl/mv_rdport.vhd
  rtl/mv_lfifo.vhd rtl/mv_tile.vhd rtl/mv_xbcast.vhd rtl/act_mem_dp.vhd rtl/mv_dist.vhd
  rtl/mv_rlink.vhd rtl/mv_rchain.vhd rtl/mv_rcross.vhd rtl/mv_tsync.vhd rtl/mv_afast.vhd
  rtl/mv_back.vhd rtl/mv4i_tcore.vhd rtl/mv4i_tiled.vhd
  rtl/a_util_ctr.vhd rtl/shape_search.vhd rtl/matvec_int4_desc_axi.vhd
}
foreach f $ENG_SRCS { add_files -norecurse $repo/$f }
add_files -norecurse $repo/hw/fk33/rtl/fk33_engine.vhd
update_compile_order -fileset sources_1

# -- the host seam (module-reference "fk33_seam"; VHDL-93)
add_files -norecurse $repo/rtl/fk33_seam.vhd
update_compile_order -fileset sources_1

# -- subsystems B/C/D (gen_pcieep.CARD_SRCS), VHDL-2008.  model_cfg_pkg.vhd is
#    DELIBERATELY NOT in this list: the 27B package (hw/fk33/gen/model_cfg_pkg_
#    QWEN38_27B.vhd) is added by jc_card_bd.tcl itself, before create_bd_design,
#    and it refuses the build if rtl/model_cfg_pkg.vhd (the 9B binding) is already
#    in sources_1 -- so this script must never add that file.
set CARD_2008 {
  rtl/bc_port_grant.vhd rtl/a_desc_adapter.vhd rtl/a_job_counter.vhd rtl/a_io.vhd rtl/attn_emit.vhd
  rtl/fixed_luts_pkg.vhd rtl/attn_gate.vhd rtl/attn_kv_quant.vhd rtl/attn_mac_array.vhd
  rtl/divider_rs.vhd rtl/attn_recip.vhd rtl/attn_rope.vhd rtl/attn_score_q12.vhd
  rtl/attn_softmax.vhd rtl/imrope_pkg.vhd rtl/attn_twiddle.vhd rtl/fixed_pkg.vhd
  rtl/rmsnorm_rs.vhd rtl/attn_block.vhd rtl/attn_kv_axi.vhd rtl/gdn_conv.vhd
  rtl/gdn_head_emit.vhd rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/rmsnorm_bf.vhd
  rtl/gdn_eng_pkg.vhd rtl/gdn_emit_chain.vhd rtl/gdn_exp_capture.vhd rtl/gdn_recur_pipe.vhd
  rtl/gdn_scalar.vhd rtl/l2norm_rs.vhd rtl/gdn_block.vhd rtl/gdn_job_seq.vhd
  rtl/gdn_conv_tap_mem.vhd rtl/gdn_conv_w_mem.vhd rtl/gdn_exp_mem.vhd
  rtl/gdn_bxfer.vhd rtl/gdn_state_axi.vhd rtl/gdn_state_mem.vhd rtl/gdn_state_store.vhd
  rtl/llama_map_pkg.vhd rtl/region_mem.vhd rtl/vec_mem.vhd rtl/rmsnorm_rs_mem.vhd
  rtl/rmsnorm_bf_mem.vhd rtl/swiglu_mem.vhd rtl/sampler_stream.vhd
  rtl/seq_desc_fetch.vhd rtl/seq_opdec.vhd rtl/seq_region_lock.vhd
  rtl/seq_vec_issue.vhd rtl/seq_vec_res.vhd
  rtl/b_nfx.vhd rtl/gdn_bsplit.vhd
}
foreach f $CARD_2008 { add_files -norecurse $repo/$f }
add_files -norecurse $repo/rtl/fk33_llama_top.vhd
lappend CARD_2008 rtl/fk33_llama_top.vhd
update_compile_order -fileset sources_1

# -- the two remaining card tops (VHDL-93, module-reference: fk33_bc_grant, fk33_card.
#    fk33_card.vhd on disk here is the 27B one: run_card.sh ran gen_fk33_card.py
#    under JC_CARD_ENV in this tree before Vivado ever started, and this script
#    re-checks that below (JCCARD_27B), independently of gen_jc_card.py's own check.
add_files -norecurse $repo/hw/fk33/rtl/fk33_bc_grant.vhd
add_files -norecurse $repo/hw/fk33/rtl/fk33_card.vhd
update_compile_order -fileset sources_1

# -- the token loop and the die-to-die link (plan 2026-11-04 Task 7). tok_loop and what it
#    instantiates are VHDL-2008; rtl/jc_loader_pkg.vhd, rtl/async_fifo.vhd and
#    rtl/util_pkg.vhd are already in the project (the loader list). The two module-reference
#    tops, rtl/jc_tok_top.vhd and hw/jc/link/rtl/jc_gtg_clk.vhd, are plain VHDL: a BD module
#    reference refuses a VHDL-2008 top file (MEASURED Task 5, filemgmt 56-195).
set LINK_2008 {
  rtl/tok_loop_pkg.vhd rtl/tok_loop_regs.vhd rtl/tok_loop_axm.vhd rtl/tok_loop_fsm.vhd
  rtl/jc_seam_mux.vhd rtl/embed_gather.vhd rtl/jc_link_pkg.vhd rtl/jc_link_tx.vhd
  rtl/jc_link_rx.vhd rtl/tok_loop.vhd rtl/jc_sysmon_win.vhd
}
foreach f $LINK_2008 { add_files -norecurse $repo/$f }
# the fabric SYSMON readout's primitive wrapper (2026-12-03): plain VHDL under the module-reference
# top jc_tok_top, outside rtl/ (GHDL has no UNISIM; sim/jc_sysmon_prim_model.vhd stands in there).
# Added whatever JC_SYSMON says: with HAS_SYSMON false nothing instantiates it (the census below
# then requires zero SYSMONE4 cells).  rtl/jc_sysmon_win.vhd is in LINK_2008 for the same reason.
set SM_93 { hw/jc/sysmon/rtl/jc_sysmon_prim.vhd }
foreach f $SM_93 { add_files -norecurse $repo/$f }
set LINK_TOPS { rtl/jc_tok_top.vhd hw/jc/link/rtl/jc_gtg_clk.vhd }
foreach f $LINK_TOPS { add_files -norecurse $repo/$f }
update_compile_order -fileset sources_1
# the idle-power controller (2026-12-03, JC_IDLE_PWR): VHDL-2008 parts under the plain module-
# reference top rtl/jc_pwr_top.vhd (generated by tools/gen_jc_pwr_top.py). Added whatever the
# knob says, as SM_93 is: with the knob off no cell references them (the census then requires no
# gated BUFGCE and no pwr cell).
# TP phase 3's link cell (plan 2026-12-05-jc-tp-phase3 Task 7, JC_TP_LINK): VHDL-2008 parts under the
# plain module-reference top rtl/jc_tp_top.vhd; added whatever the knob says, as PWR's are (with the
# knob off no cell references them; jccard_tp_link_checks then refuses any tp_card_link elaboration).
set TP_2008 { rtl/tp_link_pkg.vhd rtl/tp_link.vhd rtl/tp_rx_diag.vhd rtl/tp_card_link.vhd }
set TP_TOPS { rtl/jc_tp_top.vhd }
foreach f [concat $TP_2008 $TP_TOPS] { add_files -norecurse $repo/$f }
foreach f $TP_2008 { set_property FILE_TYPE {VHDL 2008} [get_files $repo/$f] }
foreach f $TP_2008 {
  if {[get_property FILE_TYPE [get_files -quiet $repo/$f]] ne "VHDL 2008"} { jcc_fail "source $f is not VHDL 2008" }
}
foreach f $TP_TOPS {
  if {[get_property FILE_TYPE [get_files -quiet $repo/$f]] eq "VHDL 2008"} { jcc_fail "module-reference top $f is VHDL 2008" }
}
set PWR_2008 { rtl/jc_axi_ost_mon.vhd rtl/jc_axil_sleep_shim.vhd rtl/jc_axil_sleep_guard.vhd rtl/jc_pwr_ctl.vhd }
set PWR_TOPS { rtl/jc_pwr_top.vhd }
foreach f [concat $PWR_2008 $PWR_TOPS] { add_files -norecurse $repo/$f }
foreach f $PWR_2008 { set_property FILE_TYPE {VHDL 2008} [get_files $repo/$f] }
foreach f $PWR_2008 {
  if {[get_property FILE_TYPE [get_files -quiet $repo/$f]] ne "VHDL 2008"} { jcc_fail "source $f is not VHDL 2008" }
}
foreach f $PWR_TOPS {
  if {[get_property FILE_TYPE [get_files -quiet $repo/$f]] eq "VHDL 2008"} { jcc_fail "module-reference top $f is VHDL 2008" }
}
update_compile_order -fileset sources_1

# -- READ BACK every VHDL-2008 property (the FK33 lesson: a path that does not match
#    leaves the file at VHDL-93 and the failure surfaces hundreds of lines later in a
#    generated bd.v, naming neither the file nor the standard).
set VHDL2008 [concat $LOADER_2008 $CTL_2008 $ENG_SRCS $CARD_2008 $LINK_2008]
# util_pkg.vhd and async_fifo.vhd are shared with ENG_SRCS at the FK33's own default
# (VHDL-93 there); the loader's hard requirement for 2008 wins for this project, since
# VHDL-2008 is a superset for the plain package/entity code in both files.
foreach f $VHDL2008 {
  set_property FILE_TYPE {VHDL 2008} [get_files $repo/$f]
}
foreach f $VHDL2008 {
  set t [get_property FILE_TYPE [get_files -quiet $repo/$f]]
  if {$t ne "VHDL 2008"} { jcc_fail "source $f is FILE_TYPE \"$t\", not VHDL 2008" }
}
foreach f [concat $LINK_TOPS $SM_93] {
  set t [get_property FILE_TYPE [get_files -quiet $repo/$f]]
  if {$t ne "VHDL"} { jcc_fail "source $f is FILE_TYPE \"$t\", not VHDL (a module-reference top or under one)" }
}
puts "JCCARD_SOURCES [llength $VHDL2008] at VHDL 2008, [expr {[llength $ENG_SRCS] + 6 + [llength $LINK_TOPS] + [llength $SM_93]}] at the default"
update_compile_order -fileset sources_1

# ---- the block design ---------------------------------------------------------------
if {[catch {source $here/jc_card_bd.tcl} err]} { jcc_fail "bd: $err" }
# THE TOP'S COMPONENT MUST BE THE WRAPPER'S PORT LIST. jc_card_top.vhd declares jcc_wrapper
# as a component with the ports gen_jc_card.py predicts (the GT interface ports' names are a
# Vivado convention, <intf port>_<member>); read the wrapper make_wrapper writes and refuse
# on any difference, here, before synthesis (plan 2026-11-04 Task 7).
proc jcc_wrapper_ports {f} {
  set fh [open $f]; set t [read $fh]; close $fh
  set ps {}
  foreach {- d n} [regexp -all -inline -line {^\s*(input|output)\s+(?:\[[^\]]*\]\s*)?(\w+)\s*[;,]?\s*$} $t] {
    lappend ps [list $n [expr {$d eq "input" ? "in" : "out"}]]
  }
  return [lsort $ps]
}
proc jcc_component_ports {f} {
  set fh [open $f]; set t [read $fh]; close $fh
  if {![regexp {component\s+jcc_wrapper\s+is\s+port\s*\((.*?)\)\s*;\s*end\s+component} $t -> body]} {
    jcc_fail "wrapper check: no jcc_wrapper component in $f"
  }
  set ps {}
  foreach {- n d} [regexp -all -inline {(\w+)\s*:\s*(in|out)\s} $body] { lappend ps [list $n $d] }
  return [lsort $ps]
}
set _wf [make_wrapper -files [get_files jcc.bd] -top -force]
set _wp [jcc_wrapper_ports $_wf]
set _cp [jcc_component_ports $here/jc_card_top.vhd]
puts "JCCARD_WRAPPER_PORTS [llength $_wp] component=[llength $_cp] file=$_wf"
if {$_wp ne $_cp} {
  foreach p $_wp { if {[lsearch -exact $_cp $p] < 0} { puts "JCCARD_WRAPPER_ONLY $p" } }
  foreach p $_cp { if {[lsearch -exact $_wp $p] < 0} { puts "JCCARD_COMPONENT_ONLY $p" } }
  jcc_fail "wrapper ports differ from jc_card_top.vhd's jcc_wrapper component"
}
puts "JCCARD_WRAPPER_PORTS_OK"
puts "JCCARD_BD_DONE"
if {$bdonly} {
  foreach p [lsort [get_bd_pins -quiet hbm/*]] { puts "JCCARD_HBMPIN $p" }
  exit 0
}

# -- the 27B model package must have landed as part of sourcing the BD above.
# The TP card (JC_TP_LEVERS=1 in the BD's GENSTAMP) compiles the TP die's half-shape package
# model_cfg_pkg_QWEN38_27B_TP2.vhd instead (gen_jc_card.py pkg_rel); exactly one 27B package of
# either name may be in the project, and it must be the one the stamp names (2026-12-05,
# jccard_tp1a refused here: the check named only the non-TP file).
set _pkt [open $here/jc_card_bd.tcl]; set _pkst [read $_pkt]; close $_pkt
set _pkwant [expr {[regexp -line {^#\s+env\s+JC_TP_LEVERS\s*=\s*1$} $_pkst] ? "model_cfg_pkg_QWEN38_27B_TP2.vhd" : "model_cfg_pkg_QWEN38_27B.vhd"}]
set pkgf [get_files -quiet "*model_cfg_pkg_QWEN38_27B*.vhd"]
if {[llength $pkgf] != 1} { jcc_fail "27b package: expected one model_cfg_pkg_QWEN38_27B*.vhd in sources_1, got [llength $pkgf]" }
if {[file tail $pkgf] ne $_pkwant} { jcc_fail "27b package: [file tail $pkgf] in sources_1, the BD stamp wants $_pkwant" }
puts "JCCARD_27B package $pkgf"

generate_target all [get_files jcc.bd]
make_wrapper -files [get_files jcc.bd] -top -import
# 2026-12-10 (link-rxinit, docs/debugging/2026-12-10_tp-rx-reinit.md): the Aurora patch levers
# JC_AUR_SHCNT (RX block-sync window SH_CNT_MAX) and JC_AUR_CBPERIOD (TX PERIODIC_CB_COUNT), read
# from the BD's GENSTAMP (each stamped only when set; absent = off, and then no file is touched).
# Each rewrites one literal in the eight TP cores' generated sources here, between generate_target
# and the IP synthesis runs, with the IP cache disabled (the cache is keyed by the IP
# configuration, not by file contents: a cached run would skip the patched source), and is
# verified after them (hw/jc/link/aurora_shcnt.tcl).
source $repo/hw/jc/link/aurora_shcnt.tcl
set _shf [open $here/jc_card_bd.tcl]; set _sht [read $_shf]; close $_shf
set _aurlev {}
foreach {_lv _env} {shcnt JC_AUR_SHCNT cbp JC_AUR_CBPERIOD} {
  if {[regexp -line "^#\\s+env\\s+${_env}\\s*=\\s*(\\S+)\\s*\$" $_sht -> _t]} {
    if {[catch {jc_lever_check_value $_lv $_t} e]} { jcc_fail "jc_card_bd.tcl stamps ${_env}='$_t': $e" }
    if {!$::tplink} { jcc_fail "${_env}=$_t on a BD without JC_TP_LINK=1: there are no aurtp cores to patch" }
    dict set _aurlev $_lv $_t
  }
}
set _shcnt [expr {[dict exists $_aurlev shcnt] ? [dict get $_aurlev shcnt] : 0}]
set _shgen [file join [get_property DIRECTORY [current_project]] "[current_project].gen"]
if {[dict size $_aurlev] > 0} {
  if {[catch {config_ip_cache -disable_cache} e]} { jcc_fail "Aurora patch levers: config_ip_cache -disable_cache: $e" }
  puts "JCCARD_AUR_IP_CACHE disabled"
  # eight cores aurtp0..7 (gen_jc_card.py TP_NCORE)
  dict for {_lv _v} $_aurlev {
    if {[catch {jc_lever_patch_files $_lv $_shgen 8 $_v} e]} { jcc_fail $e }
  }
}
puts "JCCARD_AUR_SHCNT_STAMP [expr {$_shcnt ? $_shcnt : {off}}]"
puts "JCCARD_AUR_CBPERIOD_STAMP [expr {[dict exists $_aurlev cbp] ? [dict get $_aurlev cbp] : {off}}]"
add_files -norecurse $here/jc_card_top.vhd
add_files -fileset constrs_1 -norecurse $here/jc_card.xdc
set_property top jc_card_top [current_fileset]
update_compile_order -fileset sources_1

# Every synthesis run (the OOC IP runs and synth_1) caps synth_design's helper processes
# through a TCL.PRE hook: set_param here does not reach launch_runs' children, and each
# synth_design otherwise forks up to 8 (jccard3/jccard4 ran out of swap, 2026-10-07).
if {[catch {create_ip_run [get_files jcc.bd]} e]} { puts "JCCARD_SYNTH_HOOK create_ip_run: $e" }
set synth_runs [get_runs -filter {IS_SYNTHESIS}]
foreach r $synth_runs { set_property STEPS.SYNTH_DESIGN.TCL.PRE $here/synth_threads_pre.tcl $r }
puts "JCCARD_SYNTH_HOOK runs=[llength $synth_runs]"
if {[llength $synth_runs] < 2} { jcc_fail "synth hook: only [llength $synth_runs] synthesis run(s) exist before launch; the OOC IP runs would not get the cap" }

# -jobs 2, not 4: jccard3 (2026-10-07) ran out of swap with four IP syntheses overlapping
launch_runs synth_1 -jobs 2
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { jcc_fail "synth_1 [get_property STATUS [get_runs synth_1]]" }
# teeth for the hook: every run that ran synth_design must report the cap in its own log
set uncapped {}
foreach r $synth_runs {
  set lf [file join [get_property DIRECTORY $r] runme.log]
  if {![file exists $lf]} continue
  set fh [open $lf]; set txt [read $fh]; close $fh
  if {[string first "Multithreading enabled for synth_design" $txt] >= 0 && [string first "maximum of 2 processes" $txt] < 0} { lappend uncapped [get_property NAME $r] }
}
if {[llength $uncapped] > 0} { jcc_fail "synth hook not applied (not maximum of 2 processes): $uncapped" }
puts "JCCARD_SYNTH_HOOK verified"
if {[dict size $_aurlev] > 0} {
  # the Aurora patch levers: each IP run synthesized its patched source after the patch, and the
  # file still holds the value
  set _shvds {}; set _shmt {}
  for {set k 0} {$k < 8} {incr k} {
    set r [get_runs -quiet jcc_aurtp${k}_0_synth_1]
    if {[llength $r] != 1} { jcc_fail "Aurora patch levers: [llength $r] runs named jcc_aurtp${k}_0_synth_1" }
    set f [file join [get_property DIRECTORY $r] jcc_aurtp${k}_0.vds]
    if {![file exists $f]} { jcc_fail "Aurora patch levers: no $f" }
    set fh [open $f]; dict set _shvds $k [read $fh]; close $fh
    dict set _shmt $k [file mtime $f]
  }
  dict for {_lv _v} $_aurlev {
    if {[catch {jc_lever_verify $_lv $_shgen 8 $_v $_shvds $_shmt} e]} { jcc_fail $e }
    puts "JCCARD_AUR_LEVER_OK lever=$_lv value=$_v cores=8"
  }
  if {$_shcnt} { puts "JCCARD_AUR_SHCNT_OK SH_CNT_MAX=$_shcnt cores=8" }
}
puts "JCCARD_SYNTH_DONE"
open_run synth_1 -name synth_1

# ---- the six module-reference cells: each input pin must carry a net (BD 41-759 is
#      silent when the VHDL port has a default; every one of ours has none) ----------
set EXPECT_CELLS {loader ctl eng fk33_seam_0 card bcgrant tok gtgclk}
# constant BY DESIGN, per bit and polarity (jccard2 classification, 2026-10-07)
source $repo/hw/jc/card/jccard_const_allow.tcl
# the TP card (JC_TP_LEVERS=1 in the BD's GENSTAMP, 2026-12-05): A_N_JOBS 612 uses job_index bit 9
set _cab [open $here/jc_card_bd.tcl]; set _cabt [read $_cab]; close $_cab
if {[regexp -line {^#\s+env\s+JC_TP_LEVERS\s*=\s*1$} $_cabt]} {
  jcc_const_allow_tp
  puts "JCCARD_CONST_ALLOW_TP eng/job_index 10..31"
}
if {[regexp -line {^#\s+env\s+JC_TP_LINK\s*=\s*1$} $_cabt]} {
  jcc_const_allow_tplink
  puts "JCCARD_CONST_ALLOW_TPLINK tok link inputs (HAS_LINK false), card/tpl_rxm_wa 11..15, card/tpl_ax_rx_key 25..31"
  jcc_const_allow_xgaddr
  puts "JCCARD_CONST_ALLOW_XGADDR eng/d_x_gaddr 14..15 (REGMAX 8704)"
}
set total_nin 0; set total_bad {}; set total_allowed 0
foreach cname $EXPECT_CELLS {
  # anchored on the IP REF_NAME: fk33_engine has an inner instance also named `eng`
  set c [get_cells -quiet -hierarchical -filter "NAME =~ \"*/$cname\" && IS_PRIMITIVE == 0 && REF_NAME == jcc_${cname}_0"]
  if {[llength $c] != 1} { jcc_fail "netlist: cell $cname not found ([llength $c])" }
  foreach pin [get_pins -of_objects $c -filter {DIRECTION == IN}] {
    incr total_nin
    set n [get_nets -quiet -of_objects $pin]
    if {$n eq ""} { lappend total_bad "$pin:no_net"; continue }
    set t [get_property TYPE $n]
    if {($t eq "GROUND" || $t eq "POWER") && ![jcc_const_allowed $pin $t]} { lappend total_bad "$pin:$t"; continue }
    if {$t eq "GROUND" || $t eq "POWER"} { incr total_allowed }
  }
}
puts "JCCARD_NETLIST_INPUTS checked=$total_nin allowed_const=$total_allowed constant_or_open=[llength $total_bad]"
foreach b $total_bad { puts "JCCARD_NETLIST_CONST $b" }
if {[llength $total_bad] > 0} { jcc_fail "netlist: [llength $total_bad] module-reference inputs constant or open" }
# the idle-power controller's monitor inputs (JC_IDLE_PWR, review 2026-12-04 I2): pwr is not on
# EXPECT_CELLS (its address and data pins may float); its 383 handshake inputs get their own
# census (jccard_idlepwr_mon_check: non-constant and driven from the watched master, except the
# ties by design in JCC_IDLEPWR_MON_CONST). The knob is read from the BD's own GENSTAMP.
set _bdt [open $here/jc_card_bd.tcl]; set _bdmon [read $_bdt]; close $_bdt
if {[catch {jccard_idlepwr_stamp $_bdmon} _ipmon]} { jcc_fail $_ipmon }
if {[lindex $_ipmon 0]} { jccard_idlepwr_mon_check } else { puts "JCCARD_IDLEPWR_MON_OK want=0" }

# ---- THE LEVERS NOT VISIBLE TO THE BD: NWIDE, SWEEP_PIPE, SCORE_EARLY -------------
# FAST_POP is a generic on the fk33_engine module-reference cell and gen_jc_card.py
# already reads its CONFIG property back at BD-generation time (m6, task-8 fix round
# 1). NWIDE, SWEEP_PIPE and SCORE_EARLY are generic maps deep inside fk33_llama_top
# and reach no module-reference boundary, so the only place they can be read is
# synthesis's own `Parameter <NAME> bound to: <value>` trace line (hw/fk33/CLAUDE.md:
# "Diff `Parameter <NAME> bound to` out of both builds' logs before attributing
# anything"; "Bind lines can be missing from a log... so a lever's absence from the
# log proves nothing" -- which is why a MISSING line is refused here exactly as a
# WRONG value is, not treated as silent pass).
#
# Task 9 fix round 1, CRITICAL C1 (MEASURED against three real builds; evidence and
# the parsing proc are in hw/jc/card/jccard_levers.tcl, tested stand-alone by
# test_jccard_levers.py against real log excerpts):
#  1. Vivado spells a boolean generic's bound value as the NUMBER 0/1 ("Parameter
#     NWIDE bound to: 0 - type: bool"), never the word "false"/"true". The original
#     check here compared against the literal word "false" and so refused build20
#     itself -- the one build its own levers patch is supposed to reproduce.
#  2. The line is not in synth_1's `runme.log` at all for a project-mode run:
#     runme.log is the project launcher's own log. The synthesis ENGINE's full
#     elaboration trace -- every module's own `Parameter ... bound to` line -- goes
#     only to `<top>.vds` in the same run directory (MEASURED: build20's runme.log
#     has 782 unrelated `bound to` lines and zero for NWIDE; its bd_wrapper.vds has
#     exactly one). The original check read runme.log and so found NOTHING, which
#     its own "no bind line" refusal then (correctly, but for the wrong reason)
#     turned into a hard failure on every build, correct or not.
source $here/jccard_levers.tcl
#  3. With the BD's module-reference cells synthesized OUT OF CONTEXT, the card's own
#     elaboration (and so its bind lines) is in jcc_card_0_synth_1/jcc_card_0.vds, not in
#     synth_1/<top>.vds (MEASURED, jccard5 2026-10-07). Gather every synthesis run's .vds.
set synthlogs {}
foreach r [get_runs -filter {IS_SYNTHESIS}] {
  foreach f [glob -nocomplain -directory [get_property DIRECTORY $r] *.vds] { lappend synthlogs $f }
}
if {[llength $synthlogs] == 0} { jcc_fail "levers: no synthesis .vds trace in any synthesis run" }
puts "JCCARD_LEVER_LOGS [llength $synthlogs]"
set logtxt ""
foreach f $synthlogs { set fh [open $f]; append logtxt [read $fh] "\n"; close $fh }
# plan 2026-11-23-b-lanes-nwide Task 6: JC_B_LEVERS, READ FROM jc_card_bd.tcl's GENSTAMP
# (gen_jc_card.py stamps it; run_card.sh's environment does not reach this process through
# systemd-run), decides what B's two generics must be bound to: NWIDE 1 and RECUR_LANES 16
# under JC_B_LEVERS=1 (the wrapper's B_NWIDE/B_RECUR_LANES), else NWIDE 0 (levers_off.patch)
# and RECUR_LANES 4.  The card top's own B_* generics have no bind line in the trace
# (MEASURED, jccard_ajob1d jcc_card_0.vds: no B_RECUR_LANES line, seven RECUR_LANES lines,
# all inside B, one NWIDE line), so the inner names are read, every occurrence.
set _bdt [open $here/jc_card_bd.tcl]; set _bdlev [read $_bdt]; close $_bdt
if {![regexp -line {^#\s+env\s+JC_B_LEVERS\s*=\s*(\S+)} $_bdlev -> _blv]} {
  jcc_fail "jc_card_bd.tcl carries no JC_B_LEVERS GENSTAMP line"
}
set ::jcc_b_levers [expr {$_blv eq "1"}]
puts "JCCARD_B_LEVERS_STAMP $_blv"
# B in SLR0 on the levers card (spec rev 4 section 2.8; Task 21 review minor 3): refused here
# from the BD's own stamp too, so run_card.sh is not the only guard
if {$::jcc_b_levers && $bplace ne "slr0"} {
  jcc_fail "-bplace $bplace on a JC_B_LEVERS=1 BD: the levers card places B in SLR0 (spec rev 4 section 2.8)"
}
puts "JCCARD_B_PLACE_LEVERS_OK $bplace"
set nw_want [expr {$::jcc_b_levers ? "on" : "off"}]
set rl_want [expr {$::jcc_b_levers ? 16 : 4}]
# 2026-12-08 (c-levers): JC_C_LEVERS, read from the same GENSTAMP, stamped only when set (an
# absent line is the lever off).  It decides SWEEP_PIPE's bind below (on under the lever; off is
# levers_off.patch's default) and jccard_c_lever_checks' rows after the TP link's.  SCORE_EARLY
# is off on every JC card.
set _c 0
if {[regexp -line "^#\\s+env\\s+JC_C_LEVERS\\s*=\\s*(\\S+)" $_bdlev -> _t]} {
  if {$_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_C_LEVERS='$_t', not 0/1" }
  set _c [expr {$_t eq "1"}]
}
puts "JCCARD_C_LEVERS_STAMP $_c"
set sp_want [expr {$_c ? "on" : "off"}]
set ht_want [expr {$_c ? 1 : 0}]
set lever_bad {}
foreach {lv want} [list NWIDE $nw_want SWEEP_PIPE $sp_want SCORE_EARLY off] {
  set res [jccard_lever_status $lv $logtxt]
  set status [lindex $res 0]
  set detail [lindex $res 1]
  switch -- $status {
    off - on {
      if {$status eq $want} {
        puts "JCCARD_LEVER $lv $status ($detail)"
      } else {
        lappend lever_bad "$lv: bound [string toupper $status] ($detail), expected $want"
      }
    }
    missing { lappend lever_bad "$lv: $detail (levers_off.patch not applied, or the log moved)" }
    mixed   { lappend lever_bad "$lv: $detail" }
  }
}
set res [jccard_param_check RECUR_LANES $rl_want $logtxt]
if {[lindex $res 0] eq "ok"} {
  puts "JCCARD_LEVER RECUR_LANES $rl_want ([lindex $res 1])"
} else {
  lappend lever_bad "RECUR_LANES: [lindex $res 1]"
}
# plan 2026-11-23-b-lanes-nwide Task 21: NB_ENG and CLK_SPLIT, by their inner names (R3's
# method, jccard_b_lever_checks): NB_ENG every occurrence the stamped JC_B_NB_ENG (unset ->
# 1; spec rev 4 section 2.8 retires 3 on this card), CLK_SPLIT on under JC_B_LEVERS=1; with
# the levers off, absent or NB_ENG 1 / CLK_SPLIT off.
if {![regexp -line {^#\s+env\s+JC_B_NB_ENG\s*=\s*(\S+)} $_bdlev -> _bnb]} {
  jcc_fail "jc_card_bd.tcl carries no JC_B_NB_ENG GENSTAMP line"
}
if {[catch {jccard_b_nb_eng_want $::jcc_b_levers $_bnb} nb_want]} { jcc_fail "levers: $nb_want" }
set cs_want [expr {$::jcc_b_levers ? "on" : "off"}]
foreach chk [jccard_b_lever_checks $::jcc_b_levers $nb_want $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
  } else {
    lappend lever_bad "$g: $v ($det), expected [expr {$g eq "NB_ENG" ? $nb_want : $cs_want}]"
  }
}
# spec 2026-12-01-jc-swiglu-wide-design section 2 item 2: JC_SWG_LEVERS, read from the same
# GENSTAMP.  gen_jc_card.py stamps it ONLY when set (so every levers-off output stays byte-
# identical), so an absent line is the lever off.  Under the lever every `SWG_WIDE bound to`
# reads 1, every `SWG_LANES bound to` 8, and every swiglu_mem elaboration LANES 8 / WIDE_IO 1
# (jccard_swg_lever_checks); off, the top's lines are absent or 0 / 1 and swiglu_mem is
# LANES 1 / WIDE_IO 0.  Missing lines are refused under the lever, as for B's.
set _slv 0
if {[regexp -line {^#\s+env\s+JC_SWG_LEVERS\s*=\s*(\S+)} $_bdlev -> _slv_t]} {
  if {$_slv_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_SWG_LEVERS='$_slv_t', not 0/1" }
  set _slv [expr {$_slv_t eq "1"}]
}
puts "JCCARD_SWG_LEVERS_STAMP $_slv"
if {$_slv && !$::jcc_b_levers} { jcc_fail "JC_SWG_LEVERS=1 on a BD without JC_B_LEVERS=1: the SwiGLU lever is built on the levers card only" }
set swg_ok {}
foreach chk [jccard_swg_lever_checks $_slv $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend swg_ok "$g=$v"
  } else {
    lappend lever_bad "$g: $v ($det)"
  }
}
# spec 2026-12-02-jc-norm-wide-design section 2 item 7: JC_NORM_LEVERS, read from the same
# GENSTAMP, stamped only when set (an absent line is the lever off).  Under the lever every
# fk33_llama_top elaboration binds NORM_WIDE 1 / NORM_LANES 8 and every rmsnorm_bf_mem
# LANES 8 / WIDE_IO 1 (jccard_norm_lever_checks: the top's own lines, because attn_block
# binds a NORM_LANES of its own); off, NORM_WIDE / NORM_LANES absent or 0 / 4 and
# rmsnorm_bf_mem LANES 4 with WIDE_IO 0.  Missing lines are refused under the lever.
set _nlv 0
if {[regexp -line {^#\s+env\s+JC_NORM_LEVERS\s*=\s*(\S+)} $_bdlev -> _nlv_t]} {
  if {$_nlv_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_NORM_LEVERS='$_nlv_t', not 0/1" }
  set _nlv [expr {$_nlv_t eq "1"}]
}
puts "JCCARD_NORM_LEVERS_STAMP $_nlv"
if {$_nlv && !$_slv} { jcc_fail "JC_NORM_LEVERS=1 on a BD without JC_SWG_LEVERS=1: the norm lever is built on top of the SwiGLU lever" }
set norm_ok {}
foreach chk [jccard_norm_lever_checks $_nlv $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend norm_ok "$g=$v"
  } else {
    lappend lever_bad "$g: $v ($det)"
  }
}
# 2026-12-09 (norm-fuse, docs/2026-12-09_norm-fuse.md): JC_NFUSE_LEVERS, read from the same
# GENSTAMP, stamped only when set (an absent line is the lever off), needing the norm lever.
# jccard_nfuse_lever_checks: under the lever the card top binds NORM_FUSE 1 and every
# rmsnorm_bf_mem binds FUSE_SSQ 1 (missing lines refused); off, 0 or absent.
set _nfu 0
if {[regexp -line {^#\s+env\s+JC_NFUSE_LEVERS\s*=\s*(\S+)} $_bdlev -> _nfu_t]} {
  if {$_nfu_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_NFUSE_LEVERS='$_nfu_t', not 0/1" }
  set _nfu [expr {$_nfu_t eq "1"}]
}
puts "JCCARD_NFUSE_LEVERS_STAMP $_nfu"
if {$_nfu && !$_nlv} { jcc_fail "JC_NFUSE_LEVERS=1 on a BD without JC_NORM_LEVERS=1: the norm fuse lever is built on top of the norm lever" }
set nfu_ok {}
foreach chk [jccard_nfuse_lever_checks $_nfu $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend nfu_ok "$g=$v"
  } else {
    lappend lever_bad "$g: want $v ($det)"
  }
}
# 2026-12-09 (xdirect, docs/2026-12-09_xdirect.md): JC_XDIRECT_LEVERS, read from the same
# GENSTAMP, stamped only when set (an absent line is the lever off), needing the A levers.
# jccard_xdirect_lever_checks: under the lever the card top and every a_io bind A_X_TAP 1
# (missing lines refused); off, 0 or absent.  The write-enable census is below, on the netlist.
set _xd 0
if {[regexp -line {^#\s+env\s+JC_XDIRECT_LEVERS\s*=\s*(\S+)} $_bdlev -> _xd_t]} {
  if {$_xd_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_XDIRECT_LEVERS='$_xd_t', not 0/1" }
  set _xd [expr {$_xd_t eq "1"}]
}
puts "JCCARD_XDIRECT_LEVERS_STAMP $_xd"
if {$_xd && ![regexp -line {^#\s+env\s+JC_A_LEVERS\s*=\s*1$} $_bdlev]} { jcc_fail "JC_XDIRECT_LEVERS=1 on a BD without JC_A_LEVERS=1: x direct is built on the A levers" }
set xd_ok {}
foreach chk [jccard_xdirect_lever_checks $_xd $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend xd_ok "$g=$v"
  } else {
    lappend lever_bad "$g: want $v ($det)"
  }
}
# x direct's write-enable census (CLAUDE.md "never mirror a region from the same write port"):
# under the lever every region-file bank and A's x memory must keep live write enables in the
# synthesized netlist (the design is open: open_run synth_1 above).  Off: not run.
if {$_xd} {
  foreach c [jccard_xdirect_we_census] {
    lassign $c cls ok det
    puts "JCCARD_XDIRECT_WE $cls ok=$ok $det"
    if {!$ok} { lappend lever_bad "x direct write-enable census: $det" }
  }
} else {
  puts "JCCARD_XDIRECT_WE skipped (JC_XDIRECT_LEVERS off)"
}
# 2026-12-10 (a-prefetch, docs/2026-12-10_a-prefetch.md): JC_APREF_LEVERS, read from the same
# GENSTAMP, stamped only when set, needing the A levers and JC_AH_LEVERS.
# jccard_apref_lever_checks: under the lever the card top's A_PREFETCH, every a_desc_adapter's
# PTR_SKIP and every matvec_int4_desc_axi's DESC_PREFETCH bound 1 (missing lines refused); off, 0
# or absent.  The two halves are one lever: either alone is refused here.
set _apf 0
if {[regexp -line {^#\s+env\s+JC_APREF_LEVERS\s*=\s*(\S+)} $_bdlev -> _apf_t]} {
  if {$_apf_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_APREF_LEVERS='$_apf_t', not 0/1" }
  set _apf [expr {$_apf_t eq "1"}]
}
puts "JCCARD_APREF_LEVERS_STAMP $_apf"
if {$_apf && ![regexp -line {^#\s+env\s+JC_A_LEVERS\s*=\s*1$} $_bdlev]} { jcc_fail "JC_APREF_LEVERS=1 on a BD without JC_A_LEVERS=1: the A prefetch was verified on the A levers" }
if {$_apf && ![regexp -line {^#\s+env\s+JC_AH_LEVERS\s*=\s*1$} $_bdlev]} { jcc_fail "JC_APREF_LEVERS=1 on a BD without JC_AH_LEVERS=1: the shadow's shape search is SHAPE_FAST's" }
set apf_ok {}
foreach chk [jccard_apref_lever_checks $_apf $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend apf_ok "$g=$v"
  } else {
    lappend lever_bad "$g: want $v ($det)"
  }
}
# plan 2026-12-02-jc-n1-levers Task 17: JC_BW_LEVERS / JC_CW_LEVERS / JC_AH_LEVERS, read from
# the same GENSTAMP, each stamped only when set (an absent line is the lever off), each needing
# the norm lever.  jccard_n1_lever_checks: fk33_llama_top's own B_GRP_WIDE / C_GRP_WIDE, every
# gdn_bsplit's GRP_WIDE and every matvec_int4_desc_axi's SHAPE_FAST (the engine's .vds), 1 under
# its lever with a missing line refused, absent or 0 otherwise.
foreach _k {BW CW AH} {
  set _n1($_k) 0
  if {[regexp -line "^#\\s+env\\s+JC_${_k}_LEVERS\\s*=\\s*(\\S+)" $_bdlev -> _t]} {
    if {$_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_${_k}_LEVERS='$_t', not 0/1" }
    set _n1($_k) [expr {$_t eq "1"}]
  }
  puts "JCCARD_${_k}_LEVERS_STAMP $_n1($_k)"
  if {$_n1($_k) && !$_nlv} { jcc_fail "JC_${_k}_LEVERS=1 on a BD without JC_NORM_LEVERS=1: the N1 levers are built on top of the norm lever" }
}
set n1_ok {}
foreach chk [jccard_n1_lever_checks $_n1(BW) $_n1(CW) $_n1(AH) $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend n1_ok "$g=$v"
  } else {
    lappend lever_bad "$g: $v ($det)"
  }
}
# plan 2026-12-02-jc-n2-b-movers Task 13: JC_BG_LEVERS, read from the same GENSTAMP, stamped only
# when set (an absent line is the lever off), needing the norm lever.  jccard_n2_lever_checks:
# fk33_llama_top's own B_BG_MOVE, every gdn_bsplit's BG_MOVE and every gdn_job_seq's BG, 1 under
# the lever with a missing line refused, absent or 0 otherwise.
set _n2bg 0
if {[regexp -line "^#\\s+env\\s+JC_BG_LEVERS\\s*=\\s*(\\S+)" $_bdlev -> _t]} {
  if {$_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_BG_LEVERS='$_t', not 0/1" }
  set _n2bg [expr {$_t eq "1"}]
}
puts "JCCARD_BG_LEVERS_STAMP $_n2bg"
if {$_n2bg && !$_nlv} { jcc_fail "JC_BG_LEVERS=1 on a BD without JC_NORM_LEVERS=1: the N2 lever is built on top of the norm lever" }
set n2_ok {}
foreach chk [jccard_n2_lever_checks $_n2bg $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend n2_ok "$g=$v"
  } else {
    lappend lever_bad "$g: $v ($det)"
  }
}
# plan 2026-12-03-jc-tp-phase1 Task 15: JC_TP_LEVERS, read from the same GENSTAMP, stamped only
# when set, needing the N2 lever.  jccard_tp_lever_checks: fk33_llama_top's own TP_RES3 and TP_EMU
# and every seq_vec_res's RES3, 1 under the lever with a missing line refused, absent or 0
# otherwise.
set _tp 0
if {[regexp -line "^#\\s+env\\s+JC_TP_LEVERS\\s*=\\s*(\\S+)" $_bdlev -> _t]} {
  if {$_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_TP_LEVERS='$_t', not 0/1" }
  set _tp [expr {$_t eq "1"}]
}
puts "JCCARD_TP_LEVERS_STAMP $_tp"
if {$_tp && !$_n2bg} { jcc_fail "JC_TP_LEVERS=1 on a BD without JC_BG_LEVERS=1: the TP phase 1 lever is built on top of the N2 card" }
# plan 2026-12-05-jc-tp-phase3 Task 7: JC_TP_LINK, read from the same GENSTAMP, stamped only when
# set, needing JC_TP_LEVERS and clk_core >= 50 MHz (gen_jc_card.py TP_LINK_MIN_MHZ; 2026-12-05 floor
# ruling, was 166: the RX lane FIFO depth guarantee is rtl/tp_card_link.vhd's CHK_RX).  Under it
# phase 1's TP_EMU row is replaced by jccard_tp_link_checks' (TP_EMU not 1, TP_LINK 1, tok_loop
# HAS_LINK 0, tp_card_link NCORE 8 / N_TX 4 / N_RX 4 / CYC_PER_US = clk_core).
set _tpl 0
if {[regexp -line "^#\\s+env\\s+JC_TP_LINK\\s*=\\s*(\\S+)" $_bdlev -> _t]} {
  if {$_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_TP_LINK='$_t', not 0/1" }
  set _tpl [expr {$_t eq "1"}]
}
puts "JCCARD_TP_LINK_STAMP $_tpl"
if {$_tpl && !$_tp} { jcc_fail "JC_TP_LINK=1 on a BD without JC_TP_LEVERS=1: the phase 3 card is the TP die's half shape" }
if {$_tpl && $clk_mhz < 50} { jcc_fail "JC_TP_LINK=1 at clk_core $clk_mhz MHz: below 50, the lowest clock the RX lane FIFO backlog bench measured" }
set tp_ok {}
foreach chk [jccard_tp_lever_checks $_tp $logtxt] {
  lassign $chk g v ok det
  if {$_tpl && $g eq "fk33_llama_top.TP_EMU"} { continue }
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend tp_ok "$g=$v"
  } else {
    lappend lever_bad "$g: $v ($det)"
  }
}
# 2026-12-03: JC_TOK_CONT, read from the same GENSTAMP, stamped only when set (an absent line is
# the lever off). jccard_tc_lever_checks: jc_tok_top's TOK_CONTINUE and every tok_loop_fsm's and
# tok_loop_regs's CONTINUE (the tok cell's OOC .vds), 1 under the lever with a missing line
# refused, absent or 0 otherwise.
set _tc 0
if {[regexp -line "^#\\s+env\\s+JC_TOK_CONT\\s*=\\s*(\\S+)" $_bdlev -> _t]} {
  if {$_t ni {0 1 (unset)}} { jcc_fail "jc_card_bd.tcl stamps JC_TOK_CONT='$_t', not 0/1" }
  set _tc [expr {$_t eq "1"}]
}
puts "JCCARD_TOK_CONT_STAMP $_tc"
set tc_ok {}
foreach chk [jccard_tc_lever_checks $_tc $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend tc_ok "$g=$v"
  } else {
    lappend lever_bad "$g: $v ($det)"
  }
}
set tpl_ok {}
foreach chk [jccard_tp_link_checks $_tpl $clk_mhz $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend tpl_ok "$g=$v"
  } else {
    lappend lever_bad "$g: $v ($det)"
  }
}
set c_ok {}
foreach chk [jccard_c_lever_checks $_c $logtxt] {
  lassign $chk g v ok det
  if {$ok} {
    puts "JCCARD_LEVER $g $v ($det)"
    lappend c_ok "$g=$v"
  } else {
    lappend lever_bad "$g: want $v ($det)"
  }
}
if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }
puts "JCCARD_LEVERS_OK NWIDE=$nw_want RECUR_LANES=$rl_want SWEEP_PIPE=$sp_want SCORE_EARLY=off SCORE_HDR_TREE=$ht_want NB_ENG=$nb_want CLK_SPLIT=$cs_want"
puts "JCCARD_SWG_LEVERS_OK JC_SWG_LEVERS=$_slv [join $swg_ok { }]"
puts "JCCARD_NORM_LEVERS_OK JC_NORM_LEVERS=$_nlv [join $norm_ok { }]"
puts "JCCARD_NFUSE_LEVERS_OK JC_NFUSE_LEVERS=$_nfu [join $nfu_ok { }]"
puts "JCCARD_XDIRECT_LEVERS_OK JC_XDIRECT_LEVERS=$_xd [join $xd_ok { }]"
puts "JCCARD_APREF_LEVERS_OK JC_APREF_LEVERS=$_apf [join $apf_ok { }]"
puts "JCCARD_N1_LEVERS_OK JC_BW_LEVERS=$_n1(BW) JC_CW_LEVERS=$_n1(CW) JC_AH_LEVERS=$_n1(AH) [join $n1_ok { }]"
puts "JCCARD_N2_LEVERS_OK JC_BG_LEVERS=$_n2bg [join $n2_ok { }]"
puts "JCCARD_TP_LEVERS_OK JC_TP_LEVERS=$_tp [join $tp_ok { }]"
puts "JCCARD_TP_LINK_LOG_OK JC_TP_LINK=$_tpl [join $tpl_ok { }]"
puts "JCCARD_TOK_CONT_OK JC_TOK_CONT=$_tc [join $tc_ok { }]"
puts "JCCARD_C_LEVERS_OK JC_C_LEVERS=$_c [join $c_ok { }]"
# the fabric SYSMON readout (JC_SYSMON, read from the same GENSTAMP): the netlist's SYSMONE4 census
if {[catch {jccard_sysmon_stamp $_bdlev} _smw]} { jcc_fail $_smw }
puts "JCCARD_SYSMON_STAMP $_smw"
jccard_sysmon_check synth $_smw 0
# the idle-power knobs (JC_IDLE_PWR, JC_GT_PD, JC_HBM_SR), read from the same GENSTAMP
if {[catch {jccard_idlepwr_stamp $_bdlev} _ipst]} { jcc_fail $_ipst }
lassign $_ipst _ipw _ipgt _ipsr
puts "JCCARD_IDLEPWR_STAMP idle=$_ipw gt_pd=$_ipgt hbm_sr=$_ipsr"
jccard_idlepwr_check synth $_ipw

# ---- clocks and CDC -----------------------------------------------------------------
source $repo/hw/jc/loader/jc_loader_timing.tcl
source $repo/hw/jc/ctl/jc_ctl_timing.tcl
source $repo/hw/jc/link/jc_link_timing.tcl
if {[catch {
  # sysclk, and clk_core (clk_wiz_0/clk_out3) through its own IP constraints: find
  # aclk from a register this build's own RTL clocks, and require 1000/clk_mhz ns:
  # the ONE clock domain global-constraints.md pins for this card, at -clk_mhz.
  set aclk_clk [get_clocks -of_objects [jcl_pins "${CORE_LOADER}sync/pub_reg/C"]]
  set aclk_p [get_property PERIOD $aclk_clk]
  puts "JCCARD_ACLK $aclk_clk period $aclk_p"
  set aclk_want [expr {1000.0 / $clk_mhz}]
  if {abs($aclk_p - $aclk_want) > 0.001} { jcc_fail "aclk period $aclk_p, expected [format %.3f $aclk_want] (clk_core must be $clk_mhz MHz)" }

  # chain-4 (loader, unchanged RTL/constraints, hierarchy prefix absorbed by the
  # leading wildcard in CORE_LOADER and in the bscan pattern below) and chain-3
  # (ctl, plan Task 4) share the one physical TCK.
  set tckpin4 [jcl_pins "*u_jc_frx/u_jc_bscan/INTERNAL_TCK"]
  if {[llength $tckpin4] != 1} { error "expected one loader BSCANE2 INTERNAL_TCK pin, got [llength $tckpin4]" }
  create_clock -name tck_user4 -period $TCK_P $tckpin4
  set tckpin3 [jctl_pins "*u_jc_ctl_rx/u_jc_ctl_bscan/INTERNAL_TCK"]
  if {[llength $tckpin3] != 1} { error "expected one ctl BSCANE2 INTERNAL_TCK pin, got [llength $tckpin3]" }
  create_clock -name tck_user3 -period $TCK_P $tckpin3

  jcl_dna_clock $CORE_LOADER $DNA_DIV
  jcl_cdc $CORE_LOADER $aclk_clk [get_clocks tck_user4] $aclk_p $TCK_P
  jcl_tdi "*u_jc_frx/u_jc_bscan" [expr {$TCK_P / 2.0}]
  jcl_dna_mcp $DNA_DIV $aclk_clk

  jctl_cdc $CORE_CTL $aclk_clk [get_clocks tck_user3] $aclk_p $TCK_P
  jctl_tdi "*u_jc_ctl_rx/u_jc_ctl_bscan" [expr {$TCK_P / 2.0}]
  jctl_rram $CORE_CTL $aclk_clk [get_clocks tck_user3]
  # synchroniser STRUCTURE on the linked synthesized netlist, before opt_design can
  # replicate a flop (fix round 2026-10-07, post-synth-audit.md PASS-WRONGLY 5): the
  # card's ctl is its own OOC synthesis, so ooc_ctl_core.tcl's JCCTL_SYNC_OK does not
  # transfer; this is the same call that flow makes, with the card's prefix.
  jctl_syncs $CORE_CTL

  # the token loop's crossings (rtl/jc_tok_top.vhd; hw/jc/link/jc_link_timing.tcl): aclk,
  # the Aurora user_clk, and init_clk (jc_gtg_clk's CLKOUT1), each found from a register
  # the tok RTL clocks; the Aurora IP's own XDC defines user_clk, jc_gtg_clk's MMCM init_clk.
  # Only the STRUCTURAL audit runs here. The bounds (jlk_cdc) are applied after the gtg ECO
  # and opt_design, below: jccard_loop2 (2026-11-11, MEASURED) applied them here, the ECO
  # re-derived the Aurora clocks as txoutclk_out[0]_1, every "-from user_clk" bound stopped
  # applying (17 crossings timed as synchronous, WNS -2.306) and report_exceptions died on
  # the dangling clock (Constraints 18-396).
  if {!$::tplink} {
  set clk_u [jlk_clock_of_pin "${CORE_TOK}rxf/wp_g_reg*/C"]
  set clk_i [jlk_clock_of_pin "${CORE_TOK}i_rpb_reg*/C"]
  # JC_IDLE_PWR: the controller's GT_PD request synchroniser (pwr/ctl sg, clk_core -> init_clk)
  # is bounded by jccard_idlepwr_constraints; jccard_ip2 (2026-12-05) refused it here unnamed
  set lk_extra {}
  if {$_ipw} { set lk_extra [list "*/jcc_i/pwr/inst/ctl/sg_reg?0?"] }
  set lk_bad [jlk_cdc_audit $CORE_TOK $aclk_clk $clk_u $clk_i "" $lk_extra]
  } else {
  # JC_TP_LINK: tok has no link (HAS_LINK false, no FIFOs); the TP cell's crossings instead
  set clk_i [jlk_clock_of_pin "${CORE_TPL}i_rpb1_reg*/C"]
  set lk_bad [jlk_tp_cdc_audit $CORE_TPL $aclk_clk [jlk_tp_clocks $CORE_TPL] $clk_i]
  }
  puts "JCCARD_LINK_CDC_UNEXPECTED $lk_bad"
  if {$lk_bad != 0} { error "link cdc audit: $lk_bad unexpected crossing(s)" }

  # the a450 split (plan 2026-11-12 Task 9): only when the BD carries aclk_a's MMCM.
  # Every clk_core <-> aclk_a path is bounded datapath-only (hw/jc/a450/a450_cdc.tcl).
  set ::a450_split 0
  # JC_IDLE_PWR: the always-on / gated twin clocks, so the clock-wide CDC bounds cover both
  # (jcc_clk_family in a450_cdc.tcl; jccard_ip3 2026-12-05)
  set ::jcc_twins [expr {$_ipw ? [jccard_idlepwr_twins] : [dict create]}]
  if {[llength [get_cells -quiet -hierarchical -filter {NAME =~ "*/clk_wiz_a/*" && IS_PRIMITIVE == 1 && REF_NAME =~ "MMCM*"}]] > 0} {
    source $repo/hw/jc/a450/a450_cdc.tcl
    lassign [a450_cdc "*/eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C" \
             "*/eng/inst/eng/g_tiled.dut/g_split.u/fast/dist/s_start_reg/C"] ::a450_cc ::a450_ca
    set ::a450_split 1
    # the over-constraint, as the gate applies it (build_a450.tcl): extra setup
    # uncertainty on aclk_a -> aclk_a only; the CDC bounds keep the real period
    if {$ocns ne "none"} {
      set oc_p [get_property PERIOD $::a450_ca]
      set ::jcc_oc_extra [expr {$oc_p - $ocns}]
      if {$::jcc_oc_extra <= 0} { error "-overconstrain $ocns is not below the aclk_a period $oc_p" }
      set ::jcc_oc_clk [get_property NAME $::a450_ca]
      set_clock_uncertainty -setup $::jcc_oc_extra -from $::a450_ca -to $::a450_ca
      puts "JCCARD_OVERCONSTRAIN aclk_a $::jcc_oc_clk period $oc_p timed at $ocns: setup uncertainty +$::jcc_oc_extra (place and route only)"
    }
    set ::a450_tc [regsub {/back/go_r_reg/C$} [get_pins -hierarchical -filter {NAME =~ */eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C}] {}]
    set ::a450_bd [regsub {/eng/inst/eng/g_tiled\.dut/g_split\.u$} $::a450_tc {}]
    if {$::a450_bd eq $::a450_tc} { error "a450: block design instance not found above $::a450_tc" }
    puts "JCCARD_A450_SPLIT on"
    # the split's clock periods, read back after synthesis (jcc_aclk_a_check); under the
    # levers bclk 5.000 ns (200 MHz), found by b225_cdc from gdn_bsplit's own br1 register.
    set pa_got [jcc_aclk_a_check $::a450_ca]
    if {$::jcc_b_levers} {
      # B's clk_core <-> bclk bounds and its job-value / start-toggle bounds: the B gate's
      # own proc (hw/jc/b225/b225_cdc.tcl b225_cdc), on the card's gdn_bsplit cell
      source $repo/hw/jc/b225/b225_cdc.tcl
      set ::b225_bclk_mhz 200
      set ::jcc_bs [get_cells -quiet "$::a450_bd/card/inst/u/gb_split.u_bsplit"]
      if {[llength $::jcc_bs] != 1} { error "B levers: [llength $::jcc_bs] cells named $::a450_bd/card/inst/u/gb_split.u_bsplit" }
      set ::jcc_cb [b225_cdc $::jcc_bs $::a450_cc $::a450_ca]
      set pb_got [get_property PERIOD $::jcc_cb]
      puts "JCCARD_CLOCK bclk [get_property NAME $::jcc_cb] period $pb_got want 5.000"
      if {abs($pb_got - 5.000) > 0.001} { error "bclk period $pb_got ns is not 5.000 (200 MHz)" }
      puts "JCCARD_CLOCKS_OK aclk_a $pa_got bclk $pb_got"
      puts "JCCARD_B_CDC_BOUNDS bsplit $::jcc_bs core [get_property NAME $::a450_cc] bclk [get_property NAME $::jcc_cb]"
      # Task 21 follow-up: the allowed list's names against the SYNTHESISED netlist, before
      # placement (jccard_post.tcl jccard_b_cdc_names): every b225_cdc_rules source and
      # destination, and each seam base register, must name at least one cell; the cells
      # actually driving B's static base inputs are printed either way, so a refusal shows
      # the real names.  Refused here, not as unlisted rows after route.
      foreach {port drv} [jccard_b_base_drivers $::jcc_bs] { puts "JCCARD_B_CDC_NAMES driver $port {$drv}" }
      set bn_roots [list $::jcc_bs "$::a450_bd/card/inst/u/gnmx.u_nfx" "$::a450_bd/fk33_seam_0"]
      foreach c {ld_cdc d_cdc bc_cc0 bc_cc1 bc_ccw} { lappend bn_roots "$::a450_bd/$c" }
      lassign [jccard_b_cdc_names [b225_cdc_rules $::jcc_bs $::a450_bd [jccard_b_base_src $::a450_bd]] \
               $::a450_bd $bn_roots] bn_fail bn_lines
      foreach l $bn_lines { puts "JCCARD_B_CDC_NAMES $l" }
      foreach f $bn_fail { puts "JCCARD_B_CDC_NAMES FAIL $f" }
      if {[llength $bn_fail] > 0} { error "JCCARD_B_CDC_NAMES: [llength $bn_fail] allowed-list name(s) match no synthesised cell (JCCARD_B_CDC_NAMES FAIL lines)" }
      puts "JCCARD_B_CDC_NAMES OK"
    }
    # a450 Task 9b (docs/debugging/2026-11-15_a450-card-split-timing.md, fixes 1 and 7):
    # A's 24 tiles in their HBM ports' columns (the gate's own call), and the aclk_a-side
    # IP (converters, register slices, hbm_sc) beside its ports; checked as PLACED below.
    source $repo/hw/jc/a450/a450_pblocks.tcl
    set npb [a450_pblocks {.*/g_split\.u/fast} "$::a450_bd/hbm/*" \
             {1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 17 18 19 20 21 22 23 24 25}]
    # the aclk_a-side IP: 10 cells, or under JC_B_LEVERS=1 the levers shape's 12 (the grant
    # and C's three converters on SAXI 30, no bc_cdc*; a450_ip_chains_bsplit, the B gate's list)
    if {$::jcc_b_levers} {
      set ::jcc_nip_want 12
      set nip [a450_ip_pblocks [a450_ip_chains_bsplit [a450_re_quote $::a450_bd]]]
    } else {
      set ::jcc_nip_want 10
      set nip [a450_ip_pblocks [a450_ip_chains [a450_re_quote $::a450_bd]]]
    }
    puts "JCCARD_A450_PBLOCKS requested column_pblocks $npb tiles [llength $::a450_pb_expect] ip $nip"
    if {$npb < 2 || [llength $::a450_pb_expect] != 24 || $nip != $::jcc_nip_want} {
      error "a450 floorplan: $npb column pblocks, [llength $::a450_pb_expect] tiles, $nip IP cells (want >= 2, 24, $::jcc_nip_want)"
    }
    # the card (B, C, norms, a_io, the sequencer) in SLR1 (docs/debugging/
    # 2026-11-20_jccard-ajob-card-into-slr0.md): left free, the placer put 26k of its sites
    # into SLR0 on jccard_ajob1b/1c and pushed 5 tiles out of their columns; on jccard_a450s3,
    # which closed the floorplan, it had put 96% of them in SLR1 on its own.
    set cc [get_cells -quiet "$::a450_bd/card"]
    if {[llength $cc] != 1} { error "card pblock: [llength $cc] cells named $::a450_bd/card" }
    set pbc [create_pblock pb_card_slr1]
    add_cells_to_pblock $pbc $cc
    resize_pblock $pbc -add "CLOCKREGION_X0Y4:CLOCKREGION_X7Y7"
    puts "JCCARD_CARD_PBLOCK pb_card_slr1 cell $cc range [get_property GRID_RANGES $pbc]"
    # plan 2026-11-23-b-lanes-nwide Task 6b: B out of pb_card_slr1 into pb_b_slr0, all of
    # SLR0, A's pblocks nested as children (spec section 2.6 rev 3; jccard_bplace.tcl).
    if {$bplace eq "slr0"} { jcc_b_pblock }
    # Task 24b: under the JC_B_LEVERS=1 stamp, the X6 and X7 A pblocks made HARD after
    # jcc_b_pblock nests them, the gate's -ip-hard x6,x7 (jcc_ip_hard, shared with
    # build_b225.tcl): jccard_blanes1 spilled bcgrant and bc_rs1 from X7 into X6 without it
    if {$::jcc_b_levers} { jcc_ip_hard {x6 x7} JCCARD_IP_HARD }
  } else {
    puts "JCCARD_A450_SPLIT off"
    if {$ocns ne "none"} { error "-overconstrain $ocns needs the a450 split (aclk_a); this BD has none" }
    if {$bplace ne "slr1"} { error "-bplace $bplace needs the a450 split (its columns come from the A tile pblocks); this BD has none" }
    if {$::jcc_b_levers} { error "JC_B_LEVERS=1 needs the a450 split (bclk is clk_wiz_a's second output); this BD has none" }
  }

  # the GTG MMCM's site and dedicated route (jc_card.xdc; finding 3): read back, because a
  # filter that matches nothing in an XDC is a CRITICAL WARNING, not a stop.
  set gm [get_cells -quiet -hierarchical -filter {NAME =~ "*gtgclk/*u_mmcm" && IS_PRIMITIVE == 1}]
  if {[llength $gm] != 1} { error "gtg mmcm: [llength $gm] cells match *gtgclk/*u_mmcm" }
  set gn [get_nets -of_objects [get_pins $gm/CLKIN1]]
  puts "JCCARD_GTG_MMCM $gm LOC=[get_property LOC $gm] CLKIN1_net=$gn CDR=[get_property CLOCK_DEDICATED_ROUTE $gn]"
  if {[get_property LOC $gm] ne "MMCM_X0Y2"} { error "gtg mmcm LOC [get_property LOC $gm], not MMCM_X0Y2" }
  if {[get_property CLOCK_DEDICATED_ROUTE $gn] ne "BACKBONE"} { error "gtg mmcm CLKIN1 net CLOCK_DEDICATED_ROUTE is not BACKBONE" }

  # CATTRIP -> compute_halt: RULED asynchronous (task-8 report concern 1; no 2-FF
  # synchroniser module exists for it, and adding one is outside this task's file
  # list), so it is constrained the way the loader's own hbm_cat_trip is: a quasi-
  # static level, false-pathed rather than timed against a meaningless edge
  # relationship. halt_or is the util_vector_logic OR cell gen_jc_card.py's I3 fix
  # added (fix round 1); its Res pin drives eng/compute_halt.
  #
  # Fix round 2026-10-07 (post-synth-audit.md WILL-FAIL 1, PASS-WRONGLY 3). The OR's
  # output is the bus pin Res[0] (C_SIZE 1), so `*halt_or*/Res` matched 0; a glob on
  # `*/halt_or/Res*` with DIRECTION == OUT matches 2 (Res[0] and the inner LUT's
  # Res[0]_INST_0/O). The output pins OF the hierarchical cell match exactly one.
  # MEASURED (jccard5 synth_1): the pin is not a startpoint, and `set_false_path -from`
  # on it is ERROR Constraints 18-513; the real paths through it start at the HBM APB
  # PCLK (clk_out1) and end in eng/card on aclk. So the exception is -through, and it
  # must be seen to land: every setup path through the pin must carry EXCEPTION
  # "False Path", and there must be at least one such path.
  set halt_cell [get_cells -quiet -hierarchical -filter {NAME =~ "*/jcc_i/halt_or" && IS_PRIMITIVE == 0}]
  if {[llength $halt_cell] != 1} { error "expected one halt_or cell, got [llength $halt_cell]" }
  set halt_src [get_pins -quiet -of_objects $halt_cell -filter {DIRECTION == OUT}]
  if {[llength $halt_src] != 1} { error "expected one halt_or output pin, got [llength $halt_src]" }
  set_false_path -through $halt_src
  set hp [get_timing_paths -quiet -setup -through $halt_src -max_paths 1000 -nworst 1]
  set h_fp 0; set h_other {}
  foreach p $hp {
    if {[get_property EXCEPTION $p] eq "False Path"} { incr h_fp } else { lappend h_other "[get_property ENDPOINT_PIN $p]:[get_property EXCEPTION $p]" }
  }
  puts "JCCARD_CATTRIP_PATHS through=[llength $hp] false_path=$h_fp other=[llength $h_other]"
  if {$h_fp == 0 || [llength $h_other] > 0} { error "halt_or false path did not land: false_path=$h_fp other={$h_other}" }
  puts "JCCARD_CATTRIP_FALSE_PATH $halt_src"

  # the clocks and path groups JCCARD_WNS_CLK reads after route (jcc_wclk_setup)
  jcc_wclk_setup $aclk_clk
} err]} { jcc_fail "constraints: $err" }
# the idle-power twins (JC_IDLE_PWR): CLOCK_DELAY_GROUP per twin pair and the controller's
# synchroniser bounds, before placement; the BUFGCE CE pins stay plain single-cycle paths, which
# jccard_idlepwr_check asserts from post_opt_design on (jccard_idlepwr.tcl, review 2026-12-04 I1)
if {$_ipw} { jccard_idlepwr_constrain }

# ---- CDC audit: every endpoint reached across the two clocks that is not one of the
#      ctl core's named synchronisers is UNEXPECTED (jctl_cdc_audit, shared with the
#      ctl OOC route). The loader's own crossings have no equivalent generic audit
#      proc (its build never needed one, being the only other clock in its design);
#      report_cdc below is read for those by eye against jc_loader_timing.tcl's
#      named list until one is written. -----------------------------------------------
set cdc_bad [jctl_cdc_audit $CORE_CTL $aclk_clk [get_clocks tck_user3]]
puts "JCCARD_CDC_UNEXPECTED $cdc_bad"
if {$cdc_bad != 0} { jcc_fail "cdc audit: $cdc_bad unexpected ctl crossing(s)" }

# the GTG refclk ECO (plan D11). The choice is READ FROM jc_card_bd.tcl's GENSTAMP
# (gen_jc_card.py stamps JC_LINK_REFCLK; unset = gtg), not from this process's environment:
# run_card.sh launches Vivado through systemd-run --user, which does not pass the caller's
# environment. A JC_LINK_REFCLK that does reach this process must agree with the stamp.
# gtg: the QPLL the core runs is moved to GTGREFCLK from jc_gtg_clk's 156.25 MHz BUFG. pin
# (no ECO, the QPLL on the IP's nominal AK38/AK39, which the Jungle Cat board does NOT drive)
# is refused here and in gen_jc_card.py (final ruling 2026-11-11): its link could never lock.
set _bdt [open $here/jc_card_bd.tcl]; set _bdtxt [read $_bdt]; close $_bdt
if {![regexp -line {^#\s+env\s+JC_LINK_REFCLK\s*=\s*(\S+)} $_bdtxt -> _stamped]} {
  jcc_fail "jc_card_bd.tcl carries no JC_LINK_REFCLK GENSTAMP line"
}
set _lr [expr {$_stamped eq "(unset)" ? "gtg" : $_stamped}]
if {$_lr ne "gtg"} { jcc_fail "jc_card_bd.tcl was generated with JC_LINK_REFCLK=$_stamped; only gtg is built (AK38/AK39 undriven)" }
if {[info exists ::env(JC_LINK_REFCLK)] && $::env(JC_LINK_REFCLK) ne "" && $::env(JC_LINK_REFCLK) ne $_lr} {
  jcc_fail "JC_LINK_REFCLK=$::env(JC_LINK_REFCLK) here, but jc_card_bd.tcl was generated with $_stamped"
}
puts "JCCARD_LINK_REFCLK $_lr (stamped $_stamped)"
if {$_lr eq "gtg"} {
  if {$::tplink} {
    # JC_TP_LINK: the four SupportLevel-1 cores (aurtp0, 2, 4, 6) own the four quads' COMMONs
    set _ac {}
    foreach k {0 2 4 6} {
      set _c [get_cells -quiet -hierarchical -filter "NAME =~ \"*/jcc_i/aurtp$k\" && IS_PRIMITIVE == 0"]
      if {[llength $_c] != 1} { jcc_fail "gtg eco: [llength $_c] cells match */jcc_i/aurtp$k" }
      lappend _ac [get_property NAME $_c]
    }
    set ::JC_AUR_CELLS $_ac
    set ::JC_AUR_NCOMMON 4
    # an OBJECT, not its name: get_property below refuses a name string (jccard_tp3e,
    # "Invalid option value 'u_bd/jcc_i/aurtp0' specified for 'object'")
    set _ac [get_cells [lindex $_ac 0]]
  } else {
  set _ac [get_cells -quiet -hierarchical -filter {NAME =~ "*/jcc_i/aur" && IS_PRIMITIVE == 0}]
  if {[llength $_ac] != 1} { jcc_fail "gtg eco: [llength $_ac] cells match */jcc_i/aur" }
  }
  set _gp [get_pins -quiet -hierarchical -filter {NAME =~ "*gtgclk/*u_gbg/O"}]
  if {[llength $_gp] != 1} { jcc_fail "gtg eco: [llength $_gp] pins match *gtgclk/*u_gbg/O" }
  set ::JC_AUR_CELL [get_property NAME $_ac]
  set ::JC_GTG_PIN [get_property NAME $_gp]
  if {[catch {source $repo/hw/jc/link/eco_aurora_gtg.tcl} err]} { jcc_fail "gtg eco: $err" }
}
# -impl congestion (jccard7, 2026-10-08): 125 MHz placed at WNS +0.513 but routed at -8.833,
# 49k endpoints, one-LUT paths with ~16 ns of routing in u_arr and A's core: congestion
# detours, not logic depth. Spread placement and aggressive route/phys_opt for that case.
# a450 Task 9b: a split build uses the a450 gate's directives (run a450_hbm_7b_r6), never
# AltSpreadLogic_high, which smeared A's tiles over up to 13 clock regions (fix 2)
if {$::a450_split && $impl ne "explore"} { jcc_fail "JC_A_CLK_SPLIT build with -impl $impl: split builds use -impl explore" }
switch -- $impl {
  explore    { puts "JCCARD_DIRECTIVES opt=ExploreWithRemap place=ExtraTimingOpt phys_opt=AggressiveExplore route=AggressiveExplore post_route_phys_opt=AggressiveExplore" }
  congestion { puts "JCCARD_DIRECTIVES opt=ExploreWithRemap place=AltSpreadLogic_high phys_opt=AggressiveExplore route=AggressiveExplore post_route_phys_opt=AggressiveExplore_if_negative" }
  default    { puts "JCCARD_DIRECTIVES opt=Default place=Default phys_opt=Default route=Default" }
}
if {$impl in {congestion explore}} {
  opt_design -directive ExploreWithRemap
} else {
  opt_design
}
jccard_bscan_check post_opt_design
jccard_sysmon_check post_opt_design $_smw 0
jccard_idlepwr_check post_opt_design $_ipw
# the link CDC bounds, HERE: after the gtg ECO has re-derived the Aurora clocks and after
# opt_design, with the clocks found again from the tok's own registers and the GT's TXOUTCLK
# pin, and every bound anchored to pins and cells (jlk_src), so no later re-derivation can
# orphan one. jlk_exc_audit refuses after route if they did not stay in force.
if {[catch {
  if {!$::tplink} {
  lassign [jlk_clocks $CORE_TOK] clk_u clk_i
  set lk_n [jlk_cdc $CORE_TOK $aclk_clk $clk_u $clk_i]
  puts "JCCARD_LINK_CDC_APPLIED post_opt_design bounds=$lk_n user=[get_property NAME $clk_u] init=[get_property NAME $clk_i]"
  } else {
  set _tpc [jlk_tp_clocks $CORE_TPL]
  set clk_i [jlk_clock_of_pin "${CORE_TPL}i_rpb1_reg*/C"]
  set ::tp_bounds [jlk_tp_cdc $CORE_TPL $aclk_clk $_tpc $clk_i]
  # 8 cores x (4 pointer bounds + 5 level/reset bounds + 1 TXPOL) + 2 init_clk bounds, the clears optional
  if {$::tp_bounds < 8 * 10 + 2} { error "TP link bounds: $::tp_bounds applied, want >= [expr {8 * 10 + 2}]" }
  set _tpcn {}; foreach c $_tpc { lappend _tpcn [get_property NAME $c] }
  puts "JCCARD_LINK_CDC_APPLIED post_opt_design tp_bounds=$::tp_bounds user_clocks=[llength [lsort -unique $_tpcn]]"
  }
} err]} { jcc_fail "link constraints: $err" }
# cb_data / cb_addr (jccard_loop2 root cause 2, MEASURED): eng's codebook write command
# registers each drive all 1536 cbw_d/cbw_a copies in matvec_core (one register per copy,
# by design). Placement pressure from the link logic stretched cb_data_reg[3]'s net to an
# 8.5 ns route (0 logic levels, -0.847 ns; the same RTL met +0.109 on jccard10). Fixed
# card-side, not in the shared engine RTL: force-replicate the 12 drivers after placement
# so each replica sits near its share of the loads. Refuses unless replicas appear.
proc jcc_cbdata_repl {} {
  set flt {(NAME =~ "*/eng/inst/eng/cb_data_reg*" || NAME =~ "*/eng/inst/eng/cb_addr_reg*") && REF_NAME =~ FD*}
  set regs [get_cells -quiet -hierarchical -filter $flt]
  set orig {}
  foreach c $regs { if {[string first "_replica" [get_property NAME $c]] < 0} { lappend orig $c } }
  if {[llength $orig] != 12} { jcc_fail "cb_data replication: [llength $orig] cb_data/cb_addr registers, expected 12 (8 + 4)" }
  set nets [get_nets -of_objects [get_pins -of_objects $orig -filter {REF_PIN_NAME == Q}]]
  set loads {}
  foreach n $nets { lappend loads [llength [get_pins -leaf -of_objects $n -filter {DIRECTION == IN}]] }
  set lmin [tcl::mathfunc::min {*}$loads]
  set before [llength $regs]
  phys_opt_design -force_replication_on_nets $nets
  set after [llength [get_cells -quiet -hierarchical -filter $flt]]
  if {$after <= $before} { jcc_fail "cb_data replication: no replica created (drivers $before -> $after)" }
  puts "JCCARD_CBDATA_REPL nets=[llength $nets] loads=$lmin..[tcl::mathfunc::max {*}$loads] drivers=$before->$after"
}
# one GT channel, at the measured lane's site (spec 1b.2: die 0 X0Y0 TX -> die 1 X0Y0 RX),
# checked right after placement, before routing is paid for
proc jcc_gt_loc_check {} {
  set gts [get_cells -hierarchical -filter {REF_NAME == GTYE4_CHANNEL}]
  set cms [get_cells -quiet -hierarchical -filter {REF_NAME == GTYE4_COMMON}]
  # JC_TP_LINK (Task 7): the eight measured channels and one COMMON per quad (jccard_gt_loc_verdict)
  lassign [jccard_gt_loc_verdict $::tplink [get_property LOC $gts] [get_property LOC $cms]] ok det
  if {!$ok} { jcc_fail "GT placement: $det" }
  puts "JCCARD_GT_LOC [get_property LOC $gts] commons [get_property LOC $cms]"
}
# the a450 floorplan as PLACED (fix 1): every HBM site assumption, every pblock non-empty,
# every tile and IP cell placed, with >= A450PB_MIN_IN of its sites in its column (the
# pblocks are soft: hw/jc/a450/a450_pblocks.tcl a450_pblocks_placed has the measurement);
# a border-port tile's column is its two-column pblock's pair, counted by the same proc
# (A450PB_BORDER, docs/debugging/2026-11-28_a450-border-port-tiles.md), so the card and the
# gates share one rule; refused before routing is paid for
proc jcc_a450_placed {} {
  if {![info exists ::a450_split] || !$::a450_split} { return }
  set vb [a450_pblocks_verify]
  lassign [a450_pblocks_placed] bad npb nt ni smin
  set bad [concat $vb $bad]
  puts "JCCARD_A450_PBLOCKS placed pblocks $npb tiles_inside $nt ip_inside $ni min_in_column [format %.3f $smin] failures [llength $bad]"
  foreach b $bad { puts "JCCARD_A450_PBLOCKS_BAD $b" }
  foreach w $::a450_pb_warn { puts "JCCARD_A450_PBLOCKS_WARN $w" }
  set cl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ $::a450_bd/card/* && LOC != \"\""]
  set s0 0; set s1 0
  foreach r [get_property CLOCK_REGION [get_sites -quiet -of_objects $cl]] {
    if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} { incr s0 } else { incr s1 }
  }
  puts "JCCARD_CARD_SLR sites_slr0 $s0 sites_slr1 $s1"
  if {[llength $bad] > 0 || $nt != 24 || $ni != $::jcc_nip_want} {
    # keep the refused placement for diagnosis (jccard_ajob1b, 2026-11-20: the refusal left
    # nothing to inspect and a rerun cost 1.5 h)
    write_checkpoint -force $::bd/placed_refused.dcp
    puts "JCCARD_A450_PLACED_DCP $::bd/placed_refused.dcp"
    jcc_fail "a450 floorplan after placement: [llength $bad] failure(s), $nt/24 tiles, $ni/$::jcc_nip_want IP cells inside"
  }
}
if {$impl eq "explore"} {
  place_design -directive ExtraTimingOpt
  jcc_a450_placed
  jcc_b_placed
  jcc_gt_loc_check
  jcc_cbdata_repl
  phys_opt_design -directive AggressiveExplore
  route_design -directive AggressiveExplore
} elseif {$impl eq "congestion"} {
  place_design -directive AltSpreadLogic_high
  jcc_gt_loc_check
  jcc_cbdata_repl
  phys_opt_design -directive AggressiveExplore
  route_design -directive AggressiveExplore
} else {
  place_design
  jcc_gt_loc_check
  jcc_cbdata_repl
  phys_opt_design
  route_design
}
set post_wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
# Task 1 fix round 1 (I1): these two reports are captured before the over-constraint is
# released (below, just before the checkpoint) -- while it is still in force they are
# timed at the tightened aclk_a period, not the real one.  Give them a distinct, _OC
# name whenever that is the case, so no tool mistakes either for a real-period result;
# JCCARD_WNS below, after release, is the only aclk_a-period truth for the gate.
if {[info exists ::jcc_oc_clk]} {
  puts "JCCARD_POST_ROUTE_WNS_OC $post_wns"
} else {
  puts "JCCARD_POST_ROUTE_WNS $post_wns"
}
if {$impl eq "explore" || ($impl eq "congestion" && $post_wns < 0)} {
  phys_opt_design -directive AggressiveExplore
  set post_physopt_wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
  if {[info exists ::jcc_oc_clk]} {
    puts "JCCARD_POST_ROUTE_PHYSOPT_WNS_OC $post_physopt_wns"
  } else {
    puts "JCCARD_POST_ROUTE_PHYSOPT_WNS $post_physopt_wns"
  }
}
# release the over-constraint (Task 1): the checkpoint, every report, JCCARD_WNS and the
# bitstream are timed at the real aclk_a period.  Refused unless the worst aclk_a ->
# aclk_a setup slack moves by exactly the uncertainty removed, which is the proof it was
# in force through place and route.
# I2 (fix round 1, controller-rejected: no change to the landing value): -setup 0 here
# is Vivado's own default user clock uncertainty, not a new, more lenient override --
# no XDC in this repo sets one on aclk_a (grep -rn "set_clock_uncertainty" hw/jc/
# hw/fk33/ shows none before this diff), so releasing to 0 restores the same default
# aclk_a already ran under before --overconstrain-ns was applied, not a looser one.
if {[info exists ::jcc_oc_clk]} {
  set oc_c [get_clocks $::jcc_oc_clk]
  set oc_w0 [get_property SLACK [get_timing_paths -setup -from $oc_c -to $oc_c -max_paths 1 -nworst 1]]
  set_clock_uncertainty -setup 0 -from $oc_c -to $oc_c
  set oc_w1 [get_property SLACK [get_timing_paths -setup -from $oc_c -to $oc_c -max_paths 1 -nworst 1]]
  puts "JCCARD_OVERCONSTRAIN_RELEASED aclk_a slack $oc_w0 at the over-constraint, $oc_w1 at the real period (removed $::jcc_oc_extra)"
  if {$oc_w0 eq "" || $oc_w1 eq "" || abs(($oc_w1 - $oc_w0) - $::jcc_oc_extra) > 0.002} {
    jcc_fail "over-constraint release: aclk_a slack moved [expr {$oc_w1 - $oc_w0}], expected $::jcc_oc_extra"
  }
}
write_checkpoint -force $bd/jc_card_routed.dcp
} else {
# ==== RESUME FROM THE ROUTED CHECKPOINT (Task 24c) ============================================
# jccard_blanes2 routed with 0 routing errors and was refused at the B CDC read-back (done_tsd
# pruned on the card) with bclk -> aclk_a at -0.139 on the quasi-static base paths, which
# Task 24c bounds (b225_cdc_lbase).  Timing exceptions change analysis only, so the routed
# netlist is finished here rather than re-placed (ruling, ledger 2026-11-30).  What the
# checkpoint carries: the netlist, placement, routing and every constraint the flow applied
# (the dcp stores them), with the over-constraint already released (checked below).  What it
# does not carry: the lbase bound, applied here exactly as b225_cdc now applies it.
if {![file exists $resume]} { jcc_fail "resume: no checkpoint $resume" }
if {![file exists $bdstamp]} { jcc_fail "resume: no stamp file $bdstamp" }
set _rsha [lindex [exec sha256sum $resume] 0]
open_checkpoint $resume
puts "JCCARD_RESUMED_FROM $resume $_rsha"
if {[catch {
  set _fh [open $bdstamp]; set _st [read $_fh]; close $_fh
  if {![regexp -line {^#\s+env\s+JC_B_LEVERS\s*=\s*(\S+)} $_st -> _blv]} { error "$bdstamp carries no JC_B_LEVERS GENSTAMP line" }
  set ::jcc_b_levers [expr {$_blv eq "1"}]
  puts "JCCARD_B_LEVERS_STAMP $_blv (resume: $bdstamp)"
  # JC_SYSMON from the original build's stamp (jccard_sysmon_stamp's rule, inline: the original
  # build already refused a bad value); the census before write_bitstream uses it
  set _smw 0
  if {[regexp -line {^#\s+env\s+JC_SYSMON\s*=\s*(\S+)} $_st -> _smv]} { set _smw [expr {$_smv eq "1"}] }
  puts "JCCARD_SYSMON_STAMP $_smw (resume: $bdstamp)"
  # JC_IDLE_PWR the same way (inline), for the census before write_bitstream
  set _ipw 0
  if {[regexp -line {^#\s+env\s+JC_IDLE_PWR\s*=\s*(\S+)} $_st -> _ipv]} { set _ipw [expr {$_ipv eq "1"}] }
  puts "JCCARD_IDLEPWR_STAMP idle=$_ipw (resume: $bdstamp)"
  # JC_TOK_CONT from the same stamp (2026-12-04, pcont review M8): the resume has no synthesis
  # log to read the CONTINUE generics from (the original build's lever block did that), so it
  # states what the stamp says and run_card.sh's post-build gate checks it against PROVENANCE.txt
  set _tcr 0
  if {[regexp -line {^#\s+env\s+JC_TOK_CONT\s*=\s*(\S+)} $_st -> _tcv]} { set _tcr [expr {$_tcv eq "1"}] }
  puts "JCCARD_TOK_CONT_RESUMED JC_TOK_CONT=$_tcr (resume: $bdstamp)"
  source $repo/hw/jc/loader/jc_loader_timing.tcl
  source $repo/hw/jc/ctl/jc_ctl_timing.tcl
  source $repo/hw/jc/link/jc_link_timing.tcl
  set aclk_clk [get_clocks -of_objects [jcl_pins "${CORE_LOADER}sync/pub_reg/C"]]
  set aclk_p [get_property PERIOD $aclk_clk]
  puts "JCCARD_ACLK $aclk_clk period $aclk_p"
  if {abs($aclk_p - 1000.0 / $clk_mhz) > 0.001} { error "aclk period $aclk_p, expected [format %.3f [expr {1000.0 / $clk_mhz}]] (clk_core must be $clk_mhz MHz)" }
  set ::a450_split 0
  if {[llength [get_cells -quiet -hierarchical -filter {NAME =~ "*/clk_wiz_a/*" && IS_PRIMITIVE == 1 && REF_NAME =~ "MMCM*"}]] > 0} {
    source $repo/hw/jc/a450/a450_cdc.tcl
    # the two clocks a450_cdc finds, from the same two pins, without re-applying its bounds
    # (the checkpoint has them; a450_start_readback below reads them back by REQUIREMENT)
    set ::a450_cc [get_clocks -quiet -of_objects [a450_cdc_one "core pin" "*/eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C"]]
    set ::a450_ca [get_clocks -quiet -of_objects [a450_cdc_one "aclk pin" "*/eng/inst/eng/g_tiled.dut/g_split.u/fast/dist/s_start_reg/C"]]
    if {[llength $::a450_cc] != 1 || [llength $::a450_ca] != 1 || $::a450_cc eq $::a450_ca} { error "clocks '$::a450_cc' and '$::a450_ca' are not two distinct clocks" }
    set ::a450_split 1
    set ::a450_tc [regsub {/back/go_r_reg/C$} [get_pins -hierarchical -filter {NAME =~ */eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C}] {}]
    set ::a450_bd [regsub {/eng/inst/eng/g_tiled\.dut/g_split\.u$} $::a450_tc {}]
    if {$::a450_bd eq $::a450_tc} { error "a450: block design instance not found above $::a450_tc" }
    puts "JCCARD_A450_SPLIT on"
    set pa_got [jcc_aclk_a_check $::a450_ca]
    # REAL PERIODS: the full flow released the aclk_a over-constraint before writing the
    # checkpoint.  Releasing again (setup uncertainty 0 on aclk_a -> aclk_a, the release's own
    # command) must move the worst aclk_a slack by nothing; any move means the checkpoint was
    # still over-constrained, and is refused.
    set _w0 [get_property SLACK [get_timing_paths -setup -from $::a450_ca -to $::a450_ca -max_paths 1 -nworst 1]]
    set_clock_uncertainty -setup 0 -from $::a450_ca -to $::a450_ca
    set _w1 [get_property SLACK [get_timing_paths -setup -from $::a450_ca -to $::a450_ca -max_paths 1 -nworst 1]]
    puts "JCCARD_RESUME_REAL_PERIODS aclk_a slack $_w0 as checkpointed, $_w1 with setup uncertainty 0"
    if {$_w0 eq "" || $_w1 eq "" || abs($_w1 - $_w0) > 0.002} { error "the checkpoint is not at the real aclk_a period (slack $_w0 -> $_w1)" }
  } else {
    puts "JCCARD_A450_SPLIT off"
    if {$::jcc_b_levers} { error "JC_B_LEVERS=1 needs the a450 split (bclk is clk_wiz_a's second output); this checkpoint has none" }
  }
  if {$::jcc_b_levers} {
    source $repo/hw/jc/b225/b225_cdc.tcl
    set ::b225_bclk_mhz 200
    set ::jcc_bs [get_cells -quiet "$::a450_bd/card/inst/u/gb_split.u_bsplit"]
    if {[llength $::jcc_bs] != 1} { error "B levers: [llength $::jcc_bs] cells named $::a450_bd/card/inst/u/gb_split.u_bsplit" }
    set ::jcc_cb [get_clocks -quiet -of_objects [b225_one "bclk pin" "$::jcc_bs/br1_reg/C"]]
    if {[llength $::jcc_cb] != 1 || $::jcc_cb eq $::a450_cc} { error "bclk '$::jcc_cb' is not one clock distinct from clk_core" }
    set pb_got [get_property PERIOD $::jcc_cb]
    puts "JCCARD_CLOCK bclk [get_property NAME $::jcc_cb] period $pb_got want 5.000"
    if {abs($pb_got - 5.000) > 0.001} { error "bclk period $pb_got ns is not 5.000 (200 MHz)" }
    puts "JCCARD_CLOCKS_OK aclk_a $pa_got bclk $pb_got"
    # the constraint the checkpoint does not carry (Task 24c), on the routed netlist, its
    # phys_opt replicas included (b225_lbase_srcs matches j_layer_reg*_psdsp_*)
    b225_cdc_lbase $::jcc_bs $::jcc_cb $::a450_ca
  }
  jcc_wclk_setup $aclk_clk
} err]} { jcc_fail "resume: $err" }
puts "JCCARD_RESUME_SETUP_DONE"
}
# ==== POST-ROUTE: shared by the full flow and the resume, unchanged ==========================
# the link bounds must still be in force on the routed design (written first, so a refusal
# leaves the checkpoint to read): every path user_clk/init_clk <-> aclk under a datapath-only
# max delay, and no "(unsafe)" clock-interaction row between them.
if {[catch {
  if {!([info exists ::tplink] && $::tplink)} {
  lassign [jlk_clocks $CORE_TOK] clk_u clk_i
  set lk_exc [jlk_exc_audit $aclk_clk $clk_u $clk_i]
  } else {
  set lk_exc [jlk_tp_exc_audit $aclk_clk [jlk_tp_clocks $CORE_TPL]]
  }
} err]} { jcc_fail "link exception audit: $err" }
puts "JCCARD_LINK_EXC_AUDIT bad=$lk_exc"
if {$lk_exc != 0} { jcc_fail "link cdc bounds not in force after route: $lk_exc failure(s) (JCLINK_EXC_* lines)" }
# JC_TP_LINK (Task 7): the phase 3 card's own verdict line, only after its log checks
# (JCCARD_TP_LINK_LOG_OK), its placement (jcc_gt_loc_check: eight channels, four COMMONs), its FIFO
# bounds (jlk_tp_cdc) and their post-route audit (jlk_tp_exc_audit) have all passed
if {[info exists ::tplink] && $::tplink} {
  puts "JCCARD_TP_LINK_OK cores=8 channels=X0Y0,2,4,6,8,10,12,14 commons=4 bounds=post_opt(JCCARD_LINK_CDC_APPLIED) exc_bad=$lk_exc"
}
# the split's two start-crossing reset paths (rst->ar1, tog->s1), read back on the routed
# design exactly as the a450 gate reads them (a450_start_readback, hw/jc/a450/a450_cdc.tcl;
# final review I3): each must carry its one-aclk_a-period bound (not the clock-wide two),
# meet it, and their skew must stay under one period, which is the only thing that makes
# ar3's one edge of margin real (rtl/mv4i_tcore.vhd RESETS).  Refused like the link bounds.
if {[info exists ::a450_split] && $::a450_split} {
  lassign [a450_start_readback $::a450_tc] a4_prst a4_ptog a4_pa a4_skew a4_sf
  foreach a4_p [list $a4_prst $a4_ptog] a4_tag {RSTAR1 TOGS1} {
    if {$a4_p eq ""} { continue }
    puts "JCCARD_A450_$a4_tag SLACK [get_property SLACK $a4_p] REQ [get_property REQUIREMENT $a4_p] DELAY [get_property DATAPATH_DELAY $a4_p] LEVELS [get_property LOGIC_LEVELS $a4_p] START [get_property STARTPOINT_PIN $a4_p] END [get_property ENDPOINT_PIN $a4_p]"
  }
  if {$a4_prst ne ""} { puts "JCCARD_A450_RSTSKEW $a4_skew PERIOD $a4_pa" }
  foreach a4_f $a4_sf { puts "JCCARD_A450_START_FAIL $a4_f" }
  if {[llength $a4_sf] > 0} { jcc_fail "a450 start-crossing read-back: [llength $a4_sf] failure(s) (JCCARD_A450_START_FAIL lines)" }
}
# B's crossings (Task 21), read back on the routed design by the gate's own proc
# (b225_cdc_readback): the start toggle, the two done toggles, the job values and byexp,
# each at one bclk period by REQUIREMENT and met.  Refused like the a450 start read-back.
if {[info exists ::jcc_bs]} {
  # done_tsd may be ABSENT on the card (Task 24c): nothing loads bst_done, so u_tsd is pruned;
  # ABSENT also needs no load on gdn_bsplit's bst_done_i output (24b/24c review)
  lassign [b225_cdc_readback $::jcc_bs $::a450_cc $::jcc_cb $::a450_ca {{done_tsd bst_done_i}}] b_bl b_bf
  foreach l $b_bl { puts "JCCARD_B_BCDC $l" }
  foreach f $b_bf { puts "JCCARD_B_BCDC_FAIL $f" }
  if {[llength $b_bf] > 0} { jcc_fail "B cdc read-back: [llength $b_bf] failure(s) (JCCARD_B_BCDC_FAIL lines)" }
}

set rp $bd/reports
file mkdir $rp
report_route_status -file $rp/route_status.rpt
report_utilization -file $rp/utilization.rpt
report_utilization -hierarchical -file $rp/utilization_hier.rpt
report_timing_summary -max_paths 20 -report_unconstrained -file $rp/timing_summary.rpt
report_clock_interaction -file $rp/clock_interaction.rpt
report_clocks -file $rp/clocks.rpt
report_cdc -details -file $rp/cdc.rpt
report_cdc -file $rp/cdc_summary.rpt
# a constraint left naming an object that no longer exists makes report_exceptions an ERROR
# (jccard_loop2: Constraints 18-396, the pre-ECO "-from user_clk" bounds): a refusal, by name
if {[catch {
  report_exceptions -file $rp/exceptions.rpt
  report_exceptions -ignored -file $rp/exceptions_ignored.rpt
} err]} { jcc_fail "report_exceptions: $err" }
report_bus_skew -file $rp/bus_skew.rpt
report_methodology -file $rp/methodology.rpt
report_drc -file $rp/drc.rpt
report_pulse_width -all -file $rp/pulse_width.rpt
check_timing -file $rp/check_timing.rpt

# report_bus_skew (fix round 2026-10-07, post-synth-audit.md PASS-WRONGLY 4): the gray
# pointers' set_bus_skew (jcl_cdc, jctl_cdc) and the jtag_axi/dbg_hub XPM FIFOs are not
# timing paths, so the WNS gate below never sees them. Every constraint row of the
# summary must parse and none may have negative slack. Floor 4: the loader's two gray
# buses and the ctl's two (jcl_cdc/jctl_cdc each call set_bus_skew twice).
# A constraint with no paths ("NA") is refused too: it checks nothing.
lassign [jccard_bus_skew_parse [report_bus_skew -return_string]] bs_ids bs_rows bs_neg bs_worst bs_na
puts "JCCARD_BUS_SKEW constraints=$bs_ids rows=$bs_rows violated=$bs_neg worst=$bs_worst no_paths=$bs_na"
if {$bs_ids < 4 || $bs_rows != $bs_ids || $bs_neg > 0} {
  jcc_fail "bus skew: constraints=$bs_ids rows=$bs_rows violated=$bs_neg worst=$bs_worst no_paths=$bs_na"
}

# report_cdc's own severity classification (fix round 2026-10-07, post-synth-audit.md
# PASS-WRONGLY 6): a Critical row is allowed ONLY when its DESTINATION is the first stage
# of a named synchroniser (the loader's, the ctl's and the tok's, anchored on their own
# hierarchy) AND its rule is not one refused everywhere (CDC-10; see jccard_cdc_scan).
# The previous scan whitelisted a line when a known name appeared anywhere in it, so a
# Critical crossing FROM a synchroniser register TO an unsynchronised one passed on its
# Source column (masked in practice: the report's own summary row `CDC-1 Critical <n>`
# names no synchroniser, so that scan refused every Critical crossing, even the named
# ones). The Critical rows parsed must also add up to the count the report's own
# summary table states, so a row the parse missed is a refusal, not a pass
# (jccard_cdc_scan in jccard_post.tcl, tested against the loader's real cdc.rpt).
set fh [open $rp/cdc.rpt]; set cdc_txt [read $fh]; close $fh
set CDC_DST_OK {}
foreach sy {sync/st_r_reg sync/tgl_s1_reg sync/ack_s1_reg fifo/wp_g_s1_reg fifo/rp_g_s1_reg
           trst_s1_reg trip_s1_reg dnar/} { lappend CDC_DST_OK "${CORE_LOADER}${sy}*" }
foreach sy {sync/st_r_reg sync/tgl_s1_reg sync/ack_s1_reg rak_s1_reg fifo/wp_g_s1_reg
           fifo/rp_g_s1_reg rram_reg} { lappend CDC_DST_OK "${CORE_CTL}${sy}*" }
# the token loop's synchroniser first stages (rtl/jc_tok_top.vhd, the list jlk_cdc_audit
# names; 2026-11-11), anchored on the tok hierarchy so a crossing into one of them is
# reported BY NAME. Naming one does not make every Critical at it pass: jccard_cdc_scan
# refuses a CDC-10 (combinational logic before the synchroniser) wherever it lands.
foreach sy {s_tx_reg s_rx_reg s_pll_reg s_gtg_reg s_ovf_reg u_rst_s_reg u_pol_reg
           i_rpb_reg i_pma_reg i_lck_reg txf/wp_g_s1_reg txf/rp_g_s1_reg txf/clr_r_s1_reg
           txf/clr_a_s1_reg rxf/wp_g_s1_reg rxf/rp_g_s1_reg rxf/clr_r_s1_reg
           rxf/clr_a_s1_reg} { lappend CDC_DST_OK "${CORE_TOK}${sy}*" }
# JC_TP_LINK: the TP cell's synchroniser first stages (jlk_tp_allowed), by name, the same way
if {[info exists ::tplink] && $::tplink} { foreach k [jlk_tp_allowed $CORE_TPL] { lappend CDC_DST_OK $k } }
lassign [jccard_cdc_scan $cdc_txt $CDC_DST_OK] crit_sum crit_rows crit_unknown crit_named
# a450 Task 9b (fix 6): under the split, the Critical rows at no named synchroniser are read
# against the a450 gate's allowed list (a450_cdc_rules; the stub_* rules name the gate's job
# stub, which the card does not have) plus the card's own (jccard_a450_rules); CDC-10 is
# refused by id before any rule is tried.  What is left is unknown, as before.
if {[info exists ::a450_split] && $::a450_split} {
  set a4r [jccard_a450_rules $::a450_bd $::a450_tc]
  foreach r [a450_cdc_rules $::a450_tc "<no stub on the card>"] {
    if {![string match "stub_*" [lindex $r 0]]} { lappend a4r $r }
  }
  # Task 21: under JC_B_LEVERS=1, B's Critical rows are read against the B gate's list too
  # (b225_cdc_rules, with the card's seam as the static base source)
  if {[info exists ::jcc_b_levers] && $::jcc_b_levers} {
    foreach r [b225_cdc_rules $::jcc_bs $::a450_bd [jccard_b_base_src $::a450_bd]] { lappend a4r $r }
  }
  lassign [jccard_a450_cdc_split $crit_unknown $a4r] a4hits a4ref crit_unknown
  foreach lab [lsort [dict keys $a4hits]] { puts "JCCARD_CDC_A450_RULE $lab [dict get $a4hits $lab]" }
  foreach l $a4ref { puts "JCCARD_CDC_A450_REFUSED $l" }
  set a4n 0; foreach lab [dict keys $a4hits] { incr a4n [dict get $a4hits $lab] }
  puts "JCCARD_CDC_A450 allowed $a4n refused [llength $a4ref] unknown [llength $crit_unknown]"
  if {[llength $a4ref] > 0} { jcc_fail "report_cdc: [llength $a4ref] critical crossing(s) of a refused kind (CDC-10) in the split-on design (JCCARD_CDC_A450_REFUSED)" }
}
# the CATTRIP halt's rows (jccard_cattrip_cdc_split, 2026-12-05): from the HBM APB PCLK,
# False Path, CDC-1, into one of the halt_or output's endpoints, and each with a setup path
# from that source through the halt_or output. Re-found here so the resume has it too.
lassign [jccard_cattrip_cdc_check $crit_unknown] ct_ok ct_dst crit_unknown
foreach l $ct_ok { puts "JCCARD_CDC_CATTRIP $l" }
puts "JCCARD_CDC_CATTRIP_ALLOWED [llength $ct_ok] endpoints=[llength $ct_dst]"
foreach l $crit_unknown { puts "JCCARD_CDC_REPORT_UNKNOWN $l" }
# the B scan (Task 21): every Critical AND Warning row of report_cdc that starts or ends on B
# (the split B, gnmx, the grant, C's converters) must be on the B gate's allowed list
# (b225_cdc_rules, plus the IP FIFO rules), and every label the gate requires
# (b225_cdc_need) must be hit, or the scan is vacuous.  Beside the link CDC audit's
# JCCARD_LINK_CDC_UNEXPECTED, as its own count.
if {[info exists ::jcc_b_levers] && $::jcc_b_levers} {
  set b_rules [concat [b225_cdc_rules $::jcc_bs $::a450_bd [jccard_b_base_src $::a450_bd]] [a450_cdc_ip_rules $::a450_bd]]
  lassign [jccard_b_cdc_eval $cdc_txt $b_rules [jccard_b_touch_re $::a450_bd] [b225_cdc_need]] b_unexp b_miss b_hits b_cnt
  # the gate's summary-count rule (a450_cdc_verdict): Critical+Warning stated == rows parsed
  foreach l $b_cnt { puts "JCCARD_B_CDC_COUNT $l" }
  if {[llength $b_cnt] > 0} { jcc_fail "B report_cdc: [join $b_cnt {; }]" }
  foreach lab [lsort [dict keys $b_hits]] { puts "JCCARD_B_CDC_RULE $lab [dict get $b_hits $lab]" }
  foreach l $b_unexp { puts "JCCARD_B_CDC_UNLISTED $l" }
  foreach n $b_miss { puts "JCCARD_B_CDC_MISSING $n" }
  puts "JCCARD_B_CDC_UNEXPECTED [llength $b_unexp]"
  if {[llength $b_unexp] > 0} { jcc_fail "B report_cdc: [llength $b_unexp] crossing(s) on B not on the allowed list (JCCARD_B_CDC_UNLISTED)" }
  if {[llength $b_miss] > 0} { jcc_fail "B report_cdc: no row for [join $b_miss {, }] (vacuous, or the crossing moved)" }
}
set crit_bad [llength $crit_unknown]
set crit_nref 0
foreach n $crit_named {
  lassign $n v id pat row
  if {$v eq "refused"} { incr crit_nref }
  puts "JCCARD_CDC_REPORT_NAMED [string toupper $v] $id at $pat: $row"
}
puts "JCCARD_CDC_REPORT_CRITICAL summary=$crit_sum rows=$crit_rows unknown=$crit_bad named=[llength $crit_named] named_refused=$crit_nref"
if {$crit_rows != $crit_sum} { jcc_fail "report_cdc: summary states $crit_sum critical, $crit_rows detail rows parsed" }
if {$crit_bad > 0} { jcc_fail "report_cdc: $crit_bad critical crossing(s) whose destination is not a named synchroniser" }
if {$crit_nref > 0} { jcc_fail "report_cdc: $crit_nref critical crossing(s) at a named synchroniser of a refused kind (JCCARD_CDC_REPORT_NAMED REFUSED)" }

set rs [report_route_status -return_string]
if {![regexp {routing errors[ .]*:\s*(\d+)} $rs -> nerr] || $nerr != 0} { jcc_fail "route status" }
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "JCCARD_WNS $wns"
puts "JCCARD_WHS $whs"
# per clock (Task 21, R32): the worst setup slack of each clock's own path group, at the real
# periods (the over-constraint was released above): clk_core always, aclk_a under the
# split, bclk under JC_B_LEVERS=1.  A clock with no path, or a negative slack, is refused as
# JCCARD_WNS is (allow_neg overrides the negative, never the missing path).
set wclk_neg {}
foreach {tag ck} $::jcc_wclk {
  set p [get_timing_paths -quiet -setup -max_paths 1 -nworst 1 -group [get_property NAME $ck]]
  set w [expr {[llength $p] == 1 ? [get_property SLACK $p] : ""}]
  puts "JCCARD_WNS_CLK $tag [expr {$w eq "" ? "none" : $w}]"
  if {$w eq ""} { jcc_fail "timing: no setup path in clock group $tag ([get_property NAME $ck])" }
  if {$w < 0} { lappend wclk_neg "$tag $w" }
}
# refused here, before the card-wide WHS/WNS checks, so a negative clock is refused by
# JCCARD_WNS_CLK itself and not only through JCCARD_WNS (Task 21 review minor 2)
if {[llength $wclk_neg] > 0} {
  if {!$allow_neg} { jcc_fail "timing per clock: [join $wclk_neg {, }] < 0 (pass allow_neg on -tclargs to override)" }
  puts "JCCARD_WNS_CLK_NEGATIVE_ALLOWED [join $wclk_neg {, }]"
}
if {$whs eq "" || $whs < 0} { jcc_fail "timing WHS=$whs (hold violations are never waived by allow_neg)" }
if {$wns eq ""} { jcc_fail "timing WNS=$wns" }
if {$wns < 0} {
  if {!$allow_neg} { jcc_fail "timing WNS=$wns < 0 (pass allow_neg on -tclargs to override)" }
  puts "JCCARD_WNS_NEGATIVE_ALLOWED $wns"
}

jccard_bscan_check pre_write_bitstream
jccard_sysmon_check pre_write_bitstream $_smw 1
jccard_idlepwr_check pre_write_bitstream $_ipw
write_bitstream -force $bd/jc_card.bit
write_debug_probes -force $bd/jc_card.ltx
if {![file exists $bd/jc_card.bit]} { jcc_fail "no bitstream" }
puts "JCCARD_BIT $bd/jc_card.bit"
puts "JCCARD_LTX [expr {[file exists $bd/jc_card.ltx] ? "$bd/jc_card.ltx" : "none"}]"
puts "JCCARD_DONE"
