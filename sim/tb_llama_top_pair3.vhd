-- sim/tb_llama_top_pair3.vhd  (the plan names it tb_llama_top_tp3pair; renamed so that
-- `--only tb_llama_top_tp`, phase 1's row in run_tp1_rows.sh and mutate_tp1.sh part 2, does not
-- also run this row: --only is a substring)
-- TP PHASE 3 ON TWO INTEGRATION TOPS (plan docs/superpowers/plans/2026-12-05-jc-tp-phase3.md
-- Task 6): die 0 and die 1, each `rtl/llama_top.vhd` with TP_RES3 and TP_LINK (TP_EMU off)
-- inside its own copy of sim/tb_llama_top.vhd, each with its own card link wrapper
-- (rtl/tp_card_link.vhd, role = die), joined lane for lane through sim/tp_link_chan_model.vhd.
--
-- THE SHAPE is phase 1's scaled half shape (sim/tb_llama_top_tp.vhd: hidden 64, BLOCKS 4 at
-- ATTN_INT 2, ATTN_HD 64, the real attn_kv_axi), NTOK 2, NRUNS 1 (the link is started once).
-- THE PROGRAMS are Task 1's: `sim/llama_top_dtbl_tp3_d{0,1}_b4a2h64.hex` (tools/gen_layer_program.py
-- --shape sim --blocks 4 --attn-int 2 --attn-hd 64 --token --stamp sched --tp-die D), with
-- their weight keys `sim/llama_top_wkey_tp3_d{0,1}_b4a2h64.txt` (tools/gen_tp_wkey.py), so each
-- die reads half D's weights of every tensor and its LM window's rows, exactly the weights phase
-- 1's row reads for the same (tensor, half, row).
--
-- THE LANES.  Cores 0-3 (GT channels 0, 2, 4, 6) carry die 0 -> die 1 on clock `la`, cores 4-7
-- (8, 10, 12, 14) die 1 -> die 0 on `lb` (+100 ppm); the other side of each core connects to
-- nothing, as tb_tp_card_link.  The core clock is the benches' 1 ns; the lanes run at 1 ns x
-- 200 / 161.13 (the card's ratio: tp_link must out-run the 161.13 MHz user clock).
-- FAULTS (FAULTS = true, the gate default): burst bit errors on cores 1 and 5 (the CRC path and
-- the resend), random frame drops on core 2, ACK frames dropped at 10% on every lane (the TX
-- buffers stay held past their message: the TX start gate's stimulus), and ONE RX-side down on
-- core 0 (DN_AT .. + DN_LEN: failover).  The bench refuses a run in which a scheduled fault did
-- not happen (no burst applied, no ACK dropped, the down never seen).
--
-- THE ORACLE (section O of the plan, the RTL level): both dies' R_X after every token and the
-- token id equal `sim/llama_top_tp_rxref_b4a2h64.txt` element for element (RX_REF, inside each
-- bench), and that file is phase 1's row (sim/tb_llama_top_tp.vhd) on the same re-keyed weight
-- image; so the dies also equal each other.  Each bench also folds in its wrapper's sticky errors
-- (fatal, peer abort, protocol, ordinal, wrapper) and the DUT's residual-CRC divergence latch
-- (D5), and runs phase 1's TP checks (the TX tap equals R_ER at every VEC_RES3, err_tp clear).
-- With TP_CAPTURE0 / 1 each die writes every residual add's operands as the DUT saw them (y1 =
-- the rxm the copy engine wrote) for ref/seq_vec_res3_vec.c --check (sim/run_tp1_rows.sh --pair).
library ieee;
use ieee.std_logic_1164.all;

entity tb_llama_top_pair3 is
  generic(
    -- the residual adds' operands, per die, for sim/run_tp1_rows.sh --pair's C check (written
    -- into the run directory by the gate row itself, so one simulation serves both checks)
    TP_CAPTURE0 : string  := "pair3_cap_d0";
    TP_CAPTURE1 : string  := "pair3_cap_d1";
    -- mutate_tp1.sh part 3's variants (defaults = the gate row):
    --   LM_TIE: the tie weight keys (gen_tp_wkey.py --lm-tie) and phase 1's tie reference, so
    --     every token's best logit ties across the dies (the argmax tie rule's stimulus);
    --   RXREF_ON false: the reference compare off (an attribution control);
    --   D0_TBL: die 0's table ("" = its phase 3 program); phase 1's table there puts an RX job
    --     on a TP_LINK die (the refusal's stimulus; the row then must fail with that refusal);
    --   PEER_HOLD_NS (2026-12-05, part 3 row T4r*): die 1's four TX lanes (cores 4-7) stall from
    --     time 0 for this many ns (channel up, tready low: tp_link_chan_model tx_hold), so the
    --     peer's first partial cannot land in die 0's RX slot before die 0's phase 1 RX job
    --     reaches the A issue; that job then meets rx_valid 0 and only llama_top's `or TP_LINK`
    --     clause can refuse it.  0 (the default) = no stall: every existing case is unchanged.
    LM_TIE      : boolean := false;
    RXREF_ON    : boolean := true;
    D0_TBL      : string  := "";
    PEER_HOLD_NS : natural := 0;
    --   RES_META_CHK false: tb_llama_top's residual CRC input metavalue check off (part 3 row
    --     U1a, the attribution control of its tooth U1).
    RES_META_CHK : boolean := true;
    FAULTS      : boolean := true;
    --   CARD_NORM (2026-12-09, docs/2026-12-09_norm-fuse.md): both dies run the card's norm
    --     (NORM_REAL, NORM_HBM with the 9-row ramp gain, NORM_WIDE at NORM_LANES 8) instead of
    --     the behavioural stand-in, against sim/tb_llama_top_nfuse_off.vhd's reference (phase
    --     1 with the same norm, NORM_FUSE off); NFUSE sets NORM_FUSE on both dies.  Rows
    --     sim/tb_llama_top_nfuse_pair_{off,on}.vhd.  Defaults false: the gate row unchanged.
    --     CARD_NORM also counts degenerate residuals and P12b records instead of failing on
    --     them (STIM_FATAL false, sim/tb_llama_top_nfuse_off.vhd's reason): the verdict is the
    --     RX_REF equality.
    CARD_NORM   : boolean := false;
    NFUSE       : boolean := false;
    --   XTAP (2026-12-09, docs/2026-12-09_xdirect.md): x direct on both dies, each loading its
    --     phase 3 program generated with --x-keep --x-tap norm_swg
    --     (sim/llama_top_dtbl_tp3_d{0,1}_xd_b4a2h64.hex).  Rows tb_llama_top_xd_pair3 and
    --     tb_llama_top_xd_nfuse_pair.  Default false: the gate row unchanged.
    XTAP        : boolean := false;
    DN_AT       : time    := 20 us;
    DN_LEN      : time    := 4 us);
