# Subsystem A's Per-Job Overhead on the Jungle Cat (F1 wide drain, F2 x keep, F3 wide x copy): Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the final a450 tree on the Jungle Cat card, then cut unit A's per-job control cost (the x copy-in and the y drain, about 3.5M core cycles per die per token, DERIVED) with three levers in one new entity, `rtl/a_io.vhd`, built into one card bitstream and attributed on silicon by four programs.

**Architecture:** `ga_desc`'s copy-in and drain move out of the generated card top into `rtl/a_io.vhd` (R1), which holds the y buffer, an element-wide and a group-wide copy, an element-wide and a group-wide drain, and F2's record of A's activation memory. F1 drains 8 rows per cycle through the region file's group write port; F2 skips a copy the program flags (`FLG_X_KEEP`) when the record confirms it, and raises a sticky seam fault (bit 6) when it cannot; F3 copies 8 elements per cycle through the region file's group read port into a new group write port on the tiled A's `act_mem_dp`, across the block design on four fixed-width nets with `X_PIPE` registers at the engine. Two narrow flags (`FLG_X_NARROW`, `FLG_Y_NARROW`) force the old paths per job, so one bitstream runs the control and every attribution program.

**Tech Stack:** VHDL-2008 (GHDL 1.0.0 mcode for benches, Vivado 2023.2 for synthesis and route), Python 3 (generators, program tools, pytest), Tcl (block design and build scripts), bash (`sim/regress.sh`, `sim/mutate_rows.py`, `sim/mutate_a_drain_wide.sh`, `hw/jc/card/run_card.sh`), `tools/rate/rate.py`.

**Spec:** `docs/superpowers/specs/2026-11-16-a-job-overhead-design.md` (approved by Oren 2026-11-16; his six decisions are appended at its end and bind this plan). Read it in full before any task.

**Inputs read for this plan:** `/mnt/storage/fk33_builds/next_targets_2026-11-16.md`, `docs/debugging/2026-11-15_jc-token-breakdown.md`, `docs/debugging/2026-11-15_a450-silicon.md` sections 8 and 9, `docs/debugging/2026-11-15_a450-card-split-timing.md`, `docs/debugging/2026-11-17_jc-a-sticky-error-after-negative-check.md`, and the previous plan `docs/superpowers/plans/2026-11-12-a450-per-port-tiles.md` (style, constraints, silicon steps).

**How this plan was grounded (2026-11-17).** Every edit below was applied, in task order, to a `git archive` of HEAD `04d25c28` (`/mnt/storage/fk33_builds/scratch/aio_replay2`), every anchor matched exactly once, and every generator check passed on the result. The benches and mutants ran in a second scratch tree carrying the same edits (`/mnt/storage/fk33_builds/scratch/aio_plan_tree`). The verified sources are kept, outside `/tmp`, in `/mnt/storage/fk33_builds/scratch/aio_plan_src/`; each is also printed in full in its task, so the plan does not depend on that directory. MEASURED results from that tree are quoted in each task's "Expected" lines and marked (MEASURED, plan scratch). They are a dry run of the plan, not its gate: every task reruns its own checks in the repo.

## Global Constraints

- No emojis, no em-dashes (code, comments, commit messages, docs).
- Values bit-exact: with every flag and lever, every value A writes to a region equals what today's narrow copy and drain write, and every x A reads equals the source region's first `n_cols` elements. The K1 anchor (last id 8678, `xout_A_k1.txt` and `xout_B_k1.txt` byte-identical to `/mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11`) is the silicon form of this rule.
- Routed WNS only: no timing figure is a result unless the run contains `route_design`. Routed WNS differences under about 0.75 ns are not results (CLAUDE.md).
- Subagents get no hardware access. Ever. No `xsdb`, `hw_server`, `vivado ... program`, `sqrl_bridge`, XVC, CoE (`tools/jc/coe.py`, `coe_load.py`), no broker against the BMC, no real runs of `hw/jc/host/jc_ctxtest.sh`, `jc_bc_lane.sh`, `jc_seam.py`, `run_prompt --jc`, nothing under `/dev/xdma*`, nothing that opens the Jungle Cat JTAG. Put this line in every subagent brief. Vivado in non-hardware modes (synth, route, `report_*`, `open_checkpoint`) is allowed.
- Card builds need Oren's go and run in the main session (`llama-server` must be stopped, which is his call). Steps marked **MAIN SESSION ONLY** are never given to a subagent.
- One Vivado per box, gated on presence by `/proc/PID/exe` (never `pgrep -f`, never `pkill -f`, never a `/proc` loop over `cmdline`). State the memory budget out loud before every Vivado run: resident now (`free -g`, swap in use), the job's peak, what is left. The workstation has 31 GiB and `llama-server` holds about 18 GiB.
- Nothing expensive under `/tmp` (the session scratchpad included); build roots under `/mnt/storage/fk33_builds/<tag>/`. Copy a bitstream and its logs into the repo as soon as its sentinel appears.
- Stage explicit paths only: never `git add -A`, never `git add .`. Never `git stash`. Never push. No Co-Authored-By line. Long messages via `git commit -F <file>`. The main session commits; a subagent commits only its own task's files, by explicit path.
- Never put a shell variable anywhere in a path passed to `rm`; one explicit literal path per `rm -rf`.
- Anchor every sentinel grep (`grep -qE '^SENTINEL'`). Read `OVERALL PASS n` from a gate; `PASS 0` is a vacuous pass (`--only` is a substring, not a regex).
- Never edit `sim/regress.sh` while a gate runs from the same tree.
- Check line 2 of every `.vhd` before editing it: a GENERATED file is changed through its generator and regenerated, never by hand (the table under File Structure names each generator and its GENSTAMP inputs).
- Never write the text `port (` (any case, any spacing) in a comment that sits above an entity's port clause in a file `tools/gen_bd_wrapper.py` parses (`rtl/llama_top.vhd`, therefore `rtl/fk33_llama_top.vhd`, and `hw/fk33/rtl/fk33_engine.vhd`): its `port_clause` regex matches the comment, finds 0 ports, and `gen_fk33_card.py` fails with "--split names port(s) this entity does not have" (MEASURED in the plan scratch tree, 2026-11-17; the comments below are worded around it).
- GHDL 1.0.0 identifiers are case-insensitive and cannot end in `_`; a constant must not shadow a unit (`ns`) or an attribute (`ram_style`). The code below already avoids these.

## Review Focus

The five input classes the spec implies but its own lists do not name, most likely to bite first. Each has its test in the task that owns the code.

1. **A FLG_X_KEEP job right after a job that wrote its own source region (the previous A job's `dst` equals this job's `src`, e.g. two chained projections through the same scratch region).** Expected: the record marks the region dirty at the previous job's drain, so the flagged job copies and raises the fault; the program side never flags it. Test: Task 3 `tb_a_io` job group "self-overwrite" plus mutant M9/M10 (dirty taps) in `sim/mutants/a_io.json`; Task 5 `dprog_mutate` row `x05` ("flag after its source was produced").
2. **A token boundary between two identical A jobs (the last A job of token t and the first of token t+1 read the same region with the same `n_cols`).** Expected: `tok_go` (the sequencer's `go`) clears the record, so the first job of the new token copies; a stale x across a GO would be wrong for every token after the first. Test: Task 3 `tb_a_io` "token boundary" case and mutant M11 (`go` does not clear `valid`); Task 5 `x02` (flag on the token's first A job).
3. **The lm_head windows (15 FLG_TO_SMP jobs, `dst = R_NONE`, 17,376-row strides, the last window short) with F1 and F3 on.** Expected: no drain runs (dst is not a region), `smp_base` advances by each window's rows exactly as before (it now reads the latched `aj_rows`), and the x copy is kept for windows 2..15 (same src, same `n_cols`). Test: Task 3 `tb_a_io` lm_head cases (`n_rows` 17,280 and 6,400, `dst` none); Task 12 silicon K1 with `p3` (the argmax is the sampler's, so a wrong `smp_base` changes the id from 8678).
4. **A wide drain whose `n_rows` is not a multiple of 8 and whose `dst_off` is a multiple of 8, and a misaligned `dst_off` with F1 built.** Expected: the last group writes only its valid lanes (tail mask) and every other location of the destination keeps its old value; a misaligned offset falls back to the narrow drain at run time. Test: Task 3 `tb_a_io` poison check over the whole destination region with `n_rows` 1, 7, 9, 4,097 and `dst_off` 3; mutants M1 (guard) and M3 (tail mask).
5. **A program that flags wrongly on silicon (a host bug, or an old table on a new arena).** Expected: values stay right (A copies anyway), seam FAULTS bit 6 latches until the next `SEQ_RESET`, the host shows `SET  XKEEP_REF`, and the 500-token test's seam dumps would show it. Test: Task 10 builds `t1` (one forbidden flag) and proves C10 refuses it; Task 12 runs `t1` last, requires `K1_ANCHOR_OK` AND `^  SET  XKEEP_REF` on the die, then runs `p3` once more and requires the fault clear.


## Rulings where the RTL or the tools contradicted the spec

Found while grounding the plan in the code as it is at `04d25c28`. Each is a deliberate deviation; the reason is the code.

- **P1. F2's fault is a sticky seam FAULTS bit, not `u_err(U_A)`.** Spec 2.2 says "OR'd into u_err". `u_err(U_A)` aborts the token (`rtl/seq_desc_fetch.vhd:856-860`, ERR_UNIT), which contradicts Oren's decision 3 ("the RTL copies anyway and raises a fault bit; values stay correct"). So `a_io.f_xkeep_ref` reaches a new card output `err_xkeep_ref`, the seam's `f_xkeep_ref` input and FAULTS bit 6 (`rtl/fk33_seam.vhd` A_FAULTS 0x68, `hw/fk33/host/fk33ctl.py` SEAM_FAULT, `server/fk33_seam.h` FK33_FAULT_XKEEP_REF). It is sticky and cleared by `seq_rst` (the host's `--seq-reset`), so it never needs a reconfiguration (contrast `docs/debugging/2026-11-17_jc-a-sticky-error-after-negative-check.md`).
- **P2. The y buffer (`ybw`) moves into `a_io`** with the drain that reads it: one memory, one entity, one write index (`a_y_addr / A_ROWS_IF`, the 2026-09-16 root cause preserved), `ram_style block`. `ga_desc` drives `yw_*` combinationally from `a_y_*` so a beat lands on the cycle it arrives, as before.
- **P3. Mutants use `sim/mutate_rows.py` JSON tables, not a new `sim/mutate_a_io.sh`.** The harness gains an optional per-row `kill_re`: a kill by anything other than the named oracle is `KILLED_ELSEWHERE`, which a row expecting `KILLED` does not accept (the spec's "must die on an oracle, not on a range error"). Attribution controls are three more tables, the same mutations with one lever's bench generic false, every row expected `PASS`.
- **P4. Spec M5 (`wgmux` A arm) is a row of `sim/mutate_a_drain_wide.sh`**, because `wgmux` lives in `rtl/llama_top.vhd` and only `tb_llama_top` with `A_DRAIN_WIDE` reaches it; `tb_a_io` has no `wgmux`. MEASURED (plan scratch): `M10_wgmux_arm` is `KILLED(ABORT)` by `greq`'s group-WRITE ownership assertion, not by the value gate, and `M10_wgmux_arm_N` (narrow) `SURVIVED` as it must. So a second row `M10b` makes the same mutation with that assertion removed: `KILLED` by the landmark value gate (`EXP_X0 => -32000` against the pinned -16364). Both rows are kept.
- **P5. Spec M7 (`cm_rega` keeps `v_reg_a`) is not reachable by any GHDL bench**: `cm_rega` is in the generated card top, whose value path has no bench (spec 5.2 says so). In `tb_a_io` M7 is `a_io`'s own region select forced to 0 (`gr_reg`), killed by the x oracle. The card-top mux itself is covered by silicon K1 with `p3` only, which is stated as such in Task 12.
- **P6. Program flags are explicit options, not "default on for JC".** `gen_layer_program.py --x-keep` and `--a-narrow {none,x,y,xy}`; without them the output is byte-identical to today's (MEASURED: `PROGSET_BASE` equal to `jc_nopad_2026-11-16` on both dies). The flags live in D header word 0 bits 15:8 only (`FLG_X_KEEP` 16, `FLG_Y_NARROW` 32, `FLG_X_NARROW` 64); the A arena and the release table are untouched, so the resident side images serve every variant.
- **P7. The program check is C10, not C9.** `tools/dprog_oracle.py` already has C1 to C9 (C9 is `check_against_packed`). C10 reads the flag constants from `rtl/llama_map_pkg.vhd`, never from the generator. The full oracle needs a whole-model manifest, which exists only for the 9B (`qwen35-9b-mv4i-qkvpad`); for the JC's split 27B manifests C10 runs alone (`--xkeep-only`). MEASURED (plan scratch): 9B token with `--x-keep`, `505 steps, 6428 checks, 0 FAIL` (6,246 without the flag, so C10 added 182 checks, one per flagged job).
- **P8. The card levers are one environment switch per generator.** `hw/fk33/gen_fk33_card.py` reads `FK33_A_LEVERS` (unset or `1`; stamped in GENSTAMP) and adds `A_DRAIN_WIDE`, `A_X_KEEP`, `A_X_WIDE => true` to the wrapper's generic list. `hw/jc/card/gen_jc_card.py` reads `JC_A_LEVERS` (needs `JC_A_TILED=1`), sets `FK33_A_LEVERS=1` through `jc_card_env()` and sets and reads back `CONFIG.A_X_WIDE` on the engine. Pinning the generics in `JC_CARD_ENV` instead would make the committed (untiled) `jc_card_bd.tcl` render unbuildable, since `A_X_WIDE` needs the tiled A.
- **P9. The x group nets are a table of their own, `CARD_SEAM_XG`, wired only in the one-clock A seam** (the FK33 card and the JC). `fk33_eng_cdc` has no such pins; under `FK33_ENG_SPLIT_CLK` the engine's four inputs go on a `fk33_uncon_optional` list that the FK33_UNCONNECTED check skips (their VHDL defaults hold them inert).
- **P10. `A_X_PIPE` is a card-top generic (default 1) that must equal the engine's `X_PIPE` (default 1).** Neither is set in the BD; a pytest pins the two defaults equal. `a_io` raises `x_done` X_PIPE cycles after its last group write (bench `XPIPE` 0, 1, 2 all MEASURED passing).
- **P11. T1 rates `rtl/a_io_ooc.vhd`**, a wrapper with scalar generics only around `a_io`, the card's `region_mem` (27B sizes, `HOST_WINDOW false`) and `act_mem_dp` with the X_PIPE stages: the rating flow passes generics as strings and cannot pass `region_mem`'s `integer_vector` SZ. Two rows, levers on and off, from the same tree.
- **P12. T2 is one arm, a pass/fail, not a comparison.** Spec 6 asks for `aclk_a` WNS "no worse than the same design with A_X_WIDE false". A routed difference under 0.75 ns is not a result (CLAUDE.md), so that comparison cannot fail meaningfully; the gate is `A450RUN_PASS` with the stub loading x through the group port (`XG => true`), and the final-tree run `a450_hbm_fix_r1` (+0.036 ns, `8bf64dfa`) is quoted beside it as context, labelled as a different tree.
- **P13. T0 reads Task 2's routed checkpoint, not `jccard_a450s1c`'s**: Task 2's tree is the one F1 to F3 build on. It runs in Task 2's `llama-server`-down window, right after the build, so it costs no second stop.
- **P14. `a_io`'s cycle contract, as MEASURED, differs from the spec's sentinel by one cycle in places.** Counted from the edge that samples `x_go`/`d_go` to the edge that raises `x_done`/`d_done`, both counted: narrow copy `n_cols + 3`, wide copy `ceil(n_cols/8) + 3 + X_PIPE`, skip `2`, narrow drain `n_rows`, wide drain `ceil(n_rows/8) + 1`. The bench pins these. Against today's `ga_desc` this adds about 2 cycles per A job plus 1 per draining job (the go/done handshakes): +918 (die A) and +888 (die B) per token, DERIVED (the "P0 overhead" in the prediction table).
- **P15. `rtl/a_io.vhd` joins the card source lists in Task 4**, in both `hw/fk33/gen_pcieep.py` CARD_SRCS (regenerating `hw/fk33/build_fk33_pcieep.tcl`) and `hw/jc/card/build_card.tcl` CARD_2008 (hand-kept in step). Without it `gen_pcieep.py` refuses: "a_io (from fk33_llama_top.vhd) ... declared by NO listed source" (MEASURED, plan scratch).
- **P16. `ga_desc`'s text moves into `tools/cardtop/ga_desc.vhd.in`** before it is edited. Today it is one 22,326-byte Python string literal on one line of `tools/gen_cardtop.py` (`D12_GA_NEW`), which cannot be reviewed as VHDL. The move is byte-identical (MEASURED: `rtl/fk33_llama_top.vhd` unchanged after regenerating). `gen_jc_card.py` regenerates from a `git archive` of HEAD, so the `.in` file must be committed before any JC render.
- **P17. Ratings.** `rate.py status --check` already reports stale rows on this branch; this plan does not refresh them. Editing `rtl/act_mem_dp.vhd` re-keys every rating whose GHDL closure contains it (the a450 rows); they are left stale and named in Task 9's record.
- **P18. If Task 2's card build still misses `aclk_a`**, the plan stops at Task 2 and the choice goes to Oren (AskUserQuestion, MAIN SESSION): rebuild at a tighter over-constraint (2.10 ns) in a new root, or build F1 to F3 on `1d662c24` (the silicon image's tree, which closed at +0.008). Nothing after Task 2's silicon gate starts until one tree has closed and passed K1.

## Predicted cycles per token (DERIVED; the silicon gate compares against these)

From the pad-free programs' own step lists (`gen_layer_program.py --json`) under P14's cycle model, `X_PIPE` 1. Baseline is MEASURED on `jccard_a450s1` with the pad-free die-B program (`/mnt/storage/fk33_builds/jc_nopad_2026-11-16/token_cycles.txt`); Task 2 re-measures it on the closed final tree, and Task 12 predicts from Task 2's number, not from this one.

| | die A | die B | pair | pair tok/s at 125 MHz |
|---|---|---|---|---|
| A jobs / draining / flagged keep | 306 / 306 / 174 | 301 / 286 / 176 | | |
| baseline (MEASURED, jc_nopad) | 22,912,371 | 21,692,149 | 44,604,520 | 2.802 |
| P0 overhead (p0: all narrow, no keep) | +918 | +888 | | |
| F1 (p1) | -1,761,538 | -1,653,870 | | |
| F2 (p2, after F1) | -891,054 | -901,296 | | |
| F3 (p3, after F2) | -975,612 | -920,963 | | |
| all, p3 | 19,285,085 | 18,216,908 | 37,501,993 | 3.333 |

Arithmetic: F1 = sum over draining jobs of `n_rows - (ceil(n_rows/8) + 1)`; F2 = sum over flagged jobs of `(n_cols + 3) - 2`; F3 = sum over copied (unflagged) jobs of `(n_cols + 3) - (ceil(n_cols/8) + 3 + 1)`. Pair tok/s = 125e6 / (A + B). The script is Task 12 Step 3's.


## Memory budget (quote these, not older figures)

