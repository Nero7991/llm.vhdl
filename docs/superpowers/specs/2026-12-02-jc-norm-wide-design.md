# The D-vec norm on the group ports on the JC card (lever after SwiGLU), 2026-12-02

Status: autonomous ruling (CLAUDE.md AUTONOMY, 2026-11-29), after a measured spike. No Fable consult
this time (the spike brief forbade subagents); the ruling and its reasons are in section 5.

## 0. Why

VEC_NORM is 14,188 cycles per call, 66 calls per token on die A and 63 on die B: 11.8% / 11.5% of
the token (MEASURED, `/mnt/storage/fk33_builds/breakdown_swgw_2026-12-02/runs/analysis.txt`,
jccard_swgw1). The pair runs at 7.95 tok/s (125e6 / (7,962,501 + 7,763,215), DERIVED from MEASURED
KCYC). The norm is the last D-vec op still on the one-element region port.

## 1. Measured in the spike (`hw/fk33/results/normw_spike_2026-12-02/notes.txt`)

**The cycle model, MEASURED at N = 64** (GHDL, `tb_llama_top_normhbm` from a frozen snapshot of
fc780146 with a passive probe process in `gvr`; the row still PASSes with its pinned landmarks, 18
norm ops, every one identical):

```
NORMPROBE N 64 L 4 rd_end 66 wbusy_fall 71 go 72 unit 102 wr 68 tk_to_dn 242
```

So, from the accept (`tk`) to `dn`:

    tk_to_dn = max(N + 2, F + N) + 1 + (3N/L + 54) + (N + 4)
               \_ S_RD ___/ \_gain_/  S_GO  \_ unit __/   \_ S_WR _/

where F is the HBM gain fetch's first-beat latency (7 in this bench's memory model). **The consult's
model missed one term: the gain fetch (`gwh`) drains its 256-bit beats ONE ELEMENT PER CYCLE into
`rmsnorm_bf_mem`'s `w` bank, so it is N cycles long too, and it, not S_RD, sets the first phase
whenever F > 2.** `S_GO` waits on `wbusy`.

**The unit at the 27B shape, MEASURED** (`tb_rmsnorm_bf_mem_vec`, N = 5120, bit-exact against
`ref/rmsnorm_bf_vec_n5120.c`, 204,840 checks): LANES 4 done latency 3,897 by the bench's counter
(3N/4 + 57; the in-adapter `r_go -> r_done` measure is 3 less, 3N/L + 54, as at N = 64). LANES 8:
1,978 by the same counter (3N/8 + 58, one more than at LANES 4: the max tree has one more level),
and bit-exact on the same 204,840 checks. So in the adapter the L 8 unit is 1,975.

**Closure against silicon (DERIVED, one fitted constant).** At N = 5120, L = 4 the model gives
tk_to_dn = 14,139 + F. Silicon is 14,188, so F plus the issue/ack overhead outside tk..dn is 49
cycles. That is ONE point fitted with ONE free constant: it is fitted, not tested. What does test
the structure: **VEC_NORM's spread on silicon is 14,186..14,217 while VEC_RES (1,316..1,317) and
VEC_SWG (8,746..8,747) have none.** The norm is the only D-vec op with an HBM read on it, and the
spread is visible only if that read is on the critical path, which is what the model says.

**Consequence.** Widening only the adapter (S_RD and S_WR on the group ports) saves N + 2 - (N/L + 2)
on S_WR alone, 3,840 cycles, because the gain fetch still takes 5,120 + F: 8.21 tok/s (DERIVED). The
brief's 8.5 tok/s needs the gain drain widened too, NORM_LANES elements per cycle into a wide `w`
bank port.

## 2. Design

All of it behind a new generic **`NORM_WIDE : boolean := false`** on `rtl/llama_top.vhd` (and so on
the generated `rtl/fk33_llama_top.vhd` via `tools/gen_cardtop.py`). With it false every file
elaborates textually what it did before (the SWG_WIDE rule).

