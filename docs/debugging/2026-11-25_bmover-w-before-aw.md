# 2026-11-25: the state mover's narrow save path put W ahead of AW

## 1. The question (verbatim, with the symptom)

> Root-cause a GHDL failure in the B state mover of llama.vhdl.

The 27B phase profile (`sim/bphase27.sh`, run from a frozen snapshot of commit 9f758131 at
`/mnt/storage/fk33_builds/scratch/blanes/bphase27_src`) failed on the mover row
`L16_N0_lat40`, 2026-11-24 20:56 EST:

```
ghdl -r --std=08 -frelaxed --workdir=<work> tb_bmover_phases -gVAL_HEADS=48 -gKEY_HEADS=16
  -gDIM=128 -gLAYERS=48 -gRECUR_LANES=16 -gNWIDE=false -gMAXOUT=8 -gRD_LAT=40 -gB_RUN=73158
  --max-stack-alloc=0 --stop-time=10sec
```

Pass 1 printed `BMOVER_TOTAL 289219` at 2892285 ns, then at 6294875 ns:
`tb_bmover_phases.vhd:513: (assertion failure): tb_bmover_phases: W beat with no outstanding AW`
in process `slave`. Rows L4_N0 at RD_LAT 0, 40, 80 passed in the same profile.

Questions asked: (1) RTL or bench model, and what happens between 2.89 ms and 6.29 ms;
(2) why RECUR_LANES 16 with NWIDE false and not RECUR_LANES 4; (3) does it reproduce at HEAD
ca47847f; (4) does L16 with NWIDE true (the shipped 27B configuration) carry the hazard.

## 2. The answer

**`rtl/gdn_state_axi.vhd`'s PIPE (and legacy) save path presented W without waiting for the
burst's AW to be accepted**; only its WIDE path gated W on `(wbeat / MAXB) < aw_i`. With
NWIDE false the three narrow movers (exponents, conv taps, constants) take that ungated path,
so when the slave held AWREADY low at the start of a narrow save for longer than one beat's
assembly (WPB+3 cycles: about 19 for the conv taps, 35 for the exponents), W beat 0 went out
ahead of AW 0. (MEASURED, GHDL, instrumented copy, section 4.)

It is AXI3-legal (a slave may accept W first), but it breaks the module's own stated contract
("the conservative order and the one every slave model here asserts") and every slave model in
`sim/` refuses it. RECUR_LANES 16 is not the cause: the hazard is in movers whose geometry does
not depend on RECUR_LANES. L16 only changes B_RUN and the mantissa timing, which moved the
pass-2 conv save start under one of the bench's random 48-cycle AW stalls (PRNG alignment).
With a deterministic AW hold, L4 fails too and L16 NWIDE true passes (MEASURED).

**Fix (applied):** W valid is `wv_r` gated on the AW having been accepted on the non-WIDE paths
too, and every W acceptance on those paths reads `wv_q and w_wready`, not `wv_r and w_wready`.
Pass-1 (ideal slave) job cycles are unchanged (289219 before and after at the failing row).

**The shipped 27B configuration (L16, NWIDE true) is not affected**: all four movers take the
WIDE path, which already gated W. MEASURED under the forced AW hold (r10 below).
**Every card build today is NWIDE false** (`hw/jc/card/levers_off.patch`), so the narrow
movers on silicon have been running the ungated path; see Open items.

## 3. The procedure (probes in order, and what each isolates)

All runs from frozen trees under `/mnt/storage/fk33_builds/scratch/blanes/dbg_waw/`
(`git archive <rev>`), one at a time, MemAvailable checked at least 8 GiB before each 27B run.
Run scripts: `run_mover.sh`, `run_top.sh` there.

1. **Read the bench and RTL.** The fault time (6.29 ms) is after pass 1's report (2.89 ms), so
   it is in pass 2, the stalling pass (random AR/AW/W/R/B stalls, 48-cycle AW stalls at
   about 1/1700 per cycle). Not a second token, not a drain: the same job run again under
   back-pressure. The bench slave processes AW before W in the same edge, so an AW and its
   first W on one edge is legal to it; the assert means W arrived with no AW queued.
   Reading `gdn_state_axi`: WIDE gates `wv_q` on `(wbeat / MAXB) < aw_i`; PIPE and legacy
   present `wv_r` directly. The narrow movers are `gdn_state_axi` at WORD_BITS 8/16 with
   `WIDE => NWIDE`. Hypothesis: the narrow PIPE save, AW stalled at phase start.