| Job | Peak | Where | Notes |
|---|---|---|---|
| GHDL `tb_a_io` | under 1 GB (ESTIMATE) | either box | 14 s as a gate row (MEASURED, plan scratch) |
| `sim/mutate_rows.py` on the four `a_io` tables | under 1 GB per row (ESTIMATE), rows serial | either box | 31 rows, about 10 to 15 min |
| GHDL `tb_matvec_fk33_desc_tiled_xg` | 1.25 GB (MEASURED for its parent row `tb_matvec_fk33_desc_tiled`) | workstation | about 44 min quiet |
| `sim/mutate_a_drain_wide.sh` rows | `tb_llama_top`, about 1 to 2 GB (ESTIMATE) | either box | M10, M10_N, M10b: about 25 min (MEASURED, plan scratch) |
| Full GHDL gate `--jobs 1` | 2.13 GiB (MEASURED) | workstation or BC-250 | hours |
| `sim/elab_check_run.sh` rows (`synth_design -rtl`) | under the harness's 11G cap | one Vivado lane | the card-top rows are the long ones |
| Vivado `a_io_ooc` OOC route (T1) | ESTIMATE 4 GB, run with `--mem 6G` | workstation with `llama-server` up | |
| Vivado `open_checkpoint` of a routed card (T0) | ESTIMATE 12 to 16 GB | workstation, in Task 2's window with `llama-server` stopped | cap it at 20G |
| a450 gate `run_a450.sh` (T2) | about 22 GB (MemoryHigh 24G; refuses below cap + 2 GiB available) | workstation, `llama-server` stopped (Oren's call) | 2 to 3 h |
| JC card build `run_card.sh` | about 47 GB including swap (MemoryHigh 24G, swap guard 30 GiB, MEASURED shape) | workstation alone, `llama-server` stopped (Oren's call) | 2.5 to 3.5 h; refuses if a Vivado or `llama-server` runs |

The BC-250 is a second lane for GHDL only in this plan (15.2 GB, fish shell, sync first with `bash ~/GitHub/DevOps/bc250-sync-llama-vhdl.sh`); none of this plan's Vivado jobs fits it except T1.

## File Structure

| File | Kind | Responsibility | Task |
|---|---|---|---|
| `hw/jc/card/build_card.tcl` | hand-written | `-overconstrain` (aclk_a setup uncertainty, released before the checkpoint); `rtl/a_io.vhd` in CARD_2008 | 1, 4 |
| `hw/jc/card/run_card.sh` | hand-written | `--overconstrain-ns`; `JC_A_LEVERS` (echo, refusal, provenance, `FK33_A_LEVERS` into gen_fk33_card) | 1, 8 |
| `hw/jc/card/test_run_card.py` | test | the two options above | 1, 8 |
| `rtl/a_io.vhd` | new | x copy-in (narrow, wide, skip), y buffer and drain (narrow, wide), F2's record and fault | 3 |
| `rtl/act_mem_dp.vhd` | hand-written | generic `GL`, the group write port `gwe/gaddr/gdata/gbe` | 3 |
| `sim/tb_a_io.vhd` | new bench | a_io + real region_mem + real act_mem_dp; x, y, fault, cycle oracles | 3 |
| `sim/mutants/a_io.json`, `a_io_attr_f1.json`, `a_io_attr_f2.json`, `a_io_attr_f3.json` | new | mutants M1-M4, M6-M14 (+M8n) and their attribution controls | 3 |
| `sim/mutate_rows.py` | hand-written | per-row `kill_re` (`KILLED_ELSEWHERE`) | 3 |
| `tools/cardtop/ga_desc.vhd.in` | new (moved text) | `ga_desc`, the card's A binding, read verbatim by gen_cardtop | 4, 6, 7 |
| `tools/gen_cardtop.py` | generator | reads the `.in` file; new generics `A_X_KEEP`, `A_X_PIPE`; ports `err_xkeep_ref`, `a_x_g*`; `cm_rega` mux | 4, 6, 7 |
| `rtl/fk33_llama_top.vhd` | GENERATED | regenerated by `tools/gen_cardtop.py` | 4, 6, 7 |
| `hw/fk33/gen_pcieep.py` | generator | `a_io.vhd` in CARD_SRCS; `CARD_SEAM_XG`; seam pin `f_xkeep_ref`; `fk33_uncon_optional` | 4, 8 |
| `hw/fk33/build_fk33_pcieep.tcl`, `hw/fk33/fk33_pcieep.xdc` | GENERATED | regenerated by `hw/fk33/gen_pcieep.py` | 4, 8 |
| `rtl/llama_map_pkg.vhd`, `rtl/seq_desc_fetch.vhd` | hand-written | FLG constants; the fetch's field comment | 5 |
| `tools/gen_layer_program.py`, `tools/dprog_oracle.py`, `tools/dprog_mutate.py` | hand-written | `--x-keep`, `--a-narrow`; C10; C10's mutation rows | 5 |
| `rtl/fk33_seam.vhd`, `hw/fk33/host/fk33ctl.py`, `server/fk33_seam.h` | hand-written | FAULTS bit 6 | 8 |
| `hw/fk33/gen_fk33_card.py` | generator | `FK33_A_LEVERS` | 8 |
| `hw/fk33/rtl/fk33_card.vhd` | GENERATED | regenerated by `hw/fk33/gen_fk33_card.py` (ports grow in 6 and 7, GENSTAMP row in 8) | 6, 7, 8 |
| `rtl/llama_top.vhd` | hand-written (feeds gen_cardtop) | `A_X_WIDE`; `ar_*` as the group READ port's third client (`rgmux`, `greq`) | 7 |
| `rtl/mv4i_tcore.vhd`, `rtl/mv4i_tiled.vhd`, `rtl/matvec_int4_desc_axi.vhd` | hand-written | the x group port down to `act_mem_dp`; `A_X_WIDE`, `XW_NEEDS` | 7 |
| `hw/fk33/gen_fk33_engine.py` | generator | `A_X_WIDE`, `X_PIPE`, ports `d_x_g*`, the X_PIPE stages | 7 |
| `hw/fk33/rtl/fk33_engine.vhd` | GENERATED | regenerated by `hw/fk33/gen_fk33_engine.py` | 7 |
| `sim/tb_matvec_fk33_desc.vhd`, `sim/tb_matvec_fk33_desc_tiled_xg.vhd`, `sim/regress.sh` | bench | `XG` generic; the new gate row | 7 |
| `sim/tb_fk33_cardtop_adesc.vhd` | bench | driven-ness of `a_x_g*`, `err_xkeep_ref` with the levers built | 7 |
| `sim/mutate_a_drain_wide.sh` | harness | rows `M10_wgmux_arm` (trio) and `M10b` | 7 |
| `hw/jc/card/gen_jc_card.py`, `hw/jc/card/test_gen_jc_card.py` | generator, test | `JC_A_LEVERS`, `jc_card_env()`, `CONFIG.A_X_WIDE` | 8 |
| `hw/jc/card/jc_card_bd.tcl`, `jc_card.xdc`, `jc_card_top.vhd`, `hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd` | GENERATED | regenerated by `hw/jc/card/gen_jc_card.py` (scratch path, from committed HEAD) | 8 |
| `rtl/a_io_ooc.vhd`, `hw/targets/blocks.json`, `hw/targets/ratings/vu35p_jc_2l85/a_io_*.json` | new, rating | T1 | 9 |
| `rtl/a450_stub_seq.vhd`, `hw/jc/a450/gen_a450_hbm_top.py`, `hw/jc/a450/a450_hbm_top.vhd` | hand-written, generator, GENERATED | T2: the gate loads x through the group port | 9 |
| `sim/elab_check_run.sh` | harness | rows `a_xw`, `a_xw_untiled` (must fail), `d_aio` | 9 |
| `hw/jc/host/jc_ajob_progset.sh` | new, host only | the silicon program set and its checks | 10 |
| `hw/jc/card/results/jccard_a450s3_<date>/`, `hw/jc/card/results/jccard_ajob1_<date>/` | results | bitstreams and reports | 2, 11 |
| `docs/debugging/2026-11-15_a450-silicon.md` (section 10, appended), `docs/debugging/<date>_jc-a-job-overhead-silicon.md` | records | Task 2's and Task 12's records | 2, 12 |

### Generated files: generator, inputs, and how to regenerate (line 2 of each says GENERATED)

| File | Generator | Out-of-band inputs (GENSTAMP) | Regenerate with | Gate row / check |
|---|---|---|---|---|
| `rtl/fk33_llama_top.vhd` | `tools/gen_cardtop.py` from `rtl/llama_top.vhd` and (after Task 4) `tools/cardtop/ga_desc.vhd.in` | none (reads no environment) | `python3 tools/gen_cardtop.py` | `sim:cardtop` (`--check --bench`) |
| `hw/fk33/rtl/fk33_engine.vhd` | `hw/fk33/gen_fk33_engine.py` | none (constants at the top of the script) | `python3 hw/fk33/gen_fk33_engine.py` | `--check` |
| `hw/fk33/rtl/fk33_card.vhd`, `fk33_bc_grant.vhd` | `hw/fk33/gen_fk33_card.py` via `tools/gen_bd_wrapper.py` | `FK33_MODEL`, `FK33_A_ROWS_IF`, `FK33_C_KV_BLOCK`, `FK33_C_MAXPOS`, and after Task 8 `FK33_A_LEVERS`; the committed file has all unset (the FK33 9B card) | `python3 hw/fk33/gen_fk33_card.py` with every `FK33_*` unset | `sim:fk33card` (`--check`) |
| `hw/fk33/build_fk33_pcieep.tcl`, `hw/fk33/fk33_pcieep.xdc` | `hw/fk33/gen_pcieep.py` | `FK33_CARD=1 FK33_CB_STYLE=distributed FK33_ENG_CORE_MHZ=75`, the other seven `FK33_*` unset | `env -u FK33_ENG -u FK33_MODEL FK33_CARD=1 FK33_CB_STYLE=distributed FK33_ENG_CORE_MHZ=75 python3 hw/fk33/gen_pcieep.py` | `python3 hw/fk33/gen_pcieep.py --check` (`PCIEEP_CHECK: PASS`) |
| `hw/jc/card/jc_card_bd.tcl`, `jc_card.xdc`, `jc_card_top.vhd`, `hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd` | `hw/jc/card/gen_jc_card.py` (imports gen_pcieep; renders `fk33_card.vhd` under `JC_CARD_ENV` in a scratch `git archive` of HEAD) | `JC_A_CLK_SPLIT`, `JC_A_TILED`, `JC_CLK_CORE_MHZ`, `JC_LINK_RATE`, `JC_LINK_REFCLK`, and after Task 8 `JC_A_LEVERS`; committed with all unset | commit the generator and its inputs first, then `python3 hw/jc/card/gen_jc_card.py` with every `JC_*` and `FK33_*` unset | `python3 hw/jc/card/gen_jc_card.py --check` (`JCCARD_CHECK: PASS`) |
| `hw/jc/a450/a450_hbm_top.vhd` | `hw/jc/a450/gen_a450_hbm_top.py` | none | `python3 hw/jc/a450/gen_a450_hbm_top.py` | `--check` (`GEN_A450_TOP_CHECK OK`) |

Every other `.vhd` this plan touches was checked at line 2 and is hand-written: `rtl/llama_top.vhd` (but it is a generator INPUT: edit it, then regenerate `rtl/fk33_llama_top.vhd`), `rtl/llama_map_pkg.vhd`, `rtl/seq_desc_fetch.vhd`, `rtl/act_mem_dp.vhd`, `rtl/mv4i_tcore.vhd`, `rtl/mv4i_tiled.vhd`, `rtl/matvec_int4_desc_axi.vhd`, `rtl/region_mem.vhd` (read only), `rtl/fk33_seam.vhd`, `rtl/a450_stub_seq.vhd`.

## Task order and why

Task 1 and 2 close the final a450 tree on the card first (Oren's decision 1); nothing after Task 2 starts until a tree has closed and passed K1 (P18). Tasks 3 to 8 are code with GHDL and Python gates and can run as subagent tasks in order (each depends on the previous one's anchors: the scripts below were replayed in exactly this order). Task 9 is the Vivado pre-build gates (T1 subagent-able; T2 needs Oren's go). Task 10 is host-only and may run in parallel with 6 to 9 once Task 5 has landed. Tasks 11 and 12 are MAIN SESSION ONLY.

---

### Task 1: The a450 gate's aclk_a over-constraint on the card build

The gate (`hw/jc/a450/build_a450.tcl:34-96`, `run_a450.sh`) times `aclk_a -> aclk_a` setup paths at a tighter period during place and route by adding setup uncertainty; run `a450_hbm_7b_r5` met 2.15 ns at +0.010 (+0.082 at 2.222, DERIVED). The card build has no such option, and the final tree (`8bf64dfa`, `jccard_a450s2`) missed `aclk_a` by -0.210 ns. This task gives the card build the same option, applied on the clock `a450_cdc` returns, and RELEASED before the routed checkpoint so every report, `JCCARD_WNS` and the bitstream are timed at the real 2.222 ns. A subagent may do this task (no Vivado is run).

**Files:**
- Modify: `hw/jc/card/build_card.tcl` (argv parse after the `-impl` parse; the `a450_cdc` call in the split branch; the split-off branch; before `write_checkpoint -force $bd/jc_card_routed.dcp`)
- Modify: `hw/jc/card/run_card.sh` (usage, defaults, option parse, validation, echo, PROVENANCE, Vivado tclargs)
- Test: `hw/jc/card/test_run_card.py` (three new tests)

**Interfaces:**
- Consumes: `a450_cdc` in `build_card.tcl` returns `[list $cc $ca]` (core clock, aclk_a clock objects); `jcc_fail`; the existing `-nonce` tclarg.
- Produces: `run_card.sh --overconstrain-ns <ns>` (requires `JC_A_CLK_SPLIT=1`; numeric `N.N`); `build_card.tcl -overconstrain <none|ns>`; log lines `^JCCARD_OVERCONSTRAIN ns=`, `^JCCARD_OVERCONSTRAIN_ARG`, `^JCCARD_OVERCONSTRAIN aclk_a ...`, `^JCCARD_OVERCONSTRAIN_RELEASED aclk_a slack <a> ... <b> ...`; PROVENANCE `overconstrain_ns=`. Task 2 and Task 11 use them.

- [ ] **Step 1: Save the edit script**

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_oc_t1.py` (create the directory):

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 1: the a450 gate's aclk_a setup over-constraint, on the card build.
Run from the repo root."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("hw/jc/card/build_card.tcl", [
    ("argv", """set impl      [expr {$impl_idx >= 0 ? [lindex $argv [expr {$impl_idx + 1}]] : "default"}]
""", """set impl      [expr {$impl_idx >= 0 ? [lindex $argv [expr {$impl_idx + 1}]] : "default"}]
# aclk_a setup over-constraint from run_card.sh --overconstrain-ns (plan 2026-11-17-a-job-
# overhead Task 1; the a450 gate's option, hw/jc/a450/build_a450.tcl): `none` or a period
# in ns.  Placement and routing see aclk_a's setup paths at that period (added setup
# uncertainty on aclk_a -> aclk_a); it is RELEASED before the routed checkpoint, so every
# report, the JCCARD_WNS gate and the bitstream are timed at the real period.
set oc_idx    [lsearch -exact $argv -overconstrain]
set ocns      [expr {$oc_idx >= 0 ? [lindex $argv [expr {$oc_idx + 1}]] : "none"}]
"""),
    ("validate", """puts "JCCARD_IMPL $impl"
""", """puts "JCCARD_IMPL $impl"
if {$ocns ne "none" && (![string is double -strict $ocns] || $ocns <= 0)} {
  jcc_fail "-overconstrain '$ocns' is not none or a positive period in ns"
}
puts "JCCARD_OVERCONSTRAIN_ARG $ocns"
"""),
    ("cdc capture", """    a450_cdc "*/eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C" \\
             "*/eng/inst/eng/g_tiled.dut/g_split.u/fast/dist/s_start_reg/C"
    set ::a450_split 1""", """    lassign [a450_cdc "*/eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C" \\
             "*/eng/inst/eng/g_tiled.dut/g_split.u/fast/dist/s_start_reg/C"] ::a450_cc ::a450_ca
    set ::a450_split 1
    # the over-constraint, as the gate applies it (build_a450.tcl): extra setup
    # uncertainty on aclk_a -> aclk_a only; the CDC bounds keep the real period
    if {$ocns ne "none"} {
      set oc_p [get_property PERIOD $::a450_ca]
      set ::jcc_oc_extra [expr {$oc_p - $ocns}]
      if {$::jcc_oc_extra <= 0} { error "-overconstrain $ocns is not below the aclk_a period $oc_p" }
      set ::jcc_oc_clk [get_property NAME $::a450_ca]
      set_clock_uncertainty -setup $::jcc_oc_extra -from $::a450_ca -to $::a450_ca
      puts "JCCARD_OVERCONSTRAIN aclk_a $::jcc_oc_clk period $oc_p timed at $ocns: setup uncertainty +$::jcc_oc_extra (place and route only)"
    }"""),
    ("split off refuses", """  } else {
    puts "JCCARD_A450_SPLIT off"
  }""", """  } else {
    puts "JCCARD_A450_SPLIT off"
    if {$ocns ne "none"} { error "-overconstrain $ocns needs the a450 split (aclk_a); this BD has none" }
  }"""),
    ("release", """write_checkpoint -force $bd/jc_card_routed.dcp
""", """# release the over-constraint (Task 1): the checkpoint, every report, JCCARD_WNS and the
# bitstream are timed at the real aclk_a period.  Refused unless the worst aclk_a ->
# aclk_a setup slack moves by exactly the uncertainty removed, which is the proof it was
# in force through place and route.
if {[info exists ::jcc_oc_clk]} {
  set oc_c [get_clocks $::jcc_oc_clk]
  set oc_w0 [get_property SLACK [get_timing_paths -setup -from $oc_c -to $oc_c -max_paths 1 -nworst 1]]
  set_clock_uncertainty -setup 0 -from $oc_c -to $oc_c
  set oc_w1 [get_property SLACK [get_timing_paths -setup -from $oc_c -to $oc_c -max_paths 1 -nworst 1]]
  puts "JCCARD_OVERCONSTRAIN_RELEASED aclk_a slack $oc_w0 at the over-constraint, $oc_w1 at the real period (removed $::jcc_oc_extra)"
  if {$oc_w0 eq "" || $oc_w1 eq "" || abs(($oc_w1 - $oc_w0) - $::jcc_oc_extra) > 0.002} {
    jcc_fail "over-constraint release: aclk_a slack moved [expr {$oc_w1 - $oc_w0}], expected $::jcc_oc_extra"
  }
}
write_checkpoint -force $bd/jc_card_routed.dcp
"""),
])

edit("hw/jc/card/run_card.sh", [
    ("usage", """[--clk-mhz N] [--impl default|congestion|explore] <root> [part] [allow_neg]\"""",
     """[--clk-mhz N] [--impl default|congestion|explore] [--overconstrain-ns NS] <root> [part] [allow_neg]\""""),
    ("default", """IMPL=
IMPL_DIRECTIVES_EXPLORE=""", """IMPL=
# aclk_a setup over-constraint (plan 2026-11-17-a-job-overhead Task 1): place and route
# time aclk_a at this period (e.g. 2.15 ns, the a450 gate's run a450_hbm_7b_r5); released
# before the checkpoint, the reports, JCCARD_WNS and the bitstream.  Split builds only.
OC=none
IMPL_DIRECTIVES_EXPLORE="""),
    ("parse", """    --impl) IMPL=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;
""", """    --impl) IMPL=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;
    --overconstrain-ns) OC=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;
"""),
    ("check", """IMPL=${IMPL:-default}
""", """IMPL=${IMPL:-default}
if [ "$OC" != none ]; then
  echo "$OC" | grep -qE '^[0-9]+\\.[0-9]+$' \\
    || { echo "JCCARD_FAIL --overconstrain-ns takes a period in ns, e.g. 2.15"; exit 2; }
  [ "${JC_A_CLK_SPLIT:-0}" = 1 ] \\
    || { echo "JCCARD_FAIL --overconstrain-ns needs JC_A_CLK_SPLIT=1 (it constrains aclk_a)"; exit 2; }
fi
"""),
    ("echo", """echo "JCCARD_IMPL_DIRECTIVES impl=$IMPL $IMPL_DIRECTIVES"
""", """echo "JCCARD_IMPL_DIRECTIVES impl=$IMPL $IMPL_DIRECTIVES"
echo "JCCARD_OVERCONSTRAIN ns=$OC"
"""),
    ("provenance", """    echo "impl_directives=$IMPL_DIRECTIVES"
""", """    echo "impl_directives=$IMPL_DIRECTIVES"
    echo "overconstrain_ns=$OC"
"""),
    ("tclargs", """VIVADO_ARGS+=(-nonce "$NONCE")
""", """VIVADO_ARGS+=(-nonce "$NONCE")
VIVADO_ARGS+=(-overconstrain "$OC")
"""),
])

edit("hw/jc/card/test_run_card.py", [
    ("tests", """def test_split_refuses_any_other_impl_and_split_off_keeps_default(tmp_path):""",
     '''# ---- plan 2026-11-17 Task 1: the aclk_a over-constraint on the card --------------------
def test_overconstrain_reaches_tclargs_and_defaults_to_none(tmp_path):
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    r = _dry_env(str(tmp_path / "a"), split, flags=("--overconstrain-ns", "2.15"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-impl explore -nonce \\S+ -overconstrain 2\\.15\\b", r.stdout), r.stdout
    assert re.search(r"^JCCARD_OVERCONSTRAIN ns=2\\.15$", r.stdout, re.M), r.stdout
    r = _dry_env(str(tmp_path / "b"), split)
    assert r.returncode == 0 and re.search(r"-nonce \\S+ -overconstrain none\\b", r.stdout), r.stdout
    assert 'echo "overconstrain_ns=$OC"' in _run_card_text()


def test_overconstrain_refuses_a_non_number_and_a_split_off_build(tmp_path):
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    r = _dry_env(str(tmp_path / "a"), split, flags=("--overconstrain-ns", "fast"))
    assert r.returncode != 0 and "JCCARD_FAIL --overconstrain-ns takes a period" in r.stdout
    r = _dry_env(str(tmp_path / "b"), {"JC_A_TILED": "1"}, flags=("--overconstrain-ns", "2.15"))
    assert r.returncode != 0 and "needs JC_A_CLK_SPLIT=1" in r.stdout


def test_build_card_applies_the_overconstraint_like_the_gate_and_releases_it():
    t = _build_card_text()
    # parsed and validated
    assert re.search(r"lsearch -exact \\$argv -overconstrain", t)
    assert 'puts "JCCARD_OVERCONSTRAIN_ARG $ocns"' in t
    # applied exactly as hw/jc/a450/build_a450.tcl applies it, on the clock a450_cdc returns
    assert "lassign [a450_cdc " in t and "::a450_ca" in t
    assert "set_clock_uncertainty -setup $::jcc_oc_extra -from $::a450_ca -to $::a450_ca" in t
    g = open(os.path.join(REPO, "hw", "jc", "a450", "build_a450.tcl")).read()
    assert "set_clock_uncertainty -setup $extra -from $ca -to $ca" in g
    # released BEFORE the routed checkpoint, the reports, JCCARD_WNS and the bitstream,
    # and the release is refused unless the slack moved by the amount removed
    rel = t.index("set_clock_uncertainty -setup 0 -from $oc_c -to $oc_c")
    assert rel < t.index("write_checkpoint -force $bd/jc_card_routed.dcp")
    assert rel < t.index('puts "JCCARD_WNS $wns"') < t.index("write_bitstream -force")
    assert rel > t.index("route_design -directive AggressiveExplore")
    assert "abs(($oc_w1 - $oc_w0) - $::jcc_oc_extra) > 0.002" in t
    # a split-off BD refuses the option rather than ignoring it
    assert re.search(r'puts "JCCARD_A450_SPLIT off"\\s*\\n\\s*if \\{\\$ocns ne "none"\\} \\{ error', t)


def test_split_refuses_any_other_impl_and_split_off_keeps_default(tmp_path):'''),
])
print("EDIT_OC_T1 OK")
```

- [ ] **Step 2: Teeth first: the new tests fail on today's scripts**

```bash
mkdir -p /mnt/storage/fk33_builds/scratch/ajo/t1_teeth
git archive HEAD | tar -x -C /mnt/storage/fk33_builds/scratch/ajo/t1_teeth
cd /mnt/storage/fk33_builds/scratch/ajo/t1_teeth
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_oc_t1.py
git -C /home/orencollaco/GitHub/llama.vhdl show HEAD:hw/jc/card/build_card.tcl > hw/jc/card/build_card.tcl
git -C /home/orencollaco/GitHub/llama.vhdl show HEAD:hw/jc/card/run_card.sh > hw/jc/card/run_card.sh
python3 -m pytest hw/jc/card/test_run_card.py -q -k overconstrain 2>&1 | tail -3
cd /home/orencollaco/GitHub/llama.vhdl
```
Expected: `3 failed` (the tests exist, the code they test does not). A pass here means the tests cannot see the change: stop.

- [ ] **Step 3: Apply to the repo**

Run: `python3 /mnt/storage/fk33_builds/scratch/ajo/edit_oc_t1.py`
Expected: `EDIT_OC_T1 OK`.

- [ ] **Step 4: Run the card-build tests**

Run: `python3 -m pytest hw/jc/card/test_run_card.py -q 2>&1 | tail -2`
Expected: all pass, 3 more than before (MEASURED, plan scratch: `70 passed`).

Then the dry run, which prints the Vivado command line without starting anything:
```bash
JC_A_TILED=1 JC_A_CLK_SPLIT=1 bash hw/jc/card/run_card.sh --dry-run --allow-scratch-root \
  --clk-mhz 125 --impl explore --overconstrain-ns 2.15 /mnt/storage/fk33_builds/scratch/ajo/t1_dry \
  2>&1 | grep -E '^JCCARD_OVERCONSTRAIN|-overconstrain'
```
Expected: `JCCARD_OVERCONSTRAIN ns=2.15` and a command line ending `... -nonce <n> -overconstrain 2.15`.

- [ ] **Step 5: Commit**

```bash
git add hw/jc/card/build_card.tcl hw/jc/card/run_card.sh hw/jc/card/test_run_card.py
git commit -m "jc card: aclk_a setup over-constraint (run_card --overconstrain-ns), released before the routed checkpoint"
```

---
### Task 2: Close the final a450 tree on the card; silicon baseline (MAIN SESSION ONLY, needs Oren's go)

Builds HEAD (which carries `8bf64dfa`'s final tree: the restored job-cycle counter, the live `hbm_aresetn`, the start-path readback) with the split on and `aclk_a` over-constrained to 2.15 ns, then re-measures the pad-free baseline on silicon. The build, T0 and every silicon step run in the main session. Ask Oren for the go with AskUserQuestion (options "Stop llama-server and build" / "Hold"); `llama-server` stopped is his call.

**Files:**
- Create (results): `hw/jc/card/results/jccard_a450s3_<YYYY-MM-DD>/`
- Modify: `docs/debugging/2026-11-15_a450-silicon.md` (append a dated section 10; never rewrite 8 or 9)

**Interfaces:**
- Consumes: Task 1's option and log lines; runbook `docs/superpowers/plans/2026-10-09-jc-silicon-runbook.md` sections 1 to 3; `/mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/env.sh`; the pad-free programs `/mnt/storage/fk33_builds/jc_nopad_2026-11-16/card{0,1}/token.{dtbl,rel,arena}`.
- Produces: the closed bitstream `/mnt/storage/fk33_builds/jccard_a450s3/results/jc_card.bit`; `T2BASE_A` and `T2BASE_B` (die seam cycles, MEASURED) that Task 12 predicts from; `/mnt/storage/fk33_builds/jccard_a450s3/t0_paths.txt` (T0).

- [ ] **Step 1: State the budget and check the lane**

```bash
free -g | head -3
for p in /proc/[0-9]*; do
  e=$(readlink $p/exe 2>/dev/null) || continue
  case "$e" in */unwrapped/lnx64.o/vivado*) echo "VIVADO_PRESENT ${p#/proc/}";; esac
done
```
Say it out loud: resident now, swap in use, the build's peak (about 47 GB including swap: MemoryHigh 24G plus swap, guard 30 GiB), what is left. Expected: no `VIVADO_PRESENT` line and `llama-server` stopped (run_card.sh refuses otherwise).

- [ ] **Step 2: Dry run**

```bash
JC_LINK_REFCLK=gtg JC_LINK_RATE=10.3125 JC_A_TILED=1 JC_A_CLK_SPLIT=1 \
  bash hw/jc/card/run_card.sh --dry-run --clk-mhz 125 --impl explore --overconstrain-ns 2.15 \
  /mnt/storage/fk33_builds/jccard_a450s3 2>&1 | tee /mnt/storage/fk33_builds/jccard_a450s3.dry.out \
  | grep -E '^JCCARD_(A_ENV|LINK_ENV|OVERCONSTRAIN|IMPL_DIRECTIVES|MEMORY_BUDGET)'
```
Expected: `JCCARD_A_ENV JC_A_TILED=1 JC_A_CLK_SPLIT=1`, `JCCARD_OVERCONSTRAIN ns=2.15`, `impl=explore`.

- [ ] **Step 3: The build**

```bash
JC_LINK_REFCLK=gtg JC_LINK_RATE=10.3125 JC_A_TILED=1 JC_A_CLK_SPLIT=1 \
  bash hw/jc/card/run_card.sh --clk-mhz 125 --impl explore --overconstrain-ns 2.15 \
  /mnt/storage/fk33_builds/jccard_a450s3 2>&1 | tee /mnt/storage/fk33_builds/jccard_a450s3.run.out
B=/mnt/storage/fk33_builds/jccard_a450s3/build.log
grep -E '^JCCARD_(DONE|FAIL)' $B | tail -1
grep -E '^JCCARD_(OVERCONSTRAIN|OVERCONSTRAIN_RELEASED|A450_SPLIT|A450_PBLOCKS|LINK_CDC_UNEXPECTED|GT_LOC|WNS|WHS)|^ECOA_DONE|^A450CDC' $B
```
Expected: `^JCCARD_DONE`; `JCCARD_OVERCONSTRAIN aclk_a ... timed at 2.15: setup uncertainty +0.072...`; `JCCARD_OVERCONSTRAIN_RELEASED aclk_a slack <s> at the over-constraint, <s + 0.072> at the real period`; `JCCARD_WNS` >= 0; `JCCARD_WHS` >= 0; `JCCARD_A450_SPLIT on`; `JCCARD_A450_PBLOCKS ... failures 0`; `ECOA_DONE commons=1`; `JCCARD_GT_LOC GTYE4_CHANNEL_X0Y0`; `JCCARD_LINK_CDC_UNEXPECTED 0`.

If the build ends `JCCARD_FAIL timing`: write `docs/debugging/<date>_jccard-a450s3-timing.md` (the worst 20 aclk_a paths from `results/timing_summary.rpt`, the pblock line, the over-constraint lines), then ask Oren (ruling P18) and stop this plan until he answers.

- [ ] **Step 4: Copy the bitstream and reports into the repo, as soon as `JCCARD_DONE` appears**

```bash
S=/mnt/storage/fk33_builds/jccard_a450s3
D=hw/jc/card/results/jccard_a450s3_$(date +%F)
mkdir -p $D
cp $S/results/jc_card.bit $S/results/jc_card.ltx $S/PROVENANCE.txt $S/results/route_status.rpt \
   $S/results/utilization.rpt $S/results/clock_interaction.rpt $S/results/cdc_summary.rpt \
   $S/results/exceptions.rpt $D/
gzip -c $S/results/timing_summary.rpt > $D/timing_summary.rpt.gz
gzip -c $S/build.log > $D/build.log.gz
(cd $D && sha256sum jc_card.bit > BITSTREAM.sha256)
```

- [ ] **Step 5: T0, the baseline report of the paths F1 and F3 widen (same window, llama-server still stopped)**

Save as `/mnt/storage/fk33_builds/jccard_a450s3/t0.tcl`:
```tcl
# T0 (plan 2026-11-17-a-job-overhead, spec 6): how far the nets F1 and F3 widen travel
# today, on the closed final tree.  A record, not a gate; a pattern that matches nothing
# prints T0_NOMATCH and is recorded as such.
open_checkpoint /mnt/storage/fk33_builds/jccard_a450s3/proj/jc_card_routed.dcp
set out [open /mnt/storage/fk33_builds/jccard_a450s3/t0_paths.txt w]
foreach {tag kind pat} {
  xw_data   cell "*ga_desc*xw_data_reg*"
  uw_data   cell "*ga_desc*uw_data*"
  aw_data   cell "*ga_desc*aw_data_reg*"
  a_x_wdata net  "*card*a_x_wdata*"
  d_x_wdata net  "*eng*d_x_wdata*"
  rm_wdata  cell "*u_reg*w_data*"
} {
  if {$kind eq "cell"} {
    set o [get_cells -hier -quiet -filter "NAME =~ $pat"]
    set p [get_timing_paths -quiet -setup -from $o -max_paths 1 -nworst 1]
  } else {
    set o [get_nets -hier -quiet -filter "NAME =~ $pat"]
    set p [get_timing_paths -quiet -setup -through $o -max_paths 1 -nworst 1]
  }
  if {[llength $o] == 0 || [llength $p] == 0} {
    puts $out "T0_NOMATCH $tag $pat objects [llength $o]"; continue
  }
  puts $out [format "T0_PATH %s objects %d slack %s datapath %s levels %s from %s to %s" $tag \
    [llength $o] [get_property SLACK $p] [get_property DATAPATH_DELAY $p] \
    [get_property LOGIC_LEVELS $p] [get_property STARTPOINT_PIN $p] [get_property ENDPOINT_PIN $p]]
}
close $out
puts "T0_DONE"
```
Run it capped (ESTIMATE 12 to 16 GB; one Vivado):
```bash
cd /mnt/storage/fk33_builds/jccard_a450s3
systemd-run --user --scope -p MemoryHigh=20G vivado -mode batch -nojournal -log t0.log -source t0.tcl
grep -E '^T0_DONE' t0.log && cat t0_paths.txt
```
Expected: `T0_DONE`; one `T0_PATH` or `T0_NOMATCH` line per tag. Copy `t0_paths.txt` into the results directory. A `T0_NOMATCH` is recorded as such (the generate labels may differ in the netlist); fix a pattern only by reading `get_cells -hier -filter {NAME =~ *ga_desc*}` in the same session.

- [ ] **Step 6: Program, load, K1 anchor with the pad-free programs (MAIN SESSION ONLY)**

Set the runbook's variables (`source /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/env.sh`; runbook section 1) and check its section 2 preconditions. Then:
```bash
W=/mnt/storage/fk33_builds/jccard_a450s3/silicon
mkdir -p $W
BIT=/mnt/storage/fk33_builds/jccard_a450s3/results/jc_card.bit
sqrl_bridge C$BMC $BIT,$BIT skip 2>&1 | tee $W/load.log
```
Then runbook 3.2 and 3.3 with the pad-free programs: `cp -a /mnt/storage/fk33_builds/jc_nopad_2026-11-16/card0 $W/card0` and the same for `card1` (token tables, arena and side images), load the side and weight images one die at a time, broker not running (gate: `JCVERIFY_PASS 7170 pieces, 0 bad` on A, `6750 pieces, 0 bad` on B, `3 pieces, 0 bad` per side image), then 3.4 (broker; `LANE_OK`, `FWD_OK`) and 3.5 (seam ID and CAPS on both dies, `err=0`). Then the GDN re-zero and K1:
```bash
MAN0=/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json
MAN1=/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc/manifest.json
export JC_SOCK=$SOCK JC_BC=$BC JC_BMC=$BMC JC_BCW=$BCW \
  JC_BC_MAN0='~/jc_models/qwen38-27b-card0-b0-32-ownpc/manifest.json' \
  JC_BC_MAN1='~/jc_models/qwen38-27b-card1-b33-63-ownpc/manifest.json'
bash $REPO/hw/jc/host/jc_bc_lane.sh rezero > $W/rezero_k1.log 2>&1
RB=(--seq-reset --v2 --dtbl $W/card0/token.dtbl --rel $W/card0/token.rel
    --dtbl2 $W/card1/token.dtbl --rel2 $W/card1/token.rel
    --manifest $MAN0 --manifest2 $MAN1 --qtk $QTK --mv4i $EMB)
for d in A B; do python3 $REPO/hw/jc/host/jc_seam.py util-clear --sock $SOCK --die $d; done
$REPO/server/run_prompt --jc $SOCK --jc-die A --jc-die2 B "${RB[@]}" \
  --prompt /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/prompt_k1.txt --max-new 1 --stop -1 \
  --ids-out $W/k1.ids --dump-xout $W/xout_A_k1.txt --dump-xout2 $W/xout_B_k1.txt > $W/k1.out 2> $W/k1.err
tail -1 $W/k1.ids
cmp $W/xout_A_k1.txt /mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11/xout_A_k1.txt && \
cmp $W/xout_B_k1.txt /mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11/xout_B_k1.txt && echo K1_ANCHOR_OK
```
Expected: last id `8678` and `K1_ANCHOR_OK`. A difference stops the plan: the final tree changed a value.

- [ ] **Step 7: The baseline cycles (MAIN SESSION ONLY)**

Right after Step 6:
```bash
for d in A B; do
  python3 $REPO/hw/jc/host/jc_seam.py util --sock $SOCK --die $d > $W/util_$d.txt 2>&1
  c=$(grep -oE 'seam_cycles_last_go [0-9]+' $W/util_$d.txt | head -1 | awk '{print $2}')
  echo "T2BASE die $d seam_cycles_last_go ${c:-UNREADABLE}"
done | tee $W/token_cycles.txt
```
Expected: two `T2BASE` lines. ESTIMATE: within about 2k of `jc_nopad`'s 22,912,371 (A) and 21,692,149 (B); the final tree's changes are off A's issue path, so a larger move is a finding to record, not a stop. These two numbers are `T2BASE_A` and `T2BASE_B` for Task 12.

- [ ] **Step 8: The 500-token context test (MAIN SESSION ONLY)**

```bash
C=/mnt/storage/fk33_builds/jccard_a450s3/ctxtest; mkdir -p $C
export JC_RUN0=$W/card0 JC_RUN1=$W/card1 JC_MAN0=$MAN0 JC_MAN1=$MAN1 \
  JC_LOOP_ARGS="--resend-max 1000" JC_QTK=$QTK JC_EMBED=$EMB
JC_LOOP=1 bash $REPO/hw/jc/host/jc_ctxtest.sh pair   $C/n500  500 > $C/ctx_pair.log 2>&1
JC_LOOP=1 bash $REPO/hw/jc/host/jc_ctxtest.sh single $C/n500s 500 > $C/ctx_single.log 2>&1
grep -E '^CTXTEST_(PASS|FAIL)' $C/ctx_pair.log $C/ctx_single.log
for t in input output; do
  cmp $C/n500/${t}_r1.ids  /mnt/storage/fk33_builds/jccard_a450s1c/ctxtest/n500/${t}_r1.ids  && echo "IDS_SAME n500 $t"
  cmp $C/n500s/${t}_r1.ids /mnt/storage/fk33_builds/jccard_a450s1c/ctxtest/n500s/${t}_r1.ids && echo "IDS_SAME n500s $t"
done
```
Expected: `CTXTEST_PASS` pair and single, four `IDS_SAME`. (The die B pad-free program is value-neutral, MEASURED by `jc_nopad`'s K1; this is its first 500-token run on a clean die: the earlier attempt was refused by a sticky A error left by a negative control, `docs/debugging/2026-11-17_jc-a-sticky-error-after-negative-check.md`.)

- [ ] **Step 9: Record and commit**

Append `## 10. Addendum <date>: the final a450 tree closes on the card (aclk_a over-constrained to 2.15 ns)` to `docs/debugging/2026-11-15_a450-silicon.md`: question, answer, the raw `JCCARD_*` lines, the release line, `T0_*` lines, the K1 and `T2BASE` lines, the `CTXTEST`/`IDS_SAME` lines, and anything REJECTED. Then:
```bash
D=hw/jc/card/results/jccard_a450s3_<the date of Step 3>
cp $W/token_cycles.txt $W/k1.ids /mnt/storage/fk33_builds/jccard_a450s3/t0_paths.txt $D/
git add $D/jc_card.bit $D/jc_card.ltx $D/PROVENANCE.txt $D/route_status.rpt $D/utilization.rpt \
        $D/clock_interaction.rpt $D/cdc_summary.rpt $D/exceptions.rpt $D/timing_summary.rpt.gz \
        $D/build.log.gz $D/BITSTREAM.sha256 $D/token_cycles.txt $D/k1.ids $D/t0_paths.txt \
        docs/debugging/2026-11-15_a450-silicon.md
git commit -m "a450: final tree closes on the card at aclk_a over-constrained 2.15 ns; K1 8678, pad-free baseline <A>/<B>"
```
Fill in the date and the two numbers before committing.

---

### Task 3: `rtl/a_io.vhd`, the activation memory's group write, the bench and its mutants

The new entity, benched alone against the real region file and the real activation memory. It is not yet instantiated anywhere (Task 4 does that), so this task cannot change any existing row. A subagent may do this task.

**Files:**
- Create: `rtl/a_io.vhd`
- Modify: `rtl/act_mem_dp.vhd` (whole file below; adds generic `GL`, ports `gwe/gaddr/gdata/gbe` with defaults, `CHK_GL`, the group write, a same-cycle assertion)
- Create: `sim/tb_a_io.vhd` (a gate row as soon as it exists: `sim/regress.sh` discovers `sim/tb_*.vhd`)
- Create: `sim/mutants/a_io.json`, `sim/mutants/a_io_attr_f1.json`, `sim/mutants/a_io_attr_f2.json`, `sim/mutants/a_io_attr_f3.json`
- Modify: `sim/mutate_rows.py:60` (the verdict line)

**Interfaces:**
- Consumes: `rtl/region_mem.vhd` (ports `el_*`, `r_*`/`x_rdata`, `w_*`, `hr_*`; generic `SZ : integer_vector`), `rtl/llama_map_pkg.vhd` (`mk_shape`, `region_sizes`, `region_max`), `rtl/model_cfg_pkg.vhd` (`QWEN38_27B`).
- Produces (Tasks 4 to 9 rely on these exact names):
  - `entity a_io` generics `NREGION, REGMAX, LANES, MANT_W, GA_W, ROWS_IF, MAXROWS, MAXCOLS : positive; A_DRAIN_WIDE, A_X_KEEP, A_X_WIDE : boolean := false; X_PIPE : natural := 1`.
  - ports `clk, rst, tok_go`; job `j_src, j_dst : natural range 0 to 255`, `j_off, j_rows, j_cols : natural range 0 to 65535`, `j_xkeep, j_ynarrow, j_xnarrow : std_logic`; handshakes `x_go`/`x_done`, `d_go`/`d_done` (one-cycle pulses); y buffer write `yw_we`, `yw_word : natural range 0 to (MAXROWS+ROWS_IF-1)/ROWS_IF-1`, `yw_data(ROWS_IF*MANT_W-1:0)`; region file element read `er_en, er_reg, er_addr : natural`, `el_rdata : signed(MANT_W-1:0)`; element write `ew_en, ew_reg, ew_addr, ew_data`; group read `gr_en, gr_reg : unsigned(7:0), gr_addr : unsigned(GA_W-1:0)`, `x_rdata(LANES*MANT_W-1:0)`; group write `gw_we, gw_reg, gw_addr, gw_be(LANES-1:0), gw_data`; F2 taps `t_el_we, t_el_wreg : natural range 0 to NREGION-1, t_g_we, t_g_wreg : unsigned(7:0)`; activation memory element write `xw_we, xw_addr(15:0), xw_data(15:0)` and group write `xg_we, xg_addr(15:0), xg_data(LANES*MANT_W-1:0), xg_be(LANES-1:0)`; fault `f_xkeep_ref` (sticky) and `fault_clr`.
  - Cycle contract (P14): narrow copy `n_cols+3`, wide copy `ceil(n_cols/8)+3+X_PIPE`, skip 2, narrow drain `n_rows`, wide drain `ceil(n_rows/8)+1`; `x_done` on the edge the activation memory samples the last write.
  - `act_mem_dp` generic `GL : positive := 8`; ports `gwe : in std_logic := '0'; gaddr : in std_logic_vector(15 downto 0); gdata : in std_logic_vector(GL*W-1 downto 0); gbe : in std_logic_vector(GL-1 downto 0)` (all defaulted): group `g` writes elements `g*GL .. g*GL+GL-1`, lane `l` iff `gbe(l)`, same clock as the element write, never in the same cycle (asserted).
  - `sim/mutate_rows.py` row field `kill_re` (regex); verdict `KILLED_ELSEWHERE`.

- [ ] **Step 1: Write the bench**

Create `sim/tb_a_io.vhd`:

```vhdl
-- sim/tb_a_io.vhd -- rtl/a_io.vhd against a REAL rtl/region_mem.vhd and rtl/act_mem_dp.vhd
-- at the 27B card's geometry (plan docs/superpowers/plans/2026-11-17-a-job-overhead.md,
-- spec section 5.1).
--
-- THE ORACLES, none computed from a run of the DUT:
--   x      at the edge x_done is first seen, every write of this copy has been sampled by
--          the activation memory (a landed-write count), and act_mem element c equals
--          region src element c for every c < n_cols (read back through act_mem's own read
--          port and region_mem's host window).  Sees a stale x whatever the flag and the
--          record did.
--   y      after the drain, region dst equals the bench's own model of the whole region:
--          rows off..off+rows-1 hold the y beats the bench wrote, every other element
--          still holds what the bench last put there (poison prefill or a host write).
--   fault  f_xkeep_ref is set exactly when the bench flagged a job its own model of the
--          rule does not allow (and A_X_KEEP is on).
--   cycles AIO_CYCLES <case> copy <c> drain <d> against the contract's formulas.
-- Every failure prints `AIO_FAIL <oracle> ...` (note), so a mutation run can tell an
-- oracle kill from a range error (sim/mutate_rows.py `kill_re`).
--
-- Generics select the DUT's levers; the defaults are the card's.  The attribution
-- controls of sim/mutants/a_io_attr*.json run the same mutations with a lever off.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;

entity tb_a_io is
  generic(
    WIDE  : boolean := true;    -- A_DRAIN_WIDE
    KEEP  : boolean := true;    -- A_X_KEEP
    XWIDE : boolean := true;    -- A_X_WIDE
    XPIPE : natural := 1        -- X_PIPE: register stages the card puts on the group port
  );
end entity;

architecture sim of tb_a_io is
  constant SH      : shape_t        := mk_shape(QWEN38_27B, 1);
  constant SZ      : integer_vector := region_sizes(SH);
  constant NREG    : positive := SZ'length;
  constant RMAX    : positive := region_max(SH);
  constant LANES   : positive := 8;
  constant MANT_W  : positive := 16;
  constant GA_W    : positive := 12;
  constant ROWS_IF : positive := 48;
  constant YWORDS  : positive := (RMAX + ROWS_IF - 1) / ROWS_IF;
  constant NONE    : natural  := 255;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal done_sim : boolean := false;

  -- DUT
  signal tok_go, x_go, d_go, x_done, d_done : std_logic := '0';
  signal j_src, j_dst : natural range 0 to 255 := 0;
  signal j_off, j_rows, j_cols : natural range 0 to 65535 := 0;
  signal j_xkeep, j_ynar, j_xnar : std_logic := '0';
  signal yw_we : std_logic := '0';
  signal yw_word : natural range 0 to YWORDS-1 := 0;
  signal yw_data : std_logic_vector(ROWS_IF*MANT_W-1 downto 0) := (others => '0');
  signal er_en, ew_en, gr_en, gw_we, xw_we, xg_we : std_logic;
  signal er_reg, er_addr, ew_reg, ew_addr : natural;
  signal ew_data : signed(MANT_W-1 downto 0);
  signal gr_reg, gw_reg : unsigned(7 downto 0);
  signal gr_addr, gw_addr : unsigned(GA_W-1 downto 0);
  signal gw_be, xg_be : std_logic_vector(LANES-1 downto 0);
  signal gw_data, xg_data : std_logic_vector(LANES*MANT_W-1 downto 0);
  signal xw_addr, xw_data, xg_addr : std_logic_vector(15 downto 0);
  signal f_xkeep_ref : std_logic;
  signal fault_clr : std_logic := '0';

  -- region file, as region_mem sees it (the muxes below are the top's elmux/wgmux)
  signal el_ren, el_we, w_we, r_en : std_logic := '0';
  signal el_reg, el_wreg : natural range 0 to NREG-1 := 0;
  signal el_addr, el_waddr : natural range 0 to RMAX-1 := 0;
  signal el_rdata, el_wdata, hr_data : signed(MANT_W-1 downto 0);
  signal r_rega, w_regd : unsigned(7 downto 0) := (others => '0');
  signal r_addr, w_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal x_rdata, e_rdata, w_data : std_logic_vector(LANES*MANT_W-1 downto 0);
  signal w_be : std_logic_vector(LANES-1 downto 0);
  signal hr_reg : natural range 0 to NREG-1 := 0;
  signal hr_addr : natural range 0 to RMAX-1 := 0;
  -- the bench's own writers: a host element write (priority, as elmux gives hw_we) and a
  -- group write (never while the DUT drains)
  signal bw_we, bg_we : std_logic := '0';
  signal bw_reg : natural range 0 to NREG-1 := 0;
  signal bw_addr : natural range 0 to RMAX-1 := 0;
  signal bw_data : signed(MANT_W-1 downto 0) := (others => '0');
  signal bg_reg : unsigned(7 downto 0) := (others => '0');
  signal bg_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal bg_be : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal bg_data : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');

  -- activation memory: the DUT's element write or the bench's "host x load", and the
  -- group write through XPIPE register stages (the card's engine boundary)
  type gp_t is record
    we : std_logic; a : std_logic_vector(15 downto 0);
    d : std_logic_vector(LANES*MANT_W-1 downto 0); be : std_logic_vector(LANES-1 downto 0);
  end record;
  type gpa_t is array (0 to XPIPE) of gp_t;
  signal gp : gpa_t := (others => ('0', (others => '0'), (others => '0'), (others => '0')));
  signal bx_we : std_logic := '0';
  signal bx_addr, bx_data : std_logic_vector(15 downto 0) := (others => '0');
  signal am_we : std_logic;
  signal am_waddr, am_wdata : std_logic_vector(15 downto 0);
  signal am_rb : std_logic_vector(9 downto 0) := (others => '0');
  signal am_rd : std_logic_vector(32*16-1 downto 0);
  signal nland : natural := 0;
begin
  clk <= not clk after 5 ns when not done_sim else '0';

  dut : entity work.a_io
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, ROWS_IF => ROWS_IF, MAXROWS => RMAX, MAXCOLS => RMAX,
                A_DRAIN_WIDE => WIDE, A_X_KEEP => KEEP, A_X_WIDE => XWIDE, X_PIPE => XPIPE)
    port map(clk => clk, rst => rst, tok_go => tok_go,
             j_src => j_src, j_dst => j_dst, j_off => j_off, j_rows => j_rows,
             j_cols => j_cols, j_xkeep => j_xkeep, j_ynarrow => j_ynar, j_xnarrow => j_xnar,
             x_go => x_go, x_done => x_done, d_go => d_go, d_done => d_done,
             yw_we => yw_we, yw_word => yw_word, yw_data => yw_data,
             er_en => er_en, er_reg => er_reg, er_addr => er_addr, el_rdata => el_rdata,
             ew_en => ew_en, ew_reg => ew_reg, ew_addr => ew_addr, ew_data => ew_data,
             gr_en => gr_en, gr_reg => gr_reg, gr_addr => gr_addr, x_rdata => x_rdata,
             gw_we => gw_we, gw_reg => gw_reg, gw_addr => gw_addr, gw_be => gw_be,
             gw_data => gw_data,
             t_el_we => el_we, t_el_wreg => el_wreg, t_g_we => w_we, t_g_wreg => w_regd,
             xw_we => xw_we, xw_addr => xw_addr, xw_data => xw_data,
             xg_we => xg_we, xg_addr => xg_addr, xg_data => xg_data, xg_be => xg_be,
             f_xkeep_ref => f_xkeep_ref, fault_clr => fault_clr);

  -- the top's muxes, as the card wires them
  el_ren  <= er_en;
  el_reg  <= er_reg when er_en = '1' else 0;
  el_addr <= er_addr when er_en = '1' else 0;
  el_we    <= '1' when bw_we = '1' else ew_en;
  el_wreg  <= bw_reg when bw_we = '1' else (ew_reg mod NREG);
  el_waddr <= bw_addr when bw_we = '1' else (ew_addr mod RMAX);
  el_wdata <= bw_data when bw_we = '1' else ew_data;
  w_we   <= '1' when bg_we = '1' else gw_we;
  w_regd <= bg_reg when bg_we = '1' else gw_reg;
  w_addr <= bg_addr when bg_we = '1' else gw_addr;
  w_be   <= bg_be when bg_we = '1' else gw_be;
  w_data <= bg_data when bg_we = '1' else gw_data;
  r_en <= gr_en; r_rega <= gr_reg; r_addr <= gr_addr;

  rm : entity work.region_mem
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, SZ => SZ, HOST_WINDOW => true)
    port map(clk => clk,
             el_ren => el_ren, el_reg => el_reg, el_addr => el_addr, el_rdata => el_rdata,
             el_we => el_we, el_wreg => el_wreg, el_waddr => el_waddr, el_wdata => el_wdata,
             r_en => r_en, r_rega => r_rega, r_regb => (others => '0'), r_addr => r_addr,
             x_rdata => x_rdata, e_rdata => e_rdata,
             w_we => w_we, w_regd => w_regd, w_addr => w_addr, w_be => w_be, w_data => w_data,
             hr_reg => hr_reg, hr_addr => hr_addr, hr_data => hr_data);

  gp(0) <= (xg_we, xg_addr, xg_data, xg_be);
  gpipe : for i in 1 to XPIPE generate
    process(clk) begin
      if rising_edge(clk) then gp(i) <= gp(i-1); end if;
    end process;
  end generate;
  am_we    <= '1' when bx_we = '1' else xw_we;
  am_waddr <= bx_addr when bx_we = '1' else xw_addr;
  am_wdata <= bx_data when bx_we = '1' else xw_data;

  am : entity work.act_mem_dp
    generic map(ELEMS => RMAX, BLK => 32, W => 16, GL => LANES)
    port map(wclk => clk, we => am_we, waddr => am_waddr(14 downto 0), wdata => am_wdata,
             gwe => gp(XPIPE).we, gaddr => gp(XPIPE).a, gdata => gp(XPIPE).d,
             gbe => gp(XPIPE).be,
             rclk => clk, rbaddr => am_rb, rdata => am_rd);

  -- writes sampled by the activation memory, counted at the edge that samples them
  landed : process(clk) is
  begin
    if rising_edge(clk) then
      if (am_we = '1' and bx_we = '0') or gp(XPIPE).we = '1' then
        nland <= nland + 1;
      end if;
    end if;
  end process;

  drive : process is
    type rmod_t is array (0 to NREG-1) of integer_vector(0 to RMAX-1);
    variable mdl : rmod_t;
    type ymod_t is array (0 to YWORDS-1) of std_logic_vector(ROWS_IF*MANT_W-1 downto 0);
    variable ym : ymod_t;
    -- the bench's own model of F2's rule
    variable b_valid : boolean := false;
    variable b_src, b_cols : natural := 0;
    variable b_dirty : std_logic_vector(NREG-1 downto 0) := (others => '1');
    variable s1, s2 : positive := 7;
    variable checks, fails : natural := 0;
    variable cs : natural := 0;

    impure function rnd(n : positive) return natural is
      variable u : real;
    begin
      uniform(s1, s2, u);
      return natural(floor(u * real(n))) mod n;
    end function;

    procedure fail(tag, msg : string) is
    begin
      fails := fails + 1;
      report "AIO_FAIL " & tag & " case " & integer'image(cs) & ": " & msg severity note;
    end procedure;

    procedure tick is
    begin
      wait until rising_edge(clk);
    end procedure;

    impure function region_at(r, a : natural) return integer is
    begin
      return mdl(r)(a);
    end function;

    -- the host window is combinational in region_mem.  1 ps, not delta cycles: a whole
    -- region read at one instant would exceed GHDL's per-instant delta limit.
    procedure hread(r, a : natural; v : out integer) is
    begin
      hr_reg <= r; hr_addr <= a;
      wait for 1 ps;
      v := to_integer(hr_data);
    end procedure;

    procedure host_el(r, a : natural; v : integer) is
    begin
      bw_we <= '1'; bw_reg <= r; bw_addr <= a; bw_data <= to_signed(v, MANT_W);
      tick; bw_we <= '0';
      mdl(r)(a) := v;
      b_dirty(r) := '1';
    end procedure;

    procedure host_grp(r, g : natural; be : std_logic_vector(LANES-1 downto 0); base : integer) is
      variable d : std_logic_vector(LANES*MANT_W-1 downto 0);
    begin
      for i in 0 to LANES-1 loop
        d((i+1)*MANT_W-1 downto i*MANT_W) := std_logic_vector(to_signed(base + i, MANT_W));
      end loop;
      bg_we <= '1'; bg_reg <= to_unsigned(r, 8); bg_addr <= to_unsigned(g, GA_W);
      bg_be <= be; bg_data <= d;
      tick; bg_we <= '0';
      for i in 0 to LANES-1 loop
        if be(i) = '1' and g*LANES + i < SZ(r) then
          mdl(r)(g*LANES + i) := to_integer(to_signed(base + i, MANT_W));
        end if;
      end loop;
      b_dirty(r) := '1';
    end procedure;

    procedure go_token is
    begin
      tok_go <= '1'; tick; tok_go <= '0';
      b_valid := false;
    end procedure;

    -- one A job: copy (or skip), the engine's y beats, drain; every oracle
    procedure job(src, cols, dst, off, rows : natural; xk, yn, xn : std_logic) is
      variable allowed, skip, wide_c, wide_d : boolean;
      variable c, n0, nexp, cexp, v, e : integer;
      variable w : std_logic_vector(ROWS_IF*MANT_W-1 downto 0);
      variable dexp : integer;
    begin
      cs := cs + 1;
      allowed := b_valid and b_src = src and b_cols = cols and b_dirty(src) = '0';
      skip    := KEEP and xk = '1' and allowed;
      wide_c  := XWIDE and xn = '0';
      wide_d  := WIDE and yn = '0' and (off mod LANES) = 0;
      fault_clr <= '1'; tick; fault_clr <= '0';
      j_src <= src; j_cols <= cols; j_dst <= dst; j_off <= off; j_rows <= rows;
      j_xkeep <= xk; j_ynar <= yn; j_xnar <= xn;
      tick;
      n0 := nland;
      x_go <= '1'; tick; x_go <= '0';
      c := 0;
      loop
        tick; c := c + 1;
        exit when x_done = '1';
        if c > 3 * RMAX then fail("x", "no x_done"); exit; end if;
      end loop;
      -- x: every write of this copy landed before x_done
      if skip then nexp := 0;
      elsif wide_c then nexp := (cols + LANES - 1) / LANES;
      else nexp := cols; end if;
      checks := checks + 1;
      if nland - n0 /= nexp then
        fail("x", "early: " & integer'image(nland - n0) & " of " & integer'image(nexp)
             & " writes landed when x_done was seen");
      end if;
      if skip then cexp := 2;
      elsif wide_c then cexp := (cols + LANES - 1) / LANES + 3 + XPIPE;
      else cexp := cols + 3; end if;
      -- fault
      checks := checks + 1;
      if (f_xkeep_ref = '1') /= (KEEP and xk = '1' and not allowed) then
        fail("fault", "f_xkeep_ref " & std_logic'image(f_xkeep_ref) & ", flag "
             & std_logic'image(xk) & ", rule allows " & boolean'image(allowed));
      end if;
      -- x values, through act_mem's own read port
      for wd in 0 to (cols + 31) / 32 - 1 loop
        am_rb <= std_logic_vector(to_unsigned(wd, 10));
        tick; tick;
        for l in 0 to 31 loop
          if wd*32 + l < cols then
            e := to_integer(signed(am_rd((l+1)*16-1 downto l*16)));
            hread(src, wd*32 + l, v);
            checks := checks + 1;
            if e /= v then
              fail("x", "act_mem(" & integer'image(wd*32 + l) & ") = " & integer'image(e)
                   & ", region " & integer'image(src) & " holds " & integer'image(v));
              exit;
            end if;
          end if;
        end loop;
      end loop;
      if not skip then
        b_valid := true; b_src := src; b_cols := cols; b_dirty(src) := '0';
      end if;
      -- the engine's y beats
      dexp := 0;
      if dst /= NONE then
        for wd in 0 to (rows + ROWS_IF - 1) / ROWS_IF - 1 loop
          for i in 0 to ROWS_IF-1 loop
            w((i+1)*MANT_W-1 downto i*MANT_W) :=
              std_logic_vector(to_signed(rnd(65536) - 32768, MANT_W));
          end loop;
          ym(wd) := w;
          yw_we <= '1'; yw_word <= wd; yw_data <= w;
          tick;
        end loop;
        yw_we <= '0';
        tick;
        d_go <= '1'; tick; d_go <= '0';
        dexp := 0;
        loop
          tick; dexp := dexp + 1;
          exit when d_done = '1';
          if dexp > 3 * RMAX then fail("y", "no d_done"); exit; end if;
        end loop;
        tick; tick;   -- the last write lands
        for i in 0 to rows-1 loop
          mdl(dst)(off + i) := to_integer(signed(ym(i / ROWS_IF)(((i mod ROWS_IF)+1)*MANT_W-1
                                                                 downto (i mod ROWS_IF)*MANT_W)));
        end loop;
        b_dirty(dst) := '1';
        for a in 0 to SZ(dst)-1 loop
          hread(dst, a, v);
          checks := checks + 1;
          if v /= mdl(dst)(a) then
            fail("y", "region " & integer'image(dst) & "(" & integer'image(a) & ") = "
                 & integer'image(v) & ", model " & integer'image(mdl(dst)(a)));
            exit;
          end if;
        end loop;
        report "AIO_CYCLES case " & integer'image(cs) & " copy " & integer'image(c)
               & " drain " & integer'image(dexp) severity note;
        if wide_d then e := (rows + LANES - 1) / LANES + 1; else e := rows; end if;
        checks := checks + 1;
        if dexp /= e then
          fail("cycles", "drain " & integer'image(dexp) & ", want " & integer'image(e));
        end if;
      else
        report "AIO_CYCLES case " & integer'image(cs) & " copy " & integer'image(c)
               & " drain 0" severity note;
      end if;
      checks := checks + 1;
      if c /= cexp then
        fail("cycles", "copy " & integer'image(c) & ", want " & integer'image(cexp));
      end if;
    end procedure;

    constant R_X : natural := 0;  constant R_XN : natural := 1; constant R_QKV : natural := 2;
    constant R_Z : natural := 3;  constant R_BETA : natural := 4; constant R_KIN : natural := 7;
    constant R_QG : natural := 6; constant R_Y : natural := 9; constant R_G : natural := 10;
    constant R_U : natural := 11; constant R_H : natural := 12; constant R_ER : natural := 13;
    variable ones : std_logic_vector(LANES-1 downto 0) := (others => '1');
    variable bev : std_logic_vector(LANES-1 downto 0);
    variable sh_src, sh_cols, sh_dst, sh_rows : natural;
    variable fl : std_logic;
  begin
    -- reset, then the poison prefill of every region through the group port
    for i in 0 to 9 loop tick; end loop;
    rst <= '0';
    tick;
    for r in 0 to NREG-1 loop
      for g in 0 to (SZ(r) + LANES - 1) / LANES - 1 loop
        host_grp(r, g, ones, (r * 4099 + g * 37) mod 30000 - 15000);
      end loop;
    end loop;
    b_dirty := (others => '1');
    go_token;

    -- ---- the 27B A shapes, in a block's order (every flag a real program would set)
    job(R_XN, 5120, R_QKV, 0,    2048,  '0', '0', '0');
    job(R_XN, 5120, R_QKV, 2048, 2048,  '1', '0', '0');
    job(R_XN, 5120, R_QKV, 4096, 6144,  '1', '0', '0');
    job(R_XN, 5120, R_Z,   0,    6144,  '1', '0', '0');
    job(R_XN, 5120, R_BETA, 0,   48,    '1', '0', '0');
    job(R_XN, 5120, R_KIN, 0,    1024,  '1', '0', '0');
    job(R_XN, 5120, R_QG,  0,    12288, '1', '0', '0');
    job(R_Y,  6144, R_ER,  0,    5120,  '0', '0', '0');
    job(R_XN, 5120, R_G,   0,    17408, '1', '0', '0');
    job(R_XN, 5120, R_U,   0,    17408, '1', '0', '0');
    job(R_H, 17408, R_ER,  0,    5120,  '0', '0', '0');
    -- lm_head windows: copy only (FLG_TO_SMP, no region destination)
    job(R_XN, 5120, NONE,  0,    17280, '1', '0', '0');
    job(R_XN, 5120, NONE,  0,    6400,  '1', '0', '0');
    -- ---- the fallbacks and the odd shapes
    job(R_XN, 5120, R_X,   4,    44,    '0', '0', '0');   -- misaligned: narrow drain
    job(R_XN, 5120, R_X,   8,    44,    '1', '0', '0');   -- rows not a multiple of 8
    job(R_U, 5117,  R_ER,  0,    5120,  '0', '0', '0');   -- cols not a multiple of 8
    job(R_U, 5117,  R_ER,  0,    5120,  '1', '1', '1');   -- both narrow flags
    job(R_XN, 5120, R_KIN, 0,    1024,  '0', '1', '0');   -- y narrow only
    job(R_XN, 5120, R_KIN, 0,    1024,  '0', '0', '1');   -- x narrow only
    -- ---- wrong flags, each a different way for the record to be stale (M9..M14)
    job(R_XN, 5120, R_KIN, 0, 1024, '0', '0', '0');
    host_el(R_XN, 17, region_at(R_XN, 17) + 1);                    -- element write (M9)
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    host_grp(R_XN, 3, "00100000", 1234);                            -- group write (M10)
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    bx_we <= '1'; bx_addr <= x"0000"; bx_data <= x"7ABC"; tick; bx_we <= '0';
    go_token;                                                       -- host x load + go (M11)
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    job(R_U, 5120, R_KIN, 0, 1024, '0', '0', '0');                  -- U copied, clean
    job(R_XN, 5120, R_KIN, 0, 1024, '0', '0', '0');                 -- now XN in act_mem
    job(R_U, 5120, R_KIN, 0, 1024, '1', '0', '0');                  -- other src (M12)
    job(R_H, 17408, R_ER, 0, 5120, '0', '0', '0');                  -- 17408 cols of H
    job(R_G, 5120, R_KIN, 0, 1024, '0', '0', '0');                  -- 5120 cols of G
    job(R_G, 17408, R_ER, 0, 5120, '1', '0', '0');                  -- more cols (M13)
    go_token;
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');                 -- first after go (M14)
    -- ---- the previous A job drained into its own source region (plan Review Focus 1):
    -- the second job's keep is right, its drain dirties U, the third's flag is wrong
    job(R_U, 5120, R_KIN, 0, 1024, '0', '0', '0');
    job(R_U, 5120, R_U,   0, 5120, '1', '0', '0');
    job(R_U, 5120, R_KIN, 0, 1024, '1', '0', '0');
    -- ---- tail masks and the misaligned fallback (plan Review Focus 4)
    job(R_XN, 5120, R_X,  8,  1,    '0', '0', '0');
    job(R_XN, 5120, R_X,  16, 7,    '1', '0', '0');
    job(R_XN, 5120, R_X,  24, 9,    '1', '0', '0');
    job(R_XN, 5120, R_U,  0,  4097, '1', '0', '0');
    job(R_XN, 5120, R_X,  3,  9,    '1', '0', '0');

    -- ---- random interleavings: shapes, host writes and flags right or wrong
    for n in 1 to 30 loop
      case rnd(4) is
        when 0      => sh_src := R_XN; sh_cols := 5120;  sh_dst := R_G;  sh_rows := 17408;
        when 1      => sh_src := R_XN; sh_cols := 5120;  sh_dst := R_KIN; sh_rows := 1024;
        when 2      => sh_src := R_H;  sh_cols := 17408; sh_dst := R_ER; sh_rows := 5120;
        when others => sh_src := R_Y;  sh_cols := 6144;  sh_dst := R_ER; sh_rows := 5120;
      end case;
      case rnd(6) is
        when 0 => host_el(sh_src, rnd(sh_cols), rnd(30000));
        when 1 =>
          for i in 0 to LANES-1 loop
            if rnd(2) = 1 then bev(i) := '1'; else bev(i) := '0'; end if;
          end loop;
          host_grp(sh_src, rnd(sh_cols / LANES), bev, rnd(30000));
        when 2 => go_token;
        when others => null;
      end case;
      if rnd(3) /= 0 then fl := '1'; else fl := '0'; end if;
      job(sh_src, sh_cols, sh_dst, 0, sh_rows, fl, '0', '0');
    end loop;

    if fails = 0 then
      report "PASS: tb_a_io checks=" & integer'image(checks) severity note;
    else
      report "tb_a_io: FAIL " & integer'image(fails) severity failure;
    end if;
    done_sim <= true;
    wait;
  end process;
end architecture;
```

- [ ] **Step 2: Run it to see it fail**

Run: `REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t3_red bash sim/regress.sh --only tb_a_io --keep 2>&1 | grep -E 'tb_a_io|OVERALL'`
Expected: `BUILD-ERROR` (or FAIL) for `sim:tb_a_io`: `a_io` does not exist yet.

- [ ] **Step 3: The activation memory's group write**

Line 2 of `rtl/act_mem_dp.vhd` is not a GENERATED banner (hand-written). Replace the whole file with:

```vhdl
-- rtl/act_mem_dp.vhd -- subsystem A's activation memory with a write clock and a read
-- clock (a450 spec 2.2).  Same organisation and the same 1-cycle registered read as
-- rtl/act_mem_striped.vhd: word = BLK elements of W bits, element a lives in word a/BLK at
-- lane a mod BLK.  Written on the core clock by the existing load path, read on aclk_a by
-- rtl/mv_dist.vhd.  The sequencer loads x before it starts a job and does not write it
-- during one, so no address is ever read and written in the same cycle pair.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.util_pkg.all;

entity act_mem_dp is
  generic(
    ELEMS : positive := 17408;
    BLK   : positive := 32;
    W     : positive := 16;
    GL    : positive := 8           -- elements per group write (the region file's LANES)
  );
  port(
    wclk   : in  std_logic;
    we     : in  std_logic;
    waddr  : in  std_logic_vector(clog2(ELEMS)-1 downto 0);
    wdata  : in  std_logic_vector(W-1 downto 0);
    -- the group write (a-job-overhead plan, F3): GL elements of group `gaddr`, i.e.
    -- elements gaddr*GL .. gaddr*GL+GL-1, lane l written iff gbe(l).  Same clock and same
    -- word organisation as the element write; never in the same cycle as it.
    gwe    : in  std_logic := '0';
    gaddr  : in  std_logic_vector(15 downto 0) := (others => '0');
    gdata  : in  std_logic_vector(GL*W-1 downto 0) := (others => '0');
    gbe    : in  std_logic_vector(GL-1 downto 0) := (others => '0');
    rclk   : in  std_logic;
    rbaddr : in  std_logic_vector(clog2((ELEMS+BLK-1)/BLK)-1 downto 0);
    rdata  : out std_logic_vector(BLK*W-1 downto 0)
  );
end entity;

architecture rtl of act_mem_dp is
  constant WORDS : positive := (ELEMS + BLK - 1) / BLK;
  constant GPB   : positive := BLK / GL;                 -- groups per word (4 on the card)
  -- a group must not straddle two words
  constant CHK_GL : natural := 0 - (BLK mod GL);
  type mem_t is array(0 to WORDS-1) of std_logic_vector(BLK*W-1 downto 0);
  signal mem : mem_t := (others => (others => '0'));
  attribute ram_style : string;
  attribute ram_style of mem : signal is "block";
  signal rw : std_logic_vector(BLK*W-1 downto 0) := (others => '0');
begin
  wr : process(wclk)
    variable a, word, lane, g, gw, gq : integer;
  begin
    if rising_edge(wclk) then
      assert not (we = '1' and gwe = '1')
        report "act_mem_dp: an element write and a group write in one cycle" severity failure;
      if gwe = '1' then
        g  := to_integer(unsigned(gaddr));
        gw := g / GPB;
        gq := g mod GPB;
        for j in 0 to BLK-1 loop
          if j / GL = gq and gbe(j mod GL) = '1' then
            mem(gw)((j+1)*W-1 downto j*W) <= gdata(((j mod GL)+1)*W-1 downto (j mod GL)*W);
          end if;
        end loop;
      elsif we = '1' then
        a    := to_integer(unsigned(waddr));
        word := a / BLK;
        lane := a mod BLK;
        for j in 0 to BLK-1 loop
          if lane = j then
            mem(word)((j+1)*W-1 downto j*W) <= wdata;
          end if;
        end loop;
      end if;
    end if;
  end process;

  rd : process(rclk)
  begin
    if rising_edge(rclk) then
      rw <= mem(to_integer(unsigned(rbaddr)));
    end if;
  end process;
  rdata <= rw;
end architecture;
```

- [ ] **Step 4: The entity**

Create `rtl/a_io.vhd`:

```vhdl
-- rtl/a_io.vhd -- subsystem A's x copy-in and y drain on the card, as one entity.
-- Plan docs/superpowers/plans/2026-11-17-a-job-overhead.md; spec
-- docs/superpowers/specs/2026-11-16-a-job-overhead-design.md (ruling R1).
--
-- WHY AN ENTITY.  The copy-in and the drain used to be inline in `ga_desc`
-- (tools/cardtop/ga_desc.vhd.in, generated into rtl/fk33_llama_top.vhd), which no
-- value bench and no out-of-context timing run can reach.  Here they are benched by
-- sim/tb_a_io.vhd against a real region_mem and act_mem_dp, rated out of context, and
-- instantiated by ga_desc: one text, three users.
--
-- THE CONTRACT.  The caller holds j_* stable from the cycle it pulses x_go until d_done.
--   x_go   one-cycle pulse: copy region j_src, elements 0..j_cols-1, into A's activation
--          memory.  x_done pulses on the clock edge at which the activation memory
--          samples the LAST write (the element port reaches it with no register between,
--          the group port through X_PIPE stages), so a reader that starts on seeing
--          x_done reads all of x.  "A must not be started until every x element of this
--          job has been written" (ga_desc's one ordering rule) is this pulse.
--   d_go   one-cycle pulse: write y rows 0..j_rows-1 to region j_dst from element j_off,
--          then pulse d_done together with the last write.
--   yw_*   one y beat (ROWS_IF rows) into word yw_word of the y buffer; written by the
--          caller while A runs, never between d_go and d_done.
-- Cycles, from the edge that samples x_go/d_go to the edge that raises x_done/d_done,
-- both counted:
--   narrow copy  j_cols + 3              wide copy (A_X_WIDE)    ceil(j_cols/LANES) + 3 + X_PIPE
--   skip (A_X_KEEP, confirmed) 2
--   narrow drain j_rows                  wide drain (A_DRAIN_WIDE) ceil(j_rows/LANES) + 1
--
-- THE THREE LEVERS, each behind its own generic (default false) and each with a per-job
-- program fallback (FLG_X_NARROW, FLG_Y_NARROW; FLG_X_KEEP is the skip request itself):
--   A_DRAIN_WIDE  F1: LANES rows per cycle through the region file's group write port,
--                 when j_off is a multiple of LANES and j_ynarrow = '0'.
--   A_X_KEEP      F2: skip the copy when the program asks (j_xkeep) AND this entity's own
--                 record of the activation memory confirms it holds region j_src's first
--                 j_cols elements, unchanged since they were copied.  A request the record
--                 does not confirm is copied anyway and sets the sticky f_xkeep_ref.
--   A_X_WIDE      F3: LANES elements per cycle through the region file's group read port
--                 into the activation memory's group write port, when j_xnarrow = '0'.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity a_io is
  generic(
    NREGION      : positive := 14;
    REGMAX       : positive := 17408;
    LANES        : positive := 8;
    MANT_W       : positive := 16;
    GA_W         : positive := 12;
    ROWS_IF      : positive := 48;
    MAXROWS      : positive := 17408;
    MAXCOLS      : positive := 17408;
    A_DRAIN_WIDE : boolean  := false;
    A_X_KEEP     : boolean  := false;
    A_X_WIDE     : boolean  := false;
    X_PIPE       : natural  := 1
  );
  -- every output has an initial value, so an arm that is not built (a lever off) presents
  -- a constant on its port rather than 'U' (sim/tb_fk33_cardtop_adesc.vhd checks this)
  port(
    clk, rst  : in  std_logic;
    tok_go    : in  std_logic;
    j_src, j_dst : in natural range 0 to 255;
    j_off     : in  natural range 0 to 65535;
    j_rows    : in  natural range 0 to 65535;
    j_cols    : in  natural range 0 to 65535;
    j_xkeep, j_ynarrow, j_xnarrow : in std_logic;
    x_go      : in  std_logic;
    x_done    : out std_logic := '0';
    d_go      : in  std_logic;
    d_done    : out std_logic := '0';
    yw_we     : in  std_logic;
    yw_word   : in  natural range 0 to (MAXROWS + ROWS_IF - 1) / ROWS_IF - 1;
    yw_data   : in  std_logic_vector(ROWS_IF*MANT_W-1 downto 0);
    -- region file, element read and write (the narrow arms)
    er_en     : out std_logic := '0';
    er_reg    : out natural := 0;
    er_addr   : out natural := 0;
    el_rdata  : in  signed(MANT_W-1 downto 0);
    ew_en     : out std_logic := '0';
    ew_reg    : out natural := 0;
    ew_addr   : out natural := 0;
    ew_data   : out signed(MANT_W-1 downto 0) := (others => '0');
    -- region file, group read and write (the wide arms)
    gr_en     : out std_logic := '0';
    gr_reg    : out unsigned(7 downto 0) := (others => '0');
    gr_addr   : out unsigned(GA_W-1 downto 0) := (others => '0');
    x_rdata   : in  std_logic_vector(LANES*MANT_W-1 downto 0);
    gw_we     : out std_logic := '0';
    gw_reg    : out unsigned(7 downto 0) := (others => '0');
    gw_addr   : out unsigned(GA_W-1 downto 0) := (others => '0');
    gw_be     : out std_logic_vector(LANES-1 downto 0) := (others => '0');
    gw_data   : out std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    -- the region file's only two write ports, as the region file sees them (F2's taps)
    t_el_we   : in  std_logic;
    t_el_wreg : in  natural range 0 to NREGION-1;
    t_g_we    : in  std_logic;
    t_g_wreg  : in  unsigned(7 downto 0);
    -- A's activation memory: element write and group write
    xw_we     : out std_logic := '0';
    xw_addr   : out std_logic_vector(15 downto 0) := (others => '0');
    xw_data   : out std_logic_vector(15 downto 0) := (others => '0');
    xg_we     : out std_logic := '0';
    xg_addr   : out std_logic_vector(15 downto 0) := (others => '0');
    xg_data   : out std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    xg_be     : out std_logic_vector(LANES-1 downto 0) := (others => '0');
    -- F2: a skip request the record did not confirm (sticky until fault_clr)
    f_xkeep_ref : out std_logic := '0';
    fault_clr   : in  std_logic
  );
end entity;

architecture rtl of a_io is
  constant YWORDS : positive := (MAXROWS + ROWS_IF - 1) / ROWS_IF;
  -- groups per y word (6 on the card); 1 where ROWS_IF < LANES (llama_top's default 4),
  -- which only the narrow drain serves (CHK_NEST refuses the wide one there)
  constant GPW    : positive := maximum(1, ROWS_IF / LANES);
  -- the wide drain takes a whole group out of one y word: LANES must divide ROWS_IF.
  -- A negative natural is an elaboration error in GHDL and in Vivado (synthesis ignores
  -- `assert`).
  constant CHK_NEST : natural := 0 - boolean'pos(A_DRAIN_WIDE) * (ROWS_IF mod LANES);

  type ybw_t is array (0 to YWORDS-1) of std_logic_vector(ROWS_IF*MANT_W-1 downto 0);
  signal ybw : ybw_t;
  attribute ram_style : string;
  attribute ram_style of ybw : signal is "block";
  signal yreg : std_logic_vector(ROWS_IF*MANT_W-1 downto 0) := (others => '0');
  signal yq   : natural range 0 to GPW-1 := 0;

  -- F2's record of the activation memory
  signal t_valid : std_logic := '0';
  signal t_src   : natural range 0 to 255 := 0;
  signal t_cols  : natural range 0 to 65535 := 0;
  signal dirty   : std_logic_vector(NREGION-1 downto 0) := (others => '1');
  signal t_ok    : std_logic;
  signal cp_beg, cp_end : std_logic := '0';
  signal f_ref   : std_logic := '0';
begin
  f_xkeep_ref <= f_ref;

  -- ---------------------------------------------------------------- the y buffer
  yb : process(clk) is
  begin
    if rising_edge(clk) then
      if yw_we = '1' then
        ybw(yw_word) <= yw_data;
      end if;
    end if;
  end process;

  -- ---------------------------------------------------------------- F2's record
  t_ok <= '1' when t_valid = '1' and t_src = j_src and t_cols = j_cols
                   and j_src < NREGION and dirty(j_src mod NREGION) = '0'
          else '0';

  tg : process(clk) is
  begin
    if rising_edge(clk) then
      if rst = '1' or tok_go = '1' then
        t_valid <= '0';
      elsif cp_beg = '1' then
        t_valid <= '0';
      elsif cp_end = '1' then
        t_valid <= '1';
      end if;
      if cp_beg = '1' then
        t_src  <= j_src;
        t_cols <= j_cols;
      end if;
      for r in 0 to NREGION-1 loop
        if cp_beg = '1' and j_src = r then
          dirty(r) <= '0';
        end if;
        -- a write on the edge the copy starts is already in what the copy reads, so
        -- clearing after it is exact; any later write wins over the clear
        if (t_el_we = '1' and t_el_wreg = r) or (t_g_we = '1' and to_integer(t_g_wreg) = r) then
          dirty(r) <= '1';
        end if;
      end loop;
    end if;
  end process;

  -- ---------------------------------------------------------------- copy-in
  cp : process(clk) is
    type xs_t is (XS_IDLE, XS_RD, XS_GRD, XS_KEEP, XS_FLUSH);
    variable xs   : xs_t := XS_IDLE;
    variable k    : natural range 0 to MAXCOLS + 2 := 0;
    variable ng   : natural range 0 to MAXCOLS / LANES + 1 := 0;
    variable fl   : natural range 0 to X_PIPE := 0;
    variable fl_n : natural range 0 to X_PIPE := 0;
  begin
    if rising_edge(clk) then
      er_en  <= '0';
      gr_en  <= '0';
      xw_we  <= '0';
      xg_we  <= '0';
      x_done <= '0';
      cp_beg <= '0';
      cp_end <= '0';
      if fault_clr = '1' then
        f_ref <= '0';
      end if;
      if rst = '1' then
        xs := XS_IDLE;
      else
        if xs = XS_IDLE and x_go = '1' then
          k := 0;
          if A_X_KEEP and j_xkeep = '1' and t_ok = '1' then
            xs := XS_KEEP;
          else
            if A_X_KEEP and j_xkeep = '1' then
              f_ref <= '1';
            end if;
            cp_beg <= '1';
            if A_X_WIDE and j_xnarrow = '0' then
              ng := (j_cols + LANES - 1) / LANES;
              xs := XS_GRD;
            else
              xs := XS_RD;
            end if;
          end if;
        end if;

        case xs is
          when XS_IDLE => null;

          when XS_KEEP =>
            if k = 1 then
              x_done <= '1';
              xs := XS_IDLE;
            else
              k := k + 1;
            end if;

          when XS_RD =>
            -- one element per cycle through the element port, two edges of read latency
            if k < j_cols then
              er_en   <= '1';
              er_reg  <= j_src;
              er_addr <= k;
            end if;
            if k >= 2 then
              xw_we   <= '1';
              xw_addr <= std_logic_vector(to_unsigned(k - 2, 16));
              xw_data <= std_logic_vector(el_rdata);
            end if;
            if k = j_cols + 1 then
              fl := 0; fl_n := 0;
              xs := XS_FLUSH;
            else
              k := k + 1;
            end if;

          when XS_GRD =>
            -- LANES elements per cycle through the group port, the same two edges
            if k < ng then
              gr_en   <= '1';
              gr_reg  <= to_unsigned(j_src, 8);
              gr_addr <= to_unsigned(k, GA_W);
            end if;
            if k >= 2 then
              xg_we   <= '1';
              xg_addr <= std_logic_vector(to_unsigned(k - 2, 16));
              xg_data <= x_rdata;
              for i in 0 to LANES-1 loop
                if (k - 2) * LANES + i < j_cols then
                  xg_be(i) <= '1';
                else
                  xg_be(i) <= '0';
                end if;
              end loop;
            end if;
            if k = ng + 1 then
              fl := 0; fl_n := X_PIPE;
              xs := XS_FLUSH;
            else
              k := k + 1;
            end if;

          when XS_FLUSH =>
            -- until the activation memory samples the last write
            if fl = fl_n then
              x_done <= '1';
              cp_end <= '1';
              xs := XS_IDLE;
            else
              fl := fl + 1;
            end if;
        end case;
      end if;
    end if;
  end process;

  -- ---------------------------------------------------------------- drain
  dr : process(clk) is
    type ds_t is (DS_IDLE, DS_N, DS_W);
    variable ds    : ds_t := DS_IDLE;
    variable r     : natural range 0 to 65535 := 0;
    variable rword : natural range 0 to YWORDS-1 := 0;
    variable rlane : natural range 0 to ROWS_IF-1 := 0;
    variable wword : natural range 0 to YWORDS-1 := 0;
    variable wq    : natural range 0 to GPW-1 := 0;
    variable g, rg, ng : natural range 0 to MAXROWS / LANES + 1 := 0;
    variable gbase : natural range 0 to 65535 := 0;
    variable tail  : std_logic_vector(LANES-1 downto 0) := (others => '1');
    variable have  : boolean := false;
  begin
    if rising_edge(clk) then
      ew_en  <= '0';
      gw_we  <= '0';
      d_done <= '0';
      if rst = '1' then
        ds := DS_IDLE;
        have := false;
      else
        if ds = DS_IDLE and d_go = '1' then
          r := 0; rword := 0; rlane := 0;
          if A_DRAIN_WIDE and j_ynarrow = '0' and (j_off mod LANES) = 0 then
            g := 0; rg := 0; wword := 0; wq := 0; have := false;
            ng := (j_rows + LANES - 1) / LANES;
            gbase := j_off / LANES;
            for i in 0 to LANES-1 loop
              if (j_rows mod LANES) = 0 or i < (j_rows mod LANES) then
                tail(i) := '1';
              else
                tail(i) := '0';
              end if;
            end loop;
            ds := DS_W;
          else
            ds := DS_N;
          end if;
        end if;

        case ds is
          when DS_IDLE => null;

          when DS_N =>
            ew_en   <= '1';
            ew_reg  <= j_dst;
            ew_addr <= j_off + r;
            ew_data <= signed(ybw(rword)((rlane+1)*MANT_W-1 downto rlane*MANT_W));
            if rlane = ROWS_IF-1 then
              rlane := 0;
              if rword /= YWORDS-1 then rword := rword + 1; end if;
            else
              rlane := rlane + 1;
            end if;
            if r = j_rows - 1 then
              d_done <= '1';
              ds := DS_IDLE;
            else
              r := r + 1;
            end if;

          when DS_W =>
            -- write the group read on the previous edge (registered y read), then read the
            -- next.  The group's lane offset in the region is 0: j_off and every row step
            -- are multiples of LANES, so the mux is GPW-to-1 on yq, not a barrel shift.
            if have then
              gw_we   <= '1';
              gw_reg  <= to_unsigned(j_dst, 8);
              gw_addr <= to_unsigned(gbase + g, GA_W);
              for qq in 0 to GPW-1 loop
                if yq = qq then
                  gw_data <= yreg((qq+1)*LANES*MANT_W-1 downto qq*LANES*MANT_W);
                end if;
              end loop;
              if g = ng - 1 then
                gw_be  <= tail;
                d_done <= '1';
                have := false;
                ds := DS_IDLE;
              else
                gw_be <= (others => '1');
                g := g + 1;
              end if;
            end if;
            if ds = DS_W and rg < ng then
              yreg <= ybw(wword);
              yq   <= wq;
              if wq = GPW-1 then
                wq := 0; if wword /= YWORDS-1 then wword := wword + 1; end if;
              else
                wq := wq + 1;
              end if;
              rg := rg + 1;
              have := true;
            end if;
        end case;
      end if;
    end if;
  end process;
end architecture;
```

- [ ] **Step 5: Run the bench**

Run: `REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t3_green bash sim/regress.sh --only tb_a_io --keep 2>&1 | grep -E 'tb_a_io|OVERALL'`
Expected: `PASS sim:tb_a_io ... PASS: tb_a_io checks=870712` and `OVERALL PASS 1` (MEASURED, plan scratch, 14 s).

Then the `X_PIPE` variants the gate row does not run (the card uses 1):
```bash
WK=/mnt/storage/fk33_builds/scratch/ajo/t3_xpipe; mkdir -p $WK
for f in rtl/util_pkg.vhd rtl/model_cfg_pkg.vhd rtl/llama_map_pkg.vhd rtl/region_mem.vhd \
         rtl/act_mem_dp.vhd rtl/a_io.vhd sim/tb_a_io.vhd; do
  ghdl -a --std=08 -frelaxed --workdir=$WK $f || echo "ANALYZE_FAIL $f"
done
cd $WK
for x in 0 2; do
  ghdl -r --std=08 -frelaxed --workdir=$WK tb_a_io -gXPIPE=$x --stop-time=50ms 2>&1 \
    | grep -E 'PASS: tb_a_io|AIO_FAIL' | head -2
done
cd /home/orencollaco/GitHub/llama.vhdl
```
Expected: two `PASS: tb_a_io checks=` lines and no `AIO_FAIL`.

- [ ] **Step 6: Teach `sim/mutate_rows.py` the named-oracle verdict**

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_mutrows.py` and run it from the repo root:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 3: sim/mutate_rows.py learns an optional per-row `kill_re`, the
regex of the oracle that must do the killing; a kill by anything else (a range error, an
assertion, a timeout) is KILLED_ELSEWHERE, which a row expecting KILLED does not accept.
Run from the repo root."""
import sys
P = "sim/mutate_rows.py"
s = open(P).read()
old = '    return "PASS" if ok else "KILLED"\n'
new = '''    if ok:
        return "PASS"
    # a row may name the oracle that must do the killing: a kill by anything else (a range
    # error, an assertion, a timeout) is reported as KILLED_ELSEWHERE, not as KILLED
    if row.get("kill_re") and not re.search(row["kill_re"], out):
        return "KILLED_ELSEWHERE"
    return "KILLED"
'''
if s.count(old) != 1:
    sys.exit("ANCHOR verdict matched %d" % s.count(old))
open(P, "w").write(s.replace(old, new))
print("EDIT_MUTROWS OK")
```

Expected: `EDIT_MUTROWS OK`.

- [ ] **Step 7: The mutant tables**

Create `sim/mutants/a_io.json`:

```json
{
 "tb": "tb_a_io",
 "deps": [
  "rtl/util_pkg.vhd",
  "rtl/model_cfg_pkg.vhd",
  "rtl/llama_map_pkg.vhd",
  "rtl/region_mem.vhd",
  "rtl/act_mem_dp.vhd",
  "rtl/a_io.vhd",
  "sim/tb_a_io.vhd"
 ],
 "stop_time": "50ms",
 "timeout_s": 1800,
 "rows": [
  {
   "tag": "Z0",
   "expect": "PASS"
  },
  {
   "tag": "M1",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the wide drain ignores a misaligned j_off",
   "old": "if A_DRAIN_WIDE and j_ynarrow = '0' and (j_off mod LANES) = 0 then",
   "new": "if A_DRAIN_WIDE and j_ynarrow = '0' then",
   "kill_re": "AIO_FAIL y "
  },
  {
   "tag": "M2",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the wide drain's y word never advances",
   "old": "wq := 0; if wword /= YWORDS-1 then wword := wword + 1; end if;",
   "new": "wq := 0;",
   "kill_re": "AIO_FAIL y "
  },
  {
   "tag": "M3",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the last group's tail mask is all ones",
   "old": "gw_be  <= tail;",
   "new": "gw_be  <= (others => '1');",
   "kill_re": "AIO_FAIL y "
  },
  {
   "tag": "M4",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the wide drain writes one group further on",
   "old": "gw_addr <= to_unsigned(gbase + g, GA_W);",
   "new": "gw_addr <= to_unsigned(gbase + g + 1, GA_W);",
   "kill_re": "AIO_FAIL y "
  },
  {
   "tag": "M9",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the record ignores the element write port",
   "old": "(t_el_we = '1' and t_el_wreg = r) or ",
   "new": "",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M10",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the record ignores the group write port",
   "old": " or (t_g_we = '1' and to_integer(t_g_wreg) = r)",
   "new": "",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M11",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "go does not clear the record",
   "old": "if rst = '1' or tok_go = '1' then",
   "new": "if rst = '1' then",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M12",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the record does not compare the source region",
   "old": " and t_src = j_src",
   "new": "",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M13",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the record does not compare n_cols",
   "old": " and t_cols = j_cols",
   "new": "",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M14",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the flag is honoured blindly (no refusal)",
   "old": "if A_X_KEEP and j_xkeep = '1' and t_ok = '1' then",
   "new": "if A_X_KEEP and j_xkeep = '1' then",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M6",
   "expect": "KILLED",
   "file": "rtl/act_mem_dp.vhd",
   "why": "a group lands one group-slot over in its word",
   "old": "if j / GL = gq and",
   "new": "if j / GL = (gq + 1) mod GPB and",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M7",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "the wide copy reads region 0, not j_src",
   "old": "gr_reg  <= to_unsigned(j_src, 8);",
   "new": "gr_reg  <= to_unsigned(0, 8);",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M8",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "x_done one cycle early on the wide copy",
   "old": "if fl = fl_n then",
   "new": "if fl + 1 >= fl_n then",
   "kill_re": "AIO_FAIL x "
  },
  {
   "tag": "M8n",
   "expect": "KILLED",
   "file": "rtl/a_io.vhd",
   "why": "x_done one cycle early on the narrow copy",
   "old": "fl := 0; fl_n := 0;",
   "new": "fl := 0; fl_n := 0; x_done <= '1'; cp_end <= '1';",
   "kill_re": "AIO_FAIL x "
  }
 ]
}
```

Create `sim/mutants/a_io_attr_f1.json` (F1's rows with the wide drain not built; every row must PASS):

```json
{
 "tb": "tb_a_io",
 "deps": [
  "rtl/util_pkg.vhd",
  "rtl/model_cfg_pkg.vhd",
  "rtl/llama_map_pkg.vhd",
  "rtl/region_mem.vhd",
  "rtl/act_mem_dp.vhd",
  "rtl/a_io.vhd",
  "sim/tb_a_io.vhd"
 ],
 "stop_time": "50ms",
 "timeout_s": 1800,
 "generics": [
  "-gWIDE=false"
 ],
 "rows": [
  {
   "tag": "Z0",
   "expect": "PASS"
  },
  {
   "tag": "M1",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the wide drain ignores a misaligned j_off",
   "old": "if A_DRAIN_WIDE and j_ynarrow = '0' and (j_off mod LANES) = 0 then",
   "new": "if A_DRAIN_WIDE and j_ynarrow = '0' then"
  },
  {
   "tag": "M2",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the wide drain's y word never advances",
   "old": "wq := 0; if wword /= YWORDS-1 then wword := wword + 1; end if;",
   "new": "wq := 0;"
  },
  {
   "tag": "M3",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the last group's tail mask is all ones",
   "old": "gw_be  <= tail;",
   "new": "gw_be  <= (others => '1');"
  },
  {
   "tag": "M4",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the wide drain writes one group further on",
   "old": "gw_addr <= to_unsigned(gbase + g, GA_W);",
   "new": "gw_addr <= to_unsigned(gbase + g + 1, GA_W);"
  }
 ]
}
```

Create `sim/mutants/a_io_attr_f2.json`:

```json
{
 "tb": "tb_a_io",
 "deps": [
  "rtl/util_pkg.vhd",
  "rtl/model_cfg_pkg.vhd",
  "rtl/llama_map_pkg.vhd",
  "rtl/region_mem.vhd",
  "rtl/act_mem_dp.vhd",
  "rtl/a_io.vhd",
  "sim/tb_a_io.vhd"
 ],
 "stop_time": "50ms",
 "timeout_s": 1800,
 "generics": [
  "-gKEEP=false"
 ],
 "rows": [
  {
   "tag": "Z0",
   "expect": "PASS"
  },
  {
   "tag": "M9",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the record ignores the element write port",
   "old": "(t_el_we = '1' and t_el_wreg = r) or ",
   "new": ""
  },
  {
   "tag": "M10",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the record ignores the group write port",
   "old": " or (t_g_we = '1' and to_integer(t_g_wreg) = r)",
   "new": ""
  },
  {
   "tag": "M11",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "go does not clear the record",
   "old": "if rst = '1' or tok_go = '1' then",
   "new": "if rst = '1' then"
  },
  {
   "tag": "M12",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the record does not compare the source region",
   "old": " and t_src = j_src",
   "new": ""
  },
  {
   "tag": "M13",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the record does not compare n_cols",
   "old": " and t_cols = j_cols",
   "new": ""
  },
  {
   "tag": "M14",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the flag is honoured blindly (no refusal)",
   "old": "if A_X_KEEP and j_xkeep = '1' and t_ok = '1' then",
   "new": "if A_X_KEEP and j_xkeep = '1' then"
  }
 ]
}
```

Create `sim/mutants/a_io_attr_f3.json`:

```json
{
 "tb": "tb_a_io",
 "deps": [
  "rtl/util_pkg.vhd",
  "rtl/model_cfg_pkg.vhd",
  "rtl/llama_map_pkg.vhd",
  "rtl/region_mem.vhd",
  "rtl/act_mem_dp.vhd",
  "rtl/a_io.vhd",
  "sim/tb_a_io.vhd"
 ],
 "stop_time": "50ms",
 "timeout_s": 1800,
 "generics": [
  "-gXWIDE=false"
 ],
 "rows": [
  {
   "tag": "Z0",
   "expect": "PASS"
  },
  {
   "tag": "M6",
   "expect": "PASS",
   "file": "rtl/act_mem_dp.vhd",
   "why": "a group lands one group-slot over in its word",
   "old": "if j / GL = gq and",
   "new": "if j / GL = (gq + 1) mod GPB and"
  },
  {
   "tag": "M7",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "the wide copy reads region 0, not j_src",
   "old": "gr_reg  <= to_unsigned(j_src, 8);",
   "new": "gr_reg  <= to_unsigned(0, 8);"
  },
  {
   "tag": "M8",
   "expect": "PASS",
   "file": "rtl/a_io.vhd",
   "why": "x_done one cycle early on the wide copy",
   "old": "if fl = fl_n then",
   "new": "if fl + 1 >= fl_n then"
  }
 ]
}
```

- [ ] **Step 8: Run the mutants and the attribution controls**

```bash
for j in a_io a_io_attr_f1 a_io_attr_f2 a_io_attr_f3; do
  python3 sim/mutate_rows.py sim/mutants/$j.json > /mnt/storage/fk33_builds/scratch/ajo/mut_$j.log 2>&1
  grep -E '^MUTANTS_(OK|FAIL)' /mnt/storage/fk33_builds/scratch/ajo/mut_$j.log
done
```
Expected: `MUTANTS_OK 15`, `MUTANTS_OK 5`, `MUTANTS_OK 7`, `MUTANTS_OK 4` (MEASURED, plan scratch). Every `a_io.json` row is killed by the oracle its `kill_re` names (`AIO_FAIL y` for F1, `AIO_FAIL x` for F2 and F3); every attribution row PASSes, which is what proves the kill belongs to the lever. A `KILLED_ELSEWHERE` or a surviving row blocks the task: report it under its own name.

- [ ] **Step 9: Commit**

```bash
git add rtl/a_io.vhd rtl/act_mem_dp.vhd sim/tb_a_io.vhd sim/mutate_rows.py \
        sim/mutants/a_io.json sim/mutants/a_io_attr_f1.json sim/mutants/a_io_attr_f2.json \
        sim/mutants/a_io_attr_f3.json
git commit -m "a_io: A's x copy-in (narrow, wide, keep) and y drain (narrow, wide) as one benched entity; act_mem_dp group write"
```

---

### Task 4: R1, `ga_desc` on `a_io` with every lever off (same behaviour, same cycles plus the handshakes)

`ga_desc`'s inline copy-in (S_XRD) and drain (S_DRAIN) are replaced by an `a_io` instance with `A_X_KEEP => false, A_X_WIDE => false` and `A_DRAIN_WIDE` passed through (false on every card today). The y buffer moves into `a_io`. A subagent may do this task.

**Files:**
- Create: `tools/cardtop/ga_desc.vhd.in` (moved text, Step 1)
- Modify: `tools/gen_cardtop.py:402` (the `D12_GA_NEW` literal becomes a file read)
- Modify: `tools/cardtop/ga_desc.vhd.in` (Step 3)
- Regenerate: `rtl/fk33_llama_top.vhd` (GENERATED by `tools/gen_cardtop.py`; no environment inputs)
- Modify: `hw/fk33/gen_pcieep.py` CARD_SRCS, `hw/jc/card/build_card.tcl` CARD_2008 (P15)
- Regenerate: `hw/fk33/build_fk33_pcieep.tcl` (GENERATED by `hw/fk33/gen_pcieep.py`; GENSTAMP `FK33_CARD=1 FK33_CB_STYLE=distributed FK33_ENG_CORE_MHZ=75`)

**Interfaces:**
- Consumes: Task 3's `a_io` (all names above).
- Produces: inside `ga_desc` the signals `aj_src, aj_dst : natural range 0 to 255`, `aj_off, aj_rows, aj_cols : natural range 0 to 65535`, `aj_xkeep, aj_ynar, aj_xnar, aj_dst_ok`, `io_xgo, io_dgo, io_xdone, io_ddone`, `io_ywe, io_yword, io_ydata`, `io_xref`, and the instance `u_io`; the flags latched at issue from `job_flags(4)`, `(5)`, `(6)`. Tasks 6 and 7 edit these exact lines.

- [ ] **Step 1: Move the text out of the Python literal (byte-identical)**

Save as `/mnt/storage/fk33_builds/scratch/ajo/move_ga_desc_text.py` and run it from the repo root:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 4 step: move tools/gen_cardtop.py's one-line D12_GA_NEW string
literal into tools/cardtop/ga_desc.vhd.in, byte for byte, and make the generator read
it.  The generated rtl/fk33_llama_top.vhd must not change.  Run from the repo root."""
import ast, os, sys

P = "tools/gen_cardtop.py"
lines = open(P).read().split("\n")
hit = [i for i, l in enumerate(lines) if l.startswith("D12_GA_NEW = '")]
if len(hit) != 1:
    sys.exit("ANCHOR D12_GA_NEW literal matched %d lines" % len(hit))
i = hit[0]
text = ast.literal_eval(lines[i][len("D12_GA_NEW = "):])
os.makedirs("tools/cardtop", exist_ok=True)
with open("tools/cardtop/ga_desc.vhd.in", "w") as f:
    f.write(text)
lines[i:i + 1] = [
    "# the card's A binding (`ga_desc`), kept as VHDL text in its own file so it can be",
    "# edited and reviewed as VHDL; read verbatim, every byte of it is emitted",
    'D12_GA_NEW = open(os.path.join(HERE, "tools", "cardtop", "ga_desc.vhd.in")).read()']
open(P, "w").write("\n".join(lines))
print("MOVE_GA_DESC_TEXT OK %d bytes" % len(text))
```

Then:
```bash
python3 tools/gen_cardtop.py | tail -1
git diff --stat rtl/fk33_llama_top.vhd
python3 tools/gen_cardtop.py --check --bench | tail -1
```
Expected: `MOVE_GA_DESC_TEXT OK 22326 bytes`; no diff in `rtl/fk33_llama_top.vhd` (MEASURED, plan scratch: `TOP_IDENTICAL`); `GEN_CARDTOP_CHECK: OK`. Commit this alone, so the behaviour change below diffs as VHDL:
```bash
git add tools/gen_cardtop.py tools/cardtop/ga_desc.vhd.in
git commit -m "gen_cardtop: ga_desc's VHDL moves from a one-line Python literal to tools/cardtop/ga_desc.vhd.in (byte-identical output)"
```

- [ ] **Step 2: Save the `ga_desc` edit**

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_ga_desc_t4.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 4: ga_desc drives the copy-in and the drain through rtl/a_io.vhd.
Every replacement is anchored and must match exactly once."""
import sys

P = "tools/cardtop/ga_desc.vhd.in"
s = open(P).read()


def once(old, new, what):
    global s
    n = s.count(old)
    if n != 1:
        sys.exit("ANCHOR %s matched %d times" % (what, n))
    s = s.replace(old, new)


def span(start, end, new, what):
    """replace from `start` through the end of `end` (each unique)"""
    global s
    if s.count(start) != 1 or s.count(end) != 1:
        sys.exit("SPAN %s: start x%d end x%d" % (what, s.count(start), s.count(end)))
    i = s.index(start)
    j = s.index(end, i) + len(end)
    s = s[:i] + new + s[j:]


# ---- 1. the y buffer moves into a_io; the job a_io sees is latched into signals
span("    -- ==================================================================\n"
     "    -- THE y BUFFER, STORED ONE BEAT PER WORD.\n",
     '    attribute ram_style of ybw : signal is "block";\n',
     """    -- ==================================================================
    -- THE y BUFFER IS IN rtl/a_io.vhd (plan 2026-11-17-a-job-overhead, R1),
    -- with the copy-in and the drain that read and write the region file.  It
    -- is still one beat per word, written with ONE dynamic index (the reason,
    -- MEASURED 2026-09-16: A_ROWS_IF independent write ports stopped the card
    -- elaborating), and still a signal with ram_style block.  `a_y_addr` is
    -- the tile's BASE row, always a multiple of A_ROWS_IF, so the word index is
    -- an exact division; the mask is not applied because the drain never reads
    -- a masked lane (rows past n_rows exist only in the last tile).
    -- ==================================================================
    constant A_YWORDS : positive := (A_MAXROWS + A_ROWS_IF - 1) / A_ROWS_IF;
    -- the job as a_io sees it: latched at issue, held until the next issue
    signal aj_src, aj_dst : natural range 0 to 255 := 0;
    signal aj_off, aj_rows, aj_cols : natural range 0 to 65535 := 0;
    signal aj_xkeep, aj_ynar, aj_xnar : std_logic := '0';
    signal aj_dst_ok : std_logic := '0';
    signal io_xgo, io_dgo : std_logic := '0';
    signal io_xdone, io_ddone : std_logic;
    signal io_ywe   : std_logic;
    signal io_yword : natural range 0 to A_YWORDS-1;
    signal io_ydata : std_logic_vector(A_ROWS_IF*MANT_W-1 downto 0);
    signal io_xref  : std_logic;
    -- the group read and the activation memory's group write: a_io drives them;
    -- unused until A_X_WIDE (Task 7 routes them to the region file and the engine)
    signal io_gr_en : std_logic;
    signal io_gr_reg : unsigned(7 downto 0);
    signal io_gr_addr : unsigned(GA_W-1 downto 0);
    signal io_xg_we : std_logic;
    signal io_xg_addr : std_logic_vector(15 downto 0);
    signal io_xg_data : std_logic_vector(LANES*MANT_W-1 downto 0);
    signal io_xg_be : std_logic_vector(LANES-1 downto 0);
""", "ybw block")

# ---- 2. the instance and the y-beat write, beside the adapter
once("""    ap : process(clk) is
      type st_t is (S_IDLE, S_XRD, S_GO, S_RUN, S_SDRAIN, S_DRAIN, S_DONE);""",
     """    -- The y beats go straight into a_io's buffer on the cycle they arrive, as
    -- they went into `ybw` before (no added latency between the last beat and
    -- A's done).  A beat past the buffer is dropped here and reported below.
    io_yword <= to_integer(unsigned(a_y_addr)) / A_ROWS_IF
                when to_integer(unsigned(a_y_addr)) / A_ROWS_IF < A_YWORDS else 0;
    io_ywe   <= a_y_we and aj_dst_ok
                when to_integer(unsigned(a_y_addr)) / A_ROWS_IF < A_YWORDS else '0';
    gyd : for rr in 0 to A_ROWS_IF-1 generate
      io_ydata((rr+1)*MANT_W-1 downto rr*MANT_W) <= a_y_data(rr*64+MANT_W-1 downto rr*64);
    end generate;

    -- THE COPY-IN AND THE DRAIN (plan 2026-11-17-a-job-overhead, ruling R1).
    -- The ordering rule above is a_io's contract: x_done rises on the edge the
    -- activation memory samples the last x write, and S_GO is entered only after.
    u_io : entity work.a_io
      generic map (
        NREGION => NREGION, REGMAX => REGMAX, LANES => LANES, MANT_W => MANT_W,
        GA_W => GA_W, ROWS_IF => A_ROWS_IF, MAXROWS => A_MAXROWS, MAXCOLS => REGMAX,
        A_DRAIN_WIDE => A_DRAIN_WIDE, A_X_KEEP => false, A_X_WIDE => false,
        X_PIPE => 1)
      port map (
        clk => clk, rst => rst, tok_go => go,
        j_src => aj_src, j_dst => aj_dst, j_off => aj_off, j_rows => aj_rows,
        j_cols => aj_cols, j_xkeep => aj_xkeep, j_ynarrow => aj_ynar,
        j_xnarrow => aj_xnar,
        x_go => io_xgo, x_done => io_xdone, d_go => io_dgo, d_done => io_ddone,
        yw_we => io_ywe, yw_word => io_yword, yw_data => io_ydata,
        er_en => ur_en(U_A), er_reg => ur_reg(U_A), er_addr => ur_addr(U_A),
        el_rdata => el_rdata,
        ew_en => uw_en(U_A), ew_reg => uw_reg(U_A), ew_addr => uw_addr(U_A),
        ew_data => uw_data(U_A),
        gr_en => io_gr_en, gr_reg => io_gr_reg, gr_addr => io_gr_addr,
        x_rdata => x_rdata,
        gw_we => aw_we, gw_reg => aw_reg, gw_addr => aw_addr, gw_be => aw_be,
        gw_data => aw_data,
        t_el_we => el_we, t_el_wreg => el_wreg, t_g_we => w_we, t_g_wreg => cm_regd,
        xw_we => xw_we, xw_addr => xw_addr, xw_data => xw_data,
        xg_we => io_xg_we, xg_addr => io_xg_addr, xg_data => io_xg_data,
        xg_be => io_xg_be,
        f_xkeep_ref => io_xref, fault_clr => '0');

    ap : process(clk) is
      type st_t is (S_IDLE, S_XRD, S_GO, S_RUN, S_SDRAIN, S_DRAIN, S_DONE);""",
     "instance")

# ---- 3. the process's variables and defaults
once("""      -- `yb` is gone; it is the signal `ybw` declared above this process.
      variable j_src, j_dst, j_off, j_rows, j_cols : natural := 0;
      variable k, r : natural := 0;
      -- The write-side beat index, and the read-side cursor pair.  `rword` and
      -- `rlane` exist so S_DRAIN never divides: `r` rises by one and they
      -- track it, exactly as `zword`/`zlane` do for `zb`.
      variable w     : natural;
      variable ywstg : std_logic_vector(A_ROWS_IF*MANT_W-1 downto 0);
      variable rword : natural range 0 to A_YWORDS-1 := 0;
      variable rlane : natural range 0 to A_ROWS_IF-1 := 0;
      -- The wide drain's lane offset inside the LANES-wide group.
      variable lane0 : natural range 0 to LANES-1 := 0;
    begin
      if rising_edge(clk) then
        ur_en(U_A) <= '0';
        uw_en(U_A) <= '0';
        aw_we      <= '0';
        xw_we      <= '0';
        smp_be_we  <= '0';""",
     """      variable j_dst : natural := 0;
      -- the beat index of `a_y_addr`, for the past-the-buffer check
      variable w     : natural;
    begin
      if rising_edge(clk) then
        io_xgo     <= '0';
        io_dgo     <= '0';
        smp_be_we  <= '0';""",
     "variables")

# ---- 4. the issue latch
once("""          if job_issue_oh(U_A) = '1' then
            j_src  := to_integer(job_src(6 downto 0));
            j_dst  := to_integer(job_dst(6 downto 0));
            j_off  := to_integer(job_dst_off(15 downto 0));
            j_rows := to_integer(job_n_rows(15 downto 0));
            j_cols := to_integer(job_n_cols(15 downto 0));
            ep     <= job_epoch;
            rdy    <= '0';
            k      := 0;
            st     := S_XRD;""",
     """          if job_issue_oh(U_A) = '1' then
            j_dst   := to_integer(job_dst(6 downto 0));
            aj_src  <= to_integer(job_src(6 downto 0));
            aj_dst  <= j_dst;
            aj_off  <= to_integer(job_dst_off(15 downto 0));
            aj_rows <= to_integer(job_n_rows(15 downto 0));
            aj_cols <= to_integer(job_n_cols(15 downto 0));
            -- FLG_X_KEEP, FLG_Y_NARROW, FLG_X_NARROW (llama_map_pkg); inert in
            -- a_io unless its lever is built (A_X_KEEP, A_DRAIN_WIDE, A_X_WIDE)
            aj_xkeep <= job_flags(4);
            aj_ynar  <= job_flags(5);
            aj_xnar  <= job_flags(6);
            if j_dst < NREGION then aj_dst_ok <= '1'; else aj_dst_ok <= '0'; end if;
            ep     <= job_epoch;
            rdy    <= '0';
            io_xgo <= '1';
            st     := S_XRD;""",
     "issue")

# ---- 5. the y beat: a_io writes it; the past-the-buffer report stays here
once("""            w := to_integer(unsigned(a_y_addr)) / A_ROWS_IF;
            if j_dst < NREGION then
              if w < A_YWORDS then
                for rr in 0 to A_ROWS_IF-1 loop
                  ywstg((rr+1)*MANT_W-1 downto rr*MANT_W)
                    := a_y_data(rr*64+MANT_W-1 downto rr*64);
                end loop;
                ybw(w) <= ywstg;
              else""",
     """            w := to_integer(unsigned(a_y_addr)) / A_ROWS_IF;
            if j_dst < NREGION then
              if w < A_YWORDS then
                null;                 -- written by a_io (io_ywe)
              else""",
     "y beat")

# ---- 6. S_XRD waits for a_io
span("            when S_XRD =>\n              if k < j_cols then\n",
     "              if k = j_cols+1 then\n                k := 0;\n                st := S_GO;\n"
     "              else\n                k := k + 1;\n              end if;\n",
     """            when S_XRD =>
              -- a_io copies x (or keeps it); every element is in A when this rises
              if io_xdone = '1' then
                st := S_GO;
              end if;
""", "S_XRD")
once("              -- already in A: S_XRD ran to k = j_cols+1.\n",
     "              -- already in A: a_io raised x_done.\n", "S_GO comment")

# ---- 7. both entries into S_DRAIN start a_io's drain
if s.count("                  r := 0; st := S_DRAIN;\n") != 2:
    sys.exit("ANCHOR S_DRAIN entries: %d" % s.count("                  r := 0; st := S_DRAIN;\n"))
s = s.replace("                  r := 0; st := S_DRAIN;\n",
              "                  io_dgo <= '1'; st := S_DRAIN;\n")

# ---- 8. S_DRAIN waits for a_io
span("            when S_DRAIN =>\n              -- PATH-INDEPENDENT RESET.",
     "                if r = j_rows-1 then st := S_DONE; else r := r + 1; end if;\n"
     "              end if;\n",
     """            when S_DRAIN =>
              -- a_io drains the y buffer (wide when A_DRAIN_WIDE and the job
              -- allows it, else one row per cycle); the last write is out
              if io_ddone = '1' then
                st := S_DONE;
              end if;
""", "S_DRAIN")

# ---- 9. the sampler base advances by the job's rows (was the variable j_rows)
once("                  smp_base <= smp_base + j_rows;\n",
     "                  smp_base <= smp_base + aj_rows;\n", "smp_base")

open(P, "w").write(s)
print("EDIT_GA_DESC_T4 OK")
```

- [ ] **Step 3: Apply, add `a_io` to the card source lists, regenerate**

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_t4_srcs.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 4: rtl/a_io.vhd joins the card's source lists (fk33_llama_top
instantiates it): gen_pcieep.py's CARD_SRCS (the FK33 build; regenerate
hw/fk33/build_fk33_pcieep.tcl) and build_card.tcl's CARD_2008 (the JC build), which are
kept in step by hand.  Without it gen_pcieep.py refuses: "a_io (from fk33_llama_top.vhd)
... declared by NO listed source" (MEASURED in the plan's scratch tree)."""
import sys


def edit(path, old, new):
    s = open(path).read()
    if s.count(old) != 1:
        sys.exit("ANCHOR in %s matched %d" % (path, s.count(old)))
    open(path, "w").write(s.replace(old, new))


edit("hw/fk33/gen_pcieep.py", '''    "a_desc_adapter.vhd", "a_job_counter.vhd",
''', '''    "a_desc_adapter.vhd", "a_job_counter.vhd",
    # plan 2026-11-17-a-job-overhead (R1): ga_desc's copy-in and drain, instantiated by
    # fk33_llama_top; ieee only, so its place in the order is free
    "a_io.vhd",
''')
edit("hw/jc/card/build_card.tcl",
     "  rtl/bc_port_grant.vhd rtl/a_desc_adapter.vhd rtl/a_job_counter.vhd rtl/attn_emit.vhd\n",
     "  rtl/bc_port_grant.vhd rtl/a_desc_adapter.vhd rtl/a_job_counter.vhd rtl/a_io.vhd rtl/attn_emit.vhd\n")
print("EDIT_T4_SRCS OK")
```

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_ga_desc_t4.py
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_t4_srcs.py
python3 tools/gen_cardtop.py | tail -1
python3 tools/gen_cardtop.py --check --bench | tail -1
env -u FK33_ENG -u FK33_MODEL FK33_CARD=1 FK33_CB_STYLE=distributed FK33_ENG_CORE_MHZ=75 \
  python3 hw/fk33/gen_pcieep.py 2>&1 | tail -2
python3 hw/fk33/gen_pcieep.py --check 2>&1 | tail -1
python3 hw/fk33/gen_fk33_card.py --check | tail -2
git diff --stat
```
Expected: `EDIT_GA_DESC_T4 OK`, `EDIT_T4_SRCS OK`; `rtl/fk33_llama_top.vhd` regenerated (8,553 lines, MEASURED); `GEN_CARDTOP_CHECK: OK`; `PCIEEP_CHECK: PASS`; `FK33_CARD_CHECK: OK` twice (no card port changed). The `build_fk33_pcieep.tcl` diff is exactly: one `add_files ... rtl/a_io.vhd`, its `FILE_TYPE {VHDL 2008}` line, `a_io.vhd` in the 2008 `foreach` list, and `FK33_CARD 52 sources` (was 51). Anything else means the generator saw a different environment: stop.

- [ ] **Step 4: The card-top rows**

Run: `REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t4_ct bash sim/regress.sh --only cardtop --keep 2>&1 | grep -E '^(PASS|FAIL)|OVERALL'`
Expected: `sim:cardtop`, `sim:tb_fk33_cardtop_adesc`, `sim:tb_fk33_cardtop_ident`, `sim:tb_fk33_cardtop_normhbm` all PASS, `OVERALL PASS 4`. (`--only` is a substring; `cardtop` matches all four.)

What this does NOT prove, said plainly (spec 5.2): `ga_desc`'s FSM around `a_io` has no GHDL value bench on the card top. `tb_fk33_cardtop_adesc` proves the outputs are driven; the values on the card are proven by silicon K1 (Task 12, program `p0` runs exactly these narrow paths).

- [ ] **Step 5: The full gate**

`ga_desc` is in the card top every card build reads. The full gate at `--jobs 1` peaks at 2.13 GiB; it takes hours.
```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t4_full bash sim/regress.sh 2>&1 \
  | tee /mnt/storage/fk33_builds/scratch/ajo/t4_full.log | grep -E '^ OVERALL|^ REGRESSION'
```
Expected: `REGRESSION: PASS`. A failure in a file this task did not touch is machine contention until shown otherwise: rerun that row alone on a quiet box; if it still fails, run it at the parent commit in a `git worktree add /mnt/storage/fk33_builds/scratch/ajo/t4_parent <parent sha>`. A row that fails on both is not this task's.

- [ ] **Step 6: Commit**

```bash
git add tools/cardtop/ga_desc.vhd.in rtl/fk33_llama_top.vhd hw/fk33/gen_pcieep.py \
        hw/fk33/build_fk33_pcieep.tcl hw/jc/card/build_card.tcl
git commit -m "R1: ga_desc's x copy-in and y drain through rtl/a_io.vhd, every lever off; a_io in the card source lists"
```
(`hw/fk33/fk33_pcieep.xdc` is regenerated too; add it only if `git diff` shows it changed.)

---

### Task 5: The descriptor flags and F2's program side (`--x-keep`, `--a-narrow`, C10)

Host-side only plus two comment-level RTL changes (the flag constants in the package and the fetch's field comment; the fetch does not check bits 4 to 6, so nothing in the RTL behaves differently). A subagent may do this task.

**Files:**
- Modify: `rtl/llama_map_pkg.vhd` (after `FLG_E_NEXT`), `rtl/seq_desc_fetch.vhd` (the flags field comment)
- Modify: `tools/gen_layer_program.py` (constants, `mark_x_keep`, the CLI, application before the encoder, the JSON)
- Modify: `tools/dprog_oracle.py` (`rtl_flag`, `check_xkeep` as C10, `Oracle.run` calls it, `--xkeep-only`, `_Ck`, `xkeep_main`)
- Modify: `tools/dprog_mutate.py` (rows `x01` to `x05`, `--xkeep-only DTBL`; `--prog` no longer required on its own)

**Interfaces:**
- Consumes: nothing from Tasks 3 and 4 (independent of them; ordered after for the anchors).
- Produces: `FLG_X_KEEP = 16`, `FLG_Y_NARROW = 32`, `FLG_X_NARROW = 64` in `rtl/llama_map_pkg.vhd` (read by `dprog_oracle.rtl_flag(name)`); `gen_layer_program.py --x-keep` and `--a-narrow {none,x,y,xy}`; the log line `gen_layer_program: X_KEEP <k> of <n> A jobs flagged`; `dprog_oracle.py --d-table F --xkeep-only` printing `^DPROG_XKEEP steps .. a_jobs .. flagged .. allowed_unflagged .. ` and `^DPROG_ORACLE: PASS|FAIL`; `dprog_oracle.check_xkeep(steps, ck) -> (flagged, allowed_unflagged, a_jobs, n_xnarrow, n_ynarrow)`; `dprog_mutate.py --xkeep-only DTBL` printing `^XKEEP_MUTANTS killed <k> not_killed <n>`. Tasks 10 and 12 use all of these.
- The rule (spec 2.2, both sides): flag A job j iff the previous A job of the same token has the same `src` and `n_cols`, and no step since, including that job's own `dst`, names `src` as its destination.

- [ ] **Step 1: Save the edit scripts**

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_flags_t5.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 5: descriptor flag bits 4..6 (FLG_X_KEEP, FLG_Y_NARROW,
FLG_X_NARROW) in the RTL package, the fetch's field comment, the generator (--x-keep,
--a-narrow) and the sequence oracle (C10).  Run from the repo root."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("rtl/llama_map_pkg.vhd", [
    ("flags", "  constant FLG_E_NEXT : natural := 8;\n",
     """  constant FLG_E_NEXT : natural := 8;
  -- A jobs only (plan 2026-11-17-a-job-overhead).  An A unit built without the matching
  -- lever ignores the bit; seq_desc_fetch does not refuse unknown bits, so an old
  -- program on a new bitstream never skips and a new program on an old one copies.
  --   FLG_X_KEEP    x is the previous A job's x: skip the copy if rtl/a_io.vhd's record
  --                 confirms it (F2); a flag it cannot confirm is copied and faulted
  --   FLG_Y_NARROW  drain y one row per cycle even on an A_DRAIN_WIDE card (F1 off)
  --   FLG_X_NARROW  copy x one element per cycle even on an A_X_WIDE card (F3 off)
  constant FLG_X_KEEP   : natural := 16;
  constant FLG_Y_NARROW : natural := 32;
  constant FLG_X_NARROW : natural := 64;
"""),
])
edit("rtl/seq_desc_fetch.vhd", [
    ("doc", "--         bit 2 cb_load, bit 3 an E step follows this job (NCARDS > 1).\n",
     "--         bit 2 cb_load, bit 3 an E step follows this job (NCARDS > 1),\n"
     "--         A jobs: bit 4 x keep, bit 5 y narrow, bit 6 x narrow (llama_map_pkg;\n"
     "--         read by rtl/a_io.vhd, not checked here).\n"),
])
edit("tools/gen_layer_program.py", [
    ("consts", "FLG_TO_E, FLG_TO_SMP, FLG_CB, FLG_E_NEXT = 1, 2, 4, 8\n",
     """FLG_TO_E, FLG_TO_SMP, FLG_CB, FLG_E_NEXT = 1, 2, 4, 8
# A jobs only, rtl/llama_map_pkg.vhd (plan 2026-11-17-a-job-overhead)
FLG_X_KEEP, FLG_Y_NARROW, FLG_X_NARROW = 16, 32, 64
A_NARROW = {"none": 0, "x": FLG_X_NARROW, "y": FLG_Y_NARROW,
            "xy": FLG_X_NARROW | FLG_Y_NARROW}
"""),
    ("func", "# ============================================================== the encoder\n",
     '''def mark_x_keep(sel):
    """FLG_X_KEEP on A job j iff the previous A job of the same token read the same
    source region with the same n_cols, and no step from that job up to j-1 names the
    region as its destination (a step writes only the region it names,
    rtl/seq_region_lock.vhd header).  Then A's activation memory still holds this x.
    rtl/a_io.vhd keeps its own record and copies anyway when it disagrees;
    tools/dprog_oracle.py C10 re-derives the rule from the emitted bytes.  Runs on the
    FINAL step list (after --upto, --close-token and every probe), so a truncated
    program's flags are a prefix of the full program's.  Returns the count flagged."""
    last, written, n = None, set(), 0
    for st in sel:
        if st.opcode == OP_END_TOKEN:
            last, written = None, set()
            continue
        if st.opcode == OP_A_JOB:
            if last == (st.src, st.n_cols) and st.src < NREGION and st.src not in written:
                st.flags |= FLG_X_KEEP
                n += 1
            last, written = (st.src, st.n_cols), set()
        if st.dst < NREGION:
            written.add(st.dst)
    return n


# ============================================================== the encoder
'''),
    ("cli", """    ap.add_argument("--close-token", action="store_true",""",
     """    ap.add_argument("--x-keep", action="store_true",
                    help="set FLG_X_KEEP on every A job whose x is the previous A "
                         "job's (plan 2026-11-17-a-job-overhead F2); a card built "
                         "without A_X_KEEP ignores it")
    ap.add_argument("--a-narrow", choices=sorted(A_NARROW), default="none",
                    help="force the narrow x copy (x), y drain (y) or both (xy) on "
                         "every A job: per-fix attribution and the value fallback")
    ap.add_argument("--close-token", action="store_true","""),
    ("apply", "    words = []\n    for st in sel:\n",
     """    if a.x_keep:
        nk = mark_x_keep(sel)
        sys.stderr.write("gen_layer_program: X_KEEP %d of %d A jobs flagged\\n"
                         % (nk, sum(1 for st in sel if st.opcode == OP_A_JOB)))
    if A_NARROW[a.a_narrow]:
        for st in sel:
            if st.opcode == OP_A_JOB:
                st.flags |= A_NARROW[a.a_narrow]
        sys.stderr.write("gen_layer_program: A_NARROW %s on every A job\\n" % a.a_narrow)

    words = []
    for st in sel:
"""),
    ("json", "                        tensor=st.tensor, row_start=st.row_start)\n",
     "                        tensor=st.tensor, row_start=st.row_start,\n"
     "                        flags=st.flags)\n"),
])
edit("tools/dprog_oracle.py", [
    ("helper", "MV4I_HDR_BYTES = 4096", '''def rtl_flag(name, repo=None):
    """A descriptor flag constant, read from rtl/llama_map_pkg.vhd and NOT from the
    generator, so a divergence between the two copies is a failure here."""
    p = os.path.join(repo or os.path.dirname(HERE), "rtl", "llama_map_pkg.vhd")
    with open(p) as fh:
        m = re.search(r"constant\\s+%s\\s*:\\s*natural\\s*:=\\s*(\\d+)\\s*;" % name, fh.read())
    if not m:
        raise OracleError("%s is not declared in %s" % (name, p))
    return int(m.group(1))


def check_xkeep(steps, ck):
    """C10: FLG_X_KEEP against the program's own dataflow, from the bytes.  A flag is
    allowed on A job j iff the previous A job of the token had the same src and n_cols
    and no step since names src as its destination; it is refused anywhere else, and
    any of bits 4..6 on a non-A step is refused.  An allowed job left unflagged is
    counted, not failed.  Returns (flagged, allowed_unflagged, a_jobs, narrow_x,
    narrow_y)."""
    fk, fy, fx = (rtl_flag("FLG_X_KEEP"), rtl_flag("FLG_Y_NARROW"),
                  rtl_flag("FLG_X_NARROW"))
    last, written = None, set()
    flagged = loose = na = nx = ny = 0
    for d in steps:
        if d.opcode == OP_END_TOKEN:
            last, written = None, set()
        elif d.opcode == OP_A_JOB:
            na += 1
            nx += 1 if d.flags & fx else 0
            ny += 1 if d.flags & fy else 0
            if last != (d.src, d.n_cols):
                why = ("no earlier A job in this token" if last is None else
                       "the previous A job read %s with n_cols %d"
                       % (d.rname(last[0]), last[1]))
            elif d.src >= len(RNAME):
                why = "the source is not a region"
            elif d.src in written:
                why = "%s was written since" % d.rname(d.src)
            else:
                why = None
            if d.flags & fk:
                flagged += 1
                ck(why is None, "C10-xkeep",
                   "step %d: FLG_X_KEEP on %s n_cols %d, but %s"
                   % (d.idx, d.rname(d.src), d.n_cols, why))
            elif why is None:
                loose += 1
            last, written = (d.src, d.n_cols), set()
        else:
            ck(not d.flags & (fk | fx | fy), "C10-flag-op",
               "step %d: an A-only flag (bits 4..6) on a %s" % (d.idx, d.opname))
        if d.opcode != OP_END_TOKEN and d.dst < len(RNAME):
            written.add(d.dst)
    return flagged, loose, na, nx, ny


MV4I_HDR_BYTES = 4096'''),
    ("run", """        self.check_dataflow(pairs)
        if adir:""", """        self.check_dataflow(pairs)
        self.xkeep = check_xkeep(steps, self.ck)
        if adir:"""),
    ("cli", """    ap.add_argument("-v", "--verbose", action="store_true")""",
     """    ap.add_argument("--xkeep-only", action="store_true",
                    help="C6's static format checks and C10 only: no manifest, no "
                         "llama.cpp sequence (any shape, any die's program)")
    ap.add_argument("-v", "--verbose", action="store_true")"""),
    ("main", """    layers = set(a.layer) if a.layer else None
    o = Oracle(a.manifest, verbose=a.verbose)""", """    layers = set(a.layer) if a.layer else None
    if a.xkeep_only:
        return xkeep_main(a)
    o = Oracle(a.manifest, verbose=a.verbose)"""),
    ("xkeep_main", '''def main(argv=None):''', '''class _Ck(object):
    def __init__(self):
        self.fails, self.checks = [], 0

    def ck(self, cond, tag, msg):
        self.checks += 1
        if not cond:
            self.fails.append((tag, msg))
        return cond


def xkeep_main(a):
    try:
        steps = decode_d_table(load_hex_words(a.d_table))
    except OracleError as e:
        print("ORACLE ERROR: %s" % e)
        return 2
    c = _Ck()
    c.ck(bool(steps) and steps[-1].opcode == OP_END_TOKEN, "C6-end",
         "the table does not end with END_TOKEN")
    for d in steps:
        c.ck(d.pad3 == 0, "C6-pad3", "step %d: word 3 pad is not 0" % d.idx)
        c.ck(d.pad7 == 0, "C6-pad7", "step %d: word 7 is not 0" % d.idx)
    f, loose, na, nx, ny = check_xkeep(steps, c.ck)
    print("DPROG_XKEEP steps %d a_jobs %d flagged %d allowed_unflagged %d "
          "narrow_x %d narrow_y %d" % (len(steps), na, f, loose, nx, ny))
    for tag, msg in c.fails[:a.max_report]:
        print("  FAIL %-14s %s" % (tag, msg))
    print("DPROG_ORACLE: %s" % ("PASS" if not c.fails else "FAIL"))
    return 0 if not c.fails else 1


def main(argv=None):'''),
])
print("EDIT_FLAGS_T5 OK")
```

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_mutate_t5.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 5: C10's teeth in tools/dprog_mutate.py.  Run from the repo root."""
import sys

P = "tools/dprog_mutate.py"
s = open(P).read()


def once(old, new, what):
    global s
    if s.count(old) != 1:
        sys.exit("ANCHOR %s matched %d" % (what, s.count(old)))
    s = s.replace(old, new)


once('''def snapshot(d):''', '''# ---- C10 (plan 2026-11-17-a-job-overhead): a FLG_X_KEEP the dataflow does not allow.
# Run on a program generated WITH --x-keep (`--xkeep-only --dtbl FILE`); each row must FAIL
# C10, which reads the flag constant from rtl/llama_map_pkg.vhd, not from the generator.
def _fk():
    return O.rtl_flag("FLG_X_KEEP")


def _flag(p, i, bit):
    p.setw(i, 0, p.w(i, 0) | (bit << 8))


def _a_jobs(p):
    return [d for d in p.steps if d.opcode == O.OP_A_JOB]


def x01_after_norm(p):
    """the first XN consumer after a norm: XN was just rewritten"""
    for k, d in enumerate(p.steps):
        if (k and d.opcode == O.OP_A_JOB and d.src == O.RID["R_XN"]
                and p.steps[k - 1].opcode == O.OP_VEC_NORM):
            return _flag(p, d.idx, _fk())
    raise RuntimeError("no XN consumer right after a norm")


def x02_first_of_token(p):
    """the token's first A job: nothing was copied before it in this token"""
    _flag(p, _a_jobs(p)[0].idx, _fk())


def x03_other_ncols(p):
    """a flagged job whose previous A job now has a different n_cols"""
    aj = _a_jobs(p)
    for k in range(1, len(aj)):
        if aj[k].flags & _fk():
            i = aj[k - 1].idx
            w1 = p.w(i, 1)
            ncols = (w1 >> 32) & 0xFFFFFFFF
            p.setw(i, 1, (w1 & 0xFFFFFFFF) | ((ncols + 32) << 32))
            return
    raise RuntimeError("no flagged A job: generate the program with --x-keep")


def x04_on_norm(p):
    """FLG_X_KEEP on a VEC_NORM, which is not an A job"""
    _flag(p, next(d.idx for d in p.steps if d.opcode == O.OP_VEC_NORM), _fk())


def x05_after_write(p):
    """a job whose source a step since the previous A job writes: the first A job
    reading a region that the step just before it produced (SwiGLU's H, B's Y)"""
    for k, d in enumerate(p.steps):
        if (k and d.opcode == O.OP_A_JOB and not d.flags & _fk()
                and p.steps[k - 1].dst == d.src):
            return _flag(p, d.idx, _fk())
    raise RuntimeError("no A job right after the producer of its source")


XKEEP_MUTATIONS = [
    ("x01 flag on the first XN consumer after a norm", x01_after_norm),
    ("x02 flag on the token's first A job",            x02_first_of_token),
    ("x03 flag with a different n_cols",               x03_other_ncols),
    ("x04 flag on a VEC_NORM",                         x04_on_norm),
    ("x05 flag after its source was produced",         x05_after_write),
]


def xkeep_main(dtbl, only=None):
    import tempfile as _t
    base = O.decode_d_table(O.load_hex_words(dtbl))
    c = O._Ck()
    f, loose, na, _, _ = O.check_xkeep(base, c.ck)
    print("CONTROL (unmutated): flagged %d of %d A jobs, %d FAIL -> %s"
          % (f, na, len(c.fails), "PASS" if not c.fails else "FAIL"))
    if c.fails or f == 0:
        print("control does not pass or carries no flag; the table below would be meaningless")
        return 2
    kills = surv = 0
    for name, fn in XKEEP_MUTATIONS:
        if only and only not in name:
            continue
        d = _t.mkdtemp(prefix="dprog_xk_")
        try:
            shutil.copy(dtbl, os.path.join(d, "d_table.hex"))
            p = Prog(d)
            before = list(p.dw)
            fn(p)
            if p.dw == before:
                v, tags = "NOCHANGE", "the mutation changed no byte"
            else:
                p.flush()
                c = O._Ck()
                O.check_xkeep(O.decode_d_table(O.load_hex_words(p.dpath)), c.ck)
                v = "KILL" if c.fails else "SURVIVE"
                tags = ",".join(sorted(set(t for t, _ in c.fails)))
        finally:
            shutil.rmtree(d, ignore_errors=True)
        kills += v == "KILL"
        surv += v != "KILL"
        print("XKEEP_MUT %-48s %-8s %s" % (name, v, tags))
    print("XKEEP_MUTANTS killed %d not_killed %d" % (kills, surv))
    return 0 if surv == 0 else 1


def snapshot(d):''', "xkeep rows")

once('''    ap.add_argument("--prog", required=True,
                    help="directory holding d_table.hex and a*.hex")''',
     '''    ap.add_argument("--prog", default=None,
                    help="directory holding d_table.hex and a*.hex")
    ap.add_argument("--xkeep-only", dest="xkeep_dtbl", default=None, metavar="DTBL",
                    help="C10's rows only, on this D table (generated with --x-keep)")''',
     "cli")
once('''    a = ap.parse_args(argv)

    o = O.Oracle(a.manifest)''', '''    a = ap.parse_args(argv)
    if a.xkeep_dtbl:
        return xkeep_main(a.xkeep_dtbl, a.only)
    if not a.prog:
        ap.error("--prog is required (or --xkeep-only DTBL)")

    o = O.Oracle(a.manifest)''', "main")
open(P, "w").write(s)
print("EDIT_MUTATE_T5 OK")
```

- [ ] **Step 2: Record today's tables (the byte-identity reference)**

```bash
O=/mnt/storage/fk33_builds/scratch/ajo/t5; mkdir -p $O
MAN0=/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json
MAN1=/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc/manifest.json
FA=(--token --shape 27b --manifest $MAN0 --blocks-range 0:32 --no-lmhead --x-exp 0)
FB=(--token --shape 27b --manifest $MAN1 --blocks-range 33:63 --x-exp 0)
python3 tools/gen_layer_program.py "${FA[@]}" --d-table $O/a0.dtbl --rel-file $O/a0.rel --arena-image $O/a0.arena > /dev/null
python3 tools/gen_layer_program.py "${FB[@]}" --d-table $O/b0.dtbl --rel-file $O/b0.rel --arena-image $O/b0.arena > /dev/null
cmp $O/a0.dtbl /mnt/storage/fk33_builds/jc_nopad_2026-11-16/card0/token.dtbl && \
cmp $O/b0.dtbl /mnt/storage/fk33_builds/jc_nopad_2026-11-16/card1/token.dtbl && echo T5_REF_IS_SILICON
```
Expected: `T5_REF_IS_SILICON`.

- [ ] **Step 3: Apply**

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_flags_t5.py
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_mutate_t5.py
```
Expected: `EDIT_FLAGS_T5 OK`, `EDIT_MUTATE_T5 OK`.

- [ ] **Step 4: Without the new options, nothing changes**

```bash
python3 tools/gen_layer_program.py "${FA[@]}" --d-table $O/a1.dtbl --rel-file $O/a1.rel --arena-image $O/a1.arena > /dev/null
python3 tools/gen_layer_program.py "${FB[@]}" --d-table $O/b1.dtbl --rel-file $O/b1.rel --arena-image $O/b1.arena > /dev/null
for x in dtbl rel arena; do cmp $O/a0.$x $O/a1.$x && cmp $O/b0.$x $O/b1.$x || echo "T5_DIFF $x"; done; echo T5_IDENTITY_DONE
```
Expected: `T5_IDENTITY_DONE` and no `T5_DIFF` line.

- [ ] **Step 5: `--x-keep` on both dies, and C10**

```bash
python3 tools/gen_layer_program.py "${FA[@]}" --x-keep --d-table $O/a3.dtbl --rel-file $O/a3.rel --arena-image $O/a3.arena 2>&1 | grep -E 'X_KEEP'
python3 tools/gen_layer_program.py "${FB[@]}" --x-keep --d-table $O/b3.dtbl --rel-file $O/b3.rel --arena-image $O/b3.arena 2>&1 | grep -E 'X_KEEP'
cmp $O/a0.arena $O/a3.arena && cmp $O/b0.arena $O/b3.arena && cmp $O/a0.rel $O/a3.rel && cmp $O/b0.rel $O/b3.rel && echo T5_ARENA_REL_SAME
python3 tools/dprog_oracle.py --d-table $O/a3.dtbl --xkeep-only | grep -E '^(DPROG_XKEEP|DPROG_ORACLE)'
python3 tools/dprog_oracle.py --d-table $O/b3.dtbl --xkeep-only | grep -E '^(DPROG_XKEEP|DPROG_ORACLE)'
```
Expected: `X_KEEP 174 of 306 A jobs flagged` (die A) and `X_KEEP 176 of 301 A jobs flagged` (die B); `T5_ARENA_REL_SAME`; two `DPROG_XKEEP ... flagged 174 ...` / `flagged 176 ...` lines each followed by `DPROG_ORACLE: PASS` (MEASURED, plan scratch). C10 counts the flags from the BYTES with the constant read from `rtl/llama_map_pkg.vhd`, so the 174/176 agreement is between two independent readings of the rule.

- [ ] **Step 6: C10 has teeth**

```bash
python3 tools/dprog_mutate.py --xkeep-only $O/a3.dtbl | grep -E '^(CONTROL|XKEEP_MUT|XKEEP_MUTANTS)'
python3 tools/dprog_mutate.py --xkeep-only $O/b3.dtbl | grep -E '^(CONTROL|XKEEP_MUT|XKEEP_MUTANTS)'
```
Expected per die: `CONTROL (unmutated): flagged 174 of 306 A jobs, 0 FAIL -> PASS` (176 of 301 on B), five `XKEEP_MUT ... KILL C10-...` rows and `XKEEP_MUTANTS killed 5 not_killed 0` (MEASURED, plan scratch).

- [ ] **Step 7: C1 to C9 are not disturbed by the flags (the 9B, the only whole-model manifest)**

```bash
python3 tools/gen_layer_program.py --token --x-exp 0 --d-table $O/n9.dtbl --rel-file $O/n9.rel > /dev/null
python3 tools/gen_layer_program.py --token --x-exp 0 --x-keep --d-table $O/n9k.dtbl --rel-file $O/n9k.rel 2>&1 | grep -E 'X_KEEP'
python3 tools/dprog_oracle.py --d-table $O/n9.dtbl  --token | tail -2
python3 tools/dprog_oracle.py --d-table $O/n9k.dtbl --token | tail -2
python3 tools/gen_layer_program.py --selfcheck-split | tail -1
```
Expected: `X_KEEP 182 of 311 A jobs flagged`; `505 steps, 6246 checks, 0 FAIL` then `505 steps, 6428 checks, 0 FAIL`, each `DPROG_ORACLE: PASS` (MEASURED, plan scratch); `SPLITPLAN_OK 27b 3 splits`.

- [ ] **Step 8: Commit**

```bash
git add rtl/llama_map_pkg.vhd rtl/seq_desc_fetch.vhd tools/gen_layer_program.py tools/dprog_oracle.py tools/dprog_mutate.py
git commit -m "A flags FLG_X_KEEP/FLG_Y_NARROW/FLG_X_NARROW: gen_layer_program --x-keep/--a-narrow, oracle C10 and its mutation rows"
```

---

### Task 6: F2 on the card top (`A_X_KEEP`, the `err_xkeep_ref` output)

`ga_desc` passes the new card-top generic `A_X_KEEP` (default false) to `a_io`, clears the fault with `seq_rst`, and exposes it as the card output `err_xkeep_ref` (tied low when `A_DESC` is false). The seam wiring is Task 8. A subagent may do this task.

**Files:**
- Modify: `tools/gen_cardtop.py` (GENERIC_ADD text after `A_N_JOBS`; the port before `a_y_we`)
- Modify: `tools/cardtop/ga_desc.vhd.in` (`A_X_KEEP => A_X_KEEP`, `fault_clr => seq_rst`, `err_xkeep_ref <= io_xref`, the `gnd_a` tie)
- Regenerate: `rtl/fk33_llama_top.vhd` (gen_cardtop), `hw/fk33/rtl/fk33_card.vhd` (GENERATED by `hw/fk33/gen_fk33_card.py`, every `FK33_*` unset: the wrapper gains the port)

**Interfaces:**
- Consumes: Task 4's `u_io` instance text (`A_X_KEEP => false,` and `fault_clr => '0');`) and the `gnd_a` line `a_x_we     <= '0';`.
- Produces: `fk33_llama_top` generic `A_X_KEEP : boolean := false` (the last generic until Task 7 adds `A_X_PIPE` after it) and port `err_xkeep_ref : out std_logic` (declared just before `a_y_we`); Task 8 wires it to the seam, Task 7's bench checks it is driven.

- [ ] **Step 1: Save the edit script**

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_f2_top.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 6: A_X_KEEP and the f_xkeep_ref fault on the card top
(tools/gen_cardtop.py and tools/cardtop/ga_desc.vhd.in).  Run from the repo root."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("tools/gen_cardtop.py", [
    ("generic", """    A_N_JOBS : positive := 311
  );\"\"\"""", """    A_N_JOBS : positive := 311;

    -- F2 (plan 2026-11-17-a-job-overhead): rtl/a_io.vhd skips an x copy the program
    -- flags (FLG_X_KEEP) when its own record of A's activation memory confirms it, and
    -- raises err_xkeep_ref on a flag it cannot confirm (and copies anyway).  DEFAULT
    -- FALSE: the flag is ignored and every job copies, as before.
    A_X_KEEP : boolean := false
  );\"\"\""""),
    ("port", """    a_y_we        : in  std_logic := '0';
""", """    -- F2's sticky fault: a FLG_X_KEEP job whose skip the RTL could not confirm (it
    -- copied, so the values are right; the PROGRAM is wrong).  Cleared by seq_rst.
    err_xkeep_ref : out std_logic;
    a_y_we        : in  std_logic := '0';
"""),
])
edit("tools/cardtop/ga_desc.vhd.in", [
    ("generic", "A_X_KEEP => false,", "A_X_KEEP => A_X_KEEP,"),
    ("fault", "        f_xkeep_ref => io_xref, fault_clr => '0');",
     "        f_xkeep_ref => io_xref, fault_clr => seq_rst);\n"
     "    err_xkeep_ref <= io_xref;"),
    ("tie", "    a_x_we     <= '0';\n", "    a_x_we     <= '0';\n    err_xkeep_ref <= '0';\n"),
])
print("EDIT_F2_TOP OK")
```

- [ ] **Step 2: Apply and regenerate**

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_f2_top.py
python3 tools/gen_cardtop.py | tail -1
python3 tools/gen_cardtop.py --check --bench | tail -1
python3 hw/fk33/gen_fk33_card.py 2>&1 | tail -1
python3 hw/fk33/gen_fk33_card.py --check | tail -2
python3 hw/fk33/gen_pcieep.py --check 2>&1 | tail -1
git diff --stat
```
Expected: `EDIT_F2_TOP OK`; `rtl/fk33_llama_top.vhd` 8,564 lines (MEASURED, plan scratch); `GEN_CARDTOP_CHECK: OK`; `FK33_CARD_CHECK: OK` twice; `PCIEEP_CHECK: PASS` (the BD leaves a card OUTPUT unconnected until Task 8, which the FK33_UNCONNECTED check allows: it checks inputs). The `fk33_card.vhd` diff is the new port and its connection only.

- [ ] **Step 3: The card-top rows**

Run: `REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t6_ct bash sim/regress.sh --only cardtop --keep 2>&1 | grep -E '^(PASS|FAIL)|OVERALL'`
Expected: `OVERALL PASS 4`.

- [ ] **Step 4: Commit**

```bash
git add tools/gen_cardtop.py tools/cardtop/ga_desc.vhd.in rtl/fk33_llama_top.vhd hw/fk33/rtl/fk33_card.vhd
git commit -m "F2 on the card top: A_X_KEEP into a_io, the err_xkeep_ref fault (sticky, cleared by seq_rst)"
```

---

### Task 7: F3, the x group port from the region file to A's activation memory (and spec M5)

Unit A becomes the region file's group READ port's third client (`rgmux`, `greq` in `rtl/llama_top.vhd`; `cm_rega` in the card top selects A's source region); `a_io`'s wide copy drives a new fixed-width card output `a_x_g*`; the engine carries it through `X_PIPE` registers to `matvec_int4_desc_axi` (`A_X_WIDE`, tiled arm only, `XW_NEEDS` refuses the rest) and down `mv4i_tiled` and `mv4i_tcore` to `act_mem_dp`'s group port. A subagent may do this task.

**Files:**
- Modify: `rtl/llama_top.vhd` (generic `A_X_WIDE` after `A_DRAIN_WIDE`; signals `ar_en`, `ar_reg`, `ar_addr` after `aw_data`; the `rgmux` A arm; `greq`'s `ar_sel` assertion and read arm). Hand-written, but an INPUT of `tools/gen_cardtop.py`: regenerate after editing.
- Modify: `tools/gen_cardtop.py` (`cm_rega` mux; generic `A_X_PIPE`; ports `a_x_gwe`, `a_x_gaddr(15:0)`, `a_x_gdata(127:0)`, `a_x_gbe(7:0)`), `tools/cardtop/ga_desc.vhd.in` (`A_X_WIDE => A_X_WIDE, X_PIPE => A_X_PIPE`, `gr_* => ar_*`, `xg_* => a_x_g*`, `CHK_A_X_WIDTH`, the `gnd_a` ties)
- Modify: `rtl/mv4i_tcore.vhd`, `rtl/mv4i_tiled.vhd` (both instance maps), `rtl/matvec_int4_desc_axi.vhd` (generic `A_X_WIDE`, ports, `XW_NEEDS`, `xg_we_i`, the component, the assertion, the tiled map)
- Modify: `hw/fk33/gen_fk33_engine.py` (generics `A_X_WIDE`, `X_PIPE` ABOVE `FAST_POP`; ports `d_x_g*`; the X_PIPE stages; the `eng` maps)
- Regenerate: `rtl/fk33_llama_top.vhd`, `hw/fk33/rtl/fk33_engine.vhd`, `hw/fk33/rtl/fk33_card.vhd`
- Modify: `sim/tb_matvec_fk33_desc.vhd` (generic `XG`, the group load), `sim/regress.sh` (the new row's five entries); Create: `sim/tb_matvec_fk33_desc_tiled_xg.vhd`
- Modify: `sim/tb_fk33_cardtop_adesc.vhd` (both levers built; driven-ness of the five new outputs)
- Modify: `sim/mutate_a_drain_wide.sh` (rows `M10_wgmux_arm` trio and `M10b`)

**Interfaces:**
- Consumes: Task 3's `a_io` ports `gr_*`, `xg_*`; `act_mem_dp`'s group port; Task 6's `A_X_KEEP` generic text.
- Produces: `fk33_llama_top` generics `A_X_WIDE : boolean := false` (from llama_top), `A_X_PIPE : natural := 1` (last); ports `a_x_gwe : out std_logic`, `a_x_gaddr : out std_logic_vector(15 downto 0)`, `a_x_gdata : out std_logic_vector(127 downto 0)`, `a_x_gbe : out std_logic_vector(7 downto 0)`; `fk33_engine` generics `A_X_WIDE : boolean := false`, `X_PIPE : natural := 1`, ports `d_x_gwe`, `d_x_gaddr(15:0)`, `d_x_gdata(127:0)`, `d_x_gbe(7:0)` (all defaulted, inert unless `A_X_WIDE`); `matvec_int4_desc_axi` generic `A_X_WIDE` and ports `x_gwe, x_gaddr(15:0), x_gdata(127:0), x_gbe(7:0)`; same ports on `mv4i_tiled` and `mv4i_tcore`. Task 8 wires `a_x_g*` to `d_x_g*` and sets `CONFIG.A_X_WIDE`.

- [ ] **Step 1: Save the edit scripts**

`/mnt/storage/fk33_builds/scratch/ajo/edit_f3_top.py` (llama_top, gen_cardtop, the ga_desc template):

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 7: unit A as the group READ port's third client (rtl/llama_top.vhd),
the card top's x group port and A_X_WIDE plumbing (tools/gen_cardtop.py and
tools/cardtop/ga_desc.vhd.in).  Run from the repo root.  Every anchor must match once."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


# ---------------------------------------------------------------- rtl/llama_top.vhd
edit("rtl/llama_top.vhd", [
    ("generic", "    A_DRAIN_WIDE : boolean := false;\n",
     """    A_DRAIN_WIDE : boolean := false;

    -- UNIT A's x COPY ON THE GROUP READ PORT: plan 2026-11-17-a-job-overhead, F3.
    -- TRUE makes unit A the group READ port's third client (`rgmux`, `greq`), driven by
    -- the card's `ga_desc` through rtl/a_io.vhd.  Nothing in this file drives `ar_*`:
    -- `ga_real` copies x one element per cycle and ignores the generic, so llama_top's
    -- own configurations are unchanged whatever its value.  DEFAULT FALSE.
    A_X_WIDE : boolean := false;
"""),
    ("signals", """  signal aw_data : std_logic_vector(LANES*MANT_W-1 downto 0)
                 := (others => '0');
""", """  signal aw_data : std_logic_vector(LANES*MANT_W-1 downto 0)
                 := (others => '0');
  -- Unit A's group-READ face, driven by the card's a_io when A_X_WIDE (F3).  Tied off
  -- here, like `aw_*`, so every other configuration presents a constant to `rgmux`.
  signal ar_en   : std_logic := '0';
  signal ar_reg  : unsigned(7 downto 0) := (others => '0');
  signal ar_addr : unsigned(GA_W-1 downto 0) := (others => '0');
"""),
    ("rgmux", """  rgmux : process(act_unit, act_vop, swr_en, swr_addr, vrd_en, vrd_addr) is
  begin
    if SWG_WIDE and act_unit = U_V and act_vop = V_SWG then""",
     """  rgmux : process(act_unit, act_vop, swr_en, swr_addr, vrd_en, vrd_addr,
                  ar_en, ar_addr) is
  begin
    if A_X_WIDE and act_unit = U_A then
      r_en   <= ar_en;
      r_addr <= ar_addr;
    elsif SWG_WIDE and act_unit = U_V and act_vop = V_SWG then"""),
    ("greq sel", """    variable a_sel, s_sel : boolean;
  begin
    if rising_edge(clk) then
      a_sel := A_DRAIN_WIDE and act_unit = U_A;""",
     """    variable a_sel, s_sel, ar_sel : boolean;
  begin
    if rising_edge(clk) then
      a_sel := A_DRAIN_WIDE and act_unit = U_A;
      ar_sel := A_X_WIDE and act_unit = U_A;
      assert not (ar_en = '1' and not ar_sel)
        report "llama_top: unit A requested the group READ port while the mux was "
             & "pointing elsewhere.  A's x copy reads another client's address."
        severity failure;"""),
    ("greq read arm", """        if swr_en = '1' then
          assert r_en = '1' and r_addr = swr_addr""",
     """        if ar_en = '1' then
          assert r_en = '1' and r_addr = ar_addr
            report "llama_top: unit A was the only client requesting the group "
                 & "READ port and the port is not carrying its address."
            severity failure;
        elsif swr_en = '1' then
          assert r_en = '1' and r_addr = swr_addr"""),
])

# ---------------------------------------------------------------- tools/gen_cardtop.py
edit("tools/gen_cardtop.py", [
    ("cm_rega", """  cm_rega <= "0" & v_reg_a(6 downto 0);
""", """  -- unit A's x copy names its own source region on the group read port, F3 of
  -- plan 2026-11-17-a-job-overhead; every other cycle it is the D-vec operand
  cm_rega <= "0" & ar_reg(6 downto 0) when A_X_WIDE and act_unit = U_A
             else "0" & v_reg_a(6 downto 0);
"""),
    ("generic", """    A_X_KEEP : boolean := false
  );\"\"\"""", """    A_X_KEEP : boolean := false;

    -- Register stages the ENGINE puts on its x group port: fk33_engine X_PIPE, plan
    -- 2026-11-17-a-job-overhead F3.  a_io raises x_done only after them, so this must
    -- equal the engine's; hw/jc/card/test_gen_jc_card.py pins the two defaults equal.
    A_X_PIPE : natural := 1
  );\"\"\""""),
    ("ports", """    a_x_wdata     : out std_logic_vector(15 downto 0);
    -- THE LIVE x EXPONENT.""", """    a_x_wdata     : out std_logic_vector(15 downto 0);
    -- THE x GROUP WRITE (F3, plan 2026-11-17-a-job-overhead): LANES = 8 elements of
    -- group `a_x_gaddr` per cycle, lane l written iff a_x_gbe(l).  FIXED widths, as
    -- every BD port here (an expression over generics is IP_Flow 19-627); 128 = LANES *
    -- MANT_W on the card, pinned by CHK_A_X_WIDTH when A_X_WIDE.  Driven only by ga_desc.
    a_x_gwe       : out std_logic;
    a_x_gaddr     : out std_logic_vector(15 downto 0);
    a_x_gdata     : out std_logic_vector(127 downto 0);
    a_x_gbe       : out std_logic_vector(7 downto 0);
    -- THE LIVE x EXPONENT."""),
])

# ---------------------------------------------------------------- the ga_desc template
edit("tools/cardtop/ga_desc.vhd.in", [
    ("generics", """A_X_KEEP => A_X_KEEP, A_X_WIDE => false,
        X_PIPE => 1)""", """A_X_KEEP => A_X_KEEP, A_X_WIDE => A_X_WIDE,
        X_PIPE => A_X_PIPE)"""),
    ("ports", """        gr_en => io_gr_en, gr_reg => io_gr_reg, gr_addr => io_gr_addr,""",
     """        gr_en => ar_en, gr_reg => ar_reg, gr_addr => ar_addr,"""),
    ("xg", """        xg_we => io_xg_we, xg_addr => io_xg_addr, xg_data => io_xg_data,
        xg_be => io_xg_be,""", """        xg_we => a_x_gwe, xg_addr => a_x_gaddr, xg_data => a_x_gdata,
        xg_be => a_x_gbe,"""),
    ("decls", """    -- the group read and the activation memory's group write: a_io drives them;
    -- unused until A_X_WIDE (Task 7 routes them to the region file and the engine)
    signal io_gr_en : std_logic;
    signal io_gr_reg : unsigned(7 downto 0);
    signal io_gr_addr : unsigned(GA_W-1 downto 0);
    signal io_xg_we : std_logic;
    signal io_xg_addr : std_logic_vector(15 downto 0);
    signal io_xg_data : std_logic_vector(LANES*MANT_W-1 downto 0);
    signal io_xg_be : std_logic_vector(LANES-1 downto 0);
""", """    -- F3's fixed port widths are LANES * MANT_W = 128 and LANES = 8 on the card
    constant CHK_A_X_WIDTH : natural :=
      0 - boolean'pos(A_X_WIDE) * (abs (LANES * MANT_W - 128) + abs (LANES - 8));
"""),
    ("tie", """    a_x_wdata  <= (others => '0');""", """    a_x_wdata  <= (others => '0');
    a_x_gwe    <= '0';
    a_x_gaddr  <= (others => '0');
    a_x_gdata  <= (others => '0');
    a_x_gbe    <= (others => '0');"""),
])
print("EDIT_F3_TOP OK")
```

`/mnt/storage/fk33_builds/scratch/ajo/edit_f3_eng.py` (the tiled array and desc_axi):

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 7: the x GROUP write through subsystem A's descriptor plane:
rtl/mv4i_tcore.vhd -> rtl/mv4i_tiled.vhd -> rtl/matvec_int4_desc_axi.vhd (A_X_WIDE, tiled
arm only).  Run from the repo root.  Every anchor must match the stated number of times."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new, n_want in pairs:
        n = s.count(old)
        if n != n_want:
            sys.exit("ANCHOR %s in %s matched %d times, want %d" % (what, path, n, n_want))
        s = s.replace(old, new)
    open(path, "w").write(s)


XG_PORTS = """    -- the x GROUP write (plan 2026-11-17-a-job-overhead F3): 8 elements of group
    -- x_gaddr, lane l iff x_gbe(l), on clk; never in the same cycle as x_we
    x_gwe     : in  std_logic := '0';
    x_gaddr   : in  std_logic_vector(15 downto 0) := (others => '0');
    x_gdata   : in  std_logic_vector(127 downto 0) := (others => '0');
    x_gbe     : in  std_logic_vector(7 downto 0) := (others => '0');
"""

edit("rtl/mv4i_tcore.vhd", [
    ("ports", """    x_we : in std_logic;
    x_waddr, x_wdata : in std_logic_vector(15 downto 0);
""", """    x_we : in std_logic;
    x_waddr, x_wdata : in std_logic_vector(15 downto 0);
""" + XG_PORTS, 1),
    ("xmem", """    generic map(ELEMS => MAXCOLS, BLK => BLK, W => 16)
    port map(wclk => clk, we => x_we, waddr => x_waddr(XA-1 downto 0), wdata => x_wdata,
""", """    generic map(ELEMS => MAXCOLS, BLK => BLK, W => 16, GL => 8)
    port map(wclk => clk, we => x_we, waddr => x_waddr(XA-1 downto 0), wdata => x_wdata,
             gwe => x_gwe, gaddr => x_gaddr, gdata => x_gdata, gbe => x_gbe,
""", 1),
])

edit("rtl/mv4i_tiled.vhd", [
    ("ports", """    x_we      : in  std_logic;
    x_waddr   : in  std_logic_vector(15 downto 0);
    x_wdata   : in  std_logic_vector(15 downto 0);
""", """    x_we      : in  std_logic;
    x_waddr   : in  std_logic_vector(15 downto 0);
    x_wdata   : in  std_logic_vector(15 downto 0);
""" + XG_PORTS, 1),
    ("maps", "cb_data => cb_data, x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,\n",
     "cb_data => cb_data, x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,\n"
     "               x_gwe => x_gwe, x_gaddr => x_gaddr, x_gdata => x_gdata, x_gbe => x_gbe,\n",
     2),
])

edit("rtl/matvec_int4_desc_axi.vhd", [
    ("generic", """    A_CLK_SPLIT : boolean := false;
    C_S_AXI_DATA_WIDTH : integer := 32;""", """    A_CLK_SPLIT : boolean := false;
    -- the x GROUP write port (plan 2026-11-17-a-job-overhead F3): x_g* write 8 elements a
    -- cycle into the tiled array's activation memory.  A_TILED only (XW_NEEDS refuses it
    -- on matvec_int4, whose act_mem_striped has no group port).  false: x_g* are ignored.
    A_X_WIDE    : boolean := false;
    C_S_AXI_DATA_WIDTH : integer := 32;""", 1),
    ("ports", """    x_wdata   : in  std_logic_vector(15 downto 0) := (others => '0');
    -- per-token activation block exponent; used only when USE_XEXP_PORT""",
     """    x_wdata   : in  std_logic_vector(15 downto 0) := (others => '0');
""" + XG_PORTS + """    -- per-token activation block exponent; used only when USE_XEXP_PORT""", 1),
    ("pin", """  constant SPLIT_NEEDS : natural :=
    0 - boolean'pos(A_CLK_SPLIT and not (A_TILED and DUAL_CLK));""",
     """  constant SPLIT_NEEDS : natural :=
    0 - boolean'pos(A_CLK_SPLIT and not (A_TILED and DUAL_CLK));
  -- F3 (plan 2026-11-17-a-job-overhead): the group write exists in the tiled array only
  constant XW_NEEDS : natural := 0 - boolean'pos(A_X_WIDE and not A_TILED);
  -- the group write as the tiled array sees it: held at zero unless A_X_WIDE
  signal xg_we_i : std_logic;""", 1),
    ("comp", """      x_wdata   : in  std_logic_vector(15 downto 0);
      m_arvalid : out std_logic_vector(NPORTS_W+NPORTS_S-1 downto 0);""",
     """      x_wdata   : in  std_logic_vector(15 downto 0);
      x_gwe     : in  std_logic;
      x_gaddr   : in  std_logic_vector(15 downto 0);
      x_gdata   : in  std_logic_vector(127 downto 0);
      x_gbe     : in  std_logic_vector(7 downto 0);
      m_arvalid : out std_logic_vector(NPORTS_W+NPORTS_S-1 downto 0);""", 1),
    ("assert", """  assert not A_CLK_SPLIT or (A_TILED and DUAL_CLK)
    report "matvec_int4_desc_axi: A_CLK_SPLIT needs A_TILED and DUAL_CLK (SPLIT_NEEDS)"
    severity failure;""", """  assert not A_CLK_SPLIT or (A_TILED and DUAL_CLK)
    report "matvec_int4_desc_axi: A_CLK_SPLIT needs A_TILED and DUAL_CLK (SPLIT_NEEDS)"
    severity failure;
  assert not (A_X_WIDE and not A_TILED)
    report "matvec_int4_desc_axi: A_X_WIDE needs A_TILED (XW_NEEDS)" severity failure;
  xg_we_i <= x_gwe when A_X_WIDE else '0';""", 1),
    ("tiled map", """               x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,
               m_arvalid => m_arvalid, m_arready => m_arready,
               m_araddr => m_araddr, m_arlen => m_arlen,
               m_arsize => m_arsize, m_arburst => m_arburst,
               m_rvalid => m_rvalid, m_rready => m_rready_i,
               m_rdata => m_rdata, m_rlast => m_rlast,
               y_we => y_we_i, y_addr => y_addr_i, y_data => y_data_i,
               y_mask => y_mask_i, y_exp => v_yexp,
               done => core_done, err => core_err, sat_event => core_sat,
               dbg_rtile => dbg_wbeat, dbg_words => dbg_words_t);""",
     """               x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,
               x_gwe => xg_we_i, x_gaddr => x_gaddr, x_gdata => x_gdata, x_gbe => x_gbe,
               m_arvalid => m_arvalid, m_arready => m_arready,
               m_araddr => m_araddr, m_arlen => m_arlen,
               m_arsize => m_arsize, m_arburst => m_arburst,
               m_rvalid => m_rvalid, m_rready => m_rready_i,
               m_rdata => m_rdata, m_rlast => m_rlast,
               y_we => y_we_i, y_addr => y_addr_i, y_data => y_data_i,
               y_mask => y_mask_i, y_exp => v_yexp,
               done => core_done, err => core_err, sat_event => core_sat,
               dbg_rtile => dbg_wbeat, dbg_words => dbg_words_t);""", 1),
])
print("EDIT_F3_ENG OK")
```

`/mnt/storage/fk33_builds/scratch/ajo/edit_f3_enggen.py` (the engine generator):

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 7: the x GROUP port on the generated engine cell
(hw/fk33/gen_fk33_engine.py -> hw/fk33/rtl/fk33_engine.vhd).  Run from the repo root,
then regenerate.  The two new generics sit ABOVE FAST_POP, which must stay the last
generic: hw/fk33/results/card_build20_2026-09-24/build12_levers_off.patch's hunk matches
the three comment lines before it."""
import sys

P = "hw/fk33/gen_fk33_engine.py"
s = open(P).read()


def once(old, new, what):
    global s
    if s.count(old) != 1:
        sys.exit("ANCHOR %s matched %d" % (what, s.count(old)))
    s = s.replace(old, new)


once("""    A_TILED : boolean := false;
    A_CLK_SPLIT : boolean := false;
""", """    A_TILED : boolean := false;
    A_CLK_SPLIT : boolean := false;
    -- THE x GROUP PORT, plan docs/superpowers/plans/2026-11-17-a-job-overhead.md F3:
    -- forwarded to matvec_int4_desc_axi, which refuses it unless A_TILED (XW_NEEDS).
    -- false: d_x_g* are ignored.  X_PIPE register stages sit between d_x_g* and the
    -- activation memory so the block-design crossing is register to register; the card
    -- top's A_X_PIPE must equal it (rtl/a_io.vhd raises x_done only after them).
    A_X_WIDE : boolean := false;
    X_PIPE : natural := 1;
""", "generics")

once("""    d_x_wdata      : in  std_logic_vector(15 downto 0) := (others => '0');
""", """    d_x_wdata      : in  std_logic_vector(15 downto 0) := (others => '0');
    -- THE x GROUP WRITE (F3): 8 elements of group d_x_gaddr, lane l iff d_x_gbe(l).
    -- Fixed widths (a block-design port).  Inert unless A_X_WIDE; never in the same
    -- cycle as d_x_we or the host's x write (act_mem_dp asserts it).
    d_x_gwe        : in  std_logic := '0';
    d_x_gaddr      : in  std_logic_vector(15 downto 0) := (others => '0');
    d_x_gdata      : in  std_logic_vector(127 downto 0) := (others => '0');
    d_x_gbe        : in  std_logic_vector(7 downto 0) := (others => '0');
""", "ports")

once("""  signal x_wdata_mux : std_logic_vector(15 downto 0);
""", """  signal x_wdata_mux : std_logic_vector(15 downto 0);
  -- the x group write's X_PIPE register stages (F3); stage 0 is the port
  type xg_t is record
    we : std_logic;
    a  : std_logic_vector(15 downto 0);
    d  : std_logic_vector(127 downto 0);
    be : std_logic_vector(7 downto 0);
  end record;
  type xga_t is array (0 to X_PIPE) of xg_t;
  signal xg : xga_t := (others => ('0', (others => '0'), (others => '0'), (others => '0')));
""", "signals")

once("""  collide : process(core_clk) is""", """  xg(0) <= (d_x_gwe, d_x_gaddr, d_x_gdata, d_x_gbe);
  xgp : for i in 1 to X_PIPE generate
    process(core_clk) is
    begin
      if rising_edge(core_clk) then
        xg(i) <= xg(i-1);
      end if;
    end process;
  end generate;

  collide : process(core_clk) is""", "pipe")

once("""      A_CLK_SPLIT   => A_CLK_SPLIT,
""", """      A_CLK_SPLIT   => A_CLK_SPLIT,
      A_X_WIDE      => A_X_WIDE,
""", "eng generic")

once("""      x_wdata  => x_wdata_mux,
""", """      x_wdata  => x_wdata_mux,
      x_gwe    => xg(X_PIPE).we,
      x_gaddr  => xg(X_PIPE).a,
      x_gdata  => xg(X_PIPE).d,
      x_gbe    => xg(X_PIPE).be,
""", "eng ports")
open(P, "w").write(s)
print("EDIT_F3_ENGGEN OK")
```

`/mnt/storage/fk33_builds/scratch/ajo/edit_f3_tb.py` (the descriptor-plane bench and the new gate row):

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 7: the descriptor-plane bench loads x through the group port
(XG), and a new gate row runs the tiled split array that way.  Run from the repo root."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("sim/tb_matvec_fk33_desc.vhd", [
    ("generic", """    TILED   : boolean := false;
    SPLIT   : boolean := false
  );""", """    TILED   : boolean := false;
    SPLIT   : boolean := false;
    -- plan 2026-11-17-a-job-overhead F3: load x through the DUT's group port (A_X_WIDE,
    -- 8 elements a write, the last group lane-masked, with idle gaps between groups)
    -- instead of the element port.  Needs TILED.  The values every case checks are the
    -- same, so a group load that lands one element wrong fails the element-exact oracle.
    XG      : boolean := false
  );"""),
    ("signals", """  signal x_wdata : std_logic_vector(15 downto 0) := (others => '0');
""", """  signal x_wdata : std_logic_vector(15 downto 0) := (others => '0');
  signal x_gwe   : std_logic := '0';
  signal x_gaddr : std_logic_vector(15 downto 0) := (others => '0');
  signal x_gdata : std_logic_vector(127 downto 0) := (others => '0');
  signal x_gbe   : std_logic_vector(7 downto 0) := (others => '0');
"""),
    ("dut generic", "                A_TILED => TILED, A_CLK_SPLIT => SPLIT,\n",
     "                A_TILED => TILED, A_CLK_SPLIT => SPLIT, A_X_WIDE => XG,\n"),
    ("dut ports", "      x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,\n      -- Driven unconditionally.",
     "      x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,\n"
     "      x_gwe => x_gwe, x_gaddr => x_gaddr, x_gdata => x_gdata, x_gbe => x_gbe,\n"
     "      -- Driven unconditionally."),
    ("load", """    for k in 0 to t_cols-1 loop
      x_we    <= '1';
      x_waddr <= std_logic_vector(to_unsigned(k, 16));
      x_wdata <= xv(k);
      wait until rising_edge(clk);
    end loop;
    x_we <= '0';
    wait until rising_edge(clk);""", """    if XG then
      -- one group of 8 per write, lanes past t_cols masked, 0..2 idle cycles between
      for g in 0 to (t_cols + 7) / 8 - 1 loop
        x_gwe   <= '1';
        x_gaddr <= std_logic_vector(to_unsigned(g, 16));
        for l in 0 to 7 loop
          if g*8 + l < t_cols then
            x_gbe(l) <= '1';
            x_gdata(l*16+15 downto l*16) <= xv(g*8 + l);
          else
            x_gbe(l) <= '0';
            x_gdata(l*16+15 downto l*16) <= x"DEAD";
          end if;
        end loop;
        wait until rising_edge(clk);
        x_gwe <= '0';
        for i in 1 to g mod 3 loop wait until rising_edge(clk); end loop;
      end loop;
      x_gwe <= '0';
    else
      for k in 0 to t_cols-1 loop
        x_we    <= '1';
        x_waddr <= std_logic_vector(to_unsigned(k, 16));
        x_wdata <= xv(k);
        wait until rising_edge(clk);
      end loop;
    end if;
    x_we <= '0';
    wait until rising_edge(clk);"""),
])
open("sim/tb_matvec_fk33_desc_tiled_xg.vhd", "w").write("""\
-- sim/tb_matvec_fk33_desc_tiled_xg.vhd -- sim/tb_matvec_fk33_desc_tiled.vhd with x loaded
-- through the descriptor plane's GROUP port (matvec_int4_desc_axi A_X_WIDE, plan
-- docs/superpowers/plans/2026-11-17-a-job-overhead.md F3): 8 elements a write, the last
-- group lane-masked, idle gaps between groups.  The same 22 cases and the same element-
-- exact comparison with ref/matvec_int4.c, so a group write that lands an element in the
-- wrong lane, word or memory fails a case.  A thin wrapper: regress keys a row by name.
entity tb_matvec_fk33_desc_tiled_xg is
end entity;

architecture sim of tb_matvec_fk33_desc_tiled_xg is
begin
  b : entity work.tb_matvec_fk33_desc
    generic map(TRACE => "mv_fk33_tr.txt", DUAL => true, TILED => true, SPLIT => true,
                XG => true);
end architecture;
""")
edit("sim/regress.sh", [
    ("slow", "          sim:tb_mv4i_tiled_hbmrst\"\n",
     "          sim:tb_mv4i_tiled_hbmrst sim:tb_matvec_fk33_desc_tiled_xg\"\n"),
    ("timeout", "    sim:tb_matvec_fk33_desc_tiled)   [ \"$t\" -lt 7200 ] && t=7200 ;;\n",
     "    sim:tb_matvec_fk33_desc_tiled)   [ \"$t\" -lt 7200 ] && t=7200 ;;\n"
     "    sim:tb_matvec_fk33_desc_tiled_xg) [ \"$t\" -lt 7200 ] && t=7200 ;;\n"),
    ("stop", "    sim:tb_matvec_fk33_desc_tiled) echo \"--stop-time=200ms --stop-delta=1000000\" ;;\n",
     "    sim:tb_matvec_fk33_desc_tiled) echo \"--stop-time=200ms --stop-delta=1000000\" ;;\n"
     "    sim:tb_matvec_fk33_desc_tiled_xg) echo \"--stop-time=200ms --stop-delta=1000000\" ;;\n"),
    ("mv4i", """    sim:tb_matvec_fk33_desc_dual|sim:tb_matvec_fk33_desc_xexp|\\
    sim:tb_matvec_fk33_desc_tiled)
      echo "${MV4I_FK33_FILE""", """    sim:tb_matvec_fk33_desc_dual|sim:tb_matvec_fk33_desc_xexp|\\
    sim:tb_matvec_fk33_desc_tiled|sim:tb_matvec_fk33_desc_tiled_xg)
      echo "${MV4I_FK33_FILE"""),
    ("marker", """    sim:tb_matvec_fk33_desc|sim:tb_matvec_fk33_desc_dual|sim:tb_matvec_fk33_desc_xexp|\\
    sim:tb_matvec_fk33_desc_tiled)
                         echo 'every checked mutation is refused' ;;""",
     """    sim:tb_matvec_fk33_desc|sim:tb_matvec_fk33_desc_dual|sim:tb_matvec_fk33_desc_xexp|\\
    sim:tb_matvec_fk33_desc_tiled|sim:tb_matvec_fk33_desc_tiled_xg)
                         echo 'every checked mutation is refused' ;;"""),
])
print("EDIT_F3_TB OK")
```

`/mnt/storage/fk33_builds/scratch/ajo/edit_adesc.py` (the card top's driven-ness bench, both levers built):

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Tasks 6-7: the driven-ness bench covers the new card outputs, with the
two new levers built."""
import sys
P = "sim/tb_fk33_cardtop_adesc.vhd"
s = open(P).read()
for what, old, new in [
    ("signals", """  signal a_x_exp    : std_logic_vector(31 downto 0);
""", """  signal a_x_exp    : std_logic_vector(31 downto 0);
  -- plan 2026-11-17-a-job-overhead: the x group port (F3) and F2's fault, with both
  -- levers BUILT (A_X_WIDE, A_X_KEEP true), so a_io's arms drive them, not a tie-off
  signal a_x_gwe    : std_logic;
  signal a_x_gaddr  : std_logic_vector(15 downto 0);
  signal a_x_gdata  : std_logic_vector(127 downto 0);
  signal a_x_gbe    : std_logic_vector(7 downto 0);
  signal err_xkeep_ref : std_logic;
"""),
    ("generics", """      A_BEHAV => A_BEHAV_G,
      A_DESC  => A_DESC_G)""", """      A_BEHAV => A_BEHAV_G,
      A_DESC  => A_DESC_G,
      A_X_KEEP => true,
      A_X_WIDE => true)"""),
    ("ports", """      a_bready => a_bready, a_x_we => a_x_we, a_x_exp => a_x_exp);""",
     """      a_bready => a_bready, a_x_we => a_x_we, a_x_exp => a_x_exp,
      a_x_gwe => a_x_gwe, a_x_gaddr => a_x_gaddr, a_x_gdata => a_x_gdata,
      a_x_gbe => a_x_gbe, err_xkeep_ref => err_xkeep_ref);"""),
    ("checks", """    chk(driven(a_x_exp),   "a_x_exp has no driver with A_DESC true");
""", """    chk(driven(a_x_exp),   "a_x_exp has no driver with A_DESC true");
    chk(driven(a_x_gwe),   "a_x_gwe has no driver with A_DESC true");
    chk(driven(a_x_gaddr), "a_x_gaddr has no driver with A_DESC true");
    chk(driven(a_x_gdata), "a_x_gdata has no driver with A_DESC true");
    chk(driven(a_x_gbe),   "a_x_gbe has no driver with A_DESC true");
    chk(driven(err_xkeep_ref), "err_xkeep_ref has no driver with A_DESC true");
"""),
]:
    if s.count(old) != 1:
        sys.exit("ANCHOR %s matched %d" % (what, s.count(old)))
    s = s.replace(old, new)
open(P, "w").write(s)
print("EDIT_ADESC OK")
```

