# vbuf became 98k flip-flops on the B-lanes branch, 2026-12-01 (Task 26)

## The question, verbatim

From the B-lanes final branch review (`.superpowers/sdd/2026-11-23-b-lanes-nwide/final-review.md`,
Important 1), as dispatched:

> vbuf in rtl/gdn_block.vhd (around lines 461, 888 and 1353) has become about 98k
> flip-flops instead of distributed RAM, on every top, including NB_ENG 1 and the FK33
> cards. Task 9 (commit 7687a408, "gdn_block with NB_ENG engines") turned it into an array
> of arrays, which Vivado no longer maps to LUTRAM. Evidence: the jccard_blanes2 netlist has
> vbuf_reg[0][251][5] flip-flops, and gdn_block holds 142,961 FF, against 34,252 FF before
> the branch (jcooc27_3_2026-10-09). [...] vbuf is also bclk's worst path on the card, at
> slack 0.000.
>
> Restore a LUTRAM-mapped vbuf. Values must be bit-exact. Cycle counts must not change.
> The fix must hold for NB_ENG 1 and NB_ENG 3, B_CLK_SPLIT true and false, and RECUR_LANES
> 4 and 16.

Branch `blanes`, worktree `~/GitHub/llama.vhdl-blanes`, base `9e1ed0f4`. Vivado 2023.2,
`xcvu35p-fsvh2104-2L-e`, GHDL 6 mcode. No hardware touched at any point.

## The answer, up front

**The array-of-arrays `vbank_t` signal is the cause, and one flat `vbuf_t` memory per bank
inside a for-generate restores distributed RAM at every shape tried.** MEASURED (validated
cell census, OOC `synth_design`): at the 27B levers shape (RECUR_LANES 16, NB_ENG 1)
gdn_block goes from **142,385 FF to 42,507 FF**, vbuf from **98,304 FDRE to 216 RAM64M8 + 24
RAM64X1D (1,776 LUTRAM, 0 FF)**; at the levers-off 27B shape 134,386 -> 34,405; at the 9B
FK33 shape 100,809 -> 34,212 (vbuf 65,536 FDRE -> 144 RAM64M8 + 16 RAM64X1D); at NB_ENG 3
vbuf is 216 RAM64M8 + 24 RAM64X1D. Every GHDL row asked for passes (25 rows), and every
one of those row logs is byte-identical to the unfixed tree's (simulation timestamps
included), so values and cycle counts are unchanged. Fix commit `89387539`.

## The procedure

