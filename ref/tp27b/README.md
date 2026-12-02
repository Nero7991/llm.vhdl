# ref/tp27b: the two-die tensor-parallel reference (TP phase 0)

Spec: `docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md` (sections 3, 4, 8).
Decisions and corrections: `LEDGER.md`. No hardware, no Vivado.

| file | what it is |
|---|---|
| `tp_mv.c` | subsystem A, batched over positions, on a row list and a column-block list (a TP die's slice). `ref/matvec_int4.c`'s 7.4 arithmetic on the card's `.mv4i` bytes through its own accessors |
| `tp_res.c` | VEC_RES (`ref/seq_vec_res_vec.c`, unmodified recipe) and VEC_RES3 (`ref/seq_vec_res3_vec.c`) as library calls |
| `build.sh` | builds `libtp27b.so` (default `~/regress_scratch/tp0/`) |
| `selftest.py` | `tp_mv.c` against `mv4i_matvec` itself, bit for bit, row and column-block subsets, every tensor class; plus a one-LSB teeth check |
| `model.py` | the 27B forward, PP and TP (section 3 split, section 4 numerics), teacher-forced over whole sequences; the TP mutants |
| `run.py` | PP and any number of TP / mutant streams in one layer loop; the per-block compare (PERBLOCK_MAX 0.05); top-5, logit deltas, a constructed argmax tie |
| `llama_logits.py` | llama.cpp's logits from a `dump_llamacpp` capture (`result_output`, or `l_out-63` plus a float64 Q6_K LM head) |
| `gate.py` | the spec section 8 gate: vs llama.cpp and vs the card's ids, per 100-position window |
| `headmap_check.py` | the GDN value-head grouping, from the GGUF the packer loads, an independent export, llama.cpp's consumer code and the card's packed bytes |
| `mutants.sh` | all teeth: VEC_RES3, head-map and forward mutants |

## What the reference is and is not

- **Bit-exact**: every A job (checked by `selftest.py`), VEC_RES and VEC_RES3 (the C
  references themselves).
- **Not the card's fixed point**: norms, conv, delta rule, attention, SwiGLU are
  `ref/run9b.c`'s rung-3 model (double, re-packed by `reg_put`). The PP stream reproduces
  run9b's published 27B numbers against llama.cpp's `l_out` (2026-10-09 record: l_out-63 corr
  0.99665 / 0.98473 at positions 0 / 22; this code 0.99663 / 0.98472).
- TP and PP share everything except the split and the reduction, so their difference is the
  cost of the TP numerics; the distance of either to llama.cpp is mostly the INT4 weights.

## Run

```sh
bash ref/tp27b/build.sh
systemd-run --user --scope -p MemoryHigh=4G -p MemoryMax=5G python3 ref/tp27b/selftest.py
systemd-run --user --scope -p MemoryHigh=4G -p MemoryMax=5G python3 ref/tp27b/headmap_check.py
S=/mnt/storage/fk33_builds/scratch/tp0
systemd-run --user --scope -p MemoryHigh=4G -p MemoryMax=5G python3 ref/tp27b/run.py \
    --seq $S/seq_ctxin.txt --seq $S/seq_ctxout.txt --seq $S/seq_readme.txt --seq $S/seq_dcdc.txt \
    --streams pp,tp --out $S/gate4
python3 ref/tp27b/gate.py --run $S/gate4 --llama 3:$S/llama_dcdc.npz \
    --card 1:15:/mnt/storage/fk33_builds/jccard_swgw1/ctxtest/n500/output_r1.ids --card 0:499:$S/ctxin_card_id.txt
bash ref/tp27b/mutants.sh
```

MEASURED 2026-12-02: 1,524 positions x 2 streams, ~37 s per block at 10 threads, ~1.3 GB
RSS; 23 positions x 7 streams, 110 s.
