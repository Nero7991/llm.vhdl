# TP phase 3 addendum: exchange points and the tp_link attachment (2026-12-03)

Design addendum to `docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md` (sections 3
and 5.3), written with phase 1 (`docs/superpowers/plans/2026-12-03-jc-tp-phase1.md`, branch
`tp1`). Not RTL. It states what phase 1 already fixed, where the exchange points sit in a phase 3
program, and how `tp_link` attaches to the TX tap and the RX buffer phase 1 built. Labels:
MEASURED (tool named), DERIVED (arithmetic shown), ESTIMATE (assumption named).

## 1. What phase 1 fixed, and phase 3 keeps

| item | phase 1 (single die, both halves) | phase 3 (two dies, one half each) |
|---|---|---|
| shape | `QWEN38_27B_TP2` (half heads, hidden 5,120, FFN 8,704) | same record |
| B / C ordinals | `TP_EMU`: elaborated at `tp_bc_shape` (blocks doubled), half h at 2*ord + h | `TP_EMU` off: ordinal ord, the die's own half only |
| row-parallel partial of the die's half | A job, `dst = R_ER`, `FLG_TP`: region file AND the TX tap | identical; the tap feeds `tp_link`'s TX buffer |
| the peer's partial | an A job with `FLG_TP`, `dst = R_NONE`, `FLG_TO_E` (the RX job) writes the RX buffer locally | `tp_link` writes the RX buffer; the program has no RX job |
| the add | `OP_VEC_RES` with `FLG_TP` = VEC_RES3(X, R_ER, RX slot), held until `rx_valid(slot)` | identical; `rx_valid(slot)` is set by `tp_link`'s `msg_done` |
| slot | `ordinal(0)` of the FLG_TP jobs; policy mixer 0, FFN 1 (generator parameter) | identical (section 2.2) |
| RX buffer | 2 slots x hidden int16, LANES-wide groups, outside the region file and the lock | identical contents; write port moves to `tp_link` (section 3.2) |
| slot freed | at VEC_RES3's DONE (the unit reads every group twice) | identical; the free is also `tp_link`'s permission to commit message k+2 there |
| refusals (`err_tp`) | FLG_TP A job with any other dst; RX job without FLG_TO_E or with FLG_TO_SMP; RX job into a VALID slot | the RX job itself becomes a refusal (a phase 1 program on a phase 3 card) |

The VEC_RES3 arithmetic is order-invariant (exact sum, one rounding: ref/seq_vec_res3_vec.c O8,
and the unit oracle `tb_seq_vec_res3`), so die 0 adding (X, own, peer) and die 1 adding (X, own,
peer) produce the same bits although their y0 and y1 are swapped. Phase 3 needs no operand-order
convention between the dies. MEASURED for the C reference (O8, all six permutations); the RTL's
operand symmetry is not separately tested (open item 1).

## 2. The exchange points in the program

### 2.1 Where they are

Per block, per die (phase 3, die d holds half d):

```
VEC_NORM  X -> XN
A jobs    column-parallel, the die's heads (qkv x3, z, beta, alpha | q, k, v)
B or C    ordinal g (the die's own half; no doubling)
A job     row-parallel partial -> R_ER, FLG_TP, ordinal = slot 0      <- TX: message k
VEC_RES   FLG_TP, ordinal = slot 0                                    <- EXCHANGE POINT k
VEC_NORM  X -> XN
A jobs    ffn_gate, ffn_up (rows 8,704d..), VEC_SWG
A job     ffn_down partial -> R_ER, FLG_TP, ordinal = slot 1          <- TX: message k+1
VEC_RES   FLG_TP, ordinal = slot 1                                    <- EXCHANGE POINT k+1
```

