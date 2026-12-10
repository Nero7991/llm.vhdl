#!/usr/bin/env python3
"""Emit hw/fk33/rtl/fk33_card.vhd -- the board-facing face of subsystems B, C
and D, so the block designer can instantiate them.

THE CARD IS A TWO-CELL BLOCK DESIGN.  Subsystem A is its own cell,
`hw/fk33/rtl/fk33_engine.vhd`, wrapping `matvec_int4_desc_axi` and its 28
masters.  This is the OTHER cell: `rtl/fk33_llama_top.vhd` at `A_DESC = true`,
which carries B, C and D and DRIVES A's descriptor plane over a 23-port `a_*`
seam.  `ga_desc` there instantiates `a_job_counter` and `a_desc_adapter` only
-- the control plane -- and deliberately contains no A compute unit.

WHY A GENERATED WRAPPER RATHER THAN THE ENTITY ITSELF.  Three packager rules,
none of which any bench can see, because they belong to the IP packager and not
to VHDL:

  * `[IP_Flow 19-734]`  `natural` is not a port type.  The card top has four,
    all of them the host region-file window.
  * `[IP_Flow 19-627]`  a port width is an XPath expression over the generics
    and may not call a function.
  * A FLATTENED VECTOR IS NOT AN INTERFACE.  `gen_fk33_engine.py` says it
    plainly: "Vivado's block designer cannot see a flattened vector as AXI at
    all, so it cannot be connected to `hbm/SAXI_nn`, which is an interface
    pin."  On this top exactly two masters have that shape -- C's reads.

The wrapper also declares NO GENERICS.  That is deliberate: it gives the
packager a cell with nothing to infer, and it puts the CONFIGURATION in this
file, where it is reviewable, rather than in a block-design property.

THE CONFIGURATION, and each entry is a decision:

  B_STATE_AXI = true   B's recurrent state behind an AXI master (`bst_*`).
                       Default false, and every composed measurement before
                       2026-09-07 was taken with it off.
  C_KV_AXI    = true   C's KV cache behind three masters (`kv_*`).  Same.
  C_KV_BLOCK  = 32     REQUIRED.  `attn_kv_axi` asserts `KV_BLOCK >= 16` (its
                       record is a byte layout on a 16-byte granule at the
                       mandatory CM_W = 8), and the generic's default here is
                       4.  So `C_KV_AXI = true` at the default is not a legal
                       configuration, and 32 is the composed shape's value.

The `--const` values are read FROM THE VHDL, not from a comment: `NREGION` and
`region_max(mk_shape(MODEL, NCARDS))` come from a GHDL probe, and `A_NPORTS`
is `rtl/llama_map_pkg.vhd:69`.  Note `A_NPORTS = 5` is the SIMULATION path's A
(`matvec_int4`, 4 weight ports plus 1 scale); the card's A is the 28-master
descriptor unit in the other cell, so those five ports are not the card's.
"""

import os
import subprocess
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tools"))
import genstamp  # noqa: E402  (needs REPO, which is computed above)
OUT = os.path.join(HERE, "rtl", "fk33_card.vhd")
SRC = os.path.join(REPO, "rtl", "fk33_llama_top.vhd")
# THE REAL NORM GAIN IMAGE, 65 x 4096 entries at NORM_W_EXP = 12, written by
# sim/ooc_nwrom_gen_image.py and committed (track E of
# docs/2026-09-18_b-constants-path.md).  An ABSOLUTE path derived from this
# script's own location, because `NORM_W_IMAGE` is opened by file_open at
# elaboration from wherever Vivado's cwd happens to be; the BC-250 holds the
# repo at the same absolute path, so the generated wrapper is valid on both
# lanes.  Refused here if absent: a missing image fails only at elaboration,
# hours in, as `file_open ... severity failure`, which synthesis may not even
# honour.
# THE MODEL, 2026-09-23 (27B prep).  See tools/model_cfg.py.  FK33_MODEL names
# the rtl/model_cfg_pkg.vhd record this card is built for; unset, it is the
# package's own binding (QWEN35_9B today) and nothing below changes.  It
# selects the two images and the REGMAX port-range constant, and it is
# STAMPED, so hw/fk33/gen_pcieep.py can refuse to wire a seam for one model
# around a card generated for another.  A non-default model ALSO needs the
# package the build compiles rebound, which gen_pcieep.py does from the same
# variable (hw/fk33/gen/model_cfg_pkg_<NAME>.vhd); this file only picks images.
import model_cfg  # noqa: E402
MODEL_ENV = os.environ.get("FK33_MODEL") or None
MODEL_PKG, MODEL_NAME = model_cfg.load(MODEL_ENV)
MODEL_SFX = MODEL_PKG.image_suffix(MODEL_NAME)
MODEL_REGMAX = MODEL_PKG.regmax(MODEL_NAME)
NORM_W_HEX = os.path.join(REPO, "hw", "fk33", "gen", "norm_w_%s.hex" % MODEL_SFX)
if not os.path.exists(NORM_W_HEX):
    sys.exit("gen_fk33_card.py: the norm gain image %s does not exist; "
             "tools/pack_gdn_consts.py appends its rows to the constants "
             "image the NORM_HBM card reads.  Run sim/ooc_nwrom_gen_image.py "
             "(track E) first." % NORM_W_HEX)
# THE REAL QK-NORM GAIN IMAGE, 8 attention layers x (q, k) x 256 entries at
# C_QKN_EXP = 12, written by tools/gen_qkn_image.py and committed (TRACK F,
# 2026-09-18; the last stand-in after docs/2026-09-18_b-constants-path.md).
# Same absolute-path and refuse-if-absent rules as NORM_W_HEX, for the same
# reasons.  Held to its generator by sim:qknimage.
QKN_HEX = os.path.join(REPO, "hw", "fk33", "gen", "qkn_%s.hex" % MODEL_SFX)
if not os.path.exists(QKN_HEX):
    sys.exit("gen_fk33_card.py: C_QKN_IMAGE %s does not exist; the card "
             "would elaborate the synthetic QK-norm gain ramp, or fail at "
             "file_open hours into synthesis.  Run tools/gen_qkn_image.py "
             "(track F) first." % QKN_HEX)

# ---- the THIRD cell: the B/C grant ---------------------------------------
# A takes 28 HBM masters, B needs 2 and C needs 3, which is 33 against the 30
# the host leaves free.  `rtl/bc_port_grant.vhd` closes B-versus-C to 3 SHARED
# ports with a drain interlock, and it belongs in the block design between the
# card cell and hbm/SAXI_nn rather than inside the card top -- putting it
# inside would mean hand-writing a 141-port RTL level around a generated one.
#
# It is already packager-legal (63 ports, 0 refusals); it only needs its
# flattened groups cut into named interfaces: C's TWO reads on the requester
# side, and the THREE shared masters on the pool side.
GRANT_OUT = os.path.join(HERE, "rtl", "fk33_bc_grant.vhd")
GRANT_SRC = os.path.join(REPO, "rtl", "bc_port_grant.vhd")

GRANT_C2 = ",".join([
    "c_arvalid", "c_arready", "c_araddr", "c_arlen",
    "c_rvalid", "c_rdata", "c_rlast", "c_rready",
])
GRANT_M2 = ",".join([
    "m_arvalid", "m_araddr", "m_arlen", "m_arready",
    "m_rvalid", "m_rdata", "m_rlast", "m_rready",
    "m_awvalid", "m_awaddr", "m_awlen", "m_awready",
    "m_wvalid", "m_wdata", "m_wlast", "m_wready",
    "m_bvalid", "m_bready",
])

GRANT_ARGS = [
    "--src", GRANT_SRC,
    "--entity", "bc_port_grant",
    "--wrapper", "fk33_bc_grant",
    "--split", "2:" + GRANT_C2,
    "--split", "2:" + GRANT_M2,
]

# C's two read masters, carried flattened on the card top.  EXPLICIT, because a
# width being divisible by 2 does not make a port two masters: `kv_awaddr` is
# 16 bits and is one, and inferring here would cut a working interface in half.
KV_READ = ",".join([
    "kv_arvalid", "kv_arready", "kv_araddr", "kv_arlen", "kv_arsize",
    "kv_arburst", "kv_rvalid", "kv_rready", "kv_rdata", "kv_rlast", "kv_rresp",
])

