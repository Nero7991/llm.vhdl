# Plan: the 27B embedding table in die A's HBM (option E2)

Spec: `docs/superpowers/specs/2026-12-02-jc-embedding-in-hbm-design.md` (option E2). Branch
`embhbm`. Packer and host only: no shipping-RTL change, no card build, no hardware. The live
manifests and images under `/mnt/storage/llama-models/*-ownpc` are read, never written.

## Tasks

1. **Placement tool** `tools/emb_gather_place.py` (+ `tools/test_emb_gather_place.py`). A post-pass
   over a packed die-A manifest, so the 438 placed tensors and every address in the live image
   stay byte-identical:
   - die-local KV: count the die's attention ordinals from its token program (`token.dtbl`,
     decoded by `tools/dprog_oracle.py`); refuse any C job outside `[0, n_local)`; set
     `kv_bytes_per_token` = n_local x `kv_bytes_per_layer_per_token`;
   - free ranges = HBM minus every manifest object, the GDN arena, the constants, the descriptor
     arena, the host windows and the local KV at `card_c_maxpos`; split at the 4 GiB line;
   - first fit of the 27 sub-regions (non-KV ranges largest first, the KV extent top-down), then
     the 4 KB header;
   - the rewritten header (27 offsets, `(addr - base) mod 2^33`), `hbm.emb_gather`,
     `hbm.kv_ceiling`, `kv_extents`, `max_context_tokens`; `token_embd.weight` leaves
     `dropped_tensors`;
   - checks: independent interval overlap, alignment, stack line, the RTL header rules, the
     27 equalities (header offset + base = piece address, piece file range = sub-region), and a
     value oracle (an RTL-addressed decoder over the HBM view equals `PackedTensor` on the file)
     on every page-boundary row plus a seeded sample.
   Output: `/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc-emb/` (symlinks to the live
   files plus the new header and manifest).
2. **Loader**: `hw/fk33/host/fk33_load_weights.py` `const_entries` yields the header and the table
   (the same route as the GDN constant image), so `coe_load.py` loads and verifies them and the
   broker's image fence covers them.
3. **Host C**: optional `hbm.kv_ceiling` in `server/fk33_manifest.{c,h}`; `pl_open` takes the KV
   ceiling as the lower of it and `gdn_const_base`. Test over `jc_sim_broker`.
4. **Loop driver**: `tools/jc/jc_loop.py --row-src {host,gather} --emb-base ADDR | --emb-manifest M`
   (default host); `server/llmvhdl_server.py --jc-row-src/--jc-emb-manifest` pass-through.
   `jc_sim_loop.c` gains an optional gather (`--loop-gather DIE:MV4I:BASE`) so the driver is
   tested end to end: gather ids and seam rows equal the host-row run.
5. **Programs**: regenerate die A's token program (p3 flags) from the new manifest into
   `/mnt/storage/fk33_builds/embhbm_progs_2026-12-02/` and `cmp` it with
   `jc_ajob_progs_2026-11-20b/card0`; build the side image (`jc_side_image.py`).
6. **GHDL relocation bench** `sim/tb_embed_gather_reloc.vhd` over `sim/embed_gather_reloc_tc.vhd`,
   vectors from `tools/jc/gen_embed_gather_reloc_vec.py` (the synthetic K 5120 table relocated by
   task 1's own header writer, offsets distinct mod 512 KB, one offset wrapping mod 2^33; a read
   monitor refuses any beat at an address that was never written). Mutants that must fail: one
   wrong page offset, two pages swapped, row stride off by one beat (an `embed_gather` copy in the
   snapshot). Runs from a `git archive` snapshot under `/mnt/storage/fk33_builds/scratch/embhbm/`,
   `ulimit -s unlimited`, at most 2 GHDL processes.
7. **Hand-off**: exact silicon steps for the main session (section below, filled in at the end).

## Results (2026-12-02, host only; no hardware touched)

Commits on `embhbm`: `d8f9d7a9` (placement tool, hbm_map, loader, fingerprint), `ff9eb659`
(`hbm.kv_ceiling` in the C manifest reader and `pl_open`), `1d1964f5` (`jc_loop --row-src gather`,
sim loop model `--loop-gather`, web-server pass-through), `5b105e3c` (GHDL relocation bench).

**The image** (MEASURED, `tools/emb_gather_place.py ... --all-rows`, log in the directory):
`/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc-emb/` (262 entries: symlinks to the live
`-ownpc` files and to the 27B table, plus `manifest.json`, `token_embd.gather_hdr.bin`,
`emb_place.log`). The live `-ownpc` manifest is untouched (blake2b `a81df4f7...` recorded in
`derived_from`, mtime 2026-11-10).
- Pages: 10 in segment 16 (0x100000000..), 9 in segment 0 (0x00068D000..), 8 at the KV top
  (0x1F2A8F000..0x1FF4AF000, ending at `gdn_const_base`); header (`emb_base`) 0x10FCA8000.
