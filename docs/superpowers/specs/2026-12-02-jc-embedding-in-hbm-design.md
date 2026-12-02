# Jungle Cat: the 27B embedding table in die A's HBM (design spike)

Date: 2026-12-02. Status: design note with options and a recommendation. No shipping RTL changed.
Branch `embhbm` from `jc-card` fc780146. No hardware was touched; every number below comes from
files, manifests and host-side Python.

Labels: **MEASURED** (file and tool named), **DERIVED** (arithmetic shown), **ESTIMATE**
(assumption stated).

## The question

Die A's token loop gets its embedding row from the host each token (NEED_ROW, then 5,120
mantissas through the BMC). `token_embd.weight` (715,313,152 B, mv4i) is in `dropped_tensors` on
both dies. Where can it live in HBM, in what format, what does `embed_gather` and the packer need,
and what does it buy against the web UI's ~3.2 tok/s and the card's 7.95 tok/s?

## The answer, up front

1. **It fits on die A with no RTL change, no bitstream change and no context loss**, once die A's
   KV arena is sized for the 8 attention layers die A actually runs instead of all 16.
   `embed_gather` already reads the table through the 27 sub-region offsets in the mv4i header,
   each a 33-bit offset from `emb_base`. That is a 27-entry page table with 26.49 MB pages. The
   27 pages go to 10 in segment 16, 9 in segment 0's tail and 8 at the top of the KV extent.
   Die A's context headroom goes from 20,527 to 28,880 tokens. The card stays at C_MAXPOS 16384.
2. **No useful compact format.** A lossless re-encoding saves at most ~38.8 MB (5.4%), and only
   with new decode RTL. The current mv4i layout is already minimal for a fixed-width code.
3. **Payoff: about 94 ms per token** (MEASURED `send_row` mean). That takes the UI from ~3.2 to
   ~4.6 tok/s (DERIVED). The host keeps the B-to-A token relay and the RESENDs.
4. **The relay cannot be removed without a B-to-A channel**, and none exists in copper today. Both
   existing die-to-die paths run die A to die B: the JTAG chain and the fitted GTY lanes. The
   relay can be shrunk to ~2 broker operations per token in the broker process (ESTIMATE
   ~7.1 tok/s). The RESENDs can go without hardware if die A repeats its frame until the next
   token arrives (an RTL change).

## 1. Space: the exact HBM maps (MEASURED)

Source: `/mnt/storage/llama-models/qwen38-27b-card{0-b0-32,1-b33-63}-ownpc/manifest.json`, read by
a scratch script that collects every file piece, the GDN state, the KV extent, the GDN constants,
the descriptor arena and the host X/L/desc windows. It then lists the uncovered byte ranges. There
are no overlaps on either die.

| Die A free range | Bytes | Contiguous | Note |
|---|---|---|---|
| seg 0 tail, 0x00068D000-0x010000000 | 261,566,464 | yes | after the 256 headers + `nonmatvec_f32.bin` |
| seg 15 tail + seg 16, 0x0FFA96000-0x110000000 | 274,112,512 | yes, but straddles 4 GiB | seg 16 alone (268,435,456) is `reserved_segments`, unused |
| 26 tails, segs 1-14, 17-28 | 5,677,056 each, 147,603,456 | no | own-PC padding |
| seg 31, 0x1FF9B7800 | 2,048 | | |
| **Holes total** | **683,284,480** | | 32,028,672 B short of the table |
| KV extent, 0x1D4B18000-0x1FF4AF000 | 714,698,752 | yes | `kv_extents[0]`, 16-layer accounting |

Die B: holes total 401,528,832 B (seg 0 tail 188,829,696; seg 16 tail 210,313,216; the rest are
tails of 0.05-0.25 MB). The KV extent is the same, 714,698,752 B.

**The fact that decides this: each die uses half of the KV arena.** MEASURED in code:
- `hbm.kv_bytes_per_token` = 34,816 = 16 layers x 2 x 4 KV heads x 272 B on both dies
  (`kv_layers` 16, `gdn_state_layers` 48). The arena is sized for the whole 64-block model.
