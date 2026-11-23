# B at 16 lanes with wide narrow-movers, placed beside its HBM port (JC 27B)

Date: 2026-11-23. Status: design approved in conversation (Oren, 2026-11-23), awaiting spec
review. Follow-on: background save/load overlap (backlog 11) is a separate, later spec.

## 0. Why

After the A job-overhead work (`docs/debugging/2026-11-20_jc-a-job-overhead-silicon.md`),
B (Gated DeltaNet) is 59.55% of die A's token: 25 jobs x 459,417 cycles (MEASURED,
`/mnt/storage/fk33_builds/breakdown_ajob_2026-11-20/runs/analysis.txt`), constant per job.
B is not bound by HBM bandwidth: a job moves 3.36 MB (DERIVED), about 54k cycles at one
32 B per core-cycle port, so 459k is ~8.5x the single-port floor. It is bound by a 4-lane
recurrence sweep and narrow word-per-cycle movers, run strictly in series
(`rtl/gdn_job_seq.vhd:171,195-290`).

Constraint from Oren (2026-11-23): **bit-exact only.** Values must equal today's card (K1
x-out byte compare stays the anchor); speed comes from width, placement and movers only.

## 1. Current B job (27B), estimated anatomy

| phase | cycles | source |
|---|---|---|
| recurrence sweep, 48 x 128 x 128 / 4 lanes | ~196.6k | DERIVED (`B_RECUR_LANES=4`, `rtl/fk33_llama_top.vhd:904-906`) |
| rest of gdn_block (conv, L2, scalar, drain) | ~26k | ESTIMATE (9B 18.4k scaled) |
| narrow movers: exponents, conv taps, constants (NWIDE off) | ~115k | DERIVED from 9B per-beat MEASURED (`docs/debugging/2026-09-20_b-job-660k-cycles.md:160-165`) |
| mantissa load + save, 49,152 beats each at 1.0 c/beat | ~98.4k | DERIVED, same source |
| refill (S_TAP) + adapter copy-in/drain | ~24k | ESTIMATE (9B 16.4k + 2.6k) |
| **total** | **~460k** | against 459,417 MEASURED |

No 27B phase profile exists; section 3 step 1 replaces these with measurements.

## 2. Design

### 2.1 The two levers (both exist, both benched at 9B, neither shipped)

- **`B_RECUR_LANES=16`** (max: `rtl/gdn_state_axi.vhd:212` needs WPB = 256/(LANES*16) >= 1).
  Sweep ~196.6k -> ~49.2k (DERIVED). 9B GHDL: gdn_block 149,579 -> 51,157, values
  bit-identical, +48 DSP, +7,865 LUT OOC (MEASURED, `docs/worklog/WORKLOG-through-2026-10-05.md:767-776`).
- **NWIDE** (`rtl/gdn_state_store.vhd`, one generic): the exponent, conv-tap and constant
  movers move a full 256-bit word per cycle instead of one element per cycle. 9B bench:
  307,784 -> 222,805 per job (MEASURED, 660k doc :724-729). ~110k of the ~115k narrow-mover
  cycles at 27B (DERIVED). Latency-sensitive at 9B (`ld_conv` 1,542 / 1,581 / 2,403 at
  latency 0 / 40 / 80), so the bench sweeps latency.
- NWIDE is off on every card only by the blanket levers-off rule (`hw/fk33/CLAUDE.md`,
  `build12_levers_off.patch`); no hazard is recorded against it. This spec lifts it for B
  on the JC card only; `FAST_POP`, `SWEEP_PIPE`, `SCORE_EARLY` stay off.

### 2.2 The card switch

`JC_B_LEVERS=1` (requires `JC_A_TILED=1`, like `JC_A_LEVERS`): carried through
`hw/jc/card/run_card.sh` (echo, refusal of values other than 0/1, PROVENANCE `jc_b_levers=`),
`gen_jc_card.py` (`jc_card_env`, stamp inputs) and `gen_fk33_card.py` (`FK33_B_LEVERS`,
stamped), binding `B_RECUR_LANES=16` and `NWIDE=true` on the card. The plain FK33 path
refuses `FK33_B_LEVERS=1` (no change to FK33 cards; the same shape as review I1's fix for
`FK33_A_LEVERS`). With the switch off, the card is unchanged byte for byte.

### 2.3 Placement

- The card is pinned to SLR1 (`hw/jc/card/build_card.tcl`, `pb_card_slr1`), where CLB is
  94.52% (MEASURED, `hw/jc/card/results/jccard_ajob1d_2026-11-20/utilization.rpt:351-377`).
  SLR0 is at 50.3% CLB.
- B's state master reaches HBM at SAXI_30 (`bc_port_grant` m0, shared with C), clock-region
  column X7 of SLR0. A's tile pblocks end at SAXI_25 (column X6).
