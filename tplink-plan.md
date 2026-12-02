# tplink: TP spec phase 2a plan and rulings ledger (2026-12-02)

Authority: docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md sections 5.3, 8 (2a), 9.
Scope: rtl/tp_link.vhd (+ rtl/tp_link_pkg.vhd), GHDL benches only. No Vivado, no hardware.

## Shape reused (grep, 2026-12-02)
- rtl/jc_link_rx.vhd / jc_link_tx.vhd: AXIS lanes, W = 2 x 32-bit words per beat (Aurora 64B66B
  user width 64), `chan_up` per lane, RX has no tready, deframer restarts at a header after
  chan_up returns, CRC = jc_link_pkg lk_crc_beat / lk_crc_final (zlib CRC-32, LE words),
  trailer beat carries the CRC in word 0. Counters as unsigned(31 downto 0).
- sim/jc_link_chan_model.vhd: fixed-latency AXIS channel, `down` (TX stalls, sees it) vs
  `rx_down` (RX side only, TX does not see it). The new channel model keeps both kinds.
- sim/mutate_jc_loader.sh: anchor-patch mutation harness; every row has an EXPECTED outcome.

## Tasks
1. rtl/tp_link_pkg.vhd: header layout, types for lane arrays and counters.
2. rtl/tp_link.vhd: the engine of 5.3 (one clock domain; lane CDC is the wrapper's, open item).
3. sim/tp_link_tb_pkg.vhd: PRBS-31 payload from (epoch, key, die), the independent oracle.
4. sim/tp_link_chan_model.vhd: per-lane latency (skew), burst bit errors, frame drops,
   ACK-frame drops (by window and by probability), RX-only and full downs of given length,
   dead lane, frame capture and replay (stale chunk).
5. sim/tp_link_bench.vhd (generic bench, two dies) + thin rows sim/tb_tp_link.vhd (1x1),
   sim/tb_tp_link_2l.vhd (2x2 skew, dead lane), sim/tb_tp_link_full.vhd (spec geometry).
6. sim/mutate_tp_link.sh: the seven named mutants plus oracle-teeth mutants, control rows,
   expected outcomes, exit 1 on any mismatch.
7. Gate rows: REGRESS_SCRATCH=~/regress_scratch/tplink/<run> bash sim/regress.sh --only tp_link --keep.
8. Report: tplink-report.md (uncommitted).

## Rulings ledger
(appended below as taken)

R1 (2026-12-02, Fable consult, decisions D1-D8 in the brief). Advice condensed and rulings:
- D1 key = position:block:slot, strictly increasing within an epoch; epoch a separate header byte,
  stale-epoch frames dropped whole. Fable: 16-bit position caps a run at 65,536; make the key
  width a generic. **Ruling: header key fields are full 32-bit words; KEY_W generic (default 25,
  the spec's XID) so a 27-bit key (18-bit position) needs no format change.** run_start resets
  done_key, frees buffers, clears timers, latches epoch: adopted.
- D2 ACK field = done_key (highest released XID) + two (key, valid, bitmap) entries, header 32 B
  instead of the spec's 20 B (1.6% of a 2 KB chunk). Fable OK; exp and residual CRC in every
  chunk header. **Ruling: adopted (spec deviation, header 8 words = 4 beats at W = 2).**
- D3 the sequencer names the XID it waits on (rx_key) and pulses rx_release after VEC_RES3.
  Fable: the third-key error is safe only if release(k) precedes drain(k+1); count and bench it.
  **Ruling: adopted; counter c_third_cu (third key while a complete-unreleased buffer exists),
  bench asserts zero.**
- D4 the receiver reports its RX channel_up mask in every ACK field; the sender's effective lane
  state = local tx_up AND reported peer rx_up; freeze, failover and DATA gating use it. Fable:
  right, but bootstrap hole if the peer never heartbeats; default = local tx_up before a report;
  lane map must be a generic. **Ruling: adopted; mask reset to all-up at run_start; LANE_MAP
  generic (4 bits per TX lane = the peer's RX lane index).**
- D5 conditional heartbeat with a peer-outstanding flag. Fable: drop the condition; heartbeat on
  every up TX lane every T_HB while the link is enabled (~2% of a lane at 5 beats / 250
  cycles); ACK at once on every local RX channel_up edge. **Ruling: adopted (simpler and closes
  the D4 hole). The spec's "while any message is outstanding" is relaxed to "while enabled".**
- D6 RX pool of 2C+1 slots per lane, table (buffer, chunk) -> (lane, slot), commit only at a
  good CRC. Fable OK; clear the old lane marking on failover. Adopted.
- D7 fatal watchdog as specified; both dies may latch fatal on a long full down. Recorded.
- D8 mutant kills. Fable: heartbeat-off needs no reverse DATA in the drop window and the window
  shorter than T_RTO - T_HB; re-ACK has two paths (key <= done_key, and dup on an allocated
  buffer): one mutant each; the RX-only down model is required for the freeze mutant; epoch
  oracle = committed payload; a reorder case (RX k+1 completes before any chunk of k).
  **Ruling: all adopted. M2 splits into M2a (completed XID, the spec's mutant) and M2b
  (allocated dup). The in-place-write mutant is not applicable (the pool never writes in
  place); recorded, not built.**

R2 the spec's freeze has teeth only for downs the sender can see. A TX-side channel_up fall
already stops Aurora accepting beats, so nothing can be resent; the measured failure (die B RX
down, die A TX up) is invisible to the sender. With D4 the freeze covers RX-only downs as long
as the reverse direction carries the report. When BOTH directions are down RX-only, the sender
has no information and resends every T_RTO (bounded waste, no deadlock). A silence-based freeze
(freeze while no peer frame for 2 T_HB) was considered and REJECTED: with conditional
heartbeats it deadlocks when the peer has nothing to send; with D5's unconditional heartbeat it
would be safe, but it is left out of 2a (open item).

R3 (2026-12-02, first bench run). C6 measured 2,431 RTO expiries over eight downs (bound 80):
the B->A full down of 1 ms left die A's TX lane up and its chunks arriving at B, but B's ACKs
could not return, so A's timers expired every T_RTO and A resent into a working lane (B dropped
2,431 duplicates). An expiry cannot tell a lost chunk from a lost ACK, and while every local RX
lane is down no ACK can arrive. **Ruling: per-chunk timers are also frozen while no local RX
lane is up. DATA (first sends) still goes out while the RX side is down, so the peer can
complete its side; only the resend timers stop.** Not in the spec text (5.3 freezes on the
outgoing lane only); recorded as a deviation.

R4 (2026-12-02, mutation run 1, sim/mutate_tp_link.sh): all named mutants killed; one
attribution row mismatched: A1 (M4 heartbeat off with C4's no-RTO check disabled) was still
KILLED, by C1's heartbeat COUNTER check (a structural check). **Ruling: both heartbeat checks sit
under CHECK_MASK bit 2; with both off M4 survives (A1 now SURVIVED as expected), so the
behavioural kill is C4's "no RTO expiry, no resend" and the counter is a second, structural one.**

R5 the 50 ms downs (C10) cost ~12.5M cycles (~10 min of GHDL at ~18k cycles/s, MEASURED on the
first runs) and sit behind tp_link_bench's LONGDN generic (default 0); the default gate rows run
downs from 1 us to 1 ms. C10 is run once by hand for the record (tplink-report.md).