ARGS = [
    "--src", SRC,
    "--entity", "fk33_llama_top",
    "--wrapper", "fk33_card",
    "--const", "NREGION=14",
    # region_max(mk_shape(MODEL, 1)): 12288 at 9B, 17408 at 27B, both MEASURED
    # by GHDL 2026-09-23 and pinned in tools/model_cfg.py.
    "--const", "REGMAX=%d" % MODEL_REGMAX,
    "--const", "A_NPORTS=5",
    # A_DESC = true IS THE WHOLE POINT OF THIS CELL and it was missing from
    # the first version of this list, which is worth recording because nothing
    # complained about the omission directly.  With A_DESC false the `ga_real`
    # generate is instantiated, bringing `matvec_int4` -- the SIMULATION path's
    # A, five masters at ROWS_IF 4 -- into a cell whose entire purpose is to
    # drive the OTHER cell's A over the `a_*` seam.
    #
    # The symptom was not "A_DESC is false".  It was
    #   [Synth 8-549] port width mismatch for port 'm_arvalid':
    #                 port width = 49, actual width = 5
    # because A_ROWS_IF = 48 asks `matvec_int4` for 49 masters while
    # `A_NPORTS` is a package CONSTANT of 5 (llama_map_pkg.vhd:69, pinned
    # because `weight_streamer.vhd` fixes NPORTS_W = ROWS_IF = 4 at BLK 32 /
    # AXI_DW 128).  That reads as "A_ROWS_IF = 48 is illegal here", which is
    # true of `ga_real` and irrelevant to this cell -- the path should not
    # exist at all.
    "--generic", "A_DESC=true",
    "--generic", "B_STATE_AXI=true",
    # B_SRC_REAL: subsystem B takes its conv taps, alpha and beta from the
    # regions the schedule wrote (R_QKV and the two gate projections) instead
    # of the `m12` stand-ins that every card build so far ran.  MEASURED
    # 2026-09-18, docs/debugging/2026-09-18_the-card-runs-subsystem-b-on-
    # stand-in-inputs-and-weights.md: the composed card computed B on
    # synthetic inputs and synthetic weights.  Legal here because B_STATE_AXI
    # is true: rtl/llama_top.vhd asserts `not (B_SRC_REAL and not
    # B_STATE_AXI and tok_pos > 0)`, and the pair was verified with the tier
    # on 2026-09-05.  docs/2026-09-18_b-constants-path.md, track C.
    "--generic", "B_SRC_REAL=true",
    # B_CONST_HBM=true: the fourth, load-only phase of gdn_state_store that
    # brings the learned conv weights, dt bias, A and ssm norm gain in from
    # HBM at `bst_const_base` (seam 0x84/0x88, hbm.gdn_const_base, image by
    # tools/pack_gdn_consts.py).  Landed f425d82, 2026-09-18.  MEASURED at
    # the sim shape: with B_SRC_REAL, B_STATE_AXI and this, 9 of 9 R_Y seams
    # over 3 tokens match tools/ref9b/gdn_oracle.py --b-src-real --b-const
    # bit for bit, and 0 of 9 with either the constants or the inputs left
    # as stand-ins.  Without this line B's arithmetic is not the model's
    # whatever its inputs are.  tools/gen_bd_wrapper.py emits generics
    # VERBATIM and checks nothing against the entity, which is why this line
    # waited for the generic to exist in rtl/fk33_llama_top.vhd.
    "--generic", "B_CONST_HBM=true",
    "--generic", "C_KV_AXI=true",
    # ---------------------------------------------------------------------
    # HOST_WINDOW=false IS THE CARD CONFIGURATION, AND IT WAS NEVER SET.
    #
    # MEASURED 2026-09-10, and rtl/region_mem.vhd states it outright in the
    # comment above the generic: llama_top exposes hr_reg/hr_addr/hr_data as a
    # COMBINATIONAL, full-range random read into the region file, and
    #   "A memory with a combinational read port CANNOT be a BRAM, so while
    #    that port exists this store is LUTs and registers no matter what
    #    shape the array has.  MEASURED 2026-09-02: Vivado reports
    #    `[Synth 8-11357] ... RAM mem_reg with 2752512 registers` ...
    #    Reorganising the array from flat to per-region did not change it,
    #    because the array's shape was never the cause."
    #
    # The generic DEFAULTS TO TRUE, `fk33_llama_top` re-declares it as `true`,
    # and nothing here overrode it -- so every card build so far asked Vivado
    # to optimise 2.75 MILLION REGISTERS.  That is a sufficient explanation for
    # the synthesis wall: ten builds, ~40 hours, none of which ever emitted a
    # phase marker past `Starting RTL Elaboration`.
    #
    # The port is DEAD ON THE CARD -- nothing on the board drives or consumes
    # it; it exists for sim/tb_llama_top.vhd, which reads results through it.
    # region_mem's own comment records the decision as Oren's, 2026-09-02:
    #   TRUE  (default) -- simulation.  Identity against llama_top is proven
    #                      in this configuration.
    #   FALSE           -- the card.  hr_data reads zero and the banks can
    #                      infer BRAM.
    # It was decided and then never wired into this generator.  Same defect
    # class as the KV geometry above, in the same file, found the same way.
    "--generic", "HOST_WINDOW=false",
    # ======================================================================
    # THE THREE SWITCHES THAT MAKE THIS A CARD THAT CAN RUN INFERENCE.
    # Added 2026-09-11. Before this the card passed NONE of them, so it built
    # subsystem C as a STUB and could not have run the model whatever happened
    # to synthesis. See docs/debugging/2026-09-11_the-card-builds-subsystem-c-
    # as-a-stub.md. PLAN_TO_FIRST_INFERENCE.md:236 required all of them.
    #
    # C_REAL gates `gcr`, which is where attn_block AND attn_kv_axi live --
    # fk33_llama_top instantiates attn_block exactly once, at :5893, inside it.
    # With C_REAL false, `gc` elaborates instead: a three-state stub FSM that
    # hardwires u_err(U_C) <= '0'. It ALSO makes the five KV generics below
    # inert (they are consumed inside gcr) and makes `gkvtie` tie the kv0/kv1
    # AXI ports off, despite the block design wiring them to HBM.
    "--generic", "C_REAL=true",
    # NORM_REAL gates `gvr`, the real norm, against a stub at `gv`.
    "--generic", "NORM_REAL=true",
    # SWG_REAL gates `gsr`, the real SwiGLU (rtl/swiglu_mem.vhd: Q12
    # silu(g)*u with bfp_pack's pack), against the `g*u / 2**MANT_W` stand-in
    # at `gv`.  Added 2026-09-19.  Before this every card build computed H
    # as a plain product with no gate, and the token-0 bisection on silicon
    # found G and U right and H wrong in every block
    # (docs/debugging/2026-09-19_the-swiglu-on-the-card-is-a-product-with-
    # no-gate.md).  It was the LAST stand-in in the composed top.  llama_top's
    # default is FALSE so every existing bench elaborates unchanged; the
    # card wants the real unit, exactly as it wants NORM_REAL.
    "--generic", "SWG_REAL=true",
    # NORM_HBM (2026-09-23, plan Task 2 of docs/superpowers/plans/
    # 2026-09-23-27b-two-card.md): the RMSNorm gain row of each OP_VEC_NORM is
    # READ FROM HBM at the op's accept, selected by the descriptor's
    # `const_base`, instead of from an elaboration-time NORM_W_IMAGE table
    # indexed by a per-token counter.  Two reasons, both MEASURED: the table
    # was 99 block-RAM tiles at 9B and 231 at 27B (the 27B card does not fit
    # with it), and the counter served card 1 of the two-card split block 0's
    # gain (docs/debugging/2026-09-23_the-norm-gain-is-indexed-by-a-per-token-
    # counter.md).  The rows are appended to the GDN constants image by
    # tools/pack_gdn_consts.py from NORM_W_HEX above, the same values the
    # table held; NORM_W_IMAGE is left empty so no table is elaborated.  A
    # card built from this REQUIRES an image whose manifest declares
    # hbm.norm_const_rows (tools/hbm_map.py refuses nothing without it, but
    # says so).
    "--generic", "NORM_HBM=true",
    # C_QKN_IMAGE: the REAL QK-norm gains, one q and one k vector of 256 per
    # attention layer in schedule order, read at elaboration into a table
    # indexed by the C job's layer ordinal (fk33_llama_top.vhd, the
    # C_QKN_IMAGE comment).  Empty, the default and what every card build
    # before 2026-09-18 used, keeps the SYNTHETIC `qkn_const` ramp, which is
    # a wrong number at every attention layer.  C_QKN_EXP stays at its
    # default of 12, the exponent the image was packed at.
    "--generic", 'C_QKN_IMAGE="%s"' % QKN_HEX,
    # SMP_EN BUILDS THE SAMPLER, AND WITHOUT IT THE CARD CANNOT SAY WHICH TOKEN
    # IT PRODUCED.  llama_top's default is FALSE, which ties the entire logits
    # stream off: `gsmptie` drives smp_* to zero and the seam's `smp_token`
    # carries nothing.  Every other piece of the path already exists -- the
    # ga_desc adapter has the producer half (`smp_be_we`, `smp_run`, and
    # `j_smp <= job_flags(1)` for FLG_TO_SMP), and gen_pcieep.py wires
    # `smp_token` from the card to the seam -- so this generic is the whole
    # difference between a card that computes a token and a card that can
    # report one.
    #
    # THE TWO CAPS BITS FOLLOW THIS FLAG AND ARE CHECKED AGAINST IT.
    # tools/check_seam_regs.py derives its SAMPLER and LOGITS expectations from
    # this line rather than hardcoding them, so flipping it here REQUIRES
    # CAPS_FLAGS_V in rtl/fk33_seam.vhd to set bits 2 and 3. That check exists
    # because the reverse mistake shipped: bit 2 was set while SMP_EN was
    # false, telling every host to wait for an argmax that never arrives.
    "--generic", "SMP_EN=true",
    # C_N_ROT: NOT a free choice and NOT the declared default. llama_top's
    # default is 8, which is SIMULATION-scaled -- the same trap as C_KV_BLOCK's
    # default of 4. The RoPE table is GENERATED for N_ROT = 64:
    #   rtl/imrope_pkg.vhd   IMROPE_NPAIR = 32, IMROPE_W is (0 to 31)
    #   tools/gen_imrope_pkg.py   NPAIR = 32   # N_ROT / 2
    #   rtl/attn_twiddle.vhd  NPAIR : positive := 32
    #   rtl/attn_block.vhd    N_ROT : positive := 64  -- GGUF rope.dimension_count
    # At 8 the design would index 4 of the 32 table entries. That is IN RANGE,
    # raises nothing, and rotates the wrong number of dimensions -- a bitstream
    # that builds and computes garbage, which is the defect class this file has
    # already shipped once.
    "--generic", "C_N_ROT=64",

    "--generic", "C_KV_BLOCK=32",
    # ---------------------------------------------------------------------
    # THE 9B KV GEOMETRY.  MEASURED 2026-09-09: these five were NEVER SET, so
    # every card build so far synthesised `rtl/fk33_llama_top.vhd`'s DEFAULTS
    # -- a KV cache of FOUR positions with a context length of ONE, K based at
    # byte 16 and V at byte 4064, on a 16-bit address bus.  That is the bench
    # stand-in, not Qwen3.5-9B.
    #
    # The symptom was visible in every build and nothing branched on it:
    #   CRITICAL WARNING: [BD 41-2383] Width mismatch when connecting input
    #   pin '/bcgrant/c0_araddr'(33) to pin '/card/kv0_araddr'(16) - Only
    #   lower order bits will be connected, and other input bits of this pin
    #   will be left unconnected.
    # Twenty of them, across kv0/kv1/kv_aw and the host register address.
    # The build gates on `^ERROR`, and a CRITICAL WARNING is not one, so a
    # SILENT 17-BIT ADDRESS TRUNCATION on C's entire KV path passed every
    # gate this project has. C would have read and written the low 64 KiB of
    # HBM for every head of every layer, and the bitstream would have run.
    #
    # The values are `rtl/fk33_llama_top.vhd`'s own documented shipping set
    # (the comment block above C_K_BASE_CH), not invented here.
    #
    # C_MAXPOS IS SAFE TO RAISE ONLY BECAUSE C_KV_AXI IS TRUE.  The
    # behavioural cache that C_MAXPOS would size is inside
    # `gkvmem : if not C_KV_AXI generate`, so it is not instantiated at all
    # here; the file records it costing 8.9 GB of elaboration at C_MAXPOS 256
    # when it IS instantiated. With the real cache in HBM, C_MAXPOS buys only
    # POSW = clog2(C_MAXPOS+1) = 17 bits of position width against 3 today.
    #
    # C_CTXLEN = C_MAXPOS is legal, and was not always: POSW used to be
    # clog2(C_MAXPOS) and the guard demanded both `C_CTXLEN <= C_MAXPOS` and
    # `C_CTXLEN < 2**POSW`, which is self-contradictory at exactly the
    # boundary. That is already fixed in the RTL (POSW = clog2(C_MAXPOS+1)).
    "--generic", "C_KV_ADDR_W=33",
    # SINCE 2026-09-20 THE TWO BASES ARE DEFAULTS, NOT THE ADDRESS C USES.
    # MEASURED on silicon that day (docs/debugging/2026-09-20_the-kv-cache-
    # base-is-compiled-into-the-bitstream.md): these generics are the FLAT
    # manifest's layout, the loaded image was the lane-striped one (kv_base
    # 0x1AD71C000), and every C job wrote its records into weight pieces --
    # 40 objects corrupted, predicted exactly by the 64 compiled slot heads.
    # The card's `kv_k_base`/`kv_v_base` input ports (rtl/llama_top.vhd,
    # beside bst_state_base) now carry the pair, the seam drives them from
    # A_KVK_LO/HI (0x90/0x94) and A_KVV_LO/HI (0x98/0x9C), and the host
    # writes those from the loaded manifest's hbm.kv_base at model load --
    # the same path bst_state_base already took.  gen_bd_wrapper strips the
    # port defaults, so on the card the generics below reach NOTHING but the
    # elaboration guards; they are kept at the flat manifest's values so that
    # sim:kvmap's identity rows (the flat manifest against the defaults) and
    # sim/realshape_gate.sh's real_kv_map row keep the same meaning.
    #
    # RE-DERIVED 2026-09-18 from the migrated manifest, and the gate row
    # sim:kvmap is what forced it.  The old values (282598912 / 353902080) put
    # the K cache at 0x10D81E000, which leaves EXACTLY 25,264,128 B between
    # weights_end and the K base -- the old, under-sized GDN arena figure.
    # The correct GDN arena is 26,443,776 B (it omitted the conv tap history;
    # docs/debugging/2026-09-17_gdn-arena-omitted-the-conv-tap-history.md),
    # so B's recurrent state overran C's K cache by 1,179,648 B.  The RTL
    # constant inherited the same defect the manifest had.
    #   C_K_BASE_CH = hbm.kv_base / 16              = 0x10D93E000 / 16
    #   C_V_BASE_CH = (kv_base + 8704 * C_MAXPOS) / 16
    #               = (4522762240 + 8704 * 65536) / 16 = 318324224
    # Both re-derived by tools/check_kv_map.py against the manifest; the row
    # is an IDENTITY, so a manifest that moves again fails the gate rather
    # than silently disagreeing with the DEFAULT.
    "--generic", "C_K_BASE_CH=282672640",
    "--generic", "C_V_BASE_CH=318324224",
    # C_MAXPOS HALVED 2026-09-20, 131072 -> 65536, so the STRIPED layout fits.
    # The striped manifest has 1,378,082,816 B free above the GDN state
    # (hbm.free_after_gdn); two regions of MAXPOS * 8704 B each need
    # 2*131072*8704 = 2,281,701,376 B (does not fit) or 2*65536*8704 =
    # 1,140,850,688 B (fits, 237 MB spare).  The seam publishes this value
    # at A_KV_MAXPOS (hw/fk33/gen_pcieep.py sets the seam's MAXPOS from THIS
    # line) so the host refuses a manifest whose KV extent is smaller than
    # the pair rather than discovering it as corrupted weights.  C_CTXLEN
    # follows it (the RTL requires C_CTXLEN <= C_MAXPOS).  The cost is
    # context: 65,536 tokens, half of Qwen3.5-9B's native 131,072, and one
    # bit of POSW (17 against 18); nothing else in the card reads C_MAXPOS
    # (the behavioural cache it would size is not instantiated, C_KV_AXI).
    "--generic", "C_MAXPOS=65536",
    "--generic", "C_CTXLEN=65536",
    # D'S PER-JOB WATCHDOG.  The default, 200,000 cycles, was set when B's
    # state was on chip and the benches ran a SCALED shape.  MEASURED on
    # silicon 2026-09-18 (the first GO on the composed card,
    # docs/debugging/2026-09-18_first-token-on-silicon-stops-at-step-7.md):
    # steps 0-6 (a norm and six A jobs, 25 MB of weights) took ~320,000
    # cycles, then the first B job hit the watchdog at exactly 200,000.
    # DERIVED from the RTL geometry, a 9B B job cannot fit: one recurrent
    # pass is 32*(128/4)*128 = 131,072 cycles and the tiered store moves
    # 1,101,824 B in and out over a 256-bit port, 68,864 beats, before any
    # HBM latency.  And at the measured A rate the 12,288-row FFN jobs need
    # ~320,000 each.  4,000,000 is ten times the largest derived job and
    # still 53 ms at 75 MHz, so a hung unit is reported, not waited on
    # forever.  seq_desc_fetch's counter is 32 bits.
    "--generic", "WDOG_LIMIT=4000000",
    # A_ROWS_IF = 48 IS NOT A TUNING CHOICE, IT IS THE SEAM WIDTH.
    # `hw/fk33/gen_fk33_engine.py` pins `ROWS_IF = 48` (TRACK LEVERC48 measured
    # "distributed" at 48 as -42,633 CLB LUT), so the engine cell's
    # `d_y_data` is 48*64 = 3072 bits and `d_y_mask` is 48.  The card top's
    # `A_ROWS_IF` DEFAULTS TO 4, which makes `a_y_data` 256 bits and `a_y_mask`
    # 4 -- a 12x mismatch on the seam that joins the two cells.
    #
    # Found by comparing the two entities' port lists rather than by a tool:
    # nothing in either file references the other, and each is internally
    # consistent, so the disagreement is invisible until they are connected.
    # This is also what makes `--generic` drive width folding load-bearing
    # rather than defensive -- a pin that did not reach the folding would leave
    # the wrapper's port 256 bits wide over a 3072-bit instance.
    "--generic", "A_ROWS_IF=48",
    # A_JOB_STRIDE = 0x40000 (262,144) EXISTS ONLY TO SATISFY A GUARD THAT IS
    # OVER-BROAD IN THIS CONFIGURATION, and saying so is the point of this note.
    #
    # `fk33_llama_top.vhd:1092` is
    #     CHK_A_BLOCK : natural := A_JOB_STRIDE - (A_ROWS_IF + 1) * A_SUB_BYTES
    # which is the project's out-of-range-natural idiom for a compile-time
    # assertion, because Vivado silently ignores `assert ... severity failure`
    # in synthesis.  At A_ROWS_IF = 48 it evaluates to
    # 32,768 - 49*4,096 = -167,936 and Vivado refuses with
    # `[Synth 8-11323] assigned value '-167936' out of range`.
    #
    # The guard is CORRECT arithmetic and its own comment says what it guards:
    # "the run-time half of this bound is A_SUB_BEATS / A_SCL_BEATS in the
    # `ga_real` generate; this is the half a synthesis run can see."  But
    # `ga_real` is `if not A_BEHAV and not A_DESC generate`, so at A_DESC = true
    # it is NOT INSTANTIATED, and MEASURED by grep, A_JOB_STRIDE appears
    # nowhere else outside that generate.  The constant is declared in the
    # architecture's declarative region, so it is evaluated regardless of
    # whether the path it describes exists.
    #
    # So the guard fires over a memory map this configuration does not build:
    # in the card, A's weight sub-regions belong to the OTHER cell,
    # `fk33_engine`, and A_ROWS_IF here only sizes the `a_y_*` seam.  262,144
    # is 49*4,096 rounded up to a power of two; nothing reads it.
    #
    # The cleaner fix is to make CHK_A_BLOCK conditional on `not A_DESC` in
    # rtl/llama_top.vhd and regenerate.  Deliberately NOT done here: that edits
    # a guard, and a guard weakened by someone who only wanted their own build
    # to pass is how guards stop working.
    "--generic", "A_JOB_STRIDE=16#40000#",
    "--split", "2:" + KV_READ,
]


