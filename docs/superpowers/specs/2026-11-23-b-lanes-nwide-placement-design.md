# B widened and re-clocked: 16 lanes x 3 head engines on a 225 MHz block clock, the state mover on aclk_a, placed beside its HBM port (JC 27B)

Date: 2026-11-23, revision 2 2026-11-24, revision 3 2026-11-26. Status: revision 2 design approved in conversation
(Oren, 2026-11-24), awaiting spec review. Follow-on: background save/load overlap (backlog
11) stays a separate, later spec.

Revision history:
- rev 1 (2026-11-23): `B_RECUR_LANES=16` + NWIDE + B pblock in SLR0, all of B on clk_core;
  plan `docs/superpowers/plans/2026-11-23-b-lanes-nwide.md` (62a26a1e) was written against it.
- rev 2 (2026-11-24): Oren widened the scope for whole-FPGA use: head-parallel engines (H),
  the state mover on aclk_a 450 MHz (W), and B's compute on its own 225 MHz clock (`bclk`).
  rev 1's levers, switch, placement and verification stay; sections 2.3-2.6 and 3-6 are new
  or changed. The rev 1 plan is superseded and must be rewritten.
- rev 3 (2026-11-26): the 27B census MEASURED 0 URAM sites in column X7, so B's pblock
  becomes all of SLR0 with A's pblocks nested inside it (section 2.6, Oren's decision 6).

## 0. Why

B (Gated DeltaNet) is 59.55% of die A's token: 25 jobs x 459,417 cycles (MEASURED,
`/mnt/storage/fk33_builds/breakdown_ajob_2026-11-20/runs/analysis.txt`). It is bound by a
4-lane recurrence and narrow, serial movers, not by HBM: a job moves 3.36 MB (DERIVED),
~8.5x under a single port's floor. Oren's goal is to speed B up AND use more of the FPGA at
once: today LUT 46%, DSP 34%, BRAM 44%, URAM 8% on the die (MEASURED,
`hw/jc/card/results/jccard_ajob1d_2026-11-20/utilization.rpt`).

Constraint (Oren, 2026-11-23): **bit-exact only.** Values equal today's card; K1 x-out byte
compare stays the anchor.

## 1. B job today and after rev 1's levers

| part | today (cycles at 125 MHz) | after L+N (rev 1) |
|---|---|---|
| block run (sweep + conv/L2/scalar + drain/emit) | ~220,776 | ~73,202 (sweep 196.6k -> 49.2k) |
| mantissa load + save | ~98.4k | ~98.4k |
| exponent, conv-tap, constant movers | ~115k | ~9.5k (NWIDE) |
| adapter + seam | ~22.6k | ~22.6k |
| **job** | **459,417 MEASURED** | **~203k DERIVED** |

Block runs: 27B GHDL at 4 and 16 lanes, bit-exact against `ref/gdn_block_vec.c` on all
12,288 y, 786,432 state mantissas, 6,144 exponents (MEASURED in planning, about 3 h each).
Mover phases: MEASURED at the 27B shape (plan, "Predicted cycles per token").

## 2. Design

### 2.1 Lever L: `B_RECUR_LANES=16` (unchanged from rev 1)

Max lanes (`rtl/gdn_state_axi.vhd:212`). Sweep 196.6k -> 49.2k at 125 MHz (DERIVED).

### 2.2 Lever N: NWIDE (unchanged from rev 1)

`gdn_state_store`'s NWIDE literal becomes a top generic `B_NWIDE` (rev 1 plan ruling R1),
with a successor levers-off patch (R2). Narrow movers ~115k -> ~9.5k (MEASURED components).

### 2.3 Lever H: three head engines

- `NB_ENG = 3` copies of the 16-lane recurrence (`gdn_recur_pipe`) plus per-engine
  `gdn_head_emit`, over contiguous value-head groups of 16 (heads 0-15, 16-31, 32-47).
