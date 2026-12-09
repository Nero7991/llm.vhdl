#!/usr/bin/env bash
# sim/elab_check_run.sh -- TRACK ELABCLASS, 2026-09-20.  RUNS ON EITHER BOX.
#
# THE SCHEDULED DISCRIMINATOR.  One `synth_design -rtl` per row of the table
# below: the card's own configuration, plus every generic value that a lever
# reaches and NO SYNTHESISER HAS EVER BEEN GIVEN.
#
# WHAT IT IS FOR.  A generic whose value changes which statements ELABORATE has
# a failure mode no bench in this repository can see.  GHDL evaluates the
# branch a run actually takes; Vivado unrolls every loop and folds every index
# statically.  TRACK HDRCOST measured the consequence: `SCORE_HDR_TREE=1` had
# passed a 20-point bit-exact grid against two C oracles, a 23-row mutation
# suite with attribution controls, and five green gate groups, and the first
# Vivado ever pointed at it died in 49 seconds on
# `[Synth 8-11324] array index 8 out of range`.
#
# WHAT IT IS NOT FOR.  It says NOTHING about area and NOTHING about timing.
# That is deliberate: a check that also measured those would cost an hour a row
# and would not be scheduled, which is the state this repository was already in.
#
# THE FIRST ROW IS THE TEETH ROW AND IT MUST FAIL.  `teeth` elaborates the
# PRE-FIX `rtl/attn_score_q12.vhd` (from `e1d5898^`) at the card's geometry and
# is expected to report `[Synth 8-11324]`.  A checker never shown to fail has
# not been shown to work, and `-rtl` is a cheaper mode than the one HDRCOST
# used -- if it ever stops folding indices, this row goes green and says so.
# `c_base` is its ATTRIBUTION CONTROL: the same tree and the same geometry with
# the lever OFF, which must PASS, so a `teeth` failure belongs to the lever and
# not to the harness.
#
# WHERE IT BELONGS IN THE SCHEDULE.  It needs a Vivado lane, so it CANNOT run
# on every `sim/regress.sh` gate.  It belongs
#   * before any `hw/fk33/pcieep_build.sh` that changes a generic, and
#   * on any commit that touches a generic declaration or a generic map, and
#   * nightly, when a lane is free.
# MEASURED runtimes are in the write-up; the short rows are seconds.
#
# NO HARDWARE.  synth_design -rtl and report_* only.
#
# ONE VIVADO, gated on PRESENCE via /proc/PID/exe.  Never on a command line:
# `pgrep -f` and any /proc/*/cmdline loop match the searching script's own
# text, which has killed the shell five times in this project.
#
# USAGE:
#   EC_ROOT=<tree> EC_OUTDIR=<dir> [EC_ROWS="teeth c_base ..."] \
#     bash sim/elab_check_run.sh
# The tree must carry rtl/*.vhd, mutant/attn_score_q12.vhd (for the teeth row)
# and gen/{norm_w_9b,qkn_9b}.hex (the card rows read them at elaboration).

set -u
ROOT="${EC_ROOT:-$HOME/elabclass}"
OUT="${EC_OUTDIR:-$ROOT/out}"
VIV="${EC_VIVADO:-/tools/Xilinx/2023.2/Vivado/2023.2/settings64.sh}"
CAP="${EC_CAP:-11G}"
TCL="${EC_TCL:-$ROOT/sim/elab_check.tcl}"
mkdir -p "$OUT"

# ---------------------------------------------------------------------------
# THE CARD'S OWN CONFIGURATION, copied from the GENERATED VHDL and not from the
# generator's Python.  `hw/fk33/gen_fk33_card.py` applies FK33_* trim overrides
# to its ARGS list AFTER construction, so the Python literals are not what is
# built; `hw/fk33/rtl/fk33_card.vhd:222-243` is.  Twenty-two generics.  A
# generic absent from this list takes rtl/fk33_llama_top.vhd's declared
# default, which is a VALUE and not a blank -- so this string is the card, and
# anything that differs from it is a configuration no bitstream has ever held.
DCARD="A_DESC=true B_STATE_AXI=true B_SRC_REAL=true B_CONST_HBM=true"
DCARD="$DCARD C_KV_AXI=true HOST_WINDOW=false C_REAL=true NORM_REAL=true"
DCARD="$DCARD SWG_REAL=true SMP_EN=true C_N_ROT=64 C_KV_BLOCK=32"
DCARD="$DCARD C_KV_ADDR_W=33 C_K_BASE_CH=282672640 C_V_BASE_CH=318324224"
DCARD="$DCARD C_MAXPOS=65536 C_CTXLEN=65536 WDOG_LIMIT=4000000"
DCARD="$DCARD A_ROWS_IF=48 A_JOB_STRIDE=262144"
# plan 2026-12-02-jc-n1-levers: the JC card's levered generics over DCARD (the norm-wide
# card, jccard_normw1's fk33_card.vhd generic map: B levers with B on three clocks, one B
# engine, SwiGLU wide L8, the norm wide L8 with NORM_HBM, all three of A's levers).  The
# rows stay at the repo's MODEL (9B), as d_normw8 does; run_card.sh's 27B patch is not here.
N1CARD="$DCARD B_RECUR_LANES=16 B_NWIDE=true B_CLK_SPLIT=true B_NB_ENG=1"
N1CARD="$N1CARD NORM_HBM=true SWG_WIDE=true SWG_LANES=8 NORM_WIDE=true NORM_LANES=8"
N1CARD="$N1CARD A_DRAIN_WIDE=true A_X_KEEP=true A_X_WIDE=true"
# The two image paths are absolute in the generated file and must point at THIS
# tree, not at the workstation's checkout.
#
# PASS THE PATH BARE.  MEASURED 2026-09-20: the documented `-generic
# {NAME="value"}` form, written here as `NAME={"..."}` so Tcl's list parser
# would hand the VHDL quotes through, put the BRACES in the string --
# `Parameter NORM_W_IMAGE bound to: {"/home/.../norm_w_9b.hex"} - type: string`
# and then `ERROR: [Synth 8-3302] unable to open file
# '{"/home/.../norm_w_9b.hex"}' in 'r' mode`.  A brace is only special to Tcl at
# the START of a word, so it survived as data.  Vivado takes a bare value for a
# `string` generic and quoting it is what breaks it.
#
# THIS IS WHY THE `d_card` CONTROL ROW EXISTS.  The failure looked exactly like
# a design failure -- three anchored `ERROR:` lines naming the RTL -- and the
# only thing that said otherwise is that the row which MUST pass did not.
DCARD="$DCARD NORM_W_IMAGE=$ROOT/gen/norm_w_9b.hex"
DCARD="$DCARD C_QKN_IMAGE=$ROOT/gen/qkn_9b.hex"