# ---------------------------------------------------------------------------
# TRIM OVERRIDES, for a FIRST card bitstream that need not be full 9B geometry.
#
# WHY THIS SHAPE.  The `"--generic", "NAME=VALUE"` literals above are left
# EXACTLY as they are and the override is applied to the built list here,
# because tools/check_kv_map.py reads this file's SOURCE TEXT with a regex
# (read_card / _read_bool_generic).  Rewriting a literal into an f-string or an
# os.environ call would make those rows stop matching, and a checker whose
# pattern matches nothing REPORTS NOTHING -- the recorded silent-empty failure,
# which is indistinguishable from a pass.
#
# CONSEQUENCE, AND IT WAS REAL UNTIL 2026-09-20: with an override active,
# check_kv_map.py validated the DEFAULT geometry while the build used the
# trimmed one, and reported `40 rows, 0 refused` about a card it had never
# read.  Two things kept that detectable rather than silent:
#   1. a loud stderr banner whenever an override is in force, and
#   2. the value lands in the GENERATED VHDL as `C_KV_BLOCK => N,`, so
#      `grep -E 'C_KV_BLOCK|A_ROWS_IF' hw/fk33/rtl/fk33_card.vhd` states what
#      was really built.
# CLOSED 2026-09-20 BY TRACK KVGEOM, and the remedy was not a third tell.
# `tools/check_kv_map.py` now reads `hw/fk33/rtl/fk33_card.vhd` -- the file
# the build compiles -- instead of the source text below, so the trimmed
# value IS the value it checks, and it reads the GENSTAMP block so that a
# trim with no KVR authority (A_ROWS_IF) is still named.  An overridden tree
# now makes the kvmap gate row REFUSE, which is the correct verdict: the
# built geometry and sim/realshape_gate.sh's KVR block have diverged.
# MEASURED, both directions:
#   FK33_C_KV_BLOCK=16 regenerate, then `gen_fk33_card.py --check` IN THAT
#   SAME SHELL prints OK and rc=0 -- so sim:fk33card cannot see a legitimate
#   trim, and sim:kvmap is the only row that can.
#   Conversely a generator edit that is regenerated consistently
#   (C_MAXPOS 65536 -> 131072) leaves `--check` at rc=0 and is caught only by
#   sim:kvmap's `built card C_MAXPOS == KVR C_MAXPOS`.  The two rows are
#   complementary; neither is redundant.
# The literals below are STILL left exactly as they are, for the reason in
# the paragraph above -- but note that nothing reads them any more, so a
# future rewrite into an f-string no longer silently blinds a checker.
# A TRIM IS NOT A FREE PARAMETER.  MEASURED 2026-09-11, the hard way: this
# dispatcher trimmed C_KV_BLOCK 32 -> 4 on the reasoning that an 8x cut was
# well characterised for DSPs, and never checked the legal set.  4 is ILLEGAL
# at the shipping shape and the build was doomed from launch.
#
# rtl/llama_top.vhd states the rule where it is easy to miss, because the
# generic's own default is the ILLEGAL value for this configuration:
#     C_KV_BLOCK : positive := 4;   <- correct only when C_KV_AXI is FALSE
#     "legal set at head_dim 256 is {16,32,64,128}"
# The card sets C_KV_AXI=true, and then attn_kv_axi requires a 16-byte granule:
# KV_BLOCK*CM_W/8 must be a multiple of 16, i.e. KV_BLOCK >= 16.  attn_head_dim
# is 256 for BOTH 9B and 27B, so this does not relax at either shape.
#
# It would NOT have been silent -- rtl/attn_kv_axi.vhd's CHK_HDR_FITS is the
# out-of-range-natural idiom precisely so it survives Vivado, and that file
# records the measurement: at HEAD_DIM 256 / KV_BLOCK 4 synthesis FAILS with
# "[Synth 8-11323] assigned value '-48' out of range".  But that fires deep in
# elaboration, hours in.  Refusing here costs nothing and fails in a second.
LEGAL = {
    "C_KV_BLOCK": (
        (16, 32, 64, 128),
        "attn_kv_axi needs a 16-byte granule (KV_BLOCK*CM_W/8 a multiple of 16,"
        " so >= 16) and attn_block needs HEAD_DIM/KV_BLOCK >= 2; head_dim is 256"
        " at both 9B and 27B. See rtl/llama_top.vhd and rtl/attn_kv_axi.vhd:412.",
    ),
    # A_ROWS_IF has no legal set recorded anywhere in the tree.  Left unchecked
    # DELIBERATELY rather than guessed at: a fabricated bound would be worse
    # than none, because it would read as authoritative.
    # C_MAXPOS (2026-09-23, 27B prep): the KV arena a card must be given,
    # 2 * C_MAXPOS * 8704 B.  A 27B card carries ~7.4 GB of weights and cannot
    # hold the 9B's 65,536; the packer's --card-maxpos must be given the same
    # value.  Powers of two only, so POSW = clog2(C_MAXPOS+1) and the arena
    # arithmetic stay the shapes every measurement so far was taken at.
    "C_MAXPOS": (
        (4096, 8192, 16384, 32768, 65536, 131072, 262144),
        "the KV arena is 2 * C_MAXPOS * 8704 B and the packer sizes it from"
        " the same number (--card-maxpos); C_CTXLEN follows it.",
    ),
}

