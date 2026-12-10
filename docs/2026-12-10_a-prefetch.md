# 2026-12-10: lever 2, A prepares job n+1 while job n runs (A front-end prefetch)

## The question

Brief, 2026-12-10 (in substance): implement lever 2 of docs/2026-12-09_job-fixed-cost.md for the
Jungle Cat card: hide A's per-job setup by preparing job n+1 while job n runs. Simulation only.
docs/2026-12-10_card-apath-bench.md measured the per-job constant at 122 cycles in the card A path
bench (sim:capath), of which about 102 (pointer LO/HI writes, GO to descriptor read, descriptor
latency and beats, check / shape search / codebook load) could overlap the previous job. Make it a
card-build lever (default off = today's RTL), consider the cheap variant (no pointer writes,
~16k cycles/die/token) and the full prefetch (~68k), pick what is correct and buildable, watch the
125 MHz clk_core / 400 MHz aclk_a domains and the clock-converter crossing. Verify with sim:capath
on and off (y equal to ref on every element), report the new constant and token cycles, mutants
(prefetch before x is ready, stale descriptor reuse, wrong job index) and an attribution control;
run the gate rows of touched files.

Tree: branch a-prefetch from card-apath 16c5c078 (commits ca30323b, d6c87c8a, 4a885477,
9ace0fbb, cd98c836, 47743afb and the commit adding this record). GHDL 1.0.0 mcode. No hardware touched. One Vivado
run, synthesis only (area).

## The answer

**Lever `JC_APREF_LEVERS=1`** (needs `JC_A_LEVERS=1` and `JC_AH_LEVERS=1`). It sets two halves of
one lever, both default off:

- the engine cell's `DESC_PREFETCH` (rtl/matvec_int4_desc_axi.vhd, through
  hw/fk33/rtl/fk33_engine.vhd, BD `CONFIG.DESC_PREFETCH`): (1) a GO with no DESC_PTR write since
  the previous GO runs DESC_PTR + 512; (2) while a job runs, the descriptor at DESC_PTR + 512 is
  fetched into a shadow through the same read port and its shape search is run (SHAPE_FAST); a GO
  that runs that address copies the shadow in one edge and skips the fetch and the search; S_CHECK
  and S_SHAPE_C still judge the copied words, so every refusal is unchanged; (3) a cb_load whose 16
  bytes equal the bytes last loaded skips the 16 codebook writes;
- the card top's `A_PREFETCH` (rtl/a_desc_adapter.vhd `PTR_SKIP`): a job whose descriptor address
  is the last one's + 512 is started by the GO write alone (the address is compared whole; the
  token start clears the memory, so each token's first job writes the pointer).

**The full prefetch, not only the cheap variant.** The cheap variant (pointer writes only) is half
(1) plus the adapter: it saves the 26-cycle pointer writes. The full version adds the shadow, the
pre-searched shape and the codebook reuse. Both were buildable on the same structure; the full one
costs one 2,496-bit register array and is checked by the same S_CHECK, so it was taken.

**No program image change.** The descriptors, the arena layout and the token program are the same
bytes. The only host-visible change under the lever is DESC_PTR semantics (a GO without a pointer
write advances by 512; DESC_PTR reads the running job's pointer). No host tool on this card writes
the engine's GO (hw/jc/host/jc_seam.py only reads 0x12000+).

**MEASURED (GHDL, sim:capath, the TP3 die-0 token, H 40 aclk_a, L 4):**

| run (same tree, x direct on) | y checked | token end | per-job const (silicon definition) |
|---|---:|---:|---|
| lever off | 3,920 of 3,920, PASS | 80.852 us | mean 122.0, min 121, max 122 (34 jobs) |
| **lever on** | **3,920 of 3,920, PASS** | **54.756 us** | **26 on 33 jobs, 121 on the token's first** |

Lever off reproduces the card-apath record's token to the femtosecond (80.852 us; the default-off
RTL is cycle-identical in this bench). Lever on: -3,262 clk_core cycles over the token
(80.852 - 54.756 us at 8 ns), = 34 hit jobs x 96 (122 - 26) minus 2. Per-job constant
**122 -> 26, saving 96 per job** at the bench's latencies.

