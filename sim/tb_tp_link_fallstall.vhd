-- sim/tb_tp_link_fallstall.vhd -- gate row for rtl/tp_link.vhd: what an RX-only lane fall costs an
-- exchange (docs/debugging/2026-12-09_tp-link-fall-stall.md).  Two tp_link instances (die 0 = A,
-- die 1 = B) at the card's shape (NLANES = 4 lanes each way, 5 chunks of 256 beats, T_HB 2 us,
-- T_RTO 20 us, 125 MHz) over sim/tp_link_chan_model.vhd lanes.  Each die's sequencer walks NMSG
-- exchanges the way the card does: fill its message, msg_ready, wait for the PEER's message of the
-- same key, read and check every beat against the PRBS regenerated from (epoch, key, peer die),
-- release, next.
--
-- Each case is one run (new epoch).  From the sender's second message on, the first DATA header
-- the sender puts on TX lane LN raises the RX-only down (the measured failure: channel_up low at the
-- receiver, every beat lost, the sender's TX stays up) 100 cycles later on nf lanes LN, LN+1, ...,
-- so the fall cuts that chunk, and holds it for D microseconds.  Cases: R0 no fall (the reference);
-- F1-F6 one lane, D = 50, 500, 1400 us, A->B and B->A; F7/F8 all lanes but one, 1400 us; F9 every
-- lane A->B for 500 us (a whole-direction outage: no path, the exchange must wait D).
--
-- Measured per case: the longest exchange (msg_ready to rx_release, the interval tp_link's
-- c_ex_max measures, cross-checked against it).  CHECK_MASK bit 0: payload / exponent / residual
-- CRC oracle; bit 1: THE STALL BOUND, every exchange of a fall case finishes within the reference
-- case's longest exchange + 3 x T_RTO (+ D for F9): a fall that leaves a lane up costs about one
-- T_RTO at most, not D.  Teeth (2026-12-09, scratch mutant): failover only on a local TX down
-- (line MUT:M7 as `tx_up(l2) = '0'`) stalls F7/F8 for 1414 us and fails bit 1; F1-F6 alone do NOT
-- kill it (a stale DATA header's RX mask briefly reports the lane up and the re-up rule resends).
-- Sentinels (always on): the fall fired once per lane and cut a frame, F9's exchange really waited
-- D, every message was delivered, no fatal, abort or protocol error.
-- STORM = n (not in the gate): n exchanges 100 us apart with random RX-only falls on every lane
-- (gap uniform 0..STGAP us, down 0.3-2 ms), reported, not bounded; TRACE = 1 prints each fall and
-- each exchange over 3 x T_RTO.  FALLS = 0 skips F1-F9.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use work.tp_link_pkg.all;
use work.tp_link_tb_pkg.all;

entity tb_tp_link_fallstall is
  generic(CHECK_MASK : natural := 3; LN : natural := 0; NMSG : positive := 4; STORM : natural := 0;
          FALLS : natural := 1; STGAP : positive := 4000;
          TRACE : natural := 0; NLANES : positive := 4);
end entity;

architecture sim of tb_tp_link_fallstall is
  constant NAME : string := "tb_tp_link_fallstall";
  constant W    : positive := 2;
  constant NL   : positive := NLANES;
  constant CB   : positive := 256;
  constant NCH  : positive := 5;
  constant CPU  : positive := 125;
  constant THB  : positive := 2 * CPU;
  constant TRTO : positive := 20 * CPU;
  constant TFAT : positive := 20000 * CPU;          -- 20 ms: far above every case's D
  constant NW   : positive := NCH * CB * W;         -- words per message
  constant NB   : positive := NCH * CB;             -- beats per message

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
  type w64_2 is array (0 to 1) of std_logic_vector(32*W-1 downto 0);
  type w8_2 is array (0 to 1) of std_logic_vector(7 downto 0);
  type w24_2 is array (0 to 1) of std_logic_vector(23 downto 0);
  type u16_2 is array (0 to 1) of unsigned(15 downto 0);
  type u4_2 is array (0 to 1) of unsigned(3 downto 0);
  type nat2 is array (0 to 1) of natural;
  type nat_c is array (0 to 2*NL-1) of natural;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal run_start : std_logic := '0';
  signal epoch : std_logic_vector(7 downto 0) := x"01";
  signal sq_ep : natural := 1;
  signal t_hb, t_rto, t_fat : unsigned(31 downto 0) := (others => '0');
  signal tx_free, msg_ready, tx_idle, rx_done, rx_release, fill_bwe : sl2 := (others => '0');
  signal fatal, peer_abort, proto_err, ord_err : sl2;
  signal fill_baddr, rd_addr : u16_2 := (others => (others => '0'));
  signal fill_beat, rd_beat : w64_2 := (others => (others => '0'));
  signal msg_exp, msg_rcrc, rx_exp, rx_rcrc, rd_data : w32_2 := (others => (others => '0'));
  signal msg_key, rx_key, fatal_key : u32_2 := (others => (others => '0'));
  signal msg_nchunk : u4_2 := (others => (others => '0'));
  signal fatal_txbm, fatal_rxbm : w8_2;
  signal fatal_lanes : w24_2;
  signal tx_tdata, rx_tdata : lbus2 := (others => (others => '0'));
  signal tx_tlast, tx_tvalid, tx_tready, tx_up, rx_tlast, rx_tvalid, rx_up : lvec2 := (others => (others => '0'));
  signal k_txf, k_txd, k_txr, k_txa, k_txfl, k_rxf, k_rxc, k_rxm, k_rxd, k_rxs : cnl2;
  signal k_dnh : chist2;
  signal k_exh : c82;
  signal k_rto, k_hb, k_fo, k_pro, k_tcu, k_mtx, k_mrx, k_exm, k_oer, k_axt, k_axr : u32_2;
  -- channel controls, index d*NL + l = die d's TX lane l
  signal rxdn, rxdn_f, rxdn_s : std_logic_vector(0 to 2*NL-1) := (others => '0');
  signal n_frames, n_burst, n_drop, n_ackdrop, n_cut, n_rep, n_dn : nat_c;
  -- sequencers
  signal go : sl2 := (others => '0');
  signal sq_done : sl2 := (others => '1');
  signal sq_deliv, sq_mism, sq_exmax, sq_msg : nat2 := (others => 0);
  signal cyc : natural := 0;
  -- the storm case: random RX-only falls on every lane while storm_on; compute gap between exchanges
  signal storm_on : std_logic := '0';
  signal cdly : natural := 0;
  signal nmsg_s : natural := NMSG;
  type nat_l is array (0 to 2*NL-1) of natural;
  signal n_long, n_vlong : nat2 := (others => 0);
begin
  clk <= not clk after 4 ns;                         -- 125 MHz clk_core
  process(clk) begin if rising_edge(clk) then cyc <= cyc + 1; end if; end process;

  gen_die : for d in 0 to 1 generate
    dut : entity work.tp_link
      generic map(W => W, N_TX => NL, N_RX => NL, NCHUNK => NCH, CHUNK_BEATS => CB, NBUF => 2,
                  CYC_PER_US => CPU, N_EXCH => 0)
      port map(
        clk => clk, rst => rst, run_start => run_start, epoch => epoch,
        t_hb => t_hb, t_rto => t_rto, t_fatal => t_fat,
        tx_free => tx_free(d), fill_we => '0', fill_addr => (others => '0'),
        fill_data => (others => '0'), fill_bwe => fill_bwe(d), fill_baddr => fill_baddr(d),
        fill_beat => fill_beat(d), msg_ready => msg_ready(d), msg_key => msg_key(d),
        msg_nchunk => msg_nchunk(d), msg_exp => msg_exp(d), msg_rcrc => msg_rcrc(d),
        tx_idle => tx_idle(d), rx_key => rx_key(d), rx_done => rx_done(d), rx_exp => rx_exp(d),
        rx_rcrc => rx_rcrc(d), rd_addr => rd_addr(d), rd_data => rd_data(d),
        rx_release => rx_release(d), rd_beat => rd_beat(d),
        argx_acked => open, argx_rx_valid => open, argx_rx_key => open, argx_rx_val => open,
        argx_rx_idx => open, argx_rx_exp => open,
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
        c_ex_hist => k_exh(d));

    gen_lane : for l in 0 to NL-1 generate
      ch : entity work.tp_link_chan_model
        generic map(W => W, LAT => 40 + 13 * l + 3 * d, MAXB => CB + 5,
                    S1 => 31 + 7 * (d * NL + l), S2 => 43 + 11 * (d * NL + l))
        port map(
          clk => clk,
          s_tdata => tx_tdata(d)(32*W*(l+1)-1 downto 32*W*l), s_tlast => tx_tlast(d)(l),
          s_tvalid => tx_tvalid(d)(l), s_tready => tx_tready(d)(l),
          m_tdata => rx_tdata(1-d)(32*W*(l+1)-1 downto 32*W*l), m_tlast => rx_tlast(1-d)(l),
          m_tvalid => rx_tvalid(1-d)(l),
          tx_up => tx_up(d)(l), rx_up => rx_up(1-d)(l),
          rx_down => rxdn(d*NL+l),
          n_frames => n_frames(d*NL+l), n_burst => n_burst(d*NL+l), n_drop => n_drop(d*NL+l),
          n_ackdrop => n_ackdrop(d*NL+l), n_cut => n_cut(d*NL+l), n_rep => n_rep(d*NL+l),
          n_dn => n_dn(d*NL+l));
    end generate;

    -- the die's sequencer: NMSG exchanges per go toggle, each "send mine, wait for the peer's"
    seq : process
      variable st : std_logic_vector(30 downto 0);
      variable wa, wb : std_logic_vector(31 downto 0);
      variable key : unsigned(31 downto 0);
      variable mm, deliv, exm, t0, nl1, nl2 : natural;
      variable go_d : std_logic := '0';
      procedure tk is begin wait until rising_edge(clk); end procedure;
    begin
      loop
        while go(d) = go_d loop tk; end loop;
        go_d := go(d);
        sq_done(d) <= '0'; deliv := 0; mm := 0; exm := 0; nl1 := 0; nl2 := 0;
        for m in 0 to nmsg_s - 1 loop
          for i in 1 to cdly loop tk; end loop;          -- the die's compute between exchanges
          key := to_unsigned(m + 1, 32);
          sq_msg(d) <= m;
          while tx_free(d) /= '1' loop tk; end loop;
          st := tpb_seed(sq_ep, key, d);
          for b in 0 to NB - 1 loop
            tpb_next(st, wa); tpb_next(st, wb);
            fill_bwe(d) <= '1'; fill_baddr(d) <= to_unsigned(b, 16); fill_beat(d) <= wb & wa;
            tk;
          end loop;
          fill_bwe(d) <= '0';
          msg_key(d) <= key; msg_nchunk(d) <= to_unsigned(NCH, 4);
          msg_exp(d) <= tpb_exp(sq_ep, key, d); msg_rcrc(d) <= tpb_rcrc(sq_ep, key, d);
          msg_ready(d) <= '1'; t0 := cyc;
          tk;
          msg_ready(d) <= '0'; rx_key(d) <= key;
          tk; tk;
          while rx_done(d) /= '1' loop tk; end loop;
          if rx_exp(d) /= tpb_exp(sq_ep, key, 1 - d) then mm := mm + 1; end if;
          if rx_rcrc(d) /= tpb_rcrc(sq_ep, key, 1 - d) then mm := mm + 1; end if;
          st := tpb_seed(sq_ep, key, 1 - d);            -- the PEER's stream, regenerated
          for b in 0 to NB + 1 loop
            if b < NB then rd_addr(d) <= to_unsigned(b * W, 16); end if;
            tk;
            if b >= 2 then
              tpb_next(st, wa); tpb_next(st, wb);
              if rd_beat(d) /= wb & wa then mm := mm + 1; end if;
            end if;
          end loop;
          deliv := deliv + 1;
          rx_release(d) <= '1';
          if cyc - t0 > exm then exm := cyc - t0; end if;
          if cyc - t0 > 3 * TRTO then
            nl1 := nl1 + 1;
            if TRACE > 0 then
              report NAME & " trace: die " & integer'image(d) & " exchange " & integer'image(m)
                & " from " & integer'image(t0) & " to " & integer'image(cyc) severity note;
            end if;
          end if;
          if cyc - t0 > 500 * CPU then nl2 := nl2 + 1; end if;
          tk;
          rx_release(d) <= '0';
        end loop;
        while tx_idle(d) /= '1' loop tk; end loop;
        sq_deliv(d) <= deliv; sq_mism(d) <= mm; sq_exmax(d) <= exm;
        n_long(d) <= nl1; n_vlong(d) <= nl2;
        sq_done(d) <= '1';
      end loop;
    end process;
  end generate;

  rxdn <= rxdn_f or rxdn_s;
  gen_storm : for k in 0 to 2*NL-1 generate
    stg : process
      variable s1 : positive := 1000003 * (k + 1) mod 2147483562 + 1;
      variable s2 : positive := 7919 * (k + 3) * (k + 5) + 17;
      variable u : real;
      variable n : natural;
      variable warm : boolean := false;
    begin
      if not warm then                         -- decorrelate the lanes: discard 20 + 7k draws
        for i in 1 to 20 + 7 * k loop uniform(s1, s2, u); end loop;
        warm := true;
      end if;
      wait until rising_edge(clk);
      if storm_on = '1' then
        uniform(s1, s2, u); n := natural(u * real(STGAP * CPU));         -- gap: uniform 0..STGAP us
        for i in 1 to n loop wait until rising_edge(clk); exit when storm_on = '0'; end loop;
        if storm_on = '1' then
          uniform(s1, s2, u); n := 300 * CPU + natural(u * real(1700 * CPU));   -- down 0.3..2 ms
          rxdn_s(k) <= '1';
          if TRACE > 0 then
            report NAME & " trace: fall " & integer'image(k / NL) & "->" & integer'image(1 - k / NL)
              & " lane " & integer'image(k mod NL) & " at " & integer'image(cyc) & " for " & integer'image(n)
              severity note;
          end if;
          for i in 1 to n loop wait until rising_edge(clk); end loop;
          rxdn_s(k) <= '0';
        end if;
      end if;
    end process;
  end generate;

  main : process
    variable e, c : natural := 0;
    variable ref_max : natural := 0;
    variable ep_n : natural := 1;
    variable tmo, fired : boolean;
    variable src, lane, b_cut, b_dn, t_dn : natural;
    variable f_tl : std_logic;

    procedure chk(ok : boolean; msg : string) is
    begin
      c := c + 1;
      if not ok then e := e + 1; report NAME & ": " & msg severity error; end if;
    end procedure;
    procedure tick(n : natural) is
    begin
      for k in 1 to n loop wait until rising_edge(clk); end loop;
    end procedure;
    function csum(a : nat_c) return natural is
      variable s : natural := 0;
    begin
      for i in a'range loop s := s + a(i); end loop;
      return s;
    end function;

    function usum(a : cnl) return natural is
      variable s : natural := 0;
    begin
      for i in a'range loop s := s + to_integer(a(i)); end loop;
      return s;
    end function;

    -- one case: a run of NMSG exchanges; dir 0 = A->B lane LN falls at B, 1 = B->A at A; d_us 0 = none
    -- nf lanes fall together: LN, LN+1, ... (mod NL); nf = NL is a whole-direction outage
    procedure run_case(cname : string; dir, d_us : natural; nf : positive := 1) is
      variable exm, lim : natural;
    begin
      ep_n := ep_n + 1;
      epoch <= std_logic_vector(to_unsigned(ep_n, 8)); sq_ep <= ep_n;
      tick(1);
      run_start <= '1'; tick(1); run_start <= '0'; tick(2);
      b_cut := csum(n_cut); b_dn := csum(n_dn);
      go(0) <= not go(0); go(1) <= not go(1);
      tick(4);
      fired := false;
      if d_us > 0 then
        -- from the sender's second message on, the first DATA header on its TX lane LN
        src := dir; lane := dir * NL + LN;
        while sq_msg(src) < 1 loop tick(1); end loop;
        f_tl := '1';
        loop
          wait until rising_edge(clk);
          if tx_tvalid(src)(LN) = '1' and tx_tready(src)(LN) = '1' then
            exit when f_tl = '1' and tx_tdata(src)(32*W*LN+31 downto 32*W*LN+24) = x"D1";
            f_tl := tx_tlast(src)(LN);
          end if;
        end loop;
        tick(100);
        for j in 0 to nf - 1 loop rxdn_f(dir * NL + (LN + j) mod NL) <= '1'; end loop;
        t_dn := cyc; fired := true;
        tick(d_us * CPU);
        rxdn_f <= (others => '0');
      end if;
      tmo := true;
      for k in 1 to 4000 * CPU loop
        wait until rising_edge(clk);
        if sq_done(0) = '1' and sq_done(1) = '1' then tmo := false; exit; end if;
      end loop;
      exm := sq_exmax(0); if sq_exmax(1) > exm then exm := sq_exmax(1); end if;
      report NAME & " " & cname & ": D=" & integer'image(d_us) & " us  exchange max A="
        & integer'image(sq_exmax(0)) & " B=" & integer'image(sq_exmax(1)) & " cycles ("
        & integer'image(exm / CPU) & " us)  c_ex_max A=" & integer'image(to_integer(k_exm(0)))
        & " B=" & integer'image(to_integer(k_exm(1)))
        & "  rto A/B=" & integer'image(to_integer(k_rto(0))) & "/" & integer'image(to_integer(k_rto(1)))
        & "  failover A/B=" & integer'image(to_integer(k_fo(0))) & "/" & integer'image(to_integer(k_fo(1)))
        & "  data A/B=" & integer'image(usum(k_txd(0))) & "/" & integer'image(usum(k_txd(1)))
        & "  resent A/B=" & integer'image(usum(k_txr(0))) & "/" & integer'image(usum(k_txr(1)))
        & "  cut=" & integer'image(csum(n_cut) - b_cut) & " downs=" & integer'image(csum(n_dn) - b_dn)
        & "  delivered A=" & integer'image(sq_deliv(0)) & " B=" & integer'image(sq_deliv(1))
        severity note;
      chk(not tmo, cname & ": both dies finished before the deadline");
      chk(sq_deliv(0) = NMSG and sq_deliv(1) = NMSG, cname & ": every message delivered both ways");
      if (CHECK_MASK mod 2) = 1 then
        chk(sq_mism(0) = 0 and sq_mism(1) = 0, cname & ": payload, exponent and residual CRC match the PRBS of the peer's key");
      end if;
      chk(fatal(0) = '0' and fatal(1) = '0' and peer_abort(0) = '0' and peer_abort(1) = '0',
          cname & ": no fatal, no abort");
      chk(proto_err(0) = '0' and proto_err(1) = '0', cname & ": no protocol error");
      -- the bench's exchange interval is tp_link's (msg_ready to rx_release); within a cycle or two
      chk(to_integer(k_exm(0)) + 4 >= sq_exmax(0) and to_integer(k_exm(0)) <= sq_exmax(0) + 4,
          cname & ": c_ex_max (die A) measures the bench's msg_ready -> rx_release interval");
      if d_us = 0 then
        ref_max := exm;
      else
        chk(fired and csum(n_cut) - b_cut >= 1 and csum(n_dn) - b_dn = nf,
            cname & ": SENTINEL: the fall fired once per lane and cut a frame");
        lim := ref_max + 3 * TRTO;
        if nf = NL then
          -- no lane left in that direction: the exchange in flight MUST wait out the outage (there
          -- is no path), and must finish within the reference + 3 x T_RTO once a lane returns
          lim := lim + d_us * CPU;
          chk(exm >= d_us * CPU - 400, cname & ": SENTINEL: a whole-direction outage stalls the exchange for D ("
              & integer'image(exm) & " cycles)");
        end if;
        if (CHECK_MASK / 2) mod 2 = 1 then
          chk(exm <= lim, cname & ": STALL BOUND: longest exchange " & integer'image(exm)
              & " cycles <= reference " & integer'image(ref_max) & " + 3 x T_RTO = " & integer'image(lim));
        end if;
      end if;
      tick(200);
    end procedure;
  begin
    t_hb <= to_unsigned(THB, 32); t_rto <= to_unsigned(TRTO, 32); t_fat <= to_unsigned(TFAT, 32);
    tick(10); rst <= '0'; tick(10);
    run_case("R0 no fall", 0, 0);
    chk(ref_max > 0, "R0: SENTINEL: the reference exchange took time");
    if FALLS > 0 then
    run_case("F1 A->B lane falls 50 us", 0, 50);
    run_case("F2 A->B lane falls 500 us", 0, 500);
    run_case("F3 A->B lane falls 1400 us", 0, 1400);
    run_case("F4 B->A lane falls 50 us", 1, 50);
    run_case("F5 B->A lane falls 500 us", 1, 500);
    run_case("F6 B->A lane falls 1400 us", 1, 1400);
    if NL > 1 then
      run_case("F7 A->B all lanes but one fall 1400 us", 0, 1400, NL - 1);
      run_case("F8 B->A all lanes but one fall 1400 us", 1, 1400, NL - 1);
    end if;
    run_case("F9 A->B every lane falls 500 us (whole-direction outage)", 0, 500, NL);
    end if;
    if STORM > 0 then
      -- the storm: every lane both ways falls at random (gap 0-16 ms, down 0.3-2 ms), exchanges
      -- spaced by 100 us of compute, as on silicon under load
      ep_n := ep_n + 1;
      epoch <= std_logic_vector(to_unsigned(ep_n, 8)); sq_ep <= ep_n;
      nmsg_s <= STORM; cdly <= 100 * CPU;
      tick(1);
      run_start <= '1'; tick(1); run_start <= '0'; tick(2);
      storm_on <= '1';
      go(0) <= not go(0); go(1) <= not go(1);
      tick(4);
      tmo := true;
      for k in 1 to 400 * STORM * CPU loop
        wait until rising_edge(clk);
        if sq_done(0) = '1' and sq_done(1) = '1' then tmo := false; exit; end if;
      end loop;
      storm_on <= '0';
      report NAME & " S1 storm: exchanges " & integer'image(STORM) & "  exchange max A="
        & integer'image(sq_exmax(0) / CPU) & " B=" & integer'image(sq_exmax(1) / CPU) & " us"
        & "  > 3 T_RTO A/B=" & integer'image(n_long(0)) & "/" & integer'image(n_long(1))
        & "  > 500 us A/B=" & integer'image(n_vlong(0)) & "/" & integer'image(n_vlong(1))
        & "  rto A/B=" & integer'image(to_integer(k_rto(0))) & "/" & integer'image(to_integer(k_rto(1)))
        & "  failover A/B=" & integer'image(to_integer(k_fo(0))) & "/" & integer'image(to_integer(k_fo(1)))
        & "  data A/B=" & integer'image(usum(k_txd(0))) & "/" & integer'image(usum(k_txd(1)))
        & "  resent A/B=" & integer'image(usum(k_txr(0))) & "/" & integer'image(usum(k_txr(1)))
        & "  rxfalls A/B=" & integer'image(usum(k_rxf(0))) & "/" & integer'image(usum(k_rxf(1)))
        & "  delivered A=" & integer'image(sq_deliv(0)) & " B=" & integer'image(sq_deliv(1))
        severity note;
      chk(not tmo, "S1: both dies finished before the deadline");
      chk(sq_deliv(0) = STORM and sq_deliv(1) = STORM, "S1: every message delivered both ways");
      chk(sq_mism(0) = 0 and sq_mism(1) = 0, "S1: payload oracle");
      chk(fatal(0) = '0' and fatal(1) = '0' and proto_err(0) = '0' and proto_err(1) = '0', "S1: no fatal, no protocol error");
      cdly <= 0; nmsg_s <= NMSG; tick(10);
    end if;
    report NAME & ": " & integer'image(c) & " checks, " & integer'image(e) & " errors" severity note;
    if e = 0 and c > 0 then
      report NAME & ": PASS" severity note;
    else
      report NAME & ": FAIL" severity failure;
    end if;
    std.env.finish;
  end process;
end architecture;
