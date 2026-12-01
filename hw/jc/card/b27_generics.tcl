# hw/jc/card/b27_generics.tcl -- the source list and the three arms' generic sets for B
# at the 27B shape, moved out of hw/jc/card/census_b27.tcl (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 19, Step 1).
#
# census_b27.tcl runs its census on load (every `vivado -source` of it starts a Vivado
# synthesis immediately), so it cannot be sourced by a second script that wants only its
# lists: `source [file join [file dirname [info script]] census_b27.tcl]` would just run
# the census again. This file holds nothing but data -- no `create_project`, no
# `synth_design`, no `puts` -- so both `census_b27.tcl` and `hw/jc/card/ooc_b225.tcl`
# source it safely, and `hw/jc/card/test_census_b27.py` reads the generics straight out of
# it by the same regex it always used (`-generic ([A-Z_]+)=([A-Za-z0-9]+)`).
#
#   vivado ... -source census_b27.tcl   (unchanged usage; sources this file first)
#   vivado ... -source ooc_b225.tcl     (hw/jc/card/ooc_b225.tcl; sources this file)
#
# SRCS, SHAPE, STORE and BLOCK are census_b27.tcl's own lists, verbatim (Task 18,
# dae463d2/edb1f173). B27_ARMS is the three-arm table that script's own `foreach` loop
# iterated inline; it is now named so ooc_b225.tcl can read the SAME on1/on3 lanes/nb
# values without re-stating them (CLAUDE.md: a second copy of a magic number is how a
# generic set drifts from the census that measured it).

set SRCS {
  rtl/util_pkg.vhd rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/gdn_eng_pkg.vhd
  rtl/async_fifo.vhd rtl/mv_tsync.vhd rtl/gdn_bxfer.vhd
  rtl/gdn_conv.vhd rtl/gdn_exp_capture.vhd rtl/gdn_head_emit.vhd rtl/gdn_recur_pipe.vhd
  rtl/gdn_scalar.vhd rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/l2norm_rs.vhd rtl/rmsnorm_bf.vhd
  rtl/gdn_emit_chain.vhd rtl/gdn_block.vhd
  rtl/gdn_conv_tap_mem.vhd rtl/gdn_conv_w_mem.vhd rtl/gdn_exp_mem.vhd rtl/gdn_job_seq.vhd
  rtl/gdn_state_axi.vhd rtl/gdn_state_mem.vhd rtl/gdn_state_store.vhd
}
# 27B, as gb_real computes it: STLY etc. in rtl/llama_top.vhd (BST_* constants).
set SHAPE {-generic KEY_HEADS=16 -generic VAL_HEADS=48 -generic DIM=128 -generic KCONV=4
           -generic LAYERS=48 -generic CONV_LANES=4}
set STORE {-generic MANT_BYTES=1572864 -generic EXP_BYTES=6144 -generic CONV_BYTES=61440
           -generic LAYER_STRIDE=1640448 -generic MAXB=16 -generic CONST_EN=true
           -generic CONST_STRIDE=82432 -generic CONST_BYTES=82432 -generic MAXOUT=8
           -generic PIPE=true -generic WIDE=true}
set BLOCK {-generic RECUR_SLOTS=16 -generic L2_LANES=4 -generic SILU_LANES=8
           -generic RMS_LANES=4 -generic STRICT_PRODUCER=true}

# arm -> {lanes nwide nb split}: census_b27.tcl's own `foreach {arm lanes nwide nb split}
# {off 4 false 1 false on1 16 true 1 true on3 16 true 3 true}` line, named.
array set B27_ARMS {
  off {4  false 1 false}
  on1 {16 true  1 true}
  on3 {16 true  3 true}
}
