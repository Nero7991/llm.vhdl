# tp1 ledger: TP phase 1 (single-die emulation), 2026-12-03

Plan: `docs/superpowers/plans/2026-12-03-jc-tp-phase1.md`. Spec:
`docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md`. Branch `tp1` from `jc-card`
568de9bb. Every decision taken under the autonomy instruction is a `Ruling:` line with its reason.
Labels: MEASURED (tool named), DERIVED (arithmetic shown), ESTIMATE (assumption named).

## Declared before any phase 1 data (2026-12-03 ~19:30 EST)

- Ruling: the numerics gate for phase 1 is the spec section 14 amendment exactly ((a) dither
  control beyond the two-seed spread, (b) zero flips at PP margin > 0.25, (c) llama.cpp 4 x 500
  beyond the dither spread). Leg (c) is reported NOT RUN until the capture exists (it needs
  llama-server stopped: Oren's / the main session's call). Why: the spec binds phase 1 to it.
- Ruling: the shape is a model record QWEN38_27B_TP2 bound through FK33_MODEL, plus a
  `TP_EMU` generic that doubles B's and C's ordinal ranges (ordinal 2g+h). Why: B and C are
  already generic in their head counts and index every arena by the descriptor ordinal, so the
  half-head calls need no change inside B or C; phase 3 is the same record without TP_EMU.
  Cost if wrong: a B or C internal that assumes the 27B head ratio would fail elaboration or a
  value check at the TP2 shape (elaboration rows and the gdn ratio row exist for that).
- Ruling: the RX buffer is a memory outside the region file and outside the lock, reached by
  A jobs carrying FLG_TP with dst = R_NONE (+FLG_TO_E); Y0 stays in R_ER and is presented on a
  TX tap. Why: the lock refuses a second producer into R_ER without a consumer, and phase 3's
  RX buffer is written by tp_link, not by the region write port; spec 5.3 puts Y0 in the region
  file and the TX buffer in parallel. Cost if wrong: the A route touches both A arms.

## Fable consult 1 (2026-12-03 ~19:45 EST): the phase 1 design, before any RTL

Brief: D1 half-shape record + doubled ordinals; D2 RX buffer outside the lock via FLG_TP A jobs
with dst = NO_REGION (region code 127 steered); D3 TX tap ports; D4 VEC_RES3 with rx_valid
barrier cleared at accept; D5 byte-slicing packer, per-half constants with re-chosen exponents;
D6 slot k mod 2; verification V1-V6. Advice, condensed, and the ruling on each:

1. D1 sound; guard TP_EMU with an elaboration check that the ordinal ranges are doubled; make
   the interpreter take the ordinal map as a parameter (phase 3 reuses it). Ruling: adopted.
2. Keep D2, but key the RX steer on the committed job's latched FLG_TP and the full 8-bit
   NO_REGION, never on the 7-bit 127 alias; add error latches (RX write to a valid slot,
   VEC_RES3 accept on an invalid slot, FLG_TP on a job whose dst is neither NO_REGION nor R_ER);
   descriptor legality for FLG_TP (with NO_REGION needs bit 0, forbids bit 1; with a dst needs
   R_ER). Bit 7 is the last free flag bit. Ruling: adopted; the legality refusals are made in
   llama_top's TP logic under TP_RES3 (an error on the offending unit), not in seq_desc_fetch,
   so seq_desc_fetch stays byte-identical with the lever off.
3. The zero-half oracle is a composition oracle for the datapath but a structure check for
   routing (an ordinal swap, a slot swap or a KV-head label swap is symmetric under a zero
   half). Add a both-halves-non-zero arm and require the swap-halves program mutant to fail it.
   Ruling: adopted.
4. Biggest confidently-wrong risk: per-half B constants with re-chosen exponents make B differ
   from PP in the last bits and nothing checks them. Ruling: CHANGED THE DESIGN: a half's
   constant record is a byte slice of the PP record with the PP exponents (conv channels, dt and
   a per head, ssm_norm replicated; QK-norm replicated), so B on half h is exactly PP's B on
   those heads for the same inputs, and the packer check is bit for bit on the decoded records,
   with the mutant "re-chosen exponents" and "contiguous heads" required to fail it.
5. Clearing rx_valid at accept is wrong: seq_vec_res is two-pass and reads the slot until done.
   Ruling: adopted: the slot is freed at VEC_RES3's done; rx_exp is latched at A's done and read
   by value at the accept; a write to a valid slot latches an error (checked in GHDL).
6. TX ports with nothing behind them are swept by synthesis. Ruling: adopted: the GHDL llama_top
   rows capture the TX tap and compare it with R_ER's contents and exponent.
7. Two exchanges per block make k mod 2 a constant per exchange kind. Ruling: adopted: the slot
   policy is a generator parameter (default mixer 0, FFN 1) and the interpreter asserts it.

## Interpreter mutant note (2026-12-03, after the program oracle ran)

