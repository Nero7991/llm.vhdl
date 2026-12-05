# 2026-12-05: TP phase 3 pair bench computes a different function from phase 1's reference

## The question (verbatim from the brief, 2026-12-05)

"Root-cause a simulation mismatch ... The pair consistently computes a different function from
the phase 1 reference."  Tree: worktree llama.vhdl-tp1, branch tp1, head 46430186.  Bench:
`sim/tb_llama_top_pair3.vhd` (two `llama_top` with TP_LINK through two `tp_card_link` and the
faulted channel model), GHDL 1.0.0 mcode.  Symptom (MEASURED, main session,
`REGRESS_SCRATCH=.../t6_pair_main bash sim/run_tp1_rows.sh --pair`):

- both dies: fatal 0, peer_abort 0, proto_err 0, ord_err 0, wrap_err 0, diverge 0;
- RES3 C check PASS on both dies (16 three-operand adds each, 0 wrong);
- RX_REF: token 0 id 44 vs reference 123, 65 of 65 values differ; token 1 id 29 vs 88, 65 of 65.

## The answer

The D tables are generated with `--stamp sched`, which stamps every A job's `w_exp` and
`out_shift` from its STEP INDEX (`stamp_sched`: `(i % 5) - 2`, `i % 5`), and A's output scale
follows them.  The die programs' step indices are not phase 1's, so the same
(tensor, half, row) job carried different `w_exp` / `out_shift` on the pair than in phase 1's
table: 28 of die 0's 35 A jobs and all 35 of die 1's.  Task 6 re-keyed the WEIGHTS by
(tensor, half, row) (`WKEY_FILE`) but not these two descriptor fields.  The link, the exchange,
the residual add and the merge were all correct.

