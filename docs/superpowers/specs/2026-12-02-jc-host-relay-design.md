# JC host relay: where the ~91 ms/token goes, and the lean relay (2026-12-02)

Branch `relay` (from `jc-card` at ad594f50). Host software only: no RTL, no bitstream. Every number
is labelled MEASURED (with its source), DERIVED (with the arithmetic) or ESTIMATE (with the
assumption).

## 1. The question

Record `docs/debugging/2026-12-02_jc-embedding-in-hbm-silicon.md` leaves the Jungle Cat pair at
7.95 tok/s on the fabric and 4.49 tok/s in the web UI. Where does the difference go per token,
and which host-side change buys the most tok/s for the least effort?

## 2. The breakdown

### 2.1 What the logs can and cannot say

The available logs (`/mnt/storage/fk33_builds/embhbm_silicon_2026-12-02/`: `ctx_*/n500/*.loop.out`,
`*.loop.err`, `webui*/server.log`, `webui*/req_*/facts.json`, `ui_loop_log_tail.txt`) have no
per-token timestamps. The only timestamps are the web UI's first-id and last-id arrival times
(`facts.json` `t_first`, `t_last`) and the context test's per-run wall time. The per-token split
below is therefore a cost model built from MEASURED per-call costs, checked against the one
MEASURED total. The instrumentation that would measure it directly is now built (section 6.2:
`jc_loop.py --phase-log`, `tools/jc/phase_report.py`).

### 2.2 Totals

| term | value | label and source |
|---|---|---|
| UI token time | 222.6 ms | MEASURED: `webui/req_20261202_000502_0002/facts.json`, (t_last - t_first) / 119 = 26.490 s / 119 |
| fabric, K1 | 15,727,348 cycles (A 7,964,044 + B 7,763,304) | MEASURED, `2026-12-02_jc-swiglu-wide-silicon.md` (same bitstream) |
| fabric, position 500 | 20,094,100 cycles (A 10,151,445 + B 9,942,655, means of 4 runs) | MEASURED, `ctx_gather/n500/*_seam_{A,B}.txt` "last job cycles" |
| fabric slope | 8,733.5 cycles per position | DERIVED: (20,094,100 - 15,727,348) / 500; linear in position is an ESTIMATE |
| fabric at the UI's positions | 131.8 ms | DERIVED: ids at positions 26..144, mean 85; 15,727,348 + 85 x 8,733.5 = 16,469,696 cycles / 125 MHz |
| host share | 90.8 ms/token | DERIVED: 222.6 - 131.8 |

The 7.95 tok/s (125.8 ms) quoted for the fabric is the K1 figure; at the UI's positions the fabric
is 131.8 ms, so the host share is ~91 ms, not ~97.

### 2.3 Where the 91 ms goes (legacy `jc_loop.py`, loop driver on the BC-250)

Per-call costs, MEASURED 2026-11-12 on the BC-250 after the QUICKACK fix
(`2026-11-12_jc-broker-die-switch-delayed-ack.md` section 4, `prof_loop.py`): STATUS read 5.6 ms,
OUT_COUNT read 6.8 ms, OUT_ACK write 3.1 ms, LINK_CONSUMED read (after a write) 3.1 ms; same-die
read 5.43 ms, alternating dies 7.22 ms. Read as: a write or a read that follows a write ~3.1 ms
(frame plus one poll), a read that follows a read on the same die ~5.4 ms (plus the poll that
releases the previous response), a die switch +1.8 ms. ESTIMATE: these still hold on the current
broker and BMC path (three weeks and several bitstreams later).

