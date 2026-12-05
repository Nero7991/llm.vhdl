# Jungle Cat: die-to-die lane map after the 2026-12-03 cap rework

## The question

Oren, 2026-12-03: "I have put 4 pairs under both dies ... I was hoping at least two lanes work
each way." Which GTY lanes now carry data between the dies, in which direction, and how clean?
Board: Jungle Cat, 2x xcvu35p; IBERT G (jc_ibert_g.bit: QPLL0 on GTGREFCLK0 from an MMCM,
10.3125 Gb/s, PRBS31, IBERT default TX swing/emphasis and RX equalisation, loopback None).

## Answer

Eight lanes work, four each way, each TX paired with the same-numbered RX on the other die:

| direction | TX (die, lane) -> RX (die, lane) | BER, run 2 (fan on), pol 0 |
|---|---|---|
| A -> B | die 0 X0Y0 -> die 1 X0Y0 | 9.8e-13 (0 errors in 1.02e12 bits) |
| A -> B | die 0 X0Y2 -> die 1 X0Y2 | 9.8e-13 (0 errors) |
| A -> B | die 0 X0Y4 -> die 1 X0Y4 | 1.3e-6 |
| A -> B | die 0 X0Y6 -> die 1 X0Y6 | 1.3e-6 |
| B -> A | die 1 X0Y8 -> die 0 X0Y8 | 1.5e-6 |
| B -> A | die 1 X0Y10 -> die 0 X0Y10 | 1.6e-6 |
| B -> A | die 1 X0Y12 -> die 0 X0Y12 | 4.9e-7 |
| B -> A | die 1 X0Y14 -> die 0 X0Y14 | 5.3e-7 |

Die 0 is module A (nearest TDI). Every other RX reads 0.46-0.54 (no signal). With RXPOLARITY = 1
all eight read 0.8875 (inverted PRBS31): real, correlated data, not noise.

## Procedure

1. rework_map.sh: load IBERT G on both dies, pulse QPLL0 and GT resets (8/8 QPLL0 locked), then
   polscan pol 0 and 1, 10 s each, all 32 RX (raw: raw_2026-12-04_lanes/g103b_pol{0,1}.txt).
2. txscan_all.tcl: PRBS31 on all 32 TX, watch the eight live RX at pol 0, switch each TX to PRBS7
   in turn (raw: g103b_txscan_all.txt). Exactly one RX goes to 0.504 per TX, the rest unchanged:
   the pairing above is MEASURED, one to one.
3. Run 1 (2026-12-03 evening, fan OFF, see 2026-12-04_jc-ibert-thermal-runaway-fan-off.md) gave the
   same eight lanes with the same ranking (raw g103_pol*.txt); the TX scan from that run failed
   when the dies shut down.

## Traps

- BITS is ~10x rate x window: the count runs from the error-counter reset to the slow XVC read,
  not for the 10 s alone. BER ratios are unaffected. Errors from the reset transient are included,
  so 1e-6 is an upper bound on steady-state BER for those six lanes, not a measurement of it.
- Die 0 MGT_X0Y0 RX reads a fixed 0.0500/0.9500 independent of every TX: the November artifact
  (a non-IBERT, mostly static input), unchanged.
- RXPRBSLOCKED reads 0 even on the error-free lanes; the BER is the evidence.

## Open, not determined

- Why six lanes sit near 1e-6 and two are error-free. The six are close to each other (4e-7 to
  1.6e-6), which looks more like tuning (TX swing/emphasis, RX equalisation, or the GTGREFCLK
  fabric refclk, UG578 "internal testing only") than like cap joints, but nothing has been varied.
  Next: a steady-state BER after the transient, then a TX diff-swing / post-cursor sweep on one lane.
- The card's own link (QPLL1 on GTGREFCLK1, 64b/66b + CRC + RESEND) on these lanes is not measured.
