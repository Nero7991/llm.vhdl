# B at 16 lanes, NWIDE and split clocks on the JC silicon (jccard_blanes2), 2026-12-01

## The question

2026-12-01. Plan 2026-11-23-b-lanes-nwide, spec rev 4 (section 2.8): does `jccard_blanes2`
(xcvu35p-fsvh2104-2L-e, both JC dies; B_RECUR_LANES 16, NWIDE, B_CLK_SPLIT, NB_ENG 1, B in
SLR0; aclk_a 400 MHz, bclk 200 MHz, clk_core 125 MHz; bitstream sha256 9a32a807...) keep the
values bit-exact and cut B's job? The prediction: die A 10.75M..11.19M, die B 10.40M..10.81M
seam cycles per token, 5.68..5.91 tok/s for the pair (`jc_blanes_predict.py`, band over HBM
read latency 0/320/640 ns). Before: die A 19,285,763, die B 18,217,913, 3.33 tok/s
(`jccard_ajob1d`, 2026-11-20).

## The answer

Values are bit-exact: K1 gives 8678, the x-outs are byte-identical to `jc27b_ownpc_2026-11-11`,
and the 500-token ctxtest passes pair and single with ids identical to `jccard_ajob1d`'s.
**Die A 10,549,165 and die B 10,191,751 seam cycles per token (MEASURED), 6.03 tok/s for the
pair (DERIVED, 125e6 / (A + B)), from 3.33.** B_JOB is 105,828 cycles, from 459,417 (4.34x,
MEASURED). Silicon beats the band by about 200k cycles per die. The cause is the
predictor's A term, not B: A's engine window grew 4.0%, not 12.5%, at 450 -> 400 MHz.

## Procedure

1. Program both dies over CoE (`sqrl_bridge C<bmc> bit,bit skip 2542` on the BC-250, TERM only
   after both "Bitstream Loaded"). Load own-PC weights and side images per die with verify
   (`~/jcblanes/load_all.sh`). Broker, forward, then seam ID, CAPS, err=0, faults 0 and image MATCH
   on both dies.
2. K1 with the card's program p3 (`jc_ajob_progs_2026-11-20b`, unchanged), a GDN re-zero first,
   and the seam job-cycle counter read per die. This gives values and the whole-token cycles.
3. `jc_blanes_predict.py` against the two KCYC values.
4. `jc_ctxtest.sh` pair and single, N=500, JC_LOOP=1, with ids compared against `jccard_ajob1d`.
5. The breakdown sweep (truncated programs, 1..504 on die A and 1..488 on die B), using the
   2026-11-20 tools unchanged, for B_JOB, C_JOB and A per class.

## Evidence (MEASURED unless marked)

```
K1 p3 last 8678
K1_ANCHOR_OK p3
KCYC p3 die A 10549165 faults 0x00000000
KCYC p3 die B 10191751 faults 0x00000000
PREDICT_CHECK die A measured 10549165 band 10747273..11188948 outside 198108 OFF
PREDICT_CHECK die B measured 10191751 band 10400073..10806414 outside 208322 OFF
CTXTEST_PASS mode pair dies A B N 500 SHORT repeats 2 tests 'input output'
CTXTEST_PASS mode single dies A N 500 SHORT repeats 2 tests 'input output'
IDS_SAME n500 input / n500s input / n500 output / n500s output
CONTROL_OK die A cycles 10549686 pair 10549165 diff 521
CONTROL_OK die B cycles 10191314 pair 10191751 diff -437
BRK_CLOSURE die A ... diff -1921 (-0.0182%) -> OK
BRK_CLOSURE die B ... diff -4825 (-0.0473%) -> OK
```

| class (mean cycles) | 2026-11-20 ajob1d | 2026-12-01 blanes2 |
|---|---|---|
| B_JOB die A / B | 459,417 / 459,416 | 105,828 / 105,816 |
| A.win die A (sum) | 2,553,281 | 2,655,754 (+4.0%) |
| A.win die B (sum) | 2,397,924 | 2,493,029 (+4.0%) |
| A.ctl die A (mean) | 1,650 | 1,658 |
| C_JOB | 105,313 | 105,317 |
| VEC_SWG | 87,073 | 87,077 |
| B share of die A token | 59.55% | 25.08% |

The bench's L16_N1 job at 0 ns is 82,331 clk_core cycles; plus the old adapter residual
(22,780) that is 105,111, against 105,828 MEASURED. So B on silicon sits at the bench's
low-latency end. C_JOB is unchanged (105,317 vs 105,313): C behind the new converters on
B's shared grant loses nothing.

## Measured and REJECTED, do not retry

- The predictor's A term, A.win x (450/400 - 1): it predicted +319k (A) and +331k (B) cycles.
  MEASURED +102k and +95k. A's window is not aclk_a-bound in full at 400 MHz.
- Building this card with aclk_a 450 / bclk 225: did not close beside B in SLR0
  (`docs/debugging/2026-11-29_b225-timing.md`).

## Traps hit

- The programming wait loop's 600 s cap sent TERM to `sqrl_bridge` during die B's load: the
  48 MB bitstream loads far slower than ajob1d's 14 MB. Wait for both "Bitstream Loaded" lines.
- The BC-250's enp4s0 was on the WoL waker since 2026-11-25. It was moved to the BMC for this
  session: NM unmanaged, 198.51.100.1/24, and dnsmasq handing out only .85.
- After a JC power cycle, only die B enumerated ("Switching to Slot B"). A second power cycle
  fixed it, as on 2026-11-11.
- `env.sh` exports the old non-own-PC manifests, so the sweep's preflight refused (correctly)
  until MAN0 and MAN1 were set to the -ownpc ones.
- BRK_IDENTITY FAIL on die A (spread 3,113 against bound 1,924): the known per-step tail
  scatter, also seen on 2026-11-15 and 2026-11-20. The closure carries the totals.
- Lane, NWIDE and clock attribution is from the bench only (build-time generics).

## Open, not yet answered

- The JC's HBM read latency through the converters is still not measured directly. B_JOB
  matching the 0 ns bench row bounds it from above.
- Timing margins are about zero (aclk_a +0.015, bclk 0.000 at the card build). Temperature
  and die-to-die margin are not characterised.
- vbuf is about 98k flip-flops, not LUTRAM (final review I1, Task 26). Fixing it frees SLR0 and
  bclk margin for the next build.
- Next levers by share: VEC_SWG (27%), A (30%), B_JOB (25%), C_JOB (8%), VEC_NORM (9%).