- Die A runs blocks 0-32. Its attention blocks are 3, 7, ..., 31, which is 8 of them.
  `tools/gen_layer_program.py` `build_plan` stamps a C job's ordinal as
  `ao = (b - 3) // 4`, so die A's are 0..7 and die B's are 8..15 ("blk numbering stays global so
  KV and GDN state addressing is untouched", same function).
- `rtl/attn_kv_axi.vhd`: `addr = base + ((layer*N_KVH + head)*MAXCTX + pos)*REC_B`.
- `server/pl_backend.c` `pl_open`: `half = mp * (bpt/2); vb = kb + half`, with `bpt` from the
  manifest.

So at C_MAXPOS 16384 die A writes only `[kb, kb+H8)` and `[kb+H16, kb+H16+H8)`. Here
H8 = 8x4x16384x272 = 142,606,336 B and H16 = 285,212,672 B (DERIVED). The ordinal 8..15 halves
(2 x 142.6 MB) and the 144,273,408 B above 2 x H16 are never addressed by die A. Die B mirrors
this: it never touches ordinals 0..7. GDN state is similar (die A uses GDN ordinals 0..24 of 48),
but `rtl/gdn_state_store.vhd` lays mantissa, exponent and conv regions out separately, so die A's
unused GDN state is three non-contiguous pieces. It is not used below.

### Options and what each costs in context

The table is 27 sub-regions of 26,490,880 B each (24 weight, 3 scale; MEASURED
`Mv4iHeader(token_embd.weight.mv4i)`: M 248,320, K 5,120, tiles 5,174, NB 160), stride
26,492,928 at 4 KB alignment, plus a 4 KB header. Placed total: 715,257,856 B.

| Option | Where | Context on die A | RTL | Verdict |
|---|---|---|---|---|
| E1 contiguous in the KV extent | KV extent | impossible: 714,698,752 < 715,313,152 even at zero KV | none | rejected |
| **E2 per-sub-region, die-A KV at 8 layers** | seg 16 (10), seg 0 (9), KV top (8) | C_MAXPOS 16384 kept; headroom 20,527 -> **28,880** | **none** | **recommended** |
| E2a per-sub-region, no KV accounting change | as E2; KV pieces sit in ordinal-8..15 space die A never writes | 16384 kept; headroom 19,253 | none | fallback; relies on an implicit invariant |
| E3 fine row pages (RTL page table) into the 26 small tails | holes + 32 MB elsewhere | 16384 kept | page table in `embed_gather` | rejected: the holes are 32 MB short anyway, so it still needs KV space and buys nothing over E2 |
| E4 smaller C_MAXPOS, 16-layer accounting | 19 in holes, 8 in KV | max 14,440 (rebuild at e.g. 14,336; -2,048 tokens) | C_MAXPOS rebuild | rejected |
| E5 table on die B | die B fits it (holes 14 sub-regions + its unused KV 15) | none on A | none | rejected: the row is needed on die A, and the only lanes run A to B. A B-held row would reach A via the host: 10 KB instead of the 4 B token |
| E6 split across the dies | either | | | rejected for the same reason as E5 |

DERIVED headroom figures:
- E2: KV pieces start at 0x1F2A8F000, which is kb + 502,755,328. 502,755,328 / 17,408 (8-layer
  B/token) = 28,880 tokens.
- E2a: V's ordinals 0..7 end at 3 x M x 8,704 <= 502,755,328, so M <= 19,253.
- E4: (714,698,752 - 8 x 26,492,928) / 34,816 = 14,440.

E2 placement, from the scratch script (no overlap with any used range, all 512-aligned, none
straddling 4 GiB, which `tools/jc/coe_load.py` refuses):

| Sub-regions | HBM | Note |
|---|---|---|
| 0-9 | 0x100000000 + i x 0x1944000 | seg 16, `hbm_sc`'s own PC (SAXI_16) |
| 10-18 | 0x00068D000 + i x 0x1944000 | seg 0 |
| header | 0x00E9F1000 | seg 0, 4 KB; `emb_base` |
| 19-26 | 0x1F2A8F000 + i x 0x1944000 | KV extent top, ending exactly at `gdn_const_base` 0x1FF4AF000 |

The sub-region to lane assignment is free. Any order works because each offset is independent.

## 2. Format (MEASURED, scratch `embstats.py` over the whole `token_embd.weight.mv4i`)

The host row today comes from `tools/jc/jc_loop.py` `row_source`:
`embed_gather.PackedTensor(mv4i).row_bfp(tok, recipe=RECIPE_WIDE)`. That is
`value = cb[nibble] * scale_u16` at `val_exp = w_exp + 15`, then a BFP pack at TARGET_MSB 14
with round-half-up and sat16. `rtl/embed_gather.vhd` computes the same thing (`prod`, `amax`,
`sh_r = msb - 14`, `exp_val = w_exp + 15 - sh`). `server/embed_mv4i.c` is the C oracle the
benches compare against. Bit-exactness is therefore a property of the stored (nibble, scale) pairs
plus the codebook and w_exp. Any lossless re-encoding of those pairs stays bit-exact.

| Measurement | Value |
|---|---|
| scale range | 0 .. 19,208 (15 bits); 160 zero scales |
| distinct scales | 5,177; entropy 10.03 bits (stored: 16) |
| per-row max-scale width | 11 bits: 222,151 rows; 12: 18,830; <= 10: 6,962; 13-15: 377 |
| nibble entropy | 3.911 bits (stored: 4) |
| padding in the file | 32 pad rows, 27 x 2,048 B sub-region tail pad |

Lossless savings available (DERIVED):
- F1, 12-bit scales with a 377-row exception list: 247,943 x 160 x 4 bits = 19.8 MB.
- F2, per-row scale width (mean 11.04 bits): 24.6 MB.
- F3, entropy-coded nibbles, at best: 248,320 x 5,120 x 0.089 / 8 = 14.2 MB. It needs a
  variable-length decoder and a per-row index.

F2 + F3 together is ~38.8 MB (5.4%), and every one needs new decode RTL. None changes the
placement: E2 already fits with room to spare. A row-major repack (2,560 B of nibbles + 320 B of
scales per token) is the same size and only helps finer paging, which is not needed.
**Recommendation: store the mv4i sub-regions as they are.**

## 3. RTL and packer

### embed_gather: nothing for E2

`rtl/embed_gather.vhd` reads a 9-beat header at `emb_base` (4 KB aligned) and checks
N_EMBD 5120, ROWS_IF 48, NPORTS_W 24, BLOCK 32, AXI_DW 256, n_scale_sub 3, and M < 262,144. It
latches 27 offsets `offs(k) = h32(o+4)(0) & h32(o)`: 33-bit, 512-aligned, with bits 63:33 zero.
The row then reads 10 bursts from `emb_base + offs(24 + rr/16) + q*5120` (scales) and 10 from
`emb_base + offs(rr/2) + q*5120` (nibbles), in 33-bit unsigned arithmetic, i.e. modulo 2^33. So
the header's offset table already relocates each sub-region independently. An offset is written
as `(target - emb_base) mod 2^33`. A 512-aligned base keeps every 512 B burst inside one 4 KB page
and one PC.

The current card already has all of this. `gen_jc_card.py` sets `HAS_GATHER true` and
`N_EMBD 5120`, `tok/m_hbm` goes to `hbm_sc` S02 to SAXI_16, and that master is mapped to all 32
segments (`jc_card_bd.tcl`, address loop). `tok_loop_fsm` accepts ROLE_A with SRC_GATHER; it
refuses only SRC_LINK without ROLE_B. `TL_EMB_BASE_LO/HI` (0x0A0/0x0A4) exist. The silicon change
is host-side: die A gets `ROW_SRC = 0` and `EMB_BASE`.

If finer pages are ever needed (they are not for E2): extend the header to a per-sub-region page
list. For example, 512 row-groups per page (2.62 MB) gives 11 pages x 27 = 297 entries x 8 B,
which fits in the same 4 KB header page. It costs a 297 x 33 LUTRAM loaded during G_HR (75 more
beats) and `addr = page[lane][q >> 9] + (q & 511) * 5120`.

### Packer (`tools/pack_model_fk33.py` + `tools/hbm_map.py`)

1. **Per-die KV accounting.** Count the attention ordinals in the die's own program (die A:
   0..7). Emit `kv_layers_local` 8, `kv_ordinal_lo` 0 and `kv_bytes_per_token` 17,408 for die A.
   `pl_backend.c` already derives `vb = kb + mp*bpt/2` from the manifest, so die A's V moves to
   kb + H8 with no C change.

   Refuse if any C job's ordinal falls outside `[lo, lo+8)`. Without that guard, a die-B program
   on die A writes K over V. Die B keeps 34,816 B/token. A compacted die B would need
   `kb' = R - H8` and `vb' = R`; that is not needed now.
