# 2026-12-09: sequencer descriptor prefetch (lever 3c): measured, NOT implemented

## The question

Brief, 2026-12-09: lever 3c of docs/2026-12-08_tp3-overhead-attribution.md section 3, "hide the
sequencer's step-issue gap by fetching the next descriptor during the current step". The
attribution leaves ~200-370 cycles per step unmodelled. First measure, in the top-level TP bench,
the gap between one step's done and the next step's issue and how much of it is descriptor fetch;
implement behind an off-by-default generic only if the gap is fetch-dominated.

## The answer

The gap is NOT fetch-dominated, and the lever as written already exists: rtl/seq_desc_fetch.vhd
has a two-bank descriptor shadow whose fetch process loads step k+1 while step k runs (it starts
the cycle after S_ISSUE's `pf_take`). MEASURED in tb_llama_top_tp: the done-to-next-start gap is 5
cycles per step (S_WAIT -> S_COMPLETE -> S_WAITPF -> S_CHECK -> S_ISSUE, one cycle each), 505
cycles per 102-step token, and descriptor fetch is exposed only at the token's FIRST step (25
cycles at descriptor latency 1, 33 at latency 2), 0 cycles on every later step. Nothing was
implemented: the most a further prefetch could save is the step-0 fetch, 25 cycles per token
(DERIVED: 25 / 67,346 = 0.04%), and the brief's rule says report and do not implement.

The per-step cost the attribution cannot model sits INSIDE the units (S_WAIT, 99.4% of the
token), not in D's issue path: at the bench shape an A job averages 384 cycles and a VEC job 192
(MEASURED, below), and at hidden 64 most of that is per-job fixed cost.

## The procedure

1. Code read: rtl/seq_desc_fetch.vhd FETCH process (header "FETCH. Runs CONCURRENTLY with the job
   FSM") and the job FSM. The fetch FSM refills the other bank whenever `fetch_en = 1 and pf_ready
   = 0`; `pf_ready` drops at `pf_take` (S_ISSUE), so the next descriptor is fetched during the
   current job. `go` ("a level or a pulse") was not touched.
2. Instrument a SCRATCH copy of rtl/seq_desc_fetch.vhd (not committed:
   /mnt/storage/fk33_builds/scratch/linkdiag/gap/seq_desc_fetch.vhd) with a monitor process that
   counts, per token: cycles in each job state, S_WAITPF cycles with `pf_ready` low (the fetch
   exposed to the walker), S_ISSUE cycles waiting on `ready` or on a stale `done`, the gap from the
   S_WAIT cycle that sees `done_seen` to the next `start_acc`, each descriptor fetch's duration,
   and per unit the starts and S_WAIT cycles.
3. Run tb_llama_top_tp (the gate row's generics: 4 blocks, ATTN_INT 2, TP_EMU, 2 runs x 2 tokens,
   descriptor latency 1 then 2) with the copy substituted in the row's own file list
   (/mnt/storage/fk33_builds/scratch/linkdiag/gap/run_gap.sh, `ghdl -r ... --max-stack-alloc=0`
   in the kept regress run directory). The bench's verdict with the monitor: RESULT PASS, R_X
   hash 90522, as the unmodified gate row.

## The evidence

GHDL 1.0.0 mcode, MEASURED (the monitor's lines, verbatim, abridged to the first and fourth token):

```
GAPMON tok 1 cycles 67346 starts 102 gap_sum 505 gap_max 5 | WAITPF 128 (pf_ready low 25) CHECK 103
  ISSUE 102 (ready low 0, done high 0) COMPLETE 102 WAIT 66911 | fetches 103 fetch_sum 2472 fetch_max 24
GAPMON tok 1 unit 0 starts 69 wait 26517     (A)
GAPMON tok 1 unit 1 starts 4 wait 10164      (B)
GAPMON tok 1 unit 2 starts 4 wait 25420      (C)
GAPMON tok 1 unit 4 starts 25 wait 4810      (V)
GAPMON tok 2 cycles 67897 ... gap_sum 505 | WAITPF 128 (pf_ready low 25) ... WAIT 67462
GAPMON tok 3 cycles 67354 ... gap_sum 505 | WAITPF 136 (pf_ready low 33) ... fetch_max 32   (latency 2)
GAPMON tok 4 cycles 67905 ... gap_sum 505 | WAITPF 136 (pf_ready low 33) ... WAIT 67462
```

Breakdown of one token (DERIVED from tok 1): 67,346 cycles = S_WAIT 66,911 (99.35%) + D's own
states 435: S_WAITPF 128 (103 x 1 plus the 25-cycle step-0 fetch), S_CHECK 103, S_ISSUE 102 (no
cycle waiting on `ready` or on a stale `done`), S_COMPLETE 102. Per step: 4.3 cycles of D, of
which fetch 0 except step 0. A fetch takes 24 cycles at latency 1 (8 beats x 3), 32 at latency 2;
every job but the first is longer than that, so every later fetch finishes before its step needs
it. The card's descriptor memory is latency 1 (rtl/fk33_seam.vhd `dram`, "one clocked state").

Per-unit time inside S_WAIT (DERIVED, bench shape hidden 64): A 26,517 / 69 = 384 cycles per job,
B 2,541, C 6,355-6,493, V 4,810 / 25 = 192. The unmodelled 200-370 cycles per step of the
attribution are of this order and live in the units' per-job fixed costs, not in D.

## Measured and REJECTED (do not retry)

- **"The step-issue gap is descriptor fetch."** 0 fetch cycles exposed on 101 of 102 steps; the
  gap is 5 cycles of FSM states. A prefetch generic would have nothing to hide beyond step 0.
- **"Descriptor latency matters."** Latency 1 vs 2 changes step 0 by 8 cycles per token and
  nothing else (25 -> 33 pf_ready-low cycles; the other token-length differences are C's KV, the
  bench also moves its KV latency with the run).

## Not determined

- Where inside each unit the per-job fixed cost goes (A ~384, V ~192 cycles per job at the bench
  shape); that is the lever 3a/3b direction (fewer jobs, x-keep), not 3c. Per-unit start-to-first-
  beat counters would settle it.
- Collapsing D's 4 FSM states per step (e.g. S_COMPLETE straight to S_CHECK when `pf_ready` is
  high) would save at most ~2-3 cycles x ~1,100 steps per token per die (DERIVED, ESTIMATE of the
  step count from the attribution) = ~3k cycles, under 0.1% of a token. Not worth a build.
