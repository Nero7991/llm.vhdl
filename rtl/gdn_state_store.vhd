-- rtl/gdn_state_store.vhd -- one GDN layer resident, backed by HBM.
--
-- Composes the resident layer -- `gdn_state_mem` (mantissas, 32 URAM288 at the
-- 9B shape) and `gdn_exp_mem` (exponents, distributed RAM) -- with TWO
-- instances of the one mover `gdn_state_axi`, a sequencer that runs them in
-- turn, and the arbiters between them, so that whoever drives `gdn_block`
-- instantiates ONE thing and never sees the split.
--
-- WHY TWO MOVER INSTANCES AND ONE PAIR OF AXI MASTERS.  HBM master count is a
-- real constraint on this card, and the exponents are 4,096 bytes per layer
-- against the mantissas' 1,048,576 -- 0.39% of the traffic.  Spending a second
-- read and write master on that is the wrong trade when a mux costs a few
-- LUTs.  `gdn_state_axi` already carries `WORD_BITS` and `N_GRP` generics for
-- exactly this: at `WORD_BITS => 8, N_GRP => 1` it moves `VAL_HEADS x DIM`
-- bytes and derives its own beat and burst counts, and its
-- `bad_mant_bytes_vs_shape` refusal then checks that figure against the
-- manifest's `gdn_state_exp_bytes_per_layer`.
--
-- THE PHASES ARE SEQUENTIAL, NOT CONCURRENT, and that is the whole reason the
-- mux is safe.  `sel_e` is set by the sequencer and held for a whole phase;
-- the idle mover is in its own S_IDLE, drives no valid, and has its ready and
-- valid inputs forced low so it cannot see a handshake meant for the other.
-- Two movers sharing one master with no arbitration would interleave bursts
-- from different transfers onto one ID, and AXI3 permits a slave to return
-- those out of order.
--
-- WHY THE ARBITER LIVES HERE AND NOT IN THE CALLER.  It is a 2:1 mux with no
-- arithmetic in it, and that is a deliberate property: the DMA emits
-- `(head, col, grp)` rather than a flat index precisely so that all three
-- modules speak one shape and the mux cannot get the decomposition wrong.
-- An earlier draft of the DMA emitted a flat index; the arithmetic then had
-- to live in the mux, which is the one place nothing tests, and the bench
-- that caught it read back all zeros.  See
-- docs/debugging/2026-09-02_gdn-state-dma.md, defect D1.
--
-- THE OWNERSHIP RULE IS `busy`, AND IT IS NOT A SUGGESTION.  While either
-- mover is running it owns BOTH stores outright and `gdn_block`'s ports are
-- ignored.  The caller must not start the unit until `busy` is low; the
-- sim-only assertion below says so rather than trusting it.  A unit reading
-- its state mid-load reads a mixture of this layer and the previous one -- a
-- wrong number, not a hang.
--
-- THREE REGIONS, THREE PHASES, ONE PAIR OF MASTERS.  A GDN layer's state is
-- the recurrent MANTISSAS (1,048,576 B), the state EXPONENTS (4,096 B) and the
-- CONV TAP HISTORY (49,152 B) -- `(conv_kernel-1) x qkv_dim` 16-bit elements,
-- the previous KCONV-1 columns of the whole qkv stream that `gdn_conv`'s
-- causal kernel needs.  All three are inside `LAYER_STRIDE`, laid out in that
-- order, and all three are moved by an instance of the SAME `gdn_state_axi`
-- run in turn over the same masters.
--
-- WHAT THIS STILL DOES NOT COVER, stated because a reader would reasonably
-- assume otherwise: nothing here FEEDS the conv tap write port -- that data is
-- this token's qkv column from A, one group at a time -- and nothing pulses
-- `tok_adv`, which only something that knows where a token ends can do.  Both
-- are the job sequencer's, and until it exists this tier is complete and
-- unused.
--
-- A FOURTH REGION, A FOURTH PHASE, AND IT IS NOT STATE (2026-09-18, under
-- `CONST_EN`).  The layer's learned GDN CONSTANTS -- the conv weights
-- `[KCONV][QKVN]`, the dt bias and A `[VAL_HEADS]`, the ssm norm weight
-- `[DIM]` and their six exponents -- are 66,048 bytes per layer at 9B and do
-- not fit as a ROM beside the norm image (docs/2026-09-18_b-constants-path.md).
-- They live in a SEPARATE HBM region, `const_base + layer*CONST_STRIDE`, NOT
-- inside `LAYER_STRIDE`, because that arena is per-layer STATE the host may
-- snapshot and this is model data the host loads once with the weights.  A
-- fourth `gdn_state_axi` instance moves them after the conv taps, LOAD ONLY:
-- a save job has three phases as before and never writes the region.  The
-- weights land in `gdn_conv_w_mem` (KCONV slots, no rotation, `cw_w` shaped
-- as gdn_block's `cv_w`); the scalar block lands in a decoded register file
-- whose outputs are LEVELS, valid from `done` until the next load.
-- `CONST_EN = false` is the store as it was: no fourth phase, no fourth
-- mover, no memory, every new output a constant zero.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.gdn_eng_pkg.all;

entity gdn_state_store is
  generic(
    VAL_HEADS   : positive := 32;
    DIM         : positive := 128;
    RECUR_LANES : positive := 4;
    LAYERS      : positive := 24;
    -- The conv geometry.  KEY_HEADS is a generic and not derived because the
    -- q and k segments are KEY_HEADS wide while v is VAL_HEADS wide, and
    -- nothing else in this entity needed the distinction until the taps.
    KEY_HEADS   : positive := 16;         -- model_cfg_pkg lin_key_heads
    KCONV       : positive := 4;          -- model_cfg_pkg conv_kernel
    CONV_LANES  : positive := 4;          -- gdn_block CONV_LANES
    STYLE       : string   := "ultra";        -- gdn_state_mem: NOT "auto"
    EXP_STYLE   : string   := "distributed";  -- gdn_exp_mem: NOT block/ultra
    CONV_STYLE  : string   := "block";        -- gdn_conv_tap_mem: NOT distrib

    LAYER_STRIDE : positive := 1101824;   -- gdn_state_bytes_per_layer
    MANT_BYTES   : positive := 1048576;   -- gdn_state_mant_bytes_per_layer
    EXP_BYTES    : positive := 4096;      -- gdn_state_exp_bytes_per_layer
    CONV_BYTES   : positive := 49152;     -- gdn_state_conv_bytes_per_layer

    -- ---- the fourth, LOAD-ONLY phase: the layer's learned constants -----
    -- Defaults are the 9B figures from tools/hbm_map.py (`gdn_const_*`) and
    -- are still only defaults; the caller passes the manifest's.  With
    -- CONST_EN false none of the three is read.
    CONST_EN     : boolean  := false;     -- the fourth phase exists
    CONST_STRIDE : positive := 66048;     -- gdn_const_bytes_per_layer
    CONST_BYTES  : positive := 66048;     -- bytes moved per layer (= stride)

    AXI_DW : positive := 256;
    ADDR_W : positive := 33;
    MAXB   : positive := 16;
    MAXOUT : positive := 4;
    -- TRACK BMOVER 2026-09-20.  See rtl/gdn_state_axi.vhd.  PIPE goes to all
    -- four movers; WIDE to the mantissa mover and `gdn_state_mem` only, the
    -- other three memories having no beat-wide port.  Both default to the
    -- shipping behaviour.
    PIPE   : boolean := false;
    WIDE   : boolean := false;
    -- TRACK BNARROW 2026-09-20.  The same lever, one level down, for the
    -- THREE NARROW movers: the exponents, the conv taps and the constants.
    --
    -- ONE GENERIC FOR ALL THREE, AND THE ARGUMENT IS NOT BREVITY.  PIPE and
    -- WIDE above are two generics because they are two independent
    -- MECHANISMS with different area costs, and a caller can sensibly want
    -- one without the other (MEASURED: PIPE alone -139,779 cycles, WIDE alone
    -- -327,677, and PIPE on top of WIDE only -8,711).  NWIDE is ONE mechanism
    -- applied three times, to three movers that share one AXI master pair,
    -- run strictly in sequence inside one job, and are measured by one bench
    -- row against one oracle.  There is no configuration in which enabling it
    -- for the conv taps and not for the exponents answers a question anyone
    -- has; three generics would be three untested combinations for nothing.
    --
    -- It gates BOTH ends of each path -- the mover's `WIDE` and the memory's
    -- `WIDE` -- which is what makes the narrow mover ports and the beat-wide
    -- ports provably never live together.  Two memories state that mutual
    -- exclusion in their headers as a contract; this generic is the reason it
    -- holds.
    NWIDE  : boolean := false;
    -- LEVER H (plan 2026-11-23-b-lanes-nwide Task 10): gdn_block's head engines.  At
    -- NB_ENG > 1 the state and exponent memories are NB_ENG banks of G = VAL_HEADS/NB_ENG
    -- heads each, bank e holding heads e*G .. e*G+G-1 and serving engine e's ports.  1 is
    -- the single memory pair as it was, to the character.
    NB_ENG : positive := 1;
    -- plan 2026-11-23-b-lanes-nwide Task 14 (spec 2.4, R24, R25, R29).  When true, the four
    -- movers, the phase sequencer and the AXI 4:1 run on `aclk` (aclk_a, 450 MHz on the
    -- JC card); the memories and every gdn_block-facing port stay on `clk` (bclk).  The
    -- movers' beat-wide ports reach the memories through ONE rtl/gdn_bxfer.vhd (a 2-bit
    -- tag per word: 0 mantissas, 1 exponents, 2 conv taps, 3 constants).  Requires WIDE
    -- and NWIDE (no narrow mover port crosses).
    CLK_SPLIT : boolean := false;
    -- Simulation only: gdn_bxfer's REPORT_LVL (the load FIFO's fill per tag, as
    -- `BXFER_LVL` lines).  Set only by sim/tb_bmover_phases.vhd; inert unless CLK_SPLIT.
    XFER_REPORT : boolean := false
  );
  port(
    clk : in std_logic;
    rst : in std_logic;
    -- CLK_SPLIT only: the movers' clock (aclk_a).  `clk` is then bclk, and every port
    -- below except the AXI masters is on it; the AXI masters are on `aclk`.  `layer`,
    -- `state_base` and `const_base` are quasi-static (held from start to done, R26).  Since
    -- Task 20c they are summed and registered on `clk` (gsplit1's lbase_*), and only those
    -- registers are read on `aclk`, after the start has crossed.  Unused otherwise.
    aclk : in std_logic := '0';

    -- ---- the mover's job control ----------------------------------------
    -- ONE start covers EVERY phase.  `done` pulses once, after the last of
    -- them: the conv taps for a save, the constants for a load under
    -- CONST_EN.
    load_start : in  std_logic;
    save_start : in  std_logic;
    layer      : in  integer range 0 to LAYERS-1;
    state_base : in  std_logic_vector(ADDR_W-1 downto 0);
    busy       : out std_logic;
    done       : out std_logic;
    err        : out std_logic;

    -- ---- gdn_block's st_* ports, verbatim --------------------------------
    -- Honoured only while `busy` is low.  Shapes match rtl/gdn_block.vhd.
    st_ren   : in  std_logic;
    st_rhead : in  natural range 0 to VAL_HEADS-1;
    st_rcol  : in  natural range 0 to DIM-1;
    st_rgrp  : in  natural range 0 to DIM/RECUR_LANES-1;
    st_rdata : out std_logic_vector(RECUR_LANES*16-1 downto 0);
    st_wen   : in  std_logic;
    st_whead : in  natural range 0 to VAL_HEADS-1;
    st_wcol  : in  natural range 0 to DIM-1;
    st_wgrp  : in  natural range 0 to DIM/RECUR_LANES-1;
    st_wdata : in  std_logic_vector(RECUR_LANES*16-1 downto 0);

    -- ---- engines 1..NB_ENG-1 (lever H): the mirror of gdn_block's stx_*/sex_* ports.
    -- Slot k is engine k+1, heads GLOBAL ((k+1)*G + i), the same contracts as st_*/se_*
    -- (state data one cycle after the request, exponents combinational).  Unused at
    -- NB_ENG 1, where every input defaults to zeros and every output is driven zero.
    stx_ren   : in  std_logic_vector(eng_nx(NB_ENG)-1 downto 0) := (others => '0');
    stx_rhead : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    stx_rcol  : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    stx_rgrp  : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    stx_rdata : out std_logic_vector(eng_nx(NB_ENG)*RECUR_LANES*16-1 downto 0);
    stx_wen   : in  std_logic_vector(eng_nx(NB_ENG)-1 downto 0) := (others => '0');
    stx_whead : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    stx_wcol  : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    stx_wgrp  : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    stx_wdata : in  std_logic_vector(eng_nx(NB_ENG)*RECUR_LANES*16-1 downto 0)
              := (others => '0');
    sex_rhead : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    sex_rcol  : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    sex_rdata : out s8_arr(0 to eng_nx(NB_ENG)-1);
    sex_wen   : in  std_logic_vector(eng_nx(NB_ENG)-1 downto 0) := (others => '0');
    sex_whead : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    sex_wcol  : in  nat_arr(0 to eng_nx(NB_ENG)-1) := (others => 0);
    sex_wdata : in  s8_arr(0 to eng_nx(NB_ENG)-1) := (others => (others => '0'));

    -- ---- gdn_block's se_* ports, verbatim (rtl/gdn_block.vhd:318-324) ----
    -- `se_rdata` is COMBINATIONAL from `se_rhead`/`se_rcol`.  It has to be:
    -- gdn_block drives the address from the recurrence pipeline (:632-633)
    -- and consumes the byte on the same edge (:1203).
    se_rhead : in  natural range 0 to VAL_HEADS-1;
    se_rcol  : in  natural range 0 to DIM-1;
    se_rdata : out signed(7 downto 0);
    se_wen   : in  std_logic;
    se_whead : in  natural range 0 to VAL_HEADS-1;
    se_wcol  : in  natural range 0 to DIM-1;
    se_wdata : in  signed(7 downto 0);

    -- ---- gdn_block's cv_* tap source, and the write that refills it -------
    -- `cv_seg`/`cv_grp` are sampled on the rising edge and `cv_x` is valid in
    -- the following cycle, which is gdn_block's stated contract (:269-272).
    -- `cv_x` here is the KCONV-1 STORED taps only, oldest first; the CURRENT
    -- column is this token's qkv and the caller appends it.
    cv_seg   : in  integer range 0 to 2;
    cv_grp   : in  natural range 0 to (VAL_HEADS*DIM)/CONV_LANES-1;
    cv_x     : out std_logic_vector((KCONV-1)*CONV_LANES*16-1 downto 0);
    cvw_en   : in  std_logic;
    cvw_seg  : in  integer range 0 to 2;
    cvw_grp  : in  natural range 0 to (VAL_HEADS*DIM)/CONV_LANES-1;
    cvw_data : in  std_logic_vector(CONV_LANES*16-1 downto 0);
    -- ONE pulse per TOKEN, after every layer has read and written.  Not per
    -- layer: every GDN layer is visited once per token so all of them rotate
    -- in lockstep, which is why the rotation needs no per-layer state and
    -- therefore no HBM storage.  See rtl/gdn_conv_tap_mem.vhd.
    tok_adv  : in  std_logic;

    -- ---- the movers' yield (plan 2026-12-02-jc-n2-b-movers, addendum section 5) ----
    -- Passed to all four gdn_state_axi movers: no new AR (AW) is raised while high, an
    -- address already up is never withdrawn.  On `aclk` under CLK_SPLIT (the movers'
    -- clock), on `clk` otherwise.  Default '0': the store as it was.
    ar_hold  : in  std_logic := '0';
    aw_hold  : in  std_logic := '0';

    -- ---- the constants (CONST_EN only; zeros otherwise) -------------------
    -- Layer L's image is at `const_base + L*CONST_STRIDE`, L the SAME index
    -- `layer` carries.  Word `w` of the image is at byte `2w`:
    --   w <  KCONV*QKVN            conv weight, tap `w / QKVN`, channel
    --                               `w mod QKVN`, t = 0 OLDEST .. KCONV-1
    --                               NEWEST, channels in q | k | v order
    --   w >= KCONV*QKVN = SB       the scalar block, 256 words:
    --     SB + 0 .. SB + VAL_HEADS-1               dt bias, Q(dt_e)
    --     SB + VAL_HEADS .. SB + 2*VAL_HEADS-1     A, Q(a_e)
    --     SB + 2*VAL_HEADS .. SB + 2*VAL_HEADS+DIM-1   norm weight, Q(w_exp)
    --     SB + 2*VAL_HEADS + DIM + {0,1,2}        cw_exp for seg q, k, v
    --     SB + 2*VAL_HEADS + DIM + {3,4,5}        dt_e, a_e, w_exp
    --     the rest of the 256                     zero
    -- Every exponent is the LOW BYTE of its word, signed.
    const_base : in  std_logic_vector(ADDR_W-1 downto 0) := (others => '0');

    -- The conv WEIGHT face, addressed exactly like cv_seg/cv_grp and with
    -- the same timing: address sampled on the edge, data valid next cycle.
    -- Defaulted so a caller without the phase need not wire them.
    cw_seg  : in  integer range 0 to 2 := 0;
    cw_grp  : in  natural range 0 to (VAL_HEADS*DIM)/CONV_LANES-1 := 0;
    -- bit slice (t*CONV_LANES+ln)*16 +: 16 is tap t, lane ln, t=KCONV-1
    -- the NEWEST: gdn_block's `cv_w` order.
    cw_w    : out std_logic_vector(KCONV*CONV_LANES*16-1 downto 0);
    -- seg s at s*8 +: 8, signed
    cw_exp  : out std_logic_vector(3*8-1 downto 0);

    -- The scalar block.  LEVELS, valid from the `done` of a load until the
    -- next load replaces them.  Head h / column c at h*16 +: 16 / c*16 +: 16.
    sc_dt_m : out std_logic_vector(VAL_HEADS*16-1 downto 0);
    sc_a_m  : out std_logic_vector(VAL_HEADS*16-1 downto 0);
    sn_w    : out std_logic_vector(DIM*16-1 downto 0);
    sc_dt_e : out signed(7 downto 0);
    sc_a_e  : out signed(7 downto 0);
    sn_exp  : out signed(7 downto 0);

    -- ---- the AXI masters, ONE pair, shared by every phase -----------------
    r_arvalid : out std_logic;
    r_arready : in  std_logic;
    r_araddr  : out std_logic_vector(ADDR_W-1 downto 0);
    r_arlen   : out std_logic_vector(7 downto 0);
    r_arsize  : out std_logic_vector(2 downto 0);
    r_arburst : out std_logic_vector(1 downto 0);
    r_rvalid  : in  std_logic;
    r_rready  : out std_logic;
    r_rdata   : in  std_logic_vector(AXI_DW-1 downto 0);
    r_rlast   : in  std_logic;
    r_rresp   : in  std_logic_vector(1 downto 0);

    w_awvalid : out std_logic;
    w_awready : in  std_logic;
    w_awaddr  : out std_logic_vector(ADDR_W-1 downto 0);
    w_awlen   : out std_logic_vector(7 downto 0);
    w_awsize  : out std_logic_vector(2 downto 0);
    w_awburst : out std_logic_vector(1 downto 0);
    w_wvalid  : out std_logic;
    w_wready  : in  std_logic;
    w_wdata   : out std_logic_vector(AXI_DW-1 downto 0);
    w_wstrb   : out std_logic_vector(AXI_DW/8-1 downto 0);
    w_wlast   : out std_logic;
    w_bvalid  : in  std_logic;
    w_bready  : out std_logic;
    w_bresp   : in  std_logic_vector(1 downto 0)
  );
end entity;

architecture rtl of gdn_state_store is
  constant NBR   : positive := DIM / RECUR_LANES;
  constant WBITS : positive := RECUR_LANES * 16;
  constant BPB   : positive := AXI_DW / 8;
  constant EXPN  : positive := VAL_HEADS * DIM;
  constant KEY_CH : positive := KEY_HEADS * DIM;      -- the q and k segments
  constant VAL_CH : positive := VAL_HEADS * DIM;      -- the v segment
  constant QKVN   : positive := 2*KEY_CH + VAL_CH;    -- llama_map_pkg qkv_dim
  constant CONV_WORDS : positive := (KCONV-1) * QKVN; -- 16-bit words per layer

  -- ---- REFUSALS THAT RUN DURING ELABORATION ----------------------------
  -- Out-of-range `natural`s, not asserts: Vivado ignores
  -- `assert ... severity failure` in synthesis.  The NAME is the diagnostic.
  --
  -- The two movers each check their own byte count against the geometry they
  -- were given, and each checks its own count against LAYER_STRIDE -- but
  -- NEITHER can see the other, so nothing below this line would notice the
  -- mantissa and exponent regions OVERLAPPING inside one layer.  That is
  -- precisely the shape of the collision this arena has already had once
  -- between two allocators that could not see each other, and the symptom was
  -- a wrong token.  This is the only place both figures are visible at once,
  -- so this is where the check belongs.
  constant bad_exp_bytes_vs_shape : natural := EXP_BYTES - EXPN;
  constant bad_stride_below_mant_plus_exp : natural
         := LAYER_STRIDE - (MANT_BYTES + EXP_BYTES);
  -- The exponent region starts at `state_base + MANT_BYTES`, so MANT_BYTES
  -- must itself be a whole number of beats or every exponent transfer starts
  -- mid-beat.  The mantissa mover's own `bad_mant_bytes_vs_shape` makes this
  -- true at the shipping shape, but it is true there as a CONSEQUENCE of the
  -- mantissa geometry, and a check that holds by consequence is not a check.
  constant bad_mant_bytes_not_beat_aligned : natural
         := 0 - (MANT_BYTES mod BPB);
  -- THE SAME ARGUMENT, ONE REGION FURTHER ALONG, AND IT NEEDED SAYING AGAIN.
  -- The rule above stops at two regions.  With THREE, a stride that fits the
  -- mantissas and the exponents can still put the conv taps on top of the next
  -- layer, and neither of those two checks nor any of the three movers' own
  -- can see it -- each mover knows only its own byte count and the stride.
  constant bad_stride_below_all_three : natural
         := LAYER_STRIDE - (MANT_BYTES + EXP_BYTES + CONV_BYTES);
  -- The conv region starts at `state_base + MANT_BYTES + EXP_BYTES`, so that
  -- sum must be beat-aligned for the same reason MANT_BYTES alone must be.
  constant bad_conv_base_not_beat_aligned : natural
         := 0 - ((MANT_BYTES + EXP_BYTES) mod BPB);
  -- The arena figure must match the SHAPE, two bytes per 16-bit element.
  constant bad_conv_bytes_vs_shape : natural := CONV_BYTES - 2*CONV_WORDS;

  -- ---- TRACK BNARROW: the three narrow movers' beat geometry -----------
  -- Words per AXI beat at each of the two narrow word widths, and the beat
  -- counts that follow.  All three counts are CEILINGS so that they stay
  -- `positive` at a bench shape below one beat; the memories refuse a
  -- remainder when NWIDE is on, so the ceiling is exact wherever it matters.
  constant WPB_E : positive := AXI_DW / 8;     -- exponent words per beat
  constant WPB_C : positive := AXI_DW / 16;    -- conv/const words per beat
  constant EXP_BEATS  : positive := (EXPN + WPB_E - 1) / WPB_E;
  constant CONV_BEATS : positive := (CONV_WORDS + WPB_C - 1) / WPB_C;

  -- ---- the constants image geometry ----------------------------------
  constant CW_WORDS    : positive := KCONV * QKVN;    -- conv weight words
  constant SB_WORDS    : positive := 256;             -- the scalar block
  constant CONST_WORDS : positive := CW_WORDS + SB_WORDS;
  -- Offsets WITHIN the scalar block, in words.
  constant SB_DT  : natural := 0;
  constant SB_A   : natural := VAL_HEADS;
  constant SB_NW  : natural := 2*VAL_HEADS;
  constant SB_EXP : natural := 2*VAL_HEADS + DIM;
  constant SB_END : natural := SB_EXP + 6;
  -- TRACK BNARROW.  The const region's beats, and the beat at which the
  -- weights stop and the scalar block starts.
  constant CONST_BEATS : positive := (CONST_WORDS + WPB_C - 1) / WPB_C;
  constant CW_BEATS    : positive := (CW_WORDS + WPB_C - 1) / WPB_C;

  -- THE CONST REFUSALS ARE GATED ON `CONST_EN`, and they have to be: the
  -- generics default to the 9B figures, and a caller at the sim shape with
  -- the phase OFF would otherwise be refused for a region it never moves.
  -- Two-sided where the contract is an equality, because a one-sided check
  -- lets a too-large arena figure through (the HREG_W lesson).
  function only_if(en : boolean; v : integer) return integer is
  begin
    if en then return v; else return 0; end if;
  end function;
  constant bad_const_bytes_below_shape : natural
         := only_if(CONST_EN, CONST_BYTES - 2*CONST_WORDS);
  constant bad_const_bytes_above_shape : natural
         := only_if(CONST_EN, 2*CONST_WORDS - CONST_BYTES);
  -- 129 bursts of 512 B at 9B; the packer keeps every shape a multiple.
  constant bad_const_bytes_not_512_aligned : natural
         := only_if(CONST_EN, 0 - (CONST_BYTES mod 512));
  constant bad_const_stride_below_bytes : natural
         := only_if(CONST_EN, CONST_STRIDE - CONST_BYTES);
  -- The scalar block must hold both vectors, the norm weight and the six
  -- exponents inside its 256 words.
  constant bad_scalar_block_overflows : natural
         := only_if(CONST_EN, SB_WORDS - SB_END);

  -- TRACK BNARROW.  A beat-wide const load splits by BEAT rather than by
  -- word, so the weight region must end ON a beat boundary and the scalar
  -- block must be a whole number of beats.  Neither is implied by anything
  -- above: CW_WORDS is KCONV*QKVN and SB_WORDS is a bare 256, and if either
  -- had a remainder one beat would carry both kinds of word and the split
  -- below would put half of it in the wrong place -- silently, because both
  -- destinations accept any bit pattern.
  constant bad_cw_words_not_beat_aligned : natural
         := only_if(CONST_EN and NWIDE, 0 - (CW_WORDS mod WPB_C));
  constant bad_sb_words_not_beat_aligned : natural
         := only_if(CONST_EN and NWIDE, 0 - (SB_WORDS mod WPB_C));

  -- ---- CLK_SPLIT (plan 2026-11-23-b-lanes-nwide Task 14) ------------------------
  -- The mantissa memory's beat-wide port is one gdn_bxfer WORD (two AXI beats) under the
  -- split, so the store side at bclk = aclk_a/2 takes the mover's full rate: 225 x 512 =
  -- 450 x 256.  The exponent, conv-tap and constant memories keep their AXI_DW ports
  -- and take a word in two cycles.  MW_DW is AXI_DW otherwise, so nothing moves.
  constant MW_DW : positive := AXI_DW * (1 + boolean'pos(CLK_SPLIT));
  constant MANT_BEATS : positive := (VAL_HEADS*DIM*NBR) / (AXI_DW/WBITS);  -- mover beats
  -- The split crosses only beat-wide mover ports (the narrow ones would be a crossing per
  -- word, and nothing gives them one).  -1 fails elaboration.
  constant bad_split_needs_wide_movers : natural
         := boolean'pos(not CLK_SPLIT or (WIDE and NWIDE)) - 1;
  -- Tag 0 is moved as whole words only (no half word into the 512-bit port).
  constant bad_split_mant_beats_odd : natural
         := only_if(CLK_SPLIT, 0 - (MANT_BEATS mod 2));

  signal bsy : std_logic;

  -- ---- the resident stores' ports, after arbitration ------------------
  signal m_we, m_re : std_logic;
  signal m_wh, m_rh : natural range 0 to VAL_HEADS-1;
  signal m_wc, m_rc : natural range 0 to DIM-1;
  signal m_wg, m_rg : natural range 0 to NBR-1;
  signal m_wd, m_rd : std_logic_vector(WBITS-1 downto 0);

  -- ---- the MANTISSA mover ---------------------------------------------
  signal a_load, a_save, a_busy, a_done, a_err : std_logic := '0';
  signal a_we, a_re : std_logic;
  signal a_wh, a_rh : natural range 0 to VAL_HEADS-1;
  signal a_wc, a_rc : natural range 0 to DIM-1;
  signal a_wg, a_rg : natural range 0 to NBR-1;
  signal a_wd       : std_logic_vector(WBITS-1 downto 0);
  -- the beat-wide port between the mantissa mover and the memory (WIDE)
  signal a_wwe, a_wre : std_logic;
  signal a_wwb, a_wrb : natural range 0 to (VAL_HEADS*DIM*NBR)/(AXI_DW/WBITS)-1;
  -- MW_DW: one gdn_bxfer word under CLK_SPLIT, one AXI beat otherwise.  `a_wwb`/`a_wrb`
  -- then index that port's words (the range below is the beat count, which covers both).
  signal a_wwd, a_wrd : std_logic_vector(MW_DW-1 downto 0);

  signal a_arvalid, a_arready, a_rvalid, a_rready : std_logic;
  signal a_araddr : std_logic_vector(ADDR_W-1 downto 0);
  signal a_arlen  : std_logic_vector(7 downto 0);
  signal a_arsize : std_logic_vector(2 downto 0);
  signal a_arburst: std_logic_vector(1 downto 0);
  signal a_awvalid, a_awready, a_wvalid, a_wready, a_wlast : std_logic;
  signal a_bvalid, a_bready : std_logic;
  signal a_awaddr : std_logic_vector(ADDR_W-1 downto 0);
  signal a_awlen  : std_logic_vector(7 downto 0);
  signal a_awsize : std_logic_vector(2 downto 0);
  signal a_awburst: std_logic_vector(1 downto 0);
  signal a_wdata  : std_logic_vector(AXI_DW-1 downto 0);
  signal a_wstrb  : std_logic_vector(AXI_DW/8-1 downto 0);

  -- ---- the EXPONENT mover ----------------------------------------------
  -- Same entity, `WORD_BITS => 8, N_GRP => 1`.  Its `m_*_grp` port is then
  -- `0 to 0` and carries no information, which is why it is left open: the
  -- flat byte index is `head*DIM + col` and that is exactly what
  -- gdn_exp_mem's mover port takes.
  signal e_load, e_save, e_busy, e_done, e_err : std_logic := '0';
  signal e_we, e_re : std_logic;
  signal e_wh, e_rh : natural range 0 to VAL_HEADS-1;
  signal e_wc, e_rc : natural range 0 to DIM-1;
  signal e_wd, e_rd : std_logic_vector(7 downto 0);

  signal e_arvalid, e_arready, e_rvalid, e_rready : std_logic;
  signal e_araddr : std_logic_vector(ADDR_W-1 downto 0);
  signal e_arlen  : std_logic_vector(7 downto 0);
  signal e_arsize : std_logic_vector(2 downto 0);
  signal e_arburst: std_logic_vector(1 downto 0);
  signal e_awvalid, e_awready, e_wvalid, e_wready, e_wlast : std_logic;
  signal e_bvalid, e_bready : std_logic;
  signal e_awaddr : std_logic_vector(ADDR_W-1 downto 0);
  signal e_awlen  : std_logic_vector(7 downto 0);
  signal e_awsize : std_logic_vector(2 downto 0);
  signal e_awburst: std_logic_vector(1 downto 0);
  signal e_wdata  : std_logic_vector(AXI_DW-1 downto 0);
  signal e_wstrb  : std_logic_vector(AXI_DW/8-1 downto 0);

  -- Expressions are legal as port-map actuals in VHDL-2008, but every
  -- instance port in this repository is a plain signal and Vivado's 2008
  -- coverage is not something to discover at synthesis time on a Friday.
  -- These four exist only so the port map stays a list of names.
  signal e_r_addr, e_w_addr : natural range 0 to EXPN-1;
  signal e_rd_s, e_wd_s     : signed(7 downto 0);
  signal e_unit_wen         : std_logic;

  -- TRACK BNARROW: the beat-wide port between the exponent mover and
  -- gdn_exp_mem.  Idle unless NWIDE.
  signal e_wwe, e_wre : std_logic;
  signal e_wwb, e_wrb : natural range 0 to EXP_BEATS-1;
  signal e_wwd, e_wrd : std_logic_vector(AXI_DW-1 downto 0);

  -- ---- the CONV TAP mover ----------------------------------------------
  -- Same entity again, at `VAL_HEADS => 1, DIM => CONV_WORDS, N_GRP => 1,
  -- WORD_BITS => 16`.
  --
  -- **THOSE GENERICS ARE CHOSEN SO THERE IS NO ARITHMETIC IN THE MUX.**
  -- `gdn_state_axi` emits `flat = (head*DIM + col)*N_GRP + grp`; with
  -- VAL_HEADS 1 and N_GRP 1 the head and the group are both always 0 and
  -- **`col` IS the flat word address**, which is exactly what
  -- `gdn_conv_tap_mem`'s mover port takes.  It wires straight across: no
  -- multiply, no add, nothing for an integration error to hide in.  That is
  -- defect D1 of docs/debugging/2026-09-02_gdn-state-dma.md applied rather
  -- than restated -- pick the decomposition so the caller never inverts it.
  signal c_load, c_save, c_busy, c_done, c_err : std_logic := '0';
  signal c_we, c_re : std_logic;
  signal c_wa, c_ra : natural range 0 to CONV_WORDS-1;
  signal c_wd, c_rd : std_logic_vector(15 downto 0);

  -- TRACK BNARROW: the beat-wide port between the conv tap mover and
  -- gdn_conv_tap_mem.  Idle unless NWIDE.
  signal c_wwe, c_wre : std_logic;
  signal c_wwb, c_wrb : natural range 0 to CONV_BEATS-1;
  signal c_wwd, c_wrd : std_logic_vector(AXI_DW-1 downto 0);

  signal c_arvalid, c_arready, c_rvalid, c_rready : std_logic;
  signal c_araddr : std_logic_vector(ADDR_W-1 downto 0);
  signal c_arlen  : std_logic_vector(7 downto 0);
  signal c_arsize : std_logic_vector(2 downto 0);
  signal c_arburst: std_logic_vector(1 downto 0);
  signal c_awvalid, c_awready, c_wvalid, c_wready, c_wlast : std_logic;
  signal c_bvalid, c_bready : std_logic;
  signal c_awaddr : std_logic_vector(ADDR_W-1 downto 0);
  signal c_awlen  : std_logic_vector(7 downto 0);
  signal c_awsize : std_logic_vector(2 downto 0);
  signal c_awburst: std_logic_vector(1 downto 0);
  signal c_wdata  : std_logic_vector(AXI_DW-1 downto 0);
  signal c_wstrb  : std_logic_vector(AXI_DW/8-1 downto 0);

  signal cv_unit_wen : std_logic;

  -- ---- the CONSTANTS mover (CONST_EN) ----------------------------------
  -- Same entity a fourth time, at `VAL_HEADS => 1, DIM => CONST_WORDS,
  -- N_GRP => 1, WORD_BITS => 16`, so again `col` IS the flat word address.
  -- LOAD ONLY: `k_save` is a constant '0' and the read-side port is tied off.
  -- Every signal here is DRIVEN in both arms of the `gconst` generate below,
  -- so with CONST_EN false the 4:1's "11" leg and the new outputs are
  -- constant zeros rather than undriven.
  signal k_load, k_busy, k_done, k_err : std_logic := '0';
  signal k_we : std_logic := '0';
  signal k_wa : natural range 0 to CONST_WORDS-1 := 0;
  signal k_wd : std_logic_vector(15 downto 0) := (others => '0');

  -- TRACK BNARROW: the beat-wide write from the const mover.  Split by BEAT
  -- into the weight memory and the scalar block below; idle unless NWIDE.
  signal k_wwe : std_logic := '0';
  signal k_wwb : natural range 0 to CONST_BEATS-1 := 0;
  signal k_wwd : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');

  signal k_arvalid, k_arready, k_rvalid, k_rready : std_logic := '0';
  signal k_araddr : std_logic_vector(ADDR_W-1 downto 0) := (others => '0');
  signal k_arlen  : std_logic_vector(7 downto 0) := (others => '0');
  signal k_arsize : std_logic_vector(2 downto 0) := (others => '0');
  signal k_arburst: std_logic_vector(1 downto 0) := (others => '0');
  signal k_awvalid, k_awready, k_wvalid, k_wready, k_wlast : std_logic := '0';
  signal k_bvalid, k_bready : std_logic := '0';
  signal k_awaddr : std_logic_vector(ADDR_W-1 downto 0) := (others => '0');
  signal k_awlen  : std_logic_vector(7 downto 0) := (others => '0');
  signal k_awsize : std_logic_vector(2 downto 0) := (others => '0');
  signal k_awburst: std_logic_vector(1 downto 0) := (others => '0');
  signal k_wdata  : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');
  signal k_wstrb  : std_logic_vector(AXI_DW/8-1 downto 0) := (others => '0');

  -- ---- the sequencer ---------------------------------------------------
  type q_t is (Q_IDLE, Q_MANT, Q_EXP, Q_CONV, Q_CONST, Q_DONE);
  signal q       : q_t := Q_IDLE;
  signal is_save : std_logic := '0';
  signal done_q  : std_logic := '0';
  -- WHICH MOVER OWNS THE MASTERS.  "00" mantissas, "01" exponents, "10" conv
  -- taps, "11" the constants (CONST_EN only; never reached otherwise).  Held
  -- for a whole phase.
  signal sel     : std_logic_vector(1 downto 0) := "00";

  -- The three regions of THIS layer, in order.  The movers add
  -- `layer * LAYER_STRIDE` themselves, so the only thing added here is the
  -- within-layer offset, and both are constants.
  signal exp_base  : std_logic_vector(ADDR_W-1 downto 0);
  signal conv_base : std_logic_vector(ADDR_W-1 downto 0);

  -- ---- LEVER H: the banks (plan 2026-11-23-b-lanes-nwide Task 10) -----------
  -- Heads are the OUTERMOST term of both flat indices (state (h*DIM+c)*NBR+g,
  -- exponents h*DIM+c), so bank e's G heads are one contiguous run of the mover's
  -- beats: [e*ST_BPB, (e+1)*ST_BPB) and [e*EX_BPB, (e+1)*EX_BPB).  The movers walk
  -- the whole layer as before and never see the banking.
  constant G_ENG : positive := VAL_HEADS / NB_ENG;
  constant bad_engines_need_wide_movers : natural
         := 0 - boolean'pos(NB_ENG > 1 and not (WIDE and NWIDE));
  constant ST_BPB : positive := G_ENG*DIM*NBR / (MW_DW/WBITS);    -- state beats per bank
  constant EX_BPB : positive := G_ENG*DIM / WPB_E;                -- exponent beats per bank
  -- The two divisions above must be exact, or a bank boundary falls inside a beat and
  -- part of that beat lands in the wrong bank, silently.  Gated on NB_ENG > 1 so a
  -- single-memory bench shape is not refused for a banking it never performs.
  constant bad_nb_eng_not_divisor : natural := 0 - (VAL_HEADS mod NB_ENG);
  constant bad_state_bank_not_beat_aligned : natural
         := only_if(NB_ENG > 1, 0 - ((G_ENG*DIM*NBR) mod (MW_DW/WBITS)));
  constant bad_exp_bank_not_beat_aligned : natural
         := only_if(NB_ENG > 1, 0 - ((G_ENG*DIM) mod WPB_E));

  -- x - base when x lies in [base, base+n), else 0.  A bank's ports are a bank's
  -- range, and an idle port (an engine's default zeros, a beat in another bank)
  -- must not present a value outside it.  The enable is decided separately.
  function loc(x, base, n : natural) return natural is
  begin
    if x >= base and x < base + n then return x - base; else return 0; end if;
  end function;
  function inb(x, base, n : natural) return std_logic is
  begin
    if x >= base and x < base + n then return '1'; else return '0'; end if;
  end function;
  -- The bank a beat lives in, by comparisons rather than a divider.
  function bank_of(x, n : natural) return natural is
    variable b : natural := 0;
  begin
    for e in 1 to NB_ENG-1 loop
      if x >= e*n then b := e; end if;
    end loop;
    return b;
  end function;
begin
  busy <= bsy;
  -- bsy, done and err are driven in gsplit0 / gsplit1 below.

  exp_base  <= std_logic_vector(unsigned(state_base)
                              + to_unsigned(MANT_BYTES, ADDR_W));
  conv_base <= std_logic_vector(unsigned(state_base)
                              + to_unsigned(MANT_BYTES + EXP_BYTES, ADDR_W));

  -- ================= CLK_SPLIT false: the movers on `clk` =======================
  -- Today's sequencer and four mover instances, MOVED here with their text unchanged
  -- (indentation included), so the unsplit store is the store as it was.
  gsplit0 : if not CLK_SPLIT generate
  begin
  bsy  <= '0' when q = Q_IDLE else '1';
  done <= done_q;
  err  <= a_err or e_err or c_err or k_err;

  -- ================= the sequencer ======================================
  -- ONE start in, THREE transfers (FOUR for a load under CONST_EN), ONE done
  -- out.  `sel` is set on the edge a phase reports done and held for the
  -- whole of the next one; a mover has fully retired by the time it reports
  -- done (it does not leave S_SDRAIN until its last BRESP is in) so there is
  -- no residual traffic to steal.
  seq : process(clk) is
  begin
    if rising_edge(clk) then
      done_q <= '0';
      a_load <= '0'; a_save <= '0';
      e_load <= '0'; e_save <= '0';
      c_load <= '0'; c_save <= '0';
      k_load <= '0';

      if rst = '1' then
        q <= Q_IDLE; sel <= "00"; is_save <= '0';
      else
        case q is
          when Q_IDLE =>
            if load_start = '1' or save_start = '1' then
              is_save <= save_start;
              a_load  <= load_start;
              a_save  <= save_start;
              sel     <= "00";
              q       <= Q_MANT;
            end if;

          when Q_MANT =>
            if a_done = '1' then
              e_load <= not is_save;
              e_save <= is_save;
              sel    <= "01";
              q      <= Q_EXP;
            end if;

          when Q_EXP =>
            if e_done = '1' then
              c_load <= not is_save;
              c_save <= is_save;
              sel    <= "10";
              q      <= Q_CONV;
            end if;

          when Q_CONV =>
            if c_done = '1' then
              -- THE FOURTH PHASE IS A LOAD'S ONLY.  A save has nothing to
              -- write back: the constants are the model's, not the token's.
              if CONST_EN and is_save = '0' then
                k_load <= '1';
                sel    <= "11";
                q      <= Q_CONST;
              else
                sel <= "00";
                q   <= Q_DONE;
              end if;
            end if;

          when Q_CONST =>
            if k_done = '1' then
              sel <= "00";
              q   <= Q_DONE;
            end if;

          when Q_DONE =>
            done_q <= '1';
            q      <= Q_IDLE;
        end case;
      end if;
    end if;
  end process;

  -- ---- the mantissa mover ----
  u_dma : entity work.gdn_state_axi
    generic map(VAL_HEADS => VAL_HEADS, DIM => DIM,
                RECUR_LANES => RECUR_LANES, LAYERS => LAYERS,
                WORD_BITS => WBITS, N_GRP => NBR,
                LAYER_STRIDE => LAYER_STRIDE, MANT_BYTES => MANT_BYTES,
                AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                MAXB => MAXB, MAXOUT => MAXOUT,
                PIPE => PIPE, WIDE => WIDE)
    port map(clk => clk, rst => rst, ar_hold => ar_hold, aw_hold => aw_hold,
             load_start => a_load, save_start => a_save,
             layer => layer, state_base => state_base,
             busy => a_busy, done => a_done, err => a_err,
             m_w_en => a_we, m_w_head => a_wh, m_w_col => a_wc,
             m_w_grp => a_wg, m_w_data => a_wd,
             m_r_en => a_re, m_r_head => a_rh, m_r_col => a_rc,
             m_r_grp => a_rg, m_r_data => m_rd,
             mw_en => a_wwe, mw_beat => a_wwb, mw_data => a_wwd,
             mr_en => a_wre, mr_beat => a_wrb, mr_data => a_wrd,
             r_arvalid => a_arvalid, r_arready => a_arready,
             r_araddr => a_araddr, r_arlen => a_arlen, r_arsize => a_arsize,
             r_arburst => a_arburst, r_rvalid => a_rvalid,
             r_rready => a_rready, r_rdata => r_rdata, r_rlast => r_rlast,
             r_rresp => r_rresp,
             w_awvalid => a_awvalid, w_awready => a_awready,
             w_awaddr => a_awaddr, w_awlen => a_awlen, w_awsize => a_awsize,
             w_awburst => a_awburst, w_wvalid => a_wvalid,
             w_wready => a_wready, w_wdata => a_wdata, w_wstrb => a_wstrb,
             w_wlast => a_wlast, w_bvalid => a_bvalid, w_bready => a_bready,
             w_bresp => w_bresp);

  -- ---- the exponent mover ----
  u_edma : entity work.gdn_state_axi
    generic map(VAL_HEADS => VAL_HEADS, DIM => DIM,
                RECUR_LANES => RECUR_LANES, LAYERS => LAYERS,
                WORD_BITS => 8, N_GRP => 1,
                LAYER_STRIDE => LAYER_STRIDE, MANT_BYTES => EXP_BYTES,
                AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                MAXB => MAXB, MAXOUT => MAXOUT,
                PIPE => PIPE, WIDE => NWIDE)
    port map(clk => clk, rst => rst, ar_hold => ar_hold, aw_hold => aw_hold,
             load_start => e_load, save_start => e_save,
             layer => layer, state_base => exp_base,
             busy => e_busy, done => e_done, err => e_err,
             m_w_en => e_we, m_w_head => e_wh, m_w_col => e_wc,
             m_w_grp => open, m_w_data => e_wd,
             m_r_en => e_re, m_r_head => e_rh, m_r_col => e_rc,
             m_r_grp => open, m_r_data => e_rd,
             mw_en => e_wwe, mw_beat => e_wwb, mw_data => e_wwd,
             mr_en => e_wre, mr_beat => e_wrb, mr_data => e_wrd,
             r_arvalid => e_arvalid, r_arready => e_arready,
             r_araddr => e_araddr, r_arlen => e_arlen, r_arsize => e_arsize,
             r_arburst => e_arburst, r_rvalid => e_rvalid,
             r_rready => e_rready, r_rdata => r_rdata, r_rlast => r_rlast,
             r_rresp => r_rresp,
             w_awvalid => e_awvalid, w_awready => e_awready,
             w_awaddr => e_awaddr, w_awlen => e_awlen, w_awsize => e_awsize,
             w_awburst => e_awburst, w_wvalid => e_wvalid,
             w_wready => e_wready, w_wdata => e_wdata, w_wstrb => e_wstrb,
             w_wlast => e_wlast, w_bvalid => e_bvalid, w_bready => e_bready,
             w_bresp => w_bresp);

  -- ---- the conv tap mover ----
  u_cdma : entity work.gdn_state_axi
    -- VAL_HEADS 1 and N_GRP 1, so `col` IS the flat word address and the
    -- wiring below is names to names.  See the signal declarations.
    generic map(VAL_HEADS => 1, DIM => CONV_WORDS,
                RECUR_LANES => RECUR_LANES, LAYERS => LAYERS,
                WORD_BITS => 16, N_GRP => 1,
                LAYER_STRIDE => LAYER_STRIDE, MANT_BYTES => CONV_BYTES,
                AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                MAXB => MAXB, MAXOUT => MAXOUT,
                PIPE => PIPE, WIDE => NWIDE)
    port map(clk => clk, rst => rst, ar_hold => ar_hold, aw_hold => aw_hold,
             load_start => c_load, save_start => c_save,
             layer => layer, state_base => conv_base,
             busy => c_busy, done => c_done, err => c_err,
             m_w_en => c_we, m_w_head => open, m_w_col => c_wa,
             m_w_grp => open, m_w_data => c_wd,
             m_r_en => c_re, m_r_head => open, m_r_col => c_ra,
             m_r_grp => open, m_r_data => c_rd,
             mw_en => c_wwe, mw_beat => c_wwb, mw_data => c_wwd,
             mr_en => c_wre, mr_beat => c_wrb, mr_data => c_wrd,
             r_arvalid => c_arvalid, r_arready => c_arready,
             r_araddr => c_araddr, r_arlen => c_arlen, r_arsize => c_arsize,
             r_arburst => c_arburst, r_rvalid => c_rvalid,
             r_rready => c_rready, r_rdata => r_rdata, r_rlast => r_rlast,
             r_rresp => r_rresp,
             w_awvalid => c_awvalid, w_awready => c_awready,
             w_awaddr => c_awaddr, w_awlen => c_awlen, w_awsize => c_awsize,
             w_awburst => c_awburst, w_wvalid => c_wvalid,
             w_wready => c_wready, w_wdata => c_wdata, w_wstrb => c_wstrb,
             w_wlast => c_wlast, w_bvalid => c_bvalid, w_bready => c_bready,
             w_bresp => w_bresp);

  -- ---- the constants mover (CONST_EN) ----
  gk0 : if CONST_EN generate
    -- The read side of a load-only mover: tied off, never consulted.
    signal k_rd_z : std_logic_vector(15 downto 0) := (others => '0');

  begin
    u_kdma : entity work.gdn_state_axi
      -- VAL_HEADS 1 and N_GRP 1, so `col` IS the flat word address, as for
      -- the conv taps.  `save_start` is a constant '0': this region is
      -- never written by the card.
      generic map(VAL_HEADS => 1, DIM => CONST_WORDS,
                  RECUR_LANES => RECUR_LANES, LAYERS => LAYERS,
                  WORD_BITS => 16, N_GRP => 1,
                  LAYER_STRIDE => CONST_STRIDE, MANT_BYTES => CONST_BYTES,
                  AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                  MAXB => MAXB, MAXOUT => MAXOUT,
                  PIPE => PIPE, WIDE => NWIDE)
      port map(clk => clk, rst => rst, ar_hold => ar_hold, aw_hold => aw_hold,
               load_start => k_load, save_start => '0',
               layer => layer, state_base => const_base,
               busy => k_busy, done => k_done, err => k_err,
               m_w_en => k_we, m_w_head => open, m_w_col => k_wa,
               m_w_grp => open, m_w_data => k_wd,
               m_r_en => open, m_r_head => open, m_r_col => open,
               m_r_grp => open, m_r_data => k_rd_z,
               -- Load only, so there is a wide WRITE and no wide read;
               -- `mr_data` carries a default and is left open for the same
               -- reason `m_r_data` is tied off.
               mw_en => k_wwe, mw_beat => k_wwb, mw_data => k_wwd,
               mr_en => open, mr_beat => open,
               r_arvalid => k_arvalid, r_arready => k_arready,
               r_araddr => k_araddr, r_arlen => k_arlen, r_arsize => k_arsize,
               r_arburst => k_arburst, r_rvalid => k_rvalid,
               r_rready => k_rready, r_rdata => r_rdata, r_rlast => r_rlast,
               r_rresp => r_rresp,
               w_awvalid => k_awvalid, w_awready => k_awready,
               w_awaddr => k_awaddr, w_awlen => k_awlen, w_awsize => k_awsize,
               w_awburst => k_awburst, w_wvalid => k_wvalid,
               w_wready => k_wready, w_wdata => k_wdata, w_wstrb => k_wstrb,
               w_wlast => k_wlast, w_bvalid => k_bvalid, w_bready => k_bready,
               w_bresp => w_bresp);
  end generate;
  end generate;

  -- ================= CLK_SPLIT true: movers on aclk, memories on clk ===========
  -- (plan 2026-11-23-b-lanes-nwide Task 14, spec 2.4, R24 to R26, R29.)  The four movers,
  -- the sequencer and the AXI 4:1 are today's, on `aclk` and `arst`.  Their beat-wide ports
  -- meet the memories through ONE gdn_bxfer behind a 4:1 on `sel` (the movers run strictly
  -- in sequence, so a 2-bit tag names the memory).  On `clk` a port engine writes what
  -- arrives in beat order (load) and reads every memory in the same order (save), counting
  -- beats per tag from 0: both sides know the order and every tag's count from the
  -- generics, so no phase boundary crosses.  The movers' narrow ports are dead (WIDE and
  -- NWIDE, refused otherwise) and are left open; their memory-side signals are tied off.
  gsplit1 : if CLK_SPLIT generate
    -- ---- resets (R29, rtl/mv4i_tcore.vhd's order, gdn_bxfer's four ports, P5) ----------
    -- ar1..ar3: rst into aclk.  arst: ar3 stretched 8 aclk cycles; the movers, the
    -- sequencer, the load FIFO's writer.  br1..br3/brst_w: the same in clk; the save FIFO's
    -- writer.  lrrst (clk): the load FIFO's reader, rst OR a hold set by rst and cleared
    -- only after arst, synchronised into clk (as1, as2), has been seen high and then low.
    -- srrst (aclk): the save FIFO's reader, set by rst (ar2) and cleared only after
    -- brst_w, synchronised into aclk (bs1, bs2), has been seen high and then low.  Each
    -- reader is therefore asserted before its writer and released after it (gdn_bxfer's
    -- `rck` checks exactly that in simulation).  Every flop starts asserted.
    signal ar1, ar2, ar3 : std_logic := '1';
    signal arst          : std_logic := '1';
    signal acnt          : natural range 0 to 8 := 8;
    signal br1, br2, br3 : std_logic := '1';
    signal brst_w        : std_logic := '1';
    signal bcnt          : natural range 0 to 8 := 8;
    signal as1, as2      : std_logic := '1';
    signal bs1, bs2      : std_logic := '1';
    signal lrr           : std_logic := '1';
    signal lseen         : std_logic := '0';
    signal lrrst         : std_logic;
    signal srrst         : std_logic := '1';
    signal sseen         : std_logic := '0';
    signal es1, es2      : std_logic := '0';
    signal aerr          : std_logic := '0';
    attribute async_reg : string;
    attribute async_reg of ar1 : signal is "TRUE";
    attribute async_reg of ar2 : signal is "TRUE";
    attribute async_reg of br1 : signal is "TRUE";
    attribute async_reg of br2 : signal is "TRUE";
    attribute async_reg of as1 : signal is "TRUE";
    attribute async_reg of as2 : signal is "TRUE";
    attribute async_reg of bs1 : signal is "TRUE";
    attribute async_reg of bs2 : signal is "TRUE";
    attribute async_reg of es1 : signal is "TRUE";
    attribute async_reg of es2 : signal is "TRUE";

    -- ---- the job handshake ---------------------------------------------------------
    signal x_ld_p, x_sv_p : std_logic := '0';      -- clk: the start, once both sides are out of reset
    signal x_ld, x_sv     : std_logic;             -- aclk: the crossed start
    signal d_dn           : std_logic;             -- clk: the crossed `done_q`
    signal bbsy, bdone, pend, b_is_save, d_seen, efin : std_logic := '0';

    -- ---- the movers' beat ports (aclk) and the 4:1 into the crossing ----------------
    signal zw  : std_logic_vector(WBITS-1 downto 0) := (others => '0');
    signal z8  : std_logic_vector(7 downto 0) := (others => '0');
    signal z16 : std_logic_vector(15 downto 0) := (others => '0');
    signal xa_mwe, xa_mre, xe_mwe, xe_mre, xc_mwe, xc_mre : std_logic;
    signal xk_mwe : std_logic := '0';
    signal xa_mwb, xa_mrb : natural range 0 to MANT_BEATS-1;
    signal xe_mwb, xe_mrb : natural range 0 to EXP_BEATS-1;
    signal xc_mwb, xc_mrb : natural range 0 to CONV_BEATS-1;
    signal xk_mwb : natural range 0 to CONST_BEATS-1 := 0;
    signal xa_mwd, xe_mwd, xc_mwd : std_logic_vector(AXI_DW-1 downto 0);
    signal xk_mwd : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');
    signal xa_room, xe_room, xc_room, xk_room : std_logic;
    signal xa_avail, xe_avail, xc_avail : std_logic;
    signal xa_last, xe_last, xc_last, xk_last : std_logic;
    signal x_mwe, x_last, x_mre, x_room, x_avail : std_logic;
    signal x_tag : natural range 0 to 3;
    signal x_mwd, x_mrd : std_logic_vector(AXI_DW-1 downto 0);

    -- ---- the crossing's store side (clk) ----------------------------------------------
    signal lw_valid, lw_ready, lw_half : std_logic;
    signal lw_tag : natural range 0 to 3;
    signal lw_data : std_logic_vector(2*AXI_DW-1 downto 0);
    signal sw_valid, sw_half, sw_room : std_logic;
    signal sw_tag : natural range 0 to 3;
    signal sw_data : std_logic_vector(2*AXI_DW-1 downto 0);

    -- ---- the port engine (clk) ----------------------------------------------------------
    -- Words per tag: tag 0 is MANT_BEATS/2 whole words (bad_split_mant_beats_odd); tags 1
    -- to 3 are beats on AXI_DW ports, a word being two beats and an odd count ending in a
    -- half word.  LW_TOT / SW_TOT are the words a load / save moves.
    function wds(b : natural) return natural is
    begin return (b + 1) / 2; end function;
    constant TW_A   : positive := MANT_BEATS / 2;
    constant LW_TOT : positive := TW_A + wds(EXP_BEATS) + wds(CONV_BEATS)
                                + only_if(CONST_EN, wds(CONST_BEATS));
    constant SW_TOT : positive := TW_A + wds(EXP_BEATS) + wds(CONV_BEATS);
    signal ld_on, sv_on : std_logic := '0';
    signal lhi   : std_logic := '0';                    -- the high beat of a word is next
    signal lcnt  : natural range 0 to LW_TOT := 0;      -- load words consumed
    signal lb_a  : natural range 0 to TW_A := 0;        -- next word / beat, per tag
    signal lb_e  : natural range 0 to EXP_BEATS := 0;
    signal lb_c  : natural range 0 to CONV_BEATS := 0;
    signal lb_k  : natural range 0 to CONST_BEATS := 0;
    signal s_tag : natural range 0 to 3 := 0;           -- save: the tag being read (3 = all issued)
    signal s_b   : natural range 0 to MANT_BEATS := 0;  -- save: next word (tag 0) / beat
    signal scnt  : natural range 0 to SW_TOT := 0;      -- save words pushed
    -- the read pipeline: p1 is the edge the read was issued, p2 the cycle its data is out
    signal p1_v, p2_v : std_logic := '0';
    signal p1_tag, p2_tag : natural range 0 to 2 := 0;
    signal p1_odd, p2_odd, p1_last, p2_last : std_logic := '0';
    signal lo_q : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');
    signal x_wrd : std_logic_vector(AXI_DW-1 downto 0);

    -- ---- the per-layer bases, on clk (Task 20c, spec 2.8 item 3, 2026-11-30) --------
    -- Each mover used to form `state_base + layer*LAYER_STRIDE` itself on aclk, from
    -- `layer` on clk: a DSP48E2 between a bclk register and an aclk register, timed at
    -- one aclk period (b225_3 full_nb1: u_cdma/u_dma/u_edma/u_kdma base_q, -0.225, the
    -- whole bclk -> aclk_a miss).  The same sums are formed and REGISTERED here, on clk,
    -- where `layer` lives, and the movers get them with `layer => 0`, so their own add is
    -- `+ 0` and the crossing is register to register.  Free-running, no enable: `layer`
    -- and the bases are held from the start to the done (R26), the start is sampled on
    -- the edge that also samples them here, and x_ld_p / x_sv_p and the toggle follow
    -- one and two clk edges later, so these registers are settled before the toggle is.
    signal lbase_m, lbase_e, lbase_c, lbase_k : std_logic_vector(ADDR_W-1 downto 0)
         := (others => '0');
  begin
    lbp : process(clk) is
    begin
      if rising_edge(clk) then
        lbase_m <= std_logic_vector(unsigned(state_base)
                                    + to_unsigned(layer * LAYER_STRIDE, ADDR_W));
        lbase_e <= std_logic_vector(unsigned(exp_base)
                                    + to_unsigned(layer * LAYER_STRIDE, ADDR_W));
        lbase_c <= std_logic_vector(unsigned(conv_base)
                                    + to_unsigned(layer * LAYER_STRIDE, ADDR_W));
        lbase_k <= std_logic_vector(unsigned(const_base)
                                    + to_unsigned(layer * CONST_STRIDE, ADDR_W));
      end if;
    end process;

    bsy  <= bbsy;
    done <= bdone;
    err  <= es2;

    -- ---- resets --------------------------------------------------------------------
    arp : process(aclk) is
    begin
      if rising_edge(aclk) then
        ar1 <= rst; ar2 <= ar1; ar3 <= ar2;
        if ar3 = '1' then
          acnt <= 8; arst <= '1';
        elsif acnt > 0 then
          acnt <= acnt - 1; arst <= '1';
        else
          arst <= '0';
        end if;
        bs1 <= brst_w; bs2 <= bs1;
        if ar2 = '1' then
          srrst <= '1'; sseen <= '0';
        elsif srrst = '1' then
          if bs2 = '1' then
            sseen <= '1';
          elsif sseen = '1' then
            srrst <= '0';
          end if;
        end if;
        aerr <= a_err or e_err or c_err or k_err;
      end if;
    end process;

    brp : process(clk) is
    begin
      if rising_edge(clk) then
        br1 <= rst; br2 <= br1; br3 <= br2;
        if br3 = '1' then
          bcnt <= 8; brst_w <= '1';
        elsif bcnt > 0 then
          bcnt <= bcnt - 1; brst_w <= '1';
        else
          brst_w <= '0';
        end if;
        as1 <= arst; as2 <= as1;
        if rst = '1' then
          lrr <= '1'; lseen <= '0';
        elsif lrr = '1' then
          if as2 = '1' then
            lseen <= '1';
          elsif lseen = '1' then
            lrr <= '0';
          end if;
        end if;
        es1 <= aerr; es2 <= es1;
      end if;
    end process;
    lrrst <= rst or lrr;

    -- ---- the handshake crossings ------------------------------------------------------
    -- A start is sent only once both FIFOs' clk sides are out of reset (lrrst low means
    -- arst has been seen low, so the sequencer is listening); `done` comes back on a
    -- destination reset that is released after arst.  The destination of each toggle is
    -- held in reset over the source's reset, which is itself a toggle edge after an odd
    -- number of jobs (rtl/mv4i_tcore.vhd RESETS: the phantom start).
    u_tld : entity work.mv_tsync
      port map(sclk => clk, srst => rst, s_pulse => x_ld_p,
               dclk => aclk, drst => arst, d_pulse => x_ld);
    u_tsv : entity work.mv_tsync
      port map(sclk => clk, srst => rst, s_pulse => x_sv_p,
               dclk => aclk, drst => arst, d_pulse => x_sv);
    u_tdn : entity work.mv_tsync
      port map(sclk => aclk, srst => arst, s_pulse => done_q,
               dclk => clk, drst => lrrst, d_pulse => d_dn);

  -- ---- the sequencer, on aclk (today's text: clk -> aclk, rst -> arst, the
  -- starts -> their crossed pulses) ----
  -- ONE start in, THREE transfers (FOUR for a load under CONST_EN), ONE done
  -- out.  `sel` is set on the edge a phase reports done and held for the
  -- whole of the next one; a mover has fully retired by the time it reports
  -- done (it does not leave S_SDRAIN until its last BRESP is in) so there is
  -- no residual traffic to steal.
  seq : process(aclk) is
  begin
    if rising_edge(aclk) then
      done_q <= '0';
      a_load <= '0'; a_save <= '0';
      e_load <= '0'; e_save <= '0';
      c_load <= '0'; c_save <= '0';
      k_load <= '0';

      if arst = '1' then
        q <= Q_IDLE; sel <= "00"; is_save <= '0';
      else
        case q is
          when Q_IDLE =>
            if x_ld = '1' or x_sv = '1' then
              is_save <= x_sv;
              a_load  <= x_ld;
              a_save  <= x_sv;
              sel     <= "00";
              q       <= Q_MANT;
            end if;

          when Q_MANT =>
            if a_done = '1' then
              e_load <= not is_save;
              e_save <= is_save;
              sel    <= "01";
              q      <= Q_EXP;
            end if;

          when Q_EXP =>
            if e_done = '1' then
              c_load <= not is_save;
              c_save <= is_save;
              sel    <= "10";
              q      <= Q_CONV;
            end if;

          when Q_CONV =>
            if c_done = '1' then
              -- THE FOURTH PHASE IS A LOAD'S ONLY.  A save has nothing to
              -- write back: the constants are the model's, not the token's.
              if CONST_EN and is_save = '0' then
                k_load <= '1';
                sel    <= "11";
                q      <= Q_CONST;
              else
                sel <= "00";
                q   <= Q_DONE;
              end if;
            end if;

          when Q_CONST =>
            if k_done = '1' then
              sel <= "00";
              q   <= Q_DONE;
            end if;

          when Q_DONE =>
            done_q <= '1';
            q      <= Q_IDLE;
        end case;
      end if;
    end if;
  end process;

    -- ---- the mantissa mover ----
  u_dma : entity work.gdn_state_axi
    generic map(VAL_HEADS => VAL_HEADS, DIM => DIM,
                RECUR_LANES => RECUR_LANES, LAYERS => LAYERS,
                WORD_BITS => WBITS, N_GRP => NBR,
                LAYER_STRIDE => LAYER_STRIDE, MANT_BYTES => MANT_BYTES,
                AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                MAXB => MAXB, MAXOUT => MAXOUT,
                PIPE => PIPE, WIDE => WIDE)
    port map(clk => aclk, rst => arst, ar_hold => ar_hold, aw_hold => aw_hold,
             load_start => a_load, save_start => a_save,
             layer => 0, state_base => lbase_m,
             busy => a_busy, done => a_done, err => a_err,
             m_w_en => open, m_w_head => open, m_w_col => open,
             m_w_grp => open, m_w_data => open,
             m_r_en => open, m_r_head => open, m_r_col => open,
             m_r_grp => open, m_r_data => zw,
             mw_en => xa_mwe, mw_beat => xa_mwb, mw_data => xa_mwd,
             mr_en => xa_mre, mr_beat => xa_mrb, mr_data => x_mrd,
             mw_room => xa_room, mr_avail => xa_avail,
             r_arvalid => a_arvalid, r_arready => a_arready,
             r_araddr => a_araddr, r_arlen => a_arlen, r_arsize => a_arsize,
             r_arburst => a_arburst, r_rvalid => a_rvalid,
             r_rready => a_rready, r_rdata => r_rdata, r_rlast => r_rlast,
             r_rresp => r_rresp,
             w_awvalid => a_awvalid, w_awready => a_awready,
             w_awaddr => a_awaddr, w_awlen => a_awlen, w_awsize => a_awsize,
             w_awburst => a_awburst, w_wvalid => a_wvalid,
             w_wready => a_wready, w_wdata => a_wdata, w_wstrb => a_wstrb,
             w_wlast => a_wlast, w_bvalid => a_bvalid, w_bready => a_bready,
             w_bresp => w_bresp);

    -- ---- the exponent mover ----
  u_edma : entity work.gdn_state_axi
    generic map(VAL_HEADS => VAL_HEADS, DIM => DIM,
                RECUR_LANES => RECUR_LANES, LAYERS => LAYERS,
                WORD_BITS => 8, N_GRP => 1,
                LAYER_STRIDE => LAYER_STRIDE, MANT_BYTES => EXP_BYTES,
                AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                MAXB => MAXB, MAXOUT => MAXOUT,
                PIPE => PIPE, WIDE => NWIDE)
    port map(clk => aclk, rst => arst, ar_hold => ar_hold, aw_hold => aw_hold,
             load_start => e_load, save_start => e_save,
             layer => 0, state_base => lbase_e,
             busy => e_busy, done => e_done, err => e_err,
             m_w_en => open, m_w_head => open, m_w_col => open,
             m_w_grp => open, m_w_data => open,
             m_r_en => open, m_r_head => open, m_r_col => open,
             m_r_grp => open, m_r_data => z8,
             mw_en => xe_mwe, mw_beat => xe_mwb, mw_data => xe_mwd,
             mr_en => xe_mre, mr_beat => xe_mrb, mr_data => x_mrd,
             mw_room => xe_room, mr_avail => xe_avail,
             r_arvalid => e_arvalid, r_arready => e_arready,
             r_araddr => e_araddr, r_arlen => e_arlen, r_arsize => e_arsize,
             r_arburst => e_arburst, r_rvalid => e_rvalid,
             r_rready => e_rready, r_rdata => r_rdata, r_rlast => r_rlast,
             r_rresp => r_rresp,
             w_awvalid => e_awvalid, w_awready => e_awready,
             w_awaddr => e_awaddr, w_awlen => e_awlen, w_awsize => e_awsize,
             w_awburst => e_awburst, w_wvalid => e_wvalid,
             w_wready => e_wready, w_wdata => e_wdata, w_wstrb => e_wstrb,
             w_wlast => e_wlast, w_bvalid => e_bvalid, w_bready => e_bready,
             w_bresp => w_bresp);

    -- ---- the conv tap mover ----
  u_cdma : entity work.gdn_state_axi
    -- VAL_HEADS 1 and N_GRP 1, so `col` IS the flat word address and the
    -- wiring below is names to names.  See the signal declarations.
    generic map(VAL_HEADS => 1, DIM => CONV_WORDS,
                RECUR_LANES => RECUR_LANES, LAYERS => LAYERS,
                WORD_BITS => 16, N_GRP => 1,
                LAYER_STRIDE => LAYER_STRIDE, MANT_BYTES => CONV_BYTES,
                AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                MAXB => MAXB, MAXOUT => MAXOUT,
                PIPE => PIPE, WIDE => NWIDE)
    port map(clk => aclk, rst => arst, ar_hold => ar_hold, aw_hold => aw_hold,
             load_start => c_load, save_start => c_save,
             layer => 0, state_base => lbase_c,
             busy => c_busy, done => c_done, err => c_err,
             m_w_en => open, m_w_head => open, m_w_col => open,
             m_w_grp => open, m_w_data => open,
             m_r_en => open, m_r_head => open, m_r_col => open,
             m_r_grp => open, m_r_data => z16,
             mw_en => xc_mwe, mw_beat => xc_mwb, mw_data => xc_mwd,
             mr_en => xc_mre, mr_beat => xc_mrb, mr_data => x_mrd,
             mw_room => xc_room, mr_avail => xc_avail,
             r_arvalid => c_arvalid, r_arready => c_arready,
             r_araddr => c_araddr, r_arlen => c_arlen, r_arsize => c_arsize,
             r_arburst => c_arburst, r_rvalid => c_rvalid,
             r_rready => c_rready, r_rdata => r_rdata, r_rlast => r_rlast,
             r_rresp => r_rresp,
             w_awvalid => c_awvalid, w_awready => c_awready,
             w_awaddr => c_awaddr, w_awlen => c_awlen, w_awsize => c_awsize,
             w_awburst => c_awburst, w_wvalid => c_wvalid,
             w_wready => c_wready, w_wdata => c_wdata, w_wstrb => c_wstrb,
             w_wlast => c_wlast, w_bvalid => c_bvalid, w_bready => c_bready,
             w_bresp => w_bresp);

    -- ---- the constants mover (CONST_EN) ----
    gk1 : if CONST_EN generate
    begin
      k_we <= '0'; k_wa <= 0; k_wd <= (others => '0');
    u_kdma : entity work.gdn_state_axi
      -- VAL_HEADS 1 and N_GRP 1, so `col` IS the flat word address, as for
      -- the conv taps.  `save_start` is a constant '0': this region is
      -- never written by the card.
      generic map(VAL_HEADS => 1, DIM => CONST_WORDS,
                  RECUR_LANES => RECUR_LANES, LAYERS => LAYERS,
                  WORD_BITS => 16, N_GRP => 1,
                  LAYER_STRIDE => CONST_STRIDE, MANT_BYTES => CONST_BYTES,
                  AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                  MAXB => MAXB, MAXOUT => MAXOUT,
                  PIPE => PIPE, WIDE => NWIDE)
      port map(clk => aclk, rst => arst, ar_hold => ar_hold, aw_hold => aw_hold,
               load_start => k_load, save_start => '0',
               layer => 0, state_base => lbase_k,
               busy => k_busy, done => k_done, err => k_err,
               m_w_en => open, m_w_head => open, m_w_col => open,
               m_w_grp => open, m_w_data => open,
               m_r_en => open, m_r_head => open, m_r_col => open,
               m_r_grp => open, m_r_data => z16,
               -- Load only, so there is a wide WRITE and no wide read;
               -- `mr_data` carries a default and is left open for the same
               -- reason `m_r_data` is tied off.
               mw_en => xk_mwe, mw_beat => xk_mwb, mw_data => xk_mwd,
               mr_en => open, mr_beat => open, mw_room => xk_room,
               r_arvalid => k_arvalid, r_arready => k_arready,
               r_araddr => k_araddr, r_arlen => k_arlen, r_arsize => k_arsize,
               r_arburst => k_arburst, r_rvalid => k_rvalid,
               r_rready => k_rready, r_rdata => r_rdata, r_rlast => r_rlast,
               r_rresp => r_rresp,
               w_awvalid => k_awvalid, w_awready => k_awready,
               w_awaddr => k_awaddr, w_awlen => k_awlen, w_awsize => k_awsize,
               w_awburst => k_awburst, w_wvalid => k_wvalid,
               w_wready => k_wready, w_wdata => k_wdata, w_wstrb => k_wstrb,
               w_wlast => k_wlast, w_bvalid => k_bvalid, w_bready => k_bready,
               w_bresp => w_bresp);
    end generate;

    -- ---- the movers' memory-side narrow ports: dead under the split --------------------
    a_we <= '0'; a_wh <= 0; a_wc <= 0; a_wg <= 0; a_wd <= (others => '0');
    a_re <= '0'; a_rh <= 0; a_rc <= 0; a_rg <= 0;
    e_we <= '0'; e_wh <= 0; e_wc <= 0; e_wd <= (others => '0');
    e_re <= '0'; e_rh <= 0; e_rc <= 0;
    c_we <= '0'; c_wa <= 0; c_wd <= (others => '0');
    c_re <= '0'; c_ra <= 0;

    -- ---- the 4:1 into the crossing (aclk), on `sel` ------------------------------------
    xa_last <= '1' when xa_mwb = MANT_BEATS-1 else '0';
    xe_last <= '1' when xe_mwb = EXP_BEATS-1 else '0';
    xc_last <= '1' when xc_mwb = CONV_BEATS-1 else '0';
    xk_last <= '1' when xk_mwb = CONST_BEATS-1 else '0';
    with sel select x_mwe  <= xe_mwe  when "01", xc_mwe  when "10",
                              xk_mwe  when "11", xa_mwe  when others;
    with sel select x_mwd  <= xe_mwd  when "01", xc_mwd  when "10",
                              xk_mwd  when "11", xa_mwd  when others;
    with sel select x_last <= xe_last when "01", xc_last when "10",
                              xk_last when "11", xa_last when others;
    with sel select x_mre  <= xe_mre  when "01", xc_mre  when "10",
                              '0'     when "11", xa_mre  when others;
    x_tag <= to_integer(unsigned(sel));
    -- flow control goes back to the mover that owns `sel`; the others are idle and see '1'
    xa_room  <= x_room  when sel = "00" else '1';
    xe_room  <= x_room  when sel = "01" else '1';
    xc_room  <= x_room  when sel = "10" else '1';
    xk_room  <= x_room  when sel = "11" else '1';
    xa_avail <= x_avail when sel = "00" else '1';
    xe_avail <= x_avail when sel = "01" else '1';
    xc_avail <= x_avail when sel = "10" else '1';

    u_bx : entity work.gdn_bxfer
      generic map(AXI_DW => AXI_DW, DEPTH => 16, REPORT_LVL => XFER_REPORT)
      port map(aclk => aclk,
               load_wrst => arst,
               save_rrst => srrst,
               mw_en => x_mwe, mw_tag => x_tag, mw_last => x_last, mw_data => x_mwd,
               mw_room => x_room, mr_avail => x_avail, mr_en => x_mre, mr_data => x_mrd,
               bclk => clk,
               load_rrst => lrrst,
               save_wrst => brst_w,
               lw_valid => lw_valid, lw_tag => lw_tag, lw_half => lw_half,
               lw_data => lw_data, lw_ready => lw_ready,
               sw_valid => sw_valid, sw_tag => sw_tag, sw_half => sw_half,
               sw_data => sw_data, sw_room => sw_room);

    -- ---- the store-side port engine (clk) ----------------------------------------------
    -- LOAD: a word is consumed in one cycle on tag 0 (the mantissa memory's port is a whole
    -- word) and in two on tags 1 to 3 (low beat, then high beat; a half word writes its low
    -- beat only), so `lw_ready` is low on a word's first cycle there.  The memory writes are
    -- registered, as the movers' were.
    lw_ready <= '1' when ld_on = '1' and lw_valid = '1'
                         and (lw_tag = 0 or lw_half = '1' or lhi = '1') else '0';
    -- SAVE: the data of a read issued at edge k is out in the cycle after edge k+1 (p2).
    -- A word is pushed on tag 0 every read, on tags 1 and 2 on the odd beat, or on the last
    -- beat of an odd count as a half word.
    with p2_tag select x_wrd <= e_wrd when 1, c_wrd when 2, (others => '0') when others;
    sw_valid <= '1' when p2_v = '1' and (p2_tag = 0 or p2_odd = '1' or p2_last = '1')
                else '0';
    sw_tag   <= p2_tag;
    sw_half  <= '1' when p2_tag /= 0 and p2_odd = '0' else '0';
    sw_data  <= a_wrd when p2_tag = 0 else
                (AXI_DW-1 downto 0 => '0') & x_wrd when p2_odd = '0' else
                x_wrd & lo_q;

    eng : process(clk) is
      variable lc : natural range 0 to LW_TOT;
    begin
      if rising_edge(clk) then
        a_wwe <= '0'; e_wwe <= '0'; c_wwe <= '0'; k_wwe <= '0';
        a_wre <= '0'; e_wre <= '0'; c_wre <= '0';
        bdone <= '0'; x_ld_p <= '0'; x_sv_p <= '0';
        p2_v <= p1_v; p2_tag <= p1_tag; p2_odd <= p1_odd; p2_last <= p1_last;
        p1_v <= '0';
        if rst = '1' then
          bbsy <= '0'; pend <= '0'; d_seen <= '0'; efin <= '0';
          ld_on <= '0'; sv_on <= '0'; lhi <= '0'; p1_v <= '0'; p2_v <= '0';
        else
          -- ---- the job: start, and done once the movers AND this engine are through ----
          if bbsy = '0' and (load_start = '1' or save_start = '1') then
            bbsy <= '1'; pend <= '1'; b_is_save <= save_start; efin <= '0';
            lcnt <= 0; lb_a <= 0; lb_e <= 0; lb_c <= 0; lb_k <= 0; lhi <= '0';
            s_tag <= 0; s_b <= 0; scnt <= 0;
          end if;
          if pend = '1' and lrrst = '0' and brst_w = '0' then
            pend   <= '0';
            x_ld_p <= not b_is_save; x_sv_p <= b_is_save;
            ld_on  <= not b_is_save; sv_on  <= b_is_save;
          end if;
          if d_dn = '1' and bbsy = '1' and pend = '0' then
            d_seen <= '1';
          end if;
          if d_seen = '1' and efin = '1' then
            bdone <= '1'; bbsy <= '0'; d_seen <= '0'; efin <= '0';
          end if;

          -- ---- LOAD: write each word where its tag says, in beat order ----
          if ld_on = '1' and lw_valid = '1' then
            case lw_tag is
              when 0 =>
                a_wwe <= '1'; a_wwb <= lb_a; a_wwd <= lw_data(MW_DW-1 downto 0);
                lb_a  <= lb_a + 1;
              when 1 =>
                e_wwe <= '1'; e_wwb <= lb_e; lb_e <= lb_e + 1;
                if lhi = '1' then e_wwd <= lw_data(2*AXI_DW-1 downto AXI_DW);
                else e_wwd <= lw_data(AXI_DW-1 downto 0); end if;
              when 2 =>
                c_wwe <= '1'; c_wwb <= lb_c; lb_c <= lb_c + 1;
                if lhi = '1' then c_wwd <= lw_data(2*AXI_DW-1 downto AXI_DW);
                else c_wwd <= lw_data(AXI_DW-1 downto 0); end if;
              when others =>
                k_wwe <= '1'; k_wwb <= lb_k; lb_k <= lb_k + 1;
                if lhi = '1' then k_wwd <= lw_data(2*AXI_DW-1 downto AXI_DW);
                else k_wwd <= lw_data(AXI_DW-1 downto 0); end if;
            end case;
            if lw_tag /= 0 and lw_half = '0' and lhi = '0' then
              lhi <= '1';                         -- the word's high beat is next
            else
              lhi <= '0';                         -- the word is consumed (lw_ready)
              lc  := lcnt + 1;
              lcnt <= lc;
              if lc = LW_TOT then
                ld_on <= '0'; efin <= '1';
              end if;
            end if;
          end if;

          -- ---- SAVE: read every memory in the movers' order while the crossing has room ----
          if sv_on = '1' and s_tag < 3 and sw_room = '1' then
            p1_v <= '1'; p1_tag <= s_tag;
            case s_tag is
              when 0 =>
                a_wre <= '1'; a_wrb <= s_b;
                p1_odd <= '0';
                if s_b = TW_A-1 then
                  p1_last <= '1'; s_tag <= 1; s_b <= 0;
                else
                  p1_last <= '0'; s_b <= s_b + 1;
                end if;
              when 1 =>
                e_wre <= '1'; e_wrb <= s_b;
                if s_b mod 2 = 1 then p1_odd <= '1'; else p1_odd <= '0'; end if;
                if s_b = EXP_BEATS-1 then
                  p1_last <= '1'; s_tag <= 2; s_b <= 0;
                else
                  p1_last <= '0'; s_b <= s_b + 1;
                end if;
              when others =>
                c_wre <= '1'; c_wrb <= s_b;
                if s_b mod 2 = 1 then p1_odd <= '1'; else p1_odd <= '0'; end if;
                if s_b = CONV_BEATS-1 then
                  p1_last <= '1'; s_tag <= 3; s_b <= 0;
                else
                  p1_last <= '0'; s_b <= s_b + 1;
                end if;
            end case;
          end if;
          if p2_v = '1' then
            if p2_tag /= 0 and p2_odd = '0' then
              lo_q <= x_wrd;                      -- the low beat of the next word
            end if;
            if sw_valid = '1' then
              if scnt + 1 = SW_TOT then
                sv_on <= '0'; efin <= '1';
              end if;
              scnt <= scnt + 1;
            end if;
          end if;
        end if;
      end if;
    end process;

    -- synthesis translate_off
    -- The store side counts beats per tag; a word beyond a tag's count is the movers and
    -- this engine disagreeing on the geometry, which would otherwise write out of range.
    eck : process(clk) is
    begin
      if rising_edge(clk) then
        if rst = '0' and ld_on = '1' and lw_valid = '1' then
          assert (lw_tag = 0 and lb_a < TW_A) or (lw_tag = 1 and lb_e < EXP_BEATS)
                 or (lw_tag = 2 and lb_c < CONV_BEATS)
                 or (lw_tag = 3 and CONST_EN and lb_k < CONST_BEATS)
            report "gdn_state_store: a load word arrived beyond its tag's beat count (tag "
                 & integer'image(lw_tag) & ")"
            severity failure;
        end if;
      end if;
    end process;
    -- synthesis translate_on
  end generate;

  -- ================= the AXI 4:1 ========================================
  -- Outputs follow `sel`.  Inputs are FORCED LOW to the movers that do not
  -- own the bus rather than merely broadcast, because a handshake is an AND of
  -- valid and ready: broadcasting `r_arready` to an idle mover is harmless
  -- only for as long as that mover keeps `arvalid` low, and a design that is
  -- correct only because of what another module happens not to do is the
  -- shape of bug this project keeps paying for.  Data and response fields ARE
  -- broadcast: they are qualified by the valid that is already gated.
  --
  -- `with ... select` rather than a chain of `when`, because with four
  -- sources a chain buries the default.  All four encodings are now named;
  -- `others` covers only metavalues and maps to the mantissa mover rather
  -- than to 'X' so a glitch cannot inject an undefined AXI valid.  With
  -- CONST_EN false the "11" leg is constant zeros and `sel` never takes it.
  with sel select r_arvalid <= e_arvalid when "01", c_arvalid when "10",
                               k_arvalid when "11", a_arvalid when others;
  with sel select r_araddr  <= e_araddr  when "01", c_araddr  when "10",
                               k_araddr  when "11", a_araddr  when others;
  with sel select r_arlen   <= e_arlen   when "01", c_arlen   when "10",
                               k_arlen   when "11", a_arlen   when others;
  with sel select r_arsize  <= e_arsize  when "01", c_arsize  when "10",
                               k_arsize  when "11", a_arsize  when others;
  with sel select r_arburst <= e_arburst when "01", c_arburst when "10",
                               k_arburst when "11", a_arburst when others;
  with sel select r_rready  <= e_rready  when "01", c_rready  when "10",
                               k_rready  when "11", a_rready  when others;

  a_arready <= r_arready when sel = "00" else '0';
  a_rvalid  <= r_rvalid  when sel = "00" else '0';
  e_arready <= r_arready when sel = "01" else '0';
  e_rvalid  <= r_rvalid  when sel = "01" else '0';
  c_arready <= r_arready when sel = "10" else '0';
  c_rvalid  <= r_rvalid  when sel = "10" else '0';
  k_arready <= r_arready when sel = "11" else '0';
  k_rvalid  <= r_rvalid  when sel = "11" else '0';

  with sel select w_awvalid <= e_awvalid when "01", c_awvalid when "10",
                               k_awvalid when "11", a_awvalid when others;
  with sel select w_awaddr  <= e_awaddr  when "01", c_awaddr  when "10",
                               k_awaddr  when "11", a_awaddr  when others;
  with sel select w_awlen   <= e_awlen   when "01", c_awlen   when "10",
                               k_awlen   when "11", a_awlen   when others;
  with sel select w_awsize  <= e_awsize  when "01", c_awsize  when "10",
                               k_awsize  when "11", a_awsize  when others;
  with sel select w_awburst <= e_awburst when "01", c_awburst when "10",
                               k_awburst when "11", a_awburst when others;
  with sel select w_wvalid  <= e_wvalid  when "01", c_wvalid  when "10",
                               k_wvalid  when "11", a_wvalid  when others;
  with sel select w_wdata   <= e_wdata   when "01", c_wdata   when "10",
                               k_wdata   when "11", a_wdata   when others;
  with sel select w_wstrb   <= e_wstrb   when "01", c_wstrb   when "10",
                               k_wstrb   when "11", a_wstrb   when others;
  with sel select w_wlast   <= e_wlast   when "01", c_wlast   when "10",
                               k_wlast   when "11", a_wlast   when others;
  with sel select w_bready  <= e_bready  when "01", c_bready  when "10",
                               k_bready  when "11", a_bready  when others;

  a_awready <= w_awready when sel = "00" else '0';
  a_wready  <= w_wready  when sel = "00" else '0';
  a_bvalid  <= w_bvalid  when sel = "00" else '0';
  e_awready <= w_awready when sel = "01" else '0';
  e_wready  <= w_wready  when sel = "01" else '0';
  e_bvalid  <= w_bvalid  when sel = "01" else '0';
  c_awready <= w_awready when sel = "10" else '0';
  c_wready  <= w_wready  when sel = "10" else '0';
  c_bvalid  <= w_bvalid  when sel = "10" else '0';
  k_awready <= w_awready when sel = "11" else '0';
  k_wready  <= w_wready  when sel = "11" else '0';
  k_bvalid  <= w_bvalid  when sel = "11" else '0';

  -- ================= the mantissa store =================================
  -- THE 2:1, AND NOTHING ELSE.  No arithmetic: see the header.
  m_we <= a_we when bsy = '1' else st_wen;
  m_wh <= a_wh when bsy = '1' else st_whead;
  m_wc <= a_wc when bsy = '1' else st_wcol;
  m_wg <= a_wg when bsy = '1' else st_wgrp;
  m_wd <= a_wd when bsy = '1' else st_wdata;
  m_re <= a_re when bsy = '1' else st_ren;
  m_rh <= a_rh when bsy = '1' else st_rhead;
  m_rc <= a_rc when bsy = '1' else st_rcol;
  m_rg <= a_rg when bsy = '1' else st_rgrp;

  -- u_mem is in gb1 below, beside u_exp; the banked arm is gbn.  The mantissa
  -- mover u_dma is in gsplit0 / gsplit1 above, as are u_edma, u_cdma and u_kdma.


  -- ================= the exponent store =================================
  -- gdn_exp_mem has two SEPARATE write ports and resolves a collision in
  -- favour of the mover, so the arbitration here is a gate rather than a mux:
  -- the unit's write is suppressed while a mover owns the store.  The guard
  -- below reads the RAW `se_wen` port, not this gated copy, so suppressing
  -- the write does not also suppress the report of it.
  e_r_addr    <= e_rh*DIM + e_rc;
  e_w_addr    <= e_wh*DIM + e_wc;
  e_wd_s      <= signed(e_wd);
  e_rd        <= std_logic_vector(e_rd_s);
  e_unit_wen  <= se_wen and not bsy;

  -- ================= the memories: ONE pair (NB_ENG 1) ====================
  -- The two instances exactly as they were; only the enclosing generate is new.
  gb1 : if NB_ENG = 1 generate
    -- The unit's read port is the store's, unconditionally.  It is only
    -- MEANINGFUL when the unit owns the store, and the assertion below is what
    -- says so; gating the data would hide the violation rather than report it.
    st_rdata <= m_rd;

    u_mem : entity work.gdn_state_mem
      generic map(VAL_HEADS => VAL_HEADS, DIM => DIM,
                  RECUR_LANES => RECUR_LANES, STYLE => STYLE,
                  WIDE => WIDE, WPB => MW_DW / WBITS)
      port map(clk => clk,
               r_en => m_re, r_head => m_rh, r_col => m_rc, r_grp => m_rg,
               r_data => m_rd,
               w_en => m_we, w_head => m_wh, w_col => m_wc, w_grp => m_wg,
               w_data => m_wd,
               -- the beat-wide port: the mantissa mover's, WIDE only
               ww_en => a_wwe, ww_beat => a_wwb, ww_data => a_wwd,
               wr_en => a_wre, wr_beat => a_wrb, wr_data => a_wrd);

    u_exp : entity work.gdn_exp_mem
      generic map(VAL_HEADS => VAL_HEADS, DIM => DIM, STYLE => EXP_STYLE,
                  WIDE => NWIDE, WPB => WPB_E)
      port map(clk => clk,
               -- `se_rdata` IS DRIVEN DIRECTLY BY THE INSTANCE, with no
               -- intermediate signal relaying it out.  Such a relay is free in
               -- hardware and is NOT free in a bench: it inserts a delta, and a
               -- testbench that checks a combinational read after a fixed
               -- number of `wait for 0 ns` then sees the PREVIOUS address.
               -- MEASURED here: 767 of 768 exponent bytes mismatched, every one
               -- shifted by exactly one entry, and the defect was in neither
               -- the memory nor the mover.
               r_head => se_rhead, r_col => se_rcol, r_data => se_rdata,
               w_en => e_unit_wen, w_head => se_whead,
               w_col => se_wcol, w_data => se_wdata,
               m_r_addr => e_r_addr, m_r_data => e_rd_s,
               m_w_en => e_we, m_w_addr => e_w_addr,
               m_w_data => e_wd_s,
               -- the beat-wide port: the exponent mover's, NWIDE only
               ww_en => e_wwe, ww_beat => e_wwb, ww_data => e_wwd,
               wr_en => e_wre, wr_beat => e_wrb, wr_data => e_wrd);

    stx_rdata <= (others => '0');
    sex_rdata <= (others => (others => '0'));
  end generate;

  -- ================= the memories: NB_ENG banks (lever H) ================
  -- Bank e is a gdn_state_mem and a gdn_exp_mem of G_ENG heads.  Its NARROW ports are
  -- engine e's (engine 0 on st_*/se_*, engine e on slot e-1 of stx_*/sex_*), with the
  -- global head made local; its WIDE ports are the movers', enabled only for the
  -- beats that are its own.  The wide READ data is chosen by a register holding the
  -- requested beat's bank, captured on the request edge, because the memories'
  -- wide read is one cycle: the mover collects the beat on the edge after.
  -- The narrow MOVER ports (m_*, the movers at WIDE false) cannot be live here
  -- (bad_engines_need_wide_movers), so they are tied off: m_rd and e_rd_s read zero.
  -- UNLIKE gb1, the exponent read here passes through relay signals (the global head,
  -- its local copy, serd), a few deltas in a bench and nothing in hardware.  Every
  -- consumer at NB_ENG > 1 (gdn_block, the mover benches) samples it on a clock edge;
  -- a bench that checks it after a fixed count of `wait for 0 ns` would not (see u_exp).
  gbn : if NB_ENG > 1 generate
    type wrd_t is array (0 to NB_ENG-1) of std_logic_vector(AXI_DW-1 downto 0);
    type mwrd_t is array (0 to NB_ENG-1) of std_logic_vector(MW_DW-1 downto 0);
    signal b_awrd : mwrd_t;
    signal b_ewrd : wrd_t;
    signal a_bsel_q, e_bsel_q : natural range 0 to NB_ENG-1 := 0;
    constant Z8 : signed(7 downto 0) := (others => '0');
  begin
    m_rd   <= (others => '0');
    e_rd_s <= (others => '0');
    a_wrd  <= b_awrd(a_bsel_q);
    e_wrd  <= b_ewrd(e_bsel_q);

    psel : process(clk) is
    begin
      if rising_edge(clk) then
        if a_wre = '1' then a_bsel_q <= bank_of(a_wrb, ST_BPB); end if;
        if e_wre = '1' then e_bsel_q <= bank_of(e_wrb, EX_BPB); end if;
      end if;
    end process;

    gbk : for e in 0 to NB_ENG-1 generate
      -- engine e's narrow ports, GLOBAL heads, before localising
      signal g_ren, g_wen, g_sewen : std_logic;
      signal g_rh, g_wh, g_serh, g_sewh : natural;
      signal g_rc, g_wc, g_serc, g_sewc : natural range 0 to DIM-1;
      signal g_rg, g_wg : natural range 0 to NBR-1;
      signal g_wd : std_logic_vector(WBITS-1 downto 0);
      signal g_sewd : signed(7 downto 0);
      -- the bank's own ports
      signal ren, wen, sewen : std_logic;
      signal rh, wh, serh, sewh : natural range 0 to G_ENG-1;
      signal rd : std_logic_vector(WBITS-1 downto 0);
      signal serd : signed(7 downto 0);
      signal wwe, wre, ewwe, ewre : std_logic;
      signal wwb, wrb : natural range 0 to ST_BPB-1;
      signal ewwb, ewrb : natural range 0 to EX_BPB-1;
    begin
      g0 : if e = 0 generate
        g_ren <= st_ren; g_rh <= st_rhead; g_rc <= st_rcol; g_rg <= st_rgrp;
        g_wen <= st_wen; g_wh <= st_whead; g_wc <= st_wcol; g_wg <= st_wgrp;
        g_wd  <= st_wdata;
        g_serh <= se_rhead; g_serc <= se_rcol;
        g_sewen <= se_wen; g_sewh <= se_whead; g_sewc <= se_wcol;
        g_sewd  <= se_wdata;
        st_rdata <= rd;
        se_rdata <= serd;
      end generate;
      gx : if e > 0 generate
        g_ren <= stx_ren(e-1); g_rh <= stx_rhead(e-1);
        g_rc  <= stx_rcol(e-1); g_rg <= stx_rgrp(e-1);
        g_wen <= stx_wen(e-1); g_wh <= stx_whead(e-1);
        g_wc  <= stx_wcol(e-1); g_wg <= stx_wgrp(e-1);
        g_wd  <= stx_wdata(e*WBITS-1 downto (e-1)*WBITS);
        g_serh <= sex_rhead(e-1); g_serc <= sex_rcol(e-1);
        g_sewen <= sex_wen(e-1); g_sewh <= sex_whead(e-1);
        g_sewc  <= sex_wcol(e-1); g_sewd <= sex_wdata(e-1);
        stx_rdata(e*WBITS-1 downto (e-1)*WBITS) <= rd;
        sex_rdata(e-1) <= serd;
      end generate;

      -- the unit owns the banks only while no mover does: the same gate the
      -- single pair has (m_* mux, e_unit_wen), and the guard reads the raw ports.
      ren   <= g_ren and not bsy;
      wen   <= g_wen and not bsy;
      sewen <= g_sewen and not bsy;
      rh    <= loc(g_rh, e*G_ENG, G_ENG);
      wh    <= loc(g_wh, e*G_ENG, G_ENG);
      serh  <= loc(g_serh, e*G_ENG, G_ENG);
      sewh  <= loc(g_sewh, e*G_ENG, G_ENG);

      wwe  <= a_wwe and inb(a_wwb, e*ST_BPB, ST_BPB);
      wre  <= a_wre and inb(a_wrb, e*ST_BPB, ST_BPB);
      wwb  <= loc(a_wwb, e*ST_BPB, ST_BPB);
      wrb  <= loc(a_wrb, e*ST_BPB, ST_BPB);
      ewwe <= e_wwe and inb(e_wwb, e*EX_BPB, EX_BPB);
      ewre <= e_wre and inb(e_wrb, e*EX_BPB, EX_BPB);
      ewwb <= loc(e_wwb, e*EX_BPB, EX_BPB);
      ewrb <= loc(e_wrb, e*EX_BPB, EX_BPB);

      u_memb : entity work.gdn_state_mem
        generic map(VAL_HEADS => G_ENG, DIM => DIM,
                    RECUR_LANES => RECUR_LANES, STYLE => STYLE,
                    WIDE => WIDE, WPB => MW_DW / WBITS)
        port map(clk => clk,
                 r_en => ren, r_head => rh, r_col => g_rc, r_grp => g_rg,
                 r_data => rd,
                 w_en => wen, w_head => wh, w_col => g_wc, w_grp => g_wg,
                 w_data => g_wd,
                 ww_en => wwe, ww_beat => wwb, ww_data => a_wwd,
                 wr_en => wre, wr_beat => wrb, wr_data => b_awrd(e));

      u_expb : entity work.gdn_exp_mem
        generic map(VAL_HEADS => G_ENG, DIM => DIM, STYLE => EXP_STYLE,
                    WIDE => NWIDE, WPB => WPB_E)
        port map(clk => clk,
                 r_head => serh, r_col => g_serc, r_data => serd,
                 w_en => sewen, w_head => sewh, w_col => g_sewc, w_data => g_sewd,
                 m_r_addr => 0, m_r_data => open,
                 m_w_en => '0', m_w_addr => 0, m_w_data => Z8,
                 ww_en => ewwe, ww_beat => ewwb, ww_data => e_wwd,
                 wr_en => ewre, wr_beat => ewrb, wr_data => b_ewrd(e));
    end generate;
  end generate;


  -- ================= the conv tap store =================================
  -- The write is GATED rather than muxed, the same as the exponent store's:
  -- gdn_conv_tap_mem has one write port and hands it to whichever of the two
  -- asserts, so suppressing the unit's while a mover owns the tier is what
  -- makes the ownership rule real.  The guard below reads the RAW `cvw_en`
  -- port, not this gated copy.
  cv_unit_wen <= cvw_en and not bsy;

  u_conv : entity work.gdn_conv_tap_mem
    generic map(KCONV => KCONV, CONV_LANES => CONV_LANES,
                KEY_CH => KEY_CH, VAL_CH => VAL_CH, STYLE => CONV_STYLE,
                WIDE => NWIDE, WPB => WPB_C)
    port map(clk => clk,
             r_seg => cv_seg, r_grp => cv_grp, r_x => cv_x,
             w_en => cv_unit_wen, w_seg => cvw_seg, w_grp => cvw_grp,
             w_data => cvw_data,
             tok_adv => tok_adv,
             -- `m_r_en` IS CONNECTED HERE and is left open on the other two
             -- stores, which is not an inconsistency: this memory is a SIMPLE
             -- dual port whose one read address is muxed between the unit and
             -- the mover, so it is `m_r_en` that hands the port over.  Leaving
             -- it open would give the mover the unit's address and read the
             -- wrong word every time.
             m_r_en => c_re, m_r_addr => c_ra, m_r_data => c_rd,
             m_w_en => c_we, m_w_addr => c_wa, m_w_data => c_wd,
             -- the beat-wide port: the conv tap mover's, NWIDE only
             ww_en => c_wwe, ww_beat => c_wwb, ww_data => c_wwd,
             wr_en => c_wre, wr_beat => c_wrb, wr_data => c_wrd);


  -- ================= the constants: weights, scalars, mover ==============
  -- Present only under CONST_EN.  The `else` arm ties every signal the rest
  -- of this architecture reads to a constant, so the disabled store is the
  -- store as it was with one unreachable sequencer state.
  gconst : if CONST_EN generate
    -- The mover's flat word address, split by REGION at one comparator.
    -- Words below CW_WORDS are weights and go to the memory unchanged; the
    -- rest are the scalar block.  The memory's address port is bounded at
    -- CW_WORDS-1, so an out-of-region word is clamped to 0 AND its enable
    -- is dropped, which is what keeps the clamp from ever writing.
    signal kw_we  : std_logic;
    signal kw_wa  : natural range 0 to CW_WORDS-1;

    -- TRACK BNARROW: the same region split, one BEAT at a time.  It is a
    -- beat comparison and not a word comparison, and `bad_cw_words_not_beat_
    -- aligned` above is what makes the two agree: a beat is wholly weights or
    -- wholly scalars, never both.
    signal kw_wwe : std_logic;
    signal kw_wwb : natural range 0 to CW_BEATS-1;

    type dt_arr_t is array (0 to VAL_HEADS-1) of std_logic_vector(15 downto 0);
    type nw_arr_t is array (0 to DIM-1)       of std_logic_vector(15 downto 0);
    type ex_arr_t is array (0 to 5)           of signed(7 downto 0);
    signal dt_m : dt_arr_t := (others => (others => '0'));
    signal a_m  : dt_arr_t := (others => (others => '0'));
    signal nw_m : nw_arr_t := (others => (others => '0'));
    signal ex_m : ex_arr_t := (others => (others => '0'));
  begin
    kw_we <= k_we when k_wa < CW_WORDS else '0';
    kw_wa <= k_wa when k_wa < CW_WORDS else 0;

    kw_wwe <= k_wwe when k_wwb < CW_BEATS else '0';
    kw_wwb <= k_wwb when k_wwb < CW_BEATS else 0;

    u_cw : entity work.gdn_conv_w_mem
      generic map(KCONV => KCONV, CONV_LANES => CONV_LANES,
                  KEY_CH => KEY_CH, VAL_CH => VAL_CH, STYLE => CONV_STYLE,
                  WIDE => NWIDE, WPB => WPB_C)
      port map(clk => clk,
               r_seg => cw_seg, r_grp => cw_grp, r_w => cw_w,
               m_w_en => kw_we, m_w_addr => kw_wa, m_w_data => k_wd,
               ww_en => kw_wwe, ww_beat => kw_wwb, ww_data => k_wwd);

    -- THE SCALAR BLOCK, a decoded register file.  One write per cycle from
    -- the mover, decoded on the offset within the block; the outputs are
    -- the registers themselves, so they are levels.  Nothing resets them:
    -- they are meaningless until a load has run, and a load writes every
    -- one of them.
    scal : process(clk) is
      variable si : natural range 0 to SB_WORDS-1;
    begin
      if rising_edge(clk) then
        if k_we = '1' and k_wa >= CW_WORDS then
          si := k_wa - CW_WORDS;
          if si < SB_A then
            dt_m(si - SB_DT) <= k_wd;
          elsif si < SB_NW then
            a_m(si - SB_A) <= k_wd;
          elsif si < SB_EXP then
            nw_m(si - SB_NW) <= k_wd;
          elsif si < SB_END then
            -- The LOW BYTE, signed.  The packer clamps to [-64, 63].
            ex_m(si - SB_EXP) <= signed(k_wd(7 downto 0));
          end if;
        end if;

        -- TRACK BNARROW: THE SAME DECODE, WPB_C WORDS AT ONCE.  The two
        -- branches are mutually exclusive by construction -- `k_we` is the
        -- mover's narrow write and is dead when NWIDE, `k_wwe` is its wide
        -- write and is dead when it is not -- so they are two ifs rather than
        -- an elsif, and neither needs to know about the other.
        --
        -- THE SCALAR BLOCK IS REGISTERS, NOT A MEMORY, so taking WPB_C words
        -- in one edge costs a WPB_C:1 data mux per register and no extra
        -- storage.  `q` is the loop constant, so `k_wwd`'s slice has STATIC
        -- bounds; only the destination index moves.
        if k_wwe = '1' and k_wwb >= CW_BEATS then
          for qw in 0 to WPB_C-1 loop
            si := (k_wwb - CW_BEATS)*WPB_C + qw;
            if si < SB_A then
              dt_m(si - SB_DT) <= k_wwd((qw+1)*16-1 downto qw*16);
            elsif si < SB_NW then
              a_m(si - SB_A) <= k_wwd((qw+1)*16-1 downto qw*16);
            elsif si < SB_EXP then
              nw_m(si - SB_NW) <= k_wwd((qw+1)*16-1 downto qw*16);
            elsif si < SB_END then
              ex_m(si - SB_EXP) <= signed(k_wwd(qw*16+7 downto qw*16));
            end if;
          end loop;
        end if;
      end if;
    end process;

    gdt : for h in 0 to VAL_HEADS-1 generate
      sc_dt_m((h+1)*16-1 downto h*16) <= dt_m(h);
      sc_a_m ((h+1)*16-1 downto h*16) <= a_m(h);
    end generate;
    gnw : for c in 0 to DIM-1 generate
      sn_w((c+1)*16-1 downto c*16) <= nw_m(c);
    end generate;
    gex : for s in 0 to 2 generate
      cw_exp((s+1)*8-1 downto s*8) <= std_logic_vector(ex_m(s));
    end generate;
    sc_dt_e <= ex_m(3);
    sc_a_e  <= ex_m(4);
    sn_exp  <= ex_m(5);

  else generate
    -- The stand-in-free constants: zeros.  Every signal the 4:1 and the
    -- sequencer read from this side is a constant, so the disabled leg
    -- costs nothing and the phase is unreachable.
    k_busy <= '0'; k_done <= '0'; k_err <= '0';
    k_we <= '0'; k_wa <= 0; k_wd <= (others => '0');
    k_arvalid <= '0'; k_rready <= '0';
    k_araddr <= (others => '0'); k_arlen <= (others => '0');
    k_arsize <= (others => '0'); k_arburst <= (others => '0');
    k_awvalid <= '0'; k_wvalid <= '0'; k_wlast <= '0'; k_bready <= '0';
    k_awaddr <= (others => '0'); k_awlen <= (others => '0');
    k_awsize <= (others => '0'); k_awburst <= (others => '0');
    k_wdata <= (others => '0'); k_wstrb <= (others => '0');

    cw_w    <= (others => '0');
    cw_exp  <= (others => '0');
    sc_dt_m <= (others => '0');
    sc_a_m  <= (others => '0');
    sn_w    <= (others => '0');
    sc_dt_e <= (others => '0');
    sc_a_e  <= (others => '0');
    sn_exp  <= (others => '0');
  end generate;

  -- SIMULATION ONLY.  A VHDL severity is a width in synthesis and not a
  -- check, so this catches the caller in a bench and not on the card.  It is
  -- still the right place for it: the violation is silent otherwise, and it
  -- produces a wrong number rather than a hang.
  -- synthesis translate_off
  guard : process(clk) is
  begin
    if rising_edge(clk) then
      if bsy = '1' and (st_ren = '1' or st_wen = '1' or se_wen = '1'
                        or cvw_en = '1'
                        or (NB_ENG > 1 and ((or stx_ren) = '1' or (or stx_wen) = '1'
                                            or (or sex_wen) = '1'))) then
        report "gdn_state_store: gdn_block accessed the recurrent state while "
             & "the HBM mover owned it.  A read here returns a mixture of "
             & "this layer and the previous one, and a write is lost.  Wait "
             & "for `busy` to fall before starting the unit."
          severity failure;
      end if;
      -- LEVER H: an engine strobing a head outside its own bank would be read from, or
      -- written to, head 0 of that bank (loc), silently.  Engine 0 is st_*, engine e
      -- slot e-1 of stx_*.
      if NB_ENG > 1 then
        assert not ((st_ren = '1' and st_rhead >= G_ENG)
                    or (st_wen = '1' and st_whead >= G_ENG)
                    or (se_wen = '1' and se_whead >= G_ENG))
          report "gdn_state_store: engine 0 strobed a head outside bank 0"
          severity failure;
        for e in 1 to NB_ENG-1 loop
          assert not ((stx_ren(e-1) = '1' and inb(stx_rhead(e-1), e*G_ENG, G_ENG) = '0')
                      or (stx_wen(e-1) = '1' and inb(stx_whead(e-1), e*G_ENG, G_ENG) = '0')
                      or (sex_wen(e-1) = '1' and inb(sex_whead(e-1), e*G_ENG, G_ENG) = '0'))
            report "gdn_state_store: engine " & integer'image(e)
                 & " strobed a head outside its bank"
            severity failure;
        end loop;
      end if;
    end if;
  end process;
  -- synthesis translate_on
end architecture;
