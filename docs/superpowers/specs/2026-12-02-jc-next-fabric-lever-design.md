# The next fabric levers on the JC after norm wide (design spike), 2026-12-02

Status: design spike, autonomous ruling (CLAUDE.md AUTONOMY, 2026-11-29), after a Fable consult
(section 6). No RTL edited, no build, no hardware. GHDL only in `~/regress_scratch/nextlever_csweep/`.

Labels: **MEASURED** (source named), **DERIVED** (arithmetic shown), **ESTIMATE** (assumption named).
All cycles are 125 MHz `clk_core` seam cycles unless marked. Pair tok/s = 125e6 / (A + B), the dies
in series, host time excluded (the host adds ~12 ms per ~144 ms token, MEASURED,
`docs/debugging/2026-12-02_jc-host-relay-silicon.md`).

## 0. The question

After norm wide (branch `normw`, in flight), what are the next two or three levers for tokens/s on
the two dies, ranked by gain per effort and risk? Candidates: (a) die overlap within a token, (b)
B_JOB, (c) C_JOB, (d) A, (e) clocks, (f) overlap of independent jobs within a die.

## 1. The answer

1. **B background state movers** (save layer L and load the next GDN layer behind the sequencer,
   one resident buffer): 8.73 -> **9.86 tok/s** alone (DERIVED, section 3.1). Largest gain and the
   highest hazard: built last and alone (section 5, ruling R1).
2. **B adapter on the group ports** (q/k/v/z/beta/alpha in, y out at 8 elements per cycle):
   8.73 -> 9.37 alone, **10.69 with lever 1** (DERIVED, section 3.2). Both are B; one card build.
3. **A's y drain under the compute window**: +252k/die hidden, **11.16 cumulative** (DERIVED,
   section 3.3, an upper bound), then the C adapter (**11.45 cumulative**).

Build order (section 5): levers 2+3+4 first (9.95 tok/s, DERIVED), lever 1 alone second (11.45).

Rejected with numbers: die overlap at the token boundary (under 0.3%), A weight prefetch during B
(zero: A's compute equals its port rate), aclk_a 450 (~100k/die, did not close beside B). Deferred:
`clk_core` 150 (+0.53 tok/s, timing unknown, Vivado needed), tensor parallel across the dies (about
2x, hardware-gated on the reverse lane), C's per-position slope (the lever that matters past ~40
positions, but its known levers are implicated in the FK33 position-32 hang).

## 2. Where the cycles are (baseline)

### 2.1 Today and after norm wide

MEASURED, `/mnt/storage/fk33_builds/breakdown_swgw_2026-12-02/runs/analysis.txt` (jccard_swgw1,
position 0; closure +0.027% A, +0.009% B):

| class (die A) | n | cycles | mean | notes |
|---|---:|---:|---:|---|
| A.win | 306 | 2,655,145 | 8,676 | aclk_a 400 |
| A.ctl | 306 | 508,934 | 1,663 | clk_core |
| B_JOB | 25 | 2,645,948 | 105,837 | |
| VEC_NORM | 66 | 936,429 | 14,188 | -> 3,309 with norm wide (DERIVED, normw spec section 3) |
| C_JOB | 8 | 842,592 | 105,324 | position 0 |
| VEC_SWG | 33 | 288,651 | 8,747 | |
| VEC_RES | 66 | 86,922 | 1,317 | |
| TOTAL | | 7,962,533 | | control run |

Die B: A 286 jobs (2,970,803 incl. ctl), A_lmhead 15 (270,197), B_JOB 23 x 105,828, C_JOB 8 x
105,323, VEC_NORM 63, total 7,763,531 (MEASURED, same file).

**Baseline for every number below** (DERIVED in `normw`'s spec section 3, NORM_LANES 8):
die A 7,244,487, die B 7,077,838, pair **8.73 tok/s**.

### 2.2 B_JOB, 105,837 (candidate b)

Bench phases at the card's clocks (MEASURED, GHDL, `hw/jc/card/results/blanes_bench_x_2026-11-30/bphase27x.txt`,
X1 at 0 ns HBM latency, aclk_a 2.5 ns, bclk 5 ns), converted to core cycles by x 125/400 (DERIVED):

