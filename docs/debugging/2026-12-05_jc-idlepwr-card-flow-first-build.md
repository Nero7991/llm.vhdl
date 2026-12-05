# JC idle-power card flow: four refusals on the first full card build (2026-12-05)

## The question

2026-12-05, workstation Vivado 2023.2, part xcvu35p-fsvh2104-2L-e. The first full card build with
the idle-power clock gate (n2a levers plus `JC_TOK_CONT=1 JC_SYSMON=1 JC_IDLE_PWR=1 JC_GT_PD=1
JC_HBM_SR=1`, `run_card.sh --clk-mhz 125 --impl explore --overconstrain-ns 2.15 --b-place slr0`)
refused four times in a row, each 29 to 35 minutes in, before placement:

| root | head | refusal |
|---|---|---|
| jccard_ip1 | 222d8df5 | `idle power monitor census: 28 monitor input(s) refused` (mon_e00..e26_rready, mon_a_bready: POWER) |
| jccard_ip2 | 66ea6424 | `link cdc audit: 1 unexpected crossing(s)` (`u_bd/jcc_i/pwr/inst/ctl/sg_reg[0]`) |
| jccard_ip3 | 96714eb8 | `A450CDC FAIL: rst source u_bd/jcc_i/core_reset/U0/ACTIVE_LOW_PR_OUT_DFF[0].FDRE_PER_N is not clocked by clk_out4_jcc_clk_wiz_0_0` |
| jccard_ip4 | 1a57ae37 | `ERROR: [Constraints 18-540] set_max_delay -datapath_only requires -from to be non-empty.` |

jccard_ip5 (495931f4) passed all four steps (`JCCARD_IDLEPWR_CONSTRAINED pairs=3 ce=single_cycle
sync_endpoints=38 bound=2.5`).

## The answer

One cause for all four: the idle-power flow's card-level checks and constraints had only ever run
under tclsh stubs and in small Vivado probe designs, never through a full card's post-synthesis
constraint stage. Each refusal was a check or constraint meeting the real card for the first
time. None was a design defect in the gated card: three were checks too narrow for a correct
netlist, one was an invalid Tcl constraint.

## The procedure (in order)

1. ip1: read the census line, then traced each refused pin through the RTL to its driver.
   `mon_eNN_rready` -> fk33_engine `m_rready` -> matvec_int4_desc_axi -> mv4i_tiled ->
   mv4i_tcore -> mv_afast -> mv_tile -> mv_rdport: `rready <= '1'` (rtl/mv_rdport.vhd:125; the
   FIFO credit is taken at AR issue, so R is never backpressured). `mon_a_bready` ->
   fk33_llama_top a_bready -> a_desc_adapter `m_bready <= '1'` (rtl/a_desc_adapter.vhd:155).
   Both ties by design; added to `JCC_IDLEPWR_MON_CONST` with polarity. The fix agent had
   predicted this class (its concern 1).
2. ip2: the unexpected endpoint is the controller's GT_PD request synchroniser first stage
   (rtl/jc_pwr_ctl.vhd:251, clk_core -> Aurora init_clk). It was already bounded by
   jccard_idlepwr.tcl; the link audit's allowed list only named the token loop's synchronisers.
   jlk_cdc_audit gained an `extra` list, filled only under JC_IDLE_PWR.
3. ip3: under JC_IDLE_PWR each of clk_core, aclk_a and bclk is two Vivado clocks (always-on MMCM
   output and a gated twin with the same divider). The engine sits on the gated twins, core_reset
   on the always-on clk_core. a450_cdc and b225_cdc bound clock-wide one pair only, so
   always-on -> gated crossings were neither accepted nor bounded. Rather than widen one check,
   the CDC scripts now bound every pair of the two families (jcc_clk_family, a twin map read from
   the MMCM CLKOUT pairs, each one clock, distinct, equal periods). ip4 printed
   `clock_pairs 8` for both a450 and b225.
4. ip4: `set_max_delay -datapath_only -to <D>` with no `-from` is a Vivado error. Each
   synchroniser first stage is now bounded from its sequential startpoints on other clocks
   (all_fanin), refusing none or a same-clock source. ip5: 38 endpoints, each from one cell.

## Evidence

