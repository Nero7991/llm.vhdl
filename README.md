# llm.vhdl

LLM inference written in VHDL and run entirely in FPGA fabric: Qwen3.5-9B on the
SQRL FK33 (one `xcvu33p`, 8 GiB HBM) and Qwen3.8-27B on the SQRL Jungle Cat (two
`xcvu35p` dies, 8 GiB HBM each). INT4 weights live in HBM; the matvec engine, Gated
DeltaNet, gated attention, norms, SwiGLU, sampler and token sequencer are all RTL.
Outputs are checked against llama.cpp and a bit-accurate C model
([tools/ref9b/README.md](tools/ref9b/README.md)).

## Status

The 27B runs on both Jungle Cat dies as two-way tensor parallel (`jccard_x2b`,
2026-12-10); its 500-token context test gives the same token ids as every earlier
build. The 9B runs on the FK33 (one card, or split across two). The die-to-die link's
millisecond-scale receive outages are fixed; throughput is fabric-bound again.

## Highlights

Labels follow the records: MEASURED on silicon, DERIVED from measured cycle counts,
ESTIMATE where stated.

- **27B, tensor parallel on two dies:** 20.10 tok/s at position 1 and 16.87 tok/s at
  position 500 (three sweeps: 16.87 / 16.66 / 16.64), DERIVED from per-die cycles
  measured on silicon at the 125 MHz core. 2.1x the pipeline-parallel N2 build at the
  same position (7.99 tok/s). Tensor-parallel builds at position 500:

  | build | date | tok/s | what changed |
  |---|---|---|---|
  | `jccard_tp3h` | 2026-12-08 | 14.03 | first two-die tensor-parallel image |
  | `jccard_clev1` | 2026-12-09 | 15.59 | attention per-position cost |
  | `jccard_x2b` | 2026-12-10 | 16.87 | input copy, A descriptor prefetch, link RX recovery 1.3 ms to 68 us |

  [tp1-ledger.md](tp1-ledger.md),
  [link record](docs/debugging/2026-12-10_tp-rx-reinit.md),
  [results](hw/jc/card/results/jccard_x2b_2026-12-10/).
- **27B, pipeline parallel, pair tok/s DERIVED, one build at a time:**

  | build | date | tok/s | record |
  |---|---|---|---|
  | own-PC HBM layout | 2026-11-11 | 1.91 | [debugging](docs/debugging/2026-11-11_jc-a-hbm-lateral-switch.md) |
  | A at 450 MHz | 2026-11-15 | 2.74 | [debugging](docs/debugging/2026-11-15_a450-silicon.md) |
  | A job overhead | 2026-11-20 | 3.33 | [debugging](docs/debugging/2026-11-20_jc-a-job-overhead-silicon.md) |
  | B at 16 lanes | 2026-12-01 | 6.03 | [debugging](docs/debugging/2026-12-01_jc-b-lanes-nwide-silicon.md) |
  | SwiGLU wide | 2026-12-02 | 7.95 | [debugging](docs/debugging/2026-12-02_jc-swiglu-wide-silicon.md) |
  | RMSNorm wide | 2026-12-02 | 8.73 | [debugging](docs/debugging/2026-12-02_jc-norm-wide-silicon.md) |
  | N1: B and C adapters wide | 2026-12-03 | 9.64 | [debugging](docs/debugging/2026-12-03_jc-n1-levers-silicon.md) |
  | N2: B background movers | 2026-12-03 | 11.08 | [debugging](docs/debugging/2026-12-03_jc-n2-b-movers-silicon.md) |

  Web UI on N2, end to end: 9.25 tok/s MEASURED.
- **9B on one FK33:** 2.46 tok/s MEASURED (lane-striped HBM image, 2026-09-20,
  [results](hw/fk33/results/card_kvreg_2026-09-20/)).
- **Host path without PCIe:** the Jungle Cat is programmed and its HBM loaded over
  Ethernet through the board's JTAG bridge, CRC-verified per die
  ([board guide](docs/boards/jungle-cat/README.md)).

## Next steps

1. **Attribute x2's gain** between its three changes; the input-copy program is a
   run-time switch, so it is separable on the same bitstream (on silicon now).
2. **Link:** recovery is fast now, but the lanes still fall at the same rate; the shared
   analog source (fabric clock or GT supply) is open, as is one ~11 ms startup stall
   ([record](docs/debugging/2026-12-10_tp-rx-reinit.md)).
3. **Remaining per-token cost:** attention grows about 2.4k cycles per position; the
   fixed cost is about 6.2M cycles per token at position 1.
4. **Deployment goal:** the 27B on four VU35P dies, four-way tensor parallel at a
   200 MHz target, ESTIMATE about 25 tok/s
   ([estimate](docs/2026-09-24_jungle-cat-performance-estimate.md)).

## More detail

- Architecture, RTL file map and FK33 deployment: [docs/OVERVIEW.md](docs/OVERVIEW.md)
- Live work board: [docs/WORKLOG.md](docs/WORKLOG.md)
- Tensor-parallel design: [docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md](docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md)
- Debugging records, one per root-caused issue: [docs/debugging/](docs/debugging/)
- Card build results and silicon logs: [hw/jc/card/results/](hw/jc/card/results/), [hw/fk33/results/](hw/fk33/results/)

## License

MIT ([LICENSE](LICENSE)). Third-party components are listed in [NOTICE](NOTICE); the
web UI in `ui/` derives from the llama.cpp web UI (MIT, `ui/LICENSE.llama.cpp`).