- KV: ordinals 0..7 read from `jc_ajob_progs_2026-11-20b/card0/token.dtbl`; 17,408 B/token;
  V at kv_base + 142,606,336; `kv_ceiling` 0x1F2A8F000; `max_context_tokens` 28,880
  (C_MAXPOS stays 16384).
- P5: raw nibbles and scales on all 248,320 rows, BFP rows on 64 boundary rows + 4,096 sampled
  (seed 20261202), through the loader's own entries: equal to the file.
- `fk33_load_weights.py plan`: PASS, 260 objects in 7198 extents. `coe_load.plan_frames` die A:
  3,954,511 frames, 7198 ranges. `tools/hbm_map.py`: PASS, disjoint across 4 allocators.

**Programs** (MEASURED, `cmp`): die A's token program regenerated from the new manifest
(`--token --shape 27b --blocks-range 0:32 --no-lmhead --x-exp 0 --x-keep`) into
`/mnt/storage/fk33_builds/embhbm_progs_2026-12-02/card0/` is byte-identical to the live
`jc_ajob_progs_2026-11-20b/card0/token.{dtbl,rel,arena}` (and so is the same run on the old
manifest). Nothing in the program depends on the V base: it moves in the KVV register only.
The same directory holds the new side images (`jc_side_image.py`: `side.json`, `side_gdn.json`,
`imglock.bin` with kv_bytes_per_token 17408, fingerprint 48a1b38f...) and `side_emb.json`
(the table alone: 2 objects, 28 pieces, workstation paths).

**Tests** (all MEASURED, this tree):
- `tools/test_emb_gather_place.py` 17 passed, with mutants for each refusal (die B's ordinals,
  an ordinal gap, an allocator landing on the KV, two pages on one address, the stack line, a
  header that does not land, header rules, a ceiling under the KV) and three P5 oracle mutants
  (two pages swapped, one page 4 KB off, row stride one beat off): all caught.
- `server/tests/test_kv_ceiling.py` 7 passed; the mutant with the ceiling ignored in
  `pl_backend.c` fails exactly `test_one_page_short_is_refused_and_names_the_ceiling`.
- `tools/jc/` 704 passed (incl. `test_jc_loop_gather.py`: gather ids and die A X_OUT equal the
  host-row run, single and pair, with no ROW_DATA write; a base 4 KB off stops GATHER_ERR; a
  bitstream without HAS_GATHER is refused before setup). One regression found and fixed on the
  way: `jc_link_soak.py` builds its own Namespace (`row_src` now read with a default).
- `server/tests/test_llmvhdl_server_gather.py` 3 passed; `test_llmvhdl_server_jcloop.py` +
  `test_run_prompt_jc.py` 35 passed; `make -C server test` 31 passed; `imglock-check` PASS;
  `check_kv_map.py` 41 rows 0 refused; `gen_mv4i_desc --selftest` PASS; `--selfcheck-split` OK.
- GHDL (snapshot `/mnt/storage/fk33_builds/scratch/embhbm/snap1`, one process at a time,
  `ulimit -s unlimited`): `tb_embed_gather_reloc` PASS checks=206 (9.8 s, 1.98 GB RSS), also
  through `sim/regress.sh --only tb_embed_gather_reloc` (PASS 1). Mutants: `offset` FAIL (3 rows
  wrong + 4 untagged beats), `swap` FAIL (4 rows wrong), `stride` (ROWB + 32 in an
  `embed_gather` copy) FAIL (24 rows wrong, 50 AXI3 burst violations, untagged beats).

## Hand-off: silicon steps (main session only; the web UI must be stopped)

Variables as in the runbook (`source /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/env.sh`:
`BC BMC BCW SOCK REPO QTK EMB`, `$HOME/jc_dies.json` on the BC-250). `W` is a new silicon dir,
e.g. `/mnt/storage/fk33_builds/embhbm_silicon_2026-12-02`. The bitstream is the one on the dies
(`jccard_swgw1`, HAS_GATHER true); no reload is needed. One die at a time, broker NOT running.