2. **Gather placement.** A `--gather-embd` mode (die A): stop dropping `token_embd.weight`, but do
   not lane-stripe it (it is not an A tensor; no descriptor). After own-PC packing:
   - enumerate the free ranges exactly as section 1 does, minus the die's used KV at
     `card_c_maxpos` and minus the GDN arena;
   - first-fit the 27 sub-regions, largest range first;
   - never straddle the 4 GiB stack line.
   Write a 4 KB `token_embd.gather_hdr.bin`: the file's header with the 27 offsets rewritten
   mod 2^33, plus a blake2b. Record `hbm.emb_gather = {base, header_file, sub_bytes, pieces}`. Each
   piece has `file_offset` = the original `w_sub_offset`/`s_sub_offset`, `nbytes` 26,490,880, and
   `hbm_offset`. Take the table out of `dropped_tensors`.
3. **New manifest checks** next to the 8 lane-stripe checks:
   - every gather piece lies inside a free range, overlapping no lane piece, KV (local), GDN,
     constants, descriptor arena or host window;
   - the KV ceiling `pl_backend` uses (today `gdn_const_base`) moves to the lowest gather piece
     above `kv_base`. This needs a small change in `server/fk33_manifest.c`/`pl_backend.c`, or
     the host check passes a KV that runs into the table;
   - a decoder oracle: `PackedTensor` over the relocated HBM image equals `PackedTensor` over the
     file for edge ids (0, 47, 48, 248,319, an all-negative block) and a random sample.
