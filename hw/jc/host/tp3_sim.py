"""hw/jc/host/tp3_sim.py -- test support for the TP phase 3 host tools (plan
docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 9). NO HARDWARE.

  * rtl_map(): the host register page, its STATUS / CTRL / LINK / GEN bits and reset values, read
    from rtl/jc_tp_top.vhd (its header AND its read/write decode); the counter page map, the lane
    channel generics and the werr bits from rtl/tp_card_link.vhd; the histogram edges from
    rtl/tp_link.vhd. The tests compare hw/jc/host/jc_tp3.py's hand-written tables with this, and
    the page model below takes every offset and bit from it (never from jc_tp3.py).
  * TpPage: one die's jc_tp_top page as a polling host sees it (not cycle-exact): registers with
    the RTL's reset values and widths, START latching the epoch and the configuration and loading
    the scenario's counter page (a fixture), SOAK finishing after a few STATUS reads with the
    counts a clean soak leaves, LINK from per-core up flags masked by CORE_RST and LINK_RST /
    PMA_INIT, TX_EN / RX_EN latched at START as tp_card_link latches them (rtl/tp_card_link.vhd:635:
    a mid-run write reads back but moves no lane), the lanes a CORE_RST write takes down or brings
    back while running (`lane_events`, from the LATCHED masks and the RTL's channel generics:
    rtl/tp_card_link.vhd:417, :428), a `dead` lane set that only an Aurora reset (LINK_RST or a core reset) brings back,
    and scheduled latches (diverge, fatal, wrap_err with werr bits) after N ids.
  * Proxy: a Unix socket server in front of server/jc_sim_broker. Requests for [base, base+4K)
    go to the TpPage of their die; everything else is forwarded, with two optional edits: seam
    CAPS_FLAGS (0xE04C) reads OR CAP_TP3 in (the C seam model predates it), and one die's OUT_DATA
    read at a given OUT_ADDR can be corrupted (a cross-die mismatch).
    With tp_split=True (2026-12-06; the broker run with --tp3-split A,B:SPLIT) every TP START that
    reaches a page is also sent upstream as {"op":"sim_tp_start","val":ROW_BASE}, the ROW_BASE the
    host wrote to that page: the wire tpl_row_base from jc_tp_top to llama_top
    (rtl/jc_tp_top.vhd:454), and the link that the loop models' ARGX merge needs.
"""
import json, os, re, socket, threading

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
RTL = os.path.join(REPO, "rtl")
FIXTURES = os.path.join(HERE, "fixtures", "tp3")


def _cases(text, head_re):
    """{index: body} of the first `case ... is` matching head_re: each `when N =>` (or `when N to M
    =>`, keyed (N, M)) up to the next `when` at the same indentation or `end case`."""
    m = re.search(head_re, text)
    if not m:
        raise ValueError("no case %r" % head_re)
    # comments blanked (same length) so a "case" in prose cannot move the nesting count
    nc = re.sub(r"--[^\n]*", lambda x: " " * len(x.group(0)), text)
    depth, end = 1, None
    for t in re.finditer(r"\bend case;|\bcase\b[^;]*?\bis\b", nc[m.end():]):
        depth += -1 if t.group(0).startswith("end") else 1
        if depth == 0:
            end = m.end() + t.start()
            break
    body = nc[m.end():end]
    ind = re.search(r"^([ \t]*)when\s", body, re.M).group(1)
    out = {}
    parts = re.split(r"\n%swhen\s+" % re.escape(ind), "\n" + body)
    for p in parts[1:]:
        k, _, rest = p.partition("=>")
        k = k.strip()
        if k == "others":
            continue
        if " to " in k:
            lo, hi = k.split(" to ")
            out[(int(lo), int(hi))] = rest
        else:
            out[int(k)] = rest
    return out


def _bits(body):
    """{signal: bit} from `d(N) := sig;` statements."""
    return {s: int(b) for b, s in re.findall(r"d\((\d+)\)\s*:=\s*(\w+)\s*;", body)}


