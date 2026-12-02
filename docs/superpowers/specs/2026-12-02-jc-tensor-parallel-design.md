# Tensor parallel across the Jungle Cat's two dies (design spec), 2026-12-02

Status: design spec, autonomous ruling (CLAUDE.md AUTONOMY, 2026-11-29), after a Fable consult
(section 9). No RTL edited, no build, no hardware, no Vivado. Branch `tpspec` from `jc-card`
d867cb21. The cycle model behind every DERIVED tok/s figure is in appendix A (reproducible with
Python from the census file it reads).

Labels: **MEASURED** (source named), **DERIVED** (arithmetic shown), **ESTIMATE** (assumption
named). Cycles are 125 MHz `clk_core` seam cycles unless marked. Pair tok/s is fabric-only, as in
every JC spec: pipeline (PP) = 125e6 / (A + B), dies in series; tensor parallel (TP) =
125e6 / (per-die cycles + exchange cycles), dies concurrent. Host time is excluded (it is ~12 ms
per token today, MEASURED, `docs/debugging/2026-12-02_jc-host-relay-silicon.md`; TP removes it,
section 3.3).

## 0. The question

Today the dies run pipeline-parallel by layer (die A blocks 0-32, die B 33-63 + LM head), in series
per token: 7.95 tok/s pair MEASURED; 8.73 / 9.95 / 11.45 after norm wide, N1 and N2 (DERIVED,
`2026-12-02-jc-next-fabric-lever-design.md`, which put TP at 15.7-17.5, ESTIMATE). Answer:
(1) the TP partition, exchange points and bytes; (2) the lane budget and a link-layer retry that
survives the measured link-downs without the host; (3) the hardware prerequisites, for Oren to
decide; (4) predicted pair tok/s per option at positions 0 and 500; (5) a phased plan testable on
today's hardware with output-level oracles.

## 1. The answer

1. **Partition** (section 3): Megatron-style. Every input projection is split by head or by row
   (column-parallel in the usual naming, no communication), every output projection (`ssm_out`,
   `attn_output`, `ffn_down`) by its input dimension (row-parallel, leaves a partial sum). Norms
   and the residual are replicated. **Two all-reduces per block, 128 per token, plus one
   8-byte argmax exchange**, each 10,240 B of mantissas per direction (BFP16 partial,
   section 4): **1.32 MB per token per direction**. GDN state and KV cache split by head (24 of
   48 value heads, 2 of 4 KV heads per die): per-die state stays what it is today and KV per
   token halves. The embedding is replicated (it fits, section 3.5), so each die embeds the next
   token itself: **TP needs no host relay at all**.
2. **Lanes** (section 5): one 10.3125 Gb/s lane each way moves a 10 KB partial in 8.3 us; with
   ~1.5 us latency and ~4 us of barrier overhead (both ESTIMATE) the 129 exchanges cost 222k
   cycles, **3.6% of the TP token**. More lanes buy 0.2-0.3 tok/s. **Lanes matter for reliability, not bandwidth.** A lost frame
   cannot be host-resent 129 times per token (P(no loss in a token) = 0.94^129 = 3e-4 at the
   measured ~6% frame loss), so an in-fabric retry is mandatory: per-message chunks with CRC,
   a standalone bitmap-ACK heartbeat, per-chunk resend timers suppressed while the lane is down,
   lane failover, an epoch in every exchange id, two buffers per direction, all autonomous of the
   sequencer (section 5.3).
3. **Hardware prerequisite** (section 6): **at least one B-to-A lane pair**. None is fitted; which
   of the 14 unfitted pairs run B to A is not known. First identify the directions without
   soldering (probe the unfitted pads while IBERT drives every TX), then fit one B-to-A pair
   (H1) or two (H2, the second as a failover spare); the board refclk parts in the same session
   if they are in.
4. **Predicted pair tok/s** (section 7, DERIVED from the per-op model, B recurrence halving with
   heads is an ESTIMATE): with the planned levers (N2) in, **PP 11.49 vs TP 20.2 at position 0,
   PP 8.19 vs TP 14.9 at position 500** (one lane each way; 19.8 / 14.6 with link-downs at
   19.4/s x 1 ms; 19.1 / 14.3 if B's run halves only in its state sweep). On today's levers:
   PP 7.95 vs TP 13.4 at position 0.
5. **Plan** (section 8): every phase up to the two-die run is testable without the reverse lane.
   Phase 1 runs TP numerics on today's PP topology (each die computes both halves of its own
   blocks and reduces locally), so the TP datapath, its numerics against the single-die
   reference and llama.cpp, and the per-die cycle prediction all reach silicon before any cap is
   fitted. The two-die run must then reproduce phase 1's token ids bit for bit.

## 2. Baseline and the cycle model

### 2.1 The census it starts from

MEASURED, `/mnt/storage/fk33_builds/breakdown_swgw_2026-12-02/runs/` (jccard_swgw1, position 0):
die A 7,962,533 cycles (25 GDN blocks at 242,378, 8 attention blocks at 238,144), die B 7,763,531
(23 GDN, 8 attention, LM head 270,197). One GDN block on die A (steps 0-15 of `steps_A.csv`):

| step | cycles | | step | cycles |
|---|---:|---|---|---:|
| VEC_NORM | 14,191 | | ssm_out | 8,421 |
| attn_qkv x3 | 3,555 + 2,897 + 7,771 | | VEC_RES | 1,317 |
| attn_gate (z) | 7,774 | | VEC_NORM | 14,188 |
| ssm_beta, ssm_alpha | 477 + 477 | | ffn_gate, ffn_up | 22,008 + 21,380 |
| B_JOB | 105,836 | | VEC_SWG | 8,747 |
| | | | ffn_down, VEC_RES | 21,994 + 1,317 |

An attention block replaces qkv/gate/beta/alpha/B with attn_q 15,801 (q and its gate,
12,288 rows), attn_k 1,701, attn_v 1,679, C_JOB 105,324.

### 2.2 The per-op model (DERIVED, tested against the census)

- **A window** = 153.7 + rows x cols / 4,818.6 cycles. Least-squares fit over the 231 die-A
  jobs of 11 tensors (attn_qkv's three sub-jobs excluded: their row split is not in the census);
  it predicts each tensor's mean window within 1% except beta/alpha (205 vs 179,
  +26 cycles on a 180-cycle job) (appendix A output). Port ceiling for comparison: 24 ports x 64
  weights per aclk x 400/125 = 4,915 weights per core cycle (DERIVED).
- **A control** = ceil(rows/8)+2 (y drain) + ceil(cols/8)+4 (x copy; 2 on an x-keep job) +
  max(ceil(rows/48), ceil(cols/32)) (shape check) + 129, the decomposition of the next-lever
  spec 2.4. Checked per tensor: ffn_gate 3,314 predicted vs 3,314.5 MEASURED mean, ffn_down
  3,493 vs 3,493.2, ffn_up 2,672 vs 2,669.3, ssm_out 1,735 vs 1,732.9.
- B_JOB and C_JOB from the phase tables of the next-lever spec (2.2, 2.3); VEC_NORM, VEC_RES,
  VEC_SWG as measured.
- **Whole-token check**: the model rebuilds die A at 7,962,670 (MEASURED 7,962,533, +137) and
  die B at 7,762,383 (MEASURED 7,763,531, -1,148); 7.95 tok/s either way. This checks the
  composition, not independent evidence: the per-op constants came from the same census.
- The lever states reproduce the next-lever spec: normw 8.73, N1 9.95, N2 11.49 (spec: 11.45;
  the spec subtracted lever 1 from N1's die totals with a 856,621/786,627 split, the model
  recomputes per block).

