#!/usr/bin/env python3
"""hw/jc/card/gen_jc_card.py -- the Jungle Cat (VU35P, no PCIe) block design for the
Qwen3.8-27B inference card.  Emits three files beside this script:

    jc_card_bd.tcl   the block design `jcc`, sourced inside a project that already holds
                     the VHDL (Task 9's build_card.tcl);
    jc_card.xdc      pins and the board clock, copied from hw/jc/loader/jc_loader.xdc;
    jc_card_top.vhd  the synthesis top: the BD wrapper plus the USER3 BSCANE2 wrapper.

WHAT IS IN THE BD
-----------------
    sysclk (BC26/BC27, 200 MHz LVDS) -> IBUFDS -> clk_wiz_0
        clk_out1 100 MHz         HBM APB_0/1_PCLK (apb_rst)
        clk_out2 200 MHz         HBM_REF_CLK_0/1
        clk_out3 JC_CLK_CORE_MHZ clk_core: the engine, the card, the seam, the grant,
                                 the loader, the ctl core, jtag_hbm, every interconnect
                                 and EVERY enabled HBM AXI port.  One clock net, no AXI
                                 clock converter anywhere.
    hbm (2 stacks, 8 GB, all 32 SAXI enabled)
        SAXI_00                  loader (jc_loader_top, the USER4 loader, unchanged)
        SAXI_01..15, SAXI_17..29 eng m00..m27 (gen_pcieep.ENG_PORT_MAP)
        SAXI_16                  hbm_sc smartconnect <- jtag_hbm, ctl read master
        SAXI_30, SAXI_31         bcgrant m0, m1 (gen_pcieep.CARD_SAXI): the B/C grant's
                                 POOL.  Neither port is "B's" or "C's": bc_port_grant
                                 gives both to whichever of B and C holds the grant
                                 (rtl/bc_port_grant.vhd's mux: B read on m0 and B
                                 write on m1; C read 0 and C write on m0, C read 1
                                 on m1).
    eng, fk33_seam_0, card, bcgrant   the FK33 card cells, wired by gen_pcieep.py's own
                                 emission functions (imported, not copied)
    ctl (jc_ctl_core)            the USER3 control core: AXI-Lite master -> axil2eng
                                 (engine control 0x12000, activation writer 0x13000,
                                 seam 0xE000); AXI4 read-only master -> hbm_sc
    tok (jc_tok_top)             the on-fabric token loop (plan 2026-11-04 Task 7):
                                 s_host <- axil2eng at 0xE000 (the host's seam window;
                                 the seam sits BEHIND it on tok/m_seam), s_ctl <- axil2eng
                                 at 0x20000 (64K, the loop's registers), m_hbm -> hbm_sc
                                 S02 (the embedding gather), m_axis_tx/s_axis_rx <-> aur
    gtgclk (jc_gtg_clk)          156.25 MHz for the QPLL's GTGREFCLK (through the netlist
                                 ECO, build_card.tcl) and init_clk 1250/INIT_DIV MHz
    aur (Aurora 64B66B, IP)      1 lane, TX/RX simplex, 10.3125 Gb/s, GTYE4_CHANNEL_X0Y0;
                                 every input not driven by tok/gtgclk is tied from
                                 hw/jc/link/aurora_ties.py (tie_<port> xlconstant cells)
No XDMA, no PCIe, no aux domain, no thermal guard (see THERMAL below).  SYSMON only under
JC_SYSMON=1: a read-only fabric readout (rtl/jc_sysmon_win.vhd), which acts on nothing.

THE CARD WIRING IS gen_pcieep.py's, BY IMPORT
--------------------------------------------
gen_pcieep.py reads its configuration from the environment at import time, so this
generator imports it under a PINNED environment (PCIEEP_ENV below: build 20's card
levers and the 27B model) and calls its section functions: _eng_cell_lines,
_eng_hbm_lines, _seam_block, the _card_*_lines sections, _eng_hbm_addr_text,
_core_clk_sentinel, UNCONNECTED_PIN_CHECK, check_reset_topology, check_seam_tieoff.
Where the FK33 board differs (the HBM AXI clock is xdma/axi_aclk there, the engctl
smartconnect has two clocks, the grant needs clock converters) the functions take a
`one_clock` / clock-net argument whose default is the FK33 text, byte for byte.

THE 27B CARD WRAPPER
--------------------
fk33_card has no generics in the BD: hw/fk33/gen_fk33_card.py folds them into
hw/fk33/rtl/fk33_card.vhd, and gen_pcieep.py derives the seam's REGMAX/HADDR_W, CAPS
and MAXPOS from that file.  The committed wrapper is the 9B, so this generator
REFUSES to run in place unless that file's GENSTAMP carries JC_CARD_ENV (the 27B
build 27B-1 generics).  When it does not, it runs itself in a SCRATCH copy of the
tracked tree (--scratch, default ~/regress_scratch/gen_jc_card): gen_fk33_card.py
under JC_CARD_ENV there, then this generator in place there, emitting back here.
So `python3 hw/jc/card/gen_jc_card.py` reproduces the committed outputs from the
repository as it stands, and a build tree whose card is already the 27B one
(Task 9's run_card.sh) generates in place.

compose4_top.vhd IS NOT USED.  hw/fk33/rtl/compose4_top.vhd is a 9B fit-and-route
top whose nine instances are deliberately NOT wired to each other ("THE SUBSYSTEMS
ARE NOT WIRED TO EACH OTHER", its header).  It is not the FK33 card's composition
and reusing it would be less faithful, not more.

THERMAL.  The FK33's fk33_thermal guard drives eng/compute_halt from SYSMON and the
HBM temperature outputs.  The Jungle Cat has no fabric thermal guard, so compute_halt
is the OR of the two HBM stacks' DRAM_x_STAT_CATTRIP (ruling, review round 1): an
HBM over-temperature trip stops new A jobs.  There is no die-temperature halt.

THE 27B MODEL PACKAGE.  hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd is written by
gen_pcieep.model_pkg_text() (gen_pcieep.py's own writer for it) and committed; the BD
Tcl adds it to the project, refuses rtl/model_cfg_pkg.vhd, and reads back the card's
hr_addr/hw_addr width (HADDR_W 15, the 27B wrapper's) and the seam's REGMAX/HADDR_W.

INPUTS.  Three, stamped: JC_CLK_CORE_MHZ (integer MHz, 50..250, default 200);
JC_LINK_RATE (10.3125 only: the 1.25 Gb/s core has no GTYE4_COMMON for the gtg ECO and
its quad has no board refclk, Task 5 ruling); JC_LINK_REFCLK (gtg only, the default; pin
is refused, final ruling 2026-11-11: AK38/AK39 are undriven on the board; build_card.tcl
reads it from this GENSTAMP and refuses anything but gtg).  The
FK33_* values are pinned in this file, not read; a caller environment that sets one
of them to a DIFFERENT value is refused rather than silently overridden.

No Vivado runs here.  Check with:  python3 -m pytest hw/jc/card/test_gen_jc_card.py -q
Staleness:                          python3 hw/jc/card/gen_jc_card.py --check
"""
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tools"))
import genstamp  # noqa: E402

OUT_TCL = "jc_card_bd.tcl"
OUT_XDC = "jc_card.xdc"
OUT_TOP = "jc_card_top.vhd"
LOADER_XDC = os.path.join(REPO, "hw", "jc", "loader", "jc_loader.xdc")
CARD_RTL = os.path.join(REPO, "hw", "fk33", "rtl", "fk33_card.vhd")
SCRATCH_MARK = ".gen_jc_card_scratch"

BD_NAME = "jcc"
PART = "xcvu35p-fsvh2104-2L-e"       # the build's part (Task 9); not used in the BD text

# ---- the one input ------------------------------------------------------------------
CLK_CORE_ENV = "JC_CLK_CORE_MHZ"
CLK_CORE_DEFAULT = 200


def clk_core_mhz(env=None):
    """JC_CLK_CORE_MHZ as an integer.  50..250 is gen_pcieep.py's own bound on the
    core clock (FK33_ENG_CORE_MHZ, which this value is passed as); an integer because
    the HBM IP's USER_AXI_INPUT_CLK_FREQ is an integer MHz."""
    env = os.environ if env is None else env
    v = env.get(CLK_CORE_ENV) or None
    if v is None:
        return CLK_CORE_DEFAULT
    if not re.fullmatch(r"\d+", v):
        sys.exit("ABORT: %s=%r is not an integer number of MHz." % (CLK_CORE_ENV, v))
    mhz = int(v)
    if not 50 <= mhz <= 250:
        sys.exit("ABORT: %s=%d is outside 50..250 MHz." % (CLK_CORE_ENV, mhz))
    return mhz


def stamp_inputs(env=None):
    env = os.environ if env is None else env
    link_rate(env)
    link_refclk(env)
    a_split(env)
    a_levers(env)
    b_levers(env)
    b_nb_eng(env)
    # JC_SWG_LEVERS is stamped ONLY WHEN SET (spec 2026-12-01-jc-swiglu-wide-design section
    # 2 item 1): an "(unset)" row would move every levers-off output by one line, and those
    # are pinned byte-identical (test_gen_jc_card.py, swg_ tests).  An absent row is unset:
    # build_card.tcl reads it that way.
    swg = [("env", SWG_LEVERS_ENV, "1")] if swg_levers(env) else []
    # JC_NORM_LEVERS the same way (spec 2026-12-02-jc-norm-wide-design section 2 item 7).
    swg += [("env", NORM_LEVERS_ENV, "1")] if norm_levers(env) else []
    # the N1 knobs the same way (plan 2026-12-02-jc-n1-levers Task 15)
    swg += [("env", BW_LEVERS_ENV, "1")] if bw_levers(env) else []
    swg += [("env", CW_LEVERS_ENV, "1")] if cw_levers(env) else []
    swg += [("env", AH_LEVERS_ENV, "1")] if ah_levers(env) else []
    # the N2 knob the same way (plan 2026-12-02-jc-n2-b-movers Task 11)
    swg += [("env", BG_LEVERS_ENV, "1")] if bg_levers(env) else []
    # the TP phase 1 knob the same way (plan 2026-12-03-jc-tp-phase1 Task 13)
    swg += [("env", TP_LEVERS_ENV, "1")] if tp_levers(env) else []
    # the TP phase 3 knob the same way (plan 2026-12-05-jc-tp-phase3 Task 7)
    swg += [("env", TP_LINK_ENV, "1")] if tp_link(env) else []
    # C's levers the same way (2026-12-08, c-levers)
    swg += [("env", C_LEVERS_ENV, "1")] if c_levers(env) else []
    # the norm fuse lever the same way (2026-12-09, norm-fuse)
    swg += [("env", NFUSE_LEVERS_ENV, "1")] if nfuse_levers(env) else []
    # x direct the same way (2026-12-09, xdirect)
    swg += [("env", XDIRECT_LEVERS_ENV, "1")] if xdirect_levers(env) else []
    # the TP cores' block-sync window the same way (2026-12-10, link-rxinit): stamped only when set
    swg += [("env", AUR_SHCNT_ENV, str(aur_shcnt(env)))] if aur_shcnt(env) is not None else []
    swg += [("env", AUR_CBPERIOD_ENV, str(aur_cbperiod(env)))] if aur_cbperiod(env) is not None else []
    # lever 2, the A front-end prefetch, the same way (2026-12-10, a-prefetch)
    swg += [("env", APREF_LEVERS_ENV, "1")] if apref_levers(env) else []
    # the token loop's CONTINUE mode the same way (2026-12-03, prompt cache)
    swg += [("env", TOK_CONT_ENV, "1")] if tok_cont(env) else []
    # the fabric SYSMON readout the same way (2026-12-03): stamped only when set
    swg += [("env", SYSMON_ENV, "1")] if sysmon_on(env) else []
    # the idle-power knobs the same way (2026-12-03, spec 2026-12-03-jc-idle-power-design)
    swg += [("env", IDLE_PWR_ENV, "1")] if idle_pwr(env) else []
    swg += [("env", GT_PD_ENV, "1")] if gt_pd(env) else []
    swg += [("env", HBM_SR_ENV, "1")] if hbm_sr(env) else []
    return swg + [("env", A_LEVERS_ENV, env.get(A_LEVERS_ENV) or None),
            ("env", B_LEVERS_ENV, env.get(B_LEVERS_ENV) or None),
            ("env", B_NB_ENG_ENV, env.get(B_NB_ENG_ENV) or None),
            ("env", CLK_CORE_ENV, env.get(CLK_CORE_ENV) or None),
            ("env", LINK_RATE_ENV, env.get(LINK_RATE_ENV) or None),
            ("env", LINK_REFCLK_ENV, env.get(LINK_REFCLK_ENV) or None),
            ("env", A_TILED_ENV, env.get(A_TILED_ENV) or None),
            ("env", A_SPLIT_ENV, env.get(A_SPLIT_ENV) or None)]


def stamp_block(comment, env=None):
    inputs = stamp_inputs(env)
    cmd = ([f"{n}={v}" for (_, n, v) in sorted(inputs) if v]
           + ["python3", "hw/jc/card/gen_jc_card.py"])
    return genstamp.stamp(cmd, inputs, comment=comment)


# ---- pinned configuration -----------------------------------------------------------
# hw/fk33/gen_fk33_card.py's environment for the 27B card wrapper: build 27B-1's
# (docs/superpowers/plans/2026-09-23-27b-two-card.md Task 4, and the GENSTAMP of
# /mnt/storage/fk33_builds/wt27/hw/fk33/rtl/fk33_card.vhd).  None = unset.
JC_CARD_ENV = {
    "FK33_A_LEVERS": None,            # "1" under JC_A_LEVERS=1: see jc_card_env()
    "FK33_B_LEVERS": None,            # "1" under JC_B_LEVERS=1: see jc_card_env()
    "FK33_B_NB_ENG": None,            # JC_B_NB_ENG (default 1) under JC_B_LEVERS=1
    "FK33_A_ROWS_IF": None,
    "FK33_C_KV_BLOCK": "16",
    "FK33_C_MAXPOS": "16384",
    "FK33_MODEL": "QWEN38_27B",
}


def model_name(env=None):
    """The model record the card is built for: QWEN38_27B, or QWEN38_27B_TP2 (the TP die's
    half shape) under JC_TP_LEVERS=1 (plan 2026-12-03-jc-tp-phase1)."""
    return "QWEN38_27B_TP2" if tp_levers(env) else "QWEN38_27B"


def pkg_rel(env=None):
    """The committed model package the BD compiles (gen_pcieep.py's model_pkg_text)."""
    return "hw/fk33/gen/model_cfg_pkg_%s.vhd" % model_name(env)


def pcieep_env(mhz, env=None):
    """gen_pcieep.py's environment: build 20's card levers (FK33_CB_STYLE=distributed)
    and the 27B model (the TP2 half shape under JC_TP_LEVERS=1), with the core clock at
    clk_core.  Every one of gen_pcieep's STAMP_ENV_NAMES is listed (checked after import),
    so none is left to the caller."""
    return {
        "FK33_CARD": "1",
        "FK33_CB_STYLE": "distributed",
        "FK33_ENG": None,
        "FK33_ENG_CORE_MHZ": str(mhz),
        "FK33_ENG_FAST_MHZ": None,
        "FK33_ENG_SPLIT_CLK": None,
        "FK33_FLATTEN": None,
        "FK33_MODEL": model_name(env),
        "FK33_SYNTH_JOBS": None,
        "FK33_SYNTH_THREADS": None,
    }


def _refuse_conflicting_env(mhz, env=None):
    env = os.environ if env is None else env
    want = jc_card_env(env)
    want.update(pcieep_env(mhz, env))
    bad = []
    for k, v in sorted(want.items()):
        got = env.get(k) or None
        if got is None:
            continue
        if k == "FK33_ENG_CORE_MHZ":
            try:
                same = float(got) == float(v)
            except ValueError:
                same = False
        else:
            same = got == v
        if not same:
            bad.append("%s=%s (this generator pins %s)" % (k, got, v or "(unset)"))
    if bad:
        sys.exit("ABORT: the environment sets %d value(s) gen_jc_card.py pins:\n  %s\n"
                 "The Jungle Cat card's configuration is fixed in this file; unset them "
                 "(the core clock is %s)." % (len(bad), "\n  ".join(bad), CLK_CORE_ENV))


# ==== jc_ctl_core PORT TABLE ==========================================================
# THE ONE PLACE THE USER3 CONTROL CORE'S BD FACE IS NAMED.  Its RTL (rtl/jc_ctl_core.vhd,
# plan Task 4) was being written in parallel when this was generated; when it lands,
# update THIS TABLE to its entity and regenerate.  Rules the entity must keep
# (hw/fk33/CLAUDE.md block-design traps): the module-reference top is VHDL-93 with
# std_logic / std_logic_vector ports, literal widths, and inputs WITHOUT defaults.
#
# BSCANE2 PLACEMENT.  Plan Task 4 makes jc_ctl_core the BSCAN-free core (its bench
# drives TCK directly) and hw/jc/ctl/rtl/jc_ctl_rx.vhd the BSCANE2 JTAG_CHAIN => 3 +
# BUFG wrapper, jc_frame_rx's shape.  So jc_card_top.vhd instantiates jc_ctl_rx and the
# six JTAG signals cross into the BD as external ports (CTL_JTAG).  If jc_ctl_core
# instead swallows jc_ctl_rx, empty CTL_JTAG and set CTL_RX_ENTITY = None.
CTL_MODULE = "jc_ctl_core"        # create_bd_cell -type module -reference <this>
CTL_CELL = "ctl"
CTL_CLK = "aclk"                  # clk_core
CTL_RST = "arst"                  # active HIGH, from core_reset/peripheral_reset
CTL_AXIL_INTF = "m_axil"          # AXI-Lite master (32-bit addr/data) -> axil2eng/S00_AXI
CTL_MEM_INTF = "m_axi"            # AXI4 read-only master (33-bit addr, 256-bit data,
                                  #   ARLEN <= 15) -> hbm_sc/S01_AXI -> hbm/SAXI_16
# (ctl pin, direction seen from the ctl core, BD external port, jc_ctl_rx pin)
CTL_JTAG = [
    ("tck",     "in",  "ctl_tck",     "tck_o"),
    ("sel",     "in",  "ctl_sel",     "sel_o"),
    ("capture", "in",  "ctl_capture", "capture_o"),
    ("shift",   "in",  "ctl_shift",   "shift_o"),
    ("tdi",     "in",  "ctl_tdi",     "tdi_o"),
    ("tdo",     "out", "ctl_tdo",     "tdo_i"),
]
CTL_RX_ENTITY = "jc_ctl_rx"       # in jc_card_top.vhd; BSCANE2 JTAG_CHAIN => 3
# ==== end jc_ctl_core PORT TABLE ======================================================

LOADER_CELL = "loader"
LOADER_INTF = "m_axi"
HBM_SC_CELL = "hbm_sc"
CORE_CLK = "clk_wiz_0/clk_out3"
CORE_RSTN = "core_reset/peripheral_aresetn"
CORE_RST = "core_reset/peripheral_reset"
APB_CLK = "clk_wiz_0/clk_out1"
REF_CLK = "clk_wiz_0/clk_out2"
# Board pins.  The names are the loader BD's, so jc_loader.xdc's lines apply verbatim.
TOP_PORTS = [("sysclk_clk_p", "in"), ("sysclk_clk_n", "in"), ("fan_ctl", "out"),
             ("LED_A", "out"), ("LED_B", "out"), ("LED_C", "out"), ("LED_D", "out")]
LOADER_PINS = [("fan_ctl", "fan_ctl"), ("led_a", "LED_A"), ("led_b", "LED_B"),
               ("led_c", "LED_C"), ("led_d", "LED_D")]
N_MODULE_REFS = 8     # loader, ctl, eng, fk33_seam_0, card, bcgrant, tok, gtgclk

# ==== the token loop and the die-to-die link (plan 2026-11-04 Task 7) ===================
TOK_MODULE, TOK_CELL = "jc_tok_top", "tok"
GTG_MODULE, GTG_CELL = "jc_gtg_clk", "gtgclk"
AUR_VLNV, AUR_CELL = "xilinx.com:ip:aurora_64b66b:12.0", "aur"
TOK_CTL_BASE = 0x00020000
TOK_N_EMBD = 5120                                 # the 27B model's embedding width
LINK_NLANES = 1                                   # spec 1b.2: first build, GTYE4_CHANNEL_X0Y0
LINK_RATE_ENV, LINK_REFCLK_ENV = "JC_LINK_RATE", "JC_LINK_REFCLK"
AURORA_CFG = os.path.join(REPO, "hw", "jc", "link", "aurora_cfg.tcl")
AUR_WRAP = os.path.join(REPO, "hw", "jc", "link", "rtl", "jc_aurora_wrap_l1.vhd")
GT_TOP_PORTS = [("gt_tx_txp", "out", 1), ("gt_tx_txn", "out", 1),
                ("gt_rx_rxp", "in", 1), ("gt_rx_rxn", "in", 1),
                ("gt_refclk_clk_p", "in", None), ("gt_refclk_clk_n", "in", None)]
# The MMCM site and its input net (IBERT G's; Task 5 ruling: in a BD the module reference
# sits under `inst`, so the plan's *gtgclk/u_mmcm matches nothing; *gtgclk/*u_mmcm matches one).
GTG_MMCM_LOC = "MMCM_X0Y2"
GTG_MMCM_PAT = "*%s/*u_mmcm" % GTG_CELL
sys.path.insert(0, os.path.join(REPO, "hw", "jc", "link"))
import aurora_ties  # noqa: E402