| phase | aclk_a cycles | core cycles | clock it is bound by |
|---|---:|---:|---|
| ld_mant | 49,182 | 15,369 | one HBM port, 1 beat/cycle (1,573,824 B = 786,432 x 2 B / 32 B) |
| ld_exp + ld_conv + ld_const | 9,390 | 2,934 | |
| run (gdn_block) | 146,316 (= 73,158 bclk) | 45,724 | bclk, 16 lanes, NB_ENG 1 |
| seq | 5,148 | 1,609 | |
| sv_mant | 49,184 | 15,370 | one HBM port |
| sv_exp + sv_conv | 4,234 | 1,323 | |
| **bench total** | 263,454 | **82,331** | |
| adapter (`rtl/gdn_bsplit.vhd:639-821`) | | 22,634 | clk_core, one element per cycle (DERIVED below) |
| remainder | | ~870 | CDC handshakes, silicon vs bench (ESTIMATE) |

Adapter (DERIVED from the state machine at 27B: 16 key heads, 48 value heads, dim 128): q/k/v
10,240 elements 10,242 cycles; beta 50; alpha 50; z 6,146; start 1; y 6,144; done 1 = 22,634.
82,331 + 22,634 = 104,965 against 105,837 MEASURED (-872).

So B_JOB is 43% the recurrence (bclk-bound, at a timing and area wall: NB_ENG 3 and bclk 225
both failed, `docs/debugging/2026-11-29_b225-timing.md`), 33% state movement that sits on the
critical path only because the job is serial, and 21% a one-element adapter.

### 2.3 C_JOB, 105,324 at position 0 (candidate c)

MEASURED, GHDL `tb_csweep_rate` at the 27B shape (24 q heads, 4 KV heads, head_dim 256, C_KV_BLOCK 16,
RD_LAT 100, levers off as on the card: `SWEEP_PIPE off`, `SCORE_EARLY off`, jccard_swgw1 build.log
lines 5461-5462): the block alone, start to busy falling, **84,827**. Phase histogram (`ghwdump` of
`u_blk/ph`, 84,825 cycles):

| phase | cycles | per call |
|---|---:|---|
| q/k RMS norm (`P_NORMW`, NORM_LANES 1 inside C) | 23,044 | 28 x 823 |
| output gate walk (`P_GAT1..4`, `P_GATEW`, `rtl/attn_block.vhd:2145-2172`) | 24,600 | 4 per element x 6,144 |
| emit | 12,315 | 2 x 6,144 + 27 |
| RoPE | 8,764 | 28 x 313 |
| head vector load (`P_KLOAD`) | 8,288 | 32 x 259 |
| KV quantise | 5,328 | 8 x 666 |
| reciprocal | 1,296 | 24 x 54 |
| sweep over 1 position | ~412 | |
| HBM record write | 136 | |

Adapter (`rtl/llama_top.vhd:7637-7733`), all one element per cycle (DERIVED): q+gate 12,290, K
1,026, V 1,026, start 1, y 6,144, done 1 = 20,488. 84,827 + 20,488 = 105,315 against 105,324
MEASURED (-9).

**Per position:** 574.40 cycles per position per C job (MEASURED, GHDL, 27B shape); silicon about
4,380 per position per die from two points (DERIVED, `2026-11-15_jc-token-breakdown.md`), i.e.
~547 per job. At position 500 that is +2.19M per die (DERIVED, 500 x 4,380), pair 8.73 -> 6.68 tok/s.
The score span is 47 cycles per beat-pair of which ~30 wait on the score chain (MEASURED, same run).

### 2.4 A (candidate d)

- **Window**: 8,192,096 all-port words per token on die A (MEASURED, `2026-11-15_a450-silicon.md`
  section 7). Port floor at 400 MHz: 8,192,096 x 125/400 = 2,560,030 core cycles (DERIVED). The
  window is 2,655,145: **1.037 aclk cycles per word, 96.4% of the 24-port ceiling** (DERIVED).
  At 450 MHz the window was 2,553,281 (MEASURED, ajob1d): only -102k for +12.5% clock, i.e. 450 is
  past what the DRAM delivers (6.29 GB / 20.4 ms = 308 GB/s, 89% of 24 x 14.4 GB/s; DERIVED).
