-- sim/tb_llama_top.vhd
-- THE INTEGRATION BENCH.  NTOK tokens of one sequence, N transformer blocks
-- each, through `rtl/llama_top.vhd`, run several times with different
-- handshake timings and compared against itself.
--
-- =====================================================================
-- WHAT THIS BENCH CAN CHECK, AND WHAT IT DELIBERATELY DOES NOT CLAIM
-- =====================================================================
-- THERE IS NO BLOCK-LEVEL ORACLE AND THIS BENCH DOES NOT PRETEND OTHERWISE.
-- An independent C reference for a whole transformer block would have to
-- model Gated DeltaNet, gated attention, rmsnorm, swiglu and the BFP
-- exponent discipline all at once, and two of those five have no RTL to
-- compare against -- attention's lane array is a pricing skeleton, and the
-- norm and swiglu D-vec engines do not exist.  A "reference" written today
-- would be a reference for the STUBS.  That is worth nothing and is worse
-- than nothing, because it would look like coverage.
--
-- So this bench checks the properties that do not need one, and those are the
-- integration properties anyway:
--
--   P1  THE SCHEDULE.  Every issue is compared against the plan, step by
--       step: opcode, unit, source region, destination region, element
--       count.  The token must end after exactly `n_steps(SHAPE)` steps.
--       This needs no arithmetic reference at all and it is the property that
--       says the block loop ran.
--
--   P2  THE RESIDUAL STREAM IS BIT-IDENTICAL UNDER PRODUCER SKEW.  The token
--       is run `NRUNS` times with a different descriptor-memory latency each
--       time, which moves every handshake in the machine relative to every
--       other one without changing one bit of input data.  Region R_X is
--       dumped after each run and compared, element by element, against run
--       0.  A single dropped beat, stale latch or lost completion anywhere
--       shows up here as a differing element.  This is the shape
--       `sim/tb_gdn_block.vhd` uses, which has found real defects three
--       times.
--
--   P3  NO SEAM FAULT FIRED.  `err_gate_drop` (the region lock refused a
--       write), `err_e_coll` (a collective was issued at NCARDS=1) and the
--       lock's own `viol` must all stay low, and `err` from the walker must
--       stay low.  These are silent in the arithmetic: a dropped write leaves
--       the previous value in place, which is a plausible number.
--
--   P4  THE RESIDUAL ACTUALLY MOVED.  A machine that sequenced 64 steps and
--       wrote nothing would pass P1, P2 and P3.  R_X after the token must
--       differ from R_X before it.
--
--   P5  THE STUB IS ANNOUNCED, OR THE STUB IS GONE.  With `C_REAL` false and
--       an attention block in the schedule, `err_unit_stub` MUST be set at
--       the end: a stub marker that stops working is worse than the stub.
--       With `C_REAL` true it MUST be clear, because a marker that stays set
--       is indistinguishable from a marker nobody cleared and would make
--       every later run unreadable.
--
-- =====================================================================
-- THE KV SEAM, AND WHAT A MULTI-TOKEN RUN ADDS (added 2026-08-29)
-- =====================================================================
-- Until today this file ran ONE token per reset.  Every attention job it has
-- ever issued therefore ran at `cur_pos = 0`, where `attn_block` takes its
-- bypass path and NEVER READS THE KV CACHE.  That is the whole reason neither
-- of the two real defects TRACK C-ORACLE found in `attn_block` was visible
-- here, and it is why a green run of this bench said nothing at all about the
-- cache.  `rtl/llama_top.vhd` also left `attn_block`'s four seam handshakes
-- open, so the block was talking to a memory that can never refuse.
--
-- With `KV_AXI` and `NTOK > 1` the cache is `rtl/attn_kv_axi.vhd`, it leaves
-- the top level over three AXI masters, and this file models them.  Six more
-- properties, and each says what it can see:
--
--   P7  WRITE PLACEMENT.  Every byte the write master commits is decoded to
--       a (region, layer, head, position) by THIS FILE'S OWN evaluation of C
--       spec 2.2's address equation, and must land at the position the DUT
--       says it is at and the layer this file counted independently.  Two
--       masters agreeing on a WRONG address produce a perfect answer, which
--       is why the equation is written twice and not shared.
--
--   P8  READ PLACEMENT.  Every byte fetched lies inside a KV region (or in
--       the at-most-one-beat of alignment padding at either end), and every
--       record from an earlier position that it touches belongs to the layer
--       in flight.
--
--   P9  READ COVERAGE.  After token t, the records this file saw FULLY read
--       are exactly {every region, every head, every layer} x {0..t-1}.  Not
--       fewer -- the sweep is [cur_pos, 0, 1, ... cur_pos-1] and every
--       earlier position is in it.  Not more -- the readable bound is
--       `pos < cur_pos`, because the record AT cur_pos is the one this job
--       is writing through a different master.
--
--   P10 THE SERVED BYTES.  Every byte handed to the cache for a record from
--       an earlier position equals the byte that record was written with,
--       and no byte of a record that was never written is ever served.
--
--   P11 C SPEC 2.7 AT THE INTEGRATION LEVEL.  At the instant subsystem C
--       reports a completion, this token's own records must be IN MEMORY,
--       not merely accepted on W.  The write slave holds accepted beats and
--       commits them at BVALID, which is what AXI promises; a slave that
--       committed at W would make this untestable.  See MUT_KV_NO_BRESP.
--
--   P12 THE SEQUENCE IS A SEQUENCE.  The same embedding is preloaded for
--       every token, so a machine with no cross-token state would produce a
--       bit-identical R_X every time.  It must not.
--
-- AND WHAT NONE OF THEM SAY.  There is still no value oracle for a token, so
-- nothing here says the numbers are attention -- that claim belongs to
-- `ref/attn_block_seq_vec.c` through `sim/tb_attn_kv_seam.vhd`, at the BLOCK
-- level.  P12 in particular says only that SOMETHING crossed the token
-- boundary: subsystem B's recurrent state is a second cross-token channel and
-- P12 cannot separate it from the cache.  MUT_KV_ZERO is the control for
-- that and its result is in the mutation table.
--
-- THE SHAPE IS FORCED, and it is not the shape any earlier landmark in this
-- file was measured at.  `attn_kv_axi` needs CM_W = 8, a 16-byte record
-- granule (KV_BLOCK >= 16) and N_KVH >= 2; `attn_block` needs an even
-- power-of-two HEAD_DIM, HEAD_DIM/KV_BLOCK >= 2 and a GQA group >= 2.  The
-- smallest shape satisfying all six is ATTN_HD = 64, KV_BLOCK = 16,
-- N_ROT = 16, which `mk_shape_scaled` had to learn.  It quadruples att_q,
-- att_qg and att_kv, so R_X and every hash differ from the ATTN_HD 16 and 32
-- landmarks and the three are not comparable.
--
-- =====================================================================
-- THE DEFAULT IS 4 BLOCKS WITH NORM_ANCHOR ON, AND NEITHER HALF OF THAT IS
-- AN ARBITRARY CHOICE.  READ THIS.
-- =====================================================================
-- Measured 2026-08-28 with the corrected D-vec exponents (see the S_DONE
-- comment in rtl/llama_top.vhd), real A and real B, attn_interval 4,
-- NRUNS = 1.  P6's counter is CUMULATIVE across runs and is never reset, so
-- a count is only comparable against another count at the same NRUNS -- an
-- earlier revision of this header quoted a 32-block figure of 46, which was
-- the same 23 counted twice at NRUNS = 2:
--
--     BLOCKS   NORM_ANCHOR=false   NORM_ANCHOR=true   NORM_REAL=true
--         4         5   red              0   green        6   red
--         8        12   red              0   green       14   red
--        16        27   red              3   red         28   red
--        32        56   red              8   red         59   red
--
-- THE THIRD COLUMN IS THE REAL `rmsnorm_rs`, MEASURED 2026-08-28, AND IT IS
-- THE WORST OF THE THREE.  Read this before assuming the probe is standing in
-- for something better than itself.  The unit's exponent bookkeeping is
-- exactly the scale-free behaviour the probe models -- it publishes o_exp 13
-- or 14 for input exponents of 3, 10, -1, -5, -6 and -7 alike -- but the unit
-- also has a HARD 19-octave INPUT MAGNITUDE window, rms(x_real) in
-- [2^-6, 2^12], with a SILENT all-zeros rail above it, measured independently
-- in docs/debugging/2026-08-26_rmsnorm-magnitude-window.md.  The residual
-- stream leaves that window during the SECOND block (log2 rms 3.20, 3.36,
-- then 15.10 and stuck), and from the third norm onward every output element
-- is zero: R_XN is a zero vector, ER is zero, the stream freezes.  The probe
-- folds the magnitude in unbounded integer arithmetic and so has no window,
-- which is precisely the idealisation.  See PART 5 of
-- docs/debugging/2026-08-28_llama-top-first-seams.md.
--
-- =====================================================================
-- CORRECTED 2026-08-28, SAME DAY: THAT WHOLE TABLE IS A MEASUREMENT OF THE
-- STIMULUS.  READ THIS BEFORE QUOTING IT.
-- =====================================================================
-- Every count above was taken with `wword`, the arithmetic weight image.  Its
-- rms ROW NORM is 2**4.87 over the 297 A jobs of a 32-block token; the real
-- Qwen3.5-9B weights, packed into this same geometry, are 2**-0.03 (every
-- tensor kind, every layer, 0.52 to 1.57).  A matvec multiplies the
-- activation magnitude by its row norm, so the synthetic image ALONE pushes
-- the stream up about five octaves per matvec.  Measured with the real
-- weights served through the `W_IMAGE` generic below, NRUNS = 1,
-- attn_interval 4, real A and real B:
--
--     BLOCKS                             1   2   4   8  16  32
--     NORM_REAL true,  REAL weights      0   0   0   0   0   0   <-- PASS
--     NORM_REAL true,  synthetic         0   2   6  14  28  59
--     no anchor,       REAL weights      0   1   3   9  23  51
--     no anchor,       synthetic         1   2   5  12  27  56
--
-- log2 rms of the norm's INPUT, at norms 0, 8, 16, 24, 32, 40, 48, 56, 64:
--
--     NORM_REAL + real   3.20  3.72  4.10  4.33  4.62  5.07  5.22  5.28  5.24
--     NORM_REAL + synth  3.20 15.10 15.10 15.10 15.10 15.10 15.10 15.10 15.10
--     no norm   + real   3.20 51.07  808  1.3e4 2.6e4 2.6e4 2.6e4 2.6e4 2.6e4
--     no norm   + synth  3.20  389  6495 2.6e4 2.6e4 2.6e4 2.6e4 2.6e4 2.6e4
--
-- The 15.10 column is the all-zeros rail, NOT a bounded stream: the machine
-- has stopped.  The 3.20 -> 5.24 row is the design working -- 65 DISTINCT
-- magnitudes over 65 norms, so the stream is still moving, and every value is
-- inside the unit's [2^-6, 2^12] window with ten octaves to spare.
--
-- So: `rmsnorm_rs` on the D-vec norm op DOES restore the activation scale,
-- PART 3's recommendation stands, and PART 5 measured the stimulus rather
-- than the design.  What is NOT withdrawn is the other half: with real
-- weights and NO real norm the stream still explodes (3.20 -> 25875 octaves
-- over 32 blocks), so the block loop really does have nothing else that
-- restores the scale.  See PART 6.
--
-- The DEFAULT stays synthetic, because the image is a 5 MB file generated
-- from an 18 GB GGUF that is not in this repository.
--
-- =====================================================================
-- THE REAL SUBSYSTEM C, `C_REAL`, MEASURED 2026-08-28.  NRUNS = 1.
-- =====================================================================
-- `rtl/attn_block.vhd` replaces the `-32768 + i` ramp.  It needs a shape with
-- `attn_head_dim = 16` (`-gATTN_HD=16`), for reasons in the generic below;
-- only the head SPLIT changes, so att_q, att_qg, att_kv and every descriptor
-- are identical at 16 and at 32 and the columns are directly comparable.
--
--     BLOCKS                          1   2   4   8  16  32
--     stub C, NORM_ANCHOR             0   0   0   0   3   8
--     REAL C, NORM_ANCHOR             0   0   0   0   3   8     <-- identical
--     stub C, unanchored              1   2   5  12  27  56
--     REAL C, unanchored              1   2   P4 fails from 4 blocks up
--
-- Swapping ten real units in for a ramp moves P6 by NOTHING, which is what it
-- should do: P6 measures the residual's SCALE, and defect 7's fix already had
-- the stub publishing its source region's exponent.  The unanchored path now
-- ends with R_X all zeros instead of ending wrong, because attn_block carries
-- `rmsnorm_rs` instances of its own for the QK-norm and therefore the same
-- 19-octave window.
--
-- EVERYTHING REAL -- A, B, C, the norm and the weights -- passes at EVERY
-- depth including 32, with the norm's input magnitude flat at log2 rms 3.20
-- to 3.34 across the whole token:
--
--     -gC_REAL=true -gATTN_HD=16 -gNORM_REAL=true -gNORM_ANCHOR=false
--     -gW_IMAGE=<real image>   ->  0 degenerate at 1/2/4/8/16/32, PASS,
--                                  R_X(0) = -14110 hash(R_X) = 52347 at 32
--
-- THAT 32-BLOCK LANDMARK MOVED ON 2026-08-29 AND THE MOVE IS THE FIX, NOT A
-- REGRESSION.  `BLOCKS=32 ATTN_INT=4` is EIGHT attention layers, and until
-- that day `rtl/attn_block.vhd`'s v_ref fold had no layer index, so all eight
-- shared one fold per KV head (defect C1).  With the fold given its missing
-- `LAYERS` dimension the same configuration reads
--
--                                  R_X(0) = -14035 hash(R_X) = 43861 at 32
--
-- and NOTHING ELSE about the run changes: still 491 descriptors, still 0
-- degenerate residuals, still PASS.  The two rows that have ONE attention
-- layer are byte-identical across the fix and are the control that says so:
-- `tb_llama_top_real` stays at `R_X(0) = -16339 hash 92903` and its committed
-- capture `tools/ref9b/golden/llama_top_real.txt` is unchanged record for
-- record.  A landmark without its configuration is unreadable; quote the
-- generic set with the number.  Full chain, including the R_Y value oracle
-- going 4 of 6 to 6 of 6, in docs/debugging/2026-08-29_c1-vref-layer.md.
--
-- AND NOTHING HERE SAYS THE BLOCK COMPUTES ATTENTION.  C spec 3.11's
-- `ref/attn_gated_fx.c` does not exist, so `sim/tb_attn_block.vhd` checks
-- seams and not values, and this bench checks the schedule and the scale.
-- See PART 7.
--
-- TWO THINGS FOLLOW, AND THE SECOND IS THE UNCOMFORTABLE ONE.
--
-- First, NO unanchored configuration passes, not even ONE block.  So the
-- gate cannot run this bench unanchored at any depth without being
-- permanently red, and a permanently red gate stops being read and then
-- hides the NEXT regression behind an expected failure.
--
-- Second, `NORM_ANCHOR` is a PROBE, not a property of the design.  It gives
-- the behavioural norm model rmsnorm's one scale property and nothing else.
-- Defaulting to it means THE GATE RUNS A CONFIGURATION THE HARDWARE DOES NOT
-- YET IMPLEMENT.  That is a real cost and it is accepted deliberately, on the
-- grounds that the alternative costs more.  What makes it honest is that the
-- unanchored column above is measured, is stated here, and is restated in the
-- PASS line, so a green run cannot be read as "the scales track".  It does
-- not track.  Nothing in the block loop restores the activation scale.
--
-- The trend is the finding, not the failure.
--
-- WHY, established 2026-08-28 and NOT the reason this header gave before.
-- The earlier text blamed subsystem B's fixed-scale stand-in inputs.  That
-- was a hypothesis, it was tested by sourcing B's activations from the real
-- regions, and it is WITHDRAWN: the count went 0/3/10/23 -> 3/5/11/24, i.e.
-- slightly WORSE.  The residual stream's own exponent falls linearly at
-- about 6.2 per residual step, 3 -> -387 over 32 blocks, in BOTH
-- configurations and in the FFN residual too, which contains no B at all.
--
-- The cause is that nothing in the block loop ever restores the activation
-- scale.  A matvec's output exponent is its source's, minus
-- (out_shift - w_exp), minus its own data-driven normalisation shift `ns`
-- (matvec_core.vhd:876, :932-934), so it only ever FALLS; the one unit that
-- would put it back is rmsnorm, which is scale-free by construction, and
-- rmsnorm here is a behavioural model that passes its input exponent
-- straight through.  Measured fall: 6.19 per residual step, 12.4 per block.
-- With `NORM_ANCHOR` -- a probe that gives the norm model rmsnorm's ONE scale
-- property and nothing else -- the stream exponent stays inside [-4, +8].
--
-- WITHDRAWN 2026-08-28: this header previously said the anchored count was 0
-- at 4, 8, 16 AND 32 blocks.  That measurement was taken with the swiglu
-- D-vec model publishing a FABRICATED exponent (`v_exp_a + 2`, the op index,
-- for a PRODUCT).  Correcting it to `v_exp_a + v_exp_b - MANT_W` moved the
-- anchored column to 0/0/3/8: the fabricated value had been masking roughly
-- half the FFN-side excursion.  So anchoring the norm ALONE does not suffice
-- at depth, and 8 blocks -- not 32 -- is the deepest anchored configuration
-- that passes.  All 8 remaining failures at 32 blocks are FFN residuals.
--
-- So: 8 blocks anchored is the largest configuration in which the numeric
-- behaviour is currently defensible.  The gate runs 4, one step inside it,
-- because the bench is in SLOW_TBS and 4 costs half the wall time for the
-- same verdict.  A green run of this bench at the default says nothing about
-- a 32-block token, anchored or otherwise.
-- See docs/debugging/2026-08-28_llama-top-first-seams.md, PARTS 3 and 4.
--
-- =====================================================================
-- WHY THE DESCRIPTOR MEMORY LATENCY IS THE SKEW AXIS
-- =====================================================================
-- Subsystem D prefetches: the next descriptor is fetched while the current
-- job runs.  A FAST memory gets the prefetch ahead of the units, which is the
-- configuration that makes defect class (a) reachable -- the next job's data
-- arriving while the current one is still being read.  A SLOW memory starves
-- the walker and exercises the held `start` instead.  One generic covers both
-- ends, and the two ends put the units at completely different phases
-- relative to the walker, which is what "producer skew" has to mean at this
-- level.  `sim/tb_seq_desc_fetch.vhd` uses the same axis for the same reason.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use ieee.math_real.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;
use work.llama_sched_pkg.all;
use work.seq_tbl_pkg;
use work.util_pkg.clog2;