ip4 (`/mnt/storage/fk33_builds/jccard_ip4/build.log`):
```
JCCARD_IDLEPWR_TWIN_CLOCKS clk_out3_jcc_clk_wiz_0_0 <-> clk_out4_jcc_clk_wiz_0_0 period 8.000
JCCARD_IDLEPWR_TWIN_CLOCKS clk_out1_jcc_clk_wiz_a_0 <-> clk_out3_jcc_clk_wiz_a_0 period 2.500
JCCARD_IDLEPWR_TWIN_CLOCKS clk_out2_jcc_clk_wiz_a_0 <-> clk_out4_jcc_clk_wiz_a_0 period 5.000
A450CDC core clk_out4_jcc_clk_wiz_0_0 period 8.000 aclk_a clk_out3_jcc_clk_wiz_a_0 period 2.500 clock_pairs 8 ...
B225CDC core clk_out4_jcc_clk_wiz_0_0 period 8.000 bclk clk_out4_jcc_clk_wiz_a_0 period 5.000 clock_pairs 8
```
ip5 (`/mnt/storage/fk33_builds/jccard_ip5/build.log`): 38 `JCCARD_IDLEPWR_SYNC` lines; sg from
`o1` (init_clk), sa/sca from aclk_a always-on, sb from bclk always-on, the rest from clk_core
always-on. Memory: each run peaked at 19.4-19.8 GB resident under the 24G cap, swap under 5.2 GB.

## Measured and REJECTED (do not retry)

- Allowing `core_reset` alone in a450's reset-source check: it would have passed ip3's check
  while leaving every always-on <-> gated crossing between clk_core and aclk_a/bclk timed as a
  synchronous cross-MMCM path. Rejected for the family bounds.
- `set_max_delay -datapath_only -to` only: Constraints 18-540, a hard error.

## Measurement traps hit

- `run_card.sh` with Vivado not on PATH fails in under a second with `JCCARD_FAIL vivado is not
  on PATH`; source settings64.sh in the same shell as the launch.
- The four stubbed `test_exactly_once` card tests refuse while ANY Vivado runs on the box; they
  read as failures during a build and pass otherwise.
- There is no post-synthesis checkpoint in the card flow, so each constraint-stage refusal costs
  the full ~30 min synthesis to re-test.

## Open, not yet answered

- Whether the gated card meets timing after route (CE paths at 400 MHz, M2's registered AND is
  not in ip5: ip5 started before idlepwr3 merged).
- Whether every other always-on <-> gated crossing is covered: the family bounds cover
  clk_core/aclk_a/bclk; any crossing between a twin and a clock outside those three families
  (user_clk, init_clk, the HBM APB clock) still relies on the existing audits.

## Addendum 2026-12-05: ip5 routed, then a fifth refusal at report_cdc

jccard_ip5 routed (`Post Routing Timing Summary | WNS=-0.024 | TNS=-0.649 | WHS=0.007`, with
the over-constraint still applied) and was refused after route:

```
JCCARD_CDC_REPORT_CRITICAL summary=187 rows=187 unknown=6 named=0 named_refused=0
JCCARD_FAIL report_cdc: 6 critical crossing(s) whose destination is not a named synchroniser
```

