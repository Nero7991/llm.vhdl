# hw/jc/card/census_n1_card.tcl -- the JC card module (fk33_card over fk33_llama_top) as
# ONE synthesis context, for the N1 levers' memory census (plan
# docs/superpowers/plans/2026-12-02-jc-n1-levers.md, Vivado rows 1-2).
#
# WHY THE CARD MODULE.  C_GRP_WIDE changes how gcr writes qg_buf / kin_buf / vin_buf (a
# group of LANES elements a cycle into the narrow arm's array) and adds u_cyb; those
# arrays are signals of a generate inside fk33_llama_top, so no smaller entity holds the
# thing itself.  fk33_llama_top alone at 9B never finished elaboration (ooc_c_in_card.tcl),
# but the JC card's jcc_card_0 synthesis (this same top at 27B, levers patch applied)
# finishes in ~12 min at ~7 GB (jccard_normw1 runme.log), so this repeats exactly that
# run: the source list of jccard_normw1's jcc_card_0_synth_1/jcc_card_0.tcl, in a tree
# prepared as run_card.sh prepares $SRC (levers_off.patch applied, gen_fk33_card.py and
# gen_jc_card.py run with the card's environment).  Synthesis only: no implementation, no
# hardware.
#
#   vivado -mode batch -nojournal -notrace -log <out>/<arm>.log \
#     -source census_n1_card.tcl -tclargs <prepared tree> <out> <arm> -nonce <v>
#
# Sentinels (anchored, every line prefixed):
#   ^N1CENSUS_NONCE <v>                 first line
#   ^N1CENSUS_GEN <generic> <value>     B_GRP_WIDE / C_GRP_WIDE as fk33_card.vhd binds them
#   ^N1CENSUS <arm> TOTAL LUT <n> LUTRAM <n> FF <n> RAMB36 <n> RAMB18 <n> URAM <n> DSP <n>
#   ^N1MEM <arm> <object> RAMB36 <n> RAMB18 <n> LUTRAM_MACROS <n> FF <n>
#       object = qg_buf, kin_buf, vin_buf (narrow C), qgw_mem, kiw_mem, viw_mem (C_GRP_WIDE),
#       u_cyb (C) and u_mq_cv, u_mq_q, u_mb, u_ma, u_mz,
#       u_my (B), counted from cell NAMES in the netlist (RAMB36E2 / RAMB18E2 / RAM*M*
#       macros / FD*): a memory that left block RAM shows RAMB 0 with FF or LUTRAM > 0.
#   ^N1CENSUS_DONE                      last line
# A Tcl error ends the run without N1CENSUS_DONE; gate on that, never on the exit code.

proc n1_fail {m} { puts "N1CENSUS_FAIL $m"; exit 1 }
set src [file normalize [lindex $argv 0]]
set out [file normalize [lindex $argv 1]]
set arm [lindex $argv 2]
set ni [lsearch -exact $argv -nonce]
if {$ni < 0} { n1_fail "no -nonce" }
puts "N1CENSUS_NONCE [lindex $argv [expr {$ni + 1}]]"
set part xcvu35p-fsvh2104-2L-e
file mkdir $out