2. **Instrumented scratch copy** (`inst_9f`, from 9f758131): a report in the slave at the fault
   (counts, stall state), a report in `gdn_state_axi` on every W handshake whose burst's AW is
   not in (same-edge AW accept excluded), and a report at each save start. Isolates WHICH
   mover, at what offset from its save start, and the slave's AW stall state.
   - First run: the RTL probe did not print. Trap 1: the bench's `severity failure` stopped GHDL
     in the slave process before the mover process ran in the same delta. Lowered the bench's
     two asserts to `error` in the scratch copy and reran.
3. **Reproduce at HEAD ca47847f**, unmodified frozen tree: same row.
4. **Q4, shipped configuration**: L16 NWIDE true at RD_LAT 40 and 0, B_RUN 73158, HEAD.
5. **Make the hazard deterministic**: bench generic `AW_HOLD` (stalling pass only): AWREADY held
   low while the write side is idle, and for AW_HOLD cycles after AWVALID rises with no burst
   or BRESP owed (each mover's first AW). Draws nothing from the stall PRNG. A counter
   `n_awhold` is checked to be at least 3 (the save's three phases), so the hold cannot
   silently stop reaching the path.
6. **Attribution and coverage** with AW_HOLD on the UNFIXED RTL: L16 N0 (the new row) fails;
   L4 N0 fails (lanes do not matter); L16 N1 passes (WIDE immune). Control: L16 N0 same
   generics with AW_HOLD 0 passes (the hold is what reaches it at B_RUN 60000).
7. **Fix**, then the new row and the original failing row on the fixed RTL.
8. **Teeth**: mutant W (WIDE gate removed) under AW_HOLD; mutant P (the fix's PIPE acceptance
   reverted to `wv_r and w_wready`, gate kept) on the new row.
9. **Gate**: `sim/regress.sh --only` for tb_bmover_phases*, tb_gdn_state_axi,
   tb_gdn_state_store, tb_gdn_job_seq, tb_gdn_exp_mem, tb_llama_top_b*, from a frozen tree
   (`gate_src`: HEAD plus the four changed files), `--jobs 1`.

## 4. Evidence (raw)

Probe 2, instrumented 9f758131, failing generics (`r2_inst9f_L16N0_lat40.log`):

```
gdn_state_axi.vhd:437:17:@2031535ns:(report note): DBG_WAW_RTL save_start WORD_BITS=256
gdn_state_axi.vhd:437:17:@2523235ns:(report note): DBG_WAW_RTL save_start WORD_BITS=8
gdn_state_axi.vhd:437:17:@2584855ns:(report note): DBG_WAW_RTL save_start WORD_BITS=16
tb_bmover_phases.vhd:808:5:@2892285ns:(report note): BMOVER_TOTAL 289219
gdn_state_axi.vhd:437:17:@5472225ns:(report note): DBG_WAW_RTL save_start WORD_BITS=256
gdn_state_axi.vhd:437:17:@6232875ns:(report note): DBG_WAW_RTL save_start WORD_BITS=8
gdn_state_axi.vhd:437:17:@6294675ns:(report note): DBG_WAW_RTL save_start WORD_BITS=16
tb_bmover_phases.vhd:514:11:@6294875ns:(report note): DBG_WAW_TB fault now=629488 n_aw=6288
  n_wbeat=100608 n_b=6288 awlong=10 wlong=0 blong=0 awvalid='1' awready='0' wlast='0'
tb_bmover_phases.vhd:520:9:@6294875ns:(assertion error): tb_bmover_phases: W beat with no outstanding AW
gdn_state_axi.vhd:413:13:@6294875ns:(report note): DBG_WAW_RTL W-before-AW WORD_BITS=16
  PIPE=true WIDE=false wbeat=0 aw_i=0 bx_i=0 awv_q='1' w_awready='0'
```

DERIVED: the conv-tap mover (WORD_BITS 16, WPB 16) started its pass-2 save at 6294675 ns and
presented W beat 0 at 6294875 ns, 20 cycles later. Every earlier burst was complete
(n_aw = n_b = 6288, n_wbeat = 6288 x 16). AW 0 was valid and held off by the bench's 48-cycle
AW stall (`awlong=10` left, so it began 38 cycles earlier, 18 before the save started).

Runs (`dbg_waw/<name>.log`; 27B shape VAL_HEADS 48, KEY_HEADS 16, DIM 128, LAYERS 48, MAXOUT 8):

| run | tree | lanes | NWIDE | RD_LAT | LAYER | B_RUN | AW_HOLD | result | pass-1 total |
|---|---|---|---|---|---|---|---|---|---|
| r1/r2 | 9f758131 + probes | 16 | false | 40 | 0 | 73158 | - | FAIL @6294875 ns, conv save W beat 0 | 289219 |
| r3 | ca47847f | 16 | false | 40 | 0 | 73158 | - | FAIL @6294875 ns (same) | 289219 |
| r4 | ca47847f | 16 | true | 40 | 0 | 73158 | - | PASS, checks 508890 | 181072 |
| r4 | ca47847f | 16 | true | 0 | 0 | 73158 | - | PASS, checks 508890 | 180916 |
| r5 | HEAD + new bench, unfixed RTL | 16 | false | 40 | 39 | 60000 | 64 | FAIL @5974085 ns, W with no AW | 276061 |
| r8 | same, control | 16 | false | 40 | 39 | 60000 | 0 | PASS | 276061 |
| r9 | same | 4 | false | 40 | 39 | 200000 | 64 | FAIL, W with no AW | 416061 |
| r10 | same | 16 | true | 40 | 39 | 60000 | 64 | PASS, holds=3 | 167914 |
| r6 | HEAD + bench + FIX | 16 | false | 40 | 39 | 60000 | 64 | PASS, holds=3, checks 508886 | 276061 |
| r7 | HEAD + bench + FIX | 16 | false | 40 | 0 | 73158 | 0 | PASS, checks 508885 | 289219 |
| r11 | FIX + mutant W (WIDE gate removed) | 16 | true | 40 | 39 | 60000 | 64 | FAIL, W with no AW | 167914 |
| r12 | FIX + mutant P (PIPE acceptance reverted) | 16 | false | 40 | 39 | 60000 | 64 | FAIL, bound check `gdn_state_axi.vhd:649` in `u_edma` | 276061 |

Peak RSS 5.03 GB per run (`/usr/bin/time -v`), 21 to 35 s wall each.

Gate (section 3 step 9): see section 8.

## 5. Measured and REJECTED (do not retry)

- **"RECUR_LANES 16 changes the narrow movers."** Rejected by reading: `u_edma`, `u_cdma`,
  `u_kdma` take WORD_BITS 8/16, N_GRP 1 and no RECUR_LANES term. Rejected by measurement: L4
  NWIDE false fails under AW_HOLD (r9).
- **"The WIDE mantissa mover at WPB 1 (WBITS 256 = AXI_DW) misorders W."** The faulting mover
  was WORD_BITS 16 (r2); the L16 mantissa is WIDE and gated; L16 NWIDE true under AW_HOLD
  passes (r10).
- **"The bench slave model is wrong."** It is stricter than AXI3 (no early-W buffer), but it
  states the project's convention, which `gdn_state_axi` itself documents and its WIDE path
  implements, and which `tb_gdn_state_axi` and `tb_gdn_state_store` also assert. Not loosened.
- **"A second job or a drain after the first job."** The fault is inside pass 2, the bench's
  stalling re-run of the same job, 20 cycles into its conv-tap save.
- **"B withholding (blong) reaches it."** The bench comment said B withholding was the only way
  to reach W-ahead-of-AW (mutant M7). Here B was not withheld (`blong=0`); the AW stall at a
  phase start is the route. Comment corrected.

## 6. Traps hit

1. **A `severity failure` in one process hides reports from another process on the same
   delta.** The first instrumented run showed the bench's fault line and no RTL probe line;
   GHDL stopped in `slave` before the mover's process ran. Lower the bench assert to `error`
   in the scratch copy to see both.
2. **`sed -i '<line>s/...'` on a line number read before an insertion** missed by one line
   (the assert spans two lines and the probe insert shifted it). Rerun printed the same
   failure; read the line back before trusting an edit.
3. **`run_top.sh` passes `"$@"` before its own `--stop-time=10sec`,** so a shorter
   `--stop-time` given on the command line is overridden (the last one wins). Harmless here.
4. **Registered AWREADY defeats a naive hold.** The first AW_HOLD draft armed the hold when
   AWVALID rose, but AWREADY was already high from the idle cycle, so the first AW would be
   taken on that edge. Fixed by holding AWREADY low while the write side is idle.
5. **A random-stall bench reaches a phase-start hazard by alignment only.** Ten profile rows,
   one hit; the hit moves with B_RUN. A pass at another row is not evidence of absence, which
   is why the gate row uses the deterministic hold.

## 7. Open items, not answered here

- **Silicon.** Every card build so far runs the narrow movers on the ungated path
  (levers_off.patch sets B_NWIDE false). Whether the HBM SAXI (through `bc_port_grant`, which
  passes W through ungated) ever held AWREADY long enough at a narrow save's first burst, and
  whether it accepts W first, is NOT determined. The cards have produced correct tokens, so
  either it accepts early W or never stalled AW that long; no evidence distinguishes the two.
  The fix only matters to silicon at the next card build; it changes no value and, MEASURED in
  simulation, no pass-1 cycle count.
- **The legacy (PIPE false) save path** got the same gate. It is covered by
  `tb_gdn_state_axi` / `tb_gdn_state_store` at their defaults (section 8), but no bench holds
  AW at a phase start on that path, so the gate's effect there is untested by a failing case.
- **AW_HOLD is on in only one row** (`tb_bmover_phases_27b_waw`). The other rows keep
  AW_HOLD 0 so their stalled-pass numbers are unchanged; turning it on everywhere is a
  separate decision.
- **L16_N1_lat80 and L16_N1 at B_RUN 73158 under AW_HOLD** were not run; r10 covers L16 N1 at
  RD_LAT 40 with AW_HOLD.

## 8. Gate results

MEASURED, `REGRESS_SCRATCH=dbg_waw/gate_<pat> bash sim/regress.sh --only <pat> --jobs 1 --keep`
from `dbg_waw/gate_src` (HEAD ca47847f plus the four changed files), 2026-11-25:

```
--only tb_bmover_phases    OVERALL PASS 5 FAIL 0  (tb_bmover_phases, _27b, _27b_ctl, _27b_h3, _27b_waw)
--only tb_gdn_state_axi    OVERALL PASS 1 FAIL 0
--only tb_gdn_state_store  OVERALL PASS 1 FAIL 0
--only tb_gdn_job_seq      OVERALL PASS 1 FAIL 0
--only tb_gdn_exp_mem      OVERALL PASS 1 FAIL 0
--only tb_llama_top_b      OVERALL PASS 5 FAIL 0  (bconst, bconst_normhbm, bh2, bstate, bstate_seq)
```

The new row `tb_bmover_phases_27b_waw` fails on the unfixed RTL (r5) and passes on the fixed
RTL (r6, and in the gate above).

## CORRECTION (2026-11-25, review of df268a59)

- WITHDRAWN: "the legacy (PIPE false) path has no failing case behind the fix". It has one.
  MEASURED (GHDL, frozen trees, the review): tb_bmover_phases at its default shape with
  PIPE false and AW_HOLD 64 FAILS on the pre-fix RTL ("W beat with no outstanding AW") and
  PASSES on df268a59; the same run on the pre-fix RTL with AW_HOLD 0 passes (the control).
  Pass 1 is 644,172 cycles in all three. It is not a gate row (cards do not ship PIPE false).
- WITHDRAWN: "constants" among the movers that raised W early. The constants mover is wired
  with save_start => '0' and never saves; only the exponent and conv-tap movers were affected.
- Section 4's table labels two different runs "r4" (RD_LAT 40 and RD_LAT 0); read them by
  their RD_LAT column.
- The run scripts and logs cited here lived in a scratch directory that is not kept.
- Not determined: timing of the new W-valid compare on the narrow movers (no timing run
  covers them); check it in the next card build's timing report.
