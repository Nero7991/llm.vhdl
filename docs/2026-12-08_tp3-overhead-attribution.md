# TP phase 3 overhead attribution (offline), 2026-12-08

Question (as asked): TP3 (jccard_tp3h) takes 9.09M clk_core cycles per token per die at position
500; PP N2 (jccard_n2a) took 5.67M per die per token; perfect halving would land near 5.67M.
Where do the other ~3.4M cycles go?

No hardware, no Vivado, no GHDL. Inputs: silicon counter files already on disk, the two
programs rebuilt in memory by `tools/gen_layer_program.build_plan` (worktree
agent-a2d261ae, branch tp3h-diag), and the cycle model of
`docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md` (section 2, appendix A).
Scripts in this directory: `count_steps.py` (step census), `attrib_model.py` (per-class model).

## 0. The answer

**About 2.18M of the 3.4M is not TP overhead. The comparison mixes two positions.** The 5.67M is PP
die A at position ~1. TP's 9.09M is at position 500. PP measured at position 500 is
7,854,876 (die A) + 7,791,163 (die B) = 15,646,039 per token (dies serial). Perfect halving is
therefore **7,823,020** per die. This is MEASURED in `jccard_n2a/ctxtest/n500/input_r1_seam_{A,B}.txt`.

TP3's real overhead at equal position is **+1.26M per die** (4x4c2, 9,087,209, 13.76 tok/s). The
range is +1.09M (best run, r5, 8,909,214) to +1.50M (worst 4x4c control, s7b, 9,319,421). That is
14-16% over perfect halving, and TP3 is 1.72-1.76x PP at position 500.

| piece of 9,087,209 - 5,669,216 = 3,417,993 | cycles | label |
|---|---:|---|
| PP position term, pos 1 -> 500, halved: (15,646,039 - 11,281,820) / 2 | 2,182,110 | MEASURED (n2a seam files), DERIVED |
| PP die A vs the PP per-die mean at pos 1 (5,669,216 vs 5,640,910) | -28,306 | MEASURED |
| real TP overhead at position 500 | 1,264,189 | MEASURED minus DERIVED |

The position term is C's sweep: 8 attention jobs x 500 x 547.5 = 2.19M per PP die. The n2a
slopes are 2,185,660 (A) and 2,178,559 (B), MEASURED. TP halves it, as section 1 shows. It was
counted on only one side of the 3.4M.

## 1. Ranked attribution at position 500, per die: TP3 vs PP N2 total / 2

Step census (DERIVED, build_plan; it matches the dtbl sizes, 133,960 B / 136 = 985):

| | PP die A (b0-32) | PP die B (b33-63 + LM) | PP sum | TP3 die 0 / die 1 |
|---|---:|---:|---:|---:|
| steps | 505 | 489 | 994 | 985 / 986 |
| A jobs | 306 | 293 | 599 | 599 / 600 |
| VEC_NORM / VEC_RES / VEC_SWG | 66 / 66 / 33 | 63 / 62 / 31 | 129 / 128 / 64 | 129 / 128 / 64 |
| B / C jobs | 25 / 8 | 23 / 8 | 48 / 16 | 48 / 16 (half heads) |

**Each TP3 die issues the whole model's program: the same step and job count as BOTH PP dies
together.** Only the per-element part of each step halves. Every per-step and per-job fixed cost
is paid in full on each die. Norm and residual are replicated by design.

Ranked by contribution to the +1.26M (4x4c2):