1. **`rtl/rmsnorm_bf_mem.vhd`: a `WIDE_IO` generic (default false)**, swiglu_mem's shape exactly.
   Wide face: `x_gwe`, `x_gaddr` (clog2(N)), `x_gdata` (LANES*16); `w_gwe`, `w_gaddr`, `w_gdata`;
   `o_gdata` (LANES*16, the banks' registered douts concatenated). One beat writes one word into
   EVERY bank at `addr(LOG2N-1 downto LB)`: element `addr + k` is bank k by the existing layout.
   The narrow ports stay for WIDE_IO false. **The state machine, S_ACC's sum order, every rounding
   site and the `done` cycle do not change**; only the bank write enables/data and an output gather.
2. **`gvr.nproc` wide arms** (S_RD, S_WR), `gsr.sproc`'s wide arms copied: S_RD issues `nrr_en` /
   `nrr_addr = (k*NORM_LANES)/LANES` for k < N/NORM_LANES and writes `x_gdata` from `x_rdata`'s lanes
   `lane0 .. lane0+NORM_LANES-1` at k >= 2 (two-edge latency, as now). The `obs_norm` sum of squares
   adds NORM_LANES squares per beat (an exact integer sum, observation only). S_WR presents
   `o_ra = k*NORM_LANES`, and two edges later drives `nrw_we`, `nrw_addr`, `nrw_be` (NORM_LANES ones at
   lane0) and `nrw_data` on the group write port (`nrr_*` read, `nrw_*` write), declared at
   the architecture and tied off, as `swr_*` / `sw_*` are.
3. **`gvr.gwh` wide drain**: the holding register shifts NORM_LANES elements per cycle into
   `w_gwe/w_gaddr/w_gdata`; `hcnt` counts 16/NORM_LANES sub-beats; `wbusy` falls on the last group.
   Outstanding bursts `outst < 2` becomes a constant `NF_OUT` = 2 when NORM_WIDE is false (identical)
   and 4 when true, because at L = 8 a 16-beat burst drains in 32 core cycles, close to F.
4. **The group port muxes get a fourth client.** `wgmux`: `elsif NORM_WIDE and act_unit = U_V and
   act_vop = V_NORM` -> `nrw_*`, `wg_reg <= v_reg_d`. `rgmux`: same rule -> `nrr_*`. `cm_rega`
   already names `v_reg_a` outside A's arm, which is the norm's source. Region lock unchanged
   (`wr_region <= wg_reg`). `greq`: `n_sel`, `nrw_we` counted in `nw`, (b) for `nrw_we` and
   `nrr_en`, (c) port-carries-whoever-asked for both, and `vw_we` refused under `n_sel`.
5. **Pins** (out-of-range naturals, CHK_SWG_WIDE's idiom, written against the configuration ASKED
   for): NORM_WIDE requires NORM_REAL and NORM_HBM (the table loader `gwl` stays narrow; the card is
   NORM_HBM), `LANES mod NORM_LANES = 0`, `16 mod NORM_LANES = 0`, `SHAPE.hidden mod LANES = 0`.
6. **`sim/tb_llama_top.vhd`** gains `NORM_LANES` and `NORM_WIDE` pass-through generics (defaults 4,
   false).
7. **The JC card switch `JC_NORM_LEVERS=1`** (needs `JC_SWG_LEVERS=1`): `FK33_NORM_LEVERS=1` for
   `gen_fk33_card.py`, binding `NORM_WIDE=true`, `NORM_LANES=8` (section 5). Stamped only when set;
   levers-off outputs byte-identical (hash-pinned). `gen_pcieep.py` refuses it on the plain FK33
   path. `build_card.tcl` / `jccard_levers.tcl` check every `NORM_WIDE bound to` / `NORM_LANES bound
   to` occurrence and every `rmsnorm_bf_mem` elaboration (LANES, WIDE_IO), anchored on `] synthesizing
   module` (the 0c6646b6 trap). `run_card.sh` echoes and resumes it like JC_SWG_LEVERS.

## 3. Predicted (DERIVED from section 1, not measured)

With the drain widened and F unchanged (49 cycles of F plus overhead):

| configuration                         | VEC_NORM | saving/call | die A     | die B     | pair tok/s |
|---------------------------------------|---------:|------------:|----------:|----------:|-----------:|
| today (MEASURED)                      | 14,188   | 0           | 7,962,501 | 7,763,215 | 7.95       |
| adapter wide, gain narrow (rejected)  | 10,348   | 3,840       | 7,709,061 | 7,521,295 | 8.21       |
| NORM_WIDE, NORM_LANES 4               | 6,508    | 7,680       | 7,455,621 | 7,279,375 | 8.48       |
| NORM_WIDE, NORM_LANES 8               | 3,309    | 10,879      | 7,244,487 | 7,077,838 | 8.73       |

Die A has 66 norms, die B 63. Pair tok/s = 125e6 / (A + B).

## 4. Area and timing (ESTIMATE, from jccard_swgw1's reports)

- SLR1 on jccard_swgw1 (MEASURED, `utilization.rpt`): CLB 72.41%, LUT 39.79%, FF 19.13%, BRAM
  40.92%, DSP 11.69% (359). `gvr.u_rms` (LANES 4): 5,160 LUT, 2,423 FF, 12 RAMB36, 43 DSP (MEASURED,
  `utilization_hier.rpt`). `u_regmem` 1,718 LUT, 184 RAMB36.
- NORM_LANES 4 wide: DSP and BRAM unchanged; adapter + mux arm + wide drain about +0.5k to +1k LUT
  (ESTIMATE: a 64-bit lane select, a 128-bit write data/be arm in `wgmux`, an address arm in `rgmux`).
- NORM_LANES 8 wide: the unit's per-lane datapath doubles: about +40 DSP (43 -> ~83, ESTIMATE from
  40 DSP at LANES 4 in the 2026-09-19 OOC census) and +4k LUT (ESTIMATE; SwiGLU's L1 -> L8 was +63 DSP,
  +8.2k LUT for a wider datapath). BRAM: 24 banks of 640 x 16 fit RAMB18 each, about the same 12
  tile-equivalents as today's 12 RAMB36. SLR1 CLB 72.4% -> roughly 73.5%; SwiGLU's +8.2k LUT went in
  at 73.7% and routed.