Legacy decode iteration (`decode()` before this branch): A STATUS, B STATUS, B OUT_COUNT, B OUT_ACK,
B LINK_CONSUMED, A OUT_COUNT, A OUT_ACK. Period P = 2 x 5.6 + 2 x 6.8 + 2 x 3.1 + 3.1 = 34.1 ms
(DERIVED, the profile's own per-call means).

| term | ms/token | label and arithmetic |
|---|---|---|
| relay: wait for the next B OUT_COUNT read | 17.1 | ESTIMATE: uniform phase, P / 2 |
| relay: B OUT_COUNT, wr OUT_ADDR, rd OUT_DATA, wr OUT_ACK, rd LINK_CONSUMED, switch + wr NEXT_TOKEN | 22.7 | DERIVED: 5.4 + 3.1 + 3.1 + 3.1 + 3.1 + 4.9 |
| **relay total** | **39.8** | DERIVED |
| RESEND, one: wait P/2, B STATUS after a switch, rest of the iteration, then B CRC_FAILS, LINK_DOWNS, POS, A RESENDS, A CTRL | 74.5 | DERIVED: 17.05 + 7.2 + (5.4 + 3.1 + 3.1 + 7.2 + 3.1) + (7.2 + 5.4 + 5.4 + 7.2 + 3.1) |
| RESENDs per token in the UI answer | 0.78 | MEASURED: 78 `paused` lines over positions 45..144 (`ui_loop_log_tail.txt`, the 4,000-character tail) |
| **RESEND total** | **58.1** | DERIVED: 0.78 x 74.5, if every drop hits the frame in flight (section 3) |
| proactive CoE reconnect every 270 s | < 1 | ESTIMATE: one re-identify per 270 s, amortized; not measured |
| model total | 229.6 ms | DERIVED: 131.8 + 39.8 + 58.1 |
| measured | 222.6 ms | MEASURED. The model is 3.1% high |

Five-line summary: fabric 131.8 ms; B-to-A relay ~40 ms (17 of it waiting for the 34 ms poll
iteration to come round); RESENDs ~58 ms (0.78 per token x ~74 ms each); everything else under
1 ms; model 229.6 vs 222.6 MEASURED.

If drops did NOT hit the frame in flight, RESENDs would cost only host time while B computes
anyway, and the model would give ~172-180 ms (5.6-5.8 tok/s; ESTIMATE: 131.8 + 39.8 plus up to ~8 ms of RESEND traffic delaying the relay), far from the measured 222.6. The
fit is consistency, not proof; section 3 says what settles it.

### 2.4 Measurement traps

- **The context-test wall times are not a per-token measure here.** `jc_ctxtest.sh` runs
  `jc_loop.py` on the WORKSTATION against `$W/broker.sock`, the ssh-forwarded broker socket
  (step7.sh `JC_SOCK=$W/broker.sock`), while the web UI runs it on the BC-250 next to the broker.
  Each call pays the forward (`2026-11-12` record: 46.6/19.6 ms per read through the forward
  before QUICKACK, 10-12 ms local), and the wall also holds the `--open-only` program stream and
  the seam dumps. The 306-314 ms/GO of `ctx_gather` output runs is not comparable to the UI's
  222.6.
- **K1 fabric is not the fabric at the UI's positions** (125.8 vs 131.8 ms, section 2.2).
- **The UI log tail is truncated** (4,000 characters): RESEND counts come from the positions it
  covers, not from the whole answer.

## 3. The RESENDs: why die B's RX drops (read only)

MEASURED, `paused` lines per run (`*.loop.out`) against the context test's wall times
(`ctxtest.log`):

| build | run | pauses | wall s | per position | per second |
|---|---|---|---|---|---|
| jccard_a450s1c | input r1 / r2 | 501 / 501 | 797 / 805 | 1.00 | 0.63 |
| jccard_a450s1c | output r1 / r2 | 802 / 820 | 1283 / 1282 | 1.60 | 0.63 |
| jccard_ajob1d | input r1 / output r1 | 490 / 706 | 789 / 1269 | 0.98 / 1.41 | 0.62 / 0.56 |
| jccard_blanes2 | input r1 / output r1 | 174 / 197 | 670 / 701 | 0.35 / 0.39 | 0.26 / 0.28 |
| jccard_swgw1 | input r1 / output r1 | 277 / 368 | 176 / 325 | 0.55 / 0.74 | 1.57 / 1.13 |
| embhbm, host rows | input r1 / r2 | 296 / 294 | 155 / 208 | 0.59 | 1.91 / 1.41 |
| embhbm, gather | input r1 / r2 | 288 / 278 | 114 / 65 | 0.58 / 0.56 | 2.53 / 4.28 |
| embhbm, gather | output r1 / r2 | 320 / 302 | 157 / 153 | 0.64 / 0.60 | 2.04 / 1.97 |

- On the current bitstream the count is fixed per POSITION, not per second: the gather input runs
  differ 1.75x in wall time (114 vs 65 s) with 288 vs 278 pauses. On `jccard_loop5` (2026-11-12)
  the drops were time-based LINK_DOWNS at 0.3-0.45 per second, independent of traffic, with CRC
  fails ~0. The current behaviour is not loop5's. On the older builds (a450, ajob1d) the rate is
  ~0.6 per second at near-equal walls, so time-based and position-based cannot be told apart
  there; the per-position rate differs by bitstream (0.35 to 1.6).
- Only one frame is ever in flight: die A's F_XW waits for `link_credit >= p`, i.e. B has popped
  frame p-1 (`rtl/tok_loop_fsm.vhd`). A frame-coupled drop therefore always lands on the frame B
  is waiting for, and its RESEND is on the critical path.
- `rs_paused` (B's STATUS bit 4, LINK_STATUS bit 8) gates only B's link timeout counter
  (`rtl/tok_loop.vhd` line 208, `tok_loop_fsm.vhd` F_ROWEXP); B consumes the next good frame
  whenever it arrives, and the next good frame clears `bad` and `down` (`rtl/jc_link_rx.vhd`). A
  drop between frames costs nothing on the fabric, only the host's RESEND traffic, and the
  re-sent frame is then a duplicate B refuses as SEQPOS_BAD.

Hypotheses, none tested here: (H1) a chan_up fall on B's simplex RX at traffic onset (LINK_DOWNS);
(H2) the frame corrupted by a supply transient when an engine starts or stops (die A finishes its
position just before it sends; B starts just after it receives), which would track the bitstream's
clocks and activity, as the per-build rates do (CRC_FAILS); (H3) the GTGREFCLK reference clock,
outside the supported envelope (UG578, open item of 2026-11-12), which would raise CRC fails per bit
transferred. Which counter rises per pause separates them, and no existing log records it (the
legacy loop prints only the position). This branch prints it at no cost (section 6.3).

## 4. Options, ranked by tok/s per effort

Predictions use the section 2.3 per-call costs. Lean-relay critical path per token: half a poll
period (one same-die block read, 5.4 ms) plus the read, then a switch and the NEXT_TOKEN write:
2.7 + 5.4 + 4.9 = 13.0 ms (DERIVED). Per RESEND: the same chain ending in the CTRL write, 13.0 ms
(DERIVED). After the relay the housekeeping (A STATUS block, A OUT_ACK, B drain, B STATUS, ~20 ms)
runs while die A computes (~65 ms) and is off the critical path (DERIVED from the same costs).

| rank | option | UI ms/token after | UI tok/s | effort | ruling |
|---|---|---|---|---|---|
| 1 | **Lean relay in `jc_loop.py`** (`--relay fast`) | 131.8 + 13.0 + 0.78 x 13.0 = 154.9 | **~6.5** (6.3-6.6) | host only, done on this branch | build now (done) |
| 2 | Root-cause and fix B's RX drops | 144.8 (RESENDs gone) | ~6.9 (+0.45 on top of 1) | read the per-pause counters (free, built), then RTL, refclk or board work | next: read the counters on the first silicon run of 1 |
| 3 | Cut the per-call CoE cost in the broker (batch a frame with its first poll, fewer polls per op) | ~144 if calls halve (ESTIMATE) | ~6.9 | medium-high: the exactly-once ledger in `jc_broker.py` is safety-reviewed code | after 2 |
| 4 | RTL autonomous frame repeat on A, silent duplicate drop on B | ~145.7 (RESEND ~1 ms) | ~6.9 | two card builds (~47 GB each, alone), both dies, silicon gates | after 2: only worth it if the drops are corruption, not channel loss |
| 5 | In-broker relay thread | 154.9 - < 1 | ~6.5 (+0.04) | medium | not worth it: the Unix-socket hop is ~0.1-0.2 ms (ESTIMATE) against 5.4 ms CoE calls, and one CoE connection serializes everything anyway |
| - | Shorter poll intervals | - | - | - | already none: the legacy loop and the broker have no sleeps on the normal path; the "interval" is the 7-call iteration, which option 1 replaces |
| - | A fitted B-to-A lane | 131.8 | 7.6 (ceiling at these positions) | hardware, Oren's decision | open (`2026-12-02-jc-embedding-in-hbm-design.md`) |

The in-broker relay proposed in the embedding spec (~7.1 tok/s, ESTIMATE) assumed the saving came
from removing client round trips. Against these numbers it does not: what costs is the number of
CoE calls between seeing the id and writing it (5 in legacy) and the 7-call poll period, and both
can be cut in the client.

## 5. Advice taken (Fable-model agent, 2026-12-02) and rulings

Questions put: is the OUT_DATA side effect of the hot block acceptable; is relaying LAST_ARGMAX
sound; can the RESEND read-back use a cached baseline; does the evidence show drops hit the frame
in flight; is the ranking right.

1. **OUT_DATA in the hot block: keep it.** Its read only advances `oaddr`; nothing else keys off
   it, and `drain()` seeks OUT_ADDR before every OUT_DATA read. A retried block read
   double-increments `oaddr`, which the seek erases, so the block must retry on WindowUnknown like
   rd32. **Ruling: adopted** (`Die.rdblk`, `retry_read`).
2. **LAST_ARGMAX with the drain cross-check: sound, no tearing.** F_ARG sets `last_arg` one cycle
   before F_PUSH bumps `n_gen`; RD_INC reads item 0 (OUT_COUNT) cycles before item 4
   (LAST_ARGMAX); B cannot reach the next F_ARG before A has the relayed token. Advice: make an
   OUT_COUNT step of 2 a loud failure, since it would mean the ordering argument broke. **Ruling:
   adopted** (`JCLOOP_FAIL relay: ... in one poll`); the drained id must equal the relayed one or
   the run fails (`JCLOOP_FAIL relay mismatch`).
3. **Cached RESENDS baseline: wrong both ways** (a RESEND with no frame held is dropped without
   counting; at the cap it sets `exh` instead). Advice: on WindowUnknown pulse once more instead of
   proving; a duplicate RESEND is refused by B as SEQPOS_BAD, whose `bad` flag gates only the
   timeout counter, and the next good frame clears it. **Ruling: adopted for `--relay fast`'s
   RESEND only** (`resend_fast`): one re-pulse, a second WindowUnknown fails the run. This departs
   from the 2026-11-11 rule (CTRL pulses never retried) for this one pulse, on the RTL reading
   above; legacy keeps the old rule. No read before the pulse (saves ~5.4 ms per RESEND).
4. **Drops in flight: justified, one caveat.** Only one frame is ever in flight, and a count fixed
   per position under 1.75x wall-time variance is strong evidence of frame coupling; but
   corruption (CRC_FAILS) and channel loss at traffic onset (LINK_DOWNS) decide option 4
   differently. Advice: log the deltas of CRC_FAILS, LINK_DOWNS, SEQPOS_BAD and FRAMES_GOOD per
   pause, already in the hot block. **Ruling: adopted**: each fast pause line carries them, and
   every pair run (either relay) ends with a `jc_loop: link ...` totals line. SEQPOS_BAD rising
   after a RESEND means the RESEND re-sent a frame B had (an idle drop, off the critical path).
5. **Ranking: (a) lean relay, (d) root cause, (e) CoE cost, (c) RTL repeat, (b) in-broker relay.**
   A link losing most frames is a correctness and RESEND-cap risk as well as latency. **Ruling:
   adopted as the table in section 4.**

## 6. The implementation (branch `relay`)

### 6.1 `jc_loop.py --relay fast` (default `legacy`)

- Hot loop: ONE `rdn` of die B, 15 words from OUT_COUNT (0x060) to RESENDS (0x098). Its only read
  side effect is OUT_DATA advancing B's OUT_ADDR (harmless, ruling 1). PROMPT_DATA (0x05C) is
  outside the range.
- On OUT_COUNT = relayed + 1: switch to A and write NEXT_TOKEN = LAST_ARGMAX at once. A step of
  more than 1 fails the run.
- On CRC_FAILS + LINK_DOWNS above the last handled value while LINK_STATUS bit 8 (paused) is set:
  pulse A's RESEND at once (ruling 3). The legacy trigger, same counters.
- On a new LINK_CONSUMED: write A's LINK_CREDIT (prefill's critical path).
- Then, after a relay or every 0.25 s: A's STATUS/POS/N_GEN in one block, A's OUT_ACK, B's drain
  (seek, OUT_DATA, OUT_ACK; the stream and `--ids-out` still come only from here), B's STATUS, the
  cross-check, and legacy's stop and error rules.
- Host rows (`--row-src host`) still work but read A's STATUS every poll for NEED_ROW (after the
  relay, off its critical path); the fast path proper is `--row-src gather`.
