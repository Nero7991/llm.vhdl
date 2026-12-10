#!/usr/bin/env python3
"""hw/jc/host/jc_tp3.py -- the TP phase 3 link cell's host register page (rtl/jc_tp_top.vhd, host
0x30000) and tp_card_link's counter page, on both Jungle Cat dies, through the broker (plan
docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 9, silicon steps S0-S7).

    jc_tp3.py status --sock S --die A [--die2 B [--ab-mask 0xF] [--ba-mask 0xF]] [--json PATH]
                     [--tp-base 0x30000]
    jc_tp3.py soak   --sock S --die A --die2 B [--ab-mask 0xF] [--ba-mask 0xF] [--positions N]
                     [--duration-s T] [--n-exch 128] [--t-hb-us 2] [--t-rto-us 20]
                     [--t-fatal-us 100000] [--core-rst DIE=MASK ...]
                     [--pulse-core DIE=MASK@AT_S+FOR_S ...] [--mask-at DIE:ab=MASK,ba=MASK@AT_S ...]
                     [--run-timeout-s 600] [--json PATH]
                     [--no-temps] [--no-link-preflight]
    jc_tp3.py relink --sock S --die A [--die2 B [--ab-mask 0xF] [--ba-mask 0xF]]
                     (--all | --cores MASK [--hold | --release])
                     [--hold-s 1.0] [--wait-s 10] [--force]
    jc_tp3.py gt     --sock S --die A [--die2 B] [--cores 0xFF] [--txdiff N] [--txpre N]
                     [--txpost N] [--rxlpmen 0|1]

EVERY ADDRESS AND BIT here is rtl/jc_tp_top.vhd's (the header's map and its read/write decode) or
rtl/tp_card_link.vhd's (the counter page `cpage`, the lane channel generics, the werr bits) or
rtl/tp_link.vhd's (the histogram edges); test_jc_tp3.py parses those files and asserts this
module's tables equal them, with a shifted-address mutant that must fail.

status  read-only.  Per die: the register page (ID, GEN, ROLE, EPOCH, masks, CORE_RST, timers in
        cycles and us, ROW_BASE, STATUS decoded, DIV_KEY, LINK, TXPOL) and the counter page decoded.
        Lines: ^JCTP3_STATUS die=D ..., ^JCTP3_LINK_OK / ^JCTP3_LINK_DOWN die=D ... (with --die2 the
        lanes that must be up are the pair's a run will configure: --die role 0, --die2 role 1,
        --ab-mask / --ba-mask; with one die, its own ROLE and masks), and ^JCTP3_STATUS_OK or
        ^JCTP3_STATUS_BAD <why> (a latched fatal / peer_abort / proto_err / ord_err / wrap_err /
        diverge / err_tp, a lane down, gtg unlocked, an RX FIFO overflow flag, or no page).
soak    S1-S3: the engine idle, tp_card_link's SOAK mode on both dies (PRBS-31 messages through
        the gearbox, tp_link and the copy engine; the receiver regenerates and checks).  Each run:
        CTRL clear, ROLE (die 0 / die 1), one fresh EPOCH (the same on both dies: the checker
        regenerates the peer's stream from its own latched epoch), the masks (--ab-mask = die 0
        TX_EN and die 1 RX_EN; --ba-mask = die 1 TX_EN and die 0 RX_EN), CORE_RST, the timers,
        SOAK_N, all read back; then START|SOAK on die 1 and die 0, proved by the latched epoch
        (counter page word 15) and STATUS running/ready; then polls both until soak_done.  Runs
        repeat with a new epoch until --duration-s has elapsed (at least one).  A run PASSES only
        if both dies show soak_done, none of the refusal bits, c_soak_bad 0, c_soak_ok equal to
        the PEER's c_soak_tx, and c_soak_ok = positions x (N_EXCH + 1) (N_EXCH: --n-exch, the
        jc_tp_top generic's default 128 unless the card overrides it).  Per RX lane over all runs:
        CRC fails, committed chunks, `crc_per_commit` (CRC fails / committed chunks, the plan's
        per-lane BER figure) and `ber_est` (ESTIMATE: one bit error per failed chunk, over
        committed chunk bits = chunk beats x 64), falls, dups, stales, dn_coinc and the down
        histogram; per TX lane frames, data, resent, acks, falls; per die the exchange-time
        histogram (tp_link EX_EDGES, us) and its max.  Die temperatures before and after (broker
        telemetry; never part of the verdict).  ^JCTP3_SOAK_PASS / ^JCTP3_SOAK_FAIL <why>.
        --core-rst DIE=MASK holds those cores in reset for the whole soak (S3: die A's RX cores);
        --pulse-core DIE=MASK@AT+FOR sets them AT seconds into each run and releases them FOR
        seconds later (S2).  --mask-at DIE:ab=MASK,ba=MASK@AT takes lanes out AT seconds into each
        run, from DIE's side (new masks, subsets of --ab-mask / --ba-mask): TX_EN / RX_EN are latched
        at START, so it holds the cores of the removed lanes in reset to the run's end (the contract
        and its RTL lines are at parse_mask_at); each rewrite is a ^JCTP3_SOAK_MASK line and a
        `mask_events` entry in the json (time, die, old and new masks and CORE_RST, both dies'
        snapshots before and after).  --txpol DIE=MASK writes that die's TXPOL (bit k inverts core k's TX
        polarity, GT channel 2k) in each run's configuration; without it TXPOL is left as it is (reset
        0, the MEASURED lane map's polarity on all eight lanes, or a relink --txpol value).
relink  per-core resets.  --cores MASK on each named die: CORE_RST |= MASK, --hold-s, then
        CORE_RST &= ~MASK (--hold leaves them set; --release only clears).  --all: the Aurora
        reset of every core (CTRL LINK_RST|PMA_INIT 2 s, LINK_RST 1 s, then clear; SOAK kept),
        jc_relink.py's 2026-12-03 sequence on this page.  Then polls each die's LINK until the
        lanes are up (--wait-s): with --die2 the pair's lanes as in `status`, with one die the
        lanes its own ROLE and masks name.  ^JCTP3_RELINK_DONE / _HELD / _FAIL.
        Refused (nothing written) on a die whose token loop is RUNNING unless --force.  --txpol
        DIE=MASK writes (and reads back) that die's TXPOL first, so the reset retrains on it.

gt      (jccard_tp3h, ID version 2) the per-core GT analog settings GT0..GT7 (0x080 + 4k): with no
        value given, reads and prints them; with values, writes the named fields on the --cores of
        each die and reads back.  TXDIFFCTRL / TXPRECURSOR / TXPOSTCURSOR act at once; an RXLPMEN
        change takes effect only after the RX PMA is re-initialised: the command prints
        ^JCTP3_GT_NEEDS_RELINK and the host runs `relink --all` (CTRL PMA_INIT).  Refused while a
        token loop runs (unless --force).  ^JCTP3_GT die=D core=K txdiff=.. per core, ^JCTP3_GT_DONE.

RX DIAGNOSTICS (jccard_tp3h, ID version 2; rtl/tp_card_link.vhd header): counter page words 224 + 4k
per core k (rx_hard_err rises, rx_lane_up falls, rx_soft_err cycles, gt_rxbufstatus(2) rises) and
word 23 (per quad QPLL lock fell since START and its level, the GTG MMCM's LOCKED fell and level).
status prints them (^JCTP3_RXDIAG, ^JCTP3_LOCKS); soak sums them per core over the runs
(^JCTP3_SOAK_RXDIAG).  A version 1 page (jccard_tp3g) has none: they are not read there.
THE READ SKEW (2026-12-07, s6_linkdown_analysis.md section 5): the page is read word by word while
the link runs, so the RX falls words are read AGAIN after the down histogram (page_addrs ends with
them): falls >= binned on the same snapshot, and `open` = falls - binned is the number of downs
still open (0 or 1 per lane; on a version 1 image a lane down across START can make it -1).

A broker client like tools/jc/jc_loop.py (one client at a time).  NO direct hardware access: a
real run drives the card and is the main session's or Oren's (CLAUDE.md).
"""
import argparse, json, os, random, re, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tools", "jc"))
sys.path.insert(0, os.path.join(REPO, "tools"))
import jc_loop as L  # noqa: E402

# ---------------------------------------------------------------- rtl/jc_tp_top.vhd (header)
TP_BASE = 0x30000
REG = dict(ID=0x000, GEN=0x004, CTRL=0x008, ROLE=0x00C, EPOCH=0x010, TX_EN=0x014, RX_EN=0x018,
           CORE_RST=0x01C, T_HB=0x020, T_RTO=0x024, T_FATAL=0x028, SOAK_N=0x02C, ROW_BASE=0x030,
           STATUS=0x034, DIV_KEY=0x038, CP_ADDR=0x03C, CP_DATA=0x040, LINK=0x044, TXPOL=0x048,
           **{"GT%d" % k: 0x080 + 4 * k for k in range(8)})
RW = frozenset(["CTRL", "ROLE", "EPOCH", "TX_EN", "RX_EN", "CORE_RST", "T_HB", "T_RTO", "T_FATAL",
                "SOAK_N", "ROW_BASE", "CP_ADDR", "TXPOL"] + ["GT%d" % k for k in range(8)])