entity tb_llama_top is
  generic(
    BLOCKS    : positive := 4;
    ATTN_INT  : positive := 4;
    -- The descriptor-memory latencies to sweep.  Run 0 is the reference.
    NRUNS     : positive := 4;
    -- The DEFAULT configuration is the most real one available: the real
    -- `matvec_int4`.  Set A_BEHAV true to bisect a failure to a side of the
    -- D-to-A seam.
    A_BEHAV   : boolean  := false;
    -- UNIT A's DRAIN ON THE REGION FILE'S GROUP WRITE PORT.  A pass-through
    -- to the generic of the same name in `rtl/llama_top.vhd`.  DEFAULT FALSE,
    -- so every landmark in this family is measured on the shipping drain and
    -- nothing in this file changes for any existing row (MEASURED, not
    -- assumed: with it false `wgmux` reduces to the wires llama_top had).
    -- `sim/tb_llama_top_wdrain.vhd` is the row that sets it true, and it
    -- carries `tb_llama_top_real`'s landmarks UNCHANGED, which is the whole
    -- point of it: the wide drain has to reproduce them, not re-derive them.
    A_DRAIN_WIDE : boolean := false;
    -- x direct (docs/2026-12-09_xdirect.md): passed to the DUT.  Rows that set it load a
    -- table generated with --x-keep --x-tap (FLG_X_TAP on the producers, FLG_X_KEEP on their
    -- consumers); with it false those flags are ignored and every A job copies.
    A_X_TAP : boolean := false;
    B_BEHAV   : boolean  := false;
    -- Where subsystem B's ACTIVATION inputs come from.  See the generic of
    -- the same name in `rtl/llama_top.vhd`.  false = the fixed-exponent
    -- stand-ins; true = the newest conv tap from R_QKV, alpha from R_ALPHA
    -- and beta from R_BETA, each with that region's captured exponent.
    B_SRC_REAL : boolean := false;
    -- A PROBE, and it DEFAULTS ON.  See the generic of the same name in
    -- `rtl/llama_top.vhd`, and the measured table at the head of this file
    -- for why the gate has no unanchored option at any depth.
    NORM_ANCHOR : boolean := true;
    -- THE REAL `rmsnorm_rs` ON THE D-VEC NORM OP.  See the generic of the
    -- same name in `rtl/llama_top.vhd`, and the third column of the measured
    -- table at the head of this file.  DEFAULT FALSE, and that is a MEASURED
    -- choice: the real unit emits an all-zero vector from the third norm
    -- onward, so it is worse at every depth than the probe and no better
    -- than having no norm at all.
    NORM_REAL   : boolean := false;
    -- ==================================================================
    -- THE REAL NORM GAIN.  A PASS-THROUGH AND NOTHING ELSE: see the generic
    -- of the same name in `rtl/llama_top.vhd` for what it is and, more
    -- importantly, what it is not.  Added 2026-08-29 by TRACK NORMW, which
    -- does NOT own this file -- it is one generic defaulting to "" and one
    -- line in the generic map below, and with it empty every landmark this
    -- bench publishes is unchanged (MEASURED, not assumed).  It is here
    -- because `llama_top`'s norm gain has no other way in: there is no port
    -- and no region for it.
    NORM_W_IMAGE : string := "";
    -- 2026-09-23 (plan Task 2): name the norm rows in REVERSE in the
    -- descriptors (`const_base`).  Paired with an image whose rows are stored
    -- in reverse it must reproduce the forward landmarks bit for bit; the
    -- old per-token counter fails it.  See sim/tb_llama_top_normrev.vhd.
    NORM_ROW_REV : boolean := false;
    -- 2026-09-23 (plan Task 2): the DUT reads each norm's gain row from HBM
    -- (`rtl/llama_top.vhd` NORM_HBM).  The bench places NORM_W_IMAGE's rows
    -- in its `bst_*` memory model at bst_const_base + NORM_OFF and gives the
    -- DUT NO image, so a pass cannot come from the elaboration-time tables.
    NORM_HBM : boolean := false;
    -- THE REAL SwiGLU ON THE D-VEC SWG OP.  A pass-through to the generic of
    -- the same name in rtl/llama_top.vhd (added 2026-09-19): true puts
    -- rtl/swiglu_mem.vhd on OP_VEC_SWG in place of the `g*u / 2**MANT_W`
    -- stand-in.  DEFAULT FALSE so every pinned landmark in this family is
    -- unchanged; sim/tb_llama_top_swg.vhd and sim:seamgate_swg elaborate it
    -- true.
    SWG_REAL    : boolean := false;
    -- LEVER L2, TRACK GSRWIDE.  `SWG_LANES` is swiglu_mem's own LANES and
    -- `SWG_WIDE` moves the `gsr` adapter's load and write-back onto the
    -- region file's LANES-wide group ports.  DEFAULT 1 / false, so every
    -- pinned landmark in this family is unchanged.
    -- `sim/tb_llama_top_swgw.vhd` is the row that sets them, and it carries
    -- `sim/tb_llama_top_swg.vhd`'s four landmarks UNCHANGED rather than
    -- re-deriving them: re-measuring a landmark from a run of the arm under
    -- test is a round trip against itself, which this project has on record
    -- passing for a wrong-but-consistent implementation (the `m7 mutant`).
    SWG_LANES   : positive := 1;
    SWG_WIDE    : boolean := false;
    -- THE NORM ON THE GROUP PORTS (plan 2026-12-02-jc-norm-wide).  `NORM_LANES` is
    -- llama_top's (rmsnorm_bf_mem's LANES, default 4 there and here) and `NORM_WIDE` moves
    -- the `gvr` adapter's load, write-back and HBM gain drain onto LANES-wide faces.
    -- Defaults are llama_top's, so a row that does not set them is the row it was.
    NORM_LANES  : positive := 4;
    NORM_WIDE   : boolean := false;
    -- llama_top's NORM_FUSE (2026-12-09, docs/2026-12-09_norm-fuse.md): the norm's sum of
    -- squares at load time.  Default false, so a row that does not set it is the row it was.
    NORM_FUSE   : boolean := false;
    -- STIM_FATAL (2026-12-09, docs/2026-12-09_norm-fuse.md): false counts the two STIMULUS
    -- properties -- degenerate residuals (an operand exponent gap over MANT_W-2) and P12b (a KV
    -- record byte-identical to the previous position's) -- and reports them as notes instead
    -- of failing the run on them.  ONLY for rows whose verdict is an RX_REF equality between
    -- two arms of the same stimulus (the norm fuse TP rows): the TP half shape with the real
    -- norm and the arithmetic weight image trips both in BOTH arms (MEASURED 2026-12-09 on the
    -- levers-off tree: 24 degenerate residuals and 16 P12b records), which is the stimulus,
    -- identical on each side of the comparison, not the lever.  Default true.
    STIM_FATAL  : boolean := true;
    -- The `bst_*` slave's read latency, AR accept to first R beat, PIPELINED (up to four
    -- ARs in flight).  0 is the original slave, statement for statement.  A nonzero value
    -- moves cycles, never values, so a row that sets it carries its parent's landmarks.
    BST_RD_LAT  : natural := 0;
    -- ==================================================================
    -- SUBSYSTEM B'S RECURRENT STATE, TIERED.  See `B_STATE_AXI` in
    -- rtl/llama_top.vhd.  false keeps `stmem`/`semem`, every layer on chip.
    -- true replaces both with `gdn_state_store` over the `bst_*` master,
    -- which this file then models with a STORING AXI3 slave below.
    --
    -- THE FLAT ARM IS THE ORACLE, and that is why this needs no new numbers.
    -- `stmem` initialises to zero and zero is the correct initial recurrent
    -- state, so with a slave that starts zeroed the two arms begin
    -- identically and must compute identically.  The landmarks below are
    -- therefore NOT re-derived for the tiered arm: the rows that set this
    -- true carry the SAME EXP_* values as their flat siblings.
    B_STATE_AXI : boolean := false;
    -- LEVER H (plan 2026-11-23-b-lanes-nwide Task 10): llama_top's B_NB_ENG, gdn_block's
    -- head engines and gdn_state_store's banks.  Needs B_STATE_AXI.  1 is today's B.
    B_NB_ENG    : positive := 1;
    -- LEVER W (plan 2026-11-23-b-lanes-nwide Task 15): llama_top's B_CLK_SPLIT, B on three
    -- clocks (rtl/gdn_bsplit.vhd).  `clk` stays clk_core (CLK_HALF, a constant); `b_aclk`
    -- and `b_bclk` are generated from ACLK_HALF and BCLK_HALF by their own statements, both
    -- rising at time 0 (bclk BCLK_OFF later), and only when B_CLK_SPLIT is true.  Under the
    -- split the state-store slave `bst_slave` runs on `b_aclk`, so its latencies count aclk
    -- cycles (R30).
    B_CLK_SPLIT : boolean := false;
    -- N1 (plan 2026-12-02-jc-n1-levers): llama_top's B_GRP_WIDE (needs B_CLK_SPLIT and
    -- B_SRC_REAL) and C_GRP_WIDE (needs C_REAL).  Cycles move, values do not: a row that sets
    -- either carries its parent's landmarks.
    B_GRP_WIDE  : boolean := false;
    C_GRP_WIDE  : boolean := false;
    -- N2 (plan 2026-12-02-jc-n2-b-movers): llama_top's B_BG_MOVE (needs B_CLK_SPLIT).  Values
    -- do not move.  BST_JIT > 0 (B_CLK_SPLIT and BST_RD_LAT > 0 only): the split slave
    -- stalls ARREADY, R beats, AWREADY and WREADY one cycle in four each, adds 0..BST_JIT
    -- cycles to each read burst's latency (in order), and holds each write burst's BRESP
    -- 0..2*BST_JIT cycles (writes serialised): cycles move, never values.  BG_EXP_FAST >= 0:
    -- the number of B jobs (run 0, tokens 1..NTOK-1) that must beat the same ordinal's token-0
    -- job by at least BG_SHED_MIN core cycles (the store LOAD a prefetch hit no longer
    -- waits for); -1 = no check.
    B_BG_MOVE   : boolean := false;
    BST_JIT     : natural := 0;
    BG_EXP_FAST : integer := -1;
    BG_SHED_MIN : natural := 0;
    ACLK_HALF   : time    := 0.5 ns;
    BCLK_HALF   : time    := 0.5 ns;
    BCLK_OFF    : time    := 0 ns;
    -- llama_top's B_RECUR_LANES and B_NWIDE, passed through (defaults are llama_top's, so a
    -- row that does not set them is the row it was).
    B_RECUR_LANES : positive := 4;
    B_NWIDE       : boolean  := true;
    -- RST_PULSE_AT (P13, Review Focus 5).  0: every run is preceded by the 10-cycle `rst`.
    -- n > 0: runs 1 .. NRUNS-1 are preceded instead by a ONE-cycle `rst` (and `tb_reset`),
    -- sampled by the DUT on the (n+1)th `clk` edge after the edge that took the previous
    -- run's last `tok_ack` (B idle).  Run 0 keeps the 10 cycles.  A one-cycle clk_core reset
    -- is shorter than gdn_bsplit's bclk/aclk synchronisers' delay, which is the case its
    -- stretched resets exist for.
    RST_PULSE_AT : natural := 0;
    -- NEWSEQ (plan 2026-11-23-b-lanes-nwide Task 15 ruling round): runs 1 .. NRUNS-1 start a
    -- NEW SEQUENCE without a reset: one cycle of the DUT's `seq_rst` (and the bench's own
    -- `tb_reset`), no `rst`.  So nothing but `seq_rst` returns the DUT to position 0, and the
    -- per-sequence state it alone clears (b_seq_rst into gdn_exp_capture) is exercised.
    -- Takes precedence over RST_PULSE_AT.  Run 0 keeps the 10-cycle reset.
    NEWSEQ : boolean := false;
    -- ==================================================================
    -- THE MODEL'S GDN CONSTANTS FROM HBM, 2026-09-18.  See `B_CONST_HBM` in
    -- rtl/llama_top.vhd and docs/2026-09-18_b-constants-path.md.  With it
    -- true the slave below also models the `gdn_const` region, placed 4 KiB
    -- aligned AFTER the state layers, and initialises it from B_CONST_IMAGE:
    -- `tools/pack_gdn_consts.py --hex`, one 4-hex-digit int16 word per line,
    -- word 0 first, every layer back to back.  THE FLAT ARM IS NOT AN ORACLE
    -- FOR THIS ONE: it has no path for these constants at all, so the rows
    -- that set this true are judged by `tools/ref9b/gdn_oracle.py --b-const`
    -- on their capture, never by the EXP_* landmarks.  Both default off and
    -- with them off nothing here changes (the slave's memory is not even
    -- enlarged), so every published number stands.
    B_CONST_HBM   : boolean := false;
    B_CONST_IMAGE : string  := "";
    -- ==================================================================
    -- THE REAL QK-NORM GAINS.  A PASS-THROUGH AND NOTHING ELSE, exactly as
    -- NORM_W_IMAGE above: see `C_QKN_IMAGE` in rtl/llama_top.vhd.  Added
    -- 2026-09-18 by TRACK F, which does not own this file.  Empty, nothing
    -- here changes and every landmark stands (MEASURED).
    C_QKN_IMAGE   : string  := "";
    -- ==================================================================
    -- REAL WEIGHTS FOR SUBSYSTEM A.  Path to a memory image emitted by
    -- `tools/gen_llama_top_weights.py`; "" (the DEFAULT) keeps the synthetic
    -- `wword` and every published number unchanged.
    --
    -- WHY IT EXISTS.  `wword` is an arithmetic weight image: uniform INT4
    -- nibbles against per-block scales masked into [16384, 32767].  Its rms
    -- ROW NORM is about 2**4.8, and a trained matrix's is about 2**0
    -- (measured over Qwen3.5-9B: every tensor kind, every layer, 0.52 to
    -- 1.57).  A matvec multiplies the activation magnitude by its row norm,
    -- so the synthetic image drives the residual stream up about five octaves
    -- PER MATVEC, and every magnitude conclusion drawn from it is a
    -- conclusion about the stimulus.  See PART 6 of
    -- docs/debugging/2026-08-28_llama-top-first-seams.md.
    --
    -- THE IMAGE MUST MATCH `BLOCKS` AND `ATTN_INT`.  It is indexed by STEP,
    -- and the step sequence is a function of both.  The bench checks the line
    -- count and REFUSES a mismatched image rather than serving a shifted one.
    W_IMAGE   : string   := "";
    -- THE REAL SUBSYSTEM C.  See the generic of the same name in
    -- `rtl/llama_top.vhd`.  DEFAULT FALSE, and the default path is
    -- bit-identical with it false.  It cannot be set on its own: the real
    -- `attn_block` refuses to elaborate at ATTN_HD = 32, so a C_REAL run
    -- needs `-gATTN_HD=16` as well, and every number it produces is at a
    -- DIFFERENT SHAPE from every published landmark in this file.
    C_REAL    : boolean  := false;
    -- The attention head dim of the scaled shape.  32 is `mk_shape_scaled`'s
    -- own default and every published number here is at it.  16 is the only
    -- other value the real C accepts, and it changes att_q, att_qg and att_kv
    -- and therefore R_X.
    ATTN_HD   : positive := 32;
    -- Subsystem C's cache geometry.  Defaults are `rtl/llama_top.vhd`'s own.
    KV_BLOCK  : positive := 4;
    N_ROT     : positive := 8;
    MAXPOS    : positive := 4;
    -- ==================================================================
    -- THE MULTI-TOKEN SEQUENCE, AND THE REAL KV CACHE.
    --
    -- NTOK = 1 is what this bench has always run, and every landmark above
    -- is at it.  A "run" was a RESET followed by one token, so `cur_pos` was
    -- 0 for every attention job that has ever executed here and the cache
    -- READ PATH NEVER RAN: `attn_block` bypasses at position 0.  That is
    -- exactly why neither of the two real defects TRACK C-ORACLE found in
    -- `attn_block` was visible to this bench.
    --
    -- NTOK > 1 makes a run a reset followed by NTOK `go`/`tok_done`
    -- handshakes, with the DUT's own `tok_pos` advancing across them.  Token
    -- t therefore attends over the records tokens 0..t-1 wrote.
    NTOK      : positive := 1;
    -- `rtl/attn_kv_axi.vhd` instead of the behavioural KV memory.  See the
    -- generic of the same name in `rtl/llama_top.vhd` for the three-way
    -- geometry constraint: it needs ATTN_HD = 64, KV_BLOCK = 16, N_ROT = 16.
    KV_AXI    : boolean  := false;
    KV_RD_LAT : natural  := 100;  -- AR accepted -> first beat, cycles
    KV_WR_LAT : natural  := 12;   -- WLAST -> BVALID, cycles
    KV_AW_LAT : natural  := 0;    -- cycles the write slave refuses AWVALID
    KV_STALL  : natural  := 5;    -- 0 = never stall; else 1-in-STALL gaps
    -- Mutation hooks for the SEAM AT THE INTEGRATION LEVEL.  Every one is
    -- false in the shipping bench.  They live here rather than in a scratch
    -- copy of the RTL because what they break is a property of llama_top and
    -- attn_kv_axi TOGETHER and of nothing in either.
    MUT_KV_STALE    : boolean := false;  -- serve the previous position's bytes
    MUT_KV_DROP_REC : boolean := false;  -- drop one record's write burst
    MUT_KV_ZERO     : boolean := false;  -- read slaves return zeros
    -- RESET THE DUT BETWEEN TOKENS, so every token runs at cur_pos 0 again.
    -- That is EXACTLY what this bench did before NTOK existed, and it is the
    -- most valuable mutation in the table: a bench that cannot tell an
    -- N-token sequence from N one-token runs has not tested a sequence.
    MUT_TOK_RESET   : boolean := false;
    -- The token index enters the embedding, so each position writes a
    -- DIFFERENT KV record.  See the `embed` function for the measurement
    -- that forced this on.
    EMBED_VARY      : boolean := true;
    MUT_KV_NO_BRESP : boolean := false;  -- commit at W, not at BVALID
    MAXCYC    : natural  := 4000000;
    -- ==================================================================
    -- THE SEAM CAPTURE.  "" (the DEFAULT) captures nothing and costs nothing.
    --
    -- A path name turns run 0 into a producer of the LINE-ORIENTED TEXT that
    -- `tools/ref9b/capture_to_r9bs.py` parses, one record per seam per token:
    --
    --     SEAM <name> <tok> <layer> bfp16 <exp> <n>
    --     <mantissa> ...
    --
    -- The names are `tools/ref9b/seam_map.py`'s RTL seam names, and they are
    -- DERIVED FROM THE PLAN, not typed in: `seam_of` walks the same block
    -- structure `llama_sched_pkg.build_plan` emits, so a change to the
    -- schedule moves both together or neither.
    --
    -- THE EXPONENT IS THE ONE THE REGION LOCK CAPTURED (`obs_cmp_exp` at
    -- `obs_cmp`), and the convention is `value = mant * 2^-exp`, which is
    -- `rtl/seq_vec_res.vhd:11`'s and `ref/fx.h:88`'s and
    -- `tools/pack_int4.py`'s.  Getting that sign backwards produces a stream
    -- that is wrong by 2^(2*exp) and looks structurally perfect.
    --
    -- ONLY RUN 0 IS CAPTURED.  `r9bs.index` keys a record by (name, token)
    -- and REFUSES a duplicate, so a second run at the same token indices
    -- would make the file unreadable rather than merely larger.
    CAPTURE   : string   := "";
    -- ==================================================================
    -- THE LOGITS SEAM, AND WHY IT NEEDED A SEPARATE ROUTE OUT OF THIS FILE.
    --
    -- Every other seam the capture emits is read out of the REGION FILE:
    -- `emit` snapshots `PLAN(stp).dst` at the job's completion.  The lm_head
    -- job has no destination region -- `seq_tbl_pkg`/`llama_sched_pkg` issue
    -- it with `dst = R_NONE` and `FLG_TO_SMP`, which
    -- `rtl/seq_desc_fetch.vhd:495,504` check two-sidedly -- so the capture's
    -- own guard `if dstr /= R_NONE` skipped it, and `LOGITS`, the one seam
    -- that decides which token comes out, was the one seam ABSENT FROM THE
    -- CAPTURE ENTIRELY.  Not modelled on either side, and no comparison could
    -- notice, because a seam absent from both streams is simply not walked.
    --
    -- With SMP_EN the result leaves through `rtl/llama_top.vhd`'s FLG_TO_SMP
    -- route: raw s32 rows, one per cycle, on `smp_valid`/`smp_v`/`smp_idx`
    -- with ONE `smp_exp` for the whole token, into `rtl/sampler_stream.vhd`.
    -- So the capture collects that STREAM instead of snapshotting a region,
    -- and emits two records per token:
    --
    --     SEAM LOGITS <tok> <layer> s32 <smp_exp> <n>
    --     SEAM TOKEN  <tok> <layer> s32 0 1
    --
    -- `s32` because the payload is raw `out_mode`: a sign-extended 32-bit
    -- accumulator (`rtl/matvec_core.vhd`), which is exactly what the sampler
    -- reads.  Recording it as bfp16 would right-shift it by the normalising
    -- `ns` first, and an argmax must not be compared through a quantisation
    -- the design does not perform.
    --
    -- DEFAULT FALSE, so every landmark measured before this generic existed is
    -- unchanged: with it false `gsmptie` ties the ports off, this process
    -- emits nothing, and the record count is what it was.
    SMP_EN    : boolean  := false;
    -- THE FIFO DEPTH IS A PROPERTY OF THIS SHAPE'S RATE, NOT OF THE DESIGN.
    -- `rtl/llama_top.vhd` defaults SMP_FIFO to 8 and its own note says why
    -- that is margin rather than a measured requirement: at the FK33 geometry
    -- A produces 48 rows per 128 cycles = 0.375 logits/cycle against the
    -- sampler's 1/cycle, so nothing queues.  At THIS shape A produces
    -- A_ROWS_IF = 4 rows every ceil(n_cols/BLK) = 2 cycles and the serialiser
    -- retires one lane per cycle, so the backlog grows by one beat for every
    -- two produced.  MEASURED at depth 8 on the `real` configuration: the
    -- FIFO overflowed twice, and `y_we` has no ready, so two beats -- eight
    -- logits -- were LOST and the captured LOGITS record carried four zeros
    -- at indices 100..103 where a beat should have been.
    --
    -- So the bench buys MORE than the whole job's worth of beats: 64 beats
    -- hold A_ROWS_IF * 64 = 256 rows against this shape's 128-row vocabulary
    -- shard, so the producer runs out before the FIFO can and overflow is
    -- structurally impossible rather than merely unobserved.  That keeps a
    -- rate artefact of a small shape from being read as a design defect.  It is deliberately NOT
    -- a claim that the card needs this depth; `sim/tb_llama_top_smp.vhd`
    -- row M10 is the measurement that says the card's peak occupancy is one.
    SMP_FIFO  : positive := 64;
    -- ==================================================================
    -- THE VALUE GATE.  READ THIS BEFORE ADDING A ROW TO sim/regress.sh.
    --
    -- WHY IT EXISTS.  Until 2026-08-29 the `fail` sum below was built from
    -- STRUCTURAL fault counters only -- schedule mismatches, skew differences
    -- across latency points, degenerate residuals, KV placement faults.  The
    -- numbers the machine computed were PRINTED, in the PASS line, and
    -- compared against nothing.  So the whole family's gate was
    -- self-consistency, and A DETERMINISTIC DEFECT IS CONSISTENT WITH ITSELF.
    --
    -- MEASURED, and this is the reason the generics below are here.  With
    -- `rtl/attn_block.vhd`'s `v_ref` fold reverted to defect C1 at all four
    -- of its index sites, `tb_llama_top_seq` printed
    --   OVERALL PASS 1 FAIL 0
    -- and with the fold collapsed to a SINGLE register shared across every
    -- layer AND every KV head -- strictly worse than C1 -- it printed
    --   OVERALL PASS 1 FAIL 0
    -- again.  Two runs, 299 s and 319 s.  See
    -- docs/debugging/2026-08-29_oi3b-top-level-value-gate.md and section 11
    -- of docs/debugging/2026-08-29_c-seam-layer-interleave.md.
    --
    -- WHAT THESE ARE AND WHAT THEY ARE NOT.  A landmark is a GOLDEN VALUE
    -- taken from a run of this design.  It is a change detector with a
    -- recorded reference point, NOT an independent model: it says "the
    -- numbers are what they were when a human last looked", never "the
    -- numbers are attention".  The independent oracles live one level down
    -- (`ref/attn_block_seq_vec.c` via `sim/tb_attn_kv_seam.vhd`) and in the
    -- CAPTURE path (`tools/ref9b/bisect_scaled.py`, 58 of 63 seams).  What a
    -- landmark DOES do, and what nothing here did before, is FAIL.
    --
    -- FOUR OF THEM, BECAUSE THEY HAVE DIFFERENT REACH.  Each is teeth-checked
    -- against a named mutation in the write-up; do not delete one as
    -- redundant without re-running that table.
    --
    --   EXP_X0     `results(0)(NTOK-1)(0)`.  The element-0 landmark this
    --              file's header has quoted since 2026-08-28.  Weakest of the
    --              four and kept for CONTINUITY with those notes.
    --   EXP_XSUM   `hash(R_X)`, the positional hash of the LAST token's
    --              residual, run 0.  The other half of the published pair.
    --   EXP_XALL   the same hash taken over EVERY token of run 0, not only
    --              the last.  A defect that moves token 1 and reconverges by
    --              the last token is invisible to EXP_XSUM and visible here.
    --   EXP_STEPH  a hash of every COMPLETION's captured exponent and write
    --              hash (`obs_cmp_exp`, `obs_wsum`), over the whole schedule.
    --              This is the one that reaches seams the residual cannot.
    --              MEASURED by TRACK CAPTURE: a `gdn_silu` truncation moves
    --              R_Y-0/1/2 and R_ER-0/1/2 and leaves `hash(R_X)` bit-
    --              identical, because R_ER sits at exp 16 while R_X.embed
    --              sits at exp 3 and the residual's alignment shift discards
    --              exactly the bits it moved.  EXP_X0, EXP_XSUM and EXP_XALL
    --              are ALL blind to that defect and EXP_STEPH is not.
    --
    -- THE SENTINELS ARE DELIBERATE.  `integer'low` and -1 mean "this run is
    -- not gated on values", and the run says so loudly in its PASS line
    -- rather than quietly.  Manual runs at shapes nobody has recorded a
    -- landmark for stay usable; a GATED row that leaves them unset is a row
    -- back in the state this block exists to end, and the NOTE is how the
    -- next reader finds that out.  -1 is a safe sentinel for the three
    -- hashes: they are `mod 100003` and can never be negative.
    --
    -- WHEN A LANDMARK LEGITIMATELY MOVES, and it will, the honest procedure
    -- is the one b75d7a1 used: say in the commit message WHY the numbers
    -- moved, and record the old and new values.  A landmark updated without
    -- an explanation is worth exactly as much as no landmark.
    EXP_X0    : integer  := integer'low;
    EXP_XSUM  : integer  := -1;
    EXP_XALL  : integer  := -1;
    EXP_STEPH : integer  := -1;
    -- Per-step exponents and per-region fingerprints.  Off by default: at 32
    -- blocks it is 490 lines and the regression runner reads every line.
    VERBOSE   : boolean  := false;
    -- ==================================================================
    -- THE MODELLED KV HBM'S GEOMETRY.  Generics, not constants, and the
    -- reason is a measured hard stop: with these fixed at 16 / 4064 / 8192
    -- the two regions are 4048 bytes apart, which holds TWO attention layers
    -- and not four, so `KV_AXI=true` at `BLOCKS=8 ATTN_INT=2` aborts
    -- elaboration at `rtl/llama_top.vhd:3409` with "the K and V KV regions
    -- overlap".  That is what stopped defect C1's magnitude being measured on
    -- the AXI path (see docs/debugging/2026-08-29_ry-oracle-and-er-exponent.md
    -- section 12).  The DEFAULTS are exactly the old constants, so every
    -- landmark measured before this generic existed is unchanged.
    --
    -- The bases stay deliberately awkward: 16 is 16-byte aligned and not 4 KB
    -- aligned, and 4064 straddles the 4 KB boundary, so the burst splitter is
    -- exercised.  Keep that property when overriding: pick a K base that is
    -- 16-byte but not 4 KB aligned, and a V base that straddles a 4 KB line.
    -- `rtl/llama_top.vhd` asserts the regions do not overlap and this bench
    -- asserts they fit inside KV_NB, so a bad triple aborts rather than
    -- aliasing.
    KV_K_BASE_G : natural := 16;
    KV_V_BASE_G : natural := 4064;
    KV_NB_G     : natural := 8192;
    -- ==================================================================
    -- THE KV BASES AS PORTS, 2026-09-20.  `rtl/llama_top.vhd` gained
    -- `kv_k_base`/`kv_v_base` input ports, defaulting to the compiled
    -- generics, because the compiled generic was the defect: on the card the
    -- seam drives them from the manifest (docs/debugging/2026-09-20_the-kv-
    -- cache-base-is-compiled-into-the-bitstream.md).  With this TRUE the
    -- DUT's C_K_BASE_CH/C_V_BASE_CH generics are handed DECOY values --
    -- two regions placed directly above the V region, inside neither of the
    -- regions this bench models -- and the REAL bases KV_K_BASE_G/KV_V_BASE_G
    -- go in through the ports.  Every KV check below is written against the
    -- bench's own bases, so a DUT that still took the base from its generic
    -- would write every record "inside neither region" (P7, note_beat) and
    -- fail P11 and the landmarks; that is mutant B of TRACK KVREG and it is
    -- exactly today's bug, at the engine side.  With this FALSE the ports
    -- are driven with the same values the generics carry, which is the same
    -- thing as leaving them at their defaults, so nothing else changes.
    KV_PORT_BASES : boolean := false;
    -- ==================================================================
    -- TP PHASE 1 (2026-12-03, plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md Task 10).
    --
    -- DTBL_FILE: the descriptor table comes from `tools/gen_layer_program.py --shape sim
    -- --token --stamp sched [--tp-emu] --d-table FILE` instead of `llama_sched_pkg
    -- .build_table`, and the plan P1 checks issues against is DECODED from that table
    -- (`plan_of_table`), so P1 then says "the machine ran this table", not "this table is
    -- the schedule".  DTBL_CHECK_PLAN (the control row): the decoded plan must equal
    -- `build_plan(SHAPE)` in every field and the table must equal `build_table(SHAPE)` word
    -- for word, which ties the generator's levers-off table to this bench's own.
    --
    -- TP_RES3 / TP_EMU: passed to the DUT.  With TP_RES3 the bench also folds `err_tp`
    -- into the verdict, shadows the TX tap and the RX observation, and at EVERY residual
    -- add's completion snapshots R_X (the output) and R_ER (y0), checks the TX shadow of
    -- that slot against R_ER and its exponent (the tap must carry exactly what the region
    -- file holds), and with TP_CAPTURE writes the add's operands as the design saw them
    -- (x = the previous R_X snapshot or the embedding, y0 = R_ER, y1 = the RX shadow) with
    -- its output, in ref/seq_vec_res3_vec.c's vector format, for `--check` to recompute
    -- (run 0 only).  TP_MIN_RES3: the number of three-operand adds run 0 must have seen.
    -- ==================================================================
    DTBL_FILE       : string  := "";
    DTBL_CHECK_PLAN : boolean := false;
    TP_RES3         : boolean := false;
    TP_EMU          : boolean := false;
    TP_CAPTURE      : string  := "";
    TP_MIN_RES3     : natural := 0;
    -- passed to the DUT's simulation-only TP race stimuli (sim/tb_llama_top_rxrace.vhd)
    TP_SIM_RX_LAG   : natural := 0;
    TP_SIM_REFILL   : boolean := false;
    -- ==================================================================
    -- TP PHASE 3 (plan docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 6).
    --
    -- WKEY_FILE: the RE-KEYED arithmetic weight image.  "" keeps `wword` per address (per
    -- STEP: llama_top's sim A address is A_MEM_BASE + step * A_JOB_STRIDE).  A key file from
    -- tools/gen_tp_wkey.py (one `key woff soff wmod smod` line per step) serves every A read the
    -- weights of (tensor, half, row) instead, so phase 1's program and the two phase 3 die
    -- programs, whose steps differ, read the SAME weights for the same tensor rows.
    -- RX_DUMP / RX_REF: one line per token of run 0, `id R_X(0) .. R_X(hidden-1)` (id =
    -- smp_token at tok_done, -1 without SMP_EN): DUMP writes it, REF compares it element for
    -- element (every difference counted into the verdict).
    -- TP_LINK: the DUT runs phase 3 through an rtl/tp_card_link.vhd INSIDE this bench (die
    -- TP_DIE, role = TP_DIE, LM row base TP_ROW_BASE), whose eight Aurora cores are this
    -- entity's `aur_*` ports; sim/tb_llama_top_pair3.vhd connects two of these benches
    -- through the channel model.  The bench shadows the wrapper's rxm writes as the third
    -- operand (the RX observation of phase 1), folds the wrapper's and the DUT's link errors
    -- and the residual-CRC divergence latch into the verdict, and expects only this die's
    -- logits (TP_ROW_BASE .. + vocab/2).  The wrapper is started once, after run 0's reset:
    -- the pair runs NRUNS = 1.
    -- RES_META_CHK (TP_LINK only): the residual CRC input metavalue check (see tpchk); false
    -- only as its attribution control (sim/mutate_tp1.sh part 3 row U1a).
    -- ==================================================================
    WKEY_FILE       : string  := "";
    RX_DUMP         : string  := "";
    RX_REF          : string  := "";
    TP_LINK         : boolean := false;
    TP_DIE          : natural := 0;
    TP_ROW_BASE     : natural := 0;
    TP_LINK_EPOCH   : natural := 90;
    TP_T_RTO        : natural := 1500;
    TP_T_FATAL      : natural := 2000000;
    RES_META_CHK    : boolean := true
  );
  port(
    -- TP_LINK: the wrapper's eight Aurora cores (core k on GT channel 2k).  Unused otherwise.
    aur_tx_clk    : in  std_logic_vector(7 downto 0) := (others => '0');
    aur_tx_tdata  : out std_logic_vector(8*64-1 downto 0);
    aur_tx_tlast  : out std_logic_vector(7 downto 0);
    aur_tx_tvalid : out std_logic_vector(7 downto 0);
    aur_tx_tready : in  std_logic_vector(7 downto 0) := (others => '0');
    aur_tx_up     : in  std_logic_vector(7 downto 0) := (others => '0');
    aur_rx_clk    : in  std_logic_vector(7 downto 0) := (others => '0');
    aur_rx_tdata  : in  std_logic_vector(8*64-1 downto 0) := (others => '0');
    aur_rx_tlast  : in  std_logic_vector(7 downto 0) := (others => '0');
    aur_rx_tvalid : in  std_logic_vector(7 downto 0) := (others => '0');
    aur_rx_up     : in  std_logic_vector(7 downto 0) := (others => '0');
    -- the bench's own clock and verdict, for a parent that composes two of these
    clk_o         : out std_logic;
    done_o        : out std_logic := '0';
    fail_o        : out natural := 0
  );
end entity;

