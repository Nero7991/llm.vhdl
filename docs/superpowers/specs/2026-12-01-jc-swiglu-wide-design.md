# SwiGLU on the group ports on the JC card (lever 1 after B), 2026-12-01

Status: autonomous ruling (CLAUDE.md AUTONOMY, 2026-11-29), after a Fable consult and a measured spike.

## 0. Why

VEC_SWG is 87,077 cycles per call, 33 calls per token on die A and 31 on die B: 27% of the token
(MEASURED, `/mnt/storage/fk33_builds/breakdown_blanes_2026-12-01/runs/analysis.txt`). It is the
narrow region mover plus a one-lane unit, 5N+33 at N = 17,408 (DERIVED, matches to 4 cycles).
The wide group-port SwiGLU exists in RTL (`SWG_WIDE`, `SWG_LANES`), but the JC card binds only
`SWG_REAL`.

## 1. Measured in the spike (`hw/fk33/results/swgw_spike_2026-12-01/notes.txt`)

- Unit at N = 17,408: LANES 8 wide 4,373 cycles, LANES 4 8,725, LANES 1 34,836, all bit-exact.
- `tb_llama_top_swgw_wdrain` (SWG_WIDE + A_DRAIN_WIDE together, b53cfa3b): landmarks equal the
  narrow row's. The two clients' savings add exactly (4,248 and 6,534), so they do not interfere.
- Area, LANES 8 wide: swiglu_mem 72 DSP, 9,859 LUT, 2,530 FF, 48 RAMB36 + 16 RAMB18 (+63 DSP,
  +8.2k LUT against LANES 1). SLR1 on jccard_blanes2: 73.7% CLB.
- Step 87,077 -> 8,740 (DERIVED). Pair 6.03 -> 7.95 tok/s (DERIVED, on the measured counts).

## 2. Design

1. `JC_SWG_LEVERS=1` (JC card only, requires `JC_B_LEVERS=1`): `gen_fk33_card.py` binds
   `SWG_WIDE=true`, `SWG_LANES=8` on the JC levers card. Stamped and recorded in PROVENANCE. The plain
   FK33 path refuses `FK33_SWG_LEVERS=1`. With the switch off, every generated file is byte-identical
   (hash-pinned test, as Task 20d did).
2. The card build checks `Parameter SWG_WIDE bound to: 1` and `SWG_LANES bound to: 8` (every
   occurrence), like `JCCARD_LEVERS_OK`.
3. `sim/mutate_swg_wide.sh`: its three stale anchors are fixed, and M15 (SwiGLU write-back on A's idle
   face) is added with its control. The table must report MUTANTS_OK.
4. The 27B unit row (`tb_swiglu_mem` at N = 17,408, LANES 8, wide): a gate row with its own timeout
   entry in `sim/regress.sh` (about 1,300 s), checked while no gate is running.
5. The next card build carries this lever and Task 26's vbuf fix (blanes) together. It has one
   attribution caveat: the silicon breakdown separates VEC_SWG from B_JOB, so each lever's cycles
   stay attributable.

## 3. Verification

GHDL rows bit-exact (landmarks pinned), the mutant table, levers-off byte identity, the card build
gate (JCCARD_DONE, all clocks >= 0, B CDC 0), then silicon: K1 8678 with the x-outs byte-identical,
ctxtest pair and single, the breakdown sweep (VEC_SWG expected about 8.7k). Pair tok/s within 1% of
7.95 (DERIVED band), with B_JOB and A unchanged.

## 4. Risks

- clk_core +0.028 on the card: SwiGLU's 128-bit paths in a congested SLR1. Only a routed build
  answers it; the fallback is SWG_LANES 4 (7.68 tok/s, DERIVED).
- 2,176-deep banks take 2 RAMB36 each (24 banks): BRAM has room (SLR1 BRAM not the constraint).