# GT<k> (jccard_tp3h): core k's GT analog settings; reset = jccard_tp3g's tied values
GT_FIELD = dict(txdiff=(0, 5), txpre=(8, 5), txpost=(16, 5), rxlpmen=(24, 1))    # name: (lsb, width)
GT_MASK = 0x011F1F1F
GT_RESET = 0x00000018                     # TXDIFFCTRL 11000, cursors 0, RXLPMEN 0 (DFE)
# TXPOL (bit k = core k's gt_txpolarity, GT channel 2k) resets to 0: the MEASURED lane map
# (docs/debugging/2026-12-04_jc-lane-map-after-cap-rework.md) is polarity 0 on all eight lanes and
# both dies.  configure() leaves TXPOL as it is (the reset, or what `relink --txpol` set) unless
# given a value (soak --txpol DIE=MASK); every snapshot records it.
TXPOL_RESET = 0
ID_MAGIC = 0x54503304                     # ID_V: "TP", 3, version 4 (sub-ms down-histogram edges, 2026-12-10)
# every page version this tool reads: version 1 (jccard_tp3g) has no GT registers and no RX diagnostics;
# version 2 (jccard_tp3h) has no LINK DIAG counters (outages, lane_dn edges, resend causes)
# version 3 (jccard_x1) has the old down-histogram edges (DN_EDGES_V3)
ID_VERSIONS = {0x54503301: 1, 0x54503302: 2, 0x54503303: 3, 0x54503304: 4}
CTRL_BIT = dict(START=0, SOAK=1, LINK_RST=2, PMA_INIT=3)
STATUS_BIT = dict(running=0, ready=1, fatal=2, peer_abort=3, proto_err=4, ord_err=5, wrap_err=6,
                  soak_done=7, diverge=8, err_tp=9, gtg_locked=10)
# the latches a run refuses on (plan Task 9: TP_DIVERGE / FATAL / PEER_ABORT / the wrapper's
# error latch, whose bit 6 is the RX lane FIFO overflow; ruling: proto_err, ord_err and err_tp too)
REFUSE = ("fatal", "peer_abort", "proto_err", "ord_err", "wrap_err", "diverge", "err_tp")
# RTL reset values of the timers, in microseconds (r_t_hb 2 * CLK_MHZ, r_t_rto 20 *, r_t_fatal 100000 *)
T_RESET_US = dict(T_HB=2, T_RTO=20, T_FATAL=100000)
EPOCH_BITS, SOAK_N_BITS, CP_ADDR_BITS = 8, 17, 8
N_EXCH_DEFAULT = 128                      # jc_tp_top generic N_EXCH (gen_jc_card does not set it)

# ---------------------------------------------------------------- rtl/tp_card_link.vhd
TX_CH = {0: (0, 2, 4, 6, 1, 3, 5), 1: (12, 14, 8, 10, 9, 11, 13)}   # TX_CH0 / TX_CH1
RX_CH = {0: (12, 14, 8, 10, 9, 11, 13), 1: (0, 2, 4, 6, 1, 3, 5)}   # RX_CH0 / RX_CH1
CP_MAGIC = 0x54434C31                     # "TCL1", counter page word 0
# counter page word 1 (the wrapper's status word)
CPS_BIT = dict(running=0, ready=1, fatal=2, peer_abort=3, proto_err=4, ord_err=5, cfg_err=6,
               role=7, soak=8, soak_done=9, tx_idle=10, wrap_err=11)
CPS_OVF_LSB = 16                          # bits NCORE+15:16: per-core RX overflow (s_ovf), sticky to rst
# words 3..21 (single 32-bit counters and fields)
CP_WORD = dict(rto=3, hb=4, failover=5, proto=6, third_cu=7, msg_tx=8, msg_rx=9, ex_max=10,
               ord_err=11, argx_tx=12, argx_rx=13, fatal_key=14, fatal_bm=15, fatal_lanes=16,
               lag_max=17, copies=18, soak_ok=19, soak_bad=20, soak_tx=21, werr=22)
CP_EXH = 24                               # 24..31 exchange-time histogram
CP_TX, CP_RX, CP_DNH, CP_STRIDE = 32, 96, 160, 8
# jccard_tp3h (version 2): the lock flags word and the per-core RX diagnostics
CP_LOCK = 23
LOCK_BIT = dict(qpll_fell=0, qpll_lvl=8, gtg_fell=16, gtg_lvl=17)   # qpll_*: 4 bits, bit q = quad q
CP_DIAG, DIAG_STRIDE = 224, 4
DIAG_FIELDS = ("hard_err", "lane_up_falls", "soft_err_cycles", "rxbuf_err")
TX_FIELDS = ("frames", "data", "resent", "acks", "falls", "dn_coinc")
# version 3 (LINK DIAG, rtl/tp_link.vhd header): TX lane field 6, and die-wide words in the slots of
# lane 7 (no shape has it: TP_MAX_LANES = 7).  *_cyc / *_max in clk cycles; the decode adds *_us.
TX_FIELDS3 = TX_FIELDS + ("dn_edges",)
CP_WORD3 = dict(rxdn_n=88, rxdn_cyc=89, rxdn_max=90, txdn_n=91, txdn_cyc=92, txdn_max=93,
                rs_rto=94, rs_failover=95, rs_reup=152, rs_txdrop=153)
RX_FIELDS = ("falls", "crc", "commit", "dup", "stale", "dn_coinc")
WERR_BIT = dict(tap_overrun=0, done_without_tap=1, gearbox_incomplete=2, arm_overflow=3,
                free_without_copy=4, role_changed_running=5, rx_fifo_overflow=6,
                argx_while_pending=7)

# ---------------------------------------------------------------- rtl/tp_link.vhd
DN_EDGES = (50, 250, 500, 750, 1000, 1800, 2600)   # us: the per-RX-lane down-duration bins (version 4)
DN_EDGES_V3 = (1, 4, 16, 100, 1000, 10000, 100000)  # us: the same bins on page versions 1-3


def dn_edges(version):
    """The RX down histogram's edges a page of this version was binned with."""
    return DN_EDGES if version >= 4 else DN_EDGES_V3
EX_EDGES = (1, 4, 16, 64, 256, 1024, 10000)       # us: the exchange-time bins


def bin_names(edges):
    return ["lt%dus" % e for e in edges] + ["ge%dus" % edges[-1]]


def bits_set(v, table):
    return [n for n, b in sorted(table.items(), key=lambda x: x[1]) if v >> b & 1]


def decode_status(v):
    return {n: v >> b & 1 for n, b in STATUS_BIT.items()}


def decode_gen(v):
    lo = v & 0xFFFF
    return dict(n_tx=lo & 0xF, n_rx=(lo >> 4) & 0xF, ncore=(lo >> 8) & 0xFF, clk_mhz=v >> 16)


def decode_link(v):
    return dict(tx_up=v & 0xFF, rx_up=(v >> 8) & 0xFF, core_rst=(v >> 16) & 0xFF)


def decode_key(k):
    """tp_link_pkg tp_key: pos << 9 | blk << 2 | slot; the ordinal tp_link checks is 2*blk+slot."""
    return dict(key="%#010x" % k, pos=k >> 9, blk=(k >> 2) & 0x7F, slot=k & 3)