# plan 2026-12-03-jc-tp-phase1 Task 16: the N2 card (N1CARD + both N1 levers + B_BG_MOVE) with
# the 27B card's C geometry (jccard_n2a's fk33_llama_top bind lines: C_KV_BLOCK 16, C_MAXPOS /
# C_CTXLEN 16384).  Like N1CARD (built before DCARD gains its image paths) it binds no
# NORM_W_IMAGE / C_QKN_IMAGE: NORM_HBM reads the gains from HBM, and C's QK-norm table takes the
# synthetic ramp; d_tp_qkn adds the real 27B QK-norm table (gen/qkn_27b.hex in the tree) so the
# TP_EMU table-index arm (gqkn_tpe, QKN_TBL(2*(c_layer/2)+1)) is elaborated too.
TPCARD="$(echo "$N1CARD" | sed -e 's/ C_KV_BLOCK=32/ C_KV_BLOCK=16/' -e 's/ C_MAXPOS=65536/ C_MAXPOS=16384/' \
  -e 's/ C_CTXLEN=65536/ C_CTXLEN=16384/')"
TPCARD="$TPCARD B_GRP_WIDE=true C_GRP_WIDE=true B_BG_MOVE=true REGMAX=8704"

# Subsystem C at the card's 9B geometry, from rtl/fk33_llama_top.vhd's u_attn
# generic map resolved against model_cfg_pkg's QWEN35_9B.  Byte-identical to
# the string TRACK HDRCOST used, so its rows and these are the same draw.
# HEAD_DIM 256 / KV_BLOCK 32 gives NBLK = 8, which is the geometry HDRCOST's
# failure needed: at a smaller bench NBLK the bad index may be in range.
CGEN="HEAD_DIM=256 N_QH=16 N_KVH=4 KV_BLOCK=32 N_ROT=64 LAYERS=8 POS_W=17"
CGEN="$CGEN MANT_W=16 CM_W=8 EXP_W=8 NORM_LANES=1 STRICT_PRODUCER=true"

# Subsystem C at the Jungle Cat TP card's geometry (jccard_tp3h jcc_card_0.vds, attn_block's
# bind lines), for c_tree_tp.
CGEN_TP="HEAD_DIM=256 N_QH=12 N_KVH=2 KV_BLOCK=16 N_ROT=64 LAYERS=16 POS_W=15"
CGEN_TP="$CGEN_TP MANT_W=16 CM_W=8 EXP_W=8 NORM_LANES=1 STRICT_PRODUCER=true"

# D's SwiGLU width at 9B.  `swiglu_mem` is drawn standalone as well as through
# the top, because a leaf draw isolates the unit from the adapter around it.
SWGN=12288

# Subsystem A's engine cell, from hw/fk33/gen_fk33_engine.py:83-95.  That file
# is the generator of `hw/fk33/rtl/fk33_engine.vhd`, so these twelve values
# ARE the card's, and `matvec_int4_desc_axi` is instantiated from the generated
# file and from nowhere in rtl/ -- a grep over rtl/*.vhd alone cannot see it.
AGEN="BLK=32 ROWS_IF=48 NPORTS_W=24 NPORTS_S=3 AXI_DW=256 ADDR_W=40"
AGEN="$AGEN MAXCOLS=17408 MAXROWS_BFP=17408 FIFO_DEPTH=512 MAXB=16 MAXOUT=16"
AGEN="$AGEN DESC_MAXB=16 FAST_POP=true DUAL_CLK=true"

