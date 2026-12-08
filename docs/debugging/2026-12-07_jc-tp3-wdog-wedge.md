# 2026-12-07: TP phase 3 pair wedged after one sequencer watchdog

## The question

2026-12-07, Jungle Cat, both dies on jccard_tp3g (tp1 cb0961a4), 27B TP phase 3 images loaded
(JCVERIFY_PASS 13946 / 3 / 28 per die). During a throughput sweep (s7_throughput.sh with lane-mask
overrides, position 500): 4x4 (masks 0xF/0xF) passed at 13.41 tok/s; the next run, A->B 0xF / B->A 0xC,
failed `JCLOOP_FAIL tp3: die B stopped ENGINE_ERR`; then 0xC/0xC failed; then 0xF/0xF (the config that
had just passed) failed. Why, and how to recover?

## The answer

Two defects. (1) The trigger: the host started die B's engine two broker round trips before die A's,
and die B's first TP exchange (step 9) waits for die A's message; in passing runs that wait is already
20-25 ms, and in the failing run it was 32.43 ms, which is the sequencer watchdog (WDOG_LIMIT about
4.05M cycles at 125 MHz). (2) The wedge: the watchdog path in `rtl/seq_desc_fetch.vhd` never
acknowledges the in-flight unit, so after the abort every later token stalls at step 0 until a
reprogram. The lane masks were not the cause.

## Procedure

1. Read die B's seam after FAIL 1 (`jc_seam.py seam --manifest`): `status 0x604 err_code=6 (DESC)`,
   ERR_INFO 0x00090094 = D's own code 4 (WDOG) at step 9, 9 descriptors completed. So a unit did not
   finish; DESC is how the seam reports any D error (`rtl/fk33_seam.vhd` :149-152).
2. TP counter pages (`*.tp3.json`): die B ex_max 32432 us, die A ex_max 5.4 us; A msg_tx 2, B msg_rx 1;
   rto 0, failover 0, no TP latch. The link itself was healthy (B committed all chunks it was sent).
3. Re-ran with a symmetric mask and then the passing mask: both failed. Seams on BOTH dies now: WDOG at
   step 0, "steps issued 0", cycles 4000037 (B) / 8000037 (A). A state left by the first failure, not
   a mask effect.
