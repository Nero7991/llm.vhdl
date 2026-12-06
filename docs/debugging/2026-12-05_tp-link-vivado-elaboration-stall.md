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

## ADDENDUM 2026-12-05 (later, RXBK agent): the RX buffer bookkeeping restructured; gate MET

Question (main-session ruling, recorded in tp1-ledger.md): implement the proposal above (one
registered bookkeeping unit, one event per cycle from a small queue of the four lanes' trailer
latches plus the release, slot pools updated only by that unit), fold in cut 10, and close routed
clk_core WNS >= +0.3 ns at 125 MHz; stop after two restructured runs that miss.

Answer: MET on the second restructured run. Tree 57c2881f: routed clk WNS **+1.190 ns** at 8.000 ns
(TPCL_GATE PASS), 0 failing endpoints, every lane clock >= +4.040 ns setup, hold >= +0.007 ns,
TPCL_EXC_AUDIT unbound=0. MEASURED, Vivado 2023.2 route_design, 0 routing errors,
/mnt/storage/fk33_builds/scratch/tp1/rxbk/r2_125/. 200 MHz (information, one run, not iterated):
-0.458 ns (r2_200).

### Structure (rtl/tp_link.vhd header note "RXBK")

- Each RX lane's good DATA trailer writes a per-lane commit latch (dq_*: key, chunk, count, exp,
  rcrc, landing slot); rx_release writes a release latch (rel_*, with rx_key). The ACK field of
  every frame is still applied one cycle after its trailer (cm_*), as before.
- Stage A: one waiting source (lanes 0..N_RX-1, then the release) is moved into ev_* round robin.
  Stage B: the next cycle applies ev to the buffers (allocate / duplicate / commit, or release).
- Slot pools: bsl(e, l) = lane l's slots that hold buffer e's chunks, written only by stage B (bit
  set at commit, whole set cleared at release, replacing the per-chunk dynamic-index clears). Lane
  l's free list at a DATA header end = not OR_e bsl(e, l), minus the slot of its own commit still
  in dq or ev. A bitmap rather than a FIFO free list: a release frees up to NCHUNK slots at once,
  which a bitmap does in one write.
- rb_full(e) is a registered flag (all rb_n chunks in), replacing the 32-bit natural compares.
- The read-port address, rx_done and the watchdog's "RX outstanding" read start-of-cycle state, so
  nothing of this cycle's stage B feeds them.
- TX buffer completion (tb_busy, k_mtx) is evaluated once per cycle after every lane's ACK field
  (it was per lane inside apply_ack: a serial increment chain).
- Run 2: received ARGX frames are decided for all lanes at once (below).
- Cut 10 folded in (bounded ranges, sm_arr).

No event is lost (DERIVED): stage A serves one source per cycle with no back-pressure, so with
round robin a waiting source is served within N_RX + 1 cycles; one lane's DATA trailers are at least
HB + PB + 1 cycles apart (header HB beats, payload PB beats, trailer); CHK refuses
N_RX + 1 > HB + PB at elaboration (card 5 <= 260; 7-lane bench 8 <= 36). Hence a lane's latch is
empty whenever its next trailer arrives, and at most one commit per lane is pending at any header
end. Queue depth: one entry per lane plus one release (N_RX + 1 = 5 at the card). NSLOT is
NRXBUF * NCHUNK + 2 (was + 1) so the pending commit's slot never starves a landing (same RAMB36
count per lane at the card: 2,816 -> 3,072 beats, 6 x 512). A full latch is never silent: an
assertion (severity failure, every bench) and proto_err. A release while one is pending is refused
as a protocol error; rx_done is held low from the rx_release cycle until the release is applied, so
a caller that releases on rx_done cannot do that.

Latency (DERIVED from the RTL): a commit (rb_bm, ack_req, k_rxm) lands 2 .. N_RX + 2 cycles after its
trailer (was 1): +1 .. +5 cycles at the card (8 .. 40 ns at 125 MHz); the ACK frame start follows by
the same amount. A release applies 2 .. N_RX + 2 cycles after rx_release (was the same cycle);
rx_done falls at the same cycle as before. MEASURED (tb_tp_link, one lane, c82f9de3 vs 57c2881f,
the per-case "exmax" = the longest msg_ready -> release exchange): C1 clean 539 -> 540 cycles,
C7 / C13 539 -> 540, C4 / C5a / C5b +1 (3527 -> 3528, 8527 -> 8528), C6 125333 -> 125335, C8
3565 -> 3566. The fault cases (C2, C3, C9, C12) move both ways (C9 2112 -> 1921, C12 3805 -> 3510,
C3 1831 -> 1870): their random injectors draw per frame, so any timing shift changes the whole fault
sequence; they are not latency measurements.

### Procedure and evidence (MEASURED)

| run | tree | change | 125 MHz clk WNS | worst path |
|---|---|---|---:|---|
| r12 (before) | b4e4748e | cuts 1-9 | -1.327 (298 failing) | rb_n -> release -> 4 lanes' commits -> slot search -> aok_d, 36-41 levels |
| rxbk r1_125 | 94b33be0 | RXBK unit + cut 10 + C15 | +0.247 (0 failing; gate MISS by 0.053) | cm_h(0) -> lane-ordered ARGX receive -> k_oer, 33 levels (CARRY8 16) |
| rxbk r2_125 | 57c2881f | + parallel ARGX receive | **+1.190** (gate PASS) | wrapper role_l -> tx_up -> TX lanes' frame start (ln_b / ln_c / ck_avoid) -> hb_tmr reset, 20 levels |
| rxbk r2_200 | 57c2881f | same, 5.000 ns (info) | -0.458 | f_cnt -> TX lanes -> hb_tmr reset, 22 levels |

