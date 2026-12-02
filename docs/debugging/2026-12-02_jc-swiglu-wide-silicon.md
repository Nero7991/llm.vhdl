# SwiGLU on the group ports on the JC silicon (jccard_swgw1), 2026-12-02

## The question

2026-12-01/02. Spec `2026-12-01-jc-swiglu-wide-design.md`: does `jccard_swgw1` (both JC dies; the B
levers of jccard_blanes2 plus Task 26's LUTRAM vbuf plus SWG_WIDE, SWG_LANES 8; bitstream sha256
78da9537...) keep values bit-exact and cut VEC_SWG from 87,077 cycles to about 8,740? Predicted:
die A 7,964,044, die B 7,763,304 seam cycles per token, 7.95 tok/s for the pair (DERIVED from the
spike and the 2026-12-01 breakdown).

## The answer

Yes. K1 is 8678, both x-outs are byte-identical to `jc27b_ownpc_2026-11-11`, and ctxtest at 500
tokens passes pair and single with ids identical to `jccard_ajob1d`'s. **Die A 7,962,501, die B
7,763,215 seam cycles per token (MEASURED), 7.95 tok/s for the pair (DERIVED, 125e6 / (A+B)),** from
6.03. VEC_SWG is 8,747 cycles per call (MEASURED), from 87,077. The prediction held to 0.02%.

## Card build (MEASURED, `jccard_swgw1_2026-12-01/`)

JCCARD_DONE on the first build. WNS: core +0.105, aclk_a +0.208, bclk +0.090; WHS +0.001 (jccard_blanes2
had +0.028, +0.015 and 0.000). B's primitives went from 307,648 to 163,529 (vbuf). JCCARD_SWG_LEVERS_OK
read SWG_WIDE on, SWG_LANES 8, and swiglu_mem LANES 8 with WIDE_IO 1.

## Evidence (MEASURED)

```
K1 p3 last 8678 / K1_ANCHOR_OK p3
KCYC p3 die A 7962501 faults 0x00000000
KCYC p3 die B 7763215 faults 0x00000000
CTXTEST_PASS pair / single (N 500, repeats 2); IDS_SAME x4 vs jccard_ajob1d
CONTROL_OK die A diff 32, die B diff 316; BRK_CLOSURE A +0.027%, B +0.009% OK
BRKTAB die A: A 39.74% (mean 10,340), B_JOB 33.23% (105,837), VEC_NORM 11.76% (14,188),
              C_JOB 10.58% (105,324), VEC_SWG 3.63% (8,747)
```

## Traps hit

- **The SWG build-log check's regex** (`synthesizing module`, unanchored) also matched Vivado's
  `done synthesizing module` line, so it refused every real log. The review caught it during
  synthesis. It was patched in the build tree before the check ran (BUILD_TREE_PATCH.txt) and
  committed with a test on the real done line (0c6646b6).
- **The context tests' GDN re-zero lost the BMC connection mid-load** on the first try. It ran from
  the BC-250's stale repo copy because JC_BC_REPO was missing from the script. Re-run with the current
  tree: pass.
- **The web UI rate (about 3.2 tok/s)** is set by the host path, not by the card: the per-token
  embedding row push and the B-to-A token relay through the BMC.

## Open

- The next levers by share: A 40%, B_JOB 33%, VEC_NORM 12% (the norm adapter, DERIVED -> about 8.5
  tok/s), C_JOB 11%.
- The host-free loop needs three things: the embedding table in HBM, a reverse lane pair on the
  carrier, and a fix for die B's RX drops.