4. Offline RTL read (agent, no hardware): the WDOG path S_WAIT -> S_ABORT -> S_TOKDONE
   (`seq_desc_fetch.vhd` :866-919) never sends u_ack (only S_COMPLETE does, :1060) and never clears
   armed / done_seen (:707-712). Units hold done as a level until u_ack (`seq_vec_issue` V_HOLD :295,
   :487-492). Under TP_LINK the VEC_RES3 start is gated by rx_valid, which only rst clears
   (`llama_top.vhd` :2946, :3086, :3233). Step 0 (VEC_NORM) uses the same vector unit, so the next
   token waits one WDOG window (die B: the orphaned job completed later and holds done: 4.0M) or two
   (die A: its job still waits for B's second message: 8.0M). Both counts match.
5. Searched for a host-side reset: the engine rst comes only from the clock MMCMs' lock
   (`gen_jc_card.py` :1536-1610, USE_RESET false). Seam ABORT, SEQ_RESET, CLR_ERR, TP START / LINK_RST /
   PMA_INIT do not reach it; tp3g has no power page (no WAKE_RESET). Recovery = reprogram both dies and
   reload (HBM does not survive a reprogram: plan 2026-11-04 A6).
6. The skew: `tools/jc/jc_loop.py` ran `start(B); start(A)`, where `start` reads STATUS before writing
   CTRL, so A's START followed B's by B's write reply plus A's STATUS read.

## Evidence

```
seam B (after FAIL 1): status 0x00000604 err=1 err_code=6 (DESC); ERR_INFO=0x00090094
  D's own code 4 (WDOG) at step 9, 9 descriptor(s) completed before it.
  progress steps issued 10 last issue at cycle 58787 (the current or last step has run 4054687 cycles)
tp3 page B: ex_max_us=32432.376 msg_tx=1 msg_rx=1 rto=0 failover=0
tp3 page A: ex_max_us=5.408     msg_tx=2 msg_rx=1
seam A, B (after 0xF/0xF FAIL): ERR_INFO=0x00000004 D's own code 4 (WDOG) at step 0; steps issued 0
  cycles 8000037 (A) / 4000037 (B)
```

## Measured and REJECTED (do not retry)

- **Lane masks without lane 0, or asymmetric masks, hang the exchange.** Rejected: `tb_tp_card_link`
  case C3 already runs a mask without lane 0 and an asymmetric pair and passes (checks=135); FAIL 1's
  counters show a healthy link; and 0xF/0xF failed in the same wedged state. Ledger lines that said
  "asymmetric masks hang" are withdrawn.
- **A new TP START (new epoch), LINK_RST, PMA_INIT, SEQ_RESET, CLR_ERR or a seam ABORT clears it.**
  Rejected by the RTL read in step 5; the subsequent runs did all of these and still stalled at step 0.

## Measurement traps hit

- The first failure was read as mask-caused because the configurations changed between the passing and
  failing runs. The control (re-run the passing config) was run only after two more failures. Run the
  passing config again immediately after any first failure.
- The sweep's waiter gated on `S7_PASS`; s7_throughput.sh prints `S7_DONE`. Gate on what the script prints.
- bc_program_tp3.sh's `BCPROG_DONE` lands on the same line as the bridge's unterminated telemetry output,
  so a `^BCPROG_DONE` grep misses a successful program.

## Fixes

- Host (tp1 3d003ac4): `jc_loop.start_pair` reads both STATUS words first, then writes the two STARTs
  back to back (one round trip apart). Test: the two tok_loop START writes must be adjacent broker
  calls; the old call order fails it.
- RTL (tp3h-diag a6b583e8, in jccard_tp3h): orphan ack on the abort path; a 2^30-cycle watchdog for
  steps waiting on the peer (8.59 s, 265x the 32.43 ms that tripped); a TP flush in llama_top on abort.
  Bench tb_seq_desc_fetch_abort (26 checks; removing the orphan ack fails 11).

## Open, not yet answered

- ANSWERED 2026-12-08 (see below): die B ex_max under start_pair.
- The skew is still inferred from ex_max, not timed directly.
- The TP flush has no bench that aborts during a TP exchange.

## Addendum 2026-12-08: start_pair on the reloaded tp3g

MEASURED (tp3 counter page, s7_throughput.sh 4x4c at position 500, masks 0xF/0xF, same bitstream):

```
before (s7b, start(B); start(A)):  B ex_max_us=29685.016  A ex_max_us=1847.632  tok_s=13.413
after  (s7e, start_pair):          B ex_max_us=11814.392  A ex_max_us=1817.448  tok_s=13.732
```

Die B's worst wait went from 92% of the 32.43 ms WDOG to 36%. The residual is one broker round
trip between the two CTRL writes; only the RTL fix (TP-wait watchdog 8.59 s in jccard_tp3h)
removes the risk.

## CORRECTION 2026-12-08 00:45 ET: start_pair is not sufficient

The addendum above read start_pair's 11.81 ms as margin. The next row on the same load (s7e r5, T_RTO
5 us, masks 0xF/0xF) wedged with the identical signature:

```
seam/status: die B ENGINE_ERR; A msg_tx=2 msg_rx=1; B msg_tx=1 msg_rx=1; rto=0 failover=0 both dies
B ex_max_us=36812.104   A ex_max_us=5.408
```

So the host START gap still reaches past 32.43 ms on some runs (CoE round-trip jitter; one broker round
trip separates the two writes). The host change lowers the rate; it cannot remove the failure. Only the
RTL TP-wait watchdog in jccard_tp3h does. Withdrawn: "margin went from 8% to 64%" as a statement of
safety (the single-run number stands as a measurement).

Trap: die B's per-lane `stale` counters (17-97k) look like a failure signature next to the FAIL rows but
are equally present on passing rows (cumulative across runs). Not a discriminator.

Next: s7_throughput.sh now passes `--phase-log`, so the gap between the two START writes is recorded per
run instead of inferred from ex_max.
