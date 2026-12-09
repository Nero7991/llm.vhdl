# 2026-12-08: TP link RX lane falls on the Jungle Cat (NOT root-caused; narrowed)

## The question

2026-12-07/08, Jungle Cat, both dies, jccard_tp3g then jccard_tp3h (tp3h-diag a6b583e8), 8 Aurora
64b/66b cores per die at 10.3125 Gb/s, refclk via the fabric GTGREFCLK path. RX channel_up falls at idle
about 10/s on die A ch12/ch14 and about 1/s elsewhere; under compute 14-74/s (S6 on tp3g). The protocol
recovers (rto, failover), tokens stay bit-exact, but every fall costs a retransmit or failover and
one-shot lane checks refuse runs. What causes them?

## The answer (so far)

Not determined. Two candidate classes are now excluded as the MAIN cause: a shared per-quad refclk
fault, and TX amplitude / ISI (equalisation). Falls are soft-error driven (sync-header / bit errors),
never hard errors or elastic-buffer errors. Remaining: RX-side (CDR / jitter tolerance per lane),
crosstalk, or supply noise local to some lanes.

## Procedure

1. tp3h counter page v2 (`jc_tp3.py status`): per-core hard_err, lane_up falls, soft_err cycles,
   rxbuf_err. Two reads 128.5 s apart at idle, no START: rates per lane. Controls for: activity (none).
2. Since-config totals compared WITHIN a quad (same QPLL, same refclk). Controls for: refclk.
3. GT knob probe at idle (p2_gt_probe.sh): only die B TX cores 0/1 (feeding die A ch12/ch14) or die A
   RX cores 6/7 changed; die A ch8/ch10 (fed by untouched die B cores 2/3) are the in-run control;
   baseline before and after. 60 s windows.
4. Teeth check (p2b_teeth.sh): TXDIFFCTRL 0 (minimum swing) on die B cores 0/1, 30 s.
5. Wiring check in the routed checkpoint (read-only Vivado, gtq2-4.tcl): fan-in of the
   GTYE4_CHANNEL TXDIFFCTRL / TXPOSTCURSOR / RXLPMEN pins back to the host register.

## Evidence

Idle rates (falls/s), step 1: die A ch8 1.61, ch10 1.16, ch12 14.51, ch14 19.49; die B ch0 1.11,
ch2 0.88, ch4 0.75, ch6 0.69; hard_err 0, rxbuf_err 0; ~28-50 soft-error cycles per fall.

Since-config totals, step 2: die A ch8 10644 vs ch10 35 (same quad); die B ch0 6941 vs ch2 34
(same quad); die B ch4 4913 vs ch6 27 (same quad).

Step 3/4 (falls/s / soft_err cycles/s):

```
base    A8=1.46 A10=1.17 A12=14.77 A14=20.74   post4  A12=15.31 A14=21.06   post8  A12=15.65 A14=21.60
post12  A12=14.76 A14=19.74   diff28 A12=14.17 A14=19.84   diff16 A12=13.51 A14=18.62
lpm     A12=15.93 A14=11.90   base2  A8=1.30 A10=1.06 A12=13.24 A14=17.63
txdiff0 A12=14.41 A14=18.63 (link stayed up)   restore A12=14.03 A14=19.78
```

Step 5 (gt_pin_trace.txt): every GT pin is driven by `tpl/inst/gana[k].ana_s2_reg[b]`, whose D is
`ana_s1_reg[b]`, whose D is the host register `r_ana_reg[k][b]`; same structure as TXPOLARITY.

## Measured and REJECTED (do not retry)

- **Refclk jitter as the main cause** (S6 leading hypothesis, tp3g). Lanes on one quad share the QPLL
  and refclk and differ 300x in falls (A ch8 10644 vs ch10 35). A per-quad refclk select build is not
  worth a build for this.
- **TX swing / emphasis (equalisation).** TXPOSTCURSOR 4/8/12, TXDIFFCTRL 16/28 and even 0 (minimum
  swing) leave die A ch12/ch14 within the baseline spread (13.2-20.7/s). The knobs are wired (step 5),
  so the channel has large amplitude margin and is not ISI-limited.

## Measurement traps hit

- A minimum-swing test with no effect is ambiguous until the pin is traced: done in step 5.
- The first driver query used the hierarchical net segment and returned no driver; use
  `get_nets -segments` and `-leaf`.
- JCTP3_LOCKS qpll_fell=0xf after a relink is self-inflicted (PMA_INIT resets the QPLLs).
- Since-config counts include the 2 h load; use timed windows for rates.

## Open, not yet answered

- ANSWERED below (p2c): LPM helps ch14 and hurts ch12, consistently.
- RX CDR / jitter tolerance and crosstalk need DRP access (not in tp3h).
- Whether falls under compute scale with die B's activity (crosstalk / supply) vs die A's.

## Addendum 2026-12-08 20:10 ET: LPM vs DFE repeated (p2c_lpm.sh)

Die A RX cores 6/7 RXLPMEN alternated 0/1 three times, relink each, 66-82 s windows (falls/s):

```
DFE  A12=15.57 A14=20.48 | 15.31 19.19 | 13.15 16.67
LPM  A12=19.27 A14=14.65 | 16.68 12.71 | 16.13 12.29
```

LPM: ch14 about -30%, ch12 about +15%, every pair. The sum changes little. The receiver mode is a
per-lane lever, not a fix; it argues for an RX-side cause on those two lanes. Default left at DFE
(link falls are ~1% of the token).