- c_swap_ord (C halves' ordinals swapped) SURVIVED the interpreter's value compare: attention's
  arithmetic does not depend on which ordinal holds a half's KV, and on the card a consistent
  swap is a relabelling of the KV arena, i.e. equivalent there. Ruling: kept as a contract
  violation, not a value defect: the interpreter now checks arena OWNERSHIP (an ordinal's state /
  KV may only be touched by the half that first wrote it, and the half being computed must be the
  one the tensor names). That kills c_swap_ord, c_same_ord and b_same_ord; recorded so nobody
  reads "9 KILLED" as "9 value kills".

## Task 10 design rulings (2026-12-03, before the GHDL rows ran)

- Ruling: plan Task 10 (c), "with half 1's weights zero, the TP program's residual equals the PP
  program's on the full scaled shape bit for bit", is NOT implementable as written: the GHDL
  bench's arithmetic weight image is indexed by STEP, so a TP program's half-tensor jobs have no
  weights corresponding to the PP program's whole-tensor jobs; and GHDL 1.0.0 has no external
  names (MEASURED: `translate_name: cannot handle IIR_KIND_EXTERNAL_SIGNAL_NAME`), so the bench
  cannot reach inside the DUT. Replaced by: (1) the interpreter (real weights, numbers, already
  bit-exact on 64 blocks) as the composition oracle for routing; (2) in GHDL, every residual add
  of the TP run checked against the C reference from the operands the design saw, with y1 taken
  from a new RX OBSERVATION port (A's own writes, before the RX buffer), so a mis-stored or
  mis-read third operand is a value mismatch; (3) the TX tap compared with R_ER element for
  element and in exponent at every VEC_RES3; (4) a table control row (the generator's levers-off
  table through the same loader and decoder must reproduce tb_llama_top_real's landmarks). Cost
  if wrong: a routing defect that is self-consistent in the RTL (both halves swapped coherently)
  is invisible to GHDL; the interpreter is the only check for that, on the program, not the RTL.
- Ruling: the TP ports (TX tap, RX observation, err_tp) are NOT ports of the card top:
  tools/gen_cardtop.py turns them into internal signals of fk33_llama_top. Why: gen_fk33_card
  wraps every card-top port, so a new port moves every levers-off wrapper hash (MEASURED: the
  wrapper generator refused the new `unsigned(VN_W - clog2(LANES) - 1 downto 0)` ports outright).
  Phase 3 wires tp_link inside the card. Cost: the phase 1 card build sweeps the tap logic (Fable
  item 6, accepted: the GHDL rows check the tap).
- Ruling: the JC TP knob changes the card's MODEL (QWEN38_27B_TP2, REGMAX 8704, HADDR_W 14) and
  its package (model_cfg_pkg_QWEN38_27B_TP2.vhd), not only two generics. TP_EMU at the whole-model
  shape would double B and C at the full head count (refused in gen_fk33_card).

## Task 8: the amended numerics gate, DECLARED before the run (2026-12-03)

Streams (ref/tp27b/run.py, 4 prompts = phase 0's gate4 set, 1,524 teacher-forced positions):
pp, pp:lsb (seed 1234), pp:lsb4321 (seed 4321), tp, tp:pbits12, tp:pbits10.

- Ruling: `tp` from run.py stands for the phase 1 path. Why: ref/tp27b/tp1_interp.py runs the
  GENERATED TP program on the PACKED half tensors and is bit-exact to model.Stream('tp') on every
  block of both dies' ranges (MEASURED, 8 positions of seq_dcdc); running the interpreter over
  1,524 positions would cost ~6 streams' worth per stream for no new information. Cost if wrong:
  a divergence between the program path and Stream('tp') that only appears beyond those 8
  positions (a position-dependent ordinal or slot defect) is not seen here.
- Statistics (each TP stream s vs pp, and each control c vs pp): F = top-1 flips; D = mean |d
  top-1 logit|; R = median over positions of the final block's relative RMS vs pp.
- Leg (a): for every statistic X, X(s) <= max(X(c1), X(c2)) + |X(c1) - X(c2)|, c1/c2 the two
  dither seeds. Leg (b): zero flips of s where PP's top-1/top-2 margin > 0.25. Leg (c): NOT RUN
  (needs the 4 x 500 llama.cpp capture with llama-server stopped: not this track's call).
- Verdict GATE_AMENDED_PASS s iff (a) and (b). Teeth: tp:pbits12 and tp:pbits10 must FAIL; if
  either passes the gate has no teeth at this n and the TP pass is not a result.

## Knob and card rulings (2026-12-03)

- Ruling: run_card.sh REFUSES a real (non-dry, non-resume) build with JC_TP_LEVERS=1. Why: the TP
  program has 612 A jobs on die A and 587 on die B (MEASURED, build_plan tp_emu over 0:32 and
  33:63; PP 306 / 301) against A_N_JOBS 311 and the 311-job descriptor arena, and hbm_map,
  pack_model_fk33 and pack_gdn_consts have no TP mode; a bitstream built today could not run a
  token. The dry run still prints the plan. Remove the refusal in the change that lands the image
  plumbing. Cost: none now (the task stops before a card build anyway).
- Ruling: the levers-off identity pins for the TP knob were measured in a detached worktree of
  the base commit 568de9bb through that commit's own test helpers (not from the new generator),
  for the N2-on configuration, which no earlier pin covered: gen_fk33_card wrapper
  1aa4b336c3d6f538; gen_jc_card tcl 5e2e291e1c0d56a3, xdc 0a384216064f0e61, top 2cff8cfe73de4854.
- Ruling (Task 16 rows, declared before running): d_tpoff / d_tp / d_tp_nores3 / d_tp_qkn run the
  N2 card's generics with the 27B C geometry at the TP2 package (sim/elab_tp2 read after rtl/),
  with REGMAX=8704 passed so that CHK_REGMAX passes only at the half shape; d_tp_wrongpkg (no
  override) must FAIL, which is the attribution control that the override took effect. v_res3:
  seq_vec_res RES3 standalone at the card widths.

## Resumed 2026-12-04 (second agent; the first stopped on a usage limit mid-Task 13)

- The 2026-12-03 Task 8 run (scratch/tp1/gate_amended) died at block 31 when the first agent
  stopped (no result.npz). Re-run from commit 6668efad as the capped unit tp1-gate-amended2
  (scratch/tp1/gate_amended2, commit.txt records the tree); verdict below when it lands.
- Ruling (P6 on three-operand adds): tb_llama_top's P6 ("neither operand of the residual may
  shift out") compares x with min(e_y0, e_y1) on a VEC_RES3, not with e_y0 alone. Why: the
  mixer's output is y0 + y1 and its scale is the coarser partial's (an exponent counts fractional
  bits). MEASURED (scratch/tp1/tprows5, tb_llama_top_tp, both runs, both tokens): the only P6
  failures were block 2's mixer exchange, x -10 / -9, y0 7, y1 3: |x - y0| 17 / 16 > 14 but
  |x - y1| 13 / 12; the add's output equals x within 2 LSB and all 16 adds are bit-exact to
  ref/seq_vec_res3_vec.c --check. A half partial alone being small is legitimate (one die's heads
  can contribute little). Half partials beyond the gap are counted and printed
  (n_tp_part_gap), not failed. Two-operand adds are unchanged. Cost if wrong: a VEC_RES3 that
  discards one tiny partial is not flagged by P6; the C value check still sees every add.
- Ruling (Task 16 elaboration): the TP rows substitute sim/elab_tp2/model_cfg_pkg.vhd IN PLACE of
  rtl/model_cfg_pkg.vhd (new EC_REPLACE in sim/elab_check.tcl, row_replace in
  sim/elab_check_run.sh; empty for every existing row). Why: MEASURED 2026-12-03
  (elabtree_20261203_183505): a package read after rtl/ (EC_EXTRA's "wins on a duplicate") made
  Vivado drop every unit analysed against the first copy (Synth 8-9871 / 8-9963, then "module
  'fk33_llama_top' not found") on d_tpoff / d_tp / d_tp_nores3 / d_tp_qkn; d_tp_wrongpkg's FAIL in
  that run was its intended CHK failure, v_res3 PASSED.
- Ruling (TP link lanes, Oren via the coordinator 2026-12-04; silicon MEASURED in
  docs/debugging/2026-12-04_jc-lane-map-after-cap-rework.md, main tree): the TP link's lane set is
  configurable, N_TX and N_RX 1..7, with the physical GT channel indices as generics. Default =
  fitted and measured today: die0 TX channels 0,2,4,6 -> die1 RX channels 0,2,4,6; die1 TX
  channels 8,10,12,14 -> die0 RX channels 8,10,12,14 (TX lane n -> RX lane n; die A channels 0-7
  TX-only toward B, 8-15 RX-only from B, die B mirrored). Channels 7 and 15 are RESERVED for a
  future host port and are refused in any TP set. First build stays at 4 each way (spec 5: more
  lanes buy failover reliability, not bandwidth). Lanes 0 and 2 are error-free, the other six
  near 1e-6 untuned, which the link-layer retry absorbs. tp_link itself: the 6-lane cap came from
  the header's 6-bit RX channel_up mask (w5 [21:16]) and the 24-bit LANE_MAP; lane 6's bit goes
  in w5 bit 23 (unused), LANE_MAP widens to 28 bits with default x"6543210" (no instance passes
  it). Why: lanes can be added later without RTL changes.
- Lane set result (2026-12-04, MEASURED with GHDL, scratch/tp1/chain2): tb_tp_lanes PASS (58
  checks; mutants upbit, range, dup each KILLED), tb_tp_link_7l PASS (SUITE 1 at 7 lanes each
  way), tb_tp_link / _2l / _full PASS with unchanged check counts and end times (2l 1,364,524 ns
  before and after). The first 7-lane run found peer_rxup still 6 wide (index 6 out of range):
  fixed. Bench: at NL > NCH a message's chunks fill the lowest free lanes, so D3 / D4 pre-kill A's
  TX lanes 0..NL-NCH-1 and D5 goes down 10 cycles in; at NL <= NCH every case is unchanged.
  Teeth: reading lane 6's report from bit 22 instead of 23 FAILS tb_tp_link_7l at D4 ("failover
  on B's report"). sim/mutate_tp_link.sh (phase 2a's suite) was NOT re-run.
- CORRECTION (2026-12-04, later the same day; Oren via the coordinator, from the schematic, the
  lane study's CORRECTION 3): every GT channel 0-15 is wired in BOTH directions (A TX n -> B RX n
  and B TX n -> A RX n, separate cap pairs, each fitted on its own). WITHDRAWN: the per-die TX /
  RX halves (0-6 / 8-14) and the reservation of channel 7 in the lane ruling above. Ruling: the
  lane set is general: N_TX / N_RX 1..7, any channel 0-14 in either direction, distinct within a
  direction (a channel may be in both a die's TX and RX lists); channel 15 RESERVED on both dies
  for a PCIe host port, refused by tp_lanes_ok and never a default. Defaults unchanged (today's
  fitted set: A->B 0,2,4,6; B->A 8,10,12,14). MEASURED (GHDL, scratch/tp1/lanes/w2):
  tb_tp_lanes PASS 64 checks; mutants upbit, r15 (15 accepted), dup each KILLED. tp_link.vhd
  changed in comments only; the tp_link rows were not re-run after this correction (their lane
  sets are the defaults, which tb_tp_lanes proves legal under the new rule).
- Task 8 RESULT (MEASURED, ref/tp27b/run.py + gate.py --amended at 6668efad, scratch/tp1/
  gate_amended2, 4 prompts, 1,524 positions, 64 blocks): controls pp:lsb F 5 D 0.0405 R 6.968e-03,
  pp:lsb4321 F 3 D 0.0394 R 7.533e-03; bound (a) F <= 7, D <= 0.0416, R <= 8.097e-03.
  tp F 2 D 0.0399 R 7.228e-03, hard flips 0: GATE_AMENDED_PASS tp (legs a, b; leg c NOT RUN).
  Teeth: tp:pbits12 (F 14, D 0.0804, 2 hard flips) and tp:pbits10 (F 34, D 0.1702, 4 hard flips)
  both GATE_AMENDED_FAIL, so the gate has teeth at this n.
- Existing rows (Task 10 "every existing row unchanged"; MEASURED, GHDL --jobs 1, snapshot of
  578708aa, scratch/tp1/chain3): `--only tb_fk33_cardtop` PASS 6 FAIL 0; `--only tb_llama_top`
  PASS 40 FAIL 0 (every pinned landmark row, plus tb_llama_top_dtbl and tb_llama_top_tp).
  Earlier on the same day (scratch/tp1/chain2): tb_seq_vec_res* PASS 2, tp_link rows PASS 5.
- Task 18 part 2 mutants (MEASURED, GHDL, sim/mutate_tp1.sh --part2 from snapshots of 578708aa,
  scratch/tp1/mutate_tp1/p2/20261204_220618 and 20261205_002944): P0_clean GATE PASS VALUE PASS
  (control). KILLED_VALUE (row passes, the C oracle kills): P1_rx_slot_ignored, P2_rx_exp_zero,
  P3_rx_read_slot0, P9_rx_wrong_lane, P10_ey_slot0. KILLED_GATE: P4_never_three,
  P8_tx_tap_drops_elements, P7_rx_steer_off (its anchor was stale in the first run and is fixed
  here; re-run alone). SURVIVED: P5_no_rx_barrier (VEC_RES3 start not gated by rx_valid) and
  P6_free_at_accept (slot freed at the accept instead of at done). Both are ORDERING guards that
  this row never exercises. ESTIMATE, not measured: in phase 1 the half-1 RX job always finishes
  before its VEC_RES3 starts, and the next write into the same slot comes a whole exchange later,
  so neither race can occur under today's sequencer. They become live in phase 3, when tp_link
  fills the RX buffer asynchronously. Open: a bench stimulus that delays the RX job's drain past
  VEC_RES3's issue (and an early re-fill of the slot) is needed to kill them.

## Resumed 2026-12-05 (third agent): make the phase 1 TP card buildable and runnable

- Merge: jc-card (96714eb8: pcont, sysmon, idle power and fixes) merged into tp1 as fa8040b2.
  Eight conflicts, all additive (the TP lever beside TOK_CONT / SYSMON / IDLE_PWR in
  build_card.tcl, gen_jc_card.py, jccard_levers.tcl, run_card.sh, elab_check_run.sh; three test
  files resolved as jc-card's file plus tp1's appended block; one duplicate `_N2ON` dropped).
  MEASURED after: hw/jc/card 554 pass, 4 fail (test_exactly_once: "another Vivado is already
  running", the live card build; the same 4 fail on jc-card's own tree); hw/jc/host 83 pass;
  tools/jc + test_tp_program 826 pass.
- WHERE THE A JOB LIMIT LIVES (MEASURED by reading the RTL and the tools, 2026-12-05):
  `A_N_JOBS` (fk33_llama_top generic, default 311, never overridden by gen_fk33_card) is ONLY a
  bound: a_job_counter counts retires to it and a_desc_adapter refuses idx >= N_JOBS; the
  descriptors are 512 B each in HBM at the host-written arena base (seam A_ARENA_LO/HI), the
  index is 16 bits (u_index) / 32 (job_index).  There is no descriptor BRAM.  The PP die
  manifests already reserve 607 arena slots.  THE BINDING LIMIT IS THE SEAM'S PROGRAM WINDOWS,
  which the 2026-12-03 analysis did not name: REL_ENT 576 steps and DESC_WORDS 4608 (8 x 576)
  64-bit words (rtl/fk33_seam.vhd defaults, never set by any generator), refused at GO with
  EC_NSTEP; die A's TP program is 877 steps (612 A jobs), die B's 837 (587) (MEASURED,
  build_plan).  seq_desc_fetch STEP_W 11 (2047 steps), the seam's 16-bit WIN_ADDR / d_raddr and
  tbl_len are not limits.
- Ruling: deeper windows and a larger bound, not job merging or looping.  Why: merging is
  unsound here (the halves' jobs differ in tensor, destination and flags), looping has no
  hardware; a bound costs a 10-bit counter and the windows cost BRAM only.  Values: A_N_JOBS 612
  (gen_fk33_card TP_A_N_JOBS, = max over the two dies), seam REL_ENT 1024 / DESC_WORDS 8192 /
  CAP_TP 1 (gen_jc_card seam_tp_lines, set and read back in the BD), both under the TP lever
  only (levers-off outputs unchanged: test_gen_jc_card / test_gen_fk33_card pins).  1024 rather
  than 880: a power of two with 147 steps of margin; 2048 would cost ~3.6x the window BRAM.
  ESTIMATE (not a Vivado census): +229,376 bits of descriptor RAM, about 6.2 BRAM36
  equivalents, plus 6,272 bits of release-mask RAM.  Cost if wrong: a BRAM inference surprise in
  the card build (the elaboration rows below are pending).  Not a Fable call: no design
  alternative was close.
- Ruling: the job_index constant allowance (jccard_const_allow.tcl, `9..31 GROUND`, reason
  "311 < 512") is narrowed to 10..31 on a TP BD (jcc_const_allow_tp, called by build_card.tcl
  when the BD's GENSTAMP has JC_TP_LEVERS=1).  Why: with 612 jobs bit 9 carries the count, and a
  grounded bit 9 would alias jobs 512..611 onto 0..99; leaving the entry would ACCEPT that
  netlist.  Test: test_const_allow.py (bit 9 refused under the call, allowed without it).
- Ruling (host refusal, review focus 5): CAPS_FLAGS bit 8 = CAP_TP (new seam generic, default 0,
  OR'd in at the read like CAP_NORM_HBM), set only by gen_jc_card under JC_TP_LEVERS;
  server/pl_backend.c pl_open refuses, before writing anything, a program with FLG_TP (bit 7 of
  any descriptor's flag byte, word 0 bits 15:8, steps 0..tbl_len-1) on a card without CAP_TP
  AND a program without it on a card with it.  Why both: a PP program on the TP card runs at
  the half shape.  Every JC program reaches the card through pl_open (run_prompt --open-only in
  jc_ctxtest; jc_loop.py never sends a program).  A bitstream built before this has bit 8 = 0,
  so a TP program is refused on every existing card.  tools/check_seam_regs.py gains CAPS:TP.
- MEASURED (capacity bench, GHDL --jobs 1, scratch/tp1/cap/g1): sim:tb_tp_capacity PASS, 15
  checks: dut_tp (TP generics) accepts die A's 877-step GO, 0 of 7,016 descriptor words read
  through d_raddr and 0 of 877 release masks differ from the generator's; dut_off (defaults)
  refuses with EC_NSTEP and serves 925 wrong words (teeth); CAPS 0x17D / 0x7D; a_job_counter at
  612 indexes 0..611 and raises on 613, at 311 raises on 312 (control).  The fixture is the
  --no-a table (stamps differ from the manifest-built one in word 2 only).  Existing rows
  (scratch/tp1/cap/g2): sim:tb_fk33_seam, sim:tb_fk33_seam_wdog PASS.
- MEASURED (host, server/tests/seam_selftest.c T18): SEAM_SELFTEST PASS 235 checks (PP/PP
  accepted, TP-on-PP refused, TP/TP accepted, PP-on-TP refused, a bit 15 in word 0's HIGH half
  not counted).  Mutants (scratch/tp1/srvmut): `off` (check disabled) 3 fails, `first0` (only
  descriptor 0 scanned; the flag is on step 3) 2 fails, `anyhalf` (both halves of word 0
  scanned) 1 fail: all KILLED.
- Ruling (images): a TP die image is built FROM THE SILICON PP DIE IMAGE, not re-quantised:
  pack_model_fk33 --tp-emu-from PP_DIR slices every split tensor with tp_pack.slice_tensor (the
  code Task 6's value oracle covers), refuses a PP file whose blake2b disagrees with its
  manifest or a PP image from another GGUF, hard-links the lm_head, and writes hbm.tp_emu plus
  tp_halves.json.  Placement: the default lane stripe (--stripe-lanes --stripe-all-segments),
  NOT own-PC: the own-PC / spill packer modes that made the -ownpc silicon images live only on
  the unmerged branches worktree-agent-a9c437b4ed146b7d4 / -aaf76f9db801ec3fc (9f616c9c,
  cd700b41).  Values are unaffected; A's rate on these images will be the pre-own-PC rate
  (2026-11-11 record: ~1.39x slower on die A), which matters for the breakdown sweep against
  appendix A.  Cost if wrong: phase 1 timings misread as TP cost.
- Ruling (arena sizing): hbm_map.arena_sizes doubles the GDN and attention ORDINAL counts when
  cfg["tp_emu"] (the RTL's SHAPE_BC), keeping per-ordinal figures at the TP2 half shape and the
  norm rows at 2*blocks+1.  MEASURED: GDN state 78,741,504 B and KV 34,816 B/token, equal to PP;
  the constant image 5,302,272 B (96 x 41,472, norm rows at +3,981,312), NOT PP's 5,277,696.
  shape_of_manifest cannot tell QWEN38_27B from QWEN38_27B_TP2 by (hidden, vocab), so it takes
  the declared hbm.model only under hbm.tp_emu (a plain manifest keeps the first match, as
  before).  The arena holds THIS die's TP program (612 / 587 slots); the card's 612 is a bound.
- MEASURED images (2026-12-05): /mnt/storage/llama-models/qwen38-27b-tp2-card0-b0-32 (weights
  7,162,998,784 B) and -card1-b33-63 (7,440,265,216 B), 20,527 tokens each after the constants
  (>= 16,384), gdn_state_base 0x1D0000000 and kv_base 0x1D4B18000 equal to PP's; both
  gdn_const.bin identical.  Programs: scratch/tp1/prog/card0 (877 steps, 612 A jobs, arena at
  0x1FF9B7000) and card1 (837, 587, 0x1FF9BA000), 0 refused; side.json / side_gdn.json SIDE_OK.
  Block 0's 16 halves re-packed from the committed 4a0dd775 are byte-identical.
- Oracles on the written images (the brief's "round trip AND an independent computation"):
  (1) VALUE of each half file: ref/tp27b/tp1_pack_check.py --tp-dir (ref/matvec_int4.c's reader
  against the PP file on model.py's row / column lists): die A blocks 0,1,2,3,7,11,15,31,32 134
  halves, die B 33,34,35,39,47,59,62,63 118 halves, 0 wrong; teeth: a byte flipped in a copy of
  blk.0 ssm_beta h0 FAILS (3 of 72 outputs).  (2) VALUE of the constants: tp1_const_check --tp
  PASS on both (96 records); teeth: one flipped byte FAILS (ordinal 5 conv).  (3) The PROGRAM
  over the image's halves: tp1_interp --tpset <image> EXACT on blocks 0..7 (die A) and 56..63
  (die B), 6 positions.  (4) ADDRESSING, new: ref/tp27b/tp1_arena_check.py reads every arena
  descriptor's sub-regions out of the HBM the manifest's pieces describe (its own piece walk and
  header parse, not the producer's build_descriptor / piece_extents) and compares with the half
  file's window bytes: die A 612 jobs / 16,524 sub-regions / 7,100,918,784 B, die B 587 /
  15,849 / 7,382,596,608 B, 0 wrong; mutants swap_slots, base_plus_beat, qkv_k_window,
  other_half, job_index each KILLED.  (5) Loader / host readers: hbm_map PASS,
  fk33_manifest_read rc 0, coe_load plan_frames on both.  Composition: (4) says the card fetches
  the half files' bytes for the step the program names, (1) and (2) say those bytes are PP's
  slices, (3) says the program over them is the reference TP stream, Task 8 says that stream
  passes the amended gate.  NOT covered: blocks outside the sampled sets in (1) and (3), and the
  RTL executing these descriptors (silicon).
- Ruling (first silicon program): token.dtbl WITHOUT --x-keep.  The X_KEEP variant (348 of 612
  A jobs flagged) passes dprog_oracle --xkeep-only (C10) and leaves the arena byte-identical,
  but no TP bench runs X_KEEP with FLG_TP jobs; run it as a second program once the plain one
  matches.  tools/dprog_oracle.py's full mode is the PP 9B graph's and crashes on a TP table
  (TypeError in check_layer_index): not a TP oracle; tp1_interp is.
- run_card.sh: the 2026-12-03 refusal of a real TP build is removed (this change lands the
  plumbing it waited for); the plan line names A_N_JOBS 612 and the seam windows.
- Ruling (embedding rows): phase 1 TP runs with jc_loop's default `--row-src host` (the host
  answers NEED_ROW), not the on-card gather.  MEASURED: tools/emb_gather_place.py cannot place
  token_embd into the TP die A image (EMBPLACE_FAIL "no free range holds 26490880 more bytes
  (placed 16 of 28)", after teaching it the TP ordinal count, a change then reverted because it
  produced nothing): the default lane stripe leaves no 26 MB holes where the own-PC layout did.
  Cost: the host-row relay (~94 ms/token on the UI path, 2026-12-02 record); ctxtest's verdict
  is unaffected.  Revisit with the own-PC packer merged.
- Vivado rows ADDED, NOT RUN (the workstation's one Vivado lane is held by a card build):
  sim/elab_check_run.sh `d_tp612` (d_tp + A_N_JOBS=612), `s_tpwin` (fk33_seam with DESC_WORDS
  8192, REL_ENT 1024, CAP_TP 1 at the card's seam generics) and `s_tpoff` (its control at the
  default windows).  Pending also: d_tpoff / d_tp / d_tp_nores3 / d_tp_qkn / d_tp_wrongpkg /
  v_res3 re-run on the merged tree (last run 2026-12-04 on the pre-merge tree).
  sim/check_elab_rows.py reports one unaccounted arm, HAS_PRB=false on jc_pwr_ctl, which is the
  idle-power track's and identical on jc-card 96714eb8 (not this track's).
- MEASURED (2026-12-05, GHDL, sim/mutate_tp_link.sh from a git-archive snapshot of 4a0dd775,
  scratch/tp1/mtl/mutate_20261205_010935_568293): rows=22 mismatches=0 after the 7-lane change
  and the schematic correction.  C1/C2/C3 PASS (tb_tp_link 106 checks, _2l 46, _full 38);
  M1, M2a, M2b, M3, M4, M5, M5b, M6, M7 (2l), M8, M9, M10 KILLED; M1_2l and M7_1l SURVIVED as
  declared; attribution controls A1-A4 SURVIVED and A5 KILLED, as declared.  Closes open item 4.
- NOT DONE (item 5 second half): the bench that kills P5_no_rx_barrier / P6_free_at_accept.
  Their survival on tb_llama_top_tp says no TP program can make VEC_RES3 start before the
  half-1 RX write lands under today's sequencer, so a kill needs a stimulus outside the program:
  ESTIMATE of the cheapest one, a simulation-only llama_top generic (default 0) delaying
  rx_valid's set after A's done by N cycles, under which P5 lets VEC_RES3 add a stale slot (the
  C value check sees it) and P6 frees the slot before done.  It is live in phase 3 (tp_link
  fills RX asynchronously); left open for that phase.

## 2026-12-05 (fourth agent): the P5/P6 bench, the HAS_PRB arm, the phase 3 plan

- THE P5/P6 BENCH. New simulation-only llama_top generics (gtp block; defaults elaborate
  nothing, every use under a constant condition): `TP_SIM_RX_LAG` (natural) lands every RX
  buffer write, and sets the slot VALID with its exponent, that many cycles after the RX job made
  it (one ring pointer for both, so the order of last write and VALID is kept; the RX
  observation ports stay undelayed, so the C check still sees what half 1 produced);
  `TP_SIM_REFILL` (boolean) arms at each VEC_RES3 accept a writer that waits for the slot to be
  NOT VALID (the credit phase 3's link must wait for) and then inverts every group of the slot,
  yielding to a landing write. Both model phase 3's asynchronous landing. Row
  `sim/tb_llama_top_rxrace.vhd` = tb_llama_top_tp with LAG 1500 and REFILL on (named so that
  neither `--only tb_llama_top_tp` nor any other row's substring matches it);
  `sim/run_tp1_rows.sh --race` runs it through the same capture, C value check and flipped
  control, and adds two stimulus checks from the DUT's notes (at least one VEC_RES3 start held;
  no refill started while VEC_RES3 ran). `sim/mutate_tp1.sh --part2-race` runs P0/P5/P6 on it.
  tb_llama_top passes the two generics through; rtl/fk33_llama_top.vhd and
  sim/tb_fk33_cardtop_ident.vhd regenerated (gen_cardtop --check --bench OK).
- Ruling: a delay + credit-honouring refill inside llama_top, not a synthetic program.  Why: no
  TP program can race the RX write (the next same-slot RX job depends on VEC_RES3's output), and
  P6 is observable only through a write into the slot between accept and done; in phase 3 that
  write is tp_link landing message k+2 on the credit, which is exactly what the refill models.
  Cost if wrong: sim-only logic in the card top's source (folded away at the defaults; the
  pending elaboration rows d_tp612 / d_tp would show otherwise).
- MEASURED (GHDL --jobs 1, scratch/tp1/race/r1, clean tree): TP1_ROW tb_llama_top_rxrace PASS 1
  FAIL 0; RES3_CHECK_PASS 16 cases, 0 wrong; flipped-capture control FAILS; TP1_RACE accepts 32
  held_gt0 32 refills 32 refills_while_running 0 (every VEC_RES3 start held 1,492 cycles; every
  refill started 43 cycles after the accept, after done); R_X(0) 4398, hash 75313, the same as
  tb_llama_top_tp's (the lag changes timing only); TP1_ROWS_PASS.
- HAS_PRB (jc_pwr_ctl, idle-power track): accounted by an EXEMPT entry in sim/check_elab_rows.py
  (declaration only; jc_pwr_ctl RTL untouched): default true, the only value any top binds, its
  one use a state transition, no loop or array bound. TP_SIM_REFILL exempt the same way (bench
  only). MEASURED: check_elab_rows ELABROWS PASS (75 names, 49 never-synthesised arms all
  accounted, 14 exempt).
- PHASE 3 PLAN written: docs/superpowers/plans/2026-12-05-jc-tp-phase3.md.
- Fable consult (2026-12-05, model fable) on the riskiest phase 3 decision: where the clock
  crossing between the Aurora lanes and the engine sits and how the peer's partial reaches
  VEC_RES3's operand 3. Options put: (A) tp_link one domain in clk_core, per-lane async FIFOs,
  committed chunks COPIED from tp_link's pool into rxm; (B) VEC_RES3 reads the pool directly; (C)
  the addendum's link-clock tp_link with dual-clock buffers. Advice: (A) with amendments (widen
  rd_data to the 64-bit beat; refuse clk_core <= ~165 MHz at elaboration since RX has no tready,
  set CYC_PER_US from the generator; keep rx_release at VEC_RES3's done); corrections: the copy
  is NOT hidden at 4 lanes (~4.6 us exposed per exchange, ~1.2% of the token), the TX buffer is
  N_TX copies not N_TX x W and must stay replicated, the 128-bit tap needs a 128-to-64 gearbox
  with 16-bit enables, GT channel 0 is double-booked with tok_loop; (B) touches both verified
  units at +0.036 ns WNS; (C)'s single link clock probably does not exist (four quads, per-lane
  RX user clocks; unverified on a generated core). Main risk: tp_link at 200 MHz in SLR0; catch
  with an OOC route at 4x4 before the card build.
- Ruling (phase 3 D1): adopt (A) with all the amendments and the gearbox; budget the 1.2%; (B)
  only if silicon shows the copy. Why: keeps seq_vec_res's one-cycle read with its C teeth and
  tp_link's commit-by-table (what makes a duplicate chunk after failover harmless). Cost if
  wrong: ~0.25 tok/s, recoverable later.
- MUTATION TABLE, part 2 on the race row (MEASURED, GHDL --jobs 1, `sim/mutate_tp1.sh
  --part2-race`, each mutant in its own snapshot tree; scratch/tp1/mutate_tp1/p2/race_20261205_015624
  and race_20261205_023426). The attribution control for P5/P6 is the plain row
  (`--part2`, 2026-12-04/05): the same mutants SURVIVED there, so the stimulus is what kills.

  | mutant | row | GATE | VALUE (C check) | verdict | how it died |
  |---|---|---|---|---|---|
  | P0_clean (control) | rxrace | PASS | PASS | control passes | held 32/32, 0 refills while running |
  | P5_no_rx_barrier | rxrace | FAIL | FAIL | KILLED_GATE | llama_top's accept assertion ("VEC_RES3 was accepted on an RX slot that is not valid"), first VEC_RES3, 18 s |
  | P5b_no_barrier_no_assert (P5 + that assertion disabled) | rxrace | FAIL | FAIL (2 of 2 adds wrong, too few) | KILLED_GATE | the RX-into-VALID refusal (err_tp): the late VALID lands after the early VEC_RES3's done-clear, so the next same-slot RX job is refused; the 2 adds that ran were wrong by the C check |
  | P6_free_at_accept | rxrace | PASS | FAIL (16 of 16 adds wrong) | KILLED_VALUE | the refill landed 0 cycles after each accept while VEC_RES3 ran (32 of 32) |
  | P5_no_rx_barrier | tp (plain) | PASS | PASS | SURVIVED (attribution control, 2026-12-04) | |
  | P6_free_at_accept | tp (plain) | PASS | PASS | SURVIVED (attribution control, 2026-12-04) | |

  Both surviving mutants of Task 18 are now killed. P5 is killed by an in-RTL check, not by the
  C oracle; with that check removed (P5b) a second in-RTL check kills it and the C oracle also
  marks every add that ran. Closes open item 6 of tp1-report.md.

## 2026-12-05 (fifth agent): merges, gate rows, phase 3 Tasks 1 and 5

- Merges: tpown (ba897ff9) and jc-card (e2ad1535) into tp1, both with no conflicts. MEASURED
  after (pytest): hw/jc/card 557 pass, 4 fail (test_exactly_once: test_ooc27_real_run_...,
  test_card_real_run_..., test_ooc27_passes_an_absolute_vivado_..., test_card_passes_an_absolute_
  vivado_...; "JCOOC27_FAIL another Vivado is already running", the live card build, PID 666082:
  environmental); hw/jc/host 93, hw/jc/a450 34, hw/jc/b225 51, tools 938 pass.
  gen_cardtop --check --bench OK; check_elab_rows ELABROWS PASS.
- Gate rows on the merged tree (GHDL --jobs 1, git-archive snapshot of e2ad1535,
  scratch/tp1/gate_e2ad): `--only tb_fk33_cardtop` OVERALL PASS 6 FAIL 0 NOVERDICT 0 TIMEOUT 0
  BUILD-ERROR 0 NOCHECK 0 SKIPPED 0; `--only tb_llama_top` OVERALL PASS 41 FAIL 0 NOVERDICT 0
  TIMEOUT 0 BUILD-ERROR 0 NOCHECK 0 SKIPPED 0 (includes tb_llama_top_tp, _dtbl, _rxrace).
  This covers the regenerated rtl/fk33_llama_top.vhd and sim/tb_fk33_cardtop_ident.vhd.
- PHASE 3 TASK 1 (generator `--tp-die d`, 913848e9). MEASURED by build_plan on 27b_tp2, all 64
  blocks: die 0 985 steps, 599 A jobs, 7 LM windows (120,960 rows); die 1 986 steps, 600 A jobs,
  8 LM windows (127,360 rows); 257 FLG_TP steps each (128 partials + 128 VEC_RES3 + END_TOKEN).
  The plan's ESTIMATE of ~1,040 steps was wrong: its "tails of 59 / 71" are not phase 1's tails
  (MEASURED: die A's tail is 1 step, END_TOKEN; die B's is 17: norm, 15 windows, END_TOKEN).
  976 block steps + 1 + windows + 1 fits REL_ENT 1024 with 38 / 39 to spare, and A jobs fit
  A_N_JOBS 612.
- Ruling: phase 3 keeps the phase 1 seam windows (REL_ENT 1024, DESC_WORDS 8192); no 2048 lever.
  Why: MEASURED 986 <= 1024. Cost if wrong: a program grown by > 38 steps (e.g. X_KEEP does not
  add steps; pad norms would) is refused at GO with EC_NSTEP, visibly.
- Ruling: LM split at row 120,960 (die 0 windows 0..6, die 1 windows 7..14), the phase 1 window
  boundary minimising the larger die's rows (127,360 vs 138,240 for the other inner boundary).
  A split off a boundary is refused (LayerError / CLI exit). Why: every LM job stays a phase 1 job
  byte for byte (section O item 1). The sim shape (one window of 128) is re-tiled to two windows
  of 64 under --tp-die, so the sim tp3 tables' LM jobs are NOT phase 1's sim LM job (RAW out_mode,
  one exponent: the argmax over the union is unchanged).
- Ruling: the argmax hold is FLG_TP on END_TOKEN, ordinal 2*blocks (128), until Task 6 names
  another bit. For Task 6: rtl/sampler_stream.vhd indexes by a running count from 0 per token
  (`clr`), so die 1's local index must have its row base (120,960) added before the merge; the
  merge rule is gen_layer_program.tp3_argmax_merge (larger value, tie to the lower global index).
- Ruling: B / C ordinals on a phase 3 die are g / ao (no doubling); FLG_TP ordinals 2*blk+slot
  with slots fixed at (0, 1) (tp_slots other than (0, 1) refused under tp_die).
- ORACLE (ref/tp27b/tp3_interp.py; MEASURED, scratch/tp1/tp3i, seq_dcdc 6 positions, half
  tensors from the two tp1 die images): blocks 0..63, die 0, die 1 and tp1_interp over phase 1's
  program all EXACT against model.Stream('tp') after every block (64 of 64, 0 mantissas
  differing), 128 exchanges, ordinal check and two-token parity clean; LM tail: merged argmax
  [8678, 198, 2523, 264, 1007, 248046] equal to the whole-row first max at every position (both
  dies' sides win at least once: 248046 is die 1's). 68 s, 760 MB peak. Note the interpreter's
  VEC_RES3 on die 1 is the C library's vec_res3(X, y1, y0): this tests the C reference's
  symmetry; the RTL's is Task 5.
- Program mutants (tp3_interp --mutate, blocks 0:3 + LM tail): halves_swapped KILLED (B ordinal
  implies half 0, inputs from half 1's tensors); ord_off_by_block KILLED (exchange 0 stamped 2);
  odd_xchg KILLED (parity: token 1's first exchange is global 9, slot 0); no_hold KILLED (END_TOKEN
  without FLG_TP); rx_job KILLED (FLG_TP A job to R_NONE refused); tie_rev SURVIVED on real logits
  (no tie exists in 6 positions; KILLED by the constructed tie in
  tools/test_tp_program.py::test_tp3_argmax_merge_tie); LM split off a window boundary refused by
  the generator (test_tp3_lm_split_refusals). Attribution: ord_off_by_block with
  --no-ordinal-check SURVIVED (values identical: the ordinal check alone kills it); odd_xchg with
  --no-parity-check SURVIVED and with --no-ordinal-check KILLED (the parity pass alone kills it;
  the per-token ordinal check cannot see it). tools pytest 944 pass (6 new tp3 tests).
- PHASE 3 TASK 5 (VEC_RES3 operand symmetry). sim/tb_seq_vec_res3.vhd generic SWAP_Y (default
  false): three-operand cases load y1 into the e memory / i_exp_e and y0 into the y memory /
  i_exp_y against the unswapped golden; refuses a SWAP_Y run that swapped nothing. Gate row
  sim/tb_vres3_swapy.vhd (wrapper, SWAP_Y true). MEASURED (snapshot of 913848e9 + these files,
  scratch/tp1/swapy): `--only tb_vres3_swapy` OVERALL PASS 1 (49 cases swapped); `--only
  tb_seq_vec_res3` OVERALL PASS 1; sim/run_seq_vec_res3.sh 14 of 14 configurations PASS
  (including SWAP_Y default, out of place ack 20, LANES 4). So the RTL is bit-identical under the
  swap on every element, o_exp, o_shift and o_sat of the 49 three-operand vectors.
- SWAP_Y teeth (scratch/tp1/swapy/mut_swapy.sh, each mutant unswapped / SWAP_Y / SWAP_Y with
  CHECK=false): S0_clean PASS/PASS/PASS; A1_y_clamp_shmax3p1 (the plan's mutant: y shifted
  SHMAX3+1 when it is the clamped minimum) FAIL/FAIL/PASS, KILLED by both rows, NOT the plan's
  "passes the unswapped row": vectors 29, 31, 39, 41, 58 already clamp y1 as the minimum;
  A2_y_left9_as8 PASS/FAIL/PASS and A3_e_left13_as12 PASS/FAIL/PASS: KILLED only by SWAP_Y, by
  the value oracle. Chosen from the MEASURED coverage asymmetry of the 64-case vector file
  (left shifts 5, 8, 9 and right 7, 12, 17, 19 reach y0 only; 3, 7, 13 and right 3, 4, 6, 16 y1
  only): an operand-specific shifter defect at one of those amounts survives the unswapped row.
- Task 2 input (MEASURED from the tp1 images' tp_halves.json): half d of all 64 blocks is
  6,938,361,856 B on each die (496 files). Plus die 1's LM rows (127,360 of 248,320 x
  715,313,152 B = ~366.9 MB DERIVED) and the replicated embedding (715,313,152 B) = ~8.02 GB of
  8,589,934,592 B before arenas; KV at 16 ordinals x 1,088 B x 16,384 positions = 285 MB DERIVED.
  ~8.35 GB total, ~0.24 GB slack (ESTIMATE before placement). The spec's 7.13 GB DERIVED figure
  for weights + embedding is low by ~0.9 GB. The half files can be HARD-LINKED from the tp1 die
  images (same bytes, already value-checked by tp1_pack_check) instead of re-sliced.
- NOT DONE: Task 2 (die images and gather placement), Tasks 3, 4, 6-11.

## 2026-12-05 (sixth agent): phase 3 Task 2, die images and the embedding placement

- Images (MEASURED, pack_model_fk33.py --tp3-die d, script scratch/tp1/tp3img/pack_tp3.sh, 27 s and
  4.45 GB peak each): /mnt/storage/llama-models/qwen38-27b-tp3-die0 and -die1, plus -die0-emb and
  -die1-emb (tools/emb_gather_place.py --all-rows, 17 s). Half d of all 64 blocks = 496 files per
  die, HARD LINKS of the phase 1 own-PC die images' files (tp1_arena_check asserts samefile for all
  496); output.weight = PP rows of the die's windows (die 0 rows 0..120,959, 7 windows; die 1 rows
  120,960..248,319, 8 windows) re-packed by tp_pack.slice_rows with one segment per window
  (logical_row = global row, row_start = window start - tp3_row_base), so the generator's existing
  logical-to-packed map addresses it with no generator change. GDN constants tp_pack.tp3_const_image
  (ordinal g = half d of PP record g, 48 records of 41,472 B, norm rows 1,320,960 B at +1,990,656;
  3,311,616 B). Manifest: hbm.tp_die = d, hbm.model QWEN38_27B_TP2, a `tp3` block (sources and
  their manifest hashes, lm split/rows/windows, PP constant source), tp_halves.json (format "TP
  phase 3 die files", per-record pp_dir / tp1_dir; the lm record carries source_file + hash).
- MEASURED sizes: weights (half files + lm slice + headers + nonmatvec) die 0 7,297,957,888 B, die 1
  7,316,537,344 B; own-PC with spill (--stripe-ownpc-spill; 7.30 GB does not fit 27 x 256 MiB =
  7.25 GB own-PC): die 0 103 spill pieces, 36,937,728 B in 59 tensors, lateral 28,729,344 B/token;
  die 1 135 pieces, 55,517,184 B in 75 tensors, lateral 43,180,032 B/token (packer's DERIVED;
  tp1_ownpc_check counts 28,707,840 / 41,825,280 by descriptor). Embedding pages: 8 in PC 0, 9 in
  PC 16, 1 in PC 30, 9 in PC 31 on both dies. Capacity (tp1_ownpc_check L3, loaded objects + card
  arenas at card_c_maxpos 16,384): die 0 8,347,693,056 B (97.18% of 8,589,934,592), die 1
  8,366,272,512 B (97.40%), against the ledger's ~8.35 GB ESTIMATE: it held. KV headroom:
  max_context_tokens 28,211 on both (kv_ceiling 0x1EF9E8000, 17,408 B/token), i.e. 11,827
  positions above C_MAXPOS 16,384 (DERIVED). The spec's 7.13 GB weights+embedding figure is
  superseded: 7.30 + 0.715 = 8.01 GB (MEASURED parts).
- Programs over the images (gen_layer_program --token --shape 27b_tp2 --tp-die d --x-exp 0,
  scratch/tp1/tp3img/prog): die 0 985 steps, 599 A jobs; die 1 986, 600; arena at 0x1FF9B9000
  (599 / 600 x 512 B); 0 refused. Regenerated from the -emb manifests: token.dtbl, token.rel,
  token.arena byte-identical (cmp).
- Ruling (sources): the half files are hard-linked from the phase 1 own-PC images, not re-sliced
  from the PP images as the plan's Task 2 text says. Why: same bytes by construction (those files ARE
  tp_pack.slice_tensor's slices of the PP silicon images, hash-checked against their manifests at
  pack time), no 7 GB copy per die, and the value oracle below re-runs against the PP files anyway.
  Cost if wrong: none for values (checked); a phase 1 image deleted later breaks nothing (hard links).
- Ruling (embedding placement): placed by the existing post-pass (emb_gather_place.py), not at pack
  time as the plan proposed. Why: the plan's reason was phase 1's EMBPLACE_FAIL on the DEFAULT lane
  stripe; on the own-PC-spill layout PCs 0 and 16 keep ~0.46 GB of holes and the post-pass placed
  all 27 pages with P1-P6 passing and KV 28,211 >= 16,384 on both dies. Cost if wrong: none found;
  a layout that leaves no holes would refuse with EMBPLACE_FAIL, visibly.
- Ruling (lm head): each die stores ONLY its windows' rows (die 1's 127,360 rows = 366.9 MB); a full
  715 MB lm head per die does not fit (DERIVED: 6.94 + 0.715 + 0.715 + 0.285 KV > 8.59 GB).
- ORACLES (logs scratch/tp1/tp3img/checks):
  (1) VALUE, ref/tp27b/tp1_pack_check.py --tp-dir (phase 3 mode: per-record PP source; plus the lm
  slice, every row by window through ref/matvec_int4.c's reader against the PP file's GLOBAL rows):
  blocks 0,1,3,7,31,32,33,35,39,62,63, 82 half tensors + the lm slice per die, 0 wrong
  (TP1_PACK_PASS 83 on both). Teeth: the lm mutant image FAILS (all 7 windows, 51,840 of 51,840
  outputs each).
  (2) CONSTANTS, tp1_const_check.py --tp3-die d --tp <file>: PASS 48 records + norm rows, both dies;
  mutant const_other_half (tp3_const_image with the other half) KILLED (48 findings) on both.
  (3) PROGRAM OVER THE IMAGES, tp3_interp.py --tp3-image DIE0 DIE1 (new: each die reads ONLY its own
  image's half files and lm slice; a die image holding the other half is refused): blocks 0..63 all
  EXACT for die 0, die 1 and phase 1, 128 exchanges, argmax [8678, 198, 2523, 264, 1007, 248046]
  equal to the whole-row first max (seq_dcdc, 6 positions, 40 s, 1.46 GB peak).
  (4) ADDRESSING, tp1_arena_check.py --tp-die d (new mode: build_plan tp_die, every job's HBM bytes
  compared with the SOURCE, the phase 1 file for halves (samefile required) and the PP output.weight
  at the global window for the lm head): die 0 TP1_ARENA_PASS 599 jobs, 16,173 sub-regions,
  7,232,495,616 B; die 1 600, 16,200, 7,251,019,776 B; 0 wrong. Phase 1's five mutants (swap_slots,
  base_plus_beat, qkv_k_window, other_half, job_index) KILLED on both dies.
  lm_window_from_other_die (pack_model_fk33 --tp3-mutate, die 0 sliced from row 120,960 under its
  own segments; packs, generates and loads cleanly): KILLED, 7 of 7 lm jobs wrong. Attribution
  control: the same mutant with --self-compare (phase 1's rule, the image's own file) PASSES: the
  source comparison is what kills it.
  (5) EMBEDDING, new ref/tp27b/tp3_emb_check.py (the loader's own emb entries, its own header parse
  and the RTL's G_DIV/G_ADDR rule): 66 tokens (64 seeded + 0 + 248,319) per die; E1 nibbles and
  scales bit-equal to phase 1 die A's -emb image through ITS header; E2 the decoded row correlates
  best with its own GGUF row (gguf dequantize, never the packed file) among t-1, t, t+1, min 0.9959
  (band 0.95). PASS on both. Mutant emb_off_by_row (a copy of die 0's -emb dir with every header
  offset + one packed row, 5,120 B = 48 tokens): KILLED, 131 findings over 66 tokens (E1 and E2 both
  fire). Also emb_gather_place's P5 compared all 248,320 rows raw with the table file on both dies.
  (6) LAYOUT, tp1_ownpc_check --mode spill: PASS both (L1 0, L2 0; 16,070 / 15,903 lane reads own,
  103 / 297 declared spill); its mutants on die 1: spill_other_stack, spill_two_lanes, emb_hdr_off,
  emb_pages_swap, portmap_swap KILLED.
  (7) READERS: hbm_map PASS (both checks, "DIE-LOCAL: 16 attention layers"), fk33_load_weights plan
  PASS, coe_load.plan_frames (offline, no socket) ok, server fk33_manifest_read rc 0 (max_ctx
  28,211, B consts 0x1FF690000+3,311,616) on both -emb manifests. tools/check_mv4i_set.py is NOT an
  oracle for striped TP images: 625 failures on each die and 645 on the phase 1 die A image
  (control; out_shift by spec 7.4 at the half K, flat-layout overlap rules); its lm segment rule now
  starts at tp3_row_base (0 segment findings).
- Code: pack_model_fk33 --tp3-die / --tp3-from / --tp3-mutate; hbm_map tp_die (shape from the
  declared record without doubling, host blocks from host_n_* not the sliced lm, attn_ordinal_count
  one per block own half only); tp_pack slice_rows, tp3_const_image, gdn_const_for on tp3 images;
  gen_layer_program check_against_manifest(tp_die); check_mv4i_set tp3_row_base; tp3_interp
  --tp3-image; tp1_arena_check --tp-die / --self-compare; tp1_pack_check / tp1_const_check tp3
  modes; ref/tp27b/tp3_emb_check.py. Tests: tools/test_tp_image.py +11 (9 fail on HEAD's tools,
  MEASURED from a git-archive snapshot); tools 955 pass; hw/jc/host 93; hw/jc/card 561 pass (an
  earlier run while a Vivado ran: 4 test_exactly_once failures, environmental, then 561/561 after).
- NOT DONE for Task 2: coe_load side images (side.json / side_gdn.json / side_emb.json) for a
  --append load; the main session makes them at S0. Value oracle (1) samples 11 of 64 blocks (the
  rest are the same inodes as phase 1's, whose own samples differ). Nothing here ran on a die.

## 2026-12-05 (sixth agent): phase 3 Task 3, tp_link (rd_beat, the ARGX pair, the ordinal check)

- rtl/tp_link.vhd (every new generic and input defaults to today's behaviour): (a) `rd_beat`, the
  whole RX beat at rd_addr / W with rd_data's two-cycle latency; (b) the argmax pair: argx_send /
  key / val / idx / exp16 in, argx_acked; ONE header-only ARGX chunk (TP_T_ARGX x"A5": w0[15:0]
  exponent, w1 key, w6 value, w7 global index), resent at T_RTO, failed over, frozen and re-sent at
  re-up exactly like a DATA chunk, outstanding for T_FATAL and for tx_idle; acknowledged by an ACK
  chunk with w5[6] and the key in w6 (w6 is zero on ACKs otherwise; DATA chunks do not carry it);
  the receiver latches the newest key (a key <= the latched one is a duplicate, re-ACKed) and shows
  argx_rx_*; (c) generic N_EXCH (0 = off): the sender checks every message and ARGX key's ordinal
  2*blk + slot (key bits 8:2, 1:0) against its own count 0..N_EXCH and latches ord_err (counter
  c_ord_err); a received ARGX whose ordinal is not N_EXCH also latches it; counters c_argx_tx /
  c_argx_rx. (d) CYC_PER_US already a generic; the generator driving it is Task 7's.
- Ruling: rd_data stays 32-bit and rd_beat is ADDED (the plan said widen rd_data). Why: no change
  to the existing read path or its M9 teeth; the copy engine reads rd_beat. Cost if wrong: none.
- Ruling: the ordinal check is on the SEND side (plus ARGX receive = N_EXCH), not on RX release.
  Why: the peer's ARGX can legally arrive before this die releases its last DATA message, so an RX
  order check across DATA and ARGX would raise false errors; a skipped step on the peer hangs the
  local rx_key wait and reaches T_FATAL anyway. Cost if wrong: a receive-side skip shows as FATAL,
  not ord_err.
- Bench (sim/tp_link_bench.vhd): DUTs at N_EXCH = 2*NBLK (every case refuses a latched ord_err);
  every word read back is also checked in its half of rd_beat; ARGX mode (slot-2 steps as pairs with
  value/index/exponent from the PRBS of (epoch, key, die), checked against the peer's); new cases
  C12 ARGX under 20% drops and 10% bursts (5 pairs each way, 11 ARGX frames sent for 10 accepted),
  C13 a captured ARGX replayed into the next epoch (refused as stale, the real pair taken), C14 both
  sequencers skip step 2 (ord_err latched on both, count 1/1). CHECK_MASK default 127 (bit 5 ARGX
  checks, bit 6 C14's check). Channel model: cap_typ (default DATA).
- MEASURED (GHDL --jobs 1): sim/regress.sh --only tb_tp_link (scratch/tp1/tl3/gate_tplink): OVERALL
  PASS 4 (tb_tp_link 176 checks, 14 cases, was 106; _2l 61; _7l 61; _full 50).
  sim/mutate_tp_link.sh from a snapshot of the working tree (scratch/tp1/tl3/mtl/
  mutate_20261205_060148_1841152): rows=29 mismatches=0. The 22 existing rows unchanged in outcome;
  new: M11 ARGX never acknowledged KILLED (C12 times out: a gate kill); M12 rd_beat words swapped
  KILLED (payload oracle, C1 onward); M13 ordinal check disabled KILLED (C14); M14 epoch check
  skipped for ARGX KILLED (C13 value and stale counter). Attribution: A6 M12 with the payload oracle
  off, A7 M13 with C14's check off, A8 M14 with the ARGX checks off: all SURVIVED, as declared.
- NOT DONE: the 128-to-64 gearbox, copy engine and lane FIFOs are Task 4's (the wrapper); timing of
  the ARGX path at 200 MHz is Task 8's (Vivado).

## 2026-12-05 (seventh agent): phase 3 Task 4, the card link wrapper (rtl/tp_card_link.vhd)

- rtl/tp_card_link.vhd: one tp_link (one clk_core domain) plus, per Aurora core (8, core k on GT
  channel 2k), an async_fifo per side (65 b, FAST_POP; TX clk -> aur_tx_clk(k), RX aur_rx_clk(k)
  -> clk, RX overflow a sticky per-core flag, channel_up registered in its own domain then 2FF);
  the role mux (cfg_role latched at start; role 0 TX 0,2,4,6 / RX 12,14,8,10, role 1 the reverse;
  a role change while running is refused, wrapper error bit 5); lane masks (latched; a masked lane
  is down to tp_link, its TX beats dropped, its RX beats never delivered) and live per-core resets
  (core_rst_o, lanes forced down); the TX gearbox (below); the RX copy engine (below); dn_coinc;
  the counter page (cp_addr -> cp_data, map in the file); SOAK.
- tp_link (Task 3's file, additive): `fill_bwe` / `fill_baddr` / `fill_beat`, a whole 64-bit beat
  per cycle, one write per word RAM per cycle (fill_we's 32-bit path unchanged). MEASURED after:
  `regress.sh --only tb_tp_link` OVERALL PASS 4 (scratch/tp1/tcl/gate_tplink). mutate_tp_link.sh
  NOT re-run (no tagged line touched; the intake is exercised by tb_tp_card_link, whose W4 kills a
  dropped beat).
- Ruling (gearbox width): the tap reaches tp_link through the new beat-wide fill port, 2 cycles
  per 128-bit group, not the 32-bit fill (4 cycles per group). Why: the plan's "at most 640 cycles"
  lag holds only at 64 bits/cycle; at 32 bits a burst drain of 640 groups leaves ~1,920 cycles
  (9.6 us x 128 exchanges = 1.2 ms/token, ~2.5%, DERIVED) exposed. Cost if wrong: three ports on
  tp_link, defaults inert.
- Ruling (gearbox structure): a 2-slot x TPNG staging RAM whose elements carry a PHASE bit; groups
  stream to tp_link in order as soon as all 8 phase bits match, msg_ready after tap_done, the phase
  flips to free the slot, `start` scrubs (2*TPNG cycles). Contract: each element written exactly
  once per message (the A drain does that); a group incomplete 4 cycles after tap_done is emitted
  and latches gb_err (wrapper error bit 2), never a hang. Why: handles single-element writes in any
  order without a read-modify-write, and drains while the A job is still writing. Cost if wrong:
  a TX job that writes an element twice would send its first value (visible only by value: Task 6's
  pair bench and D5's residual CRC).
- Ruling (copy start): the copy starts only when tp_link shows the WHOLE message committed
  (rx_done), not per chunk as Fable's 4.6 us estimate assumed. Why: tp_link exposes no per-chunk
  commit bitmap and Task 3's verified read port stays as it is. Cost: up to one chunk more exposed
  per exchange than D1's figure (~256 cycles = 1.3 us x 129 = ~0.17 ms/token, ~0.3%, DERIVED);
  recoverable with a bitmap output later.
- Ruling (ARGX hold): the wrapper holds an ARGX until every message tapped before it has been
  handed to tp_link (staging empty, emitter idle), and argx_acked is low while it holds. MEASURED
  reason: the first runs latched ord_err on both dies (C1-C4) because the peer's last message was
  copied, and the model sent ARGX, while our own last message still sat in staging behind busy TX
  buffers; tp_link's ordinal check then saw ordinal N_EXCH before N_EXCH-1. Cost if wrong: none
  found (the hold is bounded by the staging drain).
- Ruling (release): tp_link rx_release stays at rx_free (VEC_RES3's done), as the plan says, issued
  only with no read in flight (rx_key is also the read port's key).
- Interface for Task 6 (llama_top under TP_LINK): tap_we/slot/gaddr/be/data as today's tp_tx_*
  plus tap_done with tap_key (the XID key, ordinal 2*blk+slot), tap_exp (32 b, sign-extend) and
  tap_rcrc; tx_free(slot); rx_arm (key, slot; 2-deep, rx_arm_ready) as early as the key is known;
  rxm_we/rxm_wa (slot*TPNG+group)/rxm_wd (128 b) into llama_top's rxm; rx_set(slot) one cycle AFTER
  the last rxm write, with rx_set_exp/rx_set_rcrc; rx_free(slot) at VEC_RES3's done; ARGX ports
  as tp_link's. rx_set is a PULSE: llama_top must hold rx_valid as a level (the bench's first run
  missed a pulse that landed while the die was still tapping).
- Bench sim/tb_tp_card_link.vhd (gate row; name contains no other row's name and is not contained
  in one): two wrappers, die 0 role 0 and die 1 role 1 with the same generics, clk_core 200 MHz and
  200 MHz - 100 ppm, A->B lanes 161.13 MHz, B->A lanes +100 ppm, through the wrappers' own
  async_fifos and eight tp_link_chan_model lanes (only the measured directions wired). TPNG 32,
  CHUNK_BEATS 16 (4 chunks), NBLK 2 (N_EXCH 4), NPOS 4. Tap writes in three orders (burst; random
  group order of single-element writes with junk in disabled lanes; groups with gaps). Oracle: at
  rx_valid the bench's own rxm (built only from rxm_we writes) equals the PEER's PRBS message
  regenerated from the key this die armed, plus exponent, residual CRC and the ARGX fields; no rxm
  write between rx_set and rx_free. Cases C1 clean 4x4, C2 burst errors / drops (per-lane rates
  ordered like the measured BERs, scaled up: ESTIMATE, not the measured rates), C3 masks, C4 dead
  lane + 100 us down + 1 us downs (coincident pair 2 us apart, one isolated) with exact dn_coinc and
  fall counts, C5 SOAK on both dies (3 positions, bursts on).
- MEASURED (GHDL --jobs 1, scratch/tp1/tcl): `regress.sh --only tb_tp_card_link` OVERALL PASS 1
  (gate_tpcl); the row: PASS checks=123 cases=5 delivered=240, 14 s wall, 135 MB peak RSS, 292 us
  simulated. tap_done -> msg_ready lag max 47-65 cycles per die per case at TPNG 32 (bound DERIVED
  ~2*TPNG + a few for a burst). Link counters per case: C1 0 RTO / 0 failover / 0 CRC; C2 die 0 2
  RTO, 20 CRC/framing, die 1 9 RTO, 3 CRC; C3 die 0 1 failover, 1 CRC/framing (no fault injected:
  a frame truncated at the epoch boundary, the previous case's heartbeats cut by run_start; benign);
  C4 die 0 2 failovers, die 1 1. SOAK c_soak_ok 15 = 3 x (N_EXCH+1), c_soak_bad 0 on both dies.
- MUTATION TABLE (sim/mutate_tp_card_link.sh, expectations declared before the run;
  scratch/tp1/tcl/mut/mutate_20261205_070819_2179183): rows=16 mismatches=0.
  W1 rx_set one chunk early KILLED (oracle: 88/95 message mismatches; 122 rxm writes into a set
  slot); W2 copy before commit KILLED (deadline, oracle 136 mismatches); W3 masks ignored KILLED
  (94 / 100 frames on masked TX lanes, 16 commits on the masked RX lane); W4 gearbox drops the odd
  beat KILLED (512 mismatches per die per case); W5 role mux stuck at role 0 KILLED (0 of 20
  delivered, deadline); W6 dn_coinc window 0 KILLED; W7 SOAK checker on its own stream KILLED.
  Attribution: A1 W1 with bits 0,1 off SURVIVED; A2 W2 with the oracle off still KILLED (releasing
  an uncommitted message: liveness / protocol), A2b W2 with bits 0,3,5,6 off SURVIVED; A3 W3 mask
  checks off SURVIVED; A4 W4 both value oracles off SURVIVED; A5 W5 with liveness, dn_coinc and
  SOAK off SURVIVED; A6 W6 SURVIVED; A7 W7 SURVIVED.
  W7 is an extra row (the SOAK checker's teeth). First table run (mutate_20261205_065756) was
  stopped at A1: the bench's delivery sentinel then counted only value-correct messages, so A1 died
  by the sentinel (a check that passed for the wrong reason); fixed to count arrivals, values stay
  bit 0's; rxm-write checks made per case.
- check_elab_rows ELABROWS PASS (no llama_top generic added).
- Trap hit (mine): `pkill -f` used to stop the first mutation run; it killed the agent's shell and
  left the GHDL orphaned (killed by PID after). CLAUDE.md forbids it; do not repeat.
- NOT DONE: Task 6 (see the next entry's ruling); Task 8's OOC timing of tp_link + this wrapper
  (the phase-bit staging RAM is 8 columns of 17 bits with separate enables: ESTIMATE 8 RAMB36 at
  TPNG 640, and the soak's 128-step PRBS and the dn_coinc loop are unmeasured paths at 200 MHz);
  16 lane FIFOs (8 cores x 2 sides; one image serves both roles) rather than the plan's 8-10.
- Ruling: Task 6 is NOT started by this agent. Why: it edits llama_top (9.3k lines, every
  tb_llama_top row), regenerates the card top, needs the base bench's weight model re-keyed by
  (tensor, half, row) before the pair bench has a reference, and its pair bench is ~2x 458 s per
  run; this agent's remaining context could not hold it to the standard the plan sets, and a half
  edit of llama_top would sit in the shared gate. Cost: Task 6 waits for its own track; Task 4's
  interface above is its input. Task 8 can start now (Vivado lane).

## 2026-12-05 (eighth agent): phase 3 Task 6, llama_top TP_LINK, the re-keyed image, the pair bench

STOPPED ON MEMORY (the brief's rule: MemAvailable below 3 GB).  MemAvailable was 2.09 GB when the
first pair run started (08:00) and 1.95-2.2 GB during it; the main session's card build holds the
box (vivado 18.6 GB RSS, swap 21 GB used).  This agent's GHDL was 0.42 GB of it (ghdl-mcode RSS
at ~2 min).  The pair run was killed by PID (/proc/PID/exe = /usr/bin/ghdl-mcode) at 32.9 us of
simulated time; nothing after that was run.  Everything below is committed; the NOT DONE list at
the end is exact.

- THE TRAP FIXED FIRST (re-keyed weight image).  tools/gen_tp_wkey.py writes one `key woff soff
  wmod smod` line per step (key = crc32(tensor name) mod 65521 + 1, half names distinct; woff /
  soff = the job's first row as weight / scale beat offsets, tile-major); tb_llama_top's
  WKEY_FILE serves every A read `wwordk(port, key, beat + off)` instead of the per-step address.
  Six committed files sim/llama_top_wkey_{tp,tp3_d0,tp3_d1}[_tie]_b4a2h64.txt, pinned byte for
  byte and checked for meaning (every die step's (tensor, row) has phase 1's key and offset; die
  1's LM window starts 32 weight / 16 scale beats into phase 1's job) by tools/test_tp_wkey.py
  (2 pass).  `--lm-tie` sets wmod / smod on output.weight so rows 64..127 repeat rows 0..63:
  every token's best logit ties across the dies (the tie mutant's stimulus).
- REFERENCE (MEASURED, GHDL --jobs 1, scratch/tp1/t6_ref1): tb_llama_top_tp on the re-keyed image
  with SMP_EN on: `--only tb_llama_top_tp` OVERALL PASS 1 FAIL 0, 7:42 wall, 190,692 kB max RSS
  (/usr/bin/time -v over regress); 16 three-operand adds, 0 tap disagreements, err_tp 0, logits
  holes 0, degenerate residuals 0; R_X(0) = -18802, hash(R_X) = 90522 (was 4398 / 75313 on the
  per-step image: NOT the reference); token ids 123 (token 0) and 88 (token 1), both in die 1's
  window.  Run 0's lines (`id R_X(0..63)`) committed as sim/llama_top_tp_rxref_b4a2h64.txt and
  now pinned by the row itself (RX_REF default), so phase 1's row keeps the pair's reference
  honest.  TIE reference (scratch/tp1/t6_reftie, a snapshot with WKEY = the tie keys): PASS 1,
  ids 50 and 30 (lower half, as the first-max rule must give), R_X identical to the non-tie
  reference element for element (the tie touches LM rows only): sim/llama_top_tp_rxref_tie_b4a2h64.txt.
- rtl/llama_top.vhd TP_LINK (default false; refused without TP_RES3 or SMP_EN, with TP_EMU or
  the TP_SIM stimuli): 28 `tpl_*` ports (the wrapper's face, inputs idle by default); rxm written
  only by tpl_rxm_* (whole groups); rx_valid set by the tpl_rx_set PULSE and held as a level with
  the exponent and residual CRC; tpl_rx_free a pulse at VEC_RES3's done; an RX job refused into
  err_tp; the RX copy armed (key, slot) at the TX job's issue, the TX message stamped with the
  same key (pos << 9 | blk << 2 | slot); the TX job's A start held in S_GO while
  tpl_tx_free(slot) is low; the residual CRC-32 (reflected 0xEDB88320) over every VEC_RES3 write
  (enabled lanes, write order) and its exponent, sent with the next message and compared at the
  next VEC_RES3 accept with the peer's, latching tpl_diverge / tpl_div_key; the END_TOKEN hold:
  ARGX (best raw value, GLOBAL index = local + tpl_row_base, exponent) sent at end_req, the
  peer's of the same key merged (larger value, tie to the lower global index), published on
  smp_token, end released; exponents that differ, or tpl_fatal during the hold, set err_tp.
  smp_base starts at tpl_row_base so die 1's logits carry vocabulary indices.
- rtl/seq_desc_fetch.vhd: generic END_HOLD (default false) and ports end_req / end_rel (default
  '0'): an END_TOKEN with flag bit 7 holds S_TOKDONE until end_rel; abort ends it (ERR_ABORT).
- rtl/fk33_llama_top.vhd and sim/tb_fk33_cardtop_ident.vhd regenerated by tools/gen_cardtop.py
  (no GENSTAMP block: its only inputs are rtl/llama_top.vhd and sim/tb_llama_top.vhd; exit 0;
  --check OK).  gen_cardtop.strip_tpl_ports turns the 28 tpl ports into internal signals (inputs
  keep their idle defaults), so the card top's port list and the generated card wrapper are
  unchanged; the bench map drops the tpl lines.
- sim/check_elab_rows.py: TEMP_EXEMPT TP_LINK (fk33_llama_top) and END_HOLD (seq_desc_fetch),
  both ending at Task 10's d_tp3 row.  MEASURED: ELABROWS PASS (77 names, 51 never-synthesised
  arms all accounted).
- sim/tb_llama_top.vhd: WKEY_FILE, RX_DUMP / RX_REF, TP_LINK / TP_DIE / TP_ROW_BASE / link
  timers, aur_* ports and clk_o / done_o / fail_o; under TP_LINK the wrapper is inside the bench
  (TPNG 8, CHUNK_BEATS 4, N_EXCH 8, CYC_PER_US 1000, started once after run 0's reset), the third
  operand shadow is the wrapper's rxm writes, the degenerate-residual gap uses the slot's
  rx_set exponent, logits holes are counted on this die's rows only, and the wrapper's sticky
  errors and tpl_diverge fold into the verdict.
- sim/tb_llama_top_pair3.vhd (the pair; generics LM_TIE, RXREF_ON, D0_TBL for part 3; faults:
  bursts on cores 1 and 5, drops on 2, 10% ACK drops on all, one 4 us RX down on core 0 at 20 us,
  each refused if it did not happen).  sim/run_tp1_rows.sh --pair [GEN=VAL ...] (gate + both
  dies' C checks + flipped control).  sim/mutate_tp1.sh --part3 (table below, expectations
  declared in the script before any run).
- PAIR FIRST RUN (MEASURED, partial): elaborated and ran; both dies passed exchanges 0-5 of token
  0 over the faulted link (B ordinal 1 at 22.2 us and C's block-3 job at 32.9 us on both dies, no
  error, refusal or assertion in the log) before the kill.  NO verdict.
- Ruling: the pair bench is sim/tb_llama_top_pair3.vhd, not the plan's tb_llama_top_tp3pair.vhd.
  Why: `--only` is a substring; `--only tb_llama_top_tp` (run_tp1_rows.sh --tp-only, mutate part
  2's GATE regex `PASS 1 +FAIL 0`) would also run the pair.  Cost: none.
- Ruling: the END_TOKEN hold lives in seq_desc_fetch (END_HOLD), not as a tok_done mask in
  llama_top.  Why: only the walker sees END_TOKEN's flags (it starts no unit, so nothing is
  issued), and a mask would let tok_done_i reach tokp / B / C before the merge.  Cost: one more
  generic on a verified unit, inert at its default (its rows NOT re-run, below).
- Ruling: the best VALUE is tracked in llama_top beside sampler_stream by its own rule (first
  candidate, strict >), rather than adding a port to rtl/sampler_stream.vhd.  Cost: a 32-bit
  register under TP_LINK.
- Ruling: under TP_LINK `go` no longer clears rx_valid.  Why: the peer may be ahead and land the
  next token's exchange-0 partial before this die's go; clearing it would deadlock both.
- Ruling: the TX start gate is in the real A adapter's S_GO only (the A_BEHAV adapter is not
  gated; a card with A_BEHAV and TP_LINK is not a planned shape).
- Ruling (declared expectations, part 3): P6_free_at_accept (phase 3 form: the credit returned at
  the accept) and T1 (TX start gate removed) are predicted EQUIVALENT, i.e. SURVIVED, by the
  exchange's dependency chain: the slot's next message (k+2) needs the peer's add k+1, which needs
  this die's message k+1, which is tapped only after add k's done; and message k must be emitted
  from the wrapper's staging (whose emitter itself waits for tp_link's tx_free) before the peer
  can deliver k+1.  The plan's "resend carries the wrong message" hazard is absorbed by Task 4's
  staging + emitter gate.  To be confirmed by the runs, not by this argument.

  Declared part 3 table (sim/mutate_tp1.sh --part3; NONE RUN): P0_clean PASSES; P5_no_rx_barrier
  KILLED_GATE (accept assertion); P5b KILLED (value / RX_REF); P6_free_at_accept SURVIVED
  (equivalent); T1_tx_gate_removed SURVIVED (equivalent); T2c_tie_clean PASSES; T2_tie_reversed
  KILLED_GATE (RX_REF id); T2a (tie reversed, no tie) SURVIVED (attribution); T3_end_hold_removed
  KILLED_GATE (RX_REF id); T3a (same, RX_REF off) SURVIVED (attribution); T4c_rx_job_clean
  REFUSED; T4_rx_job_accepted NOT_REFUSED.
- NOT DONE (exactly): (1) the pair's verdict and both dies' C checks (`REGRESS_SCRATCH=<dir> bash
  sim/run_tp1_rows.sh --pair`, ~10-15 min ESTIMATE, 0.42 GB+ RSS MEASURED at 2 min: run it when
  MemAvailable >= 3 GB); (2) mutate_tp1.sh --part3 (12 runs); (3) every gate row on the final
  tree: `--only tb_llama_top` (all tb_llama_top* rows incl. the pair), `--only tb_fk33_cardtop`,
  `--only tb_tp_card_link`, `--only tb_tp_link`, and the seq_desc_fetch rows (`--only tb_seq_desc`
  and the seam rows that instantiate it), because llama_top, seq_desc_fetch, tb_llama_top and the
  generated card top / ident bench all changed; the only row run on the edited RTL is
  tb_llama_top_tp (PASS above, with the 3-column key reader; the 5-column reader and the RX_REF
  default landed after it); (4) Task 10's d_tp3 elaboration row (ends the TEMP_EXEMPTs); (5) the
  D5 CRC has no mutant yet (a CRC that ignores one lane, or compares the wrong slot, would only
  show on a divergence: a pair variant that perturbs one die's partial is the stimulus).
- Python (MEASURED, this tree): tools 957 pass; hw/fk33/test_gen_fk33_card.py + hw/jc/card 637
  pass, 4 fail (the same four test_exactly_once rows as the fifth agent's run: "another Vivado is
  already running", the live card build; environmental).
- PAIR FIRST RUN, the captures it flushed before the kill (MEASURED, ref/seq_vec_res3_vec.c
  --check on scratch/tp1/t6_pair1/cap_d{0,1}.txt): 5 three-operand adds per die (token 0,
  exchanges 0-4), 0 wrong on either die (RES3_CHECK_FAIL only for "too few three-operand cases",
  the cut-short run).  Not a verdict: no R_X / id comparison was reached.
- PAIR MISMATCH ROOT-CAUSED (2026-12-05, docs/debugging/2026-12-05_tp3-pair-rx-mismatch.md): the
  pair computed another function (ids 44 / 29 vs 123 / 88) because `--stamp sched` stamps each A
  job's w_exp / out_shift from the STEP INDEX, and the die programs' steps are not phase 1's (28
  of die 0's 35 A jobs and all 35 of die 1's stamped differently; the first divergent value is
  die 1's blk.0.attn_qkv.h1 rows 0-63: mantissas equal, exponent 5 vs 8).  The link, the RX
  slot, the add and the merge were correct.  After the fix the pair PASSES (TP1_PAIR_PASS: both
  dies ids 123 / 88, R_X equal element for element, R_X(0) -18802 hash 90522, C check 16 / 16 per
  die, 0 wrong) and `--only tb_llama_top_tp` PASS 1.  Part 3 mutation table NOT run.
- Ruling: under `--tp-die` with a step-index stamp (`sched` / `seq_tbl`), an A job takes w_exp /
  out_shift from the single-die emulation step that runs the same tensor's rows
  (tools/gen_layer_program.py tp_die_stamp; same keying as gen_tp_wkey.py), and phase 1's table
  and reference stay as they are.  Why: the pair's oracle IS phase 1's row; re-stamping phase 1 by
  tensor instead would change the committed reference, its tie variant and every number pinned
  on them, for no gain in what the pair proves.  Cost: a die table's stamps depend on the
  emulation plan of the same shape (a die A job with no emulation counterpart is refused).
  Test with teeth: tools/test_tp_program.py::test_tp3_die_tables_stamp_like_phase1 reads the
  committed tables; it failed on the old ones (28 / 35, 35 / 35) and passes on the new.

## 2026-12-05 (ninth agent): phase 3 Task 7, card integration (part 1: knobs, CAPS, host, checks)

- MEASURED (Vivado 2023.2 IP generation only, no hardware; scratch/tp1/t7/ipgen, run while no other
  Vivado was present): a single-lane TX/RX_Simplex Aurora 64B66B core at the card's configuration on
  GTYE4_CHANNEL_X0Y2 (the second channel of quad X0Y0), SupportLevel 1 and SupportLevel 0.
  (1) OPEN ITEM 1 ANSWERED: the core has ONE user clock, `user_clk_out` = its clock module's output
  from the GT's TXOUTCLK (lane 0's, `aur_*_support.v`: CLOCK_MODULE .CLK(tx_out_clk) -> USER_CLK),
  used by both the TX and the RX simplex sides (the RX side crosses inside the core, CBCC).  So
  aur_tx_clk(k) = aur_rx_clk(k) = that core's user_clk_out; it is NOT a recovered clock, and every
  core's user clock is the same frequency (all QPLLs take the one gtg_clk).  (2) NEW, NOT IN THE PLAN:
  SupportLevel 1 puts a GTYE4_COMMON (QPLL) inside every core (C_PLL_TYPE LCPLL; 165 GTYE4_COMMON
  mentions in the SL1 netlist, 0 in the SL0 one).  Channels 0..14 even are TWO cores per quad and a
  quad has ONE COMMON site, so eight SL1 cores cannot place.  The SL0 core takes the quad's QPLL
  (`gt_qpllclk_quad1_in`, `gt_qpllrefclk_quad1_in`, `gt_qplllock_quad1_in`, `gt_qpllrefclklost_quad1`,
  `refclk1_in`) and its clocks (`user_clk`, `sync_clk`, `mmcm_not_locked`) as inputs, which the SL1
  core of the same quad exports (`gt_qpll*_quad1_out`, `gt_refclk1_out`, `user_clk_out`,
  `sync_clk_out`, `mmcm_not_locked_out`).  So the card needs, per quad q, an SL1 core on channel 4q
  and an SL0 core on 4q+2 sharing its COMMON and its user clock: FOUR user clocks, one per quad.
  (3) aurora_cfg.tcl's C_GT_LOC mapping (`C_GT_LOC_<row+1> = lane+1`) is wrong for a core that does
  not start at row 0: X0Y4 refused it (IP_Flow 19-3461 "C_GT_LOC_5 valid values 5, X"); X0Y2 took it
  and read back C_GT_LOC_1=1, C_GT_LOC_3=X while the generated XDC placed the channel at
  GTYE4_CHANNEL_X0Y2 (from C_START_LANE).  The card's existing X0Y0 core is unaffected.
- MEASURED (PROVENANCE.txt of jccard_n1a, jccard_n2a, jccard_ip5, jccard_tp1a, jccard_tp1b):
  EVERY Jungle Cat card is built at clk_core_mhz=125 (A at 400 on aclk_a, B at 200 on bclk), and the
  phase 1 TP card closed at WNS +0.033 ns on clk_core at 125 MHz.  The plan's D1 floor (clk_core >=
  166, implemented below as briefed) assumed clk_core 200.  CONSEQUENCE: a JC_TP_LINK card is refused
  at the card's measured clock, and closing clk_core at 166 is a large unmeasured timing step.  The
  floor's premise also looks too strong: the RX lane FIFO is fed by the PEER's tp_link, which emits
  at most one beat per ITS clk_core cycle (the same bitstream, the same nominal clock), so the
  long-term RX rate is bounded by clk_core, not by the 161.13 MHz user clock; the burst above that is
  bounded by the peer's TX FIFO depth (a down-time backlog drained at 161.13).  NOT VERIFIED (no bench
  at clk_core < user clock exists: Task 4's ran clk 200 vs lanes 161.13).  Ruling: the floor stays as
  briefed (it refuses visibly; removing it could build a card that overflows silently); the question
  is the main session's before Task 11: either close clk_core >= 166 on the TP2 card, or lower the
  floor after a tb_tp_card_link case at clk 125 / lanes 161.13 with RX depth >= TX depth + margin
  passes (and record that ruling here).
- Knob JC_TP_LINK=1 (gen_jc_card.py tp_link(): needs JC_TP_LEVERS=1, refuses JC_CLK_CORE_MHZ < 166;
  stamped only when set; jc_card_env adds FK33_TP_LINK=1; load_pcieep passes FK33_TP_LINK through the
  JC import marker; gen_pcieep.py refuses FK33_TP_LINK outside that import like FK33_TP_LEVERS).
  gen_fk33_card.py FK33_TP_LINK=1 (needs FK33_TP_LEVERS=1): TP_LINK => true INSTEAD OF TP_EMU,
  TP_RES3 and A_N_JOBS 612 as phase 1; stamped only when set.
- Seam: rtl/fk33_seam.vhd CAP_TP3 (natural, default 0) -> CAPS_FLAGS bit 9 OR'd at the read;
  gen_jc_card seam_tp_lines sets CAP_TP3 1 (and reads it back) under JC_TP_LINK, with phase 1's
  windows (REL_ENT 1024, DESC_WORDS 8192) and CAP_TP 1 kept: phase 3 programs are 985 / 986 steps and
  599 / 600 A jobs (MEASURED by build_plan, now pinned by test_tp_link_seam_windows_hold_both_dies_
  phase3_programs).  server/fk33_seam.h FK33_CAP_TP3; tools/check_seam_regs.py CAPS:TP3 row (its
  FK33_CAP_ regex now admits digits: it read no TP3 before).
- Host: server/pl_backend.c pl_open refuses, before writing anything, a phase 3 program (an END_TOKEN,
  opcode 7, carrying FLG_TP) on a card without CAP_TP3, a program without it on a card with it, and
  an RX job (opcode 0, FLG_TP, dst 0xFF) on a CAP_TP3 card.  Ruling: the phase 3 marker is the
  END_TOKEN hold, not the ordinal stamp.  Why: phase 1's FLG_TP jobs carry ordinal stamps too (2g+s
  at doubled ranges), so an ordinal test cannot tell the phases apart; the END_TOKEN hold exists only
  in phase 3 (gen_layer_program emits it only under --tp-die).  MEASURED: SEAM_SELFTEST PASS 244
  checks (T19, 8 cases); mutants (scratch/tp1/t7/srvmut) `off` 4 fails, `norx` 1, `opmask` ((op&7)==7)
  1, `anydst` (any FLG_TP A job is an RX job) 2: all KILLED.
- run_card.sh: JCCARD_TP_LINK line, refusals (needs JC_TP_LEVERS, clk >= 166, 0/1), the
  JCCARD_TP_LINK_PLAN line (replaces phase 1's JCCARD_TP_PLAN under the knob), FK33_TP_LINK=1 into
  gen_fk33_card, `-u FK33_TP_LINK` on both generator commands, jc_tp_link in PROVENANCE, and the knob
  in the resume refusal list.
- build_card.tcl: JC_TP_LINK from the BD GENSTAMP (refused without JC_TP_LEVERS or below 166 MHz),
  phase 1's TP_EMU row skipped under it, jccard_levers.tcl jccard_tp_link_checks (fk33_llama_top
  TP_LINK 1 and TP_EMU not 1; tok_loop HAS_LINK 0 in every elaboration, at least one; tp_card_link
  NCORE 8, N_TX 4, N_RX 4, CYC_PER_US = clk_core; off: TP_LINK not 1, no HAS_LINK 0, no tp_card_link)
  before the levers refusal, JCCARD_TP_LINK_LOG_OK.  Tests on REAL traces (the phase 1 top and
  jccard_tp1b's jcc_tok_0.vds, new fixture testdata/vds_jccard_tp1b_tok.txt) with each bind its own
  check, and the unanchored-module-regex mutant refused (control passes).
- Identity pins (MEASURED in a detached worktree of efcabcaf through its own helpers): the phase 1
  card wrapper jc27_tp 64930de9394fc6df; the phase 1 BD outputs tcl bdf2376818d71653, xdc
  a136cb8423461fd0, top 3ac7f5d78d0e2a20; every earlier pin still passes with JC_TP_LINK unset or 0.
- Tests (MEASURED): hw/jc/card + hw/fk33/test_gen_fk33_card.py 666 pass, 4 fail (test_exactly_once:
  "another Vivado is already running", PID 2619405 = the Task 8 OOC run; environmental).
  check_seam_regs 0 refused.  Dry run (JC_TP_LEVERS=1 JC_TP_LINK=1 on the N2 knob set, --clk-mhz
  default 200): rc 0, `JCCARD_TP_LINK JC_TP_LINK=1`, `JCCARD_TP_LINK_PLAN model=QWEN38_27B_TP2
  generics=TP_RES3:1,TP_LINK:1,TP_EMU:absent,A_N_JOBS:612 seam=DESC_WORDS:8192,REL_ENT:1024,CAP_TP:1,
  CAP_TP3:1 aurora=8 channels=0,2,4,6,8,10,12,14 tok=HAS_LINK:false check=every_occurrence(refuse)`.

## 2026-12-05 (ninth agent): phase 3 Task 7, part 2: the card's link cell rtl/jc_tp_top.vhd

- rtl/jc_tp_top.vhd (hand-maintained; the BD module reference `tpl`): tp_card_link (N_TX 4, N_RX 4,
  NCORE 8, CYC_PER_US = generic CLK_MHZ) + an AXI4-Lite register slave s_ctl (4 KB; map in the
  file's header: ID, GEN, CTRL START/SOAK/LINK_RST/PMA_INIT, ROLE, EPOCH, TX_EN, RX_EN, CORE_RST,
  T_HB / T_RTO / T_FATAL in aclk cycles with reset values 2 us / 20 us / 100 ms, SOAK_N, ROW_BASE,
  STATUS, DIV_KEY, CP_ADDR / CP_DATA, LINK) + the eight cores' reset_pb and the common pma_init,
  synchronised into init_clk and held while gtg is unlocked (rtl/jc_tok_top.vhd's form).  Ports: the
  card face under the llama_top names (tp_tx_*, err_tp, the 28 tpl_* as std_logic_vector) and, per
  core k, aur<k>_user_clk, m_axis_tx<k>_*, s_axis_rx<k>_*, aur<k>_tx_up / rx_up / reset_pb.
- Ruling: the host registers live in this cell on a new axil2eng MI (planned base 0x30000), not in
  tok_loop's s_ctl or the seam.  Why: rtl/tok_loop*.vhd are the pcont track's and the seam is
  llama_top's protocol; a separate 4 KB page costs one MI.  Cost if wrong: Task 9 writes another
  page (jc_ctl offsets only).
- Ruling: ROW_BASE is a host register (0 on die 0, 120,960 on die 1), not derived from ROLE.  Why:
  the LM split row is the program's (gen_layer_program --tp-die) and belongs with the program; a
  constant in the bitstream would bind the card to one split.  Cost if wrong: a host that forgets
  it gets die 1 ids off by 120,960, which the cross-die id compare (Task 9) refuses.
- MEASURED (GHDL --jobs 1, a git-archive snapshot of HEAD + the two new files,
  scratch/tp1/t7/gate_tpt): `regress.sh --only tb_jc_tp_top` OVERALL PASS 1 (TB_JC_TP_TOP PASS
  checks=71, 1 s).  Mutants (scratch/tp1/t7/gate_tpt/m_*.log), each FAIL 1 BUILD-ERROR 0, killed by
  the intended check: M1 T_RTO reset 2 us ("reset value at 0x024"), M2 per-core reset shifted one
  core, M3 write strobes ignored, M4 START never pulses ("running after START"), M5 LINK tx/rx
  swapped, M6 resets not held while gtg is unlocked ("resets while gtg unlocked").
  check_elab_rows ELABROWS PASS (no boolean generic added).

## 2026-12-05 (ninth agent): phase 3 Task 7, part 3: the card face, the eight cores, the checks

- The card face: tools/gen_cardtop.py now makes only the phase 1 RX observation ports (tp_rx_*, 6)
  internal; the TX tap (tp_tx_*, 7), err_tp and the 28 tpl_* stay PORTS of rtl/fk33_llama_top.vhd
  (regenerated, exit 0, `--check --bench` OK; tb_fk33_cardtop_ident unchanged).
  tools/gen_bd_wrapper.py gains `--omit-out PORT` (an output left open; inputs refused; unknown
  refused).  hw/fk33/gen_fk33_card.py reads the 36-port face from the card top and OMITS every one
  (`--omit` / `--omit-out`) unless FK33_TP_LINK=1, where it exports them (VN_W 14 and clog2(LANES) 3
  given as consts for the widths: tp_tx_gaddr 11 bits).  MEASURED: every hash pin in
  test_gen_fk33_card.py still passes (levers-off, every lever card, the phase 1 TP card
  64930de9394fc6df) and `gen_fk33_card.py --check` OK on the committed 9B wrapper; the TP_LINK
  wrapper exports exactly the 36 at rtl/jc_tp_top.vhd's widths, opposite directions (test).
  test_without_omit_the_b_clocks_are_exported's helper now drops only the --omit before a dropped
  port (it dropped every --omit token, leaving the face's port names as stray arguments).
- Ruling: the TP face goes THROUGH the card wrapper into a BD cell, not a tp_card_link instance
  inside fk33_llama_top.  Why: the host registers need an AXI-Lite slave on axil2eng, which a BD
  cell has and the card top has not; the face omission keeps every non-TP wrapper byte-identical.
  Cost if wrong: 36 BD nets and one module reference.
- rtl/jc_tok_top.vhd: generic HAS_LINK (default true, passed to tok_loop; tok_loop*.vhd untouched).
- gen_jc_card.py under JC_TP_LINK (link_lines cuts at the `aur` cell and emits tp_core_lines;
  tp_link_transform after idle_pwr_transform): tok HAS_LINK false (read back), its link inputs tied
  (user_clk from init_clk); `tpl` (jc_tp_top, CLK_MHZ = clk_core, GADDR_W 11, read back; its 17
  interfaces checked inferred); aurtp0..7 configured by aurora_cfg.tcl jc_tp_aurora_config (core k
  on X0Y<2k>, SupportLevel 1 on even k, 0 on odd, no C_GT_LOC), refclk MGTREFCLK0 of its own quad
  (read back), GT_SERIAL_TX/RX external as gt_tx<k> / gt_rx<k>, the SL1 cores' GT_DIFF_REFCLK1 as
  gt_refclk<q>; each SL0 core takes refclk1_in, user_clk, sync_clk, mmcm_not_locked and the four
  gt_qpll*_quad* pins from its quad's SL1 core (exactly one pin each side, else refused); every core's
  user clock is its quad's SL1 user_clk_out; channel_up, reset_pb, pma_init to tpl; every other input
  tied from aurora_ties.py (one tie per port on every core that has the pin), and an oracle refusing
  any core input without a net or a drp_mode other than Disabled; axil2eng NUM_MI 5, tpl/s_ctl at
  0x30000 (4K), segment count 5; after the card, the 36 face nets name for name (each pin present on
  both cells, else refused); module references +1.  jc_card_top.vhd: 32 GT data ports + 8 refclk
  ports; jc_card.xdc: the four refclk pins AK38 / AF38 / AD38 / AB38 (MGTREFCLK0P_124..127, MEASURED
  from Xilinx's BSDL; the test re-reads the BSDL as its oracle).  JC_TP_LINK with JC_IDLE_PWR is
  refused (Ruling: the idle-power rewrite and JC_GT_PD target `aur`, which a phase 3 card lacks;
  the phase 1 card was built without idle power, PROVENANCE jc_idle_pwr=(unset)).
- hw/jc/link/eco_aurora_gtg.tcl: ::JC_AUR_CELLS (a list) and ::JC_AUR_NCOMMON (exact count);
  build_card.tcl passes the four SL1 cells and 4.  NOT TESTED (needs a netlist).
- hw/jc/link/jc_link_timing.tcl: jlk_tp_clocks (each core's user clock from its rxf register; cores
  2q / 2q+1 on one clock; each a GTYE4_CHANNEL TXOUTCLK clock), jlk_tp_cdc (per core the FIFO
  pointers datapath-only + bus skew at min(aclk, user), the clear handshakes optional, ut_rst_s /
  ur_rst_s at the user period, s_t / s_r / s_o at aclk's, plus tpl's i_rpb1 / i_pma1 into init_clk;
  the set Task 8's OOC harness bounds), jlk_tp_allowed, jlk_tp_cdc_audit, jlk_tp_exc_audit.
  build_card.tcl under the stamp (::tplink, read once at the top from the BD's GENSTAMP with a regex
  anchored at both ends): the tok-link audit / bounds / post-route audit replaced by the TP ones
  (the bounds refused below 8 x 9 + 2), the report_cdc allowed list extended by jlk_tp_allowed, the
  TP sources added (TP_2008 VHDL-2008, jc_tp_top plain, read back), jcc_gt_loc_check through
  jccard_levers.tcl jccard_gt_loc_verdict (eight channels X0Y0..14 even and four COMMONs X0Y0..3;
  tclsh tests with teeth: a channel off the set, nine channels, a fifth COMMON, a quad without one),
  and `JCCARD_TP_LINK_OK` printed only after the post-route audit's refusal.  The vivado-side
  procs are NOT executed by any test (structural tests only), and the COMMON site names
  GTYE4_COMMON_X0Y<q> are an ESTIMATE until a placed netlist reads them.
- Stamp regex teeth: the test runs build_card's jcc_tp_link_on regex in tclsh on the REAL rendered
  phase 3 BD (1), the phase 1 BD (0) and the phase 1 BD with a comment mentioning JC_TP_LINK=1 (0);
  the unanchored mutant reads the decoy as 1.
- Tests (MEASURED): hw/jc/card + hw/fk33/test_gen_fk33_card.py 678 pass, 4 fail (test_exactly_once,
  the Task 8 Vivado; environmental).  Six test_jccard_post rows first failed on `$::tplink` in the
  post-route section (their tclsh stubs run that section without the head): the post-route reads
  are now `[info exists ::tplink] && $::tplink`, and the OK line names no full-flow-only variable.

## 2026-12-05 (ninth agent): phase 3 Task 7, part 4: gate rows, the 125 MHz link bench, what remains

- Gate rows (GHDL --jobs 1, git-archive snapshots): `--only tb_fk33_cardtop` OVERALL PASS 6 (the
  regenerated card top with the TP face as ports; scratch/tp1/t7/gate_ct, gen_fk33_card --check OK
  in the snapshot); `--only tb_jc_tok_top` PASS 2 (HAS_LINK generic, default true); `--only
  tb_jc_tp_top` PASS 1 after dropping jc_tp_top's unused `use work.tp_link_pkg.all` (the module-
  reference top is compiled as plain VHDL in the card build; it now names no VHDL-2008 package);
  seam rows earlier (`--only tb_tp_capacity` PASS 2, `--only tb_fk33_seam` PASS 1).
- MEASURED, the floor question (scratch/tp1/t7/tcl125: tb_tp_card_link copied with BOTH dies'
  clk_core at 125 MHz (+-100 ppm) and CPU 125, the lanes still 161.13 MHz +-100 ppm, LFIFO_DEPTH 64,
  NOT committed): 122 of 123 checks pass, including every value oracle, the rxm-write checks, SOAK
  and the per-case "no fatal / abort / protocol / wrapper error" check, whose wrapper-error bit 6 is
  the RX lane FIFO overflow.  The one failure is C2's counter expectation on die 1
  (`c_argx_tx 5 = 4`: one ARGX resend under C2's injected drops, an exact count the 200 MHz run
  happened to meet), not an overflow.  This supports the rate argument in part 1 (the peer's
  tp_link, at the same clk_core, cannot feed a lane faster than it drains) but at the bench's small
  shape (CHUNK_BEATS 16, TPNG 32), not the card's 256-beat chunks.  The floor stays (part 1's
  ruling); the main session's options before Task 11 are unchanged, with this as evidence.
- NOT DONE (exactly):
  (1) Open item 1's remaining IP checks: Aurora cores generated with jc_tp_aurora_config (no
      C_GT_LOC) on X0Y4 (SL1, quad 1), X0Y10 and X0Y14 (SL0), to read their generated LOCs and the
      SL0 pin names in quads 1-3.  Script ready: scratch/tp1/t7/ipgen2/run.sh (IP generation only,
      ~10 min, < 4 GB).  NOT RUN: the Task 8 OOC Vivado (PID 2619405) held the lane for the rest of
      this session; never two.
  (2) Nothing in the BD, ECO, timing or netlist checks has met Vivado: the first real test is a
      BD-only build or Task 11.  Known unknowns: GTYE4_COMMON site names (ESTIMATE X0Y<q>),
      whether `make_bd_intf_pins_external` names the second core's ports GT_SERIAL_TX_0 again
      (each core's port is renamed right after it is made, so it should), whether the SL0 core's
      `gt_qpllrefclklost_quad*` pin glob matches exactly one pin, and the module reference's
      inferred interface names m_axis_tx<k> / s_axis_rx<k> / s_ctl.
  (3) The clk_core >= 166 floor against the card's 125 MHz (part 1): main session's decision.
  (4) A tb_tp_card_link case at the card's shape (CHUNK_BEATS 256, TPNG 640) at clk 125 / lanes
      161.13, if the floor is to be lowered.
  (5) Task 10's elaboration rows (d_tp3 etc.) and the TEMP_EXEMPTs; Task 9's host use of the tpl
      register page (offsets in rtl/jc_tp_top.vhd's header, base 0x30000).

## 2026-12-05 (tenth agent): the clk_core floor replaced by the RX depth guarantee

- Ruling (main session, recorded here): every JC card runs clk_core at 125 MHz and the phase 1 TP
  card closed at +0.033 ns there, so phase 3 stays at 125 MHz.  The 166 MHz floor is replaced by a
  structural guarantee, because the steady RX rate is bounded by the peer's clk_core (same
  bitstream, same nominal clock) and only the post-down backlog burst can exceed the drain rate:
  RX lane FIFO depth >= peer TX lane FIFO depth + margin, checked at elaboration; any lane FIFO
  overflow fatal and host-visible; the floor lowered to the minimum at which that holds.  This closes
  the ninth agent's NOT DONE items (3) and (4).
- DERIVED (rtl/tp_card_link.vhd header, "RX DEPTH"): by conservation over an RX busy period (every
  RX beat was written into the peer's TX FIFO by the peer's tp_link at <= 1 beat per peer clk_core
  cycle; the RX FIFO drains 1 beat per local clk_core cycle while non-empty), RX occupancy <= the
  peer TX FIFO's content at the start of the period + the terms below.  The backlog term is exactly
  Q_tx at any f_c < f_u (the backlog drains at f_u - f_c while RX gains f_u - f_c), so it is
  independent of the clock.  RX_MARGIN (beats) = 2 (peer TX output stage: async_fifo ocnt + inflight
  <= 2, outside DEPTH) + LANE_FLIGHT 256 (ESTIMATE: 1.5 us spec latency x 161.13 MHz, rounded up;
  pure margin, a lane is a delay) + (2 + ceil(4 f_c / 161)) (write side's stale read pointer: 1 rclk
  + 4 wclk) + ceil(4 x 162 / f_c) (read side's start latency counted as arrivals at the user clock:
  the one term that grows as f_c falls; Fable's correction of my first form, which counted it in
  drain cycles) + 8 (drift, 200 ppm x busy period; ESTIMATE <= ~2,600 beats per lane per exchange
  = 0.52 beat).  At TX 64 / 125 MHz: 2 + 256 + 6 + 6 + 8 = 278, so RX >= 342: RX_LFIFO_DEPTH 512
  (power of two; 512 x 65 is one RAMB36, ESTIMATE the same BRAM class as the 64-deep FIFO it
  replaces, unmeasured).  Slack 170.  DERIVED minimum clock from the depths: 4 MHz (ceil(648/f_c) <=
  448 - 2 - 256 - 3 - 8 = 179; 3 MHz needs 216).
- Ruling (Fable consulted, 2026-12-05): the floor enforced in the build scripts is the lowest clock
  the backlog bench MEASURED, 50 MHz (not the derived 4: the derivation is unmeasured below that);
  it equals clk_core_mhz()'s / run_card's / build_card's own 50..250 bound, and is kept as its own
  refusal so a wider range cannot drop it.  Fable also flagged a drift band within ~0.01 MHz of the
  user clock (the backlog drains slowly there; drift then exceeds 8 beats only above ~160.8 MHz and
  the 170-beat slack covers it to within ~0.0125 MHz of f_u): no ceiling added (cards are at 125).
  Cost if wrong: a refusal constant.
- RTL.  rtl/tp_card_link.vhd: generics RX_LFIFO_DEPTH (512), LANE_FLIGHT (256), OBS (false); CHK_RX
  (out-of-range natural, `-- MUT:W8`) refuses RX_LFIFO_DEPTH < LFIFO_DEPTH + RX_MARGIN; the RX
  async_fifos use RX_LFIFO_DEPTH; werr bit 6 (any core's RX overflow) drives tp_link's new
  force_fatal (`tl_ffat <= werr_bits(6)`, `-- MUT:W9`).  OBS ports obs_rx_lvl / obs_tx_lvl (each
  FIFO's w_level in its write clock, constant 0 unless OBS: benches only, GHDL 1.0 cannot put a
  generate index in an external name).  rtl/tp_link.vhd: `force_fatal : in std_logic := '0'` latches
  fatal exactly as the T_FATAL watchdog (stops DATA, ABORT on every up lane; the peer latches
  peer_abort).
- Step 2, BEFORE this change (Task 4's state, MEASURED by reading): an RX overflow latched the
  per-core sticky flag (gcore's ovf_u, crossed to s_ovf) and werr bit 6 -> wrap_err (tp_card_link
  lines 582, 851, 864 of a680d529), status word bit 11 and bits 16+k (line 880-883), page word 22,
  and jc_tp_top STATUS bit 6 (host 0x034).  Host-visible, but it did NOT stop the exchange: tp_link
  ran on.  Now it does (above).  The per-core flag clears only on rst, so a run started after an
  overflow goes fatal at once (fail-safe, recorded in the header).
- Bench sim/tb_tp_card_link.vhd: generics CLK_MHZ (200; 200 keeps the original half-period
  literals), ARGX_EXACT (0), BKLOG (0), HOLD_US (5), RX_DEPTH (512); CHECK_MASK default 511 (bits 7
  zero overflow + peak RX within LFIFO_DEPTH + RX_MARGIN, 8 overflow caught: fatal, wrap_err with
  werr bit 6, the peer's peer_abort; unused by C1-C5).  sim/tp_link_chan_model.vhd: `tx_hold`
  (tready low with the channel up; default '0', every other user unchanged).  C7 (BKLOG=1): card
  shape TPNG 640, CHUNK_BEATS 256 (5 chunks), NBLK 2, NPOS 4; die 0's four TX lanes held 5 us from
  the first DATA header on core 0 (a first version triggered on tap_done and its TX-full sentinel
  caught that DATA reached the lanes only ~1,200 cycles later: 28 of 64), then die 1's four the
  same.
- MEASURED (GHDL 1.0 --std=08, scratch/tp1/floor/dev): C7 PASS checks=47 cases=1 delivered=40 at
  each of 50, 125, 200 MHz (both dies, -100 ppm on die 1; lanes 161.13 / +100 ppm); every held TX
  FIFO reached 64 of 64; zero overflow; peak RX write-side used_w per receiving core: 125 MHz 62-63,
  50 MHz 64-65, 200 MHz 4 (above the lane clock nothing accumulates); bound 342-347.  0 RTO, 0
  failovers, 0 CRC/framing fails at 125.  Teeth (CHK_RX bypassed in a copy, NPOS 4): RX 64: die 1
  core 0 overflowed, caught (werr bits 64, fatal '1', die 0 peer_abort '1'), exchange stopped at 0 of
  20 deliveries, FAIL; RX 32: cores 0-3 overflowed (bits 15), caught the same, FAIL errors=20.
- The ARGX count (Task 7's 5 vs 4 at 125): finish_case's exact `c_argx_tx = NPOS` became NPOS <=
  c_argx_tx <= NPOS + the frames the case's injected faults removed (channel counters since
  start_case: bursts, drops, cuts, channel_up falls, plus C3's frames on the lane die 1 masks; every
  extra ARGX send needs a lost ARGX or ACK frame or a failover).  ARGX_EXACT=1 restores the old
  check.  MEASURED: 125 MHz old check FAIL `C2 burst errors and drops: die 1 page c_argx_tx 5 = 4`
  (errors=1 checks=123); 125 MHz bound PASS checks=123 (C2 die 1: 5 in [4, 39]); 200 MHz old check
  PASS checks=123; 200 MHz bound PASS checks=123 (identical to the a680d529 run: 292,072,500 ps, C2
  counters 2 RTO / 20 CRC and 9 RTO / 3 CRC).  The bound's upper end is loose where faults are many
  (C4: [12, 346]); it is exact in C1 and C7 (no faults).
- MEASURED, the gate (GHDL --jobs 1, working-tree snapshot scratch/tp1/floor/snap1): `--only
  tb_tp_card_link` OVERALL PASS 1 (checks=123, the default 200 MHz suite unchanged); `--only
  tb_jc_tp_top` OVERALL PASS 1 (checks=71); `--only tb_tp_link` OVERALL PASS 4 (after force_fatal).
  mutate_tp_link.sh NOT re-run: no tagged line touched; the watchdog edit is covered by tb_tp_link's
  fatal case.
- MUTATION TABLE (sim/mutate_tp_card_link.sh from the snapshot, expectations declared before the run;
  scratch/tp1/floor/mut/mutate_20261205_101036_2831408): rows=26 mismatches=0.  The 16 Task 4 rows
  as before.  New: B0 C7 125 MHz PASS; B50 C7 50 MHz PASS; E8 unmutated RX 256 KILLED by "bound check
  failure ... tp_card_link.vhd:210" (the CHK_RX line) at elaboration; W8 (CHK_RX bypassed, RX 64)
  KILLED by bit 7; A8 W8 with bits 3, 7 off SURVIVED (the overflow was caught: bit 8 holds); W9 (W8
  plus force_fatal tied 0) KILLED by bit 8; A9 W9 with bits 3, 7, 8 off SURVIVED: the overflow (die 0
  cores 4, 5, 7, die 1 core 0) was repaired by CRC fails (3 and 1) and one RTO, and every value
  check passed with all 20 messages delivered.  That is the reason step 2 must be fatal: no value
  check sees an overflow.  C125 PASS; X125 (old exact ARGX check at 125) KILLED; X200 (old check at
  200) PASS.
- Tests: hw/jc/card + hw/fk33/test_gen_fk33_card.py 679 pass, 4 fail (test_exactly_once: "another
  Vivado is already running", Task 8's PID 2619405; environmental).  New floor teeth: gen_jc_card
  50 / 125 / 166 / 200 accepted, 49 refused by the range, TP_LINK_MIN_MHZ monkeypatched to 126
  refuses 125 with the TP message; run_card's floor line executed in bash (126 refuses 125, 50
  passes 50 and 125, 49 refused) and the dry run accepts 125 and 50 and refuses 49; build_card's
  floor line executed in tclsh (same cases, never fires with the stamp off).  Attribution: the three
  scripts restored to 166 fail exactly these 4 tests.  The stamp-regex teeth (unanchored mutants)
  pass unchanged.
- NOT DONE / open: (1) the RX FIFO BRAM cost and the 512-deep pointers are unmeasured in Vivado (Task
  8's OOC run, which started from the pre-change rtl/tp_card_link.vhd, does not see them);
  (2) LANE_FLIGHT 256 and the drift allowance are ESTIMATES (no silicon Aurora latency or per-lane
  busy period measured); (3) the RX overflow flag clears only on rst (a restart without rst is fatal at
  once): if the host needs a soft restart after an overflow, clear ovf_u on start through a
  synchronised toggle.

## 2026-12-05 (eleventh agent): phase 3 Task 9, the host tools (no hardware)

- hw/jc/host/jc_tp3.py (new): the jc_tp_top page (host 0x30000) and tp_card_link's counter page,
  through the broker.  `status` (read-only; register page, STATUS decoded, DIV_KEY as pos/blk/slot,
  LINK, every counter with per-lane channel and core; ^JCTP3_LINK_OK / _DOWN per die,
  ^JCTP3_STATUS_OK / _BAD; --json), `soak` (S1-S3: SOAK on both dies with --ab-mask / --ba-mask,
  SOAK_N, timers in us, --duration-s repeating runs with fresh epochs, --core-rst DIE=MASK held for
  the soak, --pulse-core DIE=MASK@AT+FOR within each run; per RX lane CRC fails, commits,
  crc_per_commit, ber_est, falls, dup, stale, dn_coinc, down histogram; per TX lane counters; the
  exchange-time histogram and max in us; temperatures before/after; ^JCTP3_SOAK_PASS / _FAIL),
  `relink` (--cores MASK pulse, --hold, --release, or --all = LINK_RST|PMA_INIT 2 s, LINK_RST 1 s,
  clear, SOAK kept; then polls the lanes; refused while a token loop RUNS unless --force).
- tools/jc/jc_loop.py --tp3 (pair only): preflight before any write (seam CAPS_FLAGS CAP_TP3 bit 9,
  TP page ID, equal GEN on both dies, gtg locked, no latched RX FIFO overflow (counter page word 1
  bits 16+k), every enabled lane up for the role), tok_loop ROLE_SINGLE on both dies, TP page
  written and read back on both, TP START die 1 then die 0 (each proved by the latched epoch, then
  running|ready), tok_loop START die 1 then die 0, both OUT rings drained and compared id by id as
  they arrive, both TP STATUS words read every iteration; counter dump JSON (both snapshots, config,
  epoch, ids counts, verdict, temps) written whatever the outcome once a TP START was written.
- hw/jc/host/jc_ctxtest.sh pair --tp3 --ref-ids DIR (needs JC_TP_ROW_BASE=R0,R1; JC_TP_MASKS=AB,BA
  default 0xF,0xF): JC_LOOP implied, jc_loop gets --tp3 and the masks, the lane check is jc_tp3.py
  status on the pair, each run's ids must equal DIR/<test>_r1.ids, and this run's prompt_<test>.txt
  must equal DIR's before any run.
- Test support hw/jc/host/tp3_sim.py: rtl_map() parses rtl/jc_tp_top.vhd (header AND the read /
  write decode), rtl/tp_card_link.vhd (cpage, lane generics, werr sites) and rtl/tp_link.vhd (edges);
  TpPage models the page from that map only; Proxy sits in front of server/jc_sim_broker (forwards
  everything else; ORs CAP_TP3 into seam CAPS_FLAGS reads; can corrupt one die's OUT_DATA).
  Fixtures hw/jc/host/fixtures/tp3/page_{infer,soak}_d{0,1}.json are SYNTHETIC (labelled in the
  file), distinct per field so a wrong word address shows; replace with recorded pages after S1/S4.
- Ruling: refuse also on proto_err, ord_err and err_tp (the plan names TP_DIVERGE / FATAL /
  PEER_ABORT / the wrapper latch).  Why: tb_tp_card_link's own per-case check treats protocol and
  ordinal errors as failures, and err_tp is llama_top's TP error.  Cost if wrong: a benign proto_err
  on silicon fails a run that produced good ids; visible by name in the line.
- Ruling: --tp-row-base R0,R1 is REQUIRED (no 120,960 default).  Why: ROW_BASE belongs to the
  program's LM split (Task 7 ruling), which the host cannot read back from the card.  Cost: one
  argument; jc_ctxtest needs JC_TP_ROW_BASE.
- Ruling: one epoch for both dies, fresh per run and never one any die has latched (pick_epoch).
  Why: the SOAK checker regenerates the PEER's stream from its OWN latched epoch (tp_card_link
  sk_exp(ep_l, ...)), so the dies must agree; a never-latched value makes the latched epoch (page
  word 15 bits 23:16) a proof that START landed, which is how a WindowUnknown on the START write is
  judged (never retried).
- Ruling: every TP START before either tok_loop START (die 1 first, as the legacy pair).  Why: an
  engine tap into a tp_link that is not running is lost.  Test asserts the order (mutant M4 killed).
- Ruling: with --die2, status / relink / the ctxtest lane check judge the lanes the RUN will
  configure (die 0 role 0, die 1 role 1, the masks), not the registers.  Why: after a reset both
  dies read ROLE 0, which names the wrong cores on die 1.  One die alone: its registers.
- Ruling: soak pass needs c_soak_bad 0, c_soak_ok = the peer's c_soak_tx, and c_soak_ok = positions
  x (N_EXCH + 1) with --n-exch default 128 (jc_tp_top's generic default; gen_jc_card does not set
  it: checked by grep).  Cost if the card's N_EXCH differs: every soak fails on that line, by name.
- Ruling: per-lane BER is reported as the plan's crc_per_commit (CRC fails / committed chunks) plus
  ber_est = crc / (commit x chunk beats x 64), labelled ESTIMATE (one bit error per failed chunk;
  chunk beats = 2 TPNG / NCK from page word 2).
- Ruling: tools/jc/jc_ctl.py is NOT changed.  Why: it is the USER3 slot codec; the TP page is plain
  broker rd32/wr32 at 0x30000 on axil2eng's new MI, which the broker already carries.
- Ruling: the TP page is modelled by a Python proxy in front of the C sim broker, not by editing
  server/tests/jc_sim_broker.c.  Why: server/ is outside Task 9's files; the proxy's model takes
  every address and bit from the RTL (rtl_map), never from jc_tp3.py, so it is an independent end.
- --tp3 refuses --relay fast, --fault-polarity-at, --continue-at, --resend-policy needed (none
  exists on this path; CONTINUE under TP3 is not covered).  --tp3 implies --temps.
- MEASURED (pytest, this worktree): hw/jc/host/test_jc_tp3.py 33 passed; tools/jc/
  test_jc_loop_tp3.py 24 passed; hw/jc/host/test_jc_ctxtest.py 29 passed (12 new tp3 rows); full
  `pytest tools/jc hw/jc/host`: 982 passed, 1 failed = test_jc_temps.py::
  test_back_to_back_clients_never_kill_the_serve_loop (the known flake; passed alone, 1 passed).
- MAP vs RTL: test_map_equals_the_rtl compares every table (register offsets and RW set against the
  header AND the read/write decode words, ID, CTRL / STATUS / LINK / GEN bits, timer resets, widths,
  N_EXCH, lane channels, page magic, status word, words 3..22, ranges and strides, lane field order,
  werr bit sites, histogram edges).  Teeth: header ROW_BASE 0x030 -> 0x034 fails; RTL STATUS d(8)
  tpl_diverge -> d(11) fails; tool REG ROW_BASE 0x034 fails; CP_WORD / WERR_BIT / CPS_BIT /
  STATUS_BIT / RX_CH / EX_EDGES each mutated fails.
- MUTATION TABLE (/mnt/storage/fk33_builds/scratch/tp1/t9/mutate.py, log mutate.log; each a one-line
  edit restored in a finally, files compared equal to backups after): rows=17 survived=0.  M1 no
  cross-die compare, M2 no in-loop TP STATUS check (first SURVIVED: the post-run check caught the
  same latch; the test now also asserts the run stopped before MAX_NEW), M3 no CAP_TP3, M4 tok START
  before TP START, M5 roles swapped, M6 wrap_err not refused, M7 soak_bad not checked, M8 peer tx not
  compared, M9 overflow preflight off, M10 lane preflight off, M11 START retried on WindowUnknown,
  M12 BER over the wrong chunk size, M13 relink drops SOAK, M14 epoch reuse (first SURVIVED: random;
  a unit test with 254 epochs latched now pins it), M15 ctxtest no reference compare, M16 ctxtest no
  prompt compare, M17 ctxtest lane gate on one die: all KILLED.
- NOT DONE / open: (1) nothing here has met silicon (S0-S7 are the main session's); (2) --tp3 with
  --row-src gather is tested only for its refusal: jc_sim_broker takes one --loop-gather die, so a
  two-die gather run needs a sim broker change (server/, not this task's); (3) run_prompt
  --open-only streaming the two phase 3 programs as a pair is not exercised (the ctxtest rows stub
  run_prompt; the loop rows open each die singly with the sim's fixture program); (4) the counter
  fixtures are synthetic; (5) CONTINUE under --tp3 is refused, not built; (6) jc_tp3.py soak reads
  STATUS of both dies every --poll-s (default 50 ms): on the BMC path that is ~2 reads per 50 ms,
  fine for 10-minute soaks but not measured.

## 2026-12-05 (Task 6 follow-up agent): the part 3 mutation table at eff561f3, T3a and T4 corrected, the T4r rows

THE MAIN SESSION'S FINDINGS (its notes /mnt/storage/fk33_builds/scratch/tp1/mut3_eff561f3/MAIN_NOTES.md,
recorded here in substance).  MEASURED (sim/mutate_tp1.sh --part3 on a git-archive snapshot of
eff561f3, run dir /mnt/storage/fk33_builds/scratch/tp1/mutate_tp1/p3/20261205_090751, log
mut3_eff561f3/mut.log): 12 rows, 10 as declared, 2 not.
- T3a_end_hold_removed_no_ref: declared SURVIVED, got KILLED_GATE with VALUE FAIL.  The
  attribution expectation was wrong, not the design: with no END_TOKEN hold each die takes its own
  local argmax, so token 1's input differs between the dies and their values diverge.  A stronger
  kill than declared.  Fix the declaration, not the RTL.
- T4_rx_job_accepted: declared NOT_REFUSED, got REFUSED.  The mutant removed the `or TP_LINK`
  clause, but the job was still refused by the clause next to it (`rx_valid(slot) = '1'`; log:
  "TP_RES3 refused an FLG_TP A job (dst 255, flags 129, RX slot valid '1')").  Under TP_LINK, go no
  longer clears rx_valid and the peer's copy had already landed in that slot.  So the mutant does
  NOT isolate the TP_LINK clause: an RX job that arrives BEFORE the peer's partial lands (rx_valid
  0) is refused only by `or TP_LINK`.  Needed a variant whose stimulus issues the RX job before the
  peer's copy.
- P6_free_at_accept and T1_tx_gate_removed SURVIVED as declared (argued equivalent by the exchange
  order).  The plan expected kills.
- Ruling (main session): accept the P6 / T1 equivalence for now, with the argument recorded
  (P6: the slot's next message needs this add's output first; T1: the wrapper's emitter waits for
  tp_link's tx_free, and message k is emitted before k+2 can be tapped), and revisit under Task 8
  / S2 failover timing (a resend after a lane down is the case the plan's T1 argument was about).

THIS AGENT'S CHANGES (no RTL change; no check weakened):
- sim/mutate_tp1.sh part 3: T3a's declaration corrected to KILLED_GATE (VALUE FAIL too), with the
  reason in the row; T4_rx_job_accepted's declaration corrected to REFUSED with the masking reason
  (the row stays, as the record that it does not isolate `or TP_LINK`); P5 / P5b's "KILLED (...)"
  written as KILLED_GATE (the verdict word they measured, the substance of their text unchanged)
  and P0's "PASS PASS" as PASSES, because the table now COMPARES the declared first word with the
  verdict (AS_DECLARED / MISMATCH per row, `MUTATE_TP1 part3 rows N mismatches M` at the end):
  before this, "as declared" was read by eye.
- sim/tb_llama_top_pair3.vhd: generic PEER_HOLD_NS (default 0 = no stall, every existing case
  unchanged): die 1's four TX lanes (cores 4-7) held by tp_link_chan_model's tx_hold (channel up,
  tready low) from time 0 for that many ns, with a note at the release.
- PROBES before declaring (scratch /mnt/storage/fk33_builds/scratch/tp1/t6fu/probe{1,2,3}, working
  tree copies, D0_TBL = phase 1's table, PEER_HOLD_NS=12000):
  probe1 (clean): "TP_RES3 refused an FLG_TP A job (dst 255, flags 129, RX slot valid '0')" at
  9277.5 ns (same instant as eff561f3's T4c, now with rx_valid 0): the stimulus reaches the
  `or TP_LINK` clause alone.
  probe2 (mutant: `or TP_LINK` dropped): no refusal at 9277.5 ns; the job runs, its done makes
  slot 0 VALID with no peer partial in rxm, VEC_RES3 adds the stale slot; first error at
  11426.5 ns "TP_LINK residual CRC mismatch at the VEC_RES3 on slot 1 (position 0): the dies'
  residuals diverged"; hold released at 12 us; a later RX job is refused on a VALID slot at
  12521.5 ns (the neighbouring clause, after the kill); RES3 check FAIL on both dies; PAIR3_GATE
  FAIL.
  probe3 (attribution: BOTH RX-job clauses dropped, so no refusal can fire at all): first error the
  same CRC divergence latch at 11426.5 ns (again at 12889.5 ns); no refusal anywhere in the log;
  RES3 check FAIL on both dies (die 0 4 adds, die 1 2 adds); the run ends on an unrelated
  assertion at 35759.5 ns (unit B issued ordinal 2 with 2 GDN layers: die 0 runs phase 1's table,
  which nothing here claims is a valid phase 3 program).  So the kill does not rest on the
  neighbouring clause: the latch and the value check carry it.
- ROWS DECLARED from those probes, before the table run: T4r_clean REFUSED_V0; T4r_rx_job_accepted
  KILLED_GATE+CRC+REF_V1 (VALUE FAIL); T4ra_no_rx_refusal_at_all KILLED_GATE+CRC+NOREF (VALUE
  FAIL).  Note the probes ran from working-tree copies, so the table run below is the measurement of
  record, from a git-archive snapshot of the commit.
- MEASURED (git-archive snapshot of eb6a9a1a at /mnt/storage/fk33_builds/scratch/tp1/t6fu/snap_eb6a9a1a,
  GHDL --jobs 1, one process at a time, MemAvailable 12-17 GiB): `sim/mutate_tp1.sh --part3`, run dir
  /mnt/storage/fk33_builds/scratch/tp1/t6fu/mutate_tp1/p3/20261205_111419, log t6fu/table.log:
  `MUTATE_TP1 part3 rows 15 mismatches 0`.  The 12 old rows match their (corrected) declarations,
  and all three T4r rows match too: T4r_clean REFUSED_V0; T4r_rx_job_accepted
  KILLED_GATE+CRC+REF_V1 (GATE FAIL, VALUE FAIL); T4ra_no_rx_refusal_at_all KILLED_GATE+CRC+NOREF
  (GATE FAIL, VALUE FAIL), first error in both the residual CRC divergence latch.
  `regress.sh --only tb_llama_top_tp`: OVERALL PASS 1 FAIL 0.  `run_tp1_rows.sh --pair`:
  PAIR3_GATE PASS, RES3_CHECK_PASS die 0 and die 1 (16 adds each, 0 wrong), flipped-capture control
  FAILS, TP1_PAIR_PASS.
- OPEN: P6 / T1 remain SURVIVED under the main session's ruling (revisit under Task 8 / S2).

## 2026-12-05: TP phase 3 Task 10, the elaboration rows

- Card generics READ FROM THE GENERATORS, not the plan: `gen_jc_card.py --emit-to` under JC_CLK_CORE_MHZ=125
  and jccard_tp1b's levers (A tiled/split/levers, B levers NB_ENG 1, SWG, NORM, BW, CW, AH, BG, SYSMON)
  plus JC_TP_LEVERS=1 JC_TP_LINK=1, from git archive 0a5e1a5f into
  /mnt/storage/fk33_builds/scratch/tp1/t10/gen_scratch (outputs in t10/gen_out).  fk33_card.vhd's
  fk33_llama_top map = the existing TPCARD string + TP_RES3, TP_LINK, A_N_JOBS 612, C_QKN_IMAGE
  qkn_27b.hex (no TP_EMU, REGMAX unbound = region_max(TP2) = 8704, which TPCARD passes explicitly).
  The BD's `tpl` cell: jc_tp_top CONFIG.CLK_MHZ 125, CONFIG.GADDR_W 11, the rest at its defaults.
- Rows added to sim/elab_check_run.sh: d_tp3 (the card's map above), d_tp3_emu (the same + TP_EMU, must
  FAIL), l_tpcl (tp_card_link 4x4, CYC_PER_US 125, TPNG 640, CHUNK 256, N_EXCH 128, LFIFO 64, RX 512,
  LANE_FLIGHT 256, DN_WIN_US 10, KEY_W 25), l_tpcl_rxshort (RX 256, must FAIL), j_tptop (jc_tp_top at the
  BD's CONFIG, others bound at their defaults), q_endhold (seq_desc_fetch with END_HOLD at the values
  d_tp3's own `Parameter ... bound to` lines show for u_fetch: NREG 14, EPOCH_W 4, NUNIT 5, NSUB_MAX
  64, STEP_W 11, WDOG_LIMIT 4000000, STRICT_PROTO true).
- Harness: row_refusal() anchors a `fail` row on its refusal.  The row is FAIL only if the Vivado log has
  `^ERROR: [Synth 8-11323] assigned value '<v>' out of range [.../rtl/<file>:<line>]$` with <line> the
  one declaration of the named constant in THAT tree, else FAIL_OTHER, which matches no expectation.
  Other fail rows keep the old rule.  EC_MSGLIMIT (Vivado's per-id message limit; used 100000 here),
  EC_TIMEOUT (kills the row's own scope by cgroup.procs, row reads NORESULT), and an
  ELABCLASS_CAP_READBACK line (memory.high of the row's scope).  All three are inert when unset.
- MEASURED (Vivado 2023.2, `synth_design -rtl`, MemoryHigh 11G, cap read back 11811160064 on every row,
  one Vivado on the box, gated on /proc/PID/exe presence; peak 5.7 GB, no swap on any row):
  tree1 = git archive 0a5e1a5f (t10/tree1/out2a, out3, out_b1):
    d_tp3          PASS  85 s 5709 MB  (Parameter TP_LINK 1, TP_RES3 1, A_N_JOBS 612; END_HOLD 1 on u_fetch)
    d_tp3_emu      FAIL  as expected, anchored:
                   ELABCLASS_REFUSAL row=d_tp3_emu anchored at rtl/fk33_llama_top.vhd:3678 (bad_tp_link_with_emu)
                   (the only other ERROR is the Synth 8-285 "failed synthesizing module" it causes)
    d_tp           PASS  81 s 5523 MB  (control for the warning diff, same tree)
    q_endhold      PASS  28 s (Parameter END_HOLD 1)
    l_tpcl_rxshort FAIL  as expected, anchored at rtl/tp_card_link.vhd:210 (CHK_RX): assigned value '1'
    l_tpcl         NO RESULT: 50 min (-rtl, stopped), 604 s (-rtl, EC_TIMEOUT), 29 min (full mode,
                   stopped), one CPU, 3.1-4.2 GB, no log line after tp_link's last Synth 8-6014.  This is
                   Task 8's tp_link elaboration stall (docs/debugging/2026-12-05_tp-link-vivado-elaboration-stall.md:
                   the dynamic-index ck_tmr clears; Synth 8-11357 on rxram_reg 720,896 / txram_reg 655,360
                   registers, in this log too), present at HEAD 0a5e1a5f.
  tree2 = 0a5e1a5f + Task 8's STAGED rtl/tp_link.vhd (blob 8e521dd3) and rtl/tp_card_link.vhd (blob
  ab20b0b4), working tree equal to the index (t10/tree2/out):
    l_tpcl_rxshort FAIL  as expected, anchored at rtl/tp_card_link.vhd:210 (CHK_RX)
    l_tpcl         PASS  33 s 2682 MB (CYC_PER_US 125, RX_LFIFO_DEPTH 512 bound), rtl_cells 32461
    j_tptop        PASS  33 s 2680 MB (CLK_MHZ 125), rtl_cells 32852
- Warnings.  No Synth 8-3391 and no 8-6859 in any row.  d_tp3 vs d_tp (same tree, path/line-stripped
  diff): new are five 8-6014 removals (gsmp.gbest.smp_best_reg; gtp.rx_be/rx_wa/rx_wd/rx_we_reg: TP_LINK
  writes rxm from tpl_rxm_* instead) and one 8-7129, plus two 8-7193 "Integer conversion function is
  truncating input" at fk33_llama_top.vhd:3622-3623 (`own_v := to_integer(signed(ax_val_r))`, peer_v the
  same: signed(31 downto 0) into integer, which holds every value, DERIVED, so benign; the unsigned
  own_i / peer_i lines 3624-3625 are not flagged).  No new memory-class warning in d_tp3.  On tree2,
  l_tpcl / j_tptop: six 8-4767 "RAM dissolved into registers" each (ck_lane_reg, fl_reg and four
  unnamed), all small per-chunk / per-lane control arrays in tp_link's main process, and no 8-11357.
  Whether tp_link's TX and RX pools map to BRAM is not answered by -rtl (it does not map); Task 8's OOC
  utilization is the measurement.
- check_elab_rows.py: TEMP_EXEMPT TP_LINK and END_HOLD deleted (d_tp3 now exists; leaving them in is
  refused: teeth run, the HEAD checker over the new rows prints "TEMP_EXEMPT ... outlived its row" for
  both).  END_HOLD is accounted by q_endhold, not by d_tp3: the census cannot read `END_HOLD => TP_LINK`;
  with q_endhold's generics emptied END_HOLD is UNACCOUNTED (teeth run).  OBS (tp_card_link, the floor
  agent's) was UNACCOUNTED at HEAD (ELABROWS red at 0a5e1a5f): now EXEMPT with the reason.  MEASURED:
  `ELABROWS PASS: 79 boolean generic names, 53 with an arm no synthesiser has been given, all accounted
  for (29 elaboration rows, 2 OOC-covered, 14 exempt, 8 on entities nothing instantiates)`, no
  TEMP_EXEMPT line.
- Ruling: d_tp3_emu and l_tpcl_rxshort are anchored on the Synth 8-11323 line at the refusal constant's
  declaration, resolved per tree by name (not a hardcoded line number).  Why: a fail row that passes on
  ANY failure would pass on a typo.  Cost: rows' constants must stay declared once in their file.
- Ruling: l_tpcl_rxshort uses RX 256, not the boundary 341.  Why: async_fifo's DEPTH must be a power of
  two (its header; Vivado ignores the assert), so 341 is not a configuration anyone could build; 256 <
  342 = 64 + RX_MARGIN 278 at 125 MHz.  Cost: the row does not pin the boundary (the GHDL E8 mutant and
  CHK_RX's own arithmetic do).
- Ruling: OBS is exempted, not given a row: bench-only, its one use is a static select of an existing
  level or zero onto bench ports (tp_card_link.vhd:470-471), no loop or array bound.  l_tpcl does NOT
  bind OBS=false: the census counts a name in any row as coverage of both arms, so binding false would
  have hidden the never-synthesised true arm.
- Ruling: rows were run on Task 8's staged RTL (tree2) rather than waiting for its commit.  Why: at HEAD
  the tp_card_link rows cannot finish (the stall above).  Cost: l_tpcl / j_tptop are results for blobs
  8e521dd3 / ab20b0b4; if Task 8 commits different blobs, re-run `EC_ROWS="l_tpcl_rxshort l_tpcl
  j_tptop"`.
- Trap hit (mine): I first read l_tpcl's -rtl stall as a -rtl-mode problem and set those rows to full
  mode; full mode stalled at the same line (29 min).  Withdrawn: the cause is the RTL (Task 8's record),
  and the rows run in -rtl on the fixed tree in 33 s.  No row_mode is committed.
- NOT DONE: d_tp3 / d_tp3_emu / q_endhold were not re-run on tree2 (they do not contain tp_link or
  tp_card_link: llama_top has only the tpl_* ports).  The full table (`elab_check_run.sh` default ROWS)
  was not run; the default ROWS list does not include any TP row (phase 1's were run by name too).

## 2026-12-05 (Task 8 agent): OOC routed timing of tp_link + tp_card_link (GATE NOT MET)

- Harness: sim/ooc_tp_card_link.tcl, sim/ooc_tp_card_link_run.sh, sim/ooc_tp_card_link_top.vhd
  (BUFG per clock, every data port registered once in its domain, eight 6.206 ns lane clocks,
  pin-anchored datapath-only CDC bounds + post-route audit, pblock SLR0, MemoryHigh 11G).
  Record: docs/debugging/2026-12-05_tp-link-vivado-elaboration-stall.md (procedure, all runs).
- Ruling (main session, recorded here): the Task 8 gate is routed clk_core WNS >= +0.3 ns at
  125 MHz (8.000 ns), the card's clk_core under the floor ruling (7a9e6291); 200 MHz is reported,
  not gated. The harness gates at 8.000 ns and defaults to it.
- MEASURED: tp_link did not leave Vivado elaboration (> 60 min at card size, > 8 min at 1x1).
  Root cause by bisection: the two dynamic-index clears of ck_tmr (fixed as constant-index loops);
  the TX/RX RAMs were also 3D RAMs in the main process ([Synth 8-11357]) and are now separate
  simple dual-port processes (registered write port, read timing unchanged).
- MEASURED (routed, default directives): first synthesizable tree a68b7d71: -11.088 ns at 200 MHz,
  -5.637 ns at 125 MHz (rxf ob_rp -> RX parse -> commit -> ACK -> TX frame start -> txa, 68 levels).
  Nine pipelining cuts later (b4e4748e, landed): -1.327 ns at 125 MHz, 298 failing endpoints, all
  in tp_link; 200 MHz last routed at -4.811 ns (cut 4). Series and per-cut paths in the record.
- Ruling: cuts landed in rtl/tp_link.vhd (order lane state, chunk timers, TX lanes, release, RX
  commit, RX lanes, TX intake, watchdog; txa from registered ln_b / ln_c; one DATA frame start per
  cycle; RTO test precomputed; event counters summed per cycle and added a cycle later; watchdog on
  last cycle's flags; RX trailer check and commit in separate cycles; rx_done from post-release,
  pre-commit state) and rtl/tp_card_link.vhd (registered RX beat into tp_link). Why: each removed
  a routed critical path by name and every bench and mutation row below holds; the effects are
  latency only (ACK, commit, release, fatal and counters one cycle later). Cost if wrong: one to
  two cycles on an exchange, about 0.01 us at 125 MHz per exchange.
- Ruling: cut 10 (bounded ranges for the small counters, sm_arr; benches pass) is NOT landed: it
  was never routed. It is commit e1db4e4e (private worktree llama.vhdl-t8, detached) for the next
  step.
- MEASURED (benches, git-archive snapshot of b4e4748e): tb_tp_link PASS 4 (176/61/61/50),
  tb_tp_card_link PASS 1 (123), tb_jc_tp_top PASS 1 (71). mutate_tp_link rows=29 mismatches=0;
  mutate_tp_card_link rows=26 mismatches=1: X125 (NONE at 125 MHz with the OLD exact c_argx_tx
  check, declared KILLED because C2 die 1 sent 5 ARGX frames) now PASSES because die 1 sends 4 on
  this tree. The row's premise is a resend count, which moves with timing (it held at a68b7d71 and
  c97605c5, flipped at 9a736a23, 8dcabded, 58d7d20f and b4e4748e). Not an RTL defect; the row needs
  a premise that does not depend on one resend count (owner: the tp_card_link track).
  A4 (W4 with the value oracles off) was KILLED once (9a736a23) by proto_err "beyond k+1" in C5 SOAK:
  SOAK's source has no back-pressure from the receiver, so with W4 one die ran a message ahead.
  OPEN for the SOAK design (silicon S1): an unmutated SOAK with one slow die could do the same.
- MEASURED teeth: T1 (txa one beat ahead) and T2 (RX lane select undelayed) KILLED; T3 (the
  last-beat ck_tmr clear removed, pre-existing behaviour) SURVIVED all four tp_link rows: coverage gap.
- Worst 20 paths at r12 (b4e4748e, 125 MHz): all start at tl/rb_n_reg[0][1]; 36-41 levels; route
  60-66% of 8.8-9.3 ns; endpoints aok_d, rda_a_s / rda_l_s, rwen(3), rb_bm, k_rxd(3) CE, tbl_lane.
  ONE structure: release -> four lanes' commits in series -> each lane's free-slot search over
  `used` -> read-port address and watchdog, all in one cycle of the variable process. No congestion
  (no window above level 5). Block: 28,872 LUT (7,130 LUTRAM), 17,341 FF, 74 BRAM tiles, 6,415 CLB =
  11.67% of SLR0; tp_link alone 17,302 LUT (plan ESTIMATE was 3k-4.5k).
- Proposed (not implemented): one registered commit/release unit, one event per cycle from a small
  arbitrated queue (four lane trailer latches + release), slot pools as registered free lists updated
  only by that unit. The event rate allows it: a lane commits one chunk per ~260 cycles.
- Traps (mine): the probe sentinel `^Finished RTL Elaboration` does not exist in 2023.2 logs (every
  probe read TIMEOUT until fixed); the runner script was edited while a runner executed it; a
  report-only Vivado was started while another track's Vivado ran (two at once for minutes).

## 2026-12-05 (SOAK pacing agent): the A4 "beyond k+1" root cause, SOAK pacing made explicit, X125

- MEASURED (re-run of the 9a736a23 A4 row, its own snapshot and mutant, instrumented copy of that
  tp_link; scratch/tp1/soakbp/repro9a): C5's proto_err was die 0, c_proto 4, all at the "beyond k+1"
  site, c_third_cu 0.  Die 0's RX buffer 0 held key 983044 (0x000F0004: real key 4 with w1 bits
  16-19 flipped by a channel burst) that NO TX header carried (every DATA header traced); the frame
  passed the trailer CRC because, under W4 (`null`: odd beats never written), the odd payload beats
  are 'U' in GHDL and rtl/jc_loader_pkg.vhd crc32_bit treats a 'U'/'X' data bit as a match: each
  one erases a bit of CRC state, so after the first X beat the trailer no longer depends on the
  header.  The bogus key held a buffer forever; the next real key (5) found none.  So the Task 8
  attribution ("SOAK has no back-pressure, one die ran a message ahead") is WITHDRAWN: it was a
  simulator X artefact of the mutant (silicon RAM holds definite values; no CRC escape).  A4 had
  survived on other trees only because no burst hit a DATA key on those timings.
- MEASURED by reading (rtl/tp_card_link.vhd at c82f9de3): the SOAK source WAS already paced: state 3
  waited for the copy of the peer's message with our ordinal (rx_ev(s_slot)) before freeing it and
  tapping the next ordinal.  The window: our k+2 exists only after we copied the peer's k+1, which
  the peer tapped only after copying and freeing our k, so the peer's two RX buffers suffice.  The
  coupling of free and advance made it untestable (removing the wait also removed the free).
- Ruling (pacing rule, made explicit and testable): the consumer frees every copied peer message at
  once, independently of the source; the source counts peer messages armed and not yet copied
  (s_out) and taps ordinal k+1 only at s_out = 0 (`-- MUT:W10`).  Same rule as before, same
  message counts (c_soak_ok = c_soak_tx = positions x (N_EXCH+1)), so hw/jc/host/jc_tp3.py's soak
  rule is unchanged.  Why: the mutant W10 (`if true`) now leaves only the arm queue's bound (k+2
  after OUR copy of the peer's k), which is the unpaced source the Task 8 note feared.  Cost if
  wrong: none found (frees go out up to one message earlier than before).
- Ruling (W4's mutant): W4 now ZEROES the odd beat (fill_bwe kept, fill_beat zero) instead of
  dropping it.  Why: the null form's A4 outcome depends on GHDL's 'U' semantics in crc32_bit and on
  where a burst lands.  Cost: W4 tests "wrong odd-beat value" rather than "odd beat never written".
- Bench sim/tb_tp_card_link.vhd: C8 (default suite, after C5): SOAK 3 positions, no faults, die 1's
  clk_core SLOWF (3) times slower for the case; C5's checks (now procedure soak_case) plus the
  SENTINEL that die 1 ran 3x slower (edge counts within 1%).  ARGX_LOSE (0): in C1, every ACK chunk on
  cores 0-3 dropped for 2 x T_RTO + 200 die-1 cycles from die 1's first ARGX send (chan model
  ack_win; the drops count as channel drops in the bound), SENTINEL die 1 c_argx_tx > NPOS in C1.
- Exploratory (dev snapshot scratch/tp1/soakbp/dev1, before the table was declared): unmutated PASS
  checks=135 (123 + 12 C8) at 200, and at SLOWF 2 / 5 and CLK_MHZ 125 (SLOWF 3 and 2); C8 edges
  5218 / 1738.  W10: KILLED (C5 and C8 c_soak_ok short, C8 die 1 proto_err and ord_err, c_proto 8,
  all 8 at the "beyond k+1" site by an instrumented copy of HEAD's tp_link); bit 5 off still KILLED
  by C8's protocol check; bit 5 off with SLOWF 1 PASS; bits 3 and 5 off PASS.  ARGX_LOSE at 125:
  die 1 c_argx_tx 6 in C1; bound PASS (6 in [4, 133]); exact FAIL (only that check, errors=1); the
  same at 200.
- X125 rewritten (sim/mutate_tp_card_link.sh): old premise "C2 die 1 sends exactly 5" (one resend
  count, timing-dependent).  New premise: with ARGX_LOSE=1 die 1's C1 ARGX ack is certainly lost, so
  the OLD exact check fails whatever the timing; companion L125 (bound, same loss) PASS.
- DECLARED before the table run (2026-12-05 21:25 EST), sim/mutate_tp_card_link.sh from a git-archive
  snapshot of 94b33be0 (HEAD moved from c82f9de3 to the RXBK tp_link commit before any table run;
  the exploratory runs above were on c82f9de3 and are repeated on 94b33be0) plus this agent's files: every pre-existing row keeps its declared
  outcome (C0 PASS; W1-W7 KILLED; A1 SURVIVED; A2 KILLED; A2b, A3, A4, A5, A6, A7 SURVIVED; B0, B50
  PASS; E8, W8 KILLED; A8 SURVIVED; W9 KILLED; A9 SURVIVED; C125 PASS; X200 PASS) with W4/A4 now the
  zeroing mutant; X125 KILLED (new premise); L125 PASS; W10 KILLED; W10b KILLED; S10 SURVIVED; A10
  SURVIVED.  30 rows, 0 mismatches expected.
- MEASURED (GHDL 1.0 --jobs 1, git-archive snapshot of 94b33be0 plus this agent's files,
  scratch/tp1/soakbp/snap1): `--only tb_tp_card_link` OVERALL PASS 1 (checks=135 = 123 + 12 for
  C8); `--only tb_jc_tp_top` OVERALL PASS 1 (checks=71).  sim/mutate_tp_card_link.sh
  (scratch/tp1/soakbp/mut/mutate_20261205_192417_3732354): rows=31 mismatches=0 (the declaration
  above said 30 rows: a miscount, 26 existing + L125 + W10, W10b, S10, A10 = 31; every outcome as
  declared).  W10's first kill is C5's c_soak_ok (14 = 15); W10b's is C8 die 1 proto_err + ord_err.
  pytest hw/jc/host/test_jc_tp3.py 33 passed; the soak tool's count rule is unchanged (pacing does
  not change any count), so no tool edit and no new tooth.
- Debugging record: docs/debugging/2026-12-05_soak-beyond-k1-x-crc.md.
- OPEN: X200 (old exact check at 200 MHz, PASS) still rests on C2's fault-dependent ARGX count, the
  same class as the old X125 premise; tb_tp_link's mutants were not audited for 'U' on a CRC path.
- Re-check after HEAD moved to 57c2881f (RXBK run 2, tp_link only), snapshot scratch/tp1/soakbp/snap2:
  `--only tb_tp_card_link` OVERALL PASS 1 (checks=135); ONLY=10 rows=4 mismatches=0; ONLY=125
  (C125, X125, L125) rows=3 mismatches=0.  The full 31-row table was NOT re-run on 57c2881f.

## 2026-12-05 ('U' audit agent): X200 forced premise, metavalue guard on the lanes, CRC-path audit

- Ruling (X200): its old premise ("the OLD exact c_argx_tx check PASSES at 200 MHz") held only
  because C2's random faults did not cost die 1 an ARGX resend at 200; the same class as the old
  X125 premise.  X200 is now X125's forced loss at the default clock (`-gARGX_EXACT=1
  -gARGX_LOSE=1`, KILLED) with companion L200 (`-gARGX_LOSE=1`, PASS).  Intent kept: X125 / X200
  are the clock-axis pair for the exact check, and the pair now says the exact check fails at either
  clock once an ARGX ack is lost (the 125/200 difference was never a clock property).  Both X rows
  carry NEED: their FIRST error must be C1's exact check on die 1, so a KILLED from C2's random
  count cannot stand in for the forced premise.  Why: the old PASS documented an accident.  Cost if
  wrong: no row now shows the exact check passing anywhere (it is the retired check).
- Ruling (guard): sim/tp_link_chan_model.vhd reports at severity error ("CRC input metavalue") any
  accepted lane beat with a bit not '0'/'1'.  Every accepted beat is a CRC input (header and
  payload; the trailer is the CRC) at both ends, and the RX side receives only what the TX side
  presented (bursts flip bits, replay copies), so this one check covers every tp_link CRC input
  that reaches a lane, in every bench that uses the model (tb_tp_link*, tb_tp_card_link,
  tb_llama_top_pair3).  Both mutation scripts now (a) count the guard's reports per row (meta=N)
  and make any row other than a declared tooth with meta > 0 a MISMATCH, (b) accept NEED="text":
  the row's first error line must contain it.  Teeth: MU (tp_link, M11's anchor with ACK header
  word 6 := 'U') and U4 (tp_card_link, W4's old `null;` form).
- Exploratory (dev snapshot of d3156ee5 plus the three edited files, scratch/tp1/uaudit/dev1, before
  the declaration): MU KILLED, first kill the guard (`00000000XXXXXXXX`, beat 3 of an ACK); U4
  KILLED, first kill the guard (`XXXXXXXXXXXXXXXX`, beat 5 of frame 3); tb_tp_link C1 PASS meta=0.
- Audit by reading (every substitution, both scripts): tp_link M1, M2a, M2b, M3, M4, M5, M5b, M6,
  M7, M8, M10, M13, M14, M15, M16 replace a condition, a constant or an assignment of a defined
  value; M11 removes an assignment (the header word keeps make_hdr's defined value); M9 and M12
  change the RX read port (rd_data / rd_beat), downstream of the RX CRC and not fed back to a TX
  lane in tb_tp_link.  tp_card_link W1, W2, W3, W5, W6, W7, W8, W9, W10 likewise; W2 can copy
  tp_link RX RAM words that were never written into the card's rxm, which is not a CRC input (no
  rxm data is retransmitted).  W4 already zeroes (a defined value).  No substitution is changed;
  the run below is the evidence (meta=0 enforced on every non-tooth row).  A mutant that changes
  control could still make the TX read RAM words never filled; that is exactly what meta=0 tests.
- DECLARED before the table runs (2026-12-05 22:10 EST), from a git-archive snapshot of the commit
  that lands these files: mutate_tp_link.sh every existing row as before (C1, C2, C3 PASS; M1
  KILLED; M1_2l SURVIVED; M2a, M2b, M3, M4, M5, M5b, M6, M7 KILLED; M7_1l SURVIVED; M8, M9, M10
  KILLED; A1, A2, A3, A4 SURVIVED; A5 KILLED; M11, M12, M13, M14 KILLED; A6, A7, A8 SURVIVED; M15
  KILLED; A9 SURVIVED; M16 KILLED) plus MU KILLED (NEED guard): 33 rows, 0 mismatches, meta=0 on
  all but MU.  mutate_tp_card_link.sh every existing row as before (C0 PASS; W1-W7 KILLED; A1
  SURVIVED; A2 KILLED; A2b, A3, A4, A5, A6, A7 SURVIVED; B0, B50 PASS; E8, W8 KILLED; A8 SURVIVED;
  W9 KILLED; A9 SURVIVED; C125 PASS; X125 KILLED (now with NEED C1); L125 PASS; W10, W10b KILLED;
  S10, A10 SURVIVED) with X200 now KILLED (NEED C1), plus L200 PASS and U4 KILLED (NEED guard): 33
  rows, 0 mismatches, meta=0 on all but U4.  Gate rows: --only tb_tp_link OVERALL PASS 4,
  --only tb_tp_card_link PASS 1, --only tb_jc_tp_top PASS 1; also --only tb_llama_top_pair3 PASS 1
  (it uses the channel model, so the guard reaches it).

## 2026-12-05 (RXBK agent): Task 8 RX buffer bookkeeping restructured; 125 MHz gate MET

- Ruling (main session, recorded here): implement the Task 8 agent's proposal. Release and commit
  leave the per-lane loop and go into ONE registered bookkeeping unit that processes ONE event per
  cycle from a small queue (the RX lanes' trailer latches plus the release request); the per-lane
  slot pools are registered state that only this unit updates; fold in cut 10; state the queue
  depth and prove no event is lost (a bound plus a bench assertion); quantify the latency. Gate:
  routed clk_core WNS >= +0.3 ns at 125 MHz; 200 MHz reported from one run; stop after two
  restructured routed runs that miss.
- Done (rtl/tp_link.vhd, header note "RXBK"): per-lane DATA commit latches (dq_*) and a release
  latch (rel_*, captures rx_key); stage A picks one round robin into ev_*, stage B applies it.
  Slot pools are per-(buffer, lane) slot bitmaps bsl written only by stage B (set at commit, a
  buffer's whole set cleared at release); a lane's free list is their complement minus its own
  pending commit's slot. Ruling (mine): a bitmap, not a FIFO free list, because a release frees up
  to NCHUNK slots in one cycle. Read port, rx_done and the watchdog's RX-outstanding test read
  start-of-cycle state; TX buffer completion is evaluated once per cycle after all lanes' ACK
  fields; rb_full is a registered flag.
- Queue depth N_RX + 1 (one latch per lane plus the release; 5 at the card). No-loss bound
  (DERIVED): round robin, one service per cycle, no back-pressure, so a waiting source is served
  within N_RX + 1 cycles; one lane's DATA trailers are >= HB + PB + 1 cycles apart; CHK refuses
  N_RX + 1 > HB + PB. A trailer that finds its latch full fails an assertion (severity failure, in
  every bench) and latches proto_err. A release while one is pending is a protocol error (rx_done
  is held low from the rx_release cycle until the release is applied). NSLOT = NRXBUF * NCHUNK + 2
  (was + 1): one landing slot plus the pending commit's; same RAMB36 count at the card.
- Latency (DERIVED): commit (rb_bm, ack_req, k_rxm) 2 .. N_RX + 2 cycles after its trailer (was 1),
  i.e. +1 .. +5 cycles at the card (8-40 ns at 125 MHz), the ACK frame start likewise; release
  2 .. N_RX + 2 cycles after rx_release (was 0); rx_done falls in the same cycle as before.
- Run 2 change (57c2881f): received ARGX frames are decided for all lanes at once (lane l taken iff
  its key is above the latched key and above every lower lane's ARGX key that cycle; the highest
  taken lane is latched): the same frames the lane-ordered rule takes. k_axr / k_oer add per-cycle
  counts once. Why: r1's every path under 1.2 ns of slack was the lane-ordered ARGX chain.
- MEASURED (routed OOC, sim/ooc_tp_card_link_run.sh, MemoryHigh 11G read back, scratch/tp1/rxbk/):
  r1_125 (94b33be0) clk WNS +0.247 ns (MISS by 0.053; worst cm_h -> ARGX receive -> k_oer, 33
  levels); r2_125 (57c2881f) **+1.190 ns, TPCL_GATE PASS**, 0 failing endpoints, lane clocks
  >= +4.040, WHS +0.007, EXC_AUDIT unbound=0; worst 20 all role_l (wrapper) -> tx_up -> TX lanes'
  frame start (ln_b / ln_c / ck_avoid) -> hb_tmr reset, 19-20 levels. r2_200 (information, one
  run): -0.458 ns (f_cnt -> TX lanes -> hb_tmr reset, 22 levels). All three at the 11G cap (swap
  3.8-5.3 GB beside it).
- MEASURED utilization (routed): block 28,872 -> 24,357 LUT (logic 21,742 -> 17,213; LUTRAM
  7,130 -> 7,144), FF 17,341 -> 17,035, BRAM 74 -> 74 tiles, CLB 6,415 -> 5,250; tp_link
  17,302 -> 12,729 LUT, 10,901 -> 10,626 FF, 56 RAMB36 + 4 RAMB18 unchanged.
- MEASURED benches (git-archive snapshot of 57c2881f, GHDL --jobs 1): tb_tp_link PASS 189 (was 176:
  + C15), tb_tp_link_2l 61, tb_tp_link_7l 61, tb_tp_link_full 50, tb_tp_card_link PASS 123,
  tb_jc_tp_top PASS 71.
- Coverage gap closed: C15 (tp_link_bench SUITE 0, CHECK_MASK bit 7; tb_tp_link default 255): a
  resent chunk's RTO must run from the end of its resend (ACKs lost 1200 cycles, lane down 500,
  resend at re-up, ACKs lost 1300 more; T_RTO 2000). New mutation rows: M15 (the last-beat ck_tmr
  clear removed, the old T3) expected KILLED; A9 (M15 with bit 7 off) expected SURVIVED; M16 (the
  unit served only when hb_tmr(0) mod 64 = 0) expected KILLED by the overflow assertion.
- MEASURED mutation (sim/mutate_tp_link.sh, snapshot of 57c2881f): rows=32 mismatches=1. M15
  KILLED (C15), A9 SURVIVED, M16 KILLED by the assertion "RXBK commit latch overflow on RX lane 0".
  MISMATCH A1 (M4 heartbeat off, mask 27, expected SURVIVED): KILLED by C9's fault-injector
  sentinel (cut=0 under M4; c82f9de3 under M4: cut=9, SURVIVED), not by a heartbeat check. Probe:
  with no heartbeat one message waited 20,854 cycles frozen in C9 after the ACK reporting B's RX
  back up was dropped (the R1 D5 hole heartbeats close), so fewer frames were in flight and no down
  cut one. Not an RTL defect: the row's premise depends on timing (the X125 class). Ruling (mine):
  reported, not re-declared; the A1 row or C9's cut sentinel needs a timing-independent premise.
- MEASURED latency (tb_tp_link exmax, c82f9de3 -> 57c2881f): clean exchange 539 -> 540 cycles; C4,
  C5a/b, C7, C8, C13 +1 cycle; C6 +2. Fault cases move both ways (random draws per frame).
- OPEN: two ARGX frames committing on different lanes in the same cycle (where the parallel rule's
  structure differs from the lane-ordered one) is not known to be exercised by any bench; the
  equivalence is an argument, not an oracle comparison.
- Record: docs/debugging/2026-12-05_tp-link-vivado-elaboration-stall.md, addendum "RXBK agent".

### 2026-12-05 ('U' audit agent, second brief): A1's premise forced, D6 same-cycle ARGX case

- Ruling (A1): A1 (M4 heartbeat off, CHECK_MASK 27) was KILLED on 57c2881f by C9's cut SENTINEL,
  not by a heartbeat check (debugging record 2026-12-05_tp-link-vivado-elaboration-stall.md): C9's
  cut came from a periodic down meeting a frame in flight, which moved with timing.  C9's cut is now
  FORCED (sim/tp_link_bench.vhd): from C9 cycle 500 the first DATA header beat A sends on TX lane 0
  raises B's RX-only down on that lane for 300 cycles, so the rest of that frame is cut; a new
  SENTINEL checks the forced cut fired.  The periodic schedule is unchanged.  A1's row and intent
  unchanged (only bit 2's heartbeat checks see M4).  Why: the premise must not rest on the draw
  sequence.  Cost if wrong: C9 has one more down than before (a 300-cycle RX-only one).
- Ruling (D6, tb_tp_link_2l / _7l, SUITE 1): the bench builds ARGX frames (header, CRC trailer) and
  drives them straight into die B's RX lanes (A's channel outputs to B muxed out for the case,
  A's heartbeat off), beat-aligned so 2 (3 on 7l) trailers land in one cycle.  Sets: S1 lane 0 key
  above lane 1's; S2 equal keys; S3 lane 1 above lane 0; S4 lane 0 at the latched key; S5 both at
  or below the latched key; 7l also S6 (11, 10, 12) and S7 three equal.  Oracle (bit 8, new;
  2l / 7l wrapper default 127 -> 383): the old lane-ordered rule computed in the bench (taken iff
  above the latched key and above every lower lane's ARGX key that cycle; the highest taken lane
  latched) against c_argx_rx, c_rx_dup per lane, argx_rx_key / val / idx / exp.  SENTINEL (always
  on): every injected frame decided, all in ONE cycle, no CRC failure.  Mutants on the lower-lane
  comparison (line anchor, rtl/tp_link.vhd NOT edited: mutate_tp_link.sh now accepts "LINE:<exact
  stripped text>"): M17 removed, M17e strict.
- Exploratory (dev snapshots of d3156ee5 + these files, scratch/tp1/uaudit/dev2..4, before the
  declaration): C2 (2l) PASS, D6 S1..S5 each "decided in 1 cycle", taken / refused / latched equal
  the oracle; 7l gate PASS 1; M17 KILLED (D6 S1 taken 2 = 1), M17e KILLED (D6 S2 taken 2 = 1),
  M17 on 7l KILLED, M17 on one lane SURVIVED; A10 / A11 (bit 8 off) SURVIVED; A1 SURVIVED (C9 cut=16,
  hb=0).  Sentinel teeth (bench copies only): lane 1's CRC flipped -> KILLED "(1 decided, ... crc 1)";
  lane 1 one cycle late -> KILLED "(2 decided, 2 cycles with a change)".
- DECLARED before the final runs (2026-12-05 23:05 EST), git-archive snapshot of the commit landing
  these files (on b917b21f; the tp_link RTL is 57c2881f's / 7b7e5e61's): mutate_tp_link.sh as
  declared above (33 rows) plus M17, M17e, M17_7 KILLED; A10, A11 SURVIVED; M17_1l SURVIVED: 39
  rows, 0 mismatches, meta=0 except MU; A1 SURVIVED.  mutate_tp_card_link.sh as declared above (33
  rows, 0 mismatches).  Gate: --only tb_tp_link OVERALL PASS 4, --only tb_tp_card_link PASS 1,
  --only tb_jc_tp_top PASS 1, --only tb_llama_top_pair3 PASS 1.

## 2026-12-05 (BD-fix agent): jccard_tp3a refused at the BD, gt_txpolarity unconnected on the aurtp cores

- Cause: `gt_txpolarity` is in hw/jc/link/aurora_ties.py MAPPED (the PP card drives it from tok), so
  gen_jc_card.py tp_core_lines' tie loop skipped it and nothing connected it; the BD's own oracle
  refused (`JCCARD_TP_LINK FAIL: aurtp0 inputs with no net: gt_txpolarity`, jccard_tp3a.run.log:53).
  The stale generator comment "gt_txpolarity 0 on all eight" described a tie that was never emitted.
- Enumeration (MEASURED: Task 7's generated stubs, scratch/tp1/t7/ipgen/out/.../aur_y2_sl{1,0}_stub.vhdl;
  SL1 45 inputs, SL0 50 at drp_mode as generated, s_axi_* absent on the BD cell at drp_mode Disabled):
  every input is tied from aurora_ties (gt_txdiffctrl 11000, gt_txpostcursor / gt_txprecursor 00000,
  the ZERO_OK set: gt_eyescanreset, gt_eyescantrigger, gt_pcsrsvdin, gt_rxbufreset, gt_rxcdrhold,
  gt_rxdfelpmreset, gt_rxlpmen, gt_rxpcsreset, gt_rxpmareset, gt_rxprbscntreset, gt_rxprbssel,
  gt_rxrate, gt_txinhibit, gt_txpcsreset, gt_txpmareset, gt_txprbsforceerr, gt_txprbssel, power_down,
  gt_rxcdrovrden_in), connected (init_clk from gtgclk, tx/rx_reset_pb and pma_init from tpl, the SL0
  cores' refclk1_in / user_clk / sync_clk / mmcm_not_locked / gt_qpll*_quad1 from their quad's SL1
  core) or an interface member (GT_DIFF_REFCLK1, GT_SERIAL_RX, USER_DATA_S_AXIS_TX).  The ONLY open
  input was gt_txpolarity, on all eight cores.
- Ruling: gt_txpolarity is driven per core from a new tpl host register TXPOL (0x048, RW, bits 7:0,
  bit k = core k = GT channel 2k), synchronised into core k's own user clock (gpol[k].tpol_s, two
  ASYNC_REG stages), reset 0.  Why: the MEASURED lane map (2026-12-04_jc-lane-map-after-cap-rework)
  runs all eight lanes error-free or at ~1e-6 at polarity 0 on both dies, so one image serves both
  roles at reset 0; a register (not a tie) lets the host invert a lane after a board change without
  a rebuild, and it is per die by construction.  The BD refuses if aurora_cfg.tcl JC_TP_CORES'
  txpol column ever leaves 0 (new proc jc_tp_txpol_mask), the PP card's TXPOL_MASK pattern.  Cost if
  wrong: one register and eight 2-FF synchronisers.
- Timing: jlk_tp_cdc bounds `${pre}gpol?k?.tpol_s_reg*` from aclk at the user period, jlk_tp_allowed
  lists it; build_card.tcl's floor is now 8 x 10 + 2 bounds.  NOT executed (needs a netlist).
- Host: jc_tp3.py REG TXPOL / RW / TXPOL_RESET 0; snapshot records TXPOL; configure(txpol=None) leaves
  it as it is unless given; soak and relink take `--txpol DIE=MASK` (relink writes it before the
  reset).  tp3_sim.rtl_map reads the reset from the declaration and the arst branch; compare()
  refuses a mismatch.
- MEASURED: tb_jc_tp_top (GHDL --jobs 1, snapshot scratch/tp1/bdfix/snap) PASS checks=88 (was 71),
  four quad user clocks; mutants T1 reset 1, T2 no synchroniser, T3 every core on core 0's clock,
  T4 core 5 from bit 4, T5 write ignored, T6 core 3 tied 0: all KILLED by the TXPOL checks.  A
  one-stage synchroniser is NOT distinguishable by the bench (depth is not value-observable).
  pytest hw/jc/card 594 pass (new: every-input coverage oracle with attribution control naming
  exactly aurtp0..7/gt_txpolarity on the pre-fix BD; SL0 stub coverage, tooth: sync_clk dropped from
  TP_SHARE KILLED; TXPOL wiring + tclsh refusal tooth; CDC names), hw/jc/host 142 pass (teeth: RTL
  reset 1, read decode removed, header address shifted, tool reset changed), tools/jc 845 pass.
  Existing hash pins pass (no levers-off or JC_TP_LEVERS-only byte changed).  Elaboration row
  j_tptop (Vivado -rtl, cap 11G read back 11811160064): PASS, 36 s, 2821 MB.
- MEASURED BD-only (build_card.tcl bd_only on a copy of jccard_tp3a's src with the five changed files
  overlaid, jc_card_bd.tcl regenerated from its GENSTAMP: diff = the TXPOL check, eight connects, the
  comment; xdc / top / model package byte-identical; MemoryHigh 11G read back 11811160064, peak
  ~3.4 GB): `JCCARD_TP_LINK cores=8`, `JCCARD_TP_LINK face=36`, validate_bd_design passed,
  `FK33_UNCONNECTED count=0`, `JCCARD_BD_TCL_DONE`, `JCCARD_WRAPPER_PORTS_OK`, `JCCARD_BD_DONE`.
  Remaining validation warnings: five "incomplete address path" (also in jccard_tp1b), none on aurtp.
- MEASURED (GHDL 1.0 --jobs 1, git-archive snapshot of f0923d86 = b917b21f + these files;
  tp_link / tp_card_link / chan model identical to 7b7e5e61; scratch/tp1/uaudit): `--only
  tb_tp_link` OVERALL PASS 4 (190 / 87 / 99 / 50 checks); `--only tb_tp_card_link` PASS 1 (135);
  `--only tb_jc_tp_top` PASS 1 (71); `--only tb_llama_top_pair3` PASS 1 (the guard reaches it).
  mutate_tp_link.sh rows=39 mismatches=0 (A1 SURVIVED; M17, M17e, M17_7 KILLED; A10, A11, M17_1l
  SURVIVED; MU KILLED by the guard, meta=6; meta=0 on every other row).  mutate_tp_card_link.sh
  rows=33 mismatches=0 (X125, X200 KILLED, first kill C1 die 1 c_argx_tx 6 = 4; L125, L200 PASS;
  U4 KILLED by the guard, meta=24; meta=0 on every other row).  Every outcome as declared.
- HEAD moved to fa155a0f during the runs (jc_tp_top.vhd, tb_jc_tp_top.vhd, hw/jc/* changed; no
  file in the tp_link / tp_card_link closure): `--only tb_jc_tp_top` re-run on its snapshot PASS 1
  (checks=88).
- Debugging record: docs/debugging/2026-12-05_soak-beyond-k1-x-crc.md (addendum).

## 2026-12-06 (uaudit1 agent): mutate_tp1.sh 'U' audit, residual CRC input metavalue check

- Ruling: llama_top's residual CRC (D5) gets a BENCH-side metavalue check in sim/tb_llama_top.vhd
  (tpchk, TP_LINK and three-operand adds only, generic RES_META_CHK default true): at each
  VEC_RES3 completion it reads every R_X element raw through the host read port plus obs_cmp_exp
  and reports "tb_llama_top: residual CRC input metavalue" (severity error, counted into the
  verdict as n_tp_meta).  Why not at the write strobe: GHDL 1.0 has no external names (MEASURED,
  scratch/tp1/uaudit1/xn: "translate_name: cannot handle IIR_KIND_EXTERNAL_SIGNAL_NAME", a GHDL
  bug report), and the brief forbids an RTL observation port.  Cost: a 'U' word overwritten by
  the same add before its done is not seen.
- Ruling: mutate_tp1.sh part 3 prints meta=N per row (both kinds of "CRC input metavalue" report,
  over every simulation log the row made) and takes an optional sixth field NEED (tooth: meta
  allowed, first error must contain it; `!text`: must not).  meta > 0 on a row without NEED is a
  MISMATCH.  New rows U1_res_word_U (tooth: lane 0 of every residual write 'U' while crc_on) and
  U1a_res_word_U_check_off (the same with RES_META_CHK=false, the attribution control).
- Step 3 (read, all three parts): no substitution sets a metavalue directly.  Part 1: conditions,
  constants, operand swaps, R2 `(others => '0')`.  Part 2: P2 `(others => '0')`, the rest
  conditions / indices / `false`.  Part 3: conditions, `'1'`/`'0'`/`true`/`false`, P6's `null;`
  removes a '1' write to rxfree_r (initialised "00").  Nothing changed.
- DECLARED (before the runs; snapshot of the commit carrying this section, GHDL --jobs 1):
  Part 1: S0_clean PASS / PASS; R1-R10, R12 KILLED; R11 KILLED_STRUCT (bound check, as
  2026-12-03); `killed 11 killed_struct 1 survived 0 harness_errors 0`.
  Part 2 (--part2): P0_clean PASS PASS; KILLED_VALUE P1, P2, P3, P9, P10; KILLED_GATE P4, P7, P8;
  SURVIVED P5, P5b, P6 (P5b ESTIMATE: never run on the plain row; the same ordering argument as
  P5); `killed_value 5 killed_gate 3 survived 3 harness_errors 0`.
  Part 2 race (--part2-race): P0_clean PASS PASS; P5 KILLED_GATE; P5b KILLED_GATE; P6 KILLED_VALUE.
  Part 3: the 15 existing rows as declared in the script, meta=0 on each; U1 KILLED_GATE with the
  residual check as first error; U1a KILLED_GATE, first error NOT the residual check;
  `rows 17 mismatches 0`.
  Gates: `--only tb_llama_top_tp` OVERALL PASS 1 FAIL 0; `run_tp1_rows.sh --pair` TP1_PAIR_PASS
  with "residual CRC input metavalues 0" on both dies.
  Mismatch for parts 1 and 2 = any row whose verdict differs from this list.

## 2026-12-05 (record-slot agent): phase 3 die 1 had no image-record slot; images regenerated as -r2

- Cause (MEASURED): hbm_map.desc_arena sized the descriptor arena at align_up(jobs x 512, 4 KB) with
  no room for the 512-byte image record at desc_arena_base + desc_arena_bytes - 512. Die 1's 600
  jobs fill 307,200 B exactly, so fk33_imgfp.record_addr refused and jc_side_image asserted. Every
  earlier image had a slot by page rounding only; phase 1 did NOT size by the card bound (die B 587
  jobs in 303,104 B). Of 27 manifests under /mnt/storage/llama-models only tp3-die1 and -die1-emb
  fail the new check. Record: docs/debugging/2026-12-05_tp3-die1-no-image-record-slot.md.
- Ruling: reserve the die's job count x stride + 512, page-rounded (hbm_map.desc_arena_need), not the
  card's A_N_JOBS bound. Why: the card reads only the program's descriptors (A_N_JOBS is a bound),
  gen_layer_program --arena-image refuses desc_arena_jobs != the program's job count, and every
  record consumer addresses the arena's last 512 B. Cost: one page, only where jobs x 512 is a
  multiple of 4 KB (die 1). hbm_map.check_arenas now FAILs a manifest with no record slot
  (record_slot_fail); derive_region_block therefore refuses to emit one. Not a Fable call.
- Test: tools/test_image_record_slot.py (record_addr and jc_side_image's assert on every TP shape and
  jobs 1..1024; check_arenas refusal with a control; the real TP manifests through jc_side_image; the
  old die 1 image refused). Old tools (git-archive of 625dd37a): NoRecordSlot at 600, 128 job counts
  without a slot. New: 17 pass; tools + hw/jc/host + hw/fk33/host 1137 pass; hbm_map --self-test
  TEETH PASS.
- Ruling (images): regenerated, not hand-patched, into NEW dirs; the old ones are untouched and die 1's
  must not be loaded. USE /mnt/storage/llama-models/qwen38-27b-tp3-die0-emb-r2 and -die1-emb-r2
  (non-emb: -die0-r2, -die1-r2). Script /mnt/storage/fk33_builds/scratch/tp1/recslot/regen_r2.sh at
  85e4aea3 (pack 4.19 GB peak under MemoryHigh=4G, cap read back). MEASURED diff: weights untouched,
  0 of 498 objects differ in placement/bytes on either die; 496 half files same inode, the rest
  byte-equal. Die 0: hbm block identical. Die 1: arena 0x1FF9B9000+307,200 -> 0x1FF9B8000+311,296,
  gdn_const_base -4 KB, embedding pages 17..26 -4 KB (header rewritten), kv_ceiling -4 KB,
  max_context_tokens 28,211 unchanged. Programs (scratch/tp1/recslot/prog) byte-identical to Task 2's.
- Oracles on -emb-r2 (scratch/tp1/recslot/checks): tp1_arena_check PASS 599 / 600 jobs 0 wrong;
  tp1_ownpc_check spill PASS L1 0 L2 0, capacity 97.18% / 97.40%; tp3_emb_check PASS 66 tokens;
  tp1_const_check PASS 48 records both; hbm_map PASS; fk33_load_weights plan PASS; C manifest read
  rc 0; record at 0x1FFA03E00 on both (die 1 3,584 B spare after the descriptors).
- Silicon prep (/mnt/storage/fk33_builds/jccard_tp3_silicon_prep): env_tp3.sh and
  bc_load_all_tp3.sh point at the -emb-r2 manifests and recslot programs; prep_side_tp3.sh
  PREP_SIDE_DONE, both dies have side.json. Piece counts unchanged (weights 13,946 per die, side 3,
  side_gdn 1, side_emb 28), so the gates are unchanged; die 1's weight plan hash changed. Old outputs
  kept as card{0,1}.r1/, *.r1 files.
- Open: the C side (fk33_imglock_addr, fk33_manifest_read) still has no job-count check on the slot.

## 2026-12-06: jccard_tp3d link CDC audit refusal (28 unexpected), root-caused and fixed

Record: docs/debugging/2026-12-06_jccard-tp3d-link-cdc.md.  MEASURED on a copy of jccard_tp3d's
project (open_run synth_1, MemoryHigh 12G read back): the audit reproduced (28, PATHS 373); every
unexpected endpoint's source named.
- tpl rdata[0..15]: LINK (0x044) sampled the cores' raw tx_up (a LUT compare of the Aurora core's
  counter2_r) and rx_up (RX_CHANNEL_UP_reg) into rdata in aclk, no synchroniser.  STATUS bit 10
  sampled the MMCM LOCKED pin raw (unclocked, invisible to the audit).
- tok (12): the phase 3 BD wired tok/user_clk and tok/init_clk to gtgclk/init_clk (o1); HAS_LINK
  false reached only tok_loop, so jc_tok_top's FIFOs and synchronisers crossed aclk -> o1.
- Ruling: tp_card_link exports its synchronised channel_up (st_tx_up / st_rx_up = s_t(1) / s_r(1),
  already bounded and allowed) and LINK reads those (jc_tp_top: raw now aur_txup / aur_rxup, tx_up /
  rx_up the synchronised copies, so tp3_sim's rtl_map reads LINK unchanged); STATUS bit 10 reads a
  new 2-flop aclk synchroniser s_lck as gtg_locked_s (tp3_sim.py / test_jc_tp3.py follow; 37 pass).
  No new crossing, no audit list change.
- Ruling: tok's user_clk and init_clk on CORE_CLK (clk_wiz_0/clk_out3, tok's aclk) in tp_core_lines;
  jc_tok_top under HAS_LINK false assigns nothing in its user_clk / init_clk processes and holds both
  FIFOs in reset (inert, constant outputs, aur_tx_polarity's port default '0').  The RTL change alone
  MEASURED short (OOC 11 -> 7: rxf rp_g_s1 keeps its D behind the held synchronous reset).  An
  if-generate rejected: it renames txf / rxf to g_link.txf on every PP card (the names the PP audit,
  bounds and report_cdc list use).  Allow-listing the 28 rejected: real unsynchronised / dead
  crossings.  Not a Fable call.
- Tests: tb_jc_tp_top PASS 94 (new: LINK through each core's synchroniser with quad 2's clock
  stopped, STATUS bit 10 lag); old RTL fails exactly those 2.  tb_jc_tok_top_rst PASS 34 (new:
  HAS_LINK false instance silent on every edge); old RTL 369 of 971 edges wrong.
  tb_jc_tok_top_sysmon 111, tb_tp_card_link PASS.  test_jc_link_timing: the 28 measured names
  (testdata) refused by jlk_tp_allowed, positive control, two widened-list mutants accept 16 / 12.
  test_gen_jc_card: tok's three clock pins on CORE_CLK under TP (old generator fails it), PP
  unchanged.  BD re-render on jccard_tp3d's src: exactly the two connect lines differ; BD-only
  Vivado run JCCARD_BD_DONE, same 9 critical warnings as the tp3a BD fix run.
- Expected on the relaunch (DERIVED, 373 - 28): `JCLINK_TP_CDC_PATHS 345`,
  `JCCARD_LINK_CDC_UNEXPECTED 0`, no `JCLINK_CDC_UNEXPECTED` line.

## 2026-12-06 (argx-gather agent): jc_loop --tp3 end to end with the token-end gather, value oracle

- WHAT "THE GATHER" IS on the host path: nothing in jc_loop combines halves. Each phase 3 die
  combines on card: the row-parallel partials at the VEC_RES3 exchange points (tp_link slots 0, 1,
  copied into rxm by rtl/tp_card_link.vhd) and the argmax at the token end (slot 2, the ARGX pair:
  rtl/llama_top.vhd's END_TOKEN hold, merge = larger value, tie to the lower GLOBAL index, global =
  local + tpl_row_base). The host's only inputs to it are the TP page registers written by
  tools/jc/jc_loop.py decode_tp3 (`for tp, rb in zip(tps, a.tp_row_base)` -> hw/jc/host/jc_tp3.py
  configure's ROW_BASE write; rtl/jc_tp_top.vhd:454 tpl_row_base <= r_row_base) and the START order.
  Before this, the sim rig ran both dies ROLE_SINGLE with every LM row each: ROW_BASE moved no id,
  and no exchange was modelled at all.
- Rig extension (tests only): fk33_sim_opts lm_lo/lm_hi (argmax over the die's rows only, ARGMAX
  reads the LOCAL index, fk33_sim_argx_val gives the raw value); jc_sim_loop jc_loop_tp3 /
  jc_loop_tp_start (the ARGX exchange at every token end, held until the peer's of the same
  position, merge as gen_layer_program.tp3_argmax_merge, exponents that differ stop it);
  jc_sim_broker --tp3-split A,B:SPLIT and op sim_tp_start; tp3_sim.Proxy tp_split=True forwards
  each TP page START with the ROW_BASE jc_loop wrote to that page. NOT modelled: the VEC_RES3
  partial exchange (the sim's engine is the identity; its value oracle is
  sim/tb_llama_top_pair3.vhd's RX_REF), lanes, timing, ROW_BASE as a live register (sent at START).
- ORACLE: run_prompt on ONE unsplit sim card (every row, first max), which shares none of the
  split, the exchange or the merge. MEASURED (pytest, tools/jc/test_jc_loop_tp3.py
  test_tp3_argx_gather_equals_the_unsplit_card, 16 ids, split 120,960): ids equal; A and B each
  merged 16 times and took the peer's half 8 times each (the reference has 8 ids on each side).
  test_tp3_argx_wrong_row_base_finishes_clean_with_wrong_ids: --tp-row-base 0,120896 gives
  JCLOOP_DONE tp3=ok with the first die-1 id 64 low (238,022 for 238,086) and divergence after.
- MUTATION TABLE (/mnt/storage/fk33_builds/scratch/tp1/argxgather/mutate.py, log mutate.log; files
  sha1-checked equal after): oracle / new test / pre-existing tp3 rows.
  H1 row bases swapped (jc_loop zip reversed) FAIL / KILLED / KILLED (structural row_base assert);
  H2 R0 to both dies FAIL / KILLED / KILLED; H3 ROW_BASE never written (jc_tp3.configure) FAIL /
  KILLED / KILLED; S1 merge drops the peer's half FAIL / KILLED / SURVIVED (jc_loop's own cross-die
  compare also fires); S2 merge drops its own half FAIL / KILLED / SURVIVED; S3 smaller value wins
  FAIL (dies agree, JCLOOP_DONE) / KILLED / SURVIVED; S4 local index sent (no row base added in the
  ARGX) FAIL (JCLOOP_DONE) / KILLED / SURVIVED; S5 tie rule reversed PASS / SURVIVED / SURVIVED
  (the sim's logits have no ties: pick is +2^20 over a 16-bit field; the tie is
  tools/test_tp_program.py::test_tp3_argmax_merge_tie's). Pytest: tools/jc + hw/jc/host +
  server/tests/test_run_prompt_jc.py 1038 passed; seam_selftest 244/244.
- FINDING (host gap, not fixed: it is a ruling's scope): jc_loop --tp3 cannot detect a
  --tp-row-base that differs from the programs' LM split. Both dies apply the same wrong base, agree
  id for id, and the run ends JCLOOP_DONE tp3=ok with wrong ids (pinned by the test above). Only an
  id reference (jc_ctxtest --tp3 --ref-ids) sees it. The images' manifests carry the split (the
  `tp3` block, lm split); a preflight that reads it, or one that refuses R0 != 0, would close it.
- Ruling (main session, 2026-12-06): closed for the silicon path. jc_loop --tp3 now refuses a
  --tp-row-base whose R0/R1 differs from tp3.lm_rows[0] of --emb-manifest / --emb-manifest2 (s4/s5
  pass both). Without manifests (host rows) it is still unchecked, as the pinned test shows.
  Tests test_row_base_refused_against_the_images_split (both dies), positive control, and the
  r2 images' lm_rows; teeth: the refusal tests fail on the previous jc_loop.py.
- Open: two-die --row-src gather (the on-card EMBEDDING gather) under --tp3 is still only tested
  for its refusal (jc_sim_broker --loop-gather takes one die); jc_ctxtest --tp3 runs host rows.
- MEASURED (GHDL 1.0 --jobs 1, one process at a time, git-archive snapshot of 625dd37a at
  scratch/tp1/uaudit1/snap_625dd37a, logs scratch/tp1/uaudit1/run/*.log):
  Part 3 (`--part3`, run dir run/mut/mutate_tp1/p3/20261205_223947): `rows 17 mismatches 0`; meta=0
  on all 15 existing rows.  U1_res_word_U KILLED_GATE meta=32 (16 adds x 2 dies), first error
  "tb_llama_top: residual CRC input metavalue: the VEC_RES3 at step 9 (slot 0) wrote 8 of 64 R_X
  elements with a bit not '0'/'1' (first: element 0 = UUUUUUUUUUUUUUUU), exponent
  0000000000000011"; the divergence latch never fired (0 "residual CRC mismatch": both dies
  erased CRC state alike, the hazard itself) and the lane guard saw nothing (0).
  U1a_res_word_U_check_off KILLED_GATE, first error "RX_REF token 0 id 108, the reference has 123"
  (meta=32 from the row's default-generics gate run, which has the check on).
  Part 1: S0 PASS/PASS; killed 11 killed_struct 1 (R11) survived 0 harness_errors 0: as declared.
  Part 2 race (p2/race_20261206_035305): P0 PASS PASS; P5, P5b KILLED_GATE; P6 KILLED_VALUE: as
  declared.
  Part 2 plain (p2/20261206_002334): P0 PASS PASS; P4, P7, P8 KILLED_GATE; P5, P5b, P6 SURVIVED;
  P1, P2, P3, P9, P10 KILLED_GATE (GATE FAIL, VALUE FAIL), declared KILLED_VALUE: 5 MISMATCHES.
  First error of each: "tb_llama_top: RX_REF token 0 id N, the reference has 123" (N = 91, 29,
  91, 8, 91).  Cause (read): tb_llama_top_tp gained RX_REF on 2026-12-05 (Task 6, the re-keyed
  image), a value oracle on R_X inside the GATE; my declarations were copied from the
  2026-12-04 table, which predates it.  Consequence: part 2's GATE is no longer a structural-only
  attribution control, so KILLED_VALUE vs KILLED_GATE no longer says which oracle kills.  Not
  changed here (out of this brief); OPEN: give part 2 a variant path with RX_REF="" so the C
  check's attribution is measurable again.  Not metavalue-related: meta is not counted in part 2
  (tb_llama_top_tp has no link and no residual CRC).
  Gates: `regress.sh --only tb_llama_top_tp` OVERALL PASS 1 FAIL 0.  `run_tp1_rows.sh --pair`:
  PAIR3_GATE PASS, both dies "residual CRC input metavalues 0", RES3_CHECK_PASS die 0 and die 1
  (16 adds, 0 wrong), flipped-capture control FAILS, TP1_PAIR_PASS.
- Trap hit: the driver's part 2 race step refused to start (MemAvailable 3 GiB <= 6, the card
  build at peak, swap 21 GB in use) and the pair gate stopped at 1 GiB; both re-run after memory
  returned (21 / 13 GiB), from the same snapshot.
- Note: part 3 P5b's declared text says "and VALUE", measured VALUE PASS; only the first word is
  compared, so the row is AS_DECLARED; the free text overstates it.

## 2026-12-06 (emb-gather2 agent): the on-card EMBEDDING gather on both dies under --tp3, simulated
- Closes the "Open" line of the argx-gather entry: `jc_loop --tp3 --row-src gather --emb-manifest
  <die 0> --emb-manifest2 <die 1>` (what s4_first_tokens.sh and s5_ctxtest.sh run) is now tested end
  to end on the rig, not only for its refusal.
- Model: jc_sim_broker `--loop-gather DIE:MV4I:BASE` is repeatable, one per die: each die's loop
  model serves pl_embed_mv4i rows of its token (prompt id, then the MERGED fed-back id) only while the
  host-written EMB_BASE equals ITS OWN placed base, else GATHER_ERR (the existing single-die model;
  rtl/embed_gather.vhd reads the whole table at EMB_BASE). At client close each gathering die logs
  `D gather rows=N emb_base=0xB want=0xW` (rows reset at START).
- Test (tools/jc/test_jc_loop_tp3.py test_tp3_emb_gather_on_both_dies_equals_the_references; 9B
  table, sim n_embd 4096, split 120,960, bases = the r2 images' hbm.emb_gather.base 0x10f30c000 /
  0x10faec000, prompt with the table's first and last rows, 16 ids). ORACLE: ids equal (1) run_prompt
  on ONE unsplit card with host rows (server/embed_mv4i.c; no split, exchange, loop or gather) and
  (2) the same --tp3 rig with --row-src host --mv4i (rows from tools/embed_gather.py, which pushed
  rows: control non-empty). Plus: no ROW_DATA write in the gather run, each die gathered 20 rows at
  its own base (A 0x10f30c000, B 0x10faec000), and both dies merged 16 times (peer wins 7 / 9).
- MUTATION TABLE (scratch/tp1/embgather2/mutate.py, mutate.log; files sha1-checked equal after):
  M1 die 1 given die 0's base (jc_loop decode_tp3 `two = False`) KILLED (GATHER_ERR, no DONE);
  M2 gather row tok^1 (model) KILLED (ids differ from position 0); M2b generation row g+1 (model)
  KILLED (ids differ from index 1); M3 local index fed back to the gather, g - ROW_BASE (model)
  KILLED (run fails); M4 attribution control, M1 with the model's base refusal off: ids EQUAL the
  reference (both dies hold the same table, as the r2 images do), killed only by the per-die
  emb_base check. So the ids oracle alone does not see a wrong base; the base check does.
- DEFECT (host, fixed): tools/jc/jc_loop.py decode_tp3 (`two = bool(a.emb_manifest2) or ...`, :984 before this commit)
  silently wrote die 0's EMB_BASE to die 1 when --tp3 --row-src gather had --emb-manifest without
  --emb-manifest2. The r2 images place the table at different bases, so on silicon die 1 would read
  its HBM at die 0's offset. Now refused at argument time (rc 2) for the manifest case; --emb-base
  alone still applies one explicit address to both. Tests: test_tp3_emb_manifest_without_die1s_is_refused
  (fails on the previous jc_loop: rc 1, it went on to the socket) and
  test_tp3_emb_gather_old_fallback_puts_die0s_base_on_die1 (the hazard on the rig: GATHER_ERR on B).
  s4/s5 pass both manifests, so they were not affected.
- s4/s5 wiring (read, not edited): s4's LP and s5's JC_LOOP_ARGS give --die A with MAN0 (die 0,
  lm_rows 0) and --die2 B with MAN1 (die 1, lm_rows 120960), TP_ROW_BASE 0,120960: consistent, and
  the exact s4 line against the r2 manifests passes jc_loop's argument checks offline. --mv4i under
  gather is unused. The saved s5_ctxtest*.dryrun.txt in the prep dir predate r2 (they name the
  non-r2 -emb manifests); env_tp3.sh names r2, so a fresh dry-run will differ.
- Pytest: tools/jc + hw/jc/host + server/tests/test_run_prompt_jc.py + test_llmvhdl_server_gather.py
  1081 passed.

## TP phase 3 silicon, jccard_tp3g (2026-12-07, main session)

- Load: bc_load_all_tp3.sh LA_ALL_DONE 20:22 ET; both dies JCVERIFY_PASS 13946 / 3 / 28 pieces, 0 bad.
- S0_PASS (--relink): after programming, A missing rx1,rx3 and B missing rx0,rx1,rx3 (the bridge-session
  PLL drop); one relink brought all eight cores up on both dies; seams clean (err=0, faults 0).
- S1_PASS, 10 min each, T_RTO 20 us (reset value): 1x1 58 runs, 2x2 56, 4x4 57, wrong=0 fatal=0.
  Per RX lane in 4x4: CRC fails per committed chunk 4e-5 to 1.4e-3 (worst: die A RX ch12/ch14,
  ber_est 5e-8 / 9e-8); falls 343..8111 per lane in 10 min, each down 0.1-10 ms, all recovered.
  Resends 0.5x-4x the data chunks, dup counts 9-16M per lane. Exchange histogram: ~99.99% under
  64 us; die B 56-57 exchanges per config over 10 ms (max 61 ms, under T_FATAL 100 ms).
  Temps (tempwatch, fabric window max): A SLR 58.3 C / VRM 53 C, B SLR 76.6 C / VRM 67 C.
- Ruling: T_RTO is a runtime register and only a performance knob (dups are dropped by sequence),
  so S4/S5 run at the 20 us reset value and S7 sweeps T_RTO (20 / 64 / 256 us) to choose it by
  throughput. The fall rate (~1/s/lane) is an open item: it may be the heartbeat timeout, not the
  PHY; read falls vs hb counters before tuning T_HB.
- env_tp3.sh: tp3_temps called jc_temps.py with no subcommand (usage error); now reads the broker's
  telemetry_broker.csv by header and resolves BC itself (old copy env_tp3.sh.r2).
- S4_PASS_PARTIAL (2x2, max-new 8): ctxin, ctxout16, dcdc, readme, k1 all clean, die 0 == die 1,
  no TP latch. Phase 1 refs EQUAL where they exist: ctxin 3575, k1 8678. ctxout16 first 8 ids
  EQUAL to the PP capture jccard_n2a (info only). No phase 1 ref for ctxout16 / dcdc / readme
  (tp1b capture never taken). Die B peak SLR 81.4 C (fabric window) / VRM 69 C / 23.25 A on the
  500-id readme prefill; die A 61.4 C / 55 C.
- S5_PASS (pair, N 500, input x2, 2x2): both runs 500 GOs, seam err 0, ids equal to phase 1's
  jccard_tp1b/ctxtest/n500. Output test not run: no phase 1 output_r1 exists (S5_REF_INCOMPLETE by design).
  Temps: die B fabric SLR max 82.5 -> 84.8 C across the two runs, VRM 70 -> 72 C; die A 62-63 C.
- S6 (jc_tp3_lanes.py over S5's pages): RX channel_up falls while computing, per lane: B->A (die A
  RX ch12 / ch14) 59 / 74 per s, A->B (die B RX ch0 / ch2) ~14 per s (lower bounds: wall span);
  TX falls 0; downs 0.1-10 ms; same-die coincidence 0.64-0.80. Offline analysis
  (silicon/s6_linkdown_analysis.md): leading hypothesis is refclk jitter from the fabric GTGREFCLK
  path (gtg ECO; UG578 "internal testing only") modulated by fabric switching, plus low margin on
  quad-3 lanes ch12/ch14; rejected CC/ppm, TX CC starvation, MMCM/reset_pb, sync, hot-plug.
  bins > falls is a host read skew in jc_tp3.py page() (falls read before the dn_hist words).
- S7 (fabric-bound, 125 MHz / max(cyc_A, cyc_B) of the last GO, all ids EQUAL phase 1):
  1x1 p0 12.05 p500 12.18; 2x2 13.75 / 13.33; 4x4 12.74 / 13.88 tok/s. p500 is the clean figure
  (p0's die B count includes the START skew). vs PP N2 11.08 derived: +25% at 4x4. Throughput
  still rises with lanes while A jobs are ~2.76M of ~9.0M cycles per die: the link (and its
  downs) is a large part of the token.
- Power at 4x4 p500 (broker 5 s samples, 6 computing samples): VCCINT A 16.8 A / 14.3 W, B 20.9 A /
  17.7 W (idle 8.9 / 12.7 W); HBM peak 6.2 / 7.2 W. Measured rails ~45 W, ~3.2 J/token; VCCAUX,
  GT rails, board, BMC and fan are not measured.
- Ruling (main session): next card build = GT refclk from the shared board clock (clock site 2,
  bank 126) instead of the fabric GTGREFCLK ECO, plus Aurora rx hard_err / soft_err / lane_up
  counters on the counter page; host-only discriminating probes first (per-lane 1x1, T_HB/T_RTO x10
  null control, read-skew fix). Fable consulted before the build.
- Results copied: hw/jc/card/results/jccard_tp3g_2026-12-07/silicon/.
- P1 link probes (soak, engine idle, ~120 s each, p1_lane_probes.sh; results p1/): falls/s on the RX
  lane: die A ch12 10.0 / 9.2 (T_HB 20, T_RTO 200: x10) / 8.4 -> the timers do not move it: the falls
  are physical. Die A ch14 11.5, ch8 1.0, ch10 0.8; die B ch0 0.8-1.2, ch2 0.8, ch4 0.5, ch6 0.5.
  So two effects: (1) at idle, die A RX quad 3 (ch12/ch14) is ~10x worse than its quad 2 although all
  four quads share the one gtg refclk: lane/quad margin, not the refclk; (2) under compute all lanes
  rise (die B ch0 ~1 -> ~14/s): activity coupling (refclk jitter or supply), not separable yet.
- Fable review of the next build (2026-12-07): do NOT hard-wire the site-2 board refclk (its die-1
  branch read 0 counts on 11-03/11-04 and pin-fed QPLL locks failed warm; no later record of a fix).
  Build ONE image with: Aurora rx hard_err / soft_err / lane_up counters; sticky QPLL1 lock-fall and
  gtg_locked-fall flags; sticky rxbufstatus; rxup_d cleared at run start; a per-quad runtime
  QPLL1REFCLKSEL (reset = today's GTGREFCLK, switch with pma_init); runtime txdiffctrl / pre / post
  cursor and rxlpmen registers. Defer DRP/eye scan. Ruling: adopt; dispatch the RTL to a subagent.
- s7b sweep (S7 with S7_CONFIGS/S7_POS/S7_OUT overrides, p500 only): 4x4c control 13.41 tok/s (S7 had
  13.88 an hour earlier: ~3.5% run-to-run). 4x2g (A->B 0xF, B->A 0xC) FAILED: die B ENGINE_ERR, seam
  DESC with D's own code WDOG at step 9 (the first TP exchange; ex_max 32.4 ms on B; A msg_tx 2, B
  msg_rx 1). Asymmetric masks hang the exchange; every passing config so far is symmetric. Moved to
  s7b_fail1/. FINDING / open: whether tp_link requires lane i enabled both ways (ack path) is to be read
  from rtl/tp_link.vhd; jc_loop should refuse asymmetric masks if so.
- s7c/s7d: after FAIL 1, 2x2s (0xC/0xC) and then 4x4c (0xF/0xF) also failed: both dies now WDOG at
  step 0 ("steps issued 0"), cycles 4000037 (B) / 8000037 (A). Root cause (agent read, DERIVED
  counter matches; notes /mnt/storage/fk33_builds/scratch/tp3_mask_bug/NOTES.md): the WDOG path in
  rtl/seq_desc_fetch.vhd (S_WAIT -> S_ABORT -> S_TOKDONE, :866-919) never u_acks the in-flight unit
  nor clears armed/done_seen (only S_COMPLETE, :707-712, :1060); seq_vec_issue holds done until u_ack;
  VEC_RES3 under TP_LINK waits on rx_valid, cleared only by rst (llama_top.vhd:2946/3086/3233). Step 0
  (VEC_NORM) shares that unit, so every later token stalls. No host register reaches the engine rst
  on tp3g (MMCM lock only); recovery = reprogram + reload (HBM does not survive, plan A6).
- FAIL 1 trigger: NOT the masks (tb_tp_card_link C3 already covers masks without lane 0 and an
  asymmetric pair; FAIL 1's counters show a healthy link). Most likely CoE START skew: jc_loop starts
  die B before die A (jc_loop.py:1000-1005); passing runs' first exchange on B waits 20-25 ms, FAIL 1
  waited 32.43 ms = the 4.05M-cycle WDOG. Every TP run carries this tail risk until tp3h.
- Ruling: reprogram + reload tp3g on the BC-250 now (run 2; run-1 files in ~/jctp3/run1/), while tp3h
  RTL (counters, analog knobs, refclk select, abort recovery, TP-wait watchdog margin) proceeds.

## Run 2 (tp3g reprogram + reload, 2026-12-08 00:40 ET)

- Reload: LA_ALL_DONE 00:38:59 ET, JCVERIFY_PASS 13946 / 3 / 28 on both dies. s0 --relink: S0_PASS
  (before relink A rx1 ch14 and B rx1 ch2, rx3 ch6 were down; LINK_RST|PMA_INIT brought all up in 0.6 s).
- start_pair measured (s7e 4x4c p500, MEASURED from the tp3 counter page): die B ex_max 11.81 ms, was
  29.69 ms in s7b's 4x4c under start(B); start(A). WDOG is 32.43 ms: margin went from 8% to 64%. Die A
  ex_max 1.82 ms (was 1.85). The 11.8 ms left is one broker round trip between the two STARTs.
- 4x4c control: 13.732 tok/s, ref EQUAL (s7b 13.413, S7 13.88): run-to-run about 3.5%.
- s7e r5 (T_RTO 5 us, masks 0xF/0xF) FAILED the same way, second row after the reload: die B ENGINE_ERR,
  B ex_max 36.81 ms (> WDOG 32.43), A msg_tx 2 / B msg_rx 1, rto 0 and failover 0 on both dies (link
  healthy). start_pair narrows the START skew but does not bound it: CoE round-trip jitter alone can
  exceed the WDOG. B's per-lane stale counts (17-97k) are NOT a failure signature: passing runs show
  them too (cumulative counter). tp3g is wedged again.
- Ruling: do NOT reload tp3g (2 h, discarded when tp3h is programmed). Wait for jccard_tp3h (TP-wait
  watchdog 8.59 s + orphan ack) and run the sweep there. s7_throughput.sh now passes --phase-log so the
  START gap is measured per run (<cfg>.phase.jsonl), not inferred from ex_max.

## jccard_tp3h on silicon (2026-12-08)

- Build: tp3h-diag a6b583e8, WNS +0.050 (clk_core), aclk_a +0.149, bclk +0.063, WHS +0.000; CDC 191
  critical, unknown 0, refused 0 (commit 4b88466e). Host tree: tp3h-diag merged with tp1 64a2bcb1
  (6397ebe8, pytest tools/jc 855 passed). env_tp3.sh REPO/BIT repointed (old in env_tp3.sh.r3).
- Programmed 16:21 ET (BCPROG_DONE now on its own line), reload LA_ALL_DONE 18:26 ET, JCVERIFY 13946 /
  3 / 28 both dies. s0 --relink S0_PASS (A rx3 ch10, B rx1 ch2 + rx3 ch6 down before relink).
- Counter page v2 reads (magic_ok=1). JCTP3_LOCKS qpll_fell=0xf on both dies before any START: the
  relink's PMA_INIT resets the QPLLs, so this is expected, not evidence. gtg_fell=0.
- MEASURED idle RX rates (jc_tp3.py status twice, 128.5 s apart, no START, s8/status_w0/w1.txt):
    die A ch8 1.61/s, ch10 1.16/s, ch12 14.51/s, ch14 19.49/s
    die B ch0 1.11/s, ch2 0.88/s, ch4 0.75/s, ch6 0.69/s;  hard_err 0, rxbuf_err 0 everywhere;
    ~28-50 soft-error cycles per lane_up fall.
  Since-config totals show same-quad lanes 300x apart (A ch8 10644 vs ch10 35; B ch0 6941 vs ch2 34).
  Read: the refclk hypothesis (S6) is not supported as the main cause; a shared quad refclk would hit
  both lanes of a quad alike. Falls are soft-error (sync-header / bit error) driven: per-lane SI.
  Next: GT knob sweep (RXLPMEN, TXDIFFCTRL, TXPOST) on die A ch12/ch14 (fed by die B TX lanes 0/1).
- S5 on tp3h: S5_PASS (pair, N 500, input x2, 2x2, ids equal to jccard_tp1b n500); die B fab SLR max
  77.4 / 78.8 C, VRM 66 / 68 C. First attempt (s5_fail1/) refused input_r2 at preflight on a die A
  ch12/ch14 transient fall: preflight and status now resample LINK (10 reads, 20 ms; 59351029, 27ec136b).
- S7 sweep on tp3h, position 500 (s7f + s7g; s7f's r256 refused on the same transient, rerun in s7g):
    4x4c  T_RTO 20   13.744   ref EQUAL       r256 T_RTO 256  14.020  ref EQUAL
    r5    T_RTO 5    14.030   ref EQUAL       3x3  T_RTO 20   14.019  ref EQUAL (masks 0x7/0x7)
    r64   T_RTO 64   13.835   ref EQUAL       4x4c2 T_RTO 20  13.756  ref EQUAL
  T_RTO read back per row from status_after. Two clusters (13.74-13.84, 14.02-14.03) that follow
  neither T_RTO nor lane count (3x3 at the default T_RTO is in the upper one; both 4x4 controls in the
  lower). Control spread across loads 13.41-13.88. Ruling: keep T_RTO 20 us and 4x4; no setting is
  distinguishable from the control; the TP link is not the throughput limit. Best measured 14.03 tok/s.
  No wedge in 6 runs, including r5 (the tp3g wedge row).
- START gap MEASURED (--phase-log, CTRL START wr32 reply times): 11.98-12.26 ms on all three s7f rows;
  die B ex_max 12.0-12.7 ms on the same rows: B's worst exchange wait is the START gap. tp3g's 36.81 ms
  was one slow broker round trip (about 3x the usual 12 ms).
- GT probe (p2, idle): TXPOST 4/8/12, TXDIFF 16/28/0 on die B TX cores 0/1 leave die A ch12/ch14 within
  baseline spread; GT pins traced in the routed DCP to the host register (wired). Refclk-as-main-cause
  and TX equalisation both REJECTED; see docs/debugging/2026-12-08_jc-tp3-link-falls.md. LPM mixed,
  one window. Ruling: no per-quad refclk build; the link is not the tok/s limit, so the link-fall work
  drops to background (RX-side, needs DRP).
- CORRECTION 2026-12-08: "TP overhead ~3.4M cycles" (WORKLOG draft) compared TP at position 500 with PP
  at position ~1. PP N2 at 500 is 15.65M per token (n2a ctxtest seams), TP3 1.72x faster; real TP
  overhead over perfect halving 1.26M (range 1.09-1.50M). Attribution: docs/2026-12-08_tp3-overhead-attribution.md.
- Position slope (s7h, 4x4, T_RTO 20, prompts = prefixes of the n500 prompt; only p500 has an oracle,
  ref EQUAL; others ref=NONE, timing only): cycles per token per die
    pos 1 6,732,261 (18.57 tok/s)   125 7,374,776   250 7,822,322   375 8,375,188   500 9,088,722 (13.75)
  Fit 6.733M + 4,578 cycles/position (residuals within +-75k = run spread). The attribution predicted
  4,384/pos; the ~0.1M excess at 500 closes most of its residual. Attention's position term is 25% of
  the token at 500 and grows linearly: 17,408 B of KV per position per die read in 4,578 cycles
  (~3.8 B/cycle), far below HBM: C is latency/issue-bound. Fable consulted on the next build lever.
- Fable ruling (2026-12-08 20:30 ET), next build lever: (a) C levers SWEEP_PIPE + SCORE_EARLY on the JC
  (off today only via hw/jc/card/levers_off.patch), with the pos-32 hang seam word (dbg_sw_ph,
  dbg_sw_aux, kv_axi busy/outst, se_rdy/se_sent, sq_busy) in the same build. ESTIMATE (9B GHDL ratio
  0.65 carried to TP): pos 500 13.75 -> ~15.1, pos 2000 7.9 -> ~9.8, pos 8000 2.9 -> ~4.1. Second:
  exchange path (wins below ~pos 220). Gate first: tb_csweep_rate at the TP shape (N_QH 12, N_KVH 2,
  HEAD_DIM 256, KV_BLOCK 16, RD_LAT 100), arms off / both / SWEEP_PIPE+SCORE_HDR_TREE=1; under ~15% slope
  cut -> go to (b). Ruling: adopted.

## 2026-12-09 jccard_clev1 on silicon (main session, autonomous)

- Build: c-levers 0a587224, JC_C_LEVERS=1 (SWEEP_PIPE 1, SCORE_EARLY 0, SCORE_HDR_TREE 1, C hang word),
  tp3h environment otherwise. WNS +0.022 clk_core, +0.058 aclk_a, +0.147 bclk, WHS +0.001, CDC unexpected 0.
- S5 N500 input x2 PASS, then x30 PASS (REPEATS=30): every run 500 GOs, ids equal tp1b. 30 crossings of
  pos 32 with no hang (FK33 build 21 hung 5/90 with SWEEP_PIPE+SCORE_EARLY; SCORE_EARLY is off here).
- S7 4x4, three sweeps, last-GO cycles (MEASURED seam counter; tok/s DERIVED at 125 MHz):
  p1 6.975/7.062/7.204M (17.66 mean) vs tp3h 6.732M (18.57); p125 7.749/8.204/8.175M; p250
  7.576/7.881/8.251M; p375 8.403/7.760/8.174M; p500 8.016/8.319/8.024M (15.39 mean) vs tp3h 9.089M (13.75).
  p500 id 3575 EQUAL every sweep. The position slope is nearly gone (p125..p500 flat within the scatter),
  but there is a fixed cost (+240..470k at p1) and run-to-run scatter of about +-300k (tp3h: about +-10k).
- Link: idle falls equal tp3h (A12 13.4-13.6/s, A14 17.0-17.9/s, others about 1/s; p2d.out), but under
  load falls roughly double on every lane on both dies (S5 r1: 12,920 vs tp3h 5,642 with die B cooler,
  65-69 C vs 70-75 C) and rto+failover per GO rises from about 3 to 11-18. Temperature adds on top
  (s5r30: 11k -> 19k falls as die B went 71 -> 83 C). So the new bitstream itself raises under-load falls:
  switching noise from the C levers' activity or a placement change near the GT quads (not determined).
- Open: (1) the fixed cost at p1 (sim agent on branch c-fixcost measuring the levers' per-call fixed
  term); (2) whether the extra falls cause the scatter (per-GO events are cumulative counters; the
  last-GO cost of a fall is not isolated).
- Results: hw/jc/card/results/jccard_clev1_2026-12-09/silicon/.

## 2026-12-10 jccard_x1 on silicon (main session, autonomous)

- Build: x1 0d811a06 (c-levers + link-diag counters v3 + norm-fuse, JC_NFUSE_LEVERS=1 with JC_NORM_LEVERS=1),
  clev1 environment otherwise. WNS +0.061 clk_core, +0.15 aclk_a, +0.13 bclk.
- Programmed 00:50 ET, weights loaded 02:55, relink clean (B rx1 was down before relink; all eight cores up after).
- S5 N500 input x2 PASS (500 GOs each, ids equal tp1b). Peak SLR: A 58.5 C, B 76.7 C (fabric), no OT/alarm.
- S7 4x4, three sweeps, last-GO cycles (MEASURED seam counter; tok/s DERIVED at 125 MHz):
  p1 7.198/7.524/7.542M (best 17.37); p125 8.015/7.425/8.146M; p250 8.398/8.070/7.827M; p375 8.370/8.326/8.396M;
  p500 8.324/8.282/8.426M (15.09 best, 14.98 mean) vs clev1 p500 15.39 mean. p500 id 3575 EQUAL every sweep.
- Result: NOT faster than clev1. The norm-fuse saving (~83k cycles/token DERIVED) is under the scatter, and the
  link got worse: ms-scale exchange stalls (ex_hist 1-10 ms bin) per GO are 2.8-4.3 on all 12 x1 runs vs 1.4-2.5 on
  all 12 clev1 runs. About 1.2 extra stalls x ~1.3 ms is ~0.2M cycles/token, which cancels the lever.
- v3 counters (first silicon readings): p500 rxdn_n 2033-2384 per die (about 4 whole-direction RX outages per
  token), mean ~1.3 ms, max 1.96-3.0 ms; rxdn time ~2.6-3.0 s of a ~43 s run. p1 runs (2 GOs) already show 8-10
  outages. dn_edges: die B TX lanes 0,1 fall 2-3x more than lanes 2,3; die A even. RESEND unattributed is ~99.6% of
  resent (expected ~0): likely a units mismatch (beats vs chunks), under investigation.
- Pattern across builds: each bitstream with more fabric activity (clev1, then x1) raises under-load falls.
- Ruling: the link outage is now the throughput item (~5-8% of the token). Dispatched link-rxinit (sim/code only):
  why RX re-init takes ms, why lanes fall together, smallest change that turns a whole-direction outage into a
  single-lane fall. x2 (x1 + xdirect, + lever 2 if verified) holds until that agent reports, so one build can carry
  both compute levers and a link change.
- Results: hw/jc/card/results/jccard_x1_2026-12-10/silicon/.

## 2026-12-10 jccard_x2b on silicon (main session, autonomous)

- Build: x2 111a8c29 = x1 + xdirect (JC_XDIRECT_LEVERS) + A descriptor prefetch (JC_APREF_LEVERS) + Aurora RX
  recovery levers (JC_AUR_SHCNT=1024, JC_AUR_CBPERIOD=16383) + the eng/d_x_gaddr[14..15] allow (jccard_x2 refused
  them). Routed clk_core WNS -0.057 (20 endpoints, spread), aclk_a +0.073, bclk +0.006, WHS +0.001.
  Ruling: finish with --resume-routed allow_neg instead of a 6 h rebuild (S5 and the CRC/RTO counters would show
  a real failure; crc_acc is among the violators). First resume refused: jcc_tp_link_on read the fresh tree's BD,
  not the stamp; fixed 12de8b2e (test with teeth). Bitstream 9d63aac3, sha256 96f68458...
- Programmed 13:29 ET, load 13,946+3+28 pieces per die 0 bad (15:36), relink clean (A rx1 core 7 down before).
- Program: TAP (--x-keep --x-tap norm_swg, token.dtbl only; die{0,1}_tap). S5 N500 input x2 PASS (ids equal
  tp1b, seam error 0). Peak SLR A 59.7 C, B 78.4 C (fabric), no alarm.
- S7 4x4, three sweeps, last-GO cycles (MEASURED seam counter; tok/s DERIVED at 125 MHz):
  p1 6.240/6.233/6.219M (20.03/20.06/20.10); p125 6.520/6.514/6.529M; p250 6.821/6.817/6.823M;
  p375 7.121/7.202/7.218M; p500 7.411/7.505/7.512M (16.87/16.66/16.64, mean 16.72).
  vs x1 p500 8.28-8.43M (15.09 best) and clev1 15.59 best: NEW BEST p500 16.87 tok/s, p1 20.10.
- Scatter collapsed: p1 spread 0.07 tok/s (x1 0.80), p250 0.02 (x1 1.09). Cycles rise ~2.4k per position.
- Link (S7, per die per run): exchange stalls >256 us p500 x1 2440-2729 -> x2 0 on A, 1 on B (the ~11 ms
  one, also present in 2-GO p1 runs: a startup event, not per-token). rxdn_n unchanged (2196-2727), rs_rto
  1760-6730 -> 310-591. S5 pages: RX outage mean 1.3 ms -> 68 us, max ~3 ms -> ~0.2 ms, every lane fall < 250 us
  (docs/debugging/2026-12-10_tp-rx-reinit.md, silicon confirmation).
- Attribution NOT done: x2 carries three changes at once (tap program, apref, link levers). The programs swap
  at run time, so plain / keep / tap on this bitstream separate the program's share; apref and the link levers
  are not separable without a build.
- Results: hw/jc/card/results/jccard_x2b_2026-12-10/silicon/.