1. **Read the three sites.** `vbuf` was `signal vbuf : vbank_t` with
   `type vbank_t is array (0 to NB_ENG-1) of vbuf_t`, written as
   `vbuf(obeat / NBV_E)(obeat mod NBV_E) <= co_data` in a clocked process and read as
   `vbuf(e)(vword)(lane)` inside the sequencer's clocked process. `ram_style =
   "distributed"` was on the outer signal. Before Task 9 it was one `vbuf_t` with the same
   write and read (2026-08-29 DISTRAM lever 2a, `docs/debugging/2026-08-29_distram-b-staging-buffers.md`).
2. **The fix** (`rtl/gdn_block.vhd`, not generated: line 2 is a description). Inside
   `gvbank : for e in 0 to NB_ENG-1 generate`, a local `signal vbuf : vbuf_t` with
   `ram_style "distributed"`, no reset; its own clocked write
   `if ... and obeat >= e*NBV_E and obeat < (e+1)*NBV_E then vbuf(obeat - e*NBV_E) <= co_data`
   (the union of the bank guards is the old `obeat < NBV`, and the address is the old
   `(obeat / NBV_E, obeat mod NBV_E)`); and a concurrent asynchronous read
   `vbrd(e) <= vbuf(vraddr)`. `vraddr` is a combinational `(st_rh_i*DIM + st_rc_i) /
   CONV_LANES`, clamped into the bank so the concurrent read is in range on cycles where no
   read is taken (st_rh_i spans VAL_HEADS, a bank holds G_ENG heads). The sequencer selects
   the lane out of `vbrd(e)` at the same point, in the same cycle, under the same enable as
   before, and an `assert vword = vraddr` there pins the clamp to the identity on every
   read cycle (synthesis ignores it). The read was already asynchronous LUTRAM feeding a
   register (`rp_cvj`, `rx_cvj(e)`), so no pipeline stage moves.
3. **Bit-exact and cycle-exact rows.** Two frozen snapshots, `git archive HEAD` (before)
   and `git archive $(git stash create)` (after, byte-identical to the commit, checked with
   `cmp`), each run through `sim/regress.sh --only <substr> --keep` with
   `REGRESS_SCRATCH=/mnt/storage/fk33_builds/scratch/blanes/t26_rs_*`. Each row's `log`
   was compared between the two trees with the snapshot path normalised
   (`t26_cmp.sh`): this controls for everything except the RTL edit, since both trees,
   harness and launch environment are otherwise identical, and a log carries every
   printed cycle count and the simulated end time.
4. **Teeth.** Two mutants of the fixed tree: m1 drops each bank's word 0
   (`obeat >= e*NBV_E` -> `>`), m2 makes engines 1.. read bank 0. Run on
   tb_gdn_block_vec_l16 (m1) and tb_gdn_block_vec_h3/_h3c (m2).
5. **Census.** One Vivado (`systemd-run --user`, MemoryHigh=24G, swap guard at 30 GB),
   `synth_design -mode out_of_context` of gdn_block with `hw/jc/card/b27_generics.tcl`'s
   SRCS, SHAPE and BLOCK lists (the ooc_b225 blk1 arm's generic set: gdn_block has no NWIDE
   or CLK_SPLIT generic, those live in gdn_state_store, so on1 = RECUR_LANES 16, NB_ENG 1),
   then for the 9B shape KEY_HEADS 16, VAL_HEADS 32, LAYERS 24. Census filter: leaf cells
   (`IS_PRIMITIVE && PRIMITIVE_LEVEL != MACRO`) grouped by REF_NAME, and macros
   (`PRIMITIVE_LEVEL == MACRO`) grouped by REF_NAME, each also restricted to
   `NAME =~ *vbuf_reg*`. Validation: the FD[RSCP]E leaf count against `CLB Registers`, and
   the macro LUT widths (RAM32M16 8, RAM64M8 8, RAM32M 4, RAM32X1D 2, RAM64X1D 2, RAM32X1S 1)
   against `LUT as Distributed RAM`. Script: `/mnt/storage/fk33_builds/t26_vbuf_census/census.tcl`.
6. **Routed OOC blk1 at 200 MHz** (5.000 ns, the levers card's bclk), ooc_b225.tcl's
   flow and directives verbatim with only the clock and the run list changed
   (`/mnt/storage/fk33_builds/t26_vbuf_route/ooc_b200_blk1.tcl`), then `report_timing`
   to and from the `*vbuf_reg*` cells on the routed checkpoint.

## The evidence

### Census (MEASURED, Vivado 2023.2 synth_design OOC, raw lines from census.log / census9b.log)

```
T26C before_on1 util CLB_Registers=142385 LUT_as_Distributed_RAM=8800
T26C before_on1 census FF_leaf=142385 RAM_leaf=17236
T26C before_on1 vbuf_leaf n=98304 FDRE=98304
T26C before_on1 vbuf_macro n=0
T26C before_on1 all_macro n=1364 DSP48E2=189 RAM32M=5 RAM32M16=1052 RAM32X1D=20 RAM32X1S=64 RAM64M8=32 RAM64X1D=2
T26C after_on1 util CLB_Registers=42507 LUT_as_Distributed_RAM=10576
T26C after_on1 census FF_leaf=42507 RAM_leaf=19012
T26C after_on1 vbuf_leaf n=1862 LUT3=60 LUT5=1 LUT6=25 RAMD64E=1776
T26C after_on1 vbuf_macro n=240 RAM64M8=216 RAM64X1D=24
T26C after_on1 all_macro n=1604 DSP48E2=189 RAM32M=5 RAM32M16=1052 RAM32X1D=20 RAM32X1S=64 RAM64M8=248 RAM64X1D=26
T26C before_off util CLB_Registers=134386 LUT_as_Distributed_RAM=8800
T26C before_off vbuf_leaf n=98304 FDRE=98304
T26C after_off util CLB_Registers=34405 LUT_as_Distributed_RAM=10576
T26C after_off vbuf_macro n=240 RAM64M8=216 RAM64X1D=24
T26C after_on3 util CLB_Registers=75668 LUT_as_Distributed_RAM=17880
T26C after_on3 vbuf_leaf n=1874 LUT3=73 LUT6=25 RAMD64E=1776
T26C after_on3 vbuf_macro n=240 RAM64M8=216 RAM64X1D=24
T26C after_on3 all_macro n=2612 DSP48E2=319 RAM32M=11 RAM32M16=1932 RAM32X1D=44 RAM64M8=280 RAM64X1D=26
T26C before_9b util CLB_Registers=100809 LUT_as_Distributed_RAM=8678
T26C before_9b vbuf_leaf n=65536 FDRE=65536
T26C before_9b all_macro n=1272 DSP48E2=141 RAM32M=5 RAM32M16=1052 RAM32X1D=20 RAM32X1S=32 RAM64M8=21 RAM64X1D=1
T26C after_9b util CLB_Registers=34212 LUT_as_Distributed_RAM=9862
T26C after_9b vbuf_leaf n=1202 LUT4=1 LUT5=16 LUT6=1 RAMD64E=1184
T26C after_9b vbuf_macro n=160 RAM64M8=144 RAM64X1D=16
T26C after_9b all_macro n=1432 DSP48E2=141 RAM32M=5 RAM32M16=1052 RAM32X1D=20 RAM32X1S=32 RAM64M8=165 RAM64X1D=17
```

Validation, every run: `FF_leaf == CLB_Registers` (MATCH printed by the script).
`LUT as Distributed RAM` from the macro widths (DERIVED):

| run | macro sum | util row |
|---|---|---|
| before_on1 / before_off | 1052x8 + 5x4 + 20x2 + 64x1 + 32x8 + 2x2 = 8,800 | 8,800 |
| after_on1 / after_off | 8,800 + 216x8 + 24x2 = 10,576 | 10,576 |
| after_on3 | 1932x8 + 11x4 + 44x2 + 280x8 + 26x2 = 17,880 | 17,880 |
| before_9b | 1052x8 + 5x4 + 20x2 + 32x1 + 21x8 + 1x2 = 8,678 | 8,678 |
| after_9b | 8,678 + 144x8 + 16x2 = 9,862 | 9,862 |

vbuf bits (DERIVED): 27B is 1,536 words x 64 bits; as LUTRAM, 24 depth blocks of 64 words,
each 9 RAM64M8 (63 bits) + 1 RAM64X1D (1 bit) = 216 + 24, 1,776 LUT sites = the 1,776
RAMD64E leaves. At NB_ENG 3 it is 3 banks x 8 depth blocks, the same 216 + 24. At 9B,
1,024 words = 16 blocks, 144 + 16.

### Hierarchical utilization (MEASURED, report_utilization -hierarchical, synthesized)

| run | gdn_block FF | (gdn_block) self FF | u_silu_conv FF | gdn_block LUT | LUTRAM |
|---|---|---|---|---|---|
| before_on1 | 142,385 | 105,295 | 1,986 | 91,464 | 8,800 |
| after_on1 | 42,507 | 6,952 | 450 | 66,093 | 10,576 |
| before_off | 134,386 | 105,169 | 1,986 | 83,931 | 8,800 |
| after_off | 34,405 | 6,724 | 450 | 58,336 | 10,576 |
| before_9b | 100,809 | 72,353 | 1,474 | 73,635 | 8,678 |
| after_9b | 34,212 | 6,778 | 450 | 56,853 | 9,862 |
| after_on3 | 75,668 | 7,562 | 450 | 104,597 | 17,880 |

The FF drop is vbuf plus a second, smaller term: u_silu_conv loses exactly 1,536 FF at 27B
and 1,024 at 9B, i.e. 64 bits x the number of 64-word depth blocks (24, 16). DERIVED
attribution, from the exact match at two shapes: synthesis replicated silu's 64-bit output
register (`co_data`) to drive the FF array's fanout, and the replicas go with the FFs.
The levers-off 27B total, 34,405, is within 0.5% of the pre-branch 34,252 the review quoted
(that figure is a routed number in a different context, so the agreement is indicative,
not a comparison).

### GHDL rows (MEASURED, GHDL 6 mcode, `--only` substrings, after snapshot)

```
tb_gdn_block          OVERALL PASS 6  FAIL 0   (tb_gdn_block, _vec, _vec_d128, _vec_h3, _vec_h3c, _vec_l16)
tb_gdn_y_emit         OVERALL PASS 2  FAIL 0   (tb_gdn_y_emit, _hperm)
tb_bmover_phases_27b  OVERALL PASS 7  FAIL 0   (27b, _ctl, _h3, _waw, _x, _xdrift, _xr2)
tb_llama_top_b        OVERALL PASS 10 FAIL 0   (bconst, bconst_normhbm, bh2, bsplit, bsplit_c100,
                                                bsplit_r200, bsplit_rst, bsplit_seq, bstate, bstate_seq)
