# JC 27B: N1 levers (B and C adapters on the group ports, A shape check hoisted) on silicon (2026-12-03)

## The question

Spec docs/superpowers/specs/2026-12-02-jc-next-fabric-lever-design.md, build N1 (plan
docs/superpowers/plans/2026-12-02-jc-n1-levers.md): does `jccard_n1a` (normw1 + B_GRP_WIDE + C_GRP_WIDE
+ SHAPE_FAST) build, stay bit-exact, and reach the DERIVED die A 6,545,340 / die B 6,416,552 cycles,
9.64 tok/s pair (the spec's 9.95 assumed lever 3, A drain overlap, which was dropped on evidence)?

Hardware: Jungle Cat, both dies, die A on `-ownpc-emb`, die B on `-ownpc`. Build head eca7c473.
Silicon dir `/mnt/storage/fk33_builds/jccard_n1a/silicon`.

## The answer

Yes. K1 8678 with x-outs identical, ctxtest 500 pair and single PASS with ids identical to normw1,
die A 6,544,301 and die B 6,416,714 cycles (MEASURED), **9.644 tok/s pair** (DERIVED: 125e6 /
12,961,015), within 0.02% of the per-die predictions. B_JOB 105,824 -> 86,573, C_JOB 105,317 ->
87,273, die A A.ctl 506,857 -> 434,099.

## Card build (MEASURED, `hw/jc/card/results/jccard_n1a_2026-12-02/`)

JCCARD_DONE first try. WNS core +0.028, aclk_a +0.060, bclk +0.046, WHS +0.006, B_CDC_UNEXPECTED 0.
JCCARD_N1_LEVERS_OK B_GRP_WIDE=1 GRP_WIDE=1 C_GRP_WIDE=1 SHAPE_FAST=1. SLR1 CLB 74.41% (normw1 73.7%),
SLR0 69.86%. Before the build, the Vivado rows found that n1 at 7d9cc3c0 could not be synthesised at
all (Synth 8-3391 on C's qg/kin/vin, two write patterns on one array); fixed in 3bbabdc7 (record
docs/debugging/2026-12-02_n1-c-planes-synth-8-3391.md).

## Evidence

```
JCVERIFY_PASS 7198 / 3 / 6750 / 3 pieces, 0 bad
K1 token last 8678 / K1_ANCHOR_OK token
KCYC token die A 6544301 faults 0x00000000     (normw1 7244328; predicted 6545340)
KCYC token die B 6416714 faults 0x00000000     (normw1 7078089; predicted 6416552)
CTXTEST_PASS pair and single (N 500, repeats 2); IDS_SAME pair and single input_r1, output_r1, output_r2 vs normw1
BRKTAB die A: A 47.19% (mean 10,092; win 8,673, ctl 1,418), B_JOB 33.07% (86,573), C_JOB 10.67% (87,273),
              VEC_SWG 4.41%, VEC_NORM 3.33% (3,305), VEC_RES 1.33%
BRKTAB die B: A 45.21%, B_JOB 31.04% (86,581), C_JOB 10.88% (87,276), A_lmhead 4.13%, VEC_SWG 4.23%,
              VEC_NORM 3.25%, VEC_RES 1.27%
```

## Measured and REJECTED (do not retry)

- Lever 3, A's output drain under its own compute window: 6 of 6 BFP jobs emit y only after the
  last tile (n1 GHDL evidence, 6868d038); no overlap exists to take.

## Traps hit

- The sweep refused with `SWEEP_ABORT missing .../xout_A_k1.txt`: step2 writes
  `xout_A_k1_token.txt`; copy it to the name run_sweep.sh expects before the sweep (done for normw1,
  forgotten here). The refusal fired before any run; rerun clean.
- An elaboration row costs 51 s and would have caught Synth 8-3391 before a census or a card build:
  run elaboration rows before committing a new memory write pattern.

## Open

- N2 (B background state movers), predicted 11.45 tok/s pair on top of N1, in progress.
- Review minors M-a (beta/alpha exponent bench row), M-b (j_rows = NY assert), M-c (MANT_W pin).
- B writes q/k/v 4-wide; 8-wide would save ~32k cycles per die (needs an act_mem_dp write mode).
