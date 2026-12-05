-- sim/tb_tok_loop_cont.vhd -- the token loop's CONTINUE mode (2026-12-03, docs/debugging/
-- 2026-12-03_jc-loop-prompt-cache-needs-rtl.md): two jc_tok_top with TOK_CONTINUE (die A role A
-- with host rows, die B role B with link rows, the pair bench's harness), then die A alone.
-- ORACLE (tools/jc/gen_tok_loop_cont_vec.py): a turn run as CONTINUE at S with only the delta in
-- the prompt RAM must give the ids of a FULL run_prompt run of the concatenated sequence, and
-- each die's seam writes must equal that full run's capture from position S on (no SEQ_RESET).
--   C0    VERSION 2, CAPS bit 18, RUN_COUNT counts STARTs, RUN_TAG 0 and HOST_WROTE set after reset
--   R0    a CONTINUE straight after reset is refused (HOST_WROTE: the loop has not defined the
--         seam since reset), though the seam stands at the START_POS asked (review M2)
--   P1    pair turn 1, a START (case 0); RUN_TAG latches the tag written before START, HOST_WROTE
--         clears (review M1, M2)
--   R1/R2 CONTINUE at S2+1 and S2-1: both dies stop CONT_REFUSED, no seam write, nothing moves
--   P2/P3 CONTINUE at S2 and S3 (cases 1, 2): ids and writes equal the full runs'; the refusals
--         before P2 left the held state intact (P2 still matches); P2 latches a new tag, P3 (no
--         tag written) latches 0: a START consumes the written tag
--   A1    START turn 1 again, CONTINUE turn 2 ABORTed after its first id: what each die holds
--         is reported; a CONTINUE at the host's would-be position S3 is refused by both dies;
--         a START then recovers (turn 1 ids), and turn 2 CONTINUEs cleanly again
--   S1-S3 die A alone (ROLE_SINGLE): START, CONTINUE, CONTINUE (cases 3-5), and one refusal
--   H     a host-path write to die A's seam after S3 (run_prompt's path; it moves no position)
--         sets HOST_WROTE and the CONTINUE at the held position is refused; a START clears it and
--         a CONTINUE is then accepted again (H2) (review M2)
--   RST   a loop reset with the seam's state kept: RUN_COUNT and RUN_TAG read 0 (H2's continue
--         latched a non-zero tag first), HOST_WROTE is set, and the CONTINUE at the seam's own
--         position is refused (review M1, M2)
--   E2    a seam whose TOK_POS disagrees with SEQ_POS is refused (the engine's own counter)
--   E1    a seam left with STATUS ERR (an ENGINE_ERR run) is refused even at its own position
--   HG    a GO that never completes (ENGINE_TIMEOUT at 2) leaves the seam BUSY at 2 with SEQ_POS =
--         TOK_POS = 2: the CONTINUE at 2 is refused on BUSY alone (review M3)
-- CONT => false builds the loop as before 2026-12-03: this bench must then FAIL (the levers-off
-- arm, sim/mutants/tok_loop_cont.json row G0).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.axil_bfm_pkg.all;
use work.tok_loop_pkg.all;
use work.tok_loop_tb_pkg.all;
use work.jc_link_pkg.all;

entity tb_tok_loop_cont is
  generic(VEC : string := "tok_loop_cont_vec.txt"; CONT : boolean := true);
end entity;

architecture sim of tb_tok_loop_cont is
  constant N : positive := 4096;
  signal clk, uclk : std_logic := '0';
  signal rst : std_logic := '1';
  signal ma, mb : axil_m2s_t := AXIL_M2S_IDLE;
  signal sa, sb : axil_s2m_t;
  type seam_bus is record
    awaddr, araddr : std_logic_vector(11 downto 0);
    awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready : std_logic;
    wdata, rdata : std_logic_vector(31 downto 0);
    wstrb : std_logic_vector(3 downto 0);
    bresp, rresp : std_logic_vector(1 downto 0);
  end record;
  signal qa, qb : seam_bus;
  signal a_tx, b_rx : std_logic_vector(63 downto 0);
  signal a_txl, a_txv, a_txr, b_rxl, b_rxv, chan_up : std_logic;
  signal nbeats : natural;
  signal ev_a, ev_b : std_logic;
  signal ad_a, ad_b : std_logic_vector(11 downto 0);
  signal dd_a, dd_b : std_logic_vector(31 downto 0);
  signal arm : std_logic := '0';
  signal case_sel : natural := 0;
  signal ea, eb, nwa, nwb : natural;
  signal enda, endb : boolean;
  signal cpa, cpb : natural;            -- each seam's own position (cur_pos)
  signal ferr_a : integer := -1;        -- seam A: the GO at this position ends in ERR
  signal tpst_a : std_logic := '0';     -- seam A: TOK_POS reads cur_pos + 1
  signal fhang_a : integer := -1;       -- seam A: the GO at this position never completes
  signal mh : axil_m2s_t := AXIL_M2S_IDLE;   -- die A's host path to its seam (run_prompt's)
  signal sh : axil_s2m_t;
  -- the bench's own host-path writes are not the loop's: kept from die A's trace checker and
  -- counted here instead (each must reach the seam)
  signal hmute : boolean := false;
  signal ev_a_chk : std_logic;
  signal hwn : natural := 0;
