# Plan: card build N2 on the JC (B background state movers), 2026-12-02

Spec: `docs/superpowers/specs/2026-12-02-jc-next-fabric-lever-design.md` section 3.1 (lever 1),
section 5 item 2, section 6 R1/R2. Addendum (hazards, refusals, rulings N2-R1..R8):
`docs/superpowers/specs/2026-12-02-jc-n2-b-movers-design.md`. Branch `n2` from `n1` eca7c473 (the
N1 card, in its card build as jccard_n1a). Ledger: `n2-ledger.md` in the worktree root (every
`Ruling:` line). Pattern: N1 (`docs/superpowers/plans/2026-12-02-jc-n1-levers.md`).

Standing rules for every task: no hardware access of any kind (no xsdb, hw_server, Vivado
hardware mode, sqrl_bridge, coe_load, broker, jc_loop/run_prompt against a socket, /dev/xdma*,
BMC, ssh, port 8000); no Vivado while another Vivado is present (sum RSS by
`/proc/PID/exe` matching `*unwrapped/lnx64.o/vivado*`), one Vivado at a time, MemoryHigh 11G, swap
kill at 20 GB; before every GHDL run MemAvailable > 6 GiB, one GHDL process, `--jobs 1`,
`ulimit -s unlimited`, scratch under `/mnt/storage/fk33_builds/scratch/n2/`, long runs from a
`git archive` snapshot; `rtl/fk33_llama_top.vhd` is GENERATED from `rtl/llama_top.vhd`
(`python3 tools/gen_cardtop.py`, then `--check`); `hw/jc/card/levers_off.patch` must apply;
`B_STATE_AXI` stays llama_top's last generic; every new generic defaults to today's behaviour and
every existing row is the row it was; a new `sim/tb_*.vhd` passes with defaults; commit by
explicit path, never `git add -A`.

## Interfaces (fixed here so the tasks agree)

- `rtl/gdn_job_seq.vhd`: generic `BG : boolean := false`; ports `job_busy : out`,
  `inval : in std_logic := '0'`, `outcome : out std_logic_vector(1 downto 0)` (0 cold, 1 hit,
  2 miss), `taken : out` (pulse when S_IDLE takes a start). New states S_PLOAD, S_PLOADW. Under BG:
  `done` pulses at S_TAPD with `job_busy`'s fall; `busy` = not idle or a start held; `ss_layer`
  = `ssl_q`.
- `rtl/gdn_state_axi.vhd`, `rtl/gdn_state_store.vhd`: `ar_hold`, `aw_hold : in std_logic := '0'`
  (store: passed to all four movers, both arms).
- `rtl/seq_desc_fetch.vhd`: `bg_busy`, `bg_err : in std_logic := '0'`; `ERR_BG = x"9"`; S_TOKDONE
  drains with its own counter `bgw` against WDOG_LIMIT.
- `rtl/gdn_bsplit.vhd`: generic `BG_MOVE : boolean := false`; ports `bg_busy : out`,
  `st_ar_hold`, `st_aw_hold : in std_logic := '0'`; `u_err_b` = `se2 or sh2` under the lever.
  `bq`: C_BGW (flags of a held boundary start), arms on `js_jbusy`. Sim: `bgacct`.