### 2.3 How each op scales under TP (N = 2)

| op class | TP per die | label |
|---|---|---|
| A, column-parallel (qkv, z, beta, alpha, attn_q/k/v, ffn_gate/up) | rows / 2, all blocks | DERIVED from 2.2 |
| A, row-parallel (ssm_out, attn_output, ffn_down) | cols / 2, all blocks | DERIVED from 2.2 |
| A, LM head | rows / 2 (124,160 of 248,320) | DERIVED |
| A job count | doubles per die (each die runs all 64 blocks); fixed ~283 cycles per job doubles with it | DERIVED |
| VEC_NORM, VEC_RES | replicated: full cost on both dies, all 129 / 128 | DERIVED |
| VEC_SWG | 8,704 elements: half, 4,374 | ESTIMATE (linear in elements) |
| B_JOB | state load/save, adapter and run halve with value heads; sequencer 1,609 and remainder 870 stay | ESTIMATE; pessimistic variant: run halves only in its 49,152-bclk state sweep, +7,502 per job |
| C_JOB | block and adapter halve (q/k norms, RoPE, gate walk, emit, head loads, KV quantise all per head) | ESTIMATE |
| C per position | 547 per job (silicon, DERIVED in the next-lever spec) -> 274 per job at half the heads; 16 jobs per die | ESTIMATE |

B_JOB under TP: (18,303 + 45,724 + 16,693 + 22,634) / 2 + 1,609 + 870 = 54,156 today; 43,874
with N1's adapter (2,070 / 2); 26,376 with N2's movers hiding load and save (DERIVED). C_JOB:
(84,827 + 20,488) / 2 = 52,658 today; 43,634 with N1's adapter (DERIVED).

Replicated work is the term that keeps TP below 2x: 129 norms x 14,188 = 1.83M per die today
(23% of a TP token), 129 x 3,309 = 0.43M after norm wide (DERIVED). Norm wide is worth more
under TP than under PP.

## 3. The partition

### 3.1 Per GDN block (48 blocks)

Die d in {0, 1}. Shapes rows x cols per die.

| op | split | per die | communication |
|---|---|---|---|
| attn_norm (RMS) | replicated | 5,120 | none |
| attn_qkv | by head: key heads 8d..8d+7 (q and k: 1,024 rows each), their value heads (3,072 rows) | 5,120 x 5,120 (3 jobs) | none |
| attn_gate (z) | same value heads | 3,072 x 5,120 | none |
| ssm_beta, ssm_alpha | same value heads | 24 x 5,120 each | none |
| conv1d (kernel 4) | per channel, local | q/k/v channels of the die's heads | none (conv state split with the channels) |
| gated delta rule (B) | 24 value heads, 8 key heads | state 24 x 128 x 128 | none |
| gated RMSNorm on y, z gate | per head, local | 3,072 | none |
| ssm_out | row-parallel (input 3,072 of 6,144) | 5,120 x 3,072, partial | **all-reduce 1** |
| residual add | VEC_RES3 (section 4) | 5,120 | uses both partials |
| ffn_norm | replicated | 5,120 | none |
| ffn_gate, ffn_up | rows 8,704d..8,704d+8,703 | 8,704 x 5,120 each | none |
| SwiGLU | local | 8,704 | none |
| ffn_down | row-parallel (input 8,704) | 5,120 x 8,704, partial | **all-reduce 2** |
| residual add | VEC_RES3 | 5,120 | uses both partials |

The value-head-to-key-head grouping (3 value heads per key head) must follow the GGUF tensor
order, not an assumed contiguous one: the packer has to select die d's rows of attn_qkv's v part,
attn_gate, beta, alpha, ssm_a/dt, conv weights and ssm_out's columns by the SAME head list, read
from the loaded tensors by the phase 0 head-map script (section 8; Fable item 2; open in 11).

### 3.2 Per gated-attention block (16 blocks)

| op | split | per die | communication |
|---|---|---|---|
| attn_norm | replicated | 5,120 | none |
| attn_q (q and output gate) | 12 q heads (two GQA groups of 6) | 6,144 x 5,120 | none |
| attn_k, attn_v | KV heads 2d, 2d+1 | 512 x 5,120 each | none |
| q/k RMS norm, RoPE, attention, gate | per head, local; KV cache of the die's 2 KV heads | | none |
| attn_output | row-parallel (input 3,072) | 5,120 x 3,072, partial | **all-reduce 1** |
| residual add, ffn_norm, FFN | as GDN block | | **all-reduce 2** |

### 3.3 Token ends

| op | split | communication |
|---|---|---|
| embedding gather | replicated table on both dies (715,313,152 B mv4i, MEASURED, embhbm spec) | none |
| output_norm | replicated | none |
| LM head | rows 124,160d..124,160d+124,159 | none |
| argmax | local over the die's half, then exchange (max value as int32 at a common exponent, index); the lower index wins a tie on both dies | **exchange 129: 8 B each way** |

Both dies then hold the same next-token id and start the next position. Neither the B-to-A token
relay nor LINK_CREDIT exists in TP.

### 3.4 Bytes exchanged (DERIVED)

Per all-reduce, per direction: 5,120 x 2 B = 10,240 B mantissas, plus exponent, header and CRC
(section 5.3 chunking: 5 chunks of 2,048 B, 24 B overhead each) = 10,360 B on the wire.

| unit | per direction | both directions |
|---|---:|---:|
| per all-reduce | 10,360 B | 20,720 B |
| per block (2) | 20,720 B | 41,440 B |
| per token (128 + 8 B argmax) | 1,326,088 B | 2,652,176 B |

With the s48 contract of the old E spec (section 4.2): 30,720 B mantissas per all-reduce, 3.93 MB
per token per direction. Today's PP moves one 10 KB frame A to B per token.

### 3.5 State, KV and HBM per die (DERIVED, capacity ESTIMATE)

- GDN state per die: 48 blocks x 24 heads x 128 x 128 = 18.9M elements; PP die A today:
  25 x 48 x 128 x 128 = 19.7M. No new capacity.
- KV per token per die: 16 blocks x 2 (K, V) x 2 heads x 272 B = 17,408 B, half today's
  `hbm.kv_bytes_per_token` 34,816 (MEASURED, embhbm spec).
- Weights per die: die A streams 6.29 GB per token for 33 blocks (DERIVED, next-lever spec 2.4,
  from the port rate and window). Scaling by window cycles (MEASURED census): die B's 31 blocks
  6.29 x 2,493,592 / 2,655,145 = 5.91 GB, LM head 6.29 x 261,736 / 2,655,145 = 0.62 GB; total
  12.82 GB, **half per die 6.41 GB, plus the replicated embedding 0.715 GB = 7.13 GB**
  (DERIVED). Today's die A holds 6.29 + 0.715 = 7.0 GB and still has 28,880 positions of KV
  headroom at 34,816 B (MEASURED, embhbm spec). TP adds 0.13 GB per die and halves KV per
  position, so it fits (ESTIMATE until the packer lays it out; die B's segment map is not
  checked). Fallback if it does not: split the embedding by vocab rows with the LM head, the
  owner of the argmax row sends the 10 KB row (one more exchange per token, Fable item 1).

## 4. Numerics of the reduction

### 4.1 Chosen: BFP16 partials and a three-operand residual add (P16, VEC_RES3)

- Each die runs its row-parallel job in today's BFP output mode (`out_mode 00`): no s48 partial
  mode in the JC's tiled A path (not verified that it exists there), no new pack unit.
- It sends its packed partial y_d (5,120 int16 + exponent, the same format as today's residual
  frame).