end entity;

architecture tb of tb_llama_top_pair3 is
  type v8_2  is array (0 to 1) of std_logic_vector(7 downto 0);
  type v512_2 is array (0 to 1) of std_logic_vector(8*64-1 downto 0);
  type nat2  is array (0 to 1) of natural;
  type nat8  is array (0 to 7) of natural;
  type real8 is array (0 to 7) of real;
  signal la, lb : std_logic := '0';
  signal aur_tx_clk, aur_rx_clk, aur_tx_tlast, aur_tx_tvalid, aur_tx_tready, aur_tx_up
       , aur_rx_tlast, aur_rx_tvalid, aur_rx_up : v8_2 := (others => (others => '0'));
  signal aur_tx_tdata, aur_rx_tdata : v512_2 := (others => (others => '0'));
  signal clk_o : std_logic_vector(0 to 1);
  signal done_o : std_logic_vector(0 to 1);
  signal fail_o : nat2;
  signal rxdn : std_logic_vector(0 to 7) := (others => '0');
  signal txh  : std_logic_vector(0 to 7) := (others => '0');
  signal n_frames, n_burst, n_drop, n_ackdrop, n_dn : nat8;

  function pb(k : natural) return real is
  begin
    if FAULTS and (k = 1 or k = 5) then return 0.03; end if;
    return 0.0;
  end function;
  function pd(k : natural) return real is
  begin
    if FAULTS and k = 2 then return 0.02; end if;
    return 0.0;
  end function;
  function pa return real is
  begin
    if FAULTS then return 0.10; end if;
    return 0.0;
  end function;
  function dfile(d : natural) return string is
  begin
    if d = 0 and D0_TBL /= "" then return D0_TBL; end if;
    if XTAP then
      if d = 0 then return "llama_top_dtbl_tp3_d0_xd_b4a2h64.hex"; end if;
      return "llama_top_dtbl_tp3_d1_xd_b4a2h64.hex";
    end if;
    if d = 0 then return "llama_top_dtbl_tp3_d0_b4a2h64.hex"; end if;
    return "llama_top_dtbl_tp3_d1_b4a2h64.hex";
  end function;
  function kfile(d : natural) return string is
  begin
    if d = 0 and D0_TBL /= "" then return "llama_top_wkey_tp_b4a2h64.txt"; end if;
    if LM_TIE then
      if d = 0 then return "llama_top_wkey_tp3_d0_tie_b4a2h64.txt"; end if;
      return "llama_top_wkey_tp3_d1_tie_b4a2h64.txt";
    end if;
    if d = 0 then return "llama_top_wkey_tp3_d0_b4a2h64.txt"; end if;
    return "llama_top_wkey_tp3_d1_b4a2h64.txt";
  end function;
  function rfile return string is
  begin
    if not RXREF_ON then return ""; end if;
    if CARD_NORM then return "llama_top_nfuse_rxref_b4a2h64.txt"; end if;
    if LM_TIE then return "llama_top_tp_rxref_tie_b4a2h64.txt"; end if;
    return "llama_top_tp_rxref_b4a2h64.txt";
  end function;
  function nwimg return string is
  begin
    if CARD_NORM then return "llama_top_nw_b4_ramp.hex"; end if;
    return "";
  end function;
  function nlanes return positive is
  begin
    if CARD_NORM then return 8; end if;
    return 4;
  end function;
  function cfile(d : natural) return string is
  begin
    if d = 0 then return TP_CAPTURE0; end if;
    return TP_CAPTURE1;
  end function;
