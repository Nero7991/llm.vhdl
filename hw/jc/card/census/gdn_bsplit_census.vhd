-- hw/jc/card/census/gdn_bsplit_census.vhd -- census top for the whole split B (plan
-- 2026-11-23-b-lanes-nwide Task 18): rtl/gdn_bsplit.vhd at the 27B card's B shape
-- (mk_shape(QWEN38_27B, 1)) with the card's B generics, NB_ENG chosen per arm.
--
-- WHY A WRAPPER.  gdn_bsplit's shape is the RECORD generic SHAPE, which `synth_design
-- -generic` cannot bind.  Unlike sim/elab_x27/gdn_bsplit_x27.vhd (elaboration only, every
-- input tied), EVERY port of gdn_bsplit is a port here: a tied input would let synthesis
-- propagate constants into the datapath and an open output would let it prune the logic
-- behind it, and either would make the census an under-count.  Synthesis only; no bench.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;

entity gdn_bsplit_census is
  generic(
    NB_ENG   : positive := 3;
    C_MAXPOS : positive := 16384;
    -- N1 (plan 2026-12-02-jc-n1-levers): gdn_bsplit's GRP_WIDE, bound by the census
    -- script's *w arms (census_b27_bsplit.tcl -arms on1w); false is the levers-off card
    GRP_WIDE : boolean  := false;
    -- N2 (plan 2026-12-02-jc-n2-b-movers): gdn_bsplit's BG_MOVE; false is the N1 card
    BG_MOVE  : boolean  := false
  );
  port(
    clk : in std_logic;
    rst : in std_logic;
    job_issue    : in  std_logic;
    job_unit     : in  unsigned(2 downto 0);
    job_dst      : in  unsigned(7 downto 0);
    job_n_rows   : in  unsigned(31 downto 0);
    job_epoch    : in  unsigned(3 downto 0);
    job_ordinal  : in  unsigned(7 downto 0);
    u_ack_b      : in  std_logic;
    u_ready_b    : out std_logic;
    u_done_b     : out std_logic;
    u_err_b      : out std_logic;
    u_done_epoch_b : out std_logic_vector(3 downto 0);
    u_y_exp_b      : out std_logic_vector(15 downto 0);
    el_rdata  : in  signed(15 downto 0);
    ur_en_b   : out std_logic;
    ur_reg_b  : out std_logic_vector(7 downto 0);
    ur_addr_b : out std_logic_vector(15 downto 0);
    uw_en_b   : out std_logic;
    uw_reg_b  : out std_logic_vector(7 downto 0);
    uw_addr_b : out std_logic_vector(15 downto 0);
    uw_data_b : out std_logic_vector(15 downto 0);
    tok_done_i   : in  std_logic;
    tok_ack      : in  std_logic;
    bst_done_i   : out std_logic;
    bst_err_i    : out std_logic;
    bst_state_base : in  std_logic_vector(32 downto 0);
    bst_const_base : in  std_logic_vector(32 downto 0);
    bst_arready    : in  std_logic;
    bst_rvalid     : in  std_logic;
    sst_arready    : in  std_logic;
    sst_rvalid     : in  std_logic;
    bst_rdata      : in  std_logic_vector(255 downto 0);
    bst_rlast      : in  std_logic;
    bst_rresp      : in  std_logic_vector(1 downto 0);
    bst_awready    : in  std_logic;
    bst_wready     : in  std_logic;
    bst_bvalid     : in  std_logic;
    bst_bresp      : in  std_logic_vector(1 downto 0);
    bst_busy_i     : out std_logic;
    bst_arvalid_i  : out std_logic;
    bst_araddr_i   : out std_logic_vector(32 downto 0);
    bst_arlen_i    : out std_logic_vector(7 downto 0);
    bst_arsize_i   : out std_logic_vector(2 downto 0);
    bst_arburst_i  : out std_logic_vector(1 downto 0);
    bst_rready_i   : out std_logic;
    bst_awvalid_i  : out std_logic;
    bst_awaddr_i   : out std_logic_vector(32 downto 0);
    bst_awlen_i    : out std_logic_vector(7 downto 0);
    bst_awsize_i   : out std_logic_vector(2 downto 0);
    bst_awburst_i  : out std_logic_vector(1 downto 0);
    bst_wvalid_i   : out std_logic;
    bst_wdata_i    : out std_logic_vector(255 downto 0);
    bst_wstrb_i    : out std_logic_vector(31 downto 0);
    bst_wlast_i    : out std_logic;
    bst_bready_i   : out std_logic;
    b_seq_rst    : in  std_logic;
    exp_rd_data  : in  signed(15 downto 0);
    exp_rd_valid : in  std_logic;
    qkv_exp_0    : in  signed(7 downto 0);
    qkv_exp_1    : in  signed(7 downto 0);
    qkv_exp_2    : in  signed(7 downto 0);
    tok_pos      : in  natural range 0 to C_MAXPOS-1;
    b_exp_region : out unsigned(7 downto 0);
    b_exp_seg    : out unsigned(1 downto 0);
    f_lost_b     : out std_logic;
    -- the N1 group faces (plan 2026-12-02-jc-n1-levers): ports here so nothing is trimmed;
    -- gdn_bsplit's GRP_WIDE is this top's GRP_WIDE generic (false: the levers-off card)
    bg_ren       : out std_logic;
    bg_rega      : out unsigned(7 downto 0);
    bg_regb      : out unsigned(7 downto 0);
    bg_raddr     : out unsigned(11 downto 0);
    bg_xdata     : in  std_logic_vector(127 downto 0);
    bg_edata     : in  std_logic_vector(127 downto 0);
    bg_we        : out std_logic;
    bg_wreg      : out unsigned(7 downto 0);
    bg_waddr     : out unsigned(11 downto 0);
    bg_wbe       : out std_logic_vector(7 downto 0);
    bg_wdata     : out std_logic_vector(127 downto 0);
    b_aclk       : in  std_logic;
    b_bclk       : in  std_logic;
    -- the N2 faces: D's drain level and the movers' yield inputs (ports, so nothing is trimmed)
    bg_busy      : out std_logic;
    st_ar_hold   : in  std_logic;
    st_aw_hold   : in  std_logic
  );
end entity;

architecture rtl of gdn_bsplit_census is
begin
  u : entity work.gdn_bsplit
    generic map(
      SHAPE => mk_shape(QWEN38_27B, 1), C_MAXPOS => C_MAXPOS,
      B_SRC_REAL => true, B_STATE_AXI => true, B_CONST_HBM => true,
      B_RECUR_LANES => 16, B_NWIDE => true, B_NB_ENG => NB_ENG,
      GRP_WIDE => GRP_WIDE, BG_MOVE => BG_MOVE)
    port map(
      clk => clk, rst => rst,
      job_issue => job_issue, job_unit => job_unit, job_dst => job_dst,
      job_n_rows => job_n_rows, job_epoch => job_epoch, job_ordinal => job_ordinal,
      u_ack_b => u_ack_b, u_ready_b => u_ready_b, u_done_b => u_done_b, u_err_b => u_err_b,
      u_done_epoch_b => u_done_epoch_b, u_y_exp_b => u_y_exp_b,
      el_rdata => el_rdata,
      ur_en_b => ur_en_b, ur_reg_b => ur_reg_b, ur_addr_b => ur_addr_b,
      uw_en_b => uw_en_b, uw_reg_b => uw_reg_b, uw_addr_b => uw_addr_b, uw_data_b => uw_data_b,
      tok_done_i => tok_done_i, tok_ack => tok_ack,
      bst_done_i => bst_done_i, bst_err_i => bst_err_i,
      bst_state_base => bst_state_base, bst_const_base => bst_const_base,
      bst_arready => bst_arready, bst_rvalid => bst_rvalid,
      sst_arready => sst_arready, sst_rvalid => sst_rvalid,
      bst_rdata => bst_rdata, bst_rlast => bst_rlast, bst_rresp => bst_rresp,
      bst_awready => bst_awready, bst_wready => bst_wready,
      bst_bvalid => bst_bvalid, bst_bresp => bst_bresp,
      bst_busy_i => bst_busy_i, bst_arvalid_i => bst_arvalid_i, bst_araddr_i => bst_araddr_i,
      bst_arlen_i => bst_arlen_i, bst_arsize_i => bst_arsize_i, bst_arburst_i => bst_arburst_i,
      bst_rready_i => bst_rready_i, bst_awvalid_i => bst_awvalid_i,
      bst_awaddr_i => bst_awaddr_i, bst_awlen_i => bst_awlen_i,
      bst_awsize_i => bst_awsize_i, bst_awburst_i => bst_awburst_i,
      bst_wvalid_i => bst_wvalid_i, bst_wdata_i => bst_wdata_i, bst_wstrb_i => bst_wstrb_i,
      bst_wlast_i => bst_wlast_i, bst_bready_i => bst_bready_i,
      b_seq_rst => b_seq_rst, exp_rd_data => exp_rd_data, exp_rd_valid => exp_rd_valid,
      qkv_exp_0 => qkv_exp_0, qkv_exp_1 => qkv_exp_1, qkv_exp_2 => qkv_exp_2,
      tok_pos => tok_pos,
      b_exp_region => b_exp_region, b_exp_seg => b_exp_seg, f_lost_b => f_lost_b,
      bg_ren => bg_ren, bg_rega => bg_rega, bg_regb => bg_regb, bg_raddr => bg_raddr,
      bg_xdata => bg_xdata, bg_edata => bg_edata, bg_we => bg_we, bg_wreg => bg_wreg,
      bg_waddr => bg_waddr, bg_wbe => bg_wbe, bg_wdata => bg_wdata,
      b_aclk => b_aclk, b_bclk => b_bclk,
      bg_busy => bg_busy, st_ar_hold => st_ar_hold, st_aw_hold => st_aw_hold);
end architecture;
