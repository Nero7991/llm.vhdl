# JC 27B: RMSNorm on the group ports (norm wide, L8) on silicon (2026-12-02)

## The question

Plan docs/superpowers/plans/2026-12-02-jc-norm-wide.md, Tasks 20 and 21: does `jccard_normw1`
(B levers + SwiGLU wide + NORM_WIDE with NORM_LANES 8 on top of jccard_swgw1) build, stay bit-exact,
and take VEC_NORM from 14,188 to about 3.3k cycles per call and the pair to 8.73 tok/s (DERIVED)?

Hardware: Jungle Cat, both VU35P dies, wiper unchanged. Die A on the `-ownpc-emb` image, die B on
`-ownpc`. Build head 5dac35ff (branch normw). Silicon dir `/mnt/storage/fk33_builds/jccard_normw1/silicon`.

## The answer

Yes. K1 8678 with both x-outs identical to the reference, ctxtest 500 pair and single PASS with ids
identical to the previous card, VEC_NORM 3,304 cycles per call (MEASURED), pair 8.728 tok/s
(DERIVED from MEASURED cycles: 125e6 / (7,244,328 + 7,078,089)), against 8.73 predicted.

## Card build (MEASURED, `hw/jc/card/results/jccard_normw1_2026-12-02/`)

JCCARD_DONE on the first build. WNS core +0.063, aclk_a +0.164, bclk +0.038; WHS +0.002;
JCCARD_B_CDC_UNEXPECTED 0. JCCARD_NORM_LEVERS_OK NORM_WIDE=1 NORM_LANES=8
rmsnorm_bf_mem=LANES:8,WIDE_IO:1, and the synthesis log binds `WIDE_IO` to 1 twice (SwiGLU, norm).
Utilisation: 381,874 LUT (43.8%), 689.5 BRAM tiles (51.3%), 2,176 DSP (36.6%).

## Procedure, in order

1. Program both dies (sqrl_bridge, TERM only after both "Bitstream Loaded"), then load each die's
   manifest plus side image from the current tree with a fresh checkpoint directory, verify.
2. K1 and per-die token cycles (`silicon/step2.sh`, the token programs of the emb layout).
3. ctxtest 500, pair (`--row-src gather --relay fast --resend-policy needed`) and single
   (`--row-src gather`), compared with the previous card's runs.
4. Breakdown sweep (`breakdown_normw_2026-12-02`; tables regenerated against the `-emb` manifest,
   FULL_EQUAL and PREFIX_CHECK bad=0 on both dies), control cycles set to step 2's.

## Evidence

```
JCVERIFY_PASS 7198 pieces, 0 bad / 3 pieces, 0 bad      (die A weights + side)
JCVERIFY_PASS 6750 pieces, 0 bad / 3 pieces, 0 bad      (die B)
K1 token last 8678 / K1_ANCHOR_OK token
KCYC token die A 7244328 faults 0x00000000              (jccard_swgw1: 7962501)
KCYC token die B 7078089 faults 0x00000000              (jccard_swgw1: 7763215)
CTXTEST_PASS pair (N 500, repeats 2); IDS_SAME input_r1, output_r1, output_r2 vs the swgw1 ctx_needed run
CTXTEST_PASS single; IDS_SAME input_r1, output_r1, output_r2 vs jccard_swgw1/ctxtest/n500s
BRK_CLOSURE die A -0.0279% OK, die B -0.0176% OK
BRKTAB die A: A 43.64% (mean 10,331; win 8,675, ctl 1,656), B_JOB 36.52% (105,824), C_JOB 11.63% (105,317),
              VEC_SWG 3.98% (8,740), VEC_NORM 3.01% (3,304), VEC_RES 1.19% (1,310)
BRKTAB die B: A 41.96%, B_JOB 34.39% (105,829), C_JOB 11.90%, A_lmhead 3.81%, VEC_SWG 3.83%,
              VEC_NORM 2.94% (3,305), VEC_RES 1.15%
```

## Measured and REJECTED (do not retry)

- NORM_LANES 4 as a fallback: not needed, the core closed at L8 (+0.063).

## Traps hit

- **The single-die ctxtest refused `--relay fast`** (`jc_loop.py: error: --relay fast needs
  --die2`): the pair's JC_LOOP_ARGS were reused for single. A harness error, not the card; re-run
  with `--row-src gather` only: PASS. jc_ctxtest.sh should drop pair-only loop flags in single mode.
- **The breakdown tables must match the die's image**: the swgw sweep's die-A tables were built on
  the non-emb manifest; regenerated against `-ownpc-emb` before the sweep (FULL_EQUAL gate).
- The llama.cpp capture for TP phase 0 refused itself during this work (MemAvailable 20 GB < 24).

## Open

- The final review's I1: the card's gain fetch through `b_nfx` (B_CLK_SPLIT + NORM_WIDE) has no
  GHDL row; silicon now covers it (K1 and ctxtest bit-exact), the bench row is still worth adding.
- Next levers (spec 2026-12-02-jc-next-fabric-lever-design.md): N1 (B and C adapters wide, A drain
  overlap, A shape check hoisted), 9.95 tok/s DERIVED.
