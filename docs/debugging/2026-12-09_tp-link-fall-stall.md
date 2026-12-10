# 2026-12-09: why a TP exchange stalls ~1.4 ms around RX lane falls (simulation and counters only)

## The question

Verbatim from the brief, 2026-12-09: "On silicon (Jungle Cat, two VU35P dies, TP link =
rtl/tp_link.vhd inside rtl/tp_card_link.vhd / rtl/jc_tp_top.vhd, 4 TX + 4 RX Aurora 64B66B simplex
lanes per die at 125 MHz fabric, T_RTO = 20 us, T_HB = 2 us), individual message exchanges
occasionally take 1.4 to 1.9 ms (ex_max_us on die A is consistently 1410-1850 us across runs; the
page's ex_hist counts them in the 1024us-10000us bin). Normal exchanges finish under 64 us. These
long exchanges co-occur with RX channel_up falls (soft-error driven, RX-only, the peer TX stays up;
each fall is one lane's channel_up going low and coming back). [...] A one-token run (2 GOs, 256
messages) on the current build has 4-6 such >1 ms exchanges and is ~300k cycles slower than a build
with none [...]. If that were the whole story, a single-lane fall should cost about T_RTO (20 us),
not 1.4 ms. Find out why an exchange stalls for ~1.4 ms."

Build: jccard_clev1 (c-levers 0a587224); tp_link / tp_card_link RTL identical to c-levers 4f2a11d6
(no change to either file since acab59ee). No hardware was touched: simulation, code reading and the
committed silicon counter pages (`hw/jc/card/results/*/silicon/*/*.tp3.json`) only.

## The answer

A fall of one lane, or of every lane but one, does NOT stall tp_link: the chunk on the fallen lane
fails over at once and the exchange finishes in 15-21 us whatever the down time D (MEASURED, GHDL,
D = 50 us to 1.4 ms). An exchange stalls for D only when EVERY lane of one direction is down at
the same time (no path: MEASURED, 4 lanes down 500 us gives a 516 us exchange). On silicon the
falls are not independent per lane: 78-95% of die B's RX falls and 65-95% of die A's (in the p500 runs) are coincident
with a fall on another lane of the same die within 10 us, and a fall lasts 0.1-10 ms (mostly the
1-10 ms bin). The >1 ms exchanges fall steeply with the number of lanes (1x1 1599, 2x2 1268, 4x4
258 per ~500 GOs, same build, same day), which is the signature of whole-direction outages, not of a
per-lane freeze. So the ~1.4 ms is the Aurora RX re-initialisation time of a whole-direction,
coincident fall, and tp_link has no RTL defect that a fix could bound: there is no lane to fail over
to. **No RTL change made.** The levers are physical / Aurora-side: why the lanes of one die fall
together, and why an RX re-init takes ms (both open, below).

## The procedure

1. **Code read, the exchange counter.** `c_ex_max` / `c_ex_hist` (rtl/tp_link.vhd:1070, 1084,
   751-761): ex_t starts at the die's OWN `msg_ready` (only if no interval is open) and stops at the
   next `rx_release`, which tp_card_link drives from `rx_free` (VEC_RES3's done,
   rtl/tp_card_link.vhd:846). So it includes waiting for the PEER's compute and message, the copy
   and the local consumer. ARGX exchanges are not timed. Two outstanding messages measure from the
   first msg_ready to the first release.
2. **Code read, the fall path** (rtl/tp_link.vhd:560-610, 806-817, 960-971). Cycle by cycle when
   the receiver's RX lane j drops mid-chunk: (a) the receiver's parser restarts and the cut chunk is
   lost; its `ack_req` is set at the fall edge (:962-964), so an ACK carrying the RX channel_up mask
   (w5 bits 16+j, make_hdr :443) goes out on the next free TX lane; heartbeats repeat the mask every
   T_HB on every lane. (b) The sender finishes the frame (an in-flight frame is never aborted for a
   peer-reported down); at the trailer the chunk is idle on lane j with its timer at 0. (c) When the
   mask arrives, `peer_rxup(j)` := 0 (:815), `lane_dn(j)` = 1 (:563), and the next cycle the chunk
   timer section fails the chunk over (:580, MUT:M7: `lane_dn(l2) = '1' and any_up` -> ck_pend,
   ck_avoid = j). The failover condition IS the peer-reported down, not only the local TX down. A
   timer freezes (frz, :564) only while its lane is down AND no failover is possible: `any_up`
   false (every TX lane down) or no local RX lane up (`rx_any` = 0, no ACK can arrive). (d) When
   lane j returns, chunks still idle on it go at once (:582, MUT:M10).
   So a stall that tracks D needs every lane of one direction down (any_up false at the sender, or
   rx_any false at the sender for the ACK direction).
3. **Bench** `sim/tb_tp_link_fallstall.vhd` (new gate row): two tp_link at the card shape (4x4,
   5 x 256-beat chunks, T_HB 250, T_RTO 2500, 125 MHz), sim/tp_link_chan_model.vhd lanes (latency
   40-82 cycles), a sequencer per die that does what the card does (fill, msg_ready, wait for the
   peer's message of the same key, read and check every beat against the PRBS of (epoch, key, peer),
   release). The fall is RX-only (receiver's channel_up low, every beat lost, sender TX up), raised
   100 cycles after the first DATA header on the sender's lane LN from its second message on, so it
   always cuts a chunk. Controls: R0 (no fall) is the reference; c_ex_max is checked against the
   bench's own msg_ready -> rx_release interval (it is the same interval, MEASURED equal).
4. **Storm** (STORM=n, not in the gate): random RX-only falls on all 8 lanes (gap uniform 0-4 ms,
   down 0.3-2 ms), exchanges spaced by 100 us of compute, to look for any stall the single-fall
   cases miss. A debug copy of tp_link with `report` lines at failover / re-up / RTO / send and every
   lane_dn change (scratch only, not committed) traced the long exchanges.
5. **Teeth / attribution**: mutant MF (scratch) = the brief's candidate "the timer freezes on a
   peer-reported RX down but the chunk is not moved": line :580 changed to
   `if tx_up(l2) = '0' and any_up then` (failover only on a local TX down).
6. **Silicon counters**: every committed `*.tp3.json`: ex_hist, per-lane falls, dn_coinc (rtl/
   tp_card_link.vhd DN_COINC: a fall within DN_WIN_US = 10 us of a fall on another lane of the same
   die), dn_hist, resent / data / rto / failover, compared across lane counts on one build (tp3g s7).

## The evidence

Bench, current RTL (MEASURED, GHDL 1.0.0 mcode, regress --only tp_link_fallstall, OVERALL PASS 1):

```
R0 no fall:                       D=0     exchange max 1861 cycles (14 us)   failover 0/0  resent 0/0
F1 A->B lane falls 50 us:         D=50    exchange max 1932 (15 us)  failover A 2  resent A 2  cut=27  downs=1
F2 A->B lane falls 500 us:        D=500   exchange max 1932 (15 us)  failover A 2  resent A 2  cut=252 downs=1
F3 A->B lane falls 1400 us:       D=1400  exchange max 1932 (15 us)  failover A 2  resent A 2  cut=702 downs=1
F4 B->A lane falls 50 us:         D=50    exchange max 1932 (15 us)  failover B 2
F5 B->A lane falls 500 us:        D=500   exchange max 1932 (15 us)  failover B 2
F6 B->A lane falls 1400 us:       D=1400  exchange max 1932 (15 us)  failover B 2
F7 A->B 3 of 4 lanes fall 1400 us:        exchange max 2748 (21 us)  failover A 6  downs=3
F8 B->A 3 of 4 lanes fall 1400 us:        exchange max 2748 (21 us)  failover B 6  downs=3
F9 A->B all 4 lanes fall 500 us:          exchange max 64519 (516 us) failover 0   downs=4
80 checks, 0 errors, PASS
```

Exchange time vs D, one lane down: 15 us at 50, 500 and 1400 us (flat). All four lanes down:
D + 16 us.

Mutant MF (failover only on a local TX down), same bench (MEASURED):

```
F1-F6 (one lane):        15 us each (PASS; see the trap below on why)
F7 3 of 4 lanes 1400 us: exchange max 176767 cycles (1414 us)  failover 0   STALL BOUND error
F8 3 of 4 lanes 1400 us: exchange max 176761 cycles (1414 us)  failover 0   STALL BOUND error
80 checks, 2 errors, FAIL
```

So a freeze-without-failover WOULD produce exactly the silicon symptom (stall = D); the current RTL
does not have it.

Storm, 60 exchanges, decorrelated lanes, 22 falls (MEASURED): exchange max 23 us both dies, rto 0,
failover 3. Storm with the first draw of every lane's generator correlated (a bench artifact: all 8
lanes fell within 1,100 cycles of each other) gave the only long exchanges, and the debug trace shows
both are whole-direction outages:

```
fall 1->0 lanes 3,2,1,0 at 510632..511104 (B->A all four down), 0->1 lanes 3,2,1,0 at 511262..511734
die 0 exchange 31 from 511429 to 596190   (B->A lane 1 returned at 593321: first B->A lane back)
fall 1->0 lane 1 at 633211 (B->A lanes 0, 3 and 2 still down from the burst: all four down again)
633276 die1 lane_dn 1111   (die B: no TX lane usable, any_up false, timers frozen)
652987 die1 lane_dn 1110   (B->A lane 0 back at 652922) -> die1 send ck 0..4 key 35 on lane 0
die 0 exchange 34 from 642887 to 655644
```

Silicon, `*.tp3.json` (MEASURED counters; ratios DERIVED). Same build (jccard_tp3g, s7, 2026-12-07),
~500 GOs, only the lane count differs:

```
config    A ex>1ms  B ex>1ms   A RX falls   B RX falls   B coinc / falls
1x1_p500    1599      1591       2705          603        0 (one lane)
2x2_p500    1268      1249       5979         1074        415/554, 415/520
4x4_p500     258       262       7136         2237        522/605, 517/599, 477/539, 451/494
```

Every clev1 / tp3h 4x4 run: B's RX coinc/falls 0.78-0.95 per lane, mostly about 0.9 (e.g. tp3h 4x4c_p500 B falls
[537, 536, 564, 518], coinc [482, 473, 488, 473]); A's ch12/ch14 0.65-0.85 and ch8/ch10 about 0.9 in the p500 runs (the p1 pages are dominated by post-run idle falls, see the traps). dn_hist
(fall duration) per lane mostly in 1000-10000 us (e.g. clev1 p500 B lane 0: 1600 in 1-10 ms, 466 in
0.1-1 ms, none below 100 us). The >1 ms exchange counts are equal on both dies in every run (one
stalled direction stalls both dies' next exchange through the compute dependency).

Arithmetic for the brief's premise (DERIVED): ~300k cycles / 125 MHz = 2.4 ms = about two 1.2-1.4 ms
outages per one-token run, consistent with 4-6 >1 ms exchanges (two dies counting each outage,
plus the dependency).

## Measured and REJECTED (do not retry)

- **"Failover happens only on some down conditions; a chunk whose lane the peer reports down is
  frozen, not moved."** Rejected by code (rtl/tp_link.vhd:580: the condition is `lane_dn`, which
  includes the peer-reported RX down) and by the bench (F1-F8 bounded at 15-21 us for D up to
  1.4 ms). The mutant that does exactly this (MF) stalls 1414 us in F7/F8 and fails.
