-- rtl/gdn_emit_chain.vhd
-- Subsystem B: the per-block emit chain, wired and sequenced.
--
-- WHAT THIS IS.  Ten B units are built and unit-verified and NONE of them are
-- connected.  docs/debugging/2026-08-26_gdn-emit-chain-integration.md records
-- why: three of the four seams need glue, and beyond the seams the chain needs
-- a SEQUENCER, because gdn_head_emit and rmsnorm_bf work one head at a time
-- while gdn_y_emit accumulates across all 24 before folding to a single y_exp.
-- This is that sequencer, with the units instantiated inside it.
--
--     gdn_recur_pipe                  (outside: one (o_acc, e_o) per column)
--            |
--     gdn_head_emit    site 12        fold a head to one grid, requantize
--            |  o_mant[DIM] + e_head
--     rmsnorm_bf       output norm    with the model's epsilon
--            |  o_mant[DIM] + o_exp
--            |                        gdn_silu   z gate, exponent PRESERVED
--            |                             |  z_buf[DIM]
--     gdn_y_emit       site 13        gated product, 24-head renorm to y_exp
--            |
--        y stream to ssm_out
--
-- THE THREE SEAMS, and what each needed:
--
--   1. head_emit -> rmsnorm_bf.  Already compatible: both carry the head as a
--      parallel DIM*16 bus.  Needs only a signed-to-integer exponent
--      conversion, which the v1.0-silicon integer ban explicitly excepts for
--      exponents.
--   2. rmsnorm_bf -> y_emit.  A parallel bus into a one-element-per-cycle
--      port.  SERIALIZED here, one element per cycle, honouring y_emit's
--      in_ready.
--   3. gdn_silu -> y_emit.  A SILU_LANES-wide stream into the same
--      one-element port.  Buffered into z_buf and read out one at a time,
--      rather than narrowing the gate: section 3.2 says the nonlinearities
--      dominate the sweep and silu must run near 1 element/cycle, so making
--      it scalar to suit the consumer would give that back.
--
-- The fourth item the integration note called "missing" turned out not to be:
-- y_emit's in_e is o_exp + z_exp, and z_exp is simply gdn_silu's own e_seg
-- input, because silu PRESERVES the exponent (section 2.1.2).  Nothing has to
-- be routed around the gate; the chain already holds it.
--
-- WHY THE COLUMN PATH IS CONCURRENT WITH THE HEAD FSM.  Columns for head h+1
-- arrive from gdn_recur_pipe while head h is still being normed and
-- serialized.  gdn_head_emit is double buffered precisely for this, so the
-- column path here is a straight pass-through with back-pressure and is NOT
-- part of the sequencing FSM.  Making it a state would reintroduce the stall
-- the double buffer exists to remove.
--
-- THE TIMING ARGUMENT, from measured per-unit numbers:
--
--   columns for one head arrive over   512 cycles  (128 columns, one per
--                                                   S_DIM/LANES = 4 cycles)
--   head_emit reduce                   268         (hidden by the next head)
--   rmsnorm_bf                         142
--   gdn_silu at LANES = 32               4 + latency
--   serialize DIM into y_emit          128
--
-- so the serial work after a head's columns land is 142 + 128 = 270 cycles
-- against 512 of arrival.  It fits, and it fits with margin, but note the
-- dependency: head_emit's RESULT register is single (only its column store is
-- double buffered), so head h's o_mant must be consumed before head h+1's
-- reduce completes.  That deadline is 512 + 268 = 780 cycles, against the 270
-- needed.  If gdn_recur_pipe ever gets faster than ~270 cycles per head this
-- becomes a real race and head_emit needs a double-buffered output register
-- too.  It is checked at run time below rather than left as a comment.
--
-- AT NB_ENG > 1 THAT RACE IS REAL, and RESULT_LATCH is the remedy (lever H, plan
-- 2026-11-23-b-lanes-nwide Task 8b).  Three lockstep engines at 1,024 cycles per head
-- finish their heads together, so the last-served engine's result waits through two
-- whole services and then its own gate and norm before the old rn_done ack; its column
-- store's other bank fills first and the next head's columns are refused (MEASURED,
-- sim/tb_gdn_emit_chain_nb3.vhd: engine 2 refused at cycle 2049, the third head period).
-- With RESULT_LATCH the chain copies the served engine's (o_mant, o_e_head) into ONE
-- register of its own at pickup and acks there, so the deadline becomes pickup, not
-- rn_done.  One DIM*16 register in the chain, not one per engine inside gdn_head_emit:
-- only one head is ever being normed, so one copy is enough, and it also takes the
-- NB_ENG-way result mux off rmsnorm_bf's combinational x_mant read.  NB_ENG = 1 does not
-- elaborate it and is cycle-identical to the chain before it.
-- The ACK at pickup is what clears the deadline; the LATCH is what keeps the norm's input
-- stable once the ack has released head_emit, and it is REQUIRED, not defensive.  MEASURED
-- (Task 8b): with the ack at pickup and no latch, a late-z elastic run overwrote the served
-- head_emit's o_mant at pickup+141..168, inside the norm.  At RMS_LANES 4 the values still
-- matched, because rmsnorm_bf's last x_mant read lands first; at RMS_LANES 1 they do not
-- (Task 8b review: 1850 of 3072 y wrong).  sim/tb_gdn_emit_chain_nb3_latch.vhd gates it.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;
use work.gdn_eng_pkg.all;

