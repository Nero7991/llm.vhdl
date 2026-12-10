-- rtl/tp_link.vhd -- the TP link-layer retry engine (spec 2026-12-02-jc-tensor-parallel-design
-- section 5.3; rulings T3 and tplink-plan.md R1/R2). One instance per die, N_TX simplex TX lanes
-- and N_RX simplex RX lanes (independent Aurora 64B66B channels, W = 2 words per beat, the
-- AXIS convention of rtl/jc_link_rx.vhd / jc_link_tx.vhd: RX has no tready, a channel_up fall
-- returns the RX parser to a header). The engine runs on its own state machines; ACKs,
-- heartbeats, resends and failover need nothing from the sequencer.
--
-- Messages. The sequencer (or the A y drain) fills a free TX buffer through fill_* (word
-- address within the message, 32-bit words), then pulses msg_ready with the message key (the
-- XID without its epoch, strictly increasing within a run), its chunk count (1..NCHUNK), the
-- exponent and the residual CRC. On the RX side it names the key it waits on (rx_key); rx_done
-- rises when that message is complete, the payload is read through rd_addr / rd_data (two
-- cycles of latency), and rx_release frees the buffer once VEC_RES3 has consumed it. Release
-- must precede the drain of the next message (ledger R1 D3; counted in c_third_cu).
--
-- Chunks (rtl/tp_link_pkg.vhd). DATA chunks are committed only on a good trailer CRC, the
-- run's epoch, a sane index, and a key that is the current or next message: a payload always
-- lands in a free slot of the receiving lane's pool and is made visible by the table at commit,
-- so a bad or duplicate chunk never overwrites committed data. Duplicates and chunks of a
-- released key are dropped and re-acknowledged. Every chunk carries the ACK field (done key,
-- two (key, bitmap) entries, the sender's RX channel_up mask). An ACK chunk goes out at once
-- on each commit, duplicate and RX channel_up edge, and every T_HB on every up TX lane while
-- the link is enabled (heartbeat, R1 D5).
--
-- Resend. Per-chunk timer from the end of the chunk's last send; resent when T_RTO passes
-- without its bit. Timers are frozen while the lane it went out on is down, where "down" is
-- the local TX channel_up low OR the peer's last reported RX channel_up low for that lane (R1
-- D4: the measured downs are RX-only and invisible to the sender), and also while every local RX
-- lane is down, since no ACK can arrive then (ledger R3). A chunk on a down lane moves
-- to an up lane at once (failover); with no lane up no DATA is sent; when a lane comes back
-- its missing chunks go at once.
--
-- Fatal. No new commit and no new ACK bit for T_FATAL while anything is outstanding latches
-- fatal (key, bitmaps, lane states), stops DATA, and sends ABORT on every up lane, repeated
-- every T_HB. A received ABORT of the run's epoch latches peer_abort and stops DATA.
--
-- TP phase 3 (plan docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 3, 2026-12-05):
--   fill_bwe   (Task 4) a whole TX beat per cycle at beat address fill_baddr, for the card wrapper's
--              128-bit tap gearbox (two beats per group); fill_we's 32-bit path is unchanged.
--   force_fatal (2026-12-05, floor ruling) latches fatal at once, the same as the T_FATAL
--              watchdog (stops DATA, ABORT on every up lane); the card wrapper drives it from a
--              lane FIFO overflow so an overflow stops the exchange on both dies.
--   RAMS (Task 8, 2026-12-05) the TX buffers and RX pools are separate simple dual-port RAM
--              processes (block RAM), not signals of the main process.  Writes land ONE cycle
--              after the cycle that issues them (registered write port).  Safe because no beat is
--              read within a cycle of its write: a TX beat is read only after msg_ready and after
--              the frame's HB header beats; an RX beat only after its chunk commits on the
--              trailer and the reader sees rx_done.  Read timing is unchanged (rd_data / rd_beat
--              two cycles after rd_addr; a TX payload beat in the cycle after its issue).
--   ck_tmr (Task 8) the per-chunk 32-bit RTO timers are written only at constant indices.  The two
--              dynamic-index clears (ck_tmr(ix) := 0 at msg_ready and at a chunk's last beat) kept
--              Vivado 2023.2 synth_design in elaboration for > 60 min at the card generics and
--              > 8 min at 1x1 (MEASURED, docs/debugging/2026-12-05_tp-link-vivado-elaboration-stall.md).
--   rd_beat    the whole RX beat at rd_addr / W, the same two cycles after rd_addr as rd_data
--              (the card wrapper's copy engine reads beats; rd_data is unchanged).
--   ARGX       the argmax exchange (spec 3.3, tp_link slot 2): a register pair outside the two
--              message buffers.  argx_send latches (key, value, index, exponent) and sends ONE
--              header-only ARGX chunk (w0[15:0] exponent, w1 key, w6 value, w7 index); it is
--              resent at T_RTO, moved off a down lane and frozen exactly like a DATA chunk, counts
--              as outstanding for T_FATAL, and is acknowledged by an ACK chunk carrying w5[6] and
--              the received key in w6.  The receiver latches the newest key (a key at or below the
--              latched one is a duplicate: re-ACKed, not taken) and presents it on argx_rx_*.
--   N_EXCH     data exchanges per token (2 x blocks); 0 (default) = the check is off.  Each
--              message key and ARGX key carries ordinal 2*blk + slot (key bits 8:2, 1:0); the
--              sender checks it against its own exchange count (0, 1, ... N_EXCH, then 0 again)
--              and latches ord_err on a mismatch (a skipped or repeated step); a received ARGX
--              whose ordinal is not N_EXCH also latches it.
--   RXBK       (Task 8, 2026-12-05, main-session ruling) the RX buffer bookkeeping is ONE registered
--              unit that handles ONE event per cycle.  Sources: each RX lane's DATA commit latch
--              (dq_*, written at a good DATA trailer) and the release latch (rel_*, written at
--              rx_release with rx_key).  Stage A picks one source round-robin into ev_*; stage B
--              applies it to the buffers (allocate / duplicate / commit, or release).  Slot pools:
--              bsl(e, l) is the set of lane l's slots holding buffer e's chunks, written only by
--              stage B (set at commit, cleared whole at release); lane l's free list at a DATA
--              header end is the complement of OR_e bsl(e, l), minus the slot of its own commit
--              still waiting in dq / ev.  Everything the lanes, rx_done, the read port and the
--              watchdog read of this state is its start-of-cycle value.
--              NO EVENT IS LOST: a waiting source is served within N_RX + 1 cycles (round robin,
--              one service per cycle, no back-pressure on ev), and two DATA trailers of one lane
--              are at least HB + PB + 1 cycles apart, so with N_RX + 1 <= HB + PB (refused at
--              elaboration otherwise, CHK) a lane's latch is always empty when its next trailer
--              arrives, and at most one commit per lane is pending at any header end.  A trailer
--              that finds its latch full fails an assertion in every bench and latches proto_err.
--              A release while one is pending is refused as a protocol error (a caller releases
--              only on rx_done, which is held low while a release is pending).  NSLOT is
--              NRXBUF * NCHUNK + 2: one landing slot plus one held by that pending commit.
--              Latency: a commit (rb_bm, ack_req, k_rxm) lands 2 .. N_RX + 2 cycles after its
--              trailer (was 1), a release 2 .. N_RX + 2 cycles after rx_release (was 0, the same
--              cycle); rx_done is low from the rx_release cycle on, as before.
--   LINK DIAG  (2026-12-09, docs/2026-12-09_link-diag-counters.md) outage and resend-cause counters
--              for the silicon stalls of docs/debugging/2026-12-09_tp-link-fall-stall.md:
--              c_rxdn_n / _cyc / _max  every local RX lane down at once (rx_any low): entries, total
--                                      cycles and the longest one (updated while it lasts);
--              c_txdn_n / _cyc / _max  no usable TX lane (any_up false: every lane's local TX
--                                      channel_up low or its peer-reported RX channel_up low);
--              c_tx_dnedge(l)          rising edges of lane_dn(l) (either source);
--              c_rs_rto / _fo / _reup / _drop  each resend (c_tx_resent) by the cause that made the
--                                      chunk pending: RTO expiry, failover off a down lane, the re-up
--                                      rule, or a local TX channel_up fall that dropped its frame.
--                                      The cause is taken when the frame starts and cleared there,
--                                      so sum(c_rs_*) = sum(c_tx_resent) (ARGX resends are in
--                                      neither).
--              All count from the lane-state flags of the PREVIOUS cycle (registered, off the lane
--              state path), reset at run_start like every other counter, and saturate at 2^32 - 1.
-- Single clock domain: the per-lane Aurora user_clk crossings belong to the card wrapper
-- (open item, tplink-report.md). Mutation anchors are the "-- MUT:" line tags
-- (sim/mutate_tp_link.sh); each tagged line is the whole of one feature.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.jc_link_pkg.all;
use work.tp_link_pkg.all;

entity tp_link is
  generic(
    W           : positive := 2;          -- 32-bit words per beat (Aurora 64B66B user width 64)
    N_TX        : positive := 1;
    N_RX        : positive := 1;
    NCHUNK      : positive := 5;          -- chunks per full message (<= 6)
    CHUNK_BEATS : positive := 256;        -- 2,048 B at W = 2
    NBUF        : positive := 2;          -- TX and RX message buffers (spec 5.3: 2)
    KEY_W       : positive := 25;         -- XID key width: position 16, block 7, slot 2
    LANE_MAP    : std_logic_vector(27 downto 0) := x"6543210";  -- peer RX lane of TX lane i
    CYC_PER_US  : positive := 125;
    N_EXCH      : natural := 0;           -- phase 3: data exchanges per token; 0 = no ordinal check
    -- THE LANE SET (2026-12-04; tp_link_pkg): N_TX / N_RX are 1..7, DIE is this instance's die,
    -- TX_CH / RX_CH the GT channel of each logical lane, any of 0-14 in either direction (every
    -- channel is wired both ways; 15 is the PCIe host port).  The card wrapper places one Aurora
    -- channel per entry; this unit only refuses an illegal set at elaboration.  Defaults: die 0,
    -- today's fitted set, channels 0,2,4,6 out and 8,10,12,14 in.
    DIE         : natural := 0;
    TX_CH       : tp_chan_arr := TP_D0_TX_CH;
    RX_CH       : tp_chan_arr := TP_D0_RX_CH);
  port(
    clk, rst    : in  std_logic;
    run_start   : in  std_logic;
    epoch       : in  std_logic_vector(7 downto 0);
    t_hb, t_rto, t_fatal : in unsigned(31 downto 0);
    -- TX message side
    tx_free     : out std_logic;
    fill_we     : in  std_logic;
    fill_addr   : in  unsigned(15 downto 0);
    fill_data   : in  std_logic_vector(31 downto 0);
    -- phase 3 (Task 4): a whole beat per cycle at beat address fill_baddr (the card wrapper's
    -- gearbox); exclusive with fill_we (fill_bwe wins).  Unused (default '0') by every other user.
    fill_bwe    : in  std_logic := '0';
    fill_baddr  : in  unsigned(15 downto 0) := (others => '0');
    fill_beat   : in  std_logic_vector(32*W-1 downto 0) := (others => '0');
    msg_ready   : in  std_logic;
    msg_key     : in  unsigned(31 downto 0);
    msg_nchunk  : in  unsigned(3 downto 0);
    msg_exp     : in  std_logic_vector(31 downto 0);
    msg_rcrc    : in  std_logic_vector(31 downto 0);
    tx_idle     : out std_logic;
    -- RX message side
    rx_key      : in  unsigned(31 downto 0);
    rx_done     : out std_logic;
    rx_exp      : out std_logic_vector(31 downto 0);
    rx_rcrc     : out std_logic_vector(31 downto 0);
    rd_addr     : in  unsigned(15 downto 0);
    rd_data     : out std_logic_vector(31 downto 0);
    rx_release  : in  std_logic;
    rd_beat     : out std_logic_vector(32*W-1 downto 0);
    -- the argmax exchange (phase 3)
    argx_send   : in  std_logic := '0';
    argx_key    : in  unsigned(31 downto 0) := (others => '0');
    argx_val    : in  std_logic_vector(31 downto 0) := (others => '0');
    argx_idx    : in  std_logic_vector(31 downto 0) := (others => '0');
    argx_exp    : in  std_logic_vector(15 downto 0) := (others => '0');
    argx_acked  : out std_logic;
    argx_rx_valid : out std_logic;
    argx_rx_key : out unsigned(31 downto 0);
    argx_rx_val, argx_rx_idx : out std_logic_vector(31 downto 0);
    argx_rx_exp : out std_logic_vector(15 downto 0);
    ord_err     : out std_logic;
    c_ord_err, c_argx_tx, c_argx_rx : out unsigned(31 downto 0);
    -- lanes
    tx_tdata    : out std_logic_vector(N_TX*32*W-1 downto 0);
    tx_tlast    : out std_logic_vector(N_TX-1 downto 0);
    tx_tvalid   : out std_logic_vector(N_TX-1 downto 0);
    tx_tready   : in  std_logic_vector(N_TX-1 downto 0);
    tx_up       : in  std_logic_vector(N_TX-1 downto 0);
    rx_tdata    : in  std_logic_vector(N_RX*32*W-1 downto 0);
    rx_tlast    : in  std_logic_vector(N_RX-1 downto 0);
    rx_tvalid   : in  std_logic_vector(N_RX-1 downto 0);
    rx_up       : in  std_logic_vector(N_RX-1 downto 0);
    -- status
    fatal, peer_abort, proto_err : out std_logic;
    fatal_key   : out unsigned(31 downto 0);
    fatal_txbm, fatal_rxbm : out std_logic_vector(7 downto 0);
    fatal_lanes : out std_logic_vector(23 downto 0);
    -- phase 3 (rtl/tp_card_link.vhd): latch fatal now (stops DATA, sends ABORT) exactly as the
    -- T_FATAL watchdog does; the card wrapper drives it from a lane FIFO overflow.  Default '0'.
    force_fatal : in  std_logic := '0';
    -- counters (per TX lane, per RX lane, per die)
    c_tx_frames, c_tx_data, c_tx_resent, c_tx_acks, c_tx_falls : out tp_u32_arr(0 to N_TX-1);
    c_rx_falls, c_rx_crc, c_rx_commit, c_rx_dup, c_rx_stale : out tp_u32_arr(0 to N_RX-1);
    c_rx_dnhist : out tp_u32_arr(0 to 8*N_RX-1);
    c_rto, c_hb, c_failover, c_proto, c_third_cu, c_msg_tx, c_msg_rx, c_ex_max : out unsigned(31 downto 0);
    c_ex_hist   : out tp_u32_arr(0 to 7);
    -- LINK DIAG (header): whole-direction outages, lane_dn edges, resend causes
    c_rxdn_n, c_rxdn_cyc, c_rxdn_max, c_txdn_n, c_txdn_cyc, c_txdn_max : out unsigned(31 downto 0);
    c_tx_dnedge : out tp_u32_arr(0 to N_TX-1);
    c_rs_rto, c_rs_fo, c_rs_reup, c_rs_drop : out unsigned(31 downto 0));
end entity;

architecture rtl of tp_link is
  constant WB      : positive := 32 * W;
  constant HB      : positive := TP_HDR_WORDS / W;
  constant PB      : positive := CHUNK_BEATS;
  constant MSGB    : positive := NCHUNK * PB;
  constant TXD     : positive := NBUF * MSGB;
  constant NRXBUF  : positive := NBUF;                                            -- MUT:M3
  constant NSLOT   : positive := NRXBUF * NCHUNK + 2;    -- RXBK: + the slot of a pending commit
  constant RXD     : positive := NSLOT * PB;
  constant NCK     : positive := NBUF * NCHUNK;
  constant FD      : positive := 4;                       -- per-lane output FIFO depth
  constant CHK     : natural range 0 to 0 := (TP_HDR_WORDS mod W) + boolean'pos(NCHUNK > 6)
                     + boolean'pos(N_RX > TP_MAX_LANES) + boolean'pos(N_TX > TP_MAX_LANES)
                     + boolean'pos(not tp_lanes_ok(N_TX, TX_CH, DIE, true))
                     + boolean'pos(not tp_lanes_ok(N_RX, RX_CH, DIE, false))
                     + boolean'pos(NBUF > 2)
                     + boolean'pos(KEY_W > 32)
                     + boolean'pos(TP_HDR_WORDS / W < 2)    -- txa uses ln_b / ln_c one cycle late
                     + boolean'pos(N_RX + 1 > TP_HDR_WORDS / W + CHUNK_BEATS);  -- RXBK service bound
  constant KMASK   : unsigned(31 downto 0) := shift_right(x"FFFFFFFF", 32 - KEY_W);

  subtype beat_t is std_logic_vector(WB-1 downto 0);
  subtype w32 is std_logic_vector(31 downto 0);
  subtype u32 is unsigned(31 downto 0);
  type txwram_t is array (0 to TXD-1) of w32;
  type rxram_t  is array (0 to RXD-1) of beat_t;
  -- The two buffer RAMs are NOT read or written inside the main process (Task 8, 2026-12-05):
  -- written there, Vivado 2023.2 tried to build them as 3D/record RAMs ([Synth 8-11357], 655,360
  -- and 720,896 registers) and had not left RTL optimisation after 61 minutes.  Each word RAM of
  -- each lane is its own simple dual-port process below; the main process drives registered write
  -- ports (one cycle later than before; see the header note) and registered read addresses.

  type hdr_t   is array (0 to TP_HDR_WORDS-1) of w32;
  type hdrs_t  is array (natural range <>) of hdr_t;
  type beats_t is array (natural range <>) of beat_t;
  type ff_t    is array (0 to FD-1) of beat_t;
  type ffs_t   is array (natural range <>) of ff_t;
  type nat_arr is array (natural range <>) of natural;
  -- (Task 8) the small per-lane / per-buffer counters and indices: a bounded range instead of a
  -- 32-bit natural (lane, slot, chunk, beat-in-frame, FIFO counts); every value they hold is below
  -- SMX, and GHDL checks the bound in every bench.
  constant SMX : positive := 4 * (CHUNK_BEATS + TP_HDR_WORDS) + 64;
  type sm_arr is array (natural range <>) of natural range 0 to SMX;
  type u32_arr is array (natural range <>) of u32;
  type w32_arr is array (natural range <>) of w32;
  type bool_arr is array (natural range <>) of boolean;
  type slvs_t  is array (natural range <>) of std_logic_vector(NSLOT-1 downto 0);
  type hist8_t is array (0 to 7) of u32;
  type hists_t is array (natural range <>) of hist8_t;
  type txa_t   is array (0 to N_TX-1) of natural range 0 to TXD-1;
  type rxa_t   is array (0 to N_RX-1) of natural range 0 to RXD-1;

  -- TX buffer RAMs (one per lane and word, all written alike, each read by its own lane)
  signal txw_we : std_logic_vector(W-1 downto 0) := (others => '0');
  signal txw_a  : natural range 0 to TXD-1 := 0;
  signal txw_d  : beat_t := (others => '0');
  signal txa    : txa_t := (others => 0);                 -- lane l's next beat address
  type nb_t is array (0 to N_TX-1) of natural range 0 to NBUF * NCHUNK;
  signal lnb_s, lnc_s : nb_t := (others => 0);            -- ln_b / ln_c, one cycle behind
  signal txq_w  : w32_arr(0 to N_TX*W-1) := (others => (others => '0'));
  -- RX pool RAMs (one per lane) and the read port
  signal rxw_we : std_logic_vector(N_RX-1 downto 0) := (others => '0');
  signal rxw_a  : rxa_t := (others => 0);
  signal rxw_d  : beats_t(0 to N_RX-1) := (others => (others => '0'));
  signal rxq    : beats_t(0 to N_RX-1) := (others => (others => '0'));
  signal rda_l_s, rdl_d : natural range 0 to N_RX-1 := 0;
  signal rda_a_s : natural range 0 to RXD-1 := 0;
  signal rdw_s, rdb_w : natural range 0 to W-1 := 0;
  signal rd_q   : beat_t := (others => '0');

  -- registered outputs
  signal o_tdata : beats_t(0 to N_TX-1) := (others => (others => '0'));
  signal o_tvalid, o_tlast : std_logic_vector(N_TX-1 downto 0) := (others => '0');

  function peer_lane(i : natural) return natural is
  begin
    return to_integer(unsigned(LANE_MAP(4*i+3 downto 4*i)));
  end function;

  -- the exchange ordinal a key carries: 2*blk + slot (tp_key: block bits 8:2, slot bits 1:0)
  function ordk(k : unsigned(31 downto 0)) return natural is
  begin
    return 2 * to_integer(k(8 downto 2)) + to_integer(k(1 downto 0));
  end function;

  -- 8-bin log histogram; edges in microseconds
  type edges_t is array (0 to 6) of natural;
  -- 2026-12-10 (page version 4, docs/debugging/2026-12-10_tp-rx-reinit.md): sub-ms edges, so one
  -- run separates the RX re-init models (block-sync window ~0.78 ms, + the CB wait up to 1.02 ms,
  -- and the short-window levers' tens of us).  Was (1, 4, 16, 100, 1000, 10000, 100000) through
  -- version 3; no silicon fall was ever binned below 100 us.
  constant DN_EDGES : edges_t := (50, 250, 500, 750, 1000, 1800, 2600);  -- 50 us .. 2.6 ms
  constant EX_EDGES : edges_t := (1, 4, 16, 64, 256, 1024, 10000);      -- 1 us .. 10 ms
  function bin_of(cyc : u32; e : edges_t) return natural is
  begin
    for i in 0 to 6 loop
      if cyc < to_unsigned(e(i) * CYC_PER_US, 32) then return i; end if;
    end loop;
    return 7;
  end function;
begin
  gen_out : for l in 0 to N_TX-1 generate
    tx_tdata(WB*(l+1)-1 downto WB*l) <= o_tdata(l);
  end generate;
  tx_tvalid <= o_tvalid;  tx_tlast <= o_tlast;

  process(clk)
    -- global
    variable act : boolean := false;
    variable ep  : std_logic_vector(7 downto 0) := (others => '0');
    variable fat, pab, perr : boolean := false;
    variable wd_on : boolean := false;
    variable aok_d, prog_d : boolean := false;
    variable progress : boolean;
    -- TX message buffers
    variable tb_busy : bool_arr(0 to NBUF-1) := (others => false);
    variable tb_key  : u32_arr(0 to NBUF-1) := (others => (others => '0'));
    variable tb_n    : sm_arr(0 to NBUF-1) := (others => 0);
    variable tb_exp, tb_rcrc : w32_arr(0 to NBUF-1) := (others => (others => '0'));
    variable fbuf    : natural range 0 to NBUF-1 := 0;
    -- TX chunk state, index b*NCHUNK + c
    variable ck_ack, ck_pend, ck_infl, ck_sent : bool_arr(0 to NCK-1) := (others => false);
    variable ck_lane  : sm_arr(0 to NCK-1) := (others => 0);
    variable ck_avoid : sm_arr(0 to NCK-1) := (others => N_TX);
    variable ck_tmr   : u32_arr(0 to NCK-1) := (others => (others => '0'));
    variable ck_exp   : bool_arr(0 to NCK-1) := (others => false);
    variable sp, si   : bool_arr(0 to NCK-1);
    variable sav      : sm_arr(0 to NCK-1);
    variable dstart   : boolean;
    variable n_rto, n_fo : natural range 0 to NCK + 1;
    variable n_rto_d, n_fo_d : natural range 0 to NCK + 1 := 0;
    variable n_pro, n_tcu, n_hb : natural range 0 to 8 * (N_RX + N_TX) + 8;
    variable n_pro_d, n_tcu_d, n_hb_d : natural range 0 to 8 * (N_RX + N_TX) + 8 := 0;
    -- TX lanes
    variable ln_busy, ln_cur : bool_arr(0 to N_TX-1) := (others => false);
    variable ln_kind, ln_b, ln_c, ln_i, ln_nb : sm_arr(0 to N_TX-1) := (others => 0);
    variable ln_hdr  : hdrs_t(0 to N_TX-1) := (others => (others => (others => '0')));
    variable s1v     : bool_arr(0 to N_TX-1) := (others => false);
    variable s1k     : sm_arr(0 to N_TX-1) := (others => 0);
    variable s1d : beats_t(0 to N_TX-1) := (others => (others => '0'));
    variable ff      : ffs_t(0 to N_TX-1) := (others => (others => (others => '0')));
    variable fl      : sm_arr(0 to N_TX*FD-1) := (others => 0);
    variable f_cnt, f_rd, f_wr : sm_arr(0 to N_TX-1) := (others => 0);
    variable ln_crc  : w32_arr(0 to N_TX-1) := (others => LK_CRC_INIT);
    variable hb_tmr  : u32_arr(0 to N_TX-1) := (others => (others => '0'));
    variable hb_due, ab_due : bool_arr(0 to N_TX-1) := (others => false);
    variable txup_d, dn_d : std_logic_vector(N_TX-1 downto 0) := (others => '1');
    variable peer_rxup : std_logic_vector(TP_MAX_LANES-1 downto 0) := (others => '1');   -- 7 lanes (2026-12-04)
    variable lane_dn, frz : std_logic_vector(N_TX-1 downto 0);
    variable any_up : boolean;
    variable rx_any : std_logic;
    variable n_up : natural;
    variable ack_req : boolean := false;
    -- RX lanes
    variable rs, rbi, rland : sm_arr(0 to N_RX-1) := (others => 0);
    variable rwen    : bool_arr(0 to N_RX-1) := (others => false);
    variable rcrc_v  : w32_arr(0 to N_RX-1) := (others => LK_CRC_INIT);
    variable rhdr    : hdrs_t(0 to N_RX-1) := (others => (others => (others => '0')));
    variable cm_v    : bool_arr(0 to N_RX-1) := (others => false);   -- RX commit pending (Task 8)
    variable cm_h    : hdrs_t(0 to N_RX-1) := (others => (others => (others => '0')));
    variable rxup_d  : std_logic_vector(N_RX-1 downto 0) := (others => '1');
    variable dn_cnt  : u32_arr(0 to N_RX-1) := (others => (others => '0'));
    -- RXBK (header note): slot ownership, the lanes' free lists, the commit and release latches,
    -- the event register and the round-robin pointer
    variable bsl     : slvs_t(0 to NRXBUF*N_RX-1) := (others => (others => '0'));   -- (e, l) at e*N_RX+l
    variable lfree   : slvs_t(0 to N_RX-1) := (others => (others => '0'));
    variable dq_v    : bool_arr(0 to N_RX-1) := (others => false);
    variable dq_key  : u32_arr(0 to N_RX-1) := (others => (others => '0'));
    variable dq_cc, dq_nn : nat_arr(0 to N_RX-1) := (others => 0);
    variable dq_exp, dq_rcrc : w32_arr(0 to N_RX-1) := (others => (others => '0'));
    variable dq_land : sm_arr(0 to N_RX-1) := (others => 0);
    variable rel_v   : boolean := false;
    variable rel_key : u32 := (others => '0');
    variable ev_v, ev_rel : boolean := false;
    variable ev_l    : natural range 0 to N_RX-1 := 0;
    variable ev_key  : u32 := (others => '0');
    variable ev_cc, ev_nn : natural range 0 to 255 := 0;
    variable ev_exp, ev_rcrc : w32 := (others => '0');
    variable ev_land : natural range 0 to NSLOT := 0;
    variable rr      : natural range 0 to N_RX := 0;
    variable arb_go, rx_out : boolean;
    variable sv      : bool_arr(0 to N_RX);
    variable n_mtx   : natural range 0 to NBUF;
    -- RX message buffers
    variable rb_alloc : bool_arr(0 to NRXBUF-1) := (others => false);
    variable rb_key  : u32_arr(0 to NRXBUF-1) := (others => (others => '0'));
    variable rb_n    : sm_arr(0 to NRXBUF-1) := (others => 0);
    variable rb_bm   : w32_arr(0 to NRXBUF-1) := (others => (others => '0'));
    variable rb_full : bool_arr(0 to NRXBUF-1) := (others => false);   -- RXBK: rb_bm = all rb_n chunks
    variable rb_exp, rb_rcrc : w32_arr(0 to NRXBUF-1) := (others => (others => '0'));
    variable tbl_lane, tbl_slot : sm_arr(0 to NRXBUF*NCHUNK-1) := (others => 0);
    variable done_key : u32 := (others => '0');
    variable done_v  : boolean := false;
    -- watchdog, exchange timer
    variable wd, ex_t : u32 := (others => '0');
    variable ex_on : boolean := false;
    -- read pipeline
    variable rda_lane, rda_addr, rda_w : natural := 0;
    variable ta : natural;
    -- counters
    variable k_txf, k_txd, k_txr, k_txa, k_txfl : u32_arr(0 to N_TX-1) := (others => (others => '0'));
    variable k_rxf, k_rxc, k_rxm, k_rxd, k_rxs : u32_arr(0 to N_RX-1) := (others => (others => '0'));
    variable k_dnh : hists_t(0 to N_RX-1) := (others => (others => (others => '0')));
    variable k_rto, k_hb, k_fo, k_pro, k_tcu, k_mtx, k_mrx, k_exm : u32 := (others => '0');
    variable k_exh : hist8_t := (others => (others => '0'));
    -- LINK DIAG (header): last cycle's flags, the open outages' lengths, the counters; resend causes
    -- (0 none, 1 RTO, 2 failover, 3 re-up, 4 TX drop) per chunk and per lane's frame in progress
    variable dg_rx, dg_tx : boolean := false;
    variable dg_ed : std_logic_vector(N_TX-1 downto 0) := (others => '0');
    variable dg_rxon, dg_txon : boolean := false;
    variable dg_rxc, dg_txc : u32 := (others => '0');
    variable k_rxon, k_rxoc, k_rxom, k_txon, k_txoc, k_txom : u32 := (others => '0');
    variable k_dne : u32_arr(0 to N_TX-1) := (others => (others => '0'));
    type why_arr is array (natural range <>) of natural range 0 to 4;
    variable ck_why : why_arr(0 to NCK-1) := (others => 0);
    variable ln_why : why_arr(0 to N_TX-1) := (others => 0);
    variable n_rs   : nat_arr(1 to 4);
    variable k_rs   : u32_arr(1 to 4) := (others => (others => '0'));
    -- scratch
    variable bt : beat_t;
    variable d32 : w32;
    variable typ : std_logic_vector(7 downto 0);
    variable kk, ki : u32;
    variable cc, nn, bb, sl, ix, l2 : natural;
    variable found, all_ok, ok : boolean;
    variable ebm : w32;
    variable ord : nat_arr(0 to 1);
    variable bm_cmp : w32;
    -- the argmax pair: TX (ax_*) and RX (ar_*); the exchange ordinal check
    variable ax_busy, ax_pend, ax_infl : boolean := false;
    variable ax_tmr  : u32 := (others => '0');
    variable ax_lane : natural := 0;
    variable ax_avoid : natural := N_TX;
    variable ax_key  : u32 := (others => '0');
    variable ax_val, ax_idx : w32 := (others => '0');
    variable ax_exp  : std_logic_vector(15 downto 0) := (others => '0');
    variable ln_ax, s1a : bool_arr(0 to N_TX-1) := (others => false);
    variable ar_v    : boolean := false;
    variable ar_key  : u32 := (others => '0');
    variable ar_val, ar_idx : w32 := (others => '0');
    variable ar_exp  : std_logic_vector(15 downto 0) := (others => '0');
    variable tx_ex   : natural := 0;
    variable oerr    : boolean := false;
    variable k_oer, k_axt, k_axr : u32 := (others => '0');
    -- (RXBK run 2) the parallel ARGX receive: per lane valid, key, taken; per-cycle counts
    variable axv, axa : bool_arr(0 to N_RX-1);
    variable axk     : u32_arr(0 to N_RX-1);
    variable n_axr   : natural range 0 to N_RX;
    variable n_oer   : natural range 0 to N_RX + 2;

    -- the sender's exchange count against the ordinal a key carries
    procedure ord_step(k : u32) is
    begin
      if N_EXCH > 0 then
        if ordk(k) /= tx_ex then                                                  -- MUT:M13
          oerr := true; n_oer := n_oer + 1;
        end if;
        if ordk(k) >= N_EXCH then tx_ex := 0; else tx_ex := ordk(k) + 1; end if;
      end if;
    end procedure;

    -- the ACK field and frame header, from the current state
    procedure make_hdr(h : out hdr_t; t : std_logic_vector(7 downto 0); c, n : natural;
                       key : u32; ex, rc : w32) is
      variable w5 : w32 := (others => '0');
    begin
      h(0) := t & ep & std_logic_vector(to_unsigned(c, 8)) & std_logic_vector(to_unsigned(n, 8));
      h(1) := std_logic_vector(key);
      if done_v then h(2) := std_logic_vector(done_key); w5(22) := '1';
      else h(2) := (others => '0'); end if;
      h(3) := (others => '0'); h(4) := (others => '0');
      w5(31 downto 24) := TP_MAGIC8;
      for i in 0 to N_RX-1 loop w5(tp_upbit(i)) := rxup_d(i); end loop;
      for e in 0 to NRXBUF-1 loop
        if rb_alloc(e) then
          h(3 + e) := std_logic_vector(rb_key(e));
          w5(8*e + 7) := '1';
          w5(8*e + 5 downto 8*e) := rb_bm(e)(5 downto 0);
        end if;
      end loop;
      h(5) := w5; h(6) := ex; h(7) := rc;
    end procedure;

    -- apply a received ACK field to the TX buffers
    procedure apply_ack(h : hdr_t) is
      variable dk : u32;
      variable dv : boolean;
      variable bm : std_logic_vector(5 downto 0);
      variable allk : boolean;
      variable k : natural;
    begin
      dk := unsigned(h(2)); dv := h(5)(22) = '1';
      for b in 0 to NBUF-1 loop
        if tb_busy(b) then
          allk := dv and tb_key(b) <= dk;
          bm := (others => '0');
          for e in 0 to 1 loop
            if h(5)(8*e + 7) = '1' and unsigned(h(3 + e)) = tb_key(b) then
              bm := bm or h(5)(8*e + 5 downto 8*e);
            end if;
          end loop;
          for c in 0 to NCHUNK-1 loop
            k := b * NCHUNK + c;
            if c < tb_n(b) and not ck_ack(k) and (allk or bm(c) = '1') then
              ck_ack(k) := true; ck_pend(k) := false; progress := true;
            end if;
          end loop;
        end if;
      end loop;
      -- (RXBK) a buffer's completion (tb_busy, k_mtx) is evaluated once per cycle after every
      -- lane's ACK field, not per lane (the lanes' increments were a serial adder chain)
    end procedure;

    procedure rx_restart(l : natural) is
    begin
      rs(l) := 0; rbi(l) := 0; rcrc_v(l) := LK_CRC_INIT; rwen(l) := false;
    end procedure;
  begin
    if rising_edge(clk) then
      progress := false;
      txw_we <= (others => '0'); rxw_we <= (others => '0');
      if rst = '1' or run_start = '1' then
        act := run_start = '1' and rst = '0';
        ep := epoch; fat := false; pab := false; perr := false;
        tb_busy := (others => false); fbuf := 0;
        ck_ack := (others => true); ck_pend := (others => false); ck_infl := (others => false);
        ck_sent := (others => false); ck_avoid := (others => N_TX);
        ln_busy := (others => false); ln_cur := (others => false); s1v := (others => false);
        f_cnt := (others => 0); f_rd := (others => 0); f_wr := (others => 0);
        ln_crc := (others => LK_CRC_INIT); hb_tmr := (others => (others => '0'));
        hb_due := (others => false); ab_due := (others => false);
        peer_rxup := (others => '1'); ack_req := false; dn_d := (others => '0');
        -- (jccard_tp3h) every RX lane counts as up at a run's start, as at power-up: a lane down
        -- across START then counts its fall in the new run (at the first cycle) as well as its bin
        -- when it returns, so c_rx_falls = sum(c_rx_dnhist) + (lanes down now).  Before, rxup_d kept
        -- the previous run's last value and such a down was binned without a fall.
        rxup_d := (others => '1');
        for l in 0 to N_RX-1 loop rx_restart(l); end loop;
        cm_v := (others => false);
        rx_done <= '0'; rx_exp <= (others => '0'); rx_rcrc <= (others => '0');
        bsl := (others => (others => '0')); rb_full := (others => false);
        dq_v := (others => false); rel_v := false; ev_v := false; ev_rel := false; rr := 0;
        rb_alloc := (others => false); done_v := false; done_key := (others => '0');
        ax_busy := false; ax_pend := false; ax_infl := false; ax_tmr := (others => '0');
        ax_avoid := N_TX; ln_ax := (others => false); s1a := (others => false);
        ar_v := false; ar_key := (others => '0'); tx_ex := 0; oerr := false;
        k_oer := (others => '0'); k_axt := (others => '0'); k_axr := (others => '0');
        wd := (others => '0'); ex_on := false; ex_t := (others => '0'); aok_d := false; prog_d := false;
        n_rto_d := 0; n_fo_d := 0; n_pro_d := 0; n_tcu_d := 0; n_hb_d := 0;
        k_txf := (others => (others => '0')); k_txd := (others => (others => '0'));
        k_txr := (others => (others => '0')); k_txa := (others => (others => '0'));
        k_txfl := (others => (others => '0'));
        k_rxf := (others => (others => '0')); k_rxc := (others => (others => '0'));
        k_rxm := (others => (others => '0')); k_rxd := (others => (others => '0'));
        k_rxs := (others => (others => '0'));
        k_dnh := (others => (others => (others => '0')));
        k_rto := (others => '0'); k_hb := (others => '0'); k_fo := (others => '0');
        k_pro := (others => '0'); k_tcu := (others => '0'); k_mtx := (others => '0');
        k_mrx := (others => '0'); k_exm := (others => '0'); k_exh := (others => (others => '0'));
        dg_rx := false; dg_tx := false; dg_ed := (others => '0'); dg_rxon := false; dg_txon := false;
        dg_rxc := (others => '0'); dg_txc := (others => '0');
        k_rxon := (others => '0'); k_rxoc := (others => '0'); k_rxom := (others => '0');
        k_txon := (others => '0'); k_txoc := (others => '0'); k_txom := (others => '0');
        k_dne := (others => (others => '0')); k_rs := (others => (others => '0'));
        ck_why := (others => 0); ln_why := (others => 0);
        o_tvalid <= (others => '0');
        fatal_key <= (others => '0'); fatal_txbm <= (others => '0');
        fatal_rxbm <= (others => '0'); fatal_lanes <= (others => '0');
      else
        -- (Task 8) the die-wide event counters bumped from several sections and lanes in one cycle
        -- (k_pro, k_tcu, k_hb) are counted in small per-cycle counts and added once, at the end.
        n_pro := 0; n_tcu := 0; n_hb := 0; n_oer := 0;

        ------------------------------------------------------------------ read port, RX outstanding
        -- (RXBK) from the start-of-cycle buffer state, so no commit or release of this cycle feeds the
        -- read address or the watchdog.  A chunk's table entry is read one cycle after its commit at
        -- the earliest; the reader reads only after rx_done, which is later still.
        found := false; bb := 0;
        for e in 0 to NRXBUF-1 loop
          if rb_alloc(e) and rb_key(e) = (rx_key and KMASK) then found := true; bb := e; end if;
        end loop;
        ix := to_integer(rd_addr) / W; rda_w := to_integer(rd_addr) mod W;
        cc := (ix / PB) mod NCHUNK;
        rda_lane := tbl_lane(bb * NCHUNK + cc);
        rda_addr := tbl_slot(bb * NCHUNK + cc) * PB + ix mod PB;
        rx_out := false;
        for e in 0 to NRXBUF-1 loop
          if rb_alloc(e) and not rb_full(e) then rx_out := true; end if;
        end loop;
        -- SECTION ORDER (Task 8, 2026-12-05): lane state, chunk timers and the TX lanes run BEFORE the RX lanes,
        -- so everything the TX side reads from the RX side (ack_req, received ACKs in ck_ack /
        -- ck_pend, peer_rxup, commits) is the previous cycle's value: the RX parse -> commit -> ACK
        -- -> frame start -> txa chain was one 68-level cycle (routed WNS -11.088 ns at 200 MHz).
        -- TX intake also acts on the TX lanes one cycle later.
        ------------------------------------------------------------------ LINK DIAG counters
        -- (header) from last cycle's flags: every RX lane down, no usable TX lane, lane_dn edges
        if dg_rx then
          if not dg_rxon then
            dg_rxon := true; dg_rxc := (others => '0');
            if k_rxon /= x"FFFFFFFF" then k_rxon := k_rxon + 1; end if;                -- MUT:D1
          end if;
          if dg_rxc /= x"FFFFFFFF" then dg_rxc := dg_rxc + 1; end if;
          if k_rxoc /= x"FFFFFFFF" then k_rxoc := k_rxoc + 1; end if;                   -- MUT:D2
          if dg_rxc > k_rxom then k_rxom := dg_rxc; end if;                             -- MUT:D3
        else
          dg_rxon := false;
        end if;
        if dg_tx then
          if not dg_txon then
            dg_txon := true; dg_txc := (others => '0');
            if k_txon /= x"FFFFFFFF" then k_txon := k_txon + 1; end if;                -- MUT:D4
          end if;
          if dg_txc /= x"FFFFFFFF" then dg_txc := dg_txc + 1; end if;
          if k_txoc /= x"FFFFFFFF" then k_txoc := k_txoc + 1; end if;                   -- MUT:D5
          if dg_txc > k_txom then k_txom := dg_txc; end if;                             -- MUT:D6
        else
          dg_txon := false;
        end if;
        for l in 0 to N_TX-1 loop
          if dg_ed(l) = '1' and k_dne(l) /= x"FFFFFFFF" then k_dne(l) := k_dne(l) + 1; end if;
        end loop;

        ------------------------------------------------------------------ lane state
        any_up := false; n_up := 0; rx_any := '0';
        for l in 0 to N_RX-1 loop rx_any := rx_any or rx_up(l); end loop;
        for l in 0 to N_TX-1 loop
          lane_dn(l) := not tx_up(l) or not peer_rxup(l);
          frz(l) := lane_dn(l) or not rx_any;                                     -- MUT:M5
          if lane_dn(l) = '0' then any_up := true; end if;
          if lane_dn(l) = '0' then n_up := n_up + 1; end if;
        end loop;
        dg_rx := rx_any = '0'; dg_tx := not any_up;
        dg_ed := lane_dn and not dn_d;                                                  -- MUT:D7

        ------------------------------------------------------------------ chunk timers
        -- (Task 8) before the TX lanes, so the scheduler's ck_infl / ck_pend writes do not feed the
        -- timers in the same cycle; the RTO test is ck_exp, precomputed at the end of the previous
        -- cycle as ck_tmr + 1 >= t_rto (the same expiry cycle as incrementing then comparing); the
        -- RTO and failover counts are summed in small counters and added once.
        n_rto := 0; n_fo := 0;
        for b in 0 to NBUF-1 loop
          for c in 0 to NCHUNK-1 loop
            ix := b * NCHUNK + c;
            if tb_busy(b) and not ck_ack(ix) and not ck_pend(ix) and not ck_infl(ix) then
              l2 := ck_lane(ix);
              if lane_dn(l2) = '1' and any_up then                                -- MUT:M7
                ck_pend(ix) := true; ck_avoid(ix) := l2; n_fo := n_fo + 1;
                ck_why(ix) := 2;                                                          -- MUT:D9
              elsif lane_dn(l2) = '0' and dn_d(l2) = '1' then                     -- MUT:M10
                ck_pend(ix) := true;                              -- re-up: missing chunks go at once
                ck_why(ix) := 3;                                                          -- MUT:D10
              elsif frz(l2) = '0' then
                if ck_exp(ix) then
                  ck_pend(ix) := true; ck_avoid(ix) := l2; ck_tmr(ix) := (others => '0');
                  n_rto := n_rto + 1; ck_why(ix) := 1;                                    -- MUT:D8
                else
                  ck_tmr(ix) := ck_tmr(ix) + 1;
                end if;
              end if;
            end if;
          end loop;
        end loop;
        -- the ARGX chunk: the same timer, failover and re-up rules as a DATA chunk
        if ax_busy and not ax_pend and not ax_infl then
          l2 := ax_lane;
          if lane_dn(l2) = '1' and any_up then
            ax_pend := true; ax_avoid := l2; n_fo := n_fo + 1;
          elsif lane_dn(l2) = '0' and dn_d(l2) = '1' then
            ax_pend := true;
          elsif frz(l2) = '0' then
            ax_tmr := ax_tmr + 1;
            if ax_tmr >= t_rto then
              ax_pend := true; ax_avoid := l2; ax_tmr := (others => '0'); n_rto := n_rto + 1;
            end if;
          end if;
        end if;
        dn_d := lane_dn;
        k_rto := k_rto + n_rto_d; k_fo := k_fo + n_fo_d; n_rto_d := n_rto; n_fo_d := n_fo;

        ------------------------------------------------------------------ TX lanes
        -- (Task 8) at most ONE DATA frame starts per cycle, chosen from the chunk flags as they
        -- stand at the top of this section (sp / si / sav), so the four lanes' searches run in
        -- parallel instead of each reading the previous lane's writes.
        sp := ck_pend; si := ck_infl; sav := ck_avoid; dstart := false;
        n_rs := (others => 0);
        for l in 0 to N_TX-1 loop
          if txup_d(l) = '1' and tx_up(l) = '0' then k_txfl(l) := k_txfl(l) + 1; end if;
          txup_d(l) := tx_up(l);
          if tx_up(l) = '0' then
            -- Aurora accepts nothing: drop the frame in progress, its chunk goes again
            if ln_cur(l) then
              ix := ln_b(l) * NCHUNK + ln_c(l);
              ck_infl(ix) := false;
              if not ck_ack(ix) then ck_pend(ix) := true; ck_why(ix) := 4; end if;    -- MUT:D11
            end if;
            if ln_ax(l) then
              ax_infl := false;
              if ax_busy then ax_pend := true; end if;
            end if;
            ln_ax(l) := false; s1a(l) := false;
            ln_cur(l) := false; ln_busy(l) := false; s1v(l) := false;
            f_cnt(l) := 0; f_rd(l) := 0; f_wr(l) := 0; ln_crc(l) := LK_CRC_INIT;
            hb_tmr(l) := (others => '0');
          else
            -- pop
            if f_cnt(l) > 0 and tx_tready(l) = '1' then
              f_rd(l) := (f_rd(l) + 1) mod FD; f_cnt(l) := f_cnt(l) - 1;
            end if;
            -- push the beat issued last cycle
            if s1v(l) then
              if s1k(l) = 0 then bt := s1d(l);
              elsif s1k(l) = 1 then
                for j in 0 to W-1 loop bt(32*j+31 downto 32*j) := txq_w(l * W + j); end loop;
              else bt := (others => '0'); bt(31 downto 0) := lk_crc_final(ln_crc(l));
              end if;
              ff(l)(f_wr(l)) := bt;
              if s1k(l) = 2 then fl(l * FD + f_wr(l)) := 1; else fl(l * FD + f_wr(l)) := 0; end if;
              f_wr(l) := (f_wr(l) + 1) mod FD; f_cnt(l) := f_cnt(l) + 1;
              if s1k(l) /= 2 then
                ln_crc(l) := lk_crc_beat(ln_crc(l), bt, W);
              else
                ln_crc(l) := LK_CRC_INIT; k_txf(l) := k_txf(l) + 1;
                if s1a(l) then                                -- the ARGX frame ended
                  ax_infl := false; ax_tmr := (others => '0'); ax_lane := l;
                  k_axt := k_axt + 1; ln_ax(l) := false; s1a(l) := false;
                elsif ln_cur(l) then
                  ix := ln_b(l) * NCHUNK + ln_c(l);
                  ck_infl(ix) := false; ck_lane(ix) := l;
                  -- the chunk's RTO restarts at the end of this send (constant-index ck_tmr write, Task 8)
                  for k in 0 to NCK-1 loop if k = ix then ck_tmr(k) := (others => '0'); end if; end loop;   -- MUT:M15
                  if ck_sent(ix) then k_txr(l) := k_txr(l) + 1; else k_txd(l) := k_txd(l) + 1; end if;
                  if ck_sent(ix) and ln_why(l) /= 0 then n_rs(ln_why(l)) := n_rs(ln_why(l)) + 1; end if;
                  ck_sent(ix) := true;
                  ln_cur(l) := false;
                end if;
              end if;
              s1v(l) := false;
            end if;
            -- issue one beat
            if ln_busy(l) and f_cnt(l) <= FD - 1 then
              ix := ln_i(l);
              s1v(l) := true;
              if ix < HB then
                s1k(l) := 0;
                for j in 0 to W-1 loop s1d(l)(32*j+31 downto 32*j) := ln_hdr(l)(ix * W + j); end loop;
              elsif ix < ln_nb(l) - 1 then
                s1k(l) := 1;                     -- the beat is in txq_w next cycle (txa, below)
              else
                s1k(l) := 2; s1a(l) := ln_ax(l);
              end if;
              ln_i(l) := ix + 1;
              if ln_i(l) = ln_nb(l) then ln_busy(l) := false; end if;
            end if;
            -- start a frame
            if not ln_busy(l) and act then
              if ab_due(l) then
                make_hdr(ln_hdr(l), TP_T_ABORT, 0, 0, (others => '0'), (others => '0'), (others => '0'));
                ln_busy(l) := true; ln_kind(l) := 2; ln_i(l) := 0; ln_nb(l) := HB + 1;
                ab_due(l) := false; hb_tmr(l) := (others => '0');
              elsif (ack_req and (lane_dn(l) = '0' or not any_up)) or hb_due(l) then
                make_hdr(ln_hdr(l), TP_T_ACK, 0, 0, (others => '0'), (others => '0'), (others => '0'));
                if ar_v then ln_hdr(l)(5)(6) := '1'; ln_hdr(l)(6) := std_logic_vector(ar_key); end if; -- MUT:M11
                ln_busy(l) := true; ln_kind(l) := 1; ln_i(l) := 0; ln_nb(l) := HB + 1;
                if hb_due(l) and not ack_req then n_hb := n_hb + 1; end if;
                if lane_dn(l) = '0' or not any_up then ack_req := false; end if;
                hb_due(l) := false; hb_tmr(l) := (others => '0');
                k_txa(l) := k_txa(l) + 1;
              elsif not fat and not pab and lane_dn(l) = '0' and ax_busy and ax_pend
                    and not ax_infl and not ln_ax(l) and not (ax_avoid = l and n_up > 1) then
                -- the ARGX chunk goes before DATA: header only, the pair in w0[15:0], w1, w6, w7
                make_hdr(ln_hdr(l), TP_T_ARGX, to_integer(unsigned(ax_exp(15 downto 8))),
                         to_integer(unsigned(ax_exp(7 downto 0))), ax_key, ax_val, ax_idx);
                ln_busy(l) := true; ln_ax(l) := true; ln_kind(l) := 3; ln_i(l) := 0;
                ln_nb(l) := HB + 1;
                ax_pend := false; ax_infl := true; ax_avoid := N_TX; hb_tmr(l) := (others => '0');
              elsif not fat and not pab and lane_dn(l) = '0' and not ln_cur(l) and not dstart then
                -- oldest message first, lowest chunk first
                ord(0) := 0; ord(1) := 0;
                if NBUF = 2 then
                  if tb_busy(1) and (not tb_busy(0) or tb_key(1) < tb_key(0)) then
                    ord(0) := 1; ord(1) := 0;
                  else
                    ord(0) := 0; ord(1) := 1;
                  end if;
                end if;
                found := false;
                for oi in 0 to NBUF-1 loop
                  bb := ord(oi);
                  for c in 0 to NCHUNK-1 loop
                    ix := bb * NCHUNK + c;
                    if not found and tb_busy(bb) and sp(ix) and not si(ix)
                       and not (sav(ix) = l and n_up > 1) then
                      found := true; dstart := true;
                      make_hdr(ln_hdr(l), TP_T_DATA, c, tb_n(bb), tb_key(bb), tb_exp(bb), tb_rcrc(bb));
                      ln_busy(l) := true; ln_cur(l) := true; ln_kind(l) := 0; ln_i(l) := 0;
                      ln_nb(l) := HB + PB + 1; ln_b(l) := bb; ln_c(l) := c;
                      ck_pend(ix) := false; ck_infl(ix) := true; ck_avoid(ix) := N_TX;
                      ln_why(l) := ck_why(ix); ck_why(ix) := 0;      -- LINK DIAG: the send's cause
                      hb_tmr(l) := (others => '0');
                    end if;
                  end loop;
                end loop;
              end if;
            end if;
            -- heartbeat
            if act then
              hb_tmr(l) := hb_tmr(l) + 1;
              if hb_tmr(l) >= t_hb then
                hb_tmr(l) := (others => '0');
                if fat then ab_due(l) := true;
                else hb_due(l) := true;                                           -- MUT:M4
                end if;
              end if;
            end if;
          end if;
        end loop;

        for c in 1 to 4 loop k_rs(c) := k_rs(c) + n_rs(c); end loop;

        ------------------------------------------------------------------ release request
        -- (RXBK) rx_release latches the request with its key (rx_key); the bookkeeping unit below
        -- applies it.  A request while one is pending is refused (header note).  The exchange timer
        -- histogram is taken here, at the request, as before.
        if rx_release = '1' and act then
          if rel_v then
            n_pro := n_pro + 1; perr := true;
          else
            rel_v := true; rel_key := rx_key and KMASK;
          end if;
          if ex_on then
            ix := bin_of(ex_t, EX_EDGES); k_exh(ix) := k_exh(ix) + 1;
            if ex_t > k_exm then k_exm := ex_t; end if;
            ex_on := false;
          end if;
        end if;

        -- rx_done / rx_exp / rx_rcrc from the start-of-cycle buffer state, held low from the
        -- rx_release cycle until the release has been applied (rel_v, then ev in stage B).
        rx_done <= '0'; rx_exp <= (others => '0'); rx_rcrc <= (others => '0');
        for e in 0 to NRXBUF-1 loop
          if rb_alloc(e) and rb_full(e) and rb_key(e) = (rx_key and KMASK) and rx_release = '0'
             and not rel_v and not (ev_v and ev_rel) then
            rx_done <= '1'; rx_exp <= rb_exp(e); rx_rcrc <= rb_rcrc(e);
          end if;
        end loop;

        ------------------------------------------------------------------ RX lanes
        -- (Task 8) RX COMMIT: the actions of a good trailer latched last cycle (cm_*), before this
        -- cycle's beats are parsed, so the CRC / header checks and the commit are separate cycles.
        -- (RXBK run 2) the received ARGX frames of all lanes are decided in parallel, not lane after
        -- lane through ar_key (routed r1: every path under 1.2 ns of slack was that chain into k_oer /
        -- k_rxd).  Lane l's frame is taken iff its key is above the latched one (if any) and above
        -- every lower lane's ARGX key this cycle: the same frames the lane-ordered rule takes, since
        -- a key that was not taken is at or below the running maximum.  The highest taken lane's
        -- frame is the one latched (the lane-ordered rule's last write).
        for l in 0 to N_RX-1 loop
          axv(l) := cm_v(l) and cm_h(l)(0)(31 downto 24) = TP_T_ARGX;
          axk(l) := unsigned(cm_h(l)(1)) and KMASK;
        end loop;
        for l in 0 to N_RX-1 loop
          axa(l) := axv(l) and not (ar_v and axk(l) <= ar_key);
          for j in 0 to N_RX-1 loop
            if j < l and axv(j) and axk(l) <= axk(j) then axa(l) := false; end if;
          end loop;
        end loop;
        n_axr := 0;
        for l in 0 to N_RX-1 loop
          if axv(l) then
            if not axa(l) then
              k_rxd(l) := k_rxd(l) + 1;                  -- a duplicate (or older): re-ACK
            else
              if N_EXCH > 0 and ordk(axk(l)) /= N_EXCH then
                oerr := true; n_oer := n_oer + 1;
              end if;
              ar_v := true; ar_key := axk(l); ar_val := cm_h(l)(6); ar_idx := cm_h(l)(7);
              ar_exp := cm_h(l)(0)(15 downto 0);
              n_axr := n_axr + 1; progress := true;
            end if;
            ack_req := true;
          end if;
        end loop;
        k_axr := k_axr + n_axr;
        for l in 0 to N_RX-1 loop
          if cm_v(l) then
            cm_v(l) := false;
            typ := cm_h(l)(0)(31 downto 24);
            for i in 0 to N_TX-1 loop
              peer_rxup(i) := cm_h(l)(5)(tp_upbit(peer_lane(i)));
            end loop;
            apply_ack(cm_h(l));
            if typ = TP_T_ABORT then pab := true; end if;
            if typ = TP_T_ACK and cm_h(l)(5)(6) = '1' and ax_busy
               and (unsigned(cm_h(l)(6)) and KMASK) = ax_key then
              ax_busy := false; ax_pend := false; progress := true;     -- ARGX acknowledged
            end if;
            -- (an ARGX frame was decided above, all lanes at once)
            -- (RXBK) a DATA chunk's buffer commit is not here: the trailer latched it in dq (below)
            -- and the bookkeeping unit applies it; only its ACK field is applied here.
          end if;
        end loop;
        -- a TX buffer whose chunks are all acknowledged is free (once per cycle, after every lane)
        n_mtx := 0;
        for b in 0 to NBUF-1 loop
          if tb_busy(b) then
            all_ok := true;
            for c in 0 to NCHUNK-1 loop
              if not ck_ack(b * NCHUNK + c) then all_ok := false; end if;
            end loop;
            if all_ok then tb_busy(b) := false; n_mtx := n_mtx + 1; end if;
          end if;
        end loop;
        k_mtx := k_mtx + n_mtx;

        ------------------------------------------------------------------ RX bookkeeping unit (RXBK)
        -- the lanes' free lists, from the start-of-cycle slot sets and pending commits
        for l in 0 to N_RX-1 loop
          lfree(l) := (others => '1');
          for e in 0 to NRXBUF-1 loop
            lfree(l) := lfree(l) and not bsl(e * N_RX + l);
          end loop;
          for s in 0 to NSLOT-1 loop
            if (dq_v(l) and dq_land(l) = s) or (ev_v and not ev_rel and ev_l = l and ev_land = s) then
              lfree(l)(s) := '0';
            end if;
          end loop;
        end loop;

        -- stage B: apply last cycle's event
        if ev_v then
          ev_v := false;
          if ev_rel then
            found := false;
            for e in 0 to NRXBUF-1 loop
              if rb_alloc(e) and rb_full(e) and rb_key(e) = ev_key then
                found := true;
                for l in 0 to N_RX-1 loop bsl(e * N_RX + l) := (others => '0'); end loop;
                rb_alloc(e) := false; rb_full(e) := false;
                done_key := rb_key(e); done_v := true;
                k_mrx := k_mrx + 1;
              end if;
            end loop;
            if not found then n_pro := n_pro + 1; perr := true; end if;
          else
            kk := ev_key; cc := ev_cc; nn := ev_nn;
            if not (nn >= 1 and nn <= NCHUNK and cc < nn) then
              n_pro := n_pro + 1; perr := true;
            elsif done_v and kk <= done_key then                               -- MUT:M1a
              for l in 0 to N_RX-1 loop
                if l = ev_l then k_rxd(l) := k_rxd(l) + 1; end if;
              end loop;
              ack_req := true;                                                  -- MUT:M2a
            else
              found := false; bb := 0;
              for e in 0 to NRXBUF-1 loop
                if rb_alloc(e) and rb_key(e) = kk then found := true; bb := e; end if;
              end loop;
              if not found then
                for e in NRXBUF-1 downto 0 loop
                  if not rb_alloc(e) then found := true; bb := e; end if;
                end loop;
                if found then
                  rb_alloc(bb) := true; rb_key(bb) := kk; rb_n(bb) := nn;
                  rb_bm(bb) := (others => '0'); rb_full(bb) := false;
                  rb_exp(bb) := ev_exp; rb_rcrc(bb) := ev_rcrc;
                else
                  n_pro := n_pro + 1; perr := true;                     -- beyond k+1
                  for e in 0 to NRXBUF-1 loop                           -- R1 D3 invariant
                    if rb_full(e) then n_tcu := n_tcu + 1; end if;
                  end loop;
                end if;
              end if;
              if found then
                if rb_n(bb) /= nn then
                  n_pro := n_pro + 1; perr := true;
                elsif rb_bm(bb)(cc) = '1' then                                  -- MUT:M1b
                  for l in 0 to N_RX-1 loop
                    if l = ev_l then k_rxd(l) := k_rxd(l) + 1; end if;
                  end loop;
                  ack_req := true;                                              -- MUT:M2b
                elsif ev_land = NSLOT then
                  n_pro := n_pro + 1; perr := true;                     -- no landing slot
                else
                  tbl_lane(bb * NCHUNK + cc) := ev_l; tbl_slot(bb * NCHUNK + cc) := ev_land;
                  for e in 0 to NRXBUF-1 loop
                    for l in 0 to N_RX-1 loop
                      if e = bb and l = ev_l then bsl(e * N_RX + l)(ev_land) := '1'; end if;
                    end loop;
                  end loop;
                  rb_bm(bb)(cc) := '1';
                  all_ok := true;
                  for c in 0 to NCHUNK-1 loop
                    if c < rb_n(bb) and rb_bm(bb)(c) = '0' then all_ok := false; end if;
                  end loop;
                  rb_full(bb) := all_ok;
                  for l in 0 to N_RX-1 loop
                    if l = ev_l then k_rxm(l) := k_rxm(l) + 1; end if;
                  end loop;
                  progress := true; ack_req := true;
                end if;
              end if;
            end if;
          end if;
        end if;

        -- stage A: one waiting source into ev, round robin (lanes 0 .. N_RX-1, then the release)
        arb_go := true;                                                         -- MUT:M16
        for s in 0 to N_RX-1 loop sv(s) := dq_v(s); end loop;
        sv(N_RX) := rel_v;
        found := false; sl := 0;
        for s in 0 to N_RX loop
          if not found and s >= rr and sv(s) then found := true; sl := s; end if;
        end loop;
        for s in 0 to N_RX loop
          if not found and s < rr and sv(s) then found := true; sl := s; end if;
        end loop;
        if found and arb_go then
          ev_v := true;
          if sl = N_RX then
            ev_rel := true; ev_key := rel_key; rel_v := false; rr := 0;
          else
            ev_rel := false;
            for s in 0 to N_RX-1 loop
              if s = sl then
                ev_l := s; ev_key := dq_key(s); ev_cc := dq_cc(s); ev_nn := dq_nn(s);
                ev_exp := dq_exp(s); ev_rcrc := dq_rcrc(s); ev_land := dq_land(s);
                dq_v(s) := false;
              end if;
            end loop;
            rr := sl + 1;
          end if;
        end if;

        for l in 0 to N_RX-1 loop
          bt := rx_tdata(WB*(l+1)-1 downto WB*l);
          if rxup_d(l) = '1' and rx_up(l) = '0' then
            k_rxf(l) := k_rxf(l) + 1; dn_cnt(l) := (others => '0'); rx_restart(l);
            if act then ack_req := true; end if;            -- report the RX state at once
          elsif rx_up(l) = '0' then
            if dn_cnt(l) /= x"FFFFFFFF" then dn_cnt(l) := dn_cnt(l) + 1; end if;
          elsif rxup_d(l) = '0' then                        -- channel_up returned
            ix := bin_of(dn_cnt(l), DN_EDGES); k_dnh(l)(ix) := k_dnh(l)(ix) + 1;
            if act then ack_req := true; end if;
          end if;
          rxup_d(l) := rx_up(l);
          if rx_up(l) = '1' and rx_tvalid(l) = '1' and act then
            case rs(l) is
              when 0 =>                                     -- header beats
                for j in 0 to W-1 loop rhdr(l)(rbi(l) * W + j) := bt(32*j+31 downto 32*j); end loop;
                rcrc_v(l) := lk_crc_beat(rcrc_v(l), bt, W);
                if rx_tlast(l) = '1' then
                  k_rxc(l) := k_rxc(l) + 1; rx_restart(l);
                elsif rbi(l) = HB - 1 then
                  rbi(l) := 0;
                  if rhdr(l)(0)(31 downto 24) = TP_T_DATA then
                    rs(l) := 1;
                    cc := to_integer(unsigned(rhdr(l)(0)(15 downto 8)));
                    nn := to_integer(unsigned(rhdr(l)(0)(7 downto 0)));
                    rwen(l) := cc < nn and nn <= NCHUNK;
                    rland(l) := NSLOT;
                    for s in NSLOT-1 downto 0 loop                -- RXBK: the lane's free list
                      if lfree(l)(s) = '1' then rland(l) := s; end if;
                    end loop;
                    if rland(l) = NSLOT then rwen(l) := false; end if;
                  else
                    rs(l) := 2;
                  end if;
                else
                  rbi(l) := rbi(l) + 1;
                end if;
              when 1 =>                                     -- payload beats
                if rwen(l) then
                  rxw_we(l) <= '1'; rxw_a(l) <= rland(l) * PB + rbi(l); rxw_d(l) <= bt;
                end if;
                rcrc_v(l) := lk_crc_beat(rcrc_v(l), bt, W);
                if rx_tlast(l) = '1' then
                  k_rxc(l) := k_rxc(l) + 1; rx_restart(l);
                elsif rbi(l) = PB - 1 then
                  rs(l) := 2;
                else
                  rbi(l) := rbi(l) + 1;
                end if;
              when 2 =>                                     -- trailer
                if rx_tlast(l) = '0' then
                  k_rxc(l) := k_rxc(l) + 1; rs(l) := 3;
                elsif lk_crc_final(rcrc_v(l)) /= bt(31 downto 0)                 -- MUT:M8
                      or rhdr(l)(5)(31 downto 24) /= TP_MAGIC8 then
                  k_rxc(l) := k_rxc(l) + 1; rx_restart(l);
                elsif rhdr(l)(0)(23 downto 16) /= ep then                         -- MUT:M6
                  k_rxs(l) := k_rxs(l) + 1; rx_restart(l);
                else
                  -- (Task 8) the checks pass: latch the header; its ACK field is applied next cycle
                  cm_v(l) := true; cm_h(l) := rhdr(l);
                  -- (RXBK) a DATA chunk also goes to the bookkeeping unit's latch for this lane.  The
                  -- service bound (header note) keeps it empty here; a full latch is never silent.
                  if rhdr(l)(0)(31 downto 24) = TP_T_DATA then
                    assert not dq_v(l)
                      report "tp_link: RXBK commit latch overflow on RX lane " & integer'image(l)
                      severity failure;
                    if dq_v(l) then
                      n_pro := n_pro + 1; perr := true;
                    else
                      dq_v(l) := true; dq_key(l) := unsigned(rhdr(l)(1)) and KMASK;
                      dq_cc(l) := to_integer(unsigned(rhdr(l)(0)(15 downto 8)));
                      dq_nn(l) := to_integer(unsigned(rhdr(l)(0)(7 downto 0)));
                      dq_exp(l) := rhdr(l)(6); dq_rcrc(l) := rhdr(l)(7); dq_land(l) := rland(l);
                    end if;
                  end if;
                  rx_restart(l);
                end if;
              when others =>                                -- discard to tlast
                if rx_tlast(l) = '1' then rx_restart(l); end if;
            end case;
          end if;
        end loop;

        ------------------------------------------------------------------ TX intake
        -- one write per word RAM per cycle: a whole beat (fill_bwe) or one word (fill_we)
        if fill_bwe = '1' and act and to_integer(fill_baddr) < MSGB then
          txw_we <= (others => '1'); txw_a <= fbuf * MSGB + to_integer(fill_baddr); txw_d <= fill_beat;
        elsif fill_we = '1' and act and to_integer(fill_addr) < MSGB * W then
          txw_we(to_integer(fill_addr) mod W) <= '1';
          txw_a <= fbuf * MSGB + to_integer(fill_addr) / W;
          txw_d(32*(to_integer(fill_addr) mod W)+31 downto 32*(to_integer(fill_addr) mod W)) <= fill_data;
        end if;
        if msg_ready = '1' and act then
          nn := to_integer(msg_nchunk);
          if tb_busy(fbuf) or nn < 1 or nn > NCHUNK then
            n_pro := n_pro + 1; perr := true;
          else
            tb_busy(fbuf) := true; tb_key(fbuf) := msg_key and KMASK; tb_n(fbuf) := nn;
            tb_exp(fbuf) := msg_exp; tb_rcrc(fbuf) := msg_rcrc;
            for c in 0 to NCHUNK-1 loop
              ix := fbuf * NCHUNK + c;
              ck_ack(ix) := c >= nn; ck_pend(ix) := c < nn; ck_infl(ix) := false;
              ck_sent(ix) := false; ck_avoid(ix) := N_TX; ck_why(ix) := 0;
              -- ck_tmr is written only at constant indices (Task 8: the dynamic-index form
              -- kept Vivado 2023.2 in elaboration for > 60 min, see the header)
              for k in 0 to NCK-1 loop
                if k = ix then ck_tmr(k) := (others => '0'); end if;
              end loop;
            end loop;
            fbuf := (fbuf + 1) mod NBUF;
            if not ex_on then ex_on := true; ex_t := (others => '0'); end if;
            ord_step(msg_key and KMASK);
          end if;
        end if;
        if argx_send = '1' and act then
          if ax_busy then
            n_pro := n_pro + 1; perr := true;
          else
            ax_busy := true; ax_pend := true; ax_infl := false; ax_avoid := N_TX;
            ax_tmr := (others => '0'); ax_key := argx_key and KMASK;
            ax_val := argx_val; ax_idx := argx_idx; ax_exp := argx_exp;
            ord_step(argx_key and KMASK);
          end if;
        end if;
        if ex_on and ex_t /= x"FFFFFFFF" then ex_t := ex_t + 1; end if;
        k_oer := k_oer + n_oer;                           -- (RXBK run 2) ordinal errors, added once


        ------------------------------------------------------------------ watchdog
        all_ok := false;                                   -- anything outstanding?
        for b in 0 to NBUF-1 loop
          if tb_busy(b) then all_ok := true; end if;
        end loop;
        if ax_busy then all_ok := true; end if;
        if rx_out then all_ok := true; end if;            -- (RXBK) start-of-cycle RX state
        -- (Task 8) the watchdog acts on LAST cycle's "outstanding" and "progress" (aok_d, prog_d), so
        -- the RX commit logic does not feed wd / fat / fatal_* in the same cycle; fatal latches one
        -- cycle later than before.
        wd_on := act and not fat and aok_d;
        if wd_on then
          if prog_d then wd := (others => '0'); else wd := wd + 1; end if;
        end if;
        aok_d := all_ok; prog_d := progress;
        if act and not fat and ((wd_on and wd >= t_fatal) or force_fatal = '1') then
            fat := true; ab_due := (others => true);
            fatal_key <= (others => '0'); fatal_txbm <= (others => '0'); fatal_rxbm <= (others => '0');
            for b in NBUF-1 downto 0 loop
              if tb_busy(b) then
                fatal_key <= tb_key(b);
                for c in 0 to NCHUNK-1 loop
                  if ck_ack(b * NCHUNK + c) then fatal_txbm(c) <= '1'; else fatal_txbm(c) <= '0'; end if;
                end loop;
              end if;
            end loop;
            for e in 0 to NRXBUF-1 loop
              if rb_alloc(e) then fatal_rxbm <= rb_bm(e)(7 downto 0); end if;
            end loop;
            fatal_lanes <= (others => '0');
            fatal_lanes(N_TX-1 downto 0) <= tx_up;
            fatal_lanes(8+N_RX-1 downto 8) <= rx_up;
            fatal_lanes(16+N_TX-1 downto 16) <= not lane_dn;
        end if;
        if not wd_on then
          wd := (others => '0');
        end if;

        -- (Task 8) each per-cycle count is added one cycle later (the counters lag by one cycle)
        k_pro := k_pro + n_pro_d; k_tcu := k_tcu + n_tcu_d; k_hb := k_hb + n_hb_d;
        n_pro_d := n_pro; n_tcu_d := n_tcu; n_hb_d := n_hb;
      end if;

      -- next cycle's RTO test, on the final timer values of this cycle (Task 8, chunk timers)
      for k in 0 to NCK-1 loop
        ck_exp(k) := ck_tmr(k) + 1 >= t_rto;
      end loop;

      ------------------------------------------------------------------ outputs
      for l in 0 to N_TX-1 loop
        o_tdata(l) <= ff(l)(f_rd(l));
        if f_cnt(l) > 0 then o_tvalid(l) <= '1'; else o_tvalid(l) <= '0'; end if;
        if fl(l * FD + f_rd(l)) = 1 then o_tlast(l) <= '1'; else o_tlast(l) <= '0'; end if;
      end loop;
      -- registered read addresses for the RAM processes (computed at the top of the cycle from rd_addr
      -- and the start-of-cycle table, RXBK; the same two cycles from rd_addr to rd_data)
      rda_l_s <= rda_lane; rda_a_s <= rda_addr; rdw_s <= rda_w;
      for l in 0 to N_TX-1 loop
        ta := 0;
        -- ln_b / ln_c from the previous cycle (lnb_s / lnc_s): a frame's first RAM beat is issued
        -- HB >= 2 cycles after its start, so they are settled by then; this keeps the TX scheduler
        -- out of the address path (Task 8).
        if ln_i(l) >= HB then ta := (lnb_s(l) * NCHUNK + lnc_s(l)) * PB + ln_i(l) - HB; end if;
        if ta > TXD - 1 then ta := TXD - 1; end if;
        txa(l) <= ta;
        lnb_s(l) <= ln_b(l); lnc_s(l) <= ln_c(l);
      end loop;
      if act and not fat and not pab and not tb_busy(fbuf) then tx_free <= '1'; else tx_free <= '0'; end if;
      all_ok := true;
      for b in 0 to NBUF-1 loop
        if tb_busy(b) then all_ok := false; end if;
      end loop;
      if all_ok and not ax_busy then tx_idle <= '1'; else tx_idle <= '0'; end if;
      if ax_busy then argx_acked <= '0'; else argx_acked <= '1'; end if;
      if ar_v then argx_rx_valid <= '1'; else argx_rx_valid <= '0'; end if;
      argx_rx_key <= ar_key; argx_rx_val <= ar_val; argx_rx_idx <= ar_idx; argx_rx_exp <= ar_exp;
      if oerr then ord_err <= '1'; else ord_err <= '0'; end if;
      c_ord_err <= k_oer; c_argx_tx <= k_axt; c_argx_rx <= k_axr;
      if fat then fatal <= '1'; else fatal <= '0'; end if;
      if pab then peer_abort <= '1'; else peer_abort <= '0'; end if;
      if perr then proto_err <= '1'; else proto_err <= '0'; end if;
      for l in 0 to N_TX-1 loop
        c_tx_frames(l) <= k_txf(l); c_tx_data(l) <= k_txd(l); c_tx_resent(l) <= k_txr(l);
        c_tx_acks(l) <= k_txa(l); c_tx_falls(l) <= k_txfl(l);
      end loop;
      for l in 0 to N_RX-1 loop
        c_rx_falls(l) <= k_rxf(l); c_rx_crc(l) <= k_rxc(l); c_rx_commit(l) <= k_rxm(l);
        c_rx_dup(l) <= k_rxd(l); c_rx_stale(l) <= k_rxs(l);
        for i in 0 to 7 loop c_rx_dnhist(8*l + i) <= k_dnh(l)(i); end loop;
      end loop;
      c_rto <= k_rto; c_hb <= k_hb; c_failover <= k_fo; c_proto <= k_pro; c_third_cu <= k_tcu;
      c_msg_tx <= k_mtx; c_msg_rx <= k_mrx; c_ex_max <= k_exm;
      for i in 0 to 7 loop c_ex_hist(i) <= k_exh(i); end loop;
      c_rxdn_n <= k_rxon; c_rxdn_cyc <= k_rxoc; c_rxdn_max <= k_rxom;
      c_txdn_n <= k_txon; c_txdn_cyc <= k_txoc; c_txdn_max <= k_txom;
      for l in 0 to N_TX-1 loop c_tx_dnedge(l) <= k_dne(l); end loop;
      c_rs_rto <= k_rs(1); c_rs_fo <= k_rs(2); c_rs_reup <= k_rs(3); c_rs_drop <= k_rs(4);
    end if;
  end process;

  -- TX buffer RAMs: N_TX x W simple dual-port, read-first, registered output (block RAM).
  -- Lane l's read address txa(l) is its NEXT beat (ln_i at the end of a cycle); the issue in the
  -- following cycle uses exactly that ln_i (lane state is only changed at or after the issue), so
  -- txq_w holds the issued beat in the cycle after the issue, where the old ln_rq was used.
  gtxr : for l in 0 to N_TX-1 generate
    gtxw : for j in 0 to W-1 generate
      signal ram : txwram_t;
      attribute ram_style : string;
      attribute ram_style of ram : signal is "block";
    begin
      process(clk)
      begin
        if rising_edge(clk) then
          if txw_we(j) = '1' then ram(txw_a) <= txw_d(32*j+31 downto 32*j); end if;
          txq_w(l * W + j) <= ram(txa(l));
        end if;
      end process;
    end generate;
  end generate;

  -- RX pool RAMs: one per lane, simple dual-port, read-first, registered output.  All lanes read
  -- rda_a_s; the lane and word are selected after the RAM (rdl_d, rdb_w, one cycle behind the
  -- address), so rd_data / rd_beat appear two cycles after rd_addr as before.
  grxr : for l in 0 to N_RX-1 generate
    signal ram : rxram_t;
    attribute ram_style : string;
    attribute ram_style of ram : signal is "block";
  begin
    process(clk)
    begin
      if rising_edge(clk) then
        if rxw_we(l) = '1' then ram(rxw_a(l)) <= rxw_d(l); end if;
        rxq(l) <= ram(rda_a_s);
      end if;
    end process;
  end generate;
  process(clk)
  begin
    if rising_edge(clk) then
      rdl_d <= rda_l_s; rdb_w <= rdw_s;
    end if;
  end process;
  rd_q <= rxq(rdl_d);
      rd_data <= rd_q(32*rdb_w+31 downto 32*rdb_w);                               -- MUT:M9
      rd_beat <= rd_q;                                                            -- MUT:M12
end architecture;
