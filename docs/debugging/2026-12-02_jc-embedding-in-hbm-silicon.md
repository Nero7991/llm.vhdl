# JC 27B: die A's embedding rows from its own HBM, on silicon (2026-12-02)

## The question

From the spec (docs/superpowers/specs/2026-12-02-jc-embedding-in-hbm-design.md), 2026-12-02:
does die A read its embedding row from a table placed in its own HBM (option E2, no RTL
change: `embed_gather` over 27 relocated sub-regions) bit-exactly, and does removing the
per-token NEED_ROW push through the BMC (~94 ms/token) lift the web UI from ~3.2 tok/s to the
predicted ~4.6 (DERIVED)?

Hardware and build: Jungle Cat, both VU35P dies on `jccard_swgw1` (B levers, vbuf LUTRAM,
SwiGLU wide L8; commit 96e187d6), wiper unchanged. Die A image: the `-ownpc-emb` manifest
(`/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc-emb/manifest.json`, emb_base
0x10FCA8000, KV 17,408 B/token, kv_ceiling 0x1F2A8F000). Die B image unchanged (`-ownpc`).
Programs: `/mnt/storage/fk33_builds/embhbm_progs_2026-12-02/card0`. Silicon dir
`W=/mnt/storage/fk33_builds/embhbm_silicon_2026-12-02`. Host tree: branch embhbm at
a30dde7e (BC-250 copy `~/embhbm_tree`, a git archive of it).

## The answer

Yes. The gather path is bit-exact against the host-row path and against jccard_swgw1 at K1, at
500 tokens of context (pair, input and output, twice each) and single-die. MEASURED: the web
UI's decode rate goes from 3.34 to 4.49 tok/s on a 120-token answer (prediction ~4.6), and
prompt time for a 26-token prompt from 6.0 s to 2.3 s. The remaining host terms are the
B-to-A token relay and die B's RX RESENDs (about 60% of tokens on both paths).

## Procedure, in order

1. Side image for die A (`side_emb.json`, 2 objects, 28 pieces): loaded, `JCVERIFY_PASS 28
   pieces, 0 bad`, then the 3-piece tail and a full verify, `JCVERIFY_PASS 7198 pieces, 0 bad`.
   Isolates: the table and the rewritten header are in HBM byte for byte.
2. K1 through `run_prompt` (host rows, new manifest): `KV base programmed: K 0x1D4B18000 V
   0x1DD318000 ... 17408 B/token`, id 8678, `K1_ANCHOR_OK` (x-out A and B identical to
   jc27b_ownpc_2026-11-11). Isolates: the smaller die-A KV layout alone, before any gather.
3. Broker restarted on the new manifest (the old one, still on the old manifest, had to be
   stopped first or the new one refuses the socket).
4. K1 through `jc_loop.py`, host rows then `--row-src gather` (each after a GDN rezero and
   an `--open-only` program stream). Both `JCLOOP_DONE ids=1`, both 8678, x-outs of both dies
   byte-identical: `GATHER_K1_SAME`. Isolates: the row source is the only difference.
5. `jc_ctxtest.sh` at N=500: pair with host rows, pair with the gather, single with the
   gather. Ids compared against each other and against `jccard_swgw1/ctxtest`.
6. Web UI (`llmvhdl_server.py`, loop mode on the BC-250), the same two requests with host rows
   and with the gather, server restarted between them, same broker and images.

## Evidence

Step 4:
```
JCLANE_DONE rezero
JCLOOP_DONE ids=1 reason=MAX_NEW
8678
JCLANE_DONE rezero
jc_loop: die A row source gather, EMB_BASE 0x10fca8000
JCLOOP_DONE ids=1 reason=MAX_NEW
8678
GATHER_K1_SAME
```