1. **Sync and stage** (WS).
   ```bash
   bash ~/GitHub/DevOps/bc250-sync-llama-vhdl.sh          # from the embhbm tree (>= 5b105e3c)
   P=/mnt/storage/fk33_builds/embhbm_progs_2026-12-02; MANE=/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc-emb/manifest.json
   mkdir -p $W && cp -a $P/card0 $W/card0 && cp -a /mnt/storage/fk33_builds/jc_ajob_progs_2026-11-20b/card1 $W/card1_progs
   ssh "$BC" 'bash -s' <<'EOF'
   set -euo pipefail
   S=~/jc_models/qwen38-27b-card0-b0-32-ownpc; D=~/jc_models/qwen38-27b-card0-b0-32-ownpc-emb
   mkdir -p $D && cd $D
   for f in $S/*; do n=$(basename $f); case $n in manifest.json*|*.log) ;; *) ln -sfn $f $n ;; esac; done
   EOF
   rsync -a /mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc-emb/{manifest.json,token_embd.gather_hdr.bin,emb_place.log} $BC:jc_models/qwen38-27b-card0-b0-32-ownpc-emb/
   ssh "$BC" 'test -e ~/jc_models/qwen38-27b-card0-b0-32-ownpc-emb/token_embd.weight.mv4i && echo TABLE_PRESENT'
   ```
   If `TABLE_PRESENT` is missing, `rsync -aL /mnt/storage/llama-models/qwen38-27b-mv4i/token_embd.weight.mv4i`
   into that directory (715 MB). `coe_load` refuses any file whose blake2b differs from the manifest.