def rtl_map(rtl_dir=RTL, top_text=None):
    """Everything the host tools take from the RTL. `top_text` replaces jc_tp_top.vhd's text (the
    tests' shifted-address mutant)."""
    top = top_text if top_text is not None else open(os.path.join(rtl_dir, "jc_tp_top.vhd")).read()
    tcl = open(os.path.join(rtl_dir, "tp_card_link.vhd")).read()
    tl = open(os.path.join(rtl_dir, "tp_link.vhd")).read()
    r = {}
    # -- the header's map
    hdr = re.findall(r"^--\s+0x([0-9A-Fa-f]{3})\s+(\w+)\s+(RO|RW)\b", top, re.M)
    r["header"] = {n: (int(o, 16), acc) for o, n, acc in hdr}
    # -- the read and write decodes (word index = byte offset / 4)
    rd = _cases(top, r"case to_integer\(unsigned\(s_ctl_araddr\(11 downto 2\)\)\) is")
    wr = _cases(top, r"case a is")
    def words(c):
        out = []
        for k in c:
            out += [k] if isinstance(k, int) else list(range(k[0], k[1] + 1))
        return sorted(out)
    r["read_words"] = words(rd)
    r["write_words"] = words(wr)
    r["status_bits"] = _bits(rd[13])
    r["id"] = int(re.search(r'constant ID_V\s*:.*?:=\s*x"([0-9A-Fa-f]{8})"', top).group(1), 16)
    m = re.search(r"r_start <= d\((\d+)\); r_soak <= d\((\d+)\); r_lrst <= d\((\d+)\); r_pma <= d\((\d+)\);", wr[2])
    r["ctrl_bits"] = dict(START=int(m.group(1)), SOAK=int(m.group(2)), LINK_RST=int(m.group(3)),
                          PMA_INIT=int(m.group(4)))
    r["ctrl_read_bits"] = _bits(rd[2])
    r["link"] = {s: (int(h), int(l)) for h, l, s in re.findall(r"d\((\d+) downto (\d+)\)\s*:=\s*(\w+)", rd[17])}
    g = re.search(r"to_unsigned\(CLK_MHZ, 16\)\)\s*&\s*std_logic_vector\(to_unsigned\(N_TX \+ (\d+) \* N_RX \+ (\d+) \* NCORE, 16\)\)",
                  rd[1])
    r["gen"] = dict(clk_shift=16, n_rx_mul=int(g.group(1)), ncore_mul=int(g.group(2)))
    r["reset_us"] = {k: int(v) for k, v in re.findall(r"r_t_(hb|rto|fatal)\s*<=\s*to_unsigned\((\d+) \* CLK_MHZ, 32\)", top)}
    r["widths"] = dict(
        epoch=int(re.search(r"signal r_epoch\s*:\s*std_logic_vector\((\d+) downto 0\)", top).group(1)) + 1,
        soak_n=int(re.search(r"signal r_soak_n\s*:\s*unsigned\((\d+) downto 0\)", top).group(1)) + 1,
        cp_addr=int(re.search(r"signal r_cp_addr\s*:\s*unsigned\((\d+) downto 0\)", top).group(1)) + 1)
    gens = dict(re.findall(r"^\s*(\w+)\s*:\s*positive\s*:=\s*(\d+);", top[:top.index("port(")], re.M))
    r["top_generics"] = {k: int(v) for k, v in gens.items()}
    r["top_consts"] = {k: int(v) for k, v in re.findall(r"constant (NCORE|N_TX|N_RX)\s*:\s*positive\s*:=\s*(\d+);", top)}
    # TXPOL's reset: the declaration's initial value and the arst branch's, each (others => 'b')
    tx = [re.search(r"signal r_txpol\s*:\s*std_logic_vector\(NCORE-1 downto 0\)\s*:=\s*\(others => '([01])'\);", top),
          re.search(r"^\s+r_txpol <= \(others => '([01])'\);", top, re.M)]
    bits = {m.group(1) for m in tx if m}
    r["txpol_reset"] = ((1 << r["top_consts"].get("NCORE", 8)) - 1) * int(bits.pop()) \
        if len(bits) == 1 and all(tx) else None
    # jccard_tp3h: the GT registers' reset (the constants, in the host layout 4:0 / 12:8 / 20:16 / 24)
    gc = dict(re.findall(r"constant (TXDIFF_RST|TXPRE_RST|TXPOST_RST|RXLPMEN_RST)\s*:\s*std_logic(?:_vector\(\d+ downto 0\))?"
                         r"\s*:=\s*[\"']([01]+)[\"'];", top))
    r["gt_reset"] = (int(gc["TXDIFF_RST"], 2) | int(gc["TXPRE_RST"], 2) << 8 | int(gc["TXPOST_RST"], 2) << 16
                     | int(gc["RXLPMEN_RST"], 2) << 24) if len(gc) == 4 else None
    m = re.search(r"d\(4 downto 0\) := g\(4 downto 0\); d\(12 downto 8\) := g\(9 downto 5\);\s*"
                  r"d\(20 downto 16\) := g\(14 downto 10\); d\(24\) := g\(15\);", top)
    r["gt_layout"] = bool(m)
    # -- tp_card_link
    ch = dict(re.findall(r"^\s*(TX_CH0|RX_CH0|TX_CH1|RX_CH1)\s*:\s*tp_chan_arr\s*:=\s*\(([\d,\s]+)\)", tcl, re.M))
    r["chan"] = {k: tuple(int(x) for x in v.split(",")) for k, v in ch.items()}
    cp = _cases(tcl, r"a := to_integer\(cp_addr\);\s*d := \(others => '0'\);\s*case a is")
    r["cp_magic"] = int(re.search(r'x"([0-9A-Fa-f]{8})"', cp[0]).group(1), 16)
    r["cp_status_bits"] = _bits(cp[1])
    r["cp_ovf_lsb"] = int(re.search(r"d\(NCORE\+15 downto (\d+)\)\s*:=\s*s_ovf", cp[1]).group(1))
    r["cp_words"] = {k: re.search(r"std_logic_vector\((\w+)\)", v).group(1)
                     for k, v in cp.items() if isinstance(k, int) and (3 <= k <= 14 or k in (17, 18, 19, 20, 21)
                                                                or 88 <= k <= 95 or k in (152, 153))}
    r["cp_15"] = {s: (int(h), int(l)) for h, l, s in re.findall(r"d\((\d+) downto (\d+)\)\s*:=\s*(\w+)", cp[15])}
    r["cp_16"] = {s: (int(h), int(l)) for h, l, s in re.findall(r"d\((\d+) downto (\d+)\)\s*:=\s*(\w+)", cp[16])}
    r["cp_22"] = {s: (int(h), int(l)) for h, l, s in re.findall(r"d\((\d+) downto (\d+)\)\s*:=\s*(\w+)", cp[22])}
    # jccard_tp3h: word 23 (lock flags: `d(NQ-1 downto 0) := q_fell` style and single bits)
    r["cp_23"] = {s: int(l) for _, l, s in re.findall(r"d\(([\w+-]+) downto (\d+)\)\s*:=\s*(\w+)", cp.get(23, ""))}
    r["cp_23"].update(_bits(cp.get(23, "")))
    ranges = {k: v for k, v in cp.items() if isinstance(k, tuple)}
    r["cp_ranges"] = {}
    for (lo, hi), body in ranges.items():
        sigs = re.findall(r"when (\d+) => d := std_logic_vector\((\w+)\(i\)\)", body)
        nt = re.search(r"d := std_logic_vector\((\w+)\(N_TX \+ i\)\)", body)
        if nt:
            sigs.append(("5", nt.group(1) + "(N_TX+i)"))
        hist = re.search(r"std_logic_vector\((\w+)\(a - %d\)\)" % lo, body)
        stride = re.search(r"\(a - %d\) / (\d+)" % lo, body)
        # the RX diagnostics' range: `when f => d := std_logic_vector(dg_x(i))`, the last `others`
        o = re.search(r"when others => d := std_logic_vector\((dg_\w+)\(i\)\)", body)
        if o:
            sigs.append((str(len(sigs)), o.group(1)))
        r["cp_ranges"][(lo, hi)] = dict(fields={int(f): s for f, s in sigs},
                                        stride=int(stride.group(1)) if stride else None,
                                        hist=hist.group(1) if hist else None,
                                        dnh=bool(re.search(r"k_dnh\(8\*i \+ f\)", body)))
    werr = {}
    for m in re.finditer(r"werr\((\d+)\) := '1'", tcl):
        ctx = tcl[max(0, m.start() - 160):m.start()]
        werr.setdefault(int(m.group(1)), []).append(ctx)
    r["werr_bits"] = werr
    # -- tp_link
    r["edges"] = {k: tuple(int(x) for x in v.split(",")) for k, v in
                  re.findall(r"constant (DN_EDGES|EX_EDGES)\s*:\s*edges_t\s*:=\s*\(([\d,\s]+)\)", tl)}
    return r