`/mnt/storage/fk33_builds/scratch/ajo/edit_m10.py` (spec M5 as rows M10 and M10b, ruling P4):

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 7: spec mutant M5 (wgmux's A arm) as row M10_wgmux_arm of
sim/mutate_a_drain_wide.sh, whose bench (tb_llama_top, A_DRAIN_WIDE) is the only one that
reaches llama_top's wgmux.  Run from the repo root."""
import sys
P = "sim/mutate_a_drain_wide.sh"
s = open(P).read()
for old, new in [
    ('''A_RST_OLD="              if r = 0 then rword := 0; rlane := 0; end if;"
A_RST_NEW="              null;"
''', '''A_RST_OLD="              if r = 0 then rword := 0; rlane := 0; end if;"
A_RST_NEW="              null;"
# plan 2026-11-17-a-job-overhead mutant M5: wgmux never gives the group write port to A
A_WGMUX_OLD="    if A_DRAIN_WIDE and act_unit = U_A then
      w_we   <= aw_we;"
A_WGMUX_NEW="    if false and A_DRAIN_WIDE and act_unit = U_A then
      w_we   <= aw_we;"
# ... and greq's group-WRITE ownership assertion, which kills M10 on its own (MEASURED
# 2026-11-17: KILLED(ABORT) at llama_top.vhd "unit A was the only client requesting the
# group WRITE port"); M10b removes it too, so only the value gate can see the mutation
A_WOWN_OLD="          assert w_we = '1' and wg_reg = aw_reg and w_addr = aw_addr
                 and w_be = aw_be and w_data = aw_data"
A_WOWN_NEW="          assert true"

# mutate_n2 <tag> <file> <old1> <new1> <old2> <new2>: two anchors, each exactly once
mutate_n2() {
  local tag="$1" file="$2"
  local dir="$SCRATCH/${tag}_src"
  rm -rf "$dir"; mkdir -p "$dir"
  python3 - "$file" "$dir/$(basename "$file")" "$3" "$4" "$5" "$6" <<'PY'
import sys
src, dst, o1, n1, o2, n2 = sys.argv[1:7]
s = open(src).read()
for o, n in ((o1, n1), (o2, n2)):
    if s.count(o) != 1:
        sys.stderr.write("ANCHOR MATCHED %d TIMES, REQUIRED 1\\n" % s.count(o))
        sys.exit(2)
    s = s.replace(o, n)
open(dst, "w").write(s)
PY
  [ $? -ne 0 ] && { echo ""; return; }
  echo "$dir"
}
'''),
    ('''echo
echo "done.  scratch: $SCRATCH"''', '''echo
echo "--- wgmux's A arm (plan 2026-11-17-a-job-overhead M5): the drain's writes never reach the port ---"
trio M10_wgmux_arm "wgmux never selects A's wide write: the group port carries vw_* instead" \\
     "$A_WGMUX_OLD" "$A_WGMUX_NEW" 1
D=$(mutate_n2 M10b rtl/llama_top.vhd "$A_WGMUX_OLD" "$A_WGMUX_NEW" "$A_WOWN_OLD" "$A_WOWN_NEW")
if [ -n "$D" ]; then
  row M10b "the same, with greq's WRITE ownership assertion removed: the VALUE gate alone" \
      "$D" $G_REAL $WIDE $LAND
else
  echo "M10b  ANCHOR FAILED -- the wgmux mutation plus the ownership assertion"
fi

echo
echo "done.  scratch: $SCRATCH"'''),
]:
    if s.count(old) != 1:
        sys.exit("ANCHOR matched %d" % s.count(old))
    s = s.replace(old, new)
open(P, "w").write(s)
print("EDIT_M10 OK")
```

- [ ] **Step 2: The new bench row first, and see it fail**

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_f3_tb.py
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t7_red bash sim/regress.sh --only tb_matvec_fk33_desc_tiled_xg --keep 2>&1 | grep -E 'tiled_xg|OVERALL'
```
Expected: `EDIT_F3_TB OK`, then `BUILD-ERROR` (or FAIL) for `sim:tb_matvec_fk33_desc_tiled_xg`: `matvec_int4_desc_axi` has no `A_X_WIDE` or `x_g*` yet. Do not edit `sim/regress.sh` again while any gate runs from this tree.

- [ ] **Step 3: The RTL and the generators; regenerate**

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_f3_top.py
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_f3_eng.py
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_f3_enggen.py
python3 tools/gen_cardtop.py | tail -1
python3 tools/gen_cardtop.py --check --bench | tail -1
python3 hw/fk33/gen_fk33_engine.py | tail -1
python3 hw/fk33/gen_fk33_engine.py --check | tail -1
python3 hw/fk33/gen_fk33_card.py 2>&1 | tail -1
python3 hw/fk33/gen_fk33_card.py --check | tail -2
grep -n -i -E 'port\s*\(' rtl/llama_top.vhd tools/gen_cardtop.py hw/fk33/gen_fk33_engine.py \
  | grep -v -E 'port *\( *$|port map|port\(\s*$|weight beats per port'
```
Expected: `EDIT_F3_TOP OK`, `EDIT_F3_ENG OK`, `EDIT_F3_ENGGEN OK`; `rtl/fk33_llama_top.vhd` 8,604 lines; `GEN_CARDTOP_CHECK: OK`; `GEN_FK33_ENGINE_CHECK: OK hw/fk33/rtl/fk33_engine.vhd (94807 bytes, 28 masters)`; `FK33_CARD_CHECK: OK` twice (MEASURED, plan scratch). The last grep prints nothing: no comment above a port clause contains `port (` (Global Constraints; `FK33_CARD_CHECK` fails with "--split names port(s) this entity does not have" if one does).

- [ ] **Step 4: The levers patch still applies to the regenerated engine**

The card build applies `hw/fk33/results/card_build20_2026-09-24/build12_levers_off.patch`, whose `fk33_engine.vhd` hunk matches the lines before `FAST_POP`. `A_X_WIDE` and `X_PIPE` are declared right after `A_CLK_SPLIT`, above `FAST_POP`'s comment block, to keep it applying:
```bash
git apply --check -v hw/fk33/results/card_build20_2026-09-24/build12_levers_off.patch 2>&1 | head -12
```
Expected: every hunk `succeeded` (MEASURED, plan scratch: the engine hunk at line 162, offset 26).

- [ ] **Step 5: The new gate row**

About 44 min quiet, 1.25 GB:
```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t7_xg bash sim/regress.sh --only tb_matvec_fk33_desc_tiled_xg --keep 2>&1 | grep -E 'tiled_xg|OVERALL'
```
Expected: `PASS sim:tb_matvec_fk33_desc_tiled_xg ... every checked mutation is refused` and `OVERALL PASS 1`. The row loads x only through the group port (lane-masked last group, 0 to 2 idle cycles between groups) and compares every case element-exact with `ref/matvec_int4.c`, so a group landing in the wrong lane or word fails a case. MEASURED (plan scratch): `PASS sim:tb_matvec_fk33_desc_tiled_xg 2812s ... subsystem A is bit-exact with ref`, `OVERALL PASS 1`, 46 min 53 s under load.

- [ ] **Step 6: The engine elaborates with the port, and refuses it untiled**

Reuse the row's analysed library (kept by `--keep`):
```bash
WK=/mnt/storage/fk33_builds/scratch/ajo/t7_eng
mkdir -p $WK
cp -a /mnt/storage/fk33_builds/scratch/ajo/t7_xg/sim_tb_matvec_fk33_desc_tiled_xg/work $WK/work
ghdl -a --std=08 -frelaxed --workdir=$WK/work hw/fk33/rtl/fk33_engine.vhd && echo ENG_ANALYZED
cd $WK
ghdl -r --std=08 -frelaxed --workdir=$WK/work fk33_engine -gA_TILED=true -gA_CLK_SPLIT=true \
  -gA_X_WIDE=true -gX_PIPE=1 --stop-time=10ns 2>&1 | grep -cE 'error'
ghdl -r --std=08 -frelaxed --workdir=$WK/work fk33_engine -gA_X_WIDE=true --stop-time=10ns 2>&1 \
  | grep -E 'matvec_int4_desc_axi|error' | head -2
cd /home/orencollaco/GitHub/llama.vhdl
```
Expected: `ENG_ANALYZED`; the tiled run prints `0` (no error line; metavalue warnings at time 0 are normal); the untiled run fails at elaboration inside `matvec_int4_desc_axi` (`XW_NEEDS`, a negative natural) with `error during elaboration` (MEASURED, plan scratch).

- [ ] **Step 7: The card top's driven-ness with both levers built, and the card-top rows**

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_adesc.py
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t7_ct bash sim/regress.sh --only cardtop --keep 2>&1 | grep -E '^(PASS|FAIL)|OVERALL'
```
Expected: `EDIT_ADESC OK`; `OVERALL PASS 4` (MEASURED, plan scratch: adesc 2 s, ident 121 s, normhbm 89 s, cardtop 0 s).

- [ ] **Step 8: Spec M5, with the value-gate attribution row**

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_m10.py
SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t7_m10 ONLY="W0w M10_wgmux_arm M10_wgmux_arm_N M10b" \
  bash sim/mutate_a_drain_wide.sh 2>&1 | tee /mnt/storage/fk33_builds/scratch/ajo/t7_m10.log | grep -E '^(W0w|M10)'
```
Expected (MEASURED, plan scratch, about 25 min): `W0w SURVIVED` (the clean control passes), `M10_wgmux_arm KILLED(ABORT)` (greq's group-WRITE ownership assertion), `M10_wgmux_arm_N SURVIVED` (the narrow arm never uses wgmux's A arm), `M10b KILLED` with landmarks `EXP_X0 => -32000` (the value gate alone). `M10b SURVIVED` would mean the value gate cannot see a lost wide drain: stop and report it.

- [ ] **Step 9: The full gate**

`matvec_int4_desc_axi`, `mv4i_tiled` and `mv4i_tcore` are in every engine bench. Full gate at `--jobs 1` (2.13 GiB, plus 3.7 GB while `tb_mv4i_tiled` runs):
```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/ajo/t7_full bash sim/regress.sh 2>&1 \
  | tee /mnt/storage/fk33_builds/scratch/ajo/t7_full.log | grep -E '^ OVERALL|^ REGRESSION'
```
Expected: `REGRESSION: PASS` (same contention rule as Task 4 Step 5). Known pre-existing reds at `04d25c28`, not this plan's: the `mutaudit` row's 7 findings (unaudited harnesses `mutate_a_util_ctr.sh`, `mutate_desc_fastpop.sh`, `mutate_jc_ctl_*.sh`, `mutate_jc_loader.sh`, `mutate_ws_fastpop.sh`; MEASURED identical with and without this plan's edits) and the `ratestale` row (stale ratings, ruling P17). Record them; do not fix them here.

- [ ] **Step 10: Commit**

```bash
git add rtl/llama_top.vhd tools/gen_cardtop.py tools/cardtop/ga_desc.vhd.in rtl/fk33_llama_top.vhd \
        rtl/mv4i_tcore.vhd rtl/mv4i_tiled.vhd rtl/matvec_int4_desc_axi.vhd \
        hw/fk33/gen_fk33_engine.py hw/fk33/rtl/fk33_engine.vhd hw/fk33/rtl/fk33_card.vhd \
        sim/tb_matvec_fk33_desc.vhd sim/tb_matvec_fk33_desc_tiled_xg.vhd sim/regress.sh \
        sim/tb_fk33_cardtop_adesc.vhd sim/mutate_a_drain_wide.sh
git commit -m "F3: unit A on the group read port, the x group port through the engine (X_PIPE) to act_mem_dp; M5 as M10/M10b"
```

---

### Task 8: The card configuration and the block design (`JC_A_LEVERS`, the x group nets, FAULTS bit 6)

Wires Tasks 6 and 7 into the block designs and gives the JC card one switch for all three levers. No Vivado runs in this task; the BD is validated by Vivado at the start of Task 11's build (`JCCARD_BD_DONE` within the first minutes). A subagent may do this task.

**Files:**
- Modify: `rtl/fk33_seam.vhd` (port `f_xkeep_ref`, A_FAULTS `rv(6)`), `hw/fk33/host/fk33ctl.py` (SEAM_FAULT bit 6), `server/fk33_seam.h` (`FK33_FAULT_XKEEP_REF`)
- Modify: `hw/fk33/gen_pcieep.py` (`CARD_SEAM_XG`; `SEAM_FROM_CARD` and `_SEAM_TIES` gain `f_xkeep_ref`; `card_pins_wanted`; the one-clock and CDC A seam; `fk33_uncon_optional`)
- Modify: `hw/fk33/gen_fk33_card.py` (`FK33_A_LEVERS`, stamped)
- Modify: `hw/jc/card/gen_jc_card.py` (`JC_CARD_ENV` gains `FK33_A_LEVERS: None`; `a_levers()`, `jc_card_env()`; `card_is_jc(path, env)`; `_refuse_conflicting_env`, `generate_via_scratch` and the in-place message use `jc_card_env`; `stamp_inputs` gains `JC_A_LEVERS`; the engine section's `-dict` line gains `CONFIG.A_X_WIDE` beside `A_TILED` and `A_CLK_SPLIT`, read back by `jcc_want`)
- Modify: `hw/jc/card/run_card.sh` (`JCCARD_A_LEVERS` echo and refusals, PROVENANCE `jc_a_levers=`, `FK33_A_LEVERS` into `GEN_FK33_CARD_CMD`, `-u FK33_A_LEVERS` on both generator commands)
- Test: `hw/jc/card/test_gen_jc_card.py`, `hw/jc/card/test_run_card.py`
- Regenerate: `hw/fk33/rtl/fk33_card.vhd` (GENSTAMP gains `FK33_A_LEVERS = (unset)`), `hw/fk33/build_fk33_pcieep.tcl`, `hw/jc/card/jc_card_bd.tcl` (and whatever else `gen_jc_card.py` rewrites: `jc_card.xdc`, `jc_card_top.vhd`, `hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd`; commit only those that changed)

**Interfaces:**
- Consumes: Task 6's `err_xkeep_ref`; Task 7's `a_x_g*` card outputs and `d_x_g*` engine inputs; Task 1's run_card.sh lines (the anchors here sit after them).
- Produces: `JC_A_LEVERS=1` (requires `JC_A_TILED=1`) for `run_card.sh` and `gen_jc_card.py`; `gen_jc_card.a_levers(env)`, `gen_jc_card.jc_card_env(env)`; `gen_pcieep.CARD_SEAM_XG`; BD lines `connect_bd_net [get_bd_pins card/a_x_g*] [get_bd_pins eng/d_x_g*]`, `connect_bd_net [get_bd_pins fk33_seam_0/f_xkeep_ref] [get_bd_pins card/err_xkeep_ref]`, `set_property -dict [list CONFIG.A_TILED {..} CONFIG.A_CLK_SPLIT {..} CONFIG.A_X_WIDE {true|false}] [get_bd_cells eng]` with `jcc_want eng A_X_WIDE ...`; log lines `JCCARD_A_LEVERS JC_A_LEVERS=...`, `FK33_SEAMWIRE 42`; seam FAULTS bit 6 named `XKEEP_REF` by `fk33ctl.py seam` (and so by `jc_seam.py seam`). Tasks 11 and 12 use them.

- [ ] **Step 1: Save the edit scripts**

`/mnt/storage/fk33_builds/scratch/ajo/edit_t8.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 8: the card configuration and the block design for F1-F3.
Run from the repo root AFTER Tasks 1, 6 and 7.  Every anchor must match exactly once."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


# ---------------------------------------------------------------- the seam's fault bit 6
edit("rtl/fk33_seam.vhd", [
    ("port", """    f_e_coll     : in  std_logic := '0';
    f_kv_err     : in  std_logic := '0'
  );""", """    f_e_coll     : in  std_logic := '0';
    f_kv_err     : in  std_logic := '0';
    -- bit 6 (plan 2026-11-17-a-job-overhead F2): the program asked unit A to skip an x
    -- copy that A's own record of its activation memory could not confirm.  A copied
    -- anyway, so the VALUES are right and the PROGRAM is wrong (tools/dprog_oracle.py
    -- C10 refuses such a program).  Sticky until seq_rst, in the card.
    f_xkeep_ref  : in  std_logic := '0'
  );"""),
    ("read", """              rv(5) := f_kv_err;
""", """              rv(5) := f_kv_err;
              rv(6) := f_xkeep_ref;
"""),
])
edit("hw/fk33/host/fk33ctl.py", [
    ("fault", """              (1 << 5, "KV         attn_kv_axi's sticky error"))""",
     """              (1 << 5, "KV         attn_kv_axi's sticky error"),
              (1 << 6, "XKEEP_REF  a FLG_X_KEEP skip A could not confirm (copied anyway; the program is wrong)"))"""),
])
edit("server/fk33_seam.h", [
    ("fault", """#define FK33_FAULT_KV             (1u << 5)  /* attn_kv_axi's sticky error */
""", """#define FK33_FAULT_KV             (1u << 5)  /* attn_kv_axi's sticky error */
#define FK33_FAULT_XKEEP_REF      (1u << 6)  /* a FLG_X_KEEP skip unit A could not
                                              * confirm: it copied (values right), the
                                              * PROGRAM is wrong (dprog_oracle C10) */
"""),
])

# ---------------------------------------------------------------- the block design tables
edit("hw/fk33/gen_pcieep.py", [
    ("xg table", """CARD_SEAM_FROM_ENG = [""", """# THE x GROUP WRITE (plan 2026-11-17-a-job-overhead F3), card-out/engine-in.  A table of
# its own because only the one-clock A seam carries it: fk33_eng_cdc has no such pins, so
# under FK33_ENG_SPLIT_CLK the engine's four inputs are named in fk33_uncon_optional
# (their VHDL defaults hold them inert) instead of being wired.  The engine reads them
# only when CONFIG.A_X_WIDE is true (hw/jc/card/gen_jc_card.py, JC_A_LEVERS=1).
CARD_SEAM_XG = [
    ("a_x_gwe",   "d_x_gwe"),
    ("a_x_gaddr", "d_x_gaddr"),
    ("a_x_gdata", "d_x_gdata"),
    ("a_x_gbe",   "d_x_gbe"),
]
CARD_SEAM_FROM_ENG = ["""),
    ("seam from card", """    ("f_kv_err",     "kv_err"),
]
SEAM_TO_CARD = [""", """    ("f_kv_err",     "kv_err"),
    ("f_xkeep_ref",  "err_xkeep_ref"),  # F2's fault, plan 2026-11-17-a-job-overhead
]
SEAM_TO_CARD = ["""),
    ("ties", """    ("f_kv_err",     "z1"),
]""", """    ("f_kv_err",     "z1"),
    ("f_xkeep_ref",  "z1"),
]"""),
    ("card pins", """    out += [(cp, "CARD_SEAM_FROM_ENG") for cp, _ in CARD_SEAM_FROM_ENG]
    return out""", """    out += [(cp, "CARD_SEAM_FROM_ENG") for cp, _ in CARD_SEAM_FROM_ENG]
    out += [(cp, "CARD_SEAM_XG") for cp, _ in CARD_SEAM_XG]
    return out"""),
    ("cdc optional", """        for cp, ep in CARD_SEAM_TO_ENG + CARD_SEAM_FROM_ENG:
            a("connect_bd_net [get_bd_pins %s/%s] [get_bd_pins %s/%s]"
              % (CARD_CELL, cp, CDC_CELL, cp))
            a("connect_bd_net [get_bd_pins %s/%s] [get_bd_pins %s/%s]"
              % (CDC_CELL, ep, ENG_CELL, ep))
""", """        for cp, ep in CARD_SEAM_TO_ENG + CARD_SEAM_FROM_ENG:
            a("connect_bd_net [get_bd_pins %s/%s] [get_bd_pins %s/%s]"
              % (CARD_CELL, cp, CDC_CELL, cp))
            a("connect_bd_net [get_bd_pins %s/%s] [get_bd_pins %s/%s]"
              % (CDC_CELL, ep, ENG_CELL, ep))
        a("# the x group write is not carried across fk33_eng_cdc: the engine's inputs keep")
        a("# their VHDL defaults (inert) and FK33_UNCONNECTED is told they may float")
        a("lappend fk33_uncon_optional %s"
          % " ".join("/%s/%s" % (ENG_CELL, ep) for _, ep in CARD_SEAM_XG))
"""),
    ("one clock", """        for cp, ep in CARD_SEAM_TO_ENG + CARD_SEAM_FROM_ENG:
            a("connect_bd_net [get_bd_pins %s/%s] [get_bd_pins %s/%s]"
              % (CARD_CELL, cp, ENG_CELL, ep))
    else:""", """        for cp, ep in CARD_SEAM_TO_ENG + CARD_SEAM_FROM_ENG + CARD_SEAM_XG:
            a("connect_bd_net [get_bd_pins %s/%s] [get_bd_pins %s/%s]"
              % (CARD_CELL, cp, ENG_CELL, ep))
    else:"""),
    ("uncon skip", """        if {[llength [get_bd_nets -quiet -of_objects $pin]] > 0} { continue }
        lappend fk33_uncon_bad [get_property PATH $pin]""",
     """        if {[llength [get_bd_nets -quiet -of_objects $pin]] > 0} { continue }
        if {[info exists fk33_uncon_optional]
            && [lsearch -exact $fk33_uncon_optional [get_property PATH $pin]] >= 0} { continue }
        lappend fk33_uncon_bad [get_property PATH $pin]"""),
])

# ---------------------------------------------------------------- the card wrapper's levers
edit("hw/fk33/gen_fk33_card.py", [
    ("levers", """# THE STAMP.  The banner two lines into the generated file says it is""",
     """# THE A LEVERS (plan docs/superpowers/plans/2026-11-17-a-job-overhead.md): FK33_A_LEVERS=1
# builds unit A's wide drain (F1), x keep (F2) and wide x copy (F3) into the card top.
# Unset (the default, and every FK33 card) leaves all three false.  Only the Jungle Cat
# card sets it (hw/jc/card/gen_jc_card.py JC_A_LEVERS=1, which needs JC_A_TILED=1: F3's
# x group port exists in the tiled A only).  The program picks the path per job
# (FLG_X_KEEP, FLG_X_NARROW, FLG_Y_NARROW), so one bitstream runs all four silicon
# attribution programs.
A_LEVERS_ENV = os.environ.get("FK33_A_LEVERS") or None
if A_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_A_LEVERS must be unset or 1, got %r" % A_LEVERS_ENV)
if A_LEVERS_ENV == "1":
    _i = ARGS.index("A_JOB_STRIDE=16#40000#")
    ARGS[_i + 1:_i + 1] = ["--generic", "A_DRAIN_WIDE=true",
                           "--generic", "A_X_KEEP=true",
                           "--generic", "A_X_WIDE=true"]

# THE STAMP.  The banner two lines into the generated file says it is"""),
    ("stamp", """                + [("env", "FK33_" + _k, os.environ.get("FK33_" + _k) or None)
                   for _k in TRIMMABLE])""",
     """                + [("env", "FK33_" + _k, os.environ.get("FK33_" + _k) or None)
                   for _k in TRIMMABLE]
                + [("env", "FK33_A_LEVERS", A_LEVERS_ENV)])"""),
])

# ---------------------------------------------------------------- the JC card generator
edit("hw/jc/card/gen_jc_card.py", [
    ("card env", """JC_CARD_ENV = {
    "FK33_A_ROWS_IF": None,""", """JC_CARD_ENV = {
    "FK33_A_LEVERS": None,            # "1" under JC_A_LEVERS=1: see jc_card_env()
    "FK33_A_ROWS_IF": None,"""),
    ("refuse", """    want = dict(JC_CARD_ENV)
    want.update(pcieep_env(mhz))""", """    want = jc_card_env(env)
    want.update(pcieep_env(mhz))"""),
    ("a_levers", """def aurora_core_ports():""", """A_LEVERS_ENV = "JC_A_LEVERS"


def a_levers(env=None):
    \"\"\"JC_A_LEVERS=1 (plan 2026-11-17-a-job-overhead): unit A's F1-F3 built into the card
    top (FK33_A_LEVERS=1 for gen_fk33_card.py) and the engine's x group port read
    (CONFIG.A_X_WIDE).  Needs JC_A_TILED=1: the group port exists in the tiled A only.\"\"\"
    env = os.environ if env is None else env
    lv = _flag(env, A_LEVERS_ENV)
    if lv and not a_tiled(env):
        sys.exit("ABORT: %s=1 needs %s=1: F3's x group port exists in the tiled A only"
                 % (A_LEVERS_ENV, A_TILED_ENV))
    return lv


def jc_card_env(env=None):
    \"\"\"gen_fk33_card.py's environment for this card: JC_CARD_ENV, with FK33_A_LEVERS=1
    when JC_A_LEVERS=1.\"\"\"
    want = dict(JC_CARD_ENV)
    if a_levers(env):
        want["FK33_A_LEVERS"] = "1"
    return want


def aurora_core_ports():"""),
    ("stamp", """    a_split(env)
    return [("env", CLK_CORE_ENV, env.get(CLK_CORE_ENV) or None),""",
     """    a_split(env)
    a_levers(env)
    return [("env", A_LEVERS_ENV, env.get(A_LEVERS_ENV) or None),
            ("env", CLK_CORE_ENV, env.get(CLK_CORE_ENV) or None),"""),
    ("eng config", """        "set_property -dict [list CONFIG.A_TILED {%s} CONFIG.A_CLK_SPLIT {%s}] [get_bd_cells %s]"
        % (str(tiled).lower(), str(split).lower(), P.ENG_CELL),
        "jcc_want %s A_TILED %s" % (P.ENG_CELL, str(tiled).lower()),
        "jcc_want %s A_CLK_SPLIT %s" % (P.ENG_CELL, str(split).lower()),
""", """        "# A_X_WIDE: F3's x group port (JC_A_LEVERS, plan 2026-11-17-a-job-overhead).",
        "set_property -dict [list CONFIG.A_TILED {%s} CONFIG.A_CLK_SPLIT {%s} CONFIG.A_X_WIDE {%s}] [get_bd_cells %s]"
        % (str(tiled).lower(), str(split).lower(), str(a_levers(env)).lower(), P.ENG_CELL),
        "jcc_want %s A_TILED %s" % (P.ENG_CELL, str(tiled).lower()),
        "jcc_want %s A_CLK_SPLIT %s" % (P.ENG_CELL, str(split).lower()),
        "jcc_want %s A_X_WIDE %s" % (P.ENG_CELL, str(a_levers(env)).lower()),
"""),
    ("card_is_jc", """def card_is_jc(path=CARD_RTL):
    \"\"\"(True, rows) if the card wrapper's GENSTAMP equals JC_CARD_ENV.\"\"\"
    rows = genstamp.read_inputs(path)
    got = {n: v for k, n, v in rows if k == "env"}
    return got == JC_CARD_ENV, got""", """def card_is_jc(path=CARD_RTL, env=None):
    \"\"\"(True, rows) if the card wrapper's GENSTAMP equals jc_card_env(env).\"\"\"
    rows = genstamp.read_inputs(path)
    got = {n: v for k, n, v in rows if k == "env"}
    return got == jc_card_env(env), got"""),
    ("in place msg", """                 "without --in-place." % (os.path.relpath(CARD_RTL, REPO), got, JC_CARD_ENV))""",
     """                 "without --in-place." % (os.path.relpath(CARD_RTL, REPO), got, jc_card_env()))"""),
    ("scratch", """    cenv.update({k: v for k, v in JC_CARD_ENV.items() if v is not None})""",
     """    cenv.update({k: v for k, v in jc_card_env(env).items() if v is not None})"""),
])

# ---------------------------------------------------------------- run_card.sh
edit("hw/jc/card/run_card.sh", [
    ("echo", """echo "JCCARD_A_ENV JC_A_TILED=${JC_A_TILED:-(unset)} JC_A_CLK_SPLIT=${JC_A_CLK_SPLIT:-(unset)}"
""", """echo "JCCARD_A_ENV JC_A_TILED=${JC_A_TILED:-(unset)} JC_A_CLK_SPLIT=${JC_A_CLK_SPLIT:-(unset)}"
# plan 2026-11-17-a-job-overhead: unit A's F1-F3 (FK33_A_LEVERS=1 for gen_fk33_card.py,
# CONFIG.A_X_WIDE on the engine); needs the tiled A
echo "JCCARD_A_LEVERS JC_A_LEVERS=${JC_A_LEVERS:-(unset)}"
case "${JC_A_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_A_LEVERS=${JC_A_LEVERS} is 0 or 1" ;; esac
if [ "${JC_A_LEVERS:-0}" = 1 ] && [ "${JC_A_TILED:-0}" != 1 ]; then
  jccard_fail "JC_A_LEVERS=1 needs JC_A_TILED=1 (F3's x group port exists in the tiled A only)"
fi
"""),
    ("provenance", """    echo "jc_a_clk_split=${JC_A_CLK_SPLIT:-(unset)}"
""", """    echo "jc_a_clk_split=${JC_A_CLK_SPLIT:-(unset)}"
    echo "jc_a_levers=${JC_A_LEVERS:-(unset)}"
"""),
    ("gen cmds", """GEN_FK33_CARD_CMD=(env -u FK33_CARD -u FK33_CB_STYLE -u FK33_ENG -u FK33_ENG_CORE_MHZ \\
  -u FK33_ENG_FAST_MHZ -u FK33_ENG_SPLIT_CLK -u FK33_FLATTEN -u FK33_SYNTH_JOBS \\
  -u FK33_SYNTH_THREADS -u FK33_A_ROWS_IF \\
  FK33_C_KV_BLOCK=16 FK33_C_MAXPOS=16384 FK33_MODEL=QWEN38_27B \\
  python3 hw/fk33/gen_fk33_card.py)
GEN_JC_CARD_CMD=(env -u FK33_CARD -u FK33_CB_STYLE -u FK33_ENG -u FK33_ENG_CORE_MHZ \\
  -u FK33_ENG_FAST_MHZ -u FK33_ENG_SPLIT_CLK -u FK33_FLATTEN -u FK33_SYNTH_THREADS \\
  -u FK33_A_ROWS_IF -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL \\""",
     """# JC_A_LEVERS=1 adds FK33_A_LEVERS=1 (gen_jc_card.py's jc_card_env()).
FK33_A_LEVERS_SET=()
[ "${JC_A_LEVERS:-0}" = 1 ] && FK33_A_LEVERS_SET=(FK33_A_LEVERS=1)
GEN_FK33_CARD_CMD=(env -u FK33_CARD -u FK33_CB_STYLE -u FK33_ENG -u FK33_ENG_CORE_MHZ \\
  -u FK33_ENG_FAST_MHZ -u FK33_ENG_SPLIT_CLK -u FK33_FLATTEN -u FK33_SYNTH_JOBS \\
  -u FK33_SYNTH_THREADS -u FK33_A_ROWS_IF -u FK33_A_LEVERS \\
  FK33_C_KV_BLOCK=16 FK33_C_MAXPOS=16384 FK33_MODEL=QWEN38_27B "${FK33_A_LEVERS_SET[@]}" \\
  python3 hw/fk33/gen_fk33_card.py)
GEN_JC_CARD_CMD=(env -u FK33_CARD -u FK33_CB_STYLE -u FK33_ENG -u FK33_ENG_CORE_MHZ \\
  -u FK33_ENG_FAST_MHZ -u FK33_ENG_SPLIT_CLK -u FK33_FLATTEN -u FK33_SYNTH_THREADS \\
  -u FK33_A_ROWS_IF -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL -u FK33_A_LEVERS \\"""),
])
print("EDIT_T8 OK")
```

`/mnt/storage/fk33_builds/scratch/ajo/edit_t8_tests.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 8: tests for JC_A_LEVERS, the x group nets and the fault pin.
Run from the repo root.  Appends to the two JC test files; every anchor matches once."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("hw/jc/card/test_gen_jc_card.py", [
    ("append", """def test_tiled_split_off_renders_today_s_clocking():""",
     '''# ---- JC_A_LEVERS (plan 2026-11-17-a-job-overhead, Task 8) -----------------------------
_LEVERS = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_A_LEVERS": "1"}


def test_levers_default_off_need_tiled_and_are_stamped():
    assert not G.a_levers({})
    with pytest.raises(SystemExit):
        G.a_levers({"JC_A_LEVERS": "1"})                  # untiled: no group port
    for bad in ("2", "yes"):
        with pytest.raises(SystemExit):
            G.a_levers({"JC_A_TILED": "1", "JC_A_LEVERS": bad})
    assert "JC_A_LEVERS" in {n for _, n, _ in G.stamp_inputs({})}
    assert G.jc_card_env({})["FK33_A_LEVERS"] is None
    assert G.jc_card_env(_LEVERS)["FK33_A_LEVERS"] == "1"
    assert {k: v for k, v in G.jc_card_env(_LEVERS).items() if k != "FK33_A_LEVERS"} == \\
        {k: v for k, v in G.JC_CARD_ENV.items() if k != "FK33_A_LEVERS"}


def test_levers_set_and_read_back_a_x_wide_and_wire_the_group_port():
    off, on = _render({}), _render(_LEVERS)
    # one -dict line with A_TILED and A_CLK_SPLIT, the a450 precedent
    assert re.search(r"^set_property -dict \\[list CONFIG\\.A_TILED \\{false\\} CONFIG\\.A_CLK_SPLIT "
                     r"\\{false\\} CONFIG\\.A_X_WIDE \\{false\\}\\] \\[get_bd_cells eng\\]$", off, re.M)
    assert re.search(r"^jcc_want eng A_X_WIDE false$", off, re.M)
    assert re.search(r"^set_property -dict \\[list CONFIG\\.A_TILED \\{true\\} CONFIG\\.A_CLK_SPLIT "
                     r"\\{true\\} CONFIG\\.A_X_WIDE \\{true\\}\\] \\[get_bd_cells eng\\]$", on, re.M)
    assert re.search(r"^jcc_want eng A_X_WIDE true$", on, re.M)
    for t in (off, on):           # the nets exist either way; the engine reads them only when true
        for cp, ep in P.CARD_SEAM_XG:
            assert "connect_bd_net [get_bd_pins card/%s] [get_bd_pins eng/%s]" % (cp, ep) in t
        assert "connect_bd_net [get_bd_pins fk33_seam_0/f_xkeep_ref] [get_bd_pins card/err_xkeep_ref]" in t


def test_x_pipe_defaults_agree_between_engine_and_card_top():
    """rtl/a_io.vhd raises x_done X_PIPE cycles after its last group write, so the card
    top's A_X_PIPE must equal the engine's X_PIPE.  Neither is set in the BD, so the two
    defaults are what the card runs."""
    eng = _read(os.path.join(REPO, "hw", "fk33", "rtl", "fk33_engine.vhd"))
    top = _read(os.path.join(REPO, "rtl", "fk33_llama_top.vhd"))
    e = re.search(r"^\\s*X_PIPE\\s*:\\s*natural\\s*:=\\s*(\\d+)\\s*;", eng, re.M)
    c = re.search(r"^\\s*A_X_PIPE\\s*:\\s*natural\\s*:=\\s*(\\d+)", top, re.M)
    assert e and c and e.group(1) == c.group(1), (e and e.group(1), c and c.group(1))
    assert "X_PIPE" not in _render(_LEVERS).replace("A_X_PIPE", "")


def test_tiled_split_off_renders_today_s_clocking():'''),
])
edit("hw/jc/card/test_run_card.py", [
    ("dry env", """    for k in ("JC_A_TILED", "JC_A_CLK_SPLIT"):
        e.pop(k, None)""", """    for k in ("JC_A_TILED", "JC_A_CLK_SPLIT", "JC_A_LEVERS"):
        e.pop(k, None)"""),
    ("append", """def test_split_refuses_any_other_impl_and_split_off_keeps_default(tmp_path):""",
     '''# ---- plan 2026-11-17 Task 8: JC_A_LEVERS ---------------------------------------------
def test_levers_reach_gen_fk33_card_and_need_tiled(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_A_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "a"), lv)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_A_LEVERS JC_A_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_MODEL=QWEN38_27B FK33_A_LEVERS=1 python3 hw/fk33/gen_fk33_card\\.py",
                     r.stdout), r.stdout
    r = _dry_env(str(tmp_path / "b"), {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"})
    assert r.returncode == 0 and "FK33_A_LEVERS=1" not in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "c"), {"JC_A_LEVERS": "1"})
    assert r.returncode != 0 and "JC_A_LEVERS=1 needs JC_A_TILED=1" in r.stdout, r.stdout
    assert 'echo "jc_a_levers=${JC_A_LEVERS:-(unset)}"' in _run_card_text()


def test_card_sources_carry_a_io_in_both_lists():
    """rtl/a_io.vhd is instantiated by fk33_llama_top (Task 4): the JC build's CARD_2008
    list and gen_pcieep's CARD_SRCS must both carry it (they are kept in step by hand)."""
    assert re.search(r"rtl/a_job_counter\\.vhd rtl/a_io\\.vhd", _build_card_text())
    g = open(os.path.join(REPO, "hw", "fk33", "gen_pcieep.py")).read()
    assert '"a_io.vhd",' in g


def test_split_refuses_any_other_impl_and_split_off_keeps_default(tmp_path):'''),
])
print("EDIT_T8_TESTS OK")
```

- [ ] **Step 2: Tests first, and see them fail**

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_t8_tests.py
python3 -m pytest hw/jc/card/test_gen_jc_card.py hw/jc/card/test_run_card.py -q \
  -k "levers or x_pipe or a_io_in_both" 2>&1 | tail -3
```
Expected: `EDIT_T8_TESTS OK`, then `3 failed, 3 passed` (MEASURED, plan scratch): the three `levers` tests fail for want of this task's code; `test_x_pipe_defaults_agree_between_engine_and_card_top` (Task 7's defaults), `test_card_sources_carry_a_io_in_both_lists` (Task 4) and one existing test whose name contains `levers` pass.

