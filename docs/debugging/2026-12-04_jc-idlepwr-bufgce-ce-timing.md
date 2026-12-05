# 2026-12-04: the idle-power gate's BUFGCE CE timing form, and the review's other fixes

## 1. The question (verbatim, final review of branch idlepwr2, 2026-12-04, finding I1)

> `hw/jc/card/jccard_idlepwr.tcl:123-124`: the CE multicycle `-setup 4 / -hold 3` leaves the
> CE_TYPE SYNC BUFGCE's intermediate edges unchecked, which can produce a runt pulse on the
> gated global clocks at entry or wake. Drop `-hold 3` (setup N alone) or use CE_TYPE HARDSYNC.

Brief: prefer HARDSYNC if the clock wizard's buffers accept it, else drop the hold multicycle and
keep `-setup N` only; make the census assert the chosen form.

Hardware/build: Jungle Cat card flow (`hw/jc/card/build_card.tcl`), part xcvu35p-fsvh2104-2L-e,
Vivado 2023.2, clk_wiz 6.0 `Buffer_with_CE` twins. No card build, no hardware: tiny probes only.

## 2. The answer

HARDSYNC is not available: Vivado 2023.2 refuses `CE_TYPE HARDSYNC` on a VU35P BUFGCE and the
timing graph then fails to build. `-setup 2` alone is worse than nothing in a placed design: the
CE path's natural arrival is under one period, so the router padded it 5 ns to meet the hold at
edge 1 and missed setup. The chosen form is NO exception at all: the CE pin is a plain
single-cycle path (setup at edge 1, hold at edge 0), which checks the one edge where CE changes
and leaves no edge unchecked. It routed with margin in the probe. The census now asserts it
(SYNC, one setup and one hold path, requirement one period and 0, no exception, routed slacks
>= 0, printed per BUFGCE).

## 3. Procedure (scratch /mnt/storage/fk33_builds/scratch/idlepwr_fix/hs_probe*)

Each probe: a 200 MHz input, `clk_wiz_hs` with CLKOUT1 400 MHz (BUFG) and CLKOUT2 400 MHz
`Buffer_with_CE`, a 2-flop chain on the always-on output driving `clk_out2_ce`, an 8-bit counter
on the gated output. This is the card's shape (always-on twin launches, the gated twin's MMCM
output captures at BUFGCE/I) at aclk_a's period, without the card's placement.

1. `probe.tcl`: synthesize, read CE_TYPE, `set_property CE_TYPE HARDSYNC`, then opt/place/route.
   Isolates: does the part accept HARDSYNC at all.
2. `probe2.tcl`: CE_TYPE SYNC, `set_multicycle_path -setup 2` only, place and route; per-path
   REQUIREMENT, SLACK, EXCEPTION, DATAPATH_DELAY from `get_timing_paths`. Isolates: the review's
   option (a) with N = 2.
3. `probe3.tcl`: CE_TYPE SYNC, no exception, place and route. Isolates: the plain form.
4. `hs_probe4/probe4.tcl`: the census's own Vivado-side gatherers (`jccard_idlepwr_ce_rows`,
   `_load_pairs`, `_mon_rows`) on a design with the card's hierarchy names (`u_bd/jcc_i/eng`,
   `/pwr`, `/hbm`), synthesized and routed. Isolates: the gatherers return what the tclsh-tested
   evals expect (the evals themselves are tested in `hw/jc/card/test_jccard_idlepwr.py`).

## 4. Evidence (raw)

probe.log:
```
PROBE_CE_TYPE_SYNTH u/inst/clkout1_buf ASYNC
PROBE_CE_TYPE_SYNTH u/inst/clkout2_buf SYNC
PROBE_SET_ERR Invalid attribute value: HARDSYNC
ERROR: [Timing 38-246] Caught exception 'Invalid attribute value: HARDSYNC
ERROR: [Place 30-99] Placer failed with error: 'ERROR: [Timing 38-17] An error was encountered initializing the timing graph.
```
probe2.log (`-setup 2` only):
```
PROBE2_FORM synth_mcp2  T=2.500 setup_req=5.000 hold_req=2.500 setup_slack=4.008 hold_slack=-3.060 dp=0.359
PROBE2_FORM routed_mcp2 T=2.500 setup_req=5.000 hold_req=2.500 setup_slack=-1.159 hold_slack=0.164 dp=5.145
```
(r2_setup.rpt: route 5.066 ns on the 1-fanout CE net, `clock pessimism -0.455`.)