# row -> top, mode, EC_EXTRA, generics.  Keep the CHEAP rows first: a truncated
# batch must still land the new information, which is the ordering rule this
# project's batch 2 used.
row_top() {
  case "$1" in
    teeth|c_base|c_tree|c_tree_tp) echo attn_block;;
    v_res3) echo seq_vec_res;;
    s_tpwin|s_tpoff) echo fk33_seam;;
    d_tpoff|d_tp|d_tp_nores3|d_tp_qkn|d_tp_wrongpkg|d_tp612|d_tp3|d_tp3_emu|d_tp3c) echo fk33_llama_top;;
    l_tpcl|l_tpcl_rxshort) echo tp_card_link;;
    j_tptop) echo jc_tp_top;;
    q_endhold) echo seq_desc_fetch;;
    swg_base|swg_w1|swg_w8) echo swiglu_mem;;
    y_ha) echo gdn_y_emit;;
    c_rl3) echo gdn_emit_chain;;
    s_nw27) echo gdn_state_store;;
    s_h27) echo gdn_state_store;;
    s_x27|s_xr27) echo gdn_state_store;;
    x_rl) echo gdn_bxfer;;
    g_h27) echo gdn_block;;
    b_x27|b_x27w|b_x27bg) echo gdn_bsplit_x27;;
    j_bg) echo gdn_job_seq;;
    tl_c0|tl_c1) echo tok_loop;;
    t_tc1|t_tcsm|t_nolink) echo jc_tok_top;;
    p_pwr|p_pwrgt) echo jc_pwr_top;;
    t_pwr|t_pwrtc) echo jc_tok_top;;
    j_sm|j_smoff|j_sm250|j_smslow) echo jc_tok_top;;
    a_base|a_chkjob|a_tiled|a_tsplit|a_xw|a_xw_untiled|a_shf) echo matvec_int4_desc_axi;;
    d_card|d_hostwin|d_adw|d_swgw1|d_swgw8|d_normanchor|d_aio|d_blv|d_bnw0|d_bl32|d_bh2|d_bh4|d_bsx|d_bsxnw0|d_nhbm|d_normw8|d_normw_nohbm|d_n1off|d_n1bw|d_n1cw|d_n1bc|d_n1bw_nosplit|d_n1cw_nocreal|d_n2off|d_n2bg|d_n2bg_nosplit) echo fk33_llama_top;;
    *) return 1;;
  esac
}
row_extra() {
  # ONLY the teeth row reads the mutant directory.
  # b_x27 reads the wrapper that binds gdn_bsplit's record generic SHAPE to the 27B shape
  # (sim/elab_x27/gdn_bsplit_x27.vhd; the tree must carry sim/elab_x27/).
  # The TP rows (plan 2026-12-03-jc-tp-phase1 Task 16) read sim/elab_tp2/model_cfg_pkg.vhd, the
  # package with MODEL bound to QWEN38_27B_TP2 (tools/model_cfg.py bound_text; the tree must
  # carry it), read AFTER rtl/ so it replaces the 9B binding.  d_tp_wrongpkg omits it on purpose.
  # j_sm*: the real SYSMONE4 wrapper is not in rtl/ (GHDL has no UNISIM; sim/ holds its model)
  case "$1" in teeth) echo "$ROOT/mutant";; b_x27|b_x27w|b_x27bg) echo "$ROOT/sim/elab_x27";;
    d_tpoff|d_tp|d_tp_nores3|d_tp_qkn|d_tp612|d_tp3|d_tp3_emu|d_tp3c) echo "$ROOT/sim/elab_tp2";;
    j_sm|j_smoff|j_sm250|j_smslow|t_tc1|t_tcsm) echo "$ROOT/hw/jc/sysmon/rtl";;
    t_pwr|t_pwrtc) echo "$ROOT/hw/jc/sysmon/rtl";; *) echo "";; esac
}
# EC_REPLACE (plan 2026-12-03-jc-tp-phase1 Task 16): rtl files read from EC_EXTRA in place of
# rtl/'s copy (sim/elab_check.tcl).  The TP rows swap the package itself: read after rtl/, an
# overriding package drops every unit analysed against the first one (MEASURED 2026-12-03).
row_replace() {
  case "$1" in d_tpoff|d_tp|d_tp_nores3|d_tp_qkn|d_tp612|d_tp3|d_tp3_emu|d_tp3c) echo "model_cfg_pkg.vhd";; *) echo "";; esac
}
row_gen() {
  case "$1" in
    teeth)    echo "$CGEN SWEEP_PIPE=true SCORE_HDR_TREE=1";;
    c_base)   echo "$CGEN SWEEP_PIPE=true SCORE_HDR_TREE=0";;
    c_tree)   echo "$CGEN SWEEP_PIPE=true SCORE_HDR_TREE=1";;
    # 2026-12-08 (c-levers, JC_C_LEVERS=1): the Jungle Cat TP card's C, jccard_tp3h's attn_block
    # bind lines (HEAD_DIM 256, N_QH 12, N_KVH 2, KV_BLOCK 16 so NBLK 16, LAYERS 16, POS_W 15),
    # with the lever set the next card build binds.  c_tree is NBLK 8; the 2026-09-20 defect was
    # an index folded against NBLK, so the JC geometry is its own draw.
    c_tree_tp) echo "$CGEN_TP SWEEP_PIPE=true SCORE_EARLY=false SCORE_HDR_TREE=1";;
    swg_base) echo "N=$SWGN Q=12 LANES=1 WIDE_IO=false";;
    swg_w1)   echo "N=$SWGN Q=12 LANES=1 WIDE_IO=true";;
    swg_w8)   echo "N=$SWGN Q=12 LANES=8 WIDE_IO=true";;
    a_base)   echo "$AGEN CHECK_JOB_INDEX=false";;
    a_chkjob) echo "$AGEN CHECK_JOB_INDEX=true";;
    # the a450 tiled A (plan 2026-11-12 Task 8): rtl/mv4i_tiled.vhd behind the descriptor
    # plane, with the tiles on s_axi_aclk (the Task 8 card) and on m_aclk (Task 9)
    a_tiled)  echo "$AGEN A_TILED=true A_CLK_SPLIT=false";;
    a_tsplit) echo "$AGEN A_TILED=true A_CLK_SPLIT=true";;
    # plan 2026-11-17-a-job-overhead F3: the x group port, tiled (must elaborate) and
    # on the non-tiled arm (XW_NEEDS must refuse it: the teeth of that guard)
    a_xw)     echo "$AGEN A_TILED=true A_CLK_SPLIT=true A_X_WIDE=true";;
    a_xw_untiled) echo "$AGEN A_X_WIDE=true";;
    # plan 2026-12-02-jc-n1-levers: SHAPE_FAST (rtl/shape_search.vhd) on the card's A
    a_shf)    echo "$AGEN A_TILED=true A_CLK_SPLIT=true A_X_WIDE=true SHAPE_FAST=true";;
    d_card)   echo "$DCARD";;
    d_hostwin) echo "$DCARD HOST_WINDOW=true";;
    d_adw)    echo "$DCARD A_DRAIN_WIDE=true";;
    # plan 2026-11-17-a-job-overhead: all three of unit A's levers, as JC_A_LEVERS=1
    d_aio)    echo "$DCARD A_DRAIN_WIDE=true A_X_KEEP=true A_X_WIDE=true";;
    # plan 2026-11-23-b-lanes-nwide: JC_B_LEVERS's two generics (d_blv), the levers
    # patch's B_NWIDE false (d_bnw0), 32 lanes past gdn_state_axi's WPB >= 1 ceiling
    # (d_bl32, must FAIL: the teeth of the 16-lane maximum), and the store alone at the
    # 27B card's shape with 16 lanes and NWIDE (s_nw27)
    d_blv)    echo "$DCARD B_RECUR_LANES=16 B_NWIDE=true";;
    d_bnw0)   echo "$DCARD B_NWIDE=false";;
    d_bl32)   echo "$DCARD B_RECUR_LANES=32 B_NWIDE=true";;
    y_ha)     echo "HEADS=48 DIM=128 HEAD_ADDR=true";;
    # Task 10/17 ruling: check_elab_rows flags RESULT_LATCH (Task 8b, 30f6979a) as an
    # arm no synthesiser has been given. This is the elaboration row that accounts for
    # it (spec 3.7: a row, not an exemption), at the NB_ENG > 1 geometry the latch exists
    # for, with the control value (false) that the teeth row (Task 8b) needed.
    c_rl3)    echo "NB_ENG=3 RESULT_LATCH=false";;
    d_bh2)    echo "$DCARD B_RECUR_LANES=16 B_NWIDE=true B_NB_ENG=2";;
    d_bh4)    echo "$DCARD B_RECUR_LANES=16 B_NWIDE=true B_NB_ENG=4";;
    # plan 2026-11-23-b-lanes-nwide Task 15: B on three clocks (B_CLK_SPLIT, gdn_bsplit) on
    # the card top; d_bsxnw0 must FAIL (bad_bsplit_needs_wide_movers); b_x27 is gdn_bsplit
    # at the 27B shape with 3 engines, through its wrapper (the shape is a record generic).
    d_bsx)    echo "$DCARD B_RECUR_LANES=16 B_NWIDE=true B_NB_ENG=2 B_CLK_SPLIT=true";;
    d_bsxnw0) echo "$DCARD B_RECUR_LANES=16 B_NWIDE=false B_NB_ENG=2 B_CLK_SPLIT=true";;
    b_x27)    echo "";;
    # plan 2026-12-02-jc-n1-levers: gdn_bsplit's GRP_WIDE at the 27B shape (the wrapper's generic)
    b_x27w)   echo "GRP_WIDE=true";;
    # plan 2026-12-02-jc-n2-b-movers: gdn_bsplit's BG_MOVE (with GRP_WIDE, the N2 card's B)
    b_x27bg)  echo "GRP_WIDE=true BG_MOVE=true";;
    # the sequencer alone at the 27B card's shape with BG (check_elab_rows names BG on
    # gdn_job_seq: a row generic, not only a transitive one)
    j_bg)     echo "VAL_HEADS=48 DIM=128 KEY_HEADS=16 KCONV=4 CONV_LANES=4 LAYERS=48 BG=true";;
    # the fabric SYSMON readout (2026-12-03, JC_SYSMON=1): the token loop's module-reference top
    # at the card's binding (gen_jc_card.py: N_EMBD 5120, one lane, gather) with HAS_SYSMON on;
    # j_smoff is its control (the card as it is); j_sm250 the top of JC_CLK_CORE_MHZ (divider
    # 63); j_smslow MUST FAIL: 20 MHz gives divider 5, under jc_sysmon_prim's DIV_OK 8..255.
    j_sm)     echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 HAS_SYSMON=true SM_CLK_MHZ=200";;
    j_smoff)  echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 HAS_SYSMON=false";;
    j_sm250)  echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 HAS_SYSMON=true SM_CLK_MHZ=250";;
    j_smslow) echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 HAS_SYSMON=true SM_CLK_MHZ=20";;
    g_h27)    echo "KEY_HEADS=16 VAL_HEADS=48 DIM=128 KCONV=4 LAYERS=48 CONV_LANES=4 RECUR_LANES=16 RECUR_SLOTS=16 L2_LANES=4 SILU_LANES=8 RMS_LANES=4 STRICT_PRODUCER=true NB_ENG=3";;
    s_h27)    echo "VAL_HEADS=48 DIM=128 RECUR_LANES=16 LAYERS=48 KEY_HEADS=16 KCONV=4 CONV_LANES=4 LAYER_STRIDE=1640448 MANT_BYTES=1572864 EXP_BYTES=6144 CONV_BYTES=61440 CONST_EN=true CONST_STRIDE=82432 CONST_BYTES=82432 MAXB=16 MAXOUT=8 PIPE=true WIDE=true NWIDE=true NB_ENG=3";;
    s_x27)    echo "VAL_HEADS=48 DIM=128 RECUR_LANES=16 LAYERS=48 KEY_HEADS=16 KCONV=4 CONV_LANES=4 LAYER_STRIDE=1640448 MANT_BYTES=1572864 EXP_BYTES=6144 CONV_BYTES=61440 CONST_EN=true CONST_STRIDE=82432 CONST_BYTES=82432 MAXB=16 MAXOUT=8 PIPE=true WIDE=true NWIDE=true NB_ENG=3 CLK_SPLIT=true";;
    s_xr27)   echo "VAL_HEADS=48 DIM=128 RECUR_LANES=16 LAYERS=48 KEY_HEADS=16 KCONV=4 CONV_LANES=4 LAYER_STRIDE=1640448 MANT_BYTES=1572864 EXP_BYTES=6144 CONV_BYTES=61440 CONST_EN=true CONST_STRIDE=82432 CONST_BYTES=82432 MAXB=16 MAXOUT=8 PIPE=true WIDE=true NWIDE=true NB_ENG=3 CLK_SPLIT=true XFER_REPORT=true";;
    x_rl)     echo "AXI_DW=256 DEPTH=16 REPORT_LVL=true";;
    s_nw27)   echo "VAL_HEADS=48 DIM=128 RECUR_LANES=16 LAYERS=48 KEY_HEADS=16 KCONV=4 CONV_LANES=4 LAYER_STRIDE=1640448 MANT_BYTES=1572864 EXP_BYTES=6144 CONV_BYTES=61440 CONST_EN=true CONST_STRIDE=82432 CONST_BYTES=82432 MAXB=16 MAXOUT=8 PIPE=true WIDE=true NWIDE=true";;
    d_swgw1)  echo "$DCARD SWG_WIDE=true SWG_LANES=1";;
    d_swgw8)  echo "$DCARD SWG_WIDE=true SWG_LANES=8";;
    d_normanchor) echo "$DCARD NORM_ANCHOR=true";;
    # plan 2026-12-02-jc-norm-wide: the norm on the group ports (NORM_WIDE, L8) beside the
    # other group-port clients (SwiGLU wide, A's wide drain) with the HBM gain (d_normw8);
    # d_nhbm is its control (NORM_WIDE off, same clients); d_normw_nohbm must FAIL
    # (CHK_NORM_WIDE: NORM_WIDE needs NORM_HBM, the teeth of the pin).
    d_nhbm)   echo "$DCARD NORM_HBM=true SWG_WIDE=true SWG_LANES=8 A_DRAIN_WIDE=true";;
    d_normw8) echo "$DCARD NORM_HBM=true SWG_WIDE=true SWG_LANES=8 A_DRAIN_WIDE=true NORM_WIDE=true NORM_LANES=8";;
    d_normw_nohbm) echo "$DCARD NORM_WIDE=true NORM_LANES=8";;
    # plan 2026-12-02-jc-n1-levers: units B and C on the region file's group ports over the
    # JC card's levered configuration (d_normw8 plus the B levers with B on three clocks).
    # d_n1off is the control (the same generics, both N1 levers off); d_n1bw B_GRP_WIDE,
    # d_n1cw C_GRP_WIDE, d_n1bc both (the N1 card).  d_n1bw_nosplit must FAIL
    # (CHK_B_GRP_WIDE: B_GRP_WIDE needs B_CLK_SPLIT) and d_n1cw_nocreal must FAIL
    # (CHK_C_GRP_WIDE: C_GRP_WIDE needs C_REAL), the teeth of the two pins.
    d_n1off)  echo "$N1CARD";;
    d_n1bw)   echo "$N1CARD B_GRP_WIDE=true";;
    d_n1cw)   echo "$N1CARD C_GRP_WIDE=true";;
    d_n1bc)   echo "$N1CARD B_GRP_WIDE=true C_GRP_WIDE=true";;
    d_n1bw_nosplit) echo "$(echo "$N1CARD" | sed 's/ B_CLK_SPLIT=true//') B_GRP_WIDE=true";;
    d_n1cw_nocreal) echo "$(echo "$N1CARD" | sed 's/ C_REAL=true/ C_REAL=false/') C_GRP_WIDE=true";;
    # plan 2026-12-02-jc-n2-b-movers: B's background state movers over the N1 card.  d_n2off is
    # the control (the N1 card itself); d_n2bg the N2 card (B_BG_MOVE); d_n2bg_nosplit must FAIL
    # (CHK_B_BG_MOVE: B_BG_MOVE needs B_CLK_SPLIT; B_GRP_WIDE left off so its own pin, which
    # also needs the split, cannot be the one that fires), the teeth of the pin.
    d_n2off)  echo "$N1CARD B_GRP_WIDE=true C_GRP_WIDE=true";;
    d_n2bg)   echo "$N1CARD B_GRP_WIDE=true C_GRP_WIDE=true B_BG_MOVE=true";;
    d_n2bg_nosplit) echo "$(echo "$N1CARD" | sed 's/ B_CLK_SPLIT=true//') B_BG_MOVE=true";;
    # plan 2026-12-03-jc-tp-phase1 Task 16: TP phase 1 over the N2 card at the TP die's half shape
    # (QWEN38_27B_TP2 through sim/elab_tp2, the 27B images and C geometry).  REGMAX=8704 is
    # passed on purpose: CHK_REGMAX (REGMAX >= region_max(SHAPE)) passes only at the half
    # shape (8704; 9B 12288, 27B 17408), so a row that silently kept the 9B package FAILS
    # (d_tp_wrongpkg, the attribution control of the override).  d_tpoff is the control (the
    # same tree and generics, both TP generics off); d_tp the TP card; d_tp_nores3 TP_EMU alone.
    d_tpoff)  echo "$TPCARD";;
    d_tp)     echo "$TPCARD TP_RES3=true TP_EMU=true";;
    d_tp_nores3) echo "$TPCARD TP_EMU=true";;
    d_tp_qkn) echo "$TPCARD TP_RES3=true TP_EMU=true C_QKN_IMAGE=$ROOT/gen/qkn_27b.hex";;
    d_tp_wrongpkg) echo "$TPCARD TP_RES3=true TP_EMU=true";;
    # seq_vec_res's VEC_RES3 path standalone at the card's widths (ADDR_W 14 = the TP2 VN_W)
    v_res3)   echo "LANES=8 MANT_W=16 ACC_W=32 EXP_W=16 ADDR_W=14 STRICT=true RES3=true";;
    # 2026-12-05 (tp1 ledger): the TP card's capacities.  d_tp612 = d_tp with the A job bound
    # gen_fk33_card.py binds under FK33_TP_LEVERS (A_N_JOBS 612); s_tpwin = the seam with the
    # windows and CAP_TP gen_jc_card.py's seam_tp_lines sets (its RAM inference is the BRAM
    # question), s_tpoff its control at the card's other seam generics (default windows).
    d_tp612)  echo "$TPCARD TP_RES3=true TP_EMU=true A_N_JOBS=612";;
    s_tpwin)  echo "NREG=14 HREG_W=4 HADDR_W=14 REGMAX=8704 STEP_W=11 CAPS_VOCAB=248320 CAPS_EMBD=5120 CAPS_LAYER=64 CAPS_CTX=16384 MAXPOS=16384 CAP_NORM_HBM=1 DESC_WORDS=8192 REL_ENT=1024 CAP_TP=1";;
    s_tpoff)  echo "NREG=14 HREG_W=4 HADDR_W=14 REGMAX=8704 STEP_W=11 CAPS_VOCAB=248320 CAPS_EMBD=5120 CAPS_LAYER=64 CAPS_CTX=16384 MAXPOS=16384 CAP_NORM_HBM=1";;
    # plan 2026-12-05-jc-tp-phase3 Task 10: the phase 3 card.  d_tp3 is fk33_card.vhd's
    # fk33_llama_top generic map as gen_fk33_card.py emits it under gen_jc_card.py's JC_TP_LEVERS=1
    # JC_TP_LINK=1 (with the N2 card's JC_*_LEVERS, clk_core 125; generated 2026-12-05 from
    # 0a5e1a5f into scratch/tp1/t10/gen_scratch): TPCARD + TP_RES3 TP_LINK A_N_JOBS 612 and the 27B
    # QK-norm table, TP_EMU off.  It binds TP_LINK on the card top and so END_HOLD => TP_LINK on
    # seq_desc_fetch below it.  d_tp3_emu MUST FAIL at llama_top's bad_tp_link_with_emu (anchored:
    # row_refusal); d_tp3 is its attribution control (the same generics without TP_EMU).
    d_tp3)    echo "$TPCARD TP_RES3=true TP_LINK=true A_N_JOBS=612 C_QKN_IMAGE=$ROOT/gen/qkn_27b.hex";;
    d_tp3_emu) echo "$TPCARD TP_RES3=true TP_LINK=true TP_EMU=true A_N_JOBS=612 C_QKN_IMAGE=$ROOT/gen/qkn_27b.hex";;
    # 2026-12-08 (c-levers): d_tp3 with JC_C_LEVERS=1's four card-top generics (fk33_card.vhd's
    # FK33_C_LEVERS=1 bind lines).  SCHEDULED, NOT RUN on the branch that added it: a card-top row
    # is a ~33 GB DERIVED footprint (d_card, 2026-09-20), past the 16 GB cap a branch check may
    # take.  The card build synthesises the same tree and build_card.tcl refuses it unless every
    # attn_block / attn_score_q12 / c_hang_tap bind line agrees (jccard_c_lever_checks).  The
    # C_SWEEP_PIPE / C_SCORE_EARLY FALSE arm is levers_off.patch's default, synthesised on every
    # JC card since build 20 (jccard_tp3h jcc_card_0.vds: attn_block SWEEP_PIPE 0, SCORE_EARLY 0).
    d_tp3c)   echo "$TPCARD TP_RES3=true TP_LINK=true A_N_JOBS=612 C_QKN_IMAGE=$ROOT/gen/qkn_27b.hex C_SWEEP_PIPE=true C_SCORE_EARLY=false C_SCORE_HDR_TREE=1 C_DBG_WIN=true";;
    # tp_card_link at 4x4 with the card's values: jc_tp_top's map (CLK_MHZ 125 = CYC_PER_US and
    # GADDR_W 11 from the BD's tpl CONFIG; TPNG 640, CHUNK_BEATS 256, N_EXCH 128, LFIFO_DEPTH 64 at
    # jc_tp_top's defaults, NCORE 8 / N_TX 4 / N_RX 4 its constants) and tp_card_link's own
    # defaults for the rest (KEY_W 25, RX_LFIFO_DEPTH 512, LANE_FLIGHT 256, DN_WIN_US 10), bound
    # explicitly so a changed default cannot move the row.  l_tpcl_rxshort MUST FAIL at CHK_RX:
    # RX 256 (a power of two, async_fifo's premise) < LFIFO_DEPTH 64 + RX_MARGIN 278 at 125 MHz.
    l_tpcl)   echo "N_TX=4 N_RX=4 NCORE=8 TPNG=640 CHUNK_BEATS=256 KEY_W=25 CYC_PER_US=125 N_EXCH=128 LFIFO_DEPTH=64 RX_LFIFO_DEPTH=512 LANE_FLIGHT=256 DN_WIN_US=10";;
    l_tpcl_rxshort) echo "N_TX=4 N_RX=4 NCORE=8 TPNG=640 CHUNK_BEATS=256 KEY_W=25 CYC_PER_US=125 N_EXCH=128 LFIFO_DEPTH=64 RX_LFIFO_DEPTH=256 LANE_FLIGHT=256 DN_WIN_US=10";;
    # jc_tp_top, the card's module-reference cell `tpl`, at the BD's CONFIG (CLK_MHZ 125,
    # GADDR_W 11) and its other generics at their defaults, bound explicitly
    j_tptop)  echo "CLK_MHZ=125 GADDR_W=11 EXP_W=16 TPNG=640 CHUNK_BEATS=256 N_EXCH=128 LFIFO_DEPTH=64";;
    # seq_desc_fetch alone with END_HOLD (check_elab_rows names END_HOLD on seq_desc_fetch; d_tp3
    # reaches it only through `END_HOLD => TP_LINK`, which the census cannot read), at the values
    # llama_top maps at the TP2 card (d_tp3's own `Parameter ... bound to` lines for u_fetch)
    q_endhold) echo "NREG=14 EPOCH_W=4 NUNIT=5 NSUB_MAX=64 STEP_W=11 WDOG_LIMIT=4000000 STRICT_PROTO=true END_HOLD=true";;
    # 2026-12-03, the token loop's CONTINUE mode (the prompt cache): the loop at the card's
    # geometry (jc_tok_top's generic map) with CONTINUE off (the control) and on, and the
    # card's module-reference top with TOK_CONTINUE on (what JC_TOK_CONT=1 builds)
    tl_c0)    echo "N_EMBD=5120 HAS_GATHER=true HAS_LINK=true NLANES=1 CONTINUE=false";;
    tl_c1)    echo "N_EMBD=5120 HAS_GATHER=true HAS_LINK=true NLANES=1 CONTINUE=true";;
    t_tc1)    echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 TOK_CONTINUE=true";;
    # both knobs together (the merge of sysmon and pcont): TOK_CONTINUE with the SYSMON window
    t_tcsm)   echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 TOK_CONTINUE=true HAS_SYSMON=true SM_CLK_MHZ=200";;
    # 2026-12-06, the phase 3 card's tok cell (JC_TP_LINK=1: HAS_LINK false), whose link side is now
    # silenced by `if HAS_LINK` in its user_clk / init_clk processes and FIFO resets held
    # (jccard_tp3d's link CDC refusal; docs/debugging/2026-12-06_jccard-tp3d-link-cdc.md)
    t_nolink) echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 HAS_LINK=false";;
    # 2026-12-03, the idle-power controller (JC_IDLE_PWR=1): its module-reference top at the card's
    # binding (gen_jc_card.py: WIN = VOK_WIN = 1 ms of clk_core at 125 MHz) without and with
    # JC_GT_PD; and the tok cell as JC_IDLE_PWR builds it (it needs JC_SYSMON=1: the VCCINT
    # outputs sm_vcc_* come from the SYSMON window), alone and with JC_TOK_CONT=1
    p_pwr)    echo "WIN=125000 VOK_WIN=125000 HAS_GT=false";;
    p_pwrgt)  echo "WIN=125000 VOK_WIN=125000 HAS_GT=true";;
    t_pwr)    echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 HAS_SYSMON=true SM_CLK_MHZ=125";;
    t_pwrtc)  echo "N_EMBD=5120 NLANES=1 HAS_GATHER=true TXPOL_MASK=0 TOK_CONTINUE=true HAS_SYSMON=true SM_CLK_MHZ=125";;
    *) return 1;;
  esac
}
# What the row is EXPECTED to do.  A row whose expectation is `fail` and which
# passes is as much a result as the other way round: it means the check lost
# its teeth.
row_expect() {
  case "$1" in teeth|a_xw_untiled|d_bl32|d_bh4|d_bsxnw0|d_normw_nohbm|d_n1bw_nosplit|d_n1cw_nocreal|d_n2bg_nosplit|d_tp_wrongpkg|j_smslow|d_tp3_emu|l_tpcl_rxshort) echo fail;; *) echo pass;; esac
}
# THE REFUSAL A `fail` ROW MUST FAIL AT (plan 2026-12-05-jc-tp-phase3 Task 10): "<rtl file>
# <constant>".  A row with one counts as FAIL only when the Vivado log holds the anchored line
#   ERROR: [Synth 8-11323] assigned value '<v>' out of range [<...>/rtl/<file>:<line>]
# where <line> is the one line of <file> in THIS tree declaring that constant.  Any other failure
# (a syntax error, a missing file, a different check) is FAIL_OTHER, which matches no expectation.
# Rows without an entry keep the old rule (any failure is a FAIL).
row_refusal() {
  case "$1" in
    d_tp3_emu) echo "fk33_llama_top.vhd bad_tp_link_with_emu";;
    l_tpcl_rxshort) echo "tp_card_link.vhd CHK_RX";;
    *) echo "";;
  esac
}