- Timing: core is 125 MHz (8 ns). Intra-clock core WNS +0.166 ns, and the worst core paths are in C
  (`gcr.u_attn`), not the D-vec units (MEASURED, `timing_summary.rpt.gz`). The new paths are the
  region file's group address/data through one more mux arm, the same structure SWG_WIDE added
  without a core-clock regression (+0.028 -> +0.105 overall core on swgw1). Risk: low; only a routed
  build answers it. Fallback: NORM_LANES 4 (8.48 tok/s DERIVED).

## 5. Ruling

NORM_WIDE with the gain drain widened, NORM_LANES 8 on the card. The LANES 8 unit row at N = 5120 is
bit-exact (MEASURED, section 1), as the argument says it must be: S is an exact 64-bit integer sum and
max_raw a max, so lane grouping cannot change a value. The accumulation order inside the unit is not
touched by NORM_WIDE at all. Fallback NORM_LANES 4. Reasons:
+0.25 tok/s for ~40 DSP in an SLR with 2,700 free, and the SwiGLU at LANES 8 already routed there.
Widening only the adapter is rejected: it leaves half the saving behind the gain drain (section 1).

## 6. Verification

GHDL: the unit rows (WIDE_IO bit-exact with narrow and with the C, LANES 4 and 8, N = 5120, `done`
cycle unchanged); `tb_llama_top_normhbm` landmarks pinned with NORM_WIDE at LANES 4 and 8; a JC
combination row (NORM_HBM + SWG_WIDE L8 + A_DRAIN_WIDE + NORM_WIDE) pinned to the same row with
NORM_WIDE false; the probe-style cycle assertion that `wbusy` falls no later than S_RD's end + F;
`sim/mutate_norm_wide.sh` (mux selectors, greq teeth, lane0 offset, drain sub-beat count, NF_OUT,
be mask) with `_N` and `_G` controls, MUTANTS_OK. Levers-off byte identity on every generated file.
Card: JCCARD_DONE, all clocks >= 0, the NORM bind check OK. Silicon (main session only): K1 8678 with
x-outs byte-identical, ctxtest pair and single at 500, breakdown (VEC_NORM expected ~3.3k at L8, ~6.5k
at L4), pair tok/s within 1% of the section 3 row.

## 7. Risks and open

- F on silicon is not measured separately; it is inside the fitted 49. If the wide drain exposes
  bubbles (F > 32 cycles per burst at L 8 with only two outstanding), NF_OUT 4 covers it; the
  breakdown measures it.
- The bench's HBM model has F = 7; a row with a slower `bst` latency is needed so the drain's bubble
  case is exercised in GHDL, not first on silicon.
- Not pursued: prefetching the next norm's gain during the unit run (saves about F per call, ~6k
  cycles per token, 0.04%).

## 8. Measured during implementation (2026-12-02, appended; nothing above withdrawn)

- **Cycle model held at N = 64 in GHDL** (`NORMW_CYC`, `rtl/llama_top.vhd` `ncyc`): narrow 242 cycles
  accept-to-done, NORM_WIDE L4 146, L8 107, L8 with the bench's bst slave at a pipelined 40-cycle read
  latency 147 (drain 10 cycles from the first beat). Values unchanged on every row (landmarks pinned).
- **Unit area, OOC routed** (`hw/fk33/results/normw_spike_2026-12-02/ooc/`): LANES 8 WIDE_IO is +2,189 LUT,
  +1,828 FF, +24 DSP, 0 BRAM against LANES 4 narrow; section 4's ESTIMATE (+40 DSP, +4k LUT) was high.
  Routed fmax about 247 MHz against the card's 125 MHz core.
- **Section 2 item 7 correction**: the build-log check cannot read "every NORM_LANES bound to" line:
  attn_block binds its own NORM_LANES (1 on jccard_swgw1). It reads fk33_llama_top's own elaborations.
- **Open**: NF_OUT (section 2 item 3) has no bench that can see it: at the bench's hidden 64 a gain row
  is one 4-beat burst, so outstanding-burst depth never matters (mutant M13 survives every arm,
  including at bst latency 40). The silicon breakdown is its first real check.
