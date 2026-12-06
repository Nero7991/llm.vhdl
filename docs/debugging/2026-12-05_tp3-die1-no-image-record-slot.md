# TP phase 3 die 1: no slot for the 512-byte image record (2026-12-05)

## The question

From the silicon-prep agent (offline, 2026-12-05): in
`/mnt/storage/llama-models/qwen38-27b-tp3-die1-emb/manifest.json` the descriptor arena is exactly
600 jobs x 512 B = 307,200 B, the whole reservation, so `fk33_imgfp.record_addr` refuses
(`NoRecordSlot ... would overwrite descriptor 599`) and `hw/jc/host/jc_side_image.py` asserts:
card1 cannot get a side.json, and `server/pl_backend.c` pl_open refuses a die whose record cannot
be read. Die 0 (599 jobs) fits with exactly 512 B spare. Hypothesis given: phase 1 reserved by the
card bound (A_N_JOBS 612) and phase 3's Task 2 by the die's job count.

Images: TP phase 3 die images from `pack_model_fk33.py --tp3-die d` (tp1 branch, Task 2), own-PC
with spill, embedding placed by `emb_gather_place.py`. No hardware involved.

## The answer

`tools/hbm_map.py desc_arena()` sized the arena as `align_up(jobs * stride, 4096)` with no room
for the image record that `fk33_imgfp` and `server/fk33_imglock.c` put in the arena's LAST 512
bytes. Every image before die 1 had a slot only because page rounding left >= 512 B over; a job
count that is a multiple of 8 (600) leaves 0. The hypothesis is wrong on one point: phase 1 did NOT
reserve by the card bound; it also sized by the die's own job count (die A 612 jobs -> 315,392 B,
die B 587 -> 303,104 B, MEASURED from the manifests) and was lucky the same way. Fix: reserve
`jobs * stride + 512`, page-rounded (`hbm_map.desc_arena_need`), and make `check_arenas` FAIL a
manifest with no record slot.

## Ruling: job count + record, not the card bound

- The card reads only the program's descriptors: A fetches descriptor i at `base + i * stride`
  for the job indices in the program; `A_N_JOBS` (612) is only a bound (`a_job_counter`,
  `a_desc_adapter` refuses idx >= N_JOBS); tp1-ledger "WHERE THE A JOB LIMIT LIVES".
- `gen_layer_program --arena-image` REFUSES an arena whose `hbm.desc_arena_jobs` differs from the
  program's job count ("a partial program is not loadable as one"), so `desc_arena_jobs` must be
  the die's count; sizing by 612 would need a second field and would refuse both phase 3 programs.
- Every record consumer addresses `desc_arena_base + desc_arena_bytes - 512`
  (`fk33_imgfp.record_addr`, `fk33_imglock_addr`, `jc_broker.load_fence`), so the only requirement
  is `jobs * stride + 512 <= desc_arena_bytes`. Job count + record meets it at minimum cost: one
  extra page only when `jobs * 512` is a multiple of 4096 (die 1 only, of all images on disk).

## Procedure