All six are CDC-1 from `.../HBM_ONE_STACK_INTF<1>_INST/HBM_SNGLBLI_INTF_APB_INST/PCLK`, exception
`False Path`, into `card/inst/u/ga_desc.u_ad/st_reg[0..2]/CE`, `eng/inst/eng/done_l_reg/D`,
`eng/inst/eng/go_p_reg/D` and `eng/inst/go_blocked_reg/D`. They are the CATTRIP thermal halt
(hbm DRAM_x_STAT_CATTRIP -> halt_or -> eng/compute_halt -> the masked GO), already RULED
asynchronous and false-pathed `-through` halt_or's output (`JCCARD_CATTRIP_PATHS through=13
false_path=13 other=0` in ip5, n1a and n2a alike). The report holds 13 rows from that source
(6 Critical, 7 CDC-15 Warning); jccard_n1a's and jccard_n2a's cdc.rpt hold none
(`grep -c APB_INST/PCLK` = 0), with the same 13 false-pathed paths present.

Fix (ee766376): `jccard_cattrip_cdc_split` allows a Critical row only when it is CDC-1, its
exception is False Path, its source is an HBM APB PCLK under the card's bd, and its destination
is exactly one of halt_or's output's timing endpoints (all_fanout -endpoints_only); build_card
then requires each allowed row to have a setup path from that source through halt_or with
EXCEPTION False Path. Tests on ip5's real rows with four near-miss mutants (endpoint missing,
Max Delay, CDC-10, other source pin). The routed checkpoint was finished with
`run_card.sh --resume-routed` (timing exceptions and checks only; no netlist change).

Open: why report_cdc lists the halt's rows in the idle-power card and not before. Hypothesis
NOT TESTED: the engine's clock is now the gated BUFGCE twin (clk_out4) instead of clk_out3,
which changes how report_cdc classifies the clk_out1 -> engine pair.

Trap hit (mine, same day): the first resume died at `couldn't compile regular expression
pattern: brackets [] not balanced` on `regsub -all {[][.*+?^$(){}|\\]} ...`. The POSIX
`[]...]` idiom is not valid in Tcl's ARE; a450_re_quote's `{[\[\].*+?^$(){}|\\]}` is. The
stubbed report tests never executed the block (it ran only when an APB PCLK row was present),
so 544 passing tests said nothing about it. f06f869e moves the Vivado-side check into
`jccard_cattrip_cdc_check` and executes build_card's own lines under stubbed queries on ip5's
rows; the old quote is the test's mutant and fails it. Second resume launched from f06f869e.

## Addendum 2026-12-05: ip5 at real periods, aclk_a -0.024 on its own BUFGCE CE

The second resume (f06f869e) passed report_cdc (`JCCARD_CDC_CATTRIP_ALLOWED 6 endpoints=13`,
`JCCARD_CDC_REPORT_CRITICAL summary=187 rows=187 unknown=0`) and was refused on timing:

```
JCCARD_WNS -0.024
JCCARD_WHS 0.007
JCCARD_WNS_CLK clk_core 0.037
JCCARD_WNS_CLK aclk_a -0.024
JCCARD_WNS_CLK bclk 0.082
JCCARD_FAIL timing per clock: aclk_a -0.024 < 0
```

The one failing setup path in the design (report_timing on the routed dcp, diag/aclk_neg.rpt):
`pwr/inst/ctl/ce_a_r_reg/C` (SLICE_X118Y29) -> `clk_wiz_a/inst/clkout3_buf/CE` (BUFGCE_X0Y14),
data 0.435 ns (0 levels, route 0.356), clock path skew -1.856 ns. The other two CE paths
meet with margin (MEASURED, diag/eco.log): clkout4_buf (clk_core gated) setup 4.166 / hold
1.562, clk_wiz_a clkout4_buf (bclk gated) 1.872 / 1.176. Each other group's worst path is
ordinary logic, not a CE path (clk_core gated 0.114, clk_core 0.037, bclk 0.082).

Fable ruling (consulted 2026-12-05): try one single-cell ECO; if it does not close, write the
bitstream with allow_neg for NEVER_SLEEP tests only. A static CE (held 1) never presents a
transition to the SYNC BUFGCE, so the violation cannot act; sleep/wake tests on this image are
exploratory, not acceptance (a runt on the 400 MHz tree would be unattributable). Structural
fix for the next build: launch the three ce_*_r FFs from a dedicated early-phase MMCM output
(about 1 ns ahead) with the FFs beside their BUFGCEs; LOC alone gives a thin margin at best.

## Measured and REJECTED (do not retry): moving ce_a_r_reg toward the BUFGCE

diag/eco.tcl: unroute its nets, LOC the FF on the four nearest free slices (by tile
row/column distance to BUFGCE_X0Y14's CMT tile), route those nets, re-time:

```
ECO_TRY SLICE_X125Y0 ce=-1.351/1.557
ECO_TRY SLICE_X126Y0 ce=-0.549/1.139
ECO_TRY SLICE_X125Y9 ce=-0.495/1.111
ECO_TRY SLICE_X127Y6 ce=-0.638/1.188
ECO_NO_CLOSE
```

Every "nearer" site is worse than the placer's own SLICE_X118Y29 (-0.024): tile distance to
the CMT is not routing distance to the BUFGCE's CE pin, and the skew term dominates anyway.
No checkpoint was written. The routed ip5 dcp is unchanged; its bitstream is produced with
allow_neg (third resume, chained after the TP elaboration rows), for NEVER_SLEEP use only.