- `--relay fast` refuses a single die and `--fault-polarity-at`.
- `server/llmvhdl_server.py --jc-loop-relay fast` passes it through; defaults unchanged.

### 6.2 `--phase-log PATH` and `tools/jc/phase_report.py` (task 1's instrumentation)

One JSON line per broker call (monotonic send time, round trip, die, op, offset, values) and per
loop event (`tok_seen`, `next_tok`, `pause_seen` with the four counters, `resend`, `housekeep`), in
either relay. Writes only to the file; adds no broker calls. `phase_report.py PHASE.jsonl
--fabric-ms 131.8 --skip 1` prints line-anchored `PHASE_CALLS` (round trip by op, split by die
switch), `PHASE_MS_PER_TOKEN`, `PHASE_RELAY_MS`, `PHASE_DETECT_MS` (ESTIMATE: half the gap between
count reads), `PHASE_RESEND_MS` with RESENDs per token, and `PHASE_HOST_MS`.
`llmvhdl_server.py --jc-loop-phase-log` writes it to `$DIR/ui_phase.jsonl` on the BC-250.

### 6.3 Link counters

Every pair run now ends with `jc_loop: link A frames_sent F resends R; B frames_good G crc_fails C
seqpos_bad S link_downs D` (one block read of B, two reads of A, at the end, no side effects).
Fast pause lines end `(crc_fails +x link_downs +y seqpos_bad +z frames_good +w)`; the line still
starts `jc_loop: die B paused at position`, so existing counts by grep still work.

