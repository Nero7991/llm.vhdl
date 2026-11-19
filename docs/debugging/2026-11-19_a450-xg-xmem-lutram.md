# a450 gate with the x group port: xmem becomes LUTRAM, 512 unlisted CDC crossings

## Question (2026-11-19)

Task 9 T2 of plan 2026-11-17-a-job-overhead: the a450 gate design (`hw/jc/a450/run_a450.sh`,
real HBM IP, pblocks, explore directives) on ajob `02ddcc4d`, with the stub loading x through
the tiled array's group port (F3, `A_X_WIDE`). Root `/mnt/storage/fk33_builds/a450_xg_r1`.
Symptom:

    A450RUN_FAIL 1 post-route check(s) failed, WNS_ACLK 0.003: A450HBM_CHECK_FAIL report_cdc: 512 crossing(s) not on the allowed list
    A450HBM_WNS_ACLK 0.003 LEVELS 4 START .../fast/dist/b_reg[1]_rep/C END .../xmem/rw_reg[12]/D
    A450HBM_WNS_CORE 0.914
    A450HBM_WHS 0.006

## Answer

The group write added to `rtl/act_mem_dp.vhd` (commit 92064f07, plan Task 3) is a second
write address and lane-enable pattern in the same process. Vivado cannot map it to a block
RAM write port: `[Synth 8-6849] Infeasible attribute ram_style = "block" set for RAM
"xmem/mem_reg", trying to implement using LUTRAM`. A's x memory (1K x 512) became 1998
RAM64M8 (7448 LUTs, 6424 of them LUTRAM) instead of 16 RAMB36. A LUTRAM's write clock (clk)
to `rw_reg` on aclk_a is a register-level crossing that report_cdc lists as CDC-1 "unknown
CDC circuitry", 512 rows (one per read bit). The dual-clock BRAM it replaced is a primitive
crossing report_cdc does not list. Timing met; the gate fails on the crossing list, correctly.

## Procedure

1. `A450HBM_CDC_UNLISTED` lines in build.log: all 512 are `xmem/mem_reg_r3_*/RAM?/CLK ->
   xmem/rw_reg[*]/D`.
2. The previous gate run without the group port (`a450_hbm_fix_r1`, 8bf64dfa): `grep -c xmem
   proj/cdc.rpt` = 0. So the crossing is new with this change, not an old allowed-list gap.
3. Synthesis logs of both runs (`a450_top_0.vds`): fix_r1 maps xmem to block RAM
   (`544 x 512 ... Port A and B`, 16 BRAM); xg_r1 warns Synth 8-6849 and maps it to
   `1 K x 512 RAM64M8 x 1998`.
4. `util_routed_hier.rpt`, xmem row: fix_r1 16 BRAM, 0 LUT; xg_r1 7448 LUT, 6424 LUTRAM,
   512 FF, 0 BRAM.

## Evidence

    a450_xg_r1/.../a450_top_0.vds:1743: WARNING: [Synth 8-6849] Infeasible attribute ram_style = "block" set for RAM "xmem/mem_reg",trying to implement using LUTRAM
    a450_xg_r1/.../a450_top_0.vds:1971: |xmem | mem_reg | Implied | 1 K x 512 | RAM64M8 x 1998 |
    a450_hbm_fix_r1/.../a450_top_0.vds:1838: |xmem | mem_reg | 544 x 512(WRITE_FIRST) | W | | 544 x 512(WRITE_FIRST) | | R | Port A and B | 0 | 16 |
    util_routed_hier xmem: fix_r1 LUT 0 BRAM 16 ; xg_r1 LUT 7448 LUTRAM 6424 FF 512 BRAM 0

Memory, MEASURED by the run's cgroup sampler: memory.peak 19.42 GB, swap peak 0.80 GB,
system MemAvailable minimum 2.29 GB. Runtime 1 h 02 min.

## Measured and REJECTED (do not retry)

- "Add xmem's crossing to the allowed list": rejected. The CDC report is right; the
  underlying defect is the lost BRAM (7.4k LUTs on a die that is already full, and an async
  LUTRAM read across clocks). Fix the inference, not the list.

## Measurement traps hit

- The dispatcher budgeted this run at "about 12.3 GB" from Vivado's own `Memory (MB): peak`
  lines in earlier a450 logs. That figure is one process's peak; the run's cgroup peaked at
  19.42 GB and left 2.29 GB available. Budget a450 gate runs at about 20 GB.

## Open

- Whether the card's xmem (fk33 engine, A_X_WIDE true) shows the same Synth 8-6849: expected
  yes (same entity), unmeasured until a card synthesis.
- a_io_ooc's T1 rating (6cb8882b) did not include act_mem_dp's group write in a 2-clock
  context; its BRAM count is region_mem's.

## Fix (2026-11-19, Task 9)

