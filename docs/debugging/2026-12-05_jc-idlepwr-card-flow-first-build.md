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
