# 2026-12-05: tp_link does not leave Vivado synthesis (elaboration stall)

## The question

TP phase 3 Task 8 (plan `docs/superpowers/plans/2026-12-05-jc-tp-phase3.md`): out-of-context routed
timing of `rtl/tp_card_link.vhd` + `rtl/tp_link.vhd`, N_TX = N_RX = 4, clk_core 200 MHz, eight
161.13 MHz lane clocks, `xcvu35p-fsvh2104-2L-e`, Vivado 2023.2, harness `sim/ooc_tp_card_link.tcl`.
Symptom: the first run (r1, tree efcabcaf) printed every module's "done synthesizing" by 09:15 and then
logged nothing for 61 minutes at 100% of one core, RSS 4.4 GB, before it was stopped. tp_link had
never been through Vivado before (the tp1a / tp1b card builds ran TP_EMU; no `tp_link` in their logs).

## The answer

Two causes, both in `rtl/tp_link.vhd`, both fixed:

1. **The two dynamic-index clears of the 32-bit chunk timer array** (`ck_tmr(ix) := (others => '0')`
   with `ix` a run-time value, at msg_ready and at a chunk's last beat) keep Vivado 2023.2
   `synth_design` in its "Synthesize" (elaboration) phase indefinitely, at every size tried (1x1 with
   16-beat chunks included). Written as a constant-index loop (`for k ... if k = ix then
   ck_tmr(k) := 0`), tp_link elaborates in 12 s at 1x1 and 15 s at the card generics.
2. **The TX buffer and RX pool RAMs** were signals written and read inside the 900-line main process
   as arrays of arrays; Vivado reported `[Synth 8-11357] Potential Runtime issue for 3D-RAM or RAM
   from Record/Structs for RAM rxram_reg with 720896 registers` (and `txram_reg` 655,360). They are
   now one simple dual-port process per lane (and per word for TX), registered write port (one cycle
   later than before), unchanged read timing.

Cause 2 alone did not fix the stall (r2, below); cause 1 is what kept elaboration from finishing.

## The procedure

All probes: `synth_design -mode out_of_context -top tp_link -flatten_hierarchy rebuilt` on the part,
one Vivado at a time, `systemd-run --user --scope -p MemoryHigh=11G`, a probe script that waits for
the line `^Finished Synthesize` (the end of elaboration in 2023.2 logs) and stops the Vivado by PID
(`/proc/PID/exe` + `/proc/PID/cwd`) at that line or at a time limit. Script and variants:
`/mnt/storage/fk33_builds/scratch/tp1/ooc_tpcl/iso1/` (probe.sh, iso.tcl, var_*.vhd, p_*/v.log).

1. r1: the full harness (wrapper + tp_link + 16 async FIFOs). Isolates nothing; shows the stall and
   the 8-11357 warning naming txram / rxram.
2. r2: same harness with the RAM restructure (fb5318b3). The 8-11357 warning is gone; the stall is
   not. So the RAMs were not the (only) cause.
3. iso tp_link alone at the card generics (90a6f6d4): stalls. Removes the wrapper and FIFOs from
   suspicion.
4. Size probes (a1 1x1 / 16-beat chunks, a4 4x4 / 16, b1 1x1 / 256): all stall. The cost does not
   scale with lanes or depth: a construct, not a size.
5. Section deletions inside the main process (each replaced by `null;`, 1x1 / 16): which section,
   removed, lets elaboration finish.
6. Inside the winning section, branch deletions, then the candidate fix.

## The evidence (MEASURED, Vivado 2023.2, last phase line of each probe's own log)

| probe | change (1x1, CHUNK_BEATS 16 unless noted) | result |
|---|---|---|
| a1 | none | still in "Starting Synthesize" at 480 s |
| a4 | none, 4x4 | same at 480 s |
| b1 | none, CHUNK_BEATS 256 | same at 480 s |
| v_rx | RX lanes section deleted | same at 300 s |
| v_tail2 | watchdog + read port deleted | same at 300 s |
| v_none2 | all sections deleted | whole synthesis done, 10 s |
| v_tx | TX lanes section deleted | whole synthesis done, 44 s |
| v_mid | release + intake + lane state + chunk timers deleted | whole synthesis done, 45 s |
| m_rel / m_intake / m_lstate | one of those deleted | stall at 240 s |
| m_cktmr | chunk timers deleted | elaborated, 12 s |
| k_c1 | chunk timers: ARGX timer deleted | stall at 240 s |
| k_c2 | chunk timers: per-chunk loop deleted | elaborated, 12 s |
| k_c3 | per-chunk loop: lane_dn/dn_d/frz read by a constant-index loop instead of `(l2)` | stall at 240 s |
| k_d1 | per-chunk loop: the RTO branch (ck_tmr += 1, compare, clear) deleted | elaborated, 12 s |
| k_d2 | per-chunk loop: k_fo increment deleted | stall at 240 s |
| k_d3 | per-chunk loop: k_rto increment deleted | stall at 240 s |
| k_e1 | TX scheduler search rewritten select-then-write-once | stall at 240 s |
| k_f1 | the two dynamic `ck_tmr(ix)` clears as constant-index loops | elaborated, 12 s |
| full_fix | k_f1's change at N_TX = N_RX = 4, N_EXCH 128, CYC_PER_US 200 (card) | elaborated, 15 s |

r1: `TPCLRUN_MEM tag=base cgroup_peak_mb=4381 swap_max_mb=0 at_cap=no wall_s=3678 rc=143` (stopped).

## Measured and REJECTED (do not retry)

- "The 3D RAMs are the whole stall": r2 (RAMs split, no 8-11357) still stalled 16 min after
  elaboration started. The split is kept for inference, not for the stall.
- "It scales with size": a1 (1x1, 16-beat chunks) stalls like the card size.
- Variable-indexed reads of `lane_dn(l2)` / `frz(l2)` (k_c3), the failover / RTO counters (k_d2,
  k_d3), the TX scheduler's dynamic read-modify-write (k_e1): none of them is the trigger.

## Measurement traps hit (mine)

- The first probe sentinel was `^Finished RTL Elaboration`, a line Vivado 2023.2 never prints, so
  every probe read TIMEOUT whatever happened; v_none2's log showed the whole synthesis finished in
  10 s. Fixed to `^Finished Synthesize`. Read the log's own phase lines before trusting a sentinel.
- The first two "all sections" variants cut one line too far (the `end if;` closing the run branch)
  and failed on a syntax error: the ERROR sentinel caught it in 12 s.
- `sim/ooc_tp_card_link_run.sh` was edited in the private worktree while r2's runner was executing
  that file; bash printed a syntax error after the Vivado was stopped. Harmless here; it is the
  CLAUDE.md "never edit a running script" trap.
- gdb cannot attach (`ptrace_scope` 1), so the phase could not be read from a stack.

## Open, not yet answered

- WHY Vivado stalls on a dynamic-index write into a 10 x 32-bit variable array in this process (other
  dynamic writes, e.g. `k_exh(ix)`, `ck_pend(ix)`, do not). Not needed for the fix; not determined.
- Whether `rtl/tp_card_link.vhd` (73 process variables, same style) has a construct of the same kind:
  answered only by the full harness run below.

## ADDENDUM 2026-12-05 (same day): routed timing after the stall was fixed (Task 8 proper)

Question (plan Task 8, gate as ruled by the main session 2026-12-05): routed clk_core WNS >= +0.3 ns
at 125 MHz (8.000 ns); 200 MHz reported only. Harness `sim/ooc_tp_card_link.tcl` (default
directives unless noted), pblock SLR0 (CLOCKREGION_X0Y0:X7Y3), cap MemoryHigh 11G.

Answer: NOT MET. Best routed state landed (tree b4e4748e, cuts 1-9 below): clk WNS -1.327 ns at
125 MHz, 298 failing endpoints, all in tp_link. The 125 MHz series r7..r12 (-2.203, -0.900, -2.101,
-1.880, -1.643, -1.327) scatters around -1.5 ns: the cuts after cut 5 removed named paths but the
WNS no longer moves by more than the run-to-run spread. Iteration stopped by the main session.

| run | tree | change | 200 MHz WNS | 125 MHz WNS | worst path (start -> end, levels) |
|---|---|---|---:|---:|---|
| r3 | a68b7d71 | RAMs split + ck_tmr fix (synthesizes) | -11.088 | -5.637 | rxf ob_rp -> tl/txa (68 / 56) |
| r4 | 9a736a23 | 1: registered RX beat; lane state + TX lanes before RX; txa from registered ln_b/ln_c | -7.509 | -3.550 | tb_key -> k_rto (49) / f_cnt -> k_fo (51) |
| r6 | 8dcabded | 2-3: chunk timers before TX, precomputed RTO test, RTO/failover counts added once; one DATA frame start per cycle | -4.818 | -1.709 | rhdr -> k_pro (37) / rx_up -> fatal_key CE (43) |
| r7 | b8a28b14 | 4: k_pro / k_tcu / k_hb counted per cycle | -4.811 | -2.203 | rhdr -> fatal_key CE (34) / rx_up -> fatal_rxbm CE (42) |
| r8 | 58d7d20f | 5: watchdog on last cycle's outstanding / progress | not routed (stopped) | -0.900 | rxup_d -> k_pro (44) |
| r9 | 3792f704 | 6: per-cycle counts added a cycle later | | -2.101 | rx_tdata -> done_key CE (44) |
| r10 | 742edee7 | 7: release before RX lanes | | -1.880 | rb_n -> rx_exp (42) |
| r10x | 742edee7 | same, card's explore directives | | -1.927 before post-route phys_opt, then Vivado SIGSEGV (rc 139) | |
| r11 | c97605c5 | 8: RX trailer checks and commit in separate cycles | | -1.643 | rb_n -> rx_rcrc (39) |
| r12 | b4e4748e | 9: rx_done from post-release, pre-commit state | | -1.327 | rb_n -> aok_d (40) |

All MEASURED (Vivado 2023.2 route_design, 0 routing errors, `^TPCL_EXC_AUDIT unbound=0` on every
run: every inter-clock path carries a datapath-only bound). Every run's cgroup peak is AT the 11G
cap (swap 3.9-7.2 GB beside it): the appetite is above 11 GB and is not known.

Worst 20 routed paths of r12 (report_timing on routed_base.dcp, `r12_125/an/worst20*.txt`):
all 20 start at `u/tl/rb_n_reg[0][1]_replica` (RX buffer 0's chunk count); slack -1.327 .. -1.030;
36-41 logic levels (CARRY8 11-12, LUT6 ~20); datapath 8.8-9.3 ns = logic 2.9-3.7 ns + route
5.3-6.1 ns (route 60-66%). Endpoints: aok_d (watchdog), rda_a_s / rda_l_s (read-port address),
rwen(3) (lane 3's landing decision), rb_bm (commit bitmap), k_rxd(3) CE (lane 3 duplicate
counter), tbl_lane. Cells on the paths, by count: `used` 426, `k_rxd` 335, `rb_n` 178, `rb_rcrc`,
`rda_a_s`, `rb_alloc`, `tbl_lane/tbl_slot`, `rb_bm`, `rb_key`.

ONE STRUCTURE: the RX buffer bookkeeping in tp_link's single variable process, evaluated
sequentially in one cycle: release (bitmap-complete compare `c < rb_n(e)`, 32-bit natural, plus a
double dynamic-index clear `used(tbl_lane(..))(tbl_slot(..)) := '0'` per chunk) -> the 4 lanes'
commits in series (buffer lookup on rb_key, allocate, `used(l)(cm_land) := '1'`, rb_bm, tbl) ->
each lane's header-end free-slot search over `used(l)` -> the read-port address from tbl and the
watchdog's outstanding test. Not a wide mux over the 8 cores, not the CRC, not a priority encoder
in isolation. Congestion: none (report_design_analysis -congestion: no window above level 5
placed or routed); the route share is distance and fan-out (`used` fans out to all four lanes' slot
searches and the release), not congestion.

Utilization (routed, r12): block 28,872 LUT (21,742 logic + 7,130 LUTRAM), 17,341 FF, 72 RAMB36 +
4 RAMB18 (74 tiles), 1 DSP, 6,415 CLB = 11.67% of the SLR0 pblock; tp_link 17,302 LUT / 10,901 FF /
56 RAMB36; wrapper own logic 10,082 LUT of which 6,394 LUTRAM (the staging RAM and lane FIFO
output stages). Plan estimate was ~3k-4.5k LUT for the engine (ESTIMATE): MEASURED 17.3k.

Proposed restructuring (not implemented): take the RX buffer bookkeeping out of the per-lane loop
into ONE registered commit/release unit that handles at most one event per cycle from a small
queue (four lane trailer latches plus the release request, arbitrated), and keep the per-lane slot
pools as registered free lists (or a `used` bitmap updated only by that unit, read by the lanes one
cycle later). Reason: every remaining path is this chain, it is sequential across lanes only
because one process updates shared variables lane by lane, and the event rate does not need it (a
lane commits at most one chunk per ~260 cycles, so 4 lanes + releases need well under one event per
cycle). Bound the small counters (cut 10, `sm_arr`, benches pass, not routed) in the same change.

### Mutation and bench evidence for the landed state (b4e4748e)

Benches from a git-archive snapshot: tb_tp_link PASS 4 (176 / 61 / 61 / 50 checks), tb_tp_card_link
PASS 1 (123), tb_jc_tp_top PASS 1 (71), the same counts as before any change. Teeth of the RAM
split: T1 (txa one beat ahead) KILLED on all four tp_link rows; T2 (RX lane select not delayed)
KILLED on _2l and _7l (one-lane rows cannot see it). T3 (last-beat ck_tmr clear removed: behaviour
this work preserved, not changed) SURVIVED all four rows: a pre-existing coverage gap.
Mutation tables: see the ledger entry (X125 discussed there).

### Traps hit (addendum)

- A report-only Vivado (the r12 path analysis) was launched while another track's Vivado was
  running: the script printed the presence and did not wait. Two Vivados ran for a few minutes;
  the box stayed up (13 GB available afterwards). The analysis script must gate on presence.
- The explore-directive run segfaulted in post-route phys_opt (rc 139): no TPCL_DONE, correctly
  reported as TPCLRUN_FAIL by the sentinel gate.