def offsets(m):
    return {n: o for n, (o, _) in m["header"].items()}


class TpPage:
    """One die's page. All addresses and bits come from rtl_map()."""
    def __init__(s, m, name, clk_mhz=125, page=None, soak_polls=2):
        s.m, s.name, s.clk = m, name, clk_mhz
        s.off = offsets(m)
        s.sb = m["status_bits"]
        c = m["top_consts"]
        s.n_tx, s.n_rx, s.ncore = c["N_TX"], c["N_RX"], c["NCORE"]
        s.n_exch = m["top_generics"]["N_EXCH"]
        s.page_fixture = dict(page or {})
        s.soak_polls = soak_polls
        s.gtg = 1
        s.qpll_lvl, s.qpll_fell, s.gtg_fell = 0xF, 0, 0   # jccard_tp3h counter page word 23
        s.tx_up = s.rx_up = (1 << s.ncore) - 1   # per-core up flags of the cores themselves
        s.dead = 0                                # cores down until an Aurora reset
        s.blip, s.blip_reads = 0, 0               # cores down for the next blip_reads LINK reads only
        s.ovf = 0                                 # sticky per-core RX overflow (clears on rst only)
        s.sched = []                              # [(n_ids, {status bits}, werr, div_key)]
        s.ids_seen = 0
        s.ctrl_fail = None                        # "lost" | "ran": the next CTRL write with START
        s.log = []
        s.reset()

    def reset(s):
        s.soak = s.lrst = s.pma = 0
        s.role, s.epoch = 0, 0
        s.tx_en, s.rx_en = (1 << s.n_tx) - 1, (1 << s.n_rx) - 1
        s.core_rst = 0
        r = s.m["reset_us"]
        s.t = dict(hb=r["hb"] * s.clk, rto=r["rto"] * s.clk, fatal=r["fatal"] * s.clk)
        s.soak_n = s.row_base = s.cp_addr = 0
        s.txpol = s.m["txpol_reset"]
        s.gt = [s.m["gt_reset"]] * 8
        s.lat = {k: 0 for k in s.sb}              # latched status signals by RTL name
        s.div_key = 0
        s.werr = 0
        s.ep_l = 0
        s.cp = {}
        s.polls = 0
        s.starts = 0
        s.txen_l = s.rxen_l = 0                   # tp_card_link's latched masks (reset '0')
        s.lane_events = []                        # [(polls, soak_done, "down"|"up", "tx"|"rx", lane, core)]

    # ---- derived
    def link(s):
        hold = 0xFF if (s.lrst or s.pma) else 0
        down = s.core_rst | hold | s.dead
        if s.blip_reads > 0:                      # a transient fall (silicon: ~15-20/s on die A quad 3)
            down |= s.blip
            s.blip_reads -= 1
        lk = s.m["link"]
        v = (s.tx_up & ~down & 0xFF) << lk["tx_up"][1]
        v |= (s.rx_up & ~down & 0xFF) << lk["rx_up"][1]
        v |= (s.core_rst & 0xFF) << lk["core_rst_o"][1]
        return v

    def status(s):
        v = 0
        s.lat["gtg_locked_s"] = s.gtg           # STATUS bit 10: gtg_locked through its aclk synchroniser
        s.lat["wrap_err"] = 1 if s.werr else 0
        for sig, b in s.sb.items():
            if s.lat.get(sig):
                v |= 1 << b
        return v

    def page_word(s, a):
        if a == 1:
            st = s.m["cp_status_bits"]
            v = 0
            for sig, b in st.items():
                on = dict(run_r=s.lat.get("running"), rdy_r=s.lat.get("ready"), tl_fatal=s.lat.get("fatal"),
                          tl_pab=s.lat.get("peer_abort"), tl_perr=s.lat.get("proto_err"),
                          tl_oerr=s.lat.get("ord_err"), role_l=s.role_l if s.starts else 0,
                          soak_l=s.soak_l if s.starts else 0, sdone_r=s.lat.get("soak_done"),
                          werr_r=1 if s.werr else 0).get(sig, 0)
                if on:
                    v |= 1 << b
            return v | (s.ovf << s.m["cp_ovf_lsb"])
        if a == 15:
            f = s.m["cp_15"]
            return (s.cp.get(15, 0) & ~(0xFF << f["ep_l"][1])) | (s.ep_l << f["ep_l"][1])
        if a == 22:
            return s.werr << s.m["cp_22"]["werr_bits"][1]
        if a == 23 and s.m.get("cp_23"):
            # jccard_tp3h lock word: the page's QPLL levels / fell flags and the GTG level
            b = s.m["cp_23"]
            return ((s.qpll_fell << b["q_fell"]) | (s.qpll_lvl << b["q_lvl"]) | (s.gtg_fell << b["gtg_fell"])
                    | (s.gtg << b["gtg_lvl"]))
        return s.cp.get(a, 0)

    # ---- events
    def tick_ids(s, n):
        s.ids_seen = max(s.ids_seen, n)
        for ev in list(s.sched):
            if s.ids_seen >= ev[0]:
                s.sched.remove(ev)
                for b in ev[1]:
                    s.lat[b] = 1
                s.werr |= ev[2]
                if ev[3] is not None:
                    s.div_key = ev[3]

    def do_start(s):
        s.starts += 1
        s.role_l, s.soak_l, s.ep_l = s.role, s.soak, s.epoch
        s.txen_l, s.rxen_l = s.tx_en, s.rx_en
        s.cp = {int(k): v for k, v in s.page_fixture.items()}
        for k in ("fatal", "peer_abort", "proto_err", "ord_err", "soak_done", "tpl_diverge", "err_tp"):
            s.lat[k] = 0
        s.werr = 0
        s.lat["running"] = s.lat["ready"] = 1
        s.polls = 0
        if s.ovf:                                  # a latched overflow: fatal at once (ledger, tenth agent)
            s.werr |= 1 << 6
            s.lat["fatal"] = 1
        if s.soak:
            words = {v: k for k, v in s.m["cp_words"].items()}
            n = (s.soak_n or 65536) * (s.n_exch + 1)
            s.cp[words["c_sok"]] = n
            s.cp[words["c_stx"]] = n
            s.cp[words["c_sbad"]] = s.cp.get(words["c_sbad"], 0)

    def lane_change(s, old, new):
        """The latched-enabled lanes whose core's reset changed (tl_tx_up / rc_up = up and en and
        not crst_r: rtl/tp_card_link.vhd:417, :428)."""
        r = "1" if s.role_l else "0"
        for d, ch, en in (("tx", s.m["chan"]["TX_CH" + r], s.txen_l), ("rx", s.m["chan"]["RX_CH" + r], s.rxen_l)):
            for i in range(s.n_tx if d == "tx" else s.n_rx):
                c = ch[i] // 2
                if en >> i & 1 and (old ^ new) >> c & 1:
                    s.lane_events.append((s.polls, s.lat.get("soak_done", 0), "down" if new >> c & 1 else "up", d, i, c))

    def on_status_read(s):
        if s.starts and s.soak_l and not s.lat.get("soak_done"):
            s.polls += 1
            if s.polls >= s.soak_polls:
                s.lat["soak_done"] = 1

    # ---- the bus
    def rd(s, o):
        n = {v: k for k, v in s.off.items()}.get(o)
        if n is None:
            return 0
        g = s.m["gen"]
        val = {"ID": s.m["id"],
               "GEN": (s.clk << g["clk_shift"]) | (s.n_tx + g["n_rx_mul"] * s.n_rx + g["ncore_mul"] * s.ncore),
               "CTRL": (s.soak << s.m["ctrl_bits"]["SOAK"]) | (s.lrst << s.m["ctrl_bits"]["LINK_RST"])
                       | (s.pma << s.m["ctrl_bits"]["PMA_INIT"]),
               "ROLE": s.role, "EPOCH": s.epoch, "TX_EN": s.tx_en, "RX_EN": s.rx_en, "CORE_RST": s.core_rst,
               "T_HB": s.t["hb"], "T_RTO": s.t["rto"], "T_FATAL": s.t["fatal"], "SOAK_N": s.soak_n,
               "ROW_BASE": s.row_base, "DIV_KEY": s.div_key, "CP_ADDR": s.cp_addr, "TXPOL": s.txpol,
               "LINK": None, "STATUS": None, "CP_DATA": None,
               **{"GT%d" % k: s.gt[k] for k in range(8)}}[n]
        if n == "STATUS":
            s.on_status_read()
            val = s.status()
        elif n == "LINK":
            val = s.link()
        elif n == "CP_DATA":
            val = s.page_word(s.cp_addr)
        s.log.append(("rd", n, val))
        return val & 0xFFFFFFFF

    def wr(s, o, v):
        n = {v2: k for k, v2 in s.off.items()}.get(o)
        s.log.append(("wr", n, v))
        if n is None or s.m["header"][n][1] != "RW":
            return
        cb = s.m["ctrl_bits"]
        w = s.m["widths"]
        if n == "CTRL":
            was = s.lrst or s.pma
            s.soak, s.lrst, s.pma = v >> cb["SOAK"] & 1, v >> cb["LINK_RST"] & 1, v >> cb["PMA_INIT"] & 1
            if was and not (s.lrst or s.pma):
                s.dead = 0                         # the Aurora reset brought every core back
            if v >> cb["START"] & 1:
                s.do_start()
        elif n == "ROLE":
            s.role = v & 1
        elif n == "EPOCH":
            s.epoch = v & ((1 << w["epoch"]) - 1)
        elif n == "TX_EN":
            s.tx_en = v & ((1 << s.n_tx) - 1)
        elif n == "RX_EN":
            s.rx_en = v & ((1 << s.n_rx) - 1)
        elif n == "CORE_RST":
            nv = v & ((1 << s.ncore) - 1)
            if s.starts and s.lat.get("running"):
                s.lane_change(s.core_rst, nv)
            s.dead &= ~(s.core_rst & ~nv)          # a released core comes back
            s.core_rst = nv
        elif n in ("T_HB", "T_RTO", "T_FATAL"):
            s.t[n[2:].lower()] = v & 0xFFFFFFFF
        elif n == "SOAK_N":
            s.soak_n = v & ((1 << w["soak_n"]) - 1)
        elif n == "ROW_BASE":
            s.row_base = v & 0xFFFFFFFF
        elif n == "CP_ADDR":
            s.cp_addr = v & ((1 << w["cp_addr"]) - 1)
        elif n == "TXPOL":
            s.txpol = v & ((1 << s.ncore) - 1)
        elif n.startswith("GT"):
            s.gt[int(n[2:])] = v & 0x011F1F1F


