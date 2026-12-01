# Subsystem B Widened and Re-clocked (JC 27B): 16 Lanes, Wide Narrow-Movers, Three Head Engines on a 225 MHz Block Clock, the State Mover on aclk_a: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Cut the Jungle Cat 27B card's B job (459,417 cycles, 25 per token on die A and 23 on die B, 59.55% of die A's token) to about 80k clk_core-equivalent cycles, bit-exact, by building B with 16 recurrence lanes and NWIDE (rev 1's levers L and N), three head engines (H), the state mover on aclk_a at 450 MHz (W) and B's block on a new 225 MHz `bclk`, behind the one card switch `JC_B_LEVERS=1`, placed beside its HBM port, timed in a B gate design before the card build, and attributed on silicon against a bench-measured band.

**Architecture:** Rev 1's verified work lands first and unchanged: `B_NWIDE`, the successor levers patch, the value oracle rows, the 27B mover rows, the lane and NWIDE mutants, the `JC_B_LEVERS` switch, the SLR0 pblock and the bound-generic check (Tasks 1 to 6). Lever H then adds `NB_ENG` engines to `gdn_block` (lockstep over contiguous value-head groups, one key head broadcast), per-engine `gdn_head_emit` in front of one shared emit chain that serves heads in a fixed round-robin order, `gdn_y_emit` writing by head (`HEAD_ADDR`, `in_head`), and per-group state and exponent banks in `gdn_state_store` (Tasks 7 to 12), all single-clock and bit-exact against the C oracle. The clocking then splits B into three domains: the four movers on `aclk_a` behind one async-FIFO pair (`gdn_bxfer`, 256 bits at 450 in, 512 at 225 out), the block and the resident store on `bclk`, the adapter on `clk_core`, as a new entity `gdn_bsplit` that `llama_top` instantiates under `B_CLK_SPLIT` (Tasks 13 to 15); the card generators add `bclk` to the `aclk_a` MMCM, move the B/C grant to `aclk_a` with C behind three clock converters, and extend STRAY-NEXTJOB (Task 16). Timing is proved before the card: elaboration rows, the census that decides `NB_ENG` 3 or the spec's fallback 1, routed OOC, and a B gate design in the a450 pattern with routed WNS on all three clocks and a CDC allowed list (Tasks 17 to 21). The profile bench gives the prediction band (Task 22), the gate runs (Task 23), and the card build and silicon are the main session's (Tasks 24, 25).

**Tech Stack:** VHDL-2008 (GHDL 1.0.0 mcode for benches and the gate, Vivado 2023.2 for elaboration rows, the census, the routed OOC, the B gate design and the card build), C (`ref/gdn_block_vec.c`), Python 3 (generators, `sim/mutate_rows.py`, pytest), Tcl (`build_card.tcl`, `jccard_levers.tcl`, `jccard_bplace.tcl`, `census_b27.tcl`, `ooc_b225.tcl`, the new `hw/jc/b225/`), bash (`sim/regress.sh`, `sim/bphase27.sh`, `sim/bphase27x.sh`, `sim/bdeadline.sh`, `hw/jc/card/run_card.sh`, `hw/jc/b225/run_b225.sh`).

**Spec:** `docs/superpowers/specs/2026-11-23-b-lanes-nwide-placement-design.md`, revision 2 (Oren's decisions 1 to 5 at its end bind this plan: bit-exact only; one card build; head-parallel B and the wide state path; the mover on `aclk_a`, B's block on `bclk` = `aclk_a`/2 from the same MMCM). Read it in full before any task.

**Inputs read for this plan:** the spec rev 2; the rev 1 plan at `62a26a1e` (this file's previous content; its Tasks 1 to 6, rulings R1 to R15 and measurements are kept); `docs/superpowers/plans/2026-11-17-a-job-overhead.md` (style, silicon steps); `docs/superpowers/plans/2026-11-12-a450-per-port-tiles.md` and its spec (the clock split and the gate design); `hw/jc/a450/` (`run_a450.sh`, `build_a450.tcl`, `gen_a450_hbm_top.py`, `a450_pblocks.tcl`, `a450_cdc.tcl`); `rtl/mv4i_tcore.vhd`, `rtl/mv_rcross.vhd`, `rtl/mv_tsync.vhd`, `rtl/act_mem_dp.vhd`, `rtl/async_fifo.vhd`; `hw/fk33/gen_pcieep.py` (`check_reset_topology`, `_card_grant_lines`, `_card_reset_lines`); `rtl/gdn_block.vhd`, `rtl/gdn_emit_chain.vhd`, `rtl/gdn_y_emit.vhd`, `rtl/gdn_state_store.vhd`, `rtl/gdn_state_axi.vhd`, `rtl/gdn_state_mem.vhd`, `rtl/bc_port_grant.vhd`, `rtl/llama_top.vhd` (`gb_real`, `gnm`, `qexpp`); `hw/jc/card/gen_jc_card.py`, `build_card.tcl`, `jccard_post.tcl`; `/mnt/storage/fk33_builds/jccard_ajob1d/` (the BD, the synthesis log, the build log); the 2026-11-24 research notes summarised in the controller's brief.

**How this plan was grounded (2026-11-24).** Rev 1's edit scripts (Tasks 1 to 6, plus the host files of rev 1's Tasks 8 and 9, now Tasks 18 and 22) were replayed on a fresh `git archive` of THIS worktree's HEAD `c6455e93` (`/mnt/storage/fk33_builds/scratch/bl/replay3`, by `/mnt/storage/fk33_builds/scratch/bl/r2/replay_all_c645.sh`, the rev 1 `replay_all.sh` with only its target directory changed): every anchor matched exactly once and every check reproduced rev 1's MEASURED results to the line (`ELABROWS PASS: 52 ...`, `levers_off.patch: 4 files, 6 hunks, 3367 bytes`, `123 passed`, `SELFTEST PASS`, `JCCARD_CHECK: PASS`, `105 passed`, `2 passed`, `3 passed`, all of `hw/jc/card` and `hw/jc/host` `298 passed` plus the one history-only test). HEAD differs from rev 1's base `51e04e05` only in `docs/` (MEASURED: `git diff --stat 51e04e05 c6455e93`), so rev 1's GHDL and mutant measurements stand. Every anchor of the NEW tasks (7 onward) was counted exactly once with read-only Python at HEAD or, for files Tasks 1 to 6 edit, in `replay3` (the tree those tasks produce); each task says which. The new RTL is specified by its declarations, its processes and its tests; none of it was run while planning (no Vivado, no long GHDL, no hardware). MEASURED results from the replay trees are marked (MEASURED, plan scratch).

**Working directory.** The worktree `/home/orencollaco/GitHub/llama.vhdl-blanes` (branch `blanes`). Every command runs from its root unless it says otherwise. Save each task's scripts in `BL=/mnt/storage/fk33_builds/scratch/blanes` (create it once: `mkdir -p /mnt/storage/fk33_builds/scratch/blanes`), never under `/tmp`. Scratch for GHDL rows: `REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/<name>`, a new name per run.

## Global Constraints

- No emojis, no em-dashes (code, comments, commit messages, docs). No Co-Authored-By line.
- **Values bit-exact** (spec decision 1): with `JC_B_LEVERS=1`, every y, saved state mantissa, saved state exponent and saved conv tap B produces equals today's card, at `NB_ENG` 3 and at the fallback 1. The GHDL form is the oracle rows of Tasks 2, 3, 9, 10, 14 and 15; the silicon form is the K1 anchor (last id 8678, `xout_A_k1.txt` and `xout_B_k1.txt` byte-identical to `/mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11`).
- With `JC_B_LEVERS` unset, the card is unchanged: the only diff in every generated file is GENSTAMP rows (Tasks 5 and 16 measure it). With `B_CLK_SPLIT` false and `B_NB_ENG` 1, every existing gate row is unchanged (`gb_real` and `gnm` keep their text; the split B is a separate entity).
- `FAST_POP`, `SWEEP_PIPE`, `SCORE_EARLY` stay off on the JC card; only B's levers move.
- Three clocks on the card: `clk_core` 125 MHz (`clk_wiz_0/clk_out3`), `aclk_a` 450 MHz (`clk_wiz_a/clk_out1`), `bclk` 225 MHz (`clk_wiz_a/clk_out2`, new). Every new crossing is a named rule on an allowed list; a crossing report_cdc flags that no rule names fails the build.
- Routed WNS only: no timing figure is a result unless the run contains `route_design`. Routed WNS differences under about 0.75 ns are not results.
- Subagents get no hardware access. Ever. No `xsdb`, `hw_server`, `vivado ... program`, `sqrl_bridge`, XVC, CoE (`tools/jc/coe.py`, `coe_load.py`), no broker against the BMC, no real runs of `hw/jc/host/jc_ctxtest.sh`, `jc_bc_lane.sh`, `jc_seam.py`, `run_prompt --jc`, nothing under `/dev/xdma*`, nothing that opens the Jungle Cat JTAG. Put this line in every subagent brief. Vivado in non-hardware modes (`synth_design`, `place_design`, `route_design`, `report_*`, `open_checkpoint`) is allowed.
- Card builds need Oren's go and run in the main session (`llama-server` must be stopped, his call). Steps marked **MAIN SESSION ONLY** are never given to a subagent. The B gate design (Task 20) also needs `llama-server` stopped (ruling R36): Oren's call before it runs.
- One Vivado per box, gated on presence by `/proc/PID/exe` (never `pgrep -f`, never `pkill -f`, never a `/proc` loop over `cmdline`). State the memory budget out loud before every Vivado run: resident now (`free -g`, swap in use), the job's peak, what is left.
- Nothing expensive under `/tmp` (the session scratchpad included); build roots under `/mnt/storage/fk33_builds/<tag>/`. Copy a bitstream and its logs into the repo as soon as its sentinel appears.
- Stage explicit paths only: never `git add -A`, never `git add .`. Never `git stash`. Never push. Long messages via `git commit -F <file>`. A subagent commits only its own task's files, by explicit path.
- Never put a shell variable anywhere in a path passed to `rm`; one explicit literal path per `rm -rf`.
- Anchor every sentinel grep (`grep -qE '^SENTINEL'`). Read `OVERALL PASS n` from a gate; `PASS 0` is a vacuous pass. `--only` is a SUBSTRING, not a regex.
- A new `sim/tb_*.vhd` is a gate row the moment it exists (tracked or not): every row this plan adds generates its own vectors (`tb_vector_args`) or needs none, so none can turn the gate red for a missing file.
- Never edit `sim/regress.sh` while a gate runs from the same tree.
- Check line 2 of every `.vhd` before editing it: a GENERATED file is changed through its generator and regenerated, never by hand (table under File Structure).
- The 27B GHDL runs need `ulimit -s unlimited` (MEASURED: segfault, rc 139, at the default 8 MB stack). `sim/bphase27.sh`, `sim/bphase27x.sh` set it; the gate gives it to the 27B rows only (`tb_big_stack`).
- Multi-clock benches generate every clock with its own `after` statement at its own period (never a clock derived in a process, which lags a delta and races its own domain's data); `aclk_a` and `bclk` are generated phase-aligned (2,222 ps and 4,444 ps) and ratio-swept (Review Focus 1).

## Review Focus

The five input classes or failure modes the spec implies but does not name, most likely to bite first. Each has its test in the task that owns the code.

1. **A clock ratio other than exactly 2:1, or a drifting phase.** A crossing written against the nominal 450/225/125 can pass at that ratio and drop or duplicate a word at another (a 2:1 that stops being 2:1 in a bench with independent generators is exactly the case where an implicit same-edge assumption breaks). Expected: identical values at 450/225/125, 450/200/125, 450/225/100 and a 450/224.97 drift. Test: Task 13 `tb_gdn_bxfer`, `_r200`, `_rdrift`, `_rfast` (the crossing alone, including bclk faster than aclk); Task 14 `tb_bmover_phases_27b_x` (450/225), `_xr2` (450/200), `_xdrift` (450/224.97, first bclk edge 700 ps late); Task 15 `tb_llama_top_bsplit` (125/450/225), `_bsplit_r200` (125/450/200), `_bsplit_c100` (100/450/225 as ratios). (Pre-flight P13: this line named `_xr3`, `_r2`, `_r3`, which no task creates; rewritten to the rows that exist, which cover the four listed ratios.)
2. **Token 0 against token 1 with three engines.** Token 1 reads the state token 0 wrote, through three banks; a bank skew that only shows on a carried state passes a one-token run. Expected: both tokens bit-exact at NB_ENG 3 and 1. Test: Task 9 rows `tb_gdn_block_vec_h3`, `_h3c` (`TOKENS 2`); Task 22's 27B NB_ENG 3 run; Task 12 mutant H1 (engine 2 on group 1's bank).
3. **The emit chain's per-head deadline at NB_ENG 3.** Three heads arrive together every 1,024 bclk cycles and share one chain; a missed deadline DROPS columns rather than delaying them and every value check still passes on the heads that survive. Expected: zero refused columns with STRICT_PRODUCER on at NB_ENG 3, and a measured margin. Test: every block row runs with `STRICT_PRODUCER` true; Task 11's bisection (`EMIT_PAD`) gives the margin and decides the shared or per-engine chain.
4. **The levers off, byte for byte, through the new switches.** `B_CLK_SPLIT` false and `B_NB_ENG` 1 must leave every existing row unchanged, and `JC_B_LEVERS` unset must leave every generated card file unchanged but its stamp rows. Expected: all pre-existing gate rows PASS unchanged; regenerations show stamp rows only. Test: Task 1 `test_levers_patch_turns_every_lever_off_on_head`; Task 5 Step 6 and Task 16 Step 6 diffs; Task 23's gate against HEAD's row list.
5. **A reset between jobs across three domains.** A one-cycle reset while B is idle must not replay a job, leave a FIFO pointer stale, or start the mover on a phantom toggle (rtl/mv4i_tcore.vhd's RESETS history: a one-cycle reset before job 16 left a crossing almost-full and every beat of the job wrong). Expected: after a one-cycle `rst` between tokens the next job's values are bit-exact. Test: Task 15 row `tb_llama_top_bsplit_rst` (`RST_PULSE_AT 1`: a ONE-cycle `rst` between runs while B is idle), and mutant RR1 (`gdn_bsplit`'s crossing read sides released on plain `rst`) killed there, with its surviving attribution control at the bench's 10-cycle reset (`sim/mutants/b_bsplit_top_rst*.json`, Task 15 Step 5b); the mid-job form is Task 14's R1 on `tb_bmover_phases_xrst`. (Pre-flight P13: the row gained `RST_PULSE_AT` and the mutant was created in Task 15; it is named RR1 because X3 is Task 13's save-guard row.)

## Rulings where the RTL or the tools contradicted the spec

Rev 1's rulings R1 to R15 stand verbatim (found at `51e04e05`; still true at `c6455e93`, which changes no code). R16 onward are rev 2's, found while grounding against `c6455e93`. Each is a deliberate deviation or a decision the spec left to the plan; the reason is the code.

- **R1. NWIDE is not a card-top generic; it becomes `B_NWIDE`.** `gdn_state_store`'s `NWIDE` is a literal `NWIDE        => true,` in `rtl/llama_top.vhd`'s `u_state` instance (and so in the generated `rtl/fk33_llama_top.vhd`), flipped to false at build time by `build12_levers_off.patch`. A wrapper cannot bind a literal. Task 1 adds `B_NWIDE : boolean := true` (today's literal, so every flow that does not patch is unchanged) and the instance reads it.
- **R2. A successor patch, `hw/jc/card/levers_off.patch`.** Build 20's patch edits that literal and no longer applies once the instance reads `B_NWIDE` (MEASURED: `git apply --check` fails on the edited tree). The new patch makes the same four levers off in the same four files, NWIDE as `B_NWIDE`'s default false; `run_card.sh` and `run_ooc27.sh` switch to it. Build 20's file stays as the historical record. The FK33 launch scripts that still name build 20's patch are out of scope (no FK33 change) and keep working on trees before this change only; recorded, not fixed.
- **R3. The synthesis log carries `RECUR_LANES` and `NWIDE`, not `B_RECUR_LANES`.** MEASURED on `jccard_ajob1d`'s `jcc_card_0.vds`: no `B_RECUR_LANES` bind line; seven `Parameter RECUR_LANES bound to: 4` lines and one `Parameter NWIDE bound to: 0`. The gate's "`B_RECUR_LANES 16`, `NWIDE 1`" is read as: every `RECUR_LANES` line 16 and the `NWIDE` line 1, by `jccard_param_check` in `jccard_levers.tcl`, printed as `JCCARD_LEVERS_OK ... NWIDE=on RECUR_LANES=16`. Rev 2 extends it the same way: `NB_ENG` and `CLK_SPLIT` are read by their inner names (Task 21).
- **R4. "SLR0 regions with no `pb_a450_*`" is empty.** Every SLR0 column holds an A pblock: tiles in X0..X6 and `pb_a450_ip_x7` in X7 (MEASURED, `jccard_ajob1d` build log). The rule implemented is "columns contiguous with the port's column that hold no A TILE pblock", with `pb_a450_ip_x7` nested as a child of `pb_b_slr0`. On this floorplan that is X7 alone, so the census has two outcomes, X7 or SLR1 (and rev 2 adds the NB_ENG 1 fallback inside X7).
- **R5. B's pblock is its own switch, `run_card.sh --b-place slr0|slr1`** (default `slr1`, today's placement; `slr0` needs `JC_A_CLK_SPLIT=1`, the only build with the a450 pblocks). A separate switch lets the census decline it without touching the levers.
- **R6. The B value reference.** `ref/gdn_block_vec.c` (the block oracle `sim/tb_gdn_block_vec.vhd` reads) takes the shape on its command line; a 27B block run is too slow for the gate (MEASURED in planning: 3 h 8 min at 4 lanes and 3 h 4 min at 16, 4.98 GB each). So: gate rows at DIM 128 with small head counts, plus one-time 27B runs (Tasks 3 and 22), all bit-exact against the C oracle (y, final state, state exponents, the four flags). Saved mantissas, exponents and conv taps at the 27B shape are checked by `tb_bmover_phases`'s own image and reload checks.
- **R7. `mutate_rows.py` is extended, not replaced** (optional `pass_re` and `vectorgen`).
- **R8. A whole job is the mover phases plus the block run, in series** (`rtl/gdn_job_seq.vhd`); `tb_bmover_phases` stands the block in with a fixed `B_RUN`; the adapter's copy-in and drain (outside both benches) is assumed unchanged by the levers and cancels in the saving. Rev 2 keeps the adapter on `clk_core` (spec 2.4), so this still holds.
- **R9. The prediction is a band, not a point**, over the unmeasured HBM read latency (rev 2 re-expresses it in ns: R30).
- **R10. The 27B mover rows need an unlimited stack**; `sim/regress.sh` gains `tb_big_stack` for exactly those rows (rev 2 adds its 27B rows to it).
- **R11. `hw/fk33/rtl/fk33_card.vhd` embeds an absolute path.** Regenerating it in the worktree writes the worktree's path into `C_QKN_IMAGE`; fold it back to `/home/orencollaco/GitHub/llama.vhdl/...` before committing (`--check` compares modulo that path and cannot catch it).
- **R12. `gen_pcieep.py --check` is STALE at HEAD in this worktree** and the gate's `pcieep` row FAILs at HEAD (MEASURED, before any edit). Pre-existing (the `@REPO@` path fold); Task 23 records it and does not count it against this plan.
- **R13. Elaboration rows are added with their generic, run in Task 17.** No `TEMP_EXEMPT`, no new `EXEMPT`.
- **R14. "`JCCARD_CARD_SLR` unchanged for the non-B card"** is checked as the non-B card's placed sites in SLR0 at most 1% of its total (`JCCARD_CARD_SLR_NONB`).
- **R15. Vivado nested pblocks are unverified.** `set_property PARENT` nests `pb_a450_ip_x7`; Task 18 probes it (`PBPROBE`) before the card build relies on it.
- **R16. B's pool ports, by the RTL.** `hw/jc/card/gen_jc_card.py:23-27` says "B read+write on m0"; `rtl/bc_port_grant.vhd:336-338` (and its muxes from :361) puts B read on port 0 (SAXI_30), B write on port 1 (SAXI_31), C read 0 and C write on port 0, C read 1 on port 1. The RTL wins; Task 16 corrects the docstring.
- **R17. `bclk` is `clk_wiz_a`'s CLKOUT2.** The spec's "`jcc_clk_wiz_a_0`" is the IP instance of the BD cell `clk_wiz_a`; `bclk` is `clk_wiz_a/clk_out2` at 225.000. Both outputs come from one MMCM, so `aclk_a` and `bclk` are RELATED clocks: Vivado times paths between them as synchronous (2:1) and report_cdc does not list them. The async FIFOs between them are kept (spec 2.4; ratio-agnostic, and the benches sweep the ratio) and are timed as ordinary synchronous paths, with no datapath-only bound. `clk_core <-> bclk` is bounded datapath-only exactly as `clk_core <-> aclk_a` is (`hw/jc/a450/a450_cdc.tcl`'s pattern), in the new `hw/jc/b225/b225_cdc.tcl`.
- **R18. NORM_HBM shares `bst_*`'s read channel.** `rtl/llama_top.vhd`'s `gnm` (:1730) muxes the norm gain fetch (`nf_*`, clk_core) onto the store's read master, and the card binds `NORM_HBM => true` (`hw/fk33/rtl/fk33_card.vhd:249`). The spec's domain table does not mention it. Under `B_CLK_SPLIT` the mux and its owed-burst counter run on `b_aclk` (new arm `gnmx`), and the norm fetch reaches it through `rtl/b_nfx.vhd` (AR clk_core to aclk_a and R aclk_a to clk_core async FIFOs, `want`/`own` through two-flop synchronisers). `gnp`/`gnm` keep their text for the unsplit card.
- **R19. Lockstep needs `(VAL_HEADS/NB_ENG) mod KEY_HEADS = 0`.** Value head vh uses key head `vh mod KEY_HEADS` (`rtl/gdn_block.vhd:1138`); engine e at step i holds vh = e*G + i, so all engines read key head i exactly when G is a multiple of KEY_HEADS. 27B: 48/3 = 16 = KEY_HEADS. Refused at elaboration otherwise (`bad_eng_group_not_key_multiple`). Consequences: the 9B card shape (VH 32, KH 16) admits NB_ENG 1 and 2 only, and the elaboration harness binds no MODEL (it elaborates the 9B card top), so the card-top elaboration rows use `B_NB_ENG` 2 and NB_ENG 3 is elaborated on `gdn_block` and `gdn_state_store` alone at 27B; the DIM-128 value rows use KH 2, VH 6 (G = 2); `tb_llama_top`'s shape (KH 2, VH 4) uses NB_ENG 2.
- **R20. z follows the chain's head order.** `gdn_emit_chain`'s z port is one head at a time (`z_valid`/`z_ready`) and the producers present heads 0, 1, 2, ... (`llama_top` `bp`: `z_mant <= zbw(h)`; the bench's `zgen`). With engines the shared chain serves heads in a FIXED round robin, `head_of(n) = (n mod NB_ENG)*G + n/NB_ENG` (`rtl/gdn_eng_pkg.vhd`), and every z producer presents z in that order. The spec names only y's order.
- **R21. `in_head` sits behind a generic.** `gdn_y_emit` gains `HEAD_ADDR` (default false: today's arrival-order address) and `in_head` (default 0), so `sim/tb_gdn_y_emit.vhd` and every existing user are unchanged; `gdn_emit_chain` binds `HEAD_ADDR => true` at every NB_ENG (at NB_ENG 1, `in_head` equals the arrival count, so every address is the same). The running minimum keeps its arrival-count reset (`w_h = 0`); min and max commute.
- **R22. Engines 1..NB_ENG-1 get ADDED ports.** `stx_*`, `sex_*` (state and exponent) and `colx_*` (emit chain) are sized `eng_nx(NB_ENG) = max(NB_ENG-1, 1)` with input defaults, instead of retyping the existing scalar ports: no existing instantiation changes (gdn_block has six instantiation sites, gdn_state_store six, MEASURED by grep), and no null-range port reaches Vivado. The state heads on `stx_*` are GLOBAL head indices (e*G + i), so the store decodes the bank as head / G.
- **R23. The memories are banked by instancing, not edited.** `gdn_state_mem` and `gdn_exp_mem` are unchanged; `gdn_state_store` instantiates NB_ENG of each over G heads, and the mover's wide beat index selects the bank (beat / beats-per-bank). NB_ENG > 1 requires the wide movers (`WIDE` and `NWIDE`; refused otherwise, `bad_engines_need_wide_movers`), so the narrow mover ports never need bank routing.
- **R24. One crossing for four movers.** The movers run strictly in sequence inside a job (`gdn_state_store` `seq`: Q_MANT, Q_EXP, Q_CONV, Q_CONST), so ONE async-FIFO pair (`rtl/gdn_bxfer.vhd`) with a 2-bit tag naming the memory carries all four. The state memory's wide port is 512 bits under the split (`gdn_state_mem` `WPB = 512/WBITS`, 2 at 16 lanes): 225 x 512 = 450 x 256 (the spec's "512 or 1024": 512, decided here; Task 14 records the FIFO's maximum fill); the three narrow memories keep their 256-bit beat ports and take a word in two bclk cycles (their traffic is about 4,700 beats a job, DERIVED from rev 1's beat counts).
- **R25. Flow control into the mover.** `gdn_state_axi` gains `mw_room` (WIDE load: RREADY only with room) and `mr_avail` (WIDE save: a beat request only when the crossing holds one), both defaulting '1', so every existing instance and bench is unchanged. `CLK_SPLIT` requires `WIDE` and `NWIDE` (`bad_split_needs_wide_movers`).
- **R26. The adapter's crossings, per buffer (spec 2.4).** `qkv_b`, alpha/beta and z become `rtl/act_mem_dp.vhd` instances (the a450 dual-clock block RAM: element write on clk_core, one-cycle registered read on bclk; qkv groups are 4-aligned because every segment base is a multiple of KH*DM); y becomes an `act_mem_dp` the other way (write bclk, read clk_core; `S_DRAIN` prefetches one element). The small job values (layer, tk0, z_exp, the alpha/beta exponents, the three qkv exponents, y_exp, the error bits) are QUASI-STATIC: held from the start pulse to the next start and read only after the start toggle crosses (`rtl/mv_tsync.vhd`), bounded datapath-only and named on the allowed list as a450's `job_*` values are. Start and done cross as toggles.
- **R27. The exponent captures move with the block.** The adapter's S_CAPW/S_CAPR handshake with `gdn_exp_capture` (inside `gdn_block`) becomes a bclk sequencer inside `gdn_bsplit` that performs the three captures from the quasi-static qkv exponents before it starts the job. `b_seq_rst` (one pulse per sequence at `go`, `qexpp` :7702) and `tok_adv` (one per token, :6001) become sticky flags carried with the next job's start and applied in bclk first; no B job runs between either event and that start.
- **R28. The grant's C request under the split is the converters' output.** With C behind three `axi_clock_converter`s, `c_req` is the OR of their M-side VALIDs on aclk_a: the converters ARE the synchronisers the spec asks for, and no flop pair is added. The spec's teeth ("a missing synchroniser on the grant handshake") is built as `c_req` driven from C's clk_core VALIDs, killed by report_cdc in the B gate design (Task 20), not by GHDL.
- **R29. `bclk`'s reset comes from the card's `rst`.** As `aclk_a`'s does inside `rtl/mv4i_tcore.vhd`: the card's `rst` (core_reset, which descends from aclk_reset since the a450 fix) is synchronised into bclk (br1..br3) and b_aclk (ar1..ar3) inside `gdn_bsplit`, with every crossing's sides reset in mv4i_tcore's order (write side on the stretched synchronised reset, read side held until it has been seen to rise and fall). No new proc_sys_reset. STRAY-NEXTJOB's extension (Task 16) requires `hbm/AXI_30_ARESET_N` and `AXI_31` on the engine ports' reset net, `bcgrant/rstn` on it, `card/rst` descending from it, and `card/b_aclk`, `card/b_bclk` on `clk_wiz_a`, whose lock is in `lock_and`.
- **R30. The latency band in ns.** Rev 1 swept RD_LAT 0/40/80 clk_core cycles (0/320/640 ns). Under the split the slave model runs on aclk_a, so the swept RD_LAT is 0/144/288 aclk_a cycles (the same 0/320/640 ns), and the prediction pairs rows by ns.
- **R31. `JC_B_LEVERS` requires `JC_A_CLK_SPLIT=1`, from Task 16.** Task 5 as verified requires `JC_A_TILED` only; Task 16 tightens it (spec 2.5) so Task 5's verified edits land intact. `NB_ENG` is a card knob `JC_B_NB_ENG` (1 or 3, default 3 under `JC_B_LEVERS=1`), stamped, so the census fallback (spec 2.6) is a stamp, not an edit.
- **R32. WNS per clock.** `build_card.tcl`'s `JCCARD_WNS` is the design-wide worst path; spec 3.8 names three clocks. Task 21 adds `JCCARD_WNS_CLK <clock> <wns>` for clk_core, aclk_a and bclk and refuses any negative.
- **R33. The aclk_a-side IP list changes under the split.** `a450_ip_chains` (`hw/jc/a450/a450_pblocks.tcl:149`) lists `bc_cdc0`/`bc_cdc1`, which the split removes, and `build_card.tcl` requires 10 IP cells. A variant `a450_ip_chains_bsplit` lists `bc_rs0`, `bc_rs1`, `bcgrant`, `bc_cc0`, `bc_cc1`, `bc_ccw` with the other six (12 cells); the a450 gate's proc is untouched.
- **R34. The card wrapper omits B's clock ports unless asked.** `tools/gen_bd_wrapper.py` exports every port of `fk33_llama_top`; `b_aclk`/`b_bclk` would appear unconnected on every FK33 and levers-off JC card (`FK33_UNCONNECTED` would rise). A new `--omit PORT` option drops a defaulted input from the wrapper; `gen_fk33_card.py` omits both unless `FK33_B_LEVERS=1`, so those cards are unchanged byte for byte.
- **R35. The emit-chain deadline is a bclk cycle count.** Producer and chain share bclk, so the deadline does not depend on bclk's frequency. It is MEASURED by bisection on a new generic `EMIT_PAD` (default 0: idle cycles added to each head's service in the shared chain), with `STRICT_PRODUCER` as the detector (spec 5.4).
- **R36. The B gate design needs about 20 to 24 GB** (the a450 gate's peak, run under `MemoryHigh 24G` with a 26 GiB availability floor), so `llama-server` must be stopped: Oren's call, as for a card build.
- **R37. The split B is a new entity, not a third arm inside `gb_real`.** A clock selected by a signal assignment (`bk <= b_bclk when B_CLK_SPLIT else clk`) lags its source by one delta in simulation, and a process on it then samples data its own domain wrote on the same edge (a race no hardware has). So `gb_real` keeps its text under `not B_CLK_SPLIT`, and `gb_split` instantiates `rtl/gdn_bsplit.vhd` (the adapter, the crossings, the block, the store and the job sequencer, with the `ooc_gdnadapt` seam as its port list plus `b_aclk`, `b_bclk`). The B gate design instantiates the same entity, so the gate times exactly the card's B.

### Pre-flight rulings applied (2026-11-24)

The pre-flight scan (`.superpowers/sdd/2026-11-23-b-lanes-nwide/preflight.md`) returned 14 findings; the controller's rulings P1 to P14 (`progress.md`) are binding and landed as follows. Where a ruling changed code planning had run, the piece was re-run in planning scratch (`/mnt/storage/fk33_builds/scratch/bl/`, see "Measured while planning").

- **P1 (Task 9's WRAP backslash).** Task 9 Step 1: `edit_t9a.py`'s template opens `"""\` (Task 2's form), so line 1 of `tb_gdn_block_vec_h3*.vhd` is the comment, not `\`; Step 1's grep and Expected now read the `ERROR` row label and the intended `no declaration for "nb_eng"`; Step 4's Expected carries the re-run (MEASURED: `_h3c` PASS 207 s, 9,808 cycles per token; `_h3` FAIL on `FIRST y MISMATCH` until Step 2's RTL).
- **P2 (analysis closures).** Task 7 Step 5b (new `$BL/edit_deps.py`, `$BL/deps_check.sh`): `gdn_eng_pkg` into `b_lanes16*`, `b_nwide27*` `deps` and `sim/bphase27.sh` SRCS; Task 8 Step 2 and Task 10 Step 5 check the closures; Task 13 Step 6b: `async_fifo`, `gdn_bxfer`; Task 14 Step 5b: `mv_tsync`; Task 22 Step 4 inherits them; Task 23 Step 2 re-runs every table. Files lists and commits of Tasks 7, 13, 14 carry the JSON files and `bphase27.sh`.
- **P3 (one BPHASE_BLOCK format).** Task 3 Step 1 (header comment and regex, `( engines=[0-9]+)?` optional) and Interfaces define it; Task 9 Step 3 emits `engines=`, Step 4 greps with Task 3's regex; Task 22's description and Step 4 use it verbatim (the `nb=` form is gone).
- **P4 (B_NB_ENG defaults).** Task 16 Step 2: `FK33_B_NB_ENG` unset binds 1 (legal at 9B and 27B), teeth both ways; Step 3 item 7 and Step 4: `JC_B_NB_ENG` defaults to 3 under `JC_B_LEVERS=1`, the only default 3; new Step 5 names each Task 5 test it falsifies (four updated in `test_gen_jc_card.py`, one retired and replaced, three updated in `test_run_card.py`) and keeps `b_levers_teeth` unchanged; Step 6 runs `--selftest` and the `runguard` row.
- **P5 (gdn_bxfer resets).** Task 13 Step 1: four reset ports `load_wrst`, `load_rrst`, `save_wrst`, `save_rrst`; Step 2's bench releases each FIFO's reader after its writer; Interfaces. Task 14 Step 2 item 1 drives the four in `mv4i_tcore`'s order; Step 5's R1 and R2 anchor `load_rrst` and `save_wrst`. Re-run (MEASURED: `OVERALL PASS 4`).
- **P6 (Task 16 / Task 20 cycle).** Task 16 Step 0: the BD-only converter-join probe (Vivado, non-hardware, budgeted), recorded in `hw/jc/card/results/cprobe_<date>/cprobe.txt`; Step 3 item 4 uses it; Task 20 Consumes and Step 1 read the record and no longer probe. Task order table, memory table and File Structure updated.
- **P7 (new booleans need rows).** Task 14 Step 5b: rows `x_rl` (`REPORT_LVL`), `s_x27` (`CLK_SPLIT`, moved from Task 15 Step 6), `s_xr27` (`XFER_REPORT`), by `$BL/edit_elab14.py`. Applied by the same rule where a task adds a boolean: Task 7 Step 5b row `y_ha` (`HEAD_ADDR`; MEASURED: without it `elabrows` is red at Task 7's boundary); Task 11 Step 3 row `c_pe27` if `PER_ENG` is added. Task 17's row list carries all of them.
- **P8 (fk33card stale between Tasks 15 and 16).** Task 15 Step 5c regenerates `hw/fk33/rtl/fk33_card.vhd` through `gen_fk33_card.py`, folds the path (R11), runs `--check` and the `fk33card` row, and regenerates the JC files too if `gen_jc_card.py --check` moved; Files and commit updated.
- **P9 (B_NB_ENG declared twice).** Task 15 Step 1: `gdn_bsplit`'s generics are Task 10's `ooc_gdnadapt` list as is (the MEASURED list's provenance corrected: `B_NWIDE` is Task 1's); Step 3's `gb_split` map lists the names once.
- **P10 (B cell list under the split).** Task 21 Step 3: `jcc_b_cell_names {split}` replaces Task 6's fixed list (`gb_real.*` unsplit, `gb_split.u_bsplit` split), tested both ways with teeth; Step 4.
- **P11 (FIFO off-by-one).** Task 13 Step 2: the full-fill bench (long reader holds on both FIFOs, full-rate writer, asserted holds, occupancy reported) and `RELAXED`; Step 5: `b_bxfer` keeps the spec's off-by-one (X1, X3, one level) and the `DEPTH + 3` rows (X1W, X3W), X2, and the D rows; `b_bxfer_attr` is the same nine on `RELAXED`, all expected PASS (X3 has its control); Steps 4 and 6 carry the re-run (MEASURED: `MUTANTS_OK 9` twice); the full off-by-one survives and is recorded in Step 6 as a finding with the guard sweep.
- **P12 (memory during Task 18).** Task 18 Steps 3 and 4: a `MemAvailable` guard printed and enforced at run time (need 16 GiB, refused below 18), `llama-server` Oren's call; the memory table notes it.
- **P13 (Review Focus rows).** Review Focus 1 rewritten to the rows that exist (`_xdrift`; `_bsplit_r200`, `_bsplit_c100`). Review Focus 5: rows created as preferred: Task 15 Step 4's `RST_PULSE_AT` on `tb_llama_top_bsplit_rst` (Step 5's table) and Step 5b's reset mutant, named RR1 (X3 is Task 13's), with its surviving control. File Structure's `b_bsplit_rst*` attribution corrected to Task 14.
- **P14 (self-inconsistencies).** Task 18 Step 3: six `BCENSUS_SITES`; Task 19 Files and Step 2: `b27_generics.tcl` created, `census_b27.tcl` and `test_census_b27.py` modified; Task 15 Interfaces: `CLK_HALF_G` removed, the real generics listed; Task 16 Step 4: `jc_b_nb_eng=` written to PROVENANCE.

Also fixed while applying them (not rulings, each one line): every row grep (Tasks 2, 3, 7, 8, 9, 10, 13, 14, 15, 16, 23) matches the `ERROR` label (a build failure's per-row label is `ERROR`; only the summary says `BUILD-ERROR`, MEASURED), and `^ OVERALL` is anchored in Tasks 13 to 15; Review Focus 4's "Task 16 Step 8" (now Step 6); Task 14's "rev 1's five" mover rows (three); Task 16 Step 3's "two-line" anchor (three lines); Task 22 Step 5's unset `$NB`; Task 23 Step 1's expected count (21); Task 25's K1 citation (spec 3.9).

## Predicted cycles per token (DERIVED; the silicon gate compares against Task 22's output, not these)

Rev 1 (L+N), from rev 1's MEASURED mover phases and block runs at the 27B shape (planning):

| | value | source |
|---|---|---|
| mover, today (L4, NWIDE off, RD_LAT 40) | 216,061 | MEASURED (planning, rev 1) |
| mover, L16 NWIDE on (RD_LAT 40) | 107,914 | MEASURED (planning, rev 1) |
| block run, 27B, 4 lanes / 16 lanes | about 220,776 / 73,202 | MEASURED (planning, rev 1): 441,552.5 and 146,404.5 ns over 2 runs at 1 ns |
| job saving, L+N | about 255,721 | DERIVED |
| pair at 125 MHz, L+N | about 4.95 tok/s | DERIVED |

Rev 2 (L+N+H+W+bclk), ESTIMATE until Task 22 measures it, in clk_core-equivalent cycles (x 125/225 for bclk, x 125/450 for aclk_a):

| part | estimate | arithmetic |
|---|---|---|
| block run, NB_ENG 3, bclk | about 40,434 bclk = 22,463 equivalent | 73,202 - (49,152 - 16,384) sweep cycles; x 125/225 |
| mantissa load + save, aclk_a | 27,307 to 40,960 equivalent | 2 x 49,152 beats at 1 per aclk_a cycle x 125/450, and the same at 66.7% (spec 2.4) |
| exponent, conv-tap, constant movers | about 3,900 equivalent | rev 1's NWIDE phases 6,969 cycles, bound by bclk's 256-bit narrow-memory write, x 125/225 |
| job sequencer refill | about 1,430 equivalent | rev 1's `seq` 2,574 x 125/225 |
| adapter + seam, clk_core | about 22,600 | rev 1's residual, unchanged (R8) |
| **job** | **about 77,700 to 91,350** | sum |
| die A token (25 jobs) | about 9.72M to 10.06M | 19,285,763 - 25 x (459,417 - job) |
| die B token (23 jobs) | about 9.42M to 9.73M | 18,217,913 - 23 x (459,417 - job) |
| pair at 125 MHz seam | about 6.3 to 6.5 tok/s | 125e6 / (A + B) |
| fallback NB_ENG 1 | job about 110k to 123k, pair about 5.6 tok/s | block 73,202 x 125/225 = 40,668 instead of 22,463 |

The spec's ~80k and ~6.6 tok/s sit at the fast end of this band. Task 22 replaces every line with the bench's own numbers.

## Memory budget (quote these, not older figures)

| Job | Peak | Where | Notes |
|---|---|---|---|
| GHDL `tb_gdn_block_vec_d128`, `_l16` | about 0.5 GB (MEASURED) | either box | 127 s and 108 s (MEASURED) |
| GHDL `tb_gdn_block_vec_h3`, `_h3c` | ESTIMATE under 1 GB | either box | ESTIMATE 3 to 5 min each |
| GHDL `tb_bmover_phases_27b`, `_27b_ctl` | about 5 GB each (MEASURED) | workstation | 26 s each (MEASURED); unlimited stack |
| GHDL `tb_bmover_phases_27b_h3`, `_27b_x*` | ESTIMATE 5 to 6 GB each | workstation | unlimited stack; the split rows simulate three clocks, ESTIMATE 2 to 4 min |
| GHDL `tb_llama_top_bsplit*` | ESTIMATE as `tb_llama_top_bconst_normhbm` plus 20% | either box | the slowest new gate rows |
| `sim/bphase27.sh` | about 5 GB, one GHDL at a time | workstation | about 6.5 h (MEASURED, planning) |
| `sim/bphase27x.sh` | about 5 GB, one at a time | workstation | ESTIMATE 3 to 5 h (the NB_ENG 3 27B block run dominates) |
| `sim/mutate_rows.py` tables | 0.5 to 6 GB per row, rows serial | workstation | |
| Full GHDL gate `--jobs 1` | 2.13 GiB (MEASURED) | workstation or BC-250 | hours |
| `sim/elab_check_run.sh` rows | under the harness's 11G cap | one Vivado lane | |
| Vivado BD-only converter probe (Task 16 Step 0) | ESTIMATE 3 to 5 GB | workstation, one Vivado | no synthesis; refused below 7 GiB `MemAvailable` |
| Vivado `census_b27.tcl` (OOC syntheses, serial) | ESTIMATE 8 to 16 GB; `MemoryHigh=20G` and the swap guard | workstation, one Vivado | the NB_ENG 3 `gdn_block` is the largest; refused below 18 GiB `MemAvailable` (P12) |
| Vivado `ooc_b225.tcl` (routed OOC, serial) | ESTIMATE 12 to 18 GB; `MemoryHigh=20G` | workstation, one Vivado | |
| B gate design `run_b225.sh` | ESTIMATE 20 to 24 GB (the a450 gate's figure), `MemoryHigh 24G`, swap kill 8 GiB | workstation alone, `llama-server` stopped (Oren's call, R36) | ESTIMATE 2 to 4 h |
| JC card build `run_card.sh` | about 47 GB including swap (MemoryHigh 24G, swap guard 30 GiB) | workstation alone, `llama-server` stopped (Oren's call) | 2.5 to 3.5 h |

The workstation has 31 GiB and `llama-server` holds about 18. Check swap before starting any 27B GHDL run next to anything else. The BC-250 is a second GHDL lane only (15.2 GB; the 27B rows fit one at a time; fish shell; sync first with `bash ~/GitHub/DevOps/bc250-sync-llama-vhdl.sh`).

## File Structure

| File | Kind | Responsibility | Task |
|---|---|---|---|
| `rtl/llama_top.vhd` | hand-written (feeds `tools/gen_cardtop.py`) | `B_NWIDE` (1); `B_NB_ENG`, z order, stx/sex wiring (10); `B_CLK_SPLIT`, `b_aclk`/`b_bclk` ports, `gb_split`, `gnmx` (15) | 1, 10, 15 |
| `sim/ooc_gdnadapt_extract.py` | generator | the extracted top's generics; `gb_real`'s new start line | 1, 10, 15 |
| `rtl/fk33_llama_top.vhd`, `rtl/ooc_gdnadapt_top.vhd` | GENERATED | regenerated | 1, 10, 15 |
| `sim/elab_check_run.sh` | harness | rows `d_blv`, `d_bnw0`, `d_bl32`, `s_nw27` (1); `y_ha` (7, P7); `d_bh2`, `d_bh4`, `g_h27`, `s_h27` (10); `x_rl`, `s_x27`, `s_xr27` (14, P7); `d_bsx`, `d_bsxnw0`, `b_x27` (15) | 1, 7, 10, 14, 15 (added), 17 (run) |
| `hw/jc/card/levers_off.patch` | new, generated once | the four levers off on a `B_NWIDE` tree | 1 |
| `hw/jc/card/run_card.sh`, `run_ooc27.sh`, `build_card.tcl` | hand-written | the patch (1); `JC_B_LEVERS` (5); `--b-place` (6); `JC_B_NB_ENG`, the split requirement (16); B CDC, per-clock WNS, bind checks (21) | 1, 5, 6, 16, 21 |
| `sim/tb_gdn_block_vec.vhd` | bench | `BPHASE_BLOCK` (2); `NB_ENG`, `EMIT_PAD`, multi-port memory model, z order (9) | 2, 9 |
| `sim/tb_gdn_block_vec_d128.vhd`, `_l16.vhd`, `ref/gdn_block_vec_d128.c` | new rows | DIM 128 at 4 and 16 lanes | 2 |
| `sim/tb_gdn_block_vec_h3.vhd`, `_h3c.vhd`, `ref/gdn_block_vec_h6.c` | new rows | KH 2, VH 6, DIM 128, 16 lanes, NB_ENG 3 and 1 | 9 |
| `sim/regress.sh` | harness | vectors, stop times, `tb_big_stack` | 2, 3, 9, 10, 14, 15 |
| `sim/bphase27.sh`, `sim/mutants/b_lanes16*.json`, `sim/mutants/b_nwide27*.json` | analysis closures | each new source appended in the task that adds it (P2): `gdn_eng_pkg` (7), `async_fifo`, `gdn_bxfer` (13), `mv_tsync` (14) | 7, 13, 14 |
| `sim/tb_bmover_phases.vhd` | bench | `NB_ENG` (10); `CLK_SPLIT`, `ACLK_PS`, `BCLK_PS`, ns lines (14) | 10, 14 |
| `sim/tb_bmover_phases_27b*.vhd` | new rows | 27B mover: rev 1 (3); NB_ENG 3 (10); split at three ratios (14) | 3, 10, 14 |
| `sim/bphase27.sh`, `sim/bphase27x.sh` | tools | rev 1's 27B profile (3); rev 2's (22) | 3, 22 |
| `sim/mutate_rows.py`, `sim/mutants/*.json` | harness, tables | rev 1 tables (4); `b_heng3`, `b_heng3_attr` (12); `b_bxfer`, `b_bxfer_attr` (13); `b_bsplit_rst`, `b_bsplit_rst_attr` (14); `b_bsplit_top_rst`, `b_bsplit_top_rst_attr` (15, P13) | 4, 12, 13, 14, 15 |
| `hw/fk33/gen_fk33_card.py`, `hw/fk33/gen_pcieep.py` | generators | `FK33_B_LEVERS` (5); split generics, `--omit`, the B reset rules and teeth (16) | 5, 16 |
| `tools/gen_bd_wrapper.py` | generator | `--omit` | 16 |
| `hw/fk33/rtl/fk33_card.vhd` | GENERATED | stamp rows (5, 16); `b_aclk`/`b_bclk` wrapper ports until Task 16's `--omit` (15, P8) | 5, 15, 16 |
| `hw/jc/card/gen_jc_card.py` | generator | `JC_B_LEVERS` (5); `JC_B_NB_ENG`, bclk, card clock pins, grant on aclk_a, C converters, R16 docstring (16) | 5, 16 |
| `hw/jc/card/results/cprobe_<date>/cprobe.txt` | results | the converter-to-grant join probe (BD only, Vivado non-hardware), read by Tasks 16 and 20 (P6) | 16 |
| `hw/jc/card/jc_card_bd.tcl`, `jc_card.xdc`, `jc_card_top.vhd` | GENERATED | stamp rows | 5, 16 |
| `hw/jc/card/jccard_bplace.tcl`, `jccard_levers.tcl`, `test_*.py` | Tcl, tests | rev 1 (6); the split-aware B cell list (`gb_real.*` or `gb_split.u_bsplit`, P10), `NB_ENG`/`CLK_SPLIT` bind checks (21) | 6, 21 |
| `rtl/gdn_eng_pkg.vhd` | new | `nat_arr`, `s8_arr`, `eng_nx`, `head_of` | 7 |
| `rtl/gdn_y_emit.vhd` | hand-written | `HEAD_ADDR`, `in_head` | 7 |
| `sim/tb_gdn_y_emit_hperm.vhd` | new row | permuted arrival gives in-order y | 7 |
| `rtl/gdn_emit_chain.vhd` | hand-written | `NB_ENG`, `EMIT_PAD`, `colx_*`, per-engine head_emit, fixed round robin | 8 |
| `rtl/gdn_block.vhd` | hand-written | `NB_ENG`, `EMIT_PAD`, engines, vbuf banks, `stx_*`/`sex_*` | 9 |
| `rtl/gdn_state_store.vhd` | hand-written | `NB_ENG` banks (10); `CLK_SPLIT`, `aclk`, the store-side port engine (14) | 10, 14 |
| `rtl/gdn_state_axi.vhd` | hand-written | `mw_room`, `mr_avail` | 14 |
| `rtl/gdn_bxfer.vhd` | new | the mover/store crossing, one reset per FIFO per side (P5) | 13 |
| `sim/tb_gdn_bxfer.vhd`, `sim/tb_gdn_bxfer_r*.vhd` | new rows | the crossing at four ratios, full fill, `RELAXED` control (P11) | 13 |
| `sim/bdeadline.sh`, `docs/debugging/<date>_b-emit-deadline-nb3.md` | tool, record | EMIT_PAD bisection | 11 |
| `rtl/gdn_bsplit.vhd`, `rtl/b_nfx.vhd` | new | the split B; the norm-fetch crossing | 15 |
| `sim/tb_llama_top.vhd`, `sim/tb_llama_top_bsplit*.vhd`, `sim/tb_llama_top_bh2.vhd` | bench, rows | `B_NB_ENG` (10); `B_CLK_SPLIT`, `ACLK_HALF`, `BCLK_HALF`, `BCLK_OFF`, `RST_PULSE_AT` (15) | 10, 15 |
| `hw/jc/card/census_b27.tcl`, `test_census_b27.py`, `docs/debugging/<date>_b-census-27b.md` | new | arms off, on1, on3 against X7; `PBPROBE`; the NB_ENG decision | 18 |
| `hw/jc/card/ooc_b225.tcl`, `test_ooc_b225.py`, `b27_generics.tcl` | new | routed OOC at 225 and 450; the census's source and generic lists, shared (P14) | 19 |
| `hw/jc/card/census_b27.tcl`, `test_census_b27.py` | Tcl, test | read their lists from `b27_generics.tcl` | 19 |
| `hw/jc/b225/` (`gen_b225_top.py`, `b225_top.vhd`, `b225_bd.tcl`, `b225.xdc`, `b225_cdc.tcl`, `build_b225.tcl`, `run_b225.sh`, `test_b225.py`), `rtl/b225_stub_seq.vhd` | new | the B gate design | 20 |
| `hw/jc/a450/a450_pblocks.tcl` | Tcl | `a450_ip_chains_bsplit` (the a450 proc unchanged) | 21 |
| `hw/jc/host/jc_blanes_predict.py`, `test_jc_blanes_predict.py` | new, host only | the per-die band | 22 |
| `hw/jc/card/results/jccard_blanes1_<date>/` | results | bitstream and reports | 24 |
| `docs/debugging/<date>_jc-b-lanes-nwide-silicon.md` | record | silicon | 25 |

### Generated files: generator, inputs, and how to regenerate (line 2 of each says GENERATED)

| File | Generator | Out-of-band inputs (GENSTAMP) | Regenerate with | Check |
|---|---|---|---|---|
| `rtl/fk33_llama_top.vhd` | `tools/gen_cardtop.py` from `rtl/llama_top.vhd` | none | `python3 tools/gen_cardtop.py` | `python3 tools/gen_cardtop.py --check --bench` (`GEN_CARDTOP_CHECK: OK`), gate row `sim:cardtop` |
| `rtl/ooc_gdnadapt_top.vhd` | `sim/ooc_gdnadapt_extract.py` from `rtl/llama_top.vhd` | none | `python3 sim/ooc_gdnadapt_extract.py rtl/llama_top.vhd rtl/ooc_gdnadapt_top.vhd` | gate row `gdnstale` |
| `hw/fk33/rtl/fk33_card.vhd`, `fk33_bc_grant.vhd` | `hw/fk33/gen_fk33_card.py` (through `tools/gen_bd_wrapper.py`) | `FK33_A_LEVERS`, `FK33_A_ROWS_IF`, `FK33_C_KV_BLOCK`, `FK33_C_MAXPOS`, `FK33_MODEL`, `FK33_B_LEVERS` (Task 5), `FK33_B_NB_ENG` (Task 16); committed with all unset | every `FK33_*` unset, then fold the path (R11) | `python3 hw/fk33/gen_fk33_card.py --check` (`FK33_CARD_CHECK: OK`) |
| `hw/jc/card/jc_card_bd.tcl`, `jc_card.xdc`, `jc_card_top.vhd` | `hw/jc/card/gen_jc_card.py` (scratch `git archive` of HEAD) | `JC_A_CLK_SPLIT`, `JC_A_LEVERS`, `JC_A_TILED`, `JC_CLK_CORE_MHZ`, `JC_LINK_RATE`, `JC_LINK_REFCLK`, `JC_B_LEVERS` (Task 5), `JC_B_NB_ENG` (Task 16); committed with all unset | commit the generator first, then every `JC_*` and `FK33_*` unset | `python3 hw/jc/card/gen_jc_card.py --check` (`JCCARD_CHECK: PASS`) |
| `hw/jc/b225/b225_top.vhd` | `hw/jc/b225/gen_b225_top.py` | none | `python3 hw/jc/b225/gen_b225_top.py` | `--check` (`GEN_B225_TOP_CHECK OK`) |
| `hw/jc/card/levers_off.patch` | Task 1's `make_levers_patch.py` (once) | the tree at Task 1's first commit | rerun the script on a fresh scratch dir | `test_levers_patch_turns_every_lever_off_on_head` |

Every other `.vhd` this plan edits was checked at line 2 and is hand-written (MEASURED at `c6455e93`): `rtl/llama_top.vhd` (a generator INPUT: edit, then regenerate both files above), `rtl/gdn_block.vhd`, `rtl/gdn_emit_chain.vhd`, `rtl/gdn_y_emit.vhd`, `rtl/gdn_state_store.vhd`, `rtl/gdn_state_axi.vhd`, `sim/tb_gdn_block_vec.vhd`, `sim/tb_bmover_phases.vhd`, `sim/tb_llama_top.vhd`.

## Task order and why

| # | Task | Needs | Lane |
|---|---|---|---|
| 1 | `B_NWIDE`, `levers_off.patch`, elab rows (rev 1) | | host |
| 2 | Block value oracle at DIM 128, 4 and 16 lanes (rev 1) | 1 | GHDL |
| 3 | 27B mover rows, big stack, `sim/bphase27.sh` (rev 1) | 2 | GHDL (6.5 h step) |
| 4 | Lane and NWIDE mutants (rev 1) | 2, 3 | GHDL |
| 5 | `JC_B_LEVERS` card switch (rev 1) | 1 | host |
| 6 | B's SLR0 pblock, bound-generic check (rev 1) | 5 | host |
| 7 | `gdn_eng_pkg`, `gdn_y_emit` `HEAD_ADDR`/`in_head` | | GHDL |
| 8 | `gdn_emit_chain` `NB_ENG`, `EMIT_PAD` | 7 | GHDL |
| 9 | `gdn_block` `NB_ENG`: engines, banks, block rows at NB 3 and 1 | 8 | GHDL |
| 10 | Store banks, `B_NB_ENG` on the card top, mover and llama_top rows | 9 | GHDL |
| 11 | Emit-chain deadline bisection at NB 3 | 9 | GHDL |
| 12 | H teeth: engine skew, dropped `in_head` | 9, 10 | GHDL |
| 13 | `gdn_bxfer` and its multi-clock rows, FIFO teeth | 7 | GHDL |
| 14 | Store `CLK_SPLIT`, mover flow control, split mover rows | 10, 13 | GHDL |
| 15 | `gdn_bsplit`, `b_nfx`, `B_CLK_SPLIT`, split llama_top rows, reset teeth | 14 | GHDL |
| 16 | Card generators: bclk, grant on aclk_a, C converters, `JC_B_NB_ENG`, STRAY-NEXTJOB; Step 0's BD-only converter probe | 5, 6, 15 | host, plus one Vivado (Step 0, P6) |
| 17 | Elaboration rows (all new generics) | 15 | one Vivado |
| 18 | Census: off, on1, on3 against X7; the NB_ENG decision | 15, 17 | one Vivado |
| 19 | Routed OOC: one engine, three engines at 225, the mover at 450 | 18 | one Vivado |
| 20 | The B gate design: routed WNS on three clocks, CDC allowed list, CDC teeth (the converter join from Task 16 Step 0's record) | 16, 19 | one Vivado, llama-server stopped |
| 21 | Card build checks: B CDC rules, per-clock WNS, bind checks, IP chains | 20 | host |
| 22 | The 27B profile at the rev 2 clocks and the prediction band | 15 | GHDL (hours) |
| 23 | The full gate | 1 to 22 | GHDL (hours) |
| 24 | The card build | 23, Oren's go | MAIN SESSION ONLY |
| 25 | Silicon | 24 | MAIN SESSION ONLY |

Value-preserving, lower-risk work lands first (1 to 6), then H in one clock domain (7 to 12), then the clocking (13 to 16), then timing (17 to 21), then the card (22 to 25). Every task leaves the gate green: each new generic defaults to today's behaviour, and each task runs its own rows plus the existing rows its files reach (`--only` substrings named in each task). GHDL tasks can run beside host tasks; the Vivado tasks (Task 16 Step 0's BD-only probe, then 17 to 20) share the one Vivado lane and run one after another. `sim/regress.sh` is edited by Tasks 2, 3, 9, 10, 14, 15 in that order and never while a gate runs.

---

### Task 1: `B_NWIDE` on the card top, the successor levers-off patch, the elaboration table

**Files:**
- Modify: `rtl/llama_top.vhd`, `sim/ooc_gdnadapt_extract.py`, `sim/elab_check_run.sh`, `hw/jc/card/run_card.sh`, `hw/jc/card/run_ooc27.sh`, `hw/jc/card/build_card.tcl`, `hw/jc/card/test_run_card.py`, `hw/jc/card/test_ooc27.py`, `hw/jc/card/test_exactly_once.py`
- Regenerate: `rtl/fk33_llama_top.vhd`, `rtl/ooc_gdnadapt_top.vhd`
- Create: `hw/jc/card/levers_off.patch`

**Interfaces:**
- Produces: top generic `B_NWIDE : boolean := true` on `llama_top` and `fk33_llama_top` (Task 5 binds it); `hw/jc/card/levers_off.patch` (every card build applies it; it sets `B_NWIDE`'s default false); elaboration rows `d_blv`, `d_bnw0`, `d_bl32`, `s_nw27` (Task 17 runs them, Task 18's test reads `s_nw27`).

- [ ] **Step 1: Line 2 and the anchor**

```bash
sed -n 2p rtl/llama_top.vhd
grep -c 'NWIDE        => true,' rtl/llama_top.vhd rtl/fk33_llama_top.vhd
```
Expected: line 2 is prose (`-- THE INTEGRATION TOP LEVEL. ...`), not GENERATED; `1` and `1`.

- [ ] **Step 2: The generic.** Save as `$BL/edit_t1.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 1: gdn_state_store's NWIDE becomes the top-level
generic B_NWIDE (default true, today's literal), so a card wrapper can bind it.
Run from the repo root.  Every anchor must match exactly once."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


GENERIC = """    B_RMS_LANES   : positive := 4;
    -- B_NWIDE (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md): the three
    -- NARROW movers of gdn_state_store (exponents, conv taps, constants) move one AXI
    -- beat per cycle (its NWIDE generic, TRACK BNARROW).  A generic of THIS entity so
    -- the card wrapper can bind it: hw/fk33/gen_fk33_card.py FK33_B_LEVERS=1, set only
    -- by the Jungle Cat's JC_B_LEVERS=1.  DEFAULT TRUE, the literal the instance below
    -- carried since TRACK BNARROW, so no bench of this file changes.  Every card build
    -- applies hw/jc/card/levers_off.patch, which turns this default to false.
    B_NWIDE       : boolean  := true;
"""

edit("rtl/llama_top.vhd", [
    ("generic", "    B_RMS_LANES   : positive := 4;\n", GENERIC),
    ("instance", "                    NWIDE        => true,\n",
     "                    NWIDE        => B_NWIDE,\n"),
])

edit("sim/ooc_gdnadapt_extract.py", [
    ("template", "    B_RMS_LANES   : positive := 4;\n",
     "    B_RMS_LANES   : positive := 4;\n"
     "    -- llama_top's B_NWIDE (plan 2026-11-23-b-lanes-nwide), read inside gb_real's\n"
     "    -- gen_st_tier; default true as in llama_top.\n"
     "    B_NWIDE       : boolean  := true;\n"),
])
print("EDIT_T1 OK")
```

Run and regenerate:
```bash
python3 $BL/edit_t1.py
python3 tools/gen_cardtop.py | tail -1
python3 tools/gen_cardtop.py --check --bench | tail -1
python3 sim/ooc_gdnadapt_extract.py rtl/llama_top.vhd rtl/ooc_gdnadapt_top.vhd | tail -1
grep -c 'NWIDE        => B_NWIDE,' rtl/llama_top.vhd rtl/fk33_llama_top.vhd rtl/ooc_gdnadapt_top.vhd
python3 sim/check_elab_rows.py | tail -3
```
Expected (MEASURED, plan scratch): `EDIT_T1 OK`; `wrote .../rtl/fk33_llama_top.vhd (8632 lines)`; `GEN_CARDTOP_CHECK: OK`; `ooc_gdnadapt_extract: wrote rtl/ooc_gdnadapt_top.vhd, block lines 5479..6532 (1054 lines)`; `1` three times. `check_elab_rows.py` now FAILS, naming `B_NWIDE` false and `gdn_state_store`'s `NWIDE` true as unaccounted (ruling R13): that failure is what Step 3 answers, and it proves the checker sees the new generic.

- [ ] **Step 3: The elaboration rows.** Save as `$BL/edit_elab.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 1 (part 3): four elaboration rows in
sim/elab_check_run.sh, so sim/check_elab_rows.py accounts for B_NWIDE (both arms) and
gdn_state_store's NWIDE (true, no longer a literal anywhere in rtl/) with NO new exemption.
  d_blv   the card top with JC_B_LEVERS's generics, B_RECUR_LANES 16 and B_NWIDE true (pass)
  d_bnw0  the card top with B_NWIDE false, the arm levers_off.patch builds         (pass)
  d_bl32  the card top at 32 lanes, past gdn_state_axi's WPB >= 1 ceiling      (must FAIL)
  s_nw27  gdn_state_store alone at the 27B card's shape, 16 lanes, NWIDE true      (pass)
The rows are RUN in Task 17 (one Vivado lane); adding them here is what check_elab_rows
reads.  Run from the repo root."""
import sys

P = "sim/elab_check_run.sh"
s = open(P).read()
ST27 = ("VAL_HEADS=48 DIM=128 RECUR_LANES=16 LAYERS=48 KEY_HEADS=16 KCONV=4 CONV_LANES=4 "
        "LAYER_STRIDE=1640448 MANT_BYTES=1572864 EXP_BYTES=6144 CONV_BYTES=61440 "
        "CONST_EN=true CONST_STRIDE=82432 CONST_BYTES=82432 MAXB=16 MAXOUT=8 "
        "PIPE=true WIDE=true NWIDE=true")
for old, new in [
    ("    swg_base|swg_w1|swg_w8) echo swiglu_mem;;\n",
     "    swg_base|swg_w1|swg_w8) echo swiglu_mem;;\n"
     "    s_nw27) echo gdn_state_store;;\n"),
    ("    d_card|d_hostwin|d_adw|d_swgw1|d_swgw8|d_normanchor|d_aio) echo fk33_llama_top;;\n",
     "    d_card|d_hostwin|d_adw|d_swgw1|d_swgw8|d_normanchor|d_aio|d_blv|d_bnw0|d_bl32) echo fk33_llama_top;;\n"),
    ('    d_aio)    echo "$DCARD A_DRAIN_WIDE=true A_X_KEEP=true A_X_WIDE=true";;\n',
     '    d_aio)    echo "$DCARD A_DRAIN_WIDE=true A_X_KEEP=true A_X_WIDE=true";;\n'
     '    # plan 2026-11-23-b-lanes-nwide: JC_B_LEVERS\'s two generics (d_blv), the levers\n'
     '    # patch\'s B_NWIDE false (d_bnw0), 32 lanes past gdn_state_axi\'s WPB >= 1 ceiling\n'
     '    # (d_bl32, must FAIL: the teeth of the 16-lane maximum), and the store alone at the\n'
     '    # 27B card\'s shape with 16 lanes and NWIDE (s_nw27)\n'
     '    d_blv)    echo "$DCARD B_RECUR_LANES=16 B_NWIDE=true";;\n'
     '    d_bnw0)   echo "$DCARD B_NWIDE=false";;\n'
     '    d_bl32)   echo "$DCARD B_RECUR_LANES=32 B_NWIDE=true";;\n'
     '    s_nw27)   echo "' + ST27 + '";;\n'),
    ('  case "$1" in teeth|a_xw_untiled) echo fail;; *) echo pass;; esac\n',
     '  case "$1" in teeth|a_xw_untiled|d_bl32) echo fail;; *) echo pass;; esac\n'),
    ('ROWS="${EC_ROWS:-teeth c_base c_tree swg_base swg_w1 swg_w8 a_base a_chkjob d_card d_hostwin d_adw d_swgw1 d_swgw8 d_normanchor a_tiled a_tsplit a_xw a_xw_untiled d_aio}"\n',
     'ROWS="${EC_ROWS:-teeth c_base c_tree swg_base swg_w1 swg_w8 a_base a_chkjob d_card d_hostwin d_adw d_swgw1 d_swgw8 d_normanchor a_tiled a_tsplit a_xw a_xw_untiled d_aio d_blv d_bnw0 d_bl32 s_nw27}"\n'),
]:
    if s.count(old) != 1:
        sys.exit("ANCHOR %r matched %d" % (old[:50], s.count(old)))
    s = s.replace(old, new)
open(P, "w").write(s)
print("EDIT_ELAB OK")
```

```bash
python3 $BL/edit_elab.py
python3 sim/check_elab_rows.py | tail -1
env -u FK33_A_LEVERS -u FK33_A_ROWS_IF -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL \
  python3 hw/fk33/gen_fk33_card.py --check | tail -1
env -u JC_A_CLK_SPLIT -u JC_A_LEVERS -u JC_A_TILED -u JC_CLK_CORE_MHZ -u JC_LINK_RATE -u JC_LINK_REFCLK \
  python3 hw/jc/card/gen_jc_card.py --check | tail -1
```
Expected (MEASURED, plan scratch): `EDIT_ELAB OK`; `ELABROWS PASS: 52 boolean generic names, 28 with an arm no synthesiser has been given, all accounted for (8 elaboration rows, 2 OOC-covered, 13 exempt, 5 on entities nothing instantiates).` (HEAD: 51 names, 6 rows, 13 exempt: the exempt count does not move); `FK33_CARD_CHECK: OK ...`; `JCCARD_CHECK: PASS` (the plain wrapper does not bind `B_NWIDE`, so nothing generated from it changes).

- [ ] **Step 4: Commit**

```bash
git add rtl/llama_top.vhd rtl/fk33_llama_top.vhd rtl/ooc_gdnadapt_top.vhd sim/ooc_gdnadapt_extract.py sim/elab_check_run.sh
git commit -m "B: gdn_state_store's NWIDE becomes the top generic B_NWIDE (default true, today's literal); elab rows d_blv, d_bnw0, d_bl32 (must fail), s_nw27"
```

- [ ] **Step 5: The successor patch.** Build 20's patch no longer applies (ruling R2):
```bash
git apply --check hw/fk33/results/card_build20_2026-09-24/build12_levers_off.patch; echo "rc=$?"
```
Expected: an error on `rtl/llama_top.vhd` and `rc=1` (MEASURED). Save as `$BL/make_levers_patch.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 1: write hw/jc/card/levers_off.patch, the successor
of hw/fk33/results/card_build20_2026-09-24/build12_levers_off.patch for a tree where
gdn_state_store's NWIDE is the top generic B_NWIDE.  The same four levers off, in the same
four files, as build 20's patch: FAST_POP (engine generator and engine), SWEEP_PIPE and
SCORE_EARLY (the attn_block instance of both tops), and NWIDE, now as B_NWIDE's default.

    python3 make_levers_patch.py <scratch-dir> <out.patch>

<scratch-dir> must not exist; it receives a git archive of the repo's HEAD (run from the
repo root), is made a throwaway git repository, edited with exactly-once anchors, and
`git diff` of it is the patch.  Nothing in the repo is written except <out.patch>."""
import os
import subprocess
import sys

if len(sys.argv) != 3:
    sys.exit(__doc__)
scratch, out = sys.argv[1], os.path.abspath(sys.argv[2])
if os.path.exists(scratch):
    sys.exit("ABORT: %s exists; give a fresh directory" % scratch)
os.makedirs(scratch)
arc = subprocess.run(["git", "archive", "HEAD"], stdout=subprocess.PIPE, check=True).stdout
subprocess.run(["tar", "-x", "-C", scratch], input=arc, check=True)
g = ["git", "-C", scratch, "-c", "user.name=patchgen", "-c", "user.email=patchgen@local"]
subprocess.run(g + ["init", "-q"], check=True)
FILES = ["hw/fk33/gen_fk33_engine.py", "hw/fk33/rtl/fk33_engine.vhd",
         "rtl/fk33_llama_top.vhd", "rtl/llama_top.vhd"]
subprocess.run(g + ["add", "--"] + FILES, check=True)
subprocess.run(g + ["commit", "-qm", "base"], check=True)

EDITS = {
    "hw/fk33/gen_fk33_engine.py": [
        ("FAST_POP_DEFAULT = True\n", "FAST_POP_DEFAULT = False\n")],
    "hw/fk33/rtl/fk33_engine.vhd": [
        ("    FAST_POP : boolean := true\n", "    FAST_POP : boolean := false\n")],
    "rtl/fk33_llama_top.vhd": [
        ("    B_NWIDE       : boolean  := true;\n", "    B_NWIDE       : boolean  := false;\n"),
        ("        SWEEP_PIPE => true, SCORE_EARLY => true)\n",
         "        SWEEP_PIPE => false, SCORE_EARLY => false)\n")],
    "rtl/llama_top.vhd": [
        ("    B_NWIDE       : boolean  := true;\n", "    B_NWIDE       : boolean  := false;\n"),
        ("        SWEEP_PIPE => true, SCORE_EARLY => true)\n",
         "        SWEEP_PIPE => false, SCORE_EARLY => false)\n")],
}
for f, pairs in EDITS.items():
    p = os.path.join(scratch, f)
    s = open(p).read()
    for old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %r in %s matched %d times" % (old.strip(), f, n))
        s = s.replace(old, new)
    open(p, "w").write(s)
d = subprocess.run(g + ["diff", "--"] + FILES, stdout=subprocess.PIPE, check=True).stdout
open(out, "wb").write(d)
hunks = d.count(b"\n@@ ") + (1 if d.startswith(b"@@ ") else 0)
print("LEVERS_PATCH wrote %s: %d files, %d hunks, %d bytes" % (out, len(FILES), hunks, len(d)))
```

```bash
python3 $BL/make_levers_patch.py $BL/patchgen hw/jc/card/levers_off.patch
grep -c '^@@' hw/jc/card/levers_off.patch
grep -E '^\+' hw/jc/card/levers_off.patch | grep -vE '^\+\+\+'
```
Expected (MEASURED, plan scratch): `LEVERS_PATCH wrote .../hw/jc/card/levers_off.patch: 4 files, 6 hunks, 3367 bytes`; `6`; exactly these added lines: `FAST_POP_DEFAULT = False`, `FAST_POP : boolean := false`, `B_NWIDE       : boolean  := false;` (twice: `rtl/fk33_llama_top.vhd` and `rtl/llama_top.vhd`), `SWEEP_PIPE => false, SCORE_EARLY => false)` (twice). `$BL/patchgen` is a throwaway tree; leave it (no `rm` with a variable).

- [ ] **Step 6: The flows apply it.** Save as `$BL/edit_t1b.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 1 (part 2): the card and OOC flows apply
hw/jc/card/levers_off.patch (build 20's levers, NWIDE as B_NWIDE's default) instead of
build 20's own patch, which no longer applies once the instance reads B_NWIDE.
Run from the repo root.  Every anchor must match exactly once."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


OLD_PATCH = 'PATCH="$REPO/hw/fk33/results/card_build20_2026-09-24/build12_levers_off.patch"\n'
NEW_PATCH = ('# build 20\'s four levers off (hw/fk33/results/card_build20_2026-09-24/'
             'build12_levers_off.patch),\n'
             '# re-cut for the tree where gdn_state_store\'s NWIDE is the top generic B_NWIDE (plan\n'
             '# 2026-11-23-b-lanes-nwide Task 1): build 20\'s own patch no longer applies.\n'
             'PATCH="$REPO/hw/jc/card/levers_off.patch"\n')

edit("hw/jc/card/run_card.sh", [
    ("header", "#   2. applies build12_levers_off.patch there, refusing if it does not apply cleanly;\n",
     "#   2. applies hw/jc/card/levers_off.patch there, refusing if it does not apply cleanly;\n"),
    ("patch", OLD_PATCH, NEW_PATCH),
    ("fail1", '    || jccard_fail "build12_levers_off.patch does not apply cleanly to $SRC"\n',
     '    || jccard_fail "levers_off.patch does not apply cleanly to $SRC"\n'),
    ("fail2", '    || jccard_fail "build12_levers_off.patch apply (after a clean --check) at $SRC"\n',
     '    || jccard_fail "levers_off.patch apply (after a clean --check) at $SRC"\n'),
])
edit("hw/jc/card/run_ooc27.sh", [
    ("patch", OLD_PATCH, NEW_PATCH),
    ("pre nwide", '  "rtl/fk33_llama_top.vhd|NWIDE        => false,|NWIDE => false"\n',
     '  "rtl/fk33_llama_top.vhd|B_NWIDE       : boolean  := false;|B_NWIDE default false"\n'),
    ("fail1", '    || jcooc27_fail "build12_levers_off.patch does not apply cleanly to $SRC"\n',
     '    || jcooc27_fail "levers_off.patch does not apply cleanly to $SRC"\n'),
    ("fail2", '    || jcooc27_fail "build12_levers_off.patch apply (after a clean --check) at $SRC"\n',
     '    || jcooc27_fail "levers_off.patch apply (after a clean --check) at $SRC"\n'),
])
edit("hw/jc/card/build_card.tcl", [
    ("missing", '    missing { lappend lever_bad "$lv: $detail (build12_levers_off.patch not applied, or the log moved)" }\n',
     '    missing { lappend lever_bad "$lv: $detail (levers_off.patch not applied, or the log moved)" }\n'),
])
OLD_PY = ('PATCH = os.path.join(REPO, "hw", "fk33", "results", "card_build20_2026-09-24",\n'
          '                      "build12_levers_off.patch")\n')
NEW_PY = 'PATCH = os.path.join(REPO, "hw", "jc", "card", "levers_off.patch")\n'
edit("hw/jc/card/test_ooc27.py", [
    ("patch", OLD_PY, NEW_PY),
    ("pre", '    for pat in ["FAST_POP : boolean := false", "NWIDE        => false,",\n',
     '    for pat in ["FAST_POP : boolean := false", "B_NWIDE       : boolean  := false;",\n'),
])
edit("hw/jc/card/test_exactly_once.py", [
    ("sha", '("sha256sum", lambda a: _has(a, "build12_levers_off.patch"), "sha256sum(patch)"),',
     '("sha256sum", lambda a: _has(a, "levers_off.patch"), "sha256sum(patch)"),'),
])
edit("hw/jc/card/test_run_card.py", [
    ("patch", OLD_PY, NEW_PY),
])
with open("hw/jc/card/test_run_card.py", "a") as f:
    f.write('''

# ---- plan 2026-11-23-b-lanes-nwide Task 1: the successor levers patch -------------------
def test_levers_patch_turns_every_lever_off_on_head(tmp_path):
    """hw/jc/card/levers_off.patch applies to HEAD's four files and leaves FAST_POP,
    SWEEP_PIPE, SCORE_EARLY and B_NWIDE false, PIPE/WIDE/MAXOUT 8 untouched, and the
    gdn_state_store instance reading B_NWIDE (so the default is what a card binds)."""
    files = ["hw/fk33/gen_fk33_engine.py", "hw/fk33/rtl/fk33_engine.vhd",
             "rtl/fk33_llama_top.vhd", "rtl/llama_top.vhd"]
    for f in files:
        (tmp_path / os.path.dirname(f)).mkdir(parents=True, exist_ok=True)
        with open(os.path.join(REPO, f)) as src:
            (tmp_path / f).write_text(src.read())
    r = subprocess.run(["git", "apply", PATCH], cwd=str(tmp_path), capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    eng = (tmp_path / "hw/fk33/rtl/fk33_engine.vhd").read_text()
    assert re.search(r"^\\s*FAST_POP : boolean := false\\s*$", eng, re.M)
    assert "FAST_POP_DEFAULT = False" in (tmp_path / "hw/fk33/gen_fk33_engine.py").read_text()
    for top in ("rtl/fk33_llama_top.vhd", "rtl/llama_top.vhd"):
        t = (tmp_path / top).read_text()
        assert re.search(r"^\\s*B_NWIDE\\s*:\\s*boolean\\s*:=\\s*false;", t, re.M), top
        assert "SWEEP_PIPE => false, SCORE_EARLY => false)" in t, top
        assert t.count("NWIDE        => B_NWIDE,") == 1, top
        for keep in ("MAXOUT       => 8,", "PIPE         => true,", "WIDE         => true)"):
            assert keep in t, (top, keep)
''')
print("EDIT_T1B OK")
```

```bash
python3 $BL/edit_t1b.py
grep -c 'levers_off.patch' hw/jc/card/run_card.sh hw/jc/card/run_ooc27.sh hw/jc/card/build_card.tcl
python3 -m pytest -q -p no:asyncio hw/jc/card/test_run_card.py hw/jc/card/test_ooc27.py hw/jc/card/test_exactly_once.py | tail -1
```
Expected: `EDIT_T1B OK`; non-zero counts in all three; `123 passed` (MEASURED, plan scratch; HEAD has one test fewer). The new test `test_levers_patch_turns_every_lever_off_on_head` applies the patch to a `git archive` of HEAD and reads every lever back off: break the patch (delete its last hunk in a copy, point the test at it) once by hand and see it fail, then restore.

- [ ] **Step 7: Commit**

```bash
git add hw/jc/card/levers_off.patch hw/jc/card/run_card.sh hw/jc/card/run_ooc27.sh hw/jc/card/build_card.tcl \
        hw/jc/card/test_run_card.py hw/jc/card/test_ooc27.py hw/jc/card/test_exactly_once.py
git commit -m "jc card: hw/jc/card/levers_off.patch (build 20's four levers off, NWIDE as B_NWIDE's default) replaces build 20's patch, which no longer applies"
```

---

### Task 2: The block value oracle at 16 lanes (DIM 128 gate rows)

**Files:**
- Modify: `sim/tb_gdn_block_vec.vhd` (a `BPHASE_BLOCK` report per token), `sim/regress.sh`
- Create: `sim/tb_gdn_block_vec_d128.vhd`, `sim/tb_gdn_block_vec_l16.vhd`, `ref/gdn_block_vec_d128.c`

**Interfaces:**
- Consumes: `ref/gdn_block_vec.c` (unchanged), `sim/tb_gdn_block_vec.vhd`'s generics `KEY_HEADS, VAL_HEADS, DIM, LAYERS, TOKENS, RECUR_LANES, VECFILE`.
- Produces: gate rows `sim:tb_gdn_block_vec_d128`, `sim:tb_gdn_block_vec_l16`; the line `BPHASE_BLOCK lanes=<n> token=<t> cycles=<c>` (Task 3 reads token 1).

- [ ] **Step 1: Line 2.** `sed -n 2p sim/tb_gdn_block_vec.vhd` prints `--` (hand-written bench).

- [ ] **Step 2: The rows.** Save as `$BL/edit_t2.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 2: subsystem B's block-level value oracle at 16
recurrence lanes.  Two new gate rows run sim/tb_gdn_block_vec.vhd against ONE vector file
from ref/gdn_block_vec.c at DIM 128 (the card's head dim), 2 key / 4 value heads: at 4 lanes
(tb_gdn_block_vec_d128) and at 16 (tb_gdn_block_vec_l16).  The bench gains a BPHASE_BLOCK
line per token (the block's own run, in cycles).  Run from the repo root."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


open("ref/gdn_block_vec_d128.c", "w").write("""\
/* ref/gdn_block_vec_d128.c -- ref/gdn_block_vec.c under the name sim/regress.sh's vector
 * machinery looks up for gdn_block_vec_d128.txt (stem -> ref/<stem>.c).  The same program,
 * the same argv; the shape is pinned by that file's tb_vector_args row (2 4 128 2 2 mod:
 * DIM 128, the card's head dim, so 16 recurrence lanes give the card's NB = 8).  Plan
 * docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 2. */
#include "gdn_block_vec.c"
""")

WRAP = """\
-- sim/{ent}.vhd -- subsystem B's block-level VALUE ORACLE at {lanes} recurrence lanes
-- (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 2, spec 3.2).
-- sim/tb_gdn_block_vec.vhd at DIM 128 (the card's head dim: at 16 lanes NB = DIM/LANES = 8,
-- the card's reduction-tree depth and slot rule), 2 key and 4 value heads (VAL = 2*KEY, so
-- the key-head mapping is asked), 2 tokens, against ref/gdn_block_vec.c's vectors for that
-- shape (gdn_block_vec_d128.txt, generated by sim/regress.sh from ref/gdn_block_vec_d128.c).
-- The 4-lane row (tb_gdn_block_vec_d128) and the 16-lane row (tb_gdn_block_vec_l16) read the
-- SAME vector file, so both being bit-exact against it is the statement that 16 lanes give
-- the y, final state and state exponents of 4.  This file pins generics and nothing else.
library ieee;
use ieee.std_logic_1164.all;

entity {ent} is
end entity;

architecture sim of {ent} is
begin
  u : entity work.tb_gdn_block_vec
    generic map(KEY_HEADS => 2, VAL_HEADS => 4, DIM => 128, LAYERS => 2, TOKENS => 2,
                RECUR_LANES => {lanes}, VECFILE => "gdn_block_vec_d128.txt");
end architecture;
"""
open("sim/tb_gdn_block_vec_d128.vhd", "w").write(WRAP.format(ent="tb_gdn_block_vec_d128", lanes=4))
open("sim/tb_gdn_block_vec_l16.vhd", "w").write(WRAP.format(ent="tb_gdn_block_vec_l16", lanes=16))

edit("sim/tb_gdn_block_vec.vhd", [
    ("var", """    end procedure;
  begin
    wait until loaded;
    rst <= '1';
""", """    end procedure;
    variable t_go : time := 0 ns;
  begin
    wait until loaded;
    rst <= '1';
"""),
    ("bphase", """      blk_start <= '1';
      wait until rising_edge(clk);
      blk_start <= '0';
      wait until rising_edge(clk);
      loop
        wait until rising_edge(clk);
        exit when busy = '0';
      end loop;
    end loop;
""", """      blk_start <= '1';
      wait until rising_edge(clk);
      t_go := now;
      blk_start <= '0';
      wait until rising_edge(clk);
      loop
        wait until rising_edge(clk);
        exit when busy = '0';
      end loop;
      -- plan 2026-11-23-b-lanes-nwide: the block's own run, from the edge that samples
      -- start to the first edge with busy low, in clock periods (1 ns).  A measurement for
      -- sim/bphase27.sh, not a check.
      report "BPHASE_BLOCK lanes=" & integer'image(RECUR_LANES) & " token="
           & integer'image(t) & " cycles=" & integer'image((now - t_go) / 1 ns);
    end loop;
"""),
])

edit("sim/regress.sh", [
    ("vecargs", '    gdn_block_vec.txt)      echo "2 4 32 2 2 mod" ;;\n',
     '    gdn_block_vec.txt)      echo "2 4 32 2 2 mod" ;;\n'
     '    # plan 2026-11-23-b-lanes-nwide Task 2: the same oracle at DIM 128, read by\n'
     '    # sim:tb_gdn_block_vec_d128 (4 lanes) and sim:tb_gdn_block_vec_l16 (16 lanes).\n'
     '    gdn_block_vec_d128.txt) echo "2 4 128 2 2 mod" ;;\n'),
    ("tbargs", '    sim:tb_gdn_block_vec)    echo "--stop-time=200ms" ;;\n',
     '    sim:tb_gdn_block_vec)    echo "--stop-time=200ms" ;;\n'
     '    # plan 2026-11-23-b-lanes-nwide Task 2 (MEASURED in planning: about 2 min each, 39 us\n'
     '    # and 14 us of simulated time); the backstop is the parent row\'s\n'
     '    sim:tb_gdn_block_vec_d128|sim:tb_gdn_block_vec_l16) echo "--stop-time=200ms" ;;\n'),
    ("slow", '          sim:tb_mv4i_tiled_hbmrst sim:tb_matvec_fk33_desc_tiled_xg"\n',
     '          sim:tb_mv4i_tiled_hbmrst sim:tb_matvec_fk33_desc_tiled_xg\n'
     '          sim:tb_gdn_block_vec_d128 sim:tb_gdn_block_vec_l16"\n'),
])
print("EDIT_T2 OK")
```

- [ ] **Step 3: Run them through the gate harness**

```bash
python3 $BL/edit_t2.py
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t2 bash sim/regress.sh --only tb_gdn_block_vec_ --keep --jobs 1 \
  > $BL/rg_t2.out 2>&1
grep -E '^(PASS|FAIL|TIMEOUT|ERROR) +sim:tb_gdn_block_vec_|^ OVERALL' $BL/rg_t2.out
grep -hoE 'BPHASE_BLOCK lanes=[0-9]+ token=[0-9]+ cycles=[0-9]+' /mnt/storage/fk33_builds/scratch/blanes/rg_t2/sim_tb_gdn_block_vec_*/log | sort -u
```
Expected (MEASURED, plan scratch): `EDIT_T2 OK`; `PASS sim:tb_gdn_block_vec_d128 127s ... tb_gdn_block_vec: PASS, 1024 y elements` (simulated end 39,016.5 ns), `PASS sim:tb_gdn_block_vec_l16 108s ... PASS, 1024 y elements` (14,204.5 ns); `OVERALL PASS 2 FAIL 0`. `--only tb_gdn_block_vec_` (trailing underscore) is a substring that matches the two new rows and not the parent; `PASS 0` would mean it matched nothing. Then four lines (MEASURED, plan scratch): `BPHASE_BLOCK lanes=16 token=0 cycles=7058`, `lanes=16 token=1 cycles=7058`, `lanes=4 token=0 cycles=19464`, `lanes=4 token=1 cycles=19464`. The sweep at this shape is 4 x 128 x 128 / lanes = 16,384 and 4,096 cycles (DERIVED), so the measured saving (12,406) is the sweep's (12,288) plus 118: the levers move nothing else in the block. The value teeth of these rows are Task 4's R1 and R2 (killed by this oracle at 16 lanes, passing at 4).

- [ ] **Step 4: Commit**

```bash
git add sim/tb_gdn_block_vec.vhd sim/tb_gdn_block_vec_d128.vhd sim/tb_gdn_block_vec_l16.vhd ref/gdn_block_vec_d128.c sim/regress.sh
git commit -m "B values: the block oracle at DIM 128 at 4 and 16 lanes (one vector file), BPHASE_BLOCK per token"
```

---

### Task 3: The 27B mover rows, the big-stack knob, and the 27B phase profile (`sim/bphase27.sh`)

**Files:**
- Create: `sim/tb_bmover_phases_27b.vhd`, `sim/tb_bmover_phases_27b_ctl.vhd`, `sim/bphase27.sh`
- Modify: `sim/regress.sh` (`tb_big_stack`)

**Interfaces:**
- Consumes: `sim/tb_bmover_phases.vhd` generics `VAL_HEADS, KEY_HEADS, DIM, LAYERS, LAYER, RECUR_LANES, NWIDE, MAXOUT, RD_LAT, B_RUN`; its lines `BMOVER_PHASE <phase> <cycles>`, `BMOVER_TOTAL <cycles>`, `tb_bmover_phases: PASS, checks=`; Task 2's `BPHASE_BLOCK`.
- Produces: gate rows `sim:tb_bmover_phases_27b` (16 lanes, NWIDE, RD_LAT 80) and `sim:tb_bmover_phases_27b_ctl` (today's mover); `<outdir>/bphase.txt` with `BPHASE_BLOCK_VALUES`, `BPHASE`, `BPHASE_TOTAL` lines (Task 22 reads `BPHASE_TOTAL`); THE `BPHASE_BLOCK` format, defined here once (P3): `BPHASE_BLOCK lanes=<n> [engines=<e> ]token=<t> cycles=<c>`, read by the regex `BPHASE_BLOCK lanes=[0-9]+( engines=[0-9]+)? token=1 cycles=[0-9]+`, which Tasks 9 and 22 use verbatim.

- [ ] **Step 1: The script.** Save as `sim/bphase27.sh` (in the repo; it is committed):

```bash
#!/usr/bin/env bash
# sim/bphase27.sh -- one B job at the 27B shape, phase by phase (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 3, spec 3.1).  GHDL and cc only:
# no Vivado, no hardware.  Not a gate row (it is not sim/tb_*.vhd); it is the measurement
# the cycle prediction (hw/jc/host/jc_blanes_predict.py) reads.
#
#   bash sim/bphase27.sh <outdir>      <outdir> must not exist and must not be under /tmp
#
# 1. The block oracle at the 27B GDN shape: ref/gdn_block_vec.c at KEY_HEADS 16, VAL_HEADS
#    48, DIM 128 (model_cfg_pkg QWEN38_27B's lin_key_heads, lin_val_heads, lin_head_dim),
#    2 tokens, 2 layers, kmap mod -> <outdir>/run/gdn_block_vec_27b.txt.
# 2. sim/tb_gdn_block_vec.vhd at that shape, RECUR_LANES 4 and 16.  Both must be bit-exact
#    against step 1 (y, final state, state exponents, the four flags), else BPHASE_FAIL: one
#    oracle, so the two lane counts agree with each other too.  Each prints its block run
#    per token (BPHASE_BLOCK, token 1 is used: token 0 runs with tk0).
#    THE ONE BPHASE_BLOCK FORMAT (pre-flight ruling P3; Tasks 9 and 22 use it verbatim):
#      BPHASE_BLOCK lanes=<n> [engines=<e> ]token=<t> cycles=<c>
#    sim/tb_gdn_block_vec.vhd prints `engines=` from Task 9 on; the regex below accepts the
#    line with or without it, so this script reads the bench before and after Task 9.
# 3. sim/tb_bmover_phases.vhd at the 27B shape with the card's mover (MAXOUT 8, PIPE, WIDE;
#    rtl/fk33_llama_top.vhd's u_state), RECUR_LANES 4/16 x NWIDE off/on, HBM read latency
#    (RD_LAT) 0/40/80 on every NWIDE row and on L4 NWIDE-off (today's card, so the
#    prediction compares like with like), 40 on L16 NWIDE-off.  B_RUN is step 2's token-1
#    block run at that lane count, so each BMOVER_TOTAL is one whole job: gdn_job_seq runs
#    load, block, tap refill and save strictly in series (rtl/gdn_job_seq.vhd).  Each row
#    must PASS its own value checks (every word loaded equals the image, every word saved
#    is reloaded and checked on the bench's second, stalling pass).
# Prints, anchored, and copies into <outdir>/bphase.txt:
#   BPHASE_BLOCK_VALUES lanes=<n> PASS cycles=<token-1 block run>
#   BPHASE <row> <phase> <cycles>      row L<lanes>_N<0|1>_lat<RD_LAT>, phase as the bench
#   BPHASE_TOTAL <row> <cycles>
#   BPHASE_DONE <outdir>/bphase.txt    or    BPHASE_FAIL <why>
# MEASURED in planning (2026-11-23, workstation): about 5 GB RSS per GHDL process, both
# benches segfault at the default 8 MB stack at this shape (hence ulimit), the mover rows
# about 30 s each.  The block runs are the long ones (see the plan's Task 3 Expected).
set -uo pipefail
OUT=${1:-}
fail() { echo "BPHASE_FAIL $*"; exit 1; }
[ -n "$OUT" ] || { echo "usage: bash sim/bphase27.sh <outdir>"; exit 2; }
case "$OUT" in /tmp/*) fail "<outdir> $OUT is under /tmp (CLAUDE.md: nothing expensive under /tmp)";; esac
[ -e "$OUT" ] && fail "$OUT exists; give a fresh directory"
REPO=$(cd "$(dirname "$0")/.." && pwd)
ulimit -s unlimited || fail "ulimit -s unlimited refused (both benches segfault at 8 MB here)"
mkdir -p "$OUT/work" "$OUT/run" || fail "mkdir $OUT"
SRCS="rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/util_pkg.vhd rtl/gdn_conv.vhd
      rtl/gdn_exp_capture.vhd rtl/gdn_head_emit.vhd rtl/gdn_recur_pipe.vhd rtl/gdn_scalar.vhd
      rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/l2norm_rs.vhd rtl/rmsnorm_bf.vhd
      rtl/gdn_emit_chain.vhd rtl/gdn_block.vhd sim/tb_gdn_block_vec.vhd
      rtl/gdn_conv_tap_mem.vhd rtl/gdn_conv_w_mem.vhd rtl/gdn_exp_mem.vhd rtl/gdn_job_seq.vhd
      rtl/gdn_state_axi.vhd rtl/gdn_state_mem.vhd rtl/gdn_state_store.vhd
      sim/tb_bmover_phases.vhd"
for f in $SRCS; do
  ghdl -a --std=08 -frelaxed --workdir="$OUT/work" "$REPO/$f" >> "$OUT/analyse.log" 2>&1 \
    || fail "analysis of $f (see $OUT/analyse.log)"
done
cc -O2 -w -I "$REPO/ref" -o "$OUT/gen_gbv" "$REPO/ref/gdn_block_vec.c" -lm \
  || fail "cc ref/gdn_block_vec.c"
( cd "$OUT/run" && "$OUT/gen_gbv" gdn_block_vec_27b.txt 16 48 128 2 2 mod ) > "$OUT/gen.log" 2>&1 \
  || fail "ref/gdn_block_vec.c at 16 48 128 (see $OUT/gen.log)"
{
  for L in 4 16; do
    ( cd "$OUT/run" && ghdl -r --std=08 -frelaxed --workdir="$OUT/work" tb_gdn_block_vec \
        -gKEY_HEADS=16 -gVAL_HEADS=48 -gDIM=128 -gLAYERS=2 -gTOKENS=2 -gRECUR_LANES=$L \
        -gVECFILE=gdn_block_vec_27b.txt --max-stack-alloc=0 --stop-time=1000ms ) \
        > "$OUT/block_L$L.log" 2>&1
    rc=$?
    { [ $rc = 0 ] && grep -qE '\(report note\): tb_gdn_block_vec: PASS, ' "$OUT/block_L$L.log"; } \
      || fail "the 27B block oracle at RECUR_LANES $L (rc=$rc, see $OUT/block_L$L.log)"
    c=$(grep -oE 'BPHASE_BLOCK lanes=[0-9]+( engines=[0-9]+)? token=1 cycles=[0-9]+' "$OUT/block_L$L.log" | grep -oE '[0-9]+$')
    [ -n "$c" ] || fail "no BPHASE_BLOCK token=1 line in $OUT/block_L$L.log"
    printf -v "BLK_$L" '%s' "$c"
    echo "BPHASE_BLOCK_VALUES lanes=$L PASS cycles=$c"
  done
  for row in "4 0 0" "4 0 40" "4 0 80" "16 0 40" "4 1 0" "4 1 40" "4 1 80" "16 1 0" "16 1 40" "16 1 80"; do
    set -- $row
    L=$1; N=$2; LAT=$3; nb=false; [ "$N" = 1 ] && nb=true
    brun=BLK_$L
    name=L${L}_N${N}_lat${LAT}
    ( cd "$OUT/run" && ghdl -r --std=08 -frelaxed --workdir="$OUT/work" tb_bmover_phases \
        -gVAL_HEADS=48 -gKEY_HEADS=16 -gDIM=128 -gLAYERS=48 -gRECUR_LANES=$L -gNWIDE=$nb \
        -gMAXOUT=8 -gRD_LAT=$LAT -gB_RUN=${!brun} --max-stack-alloc=0 --stop-time=10sec ) \
        > "$OUT/mover_$name.log" 2>&1
    rc=$?
    { [ $rc = 0 ] && grep -qE '\(report note\): tb_bmover_phases: PASS, checks=' "$OUT/mover_$name.log"; } \
      || fail "mover row $name (rc=$rc, see $OUT/mover_$name.log)"
    grep -oE 'BMOVER_PHASE [a-z_]+ [0-9]+' "$OUT/mover_$name.log" | while read -r _ ph c; do
      echo "BPHASE $name $ph $c"
    done
    t=$(grep -oE 'BMOVER_TOTAL [0-9]+' "$OUT/mover_$name.log" | head -1 | grep -oE '[0-9]+$')
    [ -n "$t" ] || fail "no BMOVER_TOTAL in $OUT/mover_$name.log"
    echo "BPHASE_TOTAL $name $t"
  done
} | tee "$OUT/bphase.txt"
[ "${PIPESTATUS[0]}" = 0 ] || exit 1
grep -qE '^BPHASE_TOTAL L16_N1_lat80 ' "$OUT/bphase.txt" || fail "incomplete: no L16_N1_lat80 row"
echo "BPHASE_DONE $OUT/bphase.txt"
```

- [ ] **Step 2: The rows and the knob.** Save as `$BL/edit_t3.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 3: the 27B mover gate rows (the new card's mover and
today's, as two pinned-generic wrappers of sim/tb_bmover_phases.vhd), the regress knob that
gives them an unlimited stack, and sim/bphase27.sh (copied in by Step 1).  Run from the repo
root after Task 2."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


WRAP = """\
-- sim/{ent}.vhd -- subsystem B's state mover for ONE job at the 27B shape: {what}
-- (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 3, spec 3.1 and 3.2).
-- sim/tb_bmover_phases.vhd with VAL_HEADS 48, KEY_HEADS 16, DIM 128 (model_cfg_pkg
-- QWEN38_27B), 48 GDN layers, layer {layer} (its arena near the top of the bench's state
-- window, so the layer-stride arithmetic is exercised), and the card's mover (MAXOUT 8; PIPE
-- and WIDE at the bench's true defaults, as rtl/fk33_llama_top.vhd's u_state).  B_RUN is a
-- stand-in length here, not the block's run: it must exceed the stand-in's check walk
-- (VAL_HEADS*DIM*DIM/RECUR_LANES + 3 cycles).  The phase profile with the measured block
-- run is sim/bphase27.sh.  NEEDS AN UNLIMITED STACK (MEASURED in planning: a segfault at
-- the default 8 MB), which sim/regress.sh's tb_big_stack gives this row.
library ieee;
use ieee.std_logic_1164.all;

entity {ent} is
end entity;

architecture sim of {ent} is
begin
  u : entity work.tb_bmover_phases
    generic map(VAL_HEADS => 48, KEY_HEADS => 16, DIM => 128, LAYERS => 48, LAYER => {layer},
                RECUR_LANES => {lanes}, NWIDE => {nwide}, MAXOUT => 8, RD_LAT => {lat},
                B_RUN => {brun});
end architecture;
"""
open("sim/tb_bmover_phases_27b.vhd", "w").write(WRAP.format(
    ent="tb_bmover_phases_27b", layer=39, lanes=16, nwide="true", lat=80, brun=60000,
    what="the JC_B_LEVERS card (16 lanes, NWIDE), at the slowest HBM read latency swept"))
open("sim/tb_bmover_phases_27b_ctl.vhd", "w").write(WRAP.format(
    ent="tb_bmover_phases_27b_ctl", layer=39, lanes=4, nwide="false", lat=40, brun=200000,
    what="today's card (4 lanes, NWIDE off), the control"))

edit("sim/regress.sh", [
    ("bigstack fn", 'tb_args() {   # extra `ghdl -r` arguments for $1\n',
     '# Rows whose `ghdl -r` needs an unlimited stack (plan 2026-11-23-b-lanes-nwide Task 3).\n'
     '# MEASURED 2026-11-23: tb_bmover_phases at the 27B shape (VAL_HEADS 48) segfaults at the\n'
     '# default 8 MB stack and passes with `ulimit -s unlimited`.  Only these rows get it.\n'
     'tb_big_stack() {\n'
     '  case "$1" in\n'
     '    sim:tb_bmover_phases_27b|sim:tb_bmover_phases_27b_ctl) echo 1 ;;\n'
     '  esac\n'
     '}\n'
     '\n'
     'tb_args() {   # extra `ghdl -r` arguments for $1\n'),
    ("run", '    ( cd "$run" && timeout -k 5 "$(tb_timeout "$key")" \\\n',
     '    ( cd "$run" && if [ -n "$(tb_big_stack "$key")" ]; then ulimit -s unlimited \\\n'
     '        || echo "STACK_ULIMIT_REFUSED"; fi && timeout -k 5 "$(tb_timeout "$key")" \\\n'),
])
print("EDIT_T3 OK")
```

```bash
python3 $BL/edit_t3.py
bash -n sim/regress.sh && echo REGRESS_SYNTAX_OK
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t3 bash sim/regress.sh --only tb_bmover_phases_27b --keep --jobs 1 \
  > $BL/rg_t3.out 2>&1
grep -E '^(PASS|FAIL|TIMEOUT|ERROR) +sim:tb_bmover_phases_27b|^ OVERALL|STACK_ULIMIT_REFUSED' $BL/rg_t3.out
```
Expected (MEASURED, plan scratch): `EDIT_T3 OK`, `REGRESS_SYNTAX_OK`; both rows `PASS` in about 26 s; `OVERALL PASS 2 FAIL 0`; no `STACK_ULIMIT_REFUSED`. Without the knob both rows end rc 139 (segfault): check this once by running one row's `ghdl -r` by hand from its kept run directory without `ulimit -s unlimited`.

- [ ] **Step 3: Commit**

```bash
git add sim/bphase27.sh sim/tb_bmover_phases_27b.vhd sim/tb_bmover_phases_27b_ctl.vhd sim/regress.sh
git commit -m "B 27B: mover gate rows (16 lanes NWIDE at RD_LAT 80, and today's), tb_big_stack, sim/bphase27.sh"
```

- [ ] **Step 4: The 27B profile and the 27B values (long; one GHDL at a time; workstation)**

Budget first: `free -g` (swap in use stated), about 5 GB per process, one at a time.
```bash
bash sim/bphase27.sh /mnt/storage/fk33_builds/scratch/blanes/bphase27 > $BL/bphase27.out 2>&1
grep -E '^(BPHASE_BLOCK_VALUES|BPHASE_TOTAL|BPHASE_DONE|BPHASE_FAIL)' $BL/bphase27.out
```
Expected: two `BPHASE_BLOCK_VALUES lanes=4|16 PASS cycles=<c>` (the 27B block bit-exact against `ref/gdn_block_vec.c` at both lane counts; this is spec 3.2 at the 27B shape, ruling R6), ten `BPHASE_TOTAL` rows, `BPHASE_DONE <outdir>/bphase.txt`. MEASURED in planning (the same two runs, bench without the `BPHASE_BLOCK` line): both lane counts `PASS, 12288 y elements, 786432 state mantissas and 6144 state exponents bit-exact`, simulated end 441,552.5 ns (4 lanes) and 146,404.5 ns (16 lanes), so the token-1 runs should read about 220.8k and 73.2k. MEASURED in planning for the mover alone (stand-in `B_RUN` 250,000 at L4 and 100,000 at L16): `L4_N0_lat40` 466,061 (mover 216,061), `L4_N1_lat40` 357,914 (mover 107,914), `L16_N1_lat80` 208,074 (mover 108,074); the mover phases did not change with the lane count. Each 27B block run took about 3 hours of wall time in planning (3:07:49 and 3:03:58, 4.98 GB): this step is about 6.5 hours. A `BPHASE_FAIL` on a block run is a value failure at the 27B shape and stops the plan; record the log.

Copy the profile into the repo for the record and Task 22:
```bash
mkdir -p hw/jc/card/results/blanes_bench_$(date +%F)
cp /mnt/storage/fk33_builds/scratch/blanes/bphase27/bphase.txt hw/jc/card/results/blanes_bench_$(date +%F)/
git add hw/jc/card/results/blanes_bench_$(date +%F)/bphase.txt
git commit -m "B 27B phase profile (sim/bphase27.sh): block runs at 4 and 16 lanes bit-exact, mover phases at lat 0/40/80"
```

---

### Task 4: Teeth: mutants with attribution controls

**Files:**
- Modify: `sim/mutate_rows.py` (`pass_re`, `vectorgen`)
- Create: `sim/mutants/b_lanes16.json`, `sim/mutants/b_lanes16_attr.json`, `sim/mutants/b_nwide27.json`, `sim/mutants/b_nwide27_attr.json`

**Interfaces:**
- Consumes: the benches of Tasks 2 and 3; `sim/mutate_rows.py`'s table format (`tb`, `deps`, `generics`, `rows` with `old`, `new`, `file`, `expect`, `kill_re`).
- Produces: `MUTROW` verdicts and `MUTANTS_OK n`.

Spec 3.3 asks for a lane skew in `gdn_recur_pipe`, a word misalignment in the NWIDE exponent mover and a word-order fault in the NWIDE tap mover. Every mutation below is an identity with its lever off (R1/R2 permute lanes 4..15, which do not exist at 4 lanes; E1, E2, T1, T2 sit on the NWIDE beat paths), so the attribution control is the same table with the lever's generic off, every row expected `PASS`: a kill with the lever on is then the lever's path, not the harness.

- [ ] **Step 1: Save as `$BL/edit_t4.py`:**

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 4: sim/mutate_rows.py gains two optional table keys
(`pass_re`, the bench's own success line; `vectorgen`, reference vectors generated once per
run from a ref/*.c), and four mutant tables: the 16-lane recurrence (R1, R2) and the NWIDE
exponent and tap movers (E1, E2, T1, T2), each with its attribution control (the same rows
with the lever off, every row expected PASS).  Run from the repo root."""
import json
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("sim/mutate_rows.py", [
    ("doc", "Scratch: a new directory per run under /mnt/storage/fk33_builds/scratch; nothing is deleted.\n",
     "Scratch: a new directory per run under /mnt/storage/fk33_builds/scratch; nothing is deleted.\n"
     "\n"
     "Two optional keys (plan 2026-11-23-b-lanes-nwide Task 4): `pass_re`, a regex for a bench\n"
     "whose success line is not `PASS: <tb> checks=` (searched in the run's output, exit 0 still\n"
     "required); and `vectorgen`, a list of {\"c\": \"ref/<x>.c\", \"out\": <file>, \"args\": [..]}:\n"
     "each C reference is compiled once per run (cc -O2 -w -I ref, -lm), run in the run's root\n"
     "as `<gen> <out> <args>`, and its output linked into every row's run directory.\n"),
    ("vectors", '    for v in cfg.get("vectors", []):\n        os.symlink(os.path.join(REPO, v), os.path.join(run, os.path.basename(v)))\n',
     '    for v in cfg.get("vectors", []):\n        os.symlink(os.path.join(REPO, v), os.path.join(run, os.path.basename(v)))\n'
     '    for g in cfg.get("vectorgen", []):\n        os.symlink(os.path.join(base, g["out"]), os.path.join(run, g["out"]))\n'),
    ("pass", '    ok = rc == 0 and re.search(r"\\(report note\\): PASS: %s checks=" % re.escape(cfg["tb"]), out)\n',
     '    pat = cfg.get("pass_re") or (r"\\(report note\\): PASS: %s checks=" % re.escape(cfg["tb"]))\n'
     '    ok = rc == 0 and re.search(pat, out)\n'),
    ("gen", '    os.makedirs(base)\n    print("MUTATE_ROOT %s" % base)\n',
     '    os.makedirs(base)\n    print("MUTATE_ROOT %s" % base)\n'
     '    for i, g in enumerate(cfg.get("vectorgen", [])):\n'
     '        exe = os.path.join(base, "vecgen%d" % i)\n'
     '        r = subprocess.run(["cc", "-O2", "-w", "-I", os.path.join(REPO, "ref"), "-o", exe,\n'
     '                            os.path.join(REPO, g["c"]), "-lm"])\n'
     '        r2 = r.returncode == 0 and subprocess.run([exe, g["out"]] + list(g.get("args", [])), cwd=base,\n'
     '                                                  stdout=subprocess.DEVNULL).returncode == 0\n'
     '        if not r2 or not os.path.isfile(os.path.join(base, g["out"])):\n'
     '            print("MUTATE_VECTORGEN_FAIL %s -> %s" % (g["c"], g["out"]))\n'
     '            return 1\n'
     '        print("MUTATE_VECTORGEN %s -> %s %s" % (g["c"], g["out"], " ".join(g.get("args", []))))\n'),
])

GBV_DEPS = ["rtl/fixed_luts_pkg.vhd", "rtl/fixed_pkg.vhd", "rtl/util_pkg.vhd", "rtl/gdn_conv.vhd",
            "rtl/gdn_exp_capture.vhd", "rtl/gdn_head_emit.vhd", "rtl/gdn_recur_pipe.vhd",
            "rtl/gdn_scalar.vhd", "rtl/gdn_silu.vhd", "rtl/gdn_y_emit.vhd", "rtl/l2norm_rs.vhd",
            "rtl/rmsnorm_bf.vhd", "rtl/gdn_emit_chain.vhd", "rtl/gdn_block.vhd",
            "sim/tb_gdn_block_vec.vhd"]
BMV_DEPS = ["rtl/util_pkg.vhd", "rtl/gdn_conv_tap_mem.vhd", "rtl/gdn_conv_w_mem.vhd",
            "rtl/gdn_exp_mem.vhd", "rtl/gdn_job_seq.vhd", "rtl/gdn_state_axi.vhd",
            "rtl/gdn_state_mem.vhd", "rtl/gdn_state_store.vhd", "sim/tb_bmover_phases.vhd"]
# lanes 4..15 read (R1) or drive (R2) the lane four on: identity at 4 lanes, a permutation at 16
SKEW = "(k + 4*boolean'pos(k >= 4)) mod LANES"
LANE_ROWS = [
    {"tag": "R1", "file": "rtl/gdn_recur_pipe.vhd",
     "why": "lanes 4..15 read the state element four lanes on (16-lane state read skew)",
     "old": "              a_sf(k) <= signed(s_data((k+1)*16-1 downto k*16));",
     "new": "              a_sf(k) <= signed(s_data((%s + 1)*16-1 downto (%s)*16));" % (SKEW, SKEW)},
    {"tag": "R2", "file": "rtl/gdn_recur_pipe.vhd",
     "why": "lanes 4..15 drive the updated state element four lanes on (16-lane write-out skew)",
     "old": "            o_data((k+1)*16-1 downto k*16) <= std_logic_vector(sat16(c_us(k)));",
     "new": "            o_data((k+1)*16-1 downto k*16) <= std_logic_vector(sat16(c_us(%s)));" % SKEW},
]
NWIDE_ROWS = [
    {"tag": "E1", "file": "rtl/gdn_exp_mem.vhd",
     "why": "NWIDE exponent LOAD: byte k of a beat lands one word on (word misalignment)",
     "old": "      wd <= signed(ww_data((k+1)*8-1 downto k*8)) when ww_en = '1'",
     "new": "      wd <= signed(ww_data(((k+1) mod WPB + 1)*8-1 downto ((k+1) mod WPB)*8)) when ww_en = '1'"},
    {"tag": "E2", "file": "rtl/gdn_exp_mem.vhd",
     "why": "NWIDE exponent SAVE: byte k of a beat taken from bank k+1 (word misalignment)",
     "old": "      wr_data((k+1)*8-1 downto k*8) <= std_logic_vector(rq(k));",
     "new": "      wr_data((k+1)*8-1 downto k*8) <= std_logic_vector(rq((k+1) mod WPB));"},
    {"tag": "T1", "file": "rtl/gdn_conv_tap_mem.vhd",
     "why": "NWIDE tap LOAD: a beat's word order transposed (lane and sub-group swapped)",
     "old": "      constant BQ   : natural := JS*CONV_LANES + LANE;",
     "new": "      constant BQ   : natural := LANE*GS + JS;"},
    {"tag": "T2", "file": "rtl/gdn_conv_tap_mem.vhd",
     "why": "NWIDE tap SAVE: a beat's word order transposed (lane and sub-group swapped)",
     "old": "          <= rqw((sq_q*CONV_LANES + (q mod CONV_LANES))*GS + q/CONV_LANES);",
     "new": "          <= rqw((sq_q*CONV_LANES + (q / GS) mod CONV_LANES)*GS + q mod GS);"},
]
GBV = {"tb": "tb_gdn_block_vec", "deps": GBV_DEPS, "stop_time": "200ms", "timeout_s": 1800,
       "pass_re": r"\(report note\): tb_gdn_block_vec: PASS, ",
       "vectorgen": [{"c": "ref/gdn_block_vec.c", "out": "gdn_block_vec_d128.txt",
                      "args": ["2", "4", "128", "2", "2", "mod"]}]}
GBV_GEN = ["-gKEY_HEADS=2", "-gVAL_HEADS=4", "-gDIM=128", "-gLAYERS=2", "-gTOKENS=2",
           "-gVECFILE=gdn_block_vec_d128.txt"]
LANE_KILL = (r"tb_gdn_block_vec: (FIRST y MISMATCH|token \d+ y_exp|\d+ of \d+ "
             r"(y mantissas|final state))")
BMV = {"tb": "tb_bmover_phases", "deps": BMV_DEPS, "stop_time": "10sec", "timeout_s": 1800,
       "pass_re": r"\(report note\): tb_bmover_phases: PASS, checks="}
BMV_GEN = ["-gVAL_HEADS=48", "-gKEY_HEADS=16", "-gDIM=128", "-gLAYERS=48", "-gRECUR_LANES=16",
           "-gMAXOUT=8", "-gRD_LAT=40", "-gB_RUN=60000"]
NWIDE_KILL = r"tb_bmover_phases: MISMATCH"


def table(base, gen, rows, expect, kill):
    t = dict(base)
    t["generics"] = gen
    t["rows"] = [{"tag": "Z0", "expect": "PASS"}]
    for r in rows:
        r = dict(r, expect=expect)
        if expect == "KILLED":
            r["kill_re"] = kill
        t["rows"].append(r)
    return t


for name, t in [
        ("b_lanes16", table(GBV, GBV_GEN + ["-gRECUR_LANES=16"], LANE_ROWS, "KILLED", LANE_KILL)),
        ("b_lanes16_attr", table(GBV, GBV_GEN + ["-gRECUR_LANES=4"], LANE_ROWS, "PASS", None)),
        ("b_nwide27", table(BMV, BMV_GEN + ["-gNWIDE=true"], NWIDE_ROWS, "KILLED", NWIDE_KILL)),
        ("b_nwide27_attr", table(BMV, BMV_GEN + ["-gNWIDE=false"], NWIDE_ROWS, "PASS", None))]:
    with open("sim/mutants/%s.json" % name, "w") as f:
        json.dump(t, f, indent=1)
        f.write("\n")
print("EDIT_T4 OK")
```

- [ ] **Step 2: Run the four tables (serial; the NWIDE tables need the big stack)**

```bash
python3 $BL/edit_t4.py
( ulimit -s unlimited
  for t in b_lanes16 b_lanes16_attr b_nwide27 b_nwide27_attr; do
    MUTATE_ROOT=/mnt/storage/fk33_builds/scratch/blanes/mut python3 sim/mutate_rows.py sim/mutants/$t.json > $BL/mut_$t.log 2>&1
    echo "TABLE $t rc=$?"
  done )
grep -hE '^(MUTROW|MUTANTS_OK|MUTANTS_FAIL|MUTATE_VECTORGEN)' $BL/mut_b_*.log
```
Expected (MEASURED, plan scratch), in this order:
```
MUTATE_VECTORGEN ref/gdn_block_vec.c -> gdn_block_vec_d128.txt 2 4 128 2 2 mod
MUTROW Z0 PASS PASS control
MUTROW R1 KILLED KILLED lanes 4..15 read the state element four lanes on (16-lane state read skew)
MUTROW R2 KILLED KILLED lanes 4..15 drive the updated state element four lanes on (16-lane write-out skew)
MUTANTS_OK 3
MUTATE_VECTORGEN ref/gdn_block_vec.c -> gdn_block_vec_d128.txt 2 4 128 2 2 mod
MUTROW Z0 PASS PASS control
MUTROW R1 PASS PASS lanes 4..15 read the state element four lanes on (16-lane state read skew)
MUTROW R2 PASS PASS lanes 4..15 drive the updated state element four lanes on (16-lane write-out skew)
MUTANTS_OK 3
MUTROW Z0 PASS PASS control
MUTROW E1 KILLED KILLED NWIDE exponent LOAD: byte k of a beat lands one word on (word misalignment)
MUTROW E2 KILLED KILLED NWIDE exponent SAVE: byte k of a beat taken from bank k+1 (word misalignment)
MUTROW T1 KILLED KILLED NWIDE tap LOAD: a beat's word order transposed (lane and sub-group swapped)
MUTROW T2 KILLED KILLED NWIDE tap SAVE: a beat's word order transposed (lane and sub-group swapped)
MUTANTS_OK 5
MUTROW Z0 PASS PASS control
MUTROW E1 PASS PASS ...
MUTROW E2 PASS PASS ...
MUTROW T1 PASS PASS ...
MUTROW T2 PASS PASS ...
MUTANTS_OK 5
```
Every `KILLED` is by the named oracle (`kill_re`): a kill by anything else prints `KILLED_ELSEWHERE`, which a row expecting `KILLED` does not accept. Wall time (MEASURED): about 6 min per lanes table, about 3 min per NWIDE table. A `SURVIVED` row is reported under its own name and stops the task.

- [ ] **Step 3: Commit**

```bash
git add sim/mutate_rows.py sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json
git commit -m "B teeth: 16-lane recurrence skew (R1, R2) and NWIDE exponent/tap word faults (E1, E2, T1, T2), each with its lever-off control; mutate_rows pass_re and vectorgen"
```

---

### Task 5: The card switch `JC_B_LEVERS` (and `FK33_B_LEVERS`, refused on the plain FK33 path)

**Files:**
- Modify: `hw/fk33/gen_fk33_card.py`, `hw/fk33/gen_pcieep.py`, `hw/jc/card/gen_jc_card.py`, `hw/jc/card/run_card.sh`, `hw/jc/card/test_gen_jc_card.py`, `hw/jc/card/test_run_card.py`
- Regenerate: `hw/fk33/rtl/fk33_card.vhd` (stamp row), then `hw/jc/card/jc_card_bd.tcl`, `jc_card.xdc`, `jc_card_top.vhd` (stamp row each)

**Interfaces:**
- Consumes: Task 1's `B_NWIDE`; the review-I1 pattern for `FK33_A_LEVERS` (`gen_pcieep._refuse_card_levers_mismatch`, `JC_IMPORT_MARKER`).
- Produces: `JC_B_LEVERS=1` (needs `JC_A_TILED=1`) -> `FK33_B_LEVERS=1` in `jc_card_env()` -> the wrapper's generic list gains `B_RECUR_LANES=16 B_NWIDE=true`, stamped `FK33_B_LEVERS = 1`; `jc_card_bd.tcl` stamped `JC_B_LEVERS = 1` (Task 6's build reads it); `run_card.sh` prints `JCCARD_B_LEVERS JC_B_LEVERS=<v>` and writes `jc_b_levers=<v>` to PROVENANCE.

Note on the literal scan: `tools/genstamp_teeth` scans the generators for the literal `os.environ.get("FK33_`; the new code reads `env.get(...)` on the environment mapping it is handed, exactly as the A levers do, so the scan does not misread it.

- [ ] **Step 1: Save as `$BL/edit_t5.py`:**

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 5: the card switch.  JC_B_LEVERS=1 (needs
JC_A_TILED=1) -> FK33_B_LEVERS=1 for gen_fk33_card.py, which binds B_RECUR_LANES=16 and
B_NWIDE=true on the card top and stamps FK33_B_LEVERS.  gen_pcieep.py refuses
FK33_B_LEVERS=1 on the plain FK33 path (env or card stamp, without the JC import marker).
Run from the repo root AFTER Task 1.  Every anchor must match exactly once."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


# ---------------------------------------------------------------- the card wrapper
edit("hw/fk33/gen_fk33_card.py", [
    ("levers", "# THE STAMP.  The banner two lines into the generated file says it is",
     '''# THE B LEVERS (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md): FK33_B_LEVERS=1
# builds subsystem B at 16 recurrence lanes (B_RECUR_LANES, the ceiling WPB >= 1 in
# rtl/gdn_state_axi.vhd allows) with gdn_state_store's narrow movers a beat wide (B_NWIDE).
# Values are bit-identical (sim/tb_gdn_block_vec_27b*.vhd, sim/tb_bmover_phases_27b*.vhd);
# only the cycles move.  Unset (the default, and every FK33 card) binds neither, so the
# card keeps fk33_llama_top's B_RECUR_LANES 4 and the levers patch's B_NWIDE false.  Only
# the Jungle Cat card sets it (hw/jc/card/gen_jc_card.py JC_B_LEVERS=1); gen_pcieep.py
# refuses it on the plain FK33 path.
B_LEVERS_ENV = os.environ.get("FK33_B_LEVERS") or None
if B_LEVERS_ENV not in (None, "1"):
    sys.exit("FK33_B_LEVERS must be unset or 1, got %r" % B_LEVERS_ENV)
if B_LEVERS_ENV == "1":
    _i = ARGS.index("B_CONST_HBM=true")
    ARGS[_i + 1:_i + 1] = ["--generic", "B_RECUR_LANES=16",
                           "--generic", "B_NWIDE=true"]

# THE STAMP.  The banner two lines into the generated file says it is'''),
    ("stamp", '                + [("env", "FK33_A_LEVERS", A_LEVERS_ENV)])',
     '                + [("env", "FK33_A_LEVERS", A_LEVERS_ENV),\n'
     '                   ("env", "FK33_B_LEVERS", B_LEVERS_ENV)])'),
])

# ---------------------------------------------------------------- gen_pcieep's refusal
edit("hw/fk33/gen_pcieep.py", [
    ("refusal", '''    print("FK33_A_LEVERS %s (card stamp agrees)" % (card_levers or "(unset)"))\n''',
     '''    print("FK33_A_LEVERS %s (card stamp agrees)" % (card_levers or "(unset)"))
    # plan 2026-11-23-b-lanes-nwide: FK33_B_LEVERS (B at 16 lanes, narrow movers a beat
    # wide) is the Jungle Cat's only.  Refused on the plain FK33 path whether it arrives
    # in this environment or in the card wrapper's stamp: no FK33 card changes.
    card_b = genstamp.value(rows, "env", "FK33_B_LEVERS", default=None)
    env_b = env.get("FK33_B_LEVERS") or None
    if "1" in (card_b, env_b) and (env.get(JC_IMPORT_MARKER) or None) != "1":
        sys.exit("ABORT: FK33_B_LEVERS=1 (card stamp %s, this environment %s) outside "
                 "hw/jc/card/gen_jc_card.py's own import (%s unset).  B at 16 lanes with "
                 "wide narrow movers is built for the Jungle Cat card only (JC_B_LEVERS=1); "
                 "the plain FK33 card must never set it.  Unset it and regenerate:  "
                 "python3 hw/fk33/gen_fk33_card.py"
                 % (card_b or "(unset)", env_b or "(unset)", JC_IMPORT_MARKER))
    if (card_b == "1") != (env_b == "1"):
        sys.exit("ABORT: hw/fk33/rtl/fk33_card.vhd's GENSTAMP has FK33_B_LEVERS=%s, but "
                 "this import's environment has FK33_B_LEVERS=%s.  gen_jc_card.py sets both "
                 "from JC_B_LEVERS; regenerate the card with the same value:  "
                 "FK33_B_LEVERS=%s python3 hw/fk33/gen_fk33_card.py"
                 % (card_b or "(unset)", env_b or "(unset)", env_b or "(unset)"))
    print("FK33_B_LEVERS %s (card stamp agrees)" % (card_b or "(unset)"))
'''),
    ("selftest", "    levers_teeth()\n    i1_teeth()\n",
     "    levers_teeth()\n    i1_teeth()\n    b_levers_teeth()\n"),
    ("teeth fn", "\ndef genstamp_teeth():\n", '''
def b_levers_teeth():
    """plan 2026-11-23-b-lanes-nwide: FK33_B_LEVERS=1 is refused on the plain FK33 path
    in two cases -- in this import's environment over an unset card stamp, and with a card
    wrapper stamped 1 and the environment agreeing but no JC import marker (the refusal
    must name the missing "own import", so the mismatch check alone cannot pass it) -- and passes
    with the JC import marker set and the two agreeing (gen_jc_card.py's own import).
    The stamped wrapper is built in a throwaway copy, as i1_teeth builds its own."""
    import shutil
    import subprocess
    import tempfile
    me = os.path.abspath(__file__)
    base = {"FK33_CARD": "1", "FK33_CB_STYLE": "distributed", "FK33_ENG_CORE_MHZ": "75"}

    def _clean():
        e = {k: v for k, v in os.environ.items() if k not in STAMP_ENV_NAMES}
        for k in ("FK33_A_LEVERS", "FK33_B_LEVERS", JC_IMPORT_MARKER):
            e.pop(k, None)
        return e

    tmp = tempfile.mkdtemp(prefix="bleversteeth_")
    r = subprocess.run([sys.executable, me, "--emit-to", tmp],
                       env=dict(_clean(), FK33_B_LEVERS="1", **base),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = r.stdout.decode("utf-8", "replace")
    if r.returncode == 0 or "own import" not in out:
        sys.exit("SELFTEST FAIL: FK33_B_LEVERS=1 in a plain import's environment was not "
                 "refused (rc=%d):\\n%s" % (r.returncode, out[-800:]))
    print("BLEVERSTEETH refused FK33_B_LEVERS=1 in a plain import's environment")

    root = tempfile.mkdtemp(prefix="bleversteeth_tree_")
    for rel in ("tools", "rtl"):
        shutil.copytree(os.path.join(REPO, rel), os.path.join(root, rel))
    os.makedirs(os.path.join(root, "sim"))
    shutil.copy(os.path.join(REPO, "sim", "check_bd_ports.py"),
                os.path.join(root, "sim", "check_bd_ports.py"))
    shutil.copytree(os.path.join(REPO, "hw", "fk33"), os.path.join(root, "hw", "fk33"),
                    ignore=shutil.ignore_patterns("results", "__pycache__"))
    r = subprocess.run([sys.executable, os.path.join(root, "hw", "fk33", "gen_fk33_card.py")],
                       cwd=root, env=dict(_clean(), FK33_B_LEVERS="1"),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if r.returncode != 0:
        sys.exit("SELFTEST FAIL: b_levers_teeth's scratch gen_fk33_card.py run failed "
                 "(rc=%d):\\n%s" % (r.returncode, r.stdout.decode("utf-8", "replace")[-1200:]))
    card = os.path.join(root, "hw", "fk33", "rtl", "fk33_card.vhd")
    if genstamp.value(genstamp.read_inputs(card), "env", "FK33_B_LEVERS", default=None) != "1":
        sys.exit("SELFTEST FAIL: the scratch card's GENSTAMP does not show FK33_B_LEVERS=1")
    ctext = open(card).read()
    if not re.search(r"B_RECUR_LANES\\s+=> 16", ctext) or not re.search(r"B_NWIDE\\s+=> true", ctext):
        sys.exit("SELFTEST FAIL: the scratch card stamped FK33_B_LEVERS=1 does not bind "
                 "B_RECUR_LANES => 16 and B_NWIDE => true")
    gp = os.path.join(root, "hw", "fk33", "gen_pcieep.py")
    out_dir = os.path.join(root, "outtmp")
    os.makedirs(out_dir)
    # the review-I1 shape: stamp and environment AGREE on FK33_B_LEVERS=1, and only the
    # missing JC import marker says this is the plain FK33 path
    r = subprocess.run([sys.executable, gp, "--emit-to", out_dir], cwd=root,
                       env=dict(_clean(), FK33_B_LEVERS="1", **base),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = r.stdout.decode("utf-8", "replace")
    if r.returncode == 0 or "own import" not in out:
        sys.exit("SELFTEST FAIL: a card stamped FK33_B_LEVERS=1 with the plain import's "
                 "environment agreeing (no JC marker) was not refused (rc=%d):\\n%s"
                 % (r.returncode, out[-800:]))
    print("BLEVERSTEETH refused FK33_B_LEVERS=1 agreeing on the plain (non-JC) path")
    r = subprocess.run([sys.executable, gp, "--emit-to", out_dir], cwd=root,
                       env=dict(_clean(), FK33_B_LEVERS="1", **{JC_IMPORT_MARKER: "1"}, **base),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = r.stdout.decode("utf-8", "replace")
    if r.returncode != 0 or "FK33_B_LEVERS 1 (card stamp agrees)" not in out:
        sys.exit("SELFTEST FAIL: the JC import (marker set, stamp and environment agreeing "
                 "on FK33_B_LEVERS=1) was refused (rc=%d):\\n%s" % (r.returncode, out[-800:]))
    print("BLEVERSTEETH control: the JC import with FK33_B_LEVERS=1 agreeing passes")


def genstamp_teeth():
'''),
])

# ---------------------------------------------------------------- the JC card generator
edit("hw/jc/card/gen_jc_card.py", [
    ("card env", '''    "FK33_A_LEVERS": None,            # "1" under JC_A_LEVERS=1: see jc_card_env()\n''',
     '''    "FK33_A_LEVERS": None,            # "1" under JC_A_LEVERS=1: see jc_card_env()
    "FK33_B_LEVERS": None,            # "1" under JC_B_LEVERS=1: see jc_card_env()
'''),
    ("stamp", '''    a_levers(env)
    return [("env", A_LEVERS_ENV, env.get(A_LEVERS_ENV) or None),\n''',
     '''    a_levers(env)
    b_levers(env)
    return [("env", A_LEVERS_ENV, env.get(A_LEVERS_ENV) or None),
            ("env", B_LEVERS_ENV, env.get(B_LEVERS_ENV) or None),\n'''),
    ("jc_card_env", '''def jc_card_env(env=None):
    """gen_fk33_card.py's environment for this card: JC_CARD_ENV, with FK33_A_LEVERS=1
    when JC_A_LEVERS=1."""
    want = dict(JC_CARD_ENV)
    if a_levers(env):
        want["FK33_A_LEVERS"] = "1"
    return want
''', '''B_LEVERS_ENV = "JC_B_LEVERS"


def b_levers(env=None):
    """JC_B_LEVERS=1 (plan 2026-11-23-b-lanes-nwide): subsystem B at 16 recurrence lanes
    with gdn_state_store's narrow movers a beat wide (FK33_B_LEVERS=1 for
    gen_fk33_card.py: B_RECUR_LANES=16, B_NWIDE=true on the card top).  Needs
    JC_A_TILED=1, as JC_A_LEVERS does: it is built only on the tiled card."""
    env = os.environ if env is None else env
    lv = _flag(env, B_LEVERS_ENV)
    if lv and not a_tiled(env):
        sys.exit("ABORT: %s=1 needs %s=1: the B levers are built on the tiled card only"
                 % (B_LEVERS_ENV, A_TILED_ENV))
    return lv


def jc_card_env(env=None):
    """gen_fk33_card.py's environment for this card: JC_CARD_ENV, with FK33_A_LEVERS=1
    when JC_A_LEVERS=1 and FK33_B_LEVERS=1 when JC_B_LEVERS=1."""
    want = dict(JC_CARD_ENV)
    if a_levers(env):
        want["FK33_A_LEVERS"] = "1"
    if b_levers(env):
        want["FK33_B_LEVERS"] = "1"
    return want
'''),
    ("load_pcieep", '''    if a_levers():
        os.environ["FK33_A_LEVERS"] = "1"
        os.environ[JC_IMPORT_MARKER] = "1"
    else:
        os.environ.pop("FK33_A_LEVERS", None)
        os.environ.pop(JC_IMPORT_MARKER, None)
''', '''    # plan 2026-11-23-b-lanes-nwide: FK33_B_LEVERS the same way (gen_pcieep refuses it
    # without the marker, and refuses a card stamp that disagrees with it).
    os.environ.pop(JC_IMPORT_MARKER, None)
    for name, on in (("FK33_A_LEVERS", a_levers()), ("FK33_B_LEVERS", b_levers())):
        if on:
            os.environ[name] = "1"
            os.environ[JC_IMPORT_MARKER] = "1"
        else:
            os.environ.pop(name, None)
'''),
])

# ---------------------------------------------------------------- run_card.sh
edit("hw/jc/card/run_card.sh", [
    ("echo", '''if [ "${JC_A_LEVERS:-0}" = 1 ] && [ "${JC_A_TILED:-0}" != 1 ]; then
  jccard_fail "JC_A_LEVERS=1 needs JC_A_TILED=1 (F3's x group port exists in the tiled A only)"
fi
''', '''if [ "${JC_A_LEVERS:-0}" = 1 ] && [ "${JC_A_TILED:-0}" != 1 ]; then
  jccard_fail "JC_A_LEVERS=1 needs JC_A_TILED=1 (F3's x group port exists in the tiled A only)"
fi
# plan 2026-11-23-b-lanes-nwide: B at 16 lanes with wide narrow movers (FK33_B_LEVERS=1
# for gen_fk33_card.py: B_RECUR_LANES=16, B_NWIDE=true); built on the tiled card only
echo "JCCARD_B_LEVERS JC_B_LEVERS=${JC_B_LEVERS:-(unset)}"
case "${JC_B_LEVERS:-0}" in 0|1) ;; *) jccard_fail "JC_B_LEVERS=${JC_B_LEVERS} is 0 or 1" ;; esac
if [ "${JC_B_LEVERS:-0}" = 1 ] && [ "${JC_A_TILED:-0}" != 1 ]; then
  jccard_fail "JC_B_LEVERS=1 needs JC_A_TILED=1 (the B levers are built on the tiled card only)"
fi
'''),
    ("provenance", '''    echo "jc_a_levers=${JC_A_LEVERS:-(unset)}"\n''',
     '''    echo "jc_a_levers=${JC_A_LEVERS:-(unset)}"\n    echo "jc_b_levers=${JC_B_LEVERS:-(unset)}"\n'''),
    ("set", '''[ "${JC_A_LEVERS:-0}" = 1 ] && FK33_A_LEVERS_SET=(FK33_A_LEVERS=1)\n''',
     '''[ "${JC_A_LEVERS:-0}" = 1 ] && FK33_A_LEVERS_SET=(FK33_A_LEVERS=1)
# JC_B_LEVERS=1 adds FK33_B_LEVERS=1 (gen_jc_card.py's jc_card_env()).
FK33_B_LEVERS_SET=()
[ "${JC_B_LEVERS:-0}" = 1 ] && FK33_B_LEVERS_SET=(FK33_B_LEVERS=1)
'''),
    ("fk33 cmd", '''  -u FK33_SYNTH_THREADS -u FK33_A_ROWS_IF -u FK33_A_LEVERS \\
  FK33_C_KV_BLOCK=16 FK33_C_MAXPOS=16384 FK33_MODEL=QWEN38_27B "${FK33_A_LEVERS_SET[@]}" \\
''', '''  -u FK33_SYNTH_THREADS -u FK33_A_ROWS_IF -u FK33_A_LEVERS -u FK33_B_LEVERS \\
  FK33_C_KV_BLOCK=16 FK33_C_MAXPOS=16384 FK33_MODEL=QWEN38_27B "${FK33_A_LEVERS_SET[@]}" \\
  "${FK33_B_LEVERS_SET[@]}" \\
'''),
    ("jc cmd", '''  -u FK33_A_ROWS_IF -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL -u FK33_A_LEVERS \\\n''',
     '''  -u FK33_A_ROWS_IF -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL -u FK33_A_LEVERS \\\n  -u FK33_B_LEVERS \\\n'''),
])
print("EDIT_T5 OK")
```

- [ ] **Step 2: Save as `$BL/edit_t5_tests.py`:**

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 5: tests for JC_B_LEVERS.  Run from the repo root
after edit_t5.py.  Every anchor matches exactly once."""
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
    ("append", "def test_tiled_split_off_renders_today_s_clocking():",
     '''# ---- JC_B_LEVERS (plan 2026-11-23-b-lanes-nwide, Task 5) -------------------------------
_BLEVERS = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1"}


def test_b_levers_default_off_need_tiled_and_are_stamped():
    assert not G.b_levers({})
    with pytest.raises(SystemExit):
        G.b_levers({"JC_B_LEVERS": "1"})                  # untiled: refused
    for bad in ("2", "yes"):
        with pytest.raises(SystemExit):
            G.b_levers({"JC_A_TILED": "1", "JC_B_LEVERS": bad})
    assert "JC_B_LEVERS" in {n for _, n, _ in G.stamp_inputs({})}
    assert G.jc_card_env({})["FK33_B_LEVERS"] is None
    on = G.jc_card_env(_BLEVERS)
    assert on["FK33_B_LEVERS"] == "1" and on["FK33_A_LEVERS"] is None   # independent of A's
    both = G.jc_card_env(dict(_BLEVERS, JC_A_LEVERS="1"))
    assert both["FK33_A_LEVERS"] == "1" and both["FK33_B_LEVERS"] == "1"
    assert {k: v for k, v in on.items() if k != "FK33_B_LEVERS"} == \\
        {k: v for k, v in G.JC_CARD_ENV.items() if k != "FK33_B_LEVERS"}


def test_b_levers_change_no_line_of_the_bd_but_its_stamp():
    """B is inside the card wrapper; the block design has nothing to set or read back for it.
    build_card.tcl reads JC_B_LEVERS from this stamp (Task 6)."""
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    assert _render(split) == _render(_BLEVERS)
    assert re.search(r"^#\\s+env\\s+JC_B_LEVERS\\s*=\\s*1$", G.stamp_block("#", _BLEVERS), re.M)
    assert re.search(r"^#\\s+env\\s+JC_B_LEVERS\\s*=\\s*\\(unset\\)$", G.stamp_block("#", split), re.M)


def test_refuse_conflicting_env_pins_fk33_b_levers_under_the_flag():
    env = {k: v for k, v in os.environ.items()
           if not (k.startswith("FK33_") or k.startswith("JC_"))}
    env.update(_BLEVERS)
    env["FK33_B_LEVERS"] = "1"            # consistent with JC_B_LEVERS=1: must not raise
    G._refuse_conflicting_env(G.CLK_CORE_DEFAULT, env)
    env["FK33_B_LEVERS"] = "0"            # inconsistent: must raise
    with pytest.raises(SystemExit):
        G._refuse_conflicting_env(G.CLK_CORE_DEFAULT, env)


def test_generate_via_scratch_passes_fk33_b_levers_to_gen_fk33_card(tmp_path, monkeypatch):
    for k in list(os.environ):
        if k.startswith("FK33_") or k.startswith("JC_"):
            monkeypatch.delenv(k, raising=False)
    for k, v in _BLEVERS.items():
        monkeypatch.setenv(k, v)
    calls = []

    def _fake_run(cmd, cwd=None, env=None, **kw):
        calls.append((cmd, env))
        class R:
            returncode = 0
        return R()

    monkeypatch.setattr(G, "_populate",
                        lambda scratch, rev="HEAD": os.makedirs(scratch, exist_ok=True))
    monkeypatch.setattr(G.subprocess, "run", _fake_run)
    outdir, pkg, scratch = (str(tmp_path / n) for n in ("out", "pkg", "scratch"))
    G.generate_via_scratch(outdir, pkg, scratch)
    cmd0, env0 = calls[0]
    assert "gen_fk33_card.py" in cmd0[-1], cmd0
    assert env0.get("FK33_B_LEVERS") == "1" and "FK33_A_LEVERS" not in env0, env0


def test_tiled_split_off_renders_today_s_clocking():'''),
])

edit("hw/jc/card/test_run_card.py", [
    ("dry env", '''    for k in ("JC_A_TILED", "JC_A_CLK_SPLIT", "JC_A_LEVERS"):\n''',
     '''    for k in ("JC_A_TILED", "JC_A_CLK_SPLIT", "JC_A_LEVERS", "JC_B_LEVERS"):\n'''),
])
with open("hw/jc/card/test_run_card.py", "a") as f:
    f.write('''

# ---- plan 2026-11-23-b-lanes-nwide Task 5: JC_B_LEVERS ------------------------------------
def test_b_levers_reach_gen_fk33_card_and_need_tiled(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "a"), lv)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_B_LEVERS JC_B_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_MODEL=QWEN38_27B FK33_B_LEVERS=1 python3 hw/fk33/gen_fk33_card\\.py",
                     r.stdout), r.stdout
    r = _dry_env(str(tmp_path / "b"), {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"})
    assert r.returncode == 0 and "FK33_B_LEVERS=1" not in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "c"), {"JC_B_LEVERS": "1"})
    assert r.returncode != 0 and "JC_B_LEVERS=1 needs JC_A_TILED=1" in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "d"), {"JC_A_TILED": "1", "JC_B_LEVERS": "2"})
    assert r.returncode != 0 and "JC_B_LEVERS=2 is 0 or 1" in r.stdout, r.stdout
    assert "gen_fk33_card.py" not in r.stdout, r.stdout
    assert 'echo "jc_b_levers=${JC_B_LEVERS:-(unset)}"' in _run_card_text()


def test_both_generator_commands_unset_the_callers_fk33_b_levers(tmp_path):
    r = _dry_env(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_B_LEVERS\\b.*python3 hw/fk33/gen_fk33_card\\.py", r.stdout), r.stdout
    assert re.search(r"-u FK33_B_LEVERS\\b.*python3 hw/jc/card/gen_jc_card\\.py", r.stdout), r.stdout


def test_a_and_b_levers_together_reach_gen_fk33_card(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_A_LEVERS": "1", "JC_B_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "f"), lv)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"FK33_A_LEVERS=1 FK33_B_LEVERS=1 python3 hw/fk33/gen_fk33_card\\.py",
                     r.stdout), r.stdout
''')
print("EDIT_T5_TESTS OK")
```

- [ ] **Step 3: Apply, regenerate the wrapper, fold its path**

```bash
python3 $BL/edit_t5.py
python3 $BL/edit_t5_tests.py
env -u FK33_A_LEVERS -u FK33_A_ROWS_IF -u FK33_B_LEVERS -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL \
  python3 hw/fk33/gen_fk33_card.py > $BL/gen_fk33_card_t5.log 2>&1; echo "rc=$?"
sed -i 's#/home/orencollaco/GitHub/llama.vhdl-blanes/hw/fk33/gen/#/home/orencollaco/GitHub/llama.vhdl/hw/fk33/gen/#' hw/fk33/rtl/fk33_card.vhd
git diff --stat hw/fk33/rtl/fk33_card.vhd hw/fk33/rtl/fk33_bc_grant.vhd
git diff -U0 hw/fk33/rtl/fk33_card.vhd | grep -E '^[-+]' | grep -vE '^(\+\+\+|---)'
```
Expected (MEASURED, plan scratch): `EDIT_T5 OK`, `EDIT_T5_TESTS OK`, `rc=0`; one file, one line: `+--     env  FK33_B_LEVERS   = (unset)`. Any other line (in particular a `C_QKN_IMAGE` path) means the fold missed (ruling R11): fix it before going on.

- [ ] **Step 4: The refusal and its teeth**

```bash
env -u FK33_A_LEVERS -u FK33_B_LEVERS -u FK33_MODEL python3 hw/fk33/gen_pcieep.py --selftest 2>&1 | grep -E '^(BLEVERSTEETH|SELFTEST)'
```
Expected (MEASURED, plan scratch):
```
BLEVERSTEETH refused FK33_B_LEVERS=1 in a plain import's environment
BLEVERSTEETH refused FK33_B_LEVERS=1 agreeing on the plain (non-JC) path
BLEVERSTEETH control: the JC import with FK33_B_LEVERS=1 agreeing passes
SELFTEST PASS
```
Attribution control (the refusal is what the teeth see, not the mismatch check):
```bash
cp hw/fk33/gen_pcieep.py $BL/gen_pcieep.keep.py
python3 - <<'PY'
p = "hw/fk33/gen_pcieep.py"; s = open(p).read()
a = 'if "1" in (card_b, env_b) and (env.get(JC_IMPORT_MARKER) or None) != "1":'
assert s.count(a) == 1; open(p, "w").write(s.replace(a, "if False:"))
PY
env -u FK33_A_LEVERS -u FK33_B_LEVERS -u FK33_MODEL python3 hw/fk33/gen_pcieep.py --selftest 2>&1 | grep -E '^SELFTEST'
cp $BL/gen_pcieep.keep.py hw/fk33/gen_pcieep.py
git diff --stat hw/fk33/gen_pcieep.py
```
Expected: `SELFTEST FAIL` with the refusal disabled (MEASURED, plan scratch), then the file restored (the stat shows the Step 1 insertions only).

- [ ] **Step 5: Tests, then commit the generators (the JC regeneration reads committed HEAD)**

```bash
python3 -m pytest -q -p no:asyncio hw/jc/card/test_gen_jc_card.py hw/jc/card/test_run_card.py | tail -1
git add hw/fk33/gen_fk33_card.py hw/fk33/gen_pcieep.py hw/fk33/rtl/fk33_card.vhd hw/jc/card/gen_jc_card.py \
        hw/jc/card/run_card.sh hw/jc/card/test_gen_jc_card.py hw/jc/card/test_run_card.py
git commit -m "jc card: JC_B_LEVERS (needs JC_A_TILED) -> FK33_B_LEVERS, stamped: B_RECUR_LANES=16 B_NWIDE=true on the wrapper; the plain FK33 path refuses it (b_levers_teeth)"
```
Expected: `154 passed` (MEASURED in the plan scratch as `153 passed, 1 failed`: the failing test, `test_populate_reads_git_not_working_tree`, reads commit `68439b0`, which the scratch archive has no history for; in the repo it passes).

- [ ] **Step 6: Regenerate the JC files from committed HEAD**

```bash
env -u JC_A_CLK_SPLIT -u JC_A_LEVERS -u JC_A_TILED -u JC_B_LEVERS -u JC_CLK_CORE_MHZ -u JC_LINK_RATE -u JC_LINK_REFCLK \
    -u FK33_A_LEVERS -u FK33_B_LEVERS -u FK33_MODEL python3 hw/jc/card/gen_jc_card.py > $BL/gen_jc_card_t5.log 2>&1; echo "rc=$?"
git diff --stat
git diff -U0 hw/jc/card/jc_card_bd.tcl hw/jc/card/jc_card.xdc hw/jc/card/jc_card_top.vhd | grep -E '^[-+]' | grep -vE '^(\+\+\+|---)'
env -u JC_A_CLK_SPLIT -u JC_A_LEVERS -u JC_A_TILED -u JC_B_LEVERS -u JC_CLK_CORE_MHZ -u JC_LINK_RATE -u JC_LINK_REFCLK \
    -u FK33_A_LEVERS -u FK33_B_LEVERS -u FK33_MODEL python3 hw/jc/card/gen_jc_card.py --check | tail -1
git add hw/jc/card/jc_card_bd.tcl hw/jc/card/jc_card.xdc hw/jc/card/jc_card_top.vhd
git commit -m "jc card: regenerate (JC_B_LEVERS stamp row only)"
```
Expected (MEASURED, plan scratch): `rc=0`; `3 files changed, 3 insertions(+)`; the three lines `+#     env  JC_B_LEVERS     = (unset)` (bd, xdc) and `+--     env  JC_B_LEVERS     = (unset)` (top); `JCCARD_CHECK: PASS`. This is Review Focus 4's "levers off, byte for byte": nothing but the stamp moves.

---

### Task 6: B's SLR0 pblock and the bound-generic check in the card build

**Files:**
- Create: `hw/jc/card/jccard_bplace.tcl`, `hw/jc/card/test_jccard_bplace.py`, `hw/jc/card/testdata/vds_jccard_ajob1d_b.txt`
- Modify: `hw/jc/card/build_card.tcl`, `hw/jc/card/jccard_levers.tcl`, `hw/jc/card/run_card.sh`, `hw/jc/card/test_jccard_levers.py`, `hw/jc/card/test_run_card.py`

**Interfaces:**
- Consumes: `jc_card_bd.tcl`'s `JC_B_LEVERS` stamp row (Task 5); `a450_pb_site`, `a450_pb_regions` (`hw/jc/a450/a450_pblocks.tcl`); `::a450_bd`; the pblocks `pb_a450_x*`, `pb_a450_ip_x*`, `pb_card_slr1` that `build_card.tcl` makes.
- Produces: `run_card.sh --b-place slr1|slr0` -> `build_card.tcl -bplace`; sentinels `JCCARD_B_LEVERS_STAMP`, `JCCARD_LEVER RECUR_LANES <n> (...)`, `JCCARD_LEVERS_OK NWIDE=<on|off> RECUR_LANES=<16|4> SWEEP_PIPE=off SCORE_EARLY=off`, `JCCARD_B_PLACE_ARG`, `JCCARD_B_PBLOCK`, `JCCARD_B_PLACED ... ok|BAD`, `JCCARD_CARD_SLR_NONB`.

- [ ] **Step 1: Save as `hw/jc/card/jccard_bplace.tcl` (committed):**

```tcl
# hw/jc/card/jccard_bplace.tcl -- subsystem B's own pblock in SLR0 beside its HBM port
# (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 6, spec section 2.3).
# Sourced by build_card.tcl; jcc_b_walk is pure Tcl and is tested under plain tclsh by
# hw/jc/card/test_jccard_bplace.py.  Used only with run_card.sh --b-place slr0 (build_card
# -bplace slr0), on a split build (the A tile pblocks are what the columns are computed
# from).
#
# WHY THESE COLUMNS.  B reaches HBM at SAXI 30 (bc_port_grant m0, shared with C) through
# bc_cdc0/bc_rs0, which a450_ip_pblocks already puts in that port's column, in pblock
# pb_a450_ip_x<X> (MEASURED, jccard_ajob1d build.log: `A450PB_IP u_bd/jcc_i/bc_cdc0 SAXI_30
# region X7Y0 pblock pb_a450_ip_x7`).  A's 24 tiles hold pb_a450_x0..x6 (same log).  So the
# SLR0 columns with no A TILE pblock, contiguous with B's port column, are B's candidates;
# an IP-only pblock in such a column is made a CHILD of pb_b_slr0 rather than overlapped.

# jcc_b_walk <port_col> <tile_cols> <ncols>: the clock-region columns (sorted) contiguous
# with port_col that hold no A tile pblock, within 0..ncols-1.  An error if port_col itself
# holds a tile pblock (B would share A's column: not this design).
proc jcc_b_walk {port_col tile_cols ncols} {
  if {$port_col < 0 || $port_col >= $ncols} { error "JCCB port column $port_col outside 0..[expr {$ncols - 1}]" }
  if {[lsearch -exact -integer $tile_cols $port_col] >= 0} {
    error "JCCB port column $port_col holds an A tile pblock"
  }
  set cols [list $port_col]
  for {set x [expr {$port_col - 1}]} {$x >= 0 && [lsearch -exact -integer $tile_cols $x] < 0} {incr x -1} {
    lappend cols $x
  }
  for {set x [expr {$port_col + 1}]} {$x < $ncols && [lsearch -exact -integer $tile_cols $x] < 0} {incr x} {
    lappend cols $x
  }
  return [lsort -integer $cols]
}

# The three B cells inside the card, by exact name (MEASURED names, jccard_ajob1d
# utilization_hier.rpt: gb_real.u_gdn, gb_real.gen_st_tier.u_state, gb_real.gen_st_tier.u_jobseq).
proc jcc_b_cells {} {
  set out {}
  foreach n {gb_real.u_gdn gb_real.gen_st_tier.u_state gb_real.gen_st_tier.u_jobseq} {
    set full "$::a450_bd/card/inst/u/$n"
    set c [get_cells -quiet -hierarchical -filter "NAME == \"$full\""]
    if {[llength $c] != 1} { error "JCCB [llength $c] cells named $full" }
    lappend out $c
  }
  return $out
}

# jcc_b_pblock <saxi>: create pb_b_slr0 over the computed columns, rows Y0..Y3 (SLR0), and
# put the three B cells in it.  Prints JCCARD_B_PBLOCK; leaves ::jcc_b_cols and ::jcc_b_cells.
proc jcc_b_pblock {saxi} {
  set cr [get_clock_regions -of_objects [a450_pb_site $saxi]]
  if {![regexp {^X(\d+)Y(\d+)$} $cr -> px py]} { error "JCCB clock region '$cr' of SAXI_$saxi" }
  set tiles {}
  foreach pb [get_pblocks -quiet pb_a450_x*] {
    if {[regexp {^pb_a450_x(\d+)$} [get_property NAME $pb] -> x]} { lappend tiles $x }
  }
  if {[llength $tiles] == 0} { error "JCCB no A tile pblock exists (a450_pblocks has not run)" }
  set ncols 0
  foreach r [get_clock_regions] {
    if {[regexp {^X(\d+)Y\d+$} [get_property NAME $r] -> x] && $x + 1 > $ncols} { set ncols [expr {$x + 1}] }
  }
  set ::jcc_b_cols [jcc_b_walk $px $tiles $ncols]
  set ::jcc_b_cells [jcc_b_cells]
  set pb [create_pblock pb_b_slr0]
  add_cells_to_pblock $pb $::jcc_b_cells
  set ranges {}
  foreach x $::jcc_b_cols { lappend ranges "CLOCKREGION_X${x}Y0:CLOCKREGION_X${x}Y3" }
  resize_pblock $pb -add $ranges
  set kids {}
  foreach x $::jcc_b_cols {
    set ip [get_pblocks -quiet pb_a450_ip_x$x]
    if {[llength $ip] == 1} {
      set_property PARENT pb_b_slr0 $ip
      if {[get_property PARENT $ip] ne "pb_b_slr0"} { error "JCCB pb_a450_ip_x$x did not take pb_b_slr0 as its parent" }
      lappend kids [get_property NAME $ip]
    }
  }
  foreach c $::jcc_b_cells {
    if {[get_pblocks -of_objects $c] ne "pb_b_slr0"} { error "JCCB $c is in pblock '[get_pblocks -of_objects $c]', not pb_b_slr0" }
  }
  puts "JCCARD_B_PBLOCK pb_b_slr0 saxi $saxi port_column X$px tile_columns {[lsort -integer $tiles]} columns {$::jcc_b_cols} children {$kids} range [get_property GRID_RANGES $pb]"
}

# jcc_b_placed: after placement, B's placed sites inside pb_b_slr0's columns (rows Y0..Y3)
# must be at least JCCB_MIN_IN of B's sites (the a450 tiles' measured-soft-pblock rule,
# A450PB_MIN_IN), with no unplaced primitive; and the rest of the card stays in SLR1 (at
# most JCCB_NONB_SLR0_MAX of its sites in SLR0; 0 on jccard_ajob1d, JCCARD_CARD_SLR).
# Refused before routing is paid for, keeping the placement for diagnosis.
set JCCB_MIN_IN 0.80
set JCCB_NONB_SLR0_MAX 0.01
proc jcc_b_placed {} {
  if {![info exists ::jcc_b_cols]} { puts "JCCARD_B_PLACED skipped (B placed with the card, -bplace slr1)"; return }
  set tot 0; set in 0; set np 0; set nu 0; set b0 0; set b1 0
  foreach c $::jcc_b_cells {
    lassign [a450_pb_regions $c] h p u
    incr np $p; incr nu $u
    dict for {r k} $h {
      incr tot $k
      if {[regexp {^X(\d+)Y(\d+)$} $r -> rx ry]} {
        if {$ry <= 3} { incr b0 $k } else { incr b1 $k }
        if {$ry <= 3 && [lsearch -exact -integer $::jcc_b_cols $rx] >= 0} { incr in $k }
      }
    }
  }
  set share [expr {$tot > 0 ? double($in) / $tot : 0.0}]
  set cl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ $::a450_bd/card/* && LOC != \"\""]
  set c0 0; set c1 0
  foreach r [get_property CLOCK_REGION [get_sites -quiet -of_objects $cl]] {
    if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} { incr c0 } else { incr c1 }
  }
  set n0 [expr {max(0, $c0 - $b0)}]; set n1 [expr {max(0, $c1 - $b1)}]
  set nshare [expr {($n0 + $n1) > 0 ? double($n0) / ($n0 + $n1) : 0.0}]
  set ok [expr {$np > 0 && $nu == 0 && $share >= $::JCCB_MIN_IN && $nshare <= $::JCCB_NONB_SLR0_MAX}]
  puts "JCCARD_B_PLACED primitives $np unplaced $nu sites $tot in_pblock $in share [format %.3f $share] columns {$::jcc_b_cols} [expr {$ok ? "ok" : "BAD"}]"
  puts "JCCARD_CARD_SLR_NONB sites_slr0 $n0 sites_slr1 $n1 share_slr0 [format %.4f $nshare]"
  if {!$ok} {
    write_checkpoint -force $::bd/placed_refused.dcp
    puts "JCCARD_B_PLACED_DCP $::bd/placed_refused.dcp"
    jcc_fail "B placement: share [format %.3f $share] (min $::JCCB_MIN_IN), unplaced $nu, non-B card in SLR0 [format %.4f $nshare] (max $::JCCB_NONB_SLR0_MAX)"
  }
}

# CLI, for the test only: `tclsh jccard_bplace.tcl walk <port_col> <tile_cols> <ncols>`
# prints "COLS <list>" or "ERROR <message>".  Guarded so build_card.tcl's source never runs it.
if {[info exists ::argv0] && [file normalize $::argv0] eq [file normalize [info script]]} {
  if {[llength $argv] != 4 || [lindex $argv 0] ne "walk"} {
    puts "usage: tclsh jccard_bplace.tcl walk <port_col> <tile_cols> <ncols>"
    exit 2
  }
  if {[catch {jcc_b_walk [lindex $argv 1] [lindex $argv 2] [lindex $argv 3]} r]} {
    puts "ERROR $r"
  } else {
    puts "COLS $r"
  }
}
```

- [ ] **Step 2: Save as `$BL/edit_t6.py`, run it:**

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 6: the card build reads JC_B_LEVERS from the BD's
stamp and checks NWIDE and RECUR_LANES against it; run_card.sh --b-place slr0 gives B its
own pblock pb_b_slr0 (hw/jc/card/jccard_bplace.tcl) and JCCARD_B_PLACED refuses a
placement that did not keep B there.  Run from the repo root AFTER Task 5, with
hw/jc/card/jccard_bplace.tcl already written (Step 1).  Every anchor matches once."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


LEVERS_OLD = '''set LEVERS_OFF {NWIDE SWEEP_PIPE SCORE_EARLY}
set lever_bad {}
foreach lv $LEVERS_OFF {
  set res [jccard_lever_status $lv $logtxt]
  set status [lindex $res 0]
  set detail [lindex $res 1]
  switch -- $status {
    off     { puts "JCCARD_LEVER $lv off ($detail)" }
    on      { lappend lever_bad "$lv: bound ON ($detail), expected off" }
    missing { lappend lever_bad "$lv: $detail (levers_off.patch not applied, or the log moved)" }
    mixed   { lappend lever_bad "$lv: $detail" }
  }
}
if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }
puts "JCCARD_LEVERS_OK NWIDE=off SWEEP_PIPE=off SCORE_EARLY=off"
'''
LEVERS_NEW = '''# plan 2026-11-23-b-lanes-nwide Task 6: JC_B_LEVERS, READ FROM jc_card_bd.tcl's GENSTAMP
# (gen_jc_card.py stamps it; run_card.sh's environment does not reach this process through
# systemd-run), decides what B's two generics must be bound to: NWIDE 1 and RECUR_LANES 16
# under JC_B_LEVERS=1 (the wrapper's B_NWIDE/B_RECUR_LANES), else NWIDE 0 (levers_off.patch)
# and RECUR_LANES 4.  The card top's own B_* generics have no bind line in the trace
# (MEASURED, jccard_ajob1d jcc_card_0.vds: no B_RECUR_LANES line, seven RECUR_LANES lines,
# all inside B, one NWIDE line), so the inner names are read, every occurrence.
set _bdt [open $here/jc_card_bd.tcl]; set _bdlev [read $_bdt]; close $_bdt
if {![regexp -line {^#\\s+env\\s+JC_B_LEVERS\\s*=\\s*(\\S+)} $_bdlev -> _blv]} {
  jcc_fail "jc_card_bd.tcl carries no JC_B_LEVERS GENSTAMP line"
}
set ::jcc_b_levers [expr {$_blv eq "1"}]
puts "JCCARD_B_LEVERS_STAMP $_blv"
set nw_want [expr {$::jcc_b_levers ? "on" : "off"}]
set rl_want [expr {$::jcc_b_levers ? 16 : 4}]
set lever_bad {}
foreach {lv want} [list NWIDE $nw_want SWEEP_PIPE off SCORE_EARLY off] {
  set res [jccard_lever_status $lv $logtxt]
  set status [lindex $res 0]
  set detail [lindex $res 1]
  switch -- $status {
    off - on {
      if {$status eq $want} {
        puts "JCCARD_LEVER $lv $status ($detail)"
      } else {
        lappend lever_bad "$lv: bound [string toupper $status] ($detail), expected $want"
      }
    }
    missing { lappend lever_bad "$lv: $detail (levers_off.patch not applied, or the log moved)" }
    mixed   { lappend lever_bad "$lv: $detail" }
  }
}
set res [jccard_param_check RECUR_LANES $rl_want $logtxt]
if {[lindex $res 0] eq "ok"} {
  puts "JCCARD_LEVER RECUR_LANES $rl_want ([lindex $res 1])"
} else {
  lappend lever_bad "RECUR_LANES: [lindex $res 1]"
}
if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }
puts "JCCARD_LEVERS_OK NWIDE=$nw_want RECUR_LANES=$rl_want SWEEP_PIPE=off SCORE_EARLY=off"
'''

edit("hw/jc/card/build_card.tcl", [
    ("argv", 'set ocns      [expr {$oc_idx >= 0 ? [lindex $argv [expr {$oc_idx + 1}]] : "none"}]\n',
     'set ocns      [expr {$oc_idx >= 0 ? [lindex $argv [expr {$oc_idx + 1}]] : "none"}]\n'
     '# B\'s placement from run_card.sh --b-place (plan 2026-11-23-b-lanes-nwide Task 6): slr1,\n'
     '# with the card in pb_card_slr1 (as every build before it), or slr0, B in its own pblock\n'
     '# pb_b_slr0 beside its HBM port (hw/jc/card/jccard_bplace.tcl).  Split builds only.\n'
     'set bp_idx    [lsearch -exact $argv -bplace]\n'
     'set bplace    [expr {$bp_idx >= 0 ? [lindex $argv [expr {$bp_idx + 1}]] : "slr1"}]\n'),
    ("validate", 'puts "JCCARD_OVERCONSTRAIN_ARG $ocns"\n',
     'puts "JCCARD_OVERCONSTRAIN_ARG $ocns"\n'
     'if {$bplace ni {slr1 slr0}} { jcc_fail "-bplace $bplace is not slr1 or slr0" }\n'
     'puts "JCCARD_B_PLACE_ARG $bplace"\n'),
    ("source", 'source $here/jccard_post.tcl\n',
     'source $here/jccard_post.tcl\n'
     '# subsystem B\'s SLR0 pblock and its post-placement check (plan 2026-11-23-b-lanes-nwide)\n'
     'source $here/jccard_bplace.tcl\n'),
    ("levers", LEVERS_OLD, LEVERS_NEW),
    ("pblock", '    puts "JCCARD_CARD_PBLOCK pb_card_slr1 cell $cc range [get_property GRID_RANGES $pbc]"\n',
     '    puts "JCCARD_CARD_PBLOCK pb_card_slr1 cell $cc range [get_property GRID_RANGES $pbc]"\n'
     '    # plan 2026-11-23-b-lanes-nwide Task 6: B out of pb_card_slr1 into pb_b_slr0, beside\n'
     '    # SAXI 30 (bc_port_grant m0, B\'s state master); columns computed from the A pblocks\n'
     '    # just made (jccard_bplace.tcl), never written in.\n'
     '    if {$bplace eq "slr0"} { jcc_b_pblock 30 }\n'),
    ("split off", '    if {$ocns ne "none"} { error "-overconstrain $ocns needs the a450 split (aclk_a); this BD has none" }\n',
     '    if {$ocns ne "none"} { error "-overconstrain $ocns needs the a450 split (aclk_a); this BD has none" }\n'
     '    if {$bplace ne "slr1"} { error "-bplace $bplace needs the a450 split (its columns come from the A tile pblocks); this BD has none" }\n'),
    ("placed", '  place_design -directive ExtraTimingOpt\n  jcc_a450_placed\n',
     '  place_design -directive ExtraTimingOpt\n  jcc_a450_placed\n  jcc_b_placed\n'),
])

edit("hw/jc/card/jccard_levers.tcl", [
    ("proc", "# CLI, for the test only: `tclsh jccard_levers.tcl <name> <file>` prints\n",
     '''# {ok|bad detail}: every `Parameter $name bound to: <v>` token equals $want, at least one
# found (plan 2026-11-23-b-lanes-nwide: RECUR_LANES, an integer generic).  A missing line
# is bad, exactly as for a boolean lever: an absence proves nothing.
proc jccard_param_check {name want text} {
  set toks [jccard_lever_tokens $name $text]
  if {[llength $toks] == 0} { return [list bad "no bind line found"] }
  set uniq [lsort -unique $toks]
  if {[llength $uniq] != 1 || [lindex $uniq 0] ne $want} {
    return [list bad "bound {$toks}, expected every occurrence $want"]
  }
  return [list ok "[llength $toks] occurrence(s), all bound to $want"]
}

# CLI, for the test only: `tclsh jccard_levers.tcl <name> <file>` prints
'''),
    ("cli", "  if {[llength $argv] != 2} {\n",
     '''  if {[llength $argv] == 3} {
    set res [jccard_param_check [lindex $argv 0] [lindex $argv 2] [read [open [lindex $argv 1]]]]
    puts "STATUS [lindex $res 0]"
    puts "DETAIL [lindex $res 1]"
    exit 0
  }
  if {[llength $argv] != 2} {
'''),
])

edit("hw/jc/card/run_card.sh", [
    ("usage", '[--overconstrain-ns NS] <root> [part] [allow_neg]"',
     '[--overconstrain-ns NS] [--b-place slr1|slr0] <root> [part] [allow_neg]"'),
    ("default", "OC=none\n",
     "OC=none\n"
     "# subsystem B's placement (plan 2026-11-23-b-lanes-nwide Task 6): slr1 (with the card, as\n"
     "# every build before it) or slr0 (pb_b_slr0 beside its HBM port).  Split builds only.\n"
     "BPLACE=slr1\n"),
    ("parse", '    --overconstrain-ns) OC=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;\n',
     '    --overconstrain-ns) OC=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;\n'
     '    --b-place) BPLACE=${2-}; shift 2 || { echo "$USAGE" >&2; exit 2; } ;;\n'),
    ("check", "IMPL=${IMPL:-default}\n",
     "IMPL=${IMPL:-default}\n"
     'case "$BPLACE" in slr1|slr0) ;; *) echo "JCCARD_FAIL --b-place takes slr1 or slr0, got \'$BPLACE\'"; exit 2 ;; esac\n'
     'if [ "$BPLACE" = slr0 ] && [ "${JC_A_CLK_SPLIT:-0}" != 1 ]; then\n'
     '  echo "JCCARD_FAIL --b-place slr0 needs JC_A_CLK_SPLIT=1 (B\'s columns come from the A tile pblocks)"; exit 2\n'
     'fi\n'),
    ("echo", 'echo "JCCARD_OVERCONSTRAIN ns=$OC"\n',
     'echo "JCCARD_OVERCONSTRAIN ns=$OC"\necho "JCCARD_B_PLACE b_place=$BPLACE"\n'),
    ("provenance", '    echo "overconstrain_ns=$OC"\n',
     '    echo "overconstrain_ns=$OC"\n    echo "b_place=$BPLACE"\n'),
    ("tclargs", 'VIVADO_ARGS+=(-overconstrain "$OC")\n',
     'VIVADO_ARGS+=(-overconstrain "$OC")\nVIVADO_ARGS+=(-bplace "$BPLACE")\n'),
])
print("EDIT_T6 OK")
```

```bash
python3 $BL/edit_t6.py
for f in hw/jc/card/build_card.tcl hw/jc/card/jccard_levers.tcl hw/jc/card/jccard_bplace.tcl; do
  echo "puts \"TCL_COMPLETE $f [info complete [read [open $f]]]\"" | tclsh; done
```
Expected: `EDIT_T6 OK`; three `TCL_COMPLETE ... 1`.

- [ ] **Step 3: The fixture, verbatim from today's card log**

```bash
F=hw/jc/card/testdata/vds_jccard_ajob1d_b.txt
V=/mnt/storage/fk33_builds/jccard_ajob1d/proj/jc_card.runs/jcc_card_0_synth_1/jcc_card_0.vds
{ echo "# verbatim excerpt, $V:"
  echo "# every RECUR_LANES and NWIDE bind line (jccard_ajob1d: B at 4 lanes, NWIDE off). Copied for"
  echo "# hw/jc/card/test_jccard_levers.py (plan 2026-11-23-b-lanes-nwide Task 6); real Vivado output."
  grep -E "Parameter (RECUR_LANES|NWIDE) bound to" $V; } > $F
grep -c 'RECUR_LANES bound to: 4' $F; grep -c 'NWIDE bound to: 0' $F; grep -c 'B_RECUR_LANES' $V
```
Expected (MEASURED): `7`, `1`, `0` (ruling R3).

- [ ] **Step 4: The tests.** Save as `$BL/edit_t6_tests.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 6: tests.  Run from the repo root after edit_t6.py
and after the fixture hw/jc/card/testdata/vds_jccard_ajob1d_b.txt exists (Step 3)."""
import sys

with open("hw/jc/card/test_jccard_levers.py", "a") as f:
    f.write('''

# ---- plan 2026-11-23-b-lanes-nwide Task 6: RECUR_LANES, an integer generic --------------
def _param(name, fixture, want):
    r = subprocess.run(["tclsh", TCL, name, os.path.join(DATA, fixture), str(want)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return next(l.split(" ", 1)[1] for l in r.stdout.splitlines() if l.startswith("STATUS "))


def test_ajob1d_recur_lanes_is_4_everywhere():
    assert _param("RECUR_LANES", "vds_jccard_ajob1d_b.txt", 4) == "ok"


def test_ajob1d_recur_lanes_is_not_16():
    # what JC_B_LEVERS=1 demands, against today's card: refused
    assert _param("RECUR_LANES", "vds_jccard_ajob1d_b.txt", 16) == "bad"


def test_recur_lanes_missing_is_bad():
    assert _param("RECUR_LANES", "vds_no_levers.txt", 4) == "bad"


def test_ajob1d_nwide_is_off():
    status, _ = _status("NWIDE", "vds_jccard_ajob1d_b.txt")
    assert status == "off"
''')

open("hw/jc/card/test_jccard_bplace.py", "w").write('''"""hw/jc/card/test_jccard_bplace.py -- plan 2026-11-23-b-lanes-nwide Task 6.

Runs hw/jc/card/jccard_bplace.tcl's pure column walk under plain `tclsh`: B's pblock
columns are the SLR0 clock-region columns contiguous with its HBM port's column that hold
no A tile pblock.  The jccard_ajob1d floorplan (tiles in X0..X6, B's SAXI 30 in X7) gives
exactly X7.  No Vivado, no hardware.

    python3 -m pytest hw/jc/card/test_jccard_bplace.py -q
"""
import os
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
TCL = os.path.join(HERE, "jccard_bplace.tcl")


def _walk(port, tiles, ncols=8):
    r = subprocess.run(["tclsh", TCL, "walk", str(port), " ".join(map(str, tiles)), str(ncols)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    line = r.stdout.strip().splitlines()[-1]
    kind, _, rest = line.partition(" ")
    return kind, rest


def test_ajob1d_floorplan_gives_column_7_only():
    assert _walk(7, [0, 1, 2, 3, 4, 5, 6]) == ("COLS", "7")


def test_walk_grows_both_ways_until_a_tile_column():
    assert _walk(3, [0, 1, 5, 6]) == ("COLS", "2 3 4")
    assert _walk(0, [3]) == ("COLS", "0 1 2")


def test_port_column_holding_a_tile_is_refused():
    kind, msg = _walk(6, [0, 1, 2, 3, 4, 5, 6])
    assert kind == "ERROR" and "holds an A tile pblock" in msg


def test_no_column_is_written_in():
    t = "\\n".join(l for l in open(TCL).read().splitlines() if not l.lstrip().startswith("#"))
    assert "CLOCKREGION_X7" not in t and "pb_a450_ip_x7" not in t
    assert "get_pblocks -quiet pb_a450_x*" in t
    assert "set_property PARENT pb_b_slr0 $ip" in t
''')

with open("hw/jc/card/test_run_card.py", "a") as f:
    f.write('''

# ---- plan 2026-11-23-b-lanes-nwide Task 6: B's placement and the B lever read-back --------
def test_b_place_reaches_tclargs_defaults_to_slr1_and_needs_the_split(tmp_path):
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    r = _dry_env(str(tmp_path / "a"), split, flags=("--b-place", "slr0"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-overconstrain \\S+ -bplace slr0\\b", r.stdout), r.stdout
    assert re.search(r"^JCCARD_B_PLACE b_place=slr0$", r.stdout, re.M), r.stdout
    r = _dry_env(str(tmp_path / "b"), split)
    assert r.returncode == 0 and re.search(r"-bplace slr1\\b", r.stdout), r.stdout
    r = _dry_env(str(tmp_path / "c"), split, flags=("--b-place", "x7"))
    assert r.returncode != 0 and "--b-place takes slr1 or slr0" in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "d"), {"JC_A_TILED": "1"}, flags=("--b-place", "slr0"))
    assert r.returncode != 0 and "--b-place slr0 needs JC_A_CLK_SPLIT=1" in r.stdout, r.stdout
    assert 'echo "b_place=$BPLACE"' in _run_card_text()


def test_build_card_reads_b_levers_from_the_bd_stamp_and_checks_both_generics():
    t = _build_card_text()
    assert re.search(r"regexp -line \\{\\^#\\\\s\\+env\\\\s\\+JC_B_LEVERS", t)
    assert "set rl_want [expr {$::jcc_b_levers ? 16 : 4}]" in t
    assert 'set nw_want [expr {$::jcc_b_levers ? "on" : "off"}]' in t
    assert "jccard_param_check RECUR_LANES $rl_want $logtxt" in t
    i = t.index("jccard_param_check RECUR_LANES")
    assert i < t.index('puts "JCCARD_LEVERS_OK NWIDE=$nw_want RECUR_LANES=$rl_want')


def test_build_card_b_pblock_after_the_card_pblock_and_checked_before_route():
    t = _build_card_text()
    assert "source $here/jccard_bplace.tcl" in t
    card = t.index('puts "JCCARD_CARD_PBLOCK pb_card_slr1')
    bp = t.index('if {$bplace eq "slr0"} { jcc_b_pblock 30 }')
    assert card < bp < t.index('puts "JCCARD_A450_SPLIT off"')
    assert re.search(r'puts "JCCARD_A450_SPLIT off"\\s*\\n(?:[^\\n]*\\n){1}\\s*if \\{\\$bplace ne "slr1"\\} \\{ error', t)
    ex = t.index("place_design -directive ExtraTimingOpt")
    assert ex < t.index("jcc_b_placed", ex) < t.index("route_design -directive AggressiveExplore", ex)
    assert t.index("jcc_a450_placed", ex) < t.index("jcc_b_placed", ex)
''')
print("EDIT_T6_TESTS OK")
```

```bash
python3 $BL/edit_t6_tests.py
python3 -m pytest -q -p no:asyncio hw/jc/card/test_jccard_levers.py hw/jc/card/test_jccard_bplace.py hw/jc/card/test_run_card.py | tail -1
```
Expected (MEASURED, plan scratch): `105 passed`. Teeth, by hand once each (not run in planning): in `jcc_b_walk`, delete ` && [lsearch -exact -integer $tile_cols $x] < 0` from the DOWNWARD loop's condition (the walk then runs into the tile columns): `test_ajob1d_floorplan_gives_column_7_only` must fail; restore. In `jccard_param_check`, drop the `[lindex $uniq 0] ne $want` clause: `test_ajob1d_recur_lanes_is_not_16` must fail; restore.

- [ ] **Step 5: Commit**

```bash
git add hw/jc/card/jccard_bplace.tcl hw/jc/card/build_card.tcl hw/jc/card/jccard_levers.tcl hw/jc/card/run_card.sh \
        hw/jc/card/test_jccard_levers.py hw/jc/card/test_jccard_bplace.py hw/jc/card/test_run_card.py \
        hw/jc/card/testdata/vds_jccard_ajob1d_b.txt
git commit -m "jc card: B's levers read from the BD stamp and checked as bound (NWIDE, every RECUR_LANES); run_card --b-place slr0: pb_b_slr0 from the A pblocks, JCCARD_B_PLACED"
```

---

### Task 7: `gdn_eng_pkg` and `gdn_y_emit` writing by head (`HEAD_ADDR`, `in_head`)

**Files:**
- Create: `rtl/gdn_eng_pkg.vhd`, `sim/tb_gdn_y_emit_hperm.vhd`; scratch helpers `$BL/edit_deps.py`, `$BL/deps_check.sh` (Tasks 13 and 14 reuse them)
- Modify: `rtl/gdn_y_emit.vhd` (line 2 is prose, hand-written; anchors counted once at HEAD `c6455e93`, a file Tasks 1 to 6 do not touch); `sim/mutants/b_lanes16.json`, `b_lanes16_attr.json`, `b_nwide27.json`, `b_nwide27_attr.json` and `sim/bphase27.sh` (`gdn_eng_pkg` joins their analysis closures, P2); `sim/elab_check_run.sh` (row `y_ha`, P7)

**Interfaces:**
- Produces: package `gdn_eng_pkg` with `type nat_arr is array (natural range <>) of natural`, `type s8_arr is array (natural range <>) of signed(7 downto 0)`, `function eng_nx(nb : positive) return positive` (max(nb-1, 1)), `function head_of(n : natural; nb, vh : positive) return natural` ((n mod nb)*(vh/nb) + n/nb). `gdn_y_emit` generic `HEAD_ADDR : boolean := false`, port `in_head : in integer range 0 to HEADS-1 := 0` (sampled with every element; with `HEAD_ADDR` the element lands at `in_head*DIM + j`, j counted within the head, and its exponent at `ep(bank, in_head)`). Gate row `sim:tb_gdn_y_emit_hperm`, success line `tb_gdn_y_emit_hperm: PASS,`. Elaboration row `y_ha` (`gdn_y_emit` with `HEAD_ADDR=true`, run in Task 17). `rtl/gdn_eng_pkg.vhd` in the four rev 1 mutant tables' `deps` and in `sim/bphase27.sh`'s SRCS, after `rtl/util_pkg.vhd`.

Why first: it is value-preserving by default (no existing user binds `HEAD_ADDR`) and every later H task depends on the package and on y landing in head order (spec 2.3 "Output order", ruling R21).

- [ ] **Step 1: The failing test.** Save `sim/tb_gdn_y_emit_hperm.vhd`:

```vhdl
-- sim/tb_gdn_y_emit_hperm.vhd -- gdn_y_emit with HEAD_ADDR: heads offered in the shared emit
-- chain's round-robin order (rtl/gdn_eng_pkg.vhd head_of, NB_ENG 3) must stream out exactly
-- what the same heads give when offered in head order (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 7, spec 2.3, ruling R21).
--   ref : HEAD_ADDR false, heads in order 0..H-1                (today's use)
--   dut : HEAD_ADDR true,  heads in order head_of(n), in_head    (lever H)
--   ctl : HEAD_ADDR false, heads in order head_of(n)             (must DIFFER: the bench's own
--         teeth, proving the permutation is not an identity at this shape)
-- Three blocks so both banks are written twice; every head of a block has its own exponent,
-- so the running minimum and the amax fold are exercised across the permutation.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;
use work.gdn_eng_pkg.all;

entity tb_gdn_y_emit_hperm is
  generic(HEADS : positive := 6; DIM : positive := 8; NB : positive := 3; BLOCKS : positive := 3);
end entity;

architecture sim of tb_gdn_y_emit_hperm is
  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal running : boolean := true;
  type drv_t is record
    v, hf : std_logic;
    o, z : signed(15 downto 0);
    e : signed(7 downto 0);
    h : integer range 0 to HEADS-1;
  end record;
  constant IDLE : drv_t := ('0', '0', (others => '0'), (others => '0'), (others => '0'), 0);
  type drv_arr is array (0 to 2) of drv_t;
  signal d : drv_arr := (others => IDLE);
  type sl3 is array (0 to 2) of std_logic;
  signal rdy, ov, ol, dn : sl3;
  type m3 is array (0 to 2) of signed(15 downto 0);
  signal om : m3;
  type e3 is array (0 to 2) of signed(7 downto 0);
  signal ye : e3;
  type flag_t is array (0 to 2) of boolean;
  -- element value: a function of (block, head, j) only, so every order offers the same data
  function vo(b, h, j : integer) return signed is
  begin return to_signed(((b*977 + h*131 + j*17) mod 2001) - 1000, 16); end function;
  function vz(b, h, j : integer) return signed is
  begin return to_signed(((b*389 + h*53 + j*29) mod 1501) - 750, 16); end function;
  function ve(b, h : integer) return signed is
  begin return to_signed(((b*7 + h*5) mod 11) - 5, 8); end function;
begin
  clk <= not clk after 0.5 ns when running else '0';

  g : for u in 0 to 2 generate
    du : entity work.gdn_y_emit
      generic map(HEADS => HEADS, DIM => DIM, HEAD_ADDR => (u = 1))
      port map(clk => clk, rst => rst, in_valid => d(u).v, in_ready => rdy(u),
               in_hfirst => d(u).hf, in_o => d(u).o, in_z => d(u).z, in_e => d(u).e,
               in_head => d(u).h, o_valid => ov(u), o_mant => om(u), o_last => ol(u),
               y_exp => ye(u), done => dn(u), o_sat => open);

    drv : process
      variable hh : integer;
      variable hf : std_logic;
    begin
      wait until rising_edge(clk) and rst = '0';
      for b in 0 to BLOCKS-1 loop
        for n in 0 to HEADS-1 loop
          if u = 0 then hh := n; else hh := head_of(n, NB, HEADS); end if;
          for j in 0 to DIM-1 loop
            if j = 0 then hf := '1'; else hf := '0'; end if;
            d(u) <= ('1', hf, vo(b, hh, j), vz(b, hh, j), ve(b, hh), hh);
            loop
              wait until rising_edge(clk);
              exit when rdy(u) = '1';
            end loop;
          end loop;
        end loop;
      end loop;
      d(u) <= IDLE;
      wait;
    end process;
  end generate;

  rst <= '0' after 5 ns;

  chk : process
    type buf_t is array (0 to BLOCKS*HEADS*DIM-1) of signed(15 downto 0);
    variable b0, b1, b2 : buf_t;
    variable n0, n1, n2, ndiff, first_diff : integer := 0;
    variable x0, x1 : signed(7 downto 0);
    variable ok : boolean := true;
  begin
    first_diff := -1;
    while n0 < BLOCKS*HEADS*DIM or n1 < BLOCKS*HEADS*DIM or n2 < BLOCKS*HEADS*DIM loop
      wait until rising_edge(clk);
      if ov(0) = '1' then b0(n0) := om(0); n0 := n0 + 1; end if;
      if ov(1) = '1' then b1(n1) := om(1); n1 := n1 + 1; end if;
      if ov(2) = '1' then b2(n2) := om(2); n2 := n2 + 1; end if;
      if dn(0) = '1' then x0 := ye(0); end if;
      if dn(1) = '1' then
        x1 := ye(1);
        if x1 /= x0 then
          report "tb_gdn_y_emit_hperm: y_exp " & integer'image(to_integer(x1)) & " /= "
               & integer'image(to_integer(x0)) severity error;
          ok := false;
        end if;
      end if;
      exit when now > 1 ms;
    end loop;
    for i in 0 to BLOCKS*HEADS*DIM-1 loop
      if b1(i) /= b0(i) then
        report "tb_gdn_y_emit_hperm: HEAD_ADDR y(" & integer'image(i) & ") = "
             & integer'image(to_integer(b1(i))) & ", in-order "
             & integer'image(to_integer(b0(i))) severity error;
        ok := false;
      end if;
      if b2(i) /= b0(i) then
        ndiff := ndiff + 1;
        if first_diff < 0 then first_diff := i; end if;
      end if;
    end loop;
    assert ndiff > 0
      report "tb_gdn_y_emit_hperm: the arrival-order control equals the reference, so the "
           & "permutation is an identity at this shape and the bench has no teeth" severity failure;
    assert ok report "tb_gdn_y_emit_hperm: FAIL" severity failure;
    report "tb_gdn_y_emit_hperm: PASS, " & integer'image(n1) & " elements equal in head order; "
         & "arrival-order control differs in " & integer'image(ndiff) & " (first at "
         & integer'image(first_diff) & ")";
    running <= false;
    wait;
  end process;
end architecture;
```

- [ ] **Step 2: Run it to see it fail.** `REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t7a bash sim/regress.sh --only tb_gdn_y_emit_hperm --keep --jobs 1 | grep -E '^(PASS|FAIL|ERROR|TIMEOUT) |^ OVERALL'`. Expected: `ERROR      sim:tb_gdn_y_emit_hperm ... ghdl -a failed on sim/tb_gdn_y_emit_hperm.vhd` (no `gdn_eng_pkg`, no `HEAD_ADDR`; a build failure's per-row label is `ERROR`, MEASURED in planning on Task 9's rows), `OVERALL PASS 0 FAIL 0 ... BUILD-ERROR 1`.

- [ ] **Step 3: The package.** Save `rtl/gdn_eng_pkg.vhd`:

```vhdl
-- rtl/gdn_eng_pkg.vhd -- subsystem B's head engines (lever H, plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 7, spec 2.3).
--   eng_nx   the width of the ports added for engines 1..NB_ENG-1 (ruling R22): never zero,
--            so no null-range port reaches Vivado; at NB_ENG 1 the one slot is unused.
--   head_of  the n-th value head the SHARED emit chain serves, and the order every z producer
--            must present z in (ruling R20): a fixed round robin over the engines, engine e
--            owning the contiguous heads e*G .. e*G+G-1, G = vh/nb.  At nb = 1 it is n.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;
package gdn_eng_pkg is
  type nat_arr is array (natural range <>) of natural;
  type s8_arr  is array (natural range <>) of signed(7 downto 0);
  function eng_nx(nb : positive) return positive;
  function head_of(n : natural; nb, vh : positive) return natural;
end package;

package body gdn_eng_pkg is
  function eng_nx(nb : positive) return positive is
  begin
    if nb > 1 then return nb - 1; else return 1; end if;
  end function;
  function head_of(n : natural; nb, vh : positive) return natural is
  begin
    return (n mod nb) * (vh / nb) + n / nb;
  end function;
end package body;
```

- [ ] **Step 4: `gdn_y_emit`.** Save as `$BL/edit_t7.py` and run it (`python3 $BL/edit_t7.py`, expect `EDIT_T7 OK`):

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 7: gdn_y_emit writes an element at its HEAD's address
under HEAD_ADDR (default false: today's arrival-order address).  Anchors counted once at
c6455e93.  Run from the repo root."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("rtl/gdn_y_emit.vhd", [
    ("generic", "    DIM   : positive := 128    -- head_v_dim\n",
     "    DIM   : positive := 128;   -- head_v_dim\n"
     "    -- HEAD_ADDR (plan 2026-11-23-b-lanes-nwide Task 7, lever H): store each element at\n"
     "    -- its HEAD's address, in_head*DIM + j, and its exponent at ep(bank, in_head), so heads\n"
     "    -- may arrive in any order (the shared emit chain serves three engines round robin)\n"
     "    -- and still stream out in head order.  FALSE keeps today's arrival-order address for\n"
     "    -- every existing user.  The running minimum keeps its arrival-count reset (w_h = 0):\n"
     "    -- min and max commute, so the fold does not depend on the order.\n"
     "    HEAD_ADDR : boolean := false\n"),
    ("port", "    in_e      : in signed(7 downto 0);\n",
     "    in_e      : in signed(7 downto 0);\n"
     "    -- the element's value head, HEAD_ADDR only; held for the head's DIM elements\n"
     "    in_head   : in integer range 0 to HEADS-1 := 0;\n"),
    ("addr", "          a_addr <= wb*NTOT + w_addr;\n",
     "          if HEAD_ADDR then\n"
     "            a_addr <= wb*NTOT + in_head*DIM + w_j;\n"
     "          else\n"
     "            a_addr <= wb*NTOT + w_addr;\n"
     "          end if;\n"),
    ("ep", "            ep(wb*HEADS + w_h) <= in_e;\n",
     "            if HEAD_ADDR then\n"
     "              ep(wb*HEADS + in_head) <= in_e;\n"
     "            else\n"
     "              ep(wb*HEADS + w_h) <= in_e;\n"
     "            end if;\n"),
])
print("EDIT_T7 OK")
```

Then add, directly before the line `  process(clk)` that opens the main process (it is the only `  process(clk)\n` in the file at HEAD; count it first with `grep -c '^  process(clk)$' rtl/gdn_y_emit.vhd`, expect `1`), this simulation guard, so a head offered twice in one block fails loudly instead of overwriting:

```vhdl
  -- HEAD_ADDR: every head exactly once per block (simulation only; a repeat would overwrite a
  -- head and leave another unwritten, and the stream would still look complete)
  hchk : if HEAD_ADDR generate
    process(clk)
      type seen_t is array (0 to 1, 0 to HEADS-1) of boolean;
      variable seen : seen_t := (others => (others => false));
    begin
      if rising_edge(clk) then
        if rst = '1' then
          seen := (others => (others => false));
        elsif in_valid = '1' and pending(wb) = '0' and in_hfirst = '1' then
          assert not seen(wb, in_head)
            report "gdn_y_emit: head " & integer'image(in_head) & " offered twice in one block"
            severity failure;
          seen(wb, in_head) := true;
          if w_addr + DIM >= NTOT then        -- the bank's last head: re-arm it
            for h in 0 to HEADS-1 loop seen(wb, h) := false; end loop;
          end if;
        end if;
      end if;
    end process;
  end generate;
```

- [ ] **Step 5: Run the new row and the existing `gdn_y_emit` and emit-chain rows.**

```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t7b bash sim/regress.sh --only gdn_y_emit --keep --jobs 1 > $BL/rg_t7b.out 2>&1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t7c bash sim/regress.sh --only gdn_emit_chain --keep --jobs 1 > $BL/rg_t7c.out 2>&1
grep -hE '^(PASS|FAIL|ERROR|TIMEOUT) |^ OVERALL' $BL/rg_t7b.out $BL/rg_t7c.out
grep -ho 'tb_gdn_y_emit_hperm: PASS, .*' /mnt/storage/fk33_builds/scratch/blanes/rg_t7b/*/log
```
Expected: `PASS sim:tb_gdn_y_emit_hperm` and `PASS sim:tb_gdn_y_emit` (unchanged: it binds no `HEAD_ADDR`), every `gdn_emit_chain` row PASS as at HEAD; `tb_gdn_y_emit_hperm: PASS, 144 elements equal in head order; arrival-order control differs in <n>` with n > 0. Teeth by hand once: in a copy of the edit, make the `HEAD_ADDR` address `wb*NTOT + w_addr` (the arrival slot); the row must FAIL with `HEAD_ADDR y(...)` lines; restore.

- [ ] **Step 5b: The new source joins the closures that will need it (P2), and `HEAD_ADDR`'s elaboration row (P7).** From Task 8 on, `gdn_emit_chain` (and from Task 10 `gdn_state_store`) use `gdn_eng_pkg`, so the rev 1 mutant tables and `sim/bphase27.sh` would stop analysing (MEASURED in planning on the Tasks 1 to 8 tree: `DEPS_ANALYSE_FAIL b_lanes16 rtl/gdn_emit_chain.vhd`, the same for `b_lanes16_attr` and `bphase27.sh`). And `HEAD_ADDR`'s true arm is mapped nowhere in `rtl/` until Task 8, so without a row the gate's `elabrows` row is red at this task's boundary (MEASURED in planning: `ELABROWS: 1 boolean arm(s) ... HEAD_ADDR ... true on gdn_y_emit`). Save as `$BL/edit_deps.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide (pre-flight ruling P2): a new source joins the analysis
closures that will need it, in the task that adds it.
    python3 $BL/edit_deps.py <new source> <after this dep>
inserts <new source> after <after this dep> in sim/mutants/b_lanes16*.json and
b_nwide27*.json (`deps`) and in sim/bphase27.sh's SRCS.  A file that already lists it is
left alone.  Run from the repo root.  Used by Tasks 7, 13 and 14."""
import json
import sys

new, after = sys.argv[1], sys.argv[2]
for t in ("b_lanes16", "b_lanes16_attr", "b_nwide27", "b_nwide27_attr"):
    p = "sim/mutants/%s.json" % t
    cfg = json.load(open(p))
    d = cfg["deps"]
    if new not in d:
        if d.count(after) != 1:
            sys.exit("ANCHOR %s in %s deps x%d" % (after, p, d.count(after)))
        d.insert(d.index(after) + 1, new)
        with open(p, "w") as f:
            json.dump(cfg, f, indent=1)
            f.write("\n")
p = "sim/bphase27.sh"
s = open(p).read()
i = s.index('SRCS="')
j = s.index('"', i + 6)
srcs = s[i:j]
if new not in srcs.split():
    if srcs.count(after) != 1:
        sys.exit("ANCHOR %s in %s SRCS x%d" % (after, p, srcs.count(after)))
    k = srcs.find(after) + len(after)
    s = s[:i] + srcs[:k] + " " + new + srcs[k:] + s[j:]
    open(p, "w").write(s)
print("EDIT_DEPS OK %s after %s" % (new, after))
```

and as `$BL/deps_check.sh`:

```bash
#!/usr/bin/env bash
# Plan 2026-11-23-b-lanes-nwide (P2): analyse each named mutant table's `deps`, in order, and
# sim/bphase27.sh's SRCS, each into a fresh work directory under <scratch>.  Prints
# DEPS_ANALYSE_OK <name> or DEPS_ANALYSE_FAIL <name> <first file that failed>.
#   bash $BL/deps_check.sh <scratch dir, new per run> <table.json>...
W=${1:?usage: deps_check.sh <scratch dir> <table.json>...}; shift
mkdir -p "$W" || exit 2
for t in "$@"; do
  n=$(basename "$t" .json); mkdir -p "$W/$n"; bad=""
  for f in $(python3 -c "import json,sys; print(' '.join(json.load(open(sys.argv[1]))['deps']))" "$t"); do
    ghdl -a --std=08 -frelaxed --workdir="$W/$n" "$f" > "$W/$n.log" 2>&1 || { bad=$f; break; }
  done
  if [ -z "$bad" ]; then echo "DEPS_ANALYSE_OK $n"; else echo "DEPS_ANALYSE_FAIL $n $bad"; fi
done
mkdir -p "$W/bphase27"; bad=""
for f in $(sed -n '/^SRCS="/,/"$/p' sim/bphase27.sh | tr -d '"' | sed 's/^SRCS=//'); do
  ghdl -a --std=08 -frelaxed --workdir="$W/bphase27" "$f" > "$W/bphase27.log" 2>&1 || { bad=$f; break; }
done
if [ -z "$bad" ]; then echo "DEPS_ANALYSE_OK bphase27.sh"; else echo "DEPS_ANALYSE_FAIL bphase27.sh $bad"; fi
```

and as `$BL/edit_elab7.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 7 (P7): elaboration row y_ha, gdn_y_emit with
HEAD_ADDR true (the arm nothing in rtl/ maps until Task 8).  Inserted BEFORE s_nw27 in all
three places, so Task 10's anchors (s_nw27's lines and the ROWS tail) still match once."""
import sys

P = "sim/elab_check_run.sh"
s = open(P).read()
for old, new in [
    ("    s_nw27) echo gdn_state_store;;\n",
     "    y_ha) echo gdn_y_emit;;\n    s_nw27) echo gdn_state_store;;\n"),
    ('    s_nw27)   echo "',
     '    y_ha)     echo "HEADS=48 DIM=128 HEAD_ADDR=true";;\n    s_nw27)   echo "'),
    ("a_xw_untiled d_aio d_blv", "a_xw_untiled y_ha d_aio d_blv"),
]:
    if s.count(old) != 1:
        sys.exit("ANCHOR %r matched %d" % (old[:50], s.count(old)))
    s = s.replace(old, new)
open(P, "w").write(s)
print("EDIT_ELAB7 OK")
```

```bash
python3 $BL/edit_deps.py rtl/gdn_eng_pkg.vhd rtl/util_pkg.vhd
bash $BL/deps_check.sh /mnt/storage/fk33_builds/scratch/blanes/deps_t7 sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json \
  sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json
bash -n sim/bphase27.sh && echo BPHASE_SYNTAX_OK
python3 $BL/edit_elab7.py
bash -n sim/elab_check_run.sh && echo ELAB_SYNTAX_OK
python3 sim/check_elab_rows.py | tail -1
```
Expected (MEASURED in planning, on the Tasks 1 to 8 tree for the deps and on a Task 7 tree for the row): `EDIT_DEPS OK rtl/gdn_eng_pkg.vhd after rtl/util_pkg.vhd`; five `DEPS_ANALYSE_OK` (the four tables and `bphase27.sh`); `BPHASE_SYNTAX_OK`; `EDIT_ELAB7 OK`; `ELAB_SYNTAX_OK`; `ELABROWS PASS: 53 boolean generic names, 29 with an arm no synthesiser has been given, all accounted for (9 elaboration rows, 2 OOC-covered, 13 exempt, 5 ...)`. From Task 8 on `HEAD_ADDR => true` is a literal in `rtl/gdn_emit_chain.vhd`, both arms are seen, and the line reads `28 ... (8 elaboration rows ...)` again (MEASURED on the Tasks 1 to 8 tree). The row itself runs in Task 17.

- [ ] **Step 6: Commit**

```bash
git add rtl/gdn_eng_pkg.vhd rtl/gdn_y_emit.vhd sim/tb_gdn_y_emit_hperm.vhd sim/elab_check_run.sh sim/bphase27.sh \
        sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json
git commit -m "B lever H: gdn_eng_pkg (head_of, eng_nx); gdn_y_emit HEAD_ADDR/in_head writes y by head (default off), tb_gdn_y_emit_hperm; the package in the rev 1 closures, elab row y_ha"
```

---

### Task 8: `gdn_emit_chain` with `NB_ENG` per-engine head emitters and `EMIT_PAD`

**Files:**
- Modify: `rtl/gdn_emit_chain.vhd` (hand-written; anchors counted once at `c6455e93`)

**Interfaces:**
- Consumes: Task 7's `gdn_eng_pkg`, `gdn_y_emit` `HEAD_ADDR`/`in_head`.
- Produces: generics `NB_ENG : positive := 1`, `EMIT_PAD : natural := 0`; ports `colx_valid : in std_logic_vector(eng_nx(NB_ENG)-1 downto 0) := (others => '0')`, `colx_acc : in std_logic_vector(eng_nx(NB_ENG)*40-1 downto 0) := (others => '0')`, `colx_e_o : in std_logic_vector(eng_nx(NB_ENG)*8-1 downto 0) := (others => '0')`, `colx_ready : out std_logic_vector(eng_nx(NB_ENG)-1 downto 0)`. Engine 0 keeps `col_*`; engine k+1 is slot k of `colx_*`. The chain serves heads in the order `head_of(n, NB_ENG, HEADS)`, n = 0..HEADS-1, so `z` must be offered in that order (R20).

At NB_ENG 1 and EMIT_PAD 0 the chain is cycle-for-cycle today's: one `gdn_head_emit`, `head_of(n,1,H) = n` on `in_head`, and S_PAD never entered. The existing `gdn_emit_chain` rows are that proof (Step 3).

- [ ] **Step 1: Save as `$BL/edit_t8.py`, run it (`EDIT_T8 OK`):**

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 8: gdn_emit_chain serves NB_ENG engines' head emitters
in a fixed round robin (head_of), drives gdn_y_emit by head (HEAD_ADDR), and can pad each
head's service by EMIT_PAD idle cycles (the deadline bisection's knob, Task 11).  Anchors
counted once at c6455e93.  Run from the repo root after Task 7."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


P = "rtl/gdn_emit_chain.vhd"
edit(P, [
    ("use", "library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;\n\nentity gdn_emit_chain is\n",
     "library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;\n"
     "use work.gdn_eng_pkg.all;\n\nentity gdn_emit_chain is\n"),
    ("generics", "    STRICT_PRODUCER : boolean := false\n  );\n",
     "    STRICT_PRODUCER : boolean := false;\n"
     "    -- LEVER H (plan 2026-11-23-b-lanes-nwide Task 8, spec 2.3): NB_ENG recurrence engines,\n"
     "    -- each with its own gdn_head_emit, share ONE norm/gate/serialise chain, which serves\n"
     "    -- their folded heads in the fixed order head_of(n) (rtl/gdn_eng_pkg.vhd) and writes\n"
     "    -- y by head.  z must be offered in the same order.  1: today's chain.\n"
     "    NB_ENG   : positive := 1;\n"
     "    -- Idle cycles added to every head's service after its serialisation (Task 11's\n"
     "    -- deadline bisection, ruling R35).  0 is the shipping configuration.\n"
     "    EMIT_PAD : natural  := 0\n  );\n"),
    ("ports", "    col_ready : out std_logic;\n",
     "    col_ready : out std_logic;\n"
     "    -- engines 1..NB_ENG-1 (slot k is engine k+1), same contract as col_*\n"
     "    colx_valid : in  std_logic_vector(eng_nx(NB_ENG)-1 downto 0) := (others => '0');\n"
     "    colx_acc   : in  std_logic_vector(eng_nx(NB_ENG)*40-1 downto 0) := (others => '0');\n"
     "    colx_e_o   : in  std_logic_vector(eng_nx(NB_ENG)*8-1 downto 0) := (others => '0');\n"
     "    colx_ready : out std_logic_vector(eng_nx(NB_ENG)-1 downto 0);\n"),
    ("he sigs", "  signal he_ready  : std_logic;\n  signal he_done   : std_logic;\n"
                "  signal he_mant   : std_logic_vector(DIM*16-1 downto 0);\n"
                "  signal he_e_head : signed(7 downto 0);\n  signal he_sat    : std_logic;\n"
                "  signal he_ack    : std_logic := '0';\n",
     "  type mant_arr is array (0 to NB_ENG-1) of std_logic_vector(DIM*16-1 downto 0);\n"
     "  signal he_ready_v, he_done_v, he_sat_v : std_logic_vector(NB_ENG-1 downto 0);\n"
     "  signal he_ack_v  : std_logic_vector(NB_ENG-1 downto 0) := (others => '0');\n"
     "  signal he_mant_v : mant_arr;\n"
     "  signal he_e_v    : s8_arr(0 to NB_ENG-1);\n"
     "  -- the engine whose head is being served, held from pickup to the end of S_SER\n"
     "  signal eng_q     : integer range 0 to NB_ENG-1 := 0;\n"
     "  signal he_done   : std_logic;\n"
     "  signal he_mant   : std_logic_vector(DIM*16-1 downto 0);\n"
     "  signal he_e_head : signed(7 downto 0);\n"
     "  signal he_sat    : std_logic;\n"
     "  signal he_ack    : std_logic := '0';\n"
     "  signal ye_head   : integer range 0 to HEADS-1 := 0;\n"
     "  signal padc      : integer range 0 to EMIT_PAD := 0;\n"
     "  constant bad_nb_eng_not_divisor : natural := 0 - (HEADS mod NB_ENG);\n"),
    ("states", "  type state_t is (S_IDLE, S_GATE, S_RMS, S_SER, S_WAITBLK);\n",
     "  type state_t is (S_IDLE, S_GATE, S_RMS, S_SER, S_PAD, S_WAITBLK);\n"),
    ("col_ready", "  col_ready <= he_ready;\n",
     "  -- the served engine's result, the only one rmsnorm and the gate read\n"
     "  he_done   <= he_done_v(eng_q) when NB_ENG > 1 else he_done_v(0);\n"
     "  he_mant   <= he_mant_v(eng_q);\n"
     "  he_e_head <= he_e_v(eng_q);\n"
     "  he_sat    <= '0' when he_sat_v = (he_sat_v'range => '0') else '1';\n"
     "  col_ready <= he_ready_v(0);\n"
     "  gxr : for k in 0 to NB_ENG-2 generate\n"
     "    colx_ready(k) <= he_ready_v(k+1);\n"
     "  end generate;\n"
     "  gxz : if NB_ENG = 1 generate\n"
     "    colx_ready <= (others => '1');\n"
     "  end generate;\n"),
])
s = open(P).read()
old_head = s[s.index("  u_head : entity work.gdn_head_emit\n"):]
old_head = old_head[:old_head.index("o_sat => he_sat );\n") + len("o_sat => he_sat );\n")]
if s.count(old_head) != 1:
    sys.exit("ANCHOR u_head block matched %d times" % s.count(old_head))
new_head = '''  -- one head emitter per engine (lever H); engine 0 on col_*, engine k+1 on slot k of colx_*
  geh : for e in 0 to NB_ENG-1 generate
    signal iv : std_logic;
    signal ia : signed(39 downto 0);
    signal ie : signed(7 downto 0);
  begin
    g0 : if e = 0 generate
      iv <= col_valid; ia <= col_acc; ie <= col_e_o;
    end generate;
    gx : if e > 0 generate
      iv <= colx_valid(e-1);
      ia <= signed(colx_acc(e*40-1 downto (e-1)*40));
      ie <= signed(colx_e_o(e*8-1 downto (e-1)*8));
    end generate;
    he_ack_v(e) <= he_ack when eng_q = e else '0';
    u_head : entity work.gdn_head_emit
      generic map ( DIM => DIM )
      port map ( clk => clk, rst => rst,
                 in_valid => iv, in_acc => ia, in_e_o => ie,
                 in_ready => he_ready_v(e), o_ack => he_ack_v(e),
                 done => he_done_v(e), o_mant => he_mant_v(e), o_e_head => he_e_v(e),
                 o_sat => he_sat_v(e) );
    strict_x : process(clk)
    begin
      if rising_edge(clk) and rst = '0' and STRICT_PRODUCER then
        assert not (iv = '1' and he_ready_v(e) = '0')
          report "gdn_emit_chain: engine " & integer'image(e) & " offered a column that was "
               & "refused while STRICT_PRODUCER is set: it is LOST (lever H deadline)"
          severity failure;
      end if;
    end process;
  end generate;
'''
s = s.replace(old_head, new_head)
open(P, "w").write(s)

edit(P, [
    ("y in_head", "               in_o => ye_o, in_z => ye_z, in_e => ye_e,\n",
     "               in_o => ye_o, in_z => ye_z, in_e => ye_e, in_head => ye_head,\n"),
    ("y head_addr", "  u_y : entity work.gdn_y_emit\n    generic map ( HEADS => HEADS, DIM => DIM )\n",
     "  u_y : entity work.gdn_y_emit\n"
     "    generic map ( HEADS => HEADS, DIM => DIM, HEAD_ADDR => true )\n"),
    ("pickup", "            if he_done = '1' and z_have = '1' then\n",
     "            if he_done = '1' and z_have = '1' then\n"
     "              -- the head this pickup serves: the fixed round robin (R20); eng_q already\n"
     "              -- names its engine (set when the previous head finished)\n"
     "              ye_head <= head_of(head, NB_ENG, HEADS);\n"),
    ("ser end", "                ye_valid  <= '0';\n                ye_hfirst <= '0';\n                consuming <= '0';\n",
     "                ye_valid  <= '0';\n                ye_hfirst <= '0';\n                consuming <= '0';\n"
     "                padc      <= EMIT_PAD;\n"),
])
# the head advance: S_SER's tail goes through S_PAD when EMIT_PAD > 0, and eng_q follows head
s = open(P).read()
old_adv = '''                if head = HEADS-1 then
                  head  <= 0;
                  state <= S_WAITBLK;
                else
                  head  <= head + 1;
                  state <= S_IDLE;
                end if;
'''
new_adv = '''                if head = HEADS-1 then
                  head  <= 0;
                  eng_q <= 0;
                else
                  head  <= head + 1;
                  eng_q <= (head + 1) mod NB_ENG;
                end if;
                if EMIT_PAD > 0 then
                  state <= S_PAD;
                elsif head = HEADS-1 then
                  state <= S_WAITBLK;
                else
                  state <= S_IDLE;
                end if;
              end if;
            end if;

          -- EMIT_PAD idle cycles after each head (Task 11's deadline knob).  The two
          -- `end if;` that closed S_SER's branches now close these two ifs.
          when S_PAD =>
            if padc > 1 then
              padc <= padc - 1;
            else
              if head = 0 then
                state <= S_WAITBLK;
              else
                state <= S_IDLE;
'''
if s.count(old_adv) != 1:
    sys.exit("ANCHOR head advance matched %d times" % s.count(old_adv))
s = s.replace(old_adv, new_adv)
open(P, "w").write(s)
print("EDIT_T8 OK")
```

Check the result reads as intended: the replacement closes `S_SER`'s two branches itself (the `end if;` pair above `when S_PAD`), and the file's original pair that followed now closes `S_PAD`'s nested `if padc > 1 ... else if head = 0 ... end if; end if;`. Read the edited `S_SER`/`S_PAD` region before Step 2; `ghdl -a` in Step 2 refuses any imbalance. The rest of the reset branch needs `eng_q <= 0;`: add it after `he_ack <= '0';` in the `rst = '1'` branch by hand (anchor `        he_ack <= '0';\n        consuming <= '0'; consume_cyc <= 0;\n`, count 1 at HEAD).

- [ ] **Step 2: The existing chain rows are the NB_ENG 1 proof.**

```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t8 bash sim/regress.sh --only gdn_emit_chain --keep --jobs 1 > $BL/rg_t8.out 2>&1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t8b bash sim/regress.sh --only tb_gdn_block --keep --jobs 1 > $BL/rg_t8b.out 2>&1
grep -hE '^(PASS|FAIL|ERROR|TIMEOUT) |^ OVERALL' $BL/rg_t8.out $BL/rg_t8b.out
bash $BL/deps_check.sh /mnt/storage/fk33_builds/scratch/blanes/deps_t8 sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json \
  sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json
```
Expected: five `DEPS_ANALYSE_OK` (the chain now uses `gdn_eng_pkg`, which Task 7 put in every closure; MEASURED in planning on the Tasks 1 to 8 tree); every row PASS exactly as at HEAD (the `tb_gdn_block*` substring takes the skew bench, the block vector rows of Task 2 and `tb_gdn_block_vec` itself), `OVERALL ... FAIL 0` twice. These rows bind none of the new generics, so they exercise NB_ENG 1, EMIT_PAD 0 and `HEAD_ADDR` true with `in_head` = arrival count: bit-exact means R21's equivalence holds. Also run `bash sim/mutate_gdn_emit_chain.sh` if its table names lines this task changed (`grep -c 'he_ready\|u_head' sim/mutate_gdn_emit_chain.sh`): a mutation whose `old` text no longer exists must be re-pointed at the new text, recorded in the commit message, never dropped.

- [ ] **Step 3: Commit**

```bash
git add rtl/gdn_emit_chain.vhd
git commit -m "B lever H: gdn_emit_chain NB_ENG per-engine head emitters served round robin (head_of), y by head, EMIT_PAD; NB_ENG 1 unchanged"
```

---

### Task 9: `gdn_block` with `NB_ENG` engines, value rows at NB_ENG 3 and 1

**Files:**
- Modify: `rtl/gdn_block.vhd` (hand-written; anchors counted once at `c6455e93`), `sim/tb_gdn_block_vec.vhd` (after Task 2; anchors counted once in `replay3`), `sim/regress.sh` (after Task 3; anchors counted once in `replay3`)
- Create: `sim/tb_gdn_block_vec_h3.vhd`, `sim/tb_gdn_block_vec_h3c.vhd`, `ref/gdn_block_vec_h6.c`

**Interfaces:**
- Consumes: Tasks 7 and 8.
- Produces: `gdn_block` generics `NB_ENG : positive := 1`, `EMIT_PAD : natural := 0`; ports (R22) `stx_ren`, `stx_rhead`, `stx_rcol`, `stx_rgrp`, `stx_rdata` (in, default zeros), `stx_wen`, `stx_whead`, `stx_wcol`, `stx_wgrp`, `stx_wdata`, `sex_rhead`, `sex_rcol`, `sex_rdata` (in, default zeros), `sex_wen`, `sex_whead`, `sex_wcol`, `sex_wdata`, slot k = engine k+1, heads GLOBAL; the read contracts are engine 0's (state: one cycle; exponents: combinational). Elaboration refusals `bad_nb_eng_not_divisor`, `bad_eng_group_not_key_multiple` (R19). `tb_gdn_block_vec` generics `NB_ENG`, `EMIT_PAD`; gate rows `sim:tb_gdn_block_vec_h3`, `sim:tb_gdn_block_vec_h3c`; `BPHASE_BLOCK` reports the engine count.

THE DESIGN, read off the file. Engine 0 is today's datapath on today's ports. Engines 1..NB_ENG-1 are copies of `u_recur` (`gdn_recur_pipe`) in a generate. All engines run in LOCKSTEP from ONE sequencer: the sweep loop runs `vh` over 0..G-1 (G = VAL_HEADS/NB_ENG) and engine e works on head e*G + vh, so P_HKQ's one `knb`/`qsb` read (`vh mod KEY_HEADS`, R19) feeds every engine, each engine takes its own `eg_b`/`beta_b` (registers, any index), the same column/group issue goes to every engine's state port, and the write-back and result counters (`wh`, `wc`, `wg`, `rh`, `rc`, `res_cnt`) are shared, checked by an assertion that every engine's `o_valid` and `o_res_valid` equal engine 0's. `vbuf` (distributed RAM, read per column) is split into NB_ENG banks of G*DIM/CONV_LANES beats (the v segment is head-major, so bank e holds exactly engine e's heads), each with its own read. Scalars (P_SCADR..P_SCN) still run once per value head over all VAL_HEADS, before the sweep, unchanged. The emit chain gets `NB_ENG`, `EMIT_PAD` and the engines' columns.

- [ ] **Step 1: The failing rows.** Save `ref/gdn_block_vec_h6.c`:

```c
/* ref/gdn_block_vec_h6.c -- ref/gdn_block_vec.c under the name sim/regress.sh's vector
 * machinery looks up for gdn_block_vec_h6.txt: 2 key heads, 6 value heads, DIM 128 (three
 * groups of two value heads: G = 2 is a multiple of KEY_HEADS, ruling R19), 2 tokens, 2
 * layers.  Plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 9. */
#include "gdn_block_vec.c"
```

and the two wrappers, from one template (Task 2's style) by `$BL/edit_t9a.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 9 (rows): the block oracle at KH 2, VH 6, DIM 128, 16
lanes, with three engines (tb_gdn_block_vec_h3) and with one (tb_gdn_block_vec_h3c), both on
ONE vector file.  Run from the repo root after Task 3 (sim/regress.sh carries Task 2's and
Task 3's lines; anchors counted once in the replay tree of Tasks 1-6)."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


WRAP = """\
-- sim/{ent}.vhd -- subsystem B's block VALUE ORACLE with {what} (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 9, spec 2.3 and 3.2).
-- sim/tb_gdn_block_vec.vhd at KH 2, VH 6, DIM 128, 16 lanes, 2 tokens, against
-- ref/gdn_block_vec.c's vectors (gdn_block_vec_h6.txt, generated from ref/gdn_block_vec_h6.c).
-- The NB_ENG 3 row (tb_gdn_block_vec_h3) and the NB_ENG 1 row (tb_gdn_block_vec_h3c) read the
-- SAME vector file, so both bit-exact is the statement that three engines give the y, final
-- state and state exponents of one.  STRICT_PRODUCER is on (the default): a refused column
-- fails the row (Review Focus 3).  This file pins generics and nothing else.
library ieee;
use ieee.std_logic_1164.all;

entity {ent} is
end entity;

architecture sim of {ent} is
begin
  u : entity work.tb_gdn_block_vec
    generic map(KEY_HEADS => 2, VAL_HEADS => 6, DIM => 128, LAYERS => 2, TOKENS => 2,
                RECUR_LANES => 16, NB_ENG => {nb}, VECFILE => "gdn_block_vec_h6.txt");
end architecture;
"""
open("sim/tb_gdn_block_vec_h3.vhd", "w").write(
    WRAP.format(ent="tb_gdn_block_vec_h3", nb=3, what="three head engines"))
open("sim/tb_gdn_block_vec_h3c.vhd", "w").write(
    WRAP.format(ent="tb_gdn_block_vec_h3c", nb=1, what="one engine, the control"))

edit("sim/regress.sh", [
    ("vecargs", '    gdn_block_vec_d128.txt) echo "2 4 128 2 2 mod" ;;\n',
     '    gdn_block_vec_d128.txt) echo "2 4 128 2 2 mod" ;;\n'
     '    # plan 2026-11-23-b-lanes-nwide Task 9: KH 2, VH 6, DIM 128 (three engines of G = 2)\n'
     '    gdn_block_vec_h6.txt)   echo "2 6 128 2 2 mod" ;;\n'),
    ("tbargs", '    sim:tb_gdn_block_vec_d128|sim:tb_gdn_block_vec_l16) echo "--stop-time=200ms" ;;\n',
     '    sim:tb_gdn_block_vec_d128|sim:tb_gdn_block_vec_l16) echo "--stop-time=200ms" ;;\n'
     '    sim:tb_gdn_block_vec_h3|sim:tb_gdn_block_vec_h3c) echo "--stop-time=200ms" ;;\n'),
    ("slow", '          sim:tb_gdn_block_vec_d128 sim:tb_gdn_block_vec_l16"\n',
     '          sim:tb_gdn_block_vec_d128 sim:tb_gdn_block_vec_l16\n'
     '          sim:tb_gdn_block_vec_h3 sim:tb_gdn_block_vec_h3c"\n'),
])
print("EDIT_T9A OK")
```

Run `python3 $BL/edit_t9a.py`, `head -1 sim/tb_gdn_block_vec_h3.vhd sim/tb_gdn_block_vec_h3c.vhd` and `REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t9a bash sim/regress.sh --only tb_gdn_block_vec_h3 --keep --jobs 1 | grep -E '^(PASS|FAIL|ERROR|TIMEOUT) |^ OVERALL'`. Expected (MEASURED in planning on the Tasks 1 to 8 tree, 2026-11-24, after pre-flight ruling P1): `EDIT_T9A OK`; each wrapper's line 1 is its `-- sim/tb_gdn_block_vec_h3...vhd -- ...` comment (the template opens `"""\`, Task 2's form: the backslash continues the string, so no backslash is written; `"""\\` wrote a literal `\` as line 1 and both rows could never build); both rows `ERROR ... ghdl -a failed on sim/tb_gdn_block_vec_h3*.vhd` with the log line `tb_gdn_block_vec_h3.vhd:19:36: no declaration for "nb_eng"` (the bench has no `NB_ENG` generic yet: the failure is the one intended, not the file's first line), `OVERALL PASS 0 FAIL 0 ... BUILD-ERROR 2`.

- [ ] **Step 2: `gdn_block`.** Save as `$BL/edit_t9.py` and run it (`EDIT_T9 OK`). Every anchor below was counted once at `c6455e93`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 9: gdn_block runs NB_ENG lockstep engines over
contiguous value-head groups (lever H, spec 2.3).  Engine 0 is today's datapath on today's
ports; engines 1..NB_ENG-1 are gdn_recur_pipe copies on the added stx_/sex_ ports (R22).
Run from the repo root after Task 8."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


P = "rtl/gdn_block.vhd"
edit(P, [
    ("use", "library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;\n\nentity gdn_block is\n",
     "library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;\n"
     "use work.gdn_eng_pkg.all;\n\nentity gdn_block is\n"),
    ("generics", "    STRICT_PRODUCER : boolean := true\n  );\n",
     "    STRICT_PRODUCER : boolean := true;\n"
     "    -- LEVER H (plan 2026-11-23-b-lanes-nwide Task 9, spec 2.3): NB_ENG gdn_recur_pipe\n"
     "    -- engines in lockstep, engine e on the contiguous value heads e*G .. e*G+G-1,\n"
     "    -- G = VAL_HEADS/NB_ENG, which must be a multiple of KEY_HEADS so one knb/qsb read\n"
     "    -- feeds every engine (ruling R19).  1: today's block.\n"
     "    NB_ENG   : positive := 1;\n"
     "    EMIT_PAD : natural  := 0    -- gdn_emit_chain's, Task 11's deadline knob\n  );\n"),
    ("ports", "    dbg_col_drop  : out std_logic\n  );\n",
     "    dbg_col_drop  : out std_logic;\n"
     "\n"
     "    -- ---- engines 1..NB_ENG-1 (lever H, ruling R22): slot k is engine k+1, heads GLOBAL\n"
     "    -- (k+1)*G + i, the same contracts as st_*/se_* above (state one cycle, exponents\n"
     "    -- combinational).  Unused at NB_ENG 1; inputs default to zeros. ----------------\n"
     "    stx_ren   : out std_logic_vector(eng_nx(NB_ENG)-1 downto 0);\n"
     "    stx_rhead : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    stx_rcol  : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    stx_rgrp  : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    stx_rdata : in  std_logic_vector(eng_nx(NB_ENG)*RECUR_LANES*16-1 downto 0)\n"
     "              := (others => '0');\n"
     "    stx_wen   : out std_logic_vector(eng_nx(NB_ENG)-1 downto 0);\n"
     "    stx_whead : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    stx_wcol  : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    stx_wgrp  : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    stx_wdata : out std_logic_vector(eng_nx(NB_ENG)*RECUR_LANES*16-1 downto 0);\n"
     "    sex_rhead : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    sex_rcol  : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    sex_rdata : in  s8_arr(0 to eng_nx(NB_ENG)-1) := (others => (others => '0'));\n"
     "    sex_wen   : out std_logic_vector(eng_nx(NB_ENG)-1 downto 0);\n"
     "    sex_whead : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    sex_wcol  : out nat_arr(0 to eng_nx(NB_ENG)-1);\n"
     "    sex_wdata : out s8_arr(0 to eng_nx(NB_ENG)-1)\n  );\n"),
    ("consts", "  constant NCOL   : integer := VAL_HEADS*DIM;   -- state columns per layer\n",
     "  constant NCOL   : integer := VAL_HEADS*DIM;   -- state columns per layer\n"
     "  -- LEVER H: the head group per engine, its columns, its v beats; the refusals (R19)\n"
     "  constant G_ENG  : positive := VAL_HEADS / NB_ENG;\n"
     "  constant NCOL_E : positive := G_ENG*DIM;\n"
     "  constant NBV_E  : positive := G_ENG*DIM/CONV_LANES;\n"
     "  constant NX     : positive := eng_nx(NB_ENG);\n"
     "  constant bad_nb_eng_not_divisor : natural := 0 - (VAL_HEADS mod NB_ENG);\n"
     "  constant bad_eng_group_not_key_multiple : natural := 0 - (G_ENG mod KEY_HEADS);\n"),
])
print("EDIT_T9 part 1 OK")
```

The remaining edits change the architecture body; apply them by hand in this order, each at an anchor that occurs once (counts verified at `c6455e93`), then compile:

(a) **`vbuf` banks.** Replace the declaration `  type vbuf_t is array (0 to NBV-1)` / `    of std_logic_vector(CONV_LANES*16-1 downto 0);` / `  signal vbuf : vbuf_t := (others => (others => '0'));` / `  attribute ram_style of vbuf : signal is "distributed";` with NB_ENG banks:

```vhdl
  type vbuf_t is array (0 to NBV_E-1)
    of std_logic_vector(CONV_LANES*16-1 downto 0);
  type vbank_t is array (0 to NB_ENG-1) of vbuf_t;
  -- LEVER H: bank e holds engine e's heads (the v segment is head-major); each bank is its
  -- own distributed RAM with its own read, so the engines read in the same cycle
  signal vbuf : vbank_t := (others => (others => (others => '0')));
  attribute ram_style of vbuf : signal is "distributed";
```

and the write process `pvbuf` body's `vbuf(obeat) <= co_data;` with `vbuf(obeat / NBV_E)(obeat mod NBV_E) <= co_data;`.

(b) **Per-engine registers.** After the `rp_errse` signal declaration add:

```vhdl
  -- ---- engines 1..NB_ENG-1 (lever H) ---------------------------------------
  type u16_e is array (0 to NB_ENG-1) of unsigned(15 downto 0);
  type s16_e is array (0 to NB_ENG-1) of signed(15 downto 0);
  type wd_e  is array (0 to NB_ENG-1) of std_logic_vector(RECUR_LANES*16-1 downto 0);
  type s40_e is array (0 to NB_ENG-1) of signed(39 downto 0);
  signal rx_eg, rx_beta : u16_e := (others => (others => '0'));
  signal rx_cse, rx_cev : s8_arr(0 to NB_ENG-1) := (others => (others => '0'));
  signal rx_cvj : s16_e := (others => (others => '0'));
  signal rx_ovalid, rx_olast, rx_resv, rx_errse : std_logic_vector(NB_ENG-1 downto 0);
  signal rx_odata : wd_e;
  signal rx_senew, rx_eo : s8_arr(0 to NB_ENG-1);
  signal rx_acc  : s40_e;
  signal colx_v  : std_logic_vector(NX-1 downto 0) := (others => '0');
  signal colx_a  : std_logic_vector(NX*40-1 downto 0) := (others => '0');
  signal colx_e  : std_logic_vector(NX*8-1 downto 0) := (others => '0');
  signal colx_r  : std_logic_vector(NX-1 downto 0);
```

(c) **The engines and their ports.** After the `u_recur` instance's closing `o_res_valid => rp_resv, o_err_se => rp_errse );` add:

```vhdl
  -- engine 0 is u_recur above; the copies, in lockstep with it (lever H)
  rx_ovalid(0) <= rp_ovalid; rx_olast(0) <= rp_olast; rx_resv(0) <= rp_resv;
  rx_errse(0) <= rp_errse; rx_odata(0) <= rp_odata; rx_senew(0) <= rp_senew;
  rx_acc(0) <= rp_acc; rx_eo(0) <= rp_eo;
  geng : for e in 1 to NB_ENG-1 generate
    u_recx : entity work.gdn_recur_pipe
      generic map ( DIM => DIM, LANES => RECUR_LANES, SLOTS => RECUR_SLOTS )
      port map ( clk => clk, rst => rst,
                 kq_we => rp_kq_we, kq_wsel => rp_kq_wsel,
                 eg => rx_eg(e), beta => rx_beta(e), k_n => rp_kn, q_s => rp_qs,
                 s_valid => rp_svalid, s_first => rp_sfirst,
                 s_data => stx_rdata(e*RECUR_LANES*16-1 downto (e-1)*RECUR_LANES*16),
                 c_tk0 => rp_ctk0, c_hsel => rp_chsel, c_se_j => rx_cse(e),
                 c_e_v => rp_cev, c_v_j => rx_cvj(e),
                 o_valid => rx_ovalid(e), o_last => rx_olast(e), o_data => rx_odata(e),
                 o_se_new => rx_senew(e), o_acc => rx_acc(e), o_e_o => rx_eo(e),
                 o_res_valid => rx_resv(e), o_err_se => rx_errse(e) );
    -- the issue, write-back and exponent ports of engine e, on the shared counters
    stx_ren(e-1)   <= st_ren_i;
    stx_rhead(e-1) <= e*G_ENG + st_rh_i;
    stx_rcol(e-1)  <= st_rc_i;
    stx_rgrp(e-1)  <= st_rg_i;
    sex_rhead(e-1) <= e*G_ENG + st_rh_i;
    sex_rcol(e-1)  <= st_rc_i;
    colx_v(e-1) <= rx_resv(e);
    colx_a(e*40-1 downto (e-1)*40) <= std_logic_vector(rx_acc(e));
    colx_e(e*8-1 downto (e-1)*8)   <= std_logic_vector(rx_eo(e));
  end generate;
  gx1 : if NB_ENG = 1 generate
    stx_ren <= (others => '0'); stx_rhead <= (others => 0); stx_rcol <= (others => 0);
    stx_rgrp <= (others => 0); sex_rhead <= (others => 0); sex_rcol <= (others => 0);
  end generate;

  -- LOCKSTEP, checked: every engine is the same pipeline fed on the same cycles, so its
  -- valids are engine 0's.  The shared write-back counters rest on this.
  lockchk : process(clk)
  begin
    if rising_edge(clk) and rst = '0' then
      for e in 1 to NB_ENG-1 loop
        assert rx_ovalid(e) = rp_ovalid and rx_resv(e) = rp_resv
          report "gdn_block: engine " & integer'image(e) & " left lockstep with engine 0"
          severity failure;
      end loop;
    end if;
  end process;
```

and in `u_emit`'s generic map add `NB_ENG => NB_ENG, EMIT_PAD => EMIT_PAD` after `STRICT_PRODUCER => STRICT_PRODUCER`, and in its port map add `colx_valid => colx_v, colx_acc => colx_a, colx_e_o => colx_e, colx_ready => colx_r,` after `col_ready => ec_col_ready,`.

(d) **The sequencer.** Five changes, each at a once-only anchor:

1. In the `rp_ovalid` write-back block, after `st_wdata <= rp_odata;` add (engines' write ports; `wh` now runs over 0..G-1):
```vhdl
          for e in 1 to NB_ENG-1 loop
            stx_wen(e-1) <= '1';
            stx_whead(e-1) <= e*G_ENG + wh;
            stx_wcol(e-1) <= wc; stx_wgrp(e-1) <= wg;
            stx_wdata(e*RECUR_LANES*16-1 downto (e-1)*RECUR_LANES*16) <= rx_odata(e);
          end loop;
```
   and change that block's `if wh = VAL_HEADS-1 then wh <= 0;` to `if wh = G_ENG-1 then wh <= 0;`; add `stx_wen <= (others => '0'); sex_wen <= (others => '0');` beside the one-cycle strobes `st_wen <= '0'; se_wen <= '0';`.
2. In the `rp_resv` block, after `se_wdata <= rp_senew;` add the engines' exponent write-back (`sex_wen(e-1) <= '1'; sex_whead(e-1) <= e*G_ENG + rh; sex_wcol(e-1) <= rc; sex_wdata(e-1) <= rx_senew(e);`, a loop over e = 1..NB_ENG-1), OR the engines' `rx_errse` into `errs_r`, set `drop_r` when any `colx_v(k) = '1' and colx_r(k) = '0'`, change `if rh = VAL_HEADS-1 then rh <= 0;` to `if rh = G_ENG-1 then rh <= 0;`, and `if res_cnt < NCOL then` to `if res_cnt < NCOL_E then`.
3. In P_HKQ, after `rp_beta    <= beta_b(vh);` add `for e in 1 to NB_ENG-1 loop rx_eg(e) <= eg_b(e*G_ENG + vh); rx_beta(e) <= beta_b(e*G_ENG + vh); end loop;` (engine 0 keeps `rp_eg`/`rp_beta` = `eg_b(vh)`, `vh` < G).
4. In P_COL, the anchor `              if vh = VAL_HEADS-1 then\n                ph <= P_DRAIN;\n` becomes `              if vh = G_ENG-1 then\n                ph <= P_DRAIN;\n`; in P_DRAIN, `if res_cnt = NCOL then` becomes `if res_cnt = NCOL_E then`.
5. In the column-issue block (`if st_first_i = '1' then`), engine 0's `rp_cvj` read becomes bank 0's and each engine reads its own:
```vhdl
          vidx     := st_rh_i*DIM + st_rc_i;          -- within the head group
          vword    := vidx / CONV_LANES;
          vlane    := vidx mod CONV_LANES;
          rp_cvj   <= signed(vbuf(0)(vword)(vlane*16+15 downto vlane*16));
          for e in 1 to NB_ENG-1 loop
            rx_cvj(e) <= signed(vbuf(e)(vword)(vlane*16+15 downto vlane*16));
            rx_cse(e) <= sex_rdata(e-1);
          end loop;
```
   (the anchor `          rp_cvj   <= signed(vbuf(vword)(vlane*16+15 downto vlane*16));\n` is once; replace the three `vidx/vword/vlane` lines above it too). `st_rh_i` already holds the in-group head because `vh` < G.

At NB_ENG 1 every change is an identity: G = VAL_HEADS, NBV_E = NBV, bank 0 is the old `vbuf`, the loops are empty.

- [ ] **Step 3: The bench.** `sim/tb_gdn_block_vec.vhd` gains `NB_ENG : positive := 1` and `EMIT_PAD : natural := 0` (insert after the `RECUR_LANES : positive := 4;` generic, anchor once in `replay3`), passes both to `dut`, serves the engines' ports from the SAME `stmem`/`semem` models (one process each, so each array keeps one driver), and presents z in `head_of` order. Save as `$BL/edit_t9b.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 9 (bench): tb_gdn_block_vec at NB_ENG engines.  The
state and exponent models serve every engine from one array (global heads); z is presented
in the chain's head_of order (R20).  Anchors counted once in the replay tree of Tasks 1-6."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


P = "sim/tb_gdn_block_vec.vhd"
edit(P, [
    ("generic", "    RECUR_LANES : positive := 4;\n",
     "    RECUR_LANES : positive := 4;\n"
     "    -- lever H (plan 2026-11-23-b-lanes-nwide Task 9): engines and the emit pad\n"
     "    NB_ENG      : positive := 1;\n"
     "    EMIT_PAD    : natural  := 0;\n"),
    ("z order", "          std_logic_vector(to_signed(v_z(h*DIM + j), 16));\n",
     "          std_logic_vector(to_signed(v_z(((h / VAL_HEADS)*VAL_HEADS\n"
     "            + head_of(h mod VAL_HEADS, NB_ENG, VAL_HEADS))*DIM + j), 16));\n"),
])
print("EDIT_T9B part 1 OK")
```

and by hand (each anchor once in `replay3`): add `use work.gdn_eng_pkg.all;` after the bench's `library`/`use` lines; add `NB_ENG => NB_ENG, EMIT_PAD => EMIT_PAD,` to `dut`'s generic map; declare signals `stx_ren, stx_wen, sex_wen` (`std_logic_vector(eng_nx(NB_ENG)-1 downto 0)`), `stx_rhead, stx_rcol, stx_rgrp, stx_whead, stx_wcol, stx_wgrp, sex_rhead, sex_rcol, sex_whead, sex_wcol` (`nat_arr(0 to eng_nx(NB_ENG)-1)`), `stx_rdata, stx_wdata` (`std_logic_vector(eng_nx(NB_ENG)*RECUR_LANES*16-1 downto 0)`), `stx_rq` (same, `:= (others => '0')`), `sex_rdata, sex_wdata` (`s8_arr(0 to eng_nx(NB_ENG)-1)`) and map them all in `dut`'s port map; in `stmem_p`'s loop add, after engine 0's write and read:

```vhdl
      for e in 1 to NB_ENG-1 loop
        if stx_wen(e-1) = '1' then
          a := stx_whead(e-1)*DIM*NB_R + stx_wcol(e-1)*NB_R + stx_wgrp(e-1);
          stmem(a) <= stx_wdata(e*RECUR_LANES*16-1 downto (e-1)*RECUR_LANES*16);
        end if;
        if stx_ren(e-1) = '1' then
          a := stx_rhead(e-1)*DIM*NB_R + stx_rcol(e-1)*NB_R + stx_rgrp(e-1);
          stx_rq(e*RECUR_LANES*16-1 downto (e-1)*RECUR_LANES*16) <= stmem(a);
        end if;
      end loop;
```

with `stx_rdata <= stx_rq;` beside `st_rdata <= st_rq;`; `gsex : for e in 1 to NB_ENG-1 generate sex_rdata(e-1) <= semem(sex_rhead(e-1)*DIM + sex_rcol(e-1)); end generate;` beside `se_rdata <= ...`; and in `semem_p`'s write loop the same per-engine write from `sex_wen`/`sex_whead`/`sex_wcol`/`sex_wdata`. Engine 0's read and write ordering inside `stmem_p` is unchanged (the engines' heads are disjoint, so the order among engines cannot matter). Finally the `BPHASE_BLOCK` report line gains `& " engines=" & integer'image(NB_ENG)` before `& " token="` (Task 2's line), giving Task 3's one format `BPHASE_BLOCK lanes=<n> engines=<e> token=<t> cycles=<c>` (P3), which `sim/bphase27.sh`'s regex and `sim/bphase27x.sh`'s copy of it read unchanged.

- [ ] **Step 4: Run.**

```bash
python3 $BL/edit_t9b.py
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t9 bash sim/regress.sh --only tb_gdn_block --keep --jobs 1 > $BL/rg_t9.out 2>&1
grep -E '^(PASS|FAIL|TIMEOUT|ERROR) |^ OVERALL' $BL/rg_t9.out
grep -hoE 'BPHASE_BLOCK lanes=[0-9]+( engines=[0-9]+)? token=[0-9]+ cycles=[0-9]+' /mnt/storage/fk33_builds/scratch/blanes/rg_t9/sim_tb_gdn_block_vec_h3*/log | sort -u
```
Expected: `PASS sim:tb_gdn_block_vec_h3 ... tb_gdn_block_vec: PASS, 1536 y elements` and the same for `_h3c`; every pre-existing `tb_gdn_block*` row PASS unchanged; `OVERALL ... FAIL 0`. MEASURED in planning (2026-11-24, P1, on the Tasks 1 to 8 tree with Step 3's bench edits that need no RTL: the generics, the `head_of` z order, the package use, `engines=`; `dut` still one engine): `PASS sim:tb_gdn_block_vec_h3c 207s ... PASS, 1536 y elements` with `BPHASE_BLOCK lanes=16 engines=1 token=0|1 cycles=9808`, and `FAIL sim:tb_gdn_block_vec_h3 206s ... FIRST y MISMATCH at token 0 head 1` (z presented in round-robin order to a one-engine block: the row's teeth before Step 2's RTL). `BPHASE_BLOCK` per token after Step 2: the NB_ENG 3 sweep is 6 x 128 x 128 / 16 / 3 = 2,048 cycles against 6,144 at NB_ENG 1 (DERIVED), so the NB_ENG 3 run should read about 9,808 - 4,096 = 5,712 (plus or minus the emit tail); record both numbers in the commit message. A `refused while STRICT_PRODUCER` failure at NB_ENG 3 is Review Focus 3 firing: go to Task 11 before anything else.

- [ ] **Step 5: Commit**

```bash
git add rtl/gdn_block.vhd sim/tb_gdn_block_vec.vhd sim/tb_gdn_block_vec_h3.vhd sim/tb_gdn_block_vec_h3c.vhd ref/gdn_block_vec_h6.c sim/regress.sh
git commit -m "B lever H: gdn_block NB_ENG lockstep engines over head groups, vbuf banks, stx/sex ports; block oracle rows at NB_ENG 3 and 1 bit-exact"
```

---

### Task 10: The state and exponent banks, `B_NB_ENG` on the card top, mover and llama_top rows

**Files:**
- Modify: `rtl/gdn_state_store.vhd` (hand-written; anchors once at `c6455e93`), `rtl/llama_top.vhd` (after Task 1; anchors once in `replay3`), `sim/ooc_gdnadapt_extract.py`, `sim/tb_bmover_phases.vhd`, `sim/tb_llama_top.vhd`, `sim/elab_check_run.sh`, `sim/regress.sh`
- Regenerate: `rtl/fk33_llama_top.vhd`, `rtl/ooc_gdnadapt_top.vhd`
- Create: `sim/tb_bmover_phases_27b_h3.vhd`, `sim/tb_llama_top_bh2.vhd`

**Interfaces:**
- Consumes: Task 9's ports.
- Produces: `gdn_state_store` generic `NB_ENG : positive := 1` and the mirror of `gdn_block`'s `stx_*`/`sex_*` ports (directions reversed, inputs defaulted); refusal `bad_engines_need_wide_movers` (NB_ENG > 1 needs `WIDE` and `NWIDE`, R23). `llama_top` generic `B_NB_ENG : positive := 1`; refusal `bad_nb_eng_without_state_axi`. Gate rows `sim:tb_bmover_phases_27b_h3` (27B, 16 lanes, NWIDE, NB_ENG 3, RD_LAT 80, layer 39), `sim:tb_llama_top_bh2` (`tb_llama_top_bconst_normhbm`'s landmarks at `B_NB_ENG` 2). Elaboration rows `d_bh2` (pass), `d_bh4` (must FAIL: G = 8 is not a multiple of 16), `g_h27`, `s_h27` (pass), run in Task 17.

- [ ] **Step 1: The store.** In `gdn_state_store`: add `use work.gdn_eng_pkg.all;`; add `NB_ENG : positive := 1` after `NWIDE  : boolean := false` (anchor `    NWIDE  : boolean := false\n  );\n`, once); add the engine ports after `st_wdata` (inputs `stx_ren`, `stx_rhead`, `stx_rcol`, `stx_rgrp`, `stx_wen`, `stx_whead`, `stx_wcol`, `stx_wgrp`, `stx_wdata`, `sex_rhead`, `sex_rcol`, `sex_wen`, `sex_whead`, `sex_wcol`, `sex_wdata`, all defaulted to zeros; outputs `stx_rdata`, `sex_rdata`); add

```vhdl
  constant G_ENG : positive := VAL_HEADS / NB_ENG;
  constant bad_engines_need_wide_movers : natural
         := 0 - boolean'pos(NB_ENG > 1 and not (WIDE and NWIDE));
  constant ST_BPB : positive := G_ENG*DIM*NBR / (AXI_DW/WBITS);   -- state beats per bank
  constant EX_BPB : positive := G_ENG*DIM / WPB_E;                -- exponent beats per bank
```

and replace the single `u_mem` and `u_exp` instances by a generate over banks when `NB_ENG > 1` (keeping the existing two instances verbatim in `gb1 : if NB_ENG = 1 generate`). Bank e (0..NB_ENG-1) is a `gdn_state_mem` with `VAL_HEADS => G_ENG` and a `gdn_exp_mem` with `VAL_HEADS => G_ENG`; its narrow read and write ports are engine e's (engine 0 on `st_*`/`se_*` with head `st_rhead - 0`, engine e on slot e-1 of `stx_*`/`sex_*` with head `stx_rhead(e-1) - e*G_ENG`); its wide ports are the mover's, enabled only for beats in `[e*ST_BPB, (e+1)*ST_BPB)` (state) and `[e*EX_BPB, (e+1)*EX_BPB)` (exponents), at beat `ww_beat - e*ST_BPB`; the wide READ data (`a_wrd`, `e_wrd`) is selected by a register holding `wr_beat / ST_BPB` (and `/ EX_BPB`) from the request edge, because the memories' read is one cycle. The narrow mover ports (`m_*`, `WIDE` false) cannot occur at NB_ENG > 1 (the refusal), so they are tied off in the banked arm. The `guard` process gains the engines' strobes.

- [ ] **Step 2: The card top.** Save as `$BL/edit_t10.py` (anchors once in `replay3`, the tree after Tasks 1 to 6):

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 10: llama_top's B_NB_ENG (default 1).  gb_real hands
it to gdn_block and gdn_state_store, wires the engines' stx/sex ports between them, and
presents z in head_of order (R20).  Run from the repo root after Task 9 and Step 1."""
import sys


def edit(path, pairs):
    s = open(path).read()
    for what, old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit("ANCHOR %s in %s matched %d times" % (what, path, n))
        s = s.replace(old, new)
    open(path, "w").write(s)


edit("rtl/llama_top.vhd", [
    ("generic", "    B_NWIDE       : boolean  := true;\n",
     "    B_NWIDE       : boolean  := true;\n"
     "    -- B_NB_ENG (plan 2026-11-23-b-lanes-nwide Task 10, lever H): gdn_block's head engines\n"
     "    -- and gdn_state_store's banks.  1 is today's B.  Legal values divide the value heads\n"
     "    -- into groups that are whole multiples of the key heads (ruling R19): 1 or 2 at 9B,\n"
     "    -- 1 or 3 on the 27B card.  Needs B_STATE_AXI (the banks are the store's).\n"
     "    B_NB_ENG      : positive := 1;\n"),
    ("gdn generic", "        RMS_LANES => B_RMS_LANES, STRICT_PRODUCER => STRICT)\n",
     "        RMS_LANES => B_RMS_LANES, STRICT_PRODUCER => STRICT,\n"
     "        NB_ENG => B_NB_ENG)\n"),
    ("gdn ports", "        dbg_col_ready => open, dbg_col_drop => open);\n",
     "        dbg_col_ready => open, dbg_col_drop => open,\n"
     "        stx_ren => stx_ren, stx_rhead => stx_rhead, stx_rcol => stx_rcol,\n"
     "        stx_rgrp => stx_rgrp, stx_rdata => stx_rdata,\n"
     "        stx_wen => stx_wen, stx_whead => stx_whead, stx_wcol => stx_wcol,\n"
     "        stx_wgrp => stx_wgrp, stx_wdata => stx_wdata,\n"
     "        sex_rhead => sex_rhead, sex_rcol => sex_rcol, sex_rdata => sex_rdata,\n"
     "        sex_wen => sex_wen, sex_whead => sex_whead, sex_wcol => sex_wcol,\n"
     "        sex_wdata => sex_wdata);\n"),
    ("store generic", "                    NWIDE        => B_NWIDE,\n",
     "                    NWIDE        => B_NWIDE,\n"
     "                    NB_ENG       => B_NB_ENG,\n"),
    ("store ports", "          w_bresp => bst_bresp);\n",
     "          w_bresp => bst_bresp,\n"
     "          stx_ren => stx_ren, stx_rhead => stx_rhead, stx_rcol => stx_rcol,\n"
     "          stx_rgrp => stx_rgrp, stx_rdata => stx_rdata,\n"
     "          stx_wen => stx_wen, stx_whead => stx_whead, stx_wcol => stx_wcol,\n"
     "          stx_wgrp => stx_wgrp, stx_wdata => stx_wdata,\n"
     "          sex_rhead => sex_rhead, sex_rcol => sex_rcol, sex_rdata => sex_rdata,\n"
     "          sex_wen => sex_wen, sex_whead => sex_whead, sex_wcol => sex_wcol,\n"
     "          sex_wdata => sex_wdata);\n"),
    ("z order", "              z_mant <= zbw(h);\n",
     "              z_mant <= zbw(head_of(h, B_NB_ENG, VH));   -- the chain's order (R20)\n"),
])
print("EDIT_T10 OK")
```

and by hand: in `gb_real`'s declarations (after `signal se_wen : std_logic;`, once) declare the stx/sex signals exactly as Task 9's bench does with `NB_ENG` replaced by `B_NB_ENG`, `RECUR_LANES` by `B_RECUR_LANES`; add `constant bad_nb_eng_without_state_axi : natural := 0 - boolean'pos(B_NB_ENG > 1 and not B_STATE_AXI);` beside `bad_const_hbm_without_state_axi`; add `use work.gdn_eng_pkg.all;` to the file's context clause; add `B_NB_ENG : positive := 1;` and the package use to `sim/ooc_gdnadapt_extract.py`'s template exactly as Task 1 added `B_NWIDE` (anchor `    B_NWIDE       : boolean  := true;\n` in the template, once after Task 1). Then regenerate and check:

```bash
python3 $BL/edit_t10.py
python3 tools/gen_cardtop.py | tail -1
python3 tools/gen_cardtop.py --check --bench | tail -1
python3 sim/ooc_gdnadapt_extract.py rtl/llama_top.vhd rtl/ooc_gdnadapt_top.vhd | tail -1
grep -c 'NB_ENG       => B_NB_ENG,' rtl/llama_top.vhd rtl/fk33_llama_top.vhd rtl/ooc_gdnadapt_top.vhd
```
Expected: `GEN_CARDTOP_CHECK: OK`, the extract written, `1` three times.

- [ ] **Step 3: The rows.** `sim/tb_bmover_phases.vhd` gains `NB_ENG : positive := 1` (passed to the store); its stand-in block walks each engine's bank through that engine's ports (the walk splits the heads by group: engine e reads and writes heads e*G .. e*G+G-1 through slot e-1, engine 0 through `st_*`), so the image and reload checks cover every bank. `sim/tb_bmover_phases_27b_h3.vhd` is Task 3's wrapper with `NB_ENG => 3` (LAYER 39, 16 lanes, NWIDE, MAXOUT 8, RD_LAT 80, B_RUN 60000); add it to `tb_big_stack` (anchor `    sim:tb_bmover_phases_27b|sim:tb_bmover_phases_27b_ctl) echo 1 ;;\n`, once after Task 3, becomes `    sim:tb_bmover_phases_27b|sim:tb_bmover_phases_27b_ctl|sim:tb_bmover_phases_27b_h3) echo 1 ;;\n`). `sim/tb_llama_top.vhd` gains `B_NB_ENG : positive := 1` passed to the DUT (anchor `      C_REAL => C_REAL, B_STATE_AXI => B_STATE_AXI,\n`, once, becomes `      C_REAL => C_REAL, B_STATE_AXI => B_STATE_AXI, B_NB_ENG => B_NB_ENG,\n`); `sim/tb_llama_top_bh2.vhd` is `sim/tb_llama_top_bconst_normhbm.vhd` verbatim with the entity renamed and `B_NB_ENG => 2` added: the SAME four landmarks (`EXP_X0 10278`, `EXP_XSUM 68620`, `EXP_XALL 18522`, `EXP_STEPH 61131`) must hold bit for bit at two engines (the shape KH 2, VH 4, DIM 32 admits 2, R19).

- [ ] **Step 4: Elaboration rows.** Save as `$BL/edit_elab10.py` (anchors once in `replay3`):

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 10: elaboration rows for B_NB_ENG.  The harness binds
no MODEL, so its card top is the 9B shape (VH 32, KH 16): 2 engines is the legal
multi-engine count there and 4 must be refused (G 8, R19).  NB_ENG 3 is elaborated on the
two B entities alone at the 27B shape.  Rows run in Task 17."""
import sys

P = "sim/elab_check_run.sh"
s = open(P).read()
B27 = ("KEY_HEADS=16 VAL_HEADS=48 DIM=128 KCONV=4 LAYERS=48 CONV_LANES=4 RECUR_LANES=16 "
       "RECUR_SLOTS=16 L2_LANES=4 SILU_LANES=8 RMS_LANES=4 STRICT_PRODUCER=true NB_ENG=3")
S27 = ("VAL_HEADS=48 DIM=128 RECUR_LANES=16 LAYERS=48 KEY_HEADS=16 KCONV=4 CONV_LANES=4 "
       "LAYER_STRIDE=1640448 MANT_BYTES=1572864 EXP_BYTES=6144 CONV_BYTES=61440 "
       "CONST_EN=true CONST_STRIDE=82432 CONST_BYTES=82432 MAXB=16 MAXOUT=8 "
       "PIPE=true WIDE=true NWIDE=true NB_ENG=3")
for old, new in [
    ("    s_nw27) echo gdn_state_store;;\n",
     "    s_nw27) echo gdn_state_store;;\n    s_h27) echo gdn_state_store;;\n    g_h27) echo gdn_block;;\n"),
    ("|d_blv|d_bnw0|d_bl32) echo fk33_llama_top;;\n",
     "|d_blv|d_bnw0|d_bl32|d_bh2|d_bh4) echo fk33_llama_top;;\n"),
    ('    s_nw27)   echo "',
     '    d_bh2)    echo "$DCARD B_RECUR_LANES=16 B_NWIDE=true B_NB_ENG=2";;\n'
     '    d_bh4)    echo "$DCARD B_RECUR_LANES=16 B_NWIDE=true B_NB_ENG=4";;\n'
     '    g_h27)    echo "' + B27 + '";;\n'
     '    s_h27)    echo "' + S27 + '";;\n'
     '    s_nw27)   echo "'),
    ("  case \"$1\" in teeth|a_xw_untiled|d_bl32) echo fail;; *) echo pass;; esac\n",
     "  case \"$1\" in teeth|a_xw_untiled|d_bl32|d_bh4) echo fail;; *) echo pass;; esac\n"),
    ('d_aio d_blv d_bnw0 d_bl32 s_nw27}"\n',
     'd_aio d_blv d_bnw0 d_bl32 s_nw27 d_bh2 d_bh4 g_h27 s_h27}"\n'),
]:
    if s.count(old) != 1:
        sys.exit("ANCHOR %r matched %d" % (old[:50], s.count(old)))
    s = s.replace(old, new)
open(P, "w").write(s)
print("EDIT_ELAB10 OK")
```

`python3 sim/check_elab_rows.py | tail -1` must stay `ELABROWS PASS ... 13 exempt ...` (`B_NB_ENG` is not boolean, so it adds no name; the rows are added for R19's teeth).

- [ ] **Step 5: Run.**

```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t10a bash sim/regress.sh --only tb_bmover_phases --keep --jobs 1 > $BL/rg_t10a.out 2>&1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t10b bash sim/regress.sh --only tb_llama_top_b --keep --jobs 1 > $BL/rg_t10b.out 2>&1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t10c bash sim/regress.sh --only cardtop --keep --jobs 1 > $BL/rg_t10c.out 2>&1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t10d bash sim/regress.sh --only gdnstale --keep --jobs 1 > $BL/rg_t10d.out 2>&1
grep -hE '^(PASS|FAIL|TIMEOUT|ERROR) |^ OVERALL' $BL/rg_t10?.out
bash $BL/deps_check.sh /mnt/storage/fk33_builds/scratch/blanes/deps_t10 sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json \
  sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json
```
Expected: five `DEPS_ANALYSE_OK` (the store now uses `gdn_eng_pkg`, in every closure since Task 7, P2); every `tb_bmover_phases*` row PASS including `_27b_h3` (its own image and reload checks over three banks); every `tb_llama_top_b*` row PASS including `tb_llama_top_bh2` with the four landmarks; `cardtop` and `gdnstale` PASS. `tb_llama_top_bh2` is the strongest oracle in this task: the whole token loop's numbers at two engines equal one engine's.

- [ ] **Step 6: Commit**

```bash
git add rtl/gdn_state_store.vhd rtl/llama_top.vhd rtl/fk33_llama_top.vhd rtl/ooc_gdnadapt_top.vhd sim/ooc_gdnadapt_extract.py \
        sim/tb_bmover_phases.vhd sim/tb_bmover_phases_27b_h3.vhd sim/tb_llama_top.vhd sim/tb_llama_top_bh2.vhd \
        sim/elab_check_run.sh sim/regress.sh
git commit -m "B lever H: state and exponent banks per engine group, B_NB_ENG on the card top, z in head_of order; 27B mover at NB_ENG 3 and tb_llama_top at 2 engines bit-exact; elab rows d_bh2, d_bh4 (must fail), g_h27, s_h27"
```

---

### Task 11: The emit chain's deadline at NB_ENG 3, by bisection

**Files:**
- Create: `sim/bdeadline.sh`, `docs/debugging/<YYYY-MM-DD>_b-emit-deadline-nb3.md`

**Interfaces:**
- Consumes: Task 9's bench generics `NB_ENG`, `EMIT_PAD`, `STRICT` (the bench's STRICT_PRODUCER passthrough) and the vectors `gdn_block_vec_h6.txt`.
- Produces: `BDEADLINE nb=<n> pass_max=<p> fail_min=<f>` for NB_ENG 3 and 1, and the decision line `BDEADLINE_DECISION shared|per_engine margin=<p>`.

Spec 2.3 and 5.4: the shared chain carries about 3 x 270 = 810 cycles of serial work per 1,024-cycle head arrival at 16 lanes (ESTIMATE, `rtl/gdn_emit_chain.vhd:51-58`); this project has over-predicted this deadline three times (the chain's own header), so it is measured. EMIT_PAD adds p idle cycles to each served head; the largest p with zero refused columns is the margin per head (R35).

- [ ] **Step 1: Save `sim/bdeadline.sh` (committed):**

```bash
#!/usr/bin/env bash
# sim/bdeadline.sh -- the shared emit chain's per-head margin, by bisection on EMIT_PAD (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 11, spec 2.3 and 5.4, ruling R35).
#   bash sim/bdeadline.sh <outdir>      (not under /tmp; must not exist)
# sim/tb_gdn_block_vec at KH 2, VH 6, DIM 128, 16 lanes, 2 tokens, STRICT_PRODUCER on, at
# NB_ENG 3 and at NB_ENG 1 (the control).  A run PASSES only on the bench's PASS line; a
# refused column ends it with gdn_emit_chain's STRICT_PRODUCER failure.  Bisects the largest
# passing EMIT_PAD in [0, 1024].  GHDL and cc only.
set -uo pipefail
OUT=${1:-}
fail() { echo "BDEADLINE_FAIL $*"; exit 1; }
[ -n "$OUT" ] || { echo "usage: bash sim/bdeadline.sh <outdir>"; exit 2; }
case "$OUT" in /tmp/*) fail "$OUT is under /tmp";; esac
[ -e "$OUT" ] && fail "$OUT exists"
REPO=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$OUT/work" "$OUT/run" || fail "mkdir"
SRCS="rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/util_pkg.vhd rtl/gdn_eng_pkg.vhd rtl/gdn_conv.vhd
      rtl/gdn_exp_capture.vhd rtl/gdn_head_emit.vhd rtl/gdn_recur_pipe.vhd rtl/gdn_scalar.vhd
      rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/l2norm_rs.vhd rtl/rmsnorm_bf.vhd
      rtl/gdn_emit_chain.vhd rtl/gdn_block.vhd sim/tb_gdn_block_vec.vhd"
for f in $SRCS; do
  ghdl -a --std=08 -frelaxed --workdir="$OUT/work" "$REPO/$f" >> "$OUT/analyse.log" 2>&1 || fail "analysis of $f"
done
cc -O2 -w -I "$REPO/ref" -o "$OUT/gen" "$REPO/ref/gdn_block_vec.c" -lm || fail "cc"
( cd "$OUT/run" && "$OUT/gen" gdn_block_vec_h6.txt 2 6 128 2 2 mod ) > "$OUT/gen.log" 2>&1 || fail "vectors"
run() {   # run <nb> <pad> -> rc 0 iff the bench printed PASS
  ( cd "$OUT/run" && ghdl -r --std=08 -frelaxed --workdir="$OUT/work" tb_gdn_block_vec \
      -gKEY_HEADS=2 -gVAL_HEADS=6 -gDIM=128 -gLAYERS=2 -gTOKENS=2 -gRECUR_LANES=16 \
      -gNB_ENG=$1 -gEMIT_PAD=$2 -gVECFILE=gdn_block_vec_h6.txt --max-stack-alloc=0 \
      --stop-time=400ms ) > "$OUT/nb$1_pad$2.log" 2>&1
  grep -qE '\(report note\): tb_gdn_block_vec: PASS, ' "$OUT/nb$1_pad$2.log"
}
for NB in 3 1; do
  run $NB 0 || { echo "BDEADLINE nb=$NB pass_max=-1 fail_min=0"; continue; }
  lo=0; hi=1024
  if run $NB $hi; then echo "BDEADLINE nb=$NB pass_max=$hi fail_min=none"; continue; fi
  while [ $((hi - lo)) -gt 1 ]; do
    mid=$(( (lo + hi) / 2 ))
    if run $NB $mid; then lo=$mid; else hi=$mid; fi
  done
  grep -hE 'refused while STRICT_PRODUCER|offered a column' "$OUT/nb${NB}_pad$hi.log" | head -1 \
    | sed "s/^/BDEADLINE_DETECTOR nb=$NB pad=$hi /"
  echo "BDEADLINE nb=$NB pass_max=$lo fail_min=$hi"
done | tee "$OUT/bdeadline.txt"
p3=$(awk '/^BDEADLINE nb=3 /{sub("pass_max=","",$3); print $3}' "$OUT/bdeadline.txt")
[ -n "$p3" ] || fail "no NB_ENG 3 line"
if [ "$p3" -ge 0 ]; then echo "BDEADLINE_DECISION shared margin=$p3"; else echo "BDEADLINE_DECISION per_engine margin=$p3"; fi
echo "BDEADLINE_DONE $OUT/bdeadline.txt"
```

- [ ] **Step 2: Run it** (about 12 runs of 3 to 5 min each per NB_ENG; workstation or BC-250, under 1 GB):

```bash
bash sim/bdeadline.sh /mnt/storage/fk33_builds/scratch/blanes/bdeadline > $BL/bdeadline.out 2>&1
grep -E '^BDEADLINE' $BL/bdeadline.out
```
Expected: `BDEADLINE nb=3 pass_max=<p3> fail_min=<p3+1>` with p3 >= 0, `BDEADLINE_DETECTOR` naming `refused while STRICT_PRODUCER` at the failing pad (the detector is STRICT_PRODUCER, not a value mismatch: if the first failing run fails on a value line instead, record it, it is a different defect), `BDEADLINE nb=1 pass_max=<p1>` with p1 far above p3 (one head per arrival), and `BDEADLINE_DECISION shared margin=<p3>`. ESTIMATE before measuring: p3 about 30 to 60 cycles per head ((1,024 - 3 x ~290) / 3); do not quote the estimate as the margin.

- [ ] **Step 3: The decision, written down.** Write `docs/debugging/<date>_b-emit-deadline-nb3.md` in CLAUDE.md's shape (question; answer up front; the procedure; the raw `BDEADLINE` lines; what was not determined: the margin is a bclk cycle count and holds at any bclk frequency, R35). If the decision is `per_engine` (p3 < 0: NB_ENG 3 drops columns at EMIT_PAD 0), the shared chain is replaced, spec 2.3's fallback: `gdn_emit_chain` gains `PER_ENG : boolean := false`; when true each engine gets its own `gdn_head_emit`, `rmsnorm_bf` and gate `gdn_silu` (instantiated in the `geh` generate), and only `gdn_y_emit` stays shared, fed by a round-robin serialiser over the engines' normed heads in `head_of` order (128 cycles of y_emit per head, 384 per 1,024 at NB_ENG 3); bit-exact because the per-head arithmetic is identical and y_emit writes by head. That change re-runs Task 9 Step 4 and this task, and the census (Task 18) counts the duplicated rmsnorm (57 DSP, 23,861 LUT per chain, MEASURED OOC at SILU 8, `rtl/gdn_emit_chain.vhd:72`). `PER_ENG` is a new boolean whose true arm no `rtl/` map would give, so the same change adds its elaboration row (P7; no exemption, spec 3.7): `c_pe27` in `sim/elab_check_run.sh` (`gdn_emit_chain` at the 27B shape, `NB_ENG=3 PER_ENG=true`, expect pass, inserted before `s_nw27` as Task 7's `y_ha` was), added to Task 17's `EC_ROWS`, and `python3 sim/check_elab_rows.py | tail -1` must print `ELABROWS PASS`. Commit the record:

```bash
git add sim/bdeadline.sh docs/debugging/<date>_b-emit-deadline-nb3.md
git commit -m "B lever H: emit-chain deadline at NB_ENG 3 MEASURED by EMIT_PAD bisection: margin <p3> cycles per head (<shared|per_engine>)"
```

---

### Task 12: H teeth: engine head-group skew and a dropped `in_head`, with attribution controls

**Files:**
- Create: `sim/mutants/b_heng3.json`, `sim/mutants/b_heng3_attr.json`

**Interfaces:**
- Consumes: `sim/mutate_rows.py` with Task 4's `pass_re` and `vectorgen`; Task 9's lines `    stx_rhead(e-1) <= e*G_ENG + st_rh_i;` (in `rtl/gdn_block.vhd`) and `    generic map ( HEADS => HEADS, DIM => DIM, HEAD_ADDR => true )` (in `rtl/gdn_emit_chain.vhd`), each once after those tasks.
- Produces: `MUTROW` verdicts; `MUTANTS_OK 3` twice.

Spec 3.4's two GHDL mutants for H. Both are identities at NB_ENG 1 (H1 touches engine 2, which does not exist; H2 makes arrival order the address, which IS head order at one engine), so the attribution control is the same table at NB_ENG 1 with every row expected `PASS`.

- [ ] **Step 1: Save as `$BL/edit_t12.py`, run it (`EDIT_T12 OK`):**

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 12: H1 (engine 2 given group 1's base) and H2 (dropped
in_head: y written in arrival order), KILLED by the block oracle at NB_ENG 3, identities at
NB_ENG 1 (the attribution control).  Run from the repo root after Tasks 4, 8 and 9."""
import json

DEPS = ["rtl/fixed_luts_pkg.vhd", "rtl/fixed_pkg.vhd", "rtl/util_pkg.vhd", "rtl/gdn_eng_pkg.vhd",
        "rtl/gdn_conv.vhd", "rtl/gdn_exp_capture.vhd", "rtl/gdn_head_emit.vhd",
        "rtl/gdn_recur_pipe.vhd", "rtl/gdn_scalar.vhd", "rtl/gdn_silu.vhd", "rtl/gdn_y_emit.vhd",
        "rtl/l2norm_rs.vhd", "rtl/rmsnorm_bf.vhd", "rtl/gdn_emit_chain.vhd", "rtl/gdn_block.vhd",
        "sim/tb_gdn_block_vec.vhd"]
ROWS = [
    {"tag": "H1", "file": "rtl/gdn_block.vhd",
     "why": "engine 2 reads and is given group 1's base (head-group skew)",
     "old": "    stx_rhead(e-1) <= e*G_ENG + st_rh_i;",
     "new": "    stx_rhead(e-1) <= (e - boolean'pos(e = 2))*G_ENG + st_rh_i;"},
    {"tag": "H2", "file": "rtl/gdn_emit_chain.vhd",
     "why": "in_head dropped: y written in arrival order",
     "old": "    generic map ( HEADS => HEADS, DIM => DIM, HEAD_ADDR => true )",
     "new": "    generic map ( HEADS => HEADS, DIM => DIM, HEAD_ADDR => false )"},
]
BASE = {"tb": "tb_gdn_block_vec", "deps": DEPS, "stop_time": "200ms", "timeout_s": 1800,
        "pass_re": r"\(report note\): tb_gdn_block_vec: PASS, ",
        "vectorgen": [{"c": "ref/gdn_block_vec.c", "out": "gdn_block_vec_h6.txt",
                       "args": ["2", "6", "128", "2", "2", "mod"]}]}
GEN = ["-gKEY_HEADS=2", "-gVAL_HEADS=6", "-gDIM=128", "-gLAYERS=2", "-gTOKENS=2",
       "-gRECUR_LANES=16", "-gVECFILE=gdn_block_vec_h6.txt"]
KILL = (r"tb_gdn_block_vec: (FIRST y MISMATCH|token \d+ y_exp|\d+ of \d+ "
        r"(y mantissas|final state))")
for name, nb, expect in (("b_heng3", 3, "KILLED"), ("b_heng3_attr", 1, "PASS")):
    t = dict(BASE)
    t["generics"] = GEN + ["-gNB_ENG=%d" % nb]
    t["rows"] = [{"tag": "Z0", "expect": "PASS"}]
    for r in ROWS:
        r = dict(r, expect=expect)
        if expect == "KILLED":
            r["kill_re"] = KILL
        t["rows"].append(r)
    with open("sim/mutants/%s.json" % name, "w") as f:
        json.dump(t, f, indent=1)
        f.write("\n")
print("EDIT_T12 OK")
```

- [ ] **Step 2: Run both tables (serial):**

```bash
for t in b_heng3 b_heng3_attr; do
  MUTATE_ROOT=/mnt/storage/fk33_builds/scratch/blanes/mut python3 sim/mutate_rows.py sim/mutants/$t.json > $BL/mut_$t.log 2>&1
  echo "TABLE $t rc=$?"
done
grep -hE '^(MUTROW|MUTANTS_OK|MUTANTS_FAIL)' $BL/mut_b_heng3*.log
```
Expected: `b_heng3`: `MUTROW Z0 PASS PASS control`, `MUTROW H1 KILLED KILLED ...`, `MUTROW H2 KILLED KILLED ...`, `MUTANTS_OK 3`; `b_heng3_attr`: all three `PASS PASS`, `MUTANTS_OK 3`. H1's kill must be by the oracle (`kill_re`), never by the lockstep assertion (that would be `KILLED_ELSEWHERE`, which a `KILLED` row refuses: H1 leaves lockstep intact by construction, so a lockstep kill means the mutation hit something else). A `SURVIVED` row is reported under its own name and stops the task.

- [ ] **Step 3: Commit**

```bash
git add sim/mutants/b_heng3.json sim/mutants/b_heng3_attr.json
git commit -m "B lever H teeth: engine 2 on group 1's base (H1) and arrival-order y (H2) KILLED at NB_ENG 3, both PASS at NB_ENG 1"
```

---

### Task 13: `gdn_bxfer`, the mover/store crossing, with multi-clock rows and FIFO teeth

**Files:**
- Create: `rtl/gdn_bxfer.vhd`, `sim/tb_gdn_bxfer.vhd`, `sim/tb_gdn_bxfer_r200.vhd`, `sim/tb_gdn_bxfer_rdrift.vhd`, `sim/tb_gdn_bxfer_rfast.vhd`, `sim/mutants/b_bxfer.json`, `sim/mutants/b_bxfer_attr.json`
- Modify: `sim/mutants/b_lanes16*.json`, `sim/mutants/b_nwide27*.json`, `sim/bphase27.sh` (`async_fifo` and `gdn_bxfer` join the closures, P2)

**Interfaces:**
- Consumes: `rtl/async_fifo.vhd` (generics `W`, `DEPTH`, `OUT_MARGIN`, `FAST_POP`; ports `wclk wrst w_valid w_data w_ready w_level clr clr_done rclk rrst q_valid q_data q_ready`, unchanged at HEAD); `sim/mutate_rows.py` with Task 4's `pass_re`.
- Produces: entity `gdn_bxfer` (generics `AXI_DW`, `DEPTH`, `REPORT_LVL`; the port list below, with ONE RESET PER FIFO PER SIDE, pre-flight ruling P5: `load_wrst` (aclk, the load FIFO's writer and the pairing register), `load_rrst` (bclk, its reader), `save_wrst` (bclk, the save FIFO's writer and `sw_room`), `save_rrst` (aclk, its reader and the beat queue)), consumed by Task 14's `gdn_state_store` under `CLK_SPLIT`, which drives each FIFO's read reset to leave reset after its write reset (R29). `tb_gdn_bxfer` generic `RELAXED` (the attribution control's traffic, P11). The mover side follows `gdn_state_axi`'s WIDE cadence exactly (R25): RREADY registered from `mw_room`; a save beat requested with `mr_en` when `mr_avail`, sampled two aclk edges later.

Spec 2.4 (one crossing per mover pair, ratio-agnostic) and 3.3 (multi-clock benches, a ratio sweep, both clocks from independent `after` statements, never a divided clock). Both files below were written and run in planning (MEASURED, GHDL 1.0 mcode, the `tb_gdn_bxfer*` rows through `sim/regress.sh`, `OVERALL PASS 4`; re-run 2026-11-24 after pre-flight rulings P5 and P11 with the four reset ports and the full-fill bench): load 460 beats and save 440 beats at every ratio, each FIFO held at its guard (`mw_room` low for 71 to 356 consecutive cycles, `sw_room` for 143 to 655), `mr_avail` falling, and the most beats ever inside the crossing reported (load 21, save 28 or 29). The bench asserts the holds and `mr_avail`'s fall, so a run that never filled a FIFO cannot PASS (teeth MEASURED: with the load store's stalls removed the run fails `mw_room never held low 16 cycles`, with the save mover's holds removed `sw_room never held low 16 cycles`). Under `RELAXED` it asserts the opposite, that neither guard ever fell.

The mover side has no 16-beat AXI3 burst structure here on purpose: `gdn_state_axi` hands the store one beat per handshake on its wide port with bursts already unpacked, so the crossing sees a beat stream with stalls, which is what the bench drives.

- [ ] **Step 1: Write `rtl/gdn_bxfer.vhd`:**

```vhdl
-- rtl/gdn_bxfer.vhd -- subsystem B's state mover (aclk_a) <-> resident store (bclk) crossing
-- (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 2.4, rulings R24
-- and R25).
--
-- ONE PAIR OF ASYNC FIFOS FOR FOUR MOVERS.  gdn_state_store runs its movers strictly in
-- sequence (mantissas, exponents, conv taps, constants), so a 2-bit TAG naming the memory is
-- all a word needs; the store side counts beats per tag itself (each tag's beats arrive in
-- order from beat 0).
--
-- WIDTH.  The mover moves one 256-bit beat per aclk_a cycle at most; a word is TWO beats
-- (lo = the even beat), so the store side at bclk = aclk_a/2 takes one word per cycle:
-- 225 x 512 = 450 x 256.  A tag with an odd beat count ends in a HALF word (lo only).
--
-- LOAD (aclk -> bclk).  mw_en/mw_data is the mover's wide write port (gdn_state_axi
-- mw_en/mw_data, beats in order); mw_last marks the tag's last beat.  mw_room is REGISTERED
-- and conservative: '0' while the FIFO's write-side level (async_fifo w_level, itself an
-- over-estimate) is within 6 words of DEPTH, which covers the word the pairing register holds
-- and the beats the mover's registered RREADY still lets in.  A word written into a full FIFO
-- is a failure assertion, never a drop.
--
-- SAVE (bclk -> aclk).  The store side pushes words (sw_*) while sw_room (registered, same
-- slack).  The aclk side unpacks them into an 8-beat queue.  The mover (gdn_state_axi WIDE
-- save) requests a beat with mr_en and samples mr_data two aclk edges after the edge at which
-- it raised mr_en: this side pops the queue on the edge that SEES mr_en into r1, which drives
-- mr_data.  mr_avail is REGISTERED and promises a beat for the next request even though the
-- request raised on the same edge is not yet visible here: `n >= 2` after a cycle in which
-- mr_avail was '1', `n >= 1` after one in which it was '0'.
--
-- RESETS are the caller's (gdn_state_store), one per FIFO per side (pre-flight ruling P5), so
-- rtl/mv4i_tcore.vhd's order holds for BOTH FIFOs: each side clears its own pointers and its
-- synchronised copy of the other's, and each FIFO's read side leaves reset after its write
-- side has (see that file's RESETS header for the measured failure).  load_wrst (aclk) and
-- load_rrst (bclk) reset the load FIFO's writer (and the pairing register) and reader;
-- save_wrst (bclk) and save_rrst (aclk) the save FIFO's writer (and sw_room) and reader
-- (and the beat queue).  Two reset ports, one per domain, cannot give both FIFOs that order:
-- the aclk port would be the load WRITER's and the save READER's at once.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gdn_bxfer is
  generic(
    AXI_DW     : positive := 256;
    DEPTH      : positive := 16;      -- words of 2*AXI_DW; a power of two
    REPORT_LVL : boolean  := false    -- simulation: report the load FIFO's fill per tag
  );
  port(
    -- ---- mover side, aclk_a ----------------------------------------------
    aclk       : in  std_logic;
    load_wrst  : in  std_logic;       -- load FIFO write side (aclk)
    save_rrst  : in  std_logic;       -- save FIFO read side and beat queue (aclk)
    mw_en      : in  std_logic;
    mw_tag     : in  natural range 0 to 3;
    mw_last    : in  std_logic;
    mw_data    : in  std_logic_vector(AXI_DW-1 downto 0);
    mw_room    : out std_logic;
    mr_avail   : out std_logic;
    mr_en      : in  std_logic;
    mr_data    : out std_logic_vector(AXI_DW-1 downto 0);
    -- ---- store side, bclk ------------------------------------------------
    bclk       : in  std_logic;
    load_rrst  : in  std_logic;       -- load FIFO read side (bclk)
    save_wrst  : in  std_logic;       -- save FIFO write side and sw_room (bclk)
    lw_valid   : out std_logic;
    lw_tag     : out natural range 0 to 3;
    lw_half    : out std_logic;
    lw_data    : out std_logic_vector(2*AXI_DW-1 downto 0);
    lw_ready   : in  std_logic;
    sw_valid   : in  std_logic;
    sw_tag     : in  natural range 0 to 3;
    sw_half    : in  std_logic;
    sw_data    : in  std_logic_vector(2*AXI_DW-1 downto 0);
    sw_room    : out std_logic
  );
end entity;

architecture rtl of gdn_bxfer is
  constant FW : positive := 2*AXI_DW + 3;    -- data, half, 2-bit tag

  function pack(t : natural; h : std_logic; d : std_logic_vector) return std_logic_vector is
    variable v : std_logic_vector(FW-1 downto 0);
  begin
    v(2*AXI_DW-1 downto 0) := d;
    v(2*AXI_DW) := h;
    v(FW-1 downto 2*AXI_DW+1) := std_logic_vector(to_unsigned(t, 2));
    return v;
  end function;

  -- load
  signal l_wv  : std_logic := '0';
  signal l_wd  : std_logic_vector(FW-1 downto 0) := (others => '0');
  signal l_wr  : std_logic;
  signal l_lvl : integer range 0 to 2*DEPTH + 3;
  signal l_qv  : std_logic;
  signal l_qd  : std_logic_vector(FW-1 downto 0);
  signal lo    : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');
  signal lo_v  : std_logic := '0';
  signal room  : std_logic := '0';
  -- save
  signal s_wd  : std_logic_vector(FW-1 downto 0);
  signal s_wr  : std_logic;
  signal s_lvl : integer range 0 to 2*DEPTH + 3;
  signal s_qv, s_qr : std_logic;
  signal s_qd  : std_logic_vector(FW-1 downto 0);
  signal sroom : std_logic := '0';
  type bq_t is array (0 to 7) of std_logic_vector(AXI_DW-1 downto 0);
  signal bq    : bq_t := (others => (others => '0'));
  signal bq_rp, bq_wp : natural range 0 to 7 := 0;
  signal bq_n  : natural range 0 to 8 := 0;
  signal avail : std_logic := '0';
  signal r1    : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');
begin
  -- ================= LOAD, aclk: pair beats into words =================
  lpack : process(aclk)
  begin
    if rising_edge(aclk) then
      l_wv <= '0';
      if load_wrst = '1' then
        lo_v <= '0'; room <= '0';
      else
        if mw_en = '1' then
          if lo_v = '1' then
            l_wd <= pack(mw_tag, '0', mw_data & lo);
            l_wv <= '1';
            lo_v <= '0';
          elsif mw_last = '1' then
            l_wd <= pack(mw_tag, '1', (AXI_DW-1 downto 0 => '0') & mw_data);
            l_wv <= '1';
          else
            lo   <= mw_data;
            lo_v <= '1';
          end if;
        end if;
        if l_lvl >= DEPTH - 6 then room <= '0'; else room <= '1'; end if;
        assert not (l_wv = '1' and l_wr = '0')
          report "gdn_bxfer: a load word reached a full FIFO" severity failure;
      end if;
    end if;
  end process;
  mw_room <= room;

  lq : entity work.async_fifo
    generic map(W => FW, DEPTH => DEPTH, OUT_MARGIN => 3, FAST_POP => true)
    port map(wclk => aclk, wrst => load_wrst, w_valid => l_wv, w_data => l_wd, w_ready => l_wr,
             w_level => l_lvl, clr => '0', clr_done => open,
             rclk => bclk, rrst => load_rrst, q_valid => l_qv, q_data => l_qd, q_ready => lw_ready);
  lw_valid <= l_qv;
  lw_data  <= l_qd(2*AXI_DW-1 downto 0);
  lw_half  <= l_qd(2*AXI_DW);
  lw_tag   <= to_integer(unsigned(l_qd(FW-1 downto 2*AXI_DW+1)));

  -- ================= SAVE, bclk side: room =============================
  s_wd <= pack(sw_tag, sw_half, sw_data);
  sq_room : process(bclk)
  begin
    if rising_edge(bclk) then
      if save_wrst = '1' then
        sroom <= '0';
      else
        if s_lvl >= DEPTH - 6 then sroom <= '0'; else sroom <= '1'; end if;
        assert not (sw_valid = '1' and s_wr = '0')
          report "gdn_bxfer: a save word reached a full FIFO" severity failure;
      end if;
    end if;
  end process;
  sw_room <= sroom;

  sq : entity work.async_fifo
    generic map(W => FW, DEPTH => DEPTH, OUT_MARGIN => 3, FAST_POP => true)
    port map(wclk => bclk, wrst => save_wrst, w_valid => sw_valid, w_data => s_wd, w_ready => s_wr,
             w_level => s_lvl, clr => '0', clr_done => open,
             rclk => aclk, rrst => save_rrst, q_valid => s_qv, q_data => s_qd, q_ready => s_qr);

  -- ================= SAVE, aclk side: unpack, queue, serve =============
  s_qr <= '1' when bq_n <= 5 else '0';
  sunp : process(aclk)
    variable n  : integer range -1 to 10;
    variable wp : natural range 0 to 7;
  begin
    if rising_edge(aclk) then
      if save_rrst = '1' then
        bq_rp <= 0; bq_wp <= 0; bq_n <= 0; avail <= '0';
      else
        n := bq_n; wp := bq_wp;
        if mr_en = '1' then
          assert bq_n > 0
            report "gdn_bxfer: a save beat was requested from an empty queue" severity failure;
          r1    <= bq(bq_rp);
          bq_rp <= (bq_rp + 1) mod 8;
          n := n - 1;
        end if;
        if s_qv = '1' and s_qr = '1' then
          bq(wp) <= s_qd(AXI_DW-1 downto 0);
          wp := (wp + 1) mod 8; n := n + 1;
          if s_qd(2*AXI_DW) = '0' then
            bq(wp) <= s_qd(2*AXI_DW-1 downto AXI_DW);
            wp := (wp + 1) mod 8; n := n + 1;
          end if;
        end if;
        bq_wp <= wp;
        bq_n  <= n;
        -- avail = '1' last edge may have let the mover raise a request this edge that is
        -- not visible here yet: then one beat is spoken for.  avail = '0' last edge
        -- means no request can be in flight, so one beat suffices (else the last beat
        -- of an odd save would never be served: MEASURED in planning, 135 of 136).
        if (avail = '1' and n >= 2) or (avail = '0' and n >= 1) then
          avail <= '1';
        else
          avail <= '0';
        end if;
      end if;
    end if;
  end process;
  mr_avail <= avail;
  mr_data  <= r1;

  -- ================= simulation: the load FIFO's fill ==================
  glvl : if REPORT_LVL generate
    process(aclk)
      variable mx, low : natural := 0;
    begin
      if rising_edge(aclk) then
        if load_wrst = '0' then
          if l_lvl > mx then mx := l_lvl; end if;
          if room = '0' then low := low + 1; end if;
          if mw_en = '1' and mw_last = '1' then
            report "BXFER_LVL tag=" & integer'image(mw_tag) & " load_max=" & integer'image(mx)
                 & " room_low_cycles=" & integer'image(low) & " depth=" & integer'image(DEPTH);
            mx := 0; low := 0;
          end if;
        end if;
      end if;
    end process;
  end generate;
end architecture;
```

- [ ] **Step 2: Write `sim/tb_gdn_bxfer.vhd`:**

```vhdl
-- sim/tb_gdn_bxfer.vhd -- rtl/gdn_bxfer.vhd with two INDEPENDENT clocks (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 3.3, Review Focus 1).
-- APS/BPS are the aclk_a and bclk periods in ps, each clock from its own `after` (never a
-- divided clock, which lags a delta); BOFF delays bclk's first edge.  The wrappers sweep
-- 450/225 phase-aligned, 450/200, a 450/224.97 drift, and bclk faster than aclk.
--   LOAD: a mover model offers beats of tags 0..3 (counts NB0..NB3, odd ones end in a half
--         word), RREADY registered from mw_room exactly as gdn_state_axi's WIDE load
--         registers rrd_q; a store model takes words with lw_ready stalls and checks every
--         beat's tag, index and value.
--   SAVE: a store model pushes the same tags' words while sw_room; a mover model requests
--         beats while mr_avail with gdn_state_axi's WIDE save cadence (mr_en registered, the
--         beat sampled two edges after it was raised) and checks every beat.
-- FULL FILL (pre-flight ruling P11).  Each FIFO is driven to its guard and HELD there: the
-- reader stalls for long windows (load: 160 of every 512 bclk cycles; save: 300 of every
-- 1024 aclk cycles) while the writer runs at its full rate (the load mover sends a beat on
-- every RREADY edge in the first half of each 512 aclk cycles, 7 in 8 in the second half).
-- Coverage is ASSERTED: mw_room and sw_room must each stay low for at least 16 consecutive
-- writer cycles (the FIFO sat at the guard's plateau, the worst case the guard allows), and
-- mr_avail must fall.  The PASS line reports the most beats ever inside each crossing.
-- RELAXED (the attribution control of sim/mutants/b_bxfer_attr.json): neither reader stalls,
-- the load mover sends on every other edge only, the save store pushes 1 word in 3, and the
-- save mover never requests on two consecutive edges, so neither FIFO reaches its guard and
-- no request is ever in flight unseen; the bench then ASSERTS that mw_room and sw_room never
-- fell (after reset), so a guard mutant cannot act and must PASS.
-- RESETS (ruling P5): each FIFO's read side leaves reset after its write side.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;

entity tb_gdn_bxfer is
  generic(APS : natural := 2222; BPS : natural := 4444; BOFF : natural := 0;
          NB0 : positive := 400; NB1 : positive := 7; NB2 : positive := 33; NB3 : positive := 20;
          DEPTH : positive := 16; RELAXED : boolean := false);
end entity;

architecture sim of tb_gdn_bxfer is
  constant DW : positive := 256;
  type nb_t is array (0 to 3) of natural;
  constant NBS : nb_t := (NB0, NB1, NB2, NB3);
  signal aclk, bclk : std_logic := '0';
  signal load_wrst, load_rrst, save_wrst, save_rrst : std_logic := '1';
  signal running : boolean := true;
  signal mw_en, mw_last, mw_room, mr_avail, mr_en : std_logic := '0';
  signal mw_tag : natural range 0 to 3 := 0;
  signal mw_data, mr_data : std_logic_vector(DW-1 downto 0) := (others => '0');
  signal lw_valid, lw_half, lw_ready, sw_valid, sw_half, sw_room : std_logic := '0';
  signal lw_tag, sw_tag : natural range 0 to 3 := 0;
  signal lw_data, sw_data : std_logic_vector(2*DW-1 downto 0) := (others => '0');
  signal ld_done, sv_done : boolean := false;
  signal room_low, avail_low, sroom_low : natural := 0;
  signal room_run, sroom_run : natural := 0;          -- longest run of the guard held low
  signal ld_n, sv_n : natural := 0;
  -- beats inside each crossing: sent by its writer model minus taken by its reader model
  signal ld_sent, sv_sent : natural := 0;
  signal ld_occ, sv_occ : natural := 0;               -- the most ever

  function beat(t, i : natural) return std_logic_vector is
    variable v : std_logic_vector(DW-1 downto 0);
  begin
    for k in 0 to DW/32-1 loop
      v(k*32+31 downto k*32) := std_logic_vector(to_unsigned((t*65536 + i*97 + k*7919) mod 2**30, 32));
    end loop;
    return v;
  end function;
  -- a small LCG for stall patterns, one per process
  function lcg(x : natural) return natural is
  begin return (x * 1103 + 12345) mod 65536; end function;
begin
  aclk <= not aclk after (APS/2) * 1 ps when running else '0';
  bclkg : process
  begin
    wait for BOFF * 1 ps;
    while running loop
      bclk <= '1'; wait for (BPS/2) * 1 ps;
      bclk <= '0'; wait for (BPS - BPS/2) * 1 ps;
    end loop;
    wait;
  end process;
  -- each FIFO's read side leaves reset after its write side (ruling P5, R29)
  load_wrst <= '0' after 20 ns;
  load_rrst <= '0' after 40 ns;
  save_wrst <= '0' after 20 ns;
  save_rrst <= '0' after 40 ns;

  dut : entity work.gdn_bxfer
    generic map(AXI_DW => DW, DEPTH => DEPTH, REPORT_LVL => true)
    port map(aclk => aclk, load_wrst => load_wrst, save_rrst => save_rrst,
             mw_en => mw_en, mw_tag => mw_tag, mw_last => mw_last,
             mw_data => mw_data, mw_room => mw_room, mr_avail => mr_avail, mr_en => mr_en,
             mr_data => mr_data, bclk => bclk, load_rrst => load_rrst, save_wrst => save_wrst,
             lw_valid => lw_valid,
             lw_tag => lw_tag, lw_half => lw_half, lw_data => lw_data, lw_ready => lw_ready,
             sw_valid => sw_valid, sw_tag => sw_tag, sw_half => sw_half, sw_data => sw_data,
             sw_room => sw_room);

  -- ---- LOAD: the mover (aclk) -------------------------------------------
  mover_ld : process(aclk)
    variable t, i, cyc, run, sent : natural := 0;
    variable rrd : std_logic := '0';
    variable r : natural := 7;
    variable done_v : boolean := false;
    variable gap : boolean;
    variable armed : boolean := false;     -- room has been seen high once (after reset)
  begin
    if rising_edge(aclk) then
      mw_en <= '0'; mw_last <= '0';
      if load_wrst = '0' and not done_v then
        cyc := cyc + 1;
        if mw_room = '1' then armed := true; end if;
        if mw_room = '0' and armed then
          room_low <= room_low + 1;
          run := run + 1;
          if run > room_run then room_run <= run; end if;
        else
          run := 0;
        end if;
        r := lcg(r);
        -- full rate in the first half of every 512 cycles (the worst overshoot past the
        -- guard), 7 in 8 in the second; RELAXED: every other edge only
        if RELAXED then
          gap := (cyc mod 2) = 0;
        else
          gap := (cyc mod 512) >= 256 and (r mod 8) = 0;
        end if;
        if rrd = '1' and not gap then               -- an R beat this edge
          mw_en <= '1'; mw_tag <= t; mw_data <= beat(t, i);
          sent := sent + 1; ld_sent <= sent;
          if i = NBS(t) - 1 then mw_last <= '1'; end if;
          if i = NBS(t) - 1 then
            i := 0;
            if t = 3 then done_v := true; else t := t + 1; end if;
          else
            i := i + 1;
          end if;
        end if;
        rrd := mw_room;                             -- RREADY, registered as gdn_state_axi's
      end if;
    end if;
  end process;

  -- ---- LOAD: the store (bclk) -------------------------------------------
  store_ld : process(bclk)
    variable t, i, n, cyc : natural := 0;
    variable r : natural := 99;
    variable nb : natural;
  begin
    if rising_edge(bclk) then
      if load_rrst = '0' then
        r := lcg(r);
        cyc := cyc + 1;
        -- 1 in 4 random stalls, a 24-cycle stall in every 64, and a 160-cycle hold in every
        -- 512 that fills the FIFO to its guard and keeps it there (full fill, P11)
        if not RELAXED and ((r mod 4) = 0 or (cyc mod 64) < 24 or (cyc mod 512) < 160) then
          lw_ready <= '0';
        else
          lw_ready <= '1';
        end if;
        if lw_valid = '1' and lw_ready = '1' then
          assert lw_tag = t report "tb_gdn_bxfer: LOAD tag " & integer'image(lw_tag)
               & " expected " & integer'image(t) severity failure;
          if lw_half = '1' then nb := 1; else nb := 2; end if;
          for k in 0 to 1 loop
            if k < nb then
              assert lw_data((k+1)*DW-1 downto k*DW) = beat(t, i)
                report "tb_gdn_bxfer: LOAD MISMATCH tag " & integer'image(t) & " beat "
                     & integer'image(i) severity failure;
              n := n + 1;
              if i = NBS(t) - 1 then
                i := 0;
                if t = 3 then ld_done <= true; else t := t + 1; end if;
              else
                i := i + 1;
              end if;
            end if;
          end loop;
          ld_n <= n;
        end if;
      end if;
    end if;
  end process;

  -- ---- SAVE: the store (bclk) pushes tags 0..2 --------------------------
  store_sv : process(bclk)
    variable t, i, cyc, run, sent : natural := 0;
    variable done_v : boolean := false;
    variable r : natural := 31;
    variable armed : boolean := false;     -- sw_room has been seen high once (after reset)
  begin
    if rising_edge(bclk) then
      sw_valid <= '0';
      r := lcg(r);
      cyc := cyc + 1;
      if sw_room = '1' then armed := true; end if;
      if save_wrst = '0' and sw_room = '0' and armed then
        sroom_low <= sroom_low + 1;
        run := run + 1;
        if run > sroom_run then sroom_run <= run; end if;
      else
        run := 0;
      end if;
      -- a word in 1 of 3 cycles (the queue runs near empty, so mr_avail's rule is
      -- exercised), and every cycle in the first half of each 128 (so, with the mover's
      -- holds below, the save FIFO fills to its guard and stays there)
      if save_wrst = '0' and not done_v and sw_room = '1'
         and ((r mod 3) = 0 or (not RELAXED and (cyc mod 128) < 64)) then
        sw_valid <= '1'; sw_tag <= t;
        sw_data(DW-1 downto 0) <= beat(t, i);
        if i + 1 < NBS(t) then
          sw_data(2*DW-1 downto DW) <= beat(t, i + 1); sw_half <= '0';
          sent := sent + 2;
        else
          sw_data(2*DW-1 downto DW) <= (others => '0'); sw_half <= '1';
          sent := sent + 1;
        end if;
        sv_sent <= sent;
        if i + 2 >= NBS(t) then
          i := 0;
          if t = 2 then done_v := true; else t := t + 1; end if;
        else
          i := i + 2;
        end if;
      end if;
    end if;
  end process;

  -- ---- SAVE: the mover (aclk), gdn_state_axi's WIDE save cadence --------
  mover_sv : process(aclk)
    variable t, i, n : natural := 0;
    variable q1, q2 : std_logic := '0';
    variable r : natural := 5;
    variable issue : std_logic;
    variable left : natural := NB0 + NB1 + NB2;
    variable cyc : natural := 0;
  begin
    if rising_edge(aclk) then
      if save_rrst = '0' then
        cyc := cyc + 1;
        if mr_avail = '0' then avail_low <= avail_low + 1; end if;
        if q2 = '1' then
          assert mr_data = beat(t, i)
            report "tb_gdn_bxfer: SAVE MISMATCH tag " & integer'image(t) & " beat "
                 & integer'image(i) severity failure;
          n := n + 1; sv_n <= n;
          if i = NBS(t) - 1 then
            i := 0;
            if t = 2 then sv_done <= true; else t := t + 1; end if;
          else
            i := i + 1;
          end if;
        end if;
        r := lcg(r);
        issue := '0';
        if RELAXED then
          -- never on two consecutive edges: no request is ever in flight unseen
          if mr_avail = '1' and left > 0 and q1 = '0' then
            issue := '1'; left := left - 1;
          end if;
        -- every cycle it may, except 40 of every 96 (gdn_state_axi's credit runs out while
        -- HBM's W channel stalls) and a 300-cycle hold in every 1024 (full fill, P11)
        elsif mr_avail = '1' and left > 0 and (cyc mod 96) >= 40 and (cyc mod 1024) >= 300 then
          issue := '1'; left := left - 1;
        end if;
        q2 := q1; q1 := issue;
        mr_en <= issue;
      end if;
    end if;
  end process;

  -- ---- the most beats ever inside each crossing --------------------------
  occ : process(ld_sent, ld_n, sv_sent, sv_n)
  begin
    if ld_sent - ld_n > ld_occ then ld_occ <= ld_sent - ld_n; end if;
    if sv_sent > sv_n and sv_sent - sv_n > sv_occ then sv_occ <= sv_sent - sv_n; end if;
  end process;

  fin : process
  begin
    wait until ld_done and sv_done for 4 ms;
    assert ld_done and sv_done
      report "tb_gdn_bxfer: TIMEOUT load " & integer'image(ld_n) & " save "
           & integer'image(sv_n) severity failure;
    if RELAXED then
      assert room_low = 0 and sroom_low = 0
        report "tb_gdn_bxfer: RELAXED run reached a guard (room_low "
             & integer'image(room_low) & ", sroom_low " & integer'image(sroom_low)
             & "): the attribution control is not one" severity failure;
    else
      assert room_run >= 16
        report "tb_gdn_bxfer: mw_room never held low 16 cycles: the load FIFO was not filled "
             & "to its guard" severity failure;
      assert avail_low > 0
        report "tb_gdn_bxfer: mr_avail never fell: the save flow control was not exercised"
        severity failure;
      assert sroom_run >= 16
        report "tb_gdn_bxfer: sw_room never held low 16 cycles: the save FIFO was not filled "
             & "to its guard" severity failure;
    end if;
    report "tb_gdn_bxfer: PASS, load " & integer'image(ld_n) & " beats, save "
         & integer'image(sv_n) & " beats, room_low " & integer'image(room_low)
         & " (run " & integer'image(room_run) & "), avail_low " & integer'image(avail_low)
         & ", sroom_low " & integer'image(sroom_low) & " (run " & integer'image(sroom_run)
         & "), occupancy max load " & integer'image(ld_occ) & " save "
         & integer'image(sv_occ) & " beats, aclk " & integer'image(APS)
         & " ps, bclk " & integer'image(BPS) & " ps";
    running <= false;
    wait;
  end process;
end architecture;
```

- [ ] **Step 3: Write the three ratio rows.** The base bench's defaults are the card's ratio, phase-aligned (450/225); the wrappers pin generics only.

```vhdl
-- sim/tb_gdn_bxfer_r200.vhd -- sim/tb_gdn_bxfer.vhd at aclk_a 450 MHz, bclk 200 MHz (a slower bclk than the card's) (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 3.3).  Pins generics only.
library ieee;
use ieee.std_logic_1164.all;

entity tb_gdn_bxfer_r200 is
end entity;

architecture sim of tb_gdn_bxfer_r200 is
begin
  u : entity work.tb_gdn_bxfer
    generic map(APS => 2222, BPS => 5000);
end architecture;
```

```vhdl
-- sim/tb_gdn_bxfer_rdrift.vhd -- sim/tb_gdn_bxfer.vhd at aclk_a 450 MHz, bclk 224.97 MHz, first bclk edge 700 ps late (phase drift through every alignment) (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 3.3).  Pins generics only.
library ieee;
use ieee.std_logic_1164.all;

entity tb_gdn_bxfer_rdrift is
end entity;

architecture sim of tb_gdn_bxfer_rdrift is
begin
  u : entity work.tb_gdn_bxfer
    generic map(APS => 2222, BPS => 4445, BOFF => 700);
end architecture;
```

```vhdl
-- sim/tb_gdn_bxfer_rfast.vhd -- sim/tb_gdn_bxfer.vhd at aclk 225 MHz, bclk 450 MHz (bclk faster than aclk: the ratio inverted) (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 3.3).  Pins generics only.
library ieee;
use ieee.std_logic_1164.all;

entity tb_gdn_bxfer_rfast is
end entity;

architecture sim of tb_gdn_bxfer_rfast is
begin
  u : entity work.tb_gdn_bxfer
    generic map(APS => 4444, BPS => 2222);
end architecture;
```

- [ ] **Step 4: Run the four rows:**

```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t13 bash sim/regress.sh --only tb_gdn_bxfer --keep --jobs 1 > $BL/rg_t13.out 2>&1
grep -E '^(PASS|FAIL|ERROR|TIMEOUT|NOVERDICT) |^ OVERALL' $BL/rg_t13.out
```
Expected (MEASURED in planning, 2026-11-24, P5 and P11): four `PASS` lines, each `load 460 beats, save 440 beats, room_low N (run R), avail_low M, sroom_low K (run S), occupancy max load 21 save 28 beats, aclk A ps, bclk B ps` (planning: N/R/M/K/S = 557/315/130/403/161 at 2222/4444, 680/356/113/346/143 and save 29 at 2222/5000, 556/315/127/403/161 drift, 230/71/7/2256/655 at 4444/2222), and `OVERALL PASS 4`, each row under 2 s. `-gRELAXED=true` at 2222/4444 (the control's traffic): `room_low 0 (run 0), avail_low 395, sroom_low 0 (run 0), occupancy max load 9 save 14 beats`. No stop time is needed: the bench stops its own clocks, and its `fin` process times out at 2 ms of simulated time.

- [ ] **Step 5: Save as `$BL/edit_t13m.py`, run it from the repo root (`EDIT_T13M OK`):**

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 13: the crossing's teeth (pre-flight ruling P11).
b_bxfer, on the full-fill bench (default ratio 450/225):
  X1, X3   the spec's async-FIFO FULL off-by-one: the load (X1) and save (X3) room guard one
           level later (DEPTH - 6 -> DEPTH - 5).  Expected to SURVIVE: MEASURED in planning,
           the guard has headroom (the full-fill bench moves the most beats in the crossing by
           exactly one word per level and loses nothing until DEPTH + 3 on load, DEPTH + 2 on
           save), so a one-level shift is a margin change no value or overflow check can see.
           Kept as rows under their own names, so a change that makes them observable flips
           the table (finding P11).
  X1W, X3W the guard 9 levels late (DEPTH + 3), KILLED by the full-FIFO assertion.
  X2       the EMPTY off-by-one: mr_avail ignores the request in flight (n >= 1), KILLED by
           the empty-queue assertion.
  X1D, X2D, X3D  X1W, X2, X3W with that assertion disabled (X2D also widens bq_n and n so a
           range check cannot kill it): KILLED by the bench's own data check (LOAD/SAVE
           MISMATCH, LOAD tag, TIMEOUT), so the kill is not the in-RTL assertion alone.
b_bxfer_attr: the SAME rows on the RELAXED bench (neither FIFO reaches its guard, no request
in flight unseen; the bench asserts the guards never fell): every row expected PASS, the
surviving attribution control of every KILLED row (spec 3.4)."""
import json
DEPS = ["rtl/util_pkg.vhd", "rtl/async_fifo.vhd", "rtl/gdn_bxfer.vhd", "sim/tb_gdn_bxfer.vhd"]
F = "rtl/gdn_bxfer.vhd"
LROOM = "        if l_lvl >= DEPTH - 6 then room <= '0'; else room <= '1'; end if;\n"
LASRT = "        assert not (l_wv = '1' and l_wr = '0')\n"
SROOM = "        if s_lvl >= DEPTH - 6 then sroom <= '0'; else sroom <= '1'; end if;\n"
SASRT = "        assert not (sw_valid = '1' and s_wr = '0')\n"
AVAIL = "        if (avail = '1' and n >= 2) or (avail = '0' and n >= 1) then\n"
EASRT = "          assert bq_n > 0\n"
BQN = "  signal bq_n  : natural range 0 to 8 := 0;\n"
NV = "    variable n  : integer range -1 to 10;\n"
OFF = "assert true or not"
src = open(F).read()
i, j = src.index(BQN), src.index(AVAIL) + len(AVAIL)
SPAN = src[i:j]
assert src.count(SPAN) == 1
ROWS = [
    ("X1", "PASS", "load room guard one level late (the full off-by-one; survives, finding P11)",
     None, LROOM, LROOM.replace("DEPTH - 6", "DEPTH - 5")),
    ("X1W", "KILLED", "load room guard 9 levels late", "a load word reached a full FIFO",
     LROOM, LROOM.replace("DEPTH - 6", "DEPTH + 3")),
    ("X2", "KILLED", "mr_avail ignores the in-flight request (the empty off-by-one)",
     "a save beat was requested from an empty queue", AVAIL, "        if n >= 1 then\n"),
    ("X3", "PASS", "save room guard one level late (the full off-by-one; survives, finding P11)",
     None, SROOM, SROOM.replace("DEPTH - 6", "DEPTH - 5")),
    ("X3W", "KILLED", "save room guard 9 levels late", "a save word reached a full FIFO",
     SROOM, SROOM.replace("DEPTH - 6", "DEPTH + 3")),
    ("X1D", "KILLED", "X1W with the full-FIFO assertion disabled",
     "tb_gdn_bxfer: (LOAD MISMATCH|LOAD tag|TIMEOUT)",
     LROOM + LASRT, LROOM.replace("DEPTH - 6", "DEPTH + 3") + LASRT.replace("assert not", OFF)),
    ("X2D", "KILLED", "X2 with the empty-queue assertion disabled",
     "tb_gdn_bxfer: (SAVE MISMATCH|TIMEOUT)", SPAN,
     SPAN.replace(BQN, "  signal bq_n  : integer range -64 to 8 := 0;\n")
         .replace(NV, "    variable n  : integer range -64 to 10;\n")
         .replace(EASRT, "          assert true or bq_n > 0\n")
         .replace(AVAIL, "        if n >= 1 then\n")),
    ("X3D", "KILLED", "X3W with the full-FIFO assertion disabled",
     "tb_gdn_bxfer: (SAVE MISMATCH|TIMEOUT)",
     SROOM + SASRT, SROOM.replace("DEPTH - 6", "DEPTH + 3") + SASRT.replace("assert not", OFF)),
]
BASE = {"tb": "tb_gdn_bxfer", "deps": DEPS, "stop_time": "6ms", "timeout_s": 600,
        "pass_re": r"\(report note\): tb_gdn_bxfer: PASS, "}
for name, gen, attr in (("b_bxfer", [], False), ("b_bxfer_attr", ["-gRELAXED=true"], True)):
    t = dict(BASE, generics=gen, rows=[{"tag": "Z0", "expect": "PASS"}])
    for tag, expect, why, kill, old, new in ROWS:
        r = {"tag": tag, "file": F, "why": why, "old": old, "new": new}
        r["expect"] = "PASS" if attr else expect
        if r["expect"] == "KILLED":
            r["kill_re"] = kill
        t["rows"].append(r)
    with open("sim/mutants/%s.json" % name, "w") as f:
        json.dump(t, f, indent=1)
        f.write("\n")
print("EDIT_T13M OK")
```

- [ ] **Step 6: Run both tables (serial):**

```bash
for t in b_bxfer b_bxfer_attr; do
  MUTATE_ROOT=/mnt/storage/fk33_builds/scratch/blanes/mut python3 sim/mutate_rows.py sim/mutants/$t.json > $BL/mut_$t.log 2>&1
  echo "TABLE $t rc=$?"
done
grep -hE '^(MUTROW|MUTANTS_OK|MUTANTS_FAIL)' $BL/mut_b_bxfer*.log
```
Expected (MEASURED in planning, 2026-11-24, after pre-flight rulings P5 and P11, on the bench and the RTL above):
```
MUTROW Z0 PASS PASS control
MUTROW X1 PASS PASS load room guard one level late (the full off-by-one; survives, finding P11)
MUTROW X1W KILLED KILLED load room guard 9 levels late
MUTROW X2 KILLED KILLED mr_avail ignores the in-flight request (the empty off-by-one)
MUTROW X3 PASS PASS save room guard one level late (the full off-by-one; survives, finding P11)
MUTROW X3W KILLED KILLED save room guard 9 levels late
MUTROW X1D KILLED KILLED X1W with the full-FIFO assertion disabled
MUTROW X2D KILLED KILLED X2 with the empty-queue assertion disabled
MUTROW X3D KILLED KILLED X3W with the full-FIFO assertion disabled
MUTANTS_OK 9
MUTROW Z0 PASS PASS control
MUTROW X1 PASS PASS ...
MUTROW X1W PASS PASS ...
MUTROW X2 PASS PASS ...
MUTROW X3 PASS PASS ...
MUTROW X3W PASS PASS ...
MUTROW X1D PASS PASS ...
MUTROW X2D PASS PASS ...
MUTROW X3D PASS PASS ...
MUTANTS_OK 9
```
The kills, by their own lines (MEASURED): X1W `gdn_bxfer: a load word reached a full FIFO`; X2 `gdn_bxfer: a save beat was requested from an empty queue`; X3W `gdn_bxfer: a save word reached a full FIFO`; X1D `tb_gdn_bxfer: LOAD MISMATCH tag 0 beat 36`; X2D `tb_gdn_bxfer: SAVE MISMATCH tag 0 beat 54`; X3D `tb_gdn_bxfer: SAVE MISMATCH tag 0 beat 42`. The D rows answer "is the kill the in-RTL assertion only?": with each assertion disabled (and, for X2D, `bq_n` and `n` widened so a range check cannot do the killing either) the bench's own beat-by-beat data check still kills the defect. `b_bxfer_attr` is the surviving attribution control spec 3.4 asks for (P11: the rev 2 plan's attribution rows were expected KILLED, and X3 had none): the SAME nine mutations on the `RELAXED` traffic, where neither FIFO reaches its guard and no save request is ever in flight unseen (the bench asserts both), all PASS, so every kill above is the full-fill and back-to-back traffic reaching the mutated path, not the harness.

FINDING (P11), the spec's async-FIFO FULL off-by-one is unobservable, and why. MEASURED on the full-fill bench by sweeping each guard from `DEPTH - 5` to `DEPTH + 3` (`/mnt/storage/fk33_builds/scratch/bl/p11/sweep.sh`): every one-level shift moves the most beats inside the crossing by exactly one word and changes nothing else (load 21, 23, 25, ... 37 beats for `DEPTH - 6` .. `DEPTH + 2`, all PASS; save 28, 30, ... 42 for `DEPTH - 6` .. `DEPTH + 1`, all PASS); the first loss is at `DEPTH + 3` on load and `DEPTH + 2` on save (the full-fill bench moved the save boundary one level tighter than the rev 2 bench's `DEPTH + 3`). The guards are conservative by design: `w_level` already carries `OUT_MARGIN + 1` = 4 words over the true occupancy, and the guard stops the writer 6 levels below `DEPTH` on top of that, so the FIFO's memory never holds more than about half its 16 words, and the bench cannot drive the async FIFO to exactly `DEPTH` through `gdn_bxfer` at all (its writer obeys `mw_room`/`sw_room`, never `w_ready`). A one-level shift is therefore a margin change: no word is lost, no value moves, and no value or overflow check can see it. The only observable is the occupancy maximum itself (+2 beats per level, deterministic); pinning that number as a check would be a check fitted to one run and would fail every deliberate retune of the guard, so it is reported on every PASS line and not asserted. X1 and X3 stay in the table under their own names, expected PASS, so a change that makes them observable flips the table. The async FIFO's own full-flag off-by-one is `sim/mutate_async_fifo.sh`'s F1/F2, killed by `sim/tb_async_fifo.vhd`, which does fill it to `DEPTH`. The EMPTY off-by-one (X2) is observable and killed.

- [ ] **Step 6b: The new sources join the closures (P2).** Task 14's store instantiates `gdn_bxfer` (which needs `async_fifo`), so both join the rev 1 tables and `sim/bphase27.sh` now, in the task that adds them:

```bash
python3 $BL/edit_deps.py rtl/async_fifo.vhd rtl/util_pkg.vhd
python3 $BL/edit_deps.py rtl/gdn_bxfer.vhd rtl/async_fifo.vhd
bash $BL/deps_check.sh /mnt/storage/fk33_builds/scratch/blanes/deps_t13 sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json \
  sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json
python3 sim/check_elab_rows.py | tail -1
```
Expected (MEASURED in planning on the Tasks 1 to 8 tree with these files): two `EDIT_DEPS OK`, five `DEPS_ANALYSE_OK`; `ELABROWS PASS` with one more name and one more `on entities nothing instantiates` (`REPORT_LVL`: nothing in `rtl/` instantiates `gdn_bxfer` until Task 14, which adds its row, P7; MEASURED in planning).

- [ ] **Step 7: Commit**

```bash
git add rtl/gdn_bxfer.vhd sim/tb_gdn_bxfer.vhd sim/tb_gdn_bxfer_r200.vhd sim/tb_gdn_bxfer_rdrift.vhd sim/tb_gdn_bxfer_rfast.vhd sim/mutants/b_bxfer.json sim/mutants/b_bxfer_attr.json \
        sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json sim/bphase27.sh
git commit -m "B lever W: gdn_bxfer, one async-FIFO pair for the four movers (256 at aclk_a, 512 at bclk), a reset per FIFO per side, full-fill rows at four clock ratios; X1W, X2, X3W and their D rows KILLED, all nine survive the RELAXED control; the full off-by-one (X1, X3) recorded as unobservable"
```

---

### Task 14: The store under `CLK_SPLIT`: movers on `aclk`, memories on `bclk`, flow control, split mover rows

**Files:**
- Modify: `rtl/gdn_state_axi.vhd`, `rtl/gdn_state_store.vhd`, `sim/tb_bmover_phases.vhd`, `sim/regress.sh`
- Create: `sim/tb_bmover_phases_27b_x.vhd`, `sim/tb_bmover_phases_27b_xr2.vhd`, `sim/tb_bmover_phases_27b_xdrift.vhd`, `sim/tb_bmover_phases_xrst.vhd`, `sim/mutants/b_bsplit_rst.json`, `sim/mutants/b_bsplit_rst_attr.json`
- Modify (pre-flight P2, P7): `sim/elab_check_run.sh` (rows `x_rl`, `s_x27`, `s_xr27`); `sim/mutants/b_lanes16*.json`, `sim/mutants/b_nwide27*.json`, `sim/bphase27.sh` (`mv_tsync` joins the closures)

**Interfaces:**
- Consumes: Task 13's `gdn_bxfer`; Task 10's banks (`NB_ENG`) in `gdn_state_store`; `rtl/mv_tsync.vhd` (`sclk srst s_pulse dclk drst d_pulse`, unchanged at HEAD).
- Produces: `gdn_state_store` generics `CLK_SPLIT : boolean := false`, `XFER_REPORT : boolean := false` (the `gdn_bxfer` instance's `REPORT_LVL`, set only by `tb_bmover_phases`) and port `aclk : in std_logic := '0'` (when `CLK_SPLIT`, the four movers, the phase sequencer `seq` and the AXI 4:1 run on `aclk`; the memories, the st/se/cv/cw ports, `tok_adv`, the scalar registers and the job handshake stay on `clk`, which the caller drives with `bclk`); `gdn_state_axi` ports `mw_room`, `mr_avail` (R25); `tb_bmover_phases` generics `CLK_SPLIT`, `ACLK_PS`, `BCLK_PS`, `BOFF_PS`, `RST_MID` and the line `BMOVER_TOTAL_NS <ns>`.

Spec 2.4 (the state mover on `aclk_a`, the resident store on `bclk`, async FIFOs between them) and 3.3. Order of work: Step 1 is MEASURED in planning; Steps 2 to 4 are RTL the implementer writes to the contract below (not compiled in planning: the anchors are pinned at the tree Task 10 produces, the structure is fixed here, the values are the existing benches').

- [ ] **Step 1: The mover's flow control (MEASURED in planning).** Save as `$BL/edit_t14a.py`, run it (`EDIT_T14A OK`):

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 14 step 1: gdn_state_axi's flow control into the
crossing (R25).  `mw_room` gates the WIDE load's RREADY, `mr_avail` gates the WIDE save's
beat request.  Both default '1', so every existing instance and bench is unchanged."""
p = "rtl/gdn_state_axi.vhd"
s = open(p).read()
def rep(old, new):
    global s
    n = s.count(old)
    assert n == 1, "anchor x%d: %r" % (n, old[:70])
    s = s.replace(old, new)
rep("    mr_data : in  std_logic_vector(AXI_DW-1 downto 0) := (others => '0');\n",
    "    mr_data : in  std_logic_vector(AXI_DW-1 downto 0) := (others => '0');\n"
    "    -- Flow control from a clock crossing (rtl/gdn_bxfer.vhd, plan\n"
    "    -- 2026-11-23-b-lanes-nwide R25).  WIDE only.  `mw_room` low holds RREADY low\n"
    "    -- from the next edge (RREADY is registered, so one more beat may land: the\n"
    "    -- crossing's margin covers it).  `mr_avail` low holds back the next beat request.\n"
    "    -- Both default '1': no crossing, today's behaviour.\n"
    "    mw_room  : in  std_logic := '1';\n"
    "    mr_avail : in  std_logic := '1';\n")
rep("              rrd_q <= '1';\n              if r_rvalid = '1' and rrd_q = '1' then\n",
    "              rrd_q <= mw_room;\n              if r_rvalid = '1' and rrd_q = '1' then\n")
rep("              if rb_i < BEATS and wcred > 0 then\n",
    "              if rb_i < BEATS and wcred > 0 and mr_avail = '1' then\n")
open(p, "w").write(s)
print("EDIT_T14A OK")
```
```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t14a bash sim/regress.sh --only gdn_state --keep --jobs 1 > $BL/rg_t14a.out 2>&1
grep -E '^(PASS|FAIL|TIMEOUT|ERROR|NOVERDICT) |^ OVERALL' $BL/rg_t14a.out
```
Expected (MEASURED in planning on the Task 7 to 10 scratch tree): `tb_gdn_state_axi`, `tb_gdn_state_mem`, `tb_gdn_state_store` PASS, `OVERALL PASS 3`. Anchors: `rrd_q <= '1';` followed by the WIDE `if r_rvalid` line, the `mr_data` port line, and the WIDE save's `if rb_i < BEATS and wcred > 0 then` each occur once at `c6455e93` and after Task 10.

- [ ] **Step 2: `gdn_state_store` under `CLK_SPLIT` (the contract).** Add after `NWIDE`'s generic line (anchor `    NWIDE  : boolean := false\n  );\n`, once at HEAD):

```vhdl
    NWIDE  : boolean := false;
    -- plan 2026-11-23-b-lanes-nwide Task 14 (spec 2.4, R24, R25, R29).  When true, the four
    -- movers, the phase sequencer and the AXI 4:1 run on `aclk` (aclk_a, 450 MHz on the
    -- JC card); the memories and every gdn_block-facing port stay on `clk` (bclk).  The
    -- movers' beat-wide ports reach the memories through ONE rtl/gdn_bxfer.vhd (a 2-bit
    -- tag per word: 0 mantissas, 1 exponents, 2 conv taps, 3 constants).  Requires WIDE
    -- and NWIDE (no narrow mover port crosses).
    CLK_SPLIT : boolean := false
  );
```
and the port `aclk : in std_logic := '0';` after `rst` (anchor `    clk : in std_logic;\n    rst : in std_logic;\n` in `rtl/gdn_state_store.vhd`, once). Refusal beside the others: `constant bad_split_needs_wide_movers : natural := boolean'pos(not CLK_SPLIT or (WIDE and NWIDE)) - 1;` (natural range: -1 fails elaboration when the split lacks a wide mover).

The split itself is a generate pair around the four mover instances and `seq`:

- `gsplit0 : if not CLK_SPLIT generate` holds today's text unchanged (movers on `clk`, beat-wide ports straight to the memories).
- `gsplit1 : if CLK_SPLIT generate` holds:
  1. **Resets** (R29, in `rtl/mv4i_tcore.vhd`'s order, on `gdn_bxfer`'s four reset ports, pre-flight ruling P5): `ar1..ar3` synchronise `rst` into `aclk`; `arst` is `ar3` stretched 8 `aclk` cycles and drives the movers and `load_wrst` (the load FIFO's writer). `brst_w` is `rst` synchronised and stretched in `clk` (bclk) the same way and drives `save_wrst` (the save FIFO's writer). `load_rrst` (bclk) is held from `rst` until `arst` has been seen high and then low through a two-flop synchroniser into `clk` (the load FIFO's reader leaves reset after its writer); `save_rrst` (aclk) is the mirror, held until `brst_w` has been seen high and then low through a two-flop synchroniser into `aclk` (the save FIFO's reader leaves reset after its writer). Each FIFO's order is then independent of the other's, which two ports (one per domain) could not give: the aclk port would have been the load writer's and the save reader's reset at once.
  2. **The job handshake.** `load_start`/`save_start` cross `clk -> aclk` through two `mv_tsync` instances; `done` crosses back through one, `err` is a level re-registered twice into `clk` and read only with `done`. `layer`, `state_base`, `const_base` are QUASI-STATIC (held by `gdn_job_seq` from start to done; R26) and are read on `aclk` only after the start toggle has crossed. `busy` on `clk` is a local flop: set on the start, cleared on the crossed `done`, so `st_*` ownership (honoured only while `busy` is low) never depends on a synchronised level.
  3. **The movers** as today, `clk => aclk, rst => arst`, their `mw_*`/`mr_*` beat ports into one `gdn_bxfer` through a 4:1 on `sel` (the movers run strictly in sequence; R24): `mw_tag` is `sel`, `mw_last` is the mover's last beat (`mw_beat = BEATS-1`), `mw_room` and `mr_avail` go back to the mover that owns `sel` (the others see '1'; they are idle).
  4. **The store-side port engine** (`clk`), one process: on a LOAD it pops `lw_*` words and writes each memory's beat-wide port in beat order, counting beats per tag from 0 (the mantissa memory takes a 512-bit word per cycle: `gdn_state_mem`'s `WPB` is `512/WBITS` under the split; the exponent, conv-tap and constant memories keep their 256-bit beat ports and take a word in two cycles, `lw_ready` low on the first; a half word writes its low beat only). On a SAVE it reads the mantissa, exponent and conv-tap memories' beat ports in the same order and pushes `sw_*` words while `sw_room`, independently of the mover: the mover pulls what has crossed. No phase-start crossing is needed because both sides know the order and every tag's beat count from the generics. Under `NB_ENG > 1` the bank is selected from the beat index exactly as Task 10's unsplit decode does (one function, shared by both generates).
- The memories, `st_*`, `se_*`, `cv_*`, `cw_*`, `tok_adv` and the scalar registers do not move.

Read line 2 of `rtl/gdn_state_store.vhd` first (hand-written at `c6455e93`, MEASURED). Every existing instantiation is unchanged (both new names default).

- [ ] **Step 3: `tb_bmover_phases` with three clocks.** Add generics `CLK_SPLIT : boolean := false; ACLK_PS : natural := 10000; BCLK_PS : natural := 10000; BOFF_PS : natural := 0; RST_MID : natural := 0` and keep `clk` (anchor `  clk <= not clk after 5 ns;\n`, once) for the unsplit arm. Under `CLK_SPLIT` the bench makes `aclk` and `bclk` from two independent `after` statements (never a divided clock; `bclk`'s first edge delayed `BOFF_PS`), binds the store's `aclk` to `aclk` and `clk` to `bclk`, runs the slave model (`slave`, `acct`) on `aclk` and the job sequencer `u_js`, the block stand-in and `qcol_p` on `bclk`. `RD_LAT` counts `aclk` cycles (R30: 144 at 450 MHz is today's 40 at 125). The bench prints `BMOVER_TOTAL_NS <ns>` (job start to done on `bclk`, in ns) beside its cycle lines. `RST_MID > 0` asserts `rst` for 10 `bclk` cycles when the first load has moved `RST_MID` beats, then restarts the job from the top; every value check then runs on the restarted job (spec Review Focus 5: a reset with words in both FIFOs).

- [ ] **Step 4: The rows.** Four wrappers, generics only, all `NWIDE => true, CLK_SPLIT => true` with Task 10's 27B NB_ENG 3 generics (`tb_bmover_phases_27b_h3`'s list) unless stated:

| row | ACLK_PS / BCLK_PS / BOFF_PS | RD_LAT | purpose |
|---|---|---|---|
| `tb_bmover_phases_27b_x` | 2222 / 4444 / 0 | 144 | the card's ratio |
| `tb_bmover_phases_27b_xr2` | 2222 / 5000 / 0 | 144 | 450/200 (spec 3.3) |
| `tb_bmover_phases_27b_xdrift` | 2222 / 4445 / 700 | 144 | drift through every phase alignment |
| `tb_bmover_phases_xrst` | 2222 / 4444 / 0 | 40 | the bench's default (small) shape at NB_ENG 2, `RST_MID => 37` |

Add the three 27B rows to `tb_big_stack`'s case in `sim/regress.sh` (beside `sim:tb_bmover_phases_27b_h3`, Task 10) and nothing else. Then:
```bash
ulimit -s unlimited
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t14 bash sim/regress.sh --only tb_bmover_phases --keep --jobs 1 > $BL/rg_t14.out 2>&1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t14s bash sim/regress.sh --only gdn_state --keep --jobs 1 > $BL/rg_t14s.out 2>&1
grep -E '^(PASS|FAIL|TIMEOUT|ERROR|NOVERDICT) |^ OVERALL' $BL/rg_t14.out $BL/rg_t14s.out
```
Expected: every `tb_bmover_phases*` row PASS (rev 1's three, `tb_bmover_phases`, `_27b`, `_27b_ctl`; Task 10's `_27b_h3`; the four above) and the three `gdn_state` rows PASS. ESTIMATE 2 to 4 min and 5 to 6 GB per 27B split row; check swap before starting beside anything else. Record each split row's `BMOVER_TOTAL_NS` and the `BXFER_LVL load_max` lines (`REPORT_LVL => true` in the store's `gdn_bxfer` under the bench only, through a store generic `XFER_REPORT : boolean := false`): `load_max` must stay below `DEPTH - 6 + 9` (the X1W boundary Task 13 measured on its full-fill bench: the load guard first loses a word at `DEPTH + 3`), else the margin is thinner on the real mover than on the bench model and `DEPTH` goes to 32.

- [ ] **Step 5: The reset-order teeth.** `sim/mutants/b_bsplit_rst.json` on `tb_bmover_phases_xrst`: Z0 PASS; R1 (`load_rrst` in `gsplit1` bound to `rst` directly instead of the held reset, so the load FIFO's reader leaves reset before its writer has cleared) KILLED by the bench's value checks; R2 (the save FIFO's write side not reset: `save_wrst => '0'` on `gdn_bxfer`; with P5's separate ports this mutates the save writer alone and leaves the load reader's order intact) KILLED. The tables' `deps` list `rtl/util_pkg.vhd`, `rtl/mv_tsync.vhd`, `rtl/async_fifo.vhd`, `rtl/gdn_bxfer.vhd`, `rtl/gdn_eng_pkg.vhd`, then Task 4's `BMV_DEPS` from `rtl/gdn_conv_tap_mem.vhd` on (the order `sim/mutants/b_nwide27.json` has after Step 5b). `sim/mutants/b_bsplit_rst_attr.json`: the same R1 and R2 on a wrapper with `RST_MID => 0` expected PASS (without a reset while words are in flight the ordering is unobservable: the kill is attributable to the mid-job reset). Anchors are the two port-map lines Step 2 writes (`load_rrst => ...` and `save_wrst => ...`), each once; write them into the JSON after Step 2 and check `MUTANTS_OK 3` and `MUTANTS_OK 3`. If R1 survives with `RST_MID => 37`, move `RST_MID` until the load FIFO holds words at the reset (the `BXFER_LVL` report says when) before concluding anything.

- [ ] **Step 5b: Elaboration rows for this task's booleans (P7) and `mv_tsync` in the closures (P2).** `CLK_SPLIT` and `XFER_REPORT` are new booleans on `gdn_state_store` whose true arm no `rtl/` map gives yet, and `gdn_bxfer`'s `REPORT_LVL` becomes reachable (the store instantiates it) with its true arm mapped only through `XFER_REPORT`: without rows the gate's `elabrows` row goes red at this boundary (MEASURED in planning by a text-level reconstruction of this task's declarations: `ELABROWS: ... CLK_SPLIT ... REPORT_LVL ... XFER_REPORT ... never synthesised: true`). No exemption (spec 3.7): a row each. Save as `$BL/edit_elab14.py`:

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 14 (pre-flight ruling P7): an elaboration row for each
boolean generic this task adds or makes reachable, so the gate's elabrows row stays green
at this task's boundary with no new exemption (spec 3.7).  x_rl: gdn_bxfer REPORT_LVL true
(the store instantiates it from now on); s_x27: the store at Task 10's s_h27 generics with
CLK_SPLIT true (the card's arm; was Task 15's row); s_xr27: the same with XFER_REPORT true.
Anchors are Task 10's lines, each once.  Rows run in Task 17."""
import re
import sys

P = "sim/elab_check_run.sh"
s = open(P).read()
m = re.search(r'^    s_h27\)    echo "([^"]+)";;\n', s, re.M)
if not m or s.count(m.group(0)) != 1:
    sys.exit("ANCHOR s_h27 row_gen line not found once")
g = m.group(1)
for old, new in [
    ("    s_h27) echo gdn_state_store;;\n",
     "    s_h27) echo gdn_state_store;;\n    s_x27|s_xr27) echo gdn_state_store;;\n"
     "    x_rl) echo gdn_bxfer;;\n"),
    (m.group(0),
     m.group(0) + '    s_x27)    echo "' + g + ' CLK_SPLIT=true";;\n'
     '    s_xr27)   echo "' + g + ' CLK_SPLIT=true XFER_REPORT=true";;\n'
     '    x_rl)     echo "AXI_DW=256 DEPTH=16 REPORT_LVL=true";;\n'),
    ('d_bh2 d_bh4 g_h27 s_h27}"\n', 'd_bh2 d_bh4 g_h27 s_h27 x_rl s_x27 s_xr27}"\n'),
]:
    if s.count(old) != 1:
        sys.exit("ANCHOR %r matched %d" % (old[:50], s.count(old)))
    s = s.replace(old, new)
open(P, "w").write(s)
print("EDIT_ELAB14 OK")
```

```bash
python3 $BL/edit_elab14.py
bash -n sim/elab_check_run.sh && echo ELAB_SYNTAX_OK
python3 sim/check_elab_rows.py | tail -1
python3 $BL/edit_deps.py rtl/mv_tsync.vhd rtl/util_pkg.vhd
bash $BL/deps_check.sh /mnt/storage/fk33_builds/scratch/blanes/deps_t14 sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json \
  sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json sim/mutants/b_bsplit_rst.json sim/mutants/b_bsplit_rst_attr.json
```
Expected: `EDIT_ELAB14 OK`, `ELAB_SYNTAX_OK`, `ELABROWS PASS ... 13 exempt ...` (MEASURED in planning on the reconstruction: `ELABROWS PASS: 56 boolean generic names, 32 with an arm no synthesiser has been given, all accounted for (12 elaboration rows, 2 OOC-covered, 13 exempt, 5 ...)`; the counts on the real tree may differ, `13 exempt` may not); `EDIT_DEPS OK rtl/mv_tsync.vhd after rtl/util_pkg.vhd`; seven `DEPS_ANALYSE_OK` (MEASURED in planning for the rev 1 four and `bphase27.sh` with all four new sources in place). The rows run in Task 17; `s_x27` was Task 15's and moves here because `CLK_SPLIT` lands here.

- [ ] **Step 6: Commit**

```bash
git add rtl/gdn_state_axi.vhd rtl/gdn_state_store.vhd sim/tb_bmover_phases.vhd sim/regress.sh \
        sim/tb_bmover_phases_27b_x.vhd sim/tb_bmover_phases_27b_xr2.vhd sim/tb_bmover_phases_27b_xdrift.vhd \
        sim/tb_bmover_phases_xrst.vhd sim/mutants/b_bsplit_rst.json sim/mutants/b_bsplit_rst_attr.json \
        sim/elab_check_run.sh sim/bphase27.sh sim/mutants/b_lanes16.json sim/mutants/b_lanes16_attr.json \
        sim/mutants/b_nwide27.json sim/mutants/b_nwide27_attr.json
git commit -m "B lever W: the store's movers on aclk behind gdn_bxfer (CLK_SPLIT), mw_room/mr_avail, split mover rows at three ratios and a mid-job reset, reset-order teeth"
```

---

### Task 15: `gdn_bsplit`: the split B with the adapter on clk_core, `b_nfx`, `B_CLK_SPLIT` on the card top

**Files:**
- Create: `rtl/gdn_bsplit.vhd`, `rtl/b_nfx.vhd`, `sim/tb_llama_top_bsplit.vhd`, `sim/tb_llama_top_bsplit_r200.vhd`, `sim/tb_llama_top_bsplit_c100.vhd`, `sim/tb_llama_top_bsplit_rst.vhd`, `sim/mutants/b_bsplit_top_rst.json`, `sim/mutants/b_bsplit_top_rst_attr.json` (P13)
- Modify: `rtl/llama_top.vhd` (generator INPUT), `sim/ooc_gdnadapt_extract.py`, `sim/tb_llama_top.vhd`, `sim/regress.sh`, `sim/elab_check_run.sh`; regenerate `rtl/fk33_llama_top.vhd`, `rtl/ooc_gdnadapt_top.vhd`, and `hw/fk33/rtl/fk33_card.vhd` through `hw/fk33/gen_fk33_card.py` (P8; the JC files too if `gen_jc_card.py --check` says they moved)

**Interfaces:**
- Consumes: Task 14's store; Task 10's `B_NB_ENG`; `rtl/act_mem_dp.vhd` (the a450 dual-clock BRAM); `rtl/mv_tsync.vhd`; `rtl/async_fifo.vhd`.
- Produces: `llama_top` generic `B_CLK_SPLIT : boolean := false` and ports `b_aclk, b_bclk : in std_logic := '0'` (the bst_* master is on `b_aclk` under the split); entity `gdn_bsplit` (Task 20 instantiates it); entity `b_nfx`; `tb_llama_top` generics `B_CLK_SPLIT`, `ACLK_HALF`, `BCLK_HALF`, `BCLK_OFF` and `RST_PULSE_AT` (Step 4; `CLK_HALF` stays a constant, pre-flight P14 removed the `CLK_HALF_G` this line used to name, which no step defined).

R37: the split B is an entity, not a third arm of `gb_real`. `gb_real` keeps its text under `if not B_BEHAV and not B_CLK_SPLIT generate`, and the extractor's `START_RE` (`^  gb_real : if not B_BEHAV generate\s*$`, `sim/ooc_gdnadapt_extract.py`, MEASURED once) follows the new line, so `rtl/ooc_gdnadapt_top.vhd` stays the unsplit block (the OOC seam measurements stay comparable).

- [ ] **Step 1: `rtl/gdn_bsplit.vhd` (the contract).** Generics: the `ooc_gdnadapt` entity's generic list verbatim, as Task 10 left it, and nothing added (pre-flight ruling P9: Task 10's extractor template already declares `B_NB_ENG`, so adding it again would declare it twice). That list is `SHAPE MANT_W EXP_W EPOCH_W NVOP C_MAXPOS STRICT B_BEHAV B_SRC_REAL B_STATE_AXI B_CONST_HBM B_CONV_LANES B_RECUR_LANES B_RECUR_SLOTS B_L2_LANES B_SILU_LANES B_RMS_LANES B_NWIDE AW RW MAXROWS_OVR` (MEASURED in the replay tree after Task 1, which adds `B_NWIDE`; HEAD lacks it) plus Task 10's `B_NB_ENG` (default 1, P4). Ports: the `ooc_gdnadapt` port list verbatim (the seam that the extractor already maintains and the gate's `gdnstale` row keeps honest) plus `b_aclk, b_bclk : in std_logic`. Inside, three domains:
  - **clk (the adapter).** `gb_real`'s `bp` process with its buffers moved out (R26): `qkv_b`, `alp_b`/`bet_b` and `zbw` become `act_mem_dp` instances written on `clk` by the existing element loops and read on `b_bclk` by the block's ports; `ybs` becomes an `act_mem_dp` written on `b_bclk` by `y_emit` and read on `clk` in `S_DRAIN` with one element of prefetch. The job values (`b_layer`, `b_tk0`, `z_exp`, `alp_e`, `bet_e`, `qkv_exp(0..2)`) are registers held from the start toggle to the next; `b_yexp` and the error bits come back the same way with the done toggle. `b_start` becomes a toggle (`mv_tsync` into `b_bclk`); the done pulse returns through another.
  - **b_bclk.** The block (`gdn_block`, `NB_ENG => B_NB_ENG`), `gdn_job_seq`, the store's memory side, and the capture sequencer of R27: on the crossed start it performs the three `gdn_exp_capture` handshakes (S_CAPW/S_CAPR's order, from the quasi-static `qkv_exp`) and then pulses the block's start. `b_seq_rst` and `tok_adv` arrive as sticky flags with the next start and are applied first.
  - **b_aclk.** The store's movers (Task 14, `CLK_SPLIT => true, aclk => b_aclk`) and the `bst_*` AXI master.
  - **Resets** (R29): `rst` (clk_core) synchronised into `b_bclk` (`br1..br3`) and `b_aclk` (`ar1..ar3`), each crossing reset in `mv4i_tcore`'s order.
  - Refusal: `bad_bsplit_needs_wide_movers` when `not B_NWIDE` (the split store requires it).

- [ ] **Step 2: `rtl/b_nfx.vhd` (R18).** The norm-gain fetch (`nf_*`, clk_core) reaches the store's read master, now on `b_aclk`, through an AR `async_fifo` (clk_core to aclk_a, 33 + 8 bits) and an R `async_fifo` (aclk_a to clk_core, 256 + 2 + 1 bits), `want`/`own` through two-flop synchronisers. In `rtl/llama_top.vhd`, a new arm `gnmx : if B_CLK_SPLIT and NORM_HBM generate` holds `gnm`'s mux and its owed-burst counter on `b_aclk`, fed by `b_nfx`; `gnp`/`gnm` keep their text under `not B_CLK_SPLIT` (the anchor is `gnm`'s generate line, once at HEAD, MEASURED in planning at `rtl/llama_top.vhd:1730`).

- [ ] **Step 3: `rtl/llama_top.vhd`.** Add `B_CLK_SPLIT : boolean := false` after `B_NB_ENG` (Task 10's line), the ports `b_aclk, b_bclk : in std_logic := '0'` after `rst` (anchor `    clk : in std_logic;\n    rst : in std_logic;\n` in `rtl/llama_top.vhd`, MEASURED once), change `gb_real`'s generate line to `  gb_real : if not B_BEHAV and not B_CLK_SPLIT generate`, and add after `gb_real`'s end:
```vhdl
  gb_split : if not B_BEHAV and B_CLK_SPLIT generate
    u_bsplit : entity work.gdn_bsplit
      generic map( <the ooc_gdnadapt generic names as Task 10 left them, B_NB_ENG among them, each => itself> )
      port map( <the ooc_gdnadapt port names, each => the llama_top signal of the same name
                 (the extractor's SSPORTS table is the list)>, b_aclk => b_aclk, b_bclk => b_bclk );
  end generate gb_split;
```
Update `sim/ooc_gdnadapt_extract.py`'s `START_RE` to the new line and regenerate both generated files (`python3 tools/gen_cardtop.py`, `python3 sim/ooc_gdnadapt_extract.py rtl/llama_top.vhd rtl/ooc_gdnadapt_top.vhd`); `tools/gen_cardtop.py --check --bench` must print `GEN_CARDTOP_CHECK: OK` and the `gdnstale` row must PASS. `rtl/fk33_llama_top.vhd` gains the two ports; Task 16 keeps them off every wrapper that does not ask (R34).

- [ ] **Step 4: `sim/tb_llama_top.vhd`.** Generics `B_CLK_SPLIT : boolean := false`, `B_NB_ENG` (Task 10), `ACLK_HALF : time := 0.5 ns`, `BCLK_HALF : time := 0.5 ns`, `BCLK_OFF : time := 0 ns`. Two clocks from independent statements beside `clk` (anchor `  clk <= not clk after CLK_HALF when running else '0';\n`, once), the DUT's `b_aclk`/`b_bclk` bound to them, `B_CLK_SPLIT` passed through. `bst_slave` (anchor `  bst_slave : process(clk) is`, once) runs on `b_aclk` when split (a second process under a generate, text otherwise identical: the bench's latency counts then mean `b_aclk` cycles, R30). `CLK_HALF` stays a constant (0.5 ns; the bench's `CAP_SETTLE < CLK_HALF` assertion reads it), so the clk_core-at-100 row scales the other two instead. `RST_PULSE_AT : natural := 0` (P13, Review Focus 5): 0 keeps the bench's 10-cycle `rst` before every run (`for i in 0 to 9 loop`, anchor once at HEAD); n > 0 replaces the reset before runs 1 .. NRUNS-1 by a ONE-cycle `rst` pulse issued n `clk` cycles after the previous run's last `tok_ack`, with B idle (run 0 keeps the 10 cycles). A one-cycle `clk_core` reset is the case `gdn_bsplit`'s stretched synchronised resets exist for: it is shorter than the `b_aclk`/`b_bclk` synchronisers' delay.

- [ ] **Step 5: The rows.** All are `tb_llama_top_bconst_normhbm`'s generics (MEASURED list: `BLOCKS 4, ATTN_INT 4, NRUNS 1, NTOK 3, C_REAL, ATTN_HD 16, NORM_REAL, W_IMAGE llama_top_w_b4_pool.hex, MAXPOS 8, B_STATE_AXI, B_SRC_REAL, B_CONST_HBM, B_CONST_IMAGE, NORM_W_IMAGE, NORM_HBM, EXP_X0 10278, EXP_XSUM 68620, EXP_XALL 18522, EXP_STEPH 61131`) plus `B_NWIDE => true, B_RECUR_LANES => 16` where the bench shape admits it (else 4), `B_NB_ENG => 2` (R19: the bench's KH 2, VH 4), `B_CLK_SPLIT => true`:

| row | clk / aclk / bclk half-periods | NRUNS | purpose |
|---|---|---|---|
| `tb_llama_top_bsplit` | 0.5 / 0.139 / 0.278 ns | 1 | 125/450/225 |
| `tb_llama_top_bsplit_r200` | 0.5 / 0.139 / 0.3125 ns | 1 | 125/450/200 |
| `tb_llama_top_bsplit_c100` | 0.5 / 0.111 / 0.222 ns | 1 | 100/450/225 as ratios (clk_core slowest) |
| `tb_llama_top_bsplit_rst` | as `tb_llama_top_bsplit`, `RST_PULSE_AT => 1` | 2 | a ONE-cycle reset between runs, B idle, three domains (Review Focus 5); run 2 must reproduce run 1 |

The `EXP_*` landmarks are VALUES: a split that changes no number passes them unchanged, which is the bit-exact statement at the integration level (token 0 and tokens 1, 2 with carried state, NTOK 3). Then:
```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t15 bash sim/regress.sh --only tb_llama_top --keep --jobs 1 > $BL/rg_t15.out 2>&1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t15b bash sim/regress.sh --only gdnstale --keep --jobs 1 > $BL/rg_t15b.out 2>&1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t15c bash sim/regress.sh --only cardtop --keep --jobs 1 > $BL/rg_t15c.out 2>&1
grep -E '^(PASS|FAIL|TIMEOUT|ERROR|NOVERDICT) |^ OVERALL' $BL/rg_t15*.out
```
Expected: every `tb_llama_top*` row PASS (the 17 at HEAD, MEASURED by listing `sim/tb_llama_top*.vhd` at `c6455e93` plus rev 1; Task 10's `_bh2`; the four above), `gdnstale` and `cardtop` PASS. ESTIMATE the split rows at `tb_llama_top_bconst_normhbm`'s time plus 20% each.

- [ ] **Step 5b: The reset teeth at the integration level (P13, Review Focus 5).** `sim/mutants/b_bsplit_top_rst.json` on `tb_llama_top` with `tb_llama_top_bsplit_rst`'s generics: Z0 PASS; RR1 (`gdn_bsplit`'s `b_bclk`-side crossing read resets bound to plain `rst` instead of the held, synchronised ones Step 1 writes, so a reader leaves reset before its writer has cleared) KILLED by the bench's landmarks (`kill_re` the `EXP_*` mismatch lines of `sim/tb_llama_top.vhd`, never a timeout alone). `sim/mutants/b_bsplit_top_rst_attr.json`: the same RR1 with `RST_PULSE_AT => 0` (the bench's 10-cycle reset, longer than the synchronisers' delay), expected PASS: the kill is attributable to the one-cycle pulse. `deps`: the `tb_llama_top` closure `sim/regress.sh` analyses for that row (read it from the kept run directory's `log`), with `rtl/gdn_bsplit.vhd` as the mutated file; its anchor is the read-reset port-map line Step 1 writes, once. Expect `MUTANTS_OK 2` twice. If RR1 survives at `RST_PULSE_AT => 1`, sweep `RST_PULSE_AT` (1, 2, 3, 5, 8) before concluding; a survivor at every value is reported under its own name (the synchronisers absorb a one-cycle pulse at this ratio), with the sweep, and the Review Focus 5 line is then carried by Task 14's mid-job R1.

- [ ] **Step 5c: The card wrapper, regenerated (P8).** `rtl/fk33_llama_top.vhd` gained `b_aclk`, `b_bclk`, so `hw/fk33/rtl/fk33_card.vhd` (`tools/gen_bd_wrapper.py` over it) is stale until regenerated, and the gate's `fk33card` row (`gen_fk33_card.py --check`) would be red between this task and Task 16:
```bash
env -u FK33_A_LEVERS -u FK33_A_ROWS_IF -u FK33_B_LEVERS -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL \
  python3 hw/fk33/gen_fk33_card.py > $BL/gen_fk33_card_t15.log 2>&1; echo "rc=$?"
sed -i 's#/home/orencollaco/GitHub/llama.vhdl-blanes/hw/fk33/gen/#/home/orencollaco/GitHub/llama.vhdl/hw/fk33/gen/#' hw/fk33/rtl/fk33_card.vhd
git diff -U0 hw/fk33/rtl/fk33_card.vhd | grep -E '^[-+]' | grep -vE '^(\+\+\+|---)'
env -u FK33_A_LEVERS -u FK33_A_ROWS_IF -u FK33_B_LEVERS -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL \
  python3 hw/fk33/gen_fk33_card.py --check | tail -1
env -u JC_A_CLK_SPLIT -u JC_A_LEVERS -u JC_A_TILED -u JC_B_LEVERS -u JC_CLK_CORE_MHZ -u JC_LINK_RATE -u JC_LINK_REFCLK \
    -u FK33_A_LEVERS -u FK33_B_LEVERS -u FK33_MODEL python3 hw/jc/card/gen_jc_card.py --check | tail -1
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t15f bash sim/regress.sh --only fk33card --keep --jobs 1 \
  | grep -E '^(PASS|FAIL|ERROR|TIMEOUT|NOVERDICT) |^ OVERALL'
```
Expected: `rc=0`; `PASS sim:fk33card`, `OVERALL PASS 1`; the diff is the wrapper's two new input ports and their pass-through to the inner instance, and nothing else (a `C_QKN_IMAGE` path line means the fold missed, R11); `FK33_CARD_CHECK: OK`. If `gen_jc_card.py --check` is not `JCCARD_CHECK: PASS` (the JC files read the wrapper's port list), regenerate the JC files from committed HEAD after this task's commit, exactly as Task 5 Step 6 does, in this task. Task 16's `--omit` then takes the two ports back off every wrapper that does not ask for them (R34).
- [ ] **Step 6: Elaboration rows** (added now, run in Task 17; R13). In `sim/elab_check_run.sh` beside Task 10's rows: `d_bsx` (`$DCARD B_RECUR_LANES=16 B_NWIDE=true B_NB_ENG=2 B_CLK_SPLIT=true`, expect pass), `d_bsxnw0` (the same with `B_NWIDE=false`, expect FAIL: `bad_bsplit_needs_wide_movers`), `b_x27` (`gdn_bsplit` at the 27B shape, NB_ENG 3, expect pass). (`s_x27`, the store with `CLK_SPLIT=true`, moved to Task 14, the task that adds `CLK_SPLIT`, P7.) `python3 sim/check_elab_rows.py | tail -1` must still print `ELABROWS PASS` with `13 exempt` (the new boolean `B_CLK_SPLIT` has its true arm in `d_bsx`).

- [ ] **Step 7: Commit**

```bash
git add rtl/gdn_bsplit.vhd rtl/b_nfx.vhd rtl/llama_top.vhd rtl/fk33_llama_top.vhd rtl/ooc_gdnadapt_top.vhd \
        sim/ooc_gdnadapt_extract.py sim/tb_llama_top.vhd sim/tb_llama_top_bsplit.vhd sim/tb_llama_top_bsplit_r200.vhd \
        sim/tb_llama_top_bsplit_c100.vhd sim/tb_llama_top_bsplit_rst.vhd sim/regress.sh sim/elab_check_run.sh \
        sim/mutants/b_bsplit_top_rst.json sim/mutants/b_bsplit_top_rst_attr.json hw/fk33/rtl/fk33_card.vhd
git commit -m "B lever W: gdn_bsplit (adapter on clk_core, block on bclk, movers on aclk_a), b_nfx, B_CLK_SPLIT on the card top, integration rows at three clock ratios and across a reset"
```

---

### Task 16: The card generators: `bclk`, the grant on aclk_a, C behind converters, `JC_B_NB_ENG`, STRAY-NEXTJOB

**Files:**
- Modify: `hw/fk33/gen_fk33_card.py`, `hw/fk33/gen_pcieep.py`, `tools/gen_bd_wrapper.py`, `hw/jc/card/gen_jc_card.py`, `hw/jc/card/run_card.sh`, their `test_*.py` (Task 5's falsified tests by name, Step 5)
- Create: `hw/jc/card/results/cprobe_<date>/cprobe.txt` (Step 0); scratch `$BL/cprobe.tcl`
- Regenerate: `hw/fk33/rtl/fk33_card.vhd` (fold the path back, R11), `hw/jc/card/jc_card_bd.tcl`, `jc_card.xdc`, `jc_card_top.vhd` (stamp rows only)

**Interfaces:**
- Consumes: Task 5's `JC_B_LEVERS`/`FK33_B_LEVERS` and its tests; Task 15's `B_CLK_SPLIT`, `b_aclk`, `b_bclk`; Step 0's own probe.
- Produces: under `JC_B_LEVERS=1`: `clk_wiz_a/clk_out2` at 225.000 (`bclk`), `card/b_aclk` on `ACLK_A`, `card/b_bclk` on `bclk`, `bcgrant` clocked by `ACLK_A` with `rstn` on `ACLK_A_RSTN`, no `bc_cdc0`/`bc_cdc1`, three `axi_clock_converter` cells `bc_cc0`, `bc_cc1` (C's two read masters) and `bc_ccw` (C's write master) between the card (clk_core) and the grant (aclk_a), `c_req` the OR of the converters' M-side VALIDs (R28); `JCCARD_B_NB_ENG <n>` and `jc_b_nb_eng=<n>` in PROVENANCE (P14); `CPROBE_JOIN intf|net ok|FAIL` recorded (P6, read by Task 20); `FK33_B_NB_ENG` default 1, `JC_B_NB_ENG` default 3 under the switch (P4); with the switch off, every generated file unchanged byte for byte.

- [ ] **Step 0: The converter-to-grant join, probed before anything is written (pre-flight ruling P6; one Vivado, block design only, non-hardware).** Step 3 item 4 needs to know whether three `axi_clock_converter`s can join the grant's `c0`/`c1` pins by interface (after `X_INTERFACE_INFO`) or only by net; the rev 2 plan deferred this to Task 20's BD, which itself needs this task (a cycle). So this task runs the probe first, on the tree it starts from (Task 15's commit), and Task 20 reads the record.
  1. Budget, stated out loud: no Vivado present (sum RSS by `/proc/PID/exe`, CLAUDE.md's loop); `MemAvailable` at least 7 GiB (ESTIMATE 3 to 5 GB for a BD-only run, plus 2 GiB), else refuse; swap in use stated. `llama-server` may stay up at that size; if `MemAvailable` is short, stopping it is Oren's call.
  2. The BD the probe opens is Task 24's A configuration without the B switch, on this tree: `JC_LINK_REFCLK=gtg JC_LINK_RATE=10.3125 JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 bash hw/jc/card/run_card.sh --dry-run --clk-mhz 125 /mnt/storage/fk33_builds/cprobe_<date>/root` prints every command a build runs; run its `git archive`, `gen_fk33_card.py` and `gen_jc_card.py` lines as printed, then its Vivado line with `bd_only` added to the `-tclargs` (`build_card.tcl` exits after `JCCARD_BD_DONE` under `bd_only`), under the printed `run_capped.sh` with `MemoryHigh 8G`. Gate on `^JCCARD_BD_DONE` after this run's `JCCARD_NONCE`.
  3. Save as `$BL/cprobe.tcl` and run it in a second batch Vivado on that project (`vivado -mode batch -nojournal -notrace -log <root>/cprobe.log -source $BL/cprobe.tcl -tclargs <root>`): open the project and `jcc.bd`; for each join, starting from a freshly opened BD each time (`close_bd_design`, `open_bd_design`; nothing is saved), add `bc_cc0`, `bc_cc1`, `bc_ccw` (`axi_clock_converter`, `PROTOCOL` AXI3, read back), S side on `clk_wiz_0/clk_out3` and `core_reset`, M side on `clk_wiz_a/clk_out1` and `aclk_reset`, and join the M side to `bcgrant`'s `c0_*`, `c1_*`, `c_*` pins: `intf` by `connect_bd_intf_net` after giving a scratch copy of the grant wrapper `X_INTERFACE_INFO`/`X_INTERFACE_PARAMETER` on those pins and `update_module_reference` (the scratch tree only); `net` by `connect_bd_net`, one pin per call. Each ends in `validate_bd_design` and prints `CPROBE_JOIN intf ok` or `CPROBE_JOIN intf FAIL <first error>`, the same for `net`, then `CPROBE_DONE`.
  4. Record: `mkdir -p hw/jc/card/results/cprobe_<date>`, copy the `CPROBE_*` lines and `git rev-parse HEAD` into `cprobe.txt` there, commit it with this task. Step 3 item 4 uses `intf` if it printed `ok`, else `net`; both `FAIL` stops the task: write it down and take it to Oren (the split card cannot join C to the grant as specified).

- [ ] **Step 1: `tools/gen_bd_wrapper.py --omit PORT`** (R34): drops a named input that has a default from the generated wrapper's port list and leaves the inner instance's port to its default. A port without a default is refused (`GEN_BD_WRAPPER_FAIL --omit <p>: no default`). Test it on `fk33_llama_top` with `--omit b_aclk --omit b_bclk`: the wrapper equals today's byte for byte.

- [ ] **Step 2: `hw/fk33/gen_fk33_card.py`.** Under `FK33_B_LEVERS=1` (JC import only, Task 5's refusal stands): bind `B_CLK_SPLIT => true` and `B_NB_ENG => <FK33_B_NB_ENG, default 1>` beside Task 5's two generics (P4: 1 at every top unless the JC card asks; 1 is legal at both shapes), and keep `b_aclk`/`b_bclk` in the wrapper; otherwise pass `--omit b_aclk --omit b_bclk`. Stamp `FK33_B_NB_ENG` in the GENSTAMP block. Teeth beside Task 5's `b_levers_teeth`: `FK33_B_NB_ENG=2` refused at 27B and `FK33_B_NB_ENG=3` refused at the 9B shape (R19, the generator's own refusal, so a bad knob dies before Vivado); attribution control: `FK33_B_NB_ENG=3` at 27B and unset at 9B both pass. `b_levers_teeth` itself is unchanged and keeps passing (Step 5).

- [ ] **Step 3: `hw/jc/card/gen_jc_card.py`.** Under `JC_B_LEVERS=1`, which now also requires `JC_A_CLK_SPLIT=1` (R31; Task 5's check tightened, anchor the three-line `if lv and not a_tiled(env):` block Task 5 wrote):
  1. `clk_wiz_a` gains `CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {225.000}` in both the `set_property -dict` line and the `jcc_want` `foreach` (anchors: the two `CLKOUT1_REQUESTED_OUT_FREQ {%.3f}` lines at `gen_jc_card.py:685` and `:687`, once each at HEAD). `BCLK = "clk_wiz_a/clk_out2"`; its lock is already in `lock_and`.
  2. `card/b_aclk` on `ACLK_A`, `card/b_bclk` on `BCLK`; the card's `bst` interface's `ASSOCIATED_BUSIF` moves to `b_aclk` (the card's other interfaces stay on `clk`).
  3. `pool_split_lines` (anchor `def pool_split_lines(P):`, once) gains a `b_split` arm: `bcgrant/m0`, `m1` straight into `rs_lines("bc_rs%d" ...)` (no `bc_cdc*`); `bcgrant/clk` on `ACLK_A`, `bcgrant/rstn` on `ACLK_A_RSTN` (replacing `_card_cells_lines`' `clk_wiz_0/clk_out3` and `core_reset` connections by `disconnect_bd_net` plus `connect_bd_net`, or by a `one_clock` parameter to `gen_pcieep._card_cells_lines`; pick the one whose `--check` diff for the unsplit card is empty).
  4. C behind converters: `gen_pcieep._card_grant_lines` connects C pin by pin (`GRANT_CRD`, `GRANT_CWR`). Under the split, each of `card/kv0`, `card/kv1`, `card/kv` goes through `bc_cc0`, `bc_cc1`, `bc_ccw` (S side `CORE_CLK`/`CORE_RSTN`, M side `ACLK_A`/`ACLK_A_RSTN`, `PROTOCOL` read back as AXI3 with `jcc_want`), and the M side reaches `bcgrant`'s `c0_*`, `c1_*`, `c_*` pins. MEASURED on `jccard_ajob1d`'s `jcc.bd`: the card's `kv0`, `kv1`, `kv` ARE inferred AXI interfaces, the grant's `c0`/`c1` are NOT (only `b`, `c`, `m0`, `m1`). So either the grant wrapper gains `X_INTERFACE_INFO` for `c0`/`c1` (generated by `gen_fk33_card.py` under `FK33_B_LEVERS=1` only) and the converters connect by interface, or the converters' M-side pins connect by `connect_bd_net`; Step 0's probe decided which (`hw/jc/card/results/cprobe_<date>/cprobe.txt`, P6), and this step uses that join.
  5. `c_req`: `c_req_or0/Op1`, `Op2`, `c_req_or1/Op2` move from the card's VALIDs to the converters' M-side `m_axi_arvalid`, `m_axi_arvalid`, `m_axi_awvalid` (R28); `b_req_or` stays on the card's `bst_*valid` (now on `b_aclk`, same clock as the grant).
  6. The docstring at `gen_jc_card.py:23-27` says what the RTL does (R16).
  7. Stamp `JC_B_NB_ENG` (1 or 3; anything else refused; default 3 under `JC_B_LEVERS=1`, the only place in the plan a 3 is set by default, P4), passed to `gen_fk33_card.py` as `FK33_B_NB_ENG` explicitly (`jc_card_env()` gains it beside `FK33_B_LEVERS`).
- `P.check_reset_topology(tcl)` (`gen_jc_card.py:1416`) gains, under the split (R29): `hbm/AXI_30_ARESET_N` and `AXI_31_ARESET_N` on the same net as `bcgrant/rstn`; `card/rst`'s net descends from it (`core_reset`'s `ext_reset_in` is `aclk_reset/peripheral_aresetn`, as since the a450 fix); `card/b_aclk` and `card/b_bclk` driven from `clk_wiz_a`. Teeth: a generated Tcl with `bcgrant/rstn` on `CORE_RSTN` is refused (`test_split_grant_reset_on_core_refused`), and its attribution control (the same Tcl with the split off) passes.

- [ ] **Step 4: `run_card.sh`.** `JC_B_LEVERS=1` without `JC_A_CLK_SPLIT=1` refused (`JCCARD_FAIL JC_B_LEVERS=1 needs JC_A_CLK_SPLIT=1`), checked after Task 5's value and `JC_A_TILED` checks so their messages stand; `JC_B_NB_ENG` (1 or 3, default 3 under the switch, anything else refused) passed through as `FK33_B_NB_ENG=<n>` right after `FK33_B_LEVERS=1` on the `gen_fk33_card.py` command, with `-u FK33_B_NB_ENG` on both generator commands; printed `JCCARD_B_NB_ENG <n>`; and written to PROVENANCE beside Task 5's line (P14, Task 24 Step 4 greps it):
```bash
    echo "jc_b_levers=${JC_B_LEVERS:-(unset)}"
    echo "jc_b_nb_eng=${JC_B_NB_ENG_EFF:-(unset)}"
```
where `JC_B_NB_ENG_EFF` is set once, before the PROVENANCE block: `${JC_B_NB_ENG:-3}` under `JC_B_LEVERS=1`, empty otherwise.

- [ ] **Step 5: Task 5's tests that this task falsifies, by name (pre-flight ruling P4).** `B_NB_ENG` defaults to 1 at every top and in `gen_fk33_card.py` (`FK33_B_NB_ENG` unset binds 1, legal at the 9B shape, VH 32, R19); only `gen_jc_card.py` sets 3, as `JC_B_NB_ENG`'s default under `JC_B_LEVERS=1`, and passes it explicitly. So the FK33 cards and Task 5's `b_levers_teeth` (9B shape, `FK33_B_NB_ENG` unset) keep working, and the gate's `runguard` row (`gen_pcieep.py --selftest`) stays green. Each Task 5 test below is updated or retired in this task, in the same commit as the generator change:
  - `hw/jc/card/test_gen_jc_card.py::test_b_levers_default_off_need_tiled_and_are_stamped`: UPDATED. Add `G.b_levers({"JC_A_TILED": "1", "JC_B_LEVERS": "1"})` refused (the split is now required); `on["FK33_B_NB_ENG"] == "3"`; `G.jc_card_env(dict(_BLEVERS, JC_B_NB_ENG="1"))["FK33_B_NB_ENG"] == "1"`; `JC_B_NB_ENG="2"` refused; the `JC_CARD_ENV` comparison excludes `FK33_B_LEVERS` and `FK33_B_NB_ENG`.
  - `test_b_levers_change_no_line_of_the_bd_but_its_stamp`: RETIRED (its claim, `_render(split) == _render(_BLEVERS)`, is false by design from this task: the BD gains bclk, the converters and the grant on aclk_a). Replaced by `test_b_levers_bd_adds_bclk_converters_and_moves_the_grant`: `_render(_BLEVERS)` contains `CLKOUT2_REQUESTED_OUT_FREQ {225.000}`, `bc_cc0`, `bc_cc1`, `bc_ccw` and no `bc_cdc0`; `_render(split)` (levers off) contains none of the first four; the two stamp-row assertions are kept verbatim.
  - `test_refuse_conflicting_env_pins_fk33_b_levers_under_the_flag`: UPDATED. The consistent environment also pins `FK33_B_NB_ENG=3`; a new inconsistent case `FK33_B_NB_ENG=1` (with `JC_B_NB_ENG` unset) must raise.
  - `test_generate_via_scratch_passes_fk33_b_levers_to_gen_fk33_card`: UPDATED (extended): also `env0.get("FK33_B_NB_ENG") == "3"`.
  - `hw/jc/card/test_run_card.py::test_b_levers_reach_gen_fk33_card_and_need_tiled`: UPDATED. The command regex becomes `FK33_MODEL=QWEN38_27B FK33_B_LEVERS=1 FK33_B_NB_ENG=3 python3 hw/fk33/gen_fk33_card\.py`; the untiled case keeps `JC_B_LEVERS=1 needs JC_A_TILED=1` and the bad-value case keeps `JC_B_LEVERS=2 is 0 or 1` (Step 4 checks the split after both); a new case `{"JC_A_TILED": "1", "JC_B_LEVERS": "1"}` is refused with `JC_B_LEVERS=1 needs JC_A_CLK_SPLIT=1`; `^JCCARD_B_NB_ENG 3$` printed; `run_card.sh`'s text contains `echo "jc_b_nb_eng=`.
  - `test_both_generator_commands_unset_the_callers_fk33_b_levers`: UPDATED (extended): `-u FK33_B_NB_ENG` on both generator commands too.
  - `test_a_and_b_levers_together_reach_gen_fk33_card`: UPDATED. Regex `FK33_A_LEVERS=1 FK33_B_LEVERS=1 FK33_B_NB_ENG=3 python3 hw/fk33/gen_fk33_card\.py`.
  - `hw/fk33/gen_pcieep.py::b_levers_teeth` (`--selftest`): UNCHANGED, and must still print its three `BLEVERSTEETH` lines and `SELFTEST PASS`. If it fails, the default is wrong, not the teeth.


- [ ] **Step 6: Regenerate, check, test**

```bash
env -u FK33_A_LEVERS -u FK33_A_ROWS_IF -u FK33_B_LEVERS -u FK33_B_NB_ENG -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL python3 hw/fk33/gen_fk33_card.py
# fold the absolute path back (R11), then:
env -u FK33_A_LEVERS -u FK33_A_ROWS_IF -u FK33_B_LEVERS -u FK33_B_NB_ENG -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL python3 hw/fk33/gen_fk33_card.py --check | tail -1
git diff --stat hw/fk33/rtl/
env -u JC_A_CLK_SPLIT -u JC_A_LEVERS -u JC_A_TILED -u JC_B_LEVERS -u JC_B_NB_ENG -u JC_CLK_CORE_MHZ -u JC_LINK_RATE -u JC_LINK_REFCLK python3 hw/jc/card/gen_jc_card.py --check | tail -1
python3 -m pytest -q -p no:asyncio hw/jc/card hw/fk33 | tail -1
env -u FK33_A_LEVERS -u FK33_B_LEVERS -u FK33_B_NB_ENG -u FK33_MODEL python3 hw/fk33/gen_pcieep.py --selftest 2>&1 | grep -E '^(BLEVERSTEETH|SELFTEST)'
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/rg_t16 bash sim/regress.sh --only runguard --keep --jobs 1 \
  | grep -E '^(PASS|FAIL|ERROR|TIMEOUT|NOVERDICT) |^ OVERALL'
```
Expected: `FK33_CARD_CHECK: OK`, `JCCARD_CHECK: PASS`; Task 5's three `BLEVERSTEETH` lines and `SELFTEST PASS`; `PASS sim:runguard` (P4); the generated files' diff is the GENSTAMP rows only (one per new knob per file); the tests pass but the history-only one (Task 5). A dry run with `JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 JC_B_LEVERS=1` writes a `jc_card_bd.tcl` that contains `CLKOUT2_REQUESTED_OUT_FREQ {225.000}`, `bc_cc0`, `bc_cc1`, `bc_ccw`, no `bc_cdc0`, and passes `check_reset_topology`.

- [ ] **Step 7: Commit** (the generator first, then the regenerated files, as Task 5 did):

```bash
git add tools/gen_bd_wrapper.py hw/fk33/gen_fk33_card.py hw/fk33/gen_pcieep.py hw/jc/card/gen_jc_card.py hw/jc/card/run_card.sh <the test files touched> \
        hw/jc/card/results/cprobe_<date>/cprobe.txt
git commit -m "JC B levers: bclk on clk_wiz_a CLKOUT2 (225), the B/C grant on aclk_a, C behind three clock converters, JC_B_NB_ENG, STRAY-NEXTJOB rules for the split"
git add hw/fk33/rtl/fk33_card.vhd hw/jc/card/jc_card_bd.tcl hw/jc/card/jc_card.xdc hw/jc/card/jc_card_top.vhd
git commit -m "regenerate: FK33_B_NB_ENG and JC_B_NB_ENG stamp rows (switch off: unchanged)"
```

---

### Task 17: The elaboration rows (one Vivado lane)

**Files:** none modified (the rows went in with Tasks 1, 7, 10, 14 and 15; and Task 11's `c_pe27` if its fallback was taken).

**Interfaces:**
- Consumes: the rows `d_blv`, `d_bnw0`, `d_bl32`, `s_nw27` (Task 1), `y_ha` (Task 7, P7), `d_bh2`, `d_bh4`, `g_h27`, `s_h27` (Task 10), `x_rl`, `s_x27`, `s_xr27` (Task 14, P7), `d_bsx`, `d_bsxnw0`, `b_x27` (Task 15), and `c_pe27` (Task 11, only if `PER_ENG` was added).
- Produces: `ELABCLASS_ROW` verdicts for all fifteen (sixteen with `c_pe27`).

- [ ] **Step 1: Budget and lane.** No Vivado present (sum RSS by `/proc/PID/exe`, CLAUDE.md's loop); `free -g`; swap in use; the harness caps each row at 11G and waits on presence itself. State: resident now, 11G per row, left.

- [ ] **Step 2: Run**

```bash
EC=/mnt/storage/fk33_builds/elab_blanes_$(date +%F)
mkdir -p $EC/gen $EC/out
git archive HEAD | tar -x -C $EC
cp hw/fk33/gen/norm_w_9b.hex hw/fk33/gen/qkn_9b.hex $EC/gen/
git rev-parse HEAD > $EC/HEAD_SHA.txt
EC_ROOT=$EC EC_OUTDIR=$EC/out EC_ROWS="d_blv d_bnw0 d_bl32 s_nw27 y_ha d_bh2 d_bh4 g_h27 s_h27 x_rl s_x27 s_xr27 d_bsx d_bsxnw0 b_x27" \
  bash sim/elab_check_run.sh 2>&1 | tee $EC/out/run.log | grep -E '^ELABCLASS_(UNEXPECTED|ALLDONE|ABORT|CGROUP)'
sed -n '/^=== ELABCLASS_TABLE ===/,$p' $EC/out/run.log
python3 sim/check_elab_rows.py | tail -1
```
Expected: `ELABCLASS_CGROUP ... cap 11G`; no `ELABCLASS_UNEXPECTED`; `ELABCLASS_ALLDONE rc=0`; pass rows `d_blv`, `d_bnw0`, `s_nw27`, `y_ha`, `d_bh2`, `g_h27`, `s_h27`, `x_rl`, `s_x27`, `s_xr27`, `d_bsx`, `b_x27` (and `c_pe27` if present: add it to `EC_ROWS`); fail rows `d_bl32` (32 lanes: `gdn_state_axi`'s words per beat below 1), `d_bh4` (R19: `bad_eng_group_not_key_multiple` at the 9B card, 32/4 = 8 not a multiple of 16), `d_bsxnw0` (`bad_bsplit_needs_wide_movers`); `ELABROWS PASS ... 13 exempt` (spec 3.7: no new exemption). A fail row that passes means its refusal is not enforced at elaboration: read the refusal's constant before going on.

- [ ] **Step 3: Record** the table in the Task 23 gate note; nothing to commit from the scratch tree.

---
### Task 18: The census: do three engines and the split mover fit column X7? The NB_ENG decision (Vivado, non-hardware)

**Files:**
- Create: `hw/jc/card/census_b27.tcl`, `hw/jc/card/test_census_b27.py`, `docs/debugging/<YYYY-MM-DD>_b-census-27b.md`

**Interfaces:**
- Consumes: Task 1's `s_nw27` row (the test pins the census generics to it); Tasks 9, 10, 14's `NB_ENG` and `CLK_SPLIT`; `jccard_ajob1d`'s routed checkpoint (Step 4).
- Produces: `BCENSUS_*` lines for arms off, on1, on3; `PBPROBE`; `BPROBE_*`; the decision `JC_B_NB_ENG` 3 or 1 and `--b-place slr0` or `slr1`, recorded before the build is requested (spec 2.6).

Rev 1's census (Task 8 there) with a third arm. The Tcl and the test were run in planning on the Task 7 to 10 scratch tree: `2 passed`, `TCL_COMPLETE 1` (MEASURED; the census itself is Vivado and was not run).

- [ ] **Step 1: Save as `hw/jc/card/census_b27.tcl`:**

```tcl
# hw/jc/card/census_b27.tcl -- does subsystem B at the 27B shape, with JC_B_LEVERS's
# generics, fit the SLR0 column its pblock would take (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 18, spec 2.6 and 3.5)?  Vivado SYNTHESIS
# and site queries only: no implementation, no hardware, no project on disk.
#
#   vivado -mode batch -nojournal -notrace -log <outdir>/census.log \
#     -source hw/jc/card/census_b27.tcl -tclargs <repo> <outdir> -nonce <value>
#
# B's three cells are synthesised out of context, one at a time, at the 27B card's shape
# (KEY_HEADS 16, VAL_HEADS 48, DIM 128, KCONV 4, 48 GDN layers; the mover's sizes are the
# ones rtl/llama_top.vhd's gb_real computes, written out below and checked against
# sim/elab_check_run.sh's s_nw27 row by hw/jc/card/test_census_b27.py), in three arms:
#   off : RECUR_LANES 4,  NWIDE false, NB_ENG 1, CLK_SPLIT false (today's card)
#   on1 : RECUR_LANES 16, NWIDE true,  NB_ENG 1, CLK_SPLIT true  (JC_B_LEVERS=1 JC_B_NB_ENG=1)
#   on3 : RECUR_LANES 16, NWIDE true,  NB_ENG 3, CLK_SPLIT true  (JC_B_LEVERS=1, the default)
# on3 fitting X7 is H's placement; on1 fitting is the spec 2.6 fallback (NB_ENG 1 in SLR0).
# Parts do not sum across synthesis contexts (CLAUDE.md): the per-cell figures here are an
# upper-bound ESTIMATE of the in-context B, the same-tree same-script on/off DELTA is the
# result, and the routed card's hierarchical utilisation (Task 24) is the authority.
#
# Then the part's own site counts for clock regions X7Y0..X7Y3 (the column jcc_b_pblock
# 30 sizes, SAXI_30's region) and for SLR0, and one nested-pblock probe (PBPROBE): a child
# pblock given a PARENT, read back.  build_card.tcl's -bplace slr0 relies on that property.
#
# Sentinels (anchored, every line prefixed):
#   ^BCENSUS_NONCE <v>                                 first line
#   ^BCENSUS <arm> <cell> LUT <n> FF <n> RAMB36 <n> RAMB18 <n> URAM <n> DSP <n>
#   ^BCENSUS_SUM <arm> LUT <n> FF <n> RAMB36 <n> RAMB18 <n> URAM <n> DSP <n>
#   ^BCENSUS_SITES <region|X7|SLR0> LUT <n> FF <n> RAMB36 <n> URAM <n> DSP <n>
#   ^BCENSUS_FIT <on1|on3> X7 <resource> need <n> have <n> pct <p>  (one per resource)
#   ^BCENSUS_VERDICT <on1|on3> X7 fits|no <resource list over 70 %>
#   ^PBPROBE ok|FAIL <what>
#   ^BCENSUS_DONE                                      last line
# A Tcl error ends the run without BCENSUS_DONE; gate on that, never on the exit code.

proc bc_fail {m} { puts "BCENSUS_FAIL $m"; exit 1 }
set repo [file normalize [lindex $argv 0]]
set out  [file normalize [lindex $argv 1]]
set ni [lsearch -exact $argv -nonce]
if {$ni < 0} { bc_fail "no -nonce" }
puts "BCENSUS_NONCE [lindex $argv [expr {$ni + 1}]]"
set part xcvu35p-fsvh2104-2L-e
file mkdir $out

set SRCS {
  rtl/util_pkg.vhd rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/gdn_eng_pkg.vhd
  rtl/async_fifo.vhd rtl/mv_tsync.vhd rtl/gdn_bxfer.vhd
  rtl/gdn_conv.vhd rtl/gdn_exp_capture.vhd rtl/gdn_head_emit.vhd rtl/gdn_recur_pipe.vhd
  rtl/gdn_scalar.vhd rtl/gdn_silu.vhd rtl/gdn_y_emit.vhd rtl/l2norm_rs.vhd rtl/rmsnorm_bf.vhd
  rtl/gdn_emit_chain.vhd rtl/gdn_block.vhd
  rtl/gdn_conv_tap_mem.vhd rtl/gdn_conv_w_mem.vhd rtl/gdn_exp_mem.vhd rtl/gdn_job_seq.vhd
  rtl/gdn_state_axi.vhd rtl/gdn_state_mem.vhd rtl/gdn_state_store.vhd
}
# 27B, as gb_real computes it: STLY etc. in rtl/llama_top.vhd (BST_* constants).
set SHAPE {-generic KEY_HEADS=16 -generic VAL_HEADS=48 -generic DIM=128 -generic KCONV=4
           -generic LAYERS=48 -generic CONV_LANES=4}
set STORE {-generic MANT_BYTES=1572864 -generic EXP_BYTES=6144 -generic CONV_BYTES=61440
           -generic LAYER_STRIDE=1640448 -generic MAXB=16 -generic CONST_EN=true
           -generic CONST_STRIDE=82432 -generic CONST_BYTES=82432 -generic MAXOUT=8
           -generic PIPE=true -generic WIDE=true}
set BLOCK {-generic RECUR_SLOTS=16 -generic L2_LANES=4 -generic SILU_LANES=8
           -generic RMS_LANES=4 -generic STRICT_PRODUCER=true}

proc bc_count {} {
  set u [report_utilization -return_string]
  set r {}
  foreach {k pat} {LUT {CLB LUTs\*?} FF {CLB Registers} RAMB36 {RAMB36/FIFO\*?}
                   RAMB18 {RAMB18} URAM {URAM} DSP {DSPs}} {
    if {![regexp "\\|\\s*${pat}\\s*\\|\\s*(\[0-9.\]+)" $u -> v]} { bc_fail "no '$k' row in report_utilization" }
    lappend r $k [expr {int($v)}]
  }
  return $r
}

foreach {arm lanes nwide nb split} {off 4 false 1 false on1 16 true 1 true on3 16 true 3 true} {
  foreach {cell gens} [list \
      gdn_block       [concat $SHAPE $BLOCK -generic RECUR_LANES=$lanes -generic NB_ENG=$nb] \
      gdn_state_store [concat $SHAPE $STORE -generic RECUR_LANES=$lanes -generic NWIDE=$nwide \
                         -generic NB_ENG=$nb -generic CLK_SPLIT=$split] \
      gdn_job_seq     $SHAPE] {
    close_project -quiet
    create_project -in_memory -part $part
    foreach f $SRCS {
      if {![file exists $repo/$f]} { bc_fail "missing $repo/$f" }
      read_vhdl -vhdl2008 $repo/$f
    }
    synth_design -top $cell -part $part -mode out_of_context {*}$gens
    write_checkpoint -force $out/${arm}_$cell.dcp
    report_utilization -hierarchical -file $out/${arm}_${cell}_hier.rpt
    set c [bc_count]
    dict for {k v} $c { dict incr sum_$arm $k $v }
    puts "BCENSUS $arm $cell [join $c { }]"
  }
  puts "BCENSUS_SUM $arm [join [set sum_$arm] { }]"
}

# Site capacity of the column, on the last synthesised design (sites are the part's).
proc bc_sites {objs} {
  set s [get_sites -quiet -of_objects $objs]
  set sl [llength [filter $s {SITE_TYPE =~ SLICE*}]]
  return [list LUT [expr {8*$sl}] FF [expr {16*$sl}] \
               RAMB36 [llength [filter $s {SITE_TYPE =~ RAMB36*}]] \
               URAM [llength [filter $s {SITE_TYPE =~ URAM288*}]] \
               DSP [llength [filter $s {SITE_TYPE =~ DSP48E2*}]]]
}
set x7 {}
foreach y {0 1 2 3} {
  set cr [get_clock_regions X7Y$y]
  if {[llength $cr] != 1} { bc_fail "no clock region X7Y$y on $part" }
  set c [bc_sites $cr]
  puts "BCENSUS_SITES X7Y$y [join $c { }]"
  dict for {k v} $c { dict incr x7 $k $v }
}
puts "BCENSUS_SITES X7 [join $x7 { }]"
puts "BCENSUS_SITES SLR0 [join [bc_sites [get_slrs SLR0]] { }]"
foreach arm {on1 on3} {
  set over {}
  foreach k {LUT FF RAMB36 URAM DSP} {
    set need [dict get [set sum_$arm] $k]
    if {$k eq "RAMB36"} { set need [expr {$need + ([dict get [set sum_$arm] RAMB18] + 1) / 2}] }
    set have [dict get $x7 $k]
    set pct [expr {$have > 0 ? 100.0 * $need / $have : ($need > 0 ? 1e9 : 0.0)}]
    puts [format "BCENSUS_FIT %s X7 %s need %d have %d pct %.1f" $arm $k $need $have $pct]
    if {$pct > 70.0} { lappend over $k }
  }
  puts "BCENSUS_VERDICT $arm X7 [expr {[llength $over] ? "no $over" : "fits"}]"
}

# PBPROBE: does a pblock accept a PARENT, and read it back (build_card.tcl -bplace slr0
# nests pb_a450_ip_x7 under pb_b_slr0)?
set pp [create_pblock pb_probe_parent]
resize_pblock $pp -add {CLOCKREGION_X7Y0:CLOCKREGION_X7Y3}
set pc [create_pblock pb_probe_child]
resize_pblock $pc -add {CLOCKREGION_X7Y0:CLOCKREGION_X7Y0}
if {[catch {set_property PARENT pb_probe_parent $pc} e]} {
  puts "PBPROBE FAIL set_property PARENT: $e"
} elseif {[get_property PARENT $pc] ne "pb_probe_parent"} {
  puts "PBPROBE FAIL PARENT reads back '[get_property PARENT $pc]'"
} else {
  puts "PBPROBE ok PARENT pb_probe_parent"
}
puts "BCENSUS_DONE"
```

- [ ] **Step 2: Save as `hw/jc/card/test_census_b27.py`, run it, commit both**

```python
"""hw/jc/card/test_census_b27.py -- plan 2026-11-23-b-lanes-nwide Task 18.

census_b27.tcl synthesises B's cells at generics written out by hand.  These tests pin
them: every shape and mover generic equals sim/elab_check_run.sh's s_nw27 row (the
elaborated 27B store), and the mover sizes equal rtl/llama_top.vhd's gb_real arithmetic
(BST_MANT_B = VH*DM*DM*2, BST_EXP_B = VH*DM, BST_CONV_B = (KC-1)*qkv*2, BST_CNST_B =
KC*qkv*2 + 512, qkv = 2*KH*DM + VH*DM) at the 27B shape.  Host only, no Vivado.
"""
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
TCL = os.path.join(HERE, "census_b27.tcl")


def _census():
    s = open(TCL).read()
    return dict(re.findall(r"-generic ([A-Z_]+)=([A-Za-z0-9]+)", s))


def _elab():
    s = open(os.path.join(REPO, "sim", "elab_check_run.sh")).read()
    m = re.search(r'^\s*s_nw27\)\s+echo "([^"]+)";;', s, re.M)
    assert m, "no s_nw27 row in sim/elab_check_run.sh"
    return dict(kv.split("=") for kv in m.group(1).split())


def test_census_matches_elab_row():
    c, e = _census(), _elab()
    shared = set(c) & set(e) - {"RECUR_LANES", "NWIDE"}
    assert len(shared) >= 16, sorted(shared)
    for k in sorted(shared):
        assert c[k] == e[k], (k, c[k], e[k])


def test_mover_sizes_are_gb_real_arithmetic():
    c = _census()
    kh, vh, dm, kc = (int(c[k]) for k in ("KEY_HEADS", "VAL_HEADS", "DIM", "KCONV"))
    qkv = 2 * kh * dm + vh * dm
    mant, exp, conv = vh * dm * dm * 2, vh * dm, (kc - 1) * qkv * 2
    assert int(c["MANT_BYTES"]) == mant
    assert int(c["EXP_BYTES"]) == exp
    assert int(c["CONV_BYTES"]) == conv
    assert int(c["LAYER_STRIDE"]) == mant + exp + conv
    assert int(c["CONST_STRIDE"]) == int(c["CONST_BYTES"]) == kc * qkv * 2 + 512
```

```bash
python3 -m pytest -q -p no:asyncio hw/jc/card/test_census_b27.py | tail -1
echo "puts \"TCL_COMPLETE [info complete [read [open hw/jc/card/census_b27.tcl]]]\"" | tclsh
git add hw/jc/card/census_b27.tcl hw/jc/card/test_census_b27.py
git commit -m "B census at 27B: OOC synthesis of gdn_block, gdn_state_store, gdn_job_seq off, on1 and on3 against column X7's sites; PBPROBE"
```
Expected (MEASURED, plan scratch): `2 passed`; `TCL_COMPLETE 1`. Teeth (MEASURED in rev 1's planning on the same test): with `MANT_BYTES=1572860` in the Tcl both tests fail.

- [ ] **Step 3: Run the census (one Vivado; workstation; budgeted against `MemAvailable` at run time, pre-flight ruling P12)**

State the budget from the machine, not from this table: no Vivado present (by `/proc/PID/exe`), then the guard below, which prints `MemAvailable`, swap in use, the need (ESTIMATE 16 GiB peak: the NB_ENG 3 `gdn_block` is the largest; capped at 20G) and what is left, and REFUSES below need + 2 GiB. `llama-server` was not running on the workstation when this was ruled (2026-11-24); if it is running and the guard refuses, stopping it is Oren's call (AskUserQuestion: "Stop llama-server and run the census" / "Hold"), never the implementer's. Then:
```bash
need_gib=16   # ESTIMATE peak of this run, GiB
avail_gib=$(awk '/^MemAvailable:/{printf "%d", $2/1048576}' /proc/meminfo)
swap_mib=$(awk '/^SwapTotal:/{t=$2} /^SwapFree:/{f=$2} END{printf "%d", (t-f)/1024}' /proc/meminfo)
echo "BUDGET MemAvailable ${avail_gib} GiB, swap in use ${swap_mib} MiB, need ${need_gib} GiB, left $((avail_gib - need_gib)) GiB"
[ "$avail_gib" -ge $((need_gib + 2)) ] || { echo "BUDGET_REFUSED MemAvailable ${avail_gib} GiB < need ${need_gib} + 2 GiB"; exit 1; }
CB=/mnt/storage/fk33_builds/census_b27_$(date +%F); mkdir -p $CB
cat > $CB/run.sh <<SH
#!/bin/bash
source /tools/Xilinx/2023.2/Vivado/2023.2/settings64.sh
cd $CB
vivado -mode batch -nojournal -notrace -log $CB/census.log -source $PWD/hw/jc/card/census_b27.tcl \
  -tclargs $PWD $CB/out -nonce \$(date +%s)
SH
systemd-run --user --unit=census_b27 -p MemoryHigh=20G -p MemorySwapMax=4G bash $CB/run.sh
systemctl --user show census_b27 -p MemoryHigh   # read the cap back (CLAUDE.md: a request is not a cap)
```
When `^BCENSUS_DONE` appears in `$CB/census.log` (gate on that, never on the unit's exit):
```bash
grep -E '^(BCENSUS|PBPROBE)' $CB/census.log
```
Expected: `BUDGET MemAvailable ...` (no `BUDGET_REFUSED`); nine `BCENSUS <arm> <cell>` lines, three `BCENSUS_SUM`, six `BCENSUS_SITES` (X7Y0, X7Y1, X7Y2, X7Y3, X7 and SLR0, as the Tcl prints them; P14), ten `BCENSUS_FIT` (five per levered arm), two `BCENSUS_VERDICT`, one `PBPROBE`, `BCENSUS_DONE`. ESTIMATE (spec 2.6): `on3` about +140 DSP and +55k LUT over `on1`. MEASURED card figures for comparison (routed, in context, 4 lanes, NWIDE off): `u_gdn` 60,025 LUT, 141 DSP, 2 URAM; `u_state` 7,638 LUT, 56 RAMB36, 48 URAM; `u_jobseq` 2,867 LUT (`jccard_ajob1d` utilization_hier). Parts do not sum across contexts: the routed card is the authority; the census is for the decision.

- [ ] **Step 4: The placement procs on a real checkpoint (one Vivado; ESTIMATE 12 to 16 GB, cap 20G; the same `MemAvailable` guard, P12)**

Save as `$BL/bprobe_ajob1d.tcl`:

```tcl
# Plan 2026-11-23-b-lanes-nwide Task 18 Step 4: hw/jc/card/jccard_bplace.tcl's two Vivado
# procs on a REAL card checkpoint before a build relies on them.  jccard_ajob1d's routed
# design carries its pblocks (pb_a450_x0..x6, pb_a450_ip_x*, pb_card_slr1) and placed B in
# SLR1, so: jcc_b_pblock 30 must find column X7 and nest pb_a450_ip_x7 (the PARENT
# property on a real pblock), and jcc_b_placed must REFUSE (B is not in X7 on this card:
# the check's teeth on real data).  Nothing is placed or routed; nothing is written but the
# refused checkpoint, into the scratch directory.
#   vivado -mode batch -nojournal -notrace -log bprobe.log -source bprobe_ajob1d.tcl \
#     -tclargs <repo> <scratch>
set repo [file normalize [lindex $argv 0]]
set ::bd [file normalize [lindex $argv 1]]
open_checkpoint /mnt/storage/fk33_builds/jccard_ajob1d/proj/jc_card_routed.dcp
proc jcc_fail {msg} { puts "BPROBE_JCC_FAIL $msg" }
set ::a450_tc [regsub {/back/go_r_reg/C$} [get_pins -hierarchical -filter {NAME =~ */eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg/C}] {}]
set ::a450_bd [regsub {/eng/inst/eng/g_tiled\.dut/g_split\.u$} $::a450_tc {}]
puts "BPROBE_BD $::a450_bd"
puts "BPROBE_PBLOCKS [lsort [get_property NAME [get_pblocks -quiet pb_*]]]"
source $repo/hw/jc/a450/a450_pblocks.tcl
source $repo/hw/jc/card/jccard_bplace.tcl
if {[catch {jcc_b_pblock 30} e]} { puts "BPROBE_PBLOCK_ERROR $e" }
if {[catch {jcc_b_placed} e]} { puts "BPROBE_PLACED_ERROR $e" }
puts "BPROBE_DONE"
```

Not while Step 3's census runs (one Vivado per box). The guard first, as in Step 3 (need 16 GiB, refused below 18 GiB `MemAvailable`; `llama-server` is Oren's call):
```bash
need_gib=16   # ESTIMATE peak of this run, GiB
avail_gib=$(awk '/^MemAvailable:/{printf "%d", $2/1048576}' /proc/meminfo)
swap_mib=$(awk '/^SwapTotal:/{t=$2} /^SwapFree:/{f=$2} END{printf "%d", (t-f)/1024}' /proc/meminfo)
echo "BUDGET MemAvailable ${avail_gib} GiB, swap in use ${swap_mib} MiB, need ${need_gib} GiB, left $((avail_gib - need_gib)) GiB"
[ "$avail_gib" -ge $((need_gib + 2)) ] || { echo "BUDGET_REFUSED MemAvailable ${avail_gib} GiB < need ${need_gib} + 2 GiB"; exit 1; }
BP=/mnt/storage/fk33_builds/bprobe_ajob1d_$(date +%F); mkdir -p $BP
cat > $BP/run.sh <<SH
#!/bin/bash
source /tools/Xilinx/2023.2/Vivado/2023.2/settings64.sh
cd $BP
vivado -mode batch -nojournal -notrace -log $BP/bprobe.log -source $BL/bprobe_ajob1d.tcl -tclargs $PWD $BP
SH
systemd-run --user --unit=bprobe_ajob1d -p MemoryHigh=20G -p MemorySwapMax=4G bash $BP/run.sh
```
When `^BPROBE_DONE` appears:
```bash
grep -E '^(BPROBE|JCCARD_B_|JCCARD_CARD_SLR_NONB)' $BP/bprobe.log
```
Expected: `BUDGET MemAvailable ...` (no `BUDGET_REFUSED`); `BPROBE_PBLOCKS` listing `pb_a450_ip_x7`, `pb_a450_x0` .. `pb_a450_x6` and `pb_card_slr1`; `JCCARD_B_PBLOCK pb_b_slr0 saxi 30 port_column X7 tile_columns {0 1 2 3 4 5 6} columns {7} children {pb_a450_ip_x7} range ...`; `JCCARD_B_PLACED ... share 0.000 ... BAD` and `BPROBE_JCC_FAIL B placement: ...` (B sits in SLR1 on this card: the check refuses it, its teeth on real data); `JCCARD_CARD_SLR_NONB sites_slr0 <small> ...`; no `BPROBE_PBLOCK_ERROR`, no `BPROBE_PLACED_ERROR`. A `BPROBE_PBLOCK_ERROR` naming `PARENT` or `get_pblocks -of_objects` means the nesting or the sub-cell assignment does not work as written (ruling R15): fix `jccard_bplace.tcl` (Task 6 Step 1), rerun its tests and this step, before any card build uses `--b-place slr0`.

- [ ] **Step 5: The decision, written down before the build is requested**

Write `docs/debugging/<YYYY-MM-DD>_b-census-27b.md` (question, answer up front, the raw `BCENSUS`, `PBPROBE`, `BPROBE` lines, what was not determined). The rule (spec 2.6 with rulings R4 and R31), applied in order:
1. `BCENSUS_VERDICT on3 X7 fits`, `PBPROBE ok`, Step 4 clean: `JC_B_NB_ENG=3`, `--b-place slr0`.
2. else `BCENSUS_VERDICT on1 X7 fits`, `PBPROBE ok`, Step 4 clean: `JC_B_NB_ENG=1`, `--b-place slr0` (the spec's fallback, L+N+W+bclk).
3. else `JC_B_NB_ENG=1`, `--b-place slr1` (SLR1 at 94.52% CLB cannot hold H, spec 2.6; record the levered B's growth against that margin from the census delta).
Tasks 19, 20, 22 and 24 read `NB` from this record. Commit it:
```bash
git add docs/debugging/<YYYY-MM-DD>_b-census-27b.md
git commit -m "B census at 27B: on3 <fits|does not fit> X7, on1 <...>; decision JC_B_NB_ENG <n>, --b-place <slr0|slr1>"
```

---

### Task 19: Routed OOC: one engine and NB engines at 225 MHz, the mover at 450 MHz (Vivado, non-hardware)

**Files:**
- Create: `hw/jc/card/ooc_b225.tcl`, `hw/jc/card/test_ooc_b225.py`, `hw/jc/card/b27_generics.tcl` (the source list and the three arms' generic sets, moved out of `census_b27.tcl`; Step 1)
- Modify: `hw/jc/card/census_b27.tcl` (sources `b27_generics.tcl` instead of holding the lists), `hw/jc/card/test_census_b27.py` (reads the generics from `b27_generics.tcl`); Task 18's two files, so Task 18's tests must still pass on them (pre-flight P14: the rev 2 Files list named neither)

**Interfaces:**
- Consumes: Task 18's `NB`; the census generics, now in `b27_generics.tcl` (`test_ooc_b225.py` and `test_census_b27.py` read them there by the same regex).
- Produces: `OOCB_WNS <cell> <arm> <clock> <ns>` after `route_design` (CLAUDE.md: no WNS before route is a result), `OOCB_DONE`.

Spec 3.5's OOC rows. Three runs, serial, each `synth_design -mode out_of_context` then `opt_design`, `place_design`, `phys_opt_design`, `route_design` with explore directives (the a450 gate's set), a clock constraint on the cell's `clk` port, and `report_timing_summary`:

| run | top | generics | clock |
|---|---|---|---|
| `blk1` | `gdn_block` | census `on1` | `clk` 4.444 ns (225 MHz) |
| `blkN` | `gdn_block` | census arm `on<NB>` | `clk` 4.444 ns |
| `mov` | `gdn_state_axi` | the mantissa mover's (`WORD_BITS 256/16 = 16 lanes`, `N_GRP` 8, `WIDE`, `PIPE`, `MAXOUT 8`, `MAXB 16`) | `clk` 2.222 ns (450 MHz) |

- [ ] **Step 1:** Write `ooc_b225.tcl` from `census_b27.tcl`'s source list and generic sets (sourced, not copied: `source [file join [file dirname [info script]] census_b27.tcl]` is not possible because the census runs on load, so the lists move into `hw/jc/card/b27_generics.tcl`, which both scripts source and `test_census_b27.py` reads); sentinels anchored as above; the script must contain `route_design` (`test_ooc_b225.py` greps for it, and for `report_timing_summary` after it).
- [ ] **Step 2:** `python3 -m pytest -q -p no:asyncio hw/jc/card/test_ooc_b225.py hw/jc/card/test_census_b27.py` (Task 18's `2 passed` must stand on the moved lists, and its teeth with them: `MANT_BYTES=1572860` in `b27_generics.tcl` fails both census tests), `TCL_COMPLETE 1` for all three Tcl files, commit `hw/jc/card/ooc_b225.tcl hw/jc/card/test_ooc_b225.py hw/jc/card/b27_generics.tcl hw/jc/card/census_b27.tcl hw/jc/card/test_census_b27.py` by explicit path.
- [ ] **Step 3: Run** (one Vivado; ESTIMATE 12 to 18 GB; `MemoryHigh=20G`, swap guard; state the budget). Expected: `OOCB_WNS blk1 ... >= 0`, `OOCB_WNS blkN ... >= 0`, `OOCB_WNS mov ... >= 0`, `OOCB_DONE`. Routed WNS differences under about 0.75 ns are not results (CLAUDE.md); a negative WNS on `blkN` with `blk1` positive is the engine count's cost: record it and take it to Oren with the census (the NB_ENG 1 fallback is the spec's).
- [ ] **Step 4:** Results (`OOCB_*` lines, the three timing summaries gzipped) into `hw/jc/card/results/ooc_b225_<date>/`; commit.

---

### Task 20: The B gate design: routed WNS on three clocks, the CDC allowed list, the CDC teeth (Vivado, non-hardware, `llama-server` stopped)

**Files:**
- Create: `hw/jc/b225/gen_b225_top.py`, `hw/jc/b225/b225_top.vhd` (GENERATED), `hw/jc/b225/b225_bd.tcl`, `hw/jc/b225/b225.xdc`, `hw/jc/b225/b225_cdc.tcl`, `hw/jc/b225/build_b225.tcl`, `hw/jc/b225/run_b225.sh`, `hw/jc/b225/test_b225.py`, `rtl/b225_stub_seq.vhd`

**Interfaces:**
- Consumes: Task 15's `gdn_bsplit` (the same entity the card instantiates: the gate times the card's B); Task 16's grant-on-aclk_a and converter shape (the BD builds the same cells by the same names) and Task 16 Step 0's recorded converter join (`hw/jc/card/results/cprobe_<date>/cprobe.txt`, P6); `hw/jc/a450/` as the pattern (`run_a450.sh`'s refusals, `run_capped.sh` with `MemoryHigh 24G` and an 8 GiB swap kill, the nonce, explore directives, `a450_cdc.tcl`'s datapath-only bounds and their read-back).
- Produces: `B225HBM_WNS_CORE`, `B225HBM_WNS_ACLK`, `B225HBM_WNS_BCLK`, `B225HBM_WHS`, `B225HBM_CDC_UNEXPECTED <n>`, `B225HBM_DONE`; `run_b225.sh` prints `B225RUN_PASS <wns...>`, `B225RUN_TIMING_FAIL` or `B225RUN_FAIL <reason>`; `run_b225.sh --cdc-only <mutant>` for the teeth.

The a450 gate's shape with B in place of A: the real HBM IP, B's movers on SAXI_30/31 through the grant at `aclk_a` (450), `gdn_bsplit`'s block at `bclk` (225 from the same `clk_wiz_a`), the adapter at `clk_core` (125), driven by `rtl/b225_stub_seq.vhd` (a synthesisable job source on clk_core: issues B jobs from a small ROM of job fields, takes the region-file ports with a dual-port RAM, so nothing is optimised away; the C side of the grant is a second stub master behind the three converters, so the grant's arbitration and `c_req` are real).

- [ ] **Step 1: The design files.** `gen_b225_top.py` writes `b225_top.vhd` (GENERATED with a GENSTAMP block, `--check`); `b225_bd.tcl` builds the BD (HBM, `clk_wiz_0`, `clk_wiz_a` with CLKOUT2 225, `lock_and`, the two `proc_sys_reset`s in the a450 fix's topology, `bcgrant`, `bc_rs0/1`, `bc_cc0/1`, `bc_ccw`), joining the converters' M side to the grant's `c0`/`c1` with the join Task 16 Step 0 recorded as `ok` (by interface or by net; the BD does not probe, P6: the probe moved to Task 16 to break the Task 16 / Task 20 cycle), and prints `B225BD_CJOIN <intf|net>` so the log names the join it built. `b225_cdc.tcl`: `clk_core <-> bclk` bounded datapath-only as `a450_cdc.tcl` bounds `clk_core <-> aclk_a` (R17), the quasi-static job values of R26 and the start/done toggles at one destination period with read-back; `aclk_a <-> bclk` NOT bounded (related clocks, timed synchronously). The allowed list names every crossing of R26 to R29 by cell pattern; `report_cdc -details` rows outside it count in `B225HBM_CDC_UNEXPECTED`.
- [ ] **Step 2: Host tests** (`test_b225.py`, in `test_a450.py`'s style): the generator's `--check`; every Tcl file `info complete`; the sentinel set; the allowed list names each R26 crossing exactly once; `run_b225.sh --dry-run` refuses a root outside `/mnt/storage/fk33_builds/`, a non-empty root, a present Vivado, and too little `MemAvailable`. Run, commit.
- [ ] **Step 3: The CDC teeth (R28, spec 3.4 last item).** `run_b225.sh --cdc-only nosync` builds the BD with `c_req` driven from C's clk_core VALIDs (the stub's, bypassing the converters) and stops after `synth_design` plus `report_cdc`: expected `B225HBM_CDC_UNEXPECTED` >= 1 naming the grant's request flop (KILLED by report_cdc; GHDL cannot see it: record which tool killed it). Attribution control: `--cdc-only none` (the real wiring), expected `B225HBM_CDC_UNEXPECTED 0`. ESTIMATE 6 to 10 GB each (synthesis only).
- [ ] **Step 4: The run.** Budget: ESTIMATE 20 to 24 GB (R36), so `llama-server` stopped: Oren's call; ask with AskUserQuestion ("Stop llama-server and run the B gate" / "Hold"). No other Vivado on this box. Then `bash hw/jc/b225/run_b225.sh /mnt/storage/fk33_builds/b225_<NB>_<date>` and wait on `^B225HBM_DONE` after this run's nonce. Expected: `B225RUN_PASS` with `B225HBM_WNS_CORE`, `_ACLK`, `_BCLK` each >= 0, `B225HBM_WHS` >= 0, `B225HBM_CDC_UNEXPECTED 0`. A miss is found here, not in the card build (spec 5.6): write `docs/debugging/<date>_b225-timing.md` and take it to Oren before Task 24.
- [ ] **Step 5:** Results into `hw/jc/b225/results/b225_<NB>_<date>/` (timing summary and CDC report gzipped, the log's sentinel lines); commit.

---

### Task 21: The card build's own checks: B's CDC rules, WNS per clock, the bound generics, the IP chains

**Files:**
- Modify: `hw/jc/card/build_card.tcl`, `hw/jc/card/jccard_levers.tcl`, `hw/jc/card/jccard_bplace.tcl`, `hw/jc/a450/a450_pblocks.tcl`, their tests

**Interfaces:**
- Consumes: Task 20's `b225_cdc.tcl` (sourced by the card build under `JC_B_LEVERS=1`, as `a450_cdc.tcl` is under the split) and its allowed list.
- Produces: `JCCARD_WNS_CLK <clock> <ns>` for `clk_core`, `aclk_a`, `bclk` (R32; a negative refuses as `JCCARD_WNS` does); `JCCARD_B_CDC_UNEXPECTED <n>`; `JCCARD_LEVER NB_ENG <n>` and `JCCARD_LEVER CLK_SPLIT on|off` from the synthesis log's `Parameter NB_ENG bound to` and `Parameter CLK_SPLIT bound to` lines (R3's method: inner names, every occurrence equal); `JCCARD_LEVERS_OK ... NB_ENG=<n> CLK_SPLIT=on`.

- [ ] **Step 1:** `a450_pblocks.tcl` gains `proc a450_ip_chains_bsplit` (R33) listing `ld_cdc 0 ld_rs 0 d_cdc 29 d_rs 29 bcgrant 30 bc_rs0 30 bc_cc0 30 bc_cc1 30 bc_ccw 30 bc_rs1 31 hbm_sc 16 sc_rs 16` (12 cells); `a450_ip_chains` (`a450_pblocks.tcl:149`) is untouched, so the a450 gate is unchanged. `build_card.tcl`'s `$nip != 10` check (`build_card.tcl:534`) reads `12` under `JC_B_LEVERS=1` and calls the new proc.
- [ ] **Step 2:** `jccard_levers.tcl`'s `jccard_param_check` gains `NB_ENG` (expected the stamped `JC_B_NB_ENG`) and `CLK_SPLIT` (expected 1 under the switch, absent or 0 otherwise), with tests whose teeth are a log with one `NB_ENG bound to: 1` among threes (refused).
- [ ] **Step 3:** `build_card.tcl`: after route and the over-constraint release, `JCCARD_WNS_CLK` for each of the three clocks from `get_timing_paths -group <clock>`; the B CDC scan beside the link CDC scan (`JCCARD_B_CDC_UNEXPECTED`, refused when non-zero); and `jccard_bplace.tcl`'s B cell list is REPLACED by a split-aware one (pre-flight ruling P10: Task 6's `jcc_b_cells` errors unless all three `gb_real.*` cells exist, and under `B_CLK_SPLIT` there is no `gb_real`, so "gains `u_bsplit`" would refuse every split build). A pure-Tcl `proc jcc_b_cell_names {split}` returns `{gb_real.u_gdn gb_real.gen_st_tier.u_state gb_real.gen_st_tier.u_jobseq}` for 0 and `{gb_split.u_bsplit}` for 1; `jcc_b_cells` takes the split flag (`$::jcc_b_levers`, the BD stamp Task 6 reads: under `JC_B_LEVERS=1` the card is always split from Task 16 on) and keeps its exactly-one-cell-per-name rule over that list. Tests in `hw/jc/card/test_jccard_bplace.py`, both ways under `tclsh`: `jcc_b_cell_names 0` is the three `gb_real` names (Task 6's list verbatim), `jcc_b_cell_names 1` is `gb_split.u_bsplit` alone, and anything else is an error; teeth: with `jcc_b_cell_names 1` returning the unsplit list, the split test fails.
- [ ] **Step 4:** `python3 -m pytest -q -p no:asyncio hw/jc/card hw/jc/a450 | tail -1` (Task 6's `jccard_bplace` tests unchanged and passing beside the two new ones); `TCL_COMPLETE 1` for every Tcl file touched; commit.

---

### Task 22: The 27B profile at the rev 2 clocks, and the prediction band

**Files:**
- Create: `sim/bphase27x.sh`
- Create: `hw/jc/host/jc_blanes_predict.py`, `hw/jc/host/test_jc_blanes_predict.py` (rev 1's predictor, Steps 1 and 2, then extended in Step 3)
- Create (results): `hw/jc/card/results/blanes_bench_x_<date>/bphase27x.txt`, `predict_bench_x.txt`

**Interfaces:**
- Consumes: Task 3's `bphase.txt` (today's `L4_N0` rows, clk_core cycles); Task 9's `tb_gdn_block_vec` with `NB_ENG`; Task 14's split mover bench.
- Produces: `BPHASE_TOTAL_NS X<nb>_lat<ns>ns <ns>` for nb 1 and 3 at 0, 320, 640 ns; `PREDICT_*` with `--to X<NB>`.

Spec 3.1 and 3.6. `sim/bphase27x.sh` is `sim/bphase27.sh` with: the block oracle at the 27B shape run at `RECUR_LANES 16` with `NB_ENG` 1 and 3 (both bit-exact against the one vector file: the NB_ENG 1 vs 3 value statement at 27B, spec 3.2), each block run's token-1 cycles reported in Task 3's one format, `BPHASE_BLOCK lanes=16 engines=<n> token=1 cycles=<bclk cycles>`, read by Task 3's regex verbatim (`BPHASE_BLOCK lanes=[0-9]+( engines=[0-9]+)? token=1 cycles=[0-9]+`; pre-flight ruling P3); then `tb_bmover_phases` at the 27B shape with `NWIDE`, `CLK_SPLIT`, `ACLK_PS 2222`, `BCLK_PS 4444`, `NB_ENG` 1 and 3, `RD_LAT` 0, 144, 288 (`aclk_a` cycles: 0, 320, 640 ns, R30), `B_RUN` the block run at that NB, printing `BPHASE_TOTAL_NS X<nb>_lat<ns>ns <BMOVER_TOTAL_NS>`. Same refusals as `bphase27.sh` (`ulimit -s unlimited`, never under `/tmp`, a fresh directory). ESTIMATE 3 to 5 h (two 27B block runs of about 3 h each in rev 1's planning; NB 3 is shorter).

- [ ] **Step 1: Save as `hw/jc/host/jc_blanes_predict.py` (rev 1's predictor, verbatim; MEASURED `3 passed` in the replay at `c6455e93`):**

```python
#!/usr/bin/env python3
"""hw/jc/host/jc_blanes_predict.py -- expected seam cycles per token with B at 16 lanes and
the narrow movers a beat wide (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md
Task 22, spec 3.6).  HOST ONLY: reads text, touches no board.

    python3 hw/jc/host/jc_blanes_predict.py <bphase.txt> [--measured-a N --measured-b N]

<bphase.txt> is sim/bphase27.sh's output.  The model, stated so it can be wrong out loud:
a token's seam cycles change by the B jobs' change and by nothing else (the levers touch
no other unit's RTL), so

    predicted(die, lat) = base(die) - jobs(die) * (T[from @ lat] - T[to @ lat])

with T the bench's whole-job cycles (BPHASE_TOTAL: the mover phases plus the block's own
run, gdn_job_seq running them in series), `from` today's card (L4_N0) and `to` the levered
card (L16_N1), at the same HBM read latency `lat`.  The JC's read latency through its clock
converters is unmeasured (spec 5), so every swept latency (0, 40, 80) is printed and the
band they span is the prediction.  base and jobs default to jccard_ajob1d's MEASURED p3
token (docs/debugging/2026-11-20_jc-a-job-overhead-silicon.md: 19,285,763 and 18,217,913
seam cycles; the 2026-11-20 breakdown: 25 and 23 B_JOB steps).

Prints (anchored):
  PREDICT_JOB lat <L> from <T> to <T> saving <S>
  PREDICT_LEVER <lanes|nwide> lat 40 saving <S>      (each lever alone, for the record)
  PREDICT_CONSIST lat <L> card_job <J> bench_job <T> residual <J-T>
                                     (today's card job, MEASURED by the 2026-11-20 breakdown,
                                      minus the bench's L4_N0 job: the adapter's copy-in and
                                      drain plus any bench-to-card difference; a record)
  PREDICT die <D> lat <L> predicted <P> pair_tok_s <x.xxx>
  PREDICT_CHECK die <D> measured <M> band <lo>..<hi> outside <d> OK|OFF   (with --measured-*)
  PREDICT_DONE off <n>
A measured value is OK when it lies within --tol (default 2000, spec 3.4's "about 2k") of
the band [min, max] over the swept latencies.
"""
import argparse
import re
import sys

LATS = (0, 40, 80)


def read_totals(path):
    tot = {}
    for line in open(path):
        m = re.match(r"^BPHASE_TOTAL (L\d+_N[01])_lat(\d+) (\d+)\s*$", line)
        if m:
            tot[(m.group(1), int(m.group(2)))] = int(m.group(3))
    return tot


def predict(tot, base, jobs, src="L4_N0", dst="L16_N1"):
    """{lat: (saving_per_job, {die: predicted})} for every latency both rows have."""
    out = {}
    for lat in LATS:
        if (src, lat) in tot and (dst, lat) in tot:
            s = tot[(src, lat)] - tot[(dst, lat)]
            out[lat] = (s, {d: base[d] - jobs[d] * s for d in base})
    return out


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("bphase")
    ap.add_argument("--base-a", type=int, default=19285763)
    ap.add_argument("--base-b", type=int, default=18217913)
    ap.add_argument("--jobs-a", type=int, default=25)
    ap.add_argument("--jobs-b", type=int, default=23)
    ap.add_argument("--measured-a", type=int)
    ap.add_argument("--measured-b", type=int)
    ap.add_argument("--tol", type=int, default=2000)
    ap.add_argument("--mhz", type=float, default=125.0)
    ap.add_argument("--card-job", type=int, default=459417)
    a = ap.parse_args(argv[1:])
    tot = read_totals(a.bphase)
    base = {"A": a.base_a, "B": a.base_b}
    jobs = {"A": a.jobs_a, "B": a.jobs_b}
    pr = predict(tot, base, jobs)
    if 40 not in pr:
        print("PREDICT_FAIL %s has no L4_N0_lat40 and L16_N1_lat40 BPHASE_TOTAL pair" % a.bphase)
        return 1
    for lat in sorted(pr):
        print("PREDICT_JOB lat %d from %d to %d saving %d"
              % (lat, tot[("L4_N0", lat)], tot[("L16_N1", lat)], pr[lat][0]))
    for name, dst in (("lanes", "L16_N0"), ("nwide", "L4_N1")):
        if (dst, 40) in tot:
            print("PREDICT_LEVER %s lat 40 saving %d" % (name, tot[("L4_N0", 40)] - tot[(dst, 40)]))
    for lat in sorted(pr):
        t = tot[("L4_N0", lat)]
        print("PREDICT_CONSIST lat %d card_job %d bench_job %d residual %d"
              % (lat, a.card_job, t, a.card_job - t))
    for lat in sorted(pr):
        p = pr[lat][1]
        for d in "AB":
            print("PREDICT die %s lat %d predicted %d pair_tok_s %.3f"
                  % (d, lat, p[d], a.mhz * 1e6 / (p["A"] + p["B"])))
    off = 0
    meas = {"A": a.measured_a, "B": a.measured_b}
    for d in "AB":
        if meas[d] is None:
            continue
        vals = [pr[lat][1][d] for lat in pr]
        lo, hi = min(vals), max(vals)
        outside = max(lo - meas[d], meas[d] - hi, 0)
        ok = outside <= a.tol
        off += 0 if ok else 1
        print("PREDICT_CHECK die %s measured %d band %d..%d outside %d %s"
              % (d, meas[d], lo, hi, outside, "OK" if ok else "OFF"))
    print("PREDICT_DONE off %d" % off)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
```

- [ ] **Step 2: Save as `hw/jc/host/test_jc_blanes_predict.py`, run, commit**

```python
"""hw/jc/host/test_jc_blanes_predict.py -- plan 2026-11-23-b-lanes-nwide Task 22.

The prediction's arithmetic on a hand-written bphase file whose answer is computed here by
hand, the band check in both directions, and the refusal of a file without the two rows the
model needs.  Host only.

    python3 -m pytest hw/jc/host/test_jc_blanes_predict.py -q
"""
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "jc_blanes_predict.py")
BPHASE = """\
BPHASE_BLOCK_VALUES lanes=4 PASS cycles=240000
BPHASE L4_N0_lat40 run 240000
BPHASE_TOTAL L4_N0_lat0 455000
BPHASE_TOTAL L4_N0_lat40 456000
BPHASE_TOTAL L4_N0_lat80 457000
BPHASE_TOTAL L16_N0_lat40 350000
BPHASE_TOTAL L4_N1_lat40 348000
BPHASE_TOTAL L16_N1_lat0 199000
BPHASE_TOTAL L16_N1_lat40 200000
BPHASE_TOTAL L16_N1_lat80 202000
"""


def _run(tmp_path, text, *args):
    p = tmp_path / "bphase.txt"
    p.write_text(text)
    r = subprocess.run([sys.executable, TOOL, str(p)] + list(args), capture_output=True, text=True)
    return r.returncode, r.stdout


def test_savings_and_predictions_by_hand(tmp_path):
    rc, out = _run(tmp_path, BPHASE, "--base-a", "1000000", "--base-b", "900000",
                   "--jobs-a", "2", "--jobs-b", "1")
    assert rc == 0, out
    assert "PREDICT_JOB lat 0 from 455000 to 199000 saving 256000" in out
    assert "PREDICT_JOB lat 40 from 456000 to 200000 saving 256000" in out
    assert "PREDICT_JOB lat 80 from 457000 to 202000 saving 255000" in out
    assert "PREDICT_LEVER lanes lat 40 saving 106000" in out
    assert "PREDICT_LEVER nwide lat 40 saving 108000" in out
    assert "PREDICT_CONSIST lat 40 card_job 459417 bench_job 456000 residual 3417" in out
    # 1,000,000 - 2 x 256,000 = 488,000;  900,000 - 256,000 = 644,000
    assert "PREDICT die A lat 40 predicted 488000 pair_tok_s %.3f" % (125e6 / (488000 + 644000)) in out
    assert "PREDICT die B lat 80 predicted 645000" in out
    assert out.rstrip().endswith("PREDICT_DONE off 0")


def test_band_check_both_ways(tmp_path):
    # die A band: 488,000 (lat 0, 40) .. 490,000 (lat 80); tol 2,000
    rc, out = _run(tmp_path, BPHASE, "--base-a", "1000000", "--base-b", "900000",
                   "--jobs-a", "2", "--jobs-b", "1", "--measured-a", "491900", "--measured-b", "640000")
    assert "PREDICT_CHECK die A measured 491900 band 488000..490000 outside 1900 OK" in out
    assert "PREDICT_CHECK die B measured 640000 band 644000..645000 outside 4000 OFF" in out
    assert "PREDICT_DONE off 1" in out


def test_missing_rows_refused(tmp_path):
    rc, out = _run(tmp_path, "BPHASE_TOTAL L4_N0_lat40 456000\n")
    assert rc != 0 and out.startswith("PREDICT_FAIL"), out
```

```bash
python3 -m pytest -q -p no:asyncio hw/jc/host/test_jc_blanes_predict.py | tail -1
git add hw/jc/host/jc_blanes_predict.py hw/jc/host/test_jc_blanes_predict.py
git commit -m "jc host: jc_blanes_predict.py, the per-die seam-cycle band for B at 16 lanes with NWIDE, from sim/bphase27.sh"
```
Expected (MEASURED, plan scratch): `3 passed`.

- [ ] **Step 3: The predictor reads rev 2's rows (MEASURED in planning: `5 passed`, and the conversion's teeth: with the ns rows read as `int(ns*mhz/1000) + 1`, `1 failed`).** Save the test addition as `$BL/t22_tests.py.txt`:

```python
BPHASE_X = """\
BPHASE_TOTAL_NS X3_lat0ns 640000
BPHASE_TOTAL_NS X3_lat320ns 648000
BPHASE_TOTAL_NS X3_lat640ns 656000.5
"""


def test_rev2_ns_rows_convert_at_125(tmp_path):
    # X3 at 125 MHz: 640,000 ns = 80,000; 648,000 = 81,000; 656,000.5 = 82,000.06 -> 82,000
    p1 = tmp_path / "bphase.txt"
    p1.write_text(BPHASE)
    p2 = tmp_path / "bphase27x.txt"
    p2.write_text(BPHASE_X)
    r = subprocess.run([sys.executable, TOOL, str(p1), str(p2), "--to", "X3",
                        "--base-a", "1000000", "--base-b", "900000", "--jobs-a", "2", "--jobs-b", "1"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "PREDICT_JOB lat 0 from 455000 to 80000 saving 375000" in r.stdout
    assert "PREDICT_JOB lat 40 from 456000 to 81000 saving 375000" in r.stdout
    assert "PREDICT_JOB lat 80 from 457000 to 82000 saving 375000" in r.stdout
    # 1,000,000 - 2 x 375,000 = 250,000
    assert "PREDICT die A lat 40 predicted 250000" in r.stdout


def test_rev2_latency_not_a_whole_cycle_refused(tmp_path):
    p = tmp_path / "x.txt"
    p.write_text("BPHASE_TOTAL_NS X3_lat321ns 640000\n")
    r = subprocess.run([sys.executable, TOOL, str(p), "--to", "X3"], capture_output=True, text=True)
    assert r.returncode != 0 and "PREDICT_FAIL" in (r.stdout + r.stderr)
```
and the edit as `$BL/edit_t22.py` (it reads the test addition from its own directory), run from the repo root (`EDIT_T22 OK`):

```python
#!/usr/bin/env python3
"""Plan 2026-11-23-b-lanes-nwide Task 22: jc_blanes_predict.py reads rev 2's profile.
sim/bphase27x.sh writes `BPHASE_TOTAL_NS <row>_lat<ns>ns <ns>` (three clocks: a job's
length is a time, R30); this converts each to clk_core-equivalent cycles at --mhz and
lat<ns> to the clk_core latency it equals (320 ns = 40 at 125 MHz), so rev 1's
`BPHASE_TOTAL L4_N0_lat40` (today's card) and rev 2's rows compare at the same latency.
`--to` names the levered row (default L16_N1, rev 1's; rev 2 passes X3 or X1).  Several
bphase files may be given.  Run from the repo root."""
p = "hw/jc/host/jc_blanes_predict.py"
s = open(p).read()
def rep(old, new):
    global s
    n = s.count(old)
    assert n == 1, "anchor x%d: %r" % (n, old[:70])
    s = s.replace(old, new)
rep('''def read_totals(path):
    tot = {}
    for line in open(path):
        m = re.match(r"^BPHASE_TOTAL (L\\d+_N[01])_lat(\\d+) (\\d+)\\s*$", line)
        if m:
            tot[(m.group(1), int(m.group(2)))] = int(m.group(3))
    return tot
''', '''def read_totals(paths, mhz=125.0):
    """{(row, clk_core latency): clk_core-equivalent cycles}.  BPHASE_TOTAL lines are
    clk_core cycles already; BPHASE_TOTAL_NS lines (rev 2, three clocks) are converted at
    `mhz`, their latency from ns to the clk_core cycles it equals."""
    tot = {}
    for path in paths:
        for line in open(path):
            m = re.match(r"^BPHASE_TOTAL (L\\d+_N[01])_lat(\\d+) (\\d+)\\s*$", line)
            if m:
                tot[(m.group(1), int(m.group(2)))] = int(m.group(3))
                continue
            m = re.match(r"^BPHASE_TOTAL_NS (\\w+?)_lat(\\d+)ns (\\d+(?:\\.\\d+)?)\\s*$", line)
            if m:
                lat = int(m.group(2)) * mhz / 1000.0
                if abs(lat - round(lat)) > 1e-6:
                    raise SystemExit("PREDICT_FAIL %s: lat %s ns is not a whole clk_core cycle"
                                     % (path, m.group(2)))
                tot[(m.group(1), int(round(lat)))] = int(round(float(m.group(3)) * mhz / 1000.0))
    return tot
''')
rep('''    ap.add_argument("bphase")
''', '''    ap.add_argument("bphase", nargs="+")
    ap.add_argument("--to", default="L16_N1")
''')
rep('''    tot = read_totals(a.bphase)
    base = {"A": a.base_a, "B": a.base_b}
    jobs = {"A": a.jobs_a, "B": a.jobs_b}
    pr = predict(tot, base, jobs)
    if 40 not in pr:
        print("PREDICT_FAIL %s has no L4_N0_lat40 and L16_N1_lat40 BPHASE_TOTAL pair" % a.bphase)
        return 1
    for lat in sorted(pr):
        print("PREDICT_JOB lat %d from %d to %d saving %d"
              % (lat, tot[("L4_N0", lat)], tot[("L16_N1", lat)], pr[lat][0]))
''', '''    tot = read_totals(a.bphase, a.mhz)
    base = {"A": a.base_a, "B": a.base_b}
    jobs = {"A": a.jobs_a, "B": a.jobs_b}
    pr = predict(tot, base, jobs, dst=a.to)
    if 40 not in pr:
        print("PREDICT_FAIL %s has no L4_N0_lat40 and %s_lat40 pair" % (" ".join(a.bphase), a.to))
        return 1
    for lat in sorted(pr):
        print("PREDICT_JOB lat %d from %d to %d saving %d"
              % (lat, tot[("L4_N0", lat)], tot[(a.to, lat)], pr[lat][0]))
''')
open(p, "w").write(s)

t = "hw/jc/host/test_jc_blanes_predict.py"
s = open(t).read()
add = open(__file__.replace("edit_t22.py", "t22_tests.py.txt")).read()
assert "test_rev2_ns_rows_convert_at_125" not in s
open(t, "w").write(s.rstrip("\n") + "\n\n\n" + add)
print("EDIT_T22 OK")
```
```bash
python3 -m pytest -q -p no:asyncio hw/jc/host/test_jc_blanes_predict.py | tail -1
git add hw/jc/host/jc_blanes_predict.py hw/jc/host/test_jc_blanes_predict.py
git commit -m "jc host: jc_blanes_predict.py reads BPHASE_TOTAL_NS (three clocks) and takes --to"
```
Expected: `5 passed`.

- [ ] **Step 4: Write `sim/bphase27x.sh`** as described (copy `sim/bphase27.sh`, change the two loops and the sentinels, and nothing else: its `BPHASE_BLOCK` regex is Task 3's, verbatim, P3; its SRCS already hold `rtl/gdn_eng_pkg.vhd`, `rtl/async_fifo.vhd`, `rtl/gdn_bxfer.vhd` and `rtl/mv_tsync.vhd`, which Tasks 7, 13 and 14 appended to `sim/bphase27.sh`, P2). Check `grep -cF 'BPHASE_BLOCK lanes=[0-9]+( engines=[0-9]+)? token=1 cycles=[0-9]+' sim/bphase27.sh sim/bphase27x.sh` prints 1 for each. Commit.

- [ ] **Step 5: Run it (workstation, one GHDL at a time, about 5 GB; hours)**, then the band (the rev 1 band too, for the record: the same command with `--to L16_N1` on `$D/bphase.txt` alone):

```bash
OUT=/mnt/storage/fk33_builds/scratch/blanes/bphase27x_$(date +%F)
bash sim/bphase27x.sh $OUT > $BL/bphase27x.out 2>&1
grep -E '^BPHASE(_TOTAL_NS|_BLOCK|_DONE|_FAIL)' $BL/bphase27x.out
D=hw/jc/card/results/blanes_bench_<the date of Task 3 Step 4>
NB=<3 or 1, from docs/debugging/<date>_b-census-27b.md (Task 18 Step 5)>
DX=hw/jc/card/results/blanes_bench_x_$(date +%F); mkdir -p $DX; cp $OUT/bphase27x.txt $DX/
python3 hw/jc/host/jc_blanes_predict.py $D/bphase.txt $DX/bphase27x.txt --to X$NB | tee $DX/predict_bench_x.txt
git add $DX/bphase27x.txt $DX/predict_bench_x.txt
git commit -m "B rev 2 profile at 450/225/125: job <ns> ns (<cycles> equivalent), prediction <A>/<B>, <x.xx> tok/s pair (DERIVED)"
```
Expected: `BPHASE_DONE`; both block runs bit-exact; `PREDICT_DONE off 0`. The header's ESTIMATE band (job about 77,700 to 91,350 equivalent, pair about 6.3 to 6.5 tok/s at NB 3) is replaced by these numbers; a job outside it is recorded with which phase moved, not explained away.

---

### Task 23: The full gate

**Files:** none.

- [ ] **Step 1: Run (`--jobs 1`; hours; the workstation or the BC-250)**

```bash
REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/gate_$(date +%F) bash sim/regress.sh --jobs 1 > $BL/gate.out 2>&1
grep -E '^ OVERALL|^ REGRESSION' $BL/gate.out
grep -E '^(FAIL|TIMEOUT|ERROR|NOVERDICT|NOCHECK) ' $BL/gate.out
grep -cE '^PASS +sim:tb_(gdn_block_vec_(d128|l16|h3|h3c)|bmover_phases_(27b|xrst)|gdn_y_emit_hperm|gdn_bxfer|llama_top_(bh2|bsplit))' $BL/gate.out
```
Expected: the count line prints `21` (`_d128`, `_l16`, `_h3`, `_h3c`; six `tb_bmover_phases_27b*` and `_xrst`; `hperm`; four `gdn_bxfer`; `_bh2`; four `bsplit`); every row this plan added PASS (rev 1's four; Task 7's `hperm`; Task 9's `h3`, `h3c`; Task 10's `_27b_h3`, `_bh2`; Task 13's four `bxfer`; Task 14's four split mover rows; Task 15's four `bsplit` rows); every other row as at HEAD except the pre-existing `pcieep` FAIL (R12). Many failures in files this plan never touched mean contention: re-run quiet. Do not edit `sim/regress.sh` while it runs.

- [ ] **Step 2: Host suites and mutant tables**

```bash
python3 -m pytest -q -p no:asyncio hw/jc/card hw/jc/host hw/jc/a450 hw/jc/b225 | tail -1
python3 tools/gen_cardtop.py --check --bench | tail -1
env -u FK33_A_LEVERS -u FK33_A_ROWS_IF -u FK33_B_LEVERS -u FK33_B_NB_ENG -u FK33_C_KV_BLOCK -u FK33_C_MAXPOS -u FK33_MODEL python3 hw/fk33/gen_fk33_card.py --check | tail -1
env -u JC_A_CLK_SPLIT -u JC_A_LEVERS -u JC_A_TILED -u JC_B_LEVERS -u JC_B_NB_ENG -u JC_CLK_CORE_MHZ -u JC_LINK_RATE -u JC_LINK_REFCLK python3 hw/jc/card/gen_jc_card.py --check | tail -1
python3 hw/jc/b225/gen_b225_top.py --check | tail -1
python3 sim/check_elab_rows.py | tail -1
for t in b_lanes16 b_lanes16_attr b_nwide27 b_nwide27_attr b_heng3 b_heng3_attr b_bxfer b_bxfer_attr b_bsplit_rst b_bsplit_rst_attr \
         b_bsplit_top_rst b_bsplit_top_rst_attr; do
  MUTATE_ROOT=/mnt/storage/fk33_builds/scratch/blanes/mut python3 sim/mutate_rows.py sim/mutants/$t.json > $BL/gmut_$t.log 2>&1
  echo "TABLE $t $(grep -hE '^MUTANTS_(OK|FAIL)' $BL/gmut_$t.log)"
done
```
Expected: the host suites pass but the history-only test (Task 5); `GEN_CARDTOP_CHECK: OK`; `FK33_CARD_CHECK: OK`; `JCCARD_CHECK: PASS`; `GEN_B225_TOP_CHECK OK`; `ELABROWS PASS ... 13 exempt`; every table `MUTANTS_OK` (the rev 1 tables on their closures as Tasks 7, 13 and 14 extended them, P2; `b_bxfer` and `b_bxfer_attr` `MUTANTS_OK 9`, P11). Record the counts in the gate note with Task 17's elaboration table.

---

### Task 24: The card build (MAIN SESSION ONLY, needs Oren's go)

One build: `JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 JC_B_LEVERS=1`, explore, over-constraint 2.15, `--b-place` and `JC_B_NB_ENG` from Task 18's decision (`BP` and `NB` below), only after Task 20's B gate design passed. Ask Oren with AskUserQuestion ("Stop llama-server and build" / "Hold").

**Files:**
- Create (results): `hw/jc/card/results/jccard_blanes1_<YYYY-MM-DD>/`

**Interfaces:**
- Consumes: Tasks 1 to 23 committed; Task 18's decision; Task 20's `B225RUN_PASS`.
- Produces: `/mnt/storage/fk33_builds/jccard_blanes1/results/jc_card.bit` (Task 25).

- [ ] **Step 1: Budget and lane.** No Vivado present (by `/proc/PID/exe`); `llama-server` stopped (Oren's call); about 47 GB including swap, stated out loud with `free -g` and swap in use. Nothing else of this plan's (no GHDL 27B run, no census) runs beside it.

- [ ] **Step 2: Dry run**

```bash
BP=<slr0 or slr1, from docs/debugging/<date>_b-census-27b.md>
NB=<3 or 1, from the same record>
JC_LINK_REFCLK=gtg JC_LINK_RATE=10.3125 JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 JC_B_LEVERS=1 JC_B_NB_ENG=$NB \
  bash hw/jc/card/run_card.sh --dry-run --clk-mhz 125 --impl explore --overconstrain-ns 2.15 --b-place $BP \
  /mnt/storage/fk33_builds/jccard_blanes1 2>&1 \
  | grep -E '^JCCARD_(A_ENV|A_LEVERS|B_LEVERS|B_NB_ENG|B_PLACE|OVERCONSTRAIN)|FK33_B_LEVERS=1'
```
Expected: `JCCARD_A_ENV JC_A_TILED=1 JC_A_CLK_SPLIT=1`, `JCCARD_A_LEVERS JC_A_LEVERS=1`, `JCCARD_B_LEVERS JC_B_LEVERS=1`, `JCCARD_B_NB_ENG <NB>`, `JCCARD_OVERCONSTRAIN ns=2.15`, `JCCARD_B_PLACE b_place=<BP>`, and the `gen_fk33_card.py` command carrying `FK33_B_LEVERS=1`.

- [ ] **Step 3: The build; check the configuration in its first minutes**

```bash
JC_LINK_REFCLK=gtg JC_LINK_RATE=10.3125 JC_A_TILED=1 JC_A_CLK_SPLIT=1 JC_A_LEVERS=1 JC_B_LEVERS=1 JC_B_NB_ENG=$NB \
  bash hw/jc/card/run_card.sh --clk-mhz 125 --impl explore --overconstrain-ns 2.15 --b-place $BP \
  /mnt/storage/fk33_builds/jccard_blanes1 2>&1 | tee /mnt/storage/fk33_builds/jccard_blanes1.run.out
```
As soon as `JCCARD_BD_DONE` appears in `/mnt/storage/fk33_builds/jccard_blanes1/build.log`:
```bash
B=/mnt/storage/fk33_builds/jccard_blanes1/build.log
W8=/mnt/storage/fk33_builds/jccard_blanes1/src/hw/fk33/rtl/fk33_card.vhd
grep -E '^JCCARD_(B_LEVERS_STAMP|B_PLACE_ARG|BD_DONE)|^FK33_UNCONNECTED count' $B
grep -E 'env  FK33_(A|B)_LEVERS' $W8
grep -E 'B_RECUR_LANES +=> 16|B_NWIDE +=> true|B_NB_ENG +=> [13]|B_CLK_SPLIT +=> true' $W8
```
Expected: `JCCARD_B_LEVERS_STAMP 1`, `JCCARD_B_PLACE_ARG <BP>`, `JCCARD_BD_DONE`, `FK33_UNCONNECTED count=0`; the wrapper stamped `FK33_A_LEVERS   = 1` and `FK33_B_LEVERS   = 1`; all four generics present (`B_NB_ENG` equal to `NB`). A miss is a configuration error: stop the build and fix it before paying for the route.

After synthesis (the generics as bound, the authoritative record; ruling R3):
```bash
grep -E '^JCCARD_(LEVER|LEVERS_OK)' $B
grep -hE 'Parameter (RECUR_LANES|NWIDE|NB_ENG|CLK_SPLIT) bound to' /mnt/storage/fk33_builds/jccard_blanes1/proj/jc_card.runs/jcc_card_0_synth_1/jcc_card_0.vds | sort | uniq -c
```
Expected: `JCCARD_LEVER NWIDE on (...)`, `JCCARD_LEVER RECUR_LANES 16 (7 occurrence(s), all bound to 16)` (7 is `jccard_ajob1d`'s count; a different count is recorded, not a failure, if all are 16), `JCCARD_LEVER NB_ENG <NB>`, `JCCARD_LEVER CLK_SPLIT on`, `JCCARD_LEVERS_OK NWIDE=on RECUR_LANES=16 NB_ENG=<NB> CLK_SPLIT=on SWEEP_PIPE=off SCORE_EARLY=off` (Task 21's extension of the check).

After placement, with `--b-place slr0`:
```bash
grep -E '^JCCARD_(B_PBLOCK|B_PLACED|CARD_SLR_NONB|A450_PBLOCKS|CARD_PBLOCK)' $B
```
Expected: `JCCARD_B_PBLOCK pb_b_slr0 saxi 30 port_column X7 ... columns {7} children {pb_a450_ip_x7} ...`; `JCCARD_B_PLACED ... unplaced 0 ... share >= 0.800 ... ok`; `JCCARD_CARD_SLR_NONB ... share_slr0 <= 0.0100`; the A floorplan line at 24/24 tiles (spec 2.3). With `--b-place slr1`: `JCCARD_B_PLACED skipped (...)`.

At the end:
```bash
grep -E '^JCCARD_(DONE|FAIL)' $B | tail -1
grep -E '^JCCARD_(OVERCONSTRAIN_RELEASED|A450_SPLIT|A450_PBLOCKS|LINK_CDC_UNEXPECTED|B_CDC_UNEXPECTED|GT_LOC|WNS|WNS_CLK|WHS)|^ECOA_DONE' $B
```
Expected: `^JCCARD_DONE`, `JCCARD_WNS` >= 0, `JCCARD_WNS_CLK clk_core|aclk_a|bclk` each >= 0 (spec 3.8, R32), `JCCARD_WHS` >= 0, `JCCARD_B_CDC_UNEXPECTED 0` (Task 21), `ECOA_DONE commons=1`, `JCCARD_GT_LOC GTYE4_CHANNEL_X0Y0`, `JCCARD_LINK_CDC_UNEXPECTED 0` (as on `jccard_ajob1d`). `JCCARD_FAIL timing` on `bclk` or on the mover at `aclk_a`: compare against Task 20's B gate design (the same RTL, the same crossings) before anything else; the difference is the card's congestion around X7. Write `docs/debugging/<date>_jccard-blanes-timing.md` and ask Oren; the fallbacks are `JC_B_NB_ENG=1` (spec 2.6) or `--b-place slr1` with `JC_B_NB_ENG=1` (his call, a second build).

- [ ] **Step 4: Copy into the repo on `JCCARD_DONE`**

```bash
S=/mnt/storage/fk33_builds/jccard_blanes1
D=hw/jc/card/results/jccard_blanes1_$(date +%F)
mkdir -p $D
cp $S/results/jc_card.bit $S/results/jc_card.ltx $S/PROVENANCE.txt $S/results/route_status.rpt \
   $S/results/utilization.rpt $S/results/clock_interaction.rpt $S/results/cdc_summary.rpt \
   $S/results/exceptions.rpt $D/
gzip -c $S/results/timing_summary.rpt > $D/timing_summary.rpt.gz
gzip -c $S/results/utilization_hier.rpt > $D/utilization_hier.rpt.gz
gzip -c $S/build.log > $D/build.log.gz
(cd $D && sha256sum jc_card.bit > BITSTREAM.sha256)
grep -E 'gb_(real|split)\.(u_gdn|gen_st_tier\.u_state|gen_st_tier\.u_jobseq|u_bsplit) ' $S/results/utilization_hier.rpt | cut -c1-240
```
The last line is B's routed, in-context cost (against `jccard_ajob1d`: `u_gdn` 60,025 LUT, 141 DSP; `u_state` 7,638 LUT, 56 RAMB36, 48 URAM; `u_jobseq` 2,867 LUT); put it in Task 25's record beside the census. `grep -E 'jc_b_levers=1|jc_b_nb_eng=|b_place=' $D/PROVENANCE.txt` must show all three.

---

### Task 25: The silicon gate (MAIN SESSION ONLY)

K1 values, cycles against the prediction, the 500-token test, and the breakdown sweep for the measured B job. Never a subagent: every step opens the broker, the BMC or the JTAG. Lane, NWIDE, engine and clock attribution is from the bench only (they are build-time generics, not program flags): the record says so (spec 3.9).

**Files:**
- Create: `docs/debugging/<YYYY-MM-DD>_jc-b-lanes-nwide-silicon.md`
- Create (results): `hw/jc/card/results/jccard_blanes1_<date>/` gains `token_cycles.txt`, `k1_p3.ids`, `predict.txt`, `analysis.txt`
- Create (outside the repo): `/mnt/storage/fk33_builds/jccard_blanes1/silicon/`, `/mnt/storage/fk33_builds/breakdown_blanes_<YYYY-MM-DD>/`, on the BC-250 `~/jcblanes/`

**Interfaces:**
- Consumes: Task 24's bitstream; the program set `/mnt/storage/fk33_builds/jc_ajob_progs_2026-11-20b` (unchanged: no program change in this plan; `token.dtbl` is `p3`); Task 22's `jc_blanes_predict.py`, Task 3's `bphase.txt` and Task 22's `bphase27x.txt`; `/mnt/storage/fk33_builds/breakdown_ajob_2026-11-20/{run_sweep.sh,gen_tables.sh,analyze_sweep.py,dryrun.sh}`.
- Produces: the K1 verdict, the MEASURED seam cycles and their `PREDICT_CHECK`, the ctxtest verdict, the MEASURED `B_JOB`.

- [ ] **Step 1: Program and load (MAIN SESSION ONLY)**

The runbook (`docs/superpowers/plans/2026-10-09-jc-silicon-runbook.md`) sections 1 to 3, as `jccard_ajob1d` ran them (`docs/debugging/2026-11-20_jc-a-job-overhead-silicon.md`, Procedure 1):
```bash
source /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/env.sh
REPO=/home/orencollaco/GitHub/llama.vhdl-blanes
W=/mnt/storage/fk33_builds/jccard_blanes1/silicon; mkdir -p $W
PS=/mnt/storage/fk33_builds/jc_ajob_progs_2026-11-20b
cp -a $PS/card0 $W/card0; cp -a $PS/card1 $W/card1
MAN0=/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json
MAN1=/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc/manifest.json
python3 $REPO/hw/jc/host/jc_side_image.py $MAN0 $W/card0
python3 $REPO/hw/jc/host/jc_side_image.py $MAN1 $W/card1
ssh labuser@192.0.2.1 "grep -i cachyos /var/lib/misc/dnsmasq.leases"   # resolve the BC-250 every time
```
Set `BC=labuser@<that address>` and `BCW=/home/labuser/jcblanes`. On the BC-250, make `~/jcblanes`, copy `~/jcajob/load_all.sh` into it and change its run directory from `jcajob` to `jcblanes` (read it first; change nothing else). Copy the bitstream across and program both dies:
```bash
scp /mnt/storage/fk33_builds/jccard_blanes1/results/jc_card.bit $BC:$BCW/jccard_blanes1.bit
```
On the BC-250: `sqrl_bridge C$BMC $BCW/jccard_blanes1.bit,$BCW/jccard_blanes1.bit skip 2>&1 | tee $BCW/program.log`. `sqrl_bridge` ignores SIGINT and keeps the BMC after "Bitstream Loaded": once that line appears in the log, stop it with TERM by its `/proc/PID/exe` (never `pkill -f`), before any `coe_load.py`. Then `rsync -a $W/card0/ $BC:$BCW/card0/ && rsync -a $W/card1/ $BC:$BCW/card1/`, run `bash $BCW/load_all.sh` there (broker not running), and read its log. Gate: `JCVERIFY_PASS 7170 pieces, 0 bad` (A), `6750 pieces, 0 bad` (B), `3 pieces, 0 bad` per side image (four lines). Then runbook 3.4 (broker in `$BCW`; `LANE_OK`, `FWD_OK` with `SOCK=$W/broker.sock`) and 3.5 (seam ID and CAPS on both dies, `err=0`, `faults 0x00000000`, image MATCH).

- [ ] **Step 2: K1 and the seam cycles (MAIN SESSION ONLY).** Save as `$W/step2.sh` (the `jccard_ajob1d` script with `p3` only and this card's paths):

```bash
#!/bin/bash
# plan 2026-11-23-b-lanes-nwide Task 25 Step 2: K1 with the card's program on jccard_blanes1
source /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/env.sh
REPO=/home/orencollaco/GitHub/llama.vhdl-blanes
W=/mnt/storage/fk33_builds/jccard_blanes1/silicon
PS=$W; SOCK=$W/broker.sock
MAN0=/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json
MAN1=/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc/manifest.json
export JC_SOCK=$SOCK JC_BC=${BC:?set BC to the resolved BC-250 address} JC_BMC=$BMC JC_BCW=/home/labuser/jcblanes \
  JC_BC_MAN0='~/jc_models/qwen38-27b-card0-b0-32-ownpc/manifest.json' \
  JC_BC_MAN1='~/jc_models/qwen38-27b-card1-b33-63-ownpc/manifest.json'
n=p3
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
```
```bash
BC=<resolved> bash $W/step2.sh | tee $W/token_cycles.txt
```
Expected: `K1 p3 last 8678`, `K1_ANCHOR_OK p3` (spec 3.9: values bit-identical to `jc27b_ownpc_2026-11-11`), two `KCYC p3 die A|B <n> faults 0x00000000`. A value difference stops the plan: the levered B changed a value on silicon that no bench saw; open a debugging file. The first suspect is a crossing (three clock domains: a CDC defect is invisible to every single-clock bench and only probabilistic in the multi-clock ones); bisect with `JC_B_NB_ENG=1` and then a build without the split (Oren's call, a build each).

- [ ] **Step 3: Cycles against the prediction**

```bash
D=hw/jc/card/results/blanes_bench_<date of Task 3 Step 4>
DX=hw/jc/card/results/blanes_bench_x_<date of Task 22 Step 5>
A=$(awk '/^KCYC p3 die A/{print $5}' $W/token_cycles.txt); Bc=$(awk '/^KCYC p3 die B/{print $5}' $W/token_cycles.txt)
python3 $REPO/hw/jc/host/jc_blanes_predict.py $D/bphase.txt $DX/bphase27x.txt --to X$NB --measured-a $A --measured-b $Bc | tee $W/predict.txt
```
Expected: two `PREDICT_CHECK ... OK` and `PREDICT_DONE off 0` (spec 3.6: within about 2k per die of the band). An `OFF` does not fail the task (values are the gate); it means the bench is not the card for B's job: record the measured numbers and the `PREDICT_CONSIST` lines, and let Step 5's `B_JOB` say where the difference sits. The pair tok/s is `125e6 / (A + B)` (DERIVED from the seam counters).

- [ ] **Step 4: The 500-token context test (MAIN SESSION ONLY)**

`jccard_ajob1d`'s `step4.sh` with this card's paths and `jccard_ajob1d`'s ids as the comparison:
```bash
source /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/env.sh
REPO=/home/orencollaco/GitHub/llama.vhdl-blanes; W=/mnt/storage/fk33_builds/jccard_blanes1/silicon; SOCK=$W/broker.sock
MAN0=/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json
MAN1=/mnt/storage/llama-models/qwen38-27b-card1-b33-63-ownpc/manifest.json
export JC_SOCK=$SOCK JC_BC=$BC JC_BMC=$BMC JC_BCW=/home/labuser/jcblanes \
  JC_BC_MAN0='~/jc_models/qwen38-27b-card0-b0-32-ownpc/manifest.json' \
  JC_BC_MAN1='~/jc_models/qwen38-27b-card1-b33-63-ownpc/manifest.json'
C=/mnt/storage/fk33_builds/jccard_blanes1/ctxtest; mkdir -p $C
export JC_RUN0=$W/card0 JC_RUN1=$W/card1 JC_MAN0=$MAN0 JC_MAN1=$MAN1 \
  JC_LOOP_ARGS="--resend-max 1000" JC_QTK=$QTK JC_EMBED=$EMB
cd $REPO
JC_LOOP=1 bash $REPO/hw/jc/host/jc_ctxtest.sh pair   $C/n500  500 > $C/ctx_pair.log 2>&1
JC_LOOP=1 bash $REPO/hw/jc/host/jc_ctxtest.sh single $C/n500s 500 > $C/ctx_single.log 2>&1
grep -E '^CTXTEST_(PASS|FAIL)' $C/ctx_pair.log $C/ctx_single.log
for t in input output; do
  cmp $C/n500/${t}_r1.ids  /mnt/storage/fk33_builds/jccard_ajob1d/ctxtest/n500/${t}_r1.ids  && echo "IDS_SAME n500 $t"
  cmp $C/n500s/${t}_r1.ids /mnt/storage/fk33_builds/jccard_ajob1d/ctxtest/n500s/${t}_r1.ids && echo "IDS_SAME n500s $t"
done
```
Expected: `CTXTEST_PASS` pair and single, four `IDS_SAME` (spec 3.9). The context tests' wall time is host-transport bound and is not a speed figure.

- [ ] **Step 5: The breakdown sweep (MAIN SESSION ONLY; hours)**

The 2026-11-20 tools, copied unchanged (same programs, same job counts):
```bash
BD=/mnt/storage/fk33_builds/breakdown_blanes_$(date +%F); mkdir -p $BD
cp /mnt/storage/fk33_builds/breakdown_ajob_2026-11-20/run_sweep.sh /mnt/storage/fk33_builds/breakdown_ajob_2026-11-20/gen_tables.sh \
   /mnt/storage/fk33_builds/breakdown_ajob_2026-11-20/analyze_sweep.py /mnt/storage/fk33_builds/breakdown_ajob_2026-11-20/dryrun.sh $BD/
REPO=$REPO S=$W bash $BD/gen_tables.sh | grep -E '^(FULL_EQUAL|FULL_DIFF|PREFIX_CHECK|GEN_TABLES)'
REPO=$REPO S=$W bash $BD/dryrun.sh 2>&1 | tail -3
JC_SOCK=$SOCK REPO=$REPO S=$W JC_CONTROL_EXPECT_A=$A JC_CONTROL_EXPECT_B=$Bc \
  bash $BD/run_sweep.sh all 2>&1 | tee $BD/runs_all.out | grep -E '^(SWEEP_DONE|SWEEP_ABORT|K1_ANCHOR_OK|K1_ANCHOR_FAIL)'
python3 $BD/analyze_sweep.py --runs $BD/runs --check $BD/check --pads-b 0 | tee $BD/runs/analysis.txt \
  | grep -E '^(BRKTAB die . (B_JOB|C_JOB|A) |BRK_CLOSURE|BRK_ANALYSIS)'
```
Expected: `FULL_EQUAL` both dies, `PREFIX_CHECK ... bad=0` both, `GEN_TABLES_OK`; the dry run passes; `SWEEP_DONE` and `K1_ANCHOR_OK`; `BRK_CLOSURE ... OK` both dies (`BRK_IDENTITY` failed on both dies on 2026-11-15 and 2026-11-20 for a known reason, recorded there; the closure carries the totals); `BRK_ANALYSIS_DONE`. The MEASURED `B_JOB` mean against 459,417 (2026-11-20) and against the bench's `X<NB>` totals at 0/320/640 ns (converted at 125 MHz) is the attribution; `C_JOB` against 105,313 is the check on B and C's shared grant, which now runs on aclk_a with C behind three converters: a change here is the converters' latency, recorded with its number.

- [ ] **Step 6: The record and the commit**

Write `docs/debugging/<date>_jc-b-lanes-nwide-silicon.md` in CLAUDE.md's shape: the question (the spec's goal and the predicted band), the answer up front (K1, the measured cycles per die, the pair tok/s DERIVED from them, `B_JOB` before and after), the procedure (Steps 1 to 5 and what each isolates), the raw `K1`, `KCYC`, `PREDICT*`, `CTXTEST`, `IDS_SAME`, `BRKTAB` lines, Task 18's census beside Task 24's routed B cost and Task 20's gate WNS, Measured and REJECTED, traps (the census is not the routed cost; the ctxtest wall time is not a speed figure; lever attribution is bench-only), corrections, and what stays open (the JC's HBM read latency through its converters is still not measured directly; the prediction only bounds it). Then:
```bash
D=hw/jc/card/results/jccard_blanes1_<the date of Task 24's build>
cp $W/token_cycles.txt $W/predict.txt $W/k1_p3.ids /mnt/storage/fk33_builds/breakdown_blanes_<date>/runs/analysis.txt $D/
git add $D/jc_card.bit $D/jc_card.ltx $D/PROVENANCE.txt $D/route_status.rpt $D/utilization.rpt \
        $D/clock_interaction.rpt $D/cdc_summary.rpt $D/exceptions.rpt $D/timing_summary.rpt.gz \
        $D/utilization_hier.rpt.gz $D/build.log.gz $D/BITSTREAM.sha256 $D/token_cycles.txt $D/predict.txt \
        $D/k1_p3.ids $D/analysis.txt docs/debugging/<date>_jc-b-lanes-nwide-silicon.md
git commit -m "B levered and re-clocked on silicon: K1 8678, <A>/<B> cycles, B_JOB <n>, <x.xx> tok/s pair derived"
```
Fill in the dates and numbers before committing. Update `docs/WORKLOG.md`'s board line for this track in the same commit if the main session keeps it there.

---

## Self-review (against spec rev 2, 2026-11-24)

| Spec item | Where | Note |
|---|---|---|
| 2.1 L: `B_RECUR_LANES=16` | Tasks 1, 5, 17, 24 | rev 1 unchanged; 32 lanes refused (`d_bl32`) |
| 2.2 N: NWIDE | Tasks 1, 5 | R1, R2 |
| 2.3 H: three engines, lockstep, one key head broadcast | Task 9 | R19 (G mod KH), R22 (added ports) |
| 2.3 per-engine head emit, shared chain, fixed order | Task 8 | R20 (z follows the order) |
| 2.3 `in_head`, y by head | Task 7 | R21 (`HEAD_ADDR` generic) |
| 2.3 per-group state and exponent banks, vbuf ports | Tasks 9, 10 | R23 (banks by instancing) |
| 2.3 emit-chain deadline | Task 11 | R35 (bclk cycles, `EMIT_PAD` bisection) |
| 2.4 bclk = aclk_a/2, same MMCM | Task 16 | R17 (`clk_wiz_a/clk_out2`, related clocks) |
| 2.4 reset topology, STRAY-NEXTJOB extension | Tasks 14, 15, 16 | R29 |
| 2.4 mover on aclk_a, store on bclk, async FIFOs | Tasks 13, 14 | R24 (one tagged pair, 512 bits), R25 |
| 2.4 adapter crossings (job, params, q/k/v/z, y, done, err) | Task 15 | R26, R27 (captures move with the block) |
| 2.4 grant on aclk_a, C behind its own converters | Task 16 | R16, R28 |
| 2.4 the norm fetch on B's read master | Task 15 | R18 (not in the spec's table) |
| 2.5 `JC_B_LEVERS` requires `JC_A_CLK_SPLIT`; off = byte for byte | Tasks 5, 16 | R31, R34 (`--omit`) |
| 2.6 placement X7 or SLR1, NB_ENG 1 fallback from the census | Task 18 | three arms; the decision rule in Step 5 |
| 3.1 profile in native and 125-equivalent cycles | Tasks 3, 22 | R30 (latency in ns) |
| 3.2 values: all combinations, NB 1 vs 3, token 0 vs 1 | Tasks 2, 9, 10, 15, 22 | DIM-128 rows in the gate, 27B once (R6) |
| 3.3 multi-clock benches, ratio-swept | Tasks 13, 14, 15 | 450/225, 450/200, drift, inverted; 125/100 for clk_core |
| 3.4 teeth: rev 1's, head-group skew, dropped `in_head`, FIFO full/empty, missing grant synchroniser | Tasks 4, 12, 13, 14, 15, 20 | the synchroniser by report_cdc (R28); reset order by Task 14's mid-job reset and Task 15's one-cycle reset (RR1); the FULL off-by-one is MEASURED unobservable through `gdn_bxfer`'s guard and recorded as a finding (P11), the EMPTY one is killed; every KILLED FIFO row has a surviving `RELAXED` control |
| 3.5 OOC at 225 and 450; B gate design, three WNS, CDC allowed list | Tasks 19, 20 | R36 (llama-server stopped) |
| 3.6 prediction band, about 2k | Tasks 22, 25 | |
| 3.7 full gate, elaboration rows, no new exemption | Tasks 17, 23 | R12, R13 |
| 3.8 card build gate | Tasks 21, 24 | R3, R32, R33 |
| 3.9 silicon | Task 25 | |

Placeholder scan: the `<...>` left are values a run produces (dates, measured numbers, the census decision `NB`), the BC-250's DHCP address, and in Task 15 Step 3 the two port-map lists, which are the `ooc_gdnadapt` seam's own names (the extractor's SSPORTS table is the list) rather than a value to invent.

Not pinned in planning, stated: Tasks 14 Step 2 to 5, 15, 16, 19 to 21 are contracts and anchors, not compiled code: the RTL of the store's split, `gdn_bsplit`, `b_nfx`, the generator edits, `tools/gen_bd_wrapper.py --omit` (does not exist at HEAD), the B gate design, and the card-build checks were not written in planning. The converter-to-grant join for C (`c0`/`c1` are not inferred interfaces on the built BD, MEASURED) is decided by Task 16 Step 0's BD-only probe (P6), which Task 20 reads. Task 9's manual edits (a) to (d) and Task 10's manual steps were not compiled as a whole (Tasks 7 and 8 were). Nested pblocks (R15) are probed in Task 18 Step 4. The JC's HBM read latency through its converters stays unmeasured (the band bounds it). Whether a 450 MHz mover and 225 MHz 16-lane engines close timing beside A in SLR0 is unknown until Tasks 19 and 20.

## Measured while planning (plan scratch, 2026-11-23 and 2026-11-24)

All GHDL 1.0.0 mcode on the workstation; no Vivado; no hardware.

Rev 1 (2026-11-23, at `51e04e05`):
- `build12_levers_off.patch` fails `git apply --check` on the Task 1 tree; `levers_off.patch`: 4 files, 6 hunks, 3,367 bytes.
- `jccard_ajob1d`'s `jcc_card_0.vds`: 7 `RECUR_LANES bound to: 4`, 1 `NWIDE bound to: 0`, 0 `B_RECUR_LANES`. Its build log: tiles in `pb_a450_x0..x6`, `bc_cdc0` at SAXI_30 region X7Y0 in `pb_a450_ip_x7`, `JCCARD_CARD_SLR sites_slr0 0 sites_slr1 51897`.
- `gen_pcieep.py --check` STALE and the gate's `pcieep` row FAIL at HEAD, before any edit.
- `b_levers_teeth`: `SELFTEST PASS`; with the marker check disabled, `SELFTEST FAIL`.
- `tb_gdn_block_vec` at 2/4/128, 2 tokens: L4 PASS (127 s; `BPHASE_BLOCK` 19,464 per token), L16 PASS (108 s; 7,058); about 0.5 GB.
- `tb_gdn_block_vec` at 16/48/128, 2 layers, 2 tokens, `ulimit -s unlimited` (rc 139 without): 4 lanes PASS, 441,552.5 ns, 3:07:49, 4.98 GB; 16 lanes PASS, 146,404.5 ns, 3:03:58, 4.98 GB.
- `tb_bmover_phases` at 27B, every row PASS, 25 to 32 s and 5 GB each: `L4_N0` 465,905 / 466,061 / 466,221 at RD_LAT 0/40/80 (mover 216,061 at 40); `L16_N0` 316,061 at 40; `L4_N1` 357,758 / 357,914 / 358,074 (mover 107,914); `L16_N1` 207,758 / 207,914 / 208,074. NWIDE saves 108,147 per job at every latency.
- Mutants: `b_lanes16` `MUTANTS_OK 3`, `b_lanes16_attr` `MUTANTS_OK 3`, `b_nwide27` `MUTANTS_OK 5`, `b_nwide27_attr` `MUTANTS_OK 5`.
- `SLOTS_MIN` at DIM 128 and 16 lanes: 11, within `RECUR_SLOTS` 16.

Rev 2 (2026-11-24, at `c6455e93`):
- Replay: rev 1's edit scripts on a fresh `git archive` of `c6455e93` (`/mnt/storage/fk33_builds/scratch/bl/replay3`): every anchor once; `EDIT_T1 OK`, `rtl/fk33_llama_top.vhd` 8,632 lines, `GEN_CARDTOP_CHECK: OK`, `ELABROWS PASS: 52 ... (8 elaboration rows, 2 OOC-covered, 13 exempt, 5 ...)`, `FK33_CARD_CHECK: OK`, `levers_off.patch` 4 files 6 hunks 3,367 bytes, `SELFTEST PASS`, `JCCARD_CHECK: PASS`; host tests 123, 153 + 1 history-only, 105, 2, 3; all of `hw/jc/card` and `hw/jc/host` 298 + 1 history-only.
- Tasks 7 and 8 on that tree (`r2/vt7`): `tb_gdn_y_emit` PASS (8 s), `tb_gdn_y_emit_hperm` PASS (`144 elements equal in head order; arrival-order control differs in 92 (first at 8)`; with the address taken from the arrival slot instead, 112 mismatches, FAIL), `tb_gdn_emit_chain` PASS (64 s), `tb_gdn_block` PASS (29 s), `tb_gdn_block_vec` PASS (7 s), `_d128` PASS (124 s), `_l16` PASS (106 s): the NB_ENG 1 identity of Tasks 7 and 8 on every existing block row.
- Tasks 9a, 9 (part 1), 9b (part 1), 10 and the elaboration-row script on that tree (`r2/vt9`): every anchor once; `ELABROWS PASS: 53 boolean generic names ... (8 elaboration rows, 2 OOC-covered, 13 exempt, 5 ...)`; `REGRESS_SYNTAX_OK`.
- Task 13: `tb_gdn_bxfer` rows PASS at 2222/4444 (room_low 94, avail_low 45, sroom_low 29), 2222/5000 (121/73/23), 2222/4445 with a 700 ps offset (92/43/30), 4444/2222 (9/13/341), `OVERALL PASS 4` through `sim/regress.sh`. `b_bxfer` `MUTANTS_OK 4` (X1, X2, X3 KILLED by their own assertions), `b_bxfer_attr` `MUTANTS_OK 3` (X1, X2 KILLED by the bench's data check with the assertions off). Before the bench's save stalls, X3 SURVIVED; X2A was first KILLED_ELSEWHERE by `bq_n`'s range check until the attribution row widened it; X1 at `DEPTH - 1` and `DEPTH + 2` survives (8 levels of slack). An earlier save-side rule (`n >= 2` always) lost the last beat of an odd save (`TIMEOUT ... save 135` of 136).
- Task 14 Step 1 (`gdn_state_axi` `mw_room`/`mr_avail`): `tb_gdn_state_axi`, `tb_gdn_state_mem`, `tb_gdn_state_store` PASS.
- Task 18: `test_census_b27.py` `2 passed`, `TCL_COMPLETE 1` on the three-arm census.
- Task 22: `test_jc_blanes_predict.py` `5 passed`; with the ns conversion off by one cycle, `1 failed`.
- `jccard_ajob1d`'s `jcc.bd`: card interfaces `a`, `bst`, `kv`, `kv0`, `kv1`, `m`; `bcgrant` interfaces `b`, `c`, `m0`, `m1` (`c0`, `c1` not inferred).

Pre-flight re-runs (2026-11-24, after rulings P1 to P14; GHDL 1.0.0 mcode, workstation, no Vivado, no hardware):
- P1, Task 9's rows (`/mnt/storage/fk33_builds/scratch/bl/p1t`, a copy of `r2/vt7`, Tasks 1 to 8 applied): the fixed `edit_t9a.py` writes line 1 of both wrappers as the comment; at Step 1 both rows `ERROR ... ghdl -a failed`, log `tb_gdn_block_vec_h3.vhd:19:36: no declaration for "nb_eng"`, `OVERALL ... BUILD-ERROR 2` (REGRESS_SCRATCH `p1t_rg9a`). With Step 3's RTL-free bench edits (generics, `head_of` z order, package use, `engines=`) and `ref/gdn_block_vec_h6.c`: `PASS sim:tb_gdn_block_vec_h3c 207s ... PASS, 1536 y elements`, `BPHASE_BLOCK lanes=16 engines=1 token=0|1 cycles=9808`; `FAIL sim:tb_gdn_block_vec_h3 206s ... FIRST y MISMATCH at token 0 head 1` (one-engine block, round-robin z: expected until Task 9 Step 2), `BPHASE_BLOCK lanes=16 engines=3 token=0|1 cycles=9808` (`p1t_rg9c`). A first attempt without `ref/gdn_block_vec_h6.c` FAILed both rows on `cannot open gdn_block_vec_h6.txt` (`p1t_rg9b`): Step 1's ref file is required, as written.
- P3: Task 3's regex `BPHASE_BLOCK lanes=[0-9]+( engines=[0-9]+)? token=1 cycles=[0-9]+` extracts the token-1 cycles from both `lanes=16 token=1 cycles=7058` and `lanes=16 engines=3 token=1 cycles=9808`, and skips token 0.
- P2 (`p1t`): before the fix `DEPS_ANALYSE_FAIL b_lanes16 rtl/gdn_emit_chain.vhd`, the same for `b_lanes16_attr` and `bphase27.sh` (`b_nwide27*` analysed: the store did not use the package yet); after `edit_deps.py` for `gdn_eng_pkg`, `async_fifo`, `gdn_bxfer`, `mv_tsync`, five `DEPS_ANALYSE_OK`.
- P7 (`/mnt/storage/fk33_builds/scratch/bl/p7chk`, `check_elab_rows.py` only): at Task 7's boundary without a row, `ELABROWS: 1 ... HEAD_ADDR ... true on gdn_y_emit`; with `y_ha`, `ELABROWS PASS: 53 ..., 29 ... (9 elaboration rows, 2 OOC-covered, 13 exempt, 5 ...)`; after Task 8 without the row, `53 ..., 28 ... (8 elaboration rows ...)`. A text-level reconstruction of Task 14's declarations (`CLK_SPLIT`, `XFER_REPORT` on the store, `REPORT_LVL => XFER_REPORT` on a `gdn_bxfer` instance): without rows `CLK_SPLIT`, `REPORT_LVL`, `XFER_REPORT` UNACCOUNTED; with Task 7's, Task 10's and Task 14's row scripts applied in order (every anchor once), `ELABROWS PASS: 56 ..., 32 ... (12 elaboration rows, 2 OOC-covered, 13 exempt, 5 ...)`.
- P5 and P11, Task 13 (`/mnt/storage/fk33_builds/scratch/bl/p11`): the four rows through `sim/regress.sh` in `p1t`, `OVERALL PASS 4`, each under 2 s: `load 460 beats, save 440 beats`, room_low/run, avail_low, sroom_low/run = 557/315, 130, 403/161 (2222/4444); 680/356, 113, 346/143 (2222/5000); 556/315, 127, 403/161 (drift); 230/71, 7, 2256/655 (4444/2222); occupancy max load 21, save 28 (29 at 2222/5000). `RELAXED`: room_low 0, sroom_low 0, occupancy 9 and 14. Teeth of the full-fill assertions: without the load store's stalls `mw_room never held low 16 cycles`; without the save mover's holds `sw_room never held low 16 cycles`. A first `RELAXED` version failed its own assertion (`room_low 4, sroom_low 1`: the reset-time low of the registered room flags, then a touch of the guard at a 7-in-8 writer); fixed by counting only after the flag was first seen high and by a half-rate writer.
- P11, the tables: `b_bxfer` `MUTANTS_OK 9` (X1 PASS, X1W KILLED, X2 KILLED, X3 PASS, X3W KILLED, X1D, X2D, X3D KILLED by `LOAD MISMATCH tag 0 beat 36`, `SAVE MISMATCH tag 0 beat 54`, `SAVE MISMATCH tag 0 beat 42`); `b_bxfer_attr` `MUTANTS_OK 9` (all PASS). The guard sweep (`p11/sweep.sh`, full-fill bench, 2222/4444): load guard `DEPTH - 5` .. `DEPTH + 2` all PASS with load occupancy 23, 25, 27, 29, 31, 33, 35, 37 beats, `DEPTH + 3` killed (`a load word reached a full FIFO`); save guard `DEPTH - 5` .. `DEPTH + 1` all PASS with save occupancy 30, 32, ... 42, `DEPTH + 2` and `DEPTH + 3` killed (`a save word reached a full FIFO`). The spec's one-level full off-by-one SURVIVES on the full-fill bench: the finding is in Task 13 Step 6.

---

## Rev 3 amendment (2026-11-26): B's pblock is all of SLR0

Spec rev 3, section 2.6 (Oren, 2026-11-26). Task 18's census MEASURED 0 URAM sites in column
X7 (`docs/debugging/2026-11-26_b-census-27b.md`), so Task 6's X7 walk and Task 18's X7
decision are superseded by the two tasks below. Everything else stands.

### Task 6b: `pb_b_slr0` over all of SLR0, A's pblocks nested (Tcl and pytest only)

**Files:** Modify `hw/jc/card/jccard_bplace.tcl`, `hw/jc/card/test_jccard_bplace.py`,
`hw/jc/card/build_card.tcl` (only if the call or the B cell list changes), and their tests.

- `jcc_b_pblock` creates `pb_b_slr0` over `CLOCKREGION_X0Y0:CLOCKREGION_X7Y3`, adds B's cells,
  and sets `PARENT pb_b_slr0` on every existing `pb_a450_*` pblock (tile and IP), read back.
  It prints `JCCARD_B_PBLOCK pb_b_slr0 range ... children {<every A pblock>}`. A pure-Tcl
  helper computes the region and the child list from the pblock names, so tclsh tests it
  (as `jcc_b_walk` was).
- B's cells: the split B (`gb_split.u_bsplit` under the card's llama_top) when
  `B_CLK_SPLIT` is bound, else today's three `gb_real.*` cells. The cell list comes from one
  Tcl proc that the tests cover for both shapes. A count of 0 refuses.
- `jcc_b_placed` keeps its 80% rule, counting B's primitives inside SLR0. The non-B
  SLR0 count (Task 6 review M1) counts non-B primitives directly, not by subtraction.
- `jcc_b_walk` and its X7-only tests are retired by name; the commit says which.
- Teeth: a child list missing one A pblock fails a test; a region not equal to all of SLR0
  fails a test.

### Task 18b: the SLR0 free-site census and the NB_ENG decision (Vivado, non-hardware)

**Files:** Create `hw/jc/card/census_slr0_free.tcl` and its pytest; append a dated
CORRECTION and the new decision to `docs/debugging/2026-11-26_b-census-27b.md`; write
`hw/jc/card/results/census_slr0_free_<date>.txt`.

- On `jccard_ajob1d`'s routed checkpoint (one Vivado, the Task 18 memory guard, not while
  another Vivado runs): SLR0's sites per resource (LUT, FF, `RAMBFIFO36`, URAM, DSP), the
  cells placed in SLR0, and FREE = sites - used. Print `SLR0FREE <res> sites <n> used <n>
  free <n>`.
- The rule (spec 2.6 rev 3): on3's out-of-context totals from Task 18 (use the split-B
  context numbers, `census_b27_bsplit`, the larger) fit when each is at most FREE / 1.15.
  Print `SLR0FIT <arm> <res> need <n> free <n> pct <p> ok|no` and `SLR0_DECISION
  JC_B_NB_ENG <3|1> --b-place slr0` (or `slr1` if on1 fails too).
- Run Task 6b's `jcc_b_pblock` and `jcc_b_placed` on the same checkpoint (the Task 18
  Step 4 shape): expect `JCCARD_B_PBLOCK` with every A pblock as a child, and `BAD` (B is
  in SLR1 on this card: the check's teeth on real data).
