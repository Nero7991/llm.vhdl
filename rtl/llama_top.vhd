-- rtl/llama_top.vhd
-- THE INTEGRATION TOP LEVEL.  One token, N transformer blocks, one residual
-- stream, one sequencer, four unit adapters and a region file.
--
-- =====================================================================
-- WHY THIS FILE EXISTS
-- =====================================================================
-- Four subsystems were built and verified in isolation and NONE OF THEM HAD
-- EVER BEEN CONNECTED TO ANY OTHER:
--
--   A  INT4 matvec        matvec_int4 / matvec_core / weight_streamer.
--                         Verified end to end by sim/run_matvec.sh.
--   B  Gated DeltaNet     rtl/gdn_block.vhd, a real seven-unit top level,
--                         bit-identical under five independent producer skews.
--   C  gated attention    steps 3..8 verified contiguous.  THE LANE ARRAY
--                         `attn_lane_skel` IS A PRICING SKELETON AND COMPUTES
--                         NOTHING.  C cannot produce an attention output.
--   D  sequencer          seq_desc_fetch / seq_region_lock / seq_opdec /
--                         seq_vec_issue / seq_vec_res, all real.
--                         `seq_top_skel` is NOT real -- it instantiates
--                         nothing and has never been simulated.
--
-- Every integration defect this project has found came from a seam.  The D
-- owner demonstrated that two units each verified against a stub of the other
-- hid four defects between them.  This file is where the remaining seams
-- become reachable.
--
-- =====================================================================
-- WHAT IS REAL HERE AND WHAT IS NOT.  READ THIS BEFORE BELIEVING A NUMBER.
-- =====================================================================
-- REAL RTL, instantiated, not modelled (the DEFAULT configuration):
--   seq_desc_fetch   the descriptor walker
--   seq_opdec        opcode decode, region masks, exponent capture
--   seq_region_lock  the region locks and the per-region exponent store
--   seq_vec_issue    the D-ctrl to D-vec adapter
--   seq_vec_res      the residual add.  THE SPINE OF THE BLOCK LOOP.
--   matvec_int4      subsystem A, streaming weights over five AXI4 masters
--   gdn_block        subsystem B, seven units, with its six memories
--
-- REAL UNIT, SYNTHETIC INPUT.  Worth separating from both lists, because it
-- is the easiest thing here to overstate:
--   A's WEIGHTS       the descriptor base array past the 64-byte header is
--                     not fetched (seq_desc_fetch.vhd:113-115), so the
--                     adapter computes a per-step address block and whatever
--                     the memory returns there is what A multiplies.
--   B's conv taps,    deterministic functions of index by DEFAULT.  With
--   conv weights,     B_SRC_REAL the newest conv tap comes from R_QKV,
--   scalars, w_mant   alpha from R_ALPHA and beta from R_BETA; the conv
--                     weights, ssm_dt_bias, ssm_a and the ssm_norm weight
--                     stay fixed-scale because they are learned WEIGHTS.
--                     `z`, the output gate, always comes from R_Z.
--                     B_SRC_REAL defaults FALSE and the reason is measured,
--                     not conservatism: with it TRUE the degenerate-residual
--                     count RISES, 0/3/10/23 -> 3/5/11/24 at 4/8/16/32
--                     blocks, because A's synthetic weights make R_ALPHA's
--                     VALUES physically impossible and gdn_scalar's gate
--                     saturates shut.  Sourcing the taps ALONE is neutral.
--                     CORRECTED 2026-09-05: that rise is a property of the
--                     STIMULUS, not of this generic.  MEASURED with the same
--                     bench at token 0, changing ONLY the weight image:
--                     B_SRC_REAL=true FAILS on synthetic weights and PASSES
--                     on real ones at 4, 8 AND 16 blocks.  The cause is the
--                     one this file already states at :328-341 -- the
--                     synthetic image's rms row norm is 2**4.87 against the
--                     real weights' 2**-0.03, five octaves per matvec -- and
--                     B_SRC_REAL is merely the first thing to notice it,
--                     because it sources alpha from R_ALPHA.  The default
--                     stays FALSE, but for the OTHER reason ALONE: the conv
--                     tap history at :4645.  See
--                     docs/debugging/2026-09-05_b-src-real-is-a-stimulus-artefact.md
--                     See PART 3 of
--                     docs/debugging/2026-08-28_llama-top-first-seams.md.
--
-- BEHAVIOURAL MODELS, selected by generic, every one of them marked in its
-- own comment block and every one of them reporting what it is at time zero:
--   the region file          a flat array.  Really 14 BRAM/URAM regions.
--   unit A when A_BEHAV      a plain integer matvec with synthetic weights.
--   unit B when B_BEHAV      a first-order recurrence, NOT Gated DeltaNet.
--   unit C when not C_REAL   *** ATTENTION IS A STUB.  SEE THE BANNER. ***
--                            With C_REAL the real `attn_block` runs (`gcr`).
--                            This line read "unit C always" until 2026-09-19,
--                            long after C_REAL existed and the card built
--                            with it; the block-3 probe on silicon showed C
--                            right while this banner said it was a stub.
--   unit E always            unreachable at NCARDS=1; errors if ever started.
--   the norm when not        `out(i) = in(i) - mean(in)`, NOT rmsnorm.  With
--     NORM_REAL              NORM_REAL the real `rmsnorm_bf_mem` runs instead
--                            (`gvr`) -- see that generic, and read the
--                            MEASURED result there before assuming it is an
--                            improvement.
--   swiglu when not          `out(i) = (a(i)*b(i)) / 2**MANT_W`, no gate.
--     SWG_REAL               With SWG_REAL the real `swiglu_mem` runs
--                            instead (`gsr`): Q12 silu(g)*u, packed.
--
-- THE LIST OF STAND-INS IS THIS BANNER, AND A BANNER IS NOT MAINTAINED BY
-- ANYTHING.  The bisection of 2026-09-19 found it wrong about C in one
-- direction; grep this file for "behavioural", "stand-in" and "model" before
-- trusting it in the other.
--
-- `A_BEHAV` and `B_BEHAV` exist so that a failure can be BISECTED to a side of
-- a seam.  They are not an alternative implementation and nothing about them
-- is a claim.  With both false the top level instantiates the real A and the
-- real B.
--
-- =====================================================================
-- THE THREE SEAM RULES THIS FILE OBEYS, AND WHY EACH IS HERE
-- =====================================================================
-- (1) EVERY DESCRIPTOR FIELD A UNIT NEEDS IS LATCHED ONCE, AT `job_issue`,
--     AND READ FROM THE LATCH THEREAFTER.
--
--     `u_start` and `job_issue` ARE NOT THE SAME INSTANT.  seq_desc_fetch
--     drives `u_start` combinationally from `state = S_ISSUE`
--     (seq_desc_fetch.vhd:962) but sets `issue_r`, `live_bank` and `jvalid_r`
--     in the REGISTERED body of S_ISSUE (:788-794).  So `u_start` is high one
--     cycle BEFORE `job_issue`, and during that cycle the `job_*` outputs are
--     still decoding the PREVIOUS live bank.  An adapter that latches its
--     descriptor on `u_start` latches the previous job's shape.  That is
--     defect class (a) -- an input read at the wrong instant of a long
--     operation -- and it is the first thing a new adapter gets wrong.
--
--     It matters most for subsystem A, which reads `n_rows`, `n_cols`,
--     `w_exp`, `x_exp` and `out_mode` LIVE for the whole of a multi-thousand
--     cycle job (matvec_core.vhd:639, :771, :912, :932-934).  Only
--     `out_shift` is latched inside A.  So the register that holds A's
--     descriptor has to live HERE, in the adapter, or A silently computes
--     with a mixture of two jobs' shapes.
--
-- (2) EVERY COMPLETION IS CONVERTED TO A LEVEL HELD UNTIL `u_ack`.
--
--     seq_desc_fetch:235 states the contract: "u_done MUST be a level held
--     until u_ack".  Neither real unit meets it.  `matvec_core`'s `done` is a
--     one-cycle pulse with no ack (matvec_core.vhd:918-920).  `gdn_block`'s
--     `done` is a one-cycle pulse with no ack, and its own testbench polls
--     `busy` instead (tb_gdn_block.vhd:618-621).  That is defect class (b).
--     D happens to survive it, because its sticky `done_seen` capture is the
--     sole sampler, but surviving it is not the same as meeting it: D also
--     refuses to issue while `u_done` is still high (:787), so a unit whose
--     `done` is a pulse and whose `ready` is synthesised wrong deadlocks.
--     Both adapters therefore hold `done` themselves and clear it on `u_ack`.
--
-- (3) EVERY UN-STALLABLE PRODUCER IS TREATED AS A CORRECTNESS OBLIGATION.
--
--     `y_we` in A, and `y_valid` in B, have no ready.  A stall there LOSES a
--     beat, it does not delay it.  Both sinks in this file accept
--     unconditionally, every cycle, and `err_lost` is raised if a beat ever
--     arrives when the sink is not armed.  A region write that the lock drops
--     (`wr_gate` low) is likewise counted and reported, not ignored.
--
-- =====================================================================
-- WHAT THE TOP LEVEL DOES NOT DO.  STATED SO NOBODY HAS TO FIND OUT.
-- =====================================================================
--   * There is no attention.  See the C banner.  A schedule with
--     `attn_interval` > blocks has no attention step and is the only
--     configuration whose OUTPUT means anything at all.
--   * The weight base array past the 64-byte descriptor header is not
--     fetched.  seq_desc_fetch range-checks `nsub_w`/`nsub_s` against
--     NSUB_MAX and says in its own header that "fetching it is remaining
--     work" (:113-115).  So A's weights do not come from the descriptor.
--   * There is no sampler and no lm_head output.  The final A job is issued
--     with dst = R_NONE and its result is discarded.
--     CORRECTED 2026-08-29: true only with SMP_EN false, which is still the
--     DEFAULT.  With SMP_EN the A adapter routes a FLG_TO_SMP job's RAW s32
--     rows into `rtl/sampler_stream.vhd` and publishes them on the `smp_*`
--     ports.  See that generic.  What is STILL true either way: there is no
--     writeback of the logits to memory, so the only egress is the streaming
--     argmax and the `smp_*` observation ports -- the costed comparison
--     between a y-to-HBM writeback and on-card top-k is section 7 of
--     docs/debugging/2026-08-29_logits-egress.md and is a decision nobody has
--     taken.
--   * There is no KV cache, no position, no RoPE at this level.
--   * NCARDS > 1 is not wired.  OP_E_COLL reaches a unit adapter that raises
--     an error, deliberately, rather than silently completing.
--   * The release mask is an INPUT PORT.  seq_opdec finding (3) says it is a
--     whole-table liveness property with no descriptor field, so the host
--     computes it.  `sim/llama_sched_pkg.build_plan` is that computation.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
-- textio is here for ONE thing: NORM_W_IMAGE, the real RMSNorm gain image.
-- It is read at elaboration and only when that generic is non-empty; nothing
-- in the default path touches a file.  This file is in no BUILD flow
-- (`grep -rn llama_top hw/` is empty), so the elaboration-time read costs
-- nothing there either.
--
-- CORRECTED 2026-08-29 (TRACK REALFIX): "not in any synthesis flow" was too
-- strong and it matters for the elaboration checks below.  `hw/` is indeed
-- empty of this file, but `sim/ooc_compose_bcd.tcl` has
-- `set GEN(llama_top) {}` and synthesises this entity OUT OF CONTEXT at its
-- own defaults for area.  So Vivado DOES read this file, which is exactly
-- why the guards here are out-of-range `natural` constants and not
-- `assert ... severity failure`: MEASURED 2026-08-29 on Vivado 2023.2, an
-- out-of-range constant is `ERROR: [Synth 8-11323] assigned value '-48' out
-- of range` and stops the run, while a failing severity-failure assert is
-- ignored in synthesis.
use std.textio.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;
use work.util_pkg.clog2;
use work.gdn_eng_pkg.all;

entity llama_top is
  generic(
    -- The model shape.  Defaults to the real build target.  A simulation
    -- passes `mk_shape_scaled(blocks, attn_interval)`.
    SHAPE   : shape_t := mk_shape(MODEL, NCARDS);

    -- Datapath widths.  These are the D-vec widths and they are the same ones
    -- sim/tb_seq_vec_seam.vhd closes seq_vec_res at.
    LANES   : positive := 8;
    MANT_W  : positive := 16;
    ACC_W   : positive := 32;
    EXP_W   : positive := 16;
    -- D-VEC ELEMENT-COUNT WIDTH.  `seq_vec_issue` refuses a job with
    -- `job_n_rows >= 2**VN_W` (rtl/seq_vec_issue.vhd:376, EC_NROWS), and the
    -- widest D-vec job a schedule issues is `region_max(SHAPE)` elements --
    -- at 9B that is `ffn` = 12288, so the old fixed 13 refused EVERY FFN of
    -- EVERY block at run time and nothing rejected the combination at
    -- elaboration.  `maximum(13, ...)` and not the bare `clog2`, so that a
    -- scaled shape keeps exactly the 13 it has always had rather than
    -- silently narrowing to 8: this change must move no existing number.
    -- 9B needs 14; 27B's ffn 17408 will make it 15 on its own.
    VN_W    : positive := maximum(13, clog2(region_max(SHAPE) + 1));
    ADDR_W  : positive := 16;   -- the lock's element-address width
    SEGS    : positive := 3;
    EPOCH_W : positive := 4;
    STEP_W  : positive := 11;

    -- Elements per region.  Every region is allocated the widest region's
    -- size, which is what a flat model costs and what a real build would not
    -- pay.  Stated because it is a model artefact, not a design choice.
    --
    -- IT DEFAULTS FROM THE SHAPE, and it did not before.  The old default was
    -- a bare 4096 while `region_max(mk_shape(MODEL,1))` -- the default SHAPE
    -- -- is 12288.  Nothing asserted it, so the real shape elaborated clean
    -- and then produced a bound-check error on the first FFN write in
    -- simulation.  Both benches that instantiate this file already compute
    -- `region_max(SHAPE)` themselves (sim/tb_llama_top.vhd:606,
    -- sim/tb_llama_top_smp.vhd:112), so this makes the default agree with
    -- every caller rather than inventing a new value.  `CHK_REGMAX` below
    -- bites if it is overridden too small.
    REGMAX  : positive := region_max(SHAPE);

    WDOG_LIMIT : positive := 200000;
    -- (jccard_tp3h, 2026-12-07) the walker's bound while the live job waits on the PEER die (a TP
    -- exchange: VEC_RES3 gated on its RX slot, an A TX job held for the wrapper's staging slot;
    -- `tp_wait`).  2**30 cycles = 8.59 s at 125 MHz: 265x the longest measured start skew (32.43 ms,
    -- the run that hit WDOG_LIMIT 4,000,000) and 86x the link's own T_FATAL (100 ms), which detects a
    -- dead peer first.  Spec 2026-12-07-jc-tp3h-link-diagnostics.md section 5.
    WDOG_TP    : positive := 2**30;
    STRICT     : boolean  := true;

    -- Bisection switches.  See the header.  Both false = the real units.
    -- Both default FALSE: the real `matvec_int4` and the real `gdn_block` are
    -- instantiated, and the default configuration of a top level should be
    -- the real one.  Set either true to bisect a failure to a side of a seam.
    A_BEHAV : boolean := false;
    B_BEHAV : boolean := false;

    -- WHERE SUBSYSTEM B'S ACTIVATION INPUTS COME FROM.  Not a bisection
    -- switch and not a behavioural model: with it TRUE the real `gdn_block`
    -- reads the SAME data either way, only the source changes.
    --
    --   false  the conv taps, alpha and beta are deterministic functions of
    --          their index at a FIXED exponent, as in `tb_gdn_block`.
    --   true   the newest conv tap comes from region R_QKV, alpha from
    --          R_ALPHA and beta from R_BETA, each carrying THAT REGION'S
    --          captured exponent, so B's inputs sit on the token's own scale.
    --
    -- Only the ACTIVATIONS move.  The conv weights, the two learned per-head
    -- scalars (ssm_dt_bias, ssm_a) and the ssm_norm weight stay at a fixed
    -- exponent, because that is what a learned weight IS: a constant whose
    -- scale does not move with the token.  Sourcing a weight from an
    -- activation region would answer a different question.
    --
    -- THE TAP HISTORY IS THE PART THIS SWITCH CANNOT DELIVER, and it is a
    -- REFUSAL rather than a stand-in.  `gdn_exp_capture` masks every tap
    -- older than the number of captures, and this file now resets those
    -- counters once per SEQUENCE, so at token 0 only tap KCONV-1 is valid --
    -- which is what the first token of a sequence actually is -- and at
    -- token n < KCONV the newest n+1 taps are valid.  With B_SRC_REAL false
    -- every tap carries an `m12` stand-in and there is nothing to hold.  With
    -- it TRUE only tap KCONV-1 comes from R_QKV and the rest are ZERO, so
    -- from token 1 the conv would sum a zero at a real captured exponent.
    -- `gb_real`'s S_GO asserts against that combination rather than letting
    -- it produce a plausible wrong number; holding a real history is a new
    -- (KCONV-1) x qkv_dim buffer this file does not have.
    B_SRC_REAL : boolean := false;

    -- A PROBE, NOT A FIX, AND NOT AN ARCHITECTURAL CHANGE.  It exists to
    -- measure ONE question: is the block-to-block exponent drift caused by
    -- the norm never restoring the activation scale?
    --
    -- The norm model is `out(i) = in(i) - mean` and it publishes
    -- `y_exp = x_exp`, i.e. it passes the input scale straight through.  A
    -- REAL rmsnorm does not: `out = (x / rms(x)) * w` is scale-free in x, so
    -- its output exponent is fixed by the WEIGHT scale and carries no memory
    -- of the input's.  With NORM_ANCHOR true the model reproduces that ONE
    -- property -- mantissas renormalised to full scale, exponent published as
    -- the constant NORM_EXP -- and nothing else about rmsnorm.
    --
    -- Default FALSE.  The measured numbers are in
    -- docs/debugging/2026-08-28_llama-top-first-seams.md, PART 3.
    NORM_ANCHOR : boolean := false;
    NORM_EXP    : integer := 12;

    -- THE REAL UNIT, NOT A PROBE.  With NORM_REAL true the D-vec norm op is
    -- computed by `rtl/rmsnorm_rs.vhd` -- the same instance subsystem C's
    -- budget already carries -- behind an adapter that translates
    -- seq_vec_issue's by-value protocol to its flat-vector one.  With it
    -- false the behavioural mean-removal model above runs and the default
    -- path is bit-identical to what it was before this generic existed.
    --
    -- `rmsnorm_rs` takes the WHOLE vector on one port, so N is fixed at
    -- elaboration.  Every OP_VEC_NORM in the schedule is `n_rows =>
    -- s.hidden` (llama_sched_pkg.vhd:185, :202, :216, :242), so one instance
    -- at N = SHAPE.hidden covers all of them, and the adapter ASSERTS the
    -- issued `v_n` against it rather than padding: a padded vector changes
    -- the mean square, so a shorter norm would be a wrong number and not a
    -- wasted cycle.
    --
    -- THE NORM WEIGHT IS A FIXED-SCALE STAND-IN, and that is what a learned
    -- weight IS -- a constant whose scale does not move with the token.  It
    -- is the same rule B_SRC_REAL applies to the conv weights and the two
    -- learned per-head scalars.  There is no weight region, no descriptor
    -- field naming one, and no packing for it; inventing one would answer a
    -- different question.
    --
    -- MEASURED 2026-08-28, AND IT DOES NOT FIX THE SCALE DRIFT.  Real A,
    -- real B, attn_interval 4, NRUNS = 1, degenerate residuals (P6):
    --
    --     BLOCKS               1    2    4    8   16   32
    --     NORM_REAL true       0    2    6   14   28   59
    --     NORM_ANCHOR probe    -    -    0    0    3    8
    --     neither              -    -    5   12   27   56
    --
    -- The real unit is about as bad as no norm at all, and the reason is NOT
    -- its exponent bookkeeping: that part is exactly the scale-free
    -- behaviour the probe models, and it was observed directly -- the
    -- published `o_exp` is 13 or 14 for input exponents of 3, 10, -1, -5, -6
    -- and -7 alike.  The reason is that `rmsnorm_rs` has a HARD 19-octave
    -- INPUT MAGNITUDE window, `rms(x_real)` in [2^-6, 2^12], with a SILENT
    -- all-zeros rail above it.  That window was measured independently in
    -- docs/debugging/2026-08-26_rmsnorm-magnitude-window.md and this file
    -- did not re-derive it.  The residual stream crosses 2^12 during the
    -- SECOND block: measured log2 rms 3.20, then 3.36, then 15.10 and stuck.
    -- From the third norm onward every output element is zero, so R_XN is a
    -- zero vector, every matvec below it produces zero, ER is zero and the
    -- residual stream freezes.  The probe cannot show this, because it folds
    -- the magnitude in unbounded integer arithmetic and so has no window.
    --
    -- Raising NORM_Q is a DELAY, not a fix, and that is measured too: at
    -- Q = 20 the count is 0/0/6/38 at 4/8/16/32 blocks, and at 32 blocks 39
    -- of the 65 norms are emitting zeros again because the stream has
    -- drifted on to x_exp -8.  See PART 5 of
    -- docs/debugging/2026-08-28_llama-top-first-seams.md.
    --
    -- ============ CORRECTED 2026-08-28, SAME DAY.  READ THIS. ============
    -- EVERY NUMBER ABOVE WAS TAKEN WITH SYNTHETIC WEIGHTS, and the conclusion
    -- drawn from them -- that the real unit is worse than no norm -- is
    -- WITHDRAWN.  The bench's arithmetic weight image has an rms ROW NORM of
    -- 2**4.87 (measured over the same 297 A jobs); the real Qwen3.5-9B
    -- weights have 2**-0.03.  A matvec multiplies the activation magnitude by
    -- its row norm, so the synthetic image alone drives the stream up about
    -- five octaves per matvec and out of `rmsnorm_rs`'s window in the second
    -- block.  With REAL weights fed through `W_IMAGE` in the bench:
    --
    --     BLOCKS                             1   2   4   8  16  32
    --     NORM_REAL true,  real weights      0   0   0   0   0   0
    --     NORM_REAL true,  synthetic         0   2   6  14  28  59
    --     no norm anchor,  real weights      0   1   3   9  23  51
    --     no norm anchor,  synthetic         1   2   5  12  27  56
    --
    -- and the norm's input magnitude stays at log2 rms 3.20 -> 5.24 across
    -- the whole 32-block token, i.e. deep inside the 19-octave window, with
    -- the stream demonstrably still moving (65 distinct magnitudes over 65
    -- norms).  So `rmsnorm_rs` on this op DOES restore the scale, PART 3's
    -- recommendation stands, and PART 5 measured the stimulus.
    --
    -- The other half of PART 3 is NOT withdrawn and is confirmed: with real
    -- weights and the behavioural mean-removal model the stream still
    -- explodes, 3.20 -> 25875 octaves over 32 blocks.  Nothing in the block
    -- loop restores the scale EXCEPT a real norm.  See PART 6.
    NORM_REAL  : boolean  := false;
    NORM_LANES : positive := 4;      -- must divide SHAPE.hidden
    -- THE NORM ON THE GROUP PORTS (spec 2026-12-02-jc-norm-wide-design, plan Tasks 6-9).
    -- With NORM_WIDE the `gvr` adapter loads x through the region file's LANES-wide group
    -- READ port and writes the result back through the group WRITE port, NORM_LANES
    -- elements a beat, and the HBM gain fetch (`gwh`) drains NORM_LANES elements a cycle
    -- into rmsnorm_bf_mem's wide face (WIDE_IO).  MEASURED in the spike: the narrow op is
    -- max(N+2, F+N) + 1 + (3N/L+54) + (N+4) cycles, and the gain drain, not the region
    -- read, sets the first phase, so both had to move.  Values are untouched: the unit's
    -- state machine and sum order do not see the generic.  Requires NORM_REAL, NORM_HBM,
    -- `LANES mod NORM_LANES = 0` and `16 mod NORM_LANES = 0` (CHK_NORM_WIDE).  FALSE
    -- elaborates what the file did before it existed.
    NORM_WIDE  : boolean  := false;
    -- THE NORM'S SUM OF SQUARES AT LOAD TIME (2026-12-09, docs/2026-12-09_norm-fuse.md;
    -- lever 2 of docs/2026-12-08_tp3-overhead-attribution.md section 3).  rmsnorm_bf_mem's
    -- FUSE_SSQ: the unit sums x^2 as `gvr`'s S_RD writes x into its bank and skips its own
    -- pass 1 (S_ACC, NB + 3 cycles per norm op).  Bit-exact by construction: the same exact
    -- integer sum over the same N words.  Requires NORM_REAL (CHK_NORM_FUSE).  FALSE
    -- elaborates what the file did before it existed.
    NORM_FUSE  : boolean  := false;
    -- The norm unit's internal Q, left at ITS OWN default.  Do not raise it
    -- to move the P6 count: measured above, it moves the count and does not
    -- remove the mechanism.  Since 2026-09-19 the unit is rmsnorm_bf_mem,
    -- where Q is only the OUTPUT grid of inv32 and the epsilon is a real
    -- generic of the unit (see u_rms below); the window this comment block
    -- describes belonged to rmsnorm_rs_mem.
    NORM_Q     : integer  := 12;
    -- The stand-in weight's exponent.  The weight mantissas sit around
    -- 2**NORM_W_EXP, i.e. a value near 1.0, which is what an RMSNorm gain is
    -- initialised to.
    NORM_W_EXP : integer  := 12;

    -- ==================================================================
    -- THE REAL NORM GAIN, `NORM_W_IMAGE`.  Added 2026-08-29, TRACK NORMW.
    --
    -- WHY.  Two tracks found the same thing on 2026-08-29 without knowing of
    -- each other.  TRACK REF9B, building the whole-model 9B reference, had to
    -- record finding D2: "the top-level norm weight is synthetic ... those two
    -- seams cannot be compared against this reference at all".  TRACK SPECREC,
    -- reconciling the specs against the RTL, observed that `attn_norm` appears
    -- ZERO times in this file.  `R_XN-L`, `R_XN.ffn-L` and `R_XN.final` are 9
    -- of the 63 seams a token captures, and they are the outputs of the one
    -- operation the whole residual stream's scale depends on.
    --
    -- WHAT IT IS.  A file of the real gains, one entry per OP_VEC_NORM of a
    -- token in schedule order, written by
    -- `tools/gen_llama_top_weights.py --norm-out`.  Empty (the DEFAULT) keeps
    -- the synthetic ramp and the default path is bit-identical to what it was
    -- before this generic existed -- MEASURED, not asserted: the
    -- `tb_llama_top_real` landmark pair `R_X(0) = -16364 hash 91622` is
    -- unchanged.
    --
    -- CORRECTED 2026-08-29 (TRACK REALFIX).  This comment carried
    -- `-16339 hash 92903` from the day it was written and had been WRONG
    -- since `a77d181`, the B-BLK-1 key-head mapping fix, which moved the
    -- landmark and did not move the comment.  TRACK OI3B and TRACK CAPTURE
    -- measured the current pair independently; it is re-measured here as
    -- `EXP_X0 => -16364, EXP_XSUM => 91622` on a pristine `git archive`
    -- 5578132 tree.  The CLAIM the comment makes -- that the default path is
    -- bit-identical with the generic empty -- is unaffected; only the
    -- witness numbers were stale.  Since `5578132` these four numbers reach
    -- the bench's verdict, so a stale pair here can no longer outlive a run.
    --
    -- WHAT IT IS NOT, and this is the part not to overstate.  It does NOT add
    -- a weight region, a descriptor field, or a packing for a norm gain.  The
    -- design still has no path by which a gain reaches this unit from HBM, and
    -- that gap is exactly as open as it was.  This is STIMULUS, in the same
    -- sense `W_IMAGE` is stimulus for subsystem A -- and, as with A, replacing
    -- a fabricated constant with the real numbers is what makes the arithmetic
    -- judgeable at all.  A gain is a learned weight whose scale does not move
    -- with the token, so serving it from an elaboration-time image rather than
    -- a token-varying region misrepresents nothing about the operation.
    --
    -- NORM_REAL only.  With NORM_REAL false the behavioural mean-removal model
    -- runs, it has no weight at all, and this generic is not read.
    NORM_W_IMAGE : string := "";

    -- NORM_HBM, 2026-09-23 (plan Task 2 of docs/superpowers/plans/
    -- 2026-09-23-27b-two-card.md).  NORM_REAL only.  The gain vector of each
    -- OP_VEC_NORM is READ FROM HBM at the op's accept instead of from the
    -- elaboration-time `NORM_W_IMAGE` tables, which cost 99 block-RAM tiles
    -- at 9B and 231 at 27B (more than the part has spare).  Row `r` (the
    -- descriptor's `const_base`: 2*blk, 2*blk+1, 2*blocks for the final
    -- norm) is NN 16-bit words at
    --     bst_const_base + NORM_OFF + r*NN*2,
    --     NORM_OFF = align4K(gdn_layers * gdn_const_bytes_per_layer),
    -- i.e. APPENDED to the GDN constants image (tools/pack_gdn_consts.py,
    -- tools/hbm_map.py).  Fetched on the `bst_*` channel, which the norm
    -- borrows only while the state store has no read outstanding.
    NORM_HBM : boolean := false;

    -- ==================================================================
    -- THE REAL SwiGLU, NOT THE PRODUCT.  Added 2026-09-19.
    --
    -- With SWG_REAL true the D-vec OP_VEC_SWG is computed by
    -- `rtl/swiglu_mem.vhd` -- rtl/swiglu.vhd's Q12 silu(g)*u (sigmoid_q from
    -- fixed_pkg, verified against ref/test_swiglu.c) behind word-stream
    -- ports, with rtl/bfp_pack.vhd's pack of the Q12 results into 16-bit
    -- mantissas under one exponent folded in -- behind the `gsr` adapter
    -- below, which translates seq_vec_issue's by-value protocol exactly as
    -- `gvr` does for the norm.  With it false the behavioural stand-in in
    -- `gv` runs, `out(i) = (g(i)*u(i)) / 2**MANT_W` with NO GATE, and the
    -- default path is bit-identical to what it was before this generic
    -- existed.
    --
    -- WHY.  docs/debugging/2026-09-19_the-swiglu-on-the-card-is-a-product-
    -- with-no-gate.md: bisecting token 0 on silicon, with the tok_pos and
    -- norm defects fixed, found G and U right and H wrong in EVERY block --
    -- block 3's H at exponent 9 against the reference's 13, block 0's at 10
    -- against 14 -- and `grep -n swiglu rtl/llama_top.vhd` gave the cause in
    -- one line.  This was the last stand-in in the composed top.
    --
    -- THE OUTPUT EXPONENT IS DATA-DRIVEN, `Q - shift`, where shift puts
    -- max|out_q| at bit 14 (rtl/bfp_pack.vhd's rule) -- and it is CAPPED
    -- AT Q = 12 by the Q12 output grid, so a small H uses fewer than 15
    -- mantissa bits (MEASURED on the 9B block-3 capture: max|out_q| 8247,
    -- 14 bits, o_exp 12 against the reference's 13).  That is a property of
    -- swiglu.vhd's fixed-point recipe, stated rather than hidden; see
    -- tools/ref9b/check_swg_real.py for the agreement it gives (corr
    -- 0.999996 against the double reference, rms relative error 4.8e-3, of
    -- which the Q12 grid is 4.7e-3 and the sigmoid table the rest).
    --
    -- `swiglu_mem` is elaborated ONCE at N = SHAPE.ffn.  Every OP_VEC_SWG in
    -- the schedule is `n_rows => s.ffn` (llama_sched_pkg.vhd:238), and the
    -- adapter ASSERTS the issued `v_n` against it rather than padding: a
    -- padded vector changes the pack's max, so a shorter op would be a
    -- wrong exponent and not a wasted cycle.
    --
    -- The model is `tools/ref9b/vec_oracle.swg_real`; `sim:seamgate_swg`
    -- holds the R_H seams to it bit for bit over 3 tokens at the sim shape.
    SWG_REAL : boolean := false;

    -- ==================================================================
    -- LEVER L2: THE SwiGLU ON THE REGION FILE'S GROUP PORTS.
    -- TRACK GSRWIDE, 2026-09-20.  Both generics default to the shipping
    -- configuration and the FALSE/1 elaboration is textually what this file
    -- did before they existed.
    --
    -- `SWG_LANES` is `rtl/swiglu_mem.vhd`'s own LANES: elements per cycle
    -- in each of its two compute passes.  It has been 1 since the unit was
    -- written, because the instantiation below never named the generic.
    -- TRACK SWGFAST MEASURED 24,588 / 12,301 / 6,157 cycles at LANES
    -- 1 / 2 / 4 and N = 12288; `sim/tb_swiglu_mem_w8_9b.vhd` MEASURES 8.
    --
    -- `SWG_WIDE` moves the ADAPTER -- which is the other 60% of the step --
    -- off the one-element region port and onto the LANES-wide group ports.
    -- MEASURED on the card at N = 12288 (docs/2026-09-20_d-side-vector-
    -- traffic.md section 4.2): the unit is 24,588 cycles of a 61,473-cycle
    -- VEC_SWG step and `gsr`'s three serial one-element passes are 36,870.
    -- The group READ port returns LANES words of `v_reg_a` AND LANES words
    -- of `v_reg_b` at ONE address, and G and U are exactly `v_reg_a` and
    -- `v_reg_b`, so the two load passes collapse into one that is
    -- SWG_LANES elements wide; the group WRITE port takes the result back
    -- the same width.
    --
    -- SWG_WIDE REQUIRES SWG_REAL (there is no stub on the group ports) and
    -- requires `LANES mod SWG_LANES = 0`, both pinned by CHK_SWG_WIDE with
    -- the out-of-range-natural idiom because Vivado ignores a failing
    -- `severity failure`.  The pin is written against the configuration
    -- being ASKED FOR, not unconditionally: TRACK WIDEDRAIN's correction
    -- (i) records an unconditional pin that refused the whole tree in every
    -- configuration including the one with the lever off.
    SWG_LANES : positive := 1;
    SWG_WIDE  : boolean := false;

    -- ==================================================================
    -- THE REAL SUBSYSTEM C, NOT THE STUB.  With C_REAL true `OP_C_JOB` is
    -- computed by `rtl/attn_block.vhd`; with it false the `-32768 + i` ramp
    -- above runs and `err_unit_stub` rises, and the default path is
    -- bit-identical to what it was before this generic existed.
    --
    -- WHAT IT DOES AND DOES NOT ESTABLISH, said here because the integration
    -- must not imply more than the block does.  `attn_block` sequences ten
    -- units, honours every handshake, is invariant under consumer skew and
    -- derives its output scale from its inputs -- and **NOTHING ESTABLISHES
    -- THAT IT COMPUTES ATTENTION**.  C spec 3.11 names `ref/attn_gated_fx.c`
    -- as the block-level reference and it does not exist, so
    -- `sim/tb_attn_block.vhd` checks properties and not values.  Wiring the
    -- block in replaces a unit that is deliberately, visibly wrong with one
    -- that is plausibly right and unverified at block level.  That is
    -- progress and it is not a result.
    --
    -- The KV cache is a one-cycle behavioural memory port here UNLESS
    -- `C_KV_AXI` is set -- see that generic.  With it false the model does
    -- NOT cover 4 KB burst splitting, the record-phase realignment,
    -- drain-then-flush on `start`, or `done` gated on BRESP, and it cannot
    -- refuse, so `attn_block`'s four seam handshakes sit at their '1'
    -- defaults.  (CORRECTED 2026-08-29: this used to say `attn_kv_axi` does
    -- not exist.  It does, and it is instantiated below.)
    --
    -- MEASURED 2026-08-28, NRUNS = 1, real A and real B, attn_interval 4.
    -- Degenerate residuals (P6), the real block against the stub:
    --
    --     BLOCKS                          1   2   4   8  16  32
    --     stub C, NORM_ANCHOR             0   0   0   0   3   8
    --     REAL C, NORM_ANCHOR             0   0   0   0   3   8
    --     stub C, unanchored              1   2   5  12  27  56
    --     REAL C, unanchored              1   2   P4 fails from 4 blocks up
    --
    -- IDENTICAL where it can be compared.  Ten real units in place of a ramp
    -- move P6 by nothing, because P6 measures the residual's SCALE and defect
    -- 7's fix already had the stub publishing its source region's exponent.
    -- Unanchored, the real block ends with R_X all zeros rather than merely
    -- wrong: it carries `rmsnorm_rs` instances of its own for the QK-norm and
    -- so has the same 19-octave input window as the D-vec norm.
    --
    -- With C_REAL, NORM_REAL and PART 6's real weights all on, the whole
    -- 491-descriptor 32-block token PASSES with 0 degenerate residuals and
    -- the norm's input magnitude flat at log2 rms 3.20 to 3.34.  That is
    -- every computing unit in the block loop real, with no probe enabled.
    --
    -- SHAPE CONSTRAINT, and it is an ELABORATION one.  `attn_block` folds
    -- `kq_scale = 1/sqrt(HEAD_DIM)` into an exponent, which is exact only for
    -- an EVEN power of two, and it needs `HEAD_DIM/C_KV_BLOCK >= 2` and a GQA
    -- group of at least 2.  `mk_shape_scaled`'s default `attn_head_dim` of 32
    -- is 2**5 and FAILS the first of those.  `attn_emit.vhd:400` adds a fourth
    -- that nothing asserts: it writes `grp <= 1` with `grp` ranged
    -- `0 to NGRP-1`, so ONE KV head is a run-time bound check failure inside a
    -- verified unit.  So C_REAL requires a shape built with
    -- `attn_head_dim => 16`, which `mk_shape_scaled` turns into 4 query heads
    -- and 2 KV heads while leaving att_q, att_qg and att_kv exactly where they
    -- were.  The assertions below say so rather than letting the block's own
    -- failure read as a bug in this file.
    C_REAL      : boolean  := false;
    C_KV_BLOCK  : positive := 4;    -- C spec 2.1.1 block; must divide HEAD_DIM
    C_N_ROT     : positive := 8;    -- even, and at most HEAD_DIM
    C_CM_W      : positive := 8;    -- KV cache mantissa
    C_MAXPOS    : positive := 4;    -- cache positions modelled here

    -- ==================================================================
    -- THE KV CACHE IN HBM, `rtl/attn_kv_axi.vhd`, C_REAL only.
    --
    -- With C_KV_AXI FALSE the KV cache is the one-cycle behavioural memory
    -- below and `attn_block`'s four handshake inputs are left at their '1'
    -- defaults.  That is correct for THAT memory and SILENTLY WRONG for any
    -- cache with latency: TRACK C-SEAM measured it by adding ONE cycle of
    -- read latency to the same model and got 64 of 64 output mantissas wrong
    -- with `err` clear.  See docs/debugging/2026-08-28_attn-block-kv-seam.md.
    --
    -- With it TRUE `attn_kv_axi` is instantiated, the four handshakes are
    -- connected, and the cache leaves this file over three AXI masters.
    --
    -- THE GEOMETRY IS NOT FREE, and the constraint is a THREE-WAY one that
    -- no single unit states.  `attn_kv_axi` demands CM_W = 8, a record on a
    -- 16-byte granule (so KV_BLOCK*CM_W/8 must be a multiple of 16, i.e.
    -- KV_BLOCK >= 16) and N_KVH >= 2; `attn_block` demands HEAD_DIM an EVEN
    -- power of two, HEAD_DIM/KV_BLOCK >= 2 and a GQA group of at least 2.
    -- The SMALLEST shape satisfying all of them is HEAD_DIM 64, KV_BLOCK 16,
    -- 4 query heads and 2 KV heads -- which is why `mk_shape_scaled` had to
    -- learn attn_hd = 64, and why C_KV_AXI cannot run at the attn_hd = 16
    -- shape every C_REAL landmark before today was measured at.
    C_KV_AXI    : boolean  := false;
    -- The sequence length published as `ctx_len`.  `attn_block` and
    -- `attn_kv_axi` both range-check `cur_pos < ctx_len <= MAXCTX` and
    -- NEITHER uses the value for anything else (`clen_r` is latched and dead
    -- in both), so this bounds the run and does not enter the arithmetic.
    C_CTXLEN    : positive := 1;
    -- The two KV regions.  DELIBERATELY NOT 4 KB ALIGNED: C spec 2.2 asks
    -- for that and `attn_kv_axi` does not need it, which TRACK C-SEAM
    -- measured.  Keeping the awkward bases here means this file exercises
    -- the same splitter path.
    --
    -- THE UNIT IS THE RECORD'S 16-BYTE CHUNK, NOT THE BYTE, AND THAT IS
    -- FORCED BY THE LANGUAGE.  These were `natural` BYTE addresses until
    -- 2026-08-29.  The real Qwen3.5-9B map places K at byte 4,521,582,592
    -- (`hbm.kv_base` in the residency manifest, which tools/hbm_map.py
    -- derives), and MEASURED on GHDL 1.0.0 mcode `natural'high` is
    -- 2,147,483,647 -- so the real base is 2.11x the largest value the
    -- generic could hold, and GHDL refused it with `value not in range for
    -- generic 'c_k_base'` BEFORE any guard in this file ran.  VHDL-2008 has
    -- no wider standard integer, so widening the type is not available.
    --
    -- `attn_kv_axi`'s record is built on a 16-byte granule (`CH_B` at
    -- rtl/attn_kv_axi.vhd:365) and this file already refused any base that
    -- was not a multiple of it, so counting chunks instead of bytes loses NO
    -- representable address and buys 4 bits.  The real K base is 282,598,912
    -- chunks, 13.2 percent of `natural`.
    --
    -- THE RENAME IS THE SAFETY MECHANISM, not cosmetic.  A domain change
    -- under the OLD name would have been a silent 16x address error at every
    -- existing call site.  MEASURED, both seams refuse a stale name loudly:
    -- `ghdl -r llama_top -gC_K_BASE=0` gives `cannot find in top entity
    -- generic 'c_k_base'` with rc=1, and a stale VHDL named association is an
    -- analysis error.  Every value that existed before was already a multiple
    -- of 16 (16, 4064, 0, 34816, 2228224), so the conversion was exact.
    --
    -- THE REAL 9B ONE-CARD MAP, for whoever configures a build.  Provenance:
    -- `hbm.kv_base` from the manifest, `kv_bytes_per_token` from
    -- tools/hbm_map.py `arena_sizes()`, both re-derived from this file's own
    -- C_LAY 8 / C_NKVH 4 / REC_B 272.  These are NOT the defaults below and
    -- must not become them: C_MAXPOS 131072 would size the BEHAVIOURAL cache
    -- (`gkvmem`) at 8.4 million signal entries in every bench that leaves
    -- C_KV_AXI false.  `sim/realshape_gate.sh`'s `real_kv_map` row is the
    -- standing proof that the set below elaborates.
    --
    --     C_KV_BLOCK   32           legal set at head_dim 256 is {16,32,64,128}
    --     C_MAXPOS     65536        HALVED 2026-09-20 from 131072, Qwen3.5-9B's
    --                               native context: the lane-striped image
    --                               leaves 1,378,082,816 B above the GDN state
    --                               and 2*131072*8704 = 2.28 GB does not fit
    --                               it while 2*65536*8704 = 1.14 GB does.  The
    --                               flat arena affords 233,396; anything past
    --                               131,072 needs RoPE extension that does not
    --                               exist.
    --     C_CTXLEN     <= C_MAXPOS
    --     C_K_BASE_CH  282672640    = 0x1_0D93_E000 / 16  (manifest hbm.kv_base)
    --     C_V_BASE_CH  318324224    = C_K_BASE_CH + C_LAY*C_NKVH*C_MAXPOS*17
    --                               at C_MAXPOS 65536 (was 353975808 at
    --                               131072 until 2026-09-20; both re-derived
    --                               2026-09-18: the previous 282598912 sat
    --                               1,179,648 B INSIDE the GDN arena once that
    --                               arena was sized correctly; see
    --                               docs/debugging/2026-09-17_gdn-arena-
    --                               omitted-the-conv-tap-history.md)
    --
    -- SINCE 2026-09-20 THESE TWO ARE DEFAULTS, NOT THE ADDRESS THE CARD USES.
    -- The bases reach `attn_kv_axi` through the `kv_k_base`/`kv_v_base`
    -- input ports, whose defaults are these generics shifted to bytes; on
    -- the card the seam drives the ports from registers the host writes
    -- out of the loaded manifest.  A generic here that is right for one
    -- image and wrong for another is exactly what put C's records into the
    -- lane-striped image's weights (docs/debugging/2026-09-20_the-kv-cache-
    -- base-is-compiled-into-the-bitstream.md).  The generics, their guards
    -- and this note stay because every bench and every non-card top still
    -- take the default, and because the guards below are the only
    -- elaboration-time check the pair gets.
    --     C_KV_ADDR_W  33           clog2(318324224 + 35651584) = 29 = 33-4,
    --                               satisfied with ZERO slack.  That slack is
    --                               set by the BASE, not by C_MAXPOS: the
    --                               base alone exceeds 2**28, so clog2 is 29
    --                               for every C_MAXPOS from 1 to 233,705.
    C_K_BASE_CH : natural  := 1;      -- 16-byte chunks.  1 chunk = byte 16
    C_V_BASE_CH : natural  := 254;    -- 254 chunks = byte 4064
    C_KV_ADDR_W : positive := 16;     -- a BYTE address width, unchanged
    C_KV_AXI_DW : positive := 256;
    C_KV_MAXB   : positive := 16;   -- AXI3: ARLEN is 4 bits.  16 is the cap.
    C_KV_MAXOUT : positive := 4;
    C_KV_RBUF   : positive := 4;
    -- The QK-norm gains.  LEARNED WEIGHTS, so fixed-scale stand-ins, exactly
    -- as NORM_W_EXP is for the D-vec norm and the conv weights are for B.
    --
    -- C_QKN_EXP STAYS AT 12 WITH THE IMAGE BELOW.  MEASURED 2026-09-18 over
    -- the 8 attention layers of Qwen3.5-9B: max |attn_q_norm| = 2.336
    -- (blk.11), max |attn_k_norm| = 2.922 (blk.11), so the largest mantissa
    -- is round(2.922 * 4096) = 11,968, well inside int16, and 13 (23,936)
    -- would also fit while 14 would not.  12 is kept because it is the
    -- exponent every existing configuration, the stand-in ramp, and
    -- tools/ref9b/attn_oracle.py already carry, so an image at 12 changes
    -- the mantissas and nothing about the exponent path; `attn_block`
    -- takes `qn_exp`/`kn_exp` as ports and `rmsnorm_rs` adds it to the
    -- output exponent, so a later image at another exponent is one generic.
    C_QKN_EXP   : integer  := 12;
    -- ==================================================================
    -- THE REAL QK-NORM GAINS, `C_QKN_IMAGE`.  Added 2026-09-18 (TRACK F).
    -- The LAST stand-in in the design once the B constants path landed
    -- (docs/2026-09-18_b-constants-path.md): `blk.L.attn_q_norm.weight` and
    -- `blk.L.attn_k_norm.weight`, [attn_head_dim] F32 each, PER ATTENTION
    -- LAYER, and `attn_block` takes one vector of `C_HD` mantissas per port
    -- per job.  So a correct token needs a per-layer, per-port gain selected
    -- by the C job's layer ordinal, and that is what this image provides.
    --
    -- WHAT IT IS.  A text file, one 4-hex-digit two's complement int16 per
    -- line, element 0 first, `C_HD` elements per vector, vectors in the order
    -- the schedule visits attention layers (ordinal 0 first), q then k per
    -- layer: `2 * n_attn_blocks(SHAPE) * C_HD` lines.  Mantissas are
    -- round(g * 2**C_QKN_EXP).  Written by `tools/gen_qkn_image.py`; the
    -- committed images are `hw/fk33/gen/qkn_9b.hex` (8 layers x 2 x 256 =
    -- 4,096 lines, the card) and `sim/llama_top_qkn_b4.hex` (1 x 2 x 16 =
    -- 32 lines, the `real` bench configuration), both held to the generator
    -- by `sim:qknimage`.
    --
    -- Empty (the DEFAULT) keeps the `qkn_const` ramp and the default path is
    -- bit-identical to what it was before this generic existed -- MEASURED
    -- on `tb_llama_top_real`'s landmarks, see the commit that added this.
    -- With an image, `gcr` below reads it at elaboration into a table of
    -- `2 * n_attn_blocks(SHAPE)` vectors and drives `attn_block`'s
    -- `qn_mant`/`kn_mant` from entries `2*c_layer` and `2*c_layer + 1`.
    -- That mux is safe because `c_layer` is written at job ISSUE and
    -- `attn_block` latches both vectors at `start`, which the C branch pulses
    -- only after it has read R_QG, R_KIN and R_VIN (many cycles later), so
    -- the block never sees the vectors change under a job.
    --
    -- A SHORT, LONG OR EMPTY IMAGE IS A REFUSAL, in synthesis as well as in
    -- simulation: the count is pinned two-sided to the schedule with
    -- out-of-range naturals (`bad_qkn_image_*_schedule`), the same idiom as
    -- NORM_W_IMAGE, whose long-image gap was found the day this was written.
    -- The loader counts in groups of `C_HD` with nested loops for the same
    -- Vivado loop-limit reason the norm loader records at `nw_count`.
    --
    -- WHAT IT IS NOT.  It adds no region, descriptor field or packing.  Like
    -- NORM_W_IMAGE it is an elaboration-time table of learned weights whose
    -- scale does not move with the token.  Only read under C_REAL; the stub
    -- branch `gc` never opens it.
    C_QKN_IMAGE : string   := "";

    -- ==================================================================
    -- THE LOGITS EGRESS SEAM.  `FLG_TO_SMP`, AND THE ONE OUTPUT THIS FILE
    -- USED TO THROW AWAY.
    --
    -- `llama_map_pkg.vhd:102` defines FLG_TO_SMP = 2 and both schedule
    -- generators set it on the lm_head step (`sim/llama_sched_pkg.vhd:277`,
    -- `sim/seq_tbl_pkg.vhd:341`).  `rtl/seq_desc_fetch.vhd:495` and :504
    -- CHECK it -- dst = 0xFF is legal only when a route flag says where the
    -- output went -- and NOTHING ROUTES IT.  Until this generic existed the
    -- flag reached `job_flags` (:1029), was read by nobody, and the A adapter
    -- discarded the result on `j_dst < NREGION` alone, which the banner at
    -- :134 said in as many words.
    --
    -- With SMP_EN TRUE the A adapter, on a job whose flags carry FLG_TO_SMP,
    -- serialises A's RAW s32 result rows into a one-logit-per-cycle stream,
    -- publishes it on the `smp_*` ports, and folds it into an instance of
    -- `rtl/sampler_stream.vhd` -- the streaming argmax that
    -- `rtl/engine_shared.vhd:652` already uses on the AXU3EG, whose only
    -- input is a bare 32-bit integer, which is exactly what RAW `out_mode`
    -- produces (`rtl/matvec_core.vhd:829`, a sign-extended `sat32`).
    --
    -- DEFAULT FALSE, and the default path is bit-identical to what it was
    -- before this generic existed: with it false nothing below elaborates,
    -- `job_flags` is still read by nobody, and the discard at :1968/:2048 is
    -- unchanged.  The same precedent C_KV_AXI set.
    --
    -- WHY THE ACCUMULATION IS PER TOKEN AND NOT PER JOB.  The real lm_head is
    -- 248,320 rows against a `MAXROWS_BFP` of 17,408 and
    -- `rtl/matvec_int4_desc_axi.vhd`'s S_CHECK bounds `n_rows` in EVERY
    -- out_mode, so TRACK LMHEAD's answer is 15 raw WINDOWS at stride 17,376,
    -- not one job (docs/debugging/2026-08-29_lmhead-window-schedule.md).  A
    -- sampler cleared per job would return the argmax of the last window.  So
    -- `smp_clr` fires on `go` -- the token start -- and the window base
    -- accumulates across every FLG_TO_SMP job of the token, which is what
    -- makes `smp_idx` a VOCABULARY index and not a row index.
    --
    -- THE FIFO IS A RATE ARTEFACT OF SMALL SHAPES, NOT OF THE DESIGN.  A
    -- emits ROWS_IF rows per beat and one beat per row-tile, i.e. one beat
    -- every ceil(n_cols/BLK) cycles.  At the FK33 geometry that is 48 rows
    -- per 128 cycles = 0.375 logits/cycle, comfortably under the sampler's
    -- 1/cycle.  At the scaled simulation shape it is 4 rows per 2 cycles =
    -- 2 logits/cycle, so the stream MUST be buffered there or beats are lost,
    -- and `y_we` has no ready (seam rule 3), so losing one is silent.  The
    -- FIFO holds BEATS, not logits.  Overflow is a sticky fault, never a drop.
    --
    -- THE DEFAULT DEPTH IS NOT MEASURED TO BE NECESSARY, and saying so is
    -- worth more than the eight beats.  `sim/mutate_llama_top_smp.sh` row M10
    -- sets SMP_FIFO = 1 and BOTH gate rows still pass with `err_smp_ovf`
    -- clear, so the peak occupancy at the simulated shape is ONE beat: the
    -- real `matvec_int4` does not in fact deliver a row-tile every two
    -- cycles, whatever `ceil(n_cols/BLK)` says it could.  8 is margin for a
    -- shape whose rate this bench does not produce, not a measured
    -- requirement, and a build that needs the area back can take it.
    SMP_EN   : boolean  := false;
    SMP_FIFO : positive := 8;

    -- Set false only in a run that is deliberately measuring the banner cost.
    SHOUT   : boolean := true;

    -- SUBSYSTEM A's GEOMETRY IS NOT FREE.  `weight_streamer.vhd:100-103`
    -- asserts NPORTS_W * AXI_DW = ROWS_IF * BLK * 4, and the packed byte
    -- layout is only defined at AXI_DW = 128 with BLK = 32, so BLK = 32,
    -- AXI_DW = 128 and NPORTS_W = ROWS_IF is the whole legal family.
    A_BLK      : positive := 32;
    A_ROWS_IF  : positive := 4;
    A_FIFO     : positive := 64;
    A_MAXB     : positive := 16;
    -- Bytes of address space per A job, and where the first one starts.  Each
    -- job gets its own aligned block so two jobs cannot alias, and each port
    -- gets a 4 KB-aligned sub-region inside it because `axi_rd_port` requires
    -- a 4 KB-aligned base and pads sub-regions to whole bursts.
    A_JOB_STRIDE : natural := 16#8000#;
    A_MEM_BASE   : natural := 16#100000#;
    -- Bytes of that block given to ONE weight port.  It was a bare `4096`
    -- written into the address arithmetic below and duplicated as a local
    -- constant in `sim/tb_llama_top.vhd:790`, where it is the divisor that
    -- turns an address back into a sub-region index.  It is a generic now for
    -- one reason: the CAPACITY of a sub-region is what bounds a job, and a
    -- bound that is a literal buried in an expression is a bound nothing can
    -- check.  See A_SUB_BEATS below.
    A_SUB_BYTES  : natural := 4096;

    -- UNIT A's DRAIN ON THE GROUP WRITE PORT.  TRACK WIDEDRAIN, lever L1 of
    -- docs/2026-09-20_d-side-vector-traffic.md.
    --
    -- FALSE is the shipping behaviour: S_DRAIN writes the y buffer back one
    -- 16-bit element per cycle through the region file's ELEMENT write port,
    -- `M` cycles for an `M`-row job.  MEASURED over the 9B schedule's 311 A
    -- jobs, that is 1,426,944 cycles a token, 4.74% of the striped token.
    --
    -- TRUE routes the same traversal through the region file's GROUP write
    -- port -- the LANES-wide, per-lane-enabled port `seq_vec_res` already
    -- uses -- so a cycle carries `min(LANES, A_ROWS_IF)` rows instead of one.
    -- Nothing widens: `ybw` is already `A_ROWS_IF*MANT_W` bits per word and
    -- the group port is already LANES*MANT_W wide.  What changes is which of
    -- the region file's four ports the drain is wired to.
    --
    -- DEFAULT FALSE.  Every landmark, every seam and every card bitstream
    -- built before this generic existed elaborates the same RTL it always
    -- did; see `CHK_A_DRAIN_WIDE` for the one shape rule TRUE imposes.
    A_DRAIN_WIDE : boolean := false;

    -- UNIT A's x COPY ON THE GROUP READ PORT: plan 2026-11-17-a-job-overhead, F3.
    -- TRUE makes unit A the group READ port's third client (`rgmux`, `greq`), driven by
    -- the card's `ga_desc` through rtl/a_io.vhd.  Nothing in this file drives `ar_*`:
    -- `ga_real` copies x one element per cycle and ignores the generic, so llama_top's
    -- own configurations are unchanged whatever its value.  DEFAULT FALSE.
    A_X_WIDE : boolean := false;

    -- x DIRECT (docs/2026-12-09_xdirect.md; lever 1 of docs/2026-12-09_job-fixed-cost.md).
    -- A step that is not an A job and carries FLG_X_TAP opens a TAP on its destination region
    -- at its issue; until the next issue every write the region file takes for that region is
    -- also written into A's activation memory, and the next A job reading the region with
    -- FLG_X_KEEP skips its copy when A's own record confirms the memory holds exactly that x
    -- (region, n_cols, nothing written since the close).  The card's version is rtl/a_io.vhd
    -- A_X_TAP in `ga_desc` (with A_X_KEEP and A_X_WIDE).  Here, in `ga_real`, this one
    -- generic builds the record (F2's rule, which `ga_real` never had) and the tap; `ga_real`
    -- has no group x port, so a group write to the tapped region breaks the tap and the
    -- consumer copies.  DEFAULT FALSE: FLG_X_KEEP and FLG_X_TAP are ignored, every A job
    -- copies, and the file elaborates what it did before the generic existed.
    A_X_TAP : boolean := false;

    -- SUBSYSTEM B's LANE COUNTS.  These are the exact set `sim/tb_gdn_block.vhd`
    -- defaults to and `sim/run_gdn_block.sh` runs, which matters: the minimum
    -- legal `RECUR_SLOTS` in `gdn_recur_pipe` is SHAPE-DEPENDENT, so a smaller
    -- DIM or RECUR_LANES can silently need a larger slot count, and this
    -- project's stated failure mode for that shortcut is a wrong number rather
    -- than an elaboration error.
    B_CONV_LANES  : positive := 4;
    B_RECUR_LANES : positive := 4;
    B_RECUR_SLOTS : positive := 16;
    B_L2_LANES    : positive := 4;
    B_SILU_LANES  : positive := 8;
    B_RMS_LANES   : positive := 4;
    -- B_NWIDE (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md): the three
    -- NARROW movers of gdn_state_store (exponents, conv taps, constants) move one AXI
    -- beat per cycle (its NWIDE generic, TRACK BNARROW).  A generic of THIS entity so
    -- the card wrapper can bind it: hw/fk33/gen_fk33_card.py FK33_B_LEVERS=1, set only
    -- by the Jungle Cat's JC_B_LEVERS=1.  DEFAULT TRUE, the literal the instance below
    -- carried since TRACK BNARROW, so no bench of this file changes.  Every card build
    -- applies hw/jc/card/levers_off.patch, which turns this default to false.
    B_NWIDE       : boolean  := true;
    -- B_NB_ENG (plan 2026-11-23-b-lanes-nwide Task 10, lever H): gdn_block's head engines
    -- and gdn_state_store's banks.  1 is today's B.  Legal values divide the value heads
    -- into groups that are whole multiples of the key heads (ruling R19): 1 or 2 at 9B,
    -- 1 or 3 on the 27B card.  Needs B_STATE_AXI (the banks are the store's).
    B_NB_ENG      : positive := 1;
    -- B_CLK_SPLIT (plan 2026-11-23-b-lanes-nwide Task 15, lever W): subsystem B on three
    -- clocks.  The adapter stays on `clk`; gdn_block, gdn_job_seq and the store's memory
    -- side run on `b_bclk`; the store's movers and the `bst_*` master on `b_aclk`
    -- (rtl/gdn_bsplit.vhd, instantiated by `gb_split` below; `gb_real` keeps its text for
    -- the unsplit B).  With NORM_HBM the norm gain fetch reaches `bst_*` through
    -- rtl/b_nfx.vhd (`gnmx`).  Requires B_STATE_AXI and B_NWIDE (gdn_bsplit refuses
    -- otherwise).  DEFAULT FALSE: every existing bench and build is unchanged.
    B_CLK_SPLIT   : boolean  := false;

    -- ---- N1 (plan 2026-12-02-jc-n1-levers; spec 2026-12-02-jc-next-fabric-lever-design
    -- section 3.2, lever 2, and 3.3, lever 4): units B and C on the region file's group
    -- ports, the SWG_WIDE / NORM_WIDE pattern a third and fourth time.
    -- B_GRP_WIDE: rtl/gdn_bsplit.vhd's GRP_WIDE.  q/k/v paired with z and beta with alpha on
    -- the group READ port, one group address in two operand regions; y drained a group a
    -- cycle on the group WRITE port.  Requires B_CLK_SPLIT and B_SRC_REAL (CHK_B_GRP_WIDE).
    -- C_GRP_WIDE: `gcr`'s prefetch reads R_QG a group a cycle and R_KIN paired with R_VIN,
    -- and its y drains a group a cycle.  attn_block's read faces are untouched (the
    -- buffers are written LANES elements a cycle and read as before).  Requires C_REAL.
    -- Both FALSE elaborate what the file did before they existed.
    B_GRP_WIDE    : boolean  := false;
    C_GRP_WIDE    : boolean  := false;

    -- ---- C's sweep levers, as generics (2026-12-08, the Jungle Cat's JC_C_LEVERS) -----------
    -- Before this the u_attn generic map below carried the literals SWEEP_PIPE => true,
    -- SCORE_EARLY => true, and hw/jc/card/levers_off.patch rewrote the literals.  Now the map
    -- reads these, the DEFAULTS are those literals (so no bench of this file changes), and the
    -- patch turns the two boolean defaults to false; JC_C_LEVERS=1 binds C_SWEEP_PIPE => true,
    -- C_SCORE_EARLY => false, C_SCORE_HDR_TREE => 1 on the card top (hw/fk33/gen_fk33_card.py
    -- FK33_C_LEVERS).  MEASURED by sim/tb_csweep_rate.vhd at the TP shape, cycles per position
    -- per job: off 273.79, SWEEP_PIPE + SCORE_EARLY 163.77, SWEEP_PIPE + SCORE_HDR_TREE=1
    -- 149.77.  SCORE_EARLY stays off on the card: its header hand-over is the one lever-
    -- specific wedge mechanism found (docs/debugging/2026-12-02_c-pos32-hang.md).
    C_SWEEP_PIPE     : boolean  := true;
    C_SCORE_EARLY    : boolean  := true;
    C_SCORE_HDR_TREE : natural  := 0;
    -- C_DBG_WIN (2026-12-08): the C hang word, rtl/attn_block.vhd (entity c_hang_tap), answers the host region
    -- window at R_X addresses SHAPE.hidden .. SHAPE.hidden + 9 (never data: R_X holds
    -- SHAPE.hidden elements).  FALSE instantiates nothing and the window is what it was.
    C_DBG_WIN        : boolean  := false;

    -- ---- N2 (plan 2026-12-02-jc-n2-b-movers; addendum
    -- docs/superpowers/specs/2026-12-02-jc-n2-b-movers-design.md; spec 2026-12-02-jc-next-
    -- fabric-lever-design section 3.1, lever 1): unit B's state SAVE and the NEXT layer's
    -- LOAD run behind the sequencer (rtl/gdn_bsplit.vhd BG_MOVE, rtl/gdn_job_seq.vhd BG).
    -- A prefetch is used only when its tag names the job's layer (else the job loads
    -- synchronously); D drains the background before every tok_done (seq_desc_fetch's
    -- bg_busy) and reports its errors (u_err(U_B), ERR_BG); the store's movers yield the
    -- shared read channel to the norm gain fetch at a burst boundary (yielding the HBM port
    -- pair to unit C is deferred to N3, ruling N2-R4).  Requires B_CLK_SPLIT
    -- (CHK_B_BG_MOVE).  FALSE elaborates what the file did before it existed.
    B_BG_MOVE     : boolean  := false;
    -- TP PHASE 1 (spec docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md 4.1,
    -- 5.3, 8; plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md).  TP_RES3: the TP RX
    -- buffer (2 slots x hidden int16, outside the region file and the lock), the A route that
    -- fills it (an A job with FLG_TP, dst = R_NONE and FLG_TO_E), the TX tap on an FLG_TP A
    -- job into R_ER (the tp_tx_* ports, phase 3's hook for tp_link), and VEC_RES3 (an
    -- OP_VEC_RES with FLG_TP: seq_vec_res RES3, operand 3 from RX slot ordinal(0), its start
    -- held until the slot is valid, the slot freed at its done).  TP_EMU: units B and C are
    -- elaborated at `tp_bc_shape(SHAPE, true)`, doubled ordinal ranges, because the single-die
    -- emulation calls each once per half at ordinal 2*ord + h.  Both FALSE elaborate what the
    -- file did before they existed.
    TP_RES3       : boolean  := false;
    TP_EMU        : boolean  := false;
    -- SIMULATION-ONLY RACE STIMULI for the TP RX buffer (2026-12-05, tp1-ledger: the bench
    -- that kills P5_no_rx_barrier and P6_free_at_accept, sim/tb_llama_top_rxrace.vhd).  They
    -- model phase 3, where tp_link lands the peer's partial asynchronously.  TP_SIM_RX_LAG > 0
    -- lands every RX buffer write, and sets the slot VALID with its exponent, that many cycles
    -- after the RX job made it (the RX observation ports stay undelayed: they are what the
    -- partial WAS).  TP_SIM_REFILL: after each VEC_RES3 accept, a writer that honours the
    -- slot's credit (it waits for the slot to be NOT VALID, as phase 3's link must) inverts
    -- every group of that slot, standing for the peer's next partial landing early.  Both
    -- defaults elaborate nothing (every use is under a constant condition); no card generator
    -- sets them.
    TP_SIM_RX_LAG : natural  := 0;
    TP_SIM_REFILL : boolean  := false;
    -- TP PHASE 3 (plan docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 6, D1/D4/D5):
    -- the peer's partial arrives through rtl/tp_card_link.vhd (the `tpl_*` ports).  Requires
    -- TP_RES3, refuses TP_EMU and the TP_SIM stimuli.  The RX buffer's write port is the
    -- wrapper's copy engine (`tpl_rxm_*`), a slot becomes VALID on `tpl_rx_set` (a pulse, held
    -- here as a level) and is freed by a `tpl_rx_free` pulse at VEC_RES3's done; an RX job is a
    -- refusal; a TX job's A start waits for `tpl_tx_free(slot)`; the END_TOKEN with FLG_TP holds
    -- the token end until the argmax pair is merged; the residual CRC32 of every VEC_RES3 write
    -- stream rides in the next message and is compared with the peer's (`tpl_diverge`).
    -- False elaborates what the file did before it existed.
    TP_LINK       : boolean  := false;

    -- ---- B's recurrent state: on-chip for all layers, or tiered ----------
    -- FALSE keeps `stmem`/`semem`, which hold EVERY GDN layer's state at
    -- once.  MEASURED 2026-09-03: that is `stmem_t = NLY*STLY x
    -- B_RECUR_LANES*16`, which Vivado's RAM inference table names as
    -- 3072 K x 64 = 24.0 MiB = 5,472 RAMB36 on a 672-tile part, and it is the
    -- single reason `gb_real` does not fit.  `gdn_block` itself is 22 tiles.
    --
    -- TRUE replaces BOTH with `rtl/gdn_state_store.vhd`, which holds ONE
    -- resident layer and moves the rest over AXI, sequenced by
    -- `rtl/gdn_job_seq.vhd`.  The extracted-block measurement of exactly this
    -- configuration is 34 BRAM tiles and 32 URAM, with the LUT count HALVED
    -- as a side effect, because a 3-million-entry address computation goes
    -- away with the array.
    -- docs/debugging/2026-09-03_b-mover-does-not-fit.md.
    --
    -- DEFAULT FALSE, following `C_KV_AXI`: the tiered arm needs an HBM
    -- allocation for `bst_state_base` that nothing supplies yet, so turning it
    -- on without one gives a store that loads from address zero.
    --
    -- IT DOES NOT LIFT THE TOKEN-1 REFUSAL BELOW.  The store's tap face is
    -- NOT used here: memory 3 supplies `cv_w` and `cv_cw_exp` as well as the
    -- taps, and the store carries taps only, so the two cannot be swapped
    -- wholesale.  See the refusal's own comment.
    --
    -- B_CONST_HBM, 2026-09-18: THE MODEL'S LEARNED GDN CONSTANTS FROM HBM.
    -- With it true the conv WEIGHTS, ssm_dt_bias, ssm_a and the ssm_norm
    -- weight come from `gdn_state_store`'s fourth, load-only phase (the
    -- `gdn_const` region, `bst_const_base`, one 66,048-byte image per layer
    -- at 9B; docs/2026-09-18_b-constants-path.md) instead of the `m12`
    -- stand-ins below.  It is what turns B_SRC_REAL from "the inputs are
    -- real" into "the arithmetic is the model's": MEASURED 2026-09-18 the
    -- card ran whole tokens with every one of those four a stand-in and no
    -- probe could tell until step 8 (docs/debugging/2026-09-18_the-card-runs-
    -- subsystem-b-on-stand-in-inputs-and-weights.md).  Requires B_STATE_AXI,
    -- because the store is what moves it; refused below otherwise.  Default
    -- FALSE keeps every existing bench bit-identical.  Declared BEFORE
    -- B_STATE_AXI because tools/gen_cardtop.py anchors on that generic
    -- being the last.
    B_CONST_HBM : boolean := false;
    B_STATE_AXI : boolean := false
  );
  port(
    clk : in std_logic;
    rst : in std_logic;
    -- B_CLK_SPLIT only: aclk_a and bclk (rtl/gdn_bsplit.vhd).  The `bst_*` master is on
    -- `b_aclk` under the split, on `clk` otherwise.  Unused when B_CLK_SPLIT is false.
    b_aclk, b_bclk : in std_logic := '0';

    -- ---- host ----------------------------------------------------------
    go         : in  std_logic;
    abort      : in  std_logic;
    tbl_len    : in  unsigned(STEP_W-1 downto 0);
    host_x_exp : in  signed(EXP_W-1 downto 0);
    -- The whole-table liveness mask for the step currently being CHECKED.
    -- The host generator owns it; see seq_opdec finding (3).
    rel_mask   : in  std_logic_vector(NREGION-1 downto 0);

    busy       : out std_logic;
    tok_done   : out std_logic;
    -- THE RESIDUAL'S BLOCK EXPONENT, 2026-09-21 (two-card pipeline, Task 2).
    -- R_X's exponent as of its last VEC_RES commit, held until the next one
    -- and zero after `rst`.  A host reading R_X back (the seam's window 3)
    -- gets mantissas only; this is the other half, so the row can be pushed
    -- into a second card exactly as an embedding row is.  Sourced from the
    -- region lock's own capture (`cap_*`), never re-read from a live port.
    x_exp_out  : out signed(EXP_W-1 downto 0);
    tok_ack    : in  std_logic;
    -- THE PER-SEQUENCE RESET, 2026-09-19.  One-cycle pulse, honoured only
    -- while idle: clears `tok_pos` and re-arms C's `kv_seq_rst`, which
    -- together are everything this file keys on `tok_pos = 0` -- B's `tk0`,
    -- `b_seq_rst` for the exponent capture, C's position and its v_ref.
    -- Before this existed the only thing that cleared `tok_pos` was `rst`,
    -- which on the FK33 is the PCIe link reset, so a host could start
    -- exactly one sequence per reconfiguration, and every closed probe
    -- token after the first ran B at `tk0 = 0` against a zeroed state and
    -- produced a Y that no fault in B could explain
    -- (docs/debugging/2026-09-19_b-ran-every-probe-token-as-not-the-first.md).
    -- Defaulted so every existing instantiation elaborates unchanged.
    seq_rst    : in  std_logic := '0';
    err        : out std_logic;
    err_code   : out std_logic_vector(3 downto 0);
    err_step   : out unsigned(STEP_W-1 downto 0);
    steps_done : out unsigned(STEP_W-1 downto 0);

    -- ---- the descriptor table, a host-written URAM ----------------------
    -- Registered read of arbitrary latency, D is the only master.
    d_raddr  : out unsigned(15 downto 0);
    d_ren    : out std_logic;
    d_rdata  : in  std_logic_vector(63 downto 0);
    d_rvalid : in  std_logic;

    -- ---- host access to the region file --------------------------------
    -- The token embedding is written into R_X before `go`; the result is read
    -- back out of R_X after `tok_done`.
    hw_we    : in  std_logic;
    hw_reg   : in  natural range 0 to NREGION-1;
    hw_addr  : in  natural range 0 to REGMAX-1;
    hw_data  : in  signed(MANT_W-1 downto 0);
    hr_reg   : in  natural range 0 to NREGION-1;
    hr_addr  : in  natural range 0 to REGMAX-1;
    hr_data  : out signed(MANT_W-1 downto 0);

    -- ---- subsystem A's weight ports ------------------------------------
    -- NPORTS_W+1 = 5 AXI4 read-only masters: four weight sub-regions and one
    -- dedicated scale sub-region.  They leave the top level because the
    -- weights live in HBM and the memory model belongs to whoever is driving
    -- the top level, not inside it.  Tied off when A_BEHAV.
    m_arvalid : out std_logic_vector(A_NPORTS-1 downto 0);
    m_arready : in  std_logic_vector(A_NPORTS-1 downto 0) := (others => '0');
    m_araddr  : out std_logic_vector(A_NPORTS*32-1 downto 0);
    m_arlen   : out std_logic_vector(A_NPORTS*8-1 downto 0);
    m_arsize  : out std_logic_vector(A_NPORTS*3-1 downto 0);
    m_arburst : out std_logic_vector(A_NPORTS*2-1 downto 0);
    m_rvalid  : in  std_logic_vector(A_NPORTS-1 downto 0) := (others => '0');
    m_rready  : out std_logic_vector(A_NPORTS-1 downto 0);
    m_rdata   : in  std_logic_vector(A_NPORTS*128-1 downto 0)
              := (others => '0');
    m_rlast   : in  std_logic_vector(A_NPORTS-1 downto 0) := (others => '0');

    -- ---- subsystem C's KV cache masters, C_KV_AXI only -----------------
    -- Two AXI read masters (index 0 = K, 1 = V) and one write master, exactly
    -- `rtl/attn_kv_axi.vhd`'s port shapes.  They leave the top level for the
    -- same reason A's do: the cache lives in HBM and the memory model belongs
    -- to whoever drives the top level.  EVERY INPUT HAS A DEFAULT and every
    -- output is driven (tied off when not C_KV_AXI), so an instantiation that
    -- predates this block still elaborates.
    kv_arvalid : out std_logic_vector(1 downto 0);
    kv_arready : in  std_logic_vector(1 downto 0) := (others => '0');
    kv_araddr  : out std_logic_vector(2*C_KV_ADDR_W-1 downto 0);
    kv_arlen   : out std_logic_vector(15 downto 0);
    kv_arsize  : out std_logic_vector(5 downto 0);
    kv_arburst : out std_logic_vector(3 downto 0);
    kv_rvalid  : in  std_logic_vector(1 downto 0) := (others => '0');
    kv_rready  : out std_logic_vector(1 downto 0);
    kv_rdata   : in  std_logic_vector(2*C_KV_AXI_DW-1 downto 0)
               := (others => '0');
    kv_rlast   : in  std_logic_vector(1 downto 0) := (others => '0');
    kv_rresp   : in  std_logic_vector(3 downto 0) := (others => '0');
    kv_awvalid : out std_logic;
    kv_awready : in  std_logic := '0';
    kv_awaddr  : out std_logic_vector(C_KV_ADDR_W-1 downto 0);
    kv_awlen   : out std_logic_vector(7 downto 0);
    kv_awsize  : out std_logic_vector(2 downto 0);
    kv_awburst : out std_logic_vector(1 downto 0);
    kv_wvalid  : out std_logic;
    kv_wready  : in  std_logic := '0';
    kv_wdata   : out std_logic_vector(C_KV_AXI_DW-1 downto 0);
    kv_wstrb   : out std_logic_vector(C_KV_AXI_DW/8-1 downto 0);
    kv_wlast   : out std_logic;
    kv_bvalid  : in  std_logic := '0';
    kv_bready  : out std_logic;
    kv_bresp   : in  std_logic_vector(1 downto 0) := (others => '0');

    -- ---- subsystem B's recurrent-state master, B_STATE_AXI only ----------
    -- `rtl/gdn_state_store.vhd`'s AXI face, ADDR_W 33 and DW 256.  Every
    -- input carries a default and every output is driven (tied off when not
    -- B_STATE_AXI), so an existing instantiation still elaborates.  The same
    -- precedent `kv_*` set directly above.
    bst_state_base : in  std_logic_vector(32 downto 0) := (others => '0');
    -- hbm.gdn_const_base, B_CONST_HBM only: the per-layer constants images.
    bst_const_base : in  std_logic_vector(32 downto 0) := (others => '0');
    -- ---- subsystem C's KV cache bases, C_KV_AXI only ----------------------
    -- BYTE addresses, exactly what `attn_kv_axi`'s `k_base`/`v_base` take,
    -- and they are PORTS since 2026-09-20 because a generic was the defect:
    -- docs/debugging/2026-09-20_the-kv-cache-base-is-compiled-into-the-
    -- bitstream.md.  On the card the seam drives them (rtl/fk33_seam.vhd
    -- A_KVK_LO/HI 0x90/0x94 and A_KVV_LO/HI 0x98/0x9C, the same pattern as
    -- `bst_state_base` above), so the host programs them from the loaded
    -- manifest's hbm.kv_base and the bitstream no longer carries one image's
    -- layout.  The DEFAULT is the compiled pair, C_K_BASE_CH/C_V_BASE_CH
    -- shifted from chunks to bytes -- the ONE place that shift lives (see
    -- the note at the `u_kv` port map) -- so every bench and every
    -- instantiation that never touched them is unchanged.
    --
    -- `attn_kv_axi` samples both per job (rtl/attn_kv_axi.vhd, the S_IDLE
    -- latch), so a new value takes effect at the NEXT C job, never inside
    -- one, and it refuses (err_cfg) a base that is not 16-byte aligned.
    -- The elaboration guards in `gcr` below check the DEFAULTS; a value
    -- programmed at run time is checked by the host (server/pl_backend.c)
    -- against the manifest and by the card only for alignment.
    kv_k_base  : in  std_logic_vector(C_KV_ADDR_W-1 downto 0)
               := std_logic_vector(shift_left(
                    to_unsigned(C_K_BASE_CH, C_KV_ADDR_W), 4));
    kv_v_base  : in  std_logic_vector(C_KV_ADDR_W-1 downto 0)
               := std_logic_vector(shift_left(
                    to_unsigned(C_V_BASE_CH, C_KV_ADDR_W), 4));
    bst_busy   : out std_logic;
    bst_done   : out std_logic;
    bst_err    : out std_logic;
    bst_arvalid : out std_logic;
    bst_arready : in  std_logic := '0';
    bst_araddr  : out std_logic_vector(32 downto 0);
    bst_arlen   : out std_logic_vector(7 downto 0);
    bst_arsize  : out std_logic_vector(2 downto 0);
    bst_arburst : out std_logic_vector(1 downto 0);
    bst_rvalid  : in  std_logic := '0';
    bst_rready  : out std_logic;
    bst_rdata   : in  std_logic_vector(255 downto 0) := (others => '0');
    bst_rlast   : in  std_logic := '0';
    bst_rresp   : in  std_logic_vector(1 downto 0) := (others => '0');
    bst_awvalid : out std_logic;
    bst_awready : in  std_logic := '0';
    bst_awaddr  : out std_logic_vector(32 downto 0);
    bst_awlen   : out std_logic_vector(7 downto 0);
    bst_awsize  : out std_logic_vector(2 downto 0);
    bst_awburst : out std_logic_vector(1 downto 0);
    bst_wvalid  : out std_logic;
    bst_wready  : in  std_logic := '0';
    bst_wdata   : out std_logic_vector(255 downto 0);
    bst_wstrb   : out std_logic_vector(31 downto 0);
    bst_wlast   : out std_logic;
    bst_bvalid  : in  std_logic := '0';
    bst_bready  : out std_logic;
    bst_bresp   : in  std_logic_vector(1 downto 0) := (others => '0');
    -- `attn_kv_axi`'s sticky error (C spec 3.9), and the position this token
    -- ran at.  Both are observability: the bench needs to know which token it
    -- is looking at, and a cache error that only appeared in `err` would be
    -- indistinguishable from a schedule fault.
    kv_err     : out std_logic;
    obs_tok_pos : out unsigned(15 downto 0);

    -- ---- observability, for the testbench and for the host -------------
    obs_issue  : out std_logic;                       -- 1 cycle per step
    obs_unit   : out unsigned(2 downto 0);
    obs_opcode : out unsigned(3 downto 0);
    obs_step   : out unsigned(STEP_W-1 downto 0);
    obs_dst    : out unsigned(7 downto 0);
    obs_cmp    : out std_logic;                       -- 1 cycle per completion
    -- The exponent the lock captured for this completion, and a running hash
    -- over EVERY element write the machine has made.  Together they separate
    -- "the exponent path is timing-dependent" from "the data path is", which
    -- is the first question to ask when a skew sweep differs.
    obs_cmp_exp : out signed(EXP_W-1 downto 0);
    obs_wsum    : out unsigned(31 downto 0);
    -- The residual's two operand exponents, valid on `obs_res_take`.  Exposed
    -- because a BFP add whose operands are far apart in scale DISCARDS one of
    -- them, silently and deterministically, and no sequencing property can
    -- see it.  See P6 in sim/tb_llama_top.vhd.
    obs_res_take : out std_logic;
    obs_res_ea   : out signed(EXP_W-1 downto 0);
    obs_res_eb   : out signed(EXP_W-1 downto 0);
    -- THE NORM'S INPUT MAGNITUDE, valid on `obs_norm_pub`.  An EXPONENT is not
    -- a magnitude, and PART 5 of
    -- docs/debugging/2026-08-28_llama-top-first-seams.md is the record of what
    -- that costs: with the real `rmsnorm_rs` in, the residual stream's
    -- exponent pins at -1 and holds for thirty blocks, which reads exactly
    -- like the bounded series everyone wants, and it is bounded because the
    -- stream has STOPPED -- R_XN is all zeros, so ER is zero and X + ER = X.
    -- Every real normaliser in this project has a hard input MAGNITUDE window
    -- (rmsnorm_rs: rms(x_real) in [2^-6, 2^12], with a silent all-zeros rail
    -- above it, measured in docs/debugging/2026-08-26_rmsnorm-magnitude-window
    -- .md), so the quantity that decides whether the design works is the one
    -- below and not the exponent beside it.
    --
    -- Integer only, deliberately: the sum of squares of the input mantissas
    -- and the element count go out as they are, and the testbench turns them
    -- into log2 rms.  `ieee.math_real` has no business in this file.
    obs_norm_pub : out std_logic;                     -- 1 cycle per norm op
    obs_norm_exp : out signed(EXP_W-1 downto 0);      -- the norm's input exp
    obs_norm_ssq : out unsigned(63 downto 0);         -- sum of x_mant squared
    obs_norm_n   : out unsigned(15 downto 0);         -- elements summed

    -- ---- the logits stream, SMP_EN only --------------------------------
    -- ALL OUTPUTS, DELIBERATELY.  An instantiation that predates this block
    -- leaves them unassociated, which VHDL permits for an output port and
    -- does not permit for an input without a default, so no existing bench
    -- has to change.  Tied off when not SMP_EN.
    --
    -- `smp_valid` is one logit per cycle.  `smp_v` is A's RAW s32 result for
    -- vocabulary row `smp_idx`, which is the WINDOW BASE plus the row inside
    -- the window, so it is a vocabulary index across all of a token's
    -- FLG_TO_SMP jobs and not a per-job row.  `smp_exp` is the ONE exponent
    -- the whole token's logits share -- raw `out_mode` publishes
    -- `w_exp + x_exp - out_shift` with no per-job term
    -- (`rtl/matvec_core.vhd:1032`), which is the property that lets 15
    -- windows feed one sampler at all.
    smp_valid : out std_logic;
    smp_v     : out std_logic_vector(31 downto 0);
    smp_idx   : out unsigned(31 downto 0);
    smp_exp   : out signed(EXP_W-1 downto 0);
    -- The streaming argmax and its liveness.  `smp_token` is the RUNNING
    -- argmax across every FLG_TO_SMP job of the token so far.
    --
    -- `smp_done` pulses ONCE PER FLG_TO_SMP JOB, when that job's last logit
    -- has been folded -- NOT once per token.  The distinction is not
    -- cosmetic and it is not an oversight: the descriptor plane has no field
    -- saying "this is the last window", and the machine cannot know it is
    -- looking at window 15 of 15 rather than window 3.  So the token's argmax
    -- is final at the LAST such pulse before `tok_done`, and `tok_done` is
    -- the event a host should read `smp_token` on.  A `smp_done` that claimed
    -- to be per-token would be a claim this file cannot support.
    smp_token : out unsigned(31 downto 0);
    smp_done  : out std_logic;
    -- How many logits have been folded since `go`.  Observability, and the
    -- only thing that can tell "the argmax is wrong" from "the argmax is
    -- right over the wrong number of rows".
    smp_n     : out unsigned(31 downto 0);

    -- TP_RES3's TX TAP (phase 3's hook for tp_link's TX buffer, spec 5.3 "a write port the
    -- A y drain drives in parallel with the region file").  Every group write of an FLG_TP
    -- A job into R_ER, in group form (an element write becomes a one-lane group write), the
    -- slot it names, and at that job's done one `tp_tx_done` cycle with its exponent.  Constant
    -- zero unless TP_RES3.  THE CARD TOP HAS NONE OF THESE PORTS: tools/gen_cardtop.py turns
    -- this block (through `err_tp`) into internal signals of fk33_llama_top, so the card
    -- wrapper is byte-identical with the TP lever off; phase 3 wires tp_link inside.
    tp_tx_we      : out std_logic;
    tp_tx_slot    : out std_logic;
    tp_tx_gaddr   : out unsigned(VN_W - clog2(LANES) - 1 downto 0);
    tp_tx_be      : out std_logic_vector(LANES-1 downto 0);
    tp_tx_data    : out std_logic_vector(LANES*MANT_W-1 downto 0);
    tp_tx_done    : out std_logic;
    tp_tx_exp     : out signed(EXP_W-1 downto 0);
    -- TP_RES3's RX OBSERVATION (phase 1 only; a bench port, open on the card): the same view
    -- of an RX job's writes as A produced them (before the RX buffer), its slot, and at its
    -- done one `tp_rx_done` cycle with the exponent.  A bench that shadows these and checks
    -- every VEC_RES3 against the C reference sees a mis-stored or mis-read RX buffer.
    tp_rx_we      : out std_logic;
    tp_rx_gaddr   : out unsigned(VN_W - clog2(LANES) - 1 downto 0);
    tp_rx_be      : out std_logic_vector(LANES-1 downto 0);
    tp_rx_data    : out std_logic_vector(LANES*MANT_W-1 downto 0);
    tp_rx_done    : out std_logic;
    tp_rx_exp     : out signed(EXP_W-1 downto 0);
    -- TP_RES3's sticky refusal: an FLG_TP job the RX/TX/VEC_RES3 contract does not allow (also
    -- reported as the offending A job's error, so D stops with ERR_UNIT).
    err_tp        : out std_logic;
    -- TP_LINK's face (phase 3): the card link wrapper rtl/tp_card_link.vhd.  Inputs default to
    -- idle, so nothing changes without TP_LINK.  THE CARD TOP HAS NONE OF THESE PORTS either
    -- (tools/gen_cardtop.py strip_tpl_ports turns them into internal signals with these
    -- defaults; Task 7 wires the wrapper to them inside the card).
    tpl_rxm_we      : in  std_logic := '0';
    tpl_rxm_wa      : in  unsigned(15 downto 0) := (others => '0');
    tpl_rxm_wd      : in  std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    tpl_rx_set      : in  std_logic_vector(1 downto 0) := (others => '0');
    tpl_rx_set_exp  : in  std_logic_vector(31 downto 0) := (others => '0');
    tpl_rx_set_rcrc : in  std_logic_vector(31 downto 0) := (others => '0');
    tpl_rx_free     : out std_logic_vector(1 downto 0);
    tpl_rx_arm      : out std_logic;
    tpl_rx_arm_slot : out std_logic;
    tpl_rx_arm_key  : out unsigned(31 downto 0);
    tpl_rx_arm_rdy  : in  std_logic := '1';
    tpl_tx_free     : in  std_logic_vector(1 downto 0) := (others => '1');
    tpl_tx_key      : out unsigned(31 downto 0);
    tpl_tx_rcrc     : out std_logic_vector(31 downto 0);
    tpl_ax_send     : out std_logic;
    tpl_ax_key      : out unsigned(31 downto 0);
    tpl_ax_val      : out std_logic_vector(31 downto 0);
    tpl_ax_idx      : out std_logic_vector(31 downto 0);
    tpl_ax_exp      : out std_logic_vector(15 downto 0);
    tpl_ax_rx_valid : in  std_logic := '0';
    tpl_ax_rx_key   : in  unsigned(31 downto 0) := (others => '0');
    tpl_ax_rx_val   : in  std_logic_vector(31 downto 0) := (others => '0');
    tpl_ax_rx_idx   : in  std_logic_vector(31 downto 0) := (others => '0');
    tpl_ax_rx_exp   : in  std_logic_vector(15 downto 0) := (others => '0');
    tpl_row_base    : in  unsigned(31 downto 0) := (others => '0');
    tpl_fatal       : in  std_logic := '0';
    tpl_diverge     : out std_logic;
    tpl_div_key     : out unsigned(31 downto 0);

    -- Sticky seam-fault counters.  Every one of these is a defect, not a
    -- statistic, and every one is silent in the arithmetic.
    err_smp_ovf   : out std_logic;   -- the logits FIFO overflowed: beats LOST
    err_lost_beat : out std_logic;   -- an un-stallable producer beat dropped
    err_gate_drop : out std_logic;   -- the lock refused a region write
    err_unit_stub : out std_logic;   -- a stub unit produced a result
    err_e_coll    : out std_logic    -- OP_E_COLL issued at NCARDS=1
  );
end entity;

architecture rtl of llama_top is

  -- ---- subsystem B's state-store AXI face, shadowed ---------------------
  -- See the `bst_*` port comment.  Driven only inside `gb_real`'s
  -- B_STATE_AXI arm; with no driver each keeps its initial value, which is
  -- the tie-off.
  signal bst_busy_i, bst_done_i, bst_err_i : std_logic := '0';
  -- N2 (B_BG_MOVE): unit B's background window and error into D's drain, and the store
  -- movers' yield (on b_aclk).  Constant '0' unless the lever is on.
  signal b_bg_busy : std_logic := '0';
  signal b_bg_err  : std_logic;
  signal bst_ar_hold, bst_aw_hold : std_logic := '0';
  signal bst_arvalid_i, bst_rready_i, bst_awvalid_i : std_logic := '0';
  signal bst_wvalid_i, bst_wlast_i, bst_bready_i : std_logic := '0';
  signal bst_araddr_i, bst_awaddr_i : std_logic_vector(32 downto 0) := (others => '0');
  signal bst_arlen_i, bst_awlen_i : std_logic_vector(7 downto 0) := (others => '0');
  signal bst_arsize_i, bst_awsize_i : std_logic_vector(2 downto 0) := (others => '0');
  signal bst_arburst_i, bst_awburst_i : std_logic_vector(1 downto 0) := (others => '0');
  signal bst_wdata_i : std_logic_vector(255 downto 0) := (others => '0');
  signal bst_wstrb_i : std_logic_vector(31 downto 0) := (others => '0');

  -- ---- shape, derived once ---------------------------------------------
  constant SZ      : integer_vector := region_sizes(SHAPE);
  constant NG      : natural := (REGMAX + LANES - 1) / LANES;
  -- THERE IS NO LOCAL `clog2` HERE ANY MORE, AND ITS ABSENCE IS THE POINT.
  -- This architecture used to declare its own
  --   `function clog2(n : natural) return natural` -- `while (2**v) < n`
  -- which HID the `use work.util_pkg.clog2;` at the top of this file for the
  -- whole architecture.  Same simple name, same profile, so the local
  -- declaration wins outright; MEASURED by TRACK CLOG2, whose reproducer got
  -- `overflow detected ... from: work.repro(rtl).clog2`, naming the
  -- architecture's function and never the package's.
  --
  -- Two consequences, both bad.  The file used TWO DIFFERENT `clog2`
  -- functions: the entity's generic defaults (`VN_W` at the top) are outside
  -- the architecture and always resolved to the package one, while everything
  -- below this line resolved to the local one -- and `CHK_VN_W` compares the
  -- two results.  And the `clog2` overflow fix that landed in
  -- `rtl/util_pkg.vhd` at `209d69e` reached none of this file.
  --
  -- MEASURED that deleting it is behaviour-preserving, not merely plausible:
  -- `tools/clog2top_equiv_tb.vhd` checks the deleted body, the package body
  -- and TWO independent oracles three ways over 2,097,153 exhaustive values,
  -- 3,099 Python-generated golden values and 1,048,576 random draws, with the
  -- deleted body called only where it is defined (n <= 2**30).  Zero
  -- mismatches; 15 of 17 mutants bite.
  constant LOG2L   : natural := clog2(LANES);
  constant GA_W    : natural := VN_W - LOG2L;

  -- ---- ELABORATION CHECKS THAT BITE IN SYNTHESIS TOO --------------------
  -- These are `natural` constants that go NEGATIVE when the invariant is
  -- broken, not `assert ... severity failure`.  The reason is on record:
  -- Vivado silently IGNORES a failing severity-failure assert in synthesis,
  -- so an assert-only check is a simulation check wearing a build check's
  -- clothes.  An out-of-range `natural` is a hard error in both tools, and
  -- it fires during DECLARATION elaboration, which is before any concurrent
  -- assert runs and before any statement part is elaborated.
  --
  -- Each is written so the legal case is >= 0 and the message is the name.
  --
  -- CHK_REGMAX: every region is REGMAX elements, so REGMAX below the widest
  -- region silently truncates a region address.  At the default 9B shape the
  -- old REGMAX 4096 was 8192 elements short of `ffn` 12288.
  constant CHK_REGMAX : natural := REGMAX - region_max(SHAPE);
  -- CHK_VN_W: `seq_vec_issue` refuses `job_n_rows >= 2**VN_W`, and the
  -- widest D-vec job is `region_max(SHAPE)` elements.  This is a RUN-TIME
  -- refusal in that file (EC_NROWS) with nothing rejecting the combination
  -- at elaboration, which is how VN_W 13 survived alongside ffn 12288.
  -- Stated as a width and not as `2**VN_W - 1 - region_max`, because the
  -- latter overflows a 32-bit integer at VN_W = 31 and would then fail on a
  -- legal width.  `2**VN_W > n` and `VN_W >= clog2(n+1)` are the same claim.
  constant CHK_VN_W   : natural := VN_W - clog2(region_max(SHAPE) + 1);
  -- CHK_A_BLOCK: the fabricated per-job block must hold A_ROWS_IF weight
  -- sub-regions AND a scale sub-region.  At the defaults that is
  -- 5*4096 = 20,480 inside 32,768, so 12,288 spare; shrink A_JOB_STRIDE or
  -- widen A_ROWS_IF past that and the scale port's base lands OUTSIDE the
  -- job's own block, on top of the NEXT job's weights.  Nothing said so.
  -- The run-time half of this bound is A_SUB_BEATS / A_SCL_BEATS in the
  -- `ga_real` generate; this is the half a synthesis run can see.
  constant CHK_A_BLOCK : natural :=
    A_JOB_STRIDE - (A_ROWS_IF + 1) * A_SUB_BYTES;
  -- CHK_A_DRAIN_WIDE: with A_DRAIN_WIDE the drain writes a whole group of the
  -- region file's LANES-wide port out of ONE `ybw` word, so the two widths
  -- must NEST -- either LANES divides A_ROWS_IF (the card: 8 | 48, a full
  -- group per cycle) or A_ROWS_IF divides LANES (the default bench: 4 | 8,
  -- A_ROWS_IF of the LANES lanes per cycle, the rest masked off by `w_be`).
  -- Anything else would need a group straddling two `ybw` words,
  -- which is a second read port on a memory this file has already paid to
  -- keep single-ported (see the `ybw` block comment in `ga_real`).
  --
  -- PINNED ONLY WHEN THE GENERIC IS TRUE, and this is the correction TRACK
  -- WIDEDRAIN had to make to the patch as specified.  The patch pinned it
  -- unconditionally as `0 - (A_ROWS_IF mod LANES)`, and llama_top's DEFAULTS
  -- are A_ROWS_IF = 4 with LANES = 8 -- `A_NPORTS` is a package constant of
  -- 5 and `ga_real` maps NPORTS_W => A_ROWS_IF, so 4 is the only value that
  -- elaborates here at all.  4 mod 8 = 4, so the unconditional form is a
  -- NEGATIVE natural at the shipping defaults and would have refused every
  -- bench in the tree, with A_DRAIN_WIDE false and the wide arm unreachable.
  -- The `boolean'pos` factor is what makes the check a property of the
  -- configuration being asked for rather than of the file.
  constant CHK_A_DRAIN_WIDE : natural :=
    0 - boolean'pos(A_DRAIN_WIDE)
        * ((A_ROWS_IF mod LANES) * (LANES mod A_ROWS_IF));
  -- Rows moved per wide cycle.  LANES on the card, A_ROWS_IF in llama_top's
  -- own default configuration.  Declared unconditionally because both drain
  -- arms read it and a constant costs nothing when the arm is not generated.
  constant A_DW_GRP : positive := minimum(LANES, A_ROWS_IF);

  -- LEVER L2's ELABORATION PIN, written against the configuration being
  -- ASKED FOR for the reason CHK_A_DRAIN_WIDE's comment gives.  It goes
  -- negative -- an error in GHDL and in Vivado, during declaration
  -- elaboration, before any assert runs -- when SWG_WIDE is set and either
  --   * SWG_REAL is not (the group ports carry the real unit or nothing;
  --     the `gv` stand-in arm has no swiglu_mem to load), or
  --   * SWG_LANES does not divide LANES, which includes SWG_LANES > LANES
  --     (8 mod 16 = 8).  A beat has to fill a whole number of the group
  --     port's lanes and no more of them than exist.
  constant CHK_SWG_WIDE : natural :=
    0 - boolean'pos(SWG_WIDE)
        * (boolean'pos(not SWG_REAL) + (LANES mod SWG_LANES));
  -- Elements moved per wide cycle.  Equal to SWG_LANES by the pin above,
  -- and named separately because it is the GROUP-PORT quantity: it is what
  -- decides the group address, the lane offset inside the group and the
  -- per-lane write enables, none of which are the unit's business.
  constant SWG_GRP : positive := SWG_LANES;

  -- THE NORM LEVER'S ELABORATION PIN (plan 2026-12-02-jc-norm-wide Task 6), written against
  -- the configuration ASKED FOR, like CHK_SWG_WIDE.  Negative -- an elaboration error in
  -- GHDL and Vivado -- when NORM_WIDE is set and any of:
  --   * NORM_REAL is false (no rmsnorm_bf_mem to load; the `gv` stand-in has no wide face);
  --   * NORM_HBM is false (the table loader `gwl` drains one element a cycle and is not
  --     widened; the card is NORM_HBM);
  --   * NORM_LANES does not divide LANES (a beat must fill whole group-port lanes);
  --   * NORM_LANES does not divide 16 (the gain drain splits a 16-element HBM beat into
  --     whole groups);
  --   * SHAPE.hidden is not a multiple of LANES (the group address is element / LANES).
  -- Elements per beat on the norm adapter's faces: NORM_LANES wide, 1 narrow.
  function norm_grp(w : boolean) return positive is
  begin
    if w then return NORM_LANES; end if;
    return 1;
  end function;
  constant CHK_NORM_WIDE : natural :=
    0 - boolean'pos(NORM_WIDE)
        * (boolean'pos(not NORM_REAL) + boolean'pos(not NORM_HBM)
           + (LANES mod NORM_LANES) + (16 mod NORM_LANES)
           + (SHAPE.hidden mod LANES));
  -- NORM_FUSE's pin: the load-time sum lives in rmsnorm_bf_mem, which only NORM_REAL builds.
  constant CHK_NORM_FUSE : natural :=
    0 - boolean'pos(NORM_FUSE) * boolean'pos(not NORM_REAL);

  -- N1's elaboration pins (plan 2026-12-02-jc-n1-levers Task 6), against the configuration
  -- ASKED for.  B's group faces exist only in rtl/gdn_bsplit.vhd (B_CLK_SPLIT), and only its
  -- real-input arm reads q/k/v/beta/alpha (B_SRC_REAL); gdn_bsplit pins its own geometry.
  -- C's group faces exist only in the real attention adapter (C_REAL).
  constant CHK_B_GRP_WIDE : natural :=
    0 - boolean'pos(B_GRP_WIDE)
        * (boolean'pos(not B_CLK_SPLIT) + boolean'pos(not B_SRC_REAL));
  constant CHK_C_GRP_WIDE : natural :=
    0 - boolean'pos(C_GRP_WIDE) * boolean'pos(not C_REAL);
  -- N2's pin: the background movers exist only in rtl/gdn_bsplit.vhd (B_CLK_SPLIT, which
  -- itself requires the tiered store).
  constant CHK_B_BG_MOVE : natural :=
    0 - boolean'pos(B_BG_MOVE) * boolean'pos(not B_CLK_SPLIT);

  -- ---- D core ----------------------------------------------------------
  signal go_walk    : std_logic;
  -- `tok_done` is a PORT and this file has to act on it, so the driver is an
  -- internal signal and the port is a copy of it.  VHDL-2008 permits reading
  -- an output port, but doing so makes the file's meaning depend on the
  -- standard revision the tool was invoked with.
  signal tok_done_i : std_logic;
  -- THE POSITION OF THE TOKEN IN THE SEQUENCE.  Reset clears it and every
  -- completed token advances it, so a sequence is a reset followed by N
  -- `go`/`tok_done` handshakes and NOT N resets.  Before this existed the
  -- position was hardwired to 0 in the C adapter, which is why neither of
  -- `attn_block`'s two real defects was visible here: at cur_pos 0 the block
  -- takes its bypass path and never reads the cache at all.
  signal tok_pos    : natural range 0 to C_MAXPOS-1 := 0;
  -- `attn_kv_axi`'s sticky error, hoisted to the architecture so the C
  -- adapter can fold it into `u_err` and the port can be a single copy.
  signal kv_err_i   : std_logic := '0';
  -- THE SEAM HANDSHAKE, AS A STICKY FAULT.  MEASURED 2026-08-29: leaving
  -- `kr_rdy` unconnected -- which is exactly the PRE-SEAM design one level up,
  -- and the defect TRACK C-SEAM proved makes 64 of 64 output mantissas wrong
  -- with `err` clear -- SURVIVED the whole integration bench, including the
  -- KV read-latency sweep.  Nothing at this level has a value oracle, and
  -- `attn_kv_axi` raises no error for a read that is in RANGE but not
  -- RESIDENT: it simply does not update `kr_mant`, so the block captures a
  -- stale beat, deterministically, at every latency.
  --
  -- `sim/tb_attn_kv_seam.vhd`'s Q4 catches it at the BLOCK level because it
  -- can see both wires.  Inside this file they are both visible too, so the
  -- property is asserted HERE and published as a sticky fault, the same shape
  -- `err_lost_beat` already uses.  NOT cleared on `rst`: `rst` is asserted
  -- once per run and clearing it would erase run 0's fault when run 1 starts.
  signal kv_seam_bad : std_logic := '0';
  -- C_DBG_WIN: the C hang word's two sources (rtl/attn_block.vhd (entity c_hang_tap) words A and K), zero where
  -- the unit is not built, and the tap's answer to the host region window.
  signal c_dbg_a, c_dbg_k : std_logic_vector(63 downto 0) := (others => '0');
  signal c_dbg_hit  : std_logic := '0';
  signal c_dbg_on   : std_logic;
  signal c_dbg_data : signed(15 downto 0) := (others => '0');
  signal d_ren_i    : std_logic;
  signal job_valid, job_issue, job_cmp : std_logic;
  signal job_epoch  : unsigned(EPOCH_W-1 downto 0);
  signal job_unit   : unsigned(2 downto 0);
  signal job_issue_oh : std_logic_vector(NUNIT-1 downto 0);
  signal job_opcode : unsigned(3 downto 0);
  signal job_flags  : std_logic_vector(7 downto 0);
  signal job_src, job_src2, job_dst : unsigned(7 downto 0);
  signal job_dst_off, job_n_rows, job_n_cols : unsigned(31 downto 0);
  signal job_w_exp, job_out_shift, job_const_exp : signed(31 downto 0);
  signal job_out_mode : std_logic_vector(7 downto 0);
  signal job_ordinal  : unsigned(7 downto 0);
  signal job_const_base : unsigned(31 downto 0);
  signal job_step   : unsigned(STEP_W-1 downto 0);

  signal chk_req, chk_bad : std_logic;
  signal chk_code : std_logic_vector(3 downto 0);
  signal chk_opcode : unsigned(3 downto 0);
  signal chk_src, chk_dst : unsigned(7 downto 0);
  signal chk_dst_off, chk_n_rows : unsigned(31 downto 0);

  signal u_start, u_ready, u_done, u_ack, u_err
       : std_logic_vector(NUNIT-1 downto 0) := (others => '0');
  signal u_done_epoch : std_logic_vector(NUNIT*EPOCH_W-1 downto 0)
                      := (others => '0');
  signal u_y_exp      : std_logic_vector(NUNIT*EXP_W-1 downto 0)
                      := (others => '0');

  signal host_busy : std_logic;
  signal busy_i    : std_logic;   -- u_fetch's busy, readable for `seq_rst`
  signal lock_rst  : std_logic;
  signal iss_req, iss_commit, iss_prod : std_logic;
  signal iss_dst   : unsigned(7 downto 0);
  signal iss_seg   : unsigned(1 downto 0);
  signal iss_off, iss_n_rows : unsigned(ADDR_W-1 downto 0);
  signal iss_cons, iss_rel : std_logic_vector(NREGION-1 downto 0);
  signal iss_ok    : std_logic;
  signal iss_code  : std_logic_vector(3 downto 0);
  signal cmp_valid : std_logic;
  signal cmp_y_exp : signed(EXP_W-1 downto 0);
  signal viol, viol_ack : std_logic;
  signal viol_code : std_logic_vector(3 downto 0);
  signal viol_reg  : unsigned(7 downto 0);
  signal y_exp_taken : std_logic;
  signal y_exp_held  : signed(EXP_W-1 downto 0);
  signal viol_step   : unsigned(STEP_W-1 downto 0);
  signal viol_seen   : std_logic;
  signal lock_state  : std_logic_vector(2*NREGION-1 downto 0);

  signal wr_we    : std_logic := '0';
  signal wr_region: unsigned(7 downto 0) := (others => '0');
  signal wr_gate  : std_logic;
  -- THE EXPONENT READ PORT IS A SHARED RESOURCE, AND IT HAS TO BE ARBITRATED.
  --
  -- `seq_region_lock` has exactly ONE exponent read port and it is
  -- combinational (seq_region_lock.vhd:378-383).  `seq_vec_issue` drives it
  -- for the D-vec ops.  Unit A needs it too: A's `y_exp` is
  -- `w_exp + x_exp - out_shift`, and `x_exp` is the SOURCE region's captured
  -- exponent, which lives in the lock because hazard A3's fix made the
  -- exponent part of the locked object.
  --
  -- Wiring seq_vec_issue straight to the port and letting A read whatever it
  -- happened to be pointing at makes A's exponent a function of the D-vec
  -- adapter's internal state, i.e. OF TIMING.  That is what the first run of
  -- sim/tb_llama_top.vhd measured: R_X differed between descriptor-memory
  -- latency 1 and latency 2.  See docs/debugging/2026-08-28_llama-top-first-seams.md.
  signal exp_rd_region : unsigned(7 downto 0);
  signal exp_rd_seg    : unsigned(1 downto 0);
  signal exp_rd_data   : signed(EXP_W-1 downto 0);
  signal exp_rd_valid  : std_logic;
  -- the lock's capture observation, and the published R_X exponent
  signal cap_valid     : std_logic;
  signal cap_region    : unsigned(7 downto 0);
  signal cap_exp       : signed(EXP_W-1 downto 0);
  signal x_exp_r       : signed(EXP_W-1 downto 0) := (others => '0');
  signal vi_exp_region : unsigned(7 downto 0);
  signal vi_exp_seg    : unsigned(1 downto 0);
  -- Claimed by whichever NON-D-vec unit is active, at the same instant it
  -- latches its descriptor.  Units A and B both need a source exponent out of
  -- the lock; the lock has one port and D runs one unit at a time.
  -- ONE SIGNAL PER CLAIMANT, NOT ONE SHARED SIGNAL.  A first version had A
  -- and B both driving a single `ux_exp_region`, one signal for both.  `unsigned` is built on the
  -- RESOLVED type `std_logic`, so two drivers is not an elaboration error: the
  -- bits resolve to 'X', `to_integer` reports a metavalue and returns 0, and
  -- unit A silently reads region 0's exponent.  It is deterministic, so the
  -- skew sweep passed; the `exp_rd_valid` assertion below is what caught it.
  -- That is the second time in this file that a shared-resource defect
  -- survived a determinism property -- see defect 2 in
  -- docs/debugging/2026-08-28_llama-top-first-seams.md.
  signal a_exp_region  : unsigned(7 downto 0) := (others => '0');
  signal a_exp_seg     : unsigned(1 downto 0) := "00";
  signal b_exp_region  : unsigned(7 downto 0) := (others => '0');
  signal b_exp_seg     : unsigned(1 downto 0) := "00";
  signal c_exp_region  : unsigned(7 downto 0) := (others => '0');
  signal c_exp_seg     : unsigned(1 downto 0) := "00";

  -- The three q/k/v exponents subsystem A published for R_QKV this block,
  -- recorded so unit B can hand them to `gdn_exp_capture` before it starts.
  -- THIS IS A REAL CROSS-SUBSYSTEM OBLIGATION AND NOTHING CARRIED IT BEFORE:
  -- `gdn_block`'s conv path reads its tap exponents out of `gdn_exp_capture`,
  -- and the values that belong there are A's `y_exp` for the three wqkv
  -- projections.  No descriptor field says so; the schedule only guarantees
  -- the ordering.
  type qexp_t is array (0 to 2) of signed(7 downto 0);
  signal qkv_exp : qexp_t := (others => (others => '0'));
  signal last_dst : natural range 0 to 255 := 255;
  signal last_seg : natural range 0 to 2 := 0;
  signal b_seq_rst : std_logic := '0';

  -- ---- D-vec -----------------------------------------------------------
  signal v_start, v_ready, v_taken, v_done, v_ack, v_err
       : std_logic_vector(NVOP-1 downto 0) := (others => '0');
  signal v_y_exp : std_logic_vector(NVOP*EXP_W-1 downto 0) := (others => '0');
  signal v_n     : unsigned(VN_W-1 downto 0);
  signal v_exp_a, v_exp_b : signed(EXP_W-1 downto 0);
  signal v_reg_a, v_reg_b, v_reg_d : unsigned(7 downto 0);
  signal v_cb : unsigned(31 downto 0);   -- the norm ROW on OP_VEC_NORM

  -- NORM_HBM: the norm gain fetch's side of the `bst_*` read channel, and the
  -- state store's side after the mux (`gnm`).  With NORM_HBM false the mux is
  -- a wire (`gnp`) and the nf_* signals are neither driven nor read.
  signal nf_arvalid, nf_rready, nf_want : std_logic := '0';
  signal nf_araddr  : std_logic_vector(32 downto 0) := (others => '0');
  signal nf_arlen   : std_logic_vector(7 downto 0) := (others => '0');
  signal nf_own, nf_arready, nf_rvalid : std_logic := '0';
  -- The R channel's data as the norm gain fetch sees it: `bst_r*` (`gnfr`), or under
  -- B_CLK_SPLIT the R crossing's head (rtl/b_nfx.vhd, `gnmx`).
  signal nf_rdata : std_logic_vector(255 downto 0) := (others => '0');
  signal nf_rlast : std_logic := '0';
  signal nf_rresp : std_logic_vector(1 downto 0) := "00";
  signal sst_arready, sst_rvalid : std_logic := '0';
  signal vi_epoch : unsigned(EPOCH_W-1 downto 0);
  signal vi_yexp  : signed(EXP_W-1 downto 0);
  signal vi_code  : std_logic_vector(3 downto 0);

  signal r_en   : std_logic;
  signal r_addr : unsigned(GA_W-1 downto 0);
  signal x_rdata, e_rdata : std_logic_vector(LANES*MANT_W-1 downto 0)
                          := (others => '0');
  -- THE GROUP WRITE PORT, as the region file sees it.  These four used to be
  -- `seq_vec_res`'s output ports directly, because that unit was the port's
  -- only client; they are now the OUTPUT of `wgmux` below.
  signal w_we   : std_logic;
  signal w_addr : unsigned(GA_W-1 downto 0);
  signal w_be   : std_logic_vector(LANES-1 downto 0);
  signal w_data : std_logic_vector(LANES*MANT_W-1 downto 0);
  -- THE GROUP WRITE PORT'S REGION.  It used to be `v_reg_d` read directly at
  -- its two use sites (`memp` and `wr_region`), which was correct while
  -- `seq_vec_res` was the only client and is wrong the moment A can drive the
  -- port: `v_reg_d` names the D-VEC destination, not the region being
  -- written.  With A_DRAIN_WIDE false this is `v_reg_d` in every cycle.
  signal wg_reg : unsigned(7 downto 0) := (others => '0');
  -- `seq_vec_res`'s half of the mux.  Renamed from the bare `w_*` so the
  -- instantiation names the CLIENT's port and not the region file's.
  signal vw_we   : std_logic;
  signal vw_addr : unsigned(GA_W-1 downto 0);
  signal vw_be   : std_logic_vector(LANES-1 downto 0);
  signal vw_data : std_logic_vector(LANES*MANT_W-1 downto 0);
  -- Unit A's group-write face, driven by S_DRAIN when A_DRAIN_WIDE.  Tied
  -- off at its declaration so the FALSE configuration has a constant here
  -- rather than a 'U' reaching a mux input.
  signal aw_we   : std_logic := '0';
  signal aw_reg  : unsigned(7 downto 0) := (others => '0');
  signal aw_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal aw_be   : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal aw_data : std_logic_vector(LANES*MANT_W-1 downto 0)
                 := (others => '0');
  -- ---- TP_RES3 / TP_EMU (plan 2026-12-03-jc-tp-phase1) -------------------------------
  -- The shape B and C are elaborated with (blocks doubled under TP_EMU, else SHAPE).
  constant SHAPE_BC : shape_t := tp_bc_shape(SHAPE, TP_EMU);
  -- The current A job's TP route, latched at its issue (`gtp`): an RX job (FLG_TP, dst
  -- R_NONE, FLG_TO_E) or a TX job (FLG_TP, dst R_ER), its slot, and its refusal.  Constant
  -- '0' without TP_RES3, so every mux below folds to what it was.
  signal tp_a_rx, tp_a_tx, tp_a_slot, tp_a_err : std_logic := '0';
  -- The current D-vec job is VEC_RES3 (OP_VEC_RES with FLG_TP) and its slot; the start gate.
  signal tp_v3, tp_v_slot : std_logic := '0';
  signal tp_gate          : std_logic := '1';
  signal tp_ey            : signed(EXP_W-1 downto 0) := (others => '0');
  signal tp_rx_rdata      : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
  -- A write port's RX steer: the A unit owns the port and its job is an RX job, OR the
  -- region it names is past the region file (the 127 that dst R_NONE becomes in the A arms'
  -- 7-bit field), which only an RX job can produce.
  signal tp_el_rx, tp_g_rx : std_logic := '0';
  -- TP_LINK (phase 3): the TX start gate (A's S_GO), the END_TOKEN argmax hold, the LM row
  -- base of this die's windows, the sampler's running best value and local index, the merged id
  signal tp_a_hold   : std_logic := '0';
  -- (jccard_tp3h) the live D job waits on the peer die (the walker's WDOG_TP applies), and the TP
  -- FLUSH: after a host abort or any walker error (until the next token's go) every TP gate opens
  -- and the RX slot state clears, so a unit held at a TP gate finishes (the walker then acks it as
  -- an orphan) and the next token starts from a clean exchange state.  Without it a VEC_RES3 held
  -- for a slot that the dead run never fills held the D-vec issuer forever (silicon 2026-12-07).
  signal tp_wait, tp_flush, flush_r : std_logic := '0';
  signal err_i : std_logic;
  signal tp_end_req, tp_end_rel : std_logic := '0';
  signal tp_lm_base  : unsigned(31 downto 0) := (others => '0');
  signal smp_best    : std_logic_vector(31 downto 0) := (others => '0');
  signal smp_tok_loc : unsigned(31 downto 0) := (others => '0');
  signal tp_tok_m    : unsigned(31 downto 0) := (others => '0');
  -- Unit A's group-READ face, driven by the card's a_io when A_X_WIDE (F3).  Tied off
  -- here, like `aw_*`, so every other configuration presents a constant to `rgmux`.
  signal ar_en   : std_logic := '0';
  signal ar_reg  : unsigned(7 downto 0) := (others => '0');
  signal ar_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  -- `seq_vec_res`'s half of the group READ port, renamed from the bare
  -- `r_en`/`r_addr` for the same reason its write face was renamed to
  -- `vw_*`: the instantiation must name the CLIENT's port, not the region
  -- file's, the moment the port has a second client.
  signal vrd_en   : std_logic;
  signal vrd_addr : unsigned(GA_W-1 downto 0);
  -- The SwiGLU adapter's group READ face, driven by `gsr`'s S_RD when
  -- SWG_WIDE, and its group WRITE face, driven by S_WR.  Declared at the
  -- architecture because `gsr` is nested two generates deep and a signal
  -- declared inside a generate is invisible to the muxes; exactly one `vi`
  -- elaborates `gsr`, so there is exactly one driver.  Tied off here so the
  -- SWG_REAL-false and SWG_WIDE-false configurations present a constant to
  -- the muxes rather than a 'U'.
  signal swr_en   : std_logic := '0';
  signal swr_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal sw_we    : std_logic := '0';
  signal sw_addr  : unsigned(GA_W-1 downto 0) := (others => '0');
  signal sw_be    : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal sw_data  : std_logic_vector(LANES*MANT_W-1 downto 0)
                  := (others => '0');
  -- The norm adapter's group READ and WRITE faces (NORM_WIDE), driven by `gvr`'s S_RD and
  -- S_WR.  Declared here for the reason `swr_*`/`sw_*` are (the muxes cannot see into a
  -- generate) and tied off so every other configuration presents a constant to the muxes.
  signal nrr_en   : std_logic := '0';
  signal nrr_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal nrw_we   : std_logic := '0';
  signal nrw_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal nrw_be   : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal nrw_data : std_logic_vector(LANES*MANT_W-1 downto 0)
                  := (others => '0');
  -- N1: unit B's (B_GRP_WIDE) and unit C's (C_GRP_WIDE) group faces, declared here for the
  -- reason `nrr_*` are, and tied off so every other configuration presents a constant.  A
  -- group READ names its own two operand regions (`*gr_rega`, `*gr_regb`), which `rgreg`
  -- turns into the region file's (`rg_rega`, `rg_regb`); the write names its region.
  signal bgr_en   : std_logic := '0';
  signal bgr_rega, bgr_regb : unsigned(7 downto 0) := (others => '0');
  signal bgr_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal bgw_we   : std_logic := '0';
  signal bgw_reg  : unsigned(7 downto 0) := (others => '0');
  signal bgw_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal bgw_be   : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal bgw_data : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
  signal cgr_en   : std_logic := '0';
  signal cgr_rega, cgr_regb : unsigned(7 downto 0) := (others => '0');
  signal cgr_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal cgw_we   : std_logic := '0';
  signal cgw_reg  : unsigned(7 downto 0) := (others => '0');
  signal cgw_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal cgw_be   : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal cgw_data : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
  -- THE GROUP READ PORT'S TWO OPERAND REGIONS, as the region file sees them.  Until N1 they
  -- were `v_reg_a`/`v_reg_b` read directly (the D-vec operands; A_X_WIDE's `ar_reg` is the
  -- card top's own arm).  `rgreg` below; `v_reg_a`/`v_reg_b` in every cycle while both
  -- N1 generics are false.
  signal rg_rega, rg_regb : unsigned(7 downto 0) := (others => '0');
  signal vres_exp : signed(EXP_W-1 downto 0);

  -- ======================================================================
  -- THE REGION FILE.
  --
  -- BEHAVIOURAL.  A flat array of NREGION*REGMAX 16-bit mantissas with one
  -- element read port, one element write port, one LANES-wide group read port
  -- with two operand selects, and one LANES-wide group write port.  Both read
  -- ports are REGISTERED, one cycle, because that is what a BRAM is and an
  -- adapter written against a combinational read does not survive the real
  -- thing.
  --
  -- READ_LATENCY IS TWO EDGES, NOT ONE, AND EVERY ADAPTER HERE DEPENDS ON IT.
  -- An adapter drives `ur_addr` from a clocked process, so the address is
  -- registered once there; the memory registers the data again.  An element
  -- whose address is issued at edge k is therefore readable at edge k+2.
  -- Consuming it at k+1 reads whatever the port held from the PREVIOUS unit's
  -- last access, which is a function of timing and not of data -- a wrong
  -- number that changes when a handshake moves.  See
  -- docs/debugging/2026-08-28_llama-top-first-seams.md.
  --
  -- A REAL IMPLEMENTATION would be 14 separately-sized BRAM/URAM regions with
  -- their own port counts, sized from `region_sizes(SHAPE)` rather than all
  -- at REGMAX, and the arbitration below would be per-region rather than
  -- global.  The single element port is not a simplification: subsystem D
  -- issues at most one unit at a time -- `cur_unit` in seq_desc_fetch is a
  -- scalar -- so no second unit can be reading.  When D grows overlap, this
  -- becomes a real arbiter and this comment becomes wrong.
  -- ======================================================================
  type buf_t is array (natural range <>) of signed(MANT_W-1 downto 0);
  subtype mem_t is buf_t(0 to NREGION*REGMAX-1);
  signal mem : mem_t := (others => (others => '0'));

  -- Per-CLIENT element ports, muxed below.  A client is not a unit: unit V is
  -- an ADAPTER in front of NVOP engines, and each engine needs its own port
  -- slot or the two of them are two drivers on one unresolved signal.  Slots
  -- 0..NUNIT-1 are the units (slot U_V is unused), slots NUNIT+v are the
  -- D-vec engines.
  constant NPORT : natural := NUNIT + NVOP;
  type nat_u  is array (0 to NPORT-1) of natural;
  type sig_u  is array (0 to NPORT-1) of signed(MANT_W-1 downto 0);
  signal ur_en   : std_logic_vector(NPORT-1 downto 0) := (others => '0');
  signal ur_reg  : nat_u := (others => 0);
  signal ur_addr : nat_u := (others => 0);
  signal uw_en   : std_logic_vector(NPORT-1 downto 0) := (others => '0');
  signal uw_reg  : nat_u := (others => 0);
  signal uw_addr : nat_u := (others => 0);
  signal uw_data : sig_u := (others => (others => '0'));

  signal el_ren   : std_logic := '0';
  signal el_reg   : natural range 0 to NREGION-1 := 0;
  signal el_addr  : natural range 0 to REGMAX-1 := 0;
  signal el_rdata : signed(MANT_W-1 downto 0) := (others => '0');
  -- '1' when the element read port was handed to the HOST WINDOW on the
  -- previous edge, i.e. el_rdata now holds mem(hr_reg, hr_addr).  The card
  -- top (tools/gen_cardtop.py) serves its window 3 from this; llama_top's own
  -- hr_data stays the combinational window below, so the two are identical
  -- in value and differ in latency by the one cycle fk33_seam already waits.
  signal hr_win_q : std_logic := '0';
  signal el_we    : std_logic := '0';
  signal el_wreg  : natural range 0 to NREGION-1 := 0;
  signal el_waddr : natural range 0 to REGMAX-1 := 0;
  signal el_wdata : signed(MANT_W-1 downto 0) := (others => '0');

  -- The unit whose element ports are selected.  Latched at `job_issue` and
  -- held for the whole job, because the mux is read for the DURATION of a
  -- long operation and `job_unit` is not: it decodes the live bank, which is
  -- exactly what defect class (a) is about.
  signal act_unit : natural range 0 to NUNIT-1 := 0;
  -- Which D-vec engine owns the port while act_unit = U_V.  Latched at
  -- `v_taken`, which is the engine's own accept instant, not at `v_start`:
  -- seq_vec_issue holds `v_start` until the engine takes it, so `v_start` is
  -- high for an arbitrary number of cycles before anything is running.
  signal act_vop  : natural range 0 to NVOP-1 := 0;
  signal act_port : natural range 0 to NUNIT+NVOP-1 := 0;

  -- ---- the logits egress seam ------------------------------------------
  -- The A adapter is the producer and there are TWO of it (`ga_real` and
  -- `ga_behav`), so the beat interface lives at the architecture level and
  -- whichever branch elaborates drives it.  Exactly one does.
  --
  -- A beat is up to A_ROWS_IF s32 rows with a per-row validity mask, plus the
  -- VOCABULARY index of row 0 of the beat -- the window base already added,
  -- so the drain side never has to know about jobs.
  signal smp_be_we   : std_logic := '0';
  signal smp_be_dat  : std_logic_vector(A_ROWS_IF*32-1 downto 0)
                     := (others => '0');
  signal smp_be_msk  : std_logic_vector(A_ROWS_IF-1 downto 0)
                     := (others => '0');
  signal smp_be_idx  : unsigned(31 downto 0) := (others => '0');
  -- The adapter raises this for the whole of a FLG_TO_SMP job's run window.
  -- Its FALLING edge, once the FIFO is empty, is `smp_done`.
  signal smp_run     : std_logic := '0';
  signal smp_yexp_i  : signed(EXP_W-1 downto 0) := (others => '0');
  -- Driven by the drain side, read by the adapter: a FLG_TO_SMP job does not
  -- report `done` until every logit it produced has been folded, so `u_done`
  -- means "the sampler has seen this job" and not merely "A stopped".
  signal smp_empty   : std_logic := '1';
  signal f_smp_ovf   : std_logic := '0';

  -- ---- sticky seam faults ----------------------------------------------
  -- ONE DRIVER PER ADAPTER, OR-ed HERE.  `f_lost` used to be assigned
  -- directly from `ap`, `bp` and `cp`, so a resolved std_logic carried up to
  -- THREE drivers.  MEASURED 2026-09-02 with a standalone three-driver GHDL
  -- model: when one driver asserts '1' and the other two hold their initial
  -- '0', the resolved value is 'X', NOT '1'.
  --
  -- WHAT THIS CHANGE BUYS, AND WHAT IT DOES NOT.  The attribution control was
  -- run and it is the honest answer: mutant M1 (`bp` reports a lost beat on
  -- every y element) kills `tb_llama_top`, `_real`, `_normw` and `_seq`
  -- IDENTICALLY with and without this split.  It had to, because those rows
  -- check `assert err_lost_beat = '0' severity failure`, and 'X' is not '0'.
  -- So this earns NOTHING in detection and must not be credited with a kill.
  -- It is here for two other reasons:
  --   * the reported VALUE becomes '1' rather than 'X', so a consumer that
  --     tests `= '1'` behaves.  `sim/tb_llama_top_smp.vhd:752` is such a
  --     consumer, but it was never actually broken: that row runs
  --     `B_BEHAV => true` and `C_REAL => false`, so `ga_real` is the only
  --     driver present and the value there was already a clean '1'.  The
  --     fragility was latent, not live.
  --   * multiple drivers on one signal is not synthesisable, so this had to
  --     go before any adapter could be lifted onto the card.
  -- An adapter whose generate branch is absent contributes no driver and its
  -- signal keeps the initial '0', which is exactly what the phantom driver
  -- was pretending to be.
  signal f_lost_a : std_logic := '0';
  signal f_lost_b : std_logic := '0';
  signal f_lost_c : std_logic := '0';
  signal f_lost  : std_logic := '0';
  signal f_gate  : std_logic := '0';
  signal f_stub  : std_logic := '0';
  signal f_ecoll : std_logic := '0';

  -- ---- helpers ---------------------------------------------------------
  function sat_m(v : integer) return signed is
    constant HI : integer := 2**(MANT_W-1) - 1;
    constant LO : integer := -(2**(MANT_W-1));
  begin
    if v > HI then return to_signed(HI, MANT_W); end if;
    if v < LO then return to_signed(LO, MANT_W); end if;
    return to_signed(v, MANT_W);
  end function;

  -- Subsystem A's shape limits, derived from SHAPE so nobody re-derives them.
  -- `n_cols` is the SOURCE width of an A job and `n_rows` the destination
  -- width.  The lm_head step's `n_rows` is the vocabulary shard, which is far
  -- larger than any region -- it is issued with dst = R_NONE and in raw mode,
  -- so `MAXROWS_BFP` (checked only in BFP mode) does not have to cover it and
  -- the y buffer does not have to hold it.
  function amax_cols(sh : shape_t) return positive is
    variable m : positive := sh.hidden;
  begin
    if sh.ffn      > m then m := sh.ffn;      end if;
    if val_dim(sh) > m then m := val_dim(sh); end if;
    if att_q(sh)   > m then m := att_q(sh);   end if;
    return m;
  end function;
  constant A_MAXCOLS : positive := amax_cols(SHAPE);
  constant A_MAXROWS : positive := region_max(SHAPE);

  -- The identity signed-int4 codebook: nibble value v selects cb(v), and the
  -- table makes cb(v) the two's-complement 4-bit integer that v encodes.  The
  -- production codebook is IQ4_NL; this one is chosen so that a wrong nibble
  -- order is a wrong number rather than a differently-scaled right one.
  function cb_int4(i : natural) return integer is
  begin
    if i < 8 then return i; else return i - 16; end if;
  end function;

  -- The synthetic weight of the behavioural A.  A deterministic function of
  -- (row, col, ordinal) only.  It is NOT a model of anything; it exists so
  -- that the residual stream carries a value that DEPENDS on every input and
  -- therefore cannot be right by accident under a skew sweep.
  function wsyn(r, c, o : natural) return integer is
  begin
    return ((r*13 + c*7 + o*29) mod 15) - 7;
  end function;

begin

  -- `bst_*` outputs, from the shadows declared above.
  bst_busy <= bst_busy_i;  bst_done <= bst_done_i;  bst_err <= bst_err_i;
  -- The READ side goes through `gnp`/`gnm` below (NORM_HBM).
  bst_awvalid <= bst_awvalid_i;  bst_awaddr <= bst_awaddr_i;
  bst_awlen <= bst_awlen_i;  bst_awsize <= bst_awsize_i;
  bst_awburst <= bst_awburst_i;  bst_wvalid <= bst_wvalid_i;
  bst_wdata <= bst_wdata_i;  bst_wstrb <= bst_wstrb_i;
  bst_wlast <= bst_wlast_i;  bst_bready <= bst_bready_i;

  gnp : if not NORM_HBM generate
    bst_arvalid <= bst_arvalid_i;  bst_araddr <= bst_araddr_i;
    bst_arlen <= bst_arlen_i;  bst_arsize <= bst_arsize_i;
    bst_arburst <= bst_arburst_i;  bst_rready <= bst_rready_i;
    sst_arready <= bst_arready;  sst_rvalid <= bst_rvalid;
  end generate;

  -- THE `bst_*` READ MUX, NORM_HBM only.  Two read masters share the channel:
  -- the GDN state store and the norm gain fetch (`gvr.gwh`).  The norm takes
  -- it only when the store has NO read burst outstanding and no ARVALID up,
  -- and holds it until its own last burst's RLAST; while it owns the channel
  -- the store sees ARREADY and RVALID low, which AXI lets a master wait on
  -- indefinitely.  RDATA/RLAST/RRESP are shared wires; only the VALID/READY
  -- pair is steered.  The WRITE side is the store's alone and is not touched.
  -- By dependency a norm and a B job never overlap (the norm's source is the
  -- residual the B job's block produced), so in a correct program the mux
  -- never makes either wait; it is here so that property is the hardware's
  -- and not the program's.  The card's `bc_port_grant` requests on
  -- `bst_arvalid` and counts outstanding bursts itself, so nothing outside
  -- this file changes.
  gnm : if NORM_HBM and not B_CLK_SPLIT generate
    signal own  : std_logic := '0';
    signal sout : natural range 0 to 255 := 0;   -- store reads outstanding
  begin
    nf_own      <= own;
    bst_arvalid <= nf_arvalid when own = '1' else bst_arvalid_i;
    bst_araddr  <= nf_araddr  when own = '1' else bst_araddr_i;
    bst_arlen   <= nf_arlen   when own = '1' else bst_arlen_i;
    bst_arsize  <= "101"      when own = '1' else bst_arsize_i;  -- 32 B
    bst_arburst <= "01"       when own = '1' else bst_arburst_i; -- INCR
    bst_rready  <= nf_rready  when own = '1' else bst_rready_i;
    sst_arready <= bst_arready and not own;
    sst_rvalid  <= bst_rvalid  and not own;
    nf_arready  <= bst_arready and own;
    nf_rvalid   <= bst_rvalid  and own;

    p_own : process(clk) is
      variable n : integer;
    begin
      if rising_edge(clk) then
        if rst = '1' then
          own  <= '0';
          sout <= 0;
        else
          n := sout;
          if bst_arvalid_i = '1' and sst_arready = '1' then n := n + 1; end if;
          if sst_rvalid = '1' and bst_rready_i = '1' and bst_rlast = '1' then
            n := n - 1;
          end if;
          sout <= n;
          -- Take: the store is quiet NOW (no burst owed, no address up), so
          -- no store handshake can complete on this edge.  Give back: the
          -- norm has issued and received everything (`nf_want` falls only
          -- then), so no norm burst is owed either.
          if own = '0' and nf_want = '1' and sout = 0 and bst_arvalid_i = '0' then
            own <= '1';
          elsif own = '1' and nf_want = '0' then
            own <= '0';
          end if;
          assert not (own = '1' and sout /= 0)
            report "llama_top: the norm gain fetch owns bst_* while the state "
                 & "store still has a read burst outstanding.  Its data beats "
                 & "would be delivered to the norm."
            severity failure;
        end if;
      end if;
    end process;
  end generate;

  -- N2 (B_BG_MOVE): unit B's background error into D's token-end drain.  It is the same
  -- level unit B's adapter drives on u_err(U_B) under the lever (the store's sticky error and
  -- the token-boundary hazard flag); D reads it there at a B job's done and here at the drain.
  b_bg_err <= u_err(U_B) when B_BG_MOVE else '0';

  -- The R channel's data for the norm gain fetch, B_CLK_SPLIT false: the port itself.
  gnfr : if not B_CLK_SPLIT generate
    nf_rdata <= bst_rdata;
    nf_rlast <= bst_rlast;
    nf_rresp <= bst_rresp;
  end generate;

  -- `gnm` UNDER B_CLK_SPLIT (plan 2026-11-23-b-lanes-nwide Task 15, R18).  The same mux
  -- and the same owed-burst counter, on `b_aclk`, where the store's read master now is.
  -- The norm gain fetch stays on `clk` and reaches this mux through rtl/b_nfx.vhd (an AR
  -- and an R async_fifo, want/own through two flops).  One addition: the norm gives the
  -- channel back only once ITS bursts are retired here as well (`nout`), because `want`
  -- reaches this side two flops late and a fetch restarted inside that window could
  -- otherwise have an AR issued under the old ownership.
  gnmx : if NORM_HBM and B_CLK_SPLIT generate
    signal own  : std_logic := '0';
    signal sout : natural range 0 to 255 := 0;   -- store reads outstanding
    signal nout : natural range 0 to 255 := 0;   -- norm reads outstanding
    signal xarst : std_logic;
    signal x_arvalid, x_arready, x_rvalid, x_rready, x_want : std_logic;
    signal x_araddr : std_logic_vector(32 downto 0);
    signal x_arlen  : std_logic_vector(7 downto 0);
  begin
    u_nfx : entity work.b_nfx
      port map(
        clk => clk, rst => rst,
        nf_arvalid => nf_arvalid, nf_araddr => nf_araddr, nf_arlen => nf_arlen,
        nf_arready => nf_arready,
        nf_rvalid => nf_rvalid, nf_rready => nf_rready, nf_rdata => nf_rdata,
        nf_rlast => nf_rlast, nf_rresp => nf_rresp,
        nf_want => nf_want, nf_own => nf_own,
        aclk => b_aclk, arst => xarst,
        x_arvalid => x_arvalid, x_araddr => x_araddr, x_arlen => x_arlen,
        x_arready => x_arready,
        x_rvalid => x_rvalid, x_rready => x_rready, x_rdata => bst_rdata,
        x_rlast => bst_rlast, x_rresp => bst_rresp,
        x_want => x_want, x_own => own);

    bst_arvalid <= x_arvalid when own = '1' else bst_arvalid_i;
    bst_araddr  <= x_araddr  when own = '1' else bst_araddr_i;
    bst_arlen   <= x_arlen   when own = '1' else bst_arlen_i;
    bst_arsize  <= "101"     when own = '1' else bst_arsize_i;  -- 32 B
    bst_arburst <= "01"      when own = '1' else bst_arburst_i; -- INCR
    bst_rready  <= x_rready  when own = '1' else bst_rready_i;
    sst_arready <= bst_arready and not own;
    sst_rvalid  <= bst_rvalid  and not own;
    x_arready   <= bst_arready and own;
    x_rvalid    <= bst_rvalid  and own;

    -- N2 (B_BG_MOVE): the store's movers yield the read channel while the norm wants it.
    -- `x_want` is already on b_aclk (b_nfx's synchroniser) and falls once the fetch is
    -- done, so it is the hold itself: no hysteresis, no new crossing.  The read side only:
    -- the channel is AR/R, and the save (write-only) does not block the norm.
    gbgh : if B_BG_MOVE generate
      bst_ar_hold <= x_want;
    end generate;

    p_own : process(b_aclk) is
      variable n, m : integer;
    begin
      if rising_edge(b_aclk) then
        if xarst = '1' then
          own  <= '0';
          sout <= 0;
          nout <= 0;
        else
          n := sout;
          if bst_arvalid_i = '1' and sst_arready = '1' then n := n + 1; end if;
          if sst_rvalid = '1' and bst_rready_i = '1' and bst_rlast = '1' then
            n := n - 1;
          end if;
          sout <= n;
          m := nout;
          if x_arvalid = '1' and x_arready = '1' then m := m + 1; end if;
          if x_rvalid = '1' and x_rready = '1' and bst_rlast = '1' then m := m - 1; end if;
          nout <= m;
          if own = '0' and x_want = '1' and sout = 0 and bst_arvalid_i = '0' then
            own <= '1';
          elsif own = '1' and x_want = '0' and nout = 0 then
            own <= '0';
          end if;
          assert not (own = '1' and sout /= 0)
            report "llama_top: the norm gain fetch owns bst_* while the state "
                 & "store still has a read burst outstanding.  Its data beats "
                 & "would be delivered to the norm."
            severity failure;
        end if;
      end if;
    end process;
  end generate;

  -- ======================================================================
  -- THE BANNERS.  Printed once, at time zero, at severity note, so that no
  -- run of this top level can be mistaken for inference.
  -- ======================================================================
  banner : process is
    -- THE ATTENTION LINE HAS TO AGREE WITH `C_REAL`, and it did not.  It was
    -- printed unconditionally, including in the runs where the real
    -- `attn_block` is instantiated -- and the two `gcr` reports below it
    -- ("llama_top: unit C is the REAL attn_block", grep for that string)
    -- said the opposite, so the same log stated both.  A banner whose job is
    -- to stop a run being mistaken for inference cannot itself be wrong
    -- about which units are real.
    function c_line return string is
    begin
      if C_REAL then
        return " * unit C is the REAL attn_block.  KV cache is AXI : "
             & boolean'image(C_KV_AXI) & LF
             & "   Its OUTPUT still has no value oracle at this level;" & LF
             & "   see the C report below for what that does and does not"
             & LF & "   establish.";
      else
        return " * ATTENTION IS A STUB.  Unit C returns a documented," & LF
             & "   obviously-wrong, well-formed pattern.  attn_lane_skel" & LF
             & "   is a pricing skeleton and computes nothing.  Any block"
             & LF
             & "   at an attention position produces a MEANINGLESS value"
             & LF
             & "   and every later block inherits it through the residual.";
      end if;
    end function;
  begin
    if SHOUT then
      report LF
        & "==========================================================" & LF
        & " llama_top: THIS DOES NOT PERFORM INFERENCE YET." & LF
        & "==========================================================" & LF
        & c_line & LF
        & " * unit A behavioural : " & boolean'image(A_BEHAV) & LF
        & " * unit B behavioural : " & boolean'image(B_BEHAV) & LF
        & " * the D-vec norm is the REAL rmsnorm_bf_mem : "
        & boolean'image(NORM_REAL) & LF
        & " * the D-vec swiglu is the REAL swiglu_mem : "
        & boolean'image(SWG_REAL) & LF
        & " * the region file is a flat behavioural array." & LF
        & " * no weights are fetched: the descriptor base array past" & LF
        & "   the header is range-checked and not read." & LF
        & " What IS real: the schedule, the region locks, the" & LF
        & " exponent path, the residual add, and every handshake." & LF
        & "=========================================================="
        severity note;
    end if;
    wait;
  end process;

  -- ======================================================================
  -- REGION FILE
  -- ======================================================================
  -- Element port mux.  One-hot by construction; the assertion says so.
  act_port <= act_unit when act_unit /= U_V else NUNIT + act_vop;

  -- ----------------------------------------------------------------------
  -- THE GROUP WRITE MUX.  Same rule as `elmux`: selected by `act_unit`,
  -- which is latched at `job_issue` and held for the whole job, so the
  -- selection cannot move underneath a writer mid-operation.  A and V are the
  -- only clients and D issues one unit at a time (`cur_unit` in
  -- `seq_desc_fetch` is a scalar).
  --
  -- THE `A_DRAIN_WIDE and` TERM IS DELIBERATE AND IS NOT DEAD LOGIC.  With
  -- the generic false this process reduces to four wires plus
  -- `wg_reg <= v_reg_d`, which is textually what the file did before the mux
  -- existed -- so the FALSE configuration is identical by construction rather
  -- than by an argument about when `aw_we` can be high.  It also means the
  -- card builds in flight are unaffected whether or not they read this tree.
  -- ----------------------------------------------------------------------
  -- THE SwiGLU ADAPTER IS THE THIRD CLIENT (LEVER L2, TRACK GSRWIDE).  It
  -- is selected on `act_unit = U_V and act_vop = V_SWG`, which is the SAME
  -- pair `act_port` uses for the element mux and not a new rule: `act_vop`
  -- is latched at `v_taken`, the engine's own accept instant, and `gsr`
  -- registers its `tk` so `v_taken` is high in the cycle AFTER the accept
  -- edge -- the same edge on which its first group request is registered.
  -- Selecting on `act_unit` alone would hand the port to `gsr` for the
  -- whole of every D-vec op including the residual, so the rule is part of
  -- the lever and not decoration; `greq` below is armed on exactly that.
  --
  -- `wg_reg` IS `v_reg_d` IN BOTH NON-A ARMS, and that is not an oversight:
  -- `seq_vec_res` and `gsr` both write the D-vec DESTINATION region, which
  -- is what `v_reg_d` names.  Only unit A writes a region `v_reg_d` does not
  -- name, which is why TRACK WIDEDRAIN had to introduce `wg_reg` at all.
  wgmux : process(act_unit, act_vop, aw_we, aw_reg, aw_addr, aw_be, aw_data, tp_g_rx,
                  vw_we, vw_addr, vw_be, vw_data, v_reg_d,
                  sw_we, sw_addr, sw_be, sw_data,
                  nrw_we, nrw_addr, nrw_be, nrw_data,
                  bgw_we, bgw_reg, bgw_addr, bgw_be, bgw_data,
                  cgw_we, cgw_reg, cgw_addr, cgw_be, cgw_data) is
  begin
    if A_DRAIN_WIDE and act_unit = U_A then
      -- TP_RES3: an RX job's group writes go to the RX buffer (`gtp`), not the region file.
      w_we   <= aw_we and not tp_g_rx;
      wg_reg <= aw_reg;
      w_addr <= aw_addr;
      w_be   <= aw_be;
      w_data <= aw_data;
    elsif SWG_WIDE and act_unit = U_V and act_vop = V_SWG then
      w_we   <= sw_we;
      wg_reg <= v_reg_d;
      w_addr <= sw_addr;
      w_be   <= sw_be;
      w_data <= sw_data;
    -- THE NORM ADAPTER, FOURTH CLIENT (NORM_WIDE, plan 2026-12-02-jc-norm-wide Task 7).
    -- Selected on the same (act_unit, act_vop) pair as the SwiGLU arm, so the residual
    -- keeps the port on its own ops; `gvr` writes the D-vec destination, `v_reg_d`.
    elsif NORM_WIDE and act_unit = U_V and act_vop = V_NORM then
      w_we   <= nrw_we;
      wg_reg <= v_reg_d;
      w_addr <= nrw_addr;
      w_be   <= nrw_be;
      w_data <= nrw_data;
    -- N1: unit B's y drain and unit C's (B_GRP_WIDE, C_GRP_WIDE).  Selected on `act_unit`
    -- alone, A's rule: each owns the port for its whole job, and each names its own
    -- destination region (the job's dst), which is not `v_reg_d`.
    elsif B_GRP_WIDE and act_unit = U_B then
      w_we   <= bgw_we;
      wg_reg <= bgw_reg;
      w_addr <= bgw_addr;
      w_be   <= bgw_be;
      w_data <= bgw_data;
    elsif C_GRP_WIDE and act_unit = U_C then
      w_we   <= cgw_we;
      wg_reg <= cgw_reg;
      w_addr <= cgw_addr;
      w_be   <= cgw_be;
      w_data <= cgw_data;
    else
      w_we   <= vw_we;
      wg_reg <= v_reg_d;
      w_addr <= vw_addr;
      w_be   <= vw_be;
      w_data <= vw_data;
    end if;
  end process;

  -- ----------------------------------------------------------------------
  -- THE GROUP READ MUX.  Until lever L2 the group READ port had exactly one
  -- client, `seq_vec_res`, and `r_en`/`r_addr` were its output ports wired
  -- straight through.  Same selection rule as `wgmux`, and with SWG_WIDE
  -- false this process reduces to two wires -- textually what the file had.
  -- ----------------------------------------------------------------------
  rgmux : process(act_unit, act_vop, swr_en, swr_addr, vrd_en, vrd_addr,
                  ar_en, ar_addr, nrr_en, nrr_addr, bgr_en, bgr_addr, cgr_en, cgr_addr) is
  begin
    if A_X_WIDE and act_unit = U_A then
      r_en   <= ar_en;
      r_addr <= ar_addr;
    elsif SWG_WIDE and act_unit = U_V and act_vop = V_SWG then
      r_en   <= swr_en;
      r_addr <= swr_addr;
    elsif NORM_WIDE and act_unit = U_V and act_vop = V_NORM then
      r_en   <= nrr_en;
      r_addr <= nrr_addr;
    elsif B_GRP_WIDE and act_unit = U_B then
      r_en   <= bgr_en;
      r_addr <= bgr_addr;
    elsif C_GRP_WIDE and act_unit = U_C then
      r_en   <= cgr_en;
      r_addr <= cgr_addr;
    else
      r_en   <= vrd_en;
      r_addr <= vrd_addr;
    end if;
  end process;

  -- THE GROUP READ PORT'S OPERAND REGIONS (N1).  Same selection rule as `rgmux`'s B and C
  -- arms; `v_reg_a`/`v_reg_b` otherwise, which is what `memp` read before this existed.
  rgreg : process(act_unit, v_reg_a, v_reg_b, bgr_rega, bgr_regb, cgr_rega, cgr_regb) is
  begin
    if B_GRP_WIDE and act_unit = U_B then
      rg_rega <= bgr_rega;
      rg_regb <= bgr_regb;
    elsif C_GRP_WIDE and act_unit = U_C then
      rg_rega <= cgr_rega;
      rg_regb <= cgr_regb;
    else
      rg_rega <= v_reg_a;
      rg_regb <= v_reg_b;
    end if;
  end process;

  -- ----------------------------------------------------------------------
  -- THE GROUP PORTS' ONE-HOT / REQUEST-HONOURED CHECK.  TRACK GSRWIDE.
  --
  -- WHY THIS EXISTS, and it is the L2 analogue of the `wr_region <= wg_reg`
  -- hunk TRACK WIDEDRAIN's section 10.2(iii) found by accident.  The
  -- ELEMENT ports have `onehot` above: it watches `uw_en` across every
  -- client and fires when a unit that is not `act_port` drives it.  THE
  -- GROUP PORTS HAVE NEVER HAD AN EQUIVALENT, because for a year they had
  -- one client and for one day they had two that cannot both be active.
  -- With three, the failure mode is no longer two drivers on one wire -- a
  -- mux structurally prevents that -- it is a client raising a request that
  -- the mux is not pointing at, which is a write or a read SILENTLY
  -- DROPPED.  `onehot` is the shape of the check and `elmux` is the shape
  -- of the hazard; this is both, for the ports that had neither.
  --
  -- TWO PROPERTIES, both clocked so Vivado ignores them in synthesis:
  --   (a) at most one client requests the group write port in a cycle;
  --   (b) a client that requests EITHER group port is the one the mux
  --       selects.  (b) implies (a) and is stated separately because (b)
  --       names WHICH client was dropped and (a) does not;
  --   (c) THE PORT CARRIES WHOEVER ASKED.
  --
  -- (c) WAS ADDED AFTER (a) AND (b) WERE MEASURED TO HAVE NO TEETH AGAINST
  -- THE DEFECT THEY WERE WRITTEN FOR.  (a) and (b) compare each client's
  -- request against `greq`'s OWN COPY of the selection rule, and a defect
  -- IN THE MUX leaves that copy intact and correct -- so the process stays
  -- silent while the mux hands the port to the wrong client.  MEASURED
  -- 2026-09-20 by `sim/mutate_swg_wide.sh`: `M9_wmux_sel` and
  -- `M10_rmux_sel` both drop `act_vop` from a mux selector, and with (a)
  -- and (b) alone BOTH were killed by `tb_llama_top`'s P4 ("R_X is
  -- unchanged after a whole token") and their `_G` controls, with `greq`
  -- disabled whole, gave the IDENTICAL kill.  A check credited with a kill
  -- an existing property would have made anyway is not worth its
  -- maintenance.
  --
  -- (c) reads the mux OUTPUT and carries no copy of the rule at all: it
  -- names the one client that is requesting and asserts that the port is
  -- carrying that client's beat.  A mux that honours the wrong client fails
  -- it whatever the rule says, which is the property that was wanted.
  -- ----------------------------------------------------------------------
  greq : process(clk) is
    variable nw : natural;
    variable a_sel, s_sel, ar_sel, n_sel, b_sel, c_sel : boolean;
  begin
    if rising_edge(clk) then
      a_sel := A_DRAIN_WIDE and act_unit = U_A;
      b_sel := B_GRP_WIDE and act_unit = U_B;
      c_sel := C_GRP_WIDE and act_unit = U_C;
      ar_sel := A_X_WIDE and act_unit = U_A;
      assert not (ar_en = '1' and not ar_sel)
        report "llama_top: unit A requested the group READ port while the mux was "
             & "pointing elsewhere.  A's x copy reads another client's address."
        severity failure;
      s_sel := SWG_WIDE and act_unit = U_V and act_vop = V_SWG;
      n_sel := NORM_WIDE and act_unit = U_V and act_vop = V_NORM;
      nw := 0;
      if aw_we = '1' then nw := nw + 1; end if;
      if vw_we = '1' then nw := nw + 1; end if;
      if sw_we = '1' then nw := nw + 1; end if;
      if nrw_we = '1' then nw := nw + 1; end if;
      if bgw_we = '1' then nw := nw + 1; end if;
      if cgw_we = '1' then nw := nw + 1; end if;
      assert nw <= 1
        report "llama_top: two clients requested the group WRITE port in "
             & "the same cycle.  The mux honours one of them and the other "
             & "write is lost with no error anywhere downstream."
        severity failure;
      assert not (aw_we = '1' and not a_sel)
        report "llama_top: unit A requested the group WRITE port while the "
             & "mux was pointing elsewhere.  A's drain beat was DROPPED."
        severity failure;
      assert not (sw_we = '1' and not s_sel)
        report "llama_top: the SwiGLU adapter requested the group WRITE "
             & "port while the mux was pointing elsewhere.  Its write-back "
             & "beat was DROPPED."
        severity failure;
      assert not (nrw_we = '1' and not n_sel)
        report "llama_top: the norm adapter requested the group WRITE port "
             & "while the mux was pointing elsewhere.  Its write-back beat "
             & "was DROPPED."
        severity failure;
      assert not (nrr_en = '1' and not n_sel)
        report "llama_top: the norm adapter requested the group READ port "
             & "while the mux was pointing elsewhere.  It will consume "
             & "whatever the other client's address returned."
        severity failure;
      assert not (vrd_en = '1' and n_sel)
        report "llama_top: seq_vec_res requested the group READ port while "
             & "the mux was pointing at the norm adapter."
        severity failure;
      assert not ((bgw_we = '1' or bgr_en = '1') and not b_sel)
        report "llama_top: unit B requested a group port while the mux was pointing "
             & "elsewhere.  Its beat was DROPPED or its read consumes another's address."
        severity failure;
      assert not ((cgw_we = '1' or cgr_en = '1') and not c_sel)
        report "llama_top: unit C requested a group port while the mux was pointing "
             & "elsewhere.  Its beat was DROPPED or its read consumes another's address."
        severity failure;
      assert not (vrd_en = '1' and (b_sel or c_sel))
        report "llama_top: seq_vec_res requested the group READ port while the mux was "
             & "pointing at unit B or C."
        severity failure;
      assert not (vw_we = '1' and (a_sel or s_sel or n_sel or b_sel or c_sel))
        report "llama_top: seq_vec_res requested the group WRITE port while "
             & "the mux was pointing at another client.  A residual beat "
             & "was DROPPED, and the residual is the block spine."
        severity failure;
      assert not (swr_en = '1' and not s_sel)
        report "llama_top: the SwiGLU adapter requested the group READ port "
             & "while the mux was pointing elsewhere.  It will consume "
             & "whatever the other client's address returned."
        severity failure;
      assert not (vrd_en = '1' and s_sel)
        report "llama_top: seq_vec_res requested the group READ port while "
             & "the mux was pointing at the SwiGLU adapter."
        severity failure;
      assert not (vrd_en = '1' and ar_sel)
        report "llama_top: seq_vec_res requested the group READ port while "
             & "the mux was pointing at unit A's x copy (A_X_WIDE).  It will "
             & "consume whatever A's address returned."
        severity failure;

      -- (c).  Gated on `rst` because a client's outputs are 'U' before its
      -- own reset releases them, and `w_we = '0'` is FALSE on 'U'; the
      -- negative arms are written `/= '1'` for the same reason.
      if rst = '0' then
        if aw_we = '1' then
          assert w_we = '1' and wg_reg = aw_reg and w_addr = aw_addr
                 and w_be = aw_be and w_data = aw_data
            report "llama_top: unit A was the only client requesting the "
                 & "group WRITE port and the port is not carrying its beat.  "
                 & "The mux honoured somebody else."
            severity failure;
        elsif sw_we = '1' then
          assert w_we = '1' and wg_reg = v_reg_d and w_addr = sw_addr
                 and w_be = sw_be and w_data = sw_data
            report "llama_top: the SwiGLU adapter was the only client "
                 & "requesting the group WRITE port and the port is not "
                 & "carrying its beat.  The mux honoured somebody else."
            severity failure;
        elsif bgw_we = '1' then
          assert w_we = '1' and wg_reg = bgw_reg and w_addr = bgw_addr
                 and w_be = bgw_be and w_data = bgw_data
            report "llama_top: unit B was the only client requesting the group WRITE "
                 & "port and the port is not carrying its beat."
            severity failure;
        elsif cgw_we = '1' then
          assert w_we = '1' and wg_reg = cgw_reg and w_addr = cgw_addr
                 and w_be = cgw_be and w_data = cgw_data
            report "llama_top: unit C was the only client requesting the group WRITE "
                 & "port and the port is not carrying its beat."
            severity failure;
        elsif nrw_we = '1' then
          assert w_we = '1' and wg_reg = v_reg_d and w_addr = nrw_addr
                 and w_be = nrw_be and w_data = nrw_data
            report "llama_top: the norm adapter was the only client "
                 & "requesting the group WRITE port and the port is not "
                 & "carrying its beat.  The mux honoured somebody else."
            severity failure;
        elsif vw_we = '1' then
          assert w_we = '1' and wg_reg = v_reg_d and w_addr = vw_addr
                 and w_be = vw_be and w_data = vw_data
            report "llama_top: seq_vec_res was the only client requesting "
                 & "the group WRITE port and the port is not carrying its "
                 & "beat.  The mux honoured somebody else."
            severity failure;
        else
          assert w_we /= '1'
            report "llama_top: the group WRITE port fired with no client "
                 & "requesting it."
            severity failure;
        end if;

        if ar_en = '1' then
          assert r_en = '1' and r_addr = ar_addr
            report "llama_top: unit A was the only client requesting the group "
                 & "READ port and the port is not carrying its address."
            severity failure;
        elsif swr_en = '1' then
          assert r_en = '1' and r_addr = swr_addr
            report "llama_top: the SwiGLU adapter was the only client "
                 & "requesting the group READ port and the port is not "
                 & "carrying its address."
            severity failure;
        elsif bgr_en = '1' then
          -- the address AND both operand regions: a read of the right group in the wrong
          -- region is the same dropped request in another shape
          assert r_en = '1' and r_addr = bgr_addr
                 and rg_rega = bgr_rega and rg_regb = bgr_regb
            report "llama_top: unit B was the only client requesting the group READ port "
                 & "and the port is not carrying its address and regions."
            severity failure;
        elsif cgr_en = '1' then
          assert r_en = '1' and r_addr = cgr_addr
                 and rg_rega = cgr_rega and rg_regb = cgr_regb
            report "llama_top: unit C was the only client requesting the group READ port "
                 & "and the port is not carrying its address and regions."
            severity failure;
        elsif nrr_en = '1' then
          assert r_en = '1' and r_addr = nrr_addr
            report "llama_top: the norm adapter was the only client "
                 & "requesting the group READ port and the port is not "
                 & "carrying its address."
            severity failure;
        elsif vrd_en = '1' then
          assert r_en = '1' and r_addr = vrd_addr
            report "llama_top: seq_vec_res was the only client requesting "
                 & "the group READ port and the port is not carrying its "
                 & "address."
            severity failure;
        else
          assert r_en /= '1'
            report "llama_top: the group READ port fired with no client "
                 & "requesting it."
            severity failure;
        end if;
      end if;
    end if;
  end process;

  elmux : process(ur_en, ur_reg, ur_addr, uw_en, uw_reg, uw_addr, uw_data,
                  act_port, hw_we, hw_reg, hw_addr, hw_data, hr_reg, hr_addr,
                  tp_el_rx) is
  begin
    -- THE HOST WINDOW RIDES THE ELEMENT READ PORT WHEN NO UNIT WANTS IT.  A
    -- unit's request always wins the cycle; on every other cycle the port
    -- reads (hr_reg, hr_addr) so el_rdata tracks the host's address one
    -- cycle behind, which is the window the card's seam samples after
    -- tok_done, when no unit is running.  This replaces a second copy of the
    -- region (the shadow, withdrawn 2026-09-23: synthesis tied the real
    -- bank's write enables to ground next to it).  No unit samples el_rdata
    -- without having requested the read the cycle before, so the extra reads
    -- are invisible to the engine.
    if ur_en(act_port) = '1' then
      el_ren   <= '1';
      el_reg   <= ur_reg(act_port);
      el_addr  <= ur_addr(act_port);
    else
      el_ren   <= '1';
      el_reg   <= hr_reg;
      el_addr  <= hr_addr;
    end if;
    if hw_we = '1' then
      el_we    <= '1';
      el_wreg  <= hw_reg;
      el_waddr <= hw_addr;
      el_wdata <= hw_data;
    elsif TP_RES3 and (tp_el_rx = '1' or uw_reg(act_port) >= NREGION) then
      -- (the second term is the same steer evaluated HERE: `tp_el_rx` is a concurrent signal
      -- one delta behind uw_reg, and MEASURED 2026-12-03 that one delta was enough for GHDL to
      -- stop on el_wreg's range when uw_reg(U_A) became 127)
      -- TP_RES3: an RX job's element write goes to the RX buffer (`gtp`), never to the
      -- region file or the lock, and a stale region code past the file (127, held in
      -- uw_reg after an RX job) must not reach el_wreg's range.
      el_we    <= '0';
      el_wreg  <= 0;
      el_waddr <= uw_addr(act_port);
      el_wdata <= uw_data(act_port);
    else
      el_we    <= uw_en(act_port);
      el_wreg  <= uw_reg(act_port);
      el_waddr <= uw_addr(act_port);
      el_wdata <= uw_data(act_port);
    end if;
  end process;

  -- hr_win_q: el_rdata belongs to the host window this cycle.
  hrwin : process(clk) is
  begin
    if rising_edge(clk) then
      if ur_en(act_port) = '1' then hr_win_q <= '0'; else hr_win_q <= '1'; end if;
    end if;
  end process;

  -- A unit that drives a port it does not own is a silent cross-region write,
  -- which is the worst failure this file can have: it corrupts the residual
  -- stream and every later block inherits it.  Checked every cycle.
  onehot : process(clk) is
    variable n : natural;
  begin
    if rising_edge(clk) then
      n := 0;
      for u in 0 to NPORT-1 loop
        if uw_en(u) = '1' and u /= act_port then n := n + 1; end if;
      end loop;
      assert n = 0
        report "llama_top: a unit that is not the active unit drove the "
             & "region write port.  This is a cross-region write."
        severity failure;
    end if;
  end process;

  -- CAN THE SCALAR WRITE AND THE D-VEC LANE WRITE COINCIDE?
  --
  -- `wr_region` below PICKS ONE of them ("wr_region <= v_reg_d when w_we = '1'
  -- else ..."), and `memp` performs BOTH writes regardless, because they are
  -- separate `if` arms.
  --
  -- CORRECTION 2026-09-04, appended rather than edited because the first
  -- version of this comment was committed and is WRONG IN THE OTHER
  -- DIRECTION.  It said a coincident scalar write reaches the region file
  -- "unpoliced by the lock".  That is not the hazard: `gatechk` reads
  --
  --     elsif wr_we = '1' and wr_gate /= '1' and hw_we = '0'
  --
  -- so a HOST write is DELIBERATELY exempt from the lock check, always, not
  -- only when it collides.  Nothing was ever policing it.
  --
  -- The real hazard runs the opposite way: when `hw_we` and `w_we` are high
  -- together, that `hw_we = '0'` term makes the whole check FALSE for the
  -- cycle, so a D-VEC WRITE THAT IS GENUINELY OUTSIDE ITS LOCK WINDOW IS NOT
  -- FLAGGED.  A host write MASKS a D-vec lock violation, and `wr_region`
  -- naming the D-vec region is then reported to nobody.  That is a
  -- detection hole in the guard, not an unpoliced write.
  --
  -- The exclusivity was ASSUMED and never checked.  It is not obviously true:
  -- `el_we` takes `hw_we`, the HOST write window, in preference to any unit,
  -- and a host write is not sequenced by D at all.
  --
  -- It also decides how the region file is banked for synthesis: one write
  -- port per bank or two, i.e. 74.7 tiles or 149.3 of 672.  See
  -- docs/2026-09-04_region-file-for-synthesis.md.
  --
  -- Same shape as `onehot` above: a clocked assert, which Vivado ignores in
  -- synthesis, so it costs nothing in hardware.
  --
  -- MEASURED 2026-09-04, and THE ANSWER IS NOT "IT CANNOT HAPPEN".  Across
  -- all eight llama_top gate rows this never fires, but that is vacuous:
  -- instrumenting `tb_llama_top_real` gave
  --
  --   hw_we=128  w_we=128  el_we=8959  both=0  hw_while_busy=0
  --
  -- so the bench does drive the host write window 128 times -- and NOT ONCE
  -- while the machine is busy.  Every host write happens before `go`.  The
  -- interesting case is therefore UNTESTED rather than impossible, and
  -- nothing in this file prevents it: `el_we` takes `hw_we` in preference to
  -- any unit (see `elmux`), and a host write is not sequenced by D at all.
  --
  -- The check itself IS armed.  Teeth: weakening the condition to
  -- `w_we = '1'`, which is reached 128 times, fires it at 5.09 ns. So a green
  -- run means the condition was not reached, not that the assert is dead.
  --
  -- CONSEQUENCE FOR SYNTHESIS: the exclusivity is a HOST USAGE CONVENTION,
  -- not a property of this design, so the banked region file must budget TWO
  -- write ports per bank (149.3 tiles of 672) and not one (74.7).  Halving it
  -- requires the RTL to ENFORCE the convention -- refusing or stalling a host
  -- write while `busy` -- which is a contract change, not a refactor.
  -- See docs/2026-09-04_region-file-for-synthesis.md.
  wcollide : process(clk) is
  begin
    if rising_edge(clk) then
      assert not (w_we = '1' and el_we = '1')
        report "llama_top: a D-vec lane write and a scalar region write in "
             & "the SAME cycle.  wr_region reports only the D-vec region, so "
             & "the scalar write reaches the region file unpoliced by the "
             & "lock."
        severity failure;
    end if;
  end process;

  memp : process(clk) is
    variable a : natural;
  begin
    if rising_edge(clk) then
      -- write-first, so an in-place overtake is visible rather than hidden
      if el_we = '1' then
        mem(el_wreg*REGMAX + el_waddr) <= el_wdata;
      end if;
      if w_we = '1' then
        for i in 0 to LANES-1 loop
          if w_be(i) = '1' then
            -- `wg_reg`, not `v_reg_d`: the group port has two clients now and
            -- only the mux knows which one owns this cycle.  Identical while
            -- A_DRAIN_WIDE is false, where `wg_reg` IS `v_reg_d`.
            a := to_integer(unsigned(wg_reg(6 downto 0)))*REGMAX
                 + to_integer(w_addr)*LANES + i;
            if a < NREGION*REGMAX then
              mem(a) <= signed(w_data((i+1)*MANT_W-1 downto i*MANT_W));
            end if;
          end if;
        end loop;
      end if;

      if el_ren = '1' then
        el_rdata <= mem(el_reg*REGMAX + el_addr);
      end if;

      -- The D-vec group read: ONE address, TWO operand regions.
      if r_en = '1' then
        for i in 0 to LANES-1 loop
          a := to_integer(unsigned(rg_rega(6 downto 0)))*REGMAX
               + to_integer(r_addr)*LANES + i;
          if a < NREGION*REGMAX then
            x_rdata((i+1)*MANT_W-1 downto i*MANT_W) <= std_logic_vector(mem(a));
          else
            x_rdata((i+1)*MANT_W-1 downto i*MANT_W) <= (others => '0');
          end if;
          a := to_integer(unsigned(rg_regb(6 downto 0)))*REGMAX
               + to_integer(r_addr)*LANES + i;
          if a < NREGION*REGMAX then
            e_rdata((i+1)*MANT_W-1 downto i*MANT_W) <= std_logic_vector(mem(a));
          else
            e_rdata((i+1)*MANT_W-1 downto i*MANT_W) <= (others => '0');
          end if;
        end loop;
      end if;
    end if;
  end process;

  hr_data <= resize(c_dbg_data, MANT_W) when C_DBG_WIN and c_dbg_hit = '1' else mem(hr_reg*REGMAX + hr_addr);
  -- (ONE assignment, not a mux after an intermediate signal: sim/tb_llama_top.vhd's TP check
  -- reads hr_data exactly three deltas after moving its address, and an intermediate signal
  -- is a fourth.  MEASURED 2026-12-08: tb_llama_top_tp / _pair3 / _rxrace failed on it.)

  -- THE C HANG WORD (C_DBG_WIN, rtl/attn_block.vhd (entity c_hang_tap)): ten R_X addresses past the residual
  -- stream answer from the tap.  R_X holds SHAPE.hidden elements, so they are never data;
  -- bad_c_dbg_win refuses a shape where they would not fit in REGMAX.
  g_cdbg : if C_DBG_WIN generate
    constant bad_c_dbg_win : natural := REGMAX - (SHAPE.hidden + 10);
  begin
    c_dbg_on <= '1' when hr_reg = R_X else '0';
    u_chang : entity work.c_hang_tap
      generic map(BASE => SHAPE.hidden)
      port map(clk => clk, a_in => c_dbg_a, k_in => c_dbg_k,
               win_on => c_dbg_on, addr => hr_addr,
               hit => c_dbg_hit, data => c_dbg_data);
  end generate;

  -- ======================================================================
  -- SUBSYSTEM D.  Three real units.  This port map is lifted from
  -- sim/tb_seq_vec_seam.vhd:510-627, which is the only place these three had
  -- ever been connected, and it is the authoritative reference for it.
  -- ======================================================================
  d_ren <= d_ren_i;
  busy  <= busy_i;
  err   <= err_i;
  -- (jccard_tp3h) the TP wait and the TP flush (signal comment above)
  tp_wait <= '1' when (to_integer(job_unit) = U_V and tp_v3 = '1')
                      or (to_integer(job_unit) = U_A and tp_a_tx = '1') else '0';
  tp_flush <= flush_r or err_i;
  flush_p : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '1' then
        flush_r <= '0';
      elsif abort = '1' then
        flush_r <= '1';
      elsif go_walk = '1' and busy_i = '0' then
        flush_r <= '0';
      end if;
    end if;
  end process;

  u_fetch : entity work.seq_desc_fetch
    generic map(
      NREG => NREGION, EPOCH_W => EPOCH_W, NUNIT => NUNIT,
      NSUB_MAX => 64, STEP_W => STEP_W,
      WDOG_LIMIT => WDOG_LIMIT, WDOG_TP => WDOG_TP, STRICT_PROTO => STRICT, END_HOLD => TP_LINK)
    port map(
      clk => clk, rst => rst,
      go => go_walk, tbl_len => tbl_len, abort => abort,
      busy => busy_i, tok_done => tok_done_i, tok_ack => tok_ack,
      err => err_i, err_code => err_code, err_step => err_step,
      steps_done => steps_done,
      d_raddr => d_raddr, d_ren => d_ren_i, d_rdata => d_rdata,
      d_rvalid => d_rvalid,
      job_valid => job_valid, job_issue => job_issue, job_cmp => job_cmp,
      job_epoch => job_epoch, job_unit => job_unit,
      job_issue_oh => job_issue_oh, job_opcode => job_opcode,
      job_flags => job_flags, job_src => job_src, job_src2 => job_src2,
      job_dst => job_dst, job_dst_off => job_dst_off,
      job_n_rows => job_n_rows, job_n_cols => job_n_cols,
      job_w_exp => job_w_exp, job_out_shift => job_out_shift,
      job_out_mode => job_out_mode, job_ordinal => job_ordinal,
      job_const_base => job_const_base, job_const_exp => job_const_exp,
      job_step => job_step,
      chk_req => chk_req, chk_bad => chk_bad, chk_code => chk_code,
      chk_opcode => chk_opcode, chk_src => chk_src, chk_dst => chk_dst,
      chk_dst_off => chk_dst_off, chk_n_rows => chk_n_rows,
      u_start => u_start, u_ready => u_ready, u_done => u_done,
      u_ack => u_ack, u_err => u_err, u_done_epoch => u_done_epoch,
      wait_tp => tp_wait,
      bg_busy => b_bg_busy, bg_err => b_bg_err,
      end_req => tp_end_req, end_rel => tp_end_rel);

  u_opdec : entity work.seq_opdec
    generic map(
      NREG => NREGION, SEGS => SEGS, ADDR_W => ADDR_W, EXP_W => EXP_W,
      NUNIT => NUNIT, STEP_W => STEP_W,
      OPC_CONS => OPC_CONS_MAP,
      -- The three-way q|k|v exponent split.  R_QKV carries three captured
      -- exponents because the wqkv split exists precisely so q, k and v do
      -- not share a scale; the descriptor has no segment field, so the
      -- segment is inferred from `dst_off` against these two boundaries.
      MSEG_REG => R_QKV, MSEG_OFF1 => key_dim(SHAPE),
      MSEG_OFF2 => 2*key_dim(SHAPE),
      REL_NAIVE => false,
      HOST_REG => R_X, HOST_ROWS => SHAPE.hidden,
      STRICT => STRICT)
    port map(
      clk => clk, rst => rst,
      go_in => go, host_x_exp => host_x_exp,
      go_out => go_walk, host_busy => host_busy,
      chk_req => chk_req, chk_opcode => chk_opcode, chk_src => chk_src,
      chk_dst => chk_dst, chk_dst_off => chk_dst_off, chk_n_rows => chk_n_rows,
      chk_bad => chk_bad, chk_code => chk_code,
      rel_mask => rel_mask,
      job_issue => job_issue, job_cmp => job_cmp, job_unit => job_unit,
      job_src2 => job_src2, job_step => job_step,
      u_done => u_done, u_y_exp => u_y_exp,
      lock_rst => lock_rst,
      iss_req => iss_req, iss_commit => iss_commit, iss_prod => iss_prod,
      iss_dst => iss_dst, iss_seg => iss_seg, iss_off => iss_off,
      iss_n_rows => iss_n_rows, iss_cons => iss_cons, iss_rel => iss_rel,
      iss_ok => iss_ok, iss_code => iss_code,
      cmp_valid => cmp_valid, cmp_y_exp => cmp_y_exp,
      viol => viol, viol_code => viol_code, viol_ack => viol_ack,
      y_exp_taken => y_exp_taken, y_exp_held => y_exp_held,
      viol_step => viol_step, viol_seen => viol_seen);

  u_lock : entity work.seq_region_lock
    generic map(
      REG_SIZE => SZ, SEGS => SEGS, ADDR_W => ADDR_W, EXP_W => EXP_W,
      STRICT => STRICT)
    port map(
      clk => clk, rst => lock_rst,
      iss_req => iss_req, iss_commit => iss_commit, iss_prod => iss_prod,
      iss_dst => iss_dst, iss_seg => iss_seg, iss_off => iss_off,
      iss_n_rows => iss_n_rows, iss_cons => iss_cons, iss_rel => iss_rel,
      iss_ok => iss_ok, iss_code => iss_code,
      cmp_valid => cmp_valid, cmp_y_exp => cmp_y_exp,
      wr_we => wr_we, wr_region => wr_region, wr_gate => wr_gate,
      -- The exponent write port is unused: exponents reach the lock through
      -- seq_opdec's `cmp_valid`/`cmp_y_exp` capture, which is the path that
      -- freezes the exponent as part of the locked object (hazard A3).  A
      -- second, ungated path would reopen it.
      xw_we => '0', xw_region => (others => '0'), xw_seg => "00",
      xw_exp => (others => '0'), xw_gate => open,
      exp_rd_region => exp_rd_region, exp_rd_seg => exp_rd_seg,
      exp_rd_data => exp_rd_data, exp_rd_valid => exp_rd_valid,
      cap_valid => cap_valid, cap_region => cap_region, cap_exp => cap_exp,
      lock_state => lock_state,
      viol => viol, viol_ack => viol_ack, viol_code => viol_code,
      viol_region => viol_reg);

  -- Every region write in the machine is policed by the lock.  A beat outside
  -- the window [iss_commit, cmp_valid] of the job that owns the region is
  -- DROPPED by a real design, so it is counted here rather than ignored.
  wr_we     <= w_we or el_we;
  -- `wg_reg`, not `v_reg_d`.  THIS IS THE HUNK THAT MAKES THE LEVER SAFE
  -- RATHER THAN MERELY FAST, and it fails in the GUARD, not in the data: with
  -- `v_reg_d` here, A's wide drain would be policed against whatever region
  -- the last D-vec op named, so the lock would gate the wrong region and a
  -- bench that only compares VALUES would pass.  `sim/tb_llama_top_wdrain`
  -- exists to make that mutation bite; see M5_wr_region in
  -- docs/2026-09-20_d-side-vector-traffic.md.  Identical while A_DRAIN_WIDE
  -- is false.
  wr_region <= wg_reg when w_we = '1'
               else to_unsigned(el_wreg, 8);

  gatechk : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '1' then
        f_gate <= '0';
      -- FIXED 2026-09-04.  This used to read
      --
      --     elsif wr_we = '1' and wr_gate /= '1' and hw_we = '0' then
      --
      -- where `hw_we = '0'` was standing in for "this is not a host write",
      -- because `el_we` is high whenever `hw_we` is (see `elmux`).  That is
      -- correct while only ONE write is in flight and WRONG when both are:
      -- `wr_region` names the D-VEC region in that cycle, so the write being
      -- judged is the D-vec one -- and the `hw_we = '0'` term switched the
      -- whole check off.  A host write MASKED a D-vec lock violation.
      --
      -- Say what was meant instead: a non-host write is either the D-vec
      -- write (never a host write) or a scalar write that is not the host's.
      -- The host's own write stays exempt, deliberately and as before.
      elsif ((w_we = '1') or (el_we = '1' and hw_we = '0'))
            and wr_gate /= '1' then
        f_gate <= '1';
        report "llama_top: the region lock DROPPED a write to region "
             & integer'image(to_integer(wr_region))
             & ".  A unit is writing outside the window its own job holds."
          severity error;
      end if;
    end if;
  end process;

  -- ======================================================================
  -- SUBSYSTEM D-VEC.  seq_vec_issue is real; seq_vec_res is real; the norm
  -- and swiglu engines behind it are modelled unless NORM_REAL / SWG_REAL,
  -- which put rmsnorm_bf_mem (`gvr`) and swiglu_mem (`gsr`) on the ops.
  -- ======================================================================
  u_vissue : entity work.seq_vec_issue
    generic map(
      NVOP => NVOP, OP_BASE => OP_VEC_NORM, MY_UNIT => U_V,
      NREG => NREGION, EXP_W => EXP_W, VN_W => VN_W,
      EPOCH_W => EPOCH_W, STEP_W => STEP_W, STRICT => STRICT)
    port map(
      clk => clk, rst => rst,
      job_issue => job_issue, job_unit => job_unit, job_opcode => job_opcode,
      job_epoch => job_epoch, job_src => job_src, job_src2 => job_src2,
      job_dst => job_dst, job_dst_off => job_dst_off,
      job_n_rows => job_n_rows, job_step => job_step,
      job_const_base => job_const_base,
      u_start => u_start(U_V), u_ack => u_ack(U_V),
      u_ready => u_ready(U_V), u_done => u_done(U_V), u_err => u_err(U_V),
      u_done_epoch => vi_epoch, u_y_exp => vi_yexp,
      exp_rd_region => vi_exp_region, exp_rd_seg => vi_exp_seg,
      exp_rd_data => exp_rd_data, exp_rd_valid => exp_rd_valid,
      v_start => v_start, v_ready => v_ready, v_taken => v_taken,
      v_done => v_done, v_ack => v_ack, v_err => v_err, v_y_exp => v_y_exp,
      v_n => v_n, v_exp_a => v_exp_a, v_exp_b => v_exp_b,
      v_reg_a => v_reg_a, v_reg_b => v_reg_b, v_reg_d => v_reg_d,
      v_cb => v_cb,
      iss_lat => open, exp_lat => open, err_code => vi_code);

  u_done_epoch((U_V+1)*EPOCH_W-1 downto U_V*EPOCH_W)
    <= std_logic_vector(vi_epoch);
  u_y_exp((U_V+1)*EXP_W-1 downto U_V*EXP_W) <= std_logic_vector(vi_yexp);

  -- The arbiter.  `act_unit` is latched at `job_issue` and held for the whole
  -- job, so the selection cannot move underneath a reader mid-operation --
  -- which is the same rule the element port mux obeys, for the same reason.
  exp_rd_region <= a_exp_region when act_unit = U_A else
                   b_exp_region when act_unit = U_B else
                   c_exp_region when act_unit = U_C else vi_exp_region;
  exp_rd_seg    <= a_exp_seg    when act_unit = U_A else
                   b_exp_seg    when act_unit = U_B else
                   c_exp_seg    when act_unit = U_C else vi_exp_seg;

  -- R_X's published exponent: latched from the lock's capture pulse when the
  -- captured region is R_X.  That includes seq_opdec's T_PUB of the host's
  -- exponent at token start, so after a token with no residual at all the
  -- port still reads what the host supplied.
  p_xexp : process(clk)
  begin
    if rising_edge(clk) then
      if rst = '1' then
        x_exp_r <= (others => '0');
      elsif cap_valid = '1' and cap_region = to_unsigned(R_X, 8) then
        x_exp_r <= cap_exp;
      end if;
    end if;
  end process;
  x_exp_out <= x_exp_r;

  -- THE RESIDUAL.  Real RTL.  X <- X + ER, in place, twice per block.  This
  -- is the spine and it is the one arithmetic unit in the block loop that is
  -- not a model.
  u_vres : entity work.seq_vec_res
    generic map(LANES => LANES, MANT_W => MANT_W, ACC_W => ACC_W,
                EXP_W => EXP_W, ADDR_W => VN_W, STRICT => true, RES3 => TP_RES3)
    port map(
      clk => clk, rst => rst,
      -- TP_RES3: a VEC_RES3 start is held (never dropped: `start` is a level) until its RX
      -- slot is valid -- the exchange point as a local barrier (phase 3: tp_link's msg_done).
      ready => v_ready(V_RES), start => v_start(V_RES) and tp_gate, i_n => v_n,
      i_exp_x => v_exp_a, i_exp_e => v_exp_b, i_taken => v_taken(V_RES),
      i_three => tp_v3, i_exp_y => tp_ey,
      r_en => vrd_en, r_addr => vrd_addr,
      x_rdata => x_rdata, e_rdata => e_rdata, y_rdata => tp_rx_rdata,
      w_we => vw_we, w_addr => vw_addr, w_be => vw_be, w_data => vw_data,
      done => v_done(V_RES), done_ack => v_ack(V_RES),
      o_exp => vres_exp, o_shift => open, o_sat => open,
      err => v_err(V_RES));

  v_y_exp((V_RES+1)*EXP_W-1 downto V_RES*EXP_W) <= std_logic_vector(vres_exp);

  -- ======================================================================
  -- TP PHASE 1 (TP_RES3): THE RX BUFFER, THE TX TAP, VEC_RES3's THIRD OPERAND.
  -- Spec docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md 4.1 and 5.3;
  -- plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md Task 9; Fable consult 1 items 2
  -- and 5 (tp1-ledger.md).
  --
  -- THE RX BUFFER is 2 slots x hidden int16 in LANES-wide groups, NOT a region: the lock
  -- refuses a second producer into R_ER without a consumer, and in phase 3 this buffer is
  -- written by tp_link, not by the region write port.  Phase 1 writes it LOCALLY: an A job
  -- with FLG_TP, dst = R_NONE and FLG_TO_E (the "RX job") drains through the A arm's normal
  -- drain, whose writes name region 127 (R_NONE's 7-bit field) and are steered here and off
  -- the region file and the lock (`tp_el_rx`, `tp_g_rx`).  Its exponent is latched at the
  -- A job's done and the slot becomes VALID.
  --
  -- VEC_RES3 is OP_VEC_RES with FLG_TP: `tp_v3`/`tp_v_slot` are latched at the D-vec job's
  -- issue (seq_vec_issue starts the engine only later); the engine's start is HELD until the
  -- slot is valid (the exchange point as a local barrier; phase 3: tp_link's msg_done); the
  -- slot's exponent reaches `i_exp_y` by value (latched at the accept, like the region
  -- exponents); operand 3 is read on the group read port's address with the same one
  -- registered cycle as x and e; the slot is FREED at the engine's DONE, not at its accept,
  -- because the unit reads every group twice (Fable item 5).
  --
  -- REFUSALS (Fable item 2), each a sticky `err_tp` and the offending A job's error, so D
  -- stops with ERR_UNIT: FLG_TP on an A job whose dst is neither R_NONE nor R_ER; an RX job
  -- without FLG_TO_E or with FLG_TO_SMP; an RX job into a slot that is still VALID.
  -- ======================================================================
  gtp : if TP_RES3 generate
    constant TPNG : positive := SHAPE.hidden / LANES;          -- groups per slot
    -- an out-of-range natural, not an assert, so synthesis refuses it too
    constant bad_tp_res3_hidden_not_lane_multiple : natural := 0 - (SHAPE.hidden mod LANES);
    type rxm_t is array (0 to 2*TPNG-1) of std_logic_vector(LANES*MANT_W-1 downto 0);
    signal rxm : rxm_t := (others => (others => '0'));
    type exp2_t is array (0 to 1) of signed(EXP_W-1 downto 0);
    signal rx_exp   : exp2_t := (others => (others => '0'));
    signal rx_valid : std_logic_vector(1 downto 0) := "00";
    signal a_pend, v_pend, err_r : std_logic := '0';
    signal rx_we : std_logic := '0';
    signal rx_wa : natural range 0 to 2*TPNG-1 := 0;
    signal rx_be : std_logic_vector(LANES-1 downto 0) := (others => '0');
    signal rx_wd : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    signal tx_we_r, tx_done_r : std_logic := '0';
    signal tx_ga_r : unsigned(GA_W-1 downto 0) := (others => '0');
    signal tx_be_r : std_logic_vector(LANES-1 downto 0) := (others => '0');
    signal tx_d_r  : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    signal tx_e_r  : signed(EXP_W-1 downto 0) := (others => '0');
    signal tap_rx  : std_logic := '0';
    function slot_i(s : std_logic) return natural is
    begin
      if s = '1' then return 1; else return 0; end if;
    end function;
    -- TP_SIM_RX_LAG / TP_SIM_REFILL (simulation-only; see the generics).  With both at their
    -- defaults these are a one-entry ring nobody writes and an idle writer: no logic.
    type lagw_t is record
      we : std_logic;
      wa : natural range 0 to 2*TPNG-1;
      be : std_logic_vector(LANES-1 downto 0);
      wd : std_logic_vector(LANES*MANT_W-1 downto 0);
    end record;
    type lagv_t is record
      set : std_logic;
      sl  : natural range 0 to 1;
      e   : signed(EXP_W-1 downto 0);
    end record;
    function lagn_f(n : natural) return positive is
    begin
      if n = 0 then return 1; else return n; end if;
    end function;
    constant LAGN : positive := lagn_f(TP_SIM_RX_LAG);
    type lagq_t  is array (0 to LAGN-1) of lagw_t;
    type lagvq_t is array (0 to LAGN-1) of lagv_t;
    signal lagq  : lagq_t  := (others => ('0', 0, (others => '0'), (others => '0')));
    signal lagvq : lagvq_t := (others => ('0', 0, (others => '0')));
    signal lagp  : natural range 0 to LAGN-1 := 0;
    signal inj_arm, inj_go : std_logic := '0';
    signal inj_sl : natural range 0 to 1 := 0;
    signal inj_g  : natural range 0 to TPNG-1 := 0;
    signal inj_t  : natural := 0;
    signal lag_hold : natural := 0;
    -- TP_LINK (phase 3)
    type w32x2_t is array (0 to 1) of std_logic_vector(31 downto 0);
    signal rx_rcrc   : w32x2_t := (others => (others => '0'));
    signal rxfree_r  : std_logic_vector(1 downto 0) := "00";
    signal arm_pend, arm_slot : std_logic := '0';
    signal arm_key   : unsigned(31 downto 0) := (others => '0');
    signal tp_v_ord  : unsigned(7 downto 0) := (others => '0');
    signal tx_key_r  : unsigned(31 downto 0) := (others => '0');
    signal own_rcrc, crc_acc : std_logic_vector(31 downto 0) := (others => '0');
    signal crc_on    : std_logic := '0';
    signal div_r     : std_logic := '0';
    signal div_key   : unsigned(31 downto 0) := (others => '0');
    signal ax_st     : natural range 0 to 2 := 0;
    signal ax_send_r : std_logic := '0';
    signal ax_key_r  : unsigned(31 downto 0) := (others => '0');
    signal ax_val_r, ax_idx_r : std_logic_vector(31 downto 0) := (others => '0');
    signal ax_exp_r  : std_logic_vector(15 downto 0) := (others => '0');
    signal end_rel_r : std_logic := '0';
    signal lerr_r    : std_logic := '0';
    -- the XID key of exchange ordinal `o` at position `p` (rtl/tp_link_pkg.vhd tp_key: position
    -- bits 24:9, block 8:2, slot 1:0; ordinal = 2*blk + slot)
    function tkey(p : natural; o : natural) return unsigned is
    begin
      return shift_left(to_unsigned(p, 32), 9) or shift_left(to_unsigned(o / 2, 32), 2)
             or to_unsigned(o mod 2, 32);
    end function;
    -- CRC-32 (IEEE 802.3, reflected, poly 0xEDB88320) over one 16-bit element, LSB first
    function crc16_step(c : std_logic_vector(31 downto 0); d : std_logic_vector(15 downto 0))
      return std_logic_vector is
      variable r : std_logic_vector(31 downto 0) := c;
    begin
      for i in 0 to 15 loop
        if (r(0) xor d(i)) = '1' then
          r := ('0' & r(31 downto 1)) xor x"EDB88320";
        else
          r := '0' & r(31 downto 1);
        end if;
      end loop;
      return r;
    end function;
  begin
    -- the steer.  `uw_reg(U_A) >= NREGION` also covers the cycles after an RX job, when the
    -- A arm's registered region field still holds 127 but its write enable is low.
    -- MEASURED 2026-12-03 (tb_llama_top_tp's first run): keyed on act_unit alone, the steer let
    -- the stale 127 through once D moved on to VEC_RES3 with the element port still on A, and
    -- el_wreg's range check stopped the simulation (llama_top.vhd elmux, bound check failure).
    tp_el_rx <= '1' when act_port = U_A
                         and ((act_unit = U_A and tp_a_rx = '1') or uw_reg(U_A) >= NREGION)
                else '0';
    tp_g_rx  <= '1' when act_unit = U_A and tp_a_rx = '1' else '0';
    tp_gate  <= '0' when tp_v3 = '1' and rx_valid(slot_i(tp_v_slot)) = '0' and tp_flush = '0'
                else '1';                                                          -- MUT:FL1
    -- TP_LINK: the TX start gate (A's S_GO) on the wrapper's staging slot
    tp_a_hold <= '1' when TP_LINK and tp_a_tx = '1' and tpl_tx_free(slot_i(tp_a_slot)) = '0'
                          and tp_flush = '0'
                 else '0';
    tp_ey    <= rx_exp(slot_i(tp_v_slot));

    -- one tap register set serves both views; `tap_rx` says whose it is
    tp_tx_we    <= tx_we_r and not tap_rx;
    tp_tx_slot  <= tp_a_slot;
    tp_tx_gaddr <= tx_ga_r;
    tp_tx_be    <= tx_be_r;
    tp_tx_data  <= tx_d_r;
    tp_tx_done  <= tx_done_r and not tap_rx;
    tp_tx_exp   <= tx_e_r;
    tp_rx_we    <= tx_we_r and tap_rx;
    tp_rx_gaddr <= tx_ga_r;
    tp_rx_be    <= tx_be_r;
    tp_rx_data  <= tx_d_r;
    tp_rx_done  <= tx_done_r and tap_rx;
    tp_rx_exp   <= tx_e_r;
    err_tp      <= err_r or lerr_r;

    -- TP_LINK outputs ('0' / idle without it: every driver below is under TP_LINK)
    tpl_rx_free     <= rxfree_r;
    tpl_rx_arm      <= arm_pend and tpl_rx_arm_rdy;
    tpl_rx_arm_slot <= arm_slot;
    tpl_rx_arm_key  <= arm_key;
    tpl_tx_key      <= tx_key_r;
    tpl_tx_rcrc     <= own_rcrc;
    tpl_ax_send     <= ax_send_r;
    tpl_ax_key      <= ax_key_r;
    tpl_ax_val      <= ax_val_r;
    tpl_ax_idx      <= ax_idx_r;
    tpl_ax_exp      <= ax_exp_r;
    tpl_diverge     <= div_r;
    tpl_div_key     <= div_key;
    tp_end_rel      <= end_rel_r;
    tp_lm_base      <= tpl_row_base when TP_LINK else (others => '0');

    -- ---- the RX buffer: one write port (an A RX job's group or element write, registered),
    -- one read port (the group read address), one registered cycle each.
    rxw : process(clk) is
      variable wa, sl : natural;
      variable lw : lagw_t;
    begin
      if rising_edge(clk) then
        rx_we <= '0';
        sl := slot_i(tp_a_slot) * TPNG;
        if act_unit = U_A and tp_a_rx = '1' then
          if aw_we = '1' then
            rx_we <= '1';
            rx_wa <= sl + to_integer(aw_addr);
            rx_be <= aw_be;
            rx_wd <= aw_data;
          elsif uw_en(U_A) = '1' then
            wa := uw_addr(U_A);
            rx_we <= '1';
            rx_wa <= sl + wa / LANES;
            for i in 0 to LANES-1 loop
              if i = wa mod LANES then rx_be(i) <= '1'; else rx_be(i) <= '0'; end if;
              rx_wd((i+1)*MANT_W-1 downto i*MANT_W) <= std_logic_vector(uw_data(U_A));
            end loop;
          end if;
        end if;
        -- the write that lands: the registered one, or under TP_SIM_RX_LAG the one made
        -- TP_SIM_RX_LAG cycles earlier (a ring; `lagp` also indexes ctl's VALID ring)
        if TP_SIM_RX_LAG = 0 then
          lw := (we => rx_we, wa => rx_wa, be => rx_be, wd => rx_wd);
        else
          lw := lagq(lagp);
          lagq(lagp) <= (we => rx_we, wa => rx_wa, be => rx_be, wd => rx_wd);
          if lagp = LAGN-1 then lagp <= 0; else lagp <= lagp + 1; end if;
        end if;
        if TP_LINK then
          -- phase 3: the wrapper's copy engine is the only writer (whole groups); the local
          -- RX job path above is dead (an RX job is refused in `ctl`)
          if tpl_rxm_we = '1' then
            assert to_integer(tpl_rxm_wa) < 2*TPNG
              report "llama_top: TP_LINK rxm write outside the two slots" severity failure;
            if to_integer(tpl_rxm_wa) < 2*TPNG then
              rxm(to_integer(tpl_rxm_wa)) <= tpl_rxm_wd;
            end if;
          end if;
        elsif lw.we = '1' then
          for i in 0 to LANES-1 loop
            if lw.be(i) = '1' then
              rxm(lw.wa)((i+1)*MANT_W-1 downto i*MANT_W) <= lw.wd((i+1)*MANT_W-1 downto i*MANT_W);
            end if;
          end loop;
        end if;
        -- TP_SIM_REFILL: armed at each VEC_RES3 accept; once the slot is NOT VALID (the
        -- credit phase 3's link waits for) it inverts the slot one group per cycle, yielding
        -- to a landing write.  `inj_go`'s report says whether VEC_RES3 was still running.
        if TP_SIM_REFILL then
          if tp_v3 = '1' and v_taken(V_RES) = '1' then
            inj_arm <= '1'; inj_go <= '0'; inj_g <= 0; inj_t <= 0;
            inj_sl  <= slot_i(tp_v_slot);
          elsif inj_arm = '1' then
            inj_t <= inj_t + 1;
            if rx_valid(inj_sl) = '0' and lw.we = '0' then
              if inj_go = '0' then
                inj_go <= '1';
                report "llama_top: TP_SIM_REFILL slot " & integer'image(inj_sl)
                     & " refill starts " & integer'image(inj_t) & " cycles after the VEC_RES3 "
                     & "accept, VEC_RES3 running " & std_logic'image(v_pend) severity note;
              end if;
              rxm(inj_sl * TPNG + inj_g) <= not rxm(inj_sl * TPNG + inj_g);
              if inj_g = TPNG-1 then inj_arm <= '0'; else inj_g <= inj_g + 1; end if;
            end if;
          end if;
        end if;
        if r_en = '1' and to_integer(r_addr) < TPNG then
          tp_rx_rdata <= rxm(slot_i(tp_v_slot) * TPNG + to_integer(r_addr));
        end if;
      end if;
    end process;

    -- ---- the job latches, the slot bookkeeping, the TX tap and the refusals.
    ctl : process(clk) is
      variable rx, tx, bad : std_logic;
      variable s : natural;
      variable lv : lagv_t;
    begin
      if rising_edge(clk) then
        tx_we_r   <= '0';
        tx_done_r <= '0';
        rxfree_r  <= "00";
        if rst = '1' then
          tp_a_rx <= '0'; tp_a_tx <= '0'; tp_a_slot <= '0'; tp_a_err <= '0';
          tp_v3 <= '0'; tp_v_slot <= '0';
          rx_valid <= "00"; a_pend <= '0'; v_pend <= '0'; err_r <= '0';
          arm_pend <= '0';
        else
          -- TP_LINK: the arm is taken by the wrapper when it is ready (a set below wins)
          if arm_pend = '1' and tpl_rx_arm_rdy = '1' then arm_pend <= '0'; end if;
          -- a new token starts with no exchange in flight (phase 3: the epoch does this)
          if go = '1' and not TP_LINK then rx_valid <= "00"; end if;

          if job_issue_oh(U_A) = '1' then
            rx := '0'; tx := '0'; bad := '0';
            if job_flags(clog2(FLG_TP)) = '1' then
              if job_dst = x"FF" then
                rx := '1';
                -- TP_LINK: the peer's partial arrives over the link; a local RX job is refused
                if job_flags(clog2(FLG_TO_E)) = '0' or job_flags(clog2(FLG_TO_SMP)) = '1'
                   or rx_valid(slot_i(job_ordinal(0))) = '1' or TP_LINK then
                  bad := '1';
                end if;
              elsif job_dst = to_unsigned(R_ER, 8) then
                tx := '1';
                -- TP_LINK: arm the RX copy for the peer's message of this exchange (the same
                -- key and slot), and stamp the TX message with it
                if TP_LINK then
                  arm_pend <= '1';
                  arm_slot <= job_ordinal(0);
                  arm_key  <= tkey(tok_pos, to_integer(job_ordinal));
                  tx_key_r <= tkey(tok_pos, to_integer(job_ordinal));
                end if;
              else
                bad := '1';
              end if;
            end if;
            tp_a_rx   <= rx;
            tp_a_tx   <= tx;
            tp_a_slot <= job_ordinal(0);
            tp_a_err  <= bad;
            a_pend    <= rx or tx;
            if bad = '1' then
              err_r <= '1';
              report "llama_top: TP_RES3 refused an FLG_TP A job (dst "
                   & integer'image(to_integer(job_dst)) & ", flags "
                   & integer'image(to_integer(unsigned(job_flags))) & ", RX slot valid "
                   & std_logic'image(rx_valid(slot_i(job_ordinal(0)))) & ")"
                severity error;
            end if;
          end if;

          -- the A job's done: the RX slot becomes valid with the job's exponent; the TX tap
          -- publishes the exponent.  First cycle of the level only (`a_pend`).
          if u_done(U_A) = '1' and a_pend = '1' then
            a_pend <= '0';
            s := slot_i(tp_a_slot);
            if tp_a_rx = '1' and TP_SIM_RX_LAG = 0 then
              rx_exp(s)   <= signed(u_y_exp((U_A+1)*EXP_W-1 downto U_A*EXP_W));
              rx_valid(s) <= '1';
            end if;
            tx_done_r <= '1';
            tap_rx    <= tp_a_rx;
            tx_e_r    <= signed(u_y_exp((U_A+1)*EXP_W-1 downto U_A*EXP_W));
          end if;

          -- TP_SIM_RX_LAG: the RX slot becomes VALID TP_SIM_RX_LAG cycles after the RX job's
          -- done, in step with its last write landing (same ring pointer, same delay).  The
          -- held cycles of each VEC_RES3 start are reported at its accept: the race bench
          -- requires some, or the stimulus did not race anything.
          if TP_SIM_RX_LAG > 0 then
            lv := lagvq(lagp);
            if u_done(U_A) = '1' and a_pend = '1' and tp_a_rx = '1' then
              lagvq(lagp) <= (set => '1', sl => slot_i(tp_a_slot),
                              e => signed(u_y_exp((U_A+1)*EXP_W-1 downto U_A*EXP_W)));
            else
              lagvq(lagp) <= (set => '0', sl => 0, e => (others => '0'));
            end if;
            if lv.set = '1' then
              rx_exp(lv.sl)   <= lv.e;
              rx_valid(lv.sl) <= '1';
            end if;
            if v_start(V_RES) = '1' and tp_v3 = '1' and tp_gate = '0' then
              lag_hold <= lag_hold + 1;
            end if;
            if v_taken(V_RES) = '1' and tp_v3 = '1' then
              report "llama_top: TP_SIM_RX_LAG VEC_RES3 on slot " & integer'image(slot_i(tp_v_slot))
                   & " held " & integer'image(lag_hold) & " cycles for its RX slot" severity note;
              lag_hold <= 0;
            end if;
          end if;

          -- the TX tap: every write of a TX job into R_ER, in group form (and the RX
          -- observation: the same for an RX job, before the RX buffer)
          if act_unit = U_A and (tp_a_tx = '1' or tp_a_rx = '1') then
            tap_rx <= tp_a_rx;
            if aw_we = '1' then
              tx_we_r <= '1';
              tx_ga_r <= aw_addr;
              tx_be_r <= aw_be;
              tx_d_r  <= aw_data;
            elsif uw_en(U_A) = '1' then
              tx_we_r <= '1';
              tx_ga_r <= to_unsigned(uw_addr(U_A) / LANES, GA_W);
              for i in 0 to LANES-1 loop
                if i = uw_addr(U_A) mod LANES then tx_be_r(i) <= '1'; else tx_be_r(i) <= '0'; end if;
                tx_d_r((i+1)*MANT_W-1 downto i*MANT_W) <= std_logic_vector(uw_data(U_A));
              end loop;
            end if;
          end if;

          -- VEC_RES3: latched at the D-vec job's issue; the slot is freed at the engine's done
          if job_issue_oh(U_V) = '1' then
            if to_integer(job_opcode) = OP_VEC_RES and job_flags(clog2(FLG_TP)) = '1' then
              tp_v3 <= '1';
            else
              tp_v3 <= '0';
            end if;
            tp_v_slot <= job_ordinal(0);
            tp_v_ord  <= job_ordinal;
          end if;
          if v_taken(V_RES) = '1' and tp_v3 = '1' then
            v_pend <= '1';
            assert rx_valid(slot_i(tp_v_slot)) = '1' or tp_flush = '1'
              report "llama_top: VEC_RES3 was accepted on an RX slot that is not valid; the "
                   & "start gate did not hold it" severity failure;
          end if;
          if v_done(V_RES) = '1' and v_pend = '1' then
            v_pend <= '0';
            rx_valid(slot_i(tp_v_slot)) <= '0';
            -- TP_LINK: the slot's credit back to the wrapper (a pulse; releases tp_link's
            -- message, ledger R1 D3)
            if TP_LINK and tp_flush = '0' then rxfree_r(slot_i(tp_v_slot)) <= '1'; end if;
          end if;
          -- TP_LINK: the wrapper's rx_set PULSE (one cycle after the copy's last rxm write)
          -- makes the slot VALID as a level, with the message's exponent and residual CRC.
          -- A set on a slot that is still VALID is a refusal (the wrapper owes one set per
          -- free).
          if TP_LINK then
            for s2 in 0 to 1 loop
              if tpl_rx_set(s2) = '1' then
                if rx_valid(s2) = '1' then
                  err_r <= '1';
                  report "llama_top: TP_LINK rx_set on slot " & integer'image(s2)
                       & " which is still VALID" severity error;
                end if;
                rx_valid(s2) <= '1';
                rx_exp(s2)   <= resize(signed(tpl_rx_set_exp), EXP_W);
                rx_rcrc(s2)  <= tpl_rx_set_rcrc;
              end if;
            end loop;
          end if;
          -- (jccard_tp3h) the TP flush: no slot stays VALID and no arm stays pending into the next
          -- token (the dead run's wrapper is restarted by the host's TP START)
          if tp_flush = '1' then
            rx_valid <= "00";                                                       -- MUT:FL2
            arm_pend <= '0';
          end if;
        end if;
      end if;
    end process;

    -- ---- TP_LINK: the residual CRC (D5), the divergence latch, the argmax exchange (D4).
    gtpl : if TP_LINK generate
      tpl_p : process(clk) is
        variable c : std_logic_vector(31 downto 0);
        variable own_i, peer_i, own_v, peer_v : integer;
        constant NX : natural := 2 * SHAPE.blocks;    -- the argmax exchange's ordinal
      begin
        if rising_edge(clk) then
          ax_send_r <= '0';
          end_rel_r <= '0';
          if rst = '1' then
            own_rcrc <= (others => '0'); crc_acc <= (others => '0'); crc_on <= '0';
            div_r <= '0'; div_key <= (others => '0'); ax_st <= 0; lerr_r <= '0';
            tp_tok_m <= (others => '0');
          else
            -- D5.  At each VEC_RES3 accept: the peer's CRC (of ITS previous add, carried by
            -- this exchange's message) against ours (of our previous add); the two residuals
            -- are replicated state.  Then this add's CRC accumulates over its output writes
            -- (enabled lanes, in write order) and its exponent, latched at its done.
            if v_taken(V_RES) = '1' and tp_v3 = '1' then
              if rx_rcrc(slot_i(tp_v_slot)) /= own_rcrc and div_r = '0' and tp_flush = '0' then
                div_r   <= '1';
                div_key <= tkey(tok_pos, to_integer(tp_v_ord));
                report "llama_top: TP_LINK residual CRC mismatch at the VEC_RES3 on slot "
                     & integer'image(slot_i(tp_v_slot)) & " (position "
                     & integer'image(tok_pos) & "): the dies' residuals diverged"
                  severity error;
              end if;
              crc_acc <= (others => '1');
              crc_on  <= '1';
            elsif crc_on = '1' then
              c := crc_acc;
              if vw_we = '1' then
                for i in 0 to LANES-1 loop
                  if vw_be(i) = '1' then
                    c := crc16_step(c, vw_data((i+1)*MANT_W-1 downto i*MANT_W));
                  end if;
                end loop;
              end if;
              if v_done(V_RES) = '1' then
                c := crc16_step(c, std_logic_vector(resize(vres_exp, 16)));
                own_rcrc <= not c;
                crc_on   <= '0';
              end if;
              crc_acc <= c;
            end if;

            -- D4.  The END_TOKEN hold: send this die's (value, GLOBAL index, exponent) as the
            -- ARGX pair, wait for the peer's of the same key, merge by the reference rule
            -- (larger raw value; a tie to the LOWER global index: gen_layer_program
            -- .tp3_argmax_merge), publish the merged id on smp_token, release the end.
            case ax_st is
              when 0 =>
                if tp_end_req = '1' and end_rel_r = '0' then
                  ax_send_r <= '1';
                  ax_key_r  <= tkey(tok_pos, NX);
                  ax_val_r  <= smp_best;
                  ax_idx_r  <= std_logic_vector(smp_tok_loc + tp_lm_base);
                  ax_exp_r  <= std_logic_vector(resize(smp_yexp_i, 16));
                  ax_st     <= 1;
                end if;
              when 1 =>
                if tpl_fatal = '1' then
                  lerr_r <= '1';
                  report "llama_top: TP_LINK fatal while the token end waited for the peer's "
                       & "argmax; released with err_tp" severity error;
                  tp_tok_m  <= unsigned(ax_idx_r);
                  end_rel_r <= '1';
                  ax_st     <= 2;
                elsif tpl_ax_rx_valid = '1' and tpl_ax_rx_key = ax_key_r then
                  if tpl_ax_rx_exp /= ax_exp_r then
                    lerr_r <= '1';
                    report "llama_top: TP_LINK argmax exponents differ (own "
                         & integer'image(to_integer(signed(ax_exp_r))) & ", peer "
                         & integer'image(to_integer(signed(tpl_ax_rx_exp)))
                         & "): the raw values are not comparable" severity error;
                  end if;
                  own_v  := to_integer(signed(ax_val_r));
                  peer_v := to_integer(signed(tpl_ax_rx_val));
                  own_i  := to_integer(unsigned(ax_idx_r));
                  peer_i := to_integer(unsigned(tpl_ax_rx_idx));
                  if peer_v > own_v or (peer_v = own_v and peer_i < own_i) then   -- MUT:T6TIE
                    tp_tok_m <= unsigned(tpl_ax_rx_idx);
                  else
                    tp_tok_m <= unsigned(ax_idx_r);
                  end if;
                  end_rel_r <= '1';
                  ax_st     <= 2;
                end if;
              when 2 =>
                if tp_end_req = '0' then ax_st <= 0; end if;
            end case;
            -- (jccard_tp3h) the TP flush: the residual CRC restarts from its reset value on both
            -- dies (each die's flushed add is garbage) and an ARGX wait of the dead token ends
            if tp_flush = '1' then
              own_rcrc <= (others => '0');
              crc_on   <= '0';
              if ax_st = 1 then ax_st <= 0; end if;
            end if;
          end if;
        end if;
      end process;
    end generate;
  end generate;

  gtp_off : if not TP_RES3 generate
    tp_tx_we    <= '0';
    tp_tx_slot  <= '0';
    tp_tx_gaddr <= (others => '0');
    tp_tx_be    <= (others => '0');
    tp_tx_data  <= (others => '0');
    tp_tx_done  <= '0';
    tp_tx_exp   <= (others => '0');
    tp_rx_we    <= '0';
    tp_rx_gaddr <= (others => '0');
    tp_rx_be    <= (others => '0');
    tp_rx_data  <= (others => '0');
    tp_rx_done  <= '0';
    tp_rx_exp   <= (others => '0');
    err_tp      <= '0';
    tpl_rx_free     <= "00";
    tpl_rx_arm      <= '0';
    tpl_rx_arm_slot <= '0';
    tpl_rx_arm_key  <= (others => '0');
    tpl_tx_key      <= (others => '0');
    tpl_tx_rcrc     <= (others => '0');
    tpl_ax_send     <= '0';
    tpl_ax_key      <= (others => '0');
    tpl_ax_val      <= (others => '0');
    tpl_ax_idx      <= (others => '0');
    tpl_ax_exp      <= (others => '0');
    tpl_diverge     <= '0';
    tpl_div_key     <= (others => '0');
  end generate;

  -- TP_EMU's ordinal ranges, pinned (Fable consult 1 item 1): B and C must see exactly twice
  -- the per-kind ordinals of the shape.  Out-of-range naturals, so synthesis refuses too.
  constant_chk_tp_emu : block
    -- TP_LINK (phase 3) requires TP_RES3 and the sampler, refuses TP_EMU and the sim stimuli
    constant bad_tp_link_without_res3 : natural := 0 - boolean'pos(TP_LINK and not TP_RES3);
    constant bad_tp_link_with_emu     : natural := 0 - boolean'pos(TP_LINK and TP_EMU);
    constant bad_tp_link_without_smp  : natural := 0 - boolean'pos(TP_LINK and not SMP_EN);
    constant bad_tp_link_with_sim     : natural
      := 0 - boolean'pos(TP_LINK and (TP_SIM_RX_LAG > 0 or TP_SIM_REFILL));
    constant bad_tp_emu_gdn_not_doubled : natural
      := 0 - boolean'pos(TP_EMU and n_gdn_blocks(SHAPE_BC) /= 2*n_gdn_blocks(SHAPE));
    constant bad_tp_emu_attn_not_doubled : natural
      := 0 - boolean'pos(TP_EMU and n_attn_blocks(SHAPE_BC) /= 2*n_attn_blocks(SHAPE));
  begin
  end block;

  -- ======================================================================
  -- THE TWO D-VEC ENGINES' STAND-INS.
  --
  -- BEHAVIOURAL MODEL.  rmsnorm and swiglu both have real RTL in this repo
  -- and, since 2026-09-19, BOTH have a D-vec adapter: `gvr` (NORM_REAL)
  -- puts rmsnorm_bf_mem on OP_VEC_NORM and `gsr` (SWG_REAL) puts swiglu_mem
  -- on OP_VEC_SWG.  This arm is what runs on each op when its generic is
  -- FALSE, which is the default so that every existing bench elaborates
  -- unchanged.  These models produce a well-formed, deterministic,
  -- input-dependent result over the same handshake, so the SEQUENCING is
  -- exercised and the arithmetic is not claimed.
  --
  -- norm  : out(i) = in(i) - (sum(in) / n)          mean removal, not rmsnorm
  -- swiglu: out(i) = (a(i) * b(i)) / 2**MANT_W       no gate, not swiglu
  --
  -- THE VALUES ARE MODELS; THE PUBLISHED EXPONENTS ARE NOT.  Every D-vec op's
  -- output exponent below is the arithmetically correct one for the mantissa
  -- operation the model performs, because a wrong exponent is not a wrong
  -- value -- it is a wrong SCALE, and the residual silently discards an
  -- operand whose scale is more than a mantissa width away.  See the comment
  -- at S_DONE for the derivation of each one.
  -- ======================================================================
  gen_vstub : for vi in 0 to NVOP-1 generate
    gv : if vi /= V_RES and not (NORM_REAL and vi = V_NORM)
                        and not (SWG_REAL and vi = V_SWG) generate
      signal rdy  : std_logic := '1';
      signal dn   : std_logic := '0';
      signal tk   : std_logic := '0';
      signal yexp : signed(EXP_W-1 downto 0) := (others => '0');
      -- The magnitude tap.  See obs_norm_* in the port list.
      signal p_pub : std_logic := '0';
      signal p_ssq : unsigned(63 downto 0) := (others => '0');
      signal p_n   : unsigned(15 downto 0) := (others => '0');
    begin
      v_ready(vi) <= rdy;
      v_done(vi)  <= dn;
      v_taken(vi) <= tk;
      v_err(vi)   <= '0';
      v_y_exp((vi+1)*EXP_W-1 downto vi*EXP_W) <= std_logic_vector(yexp);

      gtap : if vi = V_NORM generate
        obs_norm_pub <= p_pub;
        obs_norm_ssq <= p_ssq;
        obs_norm_n   <= p_n;
        obs_norm_exp <= v_exp_a;
      end generate;

      vproc : process(clk) is
        type st_t is (S_IDLE, S_RD, S_WR, S_DONE);
        variable st   : st_t := S_IDLE;
        variable buf  : buf_t(0 to REGMAX-1);
        variable buf2 : buf_t(0 to REGMAX-1);
        -- ONE READ SITE EACH, AND THAT IS WHAT DECIDES THE IMPLEMENTATION.
        -- MEASURED 2026-09-17 on the placed card+A design: `buf2` is inferred
        -- as distributed RAM (`RAM64M8 x 576`, 16 K x 16, named outright in
        -- Vivado's Report RAM Utilization) while `buf` -- written and read at
        -- the same indices, in the same process -- was implemented in
        -- FLIP-FLOPS: 196,608 of them, 39% of the whole design's registers and
        -- 97% of llama_top's own.
        --
        -- The asymmetry was the READ SITE COUNT in the source text. `buf2` had
        -- exactly one (`buf2(k)` in the swiglu branch); `buf` had four -- the
        -- NORM_ANCHOR probe loop, the two V_NORM branches and the swiglu
        -- branch -- and Vivado refuses RAM inference on the multi-read form.
        -- This is the recorded `region_mem` mechanism (3 read sites refused,
        -- 2 accepted), and NOT a question of what is reachable: with
        -- NORM_ANCHOR false and NORM_REAL true this generate arm is V_SWG
        -- only, so every one of those other sites is STATICALLY DEAD and the
        -- inference was refused anyway.
        --
        -- Hoisting the read is exact, not an approximation: `buf` is never
        -- written inside S_WR, so `bq := buf(k)` at the top of the state and
        -- `buf(k)` in the branch are the same value in the same delta.
        variable bq   : signed(MANT_W-1 downto 0);
        variable bq2  : signed(MANT_W-1 downto 0);
        -- ASKING OUTRIGHT, because hoisting the read to a single site was
        -- MEASURED to change NOTHING: `lut=292383 ff=357608` to the digit,
        -- identical to the run before it, and `buf_reg` still absent from
        -- Report RAM Utilization while `buf2_reg` sits in it as
        -- `RAM64M8 x 576`.  So the read-site count is not what separates them
        -- here, and the recorded region_mem threshold (3 refused, 2 accepted)
        -- does not carry over.
        --
        -- `ram_style` is a REQUEST, not an answer: this project has already
        -- recorded `[Synth 8-6849] Infeasible attribute` being a WARNING that
        -- falls back silently, so the verdict is Report RAM Utilization and
        -- the FF count, never this line.  If it IS refused, the message names
        -- the reason, which no amount of restructuring-by-guess would.
        attribute ram_style : string;
        attribute ram_style of buf : variable is "distributed";
        variable n    : natural := 0;
        variable k    : natural := 0;
        variable acc  : integer := 0;
        variable pass : natural := 0;
        -- NORM_ANCHOR only.
        variable mx, pmsb, nsh, d : integer := 0;
        -- NORM_ANCHOR's running extrema.  See S_RD.
        variable mxv, mnv : integer := 0;
        -- The magnitude tap.  A 32-bit `integer` cannot hold this: 64 elements
        -- of a 16-bit mantissa reach 2**36.
        variable ssq  : unsigned(63 downto 0) := (others => '0');
        variable sqp  : signed(2*MANT_W-1 downto 0);
      begin
        if rising_edge(clk) then
          tk <= '0';
          p_pub <= '0';
          ur_en(NUNIT+vi) <= '0';
          uw_en(NUNIT+vi) <= '0';
          if rst = '1' then
            st := S_IDLE; rdy <= '1'; dn <= '0'; k := 0; pass := 0;
          else
            case st is
              when S_IDLE =>
                if v_start(vi) = '1' and rdy = '1' then
                  tk   <= '1';
                  rdy  <= '0';
                  n    := to_integer(v_n);
                  k    := 0;
                  pass := 0;
                  acc  := 0;
                  ssq  := (others => '0');
                  -- Wider than any MANT_W mantissa, so the first element
                  -- always replaces both.
                  mxv  := -2**20;
                  mnv  :=  2**20;
                  st   := S_RD;
                end if;

              when S_RD =>
                -- TWO cycles of read latency, not one.  See READ_LATENCY in
                -- the region-file header: the address is registered in this
                -- process and the data is registered in the memory, so the
                -- element issued at edge k is readable at edge k+2.  The loop
                -- therefore runs to n+1 and drains.  Each pass drains fully
                -- before the next begins, so the (region, address) pair in
                -- flight always belongs to the pass that issued it.
                if k < n then
                  ur_en(NUNIT+vi)   <= '1';
                  ur_reg(NUNIT+vi)  <= to_integer(unsigned(v_reg_a(6 downto 0)))
                                  when pass = 0
                                  else to_integer(unsigned(v_reg_b(6 downto 0)));
                  ur_addr(NUNIT+vi) <= k;
                end if;
                if k >= 2 then
                  if pass = 0 then
                    buf(k-2) := el_rdata; acc := acc + to_integer(el_rdata);
                    sqp := el_rdata * el_rdata;   -- non-negative, fits 2*MANT_W
                    ssq := ssq + unsigned(resize(sqp, 64));
                    -- THE MAGNITUDE IS FOLDED AS IT STREAMS, which is what
                    -- this block's own comment says a real unit does.  It used
                    -- to be a scan over `buf(i)` for i in 0 to REGMAX-1 after
                    -- the read finished -- a 12,288-wide COMBINATIONAL read of
                    -- the whole array, in one cycle, and the reason `buf`
                    -- could not be a memory at all.
                    if to_integer(el_rdata) > mxv then
                      mxv := to_integer(el_rdata);
                    end if;
                    if to_integer(el_rdata) < mnv then
                      mnv := to_integer(el_rdata);
                    end if;
                  else                buf2(k-2) := el_rdata; end if;
                end if;
                if k = n+1 then
                  if pass = 0 and vi = V_SWG then
                    pass := 1; k := 0;
                  else
                    k := 0;
                    -- THE MAGNITUDE TAP.  Published once per norm op, at the
                    -- instant the input vector has been read in full.  It is
                    -- the INPUT's magnitude and not the output's, because the
                    -- window that decides whether a real normaliser works is
                    -- on its input.
                    if vi = V_NORM then
                      p_pub <= '1';
                      p_ssq <= ssq;
                      p_n   <= to_unsigned(n, 16);
                    end if;
                    -- THE PROBE.  One pass over the mean-removed vector to
                    -- find the shift that puts its largest element at
                    -- MANT_W-2 bits.  Behavioural: a real unit folds the
                    -- magnitude as it streams, exactly as seq_vec_res does.
                    if NORM_ANCHOR and vi = V_NORM then
                      -- EXACT, not an approximation of the scan it replaces.
                      -- max |x_i - m| over a set is max(max_x - m, m - min_x)
                      -- for ANY constant m, so the streamed extrema give the
                      -- identical integer, with the identical truncation of
                      -- `acc / n`.  The clamp covers the degenerate case where
                      -- truncation puts the mean outside [min, max].
                      d  := acc / n;
                      mx := mxv - d;
                      if d - mnv > mx then mx := d - mnv; end if;
                      if mx < 0 then mx := 0; end if;
                      pmsb := -1;
                      for i in 0 to 30 loop
                        if mx >= 2**i then pmsb := i; end if;
                      end loop;
                      if pmsb < 0 then nsh := 0;
                      else               nsh := pmsb - (MANT_W-2); end if;
                    end if;
                    st := S_WR;
                  end if;
                else
                  k := k + 1;
                end if;

              when S_WR =>
                uw_en(NUNIT+vi)   <= '1';
                uw_reg(NUNIT+vi)  <= to_integer(unsigned(v_reg_d(6 downto 0)));
                uw_addr(NUNIT+vi) <= k;
                -- The single read of each array.  See the declarations.
                bq  := buf(k);
                bq2 := buf2(k);
                if NORM_ANCHOR and vi = V_NORM then
                  d := to_integer(bq) - (acc / n);
                  if    nsh > 0 then d := d / (2**nsh);
                  elsif nsh < 0 then d := d * (2**(-nsh)); end if;
                  uw_data(NUNIT+vi) <= sat_m(d);
                elsif vi = V_NORM then
                  uw_data(NUNIT+vi) <= sat_m(to_integer(bq) - (acc / n));
                else
                  -- THE NORMALISATION SHIFT IS MANT_W AND THAT IS NOT
                  -- ARBITRARY.  Two MANT_W-wide mantissas multiply to at most
                  -- 2**(2*MANT_W-2), so a right shift of MANT_W is the
                  -- smallest FIXED shift under which the product CANNOT
                  -- saturate.  It was /64, and at /64 every one of the 128
                  -- outputs of every swiglu in this schedule saturated:
                  -- measured `sat=128 unsat=0`, i.e. R_H was a CONSTANT vector
                  -- and the FFN carried no information from R_G or R_U at all.
                  -- A saturated mantissa also makes the published exponent a
                  -- lie, because the stored value is no longer the one the
                  -- exponent describes.  A real engine picks this shift from
                  -- the data, exactly as seq_vec_res does; a fixed MANT_W is
                  -- the stand-in that is never wrong in the unsafe direction.
                  uw_data(NUNIT+vi) <= sat_m((to_integer(bq)
                                         * to_integer(bq2))
                                         / (2**MANT_W));
                end if;
                if k = n-1 then
                  k  := 0;
                  st := S_DONE;
                else
                  k := k + 1;
                end if;

              when S_DONE =>
                dn <= '1';
                -- THE PUBLISHED OUTPUT EXPONENT.  A stub must be wrong in its
                -- VALUES and RIGHT IN ITS CONTRACT, and an exponent is part of
                -- the contract, not part of the values.  A fabricated exponent
                -- puts a stub's output on a grid nothing else in the token
                -- shares, and the next residual then shifts one of its two
                -- operands out entirely: a second, invisible failure layered
                -- on top of the intended, visible one.  That is defect 7 of
                -- docs/debugging/2026-08-28_llama-top-first-seams.md.
                --
                -- The convention is `value = mantissa * 2^-exponent`
                -- (seq_vec_res.vhd:13-15), so a right shift of the mantissa by
                -- s SUBTRACTS s from the exponent, and a PRODUCT's exponent is
                -- the SUM of its operands'.  `matvec_core` publishes
                -- `w_exp + x_exp - out_shift - ns` for exactly that reason and
                -- is the independent confirmation of both rules.
                --
                -- The exponent must also stay DETERMINISTIC AND
                -- INPUT-DEPENDENT, so that a stale or shared capture anywhere
                -- in the exponent path becomes a WRONG number rather than a
                -- repeat of the right one.  Both formulae below are; the
                -- swiglu one now depends on BOTH source captures instead of
                -- one, so it is a stronger detector than the `+ vi` it
                -- replaces, not a weaker one.
                --
                -- WITHDRAWN: `yexp <= v_exp_a + to_signed(vi, EXP_W)`, i.e.
                -- the input exponent plus the OP INDEX.  Deterministic and
                -- input-dependent, and arithmetically wrong for the swiglu:
                -- it published `v_exp_a + 2` for a product, discarding
                -- `v_exp_b` entirely even though seq_vec_issue had already
                -- read it and wired it in.  It was accidentally RIGHT for the
                -- norm, because the op index there is 0.
                if NORM_ANCHOR and vi = V_NORM then
                  -- SCALE-FREE, like the unit this models.  The output
                  -- exponent is the weight scale and carries no memory of
                  -- the input's, which is the whole point of the probe.
                  yexp <= to_signed(NORM_EXP, EXP_W);
                elsif vi = V_NORM then
                  -- MODEL: out(i) = in(i) - mean(in).  A difference of two
                  -- quantities that are already on the input's grid is on the
                  -- input's grid, so the output exponent IS the input
                  -- exponent, with no constant at all.  This is the one case
                  -- where "input exponent plus a constant" is the correct
                  -- answer, and the constant is zero.
                  --
                  -- It is correct for the MODEL and it is NOT what the OP
                  -- would publish: a real rmsnorm is scale-free in its input
                  -- and its output exponent is the WEIGHT scale.  That gap is
                  -- what NORM_ANCHOR probes and what a real `rmsnorm_rs` on
                  -- this op would close.
                  yexp <= v_exp_a;
                else
                  -- MODEL: out(i) = (a(i) * b(i)) / 2**MANT_W.  A PRODUCT,
                  -- so the exponent is the SUM of the two operands'
                  -- exponents, and the normalisation shift is a MANT_W-place
                  -- right shift of the mantissa, so MANT_W comes back off.
                  --
                  -- `v_exp_b` is the exponent seq_vec_issue read for `src2`.
                  -- Every OP_VEC_SWG descriptor in the schedule names one
                  -- (llama_sched_pkg.vhd:190, src2 => R_U).  seq_vec_issue
                  -- publishes 0 for a descriptor that does NOT
                  -- (seq_vec_issue.vhd:440), which would silently degrade this
                  -- back to the fabricated form, so the absence is an error
                  -- and not a default.
                  assert v_reg_b /= x"FF"
                    report "llama_top: an OP_VEC_SWG descriptor named no "
                         & "src2, so the product's second exponent is a "
                         & "fabricated 0."
                    severity error;
                  yexp <= v_exp_a + v_exp_b - to_signed(MANT_W, EXP_W);
                end if;
                if v_ack(vi) = '1' then
                  dn  <= '0';
                  rdy <= '1';
                  st  := S_IDLE;
                end if;
            end case;
          end if;
        end if;
      end process;
    end generate;

    -- ====================================================================
    -- THE REAL rmsnorm ON THE D-VEC NORM OP.  NORM_REAL only.
    --
    -- This is not a new architectural element and it is not a probe.
    -- `rtl/rmsnorm_rs.vhd` is real RTL, bit-exact against `rtl/rmsnorm.vhd`
    -- and already carried by subsystem C's budget; `OP_VEC_NORM` is already
    -- in the schedule.  The only piece that was missing is this adapter,
    -- which translates seq_vec_issue's by-value protocol -- a start held
    -- until `v_taken`, a completion held until `v_ack`, one element port
    -- into the region file -- to rmsnorm_rs's, which is a flat N*16 vector
    -- in, a flat N*16 vector out and a one-cycle `done`.
    --
    -- WHY A REAL RMSNORM CHANGES THE SCALE BEHAVIOUR.  rmsnorm_rs computes
    -- `out = (x / rms(x)) * w` and publishes `o_exp = x_exp + w_exp + Q - st`
    -- with `st` the data-driven shift that puts max|raw| at bit 14
    -- (rmsnorm_rs.vhd:S_SHIFT2).  Because `raw` already carries a factor
    -- 2**(x_exp + w_exp + Q), that `st` cancels the x_exp term: the output
    -- exponent is a function of the SHAPE of x, not of its scale.  That is
    -- the property `NORM_ANCHOR` models and nothing else in the block loop
    -- has -- every matvec's exponent only ever FALLS.
    --
    -- AND IT IS NOT ENOUGH.  Measured, and the numbers are at the NORM_REAL
    -- generic: the exponent bookkeeping behaves exactly as above, and the
    -- unit still emits an ALL-ZERO vector from the third norm onward,
    -- because its Q-format reciprocal has a 19-octave input magnitude window
    -- and the residual stream leaves it during the second block.  Read that
    -- generic before treating this instance as a fix for anything.
    --
    -- THE ADAPTER OBEYS THE THREE SEAM RULES AT THE HEAD OF THIS FILE:
    --   (1) `v_n` and `v_exp_a` are latched at the accept instant, never
    --       re-read during the operation.
    --   (2) `done` is held as a level until `v_ack`, and `v_ready` stays low
    --       while it is held -- seq_vec_issue asserts on the alternative.
    --   (3) the region read consumes at k-2, not k-1.  Two edges, always.
    -- ====================================================================
    gvr : if NORM_REAL and vi = V_NORM generate
      constant NN : positive := SHAPE.hidden;

      -- THE LEARNED GAIN, a fixed-scale stand-in.  Deterministic in the
      -- element index and centred on 1.0 at NORM_W_EXP, which is what an
      -- RMSNorm gain is initialised to.  It is a WEIGHT: its scale does not
      -- move with the token, and there is no region, descriptor field or
      -- packing that would let it.  Same rule the conv weights and the two
      -- learned per-head scalars follow under B_SRC_REAL.
      --
      -- IT IS ALSO SYNTHETIC, AND THAT COST A COMPARISON.  Two tracks found
      -- this independently on 2026-08-29: REF9B's finding D2 and SPECREC's
      -- observation that `attn_norm` appears ZERO times in this file.  Its
      -- consequence is not cosmetic -- `R_XN-L` and `R_XN.ffn-L` are 9 of the
      -- 63 captured seams and NEITHER can be compared against a reference
      -- built from the model, because the model's gain is not what normalises
      -- them.  `NORM_W_IMAGE` below is that fix; this ramp is what runs when
      -- it is empty, and the empty path is bit-identical to what it was
      -- before that generic existed.
      function norm_w_const return std_logic_vector is
        variable r : std_logic_vector(NN*MANT_W-1 downto 0);
        variable v : integer;
      begin
        for i in 0 to NN-1 loop
          v := 2**NORM_W_EXP + ((i * 37) mod 512) - 256;
          r((i+1)*MANT_W-1 downto i*MANT_W)
            := std_logic_vector(to_signed(v, MANT_W));
        end loop;
        return r;
      end function;
      constant W_CONST : std_logic_vector(NN*MANT_W-1 downto 0) := norm_w_const;

      -- ================================================================
      -- THE REAL GAIN IMAGE.  `NORM_W_IMAGE`, added 2026-08-29 (TRACK NORMW).
      --
      -- One entry per OP_VEC_NORM of the token, in SCHEDULE ORDER, which is
      -- what `tools/gen_llama_top_weights.py --norm-out` writes:
      -- `blk.L.attn_norm.weight` before the attention/GDN half,
      -- `blk.L.post_attention_norm.weight` before the FFN half, and
      -- `output_norm.weight` at the tail.  That is exactly the mapping
      -- `tools/ref9b/seam_map.py` names for `R_XN-L`, `R_XN.ffn-L` and
      -- `R_XN.final`, so a seam captured here is comparable against the
      -- reference element for element.
      --
      -- WHAT THIS IS NOT.  It is NOT a weight region, a descriptor field or a
      -- packing.  The design still has no way for a norm gain to reach this
      -- unit from HBM, and that gap is unchanged and is NOT closed here -- see
      -- the write-up.  This is stimulus, in the same sense `W_IMAGE` is
      -- stimulus for subsystem A: it replaces a fabricated constant with the
      -- real numbers so the arithmetic can be judged.  A gain is a learned
      -- weight, so serving it from an elaboration-time image rather than a
      -- token-varying region does not misrepresent anything about it.
      --
      -- THE FILE FORMAT is one 4-hex-digit two's-complement int16 per line,
      -- ELEMENT 0 FIRST, NN elements per norm op, norm ops back to back.  One
      -- value per line rather than one packed word per op is deliberate: a
      -- packed word has to be written MSB-first, i.e. element NN-1 first,
      -- which is the ordering easiest to get silently backwards, and a
      -- reversed gain vector is a wrong number with no structural symptom.
      --
      -- A SHORT OR LONG IMAGE IS A REFUSAL, not a truncation: the table is
      -- indexed by NORM OP, so an image built for a different BLOCKS would
      -- serve every norm the gain of some other norm, silently.
      -- IT COUNTS IN GROUPS OF `NN`, NOT IN LINES, AND THAT IS A SYNTHESIS
      -- REQUIREMENT RATHER THAN A STYLE (added 2026-08-29, TRACK NWFIX).
      --
      -- This function used to be a single `while not endfile(fh) loop` that
      -- read ONE line per iteration.  MEASURED, TRACK NWROM: at the real 9B
      -- shape that loop runs 65 x 4096 = 266,240 times, and Vivado's
      -- elaboration loop limit is 65,536 per loop statement:
      --
      --   ERROR: [Synth 8-403] loop limit (65536) exceeded [...llama_top:187]
      --
      -- so the whole design failed ELABORATION -- not timing, not area --
      -- for every image bigger than about 16 norm ops.  The bracket was
      -- measured: `NW_N = 9` (36,864 lines) elaborated, `NW_N = 17` (69,632)
      -- did not.  Nothing in this project could see it: GHDL has no such
      -- limit, and `sim/tb_llama_top_normw`'s image is 576 lines, 462x under
      -- the threshold.
      --
      -- The limit is PER LOOP STATEMENT and not cumulative over nesting.
      -- MEASURED, and it is the fact the fix rests on: `nw_load` below has
      -- always run the same 266,240 body executions as two NESTED loops of 65
      -- and 4096, and it elaborates -- TRACK NWROM's `nw_bnd65` point
      -- synthesised the full 65-op table with NO loop-limit override.  So the
      -- cure is to give this function the same shape as `nw_load`: the outer
      -- loop runs once per NORM OP and the inner once per ELEMENT, and
      -- neither dimension of any model this design targets comes within an
      -- order of magnitude of 65,536.
      --
      -- The tool ALSO has an escape hatch,
      -- `set_param synth.elaboration.rodinMoreOptions {rt::set_parameter
      -- maxLoopLimit 4000000}`, and it was measured to work.  It is NOT the
      -- fix taken and should not be reintroduced: it is an undocumented
      -- internal parameter that every present and future flow touching this
      -- file would have to remember, whose omission costs a twenty-minute
      -- synthesis and reports a `while` loop rather than the missing setting.
      --
      -- The refusals are unchanged.  A file that is not a positive whole
      -- number of NN-element groups is still a hard stop, and it is now
      -- reported as "n complete norm ops plus part leftover lines" rather
      -- than as a line total, which names the same fault more usefully.
      impure function nw_count return natural is
        file     fh : text;
        variable ok    : file_open_status;
        variable l     : line;
        variable n     : natural := 0;      -- COMPLETE NN-line groups read
        variable part  : natural := 0;      -- lines read in a final SHORT group
        variable short : boolean := false;
      begin
        if NORM_W_IMAGE = "" then return 1; end if;
        file_open(ok, fh, NORM_W_IMAGE, read_mode);
        assert ok = open_ok
          report "llama_top: cannot open the norm gain image "
               & NORM_W_IMAGE severity failure;
        -- Outer: once per norm op, so NW_N iterations.  Inner: once per
        -- element, so NN.  The `endfile` guard on the outer loop means the
        -- inner one can only run out of file PART WAY through a group, which
        -- is exactly the short-image case.
        while not endfile(fh) loop
          part := 0;
          for i in 0 to NN-1 loop
            if endfile(fh) then
              short := true;
              exit;
            end if;
            readline(fh, l);
            part := part + 1;
          end loop;
          if short then exit; end if;
          n := n + 1;
        end loop;
        file_close(fh);
        assert not short
          report "llama_top: the norm gain image " & NORM_W_IMAGE & " holds "
               & integer'image(n) & " complete norm ops of "
               & integer'image(NN) & " elements plus "
               & integer'image(part) & " leftover lines.  It must be a whole "
               & "number of norm ops."
          severity failure;
        assert n > 0
          report "llama_top: the norm gain image " & NORM_W_IMAGE
               & " is empty.  It must hold at least one norm op of "
               & integer'image(NN) & " elements."
          severity failure;
        return n;
      end function;
      constant NW_N : positive := nw_count;

      -- THE IMAGE IS PINNED TO THE SCHEDULE, TWO-SIDED, AT ELABORATION.
      -- `nw_count` refuses a SHORT or EMPTY image; nothing refused a LONG
      -- one, and the only op-count check was the run-time `novf` assert
      -- below, which Vivado ignores.  FOUND 2026-09-18 by TRACK E while
      -- committing the 9B image: a 33-block image would elaborate, build,
      -- and serve `blk.32.attn_norm` to the final norm, silently.  The
      -- schedule (sim/llama_sched_pkg.vhd :233/:250/:264/:290) issues one
      -- OP_VEC_NORM before each block's attention/GDN half, one before its
      -- FFN half, and one final: 2*blocks + 1.  Out-of-range naturals, not
      -- asserts, so the refusal is visible in synthesis; the NAME is the
      -- diagnostic.  Only when an image is given: the empty default keeps
      -- `NW_N = 1` and the synthetic ramp.
      function nw_expected return natural is
      begin
        if NORM_W_IMAGE = "" then return NW_N; end if;
        return 2*SHAPE.blocks + 1;
      end function;
      constant bad_norm_image_longer_than_schedule  : natural
             := nw_expected - NW_N;
      constant bad_norm_image_shorter_than_schedule : natural
             := NW_N - nw_expected;

      type nw_t is array (0 to NW_N-1)
        of std_logic_vector(NN*MANT_W-1 downto 0);

      impure function nw_load return nw_t is
        file     fh : text;
        variable ok : file_open_status;
        variable l  : line;
        variable v  : std_logic_vector(MANT_W-1 downto 0);
        variable r  : nw_t := (others => W_CONST);
      begin
        if NORM_W_IMAGE = "" then return r; end if;
        file_open(ok, fh, NORM_W_IMAGE, read_mode);
        assert ok = open_ok
          report "llama_top: cannot open the norm gain image "
               & NORM_W_IMAGE severity failure;
        for k in 0 to NW_N-1 loop
          for i in 0 to NN-1 loop
            readline(fh, l);
            hread(l, v);
            r(k)((i+1)*MANT_W-1 downto i*MANT_W) := v;
          end loop;
        end loop;
        file_close(fh);
        return r;
      end function;
      constant NW_TBL : nw_t := nw_load;

      signal rdy  : std_logic := '1';
      signal dn   : std_logic := '0';
      signal tk   : std_logic := '0';
      signal yexp : signed(EXP_W-1 downto 0) := (others => '0');

      -- THE THREE WHOLE-VECTOR SIGNALS ARE GONE.  TRACK RMSWIRE, 2026-08-30.
      --
      -- WHAT USED TO BE HERE.  `xw` (an array of NN words), its flat view
      -- `xv`, and `ov` -- three N*16-bit signals, 65,536 bits each at the 9B
      -- shape, because `rmsnorm_rs`'s `x_mant`, `w_mant` and `o_mant` ports
      -- are flat whole-vector ports.  `xw` was already the CHEAP form of the
      -- input: TRACK LUTDIET and TRACK WRITEDEC measured that writing the flat
      -- `xv` with a runtime slice built a barrel shifter over the whole
      -- register, 88,640 LUT primitives at `hidden = 4096` and -- the reason
      -- it was easy to miss -- with ZERO MUXF7 and ZERO MUXF8, so the F7/F8
      -- signature that finds READ muxes does not find it at all.  Holding the
      -- bits as an array of words fixed the WRITE side.
      --
      -- The READ side was never fixed here, because it is not in this file:
      -- `rmsnorm_rs` selects one element out of its 65,536-bit port at a
      -- RUNTIME index, three times per element pass, which is a 1024:1 16-bit
      -- multiplexer per lane.  TRACK RMSMUX MEASURED the whole unit at 40,934
      -- CLB LUT / 67,196 FF / 17,408 MUXF7 / 8,704 MUXF8 against 4,825 /
      -- 1,629 / 0 / 0 for `rmsnorm_rs_mem`, which holds the same three vectors
      -- in LANES-way banked block RAM instead.
      --
      -- SO THE PORTS ARE NOW WORD STREAMS, and the three signals dissolve:
      --   * `xw`/`xv` -> `x_we`/`x_wa`/`x_wd`.  The read pass in `nproc`
      --     already produced exactly one word per cycle in ascending element
      --     order; it now writes that word into the unit's bank instead of
      --     into a register.  No extra cycle, no extra state.
      --   * `ov` -> `o_ra`/`o_rd`.  The write-back pass presents an address
      --     and takes the word ONE EDGE later, which is the only externally
      --     visible timing change and is why S_WR carries a two-deep valid
      --     pipeline below.
      --   * `wsel` -> `nw_we`/`nw_wa`/`nw_wd`, and the 65,536-flop staging
      --     register `gwm.wreg` that TRACK NORMURAM shifted the gain into goes
      --     with it.  See the loader below.
      -- LOG2N, WITHOUT `work.util_pkg.clog2`, AND THAT IS DELIBERATE.
      --
      -- MEASURED, first attempt: `sim/ooc_normadapt_extract.py` copies this
      -- generate block VERBATIM into a top whose use clauses are ieee,
      -- numeric_std, textio, `model_cfg_pkg` and `llama_map_pkg` and nothing
      -- else, so `clog2` compiles here inside `llama_top` and fails with
      -- "no declaration for clog2" in the extraction -- which is the harness
      -- EVERY area number ever quoted for this block was measured with
      -- (TRACK NORMADAPT, NWROM, NWFIX, NORMURAM and this one).  Keeping the
      -- block self-contained is cheaper and safer than widening a harness
      -- that belongs to another track, and it keeps the property that makes
      -- that harness trustworthy: the diff between two generated files IS the
      -- diff between two `llama_top.vhd` files.
      --
      -- The body is `util_pkg.clog2`'s, unchanged, including its bounded
      -- `for` -- a `while` would be an unbounded loop statement in front of
      -- Vivado's 65,536-iteration elaboration limit for no reason.
      function log2c(n : positive) return natural is
        variable m : natural;
        variable r : natural := 0;
      begin
        if n <= 1 then return 0; end if;
        m := n - 1;
        for i in 1 to 31 loop
          if m > 0 then m := m / 2; r := r + 1; end if;
        end loop;
        return r;
      end function;
      constant LOG2N : natural := log2c(NN);

      -- The input word stream into the unit's `x` bank.  Driven by `nproc`'s
      -- S_RD, one word per cycle, ascending, exactly as `xw(k-2) <=` was.
      signal x_we   : std_logic := '0';
      signal x_wa   : std_logic_vector(LOG2N-1 downto 0) := (others => '0');
      signal x_wd   : std_logic_vector(MANT_W-1 downto 0) := (others => '0');

      -- The gain word stream into the unit's `w` bank.  Driven by the loader.
      signal nw_we  : std_logic := '0';
      signal nw_wa  : std_logic_vector(LOG2N-1 downto 0) := (others => '0');
      signal nw_wd  : std_logic_vector(MANT_W-1 downto 0) := (others => '0');

      -- The output word stream out of the unit's `o` bank.  Driven by S_WR.
      signal o_ra   : std_logic_vector(LOG2N-1 downto 0) := (others => '0');
      signal o_rd   : std_logic_vector(MANT_W-1 downto 0);
      signal rav    : std_logic := '0';   -- an o_ra is being presented
      signal rav_d  : std_logic := '0';   -- ... and its datum is due now
      -- NORM_WIDE: the unit's wide faces.  `xg_*` from S_RD, `nwg_*` from the HBM gain drain
      -- (`gwh`), `o_gd` read by S_WR.  Unused (constant) when NORM_WIDE is false.
      signal xg_we  : std_logic := '0';
      signal xg_wa  : std_logic_vector(LOG2N-1 downto 0) := (others => '0');
      signal xg_wd  : std_logic_vector(NORM_LANES*MANT_W-1 downto 0) := (others => '0');
      signal nwg_we : std_logic := '0';
      signal nwg_wa : std_logic_vector(LOG2N-1 downto 0) := (others => '0');
      signal nwg_wd : std_logic_vector(NORM_LANES*MANT_W-1 downto 0) := (others => '0');
      signal o_gd   : std_logic_vector(NORM_LANES*MANT_W-1 downto 0);

      -- THE GAIN-LOAD INTERLOCK, PROMOTED OUT OF THE LOADER.
      --
      -- `wbusy` was a private signal of TRACK NORMURAM's `gwm` generate and
      -- fed one simulation-only assertion.  It is now read by `nproc`, which
      -- HOLDS `start` until the load has finished.  See the loader for why
      -- that stopped being optional when the gain moved onto a word port.
      signal wbusy  : std_logic := '1';

      -- The unit's deadline tap: high while it is in an element pass that
      -- reads `w`.  Observation only -- `nproc` gates on `wbusy`, not on this.
      signal r_wact : std_logic;
      -- NORM_FUSE: the unit's fuse pulses (constant '0' without it).  Observation only.
      signal r_fused, r_fmiss : std_logic;
      signal r_go   : std_logic := '0';
      signal r_done : std_logic;
      signal r_xe   : integer := 0;
      signal r_oe   : integer;
      -- The magnitude tap.  See obs_norm_* in the port list.  Same tap as the
      -- behavioural branch, because the question it answers -- does the
      -- stream stay inside the unit's input window -- is the same question
      -- whichever engine is on the op.
      signal p_pub : std_logic := '0';
      signal p_ssq : unsigned(63 downto 0) := (others => '0');
      signal p_n   : unsigned(15 downto 0) := (others => '0');

      -- WHICH norm op this is.  Counted, not decoded: `seq_vec_issue` carries
      -- no step index to this adapter, and the ONE thing the schedule fixes is
      -- the ORDER of the norm ops in a token.  Reset on `go`, which is the
      -- token start, so a run of NTOK tokens serves each token the same gains
      -- -- a gain is per LAYER, not per position.
      --
      -- `nidx` is PINNED for the whole of the operation it names and advances
      -- only at its completion; see `nsel` below for why the obvious place --
      -- the accept -- is off by one.  That pinning is seam rule (1) in this
      -- file's header applied to the gain: rmsnorm_rs reads `w_mant` in TWO
      -- separate element passes several hundred cycles apart, so a `w_mant`
      -- that moved mid-operation would mix two gains into one plausible wrong
      -- vector.
      --
      -- CORRECTION 2026-09-23: THE COUNTER ABOVE IS GONE.  It was right only
      -- for a program that starts at step 0, and the two-card split does not
      -- (docs/debugging/2026-09-23_the-norm-gain-is-indexed-by-a-per-token-
      -- counter.md: card 1's first norm got block 0's gain).  The descriptor
      -- names its row in `const_base`, and `seq_vec_issue` latches it at the
      -- issue and holds it (`v_cb`) for the whole op, so the pinning argument
      -- above is kept by construction.  `nrow` is that row, latched again at
      -- the accept; `nrow_c` is it clamped into the elaboration-time table.
      signal nrow   : natural range 0 to 65535 := 0;
      signal nrow_c : natural range 0 to NW_N-1 := 0;
      -- NORM_HBM: sticky per op, a non-OKAY RRESP on the gain fetch.
      signal nerr   : std_logic := '0';
      -- `wsel`, the 65,536-bit flat gain the unit's `w_mant` port used to
      -- take, IS GONE (TRACK RMSWIRE).  So is the branch that chose how to
      -- drive it.  The gain now reaches the unit as a word stream, and the
      -- store it comes out of is the same `rom_style = "block"` ROM TRACK
      -- NORMURAM landed; only the thing on the far side of it changed.
    begin
      v_ready(vi) <= rdy;
      v_done(vi)  <= dn;
      v_taken(vi) <= tk;
      v_err(vi)   <= nerr;
      v_y_exp((vi+1)*EXP_W-1 downto vi*EXP_W) <= std_logic_vector(yexp);

      obs_norm_pub <= p_pub;
      obs_norm_ssq <= p_ssq;
      obs_norm_n   <= p_n;
      obs_norm_exp <= v_exp_a;

      -- The banner, on the same rule as every other model in this file: a
      -- configuration that is not the default says so at time zero.
      nwsay : if SHOUT generate
        process is
        begin
          if NORM_HBM then
            report "llama_top: the D-vec norm gain is read from HBM "
                 & "(NORM_HBM), row = the descriptor's const_base."
              severity note;
          elsif NORM_W_IMAGE = "" then
            report "llama_top: the D-vec norm gain is the SYNTHETIC RAMP "
                 & "(NORM_W_IMAGE empty).  R_XN is not comparable against a "
                 & "model-derived reference."
              severity note;
          else
            report "llama_top: the D-vec norm gain is REAL, "
                 & integer'image(NW_N) & " norm ops from " & NORM_W_IMAGE
              severity note;
          end if;
          wait;
        end process;
      end generate;

      -- rmsnorm_rs's element width is hardcoded 16 throughout, in its ports
      -- and in the value bounds its narrowing assertions rest on.  This is
      -- an elaboration-time stop, not a run-time one, because a mismatch
      -- would be a silent slice error rather than a wrong number.
      assert MANT_W = 16
        report "llama_top: NORM_REAL needs MANT_W = 16.  rmsnorm_rs's ports "
             & "and its lossless-narrowing bounds are 16-bit."
        severity failure;

      -- THE MEMORY-BACKED UNIT, NOT THE FLAT ONE.  TRACK RMSWIRE, 2026-08-30.
      --
      -- `rtl/rmsnorm_rs_mem.vhd` is `rtl/rmsnorm_rs.vhd` with the three flat
      -- whole-vector ports replaced by word streams into and out of LANES-way
      -- banked block RAM.  Every width, every rounding site, every shift, the
      -- accumulation order and the state machine are IDENTICAL, so `o_mant`
      -- and `o_exp` are bit-identical element for element -- which
      -- `sim/tb_rmsnorm_rs_mem.vhd` asserts against BOTH `rmsnorm_rs` and the
      -- independently written `rmsnorm.vhd` at every gate run, together with
      -- the CYCLE `done` fires on.
      --
      -- THE NUMBERS, MEASURED by TRACK RMSMUX on the BC-250 against its own
      -- same-session control, N=4096 LANES=4, artefacts in
      -- `hw/fk33/results/rmsmux_2026-08-30/`:
      --
      --                rmsnorm_rs   rmsnorm_rs_mem
      --     CLB LUT        40,934            4,825
      --     CLB FF         67,196            1,629
      --     MUXF7          17,408                0
      --     MUXF8           8,704                0
      --     BRAM tile           0                6
      --     WNS @ 5.0ns    +1.675           +0.971
      --
      -- IT IS A BRAM-FOR-LUT TRADE AND THAT IS SAID OUT LOUD.  6 tiles of the
      -- 672 on this part, against a design that is LUT-bound and congested.
      -- It stops being obviously right if BRAM ever becomes the binding
      -- resource; the term to reshape first would be the gain image below,
      -- which is 171 tiles.
      --
      -- ============ 2026-09-19: THE UNIT IS NOW rmsnorm_bf_mem. ============
      -- Everything above about the PORT SHAPE still holds; the ARITHMETIC
      -- behind it changed, and here is why.  MEASURED on the card
      -- (docs/debugging/2026-09-19_the-embedding-sits-below-the-norms-
      -- window.md): `rmsnorm_rs_mem` floors its mean square at 2^-Q = 2^-12,
      -- i.e. rms at 2^-6, and the Qwen3.5-9B embedding row has rms 2^-6.35.
      -- So the first norm of every token divided by 2^-6 instead of the real
      -- rms, R_XN came out 0.75x (bit-exact model 0.7496x on the card's INT4
      -- row, corr 0.9967), and every q/k/v/z/alpha/beta of layer 0 inherited
      -- the factor.  The scale test that pinned it: the card's q tap was
      -- IDENTICAL at x1 and x4 input scale and moved only at x1/4, which is
      -- a clamp and not an epsilon.
      --
      -- The fix was already RESOLVED for the unit on 2026-08-26 --
      -- `rtl/rmsnorm_bf.vhd`, block-floating mean plus the model's real
      -- epsilon 1e-6, worst gain error 1.3e-4 over the model's measured
      -- range, DSP-neutral and timing-identical to rmsnorm_rs at N=128 -- and
      -- never reached this file because it had only flat ports.
      -- `rtl/rmsnorm_bf_mem.vhd` is that unit behind rmsnorm_rs_mem's exact
      -- port shape (same names, widths, one-edge read latency, `w_active`
      -- tap), so this port map is like-for-like and nothing else in this
      -- generate moves.  `sim/tb_rmsnorm_bf_mem.vhd` asserts it bit-exact
      -- with rmsnorm_bf in every element, o_exp and the `done` cycle,
      -- including the x_exp 19 embedding case.  `done` fires ONE CYCLE
      -- LATER than rmsnorm_rs_mem's at equal N/LANES -- MEASURED 2026-09-19
      -- by the two benches at N=128 LANES=4: rs_mem done_cyc 148, bf_mem
      -- 149.  The extra cycle is rmsnorm_bf's DSP MREG stage (p2_m) in the
      -- element passes, which rs never had.  So any sequencer landmark
      -- pinned to a cycle count moves by +1 per norm op; a pinned VALUE
      -- moves because the arithmetic did.
      --
      -- EPS is left at the unit's default 1.0e-6, which is
      -- `qwen35.attention.layer_norm_rms_epsilon` for this model.  It is a
      -- real generic resolved at elaboration; ghdl-mcode cannot override a
      -- real generic from the command line, so it is deliberately NOT lifted
      -- to a llama_top generic.
      --
      -- THE NUMBERS FOR THIS UNIT, MEASURED 2026-09-19 on the BC-250 beside
      -- a same-session rs_mem control through the SAME flow as the table
      -- above (sim/ooc_bfmem_run.sh -> sim/ooc_lutdiet_ports.tcl, N=4096
      -- LANES=4, report_utilization + census, not the log):
      --
      --                rmsnorm_rs_mem   rmsnorm_bf_mem
      --     CLB LUT         4,825            4,995   (+170)
      --     CLB FF          1,629            2,411   (+782, the DSP
      --                                              MREG/PREG pairs)
      --     DSP                40               40
      --     BRAM tile           6                6
      --     CARRY8            252              258
      --     MUXF7/F8          0/0              0/0
      --     WNS @ 5.0ns    +0.971           +0.971
      --
      -- The control reproduced the 2026-08-30 draw to the digit, which is
      -- what licenses comparing the two rows.  DSP-neutral, BRAM-neutral,
      -- timing-identical at this period; +3.5% LUT.
      u_rms : entity work.rmsnorm_bf_mem
        generic map(N => NN, LANES => NORM_LANES, Q => NORM_Q, WIDE_IO => NORM_WIDE,
                    FUSE_SSQ => NORM_FUSE)
        port map(
          clk => clk, rst => rst, start => r_go,
          x_we => x_we, x_waddr => x_wa, x_wdata => x_wd, x_exp => r_xe,
          w_we => nw_we, w_waddr => nw_wa, w_wdata => nw_wd,
          w_exp => NORM_W_EXP,
          x_gwe => xg_we, x_gaddr => xg_wa, x_gdata => xg_wd,
          w_gwe => nwg_we, w_gaddr => nwg_wa, w_gdata => nwg_wd,
          done => r_done,
          o_raddr => o_ra, o_rdata => o_rd, o_gdata => o_gd, o_exp => r_oe,
          w_active => r_wact, fused => r_fused, fuse_miss => r_fmiss);

      -- THE DEADLINE CHECK, AT THE INSTANT THE DEADLINE ACTUALLY IS.
      --
      -- TRACK NORMURAM's objection to this composition, verbatim: "the
      -- deadline moves from `r_go`, which `gvr` can see and which `wbusy`
      -- checks, to the unit's internal S_RAW, which it cannot."  This is the
      -- check that closes it.  `r_wact` IS S_RAW (and S_EMIT, the second
      -- `w`-reading pass), published by the unit, so the assertion is on the
      -- real deadline rather than on a landmark that stands in for it.
      --
      -- IT IS NOT REDUNDANT WITH THE ONE IN THE LOADER, and the difference is
      -- the whole point.  The loader's assertion fires if the load is still
      -- running at `r_go`, which the S_GO gate now prevents by construction;
      -- this one fires if the load is still running when the gain is actually
      -- READ, which is the fault a future change to the gate, to
      -- `NORM_LANES`, to `GW` or to the sequencer could reintroduce without
      -- touching `r_go` at all.
      --
      -- SIMULATION-ONLY: Vivado ignores `severity failure` in synthesis
      -- (MEASURED, TRACK NWROM), and `r_wact` drives nothing else, so this
      -- costs the build nothing.
      wact_chk : process(clk) is
      begin
        if rising_edge(clk) then
          assert not (rst = '0' and r_wact = '1' and wbusy = '1')
            report "llama_top: the norm unit entered a gain-reading element "
                 & "pass while the gain load was STILL RUNNING.  Some of the "
                 & "gain vector it is multiplying by is whatever the bank "
                 & "held from the previous norm op.  The values stay "
                 & "plausible and no landmark moves; this assertion is the "
                 & "only thing that sees it."
            severity failure;
        end if;
      end process;

      -- The norm-op counter.  Separate from `nproc` so that the two instants
      -- it keys off are the ones `nproc` PUBLISHES (`tk`, `dn`) rather than a
      -- second decode of `v_start` that could disagree with them.
      --
      -- IT ADVANCES AT THE COMPLETION, NOT AT THE ACCEPT, and that is the one
      -- subtlety here.  Advancing at the accept was the first version and it
      -- is off by one: `tk` fires in S_IDLE, hundreds of cycles before
      -- rmsnorm_rs's pass 2 reads `w_mant`, so norm op k would have been
      -- computed with gain k+1 -- every seam wrong, none of them structurally
      -- so.  Advancing at `dn and v_ack` leaves `nidx` pinned at k for the
      -- whole of op k and moves it while no unit is reading.
      -- CORRECTION 2026-09-23: `nsel` no longer counts.  The row comes from
      -- the descriptor (`nrow`, latched in `nproc` at the accept) and the
      -- gain load STARTS at the accept (`tk`), not at the previous op's
      -- completion.  The off-by-one described above was a property of an
      -- index that moved; `nrow` does not move during an op, and the load
      -- finishes before `S_GO` releases `r_go` (it waits on `wbusy`), which
      -- is before any `w_mant` read.  What remains here is the range check.
      nsel : process(clk) is
      begin
        if rising_edge(clk) then
          if tk = '1' then
            assert v_cb(31 downto 16) = 0
              report "llama_top: OP_VEC_NORM const_base (the norm row) is "
                   & "above 65535; the descriptor is not a norm row."
              severity failure;
            assert NORM_HBM or NORM_W_IMAGE = "" or nrow < NW_N
              report "llama_top: OP_VEC_NORM names norm row "
                   & integer'image(nrow) & " and the norm gain image "
                   & NORM_W_IMAGE & " holds " & integer'image(NW_N)
                   & " rows.  It was built for a different BLOCKS, or the "
                   & "program's const_base is not 2*blk (+1 for the FFN "
                   & "norm, 2*blocks for the final norm)."
              severity failure;
            assert not NORM_HBM or nrow < 2*SHAPE.blocks + 1
              report "llama_top: OP_VEC_NORM names norm row "
                   & integer'image(nrow) & ", past the model's "
                   & integer'image(2*SHAPE.blocks + 1) & " rows."
              severity failure;
          end if;
        end if;
      end process;

      -- ==================================================================
      -- WHERE THE GAIN LIVES.  TRACK NORMURAM, 2026-08-30.
      --
      -- THE PROBLEM, MEASURED BY THREE TRACKS AND NOT ARGUED HERE.  The line
      -- that used to sit in `nsel`, `wsel <= NW_TBL(nidx)`, is a 65,536-BIT
      -- REGISTER whose every bit is a function of a 7-bit index into a 65-
      -- entry ELABORATION-TIME CONSTANT.  Vivado folds each of those 65,536
      -- bits into logic of the seven `nidx` bits and then merges registers
      -- whose D functions coincide, and HOW MUCH IT MERGES IS NOT
      -- REPRODUCIBLE: TRACK NWROM and TRACK NWFIX between them drew the same
      -- structure SIX times and got 82,597 / 87,254 / 103,081 / 103,302 /
      -- 103,435 / 128,065 CLB LUT, TWO OF THEM FROM THE IDENTICAL COMMAND.
      -- TRACK SCATTER attributed 94.5% of that spread to the single census
      -- root `gvr.wsel` and measured the mechanism directly: between 4,569
      -- and 36,578 of the same 65,536 flops are merged away depending on the
      -- draw, an 8.0x range on one optimisation pass.
      --
      -- So this structure did not merely cost LUTs.  It was the only term in
      -- the project's area budget that HAD NO VALUE, only a range, and the
      -- range (45,468 LUT) was wider than the margin the fit was being argued
      -- over.  Moving it does not bound that term, it deletes it.
      --
      -- WHAT MOVED AND WHAT DID NOT.  The IMAGE, its format, its producer
      -- (`tools/gen_llama_top_weights.py --norm-out`), `nw_count`, `nw_load`,
      -- `NW_TBL`, `nidx`, `novf` and the whole of `nsel` are UNCHANGED.  The
      -- values `rmsnorm_rs` sees are the same values in the same order; that
      -- is the claim, and it is checked by the four landmarks on
      -- `sim/tb_llama_top_normw`, which are hashes of the TOKEN and not of
      -- the table.  Only the STORE moved: from 65,536 bits of folded LUT
      -- logic to an inferred memory read one word at a time.
      --
      -- TWO BRANCHES, AND THE EMPTY ONE IS DELIBERATELY THE OLD CODE.  With
      -- `NORM_W_IMAGE` empty there is no table -- `NW_N` is 1 and `NW_TBL(0)`
      -- is `W_CONST` -- so the fold is exactly what is wanted and a memory
      -- would be a regression: it would cost `rmsnorm_rs` the constant fold
      -- of `w_mant` that TRACK NWFIX measured at 17,367 LUT.  `gwc` is
      -- therefore the pre-existing register, character for character, so the
      -- `nw_empty` area control stays comparable across every track that has
      -- quoted it.
      -- ==================================================================
      -- THE TWO BRANCHES ARE NOW ONE.  TRACK RMSWIRE, 2026-08-30.
      --
      -- `gwc` used to be the pre-existing register, character for character,
      -- so that the `nw_empty` area control TRACK NORMADAPT, NWROM, NWFIX and
      -- NORMURAM all quote stayed comparable.  It relied on `NW_TBL(nidx)`
      -- being a foldable elaboration-time constant when `NORM_W_IMAGE` is
      -- empty (`NW_N = 1`), and on the fold reaching THROUGH `rmsnorm_rs`'s
      -- flat `w_mant` port -- TRACK NWFIX measured that reach at 17,367 LUT.
      --
      -- Neither survives the port change, and this is a REAL COST stated
      -- rather than hidden.  `rmsnorm_rs_mem` holds its gain in a RAM written
      -- at run time, so there is no constant for the tool to fold into the
      -- arithmetic no matter what drives the words.  The empty configuration
      -- therefore has to stream `W_CONST` in exactly as the populated one
      -- streams the image, which is why one loader now serves both:
      -- `nw_count` returns 1 and `nw_load` returns `(others => W_CONST)` when
      -- the image is empty, so the ROM below is simply one norm op deep.
      --
      -- CONSEQUENCE FOR THE RECORD, and it is a correction to the ruling in
      -- docs/WORKLOG.md that "the `nw_empty` = 49,654 anchor is not retired":
      -- `nw_empty` is no longer REPRODUCIBLE on this tree.  It was a draw of
      -- a configuration -- flat port, folded constant gain -- that this file
      -- no longer contains.  The anchor remains valid for the trees it was
      -- measured on (0b4c7b2 and earlier) and every conclusion those tracks
      -- drew from it stands; it is simply not a control this file can be
      -- drawn against any more.  The comparable control for TRACK RMSWIRE is
      -- the SAME extraction taken from the parent commit, drawn in the same
      -- session, which is what `hw/fk33/results/rmswire_2026-08-30/` holds.
      gwl : if not NORM_HBM generate
        -- THE RESHAPE.  `NW_TBL` is 65 words of 65,536 bits, which is the
        -- one aspect ratio no memory primitive on this device can hold: a
        -- RAMB36 is at most 72 bits wide (512x72) and a URAM288 is 4096x72,
        -- so a ROM that must present 65,536 bits IN ONE CYCLE needs
        -- ceil(65536/72) = 911 of either, against the 672 RAMB36 and 320
        -- URAM288 `report_utilization` reports for this part.  DERIVED, and
        -- it is the reason the one-line
        -- experiment in section 3 of this track's write-up cannot work: the
        -- initialiser Vivado's [Synth 8-6040] names is not the binding
        -- constraint, the WIDTH is.
        --
        -- Reshaped to `GW` elements per word the same 4.26 Mbit fits BLOCK
        -- RAM at any `GW`.  `GW` USED TO BE 4 BECAUSE IT SHORTENED THE LOAD
        -- 4x; that reason died with TRACK RMSWIRE's rate converter, which
        -- walks ONE element per cycle whatever `GW` is (see `wload` below),
        -- so `GW` is now a pure aspect-ratio parameter with no rate
        -- consequence at all.
        --
        -- `GW = 1` BECAUSE IT IS MEASURED TO BE STRICTLY BETTER.  TRACK
        -- GWTWO, 2026-08-30, four points in one session on the BC-250,
        -- `sim/ooc_lutdiet_ports.tcl` with the same flags every draw on this
        -- scale uses, the `GW = 4` point byte-identical to the parent commit
        -- and reproducing TRACK RMSWIRE's `mem_bank` field for field:
        --
        --   GW   ROM shape        CLB LUT   CLB FF   RAMB36   TILE     WNS
        --    1   266,240 x  16      5,073    3,511      135    141   +0.971
        --    2   133,120 x  32      5,229    3,465      145    151   +0.971
        --    4    66,560 x  64      5,265    2,149      171    177   +0.971
        --    8    33,280 x 128      5,277    2,133      226    232   +0.971
        --
        -- Monotone in BOTH LUT and BRAM, so there is no exchange rate to
        -- negotiate: `GW = 1` buys 36 tiles AND saves 192 LUT against the old
        -- `GW = 4`, at identical WNS, for 1,362 more flops -- 0.155% of the
        -- device's 879,360 CLB registers.  The cause is packing efficiency
        -- against the RAMB36's 32,768 data bits, which DEGRADES as the word
        -- widens: 96.3% at GW=1, 89.6% at 2, 76.0% at 4, 57.5% at 8.
        --
        -- THAT WAS NOT PREDICTABLE FROM THE PRIMITIVE'S DATA SHEET, and the
        -- registered prediction that it would be flat was falsified by its
        -- own criterion.  A RAMB36 natively supports 32Kx1 through 512x72 and
        -- all four widths sit on a native width with the same 8/9 padding
        -- loss, so the count "should" not move.  It moves by 91 tiles.
        -- An argument from what the hardware CAN do is not a measurement of
        -- what the tool DOES.
        --
        -- 15 TILES STILL SHORT, AND `GW` HAS NO MORE TO GIVE.  Composed
        -- 246.5 + this unit's 6 + 135 = 387.5 against 372.5 inside `pb_core`.
        -- What remains is in the IMAGE, not its shape: the table holds only
        -- 1,567 distinct 16-bit values, its maximum is 0x2FE0 so 14 bits
        -- suffice, and its empirical entropy is 9.956 bits/element (MEASURED
        -- over norm_w_9b.hex, md5 69f614a1515e1160f5dc9e8a9e72fdc3).  None of
        -- those has been drawn.  See
        -- docs/debugging/2026-08-30_gwtwo-gain-image-aspect-ratio.md.
        --
        -- IT IS `block` AND NOT `ultra`, AND THAT IS NOT A PREFERENCE.  This
        -- device's URAM288 cannot be initialised to anything but zero, so a
        -- ROM cannot live there at all.  Vivado says so itself and TRACK
        -- NWROM's own log has the message, verbatim:
        --
        --   WARNING: [Synth 8-10226] The ram_style = ultra set on ROM
        --   "ooc_nwrom_memura__GCB101/gvr.nwrom" can not be honored for this
        --   device.  The URAM primitives on this device do not support
        --   initializations to any non 0 values.  This ROM will be
        --   implemented using BRAMs
        --
        -- and both of that track's memory probes report `uram=0` in their
        -- result CSVs -- 114 BRAM tiles for the `ultra` request and 135 for
        -- the `block` one.  The "114 URAM" that has been quoted downstream is
        -- a misread of the BRAM column.  **The 320 idle URAM288 on this part
        -- are not available to any constant table, only to a store written at
        -- run time**, which is what makes the HBM route the only URAM-capable
        -- way to serve this gain.  Asking for `ultra` here would still work,
        -- because Vivado falls back -- and it would leave a WARNING claiming a
        -- resource the design never gets, which is how the misread happened.
        --
        -- `n` is still the parameter so the shape stays visible at the call
        -- site and a future `GW` can depend on it again, but every shape now
        -- gets 1: `GW = 1` needs no divisibility (`NN mod 1 = 0` always), so
        -- the odd-`NN` fallback the old form carried is what the whole
        -- function now returns.  Everything downstream -- `nwrom_flat`'s
        -- packing, the `wsubsel` mux, `wel / GW` -- is written as a function
        -- of `GW` and degenerates correctly at 1; it is not special-cased.
        function gw_pick(n : positive) return positive is
        begin
          return 1;
        end function;
        constant GW    : positive := gw_pick(NN);
        constant NWORD : positive := NN / GW;
        -- WW IS NOW THE VALUE WIDTH AND NOT THE STORE WIDTH.  The store
        -- holds an INDEX; see the codebook note below.
        constant WW    : positive := MANT_W;

        -- ================================================================
        -- THE CODEBOOK.  TRACK GAIN16, 2026-08-30.
        --
        -- WHY.  TRACK ROUTE2 routed the composed A+B+C+D design inside the
        -- card's real `pb_core` and MEASURED BRAM at 253.5 used of 372.5
        -- available: +119.0 headroom WITHOUT this gain image and -52.0 with
        -- the then-shipping GW = 4 store.  TRACK GWTWO's `GW = 1` bought 36
        -- of those 52 tiles and stopped, leaving the design SHORT BY 16.
        --
        -- WHAT THE COST OF A STORE ACTUALLY IS ON THIS PART, MEASURED, six
        -- points, one session, BC-250, `sim/ooc_lutdiet_ports.tcl`, the
        -- `head` point byte-identical to the parent commit:
        --
        --   store shape                        RAMB36   DSP    LUT    WNS
        --   266,240 x 16  (was shipping)          135    41   5,073  +0.971
        --   266,240 x 14                          126    41   5,070  +0.971
        --   266,240 x 11  (lossy area probe)       99    41   5,061  +0.971
        --   266,240 x  9  (lossy area probe)       81    41   5,055  +0.971
        --   14 bits split 9+4+1 across 3 arrays   126    41   5,075  +0.971
        --
        -- THE RULE IS NINE RAMB36 PER BIT OF STORED WORD, and it is exact:
        -- 126/14, 99/11 and 81/9 are all 9.0000.  Vivado maps this ROM as
        -- one 32Kx1 cascade PER BIT PLANE -- ceil(266,240/32,768) = 9 -- so
        -- the cost is linear in the WORD WIDTH and completely indifferent to
        -- how those bits are grouped.  Splitting 14 bits across three arrays
        -- of 9, 4 and 1 costs exactly what one 14-bit array costs, to the
        -- tile: 126 either way.  DO NOT RETRY SPLITTING.
        --
        -- SO A 14-BIT STORE IS NOT ENOUGH.  It is lossless for this image
        -- (the OR over all 266,240 values is 0x3FFF, so bits 15 and 14 are
        -- always zero) and it buys 9 tiles against a 16-tile gap.  The only
        -- way further down is to store FEWER BITS PER ELEMENT than the value
        -- has, which means a codebook.
        --
        -- WHAT THE IMAGE PERMITS, MEASURED over norm_w_9b.hex
        -- (md5 69f614a1515e1160f5dc9e8a9e72fdc3, 266,240 lines):
        --   distinct values      1,567   -> an 11-bit index
        --   maximum value       0x2FE0   -> the value itself needs 14 bits
        --   empirical entropy    9.956 bits/element
        -- so 11 bits is within 1.05 bits of the information-theoretic floor
        -- for a fixed-width code, and 9 x 11 = 99 tiles is what it costs.
        --
        -- IT IS BUILT AT ELABORATION, FROM THE SAME FILE, ON PURPOSE.  An
        -- offline encoder plus an in-design decoder are TWO implementations
        -- and they can drift; worse, the drift is invisible to the obvious
        -- test, because `decode(encode(x)) = x` holds for a wrong-but-
        -- consistent pair.  That is the `m7 mutant` recorded in CLAUDE.md,
        -- where a packer and a reversed decoder passed an entire self-test
        -- suite.  Here `NORM_W_IMAGE` remains the ONLY input, there is no
        -- second file, no second generic, and no build step to forget.
        --
        -- THE COST IS NOT PAID IN DSP, AND THAT IS THE POINT.  ROUTE2
        -- measured the routed composition DSP-BOUND at 2,177 of 2,700 =
        -- 80.63% of pb_core against LUT's 68.33%, with every congested
        -- window DSP-saturated.  A BRAM lever that spends a multiplier is a
        -- regression whatever it wins.  DSP is 41 at EVERY point in the
        -- table above and at this one: the codebook is a table lookup, not
        -- an arithmetic decode.
        type cbmark_t is array (0 to 2**MANT_W-1) of boolean;
        type cbmap_t  is array (0 to 2**MANT_W-1) of natural range 0 to 2**MANT_W-1;

        -- NESTED, AND THAT IS A SYNTHESIS REQUIREMENT.  Vivado's elaboration
        -- loop limit is 65,536 PER LOOP STATEMENT (MEASURED, TRACK NWFIX),
        -- and `NW_N*NWORD` is 66,560 at the 9B shape.  A single loop over the
        -- flat index would reintroduce the [Synth 8-403] failure that
        -- `nw_count` was restructured to remove.
        --
        -- THE PACKING ORDER IS THE HAZARD IN THIS FUNCTION, and it is the
        -- same hazard the image format comment above names: word `w` holds
        -- elements `w*GW .. w*GW+GW-1` with element `w*GW` in the LOW bits,
        -- which is the same little-end convention `NW_TBL` itself uses.  Get
        -- it backwards and every gain vector is permuted in groups of four
        -- with no structural symptom at all.  Teeth for exactly that are
        -- mutations U2 and U3 in this track's write-up.
        -- EVERY LOOP OVER 2**MANT_W IS NESTED, and that is a synthesis
        -- requirement, not a style.  Vivado's elaboration loop limit is
        -- 65,536 iterations PER LOOP STATEMENT (MEASURED, TRACK NWFIX) and
        -- 2**MANT_W is exactly 65,536, i.e. exactly at it.  Same
        -- restructuring `nw_count` above already carries, for the same
        -- reason.
        --
        -- THE DOMAIN IS THE FULL 2**MANT_W AND NOT A 14-BIT WINDOW.  The
        -- "14 bits suffice" fact is a property of THIS image produced by the
        -- current packer at NORM_W_EXP = 12, not a property of the format.
        -- Building over the full domain means a future image that used the
        -- top two bits gets a wider index and costs more tiles, rather than
        -- silently losing them.
        function cb_mark return cbmark_t is
          variable r : cbmark_t := (others => false);
          variable v : natural;
        begin
          for k in 0 to NW_N-1 loop
            for i in 0 to NN-1 loop
              v := to_integer(unsigned(NW_TBL(k)((i+1)*MANT_W-1 downto i*MANT_W)));
              r(v) := true;
            end loop;
          end loop;
          return r;
        end function;
        constant CBMARK : cbmark_t := cb_mark;

        function cb_count return natural is
          variable n : natural := 0;
        begin
          for a in 0 to 255 loop
            for b in 0 to 255 loop
              if CBMARK(a*256 + b) then n := n + 1; end if;
            end loop;
          end loop;
          return n;
        end function;
        constant NCB : positive := cb_count;

        function cb_map return cbmap_t is
          variable r : cbmap_t := (others => 0);
          variable n : natural := 0;
        begin
          for a in 0 to 255 loop
            for b in 0 to 255 loop
              if CBMARK(a*256 + b) then
                r(a*256 + b) := n;
                n := n + 1;
              end if;
            end loop;
          end loop;
          return r;
        end function;
        constant CBMAP : cbmap_t := cb_map;

        -- `log2c(1)` is 0 and a null `std_logic_vector(-1 downto 0)` is not
        -- what a one-entry codebook wants.  The empty-image path reaches
        -- this: `NORM_W_IMAGE = ""` gives NW_N = 1 and a single W_CONST
        -- ramp, whose distinct count is small but never zero.
        function ixw_of(n : positive) return positive is
          variable r : natural := log2c(n);
        begin
          if r = 0 then return 1; else return r; end if;
        end function;
        constant IXW : positive := ixw_of(NCB);

        type cbrom_t is array (0 to NCB-1) of std_logic_vector(MANT_W-1 downto 0);
        function cb_rom return cbrom_t is
          variable r : cbrom_t;
        begin
          for a in 0 to 255 loop
            for b in 0 to 255 loop
              if CBMARK(a*256 + b) then
                r(CBMAP(a*256 + b)) := std_logic_vector(to_unsigned(a*256 + b, MANT_W));
              end if;
            end loop;
          end loop;
          return r;
        end function;

        type ixrom_t is array (0 to NW_N*NWORD-1)
          of std_logic_vector(IXW-1 downto 0);
        function ixrom_flat return ixrom_t is
          variable r : ixrom_t;
        begin
          for k in 0 to NW_N-1 loop
            for w in 0 to NWORD-1 loop
              r(k*NWORD + w) := std_logic_vector(to_unsigned(
                CBMAP(to_integer(unsigned(
                  NW_TBL(k)((w+1)*MANT_W-1 downto w*MANT_W)))), IXW));
            end loop;
          end loop;
          return r;
        end function;

        -- `block` FOR THE INDEX STORE AND `distributed` FOR THE CODEBOOK,
        -- and neither is a preference.  The index store is 266,240 x 11 and
        -- is the whole point of the change; the codebook is 1,567 x 16 and
        -- must NOT take a block RAM, because BRAM is the resource that does
        -- not fit.  `ultra` is not an option for either: this device's
        -- URAM288 cannot be initialised to anything but zero, Vivado refuses
        -- the request with only a WARNING and reports `uram=0`, and the "114
        -- URAM" three briefs once carried for this table was a misread of
        -- the BRAM column.
        attribute rom_style : string;
        signal ixrom : ixrom_t := ixrom_flat;
        attribute rom_style of ixrom : signal is "block";
        signal cbrom : cbrom_t := cb_rom;
        attribute rom_style of cbrom : signal is "distributed";

        -- THE 65,536-FLOP STAGING REGISTER IS GONE.  TRACK RMSWIRE.
        --
        -- What was here was `wreg`, a shift register the ROM's GW-wide words
        -- were shifted into so that a whole 65,536-bit gain vector could be
        -- presented to `rmsnorm_rs`'s flat `w_mant` port in one cycle.  TRACK
        -- NWROM measured the ADDRESSED alternative at 72,164 LUT against
        -- TRACK NWFIX's 67,059 for the shift form and recorded that the shift
        -- write "contributes no LUT row at all -- it is 65,536 flops and an
        -- enable".  Those 65,536 flops are what this change deletes: the unit
        -- now keeps the gain in its own banked block RAM, so nothing outside
        -- it ever needs the whole vector at once.
        --
        -- WHAT REPLACES IT IS A RATE CONVERTER, AND THE RATE IS THE POINT.
        -- The ROM still reads GW elements per address, because reshaping it
        -- is TRACK NORMURAM's lever and not this one -- 171 BRAM tiles were
        -- measured at this aspect ratio and changing it changes that number.
        -- The unit's bank port takes ONE 16-bit word per cycle.  So `wel`
        -- walks elements at one per cycle, the ROM address is `wel / GW`
        -- (a constant shift), and `wsub` selects the word inside the group.
        --
        -- THE MARGIN THIS COSTS, DERIVED, and it is the reason TRACK NORMURAM
        -- refused this composition rather than performing it:
        --   before  load = NWORD + 1 = NN/GW + 1 cycles, budget to `r_go` is
        --           NN + 4, so the margin is GW = 4.0000x AND IS INDEPENDENT
        --           OF SHAPE -- a bench at hidden 64 exercised the ratio a
        --           build at 4096 has.
        --   after   load = NN + 2 cycles against the same NN + 4 budget.  The
        --           margin is 3 CYCLES at every shape, which is not a margin.
        --           Extending the budget to the unit's first `w` read (S_RAW,
        --           after its own pass 1 and the whole rsqrt) recovers only
        --           about 1 + 1/LANES: 1.26x at NORM_LANES = 4 and 1.07x at
        --           16, which the unit's own sweep covers as legal.  It is no
        --           longer shape-invariant either, so a bench that passes at
        --           a small shape says nothing about the build.
        --
        -- SO THE MARGIN IS NOT WHAT THIS RESTS ON.  `nproc` HOLDS `start`
        -- until `wbusy` clears, below, which makes full residency structural
        -- instead of arithmetical.  At the shipping shape that gate costs
        -- ZERO cycles (the load finishes 3 cycles before S_GO would have
        -- fired anyway); it costs cycles only in the case that used to be a
        -- silent wrong answer.  `sim/tb_rmswire_loadrace.vhd` measures both
        -- the ungated failure and the gated pass AT hidden = 4096.
        signal wix   : std_logic_vector(IXW-1 downto 0) := (others => '0');
        signal wel   : natural range 0 to NN-1 := 0;   -- element being issued
        signal wel_d : natural range 0 to NN-1 := 0;   -- ... one cycle later
        signal wav   : std_logic := '0';   -- an address is being issued
        signal wdv   : std_logic := '0';   -- ... and its datum is due now
      begin
        -- The word the unit's bank port takes this cycle.  `wdv`, `wel_d` and
        -- `wrd` are a MATCHED TRIPLE: all three are the previous cycle's
        -- `wav`/`wel`/ROM read, so the enable, the address and the datum
        -- cannot drift apart the way a separately-derived address could.
        nw_we <= wdv;
        nw_wa <= std_logic_vector(to_unsigned(wel_d, LOG2N));

        -- The GW-to-1 sub-word select.  Written as a loop over CONSTANT
        -- slices rather than as `wrd((s+1)*MANT_W-1 downto s*MANT_W)` with a
        -- runtime `s`, for the reason this file's `xw` note records: a slice
        -- whose bounds are non-static is legal but is the same shape as the
        -- construct that has twice built a barrel shifter here.  At the
        -- landed GW = 1 the loop runs once with a CONSTANT condition
        -- (`wel_d mod 1 = 0`) and this degenerates to a wire, which is part
        -- of why GW = 1 is 192 LUT cheaper than the GW = 4 it replaced; at
        -- GW = 4 it was a 4:1 mux on 16 bits.
        --
        -- TEETH, AND THE ONE ROW THAT DOES NOT BITE.  TRACK GWTWO mutated
        -- this select to `(wel_d mod GW) = (GW-1-s)` and ran
        -- `sim:tb_llama_top_normw`: it FAILS at GW = 2 and GW = 4 on
        -- `tb_llama_top`'s P14 landmark, and PASSES at GW = 1 because at
        -- GW = 1 the mutation is a semantic no-op.  That non-biting row is
        -- the point, not an omission: a GW = 1 design cannot have a sub-word
        -- ordering bug because it has no sub-word, and this whole mux is now
        -- dead weight kept only so a future GW > 1 is a one-line change.
        -- THE CODEBOOK LOOKUP, AND IT IS COMBINATIONAL ON PURPOSE.  A
        -- REGISTERED second lookup would make the gain load NN+3 cycles
        -- against a budget of NN+4 where it is NN+2 today, and TRACK
        -- RMSWIRE's entire load-race analysis -- including
        -- `sim/tb_rmswire_loadrace.vhd`, which measures the ungated failure
        -- and the gated pass AT hidden = 4096 -- is written against NN+2.
        -- Reading a distributed ROM off the index ROM's REGISTERED output
        -- leaves (wdv, wel_d, nw_wd) the matched triple they already are and
        -- the load length byte-identical, and pays for it in LUTs, which is
        -- the currency this design has to spare.
        --
        -- THE GW SUB-WORD MUX IS GONE WITH THE STORE IT SELECTED FROM.  At
        -- the landed GW = 1 it was already a wire (`wel_d mod 1 = 0` is a
        -- constant condition), and TRACK GWTWO reported under its own name
        -- that its mirror mutant DOES NOT BITE at GW = 1 because there the
        -- mutation is a semantic no-op.  A future GW > 1 would reintroduce
        -- it around `wix` rather than around the value.
        wsubsel : process(wix) is
        begin
          nw_wd <= cbrom(to_integer(unsigned(wix)));
        end process;

        -- THE LOAD.  Restarted at every instant `nsel` moves `nidx`, which is
        -- reset, token start, and the completion handshake of the previous
        -- norm op -- and at no other instant, because `nidx` moves at no
        -- other instant.  Two pipeline stages, unchanged in shape from TRACK
        -- NORMURAM's: the address is issued from `wel`, the datum lands in
        -- `wrd` one cycle later, and the matched (`wdv`, `wel_d`, `wrd`)
        -- triple is presented to the unit's bank port one cycle after that.
        -- The whole vector is resident `NN + 2` cycles after the restart.
        --
        -- WHY THE ADDRESS IS `wel / GW` AND NOT `wptr`.  `wel` is an ELEMENT
        -- index now, not a word index, because the sink takes one element per
        -- cycle.  The ROM is unchanged, so its address is the group `wel`
        -- falls in, and `GW` is a power of two so the divide is a constant
        -- shift.  Reading the same address `GW` cycles running is free: it is
        -- a registered ROM read, not a re-arbitration.
        --
        -- THE BUDGET IS NO LONGER THE GUARANTEE.  From the restart the
        -- adapter runs S_IDLE, then S_RD for `n+2` cycles, then S_GO before
        -- the unit even STARTS, so the budget to `r_go` is `NN + 4` against a
        -- load of `NN + 2`: THREE CYCLES at every shape, where TRACK
        -- NORMURAM's form had a shape-invariant `GW = 4.0000x`.  Three cycles
        -- of margin on a sequencer whose timing is not pinned by anything is
        -- not a design; it is a coincidence that happens to hold today.
        --
        -- So `nproc` GATES on `wbusy` instead: S_GO does not fire `r_go`
        -- until the load has finished.  Residency becomes structural and the
        -- assertion below becomes a PERFORMANCE check -- it fires only if the
        -- gate ever actually had to stall, which at the shipping shape it
        -- does not.  MEASURED consequence: the gate costs 0 cycles at
        -- `hidden = 4096`, and `sim/tb_rmswire_loadrace.vhd` measures what
        -- happens WITHOUT it at that same shape rather than at a small one.
        wload : process(clk) is
        begin
          if rising_edge(clk) then
            -- Stage 1.  `wrd`/`wel_d`/`wdv` become a MATCHED TRIPLE next
            -- cycle: all three are derived from the same cycle's `wel`/`wav`.
            wix   <= ixrom(nrow_c*NWORD + (wel / GW));
            wel_d <= wel;
            wdv   <= wav;

            -- Stage 2.  `wdv`/`wel_d`/`wrd` read here are stage 1's outputs
            -- from the previous cycle, hence matched.  Element 0 is written
            -- first and element NN-1 last, ascending, which is both the order
            -- `nwrom_flat` packed and the order the unit's element passes
            -- walk its banks.
            if wdv = '1' and wel_d = NN-1 then
              wbusy <= '0';
            end if;

            -- Address sequencing.  LAST, so the restart wins over stage 2 on
            -- the cycle they coincide.
            if rst = '1' then
              -- Nothing to load until a norm is accepted (2026-09-23).
              wel   <= 0;
              wav   <= '0';
              wdv   <= '0';
              wbusy <= '0';
            elsif tk = '1' then
              -- The load STARTS AT THE ACCEPT, from the descriptor's row
              -- (`nrow_c`, latched on the edge that raised `tk`).
              wel   <= 0;
              wav   <= '1';
              wdv   <= '0';
              wbusy <= '1';
            elsif wav = '1' then
              if wel = NN-1 then
                wav <= '0';
              else
                wel <= wel + 1;
              end if;
            end if;

            -- SIMULATION-ONLY, and stated as such: Vivado ignores
            -- `severity failure` in synthesis (MEASURED, TRACK NWROM).
            --
            -- ITS MEANING CHANGED WITH THE GATE AND THAT IS DELIBERATE.  It
            -- used to be the ONLY thing standing between a late load and a
            -- half-shifted gain vector.  `nproc` now holds `r_go` until
            -- `wbusy` clears, so this can no longer fire -- and that is the
            -- point: it is the check that the GATE is not silently costing
            -- cycles, i.e. that the load still finishes inside the read pass.
            -- A firing here is a schedule regression, not a wrong number.
            --
            -- It is written as the same condition rather than as a stall
            -- counter so that a tree with the gate REMOVED (the attribution
            -- control in sim/mutate_rmswire.sh) still reports the original
            -- fault under the original message.
            assert not (r_go = '1' and wbusy = '1')
              report "llama_top: OP_VEC_NORM started while the gain load was "
                   & "still running.  The norm would be computed against a "
                   & "half-shifted gain vector.  The load needs "
                   & integer'image(NN + 2) & " cycles from the op's accept."
              severity failure;
          end if;
        end process;
      end generate;

      -- ==================================================================
      -- THE GAIN FROM HBM.  NORM_HBM, 2026-09-23 (plan Task 2).
      --
      -- The same job as `gwl` -- fill rmsnorm_bf_mem's gain bank, one element
      -- per cycle through `nw_*`, starting at the accept, `wbusy` high until
      -- the last element is written -- with the row read from HBM instead of
      -- an elaboration-time table.  Row `nrow` is NN 16-bit words, element e
      -- at byte 2e, at `bst_const_base + NORM_OFF + nrow*NN*2`.  Each 256-bit
      -- beat is sixteen elements, lowest address in bits 15:0, which is how
      -- tools/pack_gdn_consts.py writes it (little-endian int16).
      --
      -- A row is NN/16 beats.  Each burst is at most 16 beats (the AXI3 cap
      -- on this slave), no more than the row has left, and never past the
      -- next 4 KB boundary.  At the model shapes (NN*2 = 8,192 / 10,240 B,
      -- base and NORM_OFF 4 KB aligned) that is always 16; the small bench
      -- shapes are where the other two limits bite.  At most two bursts are
      -- outstanding; the drain is one element per cycle, so a deeper queue
      -- would only park beats on the slave.
      --
      -- The load runs beside S_RD (both about NN cycles), so what it adds to
      -- the op is the first burst's latency.
      gwh : if NORM_HBM generate
        constant ROWB  : natural := NN*2;
        constant NBEAT : natural := NN/16;
        function align4k(n : natural) return natural is
        begin
          return ((n + 4095) / 4096) * 4096;
        end function;
        -- MUST AGREE with tools/hbm_map.py `norm_const_offset`, which is
        -- derived from the same two quantities (the store's CONST_STRIDE is
        -- BST_CNST_B = KC*QKVN*2 + 512 in `gb_real`).
        constant NORM_OFF : natural := align4k(n_gdn_blocks(SHAPE_BC)
                            * (SHAPE.conv_kernel*qkv_dim(SHAPE)*2 + 512));
        constant bad_norm_hbm_nn_not_16_multiple : natural := 0 - (NN mod 16);
        constant bad_norm_hbm_without_norm_real : natural
               := 0 - boolean'pos(not NORM_REAL);
        -- NORM_WIDE (plan 2026-12-02-jc-norm-wide Task 9).  SB = sub-beats per 256-bit
        -- beat (16 elements / NORM_LANES per cycle); 16 when narrow, so every count below
        -- is what it was.  NF_OUT = bursts outstanding: 2 narrow (unchanged), 4 wide,
        -- because a 16-beat burst drains in 16*SB cycles, 32 at NORM_LANES 8, close to
        -- the first-beat latency.
        function sb_of(w : boolean) return positive is
        begin
          if w then return 16 / NORM_LANES; end if;
          return 16;
        end function;
        function nfo_of(w : boolean) return positive is
        begin
          if w then return 4; end if;
          return 2;
        end function;
        constant SB     : positive := sb_of(NORM_WIDE);
        constant NF_OUT : positive := nfo_of(NORM_WIDE);
        signal fa    : unsigned(32 downto 0) := (others => '0');
        signal rem_b : natural range 0 to NBEAT := 0;   -- beats not yet requested
        signal blen  : natural range 1 to 16 := 16;     -- the burst being requested
        signal outst : natural range 0 to NF_OUT+1 := 0;
        signal arv   : std_logic := '0';
        signal want  : std_logic := '0';
        signal hb    : std_logic_vector(255 downto 0) := (others => '0');
        signal hcnt  : natural range 0 to 16 := 0;
        signal el    : natural range 0 to NN := 0;
        signal we_r  : std_logic := '0';
        signal wa_r  : natural range 0 to NN-1 := 0;
        signal wd_r  : std_logic_vector(MANT_W-1 downto 0) := (others => '0');
        signal rrdy  : std_logic;
        -- the wide drain's registered face into rmsnorm_bf_mem's `w_g*` (NORM_WIDE)
        signal gwe_r : std_logic := '0';
        signal gwa_r : natural range 0 to NN-1 := 0;
        signal gwd_r : std_logic_vector(NORM_LANES*MANT_W-1 downto 0) := (others => '0');
      begin
        nw_we <= we_r;
        nw_wa <= std_logic_vector(to_unsigned(wa_r, LOG2N));
        nw_wd <= wd_r;
        nwg_we <= gwe_r;
        nwg_wa <= std_logic_vector(to_unsigned(gwa_r, LOG2N));
        nwg_wd <= gwd_r;
        nf_arvalid <= arv;
        nf_araddr  <= std_logic_vector(fa);
        nf_arlen   <= std_logic_vector(to_unsigned(blen - 1, 8));
        nf_want    <= want;
        -- Accept a beat when the holding register is empty or is writing its
        -- last element this cycle.
        rrdy <= '1' when want = '1' and nf_own = '1' and hcnt <= 1 else '0';
        nf_rready <= rrdy;

        fetch : process(clk) is
          variable o  : integer;
          variable to4k, l : natural;
        begin
          if rising_edge(clk) then
            we_r <= '0';
            gwe_r <= '0';
            if we_r = '1' and wa_r = NN-1 then
              wbusy <= '0';
            end if;
            if gwe_r = '1' and gwa_r = NN-NORM_LANES then
              wbusy <= '0';
            end if;
            if rst = '1' then
              want <= '0'; arv <= '0'; rem_b <= 0; outst <= 0;
              hcnt <= 0; el <= 0; wbusy <= '0'; nerr <= '0';
            elsif tk = '1' then
              -- `nrow` was latched on the edge that raised `tk`.
              fa    <= unsigned(bst_const_base) + to_unsigned(NORM_OFF, 33)
                       + to_unsigned(nrow*ROWB, 33);
              rem_b <= NBEAT; outst <= 0; arv <= '0';
              hcnt  <= 0; el <= 0;
              want  <= '1'; wbusy <= '1'; nerr <= '0';
            else
              o := outst;
              -- AR: the address is held stable while ARVALID is up.
              if arv = '1' then
                if nf_arready = '1' then
                  arv   <= '0';
                  fa    <= fa + to_unsigned(blen*32, 33);
                  rem_b <= rem_b - blen;
                  o     := o + 1;
                end if;
              elsif want = '1' and nf_own = '1' and rem_b > 0 and outst < NF_OUT then
                to4k := (4096 - to_integer(fa(11 downto 0))) / 32;
                l := 16;
                if rem_b < l then l := rem_b; end if;
                if to4k < l then l := to4k; end if;
                blen <= l;
                arv  <= '1';
              end if;
              -- Drain the holding register, one element per cycle.
              if hcnt > 0 and NORM_WIDE then
                -- NORM_WIDE: NORM_LANES elements a cycle, element `el` in lane 0.
                gwe_r <= '1';
                gwa_r <= el;
                gwd_r <= hb(NORM_LANES*MANT_W-1 downto 0);
                hb    <= std_logic_vector(to_unsigned(0, NORM_LANES*MANT_W))
                         & hb(255 downto NORM_LANES*MANT_W);
                el    <= el + NORM_LANES;
                hcnt  <= hcnt - 1;
              elsif hcnt > 0 then
                we_r <= '1';
                wa_r <= el;
                wd_r <= hb(MANT_W-1 downto 0);
                hb   <= std_logic_vector(to_unsigned(0, MANT_W)) & hb(255 downto MANT_W);
                el   <= el + 1;
                hcnt <= hcnt - 1;
              end if;
              -- R: a new beat overrides the shift above.
              if nf_rvalid = '1' and rrdy = '1' then
                hb   <= nf_rdata;
                hcnt <= SB;
                if nf_rlast = '1' then o := o - 1; end if;
                if nf_rresp /= "00" then nerr <= '1'; end if;
              end if;
              outst <= o;
              if want = '1' and rem_b = 0 and outst = 0 and arv = '0' then
                want <= '0';
              end if;
            end if;
            assert not (r_go = '1' and wbusy = '1')
              report "llama_top: OP_VEC_NORM started while the HBM gain fetch "
                   & "was still running."
              severity failure;
          end if;
        end process;
      end generate;

      nproc : process(clk) is
        type st_t is (S_IDLE, S_RD, S_GO, S_RUN, S_WR, S_DONE);
        variable st : st_t := S_IDLE;
        variable n  : natural := 0;
        variable k  : natural := 0;
        -- The WRITE-BACK counter, separate from `k`.  With a flat `o_mant`
        -- port one counter served both the read of `ov` and the write into
        -- the region file, because they happened in the same cycle.  The
        -- unit's `o` bank answers ONE EDGE after the address is presented, so
        -- the address issue (`k`) and the region write (`kw`) are two cycles
        -- apart and cannot share a counter.
        variable kw : natural := 0;
        variable oe : integer := 0;
        variable ssq : unsigned(63 downto 0) := (others => '0');
        variable sqp : signed(2*MANT_W-1 downto 0);
        -- NORM_WIDE: beats per pass, and the beat's first lane inside the group port.
        variable ng    : natural range 0 to NN := 0;
        variable lane0 : natural range 0 to LANES-1 := 0;
        variable xs    : signed(MANT_W-1 downto 0);
      begin
        if rising_edge(clk) then
          tk    <= '0';
          p_pub <= '0';
          r_go <= '0';
          x_we <= '0';
          if NORM_WIDE then
            xg_we  <= '0';
            nrr_en <= '0';
            nrw_we <= '0';
          end if;
          ur_en(NUNIT+vi) <= '0';
          uw_en(NUNIT+vi) <= '0';
          if rst = '1' then
            st := S_IDLE; rdy <= '1'; dn <= '0'; k := 0; kw := 0;
            -- The read pipeline is cleared here as well as at the end of
            -- S_WR, so a reset taken mid-write-back cannot leave a stale
            -- `rav_d` that writes one region word on the next norm op.
            rav <= '0'; rav_d <= '0';
          else
            case st is
              when S_IDLE =>
                if v_start(vi) = '1' and rdy = '1' then
                  tk  <= '1';
                  rdy <= '0';
                  n   := to_integer(v_n);
                  -- NOT PADDED.  Zero-padding a short vector changes the mean
                  -- square, so it would be a wrong number and not a wasted
                  -- cycle.  Every OP_VEC_NORM in the schedule is `s.hidden`.
                  assert n = NN
                    report "llama_top: the norm op was issued with n = "
                         & integer'image(n) & ", but the rmsnorm_bf_mem "
                         & "instance "
                         & "is elaborated at N = " & integer'image(NN)
                         & ".  A norm of a different length needs its own "
                         & "instance; padding this one changes the mean "
                         & "square."
                    severity failure;
                  r_xe <= to_integer(v_exp_a);
                  -- The norm ROW, by value, for the gain load that starts on
                  -- the next edge (`tk`).  See `nsel`.
                  nrow <= to_integer(v_cb(15 downto 0));
                  if to_integer(v_cb(15 downto 0)) < NW_N then
                    nrow_c <= to_integer(v_cb(15 downto 0));
                  else
                    nrow_c <= 0;
                  end if;
                  k    := 0;
                  ssq  := (others => '0');
                  ng   := n / NORM_LANES;
                  st   := S_RD;
                end if;

              -- Two edges of read latency, and the loop runs to n+1 so the
              -- pipeline drains.  See READ_LATENCY in the region-file header.
              when S_RD =>
                -- NORM_WIDE (plan 2026-12-02-jc-norm-wide Task 8): `gsr`'s wide S_RD.
                -- Beat k reads the group READ port at `(k*NORM_LANES)/LANES`, region
                -- `v_reg_a` (cm_rega), and two edges later writes NORM_LANES words of
                -- `x_rdata` into every bank of the unit's `x` at element (k-2)*NORM_LANES.
                -- The magnitude tap adds the beat's NORM_LANES squares: an exact integer
                -- sum, so its order is immaterial, and it is observation only.
                if NORM_WIDE then
                  if k < ng then
                    nrr_en   <= '1';
                    nrr_addr <= to_unsigned((k*NORM_LANES)/LANES, GA_W);
                  end if;
                  if k >= 2 then
                    lane0 := ((k-2)*NORM_LANES) mod LANES;
                    xg_we <= '1';
                    xg_wa <= std_logic_vector(to_unsigned((k-2)*NORM_LANES, LOG2N));
                    for i in 0 to NORM_LANES-1 loop
                      xs := signed(x_rdata((lane0+i+1)*MANT_W-1 downto (lane0+i)*MANT_W));
                      xg_wd((i+1)*MANT_W-1 downto i*MANT_W) <= std_logic_vector(xs);
                      sqp := xs * xs;
                      ssq := ssq + unsigned(resize(sqp, 64));
                    end loop;
                  end if;
                  if k = ng+1 then
                    k := 0;
                    p_pub <= '1';
                    p_ssq <= ssq;
                    p_n   <= to_unsigned(n, 16);
                    st := S_GO;
                  else
                    k := k + 1;
                  end if;
                else
                if k < n then
                  ur_en(NUNIT+vi)   <= '1';
                  ur_reg(NUNIT+vi)  <= to_integer(unsigned(v_reg_a(6 downto 0)));
                  ur_addr(NUNIT+vi) <= k;
                end if;
                if k >= 2 then
                  -- STRAIGHT INTO THE UNIT'S `x` BANK.  TRACK RMSWIRE.  This
                  -- pass already produced exactly one word per cycle in
                  -- ascending element order -- that is what made a memory
                  -- port free on this side -- so the write target changes
                  -- from a register (`xw(k-2)`) to a bank address and
                  -- nothing else moves.  `x_we`, `x_wa` and `x_wd` are all
                  -- registered here, so the enable, the address and the datum
                  -- reach the bank on the SAME edge and cannot drift apart.
                  --
                  -- Residency for `x` is not a race and does not need the
                  -- interlock `w` needs: the last word is written on the edge
                  -- ending S_GO, and the unit's pass 1 does not read address
                  -- 0 until two edges after that.
                  x_we <= '1';
                  x_wa <= std_logic_vector(to_unsigned(k-2, LOG2N));
                  x_wd <= std_logic_vector(el_rdata);
                  sqp := el_rdata * el_rdata;
                  ssq := ssq + unsigned(resize(sqp, 64));
                end if;
                if k = n+1 then
                  k := 0;
                  p_pub <= '1';
                  p_ssq <= ssq;
                  p_n   <= to_unsigned(n, 16);
                  st := S_GO;
                else
                  k := k + 1;
                end if;
                end if;

              -- One cycle of `start`, AND THE GAIN-LOAD INTERLOCK.
              --
              -- TRACK RMSWIRE.  `x` residency is guaranteed by construction
              -- (the read pass above ends before this state), but `w`
              -- residency is not: the gain streams in at one element per
              -- cycle from the completion of the PREVIOUS norm op, and the
              -- unit's pass 2 reads `NORM_LANES` elements per cycle from
              -- element 0 upward.  That is a race, not a phase separation.
              --
              -- Holding `start` here converts it into a phase separation
              -- again, at the cost of a stall that MEASURES ZERO at the
              -- shipping shape.  It is the cheapest possible fix and it is
              -- the only one that does not depend on a cycle-count argument
              -- surviving every future change to the sequencer, to
              -- `NORM_LANES`, or to `GW`.
              --
              -- The alternative that was NOT taken: gate on the unit's
              -- `w_active` tap (which is why the tap exists and is wired to
              -- `r_wact`).  That would let the load overlap pass 1 and the
              -- rsqrt and recover the 1 + 1/LANES margin -- but it needs the
              -- writer to stay AHEAD of a reader that is LANES times faster,
              -- which is an element-by-element deadline and not a state
              -- boundary.  `wbusy` is a single bit that is either true or
              -- false; that is the difference between a check with teeth and
              -- an argument.
              when S_GO =>
                if wbusy = '0' then
                  r_go <= '1';
                  st   := S_RUN;
                end if;

              when S_RUN =>
                if r_done = '1' then
                  -- `o_exp` is set in S_SHIFT2 and held; captured at the
                  -- completion instant anyway, so nothing downstream depends
                  -- on how long the unit holds it.
                  oe := r_oe;
                  k  := 0;
                  kw := 0;
                  st := S_WR;
                end if;

              -- THE WRITE-BACK, NOW A TWO-DEEP READ PIPELINE.  TRACK RMSWIRE.
              --
              -- `ov` was the unit's flat output REGISTER, so an address and
              -- its datum were available in the same cycle.  The `o` bank
              -- answers ONE EDGE after the address is on the port, which for
              -- a register-driven address means TWO cycles in this process:
              -- `o_ra <= k` at cycle t puts k on the port at t+1 and the word
              -- on `o_rd` at t+2.
              --
              -- `rav` -> `rav_d` is that two-cycle delay written as a valid
              -- pipeline rather than as an index offset, which is the form
              -- that cannot go off by one silently: `rav_d` and `o_rd` are
              -- derived from the SAME cycle's `o_ra`, so a `rav_d` seen high
              -- means the word beside it is the one `kw` wants.  The unit is
              -- idle across this whole pass, so nothing is moving underneath.
              when S_WR =>
                -- NORM_WIDE: `gsr`'s wide S_WR.  `o_ra = k*NORM_LANES` puts every `o` bank
                -- at that offset on `o_gd` two cycles later (rav -> rav_d, as below), and
                -- the beat goes out on the group WRITE port with NORM_LANES byte-lanes
                -- enabled at lane0, to the D-vec destination `v_reg_d`.
                if NORM_WIDE then
                  if k < ng then
                    o_ra <= std_logic_vector(to_unsigned(k*NORM_LANES, LOG2N));
                    rav  <= '1';
                    k    := k + 1;
                  else
                    rav  <= '0';
                  end if;
                  rav_d <= rav;
                  if rav_d = '1' then
                    lane0    := (kw*NORM_LANES) mod LANES;
                    nrw_we   <= '1';
                    nrw_addr <= to_unsigned((kw*NORM_LANES)/LANES, GA_W);
                    for i in 0 to LANES-1 loop
                      if i >= lane0 and i < lane0 + NORM_LANES then
                        nrw_be(i) <= '1';
                        nrw_data((i+1)*MANT_W-1 downto i*MANT_W)
                          <= o_gd((i-lane0+1)*MANT_W-1 downto (i-lane0)*MANT_W);
                      else
                        nrw_be(i) <= '0';
                        nrw_data((i+1)*MANT_W-1 downto i*MANT_W) <= (others => '0');
                      end if;
                    end loop;
                    if kw = ng-1 then kw := 0; st := S_DONE;
                    else kw := kw + 1; end if;
                  end if;
                else
                if k < n then
                  o_ra <= std_logic_vector(to_unsigned(k, LOG2N));
                  rav  <= '1';
                  k    := k + 1;
                else
                  rav  <= '0';
                end if;
                rav_d <= rav;
                if rav_d = '1' then
                  uw_en(NUNIT+vi)   <= '1';
                  uw_reg(NUNIT+vi)  <= to_integer(unsigned(v_reg_d(6 downto 0)));
                  uw_addr(NUNIT+vi) <= kw;
                  uw_data(NUNIT+vi) <= signed(o_rd);
                  if kw = n-1 then kw := 0; st := S_DONE;
                  else kw := kw + 1; end if;
                end if;
                end if;

              when S_DONE =>
                dn   <= '1';
                yexp <= to_signed(oe, EXP_W);
                if v_ack(vi) = '1' then
                  dn  <= '0';
                  rdy <= '1';
                  st  := S_IDLE;
                end if;
            end case;
          end if;
        end if;
      end process;

      -- THE NORM'S CYCLE CHECK (plan 2026-12-02-jc-norm-wide Task 10).  SIMULATION ONLY
      -- (translate_off): it drives nothing.  NORM_WIDE moves cycles and must not move a
      -- value, so the value rows cannot see a wide arm that silently fell back to one element
      -- a cycle, or a gain drain with bubbles: they would pass, slow.  This names each phase
      -- of every norm op and refuses the phases the spec's model fixes exactly:
      --   rd_end   = NB + 2     (S_RD, NB = NN or NN/NORM_LANES beats)
      --   wr       = NB + 4     (S_WR, r_done to dn)
      --   drain    <= NB + DRAIN_SLACK, from the first gain beat to `wbusy` falling: the
      --              drain moves NN/NB elements a cycle, plus at most one cycle per HBM
      --              beat of refill gap (DRAIN_SLACK = NN/16).  A one-element-a-cycle drain
      --              under NORM_WIDE takes NN and fails it at every NORM_LANES >= 2.
      --   gain     = NB writes into the unit's `w` bank between the accept and `r_go`
      --              (NORM_HBM): `wbusy` falling early lets the run start with the gain
      --              short, and S_GO's interlock cannot see it because it reads `wbusy`
      --              itself (sim/mutate_norm_wide.sh M12, which survived without this).
      -- One NORMW_CYC line per op: the spike's NORMPROBE, kept.
      -- pragma translate_off
      ncyc : process(clk) is
        constant NB          : positive := NN / norm_grp(NORM_WIDE);
        constant DRAIN_SLACK : natural  := NN / 16;
        variable cyc : natural := 0;
        variable t_tk, t_f, t_rd, t_wb, t_go, t_rdn : natural := 0;
        variable seen_f : boolean := false;
        variable wb_d, dn_d : std_logic := '0';
        variable nf_f, nf_m : natural := 0;   -- NORM_FUSE: this op's fuse pulses
        variable gw_n : natural := 0;
        -- the HBM first-beat time means nothing without NORM_HBM (the table loader)
        function nw_img(h : boolean; v : integer) return string is
        begin
          if h then return integer'image(v); end if;
          return "n/a";
        end function;
      begin
        if rising_edge(clk) then
          cyc := cyc + 1;
          if rst = '1' then
            seen_f := false; wb_d := '0'; dn_d := '0';
          else
            if tk = '1' then t_tk := cyc; seen_f := false; gw_n := 0; nf_f := 0; nf_m := 0; end if;
            if r_fused = '1' then nf_f := nf_f + 1; end if;
            if r_fmiss = '1' then nf_m := nf_m + 1; end if;
            if (NORM_WIDE and nwg_we = '1') or (not NORM_WIDE and nw_we = '1') then
              gw_n := gw_n + 1;
            end if;
            if NORM_HBM and not seen_f and nf_rvalid = '1' and nf_rready = '1' then
              t_f := cyc; seen_f := true;
            end if;
            if p_pub = '1' then t_rd := cyc; end if;
            if wb_d = '1' and wbusy = '0' then t_wb := cyc; end if;
            if r_go = '1' then
              t_go := cyc;
              assert not NORM_HBM or gw_n = NB
                report "llama_top: the norm unit started with " & integer'image(gw_n)
                     & " of its " & integer'image(NB) & " gain writes landed."
                severity failure;
            end if;
            if r_done = '1' then t_rdn := cyc; end if;
            if dn = '1' and dn_d = '0' then
              report "llama_top: NORMW_CYC N " & integer'image(NN)
                   & " L " & integer'image(NORM_LANES)
                   & " wide " & boolean'image(NORM_WIDE)
                   & " rd_end " & integer'image(t_rd - t_tk)
                   & " first_gain " & nw_img(NORM_HBM, t_f - t_tk)
                   & " wbusy_fall " & integer'image(t_wb - t_tk)
                   & " go " & integer'image(t_go - t_tk)
                   & " unit " & integer'image(t_rdn - t_go)
                   & " wr " & integer'image(cyc - t_rdn)
                   & " tk_to_dn " & integer'image(cyc - t_tk)
                severity note;
              -- NORM_FUSE: every norm op writes all NN words of x exactly once (S_RD), so
              -- every op must take the load-time sum.  A miss is a broken contract here,
              -- even though the unit's fallback keeps the values right.
              if NORM_FUSE then
                report "llama_top: NORMFUSE_OP fused " & integer'image(nf_f)
                     & " miss " & integer'image(nf_m)
                     & " unit " & integer'image(t_rdn - t_go) severity note;
                assert nf_f = 1 and nf_m = 0
                  report "llama_top: NORM_FUSE: a norm op did not take the load-time sum of "
                       & "squares (fused " & integer'image(nf_f) & ", miss "
                       & integer'image(nf_m) & ")." severity failure;
              else
                assert nf_f = 0 and nf_m = 0
                  report "llama_top: fuse pulses without NORM_FUSE" severity failure;
              end if;
              assert t_rd - t_tk = NB + 2
                report "llama_top: the norm's read phase took "
                     & integer'image(t_rd - t_tk) & " cycles, the model says "
                     & integer'image(NB + 2) & "." severity failure;
              assert cyc - t_rdn = NB + 4
                report "llama_top: the norm's write-back took "
                     & integer'image(cyc - t_rdn) & " cycles, the model says "
                     & integer'image(NB + 4) & "." severity failure;
              assert not NORM_HBM or t_wb - t_f <= NB + DRAIN_SLACK
                report "llama_top: the norm's HBM gain drain took "
                     & integer'image(t_wb - t_f) & " cycles from its first beat, "
                     & "the bound is " & integer'image(NB + DRAIN_SLACK)
                     & ".  It is draining narrower than NORM_LANES, or starving."
                severity failure;
            end if;
            wb_d := wbusy; dn_d := dn;
          end if;
        end if;
      end process;
      -- pragma translate_on
    end generate;

    -- ====================================================================
    -- THE REAL SwiGLU ON THE D-VEC SWG OP.  SWG_REAL only.  Added 2026-09-19.
    --
    -- `rtl/swiglu_mem.vhd` is rtl/swiglu.vhd's Q12 silu(g)*u (sigmoid_q from
    -- fixed_pkg, verified against ref/test_swiglu.c) behind word-stream
    -- ports into block RAM, with rtl/bfp_pack.vhd's pack folded in; it is
    -- asserted bit-identical to the shipping `swiglu -> vec_mem -> bfp_pack`
    -- chain of engine_shared.vhd by sim/tb_swiglu_mem.vhd at every gate run,
    -- at N = 128 and at N = 12288.  This adapter translates seq_vec_issue's
    -- by-value protocol to it, on `gvr`'s pattern, and is deliberately the
    -- SAME SHAPE as `gvr`'s `nproc` so that the two can be read side by side:
    --   S_IDLE  accept: latch n and BOTH exponents (seam rule 1).
    --   S_RD    two passes over the region file, pass 0 streams src (G) into
    --           the unit's g bank and pass 1 streams src2 (U) into its u
    --           bank, one word per cycle, consumed at k-2 (seam rule 3).
    --           Each pass drains fully before the next, so the (region,
    --           address) pair in flight always belongs to the pass that
    --           issued it -- the same rule the stub's two passes obey.
    --   S_GO    one cycle of `start`.  No load interlock: unlike the norm's
    --           gain, both operands are streamed by THIS process before
    --           `start`, so residency is by construction.
    --   S_RUN   wait for the unit's `done`; capture o_exp.
    --   S_WR    read the output bank word by word (one-edge latency, the
    --           same two-deep valid pipeline as `gvr`) into dst.
    --   S_DONE  hold `done` as a level until v_ack (seam rule 2).
    --
    -- THE PUBLISHED EXPONENT IS THE UNIT'S, `Q - shift`.  Data-driven, as a
    -- real engine's is and as the stub's comment at S_DONE says a real engine
    -- would be; it depends on both source captures through the values, so a
    -- stale capture is still a WRONG number rather than a repeat.  The stub
    -- asserted `v_reg_b /= x"FF"` because its exponent formula READ v_exp_b;
    -- here the unit reads v_exp_b for the u conversion, so the same absence
    -- would silently convert U at exponent 0 -- the assert is kept.
    --
    -- ELABORATION PINS.  swiglu_mem's data ports are 16-bit and its address
    -- ports are clog2(N) wide; MANT_W = 16 is pinned two-sided with the
    -- out-of-range-natural idiom (Vivado ignores `severity failure`), and
    -- the issued n is asserted against NN at run time in simulation.
    -- ====================================================================
    gsr : if SWG_REAL and vi = V_SWG generate
      constant NN : positive := SHAPE.ffn;
      -- Two-sided: negative either way is an out-of-range natural, which is
      -- an elaboration error in both GHDL and Vivado.
      constant bad_swg_mant_w_below_16 : natural := MANT_W - 16;
      constant bad_swg_mant_w_above_16 : natural := 16 - MANT_W;

      -- Local, not util_pkg.clog2, for the reason `gvr`'s `log2c` records:
      -- the area-draw extraction harness compiles this block outside
      -- llama_top with a narrower use-clause set.  Same body.
      function log2c(n : positive) return natural is
        variable m : natural;
        variable r : natural := 0;
      begin
        if n <= 1 then return 0; end if;
        m := n - 1;
        for i in 1 to 31 loop
          if m > 0 then m := m / 2; r := r + 1; end if;
        end loop;
        return r;
      end function;
      constant LOG2N : natural := log2c(NN);

      signal rdy  : std_logic := '1';
      signal dn   : std_logic := '0';
      signal tk   : std_logic := '0';
      signal yexp : signed(EXP_W-1 downto 0) := (others => '0');

      -- The two input word streams, driven by S_RD.
      signal g_we, u_we : std_logic := '0';
      signal g_wa, u_wa : std_logic_vector(LOG2N-1 downto 0) := (others => '0');
      signal g_wd, u_wd : std_logic_vector(MANT_W-1 downto 0) := (others => '0');
      signal r_ge, r_ue : integer := 0;
      -- The output word stream, driven by S_WR.
      signal o_ra   : std_logic_vector(LOG2N-1 downto 0) := (others => '0');
      signal o_rd   : std_logic_vector(MANT_W-1 downto 0);
      -- THE WIDE FACE, SWG_WIDE only.  `gw_*` is swiglu_mem's group write
      -- (SWG_LANES elements of BOTH operands in one beat, straight out of
      -- the region file's group read) and `o_gd` is its group read-back.
      signal gw_we  : std_logic := '0';
      signal gw_addr : std_logic_vector(LOG2N-1 downto 0) := (others => '0');
      signal gw_g   : std_logic_vector(SWG_LANES*MANT_W-1 downto 0)
                    := (others => '0');
      signal gw_u   : std_logic_vector(SWG_LANES*MANT_W-1 downto 0)
                    := (others => '0');
      signal o_gd   : std_logic_vector(SWG_LANES*MANT_W-1 downto 0);
      signal rav    : std_logic := '0';
      signal rav_d  : std_logic := '0';
      signal r_go   : std_logic := '0';
      signal r_done : std_logic;
      signal r_oe   : integer;
    begin
      v_ready(vi) <= rdy;
      v_done(vi)  <= dn;
      v_taken(vi) <= tk;
      v_err(vi)   <= '0';
      v_y_exp((vi+1)*EXP_W-1 downto vi*EXP_W) <= std_logic_vector(yexp);

      swsay : if SHOUT generate
        process is
        begin
          report "llama_top: the D-vec swiglu is the REAL swiglu_mem at N = "
               & integer'image(NN) & " (Q12 silu(g)*u, packed; "
               & "tools/ref9b/vec_oracle.swg_real is its model)."
            severity note;
          wait;
        end process;
      end generate;

      u_swg : entity work.swiglu_mem
        generic map(N => NN, Q => 12, LANES => SWG_LANES, WIDE_IO => SWG_WIDE)
        port map(
          clk => clk, rst => rst, start => r_go,
          g_we => g_we, g_waddr => g_wa, g_wdata => g_wd, g_exp => r_ge,
          u_we => u_we, u_waddr => u_wa, u_wdata => u_wd, u_exp => r_ue,
          gw_we => gw_we, gw_addr => gw_addr, gw_g => gw_g, gw_u => gw_u,
          o_gdata => o_gd,
          done => r_done,
          o_raddr => o_ra, o_rdata => o_rd, o_exp => r_oe,
          o_shift => open, o_maxabs => open);

      sproc : process(clk) is
        type st_t is (S_IDLE, S_RD, S_GO, S_RUN, S_WR, S_DONE);
        variable st   : st_t := S_IDLE;
        variable n    : natural := 0;
        variable k    : natural := 0;
        variable kw   : natural := 0;
        variable pass : natural range 0 to 1 := 0;
        variable oe   : integer := 0;
        -- SWG_WIDE only.  `ng` is the beat count of BOTH the one-pass load
        -- and the write-back; `lane0` is the beat's offset inside the
        -- LANES-wide group.  Both are `natural range`s so an overrun is a
        -- loud range error rather than a silently wrapped index, which is
        -- the discipline `ga_real`'s "NO CLAMP on rword" comment states.
        variable ng    : natural range 0 to NN := 0;
        variable lane0 : natural range 0 to LANES-1 := 0;
      begin
        if rising_edge(clk) then
          tk   <= '0';
          r_go <= '0';
          g_we <= '0';
          u_we <= '0';
          gw_we  <= '0';
          swr_en <= '0';
          sw_we  <= '0';
          ur_en(NUNIT+vi) <= '0';
          uw_en(NUNIT+vi) <= '0';
          if rst = '1' then
            st := S_IDLE; rdy <= '1'; dn <= '0'; k := 0; kw := 0; pass := 0;
            rav <= '0'; rav_d <= '0';
          else
            case st is
              when S_IDLE =>
                if v_start(vi) = '1' and rdy = '1' then
                  tk  <= '1';
                  rdy <= '0';
                  n   := to_integer(v_n);
                  -- NOT PADDED: a padded vector changes the pack's max.
                  assert n = NN
                    report "llama_top: the swiglu op was issued with n = "
                         & integer'image(n) & ", but the swiglu_mem instance "
                         & "is elaborated at N = " & integer'image(NN)
                         & ".  Every OP_VEC_SWG in the schedule is s.ffn."
                    severity failure;
                  assert v_reg_b /= x"FF"
                    report "llama_top: an OP_VEC_SWG descriptor named no "
                         & "src2, so U would be converted at a fabricated "
                         & "exponent 0."
                    severity error;
                  r_ge <= to_integer(v_exp_a);
                  r_ue <= to_integer(v_exp_b);
                  k    := 0;
                  pass := 0;
                  -- Exact by CHK_SWG_WIDE and by the `n = NN` assert above:
                  -- swiglu_mem pins `N mod LANES = 0`, so `n / SWG_GRP` has
                  -- no remainder and there is no partial final beat.
                  ng   := n / SWG_GRP;
                  st   := S_RD;
                end if;

              -- Two edges of read latency; the loop runs to n+1 and drains
              -- before the pass counter moves.  See READ_LATENCY in the
              -- region-file header.
              when S_RD =>
                if SWG_WIDE then
                  -- ========================================================
                  -- ONE PASS, SWG_GRP ELEMENTS WIDE.  The group read port
                  -- takes ONE address and returns LANES words of `v_reg_a`
                  -- on `x_rdata` AND LANES words of `v_reg_b` on `e_rdata`
                  -- in the same cycle, and G and U ARE `v_reg_a` and
                  -- `v_reg_b`.  So the narrow arm's two serial passes of
                  -- `n + 2` collapse to ONE of `ng + 2`, `ng = n/SWG_GRP`.
                  --
                  -- The read latency is the SAME two edges the element port
                  -- has, and for the same reason (the address is registered
                  -- here, `memp` registers the data), so the `k >= 2`
                  -- consumption offset is carried over unchanged.
                  --
                  -- `lane0` is where this beat's SWG_GRP elements sit inside
                  -- the LANES-wide group.  It is identically 0 when
                  -- SWG_GRP = LANES, which is the card and every bench row
                  -- here; the general case exists because CHK_SWG_WIDE
                  -- admits SWG_LANES < LANES, and it is TRACK WIDEDRAIN's
                  -- `lane0` cursor for the same reason.
                  if k < ng then
                    swr_en   <= '1';
                    swr_addr <= to_unsigned((k*SWG_GRP)/LANES, GA_W);
                  end if;
                  if k >= 2 then
                    lane0 := ((k-2)*SWG_GRP) mod LANES;
                    gw_we   <= '1';
                    gw_addr <= std_logic_vector(
                                 to_unsigned((k-2)*SWG_GRP, LOG2N));
                    for i in 0 to SWG_GRP-1 loop
                      gw_g((i+1)*MANT_W-1 downto i*MANT_W)
                        <= x_rdata((lane0+i+1)*MANT_W-1
                                   downto (lane0+i)*MANT_W);
                      gw_u((i+1)*MANT_W-1 downto i*MANT_W)
                        <= e_rdata((lane0+i+1)*MANT_W-1
                                   downto (lane0+i)*MANT_W);
                    end loop;
                  end if;
                  if k = ng+1 then
                    k  := 0;
                    st := S_GO;
                  else
                    k := k + 1;
                  end if;
                else
                if k < n then
                  ur_en(NUNIT+vi)   <= '1';
                  ur_reg(NUNIT+vi)  <= to_integer(unsigned(v_reg_a(6 downto 0)))
                                  when pass = 0
                                  else to_integer(unsigned(v_reg_b(6 downto 0)));
                  ur_addr(NUNIT+vi) <= k;
                end if;
                if k >= 2 then
                  -- Straight into the unit's bank; enable, address and datum
                  -- are all registered here so they reach it on one edge.
                  if pass = 0 then
                    g_we <= '1';
                    g_wa <= std_logic_vector(to_unsigned(k-2, LOG2N));
                    g_wd <= std_logic_vector(el_rdata);
                  else
                    u_we <= '1';
                    u_wa <= std_logic_vector(to_unsigned(k-2, LOG2N));
                    u_wd <= std_logic_vector(el_rdata);
                  end if;
                end if;
                if k = n+1 then
                  k := 0;
                  if pass = 0 then
                    pass := 1;
                  else
                    st := S_GO;
                  end if;
                else
                  k := k + 1;
                end if;
                end if;

              -- Both banks are resident: the last u word was registered on
              -- the edge that ended S_RD and lands on this one, and the
              -- unit's first bank read is two edges after `start`.
              when S_GO =>
                r_go <= '1';
                st   := S_RUN;

              when S_RUN =>
                if r_done = '1' then
                  oe := r_oe;
                  k  := 0;
                  kw := 0;
                  st := S_WR;
                end if;

              -- The write-back: the same two-deep read pipeline as `gvr`'s
              -- S_WR.  `rav_d` and `o_rd` derive from the same cycle's
              -- `o_ra`, so a `rav_d` seen high means the word beside it is
              -- the one `kw` wants.
              when S_WR =>
                if SWG_WIDE then
                  -- ========================================================
                  -- THE WRITE-BACK ON THE GROUP WRITE PORT.  `o_gdata` is
                  -- the unit's SWG_LANES output banks at one offset with
                  -- the SAME one-edge latency `o_rdata` has -- it is the
                  -- same read of the same banks -- so the `rav`/`rav_d`
                  -- two-deep pipeline is carried over unchanged and only
                  -- the stride and the width differ.
                  --
                  -- `w_be` IS COMPUTED FROM `n` AND NOT TIED HIGH.  At the
                  -- card and at every bench shape SWG_GRP divides `n` (the
                  -- unit pins `N mod LANES = 0` and the adapter asserts
                  -- `n = NN`), so the tail term is provably never false --
                  -- said out loud in the write-up, and the mutant that
                  -- removes it is reported as NOT BITING under its own
                  -- name.  It is here because a lane enabled past `n`
                  -- writes ELEMENTS NOBODY READS, which no value landmark
                  -- can see and only `wsump`'s write hash can.
                  if k < ng then
                    o_ra <= std_logic_vector(to_unsigned(k*SWG_GRP, LOG2N));
                    rav  <= '1';
                    k    := k + 1;
                  else
                    rav  <= '0';
                  end if;
                  rav_d <= rav;
                  if rav_d = '1' then
                    lane0   := (kw*SWG_GRP) mod LANES;
                    sw_we   <= '1';
                    sw_addr <= to_unsigned((kw*SWG_GRP)/LANES, GA_W);
                    for i in 0 to LANES-1 loop
                      if i >= lane0 and i < lane0 + SWG_GRP
                         and (kw*SWG_GRP + i - lane0) < n then
                        sw_be(i) <= '1';
                        sw_data((i+1)*MANT_W-1 downto i*MANT_W)
                          <= o_gd((i-lane0+1)*MANT_W-1
                                  downto (i-lane0)*MANT_W);
                      else
                        sw_be(i) <= '0';
                        sw_data((i+1)*MANT_W-1 downto i*MANT_W)
                          <= (others => '0');
                      end if;
                    end loop;
                    if kw = ng-1 then kw := 0; st := S_DONE;
                    else kw := kw + 1; end if;
                  end if;
                else
                if k < n then
                  o_ra <= std_logic_vector(to_unsigned(k, LOG2N));
                  rav  <= '1';
                  k    := k + 1;
                else
                  rav  <= '0';
                end if;
                rav_d <= rav;
                if rav_d = '1' then
                  uw_en(NUNIT+vi)   <= '1';
                  uw_reg(NUNIT+vi)  <= to_integer(unsigned(v_reg_d(6 downto 0)));
                  uw_addr(NUNIT+vi) <= kw;
                  uw_data(NUNIT+vi) <= signed(o_rd);
                  if kw = n-1 then kw := 0; st := S_DONE;
                  else kw := kw + 1; end if;
                end if;
                end if;

              when S_DONE =>
                dn   <= '1';
                yexp <= to_signed(oe, EXP_W);
                if v_ack(vi) = '1' then
                  dn  <= '0';
                  rdy <= '1';
                  st  := S_IDLE;
                end if;
            end case;
          end if;
        end if;
      end process;
    end generate;
  end generate;

  -- ======================================================================
  -- UNIT A.  BEHAVIOURAL when A_BEHAV.
  --
  -- The adapter half is REAL in both configurations and is where the D-to-A
  -- seam lives: latch the descriptor at `job_issue` (never at `u_start`),
  -- hold `n_rows`/`n_cols`/`w_exp`/`x_exp`/`out_mode` stable for the whole
  -- job, convert A's one-cycle `done` pulse into a level held until `u_ack`,
  -- and synthesise the `u_ready` that A does not have.
  --
  -- BEHAVIOURAL MODEL: y(r) = sat16( sum_c x(c)*wsyn(r,c,ord) >> out_shift ).
  -- The weights are synthetic.  A's arithmetic is verified by
  -- sim/run_matvec.sh and is NOT what this file is testing.
  -- ======================================================================
  ga_behav : if A_BEHAV generate
    signal rdy  : std_logic := '1';
    signal dn   : std_logic := '0';
    signal ep   : unsigned(EPOCH_W-1 downto 0) := (others => '0');
    signal yexp : signed(EXP_W-1 downto 0) := (others => '0');
    -- THE LOGITS EGRESS SEAM, producer half.  See the same two signals in
    -- `ga_real`.  This branch has no `y_we`, so it emits ONE row per beat
    -- with mask "0..01" and the FIFO's serialiser is the same code.
    signal j_smp    : std_logic := '0';
    signal smp_base : unsigned(31 downto 0) := (others => '0');
  begin
    u_ready(U_A) <= rdy;
    u_done(U_A)  <= dn;
    u_err(U_A)   <= '0';
    u_done_epoch((U_A+1)*EPOCH_W-1 downto U_A*EPOCH_W) <= std_logic_vector(ep);
    u_y_exp((U_A+1)*EXP_W-1 downto U_A*EXP_W) <= std_logic_vector(yexp);

    ap : process(clk) is
      type st_t is (S_IDLE, S_XRD, S_EXP, S_MUL, S_SDRAIN, S_DONE);
      variable st   : st_t := S_IDLE;
      variable xb   : buf_t(0 to REGMAX-1);
      -- THE LATCHED DESCRIPTOR.  Seam rule (1).
      variable j_src, j_dst, j_off, j_rows, j_cols, j_ord : natural := 0;
      variable j_shift : integer := 0;
      variable j_wexp  : integer := 0;
      variable j_live  : boolean := false;
      variable k, r    : natural := 0;
      variable acc     : integer := 0;
      variable sh      : integer := 0;
      variable xexp    : integer := 0;
    begin
      if rising_edge(clk) then
        ur_en(U_A) <= '0';
        uw_en(U_A) <= '0';
        smp_be_we  <= '0';
        if rst = '1' then
          st := S_IDLE; rdy <= '1'; dn <= '0'; j_live := false;
          smp_run <= '0'; smp_base <= tp_lm_base; j_smp <= '0';
        else
          if go = '1' then smp_base <= tp_lm_base; end if;
          -- Latch at job_issue.  NOT at u_start: u_start leads job_issue by
          -- one cycle and job_* still decodes the previous live bank there.
          if job_issue_oh(U_A) = '1' then
            j_src   := to_integer(job_src(6 downto 0));
            j_dst   := to_integer(job_dst(6 downto 0));
            j_off   := to_integer(job_dst_off(15 downto 0));
            j_rows  := to_integer(job_n_rows(15 downto 0));
            j_cols  := to_integer(job_n_cols(15 downto 0));
            j_ord   := to_integer(job_ordinal);
            j_shift := to_integer(job_out_shift(15 downto 0));
            j_wexp  := to_integer(job_w_exp(15 downto 0));
            j_live  := true;
            ep      <= job_epoch;
            rdy     <= '0';
            k       := 0;
            st      := S_XRD;
            if SMP_EN then
              j_smp <= job_flags(1);          -- FLG_TO_SMP, llama_map_pkg:102
            else
              j_smp <= '0';
            end if;
            -- Claim the exponent read port for THIS job's source, at the same
            -- instant the descriptor is latched.  A's sources are never the
            -- multi-segment region, so segment 0 is the whole story here; a
            -- source that could be R_QKV would have to infer the segment from
            -- the offset the way seq_opdec's MSEG mechanism does.
            a_exp_region <= job_src;
            a_exp_seg    <= "00";
          end if;

          case st is
            when S_IDLE => null;

            when S_XRD =>
              -- Two cycles of read latency; the loop runs to j_cols+1 and
              -- drains.  Consuming at k-1 reads the PREVIOUS unit's last
              -- result instead of this region's element 0, which is a
              -- timing-dependent wrong number and is exactly what
              -- sim/tb_llama_top.vhd's write-hash trace caught at
              -- completion 1.
              if k < j_cols then
                ur_en(U_A)   <= '1';
                ur_reg(U_A)  <= j_src;
                ur_addr(U_A) <= k;
              end if;
              if k >= 2 then xb(k-2) := el_rdata; end if;
              if k = j_cols+1 then
                k := 0;
                st := S_EXP;
              else
                k := k + 1;
              end if;

            when S_EXP =>
              -- x_exp comes out of the LOCK, not out of the descriptor: it is
              -- the producing job's captured exponent and it is part of the
              -- locked object.  This is the read half of hazard A3's fix.
              --
              -- `a_exp_region` was driven at the LATCH instant and has been
              -- stable ever since, and the lock's read is combinational, so
              -- this samples a value that has not moved.  Reading the port
              -- without owning it is what produced the first skew difference
              -- this bench found.
              assert exp_rd_valid = '1'
                report "llama_top: unit A read region "
                     & integer'image(to_integer(a_exp_region))
                     & "'s exponent before anything captured it."
                severity error;
              xexp := to_integer(exp_rd_data);
              r    := 0;
              st   := S_MUL;

            when S_MUL =>
              acc := 0;
              for c in 0 to REGMAX-1 loop
                if c < j_cols then
                  acc := acc + to_integer(xb(c)) * wsyn(r, c, j_ord);
                end if;
              end loop;
              if j_shift >= 0 and j_shift < 31 then
                sh := acc / (2**j_shift);
              else
                sh := acc;
              end if;
              if j_dst < NREGION then
                uw_en(U_A)   <= '1';
                uw_reg(U_A)  <= j_dst;
                uw_addr(U_A) <= j_off + r;
                uw_data(U_A) <= sat_m(sh);
              end if;
              -- THE LOGITS ROUTE.  The behavioural A has no `y_we`, so the
              -- beat is synthesised here: one row, s32, NOT the s16 the
              -- region write saturates to.  RAW `out_mode` emits s32 and
              -- narrowing the logit to 16 bits would change which row wins.
              if j_smp = '1' then
                smp_run    <= '1';
                smp_be_we  <= '1';
                smp_be_msk <= (0 => '1', others => '0');
                smp_be_idx <= smp_base + r;
                smp_be_dat <= (others => '0');
                smp_be_dat(31 downto 0)
                  <= std_logic_vector(to_signed(sh, 32));
                smp_yexp_i <= to_signed(j_wexp + xexp - j_shift, EXP_W);
              end if;
              if r = j_rows-1 then
                if j_smp = '1' then
                  smp_base <= smp_base + j_rows;
                  st := S_SDRAIN;
                else
                  st := S_DONE;
                end if;
              else
                r := r + 1;
              end if;

            when S_SDRAIN =>
              -- See the same state in `ga_real`: `done` on a FLG_TO_SMP job
              -- means the sampler has seen every logit, not that A stopped.
              smp_run <= '0';
              if smp_empty = '1' then st := S_DONE; end if;

            when S_DONE =>
              -- Seam rule (2): a LEVEL, held until u_ack.
              dn   <= '1';
              yexp <= to_signed(j_wexp + xexp - j_shift, EXP_W);
              if u_ack(U_A) = '1' then
                dn     <= '0';
                rdy    <= '1';
                j_live := false;
                st     := S_IDLE;
              end if;
          end case;
        end if;
      end if;
    end process;
  end generate;


  -- With the behavioural A there is no weight streamer, so the AXI masters
  -- are tied off rather than left floating.
  ga_tie : if A_BEHAV generate
    m_arvalid <= (others => '0');
    m_araddr  <= (others => '0');
    m_arlen   <= (others => '0');
    m_arsize  <= (others => '0');
    m_arburst <= (others => '0');
    m_rready  <= (others => '0');
  end generate;

  -- ======================================================================
  -- UNIT A.  THE REAL `matvec_int4`, and the D-to-A seam.
  --
  -- This adapter is the seam.  Everything it does is one of the three rules
  -- in the header, applied to a unit that meets none of D's conventions:
  --
  --  * A HAS NO `ready`.  seq_desc_fetch holds `u_start` until it sees one
  --    (:787) and refuses to issue while `u_done` is high.  The adapter
  --    synthesises `ready` from its own idle state.
  --
  --  * A's `done` IS A ONE-CYCLE PULSE WITH NO ACK (matvec_core.vhd:918-920).
  --    D's contract is a LEVEL held until `u_ack` (seq_desc_fetch.vhd:235).
  --    The adapter converts.
  --
  --  * A READS `n_rows`, `n_cols`, `w_exp`, `x_exp` AND `out_mode` LIVE for
  --    the whole job (matvec_core.vhd:639, :771, :912, :932-934).  Only
  --    `out_shift` is latched inside A.  So the adapter holds all six in its
  --    own registers, written once at `job_issue` and never again while the
  --    job runs.  Driving them from `job_*` would be defect class (a) with a
  --    multi-thousand-cycle exposure window.
  --
  --  * A's `y_we` HAS NO READY.  A stall LOSES a beat.  The sink below
  --    accepts every beat unconditionally into a buffer and drains afterwards,
  --    and raises `err_lost_beat` if a beat ever arrives outside the window
  --    or past the end of the buffer.  A beat cannot be refused, so the only
  --    honest design is one that cannot refuse.
  --
  --  * `cb_we` AND `start` MUST NOT SHARE AN EDGE.  matvec_core.vhd:565-571
  --    keeps an empty branch specifically as that interlock, and a `start` on
  --    the same edge as the last codebook write is silently DROPPED, not
  --    flagged.  S_CBGAP exists for that and for nothing else.
  --
  -- WHAT IS STILL SYNTHETIC: the weights.  The descriptor's base array past
  -- the 64-byte header is not fetched by `seq_desc_fetch` (its header,
  -- :113-115, "fetching it is remaining work"), so the adapter computes a
  -- per-step address block instead.  Whatever the memory returns at those
  -- addresses is what A multiplies.  A's ARITHMETIC is verified by
  -- sim/run_matvec.sh against its own oracle; what is verified HERE is the
  -- seam.
  -- ======================================================================
  ga_real : if not A_BEHAV generate
    -- ------------------------------------------------------------------
    -- THE CAPACITY OF THE FABRICATED BLOCK, AND WHY IT IS CHECKED.
    --
    -- The base below is SYNTHETIC (see the banner).  What was never stated is
    -- that it is also BOUNDED: port p is given exactly A_SUB_BYTES and the
    -- scale port whatever is left of A_JOB_STRIDE.  Nothing checked that a
    -- job fits, so a job needing more beats than that walked straight into
    -- port p+1's sub-region and read it as its own weights -- completing with
    -- done = 1, err = 0, having read the wrong bytes.  That is the same
    -- failure mode as the fabrication itself, one level down, and it is
    -- REACHABLE AT THE SHIPPING SHAPE rather than latent: DERIVED at
    -- Qwen3.5-9B (hidden 4096, ffn 12288), the FFN gate job is
    -- tiles*nblk = ceil(12288/4)*ceil(4096/32) = 3072*128 = 393,216 beats
    -- per port against A_SUB_BYTES/16 = 256, i.e. short by 1536x.
    --
    -- So this refuses instead.  It is NOT a fix for the fabrication and must
    -- not be read as one: a job that FITS is still reading whatever happens
    -- to be at a made-up address.  What it removes is the silence.
    -- ------------------------------------------------------------------
    -- One AXI beat on a weight port, in bytes.  The masters are 128 bits wide
    -- at this level (see the m_rdata port), and the same 16 appears in
    -- `sim/tb_llama_top.vhd`'s address decode.
    constant A_BEAT_B    : natural := 128 / 8;
    constant A_SUB_BEATS : natural := A_SUB_BYTES / A_BEAT_B;
    constant A_SCL_BEATS : natural :=
      (A_JOB_STRIDE - A_ROWS_IF * A_SUB_BYTES) / A_BEAT_B;

    signal rdy  : std_logic := '1';
    signal dn   : std_logic := '0';
    signal uerr : std_logic := '0';
    signal ep   : unsigned(EPOCH_W-1 downto 0) := (others => '0');
    signal yexp : signed(EXP_W-1 downto 0) := (others => '0');

    signal mv_start : std_logic := '0';
    signal mv_done, mv_err, mv_sat : std_logic;
    signal r_rows, r_cols, r_shift, r_wexp, r_xexp : std_logic_vector(31 downto 0)
         := (others => '0');
    signal r_mode  : std_logic_vector(1 downto 0) := "00";
    signal r_wbase : std_logic_vector(A_ROWS_IF*32-1 downto 0) := (others => '0');
    signal r_wbeat : std_logic_vector(31 downto 0) := (others => '0');
    signal r_sbase : std_logic_vector(31 downto 0) := (others => '0');
    signal r_sbeat : std_logic_vector(31 downto 0) := (others => '0');

    signal cb_we   : std_logic := '0';
    signal cb_addr : std_logic_vector(3 downto 0) := (others => '0');
    signal cb_data : std_logic_vector(7 downto 0) := (others => '0');
    signal x_we    : std_logic := '0';
    signal x_waddr : std_logic_vector(15 downto 0) := (others => '0');
    signal x_wdata : std_logic_vector(15 downto 0) := (others => '0');

    signal y_we    : std_logic;
    signal y_addr  : std_logic_vector(15 downto 0);
    signal y_data  : std_logic_vector(A_ROWS_IF*64-1 downto 0);
    signal y_mask  : std_logic_vector(A_ROWS_IF-1 downto 0);
    signal y_expv  : std_logic_vector(31 downto 0);
    -- THE LOGITS EGRESS SEAM, producer half.  `j_smp` is this job's copy of
    -- FLG_TO_SMP, latched with the rest of the descriptor at `job_issue` --
    -- seam rule (1) applies to a ROUTE exactly as it applies to a shape, and
    -- reading `job_flags` live during a multi-thousand-cycle job would route
    -- the tail of one job by the flags of the next.
    signal j_smp   : std_logic := '0';
    -- TP_RES3: this job drains into the RX buffer (`tp_a_rx`, latched with the job).
    signal j_rx    : std_logic := '0';
    -- The vocabulary index of row 0 of THIS job.  Zeroed on `go` and advanced
    -- by `n_rows` per FLG_TO_SMP job, so 15 windows produce one index space.
    signal smp_base : unsigned(31 downto 0) := (others => '0');

    -- A_X_TAP: A's record of its activation memory (rtl/a_io.vhd F2's rule) and the tap.
    -- `xr_*` say the memory holds elements 0..xr_cols-1 of region xr_src, unchanged since
    -- (xr_dirty); `xt_*` is the open tap (region, cursor, broken).  Inert without A_X_TAP.
    signal xr_valid : std_logic := '0';
    signal xr_src   : natural range 0 to 255 := 0;
    signal xr_cols  : natural range 0 to 65535 := 0;
    signal xr_dirty : std_logic_vector(NREGION-1 downto 0) := (others => '1');
    signal xcp_beg, xcp_end : std_logic := '0';
    signal xt_on, xt_bad : std_logic := '0';
    signal xt_reg   : natural range 0 to NREGION-1 := 0;
    signal xt_cur   : natural range 0 to 65535 := 0;
    signal xt_el    : std_logic;
    signal j_xkeep  : std_logic := '0';
    signal j_xsrc   : natural range 0 to 255 := 0;
    signal j_xcols  : natural range 0 to 65535 := 0;
    -- SIMULATION EVIDENCE ONLY (reported, read by nothing): the cursor rtl/a_io.vhd would keep
    -- for the same tap on a card with the group x port (A_X_WIDE), so a bench whose producers
    -- write through the group port says whether the CARD would confirm their taps.
    signal xt_gcur  : natural range 0 to 65535 := 0;
    signal xt_gbad  : std_logic := '0';

    -- ==================================================================
    -- THE y BUFFER, ONE BEAT PER WORD.  Identical in shape and in reason to
    -- the `ga_desc` arm's `ybw` in rtl/fk33_llama_top.vhd, and this is the
    -- SAME DEFECT at a smaller port count.
    --
    -- This was `variable yb : buf_t(0 to A_MAXROWS-1)` written inside
    -- `for rr in 0 to A_ROWS_IF-1 loop` at the dynamic index
    -- `a := to_integer(unsigned(y_addr)) + rr`: A_ROWS_IF INDEPENDENT WRITE
    -- PORTS.  MEASURED 2026-09-16, `synth_design -rtl` on the card top at
    -- DEFAULT generics (A_ROWS_IF = 4): `[Synth 8-3391] Unable to infer a
    -- block/distributed RAM for 'ga_real.ap.yb_reg' ... Failed to dissolve the
    -- memory into bits`, then `[Vivado_Tcl 4-5] Elaboration failed`.  At
    -- A_ROWS_IF = 48 the same construct does not fail, it HANGS.
    --
    -- THE SIZE THE MESSAGE BLAMES IS NOT THE PROBLEM.  8-3391 names 196,608
    -- bits and suggests `dissolveMemorySizeLimit`; forcing A_MAXROWS from
    -- 12,288 to 512 was MEASURED to hang exactly as hard at 48 ports.
    -- Shrinking an array does not reduce its write ports.
    --
    -- WHY ONE WORD PER BEAT IS AN IDENTITY, from rtl/matvec_core.vhd's stated
    -- contract rather than from inspection:
    --   * ":97  Result, ROWS_IF rows per beat, y_addr = BASE row of the tile",
    --     and `rbase := <tile> * ROWS_IF` at :1065, :1106 and :1300 -- so
    --     `y_addr` is ALWAYS a multiple of A_ROWS_IF and the beat index is an
    --     exact division.  No partial or overlapping beat exists.
    --   * ":1308  if rbase + rr < n_rows then y_mask(rr) <= '1'" -- a lane is
    --     masked ONLY when its row is past `n_rows`, i.e. only in the final
    --     tile, and S_DRAIN reads rows 0 .. j_rows-1 and so NEVER reads a
    --     masked lane.  The word is therefore written WHOLE and the mask is
    --     deliberately NOT applied: per-lane enables would put A_ROWS_IF write
    --     enables back on the memory and undo the fix, and the lanes they
    --     would protect are unreadable by construction.
    --
    -- A SIGNAL, not a variable: a variable reads back its own same-cycle
    -- write, which no block RAM implements.  Writes happen on `y_we` during
    -- S_RUN; the only read is in S_DRAIN, entered after `mv_done`, so the
    -- write stream is complete before the first read.  They overlap only when
    -- a beat arrives outside the run window, which already sets `f_lost_a` and
    -- already reports -- `y_we` has no ready and that beat was lost anyway.
    -- ==================================================================
    constant A_YWORDS : positive := (A_MAXROWS + A_ROWS_IF - 1) / A_ROWS_IF;
    type ybw_t is array (0 to A_YWORDS-1)
      of std_logic_vector(A_ROWS_IF*MANT_W-1 downto 0);
    signal ybw : ybw_t;
    attribute ram_style : string;
    attribute ram_style of ybw : signal is "block";

  begin
    -- ---- A_X_TAP: the record and the tap (docs/2026-12-09_xdirect.md).  Element writes to
    -- the tapped region are mirrored by `ap` below; a group write breaks the tap.
    xt_el <= '1' when A_X_TAP and xt_on = '1' and el_we = '1' and el_wreg = xt_reg else '0';

    xrec : process(clk) is
      variable cur, gcur : natural range 0 to 65535;
      variable gbase     : natural range 0 to 65535 + LANES;
      variable lo, hi    : natural range 0 to LANES;
      variable gap       : boolean;
      variable bad, gbad : std_logic;
    begin
      if rising_edge(clk) then
        if A_X_TAP then
          if rst = '1' or go = '1' then
            xr_valid <= '0';
          elsif xcp_beg = '1' then
            xr_valid <= '0';
          elsif xcp_end = '1' then
            xr_valid <= '1';
          end if;
          if xcp_beg = '1' then
            xr_src  <= j_xsrc;
            xr_cols <= j_xcols;
          end if;
          for r in 0 to NREGION-1 loop
            if xcp_beg = '1' and j_xsrc = r then
              xr_dirty(r) <= '0';
            end if;
            if (el_we = '1' and el_wreg = r)
               or (w_we = '1' and to_integer(unsigned(wg_reg(6 downto 0))) = r) then
              xr_dirty(r) <= '1';
            end if;
          end loop;
          cur := xt_cur;
          bad := xt_bad;
          gcur := xt_gcur;
          gbad := xt_gbad;
          -- the card's cursor (a_io's rule with A_X_WIDE), evidence only
          if xt_on = '1' and w_we = '1' and to_integer(unsigned(wg_reg(6 downto 0))) = xt_reg then
            lo := LANES; hi := 0; gap := false;
            for i in 0 to LANES-1 loop
              if w_be(i) = '1' then
                if lo = LANES then lo := i; end if;
                if hi /= 0 and hi /= i then gap := true; end if;
                hi := i + 1;
              end if;
            end loop;
            gbase := to_integer(w_addr) * LANES;
            if lo = LANES then null;
            elsif gap or gbase + lo > gcur then gbad := '1';
            elsif gbase + hi > gcur then gcur := gbase + hi;
            end if;
          elsif xt_el = '1' then
            if el_waddr = gcur then gcur := gcur + 1;
            elsif el_waddr > gcur then gbad := '1';
            end if;
          end if;
          xt_gcur <= gcur;
          xt_gbad <= gbad;
          if xt_on = '1' and w_we = '1' and to_integer(unsigned(wg_reg(6 downto 0))) = xt_reg then
            bad := '1';                         -- no group x port on matvec_int4
          elsif xt_el = '1' then
            if el_waddr = cur then
              cur := cur + 1;
            elsif el_waddr > cur then
              bad := '1';
            end if;
          end if;
          xt_cur <= cur;
          xt_bad <= bad;
          if rst = '1' or go = '1' then
            xt_on <= '0';
          elsif job_issue = '1' then
            if xt_on = '1' then
              report "llama_top: XTAP region " & integer'image(xt_reg) & " elements "
                   & integer'image(cur) & " broken " & std_logic'image(bad)
                   & " | card (group x port): elements " & integer'image(gcur)
                   & " broken " & std_logic'image(gbad) severity note;
            end if;
            if xt_on = '1' and bad = '0' then
              xr_valid <= '1';
              xr_src   <= xt_reg;
              xr_cols  <= cur;
              xr_dirty(xt_reg) <= '0';
            end if;
            xt_on <= '0';
            if to_integer(job_opcode) /= OP_A_JOB and job_flags(clog2(FLG_X_TAP)) = '1'
               and to_integer(job_dst) < NREGION then
              xt_on    <= '1';
              xt_reg   <= to_integer(job_dst);
              xt_cur   <= 0;
              xt_bad   <= '0';
              xt_gcur  <= 0;
              xt_gbad  <= '0';
              xr_valid <= '0';
            end if;
          end if;
        end if;
      end if;
    end process;

    u_ready(U_A) <= rdy;
    u_done(U_A)  <= dn;
    u_err(U_A)   <= uerr or tp_a_err;
    u_done_epoch((U_A+1)*EPOCH_W-1 downto U_A*EPOCH_W) <= std_logic_vector(ep);
    u_y_exp((U_A+1)*EXP_W-1 downto U_A*EXP_W) <= std_logic_vector(yexp);

    u_mv : entity work.matvec_int4
      generic map(
        BLK => A_BLK, ROWS_IF => A_ROWS_IF, NPORTS_W => A_ROWS_IF,
        AXI_DW => 128, ADDR_W => 32,
        MAXCOLS => A_MAXCOLS, MAXROWS_BFP => A_MAXROWS,
        FIFO_DEPTH => A_FIFO, MAXB => A_MAXB, MAXOUT => 2)
      port map(
        clk => clk, rst => rst,
        start => mv_start,
        n_rows => r_rows, n_cols => r_cols, out_shift => r_shift,
        w_exp => r_wexp, x_exp => r_xexp, out_mode => r_mode,
        w_base => r_wbase, w_beats => r_wbeat,
        s_base => r_sbase, s_beats => r_sbeat,
        cb_we => cb_we, cb_addr => cb_addr, cb_data => cb_data,
        x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,
        m_arvalid => m_arvalid, m_arready => m_arready, m_araddr => m_araddr,
        m_arlen => m_arlen, m_arsize => m_arsize, m_arburst => m_arburst,
        m_rvalid => m_rvalid, m_rready => m_rready, m_rdata => m_rdata,
        m_rlast => m_rlast,
        y_we => y_we, y_addr => y_addr, y_data => y_data, y_mask => y_mask,
        y_exp => y_expv, done => mv_done, err => mv_err, sat_event => mv_sat,
        dbg_wbeat => open, dbg_wstarve => open);

    ap : process(clk) is
      type st_t is (S_IDLE, S_CB, S_CBGAP, S_XRD, S_EXP, S_GO, S_RUN,
                    S_SDRAIN, S_DRAIN, S_DONE);
      variable st : st_t := S_IDLE;
      -- `yb` is gone; it is the signal `ybw` declared above this process.
      -- `rword`/`rlane` track `r` so S_DRAIN never divides.
      variable w     : natural;
      variable ywstg : std_logic_vector(A_ROWS_IF*MANT_W-1 downto 0);
      variable rword : natural range 0 to A_YWORDS-1 := 0;
      variable rlane : natural range 0 to A_ROWS_IF-1 := 0;
      -- The wide drain's lane offset inside the LANES-wide group.  A
      -- constrained range for the same reason `rword` has one: an out-of-step
      -- cursor is a loud range error, not a silently wrapped lane select.
      variable lane0 : natural range 0 to LANES-1 := 0;
      -- THE LATCHED DESCRIPTOR.  Seam rule (1).  Nothing below reads `job_*`.
      variable j_src, j_dst, j_off, j_rows, j_cols, j_step : natural := 0;
      variable j_shift, j_wexp : integer := 0;
      variable j_mode : std_logic_vector(1 downto 0) := "00";
      variable k, r   : natural := 0;
      variable tiles, nb, base : natural := 0;
      -- Beats this job needs, per weight port and on the scale port.  Named
      -- variables rather than expressions inlined at the two assignments,
      -- because the capacity test and the value handed to A must be THE SAME
      -- NUMBER; two copies of one expression is how a bound and the thing it
      -- bounds drift apart.
      variable wb, sb : natural := 0;
    begin
      if rising_edge(clk) then
        ur_en(U_A) <= '0';
        uw_en(U_A) <= '0';
        -- The wide drain's enable defaults off beside the narrow one, so a
        -- group write is a single-cycle event exactly as an element write is.
        aw_we      <= '0';
        cb_we      <= '0';
        x_we       <= '0';
        mv_start   <= '0';
        smp_be_we  <= '0';
        xcp_beg    <= '0';
        xcp_end    <= '0';
        -- A_X_TAP: a write to the tapped region goes into A's x memory on the next edge.
        -- A is idle: the tap closes at every issue, A runs only after its own.
        if A_X_TAP and xt_el = '1' then
          assert st = S_IDLE
            report "llama_top: an x tap write while unit A is not idle" severity failure;
          x_we    <= '1';
          x_waddr <= std_logic_vector(to_unsigned(el_waddr, 16));
          x_wdata <= std_logic_vector(el_wdata);
        end if;

        if rst = '1' then
          st := S_IDLE; rdy <= '1'; dn <= '0'; uerr <= '0';
          smp_run <= '0'; smp_base <= tp_lm_base; j_smp <= '0';
        else
          -- The vocabulary index space is per TOKEN.  `go` is the only
          -- instant at which the machine is idle and a new one begins.
          if go = '1' then smp_base <= tp_lm_base; end if;
          if job_issue_oh(U_A) = '1' then
            j_src   := to_integer(job_src(6 downto 0));
            j_dst   := to_integer(job_dst(6 downto 0));
            j_off   := to_integer(job_dst_off(15 downto 0));
            j_rows  := to_integer(job_n_rows(15 downto 0));
            j_cols  := to_integer(job_n_cols(15 downto 0));
            j_shift := to_integer(job_out_shift(15 downto 0));
            j_wexp  := to_integer(job_w_exp(15 downto 0));
            j_mode  := job_out_mode(1 downto 0);
            j_step  := to_integer(job_step);
            j_xkeep <= job_flags(clog2(FLG_X_KEEP));
            j_xsrc  <= to_integer(job_src);
            j_xcols <= to_integer(job_n_cols(15 downto 0));
            ep      <= job_epoch;
            uerr    <= '0';
            rdy     <= '0';
            k       := 0;
            st      := S_CB;
            a_exp_region <= job_src;
            a_exp_seg    <= "00";
            -- THE ROUTE, LATCHED WITH THE SHAPE.  Seam rule (1).
            if SMP_EN then
              j_smp <= job_flags(1);          -- FLG_TO_SMP, llama_map_pkg:102
            else
              j_smp <= '0';
            end if;
            -- TP_RES3: FLG_TP on a no-region job is the RX route (`gtp` decides the same
            -- predicate for the steer and the refusal; here it only keeps the drain).
            if TP_RES3 and job_flags(clog2(FLG_TP)) = '1' and job_dst = x"FF" then
              j_rx <= '1';
            else
              j_rx <= '0';
            end if;
          end if;

          -- ---- the un-refusable y sink.  Outside the FSM on purpose: a
          -- beat that arrives in a state that did not expect it must still be
          -- ACCEPTED and then reported, never dropped.
          if y_we = '1' and j_smp = '1' then
            -- THE LOGITS ROUTE.  RAW `out_mode` puts a sign-extended s32 in
            -- the low half of each 64-bit lane (`matvec_core.vhd:829`), so the
            -- logit is bits 31..0 and the upper half is sign extension, not
            -- payload.  The whole beat goes to the FIFO with its mask; the
            -- serialiser below drops the pad rows.
            smp_be_we  <= '1';
            smp_be_msk <= y_mask;
            -- A's OWN published exponent, not a re-derivation of it.  RAW is
            -- `w_exp + x_exp - os_r` and carries no per-job term, so every
            -- window of a token reports the same value and 15 windows can
            -- feed one comparator.
            smp_yexp_i <= resize(signed(y_expv), EXP_W);
            smp_be_idx <= smp_base + to_integer(unsigned(y_addr));
            for rr in 0 to A_ROWS_IF-1 loop
              smp_be_dat(rr*32+31 downto rr*32)
                <= y_data(rr*64+31 downto rr*64);
            end loop;
          end if;
          if y_we = '1' then
            if st /= S_RUN then
              f_lost_a <= '1';
              report "llama_top: unit A emitted a y beat outside its run "
                   & "window.  y_we has no ready, so this beat is LOST."
                severity error;
            end if;
            -- ONE dynamic index, not A_ROWS_IF of them.  `y_addr` is the
            -- tile's BASE row and always a multiple of A_ROWS_IF, so the beat
            -- index is an exact division.  See `ybw`'s block comment.
            w := to_integer(unsigned(y_addr)) / A_ROWS_IF;
            if j_dst < NREGION or j_rx = '1' then
              if w < A_YWORDS then
                for rr in 0 to A_ROWS_IF-1 loop
                  ywstg((rr+1)*MANT_W-1 downto rr*MANT_W)
                    := y_data(rr*64+MANT_W-1 downto rr*64);
                end loop;
                ybw(w) <= ywstg;
              else
                f_lost_a <= '1';
                report "llama_top: unit A produced tile "
                     & integer'image(w) & " past the y buffer ("
                     & integer'image(A_YWORDS) & " words)." severity error;
              end if;
            end if;
          end if;

          case st is
            when S_IDLE => null;

            when S_CB =>
              cb_we   <= '1';
              cb_addr <= std_logic_vector(to_unsigned(k, 4));
              cb_data <= std_logic_vector(to_signed(cb_int4(k), 8));
              if k = 15 then k := 0; st := S_CBGAP; else k := k + 1; end if;

            when S_CBGAP =>
              -- ONE dead cycle, so `start` can never share an edge with the
              -- last `cb_we`.  matvec_core drops such a start silently.
              -- A_X_TAP: a FLG_X_KEEP job whose x the record confirms skips the copy
              -- (k is 0 here, as S_EXP expects); one it does not confirm copies.
              if A_X_TAP and j_xkeep = '1' and xr_valid = '1' and xr_src = j_src
                 and xr_cols = j_cols and j_src < NREGION
                 and xr_dirty(j_src mod NREGION) = '0' then
                st := S_EXP;
              else
                if A_X_TAP and j_xkeep = '1' then
                  report "llama_top: unit A step " & integer'image(j_step)
                       & " FLG_X_KEEP not confirmed by the record: copying" severity note;
                end if;
                if A_X_TAP then xcp_beg <= '1'; end if;
                st := S_XRD;
              end if;

            when S_XRD =>
              if k < j_cols then
                ur_en(U_A)   <= '1';
                ur_reg(U_A)  <= j_src;
                ur_addr(U_A) <= k;
              end if;
              if k >= 2 then
                x_we    <= '1';
                x_waddr <= std_logic_vector(to_unsigned(k-2, 16));
                x_wdata <= std_logic_vector(el_rdata);
              end if;
              if k = j_cols+1 then
                k := 0;
                if A_X_TAP then xcp_end <= '1'; end if;
                st := S_EXP;
              else
                k := k + 1;
              end if;

            when S_EXP =>
              assert exp_rd_valid = '1'
                report "llama_top: unit A read region "
                     & integer'image(to_integer(a_exp_region))
                     & "'s exponent before anything captured it."
                severity error;
              nb    := (j_cols + A_BLK - 1) / A_BLK;
              tiles := (j_rows + A_ROWS_IF - 1) / A_ROWS_IF;
              base  := A_MEM_BASE + j_step * A_JOB_STRIDE;
              -- THE CAPACITY REFUSAL.  Computed here, one clocked state
              -- BEFORE `start` reaches A, which is the same ordering
              -- `seq_desc_fetch`'s S_CHECK and `matvec_int4_desc_axi`'s
              -- S_SHAPE use and for the same stated reason: a job refused
              -- after the array has begun consuming weights has already read
              -- the wrong memory.  Refusing means NOT entering S_GO at all,
              -- so not one AR is issued.
              wb := tiles * nb;
              sb := (tiles * nb * A_ROWS_IF * 2 + 15) / 16;
              if wb > A_SUB_BEATS or sb > A_SCL_BEATS then
                report "llama_top: unit A REFUSED step "
                     & integer'image(j_step) & " -- it needs "
                     & integer'image(wb) & " weight beats per port (cap "
                     & integer'image(A_SUB_BEATS) & ") and "
                     & integer'image(sb) & " scale beats (cap "
                     & integer'image(A_SCL_BEATS)
                     & ").  The per-job weight address block is FABRICATED "
                     & "and this job does not fit in it; running would have "
                     & "read the next sub-region's bytes and reported "
                     & "success."
                  severity warning;
                uerr <= '1';
                st   := S_DONE;
              else
                r_rows  <= std_logic_vector(to_signed(j_rows, 32));
                r_cols  <= std_logic_vector(to_signed(j_cols, 32));
                r_shift <= std_logic_vector(to_signed(j_shift, 32));
                r_wexp  <= std_logic_vector(to_signed(j_wexp, 32));
                r_xexp  <= std_logic_vector(resize(exp_rd_data, 32));
                r_mode  <= j_mode;
                for p in 0 to A_ROWS_IF-1 loop
                  r_wbase((p+1)*32-1 downto p*32)
                    <= std_logic_vector(to_unsigned(base + p*A_SUB_BYTES, 32));
                end loop;
                r_sbase <= std_logic_vector(
                             to_unsigned(base + A_ROWS_IF*A_SUB_BYTES, 32));
                r_wbeat <= std_logic_vector(to_signed(wb, 32));
                -- one uint16 scale per (tile, block, row), 16 bytes per beat
                r_sbeat <= std_logic_vector(to_signed(sb, 32));
                st := S_GO;
              end if;

            when S_GO =>
              -- TP_LINK: a TX job starts only when the wrapper's staging slot for its
              -- message is free (`tp_a_hold`, gtp); '0' otherwise, so this is S_GO as it was.
              if tp_a_hold = '0' then
              mv_start <= '1';
              r        := 0;
              -- The logits run window opens with the job and closes when
              -- A stops, which is NOT when the sampler has seen the last
              -- logit.  See S_SDRAIN.
              if j_smp = '1' then smp_run <= '1'; end if;
              st       := S_RUN;
              end if;

            when S_RUN =>
              if mv_done = '1' then
                uerr <= mv_err;
                r    := 0;
                if j_smp = '1' then
                  -- The next FLG_TO_SMP job's rows start where this one's
                  -- ended.  Advanced HERE, after the last beat has been
                  -- pushed with the old base, so a window boundary cannot
                  -- renumber a window boundary
                  smp_base <= smp_base + j_rows;
                  st := S_SDRAIN;
                elsif j_dst < NREGION or j_rx = '1' then
                  st := S_DRAIN;
                else
                  st := S_DONE;
                end if;
              end if;

            when S_SDRAIN =>
              -- WAIT FOR THE SAMPLER, NOT FOR A.  `u_done` on a FLG_TO_SMP
              -- job means "every logit this job produced has been folded",
              -- so a token that reaches END_TOKEN has a final argmax.  A
              -- `done` raised at `mv_done` would let the next job's `go`
              -- clear the FIFO with beats still in it -- a LOST result that
              -- no counter would show, because nothing was refused.
              smp_run <= '0';
              if smp_empty = '1' then
                if j_dst < NREGION then st := S_DRAIN; else st := S_DONE; end if;
              end if;

            when S_DRAIN =>
              -- PATH-INDEPENDENT RESET.  S_DRAIN is entered from S_RUN and
              -- from S_SDRAIN.  `r` is set to 0 in S_RUN before either branch
              -- and S_SDRAIN does not touch it, so `r = 0` is true on the
              -- first cycle whichever way it was reached -- and resetting the
              -- cursors HERE rather than at the entry sites is what the first
              -- `zb` rewrite got wrong: it reset on one path only, passed
              -- structurally, and computed wrong numbers.
              if r = 0 then rword := 0; rlane := 0; end if;
              if A_DRAIN_WIDE and (j_off mod A_DW_GRP) = 0 then
                -- ==========================================================
                -- THE GROUP PATH.  A_DW_GRP rows out of ONE `ybw` word, into
                -- one LANES-wide group of the region file's group write port.
                --
                -- `lane0` is where this group's rows sit inside the LANES-wide
                -- word.  It is 0 in every cycle when A_DW_GRP = LANES (the
                -- card), and alternates 0, A_ROWS_IF, 2*A_ROWS_IF ... when
                -- A_ROWS_IF < LANES.  `j_off mod A_DW_GRP = 0` plus `r` rising
                -- by A_DW_GRP makes it a multiple of A_DW_GRP, so a group
                -- never straddles a LANES boundary and `lane0 + A_DW_GRP`
                -- never exceeds LANES.  CHK_A_DRAIN_WIDE pins the nesting.
                --
                -- `w_be` is what makes the FINAL group safe: a lane is enabled
                -- only for a row this job actually owns, so the tail of a job
                -- whose row count is not a multiple of A_DW_GRP writes the
                -- rows it has and leaves the rest of the group alone.  The
                -- narrow path gets that for free by writing one element.
                -- ==========================================================
                lane0 := (j_off + r) mod LANES;
                aw_we   <= '1';
                aw_reg  <= to_unsigned(j_dst, 8);
                aw_addr <= to_unsigned((j_off + r) / LANES, GA_W);
                for i in 0 to LANES-1 loop
                  if i >= lane0 and i < lane0 + A_DW_GRP
                     and (r + i - lane0) < j_rows then
                    aw_be(i) <= '1';
                    aw_data((i+1)*MANT_W-1 downto i*MANT_W)
                      <= ybw(rword)((rlane+i-lane0+1)*MANT_W-1
                                    downto (rlane+i-lane0)*MANT_W);
                  else
                    aw_be(i) <= '0';
                    aw_data((i+1)*MANT_W-1 downto i*MANT_W) <= (others => '0');
                  end if;
                end loop;
                -- Same cursor discipline as the narrow arm and the same
                -- deliberate absence of a clamp on `rword`.
                if rlane = A_ROWS_IF-A_DW_GRP then
                  rlane := 0;
                  if rword /= A_YWORDS-1 then rword := rword + 1; end if;
                else
                  rlane := rlane + A_DW_GRP;
                end if;
                if r + A_DW_GRP >= j_rows then
                  st := S_DONE;
                else
                  r := r + A_DW_GRP;
                end if;
              else
                -- THE SHIPPING PATH, unchanged.  Also the run-time fallback
                -- for a descriptor whose `j_off` is not a multiple of
                -- A_DW_GRP: the group port has no address for it, and slower
                -- is not the same problem as wrong.
                uw_en(U_A)   <= '1';
                uw_reg(U_A)  <= j_dst;
                uw_addr(U_A) <= j_off + r;
                uw_data(U_A) <=
                  signed(ybw(rword)((rlane+1)*MANT_W-1 downto rlane*MANT_W));
                -- NO CLAMP on `rword`: it is a constrained `natural range`, so
                -- an overrun is a loud range error rather than a silently
                -- saturated read.  A clamp added "for safety" is what turned
                -- the same `zb` fault silent.
                if rlane = A_ROWS_IF-1 then
                  rlane := 0;
                  if rword /= A_YWORDS-1 then rword := rword + 1; end if;
                else
                  rlane := rlane + 1;
                end if;
                if r = j_rows-1 then st := S_DONE; else r := r + 1; end if;
              end if;

            when S_DONE =>
              dn   <= '1';
              yexp <= resize(signed(y_expv), EXP_W);
              if u_ack(U_A) = '1' then
                dn  <= '0';
                rdy <= '1';
                st  := S_IDLE;
              end if;
          end case;
        end if;
      end if;
    end process;
  end generate;

  -- ======================================================================
  -- UNIT B.  BEHAVIOURAL when B_BEHAV.
  --
  -- BEHAVIOURAL MODEL, AND IT IS NOT GATED DELTANET.  It reads R_QKV, R_Z,
  -- R_BETA and R_ALPHA -- the same four regions the real B consumes, which is
  -- what makes the region-lock consume mask reachable -- and produces
  --   y(i) = sat16( (qkv(i) + qkv(2*key_dim+i)) * z(i) / 256 + beta(head) )
  -- which is a first-order function of every one of its inputs and of nothing
  -- else.  It has no recurrent state, no conv, no L2 norm and no gate.
  -- ======================================================================
  gb_behav : if B_BEHAV generate
    signal rdy  : std_logic := '1';
    signal dn   : std_logic := '0';
    signal ep   : unsigned(EPOCH_W-1 downto 0) := (others => '0');
    signal yexp : signed(EXP_W-1 downto 0) := (others => '0');
  begin
    u_ready(U_B) <= rdy;
    u_done(U_B)  <= dn;
    u_err(U_B)   <= '0';
    u_done_epoch((U_B+1)*EPOCH_W-1 downto U_B*EPOCH_W) <= std_logic_vector(ep);
    u_y_exp((U_B+1)*EXP_W-1 downto U_B*EXP_W) <= std_logic_vector(yexp);

    bp : process(clk) is
      type st_t is (S_IDLE, S_RD, S_WR, S_DONE);
      variable st  : st_t := S_IDLE;
      variable qb, zb, bb : buf_t(0 to REGMAX-1);
      variable j_dst, j_rows, j_ord : natural := 0;
      variable j_wexp : integer := 0;
      variable k    : natural := 0;
      variable pass : natural := 0;
      constant KD   : natural := key_dim(SHAPE);
      constant HD   : natural := SHAPE.head_dim;
    begin
      if rising_edge(clk) then
        ur_en(U_B) <= '0';
        uw_en(U_B) <= '0';
        if rst = '1' then
          st := S_IDLE; rdy <= '1'; dn <= '0';
        else
          if job_issue_oh(U_B) = '1' then
            j_dst  := to_integer(job_dst(6 downto 0));
            j_rows := to_integer(job_n_rows(15 downto 0));
            j_ord  := to_integer(job_ordinal);
            j_wexp := to_integer(job_w_exp(15 downto 0));
            ep     <= job_epoch;
            rdy    <= '0';
            k      := 0;
            pass   := 0;
            st     := S_RD;
          end if;

          case st is
            when S_IDLE => null;

            when S_RD =>
              -- three passes: qkv value half, z, beta
              if k < j_rows then
                ur_en(U_B) <= '1';
                case pass is
                  when 0 =>
                    ur_reg(U_B)  <= R_QKV;
                    ur_addr(U_B) <= 2*KD + k;
                  when 1 =>
                    ur_reg(U_B)  <= R_Z;
                    ur_addr(U_B) <= k;
                  when others =>
                    ur_reg(U_B)  <= R_BETA;
                    ur_addr(U_B) <= k / HD;
                end case;
              end if;
              if k >= 2 then
                case pass is
                  when 0      => qb(k-2) := el_rdata;
                  when 1      => zb(k-2) := el_rdata;
                  when others => bb(k-2) := el_rdata;
                end case;
              end if;
              if k = j_rows+1 then
                k := 0;
                if pass = 2 then st := S_WR; else pass := pass + 1; end if;
              else
                k := k + 1;
              end if;

            when S_WR =>
              uw_en(U_B)   <= '1';
              uw_reg(U_B)  <= j_dst;
              uw_addr(U_B) <= k;
              uw_data(U_B) <= sat_m((to_integer(qb(k)) * to_integer(zb(k)))
                                    / 256 + to_integer(bb(k)));
              if k = j_rows-1 then
                st := S_DONE;
              else
                k := k + 1;
              end if;

            when S_DONE =>
              dn   <= '1';
              yexp <= to_signed(j_wexp + j_ord, EXP_W);
              if u_ack(U_B) = '1' then
                dn  <= '0';
                rdy <= '1';
                st  := S_IDLE;
              end if;
          end case;
        end if;
      end if;
    end process;
  end generate;

  -- ======================================================================
  -- UNIT B.  THE REAL `gdn_block`, its six memories, and the D-to-B seam.
  --
  -- WHAT IS REAL HERE:
  --   * `gdn_block` itself, seven units, at the exact generic set
  --     `sim/tb_gdn_block.vhd` defaults to and `sim/run_gdn_block.sh` runs.
  --   * the six memories it needs, at the LATENCIES ITS PORT CONTRACT
  --     SPECIFIES, which are not all the same and getting one wrong is a
  --     silent wrong number:
  --        st_*   registered address, data one cycle later   (BRAM)
  --        se_*   COMBINATIONAL, address to data in one cycle (LUTRAM)
  --        cv_*   registered address, combinational data      (BRAM)
  --        sc_*   registered, one cycle, indexed by sc_head   (regfile)
  --        w_*    a level, latched inside B at head 0's pickup
  --        z_*    a real valid/ready handshake, one per value head
  --     Building `se_*` as a one-cycle BRAM by analogy with `st_*` is the
  --     obvious mistake and the port comment says so in as many words.
  --   * the EXPONENT CAPTURE OBLIGATION.  Before B may be started for a
  --     layer, exactly one `cap_req` per q/k/v segment must have been issued
  --     carrying A's `y_exp` for that projection.  Nothing carried that
  --     before this file: it is a contract between subsystem A and subsystem
  --     B that no descriptor field expresses.
  --   * COMPLETION IS `busy` FALLING, NOT `done`.  `gdn_block`'s `done` is a
  --     one-cycle pulse with no ack; `busy` is a level that falls one cycle
  --     later, and `sim/tb_gdn_block.vhd:618-621` polls `busy` for exactly
  --     this reason.  Defect class (b), avoided by using the level.
  --   * the y stream has NO ready.  Accepted unconditionally into a buffer.
  --   * z, the output gate, IS READ FROM REGION R_Z, which subsystem A
  --     produced.  That is one real A-to-B data path.
  --
  -- WHAT IS STILL A STAND-IN, stated plainly:
  --   the conv WEIGHTS, ssm_dt_bias, ssm_a and the ssm_norm weight, always:
  --   they are learned constants, they have no region, and a fixed exponent
  --   is what a weight HAS.  Sourcing one from an activation region would
  --   answer a different question.
  --
  --   the conv TAPS, alpha and beta, unless B_SRC_REAL.  With B_SRC_REAL they
  --   are read from R_QKV, R_ALPHA and R_BETA and carry those regions'
  --   captured exponents.  A tap older than the number of `gdn_exp_capture`
  --   captures is masked out by `tvalid` and ZEROED inside `gdn_conv`
  --   (gdn_conv.vhd:310-315).
  --
  --   THAT MASK IS NOW PER SEQUENCE AND NOT PER TOKEN.  `b_seq_rst` used to
  --   fire on every `go`, so only tap KCONV-1 was ever valid and the conv had
  --   no history at any token; it now fires only at `tok_pos = 0`, so at
  --   token n the newest min(n+1, KCONV) taps are valid.  With B_SRC_REAL
  --   false every tap is an `m12` stand-in and all of them are real values;
  --   with it true the older taps are zero and S_GO refuses.  Defect
  --   candidate B-TOP-1, closed:
  --   docs/debugging/2026-08-29_btop1-b-recurrence.md.
  -- ======================================================================
  gb_real : if not B_BEHAV and not B_CLK_SPLIT generate
    constant KH  : positive := SHAPE.key_heads;
    constant VH  : positive := SHAPE.val_heads;
    constant DM  : positive := SHAPE.head_dim;
    constant KC  : positive := SHAPE.conv_kernel;
    constant NLY : positive := n_gdn_blocks(SHAPE_BC);   -- TP_EMU: doubled ordinals
    constant NBR : positive := DM / B_RECUR_LANES;

    signal rdy  : std_logic := '1';
    signal dn   : std_logic := '0';
    signal ep   : unsigned(EPOCH_W-1 downto 0) := (others => '0');
    signal yexp : signed(EXP_W-1 downto 0) := (others => '0');

    signal b_start, b_busy, b_done, b_tk0 : std_logic := '0';
    signal b_layer : integer range 0 to NLY-1 := 0;
    signal cap_req, cap_ready : std_logic := '0';
    signal cap_layer : integer range 0 to NLY-1 := 0;
    signal cap_seg   : integer range 0 to 2 := 0;
    signal cap_exp   : signed(7 downto 0) := (others => '0');

    signal cv_seg   : integer range 0 to 2;
    signal cv_ren   : std_logic;
    signal cv_grp   : integer range 0 to (VH*DM)/B_CONV_LANES-1;
    signal cv_x, cv_w : std_logic_vector(KC*B_CONV_LANES*16-1 downto 0);
    signal cv_cw_exp  : signed(7 downto 0);
    -- THE STORED CONV TAPS, read back from `gdn_state_store`'s tap face.
    -- KC-1 taps, OLDEST FIRST, the current token's column NOT included --
    -- exactly the slots `cvdata_p` used to fill with zeros.  Defaulted to
    -- zeros so the `B_STATE_AXI = false` build is bit-identical to before:
    -- nothing drives this signal unless `gen_st_tier` exists.
    signal st_cv_x : std_logic_vector((KC-1)*B_CONV_LANES*16-1 downto 0)
                   := (others => '0');
    -- ONE pulse per token, the same `tok_done`/`tok_ack` handshake that
    -- advances `tok_pos` (see `tokp`), which is the only point in this file
    -- where a token is finished with every layer read AND written.
    signal tok_adv_i : std_logic;
    signal cv_taken, eseg_taken : std_logic;
    signal cvq_seg : integer range 0 to 2 := 0;
    signal cvq_grp : integer range 0 to (VH*DM)/B_CONV_LANES-1 := 0;

    signal sc_head : integer range 0 to VH-1;
    signal sc_head_q : integer range 0 to VH-1 := 0;
    signal sc_al_m, sc_dt_m, sc_a_m, sc_b_m : signed(15 downto 0);
    signal sc_al_e, sc_dt_e, sc_a_e, sc_b_e : signed(7 downto 0);
    signal sc_taken : std_logic;

    signal st_ren, st_wen : std_logic;
    signal st_rhead, st_whead : integer range 0 to VH-1;
    signal st_rcol, st_wcol : integer range 0 to DM-1;
    signal st_rgrp, st_wgrp : integer range 0 to NBR-1;
    signal st_rdata, st_wdata, st_rq
         : std_logic_vector(B_RECUR_LANES*16-1 downto 0);
    -- PER LAYER, and the layer term is the whole point.  gdn_block's st_*
    -- port carries (head, col, group) and NO layer index, so the memory OWNER
    -- is what has to fold `layer` in -- and this file did not, while driving
    -- b_layer across every GDN layer.  That is defect C1's shape exactly: one
    -- time-shared block, per-layer state with no layer dimension.
    --
    -- It was LATENT rather than live when it was found, because b_tk0 was
    -- hardwired '1' below and gdn_recur_pipe masks the state read at tk0
    -- (TK0_ED, rtl/gdn_recur_pipe.vhd:503,722), so the shared region was
    -- written and never read back.  It becomes a wrong number on the first
    -- day there is a token loop, which is what this file is heading for.
    -- docs/debugging/2026-08-29_b-layer-dimension.md.
    --
    -- THAT DAY IS 2026-08-29.  `b_tk0` now follows `tok_pos`, so this address
    -- is read at every token but the first and the layer term is LIVE.  The
    -- mutation that deletes it (`mutate_seamgate.sh` S11) survived the seam
    -- gate while tk0 was hardwired and is killed by the `seq` row now.
    --
    -- IT IS A PROCESS VARIABLE, NOT A SIGNAL, AND THAT IS A MODELLING
    -- CHOICE WITH A MEASURED PRICE ATTACHED.  At the real 9B shape this
    -- array is NLY*VH*DM*NBR words of B_RECUR_LANES*16 bits, i.e.
    -- 24*32*128*128*16 = 201,326,592 scalars; the lane count cancels, so no
    -- generic can shrink it.  ghdl-mcode costs ~228 bytes per scalar SIGNAL
    -- (MEASURED, TRACK REALSHAPE), so as a signal this one declaration wants
    -- ~46 GB and `ghdl -r llama_top` -- the DEFAULT generic set, which is the
    -- real shape -- died with STORAGE_ERROR at 24.9 GB.  The same bits as a
    -- variable cost 206 MB and 0.17 s.
    --
    -- WHY IT IS BEHAVIOUR-PRESERVING, which is the part that is not obvious.
    -- `stmem` had exactly two accesses in the whole file, both inside this
    -- one clocked process, and no concurrent statement read it.  So the only
    -- observable difference a signal-to-variable conversion can make is
    -- read-during-write at the SAME address on the SAME edge: with a signal
    -- the read always sees the pre-edge value, because the write is not
    -- applied until the following delta.  A variable applies immediately, so
    -- the READ IS ORDERED BEFORE THE WRITE below and the same pre-edge value
    -- is read.  That ordering is load-bearing; write-first would be a
    -- different memory.  `st_rq` stays a signal, so the port timing at
    -- `st_rdata` is untouched.  docs/debugging/2026-08-29_realfix-9b-shape.md.
    constant STLY : positive := VH*DM*NBR;   -- state words per layer
    type stmem_t is array (0 to NLY*STLY-1)
                    of std_logic_vector(B_RECUR_LANES*16-1 downto 0);

    signal se_rhead, se_whead : integer range 0 to VH-1;
    signal se_rcol, se_wcol : integer range 0 to DM-1;
    signal se_rdata, se_wdata : signed(7 downto 0);
    signal se_wen : std_logic;
    -- lever H: engines 1..B_NB_ENG-1 (slot k = engine k+1, global heads), between
    -- gdn_block and gdn_state_store (plan 2026-11-23-b-lanes-nwide Task 10)
    signal stx_ren, stx_wen, sex_wen : std_logic_vector(eng_nx(B_NB_ENG)-1 downto 0);
    signal stx_rhead, stx_rcol, stx_rgrp, stx_whead, stx_wcol, stx_wgrp,
           sex_rhead, sex_rcol, sex_whead, sex_wcol : nat_arr(0 to eng_nx(B_NB_ENG)-1);
    signal stx_rdata, stx_wdata : std_logic_vector(eng_nx(B_NB_ENG)*B_RECUR_LANES*16-1 downto 0);
    signal sex_rdata, sex_wdata : s8_arr(0 to eng_nx(B_NB_ENG)-1);
    -- Per layer for the same reason as stmem; se_* carries (head, col) only.
    constant SELY : positive := VH*DM;       -- state exponents per layer
    type semem_t is array (0 to NLY*SELY-1) of signed(7 downto 0);
    signal semem : semem_t := (others => (others => '0'));

    -- ---- B_STATE_AXI arm ------------------------------------------------
    -- `gb_start` is what `gdn_block` actually starts on and `j_busy` is what
    -- the job FSM waits on, so the FSM below is UNCHANGED in either mode:
    -- with the tier on, `gdn_job_seq` sits between them and runs the state
    -- load and save around `gdn_block`'s invocation.
    -- The AXI3 burst cap for the state store, DERIVED.  `gdn_state_axi`
    -- refuses a segment with fewer beats than one burst ("a geometry with
    -- fewer beats than one burst transfers nothing at all", its
    -- `bad_fewer_beats_than_one_burst`), and it runs THREE movers whose
    -- segments differ by orders of magnitude: mantissa, exponent and conv.
    -- The EXPONENT segment is the small one -- VH*DM bytes, 4096 at 9B but
    -- only 128 at a bench shape -- so a fixed MAXB of 16 is right at 9B and
    -- fires the refusal at any smaller geometry.  MEASURED 2026-09-03: both
    -- new tiered rows died on exactly that bound check until this was derived.
    -- 32 is AXI_DW/8 with `gdn_state_store`'s default AXI_DW of 256.
    function min4(a, b, c, d : natural) return natural is
      variable m : natural := a;
    begin
      if b < m then m := b; end if;
      if c < m then m := c; end if;
      if d < m then m := d; end if;
      return m;
    end function;
    constant BST_MANT_B : natural := VH*DM*DM*2;
    constant BST_EXP_B  : natural := VH*DM;
    constant BST_CONV_B : natural := (KC-1)*qkv_dim(SHAPE)*2;
    constant BST_MAXB   : natural := min4(16, BST_MANT_B/32,
                                          BST_EXP_B/32, BST_CONV_B/32);
    -- The constants image: KC*QKVN conv-weight words then a 512-byte scalar
    -- block (docs/2026-09-18_b-constants-path.md), so at 9B 65,536 + 512.
    constant BST_CNST_B : natural := KC*qkv_dim(SHAPE)*2 + 512;
    -- B_CONST_HBM without the tier has nothing to move it: refused at
    -- elaboration, the out-of-range-natural idiom (Vivado ignores asserts).
    constant bad_const_hbm_without_state_axi : natural
           := 0 - boolean'pos(B_CONST_HBM and not B_STATE_AXI);
    -- B_NB_ENG > 1 without the tier: the banks are gdn_state_store's, and the
    -- behavioural stmem/semem arm serves engine 0 only.  Refused the same way.
    constant bad_nb_eng_without_state_axi : natural
           := 0 - boolean'pos(B_NB_ENG > 1 and not B_STATE_AXI);

    -- THE STORE'S CONSTANT FACES, B_CONST_HBM only.  Defaulted to zero so
    -- nothing changes unless `gen_st_tier` drives them.
    signal st_cw_w   : std_logic_vector(KC*B_CONV_LANES*16-1 downto 0)
                     := (others => '0');
    signal st_cw_exp : std_logic_vector(3*8-1 downto 0) := (others => '0');
    signal st_dt_m, st_a_m : std_logic_vector(VH*16-1 downto 0)
                     := (others => '0');
    signal st_sn_w   : std_logic_vector(DM*16-1 downto 0) := (others => '0');
    signal st_dt_e, st_a_e, st_sn_e : signed(7 downto 0) := (others => '0');

    signal gb_start : std_logic;
    signal j_busy   : std_logic;
    signal js_b_start, js_busy, js_done, js_err : std_logic := '0';
    signal js_ld, js_sv : std_logic := '0';
    signal js_layer : integer range 0 to NLY-1 := 0;
    signal js_cvw_en : std_logic := '0';
    signal js_cvw_seg : integer range 0 to 2 := 0;
    signal js_cvw_grp : natural range 0 to (VH*DM)/B_CONV_LANES-1 := 0;
    signal js_cvw_data : std_logic_vector(B_CONV_LANES*16-1 downto 0) := (others => '0');
    -- `gdn_job_seq` REGISTERS q_seg/q_grp, so the source sees the address one
    -- edge after issue and must present data one edge after THAT.  A
    -- combinational read of `qkv_b` is one edge EARLY, so this register is
    -- not optional: see the port comment in rtl/gdn_job_seq.vhd, where a
    -- one-stage refill failed 31 of 32 data checks with count and order both
    -- green.
    signal js_q_seg : integer range 0 to 2 := 0;
    signal js_q_grp : natural range 0 to (VH*DM)/B_CONV_LANES-1 := 0;
    signal js_q_data : std_logic_vector(B_CONV_LANES*16-1 downto 0) := (others => '0');

    signal w_mant : std_logic_vector(DM*16-1 downto 0);
    signal w_exp  : integer := 12;
    signal w_taken : std_logic;

    -- The prefetched ACTIVATION inputs, used only when B_SRC_REAL.  They are
    -- signals and not process variables because the conv-tap and scalar
    -- producers are separate processes: `cv_x` has to be combinational in the
    -- registered address, which is what the port contract demands.
    constant QKVN : positive := qkv_dim(SHAPE);
    signal qkv_b  : buf_t(0 to QKVN-1) := (others => (others => '0'));
    signal bet_b, alp_b : buf_t(0 to VH-1) := (others => (others => '0'));
    signal bet_e, alp_e : signed(7 downto 0) := to_signed(12, 8);

    signal z_mant : std_logic_vector(DM*16-1 downto 0) := (others => '0');
    signal z_exp  : signed(7 downto 0) := to_signed(12, 8);
    signal z_valid : std_logic := '0';
    signal z_ready : std_logic;

    signal y_valid, y_last : std_logic;
    signal y_mant : signed(15 downto 0);
    signal b_yexp : signed(7 downto 0);

    -- Deterministic stand-in stimulus, a function of the index and NOTHING
    -- else, so that changing a handshake cannot change one input value.  That
    -- is the whole basis of the cross-skew comparison.  Range is a 12-bit
    -- signed centred on zero, matching `tb_gdn_block`'s m12: full-scale int16
    -- would make every comparison a comparison of clamps.
    function m12(a, b : integer) return signed is
      variable x : unsigned(31 downto 0);
      variable t : unsigned(63 downto 0);
    begin
      t := to_unsigned(a mod 1048576, 32) * to_unsigned(1103515245, 32);
      x := t(31 downto 0) + to_unsigned((b mod 100000) * 12345, 32);
      x := x xor shift_right(x, 15);
      t := x * to_unsigned(668265261, 32);
      x := t(31 downto 0);
      x := x xor shift_right(x, 13);
      return to_signed(to_integer(x(11 downto 0)) - 2048, 16);
    end function;

    -- ------------------------------------------------------------------
    -- B'S y BUFFER, AS A BLOCK RAM RATHER THAN A PROCESS VARIABLE.
    --
    -- This is the SECOND of the two 196,608-bit process variables that stop
    -- `synth_design` finishing RTL Elaboration on the card top.  The first
    -- was `zb`, fixed above; MEASURED 2026-09-15, with `zb` already fixed a
    -- `fk33_card` OOC run still went silent 16 s in and had written nothing
    -- more 44 minutes later, at 9.49 GB and climbing.  Vivado's message for
    -- both is `[Synth 8-3391] ... Failed to dissolve the memory into bits
    -- because the number of bits (196608) is too large`.
    --
    -- WHY A SIGNAL AND NOT A WIDER VARIABLE.  `zb` had to become word-wide
    -- because it is READ DM elements at a time; `yb` is read ONE element per
    -- cycle, so it needs no packing at all.  What it needs is to stop being a
    -- process variable: a variable reads back the same-cycle written value,
    -- which no block RAM implements, so no `ram_style` can apply to one.
    -- `rtl/region_mem.vhd` is this file's working precedent for the shape.
    --
    -- ONE WRITE SITE AND ONE READ SITE, which is what makes it inferrable.
    -- region_mem records the boundary: at THREE read sites Vivado reports
    -- `[Synth 8-6849] Infeasible attribute ram_style = "block"` and falls
    -- back to LUTRAM; at two it recognises the template.  Keep it at one of
    -- each -- a second reader added later silently costs the BRAM.
    --
    -- SIZED VH*DM, NOT A_MAXROWS.  The code's own bound is the assert in
    -- S_RUN, `ycnt = VH*DM` = 4,096; A_MAXROWS is 12,288 and was 3x
    -- oversized here exactly as it was for `zb`.
    --
    -- THE ONE BEHAVIOURAL DIVERGENCE, stated rather than buried.  A variable
    -- write is visible to a read in the SAME cycle and a signal write is not.
    -- Here every write happens on `y_valid` and the only read is in S_DRAIN,
    -- which is entered after `j_busy` falls, so the write stream is complete
    -- before the first read and the two cannot overlap in normal operation.
    -- They can overlap ONLY when a y beat arrives outside the run window --
    -- which already sets `f_lost_b` and already reports an error, because
    -- `y_valid` has no ready and that beat was lost regardless.  So the
    -- divergence is confined to a path this file already treats as a fault,
    -- and it is not reachable by a correct producer.
    -- ------------------------------------------------------------------
    signal ybs : buf_t(0 to VH*DM-1);
    attribute ram_style : string;
    attribute ram_style of ybs : signal is "block";

  begin
    u_ready(U_B) <= rdy;
    u_done(U_B)  <= dn;
    u_err(U_B)   <= '0';
    u_done_epoch((U_B+1)*EPOCH_W-1 downto U_B*EPOCH_W) <= std_logic_vector(ep);
    u_y_exp((U_B+1)*EXP_W-1 downto U_B*EXP_W) <= std_logic_vector(yexp);

    u_gdn : entity work.gdn_block
      generic map(
        KEY_HEADS => KH, VAL_HEADS => VH, DIM => DM, KCONV => KC,
        LAYERS => NLY, CONV_LANES => B_CONV_LANES,
        RECUR_LANES => B_RECUR_LANES, RECUR_SLOTS => B_RECUR_SLOTS,
        L2_LANES => B_L2_LANES, SILU_LANES => B_SILU_LANES,
        RMS_LANES => B_RMS_LANES, STRICT_PRODUCER => STRICT,
        NB_ENG => B_NB_ENG)
      port map(
        clk => clk, rst => rst,
        start => gb_start, layer => b_layer, tk0 => b_tk0, busy => b_busy,
        seq_rst => b_seq_rst,
        cap_req => cap_req, cap_layer => cap_layer, cap_seg => cap_seg,
        cap_exp => cap_exp, cap_ready => cap_ready,
        cv_seg => cv_seg, cv_ren => cv_ren, cv_grp => cv_grp,
        cv_x => cv_x, cv_w => cv_w, cv_cw_exp => cv_cw_exp,
        cv_taken => cv_taken, eseg_taken => eseg_taken,
        sc_head => sc_head,
        sc_al_m => sc_al_m, sc_al_e => sc_al_e,
        sc_dt_m => sc_dt_m, sc_dt_e => sc_dt_e,
        sc_a_m => sc_a_m, sc_a_e => sc_a_e,
        sc_b_m => sc_b_m, sc_b_e => sc_b_e, sc_taken => sc_taken,
        st_ren => st_ren, st_rhead => st_rhead, st_rcol => st_rcol,
        st_rgrp => st_rgrp, st_rdata => st_rdata,
        st_wen => st_wen, st_whead => st_whead, st_wcol => st_wcol,
        st_wgrp => st_wgrp, st_wdata => st_wdata,
        se_rhead => se_rhead, se_rcol => se_rcol, se_rdata => se_rdata,
        se_wen => se_wen, se_whead => se_whead, se_wcol => se_wcol,
        se_wdata => se_wdata,
        w_mant => w_mant, w_exp => w_exp, w_taken => w_taken,
        z_mant => z_mant, z_exp => z_exp,
        z_valid => z_valid, z_ready => z_ready,
        y_valid => y_valid, y_mant => y_mant, y_last => y_last,
        y_exp => b_yexp, done => b_done,
        err_conv => open, err_g => open, err_se => open, y_sat => open,
        dbg_col_ready => open, dbg_col_drop => open,
        stx_ren => stx_ren, stx_rhead => stx_rhead, stx_rcol => stx_rcol,
        stx_rgrp => stx_rgrp, stx_rdata => stx_rdata,
        stx_wen => stx_wen, stx_whead => stx_whead, stx_wcol => stx_wcol,
        stx_wgrp => stx_wgrp, stx_wdata => stx_wdata,
        sex_rhead => sex_rhead, sex_rcol => sex_rcol, sex_rdata => sex_rdata,
        sex_wen => sex_wen, sex_whead => sex_whead, sex_wcol => sex_wcol,
        sex_wdata => sex_wdata);

    -- ---- memories 1 and 2, in one of two forms --------------------------
    -- FALSE: every GDN layer's state on chip.  MEASURED at 5,472 RAMB36
    -- against 672 on the part, and the only reason `gb_real` does not fit.
    -- TRUE: one resident layer in `gdn_state_store`, the rest over AXI.
    -- See the `B_STATE_AXI` generic.
    gen_st_flat : if not B_STATE_AXI generate
    -- ---- memory 1: the recurrent state.  Registered, one cycle. ---------
      st_rdata <= st_rq;
      stmem_p : process(clk) is
        variable a : integer;
        variable stmem : stmem_t := (others => (others => '0'));
      begin
        if rising_edge(clk) then
          -- b_layer is registered at job issue and held for the whole
          -- invocation, so it is stable across every access the block makes.
          --
          -- READ FIRST.  See the declaration comment: with `stmem` a variable
          -- the statement order IS the read-during-write policy, and read-old
          -- is what the signal form gave.  Do not reorder these two blocks.
          if st_ren = '1' then
            a := b_layer*STLY + st_rhead*DM*NBR + st_rcol*NBR + st_rgrp;
            st_rq <= stmem(a);
          end if;
          if st_wen = '1' then
            a := b_layer*STLY + st_whead*DM*NBR + st_wcol*NBR + st_wgrp;
            stmem(a) := st_wdata;
          end if;
        end if;
      end process;

      -- ---- memory 2: the state exponents.  COMBINATIONAL read. -----------
      se_rdata <= semem(b_layer*SELY + se_rhead*DM + se_rcol);
      semem_p : process(clk) is
      begin
        if rising_edge(clk) then
          if se_wen = '1' then
            semem(b_layer*SELY + se_whead*DM + se_wcol) <= se_wdata;
          end if;
        end if;
      end process;
    end generate gen_st_flat;

    gen_st_tier : if B_STATE_AXI generate
      -- The store's st_*/se_* ports are `gdn_block`'s VERBATIM, which is why
      -- this is a drop-in for both processes above and why nothing between
      -- here and `gdn_block` changes shape.
      -- THE FOUR BYTE SIZES ARE DERIVED, NOT DEFAULTED.  `gdn_state_store`'s
      -- defaults (1101824 / 1048576 / 4096 / 49152) are the 9B manifest's
      -- numbers, and they are RIGHT ONLY AT 9B.  Left defaulted, this instance
      -- would address HBM with 9B strides at every other shape -- silently, and
      -- invisibly at 9B, which is the only shape anyone had looked at.
      --
      -- Each is the geometry, and each reproduces the 9B manifest constant:
      --   mant   VH*DM*DM*2      = 32*128*128*2 = 1048576   (stmem: VH*DM*NBR
      --                            entries of RECUR_LANES*16 bits, and
      --                            NBR = DM/RECUR_LANES, so the lanes cancel)
      --   exp    VH*DM           = 32*128       =    4096   (one byte per
      --                                                      head, col)
      --   conv   (KC-1)*QKVN*2   = 3*8192*2     =   49152   (the STORED taps;
      --                            the current column is this token's qkv)
      --   stride mant+exp+conv                  = 1101824
      u_state : entity work.gdn_state_store
        generic map(VAL_HEADS => VH, DIM => DM, RECUR_LANES => B_RECUR_LANES,
                    LAYERS => NLY, KEY_HEADS => KH, KCONV => KC,
                    CONV_LANES => B_CONV_LANES,
                    MANT_BYTES   => BST_MANT_B,
                    EXP_BYTES    => BST_EXP_B,
                    CONV_BYTES   => BST_CONV_B,
                    LAYER_STRIDE => BST_MANT_B + BST_EXP_B + BST_CONV_B,
                    MAXB         => BST_MAXB,
                    CONST_EN     => B_CONST_HBM,
                    CONST_STRIDE => BST_CNST_B,
                    CONST_BYTES  => BST_CNST_B,
                    -- ---- THE MOVER'S THROUGHPUT LEVERS, TRACK BENABLE ----
                    -- 2026-09-20.  These three are the ONLY change: they are
                    -- `gdn_state_store`'s own generics, all three defaulting
                    -- to the shipping behaviour, and nothing about the port
                    -- shapes `gdn_block` sees changes.
                    --
                    -- WHY.  MEASURED on the card, one B_JOB step is 660,601
                    -- cycles and there are 24 of them per token, which is
                    -- about half the token on the lane-striped image.
                    -- MEASURED in GHDL (sim/tb_bmover_phases.vhd, the phase
                    -- table in docs/debugging/2026-09-20_b-job-660k-cycles.md)
                    -- the bound is the mover's PER-BEAT HANDSHAKE, not HBM
                    -- latency and not HBM bandwidth: the shipping mover takes
                    -- a mantissa beat in WPB+1 cycles on a load and WPB+3 on a
                    -- save, 5 and 7 at this shape, and the 32,768 mantissa
                    -- beats alone are 393,280 of the 644,172 the bench
                    -- accounts for.
                    --
                    -- WIDE gives `gdn_state_mem` a beat-wide port so the
                    -- mantissa mover moves one AXI beat per cycle (5/7 -> 1/1).
                    -- PIPE overlaps the handshake with the unpack in the three
                    -- NARROW movers, which have no beat-wide port.  Together,
                    -- MEASURED: 644,172 -> 307,784 cycles per job.
                    --
                    -- MAXOUT 8 rather than the default 4 because WIDE makes
                    -- the consumer fast enough to EXPOSE the read latency:
                    -- 4 bursts of 16 beats cover 64 cycles of it, and the HBM
                    -- read latency at 75 MHz is an ESTIMATE (40 to 80), not a
                    -- measurement.  MEASURED in the bench, 8 costs 0 cycles at
                    -- every latency tested and saves 17,374 at 80.  Its area,
                    -- MEASURED OOC at the 9B geometry, is +1 FF over MAXOUT 4
                    -- (hw/fk33/results/bmover_ooc_2026-09-20/README.md); the
                    -- two levers together are +1,004 LUT / +1,040 FF, with
                    -- BRAM, URAM (32 URAM288, unchanged) and DSP unmoved and
                    -- the post-synthesis WNS estimate 0.36 ns BETTER.
                    -- NWIDE, the THREE NARROW movers (exponent, conv taps,
                    -- constants), TRACK BNARROW 748ff91.  WIDE fixed only the
                    -- mantissa path; these three still unpacked one word per
                    -- cycle because WPB = AXI_DW/WORD_BITS is 32 and 16 for
                    -- them, which is exactly the per-beat cost that was
                    -- MEASURED.  A 9B B job 307,784 -> 222,805 cycles,
                    -- -84,979 at read latency 0, 40 and 80 alike.
                    -- MEASURED OOC (hw/fk33/results/bnarrow_ooc_2026-09-20):
                    -- +28 BRAM tiles AND -368 LUT / -1,659 FF -- the movers
                    -- give back more logic than the banked memories take, so
                    -- CLB pressure falls on a card that places at 99.81% CLB.
                    -- 8-10226 and 8-7186 are zero in every arm.
                    NWIDE        => B_NWIDE,
                    NB_ENG       => B_NB_ENG,
                    MAXOUT       => 8,
                    PIPE         => true,
                    WIDE         => true)
        port map(
          clk => clk, rst => rst,
          load_start => js_ld, save_start => js_sv,
          layer => js_layer, state_base => bst_state_base,
          const_base => bst_const_base,
          -- The constants faces.  `cw_seg`/`cw_grp` take the same
          -- unregistered address as the tap face and for the same reason
          -- (see cv_seg below): one-cycle contract, data next cycle.
          cw_seg => cv_seg, cw_grp => cv_grp, cw_w => st_cw_w,
          cw_exp => st_cw_exp,
          sc_dt_m => st_dt_m, sc_a_m => st_a_m, sn_w => st_sn_w,
          sc_dt_e => st_dt_e, sc_a_e => st_a_e, sn_exp => st_sn_e,
          busy => bst_busy_i, done => js_done, err => js_err,
          st_ren => st_ren, st_rhead => st_rhead, st_rcol => st_rcol,
          st_rgrp => st_rgrp, st_rdata => st_rdata,
          st_wen => st_wen, st_whead => st_whead, st_wcol => st_wcol,
          st_wgrp => st_wgrp, st_wdata => st_wdata,
          se_rhead => se_rhead, se_rcol => se_rcol, se_rdata => se_rdata,
          se_wen => se_wen, se_whead => se_whead, se_wcol => se_wcol,
          se_wdata => se_wdata,
          -- THE TAP FACE IS NOW READ, 2026-09-05.  The two producers are NOT
          -- swapped wholesale, because they cannot be: memory 3 supplies
          -- `cv_w`/`cv_cw_exp` as well as the taps and the store carries only
          -- taps.  So the split is by TAP AGE -- the store supplies the KC-1
          -- OLDER columns (`cvdata_p` filled those with zeros), memory 3 keeps
          -- the newest column and both weights.
          --
          -- THE TIMING LINES UP EXACTLY, and that is why the unregistered
          -- `cv_seg`/`cv_grp` are passed and not `cvq_*`.  This port samples
          -- seg/grp on the rising edge and presents `cv_x` the NEXT cycle
          -- (:128); memory 3 is a registered ADDRESS (`cvaddr_p`) feeding a
          -- combinational DATA process (`cvdata_p`), which is the same
          -- one-cycle contract.  Feeding this port the ALREADY-registered
          -- `cvq_*` would land the stored taps one cycle late against the
          -- newest column they are summed with.
          cv_seg => cv_seg, cv_grp => cv_grp, cv_x => st_cv_x,
          cvw_en => js_cvw_en, cvw_seg => js_cvw_seg, cvw_grp => js_cvw_grp,
          cvw_data => js_cvw_data, tok_adv => tok_adv_i,
          r_arvalid => bst_arvalid_i, r_arready => sst_arready,
          r_araddr => bst_araddr_i, r_arlen => bst_arlen_i,
          r_arsize => bst_arsize_i, r_arburst => bst_arburst_i,
          r_rvalid => sst_rvalid, r_rready => bst_rready_i,
          r_rdata => bst_rdata, r_rlast => bst_rlast, r_rresp => bst_rresp,
          w_awvalid => bst_awvalid_i, w_awready => bst_awready,
          w_awaddr => bst_awaddr_i, w_awlen => bst_awlen_i,
          w_awsize => bst_awsize_i, w_awburst => bst_awburst_i,
          w_wvalid => bst_wvalid_i, w_wready => bst_wready,
          w_wdata => bst_wdata_i, w_wstrb => bst_wstrb_i,
          w_wlast => bst_wlast_i,
          w_bvalid => bst_bvalid, w_bready => bst_bready_i,
          w_bresp => bst_bresp,
          stx_ren => stx_ren, stx_rhead => stx_rhead, stx_rcol => stx_rcol,
          stx_rgrp => stx_rgrp, stx_rdata => stx_rdata,
          stx_wen => stx_wen, stx_whead => stx_whead, stx_wcol => stx_wcol,
          stx_wgrp => stx_wgrp, stx_wdata => stx_wdata,
          sex_rhead => sex_rhead, sex_rcol => sex_rcol, sex_rdata => sex_rdata,
          sex_wen => sex_wen, sex_whead => sex_whead, sex_wcol => sex_wcol,
          sex_wdata => sex_wdata);

      u_jobseq : entity work.gdn_job_seq
        generic map(VAL_HEADS => VH, DIM => DM, KEY_HEADS => KH,
                    KCONV => KC, CONV_LANES => B_CONV_LANES, LAYERS => NLY)
        port map(
          clk => clk, rst => rst,
          start => b_start, layer => b_layer,
          busy => js_busy, done => open, err => open,
          ss_load_start => js_ld, ss_save_start => js_sv,
          ss_layer => js_layer, ss_done => js_done, ss_err => js_err,
          cvw_en => js_cvw_en, cvw_seg => js_cvw_seg,
          cvw_grp => js_cvw_grp, cvw_data => js_cvw_data,
          b_start => js_b_start, b_busy => b_busy,
          q_seg => js_q_seg, q_grp => js_q_grp, q_data => js_q_data);

      bst_done_i <= js_done;
      bst_err_i  <= js_err;

      -- THE ONE REGISTER STAGE.  Addressed exactly as `cvdata_p`'s
      -- `t = KC-1` branch addresses this token's column, which is the only
      -- place in this file that already computes it.
      qcol_p : process(clk) is
        variable sbase, ch : integer;
      begin
        if rising_edge(clk) then
          if    js_q_seg = 0 then sbase := 0;
          elsif js_q_seg = 1 then sbase := KH*DM;
          else                    sbase := 2*KH*DM; end if;
          for ln in 0 to B_CONV_LANES-1 loop
            ch := sbase + js_q_grp*B_CONV_LANES + ln;
            if ch < QKVN then
              js_q_data((ln+1)*16-1 downto ln*16) <= std_logic_vector(qkv_b(ch));
            else
              js_q_data((ln+1)*16-1 downto ln*16) <= (others => '0');
            end if;
          end loop;
        end if;
      end process;
    end generate gen_st_tier;

    -- `gdn_block` starts from the sequencer when the tier is on, and the job
    -- FSM waits on the sequencer instead of on `gdn_block` directly.
    gb_start <= js_b_start when B_STATE_AXI else b_start;
    j_busy   <= js_busy    when B_STATE_AXI else b_busy;

    -- ---- memory 3: conv taps and weights.  Registered ADDRESS, ---------
    -- combinational DATA, which is what a BRAM with a registered address
    -- port gives and what the port comment demands.
    cvaddr_p : process(clk) is
    begin
      if rising_edge(clk) then
        cvq_seg <= cv_seg;
        cvq_grp <= cv_grp;
      end if;
    end process;

    -- ONE pulse per token: the `tok_done`/`tok_ack` handshake, which is the
    -- same edge `tokp` uses to advance `tok_pos`, so the store's rotation and
    -- this file's sequence position cannot drift apart.  Held at '0' when the
    -- state tier is absent, where nothing reads it.
    tok_adv_i <= tok_done_i and tok_ack when B_STATE_AXI else '0';

    -- `st_cv_x` IS in the sensitivity list: it is read below whenever
    -- B_STATE_AXI, and a combinational process that reads a signal it does not
    -- list simulates differently from the hardware it synthesises to.
    cvdata_p : process(cvq_seg, cvq_grp, qkv_b, st_cv_x, st_cw_w) is
      variable xv, wv : std_logic_vector(KC*B_CONV_LANES*16-1 downto 0);
      variable b, ch, sbase : integer;
    begin
      -- The conv WEIGHTS are learned constants in every configuration.
      -- With B_CONST_HBM they are the MODEL'S, read off the store's weight
      -- face at the same (seg, grp) and in the same bit order this loop
      -- builds: tap t lane ln at (t*B_CONV_LANES + ln)*16, t = KC-1 newest.
      if B_CONST_HBM then
        wv := st_cw_w;
      else
        for t in 0 to KC-1 loop
          for ln in 0 to B_CONV_LANES-1 loop
            b := (t*B_CONV_LANES + ln)*16;
            wv(b+15 downto b) :=
              std_logic_vector(m12(cvq_seg*65537 + cvq_grp*13, t*101 + ln + 5));
          end loop;
        end loop;
      end if;

      if B_SRC_REAL then
        -- q | k | v in that channel order, the same two boundaries
        -- `seq_opdec`'s MSEG mechanism and this file's `last_seg` use.
        if    cvq_seg = 0 then sbase := 0;
        elsif cvq_seg = 1 then sbase := KH*DM;
        else                   sbase := 2*KH*DM; end if;
        for t in 0 to KC-1 loop
          for ln in 0 to B_CONV_LANES-1 loop
            b := (t*B_CONV_LANES + ln)*16;
            if t = KC-1 then
              ch := sbase + cvq_grp*B_CONV_LANES + ln;
              if ch < QKVN then
                xv(b+15 downto b) := std_logic_vector(qkv_b(ch));
              else
                xv(b+15 downto b) := (others => '0');
              end if;
            elsif B_STATE_AXI then
              -- THE STORED HISTORY, 2026-09-05.  `gdn_state_store` holds the
              -- previous KC-1 columns (49,152 B per layer) and presents them
              -- OLDEST FIRST on `cv_x`, with the current column excluded --
              -- which is exactly this loop's `t = 0 .. KC-2`, same `b`, same
              -- `B_CONV_LANES`.  So the index is shared, not converted.
              xv(b+15 downto b) := st_cv_x(b+15 downto b);
            else
              -- Older than the first token, and with no state tier there is
              -- nowhere else for them to come from.  `gdn_exp_capture`'s
              -- tvalid mask excludes these AT TOKEN 0; from token 1 it does
              -- NOT, which is what the `tok_pos` assert below still refuses.
              xv(b+15 downto b) := (others => '0');
            end if;
          end loop;
        end loop;
      else
        for t in 0 to KC-1 loop
          for ln in 0 to B_CONV_LANES-1 loop
            b := (t*B_CONV_LANES + ln)*16;
            xv(b+15 downto b) :=
              std_logic_vector(m12(cvq_seg*104729 + cvq_grp*31, t*17 + ln));
          end loop;
        end loop;
      end if;
      cv_x <= xv;
      cv_w <= wv;
    end process;

    -- Per SEGMENT, published one cycle behind `cv_seg` like a register file.
    cvsq : process(clk) is
    begin
      if rising_edge(clk) then
        if B_CONST_HBM then
          -- The packer's per-segment exponent for this layer, a level from
          -- the end of the load phase; registered here like the stand-in so
          -- gdn_block's cv_seg-before-cv_cw_exp ordering is unchanged.
          cv_cw_exp <= signed(st_cw_exp(cv_seg*8+7 downto cv_seg*8));
        else
          cv_cw_exp <= to_signed(12 + cv_seg, 8);
        end if;
      end if;
    end process;

    -- ---- memory 4: the four scalars.  Registered, one cycle. -----------
    scq : process(clk) is
    begin
      if rising_edge(clk) then
        sc_head_q <= sc_head;
      end if;
    end process;

    scdrv : process(sc_head_q, alp_b, bet_b, alp_e, bet_e,
                    st_dt_m, st_a_m, st_dt_e, st_a_e) is
      variable ix : integer;
    begin
      ix      := sc_head_q;
      -- ssm_dt_bias and ssm_a are LEARNED per-head weights.  They have no
      -- region and their scale does not move with the token.
      if B_CONST_HBM then
        -- The model's, from the store's scalar block; head ix at ix*16.
        sc_dt_m <= signed(st_dt_m(ix*16+15 downto ix*16));
        sc_a_m  <= signed(st_a_m(ix*16+15 downto ix*16));
        sc_dt_e <= st_dt_e;
        sc_a_e  <= st_a_e;
      else
        sc_dt_m <= m12(ix*31 + 2, 3);
        -- ssm_a is -exp(A_log), so `a` is always <= 0 and the decay never
        -- amplifies.  A positive one would exercise a case the model cannot
        -- produce.
        sc_a_m  <= -abs(m12(ix*31 + 3, 4));
        sc_dt_e <= to_signed(12, 8);
        sc_a_e  <= to_signed(12, 8);
      end if;
      if B_SRC_REAL then
        -- alpha and beta ARE per-token activations: subsystem A projects them
        -- into R_ALPHA and R_BETA, one element per value head, which is
        -- exactly `sc_head`'s index.
        sc_al_m <= alp_b(ix);
        sc_b_m  <= bet_b(ix);
        sc_al_e <= alp_e;
        sc_b_e  <= bet_e;
      else
        sc_al_m <= m12(ix*31 + 1, 2);
        sc_b_m  <= m12(ix*31 + 4, 5);
        sc_al_e <= to_signed(12, 8);
        sc_b_e  <= to_signed(12, 8);
      end if;
    end process;

    -- ---- memory 5: the ssm_norm weight.  A level. ----------------------
    wdrv : process(all) is
    begin
      if B_CONST_HBM then
        -- The model's ssm_norm weight and its exponent, from the store.
        w_mant <= st_sn_w;
        w_exp  <= to_integer(st_sn_e);
      else
        for j in 0 to DM-1 loop
          w_mant((j+1)*16-1 downto j*16) <= std_logic_vector(m12(4242, j));
        end loop;
        w_exp <= 12;
      end if;
    end process;

    -- ---- the adapter, the z producer and the y sink --------------------
    bp : process(clk) is
      type st_t is (S_IDLE, S_QRD, S_BRD, S_ARD, S_ZRD, S_CAPW, S_CAPR,
                    S_GO, S_ARM, S_RUN, S_DRAIN, S_DONE);
      variable st : st_t := S_IDLE;
      -- `zb` IS READ DM ELEMENTS AT A TIME, SO IT IS STORED DM-WIDE.
      --
      -- It used to be `buf_t(0 to A_MAXROWS-1)` -- 12,288 x 16 = 196,608 bits
      -- of PROCESS VARIABLE -- read below as
      --     for j in 0 to DM-1 loop ... zb(h*DM + j) ... end loop;
      -- i.e. a DM-way PARALLEL COMBINATIONAL read at an arbitrary base.  That
      -- is not a memory pattern under any `ram_style`, and MEASURED 2026-09-14
      -- it is what stopped the card top elaborating at all:
      --   ERROR: [Synth 8-3391] Unable to infer a block/distributed RAM for
      --   'gb_real.bp.zb_reg' ... number of bits (196608) is too large
      -- `synth_design -rtl -top fk33_llama_top` never finished RTL Elaboration
      -- for 60 h; with A_MAXROWS forced to 512 it finished in 4 minutes with
      -- zero errors.  See
      -- docs/debugging/2026-09-14_the-wall-is-a-3d-ram-vivado-warned-about.md.
      --
      -- THE REWRITE IS AN IDENTITY, not an approximation:
      --   * S_ZRD writes indices 0 .. VH*DM-1 STRICTLY SEQUENTIALLY (`k` rises
      --     by one per cycle and the write is `zb(k-2)`), so staging DM
      --     elements and committing one word cannot reorder anything.
      --   * the ONLY read is `zb(h*DM + j)` for all j in 0..DM-1, which is
      --     exactly word `h`.
      --   * every write completes in S_ZRD before the z handshake, which runs
      --     only in S_GO/S_ARM/S_RUN, so no word is read before it is whole.
      -- A_MAXROWS was also 3x oversized here: the code's own bound is
      -- `k < VH*DM` = 4,096, against A_MAXROWS = 12,288.
      type zw_t is array (0 to VH-1) of std_logic_vector(DM*16-1 downto 0);
      variable zbw   : zw_t;
      variable zstg  : std_logic_vector(DM*16-1 downto 0) := (others => '0');
      variable zlane : natural range 0 to DM-1 := 0;
      variable zword : natural range 0 to VH-1 := 0;
      -- `yb` is gone; it is the signal `ybs` declared above this process.
      variable j_dst, j_rows, j_lay : natural := 0;
      variable k, seg, h, ycnt : natural := 0;
      variable zi : natural := 0;
    begin
      if rising_edge(clk) then
        ur_en(U_B) <= '0';
        uw_en(U_B) <= '0';
        cap_req    <= '0';
        b_start    <= '0';

        if rst = '1' then
          st := S_IDLE; rdy <= '1'; dn <= '0'; z_valid <= '0';
        else
          if job_issue_oh(U_B) = '1' then
            j_dst  := to_integer(job_dst(6 downto 0));
            j_rows := to_integer(job_n_rows(15 downto 0));
            j_lay  := to_integer(job_ordinal);
            -- `job_ordinal` IS the GDN layer ordinal, 0 .. gdn_layers-1.  It
            -- is taken, not derived.  D spec 4.1 and 6.1: the field is
            -- per-KIND ("B: 0..47, C: 0..15" at the 27B shape), the host
            -- generator computes `gdn_ord(i) = i - (i+1)/attn_interval`, and
            -- `rtl/seq_top_skel.vhd:403` wires the latched ordinal straight
            -- into `b_w_sel` with no arithmetic at all -- which is the point
            -- of the field and the reason spec 4.1 says D does not compute
            -- these (a divide by a generic `attn_interval` is not free).
            --
            -- THIS LINE USED TO RE-DERIVE THE ORDINAL FROM A BLOCK INDEX, and
            -- that was defect ORD-1: the only generator that agreed was
            -- `sim/llama_sched_pkg.vhd`, which stamped `blk mod 64`, while
            -- `sim/seq_tbl_pkg.vhd` and `tools/gen_layer_program.py` both
            -- stamp the per-kind ordinal the spec defines.  MEASURED at the
            -- 9B shape: driving the manifest-stamped program into the old
            -- code addressed the wrong layer on 29 of 32 blocks.  See
            -- `docs/debugging/2026-08-29_ordinal-two-meanings.md`.
            --
            -- SIMULATION ONLY, and BEFORE the assignment on purpose: the
            -- signal's own range would abort first and print only
            -- "bound check failure", which says nothing about why.  A VHDL
            -- integer range is a WIDTH in synthesis and not a check, so
            -- nothing here or on the card catches this on silicon -- see the
            -- write-up's section on what -1 actually does.
            assert j_lay < NLY
              report "llama_top: unit B was issued ordinal "
                   & integer'image(j_lay) & " but this shape has only "
                   & integer'image(NLY) & " GDN layers.  `ordinal` is the "
                   & "PER-KIND layer index (D spec 4.1), not the block index."
              severity failure;
            b_layer  <= j_lay;
            ep       <= job_epoch;
            rdy      <= '0';
            k        := 0;
            ycnt     := 0;
            seg      := 0;
            h        := 0;
            zi       := 0;
            if B_SRC_REAL then
              st := S_QRD;
              b_exp_region <= to_unsigned(R_QKV, 8);
              b_exp_seg    <= "00";
            else
              st := S_ZRD;
              b_exp_region <= to_unsigned(R_Z, 8);
              b_exp_seg    <= "00";
            end if;
          end if;

          -- The un-refusable y stream.  Outside the FSM: a beat that arrives
          -- where it was not expected must still be ACCEPTED, then reported.
          if y_valid = '1' then
            if st /= S_RUN then
              f_lost_b <= '1';
              report "llama_top: unit B emitted a y element outside its run "
                   & "window.  y_valid has no ready, so this element is LOST."
                severity error;
            end if;
            if ycnt < VH*DM then ybs(ycnt) <= y_mant; end if;
            ycnt := ycnt + 1;
          end if;

          case st is
            when S_IDLE => null;

            -- ---- B_SRC_REAL only: the three activation prefetches --------
            -- Same two-edge region-read discipline as every other adapter in
            -- this file: the address is registered here and the memory
            -- registers the data, so an address issued at k is consumed at
            -- k-2 and the loop runs to n+1 to drain.  Consuming at k-1 is
            -- defect 3 and it is silent.
            when S_QRD =>
              if k < QKVN then
                ur_en(U_B)   <= '1';
                ur_reg(U_B)  <= R_QKV;
                ur_addr(U_B) <= k;
              end if;
              if k >= 2 then qkv_b(k-2) <= el_rdata; end if;
              if k = QKVN+1 then
                k := 0;
                b_exp_region <= to_unsigned(R_BETA, 8);
                st := S_BRD;
              else
                k := k + 1;
              end if;

            when S_BRD =>
              if k < VH then
                ur_en(U_B)   <= '1';
                ur_reg(U_B)  <= R_BETA;
                ur_addr(U_B) <= k;
              end if;
              if k >= 2 then bet_b(k-2) <= el_rdata; end if;
              if k = VH+1 then
                assert exp_rd_valid = '1'
                  report "llama_top: unit B read R_BETA's exponent before "
                       & "anything captured it."
                  severity error;
                bet_e <= resize(exp_rd_data, 8);
                k := 0;
                b_exp_region <= to_unsigned(R_ALPHA, 8);
                st := S_ARD;
              else
                k := k + 1;
              end if;

            when S_ARD =>
              if k < VH then
                ur_en(U_B)   <= '1';
                ur_reg(U_B)  <= R_ALPHA;
                ur_addr(U_B) <= k;
              end if;
              if k >= 2 then alp_b(k-2) <= el_rdata; end if;
              if k = VH+1 then
                assert exp_rd_valid = '1'
                  report "llama_top: unit B read R_ALPHA's exponent before "
                       & "anything captured it."
                  severity error;
                alp_e <= resize(exp_rd_data, 8);
                k := 0;
                b_exp_region <= to_unsigned(R_Z, 8);
                st := S_ZRD;
              else
                k := k + 1;
              end if;

            -- Read the whole gate region into a buffer BEFORE starting, so
            -- the z handshake never has to wait on a region read while the
            -- block is running.
            when S_ZRD =>
              -- PATH-INDEPENDENT CURSOR RESET, and the reason it is written
              -- this way.  There are TWO transitions into S_ZRD -- the
              -- `not B_SRC_REAL` bypass and the alpha path after S_ARD -- and
              -- the first version of this fix reset the cursors on only one of
              -- them.  MEASURED: `tb_llama_top` went from PASS 8 to FAIL 6 with
              -- `R_X(0)` off by 29, because the second sweep entered with a
              -- saturated `zword` and every element landed in the last word.
              -- Both paths set `k := 0` before entering, so keying the reset off
              -- `k = 0` cannot be missed by a future third path.
              if k = 0 then zlane := 0; zword := 0; end if;
              if k < VH*DM then
                ur_en(U_B)   <= '1';
                ur_reg(U_B)  <= R_Z;
                ur_addr(U_B) <= k;
              end if;
              -- Was `zb(k-2) := el_rdata`.  Same element, same order; the
              -- word is committed when its last lane arrives.
              if k >= 2 then
                zstg((zlane+1)*16-1 downto zlane*16) :=
                  std_logic_vector(el_rdata);
                if zlane = DM-1 then
                  zbw(zword) := zstg;
                  zlane := 0;
                  -- NO CLAMP.  `zword` is `natural range 0 to VH-1`, so an
                  -- overrun is a loud range error in simulation.  The first
                  -- version clamped here, which converted exactly that fault
                  -- into silent corruption and cost a full bench cycle to find.
                  if zword /= VH-1 then zword := zword + 1; end if;
                else
                  zlane := zlane + 1;
                end if;
              end if;
              if k = VH*DM+1 then
                z_exp <= resize(exp_rd_data, 8);
                k := 0;
                st := S_CAPW;
              else
                k := k + 1;
              end if;

            -- One capture per q/k/v segment, carrying A's y_exp for that
            -- projection.  Hold-until-ready on both sides: wait for
            -- cap_ready with cap_req low, pulse for one cycle, then wait for
            -- cap_ready again before the next.
            when S_CAPW =>
              if cap_ready = '1' and cap_req = '0' then
                cap_layer <= b_layer;
                cap_seg   <= seg;
                cap_exp   <= qkv_exp(seg);
                cap_req   <= '1';
                st        := S_CAPR;
              end if;

            when S_CAPR =>
              if cap_ready = '1' then
                if seg = 2 then st := S_GO; else seg := seg + 1; st := S_CAPW; end if;
              end if;

            when S_GO =>
              b_start <= '1';
              -- `tk0` IS THE SEQUENCE POSITION, NOT A CONSTANT.  This line
              -- read `b_tk0 <= '1'` -- "one token only; there is no token
              -- loop yet" -- and the premise expired: `sim/tb_llama_top_seq`
              -- runs NTOK = 3 and is a gate row.  Driving it high at every
              -- token makes `rtl/gdn_recur_pipe.vhd`'s TK0_ED mask the state
              -- read on EVERY token, so the recurrent state is written and
              -- never read and subsystem B -- a RECURRENT architecture -- is
              -- computed as if every token were token 0.
              --
              -- `tok_pos` is the only sequence position this file has: reset
              -- clears it and the `tok_done`/`tok_ack` handshake advances it,
              -- so it is stable for the whole of a token and `tok_pos = 0` is
              -- exactly the first token of a sequence.  It is the same source
              -- subsystem C's `c_cpos` takes, so B and C cannot disagree about
              -- which token this is.
              --
              -- MEASURED cost at the `seq` capture: this line ALONE was
              -- 60 to 75 of 128 mantissas per `R_Y` seam wrong at tokens 1
              -- and 2; with the per-token `b_seq_rst` below it, 65 to 88.
              -- docs/debugging/2026-08-29_btop1-b-recurrence.md.
              if tok_pos = 0 then b_tk0 <= '1'; else b_tk0 <= '0'; end if;

              -- THE CONV TAP HISTORY IS THE OTHER HALF, and under B_SRC_REAL
              -- this file does not hold one.  `cvdata_p` writes ZERO into
              -- every tap but the newest (see the branch above), which was
              -- inert while `b_seq_rst` fired every token and `tvalid` masked
              -- those slots.  With the per-SEQUENCE reset below, `tvalid`
              -- opens tap KCONV-2 at token 1 and KCONV-3 at token 2, and a
              -- zero mantissa carrying a REAL captured exponent is then summed
              -- as if it were an activation.  Holding the history is a new
              -- (KCONV-1) x qkv_dim buffer -- 3 x 8,192 words at the 9B shape
              -- -- and B_SRC_REAL cannot be run today for an unrelated reason
              -- (:52-58: it makes R_ALPHA physically impossible), so this
              -- REFUSES rather than producing a plausible wrong number.
              --
              -- SIMULATION ONLY, like the `j_lay` guard above: a VHDL
              -- severity is not a check in synthesis.  B_SRC_REAL is a bench
              -- switch and has no meaning on the card.
              -- NARROWED 2026-09-05, from `B_SRC_REAL and tok_pos > 0`.  The
              -- history now EXISTS when the state tier is on: `gdn_state_store`
              -- holds the previous KC-1 columns and `cvdata_p` reads them off
              -- `st_cv_x` instead of writing zeros.  So the refusal applies to
              -- exactly the case that is still unfixed -- B_SRC_REAL WITHOUT
              -- the tier, where there is nowhere for the history to live.
              --
              -- THIS IS NOT A CLAIM THAT THE WIRED PATH IS CORRECT.  It is a
              -- claim that it is no longer STRUCTURALLY absent.  Correctness
              -- at tok_pos > 0 is an oracle question, not an assert question.
              assert not (B_SRC_REAL and not B_STATE_AXI and tok_pos > 0)
                report "llama_top: B_SRC_REAL is true at token "
                     & integer'image(tok_pos) & " with B_STATE_AXI false, so "
                     & "this file holds no conv tap HISTORY -- every tap but "
                     & "the newest is zero (cvdata_p).  From token 1 "
                     & "gdn_exp_capture's tvalid marks those slots VALID, so "
                     & "the conv would sum zeros at a real exponent.  Refusing "
                     & "rather than producing a plausible wrong number.  Turn "
                     & "B_STATE_AXI on: the store carries the history."
                severity failure;

              -- AND THE WIRED PATH IS VERIFIED, 2026-09-05, against an
              -- INDEPENDENT model and with the control that gives the result
              -- meaning.  `tools/ref9b/gdn_oracle.py --b-src-real`, which
              -- reaches the history by CAPTURE KEY (`R_QKV.*` at an earlier
              -- token) and derives tap `j` as the column of token
              -- `t-(KCONV-1-j)` from the DEFINITION of a causal convolution,
              -- never consulting the store or the rotation:
              --
              --   stored taps  9 of 9 R_Y seams match the model BIT FOR BIT
              --   zero-fill    3 of 9 -- and the 3 are exactly the TOKEN 0
              --                seams, where no history exists so both agree.
              --                All six token-1/2 seams differ, 124-128 of 128
              --                mantissas each.
              --
              -- So the oracle discriminates exactly where history exists and
              -- nowhere else, which is what makes 9 of 9 evidence rather than
              -- an insensitive check.  BLOCKS=4, NTOK=3, real weights.
              --
              -- NOT yet shown: 8/16/32 blocks, and a LAYER boundary as opposed
              -- to a token boundary.  The refusal above still stands for
              -- B_SRC_REAL without the tier.
              st      := S_ARM;

            -- `busy` does not rise on the same edge as `start`, so waiting
            -- for it to FALL without first seeing it RISE completes instantly.
            when S_ARM =>
              if j_busy = '1' then st := S_RUN; end if;

            when S_RUN =>
              -- COMPLETION IS `busy` FALLING.  `done` is a one-cycle pulse
              -- with no ack and this adapter never reads it.
              if j_busy = '0' then
                k    := 0;
                yexp <= resize(b_yexp, EXP_W);
                assert ycnt = VH*DM
                  report "llama_top: unit B produced " & integer'image(ycnt)
                       & " y elements, expected " & integer'image(VH*DM)
                       & ".  An un-stallable stream lost or gained beats."
                  severity error;
                if j_dst < NREGION then st := S_DRAIN; else st := S_DONE; end if;
              end if;

            when S_DRAIN =>
              uw_en(U_B)   <= '1';
              uw_reg(U_B)  <= j_dst;
              uw_addr(U_B) <= k;
              if k < VH*DM then uw_data(U_B) <= ybs(k); end if;
              if k = j_rows-1 then st := S_DONE; else k := k + 1; end if;

            when S_DONE =>
              dn <= '1';
              if u_ack(U_B) = '1' then
                dn  <= '0';
                rdy <= '1';
                st  := S_IDLE;
              end if;
          end case;

          -- The z handshake, one offer per value head, running alongside.
          if st = S_RUN or st = S_ARM or st = S_GO then
            if z_valid = '0' and h < VH then
              -- Was a DM-way parallel read `zb(h*DM + j)` for all j.  Word
              -- `h` holds exactly those DM elements in the same bit order.
              z_mant <= zbw(head_of(h, B_NB_ENG, VH));   -- the chain's order (R20)
              z_valid <= '1';
            elsif z_valid = '1' and z_ready = '1' then
              z_valid <= '0';
              h := h + 1;
            end if;
          else
            z_valid <= '0';
          end if;
        end if;
      end if;
    end process;
  end generate;

  -- ======================================================================
  -- UNIT B UNDER B_CLK_SPLIT (plan 2026-11-23-b-lanes-nwide Task 15, R37).  The split B is
  -- an ENTITY, rtl/gdn_bsplit.vhd, whose generics and ports are `gb_real`'s extracted seam
  -- (rtl/ooc_gdnadapt_top.vhd's) plus the two clocks; it is not a third arm of `gb_real`,
  -- which keeps its text for the unsplit B.  The flattened region-file ports are joined to
  -- this file's `nat_u`/`sig_u` arrays here, exactly as the extraction's prologue joins
  -- them.  AW, RW and MAXROWS_OVR keep their defaults (16, 8, 0), which cover every shape
  -- this file builds.
  -- ======================================================================
  gb_split : if not B_BEHAV and B_CLK_SPLIT generate
    signal sp_ur_reg, sp_uw_reg   : std_logic_vector(7 downto 0);
    signal sp_ur_addr, sp_uw_addr : std_logic_vector(15 downto 0);
    signal sp_uw_data             : std_logic_vector(MANT_W-1 downto 0);
  begin
    ur_reg(U_B)  <= to_integer(unsigned(sp_ur_reg));
    ur_addr(U_B) <= to_integer(unsigned(sp_ur_addr));
    uw_reg(U_B)  <= to_integer(unsigned(sp_uw_reg));
    uw_addr(U_B) <= to_integer(unsigned(sp_uw_addr));
    uw_data(U_B) <= signed(sp_uw_data);

    u_bsplit : entity work.gdn_bsplit
      generic map(
        SHAPE => SHAPE_BC, MANT_W => MANT_W, EXP_W => EXP_W, EPOCH_W => EPOCH_W,
        NVOP => NVOP, C_MAXPOS => C_MAXPOS, STRICT => STRICT, B_BEHAV => B_BEHAV,
        B_SRC_REAL => B_SRC_REAL, B_STATE_AXI => B_STATE_AXI, B_CONST_HBM => B_CONST_HBM,
        B_CONV_LANES => B_CONV_LANES, B_RECUR_LANES => B_RECUR_LANES,
        B_RECUR_SLOTS => B_RECUR_SLOTS, B_L2_LANES => B_L2_LANES,
        B_SILU_LANES => B_SILU_LANES, B_RMS_LANES => B_RMS_LANES,
        B_NWIDE => B_NWIDE, B_NB_ENG => B_NB_ENG,
        GRP_WIDE => B_GRP_WIDE, LANES => LANES, GA_W => GA_W, BG_MOVE => B_BG_MOVE)
      port map(
        clk => clk, rst => rst,
        job_issue => job_issue, job_unit => job_unit, job_dst => job_dst,
        job_n_rows => job_n_rows, job_epoch => job_epoch, job_ordinal => job_ordinal,
        u_ack_b => u_ack(U_B), u_ready_b => u_ready(U_B), u_done_b => u_done(U_B),
        u_err_b => u_err(U_B),
        u_done_epoch_b => u_done_epoch((U_B+1)*EPOCH_W-1 downto U_B*EPOCH_W),
        u_y_exp_b => u_y_exp((U_B+1)*EXP_W-1 downto U_B*EXP_W),
        el_rdata => el_rdata,
        ur_en_b => ur_en(U_B), ur_reg_b => sp_ur_reg, ur_addr_b => sp_ur_addr,
        uw_en_b => uw_en(U_B), uw_reg_b => sp_uw_reg, uw_addr_b => sp_uw_addr,
        uw_data_b => sp_uw_data,
        tok_done_i => tok_done_i, tok_ack => tok_ack,
        bst_done_i => bst_done_i, bst_err_i => bst_err_i,
        bst_state_base => bst_state_base, bst_const_base => bst_const_base,
        bst_arready => bst_arready, bst_rvalid => bst_rvalid,
        sst_arready => sst_arready, sst_rvalid => sst_rvalid,
        bst_rdata => bst_rdata, bst_rlast => bst_rlast, bst_rresp => bst_rresp,
        bst_awready => bst_awready, bst_wready => bst_wready,
        bst_bvalid => bst_bvalid, bst_bresp => bst_bresp,
        bst_busy_i => bst_busy_i,
        bst_arvalid_i => bst_arvalid_i, bst_araddr_i => bst_araddr_i,
        bst_arlen_i => bst_arlen_i, bst_arsize_i => bst_arsize_i,
        bst_arburst_i => bst_arburst_i, bst_rready_i => bst_rready_i,
        bst_awvalid_i => bst_awvalid_i, bst_awaddr_i => bst_awaddr_i,
        bst_awlen_i => bst_awlen_i, bst_awsize_i => bst_awsize_i,
        bst_awburst_i => bst_awburst_i, bst_wvalid_i => bst_wvalid_i,
        bst_wdata_i => bst_wdata_i, bst_wstrb_i => bst_wstrb_i,
        bst_wlast_i => bst_wlast_i, bst_bready_i => bst_bready_i,
        b_seq_rst => b_seq_rst, exp_rd_data => exp_rd_data,
        exp_rd_valid => exp_rd_valid,
        qkv_exp_0 => qkv_exp(0), qkv_exp_1 => qkv_exp(1), qkv_exp_2 => qkv_exp(2),
        tok_pos => tok_pos, b_exp_region => b_exp_region, b_exp_seg => b_exp_seg,
        f_lost_b => f_lost_b,
        bg_ren => bgr_en, bg_rega => bgr_rega, bg_regb => bgr_regb, bg_raddr => bgr_addr,
        bg_xdata => x_rdata, bg_edata => e_rdata,
        bg_we => bgw_we, bg_wreg => bgw_reg, bg_waddr => bgw_addr, bg_wbe => bgw_be,
        bg_wdata => bgw_data,
        b_aclk => b_aclk, b_bclk => b_bclk,
        bg_busy => b_bg_busy, st_ar_hold => bst_ar_hold, st_aw_hold => bst_aw_hold);
  end generate gb_split;

  -- ======================================================================
  -- UNIT C.  *** ATTENTION IS A STUB WHEN `C_REAL` IS FALSE, WHICH IS THE
  -- DEFAULT.  THE STUB COMPUTES NOTHING. ***
  --
  -- Subsystem C's steps 3..8 -- twiddle, rope, kv_quant, score, softmax,
  -- recip, gate, emit -- are verified and contiguous.  THE LANE ARRAY IS NOT.
  -- `rtl/attn_lane_skel.vhd` is a PRICING SKELETON: it exists to be
  -- synthesised for area and it produces a 32-bit `digest`, not an attention
  -- score.  There is therefore no path from Q, K and V to an attention
  -- output in this repository, and this adapter cannot make one.
  --
  -- WHAT IT WRITES, and it is chosen to be impossible to mistake for a
  -- result: y(i) = -32768 + i, ignoring Q, K and V entirely.  It is
  -- saturated-negative at element 0, it ramps, and it does not depend on any
  -- input.  A residual stream that has passed through an attention block
  -- therefore carries an obviously broken value, on purpose.
  --
  -- `err_unit_stub` goes high and STAYS high the first time this runs.  Any
  -- run whose `err_unit_stub` is set produced no inference.
  -- ======================================================================
  gc : if not C_REAL generate
    signal rdy  : std_logic := '1';
    signal dn   : std_logic := '0';
    signal ep   : unsigned(EPOCH_W-1 downto 0) := (others => '0');
    signal yexp : signed(EXP_W-1 downto 0) := (others => '0');
  begin
    u_ready(U_C) <= rdy;
    u_done(U_C)  <= dn;
    u_err(U_C)   <= '0';
    u_done_epoch((U_C+1)*EPOCH_W-1 downto U_C*EPOCH_W) <= std_logic_vector(ep);
    u_y_exp((U_C+1)*EXP_W-1 downto U_C*EXP_W) <= std_logic_vector(yexp);

    cp : process(clk) is
      type st_t is (S_IDLE, S_WR, S_DONE);
      variable st : st_t := S_IDLE;
      variable j_dst, j_rows : natural := 0;
      variable k : natural := 0;
      variable said : boolean := false;
    begin
      if rising_edge(clk) then
        uw_en(U_C) <= '0';
        if rst = '1' then
          st := S_IDLE; rdy <= '1'; dn <= '0';
        else
          if job_issue_oh(U_C) = '1' then
            j_dst  := to_integer(job_dst(6 downto 0));
            j_rows := to_integer(job_n_rows(15 downto 0));
            ep     <= job_epoch;
            rdy    <= '0';
            k      := 0;
            st     := S_WR;
            f_stub <= '1';
            -- THE STUB'S VALUES ARE GARBAGE; ITS SCALE IS NOT.  A stub that
            -- also fabricates an exponent puts its output on a scale nothing
            -- else in the token shares, and the next residual then shifts one
            -- of its two operands out entirely -- which is a SECOND, invisible
            -- failure layered on top of the intended, visible one.  Measured:
            -- with a fabricated exponent of 0 the attention block produced a
            -- residual whose operands were 25 binary places apart.  So the
            -- stub reports its SOURCE region's exponent, and the damage stays
            -- confined to the numbers.
            c_exp_region <= job_src;
            c_exp_seg    <= "00";
            if not said and SHOUT then
              report "llama_top: *** UNIT C IS A STUB.  ATTENTION WAS NOT "
                   & "COMPUTED.  The residual stream from this block onward "
                   & "is meaningless. ***" severity warning;
              said := true;
            end if;
          end if;

          case st is
            when S_IDLE => null;
            when S_WR =>
              uw_en(U_C)   <= '1';
              uw_reg(U_C)  <= j_dst;
              uw_addr(U_C) <= k;
              uw_data(U_C) <= to_signed(-32768 + (k mod 4096), MANT_W);
              if k = j_rows-1 then st := S_DONE; else k := k + 1; end if;
            when S_DONE =>
              dn   <= '1';
              yexp <= exp_rd_data;
              if u_ack(U_C) = '1' then
                dn  <= '0'; rdy <= '1'; st := S_IDLE;
              end if;
          end case;
        end if;
      end if;
    end process;
  end generate;


  -- ======================================================================
  -- UNIT C, REAL.  `rtl/attn_block.vhd`, C_REAL only.
  --
  -- WHAT THIS IS AND IS NOT.  Read the C_REAL generic before reading this.
  -- The block sequences ten real units and computes SOMETHING from Q, K and V
  -- rather than a ramp; NOTHING IN THIS REPOSITORY ESTABLISHES THAT WHAT IT
  -- COMPUTES IS ATTENTION.  `ref/attn_gated_fx.c`, the block-level reference
  -- C spec 3.11 names, does not exist, so `sim/tb_attn_block.vhd` checks seven
  -- SEAM properties and no value.  This adapter therefore does not set
  -- `err_unit_stub` -- the stub is gone -- and that is a statement about the
  -- stub, not about the arithmetic.
  --
  -- THREE THINGS THE ADAPTER OWNS, and each is a contract that was read out of
  -- `rtl/attn_block.vhd` before a line of this was written:
  --
  -- (1) THE ACTIVATION PORTS ARE PREFETCHED, NOT ARBITRATED.  `attn_block` is
  --     the master of three independent one-cycle read ports (qg, kin, vin)
  --     and can drive any of them in any cycle; the region file has ONE
  --     element port per CLIENT.  So all three regions are copied into local
  --     buffers BEFORE `start`, with the same two-edge discipline every other
  --     adapter here uses (address registered in this process, data registered
  --     in the memory, consume at k-2, run the loop to n+1 to drain), and the
  --     ports are then served out of the buffers with the exact contract
  --     `attn_kv_quant.vhd:103-104` states: data holds mem[addr] on the cycle
  --     after an edge at which the enable was high, and is HELD across any
  --     edge at which it was low.  A memory that updated unconditionally would
  --     let the block read at the wrong instant and pass.
  --
  -- (2) THE THREE SOURCE EXPONENTS ARE CLAIMED ONE AT A TIME.  C spec 2.1.2:
  --     the exponent chains are data-dependent and not derivable from any
  --     port.  `seq_region_lock` has ONE combinational exponent read port and
  --     this file arbitrates it on `act_unit`, so the prefetch claims R_QG,
  --     then R_KIN, then R_VIN, and captures each at the end of its own phase.
  --     Reading all three from one claim is defect 2's family.
  --
  -- (3) THE KV CACHE IS EITHER A MEMORY OR `attn_kv_axi`, AND WHICH ONE IS
  --     `C_KV_AXI`.  CORRECTED 2026-08-29; this paragraph used to say
  --     "`attn_kv_axi` does not exist" and "`llama_top` runs ONE token with
  --     `tk0` hardwired, so `cur_pos` is 0 and `ctx_len` is 1", and both are
  --     now false in one configuration.
  --
  --     With `C_KV_AXI` FALSE the cache is the behavioural memory below -- a
  --     write port and two read ports, the same boundary `gdn_block` draws
  --     around the recurrent state -- and it can never refuse, so
  --     `attn_block`'s four seam handshakes are tied high.  That is correct
  --     for THIS memory and silently wrong for any cache with latency:
  --     TRACK C-SEAM added ONE cycle of read latency to the equivalent model
  --     and got 64 of 64 output mantissas wrong with `err` clear.
  --
  --     With it TRUE the cache is `rtl/attn_kv_axi.vhd` over three AXI
  --     masters, the four handshakes are connected, and the read path runs
  --     from the second token of a sequence onward.
  --
  --     EITHER WAY, the position comes from `tok_pos` and not from a
  --     hardwired 0, so a run of N tokens between resets attends over the
  --     records the earlier tokens wrote.  At `cur_pos = 0` the block still
  --     takes its bypass path and never reads -- that is `tb_attn_block`'s
  --     JOB_POS = 0 case and it is why a one-token run proves nothing about
  --     the cache.
  --
  -- The QK-norm gains are fixed-scale stand-ins UNLESS `C_QKN_IMAGE` names
  -- the model's per-layer gains (2026-09-18).  They are LEARNED WEIGHTS:
  -- their scale does not move with the token, there is no region, descriptor
  -- field or packing for them, and sourcing one from an activation region is
  -- the mistake PART 3 measured.  The image is an elaboration-time table
  -- indexed by the C job's layer ordinal, like NORM_W_IMAGE for the D-vec
  -- norm.
  -- ======================================================================
  gcr : if C_REAL generate
    function nlay(s : shape_t) return positive is
      variable n : natural := n_attn_blocks(s);
    begin
      if n = 0 then return 1; else return n; end if;
    end function;

    constant C_HD   : positive := SHAPE.attn_head_dim;
    constant C_NQH  : positive := SHAPE.attn_q_heads;
    constant C_NKVH : positive := SHAPE.attn_kv_heads;
    constant C_NBLK : positive := C_HD / C_KV_BLOCK;
    constant C_LAY  : positive := nlay(SHAPE_BC);   -- TP_EMU: doubled ordinals
    constant QGN    : positive := att_qg(SHAPE);   -- 2*HEAD_DIM*N_QH
    constant KVN    : positive := att_kv(SHAPE);   -- HEAD_DIM*N_KVH
    constant YN     : positive := att_q(SHAPE);    -- HEAD_DIM*N_QH
    -- POSITION WIDTH.  `clog2(C_MAXPOS + 1)` and NOT `clog2(C_MAXPOS)`.
    -- POS_W has to carry two different quantities: a POSITION, which runs
    -- 0 .. C_MAXPOS-1, and `ctx_len`, which is a COUNT and runs 1 .. C_MAXPOS.
    -- `attn_kv_axi` range-checks the count with `to_integer(ctx_len) > MAXCTX`
    -- (rtl/attn_kv_axi.vhd:542), so the count must be representable.  At a
    -- power-of-two cache depth the old width could not hold it: MAXPOS 256
    -- gave POSW 8, `to_unsigned(256, 8)` is 0, and the guard below -- which
    -- demanded BOTH `C_CTXLEN <= C_MAXPOS` and `C_CTXLEN < 2**POSW` -- became
    -- self-contradictory at exactly `C_CTXLEN = C_MAXPOS`.  MEASURED: 256
    -- failed and 255 passed, i.e. the last cache position could never be
    -- used and the assert blamed the caller for it.  One extra bit fixes the
    -- count and costs nothing the position cares about.
    constant POSW   : positive := clog2(C_MAXPOS + 1);

    -- THE QK-NORM GAINS.  Deterministic in the element index and centred on
    -- 1.0 at C_QKN_EXP, which is what an RMSNorm gain is initialised to.
    -- Distinct per port so a q/k swap in the wiring is a wrong number.
    function qkn_const(seed : integer) return std_logic_vector is
      variable r : std_logic_vector(C_HD*MANT_W-1 downto 0);
      variable v : integer;
    begin
      for i in 0 to C_HD-1 loop
        v := 2**C_QKN_EXP + ((i * seed) mod 512) - 256;
        r((i+1)*MANT_W-1 downto i*MANT_W)
          := std_logic_vector(to_signed(v, MANT_W));
      end loop;
      return r;
    end function;
    constant QN_CONST : std_logic_vector(C_HD*MANT_W-1 downto 0) := qkn_const(37);
    constant KN_CONST : std_logic_vector(C_HD*MANT_W-1 downto 0) := qkn_const(53);

    -- THE QK-NORM GAIN IMAGE, `C_QKN_IMAGE`.  See the generic.  The shape of
    -- this loader is `nw_count`/`nw_load`'s: the outer loop runs once per
    -- VECTOR and the inner once per ELEMENT, so no single loop statement
    -- comes near Vivado's 65,536-iteration elaboration limit (at 9B the
    -- outer runs 16 times and the inner 256).
    impure function qkn_count return natural is
      file     fh : text;
      variable ok    : file_open_status;
      variable l     : line;
      variable n     : natural := 0;      -- COMPLETE C_HD-line vectors read
      variable part  : natural := 0;      -- lines read in a final SHORT one
      variable short : boolean := false;
    begin
      if C_QKN_IMAGE = "" then return 1; end if;
      file_open(ok, fh, C_QKN_IMAGE, read_mode);
      assert ok = open_ok
        report "llama_top: cannot open the QK-norm gain image "
             & C_QKN_IMAGE severity failure;
      while not endfile(fh) loop
        part := 0;
        for i in 0 to C_HD-1 loop
          if endfile(fh) then
            short := true;
            exit;
          end if;
          readline(fh, l);
          part := part + 1;
        end loop;
        if short then exit; end if;
        n := n + 1;
      end loop;
      file_close(fh);
      assert not short
        report "llama_top: the QK-norm gain image " & C_QKN_IMAGE & " holds "
             & integer'image(n) & " complete vectors of "
             & integer'image(C_HD) & " elements plus "
             & integer'image(part) & " leftover lines.  It must be a whole "
             & "number of vectors."
        severity failure;
      assert n > 0
        report "llama_top: the QK-norm gain image " & C_QKN_IMAGE
             & " is empty.  It must hold q and k vectors of "
             & integer'image(C_HD) & " elements for every attention layer."
        severity failure;
      return n;
    end function;
    constant QKN_NV : positive := qkn_count;

    -- PINNED TO THE SCHEDULE, TWO-SIDED, AT ELABORATION.  One q and one k
    -- vector per attention layer, so 2 * n_attn_blocks(SHAPE) vectors --
    -- NOT 2 * C_LAY, which is clamped to 1 at a shape with no attention
    -- layers and would accept a two-vector image that nothing reads.
    -- Out-of-range naturals, not asserts, so the refusal is visible in
    -- synthesis; the NAME is the diagnostic.  Only when an image is given:
    -- the empty default keeps `QKN_NV = 1` and the ramp.
    function qkn_expected return natural is
    begin
      if C_QKN_IMAGE = "" then return QKN_NV; end if;
      return 2 * n_attn_blocks(SHAPE);
    end function;
    constant bad_qkn_image_longer_than_schedule  : natural
           := qkn_expected - QKN_NV;
    constant bad_qkn_image_shorter_than_schedule : natural
           := QKN_NV - qkn_expected;

    type qkn_t is array (0 to QKN_NV-1)
      of std_logic_vector(C_HD*MANT_W-1 downto 0);

    impure function qkn_load return qkn_t is
      file     fh : text;
      variable ok : file_open_status;
      variable l  : line;
      variable v  : std_logic_vector(MANT_W-1 downto 0);
      variable r  : qkn_t := (others => QN_CONST);
    begin
      if C_QKN_IMAGE = "" then return r; end if;
      file_open(ok, fh, C_QKN_IMAGE, read_mode);
      assert ok = open_ok
        report "llama_top: cannot open the QK-norm gain image "
             & C_QKN_IMAGE severity failure;
      for k in 0 to QKN_NV-1 loop
        for i in 0 to C_HD-1 loop
          readline(fh, l);
          hread(l, v);
          r(k)((i+1)*MANT_W-1 downto i*MANT_W) := v;
        end loop;
      end loop;
      file_close(fh);
      return r;
    end function;
    constant QKN_TBL : qkn_t := qkn_load;

    -- What `attn_block` sees.  Signals rather than the constants directly
    -- because the image arm is a mux on `c_layer`; the ramp arm assigns the
    -- constants, which synthesis folds back to exactly what the port map
    -- used to carry.  See `gqkn_ramp`/`gqkn_img` below.
    signal qn_sel : std_logic_vector(C_HD*MANT_W-1 downto 0) := QN_CONST;
    signal kn_sel : std_logic_vector(C_HD*MANT_W-1 downto 0) := KN_CONST;

    signal rdy  : std_logic := '1';
    signal dn   : std_logic := '0';
    signal uerr : std_logic := '0';
    signal ep   : unsigned(EPOCH_W-1 downto 0) := (others => '0');
    signal yexp : signed(EXP_W-1 downto 0) := (others => '0');

    -- control
    signal c_start  : std_logic := '0';
    signal c_layer  : integer range 0 to C_LAY-1 := 0;
    signal c_cpos   : unsigned(POSW-1 downto 0) := (others => '0');
    signal c_ctx    : unsigned(POSW-1 downto 0) := to_unsigned(C_CTXLEN, POSW);
    signal c_busy, c_cfgtk, c_wntk : std_logic;
    signal c_seqrst : std_logic := '1';
    signal c_srtk   : std_logic;
    signal c_done   : std_logic;
    signal c_dack   : std_logic := '0';
    signal c_err, c_ropes, c_kvs, c_ys, c_zs, c_eplost : std_logic;
    signal c_rsmax  : unsigned(15 downto 0);

    -- the prefetched activation planes
    signal qg_buf  : buf_t(0 to QGN-1) := (others => (others => '0'));
    signal kin_buf : buf_t(0 to KVN-1) := (others => (others => '0'));
    signal vin_buf : buf_t(0 to KVN-1) := (others => (others => '0'));
    signal qg_e, kin_e, vin_e : signed(EXP_W-1 downto 0) := (others => '0');

    -- the block's memory ports
    signal qg_raddr  : unsigned(clog2(QGN)-1 downto 0);
    signal qg_re     : std_logic;
    signal qg_rdata  : signed(MANT_W-1 downto 0) := (others => '0');
    signal kin_raddr : unsigned(clog2(KVN)-1 downto 0);
    signal kin_re    : std_logic;
    signal kin_rdata : signed(MANT_W-1 downto 0) := (others => '0');
    signal vin_raddr : unsigned(clog2(KVN)-1 downto 0);
    signal vin_re    : std_logic;
    signal vin_rdata : signed(MANT_W-1 downto 0) := (others => '0');

    -- the KV cache
    signal kv_layer : unsigned(clog2(C_LAY)-1 downto 0);
    signal kw_sel   : std_logic;
    signal kw_head  : unsigned(clog2(C_NKVH)-1 downto 0);
    signal kw_pos   : unsigned(POSW-1 downto 0);
    signal kw_hen   : std_logic;
    signal kw_hdr   : std_logic_vector(C_NBLK*8-1 downto 0);
    signal kw_en    : std_logic;
    signal kw_blk   : unsigned(clog2(C_NBLK)-1 downto 0);
    signal kw_mant  : std_logic_vector(C_KV_BLOCK*C_CM_W-1 downto 0);
    signal kr_en, vr_en : std_logic;
    signal kr_head, vr_head : unsigned(clog2(C_NKVH)-1 downto 0);
    signal kr_pos, vr_pos   : unsigned(POSW-1 downto 0);
    signal kr_blk, vr_blk   : unsigned(clog2(C_NBLK)-1 downto 0);
    signal kr_hdr, vr_hdr   : std_logic_vector(C_NBLK*8-1 downto 0)
                            := (others => '0');
    signal kr_mant, vr_mant : std_logic_vector(C_KV_BLOCK*C_CM_W-1 downto 0)
                            := (others => '0');

    -- THE FOUR HANDSHAKES `attn_block` GAINED AT THE SEAM.  Every one of them
    -- defaults to '1' on the block's port, which is a memory that can never
    -- refuse -- correct for the behavioural cache below, and a SILENT WRONG
    -- ANSWER for any cache with latency.  They are signals here rather than
    -- open, so both cache branches have to say what they are.
    signal kw_rdy_s  : std_logic;
    signal kr_rdy_s  : std_logic;
    signal vr_rdy_s  : std_logic;
    signal wr_idle_s : std_logic;
    signal kv_busy_s, kv_cfgt_s : std_logic;

    -- NO EXPRESSIONS IN THE PORT MAP, same rule as qg_e8 below.
    --
    -- THE DOMAIN CHANGES BACK TO BYTES AT THE PORT DEFAULTS, AND ONLY THERE.
    -- `attn_kv_axi`'s `k_base`/`v_base` are BYTE addresses:
    -- rtl/attn_kv_axi.vhd:403-408 computes `rec_addr = unsigned(base) +
    -- idx*REC_B` with REC_B in bytes.  The generics are chunks, and the
    -- shift back to bytes is written out ONCE, as the default of the
    -- `kv_k_base`/`kv_v_base` input ports in the entity above; the port map
    -- below hands those ports straight through.  Until 2026-09-20 the shift
    -- lived here as two constants KBASE_C/VBASE_C and the port map used them
    -- directly, which is what made the base a property of the bitstream
    -- (docs/debugging/2026-09-20_the-kv-cache-base-is-compiled-into-the-
    -- bitstream.md).  tools/check_kv_map.py reads the shift amount out of
    -- the port defaults and refuses anything but log2(granule).
    constant REC_B_C : natural := 16 + C_HD*C_CM_W/8;

    -- The behavioural cache's storage.  The TYPES stay here because the
    -- `gkvmem` generate is the only user and a type is free; the two ARRAYS
    -- moved INTO that generate.  They used to be declared at this level, so
    -- they were elaborated even with C_KV_AXI true, i.e. with the real AXI
    -- cache in their place and nothing reading them.  MEASURED at the real
    -- attention geometry, C_KV_AXI on throughout: 29.8 MB of GHDL signal
    -- storage per cache position, 8.9 GB at C_MAXPOS 256, all of it dead.
    type hdr_arr is array (natural range <>) of
         std_logic_vector(C_NBLK*8-1 downto 0);
    type man_arr is array (natural range <>) of
         std_logic_vector(C_KV_BLOCK*C_CM_W-1 downto 0);

    -- the y stream
    signal y_valid, y_last, y_hdrv : std_logic;
    signal y_mant : signed(MANT_W-1 downto 0);
    signal y_index : unsigned(clog2(C_NQH*C_HD)-1 downto 0);
    signal c_yexp : signed(7 downto 0);

    -- NO EXPRESSIONS IN THE PORT MAP.  GHDL 1.0 mcode raised
    -- `TYPES.INTERNAL_ERROR : trans.adb:553` on `resize(qg_e, 8)` written as
    -- an actual, which is an internal error and not a diagnostic, so it reads
    -- as a broken design.  Every actual below is a plain signal or constant.
    signal qg_e8, kin_e8, vin_e8 : signed(7 downto 0) := (others => '0');
    constant QKN_E8 : signed(7 downto 0) := to_signed(C_QKN_EXP, 8);
    constant Y_RDY  : std_logic := '1';

    -- C_GRP_WIDE (plan 2026-12-02-jc-n1-levers Task 7): group counts, and the y buffer as a
    -- word-wide memory (element write by y_index, a LANES-element word read by the drain).
    constant C_GQ  : positive := (QGN + LANES - 1) / LANES;
    constant C_GK  : positive := (KVN + LANES - 1) / LANES;
    constant C_GY  : positive := (YN + LANES - 1) / LANES;
    signal cyb_we  : std_logic;
    signal cyb_wa  : std_logic_vector(clog2(YN)-1 downto 0);
    signal cyb_wd  : std_logic_vector(15 downto 0);
    signal cyb_ra  : natural range 0 to C_GY-1 := 0;
    signal cyb_rav : std_logic_vector(clog2(C_GY)-1 downto 0);
    signal cyb_rd  : std_logic_vector(LANES*16-1 downto 0) := (others => '0');
    -- C_GRP_WIDE's planes (Vivado row 2, 2026-12-02): an element array written LANES
    -- elements a cycle is a pattern Vivado cannot map (Synth 8-3391 on gcr.qg_buf_reg), so
    -- under the lever each plane is a memory of LANES-element words, written a word a cycle
    -- in its own process and read a word at a time with the element picked by a lane index
    -- registered beside the word.  Read latency and the hold on re = '0' are the narrow
    -- arm's: both registers update only when re = '1'.
    type cwd_t is array (natural range <>) of std_logic_vector(LANES*MANT_W-1 downto 0);
    signal qgw_mem : cwd_t(0 to C_GQ-1);
    signal kiw_mem : cwd_t(0 to C_GK-1);
    signal viw_mem : cwd_t(0 to C_GK-1);
    attribute ram_style : string;
    attribute ram_style of qgw_mem : signal is "block";
    attribute ram_style of kiw_mem : signal is "block";
    attribute ram_style of viw_mem : signal is "block";
    signal qgw_we, kvw_we : std_logic := '0';
    signal qgw_wa : natural range 0 to C_GQ-1 := 0;
    signal kvw_wa : natural range 0 to C_GK-1 := 0;
    signal qgw_wd, kiw_wd, viw_wd : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    signal qgw_rw, kiw_rw, viw_rw : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    signal qgw_ln, kiw_ln, viw_ln : natural range 0 to LANES-1 := 0;
  begin
    u_ready(U_C) <= rdy;
    u_done(U_C)  <= dn;
    u_err(U_C)   <= uerr;
    u_done_epoch((U_C+1)*EPOCH_W-1 downto U_C*EPOCH_W) <= std_logic_vector(ep);
    u_y_exp((U_C+1)*EXP_W-1 downto U_C*EXP_W) <= std_logic_vector(yexp);

    -- ---- elaboration-time shape checks.  attn_block asserts these itself;
    -- they are repeated here so the message names the caller that has to
    -- change rather than the unit that refused.
    assert 2**clog2(C_HD) = C_HD and clog2(C_HD) mod 2 = 0
      report "llama_top: C_REAL needs an EVEN power-of-two attn_head_dim, "
           & "because attn_block folds kq_scale = 1/sqrt(HEAD_DIM) into an "
           & "exponent.  mk_shape_scaled's default is 32 = 2**5; build the "
           & "shape with attn_head_dim => 16."
      severity failure;
    assert C_HD mod C_KV_BLOCK = 0 and C_NBLK >= 2
      report "llama_top: C_KV_BLOCK must divide attn_head_dim and leave at "
           & "least two blocks." severity failure;
    assert C_NQH mod C_NKVH = 0 and C_NQH / C_NKVH >= 2
      report "llama_top: attn_q_heads / attn_kv_heads is the GQA group and "
           & "attn_mac_array needs it to be at least 2." severity failure;
    -- NOTHING ELSE ASSERTS THIS.  `attn_emit.vhd:400` writes `grp <= 1` at
    -- S_IDLE with `grp` ranged `0 to NGRP-1`, so ONE KV head is a run-time
    -- bound check failure deep inside the first attention block rather than
    -- an elaboration refusal.  Caught here, where the caller can act on it.
    assert C_NKVH >= 2
      report "llama_top: attn_kv_heads must be at least 2.  attn_emit is "
           & "elaborated at NGRP = attn_kv_heads and assigns grp <= 1 with "
           & "grp ranged 0 to NGRP-1, so one KV head aborts mid-job with a "
           & "bound check failure at attn_emit.vhd:400." severity failure;
    assert C_N_ROT mod 2 = 0 and C_N_ROT <= C_HD
      report "llama_top: C_N_ROT must be even and at most attn_head_dim."
      severity failure;

    cbanner : process is
    begin
      if SHOUT then
        if C_KV_AXI then
          report "llama_top: unit C is the REAL attn_block against the REAL "
               & "attn_kv_axi, over three AXI masters.  The cache read path "
               & "runs from the second token of a sequence onward.  NOTHING "
               & "here establishes that what the block computes is "
               & "attention: that claim belongs to ref/attn_block_seq_vec.c "
               & "and sim/tb_attn_kv_seam.vhd, at the BLOCK level."
            severity note;
        else
          report "llama_top: unit C is the REAL attn_block.  It sequences "
               & "ten real units; NOTHING establishes that it computes "
               & "attention, because C has no block-level reference.  "
               & "attn_kv_axi is NOT instantiated (C_KV_AXI is false) -- the "
               & "KV cache is a behavioural memory port that can never "
               & "refuse, and attn_block's four handshake inputs are "
               & "therefore held high.  That is correct for THIS memory and "
               & "silently wrong for any cache with latency."
            severity note;
        end if;
      end if;
      wait;
    end process;

    -- ---- the per-SEQUENCE v_ref reset.  A LEVEL held until taken. -------
    srp : process(clk) is
    begin
      if rising_edge(clk) then
        if rst = '1' or seq_rst = '1' then c_seqrst <= '1';
        elsif c_srtk = '1' then           c_seqrst <= '0'; end if;
      end if;
    end process;

    -- ---- A's activation memory, served from the prefetched planes.
    -- The HOLD is the contract, not an optimisation: updating
    -- unconditionally lets a unit read at the wrong instant and pass.
    gamn : if not C_GRP_WIDE generate
      amem : process(clk) is
      begin
        if rising_edge(clk) then
          if qg_re  = '1' then qg_rdata  <= qg_buf(to_integer(qg_raddr));   end if;
          if kin_re = '1' then kin_rdata <= kin_buf(to_integer(kin_raddr)); end if;
          if vin_re = '1' then vin_rdata <= vin_buf(to_integer(vin_raddr)); end if;
        end if;
      end process;
    end generate;
    -- C_GRP_WIDE: the same port contract from the word memories (one process per memory,
    -- UG901's simple dual-port single-clock shape)
    gamw : if C_GRP_WIDE generate
      qgwm : process(clk) is
      begin
        if rising_edge(clk) then
          if qgw_we = '1' then qgw_mem(qgw_wa) <= qgw_wd; end if;
          if qg_re = '1' then
            qgw_rw <= qgw_mem(to_integer(qg_raddr) / LANES);
            qgw_ln <= to_integer(qg_raddr) mod LANES;
          end if;
        end if;
      end process;
      kiwm : process(clk) is
      begin
        if rising_edge(clk) then
          if kvw_we = '1' then kiw_mem(kvw_wa) <= kiw_wd; end if;
          if kin_re = '1' then
            kiw_rw <= kiw_mem(to_integer(kin_raddr) / LANES);
            kiw_ln <= to_integer(kin_raddr) mod LANES;
          end if;
        end if;
      end process;
      viwm : process(clk) is
      begin
        if rising_edge(clk) then
          if kvw_we = '1' then viw_mem(kvw_wa) <= viw_wd; end if;
          if vin_re = '1' then
            viw_rw <= viw_mem(to_integer(vin_raddr) / LANES);
            viw_ln <= to_integer(vin_raddr) mod LANES;
          end if;
        end if;
      end process;
      qg_rdata  <= signed(qgw_rw((qgw_ln+1)*MANT_W-1 downto qgw_ln*MANT_W));
      kin_rdata <= signed(kiw_rw((kiw_ln+1)*MANT_W-1 downto kiw_ln*MANT_W));
      vin_rdata <= signed(viw_rw((viw_ln+1)*MANT_W-1 downto viw_ln*MANT_W));
    end generate;

    -- ======================================================================
    -- THE KV CACHE, TWO WAYS.
    --
    -- `gkvmem` is the one-cycle behavioural memory this file has always had:
    -- exactly the shape `sim/tb_attn_block.vhd` models, and the shape
    -- `attn_block` was written against.  It can never refuse, so all four
    -- handshakes are tied high, and THAT IS ONLY CORRECT FOR THIS MEMORY.
    --
    -- `gkvaxi` is `rtl/attn_kv_axi.vhd`, the real cache in HBM.  It refuses,
    -- it has O(100) cycles of read latency, and it does not make a write
    -- visible until BRESP.  The four handshakes are what make that legal.
    -- ======================================================================
    gkvmem : if not C_KV_AXI generate
      -- DECLARED HERE AND NOT ONE LEVEL UP.  These are the behavioural
      -- cache's storage and nothing outside this generate touches them; at
      -- the outer level they cost 29.8 MB of elaboration per cache position
      -- even when `gkvaxi` had replaced them.
      signal kvhdr : hdr_arr(0 to C_LAY*2*C_NKVH*C_MAXPOS-1)
                   := (others => (others => '0'));
      signal kvmem : man_arr(0 to C_LAY*2*C_NKVH*C_MAXPOS*C_NBLK-1)
                   := (others => (others => '0'));
    begin
      kw_rdy_s  <= '1';
      kr_rdy_s  <= '1';
      vr_rdy_s  <= '1';
      wr_idle_s <= '1';
      kv_busy_s <= '0';
      kv_cfgt_s <= '0';
    kvp : process(clk) is
      variable a : integer;
    begin
      if rising_edge(clk) then
        if kw_hen = '1' or kw_en = '1' then
          assert to_integer(kw_pos) < C_MAXPOS
            report "llama_top: the KV cache model is " & integer'image(C_MAXPOS)
                 & " positions deep and position " & integer'image(to_integer(kw_pos))
                 & " was written." severity failure;
        end if;
        if kw_hen = '1' then
          a := ((to_integer(kv_layer)*2
                 + to_integer(unsigned'("" & kw_sel)))*C_NKVH
                + to_integer(kw_head))*C_MAXPOS + to_integer(kw_pos);
          kvhdr(a) <= kw_hdr;
        end if;
        if kw_en = '1' then
          a := (((to_integer(kv_layer)*2
                  + to_integer(unsigned'("" & kw_sel)))*C_NKVH
                 + to_integer(kw_head))*C_MAXPOS + to_integer(kw_pos))*C_NBLK
               + to_integer(kw_blk);
          kvmem(a) <= kw_mant;
        end if;
        if kr_en = '1' then
          a := ((to_integer(kv_layer)*2 + 0)*C_NKVH + to_integer(kr_head))
               *C_MAXPOS + to_integer(kr_pos);
          kr_hdr  <= kvhdr(a);
          kr_mant <= kvmem(a*C_NBLK + to_integer(kr_blk));
        end if;
        if vr_en = '1' then
          a := ((to_integer(kv_layer)*2 + 1)*C_NKVH + to_integer(vr_head))
               *C_MAXPOS + to_integer(vr_pos);
          vr_hdr  <= kvhdr(a);
          vr_mant <= kvmem(a*C_NBLK + to_integer(vr_blk));
        end if;
      end if;
    end process;
    end generate;

    -- ---- the real cache ---------------------------------------------------
    gkvaxi : if C_KV_AXI generate
      -- ---- CHECKS THAT RUN DURING DECLARATION ELABORATION ----------------
      -- Everything below the `begin` is a concurrent assert, and a concurrent
      -- assert runs only after the WHOLE design has elaborated.  That is too
      -- late for two of these: at HEAD_DIM 256 with a too-small C_KV_BLOCK,
      -- `attn_kv_axi`'s P_WR overflows while its statement part is being
      -- elaborated and GHDL prints `overflow detected` with no file and no
      -- line, so the named asserts never get to speak.  A `natural` constant
      -- that goes negative is evaluated HERE, before `u_kv` is elaborated at
      -- all, and it also survives Vivado, which ignores a failing
      -- severity-failure assert in synthesis.  The asserts are kept: where
      -- they are reachable their message is better than a range error.
      --
      -- The legal case is >= 0 in every one; the name is the diagnostic.

      -- The block exponents must fit the 16-byte header chunk of the record.
      -- This is `attn_kv_axi`'s own :455 assert, mirrored here so the CALLER
      -- is named.  C_NBLK = attn_head_dim / C_KV_BLOCK, and EXP_W is 8.
      constant CHK_KV_NBLK : natural := 16 - C_NBLK*8/8;
      -- One KV block must be a whole number of 16-byte record granules.
      constant CHK_KV_GRAN : natural := 0 - ((C_KV_BLOCK*C_CM_W/8) mod 16);
      -- `ctx_len` is a COUNT, 1 .. C_MAXPOS.  POSW is now wide enough to
      -- hold C_MAXPOS itself (see its declaration), so this is the whole
      -- constraint and the old second clause is gone rather than restated.
      constant CHK_KV_CTX  : natural := C_MAXPOS - C_CTXLEN;
      -- THE K AND V REGIONS MUST FIT THE ADDRESS SPACE, not merely miss each
      -- other.  Nothing checked this before: MEASURED, two 34,816-byte
      -- regions based at 0 and 34,816 in a 16-bit space need 69,632 bytes,
      -- elaborated clean, and the top 4,096 bytes of V wrapped onto the
      -- first records of K.  Written with clog2 rather than 2**C_KV_ADDR_W
      -- so a 32-bit address width does not overflow the check itself.
      --
      -- IN CHUNKS, NOT BYTES, AND THAT IS WHAT MAKES THE CHECK EVALUATE AT
      -- THE REAL MAP.  `clog2` in rtl/util_pkg.vhd is a `while v < n loop
      -- v := v*2` doubling loop over `natural`, so it OVERFLOWS for any
      -- argument above 2**30.  In the byte domain the real pair ends at
      -- 6,803,283,968, which both overflows `natural` in the sum itself and
      -- is far past that loop's ceiling; MEASURED, `overflow detected ...
      -- from work.llama_top(rtl).DECL_ELAB` and the elaboration dies.  In
      -- chunks the same quantity is 425,205,248, under 2**30, and clog2
      -- returns 29.
      --
      -- The two forms are EXACTLY equivalent, not merely similar: every term
      -- is a whole number of 16-byte chunks, and clog2(16*y) = clog2(y) + 4
      -- for y >= 1, so `clog2(bytes) <= C_KV_ADDR_W` and
      -- `clog2(chunks) <= C_KV_ADDR_W - 4` accept and refuse the same
      -- layouts.  Nothing was loosened to make the real map fit.
      --
      -- REC_B must itself be a whole number of chunks or the conversion is
      -- lossy.  `attn_kv_axi.vhd:483` asserts `MANT_B mod CH_B = 0`; it is
      -- mirrored here as a natural constant because a concurrent assert runs
      -- after the whole design has elaborated, which is too late.
      --
      -- IT IS UNREACHABLE TODAY AND IT IS KEPT ANYWAY, WHICH IS A CLAIM
      -- ABOUT THE FUTURE AND NOT EVIDENCE ABOUT NOW.  `C_HD` is
      -- `SHAPE.attn_head_dim` and SHAPE is a RECORD generic that GHDL cannot
      -- override, so C_HD is 256 in every configuration this file can be
      -- elaborated at; `C_HD*C_CM_W/8` is then `32*C_CM_W`, always a multiple
      -- of 16, and no value of any overridable generic makes this constant
      -- negative.  It has therefore never been shown to refuse anything.  It
      -- would bite at a head dim below 32, which is the shape a future
      -- retarget could bring, and it costs one elaboration-time subtraction.
      constant CHK_KV_REC  : natural := 0 - ((C_HD*C_CM_W/8) mod 16);
      constant REC_CH_C    : natural := REC_B_C / 16;
      constant KVREG_CH    : natural := C_LAY*C_NKVH*C_MAXPOS*REC_CH_C;
      constant CHK_KV_FIT  : natural :=
        (C_KV_ADDR_W - 4)
        - clog2(maximum(C_K_BASE_CH, C_V_BASE_CH) + KVREG_CH);
    begin
      -- ELABORATION CHECKS.  The three-way geometry constraint is stated in
      -- the C_KV_AXI generic's header; these name the caller rather than
      -- letting `attn_kv_axi`'s own asserts read as a bug in that file.
      assert C_CM_W = 8
        report "llama_top: C_KV_AXI needs C_CM_W = 8.  attn_kv_axi's record "
             & "is an int8 byte layout and it asserts CM_W = 8 itself."
        severity failure;
      assert (C_KV_BLOCK*C_CM_W/8) mod 16 = 0
        report "llama_top: C_KV_AXI needs KV_BLOCK*CM_W/8 to be a multiple of "
             & "16, the record granule.  At CM_W = 8 that means C_KV_BLOCK "
             & "at least 16, and with attn_block's HEAD_DIM/KV_BLOCK >= 2 and "
             & "HEAD_DIM an even power of two the smallest legal head dim is "
             & "64.  Build the shape with attn_head_dim => 64."
        severity failure;
      assert C_CTXLEN <= C_MAXPOS
        report "llama_top: C_CTXLEN must fit in the cache."
        severity failure;
      -- clog2, not 2**C_KV_ADDR_W: the right-hand side would overflow a
      -- 32-bit integer at C_KV_ADDR_W = 32, so the check would fail on the
      -- widest legal address space rather than on an illegal layout.
      -- Reported in CHUNKS.  The byte figure is not printed because at the
      -- real map it is 6,803,283,968, which `integer'image` cannot render:
      -- the argument would overflow before the message was built, replacing
      -- the diagnostic with an unattributed `overflow detected`.
      assert clog2(maximum(C_K_BASE_CH, C_V_BASE_CH) + KVREG_CH)
             <= C_KV_ADDR_W - 4
        report "llama_top: the KV regions do not fit C_KV_ADDR_W.  The pair "
             & "ends at 16-byte chunk "
             & integer'image(maximum(C_K_BASE_CH, C_V_BASE_CH) + KVREG_CH)
             & ", which needs "
             & integer'image(clog2(maximum(C_K_BASE_CH, C_V_BASE_CH)
                                   + KVREG_CH) + 4)
             & " address bits, and C_KV_ADDR_W is "
             & integer'image(C_KV_ADDR_W)
             & ".  The high end wraps onto the low region."
        severity failure;
      -- The two regions must not overlap.  Nothing else checks this: both
      -- masters would work perfectly and the V records would be K records.
      -- K and V are SEPARATE regions with separate bases (C spec 2.2), so
      -- each is LAYERS*N_KVH*MAXCTX*REC_B and there is no factor of two.
      assert C_K_BASE_CH + KVREG_CH <= C_V_BASE_CH
          or C_V_BASE_CH + KVREG_CH <= C_K_BASE_CH
        report "llama_top: the K and V KV regions overlap.  Each is "
             & integer'image(KVREG_CH) & " chunks of 16 bytes."
        severity failure;
      -- THE 16-BYTE ALIGNMENT ASSERT IS RETIRED, NOT DROPPED.  It read
      -- `C_K_BASE mod 16 = 0 and C_V_BASE mod 16 = 0`.  With the bases
      -- counted in 16-byte chunks the constraint is STRUCTURAL -- there is no
      -- longer a representable value that violates it -- so the assert could
      -- never fire again, and a check that cannot fail is decoration rather
      -- than evidence.  The requirement itself has not gone away; it is now
      -- enforced by the encoding for the DEFAULTS, at the `kv_k_base` /
      -- `kv_v_base` port defaults, and by `attn_kv_axi`'s err_cfg for a
      -- value the seam programs at run time.  `attn_kv_axi.vhd:44-50` still
      -- states it.

      u_kv : entity work.attn_kv_axi
        generic map(
          HEAD_DIM => C_HD, KV_BLOCK => C_KV_BLOCK, N_KVH => C_NKVH,
          LAYERS => C_LAY, MAXCTX => C_MAXPOS, POS_W => POSW,
          CM_W => C_CM_W, EXP_W => 8,
          AXI_DW => C_KV_AXI_DW, ADDR_W => C_KV_ADDR_W,
          MAXB => C_KV_MAXB, MAXOUT => C_KV_MAXOUT, RBUF => C_KV_RBUF)
        port map(
          clk => clk, rst => rst,
          start => c_start, layer => c_layer,
          cur_pos => c_cpos, ctx_len => c_ctx,
          k_base => kv_k_base, v_base => kv_v_base,
          cfg_taken => kv_cfgt_s, busy => kv_busy_s, wr_idle => wr_idle_s,
          err => kv_err_i,
          kw_sel => kw_sel, kw_head => kw_head, kw_pos => kw_pos,
          kw_hen => kw_hen, kw_hdr => kw_hdr, kw_en => kw_en,
          kw_blk => kw_blk, kw_mant => kw_mant, kw_rdy => kw_rdy_s,
          kr_head => kr_head, kr_pos => kr_pos, kr_rdy => kr_rdy_s,
          kr_en => kr_en, kr_blk => kr_blk, kr_hdr => kr_hdr,
          kr_mant => kr_mant,
          vr_head => vr_head, vr_pos => vr_pos, vr_rdy => vr_rdy_s,
          vr_en => vr_en, vr_blk => vr_blk, vr_hdr => vr_hdr,
          vr_mant => vr_mant,
          r_arvalid => kv_arvalid, r_arready => kv_arready,
          r_araddr => kv_araddr, r_arlen => kv_arlen, r_arsize => kv_arsize,
          r_arburst => kv_arburst, r_rvalid => kv_rvalid,
          r_rready => kv_rready, r_rdata => kv_rdata, r_rlast => kv_rlast,
          r_rresp => kv_rresp,
          w_awvalid => kv_awvalid, w_awready => kv_awready,
          w_awaddr => kv_awaddr, w_awlen => kv_awlen, w_awsize => kv_awsize,
          w_awburst => kv_awburst, w_wvalid => kv_wvalid,
          w_wready => kv_wready, w_wdata => kv_wdata, w_wstrb => kv_wstrb,
          w_wlast => kv_wlast, w_bvalid => kv_bvalid, w_bready => kv_bready,
          w_bresp => kv_bresp,
          dbg_kv => c_dbg_k);

      -- The three handshakes, as properties.  A beat offered while its gate
      -- is low is a SILENT WRONG ANSWER on the read side -- the cache does
      -- not update its output, so the block captures whatever it last held --
      -- and a vanished record on the write side, because attn_kv_axi drops
      -- an unaccepted header and every following beat of that record with it.
      seamchk : process(clk) is
        variable said : boolean := false;
      begin
        if rising_edge(clk) then
          if (kr_en = '1' and kr_rdy_s = '0')
             or (vr_en = '1' and vr_rdy_s = '0')
             or ((kw_en = '1' or kw_hen = '1') and kw_rdy_s = '0') then
            kv_seam_bad <= '1';
            if not said then
              said := true;
              report "llama_top: a KV cache beat was offered while its "
                   & "handshake was low.  On a read that is a silent wrong "
                   & "answer -- attn_kv_axi leaves kr_mant/vr_mant at their "
                   & "last value and the block captures it -- and on a write "
                   & "the whole record vanishes.  Reported once; the fault "
                   & "is sticky on kv_err." severity error;
            end if;
          end if;
        end if;
      end process;

      -- THE TWO SIDES MUST AGREE ABOUT WHICH LAYER THIS IS.  `attn_block`
      -- publishes `kv_layer` with every write; `attn_kv_axi` takes `layer`
      -- once, at `start`.  Nothing connects them, so a skew between the job
      -- ordinal and the block's own latch would put a whole layer's records
      -- at another layer's addresses and every read would still be served.
      glchk : if C_LAY > 1 generate
        lchk : process(clk) is
        begin
          if rising_edge(clk) then
            if kw_en = '1' or kw_hen = '1' then
              assert to_integer(kv_layer) = c_layer
                report "llama_top: attn_block is writing layer "
                     & integer'image(to_integer(kv_layer))
                     & " and attn_kv_axi was configured for layer "
                     & integer'image(c_layer) severity error;
            end if;
          end if;
        end process;
      end generate;
    end generate;

    -- THE INT8 NARROWING IS A REAL RAIL, NOT A CAST.  Subsystem C's exponent
    -- ports are 8-bit signed by spec, and the residual stream's exponent is
    -- 16-bit here and reaches -387 in the unanchored configuration PART 3
    -- measured.  `resize` would WRAP silently -- which is defect class
    -- "8-bit exponent wrap", already paid for once in subsystem B -- so the
    -- narrowing is checked rather than assumed.
    qg_e8  <= resize(qg_e, 8);
    kin_e8 <= resize(kin_e, 8);
    vin_e8 <= resize(vin_e, 8);

    -- THE QK-NORM GAIN SELECT.  Empty image: the ramp constants, as before.
    -- Image: entries 2*c_layer (q) and 2*c_layer+1 (k) of the table, i.e.
    -- the vectors of the attention layer whose ordinal the C job carries.
    -- `c_layer` is written at job issue and `attn_block` latches
    -- `qn_mant`/`kn_mant` at `start`, which S_GO pulses only after the three
    -- region reads, so the mux output is stable long before it is sampled.
    -- The index cannot leave the table: `c_layer` ranges 0 .. C_LAY-1 and
    -- the two-sided pin above makes `QKN_NV = 2 * n_attn_blocks(SHAPE)`
    -- whenever an image is given.
    gqkn_ramp : if C_QKN_IMAGE = "" generate
      qn_sel <= QN_CONST;
      kn_sel <= KN_CONST;
    end generate;
    gqkn_img : if C_QKN_IMAGE /= "" and not TP_EMU generate
      qn_sel <= QKN_TBL(2*c_layer);
      kn_sel <= QKN_TBL(2*c_layer + 1);
    end generate;
    -- TP_EMU: ordinal 2a+h is half h of attention layer a, and both halves use layer a's
    -- QK-norm gains (one head_dim vector shared by every head), so the table is the model's.
    gqkn_tpe : if C_QKN_IMAGE /= "" and TP_EMU generate
      qn_sel <= QKN_TBL(2*(c_layer/2));
      kn_sel <= QKN_TBL(2*(c_layer/2) + 1);
    end generate;

    u_attn : entity work.attn_block
      generic map(
        HEAD_DIM => C_HD, N_QH => C_NQH, N_KVH => C_NKVH,
        KV_BLOCK => C_KV_BLOCK, N_ROT => C_N_ROT, LAYERS => C_LAY,
        POS_W => POSW, MANT_W => MANT_W, CM_W => C_CM_W, EXP_W => 8,
        NORM_LANES => 1, STRICT_PRODUCER => true,
        -- Build 11's two C levers.  MEASURED 2026-09-20 by TRACK SCOREHDR,
        -- sim/tb_csweep_rate.vhd, cycles per position per C job: neither
        -- 355.17, both 231.17.  SCORE_HDR_TREE is deliberately LEFT AT 0 --
        -- it overlaps SCORE_EARLY (SWEEP_PIPE + SCORE_HDR_TREE=1 is 231.11,
        -- indistinguishable) and buys nothing here while its area and
        -- routed-timing cost is unmeasured.
        -- 2026-12-08: the three are this entity's C_* generics (see their declaration).
        SWEEP_PIPE => C_SWEEP_PIPE, SCORE_EARLY => C_SCORE_EARLY,
        SCORE_HDR_TREE => C_SCORE_HDR_TREE)
      port map(
        clk => clk, rst => rst,
        start => c_start, layer => c_layer, cur_pos => c_cpos,
        ctx_len => c_ctx, busy => c_busy, cfg_taken => c_cfgtk,
        kv_seq_rst => c_seqrst, seq_rst_taken => c_srtk,
        qg_raddr => qg_raddr, qg_re => qg_re, qg_rdata => qg_rdata,
        qg_exp => qg_e8,
        kin_raddr => kin_raddr, kin_re => kin_re, kin_rdata => kin_rdata,
        kin_exp => kin_e8,
        vin_raddr => vin_raddr, vin_re => vin_re, vin_rdata => vin_rdata,
        vin_exp => vin_e8,
        qn_mant => qn_sel, qn_exp => QKN_E8,
        kn_mant => kn_sel, kn_exp => QKN_E8,
        wn_taken => c_wntk,
        kv_layer => kv_layer, kw_sel => kw_sel, kw_head => kw_head,
        kw_pos => kw_pos, kw_hen => kw_hen, kw_hdr => kw_hdr,
        kw_en => kw_en, kw_blk => kw_blk, kw_mant => kw_mant,
        kw_rdy => kw_rdy_s,
        kr_en => kr_en, kr_head => kr_head, kr_pos => kr_pos,
        kr_blk => kr_blk, kr_hdr => kr_hdr, kr_mant => kr_mant,
        kr_rdy => kr_rdy_s,
        vr_en => vr_en, vr_head => vr_head, vr_pos => vr_pos,
        vr_blk => vr_blk, vr_hdr => vr_hdr, vr_mant => vr_mant,
        vr_rdy => vr_rdy_s, kv_wr_idle => wr_idle_s,
        y_valid => y_valid, y_mant => y_mant, y_index => y_index,
        y_last => y_last, y_exp => c_yexp, y_ready => Y_RDY,
        y_hdr_valid => y_hdrv,
        done => c_done, done_ack => c_dack,
        err => c_err, rope_sat => c_ropes, kv_sat => c_kvs, y_sat => c_ys,
        z_sat => c_zs, rescale_max => c_rsmax, dbg_ep_lost => c_eplost,
        dbg_hang => c_dbg_a);

    -- C_GRP_WIDE's y buffer: written on the y stream's own cycle (the edge the narrow
    -- arm's `yb` variable takes it), read a word at a time by S_WDRAIN.  Not built otherwise.
    gcyb : if C_GRP_WIDE generate
      cyb_we  <= '1' when y_valid = '1' and to_integer(y_index) < YN else '0';
      cyb_wa  <= std_logic_vector(resize(y_index, clog2(YN)));
      cyb_rav <= std_logic_vector(to_unsigned(cyb_ra, clog2(C_GY)));
      cyb_wd  <= std_logic_vector(resize(y_mant, 16));
      u_cyb : entity work.act_mem_dp
        generic map(ELEMS => YN, BLK => LANES, W => 16, GL => 1)
        port map(wclk => clk, we => cyb_we, waddr => cyb_wa,
                 wdata => cyb_wd,
                 rclk => clk, rbaddr => cyb_rav, rdata => cyb_rd);
    end generate;

    -- synthesis translate_off
    -- THE C ADAPTER'S CYCLE MODEL, CHECKED PER JOB (plan 2026-12-02-jc-n1-levers Task 8), in
    -- both configurations: issue edge to `c_start` (the prefetch) and `c_done` to `dn` (the
    -- drain).  Narrow QGN + 2*KVN + 7 and j_rows + 2 (the spec's 20,488 adapter model at the
    -- 27B shape); wide C_GQ + C_GK + 6 and ceil(j_rows/LANES) + 3.  Simulation only.
    ccyc : process(clk) is
      variable cyc, t0, t1, pre, rows : integer := 0;
      variable inj, ran, dr : boolean := false;
      variable wpre, wdr : integer;
    begin
      if rising_edge(clk) then
        cyc := cyc + 1;
        if rst = '1' then
          inj := false; ran := false; dr := false;
        else
          if job_issue_oh(U_C) = '1' then
            t0 := cyc; inj := true; ran := false; dr := false;
            rows := to_integer(job_n_rows(15 downto 0));
          end if;
          if inj and c_start = '1' then
            pre := cyc - t0; ran := true;
          end if;
          if inj and ran and not dr and c_done = '1' then
            t1 := cyc; dr := true;
          end if;
          if inj and dr and dn = '1' then
            if C_GRP_WIDE then
              wpre := C_GQ + C_GK + 6;
              wdr  := (rows + LANES - 1) / LANES + 3;
            else
              wpre := QGN + 2*KVN + 7;
              wdr  := rows + 2;
            end if;
            report "llama_top: CW_CYC wide " & boolean'image(C_GRP_WIDE)
                 & " pre " & integer'image(pre) & " want " & integer'image(wpre)
                 & " drain " & integer'image(cyc - t1) & " want " & integer'image(wdr)
                 & " rows " & integer'image(rows);
            assert pre = wpre and cyc - t1 = wdr
              report "llama_top: the C adapter's prefetch or drain is not the cycle model's "
                   & "(CW_CYC above)."
              severity failure;
            inj := false;
          end if;
        end if;
      end if;
    end process;
    -- synthesis translate_on

    cp : process(clk) is
      type st_t is (S_IDLE, S_QGRD, S_KRD, S_VRD, S_GO, S_RUN, S_DRAIN, S_DONE,
                    S_WQG, S_WKV, S_WVE, S_WDW, S_WDRAIN);
      variable st : st_t := S_IDLE;
      variable yb : buf_t(0 to YN-1);
      variable j_dst, j_rows, j_lay : natural := 0;
      variable k, r, ycnt : natural := 0;
      variable e_said : boolean := false;
      variable j_ng : natural := 0;
    begin
      if rising_edge(clk) then
        ur_en(U_C) <= '0';
        uw_en(U_C) <= '0';
        cgr_en     <= '0';
        cgw_we     <= '0';
        qgw_we     <= '0';
        kvw_we     <= '0';
        c_start    <= '0';
        c_dack     <= '0';

        if rst = '1' then
          st := S_IDLE; rdy <= '1'; dn <= '0'; uerr <= '0';
        else
          if job_issue_oh(U_C) = '1' then
            j_dst  := to_integer(job_dst(6 downto 0));
            j_rows := to_integer(job_n_rows(15 downto 0));
            j_lay  := to_integer(job_ordinal);
            -- `job_ordinal` IS the attention-layer ordinal, 0 .. attn-1.  It
            -- is taken, not derived: D spec 4.1 gives the host generator
            -- `attn_ord(i) = (i - (attn_interval-1)) / attn_interval` and
            -- spec 6.1 fixes the field as per-KIND ("B: 0..47, C: 0..15").
            --
            -- THIS LINE USED TO RE-DERIVE IT FROM A BLOCK INDEX, defect
            -- ORD-1, and it was the worse of the two halves: at the 9B shape
            -- the manifest-stamped ordinals 0, 1 and 2 (attention blocks 3,
            -- 7 and 11) each produced c_layer = -1.  MEASURED on this RTL --
            -- `ghdl-mcode:error: bound check failure at
            -- rtl/llama_top.vhd:3804` at `-gBLOCKS=8 -gC_REAL=true`.  On the
            -- card there is no bound check: -1 truncates to the declared
            -- width and aliases onto a legal KV layer.  See
            -- `docs/debugging/2026-08-29_ordinal-two-meanings.md`.
            --
            -- SIMULATION ONLY, and before the assignment; see `b_layer`.
            assert j_lay < C_LAY
              report "llama_top: unit C was issued ordinal "
                   & integer'image(j_lay) & " but this shape has only "
                   & integer'image(C_LAY) & " attention layers.  `ordinal` "
                   & "is the PER-KIND layer index (D spec 4.1), not the "
                   & "block index."
              severity failure;
            c_layer <= j_lay;
            -- THE SEQUENCE POSITION, not a constant 0.  See `tok_pos`.
            c_cpos  <= to_unsigned(tok_pos, POSW);
            c_ctx   <= to_unsigned(C_CTXLEN, POSW);
            ep      <= job_epoch;
            uerr    <= '0';
            rdy     <= '0';
            k       := 0;
            ycnt    := 0;
            c_exp_region <= to_unsigned(R_QG, 8);
            c_exp_seg    <= "00";
            j_ng := (j_rows + LANES - 1) / LANES;
            cyb_ra <= 0;
            if C_GRP_WIDE then st := S_WQG; else st := S_QGRD; end if;
            assert j_rows = YN
              report "llama_top: the C job asked for " & integer'image(j_rows)
                   & " rows and attn_block emits " & integer'image(YN)
              severity failure;
          end if;

          -- The un-refusable side of the y stream.  `y_ready` is tied high
          -- here, so this can only fire if the block emits outside its run
          -- window, which would be a lost element.
          if y_valid = '1' then
            if st /= S_RUN then
              f_lost_c <= '1';
              report "llama_top: unit C emitted a y element outside its run "
                   & "window." severity error;
            end if;
            -- (C_GRP_WIDE: the act_mem_dp `u_cyb` takes it instead; one writer per memory)
            if not C_GRP_WIDE and to_integer(y_index) < YN then
              yb(to_integer(y_index)) := y_mant;
            end if;
            ycnt := ycnt + 1;
          end if;
          if c_eplost = '1' then f_lost_c <= '1'; end if;

          -- THE INT8 NARROWING, CHECKED ONCE.  Free-running it fires 175,313
          -- times in the unanchored 32-block run and buries every other line
          -- in the log; a guard nobody can read past is a guard nobody reads.
          -- It lives in THIS process and not its own so that the C branch
          -- contributes exactly ONE driver to `f_lost_c`.  That constraint is
          -- now enforced by construction rather than by this comment: each
          -- adapter drives its OWN signal and they are OR-ed at the
          -- declaration.  The old arrangement -- three processes driving the
          -- resolved `f_lost` directly -- did NOT do what this comment used to
          -- claim: one '1' against two initial '0's resolves to 'X'.
          if not e_said
             and (qg_e < -128 or qg_e > 127 or kin_e < -128 or kin_e > 127
                  or vin_e < -128 or vin_e > 127) then
            e_said := true;
            f_lost_c <= '1';
            report "llama_top: a source exponent for unit C is outside int8 "
                 & "and would WRAP on the way into attn_block -- R_QG "
                 & integer'image(to_integer(qg_e)) & ", R_KIN "
                 & integer'image(to_integer(kin_e)) & ", R_VIN "
                 & integer'image(to_integer(vin_e))
              severity error;
          end if;

          case st is
            when S_IDLE => null;

            -- Three prefetch phases, each claiming its own region's captured
            -- exponent and consuming at k-2.  Consuming at k-1 is defect 3.
            when S_QGRD =>
              if k < QGN then
                ur_en(U_C)   <= '1';
                ur_reg(U_C)  <= R_QG;
                ur_addr(U_C) <= k;
              end if;
              if k >= 2 and not C_GRP_WIDE then qg_buf(k-2) <= el_rdata; end if;
              if k = QGN+1 then
                assert exp_rd_valid = '1'
                  report "llama_top: unit C read R_QG's exponent before "
                       & "anything captured it." severity error;
                qg_e <= exp_rd_data;
                c_exp_region <= to_unsigned(R_KIN, 8);
                k := 0; st := S_KRD;
              else
                k := k + 1;
              end if;

            when S_KRD =>
              if k < KVN then
                ur_en(U_C)   <= '1';
                ur_reg(U_C)  <= R_KIN;
                ur_addr(U_C) <= k;
              end if;
              if k >= 2 and not C_GRP_WIDE then kin_buf(k-2) <= el_rdata; end if;
              if k = KVN+1 then
                assert exp_rd_valid = '1'
                  report "llama_top: unit C read R_KIN's exponent before "
                       & "anything captured it." severity error;
                kin_e <= exp_rd_data;
                c_exp_region <= to_unsigned(R_VIN, 8);
                k := 0; st := S_VRD;
              else
                k := k + 1;
              end if;

            when S_VRD =>
              if k < KVN then
                ur_en(U_C)   <= '1';
                ur_reg(U_C)  <= R_VIN;
                ur_addr(U_C) <= k;
              end if;
              if k >= 2 and not C_GRP_WIDE then vin_buf(k-2) <= el_rdata; end if;
              if k = KVN+1 then
                assert exp_rd_valid = '1'
                  report "llama_top: unit C read R_VIN's exponent before "
                       & "anything captured it." severity error;
                vin_e <= exp_rd_data;
                k := 0; st := S_GO;
              else
                k := k + 1;
              end if;

            when S_GO =>
              c_start <= '1';
              st := S_RUN;

            when S_RUN =>
              if c_done = '1' then
                c_dack <= '1';
                -- The CACHE's sticky error is subsystem C's error too.  A
                -- cache fault that only reached its own port would leave the
                -- schedule reporting success on a token whose records were
                -- never written.
                uerr   <= c_err or kv_err_i or kv_seam_bad;
                -- A REPORT IS NOT A VERDICT.  This sets `f_lost`, which P3
                -- in the bench reads, so a short y stream FAILS the run
                -- instead of printing a line nobody greps for.
                if ycnt /= YN then
                  f_lost_c <= '1';
                  report "llama_top: unit C emitted " & integer'image(ycnt)
                       & " y elements, the job needs " & integer'image(YN)
                    severity error;
                end if;
                r  := 0;
                if C_GRP_WIDE then st := S_WDW; else st := S_DRAIN; end if;
              end if;

            -- ==== C_GRP_WIDE (plan 2026-12-02-jc-n1-levers Task 7) ======================
            -- q|gate, a group of R_QG a cycle, LANES consecutive elements written into
            -- qg_buf per cycle (the write-wider shape: the array and its `amem` read are the
            -- narrow arm's, so attn_block's one-cycle read contract is untouched).  Data two
            -- edges after the request, as the element port's.
            when S_WQG =>
              if k < C_GQ then
                cgr_en   <= '1';
                cgr_rega <= to_unsigned(R_QG, 8);
                cgr_regb <= to_unsigned(R_QG, 8);
                cgr_addr <= to_unsigned(k, GA_W);
              end if;
              if C_GRP_WIDE and k >= 2 then   -- word k-2 of q|gate (qgwm writes it next edge)
                qgw_we <= '1'; qgw_wa <= k-2; qgw_wd <= x_rdata;
              end if;
              if k = C_GQ+1 then
                assert exp_rd_valid = '1'
                  report "llama_top: unit C read R_QG's exponent before "
                       & "anything captured it." severity error;
                qg_e <= exp_rd_data;
                c_exp_region <= to_unsigned(R_KIN, 8);
                k := 0; st := S_WKV;
              else
                k := k + 1;
              end if;

            -- K paired with V: ONE group address, R_KIN on x_rdata and R_VIN on e_rdata
            when S_WKV =>
              if k < C_GK then
                cgr_en   <= '1';
                cgr_rega <= to_unsigned(R_KIN, 8);
                cgr_regb <= to_unsigned(R_VIN, 8);
                cgr_addr <= to_unsigned(k, GA_W);
              end if;
              if C_GRP_WIDE and k >= 2 then   -- word k-2 of K and of V
                kvw_we <= '1'; kvw_wa <= k-2; kiw_wd <= x_rdata; viw_wd <= e_rdata;
              end if;
              if k = C_GK+1 then
                assert exp_rd_valid = '1'
                  report "llama_top: unit C read R_KIN's exponent before "
                       & "anything captured it." severity error;
                kin_e <= exp_rd_data;
                c_exp_region <= to_unsigned(R_VIN, 8);
                k := 0; st := S_WVE;
              else
                k := k + 1;
              end if;

            -- V's exponent, one edge after the exponent region changed
            when S_WVE =>
              assert exp_rd_valid = '1'
                report "llama_top: unit C read R_VIN's exponent before "
                     & "anything captured it." severity error;
              vin_e <= exp_rd_data;
              st := S_GO;

            -- one edge for the last y element's write to land before word 0 is read
            when S_WDW =>
              if C_GY > 1 then cyb_ra <= 1; end if;
              st := S_WDRAIN;

            -- y, a group of LANES rows a cycle from u_cyb's word r (two ahead, as B's)
            when S_WDRAIN =>
              cgw_we   <= '1';
              cgw_reg  <= to_unsigned(j_dst, 8);
              cgw_addr <= to_unsigned(r, GA_W);
              cgw_data <= cyb_rd;
              for i in 0 to LANES-1 loop
                if r*LANES + i < j_rows then cgw_be(i) <= '1'; else cgw_be(i) <= '0'; end if;
              end loop;
              if r + 2 < C_GY then cyb_ra <= r + 2; end if;
              if r = j_ng-1 then st := S_DONE; else r := r + 1; end if;

            when S_DRAIN =>
              uw_en(U_C)   <= '1';
              uw_reg(U_C)  <= j_dst;
              uw_addr(U_C) <= r;
              uw_data(U_C) <= yb(r);
              if r = j_rows-1 then st := S_DONE; else r := r + 1; end if;

            when S_DONE =>
              dn   <= '1';
              -- The block's OWN y_exp, published before its first y_valid.
              -- Not the source region's: this unit computes, so its output
              -- scale is its own.
              yexp <= resize(c_yexp, EXP_W);
              if u_ack(U_C) = '1' then
                dn <= '0'; rdy <= '1'; st := S_IDLE;
              end if;
          end case;
        end if;
      end if;
    end process;
  end generate;

  -- ======================================================================
  -- UNIT E.  The tensor-parallel collective.  Unreachable at NCARDS = 1: the
  -- schedule emits no OP_E_COLL.  It is wired to raise `u_err` rather than to
  -- complete, so a schedule built for NCARDS > 1 and run here STOPS instead
  -- of quietly producing a number.
  --
  -- Note the OPEN hazard it would hit if it ever did run: `e_o_we` into
  -- D-vec's residual pass has NO ready at all (seq_top_skel.vhd:199-209,
  -- seq_vec_res.vhd:168-174, both calling it "UNSTALLABLE, AND UNRESOLVED").
  -- ======================================================================
  ge : block
    signal rdy : std_logic := '1';
    signal dn  : std_logic := '0';
    signal ep  : unsigned(EPOCH_W-1 downto 0) := (others => '0');
  begin
    u_ready(U_E) <= rdy;
    u_done(U_E)  <= dn;
    u_err(U_E)   <= dn;
    u_done_epoch((U_E+1)*EPOCH_W-1 downto U_E*EPOCH_W) <= std_logic_vector(ep);
    u_y_exp((U_E+1)*EXP_W-1 downto U_E*EXP_W) <= (others => '0');

    epp : process(clk) is
    begin
      if rising_edge(clk) then
        if rst = '1' then
          dn <= '0'; rdy <= '1';
        else
          if job_issue_oh(U_E) = '1' then
            ep     <= job_epoch;
            rdy    <= '0';
            dn     <= '1';
            f_ecoll <= '1';
            report "llama_top: OP_E_COLL was issued.  NCARDS = 1 has no "
                 & "collective and no unit E.  The schedule and the build "
                 & "disagree." severity error;
          end if;
          if dn = '1' and u_ack(U_E) = '1' then
            dn <= '0'; rdy <= '1';
          end if;
        end if;
      end if;
    end process;
  end block;

  -- ======================================================================
  -- THE ACTIVE-UNIT LATCH, and observability.
  -- ======================================================================
  actp : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '1' then
        act_unit <= 0;
      elsif job_issue = '1' then
        act_unit <= to_integer(job_unit);
      end if;
      if rst = '1' then
        act_vop <= 0;
      else
        for v in 0 to NVOP-1 loop
          if v_taken(v) = '1' then act_vop <= v; end if;
        end loop;
      end if;
    end if;
  end process;

  wsump : process(clk) is
    variable h : unsigned(31 downto 0);
  begin
    if rising_edge(clk) then
      if rst = '1' then
        h := (others => '0');
      elsif el_we = '1' then
        h := resize(h * 31, 32);
        h := h + to_unsigned(el_wreg * 8191 + el_waddr, 32)
               + resize(unsigned(std_logic_vector(el_wdata)), 32);
      elsif w_we = '1' then
        for i in 0 to LANES-1 loop
          if w_be(i) = '1' then
            h := resize(h * 31, 32);
            -- `wg_reg`, NOT `v_reg_d`.  THIS IS THE THIRD SITE THAT READ THE
            -- D-VEC DESTINATION AS IF IT WERE THE GROUP PORT'S REGION, and
            -- lever L1's specification named only the other two (`memp` and
            -- `wr_region`).  MEASURED 2026-09-20 by TRACK WIDEDRAIN: with A's
            -- wide drain on the port and this line still reading `v_reg_d`,
            -- `sim:tb_llama_top_wdrain` reported EXP_X0, EXP_XSUM and EXP_XALL
            -- bit-identical to the narrow tree and EXP_STEPH moved 17333 ->
            -- 26718 -- the observer hashing A's writes against whatever region
            -- the LAST D-vec op happened to name.  The values were right and
            -- the instrument was wrong, which is why the fourth landmark
            -- exists and why three agreeing ones are not a result.
            h := h + to_unsigned(to_integer(unsigned(wg_reg(6 downto 0)))*8191
                                 + to_integer(w_addr)*LANES + i, 32)
                   + resize(unsigned(w_data((i+1)*MANT_W-1 downto i*MANT_W)), 32);
          end if;
        end loop;
      end if;
      obs_wsum <= h;
    end if;
  end process;

  -- The q/k/v exponent recorder.  `cmp_valid` is the completing job, and D
  -- runs one job at a time, so the job latched at the last `job_issue` IS the
  -- one completing.  Segment comes from `dst_off` against the same two
  -- boundaries `seq_opdec`'s MSEG mechanism uses, so the two cannot disagree
  -- about which of q, k and v a job produced.
  qexpp : process(clk) is
    variable off : natural;
  begin
    if rising_edge(clk) then
      b_seq_rst <= '0';
      if rst = '1' then
        last_dst <= 255;
        qkv_exp  <= (others => (others => '0'));
      else
        if go = '1' and tok_pos = 0 then
          -- ONE RESET PER SEQUENCE, NOT PER TOKEN, and the port's own name
          -- says so.  `rtl/gdn_exp_capture.vhd`'s header: "`seq_rst` clears
          -- the counters at the start of a sequence".  This fired on every
          -- `go`, which is once per TOKEN, so exactly one capture per
          -- (layer, segment) had happened whenever B started and `tvalid`
          -- marked only tap KCONV-1 valid -- the causal conv had no history
          -- at any token.  It carried the same expired premise as `b_tk0`
          -- and had to move with it: a state that carries across tokens while
          -- the conv still sees one tap is neither behaviour.
          --
          -- `tok_pos = 0` is the first token of a sequence: reset clears it
          -- and only `tok_done`/`tok_ack` advances it (see its declaration).
          -- Issued while everything is idle; `gdn_exp_capture` asserts
          -- failure if it arrives mid-capture.
          b_seq_rst <= '1';
        end if;
        if job_issue = '1' then
          last_dst <= to_integer(job_dst(6 downto 0));
          off := to_integer(job_dst_off(15 downto 0));
          if    off = key_dim(SHAPE)   then last_seg <= 1;
          elsif off = 2*key_dim(SHAPE) then last_seg <= 2;
          else                              last_seg <= 0; end if;
        end if;
        if cmp_valid = '1' and last_dst = R_QKV then
          qkv_exp(last_seg) <= resize(cmp_y_exp, 8);
        end if;
      end if;
    end if;
  end process;

  -- ---- the sequence position -------------------------------------------
  -- Advanced on the `tok_done`/`tok_ack` handshake, which is the only point
  -- at which the machine is idle and the token is finished.  A sequence that
  -- runs past the cache's depth is an ERROR and not a wrap: wrapping would
  -- overwrite position 0's record with position C_MAXPOS's and every
  -- subsequent read would be served a plausible wrong answer.
  tokp : process(clk) is
    variable said : boolean := false;
  begin
    if rising_edge(clk) then
      if rst = '1' then
        tok_pos <= 0;
      elsif seq_rst = '1' then
        -- Only while idle.  A reset mid-token would give the rest of that
        -- token a position its earlier steps did not use; the sim refuses
        -- it and the seam never issues one while `running`.
        assert busy_i = '0'
          report "llama_top: seq_rst while busy" severity failure;
        tok_pos <= 0;
      elsif tok_done_i = '1' and tok_ack = '1' then
        if tok_pos = C_MAXPOS-1 then
          if not said then
            said := true;
            report "llama_top: token " & integer'image(tok_pos)
                 & " completed and the KV cache is only "
                 & integer'image(C_MAXPOS) & " positions deep.  The next "
                 & "token would overwrite position 0." severity error;
          end if;
        else
          tok_pos <= tok_pos + 1;
        end if;
      end if;
    end if;
  end process;

  tok_done    <= tok_done_i;
  obs_tok_pos <= to_unsigned(tok_pos, 16);
  kv_err      <= kv_err_i or kv_seam_bad;

  -- The KV masters when there is no cache to drive them.  ONE driver each:
  -- the `gkvaxi` branch inside the C adapter drives the same ports from
  -- `attn_kv_axi`'s port map and this branch does not elaborate then.
  -- C_KV_AXI LIVES INSIDE THE C_REAL BRANCH, so with C_REAL false there is
  -- nothing to drive the KV masters and the tie-off below has to cover that
  -- case too.  The assert makes the configuration an elaboration refusal
  -- rather than a top level whose AXI outputs are 'U'.
  kvcfg : process is
  begin
    assert C_REAL or not C_KV_AXI
      report "llama_top: C_KV_AXI is set and C_REAL is not.  attn_kv_axi is "
           & "instantiated inside the real subsystem C, so there is no cache "
           & "to connect and the KV master ports would have no driver."
      severity failure;
    wait;
  end process;

  gkvtie : if not (C_REAL and C_KV_AXI) generate
    kv_arvalid <= (others => '0');
    kv_araddr  <= (others => '0');
    kv_arlen   <= (others => '0');
    kv_arsize  <= (others => '0');
    kv_arburst <= (others => '0');
    kv_rready  <= (others => '0');
    kv_awvalid <= '0';
    kv_awaddr  <= (others => '0');
    kv_awlen   <= (others => '0');
    kv_awsize  <= (others => '0');
    kv_awburst <= (others => '0');
    kv_wvalid  <= '0';
    kv_wdata   <= (others => '0');
    kv_wstrb   <= (others => '0');
    kv_wlast   <= '0';
    kv_bready  <= '0';
    kv_err_i   <= '0';
  end generate;

  -- ======================================================================
  -- THE LOGITS EGRESS SEAM.  SMP_EN only.
  --
  -- Beat FIFO -> one-logit-per-cycle serialiser -> `rtl/sampler_stream.vhd`.
  --
  -- WHY A BEAT FIFO AND NOT A LOGIT FIFO.  A's `y_we` presents A_ROWS_IF rows
  -- in ONE cycle and has no ready (seam rule 3), so a sink that could take
  -- only one row per cycle would LOSE the other three, silently.  The FIFO
  -- therefore accepts a whole beat per cycle and the serialiser walks its
  -- lanes.  Depth is in BEATS, so SMP_FIFO = 64 is 64*(A_ROWS_IF*32 + 32 +
  -- A_ROWS_IF) bits, not 64 logits.
  --
  -- WHY THE MASK IS OBEYED AND NOT ASSUMED.  `matvec_core.vhd:832-835` sets
  -- `y_mask(rr)` from `rbase + rr < n_rows`, so the LAST beat of a job whose
  -- row count is not a multiple of A_ROWS_IF carries pad rows.  Folding a pad
  -- row into the argmax would let a value that is not a logit win, and it
  -- would do it only at row counts that are not a multiple of four -- which
  -- is every real vocabulary shard except by accident.
  --
  -- THE SERIALISER EMITS LANES IN INDEX ORDER and the argmax's tie-break is
  -- "first max wins" (`rtl/sampler_stream.vhd:57`), so lane order is not a
  -- presentation choice: reversing it changes the answer on a tie.
  -- ======================================================================
  gsmp : if SMP_EN generate
    type sfd_t is array (0 to SMP_FIFO-1)
                  of std_logic_vector(A_ROWS_IF*32-1 downto 0);
    type sfm_t is array (0 to SMP_FIFO-1)
                  of std_logic_vector(A_ROWS_IF-1 downto 0);
    type sfi_t is array (0 to SMP_FIFO-1) of unsigned(31 downto 0);
    signal fd : sfd_t := (others => (others => '0'));
    signal fm : sfm_t := (others => (others => '0'));
    signal fi : sfi_t := (others => (others => '0'));
    signal wp, rp, occ : natural range 0 to SMP_FIFO := 0;
    signal lane        : natural range 0 to A_ROWS_IF := 0;
    signal s_iv   : std_logic := '0';
    signal s_v    : std_logic_vector(31 downto 0) := (others => '0');
    signal s_idx  : unsigned(31 downto 0) := (others => '0');
    signal s_clr  : std_logic := '0';
    signal s_tok  : integer;
    signal n_fold : unsigned(31 downto 0) := (others => '0');
    signal run_q  : std_logic := '0';
    signal arm    : std_logic := '0';
    signal dn_p   : std_logic := '0';
  begin
    -- VOCAB is declared by `sampler_stream` and read by nothing in its
    -- architecture -- it keeps a running index, not an array -- so the value
    -- is documentation.  Passing the shard rather than the unit's 512 default
    -- keeps it from reading as a claim about this build.
    u_smp : entity work.sampler_stream
      generic map(VOCAB => SHAPE.vocab_shard)
      port map(clk => clk, rst => rst, clr => s_clr,
               in_valid => s_iv, in_v => s_v, token => s_tok);

    smp_empty <= '1' when occ = 0 and lane = 0 else '0';

    fifo : process(clk) is
      variable o        : integer;
      variable nxt, nx2 : integer;
    begin
      if rising_edge(clk) then
        s_iv  <= '0';
        s_clr <= '0';
        dn_p  <= '0';
        if rst = '1' then
          wp <= 0; rp <= 0; occ <= 0; lane <= 0; arm <= '0';
          n_fold <= (others => '0');
          run_q  <= '0';
        else
          o := occ;

          -- ---- the token boundary.  `go` is the only instant at which the
          -- machine is idle and a new token's logits begin.  Clearing the
          -- sampler per JOB instead would return the last WINDOW's argmax.
          if go = '1' then
            s_clr  <= '1';
            wp <= 0; rp <= 0; lane <= 0; o := 0; arm <= '0';
            n_fold <= (others => '0');
          end if;

          -- ---- POP BEFORE PUSH, and the ORDER IS THE WHOLE CORRECTNESS
          -- ARGUMENT.  `fd`/`fm`/`fi` are SIGNALS, so a beat written this
          -- cycle is not readable until the next one.  Popping off an
          -- occupancy that had already counted this cycle's push therefore
          -- reads the array's PREVIOUS contents at that slot.
          --
          -- MEASURED, because it is not a hypothetical: with push first, the
          -- first token folded ZERO logits (the stale slot's mask was all
          -- zeros, so the serialiser retired the beat without folding
          -- anything) and the SECOND token folded 64 logits carrying the
          -- FIRST token's values.  Both tokens completed, `err` stayed clear,
          -- no counter moved, and the argmax was a plausible number.
          -- ---- pop one VALID LANE per cycle, in index order.
          --
          -- MASKED-OFF LANES COST NO CYCLE, and that is a rate property and
          -- not a tidiness one.  `ga_behav` emits one row per beat with
          -- mask "0..01"; a serialiser that spent A_ROWS_IF cycles per beat
          -- regardless would consume at 1/A_ROWS_IF of the production rate
          -- and overflow any depth.  So the next valid lane is FOUND, and a
          -- beat with no valid lane at all is retired without folding
          -- anything -- which is also what a whole pad tile is.
          if o > 0 then
            nxt := A_ROWS_IF;
            for l in A_ROWS_IF-1 downto 0 loop
              if l >= lane and fm(rp)(l) = '1' then nxt := l; end if;
            end loop;
            if nxt < A_ROWS_IF then
              s_iv  <= '1';
              s_v   <= fd(rp)(nxt*32+31 downto nxt*32);
              s_idx <= fi(rp) + nxt;
              n_fold <= n_fold + 1;
              nx2 := A_ROWS_IF;
              for l in A_ROWS_IF-1 downto 0 loop
                if l > nxt and fm(rp)(l) = '1' then nx2 := l; end if;
              end loop;
            else
              nx2 := A_ROWS_IF;
            end if;
            if nx2 < A_ROWS_IF then
              lane <= nx2;
            else
              lane <= 0;
              if rp = SMP_FIFO-1 then rp <= 0; else rp <= rp + 1; end if;
              o := o - 1;
            end if;
          end if;

          -- ---- push, AFTER the pop.  Unconditional: `y_we` cannot be
          -- refused, so the only honest sink is one that cannot refuse.
          if smp_be_we = '1' then
            if o < SMP_FIFO then
              fd(wp) <= smp_be_dat;
              fm(wp) <= smp_be_msk;
              fi(wp) <= smp_be_idx;
              if wp = SMP_FIFO-1 then wp <= 0; else wp <= wp + 1; end if;
              o := o + 1;
            else
              f_smp_ovf <= '1';
              report "llama_top: the logits FIFO overflowed at depth "
                   & integer'image(SMP_FIFO) & ".  A's y_we has no ready, so "
                   & "this beat is LOST." severity error;
            end if;
          end if;

          occ <= o;

          -- ---- `smp_done`: the job's run window has closed AND the FIFO has
          -- drained.  Both halves are load bearing: A's `done` fires with
          -- beats still in flight, and an empty FIFO before the job started
          -- is not a finished token.  ARMED on the falling edge and fired
          -- later, because the two events are not the same cycle: the falling
          -- edge is one cycle wide and the drain is not.
          run_q <= smp_run;
          if run_q = '1' and smp_run = '0' then
            arm <= '1';
          end if;
          if (arm = '1' or (run_q = '1' and smp_run = '0'))
             and o = 0 and lane = 0 then
            dn_p <= '1';
            arm  <= '0';
          end if;
        end if;
      end if;
    end process;

    smp_valid <= s_iv;
    smp_v     <= s_v;
    smp_idx   <= s_idx;
    smp_exp   <= smp_yexp_i;
    -- GUARDED, and the guard is not defensive style.  `sampler_stream`'s
    -- `token` is an unconstrained `integer` output whose default initial
    -- value is `integer'left`, i.e. NEGATIVE, until its first `rst` edge --
    -- and `to_unsigned` of a negative is a bound check failure that aborts
    -- the run before time zero.  MEASURED: "bound check failure at
    -- rtl/llama_top.vhd" from inside this concurrent assignment.
    smp_tok_loc <= to_unsigned(s_tok, 32) when s_tok >= 0 else (others => '0');
    -- TP_LINK: the token is the MERGED argmax of both dies (gtp), published at the token end.
    smp_token <= tp_tok_m when TP_LINK else smp_tok_loc;
    -- TP_LINK: the running best VALUE, by sampler_stream's own rule (index 0 the first
    -- candidate, strict '>' so the first max wins), i.e. the value at `s_tok`.
    gbest : if TP_LINK generate
      bestp : process(clk) is
        variable first : boolean := true;
        variable bv    : signed(31 downto 0) := (others => '0');
      begin
        if rising_edge(clk) then
          if rst = '1' or s_clr = '1' then
            first := true;
          elsif s_iv = '1' then
            if first or signed(s_v) > bv then bv := signed(s_v); end if;
            first := false;
          end if;
          smp_best <= std_logic_vector(bv);
        end if;
      end process;
    end generate;
    smp_done  <= dn_p;
    smp_n     <= n_fold;
  end generate;

  gsmptie : if not SMP_EN generate
    smp_empty <= '1';
    smp_valid <= '0';
    smp_v     <= (others => '0');
    smp_idx   <= (others => '0');
    smp_exp   <= (others => '0');
    smp_token <= (others => '0');
    smp_done  <= '0';
    smp_n     <= (others => '0');
  end generate;

  err_smp_ovf <= f_smp_ovf;

  obs_res_take <= v_taken(V_RES);
  obs_res_ea   <= v_exp_a;
  obs_res_eb   <= v_exp_b;

  obs_cmp_exp <= cmp_y_exp;
  obs_issue  <= job_issue;
  obs_unit   <= job_unit;
  obs_opcode <= job_opcode;
  obs_step   <= job_step;
  obs_dst    <= job_dst;
  obs_cmp    <= cmp_valid;

  f_lost <= f_lost_a or f_lost_b or f_lost_c;
  err_lost_beat <= f_lost;
  err_gate_drop <= f_gate;
  err_unit_stub <= f_stub;
  err_e_coll    <= f_ecoll;

end architecture;