TRIMMABLE = ("C_KV_BLOCK", "A_ROWS_IF", "C_MAXPOS")
# A trim that must move TWO generics together.  The RTL requires
# C_CTXLEN <= C_MAXPOS and the card sets them equal (see the C_MAXPOS comment
# below), so trimming one and not the other is never what is meant.
COUPLED = {"C_MAXPOS": ("C_MAXPOS", "C_CTXLEN")}
_trims = []
for _k in TRIMMABLE:
    _v = os.environ.get("FK33_" + _k)
    if not _v:
        continue
    if not _v.isdigit() or int(_v) <= 0:
        sys.exit("FK33_%s must be a positive integer, got %r" % (_k, _v))
    if _k in LEGAL and int(_v) not in LEGAL[_k][0]:
        sys.exit("FK33_%s=%s is NOT in the legal set %s.\n  %s\n"
                 "  Refusing here rather than letting synthesis discover it hours in."
                 % (_k, _v, list(LEGAL[_k][0]), LEGAL[_k][1]))
    for _g in COUPLED.get(_k, (_k,)):
        _hit = 0
        for _i in range(len(ARGS) - 1):
            if ARGS[_i] == "--generic" and ARGS[_i + 1].startswith(_g + "="):
                _was = ARGS[_i + 1].split("=", 1)[1]
                ARGS[_i + 1] = "%s=%s" % (_g, _v)
                _trims.append("%s %s -> %s" % (_g, _was, _v))
                _hit += 1
        # Exactly one, or the override silently did nothing (or too much).
        if _hit != 1:
            sys.exit("FK33_%s: expected exactly 1 generic %s to override, matched %d"
                     % (_k, _g, _hit))