`rtl/act_mem_dp.vhd`'s write process is now one write port in the shape of UG901's byte-wide
write enable template: a single word address (the group's word when gwe, the element's word
otherwise), a BLK-bit lane enable vector, and a BLK*W data word (gdata replicated across the
GPB groups of the word, or wdata replicated across all lanes), all formed in the same cycle,
then one per-lane write loop. 16-bit lane columns infer directly; no byte expansion was
needed. No register stage was added: a write presented on edge k is in mem after edge k, as
before. Entity, generics, ports, the both-writes assert and the read process are unchanged.

Synthesis only, out of context, xcvu35p-fsvh2104-2L-e, Vivado 2023.2, generics ELEMS 17408,
BLK 32, W 16, GL 8 (the a450 top's mv4i_tiled and the card's fk33_engine bind the same
values into mv4i_tcore's xmem). "a450" is act_mem_dp itself with wclk and rclk as two ports;
"card" is a wrapper tying rclk to wclk (A_CLK_SPLIT false). Scripts and outputs:
`/mnt/storage/fk33_builds/scratch/ajo/amdp_bram/`. MEASURED (vivado.log, util.rpt, and a
census by exact REF_NAME, anchored: before 1971 RAM64M8 x 8 + 27 RAM64X1D x 2 = 15822 =
`LUT as Distributed RAM`, exact):

| Config | Tree | Synth 8-6849 | RAMB36E2 | RAMB18E2 | RAM64M8 | RAM64X1D | LUT as Memory | CLB LUTs | FDRE |
|---|---|---|---|---|---|---|---|---|---|
| a450 | before (02ddcc4d) | 8 | 0 | 0 | 1971 | 27 | 15822 | 22082 | 512 |
| a450 | after | 0 | 16 | 0 | 0 | 0 | 0 | 107 | 0 |
| card | before (02ddcc4d) | 8 | 0 | 0 | 1971 | 27 | 15822 | 22082 | 512 |
| card | after | 0 | 16 | 0 | 0 | 0 | 0 | 107 | 0 |

After, both configs' Block RAM final mapping report reads `mem_reg | 544 x 512 ... | Port A
and B | 0 | 16`, the same 16 RAMB36 as the gate run before the group port (fix_r1). The 512
FDRE before are `rw`; after, the read register is the BRAM's own output latch, as in fix_r1.
Memory: each run's scope peaked at 3.4 to 3.9 GB under MemoryHigh=6G, no swap.

The before numbers here are synthesis counts (15822 LUTRAM sites); the gate run's 6424
LUTRAM / 7448 LUT is the routed hierarchy after opt. Do not compare the two.

Values, MEASURED (GHDL rows, scratch `/mnt/storage/fk33_builds/scratch/ajo/amdp_gate/`, each
`--only` run alone): tb_a_io PASS 1; tb_mv_dist PASS 1; engxg PASS 1; tb_mv4i_desc_image
PASS 1; tb_fk33_cardtop_adesc PASS 1; tb_mv4i_tiled (with _hbmnr, _hbmrst) PASS 3;
tb_matvec_fk33_desc_tiled_xg PASS 1 in 2850 s (`XG load: 683 group writes, 4096 lanes enabled,
1368 lanes disabled`, then `subsystem A is bit-exact with ref/matvec_int4.c`).

Teeth: Task 7's gbe-ignore mutant rebuilt in the new code (`lwe(j) := gbe(j mod GL)` ->
`lwe(j) := '1'`, in a tracked-file copy of the tree) against tb_matvec_fk33_desc_tiled_xg:
`SEQUENCE job 0: 100 of 100 elements differ from ref/matvec_int4.c` (KILLED, the same message
as Task 7; run stopped after job 0).

Full gate at `--jobs 1` on caa31425 (scratch `.../amdp_gate/full`), MEASURED: `OVERALL PASS 204
FAIL 2 NOVERDICT 0 TIMEOUT 0 BUILD-ERROR 0 NOCHECK 4 SKIPPED 6`. The two reds:
- `sim:pcieep`: STALE build_fk33_pcieep.tcl, every differing line a path
  (`/home/orencollaco/GitHub/llama.vhdl` vs this worktree). Worktree path, not this change.
- `sim:ratestale`: `fresh 110 stale 30 unrated 52`. At 02ddcc4d (a `git archive` of it,
  same command) it is `fresh 112 stale 28 unrated 52`. The two new stale rows are
  `vu35p_jc_2l85 a_io_off` and `a_io_on`: a_io_ooc instantiates act_mem_dp, so this change
  invalidates T1's a_io rating. It needs a re-rate (Vivado, not done here).

Open: the write-side mux (2:1 address and data, lane decode) is not timed here (OOC ports
unconstrained, and only a routed WNS is a result). It is the logic the LUTRAM version already
had in front of its write port, which met clk_core in a450_xg_r1 (WNS_CORE 0.914), but the
BRAM's write setup differs from a LUTRAM's; confirm on the next a450 gate run.
