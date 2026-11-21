# A per-job overhead (F1 wide drain, F2 x keep, F3 wide x copy) on JC silicon

## Question (2026-11-20)

Plan `docs/superpowers/plans/2026-11-17-a-job-overhead.md`, spec
`docs/superpowers/specs/2026-11-16-a-job-overhead-design.md`. The 2026-11-15 breakdown
measured A's per-job control at 13.5k cycles around an 8.3k-cycle engine window (18% of the
token). Do F1 to F3 remove that control time on silicon without changing a value, and does
each lever save what the cycle model predicts? Hardware: Jungle Cat, both VU35P dies,
bitstream `jccard_ajob1d` (ajob `2b5fefea`; JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1,
aclk_a 450 MHz, clk_core 125 MHz; sha256 `cea9235a...`), own-PC weights, the pad-free die B
program. Baseline (Task 2, `jccard_a450s1` + `jc_nopad_2026-11-16`): die A 22,912,371,
die B 21,692,149 seam cycles per token.

## Answer

All four programs give K1 token 8678, with both dies' x-out byte-identical to the anchor.
The card's program (p3, all three levers) runs die A at 19,285,763 and die B at 18,217,913
seam cycles per token: -15.8% and -16.0% (MEASURED). The pair is 125e6 / (A + B) =
**3.33 tok/s against 2.80** (DERIVED, +19%). A's per-job control falls from 13,511 to 1,650
cycles (die A, MEASURED by the breakdown sweep); the engine window is unchanged. Every
program lands within 1,046 cycles of the plan's model. The 500-token context test passes
(pair and single, ids identical to the previous card's). F2's guard fires and clears on
silicon.

## Procedure

1. Program both dies (`sqrl_bridge ... jccard_ajob1d.bit,jccard_ajob1d.bit skip 2542` on the
   BC-250). Load the own-PC weights and side images per die, from Task 10's program set
   (`jc_ajob_progs_2026-11-20b`), with verify. Broker in `~/jcajob`. Seam ID, CAPS,
   `err=0`, faults 0 and image MATCH on both dies.
2. K1 with p0 (narrow copy and drain through `a_io`, the control), p1 (+ F1 wide drain),
   p2 (+ F2 keep), p3 (+ F3 wide copy): a GDN re-zero before each, the seam job-cycle
   counter read after each. This isolates each lever's values and cycles on one bitstream
   (decision 4, the narrow flags).
3. `predict.py`: the plan's per-lever cycle model from the programs' own step lists plus
   the Task 2 baseline, against the eight KCYC lines.
4. `jc_ctxtest.sh` pair and single, N=500, JC_LOOP=1, the card's program (token.dtbl =
   p3); ids against `jccard_a450s1c`'s runs; a scan of every seam dump for XKEEP_REF.
5. The breakdown sweep (truncated programs N = 1..504 on die A and 1..488 on die B, all
   flagged with `--x-keep`) on the p3 program, against the 2026-11-15 sweep.
6. F2's teeth, last: `t1` flags the first XN consumer after a norm, a skip that A's own
   record cannot confirm (C10 refuses it host-side). Then the clear path with p3.

## Evidence

    K1 p0 last 8678  K1_ANCHOR_OK p0   KCYC p0 die A 22913712  die B 21694083  faults 0x00000000
    K1 p1 last 8678  K1_ANCHOR_OK p1   KCYC p1 die A 21151946  die B 20040003  faults 0x00000000
    K1 p2 last 8678  K1_ANCHOR_OK p2   KCYC p2 die A 20261020  die B 19138631  faults 0x00000000
    K1 p3 last 8678  K1_ANCHOR_OK p3   KCYC p3 die A 19285763  die B 18217913  faults 0x00000000

    PREDICT die A p0 predicted 22913289 measured 22913712 diff 423 OK
    PREDICT die A p1 predicted 21151751 measured 21151946 diff 195 OK
    PREDICT die A p2 predicted 20260697 measured 20261020 diff 323 OK
    PREDICT die A p3 predicted 19285085 measured 19285763 diff 678 OK
    PREDICT die B p0 predicted 21693037 measured 21694083 diff 1046 OK
    PREDICT die B p1 predicted 20039167 measured 20040003 diff 836 OK
    PREDICT die B p2 predicted 19137871 measured 19138631 diff 760 OK
    PREDICT die B p3 predicted 18216908 measured 18217913 diff 1005 OK
    PREDICT_DONE off 0

    CTXTEST_PASS mode pair dies A B N 500 SHORT repeats 2 tests 'input output'
    CTXTEST_PASS mode single dies A N 500 SHORT repeats 2 tests 'input output'
    IDS_SAME n500 input / n500s input / n500 output / n500s output
    XKEEP_SCAN_DONE (no file listed)