1. Read where the bytes are sized: `hbm_map.desc_arena` (the only sizing, called by
   `derive_region_block` and by `pack_model_fk33`'s KV-ceiling search) -> `align_up(stride*jobs, PAGE)`.
2. Read every consumer of the record address: `fk33_imgfp.record_addr` (refuses when
   `jobs*stride > bytes-512`), `jc_side_image.py` (assert), `server/fk33_imglock.c fk33_imglock_addr`
   (returns `base+bytes-512` whenever `bytes >= 512`, NO job check), `pl_backend.c pl_open`.
3. Scanned every manifest under `/mnt/storage/llama-models` with the new `record_slot_fail`:
   27 manifests, only `qwen38-27b-tp3-die1` and `-die1-emb` fail.
4. Test first, against a git-archive snapshot of 625dd37a (the pre-fix tools), then the fix.
5. Regenerated both dies into new `-r2` dirs with the fixed packer (same script as Task 2), diffed
   every object's placement and every file's bytes against the old images, re-ran the oracles and
   the silicon-prep side-image step.

## Evidence

Old tools, `tools/test_image_record_slot.py` (`/mnt/storage/fk33_builds/scratch/tp1/recslot/old_tree_reasons.log`):

```
hw/fk33/host/fk33_imgfp.py:325: fk33_imgfp.NoRecordSlot: the descriptor arena's 600 jobs x 512 B stride use 307200 of its 307200 reserved bytes, leaving 0 -- less than the 512-byte record.  Writing it would overwrite descriptor 599.  Refusing.
tools/test_image_record_slot.py:80: AssertionError: no record slot at 128 job counts, first [8, 16, 24, 32, 40, 48, 56, 64]
```
(the other shapes fail on the old tree only at the new `record_slot_fail` attribute, after
`record_addr` passed for them.) New tools: 17 passed; tools + hw/jc/host + hw/fk33/host 1137
passed, 4 skipped (before the r2 images existed); `hbm_map --self-test` TEETH PASS.

Regenerated images (MEASURED, `cmp_r2.py`, `/mnt/storage/fk33_builds/scratch/tp1/recslot/cmp_die{0,1}.log`):

```
=== die1-emb
placement: 0 of 498 objects differ in ('file', 'hbm_offset', 'nbytes', 'pieces', 'blake2b_128', 'segments') (13917 pieces in new)
  HBM desc_arena_base: 8583352320 -> 8583348224
  HBM desc_arena_bytes: 307200 -> 311296
  HBM emb_gather differs (structured)        [pieces 17..26 hbm_offset -4096, header hash]
  HBM gdn_const_base: 8580038656 -> 8580034560
  HBM kv_ceiling: 8315109376 -> 8315105280
  BYTES DIFFER token_embd.gather_hdr.bin
files: 497 same inode, 3 byte-equal copies, 1 differ
```
Die 0: 0 objects differ, hbm block identical except timestamps. Programs (token.dtbl/.rel/.arena)
byte-identical to Task 2's for both dies. max_context_tokens 28,211 on both (unchanged).

Oracles on `-emb-r2` (`/mnt/storage/fk33_builds/scratch/tp1/recslot/oracles_r2.log`):

```
TP1_ARENA_PASS blocks 0:63, 599 A jobs, 985 steps, 0 wrong; 16173 sub-regions, 7232495616 B compared
TP1_ARENA_PASS blocks 0:63, 600 A jobs, 986 steps, 0 wrong; 16200 sub-regions, 7251019776 B compared
TP1_CONST_PASS 48 records (48 GDN layers, half 0/1) ... 0 findings              (both)
TP3_EMB_PASS 66 tokens, 0 wrong; E1 phase 1 bit-equal, E2 min corr 0.9959      (both)
lanes 599 slots ... L1 0, L2 0;  capacity die 8347693056 B (97.18%)
lanes 600 slots ... L1 0, L2 0;  capacity die 8366276608 B (97.40%)
hbm_map PASS (both manifests, both dies); fk33_load_weights plan PASS; MANREAD rc=0
RECORD_ADDR 0x1FFA03E00 = arena 0x1FF9B9000 + 599 jobs x 512 + 0 spare
RECORD_ADDR 0x1FFA03E00 = arena 0x1FF9B8000 + 600 jobs x 512 + 3584 spare
```
Silicon prep (`/mnt/storage/fk33_builds/jccard_tp3_silicon_prep/prep_side_tp3.out`):
`PREP_SIDE_DONE`, card1 `SIDE_OK ... token.arena@0x1ff9b8000+307200 ... imglock.bin@0x1ffa03e00+512`.
Piece counts unchanged: weights 13,946 per die, side.json 3, side_gdn.json 1, side_emb.json 28.

## Measured and REJECTED (do not retry)

- "Phase 1 reserved by the card bound A_N_JOBS 612": REJECTED. Phase 1 die B's manifest has
  `desc_arena_jobs` 587 and 303,104 B (sized by count; 2,560 B over by rounding).
- Sizing by the card bound (612 x 512 + 512): REJECTED, `gen_layer_program --arena-image`
  refuses `len(jobs) != desc_arena_jobs`, and the card never reads past the program's jobs.
- Patching only die 1's manifest hbm block by hand: not done; the arena base feeds gdn_const_base,
  the KV ceiling and the embedding placement, so the producer was re-run instead.

## Traps hit

- `fk33_imglock_addr` (C) has no job-count check: on the old die 1 image pl_open would NOT have
  refused at the address step; it would read descriptor 599's bytes as the record and refuse on
  the magic ("NO IMAGE RECORD"), and if a record had been written there first, the side load of
  token.arena would overwrite it (or the record would overwrite descriptor 599). The Python side
  refused first, which is why the defect surfaced offline.
- The test's real-manifest rows skip when the image dirs are absent (they are on /mnt/storage):
  on another machine only the synthetic rows run.

## Open, not answered

- The C side (`fk33_imglock_addr`, `fk33_manifest_read`) still does not check
  `desc_arena_jobs * stride + 512 <= desc_arena_bytes`; `fk33_manifest.c` does not read
  `desc_arena_jobs` at all. The Python producer and `check_arenas` now refuse such a manifest.
- Nothing here ran on a die; the -r2 images are proven offline only.