def gt_top_ports(env=None):
    """The card top's GT ports: the single PP core's, or under JC_TP_LINK the eight TP cores'
    (gt_tx<k>, gt_rx<k>) and the four quads' refclks (gt_refclk<q>), Vivado's <intf>_<member> names."""
    if not tp_link(env):
        return GT_TOP_PORTS
    out = []
    for k in range(TP_NCORE):
        out += [("gt_tx%d_txp" % k, "out", 1), ("gt_tx%d_txn" % k, "out", 1),
                ("gt_rx%d_rxp" % k, "in", 1), ("gt_rx%d_rxn" % k, "in", 1)]
    for q in range(TP_NCORE // 2):
        out += [("gt_refclk%d_clk_p" % q, "in", None), ("gt_refclk%d_clk_n" % q, "in", None)]
    return out


def tp_refclk_pins():
    """{q: [P, N]} of MGTREFCLK0 of quad X0Y<q>, read from aurora_cfg.tcl's JC_TP_REFCLK_PINS."""
    m = re.search(r"^set JC_TP_REFCLK_PINS \{(.*)\}$", open(AURORA_CFG).read(), re.M)
    if not m:
        sys.exit("ABORT: no `set JC_TP_REFCLK_PINS {...}` in %s" % AURORA_CFG)
    pins = dict((int(q), [p, n]) for q, p, n in re.findall(r"(\d+) \{(\w+) (\w+)\}", m.group(1)))
    if sorted(pins) != list(range(TP_NCORE // 2)):
        sys.exit("ABORT: JC_TP_REFCLK_PINS names quads %s" % sorted(pins))
    return pins


def refclk_pins():
    """[P, N] package pins of the Aurora core's nominal refclk, read from aurora_cfg.tcl's
    JC_REFCLK_PINS (Task 5 ruling: MGTREFCLK0 of quad X0Y0, AK38/AK39, UNDRIVEN on the board;
    the gtg ECO moves the QPLL to GTGREFCLK so the pin is never used). Read, not copied, so
    the IP's pick and the XDC cannot differ."""
    m = re.search(r"^set JC_REFCLK_PINS \{(\w+) (\w+)\}", open(AURORA_CFG).read(), re.M)
    if not m:
        sys.exit("ABORT: no `set JC_REFCLK_PINS {P N}` in %s" % AURORA_CFG)
    return [m.group(1), m.group(2)]


def link_rate(env=None):
    """JC_LINK_RATE. Only 10.3125 is built: the 1.25 Gb/s core (l1slow) runs the CPLL with no
    GTYE4_COMMON, so the gtg ECO cannot give it a refclk and the board drives none on that
    quad (Task 5 ruling: the fallback is not usable on silicon as configured)."""
    env = os.environ if env is None else env
    v = env.get(LINK_RATE_ENV) or "10.3125"
    if v == "1.25":
        sys.exit("ABORT: %s=1.25: the 1.25 Gb/s core has no GTYE4_COMMON, so the gtg ECO cannot "
                 "apply and its quad has no board refclk (Task 5 ruling); not wired into the card"
                 % LINK_RATE_ENV)
    if v != "10.3125":
        sys.exit("ABORT: %s=%s; the built rate is 10.3125 (spec 1b.2)" % (LINK_RATE_ENV, v))
    return v


def link_refclk(env=None):
    env = os.environ if env is None else env
    v = env.get(LINK_REFCLK_ENV) or "gtg"
    if v == "pin":
        pp, pn = refclk_pins()
        sys.exit("ABORT: %s=pin: the IP's nominal refclk pins %s/%s (MGTREFCLK0 of quad X0Y0) are "
                 "undriven on the Jungle Cat board, so the link could never lock (final ruling "
                 "2026-11-11; Task 5 refclk ruling). Use gtg." % (LINK_REFCLK_ENV, pp, pn))
    if v != "gtg":
        sys.exit("ABORT: %s=%s; only gtg (jc_gtg_clk's MMCM on GTGREFCLK, the ECO) is built"
                 % (LINK_REFCLK_ENV, v))
    return v


# ---- the a450 subsystem A (plan 2026-11-12-a450-per-port-tiles, Tasks 8 and 9) -------
# JC_A_TILED=1 builds rtl/mv4i_tiled.vhd behind the engine's descriptor plane (the same
# values bit for bit).  JC_A_CLK_SPLIT=1 (needs JC_A_TILED=1) adds aclk_a, a second MMCM
# at ACLK_A_MHZ on clk_out2, moves the engine's hbm_aclk and all 32 HBM AXI ports onto
# it, and puts the four non-engine HBM masters (loader SAXI_00, hbm_sc SAXI_16, the B/C
# grant SAXI_30/31) behind clock converters.  Both unset: the card as it is.
# Task 9b (docs/debugging/2026-11-15_a450-card-split-timing.md, fixes 5 and 7): under
# the split A's descriptor fetch (eng/m27_axi, SAXI_29) runs on clk_core and crosses through
# its own converter d_cdc; and every converter (and hbm_sc) reaches its HBM port through an
# axi_register_slice on aclk_a (RS_CONFIG; hw/jc/a450/a450_bd.tcl builds the same chains for
# the gate, and hw/jc/a450/test_a450.py pins the two CONFIG sets equal).  build_card.tcl
# floorplans them beside their ports (hw/jc/a450/a450_pblocks.tcl a450_ip_chains).
A_TILED_ENV = "JC_A_TILED"
A_SPLIT_ENV = "JC_A_CLK_SPLIT"
ACLK_A = "clk_wiz_a/clk_out1"
ACLK_A_RSTN = "aclk_reset/peripheral_aresetn"
ACLK_A_MHZ = 450
# the register slice in front of each aclk_a-side converter's HBM port: every channel
# fully registered (REG_* 1), AXI3 (the HBM's protocol)
RS_CONFIG = (("PROTOCOL", "AXI3"), ("REG_AW", "1"), ("REG_AR", "1"), ("REG_W", "1"),
             ("REG_R", "1"), ("REG_B", "1"))
# A's descriptor master: the engine's last read master, on the last port of the map
D_INTF = "m%02d_axi"
D_CDC, D_RS = "d_cdc", "d_rs"


def rs_lines(name, src, port):
    """An axi_register_slice `name` on aclk_a from interface pin `src` to hbm/SAXI_<port>,
    RS_CONFIG set and read back."""
    cfg = " ".join("CONFIG.%s {%s}" % kv for kv in RS_CONFIG)
    return [
        "create_bd_cell -type ip -vlnv xilinx.com:ip:axi_register_slice:2.1 %s" % name,
        "set_property -dict [list %s] [get_bd_cells %s]" % (cfg, name),
        "foreach {k v} {%s} { jcc_want %s $k $v }" % (" ".join("%s %s" % kv for kv in RS_CONFIG), name),
        _c(ACLK_A, "%s/aclk" % name),
        _c(ACLK_A_RSTN, "%s/aresetn" % name),
        "connect_bd_intf_net [get_bd_intf_pins %s] [get_bd_intf_pins %s/S_AXI]" % (src, name),
        "connect_bd_intf_net [get_bd_intf_pins %s/M_AXI] [get_bd_intf_pins hbm/SAXI_%02d]"
        % (name, port),
    ]


def _flag(env, name):
    v = env.get(name) or "0"
    if v not in ("0", "1"):
        sys.exit("ABORT: %s=%r; it is 0 or 1" % (name, v))
    return v == "1"


def a_tiled(env=None):
    env = os.environ if env is None else env
    return _flag(env, A_TILED_ENV)


def a_split(env=None):
    env = os.environ if env is None else env
    split = _flag(env, A_SPLIT_ENV)
    if split and not a_tiled(env):
        sys.exit("ABORT: %s=1 needs %s=1: only the tiled A has an aclk_a domain"
                 % (A_SPLIT_ENV, A_TILED_ENV))
    return split


A_LEVERS_ENV = "JC_A_LEVERS"


def a_levers(env=None):
    """JC_A_LEVERS=1 (plan 2026-11-17-a-job-overhead): unit A's F1-F3 built into the card
    top (FK33_A_LEVERS=1 for gen_fk33_card.py) and the engine's x group port read
    (CONFIG.A_X_WIDE).  Needs JC_A_TILED=1: the group port exists in the tiled A only."""
    env = os.environ if env is None else env
    lv = _flag(env, A_LEVERS_ENV)
    if lv and not a_tiled(env):
        sys.exit("ABORT: %s=1 needs %s=1: F3's x group port exists in the tiled A only"
                 % (A_LEVERS_ENV, A_TILED_ENV))
    return lv


B_LEVERS_ENV = "JC_B_LEVERS"


def b_levers(env=None):
    """JC_B_LEVERS=1 (plan 2026-11-23-b-lanes-nwide): subsystem B at 16 recurrence lanes
    with gdn_state_store's narrow movers a beat wide (FK33_B_LEVERS=1 for
    gen_fk33_card.py: B_RECUR_LANES=16, B_NWIDE=true on the card top).  Needs
    JC_A_TILED=1, as JC_A_LEVERS does: it is built only on the tiled card."""
    env = os.environ if env is None else env
    lv = _flag(env, B_LEVERS_ENV)
    if lv and not a_tiled(env):
        sys.exit("ABORT: %s=1 needs %s=1: the B levers are built on the tiled card only"
                 % (B_LEVERS_ENV, A_TILED_ENV))
    # Task 16 (R31): the split B (B_CLK_SPLIT, rtl/gdn_bsplit.vhd) runs its movers and the
    # bst_* master on aclk_a and its block on bclk, both from clk_wiz_a.
    if lv and not a_split(env):
        sys.exit("ABORT: %s=1 needs %s=1: the split B runs on aclk_a and bclk, which "
                 "exist on the split card only" % (B_LEVERS_ENV, A_SPLIT_ENV))
    return lv


SWG_LEVERS_ENV = "JC_SWG_LEVERS"


def swg_levers(env=None):
    """JC_SWG_LEVERS=1 (spec 2026-12-01-jc-swiglu-wide-design): OP_VEC_SWG on the region
    file's group ports with swiglu_mem at eight lanes (FK33_SWG_LEVERS=1 for
    gen_fk33_card.py: SWG_WIDE=true, SWG_LANES=8 on the card top).  Needs JC_B_LEVERS=1:
    it is built on the levers card only, the one whose A_DRAIN_WIDE shares the group write
    port with it (sim/tb_llama_top_swgw_wdrain.vhd)."""
    env = os.environ if env is None else env
    lv = _flag(env, SWG_LEVERS_ENV)
    if lv and not b_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the SwiGLU lever is built on the levers card only"
                 % (SWG_LEVERS_ENV, B_LEVERS_ENV))
    return lv


NORM_LEVERS_ENV = "JC_NORM_LEVERS"


def norm_levers(env=None):
    """JC_NORM_LEVERS=1 (spec 2026-12-02-jc-norm-wide-design): OP_VEC_NORM's load, write-back
    and HBM gain drain on the region file's group ports with rmsnorm_bf_mem at eight lanes
    (FK33_NORM_LEVERS=1 for gen_fk33_card.py: NORM_WIDE=true, NORM_LANES=8 on the card top).
    Needs JC_SWG_LEVERS=1: it is built on top of the SwiGLU lever, whose wgmux/rgmux arms it
    shares (sim/tb_llama_top_normw_jc.vhd)."""
    env = os.environ if env is None else env
    lv = _flag(env, NORM_LEVERS_ENV)
    if lv and not swg_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the norm lever is built on top of the SwiGLU lever"
                 % (NORM_LEVERS_ENV, SWG_LEVERS_ENV))
    return lv


BW_LEVERS_ENV = "JC_BW_LEVERS"
CW_LEVERS_ENV = "JC_CW_LEVERS"
AH_LEVERS_ENV = "JC_AH_LEVERS"


def _n1_flag(env, name):
    """An N1 knob (plan 2026-12-02-jc-n1-levers): 0/1, and 1 needs JC_NORM_LEVERS=1 (the N1
    card is built on the norm lever's card, whose wgmux/rgmux arms B and C join)."""
    env = os.environ if env is None else env
    lv = _flag(env, name)
    if lv and not norm_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the N1 levers are built on top of the norm lever"
                 % (name, NORM_LEVERS_ENV))
    return lv


def bw_levers(env=None):
    """JC_BW_LEVERS=1: unit B's adapter on the region file's group ports (FK33_BW_LEVERS=1 for
    gen_fk33_card.py: B_GRP_WIDE=true on the card top; rtl/gdn_bsplit.vhd GRP_WIDE)."""
    return _n1_flag(env, BW_LEVERS_ENV)


def cw_levers(env=None):
    """JC_CW_LEVERS=1: unit C's adapter on the region file's group ports (FK33_CW_LEVERS=1
    for gen_fk33_card.py: C_GRP_WIDE=true on the card top)."""
    return _n1_flag(env, CW_LEVERS_ENV)


def ah_levers(env=None):
    """JC_AH_LEVERS=1: A's descriptor shape check by bit-serial search (the engine cell's
    CONFIG.SHAPE_FAST, rtl/matvec_int4_desc_axi.vhd); nothing in the card top changes."""
    return _n1_flag(env, AH_LEVERS_ENV)


NFUSE_LEVERS_ENV = "JC_NFUSE_LEVERS"


def nfuse_levers(env=None):
    """JC_NFUSE_LEVERS=1 (2026-12-09, docs/2026-12-09_norm-fuse.md): the norm's sum of squares
    taken as x is loaded, so rmsnorm_bf_mem skips its pass 1 (FK33_NFUSE_LEVERS=1 for
    gen_fk33_card.py: NORM_FUSE=true on the card top; rmsnorm_bf_mem FUSE_SSQ).  0/1, and 1 needs
    JC_NORM_LEVERS=1 (the benches ran on the norm lever's NORM_WIDE / NORM_LANES 8); nothing in
    the block design changes but the stamp."""
    env = os.environ if env is None else env
    lv = _flag(env, NFUSE_LEVERS_ENV)
    if lv and not norm_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the norm fuse lever is built on top of the norm lever"
                 % (NFUSE_LEVERS_ENV, NORM_LEVERS_ENV))
    return lv


XDIRECT_LEVERS_ENV = "JC_XDIRECT_LEVERS"


def xdirect_levers(env=None):
    """JC_XDIRECT_LEVERS=1 (2026-12-09, docs/2026-12-09_xdirect.md): a FLG_X_TAP step (norm,
    SwiGLU) also writes A's x memory as it writes its region, so its consumer keeps x instead of
    copying (FK33_XDIRECT_LEVERS=1 for gen_fk33_card.py: A_X_TAP=true on the card top, read by
    rtl/a_io.vhd).  0/1, and 1 needs JC_A_LEVERS=1 (A_X_KEEP's record, A_X_WIDE's group x port);
    nothing in the block design changes but the stamp.  The program must be generated with
    --x-keep --x-tap norm_swg for it to save anything."""
    env = os.environ if env is None else env
    lv = _flag(env, XDIRECT_LEVERS_ENV)
    if lv and not a_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: x direct is built on the A levers (A_X_KEEP, A_X_WIDE)"
                 % (XDIRECT_LEVERS_ENV, A_LEVERS_ENV))
    return lv


APREF_LEVERS_ENV = "JC_APREF_LEVERS"


def apref_levers(env=None):
    """JC_APREF_LEVERS=1 (2026-12-10, docs/2026-12-10_a-prefetch.md; lever 2 of
    docs/2026-12-09_job-fixed-cost.md): A prepares job n+1 while job n runs.  The engine cell's
    CONFIG.DESC_PREFETCH (rtl/matvec_int4_desc_axi.vhd: a GO with no DESC_PTR write runs
    DESC_PTR + 512, whose descriptor and shape search were done in a shadow during the last job;
    an unchanged codebook is not rewritten) and FK33_APREF_LEVERS=1 for gen_fk33_card.py
    (A_PREFETCH=true on the card top: rtl/a_desc_adapter.vhd PTR_SKIP, GO alone for the next
    sequential descriptor).  The two halves are one lever: either alone is a working card that
    saves nothing (engine alone) or runs the wrong descriptor (top alone), so they are set
    together here and checked together by build_card.tcl.  0/1; 1 needs JC_A_LEVERS=1 and
    JC_AH_LEVERS=1 (the configuration sim:capath verified: A_X_KEEP, A_X_WIDE, SHAPE_FAST)."""
    env = os.environ if env is None else env
    lv = _flag(env, APREF_LEVERS_ENV)
    if lv and not a_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the A prefetch was verified on the A levers"
                 % (APREF_LEVERS_ENV, A_LEVERS_ENV))
    if lv and not ah_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the shadow's shape search is SHAPE_FAST's"
                 % (APREF_LEVERS_ENV, AH_LEVERS_ENV))
    return lv


C_LEVERS_ENV = "JC_C_LEVERS"


def c_levers(env=None):
    """JC_C_LEVERS=1 (2026-12-08, c-levers): unit C's sweep levers and the C hang word
    (FK33_C_LEVERS=1 for gen_fk33_card.py: C_SWEEP_PIPE=true, C_SCORE_EARLY=false,
    C_SCORE_HDR_TREE=1 and C_DBG_WIN=true on the card top; rtl/attn_block.vhd,
    rtl/attn_block.vhd (entity c_hang_tap)).  0/1, independent of every other lever (C's own generics, which the
    card top has in every build); nothing in the block design changes but the stamp."""
    env = os.environ if env is None else env
    return _flag(env, C_LEVERS_ENV)


BG_LEVERS_ENV = "JC_BG_LEVERS"


def bg_levers(env=None):
    """JC_BG_LEVERS=1: unit B's background state movers (plan 2026-12-02-jc-n2-b-movers;
    FK33_BG_LEVERS=1 for gen_fk33_card.py: B_BG_MOVE=true on the card top; rtl/gdn_bsplit.vhd
    BG_MOVE, rtl/gdn_job_seq.vhd BG).  0/1, and 1 needs JC_NORM_LEVERS=1 (built on the N1
    card, like the N1 knobs)."""
    return _n1_flag(env, BG_LEVERS_ENV)


TP_LEVERS_ENV = "JC_TP_LEVERS"


def tp_levers(env=None):
    """JC_TP_LEVERS=1: TP phase 1, single-die emulation (plan 2026-12-03-jc-tp-phase1;
    FK33_TP_LEVERS=1 and FK33_MODEL=QWEN38_27B_TP2 for gen_fk33_card.py: TP_RES3=true and
    TP_EMU=true on the card top at the TP die's half shape; FK33_MODEL=QWEN38_27B_TP2 for
    gen_pcieep.py, so the BD compiles hw/fk33/gen/model_cfg_pkg_QWEN38_27B_TP2.vhd).  0/1, and
    1 needs JC_BG_LEVERS=1 (built on the N2 card)."""
    env = os.environ if env is None else env
    lv = _flag(env, TP_LEVERS_ENV)
    if lv and not bg_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the TP phase 1 lever is built on top of the N2 card"
                 % (TP_LEVERS_ENV, BG_LEVERS_ENV))
    return lv


# ---- TP phase 3: the card link (plan 2026-12-05-jc-tp-phase3 Task 7) ----------------------------
# JC_TP_LINK=1, on top of JC_TP_LEVERS=1 (the half shape, TP_RES3, A_N_JOBS 612, the seam's 1024-step
# windows): FK33_TP_LINK=1 for gen_fk33_card.py (llama_top TP_LINK instead of TP_EMU), the seam's
# CAP_TP3 (CAPS_FLAGS bit 9), and clk_core of at least TP_LINK_MIN_MHZ.  0/1, stamped only when set.
# The floor (2026-12-05 ruling, tp1-ledger.md; was 166 MHz, plan D1): the Aurora RX side has no
# tready, but every RX beat was written by the PEER's tp_link at <= 1 beat per (same nominal)
# clk_core cycle, so only the peer's TX FIFO backlog arrives faster; rtl/tp_card_link.vhd refuses at
# elaboration an RX lane FIFO shallower than that backlog + RX_MARGIN (CHK_RX).  At TX 64 / RX 512
# the DERIVED minimum is 4 MHz; the floor is the lowest clk_core the backlog bench MEASURED
# (tb_tp_card_link BKLOG=1 at 50 and 125 MHz), which is also clk_core_mhz()'s own lower bound.
TP_LINK_ENV = "JC_TP_LINK"
TP_LINK_MIN_MHZ = 50


def tp_link(env=None):
    """JC_TP_LINK=1: TP phase 3 (two dies, tp_link over the measured lanes).  Needs JC_TP_LEVERS=1
    and JC_CLK_CORE_MHZ >= TP_LINK_MIN_MHZ."""
    env = os.environ if env is None else env
    lv = _flag(env, TP_LINK_ENV)
    if lv and not tp_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the phase 3 card is the TP die's half shape with TP_RES3"
                 % (TP_LINK_ENV, TP_LEVERS_ENV))
    if lv and _flag(env, IDLE_PWR_ENV):
        sys.exit("ABORT: %s=1 with %s=1: the idle-power controller's address rewrite and GT power-"
                 "down target the single PP core `aur`, which a phase 3 card does not have"
                 % (TP_LINK_ENV, IDLE_PWR_ENV))
    if lv and clk_core_mhz(env) < TP_LINK_MIN_MHZ:
        sys.exit("ABORT: %s=1 needs %s >= %d (got %d): the lowest clk_core the RX lane FIFO "
                 "backlog bench measured (tb_tp_card_link BKLOG; tp1-ledger.md floor ruling)"
                 % (TP_LINK_ENV, CLK_CORE_ENV, TP_LINK_MIN_MHZ, clk_core_mhz(env)))
    return lv


# JC_AUR_SHCNT=<n> (2026-12-10, docs/debugging/2026-12-10_tp-rx-reinit.md): the TP link cores' RX
# block-sync window, SH_CNT_MAX, from the generated 60000 to n (64 <= n < 60000).  A lane that lost
# block lock is down for at least one whole clean window, 2 x 60000 RX user clocks = 0.745 ms; the
# silicon outages (1.25-1.47 ms mean, none under 100 us) sit on that floor.  No RTL: build_card.tcl
# rewrites the one literal in each generated wrapper between generate_target and the IP synthesis
# runs and checks it after them (hw/jc/link/aurora_shcnt.tcl).  Needs JC_TP_LINK=1 (the eight
# aurtp cores).  Stamped only when set, so every card without it is byte-identical.
AUR_SHCNT_ENV = "JC_AUR_SHCNT"
AUR_SHCNT_HW = 60000


def aur_shcnt(env=None):
    """None (lever off) or the SH_CNT_MAX the build patches into the eight TP cores."""
    env = os.environ if env is None else env
    v = env.get(AUR_SHCNT_ENV) or ""
    if v == "":
        return None
    if not v.isdigit() or str(int(v)) != v:
        sys.exit("ABORT: %s=%r; it is a decimal integer, 64 <= n < %d" % (AUR_SHCNT_ENV, v, AUR_SHCNT_HW))
    n = int(v)
    if n < 64 or n >= AUR_SHCNT_HW:
        sys.exit("ABORT: %s=%d outside 64..%d (64 is the window the IP uses in simulation; the "
                 "lever off is no stamp, not %d)" % (AUR_SHCNT_ENV, n, AUR_SHCNT_HW - 1, AUR_SHCNT_HW))
    if not tp_link(env):
        sys.exit("ABORT: %s needs %s=1: it patches the eight TP link cores (aurtp0..7)"
                 % (AUR_SHCNT_ENV, TP_LINK_ENV))
    return n


# JC_AUR_CBPERIOD=<n> (2026-12-10, the same record, CORRECTION section): the TP cores' TX periodic
# channel-bond interval, PERIODIC_CB_COUNT, from the generated 163839 to n (6080 <= n < 163839;
# 6080 is the IP's own simulation value).  After every RX lane reset the CBCC FIFO accepts nothing
# until the peer's next CB sequence, so rx_channel_up waits U(0, (n + 1) user clocks) after block
# lock; a sequence costs ~608 user clocks of TX tready low, ~608 / (n + 1) of the lane.  Same
# mechanism and guards as JC_AUR_SHCNT (hw/jc/link/aurora_shcnt.tcl, <core>_core.v).  Needs
# JC_TP_LINK=1.  Stamped only when set.
AUR_CBPERIOD_ENV = "JC_AUR_CBPERIOD"
AUR_CBPERIOD_HW, AUR_CBPERIOD_MIN = 163839, 6080


def aur_cbperiod(env=None):
    """None (lever off) or the PERIODIC_CB_COUNT the build patches into the eight TP cores."""
    env = os.environ if env is None else env
    v = env.get(AUR_CBPERIOD_ENV) or ""
    if v == "":
        return None
    if not v.isdigit() or str(int(v)) != v:
        sys.exit("ABORT: %s=%r; it is a decimal integer, %d <= n < %d"
                 % (AUR_CBPERIOD_ENV, v, AUR_CBPERIOD_MIN, AUR_CBPERIOD_HW))
    n = int(v)
    if n < AUR_CBPERIOD_MIN or n >= AUR_CBPERIOD_HW:
        sys.exit("ABORT: %s=%d outside %d..%d (%d is the IP's simulation value; the lever off is no "
                 "stamp, not %d)" % (AUR_CBPERIOD_ENV, n, AUR_CBPERIOD_MIN, AUR_CBPERIOD_HW - 1,
                                     AUR_CBPERIOD_MIN, AUR_CBPERIOD_HW))
    if not tp_link(env):
        sys.exit("ABORT: %s needs %s=1: it patches the eight TP link cores (aurtp0..7)"
                 % (AUR_CBPERIOD_ENV, TP_LINK_ENV))
    return n