entity gdn_emit_chain is
  generic(
    HEADS      : positive := 24;   -- VALUE heads per card
    DIM        : positive := 128;  -- head_v_dim
    -- 16, NOT 32.  Measured OOC on xcvu33p 2026-08-27; 16 beats the original
    -- 32 on every axis at once, which is rare enough to state explicitly:
    --
    --   SILU_LANES   DSP    LUT   BRAM   Fmax MHz
    --            8    57  23861   11.5      295.8   <- misses B's 299.04
    --           16    73  33404   15.5      300.8   <- adopted
    --           32   105  52535   23.5      288.7   <- was here
    --           64   169  91154   39.5      266.8
    --
    -- The critical path at 32 was si_e_seg -> u_silu/xq_reg, i.e. the gate
    -- itself, so narrowing it BUYS frequency instead of costing it.  32 was
    -- the only setting that both missed the clock target and cost the most.
    --
    -- The sequencing cost is real but small: SI_BEATS goes 4 -> 8, and S_GATE
    -- is serial with the norm, so +4 cycles per head = 4 x 24 x 48 = 4,608
    -- cycles per token against a 589,824-cycle sweep, under 0.8%.
    --
    -- 8 lanes is cheaper still and was NOT taken: 295.8 MHz misses B's
    -- 299.04 MHz target, and a unit that does not close the clock is not a
    -- saving.
    --
    -- 2026-08-27: THAT REASONING IS WITHDRAWN AND 8 IS NOW THE DEFAULT.  Both
    -- halves of it were artefacts of measuring at Vivado's default 0.85 V.
    --
    -- The 299.04 MHz target was a 0.85 V-era number.  The card runs at
    -- 0.717 V, where Vivado reloads the die as -2LV, and the whole comparison
    -- has to be redone there.  Measured at 0.717 V, this unit reads
    -- 227.63487366264513 MHz at SILU_LANES = 8, 16 AND 32, with the IDENTICAL
    -- critical path at 4.354 ns -- because the binding path is no longer in
    -- the gate at all.  It is a DSP-to-DSP hop inside rmsnorm_bf's Q30 Newton
    -- rsqrt, which every norm unit in the project shares
    -- (docs/2026-08-27_verdicts-at-0.717V.md).  So silu width no longer
    -- touches the clock, and "narrowing it buys frequency" is no longer true
    -- either: at the real voltage it buys nothing and costs nothing.
    --
    -- That turns this from a timing question into a die-budget one, and the
    -- die is the scarce thing: B's aux row went +32 DSP when the silu
    -- double-count was settled, putting the design at 90.6% of 2,880 DSP.
    -- 16 -> 8 buys -16 DSP, -9,763 LUT, -1,005 FF and -4.0 BRAM.
    --
    -- What it costs is the per-head deadline, which no synthesis number can
    -- show.  MEASURED by bisection: 374 dropped / 375 passing, against
    -- 369/370 at 16 lanes.  So 5 cycles, leaving +137 cycles of margin at
    -- RECUR_LANES=32, 26.8% down from 27.8%.  Note 5 and not the 8 that
    -- doubling SI_BEATS predicts -- three of those eight do not reach the
    -- boundary, and this is the third time an arithmetic model of this
    -- deadline has over-predicted it.  Bisect it, do not infer it.
    --
    -- Still an OOC SYNTHESIS equality.  Two units measuring the same Fmax at
    -- synthesis need not stay equal through placement and routing; the
    -- per-lane replication in gdn_silu moved a post-route path by 2.3 ns that
    -- synthesis did not predict.  A post-route confirmation at 8 is owed.
    SILU_LANES : positive := 8;
    -- 4, and NOT the cheaper 2.  At SILU_LANES=16 both close the identical
    -- 300.75 MHz and RMS_LANES=2 saves 12 DSP (61 vs 73) for 247 more LUT, so
    -- an area/Fmax sweep alone picks 2.  It is wrong: a narrower norm takes
    -- longer, which pushes the chain's per-head service time past the column
    -- arrival period, and the columns are then DROPPED rather than delayed
    -- because gdn_recur_pipe cannot be stalled.  Measured in simulation at the
    -- real arrival rate of DIM/LANES = 4 cycles per column:
    --
    --   SILU=16 RMS=4  ->   0 refused columns
    --   SILU=16 RMS=2  ->  24 refused columns
    --   SILU=8  RMS=2  ->  64 refused columns
    --
    -- All three are bit-exact.  The defect is invisible to a value check and
    -- invisible to synthesis; only STRICT_PRODUCER catches it.
    RMS_LANES  : positive := 4;
    Q          : integer  := 12;
    EPS        : real     := 1.0e-6;
    -- Set TRUE when the column producer cannot be stalled.  gdn_recur_pipe is
    -- exactly that case: `o_res_valid` free-runs and the unit has no ready
    -- input, so a col_ready that falls under it LOSES a column rather than
    -- delaying one.  Measured 2026-08-27: at DIM/LANES = 4 cycles per column
    -- col_ready never falls, so this is free at LANES = 32; at LANES = 64 it
    -- fires, which is the point.  Simulation only -- an assertion synthesizes
    -- to nothing -- so it costs no area and is worth leaving on.
    STRICT_PRODUCER : boolean := false;
    -- LEVER H (plan 2026-11-23-b-lanes-nwide Task 8, spec 2.3): NB_ENG recurrence engines,
    -- each with its own gdn_head_emit, share ONE norm/gate/serialise chain, which serves
    -- their folded heads in the fixed order head_of(n) (rtl/gdn_eng_pkg.vhd) and writes
    -- y by head.  z must be offered in the same order.  1: today's chain.
    NB_ENG   : positive := 1;
    -- Idle cycles added to every head's service after its serialisation (Task 11's
    -- deadline bisection, ruling R35).  0 is the shipping configuration.
    EMIT_PAD : natural  := 0;
    -- Task 8b: at NB_ENG > 1, latch the served head's result at pickup and ack
    -- gdn_head_emit there (see the header's timing argument).  Ignored at NB_ENG = 1,
    -- which keeps the rn_done ack.  false at NB_ENG > 1 is the teeth control only.
    RESULT_LATCH : boolean := true
  );
  port(
    clk : in std_logic;
    rst : in std_logic;

    -- ---- per block -------------------------------------------------------
    -- ssm_norm, the per-layer output-norm weight, shared across all heads.
    w_mant : in std_logic_vector(DIM*16-1 downto 0);
    w_exp  : in integer;

    -- ---- column stream from gdn_recur_pipe -------------------------------
    col_valid : in  std_logic;
    col_acc   : in  signed(39 downto 0);
    col_e_o   : in  signed(7 downto 0);
    col_ready : out std_logic;
    -- engines 1..NB_ENG-1 (slot k is engine k+1), same contract as col_*
    colx_valid : in  std_logic_vector(eng_nx(NB_ENG)-1 downto 0) := (others => '0');
    colx_acc   : in  std_logic_vector(eng_nx(NB_ENG)*40-1 downto 0) := (others => '0');
    colx_e_o   : in  std_logic_vector(eng_nx(NB_ENG)*8-1 downto 0) := (others => '0');
    colx_ready : out std_logic_vector(eng_nx(NB_ENG)-1 downto 0);

    -- ---- z gate input, one head at a time --------------------------------
    -- Presented as a parallel bus with its exponent; latched when the head
    -- sequencing picks the head up.  z_exp is carried through unchanged and
    -- becomes half of y_emit's in_e.
    z_mant  : in  std_logic_vector(DIM*16-1 downto 0);
    z_exp   : in  signed(7 downto 0);
    z_valid : in  std_logic;
    z_ready : out std_logic;

    -- ---- block output ----------------------------------------------------
    y_valid : out std_logic;
    y_mant  : out signed(15 downto 0);
    y_last  : out std_logic;
    y_exp   : out signed(7 downto 0);
    done    : out std_logic;
    -- Either emit stage saturating.  Neither is fatal; both mean a head or the
    -- block lost its top end, and no policy exists yet for what to do about it,
    -- so it is surfaced rather than swallowed.
    y_sat   : out std_logic;
    -- Pulses for one cycle at the instant this block's `w_mant` is latched.
    -- The producer may change w any time after it and must have w stable
    -- before it.  Without this the producer has no safe instant at all: see
    -- the note at the top of the architecture.
    w_taken : out std_logic
  );