- The residual add becomes **VEC_RES3**: out = pack(x + y_0 + y_1), the three operands aligned to
  one grid under `seq_vec_res.vhd`'s clamp rule, summed exactly, rounded and packed once. Same
  two-pass skeleton, same 1,317 cycles (ESTIMATE: the third operand is read in the same pass
  from the RX buffer port). **Headroom**: today's clamp is SHMAX = ACC_W - MANT_W - 1, sized for
  two operands; three need one more accumulator bit (or SHMAX - 1). The reference
  `ref/seq_vec_res_vec.c` gets the three-operand variant first and its six oracles extended.
- **Replica identity**: the operands are always (residual, y from die 0, y from die 1) in that
  order on both dies. The sum is exact before the single rounding, so order does not change the
  value; the fixed order guards a future non-exact variant. Identity also needs lossless
  exchanges (CRC) and identical replicated inputs, so the embedding and norm-gain tables get a
  CRC32 at load time on both dies, compared by the host before START (Fable item 8).
- **Divergence detector**: each die computes CRC32 over its post-add residual and sends it in the
  next exchange's header; the receiver compares with its own and latches `TP_DIVERGE` (epoch,
  position, block, slot). Teeth: a mutant that perturbs one die's VEC_RES3 by one ulp on one
  element must latch it; a mutant that skips the compare must fail the same bench.
- **Cost of the extra rounding**: each partial is packed to 15 magnitude bits of its own maximum
  before the sum, where single-die PP packs the sum once. The bound is 1 ulp of each partial's
  grid (DERIVED from the pack rule), which is large relative to the sum when the partials cancel.
  GDN's recurrent state carries per-token differences forward, so a per-layer bound says nothing
  about tokens (Fable item 5): it is measured, with pass and fail declared in advance (section 8,
  phase 0 and 1).

### 4.2 Alternative: the E spec's s48 contract

`2026-08-21-tp-collective-design.md` 2.1 (normative for E so far): unrounded s48 partials with a
per-die y_exp, min-align by floor, one round and pack after the sum. Closer to single-die
numerics, but 3x the bytes (30,720 per exchange), a partial mode in the tiled A path and a new
reduce-and-pack unit with its own amax pass (~640 cycles per exchange, ESTIMATE). At one lane it
costs ~1.1 tok/s against P16 at N2 (DERIVED: +129 x (16.4 us x 125 + 640) = +347k cycles;
125e6 / 6,527,399 = 19.15 vs 20.23). It is
the fallback if P16 fails the declared numerics gate.

Ruling T1 (section 9): P16 + VEC_RES3. The E spec's 2.1 gets a CORRECTION block pointing here
when phase 1 lands on silicon and the gate passes, not before.

## 5. The lane budget

### 5.1 Bandwidth and latency per exchange (DERIVED; latency and barrier ESTIMATE)

Aurora 64B66B at 10.3125 Gb/s: 10.3125 x 64/66 = 10.0 Gb/s = 1.25 GB/s of user data per lane
(CC and framing overhead under 0.1%, ESTIMATE). Latency L = 1.5 us one way (ESTIMATE: GT TX/RX
pipelines, gearbox and elastic buffer ~0.5-1 us, CDC into `clk_core`, CRC check of the last
chunk; never measured on this link). Barrier B = 500 cycles per exchange (ESTIMATE: an
`OP_TP_EXCH` sequencer step ~300 plus inter-die arrival skew ~200; the census's step-to-step
spread over 100 steps is 230-334 cycles, MEASURED BRK_JITTER, analysis.txt).

| lanes each way | wire, 10,360 B | L + wire | cycles incl. B | x129 per token | share of N2 TP token |
|---:|---:|---:|---:|---:|---:|
| 1 | 8.29 us | 9.79 us | 1,723 | 222,300 | 3.6% |
| 2 | 4.14 us | 5.64 us | 1,206 | 155,600 | 2.5% |
| 4 | 2.07 us | 3.57 us | 946 | 122,000 | 2.0% |
| 8 | 1.04 us | 2.54 us | 817 | 105,400 | 1.7% |
| 1, s48 payload, 30,840 B | 24.7 us | 26.2 us | 3,771 (+640 pack) | 569,000 | 8.8% |

Both directions run at once (an all-reduce is a simultaneous swap), so the figure is per
exchange, not per direction. Each 1 us of latency is 129 x 125 = 16k cycles per token, 0.05
tok/s at N2 (DERIVED): latency is not the lever it was in the PCIe-era E spec.

**The datapath into and out of the link must be direct.** Today `jc_link_tx` is filled from
R_X through `tok_loop`'s seam master and `jc_link_rx` is drained into window 2 the same way,
~0.25 ms each (ESTIMATE, on-fabric loop spec section 2). At 129 exchanges that is ~64 ms per
token: TP would be slower than PP. The A y drain writes the TX buffer as it writes the region
file, and VEC_RES3 reads the RX buffer as its third operand (5.3, interfaces).

### 5.2 What the measured link-downs do to an exchange

MEASURED (`2026-12-02_jc-lane-linkdown-analysis.md`): die B RX `channel_up` falls 7.2/s in decode
(dies alternate), 19.4/s in prefill (both compute), 0.35/s with frames and no compute; ~1 ms mean
down (ESTIMATE from 0.82% of polls low; no duration distribution exists); ~5-7% of 10 KB frames
lost, bursty; 60% of CRC fails without a down. Untested causes: activity-coupled refclk jitter
through GTGREFCLK, supply noise, CBCC hard errors, and die A's core resetting its shared
transceiver because its unfitted RX sees no CC (`2026-11-12_jc-loop-silicon.md` 7).

- **Without retry it is fatal.** An exchange is a blocking point for both dies. `jc_link_rx`
  has no recovery path besides the host RESEND (`TMO_LINK` is 0xFFFFFFFF on B), and the host
  path (~13 ms broker action, MEASURED) cannot serve 129 exchanges per token. At ~6% frame loss:
  P(token with no lost exchange) = 0.94^129 = 3.4e-4 (DERIVED). Every token would hang.
- **With retry**, a down costs its remaining duration plus the resend of the in-flight chunks.
  Exchanges come every ~0.5 ms (129 in ~62 ms), so almost every down blocks one. TP keeps both
  dies computing all the time, so the prefill rate applies: 19.4/s x ~1 ms = **1.9% of the
  token** (ESTIMATE; 3.9% if the reverse lane drops independently at the same rate; more if
  continuous concurrent compute raises the rate above prefill's, which had host gaps; and the
  1 ms is a mean: a long-down tail is what would trip the fatal timeout, Fable item 15).
- **More lanes help only with failover and only if downs are per-lane.** Independent downs on N
  lanes per direction without failover: rate 2N x 19.4/s, at 4x4 a 15% loss. With failover a
  down costs the in-flight chunk's resend (~2 us). If the cause is common (refclk, VCCINT noise,
  a shared quad reset), all lanes fall together and spares buy nothing. Phase 2c measures which.
- CRC fails without a down (~3% of frames, DERIVED from 60% of 5%) cost one chunk resend
  (~2-3 us) each: under 0.1% of the token.

### 5.3 The link-layer retry (specified)

Name: `tp_link` (E's transport), one instance per die, N_TX and N_RX lanes (generics; first build
1 and 1), each lane an independent simplex Aurora 64B66B channel (not a bonded channel: a bonded
channel falls whole when one lane falls). The engine runs on its own state machines, autonomous
of the sequencer: ACKs, heartbeats and resends continue while the sequencer waits at a barrier
(Fable item 12).

