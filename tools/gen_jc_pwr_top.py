#!/usr/bin/env python3
"""tools/gen_jc_pwr_top.py -- writes rtl/jc_pwr_top.vhd, the block-design module-reference top
of the Jungle Cat idle-power controller (spec docs/superpowers/specs/2026-12-03-jc-idle-power-
design.md section 3 item 2; hw/jc/card/gen_jc_card.py JC_IDLE_PWR=1 instantiates it as `pwr`).

The top has literal widths and one named BD interface per watched port, so it is generated from
MONITORS below, the ONE table of what the controller watches. gen_jc_card.py imports this
module and joins each monitor interface to the interface net it names (`connect_bd_intf_net
[pwr/<intf>] [<pin>]`): a block-design MONITOR interface rides on an existing net and adds no
address space (MEASURED, idlepwr2 ledger, probes 2-6).

How a monitor interface must be declared (MEASURED, Vivado 2023.2, probes 3-6): it infers only
with a data port (RDATA or WDATA) present; X_INTERFACE_MODE "monitor" goes on the FIRST port
only (on every port Vivado inferred a master with an address space); and X_INTERFACE_PARAMETER
must state the PROTOCOL (inferred AXI4LITE otherwise, and BD 41-1285 refuses the join with an
AXI3 net). READ_WRITE_MODE is stated too (a mismatch is a BD 41-237 CRITICAL WARNING).

    python3 tools/gen_jc_pwr_top.py           write rtl/jc_pwr_top.vhd
    python3 tools/gen_jc_pwr_top.py --check   exit 1 if the committed file is stale
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
import genstamp  # noqa: E402

OUT = os.path.join(REPO, "rtl", "jc_pwr_top.vhd")
ENTITY = "jc_pwr_top"

# kinds: (PROTOCOL, READ_WRITE_MODE, address bits, data bits, len bits or 0, has read, has write,
#         has WLAST, ID bits or 0)
# ID ports exist only where the watched master has them: BD validation refuses an ID_WIDTH
# mismatch between a monitor and its net as an ERROR (BD 41-237, MEASURED 2026-12-03 bdrun:
# "ID_WIDTH does not match between /pwr/mon_e00(0) and /eng/m00_axi(6)"). The engine's m00..m27
# carry 6-bit IDs (hw/fk33/rtl/fk33_engine.vhd m00_axi_arid (5 downto 0)); the grant's and C's
# masters none. The monitor ignores them (it counts, it does not match IDs).
KINDS = {
    "rw3":  ("AXI3", "READ_WRITE", 33, 256, 4, True, True, True, 0),
    "rw3i": ("AXI3", "READ_WRITE", 33, 256, 4, True, True, True, 6),
    "ro4":  ("AXI4", "READ_ONLY", 33, 256, 8, True, False, False, 0),
    "wo4":  ("AXI4", "WRITE_ONLY", 33, 256, 8, False, True, True, 0),
    "lw":   ("AXI4LITE", "WRITE_ONLY", 12, 32, 0, False, True, False, 0),
}

# (interface, domain, kind, the BD interface pin whose net it joins, what it watches)
# domain "a": the always-on aclk_a twin (the HBM ports' clock); "c": the always-on clk_core.
N_ENG_DIRECT = 27      # eng/m00..m26 -> hbm/SAXI directly (gen_pcieep ENG_PORT_MAP[0..26])
MONITORS = (
    [("mon_e%02d" % i, "a", "rw3i", "eng/m%02d_axi" % i, "A's port m%02d at its HBM port" % i)
     for i in range(N_ENG_DIRECT)]
    + [("mon_g0", "a", "rw3", "bcgrant/m0", "the B/C grant's pool port 0 (-> bc_rs0 -> SAXI_30)"),
       ("mon_g1", "a", "rw3", "bcgrant/m1", "the B/C grant's pool port 1 (-> bc_rs1 -> SAXI_31)"),
       ("mon_d", "c", "rw3i", "eng/m27_axi", "A's descriptor master at d_cdc's S side"),
       ("mon_kv0", "c", "ro4", "card/kv0", "C's read 0 at bc_cc0's S side"),
       ("mon_kv1", "c", "ro4", "card/kv1", "C's read 1 at bc_cc1's S side"),
       ("mon_kv", "c", "wo4", "card/kv", "C's write at bc_ccw's S side"),
       ("mon_a", "c", "lw", "card/a", "the card's engine-control master (-> engctl/S01)")])

# the kinds whose watched nets declare SUPPORTS_NARROW_BURST 1: the monitor states it too, so the
# join is clean (MEASURED 2026-12-03 bdrun/bd.log: 31 CRITICAL WARNINGs BD 41-237 "property
# SUPPORTS_NARROW_BURST does not match between /pwr/mon_*(0) and ...(1)", on mon_e00..e26, mon_d,
# mon_kv0, mon_kv1, mon_kv; none on mon_g0, mon_g1 (the grant's nets say 0) or mon_a (AXI-Lite)).
# The counter ignores burst sizes either way (review 2026-12-04, M5).
NARROW = ("rw3i", "ro4", "wo4")

# the AXI-Lite pass-throughs: (interface prefix, mode, address bits, has PROT)
AXIL = [("s_axil", "slave", 32, True), ("m_axil", "master", 32, True),
        ("s_seam", "slave", 12, False), ("m_seam", "master", 12, False)]


def mons(domain):
    return [m for m in MONITORS if m[1] == domain]


def mon_ports(intf, kind):
    proto, rw, aw, dw, lw, rd, wr, wl, idw = KINDS[kind]
    p = []
    if wr:
        p += [("AWADDR", aw), ("AWLEN", lw)] if lw else [("AWADDR", aw)]
        p += [("AWID", idw), ("BID", idw)] if idw else []
        p += [("AWVALID", 0), ("AWREADY", 0), ("WDATA", dw), ("WVALID", 0), ("WREADY", 0)]
        p += [("WLAST", 0)] if wl else []
        p += [("BVALID", 0), ("BREADY", 0)]
    if rd:
        p += [("ARADDR", aw), ("ARLEN", lw)] if lw else [("ARADDR", aw)]
        p += [("ARID", idw), ("RID", idw)] if idw else []
        p += [("ARVALID", 0), ("ARREADY", 0), ("RDATA", dw), ("RVALID", 0), ("RREADY", 0),
              ("RLAST", 0)]
    return [("%s_%s" % (intf, n.lower()), n, w) for n, w in p if not (n.endswith("LEN") and w == 0)]


def axil_ports(pfx, mode, aw, prot):
    o, i = ("out", "in") if mode == "master" else ("in", "out")
    L = [("awaddr", o, aw)] + ([("awprot", o, 3)] if prot else []) + [
        ("awvalid", o, 0), ("awready", i, 0), ("wdata", o, 32), ("wstrb", o, 4), ("wvalid", o, 0),
        ("wready", i, 0), ("bresp", i, 2), ("bvalid", i, 0), ("bready", o, 0), ("araddr", o, aw)]
    L += ([("arprot", o, 3)] if prot else []) + [
        ("arvalid", o, 0), ("arready", i, 0), ("rdata", i, 32), ("rresp", i, 2), ("rvalid", i, 0),
        ("rready", o, 0)]
    return [("%s_%s" % (pfx, n), d, w) for n, d, w in L]


def ty(w):
    return "std_logic" if w == 0 else "std_logic_vector(%d downto 0)" % (w - 1)


def render():
    na, nc = len(mons("a")), len(mons("c"))
    ports = [("aclk", "in", 0), ("arst", "in", 0), ("aclk_a", "in", 0), ("aresetn_a", "in", 0),
             ("bclk", "in", 0), ("init_clk", "in", 0)]
    for pfx, mode, aw, prot in AXIL:
        ports += axil_ports(pfx, mode, aw, prot)
    for intf, _, kind, _, _ in MONITORS:
        ports += [(pn, "in", w) for pn, _, w in mon_ports(intf, kind)]
    ports += [("card_busy", "in", 0), ("vcc_code", "in", 32), ("vcc_new", "in", 2),
              ("ce_core", "out", 0), ("ce_a", "out", 0), ("ce_b", "out", 0), ("gt_pd", "out", 0),
              ("ext_rstn", "out", 0), ("asleep", "out", 0)]
    wn = max(len(p[0]) for p in ports)
    L = ["-- rtl/jc_pwr_top.vhd -- GENERATED by tools/gen_jc_pwr_top.py. DO NOT HAND-EDIT.",
         "-- The block-design module-reference top of the Jungle Cat idle-power controller (cell",
         "-- `pwr` under JC_IDLE_PWR=1, hw/jc/card/gen_jc_card.py): rtl/jc_pwr_ctl.vhd, the host",
         "-- shim rtl/jc_axil_sleep_shim.vhd (ctl/m_axil -> s_axil, m_axil -> axil2eng), the seam",
         "-- guard rtl/jc_axil_sleep_guard.vhd (tok/m_seam -> s_seam, m_seam -> fk33_seam_0), and",
         "-- one rtl/jc_axi_ost_mon.vhd per MONITOR interface (a BD monitor riding on the net it",
         "-- watches; tools/gen_jc_pwr_top.py MONITORS is the table)."]
    L2 = ["--", "-- Monitors on aclk_a (%d): %s" % (na, ", ".join(m[0] for m in mons("a")))]
    L2 += ["-- Monitors on aclk (%d): %s" % (nc, ", ".join(m[0] for m in mons("c")))]
    for intf, dom, kind, pin, what in MONITORS:
        L2.append("--   %-8s %s %-4s on %-12s %s" % (intf, dom, kind, pin, what))
    L2 += ["library ieee;", "use ieee.std_logic_1164.all;", "",
           "entity %s is" % ENTITY,
           "  generic(WIN : positive := 125000; VOK_WIN : positive := 125000; HAS_GT : boolean := false;",
           "          RST_DELAY : positive := 4096);",
           "  port("]
    pl = ["    %-*s : %-3s %s" % (wn, n, d, ty(w)) for n, d, w in ports]
    L2 += [p + (";" if i < len(pl) - 1 else ");") for i, p in enumerate(pl)]
    L2 += ["end entity;", "", "architecture rtl of %s is" % ENTITY,
           "  -- interface declarations: in the ARCHITECTURE (rtl/jc_tok_top.vhd's note: declared in",
           "  -- the entity, Vivado's module-reference reader misread them)",
           "  attribute X_INTERFACE_INFO : string;",
           "  attribute X_INTERFACE_PARAMETER : string;",
           "  attribute X_INTERFACE_MODE : string;"]
    busc = ":".join([p for p, _, _, _ in AXIL] + [m[0] for m in mons("c")])
    busa = ":".join(m[0] for m in mons("a"))
    L2 += [
        '  attribute X_INTERFACE_INFO of aclk : signal is "xilinx.com:signal:clock:1.0 aclk CLK";',
        '  attribute X_INTERFACE_PARAMETER of aclk : signal is "ASSOCIATED_BUSIF %s, ASSOCIATED_RESET arst";' % busc,
        '  attribute X_INTERFACE_INFO of aclk_a : signal is "xilinx.com:signal:clock:1.0 aclk_a CLK";',
        '  attribute X_INTERFACE_PARAMETER of aclk_a : signal is "ASSOCIATED_BUSIF %s, ASSOCIATED_RESET aresetn_a";' % busa,
        '  attribute X_INTERFACE_INFO of bclk : signal is "xilinx.com:signal:clock:1.0 bclk CLK";',
        '  attribute X_INTERFACE_INFO of init_clk : signal is "xilinx.com:signal:clock:1.0 init_clk CLK";',
        '  attribute X_INTERFACE_INFO of arst : signal is "xilinx.com:signal:reset:1.0 arst RST";',
        '  attribute X_INTERFACE_PARAMETER of arst : signal is "POLARITY ACTIVE_HIGH";',
        '  attribute X_INTERFACE_INFO of aresetn_a : signal is "xilinx.com:signal:reset:1.0 aresetn_a RST";',
        '  attribute X_INTERFACE_PARAMETER of aresetn_a : signal is "POLARITY ACTIVE_LOW";',
        '  attribute X_INTERFACE_INFO of ext_rstn : signal is "xilinx.com:signal:reset:1.0 ext_rstn RST";',
        '  attribute X_INTERFACE_PARAMETER of ext_rstn : signal is "POLARITY ACTIVE_LOW";',
    ]
    for intf, _, kind, _, _ in MONITORS:
        proto, rw = KINDS[kind][0], KINDS[kind][1]
        mp = mon_ports(intf, kind)
        for k, (pn, ln, _) in enumerate(mp):
            L2.append('  attribute X_INTERFACE_INFO of %s : signal is "xilinx.com:interface:aximm:1.0 %s %s";'
                      % (pn, intf, ln))
            if k == 0:
                L2.append('  attribute X_INTERFACE_MODE of %s : signal is "monitor";' % pn)
                L2.append('  attribute X_INTERFACE_PARAMETER of %s : signal is "PROTOCOL %s, READ_WRITE_MODE %s%s";'
                          % (pn, proto, rw, ", SUPPORTS_NARROW_BURST 1" if kind in NARROW else ""))
    L2 += [
        "  signal a_idle : std_logic_vector(%d downto 0);" % (na - 1),
        "  signal c_idle : std_logic_vector(%d downto 0);" % (nc - 1),
        "  signal a_err : std_logic_vector(%d downto 0);" % (na - 1),
        "  signal c_err : std_logic_vector(%d downto 0);" % (nc - 1),
        "  signal a_err_or, c_err_or : std_logic := '0';",
        "  signal arst_a, clr_c, clr_a : std_logic;",
        "  signal hold, closed : std_logic;",
        "  signal h_busy, h_pend, h_hit, s_busy, s_pend, s_hit : std_logic;",
        "  signal prb_req, prb_done : std_logic;",
        "  signal prb_data : std_logic_vector(31 downto 0);",
        "  signal prb_resp : std_logic_vector(1 downto 0);",
        "  signal lwe, lre : std_logic;",
        "  signal law, lra : std_logic_vector(5 downto 0);",
        "  signal lwd, lrd : std_logic_vector(31 downto 0);",
        "  signal lws : std_logic_vector(3 downto 0);",
        "begin",
        "  arst_a <= not aresetn_a;",
        "",
        "  -- one monitor per watched port; an absent channel is tied idle (WLAST '1' on AXI-Lite)",
    ]
    for dom, sig_idle, sig_err, clk, rst, clr in (("a", "a_idle", "a_err", "aclk_a", "arst_a", "clr_a"),
                                                  ("c", "c_idle", "c_err", "aclk", "arst", "clr_c")):
        for k, (intf, _, kind, _, _) in enumerate(mons(dom)):
            rd, wr, wl = KINDS[kind][5], KINDS[kind][6], KINDS[kind][7]

            def s(n, present, tie="'0'"):
                return ("%s_%s" % (intf, n)) if present else tie
            L2 += [
                "  u_%s : entity work.jc_axi_ost_mon" % intf,
                "    port map(clk => %s, rst => %s, clr => %s," % (clk, rst, clr),
                "             ar_v => %s, ar_r => %s, r_v => %s, r_r => %s, r_l => %s,"
                % (s("arvalid", rd), s("arready", rd), s("rvalid", rd), s("rready", rd), s("rlast", rd)),
                "             aw_v => %s, aw_r => %s, w_v => %s, w_r => %s, w_l => %s,"
                % (s("awvalid", wr), s("awready", wr), s("wvalid", wr), s("wready", wr),
                   s("wlast", wl, "'1'")),
                "             b_v => %s, b_r => %s," % (s("bvalid", wr), s("bready", wr)),
                "             idle => %s(%d), err => %s(%d), rd_out => open, wr_out => open);"
                % (sig_idle, k, sig_err, k),
            ]
    L2 += [
        "",
        "  process(aclk_a)",
        "  begin",
        "    if rising_edge(aclk_a) then",
        "      if unsigned(a_err) /= 0 then a_err_or <= '1'; else a_err_or <= '0'; end if;",
        "    end if;",
        "  end process;",
        "  process(aclk)",
        "  begin",
        "    if rising_edge(aclk) then",
        "      if unsigned(c_err) /= 0 then c_err_or <= '1'; else c_err_or <= '0'; end if;",
        "    end if;",
        "  end process;",
        "",
        "  host : entity work.jc_axil_sleep_shim",
        "    port map(clk => aclk, rst => arst, hold => hold, closed => closed,",
        "             pend => h_pend, busy => h_busy, hit => h_hit,",
        "             prb_req => prb_req, prb_done => prb_done, prb_data => prb_data, prb_resp => prb_resp,",
    ]
    for pfx, mode, aw, prot in AXIL[:2]:
        side = "s" if mode == "slave" else "m"
        names = [n for n, _, _ in axil_ports(pfx, mode, aw, prot)]
        L2.append("             " + ", ".join("%s_%s => %s" % (side, n.split("_", 2)[2], n) for n in names) + ",")
    L2 += [
        "             lwe => lwe, law => law, lwd => lwd, lws => lws, lra => lra, lre => lre, lrd => lrd);",
        "",
        "  seam : entity work.jc_axil_sleep_guard",
        "    generic map(AW => 12)",
        "    port map(clk => aclk, rst => arst, hold => hold, closed => closed,",
        "             pend => s_pend, busy => s_busy, hit => s_hit,",
    ]
    names = [n for n, _, _ in axil_ports("s_seam", "slave", 12, False)]
    L2.append("             " + ", ".join("s_%s => %s" % (n.split("_", 2)[2], n) for n in names) + ",")
    names = [n for n, _, _ in axil_ports("m_seam", "master", 12, False)]
    L2.append("             " + ", ".join("m_%s => %s" % (n.split("_", 2)[2], n) for n in names) + ");")
    L2 += [
        "",
        "  ctl : entity work.jc_pwr_ctl",
        "    generic map(NMON_A => %d, NMON_C => %d, NSLR => 2, WIN => WIN, VOK_WIN => VOK_WIN," % (na, nc),
        "                RST_DELAY => RST_DELAY, HAS_GT => HAS_GT)",
        "    port map(clk => aclk, rst => arst, aclk_a => aclk_a, arstn_a => aresetn_a, bclk => bclk,",
        "             init_clk => init_clk,",
        "             lwe => lwe, law => law, lwd => lwd, lws => lws, lra => lra, lre => lre, lrd => lrd,",
        "             mon_a_idle => a_idle, mon_a_err => a_err_or, mon_c_idle => c_idle,",
        "             mon_c_err => c_err_or, mon_clr => clr_c, mon_clr_a => clr_a,",
        "             card_busy => card_busy,",
        "             host_busy => h_busy, host_pend => h_pend, host_hit => h_hit,",
        "             seam_busy => s_busy, seam_pend => s_pend, seam_hit => s_hit,",
        "             prb_req => prb_req, prb_done => prb_done, prb_data => prb_data, prb_resp => prb_resp,",
        "             vcc_code => vcc_code, vcc_new => vcc_new,",
        "             gate_hold => hold, gate_closed => closed,",
        "             ce_core => ce_core, ce_a => ce_a, ce_b => ce_b, gt_pd => gt_pd,",
        "             ext_rstn => ext_rstn, asleep => asleep);",
        "end architecture;",
    ]
    L2.insert(L2.index("library ieee;"), "")
    L2 = L2[:L2.index("library ieee;") + 2] + ["use ieee.numeric_std.all;"] + L2[L2.index("library ieee;") + 2:]
    stamp = genstamp.stamp(["python3", "tools/gen_jc_pwr_top.py"], [], comment="--")
    return "\n".join(L) + "\n" + stamp + "\n".join(L2) + "\n"


def main(argv):
    text = render()
    if "--check" in argv:
        cur = open(OUT).read() if os.path.exists(OUT) else None
        if cur != text:
            print("JCPWRTOP_CHECK: STALE %s" % os.path.relpath(OUT, REPO))
            return 1
        print("JCPWRTOP_CHECK: OK")
        return 0
    with open(OUT, "w") as f:
        f.write(text)
    print("wrote %s (%d bytes)" % (OUT, len(text)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