### 6.4 Tests (NO HARDWARE): `tools/jc/test_jc_loop_relay.py`, 16 tests

Over `jc_sim_broker --loop`, which this branch extends (test code only): LAST_ARGMAX, LINK_STATUS
paused bit, LINK_DOWNS, `rdn` over the loop window item by item with read side effects,
`--loop-drop-every K` (every Kth frame A sends corrupted, resends included), and the value on each
loop `wr32` log line.

- Ids: fast = legacy = `run_prompt` without the loop; with every 3rd frame dropped, the same ids
  and the same RESEND count; the end-of-run link line has crc_fails = resends = pauses, and
  frames_sent = frames_good + crc_fails.
- Critical path, from the SIM BROKER'S log (not jc_loop's): zero requests between the B read that
  shows a new id and A's NEXT_TOKEN write; at most one (a NEXT_TOKEN in the same poll) between
  the B read that shows a drop and A's RESEND. Legacy breaks both bounds (>= 3 and >= 4), tested.
- RESEND answered WindowUnknown, `lost` and `ran`: the run completes, and `ran` shows exactly one
  SEQPOS_BAD (the duplicate B refused).
- Phase log: one line per request the broker saw, MAXN `next_tok` events, one `resend` per pause,
  every `PHASE_*` sentinel printed, both relays.