r1: all 55 clk paths under 1.2 ns of slack ran through the received-ARGX chain (31 into k_oer, 24 into
k_rxd): lane l's "kk <= ar_key" read ar_key as rewritten by lanes 0..l-1. Run 2 decides every lane at
once: lane l is taken iff its key is above the latched key (if valid) and above every lower lane's
ARGX key of the cycle; this is the same set the lane-ordered rule takes (a key not taken is at or
below the running maximum), and the highest taken lane's frame is latched (the old last write).
k_axr and k_oer add per-cycle counts once.

Memory: every run reached the 11G cap (r1 swap 4.2 GB, r2_125 5.3 GB, r2_200 3.8 GB beside it); the
appetite above 11 GB is not known. Wall 585 / 630 / 680 s.

Utilization (routed, report_utilization, harness block = tp_card_link + tp_link):

| | r12 (b4e4748e) | r2_125 (57c2881f) |
|---|---:|---:|
| block CLB LUTs | 28,872 | 24,357 |
| LUT as logic / memory | 21,742 / 7,130 | 17,213 / 7,144 |
| CLB registers | 17,341 | 17,035 |
| BRAM tiles (RAMB36 + RAMB18) | 74 (72 + 4) | 74 (72 + 4) |
| CLB | 6,415 | 5,250 |
| tp_link LUT / FF / RAMB36 | 17,302 / 10,901 / 56 | 12,729 / 10,626 / 56 |

### Benches and teeth (git-archive snapshot of 57c2881f, GHDL, --jobs 1)

tb_tp_link PASS 189 checks (was 176: + C15's 13), tb_tp_link_2l 61, tb_tp_link_7l 61,
tb_tp_link_full 50, tb_tp_card_link PASS 123, tb_jc_tp_top PASS 71.

Coverage gap closed: C15 (tp_link_bench SUITE 0, CHECK_MASK bit 7). A's 5-chunk message lands while
every B->A ACK is lost for 1200 cycles (timers ~1000-1150 of T_RTO 2000), A's TX lane goes fully down
500 cycles (timers frozen, one lane: no failover), re-up resends all, ACKs lost 1300 more cycles.
With the last-beat clear the timers restart at the resend: rto=0, resent=5, dup=5 (MEASURED,
tb_tp_link). Mutation rows: see the ledger entry (M15, A9, M16).

### Mutation table (sim/mutate_tp_link.sh, snapshot of 57c2881f)

rows=32 mismatches=1. All pre-existing rows keep their declared outcome except A1. New rows: M15
KILLED (first kill: "C15 no RTO expiry: a resent chunk's timer restarted at the end of its
resend"), A9 SURVIVED (its attribution control), M16 KILLED by "(assertion failure): tp_link: RXBK
commit latch overflow on RX lane 0" at 3,356 ns.

A1 (M4 = heartbeat off, CHECK_MASK 27, expected SURVIVED) is now KILLED, by C9's fault-injector
SENTINEL ("bursts, drops, ACK drops and downs all fired"), not by any heartbeat check: under M4,
C9 injected cut=0 (c82f9de3 under the same mutant: cut=9, A1 SURVIVED, MEASURED in
scratch/tp1/rxbk/mut0). Probe (scratch/tp1/rxbk/a1probe, M4 + per-message cycles printed): message
21's msg_ready landed at s1 = 3081 of the 20,011-cycle C9 schedule, inside B's RX-only down
(3000-3700); with no heartbeat, the ACK that would report B's RX back up was lost (p_ackdrop 0.15)
and nothing else flowed (B waits on message 21), so A sat frozen 20,854 cycles until the next
period's down edge produced another ACK. Fewer frames in flight, so no down cut a frame. This is the
no-heartbeat liveness hole that heartbeats exist for (R1 D5), reached here because the injector
draws per frame and the RXBK latency moved the draw sequence. Not an RTL defect. The row's premise
(C9's cut sentinel fires under M4) depends on timing, the same class as X125 in
mutate_tp_card_link.sh; it needs a premise that does not (owner: whoever next edits
tp_link_bench's C9 or the A1 row). Left as a reported mismatch, not re-declared.

### Measured and REJECTED (do not retry)

- "Pipelining cuts on the single-process bookkeeping will converge": r7..r12 scattered around
  -1.5 ns; the restructure moved WNS by +1.574 ns in one step.
- "The RXBK unit alone closes it": r1 +0.247, short by 0.053 ns; the lane-ordered ARGX receive was
  the next serial-across-lanes chain.

### Traps hit (mine)

- A GHDL run started from the working tree failed one row with "file ... has changed and must be
  reanalysed" because I edited the bench while the background run used the library (the known
  mcode trap); the gate rows were rerun from git-archive snapshots.
- Two waiters on the same run were started; harmless (no Vivado), but it is the "presence is not a
  queue" shape: chain on the runner's own sentinel.

### Open, not yet answered

- Two or more ARGX frames committing on different lanes in the SAME cycle (the case where the
  parallel rule differs in structure from the lane-ordered one) is not known to occur in any bench;
  the equivalence above is an argument, not an oracle comparison.
- 200 MHz: -0.458 ns, TX-lane frame start into hb_tmr; not iterated (reported only).
