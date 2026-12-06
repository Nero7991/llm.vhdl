-- sim/tp_link_chan_model.vhd -- one simplex Aurora lane for the tp_link benches (TP spec
-- 2026-12-02 phase 2a). Extends sim/jc_link_chan_model.vhd's two kinds of down to what 2a names:
--   latency LAT (per-lane skew between instances), no RX backpressure;
--   burst bit errors: with probability p_burst a frame gets a run of 1..burst_max flipped bits in
--     one random beat (beat index < MAXB, so short frames are hit less often; counted only when
--     applied);
--   frame drops: with probability p_drop a whole frame vanishes; p_ackdrop drops ACK frames only;
--     ack_win / data_win drop every ACK / DATA frame that STARTS while they are high;
--   rx_down: the RX side alone falls (the measured failure): rx_up low, beats in flight and every
--     beat the sender keeps sending are lost, the sender sees nothing (tx_up stays high);
--   full_down: both sides fall: tx_up low (the sender's Aurora accepts nothing), rx_up low;
--   tx_hold: the sender's Aurora stalls with its channel up (tready low, tx_up and rx_up high, beats
--     already in flight still arrive): the sender's TX FIFO fills to its limit and drains at the
--     lane clock on release (the backlog burst of the RX-depth case, tb_tp_card_link BKLOG);
--   capture / replay: cap_req arms capture of the next frame of type cap_typ (default DATA); rep_req injects the captured
--     frame verbatim between two sender frames (sender held off with tready low meanwhile), the
--     stale-chunk injection of the epoch case.
-- Frame types are read from the first beat (word 0 bits 31:24, rtl/tp_link_pkg.vhd).
-- METAVALUE GUARD (2026-12-05, docs/debugging/2026-12-05_soak-beyond-k1-x-crc.md): every beat the
--   lane accepts is a CRC input (header and payload beats on both ends; the trailer is the CRC).
--   rtl/jc_loader_pkg.vhd crc32_bit treats a 'U'/'X' data bit as a match, so in GHDL a metavalue
--   beat erases CRC state and a corrupted frame can pass the trailer check.  An accepted beat with
--   any bit not '0'/'1' (is_x) is therefore reported at severity error ("CRC input metavalue";
--   the first 3 per lane, all counted), which every bench and mutation script reads as a failure.
--   Silicon holds no metavalues; this keeps a mutant (or an RTL change) that leaves data
--   uninitialised from passing or failing for a reason that exists only in the simulator.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity tp_link_chan_model is
  generic(W : positive := 2; LAT : positive := 8; MAXB : positive := 40;
          S1 : positive := 1; S2 : positive := 2);
  port(
    clk       : in  std_logic;
    s_tdata   : in  std_logic_vector(32*W-1 downto 0);
    s_tlast   : in  std_logic;
    s_tvalid  : in  std_logic;
    s_tready  : out std_logic;
    m_tdata   : out std_logic_vector(32*W-1 downto 0) := (others => '0');
    m_tlast   : out std_logic := '0';
    m_tvalid  : out std_logic := '0';
    tx_up     : out std_logic;
    rx_up     : out std_logic;
    p_burst, p_drop, p_ackdrop : in real := 0.0;
    burst_max : in positive := 4;
    ack_win, data_win : in std_logic := '0';
    rx_down, full_down : in std_logic := '0';
    tx_hold   : in std_logic := '0';
    cap_req, rep_req : in std_logic := '0';
    cap_typ   : in std_logic_vector(7 downto 0) := x"D1";   -- the frame type cap_req captures
    n_frames, n_burst, n_drop, n_ackdrop, n_cut, n_rep, n_dn : out natural := 0);
end entity;

architecture sim of tp_link_chan_model is
  type d_t is array (0 to LAT-1) of std_logic_vector(32*W-1 downto 0);
  type cap_t is array (0 to 1023) of std_logic_vector(32*W-1 downto 0);
  signal repl : std_logic := '0';