# THE A LEVERS (plan docs/superpowers/plans/2026-11-17-a-job-overhead.md): FK33_A_LEVERS=1
# builds unit A's wide drain (F1), x keep (F2) and wide x copy (F3) into the card top.
# Unset (the default, and every FK33 card) leaves all three false.  Only the Jungle Cat
# card sets it (hw/jc/card/gen_jc_card.py JC_A_LEVERS=1, which needs JC_A_TILED=1: F3's
# x group port exists in the tiled A only).  The program picks the path per job
# (FLG_X_KEEP, FLG_X_NARROW, FLG_Y_NARROW), so one bitstream runs all four silicon
# attribution programs.
A_LEVERS_ENV = os.environ.get("FK33_A_LEVERS") or None
if A_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_A_LEVERS must be unset or 1, got %r" % A_LEVERS_ENV)
if A_LEVERS_ENV == "1":
    _i = ARGS.index("A_JOB_STRIDE=16#40000#")
    ARGS[_i + 1:_i + 1] = ["--generic", "A_DRAIN_WIDE=true",
                           "--generic", "A_X_KEEP=true",
                           "--generic", "A_X_WIDE=true"]

# THE B LEVERS (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md): FK33_B_LEVERS=1
# builds subsystem B at 16 recurrence lanes (B_RECUR_LANES, the ceiling WPB >= 1 in
# rtl/gdn_state_axi.vhd allows) with gdn_state_store's narrow movers a beat wide (B_NWIDE).
# Values are bit-identical (sim/tb_gdn_block_vec_27b*.vhd, sim/tb_bmover_phases_27b*.vhd);
# only the cycles move.  Unset (the default, and every FK33 card) binds neither, so the
# card keeps fk33_llama_top's B_RECUR_LANES 4 and the levers patch's B_NWIDE false.  Only
# the Jungle Cat card sets it (hw/jc/card/gen_jc_card.py JC_B_LEVERS=1); gen_pcieep.py
# refuses it on the plain FK33 path.
B_LEVERS_ENV = os.environ.get("FK33_B_LEVERS") or None
if B_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_B_LEVERS must be unset or 1, got %r" % B_LEVERS_ENV)
# plan 2026-11-23-b-lanes-nwide Task 16: under FK33_B_LEVERS=1 the card also binds
# B_CLK_SPLIT => true (lever W: B's block on b_bclk, its movers and the bst_* master on
# b_aclk, rtl/gdn_bsplit.vhd) and B_NB_ENG => FK33_B_NB_ENG (lever H's head engines,
# default 1: legal at every shape, so a card that does not ask gets one engine; only
# hw/jc/card/gen_jc_card.py asks, JC_B_NB_ENG, default 1 since spec rev 4 section 2.8, which
# retires 3 on the JC levers card).  The generator refuses an
# engine count the model's heads cannot split (R19: VAL_HEADS mod n = 0 and
# (VAL_HEADS / n) mod KEY_HEADS = 0; 1 or 3 at 27B, 1 or 2 at 9B), so a bad knob dies
# here and not at elaboration.  Without the levers the two clock inputs b_aclk and
# b_bclk are OMITTED from the wrapper (tools/gen_bd_wrapper.py --omit, R34): they are
# unused with B_CLK_SPLIT false and would reach the block design as unconnected clocks
# (BD 41-758).  FK33_B_NB_ENG without FK33_B_LEVERS=1 is refused: it would bind nothing.
B_NB_ENG_ENV = os.environ.get("FK33_B_NB_ENG") or None