- **Bit-exact by construction**: each engine is the same arithmetic on disjoint heads; the
  only cross-head operations in `gdn_y_emit` are a running min (`e_y_raw`) and max (`amax`),
  which commute (`rtl/gdn_y_emit.vhd:278-281, 368`).
- **Lockstep key heads**: value head vh uses key head `vh mod 16` (`gdn_block.vhd:1138`), so
  with contiguous groups of 16, step i of every engine reads key head i: one `knb`/`qsb`
  read broadcasts to all three.
- **State store re-banked by group**: address `(h*128 + c)*NBR + g`
  (`rtl/gdn_state_mem.vhd:142-160`) splits on `h div 16` into 3 banks of 16 heads, each
  with its own read and write port (same 48 URAM, ESTIMATE).
- **Exponent store** (`gdn_exp_mem`, distributed RAM) split into 3 per-group banks.
- **`vbuf`** (read per column) gets one read port per engine or banks by group.
- **Output order**: `gdn_y_emit` gains an `in_head` port and writes `a_addr = h*DIM + j`, so
  y lands in head order whatever the arrival order; the adapter's `ybs` read is unchanged.
- **Shared emit chain** (rmsnorm, silu, serialisation): ~3 x 270 = ~810 cycles per 1,024-cycle
  head arrival (ESTIMATE, `gdn_emit_chain.vhd:51-58`); the deadline must be MEASURED by
  bisection, not computed. If it does not hold at 225 MHz, the chain is duplicated per
  engine (area, not values).
- Saving at 125 MHz terms: ~32.8k per job (DERIVED, research 2026-11-24). NB=4 would add
  ~4k for a fourth engine's area: rejected.

### 2.4 Clock domains