begin
  la <= not la after 0.62059 ns;       -- 1 ns x 200 / 161.13, halved
  lb <= not lb after 0.62053 ns;       -- the B->A lanes, +100 ppm

  gdie : for d in 0 to 1 generate
    u : entity work.tb_llama_top
      generic map(
        BLOCKS      => 4,
        ATTN_INT    => 2,
        NRUNS       => 1,
        NTOK        => 2,
        C_REAL      => true,
        ATTN_HD     => 64,
        KV_BLOCK    => 16,
        N_ROT       => 16,
        MAXPOS      => 8,
        KV_AXI      => true,
        KV_K_BASE_G => 16,
        KV_V_BASE_G => 8192,
        KV_NB_G     => 16384,
        DTBL_FILE   => dfile(d),
        A_X_TAP     => XTAP,
        WKEY_FILE   => kfile(d),
        TP_RES3     => true,
        TP_EMU      => false,
        TP_LINK     => true,
        TP_DIE      => d,
        TP_ROW_BASE => 64 * d,
        SMP_EN      => true,
        TP_MIN_RES3 => 16,
        TP_CAPTURE  => cfile(d),
        RX_REF      => rfile,
        RES_META_CHK => RES_META_CHK,
        NORM_REAL    => CARD_NORM,
        NORM_ANCHOR  => not CARD_NORM,
        NORM_W_IMAGE => nwimg,
        NORM_HBM     => CARD_NORM,
        NORM_WIDE    => CARD_NORM,
        NORM_LANES   => nlanes,
        NORM_FUSE    => NFUSE,
        STIM_FATAL   => not CARD_NORM)
      port map(
        aur_tx_clk => aur_tx_clk(d), aur_tx_tdata => aur_tx_tdata(d),
        aur_tx_tlast => aur_tx_tlast(d), aur_tx_tvalid => aur_tx_tvalid(d),
        aur_tx_tready => aur_tx_tready(d), aur_tx_up => aur_tx_up(d),
        aur_rx_clk => aur_rx_clk(d), aur_rx_tdata => aur_rx_tdata(d),
        aur_rx_tlast => aur_rx_tlast(d), aur_rx_tvalid => aur_rx_tvalid(d),
        aur_rx_up => aur_rx_up(d),
        clk_o => clk_o(d), done_o => done_o(d), fail_o => fail_o(d));
  end generate;

  -- the lanes: cores 0-3 die 0 -> die 1 on la, cores 4-7 die 1 -> die 0 on lb
  gch : for k in 0 to 7 generate
    constant SD : natural := k / 4;          -- sender die
    constant RD : natural := 1 - k / 4;
    signal lck : std_logic;
    signal s_tready, t_up, r_up, m_tlast, m_tvalid : std_logic;
    signal m_tdata : std_logic_vector(63 downto 0);
  begin
    lck <= la when SD = 0 else lb;
    aur_tx_clk(SD)(k) <= lck;  aur_rx_clk(RD)(k) <= lck;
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
        p_burst => pb(k), p_drop => pd(k), p_ackdrop => pa, burst_max => 6,
        ack_win => '0', data_win => '0', rx_down => rxdn(k), full_down => '0', tx_hold => txh(k),
        cap_req => '0', rep_req => '0',
        n_frames => n_frames(k), n_burst => n_burst(k), n_drop => n_drop(k),
        n_ackdrop => n_ackdrop(k), n_cut => open, n_rep => open, n_dn => n_dn(k));
    aur_tx_tready(SD)(k) <= s_tready;  aur_tx_up(SD)(k) <= t_up;
    aur_rx_tdata(RD)(64*k+63 downto 64*k) <= m_tdata;
    aur_rx_tlast(RD)(k) <= m_tlast;  aur_rx_tvalid(RD)(k) <= m_tvalid;  aur_rx_up(RD)(k) <= r_up;
  end generate;

  -- the one down: core 0's RX side (die 1 receiving lane 0)
  dn : process
  begin
    if not FAULTS then wait; end if;
    wait for DN_AT;
    rxdn(0) <= '1';
    wait for DN_LEN;
    rxdn(0) <= '0';
    wait;
  end process;

  -- PEER_HOLD_NS: die 1's TX lanes stalled from time 0 (the T4r stimulus)
  ph : process
  begin
    if PEER_HOLD_NS = 0 then wait; end if;
    txh(4 to 7) <= (others => '1');
    wait for PEER_HOLD_NS * 1 ns;
    txh(4 to 7) <= (others => '0');
    report "tb_llama_top_pair3: PEER_HOLD released die 1's TX lanes at "
         & integer'image(PEER_HOLD_NS) & " ns" severity note;
    wait;
  end process;

  verdict : process
    variable nb, nd, na, nf : natural := 0;
    variable bad : natural := 0;
  begin
    wait until done_o = "11" for 20 ms;
    nb := 0; nd := 0; na := 0; nf := 0;
    for k in 0 to 7 loop
      nb := nb + n_burst(k); nd := nd + n_drop(k); na := na + n_ackdrop(k);
      nf := nf + n_frames(k);
    end loop;
    report "tb_llama_top_pair3: frames " & integer'image(nf) & ", bursts applied "
         & integer'image(nb) & ", frames dropped " & integer'image(nd) & ", ACKs dropped "
         & integer'image(na) & ", core 0 downs " & integer'image(n_dn(0))
         & ", die fails " & integer'image(fail_o(0)) & " / " & integer'image(fail_o(1))
      severity note;
    if done_o /= "11" then
      bad := bad + 1;
      report "tb_llama_top_pair3: a die did not finish (done " & std_logic'image(done_o(0))
           & std_logic'image(done_o(1)) & ")" severity error;
    end if;
    bad := bad + fail_o(0) + fail_o(1);
    -- the stimulus check: a fault that never happened tested nothing
    if FAULTS and (nb = 0 or nd = 0 or na = 0 or n_dn(0) = 0) then
      bad := bad + 1;
      report "tb_llama_top_pair3: a scheduled fault did not happen (bursts, drops, ACK drops "
           & "and the core 0 down must all be non-zero)" severity error;
    end if;
    if bad = 0 then
      report "tb_llama_top_pair3 RESULT: PASS -- both dies' R_X and token ids equal phase 1's "
           & "row after every token, over the faulted link" severity note;
    else
      report "tb_llama_top_pair3 RESULT: FAIL (" & integer'image(bad) & ")" severity failure;
    end if;
    std.env.finish;
  end process;
end architecture;