| # | item | PP total/2 | TP3 per die | TP - PP/2 | label and source |
|---|---|---:|---:|---:|---|
| 1 | **Exchange critical path beyond the residual add.** Includes wire, latency, the serial rxm copy and the link-down tail. | 0 | | **+0.33 to +0.44M** (bounds +0.10 to +0.79M) | ESTIMATE from `s7g/4x4c2_p500.tp3.json` ex_hist (die A: 14,733 <16 us, 49,087 16-64 us, 12 / 98 / 198 in 64 us-1.8 ms over 501 tokens). The bin-midpoint sum is 0.50-0.61M per token, and 128 x 1,317 = 169k of that is VEC_RES3 itself (ex_t runs msg_send -> rx_release at VEC_RES3 done, `rtl/tp_link.vhd:758,1070`). Structural ESTIMATE: 5 serial 256-cycle chunk copies into rxm at 125 MHz = 10.2 us, plus 1.67 us first chunk, plus 1.5 us latency = 1,680 cycles x 128 = 215k. The down tail (198 exchanges of 1-1.8 ms / 501 tokens) is 70-90k. |
| 2 | **Fixed per-job and per-step costs that do not halve** (job count doubled per die). Covers A control (x copy-in, shape check, 129), B sequencer and remainder, C fixed, sequencer issue gaps. | | | **+0.35 to +0.36M** | MEASURED-DERIVED from phase 1. tp1b die B runs n2a die B's blocks split in two halves on one die: no link, no norm replication. It costs +398,885 at pos 500 and +411,734 at pos 1, minus its A-window growth of 59,455, times 32/31. Of this, +107k (A control) and +59k (B seq 1,609 + rem 870 per job) are DERIVED from the spec model. The remaining ~0.19M is unmodelled per-step cost, consistent with the model under-predicting PP by 106k / 181k per die (about 200-370 cycles per step). |
| 3 | **Replicated RMSNorm** (129 per die vs 64.5) | 213,430 | 426,861 | **+213k** | DERIVED: 3,309 cycles per norm (norm wide, spec 2.3) |
| 4 | **Replicated residual add** (VEC_RES3, 128 per die vs 64) | 84,288 | 168,576 | **+84k** | DERIVED at VEC_RES's 1,317. VEC_RES3's own cost is not measured. |
| 5 | A matvec window | 2,754,230 | 2,758,829 | +4.6k | MEASURED: n2a util_token_{A,B} (2,752,929 / 2,755,531), s7g S7_ROW a_job_per_go_A |
| 6 | C position term (16 jobs x 274 vs 8 x 547.5 per position) | 2,190,000 | 2,192,000 | ~0 (open, +/-0.3M) | ESTIMATE: halving with N_KVH 4 -> 2. The sweep is per position per KV head (`rtl/attn_block.vhd` SCORE_EARLY note). |
| 7 | B run, C fixed, SwiGLU, LM head (per-element parts) | 1.21M / 0.70M / 0.28M | halve | 0 | DERIVED (model). Their fixed parts are inside row 2. |
| 8 | Embedding gather (replicated), argmax exchange, END hold | | | <0.01M | ESTIMATE |
| | **attributed** | | | **0.98 to 1.10M** | |
| | **measured overhead** | 7,823,020 | 9,087,209 | **1,264,189** | MEASURED |

Mechanisms, in the question's own terms:

- **Fixed costs that double** because each die runs 64 blocks: row 2, ~0.35M.
- **Replicated work**: rows 3 and 4, ~0.30M.
- **Serialisation**: row 1, ~0.4M. The exchange sits on the critical path with no overlap. The
  next step (norm) needs the summed residual.

## 2. The residual

- **4x4c2 (9,087,209):** 1,264,189 - (0.98 to 1.10M) = **+0.16 to +0.28M unattributed.**
- **Best run (r5, 8,909,214):** -0.02 to +0.10M.
- **Run-to-run spread of the 4x4c control across loads:** 13.41-13.88 tok/s = 0.31M. The residual
  is inside it.
- **Row 1 is the softest number.** It comes from 6 us / 48 us wide histogram bins. Row 6 (C slope
  at half heads) is the most likely place for the residual to hide; see section 4.

## 3. Top three levers on the overhead

Baseline: 9,087,209 cycles = 13.76 tok/s at position 500. Gains are ESTIMATES, each taken alone.

1. **Exchange path: drop the serial rxm copy and pipeline the exchange by chunk.**
   - Let VEC_RES3 read tp_link's pool directly, or give rxm per-lane write banks, so that four
     chunks that commit together do not copy one after another (Fable's option B, deferred in D1;
     at 125 MHz the copy is 1.6x what D1 budgeted at 200 MHz).
   - Send each chunk as the ffn_down / ssm_out y drain produces it, instead of at msg_send.
   - Keep the cleanest lanes first, to cut the 1-1.8 ms down tail.
   - Saves 0.15-0.35M: **+0.23 to +0.56 tok/s (about +0.4 central).**
   - Files: `rtl/tp_card_link.vhd` (copy, gearbox), `rtl/tp_link.vhd` (per-chunk send, release),
     `rtl/llama_top.vhd` (VEC_RES3 rx gating), `rtl/seq_vec_res.vhd`. Host: lane order in
     `hw/jc/host/jc_tp3.py` / jc_loop masks.
2. **Fuse the RMSNorm sum of squares into VEC_RES3's pass** (spec section 7's post-phase-3 lever).
   - VEC_RES3 already reads every residual element. This removes the norm's first pass on both
     dies.
   - Saves about 1,650 x 129 = 0.21M: **+0.33 tok/s.** It helps PP too.
   - Files: `rtl/seq_vec_res.vhd`, `rtl/rmsnorm_rs.vhd` / `rtl/rmsnorm_bf.vhd`,
     `rtl/seq_vec_issue.vhd`, `rtl/llama_top.vhd`, plus a step flag in
     `tools/gen_layer_program.py`.