| domain | clock | holds |
|---|---|---|
| mover | `aclk_a`, 450 MHz (existing, A's clock) | the four state movers, B's side of the B/C HBM grant, the AXI to SAXI_30/31 at 256 bits natively (no clock converter for B) |
| block | `bclk`, 225 MHz, new: `aclk_a`/2 from the same MMCM | `gdn_block` with 3 engines, the resident state store (URAM), exponent store, conv taps and constants on chip, the emit chain |
| card | `clk_core`, 125 MHz (existing) | the B adapter (region-file q/k/v/z reads, y write-back), the sequencer handshake |

- **URAM is single-clock**: the resident store must live in `bclk`; the mover reaches it
  through async FIFOs (`rtl/async_fifo.vhd`, A's crossing pattern `rtl/mv_rcross.vhd`), 256
  bits at 450 in, written to the store at 512 or 1024 bits at 225 (450x256 = 115.2 Gb/s;
  225x512 = 115.2 Gb/s: 512 bits matches, 1024 gives headroom; the store's write width is a
  plan decision measured against the FIFO's fill).
- **Mover rate**: the HBM channel is 32 B x f_aclk = 14.4 GB/s; realistic 2.4x-3.6x of
  today's mantissa traffic (DERIVED; single-PC DRAM efficiency MEASURED only as >= 66.7%,
  `docs/debugging/2026-08-25_hbm-upper-bound-is-the-clock.md`). Mantissa load+save
  ~98.4k -> 27k-41k cycles in 125 MHz terms.
- **C keeps clk_core**: C's AXI master goes behind its own clock converter into the grant,
  which moves to `aclk_a`; grant request/grant handshakes with C cross through synchronisers.
- **Card <-> B**: job start/params into `bclk`, done/err back to `clk_core`; the adapter's
  q/k/v/z buffer (`qkv_b`) and y buffer become dual-clock BRAM (write clk_core, read bclk,
  and the reverse for y), or async FIFOs; the plan chooses per buffer and records it.
- **Clock generation**: `bclk` is a new output of the `aclk_a` MMCM (`jcc_clk_wiz_a_0` on the
  card) at `aclk_a`/2; its reset follows the `aclk_reset` / `lock_and` topology that
  STRAY-NEXTJOB (`gen_pcieep.py check_reset_topology`) already enforces.
- Every new crossing is a named entry in the card's CDC allowed list (a450 pattern); a
  crossing not on the list fails the build (as `A450HBM_CHECK_FAIL report_cdc` did).

### 2.5 The card switch

`JC_B_LEVERS=1` (requires `JC_A_TILED=1` and `JC_A_CLK_SPLIT=1`: `aclk_a` must exist) turns
on L, N, H and the re-clocking together, through `run_card.sh`, `gen_jc_card.py`,
`gen_fk33_card.py` (`FK33_B_LEVERS`, stamped). The plain FK33 path refuses
`FK33_B_LEVERS=1`. With the switch off, the card is unchanged byte for byte.

### 2.6 Placement (rev 3, 2026-11-26)

Rev 2's text, kept for the record: "As rev 1 (ruling R4 of the rev 1 plan): B's pblock
`pb_b_slr0` over column X7 of SLR0, `pb_a450_ip_x7` nested as a child; outcome X7 or SLR1. ...
If X7 cannot hold H, the spec's fallback is NB_ENG = 1 in SLR0 ... SLR1 (94.5% CLB) cannot
hold H."

WITHDRAWN (2026-11-26, the 27B census, `docs/debugging/2026-11-26_b-census-27b.md`): column
X7 holds 0 URAM sites (MEASURED) and B's resident store needs 48, so no B arm fits an X7-only
pblock, and "NB_ENG 1 in SLR0" cannot be built on that floorplan. MEASURED out of context:
one 16-lane engine is 201% of X7's LUT; three are 282%.

Rev 3 (Oren, 2026-11-26):

- **The region.** `pb_b_slr0` covers all of SLR0, `CLOCKREGION_X0Y0:CLOCKREGION_X7Y3`. Every
  A pblock the build made (`pb_a450_x0` .. `pb_a450_x6`, `pb_a450_ip_x*`) is nested as a child
  (`PARENT pb_b_slr0`, the nesting PBPROBE MEASURED as working). A's pblocks stay soft and keep
  their columns; B's cells (the split B under `gb_split`, i.e. `gdn_bsplit` and everything it
  instantiates) are confined to SLR0, and the placer chooses their columns, including the
  URAM-bearing ones. The card's other logic stays under `pb_card_slr1`.
- **The census rule.** Three engines are chosen when the on3 arm's out-of-context totals
  (an upper bound: parts do not sum across contexts) fit SLR0's FREE sites with 15% headroom
  on every resource (LUT, FF, RAMB36 sites as `RAMBFIFO36`, URAM, DSP). FREE means SLR0's
  sites minus the cells placed there on the current routed card (`jccard_ajob1d`), MEASURED
  on its checkpoint. Else one engine, still in SLR0 (on1 against the same free sites). SLR1
  only if neither fits.
- **Checks after placement** (refused before routing, the shape of `jcc_a450_placed`): B's
  placed primitives at least 80% inside SLR0 (`JCCARD_B_PLACED`); A's 24 of 24 tiles in
  column (`JCCARD_A450_PBLOCKS`; amended 2026-11-28, Oren: tiles 17 and 22, whose HBM ports
  SAXI_19 and SAXI_24 sit on a clock-region column border (MEASURED site positions), get two-column
  pblocks, X4+X5 and X5+X6, and count both columns as in column; every other tile unchanged); `JCCARD_CARD_SLR` unchanged for the non-B card.
  After routing: `aclk_a`, `bclk` and `clk_core` WNS >= 0.
- **A's margin.** `aclk_a` has +0.072 ns on `jccard_ajob1d`. B's cells now share A's columns.
  The B gate design (verification step 5) routes A and B together before any card build, so
  a cost to A shows there, not on a card build.
- **Cost of this choice.** B leaves SLR1 (about 70k LUT today, MEASURED in context), which
  relieves SLR1's 94.5% CLB. C's clock converters and the B/C grant sit beside the HBM ports
  (their IP pblocks, Task 21).

### 2.8 Clocks and timing closure (rev 4, 2026-11-30, autonomous ruling)

The rev 3 gate runs routed but missed: NB_ENG 3 aclk_a -0.401 / bclk -0.522 (SLR0 93% CLB);
NB_ENG 1 aclk_a -0.244 / bclk -0.217 / bclk->aclk_a -0.225 on 192 endpoints (80% CLB)
(MEASURED, `docs/debugging/2026-11-29_b225-timing.md`). A alone has no 450 MHz margin to give
a co-tenant (+0.019/+0.028 gate, +0.072 card). Ruling, after a Fable consult (advice recorded
in the ledger):

1. **aclk_a 400 MHz, bclk 200 MHz** (same MMCM, same 2:1), `JC_B_NB_ENG=1`, B in SLR0 as 2.6.
   Cost DERIVED ~4% of pair tokens/s against the levers' gain; 450/225 is a later claw-back.
   Applies to the JC levers card only; `JC_B_LEVERS=0` cards keep 450.
2. **l2norm_rs emit pipelined** (sum registered, shift and saturate the next cycle) and the
   `l2_x` write mux registered: bit-exact, one cycle per emit.
3. **The bclk->aclk_a crossing at `gdn_state_axi`'s `state_base + layer*LAYER_STRIDE`**: the
   per-layer base is computed and registered on the bclk side, so the crossing is FF to FF.
4. Gate pass: all three clocks >= 0 routed and the bclk->aclk_a row >= 0. If aclk_a misses by
   more than ~0.1 ns, the next step is 375/187.5, not more floorplanning.

NB_ENG 3 is retired for this card (~5% of the token, DERIVED in the ledger), and confining B
to A-free regions and B in SLR1 are rejected (census and capacity, ledger 2026-11-30).

### 2.7 Out of scope

Background save/load overlap (spec 2), multi-issue sequencing, B on the FK33 cards, any
value change, striping B's state over two pseudo-channels (beyond 3.6x mover rate).

## 3. Verification

1. **27B phase profile** (GHDL, rev 1 Task 3's bench) extended to the new structure: per-phase
   cycles with 3 engines, mover at 450 and block at 225 (bench clocks at those periods),
   reported in both native and 125 MHz-equivalent cycles.
2. **Values**: all lever combinations bit-identical to `ref/gdn_block_vec.c` at DIM 128 gate
   rows and the one-time 27B runs (y, state mantissas, exponents, conv taps), including
   NB_ENG 1 vs 3 and token 0 vs token 1 (carried state).
3. **Multi-clock benches**: the store, FIFOs and adapter crossings simulated with the real
   clock ratios (450/225/125) AND with jittered/ratio-swept clocks (e.g. 450/200/125,
   450/225/100) so a crossing that only works at the nominal ratio is caught.
4. **Teeth** (mutants built in the RTL, each KILLED, each with a surviving attribution
   control): rev 1's lane, exponent and tap mutants; plus an engine head-group skew (engine 2
   given group 1's base), a dropped `in_head` (arrival-order y), an async-FIFO full/empty
   off-by-one, and a missing synchroniser on the grant handshake (caught by the CDC check,
   not GHDL: record which tool kills it).
5. **Timing before the card build** (Vivado non-hardware, one lane, memory budget stated):
   - OOC: one engine and the 3-engine block at 225 MHz; the mover at 450 MHz.
   - A B gate design in the a450 pattern (`hw/jc/a450/run_a450.sh` style: real HBM IP,
     pblocks, explore directives) with the mover on SAXI_30/31 at `aclk_a` and the block at
     `bclk`: routed WNS >= 0 on all three clocks, `report_cdc` clean against the allowed
     list.
6. **Cycle prediction**: a script from the profile bench's per-phase numbers to seam cycles
   per token per die, as a band over HBM latency; silicon within ~2k of the band.
7. **Gate**: full GHDL gate `--jobs 1`; elaboration rows for every new generic; no new
   `check_elab_rows` exemption at the end.
8. **Card build** (Oren's go): `JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 JC_B_LEVERS=1`,
   explore, overconstraint as closed. Gate: `JCCARD_DONE`, WNS >= 0 on `clk_core`, `aclk_a`
   and `bclk`; A floorplan 24/24; `JCCARD_B_PLACED`; generics bound (`RECUR_LANES 16`,
   `NWIDE 1`, `NB_ENG 3` [superseded by 2.8 (rev 4): NB_ENG 1]); CDC allowed list clean.
9. **Silicon** (main session only): K1 8678 with both x-outs byte-identical; seam cycles
   against the band; 500-token ctxtest pair and single, ids identical to `jccard_ajob1d`'s;
   the breakdown sweep for the new B_JOB.

## 4. Expected result (ESTIMATE until verification step 1 measures it)

| | today (MEASURED) | rev 1 (L+N) | rev 2 (L+N+H+W+bclk) |
|---|---|---|---|
| B_JOB, 125 MHz-equivalent cycles | 459,417 | ~203k | ~80k |
| die A token | 19,285,763 | ~12.9M | ~9.8M |
| pair at 125 MHz seam | 3.33 tok/s | ~4.95 tok/s | ~6.6 tok/s |

rev 2's ~80k: block ~40k at 125 MHz after H, halved by `bclk` (~20k; the conv/L2/scalar front
and y-emit tail are serial and also halve); mantissa movers ~27-41k; small movers ~3k at 450;
adapter ~22.6k at `clk_core` (unchanged). DERIVED from the rows above; the profile bench
replaces it.

## 5. Risks

1. **SLR0 X7 capacity** for 3 engines plus the 450 MHz mover: the census decides; fallback
   NB_ENG = 1.
2. **Timing**: B's 16-lane DSP chains at 225 MHz (never timed above 125); the mover at 450
   next to A in SLR0 while `aclk_a` has +0.072 ns on `jccard_ajob1d`. Gated by step 5 before
   the card build.
3. **New crossings**: three domains, dual-clock buffers, the grant handshake; gated by the
   multi-clock benches, the CDC allowed list and the mutants.
4. **Emit-chain deadline at NB_ENG 3** (columns drop silently; only `STRICT_PRODUCER`
   catches it): measured by bisection; fallback a per-engine chain.
5. **Mover rate** rests on unmeasured single-PC DRAM efficiency (2.4x-3.6x band).
6. **Size of the change**: the largest B change so far; one card build, preceded by the B gate
   design, so a timing miss is found before the card build is spent.

## 6. Decisions (Oren)

2026-11-23:
1. Bit-exact only.
2. Rev 1 approach (levers + placement + measured profile, one card build); overlap later.
3. Rev 1 sections approved.

2026-11-24:
4. Widen this spec before executing: head-parallel B and the wide state path ("Both").
5. Clocks: the state mover on `aclk_a` (450 MHz); B's block on its own clock; `bclk` =
   225 MHz (`aclk_a`/2 from the same MMCM).

2026-11-26:
6. Placement: B's region is all of SLR0 with A's pblocks nested as children; three engines
   when on3 fits SLR0's measured free sites with 15% headroom, else one engine in SLR0
   ("Design SLR0 region", then "Approved, amend spec").

2026-11-28:
7. A's border tiles: tiles 17 and 22 get two-column pblocks and a two-column in-column test; then
   the three-engine gate is rerun ("Approve, rerun NB3").
8. Border tiles are every tile whose HBM port sits on a column border by the measured rule:
   on this device tiles 2, 6, 11, 17 and 22 ("All five", 2026-11-29). Item 7's "17 and 22" is
   superseded by this rule.
