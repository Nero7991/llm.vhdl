# Plan: the D-vec norm on the group ports (NORM_WIDE), JC card, 2026-12-02

Spec: `docs/superpowers/specs/2026-12-02-jc-norm-wide-design.md`. Branch `normw` from jc-card
fc780146. Spike evidence: `hw/fk33/results/normw_spike_2026-12-02/notes.txt`.

Standing rules for every task: no hardware access of any kind in a subagent; `rtl/fk33_llama_top.vhd`
is GENERATED (edit `rtl/llama_top.vhd`, run `tools/gen_cardtop.py`, then `--check`, diff); GHDL rows
through `REGRESS_SCRATCH=<dir> bash sim/regress.sh --jobs 1 --only <substr> --keep`, read `OVERALL
PASS n` with n > 0; long rows from a git-archive snapshot under `/mnt/storage/fk33_builds/scratch/
normw/`; `ulimit -s unlimited`; at most two GHDL processes; commit by explicit pathspec; no em-dashes.
Every new generic defaults to today's behaviour, and a row with it off must be the row it was.

## Phase 0: benches first (red before RTL)

**Task 1. Unit rows at the 27B shape.** Add `sim/tb_rmsnorm_bf_mem_vec_l8.vhd` (wrapper:
`tb_rmsnorm_bf_mem_vec` with N 5120, LANES 8, `VECS => "rmsnorm_bf_vec_n5120.txt"`; the literal is
what makes `regress.sh` stage the vectors, MEASURED in the spike). Add a `tb_timeout` entry and a
SLOW_TBS entry sized from the spike's run time. Accept: PASS, bit-exact, `done latency` 1,978 (3N/8 + 58, MEASURED in the spike).

**Task 2. A WIDE_IO unit bench, red.** Extend `sim/tb_rmsnorm_bf_mem_vec.vhd` with a `WIDE_IO`
generic: load x and w through `x_gwe/x_gaddr/x_gdata` and `w_gwe/...` LANES per beat, read back
through `o_gdata`, and check every lane against the same C vectors AND the `done` cycle equal to the
narrow run's. Wrappers `_wide_l4`, `_wide_l8`. Expected red (ports do not exist yet): BUILD-ERROR.

**Task 3. `tb_llama_top` generics.** Add `NORM_LANES` (default 4) and `NORM_WIDE` (default false)
pass-throughs, plus `BST_RD_LAT : natural := 0` on `bst_slave` (both clock arms): cycles from AR
accept to first R beat, 0 = today. Accept: `tb_llama_top_normhbm` and `tb_llama_top_bsplit` still
PASS with their pinned landmarks (the rows did not move).

**Task 4. The top-level rows, red.** `sim/tb_llama_top_normwide.vhd` = `tb_llama_top_normhbm`'s
generics + `NORM_WIDE => true, NORM_LANES => 8`, same landmarks; `_l4` twin; `_lat` twin with
`BST_RD_LAT => 40` (landmarks equal again: latency moves cycles, not values). And
`sim/tb_llama_top_normw_jc.vhd`: NORM_HBM + SWG_REAL/SWG_WIDE/SWG_LANES 8 + A_DRAIN_WIDE, first
with NORM_WIDE false to MEASURE its landmarks (the control), then pinned with NORM_WIDE true.
Expected red: the NORM_WIDE generic is unknown to llama_top.

## Phase 1: RTL behind NORM_WIDE (default false)

**Task 5. `rtl/rmsnorm_bf_mem.vhd` WIDE_IO.** swiglu_mem's `gnarrow`/`gwide` shape: in `gbank`, the
x and w banks take `x_gwe` / `w_gwe` on every bank with address `x_gaddr(LOG2N-1 downto LB)` and lane
k's word; `o_gdata` concatenates `o_bq`. Nothing in the state machine moves. Accept: Task 2 rows
PASS; every existing rmsnorm_bf_mem row (`tb_rmsnorm_bf_mem`, `_vec`, `mutbfm`) unchanged.

**Task 6. The architecture-level faces and the pins.** In `rtl/llama_top.vhd`: generic `NORM_WIDE`;
signals `nrr_en`, `nrr_addr`, `nrw_we`, `nrw_addr`, `nrw_be`, `nrw_data` tied off; `CHK_NORM_WIDE`
(NORM_REAL, NORM_HBM, `LANES mod NORM_LANES`, `16 mod NORM_LANES`, `SHAPE.hidden mod LANES`),
against the configuration asked for. Accept: every row elaborates; a teeth run with NORM_WIDE true
and NORM_HBM false refuses at elaboration.

**Task 7. `wgmux`, `rgmux`, `greq`.** The fourth arm on `act_unit = U_V and act_vop = V_NORM`; `greq`
(a) counts `nrw_we`, (b) for `nrw_we` and `nrr_en`, (c) port carries whoever asked, and `vw_we`
refused under `n_sel`. Accept: all Task 3 rows still pinned (the arm is dead while NORM_WIDE false).

**Task 8. `gvr.nproc` wide S_RD / S_WR.** `gsr.sproc`'s arms with NORM_GRP = NORM_LANES; the
`obs_norm` ssq adds NORM_LANES squares per beat. `u_rms` gets `WIDE_IO => NORM_WIDE`.

**Task 9. `gvr.gwh` wide drain and NF_OUT.** Shift NORM_LANES elements per cycle into `w_g*`;
`hcnt` in sub-beats of 16/NORM_LANES; `wbusy` falls on the last group; `NF_OUT` 2 when false, 4
when true. Accept: Task 4 rows GREEN (all three normwide rows and the JC row pinned to its control).

