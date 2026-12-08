# jccard_tp3h: TP link RX diagnostics, runtime GT settings, sequencer abort recovery (2026-12-07)

Builds on jccard_tp3g (tp1 35277f57). Rulings: tp1-ledger.md 2026-12-07 (Fable review of the next
build). Analysis behind it: `/mnt/storage/fk33_builds/jccard_tp3_silicon_prep/s6_linkdown_analysis.md`.
Power-up behaviour equals jccard_tp3g: every new register resets to the value tp3g had tied, and the
new counters only observe.

## 1. RX diagnostics (counter page, `rtl/tp_card_link.vhd`, `rtl/tp_rx_diag.vhd`)

Per Aurora core k (GT channel 2k), counted in the core's user clock, crossed into aclk as Gray
counters (one register `ug` into two ASYNC_REG registers `dg1`/`dg2`), re-based at each START (the
count at START is subtracted in aclk; nothing crosses from aclk into the user clock):

| page word | field | source |
|---|---|---|
| 224 + 4k | hard_err | rising edges of the core's `rx_hard_err` (CBCC FIFO or GT elastic buffer error) |
| 225 + 4k | lane_up_falls | falling edges of `rx_lane_up` (lane left READY: block sync loss etc.) |
| 226 + 4k | soft_err_cycles | user clock cycles with `rx_soft_err` high |
| 227 + 4k | rxbuf_err | rising edges of `gt_rxbufstatus[2]`, first synchronised into the user clock |
| 23 | lock flags | bits 3:0 quad q's QPLL1 lock fell since START (sticky); 11:8 their levels; 16 the GTG MMCM's LOCKED fell since START; 17 its level |

Reading a channel fall: with a hard_err rise = buffer error; with a lane_up fall and no hard_err =
block-sync loss; with neither = the far side's NA idles. `gt_rxbufstatus` is the generated IP's
port (present on both SupportLevel 0 and 1 cores); each quad's QPLL lock is the SupportLevel-1
core's `gt_qplllock` (the COMMON's QPLL1LOCK, no clock).

Counters are 32 bits (mod 2^32). The user-clock counters reset only with the cell's reset; a reset
landing while a counter is non-zero can corrupt the first aclk samples, so counts are read after a
START. A rxbufstatus pulse shorter than about two user clock cycles can be missed (hard_err carries
it too).

`rtl/tp_link.vhd`: `rxup_d` is set to all ones at run start (as at power-up), so a lane down across
START counts its fall in the new run as well as its bin (sim/tp_link_bench.vhd C16, which fails on
the previous tp_link: falls 0, binned 1).

Host (`hw/jc/host/jc_tp3.py`): ID version 2 = 0x54503302 (version 1 pages, jccard_tp3g, still read,
without these words). The falls words are read again after the down histogram (`page_addrs` ends
with them), so on one snapshot falls >= binned and `open` = falls - binned (0 or 1 per lane on a
version 2 image). `status` prints `JCTP3_RXDIAG`, `JCTP3_LOCKS` and refuses a QPLL lock level of 0;
`soak` sums the diagnostics per core over the runs (`JCTP3_SOAK_RXDIAG`, `JCTP3_SOAK_LOCKS`).

## 2. Runtime GT analog settings (`rtl/jc_tp_top.vhd`)

| host offset | register | fields | reset |
|---|---|---|---|
| 0x080 + 4k (k = 0..7) | GT<k> | 4:0 TXDIFFCTRL, 12:8 TXPRECURSOR, 20:16 TXPOSTCURSOR, 24 RXLPMEN (1 LPM, 0 DFE) | 0x00000018 |

The reset equals what jccard_tp3g tied (`hw/jc/link/aurora_ties.py`: TXDIFFCTRL 11000, cursors 0,
RXLPMEN 0). `hw/jc/card/gen_jc_card.py` (`tp_gt_reset_check`) refuses to generate the block design if
`jc_tp_top`'s reset constants differ from those ties, and no longer creates tie cells for these four
pins (tpl drives them). Each core's value crosses into that core's user clock through two ASYNC_REG
registers initialised to the reset value. A multi-bit write can show a mixed value for one user clock
cycle.

