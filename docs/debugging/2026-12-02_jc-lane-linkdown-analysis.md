# JC die-to-die lane: why die B counts a link-down about once per token (2026-12-02)

## 1. The question

Verbatim from the brief, 2026-12-02: "on silicon (2026-12-02, record
docs/debugging/2026-12-02_jc-host-relay-silicon.md), the die-A-to-die-B GTY lane that carries the
10 KB residual each token shows, per 500 tokens: frames_good 500, crc_fails 17-29, link_downs
483-591, and die A needs ~0.8-0.9 host RESENDs per token. Each RESEND costs ~13 ms of a 144 ms
token. Why does die B's receiver count a link-down about once per token, and what is the cheapest
fix?"

Hardware and build: Jungle Cat, both VU35P dies on `jccard_swgw1` (die A on the `-ownpc-emb`
image), one simplex Aurora 64B66B lane (die 0 lane 0 TX to die 1 lane 0 RX, hand-fitted 100 nF
caps), 10.3125 Gb/s, QPLL1 on GTGREFCLK from a fabric MMCM on each die. Host: `jc_loop.py
--relay fast` at b1550570. Silicon data, read only: `/mnt/storage/fk33_builds/embhbm_silicon_2026-12-02/`
(`ctx_relay/n500/*.loop.out`, `ui_fast/phase{1,2}.jsonl`). No hardware was touched for this record.

## 2. The answer

**The link-downs are physical-layer error bursts whose rate scales with how hard the dies are
computing, not a per-frame or idle-gap logical event; "once per token" is a rate (about 7 per
second in decode) times a 144 ms token.** DERIVED from MEASURED counters: the down rate is
uniform across the token period (not at frame arrival), it is about 19/s when both dies compute
at once (prefill) and about 7/s when they alternate (decode), per-position counts stay at 1.0-1.2
while wall time per run varies 2.7x, and the 2026-11-12 build with far less fabric activity
measured 0.3-0.45/s in every condition including continuous frame traffic. The mechanism inside
the PHY (refclk jitter through the fabric GTGREFCLK path, supply noise, or RX elastic-buffer
errors) is NOT separated (section 8).

