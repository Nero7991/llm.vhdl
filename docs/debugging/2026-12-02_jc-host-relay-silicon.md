# JC 27B: the lean B-to-A relay (`jc_loop --relay fast`) on silicon (2026-12-02)

## The question

From docs/superpowers/specs/2026-12-02-jc-host-relay-design.md: with die A's rows already from
its own HBM, the web UI ran at 4.49 tok/s (222.6 ms/token) against a fabric time of 131.8
ms/token at the UI's positions, so about 90 ms/token was host-side. Does `--relay fast`
(one bulk read of die B per poll; die A's next token and any RESEND written before any other
broker call) keep the output bit-exact and reach the predicted ~6.5 tok/s?

Hardware: Jungle Cat, both dies on `jccard_swgw1`, die A on the `-ownpc-emb` image (record
2026-12-02_jc-embedding-in-hbm-silicon.md). Host tree: branch relay at b1550570, BC-250 copy
`~/relay_tree`. Silicon dir `W=/mnt/storage/fk33_builds/embhbm_silicon_2026-12-02`.

## The answer

Yes. Bit-exact at K1 and at 500 tokens of context. MEASURED in the web UI: 6.94 tok/s on a
120-token answer (prediction ~6.5), against 5.43 for legacy relay on the same server and
broker. The phase log puts the host share at 12.3 ms/token (fast) against 54.5 ms (legacy);
the fabric (131.8 ms) is now the bound. Die B's RX drops are mostly link-downs, not CRC
failures.

## Procedure, in order

1. K1, legacy then fast, each after a clean GDN rezero and an `--open-only` program stream
   (jc_loop on the workstation through the socket forward). Gate: ids and both x-outs equal.
2. `jc_ctxtest.sh pair` N=500 with `--row-src gather --relay fast`. Gate: `^CTXTEST_PASS` and
   ids equal to the earlier `ctx_gather` run (legacy relay).
3. Web UI A/B, jc_loop on the BC-250: server with `--jc-loop-relay legacy --jc-loop-phase-log`,
   two requests, stop; same with `fast`. `ui_phase.jsonl` copied after each request, read with
   `tools/jc/phase_report.py <file> --fabric-ms 131.8 --skip 1`.

## Evidence

Step 1:
```
JCLANE_DONE rezero
jc_loop: link A frames_sent 2 resends 1; B frames_good 1 crc_fails 1 seqpos_bad 0 link_downs 0
JCLOOP_DONE ids=1 reason=MAX_NEW
8678
JCLANE_DONE rezero
jc_loop: link A frames_sent 1 resends 0; B frames_good 1 crc_fails 0 seqpos_bad 0 link_downs 0
JCLOOP_DONE ids=1 reason=MAX_NEW
8678
RELAY_K1_SAME   (x-out A also equal to the gather K1 run's)
```

Step 2:
```
CTXTEST_PASS mode pair dies A B N 500 SHORT repeats 2 tests 'input output': every run reached 500 GOs with no die error, ids identical across runs
CTXTEST_RUN input_r1 end: 53 s   input_r2: 39 s   output_r1: 99 s   output_r2: 105 s
RELAY_EQ_GATHER input_r1 input_r2 output_r1 output_r2
jc_loop: link A frames_sent 925 resends 425; B frames_good 500 crc_fails 24 seqpos_bad 389 link_downs 591
jc_loop: link A frames_sent 941 resends 441; B frames_good 500 crc_fails 28 seqpos_bad 405 link_downs 580
jc_loop: link A frames_sent 899 resends 399; B frames_good 500 crc_fails 29 seqpos_bad 366 link_downs 483
jc_loop: link A frames_sent 905 resends 405; B frames_good 500 crc_fails 17 seqpos_bad 385 link_downs 509
```
(legacy relay, same test, earlier: output runs 157 and 153 s.) `seqpos_bad` is the fast
mode's duplicate RESEND, rejected by die B as designed (spec section 5 ruling).

Step 3 (server `timings`):

| relay | request | prompt_n | prompt_ms | predicted_n | tok/s |
|---|---|---|---|---|---|
| legacy | primary colours | 26 | 2296 | 6 | 5.65 |
| legacy | buck converter | 26 | 2361 | 120 | 5.43 |
| fast | primary colours | 26 | 2223 | 6 | 7.20 |
| fast | buck converter | 26 | 2228 | 120 | 6.94 |

`UI_TEXT_SAME` (legacy, fast and the earlier gather run's 120-token answer).

Phase reports (120-token request):
```
legacy: PHASE_MS_PER_TOKEN median 186.3; RELAY 25.7; DETECT 20.6 (ESTIMATE); RESEND 22.1 x 0.97/token; HOST 54.5
fast:   PHASE_MS_PER_TOKEN median 144.1; RELAY 12.9; DETECT 3.1 (ESTIMATE); RESEND 12.9 x 1.27/token; HOST 12.3
```

## Measured and REJECTED (do not retry)

- An in-broker relay as the next step: the spec measured the socket hop at ~0.1-0.2 ms
  against ~5.4 ms per broker call (BMC round trip); with 12.3 ms of host time left it can
  gain at most a few ms. Not worth building now.

## Measurement traps hit

- **Legacy is 5.43 here, 4.49 in the embhbm record.** Same images and requests; this run had a
  freshly started broker, the earlier one a broker that had served three context tests. The
  ctxtest host-path runs also slowed run over run. Suspect: the broker or BMC degrades over a
  session. Compare relay modes only within one broker lifetime, as here.
- **Switching `JC_BC_REPO` while a broker runs** made `jc_bc_lane.sh stop` report "none
  running" (its `broker_pid` checks the cwd), the new broker refused the socket, and the next
  rezero's loads lost the BMC (`ConnectionResetError`). The first K1 pair ran without a valid
  rezero and was discarded. Fixed in b1550570: stop and start refuse a live broker from
  another tree, naming it.
- A test of that fix first failed for two harness reasons, not the script: a child of pytest
  lingers as a zombie (so /proc/PID stays), and a SIGINT that lands before the child installs
  its handler hits the background job's inherited SIG_IGN. The test detaches the child and
  waits for a ready file.

## Open, not determined here

- The within-session slowdown of the host path (see traps).
- Die B's link-downs (~1 per token): the next host-visible term, and the case for fixing the
  receiver or having die A repeat its frame in RTL.
