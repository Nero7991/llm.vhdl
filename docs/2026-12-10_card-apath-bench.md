# 2026-12-10: the card's unit A path in GHDL (x direct on the card path, A's per-job constant)

## The question

Brief, 2026-12-09 (in substance): docs/2026-12-09_job-fixed-cost.md and docs/2026-12-09_xdirect.md
name the same gap: no GHDL bench runs the CARD's A path (the card top's descriptor arm `ga_desc`
with a_desc_adapter, matvec_int4_desc_axi and a_io, as rtl/fk33_llama_top.vhd instantiates it)
through a token; tb_llama_top_* use `ga_real`, a simulation adapter.  So (1) the xdirect lever
(A_X_TAP) is shown safe on the card's A path only by a cursor-rule replay, and (2) the ~135.7-cycle
per-job A constant measured on silicon (n1a census) has no breakdown.  Build a bench of the card's
own A path (JC 27B TP build generics, both clocks at the card ratio, a TP3 program with real
descriptors, an HBM model with configurable read latency, under ~20 min); use it to (a) run x
direct on vs off bit-exact with the two mutants failing by values, (b) break A's per-job constant
down cycle by cycle per clock domain against 135.7, and (c) say which part lever 2 of the job-cost
record (prepare job n+1 while job n runs) could hide, with cycles per die per token at card shape.
Do not implement lever 2.

Tree: branch card-apath from xdirect 0a6d9b0a.  GHDL 1.0.0 mcode.  No hardware, no Vivado.

## The answer

1. **The bench exists and runs the card's own A text** (sim/capath/, gate row `sim:capath`): the
   card top's `ga_desc` arm cut verbatim at run time (with a_io, a_job_counter, a_desc_adapter
   inside it), the generated engine cell hw/fk33/rtl/fk33_engine.vhd at the jccard_clev1 generics
   (tiled, A_CLK_SPLIT, clk_core 125 MHz / aclk_a 400 MHz, SHAPE_FAST, x group port, CB_STYLE
   distributed, FAST_POP false, USE_XEXP_PORT), the real region file, the TP3 die-0 token of the
   committed sim table, real descriptors, and ref/matvec_int4.c as the value oracle for every
   element of every A job.  Modelled: D's issue interface, the producers, the engctl SmartConnect,
   HBM and the descriptor path's clock converter (no GHDL model of the Xilinx IP exists).
2. **x direct on the card path: bit-exact, and both mutants fail by values.**  Lever on (tap
   program) and off (keep-only program) each match the reference on all 3,920 y elements of the
   token's 35 A jobs; on skips exactly the 31 copies the program flags (off: 18), err_xkeep_ref
   stays clear, and the token is 165 clk_core cycles shorter, all of it in the 13 tapped consumers
   (each exactly ceil(C/8)+2).  (a) "skip over an overwritten x" and (b) "the tap writes one
   element wrong" are KILLED by the y oracle; the producer writing a wrong element is KILLED with
   the lever on and off (table below).
3. **A's per-job constant on the card path is 122 cycles in the bench, the same for every job
   shape** (34 jobs, min 121, max 122; silicon 135.7) at HBM read latency 40 aclk_a cycles and
   4 cycles each way through the SmartConnect.  It is linear in the two modelled latencies:
   **const = 122 + 5 (L - 4) + (ceil(H / 3.2) - 13)** (MEASURED at five points, exact at each).
   Silicon's 135.7 is reproduced by H = 85 aclk_a (213 ns) at L = 4, or by L = 6.7 at H = 40
   (DERIVED); the bench cannot tell which (open item 1).
4. **Lever 2 could hide 102 of the 122 (bench) and 113 to 116 of silicon's 135.7 cycles per A job**:
   the two descriptor-pointer writes (26), the descriptor fetch (GO to first beat 29 + 9 beats), and
   the check / shape search / codebook load (40); the GO write, the D handshake, x_done, S_START and
   the done path (about 20) stay.  **About 68k cycles per die per token at the TP3
   card shape (599 A jobs), +0.13 tok/s at clev1's 8.12M** (DERIVED; the job-cost record's
   ESTIMATE was 72k).

## What the bench covers, and what it cannot