probe3.log (no exception):
```
PROBE3_FORM synth_default  T=2.500 setup_req=2.500 hold_req=0.000 setup_slack=1.508 hold_slack=-0.560 dp=0.359 exc_s={} exc_h={}
PROBE3_FORM routed_default T=2.500 setup_req=2.500 hold_req=0.000 setup_slack=1.156 hold_slack=0.240 dp=0.332 exc_s={} exc_h={}
```
probe4.log:
```
PROBE4_CE_ROWS_ROUTED {u_bd/jcc_i/clk_wiz_a/inst/clkout2_buf SYNC 2.500 1 1 2.500 0.000 1.164 0.234 {} {}}
PROBE4_LOADS_ROUTED {2 u_bd/jcc_i/eng/q_reg}
PROBE4_MON_ROW mon_e00_arready SIGNAL u_bd/jcc_i/hbm/q_reg FDRE
PROBE4_MON_ROW mon_e00_arvalid SIGNAL u_bd/jcc_i/eng/q_reg FDRE
PROBE4_MON_ROW mon_e00_awvalid GROUND u_bd/jcc_i/GND GND
PROBE4_MON_ROW mon_e00_bready POWER u_bd/jcc_i/VCC VCC
```

## 5. Measured and REJECTED (do not retry)

- **CE_TYPE HARDSYNC on the VU35P BUFGCE** (Vivado 2023.2): `Invalid attribute value`, placer
  fails. The unisim model (`BUFGCE.v`) has the 3-stage synchroniser, the part does not.
- **`set_multicycle_path -setup 2` alone** on the CE pin: setup -1.159 ns routed, the router
  padded the CE net to 5.1 ns to reach the hold edge. The review's "typically 2" assumed an
  arrival of 1-2 periods; MEASURED arrival here is ~0.33 ns of data path plus ~0.8 ns of
  launch-tree skew, inside one period.
- **The original `-setup 4 / -hold 3`**: accepts any arrival over four edges; a SYNC BUFGCE
  samples CE at every edge of I (BUFGCE.v `$setuphold` on both edges), so edges 1-3 go
  unchecked. Not measured on silicon; the reason is the model and the constraint semantics.

## 6. Measurement traps hit

- The tiny probe is not the card: placement there put the CE flop next to the buffer. On the
  card the census's routed slacks (JCCARD_IDLEPWR_CE lines, refused if negative) are the
  result; a card that cannot meet one period at 400 MHz on the CE path will say so at
  pre_write_bitstream, not silently.
- My own bench edit (tb_jc_pwr_ctl.vhd, the parametric BUFGCE model): a generate whose process
  assigned en_c, en_a and en_b under `if k = ...` gave each enable THREE drivers, so en_b
  resolved to 'X' while asleep. The bench still passed (rising_edge('X') is false). Found by the
  first gate-open-oracle mutant report printing `'X'`; fixed by one driver per enable, plus a
  check that the modelled enables read '0' while asleep.
- The review counted 34 SUPPORTS_NARROW_BURST CRITICAL WARNINGs; bdrun/bd.log has 31 (mon_g0,
  mon_g1 and mon_a never warned). Setting the parameter on all 34 would have created warnings on
  the grant's two.

## 7. The review's other findings, as fixed (branch idlepwr2, 2026-12-04)

- I2: post-synthesis census of the pwr cell's 383 monitor handshake inputs
  (`jccard_idlepwr_mon_check`). Reading the masters' RTL found MORE ties by design than the
  review listed: A's ports m00..m27 are read-only (`awvalid/wvalid/wlast <= '0'`) and tie
  `bready <= '1'` (hw/fk33/rtl/fk33_engine.vhd:1501-1511), so mon_e*/mon_d write handshakes are
  constant by design, beside kv0/kv1 rready and kv bready. A census that allowed only the
  review's three would have refused every correct card.
- I3: bench T10d (a seam write in flight across SLEEP) kills `guard_wfw_no_track`.
- Gate-open oracle + bclk 10 MHz kill `no_settle` and `run_no_ack_b`; attribution control
  (oracle disabled, scratch idlepwr_fix/attr): `no_settle` survives (the oracle kills it),
  `run_no_ack_b` is killed by the existing "enables high after WAKE" check at 10 MHz (the clock
  change kills it).
- T17b kills `mon_no_overflow`, T17c kills `quiet_n_1`.

## 8. Open, not determined

- Whether the card's own CE paths meet one period at 400 MHz after placement (the census reports
  it; no card build has run).
- Whether any master output the monitor census expects to be live is constant after the card's
  synthesis (for example an A `rready` that the core never deasserts). The census refuses with
  the pin's name; classify it from the RTL and add it to `JCC_IDLEPWR_MON_CONST` with evidence,
  as jccard_const_allow.tcl was built.
- Whether a clock-level CDC bound (review M3) covers a CE path pair; the census refuses an
  exception on a CE path at post_opt_design if it does.