ROWS="${EC_ROWS:-teeth c_base c_tree c_tree_tp swg_base swg_w1 swg_w8 a_base a_chkjob d_card d_hostwin d_adw d_swgw1 d_swgw8 d_normanchor a_tiled a_tsplit a_xw a_xw_untiled y_ha c_rl3 d_aio d_blv d_bnw0 d_bl32 s_nw27 d_bh2 d_bh4 g_h27 s_h27 x_rl s_x27 s_xr27 d_bsx d_bsxnw0 b_x27 d_nhbm d_normw8 d_normw_nohbm d_n1off d_n1bw d_n1cw d_n1bc d_n1bw_nosplit d_n1cw_nocreal a_shf b_x27w d_n2off d_n2bg d_n2bg_nosplit b_x27bg j_bg j_smoff j_sm j_sm250 j_smslow tl_c0 tl_c1 t_tc1 t_tcsm p_pwr p_pwrgt t_pwr t_pwrtc}"

vivado_present() {
  local p e
  for p in $(ls /proc | grep -E '^[0-9]+$'); do
    e=$(readlink /proc/$p/exe 2>/dev/null) || continue
    case "$e" in *unwrapped/lnx64.o/vivado*) return 0;; esac
  done
  return 1
}

while vivado_present; do
  echo "ELABCLASS_WAIT $(date -Is): a Vivado is present here; re-check in 120 s"
  sleep 120