Ruling (addendum): **no separate `OP_TP_EXCH` step.** Spec 5.3 lists `OP_TP_EXCH` (wait until
exchange k completes) and `OP_VEC_RES3`; phase 1 showed the wait is VEC_RES3's start gate
(`start` is a level held by `rx_valid(slot)`), so a separate step would only add a descriptor
fetch and an issue slot (spec 5.1's barrier ESTIMATE has ~300 cycles of it) with nothing for it to
do. The exchange point is the VEC_RES3 step. Condition (b) of spec 5.3 (own message fully
acknowledged) gates only TX buffer reuse (2.3), never the add.

Phase 3's program per die is phase 1's program with the half loop collapsed to h = d and the RX
job deleted, which is the PP step count: per GDN block norm + 6 column jobs + B + partial + add =
10, plus the FFN's norm + gate + up + SwiGLU + down + add = 6, 16 in all; per attention block 13
(DERIVED from the generator's per-block emission; the FLG_TP partial replaces the PP partial one
for one and VEC_RES3 replaces VEC_RES). Phase 1's single-die program is 26 per GDN block and 21
per attention block (DERIVED: 103 steps for 2 GDN + 2 attention blocks + 3 tail, MEASURED by the
generator for sim/llama_top_dtbl_tp_b4a2.hex).
The generator change is `build_plan(..., tp_emu=False, tp_die=d)`: phase 3 work, not done here.

### 2.2 Slot parity, epoch and XID

- **Slot = exchange kind**, mixer 0 and FFN 1, as in phase 1. Within a token the data
  exchanges strictly alternate mixer, FFN, so kind = k mod 2 there; across a token boundary the
  last FFN (slot 1) is followed by the next token's first mixer (slot 0), so the alternation
  holds across tokens too, which is what spec 5.3's "receiver sees at most k and k+1, two
  buffers" bound needs. DERIVED: 64 blocks x 2 = 128 data exchanges per token, even.
- **The argmax exchange (spec 3.3, exchange 129) does NOT use the data buffers.** Its payload is
  8 B (max as int32 at a common exponent, index); it is a register pair in `tp_link` with XID
  slot 2. Routing it through buffer k mod 2 = 0 (k = 128) would put two consecutive exchanges
  (argmax, then the next token's mixer) on slot 0 and break the two-buffer bound. Ruling
  (addendum): slot 2 is a register, not a buffer.
- **Epoch**: a host register written at START (spec 5.3), carried in every chunk; unchanged.
- **Position**: the token position the sequencer already keeps (`obs_tok_pos` in
  `rtl/llama_top.vhd`).
- **Block**: today the FLG_TP jobs carry the slot in `ordinal(0)` and leave `ordinal(7:1)`
  zero; phase 1 RTL reads only bit 0. Ruling (addendum, for the phase 3 generator): stamp
  `ordinal = 2*blk + slot` on both FLG_TP jobs of an exchange (blk 0..63 fits 7 bits), and
  `tp_link` checks it against its own exchange counter (k / 2 within the token) and refuses a
  mismatch with an error latch. That is a stale-program / skipped-step detector the XID otherwise
  lacks, and costs no field. The descriptor's `const_base` is NOT usable for this: a
  manifest-stamped (card) program writes it only on norms (`cbase_every` is false for
  `--stamp manifest`, tools/gen_layer_program.py).
- **Residual CRC32 of the previous add** (spec 5.3 message header): computed on VEC_RES3's
  output write stream (`vw_we`/`vw_data`, group form) as it is written, so it needs no read port
  on R_X (2.4).

### 2.3 TX buffer reuse (condition (b))

A TX job of slot s may start only when message k-2 (same slot) is fully acknowledged. Phase 1 has
no such gate (the tap is a write-only port). Phase 3 adds `tx_free(slot)` from `tp_link` and holds
an FLG_TP TX A job's START (not its issue: the same level-gate shape as VEC_RES3's `tp_gate`)
until it is set. Because the A job drains for thousands of cycles after its start, gating the
start is sufficient; nothing writes the TX buffer outside an FLG_TP TX job.

## 3. How tp_link attaches

### 3.1 TX side (the tap phase 1 built)

| `llama_top` port (phase 1) | `tp_link` (phase 3) |
|---|---|
| `tp_tx_we`, `tp_tx_gaddr`, `tp_tx_be`, `tp_tx_data` (one LANES-wide int16 group per write, element writes as one-lane groups) | TX buffer write port A, core clock, slot `tp_tx_slot` |
| `tp_tx_done` + `tp_tx_exp` (one cycle at the TX job's done) | `msg_ready(slot)` with the message exponent, core clock; crosses to the link clock as a toggle |
| (new) `tx_free(slot)` input | from `tp_link`: all chunks of the slot's last message acknowledged |

The TX buffer is a true dual-port memory: port A written by the tap (core clock, LANES x 16 b),
port B read by the chunker (link clock, 64 b, the Aurora user width), so **the buffer is the clock
crossing** and the data path needs no other CDC. Resends read port B again; the chunker is port
B's only user. The message is immutable from `msg_ready` until `tx_free`, so port B never reads
a group port A is writing (the reuse gate in 2.3 guarantees it).

### 3.2 RX side (the buffer phase 1 built)

| phase 1 RX buffer | phase 3 |
|---|---|
| write port: the A arm's RX job drain (`rxw` in `gtp`, core clock) | `tp_link`'s commit of a chunk with a passing CRC, link clock, 64 b |
| `rx_exp(slot)` latched at the RX job's done | the message header's exponent, latched with `msg_done` |
| `rx_valid(slot)` set at the RX job's done | set by `msg_done(slot)` (toggle-synchronised into the core clock; the exponent is stable before the toggle) |
| read port: VEC_RES3's operand 3, group address, one registered cycle | unchanged, core clock |
| freed at VEC_RES3's done | unchanged, and returned to `tp_link` as `rx_free(slot)`: permission to commit message k+2 into the slot |

So the RX buffer becomes a true dual-port memory too (port A link clock 64 b write, port B core
clock LANES x 16 b read), and the phase 1 `rxw` write mux is deleted. A chunk for a slot that is
not free is held by `tp_link` (it may hold at most message k+1 per spec 5.3); a chunk beyond k+1
is the spec's latched protocol error.

### 3.3 Read-port budget

| memory | phase 1 ports | phase 3 ports | note |
|---|---|---|---|
| region file R_ER | A drain write, VEC_RES3 group read (operand 2) | unchanged | the tap is parallel to the write, not a read |
| region file R_X | VEC_RES3 group read + write | unchanged | CRC32 taps the write stream |
| TX buffer | 1 write (tap) | 1 write (tap, core) + 1 read (chunker, link) | true dual port, both ports used |
| RX buffer | 1 write (A drain, core) + 1 read (VEC_RES3, core) | 1 write (tp_link, link) + 1 read (VEC_RES3, core) | true dual port, both ports used |

No memory needs a third port. VEC_RES3 reads every group twice (two passes: exponent, then
values), both through the same read port, so the read budget is one port. Size per buffer pair: 2
slots x 5,120 x 16 b = 163,840 b (DERIVED); at 72-bit BRAM36 ports a 128-bit core port needs 2
columns of 2 x 1,280 deep (2 slots x 640 groups) = 4 to 6 BRAM36 per buffer (ESTIMATE, depends
on the link-side width mapping), 8 to 12 for TX + RX per die, against spec 5.3's ~10 BRAM36
ESTIMATE. The phase 1 card build measures the RX buffer's actual mapping on the VU35P (it is the
one memory phase 1 adds); Vivado elaboration rows d_tp / d_tp_nores3 in the phase 1 report are
the first look.

### 3.4 The lane set (added 2026-12-04, corrected the same day; rulings in tp1-ledger.md)

Wiring (from the schematic, 2026-12-04, the lane study's CORRECTION 3): every GT channel n in
0-15 is wired in BOTH directions, die A TX n to die B RX n and die B TX n to die A RX n, each
direction a separate cap pair fitted on its own. Fitted and MEASURED on silicon today
(`docs/debugging/2026-12-04_jc-lane-map-after-cap-rework.md`, main tree): A->B on 0, 2, 4, 6 and
B->A on 8, 10, 12, 14, all at 10.3125 Gb/s.

| | die 0 (A) | die 1 (B) |
|---|---|---|
| TX GT channels (default = fitted today) | 0, 2, 4, 6 | 8, 10, 12, 14 |
| RX GT channels (default = fitted today) | 8, 10, 12, 14 | 0, 2, 4, 6 |
| allowed, either direction | 0-14 | 0-14 |

- Channel 15 is RESERVED on both dies for a PCIe host port and is refused in any TP set. (A
  first version of this section also reserved channel 7 and split the channels into a TX half and
  an RX half; both withdrawn by the schematic.)
- `tp_link` takes `N_TX`, `N_RX` in 1..7, and the GT channel of each logical lane as the
  generics `TX_CH` / `RX_CH` (`tp_link_pkg.tp_chan_arr`; die defaults `TP_D0_TX_CH`,
  `TP_D0_RX_CH`, `TP_D1_TX_CH`, `TP_D1_RX_CH`), checked at elaboration by `tp_lanes_ok` (count,
  channel 0-14, distinct within the direction). A channel may appear in both TX_CH and RX_CH of
  the same die: its two directions are independent pairs. The logical peer map stays `LANE_MAP`
  (now 7 x 4 bits); with the defaults it is the identity, because TX channel n lands on RX
  channel n and both dies list their channels in the same order.
- The seventh lane's RX channel_up bit travels in header w5 bit 23 (bits 16-21 hold lanes 0-5);
  bit 23 was unused, so a 1..6-lane link is wire-identical to before.
- The first build stays at 4 each way: spec section 5 puts the extra lanes' value in failover
  reliability, not bandwidth. Lanes 0 and 2 measured error-free, the other six near 1e-6
  (untuned), which the link-layer retry absorbs. Adding lanes later is a generic change, not an
  RTL change; the card wrapper (phase 3) instantiates one Aurora channel per listed GT channel.

## 4. What phase 1 leaves unchanged, and what phase 3 still has to build

Unchanged by phase 1 and needed by phase 3: the embedding gather and output norm (replicated);
the LM head split by rows and the argmax exchange (spec 3.3) do not exist yet in any program;
`TP_EMU` is a phase 1 lever only and must be off on a phase 3 card.

Phase 3 work this addendum implies:
1. `tp_link` (spec 5.3) with the TX/RX attachment of section 3 and the `tx_free`/`rx_free` pair.
2. `llama_top`: replace `gtp`'s RX write mux with the `tp_link` port; add the TX start gate
   (2.3); turn the RX job into a refusal; keep `err_tp`.
3. Generator: `tp_die = d` (one half), `ordinal = 2*blk + slot` on FLG_TP jobs, the LM head row
   split and the argmax exchange step.
4. Host: START epoch per run; the `CAPS` check that refuses a TP program on a bitstream without
   `TP_RES3` (phase 1 review focus item 5: a TP program on a levers-off bitstream runs every
   VEC_RES3 as a two-operand add and every RX job as a discarded A job, silently).

## 5. Open, not determined

1. RTL operand symmetry of VEC_RES3 (swap y0 and y1 bit-identical) is asserted by the C
   reference only; a bench case that swaps the two memories would test the RTL.
2. The TX start gate's cost: if message k-2 of the same slot is not yet acknowledged when the
   next same-kind partial is ready (one block later, ~0.5 ms, spec 5.1), the die stalls. With
   T_HB = 2 us heartbeats this should never bind (ESTIMATE); phase 2c's lane measurements decide.
3. The link-side width (64 b) to core-side width (LANES x 16 b) mapping of the two buffers and
   whether the card's LANES makes the BRAM count above hold; measured at the phase 3 elaboration.
4. Whether `ordinal(7:1)` stays free on FLG_TP jobs once phase 3's B/C changes land (they read
   `ordinal` only on B and C jobs today).
