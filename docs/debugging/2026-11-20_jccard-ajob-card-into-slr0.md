# Lever card build: the card's logic moves into SLR0 and pushes 5 A tiles out of their columns

## Question (2026-11-20)

Task 11 of plan 2026-11-17-a-job-overhead: the JC card with all three A levers
(`JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1`, explore, overconstraint 2.15), ajob
`93f62684`, root `/mnt/storage/fk33_builds/jccard_ajob1b` (and the identical diagnostic rerun
`jccard_ajob1c`, `d985b09f`). Symptom, before routing:

    JCCARD_A450_PBLOCKS placed pblocks 8 tiles_inside 19 ip_inside 10 min_in_column 0.622 failures 5
    A450PB_PLACED tile 17 column X4 primitives 8889 unplaced 0 sites 753 in_column 0.622 outside {X5Y1:152 X6Y1:6 X5Y0:126 X6Y0:1} BAD
    JCCARD_FAIL a450 floorplan after placement: 5 failure(s), 19/24 tiles, 10/10 IP cells inside

## Answer

The placer moved about 24k of the card's placed sites from SLR1 into SLR0: B's u_gdn, the
vector unit, the RMS unit, a_io and the fetcher landed in rows Y0-Y3 of A's columns. The
soft A pblocks let the tiles spill into the neighbouring columns. jccard_a450s3, the same tree
without the levers, had placed 96% of the card in SLR1 on its own. The levers grew the card by
only +8.3k LUTs (+3%), with BRAM unchanged at 335. The trigger is a different global placement
solution, not tile growth or a resource shortage.

## Procedure

1. Synthesis utilization, s3 against ajob1b (`*_utilization_synth.rpt`), for the card and
   the engine: the card has LUT 277,843 -> 286,136, FF +662, BRAM 335 -> 335. The engine is unchanged.
   This rules out a resource jump.
2. Per-tile placed lines: the same 5 tiles were 0.971-1.000 in s3 and are 0.622-0.791 now.
   Primitive counts per tile are 8,833 -> 8,889-8,985 and sites 677 -> 896 (tile 4): the tiles
   are spread out, not grown.
3. `build_card.tcl` now writes `placed_refused.dcp` before refusing (d985b09f). Rerun as
   jccard_ajob1c: identical BAD lines (the placement is deterministic).
4. Column occupancy (`/mnt/storage/fk33_builds/scratch/ajo/fp/occ.tcl`) on s3's routed dcp
   and ajob1c's placed dcp: primitives in rows Y0-Y3 of columns X0, X1, X3, X4, X5 and X6, by
   hierarchy.
5. Placed sites per SLR for card/eng/tok/aur (`fp/slr.tcl`) on both checkpoints.

## Evidence

Placed sites, by SLR (MEASURED, fp/slr_*.txt):

    s3    card SLR0  1929  SLR1 51207   eng SLR0 23644   tok SLR0 1473   aur SLR0 382
    ajob  card SLR0 26139  SLR1 37121   eng SLR0 25509   tok SLR0 1368   aur SLR0 397

Largest new occupants of A's columns, rows Y0-Y3 (ajob minus s3, primitives):

    X6  +32058 card/u/gb_real.u_gdn     +4071 card/u/gb_real.gen_st_tier.u_state
    X5  +17787 card/u/gb_real.u_gdn
    X1   +8826 card/u/ga_desc.u_io      +3059 card/u/u_fetch
    X0   +8050 card/u/u_vres
    X3   +7332 card/u/gen_vstub[0].gvr.u_rms
    X4   +5091 card/u/gb_real.u_gdn     +2541 card/u/u_fetch

## Fix

`build_card.tcl`: in split builds, a pblock `pb_card_slr1` (`CLOCKREGION_X0Y4:X7Y7`) holds
the whole card cell, which reproduces s3's arrangement. A post-placement line
`JCCARD_CARD_SLR sites_slr0 <n> sites_slr1 <n>` records the result. The Tcl was tested on
ajob1c's placed checkpoint: `JCCARD_CARD_SLR sites_slr0 26139 sites_slr1 37121`, which
matches step 5.

## Measured and REJECTED (do not retry)

- Lowering A450PB_MIN_IN, or counting tiles instead of shares: rejected. The check
  correctly found tiles out of their columns. The guard exists because an unfloorplanned A
  failed 450 MHz (2026-11-15_a450-card-split-timing.md).
- EXCLUDE_PLACEMENT on the A pblocks: rejected without a run. Each pblock is a full SLR0
  column (CLOCKREGION_X<x>Y0:X<x>Y3), so exclusion would reserve nearly all of SLR0 for A
  and push the Aurora fabric logic (382-397 sites in SLR0, beside GTYE4_CHANNEL_X0Y0) and
  the token loop away from their pins.
- A plain rerun: placement is deterministic (ajob1c reproduced ajob1b exactly).

## Measurement traps hit

- s3's checkpoint is routed (after phys_opt) while ajob1c's is placed. Column totals are
  therefore approximate, but the effect (0 against tens of thousands of card cells per
  column) is far larger than phys_opt's moves.
- The first ajob1 launch failed on a full /mnt/storage, not on this (see the plan ledger).

## Open

- Whether the card in SLR1 closes clk_core with a_io's x group port crossing to A's
  xmem in SLR0 (one SLR crossing on a 2.5 ns path with an 8.0 ns period; ESTIMATE: fine).
- Whether aclk_a closes with the tiles back inside: the next build answers it.

## CORRECTION 2026-11-20 (after jccard_ajob1d)

Both items under "Open" are answered by `jccard_ajob1d` (2b5fefea, with this fix):
`JCCARD_CARD_SLR sites_slr0 0 sites_slr1 51897`, 24/24 tiles in column (min 0.860),
aclk_a +0.072 ns at 2.222 ns (0.000 at the 2.15 overconstraint), JCCARD_WNS 0.036,
WHS 0.006, JCCARD_DONE (MEASURED). On silicon, K1 is identical and the context test passes
(`2026-11-20_jc-a-job-overhead-silicon.md`). The Open list above is superseded, not deleted.
