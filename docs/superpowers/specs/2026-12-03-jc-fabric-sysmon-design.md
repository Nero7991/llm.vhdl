# Jungle Cat fabric SYSMON readout (2026-12-03)

Oren, 2026-12-03: include die temperatures in tests, during runs. The broker's JTAG
SYSMON_DRP replay is refused by the BMC and a sqrl_bridge scan drops the GT PLL
(docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md), so the dies cannot report their
SLR temperatures during a run today. This reads them in fabric and serves them on the USER3
AXI-Lite path the broker already uses for every rd32.

## What is built

- `rtl/jc_sysmon_win.vhd`: an AXI-Lite splitter in front of the token loop's `s_ctl`
  (BD base 0x20000) that serves page 0xF000..0xF0FF (host offsets 0x2F000..0x2F0FF) itself and
  passes everything else to the loop, plus one DRP read loop per SLR. Map in the file header.
- `hw/jc/sysmon/rtl/jc_sysmon_prim.vhd`: the two SYSMONE4s (SLR0 master, SLR1 SSIT slave),
  generics from the silicon-proven census probe, DCLK = clk_core, ADC divider ceil(MHz/4).
  `sim/jc_sysmon_prim_model.vhd` is its GHDL stand-in (same entity).
- `rtl/jc_tok_top.vhd`: generics `HAS_SYSMON` (default false: `s_ctl` wired straight through,
  netlist unchanged), `SM_CLK_MHZ`, `SM_POR_WAIT`.
- `JC_SYSMON=1` (gen_jc_card.py, run_card.sh): CONFIG.HAS_SYSMON / SM_CLK_MHZ on the tok
  cell and the two LOCs in the XDC; stamped only when set (every card without it is byte
  identical, hash pins). build_card.tcl counts SYSMONE4 cells at synth, post_opt_design and
  pre_write_bitstream (`jccard_sysmon.tcl`); run_card.sh gates on the anchored
  `^JCCARD_SYSMON_OK stage=pre_write_bitstream want=<0|1> n=<0|2>` after the run's nonce.
- Host: `tools/jc/jc_temps.py` FABRIC_* and `parse_fabric`, the broker's sample reads the page
  with one RD_INC per die (`--no-telemetry-fabric` to skip), `mark`/`wrap` CLEAR the fabric
  max/min first (`--no-fabric-clear`), the `<P>_TEMP` line gains a `fab=` group when the die
  has the page (unchanged otherwise).

## Ledger

- Fable review (2026-12-03), advice and rulings taken:
  - (a) Window inside jc_tok_top at page 0xF000, not a separate BD slave: approved. A
    separate slave answers DECERR on an older bitstream, which the broker raises as AxiError;
    tok_loop_regs answers 0 at 0xF000, so the ID word is a clean detector. Conditions: route
    W by the latched AW address, one transaction per direction; LOC both SYSMONs.
    Ruling: done as advised. A TL_CAPS bit is deferred until the CONTINUE track (pcont) lands,
    because CAPS lives in files it owns.
  - (b) DCLK = clk_core: approved; the hazard is JTAG priority on the DRP. Ruling: DEN is held
    while JTAGBUSY or JTAGLOCKED (deferrals counted, FLAGS live and sticky), a timeout is
    followed by a DRAIN state that discards a late DRDY (mutation `no_drain` shows it is
    needed), RESET tied '0'.
  - (c) Drop the VUSER channels: ruling taken (INIT_46 = 0, INIT_45 and VUSER generics at their
    defaults). SM1's INIT_48 = 0x4701 kept (silicon read it right; the wizard's slave panel
    does not offer it).
  - (d) Read the SYSMON's own max/min registers 0x20..0x27 as an independent check of the
    fabric MAX/MIN: ruling taken (HWMAX/HWMIN words). Open: whether an OT trip in the slave
    SLR shuts down the whole device or only that SLR's SYSMON; INIT_53 = 0xCBA3 (the
    wizard's default 125 C automatic shutdown) is kept unchanged.
  - (e) CLEAR at run start by default: acceptable with a key. Ruling: CTRL takes 0x434C52xx
    with bit 0; `--no-fabric-clear` skips it; the hardware max/min are never cleared.
- Ruling (this track): no thermal guard and no automatic action. The page only reports; any
  guard is Oren's decision.
- Ruling (this track): the broker's serve loop unregisters a client that ended earlier in the
  same select round before registering the next (back-to-back clients reused its fd and
  `register()` raised KeyError, MEASURED in test_jc_temps.py's wrap test once the clear added
  clients); `jc_temps.request` retries a "Busy:" refusal (it executed nothing).

## Open

- Silicon: nothing here has run on a card. See sysmon-report.md's silicon check plan.
- OT behaviour of the SSIT slave SYSMON (UG580 text not read in this track).
- A TL_CAPS bit for HAS_SYSMON after pcont lands (detection works without it).