# ---- the fabric SYSMON readout (2026-12-03, Oren: die temperatures during runs) ----------
# JC_SYSMON=1: the token loop cell gets HAS_SYSMON (rtl/jc_tok_top.vhd: rtl/jc_sysmon_win.vhd in
# front of s_ctl, page 0xF000 = host offset 0x2F000, and hw/jc/sysmon/rtl/jc_sysmon_prim.vhd's
# two SYSMONE4s on clk_core) with SM_CLK_MHZ = JC_CLK_CORE_MHZ (the ADC clock divider), and the
# XDC LOCs the two instances to their SLRs' sites (MEASURED sites, hw/jc/census/
# jc_sysmon_probe.vhd).  0/1, no dependency on any other knob; stamped only when set, so every
# card without it is byte-identical (test_gen_jc_card.py, sysmon_ tests).  build_card.tcl reads
# the stamp and refuses a netlist whose SYSMONE4 census is not exactly these two (or, off, any).
SYSMON_ENV = "JC_SYSMON"
SYSMON_SITES = (("u_sm0", "SYSMONE4_X0Y0", "SLR0, master"), ("u_sm1", "SYSMONE4_X0Y1", "SLR1, SSIT slave 0"))


def sysmon_on(env=None):
    env = os.environ if env is None else env
    return _flag(env, SYSMON_ENV)


def sysmon_cell_pat(inst):
    """The XDC / census pattern of one SYSMONE4 (BD module reference: .../tok/inst/g_sm.prim/u_smN)."""
    return "*%s/*%s" % (TOK_CELL, inst)


# lever H's head engine count on the card (plan 2026-11-23-b-lanes-nwide R31, P4).  The 27B
# shape admits 1 or 3 (VAL_HEADS 48, KEY_HEADS 16, R19), but spec rev 4 section 2.8
# (2026-11-30) retires NB_ENG 3 for this card: the levers card is NB_ENG 1, B in SLR0, at
# aclk_a 400 / bclk 200.  So the default under JC_B_LEVERS=1 is 1 and an explicit 3 is
# refused by name (Task 21).  Passed to gen_fk33_card.py as FK33_B_NB_ENG.  Set without
# JC_B_LEVERS=1 it is refused: it would bind nothing.
B_NB_ENG_ENV = "JC_B_NB_ENG"
B_NB_ENG_DEFAULT = "1"


def b_nb_eng(env=None):
    """JC_B_NB_ENG's value under JC_B_LEVERS=1 (always "1"), None with the levers off."""
    env = os.environ if env is None else env
    v = env.get(B_NB_ENG_ENV) or None
    if not b_levers(env):
        if v is not None:
            sys.exit("ABORT: %s=%s needs %s=1" % (B_NB_ENG_ENV, v, B_LEVERS_ENV))
        return None
    v = v or B_NB_ENG_DEFAULT
    if v == "3":
        sys.exit("ABORT: %s=3 is retired on the levers card (spec 2026-11-23 rev 4 section "
                 "2.8): NB_ENG 1 only" % B_NB_ENG_ENV)
    if v != "1":
        sys.exit("ABORT: %s=%r; the levers card takes 1 only (3 is retired, spec rev 4 "
                 "section 2.8)" % (B_NB_ENG_ENV, v))
    return v


TOK_CONT_ENV = "JC_TOK_CONT"


def tok_cont(env=None):
    """JC_TOK_CONT=1 (2026-12-03, docs/debugging/2026-12-03_jc-loop-prompt-cache-needs-rtl.md):
    the token loop's CONTINUE mode, the tok cell's CONFIG.TOK_CONTINUE (rtl/jc_tok_top.vhd,
    tok_loop VERSION 2: START_POS, CTRL bit 5, RUN_COUNT). 0/1, independent of the other levers
    (it touches only the loop). Stamped and emitted only when on, so every card without it is
    byte-identical to before."""
    env = os.environ if env is None else env
    return _flag(env, TOK_CONT_ENV)


# ---- idle power (2026-12-03, docs/superpowers/specs/2026-12-03-jc-idle-power-design.md section 3) --
# Three knobs, each 0/1, each stamped and emitted only when set (every card without them is
# byte-identical: test_gen_jc_card.py idlepwr_ tests).
#   JC_HBM_SR=1   (item 1) the HBM controllers' idle self-refresh timer: USER_MC0..15_IDLE_ENTR_
#                 SELF_REFRESH_MODE = HBM_SR_IDLE and USER_MC0..15_TEMP_CTRL_SELF_REF_INTVL true,
#                 set and read back.  No RTL; independent of the other knobs.
#   JC_IDLE_PWR=1 (items 2 and 4) the engine clock gate: twin outputs with Buffer_with_CE on
#                 clk_wiz_0 (clk_core) and clk_wiz_a (aclk_a, bclk), the gated set (the module
#                 references eng, card, bcgrant) moved onto them, and the controller cell `pwr`
#                 (rtl/jc_pwr_top.vhd, generated by tools/gen_jc_pwr_top.py): its host shim
#                 between ctl/m_axil and axil2eng (page 0x21000), its seam guard between
#                 tok/m_seam and fk33_seam_0, its monitor interfaces on the nets
#                 tools/gen_jc_pwr_top.py MONITORS names, the three CE pins, card/busy, the
#                 SYSMON VCCINT feed (tok/sm_vcc_*), and aclk_reset/ext_reset_in (WAKE_RESET).
#                 Needs JC_B_LEVERS=1 (the split card: aclk_a, bclk, the grant on aclk_a, C's
#                 converters) and JC_SYSMON=1 (the VCCINT readout).  NEVER_SLEEP is 1 from
#                 configuration, so the card behaves as before until the host clears it.
#   JC_GT_PD=1    (item 3) aur/power_down from pwr/gt_pd instead of its tie (register bit
#                 GT_PD_EN, default 0).  Needs JC_IDLE_PWR=1.
IDLE_PWR_ENV, GT_PD_ENV, HBM_SR_ENV = "JC_IDLE_PWR", "JC_GT_PD", "JC_HBM_SR"
HBM_SR_IDLE = "0x00100000"        # memory clocks (PG276); spec 2b's proposal, read back
PWR_MODULE, PWR_CELL = "jc_pwr_top", "pwr"
GCORE = "clk_wiz_0/clk_out4"      # clk_core's gated twin (MMCM CLKOUT3)
GACLK_A = "clk_wiz_a/clk_out3"    # aclk_a's gated twin (MMCM CLKOUT2)
GBCLK = "clk_wiz_a/clk_out4"      # bclk's gated twin (MMCM CLKOUT3)
# gated_pins(): (always-on driver, gated driver, sink), the six clock pins the gate moves, each emitted once
# by the sections above (eng_lines, card_lines); idle_pwr_rewire refuses any other count
def gated_pins():
    return ((CORE_CLK, GCORE, "eng/core_clk"),
            (ACLK_A, GACLK_A, "eng/hbm_aclk"),
            (CORE_CLK, GCORE, "card/clk"),
            (ACLK_A, GACLK_A, "bcgrant/clk"),
            (ACLK_A, GACLK_A, "card/b_aclk"),
            (BCLK, GBCLK, "card/b_bclk"))
sys.path.insert(0, os.path.join(REPO, "tools"))
import gen_jc_pwr_top  # noqa: E402


def idle_pwr(env=None):
    env = os.environ if env is None else env
    on = _flag(env, IDLE_PWR_ENV)
    if on and not b_levers(env):
        sys.exit("ABORT: %s=1 needs %s=1: the gate is built on the split card (aclk_a, bclk, the "
                 "grant on aclk_a, C's converters)" % (IDLE_PWR_ENV, B_LEVERS_ENV))
    if on and not sysmon_on(env):
        sys.exit("ABORT: %s=1 needs %s=1: the controller's VCCINT interlock reads the fabric "
                 "SYSMON (spec 2026-12-03 section 3 item 4)" % (IDLE_PWR_ENV, SYSMON_ENV))
    return on


def gt_pd(env=None):
    env = os.environ if env is None else env
    on = _flag(env, GT_PD_ENV)
    if on and not idle_pwr(env):
        sys.exit("ABORT: %s=1 needs %s=1: power_down is driven by the controller"
                 % (GT_PD_ENV, IDLE_PWR_ENV))
    return on


def hbm_sr(env=None):
    env = os.environ if env is None else env
    return _flag(env, HBM_SR_ENV)


def hbm_sr_lines(env=None):
    """JC_HBM_SR: the self-refresh timer on all 16 controllers, set and read back."""
    if not hbm_sr(env):
        return []
    L = ["# the HBM controllers' idle self-refresh timer (JC_HBM_SR, spec 2026-12-03 2b), set",
         "# and read back on every controller (an IP parameter Vivado ignores is a no-op)."]
    L.append("set_property -dict [list %s] [get_bd_cells hbm]" % " ".join(
        "CONFIG.USER_MC%d_IDLE_ENTR_SELF_REFRESH_MODE {%s} CONFIG.USER_MC%d_TEMP_CTRL_SELF_REF_INTVL {true}"
        % (m, HBM_SR_IDLE, m) for m in range(16)))
    L.append("for {set m 0} {$m < 16} {incr m} {")
    L.append("  jcc_want hbm USER_MC${m}_IDLE_ENTR_SELF_REFRESH_MODE %s" % HBM_SR_IDLE)
    L.append("  jcc_want hbm USER_MC${m}_TEMP_CTRL_SELF_REF_INTVL true")
    L.append("}")
    return L


def mmcm_twin_procs():
    """Tcl: jcc_mmcm_regs (the MMCM settings clk_wiz chose) and jcc_twin (refuse unless adding the
    gated twin output left every existing output and the VCO as they were, and the twin has its
    source's divider and phase)."""
    return [
        "proc jcc_mmcm_regs {cell} {",
        "  set c [get_bd_cells $cell]",
        "  set r [list [get_property CONFIG.MMCM_DIVCLK_DIVIDE $c] [get_property CONFIG.MMCM_CLKFBOUT_MULT_F $c]]",
        "  lappend r [expr {double([get_property CONFIG.MMCM_CLKOUT0_DIVIDE_F $c])}] [get_property CONFIG.MMCM_CLKOUT0_PHASE $c]",
        "  for {set i 1} {$i < 7} {incr i} {",
        "    lappend r [get_property -quiet CONFIG.MMCM_CLKOUT${i}_DIVIDE $c] [get_property -quiet CONFIG.MMCM_CLKOUT${i}_PHASE $c]",
        "  }",
        "  return $r",
        "}",
        "proc jcc_twin {cell before nused src dst} {",
        "  set after [jcc_mmcm_regs $cell]",
        "  set n [expr {2 + 2 * $nused}]",
        "  if {[lrange $before 0 [expr {$n - 1}]] ne [lrange $after 0 [expr {$n - 1}]]} {",
        "    error \"JCCARD_IDLEPWR FAIL $cell: adding the gated twin moved the MMCM: [lrange $before 0 [expr {$n - 1}]] -> [lrange $after 0 [expr {$n - 1}]]\"",
        "  }",
        "  set ds [lindex $after [expr {2 + 2 * $src}]]; set dd [lindex $after [expr {2 + 2 * $dst}]]",
        "  set ps [lindex $after [expr {3 + 2 * $src}]]; set pd [lindex $after [expr {3 + 2 * $dst}]]",
        "  if {$ds eq \"\" || $dd eq \"\" || abs($ds - $dd) > 1e-6 || abs($ps - $pd) > 1e-6} {",
        "    error \"JCCARD_IDLEPWR FAIL $cell: twin CLKOUT$dst (/$dd, $pd deg) is not CLKOUT$src (/$ds, $ps deg)\"",
        "  }",
        "  puts \"JCCARD_IDLEPWR_TWIN $cell CLKOUT$src -> CLKOUT$dst divide $dd phase $pd (MMCM unchanged)\"",
        "}",
    ]


def twin_lines(cell, out, mhz, nused, src):
    """The gated twin clk_out<out> of <cell> at <mhz>, Buffer_with_CE, set, read back, checked."""
    return [
        "# the gated twin (JC_IDLE_PWR): %s/clk_out%d = MMCM CLKOUT%d at %.3f MHz through a BUFGCE"
        % (cell, out, out - 1, mhz),
        "set _mr [jcc_mmcm_regs %s]" % cell,
        "set_property -dict [list CONFIG.CLKOUT%d_USED {true} CONFIG.CLKOUT%d_REQUESTED_OUT_FREQ {%.3f} "
        "CONFIG.CLKOUT%d_DRIVES {Buffer_with_CE}] [get_bd_cells %s]" % (out, out, mhz, out, cell),
        "foreach {k v} {CLKOUT%d_USED true CLKOUT%d_REQUESTED_OUT_FREQ %.3f CLKOUT%d_DRIVES Buffer_with_CE} "
        "{ jcc_want %s $k $v }" % (out, out, mhz, out, cell),
        "if {[llength [get_bd_pins -quiet %s/clk_out%d_ce]] != 1} { error \"JCCARD_IDLEPWR FAIL no %s/clk_out%d_ce\" }"
        % (cell, out, cell, out),
        "jcc_twin %s $_mr %d %d %d" % (cell, nused, src, out - 1),
    ]


def idle_pwr_rewire(body):
    """Move the six gated clock pins onto the twins: each original line must appear exactly once."""
    out = list(body)
    for aon, gated, sink in gated_pins():
        a = _c(aon, sink)
        if out.count(a) != 1:
            sys.exit("ABORT: JC_IDLE_PWR expects exactly one '%s' in the block design, found %d"
                     % (a, out.count(a)))
        k = out.index(a)
        out[k:k + 1] = ["# JC_IDLE_PWR: %s on the gated twin of %s" % (sink, aon), _c(gated, sink)]
    return out


def pwr_cell_lines(mhz, env=None):
    """The controller cell, its always-on clocks and resets, and the host path through its shim
    (replaces ctl/m_axil -> axil2eng/S00_AXI)."""
    win = mhz * 1000                   # 1 ms of clk_core
    gt = str(gt_pd(env)).lower()
    intfs = ["s_axil", "m_axil", "s_seam", "m_seam"] + [m[0] for m in gen_jc_pwr_top.MONITORS]
    return [
        "# ---- the idle-power controller (JC_IDLE_PWR; rtl/jc_pwr_top.vhd) -----------------",
        "create_bd_cell -type module -reference %s %s" % (PWR_MODULE, PWR_CELL),
        "set_property -dict [list CONFIG.WIN {%d} CONFIG.VOK_WIN {%d} CONFIG.HAS_GT {%s}] [get_bd_cells %s]"
        % (win, win, gt, PWR_CELL),
        "foreach {k v} {WIN %d VOK_WIN %d HAS_GT %s} { jcc_want %s $k $v }" % (win, win, gt, PWR_CELL),
        "foreach i {%s} {" % " ".join(intfs),
        "  if {[llength [get_bd_intf_pins -quiet %s/$i]] != 1} { error \"JCCARD_IDLEPWR FAIL: no inferred interface %s/$i\" }"
        % (PWR_CELL, PWR_CELL),
        "}",
        "foreach i {%s} {" % " ".join(m[0] for m in gen_jc_pwr_top.MONITORS),
        "  set _md [get_property MODE [get_bd_intf_pins %s/$i]]" % PWR_CELL,
        "  if {$_md ne \"Monitor\"} { error \"JCCARD_IDLEPWR FAIL: %s/$i is mode $_md, not Monitor\" }" % PWR_CELL,
        "}",
        "puts \"JCCARD_IDLEPWR pwr interfaces=%d monitors=%d\"" % (len(intfs), len(gen_jc_pwr_top.MONITORS)),
        _c(CORE_CLK, "%s/aclk" % PWR_CELL),
        "if {[get_property TYPE [get_bd_pins %s/arst]] eq \"rst\"} {" % PWR_CELL,
        "  set_property CONFIG.POLARITY ACTIVE_HIGH [get_bd_pins %s/arst]" % PWR_CELL,
        "}",
        _c(CORE_RST, "%s/arst" % PWR_CELL),
        _c(ACLK_A, "%s/aclk_a" % PWR_CELL),
        _c(ACLK_A_RSTN, "%s/aresetn_a" % PWR_CELL),
        _c(BCLK, "%s/bclk" % PWR_CELL),
        "connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins %s/s_axil]"
        % (CTL_CELL, CTL_AXIL_INTF, PWR_CELL),
        "connect_bd_intf_net [get_bd_intf_pins %s/m_axil] [get_bd_intf_pins axil2eng/S00_AXI]" % PWR_CELL,
    ]


def pwr_late_lines(P, env=None):
    """After the card: init_clk, the enables, card/busy, the VCCINT feed, the monitors,
    WAKE_RESET and (JC_GT_PD) power_down."""
    L = [
        "",
        "# ---- the idle-power controller's remaining nets (JC_IDLE_PWR) ----------------------",
        _c("%s/init_clk" % GTG_CELL, "%s/init_clk" % PWR_CELL),
        _c("%s/ce_core" % PWR_CELL, GCORE + "_ce"),
        _c("%s/ce_a" % PWR_CELL, GACLK_A + "_ce"),
        _c("%s/ce_b" % PWR_CELL, GBCLK + "_ce"),
        _c("%s/busy" % P.CARD_CELL, "%s/card_busy" % PWR_CELL),
        _c("%s/sm_vcc_code" % TOK_CELL, "%s/vcc_code" % PWR_CELL),
        _c("%s/sm_vcc_new" % TOK_CELL, "%s/vcc_new" % PWR_CELL),
        "# WAKE_RESET: the reset tree's root takes the controller's active-low pulse instead of",
        "# the constant (the HBM's APB reset, apb_rst, is not in this tree)",
        _c("%s/ext_rstn" % PWR_CELL, "aclk_reset/ext_reset_in"),
        "# the monitors: each joins the interface net it watches (tools/gen_jc_pwr_top.py MONITORS)",
    ]
    for intf, dom, kind, pin, _ in gen_jc_pwr_top.MONITORS:
        L.append("connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins %s]" % (PWR_CELL, intf, pin))
    L += [
        "foreach i {%s} {" % " ".join(m[0] for m in gen_jc_pwr_top.MONITORS),
        "  if {[llength [get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins %s/$i]]] != 1} {" % PWR_CELL,
        "    error \"JCCARD_IDLEPWR FAIL: monitor %s/$i is on no net\"" % PWR_CELL,
        "  }",
        "}",
    ]
    if gt_pd(env):
        L += [
            "# JC_GT_PD: aur/power_down from the controller instead of its tie",
            "delete_bd_objs [get_bd_nets -of_objects [get_bd_pins %s/power_down]] [get_bd_cells tie_power_down]" % AUR_CELL,
            _c("%s/gt_pd" % PWR_CELL, "%s/power_down" % AUR_CELL),
        ]
    L.append("puts \"JCCARD_IDLEPWR wired gt_pd=%d\"" % int(gt_pd(env)))
    return L


def idle_pwr_transform(body, P, mhz, env=None):
    """JC_IDLE_PWR's edits to the rendered block design, each at an anchor that must appear once."""
    if not idle_pwr(env):
        return body
    b = idle_pwr_rewire(body)

    def anchor(line):
        if b.count(line) != 1:
            sys.exit("ABORT: JC_IDLE_PWR anchor found %d times: %s" % (b.count(line), line))
        return b.index(line)
    # the MMCM procs after jcc_want; the twins after each clk_wiz is configured
    i = anchor("proc jcc_want {cell key want} {")
    j = b.index("}", i)
    b[j + 1:j + 1] = mmcm_twin_procs()
    i = anchor(_c("sysclk_buf/IBUF_OUT", "clk_wiz_0/clk_in1"))
    b[i + 1:i + 1] = twin_lines("clk_wiz_0", 4, float(mhz), 3, 2)
    i = anchor(_c(REF_CLK, "clk_wiz_a/clk_in1"))
    b[i:i] = (twin_lines("clk_wiz_a", 3, float(aclk_a_mhz(env)), 2, 0)
              + twin_lines("clk_wiz_a", 4, float(bclk_mhz(env)), 3, 1))
    # the reset tree's root: its constant comes out (pwr/ext_rstn goes in, pwr_late_lines)
    i = anchor(_c("one/dout", "aclk_reset/ext_reset_in"))
    b[i] = "# aclk_reset/ext_reset_in: pwr/ext_rstn (JC_IDLE_PWR, WAKE_RESET), connected below"
    # the host path through the shim
    i = anchor("connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins axil2eng/S00_AXI]"
               % (CTL_CELL, CTL_AXIL_INTF))
    b[i:i + 1] = pwr_cell_lines(mhz, env)
    # the seam path through the guard
    i = anchor("connect_bd_intf_net [get_bd_intf_pins %s/m_seam] [get_bd_intf_pins %s/s_axi]"
               % (TOK_CELL, P.SEAM_CELL))
    b[i:i + 1] = [
        "connect_bd_intf_net [get_bd_intf_pins %s/m_seam] [get_bd_intf_pins %s/s_seam]" % (TOK_CELL, PWR_CELL),
        "connect_bd_intf_net [get_bd_intf_pins %s/m_seam] [get_bd_intf_pins %s/s_axi]" % (PWR_CELL, P.SEAM_CELL),
    ]
    # the rest after the card, before the address map
    i = anchor("# ---- address map ------------------------------------------------------------------")
    b[i:i] = pwr_late_lines(P, env)
    return b


def idle_pwr_addr(L, env=None):
    """The address map with pwr in both AXI-Lite paths: ctl/m_axil maps pwr/s_axil (256K at 0),
    pwr/m_axil the four segments ctl/m_axil mapped; tok/m_seam maps pwr/s_seam, pwr/m_seam the seam."""
    if not idle_pwr(env):
        return L
    sp = "%s/%s" % (CTL_CELL, CTL_AXIL_INTF)
    out = []
    n_ctl = n_seam = n_chk = 0
    for l in L:
        if l.startswith("assign_bd_address") and "[get_bd_addr_spaces %s]" % sp in l:
            l = l.replace("[get_bd_addr_spaces %s]" % sp, "[get_bd_addr_spaces %s/m_axil]" % PWR_CELL)
            n_ctl += 1
        elif l.startswith("assign_bd_address") and "[get_bd_addr_spaces %s/m_seam]" % TOK_CELL in l:
            out.append("assign_bd_address -offset 0x00000000 -range 4K -target_address_space "
                       "[get_bd_addr_spaces %s/m_seam] [get_bd_addr_segs {%s/s_seam/reg0}]" % (TOK_CELL, PWR_CELL))
            l = l.replace("[get_bd_addr_spaces %s/m_seam]" % TOK_CELL, "[get_bd_addr_spaces %s/m_seam]" % PWR_CELL)
            n_seam += 1
        elif l.startswith("foreach {sp want} {") and (" %s 4 " % sp) in l:
            l = l.replace(" %s 4 " % sp, " %s 1 %s/m_axil 4 " % (sp, PWR_CELL)).replace(
                " %s/m_seam 1}" % TOK_CELL, " %s/m_seam 1 %s/m_seam 1}" % (TOK_CELL, PWR_CELL))
            n_chk += 1
        out.append(l)
    if (n_ctl, n_seam, n_chk) != (4, 1, 1):
        sys.exit("ABORT: JC_IDLE_PWR address rewrite found ctl=%d seam=%d check=%d, not 4/1/1"
                 % (n_ctl, n_seam, n_chk))
    i = next(k for k, l in enumerate(out) if l.startswith("assign_bd_address"))
    out.insert(i, "assign_bd_address -offset 0x00000000 -range 256K -target_address_space "
               "[get_bd_addr_spaces %s] [get_bd_addr_segs {%s/s_axil/reg0}]" % (sp, PWR_CELL))
    return out