**The premise that each RESEND costs ~13 ms of the token is wrong.** MEASURED on the 120-token
web-UI run: tokens with no pause average 143.6 ms, with one pause 143.9 ms, with two or more
145.0 ms. A pause does not stall die B (rtl/tok_loop_fsm.vhd:211, the flag gates only the link
timeout counter) and 90% of the RESENDs re-send a frame B already holds, so the 13 ms
(PHASE_RESEND_MS, the duration of the host's action) overlaps fabric compute. The whole link
problem costs under 1% of tok/s, consistent with zero at this sample size (section 4.5).

**Cheapest fix: host side, no build.** `jc_loop.py --resend-policy needed` (default `always`,
`--relay fast` only): a CRC fail is answered at once as before; a LINK_DOWNS-only pause is
answered only when B may lack a frame, i.e. FRAMES_GOOD < min(LINK_CREDIT written + 1, prompt
length + ids relayed); a stall watchdog RESENDs a frame lost with no counter moving (a latent
hang in today's policy). Replaying the rule on the logged counters: it skips 52 of 181 RESENDs
(29%, DERIVED). Predicted tok/s effect: none measurable (ESTIMATE, below 0.3 ms per token). No RTL
fix or card build is justified for tok/s. The RTL instrumentation that would name the mechanism
is specified for the next card build (spec 2026-12-02-jc-lane-linkdown-fix-design.md).

## 3. Procedure, in order, and what each step isolates

1. **Read the counting RTL** (`rtl/jc_link_rx.vhd`, `rtl/tok_loop.vhd`, `rtl/jc_tok_top.vhd`).
   Isolates what one LINK_DOWNS increment means: exactly one falling edge of die B's
   `rx_channel_up` (synchronised from user_clk, `up_d = '1' and chan_up = '0'`). No timer, no
   frame-start path. The sticky `down` flag clears on the next good frame; committed frames
   survive (`restart` resets the parser only). `aur_reset_pb`/`pma_init` follow LINK_CTRL bits 0-1
   and the MMCM lock only, never a run event.
2. **Read the generated Aurora core** (`jccard_swgw1/.../jcc_aur_0/`). Isolates when
   `rx_channel_up` can fall: `ready_r` drops when RX_LANE_UP falls (lane SM leaves READY on
   `RX_LOSSOFSYNC`, block sync losing 16 of 64 sync headers, or on `RESET_LANES` from
   `RX_HARD_ERR` = CBCC `RX_BUF_ERR`) or when 16 NA idles arrive (A's TX channel down). The
   standard CC module is instantiated in the core, driven by `tx_channel_up`.
3. **Per-run counters** (`ctx_relay/n500/*.loop.out`, `ctxtest.log`). Rate per position and per
   second across runs whose wall time differs (input = prefill, dies concurrent; output = decode,
   dies alternate with host relay gaps).
4. **Per-poll time series** (`ui_fast/phase2.jsonl`, 1962 die-B block reads, median 6.1 ms
   apart). For each poll interval, phase after the host's NEXT_TOKEN write, LINK_DOWNS delta,
   FRAMES_GOOD delta, CRC_FAILS delta, exposure-weighted. Isolates WHEN in the token downs occur,
   relative to A's compute (0-~60 ms), the frame's arrival (50-75 ms) and B's compute (to ~135 ms).
   Same file: LINK_STATUS values, which show rx_up=0 directly, PLL/MMCM lock bits, RX FIFO overflow.
5. **Token time by pause count** (same file). Isolates the RESEND's real cost on the token.
6. **Replay of the proposed rule** on the logged counters, with the LINK_CREDIT writes and
   NEXT_TOKEN events from the same log as the host's state.
7. **Fable consult** on the inference, the cost accounting and the fix (section 9).
8. **Host fix with tests** over jc_sim_broker's loop model, with three new lane faults and four
   mutants (section 7).

## 4. Evidence

### 4.1 Counters per run (MEASURED, jc_loop end line and ctxtest.log)

| run | wall s | link_downs | /position | /s | crc_fails | resends | seqpos_bad |
|---|---|---|---|---|---|---|---|
| input_r1 (prefill 500) | 53 | 591 | 1.18 | 11.2 | 24 | 425 | 389 |
| input_r2 | 39 | 580 | 1.16 | 14.9 | 28 | 441 | 405 |
| output_r1 (decode 485) | 99 | 483 | 0.97 | 4.9 | 29 | 399 | 366 |
| output_r2 | 105 | 509 | 1.02 | 4.8 | 17 | 405 | 385 |

(wall includes setup, so the /s column is a lower bound.) Pause lines by downs in the interval
(all four runs): `+0` 60, `+1` 1216, `+2` 309, `+3` 69, `+4` 19, `+5..+7` 8. CRC-fail pauses with
no down in the same interval: 13, 18, 20, 9 of 24, 27, 29, 16 (about 60%).

### 4.2 Downs against the token's phase (MEASURED, phase2.jsonl, decode only)

```
prefill: downs 34 in 1.756 s = 19.4/s, frames 26
decode : downs 124 in 17.106 s = 7.2/s, frames 119
  20- 30 ms: exposure   61 ms, downs  0.2, rate  3.8 /s, crc 0, frames   0
  30- 40 ms: exposure 1032 ms, downs 12.2, rate 11.8 /s, crc 0, frames   0
  40- 50 ms: exposure 1190 ms, downs  9.4, rate  7.9 /s, crc 0, frames   0
  50- 60 ms: exposure 1190 ms, downs  8.0, rate  6.7 /s, crc 0, frames   6
  60- 70 ms: exposure 1190 ms, downs  9.4, rate  7.9 /s, crc 5, frames 105
  70- 80 ms: exposure 1190 ms, downs  5.2, rate  4.3 /s, crc 1, frames   8
  80- 90 ms: exposure 1190 ms, downs  8.9, rate  7.5 /s, crc 0, frames   0
  90-100 ms: exposure 1190 ms, downs  9.0, rate  7.6 /s, crc 0, frames   0
 100-110 ms: exposure 1190 ms, downs  5.5, rate  4.6 /s, crc 0, frames   0
 110-120 ms: exposure 1190 ms, downs  9.3, rate  7.8 /s, crc 0, frames   0
 120-130 ms: exposure 1169 ms, downs  6.0, rate  5.2 /s, crc 0, frames   0
 130-140 ms: exposure  473 ms, downs  1.8, rate  3.8 /s, crc 0, frames   0
```
(0-20 ms has no exposure: the host is in housekeeping there.) Down intervals that also saw a
frame arrive: 6 of 117. Frames arrive 50-75 ms after NEXT_TOKEN; CRC fails only there (a CRC
needs a frame). Downs are spread over A's compute and B's compute alike.

### 4.3 LINK_STATUS over 1962 polls (MEASURED)

```
Counter({'0xf': 1248, '0x70f': 557, '0x50f': 75, '0x30f': 66, '0x50d': 11, '0x70d': 5})
```
rx_up (bit 1) was 0 in 16 polls (0x50d, 0x70d): the channel really falls, the count is not
spurious. Lock bits 2-3 never low; RX FIFO overflow (bit 12) never set. DERIVED: rx_up is low
0.82% of the time at ~8.4 downs/s, a mean down of about 1 ms (ESTIMATE, single-instant samples).

### 4.4 Older build, no compute (MEASURED, 2026-11-12_jc-loop-silicon.md 4.3)

```
IDLE 60s: link_downs 184 -> 211
B RUNNING, NO FRAMES 60s: link_downs 0 -> 15
TRAFFIC 60s: resends 7606, link_downs 15 -> 29, crc 0 -> 0
PACED 50ms 60s: resends 987, link_downs 29 -> 50, crc 0 -> 0
soak3.log: SOAK_FER 0.000115 frames=69712 crc_fails=8 link_downs=178 (600 s)
```
Frame traffic alone (7606 frames in 60 s, heavy broker traffic too) did not raise the rate.

### 4.5 Token time by pauses in it (MEASURED, phase2.jsonl, 118 decode tokens)

```
pauses in token 0  n 36 median 142.7 mean 143.6
pauses in token 1  n 53 median 144.1 mean 143.9
pauses in token 2+ n 29 median 144.1 mean 145.0
crc rose True  n 6   median 148.8 mean 150.2
crc rose False n 112 median 143.9 mean 143.8
PHASE_MS_PER_TOKEN median 144.1 mean 144.1; PHASE_RELAY_MS median 12.9
PHASE_RESEND_MS median 12.9 mean 13.1 (n 151, 1.27 per token)
longest token 159.4 ms
```
DERIVED: excess over no-pause tokens about 0.5 ms/token, plus 6/118 x 6.4 ms = 0.3 ms/token for
real frame losses: about 0.6% of the token, inside the standard error of these group means. The
host relay (12.9 ms) is the term the link does not touch.

### 4.6 The rule replayed on the logs (DERIVED)

```
phase1.jsonl pauses 30  would skip 3  would resend 27 (crc 3)
phase2.jsonl pauses 151 would skip 49 would resend 102 (crc 8)
decode pauses by phase: B holds every frame (frames_good - relayed = 26 = prompt): 46 of 119
```
The rule cannot skip a pause during A's compute (FRAMES_GOOD = bound - 1): that RESEND re-sends
the previous frame and is a duplicate too, but nothing on die B distinguishes it from a frame
lost in flight (section 5).

## 5. Measured and REJECTED (do not retry)

- **"The link drops when idle between frames (no keepalive, CDR or alignment lost)."** Aurora
  sends scrambled idle blocks continuously (`jcc_aur_0_sym_gen.v`), and the downs are uniform
  over the token, not concentrated late in the idle gap (4.2). The 11-12 build idled at 0.45/s.
- **"The receiver resets on a timeout."** jc_link_rx has no timer; TMO_LINK only stops the FSM
  (`R_LINK_TIMEOUT`, never seen) and is 0xFFFFFFFF on B; the core resets follow LINK_CTRL and MMCM
  lock only (jc_tok_top.vhd). RTL read.
- **"The down is counted spuriously at frame start."** rx_up=0 seen directly in 16 polls (4.3);
  downs not concentrated at frame arrival (60-70 ms bin 7.9/s against 7.2/s overall); 111 of 117
  down intervals saw no frame.
- **"DC-coupled lane margins."** Lane 0 carries hand-fitted 100 nF X7R caps since 2026-11-04
  (2026-11-04_jc-die-to-die-gty-link-search.md); it is AC-coupled. (The memory note "AC caps
  unpopulated" describes the other 14 pairs.)
- **"Clock correction absent."** `jcc_aur_0_STANDARD_CC_MODULE` is instantiated in
  `jcc_aur_0_core.v` (CC_FREQ_FACTOR 24) on `tx_channel_up`; the CC module is not a tie or a
  wrapper input. A CC-limited elastic buffer would also not track compute activity.
- **"PLL or MMCM loses lock."** Lock bits never low in 1962 polls (4.3). A sub-poll unlock is not
  excluded by this.
- **"Each RESEND costs ~13 ms of the token."** Rejected by 4.5. Do not budget RESENDs at
  PHASE_RESEND_MS: that is the host action's duration, which overlaps die B's compute.
- **A deferred RESEND in A's compute window** (wait for the frame to show up, RESEND only on a
  timeout). DERIVED: about 2.4% of frames are lost with no CRC fail ((425 - 389 - 24)/500); each
  would then wait the timeout (100 ms to 1 s) instead of ~13 ms, 2.4-24 ms per token against at
  most ~0.2 ms saved. Worse in every case. Reading A's FRAMES_SENT first costs one A read, the
  same broker time as the RESEND it would save.

## 6. Measurement traps hit

- **PHASE_RESEND_MS is not a token cost.** It times pause_seen to the end of the RESEND write;
  the brief's "13 ms of a 144 ms token" multiplied it by the RESEND count. Measure a cost as the
  token time with and without the event (4.5).
- **Per-second rates from ctxtest wall time** include setup and, for output runs, host-relay idle
  time; compare per position, or use the phase log's poll timestamps.
- **The 0-20 ms phase bins are empty** because the host is in housekeeping there (no die-B block
  reads), not because nothing happens; an unweighted histogram of pause events piles those downs
  into the next bin. Weight by exposure.
- **Phase bins hold ~8 events each**: the 4-12/s spread is within Poisson noise. The data exclude
  concentration at frame arrival, not a 2x modulation between A's and B's compute (Fable).
- **The 2026-11-12 rates are another build** (125 MHz cores): the build is confounded with the
  activity level. The idle arm on the current image (section 8, probe P1) separates them.
- **Mutant string matching**: the new watchdog's 16-space `resend_fast(A)` contains the 12-space
  string an older relay-test mutant replaced; `mutant()` refused (count 2) and the relay test
  failed for a harness reason. The mutant now anchors on the pause path's three lines.

## 7. The host fix (implemented, branch linkdown)

`tools/jc/jc_loop.py --resend-policy needed [--resend-hold-s S]` (`--relay fast` only; default
`always` is byte-for-byte today's behaviour) and `server/llmvhdl_server.py
--jc-loop-resend-policy needed` (passes it through; needs `--jc-loop-relay fast`).

- bound = min(LINK_CREDIT written + 1, prompt length + ids relayed): tok_loop_fsm fills frame p
  only when `cfg.link_credit >= p` (tok_loop_fsm.vhd:254), and decode position P+j needs relayed
  id j+1. Die A may lag the host's writes, never lead them, so A has sent at most `bound` frames.
- FRAMES_GOOD counts committed frames only (jc_link_rx: `c_good` moves in the commit branch; a
  SEQPOS_BAD refusal does not), so FRAMES_GOOD >= bound proves a RESEND would be a duplicate.
- CRC_FAILS rising is answered at once, whatever the bound.
- Watchdog: FRAMES_GOOD < bound with neither FRAMES_GOOD nor the bound moving for hold (default
  1.0 s): RESEND. It ignores the paused flag (that stays set exactly when a frame is lost).

Tests (`tools/jc/test_jc_loop_linkdown.py`, 10 pass) over jc_sim_broker's loop model, which gained
three lane faults (`--loop-down-every K`, `--loop-swallow-every K`, `--loop-lose-silent N`, and
the sticky down flag as LS_PAUSED/LS_DOWN):

| test | result |
|---|---|
| harmless downs, `always` | every down a RESEND, every RESEND a SEQPOS_BAD (today's silicon pattern) |
| harmless downs, `needed` | 5 downs, 5 skips, 0 RESENDs, 0 SEQPOS_BAD, ids equal |
| swallowed frames, `needed` | every down answered, 0 duplicates, ids equal |
| CRC fails, `needed` | answered at once, ids equal |
| silent loss, `always` | **hangs** (JCLOOP_FAIL timeout): the latent defect in today's policy |
| silent loss, `needed`, hold 0.3 s | one watchdog RESEND, ids equal |
| mutant: bound ignored | hangs on a swallowed frame (killed) |
| mutant: bound one low | hangs on a swallowed frame (killed) |
| mutant: bound one high | resends duplicates on harmless downs (killed) |
| mutant: watchdog removed | hangs on a silent loss (killed) |

Regression: `test_jc_loop_relay.py`, `test_jc_loop.py`, `test_jc_loop_gather.py`,
`test_tok_loop_model.py`, `server/tests/test_llmvhdl_server_{gather,jcloop}.py`,
`test_run_prompt_jc.py`: all pass (one relay-test mutant string re-anchored, section 6).

## 8. Open, not yet answered

- **The PHY mechanism.** Refclk jitter through GTGREFCLK (UG578: "internal testing only"; the
  fabric MMCM and BUFG see VCCINT noise from compute), supply or ground noise, or RX CBCC
  elastic-buffer hard errors (the two dies' 156.25 MHz refclks come from independent sysclks).
  The core's `rx_hard_err`/`rx_soft_err` outputs are left open by the wrapper today; counting
  them on B (hard = buffer error, a down with no hard error = sync loss) and A's `tx_channel_up`
  falls (an A-side TX reset would reach B as NA idles) names it. Spec'd, not built.
- **Build confound.** Probe P1 below on the current image decides whether activity, not the
  build, raised the rate.
- **Temperature** as the coupling (slow drift within a soak) is not excluded.
- **Frame loss rate is ~6x a random overlap** (5-7% of frames against ~0.8% for ~1 ms downs at
  7/s), and 60% of CRC fails have no down: bit errors inside frames are bursty too. Whether A's
  power step at the end of its compute (just before the frame) matters is not separable from
  this data.

Silicon probes the main session can run with NO build (each 60-120 s, counters read before and
after; B's jc_link_rx counts whenever it is not in reset, its FSM need not run):
- P1 quiet: `jc_link_soak.py --seconds 120` on the current images (frames, no compute): downs/s
  and FER against 2026-11-12's 0.3-0.45/s and 1.15e-4.
- P2 die A busy alone: a single-die run on A (B idle, programs loaded), B's LINK_DOWNS delta.
- P3 die B busy alone: a host-path run on B with A idle.
If P1 is already ~5/s the cause is the build, not activity.

## 9. Fable consult (2026-12-02) and ruling

Advice, condensed: the burst inference is sound and stronger than stated (1.7e-8 random BER gives
a 10 KB frame ~1.4e-3 corruption, not 5%, and 16-of-64 bad sync headers never come from
independent errors); keep open the build confound (P1 first), CBCC hard errors and temperature.
Cost: under 1% of tok/s, consistent with zero; the 9% figure multiplied an action's duration by
a count. Fix: host skip rule default off, not described as a performance change; the watchdog is
the part that matters (frames are genuinely lost sometimes). Hazards: confirm FRAMES_GOOD does not
count SEQPOS_BAD frames (confirmed, RTL read); an off-by-one in the bound either never skips or
skips with a frame outstanding (both directions now killed by mutants); host state can desync
after a broker reconnect (fail toward resending). Fable recommended writing the diagnostic
counters and runtime TX swing/emphasis into RTL now, without a generic, to ride the next build.

Ruling: host fix as advised (default off). The RTL instrumentation is written as a spec, not as
code: it crosses the Aurora tie table, the BD generator (`hw/jc/card/gen_jc_card.py`) and
jc_tok_top's module-reference port list, none of which a GHDL bench verifies and all of which only
a card build (the main session's, one Vivado per box) can check. The spec carries the exact change
list so a track can implement it in front of the next performance build.

## Silicon results (main session, 2026-12-02, appended)

**Gate, `--relay fast --resend-policy needed`** (`jc_ctxtest.sh pair` N=500, gather, after a clean
rezero): `CTXTEST_PASS`, ids identical to the `ctx_relay` run (always-policy) on all four runs.
MEASURED counters (`jc_loop: link` lines) against the always-policy run of the same test:

| run | resends, always | resends, needed | seqpos_bad, always | seqpos_bad, needed | wall s, always | wall s, needed |
|---|---|---|---|---|---|---|
| input_r1 | 425 | 336 | 389 | 304 | 53 | 53 |
| input_r2 | 441 | 333 | 405 | 304 | 39 | 39 |
| output_r1 | 399 | 231 | 366 | 207 | 99 | 94 |
| output_r2 | 405 | 206 | 385 | 182 | 105 | 94 |

Resends fall 21-49% (the log replay predicted about 30%). Wall time is unchanged within noise on
input and 5-11 s lower on output, which stays within the run-to-run spread seen before; it is
not claimed as a speedup.

**P1, frames only, no compute** (`jc_link_soak.py --seconds 120` after a rezero and an
`--open-only` stream, same images):
```
soak: resends 9144 crc_fails 1 seqpos_bad 9140 link_downs 42 over 120 s (1 RESEND pulses with an unknown outcome)
SOAK_FER 0.000109 frames=9144 crc_fails=1 link_downs=42
```
42 / 120 s = 0.35 downs/s (MEASURED), the same as the 2026-11-12 build with no compute
(0.3-0.45/s) and 20-50x below the rates while the dies compute (7-19/s). The build is ruled out
as the cause; the drop rate follows fabric activity. P2 and P3 (one die busy at a time), which
would separate die A's activity from die B's, were not run.