- Mutants of `jc_loop.py`, each fails a test: fast path switched off (relay bound); NEXT_TOKEN
  from the previous id instead of LAST_ARGMAX (cross-check fails the run); the same with the
  cross-check removed (ids differ); RESEND removed (run cannot finish); the second pulse removed
  (the `lost` case cannot finish).
- `tools/jc/` and the server loop-mode suites: 727 passed.

## 7. Silicon (main session only)

1. Put branch `relay` on the BC-250 as a git archive (as `~/embhbm_tree` was), e.g.
   `~/relay_tree`; restart nothing else (the broker is unchanged).
2. K1 both relays, after a rezero each: `jc_loop.py ... --row-src gather --emb-manifest <A -emb
   manifest> --resend-max 1000 [--relay fast]`; ids identical, x-outs identical.
3. Context test, gather, fast: step7.sh's `run ctx_gather pair "--resend-max 1000 --row-src gather
   --emb-manifest $MANE --relay fast --phase-log $W/relay/phase_ctx.jsonl"` with `JC_BC_REPO` on
   the new tree; gate on `^CTXTEST_PASS` and ids equal to `ctx_gather`.
4. Web UI A/B, server restarted between: the same two requests (primary colours, buck converter
   120 tokens), `--jc-loop-relay legacy --jc-loop-phase-log`, then `--jc-loop-relay fast
   --jc-loop-phase-log`. Gate: same text (`UI_TEXT_SAME`), and record both `predicted_per_second`.
   Prediction for the 120-token answer: ~6.5 tok/s (6.3-6.6, ESTIMATE), from 4.49.
5. `phase_report.py ui_phase.jsonl --fabric-ms 131.8 --skip 1` on both runs (copy each off the
   BC-250 before the next request overwrites it). The legacy run tests section 2.3's model
   (relay ~40 ms, RESEND ~74 ms each); the fast run tests the 13.0 ms figures.
6. Read the per-pause counters and the `jc_loop: link` line: CRC_FAILS or LINK_DOWNS, and whether
   SEQPOS_BAD rises (drops between frames). That decides options 2 and 4.

## 8. Open, not answered here

- The per-token split in 2.3 is a model on three-week-old per-call costs; the phase log of step 7.5
  measures it.
- Whether drops are corruption or channel loss, and why the rate moves with the bitstream.
- Whether the proactive CoE reconnect (every 270 s) shows as one long token gap.
- Prefill: the fast relay also takes LINK_CREDIT off a 34 ms poll period, but no prompt-time
  prediction is made.