Step 5:
```
ctx_host.log:CTXTEST_PASS mode pair dies A B N 500 SHORT repeats 2 tests 'input output': every run reached 500 GOs with no die error, ids identical across runs
ctx_gather.log:CTXTEST_PASS mode pair dies A B N 500 SHORT repeats 2 tests 'input output': every run reached 500 GOs with no die error, ids identical across runs
ctx_gather_single.log:CTXTEST_PASS mode single dies A N 500 SHORT repeats 2 tests 'input output': every run reached 500 GOs with no die error, ids identical across runs
HOST_EQ_GATHER input_r1 / output_r1 / output_r2
SWGW_EQ_GATHER input_r1 / output_r1 / output_r2
SWGW_SINGLE_EQ input_r1 / output_r1 / output_r2
```

Context-test wall times (MEASURED, ctxtest `CTXTEST_RUN ... end` lines; resends counted from
each run's `loop.out`):

| path | run | wall s | ms/token | RESENDs |
|---|---|---|---|---|
| host | input_r1 | 155 | 310 | 296 |
| host | input_r2 | 208 | 416 | 294 |
| host | output_r1 | 253 | 506 | 376 |
| host | output_r2 | 319 | 638 | 394 |
| gather | input_r1 | 114 | 228 | 288 |
| gather | input_r2 | 65 | 130 | 278 |
| gather | output_r1 | 157 | 314 | 320 |
| gather | output_r2 | 153 | 306 | 302 |
| gather single | input / output | 37-49 | 74-98 | - |

Web UI (MEASURED, the server's `timings`):

| path | request | prompt_n | prompt_ms | predicted_n | tok/s |
|---|---|---|---|---|---|
| host | primary colours | 26 | 6172 | 6 | 3.26 |
| host | buck converter | 26 | 6016 | 120 | 3.34 |
| gather | primary colours | 26 | 2282 | 6 | 5.80 |
| gather | buck converter | 26 | 2252 | 120 | 4.49 |

The two 120-token answers are the same text (`UI_TEXT_SAME 592`).

## Measured and REJECTED (do not retry)

- None of the design was rejected on silicon. The 4.6 tok/s prediction stands within the
  run-to-run spread (4.49 MEASURED on 120 tokens).

## Measurement traps hit

- **The ctxtest wall times are not a clean A/B.** The host-path runs got slower run over run
  (155, 208, 253, 319 s) with resend counts that barely moved, so something host-side
  (broker or BMC state) drifts within a session. The web UI pair, each on a fresh server and
  back to back, is the comparison to quote, not the ctxtest table.
- **The 3.2 tok/s baseline was a 6-token answer.** Quoting 4.49 (120 tokens) against it
  mixes lengths; the matched host number is 3.34 on 120 tokens.
- **The GDN rezero lost its CoE link about one prep in two** (`JCLOAD_ABORT connection lost
  (TimeoutError: timed out)`, then `JCLANE_FAIL GDN zero load on die A`), the BMC's ~290 s
  drop. A failed rezero leaves the broker stopped, so the next ctxtest fails with "broker
  does not answer", which looks like a different fault. Fixed in a16cc05b: the rezero reruns a
  load or verify that lost its link (an append cannot `--resume`), three tries; tests
  `test_remote_rezero_retries_a_lost_link` and `..._gives_up_after_three_lost_links` fail on
  the old script and pass on the new.
- **Worktree without untracked artifacts**: `jc_ctxtest.sh` defaults `JC_QTK` to
  `$REPO/build_artifacts_tok/qwen35_9b.qtk`, untracked, so it is absent in a worktree. Set
  `JC_QTK` to the main tree's copy.
- The web UI server ignored SIGINT once (the second stop); SIGTERM stopped it. Check the port
  owner's pid before starting the next server, or the new one dies on `Address already in use`
  while the old one keeps serving.

## Open, not determined here

- Why the host path slows within a session (the drift in the ctxtest table).
- The B-to-A relay and die B's RESENDs are now the largest host terms; an in-broker relay is
  the next no-hardware step (estimate ~7.1 tok/s in the UI, not yet derived against these
  numbers).
