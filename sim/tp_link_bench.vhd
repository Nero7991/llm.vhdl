-- sim/tp_link_bench.vhd -- two rtl/tp_link.vhd instances (die 0 = A, die 1 = B) over
-- sim/tp_link_chan_model.vhd lanes (TP spec 2026-12-02 phase 2a; plan tplink-plan.md). Not a gate
-- row itself: sim/tb_tp_link.vhd (SUITE 0, one lane each way, fault cases), tb_tp_link_2l.vhd
-- (SUITE 1, two lanes each way: skew, striping, one lane dead) and tb_tp_link_full.vhd (SUITE 2,
-- the spec's 2,048 B chunks and timers) instantiate it.
--
-- Oracle (independent of the DUT and of the sender's buffer): each die's sequencer model fills
-- message m from a PRBS-31 seeded by (epoch, XID key, die) (sim/tp_link_tb_pkg.vhd) and, on the
-- receive side, regenerates the PEER's stream from the XID it waits on and compares every word
-- read back through tp_link's RX port, plus the exponent and residual CRC.
-- Sentinels: every case refuses a run in which fewer messages were delivered and verified than it
-- sent (and the bench refuses a total of zero); every fault case refuses a run in which its
-- injector did not fire (bursts, drops, ACK drops, downs, replays counted by the channel model).
-- CHECK_MASK (attribution controls, sim/mutate_tp_link.sh): bit 0 payload/exponent oracle,
-- bit 1 the RTO-expiry (resend thrash) bound of the down cases, bit 2 the heartbeat checks (C4's
-- "no RTO expiry" and C1's heartbeat counter), bit 3 the ordering check of the allocated-duplicate re-ACK case, bit 4
-- the down case's "no RTO expiry at all" (missing chunks resent at re-up, not after T_RTO),
-- bit 5 the ARGX checks (the pair's value against the PRBS of its key and the stale-ARGX case),
-- bit 6 the skipped-step case's "ordinal error latched" check, bit 7 C15's "no RTO expiry" (a resent
-- chunk's RTO runs from the end of its resend), bit 8 D6's ARGX same-cycle oracle.
-- TP phase 3 (Task 3, 2026-12-05): the DUTs run with N_EXCH = 2*NBLK (the ordinal check is on in
-- every case and every case refuses a latched ord_err), every word read back is also checked in
-- its half of rd_beat, and in ARGX mode (sq_ax) the slot-2 step of each position goes as an ARGX
-- pair (value, index, exponent from the PRBS of (epoch, key, die)) instead of a 1-chunk message.
-- 2026-12-05 ('U' audit track, tp1-ledger.md):
--   C9's down is FORCED to cut a frame: from C9 cycle 500, the first DATA header beat die A sends on
--   TX lane 0 raises B's RX-only down on that lane (rxdn(0)) for 300 cycles, so the rest of that
--   frame is cut whatever the random draws (SENTINEL: the forced cut fired).  Before, C9's cut came
--   only from the periodic schedule meeting a frame in flight, which moved with timing (A1 under the
--   no-heartbeat mutant M4 saw cut=0 on 57c2881f).
--   D6 (SUITE 1, NL >= 2): ARGX frames built by the bench (header, CRC trailer) are driven straight
--   into die B's RX lanes (die A's channel outputs to B are muxed out for the case), beat-aligned so
--   two or three lanes' trailers land in the SAME cycle: different keys both ways, equal keys, keys
--   at the latched one.  Oracle: the old lane-ordered rule, computed here: lane l is taken iff its
--   key is above the latched key (if any) and above every lower lane's ARGX key that cycle; the
--   latched pair is the highest taken lane's.  Compared with c_argx_rx (taken count), c_rx_dup
--   (refused per lane) and argx_rx_* (the latched key, value, index, exponent): CHECK_MASK bit 8.
--   SENTINEL (always on): every injected frame was decided, all in ONE cycle, no CRC failure.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.tp_link_pkg.all;
use work.tp_link_tb_pkg.all;
use work.jc_link_pkg.all;

entity tp_link_bench is
  generic(
    NAME   : string := "tb_tp_link";
    SUITE  : natural := 0;
    NL     : positive := 1;
    CB     : positive := 32;
    NCH    : positive := 5;
    LAT0   : positive := 8;
    LAT1   : positive := 40;
    THB    : natural := 64;
    TRTO   : natural := 500;
    SOAK   : natural := 0;           -- extra messages in the soak case
    LONGDN : natural := 0;           -- 1: add the two 50 ms downs (12.5M cycles, ~10 min)
    CHECK_MASK : natural := 511;
    RSID       : natural := 1);      -- 1: the per-cycle resend-cause identity check (2026-12-10); 0 = off
end entity;

architecture sim of tp_link_bench is
  constant W    : positive := 2;
  constant NBLK : positive := 2;
  constant NC2  : positive := 2 * NL;
  constant MAXM : positive := 128;
  subtype lbus is std_logic_vector(NL*32*W-1 downto 0);
  subtype lvec is std_logic_vector(NL-1 downto 0);
  subtype cnl is tp_u32_arr(0 to NL-1);
  subtype chist is tp_u32_arr(0 to 8*NL-1);
  subtype c8 is tp_u32_arr(0 to 7);
  type lbus2 is array (0 to 1) of lbus;
  type lvec2 is array (0 to 1) of lvec;
  type cnl2 is array (0 to 1) of cnl;
  type chist2 is array (0 to 1) of chist;
  type c82 is array (0 to 1) of c8;
  type sl2 is array (0 to 1) of std_logic;
  type u32_2 is array (0 to 1) of unsigned(31 downto 0);
  type w32_2 is array (0 to 1) of std_logic_vector(31 downto 0);
  type w8_2 is array (0 to 1) of std_logic_vector(7 downto 0);
  type u16_2 is array (0 to 1) of unsigned(15 downto 0);
  type u4_2 is array (0 to 1) of unsigned(3 downto 0);
  type w24_2 is array (0 to 1) of std_logic_vector(23 downto 0);
  type nat2 is array (0 to 1) of natural;
  type natm is array (0 to MAXM-1) of natural;
  type natm2 is array (0 to 1) of natm;
  type nat_c is array (0 to NC2-1) of natural;
  type real_c is array (0 to NC2-1) of real;
  type pos_c is array (0 to NC2-1) of positive;

  function lat_of(l : natural) return positive is
  begin
    if l = 0 then return LAT0; else return LAT1; end if;
  end function;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal run_start : std_logic := '0';
  signal epoch : std_logic_vector(7 downto 0) := x"01";
  signal t_hb, t_rto, t_fat : u32_2 := (others => (others => '0'));
  signal tx_free, fill_we, msg_ready, tx_idle, rx_done, rx_release : sl2 := (others => '0');
  signal fatal, peer_abort, proto_err : sl2;
  signal fill_addr, rd_addr : u16_2 := (others => (others => '0'));
  signal fill_data, msg_exp, msg_rcrc, rx_exp, rx_rcrc, rd_data : w32_2 := (others => (others => '0'));
  type w64_2 is array (0 to 1) of std_logic_vector(32*W-1 downto 0);
  type w16_2 is array (0 to 1) of std_logic_vector(15 downto 0);
  signal rd_beat : w64_2;
  signal argx_send, argx_acked, argx_rx_valid, ord_err : sl2 := (others => '0');
  signal argx_key, argx_rx_key, k_oer, k_axt, k_axr : u32_2 := (others => (others => '0'));
  signal argx_val, argx_idx, argx_rx_val, argx_rx_idx : w32_2 := (others => (others => '0'));
  signal argx_exp, argx_rx_exp : w16_2 := (others => (others => '0'));
  type w8_c is array (0 to 2*NL-1) of std_logic_vector(7 downto 0);
  signal cap_typ : w8_c := (others => x"D1");
  signal sq_ax : sl2 := (others => '0');
  signal sq_skip : nat2 := (others => natural'high);
  signal sq_nax, sq_axmis : nat2 := (others => 0);
  signal msg_key, rx_key, fatal_key : u32_2 := (others => (others => '0'));
  signal msg_nchunk : u4_2 := (others => (others => '0'));
  signal fatal_txbm, fatal_rxbm : w8_2;
  signal fatal_lanes : w24_2;
  signal tx_tdata, rx_tdata : lbus2 := (others => (others => '0'));
  -- the channel models' outputs; die B's RX inputs take the bench's injector instead while inj_on
  signal ch_tdata : lbus2 := (others => (others => '0'));
  signal ch_tlast, ch_tvalid : lvec2 := (others => (others => '0'));
  signal inj_on : std_logic := '0';
  signal inj_tdata : lbus := (others => '0');
  signal inj_tlast, inj_tvalid : lvec := (others => '0');
  signal tx_tlast, tx_tvalid, tx_tready, tx_up, rx_tlast, rx_tvalid, rx_up : lvec2 := (others => (others => '0'));
  signal k_txf, k_txd, k_txr, k_txa, k_txfl, k_rxf, k_rxc, k_rxm, k_rxd, k_rxs : cnl2;
  signal k_dnh : chist2;
  signal k_exh : c82;
  signal k_rto, k_hb, k_fo, k_pro, k_tcu, k_mtx, k_mrx, k_exm : u32_2;
  -- LINK DIAG resend causes (rtl/tp_link.vhd c_rs_*) and the identity monitor's tallies
  signal q_rs1, q_rs2, q_rs3, q_rs4 : u32_2;
  signal rsid_bad, rsid_seen : natural := 0;
  -- channel controls, index d*NL + l = die d's TX lane l
  signal p_burst, p_drop, p_ackdrop : real_c := (others => 0.0);
  signal burst_max : pos_c := (others => 8);
  signal ack_win, data_win, rxdn, fulldn, cap_req, rep_req : std_logic_vector(0 to NC2-1) := (others => '0');
  signal n_frames, n_burst, n_drop, n_ackdrop, n_cut, n_rep, n_dn : nat_c;
  -- sequencer models
  signal go : sl2 := (others => '0');
  signal kill : std_logic := '0';
  signal sq_n, sq_dly, sq_rel : nat2 := (others => 0);
  signal sq_ep : natural := 1;
  signal sq_done : sl2 := (others => '1');
  signal sq_deliv, sq_mism : nat2 := (others => 0);
  signal rdy_cyc, rxd_cyc, rel_cyc : natm2 := (others => (others => 0));
  signal idle_cyc : nat2 := (others => 0);
  signal cyc : natural := 0;
begin
  clk <= not clk after 4 ns;                         -- 125 MHz clk_core
  process(clk) begin if rising_edge(clk) then cyc <= cyc + 1; end if; end process;

  rx_tdata(0) <= ch_tdata(0); rx_tlast(0) <= ch_tlast(0); rx_tvalid(0) <= ch_tvalid(0);
  rx_tdata(1) <= inj_tdata when inj_on = '1' else ch_tdata(1);
  rx_tlast(1) <= inj_tlast when inj_on = '1' else ch_tlast(1);
  rx_tvalid(1) <= inj_tvalid when inj_on = '1' else ch_tvalid(1);

  -- RESEND-CAUSE IDENTITY (2026-12-10, docs/debugging/2026-12-10_tp-rx-reinit.md): on every cycle,
  -- each die's c_rs_rto + c_rs_fo + c_rs_reup + c_rs_drop equals the sum of its c_tx_resent (the
  -- identity jc_tp3.py prints as `unattributed=`; ~99.6% of resends on jccard_x1 silicon).  Both
  -- sides are registered from the same cycle's variables, so they must agree on every cycle, not
  -- only at the end of a case.  rsid_seen: cycles on which some resend had been counted (the check
  -- was exercised with a nonzero sum).
  rsid_mon : process(clk)
    variable t, u : natural;
  begin
    if rising_edge(clk) then
      for d in 0 to 1 loop
        t := 0;
        for l in 0 to NL-1 loop t := t + to_integer(k_txr(d)(l)); end loop;
        u := to_integer(q_rs1(d)) + to_integer(q_rs2(d)) + to_integer(q_rs3(d)) + to_integer(q_rs4(d));
        if t /= u then rsid_bad <= rsid_bad + 1; end if;
        if t > 0 then rsid_seen <= rsid_seen + 1; end if;
      end loop;
    end if;
  end process;

  gen_die : for d in 0 to 1 generate
    dut : entity work.tp_link
      generic map(W => W, N_TX => NL, N_RX => NL, NCHUNK => NCH, CHUNK_BEATS => CB, NBUF => 2,
                  N_EXCH => 2 * NBLK)
      port map(
        clk => clk, rst => rst, run_start => run_start, epoch => epoch,
        t_hb => t_hb(d), t_rto => t_rto(d), t_fatal => t_fat(d),
        tx_free => tx_free(d), fill_we => fill_we(d), fill_addr => fill_addr(d),
        fill_data => fill_data(d), msg_ready => msg_ready(d), msg_key => msg_key(d),
        msg_nchunk => msg_nchunk(d), msg_exp => msg_exp(d), msg_rcrc => msg_rcrc(d),
        tx_idle => tx_idle(d), rx_key => rx_key(d), rx_done => rx_done(d), rx_exp => rx_exp(d),
        rx_rcrc => rx_rcrc(d), rd_addr => rd_addr(d), rd_data => rd_data(d),
        rx_release => rx_release(d), rd_beat => rd_beat(d),
        argx_send => argx_send(d), argx_key => argx_key(d), argx_val => argx_val(d),
        argx_idx => argx_idx(d), argx_exp => argx_exp(d), argx_acked => argx_acked(d),
        argx_rx_valid => argx_rx_valid(d), argx_rx_key => argx_rx_key(d),
        argx_rx_val => argx_rx_val(d), argx_rx_idx => argx_rx_idx(d), argx_rx_exp => argx_rx_exp(d),
        ord_err => ord_err(d), c_ord_err => k_oer(d), c_argx_tx => k_axt(d), c_argx_rx => k_axr(d),
        tx_tdata => tx_tdata(d), tx_tlast => tx_tlast(d), tx_tvalid => tx_tvalid(d),
        tx_tready => tx_tready(d), tx_up => tx_up(d),
        rx_tdata => rx_tdata(d), rx_tlast => rx_tlast(d), rx_tvalid => rx_tvalid(d), rx_up => rx_up(d),
        fatal => fatal(d), peer_abort => peer_abort(d), proto_err => proto_err(d),
        fatal_key => fatal_key(d), fatal_txbm => fatal_txbm(d), fatal_rxbm => fatal_rxbm(d),
        fatal_lanes => fatal_lanes(d),
        c_tx_frames => k_txf(d), c_tx_data => k_txd(d), c_tx_resent => k_txr(d),
        c_tx_acks => k_txa(d), c_tx_falls => k_txfl(d),
        c_rx_falls => k_rxf(d), c_rx_crc => k_rxc(d), c_rx_commit => k_rxm(d),
        c_rx_dup => k_rxd(d), c_rx_stale => k_rxs(d), c_rx_dnhist => k_dnh(d),
        c_rto => k_rto(d), c_hb => k_hb(d), c_failover => k_fo(d), c_proto => k_pro(d),
        c_third_cu => k_tcu(d), c_msg_tx => k_mtx(d), c_msg_rx => k_mrx(d), c_ex_max => k_exm(d),
        c_ex_hist => k_exh(d),
        c_rs_rto => q_rs1(d), c_rs_fo => q_rs2(d), c_rs_reup => q_rs3(d), c_rs_drop => q_rs4(d));

    gen_lane : for l in 0 to NL-1 generate
      ch : entity work.tp_link_chan_model
        generic map(W => W, LAT => lat_of(l), MAXB => CB + 5, S1 => 17 + 7 * (d * NL + l), S2 => 23 + 11 * (d * NL + l))
        port map(
          clk => clk,
          s_tdata => tx_tdata(d)(32*W*(l+1)-1 downto 32*W*l), s_tlast => tx_tlast(d)(l),
          s_tvalid => tx_tvalid(d)(l), s_tready => tx_tready(d)(l),
          m_tdata => ch_tdata(1-d)(32*W*(l+1)-1 downto 32*W*l), m_tlast => ch_tlast(1-d)(l),
          m_tvalid => ch_tvalid(1-d)(l),
          tx_up => tx_up(d)(l), rx_up => rx_up(1-d)(l),
          p_burst => p_burst(d*NL+l), p_drop => p_drop(d*NL+l), p_ackdrop => p_ackdrop(d*NL+l),
          burst_max => burst_max(d*NL+l), ack_win => ack_win(d*NL+l), data_win => data_win(d*NL+l),
          rx_down => rxdn(d*NL+l), full_down => fulldn(d*NL+l),
          cap_req => cap_req(d*NL+l), rep_req => rep_req(d*NL+l), cap_typ => cap_typ(d*NL+l),
          n_frames => n_frames(d*NL+l), n_burst => n_burst(d*NL+l), n_drop => n_drop(d*NL+l),
          n_ackdrop => n_ackdrop(d*NL+l), n_cut => n_cut(d*NL+l), n_rep => n_rep(d*NL+l),
          n_dn => n_dn(d*NL+l));
    end generate;

    -- the die's sequencer model: drain message m into TX, name it on RX, wait, verify, release
    seq : process
      variable killed, ok : boolean;
      variable st : std_logic_vector(30 downto 0);
      variable wd : std_logic_vector(31 downto 0);
      variable key : unsigned(31 downto 0);
      variable nc, nw, deliv, mism, mm, nax, axm, bmm : natural;
      procedure tk is
      begin
        wait until rising_edge(clk);
        if kill = '1' then killed := true; end if;
      end procedure;
    begin
      sq_done(d) <= '1';
      loop
        wait on go(d);
        killed := false; deliv := 0; mism := 0; nax := 0; axm := 0; bmm := 0;
        sq_done(d) <= '0';
        for i in 1 to sq_dly(d) loop tk; exit when killed; end loop;
        for m in 0 to sq_n(d) - 1 loop
          exit when killed;
          key := tpb_key(m, NBLK); nc := tpb_nchunk(m, NBLK, NCH); nw := nc * CB * W;
          if m = sq_skip(d) then next; end if;                -- the skipped-step case
          if sq_ax(d) = '1' and (m mod (2 * NBLK + 1)) = 2 * NBLK then
            -- the argmax step as an ARGX pair: send ours, wait for the peer's of the same key
            while argx_acked(d) /= '1' and not killed loop tk; end loop;
            exit when killed;
            argx_key(d) <= key; argx_val(d) <= tpb_exp(sq_ep, key, d + 30);
            argx_idx(d) <= tpb_rcrc(sq_ep, key, d + 30);
            argx_exp(d) <= tpb_exp(sq_ep, key, d + 40)(15 downto 0);
            argx_send(d) <= '1'; rdy_cyc(d)(m mod MAXM) <= cyc;
            tk;
            argx_send(d) <= '0'; nax := nax + 1;
            while not (argx_rx_valid(d) = '1' and argx_rx_key(d) = key) and not killed loop tk; end loop;
            exit when killed;
            rxd_cyc(d)(m mod MAXM) <= cyc;
            mm := 0;
            if argx_rx_val(d) /= tpb_exp(sq_ep, key, 1 - d + 30) then mm := mm + 1; end if;
            if argx_rx_idx(d) /= tpb_rcrc(sq_ep, key, 1 - d + 30) then mm := mm + 1; end if;
            if argx_rx_exp(d) /= tpb_exp(sq_ep, key, 1 - d + 40)(15 downto 0) then mm := mm + 1; end if;
            deliv := deliv + 1; axm := axm + mm;        -- the pair's values: the bit-5 oracle
            next;
          end if;
          while tx_free(d) /= '1' and not killed loop tk; end loop;
          exit when killed;
          st := tpb_seed(sq_ep, key, d);
          for a in 0 to nw - 1 loop
            tpb_next(st, wd);
            fill_we(d) <= '1'; fill_addr(d) <= to_unsigned(a, 16); fill_data(d) <= wd;
            tk;
          end loop;
          fill_we(d) <= '0';
          msg_key(d) <= key; msg_nchunk(d) <= to_unsigned(nc, 4);
          msg_exp(d) <= tpb_exp(sq_ep, key, d); msg_rcrc(d) <= tpb_rcrc(sq_ep, key, d);
          msg_ready(d) <= '1'; rdy_cyc(d)(m mod MAXM) <= cyc;
          tk;
          msg_ready(d) <= '0'; rx_key(d) <= key;
          tk; tk;
          while rx_done(d) /= '1' and not killed loop tk; end loop;
          exit when killed;
          rxd_cyc(d)(m mod MAXM) <= cyc;
          mm := 0;
          if rx_exp(d) /= tpb_exp(sq_ep, key, 1 - d) then mm := mm + 1; end if;
          if rx_rcrc(d) /= tpb_rcrc(sq_ep, key, 1 - d) then mm := mm + 1; end if;
          st := tpb_seed(sq_ep, key, 1 - d);           -- the PEER's stream, regenerated
          for a in 0 to nw + 1 loop
            if a < nw then rd_addr(d) <= to_unsigned(a, 16); end if;
            tk;
            if a >= 2 then
              tpb_next(st, wd);
              if rd_data(d) /= wd then mm := mm + 1; end if;
              -- the same word in its half of the beat port (phase 3's 64-bit read)
              if rd_beat(d)(32*((a-2) mod W)+31 downto 32*((a-2) mod W)) /= wd then bmm := bmm + 1; end if;
            end if;
          end loop;
          if mm = 0 then deliv := deliv + 1; else mism := mism + mm; end if;
          for i in 1 to sq_rel(d) loop tk; exit when killed; end loop;
          rx_release(d) <= '1'; rel_cyc(d)(m mod MAXM) <= cyc;
          tk;
          rx_release(d) <= '0';
        end loop;
        while tx_idle(d) /= '1' and not killed loop tk; end loop;
        idle_cyc(d) <= cyc;
        sq_deliv(d) <= deliv; sq_mism(d) <= mism + bmm; sq_nax(d) <= nax; sq_axmis(d) <= axm;
        sq_done(d) <= '1';
      end loop;
    end process;
  end generate;

  main : process
    variable e, c, tot_msgs, tot_faults, ncase : natural := 0;
    variable to_hit : boolean;
    variable t0, nexp : natural;
    variable s1, s2, s3 : natural;

    procedure chk(ok : boolean; msg : string) is
    begin
      c := c + 1;
      if not ok then e := e + 1; report NAME & ": " & msg severity error; end if;
    end procedure;
    procedure tick(n : natural) is
    begin
      for k in 1 to n loop wait until rising_edge(clk); end loop;
    end procedure;
    function sum(a : tp_u32_arr) return natural is
      variable s : natural := 0;
    begin
      for i in a'range loop s := s + to_integer(a(i)); end loop;
      return s;
    end function;
    function csum(a : nat_c) return natural is
      variable s : natural := 0;
    begin
      for i in a'range loop s := s + a(i); end loop;
      return s;
    end function;
    variable b_burst, b_drop, b_ack, b_cut, b_rep, b_frames, b_dn : natural := 0;
    impure function i_dn return natural is begin return csum(n_dn) - b_dn; end function;
    impure function i_burst return natural is begin return csum(n_burst) - b_burst; end function;
    impure function i_drop return natural is begin return csum(n_drop) - b_drop; end function;
    impure function i_ack return natural is begin return csum(n_ackdrop) - b_ack; end function;
    impure function i_cut return natural is begin return csum(n_cut) - b_cut; end function;
    impure function i_rep return natural is begin return csum(n_rep) - b_rep; end function;
    impure function i_frames return natural is begin return csum(n_frames) - b_frames; end function;
    procedure faults_off is
    begin
      p_burst <= (others => 0.0); p_drop <= (others => 0.0); p_ackdrop <= (others => 0.0);
      ack_win <= (others => '0'); data_win <= (others => '0'); rxdn <= (others => '0');
      fulldn <= (others => '0'); cap_req <= (others => '0'); rep_req <= (others => '0');
    end procedure;
    procedure timers(hb0, hb1, rto0, rto1, f0, f1 : natural) is
    begin
      t_hb(0) <= to_unsigned(hb0, 32); t_hb(1) <= to_unsigned(hb1, 32);
      t_rto(0) <= to_unsigned(rto0, 32); t_rto(1) <= to_unsigned(rto1, 32);
      t_fat(0) <= to_unsigned(f0, 32); t_fat(1) <= to_unsigned(f1, 32);
    end procedure;
    procedure start_run(ep_n : natural) is
    begin
      epoch <= std_logic_vector(to_unsigned(ep_n, 8)); sq_ep <= ep_n;
      run_start <= '1'; tick(1); run_start <= '0'; tick(2);
      b_burst := csum(n_burst); b_drop := csum(n_drop); b_ack := csum(n_ackdrop);
      b_cut := csum(n_cut); b_rep := csum(n_rep); b_frames := csum(n_frames); b_dn := csum(n_dn);
    end procedure;
    procedure go_both(n, dly0, dly1, rel0, rel1 : natural) is
    begin
      sq_n <= (n, n); sq_dly <= (dly0, dly1); sq_rel <= (rel0, rel1);
      tick(1);
      go(0) <= not go(0); go(1) <= not go(1);
      tick(2);
    end procedure;
    procedure wait_done(maxc : natural; tmo : out boolean) is
    begin
      tmo := true;
      for k in 1 to maxc loop
        wait until rising_edge(clk);
        if sq_done(0) = '1' and sq_done(1) = '1' then tmo := false; exit; end if;
      end loop;
    end procedure;
    procedure stop_seqs is
    begin
      kill <= '1'; tick(4);
      for k in 1 to 100000 loop
        exit when sq_done(0) = '1' and sq_done(1) = '1';
        tick(1);
      end loop;
      kill <= '0'; tick(2);
    end procedure;
    -- the checks every delivering case makes, and the per-case line
    procedure finish_case(cname : string; n : natural; tmo : boolean; fault_need : boolean) is
      variable fl : natural;
    begin
      ncase := ncase + 1;
      fl := i_burst + i_drop + i_cut + i_rep + i_dn;
      report NAME & " " & cname & ": delivered A=" & integer'image(sq_deliv(0)) & " B=" & integer'image(sq_deliv(1))
        & " of " & integer'image(n) & " mism=" & integer'image(sq_mism(0) + sq_mism(1))
        & " | injected burst=" & integer'image(i_burst) & " drop=" & integer'image(i_drop)
        & " ackdrop=" & integer'image(i_ack) & " cut=" & integer'image(i_cut)
        & " replay=" & integer'image(i_rep) & " downs=" & integer'image(i_dn) & " frames=" & integer'image(i_frames)
        & " | crc=" & integer'image(sum(k_rxc(0)) + sum(k_rxc(1)))
        & " dup=" & integer'image(sum(k_rxd(0)) + sum(k_rxd(1)))
        & " stale=" & integer'image(sum(k_rxs(0)) + sum(k_rxs(1)))
        & " resent=" & integer'image(sum(k_txr(0)) + sum(k_txr(1)))
        & " rto=" & integer'image(to_integer(k_rto(0)) + to_integer(k_rto(1)))
        & " hb=" & integer'image(to_integer(k_hb(0)) + to_integer(k_hb(1)))
        & " failover=" & integer'image(to_integer(k_fo(0)) + to_integer(k_fo(1)))
        & " rxfalls=" & integer'image(sum(k_rxf(0)) + sum(k_rxf(1)))
        & " exmax=" & integer'image(to_integer(k_exm(0))) & "/" & integer'image(to_integer(k_exm(1)))
        & " proto=" & integer'image(to_integer(k_pro(0)) + to_integer(k_pro(1)))
        & " fatal=" & std_logic'image(fatal(0)) & std_logic'image(fatal(1))
        severity note;
      chk(not tmo, cname & " finished before its deadline (timeout: stuck or too slow)");
      chk(sq_deliv(0) = n and sq_deliv(1) = n, cname & " every message delivered and verified both ways");
      if (CHECK_MASK mod 2) = 1 then
        chk(sq_mism(0) = 0 and sq_mism(1) = 0, cname & " payload, exponent and residual CRC match the PRBS regenerated from the XID");
      end if;
      if (CHECK_MASK / 32) mod 2 = 1 then
        chk(sq_axmis(0) = 0 and sq_axmis(1) = 0, cname & " ARGX value, index and exponent match the PRBS of the peer's key");
        chk(to_integer(k_axr(0)) = sq_nax(1) and to_integer(k_axr(1)) = sq_nax(0),
            cname & " each die accepted exactly the ARGX pairs the peer sent");
      end if;
      chk(ord_err(0) = '0' and ord_err(1) = '0', cname & " no exchange ordinal error latched");
      chk(proto_err(0) = '0' and proto_err(1) = '0', cname & " no protocol error latched");
      chk(k_tcu(0) = 0 and k_tcu(1) = 0, cname & " no third key while a complete buffer was unreleased");
      chk(fatal(0) = '0' and fatal(1) = '0' and peer_abort(0) = '0' and peer_abort(1) = '0',
          cname & " no fatal, no abort");
      chk(to_integer(k_mtx(0)) = n - sq_nax(0) and to_integer(k_mtx(1)) = n - sq_nax(1)
          and to_integer(k_mrx(0)) = n - sq_nax(1) and to_integer(k_mrx(1)) = n - sq_nax(0),
          cname & " message counters: n sent-and-acked, n received-and-released (ARGX steps apart)");
      if fault_need then
        chk(fl + i_ack > 0, cname & " SENTINEL: the fault injector fired");
        tot_faults := tot_faults + fl + i_ack;
      end if;
      tot_msgs := tot_msgs + sq_deliv(0) + sq_deliv(1);
    end procedure;
    procedure basic_case(cname : string; n : natural; maxc : natural; fault_need : boolean) is
      variable tmo : boolean;
    begin
      go_both(n, 0, 0, 0, 0);
      wait_done(maxc, tmo);
      if tmo then stop_seqs; end if;
      tick(4 * LAT1 + 200);                           -- trailing ACKs land
      finish_case(cname, n, tmo, fault_need);
    end procedure;
    -- one down event on channel ci (die d's TX lane l = d*NL + l)
    procedure thrash_check(cname : string; ndowns : natural) is
      variable r : natural;
    begin
      r := to_integer(k_rto(0)) + to_integer(k_rto(1));
      report NAME & " " & cname & ": resend thrash count (RTO expiries) = " & integer'image(r)
        & ", bound " & integer'image(ndowns * 2 * NCH) & " (" & integer'image(ndowns) & " downs x NBUF x C)" severity note;
      if (CHECK_MASK / 2) mod 2 = 1 then
        chk(r <= ndowns * 2 * NCH, cname & " RTO expiries within NBUF*C per down (timers frozen while down)");
      end if;
    end procedure;
    variable tmo : boolean;
    variable hit : boolean;
    -- C9's forced cut
    variable fc_st, fc_t : natural := 0;
    variable fc_inf : boolean := false;
    -- D6: ARGX frames injected into die B's RX lanes, all trailers in one cycle
    type d6_k is array (0 to 2) of natural;
    variable m_lv : boolean := false;                 -- the oracle's latched pair
    variable m_lk : unsigned(31 downto 0) := (others => '0');
    variable m_val, m_idx : std_logic_vector(31 downto 0) := (others => '0');
    variable m_exp : std_logic_vector(15 downto 0) := (others => '0');
    procedure d6_set(sname : string; nv : natural; kp : d6_k; sn : natural) is
      type hdr8 is array (0 to 7) of std_logic_vector(31 downto 0);
      type hdrs is array (0 to 2) of hdr8;
      variable h : hdrs;
      variable crc : std_logic_vector(31 downto 0);
      variable bt : std_logic_vector(32*W-1 downto 0);
      variable kk : unsigned(31 downto 0);
      variable tkn : boolean;
      variable taken : natural;
      variable e_dup : tp_u32_arr(0 to 2) := (others => (others => '0'));
      variable a0, r0, c0, a1, r1, c1, nchg, dsum : natural;
      variable rd0, rd1 : tp_u32_arr(0 to NL-1);
      variable w5 : std_logic_vector(31 downto 0);
      variable taken_l : std_logic_vector(0 to 2);
    begin
      -- the frames: header words per tp_link_pkg (ARGX: w0 type, epoch, exponent; w1 key; w5 magic
      -- and every RX lane up; w6 value; w7 index)
      w5 := (others => '0'); w5(31 downto 24) := TP_MAGIC8;
      for i in 0 to NL-1 loop w5(tp_upbit(i)) := '1'; end loop;
      for l in 0 to nv-1 loop
        kk := tpb_key(kp(l) * (2 * NBLK + 1) + 2 * NBLK, NBLK);     -- an ARGX key of position kp(l)
        h(l)(0) := TP_T_ARGX & std_logic_vector(to_unsigned(sq_ep, 8))
                   & std_logic_vector(to_unsigned(16#E000# + 16 * sn + l, 16));
        h(l)(1) := std_logic_vector(kk);
        h(l)(2) := (others => '0'); h(l)(3) := (others => '0'); h(l)(4) := (others => '0');
        h(l)(5) := w5;
        h(l)(6) := std_logic_vector(to_unsigned(16#5A000000# + 16 * sn + l, 32));
        h(l)(7) := std_logic_vector(to_unsigned(16#1D000000# + 16 * sn + l, 32));
      end loop;
      -- the old lane-ordered rule, as the oracle
      taken := 0; taken_l := (others => '0');
      for l in 0 to nv-1 loop
        kk := unsigned(h(l)(1));
        tkn := not (m_lv and kk <= m_lk);
        for j in 0 to nv-1 loop
          if j < l and kk <= unsigned(h(j)(1)) then tkn := false; end if;
        end loop;
        if tkn then taken := taken + 1; taken_l(l) := '1'; else e_dup(l) := to_unsigned(1, 32); end if;
      end loop;
      for l in 0 to nv-1 loop
        if taken_l(l) = '1' then
          m_lv := true; m_lk := unsigned(h(l)(1)); m_val := h(l)(6); m_idx := h(l)(7);
          m_exp := h(l)(0)(15 downto 0);
        end if;
      end loop;
      -- drive: every lane's beats in the same cycles (HB header beats, then the trailer)
      a0 := to_integer(k_axr(1)); c0 := sum(k_rxc(1)); rd0 := k_rxd(1);
      for b in 0 to TP_HDR_WORDS / W loop
        for l in 0 to nv-1 loop
          if b < TP_HDR_WORDS / W then
            for j in 0 to W-1 loop bt(32*j+31 downto 32*j) := h(l)(b * W + j); end loop;
          else
            crc := LK_CRC_INIT;
            for bb in 0 to TP_HDR_WORDS / W - 1 loop
              for j in 0 to W-1 loop bt(32*j+31 downto 32*j) := h(l)(bb * W + j); end loop;
              crc := lk_crc_beat(crc, bt, W);
            end loop;
            bt := (others => '0'); bt(31 downto 0) := lk_crc_final(crc);
          end if;
          inj_tdata(32*W*(l+1)-1 downto 32*W*l) <= bt;
          inj_tvalid(l) <= '1';
          if b = TP_HDR_WORDS / W then inj_tlast(l) <= '1'; else inj_tlast(l) <= '0'; end if;
        end loop;
        tick(1);
      end loop;
      inj_tvalid <= (others => '0'); inj_tlast <= (others => '0');
      -- observe: every change of c_argx_rx / c_rx_dup must fall in ONE cycle
      nchg := 0; a1 := a0; rd1 := rd0;
      for k in 1 to 40 loop
        tick(1);
        if to_integer(k_axr(1)) /= a1 or k_rxd(1) /= rd1 then nchg := nchg + 1; end if;
        a1 := to_integer(k_axr(1)); rd1 := k_rxd(1);
      end loop;
      c1 := sum(k_rxc(1));
      dsum := (a1 - a0) + sum(rd1) - sum(rd0);
      report NAME & " D6 " & sname & ": taken " & integer'image(a1 - a0) & " (oracle "
        & integer'image(taken) & "), refused " & integer'image(sum(rd1) - sum(rd0)) & ", decided in "
        & integer'image(nchg) & " cycle(s), latched key " & integer'image(to_integer(argx_rx_key(1)))
        & " (oracle " & integer'image(to_integer(m_lk)) & ")" severity note;
      chk(nchg = 1 and dsum = nv and c1 = c0, "D6 " & sname & " SENTINEL: all " & integer'image(nv)
        & " ARGX frames decided in one cycle, no CRC failure (" & integer'image(dsum) & " decided, "
        & integer'image(nchg) & " cycles with a change, crc " & integer'image(c1 - c0) & ")");
      if (CHECK_MASK / 256) mod 2 = 1 then
        chk(a1 - a0 = taken, "D6 " & sname & " frames taken " & integer'image(a1 - a0) & " = the lane-ordered rule's "
          & integer'image(taken));
        for l in 0 to nv-1 loop
          chk(to_integer(rd1(l)) - to_integer(rd0(l)) = to_integer(e_dup(l)), "D6 " & sname & " lane "
            & integer'image(l) & " refused as the lane-ordered rule says");
        end loop;
        chk(argx_rx_valid(1) = '1' and argx_rx_key(1) = m_lk and argx_rx_val(1) = m_val
            and argx_rx_idx(1) = m_idx and argx_rx_exp(1) = m_exp,
            "D6 " & sname & " latched pair is the lane-ordered rule's (key, value, index, exponent)");
      end if;
    end procedure;
  begin
    faults_off;
    timers(THB, THB, TRTO, TRTO, 2000000, 2000000);
    tick(4); rst <= '0'; tick(4);

    if SUITE = 0 or SUITE = 2 then
      ------------------------------------------------------------ C1 clean
      start_run(1);
      basic_case("C1 clean", 10, 200000, false);
      chk(to_integer(k_rto(0)) + to_integer(k_rto(1)) = 0 and sum(k_txr(0)) + sum(k_txr(1)) = 0
          and sum(k_rxc(0)) + sum(k_rxc(1)) = 0, "C1 clean: no RTO, no resend, no CRC failure");
      chk(sum(k_txa(0)) > 0, "C1 clean: ACK chunks were sent");
      if (CHECK_MASK / 4) mod 2 = 1 then
        chk(to_integer(k_hb(0)) > 0, "C1 clean: heartbeats were sent (counter)");
      end if;

      ------------------------------------------------------------ C2 burst bit errors
      start_run(2);
      p_burst <= (others => 0.25); burst_max <= (others => 12);
      basic_case("C2 burst bit errors", 20, 400000, true);
      chk(i_burst > 0 and sum(k_rxc(0)) + sum(k_rxc(1)) > 0, "C2 bursts injected and refused by the CRC");
      faults_off;

      ------------------------------------------------------------ C3 chunk drops
      start_run(3);
      p_drop <= (others => 0.12);
      basic_case("C3 chunk and ACK drops", 20, 400000, true);
      chk(i_drop > 0 and sum(k_txr(0)) + sum(k_txr(1)) > 0, "C3 drops injected and resent");
      faults_off;
    end if;

    if SUITE = 0 then
      ------------------------------------------------------------ C4 heartbeat recovers a lost ACK burst
      -- B's message goes first and completes; then A's lands on B and every B->A ACK chunk that
      -- starts in the next 300 cycles is lost (< T_RTO - T_HB). B has no DATA left to piggyback on,
      -- so only the heartbeat can complete A before its RTO.
      start_run(4);
      go_both(1, 3000, 0, 0, 0);
      for k in 1 to 20000 loop
        wait until rising_edge(clk);
        exit when msg_ready(0) = '1';
      end loop;
      ack_win(NL) <= '1'; tick(300); ack_win(NL) <= '0';
      wait_done(100000, tmo); if tmo then stop_seqs; end if;
      tick(400);
      finish_case("C4 ACK burst lost, heartbeat", 1, tmo, true);
      report NAME & " C4: die A rto=" & integer'image(to_integer(k_rto(0))) & " resent=" & integer'image(sum(k_txr(0)))
        & " B heartbeats=" & integer'image(to_integer(k_hb(1))) severity note;
      if (CHECK_MASK / 4) mod 2 = 1 then
        chk(k_rto(0) = 0 and sum(k_txr(0)) = 0, "C4 the heartbeat completed A with no RTO expiry and no resend");
      end if;

      ------------------------------------------------------------ C5a re-ACK of a released (completed) XID
      -- B's heartbeat off (T_HB huge), every B->A ACK lost until after B released A's message, A's RTO
      -- long enough that its resend lands on a RELEASED key: only the completed-XID re-ACK completes A.
      timers(THB, 16#7FFFFFFF#, 2000, TRTO, 8000, 2000000);
      start_run(5);
      go_both(1, 3000, 0, 0, 0);
      for k in 1 to 20000 loop
        wait until rising_edge(clk);
        exit when msg_ready(0) = '1';
      end loop;
      ack_win(NL) <= '1'; tick(1200); ack_win(NL) <= '0';
      wait_done(40000, tmo); if tmo then stop_seqs; end if;
      tick(400);
      finish_case("C5a re-ACK of a released XID", 1, tmo, true);
      chk(sum(k_rxd(1)) > 0 and k_rto(0) > 0, "C5a A resent after its RTO and B dropped it as a duplicate");
      chk(rel_cyc(1)(0) < idle_cyc(0), "C5a A completed after B released the message (completed-XID path exercised)");

      ------------------------------------------------------------ C5b re-ACK of a duplicate on an allocated buffer
      timers(THB, 16#7FFFFFFF#, 1000, TRTO, 20000, 2000000);
      start_run(6);
      go_both(1, 3000, 0, 0, 5000);                    -- B holds A's message 5000 cycles before release
      for k in 1 to 20000 loop
        wait until rising_edge(clk);
        exit when msg_ready(0) = '1';
      end loop;
      ack_win(NL) <= '1'; tick(700); ack_win(NL) <= '0';
      wait_done(60000, tmo); if tmo then stop_seqs; end if;
      tick(400);
      finish_case("C5b re-ACK of an allocated duplicate", 1, tmo, true);
      chk(sum(k_rxd(1)) > 0, "C5b B dropped a duplicate");
      if (CHECK_MASK / 8) mod 2 = 1 then
        chk(idle_cyc(0) < rel_cyc(1)(0), "C5b A completed before B released (the re-ACK came from the allocated buffer)");
      end if;
      timers(THB, THB, TRTO, TRTO, 2000000, 2000000);

      ------------------------------------------------------------ C6 downs, RX-only and full, 1 us to 1 ms
      timers(THB, THB, TRTO, TRTO, 12500000, 12500000);
      start_run(7);
      go_both(30, 0, 0, 0, 0);
      t0 := cyc; hit := false;
      for k in 1 to 3000000 loop
        wait until rising_edge(clk);
        s1 := cyc - t0;
        -- one event at a time, never both directions at once (the reverse lane carries the report)
        if s1 = 2000 then rxdn(0) <= '1'; end if;              if s1 = 2000 + 125 then rxdn(0) <= '0'; end if;
        if s1 = 5000 then rxdn(NL) <= '1'; end if;             if s1 = 5000 + 1250 then rxdn(NL) <= '0'; end if;
        if s1 = 9000 then fulldn(0) <= '1'; end if;            if s1 = 9000 + 125 then fulldn(0) <= '0'; end if;
        if s1 = 12000 then fulldn(NL) <= '1'; end if;          if s1 = 12000 + 1250 then fulldn(NL) <= '0'; end if;
        if s1 = 16000 then rxdn(0) <= '1'; end if;             if s1 = 16000 + 12500 then rxdn(0) <= '0'; end if;
        if s1 = 31000 then rxdn(0) <= '1'; end if;             if s1 = 31000 + 125000 then rxdn(0) <= '0'; end if;
        if s1 = 160000 then fulldn(NL) <= '1'; end if;         if s1 = 160000 + 125000 then fulldn(NL) <= '0'; end if;
        if s1 = 290000 then rxdn(NL) <= '1'; end if;           if s1 = 290000 + 12500 then rxdn(NL) <= '0'; end if;
        if s1 > 303000 and sq_done(0) = '1' and sq_done(1) = '1' then hit := true; exit; end if;
      end loop;
      tmo := not hit; if tmo then stop_seqs; end if;
      tick(400);
      finish_case("C6 downs 1 us to 1 ms", 30, tmo, true);
      thrash_check("C6", 8);
      if (CHECK_MASK / 16) mod 2 = 1 then
        chk(k_rto(0) = 0 and k_rto(1) = 0, "C6 no RTO expiry: chunks caught by a down were resent at re-up");
      end if;
      chk(sum(k_rxf(0)) + sum(k_rxf(1)) >= 8, "C6 SENTINEL: eight channel_up falls seen by the receivers");

      ------------------------------------------------------------ C7 fatal, ABORT, then a stale chunk of the old epoch
      timers(THB, THB, TRTO, TRTO, 3000, 12500000);
      start_run(8);
      cap_req(0) <= '1'; tick(1); cap_req(0) <= '0';
      go_both(10, 0, 0, 0, 0);
      tick(2500);
      fulldn(0) <= '1'; fulldn(NL) <= '1';
      tick(8000);
      fulldn(0) <= '0'; fulldn(NL) <= '0';
      tick(2000);
      report NAME & " C7 run 1: fatal=" & std_logic'image(fatal(0)) & std_logic'image(fatal(1))
        & " peer_abort=" & std_logic'image(peer_abort(0)) & std_logic'image(peer_abort(1))
        & " fatal_key A=" & integer'image(to_integer(fatal_key(0))) & " txbm=" & integer'image(to_integer(unsigned(fatal_txbm(0))))
        severity note;
      chk(fatal(0) = '1' and fatal(1) = '0' and peer_abort(1) = '1',
          "C7 A latched fatal after T_FATAL with no progress, B latched peer_abort from A's ABORT");
      stop_seqs;
      timers(THB, THB, TRTO, TRTO, 2000000, 2000000);
      start_run(9);                                   -- new epoch; the captured epoch-8 chunk is replayed
      rep_req(0) <= '1'; tick(1); rep_req(0) <= '0';
      for k in 1 to 2000 loop
        wait until rising_edge(clk);
        exit when n_rep(0) > 0;
      end loop;
      tick(LAT1 + 50);
      basic_case("C7 new epoch after a stale chunk", 10, 200000, true);
      chk(i_rep = 1 and sum(k_rxs(1)) >= 1, "C7 the stale-epoch chunk was injected and refused as stale");

      ------------------------------------------------------------ C8 reorder: B completes k+1 before any chunk of k
      timers(THB, THB, 3000, TRTO, 2000000, 2000000);
      start_run(10);
      go_both(6, 0, 0, 0, 0);
      for k in 1 to 200000 loop
        wait until rising_edge(clk);
        exit when msg_ready(0) = '1' and msg_key(0) = tpb_key(2, NBLK);
      end loop;
      data_win(0) <= '1'; tick(5 * (CB + 6) + 20); data_win(0) <= '0';
      wait_done(200000, tmo); if tmo then stop_seqs; end if;
      tick(400);
      finish_case("C8 reorder (k+1 before k)", 6, tmo, true);
      chk(rdy_cyc(0)(3) < rxd_cyc(1)(2), "C8 SENTINEL: A sent message 3 before B completed message 2");

      ------------------------------------------------------------ C9 soak: everything at once
      timers(THB, THB, TRTO, TRTO, 12500000, 12500000);
      start_run(11);
      p_burst <= (others => 0.05); p_drop <= (others => 0.05); p_ackdrop <= (others => 0.15);
      go_both(25 + SOAK, 0, 0, 0, 0);
      t0 := cyc; hit := false; fc_st := 0; fc_t := 0; fc_inf := false;
      for k in 1 to 20000000 loop
        wait until rising_edge(clk);
        s1 := (cyc - t0) mod 20011;
        -- the forced cut (header note): die A's TX lane 0, the first DATA header beat from cycle 500
        if fc_st = 1 and cyc - fc_t = 300 then rxdn(0) <= '0'; fc_st := 2; end if;
        if tx_tvalid(0)(0) = '1' and tx_tready(0)(0) = '1' then
          if not fc_inf and fc_st = 0 and cyc - t0 >= 500 and cyc - t0 < 2000
             and tx_tdata(0)(31 downto 24) = TP_T_DATA and tx_tlast(0)(0) = '0' then
            rxdn(0) <= '1'; fc_st := 1; fc_t := cyc;
          end if;
          fc_inf := tx_tlast(0)(0) = '0';
        end if;
        if s1 = 3000 then rxdn(0) <= '1'; end if;   if s1 = 3000 + 700 then rxdn(0) <= '0'; end if;
        if s1 = 11000 then fulldn(NL) <= '1'; end if; if s1 = 11000 + 300 then fulldn(NL) <= '0'; end if;
        if sq_done(0) = '1' and sq_done(1) = '1' and s1 > 12000 then hit := true; exit; end if;
      end loop;
      tmo := not hit; if tmo then stop_seqs; end if;
      faults_off; tick(600);
      finish_case("C9 soak", 25 + SOAK, tmo, true);
      chk(i_burst > 0 and i_drop > 0 and i_ack > 0 and i_cut > 0,
          "C9 SENTINEL: bursts, drops, ACK drops and downs all fired");
      chk(fc_st = 2, "C9 SENTINEL: the forced cut fired (B's RX-only down raised inside a DATA frame of A's lane 0)");

      ------------------------------------------------------------ C11 duplicate storm
      -- 97% of ACK chunks lost both ways: senders resend chunks the receiver already holds or has
      -- already released, many times over, across message boundaries.
      timers(THB, THB, TRTO, TRTO, 12500000, 12500000);
      start_run(13);
      p_ackdrop <= (others => 0.97);
      basic_case("C11 duplicate storm", 10, 600000, true);
      chk(sum(k_rxd(0)) + sum(k_rxd(1)) > 0, "C11 SENTINEL: duplicates were dropped");
      faults_off;

      ------------------------------------------------------------ C12 ARGX under drops and bursts (phase 3)
      timers(THB, THB, TRTO, TRTO, 2000000, 2000000);
      start_run(14);
      sq_ax <= (others => '1');
      p_drop <= (others => 0.2); p_burst <= (others => 0.1); burst_max <= (others => 12);
      basic_case("C12 ARGX pairs under drops and bursts", 25, 600000, true);
      chk(sq_nax(0) = 5 and sq_nax(1) = 5, "C12 SENTINEL: five ARGX pairs sent each way");
      report NAME & " C12: ARGX frames sent " & integer'image(to_integer(k_axt(0))) & "/"
        & integer'image(to_integer(k_axt(1))) & ", accepted " & integer'image(to_integer(k_axr(0)))
        & "/" & integer'image(to_integer(k_axr(1))) severity note;
      chk(to_integer(k_axt(0)) + to_integer(k_axt(1)) > 10, "C12 SENTINEL: at least one ARGX frame was resent");
      faults_off;

      ------------------------------------------------------------ C13 a stale-epoch ARGX is refused
      -- run 1 captures A's first ARGX frame; run 2 (a new epoch, the same keys) replays it into B
      -- before A's real ARGX of that key: B must refuse it as stale and take A's of this epoch.
      start_run(15);
      cap_typ(0) <= TP_T_ARGX; cap_req(0) <= '1'; tick(1); cap_req(0) <= '0';
      basic_case("C13 run 1 (capture an ARGX)", 5, 200000, false);
      start_run(16);
      rep_req(0) <= '1'; tick(1); rep_req(0) <= '0';
      for k in 1 to 2000 loop
        wait until rising_edge(clk);
        exit when n_rep(0) > 0;
      end loop;
      tick(LAT1 + 50);
      basic_case("C13 new epoch after a stale ARGX", 5, 200000, true);
      if (CHECK_MASK / 32) mod 2 = 1 then
        chk(i_rep = 1 and sum(k_rxs(1)) >= 1, "C13 the stale-epoch ARGX was injected and refused as stale");
      end if;
      cap_typ <= (others => x"D1"); sq_ax <= (others => '0');
      faults_off;

      ------------------------------------------------------------ C14 a skipped exchange step is caught
      -- both sequencers skip message 2 (block 1 mixer): the keys still match pairwise, so the run
      -- completes, but each sender's exchange count sees ordinal 3 where 2 was due.
      start_run(17);
      sq_skip <= (2, 2);
      go_both(5, 0, 0, 0, 0);
      wait_done(200000, tmo); if tmo then stop_seqs; end if;
      tick(4 * LAT1 + 200);
      report NAME & " C14: delivered " & integer'image(sq_deliv(0)) & "/" & integer'image(sq_deliv(1))
        & " ord_err " & std_logic'image(ord_err(0)) & std_logic'image(ord_err(1))
        & " count " & integer'image(to_integer(k_oer(0))) & "/" & integer'image(to_integer(k_oer(1))) severity note;
      chk(not tmo and sq_deliv(0) = 4 and sq_deliv(1) = 4, "C14 SENTINEL: the four sent messages were delivered both ways");
      if (CHECK_MASK / 64) mod 2 = 1 then
        chk(ord_err(0) = '1' and ord_err(1) = '1', "C14 the skipped step latched ord_err on both senders");
      end if;
      sq_skip <= (others => natural'high);

      ------------------------------------------------------------ C15 the RTO restarts at the end of a resend
      -- (Task 8, 2026-12-05: the coverage gap "the chunk timer clear at a chunk's last beat is noticed
      -- by no bench").  A's message 0 (NCH chunks) lands on B while every B->A ACK chunk is lost for
      -- 1200 cycles (B has no DATA of its own yet to carry one), so A's chunk timers run to ~1000-1150
      -- of T_RTO 2000; then A's TX lane goes fully down for 500 cycles (timers frozen, no lane to fail
      -- over to) and at re-up A resends every chunk at once; the ACKs stay lost for 1300 more cycles.
      -- A resent chunk's timer restarts at the end of the resend, so it stands at ~1350 at most when
      -- the first ACK gets through: no expiry.  A timer that kept its pre-down value would pass 2000
      -- about 850 cycles after the resend (sim/mutate_tp_link.sh M15).
      timers(THB, THB, 2000, 2000, 2000000, 2000000);
      start_run(18);
      go_both(1, 0, 6000, 0, 0);
      for k in 1 to 20000 loop
        wait until rising_edge(clk);
        exit when msg_ready(0) = '1';
      end loop;
      ack_win(NL) <= '1'; tick(1200);
      fulldn(0) <= '1'; tick(500); fulldn(0) <= '0';
      tick(1300); ack_win(NL) <= '0';
      wait_done(60000, tmo); if tmo then stop_seqs; end if;
      tick(400);
      finish_case("C15 RTO from the end of a resend", 1, tmo, true);
      report NAME & " C15: die A rto=" & integer'image(to_integer(k_rto(0))) & " resent=" & integer'image(sum(k_txr(0)))
        severity note;
      chk(sum(k_txr(0)) > 0 and i_dn > 0, "C15 SENTINEL: A's lane went down and A resent at re-up");
      if (CHECK_MASK / 128) mod 2 = 1 then
        chk(k_rto(0) = 0, "C15 no RTO expiry: a resent chunk's timer restarted at the end of its resend");
      end if;
      timers(THB, THB, TRTO, TRTO, 2000000, 2000000);

      ------------------------------------------------------------ C16 an RX lane down across START
      -- (jccard_tp3h, 2026-12-07) B's RX lane 0 goes down while idle, stays down through the next
      -- START and comes back 500 cycles into the run.  The new run must count that down once as a
      -- fall and once in the down histogram (falls = bins).  tp_link's rxup_d used to keep the
      -- previous run's 0 across START, so the down was binned with no fall (bins = falls + 1: the
      -- silicon "binned > falls" warnings were mostly a host read skew, this was the rest).
      faults_off;
      rxdn(0) <= '1'; tick(4 * LAT1 + 200);
      chk(rx_up(1)(0) = '0', "C16 SENTINEL: B's RX lane 0 is down when START comes");
      start_run(19);
      tick(500); rxdn(0) <= '0'; tick(4 * LAT1 + 200);
      s1 := 0;
      for b in 0 to 7 loop s1 := s1 + to_integer(k_dnh(1)(b)); end loop;
      report NAME & " C16: B RX lane 0 falls=" & integer'image(to_integer(k_rxf(1)(0)))
        & " binned=" & integer'image(s1) severity note;
      chk(to_integer(k_rxf(1)(0)) = 1 and s1 = 1,
          "C16 a lane down across START counts one fall and one binned down in the new run");
      chk(fatal(0) = '0' and fatal(1) = '0', "C16 no fatal");
      faults_off;

      ------------------------------------------------------------ C10 50 ms downs
      if LONGDN = 1 then
        timers(THB, THB, TRTO, TRTO, 12500000, 12500000);
        start_run(12);
        go_both(5, 0, 0, 0, 0);
        tick(1500); rxdn(0) <= '1'; tick(6250000); rxdn(0) <= '0';
        tick(1500); fulldn(NL) <= '1'; tick(6250000); fulldn(NL) <= '0';
        wait_done(400000, tmo); if tmo then stop_seqs; end if;
        tick(400);
        finish_case("C10 two 50 ms downs", 5, tmo, true);
        thrash_check("C10", 2);
        chk(to_integer(k_dnh(1)(7)) = 1 and to_integer(k_dnh(0)(7)) = 1,
            "C10 down histograms: one >= 2.6 ms down on each receiver (page version 4 edges)");
      end if;
    end if;

    if SUITE = 1 then
      ------------------------------------------------------------ D1 clean, striped over two lanes with skew
      start_run(21);
      basic_case("D1 clean two lanes", 10, 200000, false);
      chk(k_txd(0)(0) > 0 and k_txd(0)(1) > 0 and k_txd(1)(0) > 0 and k_txd(1)(1) > 0,
          "D1 both lanes carried DATA in both directions");
      chk(k_rto(0) = 0 and k_rto(1) = 0, "D1 no RTO expiry under " & integer'image(LAT1 - LAT0) & "-cycle lane skew");

      ------------------------------------------------------------ D2 faults on two lanes
      start_run(22);
      p_burst <= (others => 0.1); p_drop <= (others => 0.08); p_ackdrop <= (others => 0.1);
      basic_case("D2 faults two lanes", 20, 400000, true);
      faults_off;

      ------------------------------------------------------------ D3 one lane dead, the sender sees it
      start_run(23);
      -- NL > NCH (tb_tp_link_7l): a message's NCH chunks fill the lowest free lanes, so the last
      -- lane would never carry DATA and its death would need no failover.  Take A's TX lanes
      -- 0 .. NL-NCH-1 down first (TX-visible, for the whole case) so the chunks ride lanes up to
      -- NL-1.  NL <= NCH: nothing here runs, the case is the one it was.
      for l in 0 to NL - NCH - 1 loop fulldn(l) <= '1'; end loop;
      go_both(10, 0, 0, 0, 0);
      for k in 1 to 200000 loop
        wait until rising_edge(clk);
        exit when msg_ready(0) = '1' and msg_key(0) = tpb_key(1, NBLK);
      end loop;
      tick(CB + 30); fulldn(NL-1) <= '1';             -- A's last TX lane dies mid-message, stays dead
      wait_done(300000, tmo); if tmo then stop_seqs; end if;
      tick(400);
      finish_case("D3 one lane dead (TX-visible)", 10, tmo, true);
      chk(k_fo(0) > 0, "D3 failover moved chunks off the dead lane");
      faults_off;

      ------------------------------------------------------------ D4 one lane dead on the RX side only
      start_run(24);
      -- NL > NCH (tb_tp_link_7l): a message's NCH chunks fill the lowest free lanes, so the last
      -- lane would never carry DATA and its death would need no failover.  Take A's TX lanes
      -- 0 .. NL-NCH-1 down first (TX-visible, for the whole case) so the chunks ride lanes up to
      -- NL-1.  NL <= NCH: nothing here runs, the case is the one it was.
      for l in 0 to NL - NCH - 1 loop fulldn(l) <= '1'; end loop;
      go_both(10, 0, 0, 0, 0);
      for k in 1 to 200000 loop
        wait until rising_edge(clk);
        exit when msg_ready(0) = '1' and msg_key(0) = tpb_key(1, NBLK);
      end loop;
      tick(CB + 30); rxdn(NL-1) <= '1';               -- B's last RX lane dies, A's TX never sees it
                                                      -- (NL 7: the report rides w5 bit 23)
      wait_done(300000, tmo); if tmo then stop_seqs; end if;
      tick(400);
      finish_case("D4 one lane dead (RX-only, reported by B)", 10, tmo, true);
      chk(k_fo(0) > 0, "D4 failover on B's report");
      faults_off;

      ------------------------------------------------------------ D5 a 1 ms RX-only down on one lane, the other up
      start_run(25);
      go_both(20, 0, 0, 0, 0);
      for k in 1 to 200000 loop
        wait until rising_edge(clk);
        exit when msg_ready(0) = '1' and msg_key(0) = tpb_key(1, NBLK);
      end loop;
      -- NL > NCH (tb_tp_link_7l): every chunk of the message is in flight at once and lane 0's
      -- has landed by CB + 30, so nothing would be left to fail over; go down 10 cycles in,
      -- inside lane 0's first chunk.  NL <= NCH: the case is the one it was.
      if NL > NCH then tick(10); else tick(CB + 30); end if;
      rxdn(0) <= '1'; tick(125000); rxdn(0) <= '0';
      wait_done(300000, tmo); if tmo then stop_seqs; end if;
      tick(400);
      finish_case("D5 1 ms RX-only down on lane 0", 20, tmo, true);
      thrash_check("D5", 1);
      chk(k_fo(0) > 0, "D5 chunks on the downed lane failed over to lane 1");
      faults_off;

      ------------------------------------------------------------ D6 ARGX frames on several RX lanes in one cycle
      -- (header note) die A silent (no heartbeat, no sequencer); B's RX lanes fed by the injector.
      timers(100000000, THB, TRTO, TRTO, 2000000, 2000000);
      start_run(26);
      tick(4 * LAT1 + 50);
      inj_on <= '1'; tick(2);
      m_lv := false;
      d6_set("S1 lane 0 key above lane 1's", 2, (3, 1, 0), 1);    -- lane 1 refused (below lane 0)
      d6_set("S2 equal keys", 2, (5, 5, 0), 2);                   -- lane 1 refused (equal to lane 0)
      d6_set("S3 lane 1 key above lane 0's", 2, (6, 8, 0), 3);    -- both taken, lane 1 latched
      d6_set("S4 lane 0 at the latched key", 2, (8, 9, 0), 4);    -- lane 0 refused (latched), lane 1 taken
      d6_set("S5 both at or below the latched key", 2, (9, 7, 0), 5);
      if NL >= 3 then
        d6_set("S6 three lanes 11, 10, 12", 3, (11, 10, 12), 6);  -- lanes 0 and 2 taken, 2 latched
        d6_set("S7 three equal keys", 3, (13, 13, 13), 7);        -- lane 0 taken only
      end if;
      inj_on <= '0'; tick(2);
      chk(proto_err(1) = '0' and ord_err(1) = '0' and fatal(1) = '0',
          "D6 die B: no protocol, ordinal or fatal error");
      timers(THB, THB, TRTO, TRTO, 2000000, 2000000);
    end if;

    if SUITE = 2 then
      ------------------------------------------------------------ F4 a 1 ms RX-only down mid-message
      start_run(31);
      go_both(5, 0, 0, 0, 0);
      tick(3000); rxdn(0) <= '1'; tick(125000); rxdn(0) <= '0';
      wait_done(400000, tmo); if tmo then stop_seqs; end if;
      tick(800);
      finish_case("F4 1 ms RX-only down", 5, tmo, true);
      thrash_check("F4", 1);
      faults_off;
    end if;

    chk(tot_msgs > 0, "SENTINEL: messages were delivered");
    if RSID = 1 then
      chk(rsid_bad = 0, "RSID: each die's resends by cause sum to its c_tx_resent on every cycle ("
          & integer'image(rsid_bad) & " die-cycles differ)");
    end if;
    chk(rsid_seen > 0, "SENTINEL: RSID was exercised (some resend counted)");
    if e = 0 then
      report "PASS: " & NAME & " checks=" & integer'image(c) & " cases=" & integer'image(ncase)
        & " messages=" & integer'image(tot_msgs) & " faults=" & integer'image(tot_faults) severity note;
    else
      report "FAIL: " & NAME & " errors=" & integer'image(e) & " checks=" & integer'image(c) severity failure;
    end if;
    std.env.finish;
  end process;
end architecture;
