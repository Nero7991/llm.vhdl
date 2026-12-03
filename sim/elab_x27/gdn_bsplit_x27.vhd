-- sim/elab_x27/gdn_bsplit_x27.vhd -- the `b_x27` elaboration row's top (plan
-- 2026-11-23-b-lanes-nwide Task 15, Step 6).  rtl/gdn_bsplit.vhd at the 27B card's B shape
-- (mk_shape(QWEN38_27B, 1): 16 key heads, 48 value heads, 48 GDN layers) with 16
-- recurrence lanes, B_NWIDE and 3 engines.
--
-- WHY A WRAPPER.  gdn_bsplit's generics are ooc_gdnadapt's verbatim, and the shape is the
-- RECORD generic SHAPE, which `synth_design -generic` cannot bind (it takes integers,
-- booleans, strings and bit vectors).  This entity binds it in VHDL and ties every input,
-- so `sim/elab_check_run.sh` reads this directory as the row's EC_EXTRA and elaborates
-- `gdn_bsplit_x27`.  Elaboration only: no area or timing meaning.  NOT a gate row (the
-- gate discovers sim/tb_*.vhd only).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;

entity gdn_bsplit_x27 is
  generic(
    -- N1 (plan 2026-12-02-jc-n1-levers): gdn_bsplit's GRP_WIDE, the b_x27w row sets it
    GRP_WIDE : boolean := false;
    -- N2 (plan 2026-12-02-jc-n2-b-movers): gdn_bsplit's BG_MOVE, the b_x27bg row sets it
    BG_MOVE  : boolean := false
  );
  port(
    clk, rst, b_aclk, b_bclk : in std_logic;
    job_issue : in std_logic;
    u_ready_b, u_done_b, bst_arvalid_i, bst_awvalid_i, bst_wvalid_i : out std_logic;
    u_err_b, bg_busy : out std_logic;
    st_ar_hold : in std_logic
  );
end entity;

architecture rtl of gdn_bsplit_x27 is
begin
  u : entity work.gdn_bsplit
    generic map(
      SHAPE => mk_shape(QWEN38_27B, 1),
      B_SRC_REAL => true, B_STATE_AXI => true, B_CONST_HBM => true,
      B_RECUR_LANES => 16, B_NWIDE => true, B_NB_ENG => 3,
      GRP_WIDE => GRP_WIDE, BG_MOVE => BG_MOVE)
    port map(
      clk => clk, rst => rst,
      job_issue => job_issue, job_unit => to_unsigned(U_B, 3),
      job_dst => (others => '0'), job_n_rows => (others => '0'),
      job_epoch => (others => '0'), job_ordinal => (others => '0'),
      u_ack_b => '0', u_ready_b => u_ready_b, u_done_b => u_done_b, u_err_b => u_err_b,
      u_done_epoch_b => open, u_y_exp_b => open,
      el_rdata => (others => '0'),
      ur_en_b => open, ur_reg_b => open, ur_addr_b => open,
      uw_en_b => open, uw_reg_b => open, uw_addr_b => open, uw_data_b => open,
      tok_done_i => '0', tok_ack => '0', bst_done_i => open, bst_err_i => open,
      bst_state_base => (others => '0'), bst_const_base => (others => '0'),
      bst_arready => '1', bst_rvalid => '0', sst_arready => '1', sst_rvalid => '0',
      bst_rdata => (others => '0'), bst_rlast => '0', bst_rresp => "00",
      bst_awready => '1', bst_wready => '1', bst_bvalid => '0', bst_bresp => "00",
      bst_busy_i => open, bst_arvalid_i => bst_arvalid_i, bst_araddr_i => open,
      bst_arlen_i => open, bst_arsize_i => open, bst_arburst_i => open,
      bst_rready_i => open, bst_awvalid_i => bst_awvalid_i, bst_awaddr_i => open,
      bst_awlen_i => open, bst_awsize_i => open, bst_awburst_i => open,
      bst_wvalid_i => bst_wvalid_i, bst_wdata_i => open, bst_wstrb_i => open,
      bst_wlast_i => open, bst_bready_i => open,
      b_seq_rst => '0', exp_rd_data => (others => '0'), exp_rd_valid => '0',
      qkv_exp_0 => (others => '0'), qkv_exp_1 => (others => '0'),
      qkv_exp_2 => (others => '0'), tok_pos => 0,
      b_exp_region => open, b_exp_seg => open, f_lost_b => open,
      b_aclk => b_aclk, b_bclk => b_bclk,
      bg_busy => bg_busy, st_ar_hold => st_ar_hold);
end architecture;