- [ ] **Step 3: Apply and regenerate the FK33 outputs**

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_t8.py
python3 hw/fk33/gen_fk33_card.py 2>&1 | tail -1
python3 hw/fk33/gen_fk33_card.py --check | tail -2
env -u FK33_ENG -u FK33_MODEL FK33_CARD=1 FK33_CB_STYLE=distributed FK33_ENG_CORE_MHZ=75 \
  python3 hw/fk33/gen_pcieep.py 2>&1 | tail -2
python3 hw/fk33/gen_pcieep.py --check 2>&1 | tail -1
python3 tools/check_seam_regs.py | tail -1
python3 sim/check_bd_ports.py | tail -1
git diff hw/fk33/build_fk33_pcieep.tcl | grep -E '^[-+][^-+]' | cut -c1-150
```
Expected: `EDIT_T8 OK`; `FK33_CARD_CHECK: OK` twice (the wrapper's GENSTAMP now lists `FK33_A_LEVERS = (unset)`); `PCIEEP_CHECK: PASS`; `check_seam_regs: 64 rows, 0 refused`; `BD_PORTS PASS`. The `build_fk33_pcieep.tcl` diff is exactly (MEASURED, plan scratch): `# f_xkeep_ref is driven by card/err_xkeep_ref (FK33_CARD): no tie-off.`; four `connect_bd_net [get_bd_pins card/a_x_g*] [get_bd_pins eng/d_x_g*]`; the seam and card pin lists each one longer; `FK33_SEAMWIRE 42` (was 41); `connect_bd_net [get_bd_pins fk33_seam_0/f_xkeep_ref] [get_bd_pins card/err_xkeep_ref]`; the two `fk33_uncon_optional` lines in the FK33_UNCONNECTED loop.

