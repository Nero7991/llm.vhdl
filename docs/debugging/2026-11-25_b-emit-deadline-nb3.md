# 2026-11-25: the emit chain's per-head deadline at NB_ENG 3

Plan `docs/superpowers/plans/2026-11-23-b-lanes-nwide.md` Task 11 (spec 2.3 and 5.4, ruling
R35). Branch `blanes`, tree at `ca47847f`, GHDL 6.0.0 mcode. Simulation only: no hardware, no
Vivado. The branch moved to `0df859e0` during the runs; `git diff ca47847f 0df859e0` touches only
`rtl/gdn_state_axi.vhd` under `rtl/`, which is outside this bench's analysis list.

## 1. The question

Verbatim from the Task 11 brief: "the shared chain carries about 3 x 270 = 810 cycles of serial
work per 1,024-cycle head arrival at 16 lanes (ESTIMATE ...); this project has over-predicted this
deadline three times (the chain's own header), so it is measured. EMIT_PAD adds p idle cycles to
each served head; the largest p with zero refused columns is the margin per head (R35)."

The symptom that reopened it. The brief's refusal bisection
(`sim/tb_gdn_block_vec`, KH 2, VH 6, DIM 128, 16 lanes, 2 layers, 2 tokens, STRICT_PRODUCER on)
gave, MEASURED:

```
BDEADLINE nb=3 pass_max=1024 fail_min=none
BDEADLINE nb=1 pass_max=927 fail_min=928
```

At NB_ENG 3, BPHASE_BLOCK went from 6302 cycles per token at pad 0 to 11288 at pad 1024, bit-exact
and with nothing refused. It looked as if gdn_block absorbed a slow chain by STALLING, which
contradicts gdn_recur_pipe being non-stallable. Two questions: what is the stall, and what is the
real margin at NB_ENG 3?

## 2. The answer

**There is no stall.** Nothing in gdn_block or gdn_recur_pipe waits on the chain while columns
flow: the sweep issues one group per cycle unconditionally (`P_COL`), and the only wait on the
chain is `P_WAITY`, after every column of the invocation has already been accepted. At VH 6 and
NB_ENG 3 each engine owns G = 2 heads per token, and gdn_head_emit has two column banks, so no
third head can ever meet two occupied banks: the slow chain only lengthens `P_WAITY`. The refusal
bisection cannot fail at that shape, which is a property of the test shape, not of the design. At
VH 12 (G = 4) the same slow chain LOSES columns at NB_ENG 3 (MEASURED, section 4): the deadline
is still a correctness question, caught by STRICT_PRODUCER and `dbg_col_drop`.

**The margin is MEASURED by the cycle knee: 44 cycles per head** (`BDEADLINE_KNEE ... knee=44`),
the largest EMIT_PAD at which no 1,026-cycle round carries chain backlog into the next. Decision:
`BDEADLINE_DECISION shared margin=44`. It matches the chain-only bench's 44
(`sim/tb_gdn_emit_chain_nb3.vhd`, non-stallable producers, Task 8b) to the cycle.

## 3. The procedure

All runs from a frozen `git archive` of `ca47847f` (ghdl-mcode refuses to run once a source
changes after analysis, and other tracks commit to this worktree). `sim/bdeadline.sh <outdir>
[jobs]` runs every arm below as a parallel k-ary search over p in [0, 1024] (monotone predicate,
checked: a true above a false is logged as `BDEADLINE_WARN nonmonotone`).

1. **Read the RTL for a stall** (`rtl/gdn_block.vhd` at `7687a408` and later, `rtl/gdn_emit_chain.vhd`,
   `rtl/gdn_head_emit.vhd`). Isolates: is there a ready path from the chain back into the sweep?
2. **Arm R, refusals, VH 6, NB_ENG 3 and 1** (the brief's bisection, kept). Isolates: refusal
   margin at this shape. NB_ENG 1 is the control that the detector fires at all in this bench.
3. **Arm S, cycles, VH 6, NB_ENG 3.** BPHASE_BLOCK cycles per token against p.
   - `flat_max`: largest p whose cycles equal pad 0's (the zero-slowdown point asked for).
   - Tail slope s = c(B+1) - c(B) at B = flat_max + 1: the pads between the last round's
     back-to-back services, which are on the path at every p.
   - `knee`: largest p with c(p) = c(B) + s(p - B). Above it, cycles carry a per-round backlog.
4. **Arm G, refusals, VH 12, NB_ENG 3** (G = 4 heads per engine). Isolates: does a slow chain
   lose columns at NB_ENG 3 once a third head per engine exists? This is the teeth for reading
   the knee as a deadline rather than a speed number.
5. **Arm T, a table** of cycles at fixed pads, with each pad's distance off the tail slope.

## 4. The evidence

### Why nothing stalls (step 1, read from the RTL)

- `rtl/gdn_block.vhd` `P_COL`: `st_ren_i <= '1'` every cycle `gapc = 0`; no term reads
  `ec_col_ready` or `colx_r`. Those two are read only in the collector, to set `drop_r` (the
  synthesizable STRICT_PRODUCER half, `dbg_col_drop`) when a valid column meets a low ready.
- gdn_recur_pipe has no ready input (block header, SEAM 4).
- `P_DRAIN` waits for `res_cnt = NCOL_E` (all columns produced); `P_WAITY` then waits for
  `ec_done`. `busy` is `ph /= P_IDLE`, so BPHASE_BLOCK includes P_WAITY, and the bench starts the
  next token only after `busy` falls. The chain's backlog is drained every invocation.
- `rtl/gdn_head_emit.vhd`: `in_ready <= not pending(wb)`, and a bank's `pending` clears only at
  `o_ack`. At NB_ENG > 1 `o_ack` is the chain's pickup (RESULT_LATCH, Task 8b). A column is
  refused only when the bank being filled still holds an unpicked head, i.e. when head n+2 of an
  engine arrives before head n is picked up. At G = 2 there is no head n+2.
- Why NB_ENG 1 drops instead: G = 6 heads on one engine, so head n+2 exists for n = 0..3, and
  at NB_ENG 1 the ack is at rn_done, not pickup.

So the "stall" at VH 6, NB_ENG 3 is lossless by CAPACITY (2 heads, 2 banks), and the extra cycles
are P_WAITY. No path exists where a stall could drop a column, because no stall exists; the path
that drops columns is the ordinary refusal, which arm G shows at NB_ENG 3.

### Raw lines

Run `bash sim/bdeadline.sh /mnt/storage/fk33_builds/scratch/blanes/bdl2 10`, MEASURED (GHDL):

```
BDEADLINE nb=3 pass_max=1024 fail_min=none
BDEADLINE_DETECTOR nb=1 pad=928 rtl/gdn_emit_chain.vhd:385:9:@6715500ps:(assertion failure): gdn_emit_chain: engine 0 offered a column that was refused while STRICT_PRODUCER is set: it is LOST (lever H deadline)
BDEADLINE nb=1 pass_max=927 fail_min=928
BDEADLINE_SLOW nb=3 flat_max=1 slow_min=2 cycles_at_0=6302
BDEADLINE_KNEE nb=3 tail_slope=2 from_pad=2 knee=44 off_slope_min=45
BDEADLINE_DETECTOR_G4 nb=3 pad=61 rtl/gdn_emit_chain.vhd:385:9:@5221500ps:(assertion failure): gdn_emit_chain: engine 2 offered a column that was refused while STRICT_PRODUCER is set: it is LOST (lever H deadline)
BDEADLINE_G4 nb=3 vh=12 pass_max=60 fail_min=61
BDEADLINE_TABLE nb=3 vh=6 pad=0 cycles=6302 delta=0 off_slope=na PASS
BDEADLINE_TABLE nb=3 vh=6 pad=1 cycles=6302 delta=0 off_slope=na PASS
BDEADLINE_TABLE nb=3 vh=6 pad=2 cycles=6304 delta=2 off_slope=0 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=16 cycles=6332 delta=30 off_slope=0 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=32 cycles=6364 delta=62 off_slope=0 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=40 cycles=6380 delta=78 off_slope=0 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=42 cycles=6384 delta=82 off_slope=0 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=43 cycles=6386 delta=84 off_slope=0 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=44 cycles=6388 delta=86 off_slope=0 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=45 cycles=6393 delta=91 off_slope=3 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=46 cycles=6398 delta=96 off_slope=6 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=48 cycles=6408 delta=106 off_slope=12 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=64 cycles=6488 delta=186 off_slope=60 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=128 cycles=6808 delta=506 off_slope=252 PASS
BDEADLINE_TABLE nb=3 vh=6 pad=1024 cycles=11288 delta=4986 off_slope=2940 PASS
BDEADLINE_DECISION shared margin=44
```

No `BDEADLINE_WARN` line: both tokens gave the same cycles in every run, and no search saw a
true above a false. Logs per run are `h<vh>_nb<nb>_pad<p>.log` beside `bdeadline.txt`.

Arm G's passing runs also carry cycles, MEASURED (same directory), used below as an
out-of-sample check of the model at G = 4 (three round boundaries instead of one):

```
h12_nb3_pad0   cycles=10448   h12_nb3_pad8   cycles=10462   h12_nb3_pad16  cycles=10478
h12_nb3_pad25  cycles=10496   h12_nb3_pad33  cycles=10512   h12_nb3_pad42  cycles=10530
h12_nb3_pad50  cycles=10600   h12_nb3_pad59  cycles=10699
```

Every failing G = 4 run fails on `engine 2 offered a column that was refused`: at 4195500 ps for
p >= 93 and at 5221500 ps for p 61 to 84 (the switch lies between 84 and 93, not searched). The two
times are 1026 cycles apart, i.e. one round: read as engine 2's head 2 meeting an unpicked head 0,
and its head 3 meeting an unpicked head 1. That reading is an interpretation of the times, not a
probe. No G = 4 run failed on a value line.

### The model the numbers fit (DERIVED from the table, then checked against it)

A served head costs S = 299 cycles (Task 9 review: S_IDLE 1 + S_GATE 17 + S_RMS 151 + S_SER 129
+ 1) plus max(0, p - 1): the first pad cycle hides under the z refill (the chain clears `z_have`
at the end of S_SER and needs one edge to latch the next z, so pickup is no earlier at pad 1).
A round of three heads arrives every 1,026 cycles.

- Tail: the three engines finish their last heads together, so the last round's three
  services run back to back and two pads are on the path: slope 2 per pad.
- Rounds before the last: hidden while 3(298 + p) <= 1026, i.e. p <= 44. Above it each round
  boundary adds 3(298 + p) - 1026 = 3p - 132; at VH 6 there is one boundary, so the off-slope
  excess is 3p - 132 (45: 3, 46: 6, 48: 12, 64: 60, 128: 252).
- Checks against the table (the model's two constants, 298 and the 1-cycle hiding, were READ
  OFF pads 0, 1 and 2, so these are the test, not the fit): pad 1024 predicts
  2 x 1023 + (3 x 1024 - 132) = 4986 over pad 0, MEASURED 4986; pad 128 predicts 506, MEASURED 506.
- Out of sample, G = 4 (VH 12), three boundaries: pad 42 predicts 10448 + 82 = 10530, MEASURED
  10530; pad 50 predicts 10448 + 98 + 3 x 18 = 10600, MEASURED 10600; pad 59 predicts
  10448 + 116 + 3 x 45 = 10699, MEASURED 10699.
- The DERIVED knee 1026/3 - 298 = 44 agrees with the MEASURED 44. The brief's (1026 - 897)/3 = 43
  omits the hidden cycle.
- Refusal at G = 4, DERIVED from the same model: engine 2 (served last) must have its round-r head
  picked up before its round r+2 head starts filling the bank. Measured pass_max 60 is the binding
  one of those conditions at G = 4 (round 1, failure time 5221500 ps); not derived to the cycle here.

## 5. Measured and REJECTED (do not retry)

- **Bisect on refusals at NB_ENG 3 with VH 6: cannot fail, the block does not stall but the
  shape cannot refuse.** G = 2 heads per engine fit gdn_head_emit's two banks at any pad.
  MEASURED pass at 1024 (`BDEADLINE nb=3 pass_max=1024 fail_min=none`, twice: `bdl` and `bdl2`).
- **"Zero-slowdown point" (flat_max) as the margin.** It measures how many pad cycles hide under
  the z refill in the tail (MEASURED flat_max 1, slow_min 2), not the deadline. Cycles rise from
  pad 2 at slope 2 because the tail's back-to-back services carry pads at any p.
- **Tail slope from c(1) - c(0).** It is 0, because pad 1 is hidden; the first version of the
  script took the slope there and would have called the knee 1. Slope is taken from the first
  two slow pads.
- **"The block stalls the recurrence at NB_ENG 3."** No ready path exists from the chain to the
  sweep (section 4). Rejected by reading, and by arm G: a slow chain at NB_ENG 3 refuses.

## 6. Traps hit

- The brief's bisection presumed the shape could refuse; at G = 2 per engine it cannot. A
  detector that cannot fire at the tested shape reads as an unbounded margin.
- BPHASE_BLOCK counts P_WAITY, so it measures the chain's drain as block time. At G = 2 every
  pad above the knee shows up as cycles, never as a refusal; at G >= 3 it shows up as a refusal.
- The DERIVED 43 is one low: it ignores the cycle the z refill hides. This is the fourth time an
  arithmetic model of this deadline has missed it (the chain's header records three).
- Avoided, not hit: running from the live worktree. Other tracks commit there during a 2-hour
  search, and ghdl-mcode refuses a run after any source changes, so `bdl2` ran from a frozen
  archive (`bdl2_src`). The first run (`bdl`) ran from the live tree and finished.
- Wall time is not sim time: a G = 4 run that fails at 4.2 ms of sim still takes about 11 minutes,
  most of it vector load and elaboration, and one (pad 558) took about 20 minutes under 10-way
  contention. A slow `.part` file is not a hang; check `/proc/PID/exe` and its state.

## 7. Open, not yet answered

- **The 27B shape is G = 16** (VH 48 / NB_ENG 3, `sim/bphase27.sh`). Not run here. The knee does
  not depend on G (DERIVED: it is the per-round balance); the refusal margin does: 1024+ at G = 2,
  60 at G = 4 (MEASURED), and above the knee the backlog grows by 3p - 132 per round, so at G = 16
  the refusal margin should fall toward 44 (ESTIMATE: assumes the per-round model holds over 15
  boundaries). The chain-only bench (`sim/tb_gdn_emit_chain_nb3.vhd`,
  Task 8b, many heads per engine, non-stallable producers) measured 44 passing and 45 refused,
  which is that limit, but it is the chain bench, not gdn_block at 27B.
- **Arm G's 60 is not a design margin.** The two banks absorb up to about one round of backlog, so
  any finite G passes somewhat above the knee; designing to 60 would fail at G = 16.
- **z timing.** The bench's z producer runs maximally ahead (Z_DELAY 0). A late z delays pickup
  and spends the same 44 cycles (Task 8b concern 3). Not measured here.
- **bclk.** The margin is a bclk cycle count (R35) and holds at any bclk frequency only if the
  column arrival period stays 1,026 bclk cycles per round, i.e. 16 lanes at DIM 128.
- **RMS_LANES 4, SILU_LANES 8** only. A narrower norm lengthens S and spends the margin.
