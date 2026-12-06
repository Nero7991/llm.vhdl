# jccard_tp3d refused at the link CDC audit: 28 unexpected crossings (tpl rdata, tok's dead link side)

## The question

2026-12-06, Jungle Cat phase 3 TP card (JC_TP_LINK=1, clk_core 125 MHz), build jccard_tp3d from
fa155a0f (worktree llama.vhdl-tp3a).  After synthesis, at the constraints stage
(/mnt/storage/fk33_builds/jccard_tp3d/build.log lines 7943-7973):

```
JCLINK_TP_CDC_PATHS 373
JCCARD_LINK_CDC_UNEXPECTED 28
JCCARD_FAIL constraints: link cdc audit: 28 unexpected crossing(s)
```

The 28 endpoints: 16 x `u_bd/jcc_i/tpl/inst/rdata_reg[0..15]` and 12 in tok
(`u_rst_s_reg[0]`, `u_pol_reg[0]`, `i_rpb_reg[0]`, `i_pma_reg[0]`, `rxf/rp_g_s1_reg[0..6]`,
`rxf/clr_a_s1_reg`).  What crosses, is it synchronised, and what is the fix?

## Answer

Two separate defects, both real crossings, neither an allowed-list omission:

1. **tpl rdata (16)**: jc_tp_top's LINK register (0x044) read the cores' RAW `aur<k>_tx_up` /
   `aur<k>_rx_up` straight into `rdata` in aclk.  tx_up is a LUT compare of the Aurora core's
   12-bit `counter2_r` (combinational logic before the sample, the CDC-10 class), rx_up the core's
   `RX_CHANNEL_UP_reg`; both in the core's user clock, no synchroniser.  STATUS bit 10 likewise
   sampled the GTG MMCM's LOCKED pin raw (unclocked, so the audit could not see it).
   **Fix (RTL)**: LINK reads tp_card_link's existing synchronised copies (new outputs
   `st_tx_up` / `st_rx_up` = its `s_t(1)` / `s_r(1)`: registered in the core's user clock, then two
   aclk registers, already bounded by jlk_tp_cdc and on jlk_tp_allowed), and STATUS bit 10 reads a
   new two-register aclk synchroniser `s_lck` (as `gtg_locked_s`).  No new crossing, no audit list
   change.  In jc_tp_top the raw vectors are now `aur_txup` / `aur_rxup` and `tx_up` / `rx_up` name
   the synchronised copies, so the host map (hw/jc/host/tp3_sim.py rtl_map, which reads the decode
   by signal name) is unchanged for LINK; its STATUS name for bit 10 is now `gtg_locked_s`
   (tp3_sim.py, test_jc_tp3.py).