def tp_link_transform(body, P, env=None):
    """JC_TP_LINK's edits to the rendered block design, each at an anchor that must appear once:
    axil2eng's next MI to tpl/s_ctl, its address (TP_CTL_BASE, 4K) and the segment count, and the
    card face after the card."""
    if not tp_link(env):
        return body
    b = list(body)
    sp = "%s/%s" % (CTL_CELL, CTL_AXIL_INTF)

    def anchor(line):
        if b.count(line) != 1:
            sys.exit("ABORT: JC_TP_LINK anchor found %d times: %s" % (b.count(line), line))
        return b.index(line)
    i = anchor("set_property CONFIG.NUM_MI %d [get_bd_cells axil2eng]" % (TOK_CTL_MI + 1))
    b[i] = "set_property CONFIG.NUM_MI %d [get_bd_cells axil2eng]" % (TOK_CTL_MI + 2)
    i = anchor("connect_bd_intf_net [get_bd_intf_pins axil2eng/M%02d_AXI] [get_bd_intf_pins %s/s_ctl]"
               % (TOK_CTL_MI, TOK_CELL))
    b[i + 1:i + 1] = ["# JC_TP_LINK: the TP link cell's host registers on the next MI",
                      "connect_bd_intf_net [get_bd_intf_pins axil2eng/M%02d_AXI] [get_bd_intf_pins %s/s_ctl]"
                      % (TOK_CTL_MI + 1, TP_CELL)]
    i = anchor("assign_bd_address -offset 0x%08X -range 64K -target_address_space "
               "[get_bd_addr_spaces %s] [get_bd_addr_segs {%s/s_ctl/reg0}]" % (TOK_CTL_BASE, sp, TOK_CELL))
    b[i + 1:i + 1] = ["assign_bd_address -offset 0x%08X -range 4K -target_address_space "
                      "[get_bd_addr_spaces %s] [get_bd_addr_segs {%s/s_ctl/reg0}]" % (TP_CTL_BASE, sp, TP_CELL)]
    chk = [k for k, l in enumerate(b) if l.startswith("foreach {sp want} {") and (" %s 4 " % sp) in l]
    if len(chk) != 1:
        sys.exit("ABORT: JC_TP_LINK segment-count anchor found %d times" % len(chk))
    b[chk[0]] = b[chk[0]].replace(" %s 4 " % sp, " %s 5 " % sp)
    i = anchor("# ---- address map ------------------------------------------------------------------")
    b[i:i] = tp_late_lines(P)
    return b


def n_module_refs(env=None):
    return N_MODULE_REFS + (1 if idle_pwr(env) else 0) + (1 if tp_link(env) else 0)


# bclk (plan 2026-11-23-b-lanes-nwide Task 16): the split B's block clock, clk_wiz_a's
# second output at half aclk_a (rtl/gdn_bsplit.vhd's header: bclk = aclk / 2, both
# faster than clk_core).  clk_wiz_a's lock is already in lock_and, so bclk's domain
# leaves reset with aclk_a's.
BCLK = "clk_wiz_a/clk_out2"
BCLK_MHZ = 225

# aclk_a / bclk ON THE LEVERS CARD (spec 2026-11-23-b-lanes-nwide rev 4, section 2.8,
# 2026-11-30): with JC_B_LEVERS=1 the split B shares SLR0 with A, and the B gate routed
# aclk_a -0.244 / bclk -0.217 at 450/225 even at NB_ENG 1 (docs/debugging/
# 2026-11-29_b225-timing.md), so the levers card runs 400/200, same MMCM, same 2:1.
# JC_B_LEVERS unset keeps ACLK_A_MHZ / BCLK_MHZ (450/225), byte for byte.  The MMCM
# (clk_wiz_a, 200 MHz in, MMCME4 VCO 800..1600 MHz) makes both from one VCO: 400/200 from
# 1200 MHz (M 6, /3, /6), 450/225 from 1125 MHz (M 5.625, /2.5, /5) (MEASURED, clk_wiz 6.0
# in Vivado 2023.2 on this part, b225_3_2026-11-29/mmcm_probe); the build reads the achieved
# frequencies back.  No new stamp input: the clocks are a function of JC_B_LEVERS, which
# is already stamped.
ACLK_A_MHZ_LEVERS = 400
BCLK_MHZ_LEVERS = 200


def aclk_a_mhz(env=None):
    """aclk_a in MHz: 400 under JC_B_LEVERS=1, else ACLK_A_MHZ (450)."""
    return ACLK_A_MHZ_LEVERS if b_levers(env) else ACLK_A_MHZ


def mmcm_readback_lines(cell, fin, f1, f2, proc, tag):
    """Tcl that reads back the MMCM settings clk_wiz chose for <cell> and refuses unless
    the ACHIEVED clkout1/clkout2 equal the requested f1/f2 (to 0.001 MHz) with the VCO in
    the MMCME4 range 800..1600 MHz.  Prints <tag> <cell> vco .. clkout1 .. clkout2 ..."""
    return [
        "# the MMCM's achieved frequencies, read back (spec rev 4 section 2.8)",
        "proc %s {cell fin f1 f2} {" % proc,
        "  set c [get_bd_cells $cell]",
        "  set d [get_property CONFIG.MMCM_DIVCLK_DIVIDE $c]",
        "  set m [get_property CONFIG.MMCM_CLKFBOUT_MULT_F $c]",
        "  set o0 [get_property CONFIG.MMCM_CLKOUT0_DIVIDE_F $c]",
        "  set o1 [get_property CONFIG.MMCM_CLKOUT1_DIVIDE $c]",
        "  set vco [expr {$fin * $m / $d}]",
        "  set a1 [expr {$vco / $o0}]",
        "  set a2 [expr {$vco / $o1}]",
        "  puts \"%s $cell vco [format %%.3f $vco] divclk $d mult $m clkout1 [format %%.3f $a1] (/$o0) clkout2 [format %%.3f $a2] (/$o1) want $f1 $f2\"" % tag,
        "  if {$vco < 800.0 || $vco > 1600.0 || abs($a1 - $f1) > 0.001 || abs($a2 - $f2) > 0.001} {",
        "    error \"%s FAIL $cell achieved $a1/$a2 MHz (VCO $vco), requested $f1/$f2\"" % tag,
        "  }",
        "}",
        "%s %s %.3f %.3f %.3f" % (proc, cell, fin, f1, f2),
    ]


def bclk_mhz(env=None):
    """bclk in MHz (exists only under JC_B_LEVERS=1): 200."""
    return BCLK_MHZ_LEVERS if b_levers(env) else BCLK_MHZ


def jc_card_env(env=None):
    """gen_fk33_card.py's environment for this card: JC_CARD_ENV, with FK33_A_LEVERS=1
    when JC_A_LEVERS=1 and FK33_B_LEVERS=1 when JC_B_LEVERS=1."""
    want = dict(JC_CARD_ENV)
    if a_levers(env):
        want["FK33_A_LEVERS"] = "1"
    if b_levers(env):
        want["FK33_B_LEVERS"] = "1"
        want["FK33_B_NB_ENG"] = b_nb_eng(env)
    # added only when on, as gen_fk33_card.py stamps it only when set, so card_is_jc()
    # compares equal on a levers-off card exactly as before
    if swg_levers(env):
        want["FK33_SWG_LEVERS"] = "1"
    if norm_levers(env):
        want["FK33_NORM_LEVERS"] = "1"
    if bw_levers(env):
        want["FK33_BW_LEVERS"] = "1"
    if cw_levers(env):
        want["FK33_CW_LEVERS"] = "1"
    if bg_levers(env):
        want["FK33_BG_LEVERS"] = "1"
    if tp_levers(env):
        want["FK33_TP_LEVERS"] = "1"
        want["FK33_MODEL"] = model_name(env)
    if tp_link(env):
        want["FK33_TP_LINK"] = "1"
    if c_levers(env):
        want["FK33_C_LEVERS"] = "1"
    if nfuse_levers(env):
        want["FK33_NFUSE_LEVERS"] = "1"
    if xdirect_levers(env):
        want["FK33_XDIRECT_LEVERS"] = "1"
    if apref_levers(env):
        want["FK33_APREF_LEVERS"] = "1"
    return want


def aurora_core_ports():
    """[(name, dir, width or None)] of the Aurora core, from the committed wrapper's component
    (generated from the IP's own stub by hw/jc/link/gen_aurora_wrap.py)."""
    t = open(AUR_WRAP).read()
    comp = t[t.index("component jc_aurora"):t.index("end component")]
    out = []
    for m in re.finditer(r"^\s*(\w+)\s*:\s*(in|out)\s+std_logic(?:_vector\((\d+) (?:downto|to) (\d+)\))?",
                         comp, re.M):
        w = None if m.group(3) is None else abs(int(m.group(3)) - int(m.group(4))) + 1
        out.append((m.group(1), m.group(2), w))
    if not out:
        sys.exit("ABORT: no ports parsed from %s" % AUR_WRAP)
    return out


def link_lines(env=None, mhz=CLK_CORE_DEFAULT, P=None):
    """tok, gtgclk, aur and the ties. Emitted BEFORE the seam block, which then connects
    axil2eng's new MI to tok/s_host instead of fk33_seam_0/s_axi (render_tcl)."""
    rate, T = link_rate(), aurora_ties
    L = [
        "",
        "# ---- the token loop (jc_tok_top) and the die-to-die link (plan 2026-11-04) ---------",
        "source [file join $jcc_repo hw jc link aurora_cfg.tcl]",
        "# TXPOL_MASK is the lane table's TX polarity (lane 0 MEASURED 0, aurora_cfg.tcl).",
        "if {[jc_lane_txpol %d] ne \"0\"} {" % LINK_NLANES,
        "  error \"JCCARD_BD FAIL: aurora_cfg.tcl lane TX polarity is [jc_lane_txpol %d], the card emits TXPOL_MASK 0\""
        % LINK_NLANES,
        "}",
        "create_bd_cell -type module -reference %s %s" % (TOK_MODULE, TOK_CELL),
        "set_property -dict [list CONFIG.N_EMBD {%d} CONFIG.NLANES {%d} CONFIG.HAS_GATHER {true} "
        "CONFIG.TXPOL_MASK {0}] [get_bd_cells %s]" % (TOK_N_EMBD, LINK_NLANES, TOK_CELL),
        "foreach {k v} {N_EMBD %d NLANES %d HAS_GATHER true TXPOL_MASK 0} { jcc_want %s $k $v }"
        % (TOK_N_EMBD, LINK_NLANES, TOK_CELL),
    ] + ([
        "# the loop's CONTINUE mode (JC_TOK_CONT, 2026-12-03: tok_loop VERSION 2, the prompt",
        "# cache), set and read back.  Emitted only when on: a card without it is byte-identical.",
        "set_property CONFIG.TOK_CONTINUE {true} [get_bd_cells %s]" % TOK_CELL,
        "jcc_want %s TOK_CONTINUE true" % TOK_CELL,
    ] if tok_cont(env) else []) + ([
        "# the fabric SYSMON readout (JC_SYSMON=1, 2026-12-03): HAS_SYSMON and the ADC clock's",
        "# source frequency, set and read back.  Emitted only when on (byte identity when off).",
        "set_property -dict [list CONFIG.HAS_SYSMON {true} CONFIG.SM_CLK_MHZ {%d}] [get_bd_cells %s]"
        % (mhz, TOK_CELL),
        "foreach {k v} {HAS_SYSMON true SM_CLK_MHZ %d} { jcc_want %s $k $v }" % (mhz, TOK_CELL),
    ] if sysmon_on(env) else []) + [
        "foreach i [get_bd_intf_pins -quiet %s/*] { puts \"JCCARD_BD INTF %s [file tail $i]\" }"
        % (TOK_CELL, TOK_CELL),
        "foreach i {s_host m_seam s_ctl m_hbm m_axis_tx s_axis_rx} {",
        "  if {[llength [get_bd_intf_pins -quiet %s/$i]] != 1} {" % TOK_CELL,
        "    error \"JCCARD_BD FAIL: no inferred interface %s/$i\"" % TOK_CELL,
        "  }",
        "}",
    ]
    L += [
        "# The clock association is EXACT, not a superset: without rtl/jc_tok_top.vhd's",
        "# X_INTERFACE_PARAMETER attributes Vivado put all six interfaces on aclk (AXIS too) and",
        "# then refused the set (BD 41-737, read-only; MEASURED jcloop_bd1).",
    ]
    for clk, intfs in (("aclk", "s_host:m_seam:s_ctl:m_hbm"), ("user_clk", "m_axis_tx:s_axis_rx")):
        L += [
            "set _ab [get_property CONFIG.ASSOCIATED_BUSIF [get_bd_pins %s/%s]]" % (TOK_CELL, clk),
            "if {[lsort [split $_ab :]] ne [lsort [split {%s} :]]} {" % intfs,
            "  error \"JCCARD_BD FAIL: %s/%s ASSOCIATED_BUSIF is \\\"$_ab\\\", not exactly %s\""
            % (TOK_CELL, clk, intfs),
            "}",
            "puts \"JCCARD_BD %s/%s ASSOCIATED_BUSIF $_ab\"" % (TOK_CELL, clk),
        ]
    L += [
        _c(CORE_CLK, "%s/aclk" % TOK_CELL),
        "if {[get_property TYPE [get_bd_pins %s/arst]] eq \"rst\"" % TOK_CELL,
        "    && [string toupper [get_property CONFIG.POLARITY [get_bd_pins %s/arst]]] ne \"ACTIVE_HIGH\"} {" % TOK_CELL,
        "  set_property CONFIG.POLARITY ACTIVE_HIGH [get_bd_pins %s/arst]" % TOK_CELL,
        "}",
        _c(CORE_RST, "%s/arst" % TOK_CELL),
        "connect_bd_intf_net [get_bd_intf_pins %s/m_hbm] [get_bd_intf_pins %s/S02_AXI]" % (TOK_CELL, HBM_SC_CELL),
        "# the GTG clock (hw/jc/link/rtl/jc_gtg_clk.vhd): 156.25 MHz for the QPLL through the ECO,",
        "# and init_clk = 1250 / INIT_DIV MHz for the Aurora core (Task 5 ruling: init_clk is",
        "# this port, not sclk; C_INIT_CLK is set from the same jc_init_div by jc_aurora_config).",
        "create_bd_cell -type module -reference %s %s" % (GTG_MODULE, GTG_CELL),
        "set_property CONFIG.INIT_DIV [jc_init_div %s] [get_bd_cells %s]" % (rate, GTG_CELL),
        "jcc_want %s INIT_DIV [jc_init_div %s]" % (GTG_CELL, rate),
        "# the module reference's output clocks carry no FREQ_HZ of their own (IP_Flow 19-4751,",
        "# MEASURED jcloop_bd1); stated here so the Aurora init_clk and tok/init_clk see the real rate",
        "# (sclk is not inferred as a clock interface and has no FREQ_HZ: BD 41-1411, jcloop_bd3)",
        "foreach {pin hz} [list init_clk [expr {1250000000 / [jc_init_div %s]}] gtg_clk 156250000] {" % rate,
        "  set_property CONFIG.FREQ_HZ $hz [get_bd_pins %s/$pin]" % GTG_CELL,
        "  if {[get_property CONFIG.FREQ_HZ [get_bd_pins %s/$pin]] != $hz} {" % GTG_CELL,
        "    error \"JCCARD_BD FAIL: %s/$pin FREQ_HZ reads [get_property CONFIG.FREQ_HZ [get_bd_pins %s/$pin]], not $hz\"" % (GTG_CELL, GTG_CELL),
        "  }",
        "}",
        _c("sysclk_buf/IBUF_OUT", "%s/sys_i" % GTG_CELL),
        "create_bd_cell -type ip -vlnv %s %s" % (AUR_VLNV, AUR_CELL),
        "set _acfg [jc_aurora_config %d %s card]" % (LINK_NLANES, rate),
        "set_property -dict $_acfg [get_bd_cells %s]" % AUR_CELL,
        "# after the dict: the refclk choice depends on C_UCOLUMN_USED and C_START_QUAD",
        "jc_aurora_refclk [get_bd_cells %s]" % AUR_CELL,
        "jc_aurora_check [get_bd_cells %s] $_acfg" % AUR_CELL,
        "if {abs([get_property CONFIG.C_INIT_CLK [get_bd_cells %s]] - 1250.0 / [get_property CONFIG.INIT_DIV [get_bd_cells %s]]) > 0.001} {"
        % (AUR_CELL, GTG_CELL),
        "  error \"JCCARD_BD FAIL: %s C_INIT_CLK does not match %s INIT_DIV\"" % (AUR_CELL, GTG_CELL),
        "}",
        "foreach i [get_bd_intf_pins -quiet %s/*] { puts \"JCCARD_BD INTF %s [file tail $i]\" }"
        % (AUR_CELL, AUR_CELL),
        "make_bd_intf_pins_external [get_bd_intf_pins %s/GT_DIFF_REFCLK1]" % AUR_CELL,
        "set_property name gt_refclk [get_bd_intf_ports GT_DIFF_REFCLK1_0]",
        "set_property CONFIG.FREQ_HZ 156250000 [get_bd_intf_ports gt_refclk]",
        "make_bd_intf_pins_external [get_bd_intf_pins %s/GT_SERIAL_TX]" % AUR_CELL,
        "set_property name gt_tx [get_bd_intf_ports GT_SERIAL_TX_0]",
        "make_bd_intf_pins_external [get_bd_intf_pins %s/GT_SERIAL_RX]" % AUR_CELL,
        "set_property name gt_rx [get_bd_intf_ports GT_SERIAL_RX_0]",
        "foreach p {gt_refclk gt_tx gt_rx} {",
        "  if {[llength [get_bd_intf_ports -quiet $p]] != 1} { error \"JCCARD_BD FAIL: no BD interface port $p\" }",
        "}",
        "connect_bd_intf_net [get_bd_intf_pins %s/m_axis_tx] [get_bd_intf_pins %s/USER_DATA_S_AXIS_TX]" % (TOK_CELL, AUR_CELL),
        "connect_bd_intf_net [get_bd_intf_pins %s/USER_DATA_M_AXIS_RX] [get_bd_intf_pins %s/s_axis_rx]" % (AUR_CELL, TOK_CELL),
        _c("%s/init_clk" % GTG_CELL, "%s/init_clk" % AUR_CELL),
        _c("%s/init_clk" % GTG_CELL, "%s/init_clk" % TOK_CELL),
        _c("%s/user_clk_out" % AUR_CELL, "%s/user_clk" % TOK_CELL),
        _c("%s/tx_channel_up" % AUR_CELL, "%s/tx_channel_up" % TOK_CELL),
        _c("%s/rx_channel_up" % AUR_CELL, "%s/rx_channel_up" % TOK_CELL),
        _c("%s/gt_pll_lock" % AUR_CELL, "%s/gt_pll_lock" % TOK_CELL),
        _c("%s/locked" % GTG_CELL, "%s/gtg_locked" % TOK_CELL),
        "# TX/RX_Simplex has tx_reset_pb and rx_reset_pb, no reset_pb (Task 5): one reset drives both",
        _c("%s/aur_reset_pb" % TOK_CELL, "%s/tx_reset_pb" % AUR_CELL),
        _c("%s/aur_reset_pb" % TOK_CELL, "%s/rx_reset_pb" % AUR_CELL),
        _c("%s/aur_pma_init" % TOK_CELL, "%s/pma_init" % AUR_CELL),
        _c("%s/aur_tx_polarity" % TOK_CELL, "%s/gt_txpolarity" % AUR_CELL),
        "# Every other Aurora input, tied from hw/jc/link/aurora_ties.py.  An IP input left",
        "# open takes component.xml's default, 0 for all of these, and validate_bd_design does",
        "# not warn: gt_txdiffctrl = 0 is the minimum TX swing (Task 5 trap).",
        "# The GT DRP AXI4-Lite slave (s_axi_*) exists only when drp_mode is not Disabled: the BD",
        "# cell defaults to Disabled (MEASURED 2026-11-11, aurprobe: no s_axi_* pins), where the",
        "# packaged IP of Task 5 refused Disabled.  Its ties are emitted for the other case.",
        "set _drp [get_property CONFIG.drp_mode [get_bd_cells %s]]" % AUR_CELL,
        "puts \"JCCARD_BD %s drp_mode $_drp\"" % AUR_CELL,
    ]
    for name, d, w in aurora_core_ports():
        if d != "in" or name in T.MAPPED:
            continue
        v = T.tie_value(name, w or 1, LINK_NLANES)
        if v is None:
            sys.exit("ABORT: Aurora input %s is not in hw/jc/link/aurora_ties.py" % name)
        cell = "tie_%s" % name
        body = [
            "create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 %s" % cell,
            "set_property -dict [list CONFIG.CONST_WIDTH {%d} CONFIG.CONST_VAL {0x%X}] [get_bd_cells %s]"
            % (w or 1, int(v, 2), cell),
            _c("%s/dout" % cell, "%s/%s" % (AUR_CELL, name)),
        ]
        if name.startswith("s_axi_"):
            L += ["if {$_drp ne \"Disabled\"} {"] + ["  " + l for l in body] + [
                  "} elseif {[llength [get_bd_pins -quiet %s/%s]]} {" % (AUR_CELL, name),
                  "  error \"JCCARD_BD FAIL: %s/%s exists with drp_mode Disabled\"" % (AUR_CELL, name),
                  "}"]
        else:
            L += body
    L += [
        "# THE ORACLE FOR THE TIES: every input pin of the Aurora cell carries a net, except the",
        "# members of the three interfaces connected as interfaces (and those must be connected).",
        "foreach i {GT_DIFF_REFCLK1 GT_SERIAL_RX USER_DATA_S_AXIS_TX} {",
        "  if {[llength [get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins %s/$i]]] != 1} {" % AUR_CELL,
        "    error \"JCCARD_BD FAIL: %s/$i is not connected\"" % AUR_CELL,
        "  }",
        "}",
        "set _open {}",
        "set _nin 0",
        "foreach p [get_bd_pins -of_objects [get_bd_cells %s] -filter {DIR == I}] {" % AUR_CELL,
        "  incr _nin",
        "  set n [file tail $p]",
        "  if {[llength [get_bd_nets -quiet -of_objects $p]]} { continue }",
        "  if {$n in {gt_refclk1_p gt_refclk1_n rxp rxn s_axi_tx_tdata s_axi_tx_tkeep s_axi_tx_tlast s_axi_tx_tvalid}} { continue }",
        "  lappend _open $n",
        "}",
        "puts \"JCCARD_BD %s inputs=$_nin open=[llength $_open] $_open\"" % AUR_CELL,
        "if {[llength $_open]} { error \"JCCARD_BD FAIL: %s inputs with no net: $_open\" }" % AUR_CELL,
    ]
    if tp_link(env):
        i = L.index("create_bd_cell -type ip -vlnv %s %s" % (AUR_VLNV, AUR_CELL))
        if P is None:
            sys.exit("ABORT: link_lines under JC_TP_LINK needs the gen_pcieep module (P)")
        L = L[:i] + tp_core_lines(P, mhz, rate)
    return L


