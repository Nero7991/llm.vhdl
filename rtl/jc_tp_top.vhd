-- rtl/jc_tp_top.vhd -- the Jungle Cat card's TP phase 3 link cell (plan
-- docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 7; rulings in tp1-ledger.md): the block
-- design module reference `tpl` between the card (fk33_card's llama_top face under TP_LINK) and the
-- eight Aurora 64B66B cores on GT channels 0, 2, .., 14.  It holds:
--   * rtl/tp_card_link.vhd (one tp_link in aclk = clk_core, the lane FIFOs, the role mux, the lane
--     masks, the gearbox, the RX copy engine, dn_coinc, the counter page, SOAK);
--   * the host registers that configure it (an AXI4-Lite slave `s_ctl`, 4 KB, at the host's
--     0x30000; map below), written before START (plan D4);
--   * the cores' reset_pb / pma_init, synchronised into init_clk (as rtl/jc_tok_top.vhd does for the
--     single PP core): held while the GTG MMCM is unlocked, by the host bits, and per core by
--     tp_card_link's per-core resets (cfg_core_rst, phase 2d's control).
-- Hand-maintained.  The per-core port blocks are repetitive on purpose: the block designer infers
-- one AXIS interface per `m_axis_tx<k>_*` / `s_axis_rx<k>_*` group and needs whole pins to connect
-- (no vector slices across a BD net).
--
-- CLOCKS (MEASURED 2026-12-05 by Aurora IP generation, tp1-ledger ninth agent): a single-lane
-- TX/RX_Simplex core has ONE user clock (its clock module on TXOUTCLK) for both sides, and the two
-- cores of a quad share the SupportLevel-1 core's clock.  So aur<k>_user_clk of cores 2q and 2q+1
-- is the same net in the BD; tp_card_link still has one FIFO per core side.
--
-- HOST REGISTERS (byte offsets in s_ctl; 32-bit; RO reads ignore writes; unmapped reads 0):
--   0x000 ID        RO  x"54503304" ("TP", 3, version 4: the RX down histogram's edges are
--                       50, 250, 500, 750, 1000, 1800, 2600 us, 2026-12-10; version 3 had the
--                       1 us .. 100 ms edges and added the LINK DIAG counters on the counter
--                       page, rtl/tp_card_link.vhd words 88..95, 152, 153 and TX lane field 6,
--                       2026-12-09; version 2 was jccard_tp3h, the RX diagnostics on the counter
--                       page and the GT registers below; version 1 was jccard_tp3g)
--   0x004 GEN       RO  N_TX | N_RX << 4 | NCORE << 8 | CLK_MHZ << 16
--   0x008 CTRL      RW  bit 0 START (write 1: one aclk pulse, reads 0), bit 1 SOAK, bit 2 LINK_RST
--                       (every core's reset_pb), bit 3 PMA_INIT (every core's pma_init)
--   0x00C ROLE      RW  bit 0: 0 = die A (TX 0,2,4,6 / RX 12,14,8,10), 1 = die B
--   0x010 EPOCH     RW  7:0, differs per run
--   0x014 TX_EN     RW  N_TX-1:0 lane mask (reset all ones)
--   0x018 RX_EN     RW  N_RX-1:0 lane mask (reset all ones)
--   0x01C CORE_RST  RW  NCORE-1:0 per-core reset (reset 0)
--   0x020 T_HB      RW  heartbeat interval, aclk cycles (reset 2 us)
--   0x024 T_RTO     RW  resend timeout, aclk cycles (reset 20 us, plan D3)
--   0x028 T_FATAL   RW  fatal timeout, aclk cycles (reset 100 ms)
--   0x02C SOAK_N    RW  16:0 soak messages
--   0x030 ROW_BASE  RW  the die's first LM head row (llama_top tpl_row_base: 0 on die 0, 120,960 on
--                       die 1 for the 27B split, tp1-ledger fifth agent); reset 0
--   0x034 STATUS    RO  bit 0 running, 1 ready, 2 fatal, 3 peer_abort, 4 proto_err, 5 ord_err,
--                       6 wrap_err, 7 soak_done, 8 diverge (llama_top D5), 9 err_tp, 10 gtg_locked
--                       (the MMCM LOCKED level through a two-register synchroniser in aclk, s_lck;
--                       read as gtg_locked_s)
--   0x038 DIV_KEY   RO  the XID key of the first divergence
--   0x03C CP_ADDR   RW  7:0, tp_card_link's counter page address
--   0x040 CP_DATA   RO  the counter page word at CP_ADDR (tp_card_link's map)
--   0x044 LINK      RO  7:0 tx_up per core, 15:8 rx_up per core, 23:16 core_rst_o.  tx_up / rx_up are
--                       tp_card_link's SYNCHRONISED copies (its st_tx_up / st_rx_up: registered in
--                       the core's user clock, then two aclk registers), never the raw core outputs
--                       (aur_txup / aur_rxup here):
--                       jccard_tp3d (2026-12-06) refused the raw ones sampled straight into rdata.
--   0x048 TXPOL     RW  NCORE-1:0 TX polarity per core: bit k is core k's gt_txpolarity (GT channel
--                       2k), through a two-register synchroniser in that core's user clock.  Reset 0:
--                       the MEASURED lane map (docs/debugging/2026-12-04_jc-lane-map-after-cap-rework.md)
--                       runs all eight lanes clean at polarity 0 on both dies, so one image serves
--                       both roles; the register lets the host invert a lane without a rebuild.
--                       aurora_cfg.tcl's JC_TP_CORES txpol column must read 0 (the BD refuses else).
--   0x080 GT0       RW  core 0's GT analog settings (jccard_tp3h; one register per core, core k at
--   0x084 GT1       RW  0x080 + 4k): 4:0 TXDIFFCTRL, 12:8 TXPRECURSOR, 20:16 TXPOSTCURSOR, 24 RXLPMEN
--   0x088 GT2       RW  (1 = LPM, 0 = DFE).  Reset = the values hw/jc/link/aurora_ties.py ties on
--   0x08C GT3       RW  jccard_tp3g (TXDIFFCTRL 11000, cursors 0, RXLPMEN 0: GT_RST below; the BD
--   0x090 GT4       RW  generator refuses a mismatch), so power-up equals jccard_tp3g.  Each core's
--   0x094 GT5       RW  value reaches its gt_txdiffctrl / gt_txprecursor / gt_txpostcursor /
--   0x098 GT6       RW  gt_rxlpmen through a two-register synchroniser in that core's user clock
--   0x09C GT7       RW  (gana); the TX settings act at once, an RXLPMEN change needs the RX PMA
--                       re-initialised: write it, then CTRL PMA_INIT and relink (jc_tp3.py relink --all).
--                       A multi-bit change can show a mixed value for one user clock cycle.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity jc_tp_top is
  generic(
    CLK_MHZ     : positive := 200;         -- aclk = clk_core in MHz (tp_link's CYC_PER_US)
    GADDR_W     : positive := 11;          -- llama_top's tp_tx_gaddr width (VN_W - clog2(LANES))
    EXP_W       : positive := 16;          -- llama_top's EXP_W
    TPNG        : positive := 640;         -- 128-bit groups per message (hidden / 8)
    CHUNK_BEATS : positive := 256;
    N_EXCH      : positive := 128;         -- data exchanges per token (2 x blocks)
    LFIFO_DEPTH : positive := 64);
  port(
    aclk          : in  std_logic;
    arst          : in  std_logic;
    init_clk      : in  std_logic;
    gtg_locked    : in  std_logic;
    -- the host registers
    s_ctl_awaddr  : in  std_logic_vector(11 downto 0);
    s_ctl_awvalid : in  std_logic;
    s_ctl_awready : out std_logic;
    s_ctl_wdata   : in  std_logic_vector(31 downto 0);
    s_ctl_wstrb   : in  std_logic_vector(3 downto 0);
    s_ctl_wvalid  : in  std_logic;
    s_ctl_wready  : out std_logic;
    s_ctl_bresp   : out std_logic_vector(1 downto 0);
    s_ctl_bvalid  : out std_logic;
    s_ctl_bready  : in  std_logic;
    s_ctl_araddr  : in  std_logic_vector(11 downto 0);
    s_ctl_arvalid : in  std_logic;
    s_ctl_arready : out std_logic;
    s_ctl_rdata   : out std_logic_vector(31 downto 0);
    s_ctl_rresp   : out std_logic_vector(1 downto 0);
    s_ctl_rvalid  : out std_logic;
    s_ctl_rready  : in  std_logic;
    -- the card's face (llama_top's TX tap, err_tp and TP_LINK ports, through fk33_card)
    tp_tx_we        : in  std_logic;
    tp_tx_slot      : in  std_logic;
    tp_tx_gaddr     : in  std_logic_vector(GADDR_W-1 downto 0);
    tp_tx_be        : in  std_logic_vector(7 downto 0);
    tp_tx_data      : in  std_logic_vector(127 downto 0);
    tp_tx_done      : in  std_logic;
    tp_tx_exp       : in  std_logic_vector(EXP_W-1 downto 0);
    err_tp          : in  std_logic;
    tpl_rxm_we      : out std_logic;
    tpl_rxm_wa      : out std_logic_vector(15 downto 0);
    tpl_rxm_wd      : out std_logic_vector(127 downto 0);
    tpl_rx_set      : out std_logic_vector(1 downto 0);
    tpl_rx_set_exp  : out std_logic_vector(31 downto 0);
    tpl_rx_set_rcrc : out std_logic_vector(31 downto 0);
    tpl_rx_free     : in  std_logic_vector(1 downto 0);
    tpl_rx_arm      : in  std_logic;
    tpl_rx_arm_slot : in  std_logic;
    tpl_rx_arm_key  : in  std_logic_vector(31 downto 0);
    tpl_rx_arm_rdy  : out std_logic;
    tpl_tx_free     : out std_logic_vector(1 downto 0);
    tpl_tx_key      : in  std_logic_vector(31 downto 0);
    tpl_tx_rcrc     : in  std_logic_vector(31 downto 0);
    tpl_ax_send     : in  std_logic;
    tpl_ax_key      : in  std_logic_vector(31 downto 0);
    tpl_ax_val      : in  std_logic_vector(31 downto 0);
    tpl_ax_idx      : in  std_logic_vector(31 downto 0);
    tpl_ax_exp      : in  std_logic_vector(15 downto 0);
    tpl_ax_rx_valid : out std_logic;
    tpl_ax_rx_key   : out std_logic_vector(31 downto 0);
    tpl_ax_rx_val   : out std_logic_vector(31 downto 0);
    tpl_ax_rx_idx   : out std_logic_vector(31 downto 0);
    tpl_ax_rx_exp   : out std_logic_vector(15 downto 0);
    tpl_row_base    : out std_logic_vector(31 downto 0);
    tpl_fatal       : out std_logic;
    tpl_diverge     : in  std_logic;
    tpl_div_key     : in  std_logic_vector(31 downto 0);
    -- the eight Aurora cores
    -- core 0 (GT channel 0, quad 0)
    aur0_user_clk     : in  std_logic;
    m_axis_tx0_tdata  : out std_logic_vector(63 downto 0);
    m_axis_tx0_tkeep  : out std_logic_vector(7 downto 0);
    m_axis_tx0_tlast  : out std_logic;
    m_axis_tx0_tvalid : out std_logic;
    m_axis_tx0_tready : in  std_logic;
    s_axis_rx0_tdata  : in  std_logic_vector(63 downto 0);
    s_axis_rx0_tkeep  : in  std_logic_vector(7 downto 0);
    s_axis_rx0_tlast  : in  std_logic;
    s_axis_rx0_tvalid : in  std_logic;
    aur0_tx_up        : in  std_logic;
    aur0_rx_up        : in  std_logic;
    aur0_reset_pb     : out std_logic;
    aur0_txpol        : out std_logic;
    -- core 1 (GT channel 2, quad 0)
    aur1_user_clk     : in  std_logic;
    m_axis_tx1_tdata  : out std_logic_vector(63 downto 0);
    m_axis_tx1_tkeep  : out std_logic_vector(7 downto 0);
    m_axis_tx1_tlast  : out std_logic;
    m_axis_tx1_tvalid : out std_logic;
    m_axis_tx1_tready : in  std_logic;
    s_axis_rx1_tdata  : in  std_logic_vector(63 downto 0);
    s_axis_rx1_tkeep  : in  std_logic_vector(7 downto 0);
    s_axis_rx1_tlast  : in  std_logic;
    s_axis_rx1_tvalid : in  std_logic;
    aur1_tx_up        : in  std_logic;
    aur1_rx_up        : in  std_logic;
    aur1_reset_pb     : out std_logic;
    aur1_txpol        : out std_logic;
    -- core 2 (GT channel 4, quad 1)
    aur2_user_clk     : in  std_logic;
    m_axis_tx2_tdata  : out std_logic_vector(63 downto 0);
    m_axis_tx2_tkeep  : out std_logic_vector(7 downto 0);
    m_axis_tx2_tlast  : out std_logic;
    m_axis_tx2_tvalid : out std_logic;
    m_axis_tx2_tready : in  std_logic;
    s_axis_rx2_tdata  : in  std_logic_vector(63 downto 0);
    s_axis_rx2_tkeep  : in  std_logic_vector(7 downto 0);
    s_axis_rx2_tlast  : in  std_logic;
    s_axis_rx2_tvalid : in  std_logic;
    aur2_tx_up        : in  std_logic;
    aur2_rx_up        : in  std_logic;
    aur2_reset_pb     : out std_logic;
    aur2_txpol        : out std_logic;
    -- core 3 (GT channel 6, quad 1)
    aur3_user_clk     : in  std_logic;
    m_axis_tx3_tdata  : out std_logic_vector(63 downto 0);
    m_axis_tx3_tkeep  : out std_logic_vector(7 downto 0);
    m_axis_tx3_tlast  : out std_logic;
    m_axis_tx3_tvalid : out std_logic;
    m_axis_tx3_tready : in  std_logic;
    s_axis_rx3_tdata  : in  std_logic_vector(63 downto 0);
    s_axis_rx3_tkeep  : in  std_logic_vector(7 downto 0);
    s_axis_rx3_tlast  : in  std_logic;
    s_axis_rx3_tvalid : in  std_logic;
    aur3_tx_up        : in  std_logic;
    aur3_rx_up        : in  std_logic;
    aur3_reset_pb     : out std_logic;
    aur3_txpol        : out std_logic;
    -- core 4 (GT channel 8, quad 2)
    aur4_user_clk     : in  std_logic;
    m_axis_tx4_tdata  : out std_logic_vector(63 downto 0);
    m_axis_tx4_tkeep  : out std_logic_vector(7 downto 0);
    m_axis_tx4_tlast  : out std_logic;
    m_axis_tx4_tvalid : out std_logic;
    m_axis_tx4_tready : in  std_logic;
    s_axis_rx4_tdata  : in  std_logic_vector(63 downto 0);
    s_axis_rx4_tkeep  : in  std_logic_vector(7 downto 0);
    s_axis_rx4_tlast  : in  std_logic;
    s_axis_rx4_tvalid : in  std_logic;
    aur4_tx_up        : in  std_logic;
    aur4_rx_up        : in  std_logic;
    aur4_reset_pb     : out std_logic;
    aur4_txpol        : out std_logic;
    -- core 5 (GT channel 10, quad 2)
    aur5_user_clk     : in  std_logic;
    m_axis_tx5_tdata  : out std_logic_vector(63 downto 0);
    m_axis_tx5_tkeep  : out std_logic_vector(7 downto 0);
    m_axis_tx5_tlast  : out std_logic;
    m_axis_tx5_tvalid : out std_logic;
    m_axis_tx5_tready : in  std_logic;
    s_axis_rx5_tdata  : in  std_logic_vector(63 downto 0);
    s_axis_rx5_tkeep  : in  std_logic_vector(7 downto 0);
    s_axis_rx5_tlast  : in  std_logic;
    s_axis_rx5_tvalid : in  std_logic;
    aur5_tx_up        : in  std_logic;
    aur5_rx_up        : in  std_logic;
    aur5_reset_pb     : out std_logic;
    aur5_txpol        : out std_logic;
    -- core 6 (GT channel 12, quad 3)
    aur6_user_clk     : in  std_logic;
    m_axis_tx6_tdata  : out std_logic_vector(63 downto 0);
    m_axis_tx6_tkeep  : out std_logic_vector(7 downto 0);
    m_axis_tx6_tlast  : out std_logic;
    m_axis_tx6_tvalid : out std_logic;
    m_axis_tx6_tready : in  std_logic;
    s_axis_rx6_tdata  : in  std_logic_vector(63 downto 0);
    s_axis_rx6_tkeep  : in  std_logic_vector(7 downto 0);
    s_axis_rx6_tlast  : in  std_logic;
    s_axis_rx6_tvalid : in  std_logic;
    aur6_tx_up        : in  std_logic;
    aur6_rx_up        : in  std_logic;
    aur6_reset_pb     : out std_logic;
    aur6_txpol        : out std_logic;
    -- core 7 (GT channel 14, quad 3)
    aur7_user_clk     : in  std_logic;
    m_axis_tx7_tdata  : out std_logic_vector(63 downto 0);
    m_axis_tx7_tkeep  : out std_logic_vector(7 downto 0);
    m_axis_tx7_tlast  : out std_logic;
    m_axis_tx7_tvalid : out std_logic;
    m_axis_tx7_tready : in  std_logic;
    s_axis_rx7_tdata  : in  std_logic_vector(63 downto 0);
    s_axis_rx7_tkeep  : in  std_logic_vector(7 downto 0);
    s_axis_rx7_tlast  : in  std_logic;
    s_axis_rx7_tvalid : in  std_logic;
    aur7_tx_up        : in  std_logic;
    aur7_rx_up        : in  std_logic;
    aur7_reset_pb     : out std_logic;
    aur7_txpol        : out std_logic;
    aur_pma_init      : out std_logic;
    -- RX diagnostics (jccard_tp3h; rtl/tp_card_link.vhd header): each core's rx_hard_err,
    -- rx_soft_err, rx_lane_up (its user clock) and gt_rxbufstatus (the GT's RX clock); each quad's
    -- QPLL lock (gt_qplllock of the quad's SupportLevel-1 core, no clock).  Defaults are quiet.
    aur0_rx_herr  : in std_logic := '0';  aur0_rx_serr : in std_logic := '0';  aur0_rx_lup : in std_logic := '0';
    aur1_rx_herr  : in std_logic := '0';  aur1_rx_serr : in std_logic := '0';  aur1_rx_lup : in std_logic := '0';
    aur2_rx_herr  : in std_logic := '0';  aur2_rx_serr : in std_logic := '0';  aur2_rx_lup : in std_logic := '0';
    aur3_rx_herr  : in std_logic := '0';  aur3_rx_serr : in std_logic := '0';  aur3_rx_lup : in std_logic := '0';
    aur4_rx_herr  : in std_logic := '0';  aur4_rx_serr : in std_logic := '0';  aur4_rx_lup : in std_logic := '0';
    aur5_rx_herr  : in std_logic := '0';  aur5_rx_serr : in std_logic := '0';  aur5_rx_lup : in std_logic := '0';
    aur6_rx_herr  : in std_logic := '0';  aur6_rx_serr : in std_logic := '0';  aur6_rx_lup : in std_logic := '0';
    aur7_rx_herr  : in std_logic := '0';  aur7_rx_serr : in std_logic := '0';  aur7_rx_lup : in std_logic := '0';
    aur0_rxbufst  : in std_logic_vector(2 downto 0) := "000";
    aur1_rxbufst  : in std_logic_vector(2 downto 0) := "000";
    aur2_rxbufst  : in std_logic_vector(2 downto 0) := "000";
    aur3_rxbufst  : in std_logic_vector(2 downto 0) := "000";
    aur4_rxbufst  : in std_logic_vector(2 downto 0) := "000";
    aur5_rxbufst  : in std_logic_vector(2 downto 0) := "000";
    aur6_rxbufst  : in std_logic_vector(2 downto 0) := "000";
    aur7_rxbufst  : in std_logic_vector(2 downto 0) := "000";
    qpll0_lock    : in std_logic := '1';
    qpll1_lock    : in std_logic := '1';
    qpll2_lock    : in std_logic := '1';
    qpll3_lock    : in std_logic := '1';
    -- GT analog settings (GT0..GT7 above), each in its core's user clock
    aur0_txdiff : out std_logic_vector(4 downto 0); aur0_txpre : out std_logic_vector(4 downto 0);
    aur0_txpost : out std_logic_vector(4 downto 0); aur0_rxlpmen : out std_logic;
    aur1_txdiff : out std_logic_vector(4 downto 0); aur1_txpre : out std_logic_vector(4 downto 0);
    aur1_txpost : out std_logic_vector(4 downto 0); aur1_rxlpmen : out std_logic;
    aur2_txdiff : out std_logic_vector(4 downto 0); aur2_txpre : out std_logic_vector(4 downto 0);
    aur2_txpost : out std_logic_vector(4 downto 0); aur2_rxlpmen : out std_logic;
    aur3_txdiff : out std_logic_vector(4 downto 0); aur3_txpre : out std_logic_vector(4 downto 0);
    aur3_txpost : out std_logic_vector(4 downto 0); aur3_rxlpmen : out std_logic;
    aur4_txdiff : out std_logic_vector(4 downto 0); aur4_txpre : out std_logic_vector(4 downto 0);
    aur4_txpost : out std_logic_vector(4 downto 0); aur4_rxlpmen : out std_logic;
    aur5_txdiff : out std_logic_vector(4 downto 0); aur5_txpre : out std_logic_vector(4 downto 0);
    aur5_txpost : out std_logic_vector(4 downto 0); aur5_rxlpmen : out std_logic;
    aur6_txdiff : out std_logic_vector(4 downto 0); aur6_txpre : out std_logic_vector(4 downto 0);
    aur6_txpost : out std_logic_vector(4 downto 0); aur6_rxlpmen : out std_logic;
    aur7_txdiff : out std_logic_vector(4 downto 0); aur7_txpre : out std_logic_vector(4 downto 0);
    aur7_txpost : out std_logic_vector(4 downto 0); aur7_rxlpmen : out std_logic);
end entity;

architecture rtl of jc_tp_top is
  constant NCORE : positive := 8;
  constant N_TX  : positive := 4;
  constant N_RX  : positive := 4;
  attribute X_INTERFACE_INFO : string;
  attribute X_INTERFACE_PARAMETER : string;
  attribute X_INTERFACE_INFO of aclk : signal is "xilinx.com:signal:clock:1.0 aclk CLK";
  attribute X_INTERFACE_PARAMETER of aclk : signal is "ASSOCIATED_BUSIF s_ctl, ASSOCIATED_RESET arst";
  attribute X_INTERFACE_INFO of init_clk : signal is "xilinx.com:signal:clock:1.0 init_clk CLK";
  attribute X_INTERFACE_INFO of arst : signal is "xilinx.com:signal:reset:1.0 arst RST";
  attribute X_INTERFACE_PARAMETER of arst : signal is "POLARITY ACTIVE_HIGH";
  attribute X_INTERFACE_INFO of aur0_user_clk : signal is "xilinx.com:signal:clock:1.0 aur0_user_clk CLK";
  attribute X_INTERFACE_PARAMETER of aur0_user_clk : signal is "ASSOCIATED_BUSIF m_axis_tx0:s_axis_rx0";
  attribute X_INTERFACE_INFO of aur1_user_clk : signal is "xilinx.com:signal:clock:1.0 aur1_user_clk CLK";
  attribute X_INTERFACE_PARAMETER of aur1_user_clk : signal is "ASSOCIATED_BUSIF m_axis_tx1:s_axis_rx1";
  attribute X_INTERFACE_INFO of aur2_user_clk : signal is "xilinx.com:signal:clock:1.0 aur2_user_clk CLK";
  attribute X_INTERFACE_PARAMETER of aur2_user_clk : signal is "ASSOCIATED_BUSIF m_axis_tx2:s_axis_rx2";
  attribute X_INTERFACE_INFO of aur3_user_clk : signal is "xilinx.com:signal:clock:1.0 aur3_user_clk CLK";
  attribute X_INTERFACE_PARAMETER of aur3_user_clk : signal is "ASSOCIATED_BUSIF m_axis_tx3:s_axis_rx3";
  attribute X_INTERFACE_INFO of aur4_user_clk : signal is "xilinx.com:signal:clock:1.0 aur4_user_clk CLK";
  attribute X_INTERFACE_PARAMETER of aur4_user_clk : signal is "ASSOCIATED_BUSIF m_axis_tx4:s_axis_rx4";
  attribute X_INTERFACE_INFO of aur5_user_clk : signal is "xilinx.com:signal:clock:1.0 aur5_user_clk CLK";
  attribute X_INTERFACE_PARAMETER of aur5_user_clk : signal is "ASSOCIATED_BUSIF m_axis_tx5:s_axis_rx5";
  attribute X_INTERFACE_INFO of aur6_user_clk : signal is "xilinx.com:signal:clock:1.0 aur6_user_clk CLK";
  attribute X_INTERFACE_PARAMETER of aur6_user_clk : signal is "ASSOCIATED_BUSIF m_axis_tx6:s_axis_rx6";
  attribute X_INTERFACE_INFO of aur7_user_clk : signal is "xilinx.com:signal:clock:1.0 aur7_user_clk CLK";
  attribute X_INTERFACE_PARAMETER of aur7_user_clk : signal is "ASSOCIATED_BUSIF m_axis_tx7:s_axis_rx7";

  constant ID_V : std_logic_vector(31 downto 0) := x"54503304";
  -- the GT analog settings' reset values: hw/jc/link/aurora_ties.py's ties on jccard_tp3g
  -- (hw/jc/card/gen_jc_card.py tp_gt_reset_check refuses a mismatch)
  constant TXDIFF_RST  : std_logic_vector(4 downto 0) := "11000";
  constant TXPRE_RST   : std_logic_vector(4 downto 0) := "00000";
  constant TXPOST_RST  : std_logic_vector(4 downto 0) := "00000";
  constant RXLPMEN_RST : std_logic := '0';
  -- packed per core, 15 RXLPMEN, 14:10 TXPOSTCURSOR, 9:5 TXPRECURSOR, 4:0 TXDIFFCTRL
  constant GT_RST : std_logic_vector(15 downto 0) := RXLPMEN_RST & TXPOST_RST & TXPRE_RST & TXDIFF_RST;
  type gt_arr is array (0 to 7) of std_logic_vector(15 downto 0);
  -- the host register's layout (4:0, 12:8, 20:16, 24) to and from the packed form
  function gt_pack(d : std_logic_vector(31 downto 0)) return std_logic_vector is
  begin
    return d(24) & d(20 downto 16) & d(12 downto 8) & d(4 downto 0);
  end function;
  function gt_unpack(g : std_logic_vector(15 downto 0)) return std_logic_vector is
    variable d : std_logic_vector(31 downto 0) := (others => '0');
  begin
    d(4 downto 0) := g(4 downto 0); d(12 downto 8) := g(9 downto 5);
    d(20 downto 16) := g(14 downto 10); d(24) := g(15);
    return d;
  end function;

  signal aur_clk   : std_logic_vector(NCORE-1 downto 0);
  signal tx_tdata  : std_logic_vector(NCORE*64-1 downto 0);
  signal tx_tlast, tx_tvalid, tx_tready : std_logic_vector(NCORE-1 downto 0);
  signal rx_tdata  : std_logic_vector(NCORE*64-1 downto 0);
  signal rx_tlast, rx_tvalid : std_logic_vector(NCORE-1 downto 0);
  signal core_rst_o : std_logic_vector(NCORE-1 downto 0);
  -- the cores' channel_up as they arrive (aur_txup / aur_rxup, each core's user clock) and as LINK
  -- reads them (tx_up / rx_up: tp_card_link's synchronised copies, aclk)
  signal aur_txup, aur_rxup, tx_up, rx_up : std_logic_vector(NCORE-1 downto 0);

  -- registers
  signal r_start, r_soak, r_lrst, r_pma, r_role : std_logic := '0';
  signal r_epoch   : std_logic_vector(7 downto 0) := (others => '0');
  signal r_tx_en   : std_logic_vector(N_TX-1 downto 0) := (others => '1');
  signal r_rx_en   : std_logic_vector(N_RX-1 downto 0) := (others => '1');
  signal r_core_rst : std_logic_vector(NCORE-1 downto 0) := (others => '0');
  signal r_t_hb    : unsigned(31 downto 0) := to_unsigned(2 * CLK_MHZ, 32);
  signal r_t_rto   : unsigned(31 downto 0) := to_unsigned(20 * CLK_MHZ, 32);
  signal r_t_fatal : unsigned(31 downto 0) := to_unsigned(100000 * CLK_MHZ, 32);
  signal r_soak_n  : unsigned(16 downto 0) := (others => '0');
  signal r_row_base : std_logic_vector(31 downto 0) := (others => '0');
  signal r_cp_addr : unsigned(7 downto 0) := (others => '0');
  signal r_txpol   : std_logic_vector(NCORE-1 downto 0) := (others => '0');
  signal txpol_u   : std_logic_vector(NCORE-1 downto 0);
  signal r_ana     : gt_arr := (others => GT_RST);
  signal ana_u     : gt_arr;
  signal d_herr, d_serr, d_lup, d_rbuf : std_logic_vector(NCORE-1 downto 0);
  signal d_qlck    : std_logic_vector(3 downto 0);
  signal cp_data   : std_logic_vector(31 downto 0);

  signal running, ready, fatal, peer_abort, proto_err, ord_err, wrap_err, soak_done : std_logic;
  signal tap_ga16 : unsigned(15 downto 0);
  signal tap_e32  : std_logic_vector(31 downto 0);
  signal rxm_wa_u : unsigned(15 downto 0);
  signal ax_rx_key_u : unsigned(31 downto 0);
  signal argx_acked : std_logic;

  -- AXI-Lite
  signal aw_ok, w_ok, bvalid, rvalid : std_logic := '0';
  signal aw_a : std_logic_vector(11 downto 0) := (others => '0');
  signal w_d  : std_logic_vector(31 downto 0) := (others => '0');
  signal w_s  : std_logic_vector(3 downto 0) := (others => '0');
  signal rdata : std_logic_vector(31 downto 0) := (others => '0');

  -- the cores' resets in init_clk.  Each synchroniser's first stage takes ONE register of one
  -- domain (jccard_tp3f report_cdc CDC-10, 2026-12-06: the old a_rpb/a_pma ORed aclk registers
  -- with the unclocked gtg_locked in front of i_rpb1/i_pma1).  a_rpb is registered in aclk,
  -- gtg_locked has its own synchroniser i_lck (as rtl/jc_tok_top.vhd), and the OR is after.
  signal a_rpb : std_logic_vector(NCORE-1 downto 0) := (others => '1');
  signal i_rpb, i_rpb1 : std_logic_vector(NCORE-1 downto 0) := (others => '1');
  signal i_pma, i_pma1 : std_logic := '1';
  signal i_lck, i_lck1 : std_logic := '0';          -- gtg_locked in init_clk; '0' = not locked
  attribute ASYNC_REG : string;
  attribute ASYNC_REG of i_rpb, i_rpb1, i_pma, i_pma1, i_lck, i_lck1 : signal is "TRUE";
  -- gtg_locked (the GTG MMCM's LOCKED pin, no clock) into aclk for STATUS bit 10; "00" = not locked
  signal s_lck : std_logic_vector(1 downto 0) := "00";
  signal gtg_locked_s : std_logic;
  attribute ASYNC_REG of s_lck : signal is "TRUE";
begin
  -- ---- host registers --------------------------------------------------------------------
  s_ctl_awready <= not aw_ok and not bvalid;
  s_ctl_wready  <= not w_ok and not bvalid;
  s_ctl_bvalid  <= bvalid;
  s_ctl_bresp   <= "00";
  s_ctl_arready <= not rvalid;
  s_ctl_rvalid  <= rvalid;
  s_ctl_rresp   <= "00";
  s_ctl_rdata   <= rdata;

  regs : process(aclk) is
    variable a : natural;
    variable d : std_logic_vector(31 downto 0);
    function merge(old, new_v, strb : std_logic_vector(31 downto 0)) return std_logic_vector is
    begin
      return (old and not strb) or (new_v and strb);
    end function;
    variable sm : std_logic_vector(31 downto 0);
  begin
    if rising_edge(aclk) then
      r_start <= '0';
      if arst = '1' then
        aw_ok <= '0'; w_ok <= '0'; bvalid <= '0'; rvalid <= '0';
        r_soak <= '0'; r_lrst <= '0'; r_pma <= '0'; r_role <= '0';
        r_epoch <= (others => '0'); r_tx_en <= (others => '1'); r_rx_en <= (others => '1');
        r_core_rst <= (others => '0');
        r_t_hb <= to_unsigned(2 * CLK_MHZ, 32); r_t_rto <= to_unsigned(20 * CLK_MHZ, 32);
        r_t_fatal <= to_unsigned(100000 * CLK_MHZ, 32); r_soak_n <= (others => '0');
        r_row_base <= (others => '0'); r_cp_addr <= (others => '0');
        r_txpol <= (others => '0');
        r_ana <= (others => GT_RST);
      else
        -- write: address and data in either order, one response
        if s_ctl_awvalid = '1' and aw_ok = '0' and bvalid = '0' then
          aw_a <= s_ctl_awaddr; aw_ok <= '1';
        end if;
        if s_ctl_wvalid = '1' and w_ok = '0' and bvalid = '0' then
          w_d <= s_ctl_wdata; w_s <= s_ctl_wstrb; w_ok <= '1';
        end if;
        if aw_ok = '1' and w_ok = '1' then
          aw_ok <= '0'; w_ok <= '0'; bvalid <= '1';
          a := to_integer(unsigned(aw_a(11 downto 2)));
          for i in 0 to 3 loop sm(8*i+7 downto 8*i) := (others => w_s(i)); end loop;
          case a is
            when 2 =>
              d := merge(x"0000000" & r_pma & r_lrst & r_soak & '0', w_d, sm);
              r_start <= d(0); r_soak <= d(1); r_lrst <= d(2); r_pma <= d(3);
            when 3 =>
              d := merge(x"0000000" & "000" & r_role, w_d, sm); r_role <= d(0);
            when 4 =>
              d := merge(x"000000" & r_epoch, w_d, sm); r_epoch <= d(7 downto 0);
            when 5 =>
              d := merge(std_logic_vector(resize(unsigned(r_tx_en), 32)), w_d, sm);
              r_tx_en <= d(N_TX-1 downto 0);
            when 6 =>
              d := merge(std_logic_vector(resize(unsigned(r_rx_en), 32)), w_d, sm);
              r_rx_en <= d(N_RX-1 downto 0);
            when 7 =>
              d := merge(std_logic_vector(resize(unsigned(r_core_rst), 32)), w_d, sm);
              r_core_rst <= d(NCORE-1 downto 0);
            when 8  => r_t_hb    <= unsigned(merge(std_logic_vector(r_t_hb), w_d, sm));
            when 9  => r_t_rto   <= unsigned(merge(std_logic_vector(r_t_rto), w_d, sm));
            when 10 => r_t_fatal <= unsigned(merge(std_logic_vector(r_t_fatal), w_d, sm));
            when 11 =>
              d := merge(std_logic_vector(resize(r_soak_n, 32)), w_d, sm);
              r_soak_n <= unsigned(d(16 downto 0));
            when 12 => r_row_base <= merge(r_row_base, w_d, sm);
            when 15 =>
              d := merge(std_logic_vector(resize(r_cp_addr, 32)), w_d, sm);
              r_cp_addr <= unsigned(d(7 downto 0));
            when 18 =>
              d := merge(std_logic_vector(resize(unsigned(r_txpol), 32)), w_d, sm);
              r_txpol <= d(NCORE-1 downto 0);
            when 32 to 39 =>
              r_ana(a - 32) <= gt_pack(merge(gt_unpack(r_ana(a - 32)), w_d, sm));
            when others => null;
          end case;
        end if;
        if bvalid = '1' and s_ctl_bready = '1' then bvalid <= '0'; end if;
        -- read: one cycle
        if s_ctl_arvalid = '1' and rvalid = '0' then
          rvalid <= '1';
          d := (others => '0');
          case to_integer(unsigned(s_ctl_araddr(11 downto 2))) is
            when 0  => d := ID_V;
            when 1  => d := std_logic_vector(to_unsigned(CLK_MHZ, 16))
                            & std_logic_vector(to_unsigned(N_TX + 16 * N_RX + 256 * NCORE, 16));
            when 2  => d(1) := r_soak; d(2) := r_lrst; d(3) := r_pma;
            when 3  => d(0) := r_role;
            when 4  => d(7 downto 0) := r_epoch;
            when 5  => d(N_TX-1 downto 0) := r_tx_en;
            when 6  => d(N_RX-1 downto 0) := r_rx_en;
            when 7  => d(NCORE-1 downto 0) := r_core_rst;
            when 8  => d := std_logic_vector(r_t_hb);
            when 9  => d := std_logic_vector(r_t_rto);
            when 10 => d := std_logic_vector(r_t_fatal);
            when 11 => d(16 downto 0) := std_logic_vector(r_soak_n);
            when 12 => d := r_row_base;
            when 13 => d(0) := running; d(1) := ready; d(2) := fatal; d(3) := peer_abort;
                       d(4) := proto_err; d(5) := ord_err; d(6) := wrap_err; d(7) := soak_done;
                       d(8) := tpl_diverge; d(9) := err_tp; d(10) := gtg_locked_s;
            when 14 => d := tpl_div_key;
            when 15 => d(7 downto 0) := std_logic_vector(r_cp_addr);
            when 16 => d := cp_data;
            when 17 => d(7 downto 0) := tx_up; d(15 downto 8) := rx_up;
                       d(23 downto 16) := core_rst_o;
            when 18 => d(NCORE-1 downto 0) := r_txpol;
            when 32 to 39 => d := gt_unpack(r_ana(to_integer(unsigned(s_ctl_araddr(11 downto 2))) - 32));
            when others => null;
          end case;
          rdata <= d;
        elsif rvalid = '1' and s_ctl_rready = '1' then
          rvalid <= '0';
        end if;
      end if;
    end if;
  end process;

  -- ---- the link wrapper --------------------------------------------------------------------
  tap_ga16 <= resize(unsigned(tp_tx_gaddr), 16);
  tap_e32  <= std_logic_vector(resize(signed(tp_tx_exp), 32));
  tpl_row_base <= r_row_base;
  tpl_rxm_wa <= std_logic_vector(rxm_wa_u);
  tpl_ax_rx_key <= std_logic_vector(ax_rx_key_u);

  wl : entity work.tp_card_link
    generic map(N_TX => N_TX, N_RX => N_RX, NCORE => NCORE, TPNG => TPNG,
                CHUNK_BEATS => CHUNK_BEATS, CYC_PER_US => CLK_MHZ, N_EXCH => N_EXCH,
                LFIFO_DEPTH => LFIFO_DEPTH)
    port map(
      clk => aclk, rst => arst, start => r_start, cfg_role => r_role, cfg_epoch => r_epoch,
      cfg_tx_en => r_tx_en, cfg_rx_en => r_rx_en, cfg_core_rst => r_core_rst,
      cfg_t_hb => r_t_hb, cfg_t_rto => r_t_rto, cfg_t_fatal => r_t_fatal,
      cfg_soak => r_soak, cfg_soak_n => r_soak_n, core_rst_o => core_rst_o,
      tap_we => tp_tx_we, tap_slot => tp_tx_slot, tap_gaddr => tap_ga16, tap_be => tp_tx_be,
      tap_data => tp_tx_data, tap_done => tp_tx_done, tap_key => unsigned(tpl_tx_key),
      tap_exp => tap_e32, tap_rcrc => tpl_tx_rcrc, tx_free => tpl_tx_free,
      rx_arm => tpl_rx_arm, rx_arm_slot => tpl_rx_arm_slot, rx_arm_key => unsigned(tpl_rx_arm_key),
      rx_arm_ready => tpl_rx_arm_rdy, rxm_we => tpl_rxm_we, rxm_wa => rxm_wa_u,
      rxm_wd => tpl_rxm_wd, rx_set => tpl_rx_set, rx_set_exp => tpl_rx_set_exp,
      rx_set_rcrc => tpl_rx_set_rcrc, rx_free => tpl_rx_free,
      argx_send => tpl_ax_send, argx_key => unsigned(tpl_ax_key), argx_val => tpl_ax_val,
      argx_idx => tpl_ax_idx, argx_exp => tpl_ax_exp, argx_acked => argx_acked,
      argx_rx_valid => tpl_ax_rx_valid, argx_rx_key => ax_rx_key_u,
      argx_rx_val => tpl_ax_rx_val, argx_rx_idx => tpl_ax_rx_idx, argx_rx_exp => tpl_ax_rx_exp,
      running => running, ready => ready, fatal => fatal, peer_abort => peer_abort,
      proto_err => proto_err, ord_err => ord_err, wrap_err => wrap_err, soak_done => soak_done,
      cp_addr => r_cp_addr, cp_data => cp_data, st_tx_up => tx_up, st_rx_up => rx_up,
      aur_tx_clk => aur_clk, aur_tx_tdata => tx_tdata, aur_tx_tlast => tx_tlast,
      aur_tx_tvalid => tx_tvalid, aur_tx_tready => tx_tready, aur_tx_up => aur_txup,
      aur_rx_clk => aur_clk, aur_rx_tdata => rx_tdata, aur_rx_tlast => rx_tlast,
      aur_rx_tvalid => rx_tvalid, aur_rx_up => aur_rxup,
      aur_rx_herr => d_herr, aur_rx_serr => d_serr, aur_rx_lup => d_lup, aur_rxbuf_err => d_rbuf,
      qpll_lock => d_qlck, gtg_lock => gtg_locked);
  tpl_fatal <= fatal;

  -- gtg_locked into aclk (STATUS only; the resets below take it into init_clk themselves)
  lck_a : process(aclk) is
  begin
    if rising_edge(aclk) then
      s_lck <= s_lck(0) & gtg_locked;
    end if;
  end process;
  gtg_locked_s <= s_lck(1);

  -- ---- the cores' resets, into init_clk --------------------------------------------------------
  rst_a : process(aclk) is
  begin
    if rising_edge(aclk) then
      for k in 0 to NCORE-1 loop
        a_rpb(k) <= r_lrst or core_rst_o(k);
      end loop;
    end if;
  end process;
  rst_i : process(init_clk) is
  begin
    if rising_edge(init_clk) then
      i_rpb1 <= a_rpb;      i_rpb <= i_rpb1;
      i_pma1 <= r_pma;      i_pma <= i_pma1;
      i_lck1 <= gtg_locked; i_lck <= i_lck1;
    end if;
  end process;
  aur_pma_init <= i_pma or not i_lck;

  -- TXPOL: per core, aclk -> that core's user clock (the GT's TXPOLARITY is in TXUSRCLK2); the
  -- first stage tpol_s(0) is the crossing (jc_link_timing.tcl jlk_tp_cdc bounds gpol[k].tpol_s)
  gpol : for k in 0 to NCORE-1 generate
    signal tpol_s : std_logic_vector(1 downto 0) := "00";
    attribute ASYNC_REG of tpol_s : signal is "TRUE";
  begin
    process(aur_clk(k)) is
    begin
      if rising_edge(aur_clk(k)) then
        tpol_s <= tpol_s(0) & r_txpol(k);
      end if;
    end process;
    txpol_u(k) <= tpol_s(1);
  end generate;

  -- GT analog settings: per core, aclk -> that core's user clock (jc_link_timing.tcl jlk_tp_cdc
  -- bounds gana[k].ana_s1).  The registers start at GT_RST, so the pins hold the tied values of
  -- jccard_tp3g from configuration on, before any user clock runs.
  gana : for k in 0 to NCORE-1 generate
    signal ana_s1, ana_s2 : std_logic_vector(15 downto 0) := GT_RST;
    attribute ASYNC_REG of ana_s1, ana_s2 : signal is "TRUE";
  begin
    process(aur_clk(k)) is
    begin
      if rising_edge(aur_clk(k)) then
        ana_s1 <= r_ana(k);
        ana_s2 <= ana_s1;
      end if;
    end process;
    ana_u(k) <= ana_s2;
  end generate;
  d_qlck <= qpll3_lock & qpll2_lock & qpll1_lock & qpll0_lock;

  aur_clk(0) <= aur0_user_clk;
  m_axis_tx0_tdata <= tx_tdata(63 downto 0);
  m_axis_tx0_tkeep <= (others => '1');
  m_axis_tx0_tlast <= tx_tlast(0);
  m_axis_tx0_tvalid <= tx_tvalid(0);
  tx_tready(0) <= m_axis_tx0_tready;
  rx_tdata(63 downto 0) <= s_axis_rx0_tdata;
  rx_tlast(0) <= s_axis_rx0_tlast;
  rx_tvalid(0) <= s_axis_rx0_tvalid;
  aur_txup(0) <= aur0_tx_up;
  aur_rxup(0) <= aur0_rx_up;
  aur0_reset_pb <= i_rpb(0) or not i_lck;
  aur0_txpol <= txpol_u(0);
  d_herr(0) <= aur0_rx_herr; d_serr(0) <= aur0_rx_serr; d_lup(0) <= aur0_rx_lup; d_rbuf(0) <= aur0_rxbufst(2);
  aur0_txdiff <= ana_u(0)(4 downto 0); aur0_txpre <= ana_u(0)(9 downto 5);
  aur0_txpost <= ana_u(0)(14 downto 10); aur0_rxlpmen <= ana_u(0)(15);
  aur_clk(1) <= aur1_user_clk;
  m_axis_tx1_tdata <= tx_tdata(127 downto 64);
  m_axis_tx1_tkeep <= (others => '1');
  m_axis_tx1_tlast <= tx_tlast(1);
  m_axis_tx1_tvalid <= tx_tvalid(1);
  tx_tready(1) <= m_axis_tx1_tready;
  rx_tdata(127 downto 64) <= s_axis_rx1_tdata;
  rx_tlast(1) <= s_axis_rx1_tlast;
  rx_tvalid(1) <= s_axis_rx1_tvalid;
  aur_txup(1) <= aur1_tx_up;
  aur_rxup(1) <= aur1_rx_up;
  aur1_reset_pb <= i_rpb(1) or not i_lck;
  aur1_txpol <= txpol_u(1);
  d_herr(1) <= aur1_rx_herr; d_serr(1) <= aur1_rx_serr; d_lup(1) <= aur1_rx_lup; d_rbuf(1) <= aur1_rxbufst(2);
  aur1_txdiff <= ana_u(1)(4 downto 0); aur1_txpre <= ana_u(1)(9 downto 5);
  aur1_txpost <= ana_u(1)(14 downto 10); aur1_rxlpmen <= ana_u(1)(15);
  aur_clk(2) <= aur2_user_clk;
  m_axis_tx2_tdata <= tx_tdata(191 downto 128);
  m_axis_tx2_tkeep <= (others => '1');
  m_axis_tx2_tlast <= tx_tlast(2);
  m_axis_tx2_tvalid <= tx_tvalid(2);
  tx_tready(2) <= m_axis_tx2_tready;
  rx_tdata(191 downto 128) <= s_axis_rx2_tdata;
  rx_tlast(2) <= s_axis_rx2_tlast;
  rx_tvalid(2) <= s_axis_rx2_tvalid;
  aur_txup(2) <= aur2_tx_up;
  aur_rxup(2) <= aur2_rx_up;
  aur2_reset_pb <= i_rpb(2) or not i_lck;
  aur2_txpol <= txpol_u(2);
  d_herr(2) <= aur2_rx_herr; d_serr(2) <= aur2_rx_serr; d_lup(2) <= aur2_rx_lup; d_rbuf(2) <= aur2_rxbufst(2);
  aur2_txdiff <= ana_u(2)(4 downto 0); aur2_txpre <= ana_u(2)(9 downto 5);
  aur2_txpost <= ana_u(2)(14 downto 10); aur2_rxlpmen <= ana_u(2)(15);
  aur_clk(3) <= aur3_user_clk;
  m_axis_tx3_tdata <= tx_tdata(255 downto 192);
  m_axis_tx3_tkeep <= (others => '1');
  m_axis_tx3_tlast <= tx_tlast(3);
  m_axis_tx3_tvalid <= tx_tvalid(3);
  tx_tready(3) <= m_axis_tx3_tready;
  rx_tdata(255 downto 192) <= s_axis_rx3_tdata;
  rx_tlast(3) <= s_axis_rx3_tlast;
  rx_tvalid(3) <= s_axis_rx3_tvalid;
  aur_txup(3) <= aur3_tx_up;
  aur_rxup(3) <= aur3_rx_up;
  aur3_reset_pb <= i_rpb(3) or not i_lck;
  aur3_txpol <= txpol_u(3);
  d_herr(3) <= aur3_rx_herr; d_serr(3) <= aur3_rx_serr; d_lup(3) <= aur3_rx_lup; d_rbuf(3) <= aur3_rxbufst(2);
  aur3_txdiff <= ana_u(3)(4 downto 0); aur3_txpre <= ana_u(3)(9 downto 5);
  aur3_txpost <= ana_u(3)(14 downto 10); aur3_rxlpmen <= ana_u(3)(15);
  aur_clk(4) <= aur4_user_clk;
  m_axis_tx4_tdata <= tx_tdata(319 downto 256);
  m_axis_tx4_tkeep <= (others => '1');
  m_axis_tx4_tlast <= tx_tlast(4);
  m_axis_tx4_tvalid <= tx_tvalid(4);
  tx_tready(4) <= m_axis_tx4_tready;
  rx_tdata(319 downto 256) <= s_axis_rx4_tdata;
  rx_tlast(4) <= s_axis_rx4_tlast;
  rx_tvalid(4) <= s_axis_rx4_tvalid;
  aur_txup(4) <= aur4_tx_up;
  aur_rxup(4) <= aur4_rx_up;
  aur4_reset_pb <= i_rpb(4) or not i_lck;
  aur4_txpol <= txpol_u(4);
  d_herr(4) <= aur4_rx_herr; d_serr(4) <= aur4_rx_serr; d_lup(4) <= aur4_rx_lup; d_rbuf(4) <= aur4_rxbufst(2);
  aur4_txdiff <= ana_u(4)(4 downto 0); aur4_txpre <= ana_u(4)(9 downto 5);
  aur4_txpost <= ana_u(4)(14 downto 10); aur4_rxlpmen <= ana_u(4)(15);
  aur_clk(5) <= aur5_user_clk;
  m_axis_tx5_tdata <= tx_tdata(383 downto 320);
  m_axis_tx5_tkeep <= (others => '1');
  m_axis_tx5_tlast <= tx_tlast(5);
  m_axis_tx5_tvalid <= tx_tvalid(5);
  tx_tready(5) <= m_axis_tx5_tready;
  rx_tdata(383 downto 320) <= s_axis_rx5_tdata;
  rx_tlast(5) <= s_axis_rx5_tlast;
  rx_tvalid(5) <= s_axis_rx5_tvalid;
  aur_txup(5) <= aur5_tx_up;
  aur_rxup(5) <= aur5_rx_up;
  aur5_reset_pb <= i_rpb(5) or not i_lck;
  aur5_txpol <= txpol_u(5);
  d_herr(5) <= aur5_rx_herr; d_serr(5) <= aur5_rx_serr; d_lup(5) <= aur5_rx_lup; d_rbuf(5) <= aur5_rxbufst(2);
  aur5_txdiff <= ana_u(5)(4 downto 0); aur5_txpre <= ana_u(5)(9 downto 5);
  aur5_txpost <= ana_u(5)(14 downto 10); aur5_rxlpmen <= ana_u(5)(15);
  aur_clk(6) <= aur6_user_clk;
  m_axis_tx6_tdata <= tx_tdata(447 downto 384);
  m_axis_tx6_tkeep <= (others => '1');
  m_axis_tx6_tlast <= tx_tlast(6);
  m_axis_tx6_tvalid <= tx_tvalid(6);
  tx_tready(6) <= m_axis_tx6_tready;
  rx_tdata(447 downto 384) <= s_axis_rx6_tdata;
  rx_tlast(6) <= s_axis_rx6_tlast;
  rx_tvalid(6) <= s_axis_rx6_tvalid;
  aur_txup(6) <= aur6_tx_up;
  aur_rxup(6) <= aur6_rx_up;
  aur6_reset_pb <= i_rpb(6) or not i_lck;
  aur6_txpol <= txpol_u(6);
  d_herr(6) <= aur6_rx_herr; d_serr(6) <= aur6_rx_serr; d_lup(6) <= aur6_rx_lup; d_rbuf(6) <= aur6_rxbufst(2);
  aur6_txdiff <= ana_u(6)(4 downto 0); aur6_txpre <= ana_u(6)(9 downto 5);
  aur6_txpost <= ana_u(6)(14 downto 10); aur6_rxlpmen <= ana_u(6)(15);
  aur_clk(7) <= aur7_user_clk;
  m_axis_tx7_tdata <= tx_tdata(511 downto 448);
  m_axis_tx7_tkeep <= (others => '1');
  m_axis_tx7_tlast <= tx_tlast(7);
  m_axis_tx7_tvalid <= tx_tvalid(7);
  tx_tready(7) <= m_axis_tx7_tready;
  rx_tdata(511 downto 448) <= s_axis_rx7_tdata;
  rx_tlast(7) <= s_axis_rx7_tlast;
  rx_tvalid(7) <= s_axis_rx7_tvalid;
  aur_txup(7) <= aur7_tx_up;
  aur_rxup(7) <= aur7_rx_up;
  aur7_reset_pb <= i_rpb(7) or not i_lck;
  aur7_txpol <= txpol_u(7);
  d_herr(7) <= aur7_rx_herr; d_serr(7) <= aur7_rx_serr; d_lup(7) <= aur7_rx_lup; d_rbuf(7) <= aur7_rxbufst(2);
  aur7_txdiff <= ana_u(7)(4 downto 0); aur7_txpre <= ana_u(7)(9 downto 5);
  aur7_txpost <= ana_u(7)(14 downto 10); aur7_rxlpmen <= ana_u(7)(15);
end architecture;