How a host changes them: `jc_tp3.py gt --die A [--cores MASK] [--txdiff N] [--txpre N] [--txpost N]
[--rxlpmen 0|1]` (reads back; refused while the token loop runs). The TX settings act at once. An
RXLPMEN change needs the RX PMA re-initialised: write it, then `jc_tp3.py relink --all` (CTRL
LINK_RST|PMA_INIT, then release), which resets every core of the die; the tool prints
`JCTP3_GT_NEEDS_RELINK`. No per-core RXPMARESET / RXDFELPMRESET path was added (those Aurora ports
stay tied 0).

## 3. Per-quad runtime refclk select: NOT in this build

Not implemented; section 6 lists what was established and the one fact that was not.

## 4. Timing and CDC (`hw/jc/link/jc_link_timing.tcl`)

`jlk_tp_cdc` adds, per core: `gana[k].ana_s1` (aclk -> user clock, the destination period),
`gcore[k].u_dg/dg1` (user clock -> aclk, min period, bus-skewed like the FIFO pointers),
`gcore[k].u_dg/rb_s` (from any clock other than the user clock, optional); per quad
`wl/gq[q].u_lk/lk_s1` and `wl/u_gtgf/lk_s1` (from any clock other than aclk, optional: the sources
are GT / MMCM outputs). `jlk_tp_allowed` names the same first stages. `jlk_tp_bound` gained a `not`
argument (bound the startpoints on clocks other than the given one). `rtl/tp_rx_diag.vhd` is added
to build_card.tcl's TP_2008 list, the mutation script and the OOC harness.

## 5. Sequencer abort recovery and the TP watchdog (`rtl/seq_desc_fetch.vhd`, `rtl/llama_top.vhd`)