begin
  clk <= not clk after 2.5 ns;
  uclk <= not uclk after 3.1 ns;

  top_a : entity work.jc_tok_top
    generic map(N_EMBD => N, NLANES => 1, HAS_GATHER => false, TXPOL_MASK => 0, TOK_CONTINUE => CONT)
    port map(aclk => clk, arst => rst,
             s_host_awaddr => mh.awaddr(11 downto 0), s_host_awvalid => mh.awvalid, s_host_awready => sh.awready,
             s_host_wdata => mh.wdata, s_host_wstrb => mh.wstrb, s_host_wvalid => mh.wvalid, s_host_wready => sh.wready,
             s_host_bresp => sh.bresp, s_host_bvalid => sh.bvalid, s_host_bready => mh.bready,
             s_host_araddr => mh.araddr(11 downto 0), s_host_arvalid => mh.arvalid, s_host_arready => sh.arready,
             s_host_rdata => sh.rdata, s_host_rresp => sh.rresp, s_host_rvalid => sh.rvalid, s_host_rready => mh.rready,
             m_seam_awaddr => qa.awaddr, m_seam_awvalid => qa.awvalid, m_seam_awready => qa.awready,
             m_seam_wdata => qa.wdata, m_seam_wstrb => qa.wstrb, m_seam_wvalid => qa.wvalid, m_seam_wready => qa.wready,
             m_seam_bresp => qa.bresp, m_seam_bvalid => qa.bvalid, m_seam_bready => qa.bready,
             m_seam_araddr => qa.araddr, m_seam_arvalid => qa.arvalid, m_seam_arready => qa.arready,
             m_seam_rdata => qa.rdata, m_seam_rresp => qa.rresp, m_seam_rvalid => qa.rvalid, m_seam_rready => qa.rready,
             s_ctl_awaddr => ma.awaddr(15 downto 0), s_ctl_awvalid => ma.awvalid, s_ctl_awready => sa.awready,
             s_ctl_wdata => ma.wdata, s_ctl_wstrb => ma.wstrb, s_ctl_wvalid => ma.wvalid, s_ctl_wready => sa.wready,
             s_ctl_bresp => sa.bresp, s_ctl_bvalid => sa.bvalid, s_ctl_bready => ma.bready,
             s_ctl_araddr => ma.araddr(15 downto 0), s_ctl_arvalid => ma.arvalid, s_ctl_arready => sa.arready,
             s_ctl_rdata => sa.rdata, s_ctl_rresp => sa.rresp, s_ctl_rvalid => sa.rvalid, s_ctl_rready => ma.rready,
             m_hbm_araddr => open, m_hbm_arlen => open, m_hbm_arsize => open, m_hbm_arburst => open,
             m_hbm_arvalid => open, m_hbm_arready => '0', m_hbm_rdata => (others => '0'), m_hbm_rresp => "00",
             m_hbm_rlast => '0', m_hbm_rvalid => '0', m_hbm_rready => open,
             user_clk => uclk, m_axis_tx_tdata => a_tx, m_axis_tx_tkeep => open, m_axis_tx_tlast => a_txl,
             m_axis_tx_tvalid => a_txv, m_axis_tx_tready => a_txr,
             s_axis_rx_tdata => (others => '0'), s_axis_rx_tkeep => (others => '1'), s_axis_rx_tlast => '0',
             s_axis_rx_tvalid => '0', tx_channel_up => '1', rx_channel_up => '0', gt_pll_lock => '1',
             gtg_locked => '1', init_clk => clk, aur_reset_pb => open, aur_pma_init => open,
             aur_tx_polarity => open);
  seam_a : entity work.seam_beh_model
    generic map(N_EMBD => N)
    port map(clk => clk, rst => rst, awaddr => qa.awaddr, awvalid => qa.awvalid, awready => qa.awready,
             wdata => qa.wdata, wvalid => qa.wvalid, wready => qa.wready, bresp => qa.bresp,
             bvalid => qa.bvalid, bready => qa.bready, araddr => qa.araddr, arvalid => qa.arvalid,
             arready => qa.arready, rdata => qa.rdata, rresp => qa.rresp, rvalid => qa.rvalid,
             rready => qa.rready, wr_ev => ev_a, wr_addr => ad_a, wr_data => dd_a, cur_pos_o => cpa,
             f_err_pos => ferr_a, f_hang_pos => fhang_a, f_tokpos_stuck => tpst_a);

  top_b : entity work.jc_tok_top
    generic map(N_EMBD => N, NLANES => 1, HAS_GATHER => false, TXPOL_MASK => 0, TOK_CONTINUE => CONT)
    port map(aclk => clk, arst => rst,
             s_host_awaddr => (others => '0'), s_host_awvalid => '0', s_host_awready => open,
             s_host_wdata => (others => '0'), s_host_wstrb => "1111", s_host_wvalid => '0', s_host_wready => open,
             s_host_bresp => open, s_host_bvalid => open, s_host_bready => '1',
             s_host_araddr => (others => '0'), s_host_arvalid => '0', s_host_arready => open,
             s_host_rdata => open, s_host_rresp => open, s_host_rvalid => open, s_host_rready => '1',
             m_seam_awaddr => qb.awaddr, m_seam_awvalid => qb.awvalid, m_seam_awready => qb.awready,
             m_seam_wdata => qb.wdata, m_seam_wstrb => qb.wstrb, m_seam_wvalid => qb.wvalid, m_seam_wready => qb.wready,
             m_seam_bresp => qb.bresp, m_seam_bvalid => qb.bvalid, m_seam_bready => qb.bready,
             m_seam_araddr => qb.araddr, m_seam_arvalid => qb.arvalid, m_seam_arready => qb.arready,
             m_seam_rdata => qb.rdata, m_seam_rresp => qb.rresp, m_seam_rvalid => qb.rvalid, m_seam_rready => qb.rready,
             s_ctl_awaddr => mb.awaddr(15 downto 0), s_ctl_awvalid => mb.awvalid, s_ctl_awready => sb.awready,
             s_ctl_wdata => mb.wdata, s_ctl_wstrb => mb.wstrb, s_ctl_wvalid => mb.wvalid, s_ctl_wready => sb.wready,
             s_ctl_bresp => sb.bresp, s_ctl_bvalid => sb.bvalid, s_ctl_bready => mb.bready,
             s_ctl_araddr => mb.araddr(15 downto 0), s_ctl_arvalid => mb.arvalid, s_ctl_arready => sb.arready,
             s_ctl_rdata => sb.rdata, s_ctl_rresp => sb.rresp, s_ctl_rvalid => sb.rvalid, s_ctl_rready => mb.rready,
             m_hbm_araddr => open, m_hbm_arlen => open, m_hbm_arsize => open, m_hbm_arburst => open,
             m_hbm_arvalid => open, m_hbm_arready => '0', m_hbm_rdata => (others => '0'), m_hbm_rresp => "00",
             m_hbm_rlast => '0', m_hbm_rvalid => '0', m_hbm_rready => open,
             user_clk => uclk, m_axis_tx_tdata => open, m_axis_tx_tkeep => open, m_axis_tx_tlast => open,
             m_axis_tx_tvalid => open, m_axis_tx_tready => '1',
             s_axis_rx_tdata => b_rx, s_axis_rx_tkeep => (others => '1'), s_axis_rx_tlast => b_rxl,
             s_axis_rx_tvalid => b_rxv, tx_channel_up => '1', rx_channel_up => chan_up, gt_pll_lock => '1',
             gtg_locked => '1', init_clk => clk, aur_reset_pb => open, aur_pma_init => open,
             aur_tx_polarity => open);
  seam_b : entity work.seam_beh_model
    generic map(N_EMBD => N)
    port map(clk => clk, rst => rst, awaddr => qb.awaddr, awvalid => qb.awvalid, awready => qb.awready,
             wdata => qb.wdata, wvalid => qb.wvalid, wready => qb.wready, bresp => qb.bresp,
             bvalid => qb.bvalid, bready => qb.bready, araddr => qb.araddr, arvalid => qb.arvalid,
             arready => qb.arready, rdata => qb.rdata, rresp => qb.rresp, rvalid => qb.rvalid,
             rready => qb.rready, wr_ev => ev_b, wr_addr => ad_b, wr_data => dd_b, cur_pos_o => cpb);

  chan : entity work.jc_link_chan_model
    generic map(W => 2, LAT => 8)
    port map(clk => uclk, s_tdata => a_tx, s_tlast => a_txl, s_tvalid => a_txv, s_tready => a_txr,
             m_tdata => b_rx, m_tlast => b_rxl, m_tvalid => b_rxv, chan_up => chan_up, down => '0',
             rx_down => '0', flip_beat => -1, flip_bit => 3, drop_beat => -1, nbeats => nbeats);

  ev_a_chk <= '0' when hmute else ev_a;
  hw_count : process(clk)
  begin
    if rising_edge(clk) then
      if hmute and ev_a = '1' then hwn <= hwn + 1; end if;
    end if;
  end process;
  chk_a : entity work.seam_trace_chk
    generic map(VEC => VEC, DIE => 0)
    port map(clk => clk, arm => arm, case_sel => case_sel, wr_ev => ev_a_chk, wr_addr => ad_a,
             wr_data => dd_a, errs => ea, at_end => enda, n_writes => nwa);
  chk_b : entity work.seam_trace_chk
    generic map(VEC => VEC, DIE => 1)
    port map(clk => clk, arm => arm, case_sel => case_sel, wr_ev => ev_b, wr_addr => ad_b,
             wr_data => dd_b, errs => eb, at_end => endb, n_writes => nwb);

  host : process
    variable V : vec_t := load_vec(VEC);
    variable resp : std_logic_vector(1 downto 0);
    variable d, da, db, xexp : std_logic_vector(31 downto 0);
    variable row : row16_arr(0 to N - 1);
    variable e, c, polls, credit, relayed, nw0a, nw0b, ka, kb : natural := 0;
    variable pc : natural;                -- the pair chain's first case; the single chain's is pc + 3
    variable hk : natural := 0;
    -- what a refusal's error registers must show: the seam's SEQ_POS in ERR_INFO (a position
    -- refusal), STATUS ERR or BUSY in ERR_STATUS, or STATUS bit 19 HOST_WROTE
    constant K_SEQPOS : natural := 0;
    constant K_ERR : natural := 1;
    constant K_BUSY : natural := 2;
    constant K_HOST : natural := 3;
    procedure chk(ok : boolean; msg : string) is
    begin
      c := c + 1;
      if not ok then e := e + 1; report "tb_tok_loop_cont: " & msg severity error; end if;
    end procedure;
    procedure wa(a : natural; x : std_logic_vector(31 downto 0)) is
    begin
      axil_wr(clk, ma, sa, a, x, resp); chk(resp = "00", "die A write OKAY");
    end procedure;
    procedure wb(a : natural; x : std_logic_vector(31 downto 0)) is
    begin
      axil_wr(clk, mb, sb, a, x, resp); chk(resp = "00", "die B write OKAY");
    end procedure;
    procedure ra(a : natural; x : out std_logic_vector(31 downto 0)) is
    begin
      axil_rd(clk, ma, sa, a, x, resp);
    end procedure;
    procedure rb(a : natural; x : out std_logic_vector(31 downto 0)) is
    begin
      axil_rd(clk, mb, sb, a, x, resp);
    end procedure;
    -- run_prompt's path into die A's seam (jc_seam_mux's host side)
    procedure wh(a : natural; x : std_logic_vector(31 downto 0)) is
    begin
      axil_wr(clk, mh, sh, a, x, resp); chk(resp = "00", "die A host-path seam write OKAY (the loop does not own it)");
    end procedure;
    procedure host_bit(single : boolean; want_a, want_b : std_logic; tag : string) is
    begin
      ra(TL_STATUS, da); chk(da(ST_BIT_HOST_WROTE) = want_a, tag & ": die A HOST_WROTE " & std_logic'image(want_a));
      if not single then
        rb(TL_STATUS, db); chk(db(ST_BIT_HOST_WROTE) = want_b, tag & ": die B HOST_WROTE " & std_logic'image(want_b));
      end if;
    end procedure;
    procedure tags(want : std_logic_vector(31 downto 0); single : boolean; tag : string) is
    begin
      ra(TL_RUN_TAG, d); chk(d = want, tag & ": die A RUN_TAG");
      if not single then rb(TL_RUN_TAG, d); chk(d = want, tag & ": die B RUN_TAG"); end if;
    end procedure;
    function reason(st : std_logic_vector(31 downto 0)) return natural is
    begin
      return to_integer(unsigned(st(15 downto 8)));
    end function;
    -- the configuration of case k at start position s (s = the case's own S unless a test
    -- asks for a wrong one); single = die A alone
    procedure setup(k, s : natural; single : boolean) is
    begin
      if single then
        wa(TL_ROLE, u32(ROLE_SINGLE)); wa(TL_ROW_SRC, u32(SRC_HOST));
      else
        wa(TL_ROLE, u32(ROLE_A)); wa(TL_ROW_SRC, u32(SRC_HOST));
        wb(TL_PROMPT_LEN, u32(V.cs(k).plen)); wb(TL_MAX_NEW, u32(V.cs(k).max_new));
        wb(TL_STOP_ID0, x"FFFFFFFF"); wb(TL_ROLE, u32(ROLE_B)); wb(TL_ROW_SRC, u32(SRC_LINK));
        wb(TL_TMO_LINK, u32(400000)); wb(TL_START_POS, u32(s)); wb(TL_PROMPT_ADDR, u32(0));
        for j in 0 to V.cs(k).plen - 1 loop wb(TL_PROMPT_DATA, u32(V.ints(V.cs(k).p0 + j))); end loop;
      end if;
      wa(TL_PROMPT_LEN, u32(V.cs(k).plen)); wa(TL_MAX_NEW, u32(V.cs(k).max_new));
      wa(TL_STOP_ID0, x"FFFFFFFF"); wa(TL_RESEND_CAP, u32(3)); wa(TL_LINK_CREDIT, u32(0));
      wa(TL_START_POS, u32(s)); wa(TL_PROMPT_ADDR, u32(0));
      for j in 0 to V.cs(k).plen - 1 loop wa(TL_PROMPT_DATA, u32(V.ints(V.cs(k).p0 + j))); end loop;
    end procedure;
    -- one run of case k; cont = CTRL CONTINUE with START; abort_at > 0 ABORTs both dies once
    -- that many ids have been relayed (pair) or drained (single)
    procedure run(k : natural; is_cont, single : boolean; abort_at : natural := 0) is
      variable ctl : natural;
      variable aborted : boolean := false;
    begin
      case_sel <= k; arm <= '1'; wait until rising_edge(clk); arm <= '0';
      credit := 0; relayed := 0; polls := 0;
      ctl := 1; if is_cont then ctl := 1 + 2 ** CTRL_BIT_CONTINUE; end if;
      if not single then wb(TL_CTRL, u32(ctl)); end if;
      wa(TL_CTRL, u32(ctl));
      loop
        ra(TL_STATUS, da);
        if single then db := x"00000002"; else rb(TL_STATUS, db); end if;
        exit when da(1 downto 0) = "10" and db(1 downto 0) = "10";
        if da(2) = '1' then                                       -- A: NEED_ROW
          ra(TL_ROW_TOK, d); synth_row(to_integer(unsigned(d)), row, xexp);
          wa(TL_ROW_EXP, xexp); wa(TL_ROW_ADDR, u32(0));
          for j in 0 to N - 1 loop wa(TL_ROW_DATA, x"0000" & row(j)); end loop;
          wa(TL_CTRL, u32(8));
        end if;
        if single then
          ra(TL_OUT_COUNT, d); relayed := to_integer(unsigned(d));
        else
          rb(TL_LINK_CONSUMED, d);                                -- credit relay (plan D3)
          if to_integer(unsigned(d)) /= credit then credit := to_integer(unsigned(d)); wa(TL_LINK_CREDIT, d); end if;
          rb(TL_OUT_COUNT, d);                                    -- token relay (spec 1b.5)
          while relayed < to_integer(unsigned(d)) loop
            wb(TL_OUT_ADDR, u32(relayed)); rb(TL_OUT_DATA, xexp);
            wa(TL_NEXT_TOKEN, xexp); relayed := relayed + 1;
          end loop;
        end if;
        if abort_at > 0 and not aborted and relayed >= abort_at then
          wa(TL_CTRL, u32(2)); if not single then wb(TL_CTRL, u32(2)); end if;
          aborted := true;
        end if;
        polls := polls + 1;
        assert polls < 400000 report "tb_tok_loop_cont: run never ended" severity failure;
      end loop;
    end procedure;
    procedure check_ids(k : natural; single : boolean; tag : string) is
    begin
      if single then ra(TL_N_GEN, d); else rb(TL_N_GEN, d); end if;
      chk(to_integer(unsigned(d)) = V.cs(k).n_ids, tag & ": id count " & integer'image(to_integer(unsigned(d))));
      if single then wa(TL_OUT_ADDR, u32(0)); else wb(TL_OUT_ADDR, u32(0)); end if;
      for j in 0 to V.cs(k).n_ids - 1 loop
        if single then ra(TL_OUT_DATA, d); else rb(TL_OUT_DATA, d); end if;
        chk(to_integer(unsigned(d)) = V.ints(V.cs(k).i0 + j),
            tag & ": id " & integer'image(j) & " = " & integer'image(to_integer(unsigned(d))) &
            ", the full run of the concatenated sequence gave " & integer'image(V.ints(V.cs(k).i0 + j)));
      end loop;
      wait until rising_edge(clk);
      chk(enda and (single or endb), tag & ": every seam write of the full run's suffix was made");
    end procedure;
    procedure both_reason(r : natural; single : boolean; tag : string) is
    begin
      ra(TL_STATUS, da); chk(reason(da) = r, tag & ": die A stops " & integer'image(r) & ", got " & integer'image(reason(da)));
      if not single then
        rb(TL_STATUS, db); chk(reason(db) = r, tag & ": die B stops " & integer'image(r) & ", got " & integer'image(reason(db)));
      end if;
    end procedure;
    -- a CONTINUE at s (not the held position) must be refused by every die before any seam write
    procedure refuse(k, s : natural; single : boolean; tag : string; kind : natural := K_SEQPOS) is
      variable pa0, pb0 : natural;
    begin
      pa0 := cpa; pb0 := cpb; nw0a := nwa; nw0b := nwb;
      setup(k, s, single); run(k, true, single);
      both_reason(R_CONT_REFUSED, single, tag);
      if kind = K_SEQPOS then
        ra(TL_ERR_INFO, d);
        chk(to_integer(unsigned(d)) = pa0, tag & ": die A's ERR_INFO is its seam's SEQ_POS");
      elsif kind = K_ERR then
        ra(TL_ERR_STATUS, d); chk(d(2) = '1', tag & ": die A's ERR_STATUS is the seam STATUS with ERR");
      elsif kind = K_BUSY then
        ra(TL_ERR_STATUS, d);
        chk(d(1) = '1' and d(2) = '0', tag & ": die A's ERR_STATUS is the seam STATUS with BUSY (no ERR)");
      else
        ra(TL_STATUS, d); chk(d(ST_BIT_HOST_WROTE) = '1', tag & ": die A's STATUS shows HOST_WROTE");
      end if;
      ra(TL_N_GEN, d); chk(unsigned(d) = 0, tag & ": die A generated nothing");
      wait until rising_edge(clk);
      chk(nwa = nw0a and nwb = nw0b, tag & ": no seam write on either die");
      chk(cpa = pa0 and cpb = pb0, tag & ": neither seam moved");
    end procedure;
  begin
    pc := V.n_cases;
    for k in V.n_cases - 1 downto 0 loop if V.cs(k).pair and V.cs(k).spos = 0 then pc := k; end if; end loop;
    chk(pc + 5 < V.n_cases and not V.cs(pc + 3).pair and V.cs(pc + 3).spos = 0
        and V.cs(pc + 1).spos > 0 and V.cs(pc + 2).spos > V.cs(pc + 1).spos,
        "the vectors carry a pair chain then a single chain of three turns");
    for k in 1 to 5 loop wait until rising_edge(clk); end loop;
    rst <= '0';
    for k in 1 to 20 loop wait until rising_edge(clk); end loop;
    -- C0: the bitstream says it can continue
    ra(TL_VERSION, d); chk(unsigned(d) = TL_VERSION_CONT, "C0: VERSION reads 2");
    rb(TL_VERSION, d); chk(unsigned(d) = TL_VERSION_CONT, "C0: die B VERSION reads 2");
    ra(TL_CAPS, d); chk(d(CAPS_BIT_CONTINUE) = '1', "C0: CAPS bit 18 (CONTINUE)");
    ra(TL_RUN_COUNT, d); chk(unsigned(d) = 0, "C0: RUN_COUNT 0 after reset");
    tags(x"00000000", false, "C0");
    host_bit(false, '1', '1', "C0 (reset sets HOST_WROTE)");
    -- R0: the seam stands at 0 and the loop asks for 0, but nothing since reset defined it
    refuse(pc + 3, 0, true, "R0", K_HOST);
    -- P1: turn 1, a START, with a tag
    wa(TL_RUN_TAG, x"A5A50001"); wb(TL_RUN_TAG, x"A5A50001");
    setup(pc, 0, false); run(pc, false, false);
    both_reason(R_MAX_NEW, false, "P1"); check_ids(pc, false, "P1");
    ra(TL_RUN_COUNT, d); chk(unsigned(d) = 2, "P1: die A RUN_COUNT 2 (R0 counted)");
    rb(TL_RUN_COUNT, d); chk(unsigned(d) = 1, "P1: die B RUN_COUNT 1");
    tags(x"A5A50001", false, "P1");
    host_bit(false, '0', '0', "P1 (a START clears HOST_WROTE)");
    chk(cpa = V.cs(pc + 1).spos and cpb = V.cs(pc + 1).spos, "P1: both seams stand at S2 (the last id is never fed)");
    -- R1, R2: a host that lost count is refused, and the refusal leaves the held state intact
    refuse(pc + 1, V.cs(pc + 1).spos + 1, false, "R1");
    refuse(pc + 1, V.cs(pc + 1).spos - 1, false, "R2");
    ra(TL_RUN_COUNT, d); chk(unsigned(d) = 4, "R2: RUN_COUNT counts the refused STARTs too");
    -- P2, P3: the continuations
    wa(TL_RUN_TAG, x"5A5A0002"); wb(TL_RUN_TAG, x"5A5A0002");
    setup(pc + 1, V.cs(pc + 1).spos, false); run(pc + 1, true, false);
    both_reason(R_MAX_NEW, false, "P2"); check_ids(pc + 1, false, "P2");
    tags(x"5A5A0002", false, "P2");
    ra(TL_START_POS, d); chk(to_integer(unsigned(d)) = V.cs(pc + 1).spos, "P2: START_POS reads back");
    ra(TL_FRAMES_SENT, d);
    chk(to_integer(unsigned(d)) = V.cs(pc + 1).plen + V.cs(pc + 1).n_ids - 1, "P2: one frame per position of this run");
    rb(TL_FRAMES_GOOD, d);
    chk(to_integer(unsigned(d)) = V.cs(pc + 1).plen + V.cs(pc + 1).n_ids - 1, "P2: every frame good");
    rb(TL_SEQPOS_BAD, d); chk(unsigned(d) = 0, "P2: no frame refused");
    ra(TL_POS, d);
    chk(to_integer(unsigned(d)) = V.cs(pc + 2).spos - 1, "P2: POS ends at the last fed position");
    setup(pc + 2, V.cs(pc + 2).spos, false); run(pc + 2, true, false);
    both_reason(R_MAX_NEW, false, "P3"); check_ids(pc + 2, false, "P3");
    tags(x"00000000", false, "P3 (no tag written: the START consumed P2's)");
    -- A1: ABORT mid-continuation
    setup(pc, 0, false); run(pc, false, false);
    both_reason(R_MAX_NEW, false, "A1 restart"); check_ids(pc, false, "A1 restart");
    setup(pc + 1, V.cs(pc + 1).spos, false); run(pc + 1, true, false, 1);
    both_reason(R_ABORT, false, "A1");
    rb(TL_OUT_ADDR, d); wb(TL_OUT_ADDR, u32(0)); rb(TL_OUT_DATA, d);
    chk(to_integer(unsigned(d)) = V.ints(V.cs(pc + 1).i0), "A1: the id before the ABORT is the reference's");
    wait until rising_edge(clk);
    ka := cpa; kb := cpb;
    report "tb_tok_loop_cont: A1: after ABORT die A's seam holds positions 0.." & integer'image(ka - 1) &
           ", die B's 0.." & integer'image(kb - 1) & " (the host's would-be position is " &
           integer'image(V.cs(pc + 2).spos) & ")" severity note;
    chk(ka < V.cs(pc + 2).spos and kb < V.cs(pc + 2).spos, "A1: neither die reached the would-be position");
    chk(ka >= V.cs(pc + 1).spos + V.cs(pc + 1).plen and kb >= V.cs(pc + 1).spos + V.cs(pc + 1).plen,
        "A1: both dies hold the whole delta (the ABORT came after the first id)");
    chk(ea = 0 and eb = 0, "A1: what the aborted run wrote is a prefix of the full run's writes");
    refuse(pc + 2, V.cs(pc + 2).spos, false, "A1 refuse");
    setup(pc, 0, false); run(pc, false, false);
    both_reason(R_MAX_NEW, false, "A1 recover"); check_ids(pc, false, "A1 recover");
    setup(pc + 1, V.cs(pc + 1).spos, false); run(pc + 1, true, false);
    both_reason(R_MAX_NEW, false, "A1 continue"); check_ids(pc + 1, false, "A1 continue");
    -- S1-S3: die A alone
    setup(pc + 3, 0, true); run(pc + 3, false, true);
    both_reason(R_MAX_NEW, true, "S1"); check_ids(pc + 3, true, "S1");
    refuse(pc + 4, V.cs(pc + 4).spos + 3, true, "S-R");
    setup(pc + 4, V.cs(pc + 4).spos, true); run(pc + 4, true, true);
    both_reason(R_MAX_NEW, true, "S2"); check_ids(pc + 4, true, "S2");
    setup(pc + 5, V.cs(pc + 5).spos, true); run(pc + 5, true, true);
    both_reason(R_MAX_NEW, true, "S3"); check_ids(pc + 5, true, "S3");
    host_bit(true, '0', '0', "S3");
    -- H: run_prompt's host path writes die A's seam (N_STEP 1: no position moves); the held
    -- position is still right, and the CONTINUE there is refused on HOST_WROTE alone
    hk := hwn; hmute <= true; wh(SM_N_STEP, u32(1));
    for k in 1 to 4 loop wait until rising_edge(clk); end loop;
    hmute <= false;
    chk(hwn - hk = 1, "H: the host-path write reached die A's seam");
    host_bit(true, '1', '0', "H");
    refuse(pc + 5, cpa, true, "H", K_HOST);
    -- H2: a START (SEQ_RESET read-backs pass) clears it; the next turn CONTINUEs again
    setup(pc + 3, 0, true); run(pc + 3, false, true);
    both_reason(R_MAX_NEW, true, "H2 restart"); check_ids(pc + 3, true, "H2 restart");
    host_bit(true, '0', '0', "H2");
    -- a tag on the H2 continue, so RST below sees a latched non-zero tag cleared (not a 0 kept)
    wa(TL_RUN_TAG, x"C3C3A003");
    setup(pc + 4, V.cs(pc + 4).spos, true); run(pc + 4, true, true);
    both_reason(R_MAX_NEW, true, "H2 continue"); check_ids(pc + 4, true, "H2 continue");
    tags(x"C3C3A003", true, "H2 continue");
    -- RST: the loop is reset, the seam keeps its state (seam_beh_model's rst clears no position)
    ka := cpa;
    rst <= '1'; for k in 1 to 5 loop wait until rising_edge(clk); end loop;
    rst <= '0'; for k in 1 to 20 loop wait until rising_edge(clk); end loop;
    chk(cpa = ka, "RST: the seam kept its position");
    ra(TL_RUN_COUNT, d); chk(unsigned(d) = 0, "RST: RUN_COUNT 0 after reset");
    tags(x"00000000", true, "RST");
    host_bit(true, '1', '1', "RST");
    refuse(pc + 5, cpa, true, "RST", K_HOST);
    -- E2: TOK_POS (the engine's own position) disagrees with SEQ_POS: refused
    setup(pc + 3, 0, true); run(pc + 3, false, true);
    both_reason(R_MAX_NEW, true, "E2 restart"); check_ids(pc + 3, true, "E2 restart");
    tpst_a <= '1';
    refuse(pc + 5, cpa, true, "E2");
    tpst_a <= '0';
    -- E1: a run that ended in ENGINE_ERR at position 2 leaves the seam's ERR set; a CONTINUE at
    -- the seam's own position 2 is refused on it (the GO the mutant would make succeeds here,
    -- since the fault is removed first)
    ferr_a <= 2;
    setup(pc + 3, 0, true); run(pc + 3, false, true);
    both_reason(R_ENGINE_ERR, true, "E1 setup");
    ferr_a <= -1;
    wait until rising_edge(clk);
    chk(cpa = 2, "E1: the seam stands at 2 after the failed GO");
    refuse(pc + 4, 2, true, "E1", K_ERR);
    -- HG: the GO at 2 never completes; ENGINE_TIMEOUT leaves the seam BUSY at 2 (SEQ_POS = TOK_POS
    -- = 2, no ERR); the CONTINUE at 2 is refused on BUSY alone. Last: the seam stays hung.
    -- E1 left the seam's ERR set, which a SEQ_RESET does not clear (only a GO does): run_prompt's
    -- way out, one host-path GO at the seam's own position (the fault is gone, so it completes)
    hk := hwn; hmute <= true; wh(SM_SEQ_POS, u32(2)); wh(SM_N_STEP, u32(1)); wh(SM_CTRL, u32(CTRL_GO));
    for k in 1 to 400 loop wait until rising_edge(clk); end loop;
    hmute <= false;
    chk(hwn - hk = 3, "HG: the three host-path writes reached die A's seam");
    chk(cpa = 3, "HG: the host-path GO completed (the seam stands at 3)");
    fhang_a <= 2; wa(TL_TMO_ENGINE, u32(4000));
    setup(pc + 3, 0, true); run(pc + 3, false, true);
    both_reason(R_ENGINE_TIMEOUT, true, "HG setup");
    wait until rising_edge(clk);
    chk(cpa = 2, "HG: the seam stands at 2 with the GO still running");
    refuse(pc + 4, 2, true, "HG", K_BUSY);
    e := e + ea + eb;
    if e = 0 then
      report "PASS: tb_tok_loop_cont checks=" & integer'image(c) severity note;
    else
      report "FAIL: tb_tok_loop_cont errors=" & integer'image(e) severity failure;
    end if;
    std.env.finish;
  end process;
end architecture;