begin
  s_tready <= not full_down and not repl and not tx_hold;
  tx_up <= not full_down;
  rx_up <= not (rx_down or full_down);

  process(clk)
    variable dd : d_t := (others => (others => '0'));
    variable dv, dl : std_logic_vector(0 to LAT-1) := (others => '0');
    variable sd1 : positive := S1;
    variable sd2 : positive := S2;
    variable u : real;
    variable b : std_logic_vector(32*W-1 downto 0);
    variable v, lst, dn : std_logic;
    variable infr, fdrop, fcut, fburst : boolean := false;
    variable bi, bbeat, bbit, blen : natural := 0;
    variable typ : std_logic_vector(7 downto 0);
    variable cap : cap_t;
    variable cap_n, rep_i : natural := 0;
    variable cap_arm, capping, rep_pend : boolean := false;
    variable kf, kb, kd, ka, kc, kr, kn : natural := 0;
    variable kx : natural := 0;                             -- metavalue beats accepted
    variable dn_d : std_logic := '0';
  begin
    if rising_edge(clk) then
      dn := rx_down or full_down;
      if dn = '1' and dn_d = '0' then kn := kn + 1; end if;   -- channel_up falls
      dn_d := dn;
      m_tdata <= dd(LAT-1); m_tvalid <= dv(LAT-1) and not dn; m_tlast <= dl(LAT-1);
      for k in LAT-1 downto 1 loop dd(k) := dd(k-1); dv(k) := dv(k-1); dl(k) := dl(k-1); end loop;
      v := '0'; b := (others => '0'); lst := '0';
      if cap_req = '1' then cap_arm := true; end if;
      if rep_req = '1' then rep_pend := true; end if;
      if repl = '1' then                                    -- replaying a captured frame
        b := cap(rep_i); v := '1';
        if rep_i = cap_n - 1 then lst := '1'; repl <= '0'; kr := kr + 1; else rep_i := rep_i + 1; end if;
      elsif s_tvalid = '1' and full_down = '0' and tx_hold = '0' then
        b := s_tdata; lst := s_tlast;
        if not infr then                                    -- a frame starts: decide its fate
          infr := true; bi := 0; kf := kf + 1; fcut := false;
          typ := b(31 downto 24);
          uniform(sd1, sd2, u); fdrop := u < p_drop;
          uniform(sd1, sd2, u);
          if typ = x"A2" and (ack_win = '1' or u < p_ackdrop) then fdrop := true; ka := ka + 1; end if;
          if typ = x"D1" and data_win = '1' then fdrop := true; end if;
          if fdrop then kd := kd + 1; end if;
          uniform(sd1, sd2, u); fburst := u < p_burst;
          uniform(sd1, sd2, u); bbeat := natural(floor(u * real(MAXB)));
          uniform(sd1, sd2, u); bbit := natural(floor(u * real(32*W)));
          uniform(sd1, sd2, u); blen := 1 + natural(floor(u * real(burst_max)));
          if cap_arm and typ = cap_typ then capping := true; cap_arm := false; cap_n := 0; end if;
        end if;
        if capping then cap(cap_n) := b; cap_n := cap_n + 1; end if;
        if fburst and bi = bbeat and not fdrop then
          for k in 0 to 32*W-1 loop
            if k >= bbit and k < bbit + blen then b(k) := not b(k); end if;
          end loop;
          kb := kb + 1;
        end if;
        if is_x(s_tdata) then                               -- the metavalue guard
          kx := kx + 1;
          if kx <= 3 then
            report "tp_link_chan_model: CRC input metavalue: accepted lane beat " & to_hstring(s_tdata)
                 & " (beat " & integer'image(bi) & " of frame " & integer'image(kf) & ", metavalue beats "
                 & integer'image(kx) & ")" severity error;
          end if;
        end if;
        v := '1';
        if fdrop then v := '0'; end if;
        if rx_down = '1' then
          v := '0';
          if not fcut then kc := kc + 1; fcut := true; end if;
        end if;
        bi := bi + 1;
        if s_tlast = '1' then infr := false; capping := false; end if;
      elsif rep_pend and not infr and cap_n > 0 and s_tvalid = '0' and full_down = '0' and tx_hold = '0' then
        repl <= '1'; rep_i := 0; rep_pend := false;
      end if;
      dd(0) := b; dv(0) := v; dl(0) := lst;
      if dn = '1' then dv := (others => '0'); end if;
      n_frames <= kf; n_burst <= kb; n_drop <= kd; n_ackdrop <= ka; n_cut <= kc; n_rep <= kr; n_dn <= kn;
    end if;
  end process;
end architecture;
