-- sim/tb_jc_pwr_ctl.vhd -- the Jungle Cat idle-power controller as it is composed in the card
-- (rtl/jc_pwr_top.vhd's parts: rtl/jc_pwr_ctl.vhd, the host shim rtl/jc_axil_sleep_shim.vhd, the
-- seam guard rtl/jc_axil_sleep_guard.vhd and rtl/jc_axi_ost_mon.vhd monitors), with the gated
-- clocks MODELLED (a BUFGCE CE_TYPE SYNC, as the card builds it: the enable is taken while the
-- clock is low; unisim BUFGCE.v. CE_STAGES 3 would model CE_TYPE HARDSYNC, which Vivado 2023.2
-- refuses on the VU35P: MEASURED 2026-12-04, "Invalid attribute value: HARDSYNC") and the logic
-- behind them modelled as masters that freeze when their clock stops. The model is IDEAL: a CE
-- that changes inside the setup/hold window of an edge (the runt pulse the card's CE constraint
-- in hw/jc/card/jccard_idlepwr.tcl exists to prevent) is outside this bench's reach.
--
-- THE ORACLES ARE THE BENCH'S OWN, never the DUT's:
--   * a transaction LEDGER at every always-on slave model (HBM ports, the converter, the
--     engine-control and seam slaves): requests accepted minus responses delivered. At every
--     falling edge of a CE the ledger of that domain must be zero ("CE dropped with N
--     outstanding" is the failure the spec's acceptance 5 names), and no request may reach an
--     engine-window or seam slave while the core enable is low;
--   * the enables' and clocks' own waveforms (edges counted on the gated clocks), and the
--     gate itself: whenever the controller has the gate OPEN (hold and closed both low, so a
--     request can reach gated logic) all three modelled BUFGCE enables must be on;
--   * the AXI-Lite responses the host and the loop receive (SLVERR or OKAY, data);
--   * cycle counts measured by the bench (the window, the WAKE_RESET pulse, the seam guard's
--     latency: while open, the guard's master side must equal its slave side IN THE SAME CYCLE).
-- Mutation teeth: sim/mutate_jc_pwr_ctl.sh (each mutant must fail this bench).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.axil_bfm_pkg.all;

entity tb_jc_pwr_ctl is
end entity;

architecture sim of tb_jc_pwr_ctl is
  constant WIN : positive := 200;
  constant VOK_WIN : positive := 300;
  constant RST_DELAY : positive := 40;
  constant RST_WIDTH : positive := 64;          -- jc_pwr_ctl's default
  constant PRB_TMO : positive := 256;           -- > WIN: T20e needs a first probe alive across the next window
  constant TL_ST : natural := 16#20010#;        -- the token loop's STATUS (the probe's address)
  constant KEY : std_logic_vector(15 downto 0) := x"5057";
  constant PG : natural := 16#21000#;
  constant R_CMD : natural := PG + 16#0C#;
  constant R_CFG : natural := PG + 16#10#;
  constant R_ST  : natural := PG + 16#14#;
  constant NA : positive := 2;                  -- A-side (HBM) ports
  constant CE_STAGES : natural := 0;            -- BUFGCE CE_TYPE SYNC (3: HARDSYNC, not on this part)
  signal done : boolean := false;

  -- clocks: every clock the DUT and the models see is assigned in ONE delta from the source,
  -- so a gated clock and its always-on twin rise in the same delta
  signal clk_s, aclk_s, bclk_s, iclk_s : std_logic := '0';
  signal c_aon, c_g, a_aon, a_g, b_aon, b_g, iclk : std_logic := '0';
  signal en_c, en_a, en_b : std_logic := '1';
  signal en_k : std_logic_vector(0 to 2) := "111";
  signal rst, arstn_a : std_logic := '1';

  -- DUT outputs
  signal ce_core, ce_a, ce_b, gt_pd, ext_rstn, asleep : std_logic;
  signal hold, closed : std_logic;
  signal h_busy, h_pend, h_hit, s_busy, s_pend, s_hit : std_logic;
  signal lwe, lre : std_logic;
  signal law, lra : std_logic_vector(5 downto 0);
  signal lwd, lrd : std_logic_vector(31 downto 0);
  signal lws : std_logic_vector(3 downto 0);
  signal a_idle, a_err : std_logic_vector(NA-1 downto 0);
  signal c_idle, c_err : std_logic_vector(0 downto 0);
  signal a_err_or : std_logic := '0';
  signal clr_c, clr_a : std_logic;
  signal card_busy : std_logic := '0';
  signal vcc_code : std_logic_vector(31 downto 0) := (others => '0');
  signal vcc_new : std_logic_vector(1 downto 0) := "00";

  -- host (ctl) and loop (seam) masters
  signal hm, lm : axil_m2s_t := AXIL_M2S_IDLE;
  signal hs, ls : axil_s2m_t;
  -- shim -> engine-control model
  signal e_awaddr, e_araddr : std_logic_vector(31 downto 0);
  signal e_awprot, e_arprot : std_logic_vector(2 downto 0);
  signal e_awvalid, e_awready, e_wvalid, e_wready, e_bvalid, e_bready : std_logic := '0';
  signal e_arvalid, e_arready, e_rvalid, e_rready : std_logic := '0';
  signal e_wdata, e_rdata : std_logic_vector(31 downto 0);
  signal e_wstrb : std_logic_vector(3 downto 0);
  signal e_bresp, e_rresp : std_logic_vector(1 downto 0);
  -- guard -> seam model
  signal g_awaddr, g_araddr : std_logic_vector(11 downto 0);
  signal g_awvalid, g_awready, g_wvalid, g_wready, g_bvalid, g_bready : std_logic := '0';
  signal g_arvalid, g_arready, g_rvalid, g_rready : std_logic := '0';
  signal g_wdata, g_rdata : std_logic_vector(31 downto 0);
  signal g_wstrb : std_logic_vector(3 downto 0);
  signal g_bresp, g_rresp : std_logic_vector(1 downto 0);
  signal ls_awaddr12, ls_araddr12 : std_logic_vector(11 downto 0);

  -- A side: NA engine ports (master on a_g) <-> HBM port models (on a_aon)
  type sl_arr is array (0 to NA-1) of std_logic;
  type u8_arr is array (0 to NA-1) of unsigned(7 downto 0);
  type nat_arr is array (0 to NA-1) of natural;
  signal p_arv, p_arr, p_rv, p_rr, p_rl : sl_arr := (others => '0');
  signal p_awv, p_awr, p_wv, p_wr, p_wl, p_bv, p_br : sl_arr := (others => '0');
  signal p_arlen : u8_arr := (others => (others => '0'));
  signal p_rd_go, p_wr_go : sl_arr := (others => '0');          -- toggles from the sequencer
  signal p_lat : nat_arr := (others => 20);                      -- HBM model latency (a_aon cycles)
  signal p_out : nat_arr := (others => 0);                       -- LEDGER: outstanding at the slave
  signal ghost : sl_arr := (others => '0');                      -- a stray R handshake, seen by the monitor only
  -- C side: one master (card kv-like, on c_g) <-> converter S side model (on c_aon)
  signal k_awv, k_awr, k_wv, k_wr, k_bv, k_br : std_logic := '0';
  signal k_wr_go : std_logic := '0';
  signal k_lat : natural := 20;
  signal k_out : natural := 0;                                   -- LEDGER
  -- engine-control and seam slaves: accesses that arrived while the core enable was low
  signal e_bad, g_bad, e_n, g_n : natural := 0;
  -- the token loop's STATUS as the engine-control model serves it at TL_ST (the probe)
  signal tl_state : std_logic_vector(1 downto 0) := "00";       -- 01 = running
  signal tl_resp : std_logic_vector(1 downto 0) := "00";
  signal tl_lat : natural := 0;                                  -- extra R latency at TL_ST
  signal tl_n : natural := 0;                                    -- reads of TL_ST (the bench's count)
  signal prb_req, prb_done : std_logic;
  signal prb_data : std_logic_vector(31 downto 0);
  signal prb_resp : std_logic_vector(1 downto 0);
  signal e_hold, g_hold : natural := 0;
  signal g_lat, g_ardly, g_vdrop, g_blat : natural := 0;
  signal open_en_bad, open_en_chk : natural := 0;  -- gate open with a BUFGCE enable off
  -- injected monitor-only activity on the A-side monitors (no slave sees it): a one-cycle
  -- ARVALID with no READY (the debounce case) and bursts of AR / R handshakes (the overflow case)
  signal blip, inj_ar, inj_r : sl_arr := (others => '0');
  signal g_arv_q, g_arr_q : std_logic := '0';
  -- the loop master (a process of its own; the sequencer asks it by toggle)
  signal l_go, l_ack, l_wr : std_logic := '0';
  signal l_addr : natural := 0;
  signal l_resp : std_logic_vector(1 downto 0) := "00";
  signal l_data : std_logic_vector(31 downto 0) := (others => '0');          -- guarded requests that reached a slave during hold
  signal asleep_ce_bad, asleep_ce_chk : natural := 0;
  -- bench-side observers
  signal n_ce_fall_bad : natural := 0;
  signal n_gclk_c, n_gclk_a, n_gclk_b : natural := 0;
  signal guard_lat_bad, guard_lat_chk : natural := 0;
  signal n_ce_rise_gt : natural := 0;          -- an enable rose while power_down was high
  signal n_rst_fall : natural := 0;            -- falling edges of ext_rstn
  signal cyc_n, drain_start : natural := 0;
begin
  clk_s <= not clk_s after 4 ns when not done;      -- clk_core 125 MHz
  aclk_s <= not aclk_s after 1.25 ns when not done; -- aclk_a 400 MHz
  -- bclk and init_clk SLOWER than the card's (200 MHz, ~100 MHz): the controller must wait for
  -- the acknowledges whatever the clock ratios (mutants asleep_before_acks, clocks_before_gt_release)
  -- bclk 10 MHz: slow enough that its enable path (2 + 1 bclk edges) outlasts SETTLE (16
  -- clk_core cycles), so an AWAKE that does not wait for bclk's acknowledge is seen (mutant
  -- run_no_ack_b; review 2026-12-04)
  bclk_s <= not bclk_s after 50 ns when not done;
  iclk_s <= not iclk_s after 12.5 ns when not done; -- init_clk 40 MHz

  -- the BUFGCE model (unisim BUFGCE.v): the enable is taken while the clock is low (glitch-free);
  -- with CE_STAGES > 0 (HARDSYNC) CE first passes that many flops on the clock's rising edges
  g_bufgce : for k in 0 to 2 generate
    signal sh : std_logic_vector(CE_STAGES downto 0) := (others => '1');
    signal ck, ce : std_logic;
  begin
    ck <= clk_s when k = 0 else aclk_s when k = 1 else bclk_s;
    ce <= ce_core when k = 0 else ce_a when k = 1 else ce_b;
    sh(0) <= ce;
    g_sync : if CE_STAGES > 0 generate
      process(ck) begin
        if rising_edge(ck) then sh(CE_STAGES downto 1) <= sh(CE_STAGES - 1 downto 0); end if;
      end process;
    end generate;
    -- one driver per enable (a process that names en_c, en_a and en_b would drive all three)
    process(ck)
    begin
      if falling_edge(ck) then en_k(k) <= sh(CE_STAGES); end if;
    end process;
  end generate;
  en_c <= en_k(0); en_a <= en_k(1); en_b <= en_k(2);
  c_aon <= clk_s;  c_g <= clk_s and en_c;
  a_aon <= aclk_s; a_g <= aclk_s and en_a;
  b_aon <= bclk_s; b_g <= bclk_s and en_b;
  iclk <= iclk_s;

  -- =========================================================================================
  -- the DUT, composed as rtl/jc_pwr_top.vhd composes it (NMON_A 2, NMON_C 1)
  -- =========================================================================================
  ctl : entity work.jc_pwr_ctl
    generic map(NMON_A => NA, NMON_C => 1, NSLR => 2, WIN => WIN, QUIET_N => 16, SETTLE => 16,
                VOK_WIN => VOK_WIN, VCC_MIN => 18242, VCC_MAX => 19137, VCC_NFRESH => 2,
                OV_DEB => 3, RST_DELAY => RST_DELAY, RST_WIDTH => RST_WIDTH, PRB_TMO => PRB_TMO,
                HAS_GT => true)
    port map(clk => c_aon, rst => rst, aclk_a => a_aon, arstn_a => arstn_a, bclk => b_aon,
             init_clk => iclk,
             lwe => lwe, law => law, lwd => lwd, lws => lws, lra => lra, lre => lre, lrd => lrd,
             mon_a_idle => a_idle, mon_a_err => a_err_or, mon_c_idle => c_idle,
             mon_c_err => c_err(0), mon_clr => clr_c, mon_clr_a => clr_a,
             card_busy => card_busy,
             host_busy => h_busy, host_pend => h_pend, host_hit => h_hit,
             seam_busy => s_busy, seam_pend => s_pend, seam_hit => s_hit,
             prb_req => prb_req, prb_done => prb_done, prb_data => prb_data, prb_resp => prb_resp,
             vcc_code => vcc_code, vcc_new => vcc_new,
             gate_hold => hold, gate_closed => closed,
             ce_core => ce_core, ce_a => ce_a, ce_b => ce_b, gt_pd => gt_pd,
             ext_rstn => ext_rstn, asleep => asleep);

  process(a_aon)
  begin
    if rising_edge(a_aon) then
      if unsigned(a_err) /= 0 then a_err_or <= '1'; else a_err_or <= '0'; end if;
    end if;
  end process;

  host : entity work.jc_axil_sleep_shim
    port map(clk => c_aon, rst => rst, hold => hold, closed => closed,
             pend => h_pend, busy => h_busy, hit => h_hit,
             prb_req => prb_req, prb_done => prb_done, prb_data => prb_data, prb_resp => prb_resp,
             s_awaddr => hm.awaddr, s_awprot => "000", s_awvalid => hm.awvalid, s_awready => hs.awready,
             s_wdata => hm.wdata, s_wstrb => hm.wstrb, s_wvalid => hm.wvalid, s_wready => hs.wready,
             s_bresp => hs.bresp, s_bvalid => hs.bvalid, s_bready => hm.bready,
             s_araddr => hm.araddr, s_arprot => "000", s_arvalid => hm.arvalid, s_arready => hs.arready,
             s_rdata => hs.rdata, s_rresp => hs.rresp, s_rvalid => hs.rvalid, s_rready => hm.rready,
             m_awaddr => e_awaddr, m_awprot => e_awprot, m_awvalid => e_awvalid, m_awready => e_awready,
             m_wdata => e_wdata, m_wstrb => e_wstrb, m_wvalid => e_wvalid, m_wready => e_wready,
             m_bresp => e_bresp, m_bvalid => e_bvalid, m_bready => e_bready,
             m_araddr => e_araddr, m_arprot => e_arprot, m_arvalid => e_arvalid, m_arready => e_arready,
             m_rdata => e_rdata, m_rresp => e_rresp, m_rvalid => e_rvalid, m_rready => e_rready,
             lwe => lwe, law => law, lwd => lwd, lws => lws, lra => lra, lre => lre, lrd => lrd);

  ls_awaddr12 <= lm.awaddr(11 downto 0);
  ls_araddr12 <= lm.araddr(11 downto 0);
  seam : entity work.jc_axil_sleep_guard
    generic map(AW => 12)
    port map(clk => c_aon, rst => rst, hold => hold, closed => closed,
             pend => s_pend, busy => s_busy, hit => s_hit,
             s_awaddr => ls_awaddr12, s_awvalid => lm.awvalid, s_awready => ls.awready,
             s_wdata => lm.wdata, s_wstrb => lm.wstrb, s_wvalid => lm.wvalid, s_wready => ls.wready,
             s_bresp => ls.bresp, s_bvalid => ls.bvalid, s_bready => lm.bready,
             s_araddr => ls_araddr12, s_arvalid => lm.arvalid, s_arready => ls.arready,
             s_rdata => ls.rdata, s_rresp => ls.rresp, s_rvalid => ls.rvalid, s_rready => lm.rready,
             m_awaddr => g_awaddr, m_awvalid => g_awvalid, m_awready => g_awready,
             m_wdata => g_wdata, m_wstrb => g_wstrb, m_wvalid => g_wvalid, m_wready => g_wready,
             m_bresp => g_bresp, m_bvalid => g_bvalid, m_bready => g_bready,
             m_araddr => g_araddr, m_arvalid => g_arvalid, m_arready => g_arready,
             m_rdata => g_rdata, m_rresp => g_rresp, m_rvalid => g_rvalid, m_rready => g_rready);

  g_mon : for i in 0 to NA-1 generate
    mon : entity work.jc_axi_ost_mon
      port map(clk => a_aon, rst => not arstn_a, clr => clr_a,
               ar_v => p_arv(i) or blip(i) or inj_ar(i), ar_r => p_arr(i) or inj_ar(i),
               r_v => p_rv(i) or ghost(i) or inj_r(i),
               r_r => p_rr(i) or ghost(i) or inj_r(i), r_l => p_rl(i) or ghost(i) or inj_r(i),
               aw_v => p_awv(i), aw_r => p_awr(i), w_v => p_wv(i), w_r => p_wr(i), w_l => p_wl(i),
               b_v => p_bv(i), b_r => p_br(i),
               idle => a_idle(i), err => a_err(i), rd_out => open, wr_out => open);
  end generate;
  c_mon : entity work.jc_axi_ost_mon
    port map(clk => c_aon, rst => rst, clr => clr_c,
             ar_v => '0', ar_r => '0', r_v => '0', r_r => '0', r_l => '0',
             aw_v => k_awv, aw_r => k_awr, w_v => k_wv, w_r => k_wr, w_l => '1',
             b_v => k_bv, b_r => k_br,
             idle => c_idle(0), err => c_err(0), rd_out => open, wr_out => open);

  -- =========================================================================================
  -- models
  -- =========================================================================================
  -- A-side engine port masters: frozen when a_g stops (they run on it)
  g_pm : for i in 0 to NA-1 generate
    signal rgo, wgo : std_logic := '0';
  begin
    process(a_g)
      variable st : natural := 0;
      variable wst : natural := 0;
    begin
      if rising_edge(a_g) then
        -- reads: one burst per toggle of p_rd_go
        case st is
          when 0 =>
            if p_rd_go(i) /= rgo then rgo <= p_rd_go(i); p_arv(i) <= '1'; st := 1; end if;
          when 1 =>
            if p_arr(i) = '1' then p_arv(i) <= '0'; p_rr(i) <= '1'; st := 2; end if;
          when others =>
            if p_rv(i) = '1' and p_rl(i) = '1' then p_rr(i) <= '0'; st := 0; end if;
        end case;
        -- writes: one single-beat write per toggle of p_wr_go (AW and W together)
        case wst is
          when 0 =>
            if p_wr_go(i) /= wgo then
              wgo <= p_wr_go(i); p_awv(i) <= '1'; p_wv(i) <= '1'; p_wl(i) <= '1'; wst := 1;
            end if;
          when 1 =>
            if p_awr(i) = '1' then p_awv(i) <= '0'; end if;
            if p_wr(i) = '1' then p_wv(i) <= '0'; end if;
            if (p_awr(i) = '1' or p_awv(i) = '0') and (p_wr(i) = '1' or p_wv(i) = '0') then
              p_br(i) <= '1'; wst := 2;
            end if;
          when others =>
            if p_bv(i) = '1' then p_br(i) <= '0'; wst := 0; end if;
        end case;
      end if;
    end process;
    p_arlen(i) <= x"03";
  end generate;

  -- HBM port models (always on) with the LEDGER
  g_hbm : for i in 0 to NA-1 generate
  begin
    process(a_aon)
      variable rcnt, wcnt, beats : natural := 0;
      variable rbusy, wbusy : boolean := false;
      variable o : integer := 0;
    begin
      if rising_edge(a_aon) then
        p_arr(i) <= '0'; p_awr(i) <= '0'; p_wr(i) <= '0';
        -- read: accept, wait p_lat, deliver arlen+1 beats honouring RREADY
        if not rbusy and p_arv(i) = '1' and p_arr(i) = '1' then
          rbusy := true; rcnt := 0; beats := 0; o := o + 1;
        elsif not rbusy and p_arv(i) = '1' then
          p_arr(i) <= '1';
        end if;
        if rbusy then
          if p_rv(i) = '1' and p_rr(i) = '1' then
            if p_rl(i) = '1' then
              p_rv(i) <= '0'; p_rl(i) <= '0'; rbusy := false; o := o - 1;
            else
              beats := beats + 1;
              if beats = 3 then p_rl(i) <= '1'; end if;
            end if;
          elsif p_rv(i) = '0' then
            rcnt := rcnt + 1;
            if rcnt >= p_lat(i) then p_rv(i) <= '1'; end if;
          end if;
        end if;
        -- write: accept AW and W, B after p_lat
        if not wbusy and p_awv(i) = '1' and p_wv(i) = '1' and p_awr(i) = '1' and p_wr(i) = '1' then
          wbusy := true; wcnt := 0; o := o + 1;
        elsif not wbusy and p_awv(i) = '1' and p_wv(i) = '1' then
          p_awr(i) <= '1'; p_wr(i) <= '1';
        end if;
        if wbusy then
          if p_bv(i) = '1' and p_br(i) = '1' then
            p_bv(i) <= '0'; wbusy := false; o := o - 1;
          elsif p_bv(i) = '0' then
            wcnt := wcnt + 1;
            if wcnt >= p_lat(i) then p_bv(i) <= '1'; end if;
          end if;
        end if;
        p_out(i) <= o;
      end if;
    end process;
  end generate;

  -- the C-side master (card kv-like, gated core clock) and the converter S-side model (always on)
  process(c_g)
    variable st : natural := 0;
    variable go : std_logic := '0';
  begin
    if rising_edge(c_g) then
      case st is
        when 0 =>
          if k_wr_go /= go then go := k_wr_go; k_awv <= '1'; k_wv <= '1'; st := 1; end if;
        when 1 =>
          if k_awr = '1' then k_awv <= '0'; end if;
          if k_wr = '1' then k_wv <= '0'; end if;
          if (k_awr = '1' or k_awv = '0') and (k_wr = '1' or k_wv = '0') then k_br <= '1'; st := 2; end if;
        when others =>
          if k_bv = '1' then k_br <= '0'; st := 0; end if;
      end case;
    end if;
  end process;
  process(c_aon)
    variable busy : boolean := false;
    variable n : natural := 0;
    variable o : integer := 0;
  begin
    if rising_edge(c_aon) then
      k_awr <= '0'; k_wr <= '0';
      if not busy and k_awv = '1' and k_wv = '1' and k_awr = '1' and k_wr = '1' then
        busy := true; n := 0; o := o + 1;
      elsif not busy and k_awv = '1' and k_wv = '1' then
        k_awr <= '1'; k_wr <= '1';
      end if;
      if busy then
        if k_bv = '1' and k_br = '1' then k_bv <= '0'; busy := false; o := o - 1;
        elsif k_bv = '0' then n := n + 1; if n >= k_lat then k_bv <= '1'; end if;
        end if;
      end if;
      k_out <= o;
    end if;
  end process;

  -- the engine-control slave behind the host shim (always-on side; it stands for axil2eng and
  -- the engine): answers OKAY with the address as data; counts accesses that arrive while the
  -- core enable is low (the engine would be stopped). At TL_ST it stands for the token loop:
  -- the word is the address with [1:0] = tl_state, the response tl_resp, after tl_lat cycles.
  process(c_aon)
    variable aw, w, ar : boolean := false;
    variable bad, n, hb, tn, rl : natural := 0;
    variable rpend : boolean := false;
  begin
    if rising_edge(c_aon) then
      e_awready <= '0'; e_wready <= '0'; e_arready <= '0';
      if e_awvalid = '1' and not aw then e_awready <= '1'; end if;
      if e_wvalid = '1' and not w then e_wready <= '1'; end if;
      if e_awvalid = '1' and e_awready = '1' then
        aw := true; n := n + 1;
        if en_c = '0' and unsigned(e_awaddr(17 downto 13)) = 9 then bad := bad + 1; end if;
        if hold = '1' and unsigned(e_awaddr(17 downto 13)) = 9 then hb := hb + 1; end if;
      end if;
      if e_wvalid = '1' and e_wready = '1' then w := true; end if;
      if aw and w and e_bvalid = '0' then e_bvalid <= '1'; e_bresp <= "00"; end if;
      if e_bvalid = '1' and e_bready = '1' then e_bvalid <= '0'; aw := false; w := false; end if;
      if e_arvalid = '1' and not ar and e_rvalid = '0' then e_arready <= '1'; end if;
      if e_arvalid = '1' and e_arready = '1' then
        ar := true; n := n + 1;
        if en_c = '0' and unsigned(e_araddr(17 downto 13)) = 9 then bad := bad + 1; end if;
        if hold = '1' and unsigned(e_araddr(17 downto 13)) = 9 then hb := hb + 1; end if;
        if unsigned(e_araddr) = TL_ST then
          tn := tn + 1;
          e_rdata <= e_araddr(31 downto 2) & tl_state; e_rresp <= tl_resp;
          rl := tl_lat; rpend := true;
        else
          e_rvalid <= '1'; e_rdata <= e_araddr; e_rresp <= "00";
        end if;
      end if;
      if rpend then
        if rl = 0 then e_rvalid <= '1'; rpend := false; else rl := rl - 1; end if;
      end if;
      if e_rvalid = '1' and e_rready = '1' then e_rvalid <= '0'; ar := false; end if;
      e_bad <= bad; e_n <= n; e_hold <= hb; tl_n <= tn;
    end if;
  end process;

  -- the seam slave behind the guard (the card's seam): same shape, every access counts
  process(c_aon)
    variable aw, w, ar : boolean := false;
    variable bad, n, hb, ard, lat, vdrop, blat : natural := 0;
  begin
    if rising_edge(c_aon) then
      g_awready <= '0'; g_wready <= '0'; g_arready <= '0';
      if g_awvalid = '1' and not aw then g_awready <= '1'; end if;
      if g_wvalid = '1' and not w then g_wready <= '1'; end if;
      if g_awvalid = '1' and g_awready = '1' then
        aw := true; n := n + 1; blat := 0;
        if en_c = '0' then bad := bad + 1; end if;
        if hold = '1' then hb := hb + 1; end if;
      end if;
      if g_wvalid = '1' and g_wready = '1' then w := true; end if;
      -- BVALID g_blat cycles after both AW and W are in
      if aw and w and g_bvalid = '0' then
        if blat >= g_blat then g_bvalid <= '1'; g_bresp <= "00"; end if;
        blat := blat + 1;
      end if;
      if g_bvalid = '1' and g_bready = '1' then g_bvalid <= '0'; aw := false; w := false; end if;
      -- ARREADY after g_ardly cycles of ARVALID, RVALID g_lat cycles after the handshake
      if g_arvalid = '1' and not ar then
        if ard >= g_ardly then g_arready <= '1'; end if;
        ard := ard + 1;
      else
        ard := 0;
      end if;
      if g_arvalid = '1' and g_arready = '1' then
        ar := true; n := n + 1; lat := 0;
        if en_c = '0' then bad := bad + 1; end if;
        if hold = '1' then hb := hb + 1; end if;
        g_rdata <= x"5EA0" & "0000" & g_araddr; g_rresp <= "00";
      end if;
      if ar and g_rvalid = '0' then
        if lat >= g_lat then g_rvalid <= '1'; end if;
        lat := lat + 1;
      end if;
      if g_rvalid = '1' and g_rready = '1' then g_rvalid <= '0'; ar := false; end if;
      -- AXI: a VALID the guard raised toward the seam stays raised until its READY
      if g_arv_q = '1' and g_arr_q = '0' and g_arvalid = '0' then vdrop := vdrop + 1; end if;
      g_arv_q <= g_arvalid; g_arr_q <= g_arready;
      g_vdrop <= vdrop;
      g_bad <= bad; g_n <= n; g_hold <= hb;
    end if;
  end process;

  -- the loop master: one AXI-Lite access per toggle of l_go, l_ack toggles when it is answered
  process
    variable dd : std_logic_vector(31 downto 0);
    variable rr : std_logic_vector(1 downto 0);
  begin
    wait on l_go;
    if l_wr = '1' then
      axil_wr(c_aon, lm, ls, l_addr, x"00000001", rr); dd := (others => '0');
    else
      axil_rd(c_aon, lm, ls, l_addr, dd, rr);
    end if;
    l_resp <= rr; l_data <= dd;
    l_ack <= not l_ack;
  end process;

  -- =========================================================================================
  -- bench-side observers
  -- =========================================================================================
  -- THE CE-FALL ORACLE: when a domain's enable falls, that domain's ledger must be empty
  process(ce_core, ce_a, ce_b)
    variable bad : natural := 0;
  begin
    if falling_edge(ce_a) then
      for i in 0 to NA-1 loop
        if p_out(i) /= 0 or p_arv(i) = '1' or p_awv(i) = '1' or p_wv(i) = '1' then
          bad := bad + 1;
          report "tb_jc_pwr_ctl: ce_a fell with port " & integer'image(i) & " outstanding="
                 & integer'image(p_out(i)) severity error;
        end if;
      end loop;
    end if;
    if falling_edge(ce_core) then
      if k_out /= 0 or k_awv = '1' or k_wv = '1' then
        bad := bad + 1;
        report "tb_jc_pwr_ctl: ce_core fell with the converter outstanding=" & integer'image(k_out)
          severity error;
      end if;
      if card_busy = '1' then
        bad := bad + 1; report "tb_jc_pwr_ctl: ce_core fell with the card busy" severity error;
      end if;
    end if;
    n_ce_fall_bad <= bad;
  end process;

  -- ASLEEP (the controller's own output) only ever with all three enables low
  process(c_aon)
    variable b, c : natural := 0;
  begin
    if rising_edge(c_aon) then
      if asleep = '1' then
        c := c + 1;
        if ce_core /= '0' or ce_a /= '0' or ce_b /= '0' then b := b + 1; end if;
      end if;
      asleep_ce_bad <= b; asleep_ce_chk <= c;
    end if;
  end process;

  -- THE GATE-OPEN ORACLE: while the controller has the gate open (AWAKE: hold and closed low,
  -- so a request can reach gated logic) every modelled BUFGCE enable must be on, i.e. the gated
  -- clocks really run. Catches an AWAKE that does not wait for an enable's acknowledge, or for
  -- the BUFGCE's own CE latency (SETTLE).
  -- Event-driven (any change of the gate or of an enable, and every clk_core edge), so a gap
  -- shorter than a clk_core cycle is seen too.
  process(c_aon, hold, closed, en_c, en_a, en_b, rst)
    variable b, c : natural := 0;
  begin
    if rst = '0' and hold = '0' and closed = '0' then
      c := c + 1;
      if en_c /= '1' or en_a /= '1' or en_b /= '1' then
        b := b + 1;
        report "tb_jc_pwr_ctl: gate open with a BUFGCE enable off (c a b = " & std_logic'image(en_c)
               & std_logic'image(en_a) & std_logic'image(en_b) & ")" severity error;
      end if;
    end if;
    open_en_bad <= b; open_en_chk <= c;
  end process;

  -- WAKE order, event-driven: no enable may rise while power_down is still high
  process(ce_core, ce_a, ce_b)
  begin
    if rising_edge(ce_core) or rising_edge(ce_a) or rising_edge(ce_b) then
      if gt_pd = '1' then n_ce_rise_gt <= n_ce_rise_gt + 1; end if;
    end if;
  end process;
  process(ext_rstn) begin if falling_edge(ext_rstn) then n_rst_fall <= n_rst_fall + 1; end if; end process;
  -- a cycle counter, and the cycle the DRAIN window opened (hold rising from AWAKE)
  process(c_aon)
  begin
    if rising_edge(c_aon) then
      cyc_n <= cyc_n + 1;
    end if;
  end process;
  process(hold) begin if rising_edge(hold) then drain_start <= cyc_n; end if; end process;

  -- gated-clock edge counters (the sequencer reads them over windows)
  process(c_g) begin if rising_edge(c_g) then n_gclk_c <= n_gclk_c + 1; end if; end process;
  process(a_g) begin if rising_edge(a_g) then n_gclk_a <= n_gclk_a + 1; end if; end process;
  process(b_g) begin if rising_edge(b_g) then n_gclk_b <= n_gclk_b + 1; end if; end process;

  -- THE GUARD'S LATENCY: while the guard is fully open (AWAKE, nothing held), its master side
  -- equals its slave side in the same cycle, on every channel
  process(c_aon)
    variable b, c : natural := 0;
    variable was_open : boolean := false;
    variable is_open : boolean;
  begin
    if rising_edge(c_aon) then
      is_open := hold = '0' and closed = '0' and asleep = '0' and rst = '0';
      if is_open and was_open then
        c := c + 1;
        if g_arvalid /= lm.arvalid or g_awvalid /= lm.awvalid or g_wvalid /= lm.wvalid
           or ls.rvalid /= g_rvalid or ls.bvalid /= g_bvalid or ls.arready /= g_arready
           or ls.awready /= g_awready or ls.wready /= g_wready
           or g_rready /= lm.rready or g_bready /= lm.bready then
          b := b + 1;
        end if;
      end if;
      was_open := is_open;
      guard_lat_bad <= b; guard_lat_chk <= c;
    end if;
  end process;

  -- =========================================================================================
  -- the sequencer
  -- =========================================================================================
  seq : process
    variable nchk, nerr : natural := 0;
    variable d : std_logic_vector(31 downto 0);
    variable r : std_logic_vector(1 downto 0);
    variable t0, t1, n0 : natural;
    variable acc0, wk0 : natural := 0;
    variable ok : boolean;

    procedure chk(c : boolean; msg : string) is
    begin
      nchk := nchk + 1;
      if not c then nerr := nerr + 1; report "tb_jc_pwr_ctl: " & msg severity error; end if;
    end procedure;
    procedure cyc(n : natural) is
    begin
      for k in 1 to n loop wait until rising_edge(c_aon); end loop;
    end procedure;
    procedure wr(a : natural; v : std_logic_vector(31 downto 0)) is
    begin axil_wr(c_aon, hm, hs, a, v, r); end procedure;
    procedure rd(a : natural) is
    begin axil_rd(c_aon, hm, hs, a, d, r); end procedure;
    procedure cmd(bits : natural) is
    begin wr(R_CMD, KEY & std_logic_vector(to_unsigned(bits, 16))); end procedure;
    procedure cfg(bits : natural) is
    begin wr(R_CFG, KEY & std_logic_vector(to_unsigned(bits, 16))); end procedure;
    function st_bit(v : std_logic_vector(31 downto 0); b : natural) return boolean is
    begin return v(b) = '1'; end function;
    procedure wait_state(bitn : natural; tmo : natural; msg : string) is
      variable k : natural := 0;
    begin
      loop
        rd(R_ST);
        exit when d(bitn) = '1';
        k := k + 1;
        if k > tmo then chk(false, "timeout waiting for " & msg); exit; end if;
      end loop;
    end procedure;
    procedure drain(i : natural) is              -- wait for a ledger to empty (9: the converter)
      variable k : natural := 0;
    begin
      loop
        if i = 9 then exit when k_out = 0; else exit when p_out(i) = 0; end if;
        cyc(1); k := k + 1;
        if k > 5000 then chk(false, "ledger " & integer'image(i) & " never drained"); exit; end if;
      end loop;
    end procedure;
    procedure lstart(a : natural; w : std_logic) is
    begin
      l_addr <= a; l_wr <= w; l_go <= not l_go; wait until rising_edge(c_aon);
    end procedure;
    procedure lwait is
    begin
      wait on l_ack for 100 us;
      chk(l_ack'event, "the loop master was answered");
      d := l_data; r := l_resp;
      wait until rising_edge(c_aon);
    end procedure;
    procedure vsamp(c0, c1 : natural) is
    begin
      vcc_code <= std_logic_vector(to_unsigned(c1, 16)) & std_logic_vector(to_unsigned(c0, 16));
      vcc_new <= "11";
      wait until rising_edge(c_aon);
      vcc_new <= "00";
    end procedure;
  begin
    rst <= '1'; arstn_a <= '0';
    cyc(10);
    rst <= '0'; arstn_a <= '1';
    cyc(40);

    -- T1: reset state
    rd(PG + 0);  chk(d = x"50575243" and r = "00", "ID");
    rd(PG + 4);  chk(d = x"00000001", "VERSION");
    rd(PG + 8);  chk(d(7 downto 0) = x"02" and d(15 downto 8) = x"01" and d(16) = '1'
                     and d(19 downto 17) = "010", "CAPS");
    rd(R_CFG);   chk(d(2 downto 0) = "001", "CFG reset value NEVER_SLEEP=1");
    rd(R_ST);    chk(d(0) = '1' and d(1) = '0' and d(2) = '0' and d(15 downto 12) = x"0", "STATUS reset AWAKE");
    chk(ce_core = '1' and ce_a = '1' and ce_b = '1' and gt_pd = '0' and ext_rstn = '1', "enables high at reset");

    -- T2: SLEEP refused while NEVER_SLEEP
    cmd(1); cyc(WIN + 50);
    rd(R_ST); chk(d(0) = '1' and d(2) = '1' and d(23 downto 16) = x"01", "SLEEP refused: NEVER_SLEEP");
    chk(ce_core = '1' and ce_a = '1' and ce_b = '1', "no gating while NEVER_SLEEP");
    rd(PG + 16#1C#); chk(unsigned(d) = 1, "N_REFUSED 1");

    -- T3: an unkeyed write changes nothing
    wr(R_CFG, x"00000000"); rd(R_CFG); chk(d(0) = '1', "unkeyed CFG write ignored");
    wr(R_CMD, x"00000001"); cyc(WIN + 50);
    rd(PG + 16#1C#); chk(unsigned(d) = 1, "unkeyed SLEEP ignored");
    -- T4: keyed CFG, CLEAR
    cfg(0); rd(R_CFG); chk(d(2 downto 0) = "000", "keyed CFG write NEVER_SLEEP=0");
    cmd(8); rd(R_ST); chk(d(2) = '0' and d(23 downto 16) = x"00", "CLEAR clears ENTRY_REFUSED and cause");

    -- T5: an HBM read with a long latency in flight at SLEEP: refused (HBM)
    p_lat(0) <= 2000;
    p_rd_go(0) <= not p_rd_go(0); cyc(10);
    chk(p_out(0) = 1, "bench: port 0 read outstanding");
    cmd(1); cyc(WIN + 50);
    rd(R_ST); chk(d(0) = '1' and d(2) = '1' and d(3 + 16) = '1', "SLEEP refused: HBM read outstanding");
    chk(ce_core = '1' and ce_a = '1' and ce_b = '1', "no gating with a read outstanding");
    drain(0);
    p_lat(0) <= 20; cmd(8); cyc(30);

    -- T5b: an HBM write with a long latency in flight at SLEEP: refused (HBM)
    p_lat(1) <= 2000;
    p_wr_go(1) <= not p_wr_go(1); cyc(10);
    chk(p_out(1) = 1, "bench: port 1 write outstanding");
    cmd(1); cyc(WIN + 50);
    rd(R_ST); chk(d(0) = '1' and d(2) = '1' and d(3 + 16) = '1', "SLEEP refused: HBM write outstanding");
    chk(ce_core = '1' and ce_a = '1' and ce_b = '1', "no gating with a write outstanding");
    drain(1);
    p_lat(1) <= 20; cmd(8); cyc(30);

    -- T6: a read issued INSIDE the window (WIN-30 cycles after SLEEP), latency beyond its end
    p_lat(1) <= 300;
    cmd(1); cyc(WIN - 30);
    p_rd_go(1) <= not p_rd_go(1); cyc(WIN);
    rd(R_ST); chk(d(0) = '1' and d(2) = '1' and d(3 + 16) = '1', "SLEEP refused: read started inside the window");
    drain(1);
    p_lat(1) <= 20; cmd(8); cyc(30);

    -- T6b: a write inside the window on port 0
    p_lat(0) <= 300;
    cmd(1); cyc(WIN - 30);
    p_wr_go(0) <= not p_wr_go(0); cyc(WIN);
    rd(R_ST); chk(d(2) = '1' and d(3 + 16) = '1', "SLEEP refused: write started inside the window");
    drain(0);
    p_lat(0) <= 20; cmd(8); cyc(30);

    -- T7: the converter (a clk_core <-> aclk_a FIFO) holds a write: refused (CDC)
    k_lat <= 2000;
    k_wr_go <= not k_wr_go; cyc(10);
    chk(k_out = 1, "bench: converter write outstanding");
    cmd(1); cyc(WIN + 50);
    rd(R_ST); chk(d(2) = '1' and d(4 + 16) = '1', "SLEEP refused: converter holds a write");
    chk(ce_core = '1', "no gating with the converter busy");
    drain(9);
    cmd(8); cyc(30);
    -- T7b: a converter write started inside the window
    k_lat <= 300;
    cmd(1); cyc(WIN - 30);
    k_wr_go <= not k_wr_go; cyc(WIN);
    rd(R_ST); chk(d(2) = '1' and d(4 + 16) = '1', "SLEEP refused: converter write inside the window");
    drain(9);
    k_lat <= 20; cmd(8); cyc(30);

    -- T8: card busy
    card_busy <= '1';
    cmd(1); cyc(WIN + 50);
    rd(R_ST); chk(d(2) = '1' and d(2 + 16) = '1', "SLEEP refused: card busy");
    card_busy <= '0'; cmd(8); cyc(30);

    -- T9: a host engine-window read during DRAIN: held, entry refused (HOST), then served OKAY
    n0 := e_n;
    cmd(1); cyc(20);
    rd(16#12040#);
    chk(r = "00" and d = x"00012040", "engine read during DRAIN served OKAY after the refusal");
    rd(R_ST); chk(d(0) = '1' and d(2) = '1' and d(5 + 16) = '1', "SLEEP refused: host access in DRAIN");
    chk(e_n = n0 + 1, "the held read reached the engine exactly once");
    cmd(8); cyc(30);

    -- T10: a loop seam access during DRAIN: held, refused (SEAM), then served
    cmd(1); cyc(20);
    lstart(16#E10#, '0'); lwait;
    chk(r = "00" and d(11 downto 0) = x"E10", "seam read during DRAIN served OKAY after the refusal");
    rd(R_ST); chk(d(2) = '1' and d(6 + 16) = '1', "SLEEP refused: seam access in DRAIN");
    cmd(8); cyc(30);

    -- T10b: a seam read forwarded but not yet accepted (ARREADY late) when SLEEP arrives: the
    -- guard must keep ARVALID up (AXI), the entry is refused (SEAM) and the read completes OKAY
    g_ardly <= 60; g_lat <= 30;
    lstart(16#E20#, '0'); cyc(5);
    cmd(1);
    lwait;
    chk(r = "00" and d(11 downto 0) = x"E20", "a late-accepted seam read completes OKAY across SLEEP");
    rd(R_ST); chk(d(2) = '1' and d(6 + 16) = '1', "SLEEP refused: seam read in flight");
    g_ardly <= 0; g_lat <= 0; cmd(8); cyc(30);

    -- T10d: a seam WRITE forwarded and accepted (AW and W in) whose B is still owed when SLEEP
    -- arrives (B latency beyond the window): the guard must keep it on the pass side (busy), the
    -- entry is refused (SEAM), the B reaches the loop OKAY and nothing is forwarded during hold
    n0 := g_hold; g_blat <= WIN + 100;
    lstart(16#E30#, '1'); cyc(5);
    chk(g_n > 0 and ls.bvalid = '0', "bench: the seam write is in, its B owed");
    cmd(1);
    lwait;
    chk(r = "00", "T10d: a seam write whose B was owed across SLEEP completes OKAY");
    rd(R_ST); chk(d(0) = '1' and d(2) = '1' and d(6 + 16) = '1',
                  "T10d: SLEEP refused: seam write in flight, STATUS=" & to_hstring(d));
    chk(g_hold = n0, "T10d: nothing forwarded to the seam during hold");
    g_blat <= 0; cmd(8); cyc(30);

    -- T10c: an engine read arriving in the LAST cycles of the window (swept): it must either
    -- refuse the entry and be served OKAY, or find the gate closed and get SLVERR; it must
    -- never reach the engine during hold (the e_hold oracle) or with the core stopped (e_bad).
    -- The gate closes after the window AND the token-loop probe (a few cycles), so the sweep
    -- runs from 12 cycles past the window's end back to 6 before it.
    for dd in 0 to 18 loop
      cmd(1);
      loop wait until rising_edge(c_aon); exit when cyc_n >= drain_start + WIN + 12 - dd; end loop;
      rd(16#12100# + 4 * dd);
      chk((r = "00" and unsigned(d) = 16#12100# + 4 * dd) or (r = "10" and unsigned(d) = 0),
          "T10c offset " & integer'image(dd) & ": OKAY with data, or SLVERR");
      loop rd(R_ST); exit when d(0) = '1' or d(1) = '1'; end loop;   -- settled: AWAKE or ASLEEP
      if d(1) = '1' then
        cmd(2); wait_state(0, 400, "AWAKE (T10c)");
      end if;
      cmd(8); cyc(20);
    end loop;
    chk(e_hold = 0 and e_bad = 0, "T10c: end-of-window engine reads never reached the engine in hold");

    rd(PG + 16#24#); acc0 := to_integer(unsigned(d));
    rd(PG + 16#20#); wk0 := to_integer(unsigned(d));
    report "tb_jc_pwr_ctl: T10c gave " & integer'image(acc0) & " SLVERR and " & integer'image(wk0) & " wakes";
    chk(acc0 + wk0 >= 1 and acc0 = wk0, "T10c swept across the closing edge (some offsets slept)");
    cmd(8); cyc(5);

    -- T11: a clean entry. The window is honoured, every enable falls, the clocks stop.
    rd(PG + 16#18#); n0 := to_integer(unsigned(d));
    cmd(1); t0 := now / 8 ns;
    loop rd(R_ST); exit when d(1) = '1'; exit when now / 8 ns > t0 + 4 * WIN; end loop;
    t1 := now / 8 ns;
    chk(d(1) = '1' and d(0) = '0', "ASLEEP after a quiet window, STATUS=" & to_hstring(d));
    chk(t1 - t0 >= WIN, "the window was honoured: " & integer'image(t1 - t0) & " cycles");
    chk(ce_core = '0' and ce_a = '0' and ce_b = '0', "all three enables low when ASLEEP");
    rd(PG + 16#18#); chk(to_integer(unsigned(d)) = n0 + 1, "N_ENTRIES + 1");
    t0 := n_gclk_c; t1 := n_gclk_a; n0 := n_gclk_b;
    cyc(100);
    chk(n_gclk_c = t0 and n_gclk_a = t1 and n_gclk_b = n0, "gated clocks stopped while asleep");
    chk(en_c = '0' and en_a = '0' and en_b = '0', "the modelled BUFGCE enables are off while asleep");

    -- T12: accesses while asleep
    n0 := e_n;
    rd(16#12000#); chk(r = "10" and d = x"00000000", "engine read while asleep: SLVERR");
    wr(16#13004#, x"12345678"); chk(r = "10", "activation-writer write while asleep: SLVERR");
    wr(16#2000C#, x"00000001"); chk(r = "10", "tok CTRL write while asleep: SLVERR");
    chk(e_n = n0, "no guarded access reached the engine side");
    rd(16#2000C#); chk(r = "00" and d = x"0002000C", "tok CTRL read while asleep: forwarded");
    rd(16#20080#); chk(r = "00", "tok LINK_STATUS read while asleep: forwarded");
    wr(16#2007C#, x"00000003"); chk(r = "00", "tok LINK_CTRL write while asleep: forwarded");
    n0 := g_n;
    lstart(16#E00#, '0'); lwait; chk(r = "10", "seam read while asleep: SLVERR");
    lstart(16#E04#, '1'); lwait; chk(r = "10", "seam write while asleep: SLVERR");
    chk(g_n = n0, "no seam access reached the seam");
    rd(R_ST); chk(d(3) = '1' and d(1) = '1', "ACCESS_WHILE_ASLEEP set, still ASLEEP");
    rd(PG + 16#24#); chk(to_integer(unsigned(d)) = acc0 + 5, "N_ACCESS_ASLEEP + 5");
    -- T13: SLEEP while asleep is refused (NOT_AWAKE) and changes nothing
    cmd(1); cyc(5);
    rd(R_ST); chk(d(1) = '1' and d(2) = '1' and d(23 downto 16) = x"02", "SLEEP while asleep: NOT_AWAKE");
    cmd(8); cyc(5);
    rd(R_ST); chk(d(10) = '0', "not DIRTY after a clean entry");
    -- activity on an HBM port while asleep marks the entry DIRTY
    wait until rising_edge(a_aon); ghost(0) <= '1'; wait until rising_edge(a_aon); ghost(0) <= '0';
    cyc(10);
    rd(R_ST); chk(d(10) = '1' and d(1) = '1', "DIRTY after HBM-port activity while asleep");
    cmd(8); cyc(5);
    rd(R_ST); chk(d(10) = '0' and d(8) = '0', "CLEAR clears DIRTY and MON_ERR");

    -- T14: GT power-down while asleep, then WAKE: power_down falls before any enable rises
    cfg(2); cyc(10);
    rd(R_ST); chk(d(5) = '1' and gt_pd = '1', "GT_DOWN with GT_PD_EN while asleep");
    rd(PG + 16#2C#); t0 := to_integer(unsigned(d(23 downto 0)));
    rd(PG + 16#30#); chk(unsigned(d) = 0, "ASLEEP_HI 0");
    chk(t0 > 100, "asleep cycles counted: " & integer'image(t0));
    cmd(2);
    t0 := 0;
    loop
      wait until rising_edge(c_aon);
      t0 := t0 + 1;
      if ce_core = '1' or ce_a = '1' or ce_b = '1' then
        chk(gt_pd = '0', "power_down released before the clocks restart"); exit;
      end if;
      if t0 > 2000 then chk(false, "no enable rose after WAKE"); exit; end if;
    end loop;
    wait_state(0, 200, "AWAKE after WAKE");
    chk(ce_core = '1' and ce_a = '1' and ce_b = '1' and gt_pd = '0', "enables high after WAKE");
    rd(PG + 16#20#); chk(to_integer(unsigned(d)) = wk0 + 1, "N_WAKES + 1");
    t0 := n_gclk_c; t1 := n_gclk_a; cyc(10);
    chk(n_gclk_c > t0 and n_gclk_a > t1, "gated clocks running after WAKE");
    rd(16#12008#); chk(r = "00" and d = x"00012008", "engine read after WAKE: OKAY");
    -- after a wake the masters work again
    p_rd_go(0) <= not p_rd_go(0); cyc(80); chk(p_out(0) = 0, "port 0 read completes after WAKE");

    -- T15: the VCCINT interlock (ILOCK on, no samples: wake refused; fresh good samples: OK)
    cfg(4); cmd(8);
    cmd(1); wait_state(1, 400, "ASLEEP (T15)");
    cmd(2); cyc(40);
    rd(R_ST); chk(d(1) = '1' and d(7) = '1' and d(4) = '0', "WAKE refused: no VCCINT samples");
    rd(PG + 16#28#); chk(unsigned(d) = 1, "N_WAKE_REFUSED 1");
    -- one fresh sample per epoch is not enough (VCC_NFRESH 2)
    for e in 1 to 2 loop vsamp(18300, 18300); cyc(VOK_WIN); end loop;
    rd(R_ST); chk(d(4) = '0', "VCCINT_OK needs two fresh samples per epoch");
    -- a low sample in the epoch spoils it
    for e in 1 to 2 loop vsamp(18300, 18300); cyc(10); vsamp(18000, 18300); cyc(VOK_WIN); end loop;
    rd(R_ST); chk(d(4) = '0', "VCCINT_OK false with a sample under VCC_MIN");
    for e in 1 to 5 loop vsamp(18300, 18300); cyc(20); vsamp(18242, 19000); cyc(VOK_WIN / 2); end loop;
    rd(R_ST); chk(d(4) = '1', "VCCINT_OK with fresh samples >= VCC_MIN");
    rd(PG + 16#34#); chk(d(31) = '1' and unsigned(d(15 downto 0)) = 18242, "VCC SLR0 latest code");
    rd(PG + 16#38#); chk(d(31) = '1' and unsigned(d(15 downto 0)) = 19000, "VCC SLR1 latest code");
    -- T16: OV debounce (3 consecutive > VCC_MAX) and its effect on wake
    vsamp(19138, 18300); vsamp(19138, 18300); cyc(5);
    rd(R_ST); chk(d(6) = '0', "two over-voltage samples: no fault");
    vsamp(18300, 18300); vsamp(19138, 18300); vsamp(19138, 18300); cyc(5);
    rd(R_ST); chk(d(6) = '0', "debounce restarts on a good sample");
    vsamp(19138, 18300); cyc(5);
    rd(R_ST); chk(d(6) = '1', "three consecutive over-voltage samples: OV_FAULT");
    cmd(2); cyc(40);
    rd(R_ST); chk(d(1) = '1' and d(7) = '1', "WAKE refused with OV_FAULT under ILOCK");
    cmd(8); cyc(5);
    rd(R_ST); chk(d(6) = '0' and d(7) = '0', "CLEAR clears OV_FAULT and WAKE_REFUSED");
    for e in 1 to 5 loop vsamp(18300, 18300); cyc(20); vsamp(18300, 18300); cyc(VOK_WIN / 2); end loop;
    cmd(2); wait_state(0, 200, "AWAKE (T16)");
    -- advisory by default: with ILOCK off, OV_FAULT does not block WAKE
    cfg(0);
    for k in 1 to 3 loop vsamp(19500, 18300); end loop;
    cmd(1); wait_state(1, 400, "ASLEEP (T16b)");
    rd(R_ST); chk(d(6) = '1', "OV_FAULT reported");
    cmd(2); wait_state(0, 200, "AWAKE with OV_FAULT, interlock off (advisory)");
    cmd(8);

    -- T17: a stray response sets MON_ERR; SLEEP is refused for it; CLEAR clears it
    cyc(5);                                     -- the CLEAR reaches the aclk_a monitors first
    wait until rising_edge(a_aon); ghost(1) <= '1'; wait until rising_edge(a_aon); ghost(1) <= '0';
    cyc(20);
    rd(R_ST); chk(d(8) = '1', "MON_ERR after a response with nothing outstanding");
    cmd(1); cyc(WIN + 50);
    rd(R_ST); chk(d(2) = '1' and d(7 + 16) = '1', "SLEEP refused: MON_ERR");
    cmd(8); cyc(20);
    rd(R_ST); chk(d(8) = '0', "CLEAR clears MON_ERR");

    -- T17b: a monitor count at its maximum (255 reads in flight) is still consistent; one more
    -- AR handshake is an overflow (MON_ERR, sticky). 255 RLAST handshakes then bring the count
    -- back to 0 and CLEAR clears the flag. Injected at the monitor only.
    wait until rising_edge(a_aon); inj_ar(0) <= '1';
    for k in 1 to 255 loop wait until rising_edge(a_aon); end loop;
    inj_ar(0) <= '0'; cyc(10);
    rd(R_ST); chk(d(8) = '0', "T17b: 255 reads in flight is not a monitor error");
    rd(PG + 16#40#); chk(d(0) = '0', "T17b: the port is not idle with 255 reads in flight");
    wait until rising_edge(a_aon); inj_ar(0) <= '1'; wait until rising_edge(a_aon); inj_ar(0) <= '0';
    cyc(10);
    rd(R_ST); chk(d(8) = '1', "T17b: the 256th read in flight overflows: MON_ERR");
    wait until rising_edge(a_aon); inj_r(0) <= '1';
    for k in 1 to 255 loop wait until rising_edge(a_aon); end loop;
    inj_r(0) <= '0'; cyc(10);
    cmd(8); cyc(20);
    rd(R_ST); chk(d(8) = '0', "T17b: CLEAR clears the overflow");
    rd(PG + 16#40#); chk(d(NA-1 downto 0) = (NA-1 downto 0 => '1'), "T17b: the port is idle again");

    -- T17c: the aclk_a quiet detector's debounce. A single aclk_a cycle of activity (an ARVALID
    -- with no READY) is shorter than a clk_core cycle; QUIET_N holds "not quiet" long enough for
    -- the controller to see it whatever its phase. Four phases across one clk_core period: every
    -- one must refuse the entry (HBM).
    for ph in 0 to 3 loop
      cmd(1); cyc(20);
      for k in 0 to ph loop wait until rising_edge(a_aon); end loop;
      blip(1) <= '1'; wait until rising_edge(a_aon); blip(1) <= '0';
      loop rd(R_ST); exit when d(0) = '1' or d(1) = '1'; end loop;    -- settled
      chk(d(0) = '1' and d(2) = '1' and d(3 + 16) = '1',
          "T17c phase " & integer'image(ph) & ": a one-cycle ARVALID refuses the entry (HBM), STATUS=" & to_hstring(d));
      if d(1) = '1' then cmd(2); wait_state(0, 400, "AWAKE (T17c)"); end if;
      cmd(8); cyc(20);
    end loop;

    -- T18: WAKE_RESET: ext_rstn low RST_DELAY cycles after the command, for RST_WIDTH cycles
    cmd(4);
    t0 := now / 8 ns;
    loop wait until rising_edge(c_aon); exit when ext_rstn = '0' or now / 8 ns > t0 + 4 * RST_DELAY; end loop;
    t1 := now / 8 ns;
    chk(ext_rstn = '0', "WAKE_RESET drives ext_rstn low");
    chk(t1 - t0 >= RST_DELAY - 4 and t1 - t0 <= RST_DELAY + 4,
        "WAKE_RESET delay " & integer'image(t1 - t0));
    t0 := t1;
    loop wait until rising_edge(c_aon); exit when ext_rstn = '1'; end loop;
    t1 := now / 8 ns;
    chk(t1 - t0 = RST_WIDTH, "WAKE_RESET width " & integer'image(t1 - t0));
    -- ... and it is refused while asleep (CMD WAKE_RESET only acts in AWAKE)
    cmd(1); wait_state(1, 400, "ASLEEP (T18)");
    n0 := n_rst_fall;
    cmd(4); cyc(RST_DELAY + RST_WIDTH + 20);
    chk(ext_rstn = '1' and n_rst_fall = n0, "WAKE_RESET ignored while asleep");
    cmd(2); wait_state(0, 200, "AWAKE (T18)");

    -- T20: the token-loop probe (a live run can sit with no seam traffic and the engine idle:
    -- the entry must read the loop's STATUS after the window and refuse while it runs)
    cfg(0); cmd(8); cyc(5);
    -- T20a: the loop running: refused (LOOP, STATUS[28]), exactly one probe read, no gating
    tl_state <= "01"; n0 := tl_n; t0 := n_gclk_c;
    cmd(1); cyc(10);
    chk(tl_n = n0, "T20a: no probe before the window ends");
    wait_state(2, 400, "ENTRY_REFUSED (T20a)");
    chk(d(0) = '1' and d(28) = '1' and d(23 downto 16) = x"00", "T20a: SLEEP refused: LOOP, STATUS=" & to_hstring(d));
    chk(tl_n = n0 + 1, "T20a: exactly one probe read: " & integer'image(tl_n - n0));
    chk(ce_core = '1' and ce_a = '1' and ce_b = '1' and n_gclk_c > t0, "T20a: no gating with the loop running");
    rd(PG + 16#48#); chk(d(1 downto 0) = "01" and d(31 downto 2) = x"0002001" & "00", "T20a: PROBE_DATA " & to_hstring(d));
    rd(PG + 16#4C#); chk(d(31) = '1' and d(1 downto 0) = "00", "T20a: PROBE_RESP " & to_hstring(d));
    cmd(8); cyc(5);
    rd(R_ST); chk(d(28) = '0' and d(2) = '0', "T20a: CLEAR clears the LOOP cause");
    -- T20b: the loop stopped (10): the probe passes, ASLEEP, and only after the window
    tl_state <= "10"; n0 := tl_n;
    cmd(1); t0 := now / 8 ns;
    loop rd(R_ST); exit when d(1) = '1' or d(2) = '1'; exit when now / 8 ns > t0 + 4 * WIN; end loop;
    chk(d(1) = '1' and d(2) = '0', "T20b: ASLEEP with the loop stopped, STATUS=" & to_hstring(d));
    chk(tl_n = n0 + 1, "T20b: one probe read");
    rd(PG + 16#48#); chk(d(1 downto 0) = "10", "T20b: PROBE_DATA " & to_hstring(d));
    cmd(2); wait_state(0, 400, "AWAKE (T20b)");
    -- T20c: the probe answered SLVERR (no loop behind the address): refused (LOOP)
    tl_state <= "00"; tl_resp <= "10"; cmd(8);
    cmd(1); wait_state(2, 400, "ENTRY_REFUSED (T20c)");
    chk(d(0) = '1' and d(28) = '1', "T20c: SLEEP refused on a SLVERR probe, STATUS=" & to_hstring(d));
    chk(ce_core = '1' and ce_a = '1' and ce_b = '1', "T20c: no gating");
    tl_resp <= "00"; cmd(8); cyc(5);
    -- T20d: no answer within PRB_TMO: refused (LOOP); the late answer is dropped and the host
    -- path works afterwards
    tl_lat <= PRB_TMO + 40; n0 := tl_n;
    cmd(1);
    wait until prb_req = '1'; t0 := now / 8 ns;
    wait until prb_req = '0'; t1 := now / 8 ns;
    chk(t1 - t0 >= PRB_TMO - 2 and t1 - t0 <= PRB_TMO + 4, "T20d: probe timeout after " & integer'image(t1 - t0));
    wait_state(2, 400, "ENTRY_REFUSED (T20d)");
    chk(d(0) = '1' and d(28) = '1', "T20d: SLEEP refused on a probe timeout, STATUS=" & to_hstring(d));
    tl_lat <= 0;
    rd(16#12000#); chk(r = "00" and d = x"00012000", "T20d: the host path works after the late answer");
    cmd(8); cyc(5);
    -- T20e: a stale answer is never used. The first probe times out (its word says idle); the
    -- loop starts meanwhile; the next SLEEP's probe must be a FRESH read and refuse.
    tl_lat <= 600; tl_state <= "00"; n0 := tl_n;    -- > PRB_TMO, < PRB_TMO + WIN + PRB_TMO
    cmd(1);
    wait until tl_n = n0 + 1;
    tl_state <= "01"; tl_lat <= 0;
    wait until prb_req = '0';
    cmd(8); cmd(1);                              -- writes: the read channel is still busy
    wait until prb_req = '1';
    chk(tl_n = n0 + 1, "T20e: the first probe is still in flight when the second request rises");
    wait_state(2, 8 * WIN, "ENTRY_REFUSED (T20e)");
    chk(d(0) = '1' and d(28) = '1' and d(1) = '0', "T20e: the stale idle answer was not used, STATUS=" & to_hstring(d));
    chk(tl_n = n0 + 2, "T20e: a fresh probe read: " & integer'image(tl_n - n0));
    chk(ce_core = '1' and ce_a = '1' and ce_b = '1', "T20e: no gating");
    tl_state <= "00"; cmd(8); cyc(5);
    -- T20f: during the probe a host read waits and gets its OWN answer; a token-loop CTRL write
    -- (START) during the probe is held and refuses the entry (HOST), then goes through
    tl_lat <= 30; n0 := tl_n;
    cmd(1);
    wait until prb_req = '1';
    rd(16#20080#); chk(r = "00" and d = x"00020080", "T20f: a host read during the probe gets its own word");
    wait_state(1, 400, "ASLEEP (T20f)");
    chk(tl_n = n0 + 1, "T20f: one probe read");
    cmd(2); wait_state(0, 400, "AWAKE (T20f)");
    tl_lat <= 30; n0 := e_hold;
    cmd(1);
    wait until prb_req = '1';
    wr(16#2000C#, x"00000001");
    chk(r = "00", "T20f: the CTRL write held in the probe went through after the refusal");
    rd(R_ST);
    chk(d(0) = '1' and d(2) = '1' and d(5 + 16) = '1', "T20f: SLEEP refused: CTRL write in the probe, STATUS=" & to_hstring(d));
    tl_lat <= 0; cmd(8); cyc(40);

    -- T19: the guard was checked for latency on every open cycle
    cyc(5);
    chk(guard_lat_chk > 1000, "guard latency checked on " & integer'image(guard_lat_chk) & " cycles");
    chk(guard_lat_bad = 0, "seam guard added latency on " & integer'image(guard_lat_bad) & " open cycles");
    chk(e_bad = 0, "engine-window accesses with the core stopped: " & integer'image(e_bad));
    chk(g_bad = 0, "seam accesses with the core stopped: " & integer'image(g_bad));
    chk(g_vdrop = 0, "the guard withdrew a VALID toward the seam " & integer'image(g_vdrop) & " times");
    chk(e_hold = 0, "guarded engine requests forwarded during hold: " & integer'image(e_hold));
    chk(g_hold = 0, "seam requests forwarded during hold: " & integer'image(g_hold));
    chk(asleep_ce_chk > 100 and asleep_ce_bad = 0,
        "ASLEEP with an enable high on " & integer'image(asleep_ce_bad) & " of " & integer'image(asleep_ce_chk) & " cycles");
    chk(n_ce_fall_bad = 0, "an enable fell with work outstanding (" & integer'image(n_ce_fall_bad) & ")");
    chk(open_en_chk > 1000 and open_en_bad = 0,
        "gate open with a BUFGCE enable off on " & integer'image(open_en_bad) & " of " & integer'image(open_en_chk) & " cycles");

    if nerr = 0 then
      report "PASS: tb_jc_pwr_ctl checks=" & integer'image(nchk) severity note;
    else
      report "FAIL: tb_jc_pwr_ctl errors=" & integer'image(nerr) & " of " & integer'image(nchk)
        severity failure;
    end if;
    done <= true;
    wait;
  end process;
end architecture;