4. **Loader.** `tools/jc/coe_load.py` already loads piece lists and CRCs each piece. The header
   comes from its own file entry, so no piece mixes files.
5. **`tools/jc/jc_loop.py`.** Die A: `ROW_SRC` 0 and `EMB_BASE` from the manifest; keep
   `--mv4i` as the fallback host-row source.

### Verification (before silicon)

- GHDL: `tb_embed_gather_27b_remap` with relocated sub-regions: non-monotonic order, one offset
  that wraps mod 2^33, and the header not at the lowest address. The oracle is `pl_embed_mv4i` on
  the contiguous file. Mutants that must fail: offsets ignored (contiguous layout assumed); bit 32
  of the offset dropped; scale and weight offset tables swapped.
  **Trap:** `sim/jc_axi3_mem` indexes only bits [18:5] (IDX_W 14, a 512 KB window). Sub-regions
  whose bases agree mod 512 KB alias each other, and a wrong offset could read the right bytes.
  Choose offsets that differ mod 512 KB, or give the model address tags.
- Silicon (main session only): spot-check the pieces after load. Then run the same prompt with
  ROW_SRC host and with gather: ids and X_OUT must be byte-identical. Then the 500-token context
  test, pair and single.

## 4. Payoff

**Per-token budget now (DERIVED).**
- UI: ~3.2 tok/s = 312.5 ms per token. This figure comes from the brief and
  `2026-12-02_jc-swiglu-wide-silicon.md`; it was not re-measured here.
- Card: 125e6 / (7,962,501 + 7,763,215) = 7.95 tok/s = 125.8 ms (die A 63.7 ms + die B 62.1 ms,
  MEASURED cycles).
- Host path: 186.7 ms per token.

**What the table in HBM removes (MEASURED, `2026-11-12_jc-broker-die-switch-delayed-ack.md`,
after the QUICKACK fix).** `send_row` 38 calls, 3.58 s = **94.2 ms per row**, of which the bulk
`wrn ROW_DATA` is 54.2 ms. The rest is the POS/ROW_TOK/STATUS reads, ROW_EXP/ROW_ADDR, ROW_READY
and its landed check. NEED_ROW also costs the extra poll pass after NEXT_TOKEN: two STATUS
reads, ~11 ms (ESTIMATE from the 5.6 ms STATUS mean).

The gather adds back about 20 x 512 B bursts (~10 us) plus dequant and emit (~15k cycles,
~0.12 ms) (ESTIMATE). The row's seam writes happen in both paths.

| Saved per token | UI rate | Label |
|---|---|---|
| 54.2 ms (bulk write only) | 1 / 0.2583 = 3.87 tok/s | DERIVED, lower bound |
| 94.2 ms (whole `send_row`) | 1 / 0.2183 = **4.58 tok/s** | DERIVED, central |
| ~105 ms (plus the NEED_ROW poll pass) | 1 / 0.2075 = 4.82 tok/s | ESTIMATE |

Prefill gains the same per prompt position, because the host no longer supplies prompt rows
either.

**What stays on the host per token after this change:**
1. **The B-to-A token relay** (`OUT` drain on B, `NEXT_TOKEN` on A) and the `LINK_CREDIT` relay.
   This is ~92 ms of today's budget (DERIVED residual: 186.7 - 94.2), mostly poll latency and
   die-alternating broker calls.
