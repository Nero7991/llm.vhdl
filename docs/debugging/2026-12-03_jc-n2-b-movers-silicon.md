# JC 27B: N2, B's state save and next-layer load in the background, on silicon (2026-12-03)

## The question

Spec docs/superpowers/specs/2026-12-02-jc-n2-b-movers-design.md: does `jccard_n2a` (n1a + B_BG_MOVE)
build, stay bit-exact across tokens and sequences, and reach about 11.04 tok/s pair (DERIVED)?

Hardware: Jungle Cat, both dies, die A on `-ownpc-emb`, die B on `-ownpc`. Build head 7a1d25e9,
finished from its routed checkpoint at a60c5d78. Silicon dir `/mnt/storage/fk33_builds/jccard_n2a/silicon`.

## The answer

Yes. K1 8678 with x-outs identical (three runs), ctxtest 500 pair and single PASS with every id
identical to n1a, steady-state die A 5,669,216 and die B 5,612,604 cycles (MEASURED), **11.08 tok/s
pair** (DERIVED: 125e6 / 11,281,820), against 11.04 predicted. The first token after configuration
costs about 878k cycles more (no prefetch yet; predicted ~0.86M).

## Card build

The first run ended `JCCARD_FAIL B report_cdc: 92 crossing(s) on B not on the allowed list`: all
from j_srst / j_tadv to the new bq/zra/u_mz/js_inval logic. Proven safe from the RTL (the fields are
written only in S_XGO, which cannot recur until B's done has crossed back; the background movers
never read j_*) and the routed netlist (record docs/debugging/2026-12-03_n2-cdc-unlisted.md); rule
job_flags_bq (a60c5d78), scoped to those destinations. Resumed from routed: JCCARD_DONE,
B_CDC_UNEXPECTED 0, WNS core +0.036, aclk_a +0.161, bclk +0.043, WHS 0.000 (aclk_a hold exactly 0).

## Evidence

```
JCVERIFY_PASS 7198 / 3 (die A), 6750 (die B) pieces, 0 bad; die B side: JCLOAD_DONE, verify lost its BMC link (see traps)
K1 run 1 (first after configuration): 8678, K1_ANCHOR_OK, die A 6127346, die B 6033170
K1 run 2: 8678, K1_ANCHOR_OK, die A 5669211, die B 5612684
K1 run 3: 8678, K1_ANCHOR_OK, die A 5669216, die B 5612604
CTXTEST_PASS pair and single (N 500, repeats 2); IDS_SAME pair+single input_r1, output_r1, output_r2 vs n1a
pair output runs 76 s each (n1a: 89-104 s on the earlier card)
```

Temperatures (jc_telemetry.py --once with the broker stopped, MEASURED):

| when | die A SLR0 / SLR1 | die A VRM / A | die B SLR0 / SLR1 | die B VRM / A |
|---|---|---|---|---|
| 8 s after the single-die ctxtest (A loaded, B idle ~6 min) | 79.4 / 77.9 C | 75 C / 13.5 A | 57.0 / 56.5 C | 52 C / 10.75 A |
| 11 s after the breakdown sweep | 72.4 / 71.4 C | 69 C / 12.0 A | 56.0 / 55.5 C | 52 C / 9.25 A |

VCCINT 0.855 V (A), 0.847-0.850 V (B). The last logged row before this (2026-10-09, an earlier design)
had die A at 59.5 C and die B at 73.4 C, so the hotter die has swapped; not explained here.

## Measured and REJECTED (do not retry)

- **The breakdown sweep's per-step attribution under N2**: each truncated program ends in D's drain,
  which waits for the background save and prefetch, so the per-step sums overshoot the full token by
  43-47% (BRK_CLOSURE FAIL on both dies, as the final review predicted, I1). The table is not quoted.
  The sweep needs a method that measures engine windows directly or cuts only where the background is
  idle before it can attribute N2's B or VEC_NORM costs.

## Traps hit

- **Die B side verify lost its BMC link** (`JCLOAD_ABORT connection lost`) and load_all has no retry
  for the side verify; K1 was run before the load result was read. A later re-verify failed only the
  GDN state piece (0x1D0000000, 78.7 MB), because the first K1 had already written live state there;
  every run re-zeroes it first. Gate step 2 on LA_ALL_DONE, and give the side verify the same
  connection-lost retry as the weights.
- The first K1 after configuration is not steady state under N2 (no prefetch): take cycles from the
  second run on.

## Open

- Whether background traffic slows VEC_NORM or C_JOB in full tokens (the yield): not measurable with
  the current sweep.
- aclk_a hold slack is exactly 0.000.
- Temperatures during runs: branch temps (broker telemetry; SYSMON_DRP read-only allowed by Oren
  2026-12-03).

## 2026-12-04: reload after the fan-off shutdown, and a false K1 pass

The dies lost configuration overnight (docs/debugging/2026-12-04_jc-ibert-thermal-runaway-fan-off.md).
Reprogrammed jccard_n2a (die temps 54.5 / 41.6 C at load), full weight reload (LA_ALL_DONE
20:58 EST: JCVERIFY_PASS 7198 and 6750 pieces, 0 bad; side images 3 pieces, 0 bad; 2.48-2.49 MB/s,
3167 s and 3012 s wall).

**Trap hit (mine): the first step2.sh after the reload printed `K1_ANCHOR_OK` without running K1.**
The workstation's socket forward to the broker had died with the previous session, so run_prompt
failed at connect (`pl_open refused the layout`), wrote nothing, and the cmp compared the
2026-12-03 09:08 output files, which match the anchor. step2.sh now touches a marker at start and
refuses (`K1_STALE`) any K1 output not newer than it. The rezero in the same run also failed:
the workstation's jc_bc_lane.sh (merged pcont) calls `jc_relink.py seqreset`, absent from the
BC-250's relay_tree; relay_tree was re-synced from jc-card 9b75fc7f by git archive.

After both fixes (MEASURED, fresh files): JCLANE_SEQRESET A=0/0 B=0/0, JCLANE_DONE rezero,
K1 last 8678, K1_ANCHOR_OK, KCYC die A 6244139, die B 6032715, faults 0 on both.