done

[ -f "$VIV" ] && . "$VIV"
command -v vivado >/dev/null || { echo "ELABCLASS_ABORT: no vivado on PATH"; exit 9; }

echo "ELABCLASS_ENV host=$(hostname) root=$ROOT out=$OUT cap=$CAP"
echo "ELABCLASS_TREE_SHA $(cat "$ROOT/HEAD_SHA.txt" 2>/dev/null || echo unknown)"
echo "ELABCLASS_MANIFEST $(sha256sum "$ROOT/manifest.sha256" 2>/dev/null | cut -d' ' -f1)"
free -m | head -2

# THE MEMORY CAP SILENTLY DISAPPEARS OVER `ssh host 'bash -s'`, AND THE ONLY
# TELL IS ONE LINE OF LOG.  MEASURED 2026-09-20 on the BC-250: a non-login ssh
# session carries no `XDG_RUNTIME_DIR` and no `DBUS_SESSION_BUS_ADDRESS`, so
# `systemd-run --user` fails, this driver falls through to `USE_SD=0` and runs
# Vivado UNCAPPED while printing that it has done so.  Nothing errors.  On a
# 14 GB box with no WoL watchdog, an uncapped run is exactly the condition that
# once left it needing a physical power-cycle.  Set them here rather than
# relying on the caller's environment, and READ the ELABCLASS_CGROUP line.
: "${XDG_RUNTIME_DIR:=/run/user/$(id -u)}"
: "${DBUS_SESSION_BUS_ADDRESS:=unix:path=/run/user/$(id -u)/bus}"
export XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS

USE_SD=0
if systemd-run --user --scope --quiet -p MemoryHigh=1G true 2>/dev/null; then
  USE_SD=1; echo "ELABCLASS_CGROUP systemd-run --user scope available, cap $CAP"
else
  echo "ELABCLASS_CGROUP systemd-run --user unavailable; plain run"
fi

declare -A VERDICT WALL PEAK SWAP
rc=0
for r in $ROWS; do
  top=$(row_top "$r")   || { echo "ELABCLASS_ABORT unknown row $r"; rc=1; continue; }
  gen=$(row_gen "$r")
  ext=$(row_extra "$r")
  exp=$(row_expect "$r")
  log="$OUT/elab_$r.log"; unit="ec_${r}_$$"
  echo "=== ELABCLASS row=$r top=$top expect=$exp begin $(date -Is) ==="
  while vivado_present; do
    echo "ELABCLASS_LANE_BUSY $(date -Is); wait 120 s"; sleep 120
  done
  t0=$(date +%s)
  rm -f "$OUT/cgroup_$r.txt"
  if [ "$USE_SD" = 1 ]; then
    ( cd "$OUT" && env EC_TAG="$r" EC_TOP="$top" EC_RTL="$ROOT/rtl" EC_OUT="$OUT" \
          EC_GEN="$gen" EC_EXTRA="$ext" EC_REPLACE="$(row_replace "$r")" EC_MODE="${EC_MODE:-rtl}" \
        systemd-run --user --scope --quiet --unit="$unit" -p MemoryHigh="$CAP" \
        bash -c "cat /proc/self/cgroup > '$OUT/cgroup_$r.txt'; exec vivado -mode batch -nojournal -log '$OUT/vivado_$r.log' -source '$TCL'" ) > "$log" 2>&1 &
  else
    ( cd "$OUT" && env EC_TAG="$r" EC_TOP="$top" EC_RTL="$ROOT/rtl" EC_OUT="$OUT" \
          EC_GEN="$gen" EC_EXTRA="$ext" EC_REPLACE="$(row_replace "$r")" EC_MODE="${EC_MODE:-rtl}" \
        vivado -mode batch -nojournal -log "$OUT/vivado_$r.log" -source "$TCL" ) > "$log" 2>&1 &
  fi
  pid=$!
  cgdir=""; cgpeak="NA"; cgswap="NA"; tkill=""
  while kill -0 $pid 2>/dev/null; do
    if [ -z "$cgdir" ] && [ -s "$OUT/cgroup_$r.txt" ]; then
      cgdir="/sys/fs/cgroup$(sed -n 's/^0::\(.*\)$/\1/p' "$OUT/cgroup_$r.txt")"
      echo "ELABCLASS_CAP_READBACK row=$r memory.high=$(cat "$cgdir/memory.high" 2>/dev/null || echo NA)"
    fi
    if [ -n "$cgdir" ]; then
      [ -r "$cgdir/memory.peak" ] && cgpeak=$(cat "$cgdir/memory.peak")
      # READ SWAP BESIDE RESIDENT.  MEASURED 2026-09-20 on the d_card row:
      # memory.peak 11,812,913,152 against memory.high 11,811,160,064 -- AT THE
      # CAP, so it is the throttle and not an appetite -- while
      # memory.swap.peak was 22,913,859,584.  DERIVED true footprint about 33 GB.
      # A resident figure alone understates this job by three times.
      if [ -r "$cgdir/memory.swap.peak" ]; then
        cgswap=$(cat "$cgdir/memory.swap.peak")
      elif [ -r "$cgdir/memory.swap.current" ]; then
        s=$(cat "$cgdir/memory.swap.current")
        if [ "$cgswap" = "NA" ] || [ "$s" -gt "$cgswap" ]; then cgswap="$s"; fi
      fi
    fi
    # EC_TIMEOUT (seconds; TP phase 3 Task 10, 2026-12-05): a row that runs past it is killed
    # (every process in ITS OWN scope's cgroup.procs, nothing found by name) and reads NORESULT.
    # MEASURED 2026-12-05: l_tpcl at 0a5e1a5f ran 50 min (-rtl), 604 s (-rtl, this limit) and
    # 29 min (full) at one CPU with no log line, while the lane's other user waited: the tp_link
    # elaboration stall (docs/debugging/2026-12-05_tp-link-vivado-elaboration-stall.md).  Unset:
    # no limit, as before.
    if [ -n "${EC_TIMEOUT:-}" ] && [ -z "${tkill:-}" ] && [ -n "$cgdir" ] && \
       [ $(( $(date +%s) - t0 )) -gt "$EC_TIMEOUT" ]; then
      echo "ELABCLASS_TIMEOUT row=$r after ${EC_TIMEOUT} s: killing the scope's processes"
      for k in $(cat "$cgdir/cgroup.procs" 2>/dev/null); do kill "$k" 2>/dev/null; done
      tkill=1
    fi
    sleep 3
  done
  wait $pid; vrc=$?
  wall=$(( $(date +%s) - t0 ))
  cgmb="NA"; [ "$cgpeak" != "NA" ] && cgmb=$(( cgpeak / 1048576 ))
  swmb="NA"; [ "$cgswap" != "NA" ] && swmb=$(( cgswap / 1048576 ))
  capb=$(numfmt --from=iec "$CAP" 2>/dev/null || echo 0)
  atcap="no"
  [ "$cgpeak" != "NA" ] && [ "$capb" -gt 0 ] && \
    [ $(( cgpeak * 100 )) -ge $(( capb * 99 )) ] && atcap="YES"
  # LINE-ANCHORED.  The log holds this script's and the tcl's own source text,
  # so an unanchored grep matches the line that writes the line.
  if grep -qE "^ELABCHK_PASS $r\$" "$log"; then v=PASS
  elif grep -qE "^ELABCHK_FAIL $r\$" "$log"; then v=FAIL
  else v=NORESULT; fi
  refu=$(row_refusal "$r")
  if [ "$v" = FAIL ] && [ -n "$refu" ]; then
    rf=${refu% *}; rc_name=${refu#* }
    rl=$(grep -nE "^[[:space:]]*constant[[:space:]]+$rc_name[[:space:]]*:" "$ROOT/rtl/$rf" | cut -d: -f1)
    if [ "$(echo "$rl" | grep -c .)" != 1 ]; then
      echo "ELABCLASS_REFUSAL row=$r constant $rc_name declared $(echo "$rl" | grep -c .) times in rtl/$rf: cannot anchor"
      v=FAIL_OTHER
    elif grep -qE "^ERROR: \[Synth 8-11323\] assigned value '-?[0-9]+' out of range \[.*/rtl/$rf:$rl\]\$" "$OUT/vivado_$r.log"; then
      echo "ELABCLASS_REFUSAL row=$r anchored at rtl/$rf:$rl ($rc_name)"
    else
      echo "ELABCLASS_REFUSAL row=$r FAILED but NOT at rtl/$rf:$rl ($rc_name)"
      v=FAIL_OTHER
    fi
  fi
  VERDICT[$r]="$v"; WALL[$r]="$wall"; PEAK[$r]="$cgmb"; SWAP[$r]="$swmb"
  echo "ELABCLASS_ROW row=$r top=$top verdict=$v expect=$exp wall_s=$wall cgroup_peak_mb=$cgmb at_cap=$atcap cgroup_swap_peak_mb=$swmb rc=$vrc"
  if [ "$v" = FAIL ] || [ "$v" = FAIL_OTHER ] || [ "$v" = NORESULT ]; then
    grep -E "^ERROR" "$OUT/vivado_$r.log" 2>/dev/null | head -8
  fi
  # A row that does not match its expectation is the only thing that sets rc.
  case "$exp:$v" in
    pass:PASS|fail:FAIL) ;;
    *) echo "ELABCLASS_UNEXPECTED row=$r expected=$exp got=$v"; rc=1;;
  esac
done

echo "=== ELABCLASS_TABLE ==="
printf "%-12s %-20s %-8s %-8s %8s %10s %10s\n" row top expect verdict wall_s peak_mb swap_mb
for r in $ROWS; do
  printf "%-12s %-20s %-8s %-8s %8s %10s %10s\n" \
    "$r" "$(row_top "$r")" "$(row_expect "$r")" "${VERDICT[$r]:-NA}" \
    "${WALL[$r]:-NA}" "${PEAK[$r]:-NA}" "${SWAP[$r]:-NA}"
done
echo "ELABCLASS_ALLDONE rc=$rc"
exit $rc