# ==== TP phase 3: the card link cell and eight Aurora cores (plan 2026-12-05-jc-tp-phase3 Task 7) ===
# Under JC_TP_LINK=1 the single PP core `aur` is NOT emitted (GT channel 0 is the TP link's; tok is
# built HAS_LINK false, its link inputs tied), and the BD gets:
#   tpl (rtl/jc_tp_top.vhd)  tp_card_link + the host register page on axil2eng's next MI at
#                            TP_CTL_BASE (4K) + the cores' resets; its card face joins the card's
#                            36 TP face pins (tp_tx_*, err_tp, tpl_*) name for name
#   aurtp0..aurtp7           Aurora 64B66B, 1 lane, TX/RX_Simplex, core k on GTYE4_CHANNEL_X0Y<2k>
#                            (aurora_cfg.tcl JC_TP_CORES); cores 2q at SupportLevel 1 own quad q's
#                            GTYE4_COMMON and user clock, cores 2q+1 at SupportLevel 0 take both
#                            (MEASURED by IP generation, tp1-ledger ninth agent)
TP_MODULE, TP_CELL = "jc_tp_top", "tpl"
TP_AUR = "aurtp%d"
TP_NCORE = 4 * 2
TP_CTL_BASE = 0x00030000
TP_FACE_RE = re.compile(r"^\s+((?:tp_tx_\w+)|err_tp|(?:tpl_\w+))\s*:\s*(in|out)\b", re.M)
TP_FACE_N = 36
# the Aurora pins an SL0 core takes from its quad's SL1 core: (SL1 output pattern, SL0 input pattern);
# the quad index in the QPLL pin names is matched by glob and must match exactly one pin each side
TP_SHARE = (("gt_refclk1_out", "refclk1_in"), ("user_clk_out", "user_clk"),
            ("sync_clk_out", "sync_clk"), ("mmcm_not_locked_out", "mmcm_not_locked"),
            ("gt_qpllclk_quad*_out", "gt_qpllclk_quad*_in"),
            ("gt_qpllrefclk_quad*_out", "gt_qpllrefclk_quad*_in"),
            ("gt_qplllock_quad*_out", "gt_qplllock_quad*_in"),
            ("gt_qpllrefclklost_quad*_out", "gt_qpllrefclklost_quad*"))
# jccard_tp3h (docs/superpowers/specs/2026-12-07-jc-tp3h-link-diagnostics.md): tpl drives each core's GT
# analog settings from its GT<k> host register (no tie cell for these), and reads each core's RX
# diagnostics and each quad's QPLL lock.  (core pin, tpl pin suffix): tpl pin is aur<k>_<suffix>.
TP_GT_DRIVEN = (("gt_txdiffctrl", "txdiff"), ("gt_txprecursor", "txpre"), ("gt_txpostcursor", "txpost"),
                ("gt_rxlpmen", "rxlpmen"))
TP_DIAG_IN = (("rx_hard_err", "rx_herr"), ("rx_soft_err", "rx_serr"), ("rx_lane_up", "rx_lup"),
              ("gt_rxbufstatus", "rxbufst"))
# rtl/jc_tp_top.vhd's reset constant for each driven pin: it must equal aurora_ties.py's tie, so the
# card powers up with the values jccard_tp3g had tied
TP_GT_RST_CONST = {"gt_txdiffctrl": "TXDIFF_RST", "gt_txprecursor": "TXPRE_RST",
                   "gt_txpostcursor": "TXPOST_RST", "gt_rxlpmen": "RXLPMEN_RST"}


def tp_gt_reset_check(path=None):
    """rtl/jc_tp_top.vhd's GT reset constants against aurora_ties.py (TIES, or ZERO_OK = all zero);
    exits on a mismatch.  Returns {pin: bits}."""
    path = path or os.path.join(REPO, "rtl", "jc_tp_top.vhd")
    t = open(path).read()
    out = {}
    for pin, c in TP_GT_RST_CONST.items():
        m = re.search(r"constant %s\s*:\s*std_logic(?:_vector\((\d+) downto 0\))?\s*:=\s*[\"']([01]+)[\"'];" % c, t)
        if not m:
            sys.exit("ABORT: %s has no constant %s" % (path, c))
        got = m.group(2)
        if pin in aurora_ties.TIES:
            want = aurora_ties.TIES[pin]
        elif pin in aurora_ties.ZERO_OK:
            want = "0" * len(got)
        else:
            sys.exit("ABORT: %s is neither tied nor ZERO_OK in hw/jc/link/aurora_ties.py" % pin)
        if got != want:
            sys.exit("ABORT: rtl/jc_tp_top.vhd %s = %s, but jccard_tp3g tied %s to %s (aurora_ties.py): "
                     "power-up would differ" % (c, got, pin, want))
        out[pin] = got
    return out


# tok's link inputs under HAS_LINK false: tied.  Its user_clk and init_clk take CORE_CLK, tok's own
# aclk (2026-12-06, jccard_tp3d's link CDC refusal, docs/debugging/2026-12-06_jccard-tp3d-link-cdc.md):
# on gtgclk/init_clk (as before) jc_tok_top's FIFO pointer synchronisers stayed clocked by a foreign
# clock and crossed aclk -> init_clk unbounded; on aclk nothing in tok crosses at all.
TP_TOK_TIES = (("m_axis_tx_tready", 1), ("s_axis_rx_tdata", 64), ("s_axis_rx_tkeep", 8),
               ("s_axis_rx_tlast", 1), ("s_axis_rx_tvalid", 1), ("tx_channel_up", 1),
               ("rx_channel_up", 1), ("gt_pll_lock", 1))


def tp_face(path=None):
    """[(name, dir)] of fk33_llama_top's TP face, read from the card top (the card wrapper exports
    exactly these under FK33_TP_LINK)."""
    path = path or os.path.join(REPO, "rtl", "fk33_llama_top.vhd")
    ports = TP_FACE_RE.findall(open(path).read())
    if len(ports) != TP_FACE_N:
        sys.exit("ABORT: %s has %d TP face ports, expected %d" % (path, len(ports), TP_FACE_N))
    return ports


def tp_gaddr_w(P):
    """tp_tx_gaddr's width on the card: VN_W - clog2(LANES), VN_W = maximum(13, clog2(REGMAX+1))."""
    return max(13, P.MODEL_REGMAX.bit_length()) - 3