| piece | in the bench | source |
|---|---|---|
| ga_desc FSM, a_io (copy, F2 keep, x direct tap, wide drain), a_job_counter, a_desc_adapter | REAL, verbatim | rtl/fk33_llama_top.vhd `ga_desc` arm, cut at run time by sim/capath/gen_capath.py; only 9 passive `mon_* <= sig;` lines added after its `begin` |
| card-top generics of that arm | A_DESC, A_DRAIN_WIDE, A_X_KEEP, A_X_WIDE, A_X_TAP (XTAP), A_X_PIPE 1, A_ROWS_IF 48, A_N_JOBS 612, SMP_EN, TP_RES3 | gen_fk33_card.py (FK33_A_LEVERS, FK33_XDIRECT_LEVERS, TP_A_N_JOBS) |
| engine cell | REAL hw/fk33/rtl/fk33_engine.vhd -> matvec_int4_desc_axi -> mv4i_tiled (A_TILED, A_CLK_SPLIT, A_X_WIDE, SHAPE_FAST, USE_XEXP_PORT, CB_STYLE distributed, FAST_POP false, CHECK_JOB_INDEX false, X_PIPE 1) | jccard_clev1 build.log `JCCARD_CFG eng.*`, `FK33_CB_STYLE distributed`, `FK33_XEXP_PORT true`, `JCCARD_LEVER eng FAST_POP false`; CHECK_JOB_INDEX is not set in the BD (default false) |
| clocks | clk_core 125 MHz, aclk_a 400 MHz | clev1 PROVENANCE clk_core_mhz=125, aclk_a_mhz=400 |
| region file | REAL rtl/region_mem.vhd at the scaled shape (mk_shape_scaled(4, 2, 64)) | |
| program | the TP3 die-0 token, step fields decoded from sim/llama_top_dtbl_tp3_d0_xd_b4a2h64.hex and checked field by field against gen_layer_program.build_plan; keep-only variant from the same plan | 61 steps, 35 A jobs, 13 taps, 31 / 18 keeps |
| A descriptors | REAL: tools/gen_mv4i_desc.build_descriptor (version 2, job index, cb_load, sub-regions relocated by `pieces`), checked by rtl_would_reject | one synthetic tensor per A step, ref/card_apath_ref.c pack (IQ4_NL, ROWS_IF 48 / AXI_DW 256) |
| D (seq core) | MODELLED: issue pulse, job fields, u_ack; D_GAP 5 cycles from a unit's done to the next issue | docs/2026-12-09_desc-prefetch.md (MEASURED 5) |
| producers (norm, SwiGLU, B, C, RES) | MODELLED: write their n_rows destination elements through the region file's group port, 8 lanes ascending, one group a cycle | the order the xdirect record's card-cursor replay accepted for the wide norm and SwiGLU |
| engctl (SmartConnect between the adapter and eng/s_axi) | MODELLED: LITE_LAT cycles each way | encrypted Xilinx IP; ESTIMATE |
| HBM, d_cdc (axi_clock_converter), d_rs (register slice) | MODELLED: per port, HBM_LAT aclk_a cycles from AR to the first beat of every burst, bursts pipelined, one beat a cycle; the descriptor port (core clock under A_CLK_SPLIT) adds D_EXTRA 6 core cycles | ESTIMATE; no contention, no refresh |
| exponent store | MODELLED: per-region exponent set by producers and A's done | |

What stops a fuller card path: (1) **D**: running the card top whole (seq core and the real units)
needs a TP3 die partner and the RX path (phase 3), and its A weights would have to be repacked for
the card engine; the replayed issue interface is the largest faithful subset of A's side of it;
(2) the **SmartConnect and the AXI clock converter** have no simulation model in GHDL; (3) the
**HBM controller's** latency is not modelled, only parameterised.  Not covered: the B and C taps
(`--x-tap all`), the producers' real write order (the model writes in cursor order; the xdirect
record's replay is still the only evidence for the card's wide units), and the TP RX drain
(dst 0xFF with FLG_TP: no such A job in the TP3 program).

Runtime: GHDL runs the card engine at about 120 clk_core cycles per second (MEASURED: 80.85 us of
simulated token in 678 s).  The gate row runs the lever on over the whole token and the lever off
over its first 30 steps (both mixer kinds, both FFNs, 17 A jobs): about 17 minutes.  The full
token with the lever off was run once (below).

## Bench results (MEASURED, GHDL)

| run | configuration | result |
|---|---|---|
| r3 on | XTAP true, tap program, whole token | `CAPATH_RESULT PASS ... jobs 35 y_checked 3920 skips 31 err_xkeep_ref '0' fails 0`, 678 s, token ends 80.852 us |
| r3 off | XTAP false, keep-only program, whole token | `CAPATH_RESULT PASS ... jobs 35 y_checked 3920 skips 18 err_xkeep_ref '0' fails 0`, 694 s, token ends 82.172 us |
| gate (final tree) | `REGRESS_SCRATCH=.../cardapath/gate bash sim/regress.sh --only capath --keep --jobs 1` | `PASS sim:capath 991s CAPATH_ROW PASS`, `OVERALL PASS 1 FAIL 0`; on: jobs 35, y_checked 3920, skips 31 (659 s); off (first 30 steps): jobs 17, y_checked 1928, skips 9 (331 s) |