class Proxy:
    """A broker in front of the C sim broker at `upstream`, serving `path`."""
    def __init__(s, path, upstream, pages, base=0x30000, cap_tp3=True, corrupt=None, loop_base=0x20000,
                 tok_status=None, tp_split=False):
        s.path, s.up, s.pages, s.base = path, upstream, pages, base
        s.tok_status = dict(tok_status or {})   # {die: value}: the token loop's STATUS read replaced
        s.cap_tp3 = cap_tp3
        s.tp_split = tp_split
        s.corrupt = corrupt                       # (die, out_index): xor 1 into that OUT_DATA read
        s.loop_base = loop_base
        s.out_addr = {}
        s.calls = []
        s.lst = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.lst.bind(path)
        s.lst.listen(4)
        s.stop = False
        s.th = threading.Thread(target=s.serve, daemon=True)
        s.th.start()

    def close(s):
        s.stop = True
        try:
            c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c.connect(s.path); c.close()
        except OSError:
            pass
        s.th.join(5)
        s.lst.close()

    def serve(s):
        while not s.stop:
            c, _ = s.lst.accept()
            if s.stop:
                c.close(); break
            try:
                s.client(c)
            except (OSError, ValueError):
                pass
            finally:
                c.close()

    def client(s, c):
        u = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        u.connect(s.up)
        uf = u.makefile("rwb")
        cf = c.makefile("rwb")
        try:
            for line in cf:
                req = json.loads(line)
                rep = s.handle(req, line, uf)
                cf.write((json.dumps(rep, separators=(",", ":")) + "\n").encode()); cf.flush()
        finally:
            uf.close(); u.close()

    def tp_start(s, die, pg, uf):
        """tp_split: the page's START reaches the die's loop model with the ROW_BASE it holds."""
        if not s.tp_split:
            return
        uf.write((json.dumps({"die": die, "op": "sim_tp_start", "val": pg.row_base}, separators=(",", ":")) + "\n").encode())
        uf.flush()
        rep = json.loads(uf.readline())
        if not rep.get("ok"):
            raise ValueError("sim_tp_start refused: %s" % rep)

    def handle(s, req, line, uf):
        op, die, off = req.get("op"), req.get("die"), req.get("off")
        s.calls.append((die, op, off, req.get("val")))
        if die in s.pages and isinstance(off, int) and s.base <= off < s.base + 0x1000:
            pg = s.pages[die]
            if op == "rd32":
                return {"ok": True, "val": pg.rd(off - s.base)}
            if op == "wr32":
                o = off - s.base
                start = o == offsets(pg.m)["CTRL"] and req["val"] >> pg.m["ctrl_bits"]["START"] & 1
                if start and pg.ctrl_fail:
                    mode, pg.ctrl_fail = pg.ctrl_fail, None
                    if mode == "ran":
                        pg.wr(o, req["val"])
                        s.tp_start(die, pg, uf)
                    return {"ok": False, "err": "WindowUnknown: injected: die %s TP CTRL" % die}
                pg.wr(o, req["val"])
                if start:
                    s.tp_start(die, pg, uf)
                return {"ok": True}
            return {"ok": False, "err": "ValueError: the TP page model serves rd32/wr32 only"}
        uf.write(line if line.endswith(b"\n") else line + b"\n"); uf.flush()
        rep = json.loads(uf.readline())
        if op == "wr32" and off == s.loop_base + 0x068:
            s.out_addr[die] = req.get("val")
        if op == "rd32" and rep.get("ok"):
            if off == s.loop_base + 0x010 and die in s.tok_status:
                rep["val"] = s.tok_status[die]
            if off == 0xE04C and s.cap_tp3:
                rep["val"] |= 1 << 9
            if off == s.loop_base + 0x060 and die in s.pages:
                s.pages[die].tick_ids(rep["val"])
            if (s.corrupt and off == s.loop_base + 0x06C and die == s.corrupt[0]
                    and s.out_addr.get(die) == s.corrupt[1]):
                rep["val"] ^= 1
        return rep


def load_fixture(name):
    """A counter page fixture's words, {addr: value}."""
    with open(os.path.join(FIXTURES, name)) as f:
        return {int(k): v for k, v in json.load(f)["words"].items()}