- **Control, 508,934** (MEASURED total), decomposed from `rtl/a_io.vhd:191-404` and
  `rtl/matvec_int4_desc_axi.vhd:1169-1185`, checked per tensor against `steps_A.csv` within +-5
  (DERIVED): y drain ceil(rows/8)+2 = 252,304; x copy ceil(cols/8)+4 (2 on an x-keep job) =
  140,268; the descriptor shape-check loop max(ceil(rows/48), ceil(cols/32)) = 76,854; fixed ~129
  per job = 39,508.

### 2.5 Clocks and margins (candidate e)

MEASURED, `hw/jc/card/results/jccard_swgw1_2026-12-01/` (build.log, timing_summary.rpt.gz):
`clk_core` intra +0.166 ns (overall +0.105 with inter-clock), aclk_a +0.249 at the real period
(-0.101 at the 2.15 ns overconstraint), bclk +0.090, WHS +0.001. The worst `clk_core` paths are in
C (`gcr.u_attn`): 7.2-7.5 ns of route, 0-3 logic levels (`blk_reg -> ar_rsb_reg replica`,
`opb_reg -> u_arr DSP A`). Vivado stops optimising at the constraint, so route-dominated paths at
125 MHz do not bound what 150 MHz would give; only a build answers it. CLB 73.0% (SLR0 73.6%,
SLR1 72.4%), LUT 43.7%, DSP 36.1%, BRAM 51.3%, URAM 8.0% (MEASURED, utilization.rpt).

## 3. The levers, with arithmetic

### 3.1 Lever 1: B background state movers (candidates b and f)

The batch-1 decode is a strict data chain; the only work independent of the hidden state is B's own
HBM state traffic (study `docs/2026-11-10_backlog-11-13-design-studies.md`, backlog 11, two skeptics,
upheld). After B's run for layer L, the save of L and the load of the next GDN layer can run behind
the sequencer while A, norms and FFN proceed.

- **Room** (MEASURED, steps_A.csv): a GDN block is 242,378 cycles; B_JOB 105,837, so the gap to the
  next B job is ~136k (more across an attention block). Save + load need 16,693 + 18,304 = 34,997
  (DERIVED from 2.2). One resident buffer suffices: save(L) then load(L+1) both follow run(L).
- **Gain** (DERIVED; phase 1 does not prefetch across the token boundary, so the token's first load
  stays exposed): die A 25 x 16,693 + 24 x 18,304 = 856,621; die B 23 x 16,693 + 22 x 18,304 =
  786,627. Pair 125e6 / (6,387,866 + 6,291,211) = **9.86 tok/s**. Cross-token prefetch would add
  only +0.03 (18,304 per die).
- **Shared channels.** The NORM_HBM gain fetch shares B's read channel through `gnmx`
  (`rtl/llama_top.vhd:1823-1880`): it takes ownership only when the store has no read outstanding
  and is not asserting ARVALID, so a background LOAD starves a norm's gain fetch until it ends. The
  save is write-only and does not block it. By schedule (save starts at B done, load at ~+16.7k,
  done at ~+35k; next norm with a gain fetch at +9.7k is during the save, the following one ~75k
  later) there is no overlap, but the schedule is the only guard. Requirement: the background load
  yields at a burst boundary when `nf_want` rises (16-beat bursts are ~5 core cycles), and a counter
  of norm-fetch wait cycles is read on silicon. C on `bc_port_grant` is held up to the length of a
  load (study, refuted claim row 2); same rule, same counter.