Try the lever path of the card wrapper, then put the committed file back:
```bash
FK33_A_LEVERS=1 FK33_C_KV_BLOCK=16 FK33_C_MAXPOS=16384 FK33_MODEL=QWEN38_27B python3 hw/fk33/gen_fk33_card.py > /dev/null 2>&1
grep -nE 'FK33_A_LEVERS|A_DRAIN_WIDE +=>|A_X_KEEP +=>|A_X_WIDE +=>' hw/fk33/rtl/fk33_card.vhd
FK33_A_LEVERS=2 python3 hw/fk33/gen_fk33_card.py 2>&1 | tail -1
python3 hw/fk33/gen_fk33_card.py > /dev/null 2>&1 && python3 hw/fk33/gen_fk33_card.py --check | tail -2
```
Expected: the stamp `env  FK33_A_LEVERS   = 1` and the three generics `=> true`; `FK33_A_LEVERS must be unset or 1, got '2'`; then `FK33_CARD_CHECK: OK` twice (the committed configuration restored).

- [ ] **Step 4: The JC tests**

Run: `python3 -m pytest hw/jc/card -q 2>&1 | tail -2`
Expected: all pass except `test_card_cells_and_seam_connections` (it reads the committed `jc_card_bd.tcl`, which Step 6 regenerates). After regeneration, in the plan's scratch replay (not a git repository, so the two `git archive` tests could not run), `hw/jc/card` and `hw/jc/a450` gave `247 passed` (MEASURED). Why the line is a `-dict`: `test_gen_ooc27_top.py::test_eng_generics_match_the_bd_exactly` parses only the single `set_property CONFIG.X {v} [get_bd_cells eng]` form and demands every such generic in `gen_ooc27_top.py`'s `ENG_GENERICS`; a separate `A_X_WIDE` line failed it (MEASURED). Folding it into the a450 `-dict` line follows the precedent `A_TILED` and `A_CLK_SPLIT` set; it also means that test does not see any of the three, a pre-existing gap recorded in Task 12's debugging file, not fixed here (the OOC27 top builds with all three at their false defaults, which is what the committed BD sets).