**Task 10. Cycle assertion.** A sim-only check in `gvr` (Vivado ignores it): with NORM_WIDE, the
op's `tk -> dn` equals the section 1 model with F measured in-run (AR accept to first beat), so a
drain that falls back to one element per cycle, or bubbles, fails a row instead of passing slow.
Report `NORMW_CYC` per op. Accept: `_lat` row shows wbusy_fall <= rd_end + F + 2 at L 8 and L 4.

**Task 11. Regenerate the card top.** `tools/gen_cardtop.py` with the inputs in the GENSTAMP block,
`--check`, diff limited to the hunks of Tasks 6 to 10. Add `tb_fk33_cardtop_normhbm` with
NORM_WIDE true (the card top is where `rgmux` also has A_X_WIDE's arm); landmarks equal.

## Phase 2: mutants

**Task 12. `sim/mutate_norm_wide.sh`**, `mutate_swg_wide.sh`'s shape: anchors that must match exactly
once (refuse otherwise, the three stale-anchor trap), each mutant with `_N` (same mutation,
NORM_WIDE false) and `_G` (greq off) controls. Mutants at least: wgmux / rgmux selector without
`act_vop`; norm write-back on SwiGLU's arm; lane0 offset off by one group; drain sub-beat count 16
instead of 16/NORM_LANES; `wbusy` falling one group early; be mask all ones; `NF_OUT` back to 1;
S_RD `k >= 1` (one-edge latency); ssq tap dropped. Verdict table MUTANTS_OK n; survivors named.
Register as a gate row with its timeout.

## Phase 3: the JC card switch

**Task 13. `hw/fk33/gen_fk33_card.py`**: `FK33_NORM_LEVERS=1` (needs `FK33_SWG_LEVERS=1`) inserts
`--generic NORM_WIDE=true --generic NORM_LANES=8` after `NORM_HBM=true`; stamped only when set.
`hw/fk33/test_gen_fk33_card.py`: levers-off wrapper byte-identical (hash-pinned), on binds both and
stamps, refusals, one planted generic moves the hash (teeth).

**Task 14. `hw/fk33/gen_pcieep.py`**: refuse FK33_NORM_LEVERS outside the JC import, refuse a stamp
and environment that disagree; `norm_levers_teeth()` in `selftest()` (swg_levers_teeth's shape).

**Task 15. `hw/jc/card/gen_jc_card.py`**: `JC_NORM_LEVERS` / `norm_levers()` (needs
`JC_SWG_LEVERS=1`), `jc_card_env`, `load_pcieep`, stamped only when set;
`hw/jc/card/test_gen_jc_card.py`: levers-off cards byte-identical, teeth.

**Task 16. `hw/jc/card/run_card.sh`**: echo `JCCARD_NORM_LEVERS`, refuse values other than 0/1,
refuse without JC_SWG_LEVERS, `JCCARD_NORM_PLAN` line, PROVENANCE `jc_norm_levers=`, resume refuses it
set, `-u FK33_NORM_LEVERS` on both generator commands; `test_run_card.py` cases.

## Phase 4: the build-log check

**Task 17. `hw/jc/card/jccard_levers.tcl` `jccard_norm_lever_checks`** and `build_card.tcl`: under the
lever every `Parameter NORM_WIDE bound to` is 1, every `NORM_LANES bound to` 8, and every
`rmsnorm_bf_mem` elaboration LANES 8 / WIDE_IO 1, the module anchored on `] synthesizing module`
(never the unanchored form: Vivado's `done synthesizing module` line, 0c6646b6); off, NORM_WIDE absent
or 0 and NORM_LANES 4. Missing lines refused under the lever. `JCCARD_NORM_LEVERS_OK`.
`test_jccard_levers.py`: fixtures from the real swgw1 log (off) plus planted on/mixed/missing lines,
and the real `done synthesizing module 'rmsnorm_bf_mem'` line.

## Phase 5: identity and the build

**Task 18. Levers-off byte identity.** With every new switch unset, regenerate every generated file
(`fk33_card.vhd`, the BD tcl, `jc_card_top.vhd`, `fk33_llama_top.vhd` from an unchanged llama_top
config) and compare sha256 to fc780146's. Plus the full gate at `--jobs 1` from a snapshot: OVERALL
PASS equal to the base count plus the new rows, nothing else moved.

**Task 19. OOC area check (optional, only if Task 18 is green and the box has one Vivado lane
free).** `gvr` extraction OOC at NORM_LANES 4/8 wide vs narrow, under `systemd-run --user
MemoryHigh=24G`, presence checked by `/proc/PID/exe` first. Census, not the log.

**Task 20. Card build `jccard_normw1` (main session only).** `JC_A_LEVERS=1 JC_B_LEVERS=1
JC_SWG_LEVERS=1 JC_NORM_LEVERS=1`, under `/mnt/storage/fk33_builds/`, alone, swap guard. Gates:
JCCARD_DONE, all clocks >= 0, B CDC 0, JCCARD_NORM_LEVERS_OK. Fallback NORM_LANES 4 if core fails.

**Task 21. Silicon (main session only).** K1 8678, x-outs byte-identical, ctxtest pair and single at
500, breakdown sweep (VEC_NORM ~3.3k), pair tok/s within 1% of 8.73. Debugging record
`docs/debugging/2026-12-xx_jc-norm-wide-silicon.md`; WORKLOG; merge to jc-card.