3. **Cut the doubled per-job and per-step fixed cost.**
   - Fewer A jobs per block: ffn_gate+ffn_up in one job, ssm_beta+ssm_alpha in one, attn_k+attn_v
     in one. That is about 128 fewer jobs and steps per die.
   - More x-keep on column-parallel jobs.
   - Hide the sequencer's step-issue gap by fetching the next descriptor during the current step.
   - Saves 0.12-0.18M of the 0.35M: **+0.19 to +0.29 tok/s.**
   - Caveat: `--qkv-fused` exists, but it changes numerics (one exponent segment, a different
     program). Any fusion must keep per-segment exponents or it breaks the phase 1 bit-exact
     oracle.
   - Files: `tools/gen_layer_program.py`, the TP3 packer (`scratch/tp1/tp3img/pack_tp3.sh` and its
     tools), `rtl/seq_desc_fetch.vhd`, `rtl/seq_opdec.vhd` (MSEG), `rtl/matvec_int4_desc_axi.vhd`.

All three together: about 0.5-0.75M, roughly 14.3-14.9 tok/s at position 500. After that, the TP
token is dominated by work that already halves: A 2.76M, C position 2.19M, B 1.27M, C fixed 0.70M.
All non-A work runs on clk_core at 125 MHz.

## 4. Not determined, and what would settle it

1. **The exchange time itself** (row 1, bounds 0.10-0.79M). ex_hist bins are 4x wide.
   - Settle (next build): add an ex_t sum accumulator and a "VEC_RES3 waiting on rx_valid" cycle
     counter to the counter page (`rtl/tp_link.vhd`, `rtl/llama_top.vhd`).
   - No current-build lane comparison is clean: lane count and link quality are confounded. 1x1 is
     +1.26M over 4x4, almost all of it ch12 downs (s7 1x1_p500: 21,278 exchanges > 64 us).
2. **C's per-position slope at half KV heads** (row 6).
   - Settle with a host-only run on the loaded tp3h: S7 at positions 1 (warm, gos >= 2), 250 and
     500 on one load, then fit the slope. Predicted 16 x 274 = 4,384 cycles per position. A slope
     of about 5,000 would close the residual.
   - The existing p0 rows (gos=1) are first-token cold. The B movers prefetch nothing on the first
     token after reset (`rtl/gdn_job_seq.vhd` header), so they cannot be used for this.
3. **The per-step issue gap** (about 0.19M of row 2 is unmodelled).
   - Settle with no new bitstream: generate a TP3 program with `--pad-norms N` throwaway VEC_NORMs.
     Delta full-token cycles / N gives the per-norm step cost including issue. This stays on
     full-token cycles; the per-step sweeps are invalid under N2.
4. **VEC_RES3's own cycle cost** vs VEC_RES's 1,317 (row 4). Settle with the same pad method, or a
   GHDL run of `tb_seq_vec_res*` at 5,120.
5. **The tp1b die A anomaly.** At pos 500 tp1b die A is +1,248,980 over n2a die A, but die B is
   only +398,885. At pos 1 they agree: +469,163 / +411,734. The split cost here uses die B only.
   - If die A's number is real, row 2 is larger and row 1 smaller.
   - Possibly prefill coupling through the PP tok_loop. Settle with a tp1b output (decode) ctxtest,
     where the dies alternate.
6. **A-window inconsistency.** tp1b's A window grew +59k on die B, but TP3's is only +4.6k over
   PP/2, although both double the job count per die. Not explained; it is small.

## Measured and REJECTED (do not retry)

- **"A matvec does not halve under TP": rejected.** a_job_per_go is 2,758,829 on TP3 vs 2,754,230
  for PP/2 (MEASURED). A halves to within 0.2%.
- **"The 3.4M is TP overhead": rejected.** 2.18M of it is the position-500 vs position-1 mismatch
  (section 0).
- **"The link bandwidth limits tok/s": rejected** at 3x3 and 4x4. Wire time is 3.4 us of a ~24 us
  exchange. tp3h S7 shows no lane count or T_RTO beating the control beyond spread (tp1-ledger
  tp3h S7).

## Traps hit

- **Comparing TP at p500 with PP at p1.** That was the question's framing, and it is worth 2.18M.
  Always take PP at the same position: n2a ctxtest n500 seam files.
- **The S7 p0 rows (gos=1) are first-token cold**, and die B's count includes the START gap
  (3.09M at 4x4 p0). Neither p0 row is a steady-state position-0 figure.
- **ex_t includes VEC_RES3's own execution.** It is not pure wait.
- **The spec model's x-copy and drain terms are A control.** The util counter counts only S_WAIT
  (`rtl/matvec_int4_desc_axi.vhd:369`). Control is not in a_job_per_go.