end entity;

architecture rtl of gdn_emit_chain is

  -- ---- head_emit ---------------------------------------------------------
  type mant_arr is array (0 to NB_ENG-1) of std_logic_vector(DIM*16-1 downto 0);
  signal he_ready_v, he_done_v, he_sat_v : std_logic_vector(NB_ENG-1 downto 0);
  signal he_ack_v  : std_logic_vector(NB_ENG-1 downto 0) := (others => '0');
  signal he_mant_v : mant_arr;
  signal he_e_v    : s8_arr(0 to NB_ENG-1);
  -- the engine whose head is being served, held from pickup to the end of S_SER
  signal eng_q     : integer range 0 to NB_ENG-1 := 0;
  signal he_done   : std_logic;
  signal he_mant   : std_logic_vector(DIM*16-1 downto 0);
  signal he_e_head : signed(7 downto 0);
  signal he_sat    : std_logic;
  signal he_ack    : std_logic := '0';
  signal ye_head   : integer range 0 to HEADS-1 := 0;
  signal padc      : integer range 0 to EMIT_PAD := 0;
  constant bad_nb_eng_not_divisor : natural := 0 - (HEADS mod NB_ENG);
  -- Task 8b: the result latch is in force (NB_ENG > 1 only)
  constant LATCH_RES : boolean := RESULT_LATCH and NB_ENG > 1;
  signal res_mant  : std_logic_vector(DIM*16-1 downto 0) := (others => '0');
  signal res_e     : signed(7 downto 0) := (others => '0');
  -- the served head's saturation, latched with it (review m1): set at pickup, cleared
  -- where the unlatched chain acked, so y_sat covers the head through its norm as at
  -- NB_ENG 1 rather than for the 2 cycles head_emit's sat_r survives an ack at pickup
  signal res_sat   : std_logic := '0';
  -- what rmsnorm_bf reads: the latch, or (NB_ENG = 1) head_emit's held register
  signal rn_x_mant : std_logic_vector(DIM*16-1 downto 0);
  signal rn_x_e    : signed(7 downto 0);

  -- ---- per-block weight latch --------------------------------------------
  -- WHY THIS REGISTER EXISTS.  rmsnorm_bf reads w combinationally, and it is
  -- read once per head for all HEADS heads of a block.  Blocks OVERLAP: the
  -- state machine leaves S_WAITBLK for S_IDLE immediately, so block b+1's head
  -- 0 reaches its norm roughly (DIM + 268) cycles after its columns start,
  -- which is thousands of cycles before block b's `done`.
  --
  -- The read window is in fact safe -- the chain is never in S_RMS for two
  -- blocks at once -- but the safe instant was not OBSERVABLE from outside.
  -- `done` is far too late, and nothing else marked the boundary, so any
  -- producer driving w from a block counter would silently corrupt the next
  -- block's norm. Latching costs DIM*16 = 2048 FF, 0.23% of the device, and
  -- replaces a timing contract with a handshake.
  signal w_held  : std_logic_vector(DIM*16-1 downto 0) := (others => '0');
  signal we_held : integer := 0;

  -- ---- rmsnorm_bf --------------------------------------------------------
  signal rn_start : std_logic := '0';
  signal rn_done  : std_logic;
  signal rn_mant  : std_logic_vector(DIM*16-1 downto 0);
  signal rn_exp   : integer;

  -- ---- silu --------------------------------------------------------------
  signal si_valid  : std_logic := '0';
  signal si_data   : std_logic_vector(SILU_LANES*16-1 downto 0) := (others => '0');
  signal si_e_seg  : signed(7 downto 0) := (others => '0');
  signal so_valid  : std_logic;
  signal so_data   : std_logic_vector(SILU_LANES*16-1 downto 0);

  -- ---- y_emit ------------------------------------------------------------
  signal ye_valid  : std_logic := '0';
  signal ye_ready  : std_logic;
  signal ye_hfirst : std_logic := '0';
  signal ye_o      : signed(15 downto 0) := (others => '0');
  signal ye_z      : signed(15 downto 0) := (others => '0');
  signal ye_e      : signed(7 downto 0)  := (others => '0');
  signal ye_sat    : std_logic;

  -- ---- z buffering and the head FSM --------------------------------------
  signal z_buf   : std_logic_vector(DIM*16-1 downto 0) := (others => '0');
  signal z_held  : std_logic_vector(DIM*16-1 downto 0) := (others => '0');
  signal z_e_held : signed(7 downto 0) := (others => '0');
  signal z_have  : std_logic := '0';          -- a head's z is latched

  constant SI_BEATS : integer := DIM / SILU_LANES;
  signal si_wr  : integer range 0 to SI_BEATS := 0;   -- feed counter
  signal si_rd  : integer range 0 to SI_BEATS := 0;   -- collect counter

  type state_t is (S_IDLE, S_GATE, S_RMS, S_SER, S_PAD, S_WAITBLK);
  signal state : state_t := S_IDLE;

  signal head  : integer range 0 to HEADS := 0;
  signal ser_j : integer range 0 to DIM := 0;
  signal ep_r  : signed(7 downto 0) := (others => '0');

  -- The deadline argued in the header, CHECKED rather than asserted in prose:
  -- head h's result register must be consumed before head h+1's reduce
  -- overwrites it.  This counts cycles from he_done to the end of
  -- serialization and fails loudly if it ever approaches the 780-cycle budget.
  constant CONSUME_BUDGET : integer := 780;
  signal consume_cyc : integer range 0 to 4095 := 0;
  signal consuming   : std_logic := '0';