- [ ] **Step 5: Commit the code (the JC render reads committed HEAD)**

```bash
git add rtl/fk33_seam.vhd hw/fk33/host/fk33ctl.py server/fk33_seam.h hw/fk33/gen_pcieep.py \
        hw/fk33/gen_fk33_card.py hw/jc/card/gen_jc_card.py hw/jc/card/run_card.sh \
        hw/jc/card/test_gen_jc_card.py hw/jc/card/test_run_card.py \
        hw/fk33/rtl/fk33_card.vhd hw/fk33/build_fk33_pcieep.tcl
git commit -m "JC_A_LEVERS: F1-F3 into the card top and CONFIG.A_X_WIDE; the x group nets in the BD; seam FAULTS bit 6 XKEEP_REF"
```
(Add `hw/fk33/fk33_pcieep.xdc` only if it changed.)

- [ ] **Step 6: Regenerate the JC block design from the committed tree**

With every `JC_*` and `FK33_*` unset (the committed render is the default configuration):
```bash
env -u JC_A_TILED -u JC_A_CLK_SPLIT -u JC_A_LEVERS -u JC_LINK_RATE -u JC_LINK_REFCLK -u JC_CLK_CORE_MHZ \
  python3 hw/jc/card/gen_jc_card.py 2>&1 | grep -E '^wrote|ABORT'
git diff --stat hw/jc/card/ hw/fk33/gen/
git diff hw/jc/card/jc_card_bd.tcl | grep -E '^[-+][^-+]' | cut -c1-150
env -u JC_A_TILED -u JC_A_CLK_SPLIT -u JC_A_LEVERS -u JC_LINK_RATE -u JC_LINK_REFCLK -u JC_CLK_CORE_MHZ \
  python3 hw/jc/card/gen_jc_card.py --check 2>&1 | tail -1
python3 -m pytest hw/jc/card -q 2>&1 | tail -2
```
Expected: the `jc_card_bd.tcl` diff is exactly (MEASURED, plan scratch): GENSTAMP `env  JC_A_LEVERS     = (unset)`; the engine's `-dict` line now ends `CONFIG.A_X_WIDE {false}] [get_bd_cells eng]`, with its comment and `jcc_want eng A_X_WIDE false`; the f_xkeep_ref no-tie-off comment; the four `card/a_x_g*` nets; the longer seam and card pin lists with `FK33_SEAMWIRE 42`; the seam fault net; the two `fk33_uncon_optional` lines. Then `JCCARD_CHECK: PASS` and the whole `hw/jc/card` suite passes.