Fix (tools/gen_layer_program.py `tp_die_stamp`): under `--tp-die` with a step-index stamp, an A
job takes `w_exp` / `out_shift` from the single-die emulation step that runs the same tensor's
rows (the one whose row window holds the job's first row), the same keying as gen_tp_wkey.py.
Die tables regenerated; phase 1's table and reference are unchanged.  After: the pair PASSES
(ids 123 / 88, R_X equal element for element on both dies, R_X(0) -18802, hash 90522).

## The procedure

1. **Exchange symmetry** (no new run; the main run's per-die RES3 captures,
   `t6_pair_main/cap_d{0,1}.txt`).  Isolates the link and the add's operand placement: for every
   one of the 16 adds, die 0's y0 (own partial) == die 1's y1 (received) and vice versa, x and
   the output equal across dies.  The link carries what was produced, into the right slot.
2. **Phase 1 reference captures on the same tree.**  `REGRESS_SCRATCH=.../t6dbg/ref_tp bash
   sim/run_tp1_rows.sh --tp-only` (gate PASS 1 on this tree, then the TP_CAPTURE re-run): the
   operands of every add of phase 1's row.  Controls for "the reference was built under a
   different key than the pair": the reference row reproduces the committed rxref on this tree.
3. **Add-by-add comparison, pair die 0 vs phase 1.**  The earliest differing value: add 0
   (token 0, block 0 mixer): x equal (the embedding), y0 equal (half 0's ssm_out partial), **y1
   differs in 64 of 64** (half 1's partial; exponent 7 on the pair, 3 in phase 1).  So half 0 of
   block 0 is identical, and the first divergence is inside die 1's half-1 block-0 computation,
   before any exchange.  Rules out the input token, the embedding, RX slot/order and the add.
4. **Every completion's destination region** (debug-only dump added to `tpchk` in a `git
   archive` snapshot, `t6dbg/snap/sim/tb_llama_top.vhd`: at each completion of run 0, step,
   opcode, dst, exponent and the region's contents through the zero-time host read).  Run on
   phase 1's row and on the pair; die steps mapped to phase 1 steps by (tensor, half) and
   position (`t6dbg/py/stepmap.py`, `cmp.py`).  Die 0 steps 0-8 equal phase 1 steps 0-8 exactly
   (values and exponents).  Die 1 step 1 (blk.0.attn_qkv.h1, rows 0-63) vs phase 1 step 9:
   **mantissas equal in 54 of 64 (the other 10 off by one LSB), exponent 5 vs 8**.  Steps 2-6
   the same pattern (exponent +2, +2, +2, -3, -3; mantissas 0-19 elements off).  A uniform
   power-of-two per job with equal weights and equal input is a descriptor scale field.
5. **The tables' word 2** (`w_exp | out_shift << 32`), committed hex: phase 1 step 9 (2, 4);
   die 1 step 1 (-1, 1).  The exponent differences of step 4 track the out_shift differences
   exactly (step i of die 1 vs phase 1 step j: delta out_shift = (i % 5) - (j % 5) = +2, +2, +2,
   -3, -3 for steps 2-6 against 10-14).  Root cause: `stamp_sched` by step index.
6. **Fix and attribution.**  New test `tools/test_tp_program.py::
   test_tp3_die_tables_stamp_like_phase1` (reads the COMMITTED tables): FAILS on the old tables
   (28 / 35 and 35 / 35 A jobs stamped differently), PASSES after regeneration.  The pair row
   failed on the old tables (main session's run) and passes on the new ones (below).

## Evidence

Step 3, pair die 0 vs phase 1, header `case three n ex ey0 ey1 eout`:

```
0 ref [0, 1, 64, 3, 7, 3, 3] d0 [0, 1, 64, 3, 7, 7, 6] dx 0 dy0 0 dy1 64 do 64
1 ref [1, 1, 64, 3, -6, -3, -6] d0 [1, 1, 64, 6, -5, -6, -5] dx 64 dy0 64 dy1 64 do 64
```

Step 4, die 1 vs phase 1 (exponent die vs phase 1, elements differing of the region):

```
d1 step  0 <-> p1   0 op 4 dst   1  exp  12 vs  12  differ 0
d1 step  1 <-> p1   9 op 0 dst   2  exp   5 vs   8  differ 10  blk.0.attn_qkv.h1.weight
d1 step  2 <-> p1  10 op 0 dst   2  exp   6 vs   4  differ 2   blk.0.attn_qkv.h1.weight
d1 step  3 <-> p1  11 op 0 dst   2  exp   7 vs   5  differ 5   blk.0.attn_qkv.h1.weight
d1 step  4 <-> p1  12 op 0 dst   3  exp   9 vs   7  differ 19  blk.0.attn_gate.h1.weight
d1 step  5 <-> p1  13 op 0 dst   4  exp   6 vs   9  differ 1   blk.0.ssm_beta.h1.weight
d1 step  6 <-> p1  14 op 0 dst   5  exp   6 vs   9  differ 0   blk.0.ssm_alpha.h1.weight
d1 step  7 <-> p1  15 op 1 dst   9  exp  10 vs   8  differ 78
d1 step  8 <-> p1  16 op 0 dst  13  exp   7 vs   3  differ 64  blk.0.ssm_out.h1.weight
```

The ten differing elements of step 1 are all one LSB: `(4, -979, -980), (27, -899, -900),
(28, 6798, 6797), ...`.

Step 5, (w_exp, out_shift) from the committed tables:

```
p1 step 9..16 (9, 2, 4) (10, -2, 0) (11, -1, 1) (12, 0, 2) (13, 1, 3) (14, 2, 4) (15 B) (16, -1, 1)
d1 step 1..8  (1, -1, 1) (2, 0, 2) (3, 1, 3) (4, 2, 4) (5, -2, 0) (6, -1, 1) (7 B) (8, 1, 3)
```

After the fix (MEASURED, `t6dbg/pair_fix.log`):

```
PAIR3_ROW  OVERALL     PASS 1   FAIL 0
  tb_llama_top: RX_REF token 0 id 123 and R_X equal the reference element for element   (x2)
  tb_llama_top: RX_REF token 1 id 88 and R_X equal the reference element for element    (x2)
  TP_LINK die 0/1: fatal '0' peer_abort '0' proto_err '0' ord_err '0' wrap_err '0' diverge '0', RX_REF differences 0
  tb_llama_top RESULT: PASS -- 61 descriptors ... R_X(0) = -18802 hash(R_X) = 90522   (both dies)
  tb_llama_top_pair3: frames 5949, bursts applied 13, frames dropped 598, ACKs dropped 584, core 0 downs 1
RES3_CHECK_PASS die 0 (16 adds), die 1 (16 adds), 0 wrong
TP1_CONTROL flipped capture FAILS the check (as it must)
TP1_PAIR_PASS
```

## Measured and REJECTED (do not retry)

- **The link / RX slot / order of the partials.**  Every add's received partial equals the
  peer's produced partial, both dies, 16 / 16 (step 1).
- **Input token or embedding.**  Add 0's x equals phase 1's on both dies (dx 0).
- **The reference built under a different key.**  Phase 1's row on this tree reproduces the
  committed rxref (gate PASS 1, R_X(0) -18802, hash 90522), and phase 1's WKEY lines for the
  half-1 tensors equal die 1's (key 52483 etc.).
- **The residual / VEC_RES3 add.**  Locally consistent (C check 0 wrong) and identical inputs
  give identical outputs up to add 0's y1.
- **B / C per-ordinal constants** (the die programs' B/C ordinals are 0..1, phase 1's 0..3).
  Read in rtl/llama_top.vhd: without B_CONST_HBM the conv weights, scalars and norm gains are
  layer-independent, and C's QK-norm gains are the ramp constants without C_QKN_IMAGE.  The
  divergence is already in A's output before the first B job, so ordinals are not involved.

## Measurement traps hit

- The debug dump records the A job's completion exponent beside the region; without the
  exponent the A outputs look equal (mantissas 54 / 64 identical) and the divergence would have
  been placed at the B job (step 7, 78 elements).  Compare exponents, not just mantissas.
- The phase 1 dump's first record is step 0 twice (a completion seen before the run's first
  token); key the comparison by (token, step), last record wins.
- Waiting on `run_tp1_rows.sh` with a foreground `until` loop gets moved to the background
  after ~3 min; do not start a second waiter or a second GHDL while one runs.

## Open, not answered here

- `const_exp` is still stamped from the die's own step index; nothing in `llama_top` reads it
  (MEASURED by grep: only the port wiring), so it cannot move a value today.  If a unit starts
  consuming it, `tp_die_stamp` must cover it too.
- The part 3 mutation table (`sim/mutate_tp1.sh --part3`) has not been run on the fixed tables
  (left to the main session).  The tie variant uses the same die tables and phase 1's tie
  reference, so it inherits the fix; not run here.
- Any other step-index-derived quantity a future bench adds (the sim A adapter's weight address
  is one, already re-keyed by WKEY) has the same failure shape: a die program and the
  emulation are different step sequences.