2. **Side manifests on the BC-250** (paths there differ from the workstation's).
   ```bash
   rsync -a $W/card0/ $BC:$BCW/card0/
   ssh "$BC" "cd /home/orencollaco/GitHub/llama.vhdl && python3 tools/emb_gather_place.py side \
       ~/jc_models/qwen38-27b-card0-b0-32-ownpc-emb/manifest.json $BCW/card0/side_emb.json"
   ```
   Gate: `^EMBSIDE_OK .* 2 objects, 28 pieces`.
3. **Stop the broker, load and verify die A** (BC, BOARD).
   ```bash
   bash $REPO/hw/jc/host/jc_bc_lane.sh stop
   ssh "$BC" 'bash -s' <<EOF
   set -uo pipefail
   cd /home/orencollaco/GitHub/llama.vhdl
   M=\$HOME/jc_models/qwen38-27b-card0-b0-32-ownpc-emb/manifest.json
   for s in side_emb side; do
     python3 tools/jc/coe_load.py load $BCW/card0/\$s.json --bmc $BMC --chain AB --die A --dies \$HOME/jc_dies.json \
         --append --ckpt $BCW/ckpt/\${s}_A.json > $BCW/\${s}_load_A.log 2>&1
     python3 tools/jc/coe_load.py verify $BCW/card0/\$s.json --bmc $BMC --chain AB --die A --dies \$HOME/jc_dies.json \
         --ckpt $BCW/ckpt/\${s}_verify_A.json > $BCW/\${s}_verify_A.log 2>&1
     grep -hE '^(JCLOAD_|JCVERIFY_)' $BCW/\${s}_load_A.log $BCW/\${s}_verify_A.log
   done
   python3 tools/jc/coe_load.py verify \$M --bmc $BMC --chain AB --die A --dies \$HOME/jc_dies.json \
       --ckpt $BCW/ckpt/emb_full_verify_A.json > $BCW/emb_full_verify_A.log 2>&1
   grep -hE '^JCVERIFY_' $BCW/emb_full_verify_A.log
   EOF
   ```
   Gates: `side_emb` `^JCLOAD_DONE` and `^JCVERIFY_PASS 28 pieces, 0 bad` (715 MB at ~2.6 MB/s,
   about 5 minutes, ESTIMATE); `side` `^JCVERIFY_PASS 3 pieces, 0 bad` (the arena, the GDN zero and
   the NEW image record, kv_bytes_per_token 17408); full `^JCVERIFY_PASS 7198 pieces, 0 bad`
   (the old weight image intact under the new manifest plus the table). Die B is not touched.
4. **Broker with the new die-A manifest**: `JC_BC_MAN0='~/jc_models/qwen38-27b-card0-b0-32-ownpc-emb/manifest.json'`,
   `JC_BC_MAN1` unchanged; `jc_bc_lane.sh start`, `LANE_OK`, `FWD_OK` (runbook 3.4). Seam ID and
   CAPS on both dies (runbook 3.5); die A's tok_loop CAPS must show bit 16 (HAS_GATHER).
5. **Open and K1 on the host path** (WS). `RB` as in the a-job plan Step 6 but with
   `--manifest $MANE` and the program dirs `$W/card0` / `$W/card1_progs`:
   ```bash
   bash $REPO/hw/jc/host/jc_bc_lane.sh rezero > $W/rezero_k1.log 2>&1      # JC_BCW/card0/side_gdn.json is the new one
   $REPO/server/run_prompt --jc $SOCK --jc-die A --jc-die2 B "${RB[@]}" \
     --prompt /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/prompt_k1.txt --max-new 1 --stop -1 \
     --ids-out $W/k1.ids --dump-xout $W/xout_A_k1.txt --dump-xout2 $W/xout_B_k1.txt > $W/k1.out 2> $W/k1.err
   grep 'KV base programmed' $W/k1.err        # want K 0x1D4B18000 V 0x1DD318000 (was V 0x1E5B18000)
   tail -1 $W/k1.ids                          # want 8678
   cmp $W/xout_A_k1.txt /mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11/xout_A_k1.txt && \
   cmp $W/xout_B_k1.txt /mnt/storage/fk33_builds/jc27b_ownpc_2026-11-11/xout_B_k1.txt && echo K1_ANCHOR_OK
   ```
   A different V base with the same ids and X_OUT is the expected result (the KV moved, the values
   did not).
6. **K1 on the loop: host rows, then the gather** (WS; `--open-only` first as the a-job plan does).
   ```bash
   for src in host gather; do
     bash $REPO/hw/jc/host/jc_bc_lane.sh rezero > $W/rezero_$src.log 2>&1
     $REPO/server/run_prompt --jc $SOCK --jc-die A --jc-die2 B "${RB[@]}" --prompt /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/prompt_k1.txt \
       --max-new 1 --stop -1 --ids-out $W/open_$src.ids --open-only > /dev/null 2>&1
     X=(); [ $src = gather ] && X=(--row-src gather --emb-manifest $MANE)
     python3 $REPO/tools/jc/jc_loop.py --sock $SOCK --die A --die2 B --prompt /mnt/storage/fk33_builds/jc27b_silicon_2026-11-04/prompt_k1.txt \
       --max-new 1 --stop -1 --mv4i $EMB "${X[@]}" --ids-out $W/loop_$src.ids --resend-max 1000 \
       --dump-xout $W/loop_xA_$src.txt --dump-xout2 $W/loop_xB_$src.txt | tee $W/loop_$src.out
   done
   grep -E '^jc_loop: die A row source gather, EMB_BASE 0x10fca8000' $W/loop_gather.out
   cmp $W/loop_host.ids $W/loop_gather.ids && cmp $W/loop_xA_host.txt $W/loop_xA_gather.txt && \
   cmp $W/loop_xB_host.txt $W/loop_xB_gather.txt && echo GATHER_K1_SAME
   ```
   (`prompt_k1.txt` holds one id, 248045; `jc_loop.py` reads the same whitespace-separated ids.)
   Gates: both `^JCLOOP_DONE`, both last id 8678, `GATHER_K1_SAME`. A `GATHER_ERR` stop or a
   difference stops here: compare `token_embd.gather_hdr.bin` read back with
   `tools/jc/spot_check.tcl` at 0x10FCA8000 against the file.
7. **Context test, host rows vs the gather** (WS):
   ```bash
   export JC_MAN0=$MANE JC_RUN0=$W/card0 JC_RUN1=$W/card1_progs JC_LOOP=1 \
     JC_BC_MAN0='~/jc_models/qwen38-27b-card0-b0-32-ownpc-emb/manifest.json'   # the rezero restarts the broker with it
   JC_LOOP_ARGS="--resend-max 1000" hw/jc/host/jc_ctxtest.sh pair   $W/ctx_host/n500 500
   JC_LOOP_ARGS="--resend-max 1000 --row-src gather --emb-manifest $MANE" hw/jc/host/jc_ctxtest.sh pair   $W/ctx_gather/n500 500
   JC_LOOP_ARGS="--resend-max 1000 --row-src gather --emb-manifest $MANE" hw/jc/host/jc_ctxtest.sh single $W/ctx_gather_single/n500 500
   ```
   Gates: `^CTXTEST_PASS` on all three, and the generated ids of the gather runs identical to the
   host-row run's and to `jccard_swgw1`'s (`/mnt/storage/fk33_builds/jccard_swgw1/ctxtest/`). Record the per-token wall time of each
   (jc_loop's `timing` line over the run's wall clock) for the payoff figure.
8. **Only after 6 and 7 pass**: restart the web UI with `--jc-man0 $MANE --jc-run0 $W/card0
   --jc-loop-row-src gather --jc-emb-manifest $MANE` and measure decode tok/s against the ~3.2
   baseline (spec section 4 predicts ~4.6, DERIVED).

**Rollback**: load the old side image (`jc_ajob_progs_2026-11-20b`-era `side.json`, whose record
carries 34,816 B/token) and start the broker with the old `-ownpc` manifest. The table's bytes can
stay: in the old layout die A's KV ends at kv_base + 427.8 MB (V ordinals 0..7), below the
lowest KV-top page at kv_base + 502.8 MB, and the other 19 pages are in segments the old image
leaves empty. The image record makes a mismatched manifest a refusal at `pl_open`, not a wrong
token.