2. **RESENDs on die B's RX drops.** One link-down every 2.2-4.3 s regardless of traffic (MEASURED,
   `2026-11-12_jc-loop-silicon.md` 4.3). At 126 ms per token that is one per ~17-34 tokens. Each
   drop costs a few broker calls (ESTIMATE ~1-3 ms per token amortized).
3. The OUT drain to the UI and the per-request setup. These are inherent; the host consumes the
   tokens.

### Can the relay go away without new hardware? No.

Each token is a cycle: embed (A), blocks 0-32 (A), blocks 33-63 + LM head + argmax (B), then the
next embed (A). Any two-die split needs one hop each way per token. The B-to-A hop does not exist
in copper:
- **JTAG**: TDI -> die A -> die B -> TDO (MEASURED 2026-10-06, `docs/boards/jungle-cat/README.md`
  "Chain order"). A DR scan moves data A to B only, and the BMC drives it.
- **GTY**: both fitted pairs run die 0 TX to die 1 RX (lane 0 to lane 0, MEASURED; the second
  lands on die 1 lane 4) (`2026-11-04_jc-die-to-die-gty-link-search.md`). An RX pair cannot
  drive. The other 14 pairs are unfitted, and their direction is not measured.
- **Swapping roles** does not help: both paths run device 0 to device 1.
- **Moving sampling to die A** needs die B's final residual or logits on die A: the same B-to-A
  hop, and a bigger one.
- **Shared single-ended nets** (`jcm_sync` H12, I2C global B9/B10) are copper both modules see,
  but the BMC uses them. The board record says not to drive H12 and to leave both I2C buses
  alone. They are not proposed. Using one would be Oren's call after the pin finder is probed.

So the relay goes away only with a B-to-A channel. Fitting 2 caps on an unfitted pair is a
hardware change, and it works only if one of the 14 pairs runs B to A (open).

**What can shrink without hardware:**
- **Broker-side relay (host only).** Run the relay loop inside the broker on the BC-250: poll B's
  OUT_COUNT, read OUT, write A's NEXT_TOKEN. One read and one write per token, with no Python
  client round trips. The broker numbers are MEASURED: same-die op 5.43 ms, alternating 7.22 ms.
  That makes the relay ~2.5 ms average detection plus ~12 ms of ops, ~14 ms per token (ESTIMATE),
  and 1 / (0.1258 + 0.014) = **~7.1 tok/s** with the table in HBM (ESTIMATE).

  LINK_CREDIT is redundant in generation, because A cannot start position p+1 before the token
  from p. It is still needed in prefill, where A runs ahead of B.
- **Autonomous resend (RTL, no hardware).** While die A waits for NEXT_TOKEN, `jc_link_tx`
  repeats its held frame every ~1 ms. `jc_link_rx` treats a duplicate of a consumed position as a
  silent drop, not LINK_BAD. A drop then heals without the host. NEXT_TOKEN arriving is the
  acknowledgement.

## Recommendation

1. Do **E2** now, host side only: per-die KV accounting, gather placement and header rewrite in
   the packer, the KV-ceiling fix in `pl_backend`, and ROW_SRC gather on die A in `jc_loop.py`.
   No RTL, no card build, C_MAXPOS stays at 16384, and die A's KV headroom rises to 28,880. Gate
   it with the remap GHDL bench and its mutants, then on silicon with host-row vs gather
   byte-identity and the 500-token context test. DERIVED payoff: ~94 ms per token, 3.2 to
   ~4.6 tok/s.
2. Next, the broker-side relay (~7.1 tok/s, ESTIMATE) and the autonomous frame repeat (removes the
   RESEND host path).
3. A host-free loop still needs a B-to-A pair. That is Oren's hardware decision. First establish
   whether any of the 14 unfitted pairs runs B to A.

## Open, not determined here

- Whether the 3.2 tok/s UI figure was measured with the loop driver on the BC-250 (as the 94.2 ms
  `send_row` was) or on the workstation. The saving is quoted from the BC-250 profile.
- `embed_gather` at N_EMBD 5120 has a GHDL row (`tb_embed_gather_27b`) but has not read the
  27B table on silicon. Cross-stack reads from SAXI_16 (stack 1) into seg 0 (stack 0) are
  assumed to work, as the loader's SAXI_00 writes to stack 1 do. They are not measured for this
  master.
- The direction of the 14 unfitted slot-to-slot pairs.
- The broker-relay and frame-repeat figures are ESTIMATEs; neither has been built.
