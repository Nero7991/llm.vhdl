-- sim/ooc_tp_card_link_top.vhd -- TP phase 3 Task 8: the out-of-context timing harness top for
-- rtl/tp_card_link.vhd (and the tp_link inside it).  Vivado only (UNISIM BUFG); NOT a GHDL gate
-- row (the gate discovers sim/tb_*.vhd only) and never part of a card build.
--
-- WHAT IT ADDS AROUND THE WRAPPER, AND WHY.
--  * Clock buffers.  `synth_design -mode out_of_context` inserts none (MEASURED in
--    sim/ooc_compose4_pnr.tcl's header: 0 BUFG, the clock net LOCAL_CLOCK), so every clock gets a
--    BUFG here: clk (clk_core) and one lane clock per Aurora core.  aur_tx_clk(k) and aur_rx_clk(k)
--    are both driven by lclk(k): one user clock per core, the "tie them together" case of the
--    wrapper header (plan open item 1); the eight lane clocks are mutually asynchronous and
--    asynchronous to clk.
--  * One register on EVERY data input and output, in the domain the port belongs to (clk for the
--    llama_top / host face, lclk(k) for core k's Aurora face).  On the card every one of these
--    ports is driven by, or drives, a register in llama_top, the host block or the Aurora core;
--    with the ports left bare the paths into the staging RAM, the role mux and the copy engine
--    would be untimed in OOC.  ESTIMATE that this is no worse than the card: the stand-in
--    register is placed by the tool next to its load, the card's may be farther away.
--  * rst is registered twice on clk (a single-fanout port), as hw/jc/card/jc_ooc27_top does.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
library unisim;
use unisim.vcomponents.all;

entity ooc_tp_card_link_top is
  generic(
    N_TX  : positive := 4;
    N_RX  : positive := 4;
    NCORE : positive := 8;
    CYC   : positive := 200);    -- clk_core MHz, passed to tp_card_link's CYC_PER_US
  port(
    clk_in        : in  std_logic;
    lclk_in       : in  std_logic_vector(NCORE-1 downto 0);
    rst_in        : in  std_logic;
    start         : in  std_logic;
    cfg_role      : in  std_logic;
    cfg_epoch     : in  std_logic_vector(7 downto 0);
    cfg_tx_en     : in  std_logic_vector(N_TX-1 downto 0);
    cfg_rx_en     : in  std_logic_vector(N_RX-1 downto 0);
    cfg_core_rst  : in  std_logic_vector(NCORE-1 downto 0);
    cfg_t_hb, cfg_t_rto, cfg_t_fatal : in unsigned(31 downto 0);
    cfg_soak      : in  std_logic;
    cfg_soak_n    : in  unsigned(16 downto 0);
    core_rst_o    : out std_logic_vector(NCORE-1 downto 0);
    tap_we        : in  std_logic;
    tap_slot      : in  std_logic;
    tap_gaddr     : in  unsigned(15 downto 0);
    tap_be        : in  std_logic_vector(7 downto 0);
    tap_data      : in  std_logic_vector(127 downto 0);
    tap_done      : in  std_logic;
    tap_key       : in  unsigned(31 downto 0);
    tap_exp       : in  std_logic_vector(31 downto 0);
    tap_rcrc      : in  std_logic_vector(31 downto 0);
    tx_free       : out std_logic_vector(1 downto 0);
    rx_arm        : in  std_logic;
    rx_arm_slot   : in  std_logic;
    rx_arm_key    : in  unsigned(31 downto 0);
    rx_arm_ready  : out std_logic;
    rxm_we        : out std_logic;
    rxm_wa        : out unsigned(15 downto 0);
    rxm_wd        : out std_logic_vector(127 downto 0);
    rx_set        : out std_logic_vector(1 downto 0);
    rx_set_exp, rx_set_rcrc : out std_logic_vector(31 downto 0);
    rx_free       : in  std_logic_vector(1 downto 0);
    argx_send     : in  std_logic;
    argx_key      : in  unsigned(31 downto 0);
    argx_val      : in  std_logic_vector(31 downto 0);
    argx_idx      : in  std_logic_vector(31 downto 0);
    argx_exp      : in  std_logic_vector(15 downto 0);
    argx_acked    : out std_logic;
    argx_rx_valid : out std_logic;
    argx_rx_key   : out unsigned(31 downto 0);
    argx_rx_val, argx_rx_idx : out std_logic_vector(31 downto 0);
    argx_rx_exp   : out std_logic_vector(15 downto 0);
    st_o          : out std_logic_vector(7 downto 0);   -- running ready fatal peer_abort proto_err ord_err wrap_err soak_done
    cp_addr       : in  unsigned(7 downto 0);
    cp_data       : out std_logic_vector(31 downto 0);
    aur_tx_tdata  : out std_logic_vector(NCORE*64-1 downto 0);
    aur_tx_tlast  : out std_logic_vector(NCORE-1 downto 0);
    aur_tx_tvalid : out std_logic_vector(NCORE-1 downto 0);
    aur_tx_tready : in  std_logic_vector(NCORE-1 downto 0);
    aur_tx_up     : in  std_logic_vector(NCORE-1 downto 0);
    aur_rx_tdata  : in  std_logic_vector(NCORE*64-1 downto 0);
    aur_rx_tlast  : in  std_logic_vector(NCORE-1 downto 0);
    aur_rx_tvalid : in  std_logic_vector(NCORE-1 downto 0);
    aur_rx_up     : in  std_logic_vector(NCORE-1 downto 0));
end entity;

architecture rtl of ooc_tp_card_link_top is
  signal clk  : std_logic;
  signal lclk : std_logic_vector(NCORE-1 downto 0);
  signal rst_p, rst_r : std_logic := '1';

  -- clk-domain input registers
  signal i_start, i_role, i_soak, i_tap_we, i_tap_slot, i_tap_done, i_rx_arm, i_rx_arm_slot,
         i_argx_send : std_logic := '0';
  signal i_epoch, i_tap_be : std_logic_vector(7 downto 0) := (others => '0');
  signal i_tx_en : std_logic_vector(N_TX-1 downto 0) := (others => '0');
  signal i_rx_en : std_logic_vector(N_RX-1 downto 0) := (others => '0');
  signal i_core_rst : std_logic_vector(NCORE-1 downto 0) := (others => '0');
  signal i_hb, i_rto, i_fat, i_tap_key, i_rx_arm_key, i_argx_key : unsigned(31 downto 0) := (others => '0');
  signal i_soak_n : unsigned(16 downto 0) := (others => '0');
  signal i_tap_gaddr : unsigned(15 downto 0) := (others => '0');
  signal i_tap_data : std_logic_vector(127 downto 0) := (others => '0');
  signal i_tap_exp, i_tap_rcrc, i_argx_val, i_argx_idx : std_logic_vector(31 downto 0) := (others => '0');
  signal i_argx_exp : std_logic_vector(15 downto 0) := (others => '0');
  signal i_rx_free : std_logic_vector(1 downto 0) := (others => '0');
  signal i_cp_addr : unsigned(7 downto 0) := (others => '0');

  -- clk-domain outputs (unregistered, from the wrapper)
  signal o_core_rst : std_logic_vector(NCORE-1 downto 0);
  signal o_tx_free, o_rx_set : std_logic_vector(1 downto 0);
  signal o_arm_ready, o_rxm_we, o_acked, o_axv : std_logic;
  signal o_rxm_wa : unsigned(15 downto 0);
  signal o_rxm_wd : std_logic_vector(127 downto 0);
  signal o_set_exp, o_set_rcrc, o_axval, o_axidx, o_cp : std_logic_vector(31 downto 0);
  signal o_axkey : unsigned(31 downto 0);
  signal o_axexp : std_logic_vector(15 downto 0);
  signal o_st : std_logic_vector(7 downto 0);

  -- lane-domain registers and wrapper-side signals
  signal l_tx_tdata, w_tx_tdata, l_rx_tdata : std_logic_vector(NCORE*64-1 downto 0) := (others => '0');
  signal l_tx_tlast, l_tx_tvalid, w_tx_tlast, w_tx_tvalid, l_tx_tready, l_tx_up,
         l_rx_tlast, l_rx_tvalid, l_rx_up : std_logic_vector(NCORE-1 downto 0) := (others => '0');
begin
  bc : BUFG port map(I => clk_in, O => clk);
  gl : for k in 0 to NCORE-1 generate
    bl : BUFG port map(I => lclk_in(k), O => lclk(k));
    process(lclk(k))
    begin
      if rising_edge(lclk(k)) then
        l_tx_tready(k) <= aur_tx_tready(k);
        l_tx_up(k)     <= aur_tx_up(k);
        l_rx_tdata(64*k+63 downto 64*k) <= aur_rx_tdata(64*k+63 downto 64*k);
        l_rx_tlast(k)  <= aur_rx_tlast(k);
        l_rx_tvalid(k) <= aur_rx_tvalid(k);
        l_rx_up(k)     <= aur_rx_up(k);
        l_tx_tdata(64*k+63 downto 64*k) <= w_tx_tdata(64*k+63 downto 64*k);
        l_tx_tlast(k)  <= w_tx_tlast(k);
        l_tx_tvalid(k) <= w_tx_tvalid(k);
      end if;
    end process;
  end generate;
  aur_tx_tdata <= l_tx_tdata;  aur_tx_tlast <= l_tx_tlast;  aur_tx_tvalid <= l_tx_tvalid;

  process(clk)
  begin
    if rising_edge(clk) then
      rst_p <= rst_in;  rst_r <= rst_p;
      i_start <= start;  i_role <= cfg_role;  i_epoch <= cfg_epoch;  i_tx_en <= cfg_tx_en;
      i_rx_en <= cfg_rx_en;  i_core_rst <= cfg_core_rst;  i_hb <= cfg_t_hb;  i_rto <= cfg_t_rto;
      i_fat <= cfg_t_fatal;  i_soak <= cfg_soak;  i_soak_n <= cfg_soak_n;
      i_tap_we <= tap_we;  i_tap_slot <= tap_slot;  i_tap_gaddr <= tap_gaddr;  i_tap_be <= tap_be;
      i_tap_data <= tap_data;  i_tap_done <= tap_done;  i_tap_key <= tap_key;  i_tap_exp <= tap_exp;
      i_tap_rcrc <= tap_rcrc;  i_rx_arm <= rx_arm;  i_rx_arm_slot <= rx_arm_slot;
      i_rx_arm_key <= rx_arm_key;  i_rx_free <= rx_free;  i_argx_send <= argx_send;
      i_argx_key <= argx_key;  i_argx_val <= argx_val;  i_argx_idx <= argx_idx;
      i_argx_exp <= argx_exp;  i_cp_addr <= cp_addr;
      core_rst_o <= o_core_rst;  tx_free <= o_tx_free;  rx_arm_ready <= o_arm_ready;
      rxm_we <= o_rxm_we;  rxm_wa <= o_rxm_wa;  rxm_wd <= o_rxm_wd;  rx_set <= o_rx_set;
      rx_set_exp <= o_set_exp;  rx_set_rcrc <= o_set_rcrc;  argx_acked <= o_acked;
      argx_rx_valid <= o_axv;  argx_rx_key <= o_axkey;  argx_rx_val <= o_axval;
      argx_rx_idx <= o_axidx;  argx_rx_exp <= o_axexp;  st_o <= o_st;  cp_data <= o_cp;
    end if;
  end process;

  u : entity work.tp_card_link
    generic map(N_TX => N_TX, N_RX => N_RX, NCORE => NCORE, CYC_PER_US => CYC)
    port map(
      clk => clk, rst => rst_r, start => i_start, cfg_role => i_role, cfg_epoch => i_epoch,
      cfg_tx_en => i_tx_en, cfg_rx_en => i_rx_en, cfg_core_rst => i_core_rst,
      cfg_t_hb => i_hb, cfg_t_rto => i_rto, cfg_t_fatal => i_fat, cfg_soak => i_soak,
      cfg_soak_n => i_soak_n, core_rst_o => o_core_rst,
      tap_we => i_tap_we, tap_slot => i_tap_slot, tap_gaddr => i_tap_gaddr, tap_be => i_tap_be,
      tap_data => i_tap_data, tap_done => i_tap_done, tap_key => i_tap_key, tap_exp => i_tap_exp,
      tap_rcrc => i_tap_rcrc, tx_free => o_tx_free,
      rx_arm => i_rx_arm, rx_arm_slot => i_rx_arm_slot, rx_arm_key => i_rx_arm_key,
      rx_arm_ready => o_arm_ready, rxm_we => o_rxm_we, rxm_wa => o_rxm_wa, rxm_wd => o_rxm_wd,
      rx_set => o_rx_set, rx_set_exp => o_set_exp, rx_set_rcrc => o_set_rcrc, rx_free => i_rx_free,
      argx_send => i_argx_send, argx_key => i_argx_key, argx_val => i_argx_val,
      argx_idx => i_argx_idx, argx_exp => i_argx_exp, argx_acked => o_acked,
      argx_rx_valid => o_axv, argx_rx_key => o_axkey, argx_rx_val => o_axval,
      argx_rx_idx => o_axidx, argx_rx_exp => o_axexp,
      running => o_st(0), ready => o_st(1), fatal => o_st(2), peer_abort => o_st(3),
      proto_err => o_st(4), ord_err => o_st(5), wrap_err => o_st(6), soak_done => o_st(7),
      cp_addr => i_cp_addr, cp_data => o_cp,
      aur_tx_clk => lclk, aur_tx_tdata => w_tx_tdata, aur_tx_tlast => w_tx_tlast,
      aur_tx_tvalid => w_tx_tvalid, aur_tx_tready => l_tx_tready, aur_tx_up => l_tx_up,
      aur_rx_clk => lclk, aur_rx_tdata => l_rx_tdata, aur_rx_tlast => l_rx_tlast,
      aur_rx_tvalid => l_rx_tvalid, aur_rx_up => l_rx_up, obs_rx_lvl => open, obs_tx_lvl => open);
end architecture;