Both runs are compared with the same reference (ref/matvec_int4.c over the x the model holds),
so on equals off element for element.  The token difference, per job (r3 logs):

```
aj  step cols  dur off  dur on   saved   x_done off/on
0   1    64    249      239      10      13 / 3
7   11   64    283      273      10      13 / 3
9   14   128   259      240      19      21 / 3
...  (13 tapped consumers: 9 at C=64 saving 10, 4 at C=128 saving 18 or 19)
23  37   128   259      258      1       21 / 21   (not tapped: one cycle of clock phase)
jobs changed 14, sum 165 cycles; ceil(C/8)+2 per tapped consumer predicts 164
```

## Mutants (MEASURED, sim/capath/mutate_capath.py sim/capath/mutants.json)

Rows run with `-gSTEPS=17` (18 for the rogue program, which has one more step): the first GDN
block and FFN, 10 A jobs, where every mutation is reached.

`MUTANTS_OK 6` (scratch `/mnt/storage/fk33_builds/scratch/cardapath/mut_1796886617/`):

| tag | configuration | mutation | expect | got | how |
|---|---|---|---|---|---|
| ROGUE | rogue program, lever on | none: a non-tap step rewrites elements 16..23 of XN between the first tap's close and its consumer (step 1), which the program still flags FLG_X_KEEP | PASS | PASS | step 1 copies (8 of 9 flagged keeps skipped), err_xkeep_ref '1' as expected, all 776 y right |
| XA | rogue program, lever on | **(a)** rtl/a_io.vhd: the record ignores writes to the last tapped region (xdirect record's XA) | KILLED | KILLED (y) | `CAPATH_FAIL y job 0 step 1 row 0 got 98 want 5621`; 396 failures, err_xkeep_ref '0', 9 skips |
| XB | lever on | **(b)** rtl/a_io.vhd: the tap writes group 3 lane 0 bit 0 inverted into A's x | KILLED | KILLED (y) | `CAPATH_FAIL y job 0 step 1 row 7 got -2888 want -2887`; 60 failures |
| XB_OFF | lever off, keep-only program | XB's mutation | PASS | PASS | attribution: the tap path is unreachable without the lever |
| PBAD_ON | lever on | the producer at step 10 (the tapped norm before ffn_gate) writes element 5 + 1 (region and tap agree) | KILLED | KILLED (y) | `CAPATH_FAIL y job 7 step 11 row 4 got -17345 want -17344` |
| PBAD_OFF | lever off | the same producer fault | KILLED | KILLED (y) | same failures: the oracle's teeth do not depend on the lever |

Not run here: the other a_io_xtap mutants (XC, XD, XE, XH, XI, XF), which tb_a_io_xtap already
kills on the same a_io text; a mutant of the ga_desc arm itself (CAPATH_OVR can point
rtl/fk33_llama_top.vhd at a mutated copy; not exercised).

## The per-job constant, cycle by cycle

### Definition (as the silicon census)

breakdown_n1a analyze_sweep.py: dur(k) = issue of step k to issue of step k+1; a_win = engine
CYCLES (0x34, core_start to core_done in clk_core cycles); CTL_CONST = dur - a_win - (ceil(R/8)+2)
- (2 if FLG_X_KEEP else ceil(C/8)+4).  The bench reads CYCLES from the engine after every job and
applies the same arithmetic to its own dur.

### Per job (MEASURED, base point H 40, L 4, D_EXTRA 6; whole token, x direct on)

```
aj   step  rows  cols keep    dur    cyc  copyF drainF   const
0    1       64    64    1    239    106      2     10   121.0
2    3      128    64    1    273    131      2     18   122.0
4    5        4    64    1    208     81      2      3   122.0
6    8       64   128    0    259    107     20     10   122.0
10   17     512    64    1    521    331      2     66   122.0
13   21      64   256    0    276    108     36     10   122.0
... (all 34 drained jobs 121 or 122; the lm_head, FLG_TO_SMP, has no drain and is excluded)
const (silicon definition): mean 122.0 median 122.0 min 121.0 max 122.0 over 34 jobs
```

### The breakdown (MEASURED, base point, one keep job, aj 0: R 64, C 64; clk_core cycles)

| segment | clock | cycles | in |
|---|---|---:|---|
| D issue -> a_io x_done (keep: 2 by formula) | core | 3 | const +1 |
| x_done -> adapter's first AW taken (ga_desc S_GO, adapter S_IDLE -> S_LO, engctl accept) | core | 4 | const |
| DESC_PTR LO and HI writes, each a full round trip (AW/W -> engctl -> engine -> B -> engctl) | core | 26 | const |
| GO write: AW taken to the engine's go_now | core | 5 | const |
| GO -> descriptor AR (S_IDLE, S_FETCH, axi_rd_port issue) | core | 9 to 10 | const |
| descriptor AR -> first beat (HBM 40 aclk_a = 12.5 core, rounded up 13, + d_cdc/d_rs 6) | core (m27 on clk_core) | 19 | const |
| descriptor beats (10 beats of 256 b) | core | 9 | const |
| last descriptor beat -> core_start: S_CHECK 1, S_SHAPE 12 (SHAPE_FAST, `SHAPE_CYC ... dwell 12`), S_SHAPE_C 1, S_CB 17 (cb_load on every card descriptor), S_START 1, and the descriptor FIFO's output stages | core | 40 | const |
| core_start -> first weight AR (mv_tsync to aclk_a, tiles) | core -> aclk_a | 5.1 to 5.3 | window |
| first weight AR -> first beat | aclk_a | 12.5 (= H) | window |
| weight stream | aclk_a | tiles x nb / 3.2 | window |
| last weight beat -> first y beat (result chain, rcross to clk_core, fold, scan) | aclk_a -> core | 57.5 + 23.4 (tiles - 1) | window |
| y beats -> job_done | core | tiles + 1 | window |
| job_done -> drain start (adapter S_WAIT -> S_DONE, ga_desc S_RUN, a_io d_go) | core | 2 | const |
| drain (formula ceil(R/8)+2 = 10) | core | 9 | const -1 |
| drain done -> u_done (S_DONE) | core | 2 | const |
| u_done -> next issue (D) | core | 5 | const |
| **const = 1 + 4 + 26 + 5 + 9 + 19 + 9 + 40 + 2 - 1 + 2 + 5** | | **121** | |

Every const segment is the same in every job of the token (segment table of the summary: min =
max for each, except the copy and the drain, which the formula removes).  The window's
"last weight beat -> first y" grows 23.4 per row tile in the bench because these tiny jobs (nb 2 to
8 beats a tile) expose the result chain; at card shapes (nb 96 to 272) a tile's stream (30 to 85
core cycles) covers it, and the window's non-stream part is about 5.3 + H/3.2 + 57.5 + tiles + 1.
At the TP3 program's mean of 84 row tiles a job that is 160 at H 40 and 174 at H 85, against the
silicon fit's window intercept mean 156.4 / median 176.3 (DERIVED; consistent, not a test: the
silicon fit has one R*C slope and the intercept absorbs the tiles term).

