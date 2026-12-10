-- rtl/tp_card_link.vhd -- the TP phase 3 card link wrapper (plan
-- docs/superpowers/plans/2026-12-05-jc-tp-phase3.md D1, D2, D6 and Task 4; rulings in tp1-ledger.md).
-- One instance per die, around ONE rtl/tp_link.vhd, which stays a single clock domain in clk_core.
--
-- AURORA SIDE.  NCORE simplex Aurora 64B66B cores, core k on GT channel 2k (the card's eight cores
-- on channels 0, 2, ..., 14).  Every core has a TX side and an RX side, each with its own user
-- clock port (aur_tx_clk(k), aur_rx_clk(k); tie them together on the card if the generated
-- RX-simplex core shares one, plan open item 1).  Per core side one rtl/async_fifo.vhd (65 bits:
-- tlast & tdata, FAST_POP): TX clk -> aur_tx_clk(k), RX aur_rx_clk(k) -> clk.  RX has no tready:
-- the RX FIFO drains every clk cycle into tp_link, and a beat refused by a full FIFO is counted as a
-- sticky per-core overflow (ovf, status word bits 16+k), never stalled.  channel_up is registered
-- in its own domain and crossed by a 2FF synchroniser (the jc_tok_top idiom).
--
-- RX DEPTH (2026-12-05 floor ruling, tp1-ledger.md; replaces the clk_core >= 166 MHz floor).  Every
-- beat on a lane was written into the PEER's TX FIFO by the peer's tp_link at <= 1 beat per peer
-- clk_core cycle, and one bitstream serves both dies (same nominal clk_core, +-100 ppm each), so
-- the sustained RX rate is bounded by the drain rate; only the backlog the peer's TX FIFO holds
-- when a stalled lane is released arrives faster (at the user clock).  By conservation over an RX
-- busy period the RX FIFO holds at most that backlog plus the terms of RX_MARGIN below, so
-- RX_LFIFO_DEPTH >= LFIFO_DEPTH (the peer's TX depth, same image) + RX_MARGIN is checked at
-- elaboration (CHK_RX, an out-of-range natural: synthesis refuses it too).  RX_MARGIN (beats):
--   2              the peer TX FIFO's output stage (async_fifo: ocnt + inflight <= 2, not in DEPTH)
--   LANE_FLIGHT    beats in flight on the lane (ESTIMATE 256 = 1.5 us x 161.13 MHz, rounded up;
--                  pure margin: a lane is a delay, it does not accumulate)
--   2 + ceil(4 f_c / 161)   the write side's stale read pointer (rp gray reg 1 rclk + 2FF + full_r
--                  register + capture = 1 rclk + 4 wclk; the reads in that window are unseen)
--   ceil(4 x 162 / f_c)     the read side's start latency (wp reg + 2FF + capture, 4 rclk) counted
--                  as ARRIVALS at the user clock (conservative; Fable, 2026-12-05); this is the
--                  only term that grows as clk_core falls, so it sets the derived minimum clock
--   8              clk_core drift, 200 ppm x busy period (ESTIMATE: <= 2 messages + resends per lane
--                  per exchange, ~2,600 beats = 0.52 beat; 8 covers 40,000 beats)
-- At LFIFO_DEPTH 64 / RX 512 / 125 MHz: 2 + 256 + 6 + 6 + 8 = 278 <= 448 (DERIVED); the check holds
-- down to clk_core 4 MHz (DERIVED: ceil(648 / f_c) <= 448 - 2 - 256 - 3 - 8 = 179; 3 MHz needs 216).
-- Any overflow anyway is FATAL: werr(6) drives tp_link's force_fatal (stops DATA, ABORT to the
-- peer), and it reads as wrap_err, status bit 11, per-core bits 16+k and counter page word 22 bit 6.
-- The per-core flag clears only on rst, so a run started after an overflow goes fatal at once.
--
-- ROLE MUX (D2).  One bitstream for both dies.  The role (cfg_role, latched at `start`) selects
-- which core side feeds tp_link's logical lanes: logical TX lane i uses core TX_CHr(i)/2 and RX
-- lane i core RX_CHr(i)/2 for role r.  Defaults: role 0 (die A) TX 0,2,4,6 and RX 12,14,8,10;
-- role 1 the reverse (the measured clean-first order).  A cfg_role that differs from the latched
-- role while running is refused (sticky cfg_err; the mux does not move).
--
-- LANE MASKS AND PER-CORE RESETS.  cfg_tx_en / cfg_rx_en (latched at start): a masked lane is
-- reported DOWN to tp_link (tx_up / rx_up forced low), its TX beats are never written to the core
-- (tready forced high, beats dropped) and its RX beats never reach tp_link.  cfg_core_rst (live)
-- drives core_rst_o (the card's per-core reset, crossed there) and forces the core's lanes down.
--
-- TX GEARBOX (D1).  The llama_top TX tap (tap_*: one 128-bit group of LANES x 16-bit elements a
-- cycle with 16-bit enables, single-element writes allowed, any order) lands in a STAGING RAM of
-- 2 slots x TPNG groups, each element stored with a PHASE bit.  A write stores the slot's current
-- phase; the emitter streams groups 0..TPNG-1 of the message in order into tp_link's beat-wide
-- fill port (fill_bwe, two beats per group) as soon as each group is COMPLETE (all eight phase
-- bits equal the slot's phase), so the message drains while the A job is still writing.  After
-- tap_done it pulses msg_ready (key, exponent, residual CRC from the tap).  The slot's phase then
-- flips, which invalidates every element at once, and the slot is free again (tx_free(slot)).
-- `start` scrubs the RAM (2*TPNG cycles, phase = not current) so an aborted run leaves nothing.
-- CONTRACT: each element of a slot is written exactly once between its tap_done pulses (the A
-- drain does that: llama_top writes each output row once at the job's end); a group still
-- incomplete 4 cycles after tap_done is emitted anyway and latches gb_err (visible, never a hang).
-- The emitter starts a message only on tp_link's tx_free (its next TX buffer is free), so a
-- buffer awaiting acknowledgement is never refilled.  tap_done -> msg_ready lag: max in c_gb_lag.
--
-- RX COPY ENGINE (D1).  llama_top arms each expected message (rx_arm, key, slot; a 2-deep queue)
-- as early as it knows the key.  For the head entry the engine names the key to tp_link (rx_key)
-- and, once tp_link shows the WHOLE message committed (rx_done, observed at least two cycles after
-- the key settled) and the rxm slot is free, reads the message beat by beat through rd_beat (two
-- cycles of latency) and writes rxm groups (beat 2g+1 & beat 2g) through rxm_we / rxm_wa /
-- rxm_wd.  rx_set(slot) pulses one cycle AFTER the last group write, with the message's exponent
-- and residual CRC.  rx_free(slot) (VEC_RES3's done) frees the rxm slot and releases the message
-- in tp_link (rx_release, ledger R1 D3, keeps c_third_cu's meaning).  ARGX is passed through.
--
-- DN_COINC (D6, phase 2c).  Per in-use enabled lane (TX lanes 0..N_TX-1, then RX lanes): a fall
-- of its synchronised channel_up that starts within DN_WIN_US microseconds of a fall on another
-- lane (either order) counts once on each lane.
--
-- COUNTER PAGE.  cp_addr -> cp_data one cycle later (registered): tp_link's counters plus the
-- wrapper's; the map is the `cpage` process below.  Counters reset at `start`.
--
-- RX DIAGNOSTICS (jccard_tp3h, docs/superpowers/specs/2026-12-07-jc-tp3h-link-diagnostics.md).  Per
-- core (rtl/tp_rx_diag.vhd, counted in the core's user clock, Gray-crossed into clk, re-based at
-- `start`): rx_hard_err rising edges, rx_lane_up falls, rx_soft_err cycles and gt_rxbufstatus(2)
-- rising edges, on words 224 + 4k + {0, 1, 2, 3}.  Word 23: per quad q the QPLL lock fell since
-- `start` (bit q, sticky) and its level now (bit 8 + q); the GTG MMCM's LOCKED fell (bit 16) and
-- its level (bit 17).  Inputs default to the quiet values, so benches need not drive them.
--
-- SOAK (cfg_soak at start; S1 runs the link with the engine idle).  The tap, arm, free and ARGX
-- inputs from llama_top are ignored and the rxm / rx_set outputs held low.  A message source
-- walks the exchange sequence (ordinals 0..N_EXCH-1 as messages on slots 0/1, ordinal N_EXCH as
-- the ARGX pair, then the next position) for cfg_soak_n positions (0 = 65,536, the key's
-- position field), filling every message from a PRBS-31 seeded by (epoch, key, role), through
-- the same gearbox, tp_link and copy engine; the checker regenerates the PEER's stream from the
-- key it armed and compares every copied group, the exponent, the residual CRC and every ARGX
-- field: c_soak_ok / c_soak_bad / c_soak_tx.  Restart with a new epoch for longer soaks.
-- PACING (2026-12-05, tp1-ledger.md): the source taps ordinal k+1 only once the peer's message k
-- has been copied and freed here (s_out = 0: every peer message armed so far is consumed), the
-- dependency the real exchange has (a die computes k+1 from the peer's k).  That is what keeps the
-- peer's two RX buffers sufficient: our k+2 exists only after the peer consumed and released our
-- k (it sent its k+1 only then), so tp_link's "beyond k+1" cannot fire however slow either die
-- is.  The consumer frees each copied message at once, independently of the source.  Without the
-- pacing the 2-deep arm queue still bounds the source, but only to "k+2 after OUR copy of the
-- peer's k", and a slow die then receives k+2 while it still holds k and k+1 (tb_tp_card_link C8,
-- die 1 at 1/3 clock: 8 "beyond k+1" under mutant W10, MEASURED; 0 with the pacing).
--
-- Mutation anchors are the "-- MUT:" line tags (sim/mutate_tp_card_link.sh).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.tp_link_pkg.all;

entity tp_card_link is
  generic(
    N_TX        : positive := 4;
    N_RX        : positive := 4;
    NCORE       : positive := 8;           -- Aurora cores, core k on GT channel 2k
    TX_CH0      : tp_chan_arr := (0, 2, 4, 6, 1, 3, 5);        -- role 0 (die A) TX lanes
    RX_CH0      : tp_chan_arr := (12, 14, 8, 10, 9, 11, 13);   -- role 0 RX lanes
    TX_CH1      : tp_chan_arr := (12, 14, 8, 10, 9, 11, 13);   -- role 1 (die B)
    RX_CH1      : tp_chan_arr := (0, 2, 4, 6, 1, 3, 5);
    TPNG        : positive := 640;         -- 128-bit groups per message (hidden / 8)
    CHUNK_BEATS : positive := 256;
    KEY_W       : positive := 25;
    CYC_PER_US  : positive := 200;         -- clk MHz (the generator passes clk_core)
    N_EXCH      : positive := 128;         -- data exchanges per token (2 x blocks)
    LFIFO_DEPTH : positive := 64;          -- TX lane FIFO depth (the peer's TX depth: one image)
    RX_LFIFO_DEPTH : positive := 512;      -- RX lane FIFO depth, >= LFIFO_DEPTH + RX_MARGIN (CHK_RX)
    LANE_FLIGHT : natural := 256;          -- beats in flight on a lane (ESTIMATE, see the header)
    OBS         : boolean := false;        -- benches only: drive obs_rx_lvl / obs_tx_lvl
    DN_WIN_US   : natural := 10);
  port(
    clk, rst      : in  std_logic;
    -- host registers (clk); all but cfg_core_rst are latched at `start`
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
    -- llama_top TX tap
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
    -- llama_top RX
    rx_arm        : in  std_logic;
    rx_arm_slot   : in  std_logic;
    rx_arm_key    : in  unsigned(31 downto 0);
    rx_arm_ready  : out std_logic;
    rxm_we        : out std_logic;
    rxm_wa        : out unsigned(15 downto 0);       -- slot * TPNG + group
    rxm_wd        : out std_logic_vector(127 downto 0);
    rx_set        : out std_logic_vector(1 downto 0);
    rx_set_exp, rx_set_rcrc : out std_logic_vector(31 downto 0);
    rx_free       : in  std_logic_vector(1 downto 0);
    -- the argmax pair (tp_link slot 2), passed through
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
    -- status
    running, ready, fatal, peer_abort, proto_err, ord_err, wrap_err, soak_done : out std_logic;
    -- counter page
    cp_addr       : in  unsigned(7 downto 0);
    cp_data       : out std_logic_vector(31 downto 0);
    -- each core's tx / rx channel_up AFTER its synchroniser into clk (s_t / s_r below, the copies
    -- tp_link sees): for a host register read in clk (rtl/jc_tp_top.vhd LINK).  jccard_tp3d
    -- (2026-12-06) refused the raw aur_*_up sampled into jc_tp_top's rdata (16 unsynchronised
    -- crossings); these add no crossing.
    st_tx_up      : out std_logic_vector(NCORE-1 downto 0);
    st_rx_up      : out std_logic_vector(NCORE-1 downto 0);
    -- Aurora cores
    aur_tx_clk    : in  std_logic_vector(NCORE-1 downto 0);
    aur_tx_tdata  : out std_logic_vector(NCORE*64-1 downto 0);
    aur_tx_tlast  : out std_logic_vector(NCORE-1 downto 0);
    aur_tx_tvalid : out std_logic_vector(NCORE-1 downto 0);
    aur_tx_tready : in  std_logic_vector(NCORE-1 downto 0);
    aur_tx_up     : in  std_logic_vector(NCORE-1 downto 0);
    aur_rx_clk    : in  std_logic_vector(NCORE-1 downto 0);
    aur_rx_tdata  : in  std_logic_vector(NCORE*64-1 downto 0);
    aur_rx_tlast  : in  std_logic_vector(NCORE-1 downto 0);
    aur_rx_tvalid : in  std_logic_vector(NCORE-1 downto 0);
    aur_rx_up     : in  std_logic_vector(NCORE-1 downto 0);
    -- RX DIAGNOSTICS (header): each core's rx_hard_err / rx_soft_err / rx_lane_up in its user clock,
    -- gt_rxbufstatus(2) in the GT's RX clock; each quad's QPLL lock and the GTG MMCM's LOCKED, no clock
    aur_rx_herr   : in  std_logic_vector(NCORE-1 downto 0) := (others => '0');
    aur_rx_serr   : in  std_logic_vector(NCORE-1 downto 0) := (others => '0');
    aur_rx_lup    : in  std_logic_vector(NCORE-1 downto 0) := (others => '0');
    aur_rxbuf_err : in  std_logic_vector(NCORE-1 downto 0) := (others => '0');
    qpll_lock     : in  std_logic_vector((NCORE+1)/2-1 downto 0) := (others => '1');
    gtg_lock      : in  std_logic := '1';
    -- OBSERVATION ONLY (OBS = true, benches; constant 0 otherwise, nothing to synthesise): each lane
    -- FIFO's registered write-side w_level (used + 4, async_fifo) in its WRITE clock, 16 bits per
    -- core, core k at 16k: RX in aur_rx_clk(k), TX in clk.  No synchroniser: never use on a card.
    obs_rx_lvl    : out std_logic_vector(NCORE*16-1 downto 0);
    obs_tx_lvl    : out std_logic_vector(NCORE*16-1 downto 0));
end entity;

architecture rtl of tp_card_link is
  constant W    : positive := 2;
  constant MB   : positive := 2 * TPNG;                  -- beats per message
  constant NCK  : positive := MB / CHUNK_BEATS;
  constant NL   : positive := N_TX + N_RX;
  constant WIN  : natural := DN_WIN_US * CYC_PER_US;     -- MUT:W6

  function cores_ok(n : natural; ch : tp_chan_arr) return boolean is
  begin
    for i in 0 to n-1 loop
      if ch(i) mod 2 /= 0 or ch(i) / 2 >= NCORE then return false; end if;
    end loop;
    return true;
  end function;
  -- an out-of-range natural, not an assert, so synthesis refuses it too
  constant CHK : natural range 0 to 0 := boolean'pos(MB mod CHUNK_BEATS /= 0) + boolean'pos(NCK > 6)
    + boolean'pos(N_EXCH mod 2 /= 0) + boolean'pos(2 * TPNG > 65535)
    + boolean'pos(not tp_lanes_ok(N_TX, TX_CH0, 0, true)) + boolean'pos(not tp_lanes_ok(N_RX, RX_CH0, 0, false))
    + boolean'pos(not tp_lanes_ok(N_TX, TX_CH1, 1, true)) + boolean'pos(not tp_lanes_ok(N_RX, RX_CH1, 1, false))
    + boolean'pos(not cores_ok(N_TX, TX_CH0)) + boolean'pos(not cores_ok(N_RX, RX_CH0))
    + boolean'pos(not cores_ok(N_TX, TX_CH1)) + boolean'pos(not cores_ok(N_RX, RX_CH1))
    + boolean'pos(NCORE > 8);                     -- the RX diagnostics' page words 224..255
  -- the RX depth guarantee (header, RX DEPTH); MHz bounds of the 161.13 MHz +-100 ppm user clock
  constant FU_LO : positive := 161;
  constant FU_HI : positive := 162;
  constant RX_MARGIN : natural := 2 + LANE_FLIGHT + (2 + (4 * CYC_PER_US + FU_LO - 1) / FU_LO)
    + (4 * FU_HI + CYC_PER_US - 1) / CYC_PER_US + 8;
  constant CHK_RX : natural range 0 to 0 := boolean'pos(RX_LFIFO_DEPTH < LFIFO_DEPTH + RX_MARGIN);  -- MUT:W8

  function txcore(r : std_logic; i : natural) return natural is
  begin
    if r = '1' then return TX_CH1(i) / 2; else return TX_CH0(i) / 2; end if;
  end function;
  function rxcore(r : std_logic; i : natural) return natural is
  begin
    if r = '1' then return RX_CH1(i) / 2; else return RX_CH0(i) / 2; end if;
  end function;

  -- SOAK's payload: PRBS-31 (x^31 + x^28 + 1), 128 bits a step, word j bit i = output 32j+i
  procedure p128(st : inout std_logic_vector(30 downto 0); o : out std_logic_vector(127 downto 0)) is
    variable b : std_logic;
  begin
    for i in 0 to 127 loop
      b := st(30) xor st(27);
      st := st(29 downto 0) & b;
      o(i) := b;
    end loop;
  end procedure;
  function dmask(d : std_logic) return std_logic_vector is
    variable r : std_logic_vector(31 downto 0) := x"00000000";
  begin
    if d = '1' then r := x"5A5A5A5A"; end if;
    return r;
  end function;
  function sk_seed(ep : std_logic_vector(7 downto 0); k : unsigned(31 downto 0); d : std_logic)
    return std_logic_vector is
    variable s : std_logic_vector(30 downto 0);
  begin
    s := (std_logic_vector(k(22 downto 0)) & ep) xor dmask(d)(30 downto 0);
    if s = (s'range => '0') then s(0) := '1'; end if;
    return s;
  end function;
  function sk_exp(ep : std_logic_vector(7 downto 0); k : unsigned(31 downto 0); d : std_logic)
    return std_logic_vector is
  begin
    return std_logic_vector(k) xor (ep & ep & ep & ep) xor dmask(d) xor x"3C3C0F0F";
  end function;
  function sk_rcrc(ep : std_logic_vector(7 downto 0); k : unsigned(31 downto 0); d : std_logic)
    return std_logic_vector is
    variable e : std_logic_vector(31 downto 0);
  begin
    e := sk_exp(ep, k, d);
    return e(15 downto 0) & not e(31 downto 16);
  end function;

  subtype w32 is std_logic_vector(31 downto 0);
  subtype u32 is unsigned(31 downto 0);
  type u32_arr is array (natural range <>) of u32;
  type w32_arr is array (natural range <>) of w32;
  type d65_arr is array (natural range <>) of std_logic_vector(64 downto 0);
  type nat_arr is array (natural range <>) of natural;
  type bool_arr is array (natural range <>) of boolean;

  -- latched configuration
  signal run_r, rdy_r, role_l, soak_l, cfg_err : std_logic := '0';
  signal ep_l : std_logic_vector(7 downto 0) := (others => '0');
  signal txen_l : std_logic_vector(N_TX-1 downto 0) := (others => '0');
  signal rxen_l : std_logic_vector(N_RX-1 downto 0) := (others => '0');
  signal crst_r : std_logic_vector(NCORE-1 downto 0) := (others => '0');
  signal hb_l, rto_l, fat_l : u32 := (others => '0');
  signal en_tx : std_logic_vector(N_TX-1 downto 0);
  signal en_rx : std_logic_vector(N_RX-1 downto 0);

  -- tp_link
  signal tl_start, tl_tx_free, tl_fill_bwe, tl_msg_ready, tl_tx_idle, tl_rx_done, tl_rx_release : std_logic := '0';
  signal tl_fill_baddr, tl_rd_addr : unsigned(15 downto 0) := (others => '0');
  signal tl_fill_beat, tl_rd_beat : std_logic_vector(63 downto 0) := (others => '0');
  signal tl_msg_key, tl_rx_key : u32 := (others => '0');
  signal tl_msg_exp, tl_msg_rcrc, tl_rx_exp, tl_rx_rcrc, tl_rd_data : w32 := (others => '0');
  signal tl_ax_send, tl_ax_acked, tl_ax_rxv : std_logic := '0';
  signal tl_ax_key, tl_ax_rxkey : u32 := (others => '0');
  signal tl_ax_val, tl_ax_idx, tl_ax_rxval, tl_ax_rxidx : w32 := (others => '0');
  signal tl_ax_exp, tl_ax_rxexp : std_logic_vector(15 downto 0) := (others => '0');
  signal sk_ax_send, axok_r : std_logic := '0';
  signal sk_ax_key : u32 := (others => '0');
  signal sk_ax_val, sk_ax_idx : w32 := (others => '0');
  signal sk_ax_exp : std_logic_vector(15 downto 0) := (others => '0');
  signal tl_fatal, tl_pab, tl_perr, tl_oerr : std_logic;
  signal tl_ffat : std_logic := '0';
  signal tl_fkey : u32;
  signal tl_ftxbm, tl_frxbm : std_logic_vector(7 downto 0);
  signal tl_flanes : std_logic_vector(23 downto 0);
  signal tl_tx_tdata : std_logic_vector(N_TX*64-1 downto 0);
  signal tl_tx_tlast, tl_tx_tvalid, tl_tx_tready, tl_tx_up : std_logic_vector(N_TX-1 downto 0);
  signal tl_rx_tdata : std_logic_vector(N_RX*64-1 downto 0) := (others => '0');
  signal tl_rx_tlast, tl_rx_tvalid, tl_rx_up : std_logic_vector(N_RX-1 downto 0) := (others => '0');
  signal rc_tdata : std_logic_vector(N_RX*64-1 downto 0);
  signal rc_tlast, rc_tvalid, rc_up : std_logic_vector(N_RX-1 downto 0);
  signal k_txf, k_txd, k_txr, k_txa, k_txfl : tp_u32_arr(0 to N_TX-1);
  signal k_rxf, k_rxc, k_rxm, k_rxd, k_rxs : tp_u32_arr(0 to N_RX-1);
  signal k_dnh : tp_u32_arr(0 to 8*N_RX-1);
  signal k_rto, k_hb, k_fo, k_pro, k_tcu, k_mtx, k_mrx, k_exm, k_oer, k_axt, k_axr : u32;
  signal k_exh : tp_u32_arr(0 to 7);
  -- LINK DIAG (tp_link header, 2026-12-09): outages, lane_dn edges, resend causes
  signal k_rxon, k_rxoc, k_rxom, k_txon, k_txoc, k_txom, k_rsto, k_rsfo, k_rsru, k_rsdr : u32;
  signal k_dne : tp_u32_arr(0 to N_TX-1);

  -- per core
  signal cw_v, cw_r, cq_v, cq_l : std_logic_vector(NCORE-1 downto 0) := (others => '0');
  signal cw_d : d65_arr(0 to NCORE-1) := (others => (others => '0'));
  signal cq_d : d65_arr(0 to NCORE-1);
  signal s_txup, s_rxup, s_ovf : std_logic_vector(NCORE-1 downto 0) := (others => '0');

  -- staging RAM: 2 slots x TPNG groups, 8 columns of (phase & 16-bit element)
  type st_t is array (0 to 2*TPNG-1) of std_logic_vector(8*17-1 downto 0);
  signal st : st_t := (others => (others => '0'));
  signal st_q : std_logic_vector(8*17-1 downto 0) := (others => '0');
  signal st_qa, ra_s : natural range 0 to 2*TPNG-1 := 0;
  signal sph_s : std_logic_vector(1 downto 0) := "00";
  signal sc_on : std_logic := '0';
  signal sc_a : natural range 0 to 2*TPNG-1 := 0;
  -- the write source (llama_top's tap, or SOAK's generator)
  signal src_we, src_slot, src_done : std_logic;
  signal src_ga : unsigned(15 downto 0);
  signal src_be : std_logic_vector(7 downto 0);
  signal src_d : std_logic_vector(127 downto 0);
  signal src_key : u32;
  signal src_exp, src_rcrc : w32;
  signal sg_we, sg_slot, sg_done : std_logic := '0';
  signal sg_ga : unsigned(15 downto 0) := (others => '0');
  signal sg_d : std_logic_vector(127 downto 0) := (others => '0');
  signal sg_key : u32 := (others => '0');
  signal sg_exp, sg_rcrc : w32 := (others => '0');
  signal sg_arm, sg_arm_slot : std_logic := '0';
  signal sg_arm_key : u32 := (others => '0');
  signal sg_free : std_logic_vector(1 downto 0) := "00";

  -- outputs and counters from the control process
  signal txfree_r, rxset_r : std_logic_vector(1 downto 0) := "00";
  signal rxm_we_r : std_logic := '0';
  signal rxm_wa_r : unsigned(15 downto 0) := (others => '0');
  signal rxm_wd_r : std_logic_vector(127 downto 0) := (others => '0');
  signal rxse_r, rxsc_r : w32 := (others => '0');
  signal armrdy_r, werr_r, sdone_r : std_logic := '0';
  signal werr_bits : std_logic_vector(7 downto 0) := (others => '0');
  signal c_lag, c_copy, c_sok, c_sbad, c_stx, c_cmax : u32 := (others => '0');
  signal c_coinc : u32_arr(0 to NL-1) := (others => (others => '0'));
  -- RX diagnostics (header)
  constant NQ : positive := (NCORE+1)/2;
  signal dg_h, dg_l, dg_s, dg_r : u32_arr(0 to NCORE-1);
  signal q_fell, q_lvl : std_logic_vector(NQ-1 downto 0);
  signal gtg_fell, gtg_lvl : std_logic;
begin
  ----------------------------------------------------------------------------- tp_link
  tl : entity work.tp_link
    generic map(W => W, N_TX => N_TX, N_RX => N_RX, NCHUNK => NCK, CHUNK_BEATS => CHUNK_BEATS,
                NBUF => 2, KEY_W => KEY_W, CYC_PER_US => CYC_PER_US, N_EXCH => N_EXCH,
                DIE => 0, TX_CH => TX_CH0, RX_CH => RX_CH0)
    port map(
      clk => clk, rst => rst, run_start => tl_start, epoch => ep_l,
      t_hb => hb_l, t_rto => rto_l, t_fatal => fat_l,
      tx_free => tl_tx_free, fill_we => '0', fill_addr => (others => '0'), fill_data => (others => '0'),
      fill_bwe => tl_fill_bwe, fill_baddr => tl_fill_baddr, fill_beat => tl_fill_beat,
      msg_ready => tl_msg_ready, msg_key => tl_msg_key, msg_nchunk => to_unsigned(NCK, 4),
      msg_exp => tl_msg_exp, msg_rcrc => tl_msg_rcrc, tx_idle => tl_tx_idle,
      rx_key => tl_rx_key, rx_done => tl_rx_done, rx_exp => tl_rx_exp, rx_rcrc => tl_rx_rcrc,
      rd_addr => tl_rd_addr, rd_data => tl_rd_data, rx_release => tl_rx_release, rd_beat => tl_rd_beat,
      argx_send => tl_ax_send, argx_key => tl_ax_key, argx_val => tl_ax_val, argx_idx => tl_ax_idx,
      argx_exp => tl_ax_exp, argx_acked => tl_ax_acked, argx_rx_valid => tl_ax_rxv,
      argx_rx_key => tl_ax_rxkey, argx_rx_val => tl_ax_rxval, argx_rx_idx => tl_ax_rxidx,
      argx_rx_exp => tl_ax_rxexp, ord_err => tl_oerr, c_ord_err => k_oer, c_argx_tx => k_axt,
      c_argx_rx => k_axr,
      tx_tdata => tl_tx_tdata, tx_tlast => tl_tx_tlast, tx_tvalid => tl_tx_tvalid,
      tx_tready => tl_tx_tready, tx_up => tl_tx_up,
      rx_tdata => tl_rx_tdata, rx_tlast => tl_rx_tlast, rx_tvalid => tl_rx_tvalid, rx_up => tl_rx_up,
      fatal => tl_fatal, peer_abort => tl_pab, proto_err => tl_perr, fatal_key => tl_fkey,
      fatal_txbm => tl_ftxbm, fatal_rxbm => tl_frxbm, fatal_lanes => tl_flanes,
      c_tx_frames => k_txf, c_tx_data => k_txd, c_tx_resent => k_txr, c_tx_acks => k_txa,
      c_tx_falls => k_txfl, c_rx_falls => k_rxf, c_rx_crc => k_rxc, c_rx_commit => k_rxm,
      c_rx_dup => k_rxd, c_rx_stale => k_rxs, c_rx_dnhist => k_dnh,
      c_rto => k_rto, c_hb => k_hb, c_failover => k_fo, c_proto => k_pro, c_third_cu => k_tcu,
      c_msg_tx => k_mtx, c_msg_rx => k_mrx, c_ex_max => k_exm, c_ex_hist => k_exh,
      c_rxdn_n => k_rxon, c_rxdn_cyc => k_rxoc, c_rxdn_max => k_rxom,
      c_txdn_n => k_txon, c_txdn_cyc => k_txoc, c_txdn_max => k_txom, c_tx_dnedge => k_dne,
      c_rs_rto => k_rsto, c_rs_fo => k_rsfo, c_rs_reup => k_rsru, c_rs_drop => k_rsdr,
      force_fatal => tl_ffat);
  -- a lane FIFO overflow is fatal: it stops the exchange on both dies (header, RX DEPTH)
  tl_ffat <= werr_bits(6);                                                      -- MUT:W9

  -- the ARGX pair: llama_top's, or SOAK's
  -- (tl_ax_send and its fields are registers of `ctl`: an ARGX is held there until every message
  -- tapped before it has been handed to tp_link, so tp_link's ordinal check sees them in order)
  argx_acked    <= axok_r and not soak_l;
  argx_rx_valid <= tl_ax_rxv and not soak_l;
  argx_rx_key <= tl_ax_rxkey;  argx_rx_val <= tl_ax_rxval;  argx_rx_idx <= tl_ax_rxidx;
  argx_rx_exp <= tl_ax_rxexp;

  ----------------------------------------------------------------------------- lanes
  -- the masks (one line per direction: the whole of the feature)
  en_tx <= txen_l;                                                              -- MUT:W3a
  en_rx <= rxen_l;                                                              -- MUT:W3b

  -- the role mux, in clk: logical lane <-> core side
  lmux : process(all)
    variable k : natural;
  begin
    cw_v <= (others => '0');
    for c in 0 to NCORE-1 loop cw_d(c) <= (others => '0'); end loop;
    for i in 0 to N_TX-1 loop
      k := txcore(role_l, i);
      tl_tx_up(i) <= s_txup(k) and en_tx(i) and not crst_r(k);
      if en_tx(i) = '1' then
        tl_tx_tready(i) <= cw_r(k);
        cw_v(k) <= tl_tx_tvalid(i);
        cw_d(k) <= tl_tx_tlast(i) & tl_tx_tdata(64*i+63 downto 64*i);
      else
        tl_tx_tready(i) <= '1';                   -- a masked lane's beats are dropped
      end if;
    end loop;
    for i in 0 to N_RX-1 loop
      k := rxcore(role_l, i);
      rc_up(i) <= s_rxup(k) and en_rx(i) and not crst_r(k);
      rc_tvalid(i) <= cq_v(k) and en_rx(i);
      rc_tlast(i) <= cq_d(k)(64);
      rc_tdata(64*i+63 downto 64*i) <= cq_d(k)(63 downto 0);
    end loop;
  end process;

  -- the RX beat into tp_link is REGISTERED (Task 8, 2026-12-05): the lane FIFO's output stage and
  -- the role mux were the head of the routed critical path (rxf ob_rp -> tp_link RX parse).  The RX
  -- FIFOs pop every cycle (q_ready '1'), so this is a plain one-cycle delay of beat, valid, last and
  -- the lane-up level together.
  rxreg : process(clk)
  begin
    if rising_edge(clk) then
      tl_rx_up <= rc_up; tl_rx_tvalid <= rc_tvalid; tl_rx_tlast <= rc_tlast; tl_rx_tdata <= rc_tdata;
    end if;
  end process;

  gcore : for k in 0 to NCORE-1 generate
    signal txq : std_logic_vector(64 downto 0);
    signal rxw : std_logic_vector(64 downto 0);
    signal txq_v, rxw_r : std_logic;
    signal rx_lvl : integer range 0 to 2*RX_LFIFO_DEPTH + 3;
    signal tx_lvl : integer range 0 to 2*LFIFO_DEPTH + 3;
    signal ut_rst_s, ur_rst_s : std_logic_vector(1 downto 0) := "11";
    signal ut_rst, ur_rst, u_txup, u_rxup, ovf_u : std_logic := '0';
    signal s_t, s_r, s_o : std_logic_vector(1 downto 0) := "00";
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of ut_rst_s, ur_rst_s, s_t, s_r, s_o : signal is "TRUE";
  begin
    txf : entity work.async_fifo
      generic map(W => 65, DEPTH => LFIFO_DEPTH, FAST_POP => true)
      port map(wclk => clk, wrst => rst, w_valid => cw_v(k), w_data => cw_d(k), w_ready => cw_r(k),
               w_level => tx_lvl, clr => '0', clr_done => open,
               rclk => aur_tx_clk(k), rrst => ut_rst, q_valid => txq_v, q_data => txq,
               q_ready => aur_tx_tready(k));
    aur_tx_tdata(64*k+63 downto 64*k) <= txq(63 downto 0);
    aur_tx_tlast(k) <= txq(64);
    aur_tx_tvalid(k) <= txq_v;

    rxw <= aur_rx_tlast(k) & aur_rx_tdata(64*k+63 downto 64*k);
    rxf : entity work.async_fifo
      generic map(W => 65, DEPTH => RX_LFIFO_DEPTH, FAST_POP => true)
      port map(wclk => aur_rx_clk(k), wrst => ur_rst, w_valid => aur_rx_tvalid(k), w_data => rxw,
               w_ready => rxw_r, w_level => rx_lvl, clr => '0', clr_done => open,
               rclk => clk, rrst => rst, q_valid => cq_v(k), q_data => cq_d(k), q_ready => '1');

    process(aur_tx_clk(k))
    begin
      if rising_edge(aur_tx_clk(k)) then
        ut_rst_s <= ut_rst_s(0) & rst;  ut_rst <= ut_rst_s(1);
        u_txup <= aur_tx_up(k);
      end if;
    end process;
    process(aur_rx_clk(k))
    begin
      if rising_edge(aur_rx_clk(k)) then
        ur_rst_s <= ur_rst_s(0) & rst;  ur_rst <= ur_rst_s(1);
        u_rxup <= aur_rx_up(k);
        if ur_rst = '1' then ovf_u <= '0';
        elsif aur_rx_tvalid(k) = '1' and rxw_r = '0' then ovf_u <= '1'; end if;
      end if;
    end process;
    process(clk)
    begin
      if rising_edge(clk) then
        s_t <= s_t(0) & u_txup;  s_r <= s_r(0) & u_rxup;  s_o <= s_o(0) & ovf_u;
      end if;
    end process;
    s_txup(k) <= s_t(1);  s_rxup(k) <= s_r(1);  s_ovf(k) <= s_o(1);
    u_dg : entity work.tp_rx_diag
      generic map(W => 32)
      port map(uclk => aur_rx_clk(k), urst => ur_rst, herr => aur_rx_herr(k), serr => aur_rx_serr(k),
               lup => aur_rx_lup(k), rbuf => aur_rxbuf_err(k), clk => clk, rst => rst, start => start,
               c_herr => dg_h(k), c_lupf => dg_l(k), c_serr => dg_s(k), c_rbuf => dg_r(k));
    obs_rx_lvl(16*k+15 downto 16*k) <= std_logic_vector(to_unsigned(rx_lvl, 16)) when OBS else (others => '0');
    obs_tx_lvl(16*k+15 downto 16*k) <= std_logic_vector(to_unsigned(tx_lvl, 16)) when OBS else (others => '0');
  end generate;

  -- lock flags (header, RX DIAGNOSTICS): one per quad's QPLL, one for the GTG MMCM
  gq : for q in 0 to NQ-1 generate
    u_lk : entity work.tp_lock_flag
      port map(clk => clk, rst => rst, start => start, lck => qpll_lock(q), fell => q_fell(q), lvl => q_lvl(q));
  end generate;
  u_gtgf : entity work.tp_lock_flag
    port map(clk => clk, rst => rst, start => start, lck => gtg_lock, fell => gtg_fell, lvl => gtg_lvl);

  ----------------------------------------------------------------------------- staging RAM
  src_we   <= sg_we    when soak_l = '1' else tap_we;
  src_slot <= sg_slot  when soak_l = '1' else tap_slot;
  src_ga   <= sg_ga    when soak_l = '1' else tap_gaddr;
  src_be   <= x"FF"    when soak_l = '1' else tap_be;
  src_d    <= sg_d     when soak_l = '1' else tap_data;
  src_done <= sg_done  when soak_l = '1' else tap_done;
  src_key  <= sg_key   when soak_l = '1' else tap_key;
  src_exp  <= sg_exp   when soak_l = '1' else tap_exp;
  src_rcrc <= sg_rcrc  when soak_l = '1' else tap_rcrc;

  stram : process(clk)
    variable a, s : natural;
    variable ph : std_logic;
  begin
    if rising_edge(clk) then
      if sc_on = '1' then
        if sc_a >= TPNG then ph := not sph_s(1); else ph := not sph_s(0); end if;
        st(sc_a) <= (others => '0');
        for i in 0 to 7 loop st(sc_a)(17*i+16) <= ph; end loop;
      elsif src_we = '1' and run_r = '1' and to_integer(src_ga) < TPNG then
        if src_slot = '1' then s := 1; else s := 0; end if;
        a := s * TPNG + to_integer(src_ga);
        for i in 0 to 7 loop
          if src_be(i) = '1' then
            st(a)(17*i+16 downto 17*i) <= sph_s(s) & src_d(16*i+15 downto 16*i);
          end if;
        end loop;
      end if;
      st_q <= st(ra_s);
      st_qa <= ra_s;
    end if;
  end process;

  ----------------------------------------------------------------------------- control
  ctl : process(clk)
    -- slots: 0 FREE, 1 FILL, 2 DONE
    variable sst : nat_arr(0 to 1) := (others => 0);
    variable sph : std_logic_vector(1 downto 0) := "00";
    variable skey : u32_arr(0 to 1) := (others => (others => '0'));
    variable sexp, srcrc : w32_arr(0 to 1) := (others => (others => '0'));
    variable sage : nat_arr(0 to 1) := (others => 0);
    variable oq : nat_arr(0 to 1) := (others => 0);
    variable oqn : natural range 0 to 2 := 0;
    -- emitter
    variable eact, eall : boolean := false;
    variable eh, eg, efg : natural := 0;
    variable ej : natural range 0 to 1 := 0;
    variable eq : std_logic_vector(8*17-1 downto 0) := (others => '0');
    variable ehold : natural range 0 to 7 := 0;
    variable cmp, fw : boolean;
    variable fb : natural range 0 to 1;
    variable fd : std_logic_vector(63 downto 0);
    variable fsrc : std_logic_vector(8*17-1 downto 0);
    -- arm queue, rxm slots, copy
    variable aq_key : u32_arr(0 to 1) := (others => (others => '0'));
    variable aq_slot : nat_arr(0 to 1) := (others => 0);
    variable aqn : natural range 0 to 2 := 0;
    variable rs_busy, rel_pend : bool_arr(0 to 1) := (others => false);
    variable rs_key : u32_arr(0 to 1) := (others => (others => '0'));
    variable rkey : u32 := (others => '0');
    variable kst : natural range 0 to 3 := 0;
    variable cact, cset : boolean := false;
    variable cb : natural := 0;
    variable ck_key : u32 := (others => '0');
    variable ck_slot : natural range 0 to 1 := 0;
    variable cexp, crcrc : w32 := (others => '0');
    variable pv : std_logic_vector(0 to 2) := "000";
    variable pi : nat_arr(0 to 2) := (others => 0);
    variable clo : std_logic_vector(63 downto 0) := (others => '0');
    variable cw : std_logic_vector(127 downto 0);
    variable armv, arms : std_logic;
    variable armk : u32;
    variable freev : std_logic_vector(1 downto 0);
    variable rx_ev : bool_arr(0 to 1) := (others => false);     -- SOAK: a copy of this slot set
    -- SOAK generator and checker
    variable sgs : natural range 0 to 7 := 0;
    variable s_pos : natural range 0 to 65536 := 0;
    variable s_ord : natural range 0 to N_EXCH := 0;
    variable s_lim : natural range 0 to 65536 := 0;
    variable s_key : u32 := (others => '0');
    variable s_slot : natural range 0 to 1 := 0;
    variable s_g : natural range 0 to TPNG := 0;
    variable s_out : natural range 0 to 7 := 0;     -- SOAK: peer messages armed and not yet copied
    variable s_st, ck_st : std_logic_vector(30 downto 0) := (others => '1');
    variable s_o, ck_o : std_logic_vector(127 downto 0);
    variable ck_bad : boolean := false;
    variable peer : std_logic;
    -- errors: 0 tap into a non-free slot, 1 tap_done on a FREE slot, 2 gearbox forced (incomplete
    -- group after tap_done), 3 arm queue overflow, 4 rx_free on a slot not set, 5 role changed
    -- while running, 6 RX FIFO overflow (any core), 7 an ARGX sent while one was held
    variable werr : std_logic_vector(7 downto 0) := (others => '0');
    -- counters
    variable cyc : u32 := (others => '0');
    variable sdc : u32_arr(0 to 1) := (others => (others => '0'));
    variable kl, kcp, kso, ksb, kst_tx : u32 := (others => '0');
    -- dn_coinc
    variable dprev, draw : std_logic_vector(NL-1 downto 0) := (others => '0');
    variable dago : u32_arr(0 to NL-1) := (others => (others => '1'));
    variable dcf : bool_arr(0 to NL-1) := (others => false);
    variable dcn : u32_arr(0 to NL-1) := (others => (others => '0'));
    variable fell : std_logic_vector(NL-1 downto 0);
    variable anyfell, other : boolean;
    variable i2 : natural;
    -- the ARGX hold: 8 is werr's ARGX-while-pending bit (bit 7)
    variable axp : boolean := false;
    variable axh : natural range 0 to 3 := 0;
    variable axok : boolean := false;
    variable ax_k : u32 := (others => '0');
    variable ax_v, ax_i : w32 := (others => '0');
    variable ax_e : std_logic_vector(15 downto 0) := (others => '0');

    procedure lanes_raw is
    begin
      for i in 0 to N_TX-1 loop draw(i) := s_txup(txcore(role_l, i)) and en_tx(i); end loop;
      for i in 0 to N_RX-1 loop draw(N_TX + i) := s_rxup(rxcore(role_l, i)) and en_rx(i); end loop;
    end procedure;
  begin
    if rising_edge(clk) then
      tl_start <= '0'; tl_fill_bwe <= '0'; tl_msg_ready <= '0'; tl_rx_release <= '0';
      rxm_we_r <= '0'; rxset_r <= "00"; sg_we <= '0'; sg_done <= '0'; sg_arm <= '0';
      sg_free <= "00"; sk_ax_send <= '0'; tl_ax_send <= '0';
      crst_r <= cfg_core_rst;
      cyc := cyc + 1;
      if rst = '1' then
        run_r <= '0'; rdy_r <= '0'; sc_on <= '0'; soak_l <= '0'; cfg_err <= '0'; sdone_r <= '0';
        sst := (others => 0); oqn := 0; eact := false; aqn := 0; cact := false; cset := false;
        rs_busy := (others => false); rel_pend := (others => false); pv := "000"; sgs := 0;
        werr := (others => '0'); axp := false; axh := 0;
      elsif start = '1' then
        run_r <= '1'; rdy_r <= '0'; sc_on <= '1'; sc_a <= 0; tl_start <= '1';
        role_l <= cfg_role;                                                   -- MUT:W5
        soak_l <= cfg_soak; ep_l <= cfg_epoch;
        txen_l <= cfg_tx_en; rxen_l <= cfg_rx_en;
        hb_l <= cfg_t_hb; rto_l <= cfg_t_rto; fat_l <= cfg_t_fatal;
        if cfg_soak_n = 0 or cfg_soak_n > 65536 then s_lim := 65536;
        else s_lim := to_integer(cfg_soak_n); end if;
        cfg_err <= '0'; sdone_r <= '0';
        sst := (others => 0); oqn := 0; eact := false; ehold := 0; sage := (others => 0);
        aqn := 0; cact := false; cset := false; kst := 0; pv := "000";
        rs_busy := (others => false); rel_pend := (others => false); rx_ev := (others => false);
        sgs := 0; s_pos := 0; s_ord := 0; s_out := 0; ck_bad := false;
        werr := (others => '0'); axp := false; axh := 0;
        kl := (others => '0'); kcp := (others => '0'); kso := (others => '0');
        ksb := (others => '0'); kst_tx := (others => '0');
        dcn := (others => (others => '0')); dago := (others => (others => '1'));
        dcf := (others => false);
        dprev := (others => '0');          -- set from the lanes once running (below)
      elsif run_r = '1' then
        -- the scrub
        if sc_on = '1' then
          if sc_a = 2*TPNG-1 then sc_on <= '0'; rdy_r <= '1'; dprev := draw; else sc_a <= sc_a + 1; end if;
        end if;
        if cfg_role /= role_l then cfg_err <= '1'; werr(5) := '1'; end if;
        for k in 0 to NCORE-1 loop
          if s_ovf(k) = '1' then werr(6) := '1'; end if;
        end loop;

        ------------------------------------------------------------ tap events
        if src_we = '1' then
          i2 := 0; if src_slot = '1' then i2 := 1; end if;
          if sst(i2) = 0 and oqn < 2 then
            sst(i2) := 1; oq(oqn) := i2; oqn := oqn + 1;
          elsif sst(i2) /= 1 then
            werr(0) := '1';
          end if;
        end if;
        for s in 0 to 1 loop
          if sst(s) = 2 and sage(s) < 7 then sage(s) := sage(s) + 1; end if;
        end loop;
        if src_done = '1' then
          i2 := 0; if src_slot = '1' then i2 := 1; end if;
          if sst(i2) = 1 then
            sst(i2) := 2; skey(i2) := src_key; sexp(i2) := src_exp; srcrc(i2) := src_rcrc;
            sage(i2) := 0; sdc(i2) := cyc;
          else
            werr(1) := '1';
          end if;
        end if;

        ------------------------------------------------------------ the emitter
        if ehold > 0 then ehold := ehold - 1; end if;
        if not eact then
          if oqn > 0 and tl_tx_free = '1' and ehold = 0 and rdy_r = '1' then
            eact := true; eh := oq(0); eg := 0; ej := 0; eall := false;
          end if;
        elsif ej = 1 then
          -- the odd beat of the group held in eq
          fw := true; fb := 1; fsrc := eq;
          ej := 0;
        elsif eall then
          if sst(eh) = 2 then
            tl_msg_ready <= '1';
            tl_msg_key <= skey(eh); tl_msg_exp <= sexp(eh); tl_msg_rcrc <= srcrc(eh);
            if cyc - sdc(eh) > kl then kl := cyc - sdc(eh); end if;
            sst(eh) := 0; sph(eh) := not sph(eh);
            oq(0) := oq(1); oqn := oqn - 1;
            eact := false; ehold := 3;
          end if;
        elsif st_qa = eh * TPNG + eg then
          cmp := true;
          for i in 0 to 7 loop
            if st_q(17*i+16) /= sph(eh) then cmp := false; end if;
          end loop;
          if not cmp and sst(eh) = 2 and sage(eh) >= 4 then
            werr(2) := '1'; cmp := true;
          end if;
          if cmp then
            fw := true; fb := 0; fsrc := st_q;
            eq := st_q; efg := eg; ej := 1;
            if eg = TPNG-1 then eall := true; else eg := eg + 1; end if;
          end if;
        end if;
        if fw then
          for i in 0 to 3 loop
            fd(16*i+15 downto 16*i) := fsrc(17*(4*fb+i)+15 downto 17*(4*fb+i));
          end loop;
          tl_fill_baddr <= to_unsigned(2*efg + fb, 16);
          tl_fill_beat <= fd;
          if fw and fb = 0 then tl_fill_bwe <= '1'; end if;
          if fw and fb = 1 then tl_fill_bwe <= '1'; end if;                  -- MUT:W4
        end if;
        fw := false;

        ------------------------------------------------------------ the ARGX hold
        if axh > 0 then axh := axh - 1; end if;
        if (soak_l = '0' and argx_send = '1') or (soak_l = '1' and sk_ax_send = '1') then
          if axp then
            werr(7) := '1';
          elsif soak_l = '1' then
            axp := true; ax_k := sk_ax_key; ax_v := sk_ax_val; ax_i := sk_ax_idx; ax_e := sk_ax_exp;
          else
            axp := true; ax_k := argx_key; ax_v := argx_val; ax_i := argx_idx; ax_e := argx_exp;
          end if;
        end if;
        if axp and oqn = 0 and not eact and ehold = 0 and axh = 0 and tl_ax_acked = '1' then
          tl_ax_send <= '1'; tl_ax_key <= ax_k; tl_ax_val <= ax_v; tl_ax_idx <= ax_i; tl_ax_exp <= ax_e;
          axp := false; axh := 3;
        end if;
        axok := not axp and axh = 0 and tl_ax_acked = '1';

        ------------------------------------------------------------ arm, free, release
        if soak_l = '1' then
          armv := sg_arm; arms := sg_arm_slot; armk := sg_arm_key; freev := sg_free;
        else
          armv := rx_arm; arms := rx_arm_slot; armk := rx_arm_key; freev := rx_free;
        end if;
        if armv = '1' then
          if aqn < 2 then
            aq_key(aqn) := armk;
            if arms = '1' then aq_slot(aqn) := 1; else aq_slot(aqn) := 0; end if;
            aqn := aqn + 1;
          else
            werr(3) := '1';
          end if;
        end if;
        for s in 0 to 1 loop
          if freev(s) = '1' then
            if rs_busy(s) then rs_busy(s) := false; rel_pend(s) := true;
            else werr(4) := '1'; end if;
          end if;
        end loop;
        if kst < 3 then kst := kst + 1; end if;

        -- rx_set: one edge AFTER the edge that registered the last group write
        if cset then
          if soak_l = '0' then rxset_r(ck_slot) <= '1'; end if;
          rxse_r <= cexp; rxsc_r <= crcrc;
          rs_busy(ck_slot) := true; rs_key(ck_slot) := ck_key;
          rx_ev(ck_slot) := true;
          aq_key(0) := aq_key(1); aq_slot(0) := aq_slot(1); aqn := aqn - 1;
          kcp := kcp + 1;
          if soak_l = '1' then
            peer := not role_l;
            if cexp /= sk_exp(ep_l, ck_key, peer) or crcrc /= sk_rcrc(ep_l, ck_key, peer) then
              ck_bad := true;
            end if;
            if ck_bad then ksb := ksb + 1; else kso := kso + 1; end if;
          end if;
          cset := false;
        end if;

        -- the read pipeline: the beat issued three edges ago is on rd_beat now
        if pv(2) = '1' then
          if pi(2) mod 2 = 0 then
            clo := tl_rd_beat;
          else
            cw := tl_rd_beat & clo;
            if soak_l = '0' then rxm_we_r <= '1'; end if;
            rxm_wa_r <= to_unsigned(ck_slot * TPNG + pi(2) / 2, 16);
            rxm_wd_r <= cw;
            if soak_l = '1' then
              p128(ck_st, ck_o);
              if ck_o /= cw then ck_bad := true; end if;
            end if;
          end if;
          if pi(2) = MB - 1 then cact := false; end if;
          if pi(2) = MB - 1 then cset := true; end if;                       -- MUT:W1
        end if;
        pv(2) := pv(1); pi(2) := pi(1); pv(1) := pv(0); pi(1) := pi(0); pv(0) := '0';

        if cset or cact then
          -- issuing reads (cset: the last beat is back; rx_set goes out at the next edge)
          if cb < MB and cact then
            tl_rd_addr <= to_unsigned(cb * W, 16);
            pv(0) := '1'; pi(0) := cb; cb := cb + 1;
          end if;
        elsif pv = "000" and (rel_pend(0) or rel_pend(1)) then
          -- release one message in tp_link (no read in flight: rx_key is the read's key too)
          if rel_pend(0) then i2 := 0; else i2 := 1; end if;
          rkey := rs_key(i2); tl_rx_release <= '1'; rel_pend(i2) := false; kst := 0;
        elsif pv = "000" and aqn > 0 then
          if rkey /= aq_key(0) then
            rkey := aq_key(0); kst := 0;
          elsif kst >= 2 and not rs_busy(aq_slot(0))
                and tl_rx_done = '1' then                                     -- MUT:W2
            cact := true; cb := 0; ck_key := aq_key(0); ck_slot := aq_slot(0);
            cexp := tl_rx_exp; crcrc := tl_rx_rcrc;
            if soak_l = '1' then
              peer := not role_l;                                             -- MUT:W7
              ck_st := sk_seed(ep_l, ck_key, peer); ck_bad := false;
            end if;
          end if;
        end if;
        tl_rx_key <= rkey;

        ------------------------------------------------------------ SOAK
        if soak_l = '1' and rdy_r = '1' then
          -- the consumer: each copied peer message is freed at once (VEC_RES3's done, immediate)
          for s in 0 to 1 loop
            if rx_ev(s) then
              rx_ev(s) := false; sg_free(s) <= '1'; s_out := s_out - 1;
            end if;
          end loop;
          case sgs is
            when 0 =>                                   -- next exchange
              if s_pos >= s_lim then
                sdone_r <= '1'; sgs := 7;
              elsif s_ord < N_EXCH then
                s_key := shift_left(to_unsigned(s_pos, 32), 9) or shift_left(to_unsigned(s_ord / 2, 32), 2)
                         or to_unsigned(s_ord mod 2, 32);
                s_slot := s_ord mod 2;
                if sst(s_slot) = 0 and txfree_r(s_slot) = '1' and aqn < 2 then
                  sg_arm <= '1'; sg_arm_key <= s_key;
                  if s_slot = 1 then sg_arm_slot <= '1'; else sg_arm_slot <= '0'; end if;
                  s_st := sk_seed(ep_l, s_key, role_l); s_g := 0;
                  s_out := s_out + 1;
                  sgs := 1;
                end if;
              else
                s_key := shift_left(to_unsigned(s_pos, 32), 9)
                         or shift_left(to_unsigned(N_EXCH / 2 - 1, 32), 2) or to_unsigned(2, 32);
                if axok then
                  sk_ax_send <= '1'; sk_ax_key <= s_key;
                  sk_ax_val <= sk_exp(ep_l, s_key, role_l) xor x"0F0F0F0F";
                  sk_ax_idx <= sk_rcrc(ep_l, s_key, role_l);
                  sk_ax_exp <= std_logic_vector(s_key(15 downto 0)) xor dmask(role_l)(15 downto 0);
                  sgs := 4;
                end if;
              end if;
            when 1 =>                                   -- the message's groups
              p128(s_st, s_o);
              sg_we <= '1'; sg_ga <= to_unsigned(s_g, 16); sg_d <= s_o;
              if s_slot = 1 then sg_slot <= '1'; else sg_slot <= '0'; end if;
              if s_g = TPNG-1 then sgs := 2; else s_g := s_g + 1; end if;
            when 2 =>
              sg_done <= '1'; sg_key <= s_key;
              sg_exp <= sk_exp(ep_l, s_key, role_l); sg_rcrc <= sk_rcrc(ep_l, s_key, role_l);
              kst_tx := kst_tx + 1;
              sgs := 3;
            when 3 =>                                   -- PACING (header, SOAK)
              if s_out = 0 then                                                 -- MUT:W10
                s_ord := s_ord + 1; sgs := 0;
              end if;
            when 4 =>                                   -- the peer's ARGX
              if tl_ax_rxv = '1' and tl_ax_rxkey = (s_key and shift_right(unsigned'(x"FFFFFFFF"), 32 - KEY_W)) then
                peer := not role_l;
                if tl_ax_rxval /= (sk_exp(ep_l, s_key, peer) xor x"0F0F0F0F")
                   or tl_ax_rxidx /= sk_rcrc(ep_l, s_key, peer)
                   or tl_ax_rxexp /= (std_logic_vector(s_key(15 downto 0)) xor dmask(peer)(15 downto 0)) then
                  ksb := ksb + 1;
                else
                  kso := kso + 1;
                end if;
                kst_tx := kst_tx + 1;
                s_ord := 0; s_pos := s_pos + 1; sgs := 0;
              end if;
            when others => null;
          end case;
        end if;

        ------------------------------------------------------------ dn_coinc
        if rdy_r = '1' then
          lanes_raw;
          fell := dprev and not draw;
          anyfell := fell /= (fell'range => '0');
          for l in 0 to NL-1 loop
            if fell(l) = '1' then
              other := false;
              for m in 0 to NL-1 loop
                if m /= l and (fell(m) = '1' or dago(m) < WIN) then other := true; end if;
              end loop;
              if other then dcn(l) := dcn(l) + 1; dcf(l) := true; else dcf(l) := false; end if;
            elsif anyfell and dago(l) < WIN and not dcf(l) then
              dcn(l) := dcn(l) + 1; dcf(l) := true;
            end if;
          end loop;
          for l in 0 to NL-1 loop
            if fell(l) = '1' then dago(l) := (others => '0');
            elsif dago(l) /= x"FFFFFFFF" then dago(l) := dago(l) + 1; end if;
          end loop;
          dprev := draw;
        else
          lanes_raw;
        end if;
      end if;

      -- outputs
      for s in 0 to 1 loop
        if run_r = '1' and rdy_r = '1' and sst(s) = 0 and soak_l = '0' then txfree_r(s) <= '1';
        elsif run_r = '1' and rdy_r = '1' and sst(s) = 0 and soak_l = '1' then txfree_r(s) <= '1';
        else txfree_r(s) <= '0'; end if;
      end loop;
      if aqn < 2 and soak_l = '0' then armrdy_r <= '1'; else armrdy_r <= '0'; end if;
      if axok then axok_r <= '1'; else axok_r <= '0'; end if;
      sph_s <= sph;
      ra_s <= eh * TPNG + eg;
      werr_bits <= werr;
      if werr /= x"00" then werr_r <= '1'; else werr_r <= '0'; end if;
      c_lag <= kl; c_copy <= kcp; c_sok <= kso; c_sbad <= ksb; c_stx <= kst_tx;
      for l in 0 to NL-1 loop c_coinc(l) <= dcn(l); end loop;
    end if;
  end process;

  tx_free <= txfree_r when soak_l = '0' else "00";
  rx_arm_ready <= armrdy_r;
  rxm_we <= rxm_we_r;  rxm_wa <= rxm_wa_r;  rxm_wd <= rxm_wd_r;
  rx_set <= rxset_r;  rx_set_exp <= rxse_r;  rx_set_rcrc <= rxsc_r;
  core_rst_o <= crst_r;
  st_tx_up <= s_txup;  st_rx_up <= s_rxup;
  running <= run_r;  ready <= rdy_r;
  fatal <= tl_fatal;  peer_abort <= tl_pab;  proto_err <= tl_perr;  ord_err <= tl_oerr;
  wrap_err <= werr_r;  soak_done <= sdone_r;

  ----------------------------------------------------------------------------- counter page
  -- 0 magic "TCL1"; 1 status; 2 shape; 3..16 tp_link globals; 17..22 wrapper; 24..31 c_ex_hist;
  -- 32 + 8i TX lane i (frames, data, resent, acks, falls, dn_coinc, dn_edges), i < 7;
  -- 96 + 8i RX lane i (falls, crc, commit, dup, stale, dn_coinc), i < 7; 160 + 8i + b RX lane i dnhist b;
  -- 23 lock flags; 224 + 4k core k's RX diagnostics (hard_err, lane_up falls, soft_err, rxbuf).
  -- LINK DIAG (jc_tp_top ID version 3, 2026-12-09; the slots of lane 7, which no shape has:
  -- TP_MAX_LANES = 7): 88..90 every RX lane down (entries, cycles, max cycles), 91..93 no usable
  -- TX lane (entries, cycles, max cycles), 94 / 95 / 152 / 153 resends by cause (RTO, failover,
  -- re-up, TX drop).  TX lane field 6 = its lane_dn rising edges.
  cpage : process(clk)
    variable a, i, f : natural;
    variable d : w32;
  begin
    if rising_edge(clk) then
      a := to_integer(cp_addr);
      d := (others => '0');
      case a is
        when 0 => d := x"54434C31";
        when 1 =>
          d(0) := run_r; d(1) := rdy_r; d(2) := tl_fatal; d(3) := tl_pab; d(4) := tl_perr;
          d(5) := tl_oerr; d(6) := cfg_err; d(7) := role_l; d(8) := soak_l; d(9) := sdone_r;
          d(10) := tl_tx_idle; d(11) := werr_r;
          d(NCORE+15 downto 16) := s_ovf;
        when 2 =>
          d(3 downto 0) := std_logic_vector(to_unsigned(N_TX, 4));
          d(7 downto 4) := std_logic_vector(to_unsigned(N_RX, 4));
          d(11 downto 8) := std_logic_vector(to_unsigned(NCK, 4));
          d(31 downto 16) := std_logic_vector(to_unsigned(TPNG, 16));
        when 3 => d := std_logic_vector(k_rto);
        when 4 => d := std_logic_vector(k_hb);
        when 5 => d := std_logic_vector(k_fo);
        when 6 => d := std_logic_vector(k_pro);
        when 7 => d := std_logic_vector(k_tcu);
        when 8 => d := std_logic_vector(k_mtx);
        when 9 => d := std_logic_vector(k_mrx);
        when 10 => d := std_logic_vector(k_exm);
        when 11 => d := std_logic_vector(k_oer);
        when 12 => d := std_logic_vector(k_axt);
        when 13 => d := std_logic_vector(k_axr);
        when 14 => d := std_logic_vector(tl_fkey);
        when 15 => d(7 downto 0) := tl_ftxbm; d(15 downto 8) := tl_frxbm;
                   d(23 downto 16) := ep_l;
        when 16 => d(23 downto 0) := tl_flanes;
        when 17 => d := std_logic_vector(c_lag);
        when 18 => d := std_logic_vector(c_copy);
        when 19 => d := std_logic_vector(c_sok);
        when 20 => d := std_logic_vector(c_sbad);
        when 21 => d := std_logic_vector(c_stx);
        when 22 => d(7 downto 0) := werr_bits;
        when 23 => d(NQ-1 downto 0) := q_fell; d(NQ+7 downto 8) := q_lvl;
                   d(16) := gtg_fell; d(17) := gtg_lvl;
        when 24 to 31 => d := std_logic_vector(k_exh(a - 24));
        when 88 => d := std_logic_vector(k_rxon);
        when 89 => d := std_logic_vector(k_rxoc);
        when 90 => d := std_logic_vector(k_rxom);
        when 91 => d := std_logic_vector(k_txon);
        when 92 => d := std_logic_vector(k_txoc);
        when 93 => d := std_logic_vector(k_txom);
        when 94 => d := std_logic_vector(k_rsto);
        when 95 => d := std_logic_vector(k_rsfo);
        when 152 => d := std_logic_vector(k_rsru);
        when 153 => d := std_logic_vector(k_rsdr);
        when 32 to 87 =>
          i := (a - 32) / 8; f := (a - 32) mod 8;
          if i < N_TX then
            case f is
              when 0 => d := std_logic_vector(k_txf(i));
              when 1 => d := std_logic_vector(k_txd(i));
              when 2 => d := std_logic_vector(k_txr(i));
              when 3 => d := std_logic_vector(k_txa(i));
              when 4 => d := std_logic_vector(k_txfl(i));
              when 5 => d := std_logic_vector(c_coinc(i));
              when 6 => d := std_logic_vector(k_dne(i));
              when others => null;
            end case;
          end if;
        when 96 to 151 =>
          i := (a - 96) / 8; f := (a - 96) mod 8;
          if i < N_RX then
            case f is
              when 0 => d := std_logic_vector(k_rxf(i));
              when 1 => d := std_logic_vector(k_rxc(i));
              when 2 => d := std_logic_vector(k_rxm(i));
              when 3 => d := std_logic_vector(k_rxd(i));
              when 4 => d := std_logic_vector(k_rxs(i));
              when 5 => d := std_logic_vector(c_coinc(N_TX + i));
              when others => null;
            end case;
          end if;
        when 160 to 223 =>
          i := (a - 160) / 8; f := (a - 160) mod 8;
          if i < N_RX then d := std_logic_vector(k_dnh(8*i + f)); end if;
        when 224 to 255 =>
          i := (a - 224) / 4; f := (a - 224) mod 4;
          if i < NCORE then
            case f is
              when 0 => d := std_logic_vector(dg_h(i));
              when 1 => d := std_logic_vector(dg_l(i));
              when 2 => d := std_logic_vector(dg_s(i));
              when others => d := std_logic_vector(dg_r(i));
            end case;
          end if;
        when others => null;
      end case;
      cp_data <= d;
    end if;
  end process;
end architecture;
