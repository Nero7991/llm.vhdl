# 2026-12-09: LINK DIAG counters (whole-direction outages, lane_dn edges, resend causes)

## The question

Brief, 2026-12-09: silicon shows exchanges stalling 1.4-1.9 ms when every RX lane of a die is
down at once (docs/debugging/2026-12-09_tp-link-fall-stall.md); dn_coinc, dn_hist and ex_hist
cannot show whole-direction outages, and resends run 2-7x first sends for unknown reasons. Add to
the counter page: (a) all RX lanes down, (b) no usable TX lane, (c) lane_dn rising edges per TX
lane, (d) the resend cause split.

## The answer

Built, simulation only (no card build, no hardware). New fields, all reset at START, saturating
32-bit, counted from the previous cycle's lane-state flags:

| page word | name (jc_tp3.py `link_diag`) | tp_link port | meaning |
|---|---|---|---|
| 88 | `rxdn_n` | `c_rxdn_n` | entries into "every enabled RX lane down" (`rx_any` low) |
| 89 | `rxdn_cyc` | `c_rxdn_cyc` | total cycles in that state |
| 90 | `rxdn_max` | `c_rxdn_max` | longest single such outage, cycles (updated while it lasts) |
| 91 | `txdn_n` | `c_txdn_n` | entries into "no usable TX lane" (`any_up` false: every lane's local TX channel_up low or its peer-reported RX channel_up low) |
| 92 | `txdn_cyc` | `c_txdn_cyc` | total cycles |
| 93 | `txdn_max` | `c_txdn_max` | longest, cycles |
| 94 | `rs_rto` | `c_rs_rto` | resends whose chunk was made pending by RTO expiry |
| 95 | `rs_failover` | `c_rs_fo` | ... by failover off a down lane |
| 152 | `rs_reup` | `c_rs_reup` | ... by the re-up rule (lane_dn 1 -> 0 with the chunk idle on it) |
| 153 | `rs_txdrop` | `c_rs_drop` | ... by a local TX channel_up fall that dropped the chunk's frame (only when that frame was itself a resend; a cut first send stays a first send) |
| 32 + 8i + 6 | TX lane `dn_edges` | `c_tx_dnedge(i)` | rising edges of lane_dn(i), either source |

The decode adds `rxdn_cyc_us`, `rxdn_max_us`, `txdn_cyc_us`, `txdn_max_us`. Identity:
`rs_rto + rs_failover + rs_reup + rs_txdrop = sum(TX resent)` (ARGX resends are in neither);
`jc_tp3.py status` prints the difference as `unattributed=` (expected 0, modulo the page read
skew while the link runs). Words 88..95, 152..159 are the slots of lane 7 (TP_MAX_LANES = 7, no
shape has lane 7), so the existing layout is untouched; the TX lane range is now `32 to 87`, the RX
lane range `96 to 151`.

Page version: jc_tp_top ID `0x54503303` (version 3). jc_tp3.py reads versions 1, 2 and 3;
`page_addrs` / `decode_page` read the new words only on version 3. New status lines:
`JCTP3_OUTAGE`, `JCTP3_RESEND`, `JCTP3_DNEDGE` (and `JCTP3_SOAK_*` totals in soak; `_max` is the
max over runs, the rest summed).

**A first finding from the bench (MEASURED, GHDL):** one RX-only fall of ONE lane for 50-1400 us
gives 5-7 lane_dn rising edges on the sender (F1-F6: dnedge 7 / 5 / 5), 12 for three lanes (F7/F8),
16 for four (F9). That is the stale-header flap of the fall-stall record (a DATA frame's RX mask,
built before the fall, committed after the fresh down report). In these cases the extra edges do not
cause resends (F1-F8 resends are all failover; F9's 8 are all re-up), so the bench alone does not
explain the silicon 2-7x resend ratio; the silicon split will.

## The procedure

1. RTL (rtl/tp_link.vhd, header "LINK DIAG"): flags `dg_rx = rx_any low`, `dg_tx = not any_up`,
   `dg_ed = lane_dn and not dn_d` captured in the lane-state section; counted at the top of the next
   cycle (off the lane-state path). Cause per chunk `ck_why` set where `ck_pend` is set (MUT:D8 RTO,
   D9 failover, D10 re-up, D11 TX drop), moved to `ln_why(l)` and cleared at the frame start, counted
   at the trailer when the send is a resend. Every new line that defines a counter carries a
   `-- MUT:Dn` anchor.
2. rtl/tp_card_link.vhd page words above; rtl/jc_tp_top.vhd ID version 3; sim/tb_jc_tp_top.vhd ID.
3. Host: hw/jc/host/jc_tp3.py (`CP_WORD3`, `TX_FIELDS3`, version-3 decode and print),
   hw/jc/host/tp3_sim.py (map parser reads the new words), hw/jc/host/test_jc_tp3.py (map vs RTL,
   version-3 decode at the RTL addresses, tooth: a moved word fails the map compare, status print).
4. Bench sim/tb_tp_link_fallstall.vhd, CHECK_MASK bit 2 (default now 7). An ORACLE per die computes
   (a), (b), (c) from the bench's own signals: rx_up, tx_up, and the peer-reported RX mask rebuilt by
   re-parsing every received frame (header, payload, trailer CRC, magic, epoch; mask applied the
   cycle after a good trailer, in lane order). After every case each die's counters must EQUAL the
   oracle's. (d): sum identity exactly; `rs_rto <= rto`, `rs_fo <= failover`,
   `rs_drop <= sum(TX falls)`, `rs_reup <= 2 x NCH x (oracle lane_dn falls)`. R0 must be all zero.
   New cases pin causes exactly: D1 drops one DATA frame (chan model `data_win`): A `rto 1`,
   `rs_rto 1`, others 0, B nothing; D2 drops one DATA frame and falls (`full_down`, tx_up low) the
   lane its RTO resend goes out on, 100 cycles into that frame: A `rs_txdrop 1`, `rs_rto 0`; D3
   two whole A->B outages, 300 us then 100 us, so "max" differs from "last" on both counters.
5. Mutants: sim/mutate_tp_link.sh rows CD, D1-D12, D7b, AD1, AD8 (`ONLY=D`).

## The evidence

Bench, `REGRESS_SCRATCH=... bash sim/regress.sh --only tp_link_fallstall --keep --jobs 1`
(MEASURED): OVERALL PASS 1, 234 checks, 0 errors. Per case (die A / die B, counter = oracle in
every field):

```
R0   all zero both dies
F1   A: dnedge 7, resend rto/fo/reup/drop 0/2/0/0 of 2          B: zero
F2   A: dnedge 5, 0/2/0/0 of 2   F3 A: dnedge 5, 0/2/0/0 of 2
F4-F6 mirror image on B (dnedge 7 / 5 / 5, 0/2/0/0 of 2)
F7   A: dnedge 12, 0/6/0/0 of 6  F8 B: same
F9   A: txdn n/cyc/max 4/62332/62305, dnedge 16, resend 0/0/8/0 of 8
     B: rxdn n/cyc/max 1/62500/62500 (the 500 us outage, exactly 62,500 cycles)
D1   A: 1/0/0/0 of 1, rto 1                                      B: zero
D2   A: dnedge 1, 0/0/0/1 of 1                                   B: zero
D3   A: txdn 3/49982/37500, dnedge 12, 0/0/2/0 of 2
     B: rxdn n/cyc/max 2/50000/37500 (300 us + 100 us outages: max is the first, longer one)
```

F9's "no usable TX lane" at A is entered 4 times (the stale-header flap again: a lane briefly
reported up inside the outage); the oracle, which rebuilds the mask from the frames, agrees to the
cycle.

Mutants, `ONLY=D MUT_ROOT=... bash sim/mutate_tp_link.sh` (MEASURED, rows=16 mismatches=0; each
row is the whole bench; the first killing check named):

```
CD   NONE  PASS      unmutated
D1   KILLED  all-RX-down entries not counted          F9: die 1 c_rxdn n/cyc/max equal the oracle's
D2   KILLED  all-RX-down cycles not summed            F9: same check
D3   KILLED  all-RX-down max = last, not longest      D3: same check (only D3 has two RX outages)
D4   KILLED  no-TX-lane entries not counted           F9: die 0 c_txdn equal the oracle's
D5   KILLED  no-TX-lane cycles not summed             F9: same
D6   KILLED  no-TX-lane max = last, not longest       D3 (F9's four entries did not separate last and max)
D7   KILLED  lane_dn counted as a level               F1: die 0 c_tx_dnedge equals the oracle's
D7b  KILLED  lane_dn edges from local TX only         F1: same
D8   KILLED  RTO cause not tagged                     D1: causes sum to c_tx_resent (0 vs 1)
D9   KILLED  failover cause not tagged                F1: causes sum (0 vs 2)
D10  KILLED  re-up cause not tagged                   F9: causes sum (0 vs 8)
D11  KILLED  TX-drop cause not tagged                 D2: causes sum (0 vs 1)
D12  KILLED  failovers booked as RTO                  F1: each cause within its events
AD1  SURVIVED  D1 with CHECK_MASK=3 (bit 2 off)       attribution control: the kill is the new check
AD8  SURVIVED  D8 with CHECK_MASK=3                   attribution control
```

Gate rows after the change (MEASURED, `--jobs 1`): `--only tp_` OVERALL PASS 10 FAIL 0
(tb_jc_tp_top, tb_tp_capacity, tb_tp_card_link, tb_tp_lanes, tb_tp_link, _2l, _7l, _fallstall,
_full, tb_tp_rx_diag); `--only llama_top_tp` PASS 1; `--only pair3` PASS 1; `--only cardtop_ident`
PASS 1. `python3 -m pytest hw/jc/host/test_jc_tp3.py -q`: 66 passed (3 new tests).

## Measured and REJECTED (do not retry)

- **Counting lane_dn FALLING edges as a mutant.** Over a case that starts and ends with every lane
  up, rising = falling per lane, so no end-of-case check can see it; the field is defined as rising
  edges and that is all it can distinguish. Replaced by D7 (level, not edge) and D7b (local TX
  source only).
- **D2 as "fall the lane mid-DATA-frame".** First version cut a FIRST send: resent 0, rs_txdrop 0
  (MEASURED). A cut first send is still a first send (`ck_sent` is set at the trailer), so the
  drop cause can only appear on a resend; D2 now cuts the RTO resend of a dropped frame.

## Measurement traps hit

- See the D2 item above: the test expectation, not the RTL, was wrong.

## Open, not yet answered

- Silicon values: needs a card build with these words (version 3 image) and a run. Not done here
  (no hardware, no Vivado).
- Timing: the new counters add ~10 32-bit adders / comparators on clk_core in tp_link; no OOC run
  was made. jccard_clev1 closed at WNS +0.022 on clk_core, so the next build should be watched.