### Sensitivity (MEASURED, five points)

| H (aclk_a) | L (core) | AW1 -> GO | desc AR -> beat | weight AR -> beat | const |
|---:|---:|---:|---:|---:|---:|
| 20 | 2 | 21 | 13 | 6.25 | 106 |
| 40 | 4 | 31 | 19 | 12.5 | 122 |
| 40 | 8 | 51 | 19 | 12.5 | 142 |
| 80 | 4 | 31 | 31 | 25 | 134 |
| 120 | 4 | 31 | 44 | 37.5 | 147 |

const = 122 + 5 (L - 4) + (ceil(H/3.2) - 13), exact at every point (5 per L: the three request
legs and the two response legs on the critical path; the GO's B is not).  Silicon 135.7: H = 85 at
L = 4, or L = 6.7 at H = 40, or a mix (DERIVED).

## Lever 2: what preparing job n+1 during job n would hide (DERIVED, not implemented)

Lever 2 (job-cost record): the adapter posts job n+1's descriptor pointer and the engine fetches,
checks and loads the codebook into a shadow while job n runs; GO then goes straight to S_START.
The A arena is sequential (descriptor n+1 is at arena + (n+1) x 512, a_job_counter), so the next
pointer is known without D.

| segment | base (H 40, L 4) | silicon-calibrated (135.7) | hidden by lever 2 |
|---|---:|---:|---|
| DESC_PTR LO/HI writes | 26 | 26 (H 85) / 37 (L 6.7) | yes (posted early) |
| GO -> descriptor AR -> beats -> last beat | 38 | 52 (H 85) / 38 | yes |
| check, shape, codebook, start | 40 | 40 | yes, less ~2 for S_START from a loaded shadow |
| GO write | 5 | 5 / 8 | no (it is the start) |
| x_done excess 1, x_done -> AW 4, S_START from the shadow ~2, job_done -> drain 2, drain excess -1, S_DONE 2, D 5 | 15 | 15 | no |
| **hidden** | **102** | **116 (H 85) / 113 (L 6.7)** | |
| **left** | 20 | 20 / 23 | |

Per die per token at card shape (TP3 die 0, gen_layer_program.build_plan(QWEN38_27B_TP2, tp_die=0):
599 A jobs): 599 x 113 to 116 = **67.7k to 69.5k cycles**, 125e6 / (8.12M - 68k) - 15.39 =
**+0.13 tok/s** (DERIVED; clev1's 8.12M cycles per die per token).  The non-halving part (TP3 die
599 jobs against PP/2 303.5): 295.5 x ~115 = ~34k.

Feasibility of the overlap (DERIVED): job n+1's preparation (~113 cycles) must fit between job n's
GO and job n+1's x_done.  Job n's own window is at least 5.3 + H/3.2 + 57.5 + tiles + stream: the
smallest card job (24 x 5120, one tile, stream 52) gives ~128 at H 40, ~142 at H 85, plus drain,
D and x_done; every other job is longer.  So nothing in the program's job sizes prevents full
hiding.  Not checked: whether the engine's descriptor master and m27 port can be busy during a
job (they are idle in the bench after the 10 beats), and the codebook shadow's area.

Not hidden by lever 2 but visible here: the two pointer writes are pure AXI-Lite round trips (26
of 122); a cheaper variant (the adapter sends only GO, the engine computes arena + n x 512 itself
from job_index, which it already receives) saves those 26 without the shadow (DERIVED, about 16k
per die per token).

## Measurement traps hit

- **GHDL 1.0 has no external names** (`translate_name: cannot handle IIR_KIND_EXTERNAL_SIGNAL_NAME`,
  MEASURED in a 10-line test).  The ga_desc arm's internal handshakes are therefore exported by
  `mon_*` lines the cut inserts, and the engine's window is read from its own CYCLES register.
- **The engine's read channel raises arready and rvalid on the same edge, each for one cycle.**
  The first host read waited for rvalid on the edge after arready and hung; every CYCLES read in
  r2 and r3 returned -1.  Fixed before the timing runs (t1).
- **job_done is a level from the previous job until the next GO clears it.**  The first monitor
  took job_done's first high cycle after the issue as this job's done (r2: `jd 1.00`).  Now only a
  rising job_done after this job's GO counts.
- **Two writers of one signal**: the exponent array was written by the driver and the monitor;
  GHDL refused at elaboration (`several sources for unresolved signal`).
- The planner does not scan hw/fk33/rtl, so the bench cannot be a `sim/tb_*.vhd` row; it is a
  self-check row like sim:engxg.

## Not determined (open)

1. **HBM read latency and the SmartConnect's latency on the card.**  The bench reproduces 135.7
   with H 85 aclk_a (213 ns) or L 6.7, and cannot separate them.  A silicon read of the engine's
   descriptor-fetch timing, or one card job with a known DESC_PTR write timing, would.
2. **The card's producers' real write order** is not in the bench (the model writes in cursor
   order).  The xdirect record's card-cursor replay remains the evidence that the wide norm and
   SwiGLU write in cursor order; B and C taps (`--x-tap all`) are not run here.
3. The bench has no HBM contention (27 weight ports plus B's and C's masters on silicon) and no
   refresh; the window numbers are lower bounds.
4. Lever 2's area (a 39-word descriptor shadow and a codebook shadow) and timing: not estimated.

## Files

- `sim/capath/tb_card_apath.vhd` (bench, HBM port model, memory package), `sim/capath/gen_capath.py`
  (the ga_desc cut, the engine face, the vectors), `sim/capath/run_capath.sh` (gate row driver),
  `sim/capath/capath_summary.py` (the tables above), `sim/capath/mutate_capath.py` and
  `sim/capath/mutants.json`, `ref/card_apath_ref.c` (tensor synthesis and oracle over
  ref/matvec_int4.c), `sim/regress.sh` (row sim:capath).
- Scratch (not committed): `/mnt/storage/fk33_builds/scratch/cardapath/` (r2, r3: full-token runs;
  t1: the sensitivity points; mut_*: the mutants; gate: the final gate run).