- **"The RX parser loses the cut chunk and the sender only learns when the lane returns."** The
  sender learns from the fall-edge ACK and every heartbeat on the other lanes; F1-F6 resend the cut
  chunk within the exchange (failover 2, resent 2).
- **"The ACK return path."** F4-F6 (the ACK direction's lane falls) are as fast as F1-F3.
- **"ex_max includes something other than the link."** It does (peer compute, copy, consumer: step 1),
  but the D-scaled excess is explained by outages; c_ex_max equals the bench's msg_ready ->
  rx_release interval to the cycle in every case.

## Measurement traps hit

- **Correlated random generators.** The first storm seeded the 8 lanes' `uniform` with small
  neighbouring seeds: their first draws were nearly equal, all lanes fell within 1,100 cycles, and
  the run "reproduced" a 678 us stall that was a bench-made whole-direction outage. Fixed by
  discarding 20 + 7k draws per lane and spreading the seeds. Any multi-lane random fault injector
  needs this check (print the fall times).
- **Single-lane cases do not kill the MF mutant.** With MF, F1-F6 still finish in 15 us: the cut
  chunk is re-sent through the re-up rule (MUT:M10) when a STALE DATA header (built up to a chunk
  time before the fall, committed after the fresh down report) momentarily reports the lane up
  again. The debug trace shows the flap (die B: lane_dn 1111 -> 1101 -> 1111 over 250 cycles at
  633276). The stall-bound check therefore needs F7/F8 (all lanes but one down) for teeth.
- **`open` = falls - binned on the page is not "lanes down now".** The page reads falls after the
  bins over a slow link; falls keep counting at idle after the run (A ch12 open 146 in s7clev1 p1).
  RX fall counts in these pages include post-run idle time; do not divide them by the run length.
- **acks > frames per TX lane** (e.g. A lane 0 555183 vs 537237): the same read skew (heartbeats
  keep counting between the two reads), not lost frames.

## Open, not yet answered

- **Why the lanes of one die fall together.** dn_coinc says within 10 us, not that all four fall;
  the page cannot separate "two of four" from "all four". A whole-direction outage counter (RX:
  all enabled lanes down, count and duration histogram; TX side: any_up false) would measure the
  stall cause directly. Proposed, not built (it changes the counter page and needs a card build).
- **Why an RX re-init takes 0.1-10 ms.** The generated core's RX lane and channel init FSMs
  (jccard_tp3d `.gen/.../jcc_aurtp7_0_rx_lane_init_sm_simplex.v`, `_rx_channel_init_sm_simplex.v`,
  `_block_sync_sm.v`) are microsecond-scale; the ms must come from elsewhere (GT RX reset / CDR,
  polarity, or REMOTE_READY needing idles from a TX that is streaming). Not determined.
- **Silicon resends are 2-7x the first sends** (e.g. s7clev1 p1 die A: data 1280, resent 8709,
  rto 0, failover 13; tp3g 1x1 p500 die A: data 320640, resent 660446, failover 0). By the RTL the
  only uncounted resend source is the re-up rule (MUT:M10), which needs a lane_dn 1 -> 0 edge with
  the chunk idle on that lane, i.e. ~10^3 more lane_dn edges than RX falls. The bench never shows
  this (storm: resent = failover + rto). The stale-header flap above is one mechanism for extra
  lane_dn edges but only near a fall edge; it does not reach these ratios in simulation. Not
  determined; worth a counter of lane_dn edges per TX lane.
- **Stale-header flap** (secondary): `peer_rxup` is taken from every committed frame including
  DATA frames whose header (and RX mask) is up to one chunk time older than an ACK already applied.
  Cost in simulation: one extra send into a dead lane per flap. A fix would apply the mask only from
  frames not older than the last applied one (e.g. a per-frame sequence or ACK/ARGX frames only);
  not made, since it does not touch the >1 ms stalls.

## Regression (2026-12-09)

`REGRESS_SCRATCH=... bash sim/regress.sh --only tp_link`: OVERALL PASS 5 (tb_tp_link, _2l, _7l,
_full, _fallstall), FAIL 0. No RTL changed, so the four existing rows are a no-change check. Trap:
that run used regress.sh's default job count (two GHDL processes at once, user 6m06 vs real 3m49),
against the brief's one-GHDL-job rule; the bench header edit after it was re-run alone with
`--jobs 1` (PASS 1, 160 s).

## Update 2026-12-09 (later): the counters proposed above are built

The whole-direction outage counters (RX: every lane down; TX: no usable lane), per-TX-lane lane_dn
rising edges and the resend cause split are on the counter page as version 3 (jc_tp_top ID
0x54503303): docs/2026-12-09_link-diag-counters.md. Not yet on silicon (needs a card build). In
the bench, one RX-only fall of one lane gives 5-7 lane_dn rising edges at the sender (the
stale-header flap), but those extra edges caused no resends there; the silicon split is still open.