- `rtl/llama_top.vhd`: generic `B_BG_MOVE : boolean := false` after `C_GRP_WIDE`; pin
  `CHK_B_BG_MOVE` (needs B_CLK_SPLIT); signals `b_bg_busy`, `b_bg_err`, `bst_ar_hold`
  (= `gnmx`'s `x_want` under the lever), `bst_aw_hold` ('0').
- `sim/tb_llama_top.vhd` generics: `B_BG_MOVE`; `BST_JIT : natural := 0` (0: the slave as it is;
  n > 0: a seeded PRNG stalls ARREADY, R beats, AWREADY, WREADY and delays BVALID by up to n
  aclk cycles; moves cycles, never values); `BG_EXP_FAST : integer := -1` (the number of B jobs
  that must shed the store traffic; -1 = no check); `BG_SHED_MIN : natural := 0` (the core cycles
  a fast job must save against the same ordinal's token-0 job).
- Knob `JC_BG_LEVERS` (0/1, needs `JC_NORM_LEVERS=1`) -> `FK33_BG_LEVERS=1` -> `--generic
  B_BG_MOVE=true` after `B_CONST_HBM=true`; build check `JCCARD_N2_LEVERS_OK` reads
  fk33_llama_top's B_BG_MOVE, every gdn_bsplit's BG_MOVE and every gdn_job_seq's BG.

## Phase 1: red benches

**Task 1. Unit bench for the sequencer, `sim/tb_gdn_job_seq_bg.vhd` (failing first).**
DUT `gdn_job_seq` with BG (generic `BGM : boolean := true` on the bench, so the gate row runs the
lever; `MUTSEL` selects model mutations). A version-tracking store model: HBM image version per
layer, a resident buffer (layer, version, valid), random load/save latencies (seeded), a
store-error injection on the Nth load (`ERR_PF`), busy/done exactly as gdn_state_store
(busy rises the cycle after start, done a pulse). A block model that, at each run, checks the
resident buffer holds the job's layer at the HBM image's latest version and was loaded without
error, then bumps the version (the run "computes"); the save copies resident to HBM. A driver
that issues jobs over NTOK tokens x NLY layers with random gaps (some shorter than the
background), pulses `inval` at each token boundary, and checks: every run sees the right state,
hits = (NTOK-1)*(NLY-1) on the clean schedule, no start lost, `busy` high whenever the model's
store is busy. Rows: default; `_err` (an error on a prefetch: the tag must not be set, the next
job loads; the run check passes); `_wrong` (model asks L+2 as the next job: misses counted,
values right). Expected red: `BG` does not exist (analysis/elaboration fails). Then green after
Task 2.

**Task 2. `gdn_job_seq` BG (RTL).** As the interface. Commit with Task 1.

**Task 3. D's drain (`seq_desc_fetch`), red then green.** `sim/tb_seq_desc_fetch.vhd` gains
`BG_TAIL : natural := 0` (after each B unit's done, the bench holds `bg_busy` high for BG_TAIL
cycles) and `BG_ERR_AT : integer := -1` (raise `bg_err` from that step on), and a monitor
counting `tok_done` rises while `bg_busy` is high (must be 0) and checking the final code.
Wrappers: `tb_seq_desc_fetch_bg` (END_TOKEN), `_bg_err` (ERR_UNIT path), `_bg_chk` (chk_bad),
`_bg_abort` (abort), `_bg_berr` (ERR_BG), `_bg_wdog` (BG_TAIL past WDOG_LIMIT: ERR_WDOG, release).
Red on the base (`bg_busy` port absent), green after the RTL.

**Task 4. The movers' yield (RTL + protocol check).** `ar_hold`/`aw_hold` in gdn_state_axi and
gdn_state_store; tb_llama_top's B_CLK_SPLIT slave gains an AXI stability check (a VALID that was
high and not accepted stays high with the same address and length), counted into `bst_bad`.

## Phase 2: the lever

**Task 5. `gdn_bsplit` BG_MOVE.** As the interface; `bgacct` asserts per job: off = 1 load and
1 save in the job window; on = hit 0/0, cold or miss 1/0 (after `taken`); prints `BG_JOB` lines
with running hits/misses/colds and the bg wait.

**Task 6. `llama_top` wiring, pin, regenerate the card top.** `python3 tools/gen_cardtop.py`,
`--check`, `--check --bench`; levers_off.patch applies.

**Task 7. tb_llama_top rows.** `BST_JIT` (all five channel delays, BRESP included), a
token-release check (at each `tok_done` rise under B_STATE_AXI: `bst_busy` low, no AR, W burst or
BRESP outstanding at the slave), a B job account from D's ports (`obs_issue`/`obs_unit` to
`obs_cmp`): `BJOB tok t ord o cyc n` lines; with `BG_EXP_FAST >= 0`, the count of jobs that beat
the same ordinal's token-0 job by at least `BG_SHED_MIN` must equal it. `BG_SHED_MIN` is DERIVED
from the bench's store geometry: the beats of one load plus one save at one beat per aclk,
converted to core cycles (no fitted constant). Rows (each pinned to its parent's landmarks):
`tb_llama_top_bgmove` (bsplit + B_BG_MOVE, EXP_FAST 4), `_bgmove_jit` (+ BST_JIT 24, BRESP
delayed), `_bsplit_jit` (lever OFF + BST_JIT: the jitter's control, EXP_FAST 0),
`tb_llama_top_n2_jc` (n1_jc + B_BG_MOVE), and `tb_fk33_cardtop_n2` (the generated card top,
n1's configuration + B_BG_MOVE). BG_TAG_DISCARD must be absent from every row's log.

**Task 8. Mutation harness `sim/mutate_n2.sh`.** mutate_n1.sh's machinery; controls S0 (lever on,
clean), S0n (off), S0j (JC combination). Mutants, each with `_N` (lever off) and `_X` (landmarks
unset) or `_C` (the cycle/account check disabled): wrong prefetch layer with an honest tag
(survives values, killed by the fast-job count); tag lie (loads L+2, tags L+1: values); tag
compare dropped (values); no D drain (token-release check, unit bench); flags applied over the
background (unit bench / hazard); job done before the refill (values); `bq` arms on `busy`
(fast-job count); busy = job_busy or store busy (drain hole, unit bench); tag set despite a store
error (unit bench `_err`); `ss_layer` from the live input (unit bench); hold withdraws ARVALID
(AXI stability check); tag set at load start (expected SURVIVED: the interlock covers it).
Verdicts measured, then frozen as EXPECT.

## Phase 3: knobs

**Task 9. `gen_fk33_card.py`** FK33_BG_LEVERS (needs FK33_NORM_LEVERS=1), stamped only when set;
tests: every levers-off wrapper byte-identical (existing hash pins), on differs by one generic.
**Task 10. `gen_pcieep.py`** refusal outside the JC import and on stamp/environment disagreement;
`n2_levers_teeth` in --selftest. **Task 11. `gen_jc_card.py`** `JC_BG_LEVERS`, `jc_card_env`,
stamps, `load_pcieep`; tests. **Task 12. `run_card.sh`** JCCARD_BG_LEVERS / _PLAN lines,
PROVENANCE, --resume-routed refusal, `-u FK33_BG_LEVERS`; tests. **Task 13. `build_card.tcl` /
`jccard_levers.tcl`** `jccard_n2_lever_checks` (anchored on `] synthesizing module`), JCCARD_N2_LEVERS_OK;
tests on real traces plus unanchored teeth. **Task 14.** `hw/fk33/host/fk33ctl.py` D_ERR 9 = BG.

## Phase 4: Vivado (only once no Vivado is present)

**Task 15. Elaboration rows** (`sim/elab_check_run.sh`): `d_n2off` (N1 card config, control),
`d_n2bg` (+ B_BG_MOVE), `d_n2bg_nosplit` (must FAIL at CHK_B_BG_MOVE), `b_x27bg` (gdn_bsplit at
27B with BG_MOVE). **Task 16.** gdn_bsplit OOC census arm with BG_MOVE (LUT/FF delta, no new
RAM) if the lane allows.

## Phase 5: report

**Task 17.** `n2-report.md` (uncommitted): status, commits, B_JOB measured vs the model, value
checks, hazard checks with their teeth, mutants with survivors by name, Vivado rows, the
run_card.sh dry run, open items.
