# JC lane link-downs: host fix (done) and lane instrumentation for the next card build

Date 2026-12-02. Record: `docs/debugging/2026-12-02_jc-lane-linkdown-analysis.md` (the evidence,
the rejected hypotheses and the Fable ruling). Branch `linkdown`.

## 0. Why this is two parts

The link-downs are physical-layer error bursts whose rate follows the dies' compute activity
(DERIVED in the record), and they cost under 1% of tok/s (MEASURED: tokens with no pause 143.6 ms,
with pauses 143.9-145.0 ms). So:

1. **The fix that ships now is host-side** (part A): it stops answering link-downs that provably
   lost nothing, and closes a latent hang. No build.
2. **No RTL change is justified for tok/s.** What RTL can usefully do is NAME the mechanism and
   let the lane be tuned without rebuilds (part B). Part B is a spec for a track to implement in
   front of the next card build that happens for a performance reason; it is not a fix.

## Part A: `jc_loop.py --resend-policy needed` (IMPLEMENTED)

Scope: `--relay fast` only; default `always` (today's behaviour, unchanged).
`server/llmvhdl_server.py --jc-loop-resend-policy needed` passes it through (needs
`--jc-loop-relay fast`).

Per die-B block poll:
- `bound = min(LINK_CREDIT last written + 1, prompt length + ids relayed)`: the most frames die
  A can have sent (tok_loop_fsm fills frame p only when LINK_CREDIT >= p; decode position P+j
  needs relayed id j+1; A lags the host's writes, never leads them).
- On CRC_FAILS + LINK_DOWNS above the handled value while LS_PAUSED: if CRC_FAILS rose, RESEND
  (as before). Else if FRAMES_GOOD >= bound, skip (event `resend_skip`, a `no RESEND` line):
  FRAMES_GOOD counts committed frames only, so B holds every frame A can have sent. Else RESEND.
- Watchdog: FRAMES_GOOD < bound with (FRAMES_GOOD, bound) unchanged for `--resend-hold-s`
  (default 1.0 s): RESEND (event `resend_watchdog`). Independent of the paused flag. It covers a
  frame lost with no counter moving (landing while B's RX is still down from a fall already
  handled), which today's policy leaves to the next random fall, or a hang on a clean lane.

Tests: `tools/jc/test_jc_loop_linkdown.py` (10) over jc_sim_broker's new lane faults
(`--loop-down-every`, `--loop-swallow-every`, `--loop-lose-silent`), with mutants for the bound
(ignored, one low, one high) and the watchdog (removed), each killed.

Silicon gate (main session): K1 then `jc_ctxtest.sh pair` N=500 with `JC_LOOP_ARGS="--relay fast
--resend-policy needed --resend-max 1000"`; gate `^CTXTEST_PASS`, ids equal to `ctx_relay`'s;
read the `no RESEND` lines and the end line: expect SEQPOS_BAD to fall by about the skip count
and RESENDs by ~30% (DERIVED replay: 52 of 181 logged pauses), tok/s unchanged within noise.

## Part B: lane instrumentation and runtime TX settings (SPEC, not implemented)

Purpose: separate the mechanism (block-sync loss vs RX elastic-buffer hard error vs A's TX
falling) and sweep TX swing/emphasis on silicon without a build per point.

### B.1 Signals (all exist on the generated core, `jcc_aur_0_stub.vhdl`, left open today)

| core output | domain | meaning | counted where |
|---|---|---|---|
| `rx_hard_err` | user_clk | CBCC RX buffer over/underflow (`RX_BUF_ERR`), resets the lane | die B |
| `rx_soft_err` | user_clk | invalid sync header or illegal block, channel up | die B |
| `rx_lane_up[0]` | user_clk | lane SM READY; a fall without `rx_hard_err` is a sync loss | die B |
| `tx_channel_up` | user_clk | A's TX channel; a fall sends NA idles, which drop B's channel | die A |
| `tx_hard_err` | user_clk | A's TX buffer error | die A |

Same bitstream on both dies, so every counter exists on both; each die reads the ones that mean
something for its role.

### B.2 Changes, in dependency order

1. `hw/jc/link/aurora_ties.py`: add the five outputs to `MAPPED_OUT`; move `gt_txdiffctrl`,
   `gt_txpostcursor`, `gt_txprecursor` from `TIES` to `MAPPED` (their reset values stay the TIES
   values, now as register defaults). `test_gen_aurora_wrap.py` updated; regenerate the two
   wrappers with the GENSTAMP inputs only, diff.
2. `rtl/jc_tok_top.vhd` (hand-written; line 2 is not GENERATED): new ports `rx_hard_err`,
   `rx_soft_err`, `rx_lane_up`, `tx_hard_err` (in), `aur_txdiffctrl`, `aur_txpostcursor`,
   `aur_txprecursor` (out, NLANES x 5). In the user_clk process: edge detectors and four 16-bit
   saturating counters (hard-error rises, soft-error cycles, lane_up falls, tx_channel_up falls,
   tx_hard_err rises) in user_clk, crossed to aclk as Gray codes through 2-flop ASYNC_REG
   synchronisers (name them in `hw/jc/link/jc_link_timing.tcl`). TX settings: a register value
   from aclk through the same 2-flop pattern as `u_pol`.
3. `rtl/tok_loop_pkg.vhd`, `tok_loop_regs.vhd`, `tok_loop.vhd`: free offsets 0x0B0-0x0BC:
   `LANE_ERR0` 0x0B0 (rx_hard 15:0, rx_soft 31:16), `LANE_ERR1` 0x0B4 (lane_up falls 15:0,
   tx_channel_up falls 31:16), `LANE_ERR2` 0x0B8 (tx_hard 15:0), `GT_TXCTL` 0x0BC (RW: diffctrl
   4:0, postcursor 12:8, precursor 20:16; reset = the TIES values 11000/00000/00000). Counters
   clear on run_start like the link counters, and also count when no run is active.
   `jc_loop.py`'s `REG` and the end `link` line read them.
4. `hw/jc/card/gen_jc_card.py`: connect the five core outputs to `TOK_CELL`; the three TX pins
   from `TOK_CELL` instead of xlconstant cells (the "every input pin carries a net" oracle stays).
5. `server/tests/jc_sim_loop.c`: the four registers (read as 0, GT_TXCTL stored), so the host
   tools are testable.

Gate on 0x0B0-0x0BC being unused: `grep -n "16#0B" rtl/tok_loop_pkg.vhd` shows nothing today.

### B.3 GHDL bench plan

A new `sim/tb_jc_tok_top_lane.vhd` (GHDL, no UNISIM primitives: jc_tok_top is plain RTL plus
async_fifo) driving jc_tok_top's Aurora-side ports directly, user_clk and aclk unrelated:
- N pulses on `rx_hard_err`, M on `rx_soft_err`, K falls of `rx_lane_up`, J falls of
  `tx_channel_up`; read LANE_ERR0-2 over s_ctl after the synchroniser latency; expect exactly
  N, M (cycles), K, J. Counted in variables.
- Saturation: 70000 pulses read 0xFFFF.
- run_start clears them; a pulse in the same aclk cycle as run_start is not lost twice or
  double counted (state which, then test it).
- GT_TXCTL: reset value equals the TIES values on `aur_txdiffctrl` etc.; a write appears on the
  pins within 4 user_clk cycles.
- Teeth: a mutant that counts levels instead of edges (K falls held long) and a mutant that
  drops the Gray encoding (counts sampled mid-increment across unrelated clocks) must each fail.
  Run the mutant with the bench's check disabled as the attribution control.
- Existing `tb_jc_tok_top_rst.vhd` and the tok_loop benches (`tb_tok_loop_pair`,
  `tb_tok_loop_faults`) must stay green (`--only tok_loop`, `--only jc_tok_top`).

### B.4 Silicon plan once built (main session)

1. 500-token context test (standing rule), then the record's probes P1-P3 with the new counters.
2. Classify each down: `rx_hard_err` rose (elastic buffer: refclk ppm offset or wander), lane_up
   fell with no hard error (sync loss: jitter/noise), or A's tx_channel_up fell (A side).
3. Sweep GT_TXCTL (diffctrl 11000-11111, postcursor 0-6) during a decode run, downs/s and
   soft errors per point. Only if downs remain the larger link term after that, consider the
   refclk path (a board MGTREFCLK into quad 124, AK38/AK39 undriven today) or a lower line rate.

### B.5 Cost

A few dozen flops and four synchronisers per die; no timing-critical path (user_clk 161 MHz
counters). Predicted tok/s effect of Part B itself: none. Its value is the measurement.