**Latency sensitivity (MEASURED, first 17 steps, same tree, lever on vs off):**

| point | off const | on const (hit jobs) | saved per job |
|---|---:|---:|---:|
| H 40, L 4 | 122 | 26 | 96 |
| H 80, L 4 | 134 | 26 | 108 |
| H 40, L 8 | 142 | 30 | 112 |

With the lever the constant no longer depends on HBM latency (the descriptor fetch is hidden) and
grows by 1 per engctl cycle (only the GO's request leg is left on the path), against 5 per cycle
without it. **saved = 96 + (ceil(H/3.2) - 13) + 4 (L - 4)** (fits the three points exactly; three
points, two slopes and an intercept: fitted, not tested).

**DERIVED, at card shape (TP3 die 0, 599 A jobs per die per token, 598 hits: the token's first
job writes the pointer and fetches):** silicon's 135.7 is H 85 at L 4 or L 6.7 at H 40
(card-apath record); the lever leaves 26 or 28.7, saving 109.7 or 107. **598 x 107 to 110 = 64.0k
to 65.6k cycles per die per token**, 125e6 / (8.12M - 65k) - 15.39 = **+0.12 to +0.13 tok/s** at
clev1's 8.12M cycles. (The job-cost record's ESTIMATE was 72k; the card-apath record's 68k assumed
~20 left, the bench leaves 26.) ASSUMES every card descriptor carries the same IQ4_NL codebook
(gen_mv4i_desc stamps the file's codebook; every card tensor is IQ4_NL): a job whose codebook
differs from the last pays 16 cycles back (MEASURED, two-codebook run: 42 instead of 26).

**Nothing found that blocks putting it in the next card build**, with the conditions in "Before a
card build" below: the lever has never been placed and routed. The first synthesis showed the
combinational hit decision at 17 post-synthesis levels into the 2,496 `dw` enables; it was
registered (cd98c836) and is now 8 levels (5 without the lever), with the same cycles.

**Area (MEASURED, Vivado 2023.2 synthesis only, fk33_engine OOC at the card's generics with
SHAPE_FAST):** LUT 110,836 -> 112,196 (+1,360, +1.2%), FF 112,763 -> 115,290 (+2,527, +2.2%),
RAMB36 193, DSP 1,593 unchanged. The shadow is 2,221 FFs (dws, the trimmed 2,496), pf_tag 40,
cb_last 128, d_base_q 36.

## What is left of the constant (MEASURED, a hit job, aj 1: R 64, C 64, keep)

| segment | cycles | note |
|---|---:|---|
| issue -> x_done (keep: formula 2) | 3 | const +1 |
| x_done -> the GO's AW taken (ga_desc S_GO, adapter S_IDLE -> S_GO, engctl) | 4 | |
| AW -> engine takes GO (engctl L 4 + slave) | 5 | +1 per L |
| GO -> core_start: go_p, S_IDLE (dw <= dws), S_CHECK, S_SHAPE (1), S_SHAPE_C, S_CB (skip), S_START, core_start | 8 | was 9 + 19 + 9 + 40 |
| job_done -> drain, drain excess, S_DONE, D | 2 - 1 + 2 + 5 | as before |
| **const** | **26** | was 122 |

S_SHAPE_C, S_CB and S_START could be folded for a hit (about 3 more cycles, ~1.8k per die per
token); not done (open item 4).

## The procedure

1. Read the card-apath record, the desc-prefetch and job-fixed-cost records, the ga_desc arm
   (tools/cardtop/ga_desc.vhd.in), a_desc_adapter, a_job_counter, and matvec_int4_desc_axi's FSM.
   What the design had to respect, each found by reading:
   - **`dw` is live for the whole job.** The core's n_rows/n_cols/w_exp/bases come combinationally
     from `dw`; mv4i_tcore says the bases are read by aclk_a after the start crosses, and mv_back
     forms y_exp combinationally from w_exp and x_exp at the job's END. So the next descriptor
     cannot land in `dw` during a job: a shadow (`dws`) it is. (DWCLOBBER below confirms.)
   - **The codebook lives in the array** (per-lane LUTRAM under A_TILED), in use during the job:
     no shadow codebook is affordable, so the load is skipped only when the bytes are equal.
   - **The shape searches hold their result** (shape_search `q` holds after `busy` falls), so the
     shadow's search result can be taken by S_SHAPE in one cycle with no second multiplier.
   - **x_exp** is latched by ga_desc at S_GO, on the edge `ad_start` rises; with the lever the
     unit starts ~17 cycles later (4 + 5 + 8), not ~100. Still after; comment updated in
     ga_desc.vhd.in.
   - **A_CLK_SPLIT**: the descriptor master runs on s_axi_aclk (D_DUAL false) behind the BD's
     axi_clock_converter; every new register is on s_axi_aclk; aclk_a logic is untouched; the
     shadow fetch is one more 10-beat read on the same m27 port, during the job.
2. Implement (commit ca30323b): the engine generic, the adapter generic, the card-top generic,
   regenerated rtl/fk33_llama_top.vhd (tools/gen_cardtop.py) and hw/fk33/rtl/fk33_engine.vhd
   (hw/fk33/gen_fk33_engine.py). Both `--check` OK.
3. Bench (same commit): sim/capath gains APREF (both halves), CHKIDX (the engine's
   CHECK_JOB_INDEX), TOKENS (the program N times with a token start between), a two-codebook
   vector set (capath_cbv_vec.txt: every A job j with j mod 3 = 1 packs IQ4_NL negated,
   ref/card_apath_ref.c `pack ... CB 1`, the oracle reads the codebook from the file), and the GO
   event taken by register address (0x08) rather than "the third write".
4. First full-token and long runs from a git-archive snapshot of ca30323b (comment-only difference to
   the final tree in ga_desc.vhd.in), six in parallel; sensitivity and mutants from a snapshot of
   d6c87c8a.
5. Card-build plumbing (4a885477), modelled on JC_XDIRECT_LEVERS (top generic) and JC_AH_LEVERS
   (BD CONFIG on the engine cell); gate (9ace0fbb).
6. Area row (hw/jc/card/ooc_apref.tcl, synthesis only, 10.4 GB peak, under a 12 GB MemoryHigh
   scope, one Vivado): found the 17-level hit path; registered it (cd98c836); re-ran from a
   snapshot of cd98c836: on, cbv, tok2, h80on, l8on, every mutant, and the area row's lever arm.
   Identical cycles and results; two mutants changed verdict (below) and were replaced
   (47743afb).

## The evidence (MEASURED, GHDL; scratch /mnt/storage/fk33_builds/scratch/apref/)

The final tree (cd98c836) re-ran on, cbv, tok2, h80on and l8on (scratch `r/`): every line below
is reproduced to the femtosecond and every const column unchanged; the off runs use RTL that the
change does not reach (DESC_PREFETCH false).

```
full/on      CAPATH_RESULT PASS jobs 35 y_checked 3920 skips 31 err_xkeep_ref '0' fails 0 apref true  chkidx false tokens 1 end 54756000000 fs   (686 s)
full/off     CAPATH_RESULT PASS jobs 35 y_checked 3920 skips 31 err_xkeep_ref '0' fails 0 apref false chkidx false tokens 1 end 80852000000 fs   (874 s)
full/cbv     CAPATH_RESULT PASS jobs 35 y_checked 3920 skips 31 err_xkeep_ref '0' fails 0 apref true  ... end 57692000000 fs  (two codebooks)
full/cbvoff  CAPATH_RESULT PASS jobs 35 y_checked 3920 skips 31 err_xkeep_ref '0' fails 0 apref false ... end 80852000000 fs  (two codebooks, lever off: the oracle agrees without the lever)
full/tok2    CAPATH_RESULT PASS jobs 34 y_checked 3856 skips 30 err_xkeep_ref '0' fails 0 apref true chkidx true tokens 2 (STEPS 30) end 54780000000 fs
full/koff    CAPATH_RESULT PASS jobs 17 y_checked 1928 skips 9 ... apref true (x direct off, keep-only program, STEPS 30)
sens/h80on, h80off, l8on, l8off: CAPATH_RESULT PASS jobs 10 y_checked 776 (STEPS 17)
```

capath_summary.py on full/on (first rows):

```
aj   step  rows  cols keep    dur    cyc  copyF drainF   const
0    1       64    64    1    239    106      2     10   121.0
1    2       64    64    1    144    106      2     10    26.0
2    3      128    64    1    177    131      2     18    26.0
const (silicon definition): mean 28.8 median 26.0 min 26.0 max 121.0 over 34 jobs
```

Two-codebook run, same rows: aj 1 42 (codebook changed), aj 3 26 (same as aj 2), aj 4 42: a
codebook change costs exactly the 16 writes back. tok2 with CHECK_JOB_INDEX on: every descriptor
the shadow delivered carried the index a_job_counter expected (no ED_JOB_INDEX in 34 jobs over the
token boundary).

## Gate rows (MEASURED, final tree 47743afb from a git-archive snapshot)

`REGRESS_SCRATCH=<dir> bash sim/regress.sh --only <substr> --keep --jobs 3`, scratch `gate_f/`:

| --only | OVERALL |
|---|---|
| matvec_fk33_desc (the engine's unit benches, all DESC_PREFETCH off) | PASS 6 FAIL 0 |
| a_desc_adapter | PASS 1 FAIL 0 |
| cardtop (gen_cardtop --check --bench and the tb_fk33_cardtop rows) | PASS 8 FAIL 0 |
| a_job_counter, eng_cdc, shape_search, mv4i_desc_image, u_seam, fk33card, engxg, descrule | PASS 1 each |
| llama_top_smp | PASS 2 FAIL 0 |
| capath (`--jobs 1`, the new four configurations) | PASS 1 FAIL 0, 1,301 s: on (whole token, lever 2) 433 s, apoff 316 s, off 335 s, cbv2 216 s |

pytest (on 4a885477; the Python and Tcl have not changed since): hw/fk33/test_gen_fk33_card.py,
hw/jc/card/test_gen_jc_card.py, test_jccard_levers.py, test_run_card.py all pass, including the
pinned levers-off SHAs (a levers-off card is byte-identical) and the new apref tests.

## Mutants (MEASURED, sim/capath/mutate_capath.py sim/capath/mutants_apref.json)

Rows at STEPS 17 (10 A jobs) unless stated, all on the final tree (cd98c836 / 47743afb). Scratch
`r/m1..m5/mut_*/<tag>`.

| tag | mutation (rtl/matvec_int4_desc_axi.vhd unless stated) | expect | got | how |
|---|---|---|---|---|
| STALE | stale descriptor reuse: a shadow hit does not copy `dws` into `dw` | KILLED | KILLED | y: `job 1 step 2 row 0 got 98 want -4369` (job 0's answer) |
| STALE_OFF | STALE with the lever off | PASS | PASS | attribution control: the hit path is unreachable |
| NOADV | wrong job index: DESC_PTR is not advanced on a bare GO (the shadow is fetched for the same address again) | KILLED | KILLED | y: `job 2 step 3 row 0 got -4369 want 2711` (job 1 rerun) |
| NOADV_IDX | NOADV with CHECK_JOB_INDEX on | KILLED | KILLED | `a_job_err '1'` (ED_JOB_INDEX) before the array starts |
| WRONGFETCH | wrong job index: the shadow is fetched from the running job's address, tagged as the next | KILLED | KILLED | y: `job 1 ... got 98 want -4369` |
| NOADV_EFF | a bare GO's own address (`eff`) is DESC_PTR, not + 512 | (KILLED) | **PASS** | **survivor**: since cd98c836 a hit is decided by hit_q and copies the shadow; `eff` is read only on a bare-GO miss, which the bench never produces (open item 6). Was KILLED on ca30323b |
| DWCLOBBER | the shadow fetch writes `dw` (the running job's descriptor) | KILLED | KILLED | `a_job_err '1'` and y |
| SHPF | the shadow's shape search takes n_rows as n_cols | KILLED | KILLED | `a_job_err '1'` (S_SHAPE_C refuses w_beats) at the first R /= C hit |
| CBALL | codebook reuse without the byte compare (two-codebook vectors) | KILLED | KILLED | y: `job 1 step 2 row 0 got -4369 want 4369` (negated codebook) |
| CBALL_STD | CBALL on the one-codebook vectors | PASS | PASS | attribution control: CBALL's kill is the two-codebook vectors' |
| INV | a shadow survives a pointer write: the hit ignores dp_new, hit_q ignores the tag and the kill, and the write does not drop the shadow (TOKENS 2, STEPS 12) | KILLED | KILLED | y: token 2's job 0 runs the shadow of token 1's last job + 1 |
| INV_COND | INV's first part only (the hit ignores dp_new) | PASS | PASS | **survivor by design**: the address match and the write's drop still protect |
| XEARLY | rtl/fk33_llama_top.vhd ga_desc: leave S_XRD without x_done (start A before x is copied), keep-only program | (KILLED) | **PASS** | **survivor**, see below |
| XEARLY_FAST | XEARLY at HBM 1, engctl 1, D_EXTRA 0 | (KILLED) | **PASS** | **survivor** |
| XEARLY_FAST_CTL | unmutated RTL at those latencies | PASS | PASS | control |

(On ca30323b, before the predicate was registered, the same rows gave the same verdicts except
NOADV, which was then the `eff` mutation and was KILLED by y.)

**The x-ordering mutant survives in this bench, and why (MEASURED, XEARLY_FAST aj 6, C 128):**
the copy reads the region at cycles 2..17 and raises x_done at 21; the first weight beat (A's first
x read) is at 19.4 and the last at 25.0. a_io writes x in ascending element order and the array
reads it in ascending block order behind the writer, so at the bench's widths (C 64/128) the
reader never overtakes. At the card's C (5,120: a copy of 644 core cycles, a tile's x sweep of
~50) it would. So the rule "start only after x_done" is NOT tested by any value oracle here; it
remains the structural argument of ga_desc's S_XRD, which this lever does not touch (the shadow
is a descriptor, never x; GO is still issued from S_GO only). Recorded under its own name.

## Area and timing risk

Area (MEASURED, synthesis only, hw/jc/card/ooc_apref.tcl, fk33_engine OOC at the card's generics
with SHAPE_FAST; off arm on ca30323b's engine, whose DESC_PREFETCH-false logic the final tree does
not change; on arm on cd98c836): LUT +1,360 (+1.2%), FF +2,527 (+2.2%) of the engine cell; no BRAM,
URAM or DSP. Die-level share not computed (open item 2).

Timing (ESTIMATE, nothing placed or routed):
- All new logic is on s_axi_aclk = clk_core (125 MHz, 8 ns). Nothing on aclk_a changes; no new
  clock crossing; the descriptor master's axi_clock_converter sees one more 10-beat burst per job,
  during the job.
- **The hit decision, as first written**, was combinational: `dptr + 512` (a 55-bit carry chain),
  the 40-bit `pf_tag = eff` compare, `dp_new`, `pf_valid`, into the enable of 2,496 `dw` flops.
  MEASURED post-synthesis: **17 levels** (dptr_reg[9] -> dw_reg[32][0]/CE; without the lever 5).
  **Fixed (cd98c836)**: S_IDLE reads registered forms only: `dp_next_q` (DESC_PTR + 512, one edge
  late), `hit_q` (shadow valid, not killed, tag = dp_next_q; two edges late) and `pf_settle` (no
  take for two edges after the shadow fetch finishes, so hit_q has seen it). Every input is stable
  for many edges before a take; a stale hit_q can only be low (a pointer write raises dp_new,
  which is read directly, on the same edge as it drops the shadow), and low costs a fetch, never a
  value. MEASURED after: dw CE **8 levels** (from dp_next_q), st 11 (10 without the lever),
  d_base_q 8, dptr 9 (the + 512 adder), pf_valid 7. Same cycles in every run (below).
- The remaining high-fanout net is still the hit enable to 2,496 `dw` flops (8 levels). Not routed.
- `dw`'s D input gains a third source (`dws`), one LUT level; `sh_rows/sh_cols` gain a source.
- `cb_last = dw(6) & dw(5)`: a 128-bit equality, registers to a state decision.
- `d_base_q` replaces the read port's combinational `base => dptr` with a register (better than
  before).

## Measured and REJECTED (do not retry)

- **"Write the next descriptor into `dw` during the job"** (no shadow): the job reads `dw` to its
  end (mv_back's y_exp, the bases across the split). DWCLOBBER: errors and wrong y.
- **"The x-ordering mutant is killed by the bench"**: it is not, at any latency (XEARLY,
  XEARLY_FAST). Do not cite capath as evidence for the S_XRD rule.

## Measurement traps hit

- The card-apath bench marked T_GO on the third engine write; with GO-only jobs there is one write,
  so T_GO never fired, the "job_done after this job's GO" monitor never armed and CYCLES was never
  read. Fixed: T_GO is the write to register 0x08.
- The descriptor segments of capath_summary (GO->AR, AR->beat, beats) are, with the lever on, the
  SHADOW fetch for the next job seen during this one; the summary's "last desc beat -> core_start"
  goes negative (-36). The const column is unaffected (it is dur - CYCLES - formulas).
- The mutant harness took one patch per row; INV needs two in the same file. Extended
  (`patches`), and MUTATE_REPO lets rows run from a snapshot.

## Before a card build (what should gate it)

1. **Place and route.** The hit decision's fanout (above) has not been through route_design. The
   card build itself is the first routed evidence; read its clk_core WNS against tp3h/clev1 on
   paths ending in `eng/dw_reg*`, `eng/st_reg*`, `eng/d_base_q_reg*`.
2. **The build must stamp both halves**; build_card.tcl refuses either alone
   (jccard_apref_lever_checks). Tested only on constructed synthesis traces.
3. Post-build: the 500-token context test as always; on silicon the n1a-style census should show
   A's CTL_CONST fall from ~136 to ~26-29 (the prediction to falsify).

## Not determined (open)

1. Whether every card A job hits: DERIVED yes (the shadow takes ~50 cycles at H 40, ~65 at H 85;
   the smallest card job window is >= 128), but HBM contention on the descriptor's port is not in
   the bench. A late shadow costs only the wait, never a value.
2. Area at the die level and routed timing (above).
3. Whether all card tensors share one codebook (ASSUMED yes, IQ4_NL); if not, 16 cycles per change.
4. Folding S_SHAPE_C / S_CB / S_START on a hit (about 3 cycles per job).
5. The x-ordering rule has no value-level test at card widths (XEARLY survivor).
6. The bare-GO MISS path (dp_new 0 but no valid shadow: the next address past ADDR_W, or a shadow
   killed without a pointer write) is never reached in the bench, so its address (`eff =
   dp_next_q`) has no value test (NOADV_EFF survives). By construction it fetches the same address
   the shadow would have.

## Files

- RTL: rtl/matvec_int4_desc_axi.vhd (DESC_PREFETCH), rtl/a_desc_adapter.vhd (PTR_SKIP, ptr_inval),
  tools/cardtop/ga_desc.vhd.in + tools/gen_cardtop.py -> rtl/fk33_llama_top.vhd (A_PREFETCH),
  hw/fk33/gen_fk33_engine.py -> hw/fk33/rtl/fk33_engine.vhd (DESC_PREFETCH).
- Build: hw/jc/card/run_card.sh, gen_jc_card.py, build_card.tcl, jccard_levers.tcl,
  hw/fk33/gen_fk33_card.py, gen_pcieep.py, hw/jc/card/ooc_apref.tcl; tests in
  test_gen_fk33_card.py, test_gen_jc_card.py, test_run_card.py, test_jccard_levers.py.
- Bench: sim/capath/tb_card_apath.vhd, gen_capath.py, run_capath.sh (gate configs),
  mutate_capath.py, mutants_apref.json, ref/card_apath_ref.c; sim/regress.sh (row timeout 2700 s; the row now takes ~22 minutes).
- Scratch (not committed): /mnt/storage/fk33_builds/scratch/apref/ (full/, sens/, mut/, gate/,
  ooc/).