def b_nb_eng_refusal(n_text, val_heads, key_heads):
    """None if `n_text` is a legal B_NB_ENG for the shape, else the reason (R19)."""
    if not re.fullmatch(r"[1-9][0-9]*", n_text or ""):
        return "is not a positive integer"
    n = int(n_text)
    if val_heads % n:
        return "does not divide VAL_HEADS %d" % val_heads
    if (val_heads // n) % key_heads:
        return ("gives %d value heads per engine, not a multiple of KEY_HEADS %d (R19)"
                % (val_heads // n, key_heads))
    return None


if B_NB_ENG_ENV is not None and B_LEVERS_ENV != "1":
    sys.exit("FK33_B_NB_ENG=%s needs FK33_B_LEVERS=1: B_NB_ENG is bound only on the "
             "B levers card" % B_NB_ENG_ENV)
if B_LEVERS_ENV == "1":
    _nb = B_NB_ENG_ENV or "1"
    _why = b_nb_eng_refusal(_nb, MODEL_PKG.field(MODEL_NAME, "lin_val_heads"),
                            MODEL_PKG.field(MODEL_NAME, "lin_key_heads"))
    if _why:
        sys.exit("FK33_B_NB_ENG=%s refused for %s: it %s" % (_nb, MODEL_NAME, _why))
    _i = ARGS.index("B_CONST_HBM=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "B_RECUR_LANES=16",
                           "--generic", "B_NWIDE=true",
                           "--generic", "B_CLK_SPLIT=true",
                           "--generic", "B_NB_ENG=%s" % _nb]
else:
    ARGS += ["--omit", "b_aclk", "--omit", "b_bclk"]

# THE SwiGLU LEVER (spec docs/superpowers/specs/2026-12-01-jc-swiglu-wide-design.md, section
# 2 item 1): FK33_SWG_LEVERS=1 binds SWG_WIDE => true and SWG_LANES => 8 on the card top, so
# OP_VEC_SWG's load and write-back move onto the region file's group ports and swiglu_mem runs
# eight lanes.  Values are bit-identical (sim/tb_llama_top_swgw_wdrain.vhd, the spike's
# landmarks); only the cycles move (step 87,077 -> 8,740 DERIVED at N = 17,408).  Only the
# Jungle Cat card sets it (gen_jc_card.py JC_SWG_LEVERS=1, which needs JC_B_LEVERS=1), so it
# needs FK33_B_LEVERS=1 here too; gen_pcieep.py refuses it on the plain FK33 path.
#
# STAMPED ONLY WHEN SET, unlike every input above.  An unset row would add a GENSTAMP line
# to every card generated with the lever off, and the spec requires those to stay byte-
# identical (hw/fk33/test_gen_fk33_card.py pins them).  An absent row reads as unset
# (genstamp.value(..., default=None)), which is what gen_pcieep.py's refusal and
# gen_jc_card.card_is_jc() take it to mean.
SWG_LEVERS_ENV = os.environ.get("FK33_SWG_LEVERS") or None
if SWG_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_SWG_LEVERS must be unset or 1, got %r" % SWG_LEVERS_ENV)
if SWG_LEVERS_ENV == "1" and B_LEVERS_ENV != "1":
    sys.exit("FK33_SWG_LEVERS=1 needs FK33_B_LEVERS=1: the SwiGLU lever is built on the "
             "Jungle Cat levers card only (JC_SWG_LEVERS=1 needs JC_B_LEVERS=1)")
if SWG_LEVERS_ENV == "1":
    _i = ARGS.index("SWG_REAL=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "SWG_WIDE=true",
                           "--generic", "SWG_LANES=8"]

# THE NORM LEVER (spec docs/superpowers/specs/2026-12-02-jc-norm-wide-design.md, section 2
# item 7): FK33_NORM_LEVERS=1 binds NORM_WIDE => true and NORM_LANES => 8 on the card top, so
# OP_VEC_NORM's load, write-back and HBM gain drain move onto LANES-wide faces and
# rmsnorm_bf_mem runs eight lanes.  Values are bit-identical (sim/tb_llama_top_normwide.vhd,
# sim/tb_llama_top_normw_jc.vhd); only the cycles move (14,188 -> ~3,309 DERIVED at N = 5120).
# Built on the Jungle Cat levers card only, on top of the SwiGLU lever (JC_NORM_LEVERS=1
# needs JC_SWG_LEVERS=1), so it needs FK33_SWG_LEVERS=1 here; gen_pcieep.py refuses it on
# the plain FK33 path.  STAMPED ONLY WHEN SET, for FK33_SWG_LEVERS's reason.
NORM_LEVERS_ENV = os.environ.get("FK33_NORM_LEVERS") or None
if NORM_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_NORM_LEVERS must be unset or 1, got %r" % NORM_LEVERS_ENV)
if NORM_LEVERS_ENV == "1" and SWG_LEVERS_ENV != "1":
    sys.exit("FK33_NORM_LEVERS=1 needs FK33_SWG_LEVERS=1: the norm lever is built on the "
             "Jungle Cat levers card only, on top of the SwiGLU lever (JC_NORM_LEVERS=1 "
             "needs JC_SWG_LEVERS=1)")
if NORM_LEVERS_ENV == "1":
    _i = ARGS.index("NORM_HBM=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "NORM_WIDE=true",
                           "--generic", "NORM_LANES=8"]

# THE NORM FUSE LEVER (2026-12-09, docs/2026-12-09_norm-fuse.md; lever 2 of
# docs/2026-12-08_tp3-overhead-attribution.md section 3): FK33_NFUSE_LEVERS=1 binds NORM_FUSE =>
# true on the card top, so rmsnorm_bf_mem (FUSE_SSQ) sums x^2 as the norm adapter loads x and
# skips its own pass 1 (NB + 2 = 642 cycles per norm op at N = 5120, NORM_LANES 8, MEASURED by
# sim/tb_rmsnorm_bf_mem_vec_fuse_l8.vhd).  Values are bit-identical (sim/tb_llama_top_nfuse_on.vhd
# and _nfuse_pair_on.vhd against the levers-off reference).  Built on the norm lever (the
# benches ran at NORM_WIDE / NORM_LANES 8), so it needs FK33_NORM_LEVERS=1; the Jungle Cat card
# only (gen_jc_card.py JC_NFUSE_LEVERS).  Bound after NORM_LANES=8.  STAMPED ONLY WHEN SET, for
# FK33_SWG_LEVERS's reason.
NFUSE_LEVERS_ENV = os.environ.get("FK33_NFUSE_LEVERS") or None
if NFUSE_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_NFUSE_LEVERS must be unset or 1, got %r" % NFUSE_LEVERS_ENV)
if NFUSE_LEVERS_ENV == "1" and NORM_LEVERS_ENV != "1":
    sys.exit("FK33_NFUSE_LEVERS=1 needs FK33_NORM_LEVERS=1: the norm fuse lever is built on "
             "the norm lever (JC_NFUSE_LEVERS needs JC_NORM_LEVERS=1)")
if NFUSE_LEVERS_ENV == "1":
    _i = ARGS.index("NORM_LANES=8")
    ARGS[_i + 1:_i + 1] = ["--generic", "NORM_FUSE=true"]

# x DIRECT (2026-12-09, docs/2026-12-09_xdirect.md; lever 1 of docs/2026-12-09_job-fixed-cost.md):
# FK33_XDIRECT_LEVERS=1 binds A_X_TAP => true on the card top, so rtl/a_io.vhd writes A's x memory
# as a FLG_X_TAP step (norm, SwiGLU) writes its region and the consumer's FLG_X_KEEP skips the
# copy.  Values are bit-identical (sim/tb_a_io_xtap.vhd on the card's a_io; the llama_top rows
# tb_llama_top_xd_* against the levers-off references).  Built on the A levers (A_X_KEEP's record
# and A_X_WIDE's group x port), so it needs FK33_A_LEVERS=1; the Jungle Cat card only
# (gen_jc_card.py JC_XDIRECT_LEVERS).  Bound after A_X_WIDE=true.  STAMPED ONLY WHEN SET.
XDIRECT_LEVERS_ENV = os.environ.get("FK33_XDIRECT_LEVERS") or None
if XDIRECT_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_XDIRECT_LEVERS must be unset or 1, got %r" % XDIRECT_LEVERS_ENV)
if XDIRECT_LEVERS_ENV == "1" and A_LEVERS_ENV != "1":
    sys.exit("FK33_XDIRECT_LEVERS=1 needs FK33_A_LEVERS=1: x direct is built on A_X_KEEP and "
             "A_X_WIDE (JC_XDIRECT_LEVERS needs JC_A_LEVERS=1)")
if XDIRECT_LEVERS_ENV == "1":
    _i = ARGS.index("A_X_WIDE=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "A_X_TAP=true"]

# LEVER 2, THE A FRONT-END PREFETCH (2026-12-10, docs/2026-12-10_a-prefetch.md; lever 2 of
# docs/2026-12-09_job-fixed-cost.md): FK33_APREF_LEVERS=1 binds A_PREFETCH => true on the card top,
# so rtl/a_desc_adapter.vhd (PTR_SKIP) starts a job whose descriptor follows the last one's with
# the GO write alone.  It REQUIRES the engine cell's DESC_PREFETCH, which the Jungle Cat block
# design sets under the same lever (gen_jc_card.py JC_APREF_LEVERS); the FK33 block design has no
# such knob, so the lever is the Jungle Cat card's only.  Values are bit-identical (sim:capath,
# lever on and off, against ref/matvec_int4.c).  Built and verified on the A levers, so it needs
# FK33_A_LEVERS=1.  Bound after A_X_WIDE=true (after A_X_TAP=true when that is bound).  STAMPED
# ONLY WHEN SET.
APREF_LEVERS_ENV = os.environ.get("FK33_APREF_LEVERS") or None
if APREF_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_APREF_LEVERS must be unset or 1, got %r" % APREF_LEVERS_ENV)
if APREF_LEVERS_ENV == "1" and A_LEVERS_ENV != "1":
    sys.exit("FK33_APREF_LEVERS=1 needs FK33_A_LEVERS=1: the A prefetch was verified on the A "
             "levers (JC_APREF_LEVERS needs JC_A_LEVERS=1)")
if APREF_LEVERS_ENV == "1":
    _i = ARGS.index("A_X_TAP=true" if XDIRECT_LEVERS_ENV == "1" else "A_X_WIDE=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "A_PREFETCH=true"]

# THE N1 LEVERS (plan docs/superpowers/plans/2026-12-02-jc-n1-levers.md; spec
# docs/superpowers/specs/2026-12-02-jc-next-fabric-lever-design.md sections 3.2 and 3.3):
# FK33_BW_LEVERS=1 binds B_GRP_WIDE => true (unit B's adapter on the region file's group ports,
# rtl/gdn_bsplit.vhd GRP_WIDE) and FK33_CW_LEVERS=1 binds C_GRP_WIDE => true (unit C's).  Values
# are bit-identical (sim/tb_llama_top_bwide.vhd, _cwide, _n1_jc pinned to their parents'
# landmarks); only the cycles move.  One knob per lever (n1 ledger, Fable Q5), each built on top
# of the norm lever (the shared wgmux/rgmux arms), so each needs FK33_NORM_LEVERS=1; the
# Jungle Cat card only (gen_jc_card.py JC_BW_LEVERS / JC_CW_LEVERS); gen_pcieep.py refuses both
# on the plain FK33 path.  STAMPED ONLY WHEN SET, for FK33_SWG_LEVERS's reason.
BW_LEVERS_ENV = os.environ.get("FK33_BW_LEVERS") or None
CW_LEVERS_ENV = os.environ.get("FK33_CW_LEVERS") or None
for _n, _v in (("FK33_BW_LEVERS", BW_LEVERS_ENV), ("FK33_CW_LEVERS", CW_LEVERS_ENV)):
    if _v not in (None, "1"):
        sys.exit("%s must be unset or 1, got %r" % (_n, _v))
    if _v == "1" and NORM_LEVERS_ENV != "1":
        sys.exit("%s=1 needs FK33_NORM_LEVERS=1: the N1 levers are built on the Jungle Cat "
                 "levers card only, on top of the norm lever (JC_BW_LEVERS / JC_CW_LEVERS need "
                 "JC_NORM_LEVERS=1)" % _n)
if BW_LEVERS_ENV == "1":
    _i = ARGS.index("B_CONST_HBM=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "B_GRP_WIDE=true"]
if CW_LEVERS_ENV == "1":
    _i = ARGS.index("C_REAL=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "C_GRP_WIDE=true"]

# THE C LEVERS (2026-12-08, the Jungle Cat's JC_C_LEVERS=1; ruling: the main session after a
# Fable consult, docs/WORKLOG.md): FK33_C_LEVERS=1 binds C_SWEEP_PIPE => true, C_SCORE_EARLY =>
# false and C_SCORE_HDR_TREE => 1 on the card top (rtl/llama_top.vhd's u_attn map reads them;
# hw/jc/card/levers_off.patch turns the first two defaults false on every card), and C_DBG_WIN =>
# true, the C hang word (rtl/attn_block.vhd (entity c_hang_tap)) on the host region window.  MEASURED by
# sim/tb_csweep_rate.vhd at the TP shape, cycles per position per job: off 273.79, this set
# 149.77.  SCORE_EARLY stays off: its header hand-over is the one lever-specific wedge found
# (docs/debugging/2026-12-02_c-pos32-hang.md).  Independent of every other lever (C's own
# generics; the card top has them in every build).  Bound after C_GRP_WIDE when that is bound,
# else after C_REAL.  STAMPED ONLY WHEN SET, for FK33_SWG_LEVERS's reason.
C_LEVERS_ENV = os.environ.get("FK33_C_LEVERS") or None
if C_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_C_LEVERS must be unset or 1, got %r" % C_LEVERS_ENV)
if C_LEVERS_ENV == "1":
    _i = ARGS.index("C_GRP_WIDE=true") if "C_GRP_WIDE=true" in ARGS else ARGS.index("C_REAL=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "C_SWEEP_PIPE=true",
                           "--generic", "C_SCORE_EARLY=false",
                           "--generic", "C_SCORE_HDR_TREE=1",
                           "--generic", "C_DBG_WIN=true"]

# THE N2 LEVER (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md; addendum
# docs/superpowers/specs/2026-12-02-jc-n2-b-movers-design.md): FK33_BG_LEVERS=1 binds
# B_BG_MOVE => true (unit B's state save and the next layer's load behind the sequencer,
# rtl/gdn_bsplit.vhd BG_MOVE / rtl/gdn_job_seq.vhd BG, D's token-end drain).  Values are
# bit-identical (sim/tb_llama_top_bgmove.vhd, _n2_jc, tb_fk33_cardtop_n2 pinned to their parents'
# landmarks); only the cycles move.  Built on the N1 card, so like the N1 knobs it needs
# FK33_NORM_LEVERS=1; the Jungle Cat card only (gen_jc_card.py JC_BG_LEVERS); gen_pcieep.py
# refuses it on the plain FK33 path.  Bound after B_GRP_WIDE when that is bound, else after
# B_CONST_HBM.  STAMPED ONLY WHEN SET, for FK33_SWG_LEVERS's reason.
BG_LEVERS_ENV = os.environ.get("FK33_BG_LEVERS") or None
if BG_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_BG_LEVERS must be unset or 1, got %r" % BG_LEVERS_ENV)
if BG_LEVERS_ENV == "1" and NORM_LEVERS_ENV != "1":
    sys.exit("FK33_BG_LEVERS=1 needs FK33_NORM_LEVERS=1: the N2 lever is built on the Jungle "
             "Cat levers card only, on top of the norm lever (JC_BG_LEVERS needs "
             "JC_NORM_LEVERS=1)")
if BG_LEVERS_ENV == "1":
    _i = ARGS.index("B_GRP_WIDE=true") if "B_GRP_WIDE=true" in ARGS else ARGS.index("B_CONST_HBM=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "B_BG_MOVE=true"]

# THE TP PHASE 1 LEVER (plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md, spec
# docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md section 8 phase 1):
# FK33_TP_LEVERS=1 binds TP_RES3 => true (the RX buffer, the TX tap, VEC_RES3) and TP_EMU => true
# (units B and C at doubled ordinal ranges: one die runs both TP halves of every block).  The
# card is the TP die's HALF shape, so it needs FK33_MODEL=QWEN38_27B_TP2 (REGMAX 8704), and it
# is built on the N2 card, so it needs FK33_BG_LEVERS=1.  A TP program (gen_layer_program
# --tp-emu) is NOT bit-identical to PP: the numerics gate of the spec's section 14 judges it.
# The Jungle Cat card only (gen_jc_card.py JC_TP_LEVERS); gen_pcieep.py refuses it on the
# plain FK33 path.  Bound after B_BG_MOVE.  STAMPED ONLY WHEN SET, for FK33_SWG_LEVERS's reason.
TP_LEVERS_ENV = os.environ.get("FK33_TP_LEVERS") or None
if TP_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_TP_LEVERS must be unset or 1, got %r" % TP_LEVERS_ENV)
if TP_LEVERS_ENV == "1" and BG_LEVERS_ENV != "1":
    sys.exit("FK33_TP_LEVERS=1 needs FK33_BG_LEVERS=1: the TP phase 1 lever is built on the "
             "Jungle Cat N2 card only (JC_TP_LEVERS needs JC_BG_LEVERS=1)")
if TP_LEVERS_ENV == "1" and MODEL_NAME != "QWEN38_27B_TP2":
    sys.exit("FK33_TP_LEVERS=1 needs FK33_MODEL=QWEN38_27B_TP2 (the TP die's half shape), "
             "got %s: TP_EMU at a whole-model shape would double B's and C's ordinals at the "
             "full head count" % MODEL_NAME)
if TP_LEVERS_ENV != "1" and MODEL_NAME == "QWEN38_27B_TP2":
    sys.exit("FK33_MODEL=QWEN38_27B_TP2 without FK33_TP_LEVERS=1 would build a card that runs "
             "one TP half of every block and nothing else")
# A_N_JOBS (2026-12-05): A jobs per token on the TP card.  The TP program issues 612 A jobs on
# die A and 587 on die B (gen_layer_program --tp-emu, blocks 0:32 / 33:63; pinned against
# build_plan by hw/jc/card/test_gen_jc_card.py) against the card top's default 311, which
# a_job_counter and a_desc_adapter use ONLY as a bound (the descriptors live in HBM, 512 B each,
# at the host-written arena base; u_index is 16 bits), so the cost is a 10-bit count.
TP_A_N_JOBS = 612
# THE TP PHASE 3 LEVER (plan docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 7):
# FK33_TP_LINK=1, on top of FK33_TP_LEVERS=1 (the half shape, TP_RES3, A_N_JOBS 612), binds
# TP_LINK => true INSTEAD OF TP_EMU (each die runs B and C once per block at its own ordinal;
# llama_top refuses TP_LINK with TP_EMU).  The card link wrapper's face (llama_top's tp_* and tpl_*
# ports, internal on the levers-off card top) becomes ports of the wrapper only under this lever
# (TP_FACE_OMIT below).  The Jungle Cat card only (gen_jc_card.py JC_TP_LINK).  STAMPED ONLY WHEN
# SET, for FK33_SWG_LEVERS's reason.
TP_LINK_ENV = os.environ.get("FK33_TP_LINK") or None
if TP_LINK_ENV not in (None, "1"):
    sys.exit("FK33_TP_LINK must be unset or 1, got %r" % TP_LINK_ENV)
if TP_LINK_ENV == "1" and TP_LEVERS_ENV != "1":
    sys.exit("FK33_TP_LINK=1 needs FK33_TP_LEVERS=1: the phase 3 card is the TP die's half shape "
             "with TP_RES3 (JC_TP_LINK needs JC_TP_LEVERS=1)")
if TP_LEVERS_ENV == "1":
    _i = ARGS.index("B_BG_MOVE=true")
    ARGS[_i + 1:_i + 1] = (["--generic", "TP_RES3=true"]
                           + (["--generic", "TP_LINK=true"] if TP_LINK_ENV == "1"
                              else ["--generic", "TP_EMU=true"])
                           + ["--generic", "A_N_JOBS=%d" % TP_A_N_JOBS])

# THE TP FACE (plan 2026-12-05-jc-tp-phase3 Task 7): fk33_llama_top's TX tap (tp_tx_*), err_tp and
# the 28 TP_LINK ports (tpl_*) are PORTS of the card top (tools/gen_cardtop.py strip_tp_ports), for
# the Jungle Cat's link cell (rtl/jc_tp_top.vhd).  The wrapper exports them ONLY under
# FK33_TP_LINK=1; every other card omits each one by name (inputs to their idle defaults, outputs
# open: tools/gen_bd_wrapper.py --omit / --omit-out), so its bytes and hash pins do not move.
# Read from SRC, so a port added to the face is omitted (or exported) without an edit here; the
# count is pinned (36) so a face that grew or shrank is seen.
TP_FACE_RE = re.compile(r"^\s+((?:tp_tx_\w+)|err_tp|(?:tpl_\w+))\s*:\s*(in|out)\b", re.M)
TP_FACE_N = 36


def tp_face(src_text):
    ports = TP_FACE_RE.findall(src_text)
    if len(ports) != TP_FACE_N:
        sys.exit("ABORT: rtl/fk33_llama_top.vhd has %d TP face ports (tp_tx_*, err_tp, tpl_*), "
                 "expected %d" % (len(ports), TP_FACE_N))
    return ports


_face = tp_face(open(SRC).read())
if TP_LINK_ENV == "1":
    # the face's widths: VN_W (14 at REGMAX 8704: maximum(13, clog2(8705))) and clog2(LANES) (3)
    # are functions the wrapper generator does not evaluate
    _vn = max(13, (MODEL_REGMAX).bit_length())
    ARGS += ["--const", "VN_W=%d" % _vn, "--const", "clog2(LANES)=3"]
else:
    for _n, _d in _face:
        ARGS += ["--omit" if _d == "in" else "--omit-out", _n]

# THE STAMP.  The banner two lines into the generated file says it is
# GENERATED; it does not say WITH WHAT, and this generator's output depends on
# the environment above.  MEASURED 2026-09-20 (TRACK BUILDREPORT), on the
# sibling case `hw/fk33/build_fk33_pcieep.tcl`: regenerating an env-dependent
# file with the DEFAULT environment -- the remedy the banner invites -- changed
# its configuration by 497 deletions and destroyed the only record of what it
# had been.  So the file now carries its own inputs.  See tools/genstamp.py.
#
# Only the TRIMMABLE variables appear: they are the complete set this generator
# reads (`grep -n 'os.environ' hw/fk33/gen_fk33_card.py`), and an input that is
# not read cannot change the output.  An UNSET one is stamped rather than
# omitted, so the reader learns the knob exists.
STAMP_INPUTS = ([("env", "FK33_MODEL", MODEL_ENV)]
                + [("env", "FK33_" + _k, os.environ.get("FK33_" + _k) or None)
                   for _k in TRIMMABLE]
                + [("env", "FK33_A_LEVERS", A_LEVERS_ENV),
                   ("env", "FK33_B_LEVERS", B_LEVERS_ENV),
                   ("env", "FK33_B_NB_ENG", B_NB_ENG_ENV)])
if SWG_LEVERS_ENV == "1":                     # stamped only when set: see the lever above
    STAMP_INPUTS.append(("env", "FK33_SWG_LEVERS", SWG_LEVERS_ENV))
if NORM_LEVERS_ENV == "1":                    # stamped only when set: see the lever above
    STAMP_INPUTS.append(("env", "FK33_NORM_LEVERS", NORM_LEVERS_ENV))
if NFUSE_LEVERS_ENV == "1":                   # stamped only when set: see the norm fuse lever
    STAMP_INPUTS.append(("env", "FK33_NFUSE_LEVERS", NFUSE_LEVERS_ENV))
if XDIRECT_LEVERS_ENV == "1":                 # stamped only when set: see the x direct lever
    STAMP_INPUTS.append(("env", "FK33_XDIRECT_LEVERS", XDIRECT_LEVERS_ENV))
if APREF_LEVERS_ENV == "1":                   # stamped only when set: see the A prefetch lever
    STAMP_INPUTS.append(("env", "FK33_APREF_LEVERS", APREF_LEVERS_ENV))
if BW_LEVERS_ENV == "1":                      # stamped only when set: see the N1 levers
    STAMP_INPUTS.append(("env", "FK33_BW_LEVERS", BW_LEVERS_ENV))
if CW_LEVERS_ENV == "1":
    STAMP_INPUTS.append(("env", "FK33_CW_LEVERS", CW_LEVERS_ENV))
if C_LEVERS_ENV == "1":                       # stamped only when set: see the C levers
    STAMP_INPUTS.append(("env", "FK33_C_LEVERS", C_LEVERS_ENV))
if BG_LEVERS_ENV == "1":                      # stamped only when set: see the N2 lever
    STAMP_INPUTS.append(("env", "FK33_BG_LEVERS", BG_LEVERS_ENV))
if TP_LEVERS_ENV == "1":                      # stamped only when set: see the TP lever
    STAMP_INPUTS.append(("env", "FK33_TP_LEVERS", TP_LEVERS_ENV))
if TP_LINK_ENV == "1":                        # stamped only when set: see the TP phase 3 lever
    STAMP_INPUTS.append(("env", "FK33_TP_LINK", TP_LINK_ENV))


def stamp_cmd(inputs):
    """The reproduce line, DERIVED FROM `inputs` and from nothing else.

    MEASURED while writing this, and it is the trap this whole track is about
    in miniature.  The first version built ONE command for both outputs, from
    the process environment.  `fk33_bc_grant.vhd` does not depend on FK33_*
    and is stamped `inputs: NONE` -- yet under FK33_C_KV_BLOCK=16 it grew by
    exactly 19 bytes, the width of the `FK33_C_KV_BLOCK=16 ` prefix, because
    the stamp itself had smuggled the environment into a file that is supposed
    to be independent of it.  A stamp that claims no dependence while varying
    with the environment is worse than no stamp: it is a false negative in the
    one place someone would look.  Deriving the command from the same list the
    rows are printed from makes the claim and the evidence the same object.
    """
    return (["%s=%s" % (n, v) for (_, n, v) in sorted(inputs) if v]
            + ["python3", "hw/fk33/gen_fk33_card.py"])

if _trims:
    sys.stderr.write(
        "\n*** FK33 CARD TRIM ACTIVE: %s ***\n"
        "*** NOT the default geometry.  Since 2026-09-20 tools/check_kv_map.py\n"
        "*** READS hw/fk33/rtl/fk33_card.vhd and will REFUSE on this, which is\n"
        "*** the correct verdict: the built geometry no longer matches\n"
        "*** sim/realshape_gate.sh's KVR block.  Move KVR to match, or drop\n"
        "*** the trim.  Verify what was built with:\n"
        "***   grep -E 'C_KV_BLOCK|A_ROWS_IF' hw/fk33/rtl/fk33_card.vhd\n\n"
        % ", ".join(_trims))


def render(dest, args=None):
    cmd = [sys.executable, os.path.join(REPO, "tools", "gen_bd_wrapper.py"),
           "--out", dest] + (ARGS if args is None else args)
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        return None
    return open(dest).read()


# THE ONE THING IN THE OUTPUT THAT LEGITIMATELY DEPENDS ON WHERE THE TREE
# LIVES, AND WHY `--check` MUST COMPARE MODULO IT.
#
# `NORM_W_IMAGE` and `C_QKN_IMAGE` are opened by VHDL `file_open` at
# elaboration, from wherever Vivado's cwd happens to be -- see the NORM_W_HEX
# comment above.  An absolute path is therefore GENUINELY REQUIRED in the
# generated entity, and this generator already computes it correctly, from its
# own location rather than from a literal.  It is the one case in this tree
# where an absolute path must survive into a generated file.
#
# The consequence, MEASURED 2026-09-20 (TRACK GATEDAY): in a git worktree the
# regenerated text differed from the committed text in exactly those two lines
# and `--check` reported STALE, so gate row sim:fk33card was red for a reason
# that had nothing to do with the card.  Comparing the raw bytes asks "was this
# file generated in THIS directory", which is not the question the row exists
# to answer.
#
# So the comparison canonicalises the repo prefix of the image paths and
# nothing else.  What that KEEPS teeth on: the generic being present at all,
# the file name, the directory under the repo, the quoting, and every other
# byte of the entity.  What it GIVES UP, stated plainly: a committed file whose
# images sit under a DIFFERENT repo at the same relative path now compares
# equal.  That is a real loss of resolution and it is why the prefix is
# reported on the OK line rather than silently dropped -- after the
# llama.vhdl -> llm.vhdl rename the printed prefix is how you see that the
# committed file still names the old directory and wants regenerating.
HEXPATH_RE = re.compile(r'"(/[^"]*?)(/hw/fk33/gen/[^"]*\.hex)"')


def _canon_hexpaths(text):
    """Return (canonicalised text, sorted list of distinct repo prefixes)."""
    seen = set()

    def sub(m):
        seen.add(m.group(1))
        return '"@REPO@%s"' % m.group(2)

    return HEXPATH_RE.sub(sub, text), sorted(seen)


def one(out, args, label, source, inputs):
    check = "--check" in sys.argv
    tmp = out + (".check" if check else "")
    text = render(tmp, args)
    if text is None:
        print("FK33_CARD_CHECK: GENERATOR FAILED for %s" % label)
        return 1
    # STAMPED HERE, NOT IN gen_bd_wrapper.py, because the inputs are THIS
    # generator's.  gen_bd_wrapper is a library with several callers and knows
    # nothing about FK33_*; a stamp written there would either be empty or be
    # a claim it cannot support.
    #
    # `inputs` is per-output and NOT the same list for both files: only
    # fk33_card.vhd carries the trimmable generics, so stamping fk33_bc_grant
    # with them would assert a dependence that does not exist.  It gets the
    # empty stamp, which says so positively.
    #
    # DETERMINISM: the block is built from `inputs` alone, never from sys.argv
    # and never from the process environment directly, so a `--check` run and
    # a write run produce identical bytes.  That is what keeps gate row
    # sim:fk33card able to compare them.
    text = genstamp.insert_after(
        text, "DO NOT HAND-EDIT",
        genstamp.stamp(stamp_cmd(inputs), inputs, comment="--"))
    if not check:
        open(tmp, "w").write(text)
    if check:
        try:
            cur = open(out).read()
        except IOError:
            os.remove(tmp)
            print("FK33_CARD_CHECK: MISSING %s -- run "
                  "hw/fk33/gen_fk33_card.py" % out)
            return 1
        os.remove(tmp)
        cur_c, cur_pfx = _canon_hexpaths(cur)
        new_c, _ = _canon_hexpaths(text)
        if cur_c != new_c:
            print("FK33_CARD_CHECK: STALE %s -- %s or the configuration "
                  "changed and this file was not regenerated. Run "
                  "hw/fk33/gen_fk33_card.py." % (out, source))
            return 1
        # The prefix is REPORTED, not checked.  A prefix that is not this
        # checkout is legal (a worktree comparing a committed file) but it is
        # also exactly what a post-rename stale file looks like, so it must be
        # visible rather than absorbed.
        pfx = ", ".join(cur_pfx) if cur_pfx else "none"
        print("FK33_CARD_CHECK: OK %s (%d bytes, image repo prefix: %s)"
              % (os.path.basename(out), len(text), pfx))
        return 0
    print("wrote %s (%d bytes)" % (out, len(text)))
    return 0


def main():
    rc = one(OUT, ARGS, "fk33_card", "rtl/fk33_llama_top.vhd", STAMP_INPUTS)
    rc |= one(GRANT_OUT, GRANT_ARGS, "fk33_bc_grant", "rtl/bc_port_grant.vhd",
              [])
    return rc


if __name__ == "__main__":
    sys.exit(main())