Breakdown, die A (MEASURED; 2026-11-15 before, 2026-11-20 after):

    class        before cycles  share   mean      after cycles  share   mean
    A               6,688,709  29.19%  21,858      3,058,290  15.86%   9,994
    A.win           2,554,328  11.15%   8,347      2,553,281  13.24%   8,344
    A.ctl           4,134,381  18.04%  13,511        505,009   2.62%   1,650
    B_JOB          11,485,306  50.13% 459,412     11,485,431  59.55% 459,417
    VEC_SWG         2,873,673  12.54%  87,081      2,873,409  14.90%  87,073
    TOTAL          22,913,133                     19,285,900

Die B: A.ctl 13,552 -> 1,668 cycles per job, A 27.71% -> 15.78%, B_JOB 58.00% of 18,218,131.

    BRK_CLOSURE die A ... diff -4147 (-0.0215%) -> OK
    BRK_CLOSURE die B ... diff +2104 (0.0115%) -> OK

F2 teeth and clear:

    T1 last 8678   K1_ANCHOR_OK_T1
    TEETH_FAULT_SET die A   status 0x00000001 done=1 err=0   faults 0x00000040
    TEETH_FAULT_SET die B   status 0x00000001 done=1 err=0   faults 0x00000040
    AFTER die A faults 0x00000000 (none)   AFTER die B faults 0x00000000 (none)   AFTER last 8678

## Measured and REJECTED (do not retry)

- The build path to this card, each with its own record:
  - adding xmem's CDC rows to the allowed list: act_mem_dp lost its block RAM to the group
    write (`2026-11-19_a450-xg-xmem-lutram.md`); the inference was fixed instead;
  - loosening the post-placement floorplan share: the card moved into SLR0 and was pinned
    to SLR1 instead (`2026-11-20_jccard-ajob-card-into-slr0.md`).

## Measurement traps hit

- `BRK_IDENTITY` fails on both dies (tail spread 821 on A and 833 on B, against bounds 758
  and 130), as it did on 2026-11-15 (827 and 1,249). The closure gate (within 0.02%) carries
  the totals, as recorded in `2026-11-15_jc-token-breakdown.md`.
- `sqrl_bridge` ignores SIGINT and keeps the BMC after "Bitstream Loaded". The first load
  got six connection resets in a row, and `--resume` then had no checkpoint. Stop it with
  TERM, by its `/proc/PID/exe`, before any `coe_load.py`.
- The context test's wall time is host-transport bound and is not a speed figure (a450
  silicon section 8). The tok/s above is DERIVED from seam cycles at 125 MHz.
- The copied sweep tools assumed die B's pad norms in two places (`--pads-b` default 66,
  and the pad-release assert). Both were fixed in the copy under
  `/mnt/storage/fk33_builds/breakdown_ajob_2026-11-20`, never in the original.

## Open

- The card-top `ga_desc` FSM around `a_io` and the `cm_rega` mux have value coverage on
  silicon only (K1 with p0 to p3 and the context tests), not in a GHDL bench.
- The aclk_a margin on this card is +0.072 ns at the real period (0.000 at the 2.15
  overconstraint): a thin margin for further growth on this die.
- B is now 59.6% of die A's token (459k cycles per job); it is the next target.