**Messages and chunks.**
- A message is one die's contribution to one exchange: exchange id XID = (epoch 8 b, position
  16 b, block 7 b, slot 2 b: 0 mixer, 1 FFN, 2 argmax), exponent, residual CRC32 of the previous
  add, payload. The epoch is written by the host at START and differs per run, so a stale chunk
  from an aborted attempt at the same position is refused (Fable item 10).
- Cut into C = 5 chunks of 2,048 B (argmax: 1 chunk). Chunk header 20 B: type (DATA, ACK,
  ABORT), XID, chunk index, chunk count, ACK field (below); trailer CRC32 over header and
  payload. A chunk is committed only if its CRC passes and its XID is the current or next
  expected one (see buffers).

**Acknowledgement (heartbeat first, piggyback second).**
- Receiver state per message: a C-bit received bitmap.
- **Primary: a standalone ACK chunk (XID, bitmap for the current and the next message) every
  T_HB = 2 us on every up TX lane while any message is outstanding in either direction**, and at
  once on each commit. A die missing a chunk of exchange k has no message k+1 to piggyback on,
  so the heartbeat cannot be optional (Fable item 9). It also replaces a re-up handshake: after a
  lane returns, the next heartbeat carries the receiver's state.
- Secondary: every DATA chunk header carries the same ACK field.
- Duplicates (bitmap bit set) and chunks of an already completed XID of the current epoch are
  dropped and re-acknowledged, so a sender whose ACK was lost completes.

**Resend.**
- Sender keeps each message in its TX buffer until all C bits are acknowledged.
- Per-chunk timer from the chunk's last send: resent when T_RTO (register, default 20 us, about
  2x the one-lane exchange) passes without its bit set. Timers are frozen while the lane it went
  out on is down, and a chunk on a downed lane is moved to an up lane at once if one exists
  (failover); with no lane up nothing is sent (no 50-resend thrash on a 1 ms down, Fable item
  11). On re-up, missing chunks go at once.
- With N_TX > 1: chunks are striped over lanes that are up. The bitmap makes order irrelevant,
  so no reorder buffer.

**Buffers (DERIVED bound).** Exchange k completes on a die when (a) the peer's message k is fully
received and (b) its own message k is fully acknowledged. The die may compute and SEND message
k+1 once (a) holds, before (b). The peer cannot send message k+2 before it has received the
die's k+1, which the die cannot send before receiving k. So a receiver sees at most messages k
and k+1: **two RX buffers and two TX buffers per direction, 2 x 10 KB each** (~10 BRAM36 per die,
ESTIMATE). A chunk with an XID beyond k+1 is a protocol error (latched). Condition (b) gates only
the reuse of a TX buffer (two exchanges later), so the ACK return is off the critical path.

**Deadlock freedom.** Sending never waits on receiving within an exchange (drain into TX, then
wait), resends are driven by timers and `channel_up`, not by the peer's progress, and the engine
is independent of the sequencer. A die whose two TX buffers are both unacknowledged holds its
next drain: back-pressure, not a deadlock, while any lane can deliver.

**Fatal path.** If an exchange makes no progress (no new commit, no new ACK bit) for T_FATAL
(register, default 1 s until phase 2c gives the down-length tail), the die latches
`TP_LINK_FATAL` with (XID, bitmaps, lane states), sends ABORT on every up lane and stops the
sequencer at the exchange. A die that receives ABORT latches `TP_PEER_ABORT` and stops. The host
treats the token as failed if either die reports it (Fable item 13).