```

Before vs after, same harness, logs compared with the snapshot path normalised:

```
T26CMP sim_tb_gdn_block IDENTICAL lines=1655
T26CMP sim_tb_gdn_block_vec IDENTICAL lines=2054 cycles=2268 cycles=2268
T26CMP sim_tb_gdn_block_vec_d128 IDENTICAL lines=3446 cycles=19464 cycles=19464
T26CMP sim_tb_gdn_block_vec_h3 IDENTICAL lines=3446 cycles=6302 cycles=6302
T26CMP sim_tb_gdn_block_vec_h3c IDENTICAL lines=3446 cycles=9808 cycles=9808
T26CMP sim_tb_gdn_block_vec_l16 IDENTICAL lines=3446 cycles=7058 cycles=7058
T26CMP sim_tb_gdn_y_emit IDENTICAL lines=11
T26CMP sim_tb_gdn_y_emit_hperm IDENTICAL lines=3
T26CMP sim_tb_bmover_phases_27b IDENTICAL lines=28 cycles=168074
T26CMP sim_tb_bmover_phases_27b_ctl IDENTICAL lines=27 cycles=416061
T26CMP sim_tb_bmover_phases_27b_h3 IDENTICAL lines=28 cycles=168074
T26CMP sim_tb_bmover_phases_27b_waw IDENTICAL lines=28 cycles=276061
T26CMP sim_tb_bmover_phases_27b_x IDENTICAL lines=46 ... cycles=250698
T26CMP sim_tb_bmover_phases_27b_xdrift IDENTICAL lines=43 ... cycles=250738
T26CMP sim_tb_bmover_phases_27b_xr2 IDENTICAL lines=46 ... cycles=274224
T26CMP sim_tb_llama_top_bconst IDENTICAL lines=92531
T26CMP sim_tb_llama_top_bconst_normhbm IDENTICAL lines=92676
T26CMP sim_tb_llama_top_bh2 IDENTICAL lines=92676
T26CMP sim_tb_llama_top_bsplit IDENTICAL lines=144083
T26CMP sim_tb_llama_top_bsplit_c100 IDENTICAL lines=177578
T26CMP sim_tb_llama_top_bsplit_r200 IDENTICAL lines=128771
T26CMP sim_tb_llama_top_bsplit_rst IDENTICAL lines=144194
T26CMP sim_tb_llama_top_bsplit_seq IDENTICAL lines=144194
T26CMP sim_tb_llama_top_bstate IDENTICAL lines=81032
T26CMP sim_tb_llama_top_bstate_seq IDENTICAL lines=85368
```

All 25 rows' logs are identical between the trees, so no printed value, cycle count or
simulated end time moved.

### The 27B block run at the levers card's clocks (MEASURED, `sim/bphase27x.sh`, after snapshot)

The 27B L16 NB_ENG 1 block is not a gate row (about 3 hours of GHDL). It was run once on
the fixed tree and its whole output compared with the committed pre-fix record
`hw/jc/card/results/blanes_bench_x_2026-11-30/bphase27x.txt`:

```
BPHASE_BLOCK_VALUES lanes=16 engines=1 PASS cycles=73158
BPHASE_RUN_BCLK X1_lat0ns 73158      BPHASE_TOTAL_NS X1_lat0ns 658645
BPHASE_RUN_BCLK X1_lat320ns 73158    BPHASE_TOTAL_NS X1_lat320ns 677065
BPHASE_RUN_BCLK X1_lat640ns 73158    BPHASE_TOTAL_NS X1_lat640ns 802510
diff (all 38 lines but BPHASE_DONE) against the 2026-11-30 record: identical
```

The 27B block is bit-exact against `ref/gdn_block_vec.c` and its run is 73,158 bclk cycles,
unchanged.

B_CLK_SPLIT true is covered by the tb_llama_top_bsplit* rows, false by bconst/bh2/bstate;
RECUR_LANES 4 by tb_gdn_block_vec / the llama_top rows, 16 by _l16/_h3/_h3c; NB_ENG 3 by
_h3 and bmover_phases_27b_h3.

### Mutants (teeth)

```
m1 (bank word 0 never written)     tb_gdn_block_vec_l16  FAIL  "FIRST y MISMATCH at token 0 ..."
m2 (engines 1.. read bank 0)       tb_gdn_block_vec_h3   FAIL  "FIRST y MISMATCH at token 0 ..."
                                   tb_gdn_block_vec_h3c  PASS  (NB_ENG 1: the arm that cannot differ)