architecture tb of tb_llama_top is

  constant SHAPE  : shape_t := mk_shape_scaled(BLOCKS, ATTN_INT, ATTN_HD);
  -- DTBL_FILE (TP phase 1): the table from the host generator, its plan decoded from it.
  impure function nstep_init return natural is
  begin
    if DTBL_FILE = "" then return n_steps(SHAPE); end if;
    return table_steps(DTBL_FILE);
  end function;
  impure function tbl_init return sched_tbl_t is
  begin
    if DTBL_FILE = "" then return build_table(SHAPE, NORM_ROW_REV); end if;
    return load_table(DTBL_FILE);
  end function;
  constant NSTEP  : natural := nstep_init;
  constant TBL    : sched_tbl_t := tbl_init;
  impure function plan_init return plan_t is
  begin
    if DTBL_FILE = "" then return build_plan(SHAPE); end if;
    return plan_of_table(TBL, NSTEP, SHAPE);
  end function;
  constant PLAN   : plan_t := plan_init;
  constant REGMAX : positive := region_max(SHAPE);
  -- the DUT's default VN_W (rtl/llama_top.vhd), for the TP tap port widths
  constant TB_GA_W : positive := maximum(13, clog2(REGMAX + 1)) - clog2(8);

  -- ======================================================================
  -- THE SEAM NAME OF A STEP.  Not a table typed out by hand: it walks the
  -- SAME block structure `llama_sched_pkg.build_plan` emits, in the same
  -- order, so the two cannot drift.
  --
  -- The names and their order are `tools/ref9b/seam_map.py`'s, and the
  -- correspondence is exact rather than approximate: a GDN block emits 16
  -- steps and seam_map lists 16 GDN seams in that order; an attention block
  -- emits 13 and seam_map lists 13.  The two disambiguating suffixes are
  -- seam_map's own -- `R_XN.ffn` and `R_ER.ffn` are the FFN half's uses of
  -- regions the block already used once.
  --
  -- WHERE THIS CAN PRODUCE A NAME seam_map DOES NOT KNOW.  seam_map fixes the
  -- attention interval at 4 (`ATTN_INT = 4`, `(il+1) mod 4 = 0`), because that
  -- is the real model's.  A bench configuration with `ATTN_INT = 2` puts an
  -- attention block at index 1, so this function emits `R_QG-1`, which is a
  -- GDN layer on the reference side and is NOT in seam_map.SEAMS.  That is a
  -- real limitation and it is why `capture_to_r9bs.py --check-names` exists:
  -- a name the map does not know is carried through and never compared, which
  -- is silent.  Run `--check-names` on every capture.
  function blk_seam(attn : boolean; k : natural) return string is
  begin
    if attn then
      case k is
        when 0 => return "R_XN";      when 1 => return "R_QG";
        when 2 => return "R_KIN";     when 3 => return "R_VIN";
        when 4 => return "R_Y";       when 5 => return "R_ER";
        when 6 => return "R_X.attn";  when 7 => return "R_XN.ffn";
        when 8 => return "R_G";       when 9 => return "R_U";
        when 10 => return "R_H";      when 11 => return "R_ER.ffn";
        when 12 => return "R_X";      when others => return "?";
      end case;
    else
      case k is
        when 0 => return "R_XN";      when 1 => return "R_QKV.q";
        when 2 => return "R_QKV.k";   when 3 => return "R_QKV.v";
        when 4 => return "R_Z";       when 5 => return "R_BETA";
        when 6 => return "R_ALPHA";   when 7 => return "R_Y";
        when 8 => return "R_ER";      when 9 => return "R_X.attn";
        when 10 => return "R_XN.ffn"; when 11 => return "R_G";
        when 12 => return "R_U";      when 13 => return "R_H";
        when 14 => return "R_ER.ffn"; when 15 => return "R_X";
        when others => return "?";
      end case;
    end if;
  end function;

  function seam_of(s : shape_t; step : natural) return string is
    variable n  : natural := 0;
    variable ns : natural;
  begin
    for b in 0 to s.blocks-1 loop
      if is_attn_block(s, b) then ns := NSTEP_ATTN_N1;
      else                        ns := NSTEP_GDN_N1; end if;
      if step < n + ns then
        return blk_seam(is_attn_block(s, b), step - n)
             & "-" & integer'image(b);
      end if;
      n := n + ns;
    end loop;
    -- The tail.  `R_XN.final` is the last norm; the step after it is the
    -- lm_head A job, whose destination is R_NONE, so there is NO region to
    -- read and `LOGITS` is the one seam of the reference this design cannot
    -- produce.  See D1 of docs/debugging/2026-08-29_9b-whole-model-reference.
    if step = n then return "R_XN.final"; end if;
    if step = n + 1 then return "LOGITS"; end if;
    return "END_TOKEN";
  end function;

  constant LANES  : positive := 8;
  constant MANT_W : positive := 16;
  constant EXP_W  : positive := 16;
  constant STEP_W : positive := 11;

  constant CLK_HALF   : time := 0.5 ns;
  constant CAP_SETTLE : time := 0.4 ns;   -- see the seam capture

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal b_aclk, b_bclk : std_logic := '0';
  signal tb_seq_rst : std_logic := '0';
  signal running : boolean := true;
  signal cyc : natural := 0;

  signal go, abort, tok_ack : std_logic := '0';
  signal tbl_len : unsigned(STEP_W-1 downto 0)
                 := to_unsigned(NSTEP, STEP_W);
  signal host_x_exp : signed(EXP_W-1 downto 0) := to_signed(3, EXP_W);
  signal rel_mask : std_logic_vector(NREGION-1 downto 0) := (others => '0');

  signal busy, tok_done, err : std_logic;
  signal err_code : std_logic_vector(3 downto 0);
  signal err_step, steps_done : unsigned(STEP_W-1 downto 0);

  signal d_raddr : unsigned(15 downto 0);
  signal d_ren, d_rvalid : std_logic := '0';
  signal d_rdata : std_logic_vector(63 downto 0) := (others => '0');

  signal hw_we : std_logic := '0';
  signal hw_reg : natural range 0 to NREGION-1 := 0;
  signal hw_addr : natural range 0 to REGMAX-1 := 0;
  signal hw_data : signed(MANT_W-1 downto 0) := (others => '0');
  -- THE HOST READ PORT HAS TWO CLIENTS AND ONE WIRE.  `rtl/llama_top.vhd`
  -- exposes exactly one `hr_reg`/`hr_addr`/`hr_data` (`:483-485`), the driver
  -- reads R_X through it between tokens, and the seam capture reads the
  -- destination region at every completion DURING a token.  Two processes
  -- driving one unresolved signal is an elaboration error, so each has its
  -- own pair and a mux picks between them.  They never overlap in time -- the
  -- driver reads only when no job is in flight -- but `cap_own` decides
  -- rather than the schedule, because a rule that depends on a timing
  -- coincidence is not a rule.
  signal dhr_reg  : natural range 0 to NREGION-1 := 0;
  signal dhr_addr : natural range 0 to REGMAX-1 := 0;
  signal chr_reg  : natural range 0 to NREGION-1 := 0;
  signal chr_addr : natural range 0 to REGMAX-1 := 0;
  signal cap_own  : std_logic := '0';
  signal hr_reg : natural range 0 to NREGION-1 := 0;
  signal hr_addr : natural range 0 to REGMAX-1 := 0;
  signal hr_data : signed(MANT_W-1 downto 0);

  signal obs_issue, obs_cmp : std_logic;
  signal obs_unit : unsigned(2 downto 0);
  signal obs_opcode : unsigned(3 downto 0);
  signal obs_step : unsigned(STEP_W-1 downto 0);
  signal obs_dst : unsigned(7 downto 0);

  signal err_lost_beat, err_gate_drop, err_unit_stub, err_e_coll : std_logic;

  -- ---- subsystem A's weight ports -------------------------------------
  signal m_arvalid, m_arready, m_rvalid, m_rready, m_rlast
       : std_logic_vector(A_NPORTS-1 downto 0) := (others => '0');
  signal m_araddr  : std_logic_vector(A_NPORTS*32-1 downto 0);
  signal m_arlen   : std_logic_vector(A_NPORTS*8-1 downto 0);
  signal m_arsize  : std_logic_vector(A_NPORTS*3-1 downto 0);
  signal m_arburst : std_logic_vector(A_NPORTS*2-1 downto 0);
  signal m_rdata   : std_logic_vector(A_NPORTS*128-1 downto 0)
                   := (others => '0');

  -- THE WEIGHT MEMORY IS A FUNCTION, NOT AN ARRAY.  The real 9B weights are
  -- 4.5 GB and the addresses this bench generates span megabytes, so the
  -- model answers every address arithmetically.  Ports 0..A_NPORTS-2 carry
  -- packed INT4 weight nibbles; the last port carries per-block scales, which
  -- the spec constrains to uint15 -- 32768 does not fit and a codebook entry
  -- of -128 is forbidden -- so that lane is masked into [16384, 32767].
  --
  -- WHAT THIS DOES AND DOES NOT ESTABLISH.  It does NOT establish that A
  -- computes the right dot product: that is `sim/run_matvec.sh`'s job, it has
  -- an independent C oracle and a packer, and it passes.  What it establishes
  -- is that the SEAM works -- that A is fed a coherent descriptor, that its
  -- un-refusable output is never dropped, that its one-cycle `done` is
  -- converted to the level D requires, and that all of that is invariant
  -- under handshake timing.  A synthetic weight image is sufficient for that
  -- and an incorrect packing would be caught by run_matvec.sh, not here.
  function wword(p : natural; idx : natural) return std_logic_vector is
    variable v : std_logic_vector(127 downto 0);
    variable x, i2 : natural;
  begin
    -- `idx` is reduced BEFORE the multiply.  It is a 24-bit word index and
    -- the bench addresses megabytes, so `idx*7919` overflows VHDL's 32-bit
    -- universal integer at 491 steps and aborts the run with
    -- "overflow detected" from inside this function -- which reads like a
    -- broken AXI slave and is arithmetic in the stimulus.
    i2 := idx mod 65536;
    if p = A_NPORTS-1 then
      for l in 0 to 7 loop
        x := 16384 + ((i2*13 + l*7 + 3) mod 16384);
        v(l*16+15 downto l*16) := std_logic_vector(to_unsigned(x, 16));
      end loop;
    else
      for b in 0 to 15 loop
        x := (i2*7919 + p*104729 + b*31 + 17) mod 251;
        v(b*8+7 downto b*8) := std_logic_vector(to_unsigned(x, 8));
      end loop;
    end if;
    return v;
  end function;
  -- ======================================================================
  -- THE REAL-WEIGHT MEMORY IMAGE.  Empty unless W_IMAGE names a file.
  --
  -- The two address constants are passed to the DUT rather than assumed, so
  -- the image's step stride and the top level's cannot drift apart.
  -- ======================================================================
  constant A_MEM_BASE_C   : natural := 16#100000#;
  constant A_JOB_STRIDE_C : natural := 16#8000#;
  constant A_SUB_BYTES    : natural := 4096;    -- port p is at base + p*4096
  -- Beats EMITTED per sub-region.  No job at this shape reads past beat 63:
  -- tiles*NB is at most 64 and the scale region needs 32 superwords.  The
  -- slave REFUSES a read past this rather than wrapping.
  constant A_WBEATS       : natural := 64;

  constant A_WWORDS : natural := NSTEP*A_NPORTS*A_WBEATS;

  type wimg_t is array (natural range <>) of std_logic_vector(127 downto 0);
  type wimg_p is access wimg_t;

  -- THE IMAGE LIVES ON THE HEAP, AND THAT IS NOT A STYLE CHOICE.  At 32 blocks
  -- it is 491*5*64 = 157,120 words of 128 bits, and GHDL stores one std_logic
  -- per byte, so the array is about 20 MB.  A function-local variable of that
  -- size is on the C stack and the run SEGFAULTS AT ELABORATION with no output
  -- at all -- which reads as a broken testbench and is a stack limit.  The
  -- `--max-stack-alloc=0` this project already passes does not cover it.
  -- A protected type with an access-type member allocates with `new`, so
  -- nothing large is ever on the stack.
  type wmem_t is protected
    procedure load(fn : string; nwords : natural);
    impure function get(i : natural) return std_logic_vector;
  end protected wmem_t;

  type wmem_t is protected body
    variable m : wimg_p := null;

    procedure load(fn : string; nwords : natural) is
      file     fh : text;
      variable ok : file_open_status;
      variable l  : line;
      variable v  : std_logic_vector(127 downto 0);
      variable i  : natural := 0;
    begin
      m := new wimg_t(0 to nwords-1);
      for k in m'range loop m(k) := (others => '0'); end loop;
      if fn = "" then return; end if;
      file_open(ok, fh, fn, read_mode);
      assert ok = open_ok
        report "tb_llama_top: cannot open the weight image " & fn
        severity failure;
      -- A SHORT OR LONG IMAGE IS A REFUSAL, NOT A TRUNCATION.  The array is
      -- indexed by STEP, so an image built for a different BLOCKS/ATTN_INT
      -- would serve every job the weights of some other job -- silently, and
      -- with a perfectly plausible result.
      while not endfile(fh) loop
        readline(fh, l);
        assert i < nwords
          report "tb_llama_top: the weight image " & fn & " is LONGER than "
               & "the " & integer'image(nwords) & " words this shape needs.  "
               & "It was built for a different BLOCKS or ATTN_INT."
          severity failure;
        hread(l, v);
        m(i) := v;
        i := i + 1;
      end loop;
      assert i = nwords
        report "tb_llama_top: the weight image " & fn & " has "
             & integer'image(i) & " words, this shape needs "
             & integer'image(nwords)
             & ".  It was built for a different BLOCKS or ATTN_INT."
        severity failure;
      file_close(fh);
    end procedure;

    impure function get(i : natural) return std_logic_vector is
    begin
      return m(i);
    end function;
  end protected body wmem_t;

  shared variable WMEM : wmem_t;

  impure function wmem_boot return boolean is
  begin
    WMEM.load(W_IMAGE, A_WWORDS);
    return true;
  end function;

  -- Elaboration order, not a process: the slaves may be read before any
  -- process has run.
  constant WMEM_READY : boolean := wmem_boot;

  -- ---- WKEY_FILE (TP phase 3): per step (tensor key, weight-beat offset, scale-beat offset)
  type wkey_rec is record
    key, woff, soff, wmod, smod : natural;
  end record;
  type wkey_arr is array (0 to NSTEP-1) of wkey_rec;
  impure function wkey_load return wkey_arr is
    file     fh : text;
    variable ok : file_open_status;
    variable l  : line;
    variable r  : wkey_arr := (others => (0, 0, 0, 0, 0));
    variable i  : natural := 0;
  begin
    if WKEY_FILE = "" then return r; end if;
    file_open(ok, fh, WKEY_FILE, read_mode);
    assert ok = open_ok report "tb_llama_top: cannot open WKEY_FILE " & WKEY_FILE
      severity failure;
    while not endfile(fh) loop
      readline(fh, l);
      assert i < NSTEP report "tb_llama_top: WKEY_FILE " & WKEY_FILE & " has more lines than "
        & "the table's " & integer'image(NSTEP) & " steps" severity failure;
      read(l, r(i).key); read(l, r(i).woff); read(l, r(i).soff);
      read(l, r(i).wmod); read(l, r(i).smod);
      i := i + 1;
    end loop;
    file_close(fh);
    assert i = NSTEP report "tb_llama_top: WKEY_FILE " & WKEY_FILE & " has "
      & integer'image(i) & " lines, the table " & integer'image(NSTEP) & " steps"
      severity failure;
    return r;
  end function;
  constant WKEY : wkey_arr := wkey_load;
  -- RX_REF: line k of the reference file
  impure function rx_ref_line(k : natural) return line is
    file     fh : text;
    variable ok : file_open_status;
    variable l  : line;
  begin
    file_open(ok, fh, RX_REF, read_mode);
    assert ok = open_ok report "tb_llama_top: cannot open RX_REF " & RX_REF severity failure;
    for i in 0 to k loop
      assert not endfile(fh) report "tb_llama_top: RX_REF " & RX_REF & " has no line for token "
        & integer'image(k) severity failure;
      readline(fh, l);
    end loop;
    file_close(fh);
    return l;
  end function;
  -- the re-keyed image: `wword`'s arithmetic with the tensor key in place of the step's
  -- address, and the beat counted from the TENSOR's first row
  function wwordk(p : natural; key : natural; beat : natural) return std_logic_vector is
    variable v : std_logic_vector(127 downto 0);
    variable x, b2 : natural;
  begin
    b2 := beat mod 65536;
    if p = A_NPORTS-1 then
      for l in 0 to 7 loop
        x := 16384 + ((b2*13 + l*7 + 3 + key*29) mod 16384);
        v(l*16+15 downto l*16) := std_logic_vector(to_unsigned(x, 16));
      end loop;
    else
      for b in 0 to 15 loop
        x := (b2*7919 + p*104729 + b*31 + 17 + key*7717) mod 251;
        v(b*8+7 downto b*8) := std_logic_vector(to_unsigned(x, 8));
      end loop;
    end if;
    return v;
  end function;

  -- ONE address decode for both memories, so a real run and a synthetic run
  -- cannot see different addresses.  `wword` is declared above and keeps its
  -- own comment about why it is a function.
  impure function wword_at(p : natural; addr : natural)
    return std_logic_vector is
    variable off, stp, rmn, sub, beat : natural;
  begin
    if W_IMAGE = "" and WKEY_FILE /= "" then
      assert addr >= A_MEM_BASE_C
        report "tb_llama_top: re-keyed weight read below A_MEM_BASE" severity failure;
      off  := addr - A_MEM_BASE_C;
      stp  := off / A_JOB_STRIDE_C;
      rmn  := off mod A_JOB_STRIDE_C;
      sub  := rmn / A_SUB_BYTES;
      beat := (rmn mod A_SUB_BYTES) / 16;
      assert addr >= A_MEM_BASE_C and stp < NSTEP and sub = p and WKEY(stp).key > 0
        report "tb_llama_top: re-keyed weight read outside an A step -- step "
             & integer'image(stp) & " sub " & integer'image(sub) & " port " & integer'image(p)
        severity failure;
      -- wmod / smod (the LM tie variant): the second half of the rows repeats the first
      if p = A_NPORTS-1 then
        if WKEY(stp).smod > 0 then
          return wwordk(p, WKEY(stp).key, (beat + WKEY(stp).soff) mod WKEY(stp).smod);
        end if;
        return wwordk(p, WKEY(stp).key, beat + WKEY(stp).soff);
      end if;
      if WKEY(stp).wmod > 0 then
        return wwordk(p, WKEY(stp).key, (beat + WKEY(stp).woff) mod WKEY(stp).wmod);
      end if;
      return wwordk(p, WKEY(stp).key, beat + WKEY(stp).woff);
    end if;
    if W_IMAGE = "" then
      -- `idx` is the 16-byte word index, reduced before any multiply.  See
      -- the note in wword.
      return wword(p, (addr / 16) mod 16777216);
    end if;
    assert addr >= A_MEM_BASE_C
      report "tb_llama_top: weight read below A_MEM_BASE" severity failure;
    off  := addr - A_MEM_BASE_C;
    stp  := off / A_JOB_STRIDE_C;
    rmn := off mod A_JOB_STRIDE_C;
    sub  := rmn / A_SUB_BYTES;
    beat := (rmn mod A_SUB_BYTES) / 16;
    assert stp < NSTEP and sub = p and beat < A_WBEATS and WMEM_READY
      report "tb_llama_top: weight read outside the image -- step "
           & integer'image(stp) & " sub " & integer'image(sub) & " port "
           & integer'image(p) & " beat " & integer'image(beat)
      severity failure;
    return WMEM.get(stp*A_NPORTS*A_WBEATS + p*A_WBEATS + beat);
  end function;

  signal obs_norm_pub : std_logic;
  signal obs_norm_exp : signed(EXP_W-1 downto 0);
  signal obs_norm_ssq : unsigned(63 downto 0);
  signal obs_norm_n   : unsigned(15 downto 0);
  signal n_norm       : natural := 0;

  signal obs_res_take : std_logic;
  signal obs_res_ea, obs_res_eb : signed(EXP_W-1 downto 0);
  signal n_bad_res : natural := 0;
  signal n_gap_res : natural := 0;   -- STIM_FATAL false: counted, not failed
  signal n_gap_pos : natural := 0;   -- STIM_FATAL false: P12b, counted, not failed
  signal obs_cmp_exp : signed(EXP_W-1 downto 0);
  signal obs_wsum    : unsigned(31 downto 0);
  -- Task 2 of docs/superpowers/plans/2026-09-21-two-card-pipeline.md: the
  -- top publishes R_X's block exponent for a host that carries the residual
  -- to another card.  Its oracle is the lock's own capture as observed here:
  -- the LAST `obs_cmp` naming R_X carried the exponent `x_exp_out` must hold
  -- after `tok_done`.
  signal x_exp_out    : signed(EXP_W-1 downto 0);
  signal last_rx_exp  : integer := 0;
  signal n_chk_xexp   : natural := 0;
  signal n_bad_xexp   : natural := 0;

  -- The per-completion trace: the exponent the lock captured, and the running
  -- write hash at that instant.  Compared across runs to find the FIRST step
  -- at which two timings diverge, and to say whether they diverged in the
  -- exponent path or in the data path.
  type tr_t   is array (0 to 1023) of integer;
  type trs_t  is array (0 to NRUNS-1) of tr_t;
  signal tr_exp : trs_t := (others => (others => 0));
  signal tr_sum : trs_t := (others => (others => 0));
  signal cur_run : natural := 0;

  -- The live descriptor-memory latency.  A SIGNAL, not a generic, so one
  -- elaboration can sweep it.
  signal uram_lat : natural := 1;

  -- schedule checking
  signal n_issue : natural := 0;
  signal n_chk   : natural := 0;
  signal n_cmp   : natural := 0;
  signal n_bad_sched : natural := 0;
  signal tb_reset : std_logic := '0';

  -- results.  Indexed [run][token]: a run is a reset plus NTOK tokens, and
  -- the skew comparison is per TOKEN, not per run, or a sequence that diverges
  -- at token 1 and reconverges at token 3 would read as identical.
  type res_t is array (0 to REGMAX-1) of integer;
  type toks_t is array (0 to NTOK-1) of res_t;
  type runs_t is array (0 to NRUNS-1) of toks_t;
  signal results : runs_t := (others => (others => (others => 0)));
  signal x0      : res_t := (others => 0);

  -- The capture's own copy of the LAST R_X seam of the token, and the record
  -- count.  The copy exists to be compared against the driver's independent
  -- `dump()` -- see the check after `dump(rv)`.  A capture that read the
  -- region file through a different discipline than every other reader in
  -- this file would be a second, unchecked reader.
  signal cap_lastx : res_t := (others => 0);
  signal cap_nrec  : natural := 0;
  -- TP phase 1: the DUT's TX tap and RX observation, and this bench's TP check counters
  signal tp_tx_we, tp_tx_slot, tp_tx_done, tp_rx_we, tp_rx_done, err_tp : std_logic;
  signal tp_tx_gaddr, tp_rx_gaddr : unsigned(TB_GA_W-1 downto 0);
  signal tp_tx_be, tp_rx_be : std_logic_vector(7 downto 0);
  signal tp_tx_data, tp_rx_data : std_logic_vector(8*16-1 downto 0);
  signal tp_tx_exp, tp_rx_exp : signed(15 downto 0);
  signal tp_own   : std_logic := '0';
  signal tp_hreg  : natural range 0 to NREGION-1 := 0;
  signal tp_haddr : natural range 0 to REGMAX-1 := 0;
  signal n_tp_res3, n_tp_res2, n_tp_bad, n_tp_rec : natural := 0;
  -- TP_LINK: elements / exponents fed to llama_top's residual CRC (D5) that held a metavalue
  signal n_tp_meta : natural := 0;
  signal tp_rx_pend : std_logic := '0';
  signal tp_rx_lastexp : integer := 0;
  signal n_tp_part_gap : natural := 0;
  signal n_bad_cap : natural := 0;
  -- TP phase 3 (TP_LINK, RX_REF): the DUT's link face, the wrapper's status, the checks
  signal n_bad_ref : natural := 0;
  signal tl_start  : std_logic := '0';
  signal tpl_rxm_we, tpl_rx_arm, tpl_rx_arm_slot, tpl_rx_arm_rdy : std_logic := '0';
  signal tpl_rxm_wa : unsigned(15 downto 0) := (others => '0');
  signal tpl_rxm_wd : std_logic_vector(127 downto 0) := (others => '0');
  signal tpl_rx_set, tpl_rx_free, tpl_tx_free : std_logic_vector(1 downto 0) := "00";
  signal tpl_rx_set_exp, tpl_rx_set_rcrc, tpl_tx_rcrc : std_logic_vector(31 downto 0)
    := (others => '0');
  signal tpl_rx_arm_key, tpl_tx_key, tpl_ax_key, tpl_ax_rx_key, tpl_div_key : unsigned(31 downto 0)
    := (others => '0');
  signal tpl_ax_send, tpl_ax_acked, tpl_ax_rx_valid, tpl_fatal, tpl_diverge : std_logic := '0';
  signal tpl_ax_val, tpl_ax_idx, tpl_ax_rx_val, tpl_ax_rx_idx : std_logic_vector(31 downto 0)
    := (others => '0');
  signal tpl_ax_exp, tpl_ax_rx_exp : std_logic_vector(15 downto 0) := (others => '0');
  signal wl_running, wl_ready, wl_pab, wl_perr, wl_oerr, wl_werr, wl_sdone : std_logic := '0';

  -- ---- the logits egress seam --------------------------------------------
  -- ALL OUTPUTS of `rtl/llama_top.vhd`, and tied off when SMP_EN is false.
  signal smp_valid : std_logic;
  signal smp_v     : std_logic_vector(31 downto 0);
  signal smp_idx   : unsigned(31 downto 0);
  signal smp_exp   : signed(EXP_W-1 downto 0);
  signal smp_token : unsigned(31 downto 0);
  signal smp_done  : std_logic;
  signal smp_n     : unsigned(31 downto 0);
  signal err_smp_ovf : std_logic;
  -- Faults the capture itself can raise, checked at the end of the run.  Each
  -- is a reason the LOGITS record would be a plausible vector rather than a
  -- wrong one, which is the failure mode the tearing note names for the
  -- region snapshots.
  signal n_smp_hole : natural := 0;   -- an index arrived twice, or none did
  signal n_smp_ovr  : natural := 0;   -- an index past the vocabulary shard
  signal n_smp_cnt  : natural := 0;   -- the DUT's smp_n disagreed with the count

  -- ======================================================================
  -- THE KV CACHE'S SIDE OF THE WORLD.
  --
  -- Three modelled AXI slaves over one address space, plus a SHADOW of the
  -- records keyed by (region, layer, head, position) using THIS FILE'S OWN
  -- implementation of C spec 2.2's address equation.  The shadow is what
  -- makes the checks independent: `attn_kv_axi` writes and reads through the
  -- same equation, so a memory alone would agree with a WRONG equation.  Two
  -- masters agreeing on a wrong address produce a perfect answer.
  --
  -- The bases are deliberately awkward.  16 is 16-byte aligned and not 4 KB
  -- aligned; 4064 straddles the 4 KB boundary, so the burst splitter is
  -- exercised.  C spec 2.2 asks for 4 KB alignment and TRACK C-SEAM measured
  -- that it is not needed.
  -- ======================================================================
  constant KV_ADDR_W : positive := 16;
  constant KV_DW     : positive := 256;
  constant KV_BEAT_B : natural  := KV_DW/8;
  constant KV_CH_B   : natural  := 16;              -- the record granule
  constant KV_K_BASE : natural  := KV_K_BASE_G;
  constant KV_V_BASE : natural  := KV_V_BASE_G;
  -- THE BENCH STAYS IN BYTES; llama_top's GENERICS ARE NOW 16-BYTE CHUNKS.
  -- `C_K_BASE`/`C_V_BASE` became `C_K_BASE_CH`/`C_V_BASE_CH` on 2026-08-29
  -- because the real 9B K base, 4,521,582,592, is 2.11x `natural'high` and a
  -- byte-domain generic could not carry it (see rtl/llama_top.vhd:503 and
  -- docs/debugging/2026-08-29_ckvmap-*.md).  Everything below -- kv_addr, the
  -- slave decode at :1413 and :1600, the shadow -- is a BYTE address and is
  -- unchanged.  These two constants are the only place the bench crosses the
  -- domain, and the assert is the alignment check that llama_top RETIRED when
  -- the encoding made it structural: here the byte form still exists, so a
  -- misaligned KV_K_BASE_G is still a thing that can be asked for, and it is
  -- still refused.
  constant KV_K_BASE_CH : natural := KV_K_BASE / 16;
  constant KV_V_BASE_CH : natural := KV_V_BASE / 16;
  constant KV_ALIGN_OK  : boolean :=
    (KV_K_BASE mod 16 = 0) and (KV_V_BASE mod 16 = 0);
  constant KV_NB     : natural  := KV_NB_G;         -- bytes of modelled HBM
  constant KV_REC_B  : natural  := KV_CH_B + ATTN_HD;   -- CM_W is 8
  constant KV_NBLK   : natural  := ATTN_HD / KV_BLOCK;
  constant KV_NKVH   : natural  := SHAPE.attn_kv_heads;
  function nlay_f(s : shape_t) return positive is
    variable n : natural := n_attn_blocks(s);
  begin
    if n = 0 then return 1; else return n; end if;
  end function;
  -- TP_EMU: C runs every attention layer once per half at ordinal 2a+h, so its KV arena has
  -- twice the layers (rtl/llama_top.vhd's C_LAY = nlay(SHAPE_BC)); `cur_lay` below counts C
  -- issues in the token, which under the TP program IS 2a+h, an independent derivation.
  constant KV_LAY    : positive := nlay_f(tp_bc_shape(SHAPE, TP_EMU));
  -- Slot index: ((region*LAY + layer)*NKVH + head)*MAXPOS + pos
  constant KV_NSLOT  : natural  := 2*KV_LAY*KV_NKVH*MAXPOS;
  constant KV_RGN_B  : natural  := KV_LAY*KV_NKVH*MAXPOS*KV_REC_B;

  function kv_slot(r, l, h, ps : natural) return natural is
  begin
    return ((r*KV_LAY + l)*KV_NKVH + h)*MAXPOS + ps;
  end function;
  function kv_addr(r, l, h, ps : natural) return natural is
    variable b : natural;
  begin
    if r = 0 then b := KV_K_BASE; else b := KV_V_BASE; end if;
    return b + ((l*KV_NKVH + h)*MAXPOS + ps)*KV_REC_B;
  end function;

  -- The modelled HBM has to CONTAIN both regions.  `rtl/llama_top.vhd:3409`
  -- asserts they do not overlap each other; nothing there knows how big this
  -- bench's memory is, so a KV_NB_G left at 8192 while the bases were raised
  -- would write past the array and abort with an index error a long way from
  -- the cause.  Checked at elaboration instead, with the numbers printed.
  constant KV_FIT_OK : boolean :=
    (KV_K_BASE + KV_RGN_B <= KV_NB) and (KV_V_BASE + KV_RGN_B <= KV_NB);

  -- KV_PORT_BASES: the decoy generics.  Two regions stacked directly above
  -- the real V region, so they are 16-byte aligned, non-overlapping, inside
  -- llama_top's C_KV_ADDR_W guard at every shape this bench runs, and inside
  -- NEITHER region the checkers accept.  `pick` because a generic cannot be
  -- chosen with an if.
  function pick(c : boolean; a, b : natural) return natural is
  begin
    if c then return a; else return b; end if;
  end function;
  constant KV_RGN_CH    : natural := (KV_RGN_B + 15) / 16;
  constant KV_DECOY_K_CH : natural := KV_V_BASE_CH + KV_RGN_CH;
  constant KV_DECOY_V_CH : natural := KV_DECOY_K_CH + KV_RGN_CH;
  constant KV_GEN_K_CH  : natural := pick(KV_PORT_BASES, KV_DECOY_K_CH,
                                          KV_K_BASE_CH);
  constant KV_GEN_V_CH  : natural := pick(KV_PORT_BASES, KV_DECOY_V_CH,
                                          KV_V_BASE_CH);

  -- The modelled HBM and the shadow, in ONE protected type: the two read
  -- slaves, the write slave and the checkers are several processes over one
  -- address space, and a plain shared variable is illegal in VHDL-2008.
  --
  -- ONE PROCESS DRIVES BOTH READ SLAVES, and that is not tidiness.  GHDL
  -- mcode reports "several sources for unresolved signal" for a SCALAR and
  -- reports NOTHING for a COMPOSITE: two processes driving disjoint slices of
  -- one std_logic_vector elaborate silently and deliver 'U' on one half and
  -- '0' on the other.  Measured by TRACK C-SEAM; it cost that track an hour.
  type kvm_t is protected
    procedure wrb(i : natural; v : std_logic_vector(7 downto 0));
    impure function rdb(i : natural) return std_logic_vector;
    procedure shw(i : natural; v : std_logic_vector(7 downto 0));
    impure function shr(i : natural) return std_logic_vector;
    impure function shhas(i : natural) return boolean;
    procedure rdmk(i : natural);
    impure function rdmq(i : natural) return boolean;
    procedure rdclr;
  end protected;
  type kvm_t is protected body
    type ba_t is array (0 to KV_NB-1) of std_logic_vector(7 downto 0);
    type sa_t is array (0 to KV_NSLOT*KV_REC_B-1) of std_logic_vector(7 downto 0);
    type sw_t is array (0 to KV_NSLOT*KV_REC_B-1) of boolean;
    variable a  : ba_t := (others => (others => '0'));
    variable sh : sa_t := (others => (others => '0'));
    variable sv : sw_t := (others => false);
    procedure wrb(i : natural; v : std_logic_vector(7 downto 0)) is
    begin a(i) := v; end procedure;
    impure function rdb(i : natural) return std_logic_vector is
    begin return a(i); end function;
    procedure shw(i : natural; v : std_logic_vector(7 downto 0)) is
    begin sh(i) := v; sv(i) := true; end procedure;
    impure function shr(i : natural) return std_logic_vector is
    begin return sh(i); end function;
    impure function shhas(i : natural) return boolean is
    begin return sv(i); end function;
    variable rm : sw_t := (others => false);
    procedure rdmk(i : natural) is
    begin rm(i) := true; end procedure;
    impure function rdmq(i : natural) return boolean is
    begin return rm(i); end function;
    procedure rdclr is
    begin rm := (others => false); end procedure;
  end protected body;
  shared variable kvm : kvm_t;

  -- ---- subsystem B's state store, B_STATE_AXI only ---------------------
  -- Sized from the SAME geometry rtl/llama_top.vhd derives the store's byte
  -- generics from, so the model and the design cannot disagree about the
  -- layout: mant VH*DM*DM*2, exp VH*DM, conv (KC-1)*QKVN*2, stride the sum.
  constant BST_VH     : natural := SHAPE.val_heads;
  constant BST_DM     : natural := SHAPE.head_dim;
  constant BST_KC     : natural := SHAPE.conv_kernel;
  constant BST_NLY    : natural := n_gdn_blocks(tp_bc_shape(SHAPE, TP_EMU));
  constant BST_QKVN   : natural := qkv_dim(SHAPE);
  constant BST_MANT   : natural := BST_VH*BST_DM*BST_DM*2;
  constant BST_EXP    : natural := BST_VH*BST_DM;
  constant BST_CONV   : natural := (BST_KC-1)*BST_QKVN*2;
  constant BST_STRIDE : natural := BST_MANT + BST_EXP + BST_CONV;
  constant BST_BEAT_B : natural := 32;                    -- 256-bit AXI
  -- The constants region, B_CONST_HBM only: KC*QKVN conv-weight words plus
  -- a 512-byte scalar block per layer (the packer's layout), based 4 KiB
  -- above the last state layer, which is where the real arena allocator
  -- would also be free to put it.  Sized to ZERO when off so the slave's
  -- bounds checks stay exactly as tight as they were.
  constant BST_CNST   : natural := BST_KC*BST_QKVN*2 + 512;
  constant BST_CBASE  : natural :=
      ((BST_NLY*BST_STRIDE + 4095) / 4096) * 4096;
  -- NORM_HBM: the norm rows, APPENDED to the constants image 4 KB aligned.
  -- Derived here from the bench's own geometry, independently of the DUT's
  -- NORM_OFF, so a disagreement between the two is a wrong gain and a moved
  -- landmark, not a silent agreement.
  constant BST_NOFF   : natural := ((BST_NLY*BST_CNST + 4095) / 4096) * 4096;
  constant BST_NROW   : natural := 2*SHAPE.blocks + 1;
  constant BST_ROWB   : natural := SHAPE.hidden*2;
  function bst_total_bytes return natural is
  begin
    if NORM_HBM then    return BST_CBASE + BST_NOFF + BST_NROW*BST_ROWB;
    elsif B_CONST_HBM then return BST_CBASE + BST_NLY*BST_CNST;
    else                return BST_NLY*BST_STRIDE; end if;
  end function;
  function dut_norm_image return string is
  begin
    if NORM_HBM then return ""; else return NORM_W_IMAGE; end if;
  end function;
  constant BST_BEATS  : natural :=
      (bst_total_bytes + BST_BEAT_B - 1) / BST_BEAT_B;
  type bst_mem_t is array (0 to BST_BEATS-1)
                    of std_logic_vector(255 downto 0);

  -- The image loader.  Word w of the file lands at byte BST_CBASE + 2w,
  -- little-endian inside the beat, which is how the packer writes the .bin
  -- the card loads and how `gdn_state_axi` reads 16-bit words back out.
  -- A short or long image is a REFUSAL: the region is indexed per layer,
  -- so an image for another shape would serve every layer someone else's
  -- constants, silently.
  impure function bst_mem_init return bst_mem_t is
    variable m    : bst_mem_t := (others => (others => '0'));
    file     fh   : text;
    variable ln   : line;
    variable v    : std_logic_vector(15 downto 0);
    variable w    : natural := 0;
    variable byte, beat, bit0 : natural;
  begin
    if B_CONST_HBM and B_CONST_IMAGE /= "" then
      file_open(fh, B_CONST_IMAGE, read_mode);
      while not endfile(fh) loop
        readline(fh, ln);
        if ln'length >= 4 then
          hread(ln, v);
          assert w < BST_NLY*BST_CNST/2
            report "tb_llama_top: B_CONST_IMAGE " & B_CONST_IMAGE
                 & " is LONGER than " & integer'image(BST_NLY*BST_CNST/2)
                 & " words; refusing an image for another shape"
            severity failure;
          byte := BST_CBASE + 2*w;
          beat := byte / BST_BEAT_B;
          bit0 := (byte mod BST_BEAT_B) * 8;
          m(beat)(bit0+15 downto bit0) := v;
          w := w + 1;
        end if;
      end loop;
      file_close(fh);
      assert w = BST_NLY*BST_CNST/2
        report "tb_llama_top: B_CONST_IMAGE " & B_CONST_IMAGE & " holds "
             & integer'image(w) & " words, the shape needs "
             & integer'image(BST_NLY*BST_CNST/2) & "; refusing"
        severity failure;
    end if;
    if NORM_HBM then
      assert NORM_W_IMAGE /= ""
        report "tb_llama_top: NORM_HBM needs NORM_W_IMAGE, the rows it places"
        severity failure;
      w := 0;
      file_open(fh, NORM_W_IMAGE, read_mode);
      while not endfile(fh) loop
        readline(fh, ln);
        if ln'length >= 4 then
          hread(ln, v);
          assert w < BST_NROW*SHAPE.hidden
            report "tb_llama_top: NORM_W_IMAGE " & NORM_W_IMAGE
                 & " is LONGER than " & integer'image(BST_NROW)
                 & " rows; refusing"
            severity failure;
          byte := BST_CBASE + BST_NOFF + 2*w;
          beat := byte / BST_BEAT_B;
          bit0 := (byte mod BST_BEAT_B) * 8;
          m(beat)(bit0+15 downto bit0) := v;
          w := w + 1;
        end if;
      end loop;
      file_close(fh);
      assert w = BST_NROW*SHAPE.hidden
        report "tb_llama_top: NORM_W_IMAGE " & NORM_W_IMAGE & " holds "
             & integer'image(w) & " words, NORM_HBM needs "
             & integer'image(BST_NROW*SHAPE.hidden) & "; refusing"
        severity failure;
    end if;
    return m;
  end function;

  signal bst_state_base : std_logic_vector(32 downto 0) := (others => '0');
  -- the KV bases the DUT is told through its PORTS: always the real ones
  signal kv_k_port : std_logic_vector(KV_ADDR_W-1 downto 0)
    := std_logic_vector(to_unsigned(KV_K_BASE, KV_ADDR_W));
  signal kv_v_port : std_logic_vector(KV_ADDR_W-1 downto 0)
    := std_logic_vector(to_unsigned(KV_V_BASE, KV_ADDR_W));
  signal bst_const_base : std_logic_vector(32 downto 0)
       := std_logic_vector(to_unsigned(BST_CBASE, 33));
  signal bst_busy, bst_done, bst_err : std_logic;
  signal bst_arvalid, bst_rready, bst_awvalid : std_logic;
  signal bst_wvalid, bst_wlast, bst_bready    : std_logic;
  signal bst_araddr, bst_awaddr : std_logic_vector(32 downto 0);
  signal bst_arlen,  bst_awlen  : std_logic_vector(7 downto 0);
  signal bst_arsize, bst_awsize : std_logic_vector(2 downto 0);
  signal bst_arburst, bst_awburst : std_logic_vector(1 downto 0);
  signal bst_wdata : std_logic_vector(255 downto 0);
  signal bst_wstrb : std_logic_vector(31 downto 0);
  signal bst_arready : std_logic := '1';
  signal bst_rvalid, bst_rlast : std_logic := '0';
  signal bst_rdata : std_logic_vector(255 downto 0) := (others => '0');
  signal bst_rresp : std_logic_vector(1 downto 0) := "00";
  signal bst_awready, bst_wready, bst_bvalid : std_logic := '0';
  signal bst_bresp : std_logic_vector(1 downto 0) := "00";
  -- protocol faults, folded into the bench's own fault count below
  signal bst_bad : natural := 0;
  -- N2 (Task 7): bursts the split slave has accepted and not finished (reads: AR in, last R
  -- beat not taken; writes: AW in, BRESP not taken), the AXI stability faults, the token
  -- release faults and the B job account's fault
  signal bst_owed : natural := 0;
  signal n_bad_axs, n_bad_rel, n_bad_bg : natural := 0;
  signal n_bad_dtbl : natural := 0;   -- DTBL_CHECK_PLAN disagreements (TP phase 1)
  signal n_bg_fast : natural := 0;
  -- BST_JIT is the split slave's latency branch only
  constant bad_bst_jit_needs_split_lat : natural
         := 0 - boolean'pos(BST_JIT > 0 and (not B_CLK_SPLIT or BST_RD_LAT = 0));
  function to_std(b : boolean) return std_logic is
  begin
    if b then return '1'; end if;
    return '0';
  end function;

  signal kv_arvalid, kv_arready, kv_rvalid, kv_rready, kv_rlast
       : std_logic_vector(1 downto 0) := (others => '0');
  signal kv_araddr  : std_logic_vector(2*KV_ADDR_W-1 downto 0);
  signal kv_arlen   : std_logic_vector(15 downto 0);
  signal kv_arsize  : std_logic_vector(5 downto 0);
  signal kv_arburst : std_logic_vector(3 downto 0);
  signal kv_rdata   : std_logic_vector(2*KV_DW-1 downto 0) := (others => '0');
  signal kv_rresp   : std_logic_vector(3 downto 0) := (others => '0');
  signal kv_awvalid, kv_awready, kv_wvalid, kv_wready, kv_wlast : std_logic := '0';
  signal kv_bvalid, kv_bready : std_logic := '0';
  signal kv_awaddr  : std_logic_vector(KV_ADDR_W-1 downto 0);
  signal kv_awlen   : std_logic_vector(7 downto 0);
  signal kv_awsize  : std_logic_vector(2 downto 0);
  signal kv_awburst : std_logic_vector(1 downto 0);
  signal kv_wdata   : std_logic_vector(KV_DW-1 downto 0);
  signal kv_wstrb   : std_logic_vector(KV_DW/8-1 downto 0);
  signal kv_bresp   : std_logic_vector(1 downto 0) := "00";
  signal kv_err     : std_logic;
  signal obs_tok_pos : unsigned(15 downto 0);

  -- The attention layer of the C job currently in flight.  Derived by
  -- counting OP_C_JOB issues within the token, which is the same arithmetic
  -- `rtl/llama_top.vhd` does from the job ordinal, done independently here.
  signal cur_lay : natural := 0;
  signal n_cjob  : natural := 0;

  -- fault counters, one per property
  signal kv_bad_wr, kv_bad_rd, kv_bad_dat, kv_bad_cov, kv_bad_bresp
       : natural := 0;
  signal kv_n_wrec, kv_n_rbeat : natural := 0;
  -- THE LIVE KV READ LATENCY.  A SIGNAL, not a generic, so one elaboration
  -- sweeps it alongside the descriptor-memory latency.  P2 is only a check on
  -- the KV seam if the KV timing is one of the things that moves.
  signal kv_lat : natural := KV_RD_LAT;

  signal n_bad_skew : natural := 0;
  -- Driven ONLY by the driver process.  n_bad_sched belongs to `sched`, and
  -- a second driver on an integer signal is an elaboration error rather than
  -- a resolution.
  signal n_bad_pos  : natural := 0;
  -- `kv_err` is a VERDICT, not a log line.  It was checked with a bare assert
  -- and did not reach `fail`, so a run could report the fault and still print
  -- PASS.  A check whose result you do not branch on is decoration.
  signal n_bad_kverr : natural := 0;
  signal fail       : natural := 0;
  signal xsum       : integer := 0;
  signal rsum       : integer := 0;
  -- The value gate.  `n_bad_land` reaches `fail`, which is the whole point:
  -- a landmark that only reported would be the decoration this replaces.
  signal xall       : integer := 0;
  signal steph      : integer := 0;
  signal n_bad_land : natural := 0;

  -- ---- THE DEFAULT ROW'S LANDMARK, AND WHY IT CANNOT BE A WRAPPER --------
  --
  -- `sim/tb_llama_top_seq.vhd`, `_real.vhd` and `_normw.vhd` pin their own
  -- landmarks in their generic maps.  The DEFAULT gate row has no wrapper --
  -- it IS this entity, discovered by name -- and `sim/regress.sh` passes no
  -- generics at all, so there is nowhere to put four numbers for it.
  --
  -- Making the EXP_* defaults non-sentinel would have gated it, and would
  -- ALSO have turned every row of `sim/mutate_llama_top_kv.sh` red, controls
  -- included: that harness runs THIS entity at the `seq` generic set with
  -- `-g` arguments and no EXP_* overrides, so a default landmark measured at
  -- the default shape would fail on all 23 of its cases and every control
  -- would report a kill it did not earn.  MEASURED as a design constraint,
  -- not guessed: `BASE=` at the top of that file is the generic set.
  --
  -- So the default-shape landmark is applied ONLY when the run is actually at
  -- the default shape.  `AT_DEFAULT` is that test.
  --
  -- THE LITERALS BELOW ARE COPIES OF THE GENERIC DEFAULTS AND NOTHING
  -- ENFORCES THAT THEY STAY COPIES.  If a default moves and this list does
  -- not, `AT_DEFAULT` goes false and the default row SILENTLY LOSES ITS GATE.
  -- That is the failure this whole block exists to prevent, so it is exactly
  -- what the "NO VALUE GATE" note at the end of the run is for: it is not
  -- decoration, it is the only thing that reports this.
  constant AT_DEFAULT : boolean :=
       (BLOCKS = 4) and (ATTN_INT = 4) and (NTOK = 1)
   and (not A_BEHAV) and (not B_BEHAV) and (not B_SRC_REAL)
   and NORM_ANCHOR and (not NORM_REAL) and (not C_REAL)
   and (NORM_W_IMAGE = "") and (W_IMAGE = "") and (not SWG_REAL)
   and (ATTN_HD = 32) and (KV_BLOCK = 4) and (N_ROT = 8) and (MAXPOS = 4)
   and (not KV_AXI)
   and (not MUT_KV_STALE) and (not MUT_KV_DROP_REC) and (not MUT_KV_ZERO)
   and (not MUT_TOK_RESET) and (not MUT_KV_NO_BRESP) and EMBED_VARY;

  -- MEASURED 2026-08-29 on the unmutated tree at commit 35e0ed0, GHDL 1.0.0
  -- mcode, from this file's own "P14 landmarks measured" line.  See
  -- docs/debugging/2026-08-29_oi3b-top-level-value-gate.md for the run.
  -- The DEFAULT generic set: 4 blocks, ATTN_INT 4, NTOK 1, the attention stub
  -- (C_REAL false), the anchored behavioural norm, no weight image, no KV.
  -- At NTOK = 1, EXP_XALL is by construction equal to EXP_XSUM -- it is the
  -- same hash over one token -- and it is pinned anyway so that raising NTOK
  -- here without re-measuring is a FAILURE rather than a silent widening.
  constant DEF_X0    : integer := -12739;
  constant DEF_XSUM  : integer := 38863;
  constant DEF_XALL  : integer := 38863;
  constant DEF_STEPH : integer := 6432;

  -- The landmark actually in force: an explicit generic always wins, so a
  -- wrapper or a `-g` argument can override the default-shape numbers.
  function pick (g, d : integer; unset : integer) return integer is
  begin
    if g /= unset then return g; end if;
    if AT_DEFAULT then return d; end if;
    return unset;
  end function;
  constant L_X0    : integer := pick(EXP_X0,    DEF_X0,    integer'low);
  constant L_XSUM  : integer := pick(EXP_XSUM,  DEF_XSUM,  -1);
  constant L_XALL  : integer := pick(EXP_XALL,  DEF_XALL,  -1);
  constant L_STEPH : integer := pick(EXP_STEPH, DEF_STEPH, -1);

  -- The token embedding.  Deterministic, non-trivial, and not symmetric: a
  -- residual stream that is accidentally zeroed or accidentally copied has to
  -- be distinguishable from one that was computed.
  --
  -- IT VARIES WITH THE TOKEN, AND THAT WAS MEASURED, NOT ASSUMED.  The first
  -- version of the token loop preloaded the SAME embedding every time, so
  -- that "R_X differs from token 0" would mean "something crossed the token
  -- boundary".  MEASURED at NTOK = 3: token 1 differed from token 0 in 62 of
  -- 64 elements and **token 2 was BIT-IDENTICAL to token 1, 0 of 64**.  The
  -- mechanism is the stimulus, not a defect: with an identical input every
  -- token, every K and V record in the cache is identical, and an attention
  -- output that is a convex combination of identical vectors does not depend
  -- on how many of them there are.  A sequence whose cache holds one distinct
  -- record is not a sequence, and every mutation of the read path would have
  -- been measuring that rather than the check -- C-SEAM's trap 7.4 exactly.
  --
  -- With `EMBED_VARY` the token index enters the embedding, so each position
  -- writes a DIFFERENT record and reading position 0 is distinguishable from
  -- reading position 1.  `false` reproduces the degenerate stimulus above.
  function embed(i : natural; t : natural) return integer is
  begin
    if EMBED_VARY then
      return ((i * 37 + t * 101) mod 251) - 125;
    else
      return ((i * 37) mod 251) - 125;
    end if;
  end function;

begin

  assert KV_FIT_OK
    report "tb_llama_top: the modelled KV HBM is too small.  K base "
         & integer'image(KV_K_BASE) & ", V base " & integer'image(KV_V_BASE)
         & ", each region " & integer'image(KV_RGN_B) & " bytes, KV_NB_G "
         & integer'image(KV_NB) & ".  Raise KV_NB_G (and the V base) or "
         & "lower MAXPOS."
    severity failure;

  -- The alignment guard llama_top retired.  It still has teeth HERE because
  -- KV_K_BASE_G/KV_V_BASE_G are byte generics and a misaligned one is still
  -- expressible; llama_top's chunk generics make it unrepresentable instead.
  assert KV_ALIGN_OK
    report "tb_llama_top: the KV bases must be 16-byte aligned -- that is "
         & "attn_kv_axi's record granule.  K base "
         & integer'image(KV_K_BASE) & ", V base " & integer'image(KV_V_BASE)
         & ".  llama_top's C_K_BASE_CH/C_V_BASE_CH count 16-byte chunks, so "
         & "a base that is not a multiple of 16 cannot even be passed to it."
    severity failure;

  -- THE HALF PERIOD IS A NAMED CONSTANT because the seam capture depends on
  -- it: it settles for CAP_SETTLE after a rising edge and then snapshots a
  -- region in ZERO time, which is only atomic while CAP_SETTLE is strictly
  -- inside the half period.  An unnamed literal here and an unnamed literal
  -- there is how those two come to disagree.
  clk <= not clk after CLK_HALF when running else '0';
  -- B_CLK_SPLIT's two clocks (plan 2026-11-23-b-lanes-nwide Task 15).  Each from its own
  -- generator at its own period, both rising at time 0 (bclk BCLK_OFF later), so aclk_a and
  -- bclk are phase-aligned at a 2:1 ratio as on the card; nothing when not split.
  gbclk : if B_CLK_SPLIT generate
    aclkgen : process is
    begin
      while running loop
        b_aclk <= '1'; wait for ACLK_HALF;
        b_aclk <= '0'; wait for ACLK_HALF;
      end loop;
      b_aclk <= '0';
      wait;
    end process;
    bclkgen : process is
    begin
      if BCLK_OFF > 0 ns then wait for BCLK_OFF; end if;
      while running loop
        b_bclk <= '1'; wait for BCLK_HALF;
        b_bclk <= '0'; wait for BCLK_HALF;
      end loop;
      b_bclk <= '0';
      wait;
    end process;
  end generate;

  -- ======================================================================
  -- TP PHASE 3 (TP_LINK): the card link wrapper, inside this bench (see the generic).
  -- ======================================================================
  clk_o <= clk;
  gtpl_off : if not TP_LINK generate
    aur_tx_tdata <= (others => '0'); aur_tx_tlast <= (others => '0');
    aur_tx_tvalid <= (others => '0');
  end generate;
  gtpl : if TP_LINK generate
    constant TPNG_T : positive := SHAPE.hidden / 8;
    signal tap_ga16 : unsigned(15 downto 0);
    signal tap_e32  : std_logic_vector(31 downto 0);
    signal role     : std_logic;
    signal cp_data  : std_logic_vector(31 downto 0);
  begin
    tap_ga16 <= resize(tp_tx_gaddr, 16);
    tap_e32  <= std_logic_vector(resize(tp_tx_exp, 32));
    role     <= '1' when TP_DIE = 1 else '0';
    wl : entity work.tp_card_link
      generic map(N_TX => 4, N_RX => 4, NCORE => 8, TPNG => TPNG_T, CHUNK_BEATS => 4,
                  CYC_PER_US => 1000, N_EXCH => 2 * SHAPE.blocks, LFIFO_DEPTH => 64)
      port map(
        clk => clk, rst => rst, start => tl_start, cfg_role => role,
        cfg_epoch => std_logic_vector(to_unsigned(TP_LINK_EPOCH, 8)),
        cfg_tx_en => "1111", cfg_rx_en => "1111", cfg_core_rst => (others => '0'),
        cfg_t_hb => to_unsigned(100, 32), cfg_t_rto => to_unsigned(TP_T_RTO, 32),
        cfg_t_fatal => to_unsigned(TP_T_FATAL, 32),
        cfg_soak => '0', cfg_soak_n => (others => '0'), core_rst_o => open,
        tap_we => tp_tx_we, tap_slot => tp_tx_slot, tap_gaddr => tap_ga16, tap_be => tp_tx_be,
        tap_data => tp_tx_data, tap_done => tp_tx_done, tap_key => tpl_tx_key,
        tap_exp => tap_e32, tap_rcrc => tpl_tx_rcrc, tx_free => tpl_tx_free,
        rx_arm => tpl_rx_arm, rx_arm_slot => tpl_rx_arm_slot, rx_arm_key => tpl_rx_arm_key,
        rx_arm_ready => tpl_rx_arm_rdy, rxm_we => tpl_rxm_we, rxm_wa => tpl_rxm_wa,
        rxm_wd => tpl_rxm_wd, rx_set => tpl_rx_set, rx_set_exp => tpl_rx_set_exp,
        rx_set_rcrc => tpl_rx_set_rcrc, rx_free => tpl_rx_free,
        argx_send => tpl_ax_send, argx_key => tpl_ax_key, argx_val => tpl_ax_val,
        argx_idx => tpl_ax_idx, argx_exp => tpl_ax_exp, argx_acked => tpl_ax_acked,
        argx_rx_valid => tpl_ax_rx_valid, argx_rx_key => tpl_ax_rx_key,
        argx_rx_val => tpl_ax_rx_val, argx_rx_idx => tpl_ax_rx_idx, argx_rx_exp => tpl_ax_rx_exp,
        running => wl_running, ready => wl_ready, fatal => tpl_fatal, peer_abort => wl_pab,
        proto_err => wl_perr, ord_err => wl_oerr, wrap_err => wl_werr, soak_done => wl_sdone,
        cp_addr => (others => '0'), cp_data => cp_data,
        aur_tx_clk => aur_tx_clk, aur_tx_tdata => aur_tx_tdata, aur_tx_tlast => aur_tx_tlast,
        aur_tx_tvalid => aur_tx_tvalid, aur_tx_tready => aur_tx_tready, aur_tx_up => aur_tx_up,
        aur_rx_clk => aur_rx_clk, aur_rx_tdata => aur_rx_tdata, aur_rx_tlast => aur_rx_tlast,
        aur_rx_tvalid => aur_rx_tvalid, aur_rx_up => aur_rx_up);
  end generate;

  cycles : process(clk) is
  begin
    if rising_edge(clk) then
      cyc <= cyc + 1;
      assert cyc < MAXCYC
        report "tb_llama_top: cycle cap reached, the run is wedged at step "
             & integer'image(n_issue) & " of " & integer'image(NSTEP)
        severity failure;
    end if;
  end process;

  -- ======================================================================
  -- THE DUT
  -- ======================================================================
  dut : entity work.llama_top
    generic map(
      SHAPE => SHAPE, LANES => LANES, MANT_W => MANT_W, EXP_W => EXP_W,
      REGMAX => REGMAX, STEP_W => STEP_W,
      WDOG_LIMIT => 200000, STRICT => true,
      A_BEHAV => A_BEHAV, B_BEHAV => B_BEHAV,
      B_SRC_REAL => B_SRC_REAL, NORM_ANCHOR => NORM_ANCHOR,
      NORM_REAL => NORM_REAL, NORM_W_IMAGE => dut_norm_image,
      NORM_HBM => NORM_HBM,
      SWG_REAL => SWG_REAL,
      SWG_LANES => SWG_LANES, SWG_WIDE => SWG_WIDE,
      NORM_LANES => NORM_LANES, NORM_WIDE => NORM_WIDE, NORM_FUSE => NORM_FUSE,
      C_REAL => C_REAL, B_STATE_AXI => B_STATE_AXI, B_NB_ENG => B_NB_ENG,
      B_CLK_SPLIT => B_CLK_SPLIT, B_RECUR_LANES => B_RECUR_LANES, B_NWIDE => B_NWIDE,
      B_GRP_WIDE => B_GRP_WIDE, C_GRP_WIDE => C_GRP_WIDE, B_BG_MOVE => B_BG_MOVE,
      B_CONST_HBM => B_CONST_HBM, C_QKN_IMAGE => C_QKN_IMAGE,
      C_KV_BLOCK => KV_BLOCK, C_N_ROT => N_ROT, C_MAXPOS => MAXPOS,
      C_KV_AXI => KV_AXI, C_CTXLEN => NTOK,
      C_K_BASE_CH => KV_GEN_K_CH, C_V_BASE_CH => KV_GEN_V_CH,
      C_KV_ADDR_W => KV_ADDR_W, C_KV_AXI_DW => KV_DW,
      A_MEM_BASE => A_MEM_BASE_C, A_JOB_STRIDE => A_JOB_STRIDE_C,
      A_DRAIN_WIDE => A_DRAIN_WIDE, A_X_TAP => A_X_TAP,
      SMP_EN => SMP_EN, SMP_FIFO => SMP_FIFO,
      TP_RES3 => TP_RES3, TP_EMU => TP_EMU,
      TP_SIM_RX_LAG => TP_SIM_RX_LAG, TP_SIM_REFILL => TP_SIM_REFILL,
      TP_LINK => TP_LINK,
      SHOUT => true)
    port map(
      clk => clk, rst => rst, b_aclk => b_aclk, b_bclk => b_bclk, seq_rst => tb_seq_rst,
      go => go, abort => abort, tbl_len => tbl_len,
      host_x_exp => host_x_exp, rel_mask => rel_mask,
      busy => busy, tok_done => tok_done, tok_ack => tok_ack,
      x_exp_out => x_exp_out,
      err => err, err_code => err_code, err_step => err_step,
      steps_done => steps_done,
      d_raddr => d_raddr, d_ren => d_ren, d_rdata => d_rdata,
      d_rvalid => d_rvalid,
      hw_we => hw_we, hw_reg => hw_reg, hw_addr => hw_addr, hw_data => hw_data,
      hr_reg => hr_reg, hr_addr => hr_addr, hr_data => hr_data,
      obs_issue => obs_issue, obs_unit => obs_unit, obs_opcode => obs_opcode,
      obs_step => obs_step, obs_dst => obs_dst, obs_cmp => obs_cmp,
      m_arvalid => m_arvalid, m_arready => m_arready, m_araddr => m_araddr,
      m_arlen => m_arlen, m_arsize => m_arsize, m_arburst => m_arburst,
      m_rvalid => m_rvalid, m_rready => m_rready, m_rdata => m_rdata,
      m_rlast => m_rlast,
      obs_res_take => obs_res_take, obs_res_ea => obs_res_ea,
      obs_res_eb => obs_res_eb,
      obs_norm_pub => obs_norm_pub, obs_norm_exp => obs_norm_exp,
      obs_norm_ssq => obs_norm_ssq, obs_norm_n => obs_norm_n,
      obs_cmp_exp => obs_cmp_exp, obs_wsum => obs_wsum,
      kv_arvalid => kv_arvalid, kv_arready => kv_arready,
      kv_araddr => kv_araddr, kv_arlen => kv_arlen, kv_arsize => kv_arsize,
      kv_arburst => kv_arburst, kv_rvalid => kv_rvalid,
      kv_rready => kv_rready, kv_rdata => kv_rdata, kv_rlast => kv_rlast,
      kv_rresp => kv_rresp,
      kv_awvalid => kv_awvalid, kv_awready => kv_awready,
      kv_awaddr => kv_awaddr, kv_awlen => kv_awlen, kv_awsize => kv_awsize,
      kv_awburst => kv_awburst, kv_wvalid => kv_wvalid,
      kv_wready => kv_wready, kv_wdata => kv_wdata, kv_wstrb => kv_wstrb,
      kv_wlast => kv_wlast, kv_bvalid => kv_bvalid, kv_bready => kv_bready,
      kv_bresp => kv_bresp, kv_err => kv_err, obs_tok_pos => obs_tok_pos,
      smp_valid => smp_valid, smp_v => smp_v, smp_idx => smp_idx,
      smp_exp => smp_exp, smp_token => smp_token, smp_done => smp_done,
      smp_n => smp_n,
      tp_tx_we => tp_tx_we, tp_tx_slot => tp_tx_slot, tp_tx_gaddr => tp_tx_gaddr,
      tp_tx_be => tp_tx_be, tp_tx_data => tp_tx_data, tp_tx_done => tp_tx_done,
      tp_tx_exp => tp_tx_exp,
      tp_rx_we => tp_rx_we, tp_rx_gaddr => tp_rx_gaddr, tp_rx_be => tp_rx_be,
      tp_rx_data => tp_rx_data, tp_rx_done => tp_rx_done, tp_rx_exp => tp_rx_exp,
      err_tp => err_tp,
      tpl_rxm_we => tpl_rxm_we, tpl_rxm_wa => tpl_rxm_wa, tpl_rxm_wd => tpl_rxm_wd,
      tpl_rx_set => tpl_rx_set, tpl_rx_set_exp => tpl_rx_set_exp,
      tpl_rx_set_rcrc => tpl_rx_set_rcrc, tpl_rx_free => tpl_rx_free,
      tpl_rx_arm => tpl_rx_arm, tpl_rx_arm_slot => tpl_rx_arm_slot,
      tpl_rx_arm_key => tpl_rx_arm_key, tpl_rx_arm_rdy => tpl_rx_arm_rdy,
      tpl_tx_free => tpl_tx_free, tpl_tx_key => tpl_tx_key, tpl_tx_rcrc => tpl_tx_rcrc,
      tpl_ax_send => tpl_ax_send, tpl_ax_key => tpl_ax_key, tpl_ax_val => tpl_ax_val,
      tpl_ax_idx => tpl_ax_idx, tpl_ax_exp => tpl_ax_exp,
      tpl_ax_rx_valid => tpl_ax_rx_valid, tpl_ax_rx_key => tpl_ax_rx_key,
      tpl_ax_rx_val => tpl_ax_rx_val, tpl_ax_rx_idx => tpl_ax_rx_idx,
      tpl_ax_rx_exp => tpl_ax_rx_exp, tpl_row_base => to_unsigned(TP_ROW_BASE, 32),
      tpl_fatal => tpl_fatal, tpl_diverge => tpl_diverge, tpl_div_key => tpl_div_key,
      err_smp_ovf => err_smp_ovf,
      err_lost_beat => err_lost_beat, err_gate_drop => err_gate_drop,
      err_unit_stub => err_unit_stub, err_e_coll => err_e_coll,
      bst_state_base => bst_state_base,
      bst_const_base => bst_const_base,
      kv_k_base => kv_k_port, kv_v_base => kv_v_port,
      bst_busy => bst_busy, bst_done => bst_done, bst_err => bst_err,
      bst_arvalid => bst_arvalid, bst_arready => bst_arready,
      bst_araddr => bst_araddr, bst_arlen => bst_arlen,
      bst_arsize => bst_arsize, bst_arburst => bst_arburst,
      bst_rvalid => bst_rvalid, bst_rready => bst_rready,
      bst_rdata => bst_rdata, bst_rlast => bst_rlast, bst_rresp => bst_rresp,
      bst_awvalid => bst_awvalid, bst_awready => bst_awready,
      bst_awaddr => bst_awaddr, bst_awlen => bst_awlen,
      bst_awsize => bst_awsize, bst_awburst => bst_awburst,
      bst_wvalid => bst_wvalid, bst_wready => bst_wready,
      bst_wdata => bst_wdata, bst_wstrb => bst_wstrb, bst_wlast => bst_wlast,
      bst_bvalid => bst_bvalid, bst_bready => bst_bready,
      bst_bresp => bst_bresp);

  -- ======================================================================
  -- SUBSYSTEM B'S STATE-STORE SLAVE, B_STATE_AXI only.
  --
  -- IT MUST ACTUALLY STORE.  A slave that discarded writes and always
  -- returned zeros would make every token reload zero state, which is
  -- precisely defect B-TOP-1 -- B is RECURRENT, and when its state was being
  -- discarded per token, 65 to 88 of 128 mantissas per R_Y seam were wrong at
  -- tokens 1 and 2 while token 0 was untouched.  The NTOK=3 row below would
  -- then FAIL against tb_llama_top_seq's landmarks, which is correct
  -- detection; but a sink would also make the NTOK=1 row pass while proving
  -- nothing, so the round trip is the point.
  --
  -- Zero-initialised, because zero IS the correct initial recurrent state and
  -- that is what makes the flat arm this arm's oracle.
  -- ======================================================================
  gbsl0 : if not B_CLK_SPLIT generate
  bst_slave : process(clk) is
    variable mem  : bst_mem_t := bst_mem_init;
    variable rbeat, rleft, ridx : natural := 0;
    variable wbeat, widx : natural := 0;
    variable rbusy, wbusy : boolean := false;
    type lq_nat is array (0 to 3) of natural;
    variable lq_i, lq_l, lq_t : lq_nat := (others => 0);
    variable lq_n : natural range 0 to 4 := 0;
    variable lcyc : natural := 0;
    variable a, l : natural;
  begin
    if rising_edge(clk) then
      if rst = '1' then
        rbusy := false; wbusy := false; lq_n := 0;
        bst_arready <= '1'; bst_rvalid <= '0'; bst_rlast <= '0';
        bst_awready <= '1'; bst_wready <= '0'; bst_bvalid <= '0';
      else
        -- ---- READ ------------------------------------------------------
        if BST_RD_LAT = 0 then
          if not rbusy then
            bst_rvalid <= '0'; bst_rlast <= '0';
            if bst_arvalid = '1' and bst_arready = '1' then
              a := to_integer(unsigned(bst_araddr));
              l := to_integer(unsigned(bst_arlen)) + 1;
              -- The FK33's HBM slave is AXI3: ARLEN is 4 bits, so a 17-beat
              -- burst does not fail, it silently becomes a 1-beat burst.
              if l > 16 then
                bst_bad <= bst_bad + 1;
                report "tb_llama_top: bst read burst of " & integer'image(l)
                     & " beats exceeds the AXI3 cap of 16" severity error;
              end if;
              if a mod BST_BEAT_B /= 0 then
                bst_bad <= bst_bad + 1;
                report "tb_llama_top: bst read address " & integer'image(a)
                     & " is not beat aligned" severity error;
              end if;
              if (a mod 4096) + l*BST_BEAT_B > 4096 then
                bst_bad <= bst_bad + 1;
                report "tb_llama_top: bst read burst at " & integer'image(a)
                     & " crosses a 4 KB boundary" severity error;
              end if;
              if a/BST_BEAT_B + l > BST_BEATS then
                bst_bad <= bst_bad + 1;
                report "tb_llama_top: bst read at " & integer'image(a)
                     & " runs past the modelled state memory" severity error;
              else
                ridx := a / BST_BEAT_B; rleft := l; rbeat := 0;
                rbusy := true; bst_arready <= '0';
              end if;
            end if;
          else
            if bst_rvalid = '0' or bst_rready = '1' then
              if rbeat < rleft then
                bst_rdata  <= mem(ridx + rbeat);
                bst_rvalid <= '1';
                if rbeat = rleft - 1 then bst_rlast <= '1';
                else                      bst_rlast <= '0'; end if;
                rbeat := rbeat + 1;
              else
                bst_rvalid <= '0'; bst_rlast <= '0';
                rbusy := false; bst_arready <= '1';
              end if;
            end if;
          end if;
        else
          -- BST_RD_LAT > 0 (plan 2026-12-02-jc-norm-wide Task 3): a PIPELINED read
          -- latency.  Up to four accepted ARs wait in a queue, each released
          -- BST_RD_LAT cycles after its accept, so back-to-back bursts overlap their
          -- latency as an HBM pseudo-channel does.  Same four refusals as above.
          lcyc := lcyc + 1;
          if bst_arvalid = '1' and bst_arready = '1' then
            a := to_integer(unsigned(bst_araddr));
            l := to_integer(unsigned(bst_arlen)) + 1;
            if l > 16 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst read burst of " & integer'image(l)
                   & " beats exceeds the AXI3 cap of 16" severity error;
            end if;
            if a mod BST_BEAT_B /= 0 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst read address " & integer'image(a)
                   & " is not beat aligned" severity error;
            end if;
            if (a mod 4096) + l*BST_BEAT_B > 4096 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst read burst at " & integer'image(a)
                   & " crosses a 4 KB boundary" severity error;
            end if;
            if a/BST_BEAT_B + l > BST_BEATS then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst read at " & integer'image(a)
                   & " runs past the modelled state memory" severity error;
            else
              lq_i(lq_n) := a / BST_BEAT_B; lq_l(lq_n) := l;
              lq_t(lq_n) := lcyc + BST_RD_LAT;
              lq_n := lq_n + 1;
            end if;
          end if;
          if not rbusy then
            bst_rvalid <= '0'; bst_rlast <= '0';
            if lq_n > 0 and lcyc >= lq_t(0) then
              ridx := lq_i(0); rleft := lq_l(0); rbeat := 0; rbusy := true;
              for q in 0 to 2 loop
                lq_i(q) := lq_i(q+1); lq_l(q) := lq_l(q+1); lq_t(q) := lq_t(q+1);
              end loop;
              lq_n := lq_n - 1;
            end if;
          else
            if bst_rvalid = '0' or bst_rready = '1' then
              if rbeat < rleft then
                bst_rdata  <= mem(ridx + rbeat);
                bst_rvalid <= '1';
                if rbeat = rleft - 1 then bst_rlast <= '1';
                else                      bst_rlast <= '0'; end if;
                rbeat := rbeat + 1;
              else
                bst_rvalid <= '0'; bst_rlast <= '0';
                rbusy := false;
              end if;
            end if;
          end if;
          if lq_n < 4 then bst_arready <= '1'; else bst_arready <= '0'; end if;
        end if;

        -- ---- WRITE -----------------------------------------------------
        if bst_bvalid = '1' and bst_bready = '1' then bst_bvalid <= '0'; end if;
        if not wbusy then
          if bst_awvalid = '1' and bst_awready = '1' then
            a := to_integer(unsigned(bst_awaddr));
            l := to_integer(unsigned(bst_awlen)) + 1;
            if l > 16 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst write burst of " & integer'image(l)
                   & " beats exceeds the AXI3 cap of 16" severity error;
            end if;
            if a mod BST_BEAT_B /= 0 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst write address " & integer'image(a)
                   & " is not beat aligned" severity error;
            end if;
            if a/BST_BEAT_B + l > BST_BEATS then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst write at " & integer'image(a)
                   & " runs past the modelled state memory" severity error;
            else
              widx := a / BST_BEAT_B; wbeat := l;
              wbusy := true; bst_awready <= '0'; bst_wready <= '1';
            end if;
          end if;
        else
          if bst_wvalid = '1' and bst_wready = '1' then
            for b in 0 to 31 loop
              if bst_wstrb(b) = '1' then
                mem(widx)((b+1)*8-1 downto b*8) :=
                    bst_wdata((b+1)*8-1 downto b*8);
              end if;
            end loop;
            widx  := widx + 1;
            wbeat := wbeat - 1;
            if bst_wlast = '1' or wbeat = 0 then
              wbusy := false; bst_wready <= '0'; bst_awready <= '1';
              bst_bvalid <= '1'; bst_bresp <= "00";
            end if;
          end if;
        end if;
      end if;
    end if;
  end process;
  end generate;
  -- B_CLK_SPLIT: the same slave on b_aclk, where the store's master is (R30).  Text
  -- otherwise identical to the process above.
  gbsl1 : if B_CLK_SPLIT generate
  bst_slave : process(b_aclk) is
    variable mem  : bst_mem_t := bst_mem_init;
    variable rbeat, rleft, ridx : natural := 0;
    variable wbeat, widx : natural := 0;
    variable rbusy, wbusy : boolean := false;
    type lq_nat is array (0 to 3) of natural;
    variable lq_i, lq_l, lq_t : lq_nat := (others => 0);
    variable lq_n : natural range 0 to 4 := 0;
    variable lcyc : natural := 0;
    variable a, l : natural;
    -- BST_JIT (plan 2026-12-02-jc-n2-b-movers Task 7): the jitter's generator and state.
    -- ZX81 (st*75 + 74 mod 65537); every draw is taken whether or not it is used, so the
    -- sequence depends only on the cycle count.  bdel: cycles until BVALID; bwait: a write
    -- burst's last beat is in and its response not yet given (AWREADY stays low).
    variable jst : natural := 1234;
    variable jar, jrg, jaw, jwg : boolean := false;
    variable jlat : natural := 0;
    variable bdel : natural := 0;
    variable bwait : boolean := false;
    variable ropen, wopen : natural := 0;
    impure function jdraw(n : natural) return natural is
    begin
      jst := (jst * 75 + 74) mod 65537;
      if n = 0 then return 0; end if;
      return jst mod (n + 1);
    end function;
  begin
    if rising_edge(b_aclk) then
      if BST_JIT > 0 then
        jar  := jdraw(3) = 0;                -- ARREADY low this cycle, 1 in 4
        jrg  := jdraw(3) = 0;                -- no R beat this cycle, 1 in 4
        jaw  := jdraw(3) = 0;                -- AWREADY low, 1 in 4
        jwg  := jdraw(3) = 0;                -- WREADY low, 1 in 4
        jlat := jdraw(BST_JIT);              -- this cycle's extra read latency
      end if;
      if rst = '1' then
        rbusy := false; wbusy := false; lq_n := 0;
        bwait := false; bdel := 0; ropen := 0; wopen := 0;
        bst_arready <= '1'; bst_rvalid <= '0'; bst_rlast <= '0';
        bst_awready <= '1'; bst_wready <= '0'; bst_bvalid <= '0';
      else
        -- ---- READ ------------------------------------------------------
        if BST_RD_LAT = 0 then
          if not rbusy then
            bst_rvalid <= '0'; bst_rlast <= '0';
            if bst_arvalid = '1' and bst_arready = '1' then
              a := to_integer(unsigned(bst_araddr));
              l := to_integer(unsigned(bst_arlen)) + 1;
              -- The FK33's HBM slave is AXI3: ARLEN is 4 bits, so a 17-beat
              -- burst does not fail, it silently becomes a 1-beat burst.
              if l > 16 then
                bst_bad <= bst_bad + 1;
                report "tb_llama_top: bst read burst of " & integer'image(l)
                     & " beats exceeds the AXI3 cap of 16" severity error;
              end if;
              if a mod BST_BEAT_B /= 0 then
                bst_bad <= bst_bad + 1;
                report "tb_llama_top: bst read address " & integer'image(a)
                     & " is not beat aligned" severity error;
              end if;
              if (a mod 4096) + l*BST_BEAT_B > 4096 then
                bst_bad <= bst_bad + 1;
                report "tb_llama_top: bst read burst at " & integer'image(a)
                     & " crosses a 4 KB boundary" severity error;
              end if;
              if a/BST_BEAT_B + l > BST_BEATS then
                bst_bad <= bst_bad + 1;
                report "tb_llama_top: bst read at " & integer'image(a)
                     & " runs past the modelled state memory" severity error;
              else
                ridx := a / BST_BEAT_B; rleft := l; rbeat := 0;
                rbusy := true; bst_arready <= '0';
                ropen := ropen + 1;
              end if;
            end if;
          else
            if bst_rvalid = '0' or bst_rready = '1' then
              if rbeat < rleft then
                bst_rdata  <= mem(ridx + rbeat);
                bst_rvalid <= '1';
                if rbeat = rleft - 1 then bst_rlast <= '1';
                else                      bst_rlast <= '0'; end if;
                rbeat := rbeat + 1;
              else
                bst_rvalid <= '0'; bst_rlast <= '0';
                rbusy := false; bst_arready <= '1';
                ropen := ropen - 1;
              end if;
            end if;
          end if;
        else
          -- BST_RD_LAT > 0 (plan 2026-12-02-jc-norm-wide Task 3): a PIPELINED read
          -- latency.  Up to four accepted ARs wait in a queue, each released
          -- BST_RD_LAT cycles after its accept, so back-to-back bursts overlap their
          -- latency as an HBM pseudo-channel does.  Same four refusals as above.
          lcyc := lcyc + 1;
          if bst_arvalid = '1' and bst_arready = '1' then
            a := to_integer(unsigned(bst_araddr));
            l := to_integer(unsigned(bst_arlen)) + 1;
            if l > 16 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst read burst of " & integer'image(l)
                   & " beats exceeds the AXI3 cap of 16" severity error;
            end if;
            if a mod BST_BEAT_B /= 0 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst read address " & integer'image(a)
                   & " is not beat aligned" severity error;
            end if;
            if (a mod 4096) + l*BST_BEAT_B > 4096 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst read burst at " & integer'image(a)
                   & " crosses a 4 KB boundary" severity error;
            end if;
            if a/BST_BEAT_B + l > BST_BEATS then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst read at " & integer'image(a)
                   & " runs past the modelled state memory" severity error;
            else
              lq_i(lq_n) := a / BST_BEAT_B; lq_l(lq_n) := l;
              lq_t(lq_n) := lcyc + BST_RD_LAT + jlat;
              -- in order: never due before the burst ahead of it
              if lq_n > 0 and lq_t(lq_n) < lq_t(lq_n-1) then lq_t(lq_n) := lq_t(lq_n-1); end if;
              lq_n := lq_n + 1;
              ropen := ropen + 1;
            end if;
          end if;
          if not rbusy then
            bst_rvalid <= '0'; bst_rlast <= '0';
            if lq_n > 0 and lcyc >= lq_t(0) then
              ridx := lq_i(0); rleft := lq_l(0); rbeat := 0; rbusy := true;
              for q in 0 to 2 loop
                lq_i(q) := lq_i(q+1); lq_l(q) := lq_l(q+1); lq_t(q) := lq_t(q+1);
              end loop;
              lq_n := lq_n - 1;
            end if;
          else
            if bst_rvalid = '0' or bst_rready = '1' then
              if bst_rvalid = '1' and bst_rlast = '1' then ropen := ropen - 1; end if;
              if rbeat < rleft and jrg then
                -- a gap: the previous beat (if any) was taken, so VALID may fall
                bst_rvalid <= '0'; bst_rlast <= '0';
              elsif rbeat < rleft then
                bst_rdata  <= mem(ridx + rbeat);
                bst_rvalid <= '1';
                if rbeat = rleft - 1 then bst_rlast <= '1';
                else                      bst_rlast <= '0'; end if;
                rbeat := rbeat + 1;
              else
                bst_rvalid <= '0'; bst_rlast <= '0';
                rbusy := false;
              end if;
            end if;
          end if;
          if lq_n < 4 and not jar then bst_arready <= '1'; else bst_arready <= '0'; end if;
        end if;

        -- ---- WRITE -----------------------------------------------------
        if bst_bvalid = '1' and bst_bready = '1' then
          bst_bvalid <= '0';
          wopen := wopen - 1;
          if BST_JIT > 0 then bwait := false; end if;
        end if;
        if BST_JIT > 0 and bwait then
          -- the response is owed: BVALID after bdel cycles, AWREADY low until it is taken
          bst_awready <= '0';
          if bdel > 0 then
            bdel := bdel - 1;
          elsif bst_bvalid = '0' then
            bst_bvalid <= '1'; bst_bresp <= "00";
          end if;
        elsif not wbusy then
          if BST_JIT > 0 then bst_awready <= not to_std(jaw); end if;
          if bst_awvalid = '1' and bst_awready = '1' then
            a := to_integer(unsigned(bst_awaddr));
            l := to_integer(unsigned(bst_awlen)) + 1;
            if l > 16 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst write burst of " & integer'image(l)
                   & " beats exceeds the AXI3 cap of 16" severity error;
            end if;
            if a mod BST_BEAT_B /= 0 then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst write address " & integer'image(a)
                   & " is not beat aligned" severity error;
            end if;
            if a/BST_BEAT_B + l > BST_BEATS then
              bst_bad <= bst_bad + 1;
              report "tb_llama_top: bst write at " & integer'image(a)
                   & " runs past the modelled state memory" severity error;
            else
              widx := a / BST_BEAT_B; wbeat := l;
              wbusy := true; bst_awready <= '0'; bst_wready <= '1';
              wopen := wopen + 1;
            end if;
          end if;
        else
          if BST_JIT > 0 then bst_wready <= not to_std(jwg); end if;
          if bst_wvalid = '1' and bst_wready = '1' then
            for b in 0 to 31 loop
              if bst_wstrb(b) = '1' then
                mem(widx)((b+1)*8-1 downto b*8) :=
                    bst_wdata((b+1)*8-1 downto b*8);
              end if;
            end loop;
            widx  := widx + 1;
            wbeat := wbeat - 1;
            if bst_wlast = '1' or wbeat = 0 then
              wbusy := false; bst_wready <= '0';
              if BST_JIT > 0 then
                -- BRESP DELAYED, up to 2*BST_JIT cycles past the last beat (Fable N2 advice 2:
                -- a save's response may land after the adapter's done)
                bwait := true; bdel := jdraw(2*BST_JIT); bst_awready <= '0';
              else
                bst_awready <= '1';
                bst_bvalid <= '1'; bst_bresp <= "00";
              end if;
            end if;
          end if;
        end if;
      end if;
      bst_owed <= ropen + wopen;
    end if;
  end process;
  end generate;

  -- ======================================================================
  -- N2 (plan 2026-12-02-jc-n2-b-movers Task 7).  THREE CHECKS AT THE LEVEL OF THE THING.
  --
  -- AXI STABILITY (bst_* under B_CLK_SPLIT): a VALID that was high and not taken stays high
  -- with the same address and length (AR, AW) or data (W).  The movers' yield (ar_hold) may
  -- only stop RAISING an address; withdrawing one is a protocol fault no value shows.
  --
  -- TOKEN RELEASE (B_STATE_AXI): at every tok_done rise the store is idle (bst_busy low) and
  -- the slave owes nothing (no read burst unfinished, no BRESP untaken).  D's drain is what
  -- makes this true under B_BG_MOVE; with the BRESP delays of BST_JIT a save's response can
  -- land after the B job's done, so a missing drain fails here.
  --
  -- THE B JOB ACCOUNT (run 0): each B job's cycles from its issue to its completion, from D's
  -- own ports.  BJOB lines; a job of token t > 0 is FAST when it beats the same ordinal's
  -- token-0 job by BG_SHED_MIN or more (checked against BG_EXP_FAST at the end of the run).
  -- ======================================================================
  gaxs : if B_CLK_SPLIT generate
    axs : process(b_aclk) is
      variable par, paw, pw : boolean := false;
      variable aa, aw : std_logic_vector(32 downto 0);
      variable al, wl : std_logic_vector(7 downto 0);
      variable wd : std_logic_vector(255 downto 0);
      variable n : natural := 0;
    begin
      if rising_edge(b_aclk) then
        if rst = '1' then
          par := false; paw := false; pw := false;
        else
          if par and (bst_arvalid /= '1' or bst_araddr /= aa or bst_arlen /= al) then
            n := n + 1;
            report "tb_llama_top: AXI -- bst ARVALID withdrawn or its address/length changed "
                 & "before ARREADY" severity error;
          end if;
          if paw and (bst_awvalid /= '1' or bst_awaddr /= aw or bst_awlen /= wl) then
            n := n + 1;
            report "tb_llama_top: AXI -- bst AWVALID withdrawn or its address/length changed "
                 & "before AWREADY" severity error;
          end if;
          if pw and (bst_wvalid /= '1' or bst_wdata /= wd) then
            n := n + 1;
            report "tb_llama_top: AXI -- bst WVALID withdrawn or its data changed before WREADY"
              severity error;
          end if;
          par := bst_arvalid = '1' and bst_arready = '0';
          paw := bst_awvalid = '1' and bst_awready = '0';
          pw  := bst_wvalid = '1' and bst_wready = '0';
          aa := bst_araddr; al := bst_arlen; aw := bst_awaddr; wl := bst_awlen;
          wd := bst_wdata;
        end if;
        n_bad_axs <= n;
      end if;
    end process;
  end generate;

  grel : if B_STATE_AXI generate
    rel : process(clk) is
      variable ptd : std_logic := '0';
      variable n, nrel : natural := 0;
    begin
      if rising_edge(clk) then
        if rst = '0' and tb_reset = '0' then
          if tok_done = '1' and ptd = '0' then
            nrel := nrel + 1;
            if bst_busy = '1' or bst_owed /= 0 then
              n := n + 1;
              report "tb_llama_top: TOKEN RELEASE -- tok_done rose with the state store busy ("
                   & std_logic'image(bst_busy) & ") or " & integer'image(bst_owed)
                   & " bst burst(s) owed.  The host may now read or reset over live traffic."
                severity error;
            end if;
          end if;
        end if;
        ptd := tok_done;
        n_bad_rel <= n;
      end if;
    end process;
  end generate;

  bjacct : process(clk) is
    type dur_t is array (0 to 63) of natural;
    variable dur0 : dur_t := (others => 0);
    variable cyc, t0, d : natural := 0;
    variable inb : boolean := false;
    variable tk, bi, nf : natural := 0;
    variable ptd : std_logic := '0';
  begin
    if rising_edge(clk) then
      cyc := cyc + 1;
      if rst = '0' and tb_reset = '0' and cur_run = 0 then
        if obs_issue = '1' and to_integer(obs_unit) = U_B then
          t0 := cyc; inb := true;
        end if;
        if obs_cmp = '1' and inb then
          inb := false;
          d := cyc - t0;
          if bi <= 63 then
            if tk = 0 then
              dur0(bi) := d;
            elsif d + BG_SHED_MIN <= dur0(bi) then
              nf := nf + 1;
            end if;
          end if;
          report "tb_llama_top: BJOB run 0 tok " & integer'image(tk) & " ord "
               & integer'image(bi) & " cyc " & integer'image(d)
               & " fast " & integer'image(nf);
          bi := bi + 1;
        end if;
        if tok_done = '1' and ptd = '0' then
          tk := tk + 1; bi := 0;
        end if;
      end if;
      ptd := tok_done;
      n_bg_fast <= nf;
    end if;
  end process;

  -- ======================================================================
  -- THE THREE KV AXI SLAVES.
  --
  -- One in-order server per read master with a MAXOUT-deep AR queue and a
  -- fixed KV_RD_LAT from acceptance to the first beat.  100 cycles is not
  -- HBM's real latency; it is far more than the TWO the pre-seam attn_block
  -- allowed, which is the only thing that has to be true.
  --
  -- ONE PROCESS FOR BOTH READ SLAVES.  See the note on kvm_t.
  -- ======================================================================
  kvrd : process(clk) is
    type na_t is array (0 to 15) of integer;
    type ia_t is array (0 to 1) of integer;
    type ba_t is array (0 to 1) of boolean;
    variable qa, ql : na_t := (others => 0);
    variable qh, qt, qn, tmr, beat : ia_t := (others => 0);
    variable act : ba_t := (others => false);
    variable a, l, ad, sa, off, rg, lay, hd, ps, sl : integer;
    variable byt : std_logic_vector(7 downto 0);
    variable lfsr : unsigned(15 downto 0) := x"ACE1";
    -- ACCUMULATED IN VARIABLES, published once per cycle.  A signal
    -- incremented several times inside one clock edge takes the LAST
    -- assignment, so a per-byte counter written as a signal counts CYCLES
    -- with a fault and reads as a much smaller number than the truth.
    variable nbadr, nbadd, nrb : natural := 0;
  begin
    if rising_edge(clk) then
      lfsr := lfsr(14 downto 0)
              & (lfsr(15) xor lfsr(13) xor lfsr(12) xor lfsr(10));
      if rst = '1' or tb_reset = '1' then
        qh := (others => 0); qt := (others => 0); qn := (others => 0);
        tmr := (others => 0); beat := (others => 0);
        -- NOTE the fault and traffic counters are NOT cleared here.  `rst`
        -- is asserted once per RUN, and clearing them would erase run 0's
        -- faults the moment run 1 started -- a fault counter that a later
        -- reset zeroes reports a clean run.
        act := (others => false);
        kv_arready <= "11"; kv_rvalid <= "00"; kv_rlast <= "00";
        kvm.rdclr;
      else
        -- The read mask is PER TOKEN: P9's expected set is a function of
        -- the position, so a mask carried across tokens would report token
        -- t-1's reads as token t's.
        if go = '1' then
          kvm.rdclr;
        end if;
        kv_rvalid <= "00"; kv_rlast <= "00";
        for sv in 0 to 1 loop
          -- ---- AR ----------------------------------------------------
          if kv_arvalid(sv) = '1' and kv_arready(sv) = '1' then
            a := to_integer(unsigned(
                   kv_araddr((sv+1)*KV_ADDR_W-1 downto sv*KV_ADDR_W)));
            l := to_integer(unsigned(kv_arlen((sv+1)*8-1 downto sv*8))) + 1;
            -- The FK33's HBM slave is AXI3: ARLEN is 4 bits, so a 17-beat
            -- burst does not fail, it silently becomes a 1-beat burst.  A
            -- slave that did not check would report a wrong ANSWER rather
            -- than a protocol error.
            if l > 16 then
              nbadr := nbadr + 1;
              report "tb_llama_top: KV read burst of " & integer'image(l)
                   & " beats exceeds the AXI3 cap of 16" severity error;
            end if;
            if (a mod 4096) + l*KV_BEAT_B > 4096 then
              nbadr := nbadr + 1;
              report "tb_llama_top: KV read burst at " & integer'image(a)
                   & " for " & integer'image(l) & " beats crosses 4 KB"
                severity error;
            end if;
            if a mod KV_BEAT_B /= 0 then
              nbadr := nbadr + 1;
              report "tb_llama_top: KV read address " & integer'image(a)
                   & " is not beat aligned" severity error;
            end if;
            if a + l*KV_BEAT_B > KV_NB then
              nbadr := nbadr + 1;
              report "tb_llama_top: KV read burst at " & integer'image(a)
                   & " runs past the modelled memory" severity error;
            else
              qa(sv*8 + qt(sv)) := a; ql(sv*8 + qt(sv)) := l;
              qt(sv) := (qt(sv) + 1) mod 8; qn(sv) := qn(sv) + 1;
              if qn(sv) = 1 then tmr(sv) := kv_lat; end if;
            end if;
          end if;
          if qn(sv) < 4 then kv_arready(sv) <= '1';
          else kv_arready(sv) <= '0'; end if;

          -- ---- the in-order server -----------------------------------
          if not act(sv) and qn(sv) > 0 then
            if tmr(sv) > 0 then tmr(sv) := tmr(sv) - 1;
            else act(sv) := true; beat(sv) := 0; end if;
          end if;
          if act(sv) then
            if KV_STALL /= 0
               and (to_integer(lfsr(7 downto 0)) + sv) mod KV_STALL = 0 then
              null;                      -- a gap, RVALID stays low
            else
              for c in 0 to KV_BEAT_B-1 loop
                ad := qa(sv*8 + qh(sv)) + beat(sv)*KV_BEAT_B + c;
                -- MUT_KV_STALE serves the byte one RECORD earlier: the
                -- cache is handed a plausible, well-formed record for the
                -- WRONG position.  Nothing in the AXI protocol can see it.
                if MUT_KV_STALE and ad >= KV_REC_B then sa := ad - KV_REC_B;
                else sa := ad; end if;
                if MUT_KV_ZERO then byt := (others => '0');
                else byt := kvm.rdb(sa); end if;
                kv_rdata(sv*KV_DW + (c+1)*8-1 downto sv*KV_DW + c*8) <= byt;

                -- ---- P8/P10: placement, and the served byte -----------
                -- SUB-BEAT ALIGNMENT PADDING IS LEGITIMATE AND IS EXEMPT.
                -- The bases are 16-byte aligned and a beat is 32 bytes, so
                -- the first burst of a region necessarily starts BELOW the
                -- base and the last one ends above it.  Those bytes are
                -- discarded by the realignment mux.  Exempting them is not
                -- weakening the check: a wild address is still more than one
                -- beat outside, and MEASURED, the exemption is at most 16
                -- bytes at each end here.
                rg := -1;
                if ad >= KV_K_BASE and ad < KV_K_BASE + KV_RGN_B then
                  rg := 0; off := ad - KV_K_BASE;
                elsif ad >= KV_V_BASE and ad < KV_V_BASE + KV_RGN_B then
                  rg := 1; off := ad - KV_V_BASE;
                end if;
                if rg < 0
                   and ((ad + KV_BEAT_B > KV_K_BASE and ad < KV_K_BASE)
                        or (ad >= KV_K_BASE + KV_RGN_B
                            and ad < KV_K_BASE + KV_RGN_B + KV_BEAT_B)
                        or (ad + KV_BEAT_B > KV_V_BASE and ad < KV_V_BASE)
                        or (ad >= KV_V_BASE + KV_RGN_B
                            and ad < KV_V_BASE + KV_RGN_B + KV_BEAT_B))
                then
                  rg := -2;              -- alignment padding, not a fault
                end if;
                if rg = -1 then
                  nbadr := nbadr + 1;
                  report "tb_llama_top: the KV cache read byte address "
                       & integer'image(ad) & ", which is inside neither the "
                       & "K region nor the V region, and is more than one "
                       & "beat outside both" severity error;
                elsif rg >= 0 then
                  ps  := (off / KV_REC_B) mod MAXPOS;
                  hd  := ((off / KV_REC_B) / MAXPOS) mod KV_NKVH;
                  lay := ((off / KV_REC_B) / MAXPOS) / KV_NKVH;
                  sl  := kv_slot(rg, lay, hd, ps);
                  -- A record at or past the CURRENT position is legitimately
                  -- OVER-FETCHED: REC_B is 80 and a beat is 32, so the tail
                  -- beat of a run reaches into the next record.  Those bytes
                  -- are discarded by the engine and are being written by this
                  -- same job, so comparing them would be a race.  Only bytes
                  -- of a record from an EARLIER token are checked.
                  -- WHICH MASTER FETCHED IT.  Index 0 is the K stream and
                  -- index 1 is the V stream (rtl/attn_kv_axi.vhd's port
                  -- comment), and K and V are separate regions with separate
                  -- bases.  Without this a swap of the two bases is a pure
                  -- relabelling that every other check here agrees with.
                  if rg /= sv then
                    nbadr := nbadr + 1;
                    report "tb_llama_top: KV read master " & integer'image(sv)
                         & " (0 is K, 1 is V) fetched byte "
                         & integer'image(ad) & ", which is in the "
                         & integer'image(rg) & " region." severity error;
                  end if;
                  -- THE COVERAGE MASK IS MARKED FOR EVERY DECODED BYTE,
                  -- INCLUDING RECORDS AT OR PAST cur_pos.  An earlier version
                  -- marked it only for `ps < cur_pos`, which made P9's second
                  -- half -- "the sweep must NOT fully read the record at
                  -- cur_pos" -- unable to fire at all: the slots it tests
                  -- were the only ones never marked.  A dead branch in a
                  -- checker is worse than no branch, because it reads as
                  -- coverage.  Over-fetch marks at most one beat of the next
                  -- record, so a FULL record at cur_pos is still a genuine
                  -- read of it.
                  kvm.rdmk(sl*KV_REC_B + (off mod KV_REC_B));
                  if ps < to_integer(obs_tok_pos) then
                    if lay /= cur_lay then
                      nbadr := nbadr + 1;
                      report "tb_llama_top: the KV cache read layer "
                           & integer'image(lay) & " while the attention job "
                           & "in flight is layer " & integer'image(cur_lay)
                        severity error;
                    end if;
                    -- P10b: a record byte from an EARLIER position that was
                    -- never written must never be served.  Only the format's
                    -- real bytes are checked -- the NBLK block exponents and
                    -- the HEAD_DIM mantissas -- because the record's 16-byte
                    -- header chunk is zero-PADDED and the padding may or may
                    -- not carry a write strobe.
                    if ((off mod KV_REC_B) < KV_NBLK
                        or (off mod KV_REC_B) >= KV_CH_B)
                       and not kvm.shhas(sl*KV_REC_B + (off mod KV_REC_B))
                    then
                      nbadd := nbadd + 1;
                      report "tb_llama_top: the KV cache was served byte "
                           & integer'image(off mod KV_REC_B) & " of the "
                           & "record at (region " & integer'image(rg)
                           & ", layer " & integer'image(lay) & ", head "
                           & integer'image(hd) & ", pos " & integer'image(ps)
                           & "), and no token ever wrote that byte."
                        severity error;
                    end if;
                    if kvm.shhas(sl*KV_REC_B + (off mod KV_REC_B))
                       and byt /= kvm.shr(sl*KV_REC_B + (off mod KV_REC_B))
                    then
                      nbadd := nbadd + 1;
                      report "tb_llama_top: the KV cache was served byte "
                           & integer'image(off mod KV_REC_B) & " of the "
                           & "record (region " & integer'image(rg)
                           & ", layer " & integer'image(lay) & ", head "
                           & integer'image(hd) & ", pos " & integer'image(ps)
                           & ") and it is not the byte that record was "
                           & "written with." severity error;
                    end if;
                  end if;
                end if;
              end loop;
              nrb := nrb + 1;
              kv_rvalid(sv) <= '1';
              if beat(sv) = ql(sv*8 + qh(sv))-1 then kv_rlast(sv) <= '1'; end if;
              beat(sv) := beat(sv) + 1;
              if beat(sv) = ql(sv*8 + qh(sv)) then
                act(sv) := false;
                qh(sv) := (qh(sv) + 1) mod 8; qn(sv) := qn(sv) - 1;
                tmr(sv) := kv_lat;
              end if;
            end if;
          end if;
        end loop;
      end if;
      kv_bad_rd  <= nbadr;
      kv_bad_dat <= nbadd;
      kv_n_rbeat <= nrb;
    end if;
  end process;

  -- ======================================================================
  -- THE KV WRITE SLAVE, AND THE ONE MODELLING DECISION THAT MATTERS.
  --
  -- Beats are NOT committed when they are accepted on W.  They are held and
  -- committed at the instant BVALID is returned, which is what AXI actually
  -- promises and the whole reason C spec 2.7 says `done` must wait for it.
  -- A slave that committed at W time makes the write visible to the read
  -- masters early and the `kv_wr_idle` gate becomes untestable: MEASURED by
  -- TRACK C-SEAM, whose first slave did exactly that and whose mutation of
  -- that gate SURVIVED for the wrong reason.  MUT_KV_NO_BRESP reinstates the
  -- weak slave ON PURPOSE, as the control for that claim.
  -- ======================================================================
  kvwr : process(clk) is
    type na_t is array (0 to 7) of integer;
    type pa_t is array (0 to 127) of integer;
    type pd_t is array (0 to 127) of std_logic_vector(KV_DW-1 downto 0);
    type ps_t is array (0 to 127) of std_logic_vector(KV_DW/8-1 downto 0);
    variable a, l, beat : integer := 0;
    variable inw : boolean := false;
    variable btm, bct : na_t := (others => 0);
    variable bn, awt : integer := 0;
    variable lfsr : unsigned(15 downto 0) := x"BEEF";
    variable p_a : pa_t := (others => 0);
    variable p_d : pd_t := (others => (others => '0'));
    variable p_s : ps_t := (others => (others => '0'));
    variable p_h, p_t, p_n : integer := 0;
    -- NOT `nb`: VHDL is case-insensitive and KV_NB is the memory size.  A
    -- process variable spelled `nb` would shadow a constant spelled `NB`.
    variable wbeats : integer := 0;
    variable ndrop  : integer := 0;
    variable ad, off, rg, lay, hd, ps2, sl : integer;
    -- Accumulated in a variable and published once per cycle; see the note
    -- in the read slave.
    variable nbadw : natural := 0;

    -- TWO PROCEDURES, AND THE SPLIT IS THE WHOLE POINT.
    --
    -- `note_beat` runs when the master's W beat is ACCEPTED.  At that instant
    -- the record's content is known: the master has handed it over.  It goes
    -- into the SHADOW, and the placement check (P7) runs there.
    --
    -- `mem_beat` runs when BVALID is returned, and it is the only thing that
    -- writes the modelled memory.  That is what AXI promises -- a write is
    -- ordered against nothing until its BRESP.
    --
    -- The FIRST version of this bench did both in one procedure at BVALID,
    -- and P11 was BLIND because of it: with `kv_wr_idle` ungated the record
    -- is neither in memory NOR in the shadow when `done` fires, so comparing
    -- them found two zeros and agreed.  A check whose two sides move together
    -- cannot see the thing between them.  Same family as C-SEAM's 7.5, one
    -- level up: model the ordering the spec gives you, on BOTH sides.
    procedure mem_beat(pa : integer;
                       pdv : std_logic_vector(KV_DW-1 downto 0);
                       psv : std_logic_vector(KV_DW/8-1 downto 0)) is
    begin
      for c in 0 to KV_BEAT_B-1 loop
        if psv(c) = '1' then
          kvm.wrb(pa + c, pdv((c+1)*8-1 downto c*8));
        end if;
      end loop;
    end procedure;

    procedure note_beat(pa : integer;
                        pdv : std_logic_vector(KV_DW-1 downto 0);
                        psv : std_logic_vector(KV_DW/8-1 downto 0)) is
      variable ad2, off2, rg2, lay2, hd2, ps3, sl2 : integer;
    begin
      for c in 0 to KV_BEAT_B-1 loop
        if psv(c) = '1' then
          ad2 := pa + c;
          rg2 := -1;
          if ad2 >= KV_K_BASE and ad2 < KV_K_BASE + KV_RGN_B then
            rg2 := 0; off2 := ad2 - KV_K_BASE;
          elsif ad2 >= KV_V_BASE and ad2 < KV_V_BASE + KV_RGN_B then
            rg2 := 1; off2 := ad2 - KV_V_BASE;
          end if;
          if rg2 < 0 then
            nbadw := nbadw + 1;
            report "tb_llama_top: a KV record byte was written to address "
                 & integer'image(ad2) & ", inside neither region"
              severity error;
          else
            ps3  := (off2 / KV_REC_B) mod MAXPOS;
            hd2  := ((off2 / KV_REC_B) / MAXPOS) mod KV_NKVH;
            lay2 := ((off2 / KV_REC_B) / MAXPOS) / KV_NKVH;
            sl2  := kv_slot(rg2, lay2, hd2, ps3);
            if ps3 /= to_integer(obs_tok_pos) or lay2 /= cur_lay then
              nbadw := nbadw + 1;
              report "tb_llama_top: a KV record byte landed at (region "
                   & integer'image(rg2) & ", layer " & integer'image(lay2)
                   & ", head " & integer'image(hd2) & ", pos "
                   & integer'image(ps3) & ") while token position "
                   & integer'image(to_integer(obs_tok_pos))
                   & " of attention layer " & integer'image(cur_lay)
                   & " was running.  C spec 2.2's address equation, "
                   & "evaluated independently here." severity error;
            end if;
            kvm.shw(sl2*KV_REC_B + (off2 mod KV_REC_B),
                    pdv((c+1)*8-1 downto c*8));
          end if;
        end if;
      end loop;
    end procedure;
  begin
    if rising_edge(clk) then
      lfsr := lfsr(14 downto 0)
              & (lfsr(15) xor lfsr(13) xor lfsr(12) xor lfsr(10));
      if rst = '1' or tb_reset = '1' then
        inw := false; beat := 0; bn := 0; wbeats := 0; awt := 0;
        p_h := 0; p_t := 0; p_n := 0; ndrop := 0;   -- nbadw is NOT cleared
        kv_awready <= '1'; kv_wready <= '0'; kv_bvalid <= '0';
      else
        kv_bvalid <= '0';
        -- ---- AW ------------------------------------------------------
        if KV_AW_LAT /= 0 and not inw then
          if awt < KV_AW_LAT then awt := awt + 1; kv_awready <= '0';
          else kv_awready <= '1'; end if;
        end if;
        if kv_awvalid = '1' and kv_awready = '1' then
          a := to_integer(unsigned(kv_awaddr));
          l := to_integer(unsigned(kv_awlen)) + 1;
          if l > 16 then
            nbadw := nbadw + 1;
            report "tb_llama_top: KV write burst of " & integer'image(l)
                 & " beats exceeds the AXI3 cap" severity error;
          end if;
          if (a mod 4096) + l*KV_BEAT_B > 4096 then
            nbadw := nbadw + 1;
            report "tb_llama_top: KV write burst at " & integer'image(a)
                 & " crosses 4 KB" severity error;
          end if;
          if a mod KV_BEAT_B /= 0 or a + l*KV_BEAT_B > KV_NB then
            nbadw := nbadw + 1;
            report "tb_llama_top: KV write address " & integer'image(a)
                 & " is misaligned or out of range" severity error;
          end if;
          inw := true; beat := 0; wbeats := 0; awt := 0;
          kv_awready <= '0'; kv_wready <= '1';
        end if;
        -- ---- W -------------------------------------------------------
        if inw then
          if KV_STALL /= 0
             and to_integer(lfsr(7 downto 0)) mod KV_STALL = 0 then
            kv_wready <= '0';
          else
            kv_wready <= '1';
          end if;
          if kv_wvalid = '1' and kv_wready = '1' then
            p_a(p_t) := a + beat*KV_BEAT_B;
            p_d(p_t) := kv_wdata;
            p_s(p_t) := kv_wstrb;
            -- The record's content is known HERE, at W acceptance.
            note_beat(p_a(p_t), p_d(p_t), p_s(p_t));
            if MUT_KV_NO_BRESP then
              mem_beat(p_a(p_t), p_d(p_t), p_s(p_t));
            end if;
            p_t := (p_t + 1) mod 128; p_n := p_n + 1;
            wbeats := wbeats + 1;
            assert p_n <= 128
              report "tb_llama_top: the uncommitted-write ring overflowed"
              severity failure;
            beat := beat + 1;
            if kv_wlast = '1' then
              inw := false; kv_wready <= '0';
              if KV_AW_LAT = 0 then kv_awready <= '1'; end if;
              assert bn < 8
                report "tb_llama_top: more than 8 KV write bursts outstanding"
                severity failure;
              btm(bn) := KV_WR_LAT; bct(bn) := wbeats; bn := bn + 1;
              kv_n_wrec <= kv_n_wrec + 1;
            end if;
          end if;
        end if;
        -- ---- B, and the COMMIT that goes with it ----------------------
        if bn > 0 then
          if btm(0) > 0 then
            btm(0) := btm(0) - 1;
          else
            kv_bvalid <= '1';
            -- MUT_KV_DROP_REC discards the SECOND write burst of the run.
            -- BRESP is still returned, so the master is told the record
            -- landed.  That is the shape of a record that vanishes.
            ndrop := ndrop + 1;
            for k in 0 to 15 loop
              if k < bct(0) then
                if not (MUT_KV_DROP_REC and ndrop = 2) then
                  if not MUT_KV_NO_BRESP then
                    mem_beat(p_a(p_h), p_d(p_h), p_s(p_h));
                  end if;
                end if;
                p_h := (p_h + 1) mod 128; p_n := p_n - 1;
              end if;
            end loop;
            for i in 0 to 6 loop btm(i) := btm(i+1); bct(i) := bct(i+1); end loop;
            bn := bn - 1;
          end if;
        end if;
      end if;
      kv_bad_wr <= nbadw;
    end if;
  end process;

  -- ======================================================================
  -- P11 -- C spec 2.7 AT THE INTEGRATION LEVEL.  At the instant subsystem C
  -- reports a completion, token t+1 is entitled to read this token's records
  -- through a DIFFERENT master, and AXI orders nothing between masters.  So
  -- they must be IN MEMORY now, not merely accepted on W.
  -- ======================================================================
  kvbr : process(clk) is
    variable lu : integer := -1;
    variable ad : integer;
    variable nbr : natural := 0;
  begin
    if rising_edge(clk) then
      if rst = '1' or tb_reset = '1' then
        lu := -1;   -- nbr is NOT cleared; see the read slave
      else
        if obs_issue = '1' then lu := to_integer(obs_unit); end if;
        if obs_cmp = '1' and lu = U_C and KV_AXI then
          for rg in 0 to 1 loop
            for h in 0 to KV_NKVH-1 loop
              for b in 0 to KV_NBLK-1 loop
                ad := kv_addr(rg, cur_lay, h, to_integer(obs_tok_pos)) + b;
                if kvm.rdb(ad)
                   /= kvm.shr(kv_slot(rg, cur_lay, h,
                                      to_integer(obs_tok_pos))*KV_REC_B + b)
                then
                  nbr := nbr + 1;
                  report "tb_llama_top: subsystem C reported a completion "
                       & "for position "
                       & integer'image(to_integer(obs_tok_pos))
                       & " with its record (region " & integer'image(rg)
                       & ", head " & integer'image(h) & ") block exponent "
                       & integer'image(b) & " not yet in memory.  C spec "
                       & "2.7: the next token reads it through another master."
                    severity error;
                end if;
              end loop;
            end loop;
          end loop;
        end if;
      end if;
      kv_bad_bresp <= nbr;
    end if;
  end process;

  -- ======================================================================
  -- THE ATTENTION LAYER OF THE JOB IN FLIGHT, derived independently.
  -- `rtl/llama_top.vhd` computes it from the descriptor's block ordinal;
  -- this counts OP_C_JOB issues within the token.  Two derivations of the
  -- same quantity from two different sources, which is what makes the write
  -- placement check below a check rather than a restatement.
  -- ======================================================================
  layp : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '1' or tb_reset = '1' or go = '1' then
        n_cjob  <= 0;
        cur_lay <= 0;
      elsif obs_issue = '1' and to_integer(obs_unit) = U_C then
        cur_lay <= n_cjob;
        n_cjob  <= n_cjob + 1;
      end if;
    end if;
  end process;

  -- The last exponent the lock captured for R_X, from the observation face.
  rx_track : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '0' and tb_reset = '0' and obs_cmp = '1'
         and obs_dst = to_unsigned(R_X, 8) then
        last_rx_exp <= to_integer(obs_cmp_exp);
      end if;
    end if;
  end process;

  trace : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '0' and tb_reset = '0' and obs_cmp = '1' and n_cmp < 1024 then
        tr_exp(cur_run)(n_cmp) <= to_integer(obs_cmp_exp);
        tr_sum(cur_run)(n_cmp) <= to_integer(obs_wsum(30 downto 0));
      end if;
    end if;
  end process;

  -- ======================================================================
  -- THE AXI READ SLAVES, one per weight port.  INCR bursts only, one burst in
  -- flight per port, `rvalid` held until `rready`.
  -- ======================================================================
  slaves : for p in 0 to A_NPORTS-1 generate
    signal aw    : unsigned(31 downto 0) := (others => '0');
    signal beats : natural := 0;
    signal act   : std_logic := '0';
  begin
    m_arready(p) <= not act;

    slv : process(clk) is
    begin
      if rising_edge(clk) then
        if rst = '1' then
          act <= '0'; beats <= 0; m_rvalid(p) <= '0'; m_rlast(p) <= '0';
        elsif act = '0' then
          m_rvalid(p) <= '0';
          m_rlast(p)  <= '0';
          if m_arvalid(p) = '1' then
            assert m_arburst((p+1)*2-1 downto p*2) = "01"
              report "tb_llama_top: port " & integer'image(p)
                   & " issued a burst that is not INCR" severity failure;
            aw    <= unsigned(m_araddr((p+1)*32-1 downto p*32));
            beats <= to_integer(unsigned(m_arlen((p+1)*8-1 downto p*8))) + 1;
            act   <= '1';
          end if;
        else
          if m_rvalid(p) = '0' or m_rready(p) = '1' then
            if beats > 0 then
              m_rdata((p+1)*128-1 downto p*128)
                <= wword_at(p, to_integer(aw));
              m_rvalid(p) <= '1';
              if beats = 1 then m_rlast(p) <= '1';
              else              m_rlast(p) <= '0'; end if;
              aw    <= aw + 16;
              beats <= beats - 1;
            else
              m_rvalid(p) <= '0';
              m_rlast(p)  <= '0';
              act         <= '0';
            end if;
          end if;
        end if;
      end if;
    end process;
  end generate;

  -- ======================================================================
  -- THE DESCRIPTOR MEMORY.  `d_rdata` is 'X' whenever `d_rvalid` is low, so a
  -- walker sampling on the wrong cycle poisons its shadow instead of being
  -- right by luck.  Lifted from sim/tb_seq_desc_fetch.vhd.
  -- ======================================================================
  uram : process(clk) is
    type pipe_t is array (0 to 63) of natural;
    variable addr_p : pipe_t := (others => 0);
    variable vld_p  : std_logic_vector(0 to 63) := (others => '0');
    variable L      : natural;
    variable a      : natural;
  begin
    if rising_edge(clk) then
      L := uram_lat;
      if L < 1 then L := 1; end if;
      if L > 63 then L := 63; end if;
      for i in 63 downto 1 loop
        addr_p(i) := addr_p(i-1);
        vld_p(i)  := vld_p(i-1);
      end loop;
      if d_ren = '1' then addr_p(0) := to_integer(d_raddr);
      else                addr_p(0) := 0; end if;
      vld_p(0) := d_ren;

      if vld_p(L-1) = '1' then
        a := addr_p(L-1);
        d_rvalid <= '1';
        if a < NSTEP*8 then
          d_rdata <= TBL(a);
        else
          d_rdata <= (others => 'X');
        end if;
      else
        d_rvalid <= '0';
        d_rdata  <= (others => 'X');
      end if;
    end if;
  end process;

  -- ======================================================================
  -- THE RELEASE MASK.  The host supplies it, per step, at the CHECK instant.
  -- seq_opdec finding (3): it is a whole-table liveness property and the
  -- descriptor format has no field for it.
  -- ======================================================================
  rel_mask <= PLAN(n_chk).rel when n_chk < NSTEP else (others => '0');

  -- The per-STEP counters are per TOKEN, not per RUN.  `go` clears them.
  -- Before NTOK existed a run was one token and `tb_reset` was enough; with
  -- a token loop, leaving `n_chk` running past NSTEP publishes an all-zero
  -- release mask for token 1 and the walker refuses at err_code 3, which
  -- reads exactly like a DUT fault and is the bench's own bookkeeping.
  chkcnt : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '1' or tb_reset = '1' or go = '1' then
        n_chk <= 0;
      elsif d_ren = '0' and busy = '1' then
        null;
      end if;
      -- chk_req is internal to the DUT; the observable proxy is that opdec
      -- consumes exactly one rel_mask per step, in order.  `obs_issue` is one
      -- step later than the check, so the mask is advanced on the ISSUE and
      -- the plan index is the step about to be checked NEXT.  A mismatch
      -- shows up as a lock violation, which P3 already fails on.
      if rst = '0' and tb_reset = '0' and obs_issue = '1' then
        n_chk <= n_chk + 1;
      end if;
    end if;
  end process;

  -- ======================================================================
  -- P1: THE SCHEDULE.  Every issue, against the plan.
  -- ======================================================================
  sched : process(clk) is
    variable p : plan_step_t;
  begin
    if rising_edge(clk) then
      if rst = '1' or tb_reset = '1' or go = '1' then
        n_issue <= 0;
        n_cmp   <= 0;
      else
        if obs_issue = '1' then
          if n_issue >= NSTEP then
            n_bad_sched <= n_bad_sched + 1;
            report "tb_llama_top: issue " & integer'image(n_issue)
                 & " is past the end of a " & integer'image(NSTEP)
                 & "-step table." severity error;
          else
            p := PLAN(n_issue);
            if to_integer(obs_opcode) /= p.opcode then
              n_bad_sched <= n_bad_sched + 1;
              report "tb_llama_top: step " & integer'image(n_issue)
                   & " issued opcode " & integer'image(to_integer(obs_opcode))
                   & ", plan says " & integer'image(p.opcode)
                severity error;
            end if;
            if to_integer(obs_unit) /= p.unit then
              n_bad_sched <= n_bad_sched + 1;
              report "tb_llama_top: step " & integer'image(n_issue)
                   & " issued to unit " & integer'image(to_integer(obs_unit))
                   & ", plan says " & integer'image(p.unit)
                severity error;
            end if;
            if to_integer(obs_dst) /= p.dst then
              n_bad_sched <= n_bad_sched + 1;
              report "tb_llama_top: step " & integer'image(n_issue)
                   & " wrote region " & integer'image(to_integer(obs_dst))
                   & ", plan says " & integer'image(p.dst)
                severity error;
            end if;
            if to_integer(obs_step) /= n_issue then
              n_bad_sched <= n_bad_sched + 1;
              report "tb_llama_top: step index " & integer'image(to_integer(obs_step))
                   & " at issue number " & integer'image(n_issue)
                   & ".  The walker and the plan have desynchronised."
                severity error;
            end if;
          end if;
          n_issue <= n_issue + 1;
        end if;
        if obs_cmp = '1' then n_cmp <= n_cmp + 1; end if;
      end if;
    end if;
  end process;

  -- ======================================================================
  -- P6: NEITHER OPERAND OF THE RESIDUAL MAY SHIFT OUT.
  --
  -- The residual is a BFP add.  `seq_vec_res` aligns X and ER by exponent, so
  -- if the two exponents differ by more than the mantissa width the smaller
  -- operand is shifted entirely away and the sum IGNORES it.  The machine
  -- then sequences the whole token, every handshake is honoured, every
  -- determinism property holds, and half the arithmetic never happened.
  --
  -- This is not hypothetical.  With the wide synthetic `w_exp` the schedule
  -- originally carried, subsystem A published exponent 19 for the step that
  -- produces ER while the residual stream sat at 3.  It was found by
  -- swapping subsystem B's implementation and seeing region R_Y's fingerprint
  -- change while region R_X's did not, which is a much more roundabout
  -- instrument than this one.
  -- ======================================================================
  -- TP PHASE 1 (2026-12-04): A THREE-OPERAND ADD'S MIXER OUTPUT IS y0 + y1, so its scale is the
  -- COARSER partial's (the smaller exponent: an exponent counts fractional bits).  P6 then
  -- compares x with min(e_y0, e_y1), not with e_y0 alone: one die's half can legitimately be
  -- small (MEASURED in tb_llama_top_tp's first runs: x -10, y0 7, y1 3 at block 2's mixer, the
  -- add's output equal to x within 2 LSB and bit-exact to the C reference; the PP-shaped check
  -- flagged y0 alone).  The y1 exponent is the RX observation's at the last RX job's done;
  -- an RX job not yet consumed by an add marks the next add as three-operand (the TP program
  -- puts half 1's RX job immediately before its VEC_RES3).  Half partials beyond the gap are
  -- COUNTED and printed (n_tp_part_gap), not failed.  Without TP_RES3 nothing here changes.
  tp_rx_track : process(clk) is
    type e2_t is array (0 to 1) of integer;
    variable rxe_l : e2_t := (0, 0);
    variable nadd  : natural := 0;
  begin
    if rising_edge(clk) then
      if rst = '0' and tb_reset = '0' and TP_RES3 and TP_LINK then
        -- phase 3: every add is three-operand and the slots alternate 0, 1 (mixer, FFN), so
        -- the next add's peer exponent is its slot's, delivered by the wrapper's rx_set
        -- before the add can start (the barrier)
        for s in 0 to 1 loop
          if tpl_rx_set(s) = '1' then rxe_l(s) := to_integer(signed(tpl_rx_set_exp)); end if;
        end loop;
        if obs_res_take = '1' then nadd := nadd + 1; end if;
        tp_rx_pend    <= '1';
        tp_rx_lastexp <= rxe_l(nadd mod 2);
      elsif rst = '0' and tb_reset = '0' and TP_RES3 then
        if tp_rx_done = '1' then
          tp_rx_pend  <= '1';
          tp_rx_lastexp <= to_integer(tp_rx_exp);
        elsif obs_res_take = '1' then
          tp_rx_pend <= '0';
        end if;
      end if;
    end if;
  end process;

  resexp : process(clk) is
    variable d, eyb, np : integer;
  begin
    if rising_edge(clk) then
      if rst = '0' and tb_reset = '0' and obs_res_take = '1' then
        eyb := to_integer(obs_res_eb);
        if TP_RES3 and tp_rx_pend = '1' then
          np := 0;
          if abs(to_integer(obs_res_ea) - eyb) > MANT_W-2 then np := np + 1; end if;
          if abs(to_integer(obs_res_ea) - tp_rx_lastexp) > MANT_W-2 then np := np + 1; end if;
          n_tp_part_gap <= n_tp_part_gap + np;
          if tp_rx_lastexp < eyb then eyb := tp_rx_lastexp; end if;
        end if;
        d := to_integer(obs_res_ea) - eyb;
        if d < 0 then d := -d; end if;
        -- THE GAP AT EVERY RESIDUAL, NOT ONLY THE ONES THAT FAIL.  The
        -- failing ones say a residual discarded an operand; the whole series
        -- says whether the gap is a step, a random walk or a trend, and that
        -- is the difference between a stimulus artefact and a design hole.
        -- One line per residual, so it is behind VERBOSE like the rest.
        if VERBOSE then
          report "tb_llama_top: RESGAP issue " & integer'image(n_issue)
               & " ea " & integer'image(to_integer(obs_res_ea))
               & " eb " & integer'image(to_integer(obs_res_eb))
               & " gap " & integer'image(d)
            severity note;
        end if;
        if d > MANT_W-2 and not STIM_FATAL then
          n_gap_res <= n_gap_res + 1;
          report "tb_llama_top: RESGAP_COUNTED step " & integer'image(n_issue)
               & " exponents " & integer'image(to_integer(obs_res_ea))
               & " and " & integer'image(eyb) & " (" & integer'image(d)
               & " apart; STIM_FATAL false, counted, not failed)"
            severity note;
        elsif d > MANT_W-2 then
          n_bad_res <= n_bad_res + 1;
          report "tb_llama_top: the residual at step " & integer'image(n_issue)
               & " has operand exponents " & integer'image(to_integer(obs_res_ea))
               & " and " & integer'image(eyb)
               & ", " & integer'image(d) & " apart against a "
               & integer'image(MANT_W) & "-bit mantissa.  One operand shifts "
               & "out ENTIRELY: this add ignores half its input."
            severity error;
        end if;
      end if;
    end if;
  end process;

  -- ======================================================================
  -- THE MAGNITUDE SERIES.  Observability, NOT a property -- there is no
  -- threshold here and nothing fails because of it.
  --
  -- It exists because the exponent series alone is misleading in the one
  -- direction that matters.  With the real `rmsnorm_rs` on the norm op the
  -- residual stream's exponent pins at -1 and holds for thirty blocks, which
  -- is exactly the bounded series a working design would show, and it is
  -- bounded because R_XN is all zeros and the machine has stopped computing.
  -- `log2 rms` of the norm's INPUT is the quantity every real normaliser's
  -- window is stated in, so it is the one that says whether the design is
  -- inside the range its arithmetic works over.  PART 5 and PART 6 of
  -- docs/debugging/2026-08-28_llama-top-first-seams.md.
  --
  -- `ieee.math_real` here and NOT in the RTL: the top level publishes the
  -- integer sum of squares and this turns it into an octave count.
  -- ======================================================================
  normmag : process(clk) is
    -- `to_integer` would OVERFLOW here.  The sum of squares reaches
    -- 64 * 2**30 = 2**36 and VHDL's integer is 32-bit, so the conversion has
    -- to go bit by bit into a real.  Same class as the `idx*7919` overflow in
    -- PART 2's traps: a run-time abort from inside the stimulus, which reads
    -- like broken RTL.
    function ureal(u : unsigned) return real is
      variable r : real := 0.0;
    begin
      for i in u'range loop
        if u(i) = '1' then r := r + 2.0**i; end if;
      end loop;
      return r;
    end function;
    variable q : real;
  begin
    if rising_edge(clk) then
      if rst = '0' and tb_reset = '0' and obs_norm_pub = '1' then
        n_norm <= n_norm + 1;
        if VERBOSE then
          if obs_norm_ssq = 0 then
            report "tb_llama_top: NORMMAG norm " & integer'image(n_norm)
                 & " run " & integer'image(cur_run)
                 & " xe " & integer'image(to_integer(obs_norm_exp))
                 & " log2rms -inf  THE NORM INPUT IS ALL ZEROS"
              severity note;
          else
            q := 0.5 * log2(ureal(obs_norm_ssq)
                            / real(to_integer(obs_norm_n)))
                 - real(to_integer(obs_norm_exp));
            report "tb_llama_top: NORMMAG norm " & integer'image(n_norm)
                 & " run " & integer'image(cur_run)
                 & " xe " & integer'image(to_integer(obs_norm_exp))
                 & " log2rms " & real'image(q)
              severity note;
          end if;
        end if;
      end if;
    end if;
  end process;

  -- ======================================================================
  -- P3: seam faults.  Checked continuously, not only at the end, so the
  -- report names the step it happened on.
  -- ======================================================================
  faults : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '0' then
        assert err_gate_drop = '0'
          report "tb_llama_top: the region lock dropped a write.  See the "
               & "llama_top report above for the region." severity failure;
        assert err_e_coll = '0'
          report "tb_llama_top: OP_E_COLL was issued at NCARDS = 1."
          severity failure;
        assert err_lost_beat = '0'
          report "tb_llama_top: an un-stallable producer beat was lost."
          severity failure;
        assert err = '0'
          report "tb_llama_top: the walker raised err_code x"
               & integer'image(to_integer(unsigned(err_code)))
               & " at step " & integer'image(to_integer(err_step))
          severity failure;
      end if;
    end if;
  end process;

  -- ======================================================================
  -- THE DRIVER
  -- ======================================================================
  drv : process is
    variable lat : natural;

    procedure preload(t : natural) is
    begin
      -- The token embedding into R_X.  Written through the host port, which
      -- is the only writer the region lock does not police -- the lock's
      -- window belongs to a JOB and this is before any job exists.
      for i in 0 to SHAPE.hidden-1 loop
        wait until rising_edge(clk);
        hw_we   <= '1';
        hw_reg  <= R_X;
        hw_addr <= i;
        hw_data <= to_signed(embed(i, t), MANT_W);
      end loop;
      wait until rising_edge(clk);
      hw_we <= '0';
    end procedure;

    procedure dump(variable r : out res_t) is
    begin
      for i in 0 to REGMAX-1 loop
        dhr_reg  <= R_X;
        dhr_addr <= i;
        wait until rising_edge(clk);
        wait for 0.1 ns;
        r(i) := to_integer(hr_data);
      end loop;
    end procedure;

    file     rfh : text;
    variable rfo : boolean := false;
    procedure rx_ref_token(tk : natural; r : res_t) is
      variable l, lr : line;
      variable id, v, nb : integer;
      variable ok : file_open_status;
    begin
      if SMP_EN then id := to_integer(smp_token); else id := -1; end if;
      if RX_DUMP /= "" then
        if not rfo then file_open(ok, rfh, RX_DUMP, write_mode); rfo := true; end if;
        write(l, id);
        for i in 0 to SHAPE.hidden-1 loop write(l, ' '); write(l, r(i)); end loop;
        writeline(rfh, l);
      end if;
      if RX_REF /= "" then
        lr := rx_ref_line(tk);
        nb := 0;
        read(lr, v);
        if v /= id then
          nb := nb + 1;
          report "tb_llama_top: RX_REF token " & integer'image(tk) & " id "
               & integer'image(id) & ", the reference has " & integer'image(v) severity error;
        end if;
        for i in 0 to SHAPE.hidden-1 loop
          read(lr, v);
          if v /= r(i) then nb := nb + 1; end if;
        end loop;
        if nb > 0 then
          report "tb_llama_top: RX_REF token " & integer'image(tk) & ": "
               & integer'image(nb) & " of " & integer'image(SHAPE.hidden + 1)
               & " values differ from " & RX_REF severity error;
        else
          report "tb_llama_top: RX_REF token " & integer'image(tk) & " id " & integer'image(id)
               & " and R_X equal the reference element for element" severity note;
        end if;
        n_bad_ref <= n_bad_ref + nb;
      end if;
    end procedure;
    variable rv : res_t;
    variable ncap : natural := 0;
    variable nz : natural;
    variable full : boolean;
    variable ncov : natural := 0;
    -- TOKCYC: the token's cycles, go to tok_done (a measurement line, checks nothing)
    variable t_go : time := 0 ns;
  begin
    report "tb_llama_top: shape blocks=" & integer'image(SHAPE.blocks)
         & " attn_interval=" & integer'image(SHAPE.attn_interval)
         & " hidden=" & integer'image(SHAPE.hidden)
         & " ffn=" & integer'image(SHAPE.ffn)
         & " -> " & integer'image(NSTEP) & " descriptors, "
         & integer'image(n_gdn_blocks(SHAPE)) & " GDN blocks, "
         & integer'image(n_attn_blocks(SHAPE)) & " attention blocks"
      severity note;

    for run in 0 to NRUNS-1 loop
      -- Latencies 1, 2, 5, 11, ... : a fast memory that gets the prefetch
      -- ahead of the units, and a slow one that starves the walker.
      case run is
        when 0 => lat := 1;
        when 1 => lat := 2;
        when 2 => lat := 5;
        when others => lat := 3 + 4*run;
      end case;
      uram_lat <= lat;
      -- The KV read latency moves with the run too.  A skew sweep that
      -- varied only the descriptor memory would leave the whole cache path
      -- at one timing and P2 would say nothing about it.
      case run is
        when 0 => kv_lat <= KV_RD_LAT;
        when 1 => kv_lat <= 7;
        when 2 => kv_lat <= 4*KV_RD_LAT + 3;
        when others => kv_lat <= 11 + 37*run;
      end case;
      cur_run  <= run;

      if NEWSEQ and run > 0 then
        tb_seq_rst <= '1';
        tb_reset   <= '1';
        go         <= '0';
        tok_ack    <= '0';
        wait until rising_edge(clk);
        tb_seq_rst <= '0';
        tb_reset   <= '0';
        wait until rising_edge(clk);
      elsif RST_PULSE_AT > 0 and run > 0 then
        -- ONE clk cycle of reset, issued RST_PULSE_AT edges after the post-ack edge
        -- (the token loop below ends one edge after the edge that took tok_ack).
        for i in 2 to RST_PULSE_AT loop wait until rising_edge(clk); end loop;
        rst      <= '1';
        tb_reset <= '1';
        go       <= '0';
        tok_ack  <= '0';
        wait until rising_edge(clk);
        rst      <= '0';
        tb_reset <= '0';
        wait until rising_edge(clk);
      else
      rst      <= '1';
      tb_reset <= '1';
      go       <= '0';
      tok_ack  <= '0';
      for i in 0 to 9 loop wait until rising_edge(clk); end loop;
      rst      <= '0';
      tb_reset <= '0';
      wait until rising_edge(clk);
      end if;

      -- TP_LINK: the wrapper starts once, after run 0's reset (both benches of a pair reach
      -- this edge at the same instant: their drivers are the same code on the same clock)
      if TP_LINK and run = 0 then
        wait until rising_edge(clk);
        tl_start <= '1';
        wait until rising_edge(clk);
        tl_start <= '0';
      end if;

      -- ================= THE TOKEN LOOP ==============================
      -- A run is a RESET followed by NTOK tokens.  The DUT's own `tok_pos`
      -- advances on each `tok_done`/`tok_ack`, so token t attends over the
      -- records tokens 0..t-1 wrote.  At NTOK = 1 this is exactly what the
      -- bench did before and every landmark above still holds.
      --
      -- THE SAME EMBEDDING IS PRELOADED FOR EVERY TOKEN, on purpose.  With
      -- identical input, any difference between token 0's R_X and token t's
      -- is cross-token state and nothing else.  See P8 below for what that
      -- does and does not isolate.
      for t in 0 to NTOK-1 loop
        if MUT_TOK_RESET and t > 0 then
          rst      <= '1';
          tb_reset <= '1';
          for i in 0 to 9 loop wait until rising_edge(clk); end loop;
          rst      <= '0';
          tb_reset <= '0';
          wait until rising_edge(clk);
        end if;
        preload(t);
        if run = 0 and t = 0 then
          dump(rv);
          x0 <= rv;
        end if;

        -- The DUT's own position counter, read back.  NOT guarded by any
        -- mutation flag: a mutation that switches its own detector off has
        -- tested nothing.
        assert to_integer(obs_tok_pos) = t
          report "tb_llama_top: run " & integer'image(run) & " token "
               & integer'image(t) & " started with the DUT at position "
               & integer'image(to_integer(obs_tok_pos))
               & ".  A run is a reset plus NTOK tokens, and the position "
               & "advances on tok_done/tok_ack." severity error;
        if to_integer(obs_tok_pos) /= t then
          n_bad_pos <= n_bad_pos + 1;
          wait for 0 ns;
        end if;

        wait until rising_edge(clk);
        go <= '1';
        t_go := now;
        wait until rising_edge(clk);
        go <= '0';

        wait until tok_done = '1' for 1 ms;
        report "TOKCYC run " & integer'image(run) & " token " & integer'image(t)
             & " lat " & integer'image(lat) & " cycles "
             & integer'image((now - t_go) / (2 * CLK_HALF)) severity note;
        assert tok_done = '1'
          report "tb_llama_top: run " & integer'image(run) & " token "
               & integer'image(t) & " (descriptor latency "
               & integer'image(lat)
               & ") never reached tok_done.  It stopped at issue "
               & integer'image(n_issue) & " of " & integer'image(NSTEP)
          severity failure;

        assert n_issue = NSTEP-1
          report "tb_llama_top: run " & integer'image(run) & " token "
               & integer'image(t) & " issued " & integer'image(n_issue)
               & " jobs; a " & integer'image(NSTEP)
               & "-step table has " & integer'image(NSTEP-1)
               & " startable steps (END_TOKEN starts nobody)."
          severity error;
        assert steps_done = to_unsigned(NSTEP, STEP_W)
          report "tb_llama_top: run " & integer'image(run) & " token "
               & integer'image(t) & " walked "
               & integer'image(to_integer(steps_done)) & " of "
               & integer'image(NSTEP) & " descriptors."
          severity error;

        dump(rv);
        results(run)(t) <= rv;
        -- RX_DUMP / RX_REF (TP phase 3): run 0's R_X and token id after every token
        if run = 0 then
          rx_ref_token(t, rv);
        end if;
        wait until rising_edge(clk);

        -- ---- x_exp_out: the published residual exponent is the lock's ----
        n_chk_xexp <= n_chk_xexp + 1;
        if to_integer(x_exp_out) /= last_rx_exp then
          n_bad_xexp <= n_bad_xexp + 1;
          report "tb_llama_top: run " & integer'image(run) & " token "
               & integer'image(t) & " x_exp_out = "
               & integer'image(to_integer(x_exp_out))
               & " but the lock's last R_X capture was "
               & integer'image(last_rx_exp) severity error;
        end if;
        wait until rising_edge(clk);

        -- ---- P13: THE CAPTURE IS THE SAME REGION FILE THE DRIVER READS ----
        -- The capture snapshots R_X in ZERO simulation time through delta
        -- cycles, at the completion of the last residual; `dump` reads it one
        -- clock per element after `tok_done`.  Two different disciplines, two
        -- different instants, and no step between them writes R_X -- the only
        -- steps left are the final norm (into R_XN) and the lm_head job (into
        -- R_NONE).  So they must agree ELEMENT FOR ELEMENT.  This is the one
        -- check that prices the capture mechanism itself: a snapshot that
        -- tore, or that read one delta too early, fails here and nowhere else.
        if CAPTURE /= "" and run = 0 then
          ncap := 0;
          for i in 0 to SHAPE.hidden-1 loop
            if rv(i) /= cap_lastx(i) then ncap := ncap + 1; end if;
          end loop;
          assert ncap = 0
            report "tb_llama_top: the seam capture and the driver's own dump "
                 & "of R_X disagree on " & integer'image(ncap) & " of "
                 & integer'image(SHAPE.hidden) & " elements at token "
                 & integer'image(t) & ".  The capture is torn or mistimed."
            severity error;
          n_bad_cap <= n_bad_cap + ncap;
          wait for 0 ns;
        end if;

        -- ---- P9/P10: the cache's coverage for THIS token ---------------
        -- Checked here rather than at the end, because the read mask is
        -- per token and the expected set is a function of the position.
        if KV_AXI then
          for rg in 0 to 1 loop
            for l in 0 to KV_LAY-1 loop
              for h in 0 to KV_NKVH-1 loop
                for q in 0 to MAXPOS-1 loop
                  full := true;
                  for b in 0 to KV_NBLK-1 loop
                    if not kvm.rdmq(kv_slot(rg,l,h,q)*KV_REC_B + b) then
                      full := false;
                    end if;
                  end loop;
                  for d in 0 to ATTN_HD-1 loop
                    if not kvm.rdmq(kv_slot(rg,l,h,q)*KV_REC_B
                                    + KV_CH_B + d) then
                      full := false;
                    end if;
                  end loop;
                  if q < t and not full then
                    ncov := ncov + 1;
                    report "tb_llama_top: token " & integer'image(t)
                         & " did NOT read the whole record at (region "
                         & integer'image(rg) & ", layer " & integer'image(l)
                         & ", head " & integer'image(h) & ", pos "
                         & integer'image(q) & ").  The sweep is "
                         & "[cur_pos, 0, 1, ... cur_pos-1] and every earlier "
                         & "position is in it." severity error;
                  end if;
                  if q >= t and full then
                    ncov := ncov + 1;
                    report "tb_llama_top: token " & integer'image(t)
                         & " read the WHOLE record at pos "
                         & integer'image(q) & " (region " & integer'image(rg)
                         & ", layer " & integer'image(l) & ", head "
                         & integer'image(h) & ").  The readable bound is "
                         & "pos < cur_pos: the record at cur_pos is the one "
                         & "this job writes." severity error;
                  end if;
                  -- ---- and the WRITE side, for this token's own record
                  if q = t then
                    for b in 0 to KV_NBLK-1 loop
                      if not kvm.shhas(kv_slot(rg,l,h,q)*KV_REC_B + b) then
                        ncov := ncov + 1;
                        report "tb_llama_top: token " & integer'image(t)
                             & " never wrote block exponent "
                             & integer'image(b) & " of its record at "
                             & "(region " & integer'image(rg) & ", layer "
                             & integer'image(l) & ", head "
                             & integer'image(h) & ")" severity error;
                        exit;
                      end if;
                    end loop;
                    for d in 0 to ATTN_HD-1 loop
                      if not kvm.shhas(kv_slot(rg,l,h,q)*KV_REC_B
                                       + KV_CH_B + d) then
                        ncov := ncov + 1;
                        report "tb_llama_top: token " & integer'image(t)
                             & " never wrote mantissa " & integer'image(d)
                             & " of its record at (region "
                             & integer'image(rg) & ", layer "
                             & integer'image(l) & ", head "
                             & integer'image(h) & ")" severity error;
                        exit;
                      end if;
                    end loop;
                  end if;
                end loop;
              end loop;
            end loop;
          end loop;
          kv_bad_cov <= ncov;
          wait for 0 ns;
        end if;

        tok_ack <= '1';
        wait until rising_edge(clk);
        tok_ack <= '0';
        wait until rising_edge(clk);

        report "tb_llama_top: run " & integer'image(run) & " token "
             & integer'image(t)
             & " descriptor latency " & integer'image(lat)
             & ": " & integer'image(n_issue) & " jobs issued, "
             & integer'image(n_cmp) & " completions, "
             & integer'image(cyc) & " cycles elapsed, KV records written "
             & integer'image(kv_n_wrec) & ", KV beats read "
             & integer'image(kv_n_rbeat)
          severity note;
      end loop;
    end loop;

    -- ---- P4: the residual moved -----------------------------------------
    nz := 0;
    for i in 0 to SHAPE.hidden-1 loop
      if results(0)(0)(i) /= x0(i) then nz := nz + 1; end if;
    end loop;
    assert nz > 0
      report "tb_llama_top: R_X is unchanged after a whole token.  The "
           & "machine sequenced the schedule and computed nothing."
      severity failure;

    -- ---- P4b: the residual is not a constant -----------------------------
    -- A stream that saturated everywhere, or that was overwritten by one
    -- broadcast value, passes P1 through P4 and is worthless.  Count distinct
    -- values.  This is the check that caught `out_shift` = 16 driving every
    -- element of the scaled shape to zero.
    nz := 0;
    for i in 1 to SHAPE.hidden-1 loop
      if results(0)(0)(i) /= results(0)(0)(0) then nz := nz + 1; end if;
    end loop;
    assert nz >= SHAPE.hidden/4
      report "tb_llama_top: only " & integer'image(nz) & " of "
           & integer'image(SHAPE.hidden-1) & " R_X elements differ from "
           & "R_X(0) = " & integer'image(results(0)(0)(0))
           & ".  The residual stream is very nearly a constant, which passes "
           & "every determinism property and means nothing."
      severity failure;

    -- ---- the trace: where did two timings first diverge, and in what ----
    for run in 1 to NRUNS-1 loop
      for i in 0 to NSTEP-1 loop
        if tr_exp(run)(i) /= tr_exp(0)(i) then
          report "tb_llama_top: FIRST EXPONENT DIVERGENCE at completion "
               & integer'image(i) & " (step opcode "
               & integer'image(PLAN(i).opcode) & ", unit "
               & integer'image(PLAN(i).unit) & ", dst "
               & integer'image(PLAN(i).dst) & "): run "
               & integer'image(run) & " captured "
               & integer'image(tr_exp(run)(i)) & ", run 0 captured "
               & integer'image(tr_exp(0)(i))
            severity error;
          exit;
        end if;
      end loop;
      -- NOT under NEWSEQ: `obs_wsum` is llama_top's RUNNING write hash and only `rst`
      -- clears it, so after a seq_rst-only boundary run 1's trace starts from run 0's final
      -- hash and cannot equal run 0's for any design (MEASURED: completion 0 diverged on
      -- the unmutated split row, with R_X and the exponent trace identical).  The R_X
      -- comparison (P2) and the exponent trace above still run.
      if not NEWSEQ then
      for i in 0 to NSTEP-1 loop
        if tr_sum(run)(i) /= tr_sum(0)(i) then
          report "tb_llama_top: FIRST WRITE-HASH DIVERGENCE at completion "
               & integer'image(i) & " (step opcode "
               & integer'image(PLAN(i).opcode) & ", unit "
               & integer'image(PLAN(i).unit) & ", dst "
               & integer'image(PLAN(i).dst) & ")"
            severity error;
          exit;
        end if;
      end loop;
      end if;
    end loop;

    -- ---- P2: bit-identical under skew, PER TOKEN ------------------------
    -- Per token, not per run.  A sequence that diverges at token 1 and
    -- reconverges by the last one would otherwise read as identical, and
    -- divergence-then-reconvergence is exactly what a KV race looks like:
    -- the record either was or was not there when it was read.
    for run in 1 to NRUNS-1 loop
      for t in 0 to NTOK-1 loop
        for i in 0 to REGMAX-1 loop
          if results(run)(t)(i) /= results(0)(t)(i) then
            n_bad_skew <= n_bad_skew + 1;
            wait for 0 ns;
            if n_bad_skew < 8 then
              report "tb_llama_top: SKEW DIFFERENCE.  run "
                   & integer'image(run) & " token " & integer'image(t)
                   & " R_X(" & integer'image(i) & ") = "
                   & integer'image(results(run)(t)(i)) & ", run 0 = "
                   & integer'image(results(0)(t)(i))
                   & ".  A handshake timing changed the result, which means "
                   & "a beat, a latch or a completion was lost."
                severity error;
            end if;
          end if;
        end loop;
      end loop;
    end loop;
    wait for 0 ns;

    -- ---- P12b: the cache holds DISTINCT content per position -------------
    -- Read out of this file's own shadow, which is keyed by (region, layer,
    -- head, position) from the WRITE addresses.  If every position's record
    -- were the same bytes, P9 and P10 would still pass and the read path
    -- would be verifying nothing: an attention output that is a convex
    -- combination of identical vectors does not depend on which of them are
    -- in the sum.  This is the property that says the SEQUENCE has content,
    -- and it is the one the `embed` comment's measurement forced into
    -- existence.
    -- NOT guarded on EMBED_VARY.  Turning the varying stimulus off IS the
    -- degenerate sequence, and a property that switches itself off for the
    -- stimulus it exists to reject has tested nothing.  `EMBED_VARY=false`
    -- is a row in sim/mutate_llama_top_kv.sh and this is what kills it.
    if KV_AXI and NTOK > 1 then
      for rg in 0 to 1 loop
        for l in 0 to KV_LAY-1 loop
          for h in 0 to KV_NKVH-1 loop
            for t in 1 to NTOK-1 loop
              nz := 0;
              for d in 0 to ATTN_HD-1 loop
                if kvm.shr(kv_slot(rg,l,h,t)*KV_REC_B + KV_CH_B + d)
                   /= kvm.shr(kv_slot(rg,l,h,t-1)*KV_REC_B + KV_CH_B + d)
                then nz := nz + 1; end if;
              end loop;
              if nz = 0 and not STIM_FATAL then
                n_gap_pos <= n_gap_pos + 1;
                wait for 0 ns;
                report "tb_llama_top: P12B_COUNTED (region " & integer'image(rg)
                     & ", layer " & integer'image(l) & ", head " & integer'image(h)
                     & ", pos " & integer'image(t) & ") equals pos " & integer'image(t-1)
                     & " (STIM_FATAL false, counted, not failed)" severity note;
              elsif nz = 0 then
                n_bad_pos <= n_bad_pos + 1;
                wait for 0 ns;
                report "tb_llama_top: P12b -- the record at (region "
                     & integer'image(rg) & ", layer " & integer'image(l)
                     & ", head " & integer'image(h) & ", pos "
                     & integer'image(t) & ") is byte-identical to the one at "
                     & "pos " & integer'image(t-1) & ".  The cache holds one "
                     & "distinct record and the read path is verifying "
                     & "nothing." severity error;
              end if;
            end loop;
          end loop;
        end loop;
      end loop;
    end if;

    -- ---- P12: the sequence is a SEQUENCE ---------------------------------
    -- WITH `EMBED_VARY` FALSE the same embedding is preloaded for every
    -- token, so a machine with no cross-token state at all would produce an
    -- identical R_X every time and this assertion is the whole property.
    -- With it TRUE (the default) the inputs differ, so the assertion is only
    -- a floor -- a machine that computed nothing at all -- and the numbers
    -- reported beside it are the measurement that matters.
    --
    -- WHAT THIS DOES AND DOES NOT ISOLATE, said here because it is easy to
    -- over-read.  The KV cache is not the only cross-token channel: subsystem
    -- B's `gdn_block` carries recurrent state too.  So P12 firing says "some
    -- state crossed the token boundary" and NOT "attention read the cache".
    -- The claim that the cache was read is P9/P10's, which count the records
    -- actually fetched and compare every byte served against the record that
    -- was written.  MUT_KV_ZERO is the control: it neuters the cache's data
    -- and leaves B's state alone, and it is reported in the mutation table.
    if NTOK > 1 then
      nz := 0;
      for i in 0 to SHAPE.hidden-1 loop
        if results(0)(NTOK-1)(i) /= results(0)(0)(i) then nz := nz + 1; end if;
      end loop;
      assert nz > 0
        report "tb_llama_top: token " & integer'image(NTOK-1)
             & " produced a bit-identical R_X to token 0.  With EMBED_VARY "
             & "false that means nothing crossed the token boundary; with it "
             & "true it means the machine computed nothing at all."
        severity error;
      report "tb_llama_top: P12 -- " & integer'image(nz) & " of "
           & integer'image(SHAPE.hidden) & " R_X elements differ between "
           & "token 0 and token " & integer'image(NTOK-1)
           & ", EMBED_VARY=" & boolean'image(EMBED_VARY) severity note;
      -- CONSECUTIVE tokens, reported because "token N differs from token 0"
      -- is compatible with a stream that moved once and then stopped, and
      -- that is not a sequence either.  This is a MEASUREMENT and not an
      -- assertion: a converging residual is a property of this stimulus, and
      -- calling it a failure would be asserting something nothing here has
      -- established.  Read it before quoting P12.
      for t in 1 to NTOK-1 loop
        nz := 0;
        for i in 0 to SHAPE.hidden-1 loop
          if results(0)(t)(i) /= results(0)(t-1)(i) then nz := nz + 1; end if;
        end loop;
        report "tb_llama_top: P12 -- token " & integer'image(t) & " vs token "
             & integer'image(t-1) & ": " & integer'image(nz) & " of "
             & integer'image(SHAPE.hidden) & " R_X elements differ"
          severity note;
      end loop;
    end if;

    -- ---- P13: the KV seam's own counters ---------------------------------
    if KV_AXI then
      assert kv_bad_wr = 0
        report "tb_llama_top: " & integer'image(kv_bad_wr)
             & " KV record bytes landed at an address C spec 2.2's equation "
             & "does not put them at." severity error;
      assert kv_bad_rd = 0
        report "tb_llama_top: " & integer'image(kv_bad_rd)
             & " KV read placement or AXI protocol faults." severity error;
      assert kv_bad_dat = 0
        report "tb_llama_top: " & integer'image(kv_bad_dat)
             & " bytes served to the cache are not the bytes the record was "
             & "written with." severity error;
      assert kv_bad_cov = 0
        report "tb_llama_top: " & integer'image(kv_bad_cov)
             & " KV record coverage faults." severity error;
      assert kv_bad_bresp = 0
        report "tb_llama_top: " & integer'image(kv_bad_bresp)
             & " completions reported with the token's own records not yet "
             & "in memory." severity error;
      if kv_err = '1' then
        n_bad_kverr <= 1;
        wait for 0 ns;
        report "tb_llama_top: the KV cache path raised its sticky error -- "
             & "either attn_kv_axi's own (C spec 3.9) or llama_top's seam "
             & "handshake check.  The reason is in the log above."
          severity error;
      end if;
      -- The read path must actually have RUN.  Zero beats at NTOK > 1 is the
      -- pre-seam state of this file wearing a green PASS line.
      if NTOK > 1 then
        assert kv_n_rbeat > 0
          report "tb_llama_top: NTOK = " & integer'image(NTOK)
               & " and the KV read masters moved ZERO beats.  Attention did "
               & "not read the cache." severity error;
      end if;
    end if;

    -- ---- P5: the stub is announced, or the stub is GONE ------------------
    -- Both halves are checked, and the second is the one that matters once
    -- C_REAL exists: a run with the real block MUST NOT set the stub marker,
    -- because a marker that stays set is indistinguishable from a marker
    -- nobody cleared and would make every later run unreadable.
    if n_attn_blocks(SHAPE) > 0 then
      if C_REAL then
        assert err_unit_stub = '0'
          report "tb_llama_top: C_REAL is set and the schedule ran "
               & integer'image(n_attn_blocks(SHAPE))
               & " attention block(s), but err_unit_stub is HIGH.  Some unit "
               & "still took the stub path."
          severity failure;
        report "tb_llama_top: NOTE -- attention was computed by the REAL "
             & "attn_block.  There is no block-level reference for subsystem "
             & "C, so nothing here says the result is attention."
          severity warning;
      else
        assert err_unit_stub = '1'
          report "tb_llama_top: the schedule contains "
               & integer'image(n_attn_blocks(SHAPE))
               & " attention block(s) but err_unit_stub is LOW.  The stub "
               & "marker has stopped working, which is worse than the stub."
          severity failure;
        report "tb_llama_top: NOTE -- this schedule contains "
             & integer'image(n_attn_blocks(SHAPE))
             & " attention block(s).  ATTENTION IS A STUB.  The residual "
             & "stream is well-formed and MEANINGLESS."
          severity warning;
      end if;
    end if;

    -- The exponent the lock captured at every completion of the LAST run.
    -- The residual is a BFP add: if two operands' exponents are far apart the
    -- smaller one shifts out entirely and contributes nothing, and the result
    -- is a perfectly deterministic number that ignores half its inputs.
    if VERBOSE then
    for i in 0 to NSTEP-2 loop
      report "tb_llama_top: step " & integer'image(i)
           & " opcode " & integer'image(PLAN(i).opcode)
           & " dst " & integer'image(PLAN(i).dst)
           & " captured y_exp " & integer'image(tr_exp(NRUNS-1)(i))
        severity note;
    end loop;
    end if;

    -- Per-region fingerprints, taken after the token.  R_X alone cannot say
    -- whether a unit's output reached the stream: if the step that CONSUMES
    -- that region produces zeros, R_X is identical whatever the unit did.
    if VERBOSE then
    for rg in 0 to NREGION-1 loop
      rsum <= 0;
      wait for 0 ns;
      for i in 0 to REGMAX-1 loop
        dhr_reg  <= rg;
        dhr_addr <= i;
        wait until rising_edge(clk);
        wait for 0.1 ns;
        -- A POSITIONAL HASH, NOT A SUM.  A sum is not a fingerprint: the
        -- behavioural norm removes the mean, so every post-norm region sums
        -- to nearly zero BY CONSTRUCTION and two completely different vectors
        -- give the same total.  That cost a wrong conclusion once -- see the
        -- measurement traps in
        -- docs/debugging/2026-08-28_llama-top-first-seams.md.
        rsum <= (rsum * 31 + to_integer(hr_data) + 40000) mod 100003;
      end loop;
      wait for 0 ns;
      report "tb_llama_top: region " & integer'image(rg) & " hash "
           & integer'image(rsum) severity note;
    end loop;
    end if;

    -- A checksum over the whole residual, not just element 0.  Element 0
    -- alone can coincide between two configurations that differ everywhere
    -- else, which makes it useless as the thing you eyeball when comparing
    -- a real unit against its behavioural model.
    xsum <= 0;
    wait for 0 ns;
    for i in 0 to SHAPE.hidden-1 loop
      xsum <= (xsum * 31 + results(0)(NTOK-1)(i) + 40000) mod 100003;
      wait for 0 ns;
    end loop;

    -- The same hash over EVERY token of run 0.  `xsum` sees the last token
    -- only, so a defect that moves token 1 and has reconverged by the last
    -- one is invisible to it -- and divergence-then-reconvergence is exactly
    -- what P2's own comment says a KV race looks like.  Token-major so the
    -- hash is order-sensitive across the token axis as well as within it.
    xall <= 0;
    wait for 0 ns;
    for t in 0 to NTOK-1 loop
      for i in 0 to SHAPE.hidden-1 loop
        xall <= (xall * 31 + results(0)(t)(i) + 40000) mod 100003;
        wait for 0 ns;
      end loop;
    end loop;

    -- THE STEP TRACE, HASHED.  `tr_exp` and `tr_sum` are the exponent and the
    -- write hash the region lock captured at EVERY completion -- so this
    -- reaches every region a step writes, R_Y and R_ER included, and not only
    -- the residual the token ends on.  That is the coverage the three R_X
    -- landmarks do not have: see the EXP_STEPH note in the generic block for
    -- the measured `gdn_silu` case where R_X is bit-identical and six seams
    -- have moved.
    --
    -- RUN 0 ONLY, and the bound is NSTEP-1 exactly as the divergence trace
    -- above uses.  The other runs are already required to be bit-identical to
    -- run 0 on both arrays by the two loops above, so hashing them as well
    -- would add no resolution and would tie the landmark to NRUNS.
    --
    -- `tr_*` HOLDS THE LAST TOKEN'S TRACE, not the whole sequence: `n_cmp` is
    -- reset by `go`, which pulses per token, so each token overwrites the
    -- previous one's entries.  Stated because it bounds the claim -- an
    -- intermediate seam that is wrong only in a NON-final token, and whose
    -- error does not reach any token's R_X, is not covered by anything here.
    steph <= 0;
    wait for 0 ns;
    for i in 0 to NSTEP-1 loop
      steph <= (steph * 31 + tr_exp(0)(i) + 40000) mod 100003;
      wait for 0 ns;
      steph <= (steph * 31 + (tr_sum(0)(i) mod 100003)) mod 100003;
      wait for 0 ns;
    end loop;

    -- ---- N2: THE B JOB ACCOUNT (Task 7) -----------------------------------
    if BG_EXP_FAST >= 0 and n_bg_fast /= BG_EXP_FAST then
      n_bad_bg <= 1;
      wait for 0 ns;
      report "tb_llama_top: BG -- " & integer'image(n_bg_fast) & " B jobs beat their token-0 "
           & "ordinal by " & integer'image(BG_SHED_MIN) & " cycles or more; this row expects "
           & integer'image(BG_EXP_FAST) & ".  A prefetch hit that still waits for the store, "
           & "or a lever that stopped prefetching, moves no value: only this count sees it."
        severity error;
    end if;

    -- ---- P14: THE VALUE GATE ---------------------------------------------
    -- Every branch increments `n_bad_land`, which reaches `fail`.  A check
    -- whose result you do not branch on is decoration, and that sentence is
    -- already in this file two hundred lines up about a different counter.
    if L_X0 /= integer'low and results(0)(NTOK-1)(0) /= L_X0 then
      n_bad_land <= n_bad_land + 1;
      wait for 0 ns;
      report "tb_llama_top: P14 -- R_X(0) is "
           & integer'image(results(0)(NTOK-1)(0)) & " and the recorded "
           & "landmark for this configuration is " & integer'image(L_X0)
           & ".  The machine computed different numbers.  Either something "
           & "regressed, or the landmark is stale and the commit that moved "
           & "it must say why." severity error;
    end if;
    if L_XSUM >= 0 and xsum /= L_XSUM then
      n_bad_land <= n_bad_land + 1;
      wait for 0 ns;
      report "tb_llama_top: P14 -- hash(R_X) over the last token is "
           & integer'image(xsum) & " and the recorded landmark is "
           & integer'image(L_XSUM) & "." severity error;
    end if;
    if L_XALL >= 0 and xall /= L_XALL then
      n_bad_land <= n_bad_land + 1;
      wait for 0 ns;
      report "tb_llama_top: P14 -- hash(R_X) over ALL " & integer'image(NTOK)
           & " tokens is " & integer'image(xall)
           & " and the recorded landmark is " & integer'image(L_XALL)
           & ".  A token other than the last one moved." severity error;
    end if;
    if L_STEPH >= 0 and steph /= L_STEPH then
      n_bad_land <= n_bad_land + 1;
      wait for 0 ns;
      report "tb_llama_top: P14 -- hash of the " & integer'image(NSTEP)
           & "-completion step trace is " & integer'image(steph)
           & " and the recorded landmark is " & integer'image(L_STEPH)
           & ".  Some step's captured exponent or write hash moved, which "
           & "reaches seams the residual's alignment can discard."
        severity error;
    end if;
    if L_X0 = integer'low and L_XSUM < 0 and L_XALL < 0
       and L_STEPH < 0 then
      -- NOT a failure: manual exploration at an unrecorded shape is a
      -- legitimate use of this file.  It is loud because a GATED row in this
      -- state is the defect OI-3b names, and nothing else would say so.
      report "tb_llama_top: P14 -- NO VALUE GATE.  None of EXP_X0, EXP_XSUM, "
           & "EXP_XALL or EXP_STEPH is set, so this run is checked on "
           & "structure and self-consistency alone and a deterministic wrong "
           & "answer would print the same verdict as a right one.  Measured "
           & "landmarks for this run are printed below; a GATED row must pin "
           & "them." severity note;
    end if;

    -- ---- verdict ---------------------------------------------------------
    fail <= n_bad_sched + n_bad_skew + n_bad_res + n_bad_pos + n_bad_kverr
          + kv_bad_wr + kv_bad_rd + kv_bad_dat + kv_bad_cov + kv_bad_bresp
          + n_bad_cap + n_smp_hole + n_smp_ovr + n_smp_cnt + n_bad_land
          + n_bad_xexp
          -- bst_bad is FOLDED IN, not merely printed.  A protocol counter the
          -- verdict does not read is decoration: it would let the state store
          -- violate AXI3 on every burst while the row stayed green.  It is 0
          -- in the flat arm, which never drives this master at all.
          + bst_bad
          -- N2 (Task 7): the AXI stability check, the token-release check and the B job
          -- account, folded in for bst_bad's reason
          + n_bad_axs + n_bad_rel + n_bad_bg
          -- TP phase 1: the tap / snapshot disagreements, a sticky err_tp, and too few
          -- three-operand adds for the row to be a VEC_RES3 row at all
          + n_tp_bad + boolean'pos(err_tp = '1')
          + boolean'pos(TP_RES3 and n_tp_res3 < TP_MIN_RES3)
          + n_bad_dtbl
          -- TP phase 3: the reference R_X / id, the wrapper's sticky errors and the DUT's
          -- residual-CRC divergence latch
          + n_bad_ref + n_tp_meta
          + boolean'pos(TP_LINK and (tpl_fatal = '1' or wl_pab = '1' or wl_perr = '1'
                                     or wl_oerr = '1' or wl_werr = '1' or tpl_diverge = '1'));
    if TP_LINK then
      report "tb_llama_top: TP_LINK die " & integer'image(TP_DIE) & ": fatal "
           & std_logic'image(tpl_fatal) & " peer_abort " & std_logic'image(wl_pab)
           & " proto_err " & std_logic'image(wl_perr) & " ord_err " & std_logic'image(wl_oerr)
           & " wrap_err " & std_logic'image(wl_werr) & " diverge " & std_logic'image(tpl_diverge)
           & ", RX_REF differences " & integer'image(n_bad_ref)
           & ", residual CRC input metavalues " & integer'image(n_tp_meta) severity note;
    end if;
    wait for 0 ns;
    if TP_RES3 then
      report "tb_llama_top: TP run 0: " & integer'image(n_tp_res3) & " three-operand and "
           & integer'image(n_tp_res2) & " two-operand residual adds checked, "
           & integer'image(n_tp_bad) & " tap/snapshot disagreements, err_tp = "
           & std_logic'image(err_tp) & ", " & integer'image(n_tp_rec)
           & " records captured (minimum three-operand " & integer'image(TP_MIN_RES3) & "), "
           & integer'image(n_tp_part_gap) & " half partials beyond the P6 gap (counted, the "
           & "mixer output's scale is the coarser partial's)"
        severity note;
    end if;

    -- THE MEASURED LANDMARKS, ALWAYS, PASS OR FAIL.  Printed as a line a
    -- wrapper can be pasted from, because the alternative is transcribing
    -- four numbers out of prose and the transcription is where a stale
    -- landmark comes from.  The word `landmark` is deliberately not one of
    -- sim/regress.sh's FAIL_RE literals.
    report "tb_llama_top: P14 landmarks measured -- "
         & "EXP_X0 => "    & integer'image(results(0)(NTOK-1)(0)) & ", "
         & "EXP_XSUM => "  & integer'image(xsum)  & ", "
         & "EXP_XALL => "  & integer'image(xall)  & ", "
         & "EXP_STEPH => " & integer'image(steph)
         & "   (" & integer'image(n_bad_land)
         & " of the pinned landmarks moved)" severity note;

    if CAPTURE /= "" then
      report "tb_llama_top: seam capture wrote " & integer'image(cap_nrec)
           & " records to " & CAPTURE & ", capture/dump disagreements="
           & integer'image(n_bad_cap) severity note;
    end if;
    -- THE LOGITS CAPTURE'S OWN FAULTS.  These are not value checks -- nothing
    -- here knows what a logit should be -- but a capture with a hole in it
    -- emits a record of the right LENGTH carrying stale zeros, which reads as
    -- a value defect and is a capture defect.  Counted into `fail`, so a
    -- torn logits capture stops the run instead of producing a plausible
    -- vector.  `err_smp_ovf` is the DESIGN's own: A's y_we has no ready, so
    -- an overflowed FIFO loses beats silently.
    if SMP_EN then
      report "tb_llama_top: logits capture: holes=" & integer'image(n_smp_hole)
           & " out-of-range indices=" & integer'image(n_smp_ovr)
           & " count disagreements=" & integer'image(n_smp_cnt)
           & " design FIFO overflow=" & std_logic'image(err_smp_ovf)
           severity note;
      assert err_smp_ovf = '0'
        report "tb_llama_top: the logits FIFO overflowed, so beats were LOST "
             & "and the captured LOGITS record is incomplete." severity failure;
    end if;
    report "tb_llama_top: x_exp_out checks=" & integer'image(n_chk_xexp)
         & " bad=" & integer'image(n_bad_xexp) severity note;
    report "tb_llama_top: schedule mismatches=" & integer'image(n_bad_sched)
         & " skew differences=" & integer'image(n_bad_skew)
         & " degenerate residuals=" & integer'image(n_bad_res)
         & " (counted, STIM_FATAL false: " & integer'image(n_gap_res)
         & " residuals, " & integer'image(n_gap_pos) & " P12b records)"
         & " token position faults=" & integer'image(n_bad_pos)
         & " KV sticky errors=" & integer'image(n_bad_kverr)
         & " KV faults=" & integer'image(kv_bad_wr + kv_bad_rd + kv_bad_dat
                                         + kv_bad_cov + kv_bad_bresp)
         & " (write placement " & integer'image(kv_bad_wr)
         & ", read placement " & integer'image(kv_bad_rd)
         & ", served bytes " & integer'image(kv_bad_dat)
         & ", coverage " & integer'image(kv_bad_cov)
         & ", bresp ordering " & integer'image(kv_bad_bresp) & ")"
         & " B-state AXI faults=" & integer'image(bst_bad)
      severity note;

    if fail = 0 then
      report "tb_llama_top RESULT: PASS -- " & integer'image(NSTEP)
           & " descriptors, " & integer'image(SHAPE.blocks)
           & " blocks, " & integer'image(NTOK)
           & " tokens per run, " & integer'image(NRUNS)
           & " descriptor-latency points, R_X bit-identical across all of "
           & "them, R_X(0) = " & integer'image(results(0)(NTOK-1)(0))
           & " hash(R_X) = " & integer'image(xsum)
           & LF & "        KV: attn_kv_axi instantiated = "
           & boolean'image(KV_AXI) & ", " & integer'image(kv_n_wrec)
           & " record write bursts retired and " & integer'image(kv_n_rbeat)
           & " read beats served, run 0 at " & integer'image(KV_RD_LAT)
           & "-cycle read latency and the other runs at swept ones, every "
           & "beat checked against this file's own evaluation of C spec "
           & "2.2's address equation."
           -- The phrase below deliberately avoids the literals sim/regress.sh
           -- greps for.  `IS NOT` is one of them and an earlier draft of this
           -- line contained it, which would have turned every passing gate
           -- run red.
           & LF & "        what this does NOT establish: there is no value "
           & "oracle for a whole token, so nothing here says the numbers are "
           & "attention.  That claim belongs to ref/attn_block_seq_vec.c and "
           & "sim/tb_attn_kv_seam.vhd, at the BLOCK level."
           -- Wording note: sim/regress.sh's FAIL_RE is a CASE-SENSITIVE
           -- grep -aqE containing the literals `IS NOT`, `IS WRONG`,
           -- `MISMATCH`, `FAILED`, `DIVERGES` and `\bFAIL\b`.  A report
           -- string containing any of them is judged red even on a passing
           -- run.  Lower case is safe; keep it that way.
           & LF & "        NOTE: " & integer'image(SHAPE.blocks)
           & " blocks with NORM_ANCHOR="
           & boolean'image(NORM_ANCHOR)
           & ".  The anchor is a PROBE standing in for an rmsnorm_rs that "
           & "the design does not yet instantiate, so this run exercises a "
           & "configuration the hardware cannot currently reach."
           & LF & "        NOTE: measured 2026-08-28, NRUNS=1, degenerate "
           & "residuals by depth -- anchored 0/0/3/8 and unanchored "
           & "5/12/27/56 at 4/8/16/32 blocks.  16 blocks and above do not "
           & "yet pass P6, and unanchored no depth passes at all.  The "
           & "scales do not track across blocks; this pass says nothing "
           & "about a 32-block token."
           & LF & "        NOTE: the real rmsnorm_rs is available as "
           & "NORM_REAL and is measured WORSE than the probe at every "
           & "depth, 6/14/28/59, because it emits an all-zero vector once "
           & "the residual stream leaves its 19-octave input magnitude "
           & "window, which happens in the second block."
        severity note;
    else
      report "tb_llama_top RESULT: FAIL" severity failure;
    end if;

    fail_o  <= fail;
    done_o  <= '1';
    running <= false;
    wait;
  end process;

  -- ======================================================================
  -- THE SEAM CAPTURE.  Silent and free unless `CAPTURE` names a file.
  --
  -- WHAT IT IS FOR.  Until now this bench could compare a run against ITSELF
  -- at another timing, and against nothing else.  That is a consistency
  -- check, and a consistency check passes for a wrong-but-consistent machine;
  -- it is exactly why the `v_ref`-per-token and the norm-drops-its-last-
  -- element mutations both survived `sim/mutate_llama_top_kv.sh`.  This
  -- writes the run out in the format `tools/ref9b/` reads, so a run can be
  -- compared against something that is not itself.
  --
  -- WHAT IT IS NOT.  It is a CAPTURE, not an oracle.  It makes a comparison
  -- possible; it does not perform one and it does not certify anything.
  -- ======================================================================
  hr_reg  <= tp_hreg  when tp_own = '1' else chr_reg  when cap_own = '1' else dhr_reg;
  hr_addr <= tp_haddr when tp_own = '1' else chr_addr when cap_own = '1' else dhr_addr;

  cap : process is
    file     fh : text;
    variable ok : file_open_status;
    variable hl : line;
    variable stp, dstr, off, nv : natural;
    variable rx : res_t := (others => 0);
    -- A COMPLETION IS NOT ALWAYS A JOB.  `rtl/seq_opdec.vhd:664` drives
    --     cmp_valid <= '1' when tstate = T_PUB else job_cmp;
    -- so the token-start publication of `host_x_exp` into R_X's exponent
    -- raises the same pulse with no job behind it.  MEASURED: without this
    -- guard the capture emits a spurious all-zero `R_XN-0` at the step index
    -- left over from the previous token, and `r9bs.index` then REFUSES the
    -- whole file as a duplicate (name, token) -- loudly, which is the only
    -- reason it was noticed rather than silently averaged in.
    variable pend : boolean := false;

    -- THE SNAPSHOT TAKES ZERO SIMULATION TIME, AND THAT IS THE WHOLE POINT.
    -- `hr_data` is a combinational read of the region file
    -- (rtl/llama_top.vhd:1005) and every region write lands on a RISING clock
    -- edge, so a snapshot taken strictly between two rising edges is atomic.
    -- A snapshot that spent one clock per element -- which is what the
    -- driver's own `dump` does, correctly, because it runs when nothing is in
    -- flight -- would straddle the next job's writes and TEAR.  A torn
    -- capture is not a loud failure; it is a plausible vector.
    procedure snap(reg : natural; o : natural; n : natural) is
    begin
      cap_own <= '1';
      chr_reg <= reg;
      for i in 0 to n-1 loop
        chr_addr <= o + i;
        wait for 0 ns; wait for 0 ns; wait for 0 ns;
        rx(i) := to_integer(hr_data);
      end loop;
      cap_own <= '0';
      wait for 0 ns;
    end procedure;

    procedure emit(nm : string; tk : integer; lay : integer;
                   ex : integer; n : natural) is
      variable l : line;
    begin
      write(l, string'("SEAM "));
      write(l, nm);
      write(l, ' '); write(l, tk);
      write(l, ' '); write(l, lay);
      write(l, string'(" bfp16 "));
      write(l, ex);
      write(l, ' '); write(l, n);
      writeline(fh, l);
      for i in 0 to n-1 loop
        write(l, rx(i));
        if (i mod 16) = 15 or i = n-1 then writeline(fh, l);
        else                                write(l, ' '); end if;
      end loop;
      cap_nrec <= cap_nrec + 1;
      wait for 0 ns;
    end procedure;

    -- ---- THE LOGITS SEAM -------------------------------------------------
    -- Collected from the STREAM, not snapshotted from a region, because there
    -- is no region: see the SMP_EN generic's note.  `lg` is indexed by the
    -- VOCABULARY index the design publishes on `smp_idx`, not by arrival
    -- order, so a serialiser that reordered lanes or numbered a window from
    -- zero shows up as a hole rather than as a plausible permutation.
    type lg_t is array (0 to SHAPE.vocab_shard-1) of integer;
    type lgs_t is array (0 to SHAPE.vocab_shard-1) of boolean;
    variable lg   : lg_t  := (others => 0);
    variable lgs  : lgs_t := (others => false);
    variable nlg  : natural := 0;
    variable li   : integer;
    -- ACCUMULATED IN VARIABLES, PUBLISHED ONCE PER EDGE.  A signal
    -- incremented several times inside one process execution takes the LAST
    -- assignment, so the loop below that counts MISSING indices would report
    -- 1 however many were missing.  `kvrd` in this file carries the same note
    -- for the same reason.
    variable vhole, vovr, vcnt : natural := 0;

    procedure emit_logits(tk : integer; lay : integer;
                          ex : integer; n : natural) is
      variable l : line;
    begin
      write(l, string'("SEAM LOGITS "));
      write(l, tk);
      write(l, ' '); write(l, lay);
      write(l, string'(" s32 "));
      write(l, ex);
      write(l, ' '); write(l, n);
      writeline(fh, l);
      for i in 0 to n-1 loop
        write(l, lg(i));
        if (i mod 16) = 15 or i = n-1 then writeline(fh, l);
        else                                write(l, ' '); end if;
      end loop;
      cap_nrec <= cap_nrec + 1;
      wait for 0 ns;
    end procedure;

    -- The argmax the DESIGN produced, as its own record.  It is emitted
    -- separately from the values on purpose: an oracle that only recomputed
    -- the argmax FROM the captured values would be checking Python's argmax
    -- against Python's argmax.  This is `rtl/sampler_stream.vhd`'s answer, so
    -- comparing it against the model's argmax of the MODEL's logits is a
    -- statement about the machine.
    procedure emit_token(tk : integer; lay : integer; v : integer) is
      variable l : line;
    begin
      write(l, string'("SEAM TOKEN "));
      write(l, tk);
      write(l, ' '); write(l, lay);
      write(l, string'(" s32 0 1"));
      writeline(fh, l);
      write(l, v);
      writeline(fh, l);
      cap_nrec <= cap_nrec + 1;
      wait for 0 ns;
    end procedure;
  begin
    if CAPTURE = "" then wait; end if;
    assert CAP_SETTLE < CLK_HALF
      report "tb_llama_top: the seam capture settles for CAP_SETTLE and then "
           & "snapshots a region in zero time.  That is only atomic while "
           & "CAP_SETTLE is strictly inside the clock's half period; it is "
           & "not, so a capture would straddle a clock edge and TEAR."
      severity failure;
    file_open(ok, fh, CAPTURE, write_mode);
    assert ok = open_ok
      report "tb_llama_top: cannot open the capture file " & CAPTURE
      severity failure;
    write(hl, string'("# sim/tb_llama_top.vhd seam capture, run 0.  "
                    & "value = mant * 2^-exp."));
    writeline(fh, hl);
    write(hl, string'("# blocks=") );
    write(hl, SHAPE.blocks);
    write(hl, string'(" attn_interval="));
    write(hl, SHAPE.attn_interval);
    write(hl, string'(" hidden="));
    write(hl, SHAPE.hidden);
    write(hl, string'(" ffn="));
    write(hl, SHAPE.ffn);
    write(hl, string'("  -- A SCALED SHAPE, not the 9B one."));
    writeline(fh, hl);
    loop
      wait until rising_edge(clk);
      if rst = '1' or tb_reset = '1' then
        pend := false;
      end if;
      if obs_issue = '1' then
        pend := true;
      end if;
      -- ---- THE LOGITS STREAM, sampled EVERY edge ------------------------
      -- Sampled at the top of the loop, so the value read is the one the DUT
      -- drove on the PREVIOUS edge, uniformly.  The body below consumes at
      -- most CAP_SETTLE (asserted strictly inside the half period), so this
      -- process returns here before the next rising edge and no cycle of the
      -- stream is skipped.  A skipped cycle is a LOST logit, and a lost logit
      -- is a capture that compares equal to nothing while looking complete.
      if SMP_EN and cur_run = 0 and rst = '0' and tb_reset = '0' then
        if go = '1' then
          lgs := (others => false);
          nlg := 0;
        end if;
        if smp_valid = '1' then
          li := to_integer(smp_idx);
          if li < 0 or li >= SHAPE.vocab_shard then
            vovr := vovr + 1;
          elsif lgs(li) then
            vhole := vhole + 1;
          else
            lg(li)  := to_integer(signed(smp_v));
            lgs(li) := true;
            nlg     := nlg + 1;
          end if;
        end if;
        n_smp_ovr  <= vovr;
        n_smp_hole <= vhole;
        n_smp_cnt  <= vcnt;
      end if;
      if cur_run = 0 and rst = '0' and tb_reset = '0' then
        if SMP_EN and smp_done = '1' then
          -- EVERY index of the shard must have arrived exactly once.  A
          -- partial stream would otherwise emit a record of the right LENGTH
          -- carrying stale zeros at the missing indices, which compares as a
          -- value defect and is really a capture defect.
          -- VARIABLES, for the reason stated at their declaration.  Written
          -- as `n_smp_hole <= n_smp_hole + 1` this loop reports 1 however
          -- many indices are missing, AND is then overwritten by the
          -- stream sampler's own publication on the very next edge -- which
          -- is how a first run of this code reported holes=0 on a capture
          -- that visibly had four.  MEASURED, and it is why the counters are
          -- published from variables in exactly one place.
          for i in 0 to SHAPE.vocab_shard-1 loop
            -- TP_LINK: this die's LM rows only (TP_ROW_BASE .. + vocab/2)
            if not lgs(i) and (not TP_LINK or (i >= TP_ROW_BASE
                                               and i < TP_ROW_BASE + SHAPE.vocab_shard / 2)) then
              vhole := vhole + 1;
            end if;
          end loop;
          if nlg /= to_integer(smp_n) then
            vcnt := vcnt + 1;
          end if;
          n_smp_hole <= vhole;
          n_smp_cnt  <= vcnt;
          emit_logits(to_integer(obs_tok_pos), SHAPE.blocks,
                      to_integer(smp_exp), SHAPE.vocab_shard);
          emit_token(to_integer(obs_tok_pos), SHAPE.blocks,
                     to_integer(smp_token));
        end if;
        if go = '1' then
          -- The embedding, before any job has run.  `host_x_exp` is the
          -- exponent the driver declares for it and the one the top level
          -- seeds the lock with.
          wait for CAP_SETTLE;
          snap(R_X, 0, SHAPE.hidden);
          emit("R_X.embed", to_integer(obs_tok_pos), -1,
               to_integer(host_x_exp), SHAPE.hidden);
        elsif obs_cmp = '1' and pend then
          pend := false;
          stp  := to_integer(obs_step);
          dstr := PLAN(stp).dst;
          off  := PLAN(stp).dst_off;
          nv   := PLAN(stp).n_rows;
          -- CAP_SETTLE is inside the half period, so every delta of this
          -- edge has settled and the next rising edge is still
          -- 2*CLK_HALF - CAP_SETTLE away.
          wait for CAP_SETTLE;
          if dstr /= R_NONE and nv > 0 and nv <= REGMAX then
            snap(dstr, off, nv);
            emit(seam_of(SHAPE, stp), to_integer(obs_tok_pos),
                 PLAN(stp).blk, to_integer(obs_cmp_exp), nv);
            if dstr = R_X then
              cap_lastx <= rx;
            end if;
          end if;
        end if;
      end if;
    end loop;
  end process;

  -- ======================================================================
  -- TP PHASE 1 (2026-12-03): THE TABLE CONTROL AND THE RESIDUAL-ADD CHECK.  See the
  -- DTBL_FILE / TP_RES3 generics.
  -- ======================================================================
  dtblchk : process is
    constant RP : plan_t      := build_plan(SHAPE);
    constant RT : sched_tbl_t := build_table(SHAPE, NORM_ROW_REV);
    variable nd, nw, nord : natural := 0;
    variable wa, wb : std_logic_vector(63 downto 0);
    variable op : natural;
  begin
    if DTBL_CHECK_PLAN then
      assert DTBL_FILE /= ""
        report "tb_llama_top: DTBL_CHECK_PLAN without DTBL_FILE checks nothing" severity failure;
      if NSTEP /= n_steps(SHAPE) then
        nd := 1;
        report "tb_llama_top: the D table file has " & integer'image(NSTEP)
             & " steps, build_plan has " & integer'image(n_steps(SHAPE)) severity error;
      else
        nd := plan_diff(PLAN, RP, NSTEP);
        for i in 0 to 8*NSTEP-1 loop
          wa := TBL(i); wb := RT(i);
          -- THE ORDINAL BYTE OF A STEP THAT IS NEITHER A B NOR A C JOB IS MASKED, AND COUNTED.
          -- MEASURED 2026-12-03 (this row's first run): the two generators disagree there on 36
          -- words -- tools/gen_layer_program.py stamps 0, llama_sched_pkg.build_table stamps
          -- `blk mod 64` -- with every landmark identical, because no RTL reads that byte
          -- outside a B or C job at levers off (D spec 6.1; the ORD-1 record).  Under TP_RES3
          -- the byte IS read on FLG_TP jobs (ordinal(0) = the slot), which only the Python
          -- generator emits; tools/test_tp_program.py pins those.
          op := to_integer(unsigned(TBL(8*(i/8))(7 downto 0)));
          if i mod 8 = 3 and op /= OP_B_JOB and op /= OP_C_JOB then
            if wa(15 downto 8) /= wb(15 downto 8) then nord := nord + 1; end if;
            wa(15 downto 8) := (others => '0'); wb(15 downto 8) := (others => '0');
          end if;
          if wa /= wb then
            if nw < 8 then
              report "tb_llama_top: D table word " & integer'image(i) & " (step "
                   & integer'image(i/8) & ", word " & integer'image(i mod 8)
                   & ") differs from build_table" severity error;
            end if;
            nw := nw + 1;
          end if;
        end loop;
      end if;
      report "tb_llama_top: DTBL_CHECK_PLAN: " & integer'image(nd)
           & " decoded steps differ from build_plan, " & integer'image(nw)
           & " table words differ from build_table, " & integer'image(nord)
           & " inert ordinal bytes (non-B/C steps) differ and are masked" severity note;
      n_bad_dtbl <= nd + nw;
    end if;
    wait;
  end process;

  tpchk : process is
    file     fh : text;
    variable ok : file_open_status;
    variable hl : line;
    type sh_t is array (0 to 1, 0 to REGMAX-1) of integer;
    variable txs, rxs : sh_t := (others => (others => 0));
    type e2_t is array (0 to 1) of integer;
    variable txe, rxe : e2_t := (others => 0);
    variable txn : e2_t := (others => 0);         -- TX jobs since the slot's last add
    variable xprev, xo, y0 : res_t := (others => 0);
    variable exprev : integer := 0;
    variable ea, eb : integer := 0;
    variable stp, fl, sl, ga, n : natural;
    variable three : boolean;
    variable mism : natural;
    variable ncase : natural := 0;
    variable nmeta, nmx, fmi : natural := 0;          -- residual CRC input metavalues
    variable fmw : std_logic_vector(MANT_W-1 downto 0);
    procedure snapr(reg : natural; nn : natural; variable r : out res_t) is
    begin
      tp_own  <= '1';
      tp_hreg <= reg;
      for i in 0 to nn-1 loop
        tp_haddr <= i;
        wait for 0 ns; wait for 0 ns; wait for 0 ns;
        r(i) := to_integer(hr_data);
      end loop;
      tp_own <= '0';
      wait for 0 ns;
    end procedure;
    procedure wrow(r : res_t; nn : natural) is
      variable l : line;
    begin
      for i in 0 to nn-1 loop
        write(l, r(i)); write(l, ' ');
      end loop;
      writeline(fh, l);
    end procedure;
    procedure wrows(slot : natural; nn : natural) is
      variable l : line;
    begin
      for i in 0 to nn-1 loop
        write(l, rxs(slot, i)); write(l, ' ');
      end loop;
      writeline(fh, l);
    end procedure;
  begin
    if not TP_RES3 then wait; end if;
    assert CAPTURE = ""
      report "tb_llama_top: TP_RES3's residual check and CAPTURE both snapshot on the host "
           & "read port at a completion; run them in separate rows" severity failure;
    if TP_CAPTURE /= "" then
      file_open(ok, fh, TP_CAPTURE & ".body", write_mode);
      assert ok = open_ok
        report "tb_llama_top: cannot open " & TP_CAPTURE & ".body" severity failure;
    end if;
    loop
      wait until rising_edge(clk);
      if rst = '0' and tb_reset = '0' then
        -- the shadows: the registered tap outputs of the previous edge
        if tp_tx_we = '1' or tp_rx_we = '1' then
          for k in 0 to 7 loop
            if tp_tx_we = '1' and tp_tx_be(k) = '1' then
              ga := to_integer(tp_tx_gaddr) * 8 + k;
              if ga < REGMAX then
                txs(boolean'pos(tp_tx_slot = '1'), ga)
                  := to_integer(signed(tp_tx_data((k+1)*16-1 downto k*16)));
              end if;
            end if;
            if tp_rx_we = '1' and tp_rx_be(k) = '1' then
              ga := to_integer(tp_rx_gaddr) * 8 + k;
              if ga < REGMAX then
                rxs(boolean'pos(tp_tx_slot = '1'), ga)
                  := to_integer(signed(tp_rx_data((k+1)*16-1 downto k*16)));
              end if;
            end if;
          end loop;
        end if;
        if TP_LINK then
          -- phase 3: the third operand is what the wrapper's copy engine wrote into rxm
          if tpl_rxm_we = '1' then
            sl := to_integer(tpl_rxm_wa) / (SHAPE.hidden / 8);
            ga := (to_integer(tpl_rxm_wa) mod (SHAPE.hidden / 8)) * 8;
            for k in 0 to 7 loop
              if sl < 2 and ga + k < REGMAX then
                rxs(sl, ga + k) := to_integer(signed(tpl_rxm_wd((k+1)*16-1 downto k*16)));
              end if;
            end loop;
          end if;
          for s2 in 0 to 1 loop
            if tpl_rx_set(s2) = '1' then rxe(s2) := to_integer(signed(tpl_rx_set_exp)); end if;
          end loop;
        end if;
        if tp_tx_done = '1' then
          txe(boolean'pos(tp_tx_slot = '1')) := to_integer(tp_tx_exp);
          txn(boolean'pos(tp_tx_slot = '1')) := txn(boolean'pos(tp_tx_slot = '1')) + 1;
        end if;
        if tp_rx_done = '1' then
          rxe(boolean'pos(tp_tx_slot = '1')) := to_integer(tp_rx_exp);
        end if;
        if obs_res_take = '1' then
          ea := to_integer(obs_res_ea);
          eb := to_integer(obs_res_eb);
        end if;
        if go = '1' then
          -- the embedding: x of the token's first residual add
          wait for CAP_SETTLE;
          snapr(R_X, SHAPE.hidden, xprev);
          exprev := to_integer(host_x_exp);
        elsif obs_cmp = '1' and to_integer(obs_step) < NSTEP
              and PLAN(to_integer(obs_step)).opcode = OP_VEC_RES then
          stp   := to_integer(obs_step);
          fl    := table_flags(TBL, stp);
          sl    := table_ordinal(TBL, stp) mod 2;
          three := (fl / FLG_TP) mod 2 = 1;
          n     := SHAPE.hidden;
          wait for CAP_SETTLE;
          snapr(R_X, n, xo);
          snapr(R_ER, n, y0);
          -- TP_LINK: THE RESIDUAL CRC INPUT METAVALUE CHECK (the 'U' audit, 2026-12-05,
          -- docs/debugging/2026-12-05_soak-beyond-k1-x-crc.md).  llama_top's D5 CRC folds this
          -- add's output writes (vw_data on enabled lanes) and its exponent through crc16_step,
          -- whose `(r(0) xor d(i)) = '1'` is FALSE for a 'U'/'X' data bit: in GHDL a metavalue
          -- erases CRC state, and both dies of a mutant erase it alike, so the divergence latch
          -- agrees on data nobody defined.  Silicon has no metavalues; this keeps a row from
          -- passing or failing for a reason that exists only in the simulator.  GHDL 1.0 has no
          -- external names (MEASURED: "translate_name: cannot handle
          -- IIR_KIND_EXTERNAL_SIGNAL_NAME", a GHDL bug report), so the bench cannot sample
          -- vw_data at the write strobe; it reads what the add wrote instead: every element of
          -- R_X (the add's destination, raw bits through the host read port) and the add's
          -- exponent (obs_cmp_exp), at the add's completion.  Limit: a metavalue word that the
          -- same add overwrote with a defined one before its done is not seen.
          if TP_LINK and three and RES_META_CHK then
            nmx := 0;
            tp_own  <= '1';
            tp_hreg <= R_X;
            for i in 0 to n-1 loop
              tp_haddr <= i;
              wait for 0 ns; wait for 0 ns; wait for 0 ns;
              if is_x(std_logic_vector(hr_data)) then
                if nmx = 0 then fmi := i; fmw := std_logic_vector(hr_data); end if;
                nmx := nmx + 1;
              end if;
            end loop;
            tp_own <= '0';
            wait for 0 ns;
            if nmx /= 0 or is_x(std_logic_vector(obs_cmp_exp)) then
              nmeta := nmeta + nmx + boolean'pos(is_x(std_logic_vector(obs_cmp_exp)));
              n_tp_meta <= nmeta;
              if nmx = 0 then fmi := 0; fmw := (others => '0'); end if;
              report "tb_llama_top: residual CRC input metavalue: the VEC_RES3 at step "
                   & integer'image(stp) & " (slot " & integer'image(sl) & ") wrote "
                   & integer'image(nmx) & " of " & integer'image(n)
                   & " R_X elements with a bit not '0'/'1' (first: element "
                   & integer'image(fmi) & " = " & to_string(fmw) & "), exponent "
                   & to_string(std_logic_vector(obs_cmp_exp))
                severity error;
            end if;
          end if;
          if ea /= exprev then
            n_tp_bad <= n_tp_bad + 1;
            report "tb_llama_top: TP check: the residual add at step " & integer'image(stp)
                 & " took x exponent " & integer'image(ea) & " but the last R_X had "
                 & integer'image(exprev) severity error;
          end if;
          if three then
            -- the TX tap must carry exactly what R_ER holds, and one TX job per add
            mism := 0;
            for i in 0 to n-1 loop
              if txs(sl, i) /= y0(i) then mism := mism + 1; end if;
            end loop;
            if mism /= 0 or txe(sl) /= eb or txn(sl) /= 1 then
              n_tp_bad <= n_tp_bad + 1;
              report "tb_llama_top: TP check: at the VEC_RES3 of step " & integer'image(stp)
                   & " (slot " & integer'image(sl) & ") the TX tap disagrees with R_ER: "
                   & integer'image(mism) & " elements, exponent " & integer'image(txe(sl))
                   & " vs " & integer'image(eb) & ", " & integer'image(txn(sl))
                   & " TX jobs since the slot's last add" severity error;
            end if;
            txn(sl) := 0;
          end if;
          if cur_run = 0 then
            if three then n_tp_res3 <= n_tp_res3 + 1; else n_tp_res2 <= n_tp_res2 + 1; end if;
            if TP_CAPTURE /= "" then
              write(hl, ncase); write(hl, ' ');
              write(hl, boolean'pos(three)); write(hl, ' ');
              write(hl, n); write(hl, ' ');
              write(hl, ea); write(hl, ' '); write(hl, eb); write(hl, ' ');
              if three then write(hl, rxe(sl)); else write(hl, eb); end if;
              write(hl, ' '); write(hl, to_integer(obs_cmp_exp));
              write(hl, string'(" -1 -1"));
              writeline(fh, hl);
              wrow(xprev, n);
              wrow(y0, n);
              if three then wrows(sl, n); else wrow(y0, n); end if;
              wrow(xo, n);
              ncase := ncase + 1;
              n_tp_rec <= ncase;
            end if;
          end if;
          xprev  := xo;
          exprev := to_integer(obs_cmp_exp);
        end if;
      end if;
    end loop;
  end process;

  -- ======================================================================
  -- The two copies of the region and opcode map must agree.  `llama_map_pkg`
  -- is in rtl/ because seq_opdec's consume mask is a GENERIC and the gateware
  -- therefore knows the region numbering; `seq_tbl_pkg` is in sim/ because
  -- the table is host data.  Two copies is the price; this is the check that
  -- makes a divergence stop a run instead of addressing the wrong region.
  -- ======================================================================
  mapchk : process is
  begin
    assert OP_A_JOB = seq_tbl_pkg.OP_A_JOB and OP_B_JOB = seq_tbl_pkg.OP_B_JOB
       and OP_C_JOB = seq_tbl_pkg.OP_C_JOB and OP_E_COLL = seq_tbl_pkg.OP_E_COLL
       and OP_VEC_NORM = seq_tbl_pkg.OP_VEC_NORM
       and OP_VEC_RES = seq_tbl_pkg.OP_VEC_RES
       and OP_VEC_SWG = seq_tbl_pkg.OP_VEC_SWG
       and OP_END_TOKEN = seq_tbl_pkg.OP_END_TOKEN
      report "tb_llama_top: llama_map_pkg and seq_tbl_pkg disagree about the "
           & "OPCODE numbering." severity failure;
    assert R_X = seq_tbl_pkg.R_X and R_XN = seq_tbl_pkg.R_XN
       and R_QKV = seq_tbl_pkg.R_QKV and R_Z = seq_tbl_pkg.R_Z
       and R_BETA = seq_tbl_pkg.R_BETA and R_ALPHA = seq_tbl_pkg.R_ALPHA
       and R_QG = seq_tbl_pkg.R_QG and R_KIN = seq_tbl_pkg.R_KIN
       and R_VIN = seq_tbl_pkg.R_VIN and R_Y = seq_tbl_pkg.R_Y
       and R_G = seq_tbl_pkg.R_G and R_U = seq_tbl_pkg.R_U
       and R_H = seq_tbl_pkg.R_H and R_ER = seq_tbl_pkg.R_ER
       and NREGION = seq_tbl_pkg.NREGION and R_NONE = seq_tbl_pkg.R_NONE
      report "tb_llama_top: llama_map_pkg and seq_tbl_pkg disagree about the "
           & "REGION numbering." severity failure;
    wait;
  end process;

end architecture;