# jccard_normw1's jcc_card_0 synthesis source list, verbatim and in its order
set SRCS {
  hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd
  rtl/llama_map_pkg.vhd rtl/util_pkg.vhd rtl/gdn_eng_pkg.vhd rtl/async_fifo.vhd rtl/b_nfx.vhd
  rtl/region_mem.vhd rtl/seq_desc_fetch.vhd rtl/seq_opdec.vhd rtl/seq_region_lock.vhd
  rtl/seq_vec_issue.vhd rtl/seq_vec_res.vhd rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd
  rtl/vec_mem.vhd rtl/rmsnorm_bf_mem.vhd rtl/swiglu_mem.vhd rtl/a_job_counter.vhd
  rtl/a_desc_adapter.vhd rtl/a_io.vhd rtl/axi_rd_fsm.vhd rtl/stream_fifo.vhd
  rtl/axi_rd_port.vhd rtl/weight_streamer.vhd rtl/act_mem_striped.vhd rtl/mv4i_arith_pkg.vhd
  rtl/matvec_core.vhd rtl/matvec_int4.vhd rtl/gdn_exp_capture.vhd rtl/gdn_conv.vhd
  rtl/gdn_silu.vhd rtl/l2norm_rs.vhd rtl/gdn_scalar.vhd rtl/gdn_recur_pipe.vhd
  rtl/gdn_head_emit.vhd rtl/rmsnorm_bf.vhd rtl/gdn_y_emit.vhd rtl/gdn_emit_chain.vhd
  rtl/gdn_block.vhd rtl/gdn_state_axi.vhd rtl/mv_tsync.vhd rtl/gdn_bxfer.vhd
  rtl/gdn_state_mem.vhd rtl/gdn_exp_mem.vhd rtl/gdn_conv_tap_mem.vhd rtl/gdn_conv_w_mem.vhd
  rtl/gdn_state_store.vhd rtl/gdn_job_seq.vhd rtl/act_mem_dp.vhd rtl/gdn_bsplit.vhd
  rtl/attn_kv_axi.vhd rtl/rmsnorm_rs.vhd rtl/imrope_pkg.vhd rtl/attn_twiddle.vhd
  rtl/attn_rope.vhd rtl/attn_kv_quant.vhd rtl/attn_mac_array.vhd rtl/attn_score_q12.vhd
  rtl/attn_softmax.vhd rtl/divider_rs.vhd rtl/attn_recip.vhd rtl/attn_gate.vhd
  rtl/attn_emit.vhd rtl/attn_block.vhd rtl/sampler_stream.vhd rtl/fk33_llama_top.vhd
}
foreach f $SRCS {
  if {![file exists $src/$f]} { n1_fail "missing $src/$f" }
}
# the wrapper's two N1 generics, read back from the generated file
set fh [open $src/hw/fk33/rtl/fk33_card.vhd]; set wtxt [read $fh]; close $fh
foreach g {B_GRP_WIDE C_GRP_WIDE} {
  if {[regexp "\\m${g}\\s*=>\\s*(\\w+)" $wtxt -> v]} { puts "N1CENSUS_GEN $g $v" } else { puts "N1CENSUS_GEN $g (default)" }
}

create_project -in_memory -part $part
foreach f $SRCS { read_vhdl -vhdl2008 $src/$f }
read_vhdl $src/hw/fk33/rtl/fk33_card.vhd
synth_design -top fk33_card -part $part -mode out_of_context
write_checkpoint -force $out/${arm}_card.dcp
report_utilization -file $out/${arm}_util.rpt
report_utilization -hierarchical -file $out/${arm}_util_hier.rpt
report_ram_utilization -file $out/${arm}_ram.rpt

set u [report_utilization -return_string]
set r {}
foreach {k pat} {LUT {CLB LUTs\*?} LUTRAM {LUT as Memory} FF {CLB Registers}
                 RAMB36 {RAMB36/FIFO\*?} RAMB18 {RAMB18} URAM {URAM} DSP {DSPs}} {
  if {![regexp "\\|\\s*${pat}\\s*\\|\\s*(\[0-9.\]+)" $u -> v]} { n1_fail "no '$k' row" }
  lappend r $k [expr {int($v)}]
}
puts "N1CENSUS $arm TOTAL [join $r { }]"

# per memory object, by cell name.  RAMB36E2/RAMB18E2 are leaf macros with no children
# (unlike RAM*, which matches RAMD32 children); LUTRAM is counted as MACROS (RAM32M16,
# RAM64M8, RAM64X1D, ...) by REF_NAME, never their RAMD/RAMS children.
foreach obj {qg_buf kin_buf vin_buf qgw_mem kiw_mem viw_mem u_cyb u_mq_cv u_mq_q u_mb u_ma u_mz u_my} {
  set pat "*${obj}*"
  set b36 [llength [get_cells -quiet -hier -filter "REF_NAME == RAMB36E2 && NAME =~ $pat"]]
  set b18 [llength [get_cells -quiet -hier -filter "REF_NAME == RAMB18E2 && NAME =~ $pat"]]
  set lr  [llength [get_cells -quiet -hier -filter "REF_NAME =~ RAM*M* && REF_NAME !~ RAMB* && NAME =~ $pat"]]
  set ff  [llength [get_cells -quiet -hier -filter "REF_NAME =~ FD* && NAME =~ $pat"]]
  puts "N1MEM $arm $obj RAMB36 $b36 RAMB18 $b18 LUTRAM_MACROS $lr FF $ff"
}
puts "N1CENSUS_DONE"
