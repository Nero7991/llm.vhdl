# The B levers card build (jccard_blanes1, jccard_blanes2): two refusals, 2026-11-30

## The question

2026-11-30. The JC 27B card with the B levers (spec rev 4, section 2.8): `JC_A_TILED=1
JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 JC_B_LEVERS=1 JC_B_NB_ENG=1`, aclk_a 400 MHz, bclk 200 MHz,
`--b-place slr0`, explore, over-constraint 2.15, xcvu35p-fsvh2104-2L-e, blanes at 67619c0f
through 1f030039. The B gate design (`b225_3_2026-11-30/full_400`) closed this RTL. Why did the
card refuse twice?

## The answer

1. **jccard_blanes1:** two HBM-side IP cells (bcgrant 0.688, bc_rs1 0.737 in column) spilled from
   X7 into X6, because the card did not harden the X6/X7 A pblocks as the gate's `-ip-hard x6,x7`
   does. Fixed by 1f030039 (shared `jcc_ip_hard`); jccard_blanes2 placed 12/12, min 0.903.
2. **jccard_blanes2:** routed, then refused at the B CDC read-back because `done_tsd` has no cells
   on the card. `u_tsd` (the store-done toggle) is pruned to one LUT, because the JC wrapper does
   not use `bst_done`. The crossing does not exist on the card, so the check was wrong, not the
   design. Behind it, a real timing miss the build had not printed yet: **bclk -> aclk_a -0.139 ns
   on 31 of 146 endpoints**, from the per-layer base registers that Task 20c added on bclk
   (`lbase_e`, `lbase_c`) and `j_layer` replicas (`_psdsp`) to the movers' address logic on aclk_a.
   The paths are 3 levels and 1.8 ns of data, but they were timed at one aclk_a period with -0.67 ns
   of clock skew. The values are quasi-static, so the right constraint is a datapath-only bound
   of one bclk period, like the existing job-value bound.

## Procedure

1. `JCCARD_A450_PBLOCKS_BAD` lines in jccard_blanes1's build.log named the two cells and the
   regions they spilled into.
2. jccard_blanes2's build.log: `JCCARD_B_BCDC_FAIL done_tsd: 0 source(s), 0 destination(s)`.
3. Main-session probe of `proj/jc_card_routed.dcp` (`diag/probe.tcl`, `diag/probe2.tcl`, non-hardware
   Vivado): cell counts under `u_tsd` and `u_tdn`; setup and hold WNS per path group; the 40 worst
   bclk -> aclk_a paths with levels, data delay and skew; report_timing_summary.

## Evidence (MEASURED, Vivado 2023.2, routed checkpoint)

```
PROBE u_tsd cells 1            (u_tsd/d_pulse_i_1__3 only)
PROBE u_tdn cells 15
PROBE WNS clk_out3 (core 125)  setup 0.028  hold 0.004
PROBE WNS clk_out1_a (aclk_a)  setup -0.139 hold 0.009   (group includes the inter-clock rows)
PROBE WNS clk_out2_a (bclk)    setup 0.000  hold 0.001
timing summary, intra-clock:   aclk_a WNS 0.136 (817,634 endpoints), bclk 0.000, core 0.028
inter-clock bclk -> aclk_a:    WNS -0.139, TNS -0.995, 31 failing of 146
worst: lbase_e_reg[4]/C -> gk1.u_kdma/bst_awaddr[5]_INST_0_i_1_psdsp_1/D
       slack -0.139  levels 3  data 1.818  skew -0.668
JCCARD_OVERCONSTRAIN_RELEASED aclk_a slack -0.214 at the over-constraint, 0.136 at the real period
run: peak 22.5 GB + 8.0 GB swap, sys min MemAvailable 1.25 GB, 0 routing errors
```

The gate (full_400) had bclk -> aclk_a +0.026 on the same RTL. Card placement differs, and the
margin was never real (routed differences under ~0.75 ns are not results).

## Measured and REJECTED, do not retry

- A card build without the X6/X7 pblocks hardened: bcgrant and bc_rs1 spill into X6 (jccard_blanes1).
- Treating `done_tsd` as a required crossing on the card: it is pruned there by design.

## Traps hit

- The card's WNS check had not run yet when the CDC read-back refused, so `JCCARD_WNS_CLK` lines
  are absent from jccard_blanes2's log. The inter-clock miss was only visible from the probe.
- The gate's +0.026 on bclk -> aclk_a read as closure. It was a margin of 26 ps, below the noise.

## Fix (ruling, ledger 2026-11-30)

Task 24c: a datapath-only bound of one bclk period from the per-layer base registers and `j_layer`
(including replicas) to aclk_a, shared by gate and card. `done_tsd` is reported ABSENT on the card
only when both of its ends are pruned. A resume mode finishes jccard_blanes2 from its routed
checkpoint: timing exceptions change the analysis, not the netlist or the routing.

## Open, not yet answered

- Whether the resumed jccard_blanes2 passes every post-route check with the bound in place.
- bclk intra-clock WNS is exactly 0.000 and core is +0.028: no margin anywhere.
