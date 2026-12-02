# TP phase 0 ledger (track tp0, 2026-12-02)

Decisions taken autonomously (CLAUDE.md AUTONOMY), each with its reason. Labels as the spec.

## Declared before any run

- **PERBLOCK_MAX = 0.05.** The reference's own per-block compare: after every block, the TP
  residual's relative RMS against the PP residual, per position, must be at most 0.05 for a
  correct TP stream. Declared before the first forward run (2026-12-02 ~08:30 EST). Reason:
  P16 adds one partial rounding per die per reduction, ~2^-15 of each partial's scale; 0.05
  leaves two decades of room for GDN drift while a head mis-map or a dropped partial changes
  the block output at O(1) (ESTIMATE). A mutant counts as KILLED if it breaks this bound at any
  block, or fails the spec section 8 gate bounds (TP top-1 rate >= PP - 0.5 pp; mean |top-1
  logit - llama.cpp top-1| <= 1.25x PP's) on the sample it runs on.
- The numerics gate bounds are the spec's (section 8), not restated here.

## Head-map check: match criterion (2026-12-02, CORRECTION)

- First criterion (written before the full run): a per-family head match is clear if the
  permutation is a bijection and best cos - second-best cos >= 0.2 for every head.
- The 48-layer run flagged layers 6 and 17 on ssm_alpha only: best cos 1.000, second-best up
  to 0.815 (margin 0.199 / 0.185), with the SAME permutation as every other family in those
  layers. ssm_alpha's rows correlate across heads; the margin was too tight, not the map wrong.
- **Ruling**: the criterion is now "bijection, best cos >= 0.95 (a quantised copy), second-best
  < 0.95 (no other head is one)". Stated as a correction, not a silent edit; the first run's
  log is kept at /mnt/storage/fk33_builds/scratch/tp0/headmap_all.log. The teeth runs
  (--mutate) are repeated under the new criterion.

## Fable consult (2026-12-02 ~08:05 EST) on the gate's resolution, and rulings

Brief: gate (1) at n = 23 vs llama.cpp passes clean TP but also passes the resolution probes
pbits12 and pbits10 (partials keeping 12 / 10 of 16 mantissa bits); only the per-block compare
catches them. Advice, condensed:
1. Criterion (a) is unpowered: one flip at n = 23 is 4.3 pp; at 4 x 500 the binomial SE is ~0.67
   pp against a 0.5 pp bound. Criterion (b) adds errors in quadrature: sqrt(0.589^2 + x^2) <=
   0.736 tolerates a TP-vs-PP error up to ~0.44 logit. The llama.cpp leg measures the INT4
   weights, not the TP decision. Proceed to phase 1 on the PP-vs-TP leg; run the 4 x 500
   llama.cpp capture later as the sanity leg.
2. Add a direct TP-vs-PP leg, declared before it is read: max per-block rel RMS <= 0.05; mean
   |d top-1 logit| <= 0.05; zero top-1 flips where PP's top-1/top-2 margin exceeds 0.25 logit.
   Teeth: run pbits12 and pbits10 through the same multi-prompt leg.
3. Confidently-wrong risks: reference vs RTL rounding (needs a unit oracle against the VHDL
   before the card build is believed); outlier channels under a per-die shared exponent
   (prompt and position dependent: look at late blocks and positions, not only the max);
   teacher forcing cannot show free-running divergence.

**Rulings** (declared 08:10 EST, before reading the 1,524-position run's verdict lines):
- **T0-1** The direct leg (D) is ADDED to `gate.py` with exactly Fable's three bounds
  (PERBLOCK 0.05, mean |d top-1 logit| 0.05, zero flips at PP margin > 0.25). It does not replace
  the spec's legs; it is the leg with resolution. Recommended to the main session as a spec
  amendment, not made in the spec by this track.
- **T0-2** pbits12 and pbits10 are run through the 4-prompt leg as its teeth.
- **T0-3** Phase 1 need not wait for the 4 x 500 llama.cpp capture (main session's call; the
  capture needs llama-server stopped).
- **T0-4** The paired form of (a) (TP-vs-PP disagreements arbitrated by llama.cpp) is reported
  alongside, informational.

## Head-map check: second CORRECTION (2026-12-02 ~09:10 EST)

- The rerun under "best >= 0.95, second < 0.95" flagged one family in one layer: layer 49
  ssm_beta, where two heads' rows are near-duplicates (cos 0.960 to each other, MEASURED). The
  matched permutation was still the consensus one, and v, z, ssm_out, conv, ssm_a and dt all
  agreed in that layer (log: scratch/tp0/headmap_all2.log).
- **Ruling**: a family FAILS only if its matched map is not a bijection, a best match is below
  0.95 (no quantised copy found), or its permutation differs from v's; a second-best >= 0.95 is
  printed as AMBIGUOUS, not failed, because the assertion that matters (same permutation in
  every family) is still decided, and the near-duplicate is a property of the checkpoint
  (it would be present in any order). This is the second threshold change after seeing data;
  both are recorded here, and the teeth (--mutate, swapping two heads) are re-run under it.

## Results against the declared bounds, and the attribution control (2026-12-02 ~10:30 EST)

MEASURED (scratch/tp0/gate4, ctl2; ref/tp27b/gate.py):
- 4 prompts, 1,524 teacher-forced positions, PP vs TP: top-1 identical at 1,522; the 2 flips
  sit at PP top-1/top-2 margins 0.000 and 0.018 logit; mean |d top-1 logit| 0.040.
- Spec gate leg (1) vs llama.cpp (23 positions only): PASS (21/23 both; 0.579 vs PP 0.589).
- Spec gate leg (2) vs the card's ids (485 + 1): PP 475/485, TP 474/485; the one disagreement
  is the margin-0.000 flip, which breaks the 0.5 pp window bound in [0,100): **FAIL as declared**.
- Declared PERBLOCK_MAX 0.05 (max over positions): **FAILED by clean TP** on long prompts (max
  1.30 at block 58; 122 of 1,001 positions over 0.05 in ctl2).
- Leg D (T0-1): clean TP mean |d top-1| 0.0537 on ctl2's 1,001 positions: **FAILS 0.05**.
- **Attribution control** pp:lsb (PP with a seeded {-1,0,+1}-LSB dither on the row-parallel
  output, no split at all), same run: top-1 vs PP 998/1001 (TP 1000/1001); mean |d top-1|
  0.0565 (TP 0.0537); max |d logit| 11.12 (TP 11.20); per-block max 3.76 (TP 1.30); positions
  over 0.05: 138 (TP 122); median final-block rel RMS 0.0085 (TP 0.0078); card ids 476/485.
  The control fails PERBLOCK and leg D exactly as TP does.
- Resolution probes on the same 1,001 positions are separable from the control: pbits12
  (6 flips, mean |d| 0.099, median final 0.027, 302 positions over 0.05); pbits10 (23 flips,
  0.209, 0.062, 941).

**Reading.** The over-bound events are the model's sensitivity to ulp-level perturbations
(teacher-forced long prompts amplify a 1-LSB dither as much as the TP reduction), not a TP
defect: TP is indistinguishable from the control on every statistic and slightly better on
most. The max-over-positions per-block bound and leg D's 0.05 sit BELOW that noise floor, so
they were wrong statistics (declared before the floor was measured). The spec's rate legs fail
on a single coin-flip position, as Fable predicted (unpowered).

**Ruling T0-5 (this track): the gate is reported as FAILED AS DECLARED, not re-scored.** No
bound is moved after the fact to turn the verdict into a pass. The recommendation to the main
session is a control-relative gate for phase 1, declared before phase 1 data: TP must not be
worse than the pp:lsb control by more than the control's own run-to-run spread (to be measured
with a second dither seed) on top-1 flips, mean |d top-1| and median final-block rel RMS; a
paired, margin-aware form replaces the 0.5 pp rate bounds. On that form TP passes and pbits12 /
pbits10 fail on this data, but that is a post-hoc observation, not a verdict.