def tp_core_lines(P, mhz, rate):
    """Replaces the `aur` block of link_lines under JC_TP_LINK: tok's ties, tpl, eight cores."""
    T = aurora_ties
    tp_gt_reset_check()
    L = [
        "# ---- TP phase 3 (JC_TP_LINK=1): no PP core; tok without its link; tpl and eight cores ----",
        "set_property CONFIG.HAS_LINK {false} [get_bd_cells %s]" % TOK_CELL,
        "jcc_want %s HAS_LINK false" % TOK_CELL,
        _c(CORE_CLK, "%s/init_clk" % TOK_CELL),
        _c(CORE_CLK, "%s/user_clk" % TOK_CELL),
        _c("%s/locked" % GTG_CELL, "%s/gtg_locked" % TOK_CELL),
    ]
    for name, w in TP_TOK_TIES:
        cell = "tie_tok_%s" % name
        L += ["create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 %s" % cell,
              "set_property -dict [list CONFIG.CONST_WIDTH {%d} CONFIG.CONST_VAL {0}] [get_bd_cells %s]"
              % (w, cell),
              _c("%s/dout" % cell, "%s/%s" % (TOK_CELL, name))]
    L += [
        "# TX polarity: tpl's TXPOL register (rtl/jc_tp_top.vhd, 0x048) drives each core's gt_txpolarity",
        "# and resets to 0, the MEASURED lane map's polarity on all eight lanes and both dies.",
        "if {[jc_tp_txpol_mask] != 0} {",
        "  error \"JCCARD_TP_LINK FAIL: aurora_cfg.tcl JC_TP_CORES TX polarity mask is [jc_tp_txpol_mask], tpl's TXPOL resets to 0\"",
        "}",
        "create_bd_cell -type module -reference %s %s" % (TP_MODULE, TP_CELL),
        "set_property -dict [list CONFIG.CLK_MHZ {%d} CONFIG.GADDR_W {%d}] [get_bd_cells %s]"
        % (mhz, tp_gaddr_w(P), TP_CELL),
        "foreach {k v} {CLK_MHZ %d GADDR_W %d} { jcc_want %s $k $v }" % (mhz, tp_gaddr_w(P), TP_CELL),
        "foreach i {s_ctl %s %s} {" % (" ".join("m_axis_tx%d" % k for k in range(TP_NCORE)),
                                       " ".join("s_axis_rx%d" % k for k in range(TP_NCORE))),
        "  if {[llength [get_bd_intf_pins -quiet %s/$i]] != 1} {" % TP_CELL,
        "    error \"JCCARD_TP_LINK FAIL: no inferred interface %s/$i\"" % TP_CELL,
        "  }",
        "}",
        _c(CORE_CLK, "%s/aclk" % TP_CELL),
        "if {[get_property TYPE [get_bd_pins %s/arst]] eq \"rst\"} {" % TP_CELL,
        "  set_property CONFIG.POLARITY ACTIVE_HIGH [get_bd_pins %s/arst]" % TP_CELL,
        "}",
        _c(CORE_RST, "%s/arst" % TP_CELL),
        _c("%s/init_clk" % GTG_CELL, "%s/init_clk" % TP_CELL),
        _c("%s/locked" % GTG_CELL, "%s/gtg_locked" % TP_CELL),
    ]
    for k in range(TP_NCORE):
        cell, sl1 = TP_AUR % k, TP_AUR % (k - k % 2)
        L += [
            "create_bd_cell -type ip -vlnv %s %s" % (AUR_VLNV, cell),
            "set _acfg [jc_tp_aurora_config %d %s card]" % (k, rate),
            "set_property -dict $_acfg [get_bd_cells %s]" % cell,
            "jc_tp_aurora_refclk [get_bd_cells %s] %d" % (cell, k),
            "jc_aurora_check [get_bd_cells %s] $_acfg" % cell,
            "if {abs([get_property CONFIG.C_INIT_CLK [get_bd_cells %s]] - 1250.0 / [get_property CONFIG.INIT_DIV [get_bd_cells %s]]) > 0.001} {"
            % (cell, GTG_CELL),
            "  error \"JCCARD_TP_LINK FAIL: %s C_INIT_CLK does not match %s INIT_DIV\"" % (cell, GTG_CELL),
            "}",
            "make_bd_intf_pins_external [get_bd_intf_pins %s/GT_SERIAL_TX]" % cell,
            "set_property name gt_tx%d [get_bd_intf_ports GT_SERIAL_TX_0]" % k,
            "make_bd_intf_pins_external [get_bd_intf_pins %s/GT_SERIAL_RX]" % cell,
            "set_property name gt_rx%d [get_bd_intf_ports GT_SERIAL_RX_0]" % k,
        ]
        if k % 2 == 0:
            q = k // 2
            L += [
                "make_bd_intf_pins_external [get_bd_intf_pins %s/GT_DIFF_REFCLK1]" % cell,
                "set_property name gt_refclk%d [get_bd_intf_ports GT_DIFF_REFCLK1_0]" % q,
                "set_property CONFIG.FREQ_HZ 156250000 [get_bd_intf_ports gt_refclk%d]" % q,
            ]
        else:
            L += ["# %s (SupportLevel 0) takes %s's COMMON, refclk and user clock" % (cell, sl1),
                  "foreach {o i} {%s} {" % " ".join("%s %s" % s for s in TP_SHARE),
                  "  set po [get_bd_pins -quiet %s/$o]" % sl1,
                  "  set pi [get_bd_pins -quiet %s/$i]" % cell,
                  "  if {[llength $po] != 1 || [llength $pi] != 1} {",
                  "    error \"JCCARD_TP_LINK FAIL: %s/$o ([llength $po]) -> %s/$i ([llength $pi]), want one each\""
                  % (sl1, cell),
                  "  }",
                  "  connect_bd_net $po $pi",
                  "}"]
        L += [
            "connect_bd_intf_net [get_bd_intf_pins %s/m_axis_tx%d] [get_bd_intf_pins %s/USER_DATA_S_AXIS_TX]"
            % (TP_CELL, k, cell),
            "connect_bd_intf_net [get_bd_intf_pins %s/USER_DATA_M_AXIS_RX] [get_bd_intf_pins %s/s_axis_rx%d]"
            % (cell, TP_CELL, k),
            _c("%s/user_clk_out" % sl1, "%s/aur%d_user_clk" % (TP_CELL, k)),
            _c("%s/init_clk" % GTG_CELL, "%s/init_clk" % cell),
            _c("%s/tx_channel_up" % cell, "%s/aur%d_tx_up" % (TP_CELL, k)),
            _c("%s/rx_channel_up" % cell, "%s/aur%d_rx_up" % (TP_CELL, k)),
            _c("%s/aur%d_reset_pb" % (TP_CELL, k), "%s/tx_reset_pb" % cell),
            _c("%s/aur%d_reset_pb" % (TP_CELL, k), "%s/rx_reset_pb" % cell),
            _c("%s/aur_pma_init" % TP_CELL, "%s/pma_init" % cell),
            _c("%s/aur%d_txpol" % (TP_CELL, k), "%s/gt_txpolarity" % cell),
        ]
        # jccard_tp3h: the GT settings from tpl's GT<k> register, the RX diagnostics into tpl
        L += [_c("%s/aur%d_%s" % (TP_CELL, k, suf), "%s/%s" % (cell, pin)) for pin, suf in TP_GT_DRIVEN]
        L += [_c("%s/%s" % (cell, pin), "%s/aur%d_%s" % (TP_CELL, k, suf)) for pin, suf in TP_DIAG_IN]
        if k % 2 == 0:
            # the quad's QPLL lock: the SupportLevel-1 core's gt_qplllock (its COMMON's QPLL1LOCK)
            L += [_c("%s/gt_qplllock" % cell, "%s/qpll%d_lock" % (TP_CELL, k // 2))]
    # every other Aurora input: ONE tie cell per port, on every core that has the pin
    L += ["# Every other Aurora input, tied from hw/jc/link/aurora_ties.py, one tie per port on every",
          "# core that has the pin (the SL0 cores lack some).  gt_txpolarity is MAPPED (not tied):",
          "# tpl/aur<k>_txpol above, the host's TXPOL register."]
    cells = " ".join(TP_AUR % k for k in range(TP_NCORE))
    for name, d, w in aurora_core_ports():
        if d != "in" or name in T.MAPPED or name.startswith("s_axi_"):
            continue
        if name in dict(TP_GT_DRIVEN):
            continue                         # driven by tpl (jccard_tp3h), never tied
        v = T.tie_value(name, w or 1, 1)
        if v is None:
            sys.exit("ABORT: Aurora input %s is not in hw/jc/link/aurora_ties.py" % name)
        cell = "tie_tp_%s" % name
        L += ["create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 %s" % cell,
              "set_property -dict [list CONFIG.CONST_WIDTH {%d} CONFIG.CONST_VAL {0x%X}] [get_bd_cells %s]"
              % (w or 1, int(v, 2), cell),
              "foreach c {%s} {" % cells,
              "  if {[llength [get_bd_pins -quiet $c/%s]] == 1 && ![llength [get_bd_nets -quiet -of_objects [get_bd_pins $c/%s]]]} {"
              % (name, name),
              "    connect_bd_net [get_bd_pins %s/dout] [get_bd_pins $c/%s]" % (cell, name),
              "  }",
              "}"]
    L += [
        "# THE ORACLE FOR THE CORES: every input pin of each core carries a net, except the members",
        "# of the interfaces connected as interfaces; the DRP slave must not exist (drp_mode Disabled).",
        "foreach c {%s} {" % cells,
        "  if {[get_property CONFIG.drp_mode [get_bd_cells $c]] ne \"Disabled\"} {",
        "    error \"JCCARD_TP_LINK FAIL: $c drp_mode [get_property CONFIG.drp_mode [get_bd_cells $c]], the ties assume Disabled\"",
        "  }",
        "  set _open {}",
        "  foreach p [get_bd_pins -of_objects [get_bd_cells $c] -filter {DIR == I}] {",
        "    set n [file tail $p]",
        "    if {[llength [get_bd_nets -quiet -of_objects $p]]} { continue }",
        "    if {$n in {gt_refclk1_p gt_refclk1_n rxp rxn s_axi_tx_tdata s_axi_tx_tkeep s_axi_tx_tlast s_axi_tx_tvalid}} { continue }",
        "    lappend _open $n",
        "  }",
        "  if {[llength $_open]} { error \"JCCARD_TP_LINK FAIL: $c inputs with no net: $_open\" }",
        "}",
        "puts \"JCCARD_TP_LINK cores=%d sl1=%s\"" % (TP_NCORE, " ".join(TP_AUR % k for k in range(0, TP_NCORE, 2))),
    ]
    return L


def tp_late_lines(P):
    """After the card: the card's TP face to tpl's, name for name, every pin present on both."""
    face = tp_face()
    L = ["",
         "# ---- TP phase 3: the card's TP face (fk33_card under FK33_TP_LINK) to tpl ---------------",
         "foreach n {%s} {" % " ".join(n for n, _ in face),
         "  set a [get_bd_pins -quiet %s/$n]" % P.CARD_CELL,
         "  set b [get_bd_pins -quiet %s/$n]" % TP_CELL,
         "  if {[llength $a] != 1 || [llength $b] != 1} {",
         "    error \"JCCARD_TP_LINK FAIL: face pin $n: card [llength $a], tpl [llength $b]\"",
         "  }",
         "  connect_bd_net $a $b",
         "}",
         "puts \"JCCARD_TP_LINK face=%d\"" % len(face)]
    return L


TOK_CTL_MI = 3     # axil2eng M00/M01 engine, M02 tok/s_host (the seam block), M03 tok/s_ctl


def link_ctl_lines(P):
    """After the seam block: tok/m_seam -> the seam, and one more axil2eng MI for tok/s_ctl."""
    return [
        "",
        "# the seam sits BEHIND the loop: tok/s_host took the seam's axil2eng MI above, and",
        "# tok/m_seam (jc_seam_mux: the host's path when the loop does not own the seam) is",
        "# the seam's only master.  tok/s_ctl (the loop's registers) is one more MI.",
        "connect_bd_intf_net [get_bd_intf_pins %s/m_seam] [get_bd_intf_pins %s/s_axi]" % (TOK_CELL, P.SEAM_CELL),
        "set n [get_property CONFIG.NUM_MI [get_bd_cells axil2eng]]",
        "if {$n != %d} { error \"JCCARD_BD FAIL: axil2eng NUM_MI is $n before tok/s_ctl, expected %d\" }"
        % (TOK_CTL_MI, TOK_CTL_MI),
        "set_property CONFIG.NUM_MI %d [get_bd_cells axil2eng]" % (TOK_CTL_MI + 1),
        "connect_bd_intf_net [get_bd_intf_pins axil2eng/M%02d_AXI] [get_bd_intf_pins %s/s_ctl]" % (TOK_CTL_MI, TOK_CELL),
        "",
    ]


def _c(a, b):
    """One connect_bd_net with exactly two endpoints (gen_pcieep's net parser and the
    reset-topology check read two-endpoint lines only)."""
    return "connect_bd_net [get_bd_pins %s] [get_bd_pins %s]" % (a, b)


# ---- board sections (no gen_pcieep needed; the test calls these directly) -------------
def clock_lines(mhz, env=None):
    L = [
        "",
        "# ---- clocks and resets (hw/jc/loader/jc_loader_bd.tcl's, clk_out3 = clk_core) ---",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:util_ds_buf:2.2 sysclk_buf",
        "set_property CONFIG.C_BUF_TYPE {IBUFDS} [get_bd_cells sysclk_buf]",
        "make_bd_intf_pins_external [get_bd_intf_pins sysclk_buf/CLK_IN_D]",
        "set_property name sysclk [get_bd_intf_ports CLK_IN_D_0]",
        "set_property CONFIG.FREQ_HZ 200000000 [get_bd_intf_ports sysclk]",
        "",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0",
        "set_property -dict [list CONFIG.PRIM_IN_FREQ.VALUE_SRC USER] [get_bd_cells clk_wiz_0]",
        "set_property -dict [list CONFIG.PRIM_SOURCE {No_buffer} CONFIG.PRIM_IN_FREQ {200.000} \\",
        "  CONFIG.USE_RESET {false} \\",
        "  CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {100.000} \\",
        "  CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {200.000} \\",
        "  CONFIG.CLKOUT3_USED {true} CONFIG.CLKOUT3_REQUESTED_OUT_FREQ {%.3f}] [get_bd_cells clk_wiz_0]" % mhz,
        "foreach {k v} {PRIM_SOURCE No_buffer USE_RESET false CLKOUT1_REQUESTED_OUT_FREQ 100.000",
        "               CLKOUT2_REQUESTED_OUT_FREQ 200.000 CLKOUT3_REQUESTED_OUT_FREQ %.3f} {" % mhz,
        "  jcc_want clk_wiz_0 $k $v",
        "}",
        _c("sysclk_buf/IBUF_OUT", "clk_wiz_0/clk_in1"),
        "",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 one",
        "set_property -dict [list CONFIG.CONST_VAL {1} CONFIG.CONST_WIDTH {1}] [get_bd_cells one]",
        "# core_reset is named as on the FK33 because gen_pcieep.py's card, seam and grant",
    ]
    if a_split(env):
        L += [
            "# sections name it.  JC_A_CLK_SPLIT: its ext_reset_in is aclk_reset's",
            "# peripheral_aresetn and its dcm_locked a constant 1 (THE RESET TREE, below), so",
            "# the domain leaves reset after aclk_reset does, once BOTH MMCMs have locked.",
        ]
    else:
        L += [
            "# sections name it.  Its ext_reset_in is tied high (not in reset): left unconnected",
            "# it would be tied to zero and hold the domain in reset forever.  There is no",
            "# host-link reset on this board; the domain leaves reset when the MMCM locks.",
        ]
    L += [
        "create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 core_reset",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 apb_rst",
    ]
    split = a_split(env)
    if not split:
        L.append(_c("clk_wiz_0/locked", "core_reset/dcm_locked"))
    L.append(_c("clk_wiz_0/locked", "apb_rst/dcm_locked"))
    if not split:
        L.append(_c("one/dout", "core_reset/ext_reset_in"))
    L += [
        _c("one/dout", "apb_rst/ext_reset_in"),
        _c(CORE_CLK, "core_reset/slowest_sync_clk"),
        _c(APB_CLK, "apb_rst/slowest_sync_clk"),
    ]
    if split:
        L += [
            "",
            "# aclk_a (JC_A_CLK_SPLIT=1): its own MMCM on clk_out2.  One MMCM cannot make",
            "# clk_core and %d MHz together (their lcm is above the VCO range)." % ACLK_A_MHZ,
            "create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_a",
            "set_property -dict [list CONFIG.PRIM_IN_FREQ.VALUE_SRC USER] [get_bd_cells clk_wiz_a]",
        ]
        if b_levers(env):
            L += ["# bclk (JC_B_LEVERS=1): the split B's block clock on clk_wiz_a's clk_out2,",
                  "# half aclk_a (%s)." % BCLK]
        L += [
            "set_property -dict [list CONFIG.PRIM_SOURCE {Global_buffer} CONFIG.PRIM_IN_FREQ {200.000} \\",
            "  CONFIG.USE_RESET {false} \\",
        ]
        if b_levers(env):
            L += [
                "  CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {%.3f} \\"
                % aclk_a_mhz(env),
                "  CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {%.3f}] [get_bd_cells clk_wiz_a]"
                % bclk_mhz(env),
                "foreach {k v} {PRIM_SOURCE Global_buffer USE_RESET false CLKOUT1_REQUESTED_OUT_FREQ %.3f"
                % aclk_a_mhz(env),
                "               CLKOUT2_USED true CLKOUT2_REQUESTED_OUT_FREQ %.3f} {" % bclk_mhz(env),
            ]
        else:
            L += [
                "  CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {%.3f}] [get_bd_cells clk_wiz_a]"
                % aclk_a_mhz(env),
                "foreach {k v} {PRIM_SOURCE Global_buffer USE_RESET false CLKOUT1_REQUESTED_OUT_FREQ %.3f} {"
                % aclk_a_mhz(env),
            ]
        L += [
            "  jcc_want clk_wiz_a $k $v",
            "}",
        ]
        if b_levers(env):
            L += mmcm_readback_lines("clk_wiz_a", 200.0, aclk_a_mhz(env), bclk_mhz(env),
                                     "jcc_mmcm", "JCCARD_MMCM")
        L += [
            _c(REF_CLK, "clk_wiz_a/clk_in1"),
            "",
            "# THE RESET TREE (a450 Task 9 fix).  Every HBM AXI port is reset by aclk_reset,",
            "# so core_reset (the engine's core_aresetn) must DESCEND from it: a read port",
            "# reset while its HBM slave stays released re-opens STRAY-NEXTJOB",
            "# (docs/debugging/2026-08-30_strayreach-is-stray-nextjob-reachable.md;",
            "# gen_pcieep.check_reset_topology refuses the sibling shape).  So aclk_reset",
            "# takes BOTH locks (lock_and), and core_reset takes aclk_reset's",
            "# peripheral_aresetn as its ext_reset_in, with a constant 1 on its dcm_locked:",
            "# an unlock of either MMCM resets the slaves first and the engine through them,",
            "# and nothing resets the engine alone.  ext_reset_in polarity is not set here:",
            "# C_EXT_RESET_HIGH is BD-propagated (value_permission bd).  Read 0 in built",
            "# xci files both from the polarity-less one/dout (jccard_loop3) and from an",
            "# ACTIVE_LOW driver, xdma/axi_aresetn (FK33 build12b); peripheral_aresetn is",
            "# ACTIVE_LOW too.",
            "create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 aclk_reset",
            "create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 lock_and",
            "set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {and}] [get_bd_cells lock_and]",
            "foreach {k v} {C_SIZE 1 C_OPERATION and} { jcc_want lock_and $k $v }",
            _c("clk_wiz_0/locked", "lock_and/Op1"),
            _c("clk_wiz_a/locked", "lock_and/Op2"),
            _c("lock_and/Res", "aclk_reset/dcm_locked"),
            _c("one/dout", "aclk_reset/ext_reset_in"),
            _c(ACLK_A, "aclk_reset/slowest_sync_clk"),
            _c(ACLK_A_RSTN, "core_reset/ext_reset_in"),
            _c("one/dout", "core_reset/dcm_locked"),
        ]
    return L


def hbm_lines(mhz, env=None):
    split = a_split(env)
    amhz = aclk_a_mhz(env) if split else mhz
    aclk, arstn = (ACLK_A, ACLK_A_RSTN) if split else (CORE_CLK, CORE_RSTN)
    L = [
        "",
        "# ---- HBM: 2 stacks, 8 GB, all 32 SAXI on clk_core ---------------------------------",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:hbm:1.0 hbm",
        "set_property -dict [list CONFIG.USER_HBM_DENSITY {8GB} CONFIG.USER_HBM_STACK {2} \\",
        "  CONFIG.USER_MEMORY_DISPLAY {8192}] [get_bd_cells hbm]",
        "set_property -dict [list CONFIG.USER_HBM_REF_CLK_0 {200} CONFIG.USER_HBM_REF_CLK_1 {200}] [get_bd_cells hbm]",
        "# The AXI clock both stacks are told to expect: clk_core, the net every AXI_nn_ACLK",
        "# below is on.",
        "set_property CONFIG.USER_AXI_INPUT_CLK_FREQ {%d} [get_bd_cells hbm]" % amhz,
        "set_property CONFIG.USER_AXI_INPUT_CLK1_FREQ {%d} [get_bd_cells hbm]" % amhz,
        "set_property -dict [list CONFIG.USER_SWITCH_ENABLE_00 {TRUE} CONFIG.USER_SWITCH_ENABLE_01 {TRUE}] [get_bd_cells hbm]",
        "set_property -dict [list CONFIG.USER_CLK_SEL_LIST0 {AXI_00_ACLK} CONFIG.USER_CLK_SEL_LIST1 {AXI_16_ACLK}] [get_bd_cells hbm]",
    ]
    L += ["set_property CONFIG.USER_SAXI_%02d {true} [get_bd_cells hbm]" % n for n in range(32)]
    L += [
        "set_property CONFIG.USER_APB_EN {false} [get_bd_cells hbm]",
        "foreach {k v} {USER_HBM_DENSITY 8GB USER_HBM_STACK 2 USER_HBM_REF_CLK_0 200",
        "               USER_HBM_REF_CLK_1 200 USER_AXI_INPUT_CLK_FREQ %d USER_AXI_INPUT_CLK1_FREQ %d"
        % (amhz, amhz),
        "               USER_SWITCH_ENABLE_00 TRUE USER_SWITCH_ENABLE_01 TRUE",
        "               USER_CLK_SEL_LIST0 AXI_00_ACLK USER_CLK_SEL_LIST1 AXI_16_ACLK USER_APB_EN false} {",
        "  jcc_want hbm $k $v",
        "}",
        "for {set i 0} {$i < 32} {incr i} { jcc_want hbm [format USER_SAXI_%02d $i] true }",
        _c(APB_CLK, "hbm/APB_0_PCLK"),
        _c(APB_CLK, "hbm/APB_1_PCLK"),
        _c("apb_rst/peripheral_aresetn", "hbm/APB_0_PRESET_N"),
        _c("apb_rst/peripheral_aresetn", "hbm/APB_1_PRESET_N"),
        _c(REF_CLK, "hbm/HBM_REF_CLK_0"),
        _c(REF_CLK, "hbm/HBM_REF_CLK_1"),
        "# SAXI_00 (loader) and SAXI_16 (hbm_sc).  The other 30 ports' ACLK/ARESET_N are",
        "# connected where their masters are: the engine's 28 and the grant's 2, below.",
        _c(aclk, "hbm/AXI_00_ACLK"),
        _c(arstn, "hbm/AXI_00_ARESET_N"),
        _c(aclk, "hbm/AXI_16_ACLK"),
        _c(arstn, "hbm/AXI_16_ARESET_N"),
    ]
    return L


def loader_lines(env=None):
    L = [
        "",
        "# ---- the USER4 loader (jc_loader_top, unchanged; hw/jc/loader/jc_loader_bd.tcl) ---",
        "create_bd_cell -type module -reference jc_loader_top %s" % LOADER_CELL,
        "set_property CONFIG.DNA_DIV {10} [get_bd_cells %s]" % LOADER_CELL,
        "jcc_want %s DNA_DIV 10" % LOADER_CELL,
        "# One clock port, so Vivado infers aclk's ASSOCIATED_BUSIF itself (setting it is",
        "# CRITICAL WARNING BD 41-737 on this cell).  Read back.",
        "set _ab [get_property CONFIG.ASSOCIATED_BUSIF [get_bd_pins %s/aclk]]" % LOADER_CELL,
        "if {[lsearch -exact [split $_ab :] %s] < 0} {" % LOADER_INTF,
        "  error \"JCCARD_BD FAIL: %s/aclk ASSOCIATED_BUSIF is \\\"$_ab\\\", %s missing\""
        % (LOADER_CELL, LOADER_INTF),
        "}",
        "puts \"JCCARD_BD %s/aclk ASSOCIATED_BUSIF $_ab\"" % LOADER_CELL,
        "if {[llength [get_bd_intf_pins -quiet %s/%s]] != 1} {" % (LOADER_CELL, LOADER_INTF),
        "  error \"JCCARD_BD FAIL: no inferred %s interface on the loader cell\"" % LOADER_INTF,
        "}",
        _c(CORE_CLK, "%s/aclk" % LOADER_CELL),
        "# arst is a plain active-high data input on this cell (the loader registers it",
        "# with the HBM-ready hold), so it takes peripheral_reset.",
        _c(CORE_RST, "%s/arst" % LOADER_CELL),
        _c("hbm/DRAM_0_STAT_CATTRIP", "%s/hbm_cattrip0" % LOADER_CELL),
        _c("hbm/DRAM_1_STAT_CATTRIP", "%s/hbm_cattrip1" % LOADER_CELL),
        _c("hbm/apb_complete_0", "%s/hbm_ready0" % LOADER_CELL),
        _c("hbm/apb_complete_1", "%s/hbm_ready1" % LOADER_CELL),
    ]
    if a_split(env):
        L += [
            "# JC_A_CLK_SPLIT: SAXI_00 is on aclk_a, the loader on clk_core.  A converter with",
            "# the loader's own inferred protocol (read, then set, then read back).",
            "create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 ld_cdc",
            "set _lp [get_property CONFIG.PROTOCOL [get_bd_intf_pins %s/%s]]" % (LOADER_CELL, LOADER_INTF),
            "set_property CONFIG.PROTOCOL $_lp [get_bd_cells ld_cdc]",
            "jcc_want ld_cdc PROTOCOL $_lp",
            "connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins ld_cdc/S_AXI]"
            % (LOADER_CELL, LOADER_INTF),
            _c(CORE_CLK, "ld_cdc/s_axi_aclk"),
            _c(CORE_RSTN, "ld_cdc/s_axi_aresetn"),
            _c(ACLK_A, "ld_cdc/m_axi_aclk"),
            _c(ACLK_A_RSTN, "ld_cdc/m_axi_aresetn"),
        ] + rs_lines("ld_rs", "ld_cdc/M_AXI", 0)
    else:
        L.append("connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins hbm/SAXI_00]"
                 % (LOADER_CELL, LOADER_INTF))
    for pin, port in LOADER_PINS:
        L.append("create_bd_port -dir O %s" % port)
        L.append("connect_bd_net [get_bd_pins %s/%s] [get_bd_ports %s]" % (LOADER_CELL, pin, port))
    return L


def jtag_hbm_lines(env=None):
    split = a_split(env)
    return [
        "",
        "# ---- SAXI_16: jtag_hbm (spot checks) and the ctl core's read master ---------------",
        "# 64-bit address and data, as on the FK33 and the loader; the smartconnect does the",
        "# AXI4 -> AXI3 and 64 -> 256 bit conversion.  One clock (NUM_CLKS 1).",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi jtag_hbm",
        "set_property -dict [list CONFIG.M_AXI_DATA_WIDTH {64} CONFIG.M_AXI_ADDR_WIDTH {64}] [get_bd_cells jtag_hbm]",
        "jcc_want jtag_hbm M_AXI_ADDR_WIDTH 64",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 %s" % HBM_SC_CELL,
        "# S00 jtag_hbm, S01 the ctl read master, S02 tok/m_hbm (the embedding gather)",
        "set_property -dict [list CONFIG.NUM_SI {3} CONFIG.NUM_MI {1} CONFIG.NUM_CLKS {%d}] [get_bd_cells %s]"
        % (2 if split else 1, HBM_SC_CELL),
        "jcc_want %s NUM_CLKS %d" % (HBM_SC_CELL, 2 if split else 1),
        "connect_bd_intf_net [get_bd_intf_pins jtag_hbm/M_AXI] [get_bd_intf_pins %s/S00_AXI]" % HBM_SC_CELL,
    ] + ([] if split else [
        "connect_bd_intf_net [get_bd_intf_pins %s/M00_AXI] [get_bd_intf_pins hbm/SAXI_16]" % HBM_SC_CELL,
    ]) + [
        _c(CORE_CLK, "jtag_hbm/aclk"),
        _c(CORE_RSTN, "jtag_hbm/aresetn"),
        _c(CORE_CLK, "%s/aclk" % HBM_SC_CELL),
        _c(CORE_RSTN, "%s/aresetn" % HBM_SC_CELL),
    ] + ([
        "# JC_A_CLK_SPLIT: M00 (to SAXI_16) is on aclk_a; the smartconnect crosses, and a",
        "# register slice on aclk_a stands between it and the HBM port (Task 9b).",
        _c(ACLK_A, "%s/aclk1" % HBM_SC_CELL),
    ] + rs_lines("sc_rs", "%s/M00_AXI" % HBM_SC_CELL, 16) if split else [])


def ctl_lines():
    intfs = "%s:%s" % (CTL_AXIL_INTF, CTL_MEM_INTF)
    L = [
        "",
        "# ---- the USER3 control core (%s; port table in gen_jc_card.py) -------------" % CTL_MODULE,
        "create_bd_cell -type module -reference %s %s" % (CTL_MODULE, CTL_CELL),
        "foreach i [get_bd_intf_pins -quiet %s/*] { puts \"JCCARD_BD INTF %s [file tail $i]\" }"
        % (CTL_CELL, CTL_CELL),
        "foreach i {%s %s} {" % (CTL_AXIL_INTF, CTL_MEM_INTF),
        "  if {[llength [get_bd_intf_pins -quiet %s/$i]] != 1} {" % CTL_CELL,
        "    error \"JCCARD_BD FAIL: no inferred interface %s/$i (gen_jc_card.py CTL table)\"" % CTL_CELL,
        "  }",
        "}",
        "# TWO clock-like pins (aclk and the BSCAN tck) can defeat ASSOCIATED_BUSIF inference,",
        "# which defaults every interface to 100 MHz (the FK33 engine's BD 41-237 trap).  Set",
        "# it only if inference did not (setting it where it is read-only is BD 41-737).",
        "set _ab [get_property CONFIG.ASSOCIATED_BUSIF [get_bd_pins %s/%s]]" % (CTL_CELL, CTL_CLK),
        "if {[lsearch -exact [split $_ab :] %s] < 0 || [lsearch -exact [split $_ab :] %s] < 0} {"
        % (CTL_AXIL_INTF, CTL_MEM_INTF),
        "  set_property CONFIG.ASSOCIATED_BUSIF {%s} [get_bd_pins %s/%s]" % (intfs, CTL_CELL, CTL_CLK),
        "  set _ab [get_property CONFIG.ASSOCIATED_BUSIF [get_bd_pins %s/%s]]" % (CTL_CELL, CTL_CLK),
        "}",
        "foreach i {%s %s} {" % (CTL_AXIL_INTF, CTL_MEM_INTF),
        "  if {[lsearch -exact [split $_ab :] $i] < 0} {",
        "    error \"JCCARD_BD FAIL: %s/%s ASSOCIATED_BUSIF is \\\"$_ab\\\", $i missing\""
        % (CTL_CELL, CTL_CLK),
        "  }",
        "}",
        "puts \"JCCARD_BD %s/%s ASSOCIATED_BUSIF $_ab\"" % (CTL_CELL, CTL_CLK),
        _c(CORE_CLK, "%s/%s" % (CTL_CELL, CTL_CLK)),
        "if {[get_property TYPE [get_bd_pins %s/%s]] eq \"rst\"} {" % (CTL_CELL, CTL_RST),
        "  set_property CONFIG.POLARITY ACTIVE_HIGH [get_bd_pins %s/%s]" % (CTL_CELL, CTL_RST),
        "}",
        _c(CORE_RST, "%s/%s" % (CTL_CELL, CTL_RST)),
    ]
    if CTL_JTAG:
        L.append("# The USER3 BSCANE2 lives in jc_card_top.vhd (%s); its six signals enter"
                 % CTL_RX_ENTITY)
        L.append("# the BD as plain external ports.  TCK's clock constraint goes on the")
        L.append("# primitive's INTERNAL_TCK pin in the build's timing script, as the loader's.")
        for pin, d, port, _ in CTL_JTAG:
            L.append("create_bd_port -dir %s %s" % ("I" if d == "in" else "O", port))
            L.append("connect_bd_net [get_bd_pins %s/%s] [get_bd_ports %s]" % (CTL_CELL, pin, port))
        # The BD port's direction is the ctl pin's (an input of the ctl core is an
        # input of the BD); jc_card_top's component must declare the same.
        L.append("puts \"JCCARD_BD %s/tck TYPE [get_property TYPE [get_bd_pins %s/tck]]\""
                 % (CTL_CELL, CTL_CELL))
    L += [
        "connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins %s/S01_AXI]"
        % (CTL_CELL, CTL_MEM_INTF, HBM_SC_CELL),
        "",
        "# axil2eng: the control interconnect, named as on the FK33 because gen_pcieep.py's",
        "# seam section appends its master to it (NUM_MI + 1) and its card section replaces",
        "# M00's net with engctl.  On this board it is a one-clock smartconnect whose only",
        "# slave port is the ctl core, in the core domain.",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 axil2eng",
        "set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {2} CONFIG.NUM_CLKS {1}] [get_bd_cells axil2eng]",
        "connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins axil2eng/S00_AXI]"
        % (CTL_CELL, CTL_AXIL_INTF),
        _c(CORE_CLK, "axil2eng/aclk"),
        _c(CORE_RSTN, "axil2eng/aresetn"),
    ]
    return L


# ---- sections built from gen_pcieep.py --------------------------------------------------
def eng_lines(P, env=None):
    tiled, split = a_tiled(env), a_split(env)
    aclk, arstn = (ACLK_A, ACLK_A_RSTN) if split else (CORE_CLK, CORE_RSTN)
    L = P._eng_cell_lines()
    L += [
        "# BUILD 20's LEVERS, READ BACK, NOT SET.  build12_levers_off.patch sets",
        "# fk33_engine's FAST_POP default to false; it is the only lever the patch moves",
        "# that is a generic of a BD cell.  Reading the default back proves the project",
        "# compiled the PATCHED engine; setting it here would hide an unpatched tree.  NWIDE,",
        "# SWEEP_PIPE and SCORE_EARLY are generic maps deep inside fk33_llama_top and are",
        "# not visible at BD time: the build checks their `Parameter ... bound to` lines.",
        "set _fp [get_property CONFIG.FAST_POP [get_bd_cells %s]]" % P.ENG_CELL,
        "if {![string is false -strict $_fp]} {",
        "    error \"JCCARD_LEVER FAIL: %s FAST_POP is \\\"$_fp\\\", not false: the levers patch is not applied to fk33_engine.vhd\"" % P.ENG_CELL,
        "}",
        "puts \"JCCARD_LEVER %s FAST_POP $_fp\"" % P.ENG_CELL,
        "",
        "# THE a450 SUBSYSTEM A (JC_A_TILED / JC_A_CLK_SPLIT), set and read back.",
        "# A_X_WIDE: F3's x group port (JC_A_LEVERS, plan 2026-11-17-a-job-overhead).",
        "set_property -dict [list CONFIG.A_TILED {%s} CONFIG.A_CLK_SPLIT {%s} CONFIG.A_X_WIDE {%s}] [get_bd_cells %s]"
        % (str(tiled).lower(), str(split).lower(), str(a_levers(env)).lower(), P.ENG_CELL),
        "jcc_want %s A_TILED %s" % (P.ENG_CELL, str(tiled).lower()),
        "jcc_want %s A_CLK_SPLIT %s" % (P.ENG_CELL, str(split).lower()),
        "jcc_want %s A_X_WIDE %s" % (P.ENG_CELL, str(a_levers(env)).lower()),
        "",
    ] + ([
        "# A's descriptor shape check by bit-serial search (JC_AH_LEVERS, plan",
        "# 2026-12-02-jc-n1-levers Task 15), set and read back.  Emitted only when on, so a",
        "# levers-off block design is byte-identical to before.",
        "set_property CONFIG.SHAPE_FAST {true} [get_bd_cells %s]" % P.ENG_CELL,
        "jcc_want %s SHAPE_FAST true" % P.ENG_CELL,
        "",
    ] if ah_levers(env) else []) + ([
        "# Lever 2, A's front-end prefetch (JC_APREF_LEVERS, docs/2026-12-10_a-prefetch.md), set",
        "# and read back.  The card top's A_PREFETCH is the other half (gen_fk33_card.py).",
        "# Emitted only when on, so a levers-off block design is byte-identical to before.",
        "set_property CONFIG.DESC_PREFETCH {true} [get_bd_cells %s]" % P.ENG_CELL,
        "jcc_want %s DESC_PREFETCH true" % P.ENG_CELL,
        "",
    ] if apref_levers(env) else []) + [

        "# ON THIS BOARD core_clk AND hbm_aclk ARE THE SAME NET, clk_core.  The engine's",
        "# internal crossing (axi_rd_port's async FIFO) is still present and is crossed",
        "# between equal clocks; no AXI clock converter sits between the engine and HBM.",
        _c(CORE_CLK, "%s/core_clk" % P.ENG_CELL),
        _c(CORE_RSTN, "%s/core_aresetn" % P.ENG_CELL),
        _c(aclk, "%s/hbm_aclk" % P.ENG_CELL),
        "",
        "# THE THERMAL HALT: either HBM stack's catastrophic-temperature trip.  The FK33",
        "# drives compute_halt from fk33_thermal (SYSMON plus the HBM trips); the Jungle Cat",
        "# has no fabric thermal guard, so the HBM trips alone halt new A jobs (the engine",
        "# masks GO; a running job is not interrupted).  The loader's own hbm_cattrip0/1",
        "# inputs are unchanged.  CATTRIP is a sticky level from the HBM IP and is not",
        "# synchronised here: the build's timing Tcl must treat it as asynchronous.",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 halt_or",
        "set_property -dict [list CONFIG.C_SIZE {1} CONFIG.C_OPERATION {or}] [get_bd_cells halt_or]",
        _c("hbm/DRAM_0_STAT_CATTRIP", "halt_or/Op1"),
        _c("hbm/DRAM_1_STAT_CATTRIP", "halt_or/Op2"),
        _c("halt_or/Res", "%s/compute_halt" % P.ENG_CELL),
        "",
        "connect_bd_intf_net [get_bd_intf_pins axil2eng/M00_AXI] [get_bd_intf_pins %s/s_axi]" % P.ENG_CELL,
        "connect_bd_intf_net [get_bd_intf_pins axil2eng/M01_AXI] [get_bd_intf_pins %s/s_axix]" % P.ENG_CELL,
        "",
    ]
    hl = P._eng_hbm_lines(aclk, arstn)
    if split:
        L += d_split_assoc_lines(P)
        hl = d_split_hbm_lines(P, hl)
    L += hl
    L += ["# ---- end subsystem A ------------------------------------------------------", ""]
    return L


def d_split_assoc_lines(P):
    """JC_A_CLK_SPLIT: the descriptor master is on core_clk (rtl/matvec_int4_desc_axi.vhd
    D_DUAL), so its interface moves from hbm_aclk's ASSOCIATED_BUSIF to core_clk's, read back
    (the generic association lines above set and checked the one-domain lists first)."""
    d = D_INTF % (P.ENG_NMAST - 1)
    a_if = ":".join("m%02d_axi" % i for i in range(P.ENG_NMAST - 1))
    c_if = "s_axi:s_axix:%s" % d
    return [
        "# JC_A_CLK_SPLIT (a450 Task 9b): A's descriptor fetch (%s) runs on core_clk and" % d,
        "# crosses to aclk_a through %s, so its interface belongs to core_clk." % D_CDC,
        "set_property CONFIG.ASSOCIATED_BUSIF {%s} [get_bd_pins %s/hbm_aclk]" % (a_if, P.ENG_CELL),
        "set_property CONFIG.ASSOCIATED_BUSIF {%s} [get_bd_pins %s/core_clk]" % (c_if, P.ENG_CELL),
        "foreach {pin want} [list %s/core_clk {%s} %s/hbm_aclk {%s}] {"
        % (P.ENG_CELL, c_if, P.ENG_CELL, a_if),
        "    set got [get_property CONFIG.ASSOCIATED_BUSIF [get_bd_pins $pin]]",
        "    if {$got ne $want} { error \"JCCARD_BD FAIL: $pin ASSOCIATED_BUSIF is \\\"$got\\\", not \\\"$want\\\"\" }",
        "    puts \"JCCARD_BD ASSOCIATED_BUSIF $pin = $got\"",
        "}",
    ]


def d_split_hbm_lines(P, hl):
    """JC_A_CLK_SPLIT: _eng_hbm_lines' direct eng/m27_axi -> hbm/SAXI_29 replaced by
    m27 -> d_cdc (clk_core -> aclk_a) -> d_rs (aclk_a) -> SAXI_29.  Exactly one line moves;
    the port's ACLK / ARESET_N stay on aclk_a / aclk_reset (the engine's hbm_aresetn net)."""
    d = D_INTF % (P.ENG_NMAST - 1)
    port = P.ENG_PORT_MAP[P.ENG_NMAST - 1]
    direct = ("connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins hbm/SAXI_%02d]"
              % (P.ENG_CELL, d, port))
    if hl.count(direct) != 1:
        sys.exit("ABORT: gen_pcieep._eng_hbm_lines no longer emits '%s' once" % direct)
    chain = [
        "# the descriptor fetch on clk_core (JC_A_CLK_SPLIT, a450 Task 9b): converter, then a",
        "# register slice on aclk_a, then the port",
        "create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 %s" % D_CDC,
        "set _dp [get_property CONFIG.PROTOCOL [get_bd_intf_pins %s/%s]]" % (P.ENG_CELL, d),
        "set_property CONFIG.PROTOCOL $_dp [get_bd_cells %s]" % D_CDC,
        "jcc_want %s PROTOCOL $_dp" % D_CDC,
        "connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins %s/S_AXI]" % (P.ENG_CELL, d, D_CDC),
        _c(CORE_CLK, "%s/s_axi_aclk" % D_CDC),
        _c(CORE_RSTN, "%s/s_axi_aresetn" % D_CDC),
        _c(ACLK_A, "%s/m_axi_aclk" % D_CDC),
        _c(ACLK_A_RSTN, "%s/m_axi_aresetn" % D_CDC),
    ] + rs_lines(D_RS, "%s/M_AXI" % D_CDC, port)
    i = hl.index(direct)
    return hl[:i] + chain + hl[i + 1:]


def pool_split_lines(P, env=None):
    """bcgrant/m0, m1 -> axi_clock_converter -> hbm/SAXI_30, SAXI_31 on aclk_a: the FK33
    shape of gen_pcieep._card_pool_lines(one_clock=None), with the Jungle Cat's clocks.
    Under JC_B_LEVERS=1 the grant itself is on aclk_a, so m0, m1 go straight into the
    register slices, with no bc_cdc* (plan 2026-11-23-b-lanes-nwide Task 16)."""
    if b_levers(env):
        L = ["# ---- the grant's pool onto SAXI_30/31, no converter (JC_B_LEVERS: the grant",
             "# is on aclk_a, the HBM ports' own clock) ------------------------------------"]
        for i, port in enumerate(P.CARD_SAXI):
            L += [
                "set _gp [get_property CONFIG.PROTOCOL [get_bd_intf_pins %s/m%d]]" % (P.GRANT_CELL, i),
                "if {$_gp ne \"AXI3\"} { error \"JCCARD_BD FAIL: %s/m%d PROTOCOL is $_gp, not AXI3\" }"
                % (P.GRANT_CELL, i),
                "set_property CONFIG.USER_SAXI_%02d {true} [get_bd_cells hbm]" % port,
                _c(ACLK_A, "hbm/AXI_%02d_ACLK" % port),
                _c(ACLK_A_RSTN, "hbm/AXI_%02d_ARESET_N" % port),
            ] + rs_lines("bc_rs%d" % i, "%s/m%d" % (P.GRANT_CELL, i), port)
        return L
    L = ["# ---- the grant's pool onto SAXI_30/31 through converters (JC_A_CLK_SPLIT) -----"]
    for i, port in enumerate(P.CARD_SAXI):
        cc = "bc_cdc%d" % i
        L += [
            "set _gp [get_property CONFIG.PROTOCOL [get_bd_intf_pins %s/m%d]]" % (P.GRANT_CELL, i),
            "if {$_gp ne \"AXI3\"} { error \"JCCARD_BD FAIL: %s/m%d PROTOCOL is $_gp, not AXI3\" }"
            % (P.GRANT_CELL, i),
            "set_property CONFIG.USER_SAXI_%02d {true} [get_bd_cells hbm]" % port,
            "create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 %s" % cc,
            "set_property -dict [list CONFIG.PROTOCOL {AXI3}] [get_bd_cells %s]" % cc,
            "jcc_want %s PROTOCOL AXI3" % cc,
            "connect_bd_intf_net [get_bd_intf_pins %s/m%d] [get_bd_intf_pins %s/S_AXI]"
            % (P.GRANT_CELL, i, cc),
            _c(CORE_CLK, "%s/s_axi_aclk" % cc),
            _c(CORE_RSTN, "%s/s_axi_aresetn" % cc),
            _c(ACLK_A, "%s/m_axi_aclk" % cc),
            _c(ACLK_A_RSTN, "%s/m_axi_aresetn" % cc),
            _c(ACLK_A, "hbm/AXI_%02d_ACLK" % port),
            _c(ACLK_A_RSTN, "hbm/AXI_%02d_ARESET_N" % port),
        ] + rs_lines("bc_rs%d" % i, "%s/M_AXI" % cc, port)
    return L


# C behind three clock converters (JC_B_LEVERS=1, plan 2026-11-23-b-lanes-nwide Task 16):
# (converter, the card's C interface).  S side on clk_core with the card, M side on aclk_a
# with the grant.  PROTOCOL AXI4, not AXI3: the card's kv0, kv1, kv are inferred AXI4
# (8-bit lengths), and an AXI3 S_AXI cannot be joined to them by interface (MEASURED
# BD 41-1285, hw/jc/card/results/cprobe_2026-11-26/cprobe.txt); the grant's C pins are
# 8-bit lengths too, and the grant keeps the low 4 (its m0/m1 stay AXI3 into the HBM).
# The M side joins the grant pin by pin (the probe's `net` join), as C's pins joined it
# before: the grant's c0/c1 are not inferred interfaces, and joining by interface would
# add three slave segments to the card's C address spaces (the probe's intf variants).
C_CC = (("bc_cc0", "kv0"), ("bc_cc1", "kv1"), ("bc_ccw", "kv"))
C_CC_PROTOCOL = "AXI4"
C_CC_RW = {"bc_cc0": "READ_ONLY", "bc_cc1": "READ_ONLY", "bc_ccw": "WRITE_ONLY"}


def c_cc_lines(P):
    L = ["# ---- C behind three clock converters (JC_B_LEVERS): card (clk_core) -> bc_cc* ->",
         "# bcgrant (aclk_a).  The converters ARE the crossing (R28): c_req below is the OR of",
         "# their M-side VALIDs, on the grant's clock."]
    for cc, intf in C_CC:
        L += [
            "set _cp [get_property CONFIG.PROTOCOL [get_bd_intf_pins %s/%s]]" % (P.CARD_CELL, intf),
            "if {$_cp ne \"%s\"} { error \"JCCARD_BD FAIL: %s/%s PROTOCOL is $_cp, not %s\" }"
            % (C_CC_PROTOCOL, P.CARD_CELL, intf, C_CC_PROTOCOL),
            "create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 %s" % cc,
            "set_property -dict [list CONFIG.PROTOCOL {%s}] [get_bd_cells %s]" % (C_CC_PROTOCOL, cc),
            "jcc_want %s PROTOCOL %s" % (cc, C_CC_PROTOCOL),
            _c(CORE_CLK, "%s/s_axi_aclk" % cc),
            _c(CORE_RSTN, "%s/s_axi_aresetn" % cc),
            _c(ACLK_A, "%s/m_axi_aclk" % cc),
            _c(ACLK_A_RSTN, "%s/m_axi_aresetn" % cc),
            "connect_bd_intf_net [get_bd_intf_pins %s/%s] [get_bd_intf_pins %s/S_AXI]"
            % (P.CARD_CELL, intf, cc),
        ]
    L.append("")
    return L


def c_cc_check_lines(env=None):
    """After validation: the converters' propagated widths and modes, read back.  The M
    side joins the grant by net, so a 32-bit address here would truncate silently."""
    if not b_levers(env):
        return []
    L = ["# C's converters after validation (JC_B_LEVERS): 33-bit addresses, 256-bit data."]
    for cc, _ in C_CC:
        L.append("foreach {k v} {ADDR_WIDTH 33 DATA_WIDTH 256 READ_WRITE_MODE %s} { jcc_want %s $k $v }"
                 % (C_CC_RW[cc], cc))
    return L


def card_lines(P, env=None):
    one = (CORE_CLK, CORE_RSTN)
    bl = b_levers(env)
    L = P._card_cells_lines()
    L += card_27b_lines(P)
    if bl:
        L += [
            "# CLOCKS (JC_B_LEVERS=1).  The card on clk_core (%s); the split B inside it" % CORE_CLK,
            "# on b_aclk (aclk_a, %s: its movers and the bst_* master) and b_bclk (bclk," % ACLK_A,
            "# %s: its block).  The grant on aclk_a, the clock of bst_* and of its HBM" % BCLK,
            "# ports; C reaches it through bc_cc0, bc_cc1, bc_ccw.  bst_* joins the grant pin",
            "# by pin, so the card's inferred ASSOCIATED_BUSIF (bst on clk, read-only in the",
            "# BD, BD 41-737) checks nothing and is left as inferred.",
            _c(CORE_CLK, "%s/clk" % P.CARD_CELL),
            _c(ACLK_A, "%s/clk" % P.GRANT_CELL),
            _c(ACLK_A, "%s/b_aclk" % P.CARD_CELL),
            _c(BCLK, "%s/b_bclk" % P.CARD_CELL),
            "",
        ]
        L += P._card_reset_lines(grant_rstn=ACLK_A_RSTN)
    else:
        L += [
            "# CLOCKS.  Both cells sit wholly in the core domain, %s, which on this" % CORE_CLK,
            "# board also clocks every HBM AXI port, so the grant's masters reach the HBM",
            "# directly (the pool section below) with no clock converter.",
            _c(CORE_CLK, "%s/clk" % P.CARD_CELL),
            _c(CORE_CLK, "%s/clk" % P.GRANT_CELL),
            "",
        ]
        L += P._card_reset_lines()
    L += P._card_aseam_lines()
    L += P._card_engctl_lines(one_clock=one)
    L += P._card_hostseam_lines()
    if bl:
        L += c_cc_lines(P)
        L += P._card_grant_lines(c_src=tuple("%s/m_axi_" % cc for cc, _ in C_CC))
    else:
        L += P._card_grant_lines()
    L += pool_split_lines(P, env) if a_split(env) else P._card_pool_lines(one_clock=one)
    L += P._card_grant_addr_lines()
    L += P._card_a_addr_lines()
    L += ["# ---- end subsystems B, C, D -----------------------------------------------", ""]
    return L


PKG_REL = "hw/fk33/gen/model_cfg_pkg_QWEN38_27B.vhd"   # levers off; pkg_rel() in general


def pkg_lines(env=None):
    """Before the BD: the committed 27B package into the project, the 9B one refused."""
    PKG_REL = pkg_rel(env)
    return [
        "",
        "# ---- THE 27B MODEL PACKAGE -------------------------------------------------------",
        "# rtl/model_cfg_pkg.vhd binds the 9B; the 27B card compiles the rebound copy",
        "# %s (GENERATED by gen_pcieep.py's model_pkg_text, committed)." % PKG_REL,
        "# Both declare package model_cfg_pkg, so the 9B file in the project is refused.",
        "# jcc_repo may be set by the caller (a build that copies this script elsewhere);",
        "# otherwise it is this script's repository.",
        "if {![info exists jcc_repo]} {",
        "  set jcc_repo [file normalize [file join [file dirname [info script]] .. .. ..]]",
        "}",
        "set jcc_pkg [file join $jcc_repo %s]" % PKG_REL,
        "if {![file exists $jcc_pkg]} { error \"JCCARD_27B FAIL: $jcc_pkg does not exist\" }",
        "foreach f [get_files -quiet -of_objects [get_filesets sources_1] *model_cfg_pkg.vhd] {",
        "  error \"JCCARD_27B FAIL: $f (the 9B model package) is in the project\"",
        "}",
        "if {[llength [get_files -quiet $jcc_pkg]] == 0} { add_files -norecurse $jcc_pkg }",
        "set_property FILE_TYPE {VHDL 2008} [get_files $jcc_pkg]",
        "update_compile_order -fileset sources_1",
        "puts \"JCCARD_27B package [file tail $jcc_pkg]\"",
    ]


def card_27b_lines(P):
    """The 27B card wrapper, proved from the inferred cell: its host address ports are
    HADDR_W bits wide (15 for QWEN38_27B, 14 for the 9B wrapper that is committed)."""
    w = P.MODEL_HADDR_W
    L = ["# THE CARD IS THE 27B ONE, read from the inferred cell: hr_addr and hw_addr are",
         "# HADDR_W = %d bits on the QWEN38_27B wrapper and 14 on the committed 9B one." % w]
    for pin in ("hr_addr", "hw_addr"):
        L += ["set _p [get_bd_pins %s/%s]" % (P.CARD_CELL, pin),
              "set _w [expr {[get_property LEFT $_p] - [get_property RIGHT $_p] + 1}]",
              "if {$_w != %d} {" % w,
              "    error \"JCCARD_27B FAIL: %s/%s is $_w bits, not %d: this is not the QWEN38_27B card wrapper\""
              % (P.CARD_CELL, pin, w),
              "}",
              "puts \"JCCARD_27B %s/%s $_w bits\"" % (P.CARD_CELL, pin)]
    return L + [""]


def seam_27b_lines(P):
    return [
        "foreach {g want} {REGMAX %d HADDR_W %d} {" % (P.MODEL_REGMAX, P.MODEL_HADDR_W),
        "  set v [get_property CONFIG.$g [get_bd_cells %s]]" % P.SEAM_CELL,
        "  if {$v != $want} { error \"JCCARD_27B FAIL: CONFIG.$g of %s is $v, not $want\" }" % P.SEAM_CELL,
        "  puts \"JCCARD_27B CONFIG.HADDR_W/REGMAX readback $g = $v on %s\"" % P.SEAM_CELL,
        "}",
    ]


# ---- TP phase 1: the seam's program windows and CAPS bit 8 (2026-12-05) -------------------
# The TP program is 877 steps on die A and 837 on die B (gen_layer_program --tp-emu over 0:32 /
# 33:63, MEASURED by hw/jc/card/test_gen_jc_card.py's tp_ tests from build_plan), against the
# seam's default windows of REL_ENT 576 steps and DESC_WORDS 4608 (= 8 x 576) 64-bit words
# (rtl/fk33_seam.vhd): the card would refuse GO with EC_NSTEP.  Under JC_TP_LEVERS=1 the seam
# cell gets 1024 steps (DESC_WORDS 8192, one BRAM-friendly power of two above 877; STEP_W 11
# allows up to 2047; the d_raddr port is 16 bits) and CAP_TP 1, which a host reads at
# CAPS_FLAGS bit 8 to refuse a TP program on a card without TP and the reverse
# (server/pl_backend.c pl_open).  Emitted only under the lever: every other card is unchanged.
TP_SEAM_STEPS = 1024


def seam_tp_lines(P, env=None):
    if not tp_levers(env):
        return []
    want = (("DESC_WORDS", 8 * TP_SEAM_STEPS), ("REL_ENT", TP_SEAM_STEPS), ("CAP_TP", 1))
    # JC_TP_LINK=1 (TP phase 3): the same windows (phase 3 programs are 985 / 986 steps on dies
    # 0 / 1, MEASURED by build_plan, pinned in test_gen_jc_card.py) and CAPS_FLAGS bit 9 (CAP_TP3)
    if tp_link(env):
        want += (("CAP_TP3", 1),)
    L = ["",
         "# JC_TP_LEVERS=1: the seam's program windows hold the TP program (%d steps) and"
         % TP_SEAM_STEPS,
         "# CAPS_FLAGS bit 8 reports a TP card (gen_jc_card.py seam_tp_lines)."]
    if tp_link(env):
        L += ["# JC_TP_LINK=1: CAPS_FLAGS bit 9 reports a TP phase 3 card (CAP_TP3)."]
    L += ["set_property CONFIG.%s {%d} [get_bd_cells %s]" % (k, v, P.SEAM_CELL) for k, v in want]
    L += ["jcc_want %s %s %d" % (P.SEAM_CELL, k, v) for k, v in want]
    return L


def addr_lines(P):
    sp = "%s/%s" % (CTL_CELL, CTL_AXIL_INTF)
    L = [
        "",
        "# ---- address map ------------------------------------------------------------------",
        "# The ctl core's AXI-Lite space carries the FK33 BAR offsets the host code already",
        "# uses: engine control, activation writer, seam.  Named target space, because card/a",
        "# also reaches eng/s_axi (assigned its 256 bytes in the card section above) and an",
        "# unqualified assign_bd_address would try to give it 4K (BD 41-1075).",
    ]
    for off, seg in ((P.ENG_CTL_BASE, "%s/s_axi/reg0" % P.ENG_CELL),
                     (P.ENG_XW_BASE, "%s/s_axix/reg0" % P.ENG_CELL),
                     (P.SEAM_BASE, "%s/s_host/reg0" % TOK_CELL)):
        L.append("assign_bd_address -offset 0x%08X -range 4K -target_address_space "
                 "[get_bd_addr_spaces %s] [get_bd_addr_segs {%s}]" % (off, sp, seg))
    L.append("# the seam is behind the loop: the host's 0xE000 window is tok/s_host, which")
    L.append("# forwards to tok/m_seam -> %s/s_axi at 0 (plan 2026-11-04 Task 7)" % P.SEAM_CELL)
    L.append("assign_bd_address -offset 0x%08X -range 64K -target_address_space "
             "[get_bd_addr_spaces %s] [get_bd_addr_segs {%s/s_ctl/reg0}]" % (TOK_CTL_BASE, sp, TOK_CELL))
    L.append("assign_bd_address -offset 0x00000000 -range 4K -target_address_space "
             "[get_bd_addr_spaces %s/m_seam] [get_bd_addr_segs {%s/s_axi/reg0}]" % (TOK_CELL, P.SEAM_CELL))
    L.append(P._eng_hbm_addr_text().rstrip("\n"))
    L += [
        "# The loader (SAXI_00), jtag_hbm, the ctl read master and the loop's gather (SAXI_16",
        "# through hbm_sc): every one sees all 32 pseudo-channel segments at their absolute",
        "# addresses.",
        "foreach {sp sx} {%s/%s 00 jtag_hbm/Data 16 %s/%s 16 %s/m_hbm 16} {"
        % (LOADER_CELL, LOADER_INTF, CTL_CELL, CTL_MEM_INTF, TOK_CELL),
        "  for {set s 0} {$s < 32} {incr s} {",
        "    assign_bd_address -target_address_space [get_bd_addr_spaces $sp] \\",
        "      -offset [format 0x%X [expr {$s * 0x10000000}]] -range 256M \\",
        "      [get_bd_addr_segs [format \"hbm/SAXI_%s/HBM_MEM%02d\" $sx $s]]",
        "  }",
        "}",
        "# %s 4: engine control, activation writer, tok/s_host (the seam behind it), tok/s_ctl" % sp,
        "foreach {sp want} {%s/%s 32 jtag_hbm/Data 32 %s/%s 32 %s 4 %s/m_hbm 32 %s/m_seam 1} {"
        % (LOADER_CELL, LOADER_INTF, CTL_CELL, CTL_MEM_INTF, sp, TOK_CELL, TOK_CELL),
        "  set n [llength [get_bd_addr_segs -quiet -of_objects [get_bd_addr_spaces $sp]]]",
        "  if {$n != $want} { error \"JCCARD_ADDR FAIL: $sp maps $n segments, not $want\" }",
        "  puts \"JCCARD_ADDR $sp maps $n segments\"",
        "}",
    ]
    return L


def reset_polarity_lines(env=None):
    """JC_A_CLK_SPLIT: after validate_bd_design (in UNCONNECTED_PIN_CHECK), read back
    the propagated ext_reset_in polarity of both reset generators.  C_EXT_RESET_HIGH is
    BD-propagated (value_permission bd) and was measured 0 only for one/dout and
    xdma/axi_aresetn drivers; a 1 on core_reset would invert the engine's reset against
    the slaves'.  Refused unless both read 0."""
    if not a_split(env):
        return []
    return [
        "# THE RESET TREE'S POLARITY (a450 Task 9 fix round 1), read after validation:",
        "# core_reset/ext_reset_in is driven by aclk_reset/peripheral_aresetn (active low),",
        "# aclk_reset/ext_reset_in by one/dout.  Both must have propagated C_EXT_RESET_HIGH 0.",
        "foreach _rc {core_reset aclk_reset} {",
        "  set _erh [get_property CONFIG.C_EXT_RESET_HIGH [get_bd_cells $_rc]]",
        "  if {$_erh ne \"0\"} {",
        "    error \"JCCARD_RESET FAIL: $_rc CONFIG.C_EXT_RESET_HIGH is \\\"$_erh\\\", not 0: its ext_reset_in is not active low\"",
        "  }",
        "  puts \"JCCARD_RESET $_rc C_EXT_RESET_HIGH $_erh\"",
        "}",
    ]


def check_lines(P, env=None):
    L = [P.UNCONNECTED_PIN_CHECK.rstrip("\n")]
    L += reset_polarity_lines(env)
    L += c_cc_check_lines(env)
    L += [
        "set _nmr [llength [get_bd_cells -hierarchical -quiet -filter {VLNV =~ \"*:module_ref:*\"}]]",
        "if {$_nmr != %d} {" % n_module_refs(env),
        "  error \"JCCARD_BD FAIL: expected %d module_ref cells, found $_nmr (the unconnected-pin check would be vacuous)\""
        % n_module_refs(env),
        "}",
        "puts \"JCCARD_BD module_ref_cells=$_nmr\"",
        "save_bd_design",
        "puts \"JCCARD_BD_TCL_DONE\"",
    ]
    return L


def render_tcl(P, mhz, env=None):
    head = [
        "# hw/jc/card/jc_card_bd.tcl -- GENERATED by hw/jc/card/gen_jc_card.py.",
        "# DO NOT HAND-EDIT; edit the generator (or hw/fk33/gen_pcieep.py, whose card,",
        "# seam and engine sections are emitted here by import).",
    ]
    body = [
        "#",
        "# The Jungle Cat (VU35P, no PCIe) block design `%s` for the 27B inference card." % BD_NAME,
        "# Read gen_jc_card.py's docstring for the map.  clk_core = clk_wiz_0/clk_out3 at",
        "# %d MHz clocks the engine and every HBM AXI port; there is no XDMA, no PCIe and no"
        % mhz,
        "# AXI clock converter.  Sourced inside a project that already holds the VHDL (the",
        "# 27B fk33_card wrapper, the loader, the ctl core); the build is Task 9's.",
        "#",
        "# Every set_property on an IP CONFIG is READ BACK (JCCARD_CFG lines): Vivado",
        "# silently ignores a CONFIG name an IP does not have.",
    ]
    body += pkg_lines(env)
    body += [
        "",
        "create_bd_design %s" % BD_NAME,
        "",
        "proc jcc_want {cell key want} {",
        "  set got [get_property CONFIG.$key [get_bd_cells $cell]]",
        "  if {[string toupper $got] ne [string toupper $want]} {",
        "    error \"JCCARD_CFG FAIL $cell.$key is \\\"$got\\\", not \\\"$want\\\"\"",
        "  }",
        "  puts \"JCCARD_CFG $cell.$key = $got\"",
        "}",
    ]
    body += clock_lines(mhz, env)
    body += P._core_clk_sentinel().split("\n")
    body += hbm_lines(mhz, env)
    body += hbm_sr_lines(env)
    body += loader_lines(env)
    body += jtag_hbm_lines(env)
    body += ctl_lines()
    body += eng_lines(P, env)
    body += link_lines(env, mhz, P)
    seam = P._seam_block(one_clock=True)
    hook = "                    [get_bd_intf_pins %s/s_axi]" % P.SEAM_CELL
    if seam.count(hook) != 1:
        sys.exit("ABORT: gen_pcieep's seam block no longer connects axil2eng to %s/s_axi in the "
                 "shape gen_jc_card.py rewires (found %d)" % (P.SEAM_CELL, seam.count(hook)))
    body += seam.replace(hook, "                    [get_bd_intf_pins %s/s_host]" % TOK_CELL).split("\n")
    body += link_ctl_lines(P)
    body += seam_27b_lines(P)
    body += seam_tp_lines(P, env)
    body += card_lines(P, env)
    body += idle_pwr_addr(addr_lines(P), env)
    body += check_lines(P, env)
    body = idle_pwr_transform(body, P, mhz, env)
    body = tp_link_transform(body, P, env)
    return ("\n".join(head) + "\n" + stamp_block("#", env) + "\n".join(body) + "\n")


def render_xdc(env=None):
    src = open(LOADER_XDC).read()
    code = [l for l in src.splitlines() if l.strip() and not l.lstrip().startswith("#")]
    out = [
        "# hw/jc/card/jc_card.xdc -- GENERATED by hw/jc/card/gen_jc_card.py.",
        "# DO NOT HAND-EDIT; edit the generator.",
        "#",
        "# Pins and the board clock, every directive of hw/jc/loader/jc_loader.xdc copied in",
        "# order (the Jungle Cat pinout proven on silicon by the loader): sysclk on",
        "# BC26/BC27, the fan on G9 and LED_A..D.  The TCK, CDC and clk_core constraints are",
        "# NOT here; as for the loader they belong in the build's timing Tcl, applied to the",
        "# opened synthesized design where a query that matches nothing stops the build.",
        "",
    ] + code
    pp, pn = refclk_pins()
    code2 = [
        "",
        "# the Aurora core's nominal refclk (plan 2026-11-04 Task 7; Task 5 ruling): MGTREFCLK0 of",
        "# quad X0Y0, %s/%s, the only refclk the IP offers for lane X0Y0. UNDRIVEN on the" % (pp, pn),
        "# Jungle Cat board: with JC_LINK_REFCLK=gtg the ECO (hw/jc/link/eco_aurora_gtg.tcl) moves",
        "# the running QPLL to GTGREFCLK, and this pin only gives the IBUFDS_GTE4 a legal site.",
        "set_property PACKAGE_PIN %s [get_ports gt_refclk_clk_p]" % pp,
        "create_clock -name gt_refclk -period 6.400 [get_ports gt_refclk_clk_p]",
        "# the GTG MMCM (hw/jc/link/rtl/jc_gtg_clk.vhd, cell %s/inst/u_mmcm in the BD): IBERT G" % GTG_CELL,
        "# needed an explicit site and a dedicated route for the BUFG -> MMCM net (finding 3).",
        "# The BACKBONE property goes on the NET (IBERT G's form; on the pin it reads back on the",
        "# pin but not on the net, Task 5 eco_check). build_card.tcl reads both back.",
        "set_property LOC %s [get_cells -hier -filter {NAME =~ %s}]" % (GTG_MMCM_LOC, GTG_MMCM_PAT),
        "set_property CLOCK_DEDICATED_ROUTE BACKBONE "
        "[get_nets -of_objects [get_pins -hier -filter {NAME =~ %s/CLKIN1}]]" % GTG_MMCM_PAT,
    ]
    if tp_link(env):
        # JC_TP_LINK: four quads' refclk pins in place of the single core's (the MMCM lines stay)
        k = code2.index("set_property PACKAGE_PIN %s [get_ports gt_refclk_clk_p]" % pp)
        tpp = tp_refclk_pins()
        code2[k - 4:k + 2] = (
            ["# TP phase 3 (JC_TP_LINK): each quad's SupportLevel-1 core's nominal refclk, MGTREFCLK0 of",
             "# quad X0Y<q> (aurora_cfg.tcl JC_TP_REFCLK_PINS, MEASURED from Xilinx's BSDL). UNDRIVEN on",
             "# the board: the gtg ECO moves each quad's running QPLL to GTGREFCLK; these pins only give",
             "# the IBUFDS_GTE4s legal sites."]
            + sum((["set_property PACKAGE_PIN %s [get_ports gt_refclk%d_clk_p]" % (tpp[q][0], q),
                    "create_clock -name gt_refclk%d -period 6.400 [get_ports gt_refclk%d_clk_p]" % (q, q)]
                   for q in sorted(tpp)), []))
    out += code2
    if sysmon_on(env):
        out += [
            "",
            "# the fabric SYSMON readout (JC_SYSMON=1, 2026-12-03): each SYSMONE4 on its SLR's site",
            "# (MEASURED sites, hw/jc/census/jc_sysmon_probe.vhd), so DRP lane s is SLR s; build_card.tcl",
            "# refuses a census that is not exactly these two at these sites.",
        ] + ["set_property LOC %s [get_cells -hier -filter {NAME =~ %s && REF_NAME == SYSMONE4}]   ;# %s"
             % (site, sysmon_cell_pat(inst), what) for inst, site, what in SYSMON_SITES]
    return genstamp.append_end("\n".join(out) + "\n", stamp_block("#", env), "#")


def render_top(env=None):
    gtp = gt_top_ports(env)
    w = max(len(n) for n, _ in TOP_PORTS + [(p, d) for _, d, p, _ in CTL_JTAG]
            + [(n, d) for n, d, _ in gtp])

    def gt(indent):
        return [indent + "%-*s : %-3s %s" % (w, n, d, "std_logic_vector(0 downto 0)" if wd else "std_logic")
                for n, d, wd in gtp]
    L = [
        "-- hw/jc/card/jc_card_top.vhd -- GENERATED by hw/jc/card/gen_jc_card.py.",
        "-- DO NOT HAND-EDIT; edit the generator.",
    ]
    L2 = [
        "--",
        "-- The Jungle Cat 27B card's synthesis top: the block design `%s` (through the" % BD_NAME,
        "-- wrapper make_wrapper writes, instantiated as a COMPONENT so the wrapper's",
        "-- language does not matter) and the USER3 BSCANE2 wrapper %s (JTAG_CHAIN => 3)," % CTL_RX_ENTITY,
        "-- whose six signals enter the BD as the ctl_* ports.  The USER4 BSCANE2 is inside",
        "-- the BD, in jc_loader_top's jc_frame_rx, unchanged.  One of each chain.",
        "library ieee;",
        "use ieee.std_logic_1164.all;",
        "",
        "entity jc_card_top is",
        "  port(",
    ]
    ports = ["    %-*s : %-3s std_logic" % (w, n, d) for n, d in TOP_PORTS] + gt("    ")
    L2 += [p + (";" if i < len(ports) - 1 else "") for i, p in enumerate(ports)]
    L2 += ["  );", "end entity;", "", "architecture rtl of jc_card_top is",
           "  component %s_wrapper is" % BD_NAME, "    port("]
    cports = (["      %-*s : %-3s std_logic" % (w, n, d) for n, d in TOP_PORTS]
              + ["      %-*s : %-3s std_logic" % (w, p, d) for _, d, p, _ in CTL_JTAG]
              + gt("      "))
    L2 += [p + (";" if i < len(cports) - 1 else "") for i, p in enumerate(cports)]
    L2 += ["    );", "  end component;"]
    if CTL_JTAG:
        L2.append("  signal %s : std_logic;" % ", ".join(p for _, _, p, _ in CTL_JTAG))
    L2 += ["begin"]
    if CTL_JTAG and CTL_RX_ENTITY:
        maps = ["%s => %s" % (rx, p) for _, _, p, rx in CTL_JTAG]
        L2 += ["  u_%s : entity work.%s" % (CTL_RX_ENTITY, CTL_RX_ENTITY),
               "    port map(" + ",\n             ".join(maps) + ");", ""]
    bmaps = (["%s => %s" % (n, n) for n, _ in TOP_PORTS]
             + ["%s => %s" % (p, p) for _, _, p, _ in CTL_JTAG]
             + ["%s => %s" % (n, n) for n, _, _ in gtp])
    L2 += ["  u_bd : %s_wrapper" % BD_NAME,
           "    port map(" + ",\n             ".join(bmaps) + ");",
           "end architecture;"]
    return "\n".join(L) + "\n" + stamp_block("--", env) + "\n".join(L2) + "\n"


# ---- running ----------------------------------------------------------------------------
def check_b_split_topology(P, tcl, env=None):
    """STRAY-NEXTJOB's extension to the split B (JC_B_LEVERS=1; plan 2026-11-23-b-lanes-nwide
    R29, Task 16), on the emitted text, beside gen_pcieep.check_reset_topology.  The grant
    and C's converters now sit on aclk_a, so the rule the engine's reset obeys is stated
    for them: hbm/AXI_30_ARESET_N, AXI_31_ARESET_N and bcgrant/rstn on the engine ports'
    reset net; every converter's M-side reset on it and its S side on the card's domain;
    card/rst a proc_sys_reset output whose ext_reset_in is that net and nothing else feeds
    it; card/b_aclk and card/b_bclk from clk_wiz_a (whose lock is in lock_and).  A no-op
    with the levers off.  Exits on the first breach; returns the lines it checked."""
    if not b_levers(env):
        return []
    peers = P._bd_net_peers
    bad = []

    def one(pin):
        got = peers(tcl, pin)
        if len(got) != 1:
            bad.append("%s has %d drivers (%s)" % (pin, len(got), ", ".join(got) or "none"))
            return None
        return got[0]

    ref = one("hbm/AXI_%02d_ARESET_N" % P.ENG_PORT_MAP[0])
    want = [("hbm/AXI_%02d_ARESET_N" % p, ref) for p in P.CARD_SAXI]
    want.append(("%s/rstn" % P.GRANT_CELL, ref))
    for cc, _ in C_CC:
        want.append(("%s/m_axi_aresetn" % cc, ref))
        want.append(("%s/s_axi_aresetn" % cc, CORE_RSTN))
    want.append(("%s/b_aclk" % P.CARD_CELL, GACLK_A if idle_pwr(env) else ACLK_A))
    want.append(("%s/b_bclk" % P.CARD_CELL, GBCLK if idle_pwr(env) else BCLK))
    for pin, w in want:
        got = one(pin)
        if got is not None and w is not None and got != w:
            bad.append("%s is driven by %s, not %s" % (pin, got, w))
    rst = one("%s/rst" % P.CARD_CELL)
    if rst is not None:
        cell = rst.rsplit("/", 1)[0]
        if not rst.endswith("/peripheral_reset") or (
                "create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 %s" % cell) not in tcl:
            bad.append("%s/rst is driven by %s, not a proc_sys_reset's peripheral_reset"
                       % (P.CARD_CELL, rst))
        else:
            ext = peers(tcl, "%s/ext_reset_in" % cell)
            if ext != [ref]:
                bad.append("%s/ext_reset_in is driven by %s, not the HBM ports' reset %s: "
                           "card/rst is a SIBLING of the grant's and its ports' reset"
                           % (cell, ", ".join(ext) or "nothing", ref))
            for aux in ("aux_reset_in", "mb_debug_sys_rst"):
                if peers(tcl, "%s/%s" % (cell, aux)):
                    bad.append("%s/%s is driven: card/rst gains a reset the grant's ports lack"
                               % (cell, aux))
    if bad:
        sys.exit("ABORT: the split B's reset and clock topology re-opens STRAY-NEXTJOB "
                 "(plan 2026-11-23-b-lanes-nwide R29):\n  " + "\n  ".join(bad))
    print("JCCARD_BSPLIT_RESETGUARD bcgrant/rstn, AXI_30/31_ARESET_N and bc_cc* m-side on %s; "
          "card/rst descends from it; b_aclk on %s, b_bclk on %s" % (ref, ACLK_A, BCLK))
    return want


def card_is_jc(path=CARD_RTL, env=None):
    """(True, rows) if the card wrapper's GENSTAMP equals jc_card_env(env)."""
    rows = genstamp.read_inputs(path)
    got = {n: v for k, n, v in rows if k == "env"}
    return got == jc_card_env(env), got


def load_pcieep(mhz):
    """Import hw/fk33/gen_pcieep.py under the pinned environment."""
    want = pcieep_env(mhz, os.environ)
    for k, v in want.items():
        if v is None:
            os.environ.pop(k, None)
        else:
            os.environ[k] = v
    # FK33_A_LEVERS is not one of gen_pcieep's STAMP_ENV_NAMES (its own output does not
    # depend on it: the x group nets are wired either way), but gen_pcieep's
    # _refuse_card_levers_mismatch() (review M5, plan 2026-11-17-a-job-overhead) reads it
    # from the environment, at import time below, to tell a JC import apart from a plain
    # FK33 build.  Set it here, consistent with a_levers(), before that import runs.
    #
    # Final review I1: FK33_A_LEVERS=1 agreeing on BOTH sides is no longer enough by
    # itself -- gen_pcieep.py now also refuses it outright unless the private
    # _GEN_PCIEEP_JC_IMPORT marker is set, which is true ONLY of this one import site.
    # Set it in the same breath as FK33_A_LEVERS, and pop it right after the import
    # (success or failure) so it never leaks into any later subprocess gen_pcieep.py
    # call made with a copy of this environment.
    JC_IMPORT_MARKER = "_GEN_PCIEEP_JC_IMPORT"
    # plan 2026-11-23-b-lanes-nwide: FK33_B_LEVERS the same way (gen_pcieep refuses it
    # without the marker, and refuses a card stamp that disagrees with it).
    os.environ.pop(JC_IMPORT_MARKER, None)
    for name, on in (("FK33_A_LEVERS", a_levers()), ("FK33_B_LEVERS", b_levers()),
                     ("FK33_SWG_LEVERS", swg_levers()),
                     ("FK33_NORM_LEVERS", norm_levers()),
                     ("FK33_BW_LEVERS", bw_levers()), ("FK33_CW_LEVERS", cw_levers()),
                     ("FK33_BG_LEVERS", bg_levers()), ("FK33_TP_LEVERS", tp_levers()),
                     ("FK33_TP_LINK", tp_link()), ("FK33_C_LEVERS", c_levers()),
                     ("FK33_NFUSE_LEVERS", nfuse_levers()),
                     ("FK33_XDIRECT_LEVERS", xdirect_levers()),
                     ("FK33_APREF_LEVERS", apref_levers())):
        if on:
            os.environ[name] = "1"
            os.environ[JC_IMPORT_MARKER] = "1"
        else:
            os.environ.pop(name, None)
    saved = sys.argv
    sys.argv = [os.path.join(REPO, "hw", "fk33", "gen_pcieep.py")]
    sys.path.insert(0, os.path.join(REPO, "hw", "fk33"))
    try:
        import gen_pcieep as P
    finally:
        sys.path.pop(0)
        sys.argv = saved
        os.environ.pop(JC_IMPORT_MARKER, None)
    if set(P.STAMP_ENV_NAMES) != set(want):
        sys.exit("ABORT: gen_pcieep.py's inputs are now %s; gen_jc_card.py pins %s. "
                 "Pin the new one(s) in pcieep_env()." % (sorted(P.STAMP_ENV_NAMES), sorted(want)))
    refusal = P.card_lever_refusal(os.environ)
    if refusal:
        sys.exit(refusal)
    return P


def generate_in_place(outdir, pkg_outdir):
    mhz = clk_core_mhz()
    ok, got = card_is_jc()
    if not ok:
        sys.exit("ABORT: %s was generated with %s, not the Jungle Cat card's %s. "
                 "Regenerate it with gen_fk33_card.py under that environment, or run "
                 "without --in-place." % (os.path.relpath(CARD_RTL, REPO), got, jc_card_env()))
    P = load_pcieep(mhz)
    PKG_REL = pkg_rel()
    want_m, want_w = (model_name(), 14 if tp_levers() else 15)
    if P.MODEL_NAME != want_m or P.MODEL_HADDR_W != want_w:
        sys.exit("ABORT: gen_pcieep.py resolved model %s HADDR_W %d, not %s / %d"
                 % (P.MODEL_NAME, P.MODEL_HADDR_W, want_m, want_w))
    if os.path.relpath(P.MODEL_PKG_OUT, REPO) != PKG_REL:
        sys.exit("ABORT: gen_pcieep.py's 27B package is %s, the BD sources %s"
                 % (os.path.relpath(P.MODEL_PKG_OUT, REPO), PKG_REL))
    tcl = render_tcl(P, mhz)
    # gen_pcieep.py's own refusals, on THIS text.
    P.check_reset_topology(tcl)
    check_b_split_topology(P, tcl)
    P.check_seam_tieoff(tcl)
    outs = {OUT_TCL: tcl, OUT_XDC: render_xdc(), OUT_TOP: render_top()}
    for name, text in outs.items():
        with open(os.path.join(outdir, name), "w") as f:
            f.write(text)
        print("wrote %s (%d bytes)" % (os.path.join(outdir, name), len(text)))
    pkg = P.model_pkg_text()
    dst = os.path.join(pkg_outdir, os.path.basename(PKG_REL))
    with open(dst, "w") as f:
        f.write(pkg)
    print("wrote %s (%d bytes)" % (dst, len(pkg)))


def _scratch_dir(argv):
    if "--scratch" in argv:
        i = argv.index("--scratch")
        if i + 1 >= len(argv):
            sys.exit("gen_jc_card.py: --scratch needs a directory")
        return os.path.abspath(argv[i + 1])
    return os.path.join(os.path.expanduser("~"), "regress_scratch", "gen_jc_card")


ARCHIVE_PATHS = ["rtl", "tools", "hw/fk33", "hw/jc", "server", ":(glob)sim/*.py",
                 ":!hw/fk33/results", ":!hw/fk33/bit", ":!hw/jc/loader/results",
                 ":!hw/jc/pinfinder/results"]


def _populate(scratch, rev="HEAD"):
    """`git archive <rev>` of the paths the generators read, into `scratch`: the
    COMMITTED tree, never the working tree (another track's half-edited file must not
    reach a committed output).  sim/*.py because tools/gen_bd_wrapper.py (gen_fk33_card's
    library) imports sim/check_bd_ports.py.  Refuses to reuse a directory it did not make."""
    if os.path.exists(scratch):
        if not os.path.exists(os.path.join(scratch, SCRATCH_MARK)):
            sys.exit("ABORT: %s exists and is not a gen_jc_card scratch directory "
                     "(no %s); refusing to clear it." % (scratch, SCRATCH_MARK))
        shutil.rmtree(scratch)
    os.makedirs(scratch)
    open(os.path.join(scratch, SCRATCH_MARK), "w").write("gen_jc_card.py scratch\n")
    arc = subprocess.run(["git", "archive", "--format=tar", rev, "--"] + ARCHIVE_PATHS,
                         cwd=REPO, stdout=subprocess.PIPE, check=True)
    subprocess.run(["tar", "-x", "-C", scratch], input=arc.stdout, check=True)
    sha = subprocess.run(["git", "rev-parse", rev], cwd=REPO, stdout=subprocess.PIPE,
                         check=True).stdout.decode().strip()
    print("gen_jc_card: git archive %s (%s) extracted into %s" % (rev, sha[:12], scratch))


def generate_via_scratch(outdir, pkg_outdir, scratch):
    _populate(scratch)
    env = {k: v for k, v in os.environ.items() if not k.startswith("FK33_")}
    cenv = dict(env)
    cenv.update({k: v for k, v in jc_card_env(env).items() if v is not None})
    r = subprocess.run([sys.executable, "hw/fk33/gen_fk33_card.py"], cwd=scratch, env=cenv)
    if r.returncode != 0:
        sys.exit("ABORT: gen_fk33_card.py failed in %s (rc=%d)" % (scratch, r.returncode))
    me = os.path.join(scratch, os.path.relpath(os.path.abspath(__file__), REPO))
    r = subprocess.run([sys.executable, me, "--in-place", "--emit-to", outdir,
                        "--emit-pkg-to", pkg_outdir],
                       cwd=scratch, env=env)
    if r.returncode != 0:
        sys.exit("ABORT: gen_jc_card.py failed in %s (rc=%d)" % (scratch, r.returncode))


def main(argv):
    _refuse_conflicting_env(clk_core_mhz())
    PKG_REL = pkg_rel()
    def _dir_arg(flag, default):
        if flag not in argv:
            return default
        i = argv.index(flag)
        if i + 1 >= len(argv) or not os.path.isdir(argv[i + 1]):
            sys.exit("gen_jc_card.py: %s needs an existing directory" % flag)
        return os.path.abspath(argv[i + 1])
    outdir = _dir_arg("--emit-to", HERE)
    # The 27B package goes beside the emitted files under --emit-to, else to hw/fk33/gen.
    pkg_outdir = _dir_arg("--emit-pkg-to", outdir if "--emit-to" in argv
                          else os.path.join(REPO, os.path.dirname(PKG_REL)))
    if "--check" in argv:
        scratch = _scratch_dir(argv)
        chk = scratch + "_check_out"
        if os.path.exists(chk):
            if not os.path.exists(os.path.join(chk, SCRATCH_MARK)):
                sys.exit("ABORT: %s exists and is not ours" % chk)
            shutil.rmtree(chk)
        os.makedirs(chk)
        open(os.path.join(chk, SCRATCH_MARK), "w").write("gen_jc_card.py check\n")
        generate_via_scratch(chk, chk, scratch)
        stale = []
        for name, real in ((OUT_TCL, os.path.join(HERE, OUT_TCL)),
                           (OUT_XDC, os.path.join(HERE, OUT_XDC)),
                           (OUT_TOP, os.path.join(HERE, OUT_TOP)),
                           (os.path.basename(PKG_REL), os.path.join(REPO, PKG_REL))):
            a = open(real).read() if os.path.exists(real) else None
            b = open(os.path.join(chk, name)).read()
            print("JCCARD_CHECK: %s %s" % ("OK" if a == b else "STALE", name))
            if a != b:
                stale.append(name)
        if stale:
            sys.exit("JCCARD_CHECK: STALE %s" % ", ".join(stale))
        print("JCCARD_CHECK: PASS")
        return
    if "--in-place" in argv or card_is_jc()[0]:
        generate_in_place(outdir, pkg_outdir)
    else:
        generate_via_scratch(outdir, pkg_outdir, _scratch_dir(argv))


if __name__ == "__main__":
    main(sys.argv[1:])