begin

  -- the served engine's result, the only one rmsnorm and the gate read
  he_done   <= he_done_v(eng_q) when NB_ENG > 1 else he_done_v(0);
  he_mant   <= he_mant_v(eng_q);
  he_e_head <= he_e_v(eng_q);
  he_sat    <= res_sat when LATCH_RES else
               '0' when he_sat_v = (he_sat_v'range => '0') else '1';
  rn_x_mant <= res_mant when LATCH_RES else he_mant;
  rn_x_e    <= res_e    when LATCH_RES else he_e_head;
  col_ready <= he_ready_v(0);
  gxr : for k in 0 to NB_ENG-2 generate
    colx_ready(k) <= he_ready_v(k+1);
  end generate;
  gxz : if NB_ENG = 1 generate
    colx_ready <= (others => '1');
  end generate;

  -- The column back-pressure guard.  Holding valid while ready is low is
  -- perfectly legal for an elastic producer, which is why this is a generic
  -- and not an unconditional assertion: the testbench drives faster than the
  -- real producer on purpose, to find where the cliff is.
  strict_chk : process(clk)
  begin
    if rising_edge(clk) and rst = '0' and STRICT_PRODUCER then
      assert not (col_valid = '1' and col_ready = '0')
        report "gdn_emit_chain: a column was offered and refused while "
             & "STRICT_PRODUCER is set.  The producer cannot stall, so this "
             & "column is LOST, not delayed.  Either widen the arrival period "
             & "or put an elastic buffer in front of the chain."
        severity failure;
    end if;
  end process;
  z_ready   <= '1' when z_have = '0' else '0';
  y_sat     <= he_sat or ye_sat;

  -- one head emitter per engine (lever H); engine 0 on col_*, engine k+1 on slot k of colx_*
  geh : for e in 0 to NB_ENG-1 generate
    signal iv : std_logic;
    signal ia : signed(39 downto 0);
    signal ie : signed(7 downto 0);
  begin
    g0 : if e = 0 generate
      iv <= col_valid; ia <= col_acc; ie <= col_e_o;
    end generate;
    gx : if e > 0 generate
      iv <= colx_valid(e-1);
      ia <= signed(colx_acc(e*40-1 downto (e-1)*40));
      ie <= signed(colx_e_o(e*8-1 downto (e-1)*8));
    end generate;
    he_ack_v(e) <= he_ack when eng_q = e else '0';
    u_head : entity work.gdn_head_emit
      generic map ( DIM => DIM )
      port map ( clk => clk, rst => rst,
                 in_valid => iv, in_acc => ia, in_e_o => ie,
                 in_ready => he_ready_v(e), o_ack => he_ack_v(e),
                 done => he_done_v(e), o_mant => he_mant_v(e), o_e_head => he_e_v(e),
                 o_sat => he_sat_v(e) );
    strict_x : process(clk)
    begin
      if rising_edge(clk) and rst = '0' and STRICT_PRODUCER then
        assert not (iv = '1' and he_ready_v(e) = '0')
          report "gdn_emit_chain: engine " & integer'image(e) & " offered a column that was "
               & "refused while STRICT_PRODUCER is set: it is LOST (lever H deadline)"
          severity failure;
      end if;
    end process;
  end generate;

  u_rms : entity work.rmsnorm_bf
    generic map ( N => DIM, LANES => RMS_LANES, Q => Q, EPS => EPS )
    port map ( clk => clk, rst => rst, start => rn_start,
               -- Seam 1: the only conversion the chain needs.  The integer
               -- ban excepts exponents, so this is legal, not a workaround.
               x_mant => rn_x_mant, x_exp => to_integer(rn_x_e),
               w_mant => w_held,  w_exp => we_held,
               done => rn_done, o_mant => rn_mant, o_exp => rn_exp );

  u_silu : entity work.gdn_silu
    generic map ( LANES => SILU_LANES, ARG_Q => Q )
    port map ( clk => clk, rst => rst, e_seg => si_e_seg,
               s_valid => si_valid, s_data => si_data,
               o_valid => so_valid, o_data => so_data );

  u_y : entity work.gdn_y_emit
    generic map ( HEADS => HEADS, DIM => DIM, HEAD_ADDR => true )
    port map ( clk => clk, rst => rst,
               in_valid => ye_valid, in_ready => ye_ready,
               in_hfirst => ye_hfirst,
               in_o => ye_o, in_z => ye_z, in_e => ye_e, in_head => ye_head,
               o_valid => y_valid, o_mant => y_mant, o_last => y_last,
               y_exp => y_exp, done => done, o_sat => ye_sat );

  process(clk)
  begin
    if rising_edge(clk) then
      if rst = '1' then
        state <= S_IDLE; head <= 0; ser_j <= 0;
        rn_start <= '0'; si_valid <= '0'; ye_valid <= '0'; ye_hfirst <= '0';
        z_have <= '0'; si_wr <= 0; si_rd <= 0; w_taken <= '0';
        he_ack <= '0';
        eng_q <= 0;
        res_sat <= '0';
        consuming <= '0'; consume_cyc <= 0;
      else
        rn_start <= '0';
        he_ack   <= '0';
        w_taken  <= '0';

        -- THE GATE EXPONENT LEADS THE GATE BY AT LEAST TWO CYCLES, and it is
        -- assigned here rather than in S_GATE for that reason alone.
        --
        -- gdn_silu registers its shift control, so the control a beat uses is
        -- decoded from e_seg one cycle EARLIER.  The old form assigned
        -- si_e_seg on the same edge as the first si_valid, which gave zero
        -- lead: the first beat of every head would have been converted on the
        -- previous head's exponent.  Measured, not reasoned -- gdn_silu's
        -- lead assertion fires at 791.5 ns on the old form at HEADS=4.
        --
        -- Unconditional, and safe unconditionally: z_e_held cannot change
        -- while z_have is '1', z_have is a precondition for leaving S_IDLE,
        -- and it is not cleared until the end of S_SER, which is long after
        -- the last of this head's SI_BEATS beats has entered S0.  So the
        -- value is settled from before S_IDLE releases and the lead is the
        -- whole S_IDLE-to-S_GATE transition plus one, never fewer than two
        -- cycles.
        si_e_seg <= z_e_held;

        -- ---- latch a head's z whenever one is offered and we have none ----
        if z_valid = '1' and z_have = '0' then
          z_held   <= z_mant;
          z_e_held <= z_exp;
          z_have   <= '1';
        end if;

        -- ---- collect silu output into z_buf ------------------------------
        if so_valid = '1' and si_rd < SI_BEATS then
          z_buf((si_rd+1)*SILU_LANES*16-1 downto si_rd*SILU_LANES*16) <= so_data;
          si_rd <= si_rd + 1;
        end if;

        -- ---- the consume-deadline watchdog -------------------------------
        if consuming = '1' then
          consume_cyc <= consume_cyc + 1;
          assert consume_cyc < CONSUME_BUDGET
            report "gdn_emit_chain: head result not consumed within the "
                 & "budget before the next head's reduce can overwrite it; "
                 & "gdn_head_emit needs a double-buffered OUTPUT register"
            severity failure;
        end if;

        case state is

          when S_IDLE =>
            -- head_emit signals a folded head is ready in its result register.
            --
            -- `z_have` is part of the condition and must stay part of it.  An
            -- earlier version fired on he_done alone, which meant that if this
            -- head's z had not yet been latched, S_GATE gated with `z_held`
            -- still holding the PREVIOUS head's vector -- and since z_have is
            -- released at the end of every S_SER, the stream stayed off by one
            -- for the whole run.  Silent, numerically plausible, and invisible
            -- to a testbench whose z producer always runs ahead.
            --
            -- Waiting here is only safe BECAUSE gdn_head_emit now holds `done`
            -- until o_ack.  Against the old one-cycle pulse this same wait
            -- would have discarded the head instead of delaying it.  The two
            -- fixes compose; neither is correct alone.
            if he_done = '1' and z_have = '1' then
              -- the head this pickup serves: the fixed round robin (R20); eng_q already
              -- names its engine (set when the previous head finished)
              ye_head <= head_of(head, NB_ENG, HEADS);
              -- Task 8b: copy the result and release head_emit NOW.  rmsnorm_bf starts
              -- after S_GATE, so the copy is settled long before it is read; eng_q holds
              -- until S_SER ends, so the registered ack reaches this engine.
              if LATCH_RES then
                res_mant <= he_mant;
                res_e    <= he_e_head;
                res_sat  <= he_sat_v(eng_q);
                he_ack   <= '1';
              end if;
              consuming <= '1'; consume_cyc <= 0;
              si_wr <= 0; si_rd <= 0;
              -- Head 0 opens the block, so this is the one instant at which w
              -- belongs to the block about to be normalized.  head_emit needed
              -- DIM columns plus its reduce to get here, so the producer has
              -- had that long to present it.
              if head = 0 then
                w_held  <= w_mant;
                we_held <= w_exp;
                w_taken <= '1';
              end if;
              state <= S_GATE;
            end if;

          -- ---- feed z through the gate, SILU_LANES at a time --------------
          when S_GATE =>
            if si_wr < SI_BEATS then
              si_valid <= '1';
              si_data  <= z_held((si_wr+1)*SILU_LANES*16-1
                                 downto si_wr*SILU_LANES*16);
              si_wr <= si_wr + 1;
            else
              si_valid <= '0';
              -- Start the norm as soon as the gate is fed; they are
              -- independent and the norm is the long pole at 142 cycles
              -- against the gate's SI_BEATS plus latency.
              rn_start <= '1';
              state <= S_RMS;
            end if;

          when S_RMS =>
            if rn_done = '1' and si_rd = SI_BEATS then
              -- Release head_emit's result register HERE and not at pickup:
              -- rmsnorm_bf re-reads x_mant across all three of its passes, so
              -- he_mant has to stand until the norm is finished with it.
              if not LATCH_RES then
                he_ack <= '1';
              else
                res_sat <= '0';
              end if;
              ser_j <= 0;
              -- Seam 4: in_e is o_exp + z_exp.  z_exp is the gate's own e_seg,
              -- because silu preserves the exponent.
              ep_r  <= to_signed(rn_exp, 8) + z_e_held;
              state <= S_SER;
            end if;

          -- ---- seam 2 and 3: serialize into y_emit -----------------------
          when S_SER =>
            -- THE BUS SLOT, not the ready line, is what gates this loop.
            --
            -- ye_o is REGISTERED, so what the consumer sees this cycle was
            -- loaded last cycle.  The slot is free in exactly two situations:
            -- nothing has been offered yet (ye_valid = '0', the priming cycle
            -- on entry), or what was offered has just been taken
            -- (ye_ready = '1').  Loading in any other cycle overwrites an
            -- element that was never accepted.
            --
            -- The previous form advanced on `ye_ready = '1'` alone and so had
            -- TWO defects, both of which this shape closes:
            --
            --   B-1, the audit's finding.  On entry ye_valid is still '0', so
            --   the first advance is a phantom that exists only to absorb the
            --   registration delay.  Making it conditional on ye_ready meant
            --   that if the consumer was stalled at entry the phantom was
            --   skipped, and elem[0] was then presented and accepted TWICE --
            --   DIM+1 transfers for a head of DIM.  gdn_y_emit counts accepted
            --   elements to flip banks, so from that head on every element sat
            --   one address early and each following block drifted one further.
            --   A numeric artefact, not a wiring fault, which is why it
            --   survived.
            --
            --   The tail drop, which the audit did NOT name.  ser_j reaching
            --   DIM meant elem[DIM-1] had just been LOADED, not accepted.  The
            --   old else-branch dropped ye_valid unconditionally in that
            --   cycle, so a consumer stalled on exactly that edge lost the
            --   last element of the head.  The drain now also waits for the
            --   slot to free.
            if ye_valid = '0' or ye_ready = '1' then
              if ser_j < DIM then
                ye_valid  <= '1';
                if ser_j = 0 then ye_hfirst <= '1'; else ye_hfirst <= '0'; end if;
                ye_o <= signed(rn_mant((ser_j+1)*16-1 downto ser_j*16));
                ye_z <= signed(z_buf((ser_j+1)*16-1 downto ser_j*16));
                ye_e <= ep_r;
                ser_j <= ser_j + 1;
              else
                ye_valid  <= '0';
                ye_hfirst <= '0';
                consuming <= '0';
                padc      <= EMIT_PAD;
                z_have    <= '0';         -- release z for the next head
                if head = HEADS-1 then
                  head  <= 0;
                  eng_q <= 0;
                else
                  head  <= head + 1;
                  eng_q <= (head + 1) mod NB_ENG;
                end if;
                if EMIT_PAD > 0 then
                  state <= S_PAD;
                elsif head = HEADS-1 then
                  state <= S_WAITBLK;
                else
                  state <= S_IDLE;
                end if;
              end if;
            end if;

          -- EMIT_PAD idle cycles after each head (Task 11's deadline knob).  The two
          -- `end if;` that closed S_SER's branches now close these two ifs.
          when S_PAD =>
            if padc > 1 then
              padc <= padc - 1;
            else
              if head = 0 then
                state <= S_WAITBLK;
              else
                state <= S_IDLE;
              end if;
            end if;

          -- ---- the block's 24 heads are in; y_emit folds and streams ------
          when S_WAITBLK =>
            -- gdn_y_emit is itself double buffered, so the next block's heads
            -- may begin arriving before this one has finished streaming out.
            -- Returning to S_IDLE immediately is therefore correct, and the
            -- block boundary is visible to the consumer on y_last / done
            -- rather than here.
            state <= S_IDLE;

        end case;
      end if;
    end if;
  end process;

end architecture;