2. **tok (12)**: the phase 3 BD wires tok's `user_clk` AND `init_clk` to `gtgclk/init_clk`
   (net `u_bd/jcc_i/gtgclk_init_clk`, clock `o1`; gen_jc_card.py tp_core_lines).  HAS_LINK false
   only reached tok_loop; jc_tok_top's own FIFOs and user_clk / init_clk synchronisers still
   elaborated, were clocked by a live clock, and crossed aclk -> o1.  **Fix (BD + RTL)**:
   gen_jc_card.py tp_core_lines now drives tok's `user_clk` and `init_clk` from `clk_wiz_0/clk_out3`
   (CORE_CLK, tok's own aclk), so nothing in tok can cross; and jc_tok_top under HAS_LINK false
   assigns nothing in its user_clk / init_clk processes (`if HAS_LINK`) and holds both FIFOs in
   reset, so the dead side is inert whatever clocks it.  The RTL change ALONE is not enough
   (MEASURED, OOC: 11 -> 7 crossings, rxf's rp_g_s1 keeps its D behind the held synchronous reset);
   the BD change alone removes all of them.

Expected on the relaunch (DERIVED: 373 - 28 paths, one per endpoint, the probe printed exactly 28):
`JCLINK_TP_CDC_PATHS 345`, `JCCARD_LINK_CDC_UNEXPECTED 0`, no `JCLINK_CDC_UNEXPECTED` line.

## Procedure

1. Copied the build's project (read-only use of the build root) to
   /mnt/storage/fk33_builds/scratch/tp1/cdc3d/proj, `open_run synth_1` under MemoryHigh=12G
   (read back 12884901888), sourced fa155a0f's jc_loader/ctl/link timing Tcl and ran
   `jlk_tp_cdc_audit` exactly as build_card.tcl does: reproduced the 28 and the 373
   (probe.tcl / probe.log).  This is the control that the probe sees the build's design.
2. For each of the 28: the worst setup path (start pin, start clock, end clock, logic levels) and
   every startpoint of the endpoint's D (`all_fanin -startpoints_only`), aclk register sources
   filtered out.  Isolates which input of the read mux crosses and from where.
3. Clock of tok's own registers (rxf/wp_g, i_rpb, u_pol, u_rst_s) and the nets on tok's
   user_clk / init_clk pins.  Isolates "HAS_LINK false is not removing the link side" from
   "something else clocks tok".
4. Benches (GHDL --jobs 1, git-archive-style snapshot of the working tree): tb_jc_tp_top and
   tb_jc_tok_top_rst extended with cases that distinguish the fix, run against the fixed RTL
   (snap1) and against the old RTL (snap_old: the three RTL files from HEAD, new benches) as the
   attribution control.
5. OOC synthesis of jc_tok_top (HAS_LINK false, user_clk and init_clk on one clock as the BD
   wires them) and jc_tp_top (four quad clocks, channel_up inputs timed in their quad clock),
   new tree vs old tree, counting crossings from the netlist (ooc.tcl / ooc.log).
6. The audit list itself: the 28 measured names as testdata through jlk_tp_allowed's matching
   (tclsh), with mutant lists as teeth.
7. After step 5 showed the RTL change short: the BD change in gen_jc_card.py, re-rendered on a
   copy of the build's src under its GENSTAMP env and diffed against the build's BD; then a BD-only
   Vivado run (validate_bd_design and the wrapper checks) on that tree.
8. Elaboration rows (sim/elab_check_run.sh): j_tptop, the new t_nolink (jc_tok_top HAS_LINK false at
   the card's geometry) and t_tc1 (a HAS_LINK true tok row).

## Evidence

Probe (scratch/tp1/cdc3d/probe.log, the build's synthesized netlist):

```
PROBE_ACLK clk_out3_jcc_clk_wiz_0_0 8.000
JCLINK_TP_USER_CLOCKS 4 for 8 cores
PROBE_CLKI o1
PROBE_TOKCLK rxf/wp_g_reg*/C n=6 clk=o1
PROBE_TOKCLK i_rpb_reg*/C n=2 clk=o1
PROBE_TOKCLK u_pol_reg*/C n=2 clk=o1
PROBE_TOKCLK u_rst_s_reg*/C n=2 clk=o1
JCLINK_TP_CDC_PATHS 373
PROBE_AUDIT_BAD 28
PROBE_TOKPIN u_bd/jcc_i/tok/user_clk net=u_bd/jcc_i/gtgclk_init_clk clk=o1
PROBE_TOKPIN u_bd/jcc_i/tok/init_clk net=u_bd/jcc_i/gtgclk_init_clk clk=o1
```

tpl rdata, one path per bit (excerpt; all 16 alike, bits 0-7 tx, 8-15 rx, one core each):

```
PROBE_PATH end=.../tpl/inst/rdata_reg[0]/D start=.../aurtp0/inst/jcc_aurtp0_0_core_i/simplex_tx_global_logic_i/simplex_tx_channel_init_sm_i/counter2_r_reg[8]/C sclk=txoutclk_out[0] eclk=clk_out3_jcc_clk_wiz_0_0
PROBE_PATH end=.../tpl/inst/rdata_reg[8]/D start=.../aurtp0/inst/jcc_aurtp0_0_core_i/simplex_rx_global_logic_i/simplex_rx_channel_init_sm_i/RX_CHANNEL_UP_reg/C sclk=txoutclk_out[0] eclk=clk_out3_jcc_clk_wiz_0_0
PROBE_FANIN .../tpl/inst/rdata_reg[0] <- .../aurtp0/.../simplex_tx_channel_init_sm_i/counter2_r_reg[0..11]/C clk=txoutclk_out[0]   (12 startpoints: a compare)
PROBE_FANIN .../tpl/inst/rdata_reg[10] <- u_bd/jcc_i/gtgclk/inst/u_mmcm/LOCKED clk=UNCLOCKED
```

tok, all aclk (clk_out3_jcc_clk_wiz_0_0) -> o1, 0 logic levels:

```
u_rst_s_reg[0]      <- u_bd/jcc_i/core_reset/U0/PR_OUT_DFF[0].FDRE_PER/C   (arst)
i_rpb_reg[0]        <- tok/inst/core/regs/c_reg[link_ctrl][0]/C
i_pma_reg[0]        <- tok/inst/core/regs/c_reg[link_ctrl][1]/C
u_pol_reg[0]        <- tok/inst/core/regs/c_reg[link_ctrl][2]/C
rxf/rp_g_s1_reg[k]  <- tok/inst/rxf/rp_g_reg[k]/C   (k = 0..6)
rxf/clr_a_s1_reg    <- tok/inst/rxf/clr_ack_r_reg/C
```

Benches (MEASURED, GHDL, scratch/tp1/cdc3d/{g_tptop,g_tok2,o_tptop,o_tok}.log):

| bench | fixed RTL | old RTL (control) |
|---|---|---|
| tb_jc_tp_top | PASS checks=94 | FAIL 2 of 94: "LINK with quad 2 clock stopped ... read 0x0000FFFF, want 0x0000CFCF"; "STATUS bit 10 one aclk edge after gtg_locked falls (synchroniser) read 0x00000000, want 0x00000400" |
| tb_jc_tok_top_rst | PASS checks=34 | FAIL: "HAS_LINK false: link side silent on every edge (369 of 971 edges with a reset released, a polarity or a TX valid)" |
| tb_jc_tok_top_sysmon | PASS checks=111 | (not affected) |

OOC synthesis, xcvu35p, small shapes (the benches' generics), MEASURED (scratch/tp1/cdc3d/ooc.log).
tok: HAS_LINK false, user_clk and init_clk on ONE clock `ick` (the old BD wiring); tpl: four quad
clocks `uq0..3` with the channel_up inputs timed in them:

```
OOC_TOK old cells_on_ick=79 cells_on_aclk=1814
OOC_X tok_old aclk -> ick paths=11 endpoints=11
OOC_X tok_old ick -> aclk paths=19 endpoints=19
OOC_TOK new cells_on_ick=32 cells_on_aclk=1814
OOC_X tok_new aclk -> ick paths=7 endpoints=7        (rxf/rp_g_s1_reg[0..6]: RTL alone is short)
OOC_X tok_new ick -> aclk paths=0 endpoints=0
OOC_X tpl_old uq0 -> aclk paths=42 endpoints=42      (likewise uq1..3)
OOC_TPL_RDATA_FROM_USER old 16
OOC_X tpl_new uq0 -> aclk paths=38 endpoints=38      (likewise uq1..3; every endpoint a jlk_tp_allowed first stage)
OOC_TPL_RDATA_FROM_USER new 0
OOC_TPL_SLCK new 2
```

With the BD change tok's user_clk, init_clk and aclk are one clock, so tok has no inter-clock path
at all (DERIVED; the only other input it samples, gtg_locked, is the unclocked MMCM LOCKED).

BD re-render (MEASURED): gen_jc_card.py with the fix, run on a copy of jccard_tp3d/src under the
BD's own GENSTAMP env (17 JC_* values), differs from the build's jc_card_bd.tcl in exactly two
lines; jc_card.xdc and jc_card_top.vhd byte-identical:

```
660,661c660,661
< connect_bd_net [get_bd_pins gtgclk/init_clk] [get_bd_pins tok/init_clk]
< connect_bd_net [get_bd_pins gtgclk/init_clk] [get_bd_pins tok/user_clk]
---
> connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins tok/init_clk]
> connect_bd_net [get_bd_pins clk_wiz_0/clk_out3] [get_bd_pins tok/user_clk]
```

BD-only Vivado run on that tree (build_card.tcl bd_only, MemoryHigh 12G read back;
scratch/tp1/cdc3d/bd/bd.log): `JCCARD_TP_LINK cores=8 sl1=aurtp0 aurtp2 aurtp4 aurtp6`,
`JCCARD_TP_LINK face=36`, `FK33_UNCONNECTED count=0`, `JCCARD_BD tok/user_clk ASSOCIATED_BUSIF
m_axis_tx:s_axis_rx`, `JCCARD_BD_TCL_DONE`, `JCCARD_WRAPPER_PORTS_OK`, `JCCARD_BD_DONE`, exit 0;
9 critical warnings, the same set (numbers masked) as the tp3a txpolarity BD-only run.

Elaboration rows (MEASURED, sim/elab_check_run.sh, cap 11G read back; scratch/tp1/cdc3d/elab*.log):
`j_tptop PASS` (36 s, 2721 MB; rerun after the final rename: PASS, 2648 MB), `t_nolink PASS`
(30 s, 2428 MB), `t_tc1 PASS` (30 s, 2447 MB).  Host map: hw/jc/host/test_jc_tp3.py 37 pass.

Audit list (MEASURED, hw/jc/card/test_jc_link_timing.py, tclsh): jlk_tp_allowed matches 0 of the
28 measured names; it matches its own first stages (positive control); a list widened by
`*/jcc_i/tpl/inst/rdata_reg*` accepts 16 and one widened by `*/jcc_i/tok/inst/*` accepts 12 (the
mutants the fix must not be).

## Rulings

- Ruling (tpl): read the synchronised copies tp_card_link already has (two new output ports) rather
  than add a second synchroniser chain in jc_tp_top.  Why: the s_t / s_r chains already register
  the core output in its own clock first (the CDC-10 lesson of jccard_loop3, 2026-11-11) and are
  already bounded and audited; a new chain would be a new crossing needing new bounds and allowed
  names.  Cost: LINK lags the cores by one user clock plus two aclk cycles (host read, harmless).
- Ruling (gtg_locked): a two-register aclk synchroniser for STATUS bit 10.  The audit cannot see it
  (LOCKED is unclocked) but it is the same defect as the 16.
- Ruling (tok): put tok's user_clk and init_clk on its own aclk in the phase 3 BD (removes every
  crossing), and silence the link side in RTL keeping every instance and register name (inert dead
  logic, constant outputs).  Not an if-generate, not a constant clock tie (see REJECTED).  Not a
  Fable call (no design trade-off once the generate's renaming and the OOC count are known).

## Measured and REJECTED (do not retry)

- **Allow-listing rdata or tok's cells** in jlk_tp_allowed / the audit's `extra`: rejected.  rdata
  samples a LUT compare in another clock with no synchroniser (a real metastability hazard on a
  host read); tok's are dead logic crossing for no reason.  The test above refuses the widened list.
- **`g_link : if HAS_LINK generate` around tok's FIFOs and processes**: rejected (DERIVED, not
  built).  Vivado names an instance inside an if-generate `<label>.<inst>` (this repo:
  `*/eng/inst/eng/g_tiled.dut/g_split.u/back/go_r_reg`, g_tiled and g_split are if-generates), so
  txf / rxf would become `g_link.txf` / `g_link.rxf` on every HAS_LINK true card and break
  jlk_clocks, jlk_cdc, jlk_cdc_audit and build_card's report_cdc allowed list on the PP builds.
- **Selecting tok's clocks in RTL** (`uclk <= user_clk when HAS_LINK else aclk`): rejected.  It
  adds a delta to the clock on the HAS_LINK true path in simulation, so a bench driving data on
  user_clk edges would be sampled one delta later by the delayed clock (a race), e.g.
  tb_tok_loop_pair.  The reset selects used instead are data, where a delta is harmless.
- **BD tie of tok/user_clk and tok/init_clk to a constant**: not taken.  It leaves constant-clocked
  registers (check_timing no_clock) and needs two new JCC_CONST_ALLOW entries; aclk does the same
  job with a real clock.
- **The RTL silencing alone** (`if HAS_LINK` in the user_clk / init_clk processes, FIFO resets held,
  clocks still from gtgclk/init_clk): MEASURED short, OOC tok aclk -> ick 11 -> 7.  rxf's
  `rp_g_s1 <= rp_g` sits behind `if wrst = '1'`: synthesis keeps the D connection with the reset on
  the R pin, so the aclk source rp_g still times into rp_g_s1 even though R is tied high.  Do not
  rely on a held synchronous reset to remove a timing path.

## Measurement traps hit

- First probe died before printing anything useful: CORE_LOADER is `*u_jc_core/` in build_card.tcl,
  not `*/jcc_i/loader/inst/` (JCLOADER_CONSTRAINT_EMPTY).  Copy the prefixes from the build script.
- Second probe died after 8 paths on `get_property NAME` of an empty clock list: rdata[10]'s fanin
  has an unclocked startpoint (the MMCM LOCKED pin).  That crash was itself the evidence for the
  gtg_locked finding; guard every `get_clocks -of_objects` with -quiet and an empty check.
- hw/jc/host/tp3_sim.py's rtl_map reads jc_tp_top's read decode BY SIGNAL NAME (`d(7 downto 0) :=
  tx_up`, `d(10) := gtg_locked`).  The first version of the fix renamed the decode's sources
  (st_tx_up, s_lck(1)) and test_jc_tp3 died with KeyError 'tx_up' in every rig test (the full file
  then ran past a 900 s timeout).  Run hw/jc/host/test_jc_tp3.py on any change to jc_tp_top's decode.
- tb_jc_tok_top_rst's first run failed on its own threshold (monitor sampled 971 edges, the check
  wanted > 1000): a bench guard, not a design result.

## Open, not yet answered

- The card build itself (main session relaunch): whether `JCLINK_TP_CDC_PATHS` lands on 345 exactly
  depends on nothing else in the 373 having moved; a different number with 0 unexpected is still a
  pass of the audit, but should be explained.
- The later report_cdc stage on the phase 3 card has never been reached by any build.

## 2026-12-06 ADDENDUM: jccard_tp3f reached report_cdc and failed there (CDC-10 at i_rpb1 / i_pma1)

The question: jccard_tp3f (tp1 5c7fb72f, same env as tp3d) routed and then stopped with
`JCCARD_FAIL report_cdc: 9 critical crossing(s) at a named synchroniser of a refused kind`.

The answer: a real defect in rtl/jc_tp_top.vhd, not a list problem.  The first stages i_rpb1(k)
and i_pma1 (init_clk) took `r_lrst or core_rst_o(k) or not gtg_locked` and `r_pma or not
gtg_locked`: aclk registers ORed with the unclocked MMCM LOCKED level in front of the
synchroniser.  A glitch of that OR (one input falling while another rises) can be captured as a
short reset deassertion in init_clk.  rtl/jc_tok_top.vhd never had this shape: it syncs
link_ctrl bits and gtg_locked separately (i_lck) and ORs after.  Fix (tp1, this commit): a_rpb
registered in aclk, i_pma1 from r_pma directly, gtg_locked through its own i_lck1/i_lck, and
`aurk_reset_pb <= i_rpb(k) or not i_lck`, `aur_pma_init <= i_pma or not i_lck`.  i_lck1 gets no
bound and is not allowed-listed, as tok's i_lck.

Evidence (jccard_tp3f build.log):
```
JCCARD_OVERCONSTRAIN_RELEASED aclk_a slack -0.250 at the over-constraint, 0.100 at the real period
JCCARD_TP_LINK_OK cores=8 channels=X0Y0,2,4,6,8,10,12,14 commons=4 bounds=post_opt(JCCARD_LINK_CDC_APPLIED) exc_bad=0
JCCARD_BUS_SKEW constraints=96 rows=96 violated=0 worst=1.689 no_paths=0
JCCARD_CDC_REPORT_NAMED REFUSED CDC-10 at */jcc_i/tpl/inst/i_pma1_reg*: ... u_bd/jcc_i/tpl/inst/r_pma_reg/C   u_bd/jcc_i/tpl/inst/i_pma1_reg/D
JCCARD_CDC_REPORT_NAMED REFUSED CDC-10 at */jcc_i/tpl/inst/i_rpb1_reg*: ... u_bd/jcc_i/tpl/inst/r_lrst_reg/C  u_bd/jcc_i/tpl/inst/i_rpb1_reg[0]/D   (x8, [0]..[7])
JCCARD_CDC_REPORT_CRITICAL summary=204 rows=204 unknown=0 named=25 named_refused=9
```
JCLINK_TP_CDC_PATHS was 345 with 0 unexpected (answers the first Open item above).  Everything
else in the build passed; the routed design met timing at the real clocks.

Test: hw/jc/card/test_sync_first_stage.py reads jc_tp_top and jc_tok_top and refuses any
ASYNC_REG first stage fed by anything but one register or one input port.  Teeth: on the
5c7fb72f text it refuses exactly i_pma1 and i_rpb1; a synthetic `x1 <= a or b` is refused.
tb_jc_tp_top passes on the fix.

Trap: the review that wrote i_rpb1 / i_pma1 into jlk_tp_allowed checked that the NAMES were
synchronisers, not what fed them.  jccard_cdc_scan refuses CDC-10 by id at a named stage, which
is what caught it, but only after a ~5 h build.  The static test now catches it in seconds.