Then the levers render, in memory only, as the card build will see it:
```bash
python3 - <<'PY'
import os, re, sys
for k in list(os.environ):
    if k.startswith("FK33_") or k.startswith("JC_"):
        del os.environ[k]
sys.argv = ["x"]
sys.path[:0] = ["hw/jc/card", "hw/jc/link", "hw/fk33", "tools"]
import gen_pcieep as P, gen_jc_card as G
t = G.render_tcl(P, G.CLK_CORE_DEFAULT, {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_A_LEVERS": "1"})
need = ["CONFIG.A_CLK_SPLIT {true} CONFIG.A_X_WIDE {true}] [get_bd_cells eng]", "jcc_want eng A_X_WIDE true",
        "connect_bd_net [get_bd_pins card/a_x_gdata] [get_bd_pins eng/d_x_gdata]",
        "connect_bd_net [get_bd_pins fk33_seam_0/f_xkeep_ref] [get_bd_pins card/err_xkeep_ref]",
        "jcc_want eng A_CLK_SPLIT true"]
miss = [n for n in need if n not in t]
print("JCLEVERS_RENDER missing %d" % len(miss))
for n in miss:
    print("  MISSING " + n)
PY
```
Expected: `JCLEVERS_RENDER missing 0`.

- [ ] **Step 7: Commit the render**

```bash
git add hw/jc/card/jc_card_bd.tcl
git commit -m "regenerate jc_card_bd.tcl: x group nets, seam fault bit 6, CONFIG.A_X_WIDE read back (levers off by default)"
```
(Add `jc_card.xdc`, `jc_card_top.vhd` or `hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd` only if `git diff --stat` showed them changed.)

---

### Task 9: The pre-build timing and elaboration gates (T1, T2, the elaboration rows)

Vivado in non-hardware modes only. T1 and the elaboration rows may be run by a subagent (one Vivado at a time, budget stated). T2 needs `llama-server` stopped: ask Oren (AskUserQuestion), and it may share Task 11's window, run first.

**Files:**
- Create: `rtl/a_io_ooc.vhd` (ruling P11)
- Modify: `hw/targets/blocks.json` (rows `a_io_on`, `a_io_off`); Create (by `rate.py`): `hw/targets/ratings/vu35p_jc_2l85/a_io_on.QWEN38_27B.json`, `a_io_off.QWEN38_27B.json`
- Modify: `rtl/a450_stub_seq.vhd` (generic `XG`, ports `x_g*`, the group load), `hw/jc/a450/gen_a450_hbm_top.py` (wire them, `XG => true`)
- Regenerate: `hw/jc/a450/a450_hbm_top.vhd` (GENERATED by `hw/jc/a450/gen_a450_hbm_top.py`, inputs none)
- Modify: `sim/elab_check_run.sh` (rows `a_xw`, `a_xw_untiled`, `d_aio`)

**Interfaces:**
- Consumes: Task 3's `a_io` and `act_mem_dp`; Task 7's `mv4i_tiled` `x_g*` ports and `matvec_int4_desc_axi` `A_X_WIDE`; Task 6 and 7's card-top generics.
- Produces: `entity a_io_ooc` generics `A_DRAIN_WIDE, A_X_KEEP, A_X_WIDE : boolean := true; X_PIPE : natural := 1`; the two rating records; `a450_stub_seq` generic `XG : boolean := false` and outputs `x_gwe, x_gaddr(15:0), x_gdata(127:0), x_gbe(7:0)`; the T2 record; three elaboration verdicts.

- [ ] **Step 1: The OOC top**

Create `rtl/a_io_ooc.vhd`:

```vhdl
-- rtl/a_io_ooc.vhd -- the out-of-context timing top for rtl/a_io.vhd (plan
-- docs/superpowers/plans/2026-11-17-a-job-overhead.md Task 9, spec section 6 T1).
-- NOT instantiated by any design.  a_io with the card's region file (rtl/region_mem.vhd,
-- 27B region sizes, HOST_WINDOW false as on the card) and A's activation memory
-- (rtl/act_mem_dp.vhd, GL 8) wired as ga_desc wires them, so the rating flow
-- (tools/rate/rate.py) times region file -> a_io -> activation memory and ybw -> region
-- file.  Only scalar generics: the rating flow passes generics as strings and cannot pass
-- region_mem's integer_vector SZ, so it is computed here from the model package.
-- The X_PIPE stages stand for the engine-boundary registers (hw/fk33/gen_fk33_engine.py).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;

entity a_io_ooc is
  generic(
    A_DRAIN_WIDE : boolean := true;
    A_X_KEEP     : boolean := true;
    A_X_WIDE     : boolean := true;
    X_PIPE       : natural := 1
  );
  port(
    clk, rst  : in  std_logic;
    tok_go    : in  std_logic;
    j_src, j_dst : in natural range 0 to 255;
    j_off, j_rows, j_cols : in natural range 0 to 65535;
    j_xkeep, j_ynarrow, j_xnarrow : in std_logic;
    x_go, d_go : in std_logic;
    x_done, d_done : out std_logic;
    yw_we     : in  std_logic;
    yw_word   : in  natural range 0 to 362;
    yw_data   : in  std_logic_vector(48*16-1 downto 0);
    f_xkeep_ref : out std_logic;
    fault_clr : in  std_logic;
    -- A's side of the activation memory (the tiles' read port)
    rbaddr    : in  std_logic_vector(9 downto 0);
    rdata     : out std_logic_vector(32*16-1 downto 0)
  );
end entity;

architecture rtl of a_io_ooc is
  constant SH     : shape_t        := mk_shape(QWEN38_27B, 1);
  constant SZ     : integer_vector := region_sizes(SH);
  constant NREG   : positive := SZ'length;
  constant RMAX   : positive := region_max(SH);
  constant LANES  : positive := 8;
  constant MANT_W : positive := 16;
  constant GA_W   : positive := 12;
  -- yw_word's fixed range above is the 27B y buffer: (RMAX + 47) / 48 - 1
  constant CHK_YW : natural := 0 - abs ((RMAX + 47) / 48 - 1 - 362);

  signal er_en, ew_en, gr_en, gw_we, xw_we, xg_we : std_logic;
  signal er_reg, er_addr, ew_reg, ew_addr : natural;
  signal el_rdata, ew_data, hr_data : signed(MANT_W-1 downto 0);
  signal gr_reg, gw_reg : unsigned(7 downto 0);
  signal gr_addr, gw_addr : unsigned(GA_W-1 downto 0);
  signal gw_be, xg_be : std_logic_vector(LANES-1 downto 0);
  signal gw_data, xg_data, x_rdata, e_rdata : std_logic_vector(LANES*MANT_W-1 downto 0);
  signal xw_addr, xw_data, xg_addr : std_logic_vector(15 downto 0);
  signal el_reg, el_wreg : natural range 0 to NREG-1;
  signal el_addr, el_waddr : natural range 0 to RMAX-1;

  type gp_t is record
    we : std_logic; a : std_logic_vector(15 downto 0);
    d : std_logic_vector(LANES*MANT_W-1 downto 0); be : std_logic_vector(LANES-1 downto 0);
  end record;
  type gpa_t is array (0 to X_PIPE) of gp_t;
  signal gp : gpa_t := (others => ('0', (others => '0'), (others => '0'), (others => '0')));
begin
  u : entity work.a_io
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, ROWS_IF => 48, MAXROWS => RMAX, MAXCOLS => RMAX,
                A_DRAIN_WIDE => A_DRAIN_WIDE, A_X_KEEP => A_X_KEEP, A_X_WIDE => A_X_WIDE,
                X_PIPE => X_PIPE)
    port map(clk => clk, rst => rst, tok_go => tok_go,
             j_src => j_src, j_dst => j_dst, j_off => j_off, j_rows => j_rows,
             j_cols => j_cols, j_xkeep => j_xkeep, j_ynarrow => j_ynarrow,
             j_xnarrow => j_xnarrow,
             x_go => x_go, x_done => x_done, d_go => d_go, d_done => d_done,
             yw_we => yw_we, yw_word => yw_word, yw_data => yw_data,
             er_en => er_en, er_reg => er_reg, er_addr => er_addr, el_rdata => el_rdata,
             ew_en => ew_en, ew_reg => ew_reg, ew_addr => ew_addr, ew_data => ew_data,
             gr_en => gr_en, gr_reg => gr_reg, gr_addr => gr_addr, x_rdata => x_rdata,
             gw_we => gw_we, gw_reg => gw_reg, gw_addr => gw_addr, gw_be => gw_be,
             gw_data => gw_data,
             t_el_we => ew_en, t_el_wreg => el_wreg, t_g_we => gw_we, t_g_wreg => gw_reg,
             xw_we => xw_we, xw_addr => xw_addr, xw_data => xw_data,
             xg_we => xg_we, xg_addr => xg_addr, xg_data => xg_data, xg_be => xg_be,
             f_xkeep_ref => f_xkeep_ref, fault_clr => fault_clr);

  el_reg   <= er_reg mod NREG;
  el_addr  <= er_addr mod RMAX;
  el_wreg  <= ew_reg mod NREG;
  el_waddr <= ew_addr mod RMAX;

  rm : entity work.region_mem
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, SZ => SZ, HOST_WINDOW => false)
    port map(clk => clk,
             el_ren => er_en, el_reg => el_reg, el_addr => el_addr, el_rdata => el_rdata,
             el_we => ew_en, el_wreg => el_wreg, el_waddr => el_waddr, el_wdata => ew_data,
             r_en => gr_en, r_rega => gr_reg, r_regb => (others => '0'), r_addr => gr_addr,
             x_rdata => x_rdata, e_rdata => e_rdata,
             w_we => gw_we, w_regd => gw_reg, w_addr => gw_addr, w_be => gw_be,
             w_data => gw_data,
             hr_reg => 0, hr_addr => 0, hr_data => hr_data);

  gp(0) <= (xg_we, xg_addr, xg_data, xg_be);
  gpipe : for i in 1 to X_PIPE generate
    process(clk) begin
      if rising_edge(clk) then gp(i) <= gp(i-1); end if;
    end process;
  end generate;

  am : entity work.act_mem_dp
    generic map(ELEMS => RMAX, BLK => 32, W => 16, GL => LANES)
    port map(wclk => clk, we => xw_we, waddr => xw_addr(14 downto 0), wdata => xw_data,
             gwe => gp(X_PIPE).we, gaddr => gp(X_PIPE).a, gdata => gp(X_PIPE).d,
             gbe => gp(X_PIPE).be,
             rclk => clk, rbaddr => rbaddr, rdata => rdata);
end architecture;
```

Check it elaborates in GHDL, levers on and off:
```bash
WK=/mnt/storage/fk33_builds/scratch/ajo/t9_ooc; mkdir -p $WK
for f in rtl/util_pkg.vhd rtl/model_cfg_pkg.vhd rtl/llama_map_pkg.vhd rtl/region_mem.vhd \
         rtl/act_mem_dp.vhd rtl/a_io.vhd rtl/a_io_ooc.vhd; do
  ghdl -a --std=08 -frelaxed --workdir=$WK $f || echo "ANALYZE_FAIL $f"
done
cd $WK
ghdl -r --std=08 -frelaxed --workdir=$WK a_io_ooc --stop-time=100ns > /dev/null 2>&1 && echo OOC_ON_OK
ghdl -r --std=08 -frelaxed --workdir=$WK a_io_ooc -gA_DRAIN_WIDE=false -gA_X_KEEP=false -gA_X_WIDE=false \
  --stop-time=100ns > /dev/null 2>&1 && echo OOC_OFF_OK
cd /home/orencollaco/GitHub/llama.vhdl
```
Expected: `OOC_ON_OK`, `OOC_OFF_OK` (MEASURED, plan scratch); no `ANALYZE_FAIL`.

- [ ] **Step 2: The two rating rows**

Save as `/mnt/storage/fk33_builds/scratch/ajo/add_aio_rows.py` and run it from the repo root (it keeps the file's format, so the diff is additions only):
```python
import json
B = "hw/targets/blocks.json"
b = json.load(open(B))
for name, on in (("a_io_on", "true"), ("a_io_off", "false")):
    b[name] = {
        "top": "a_io_ooc", "clocks": {"clk": "*"}, "extra_files": [], "levers": [],
        "generics": {"A_DRAIN_WIDE": on, "A_X_KEEP": on, "A_X_WIDE": on, "X_PIPE": "1"},
        # spec 6 T1: 4.0 ns leaves half of clk_core's 8.0 ns for the card-level distance
        # an OOC draw cannot see (ESTIMATE, the spec's budget)
        "target_ns": 4.0, "tier": "anchor"}
with open(B, "w") as f:
    json.dump(b, f, indent=2, sort_keys=True)
    f.write("\n")
print("RATE_ROWS_ADDED a_io_on a_io_off")
```
Run: `python3 /mnt/storage/fk33_builds/scratch/ajo/add_aio_rows.py && git diff --stat hw/targets/blocks.json && python3 tools/rate/rate.py status | grep -E '^RATESTATUS vu35p_jc_2l85 a_io_'`
Expected: `RATE_ROWS_ADDED a_io_on a_io_off`; insertions only; two `RATESTATUS vu35p_jc_2l85 a_io_o* - UNRATED` lines. `tier: anchor` for the reason a450 ruling R9 gives: `rate.py preflight` refuses unrated rows of other tiers.

- [ ] **Step 3: State the budget, check the lane, rate both rows (T1)**

```bash
free -g | head -3
for p in /proc/[0-9]*; do
  e=$(readlink $p/exe 2>/dev/null) || continue
  case "$e" in */unwrapped/lnx64.o/vivado*) echo "VIVADO_PRESENT ${p#/proc/}";; esac
done
python3 tools/rate/rate.py run a_io_on  --device vu35p_jc_2l85 --model QWEN38_27B --mem 6G 2>&1 | tee /mnt/storage/fk33_builds/scratch/ajo/t9_rate_on.log  | grep -E '^RATE_RECORD'
python3 tools/rate/rate.py run a_io_off --device vu35p_jc_2l85 --model QWEN38_27B --mem 6G 2>&1 | tee /mnt/storage/fk33_builds/scratch/ajo/t9_rate_off.log | grep -E '^RATE_RECORD'
```
Expected: no `VIVADO_PRESENT`; the budget said out loud (ESTIMATE 4 GB peak under a 6 GB cap, `llama-server` may stay up); one `^RATE_RECORD a_io_on achieved ...` and one `^RATE_RECORD a_io_off achieved ...`.

- [ ] **Step 4: Gate on the records**

```bash
python3 - <<'PY'
import json, sys
ok = True
for n in ("a_io_on", "a_io_off"):
    r = json.load(open("hw/targets/ratings/vu35p_jc_2l85/%s.QWEN38_27B.json" % n))
    ro, u, m = r["route"], r["util"], r["mem"]
    print("T1 %s wns %.3f whs %.3f unrouted %d levels %s start %s end %s LUT %d FF %d BRAM %s peak %.2f GB cap %s"
          % (n, ro["wns"], ro["whs"], ro["unrouted"], ro["levels"], ro["start"], ro["end"],
             u["LUT"], u["FF"], u["BRAM"], m["peak"] / 1e9, m["cap"]))
    if n == "a_io_on":
        ok = ro["wns"] >= 0 and ro["whs"] >= 0 and ro["unrouted"] == 0
print("T1_GATE " + ("PASS" if ok else "FAIL"))
sys.exit(0 if ok else 1)
PY
```
Expected: `T1_GATE PASS`: every path of the levers-on block routes within 4.0 ns. `a_io_off` is the same-tree control: if it also misses 4.0 ns, the miss is not the levers' (record its worst path). If `a_io_on` misses: record the worst path's start, end and levels, and stop; a timing fix is a new task with its own bench and mutant rerun. If `mem.peak` equals the cap, say the run was capped, not sized.

- [ ] **Step 5: Commit T1**

```bash
git add rtl/a_io_ooc.vhd hw/targets/blocks.json \
        hw/targets/ratings/vu35p_jc_2l85/a_io_on.QWEN38_27B.json hw/targets/ratings/vu35p_jc_2l85/a_io_off.QWEN38_27B.json
git commit -m "T1: a_io with the card's region file and activation memory rated routed at 4.0 ns on the JC part (levers on, off as control)"
```

- [ ] **Step 6: The a450 gate design loads x through the group port (T2 code)**

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_t9_a450.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 9 (T2): the a450 gate design loads x through the tiled array's
GROUP port (F3), so the gate times act_mem_dp's group write as the card will use it.
Run from the repo root after Task 7, then regenerate hw/jc/a450/a450_hbm_top.vhd."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("rtl/a450_stub_seq.vhd", [
    ("generic", """    ROWS_IF  : positive := 48
  );""", """    ROWS_IF  : positive := 48;
    -- plan 2026-11-17-a-job-overhead T2: load x 8 elements a write through the tiled
    -- array's group port (A_X_WIDE on the card) instead of the element port
    XG       : boolean := false
  );"""),
    ("ports", """    x_wdata   : out std_logic_vector(15 downto 0);
""", """    x_wdata   : out std_logic_vector(15 downto 0);
    x_gwe     : out std_logic := '0';
    x_gaddr   : out std_logic_vector(15 downto 0) := (others => '0');
    x_gdata   : out std_logic_vector(127 downto 0) := (others => '0');
    x_gbe     : out std_logic_vector(7 downto 0) := (others => '0');
"""),
    ("default", """      start <= '0'; cb_we <= '0'; x_we <= '0';
""", """      start <= '0'; cb_we <= '0'; x_we <= '0'; x_gwe <= '0';
"""),
    ("T_X", """        when T_X =>
          x_we <= '1';
          x_waddr <= std_logic_vector(to_unsigned(cnt, 16));
          x_wdata <= std_logic_vector(lf(15 downto 0));
          if cnt = 63 then cnt <= 0; st <= T_CB; else cnt <= cnt + 1; end if;""",
     """        when T_X =>
          if XG then
            -- 64 elements as 8 groups, every lane a different function of lf so no
            -- two lanes fold together, and a random lane enable
            x_gwe   <= '1';
            x_gaddr <= std_logic_vector(to_unsigned(cnt, 16));
            for l in 0 to 7 loop
              x_gdata(l*16+15 downto l*16) <=
                std_logic_vector(lf(15 downto 0) xor to_unsigned(l * 4099 + 1, 16));
            end loop;
            x_gbe   <= std_logic_vector(lf(23 downto 16));
            if cnt = 7 then cnt <= 0; st <= T_CB; else cnt <= cnt + 1; end if;
          else
            x_we <= '1';
            x_waddr <= std_logic_vector(to_unsigned(cnt, 16));
            x_wdata <= std_logic_vector(lf(15 downto 0));
            if cnt = 63 then cnt <= 0; st <= T_CB; else cnt <= cnt + 1; end if;
          end if;"""),
])
edit("hw/jc/a450/gen_a450_hbm_top.py", [
    ("signals", """  signal x_waddr, x_wdata : std_logic_vector(15 downto 0);
""", """  signal x_waddr, x_wdata : std_logic_vector(15 downto 0);
  -- the x group write (plan 2026-11-17-a-job-overhead T2): the stub loads x through it
  signal x_gwe : std_logic;
  signal x_gaddr : std_logic_vector(15 downto 0);
  signal x_gdata : std_logic_vector(127 downto 0);
  signal x_gbe : std_logic_vector(7 downto 0);
"""),
    ("tiled", """             cb_data => cb_data, x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,
             m_arvalid""", """             cb_data => cb_data, x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,
             x_gwe => x_gwe, x_gaddr => x_gaddr, x_gdata => x_gdata, x_gbe => x_gbe,
             m_arvalid"""),
    ("stub generic", """    generic map(NPORTS_W => {NW}, NPORTS_S => {NS}, ADDR_W => {AW}, ROWS_IF => 48)""",
     """    generic map(NPORTS_W => {NW}, NPORTS_S => {NS}, ADDR_W => {AW}, ROWS_IF => 48, XG => true)"""),
    ("stub ports", """             x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,
             y_we => y_we""", """             x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,
             x_gwe => x_gwe, x_gaddr => x_gaddr, x_gdata => x_gdata, x_gbe => x_gbe,
             y_we => y_we"""),
])
print("EDIT_T9_A450 OK")
```

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_t9_a450.py
python3 hw/jc/a450/gen_a450_hbm_top.py | tail -1
python3 hw/jc/a450/gen_a450_hbm_top.py --check | tail -1
python3 -m pytest hw/jc/a450/test_a450.py -q 2>&1 | tail -1
WK=/mnt/storage/fk33_builds/scratch/ajo/t9_a450; mkdir -p $WK
cp -a /mnt/storage/fk33_builds/scratch/ajo/t7_xg/sim_tb_matvec_fk33_desc_tiled_xg/work $WK/work
for f in rtl/a450_stub_seq.vhd hw/jc/a450/a450_tg.vhd hw/jc/a450/a450_hbm_top.vhd; do
  ghdl -a --std=08 -frelaxed --workdir=$WK/work $f 2>&1 | grep -v warning
done
cd $WK && ghdl -e --std=08 -frelaxed --workdir=$WK/work a450_hbm_top && echo A450TOP_ELAB_OK
cd /home/orencollaco/GitHub/llama.vhdl
git add rtl/a450_stub_seq.vhd hw/jc/a450/gen_a450_hbm_top.py hw/jc/a450/a450_hbm_top.vhd
git commit -m "a450 gate: the stub loads x through the tiled array's group port (T2 of the A job-overhead plan)"
```
Expected: `EDIT_T9_A450 OK`; `wrote .../a450_hbm_top.vhd (27 masters)`; `GEN_A450_TOP_CHECK OK`; `22 passed`; `A450TOP_ELAB_OK` (MEASURED, plan scratch). The commit comes before the run because `run_a450.sh` builds a `git archive` of HEAD.

- [ ] **Step 7: T2, the a450 gate with the group port (needs Oren's go: `llama-server` stopped)**

State the budget (about 22 GB under MemoryHigh 24G; the script refuses below cap plus 2 GiB available) and check the lane as in Step 3. Then:
```bash
bash hw/jc/a450/run_a450.sh /mnt/storage/fk33_builds/a450_xg_r1 2>&1 | tee /mnt/storage/fk33_builds/a450_xg_r1.run.out | grep -E '^A450RUN_'
grep -E '^A450HBM_(WNS_ACLK|WNS_CORE|WHS|CHECK_FAIL)' /mnt/storage/fk33_builds/a450_xg_r1/build.log
```
Expected: `A450RUN_PASS <wns>` (aclk_a WNS >= 0 at the real 2.222 ns, `A450HBM_WNS_CORE` >= 0, `A450HBM_WHS` >= 0, no `A450HBM_CHECK_FAIL`). Record `<wns>` beside `a450_hbm_fix_r1`'s `A450RUN_PASS 0.036` (8bf64dfa's tree, without the group port), labelled as a different tree, not a control (ruling P12). Also record the worst `clk_core` path into `act_mem_dp`'s write pins from `results/`'s timing summary. `A450RUN_TIMING_FAIL`: stop, write `docs/debugging/<date>_a450-xg-timing.md`, and ask Oren whether to build without `A_X_WIDE` (spec 8's fallback; F1 and F2 keep about 5.2M of the pair's 7.1M cycles, DERIVED in the spec).

- [ ] **Step 8: The elaboration rows**

Save as `/mnt/storage/fk33_builds/scratch/ajo/edit_elab.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 9: three elaboration rows in sim/elab_check_run.sh.
  d_aio         the card top with A_DRAIN_WIDE, A_X_KEEP and A_X_WIDE true    (pass)
  a_xw          the engine's desc_axi, tiled + split + A_X_WIDE               (pass)
  a_xw_untiled  desc_axi with A_X_WIDE on the non-tiled arm: XW_NEEDS refuses (fail)
Run from the repo root."""
import sys
P = "sim/elab_check_run.sh"
s = open(P).read()
for old, new in [
    ("    a_base|a_chkjob|a_tiled|a_tsplit) echo matvec_int4_desc_axi;;\n",
     "    a_base|a_chkjob|a_tiled|a_tsplit|a_xw|a_xw_untiled) echo matvec_int4_desc_axi;;\n"),
    ("    d_card|d_hostwin|d_adw|d_swgw1|d_swgw8|d_normanchor) echo fk33_llama_top;;\n",
     "    d_card|d_hostwin|d_adw|d_swgw1|d_swgw8|d_normanchor|d_aio) echo fk33_llama_top;;\n"),
    ('    a_tsplit) echo "$AGEN A_TILED=true A_CLK_SPLIT=true";;\n',
     '    a_tsplit) echo "$AGEN A_TILED=true A_CLK_SPLIT=true";;\n'
     '    # plan 2026-11-17-a-job-overhead F3: the x group port, tiled (must elaborate) and\n'
     '    # on the non-tiled arm (XW_NEEDS must refuse it: the teeth of that guard)\n'
     '    a_xw)     echo "$AGEN A_TILED=true A_CLK_SPLIT=true A_X_WIDE=true";;\n'
     '    a_xw_untiled) echo "$AGEN A_X_WIDE=true";;\n'),
    ('    d_adw)    echo "$DCARD A_DRAIN_WIDE=true";;\n',
     '    d_adw)    echo "$DCARD A_DRAIN_WIDE=true";;\n'
     '    # plan 2026-11-17-a-job-overhead: all three of unit A\'s levers, as JC_A_LEVERS=1\n'
     '    d_aio)    echo "$DCARD A_DRAIN_WIDE=true A_X_KEEP=true A_X_WIDE=true";;\n'),
    ("  case \"$1\" in teeth) echo fail;; *) echo pass;; esac\n",
     "  case \"$1\" in teeth|a_xw_untiled) echo fail;; *) echo pass;; esac\n"),
    ('ROWS="${EC_ROWS:-teeth c_base c_tree swg_base swg_w1 swg_w8 a_base a_chkjob d_card d_hostwin d_adw d_swgw1 d_swgw8 d_normanchor a_tiled a_tsplit}"',
     'ROWS="${EC_ROWS:-teeth c_base c_tree swg_base swg_w1 swg_w8 a_base a_chkjob d_card d_hostwin d_adw d_swgw1 d_swgw8 d_normanchor a_tiled a_tsplit a_xw a_xw_untiled d_aio}"'),
]:
    if s.count(old) != 1:
        sys.exit("ANCHOR %r matched %d" % (old[:50], s.count(old)))
    s = s.replace(old, new)
open(P, "w").write(s)
print("EDIT_ELAB OK")
```

```bash
python3 /mnt/storage/fk33_builds/scratch/ajo/edit_elab.py
python3 sim/check_elab_rows.py | tail -1
git add sim/elab_check_run.sh
git commit -m "elab rows: a_xw, a_xw_untiled (must fail: XW_NEEDS), d_aio (all three A levers)"
EC=/mnt/storage/fk33_builds/elab_ajo_$(date +%F)
mkdir -p $EC/gen $EC/out
git archive HEAD | tar -x -C $EC
cp hw/fk33/gen/norm_w_9b.hex hw/fk33/gen/qkn_9b.hex $EC/gen/
git rev-parse HEAD > $EC/HEAD_SHA.txt
EC_ROOT=$EC EC_OUTDIR=$EC/out EC_ROWS="a_xw a_xw_untiled d_aio" bash sim/elab_check_run.sh 2>&1 \
  | tee $EC/out/run.log | grep -E '^ELABCLASS_(UNEXPECTED|ALLDONE|ABORT|CGROUP)'
sed -n '/^=== ELABCLASS_TABLE ===/,$p' $EC/out/run.log
```
Expected: `EDIT_ELAB OK`; `ELABROWS PASS`; no `ELABCLASS_UNEXPECTED` line and `ELABCLASS_ALLDONE rc=0`; the table shows `a_xw pass PASS`, `a_xw_untiled fail FAIL` (`XW_NEEDS`, the teeth of that guard) and `d_aio pass PASS`. The `ELABCLASS_CGROUP` line must say the scope is available (a capped run). One Vivado at a time: the harness waits on presence by `/proc/PID/exe`.

---

### Task 10: The silicon program set (host only)

Four D tables per die over one arena and one release table, plus the F2 teeth table, each checked before anything touches the board. A subagent may do this task (it runs only `gen_layer_program.py` and `dprog_oracle.py`). It may run in parallel with Tasks 6 to 9 once Task 5 has landed.

**Files:**
- Create: `hw/jc/host/jc_ajob_progset.sh`
- Create (output, not committed): `/mnt/storage/fk33_builds/jc_ajob_progs_<YYYY-MM-DD>/card0/`, `card1/` (`base.dtbl`, `token.rel`, `token.arena`, `p0.dtbl` to `p3.dtbl`, `t1.dtbl`, `token.dtbl` = `p3.dtbl`)

**Interfaces:**
- Consumes: Task 5's `--x-keep`, `--a-narrow`, `--xkeep-only`, `rtl_flag`, `decode_d_table`, `OP_A_JOB`, `OP_VEC_NORM`, `RID`; the pad-free reference `/mnt/storage/fk33_builds/jc_nopad_2026-11-16`.
- Produces: the program set Task 12 loads (`$W/card{0,1}/p{0..3}.dtbl`, `t1.dtbl`, `token.{dtbl,rel,arena}`); sentinels `^PROGSET_BASE`, `^PROGSET_FLAGONLY`, `^PROGSET_C10`, `^PROGSET_ARENA`, `^PROGSET_TEETH`, `^PROGSET_TOKEN`, `^PROGSET_OK` / `^PROGSET_FAIL`.

| program | flags | runs | what it attributes |
|---|---|---|---|
| `p0` | `--a-narrow xy` | narrow copy, narrow drain, no keep | the control: today's datapath through `a_io` (P0 overhead only) |
| `p1` | `--a-narrow x` | narrow copy, wide drain | F1 |
| `p2` | `--a-narrow x --x-keep` | narrow copy, wide drain, keep | F1 + F2 |
| `p3` | `--x-keep` | wide copy, wide drain, keep | F1 + F2 + F3, the card's configuration (`token.dtbl`) |
| `t1` | `p3` plus `FLG_X_KEEP` on the first XN consumer after a norm | the RTL must copy and raise FAULTS bit 6 | F2's silicon teeth |

- [ ] **Step 1: Create the script**

Create `hw/jc/host/jc_ajob_progset.sh`:

```bash
#!/usr/bin/env bash
# hw/jc/host/jc_ajob_progset.sh -- the silicon program set of plan
# docs/superpowers/plans/2026-11-17-a-job-overhead.md (Task 10).  HOST ONLY: no broker, no
# board, nothing but tools/gen_layer_program.py and tools/dprog_oracle.py.
#
#   bash hw/jc/host/jc_ajob_progset.sh <outdir>
#
# Per die (A: blocks 0..32 no lm_head, B: blocks 33..63 with lm_head, both pad-free, as
# /mnt/storage/fk33_builds/jc_nopad_2026-11-16), five D tables over ONE arena and ONE rel:
#   p0  --a-narrow xy           control: every A job narrow, no keep (the old datapath)
#   p1  --a-narrow x            F1 only (y wide)
#   p2  --a-narrow x --x-keep   F1 + F2
#   p3  --x-keep                F1 + F2 + F3 (the card's configuration)
#   t1  p3 with FLG_X_KEEP also on the first XN consumer after a norm (F2's silicon teeth)
# Gates, each a line the caller greps (anchored):
#   ^PROGSET_BASE die D == jc_nopad  the unflagged table, rel and arena equal the silicon
#                                    pad-free program byte for byte
#   ^PROGSET_ARENA die D same        every variant's arena and rel equal the base's
#   ^PROGSET_FLAGONLY die D pN ok    every variant differs from the base ONLY in A steps'
#                                    word-0 flag byte (bits 15:8)
#   ^PROGSET_C10 die D pN PASS ...   C10 on every variant, and the flagged counts
#   ^PROGSET_TEETH die D FAIL_AS_EXPECTED  C10 refuses t1 (the program the card must fault on)
#   ^PROGSET_TOKEN die D token.dtbl = p3   token.dtbl/token.rel/token.arena: the card's own program
#   ^PROGSET_OK / ^PROGSET_FAIL <why>
set -uo pipefail
OUT=${1:?usage: jc_ajob_progset.sh <outdir>}
REPO=$(cd "$(dirname "$0")/../../.." && pwd)
G="$REPO/tools/gen_layer_program.py"
O="$REPO/tools/dprog_oracle.py"
MAN0=${MAN0:-/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json}
MAN1=${MAN1:-/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc/manifest.json}
REF=${REF:-/mnt/storage/fk33_builds/jc_nopad_2026-11-16}
fail() { echo "PROGSET_FAIL $*"; exit 1; }
mkdir -p "$OUT"
for d in A B; do
  if [ $d = A ]; then c=card0; F=(--token --shape 27b --manifest "$MAN0" --blocks-range 0:32 --no-lmhead --x-exp 0)
  else                c=card1; F=(--token --shape 27b --manifest "$MAN1" --blocks-range 33:63 --x-exp 0); fi
  W="$OUT/$c"; mkdir -p "$W"
  python3 "$G" "${F[@]}" --d-table "$W/base.dtbl" --rel-file "$W/token.rel" \
      --arena-image "$W/token.arena" > "$W/base.log" 2>&1 || fail "die $d base: see $W/base.log"
  cmp -s "$W/base.dtbl" "$REF/$c/token.dtbl" && cmp -s "$W/token.rel" "$REF/$c/token.rel" \
    && cmp -s "$W/token.arena" "$REF/$c/token.arena" || fail "die $d base differs from $REF/$c"
  echo "PROGSET_BASE die $d == jc_nopad"
  for v in "p0:--a-narrow xy" "p1:--a-narrow x" "p2:--a-narrow x --x-keep" "p3:--x-keep"; do
    n=${v%%:*}; fl=${v#*:}
    # shellcheck disable=SC2086
    python3 "$G" "${F[@]}" $fl --d-table "$W/$n.dtbl" --rel-file "$W/$n.rel" \
        --arena-image "$W/$n.arena" > "$W/$n.log" 2>&1 || fail "die $d $n: see $W/$n.log"
    cmp -s "$W/$n.arena" "$W/token.arena" && cmp -s "$W/$n.rel" "$W/token.rel" \
      || fail "die $d $n: arena or rel differs from the base"
    rm -f "$W/$n.arena" "$W/$n.rel"
    python3 - "$W/base.dtbl" "$W/$n.dtbl" <<'PY' || fail "die $d $n: a byte other than an A flag byte differs"
import sys
a = [int(x, 16) for x in open(sys.argv[1]) if x.strip()]
b = [int(x, 16) for x in open(sys.argv[2]) if x.strip()]
assert len(a) == len(b), "length"
for i, (x, y) in enumerate(zip(a, b)):
    if x == y:
        continue
    assert i % 8 == 0 and (x & 0xFF) == 0, "word %d (step %d, word %d)" % (i, i // 8, i % 8)
    assert (x ^ y) & ~0xFF00 == 0, "word %d: bits outside 15:8" % i
PY
    echo "PROGSET_FLAGONLY die $d $n ok"
    r=$(python3 "$O" --d-table "$W/$n.dtbl" --xkeep-only)
    echo "$r" | grep -qE '^DPROG_ORACLE: PASS' || fail "die $d $n: C10 $r"
    echo "PROGSET_C10 die $d $n PASS $(echo "$r" | grep -E '^DPROG_XKEEP')"
  done
  echo "PROGSET_ARENA die $d same"
  # F2's silicon teeth: p3 plus one flag the dataflow forbids
  python3 - "$W/p3.dtbl" "$W/t1.dtbl" "$REPO" <<'PY' || fail "die $d t1"
import sys
sys.path.insert(0, sys.argv[3] + "/tools")
import dprog_oracle as O
w = [int(x, 16) for x in open(sys.argv[1]) if x.strip()]
st = O.decode_d_table(w)
fk = O.rtl_flag("FLG_X_KEEP")
k = next(i for i in range(1, len(st)) if st[i].opcode == O.OP_A_JOB
         and st[i].src == O.RID["R_XN"] and st[i - 1].opcode == O.OP_VEC_NORM
         and not st[i].flags & fk)
w[8 * k] |= fk << 8
open(sys.argv[2], "w").write("".join("%016X\n" % x for x in w))
print("PROGSET_TEETH_STEP %d" % k)
PY
  python3 "$O" --d-table "$W/t1.dtbl" --xkeep-only > "$W/t1.c10" 2>&1 \
    && fail "die $d t1: C10 passed a forbidden flag"
  echo "PROGSET_TEETH die $d FAIL_AS_EXPECTED $(grep -m1 -E 'C10-xkeep' "$W/t1.c10")"
  # the card's configuration is the token program jc_ctxtest.sh and run_prompt read
  cp "$W/p3.dtbl" "$W/token.dtbl"
  echo "PROGSET_TOKEN die $d token.dtbl = p3"
done
echo "PROGSET_OK $OUT"
```

- [ ] **Step 2: Run it**

```bash
O=/mnt/storage/fk33_builds/jc_ajob_progs_$(date +%F)
bash hw/jc/host/jc_ajob_progset.sh $O 2>&1 | tee $O.log | grep -E '^PROGSET_'
```
Expected (MEASURED, plan scratch, 2 min 39 s): per die `PROGSET_BASE die D == jc_nopad`, four `PROGSET_FLAGONLY die D pN ok`, four `PROGSET_C10 die D pN PASS DPROG_XKEEP ...` (flagged 0, 0, 174, 174 on A; 0, 0, 176, 176 on B; `narrow_x` 306/306/306/0 and `narrow_y` 306/0/0/0 on A), `PROGSET_ARENA die D same`, `PROGSET_TEETH die D FAIL_AS_EXPECTED ... C10-xkeep ...`, `PROGSET_TOKEN die D token.dtbl = p3`; last line `PROGSET_OK <dir>`.

- [ ] **Step 3: Commit the script (not the output)**

```bash
git add hw/jc/host/jc_ajob_progset.sh
git commit -m "jc_ajob_progset.sh: the four attribution programs and the F2 teeth program, checked host-side (C10, flag-byte-only, arena identity)"
```

---
### Task 11: The card build with the three levers (MAIN SESSION ONLY, needs Oren's go)

One build: `JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1`, the over-constraint that closed in Task 2 (`OC`, 2.15 unless Task 2 settled on another value). Ask Oren with AskUserQuestion ("Stop llama-server and build" / "Hold"). If T2 (Task 9 Step 7) has not run yet, run it first in the same window, then this build: one Vivado at a time.

**Files:**
- Create (results): `hw/jc/card/results/jccard_ajob1_<YYYY-MM-DD>/`

**Interfaces:**
- Consumes: Tasks 1 to 9 committed; `JC_A_LEVERS` (Task 8).
- Produces: `/mnt/storage/fk33_builds/jccard_ajob1/results/jc_card.bit`, used by Task 12.

- [ ] **Step 1: Budget and lane** (as Task 2 Step 1). Expected: no `VIVADO_PRESENT`; `llama-server` stopped; about 47 GB including swap stated out loud.

- [ ] **Step 2: Dry run**

```bash
OC=2.15
JC_LINK_REFCLK=gtg JC_LINK_RATE=10.3125 JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 \
  bash hw/jc/card/run_card.sh --dry-run --clk-mhz 125 --impl explore --overconstrain-ns $OC \
  /mnt/storage/fk33_builds/jccard_ajob1 2>&1 | grep -E '^JCCARD_(A_ENV|A_LEVERS|OVERCONSTRAIN)|FK33_A_LEVERS=1'
```
Expected: `JCCARD_A_ENV JC_A_TILED=1 JC_A_CLK_SPLIT=1`, `JCCARD_A_LEVERS JC_A_LEVERS=1`, `JCCARD_OVERCONSTRAIN ns=2.15`, and the `gen_fk33_card.py` command line carrying `FK33_A_LEVERS=1`.

- [ ] **Step 3: The build; check the block design within its first minutes**

```bash
JC_LINK_REFCLK=gtg JC_LINK_RATE=10.3125 JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 \
  bash hw/jc/card/run_card.sh --clk-mhz 125 --impl explore --overconstrain-ns $OC \
  /mnt/storage/fk33_builds/jccard_ajob1 2>&1 | tee /mnt/storage/fk33_builds/jccard_ajob1.run.out
```
While it runs, as soon as `JCCARD_BD_DONE` appears in `/mnt/storage/fk33_builds/jccard_ajob1/build.log`:
```bash
B=/mnt/storage/fk33_builds/jccard_ajob1/build.log
grep -E '^JCCARD_CFG eng\.(A_TILED|A_CLK_SPLIT|A_X_WIDE)|^FK33_SEAMWIRE|^FK33_UNCONNECTED count|^JCCARD_BD_DONE' $B
grep -E 'env  FK33_A_LEVERS' /mnt/storage/fk33_builds/jccard_ajob1/src/hw/fk33/rtl/fk33_card.vhd
grep -E 'A_DRAIN_WIDE +=> true|A_X_KEEP +=> true|A_X_WIDE +=> true' /mnt/storage/fk33_builds/jccard_ajob1/src/hw/fk33/rtl/fk33_card.vhd
```
Expected: `JCCARD_CFG eng.A_TILED = true`, `eng.A_CLK_SPLIT = true`, `eng.A_X_WIDE = true`; `FK33_SEAMWIRE 42 seam<->card pins exist on both cells`; `FK33_UNCONNECTED count=0`; `JCCARD_BD_DONE`; the wrapper stamped `FK33_A_LEVERS   = 1` with the three generics `=> true`. Any miss: stop the build (it is a configuration error, not a timing one) and fix it before spending the route.

After synthesis, the generics as bound (the authoritative record, CLAUDE.md):
```bash
grep -hE "Parameter (A_DRAIN_WIDE|A_X_KEEP|A_X_WIDE|A_X_PIPE|X_PIPE) bound to" \
  /mnt/storage/fk33_builds/jccard_ajob1/proj/jc_card.runs/*/runme.log | sort | uniq -c
```
Expected: `A_DRAIN_WIDE`, `A_X_KEEP`, `A_X_WIDE` bound to `1`/`true` in the card and `A_X_WIDE` in the engine; `A_X_PIPE` and `X_PIPE` bound to `1`.

At the end:
```bash
grep -E '^JCCARD_(DONE|FAIL)' $B | tail -1
grep -E '^JCCARD_(OVERCONSTRAIN|OVERCONSTRAIN_RELEASED|A450_SPLIT|A450_PBLOCKS|LINK_CDC_UNEXPECTED|GT_LOC|WNS|WHS)|^ECOA_DONE' $B
```
Expected: as Task 2 Step 3 (`^JCCARD_DONE`, `JCCARD_WNS` >= 0 on both clocks, the release line, `ECOA_DONE commons=1`, `JCCARD_GT_LOC GTYE4_CHANNEL_X0Y0`, `JCCARD_LINK_CDC_UNEXPECTED 0`). This is spec 6's T3. Re-run Task 2 Step 5's `t0.tcl` against `/mnt/storage/fk33_builds/jccard_ajob1/proj/jc_card_routed.dcp` (edit the two paths in a copy, `t3.tcl`) and record the `T0_PATH` lines beside Task 2's: the named paths re-reported, as spec 6 asks.

If `JCCARD_FAIL timing` with the worst paths on a new path (inside `a_io`, the `a_x_g*` nets, `act_mem_dp`'s group port): write `docs/debugging/<date>_jccard-ajob1-timing.md` and ask Oren (spec 8's fallback is a rebuild without `A_X_WIDE`: a second build, his call).

- [ ] **Step 4: Copy into the repo on `JCCARD_DONE`**

Task 2 Step 4's commands with `S=/mnt/storage/fk33_builds/jccard_ajob1` and `D=hw/jc/card/results/jccard_ajob1_$(date +%F)`, plus the `t3_paths.txt` from Step 3.

---

### Task 12: The silicon gate (MAIN SESSION ONLY)

K1 values with every program, the per-fix cycles against the prediction, the 500-token test with the card's program, the breakdown sweep for the measured saving, and F2's teeth last. Never a subagent: every step opens the broker, the BMC or the JTAG.

**Files:**
- Create: `docs/debugging/<YYYY-MM-DD>_jc-a-job-overhead-silicon.md` (the record, in CLAUDE.md's debugging-file shape)
- Create (results): `hw/jc/card/results/jccard_ajob1_<date>/` gains `token_cycles_pN.txt`, `k1_pN.ids`, `predict.txt`, `analysis.txt`
- Create (tools, outside the repo): `/mnt/storage/fk33_builds/breakdown_ajob_<YYYY-MM-DD>/`

**Interfaces:**
- Consumes: Task 11's bitstream; Task 10's program set `$PS=/mnt/storage/fk33_builds/jc_ajob_progs_<date>`; Task 2's `T2BASE_A`, `T2BASE_B`; `/mnt/storage/fk33_builds/breakdown_2026-11-15/{run_sweep.sh,gen_tables.sh,analyze_sweep.py,dryrun.sh}`.
- Produces: the MEASURED per-fix saving, the 500-token verdict, the F2 teeth verdict.

- [ ] **Step 1: Program and load (MAIN SESSION ONLY)**

As Task 2 Step 6, with `BIT=/mnt/storage/fk33_builds/jccard_ajob1/results/jc_card.bit` and `W=/mnt/storage/fk33_builds/jccard_ajob1/silicon`. The side images are generated from `$PS/card0` and `$PS/card1` (runbook 3.2; `jc_side_image.py` reads `token.arena`, which `PROGSET_BASE` proved byte-identical to `jc_nopad`'s), then loaded and verified (`JCVERIFY_PASS 7170`, `6750`, `3`, `3` pieces, 0 bad), broker, seam ID and CAPS, `err=0`, `faults 0x00000000` on both dies.

- [ ] **Step 2: K1 with each program, in order p0, p1, p2, p3 (MAIN SESSION ONLY)**

```bash
for n in p0 p1 p2 p3; do
  bash $REPO/hw/jc/host/jc_bc_lane.sh rezero > $W/rezero_$n.log 2>&1
  RB=(--seq-reset --v2 --dtbl $PS/card0/$n.dtbl --rel $PS/card0/token.rel
      --dtbl2 $PS/card1/$n.dtbl --rel2 $PS/card1/token.rel
      --manifest $MAN0 --manifest2 $MAN1 --qtk $QTK --mv4i $EMB)
  for d in A B; do python3 $REPO/hw/jc/host/jc_seam.py util-clear --sock $SOCK --die $d; done
  $REPO/server/run_prompt --jc $SOCK --jc-die A --jc-die2 B "${RB[@]}" \
    --prompt /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/prompt_k1.txt --max-new 1 --stop -1 \
    --ids-out $W/k1_$n.ids --dump-xout $W/xout_A_k1_$n.txt --dump-xout2 $W/xout_B_k1_$n.txt \
    > $W/k1_$n.out 2> $W/k1_$n.err
  echo "K1 $n last $(tail -1 $W/k1_$n.ids)"
  cmp $W/xout_A_k1_$n.txt /mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11/xout_A_k1.txt && \
  cmp $W/xout_B_k1_$n.txt /mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11/xout_B_k1.txt && echo "K1_ANCHOR_OK $n"
  for d in A B; do
    python3 $REPO/hw/jc/host/jc_seam.py util --sock $SOCK --die $d > $W/util_${n}_$d.txt 2>&1
    python3 $REPO/hw/jc/host/jc_seam.py seam --sock $SOCK --die $d \
      --manifest $( [ $d = A ] && echo $MAN0 || echo $MAN1 ) > $W/seam_${n}_$d.txt 2>&1
    c=$(grep -oE 'seam_cycles_last_go [0-9]+' $W/util_${n}_$d.txt | head -1 | awk '{print $2}')
    echo "KCYC $n die $d ${c:-UNREADABLE} faults $(grep -oE '^faults +0x[0-9a-f]+' $W/seam_${n}_$d.txt | awk '{print $2}')"
  done
done | tee $W/token_cycles.txt
```
Expected: four `K1 pN last 8678` and four `K1_ANCHOR_OK pN`; eight `KCYC` lines, every one `faults 0x00000000`. A value difference on any program stops the task: `p0` isolates `ga_desc`'s FSM around `a_io` on the narrow paths (the value path no GHDL bench covers, spec 5.2), `p1` the wide drain, `p2` the keep, `p3` the wide copy and the card top's `cm_rega` mux (ruling P5); bisect with that order.

- [ ] **Step 3: Cycles against the prediction**

Save as `/mnt/storage/fk33_builds/jccard_ajob1/silicon/predict.py`:
```python
#!/usr/bin/env python3
"""Plan 2026-11-17 Task 12 Step 3: predicted seam cycles per program from the programs'
own step lists (gen_layer_program --json) and Task 2's measured baseline; compared
with the measured KCYC lines.  Model (ruling P14): narrow copy n_cols+3, wide copy
ceil(n_cols/8)+4 (X_PIPE 1), skip 2, narrow drain n_rows, wide drain ceil(n_rows/8)+1;
P0 overhead 2 per A job + 1 per draining job against today's ga_desc."""
import json, math, re, sys
base = {"A": int(sys.argv[1]), "B": int(sys.argv[2])}
steps = {"A": json.load(open(sys.argv[3]))["steps"], "B": json.load(open(sys.argv[4]))["steps"]}
meas = {}
for l in open(sys.argv[5]):
    m = re.match(r"^KCYC (p\d) die (\w) (\d+)", l)
    if m:
        meas[(m.group(1), m.group(2))] = int(m.group(3))
NREG, OP_A, OP_END = 14, 0, 7
bad = 0
for d in "AB":
    last, written = None, set()
    f1 = f2 = f3 = 0; na = nd = 0
    for s in steps[d]:
        if s["opcode"] == OP_END:
            last, written = None, set(); continue
        if s["opcode"] == OP_A:
            na += 1; c, r = s["n_cols"], s["n_rows"]
            keep = last == (s["src"], c) and s["src"] not in written
            if s["dst"] < NREG:
                nd += 1; f1 += r - (math.ceil(r / 8) + 1)
            if keep: f2 += (c + 3) - 2
            else: f3 += (c + 3) - (math.ceil(c / 8) + 4)
            last, written = (s["src"], c), set()
        if s["dst"] < NREG:
            written.add(s["dst"])
    p0 = base[d] + 2 * na + nd
    pred = {"p0": p0, "p1": p0 - f1, "p2": p0 - f1 - f2, "p3": p0 - f1 - f2 - f3}
    for p in ("p0", "p1", "p2", "p3"):
        m = meas.get((p, d))
        diff = None if m is None else m - pred[p]
        ok = diff is not None and abs(diff) <= 2000
        bad += 0 if ok else 1
        print("PREDICT die %s %s predicted %d measured %s diff %s %s"
              % (d, p, pred[p], m, diff, "OK" if ok else "OFF"))
print("PREDICT_DONE off %d" % bad)
```
Then:
```bash
MAN0=/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json
MAN1=/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc/manifest.json
python3 $REPO/tools/gen_layer_program.py --token --shape 27b --manifest $MAN0 --blocks-range 0:32 --no-lmhead --x-exp 0 --no-a --json $W/stepsA.json > /dev/null
python3 $REPO/tools/gen_layer_program.py --token --shape 27b --manifest $MAN1 --blocks-range 33:63 --x-exp 0 --no-a --json $W/stepsB.json > /dev/null
python3 $W/predict.py <T2BASE_A> <T2BASE_B> $W/stepsA.json $W/stepsB.json $W/token_cycles.txt | tee $W/predict.txt
```
Expected: eight `PREDICT ... OK` lines (within about 2k, the breakdown's closure noise) and `PREDICT_DONE off 0`. ESTIMATE from the jc_nopad baseline: `p3` about 19.29M (A) and 18.22M (B), pair about 3.33 tok/s at 125 MHz. An `OFF` line does not fail the task (values are the gate); it means the cycle model is wrong for that lever: record it with the measured numbers and open the question in the debugging file.

- [ ] **Step 4: The 500-token context test with the card's program (MAIN SESSION ONLY)**

```bash
C=/mnt/storage/fk33_builds/jccard_ajob1/ctxtest; mkdir -p $C
export JC_RUN0=$PS/card0 JC_RUN1=$PS/card1 JC_MAN0=$MAN0 JC_MAN1=$MAN1 \
  JC_LOOP_ARGS="--resend-max 1000" JC_QTK=$QTK JC_EMBED=$EMB
JC_LOOP=1 bash $REPO/hw/jc/host/jc_ctxtest.sh pair   $C/n500  500 > $C/ctx_pair.log 2>&1
JC_LOOP=1 bash $REPO/hw/jc/host/jc_ctxtest.sh single $C/n500s 500 > $C/ctx_single.log 2>&1
grep -E '^CTXTEST_(PASS|FAIL)' $C/ctx_pair.log $C/ctx_single.log
for t in input output; do
  cmp $C/n500/${t}_r1.ids  /mnt/storage/fk33_builds/jccard_a450s1c/ctxtest/n500/${t}_r1.ids  && echo "IDS_SAME n500 $t"
  cmp $C/n500s/${t}_r1.ids /mnt/storage/fk33_builds/jccard_a450s1c/ctxtest/n500s/${t}_r1.ids && echo "IDS_SAME n500s $t"
done
grep -lE '^  SET  XKEEP_REF' $C/n500/*seam*.txt $C/n500s/*seam*.txt 2>/dev/null | head -3; echo XKEEP_SCAN_DONE
```
Expected: `CTXTEST_PASS` pair and single, four `IDS_SAME`, and no file listed before `XKEEP_SCAN_DONE` (the card's program never asked for a skip the RTL refused, over 4 x 500 tokens). `jc_ctxtest.sh` reads `token.dtbl` and `token.rel` from `JC_RUN0/1`: `PROGSET_TOKEN` made `token.dtbl` the `p3` table.

- [ ] **Step 5: The breakdown sweep on the card's program (MAIN SESSION ONLY; hours)**

The 2026-11-15 sweep tool, copied and pointed at the pad-free, flagged program:
```bash
BD=/mnt/storage/fk33_builds/breakdown_ajob_$(date +%F)
mkdir -p $BD
cp /mnt/storage/fk33_builds/breakdown_2026-11-15/run_sweep.sh /mnt/storage/fk33_builds/breakdown_2026-11-15/gen_tables.sh \
   /mnt/storage/fk33_builds/breakdown_2026-11-15/analyze_sweep.py /mnt/storage/fk33_builds/breakdown_2026-11-15/dryrun.sh $BD/
sed -i 's/^FULL_A=504; FULL_B=555$/FULL_A=504; FULL_B=488/' $BD/run_sweep.sh
sed -i 's/^FULL = {"A": 504, "B": 555}$/FULL = {"A": 504, "B": 488}/' $BD/analyze_sweep.py
sed -i 's/--blocks-range 0:32 --no-lmhead --x-exp 0 --no-a)/--blocks-range 0:32 --no-lmhead --x-exp 0 --x-keep --no-a)/' $BD/gen_tables.sh
sed -i 's/--blocks-range 33:63 --pad-norms 66 --x-exp 0 --no-a)/--blocks-range 33:63 --x-exp 0 --x-keep --no-a)/' $BD/gen_tables.sh
sed -i 's/for spec in A:card0:504 B:card1:555; do/for spec in A:card0:504 B:card1:488; do/' $BD/gen_tables.sh
grep -c 'FULL_B=488' $BD/run_sweep.sh; grep -c '"B": 488' $BD/analyze_sweep.py
grep -c -- '--x-keep --no-a)' $BD/gen_tables.sh; grep -c 'B:card1:488' $BD/gen_tables.sh; grep -c 'pad-norms' $BD/gen_tables.sh
```
Expected: `1`, `1`, `2`, `1`, then `0` for `pad-norms` outside comments (if the last count is not 0, read the line: only comments may still name it). Then the tables and the prefix check (host only), the simulator dry run, and the sweep:
```bash
REPO=/home/orencollaco/GitHub/llama.vhdl S=$PS bash $BD/gen_tables.sh | grep -E '^(FULL_EQUAL|FULL_DIFF|PREFIX_CHECK|GEN_TABLES)'
```
Expected: `FULL_EQUAL` on both dies (the `--no-a` table equals `$PS/cardN/token.dtbl`, the `p3` table), `PREFIX_CHECK die A N=1..504 bad=0`, `PREFIX_CHECK die B N=1..488 bad=0`, `GEN_TABLES_OK` (MEASURED in the plan scratch for N = 1, 50, 300, 488 on die B: every truncated flagged table is a byte prefix of `p3` plus its END_TOKEN, because the keep rule looks only backwards).
```bash
REPO=/home/orencollaco/GitHub/llama.vhdl S=$PS bash $BD/dryrun.sh 2>&1 | tail -3
JC_SOCK=$SOCK REPO=/home/orencollaco/GitHub/llama.vhdl S=$PS \
  JC_CONTROL_EXPECT_A=<KCYC p3 die A> JC_CONTROL_EXPECT_B=<KCYC p3 die B> \
  bash $BD/run_sweep.sh all 2>&1 | tee $BD/runs_all.out | grep -E '^(SWEEP_DONE|SWEEP_ABORT|K1_ANCHOR_OK|K1_ANCHOR_FAIL)'
python3 $BD/analyze_sweep.py --runs $BD/runs --check $BD/check --pads-b 0 | tee $BD/runs/analysis.txt \
  | grep -E '^(BRKTAB die . A |BRK_IDENTITY|BRK_CLOSURE|BRK_ANALYSIS)'
```
Expected: the dry run passes against the simulator; `SWEEP_DONE` and `K1_ANCHOR_OK` (the sweep's own restore); `BRK_IDENTITY ... OK` and `BRK_CLOSURE ... OK` on both dies, `BRK_ANALYSIS_DONE`. The MEASURED saving is A's per-job control (`a_ctl`, the step duration minus the engine window) against `/mnt/storage/fk33_builds/breakdown_2026-11-15/runs/analysis.txt` (about 13.5k cycles per job before, spec 0): put the two `BRKTAB ... A` rows side by side in the record. If `analyze_sweep.py` refuses `--pads-b 0` or names the removed pad classes, fix the copy in `$BD` (never the original) and say so in the record.

- [ ] **Step 6: F2's teeth, LAST (MAIN SESSION ONLY)**

The `t1` tables flag one XN consumer right after a norm; C10 refused them (Task 10). On silicon the RTL must copy anyway (values right) and latch FAULTS bit 6. The fault is cleared by `SEQ_RESET`, so unlike the 2026-11-16 negative control it costs no reload; it still runs last.
```bash
bash $REPO/hw/jc/host/jc_bc_lane.sh rezero > $W/rezero_t1.log 2>&1
RB=(--seq-reset --v2 --dtbl $PS/card0/t1.dtbl --rel $PS/card0/token.rel
    --dtbl2 $PS/card1/t1.dtbl --rel2 $PS/card1/token.rel
    --manifest $MAN0 --manifest2 $MAN1 --qtk $QTK --mv4i $EMB)
$REPO/server/run_prompt --jc $SOCK --jc-die A --jc-die2 B "${RB[@]}" \
  --prompt /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/prompt_k1.txt --max-new 1 --stop -1 \
  --ids-out $W/k1_t1.ids --dump-xout $W/xout_A_k1_t1.txt --dump-xout2 $W/xout_B_k1_t1.txt > $W/k1_t1.out 2> $W/k1_t1.err
tail -1 $W/k1_t1.ids
cmp $W/xout_A_k1_t1.txt /mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11/xout_A_k1.txt && \
cmp $W/xout_B_k1_t1.txt /mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11/xout_B_k1.txt && echo K1_ANCHOR_OK_T1
for d in A B; do
  python3 $REPO/hw/jc/host/jc_seam.py seam --sock $SOCK --die $d \
    --manifest $( [ $d = A ] && echo $MAN0 || echo $MAN1 ) > $W/seam_t1_$d.txt 2>&1
  grep -qE '^  SET  XKEEP_REF' $W/seam_t1_$d.txt && echo "TEETH_FAULT_SET die $d" || echo "TEETH_FAULT_MISSING die $d"
  grep -E '^status' $W/seam_t1_$d.txt
done
```
Expected: last id `8678`, `K1_ANCHOR_OK_T1` (the copy happened), `TEETH_FAULT_SET die A` and `TEETH_FAULT_SET die B`, and `status ... err=0` on both (the fault does not abort the token: ruling P1). `TEETH_FAULT_MISSING` means the record or the seam path does not work on silicon: stop and open a debugging file.

Then the clear path, with the card's program once more:
```bash
bash $REPO/hw/jc/host/jc_bc_lane.sh rezero > $W/rezero_after_t1.log 2>&1
RB=(--seq-reset --v2 --dtbl $PS/card0/p3.dtbl --rel $PS/card0/token.rel
    --dtbl2 $PS/card1/p3.dtbl --rel2 $PS/card1/token.rel
    --manifest $MAN0 --manifest2 $MAN1 --qtk $QTK --mv4i $EMB)
$REPO/server/run_prompt --jc $SOCK --jc-die A --jc-die2 B "${RB[@]}" \
  --prompt /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/prompt_k1.txt --max-new 1 --stop -1 \
  --ids-out $W/k1_after.ids --dump-xout $W/xout_A_k1_after.txt --dump-xout2 $W/xout_B_k1_after.txt > $W/k1_after.out 2> $W/k1_after.err
for d in A B; do
  python3 $REPO/hw/jc/host/jc_seam.py seam --sock $SOCK --die $d \
    --manifest $( [ $d = A ] && echo $MAN0 || echo $MAN1 ) > $W/seam_after_$d.txt 2>&1
  grep -E '^faults' $W/seam_after_$d.txt
done
tail -1 $W/k1_after.ids
```
Expected: `faults     0x00000000  (none)` on both dies and last id `8678`.

- [ ] **Step 7: The record and the commit**

Write `docs/debugging/<date>_jc-a-job-overhead-silicon.md` in CLAUDE.md's shape: the question (the spec's goal and the predicted saving), the answer up front (K1 per program, the measured cycles per program and the pair tok/s at 125 MHz, DERIVED from the seam counters), the procedure (Steps 1 to 6 in order, what each isolates), the raw `K1`, `KCYC`, `PREDICT`, `CTXTEST`, `IDS_SAME`, `BRKTAB`, `TEETH_*` lines, Measured and REJECTED, measurement traps (the context tests' wall time is host-transport bound and not a speed figure, a450 silicon section 8), corrections, and what stays open (the card-top FSM's value path has silicon coverage only). Then:
```bash
D=hw/jc/card/results/jccard_ajob1_<the date of Task 11's build>
cp $W/token_cycles.txt $W/predict.txt $W/k1_p0.ids $W/k1_p1.ids $W/k1_p2.ids $W/k1_p3.ids \
   $W/k1_t1.ids /mnt/storage/fk33_builds/breakdown_ajob_<date>/runs/analysis.txt $D/
git add $D/jc_card.bit $D/jc_card.ltx $D/PROVENANCE.txt $D/route_status.rpt $D/utilization.rpt \
        $D/clock_interaction.rpt $D/cdc_summary.rpt $D/exceptions.rpt $D/timing_summary.rpt.gz \
        $D/build.log.gz $D/BITSTREAM.sha256 $D/t3_paths.txt $D/token_cycles.txt $D/predict.txt \
        $D/k1_p0.ids $D/k1_p1.ids $D/k1_p2.ids $D/k1_p3.ids $D/k1_t1.ids $D/analysis.txt \
        docs/debugging/<date>_jc-a-job-overhead-silicon.md
git commit -m "A job overhead on silicon: K1 8678 with p0-p3, <A>/<B> cycles (p3), <x.xx> tok/s pair derived; F2 teeth fault seen and cleared"
```
Fill in the dates and numbers before committing. Update `docs/WORKLOG.md`'s board line for this track in the same commit if the main session keeps it there.

---

## Self-review (run against the spec and Oren's decisions, 2026-11-17)

**1. Spec coverage.**

| Spec item | Where |
|---|---|
| Decision 1: close the final a450 tree first (the gate's over-constraint on the card build, a build that closes, the silicon gate) | Tasks 1, 2 |
| Decision 2 / R1: copy-in, drain and the x tag in `rtl/a_io.vhd`, used by the bench, the OOC run and the card | Tasks 3, 4, 9 (T1) |
| 2.1 F1 wide drain, registered `ybw` read, constant `lane0`, run-time fallback on a misaligned offset | Task 3 (`a_io` DS_W, M1-M4), Task 7 (M5 as M10/M10b) |
| 2.2 F2 rule on both sides; RTL record tapped at `region_mem`'s two write ports; `go` clears it; decision 3 (copy and fault) | Task 3 (record, M9-M14), Task 5 (generator, C10, x01-x05), Task 6 (card top), Task 8 (seam bit 6), Task 12 Step 6 (silicon teeth) |
| 2.3 F3 region file client, `a_io` wide copy, x group port through engine and BD, `act_mem_dp`, `X_PIPE` | Tasks 3, 7, 8 |
| Decision 4 / R3: two narrow flags, one bitstream, four programs | Task 5 (`--a-narrow`), Task 10 (`p0`-`p3`), Task 12 Step 2 |
| Decision 5: pad-free die B program | Task 2 (baseline with `jc_nopad`), Task 10 (`PROGSET_BASE == jc_nopad`), Task 12 Step 5 (`FULL_B=488`) |
| 3 interfaces (flags, card ports, engine ports, BD) | Tasks 5, 6, 7, 8 |
| 5.1 `tb_a_io` with real `region_mem` and `act_mem_dp`; x, y, fault, cycle oracles; the listed cases; mutants with attribution | Task 3 |
| 5.2 tiled bench with group loads and gaps; adesc driven-ness; elaboration rows incl. a must-fail; existing rows; full gate; program checks | Task 7 (XG row, adesc), Task 9 (elab rows), Tasks 4 and 7 (full gate), Task 5 |
| 5.3 silicon: load, K1, control and attribution, ctxtest, F2 teeth | Task 12 Steps 1, 2, 3, 4, 6 |
| 6 T0, T1, T2, T3 | Task 2 Step 5 (T0), Task 9 (T1, T2), Task 11 Step 3 (T3 and the T0 paths re-reported) |
| 7 expected saving | the prediction table, Task 12 Step 3 (`predict.py`), Step 5 (the measured per-job control) |
| 8 one card build, rules on memory and `llama-server` | Task 11, memory budget table |
| The breakdown sweep for the measured saving | Task 12 Step 5 |

Gaps found and closed while writing: the card source lists lacked `a_io.vhd` (P15, Task 4); `gen_bd_wrapper`'s port regex matched new comments (Global Constraints, reworded comments, Task 7 Step 3's grep); M5 was killed by a structural assertion, not the value gate (P4, `M10b`); the spec's "C9" is taken (P7, C10); C1 to C9 cannot run on the JC's split manifests (P7, run on the 9B instead); T2's comparison arm cannot produce a result (P12). Not covered, stated in the plan: the card top's `ga_desc` FSM around `a_io` has no GHDL value bench (Task 4 Step 4, Task 12 Step 2 covers it on silicon); `cm_rega` is covered by silicon only (P5).

**2. Placeholder scan.** No "TBD" or "similar to Task N" in code steps. Values that only a run can supply are named as inputs (`T2BASE_A`, `<KCYC p3 die A>`, `<date>`) with the step that produces them.

**3. Type and name consistency.** `a_io`'s port names in Task 3's Interfaces are the ones `ga_desc` (Task 4 script), `tb_a_io`, `a_io_ooc` and the mutant anchors use; `act_mem_dp`'s `gwe/gaddr/gdata/gbe` match `mv4i_tcore`'s map (Task 7) and the benches; the card ports `a_x_gwe/a_x_gaddr/a_x_gdata/a_x_gbe` and `err_xkeep_ref` match `CARD_SEAM_XG` and `SEAM_FROM_CARD` (Task 8) and the adesc bench (Task 7); the engine's `d_x_g*`, `A_X_WIDE`, `X_PIPE` match `CARD_SEAM_XG`, `CONFIG.A_X_WIDE` and the pytest (Task 8). The replay of every script in task order on a clean archive of HEAD (`REPLAY_OK`) is the mechanical check of this.

**4. Review Focus.** Five lines above, each with its test in the owning task: Task 3 (`tb_a_io` self-overwrite, token boundary, lm_head, tail and misaligned cases; MEASURED passing with `checks=870712` and all four mutant tables OK after the cases were added), Task 5 (`x02`, `x05`), Task 10 (`t1`), Task 12 (K1 with `p3`, the teeth and the clear).

## Measured while planning (plan scratch, 2026-11-17, all on the replayed or verified tree)

    tb_a_io (gate row)                         PASS checks=870712, 14 s; XPIPE 0 and 2 also pass
    sim/mutants a_io / attr_f1 / attr_f2 / attr_f3   MUTANTS_OK 15 / 5 / 7 / 4
    sim:cardtop, adesc, ident, normhbm         OVERALL PASS 4 (2 min 2 s)
    tb_matvec_fk33_desc_tiled_xg               PASS 2812 s, subsystem A is bit-exact with ref (OVERALL PASS 1)
    mutate_a_drain_wide: W0w SURVIVED, M10_wgmux_arm KILLED(ABORT), M10_wgmux_arm_N SURVIVED, M10b KILLED
    gen_cardtop --check --bench OK; gen_fk33_engine --check OK; gen_fk33_card --check OK;
    gen_pcieep --check PASS; gen_a450_hbm_top --check OK; test_a450.py 22 passed;
    test_run_card.py 70 passed (Task 1); hw/jc/card + hw/jc/a450 247 passed (2 git-archive tests not runnable in a non-git tree)
    check_seam_regs 0 refused; check_bd_ports PASS; check_elab_rows PASS; selfcheck-split OK;
    gen_mv4i_desc --selftest PASS; check_mutation_harness: the same 7 pre-existing findings as HEAD
    C10: A 174 of 306, B 176 of 301; dprog_mutate x01-x05 killed 5 of 5 per die
    9B full oracle: 6246 checks (no flags), 6428 checks (--x-keep), 0 FAIL
    jc_ajob_progset.sh: PROGSET_OK in 2 min 39 s
    fk33_engine: tiled+split+A_X_WIDE elaborates; untiled+A_X_WIDE refused (XW_NEEDS)
    build12_levers_off.patch applies to the regenerated tree (git apply --check)