- **Design** (study phase 1, corrected): `gdn_job_seq` splits busy into `job_busy` and `bg_busy`, a
  `res_layer`/`res_valid` tag skips S_LOAD on a match and falls back to a synchronous load on a
  miss (a wrong guess costs time, never values); the adapter raises done at `y_done`; the
  sequencer drains `bg_busy` on EVERY path into S_TOKDONE (END_TOKEN, `desc_bad`, `chk_bad`,
  S_ABORT); a new B error path into D (today `u_err(U_B)` is tied low). Under B_CLK_SPLIT the
  job sequencer is on bclk (`rtl/gdn_bsplit.vhd`), so `bg_busy` crosses to clk_core.
- **Files**: `rtl/gdn_job_seq.vhd`, `rtl/gdn_bsplit.vhd`, `rtl/gdn_state_axi.vhd` (yield),
  `rtl/llama_top.vhd` (`gnmx`, the adapter's done), `rtl/seq_desc_fetch.vhd` (drain state),
  regenerated `rtl/fk33_llama_top.vhd`; `hw/jc/card/gen_jc_card.py` switch.
- **Build risk**: area small (study ESTIMATE +150-300 LUT, no RAM/DSP); the logic sits in SLR0
  beside A at bclk +0.090 / aclk_a +0.249, so timing is the risk, not area. Medium.
- **Oracle**: bit-exact `ref/gdn_block_vec.c` on token 0 AND token 1 (carried state is exactly
  what a wrong prefetch corrupts); `tb_bmover_phases_27b` with an early-done arm; mutants: prefetch
  to the wrong layer (must be caught by the tag, values unchanged, cycles up), early done without
  `rdy` held, END_TOKEN without drain, an abort during background traffic (no `bst` transaction
  outstanding at token release); silicon K1 x-out byte compare, ctxtest 500 pair and single, and
  the breakdown sweep (B_JOB should read ~70.8k).

### 3.2 Lever 2: B adapter on the group ports (candidate b)

- Same pattern as SWG_WIDE and NORM_WIDE: q/k/v paired with z on the two-region group read 1,282
  cycles, beta with alpha 8, y drain 770: ~2,070 against 22,634, **-20,560 per job** (DERIVED).
  Die A 25 x 20,560 = 514,000; die B 23 x 20,560 = 472,880. Alone 9.37; **with lever 1: 5,873,866
  + 5,818,331 -> 10.69 tok/s** (DERIVED). B_JOB then ~50.3k, of which the bclk run is 45.7k.
- Alternative without widening: read z under B's run (z is used only at the output gate): -6,146
  per job. Smaller and not simpler; not chosen.
- **Constraints**: the q memories (`u_mq_cv`, `u_mq_q`) have a word of B_CONV_LANES elements and
  `act_mem_dp` refuses a group write wider than its word, so they need an 8-element word (or a
  4-wide group); `u_my` needs an 8-wide read; a fifth client on `wgmux`/`rgmux`. The adapter is in
  `gdn_bsplit` on clk_core (SLR1 side of the crossing), the same region as SWG/NORM wide.
- **Build risk**: low to medium; SwiGLU wide added +8.2k LUT at 73.7% SLR1 CLB and routed; this
  is a smaller datapath (no new arithmetic).
- **Oracle**: the same as SWG/NORM wide: levers-off byte identity, `tb_llama_top` B rows with
  landmarks pinned, a mutant on the pairing (q/z lane swap) and on the y write enable, silicon K1
  and ctxtest.

### 3.3 Lever 3: A's y drain under the window, then the C adapter (candidates d and c)

- **A y drain** (DERIVED from 2.4): the drain writes y to the region file's group write port, which
  is idle during A's window, and A reads x from its own memory, so writing y as tiles finish has no
  hazard. Hidden: die A 252,304; die B ~236,000 (ESTIMATE: die B's A.ctl 477,211 scaled by die A's
  drain share 0.496). Cumulative after levers 1 and 2: **11.16 tok/s**. Unknown that decides the
  design: whether the tiled A (24 per-port tiles) completes y rows in order. If not, y must be
  buffered whole and only the last part overlaps. Files: `rtl/a_io.vhd`, the card's `ga_desc`.
  Oracle: A job values are already pinned by every `tb_llama_top` row and K1; add a mutant that
  drains a row before its tile completes.
- **Descriptor shape-check loop** (76,854 per die): check job n+1's descriptor during job n's
  window. ESTIMATE up to -77k; small, folded into lever 3 if the plan finds it cheap.
- **C adapter wide** (DERIVED from 2.3): q+gate 1,538, K+V 130 (two-region read), y 770: ~2,440,
  **-18,050 per job, 144,400 per die**, cumulative **11.45**. The adapter's buffers become 8-wide.
  Alternative: the block reads the region file directly (-20,488, ESTIMATE on a new timing path into
  the region file, which sits next to C's worst core paths).
- Inside C (not region traffic): a one-per-cycle gate walk -18.4k per job, q/k norm at 4 lanes
  ~-16k per job (DSP). Each ~-150k per die, ~+0.1 tok/s. Behind lever 3.

### 3.4 Deferred: `clk_core` 150 MHz (candidate e)

Only the core-bound part shrinks. Die A core-bound = 7,244,487 - A.win 2,655,145 - 25 x 82,331
(B on aclk_a/bclk) = 2,531,067; x (1 - 125/150) = -421,844. Die B: 7,077,838 - (2,493,592 +
261,736 + 23 x 82,331) = 2,428,897 -> -404,816. Pair alone 9.26 (DERIVED). After levers 1-3 the
core-bound share grows less than the total falls (levers 2 and 3 remove core cycles), so the
increment shrinks to roughly +0.4-0.5 (ESTIMATE). Timing: unknown; the worst paths are routed C
nets at 7.2-7.5 ns with near-zero logic, and C rates 198-228 MHz OOC on VU35P -2. A non-hardware
Vivado trial (core at 6.667 ns on the routed swgw1 checkpoint's netlist, or a re-place) answers it;
not run here (the Vivado slot is normw's). Every clock-domain crossing and the HBM grant would be
re-timed; the 2:1 MMCM structure for aclk_a/bclk is unaffected.

### 3.5 Rejected, do not retry

| candidate | arithmetic | verdict |
|---|---|---|
| (a) die B starting during die A's tail (stream the residual before A finishes) | die B's first op is a norm needing the whole residual; die A's last ops are ffn_down's drain and VEC_RES (~1.3k + 640); the frame is ~8 us = 1,000 cycles (DERIVED, link spec section 6); bound ~2k cycles per token of 14.3M = 0.014% | reject |
| (a) die A on token t+1 while die B on t, in decode | t+1's input is t's output | impossible at batch 1 (prefill only, see open list) |
| (f) A weight prefetch into URAM during B | A's compute is sized to its port rate (NPORT x 64 weights per aclk), so data from a buffer is consumed no faster than from HBM; and 20 MB of free URAM is 26k words = 8.1k core cycles (DERIVED) | zero gain |
| (f) z projection (A, 7,774) under B_JOB | needs a multi-issue sequencer, a region-file arbiter and a late z read (study phase 2); -194k per die (25 x 7,774) | not worth phase 2's size now |
| (d) aclk_a 400 -> 450 | MEASURED -102k per die at 450 (ajob1d vs blanes2), and 450 did not close beside B in SLR0 | reject |
| (d) A width or port count | A sits at 96.4% of its 24-port ceiling; more ports means a new HBM layout and tiles (Oren's width rule) | out of scope |
| (b) B run: NB_ENG 3, bclk 225 | both failed routed timing (2026-11-29_b225-timing.md) | reject on this card |

### 3.6 The strategic lever: tensor parallel across the two dies (candidate a, properly)

The dies cannot overlap in series decode; TP makes both work on every layer. Head-split B and C,
row-split up/gate/qkv, column-split ssm_out/attn_output/ffn_down: two all-reduces of 5,120 bf16 per
layer, 128 per token. Each is ~10 KB at 10.3125 Gb/s ~ 8 us plus latency (DERIVED, link spec), ~1.3
ms per token (ESTIMATE, 10 us each). Per-die work halves (each die still streams its 7 GB, but in
parallel), so pair time ~ (A + B) / 2 x (1 + non-halving fraction) + comm. With levers 1 and 2
in: 12.68M / 2 = 6.34M; at 10-20% non-halving and 1.3-3 ms of comm: **15.7-17.5 tok/s** (ESTIMATE).
Blockers: the reverse lane (carrier caps, Oren's hardware call), link-downs at 7-19/s under
compute (`2026-12-02_jc-lane-linkdown-analysis.md`) hitting 128 blocking exchanges per token, new
program generator and weight packing for both dies, an all-reduce unit. This is subsystem E and the
deployment goal; it needs its own spec. Levers 1-3 carry over to it unchanged.

### 3.7 Strategic: speculative decoding (consult item 8)

A host draft model proposes k tokens; the card verifies them in one pass. If A computed k x vectors
per weight word, A's window (2.66M per die) would be paid once per k tokens while B's run, C and the
vector ops grow with k. ESTIMATE (Fable): ~1.6x at k = 2 and 0.8 acceptance. It needs k-wide A MACs,
a k-token program, B and C over k positions with rollback of B's recurrent state on a rejected
draft, and a host draft model. No reverse lane needed. Not costed further here.

## 4. Ranking (gain per effort and risk)

| rank | lever | pair tok/s alone | cumulative | effort | build risk | oracle |
|---|---|---:|---:|---|---|---|
| 1 | B background movers | 9.86 | 9.86 | medium (study exists; drain on all token-done paths, error path) | medium (SLR0 timing) | gdn ref token 0+1, mutants, K1, ctxtest, breakdown |
| 2 | B adapter wide | 9.37 | 10.69 | low (third use of the pattern) | low-medium | landmarks, levers-off identity, K1 |
| 3 | A y drain under window | 9.04 | 11.16 | low-medium (tile order unknown) | low | tb_llama_top rows, K1 |
| 4 | C adapter wide | 8.91 | 11.45 | low | low-medium (near C's worst core paths) | csweep rows, K1, ctxtest |
| 5 | clk_core 150 | 9.26 | ~+0.4-0.5 | unknown until a timing trial | high | timing first |
| 6 | C slope levers | 0 at pos 0; pos 500 6.68 -> ~7.3 (ESTIMATE: the 9B bench -35% slope applied to 4,380; 14.32M + 2 x 500 x 2,847) | | low RTL, high verification | the FK33 pos-32 hang | ctxtest at 500+, the build 21 hang statistics |
| - | TP | 15.7-17.5 (ESTIMATE) | | very large | hardware-gated | new |

## 5. Recommended plan (after the consult, section 6)

The ranking by tok/s stays as in section 4; the BUILD order groups by risk class, not by subsystem.

1. **Card build N1: levers 2, 3 and 4** (B adapter wide, A's y drain under the window plus the
   shape-check hoist, C adapter wide: changes that move values only in time). Predicted die A
   6,333,783, die B 6,224,558, **9.95 tok/s** (DERIVED: 7,244,487 - 514,000 - 252,304 - 144,400 and
   7,077,838 - 472,880 - 236,000 - 144,400; lever 3's figures are upper bounds, the hoist is not
   counted). Each lever is its own class in the breakdown sweep (B_JOB, A.ctl, C_JOB).
2. **Card build N2: lever 1 alone** (B background movers: the only change with a new error path,
   a drain obligation on every token-done path and a shared-channel argument). Predicted **11.45
   tok/s** at position 0 (DERIVED: -856,621 / -786,627 on N1). A hang on N2 then has one suspect.
3. **In parallel, no Vivado**: root-cause the FK33 position-32 hang (backlog 4: SWEEP_PIPE vs
   SCORE_EARLY) in GHDL, because C's per-position slope dominates at chat context (the N2 card at
   position 500 is 8.17 tok/s, DERIVED: 11,915,092 + 2 x 500 x 4,380); write the TP spec with the
   reverse-lane and lane-error questions for Oren; a `clk_core` timing trial only as part of a C
   array pipelining pass.

## 6. Fable consult and rulings (2026-12-02)

Advice (Fable, summarised):
1. Rank by gain per risk: B adapter wide, C adapter wide, A y drain, then B background movers,
   then C slope levers with a C array pipelining pass, then TP. Reject `clk_core` 150 as a clock
   change: 1.2 ns off route-dominated paths is a C restructure.
2. Do not bundle lever 1 with lever 2. Bench and breakdown attribute cycles, not a silicon hang
   (the pos-32 hang needed 240 runs to pin at p = 0.0069). Build 2+3+4 first, then 1 alone.
3. "Safe by schedule" is a guard that passes for the wrong reason: give the stale-state path a
   refusal and run the wrong-layer mutant before trusting the tag.
4. Lever 3's 252k is an upper bound: a drain hides under job n+1 only when n+1 does not consume
   y(n); derive it from the job dependency census, expect roughly half.
5. Underrated risk: position. C's slope adds 4.38M per token pair at position 500.
6. The host share: the memory note says the UI runs ~3.2 tok/s against 7.95 derived; measure which
   is true before ranking.
7. TP: 128 exchanges per token against 7-19 link-downs per second; the lane's error root cause, not
   only the reverse lane, gates it.
8. Missed levers: speculative decoding (host draft model, k-token verify on the card, ~1.6x at
   k = 2 and 0.8 acceptance, ESTIMATE); hoisting A's shape-check loop (77k) to program load and
   double-buffering the x copy (140k); stating B run's ceiling now.

Rulings:
- **R1 (adopted)**: build order by risk class, section 5. N1 = levers 2+3+4, N2 = lever 1 alone.
- **R2 (adopted)**: lever 1's tag gets a refusal path (a tag mismatch reloads synchronously and sets
  a sticky `B_PREFETCH_MISS` count; the wrong-layer mutant must show the count with values
  unchanged), and the background load yields to `nf_want` at a burst boundary instead of relying
  on the schedule (section 3.1).
- **R3 (partly adopted)**: lever 3 is stated as an upper bound. The dependency argument applies to
  draining under the NEXT job; this spec drains under the job's OWN window as its rows complete,
  which no other job's dependency touches. What bounds it is whether the tiled A finishes rows
  progressively or all at the end (open list); the plan measures the row-completion order in the A
  tile bench before claiming more than the last tile's share.
- **R4 (adopted)**: C's slope promoted to a parallel GHDL track (section 5 item 3).
- **R5 (rejected, with source)**: 3.2 tok/s is a stale memory note from before the host-path work.
  MEASURED since: web UI 6.94 tok/s with `--relay fast`, host share 12.3 ms/token
  (`2026-12-02_jc-host-relay-silicon.md`), 6.97 with `--resend-policy needed`
  (`2026-12-02_jc-lane-linkdown-analysis.md`). The fabric is the bound.
- **R6 (adopted)**: TP is gated on the lane error rate as well as the reverse lane (section 3.6).
- **R7 (partly adopted)**: the shape-check hoist (76,854 per die A, DERIVED) joins lever 3. The x
  copy double buffer is rejected: every real x copy follows the non-A step that produced its source
  (norm, SwiGLU, B, C), so nothing can be copied early, and x-keep jobs already cost 2 cycles (RTL
  read of `rtl/a_io.vhd:191-404`). Speculative decoding is recorded as a strategic lever beside TP
  (section 3.7), but not as "nearly free" in A: A's MACs are sized to one x vector per weight word
  (NPORT x 64 per aclk), so verifying k tokens multiplies A's MAC datapath by k (ESTIMATE).
- **R8 (recorded)**: after N2, B run is the largest non-port block: 45.7k core-equivalent per job
  (73,158 bclk), 16 lanes x 1 engine at 200 MHz, bclk WNS +0.090, SLR0 73.6% CLB. Its next step
  (NB_ENG 3 or bclk 225) failed on area and timing (SLR0 93% CLB at NB_ENG 3); it is a placement
  problem first, not RTL.

## 7. Open, not determined

- C's per-position slope on silicon is two points (DERIVED ~547/job) against 574.40 in GHDL; no
  sweep over positions exists. The UI's average position decides how much of the fabric's
  131.8 ms/token is C (6 ms over the position-0 seam figure, MEASURED vs DERIVED).
- Whether the tiled A completes y rows in order (decides lever 3's shape).
- HBM read latency through the B converters (bounds lever 1's load, irrelevant once hidden).
- Whether a background load measurably slows A's streams (different ports; not measured).
- `clk_core` above 125 MHz: never timed on the composed card.
- Die B's A_lmhead (270k) and the token's first B load are not addressed.
- Prefill: die A can run prompt token t+1 while die B runs t (inputs known); a host/loop change
  that would roughly double prompt rate, not decode tok/s. Not costed here.
- The JC value of B_CONV_LANES (the q-memory word width for lever 2) was not confirmed.

## 8. Measured during implementation (branch n1, 2026-12-02)

Plan `docs/superpowers/plans/2026-12-02-jc-n1-levers.md`, ledger `n1-ledger.md` (worktree root).

**Lever 3's premise (MEASURED, tb_mv4i_tiled probe, `hw/fk33/results/n1_2026-12-02/`)**: in BFP mode
(every region-destined job) 6 of 6 jobs emit their first y beat after the last tile beat (one amax
over all rows in `mv_back`). The drain under A's own window does not exist; it is dropped from N1
(section 6 R3 resolved). Residuals, not built: drain under the emit phase (~42k per die, DERIVED
upper bound) and drain under job n+1 (needs a dependency gate; Fable R3's "about half of 252k").

**Lever 2 as built**: B's qkv writes are 4 elements a cycle (QGW = min(B_CONV_LANES, LANES); the q
memories keep their 4-element word), one region group read every 2 cycles, z a whole group. GHDL
(MEASURED, bench KH2 VH4 DM32): prefetch 74 and drain 18 cycles per job, equal to the model
(QG x SUB + VH + 6; ceil(rows / LANES) + 2), against 401 / 130 narrow. At 27B (DERIVED from the
same formulas): prefetch 1,280 x 2 + 48 + 6 = 2,614 against 16,489, drain 770 against 6,146:
**-19,251 per job** (the spec's -20,560 assumed 8-wide qkv; the difference is 1,280 cycles of qkv
plus constant terms). Die A 25 x 19,251 = 481,275; die B 23 x 19,251 = 442,773.

**Lever 4 as built**: C's qg/kin/vin keep their arrays and read; the write is 8 elements a cycle;
the y buffer is an act_mem_dp of BLK 8. GHDL (MEASURED): prefetch 26 and drain 11 per job equal
to the model (C_GQ + C_GK + 6; ceil(rows / LANES) + 3), against 199 narrow. At 27B (DERIVED):
1,536 + 128 + 6 = 1,670 against 14,343, drain 771 against 6,146: **-18,048 per job**, 144,384 per
die (spec: -18,050).

**Shape-check hoist as built**: the check stays on the job path (Fable Q4); SHAPE_FAST replaces the
multiply-up loop by a bit-serial search (`rtl/shape_search.vhd`, exhaustive bench over n =
0..17,408 at D 48 and 32). Dwell max(NB_R, NB_C) + 2 cycles per job (12 at 27B) against
max(tiles, nblk) + 1. DERIVED from the 27B tensor shapes: die A 77,160 -> 3,672 (-73,488), die B
-74,129.

**Prediction for card N1** (DERIVED, clk_core 125 MHz as in section 5): die A 7,244,487 - 481,275 -
144,384 - 73,488 = **6,545,340**; die B 7,077,838 - 442,773 - 144,384 - 74,129 = **6,416,552**;
pair **9.64 tok/s** (spec 9.95: lever 3's -252k / -236k upper bounds removed, qkv 4-wide -32k per
die, hoist added). Breakdown classes to read on silicon: B_JOB ~86.6k, C_JOB ~87.3k, A.ctl die A
~435k.

Knobs: `JC_BW_LEVERS`, `JC_CW_LEVERS`, `JC_AH_LEVERS` (each needs `JC_NORM_LEVERS=1`); build check
`JCCARD_N1_LEVERS_OK`.