- **B gets its own pblock `pb_b_slr0`**, overriding `pb_card_slr1` for B's hierarchy
  (`card/inst/u/gb_real.*`), over the SLR0 clock regions that hold no `pb_a450_*` pblock,
  starting from column X7. The build computes the region list from the A pblocks it just
  made; it does not hard-code columns.
- **Census before the card build** (Vivado, non-hardware): B's OOC needs at the 27B shape
  with the levers on (LUT, FF, DSP, BRAM, URAM: the resident layer is ~48 URAM, ESTIMATE)
  against the free sites in the candidate SLR0 regions. Rules:
  - fits in X7: pblock X7;
  - else: grow to the next free SLR0 column(s);
  - else: B stays in SLR1, and the spec's estimate is re-stated with the measured SLR1 margin.
  The census result is recorded before the build is requested.
- **Post-placement checks** (sentinels, refused before routing, in the shape of
  `jcc_a450_placed`): B's placed sites >= 80% inside `pb_b_slr0` (`JCCARD_B_PLACED`); A's
  24/24 tiles still in column; `JCCARD_CARD_SLR` unchanged for the non-B card.
- B stays on clk_core (125 MHz). Card <-> B crosses SLR1/SLR0 at an 8 ns period.

### 2.4 Out of scope

Overlap of save/load with other work (spec 2), a faster B clock, any value change, B on the
FK33 cards, and C's shared grant (B and C keep SAXI_30 as today).

## 3. Verification

1. **27B B phase profile bench** (GHDL, new or extended from `tb_bmover_phases`): one B job
   at the 27B shape (VH 48, DK=DV 128, QKVN 10,240, the manifest's layer layout), with
   per-phase cycle counters, for LANES 4/16 x NWIDE off/on (4 rows), HBM latency 0/40/80 on
   the NWIDE rows. Output: `BPHASE` lines per phase, MEASURED.
2. **Values**: all four rows produce bit-identical y, saved mantissas, saved exponents and
   saved conv taps, compared against the existing B value reference at the 27B shape (and
   against each other). A row that differs fails the gate.
3. **Teeth** (mutants built in the RTL, run through the gate harness, each must be KILLED; an
   attribution control for each must SURVIVE):
   - lane skew in the 16-lane recurrence (`gdn_recur_pipe`);
   - exponent word misalignment in the NWIDE exponent mover;
   - conv-tap word order in the NWIDE tap mover.
4. **Cycle prediction**: a `predict` script turns the bench's 27B per-phase numbers into
   expected seam cycles per token for each die (today's measured p3 numbers minus the per-job
   B saving times the B job count, 25 on die A and 23 on die B). Silicon must land within
   about 2k cycles per die.
5. **Gate**: the full GHDL gate at `--jobs 1`; elaboration rows for `B_RECUR_LANES=16` and
   NWIDE on the card top; `check_elab_rows.py` with no new exemption at the end.
6. **Card build** (Oren's go): `JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 JC_B_LEVERS=1`,
   explore, overconstraint 2.15, swap guard. Gate: `JCCARD_DONE`, both clocks >= 0,
   `JCCARD_A450_PBLOCKS` 24/24, `JCCARD_B_PLACED` ok, generics bound in the log
   (`B_RECUR_LANES 16`, `NWIDE 1`).
7. **Silicon** (main session only): program and load as in the a-job-overhead record; K1
   8678 with both x-outs byte-identical to `jc27b_ownpc_2026-11-11`; seam cycles per token
   against the prediction; 500-token ctxtest pair and single with ids identical to
   `jccard_ajob1d`'s; the breakdown sweep for the new B_JOB cost. Lane and NWIDE attribution
   is from the bench only (they are build-time, not program flags); the record says so.

## 4. Expected result (ESTIMATE until step 1 measures it)

| | today (MEASURED) | expected |
|---|---|---|
| B_JOB | 459,417 | ~200k (196.6k -> 49.2k sweep, ~115k -> ~5k movers) |
| die A token | 19,285,763 | ~12.8M (25 x ~259k saved) |
| die B token | 18,217,913 | ~12.3M (23 x ~259k saved) |
| pair at 125 MHz | 3.33 tok/s | ~4.9 tok/s (DERIVED from the line above) |

## 5. Risks

- **SLR0 capacity for B** (URAM in particular): answered by the census before the build.
- **aclk_a margin**: +0.072 ns on `jccard_ajob1d`. B moving into SLR0 changes A's
  neighbourhood; the A floorplan check and routed WNS gate it.
- **NWIDE latency sensitivity**: the bench's latency sweep; HBM latency through the JC's
  clock converter at 125 MHz is unmeasured.
- **B + C share SAXI_30's grant**: faster B traffic holds C off for shorter bursts, not
  longer; no change expected, checked by the cycle prediction (C's cycles in the sweep).

## 6. Decisions (Oren, 2026-11-23)

1. Bit-exact only.
2. Approach 1 now (levers + placement + measured profile, one card build); overlap later as
   its own spec.
3. Sections 1 (scope), 2 (placement) and 3 (verification) approved as presented.
