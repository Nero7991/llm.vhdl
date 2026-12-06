# jccard_tp3a refused at the block design: gt_txpolarity unconnected on the aurtp cores

## The question

2026-12-05, branch tp1 at b917b21f, Jungle Cat phase 3 TP card (JC_TP_LINK=1, clk_core 125 MHz).
Build jccard_tp3a stopped at the BD stage after 3 min 24 s:
`JCCARD_FAIL bd: JCCARD_TP_LINK FAIL: aurtp0 inputs with no net: gt_txpolarity`
(/mnt/storage/fk33_builds/jccard_tp3a.run.log line 53).  Which inputs are open, and how should each
be driven?

## Answer

Only `gt_txpolarity`, on all eight cores.  It is in hw/jc/link/aurora_ties.py MAPPED (a port the PP
wrapper drives from tok), so gen_jc_card.py's tie loop skipped it, and tp_core_lines never connected
it.  Fixed by a per-core host register TXPOL (rtl/jc_tp_top.vhd 0x048, reset 0, the measured lane
polarity) wired to each core's gt_txpolarity through a synchroniser in that core's user clock.

## Procedure

1. Listed every input of the Aurora cores from Task 7's generated stubs (SupportLevel 1 and 0,
   scratch/tp1/t7/ipgen) and checked each against the generator's ties, connect lines and interface
   connections.  The BD check stops at the first core, so the odd (SupportLevel 0) cores were
   checked from the stub, not from the failing log.
2. Made that check a pytest oracle (test_tp_link_every_aurora_input_is_tied_or_connected_on_every_core)
   with an attribution control: on the pre-fix BD text it names exactly aurtp0..7/gt_txpolarity.
3. BD-only Vivado run (build_card.tcl bd_only) on a copy of the failed build's tree with the fix:
   validate_bd_design passes, FK33_UNCONNECTED count=0, JCCARD_BD_DONE.

## Evidence

Failing run: `JCCARD_FAIL bd: JCCARD_TP_LINK FAIL: aurtp0 inputs with no net: gt_txpolarity`.
Fixed run (scratch/tp1/bdfix/bd/bd.log): `JCCARD_TP_LINK cores=8 sl1=aurtp0 aurtp2 aurtp4 aurtp6`,
`JCCARD_TP_LINK face=36`, `FK33_UNCONNECTED count=0`, `JCCARD_BD_TCL_DONE`,
`JCCARD_WRAPPER_PORTS 53 component=53`, `JCCARD_WRAPPER_PORTS_OK`, `JCCARD_BD_DONE`.

## Measured and REJECTED (do not retry)

- A constant tie of gt_txpolarity to 0 (what the stale comment claimed): rejected, not wrong in
  value (the lane map is polarity 0 on all eight lanes, both dies) but it would make a polarity
  change after a board rework a rebuild.  The register costs eight 2-FF synchronisers.

## Traps hit

- The generator comment "gt_txpolarity 0 on all eight (MEASURED lane map: polarity 0)" described
  a tie that was never emitted.  The BD's own oracle caught it; no structural test had.
- The BD oracle reports only the FIRST core with an open input, so a clean aurtp0 says nothing
  about the SupportLevel 0 cores; their stub was checked separately.

## Open, not yet answered

- jlk_tp_cdc's new TXPOL bound has not met a netlist (synthesis is the first test).
- The bench cannot tell a one-stage synchroniser from two.