m3 (vraddr forced to 0)            tb_gdn_block_vec_l16  FAIL  "(assertion failure): gdn_block: vbuf read
                                                               word outside its bank" @1338500ps
```

m3 is the assert's attribution check: it fails on the new assert, at the first read whose
word is not 0, before any y comparison.

### Routed OOC blk1 at 200 MHz (MEASURED, one run, a bound not a comparison)

```
OOCB_ROUTE blk1 routing_errors 0
OOCB_WNS blk1 on1 200mhz 0.250          WHS 0.003, 0 failing endpoints of 191,533
worst path: u_silu_conv/o_data_reg[57]/C -> gkbuf[8].kbuf_reg[8][11]_0_15_56_63/RAMA_D1/I
T26P worst_to_vbuf   slack 1.635 from ph_reg[1]/C to gvbank[0].vbuf_reg_1472_1535_49_55/RAMA/WE
T26P worst_from_vbuf slack 2.870 from gvbank[0].vbuf_reg_640_703_49_55/RAMB/CLK to rp_cvj_reg[2]/D
routed: CLB Registers 42,533, LUT as Distributed RAM 10,524
PEAK cgroup memory.current 16.5 GB, swap 0
```

vbuf is no longer blk1's worst path: its worst endpoint has 1.635 ns of slack at 5.0 ns.
The block's worst path is now silu -> kbuf (also LUTRAM). No routed before-fix run at 200
MHz exists, so this says nothing about how much the fix moved WNS; the card's bclk 0.000
is a full-card number in a different context.

## Measured and REJECTED, do not retry

- **Keeping the array-of-arrays and only moving the `ram_style` attribute.** Not run as a
  separate arm, but the before census already had `ram_style "distributed"` on the outer
  `vbank_t` signal and got 98,304 FDRE with no message saying it was ignored. The attribute
  on a 2-D array signal is a request Vivado silently declines; do not expect it to bite.
- **NB_ENG 1 as a special case is not the cause's boundary.** The FF form appears at NB_ENG
  1 (before_on1, before_off, before_9b), where the outer index is always 0. A constant outer
  index does not rescue the inference; the type shape does.

## Traps hit

- **`sim/regress.sh` defaults to `JOBS=2`.** Two lanes (before and after) launched together
  ran four GHDL processes, over the two-process limit for this task. The before lane of
  tb_llama_top_b was stopped by PID (cwd under `t26_snap_before`) and rerun later at
  `--jobs 1`. Pass `--jobs 1` whenever two regress invocations share a budget.
- **Five synths in one Vivado process accumulate.** The census unit's cgroup peaked at
  17.3 GB `memory.current` with 9.8 GB of swap, though each `synth_design` reported a
  ~5.3 GB peak. For a long serial census, one process per run (or `close_project` plus a
  fresh process) is the safer shape.
- **The leaf RAM count does not anchor `LUT as Distributed RAM`.** RAM32M16 has 16 leaf
  children (RAMD32/RAMS32) in 8 LUT sites, so the script's `RAM_leaf` vs util row printed
  MISMATCH on every run. The macro-width sum anchors it to the digit (table above).
- **h3c is a NB_ENG 1 row.** Its PASS under m2 is expected, not a surviving mutant.

## Open, not yet answered

- The bclk margin on the CARD after this fix: only a card build answers it; the OOC +0.250
  at 200 MHz is a bound on the block alone.
- The FK33 9B census used the VU35P part (the JC part), not the FK33's VU33P. Same family
  and primitives; not run on xcvu33p.
- No before-fix census at NB_ENG 3 was run (the after-fix one shows LUTRAM, which is the
  claim; the before form is inferred from the NB_ENG 1 runs).