def lane_cores(role, n, mask, tx):
    """[(lane, channel, core)] of the enabled lanes (core k sits on GT channel 2k)."""
    ch = (TX_CH if tx else RX_CH)[role]
    return [(i, ch[i], ch[i] // 2) for i in range(n) if mask >> i & 1]


def link_missing(role, n_tx, n_rx, tx_en, rx_en, link):
    """The enabled lanes whose core is not up on this die, as 'tx0(ch0,core0)' names."""
    lk = decode_link(link)
    miss = ["tx%d(ch%d,core%d)" % (i, c, k) for i, c, k in lane_cores(role, n_tx, tx_en, True)
            if not lk["tx_up"] >> k & 1]
    miss += ["rx%d(ch%d,core%d)" % (i, c, k) for i, c, k in lane_cores(role, n_rx, rx_en, False)
             if not lk["rx_up"] >> k & 1]
    return miss


def falls_addrs(n_tx, n_rx):
    """The TX and RX falls words (read again at the end of a page: THE READ SKEW, header)."""
    return ([CP_TX + CP_STRIDE * i + TX_FIELDS.index("falls") for i in range(n_tx)]
            + [CP_RX + CP_STRIDE * i + RX_FIELDS.index("falls") for i in range(n_rx)])


def page_addrs(n_tx, n_rx, version=3, ncore=8):
    """Every counter page word the map defines for this shape (unmapped words read 0), in read
    order; the falls words come again LAST (a later read of an address replaces the earlier)."""
    a = list(range(0, 23)) + list(range(CP_EXH, CP_EXH + 8))
    txf = TX_FIELDS3 if version >= 3 else TX_FIELDS
    a += [CP_TX + CP_STRIDE * i + f for i in range(n_tx) for f in range(len(txf))]
    a += [CP_RX + CP_STRIDE * i + f for i in range(n_rx) for f in range(len(RX_FIELDS))]
    a += [CP_DNH + CP_STRIDE * i + b for i in range(n_rx) for b in range(8)]
    if version >= 2:
        a += [CP_LOCK] + [CP_DIAG + DIAG_STRIDE * k + f for k in range(ncore) for f in range(len(DIAG_FIELDS))]
    if version >= 3:
        a += list(CP_WORD3.values())
    return a + falls_addrs(n_tx, n_rx)


def decode_locks(v, nq=4):
    m = (1 << nq) - 1
    return dict(qpll_fell=(v >> LOCK_BIT["qpll_fell"]) & m, qpll_lvl=(v >> LOCK_BIT["qpll_lvl"]) & m,
                gtg_fell=(v >> LOCK_BIT["gtg_fell"]) & 1, gtg_lvl=(v >> LOCK_BIT["gtg_lvl"]) & 1)


def decode_gt(v):
    return {n: (v >> l) & ((1 << w) - 1) for n, (l, w) in GT_FIELD.items()}


def encode_gt(old, **fields):
    v = old & GT_MASK
    for n, x in fields.items():
        if x is None:
            continue
        l, w = GT_FIELD[n]
        if not 0 <= x < (1 << w):
            raise ValueError("GT %s %d does not fit %d bits" % (n, x, w))
        v = (v & ~(((1 << w) - 1) << l)) | (x << l)
    return v


def decode_page(w, n_tx, n_rx, clk_mhz, role=None, version=1, ncore=8):
    """The counter page (dict addr -> word) as named fields. Lane entries carry their channel
    and core when the die's role is known.  version >= 2: the lock flags and per-core RX
    diagnostics too (each RX lane also carries its core's)."""
    s1 = w.get(1, 0)
    d = dict(magic_ok=w.get(0) == CP_MAGIC, magic="%#010x" % w.get(0, 0),
             status={n: s1 >> b & 1 for n, b in CPS_BIT.items()},
             rx_fifo_overflow_cores=(s1 >> CPS_OVF_LSB) & 0xFF)
    s2 = w.get(2, 0)
    d["shape"] = dict(n_tx=s2 & 0xF, n_rx=(s2 >> 4) & 0xF, nck=(s2 >> 8) & 0xF, tpng=s2 >> 16)
    for n, a in CP_WORD.items():
        d[n] = w.get(a, 0)
    fb = d.pop("fatal_bm")
    d["fatal_txbm"], d["fatal_rxbm"], d["epoch"] = fb & 0xFF, (fb >> 8) & 0xFF, (fb >> 16) & 0xFF
    d["fatal_lanes"] &= 0xFFFFFF
    d["fatal_key"] = decode_key(d["fatal_key"])
    d["werr"] &= 0xFF
    d["werr_names"] = bits_set(d["werr"], WERR_BIT)
    d["ex_hist"] = dict(zip(bin_names(EX_EDGES), [w.get(CP_EXH + i, 0) for i in range(8)]))
    d["ex_max_us"] = round(d["ex_max"] / clk_mhz, 3) if clk_mhz else None
    tx, rx = [], []
    for i in range(n_tx):
        e = {f: w.get(CP_TX + CP_STRIDE * i + k, 0) for k, f in enumerate(TX_FIELDS3 if version >= 3 else TX_FIELDS)}
        e["lane"] = i
        if role is not None:
            e["ch"] = TX_CH[role][i]; e["core"] = TX_CH[role][i] // 2
        tx.append(e)
    for i in range(n_rx):
        e = {f: w.get(CP_RX + CP_STRIDE * i + k, 0) for k, f in enumerate(RX_FIELDS)}
        e["lane"] = i
        e["dn_hist"] = dict(zip(bin_names(dn_edges(version)), [w.get(CP_DNH + CP_STRIDE * i + b, 0) for b in range(8)]))
        e["open"] = e["falls"] - sum(e["dn_hist"].values())
        if role is not None:
            e["ch"] = RX_CH[role][i]; e["core"] = RX_CH[role][i] // 2
        rx.append(e)
    d["tx_lanes"], d["rx_lanes"] = tx, rx
    d["version"] = version
    if version >= 2:
        d["locks"] = decode_locks(w.get(CP_LOCK, 0), (ncore + 1) // 2)
        d["rx_diag"] = [dict(core=k, **{f: w.get(CP_DIAG + DIAG_STRIDE * k + j, 0)
                                        for j, f in enumerate(DIAG_FIELDS)}) for k in range(ncore)]
        for e in rx:
            if "core" in e:
                e["diag"] = {f: d["rx_diag"][e["core"]][f] for f in DIAG_FIELDS}
    if version >= 3:
        x = {n: w.get(a, 0) for n, a in CP_WORD3.items()}
        for k in ("rxdn", "txdn"):
            for f in ("cyc", "max"):
                x["%s_%s_us" % (k, f)] = round(x["%s_%s" % (k, f)] / clk_mhz, 3) if clk_mhz else None
        d["link_diag"] = x
    return d


# ---------------------------------------------------------------- broker access
class Tp:
    """One die's page through a jc_loop.Broker. Reads are retried on WindowUnknown (side-effect
    free; CP_DATA only reflects CP_ADDR); every RW register but CTRL holds an absolute value, so a
    WindowUnknown write is written again; CTRL (START is a pulse) is never retried."""
    def __init__(s, br, name, base=TP_BASE):
        s.br, s.name, s.base = br, name, base

    def rd(s, reg):
        return s.br.call({"die": s.name, "op": "rd32", "off": s.base + REG[reg]})["val"]

    def wr(s, reg, val):
        if reg not in RW:
            raise ValueError("%s is read-only" % reg)
        if reg == "CTRL":
            raise ValueError("CTRL carries the START pulse: use Tp.ctrl()")
        s.br.call({"die": s.name, "op": "wr32", "off": s.base + REG[reg], "val": val & 0xFFFFFFFF},
                  retry_write=True)

    def wr_check(s, reg, val, mask=0xFFFFFFFF):
        s.wr(reg, val)
        got = s.rd(reg)
        if got & mask != val & mask:
            raise RuntimeError("die %s: TP %s reads back %#x, wrote %#x" % (s.name, reg, got & mask, val & mask))

    def ctrl(s, val, landed=None):
        """One CTRL write. On WindowUnknown `landed()` (if given) judges it by read-back; a
        write with no START bit is simply written again (SOAK/LINK_RST/PMA_INIT are levels)."""
        req = {"die": s.name, "op": "wr32", "off": s.base + REG["CTRL"], "val": val & 0xF}
        try:
            s.br.call(req, retry_write=not val & 1)
        except L.WindowUnknown:
            if landed is None or not landed():
                raise RuntimeError("die %s: TP CTRL %#x answered WindowUnknown and the read-back does "
                                   "not show it landed; not retried" % (s.name, val))
            print("jc_tp3: die %s TP CTRL %#x answered WindowUnknown; read-back shows it landed" % (s.name, val))

    def page(s, addrs):
        w = {}
        for a in addrs:
            s.wr("CP_ADDR", a)
            w[a] = s.br.call({"die": s.name, "op": "rd32", "off": s.base + REG["CP_DATA"]})["val"]
        return w


def snapshot(tp, role=None, with_page=True, intent=None):
    """Everything readable on one die's page, decoded. role None: read ROLE. `intent` (role,
    tx_en, rx_en) names the lanes that must be up instead of the die's registers (a pair about to
    be configured: after a reset both dies read ROLE 0)."""
    r = {k: tp.rd(k) for k in ("ID", "GEN", "CTRL", "ROLE", "EPOCH", "TX_EN", "RX_EN", "CORE_RST",
                               "T_HB", "T_RTO", "T_FATAL", "SOAK_N", "ROW_BASE", "STATUS", "DIV_KEY",
                               "LINK", "TXPOL")}
    ver = ID_VERSIONS.get(r["ID"], 0)
    if ver >= 2:
        r.update({"GT%d" % k: tp.rd("GT%d" % k) for k in range(8)})
    g = decode_gen(r["GEN"])
    rl = r["ROLE"] & 1 if role is None else role
    out = dict(die=tp.name, id_ok=ver > 0, id="%#010x" % r["ID"], version=ver, gen=g, role=rl,
               regs={k: v for k, v in r.items()}, status=decode_status(r["STATUS"]),
               status_set=bits_set(r["STATUS"], STATUS_BIT), link=decode_link(r["LINK"]),
               div_key=decode_key(r["DIV_KEY"]),
               timers_us={k: (round(r[k] / g["clk_mhz"], 3) if g["clk_mhz"] else None)
                          for k in ("T_HB", "T_RTO", "T_FATAL")})
    lr, lt, lx = intent if intent is not None else (rl, r["TX_EN"], r["RX_EN"])
    out["lanes_missing"] = link_missing(lr, g["n_tx"], g["n_rx"], lt, lx, r["LINK"])
    out["link_reads"] = 1
    for k in range(1, LINK_SAMPLES):             # a transient fall is not a down lane (see preflight)
        if not out["lanes_missing"]:
            break
        time.sleep(LINK_GAP_S)
        r["LINK"] = tp.rd("LINK")
        out["link_reads"] = k + 1
        out["lanes_missing"] = link_missing(lr, g["n_tx"], g["n_rx"], lt, lx, r["LINK"])
    out["regs"]["LINK"], out["link"] = r["LINK"], decode_link(r["LINK"])
    out["lanes_from"] = "intent" if intent is not None else "registers"
    if ver >= 2:
        out["gt"] = {k: decode_gt(r["GT%d" % k]) for k in range(g["ncore"] or 8)}
    if with_page and out["id_ok"]:
        w = tp.page(page_addrs(g["n_tx"], g["n_rx"], ver, g["ncore"] or 8))
        out["page"] = decode_page(w, g["n_tx"], g["n_rx"], g["clk_mhz"], rl, ver, g["ncore"] or 8)
        out["page_raw"] = {str(a): v for a, v in sorted(w.items())}
    return out


def refusals(snap):
    """The reasons a snapshot is not clean (latched errors, overflow flags), [] if none."""
    why = ["%s" % n for n in REFUSE if snap["status"][n]]
    p = snap.get("page")
    if p is not None:
        if "wrap_err" in why and p["werr_names"]:
            why[why.index("wrap_err")] = "wrap_err(%s)" % ",".join(p["werr_names"])
        if p["rx_fifo_overflow_cores"]:
            why.append("rx_fifo_overflow_cores=%#x" % p["rx_fifo_overflow_cores"])
    if snap["status"]["diverge"]:
        why.append("div_key=%(key)s(pos=%(pos)d,blk=%(blk)d,slot=%(slot)d)" % snap["div_key"])
    return why


LINK_SAMPLES, LINK_GAP_S = 10, 0.02    # preflight: a lane must stay down ~180 ms to refuse


def preflight(tp, role, tx_en, rx_en, shape=None):
    """Read-only, before anything is written: the page exists (ID), GEN has a shape that fits the
    masks (and equals `shape` when given), gtg is locked, no RX overflow flag is latched (it
    clears only on the card's reset and would make the run fatal at once), and every lane the
    role and masks enable is up. Returns (gen, None) or (gen, why)."""
    i = tp.rd("ID")
    if i not in ID_VERSIONS:
        return None, ("die %s has no TP3 link page at %#x (ID %#010x, want one of %s): not a JC_TP_LINK "
                      "bitstream" % (tp.name, tp.base, i, ",".join("%#010x" % x for x in sorted(ID_VERSIONS))))
    g = decode_gen(tp.rd("GEN"))
    if shape is not None and g != shape:
        return g, "die %s GEN %s differs from die's %s" % (tp.name, g, shape)
    if tx_en >> g["n_tx"] or rx_en >> g["n_rx"] or not tx_en or not rx_en:
        return g, ("die %s masks TX %#x RX %#x do not fit N_TX %d N_RX %d (or enable no lane)"
                   % (tp.name, tx_en, rx_en, g["n_tx"], g["n_rx"]))
    st = tp.rd("STATUS")
    if not st >> STATUS_BIT["gtg_locked"] & 1:
        return g, "die %s gtg_locked 0 (STATUS %#x): the GT reference MMCM is unlocked" % (tp.name, st)
    w = tp.page([1])
    ovf = (w[1] >> CPS_OVF_LSB) & 0xFF
    if ovf:
        return g, ("die %s RX lane FIFO overflow latched on cores %#x (clears only on the card's reset; a "
                   "START now goes fatal at once)" % (tp.name, ovf))
    # A lane that is down at one read may be inside a transient fall (silicon 2026-12-08: die A
    # ch12/ch14 fall 15-20 times a second at idle, each down 0.1-10 ms; a one-shot check refused S5
    # input_r2). Refuse only when the lanes stay down across LINK_SAMPLES reads LINK_GAP_S apart, and
    # report the value the decision was made on.
    for k in range(LINK_SAMPLES):
        lv = tp.rd("LINK")
        miss = link_missing(role, g["n_tx"], g["n_rx"], tx_en, rx_en, lv)
        if not miss:
            return g, None
        if k + 1 < LINK_SAMPLES:
            time.sleep(LINK_GAP_S)
    return g, ("die %s lanes not up: %s (LINK %#x, %d reads over %.0f ms); run jc_tp3.py relink"
               % (tp.name, " ".join(miss), lv, LINK_SAMPLES, 1e3 * LINK_GAP_S * (LINK_SAMPLES - 1)))


def pick_epoch(tps, want=None):
    """A fresh 8-bit epoch (non-zero) that differs from the one latched on every die (counter page
    word 15 bits 23:16), so the latched epoch proves a START landed."""
    latched = {(t.page([CP_WORD["fatal_bm"]])[CP_WORD["fatal_bm"]] >> 16) & 0xFF for t in tps}
    if want is not None:
        if want in latched or not 0 < want < 256:
            raise ValueError("epoch %d is 0, out of range, or already latched on a die (%s)" % (want, sorted(latched)))
        return want
    while True:
        e = random.randint(1, 255)
        if e not in latched:
            return e


def configure(tp, role, epoch, tx_en, rx_en, core_rst, timers, row_base, soak_n=0, soak=False,
              txpol=None):
    """Every configuration register written and read back, CTRL first (SOAK as asked, no START,
    LINK_RST / PMA_INIT released)."""
    tp.ctrl(CTRL_BIT_V("SOAK") if soak else 0)
    if (tp.rd("CTRL") >> CTRL_BIT["SOAK"]) & 1 != int(soak):
        raise RuntimeError("die %s: TP CTRL SOAK does not read back %d" % (tp.name, int(soak)))
    tp.wr_check("ROLE", role, 1)
    tp.wr_check("EPOCH", epoch, 0xFF)
    tp.wr_check("TX_EN", tx_en, 0xFF)
    tp.wr_check("RX_EN", rx_en, 0xFF)
    tp.wr_check("CORE_RST", core_rst, 0xFF)
    for k in ("T_HB", "T_RTO", "T_FATAL"):
        tp.wr_check(k, timers[k])
    tp.wr_check("SOAK_N", soak_n, (1 << SOAK_N_BITS) - 1)
    tp.wr_check("ROW_BASE", row_base)
    if txpol is not None:
        tp.wr_check("TXPOL", txpol, 0xFF)


def CTRL_BIT_V(*names):
    v = 0
    for n in names:
        v |= 1 << CTRL_BIT[n]
    return v


def start(tp, epoch, soak=False, ready_s=2.0):
    """START (with SOAK as configured). Proof that it landed: the counter page's latched epoch
    reads `epoch` (pick_epoch chose one no die held), STATUS running, then ready within ready_s
    (the scrub, 2 x TPNG cycles)."""
    def latched():
        return (tp.page([CP_WORD["fatal_bm"]])[CP_WORD["fatal_bm"]] >> 16) & 0xFF == epoch
    tp.ctrl(CTRL_BIT_V("START", "SOAK") if soak else CTRL_BIT_V("START"), latched)
    if not latched():
        raise RuntimeError("die %s: TP START did not latch epoch %d" % (tp.name, epoch))
    t0 = time.time()
    while True:
        st = tp.rd("STATUS")
        if st & 3 == 3:
            return
        if time.time() - t0 > ready_s:
            raise RuntimeError("die %s: TP not running and ready %.1f s after START (STATUS %#x)"
                               % (tp.name, ready_s, st))
        time.sleep(0.01)


def timers_cycles(clk_mhz, us):
    return {k: max(1, int(round(us[k] * clk_mhz))) for k in ("T_HB", "T_RTO", "T_FATAL")}


# ---------------------------------------------------------------- temperatures (Oren 2026-12-03)
def temps_begin(br):
    """The broker telemetry mark before a run (one fresh sample): (seq, None) or (None, why)."""
    return L.temps_mark(br)


def temps_end(br, mark, why, prefix, run, dies):
    """(lines, record): one <prefix>_TEMP summary line per die (tools/jc/jc_temps.summary) and a
    record of each die's SLR temperatures in the first and the last sample (before / after).
    Never raises: telemetry never changes a verdict."""
    from jc import jc_temps
    samples = []
    if mark is not None:
        try:
            r = br.raw({"op": "telemetry", "since": mark, "now": True})
            if r.get("ok"):
                samples = r.get("samples") or []
            else:
                why = r.get("err", "telemetry op failed")
        except Exception as e:
            why = "%s: %s" % (type(e).__name__, e)
    reason = why or (None if samples else "no samples")
    lines, rec = [], {}
    for d in dies:
        lines.append(jc_temps.summary(prefix, run, d, samples, unavailable=reason))
        g = [((s.get("dies") or {}).get(d) or {}) for s in samples if s.get("ok")]
        g = [x for x in g if x.get("slr0_temp") is not None or x.get("slr1_temp") is not None]
        rec[d] = dict(before={k: g[0].get(k) for k in ("slr0_temp", "slr1_temp")} if g else None,
                      after={k: g[-1].get(k) for k in ("slr0_temp", "slr1_temp")} if g else None,
                      samples=len(g), unavailable=reason)
    return lines, rec


# ---------------------------------------------------------------- commands
def pair_intent(a):
    """With --die2: {die: (role, TX_EN, RX_EN)} of the pair a run will configure (die 0 role 0,
    die 1 role 1, --ab-mask / --ba-mask); None for one die (its own registers then)."""
    if not a.die2:
        return None
    return {a.die: (0, a.ab_mask, a.ba_mask), a.die2: (1, a.ba_mask, a.ab_mask)}


def print_link_diag(pfx, n, p):
    """The version 3 LINK DIAG lines: whole-direction outages, resend causes, lane_dn edges."""
    x = p["link_diag"]
    print("%sOUTAGE die=%s rxdn_n=%d rxdn_cyc=%d rxdn_us=%s rxdn_max_us=%s txdn_n=%d txdn_cyc=%d txdn_us=%s "
          "txdn_max_us=%s" % (pfx, n, x["rxdn_n"], x["rxdn_cyc"], x["rxdn_cyc_us"], x["rxdn_max_us"], x["txdn_n"],
                              x["txdn_cyc"], x["txdn_cyc_us"], x["txdn_max_us"]))
    rs = sum(e["resent"] for e in p["tx_lanes"])
    print("%sRESEND die=%s resent=%d rto=%d failover=%d reup=%d txdrop=%d unattributed=%d"
          % (pfx, n, rs, x["rs_rto"], x["rs_failover"], x["rs_reup"], x["rs_txdrop"],
             rs - x["rs_rto"] - x["rs_failover"] - x["rs_reup"] - x["rs_txdrop"]))
    print("%sDNEDGE die=%s %s" % (pfx, n, " ".join("lane%d=%d" % (e["lane"], e["dn_edges"]) for e in p["tx_lanes"])))


def cmd_status(a, br):
    names = [a.die] + ([a.die2] if a.die2 else [])
    intent = pair_intent(a)
    snaps, bad = [], []
    for n in names:
        tp = Tp(br, n, a.tp_base)
        s = snapshot(tp, intent=intent[n] if intent else None)
        snaps.append(s)
        if not s["id_ok"]:
            bad.append("die %s has no TP3 page (ID %s)" % (n, s["id"]))
            print("JCTP3_STATUS die=%s id=%s page=absent" % (n, s["id"]))
            continue
        g, st = s["gen"], s["status"]
        print("JCTP3_STATUS die=%s role=%d epoch=%d clk_mhz=%d n_tx=%d n_rx=%d ncore=%d tx_en=%#x rx_en=%#x "
              "core_rst=%#x t_hb_us=%s t_rto_us=%s t_fatal_us=%s row_base=%d running=%d ready=%d "
              "soak=%d soak_done=%d gtg_locked=%d latched=%s"
              % (n, s["role"], s["regs"]["EPOCH"] & 0xFF, g["clk_mhz"], g["n_tx"], g["n_rx"], g["ncore"],
                 s["regs"]["TX_EN"], s["regs"]["RX_EN"], s["regs"]["CORE_RST"], s["timers_us"]["T_HB"],
                 s["timers_us"]["T_RTO"], s["timers_us"]["T_FATAL"], s["regs"]["ROW_BASE"], st["running"],
                 st["ready"], s["regs"]["CTRL"] >> 1 & 1, st["soak_done"], st["gtg_locked"],
                 ",".join(refusals(s)) or "none"))
        p = s["page"]
        print("JCTP3_COUNTERS die=%s magic_ok=%d epoch=%d rto=%d hb=%d failover=%d proto=%d msg_tx=%d msg_rx=%d "
              "argx_tx=%d argx_rx=%d copies=%d ex_max_us=%s soak_ok=%d soak_bad=%d soak_tx=%d werr=%#x"
              % (n, p["magic_ok"], p["epoch"], p["rto"], p["hb"], p["failover"], p["proto"], p["msg_tx"],
                 p["msg_rx"], p["argx_tx"], p["argx_rx"], p["copies"], p["ex_max_us"], p["soak_ok"],
                 p["soak_bad"], p["soak_tx"], p["werr"]))
        for e in p["rx_lanes"]:
            print("JCTP3_RX die=%s lane=%d ch=%d core=%d falls=%d binned=%d open=%d crc=%d commit=%d dup=%d "
                  "stale=%d dn_coinc=%d"
                  % (n, e["lane"], e["ch"], e["core"], e["falls"], sum(e["dn_hist"].values()), e["open"],
                     e["crc"], e["commit"], e["dup"], e["stale"], e["dn_coinc"]))
        if p.get("version", 1) >= 3:
            print_link_diag("JCTP3_", n, p)
        if p.get("version", 1) >= 2:
            lk = p["locks"]
            print("JCTP3_LOCKS die=%s qpll_lvl=%#x qpll_fell=%#x gtg_lvl=%d gtg_fell=%d"
                  % (n, lk["qpll_lvl"], lk["qpll_fell"], lk["gtg_lvl"], lk["gtg_fell"]))
            for x in p["rx_diag"]:
                print("JCTP3_RXDIAG die=%s core=%d ch=%d hard_err=%d lane_up_falls=%d soft_err_cycles=%d rxbuf_err=%d"
                      % (n, x["core"], 2 * x["core"], x["hard_err"], x["lane_up_falls"], x["soft_err_cycles"],
                         x["rxbuf_err"]))
            for k, v in sorted(s["gt"].items()):
                if v != decode_gt(GT_RESET):
                    print("JCTP3_GT die=%s core=%d txdiff=%d txpre=%d txpost=%d rxlpmen=%d (not the reset value)"
                          % (n, k, v["txdiff"], v["txpre"], v["txpost"], v["rxlpmen"]))
            nq = (g["ncore"] + 1) // 2 if g["ncore"] else 4
            if lk["qpll_lvl"] != (1 << nq) - 1:
                bad.append("die %s QPLL unlocked on quads %#x" % (n, ~lk["qpll_lvl"] & ((1 << nq) - 1)))
        if s["lanes_missing"]:
            print("JCTP3_LINK_DOWN die=%s link=%#x missing=%s lanes_from=%s" % (n, s["regs"]["LINK"],
                  ",".join(s["lanes_missing"]), s["lanes_from"]))
            bad.append("die %s lanes down: %s" % (n, ",".join(s["lanes_missing"])))
        else:
            print("JCTP3_LINK_OK die=%s link=%#x lanes_from=%s link_reads=%d" % (n, s["regs"]["LINK"], s["lanes_from"],
                  s["link_reads"]))
        if not st["gtg_locked"]:
            bad.append("die %s gtg unlocked" % n)
        r = refusals(s)
        if r:
            bad.append("die %s %s" % (n, ",".join(r)))
    if a.json:
        with open(a.json, "w") as f:
            json.dump(dict(dies=snaps), f, indent=1, sort_keys=True)
    if bad:
        print("JCTP3_STATUS_BAD %s" % "; ".join(bad))
        return 1
    print("JCTP3_STATUS_OK dies=%s" % ",".join(names))
    return 0


def parse_core_opts(items, names, pulse):
    """--core-rst DIE=MASK / --pulse-core DIE=MASK@AT+FOR -> {die: (mask, at, for)}."""
    out = {}
    for it in items or ():
        m = re.fullmatch(r"([^=]+)=(0x[0-9a-fA-F]+|\d+)" + (r"@([0-9.]+)\+([0-9.]+)" if pulse else ""), it)
        if not m or m.group(1) not in names:
            raise ValueError("bad %s %r (dies %s)" % ("--pulse-core DIE=MASK@AT+FOR" if pulse else
                                                      "--core-rst DIE=MASK", it, ",".join(names)))
        mask = int(m.group(2), 0)
        if not 0 < mask < 256:
            raise ValueError("core mask %#x outside 8 cores" % mask)
        out[m.group(1)] = (mask, float(m.group(3)), float(m.group(4))) if pulse else (mask, 0.0, 0.0)
    return out


def parse_txpol(items, names):
    """--txpol DIE=MASK -> {die: mask} (0..0xFF, bit k = core k's TX polarity)."""
    out = {}
    for it in items or ():
        m = re.fullmatch(r"([^=]+)=(0x[0-9a-fA-F]+|\d+)", it)
        if not m or m.group(1) not in names or not 0 <= int(m.group(2), 0) < 256:
            raise ValueError("bad --txpol DIE=MASK %r (dies %s, mask 0..0xff)" % (it, ",".join(names)))
        out[m.group(1)] = int(m.group(2), 0)
    return out


# --mask-at: taking lanes out of a RUNNING soak (S2 failover).  THE RTL CONTRACT:
#   * TX_EN / RX_EN cannot do it.  They are "written before START" (rtl/jc_tp_top.vhd:8) and
#     tp_card_link LATCHES them at start (rtl/tp_card_link.vhd:44, :125 "all but cfg_core_rst are
#     latched at `start`", :635 `txen_l <= cfg_tx_en; rxen_l <= cfg_rx_en;`); the lanes use only
#     the latched copies (:406-407 en_tx/en_rx, :417, :428).  A mid-run write reads back but changes
#     nothing until the next START: a tool that "rewrote the masks" mid-soak would test nothing.
#   * CORE_RST is the live path: cfg_core_rst is registered every cycle (:624 crst_r) and forces
#     the core's lanes down to tp_link (:46-47, :417, :428), and drives the core's reset
#     (core_rst_o, :940).  So --mask-at holds the cores that carry the removed lanes in reset from
#     AT to the end of the run (then releases them, as --pulse-core does); the next run reapplies.
#   * What tp_link does with a lane that goes down mid-traffic (rtl/tp_link.vhd:25-31): the resend
#     timers of its chunks freeze, a chunk on the down lane moves to an up lane at once (failover,
#     counter page word 5 on the SENDING die; it moves only if a chunk was outstanding on that lane),
#     the missing chunks go when it comes back.  "Down" is the local TX channel_up low OR the peer's
#     last reported RX channel_up (:26-28), so the far side need NOT be masked consistently: a
#     reset of die A's TX core is also a channel_up fall on die B's RX lane (expected, not
#     measured), and a reset of an RX core reaches the sender through the ACK field.
#   * FATAL is expected only if a direction has NO lane up while anything is outstanding for
#     T_FATAL (:33-35): parse_mask_at refuses a schedule that leaves a direction with no lane.
#   * Not flushed: a reset core's TX FIFO keeps its backlog (rtl/tp_card_link.vhd:461 clr '0') and
#     sends it after the release; the peer drops a stale or wrong-epoch fragment by its CRC/epoch
#     checks (rtl/tp_link.vhd:1010, a stale count, not proto_err).
MASK_AT_RE = re.compile(r"([^:@=,]+):([^@]+)@(\d+(?:\.\d*)?|\.\d+)")


def parse_mask_at(items, names, roles, ab_mask, ba_mask):
    """--mask-at DIE:ab=MASK[,ba=MASK]@AT_S -> [event] in time order.  ab / ba are the NEW lane
    masks of that direction as seen from DIE (same lane numbering as --ab-mask / --ba-mask); each
    must be a subset of the configured mask.  Events on one die are cumulative; a later event may
    restore lanes (their cores are released).  Refused: bad syntax, unknown die, a mask outside the
    configured one, an event that changes nothing, and any point at which a direction (both dies'
    removals together) would have no lane left."""
    cfg = dict(ab=ab_mask, ba=ba_mask)
    evs = []
    for idx, it in enumerate(items or ()):
        m = MASK_AT_RE.fullmatch(it)
        bad = "bad --mask-at DIE:ab=MASK,ba=MASK@AT_S %r (dies %s)" % (it, ",".join(names))
        if not m or m.group(1) not in names:
            raise ValueError(bad)
        new = {}
        for f in m.group(2).split(","):
            fm = re.fullmatch(r"(ab|ba)=(0x[0-9a-fA-F]+|\d+)", f)
            if not fm or fm.group(1) in new:
                raise ValueError(bad)
            new[fm.group(1)] = int(fm.group(2), 0)
        for d, v in new.items():
            if v & ~cfg[d] or v > 0xFF:
                raise ValueError("--mask-at %r: %s=%#x is not a subset of --%s-mask %#x" % (it, d, v, d, cfg[d]))
        evs.append(dict(spec=it, die=m.group(1), role=roles[m.group(1)], at=float(m.group(3)), new=new, idx=idx))
    evs.sort(key=lambda e: (e["at"], e["idx"]))
    st = {n: dict(cfg) for n in names}
    for e in evs:
        if all(st[e["die"]][d] == v for d, v in e["new"].items()):
            raise ValueError("--mask-at %r changes nothing (die %s masks already ab=%#x ba=%#x)"
                             % (e["spec"], e["die"], st[e["die"]]["ab"], st[e["die"]]["ba"]))
        st[e["die"]].update(e["new"])
        for d in ("ab", "ba"):
            left = cfg[d]
            for n in names:
                left &= st[n][d]
            if not left:
                raise ValueError("--mask-at %r leaves direction %s with no lane (FATAL after T_FATAL, "
                                 "rtl/tp_link.vhd:33)" % (e["spec"], d))
    return evs


def mask_cores(role, cfg_ab, cfg_ba, ab, ba):
    """The cores of a die of `role` that carry the configured lanes NOT in (ab, ba).  ab is role
    0's TX and role 1's RX; ba the reverse (cmd_soak's masks).  Core = channel // 2."""
    ab_ch = TX_CH[0] if role == 0 else RX_CH[1]
    ba_ch = RX_CH[0] if role == 0 else TX_CH[1]
    c = 0
    for ch, gone in ((ab_ch, cfg_ab & ~ab), (ba_ch, cfg_ba & ~ba)):
        for i in range(len(ch)):
            if gone >> i & 1:
                c |= 1 << (ch[i] // 2)
    return c


def soak_run(a, tps, gens, roles, masks, held, pulses, k, txpols=None, mask_evs=(), mlog=None):
    """One soak run (fresh epoch); returns (snaps, why_or_None).  mask_evs (parse_mask_at) are
    applied through CORE_RST at their times; each is recorded in mlog."""
    epoch = pick_epoch(tps)
    for tp in tps:
        g = gens[tp.name]
        timers = timers_cycles(g["clk_mhz"], dict(T_HB=a.t_hb_us, T_RTO=a.t_rto_us, T_FATAL=a.t_fatal_us))
        configure(tp, roles[tp.name], epoch, masks[tp.name][0], masks[tp.name][1],
                  held.get(tp.name, (0,))[0], timers, 0, a.positions, soak=True,
                  txpol=(txpols or {}).get(tp.name))
    for tp in reversed(tps):
        start(tp, epoch, soak=True)
    print("jc_tp3: soak run %d epoch %d started (positions %d)" % (k, epoch, a.positions))
    t0 = time.time()
    tpby = {tp.name: tp for tp in tps}
    pstate = {n: 0 for n in pulses}               # 0 not yet, 1 held, 2 released
    mst = {tp.name: dict(ab=a.ab_mask, ba=a.ba_mask) for tp in tps}   # --mask-at state per die
    mdone = [False] * len(mask_evs)
    cur = {tp.name: held.get(tp.name, (0,))[0] for tp in tps}         # CORE_RST as configured

    def want(n):
        """CORE_RST of die n: --core-rst | the held pulses | the --mask-at cores."""
        v = held.get(n, (0,))[0]
        if n in pulses and pstate[n] == 1:
            v |= pulses[n][0]
        return v | mask_cores(roles[n], a.ab_mask, a.ba_mask, mst[n]["ab"], mst[n]["ba"])

    while True:
        el = time.time() - t0
        for n, (mask, at, dur) in pulses.items():
            if pstate[n] == 0 and el >= at:
                pstate[n] = 1
                print("jc_tp3: die %s cores %#x held in reset at %.2f s" % (n, mask, el))
            elif pstate[n] == 1 and el >= at + dur:
                pstate[n] = 2
                print("jc_tp3: die %s cores %#x released at %.2f s" % (n, mask, el))
            if want(n) != cur[n]:
                tpby[n].wr_check("CORE_RST", want(n), 0xFF); cur[n] = want(n)
        for j, ev in enumerate(mask_evs):
            if mdone[j] or el < ev["at"]:
                continue
            mdone[j] = True
            n = ev["die"]
            tp = tpby[n]                                                      # MUT:MA2
            before = {t.name: snapshot(t, roles[t.name]) for t in tps}
            old = dict(mst[n]); mst[n].update(ev["new"])
            cr_old, cr_new = cur[n], want(n)
            tw = time.time() - t0
            tp.wr_check("CORE_RST", cr_new, 0xFF); cur[n] = cr_new            # MUT:MA1
            after = {t.name: snapshot(t, roles[t.name]) for t in tps}
            print("JCTP3_SOAK_MASK run=%d die=%s at_s=%g t_s=%.3f ab=%#x->%#x ba=%#x->%#x core_rst=%#x->%#x"
                  % (k, n, ev["at"], tw, old["ab"], mst[n]["ab"], old["ba"], mst[n]["ba"], cr_old, cr_new))
            if mlog is not None:
                mlog.append(dict(run=k, epoch=epoch, spec=ev["spec"], die=n, role=roles[n], at_s=ev["at"],
                                 t_write_s=round(tw, 4), old=old, new=dict(mst[n]),
                                 core_rst_old=cr_old, core_rst_new=cr_new, before=before, after=after))
        sts = {tp.name: decode_status(tp.rd("STATUS")) for tp in tps}
        latched = [n + ":" + b for n, s in sts.items() for b in REFUSE if s[b]]
        if latched or all(s["soak_done"] for s in sts.values()):
            break
        if el > a.run_timeout_s:
            latched = ["timeout after %d s (soak_done %s)" % (a.run_timeout_s,
                       ",".join("%s=%d" % (n, s["soak_done"]) for n, s in sts.items()))]
            break
        time.sleep(a.poll_s)
    end_s = time.time() - t0
    for tp in tps:                                  # never leave a pulsed or masked core in reset
        base = held.get(tp.name, (0,))[0]
        if cur[tp.name] != base:
            tp.wr_check("CORE_RST", base, 0xFF); cur[tp.name] = base
    snaps = [snapshot(tp, roles[tp.name]) for tp in tps]
    why = []
    if latched and not latched[0].startswith("timeout"):
        why += ["latched %s" % ",".join(latched)]
    elif latched:
        why += latched
    for j, ev in enumerate(mask_evs):
        if not mdone[j]:
            why.append("--mask-at %s not reached: the run ended at %.2f s" % (ev["spec"], end_s))
    by = {s["die"]: s for s in snaps}
    want = (a.positions or 65536) * (a.n_exch + 1)
    for tp in tps:
        s = by[tp.name]
        peer = by[[t.name for t in tps if t.name != tp.name][0]]
        p = s["page"]
        r = refusals(s)
        if r:
            why.append("die %s %s" % (tp.name, ",".join(r)))
        if p["epoch"] != epoch:
            why.append("die %s latched epoch %d, started %d" % (tp.name, p["epoch"], epoch))
        if not s["status"]["soak_done"]:
            why.append("die %s soak not done" % tp.name)
        if p["soak_bad"]:
            why.append("die %s c_soak_bad %d (wrong payloads)" % (tp.name, p["soak_bad"]))
        if p["soak_ok"] != peer["page"]["soak_tx"]:
            why.append("die %s c_soak_ok %d != die %s c_soak_tx %d" % (tp.name, p["soak_ok"], peer["die"],
                                                                     peer["page"]["soak_tx"]))
        if p["soak_ok"] != want:
            why.append("die %s c_soak_ok %d != positions x (N_EXCH+1) = %d" % (tp.name, p["soak_ok"], want))
    return snaps, epoch, ("; ".join(why) or None)


def soak_totals(runs, gens, roles):
    """Per-die totals over the runs' snapshots: lanes summed, histograms summed, maxima kept."""
    tot = {}
    for snaps in runs:
        for s in snaps:
            n, p = s["die"], s["page"]
            t = tot.setdefault(n, dict(rto=0, hb=0, failover=0, proto=0, msg_tx=0, msg_rx=0, soak_ok=0,
                                       soak_bad=0, soak_tx=0, ex_max_us=0.0,
                                       ex_hist={b: 0 for b in bin_names(EX_EDGES)},
                                       tx={}, rx={}, chunk_beats=None, rx_diag={}, qpll_fell=0, gtg_fell=0))
            for k in ("rto", "hb", "failover", "proto", "msg_tx", "msg_rx", "soak_ok", "soak_bad", "soak_tx"):
                t[k] += p[k]
            t["ex_max_us"] = max(t["ex_max_us"], p["ex_max_us"] or 0.0)
            for b, v in p["ex_hist"].items():
                t["ex_hist"][b] += v
            sh = p["shape"]
            if sh["nck"]:
                t["chunk_beats"] = 2 * sh["tpng"] // sh["nck"]
            for e in p["tx_lanes"]:
                x = t["tx"].setdefault(e["lane"], dict(lane=e["lane"], ch=e.get("ch"), core=e.get("core"),
                                                       **{f: 0 for f in TX_FIELDS}))
                for f in TX_FIELDS:
                    x[f] += e[f]
            for e in p["rx_lanes"]:
                x = t["rx"].setdefault(e["lane"], dict(lane=e["lane"], ch=e.get("ch"), core=e.get("core"),
                                                       dn_hist={b: 0 for b in e["dn_hist"]},
                                                       **{f: 0 for f in RX_FIELDS}))
                for f in RX_FIELDS:
                    x[f] += e[f]
                if set(x["dn_hist"]) != set(e["dn_hist"]):
                    raise SystemExit("ABORT: soak totals over pages with different down-histogram edges "
                                     "(%s vs %s)" % (list(x["dn_hist"]), list(e["dn_hist"])))
                for b, v in e["dn_hist"].items():
                    x["dn_hist"][b] += v
                x["open_max"] = max(x.get("open_max", 0), e.get("open", 0))
            if p.get("version", 1) >= 2:
                for y in p["rx_diag"]:
                    z = t["rx_diag"].setdefault(y["core"], dict(core=y["core"], **{f: 0 for f in DIAG_FIELDS}))
                    for f in DIAG_FIELDS:
                        z[f] += y[f]
                t["qpll_fell"] |= p["locks"]["qpll_fell"]
                t["gtg_fell"] |= p["locks"]["gtg_fell"]
            if p.get("version", 1) >= 3:
                ld = t.setdefault("link_diag", {k: 0 for k in CP_WORD3})
                for k in CP_WORD3:
                    ld[k] = max(ld[k], p["link_diag"][k]) if k.endswith("_max") else ld[k] + p["link_diag"][k]
                for e in p["tx_lanes"]:
                    t["tx"][e["lane"]]["dn_edges"] = t["tx"][e["lane"]].get("dn_edges", 0) + e["dn_edges"]
    for n, t in tot.items():
        for x in t["rx"].values():
            x["crc_per_commit"] = (x["crc"] / x["commit"]) if x["commit"] else None
            bits = x["commit"] * (t["chunk_beats"] or 0) * 64
            x["ber_est"] = (x["crc"] / bits) if bits else None
        t["tx"] = [t["tx"][i] for i in sorted(t["tx"])]
        t["rx"] = [t["rx"][i] for i in sorted(t["rx"])]
        t["rx_diag"] = [t["rx_diag"][k] for k in sorted(t["rx_diag"])]
    return tot


def cmd_soak(a, br):
    names = [a.die, a.die2]
    tps = [Tp(br, n, a.tp_base) for n in names]
    roles = {a.die: 0, a.die2: 1}
    masks = {a.die: (a.ab_mask, a.ba_mask), a.die2: (a.ba_mask, a.ab_mask)}   # (TX_EN, RX_EN)
    try:
        held = parse_core_opts(a.core_rst, names, False)
        pulses = parse_core_opts(a.pulse_core, names, True)
        txpols = parse_txpol(a.txpol, names)
        mask_evs = parse_mask_at(a.mask_at, names, roles, a.ab_mask, a.ba_mask)
    except ValueError as e:
        print("JCTP3_SOAK_FAIL %s" % e)
        return 1
    for n in names:                                   # the engine must be idle: its loop not running
        if L.Die(br, n, a.base).rd("STATUS") & 3 == L.S_RUN:
            print("JCTP3_SOAK_FAIL die %s token loop is RUNNING: a soak needs the engine idle" % n)
            return 1
    gens, shape = {}, None
    for tp in tps:
        g, why = preflight(tp, roles[tp.name], *masks[tp.name], shape=shape)
        if why and (a.link_preflight or "lanes not up" not in why):
            print("JCTP3_SOAK_FAIL %s; nothing was written" % why)
            return 1
        gens[tp.name], shape = g, g
    mark, twhy = (None, "--no-temps") if a.no_temps else temps_begin(br)
    runs, epochs, fail, mlog = [], [], None, []
    t0 = time.time()
    k = 0
    while True:
        k += 1
        snaps, epoch, why = soak_run(a, tps, gens, roles, masks, held, pulses, k, txpols, mask_evs, mlog)
        runs.append(snaps); epochs.append(epoch)
        if why:
            fail = "run %d (epoch %d): %s" % (k, epoch, why)
            break
        if time.time() - t0 >= a.duration_s:
            break
    tot = soak_totals(runs, gens, roles)
    tlines, trec = temps_end(br, mark, twhy, "JCTP3", "soak", names) if not a.no_temps else ([], {})
    for n in names:
        t = tot[n]
        for x in t["rx"]:
            print("JCTP3_SOAK_RX die=%s lane=%d ch=%s core=%s commit=%d crc=%d crc_per_commit=%s ber_est=%s "
                  "falls=%d open_max=%d dup=%d stale=%d dn_coinc=%d dn_hist=%s"
                  % (n, x["lane"], x["ch"], x["core"], x["commit"], x["crc"],
                     "na" if x["crc_per_commit"] is None else "%.3g" % x["crc_per_commit"],
                     "na" if x["ber_est"] is None else "%.3g" % x["ber_est"], x["falls"], x.get("open_max", 0), x["dup"],
                     x["stale"], x["dn_coinc"], ",".join("%s:%d" % kv for kv in x["dn_hist"].items())))
        for x in t["tx"]:
            print("JCTP3_SOAK_TX die=%s lane=%d ch=%s core=%s frames=%d data=%d resent=%d acks=%d falls=%d dn_coinc=%d"
                  % (n, x["lane"], x["ch"], x["core"], x["frames"], x["data"], x["resent"], x["acks"],
                     x["falls"], x["dn_coinc"]))
        print("JCTP3_SOAK_EXHIST die=%s %s max_us=%s" % (n, " ".join("%s=%d" % kv for kv in t["ex_hist"].items()),
                                                        t["ex_max_us"]))
        for x in t["rx_diag"]:
            print("JCTP3_SOAK_RXDIAG die=%s core=%d ch=%d hard_err=%d lane_up_falls=%d soft_err_cycles=%d rxbuf_err=%d"
                  % (n, x["core"], 2 * x["core"], x["hard_err"], x["lane_up_falls"], x["soft_err_cycles"],
                     x["rxbuf_err"]))
        if "link_diag" in t:
            ld = dict(t["link_diag"])
            for k in ("rxdn", "txdn"):
                for f in ("cyc", "max"):
                    ld["%s_%s_us" % (k, f)] = round(ld["%s_%s" % (k, f)] / gens[n]["clk_mhz"], 3) \
                        if gens.get(n, {}).get("clk_mhz") else None
            print_link_diag("JCTP3_SOAK_", n, dict(link_diag=ld, tx_lanes=t["tx"]))
        if t["rx_diag"]:
            print("JCTP3_SOAK_LOCKS die=%s qpll_fell_any_run=%#x gtg_fell_any_run=%d" % (n, t["qpll_fell"], t["gtg_fell"]))
    for l in tlines:
        print(l)
    rec = dict(runs=len(runs), epochs=epochs, positions=a.positions, n_exch=a.n_exch,
               ab_mask=a.ab_mask, ba_mask=a.ba_mask, core_rst={k: v[0] for k, v in held.items()},
               pulse_core={k: list(v) for k, v in pulses.items()},
               mask_at=[dict(spec=e["spec"], die=e["die"], at_s=e["at"], new=e["new"]) for e in mask_evs],
               mask_events=mlog, wall_s=round(time.time() - t0, 3),
               totals=tot, temps=trec, per_run=runs, verdict=fail or "pass")
    if a.json:
        with open(a.json, "w") as f:
            json.dump(rec, f, indent=1, sort_keys=True)
    if fail:
        print("JCTP3_SOAK_FAIL %s" % fail)
        return 1
    print("JCTP3_SOAK_PASS runs=%d positions=%d ab_mask=%#x ba_mask=%#x wrong=0 fatal=0 wall_s=%.1f"
          % (len(runs), a.positions, a.ab_mask, a.ba_mask, time.time() - t0))
    return 0


def lanes_up(tp, intent=None):
    r = {k: tp.rd(k) for k in ("ROLE", "TX_EN", "RX_EN", "LINK", "GEN")}
    g = decode_gen(r["GEN"])
    role, tx, rx = intent if intent is not None else (r["ROLE"] & 1, r["TX_EN"], r["RX_EN"])
    return link_missing(role, g["n_tx"], g["n_rx"], tx, rx, r["LINK"]), r["LINK"]


def cmd_relink(a, br):
    names = [a.die] + ([a.die2] if a.die2 else [])
    tps = [Tp(br, n, a.tp_base) for n in names]
    try:
        txpols = parse_txpol(a.txpol, names)
    except ValueError as e:
        print("JCTP3_RELINK_FAIL %s; nothing was written" % e)
        return 1
    for tp in tps:
        i = tp.rd("ID")
        if i not in ID_VERSIONS:
            print("JCTP3_RELINK_FAIL die %s has no TP3 page (ID %#010x); nothing was written" % (tp.name, i))
            return 1
        if not a.force and L.Die(br, tp.name, a.base).rd("STATUS") & 3 == L.S_RUN:
            print("JCTP3_RELINK_FAIL die %s token loop is RUNNING (a reset mid-run drops it); --force to "
                  "reset anyway; nothing was written" % tp.name)
            return 1
    for tp in tps:                                    # the new polarity first: the reset retrains on it
        if tp.name in txpols:
            tp.wr_check("TXPOL", txpols[tp.name], 0xFF)
    if a.all:
        keep = {tp.name: tp.rd("CTRL") & CTRL_BIT_V("SOAK") for tp in tps}
        for v, hold in ((CTRL_BIT_V("LINK_RST", "PMA_INIT"), 2.0), (CTRL_BIT_V("LINK_RST"), 1.0), (0, 0.0)):
            for tp in tps:
                tp.ctrl(keep[tp.name] | v)
            time.sleep(hold * a.time_scale)
        what = "all cores (LINK_RST|PMA_INIT)"
    else:
        for tp in tps:
            cur = tp.rd("CORE_RST") & 0xFF
            if not a.release:
                tp.wr_check("CORE_RST", cur | a.cores, 0xFF)
        if a.hold:
            print("JCTP3_RELINK_HELD dies=%s cores=%#x" % (",".join(names), a.cores))
            return 0
        if not a.release:
            time.sleep(a.hold_s)
        for tp in tps:
            tp.wr_check("CORE_RST", tp.rd("CORE_RST") & ~a.cores & 0xFF, 0xFF)
        what = "cores %#x" % a.cores
    t0 = time.time()
    while True:
        intent = pair_intent(a)
        st = {tp.name: lanes_up(tp, intent[tp.name] if intent else None) for tp in tps}
        locked = {tp.name: tp.rd("STATUS") >> STATUS_BIT["gtg_locked"] & 1 for tp in tps}
        if all(not m for m, _ in st.values()) and all(locked.values()):
            print("JCTP3_RELINK_DONE %s %s after=%.1f" % (what, " ".join("%s=%#x" % (n, l) for n, (_, l) in st.items()),
                                                          time.time() - t0))
            return 0
        if time.time() - t0 > a.wait_s:
            print("JCTP3_RELINK_FAIL %s: lanes not up after %.0f s: %s" % (
                what, a.wait_s, "; ".join("%s LINK %#x gtg_locked %d missing %s" % (n, l, locked[n], ",".join(m) or "-")
                                          for n, (m, l) in st.items())))
            return 1
        time.sleep(0.2)


def cmd_gt(a, br):
    """Read or write the GT<k> registers (header, gt)."""
    names = [a.die] + ([a.die2] if a.die2 else [])
    tps = [Tp(br, n, a.tp_base) for n in names]
    want = dict(txdiff=a.txdiff, txpre=a.txpre, txpost=a.txpost, rxlpmen=a.rxlpmen)
    writing = any(v is not None for v in want.values())
    for tp in tps:
        i = tp.rd("ID")
        if ID_VERSIONS.get(i, 0) < 2:
            print("JCTP3_GT_FAIL die %s ID %#010x has no GT registers (needs version 2, jccard_tp3h); "
                  "nothing was written" % (tp.name, i))
            return 1
        if writing and not a.force and L.Die(br, tp.name, a.base).rd("STATUS") & 3 == L.S_RUN:
            print("JCTP3_GT_FAIL die %s token loop is RUNNING; --force to write anyway; nothing was written" % tp.name)
            return 1
    relink = False
    for tp in tps:
        for k in range(8):
            r = "GT%d" % k
            old = tp.rd(r)
            if writing and a.cores >> k & 1:
                new = encode_gt(old, **want)
                tp.wr_check(r, new, GT_MASK)
                if decode_gt(new)["rxlpmen"] != decode_gt(old)["rxlpmen"]:
                    relink = True
                old = new
            v = decode_gt(old)
            print("JCTP3_GT die=%s core=%d ch=%d txdiff=%d txpre=%d txpost=%d rxlpmen=%d raw=%#010x"
                  % (tp.name, k, 2 * k, v["txdiff"], v["txpre"], v["txpost"], v["rxlpmen"], old))
    if relink:
        print("JCTP3_GT_NEEDS_RELINK an RXLPMEN changed: it takes effect after the RX PMA is "
              "re-initialised (jc_tp3.py relink --all: CTRL PMA_INIT)")
    print("JCTP3_GT_DONE dies=%s wrote=%d" % (",".join(names), int(writing)))
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    num = lambda s: int(s, 0)  # noqa: E731
    for name in ("status", "soak", "relink", "gt"):
        p = sub.add_parser(name)
        p.add_argument("--sock", required=True)
        p.add_argument("--die", required=True)
        p.add_argument("--die2", required=(name == "soak"))
        p.add_argument("--tp-base", type=num, default=TP_BASE)
        p.add_argument("--base", type=num, default=0x20000, help="the token loop's page (STATUS)")
        if name in ("status", "soak"):
            p.add_argument("--json")
        p.add_argument("--ab-mask", type=num, default=0xF, help="die 0 TX_EN and die 1 RX_EN (with --die2)")
        p.add_argument("--ba-mask", type=num, default=0xF, help="die 1 TX_EN and die 0 RX_EN (with --die2)")
        if name in ("soak", "relink"):
            p.add_argument("--txpol", action="append",
                           help="DIE=MASK: TXPOL (bit k = core k's TX polarity) on that die; default: left as is")
        if name == "soak":
            p.add_argument("--positions", type=int, default=1000, help="SOAK_N per run (0 = 65,536)")
            p.add_argument("--duration-s", type=float, default=0.0, help="repeat runs until this has elapsed")
            p.add_argument("--n-exch", type=int, default=N_EXCH_DEFAULT)
            p.add_argument("--t-hb-us", type=float, default=T_RESET_US["T_HB"])
            p.add_argument("--t-rto-us", type=float, default=T_RESET_US["T_RTO"])
            p.add_argument("--t-fatal-us", type=float, default=T_RESET_US["T_FATAL"])
            p.add_argument("--core-rst", action="append", help="DIE=MASK held for the whole soak (S3)")
            p.add_argument("--pulse-core", action="append", help="DIE=MASK@AT_S+FOR_S in each run (S2)")
            p.add_argument("--mask-at", action="append", metavar="DIE:ab=MASK,ba=MASK@AT_S",
                           help="S2: AT_S seconds into each run, take DIE's view of the lanes to these masks "
                                "(new ab / ba masks, subsets of --ab-mask / --ba-mask; either may be omitted; "
                                "repeatable, cumulative per die). TX_EN/RX_EN are latched at START "
                                "(rtl/tp_card_link.vhd:635), so this holds the removed lanes' CORES in reset "
                                "(CORE_RST, live: :417/:428) until the run ends: tp_link fails their chunks "
                                "over to the up lanes (failover counter on the sending die; rtl/tp_link.vhd:25-31). "
                                "The far die need not be masked. Refused if a direction would have no lane "
                                "(FATAL). Each rewrite is printed (^JCTP3_SOAK_MASK) and recorded in the json "
                                "with both dies' snapshots just before and after it; a run that ends before an "
                                "event fails.")
            p.add_argument("--run-timeout-s", type=float, default=600.0)
            p.add_argument("--poll-s", type=float, default=0.05)
            p.add_argument("--no-temps", action="store_true")
            p.add_argument("--no-link-preflight", dest="link_preflight", action="store_false",
                           help="start even with an enabled lane down (S2/S3 experiments)")
        if name == "gt":
            p.add_argument("--cores", type=num, default=0xFF, help="bit k = core k (GT channel 2k)")
            for f in ("txdiff", "txpre", "txpost"):
                p.add_argument("--" + f, type=num)
            p.add_argument("--rxlpmen", type=int, choices=(0, 1))
            p.add_argument("--force", action="store_true")
        if name == "relink":
            g = p.add_mutually_exclusive_group(required=True)
            g.add_argument("--all", action="store_true")
            g.add_argument("--cores", type=num)
            h = p.add_mutually_exclusive_group()
            h.add_argument("--hold", action="store_true")
            h.add_argument("--release", action="store_true")
            p.add_argument("--hold-s", type=float, default=1.0)
            p.add_argument("--wait-s", type=float, default=10.0)
            p.add_argument("--force", action="store_true")
            p.add_argument("--time-scale", type=float, default=1.0, help=argparse.SUPPRESS)
    a = ap.parse_args(argv)
    for m in ("ab_mask", "ba_mask"):
        if not 0 < getattr(a, m) < 256:
            ap.error("--%s must enable at least one lane" % m.replace("_", "-"))
    if a.die2 and a.die == a.die2:
        ap.error("--die and --die2 must differ")
    if a.cmd == "soak":
        if not 0 <= a.positions <= 65536:
            ap.error("--positions 0..65536 (0 = 65,536)")
    if a.cmd == "gt" and not 0 < a.cores < 256:
        ap.error("--cores names 1..8 cores (mask 0x01..0xFF)")
    if a.cmd == "relink":
        if a.cores is not None and not 0 < a.cores < 256:
            ap.error("--cores names 1..8 cores (mask 0x01..0xFF)")
        if a.all and (a.hold or a.release):
            ap.error("--hold/--release go with --cores")
    pre = {"status": "JCTP3_STATUS_BAD", "soak": "JCTP3_SOAK_FAIL", "relink": "JCTP3_RELINK_FAIL",
           "gt": "JCTP3_GT_FAIL"}[a.cmd]
    try:
        br = L.Broker(a.sock)
        return {"status": cmd_status, "soak": cmd_soak, "relink": cmd_relink, "gt": cmd_gt}[a.cmd](a, br)
    except (RuntimeError, OSError, ValueError, KeyError) as e:
        print("%s %s" % (pre, e))
        return 1


if __name__ == "__main__":
    sys.exit(main())