**Recovery after a fatal (option, Question 4).** GDN recurrent and conv state are mutated in
place per block, so an aborted position cannot simply be re-run. With N2's background movers
already saving and loading state per block, a two-bank layout (load from bank b, save to bank
1-b, flip the bank pointer after the token's argmax exchange) makes a token re-runnable for
capacity only (~2 x 40 MB per die, ESTIMATE), no extra traffic; KV writes are idempotent by slot
(Fable item 14). Without it, a fatal means re-prefilling the sequence.

**Counters** (readable through the existing control path): per lane: `channel_up` falls, a
down-duration histogram (8 bins, 1 us to 100 ms), CRC fails, chunks sent / resent / committed /
dropped as duplicate, `rx_hard_err` / `rx_soft_err` (the linkdown fix spec's instrumentation);
per die: exchange-time histogram (8 bins, 1 us to 10 ms), maximum exchange time, T_RTO expiries,
heartbeats sent, divergence events.

**Interfaces.** TX side: a write port the A y drain drives in parallel with the region file
(address, int16 pair, valid) plus `y_exp` and `msg_ready` from the sequencer. RX side: a read
port VEC_RES3 reads as operand 3, and `msg_done(k)` to the sequencer. The sequencer gains
`OP_TP_EXCH` (wait until exchange k completes) and `OP_VEC_RES3`.

**Area** (ESTIMATE): one more Aurora simplex core per direction per lane, the engine, 10 BRAM36
of buffers and VEC_RES3's third read port; a few thousand LUTs against swgw1's 73.0% CLB
(MEASURED, next-lever spec 2.5). Checked by the phase 1 card build before committing to phase 3.

## 6. Hardware prerequisites (for Oren)

What the board records say (`docs/boards/jungle-cat/README.md` 9,
`2026-11-04_jc-die-to-die-gty-link-search.md`, `2026-11-03_jc-gty-slr1-unpowered-qpll-control.md`):
- 16 slot-to-slot pairs, 32 cap pads (0201 footprint; Oren fitted 0402 100 nF X7R). GT rails are
  powered only in SLR0 (quads 124-127).
- Fitted: 2 pairs, both die 0 (A) TX to die 1 (B) RX: lane 0 to lane 0 (MEASURED 0 errors at
  1.25 Gb/s, BER 1.7e-8 at 10.3125 untuned) and a second pair landing on die 1 lane 4 (X0Y4),
  marginal (BER 0.0061 at 10.3125; source TX probably die 0 X0Y5, not confirmed; "one cap
  joint?").
- The other 14 pairs: direction and lane not measured. DERIVED guess from the count: two quads,
  4 lanes each way per quad, so 6 more A-to-B and 8 B-to-A. Not confirmed.
- No board refclk reaches the GTs (the X1/X2 oscillator fix is designed and ordered, not fitted);
  the link runs on a fabric MMCM through GTGREFCLK ("internal testing only", UG578).

**Identifying the B-to-A pairs without soldering** (Fable item 18, adapted). Fable proposed a
powered-off continuity probe from the GT pins; the GT pins are BGA balls under the modules, so
that needs the module connector pinout, which the records do not have. The alternative that needs
no pinout: load IBERT on both dies with PRBS on every TX (main session), then probe both pads of
each unfitted cap site with a scope. The pad on the driven side of the gap carries the TX
waveform; which module that side runs toward gives the direction. ESTIMATE that it works; it is
Oren's call whether probing 0201 pads is practical.

| option | hardware work | what it buys | DERIVED tok/s at N2 levers, pos 0 / 500 |
|---|---|---|---|
| H0 | none | PP only; TP impossible (no B-to-A copper; the host relay cannot carry 129 exchanges) | 11.49 / 8.19 |
| H1 | identify, then fit 2 caps on one B-to-A pair | TP with 1 lane each way; host-free loop also for PP (removes ~12 ms/token of host relay, MEASURED); tests the hot-plug hypothesis (die A's RX then sees CC) | 20.23 / 14.93; with downs 19.83 / 14.64 |
| H2 | H1 plus a second B-to-A pair and re-seat lane 4's caps | 2 lanes each way: +0.2 tok/s bandwidth; a failover spare in each direction, worth it only if downs are per-lane | 20.45 / 15.05; with downs 20.05 / 14.76 |
| H3 | fit all 28 remaining caps, IBERT-map all 16 pairs | every pair's direction and lane in one rework; up to 8 each way; maps the board for the four-die ring | 4x4: 20.56 / 15.11 |
| R | fit the X1/X2 board refclk parts | moves the GTs off GTGREFCLK; a leading suspect for the activity-coupled downs (unproven); no direct tok/s | link-down share 1.9-3.9% -> unknown |

Recommendation (ruling T4, section 9): **identify the directions by probing, then H2** (two B-to-A
pairs and lane 4 re-seated), with **R in the same session if the parts are in**. If probing is
impractical, H3. H1 alone is enough to start phase 3; the spare matters only after phase 2c
shows whether downs are per-lane.

## 7. Predicted pair tok/s (DERIVED from appendix A; ESTIMATEs named in 2.3 and 5)

Position 0 / position 500. PP is the H0 ceiling. TP assumes P16, L = 1.5 us, B = 500 cycles,
no link-downs; parentheses apply 19.4 downs/s x 1 ms (x 0.9806).

| lever state | PP (H0) | TP 1x1 (H1) | TP 2x2 (H2) | TP 4x4 (H3) | TP 1x1, B run pessimistic |
|---|---|---|---|---|---|
| today (swgw1) | 7.95 / 6.22 | 13.39 (13.13) / 10.84 (10.63) | 13.48 / 10.90 | 13.53 / 10.94 | 12.89 / 10.51 |
| + norm wide | 8.73 / 6.68 | 15.75 (15.45) / 12.34 (12.10) | 15.89 / 12.42 | 15.95 / 12.47 | 15.07 / 11.92 |
| + N1 | 9.95 / 7.38 | 17.83 (17.48) / 13.58 (13.32) | 18.00 / 13.68 | 18.09 / 13.73 | 16.96 / 13.07 |
| + N2 | 11.49 / 8.19 | **20.23 (19.83) / 14.93 (14.64)** | 20.45 / 15.05 | 20.56 / 15.11 | 19.11 / 14.31 |

Arithmetic for the bold cell: per-die TP compute at N2, position 0 = 48 GDN blocks x 87,076 +
16 attention blocks x 101,860 + output norm 3,309 + LM head 136,251 (half the window plus its
fixed and control terms) + the token's first exposed state load 9,152 = 5,958,132 (appendix A
sums each block from 2.2 and 2.3). Exchanges 129 x 1,723 = 222,267. 125e6 / 6,180,399 = 20.23.
Position 500 adds 500 x 16 x 274 = 2,192,000 per die: 125e6 / 8,372,399 = 14.93.

Against the next-lever spec's 15.7-17.5 (ESTIMATE "with levers 1 and 2", 10-20% non-halving,
1.3-3 ms of exchange): the model lands at 17.8-20.2 for N1-N2 because the non-halving share
after norm wide is ~10% (norms 427k, VEC_RES 170k, B's sequencer and remainder 119k of a 6.0M
die) and the exchange is ~1.8 ms per token at one lane, the low end of that range.

PP pays the position slope on both dies in series (2 x 4,380 per position), TP once (4,380 per
die, concurrent), so the TP/PP ratio grows with position: 1.76x at 0, 1.82x at 500 on N2.

What the model does not hold (Fable items 3, 4, 16): per-job constants in B and C beyond those
named in 2.3 (a fixed cost that does not halve leaks straight into the TP token); the inter-die
skew beyond the 200-cycle estimate; and the norm, which is 7% of the N2 TP token. Fusing the
norm's sum of squares into VEC_RES3's pass (it already reads every residual element) removes the
norm's first pass: ESTIMATE up to ~1,650 x 129 = 213k cycles per die, +0.7 tok/s at N2, a lever
for after phase 3, not counted above.

## 8. Phased plan with oracles

Order after the consult (ruling T5): the single-die TP emulation comes first because it needs no
link and turns the per-die prediction and the numerics into measurements; the link work runs in
parallel in GHDL. Hardware runs are the main session's (CLAUDE.md hardware boundary); every track
brief repeats the rule.

**Numerics gate, declared now** (Fable item 6). The TP reference below is built from the design,
so bit-exactness against it is a structure check, not an oracle. The oracles are independent of
the design: (1) llama.cpp's float logits for the 27B GGUF; (2) the PP card's own ids (the
`CTXTEST_PASS` captures). Measured teacher-forced (the prompt positions of a prefill run, so one
early divergence cannot cascade), on at least 4 prompts x 500 positions:
- top-1 agreement with llama.cpp: **TP must be at least PP's rate minus 0.5 percentage points**;
- mean |top-1 logit - llama.cpp top-1 logit|: **TP at most 1.25x PP's**;
- the same two statistics per 100-position window, to see GDN drift with position: no window may
  break the bounds where PP does not.
TP failing either bound sends the design to the s48 contract (4.2).

**Phase 0: TP reference (no hardware, no Vivado; can start now).**
- `ref/tp27b/` (Python composing the existing C references: `ref/matvec_int4.c`,
  `ref/seq_vec_res_vec.c` extended to three operands, `ref/gdn_block_vec.c`, the attention
  reference): the 27B forward with the section 3 split and section 4 numerics, per die.
- A head-map check script: asserts, on the tensors the packer loads (not on any document), that
  value head j of attn_qkv's v part, attn_gate, beta, alpha, ssm_a/dt, the conv channels and
  ssm_out's columns all follow the same key-head grouping, and reports the grouping (Fable
  item 2).
- Runs the numerics gate offline first (the reference against llama.cpp and against a PP
  reference run of the same code), so phase 1's build is not spent on a failing design.
- Mutants that must fail the gate or the reference's own per-block compare against a PP
  reference: value heads grouped contiguously when the GGUF interleaves them (or the reverse),
  ssm_out columns from the wrong half, KV heads 2d and 2d+1 swapped, VEC_RES3 dropping y_1, the
  argmax tie rule reversed (with a constructed tie).

**Phase 1: TP numerics on today's PP topology (single-die emulation, one card build).**
- The packer and program generator emit TP-shaped jobs. For each block on a die: half 0's
  column-parallel jobs, B or C on half 0's heads, half 0's row-parallel partial into the TX
  buffer slot 0; the same for half 1 into the RX buffer slot (written locally); then
  VEC_RES3(X, Y0, Y1). Each die keeps its PP block range, so weights and state fit as today; die
  A's frame to B and the host relay are unchanged.
- On silicon this exercises everything TP needs except the link: TP weight packing, head-split
  B and C (two calls per block), VEC_RES3 with its headroom change, the TX/RX buffer ports, and
  the program's exchange points (as local barriers).
- Oracles: the numerics gate (above) on the card's prefill ids and logits; ctxtest 500 pair
  (`^CTXTEST_PASS` against the phase 0 reference's ids); K1 x-out compare per block against the
  reference (structure); the breakdown sweep per class against appendix A's per-job prediction
  (B_JOB and C_JOB at half heads measured directly: this settles the 2.3 ESTIMATEs).
- Cost: slower than PP (two B and two C calls per block, twice the A jobs); a test vehicle.

**Phase 2: the link layer (in parallel with phase 1).**
- 2a GHDL (`sim/tb_tp_link*.vhd`, `--jobs 1`): two `tp_link` instances over a channel model with
  burst bit errors, chunk drops, `channel_up` falls from 1 us to 50 ms, ACK loss, per-lane delay
  skew, one lane dead. Oracle: the receiver regenerates each message from its XID with an
  independent PRNG (not the sender's buffer, so not a round trip) and compares byte for byte; a
  message-count sentinel refuses a run that delivered nothing. Mutants that must fail: no
  duplicate drop, no re-ACK of a completed XID, one RX buffer, heartbeat off, timers not frozen
  while down (must show the resend thrash count), no epoch check (stale chunk injected after an
  abort), failover off with one lane dead.
- 2b silicon, one die, no new copper: two `tp_link` endpoints on die A lanes in GT near-end PMA
  loopback (16 lanes error-free at 10.3125 in loopback, MEASURED 2026-11-04) with an in-fabric
  fault injector (drop a chunk, force `pma_init`), while the die runs its engine. Same PRBS-from-
  XID oracle. Rides the phase 1 card build if area allows.
- 2c silicon, both dies, the real lane 0 (A to B), on the next card build that carries the
  linkdown-fix instrumentation (down-duration histogram, `rx_hard_err` / `rx_soft_err`): both
  dies computing continuously (TP's duty cycle), die B logging downs per second, the down-length
  histogram and CRC fails; and if lane 4 is re-seated, whether downs on lanes 0 and 4 coincide
  (common cause vs per-lane). This sets T_FATAL and decides whether spares are worth fitting.
- 2d, the hot-plug hypothesis without copper (Fable item 17): a die-A image whose Aurora RX side
  is held in reset (TX-only behaviour), on the same build as 2c if possible; downs per second on
  B against 2c. If downs collapse, the cause was the unfitted RX and a fitted reverse lane cures
  it as well.

**Phase 3: two-die TP, one lane each way (needs H1, H2 or H3).**
- One image, role selected at START as today; both dies run all 64 blocks on their halves;
  `tp_link` carries the 129 exchanges; the host only starts the run and reads OUT.
- Oracles: ids bit-identical to phase 1's on the same prompts (same numerics, same VEC_RES3:
  this is a real oracle because phase 1's ids are pinned to llama.cpp by the gate), zero
  `TP_DIVERGE`, ctxtest 500 pair, the exchange and down histograms; the breakdown sweep per die
  against section 7's per-block prediction.

**Phase 4: spares, refclk, ring.** A second lane each way with failover (if 2c/3 show per-lane
downs), the refclk move (R) if fitted, the norm-into-VEC_RES3 fusion, then the four-die ring at
N = 4 (subsystem E's original target; the split generalises: 12 value heads, 1 KV head, 4,352 FFN
rows per die).

Card builds: phases 1, 2c/2d and 3 are one card build each (2b rides phase 1), budgeted as the
CLAUDE.md memory rules state.

## 9. Fable consult (2026-12-02) and rulings

Brief: the partition, P16 + VEC_RES3, the retry sketch, the model and the hardware ask, as in
sections 3-7 before the consult. Advice, condensed, with the ruling on each:

1. *HBM does not fit with a replicated embedding* (ESTIMATE 8.29 GB per die from 4.5 bits per
   weight). **Rejected with measured arithmetic** (3.5): from die A's 6.29 GB per token
   (DERIVED from the measured window) TP needs 7.13 GB per die, 0.13 GB more than today's die A,
   which has ~1 GB of KV headroom. The vocab-split embedding is kept as the fallback.
2. *Take the GDN head map and conv channel order from the loaded tensors, not from HF or a
   document; script it.* **Adopted** (phase 0 head-map script; 3.1 note).
3. *Per-job constants that do not halve leak into the TP token; 129 barriers at ~2k cycles.*
   **Partly adopted**: the model already doubles A's per-job constants (2.3); B and C fixed terms
   are named; a barrier term of 500 cycles (ESTIMATE, from the measured step spread) is now in
   every TP figure (-1.0% at N2). The 2k is not supported by the census, whose steps close to
   0.03% of the run, so inter-step hand-off is already inside the step durations.
4. *Fuse the norm into VEC_RES3.* **Recorded as a phase 4 lever** (section 7), not in the
   baseline. Fable's 31% used the pre-norm-wide 14,188; after norm wide norms are 7%.
5. *P16 is not defensible by a per-layer bound because GDN carries differences forward; measure
   over 500+ positions.* **Adopted** (4.1, numerics gate).
6. *Bit-exact against the TP reference is self-referential; declare the tolerance first.*
   **Adopted** (section 8, gate with bounds stated before any run).
7. *Three operands need one more headroom bit.* **Adopted** (4.1).
8. *Replica identity rests on inputs; CRC the replicated tables at load.* **Adopted** (4.1).
9. *Piggybacked ACKs fail in the common case; make a heartbeat primary.* **Adopted** (5.3).
10. *XID collides after an abort; add an epoch.* **Adopted** (5.3).
11. *Freeze resend timers while the lane is down; per-chunk timers.* **Adopted** (5.3).
12. *The retry engine must be autonomous of the sequencer.* **Adopted** (5.3).
13. *Abort asymmetry: the first die to latch sends ABORT; either report fails the token.*
    **Adopted** (already in the draft; made explicit).
14. *Double-bank GDN state makes a token re-runnable.* **Adopted as an option** (5.3, Question 4):
    with N2's movers it costs capacity, not traffic.
15. *1 ms is a mean; measure the down-length distribution under both-dies load.* **Adopted**
    (2c, T_FATAL default 1 s until then).
16. *Skew and common-cause downs are unmodelled.* **Adopted** (barrier term; 2c measures common
    cause).
17. *Test the hot-plug hypothesis first with a TX-only build.* **Adopted** as 2d.
18. *Map the pairs by continuity, not by fitting 28 caps; fit the oscillators first.*
    **Partly adopted**: identification without soldering is adopted, but by probing pads under
    IBERT (the GT balls are not reachable for continuity). The refclk goes in the same session,
    not as a gate on TP: no record shows it is the cause, and phase 2d may show it is not.
19. *Do the single-die emulation first.* **Adopted** (T5, phase order).
20. *Worth it, but the risks are fit, non-halving terms and the link becoming correctness-critical
    129 times per token; check fabric headroom.* **Recorded**: fit is settled (item 1), the
    non-halving terms are measured by phase 1, area is checked by the phase 1 build.

Rulings: **T1** P16 + VEC_RES3 behind the declared numerics gate, s48 as fallback. **T2** the
section 3 partition, head map from the loaded tensors. **T3** the retry of 5.3 (heartbeat ACK,
per-chunk frozen timers, epoch, two buffers, autonomous engine, failover). **T4** hardware:
identify by probing, then two B-to-A pairs plus lane 4 re-seated, refclk in the same session if
the parts are in. **T5** phase order 0, then 1 and 2 in parallel, then 3; TP work starts after
N1 and N2 are built (they carry over unchanged), except phases 0 and 2a, which need no Vivado
and start now.

## 10. Questions for Oren

1. **Identifying the B-to-A pairs.** Is probing the unfitted 0201 pads with a scope practical
   while both dies run IBERT (no soldering), or would you rather fit all 28 caps in one session
   (H3) and let the main session map them?
2. **How many B-to-A pairs to fit.** One (H1, enough for TP) or two plus re-seating lane 4's
   caps (H2, failover spares each way; +0.2 tok/s and resilience only if downs are per-lane)?
3. **Board refclk (R).** If the X1/X2 parts are in, fit them in the same rework?
4. **Recovery from a fatal link error.** Accept "abort and re-prefill the sequence" (expected
   rare with retry), or reserve ~80 MB per die for two-bank GDN state so a failed token re-runs
   in place?
5. **Priority.** The recommended order is N1, N2, then TP phase 1 (one build), with TP phases 0
   and 2a (no Vivado, no hardware) starting now in parallel. TP needs the cap work only before
   phase 3, so the rework can wait until phase 1 passes the numerics gate. Agree, or do you want
   TP ahead of N2?

## 11. Open, not determined

- **The direction and lane of the 14 unfitted pairs** (the 8-each-way split is a guess from the
  count).
- **The GGUF head layout for GDN** (value-head grouping, conv channel order) in the shipped 27B
  tensors; phase 0's script answers it.
- **Whether P16 passes the numerics gate**, in particular over position (GDN drift).
- **B's run and C's block scaling with heads** (central vs pessimistic: 1.1 tok/s at N2), and C's
  per-position slope at half the heads (274 per job is half the silicon two-point figure).
- **Aurora latency on this link** (1.5 us ESTIMATE; each 1 us is 0.05 tok/s at N2) and the
  barrier term (500 cycles ESTIMATE).
- **The link-down rate when both dies compute continuously**, on the reverse lane, its duration
  tail, and whether downs are common-cause across lanes.
- **The cause of the downs** (refclk, supply, CBCC, die A's unfitted RX); phases 2c and 2d.
- **Die B's HBM segment map** with the replicated embedding and half the LM head (total fits,
  layout not checked).
- **Whether the JC's tiled A path supports out_mode 10** (only needed for the s48 fallback).
- **Area of two Aurora directions, the engine and VEC_RES3** on the composed card.
- **Prefill under TP**: one position at a time at the decode rate; PP prefill can overlap die A
  on t+1 with die B on t. Not costed.

## 12. Rejected (do not retry without new data)

| idea | why |
|---|---|
| TP over the host relay (no reverse lane) | 129 exchanges x ~13 ms broker action = 1.7 s per token (MEASURED action time) |
| one-direction "TP" (die A as a matvec co-processor for B) | die A then needs B's residual for its next half: the same B-to-A hop |
| a bonded multi-lane Aurora channel | one lane's down takes the channel down; independent lanes with failover dominate |
| more lanes for bandwidth | 1x1 to 4x4 is +0.33 tok/s at N2 (section 7) |
| exchange through the existing `tok_loop` seam path | ~0.25 ms per transfer x 129 x 2 = ~64 ms per token (ESTIMATE) |
| ring or tree all-reduce at N = 2 | one swap is already one step |
| piggyback-only ACKs | a die missing a chunk of exchange k has no k+1 to carry them (Fable item 9) |

## Appendix A: the model

Python 3.8+, reads only the census for the window fit; every other constant is quoted in
sections 2-5. Run it as is; it prints the table of section 7.

```python
# TP cycle model for docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md
import math, csv
CENSUS='/mnt/storage/fk33_builds/breakdown_swgw_2026-12-02/runs/steps_A.csv'
SH={'ffn_gate':(17408,5120),'ffn_up':(17408,5120),'ffn_down':(5120,17408),'ssm_out':(5120,6144),
    'attn_gate':(6144,5120),'ssm_beta':(48,5120),'ssm_alpha':(48,5120),'attn_q':(12288,5120),
    'attn_k':(1024,5120),'attn_v':(1024,5120),'attn_output':(5120,6144)}
pts=[(SH[t][0]*SH[t][1],int(r['a_win'])) for r in csv.DictReader(open(CENSUS))
     if r['class']=='A' and (t:=r['tensor'].split('.')[2]) in SH]
n=len(pts); mx=sum(p[0] for p in pts)/n; my=sum(p[1] for p in pts)/n
b=sum((x-mx)*(y-my) for x,y in pts)/sum((x-mx)**2 for x,_ in pts); A_FIX=my-b*mx; A_RATE=1/b
print(f'window fit: {A_FIX:.1f} + w/{A_RATE:.1f} over {n} jobs')
def job(R,C,xkeep=False,drain=True):
    return (A_FIX+R*C/A_RATE)+(math.ceil(R/8)+2 if drain else 0)+(2 if xkeep else math.ceil(C/8)+4)\
           +max(math.ceil(R/48),math.ceil(C/32))+129
H,FF=5120,17408
def gdn(S,k):
    d=S['drain']
    t=2*S['norm']+2*S['res']+S['swg']/k
    t+=job(2048//k,H,False,d)+job(2048//k,H,True,d)+job(6144//k,H,True,d)+job(6144//k,H,True,d)+2*job(48//k,H,True,d)
    t+=S['bjob'][k]+job(H,6144//k,False,d)
    return t+job(FF//k,H,False,d)+job(FF//k,H,True,d)+job(H,FF//k,False,d)
def att(S,k,pos):
    d=S['drain']
    t=2*S['norm']+2*S['res']+S['swg']/k
    t+=job(12288//k,H,False,d)+job(1024//k,H,True,d)+job(1024//k,H,True,d)
    t+=S['cjob'][k]+pos*{1:547.5,2:274}[k]+job(H,6144//k,False,d)
    return t+job(FF//k,H,False,d)+job(FF//k,H,True,d)+job(H,FF//k,False,d)
def pp(S,pos=0):
    return 25*gdn(S,1)+8*att(S,1,pos), 23*gdn(S,1)+8*att(S,1,pos)+S['norm']+270197
def tp_die(S,pos=0):
    return 48*gdn(S,2)+16*att(S,2,pos)+S['norm']+(261736-15*A_FIX)/2+15*A_FIX+8461/2+S['first']
# B_JOB parts: ld 18303, run 45724 (49152 bclk sweep = 30720 core), seq 1609, sv 16693, adapter, rem 870
def bj(k,adapter,movers,pess=False):
    run=45724/k if not (pess and k==2) else 45724-30720/2
    return (0 if movers else (18303+16693)/k)+run+1609+adapter/k+870
def sc(norm,drain,badp,cadp,movers,pess=False):
    return dict(norm=norm,res=1317,swg=8747,drain=drain,
        bjob={1:(105837 if badp==22634 else 105837-20560)-(34997 if movers else 0),2:bj(2,badp,movers,pess)},
        cjob={1:(105324 if cadp==20488 else 105324-18050),2:(84827+cadp)/2},
        first=(18303/2 if movers else 0))
SC={'today':sc(14188,True,22634,20488,False),'normw':sc(3309,True,22634,20488,False),
    'N1':sc(3309,False,2070,2440,False),'N2':sc(3309,False,2070,2440,True)}
LANE=10.3125e9*64/66/8; L_US=1.5; WIRE=10360; NEX=129; BARRIER=500
def ex(nl): return (L_US*1e-6+WIRE/(nl*LANE))*125e6+BARRIER
def tok(d,c,down=0.0): return 125e6*(1-down)/(d+c)
a,bb=pp(SC['today']); print(f'PP today model A {a:.0f} (meas 7962533) B {bb:.0f} (meas 7763531) pair {125e6/(a+bb):.2f}')
print('exchange cycles per lane count', {nl:round(ex(nl)) for nl in (1,2,4,8)})
for name in SC:
  for pess in (False,True):
    S=dict(SC[name])
    if pess: S['bjob']={1:S['bjob'][1],2:S['bjob'][2]+7502}
    for pos in (0,500):
        a,bb=pp(S,pos); d=tp_die(S,pos)
        cells=[f'{nl}x{nl} {tok(d,NEX*ex(nl)):.2f} ({tok(d,NEX*ex(nl),0.0194):.2f})' for nl in (1,2,4)]
        print(f'{name:6s}{" pessB" if pess else "      "} pos{pos:<3d} PP {125e6/(a+bb):5.2f}  TPdie {d:9.0f} '
              f'compute-only {125e6/d:5.2f} | '+' | '.join(cells))
S=SC['N2']; print('N2 per-block TP: gdn %.0f attn %.0f'%(gdn(S,2),att(S,2,0)))
```

Output of the run used for this spec:

```
window fit: 153.7 + w/4818.6 over 231 jobs
PP today model A 7962670 (meas 7962533) B 7762383 (meas 7763531) pair 7.95
exchange cycles per lane count {1: 1723, 2: 1206, 4: 946, 8: 817}
today        pos0   PP  7.95  TPdie   9116340 compute-only 13.71 | 1x1 13.39 (13.13) | 2x2 13.48 (13.22) | 4x4 13.53 (13.27)
today        pos500 PP  6.22  TPdie  11308340 compute-only 11.05 | 1x1 10.84 (10.63) | 2x2 10.90 (10.69) | 4x4 10.94 (10.72)
today  pessB pos0   PP  7.95  TPdie   9476436 compute-only 13.19 | 1x1 12.89 (12.64) | 2x2 12.98 (12.73) | 4x4 13.02 (12.77)
today  pessB pos500 PP  6.22  TPdie  11668436 compute-only 10.71 | 1x1 10.51 (10.31) | 2x2 10.57 (10.37) | 4x4 10.60 (10.40)
normw        pos0   PP  8.73  TPdie   7712949 compute-only 16.21 | 1x1 15.75 (15.45) | 2x2 15.89 (15.58) | 4x4 15.95 (15.64)
normw        pos500 PP  6.68  TPdie   9904949 compute-only 12.62 | 1x1 12.34 (12.10) | 2x2 12.42 (12.18) | 4x4 12.47 (12.22)
normw  pessB pos0   PP  8.73  TPdie   8073045 compute-only 15.48 | 1x1 15.07 (14.78) | 2x2 15.19 (14.90) | 4x4 15.25 (14.96)
normw  pessB pos500 PP  6.68  TPdie  10265045 compute-only 12.18 | 1x1 11.92 (11.69) | 2x2 12.00 (11.76) | 4x4 12.03 (11.80)
N1           pos0   PP  9.95  TPdie   6788885 compute-only 18.41 | 1x1 17.83 (17.48) | 2x2 18.00 (17.65) | 4x4 18.09 (17.74)
N1           pos500 PP  7.38  TPdie   8980885 compute-only 13.92 | 1x1 13.58 (13.32) | 2x2 13.68 (13.42) | 4x4 13.73 (13.47)
N1     pessB pos0   PP  9.95  TPdie   7148981 compute-only 17.49 | 1x1 16.96 (16.63) | 2x2 17.11 (16.78) | 4x4 17.19 (16.86)
N1     pessB pos500 PP  7.38  TPdie   9340981 compute-only 13.38 | 1x1 13.07 (12.82) | 2x2 13.16 (12.91) | 4x4 13.21 (12.95)
N2           pos0   PP 11.49  TPdie   5958132 compute-only 20.98 | 1x1 20.23 (19.83) | 2x2 20.45 (20.05) | 4x4 20.56 (20.16)
N2           pos500 PP  8.19  TPdie   8150132 compute-only 15.34 | 1x1 14.93 (14.64) | 2x2 15.05 (14.76) | 4x4 15.11 (14.82)
N2     pessB pos0   PP 11.49  TPdie   6318228 compute-only 19.78 | 1x1 19.11 (18.74) | 2x2 19.31 (18.93) | 4x4 19.41 (19.03)
N2     pessB pos500 PP  8.19  TPdie   8510228 compute-only 14.69 | 1x1 14.31 (14.04) | 2x2 14.42 (14.14) | 4x4 14.48 (14.20)
N2 per-block TP: gdn 87076 attn 101860
```

## 13. Decisions (2026-12-02, appended)

**Oren's answers (AskUserQuestion, 08:05 EST):**
- Q1, finding the B-to-A pairs: **fit all 28 caps** in one rework session; the main session maps
  the working pairs with IBERT afterwards. No scope probing.
- Q2, pair count: **H2**, two B-to-A pairs plus re-seating lane 4's caps (a spare each way).
- Q3, refclk X1/X2: **separately, later**, so the caps and the refclk are measured as separate
  changes.

**Rulings taken under the autonomy instruction (main session):**
- Ruling: Q4, a fatal link error aborts and re-prefills the sequence; no double-banked GDN state.
  Why: it is the cheaper path (no ~80 MB per die, no new state-swap path), and fatal errors are
  rare once the retry runs. Cost if wrong: a long prompt is re-run after each fatal error; the
  double bank can be added later without changing the link.
- Ruling: Q5, order N1, then N2, then the TP phase 1 card build; phase 0 and 2a proceed now
  without Vivado. Why: N1 and N2 pay off on today's copper and do not wait for the rework.
  Cost if wrong: TP arrives one build later.

**Section 5.3 amended by phase 2a (rtl/tp_link.vhd, merged 9960dc61; ledger tplink-plan.md):**
1. Header 32 B, not 20 B: the ACK carries the highest released XID plus two (key, bitmap)
   entries, since k+1 can complete before any chunk of k arrives.
2. The heartbeat runs whenever the link is enabled, not only while a message is outstanding; an
   ACK also goes out on every RX link up/down change.
3. Receivers report their RX link state in every ACK (the measured downs are RX-only and the
   sender cannot see them otherwise).
4. Timers also freeze while every local RX lane is down (the literal 5.3 rule gave 2,431 needless
   resends in a 1 ms reverse-direction down in GHDL; the amended rule gives 0).
5. Key fields are 32 bits with a width generic (default 25), so 262k-context positions need no
   format change.

## 14. Phase 0 results and the numerics gate amendment (2026-12-02, appended)

Phase 0 (ref/tp27b, merged; ledger ref/tp27b/LEDGER.md) MEASURED:
- Head map: value head g reads key head g mod 16 (tiled), on all 48 GDN layers and every per-head
  tensor; die 0 key heads 0-7 with value heads 0-7, 16-23, 32-39; die 1 the rest.
- The gate as declared in section 8 FAILS on the available data: leg (2) top-1 vs the card's ids
  474/485 against PP's 475/485 (one flip at a PP top-2 margin of 0.000); the per-block residual
  bound 0.05 is exceeded (max 1.30, block 58). Leg (1) against llama.cpp passes but on 1 prompt x
  23 positions only (the only 27B capture).
- Control: PP with a +-1 LSB dither and no split, 1,001 positions, misses the same bounds as TP
  (mean top-1 logit delta 0.0565 vs TP 0.0537; flips 3 vs 1; positions over 0.05: 138 vs 122).
  12-bit and 10-bit partials separate from the control (6 and 23 flips).

Ruling (main session, 2026-12-02): the section 8 bounds sit below the model's own run-to-run
noise floor and cannot be met by any change, so they are replaced, for phase 1 onward, by:
(a) TP no worse than a +-1 LSB dither control of PP on every statistic, beyond the spread
between two dither seeds; (b) zero top-1 flips against PP where PP's top-1/top-2 margin exceeds
0.25 logit; (c) leg (1) against llama.cpp on 4 prompts x 500 positions, TP no worse than PP
beyond the dither spread. Why: the declared bounds fail the control itself. This amendment was
chosen AFTER seeing the phase 0 data, so phase 0 is NOT claimed to pass it; it binds phase 1
and later prospectively. Cost if wrong: a looser gate admits a numerics defect that stays
inside the dither spread; the 12/10-bit mutants show the amended gate still has teeth at
n = 1,001. The 4 x 500 llama.cpp capture (about 20 GB resident, report section 6 of tp0) runs
after the current card build, with llama-server stopped.