Silicon 2026-12-07: after a walker WDOG during a TP exchange plus a host ABORT, neither die issued
step 0 again until a reprogram. Cause (read, then reproduced by the new bench's mutants): the abort
path S_WAIT -> S_ABORT -> S_TOKDONE never acked the unit in flight (u_ack was S_COMPLETE's alone)
and never cleared its armed / done_seen; units hold `done` until acked, and S_ISSUE waits for the
selected unit's `done` to drop, so every later start of that unit stalled. Second case: a VEC_RES3
held at its TP gate for an RX slot the dead run never fills held the D-vec issuer's start forever.

Changes:
- seq_desc_fetch: the unit in flight when S_ABORT exits becomes an ORPHAN. Whenever its raw `done`
  or its captured done_seen is high (at once, or when a late completion arrives) it gets a one-cycle
  `u_ack` and its armed / done_seen / err_seen clear. A new start of that unit clears the flag.
- seq_desc_fetch: generic WDOG_TP and input `wait_tp` (default '0'): while the live job waits on the
  peer die, S_WAIT and S_ABORT use WDOG_TP instead of WDOG_LIMIT. S_ISSUE always uses WDOG_LIMIT.
- llama_top: `tp_wait` = the live job is VEC_RES3 (`tp_v3`) or an A TX job (`tp_a_tx`); WDOG_TP
  generic default 2**30. The TP FLUSH (`tp_flush`, from a host abort until the next token's `go`,
  or any walker error): the VEC_RES3 gate and the A TX hold open, rx_valid and arm_pend clear, the
  slot credit to the wrapper is not pulsed, the residual CRC restarts from 0 and is not compared,
  and an ARGX wait of the dead token ends. The flushed VEC_RES3 runs on whatever its slot holds (the
  aborted token's state is discarded); the walker acks it as an orphan. Requires the host to abort
  BOTH dies and to restart the TP link (START) before the next token (whether tools/jc/jc_loop.py
  aborts both dies on a one-die failure was not checked here); a flush on one die only leaves its residual CRC at 0 against the peer's and the next
  exchange latches `diverge`.
- `rtl/fk33_llama_top.vhd` regenerated by `tools/gen_cardtop.py` (check OK).

WDOG margin (DERIVED). The card's WDOG_LIMIT is 4,000,000 cycles (hw/fk33/gen_fk33_card.py) =
32.0 ms at 125 MHz. MEASURED on silicon 2026-12-07: die B's first TP exchange of a passing run
waited 20-25 ms (jc_loop starts die B's engine one CoE round trip before die A's,
tools/jc/jc_loop.py:1000-1005), and the failing run waited 32.43 ms, i.e. it crossed 4.05M cycles.
WDOG_TP = 2**30 = 1,073,741,824 cycles = 8.59 s at 125 MHz (5.37 s at 200 MHz): 265x the longest
measured wait, and 86x the TP link's T_FATAL (100 ms reset value), which latches fatal on a dead
peer long before the walker would. A TP-gated step that never ends is still bounded (bench T8).

Bench `sim/tb_seq_desc_fetch_abort.vhd` (26 checks), WDOG_LIMIT 300 and WDOG_TP 3000 (scaled):
T1 a unit finishing 1000 cycles after its start with a host ABORT inside the hang, T3 one finishing
inside S_ABORT's window, T5 one that never finishes until released (the flush's stand-in), each
followed by a token that must be CLEAN (steps_done = table length, err 0); T7 a TP wait of 1500
cycles (> WDOG_LIMIT, < WDOG_TP) must be CLEAN; T8 a TP wait of 5000 must end ERR_WDOG and the next
token CLEAN; no u_ack reaches a unit holding no done, no start reaches a busy unit. Mutants: OR1
(no orphan) and OR2 (orphan never acks) fail 11 checks each (T1-T4), WT1 (WDOG_LIMIT in S_WAIT)
fails T7 and T8.

NOT tested by a bench: llama_top's TP flush itself (gate opening, rx_valid / arm_pend / CRC clear
on abort) at the integration level. The existing TP rows (tb_llama_top_tp, pair3, rxrace) show it
changes nothing when no abort happens; no row drives an abort or a walker error during a TP
exchange. That case needs a pair-bench scenario (a link that never delivers one exchange, then a
host abort and a second token on both dies).

## 6. The per-quad refclk select: what was established, what is missing

Established from files (no hardware):
- The board refclk reaches bank 126 MGTREFCLK1 (AC36, in hw/jc/census/jc_qpll_census.xdc) on both
  dies (docs/debugging/2026-11-03_jc-gty-slr1-unpowered-qpll-control.md addendum 2026-11-04).
- IBERT A's generated example (`/mnt/storage/fk33_builds/jc_ibert/A/ex/.../example_jc_ibert_a.v`,
  `ibert_ultrascale_gty...v`): one IBUFDS_GTE4 on MGTREFCLK1_126; QPLL refclk select per quad
  124/125 = 110 (GTSOUTHREFCLK1, from the quad above), 126 = 010 (GTREFCLK1), 127 = 100
  (GTNORTHREFCLK1). IBERT ran QPLL0; for the Aurora cores' QPLL1 the pins are GTSOUTHREFCLK11,
  GTREFCLK11, GTNORTHREFCLK11, all tied 0 in the generated core today (jccard_tp3g
  jcc_aurtp6_0_sim_netlist.v: GTREFCLK01 = the IP's own MGTREFCLK0 buffer, QPLL1REFCLKSEL = 001).
- Implementation shape: an IBUFDS_GTE4 (DONT_TOUCH) in jc_gtg_clk on two new top ports; a REFSEL
  host register in jc_tp_top (3 bits per quad, reset 111 = GTGREFCLK1, today's path) kept by
  DONT_TOUCH; eco_aurora_gtg.tcl connecting each COMMON's QPLL1REFCLKSEL[2:0] to the register bits
  (instead of VCC) and the IBUFDS output to the quad's pin above; build_card.tcl passing the nets
  and accepting a register-driven select; the change applied by CTRL PMA_INIT.

Missing (needs Vivado, not runnable here): how Vivado derives the GT TXOUTCLK / user clocks when
QPLL1REFCLKSEL is driven from fabric flops instead of constants. The TP CDC bounds find each user
clock from a register it clocks and require it to be a GTYE4_CHANNEL TXOUTCLK clock
(jlk_tp_clocks); if Vivado stops deriving the TXOUTCLK clocks (or derives two per channel, one per
refclk), those bounds and audits refuse the build after synthesis or route. Settling it needs a
small out-of-context experiment (one Aurora core, the ECO with a register-driven select, then
report_clocks / get_clocks -of TXOUTCLK) before the card build. Also open (Fable, 2026-12-07): die
1's site-2 branch read 0 counts on 2026-11-04 and pin-fed QPLL locks failed warm; no later record
shows it fixed, so the board path may not lock on die 1 at all. The runtime select is what makes
that survivable (reset value = today's path).
