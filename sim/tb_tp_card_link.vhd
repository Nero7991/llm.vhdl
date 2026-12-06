-- sim/tb_tp_card_link.vhd -- gate row for rtl/tp_card_link.vhd (TP phase 3 plan
-- docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 4).  Two wrappers back to back, die 0 in
-- role 0 and die 1 in role 1 with the SAME generics (one image), each with its own clk_core
-- (200 MHz and 200 MHz - 100 ppm) through the wrappers' own rtl/async_fifo.vhd lane FIFOs; the A->B
-- channels (cores 0-3, GT channels 0, 2, 4, 6) run on a 161.13 MHz lane clock and the B->A
-- channels (cores 4-7, channels 8-14) on 161.13 MHz + 100 ppm, each over
-- sim/tp_link_chan_model.vhd.  Only the measured directions are wired: die 0's TX side of cores
-- 4-7, die 1's TX side of cores 0-3 and the matching RX sides connect to nothing (tready and
-- channel_up low), so a role mux that puts a die on the wrong side delivers nothing.
--
-- Each die's llama_top model walks the exchange sequence (NBLK blocks x (mixer, FFN) messages on
-- slots 0/1, then the ARGX pair, per position): waits tx_free(slot), arms the RX copy (key,
-- slot), writes the message through the TX TAP in one of three orders (a burst of whole groups in
-- order; a random group order of single-element writes with junk in the disabled lanes; whole
-- groups with gaps), pulses tap_done, waits rx_set(slot), then frees the slot after a random
-- VEC_RES3 delay.  Payloads are PRBS-31 from (epoch, key, die) (sim/tp_link_tb_pkg.vhd).
--
-- ORACLE (independent of the sender and of the wrapper's buffers): at rx_set(slot) the bench's
-- own copy of rxm (built only from the rxm_we / rxm_wa / rxm_wd writes) must hold the PEER's
-- PRBS message regenerated from the key this die armed, and rx_set_exp / rx_set_rcrc the peer's
-- values; no rxm write may land in a slot between its rx_set and its rx_free.
-- CHECK_MASK (attribution controls, sim/mutate_tp_card_link.sh): bit 0 the rxm / exponent / ARGX
-- value oracle, bit 1 no rxm write into a set slot, bit 2 the masks (no frame on a masked TX
-- lane's channel, no commit on a masked RX lane), bit 3 liveness (every case completes before its
-- deadline, every lane carried frames in C1, no fatal / abort / protocol / ordinal / wrapper error),
-- bit 4 dn_coinc's exact counts, bit 5 SOAK's counters, bit 6 the counter page against the
-- bench's own counts.  With bit 3 off a case that misses its deadline is abandoned, not failed.
-- Cases: C1 clean 4x4; C2 burst errors and frame drops at per-lane rates ordered like the measured
-- BERs (scaled up so a short run sees them); C3 lane masks (die 0 TX lane 1, die 1 TX lane 0, die 1
-- RX lane 3); C4 a dead lane, a 100 us down, three 1 us downs (two 2 us apart: coincident; one
-- isolated) and failover; C5 SOAK on both dies with burst errors.  LONGDN = 1 adds C6, 1 ms and
-- 50 ms downs (not a gate default).
--
-- 2026-12-05 floor ruling (tp1-ledger.md; the clk_core >= 166 floor replaced by the RX depth
-- guarantee in rtl/tp_card_link.vhd's header).  Generics, defaults keep C1-C5 as they were:
--   CLK_MHZ     both dies' clk_core (die 1 at -100 ppm); 200 keeps the original half periods.
--   ARGX_EXACT  1 = the original exact c_argx_tx = NPOS check (timing-dependent: 5 vs 4 at 125 MHz
--               in C2); 0 (default) = the bound NPOS <= c_argx_tx <= NPOS + the frames the case's
--               injected faults removed (bursts, drops, cuts, channel_up falls, frames on a lane the
--               receiver masks): every extra ARGX send needs one lost ARGX or ACK frame or a failover.
--   BKLOG       1 = run only C7 at the card's shape (TPNG 640, CHUNK_BEATS 256, 5 chunks): die 0's
--               four TX lanes stall (channel up, tready low, sim/tp_link_chan_model.vhd tx_hold) for
--               HOLD_US from the first DATA header on core 0, filling its TX lane FIFOs to their
--               limit, then release (the backlog drains at the lane clock into die 1's RX FIFOs);
--               then die 1's four TX lanes the same from its next DATA header on core 4.  Checks: every C1-C5 per-case check
--               (value oracle on every message), the held TX FIFOs reached full (bit 3 sentinel),
--               bit 7 zero lane FIFO overflow and peak RX occupancy <= LFIFO_DEPTH + RX_MARGIN,
--               bit 8 an overflow (if any) is caught: fatal, wrap_err with werr bit 6, the peer's
--               peer_abort.  Peak occupancies (each FIFO's write-side used_w, from the wrappers'
--               OBS ports; GHDL 1.0 has no generate index in an external name) are reported.
--   RX_DEPTH    the wrappers' RX_LFIFO_DEPTH (the mutation teeth set it below the requirement).
--
-- 2026-12-05 SOAK pacing (tp1-ledger.md; rtl/tp_card_link.vhd header, PACING):
--   C8          (default suite, after C5) SOAK on both dies, 3 positions, no injected faults, with
--               die 1's clk_core SLOWF times slower than nominal for the whole case (die 0 nominal).
--               Checks as C5 (soak_done on both dies, c_soak_ok = c_soak_tx = 3 x (N_EXCH+1),
--               c_soak_bad 0, no fatal / protocol / ordinal / wrapper error, no rxm write), plus
--               the SENTINEL that die 1 really ran SLOWF times slower (edge counts of both clocks
--               over the case, within 1%).  Mutant W10 (sim/mutate_tp_card_link.sh: the pacing
--               removed) must fail it.
--   SLOWF       C8's slow-down factor for die 1 (default 3).
--   ARGX_LOSE   1 = in C1 the A->B channels (cores 0-3, which carry die 0's ACK chunks to die 1)
--               drop every ACK chunk (sim/tp_link_chan_model.vhd ack_win) for 2 x T_RTO + 200
--               die-1 cycles from die 1's first ARGX send, so that ARGX's acknowledgement is lost
--               and die 1 resends it at least once whatever the timing (SENTINEL: die 1's
--               c_argx_tx > NPOS in C1).  The dropped ACKs count as channel drops, so the bound
--               (ARGX_EXACT 0) absorbs them and the exact check (ARGX_EXACT 1) fails in C1.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use work.tp_link_pkg.all;
use work.tp_link_tb_pkg.all;

entity tb_tp_card_link is
  generic(
    CHECK_MASK : natural := 511;
    NPOS       : positive := 4;
    LONGDN     : natural := 0;
    CLK_MHZ    : positive := 200;
    ARGX_EXACT : natural := 0;
    BKLOG      : natural := 0;
    HOLD_US    : positive := 5;
    RX_DEPTH   : positive := 512;
    SLOWF      : positive := 3;
    ARGX_LOSE  : natural := 0);
end entity;

architecture sim of tb_tp_card_link is
  constant NAME  : string := "tb_tp_card_link";
  constant NT    : positive := 4;
  constant NCORE : positive := 8;
  function sel(c : boolean; a, b : positive) return positive is
  begin
    if c then return a; else return b; end if;
  end function;
  function half(mhz : positive; slow : boolean) return time is
  begin
    if mhz = 200 then                                   -- the original literals, unchanged
      if slow then return 2.50025 ns; else return 2.5 ns; end if;
    end if;
    if slow then return (500.0 / real(mhz)) * 1.0001 * 1 ns; else return (500.0 / real(mhz)) * 1 ns; end if;
  end function;
  constant TPNG  : positive := sel(BKLOG = 1, 640, 32);
  constant CB    : positive := sel(BKLOG = 1, 256, 16);
  constant NBLK  : positive := 2;
  constant NEX   : positive := 2 * NBLK;
  constant CPU   : positive := CLK_MHZ;
  constant TXD   : positive := 64;                      -- the wrappers' LFIFO_DEPTH (TX)
  -- tp_card_link's RX_MARGIN, recomputed here for the bound check (LANE_FLIGHT 256 default)
  constant RXMARG : natural := 2 + 256 + (2 + (4 * CPU + 160) / 161) + (4 * 162 + CPU - 1) / CPU + 8;

  subtype g128 is std_logic_vector(127 downto 0);
  type rxm_t is array (0 to 2*TPNG-1) of g128;
  type rxm2 is array (0 to 1) of rxm_t;
  subtype sl2 is std_logic_vector(0 to 1);
  type v2_2 is array (0 to 1) of std_logic_vector(1 downto 0);
  type v4_2 is array (0 to 1) of std_logic_vector(NT-1 downto 0);
  type v8_2 is array (0 to 1) of std_logic_vector(7 downto 0);
  type vc_2 is array (0 to 1) of std_logic_vector(NCORE-1 downto 0);
  type vd_2 is array (0 to 1) of std_logic_vector(NCORE*64-1 downto 0);
  type u32_2 is array (0 to 1) of unsigned(31 downto 0);
  type w32_2 is array (0 to 1) of std_logic_vector(31 downto 0);
  type w16_2 is array (0 to 1) of std_logic_vector(15 downto 0);
  type u16_2 is array (0 to 1) of unsigned(15 downto 0);
  type u17_2 is array (0 to 1) of unsigned(16 downto 0);
  type u8_2 is array (0 to 1) of unsigned(7 downto 0);
  type g_2 is array (0 to 1) of g128;
  type nat2 is array (0 to 1) of natural;
  type nat_c is array (0 to NCORE-1) of natural;
  type real_c is array (0 to NCORE-1) of real;

  signal clk : sl2 := "00";
  signal la, lb : std_logic := '0';
  signal rst : std_logic := '1';
  signal start, role, soak : sl2 := "00";
  signal start_t, go_t : sl2 := "00";
  signal epoch : v8_2 := (others => x"00");
  signal tx_en, rx_en : v4_2 := (others => (others => '1'));
  signal core_rst : vc_2 := (others => (others => '0'));
  signal t_hb, t_rto, t_fat : u32_2 := (others => (others => '0'));
  signal soak_n : u17_2 := (others => (others => '0'));
  signal tap_we, tap_slot, tap_done, rx_arm, rx_arm_slot, rx_arm_ready, rxm_we : sl2 := "00";
  signal tap_gaddr, rxm_wa : u16_2 := (others => (others => '0'));
  signal tap_be : v8_2 := (others => x"00");
  signal tap_data, rxm_wd : g_2 := (others => (others => '0'));
  signal tap_key, rx_arm_key, argx_key, argx_rx_key : u32_2 := (others => (others => '0'));
  signal tap_exp, tap_rcrc, rx_set_exp, rx_set_rcrc : w32_2 := (others => (others => '0'));
  signal argx_val, argx_idx, argx_rx_val, argx_rx_idx, cp_data : w32_2 := (others => (others => '0'));
  signal argx_exp, argx_rx_exp : w16_2 := (others => (others => '0'));
  signal argx_send, argx_acked, argx_rx_valid : sl2 := "00";
  signal tx_free, rx_set, rx_free : v2_2 := (others => "00");
  signal running, ready, fatal, peer_abort, proto_err, ord_err, wrap_err, soak_done : sl2;
  signal cp_addr : u8_2 := (others => (others => '0'));
  signal aur_tx_clk, aur_rx_clk, aur_tx_tlast, aur_tx_tvalid, aur_tx_tready, aur_tx_up : vc_2 := (others => (others => '0'));
  signal aur_rx_tlast, aur_rx_tvalid, aur_rx_up, core_rst_o : vc_2 := (others => (others => '0'));
  signal aur_tx_tdata, aur_rx_tdata : vd_2 := (others => (others => '0'));
  -- channels: core k, sender die = 0 for k < 4, 1 otherwise
  signal p_burst, p_drop : real_c := (others => 0.0);
  signal rxdn : std_logic_vector(0 to NCORE-1) := (others => '0');
  signal n_frames, n_burst, n_drop, n_dn, n_cut : nat_c;
  signal txhold : std_logic_vector(0 to NCORE-1) := (others => '0');
  signal ackw : std_logic_vector(0 to NCORE-1) := (others => '0');      -- ack_win per channel
  signal alose_arm, alose_done : std_logic := '0';                      -- ARGX_LOSE (C1)
  signal slow1 : positive := 1;                                         -- die 1 clock divisor (C8)
  signal ne0, ne1 : natural := 0;                                       -- rising edges of clk(0), clk(1)
  signal hd_arm, hd_seen : std_logic_vector(0 to 1) := "00";   -- C7: a DATA header left die d's core 4d
  -- peak write-side occupancy of each die's lane FIFOs (index d * NCORE + k)
  type nat_dc is array (0 to 2*NCORE-1) of natural;
  signal pk_rx, pk_tx : nat_dc := (others => 0);
  type vo_2 is array (0 to 1) of std_logic_vector(NCORE*16-1 downto 0);
  signal obs_rx, obs_tx : vo_2;
  -- the llama_top models
  signal sq_npos : nat2 := (others => 0);
  signal sq_ep : natural := 0;
  signal killed : std_logic := '0';
  signal sq_done : sl2 := "11";
  signal sq_deliv, sq_mism, sq_axm : nat2 := (others => 0);
  signal rxmm : rxm2 := (others => (others => (others => '0')));
  signal wr_viol, nwr : nat2 := (others => 0);   -- cumulative: set-slot writes, all rxm writes
  signal sq_stage, sq_key : nat2 := (others => 0);
  signal rxv : v2_2 := (others => "00");          -- llama_top's rx_valid: set by rx_set, cleared by rx_free

  function bit_on(b : natural) return boolean is
  begin
    return ((CHECK_MASK / (2**b)) mod 2) = 1;
  end function;
  -- the PRBS message of (epoch, key, die) as groups: group g = words 4g..4g+3
  procedure msg_group(st : inout std_logic_vector(30 downto 0); g : out g128) is
    variable wd : std_logic_vector(31 downto 0);
  begin
    for j in 0 to 3 loop
      tpb_next(st, wd);
      g(32*j+31 downto 32*j) := wd;
    end loop;
  end procedure;
begin
  clk(0) <= not clk(0) after half(CLK_MHZ, false);   -- CLK_MHZ (200 by default)
  -- CLK_MHZ - 100 ppm, slow1 times slower in C8 (slow1 = 1: the original half period exactly)
  process
  begin
    wait for half(CLK_MHZ, true) * slow1;
    clk(1) <= not clk(1);
  end process;
  process(clk(0)) begin if rising_edge(clk(0)) then ne0 <= ne0 + 1; end if; end process;
  process(clk(1)) begin if rising_edge(clk(1)) then ne1 <= ne1 + 1; end if; end process;

  -- ARGX_LOSE: from die 1's first ARGX send in C1, drop every ACK chunk on cores 0-3 for
  -- 2 x T_RTO + 200 die-1 cycles (die 1's ARGX is then acknowledged only after a resend)
  alose : process
  begin
    wait until alose_arm = '1';
    wait until rising_edge(clk(1)) and argx_send(1) = '1';
    ackw(0 to 3) <= "1111";
    for i in 1 to 2 * to_integer(t_rto(1)) + 200 loop wait until rising_edge(clk(1)); end loop;
    ackw(0 to 3) <= "0000";
    alose_done <= '1';
    wait until alose_arm = '0';
    alose_done <= '0';
  end process;
  la <= not la after 3.10309 ns;                     -- 161.13 MHz
  lb <= not lb after 3.10278 ns;                     -- 161.13 MHz + 100 ppm

  gen_die : for d in 0 to 1 generate
    role(d) <= '1' when d = 1 else '0';
    dut : entity work.tp_card_link
      generic map(N_TX => NT, N_RX => NT, NCORE => NCORE, TPNG => TPNG, CHUNK_BEATS => CB,
                  CYC_PER_US => CPU, N_EXCH => NEX, LFIFO_DEPTH => TXD, RX_LFIFO_DEPTH => RX_DEPTH,
                  OBS => true)
      port map(
        clk => clk(d), rst => rst, start => start(d), cfg_role => role(d), cfg_epoch => epoch(d),
        cfg_tx_en => tx_en(d), cfg_rx_en => rx_en(d), cfg_core_rst => core_rst(d),
        cfg_t_hb => t_hb(d), cfg_t_rto => t_rto(d), cfg_t_fatal => t_fat(d),
        cfg_soak => soak(d), cfg_soak_n => soak_n(d), core_rst_o => core_rst_o(d),
        tap_we => tap_we(d), tap_slot => tap_slot(d), tap_gaddr => tap_gaddr(d), tap_be => tap_be(d),
        tap_data => tap_data(d), tap_done => tap_done(d), tap_key => tap_key(d), tap_exp => tap_exp(d),
        tap_rcrc => tap_rcrc(d), tx_free => tx_free(d),
        rx_arm => rx_arm(d), rx_arm_slot => rx_arm_slot(d), rx_arm_key => rx_arm_key(d),
        rx_arm_ready => rx_arm_ready(d), rxm_we => rxm_we(d), rxm_wa => rxm_wa(d), rxm_wd => rxm_wd(d),
        rx_set => rx_set(d), rx_set_exp => rx_set_exp(d), rx_set_rcrc => rx_set_rcrc(d),
        rx_free => rx_free(d),
        argx_send => argx_send(d), argx_key => argx_key(d), argx_val => argx_val(d),
        argx_idx => argx_idx(d), argx_exp => argx_exp(d), argx_acked => argx_acked(d),
        argx_rx_valid => argx_rx_valid(d), argx_rx_key => argx_rx_key(d),
        argx_rx_val => argx_rx_val(d), argx_rx_idx => argx_rx_idx(d), argx_rx_exp => argx_rx_exp(d),
        running => running(d), ready => ready(d), fatal => fatal(d), peer_abort => peer_abort(d),
        proto_err => proto_err(d), ord_err => ord_err(d), wrap_err => wrap_err(d),
        soak_done => soak_done(d), cp_addr => cp_addr(d), cp_data => cp_data(d),
        aur_tx_clk => aur_tx_clk(d), aur_tx_tdata => aur_tx_tdata(d), aur_tx_tlast => aur_tx_tlast(d),
        aur_tx_tvalid => aur_tx_tvalid(d), aur_tx_tready => aur_tx_tready(d), aur_tx_up => aur_tx_up(d),
        aur_rx_clk => aur_rx_clk(d), aur_rx_tdata => aur_rx_tdata(d), aur_rx_tlast => aur_rx_tlast(d),
        aur_rx_tvalid => aur_rx_tvalid(d), aur_rx_up => aur_rx_up(d),
        obs_rx_lvl => obs_rx(d), obs_tx_lvl => obs_tx(d));

    -- start pulses in the die's own clock (main toggles start_t)
    process
    begin
      wait on start_t(d);
      wait until rising_edge(clk(d));
      start(d) <= '1';
      wait until rising_edge(clk(d));
      start(d) <= '0';
    end process;

    -- the bench's rxm: written only by the wrapper's rxm port; a write into a set slot is counted
    process(clk(d))
      variable setf : std_logic_vector(1 downto 0) := "00";
      variable s : natural;
      variable nv, nw : natural := 0;
    begin
      if rising_edge(clk(d)) then
        if rxm_we(d) = '1' then
          s := to_integer(rxm_wa(d)) / TPNG;
          if setf(s) = '1' or rx_set(d)(s) = '1' then
            nv := nv + 1;
            report NAME & ": die " & integer'image(d) & " rxm write into slot " & integer'image(s)
                 & " between its rx_set and rx_free" severity note;
          end if;
          rxmm(d)(to_integer(rxm_wa(d))) <= rxm_wd(d);
          nw := nw + 1;
        end if;
        for k in 0 to 1 loop
          if rx_set(d)(k) = '1' then setf(k) := '1'; end if;
          if rx_free(d)(k) = '1' then setf(k) := '0'; end if;
        end loop;
        wr_viol(d) <= nv;
        nwr(d) <= nw;
        rxv(d) <= setf;
      end if;
    end process;

    -- the llama_top model
    seq : process
      variable s1v : positive := 11 + 7 * d;
      variable s2v : positive := 23 + 5 * d;
      variable u : real;
      variable key : unsigned(31 downto 0);
      variable st : std_logic_vector(30 downto 0);
      variable grp : g128;
      variable msg : rxm_t;
      type perm_t is array (0 to TPNG-1) of natural;
      variable pm : perm_t;
      variable tmp, j, sl, mode, deliv, mism, axm, mm, nw : natural;
      variable ex : boolean;
      procedure tk is
      begin
        wait until rising_edge(clk(d));
      end procedure;
      impure function rnd(n : natural) return natural is
      begin
        uniform(s1v, s2v, u);
        return natural(floor(u * real(n)));
      end function;
    begin
      tap_we(d) <= '0'; tap_done(d) <= '0'; rx_arm(d) <= '0'; rx_free(d) <= "00"; argx_send(d) <= '0';
      loop
        wait on go_t(d);
        sq_done(d) <= '0';
        deliv := 0; mism := 0; axm := 0; ex := false;
        for p in 0 to sq_npos(d) - 1 loop
          for o in 0 to NEX loop
            exit when killed = '1';
            if o = NEX then
              -- the argmax pair
              key := tp_key(p, NBLK - 1, 2);
              sq_stage(d) <= 1; sq_key(d) <= to_integer(key);
              while argx_acked(d) /= '1' and killed = '0' loop tk; end loop;
              exit when killed = '1';
              argx_key(d) <= key; argx_val(d) <= tpb_exp(sq_ep, key, d + 30);
              argx_idx(d) <= tpb_rcrc(sq_ep, key, d + 30);
              argx_exp(d) <= tpb_exp(sq_ep, key, d + 40)(15 downto 0);
              argx_send(d) <= '1'; tk; argx_send(d) <= '0';
              sq_stage(d) <= 2;
              while not (argx_rx_valid(d) = '1' and argx_rx_key(d) = key) and killed = '0' loop tk; end loop;
              exit when killed = '1';
              mm := 0;
              if argx_rx_val(d) /= tpb_exp(sq_ep, key, 1 - d + 30) then mm := mm + 1; end if;
              if argx_rx_idx(d) /= tpb_rcrc(sq_ep, key, 1 - d + 30) then mm := mm + 1; end if;
              if argx_rx_exp(d) /= tpb_exp(sq_ep, key, 1 - d + 40)(15 downto 0) then mm := mm + 1; end if;
              axm := axm + mm;
              deliv := deliv + 1;                     -- arrival (bit 3); values are bit 0's
              next;
            end if;
            key := tp_key(p, o / 2, o mod 2);
            sl := o mod 2;
            sq_stage(d) <= 3; sq_key(d) <= to_integer(key);
            while tx_free(d)(sl) /= '1' and killed = '0' loop tk; end loop;
            sq_stage(d) <= 4;
            while rx_arm_ready(d) /= '1' and killed = '0' loop tk; end loop;
            exit when killed = '1';
            -- arm the copy before the TX tap starts (as early as the key is known)
            rx_arm(d) <= '1'; rx_arm_key(d) <= key;
            if sl = 1 then rx_arm_slot(d) <= '1'; else rx_arm_slot(d) <= '0'; end if;
            tk; rx_arm(d) <= '0';
            -- our message, one of three write orders
            st := tpb_seed(sq_ep, key, d);
            for g in 0 to TPNG-1 loop msg_group(st, grp); msg(g) := grp; end loop;
            mode := (p + o + d) mod 3;
            if sl = 1 then tap_slot(d) <= '1'; else tap_slot(d) <= '0'; end if;
            if mode = 1 then
              for g in 0 to TPNG-1 loop pm(g) := g; end loop;
              for g in TPNG-1 downto 1 loop
                j := rnd(g + 1); tmp := pm(g); pm(g) := pm(j); pm(j) := tmp;
              end loop;
              for gi in 0 to TPNG-1 loop
                j := rnd(8);
                for e in 0 to 7 loop
                  tap_we(d) <= '1'; tap_gaddr(d) <= to_unsigned(pm(gi), 16);
                  tap_be(d) <= (others => '0'); tap_be(d)((e + j) mod 8) <= '1';
                  tap_data(d) <= (others => '1');           -- junk in the disabled lanes
                  tap_data(d)(16*((e + j) mod 8)+15 downto 16*((e + j) mod 8))
                    <= msg(pm(gi))(16*((e + j) mod 8)+15 downto 16*((e + j) mod 8));
                  tk;
                  if rnd(4) = 0 then tap_we(d) <= '0'; tk; end if;
                end loop;
              end loop;
            else
              for g in 0 to TPNG-1 loop
                tap_we(d) <= '1'; tap_gaddr(d) <= to_unsigned(g, 16); tap_be(d) <= x"FF";
                tap_data(d) <= msg(g);
                tk;
                if mode = 2 then tap_we(d) <= '0'; tk; tk; end if;
              end loop;
            end if;
            tap_we(d) <= '0';
            tap_done(d) <= '1'; tap_key(d) <= key;
            tap_exp(d) <= tpb_exp(sq_ep, key, d); tap_rcrc(d) <= tpb_rcrc(sq_ep, key, d);
            tk; tap_done(d) <= '0';
            -- the peer's message lands in rxm; check it at rx_set
            sq_stage(d) <= 5;
            while rxv(d)(sl) /= '1' and killed = '0' loop tk; end loop;
            sq_stage(d) <= 6;
            exit when killed = '1';
            mm := 0;
            if rx_set_exp(d) /= tpb_exp(sq_ep, key, 1 - d) then mm := mm + 1; end if;
            if rx_set_rcrc(d) /= tpb_rcrc(sq_ep, key, 1 - d) then mm := mm + 1; end if;
            st := tpb_seed(sq_ep, key, 1 - d);           -- the PEER's stream, regenerated
            nw := 0;
            for g in 0 to TPNG-1 loop
              msg_group(st, grp);
              if rxmm(d)(sl * TPNG + g) /= grp then nw := nw + 1; end if;
            end loop;
            if nw > 0 then
              report NAME & ": die " & integer'image(d) & " key " & integer'image(to_integer(key))
                   & " slot " & integer'image(sl) & ": " & integer'image(nw) & " of "
                   & integer'image(TPNG) & " rxm groups wrong at rx_set" severity note;
            end if;
            mm := mm + nw;
            deliv := deliv + 1;                       -- arrival (bit 3); values are bit 0's
            mism := mism + mm;
            -- VEC_RES3 runs, then its done frees the slot
            tmp := rnd(40);
            for i in 1 to tmp loop tk; end loop;
            rx_free(d)(sl) <= '1'; tk; rx_free(d)(sl) <= '0';
          end loop;
          exit when killed = '1';
        end loop;
        sq_deliv(d) <= deliv; sq_mism(d) <= mism; sq_axm(d) <= axm;
        sq_done(d) <= '1';
      end loop;
    end process;
  end generate;

  -- the lanes: cores 0-3 die 0 -> die 1 on la, cores 4-7 die 1 -> die 0 on lb
  gch : for k in 0 to NCORE-1 generate
    constant SD : natural := k / 4;          -- sender die
    constant RD : natural := 1 - k / 4;
    signal lck : std_logic;
    signal s_tready, t_up, r_up, m_tlast, m_tvalid : std_logic;
    signal m_tdata : std_logic_vector(63 downto 0);
  begin
    lck <= la when SD = 0 else lb;
    aur_tx_clk(SD)(k) <= lck;  aur_rx_clk(RD)(k) <= lck;
    -- the unwired sides: the other die's TX side and the sender's RX side of this core
    aur_tx_clk(RD)(k) <= lck;  aur_rx_clk(SD)(k) <= lck;
    aur_tx_tready(RD)(k) <= '0';  aur_tx_up(RD)(k) <= '0';
    aur_rx_tvalid(SD)(k) <= '0';  aur_rx_tlast(SD)(k) <= '0';  aur_rx_up(SD)(k) <= '0';
    aur_rx_tdata(SD)(64*k+63 downto 64*k) <= (others => '0');
    ch : entity work.tp_link_chan_model
      generic map(W => 2, LAT => 6 + 3 * k, MAXB => 20, S1 => 101 + k, S2 => 307 + 2 * k)
      port map(
        clk => lck, s_tdata => aur_tx_tdata(SD)(64*k+63 downto 64*k), s_tlast => aur_tx_tlast(SD)(k),
        s_tvalid => aur_tx_tvalid(SD)(k), s_tready => s_tready,
        m_tdata => m_tdata, m_tlast => m_tlast, m_tvalid => m_tvalid,
        tx_up => t_up, rx_up => r_up,
        p_burst => p_burst(k), p_drop => p_drop(k), p_ackdrop => 0.0, burst_max => 6,
        ack_win => ackw(k), data_win => '0', rx_down => rxdn(k), full_down => '0', tx_hold => txhold(k),
        cap_req => '0', rep_req => '0',
        n_frames => n_frames(k), n_burst => n_burst(k), n_drop => n_drop(k), n_ackdrop => open,
        n_cut => n_cut(k), n_rep => open, n_dn => n_dn(k));
    aur_tx_tready(SD)(k) <= s_tready;  aur_tx_up(SD)(k) <= t_up;
    aur_rx_tdata(RD)(64*k+63 downto 64*k) <= m_tdata;
    aur_rx_tlast(RD)(k) <= m_tlast;  aur_rx_tvalid(RD)(k) <= m_tvalid;  aur_rx_up(RD)(k) <= r_up;
  end generate;

  -- occupancy monitors: each lane FIFO's write-side used_w (what its full flag, hence an overflow,
  -- is computed from), sampled in its write clock
  -- (the wrappers' OBS ports: w_level = used_w + 4, one write clock late)
  gmon : for d in 0 to 1 generate
    gk : for k in 0 to NCORE-1 generate
    begin
      process(aur_rx_clk(d)(k))
        variable u : integer;
      begin
        if rising_edge(aur_rx_clk(d)(k)) then
          u := to_integer(unsigned(obs_rx(d)(16*k+15 downto 16*k))) - 4;
          if u > pk_rx(d * NCORE + k) then pk_rx(d * NCORE + k) <= u; end if;
        end if;
      end process;
      process(clk(d))
        variable u : integer;
      begin
        if rising_edge(clk(d)) then
          u := to_integer(unsigned(obs_tx(d)(16*k+15 downto 16*k))) - 4;
          if u > pk_tx(d * NCORE + k) then pk_tx(d * NCORE + k) <= u; end if;
        end if;
      end process;
    end generate;
  end generate;

  -- C7's trigger: the first DATA frame header (type x"D1") leaving die d on core 4d (lane clock)
  ghd : for d in 0 to 1 generate
    process(aur_tx_clk(d)(4 * d))
    begin
      if rising_edge(aur_tx_clk(d)(4 * d)) then
        if hd_arm(d) = '0' then hd_seen(d) <= '0';
        elsif aur_tx_tvalid(d)(4 * d) = '1' and aur_tx_tready(d)(4 * d) = '1'
              and aur_tx_tdata(d)(256 * d + 31 downto 256 * d + 24) = x"D1" then
          hd_seen(d) <= '1';
        end if;
      end if;
    end process;
  end generate;

  main : process
    variable e, c, ncase, tot : natural := 0;
    variable tmo : boolean;
    variable fr0 : nat_c;
    variable v : std_logic_vector(31 downto 0);
    variable ep : natural := 0;
    variable bu, dr, cu, fl, xl : natural;
    variable wv0, nw0 : nat2 := (0, 0);

    procedure chk(ok : boolean; msg : string) is
    begin
      c := c + 1;
      if not ok then e := e + 1; report NAME & ": " & msg severity error; end if;
    end procedure;
    procedure chkb(b : natural; ok : boolean; msg : string) is
    begin
      if bit_on(b) then chk(ok, msg); end if;
    end procedure;
    procedure tick(n : natural) is
    begin
      for k in 1 to n loop wait until rising_edge(clk(0)); end loop;
    end procedure;
    procedure page(d : natural; a : natural; r : out std_logic_vector(31 downto 0)) is
    begin
      cp_addr(d) <= to_unsigned(a, 8);
      for k in 1 to 3 loop
        if d = 0 then wait until rising_edge(clk(0)); else wait until rising_edge(clk(1)); end if;
      end loop;
      r := cp_data(d);
    end procedure;
    procedure start_case(sk : std_logic; skn : natural) is
    begin
      ep := ep + 1;
      epoch <= (std_logic_vector(to_unsigned(ep, 8)), std_logic_vector(to_unsigned(ep, 8)));
      sq_ep <= ep;
      soak <= (sk, sk);
      soak_n <= (to_unsigned(skn, 17), to_unsigned(skn, 17));
      tick(2);
      start_t <= not start_t;
      tick(4);
      while not (ready(0) = '1' and ready(1) = '1') loop tick(1); end loop;
      fr0 := n_frames;
      wv0 := wr_viol; nw0 := nwr;
      bu := 0; dr := 0; cu := 0; fl := 0; xl := 0;
      for k in 0 to NCORE-1 loop
        bu := bu + n_burst(k); dr := dr + n_drop(k); cu := cu + n_cut(k); fl := fl + n_dn(k);
      end loop;
      ncase := ncase + 1;
    end procedure;
    procedure run_seq(np : natural; dl : natural; t : out boolean) is
      variable n : natural := 0;
    begin
      sq_npos <= (np, np);
      tick(1);
      go_t <= not go_t;
      tick(3);
      t := false;
      while not (sq_done(0) = '1' and sq_done(1) = '1') loop
        tick(1); n := n + 1;
        if n > dl then t := true; exit; end if;
      end loop;
      if t then
        for d in 0 to 1 loop
          report NAME & ": deadline: die " & integer'image(d) & " model at stage "
               & integer'image(sq_stage(d)) & " key " & integer'image(sq_key(d)) severity note;
        end loop;
        killed <= '1'; tick(4);
        while not (sq_done(0) = '1' and sq_done(1) = '1') loop tick(1); end loop;
        killed <= '0';
      end if;
    end procedure;
    procedure wait_idle(t : out boolean) is
      variable r : std_logic_vector(31 downto 0);
      variable n : natural := 0;
    begin
      t := false;
      for d in 0 to 1 loop
        loop
          page(d, 1, r);
          exit when r(10) = '1';
          n := n + 1;
          if n > 20000 then t := true; exit; end if;
        end loop;
      end loop;
    end procedure;
    -- the per-case checks every normal case shares
    procedure finish_case(nm : string; np : natural; tmo_in : boolean) is
      variable t : boolean;
      variable r : std_logic_vector(31 downto 0);
      variable m : natural := np * NEX;
      variable nrto, nfo, ncrc, nloss : natural;
    begin
      chkb(3, not tmo_in, nm & ": both dies completed every exchange before the deadline");
      if tmo_in and not bit_on(3) then
        report NAME & ": " & nm & " missed its deadline; abandoned (liveness check off)" severity note;
        return;
      end if;
      wait_idle(t);
      chkb(3, not t, nm & ": both TX sides idle (every message acknowledged)");
      for d in 0 to 1 loop
        chkb(0, sq_mism(d) = 0 and sq_axm(d) = 0,
             nm & ": die " & integer'image(d) & " oracle: " & integer'image(sq_mism(d))
             & " message mismatches, " & integer'image(sq_axm(d)) & " ARGX mismatches");
        chkb(3, sq_deliv(d) = np * (NEX + 1),
             nm & ": die " & integer'image(d) & " SENTINEL delivered " & integer'image(sq_deliv(d))
             & " of " & integer'image(np * (NEX + 1)));
        chkb(1, wr_viol(d) = wv0(d), nm & ": die " & integer'image(d) & " " & integer'image(wr_viol(d) - wv0(d))
             & " rxm writes into a set slot (rx_valid before the last copy write)");
        chkb(3, fatal(d) = '0' and peer_abort(d) = '0' and proto_err(d) = '0' and ord_err(d) = '0'
             and wrap_err(d) = '0', nm & ": die " & integer'image(d) & " no fatal / abort / protocol / "
             & "ordinal / wrapper error (" & std_logic'image(fatal(d)) & std_logic'image(peer_abort(d))
             & std_logic'image(proto_err(d)) & std_logic'image(ord_err(d)) & std_logic'image(wrap_err(d)) & ")");
        if wrap_err(d) = '1' then
          page(d, 22, r);
          report NAME & ": " & nm & " die " & integer'image(d) & " wrapper error bits "
               & integer'image(to_integer(unsigned(r))) severity note;
        end if;
        if bit_on(6) then
          page(d, 0, r); chk(r = x"54434C31", nm & ": page magic");
          page(d, 8, r); chk(to_integer(unsigned(r)) = m, nm & ": die " & integer'image(d)
            & " page c_msg_tx " & integer'image(to_integer(unsigned(r))) & " = " & integer'image(m));
          page(d, 9, r); chk(to_integer(unsigned(r)) = m, nm & ": die " & integer'image(d)
            & " page c_msg_rx " & integer'image(to_integer(unsigned(r))) & " = " & integer'image(m));
          page(d, 18, r); chk(to_integer(unsigned(r)) = m, nm & ": die " & integer'image(d)
            & " page c_copy " & integer'image(to_integer(unsigned(r))) & " = " & integer'image(m));
          page(d, 12, r);
          if ARGX_EXACT = 1 then
            chk(to_integer(unsigned(r)) = np, nm & ": die " & integer'image(d)
              & " page c_argx_tx " & integer'image(to_integer(unsigned(r))) & " = " & integer'image(np));
          else
            -- the frames this case's injected faults removed (channel counters since start_case)
            nloss := xl;
            for k in 0 to NCORE-1 loop nloss := nloss + n_burst(k) + n_drop(k) + n_cut(k) + n_dn(k); end loop;
            nloss := nloss - bu - dr - cu - fl;
            chk(to_integer(unsigned(r)) >= np and to_integer(unsigned(r)) <= np + nloss, nm & ": die "
              & integer'image(d) & " page c_argx_tx " & integer'image(to_integer(unsigned(r))) & " in ["
              & integer'image(np) & ", " & integer'image(np) & " + " & integer'image(nloss)
              & " frames lost to injected faults]");
            report NAME & ": " & nm & " die " & integer'image(d) & " c_argx_tx "
                 & integer'image(to_integer(unsigned(r))) & ", bound [" & integer'image(np) & ", "
                 & integer'image(np + nloss) & "]" severity note;
          end if;
          page(d, 17, r);
          report NAME & ": " & nm & " die " & integer'image(d) & " tap_done -> msg_ready lag max "
               & integer'image(to_integer(unsigned(r))) & " cycles" severity note;
          page(d, 3, r); nrto := to_integer(unsigned(r));
          page(d, 5, r); nfo := to_integer(unsigned(r));
          ncrc := 0;
          for l in 0 to NT-1 loop page(d, 96 + 8*l + 1, r); ncrc := ncrc + to_integer(unsigned(r)); end loop;
          report NAME & ": " & nm & " die " & integer'image(d) & " counters: RTO expiries "
               & integer'image(nrto) & ", failovers " & integer'image(nfo) & ", RX CRC/framing fails "
               & integer'image(ncrc) severity note;
        end if;
      end loop;
      tot := tot + sq_deliv(0) + sq_deliv(1);
    end procedure;
    -- a SOAK run on both dies (3 positions) and its checks (C5, C8)
    procedure soak_case(nm : string; dl : natural) is
      variable r : std_logic_vector(31 downto 0);
      variable nfr : natural := 0;
      variable tmo : boolean := false;
    begin
      start_case('1', 3);
      while not (soak_done(0) = '1' and soak_done(1) = '1') loop
        tick(1); nfr := nfr + 1;
        if nfr > dl then tmo := true; exit; end if;
      end loop;
      chkb(3, not tmo, nm & ": both dies finished 3 positions before the deadline");
      if bit_on(5) then
        for d in 0 to 1 loop
          page(d, 19, r);
          chk(to_integer(unsigned(r)) = 3 * (NEX + 1), nm & ": die " & integer'image(d) & " c_soak_ok "
              & integer'image(to_integer(unsigned(r))) & " = " & integer'image(3 * (NEX + 1)));
          page(d, 20, r);
          chk(unsigned(r) = 0, nm & ": die " & integer'image(d) & " c_soak_bad "
              & integer'image(to_integer(unsigned(r))) & " = 0");
          page(d, 21, r);
          chk(to_integer(unsigned(r)) = 3 * (NEX + 1), nm & ": die " & integer'image(d) & " c_soak_tx "
              & integer'image(to_integer(unsigned(r))));
        end loop;
      end if;
      for d in 0 to 1 loop
        chkb(3, fatal(d) = '0' and proto_err(d) = '0' and ord_err(d) = '0' and wrap_err(d) = '0',
             nm & ": die " & integer'image(d) & " no fatal / protocol / ordinal / wrapper error ("
             & std_logic'image(fatal(d)) & std_logic'image(proto_err(d)) & std_logic'image(ord_err(d))
             & std_logic'image(wrap_err(d)) & ")");
        chkb(1, nwr(d) = nw0(d), nm & ": die " & integer'image(d) & " " & integer'image(nwr(d) - nw0(d))
             & " rxm writes reached llama_top during SOAK");
      end loop;
    end procedure;
    procedure faults_off is
    begin
      p_burst <= (others => 0.0); p_drop <= (others => 0.0); rxdn <= (others => '0');
      tx_en <= (others => (others => '1')); rx_en <= (others => (others => '1'));
    end procedure;
    variable r : std_logic_vector(31 downto 0);
    variable nfr : natural;
    variable e0, e1 : natural;
  begin
    t_hb <= (to_unsigned(100, 32), to_unsigned(100, 32));
    t_rto <= (to_unsigned(1500, 32), to_unsigned(1500, 32));
    t_fat <= (to_unsigned(2000000, 32), to_unsigned(2000000, 32));
    tick(40); rst <= '0'; tick(20);

    ------------------------------------------------------------------ C7 the backlog burst (BKLOG)
    if BKLOG = 1 then
      start_case('0', 0);
      sq_npos <= (NPOS, NPOS);
      tick(1); go_t <= not go_t;
      tmo := false; nfr := 0;
      -- die 0's TX lanes (cores 0-3) stall from the first DATA header on core 0: its TX FIFOs fill
      -- (the message's chunks are on all four lanes), then drain at the lane clock into die 1's RX
      -- FIFOs on release
      hd_arm(0) <= '1';
      while hd_seen(0) /= '1' loop tick(1); nfr := nfr + 1; exit when nfr > 250000; end loop;
      txhold(0 to 3) <= "1111"; tick(HOLD_US * CPU); txhold(0 to 3) <= "0000";
      hd_arm(0) <= '0';
      -- then die 1's (cores 4-7) from its next DATA header on core 4
      hd_arm(1) <= '1';
      while hd_seen(1) /= '1' loop tick(1); nfr := nfr + 1; exit when nfr > 250000; end loop;
      txhold(4 to 7) <= "1111"; tick(HOLD_US * CPU); txhold(4 to 7) <= "0000";
      hd_arm(1) <= '0';
      while not (sq_done(0) = '1' and sq_done(1) = '1') loop
        tick(1); nfr := nfr + 1;
        if nfr > 250000 then tmo := true; exit; end if;
      end loop;
      if tmo then
        for d in 0 to 1 loop
          report NAME & ": deadline: die " & integer'image(d) & " model at stage "
               & integer'image(sq_stage(d)) & " key " & integer'image(sq_key(d)) severity note;
        end loop;
        killed <= '1'; tick(4);
        while not (sq_done(0) = '1' and sq_done(1) = '1') loop tick(1); end loop;
        killed <= '0';
      end if;
      -- the overflow verdicts first (a fatal run abandons finish_case's later checks)
      for d in 0 to 1 loop
        page(d, 1, r);
        v := r;
        page(d, 22, r);
        report NAME & ": C7 die " & integer'image(d) & " lane FIFO overflow bits (status 23:16) "
             & integer'image(to_integer(unsigned(v(23 downto 16)))) & ", wrapper error bits "
             & integer'image(to_integer(unsigned(r(7 downto 0)))) & ", fatal " & std_logic'image(fatal(d))
             & ", peer's peer_abort " & std_logic'image(peer_abort(1 - d)) severity note;
        chkb(7, unsigned(v(23 downto 16)) = 0 and r(6) = '0', "C7: die " & integer'image(d)
             & " zero lane FIFO overflow (status bits 23:16 = "
             & integer'image(to_integer(unsigned(v(23 downto 16)))) & ")");
        if unsigned(v(23 downto 16)) /= 0 then
          chkb(8, r(6) = '1' and wrap_err(d) = '1' and fatal(d) = '1' and v(2) = '1'
               and peer_abort(1 - d) = '1', "C7: die " & integer'image(d) & " overflow CAUGHT: werr bit 6 "
               & std_logic'image(r(6)) & ", wrap_err " & std_logic'image(wrap_err(d)) & ", fatal "
               & std_logic'image(fatal(d)) & ", peer's peer_abort " & std_logic'image(peer_abort(1 - d)));
        end if;
      end loop;
      for d in 0 to 1 loop
        for k in 0 to NCORE-1 loop
          report NAME & ": C7 die " & integer'image(d) & " core " & integer'image(k)
               & " peak used_w: RX " & integer'image(pk_rx(d * NCORE + k)) & " of " & integer'image(RX_DEPTH)
               & ", TX " & integer'image(pk_tx(d * NCORE + k)) & " of " & integer'image(TXD) severity note;
          chkb(7, pk_rx(d * NCORE + k) <= TXD + RXMARG, "C7: die " & integer'image(d) & " core "
               & integer'image(k) & " peak RX " & integer'image(pk_rx(d * NCORE + k))
               & " within the DERIVED bound LFIFO_DEPTH + RX_MARGIN = " & integer'image(TXD + RXMARG));
        end loop;
      end loop;
      -- sentinels: each stalled sender's TX FIFOs reached their limit (die 0 cores 0-3, die 1 4-7)
      for k in 0 to NCORE-1 loop
        chkb(3, pk_tx((k / 4) * NCORE + k) = TXD, "C7 SENTINEL: die " & integer'image(k / 4) & " core "
             & integer'image(k) & " TX FIFO reached its limit (" & integer'image(pk_tx((k / 4) * NCORE + k))
             & " of " & integer'image(TXD) & ")");
      end loop;
      finish_case("C7 backlog burst", NPOS, tmo);
      chkb(3, tot > 0, "SENTINEL: messages were delivered");
      if e = 0 then
        report "PASS: " & NAME & " checks=" & integer'image(c) & " cases=" & integer'image(ncase)
          & " delivered=" & integer'image(tot) severity note;
      else
        report "FAIL: " & NAME & " errors=" & integer'image(e) & " checks=" & integer'image(c) severity failure;
      end if;
      std.env.finish;
    end if;

    ------------------------------------------------------------------ C1 clean, 4x4
    start_case('0', 0);
    if ARGX_LOSE = 1 then alose_arm <= '1'; end if;
    run_seq(NPOS, 60000, tmo);
    finish_case("C1 clean 4x4", NPOS, tmo);
    if ARGX_LOSE = 1 then
      page(1, 12, r);
      report NAME & ": C1 (ARGX_LOSE) die 1 c_argx_tx " & integer'image(to_integer(unsigned(r)))
           severity note;
      chkb(3, alose_done = '1' and to_integer(unsigned(r)) > NPOS, "C1 SENTINEL (ARGX_LOSE): die 1's "
           & "ARGX acknowledgement was lost and resent (c_argx_tx " & integer'image(to_integer(unsigned(r)))
           & " > " & integer'image(NPOS) & ", window done " & std_logic'image(alose_done) & ")");
      alose_arm <= '0';
    end if;
    for k in 0 to NCORE-1 loop
      chkb(3, n_frames(k) - fr0(k) > 0, "C1: channel of core " & integer'image(k) & " carried frames");
    end loop;

    ------------------------------------------------------------------ C2 bit errors and drops
    -- per-lane rates ordered like the measured BERs (lanes 0, 2 clean; 4, 6 worst A->B; 12, 14
    -- better than 8, 10 B->A), scaled up so a short run sees them (ESTIMATE, not the measured rates)
    p_burst <= (0.0, 0.0, 0.06, 0.06, 0.08, 0.08, 0.03, 0.03);
    p_drop  <= (0.0, 0.0, 0.01, 0.01, 0.02, 0.02, 0.005, 0.005);
    start_case('0', 0);
    run_seq(NPOS, 120000, tmo);
    nfr := 0;
    for k in 0 to NCORE-1 loop nfr := nfr + n_burst(k) + n_drop(k); end loop;
    finish_case("C2 burst errors and drops", NPOS, tmo);
    chk(nfr - bu - dr > 0, "C2 SENTINEL: the channels injected errors (" & integer'image(nfr - bu - dr) & ")");
    faults_off;

    ------------------------------------------------------------------ C3 lane masks
    -- die 0 TX lane 1 (core 1) masked; die 1 TX lane 0 (core 6) masked; die 1 RX lane 3 (core 3)
    -- masked while die 0's TX lane 3 stays enabled (only die 1's report keeps DATA off it)
    tx_en <= ("1101", "1110");
    rx_en <= ("1111", "0111");
    start_case('0', 0);
    run_seq(NPOS, 60000, tmo);
    xl := n_frames(3) - fr0(3);               -- die 0 TX lane 3's frames: die 1 masks that RX lane
    finish_case("C3 lane masks", NPOS, tmo);
    chkb(2, n_frames(1) = fr0(1), "C3: masked die 0 TX lane 1 (core 1) carried "
         & integer'image(n_frames(1) - fr0(1)) & " frames");
    chkb(2, n_frames(6) = fr0(6), "C3: masked die 1 TX lane 0 (core 6) carried "
         & integer'image(n_frames(6) - fr0(6)) & " frames");
    page(1, 96 + 8*3 + 2, r);
    chkb(2, unsigned(r) = 0, "C3: masked die 1 RX lane 3 committed " & integer'image(to_integer(unsigned(r)))
         & " chunks");
    faults_off;

    ------------------------------------------------------------------ C4 downs, dead lane, dn_coinc
    -- dead: core 1 (die 1 RX lane 1) down before the start.  Then, at t0 + 5 us: core 2 (die 1 RX
    -- lane 2) 1 us; t0 + 7 us core 3 (die 1 RX lane 3) 1 us: coincident; t0 + 30 us core 0 (die 1 RX
    -- lane 0) 1 us: isolated; t0 + 6 us core 5 (die 0 RX lane 3) 100 us (die 0's only fall).
    rxdn(1) <= '1';
    tick(200);
    start_case('0', 0);
    sq_npos <= (3 * NPOS, 3 * NPOS);
    tick(1); go_t <= not go_t;
    tick(5 * CPU); rxdn(2) <= '1';
    tick(1 * CPU); rxdn(5) <= '1';
    tick(0 * CPU); rxdn(2) <= '0';
    tick(1 * CPU); rxdn(3) <= '1';
    tick(1 * CPU); rxdn(3) <= '0';
    tick(22 * CPU); rxdn(0) <= '1';
    tick(1 * CPU); rxdn(0) <= '0';
    tick(76 * CPU); rxdn(5) <= '0';
    tmo := false;
    nfr := 0;
    while not (sq_done(0) = '1' and sq_done(1) = '1') loop
      tick(1); nfr := nfr + 1;
      if nfr > 150000 then tmo := true; exit; end if;
    end loop;
    if tmo then
      killed <= '1'; tick(4);
      while not (sq_done(0) = '1' and sq_done(1) = '1') loop tick(1); end loop;
      killed <= '0';
    end if;
    finish_case("C4 dead lane, downs", 3 * NPOS, tmo);
    if bit_on(4) then
      for d in 0 to 1 loop
        for l in 0 to 2*NT-1 loop
          if l < NT then page(d, 32 + 8*l + 5, r); else page(d, 96 + 8*(l-NT) + 5, r); end if;
          if d = 1 and (l = NT + 2 or l = NT + 3) then
            chk(unsigned(r) = 1, "C4: die 1 lane " & integer'image(l) & " dn_coinc "
                & integer'image(to_integer(unsigned(r))) & " = 1 (two downs 2 us apart)");
          else
            chk(unsigned(r) = 0, "C4: die " & integer'image(d) & " lane " & integer'image(l)
                & " dn_coinc " & integer'image(to_integer(unsigned(r))) & " = 0");
          end if;
        end loop;
      end loop;
      -- the downs reached the wrapper: die 1 RX lanes 0, 2, 3 fell once each, die 0 RX lane 3 once
      page(1, 96 + 8*0, r); chk(unsigned(r) = 1, "C4: die 1 RX lane 0 falls = 1");
      page(1, 96 + 8*2, r); chk(unsigned(r) = 1, "C4: die 1 RX lane 2 falls = 1");
      page(0, 96 + 8*3, r); chk(unsigned(r) = 1, "C4: die 0 RX lane 3 falls = 1");
    end if;
    faults_off;
    tick(200);

    ------------------------------------------------------------------ C5 SOAK
    p_burst <= (0.0, 0.0, 0.04, 0.04, 0.05, 0.05, 0.02, 0.02);
    soak_case("C5 SOAK", 80000);
    faults_off;
    tick(400);

    ------------------------------------------------------------------ C8 SOAK, die 1 slow
    -- die 1's clk_core SLOWF times slower for the whole case (changed while both dies are idle)
    slow1 <= SLOWF;
    tick(200);
    e0 := ne0; e1 := ne1;
    soak_case("C8 SOAK die 1 slow", 80000 * SLOWF);
    e0 := ne0 - e0; e1 := ne1 - e1;
    report NAME & ": C8 clock edges die 0 " & integer'image(e0) & ", die 1 " & integer'image(e1)
         & " (SLOWF " & integer'image(SLOWF) & ")" severity note;
    chkb(3, e1 > 0 and real(e0) >= 0.99 * real(SLOWF) * real(e1) and real(e0) <= 1.01 * real(SLOWF) * real(e1),
         "C8 SENTINEL: die 1 ran " & integer'image(SLOWF) & "x slower (edges " & integer'image(e0) & " / "
         & integer'image(e1) & ")");
    for d in 0 to 1 loop
      page(d, 6, r);
      report NAME & ": C8 die " & integer'image(d) & " c_proto " & integer'image(to_integer(unsigned(r)))
           severity note;
    end loop;
    slow1 <= 1;
    tick(400);

    ------------------------------------------------------------------ C6 long downs (optional)
    if LONGDN = 1 then
      start_case('0', 0);
      sq_npos <= (60, 60);
      tick(1); go_t <= not go_t;
      tick(20 * CPU); rxdn(2) <= '1'; tick(1000 * CPU); rxdn(2) <= '0';
      tick(50 * CPU); rxdn(6) <= '1'; tick(50000 * CPU); rxdn(6) <= '0';
      while not (sq_done(0) = '1' and sq_done(1) = '1') loop tick(1); end loop;
      finish_case("C6 1 ms and 50 ms downs", 60, false);
      faults_off;
    end if;

    chkb(3, tot > 0, "SENTINEL: messages were delivered");
    if e = 0 then
      report "PASS: " & NAME & " checks=" & integer'image(c) & " cases=" & integer'image(ncase)
        & " delivered=" & integer'image(tot) severity note;
    else
      report "FAIL: " & NAME & " errors=" & integer'image(e) & " checks=" & integer'image(c) severity failure;
    end if;
    std.env.finish;
  end process;
end architecture;
