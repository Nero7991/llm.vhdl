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

See section 6 (what is missing).

## 4. Timing and CDC (`hw/jc/link/jc_link_timing.tcl`)

`jlk_tp_cdc` adds, per core: `gana[k].ana_s1` (aclk -> user clock, the destination period),
`gcore[k].u_dg/dg1` (user clock -> aclk, min period, bus-skewed like the FIFO pointers),
`gcore[k].u_dg/rb_s` (from any clock other than the user clock, optional); per quad
`wl/gq[q].u_lk/lk_s1` and `wl/u_gtgf/lk_s1` (from any clock other than aclk, optional: the sources
are GT / MMCM outputs). `jlk_tp_allowed` names the same first stages. `jlk_tp_bound` gained a `not`
argument (bound the startpoints on clocks other than the given one). `rtl/tp_rx_diag.vhd` is added
to build_card.tcl's TP_2008 list, the mutation script and the OOC harness.
