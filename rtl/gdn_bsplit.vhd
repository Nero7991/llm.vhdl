-- rtl/gdn_bsplit.vhd -- subsystem B split across three clocks (plan 2026-11-23-b-lanes-nwide
-- Task 15; spec 2.4, R26, R27, R29, R37).  `llama_top` instantiates it in `gb_split`
-- (B_CLK_SPLIT); `gb_real` keeps its text for the unsplit B, so this is a SEPARATE entity,
-- not a third arm of `gb_real`.  The generic and port lists are rtl/ooc_gdnadapt_top.vhd's
-- (sim/ooc_gdnadapt_extract.py's seam) verbatim, plus `b_aclk` and `b_bclk`.
--
-- THREE DOMAINS.
--   clk (clk_core)  the adapter: D's job handshake, the four region prefetches (qkv, beta,
--                   alpha, z), the y drain.  `gb_real`'s `bp` with its buffers moved out
--                   (R26): qkv_b, bet_b, alp_b and zbw are act_mem_dp memories written here
--                   by the same element loops and read on b_bclk; ybs is an act_mem_dp
--                   written on b_bclk and read here in S_DRAIN with one element of prefetch.
--   b_bclk (bclk)   gdn_block (NB_ENG => B_NB_ENG), gdn_job_seq, the store's memory side,
--                   and the capture sequencer (R27): on the crossed start it applies the
--                   sticky seq_rst / tok_adv flags first, then performs the three
--                   gdn_exp_capture handshakes (gb_real's S_CAPW/S_CAPR order), then starts
--                   gdn_job_seq and runs the z handshake and the y sink.
--   b_aclk (aclk_a) the store's four movers and the bst_* master (gdn_state_store with
--                   CLK_SPLIT => true, aclk => b_aclk).
--
-- THE CROSSINGS.
--   start   clk -> bclk, mv_tsync (srst = rst, drst = bxr = br2 or br3 or brst: the bclk
--           reset from its first synchronised sample through the end of its stretch).
--   done    bclk -> clk, mv_tsync (srst = brst, drst = xrr: rst held until brst has been
--           seen high and then low in clk).
--   store done (bst_done_i)  bclk -> clk, mv_tsync, the same resets as `done`.
--   store busy, store err, the lost-y flag  bclk -> clk, two-flop synchronisers (levels).
--   the five memories  act_mem_dp, one write clock and one read clock each.  Every write
--           on the source side completes before the toggle that hands the memory over.
--   QUASI-STATIC VALUES (raw, no synchroniser; each is written by its source only while
--   the destination does not read it, and read only after the toggle that follows the
--   write has crossed; the CDC allowed list of Tasks 20 and 21 needs one entry each):
--     clk -> bclk, sampled by bclk on the crossed start (C_IDLE):
--       j_layer, j_tk0, j_qexp(0..2), j_zexp, j_alpe, j_bete, j_srst, j_tadv
--     bclk -> clk, read by clk on the crossed done (S_XW):
--       byexp
--     llama_top inputs read raw on bclk (static on the card):
--       bst_state_base, bst_const_base (the store then crosses them raw again into aclk,
--       Task 14's M6 list)
--
-- RESETS (R29, rtl/mv4i_tcore.vhd's order).  ONE source, `rst` (clk_core).
--   bclk: br1..br3 synchronise it; brst is br3 stretched 8 bclk cycles.  brst resets the
--     block, gdn_job_seq, the capture sequencer, the store (its `rst`) and the done
--     crossings' source.  The start crossing's destination reset is bxr = br2 or br3 or brst
--     (fix round 1, review I1): rst clears the source toggle, which is itself a toggle edge
--     after an odd number of starts (the phantom start of rtl/mv4i_tcore.vhd RESETS), and the
--     destination must be in reset before that change can form a pulse.  brst alone was ONE
--     edge late: it rises after the 4th bclk edge following rst, the cleared toggle's pulse
--     forms at the 3rd edge after the clk edge that samples rst, so with one bclk edge inside
--     a one-cycle rst the pulse formed with drst still low (MEASURED by the reviewer: the
--     unmutated _rst row FAILED at RST_PULSE_AT 5; 16 of 80 bclk phases at 225 MHz).  br2 is
--     set by the 2nd bclk edge after rst rises and the pulse cannot form before the 3rd edge
--     after the toggle changes, which is later, so bxr is high when it is computed; br2, br3
--     and the stretched brst overlap, so bxr stays high until brst falls.  br1 is not used
--     (the first ASYNC_REG stage feeds nothing but br2).
--   CLOCK RATIO REQUIREMENTS (review M1).  A ONE-cycle clk_core reset is captured only if
--     bclk and aclk are FASTER than clk_core (br1 and b_nfx's ar1 must sample it), with
--     margin; the done crossings' hold and the arguments above assume the same.  Task 14's
--     constraint stands too: the store's save-FIFO reset order holds at bclk = aclk/2 (and at
--     450/200) and fails with aclk slower than bclk.  Every ratio this design is run at
--     (125/450/225, 125/450/200, 100/450/225) meets both.
--   clk: xrr = rst or xhold; xhold is set by rst and cleared only once brst, synchronised
--     into clk (bs1, bs2), has been seen high and then low.  xrr is the done crossings'
--     destination reset (so the phantom done of a cleared bclk toggle is swallowed: xrr is
--     high from the clk edge that takes rst, and the bclk toggles can only change at brst,
--     three or more clk edges later, so these crossings need no widening) and it
--     gates the start: S_XGO toggles only when xrr is low, so a start is never sent into a
--     bclk side that is still in reset.
--   aclk: NOTHING HERE, BY RULING (Task 15 ruling round): there is ONE aclk reset
--     synchroniser for the split B, and it is the store's.  gdn_state_store has no aclk-side
--     reset input (Task 14, review M7):
--     it synchronises its own `rst` (brst) into aclk (its ar1..ar3, arst) and orders its two
--     FIFOs' resets from that.  A second rst-to-aclk synchroniser in this entity would have
--     no flop to drive (every aclk flop is inside the store) or would compete with the
--     store's for the same flops, so the R29 aclk chain is the store's, fed from brst.
--     The chain to the movers is therefore rst -> 3 bclk + 8 bclk -> the store's 3 aclk + 8
--     aclk, all released in that order.
--
-- REFUSALS (elaboration, the out-of-range natural idiom): `bad_bsplit_needs_wide_movers`
-- (the split store requires B_NWIDE), `bad_bsplit_needs_state_axi` (the split has no flat
-- state memories: the store IS the state), `bad_bsplit_qkv_not_lane_aligned` (the qkv
-- memory is word-addressed in B_CONV_LANES elements, so each segment must be whole words).
--
-- NO HARDWARE.  RTL only.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.util_pkg.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;
use work.gdn_eng_pkg.all;

entity gdn_bsplit is
  generic(
    SHAPE       : shape_t  := mk_shape(QWEN35_9B, 1);
    MANT_W      : positive := 16;
    EXP_W       : positive := 16;
    EPOCH_W     : positive := 4;
    NVOP        : positive := 3;
    C_MAXPOS    : positive := 4;
    STRICT      : boolean  := true;
    B_BEHAV     : boolean  := false;
    B_SRC_REAL  : boolean  := false;
    -- SEAM REPAIR 2026-09-05.  `5f1db1a` put `gen_st_flat`/`gen_st_tier`
    -- inside `gb_real`, both guarded on this generic, and the seam was
    -- never updated.  Default FALSE selects `gen_st_flat`, which is what
    -- the previously committed extraction synthesised, so the -4.008 ns
    -- measurement stays comparable.
    B_STATE_AXI : boolean  := false;
    -- SEAM REPAIR 2026-09-20, AND IT IS THE SAME DEFECT AS THE ONE ABOVE.
    -- The B_CONST_HBM work of 2026-09-18 added a generic to `llama_top` and
    -- used it at six places INSIDE `gb_real`.  The body below is copied
    -- verbatim, so it picked those six references up; this generic clause is
    -- a hardcoded template, so the DECLARATION did not follow, and the
    -- extraction referenced an undeclared name.  `read_vhdl` accepts that
    -- silently and `synth_design` dies much later (MEASURED by TRACK
    -- LEVERCOST, which lost a run to it).  Default FALSE matches
    -- `llama_top`'s own default and keeps the extraction comparable with the
    -- previously committed measurements.
    --
    -- THIS IS NOW TWICE.  A generic added to `llama_top` and used inside
    -- `gb_real` is invisible to `--check`, which compares the body text only
    -- and never elaborates.  See the gdnstale note in sim/regress.sh.
    B_CONST_HBM : boolean  := false;
    B_CONV_LANES  : positive := 4;
    B_RECUR_LANES : positive := 4;
    B_RECUR_SLOTS : positive := 16;
    B_L2_LANES    : positive := 4;
    B_SILU_LANES  : positive := 8;
    B_RMS_LANES   : positive := 4;
    -- llama_top's B_NWIDE (plan 2026-11-23-b-lanes-nwide), read inside gb_real's
    -- gen_st_tier; default true as in llama_top.
    B_NWIDE       : boolean  := true;
    -- llama_top's B_NB_ENG (plan 2026-11-23-b-lanes-nwide Task 10), read inside gb_real
    -- (gdn_block, gdn_state_store, the z order); default 1 as in llama_top.
    B_NB_ENG      : positive := 1;
    -- Flattened-port widths.  Defaults cover the 9B region file
    -- (`region_max` is 12288 today, 17408 at 27B) and NREGION.
    AW          : positive := 16;
    RW          : positive := 8;
    -- A_MAXROWS OVERRIDE, 0 meaning "use region_max(SHAPE)".
    --
    -- It exists because the block declares `zb` and `yb` as process VARIABLES
    -- of `buf_t(0 to A_MAXROWS-1)`, and at the 9B shape that is 12,288 x 16
    -- bits EACH.  Synthesis of the extracted block at the default shape fails:
    --   ERROR: [Synth 8-3391] Unable to infer a block/distributed RAM for
    --   'gb_real.bp.zb_reg' because the memory pattern used is not supported
    -- and Vivado then terminates abnormally (signal 11).  This generic is the
    -- control that separates "the block is unsynthesisable" from "the block is
    -- unsynthesisable AT THIS SIZE", which are different findings.
    MAXROWS_OVR : natural := 0;
    -- THE B ADAPTER ON THE REGION FILE'S GROUP PORTS (plan 2026-12-02-jc-n1-levers Task 5;
    -- spec 2026-12-02-jc-next-fabric-lever-design section 3.2, lever 2).  llama_top's
    -- B_GRP_WIDE.  FALSE: `bp` reads one element a cycle over the element port, as before,
    -- and every bg_* output is a constant.  TRUE: q/k/v and z are read as LANES-element
    -- groups of R_QKV and R_Z at ONE group address (the group read port's two operand
    -- regions), beta with alpha the same way, and y is drained a group a cycle through the
    -- group write port.  Only clk_core logic changes: every bclk-side read face (the conv
    -- taps, the column refill, the scalars, z) sees the same memories at the same word
    -- widths, except u_my's word (LANES elements under the lever, written per element on
    -- bclk exactly as before).  LANES and GA_W are llama_top's.
    GRP_WIDE    : boolean  := false;
    LANES       : positive := 8;
    GA_W        : positive := 12;
    -- THE B BACKGROUND STATE MOVERS (plan 2026-12-02-jc-n2-b-movers; addendum
    -- docs/superpowers/specs/2026-12-02-jc-n2-b-movers-design.md; spec 2026-12-02-jc-next-
    -- fabric-lever-design section 3.1, lever 1).  llama_top's B_BG_MOVE.  FALSE: the job is
    -- load, run, refill, save, done, as before, and every new output is a constant.  TRUE:
    -- gdn_job_seq's BG (the job ends at the refill; the save of L and the prefetch of L+1
    -- run behind it), the capture sequencer arms on the JOB window, a start carrying a
    -- sequence reset or token advance while the background runs WAITS for it and raises the
    -- hazard flag, `bg_busy` reaches D for its token-end drain, and u_err_b carries the
    -- store's error and the hazard flag.
    BG_MOVE     : boolean  := false
  );
  port(
    clk : in std_logic;
    rst : in std_logic;

    -- D's job fields, and the unit handshake back to it
    job_issue    : in  std_logic;
    job_unit     : in  unsigned(2 downto 0);
    job_dst      : in  unsigned(7 downto 0);
    job_n_rows   : in  unsigned(31 downto 0);
    job_epoch    : in  unsigned(EPOCH_W-1 downto 0);
    job_ordinal  : in  unsigned(7 downto 0);
    u_ack_b      : in  std_logic;
    u_ready_b    : out std_logic;
    u_done_b     : out std_logic;
    u_err_b      : out std_logic;
    u_done_epoch_b : out std_logic_vector(EPOCH_W-1 downto 0);
    u_y_exp_b      : out std_logic_vector(EXP_W-1 downto 0);

    -- The region file's element ports, subsystem B's slot only.  THIS is the
    -- data movement.  Only slot U_B is brought out: the block drives no other.
    el_rdata  : in  signed(MANT_W-1 downto 0);
    ur_en_b   : out std_logic;
    ur_reg_b  : out std_logic_vector(RW-1 downto 0);
    ur_addr_b : out std_logic_vector(AW-1 downto 0);
    uw_en_b   : out std_logic;
    uw_reg_b  : out std_logic_vector(RW-1 downto 0);
    uw_addr_b : out std_logic_vector(AW-1 downto 0);
    uw_data_b : out std_logic_vector(MANT_W-1 downto 0);

    -- SEAM REPAIR 2026-09-05.  Four names cross `gb_real`'s boundary that
    -- this list did not carry.  Each direction was determined by READING
    -- llama_top, not by pattern: this script's own docstring records that a
    -- first automated pass got five such calls wrong.
    --   tok_done_i  llama_top:994  signal, READ    in the block  -> in
    --   tok_ack     llama_top:708  PORT in,  READ  in the block  -> in
    --   bst_done_i  llama_top:917  signal, WRITTEN at :4310      -> out
    --   bst_err_i   llama_top:917  signal, WRITTEN at :4311      -> out
    -- They are PORTS rather than local signals for the reason SSPORTS already
    -- states: a locally tied-off input lets synthesis trim the logic behind
    -- it, which would understate the area and flatter the timing.
    tok_done_i   : in  std_logic;
    tok_ack      : in  std_logic;
    bst_done_i   : out std_logic;
    bst_err_i    : out std_logic;

    -- ...AND THE OTHER 27.  Vivado reported FIVE undeclared names and I sized
    -- the first repair from that list; GHDL then named 27 more.  One tool's
    -- diagnostic is not the complete set.  These are `gen_st_tier`'s
    -- `gdn_state_store` port map (llama_top:4255-4300), which exists in the
    -- verbatim body in BOTH modes, so they belong here and not in SSPORTS.
    --
    -- Direction is read off the INSTANCE, not the name: a signal bound to a
    -- store OUTPUT (`r_arvalid => bst_arvalid_i`) is driven, hence `out`; one
    -- bound to a store INPUT (`r_arready => bst_arready`) is `in`.  Types are
    -- llama_top:788-816 and :917-926 verbatim.  None is read inside the
    -- block, so plain `out` is legal and no buffer/local pair is needed.
    bst_state_base : in  std_logic_vector(32 downto 0);
    -- SEAM REPAIR 2026-09-20 (TRACK GDNSYNTH), AND IT IS THE THIRD INSTANCE
    -- OF ONE DEFECT, ONE CLASS OVER.  The same B_CONST_HBM commit of
    -- 2026-09-18 that added a GENERIC also added this PORT to `llama_top`
    -- (`llama_top:972`) and used it inside `gb_real` at the `gdn_state_store`
    -- port map.  IPSYNC repaired the generic and added a closure check for
    -- generics; this name is a PORT, the check's regex excludes ports by
    -- construction, so the extraction still did not synthesise.  MEASURED on
    -- the BC-250: `ERROR: [Synth 8-36] 'bst_const_base' is not declared
    -- [rtl/ooc_gdnadapt_top.vhd:677]`.  Type is `llama_top:972` verbatim
    -- minus its default, matching `bst_state_base` directly above.
    bst_const_base : in  std_logic_vector(32 downto 0);
    bst_arready    : in  std_logic;
    bst_rvalid     : in  std_logic;
    -- SEAM REPAIR 2026-09-23 (plan Task 2), the FOURTH instance of the class
    -- above.  `llama_top` now puts a read mux (`gnm`, NORM_HBM) between the
    -- store and `bst_*`, so the store's port map binds `r_arready` and
    -- `r_rvalid` to these two, declared at llama_top's architecture level.
    -- Without NORM_HBM they are `bst_arready`/`bst_rvalid` through `gnp`, so
    -- this OOC top is the same design with the wire moved to its boundary.
    sst_arready    : in  std_logic;
    sst_rvalid     : in  std_logic;
    bst_rdata      : in  std_logic_vector(255 downto 0);
    bst_rlast      : in  std_logic;
    bst_rresp      : in  std_logic_vector(1 downto 0);
    bst_awready    : in  std_logic;
    bst_wready     : in  std_logic;
    bst_bvalid     : in  std_logic;
    bst_bresp      : in  std_logic_vector(1 downto 0);
    bst_busy_i     : out std_logic;
    bst_arvalid_i  : out std_logic;
    bst_araddr_i   : out std_logic_vector(32 downto 0);
    bst_arlen_i    : out std_logic_vector(7 downto 0);
    bst_arsize_i   : out std_logic_vector(2 downto 0);
    bst_arburst_i  : out std_logic_vector(1 downto 0);
    bst_rready_i   : out std_logic;
    bst_awvalid_i  : out std_logic;
    bst_awaddr_i   : out std_logic_vector(32 downto 0);
    bst_awlen_i    : out std_logic_vector(7 downto 0);
    bst_awsize_i   : out std_logic_vector(2 downto 0);
    bst_awburst_i  : out std_logic_vector(1 downto 0);
    bst_wvalid_i   : out std_logic;
    bst_wdata_i    : out std_logic_vector(255 downto 0);
    bst_wstrb_i    : out std_logic_vector(31 downto 0);
    bst_wlast_i    : out std_logic;
    bst_bready_i   : out std_logic;

    -- B's own exponent plumbing and the token position
    b_seq_rst    : in  std_logic;
    exp_rd_data  : in  signed(EXP_W-1 downto 0);
    exp_rd_valid : in  std_logic;
    qkv_exp_0    : in  signed(7 downto 0);
    qkv_exp_1    : in  signed(7 downto 0);
    qkv_exp_2    : in  signed(7 downto 0);
    tok_pos      : in  natural range 0 to C_MAXPOS-1;
    b_exp_region : out unsigned(7 downto 0);
    b_exp_seg    : out unsigned(1 downto 0);
    f_lost_b     : out std_logic;

    -- ---- GRP_WIDE: the group faces (constants when GRP_WIDE is false) ----
    -- read: ONE group address, two operand regions; data two edges after the request, as
    -- the element port's.  write: one region, LANES lanes, per-lane enables.
    bg_ren       : out std_logic;
    bg_rega      : out unsigned(7 downto 0);
    bg_regb      : out unsigned(7 downto 0);
    bg_raddr     : out unsigned(GA_W-1 downto 0);
    bg_xdata     : in  std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    bg_edata     : in  std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    bg_we        : out std_logic;
    bg_wreg      : out unsigned(7 downto 0);
    bg_waddr     : out unsigned(GA_W-1 downto 0);
    bg_wbe       : out std_logic_vector(LANES-1 downto 0);
    bg_wdata     : out std_logic_vector(LANES*MANT_W-1 downto 0);

    -- ---- the split's two clocks (not in ooc_gdnadapt's seam) ----
    -- b_aclk: aclk_a, the store's movers and the bst_* master.  b_bclk: bclk, the block.
    b_aclk       : in  std_logic;
    b_bclk       : in  std_logic;

    -- ---- BG_MOVE (constants otherwise) ----
    -- bg_busy: gdn_job_seq's whole window (job AND background), on clk through two
    -- ASYNC_REG flops from a bclk register.  It rises within a few cycles of the start, long
    -- before the job's done, and falls only after the save and the prefetch, so the
    -- synchroniser's latency only ever delays its fall.  st_ar_hold / st_aw_hold: the
    -- movers' yield, on b_aclk (gdn_state_store's ar_hold / aw_hold).
    bg_busy      : out std_logic;
    st_ar_hold   : in  std_logic := '0';
    st_aw_hold   : in  std_logic := '0'
  );
end entity;

architecture rtl of gdn_bsplit is
  constant KH   : positive := SHAPE.key_heads;
  constant VH   : positive := SHAPE.val_heads;
  constant DM   : positive := SHAPE.head_dim;
  constant KC   : positive := SHAPE.conv_kernel;
  constant NLY  : positive := n_gdn_blocks(SHAPE);
  constant NBR  : positive := DM / B_RECUR_LANES;
  constant QKVN : positive := qkv_dim(SHAPE);
  constant CL   : positive := B_CONV_LANES;
  constant NY   : positive := VH*DM;          -- y and z elements per job

  -- ---- refusals ----------------------------------------------------------------------
  constant bad_bsplit_needs_wide_movers : natural := 0 - boolean'pos(not B_NWIDE);
  constant bad_bsplit_needs_state_axi   : natural := 0 - boolean'pos(not B_STATE_AXI);
  constant bad_bsplit_qkv_not_lane_aligned : natural
         := 0 - boolean'pos(((KH*DM) mod CL) /= 0 or ((VH*DM) mod CL) /= 0);

  -- GRP_WIDE's geometry.  QGL: elements per qkv memory write -- the conv lane count, capped
  -- at LANES (ruling in the n1 ledger, Fable Q1: the qkv words stay CL elements so no bclk
  -- read face changes; at CL 4 a region group feeds two writes).  SUB: writes per group.
  -- ZGL: z elements per write (u_mz's word is DM elements).  YBLK: u_my's word.
  function pick(c : boolean; a, b : positive) return positive is
  begin
    if c then return a; end if;
    return b;
  end function;
  constant QGL  : positive := pick(GRP_WIDE, minimum(CL, LANES), 1);
  constant SUB  : positive := LANES / QGL;
  constant ZGL  : positive := pick(GRP_WIDE, LANES, 1);
  constant YBLK : positive := pick(GRP_WIDE, LANES, 1);
  constant QG   : positive := (QKVN + LANES - 1) / LANES;  -- qkv groups
  constant ZG   : positive := (VH*DM + LANES - 1) / LANES; -- z groups
  constant YW   : positive := (VH*DM + YBLK - 1) / YBLK;   -- y words
  -- the lever's pins, against the configuration asked for (CHK_SWG_WIDE's idiom): the
  -- qkv write must nest in both the group and the qkv word; z is paired with qkv so it may
  -- not be longer; z groups must not straddle u_mz's DM-element word; the stand-in arm
  -- (B_SRC_REAL false) reads only z and has no group path.
  constant bad_bwide_lane_nest : natural
         := 0 - boolean'pos(GRP_WIDE) * ((LANES mod minimum(CL, LANES)) + (CL mod minimum(CL, LANES)));
  constant bad_bwide_z_longer_than_qkv : natural
         := 0 - boolean'pos(GRP_WIDE and VH*DM > QKVN);
  constant bad_bwide_z_word : natural := 0 - boolean'pos(GRP_WIDE) * (DM mod LANES);
  constant bad_bwide_needs_src_real : natural := 0 - boolean'pos(GRP_WIDE and not B_SRC_REAL);

  constant QW  : positive := QKVN / CL;        -- qkv words of CL elements
  constant QB1 : natural  := (KH*DM) / CL;     -- first word of segment k
  constant QB2 : natural  := (2*KH*DM) / CL;   -- first word of segment v

  -- ---- the store's geometry: gb_real's derivation, verbatim ---------------------------
  function min4(a, b, c, d : natural) return natural is
    variable m : natural := a;
  begin
    if b < m then m := b; end if;
    if c < m then m := c; end if;
    if d < m then m := d; end if;
    return m;
  end function;
  constant BST_MANT_B : natural := VH*DM*DM*2;
  constant BST_EXP_B  : natural := VH*DM;
  constant BST_CONV_B : natural := (KC-1)*qkv_dim(SHAPE)*2;
  constant BST_MAXB   : natural := min4(16, BST_MANT_B/32,
                                        BST_EXP_B/32, BST_CONV_B/32);
  constant BST_CNST_B : natural := KC*qkv_dim(SHAPE)*2 + 512;

  -- gb_real's stand-in stimulus, verbatim (used when B_SRC_REAL / B_CONST_HBM are false).
  function m12(a, b : integer) return signed is
    variable x : unsigned(31 downto 0);
    variable t : unsigned(63 downto 0);
  begin
    t := to_unsigned(a mod 1048576, 32) * to_unsigned(1103515245, 32);
    x := t(31 downto 0) + to_unsigned((b mod 100000) * 12345, 32);
    x := x xor shift_right(x, 15);
    t := x * to_unsigned(668265261, 32);
    x := t(31 downto 0);
    x := x xor shift_right(x, 13);
    return to_signed(to_integer(x(11 downto 0)) - 2048, 16);
  end function;

  type qexp_t is array (0 to 2) of signed(7 downto 0);

  -- u_my's word as a LANES-lane group.  A function and not a slice: with GRP_WIDE false the
  -- word is ONE element and a LANES-wide slice of it would be out of range in text that is
  -- never executed, which a synthesis front end may still refuse.
  function ygrp(v : std_logic_vector) return std_logic_vector is
    variable r : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    variable t : std_logic_vector(v'length-1 downto 0) := v;
  begin
    for i in 0 to LANES*MANT_W-1 loop
      if i < v'length then r(i) := t(i); end if;
    end loop;
    return r;
  end function;

  -- address widths of the five memories
  constant AW_Q  : natural := clog2(QKVN);     -- qkv element write address
  constant RW_Q  : natural := clog2(QW);       -- qkv word read address
  constant AW_V  : natural := clog2(VH);       -- alpha/beta (one element per word)
  constant AW_Y  : natural := clog2(NY);       -- z element write, y element both ports
  constant AW_YR : natural := clog2(YW);       -- y word read (AW_Y when YBLK is 1)

  -- ================= clk (clk_core): the adapter ======================================
  signal rdy  : std_logic := '1';
  signal dn   : std_logic := '0';
  signal ep   : unsigned(EPOCH_W-1 downto 0) := (others => '0');
  signal yexp : signed(EXP_W-1 downto 0) := (others => '0');
  signal job_b : std_logic;
  signal ur_en_l, uw_en_l : std_logic := '0';
  signal ur_reg_l, ur_addr_l, uw_reg_l, uw_addr_l : natural := 0;
  signal uw_data_l : signed(MANT_W-1 downto 0) := (others => '0');
  signal exp_reg_l : unsigned(7 downto 0) := (others => '0');
  signal exp_seg_l : unsigned(1 downto 0) := "00";
  signal c_layer : integer range 0 to NLY-1 := 0;
  signal bet_e, alp_e, z_exp_c : signed(7 downto 0) := to_signed(12, 8);
  -- the element write bus into the four clk-written memories
  signal m_we_q, m_we_b, m_we_a, m_we_z : std_logic := '0';
  signal m_addr : natural range 0 to QKVN + NY := 0;
  signal m_data : std_logic_vector(15 downto 0) := (others => '0');
  signal mq_wa : std_logic_vector(AW_Q-1 downto 0);
  signal mv_wa : std_logic_vector(AW_V-1 downto 0);
  signal mz_wa : std_logic_vector(AW_Y-1 downto 0);
  -- the job values, held from the start toggle to the next (quasi-static into bclk)
  signal j_layer : integer range 0 to NLY-1 := 0;
  signal j_tk0, j_srst, j_tadv : std_logic := '0';
  signal j_qexp : qexp_t := (others => (others => '0'));
  signal j_zexp, j_alpe, j_bete : signed(7 downto 0) := to_signed(12, 8);
  -- sticky: b_seq_rst and the token advance, carried to bclk with the next start
  signal f_srst, f_tadv : std_logic := '0';
  signal x_go_p : std_logic := '0';
  signal x_dn   : std_logic;
  -- the y drain's read address (one element of prefetch)
  signal yra : natural range 0 to NY-1 := 0;
  signal yra_v : std_logic_vector(AW_YR-1 downto 0);
  signal yrd : std_logic_vector(YBLK*16-1 downto 0);
  -- GRP_WIDE: the group faces' registers and the memories' group writes
  signal bg_ren_l, bg_we_l : std_logic := '0';
  signal bg_rega_l, bg_regb_l, bg_wreg_l : unsigned(7 downto 0) := (others => '0');
  signal bg_raddr_l, bg_waddr_l : unsigned(GA_W-1 downto 0) := (others => '0');
  signal bg_wbe_l   : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal bg_wdata_l : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
  signal mq_we : std_logic;
  signal mq_gwe, mz_gwe, mb_gwe, ma_gwe : std_logic := '0';
  signal mq_gaddr, mz_gaddr, mb_gaddr, ma_gaddr : std_logic_vector(15 downto 0)
         := (others => '0');
  signal mq_gdata : std_logic_vector(QGL*16-1 downto 0) := (others => '0');
  signal mz_gdata : std_logic_vector(ZGL*16-1 downto 0) := (others => '0');
  signal mz_gbe   : std_logic_vector(ZGL-1 downto 0) := (others => '0');
  signal mb_gdata, ma_gdata : std_logic_vector(15 downto 0) := (others => '0');
  -- (constants as signals: GHDL 1.0 mcode dies, trans.adb:553, on an aggregate actual)
  signal mq_gbe : std_logic_vector(QGL-1 downto 0) := (others => '1');
  signal one_be : std_logic_vector(0 downto 0) := "1";
  -- resets and level synchronisers into clk
  signal bs1, bs2 : std_logic := '1';
  signal xhold : std_logic := '1';
  signal xseen : std_logic := '0';
  signal xrr   : std_logic;
  signal sb1, sb2, se1, se2, sl1, sl2 : std_logic := '0';
  signal f_lost_q : std_logic := '0';
  -- BG_MOVE: the background window and the hazard flag, into clk
  signal sg1, sg2, sh1, sh2 : std_logic := '0';

  -- ================= b_bclk: the block, the sequencers, the store's memory side =======
  signal br1, br2, br3 : std_logic := '1';
  signal brst : std_logic := '1';
  signal bcnt : natural range 0 to 8 := 8;
  signal bxr  : std_logic;
  signal x_go : std_logic;
  signal bj_layer : integer range 0 to NLY-1 := 0;
  signal bj_tk0 : std_logic := '0';
  signal bj_qexp : qexp_t := (others => (others => '0'));
  signal bj_zexp, bj_alpe, bj_bete : signed(7 downto 0) := to_signed(12, 8);
  signal b_srst_p, b_tadv_p, bdone_p : std_logic := '0';
  signal byexp : signed(7 downto 0) := (others => '0');
  signal b_lost : std_logic := '0';
  signal ycnt_s : natural := 0;
  signal y_we : std_logic;
  signal yw_a : std_logic_vector(AW_Y-1 downto 0);
  signal zra : natural range 0 to VH-1 := 0;
  signal zra_v : std_logic_vector(clog2(VH)-1 downto 0);
  signal zrd : std_logic_vector(DM*16-1 downto 0);
  signal cv_wa, q_wa : natural range 0 to QW-1;
  signal cv_wa_v, q_wa_v : std_logic_vector(RW_Q-1 downto 0);
  signal cv_oob_n, q_oob_n, cvq_oob, q_oob : std_logic := '0';
  signal qrd_cv, qrd_q : std_logic_vector(CL*16-1 downto 0);
  signal sc_head_v : std_logic_vector(AW_V-1 downto 0);
  signal alrd, berd : std_logic_vector(15 downto 0);
  signal st_busy_b : std_logic;

  signal b_start, b_busy, b_done, b_tk0 : std_logic := '0';
  signal cap_req, cap_ready : std_logic := '0';
  signal cap_layer : integer range 0 to NLY-1 := 0;
  signal cap_seg   : integer range 0 to 2 := 0;
  signal cap_exp   : signed(7 downto 0) := (others => '0');

  signal cv_seg   : integer range 0 to 2;
  signal cv_ren   : std_logic;
  signal cv_grp   : integer range 0 to (VH*DM)/B_CONV_LANES-1;
  signal cv_x, cv_w : std_logic_vector(KC*B_CONV_LANES*16-1 downto 0);
  signal cv_cw_exp  : signed(7 downto 0);
  signal st_cv_x : std_logic_vector((KC-1)*B_CONV_LANES*16-1 downto 0)
                 := (others => '0');
  signal cv_taken, eseg_taken : std_logic;
  signal cvq_seg : integer range 0 to 2 := 0;
  signal cvq_grp : integer range 0 to (VH*DM)/B_CONV_LANES-1 := 0;

  signal sc_head : integer range 0 to VH-1;
  signal sc_head_q : integer range 0 to VH-1 := 0;
  signal sc_al_m, sc_dt_m, sc_a_m, sc_b_m : signed(15 downto 0);
  signal sc_al_e, sc_dt_e, sc_a_e, sc_b_e : signed(7 downto 0);
  signal sc_taken : std_logic;

  signal st_ren, st_wen : std_logic;
  signal st_rhead, st_whead : integer range 0 to VH-1;
  signal st_rcol, st_wcol : integer range 0 to DM-1;
  signal st_rgrp, st_wgrp : integer range 0 to NBR-1;
  signal st_rdata, st_wdata
       : std_logic_vector(B_RECUR_LANES*16-1 downto 0);
  signal se_rhead, se_whead : integer range 0 to VH-1;
  signal se_rcol, se_wcol : integer range 0 to DM-1;
  signal se_rdata, se_wdata : signed(7 downto 0);
  signal se_wen : std_logic;
  signal stx_ren, stx_wen, sex_wen : std_logic_vector(eng_nx(B_NB_ENG)-1 downto 0);
  signal stx_rhead, stx_rcol, stx_rgrp, stx_whead, stx_wcol, stx_wgrp,
         sex_rhead, sex_rcol, sex_whead, sex_wcol : nat_arr(0 to eng_nx(B_NB_ENG)-1);
  signal stx_rdata, stx_wdata : std_logic_vector(eng_nx(B_NB_ENG)*B_RECUR_LANES*16-1 downto 0);
  signal sex_rdata, sex_wdata : s8_arr(0 to eng_nx(B_NB_ENG)-1);

  signal st_cw_w   : std_logic_vector(KC*B_CONV_LANES*16-1 downto 0)
                   := (others => '0');
  signal st_cw_exp : std_logic_vector(3*8-1 downto 0) := (others => '0');
  signal st_dt_m, st_a_m : std_logic_vector(VH*16-1 downto 0)
                   := (others => '0');
  signal st_sn_w   : std_logic_vector(DM*16-1 downto 0) := (others => '0');
  signal st_dt_e, st_a_e, st_sn_e : signed(7 downto 0) := (others => '0');

  signal gb_start : std_logic;
  signal js_b_start, js_busy, js_done, js_err : std_logic := '0';
  -- BG_MOVE: the job window, the tag clear, the start's class, the registered window and
  -- the hazard flag (bclk)
  signal js_jbusy, js_inval, js_take : std_logic := '0';
  signal js_oc : std_logic_vector(1 downto 0);
  signal bgb_r, b_hz : std_logic := '0';
  signal js_ld, js_sv : std_logic := '0';
  signal js_layer : integer range 0 to NLY-1 := 0;
  signal js_cvw_en : std_logic := '0';
  signal js_cvw_seg : integer range 0 to 2 := 0;
  signal js_cvw_grp : natural range 0 to (VH*DM)/B_CONV_LANES-1 := 0;
  signal js_cvw_data : std_logic_vector(B_CONV_LANES*16-1 downto 0) := (others => '0');
  signal js_q_seg : integer range 0 to 2 := 0;
  signal js_q_grp : natural range 0 to (VH*DM)/B_CONV_LANES-1 := 0;
  signal js_q_data : std_logic_vector(B_CONV_LANES*16-1 downto 0) := (others => '0');

  signal w_mant : std_logic_vector(DM*16-1 downto 0);
  signal w_exp  : integer := 12;
  signal w_taken : std_logic;

  signal z_mant : std_logic_vector(DM*16-1 downto 0) := (others => '0');
  signal z_valid : std_logic := '0';
  signal z_ready : std_logic;

  signal y_valid, y_last : std_logic;
  signal y_mant : signed(15 downto 0);
  signal b_yexp : signed(7 downto 0);

  attribute async_reg : string;
  attribute async_reg of br1 : signal is "TRUE";
  attribute async_reg of br2 : signal is "TRUE";
  attribute async_reg of bs1 : signal is "TRUE";
  attribute async_reg of bs2 : signal is "TRUE";
  attribute async_reg of sb1 : signal is "TRUE";
  attribute async_reg of sb2 : signal is "TRUE";
  attribute async_reg of se1 : signal is "TRUE";
  attribute async_reg of se2 : signal is "TRUE";
  attribute async_reg of sl1 : signal is "TRUE";
  attribute async_reg of sl2 : signal is "TRUE";
  attribute async_reg of sg1 : signal is "TRUE";
  attribute async_reg of sg2 : signal is "TRUE";
  attribute async_reg of sh1 : signal is "TRUE";
  attribute async_reg of sh2 : signal is "TRUE";
begin
  -- ==== the seam, flattened as rtl/ooc_gdnadapt_top.vhd flattens it ===================
  job_b <= job_issue when to_integer(job_unit) = U_B else '0';
  u_ready_b      <= rdy;
  u_done_b       <= dn;
  -- BG_MOVE: the store's error (sticky in the store, synchronised: se2) and the hazard flag
  -- (sh2).  D captures u_err at a B job's done (ERR_UNIT), and reads bg_err at its token-end
  -- drain (llama_top).  FALSE: tied low, as before (a store error never reached D).
  u_err_b        <= (se2 or sh2) when BG_MOVE else '0';
  bg_busy        <= sg2 when BG_MOVE else '0';
  u_done_epoch_b <= std_logic_vector(ep);
  u_y_exp_b      <= std_logic_vector(yexp);
  ur_en_b   <= ur_en_l;
  ur_reg_b  <= std_logic_vector(to_unsigned(ur_reg_l, RW));
  ur_addr_b <= std_logic_vector(to_unsigned(ur_addr_l, AW));
  uw_en_b   <= uw_en_l;
  uw_reg_b  <= std_logic_vector(to_unsigned(uw_reg_l, RW));
  uw_addr_b <= std_logic_vector(to_unsigned(uw_addr_l, AW));
  uw_data_b <= std_logic_vector(uw_data_l);
  b_exp_region <= exp_reg_l;
  b_exp_seg    <= exp_seg_l;
  f_lost_b     <= f_lost_q;
  bg_ren   <= bg_ren_l;
  bg_rega  <= bg_rega_l;
  bg_regb  <= bg_regb_l;
  bg_raddr <= bg_raddr_l;
  bg_we    <= bg_we_l;
  bg_wreg  <= bg_wreg_l;
  bg_waddr <= bg_waddr_l;
  bg_wbe   <= bg_wbe_l;
  bg_wdata <= bg_wdata_l;

  -- ==== resets ========================================================================
  brp : process(b_bclk) is
  begin
    if rising_edge(b_bclk) then
      br1 <= rst; br2 <= br1; br3 <= br2;
      if br3 = '1' then
        bcnt <= 8; brst <= '1';
      elsif bcnt > 0 then
        bcnt <= bcnt - 1; brst <= '1';
      else
        brst <= '0';
      end if;
    end if;
  end process;

  xrp : process(clk) is
  begin
    if rising_edge(clk) then
      bs1 <= brst; bs2 <= bs1;
      if rst = '1' then
        xhold <= '1'; xseen <= '0';
      elsif xhold = '1' then
        if bs2 = '1' then
          xseen <= '1';
        elsif xseen = '1' then
          xhold <= '0';
        end if;
      end if;
      -- the bclk levels: store busy and err, and the lost-y flag (sticky, as gb_real's)
      sb1 <= st_busy_b; sb2 <= sb1;
      se1 <= js_err;    se2 <= se1;
      sl1 <= b_lost;    sl2 <= sl1;
      if sl2 = '1' then f_lost_q <= '1'; end if;
      sg1 <= bgb_r;     sg2 <= sg1;
      sh1 <= b_hz;      sh2 <= sh1;
    end if;
  end process;
  xrr <= rst or xhold;
  bst_busy_i <= sb2;
  bst_err_i  <= se2;

  -- ==== the crossings =================================================================
  bxr <= br2 or br3 or brst;
  u_tgo : entity work.mv_tsync
    port map(sclk => clk, srst => rst, s_pulse => x_go_p,
             dclk => b_bclk, drst => bxr, d_pulse => x_go);
  u_tdn : entity work.mv_tsync
    port map(sclk => b_bclk, srst => brst, s_pulse => bdone_p,
             dclk => clk, drst => xrr, d_pulse => x_dn);
  u_tsd : entity work.mv_tsync
    port map(sclk => b_bclk, srst => brst, s_pulse => js_done,
             dclk => clk, drst => xrr, d_pulse => bst_done_i);

  -- synthesis translate_off
  -- THE START CROSSING'S ORDER, checked at the level of the thing (as gdn_bxfer's rck).  A
  -- crossed start must never arrive while the bclk side is held in its reset.  The crossing's
  -- destination reset bxr covers every edge from br2 through the end of brst's stretch, so
  -- x_go = '1' needs bxr low on the edge before, and then brst cannot be high on this one: an
  -- invariant of the design at every phase.  It fires when the destination is released
  -- before the source's cleared toggle has crossed (the phantom start of rtl/mv4i_tcore.vhd
  -- RESETS), which the capture sequencer would otherwise absorb silently (plan
  -- 2026-11-23-b-lanes-nwide Task 15 ruling, mutant RR1).  WITHDRAWN (fix round 1): the
  -- ruling round's claim that this "cannot fire" with drst = brst; it did, at some phases.
  sck : process(b_bclk) is
  begin
    if rising_edge(b_bclk) then
      assert not (x_go = '1' and brst = '1')
        report "gdn_bsplit: start arrived while the bclk side is held in reset"
        severity failure;
    end if;
  end process;
  -- synthesis translate_on

  -- ==== the five memories =============================================================
  mq_wa <= std_logic_vector(to_unsigned(m_addr mod 2**AW_Q, AW_Q));
  mv_wa <= std_logic_vector(to_unsigned(m_addr mod 2**AW_V, AW_V));
  mz_wa <= std_logic_vector(to_unsigned(m_addr mod 2**AW_Y, AW_Y));

  -- qkv, read by the conv tap face (cv_seg/cv_grp: the address registered by the memory
  -- on the edge cvq_* are, data the cycle after, as cvaddr_p/cvdata_p gave) ...
  -- (GRP_WIDE: written QGL elements a cycle through the group port; the element write is
  -- held at '0' by construction, so act_mem_dp's one-writer rule holds structurally.)
  mq_we <= m_we_q when not GRP_WIDE else '0';
  u_mq_cv : entity work.act_mem_dp
    generic map(ELEMS => QKVN, BLK => CL, W => 16, GL => QGL)
    port map(wclk => clk, we => mq_we, waddr => mq_wa, wdata => m_data,
             gwe => mq_gwe, gaddr => mq_gaddr, gdata => mq_gdata, gbe => mq_gbe,
             rclk => b_bclk, rbaddr => cv_wa_v, rdata => qrd_cv);
  -- ... and by gdn_job_seq's column refill (q_seg/q_grp: registered data, as qcol_p gave).
  -- Two copies with one reader each: one read site per memory keeps it a BRAM template.
  u_mq_q : entity work.act_mem_dp
    generic map(ELEMS => QKVN, BLK => CL, W => 16, GL => QGL)
    port map(wclk => clk, we => mq_we, waddr => mq_wa, wdata => m_data,
             gwe => mq_gwe, gaddr => mq_gaddr, gdata => mq_gdata, gbe => mq_gbe,
             rclk => b_bclk, rbaddr => q_wa_v, rdata => qrd_q);
  -- beta and alpha, read at sc_head (data the cycle after, as scq/scdrv gave).
  u_mb : entity work.act_mem_dp
    generic map(ELEMS => VH, BLK => 1, W => 16, GL => 1)
    port map(wclk => clk, we => m_we_b, waddr => mv_wa, wdata => m_data,
             gwe => mb_gwe, gaddr => mb_gaddr, gdata => mb_gdata, gbe => one_be,
             rclk => b_bclk, rbaddr => sc_head_v, rdata => berd);
  u_ma : entity work.act_mem_dp
    generic map(ELEMS => VH, BLK => 1, W => 16, GL => 1)
    port map(wclk => clk, we => m_we_a, waddr => mv_wa, wdata => m_data,
             gwe => ma_gwe, gaddr => ma_gaddr, gdata => ma_gdata, gbe => one_be,
             rclk => b_bclk, rbaddr => sc_head_v, rdata => alrd);
  -- z, one word of DM elements per value head (gb_real's zbw).
  u_mz : entity work.act_mem_dp
    generic map(ELEMS => NY, BLK => DM, W => 16, GL => ZGL)
    port map(wclk => clk, we => m_we_z, waddr => mz_wa, wdata => m_data,
             gwe => mz_gwe, gaddr => mz_gaddr, gdata => mz_gdata, gbe => mz_gbe,
             rclk => b_bclk, rbaddr => zra_v, rdata => zrd);
  -- y, written by the block's un-refusable stream, drained on clk (gb_real's ybs).
  -- (GRP_WIDE: a word of LANES elements, so the drain reads a whole group a cycle; the
  -- bclk side still writes one element per y_valid through the element port.)
  u_my : entity work.act_mem_dp
    generic map(ELEMS => NY, BLK => YBLK, W => 16, GL => 1)
    port map(wclk => b_bclk, we => y_we, waddr => yw_a, wdata => std_logic_vector(y_mant),
             rclk => clk, rbaddr => yra_v, rdata => yrd);

  sc_head_v <= std_logic_vector(to_unsigned(sc_head, AW_V));
  zra_v     <= std_logic_vector(to_unsigned(zra, clog2(VH)));
  yra_v     <= std_logic_vector(to_unsigned(yra, AW_YR));
  y_we      <= '1' when y_valid = '1' and ycnt_s < NY else '0';
  yw_a      <= std_logic_vector(to_unsigned(ycnt_s mod 2**AW_Y, AW_Y));
  cv_wa_v   <= std_logic_vector(to_unsigned(cv_wa, RW_Q));
  q_wa_v    <= std_logic_vector(to_unsigned(q_wa, RW_Q));

  -- The word of (seg, grp): segment base + grp, out of range -> word 0 and zero data
  -- (gb_real's per-lane `ch < QKVN`, which is per word because segments are whole words).
  qwa_p : process(all) is
    variable w : natural;
  begin
    if    cv_seg = 0 then w := 0;
    elsif cv_seg = 1 then w := QB1;
    else                  w := QB2; end if;
    w := w + cv_grp;
    if w < QW then cv_wa <= w; cv_oob_n <= '0'; else cv_wa <= 0; cv_oob_n <= '1'; end if;
    if    js_q_seg = 0 then w := 0;
    elsif js_q_seg = 1 then w := QB1;
    else                    w := QB2; end if;
    w := w + js_q_grp;
    if w < QW then q_wa <= w; q_oob_n <= '0'; else q_wa <= 0; q_oob_n <= '1'; end if;
  end process;

  -- ==== clk: the adapter (gb_real's bp, buffers moved out) ============================
  bp : process(clk) is
    type st_t is (S_IDLE, S_QRD, S_BRD, S_ARD, S_ZRD, S_XGO, S_XW, S_DRAIN, S_DONE,
                  S_WQZ, S_WBA, S_WAE, S_WDRAIN);
    variable st : st_t := S_IDLE;
    variable j_dst, j_rows, j_lay : natural := 0;
    variable k : natural := 0;
    -- GRP_WIDE: issue counters (group, sub-write) and write counters, the write stream being
    -- the issue stream two edges later; j_ng the drain's group count
    variable ig, iss, wg, ws, j_ng : natural := 0;
    variable xv : std_logic_vector(LANES*MANT_W-1 downto 0);
    variable qh, eh : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    variable wd : natural;
  begin
    if rising_edge(clk) then
      ur_en_l <= '0';
      uw_en_l <= '0';
      m_we_q <= '0'; m_we_b <= '0'; m_we_a <= '0'; m_we_z <= '0';
      x_go_p <= '0';
      bg_ren_l <= '0'; bg_we_l <= '0';
      mq_gwe <= '0'; mz_gwe <= '0'; mb_gwe <= '0'; ma_gwe <= '0';
      -- the sticky flags (cleared below when a start carries them)
      if b_seq_rst = '1' then f_srst <= '1'; end if;
      if tok_done_i = '1' and tok_ack = '1' then
        assert f_tadv = '0'
          report "gdn_bsplit: a second token advance before any B start carried the first; "
               & "the store's conv taps would rotate once for two tokens." severity failure;
        f_tadv <= '1';
      end if;

      if rst = '1' then
        st := S_IDLE; rdy <= '1'; dn <= '0';
        f_srst <= '0'; f_tadv <= '0';
      else
        if job_b = '1' then
          j_dst  := to_integer(job_dst(6 downto 0));
          j_rows := to_integer(job_n_rows(15 downto 0));
          j_lay  := to_integer(job_ordinal);
          assert j_lay < NLY
            report "gdn_bsplit: unit B was issued ordinal "
                 & integer'image(j_lay) & " but this shape has only "
                 & integer'image(NLY) & " GDN layers.  `ordinal` is the "
                 & "PER-KIND layer index (D spec 4.1), not the block index."
            severity failure;
          c_layer <= j_lay;
          ep      <= job_epoch;
          rdy     <= '0';
          k       := 0;
          yra     <= 0;
          ig := 0; iss := 0; wg := 0; ws := 0;
          j_ng := (j_rows + LANES - 1) / LANES;
          if GRP_WIDE then
            -- z's exponent is read at the end of S_WQZ (B_SRC_REAL is pinned true)
            st := S_WQZ;
            exp_reg_l <= to_unsigned(R_Z, 8);
            exp_seg_l <= "00";
          elsif B_SRC_REAL then
            st := S_QRD;
            exp_reg_l <= to_unsigned(R_QKV, 8);
            exp_seg_l <= "00";
          else
            st := S_ZRD;
            exp_reg_l <= to_unsigned(R_Z, 8);
            exp_seg_l <= "00";
          end if;
        end if;

        case st is
          when S_IDLE => null;

          -- the three activation prefetches: gb_real's loops, the element written to the
          -- memory instead of a signal array (address issued at k, consumed at k-2)
          when S_QRD =>
            if k < QKVN then
              ur_en_l   <= '1';
              ur_reg_l  <= R_QKV;
              ur_addr_l <= k;
            end if;
            if k >= 2 then
              m_we_q <= '1'; m_addr <= k-2;
              m_data <= std_logic_vector(resize(el_rdata, 16));
            end if;
            if k = QKVN+1 then
              k := 0;
              exp_reg_l <= to_unsigned(R_BETA, 8);
              st := S_BRD;
            else
              k := k + 1;
            end if;

          when S_BRD =>
            if k < VH then
              ur_en_l   <= '1';
              ur_reg_l  <= R_BETA;
              ur_addr_l <= k;
            end if;
            if k >= 2 then
              m_we_b <= '1'; m_addr <= k-2;
              m_data <= std_logic_vector(resize(el_rdata, 16));
            end if;
            if k = VH+1 then
              assert exp_rd_valid = '1'
                report "gdn_bsplit: unit B read R_BETA's exponent before "
                     & "anything captured it."
                severity error;
              bet_e <= resize(exp_rd_data, 8);
              k := 0;
              exp_reg_l <= to_unsigned(R_ALPHA, 8);
              st := S_ARD;
            else
              k := k + 1;
            end if;

          when S_ARD =>
            if k < VH then
              ur_en_l   <= '1';
              ur_reg_l  <= R_ALPHA;
              ur_addr_l <= k;
            end if;
            if k >= 2 then
              m_we_a <= '1'; m_addr <= k-2;
              m_data <= std_logic_vector(resize(el_rdata, 16));
            end if;
            if k = VH+1 then
              assert exp_rd_valid = '1'
                report "gdn_bsplit: unit B read R_ALPHA's exponent before "
                     & "anything captured it."
                severity error;
              alp_e <= resize(exp_rd_data, 8);
              k := 0;
              exp_reg_l <= to_unsigned(R_Z, 8);
              st := S_ZRD;
            else
              k := k + 1;
            end if;

          when S_ZRD =>
            if k < NY then
              ur_en_l   <= '1';
              ur_reg_l  <= R_Z;
              ur_addr_l <= k;
            end if;
            if k >= 2 then
              m_we_z <= '1'; m_addr <= k-2;
              m_data <= std_logic_vector(resize(el_rdata, 16));
            end if;
            if k = NY+1 then
              z_exp_c <= resize(exp_rd_data, 8);
              k := 0;
              st := S_XGO;
            else
              k := k + 1;
            end if;

          -- THE START.  The job values are registered here and held until the next start;
          -- the toggle is sent only once the bclk side is out of reset (xrr low).
          when S_XGO =>
            if xrr = '0' then
              j_layer <= c_layer;
              if tok_pos = 0 then j_tk0 <= '1'; else j_tk0 <= '0'; end if;
              j_qexp(0) <= qkv_exp_0;
              j_qexp(1) <= qkv_exp_1;
              j_qexp(2) <= qkv_exp_2;
              j_zexp <= z_exp_c;
              j_alpe <= alp_e;
              j_bete <= bet_e;
              j_srst <= f_srst or b_seq_rst;
              j_tadv <= f_tadv or (tok_done_i and tok_ack);
              f_srst <= '0';
              f_tadv <= '0';
              x_go_p <= '1';
              st := S_XW;
            end if;

          -- COMPLETION is the crossed done: bclk sends it once gdn_job_seq's busy has
          -- fallen (gb_real's S_RUN), with byexp already held.
          when S_XW =>
            if x_dn = '1' then
              k    := 0;
              yexp <= resize(byexp, EXP_W);
              if GRP_WIDE then
                if YW > 1 then yra <= 1; end if;
                if j_dst < NREGION then st := S_WDRAIN; else st := S_DONE; end if;
              else
              if NY > 1 then yra <= 1; end if;
              if j_dst < NREGION then st := S_DRAIN; else st := S_DONE; end if;
              end if;
            end if;

          when S_DRAIN =>
            uw_en_l   <= '1';
            uw_reg_l  <= j_dst;
            uw_addr_l <= k;
            if k < NY then uw_data_l <= resize(signed(yrd), MANT_W); end if;
            if k + 2 < NY then yra <= k + 2; end if;
            if k = j_rows-1 then st := S_DONE; else k := k + 1; end if;

          -- ==== GRP_WIDE (plan 2026-12-02-jc-n1-levers Task 5) ============================
          -- q/k/v and z, ONE group address in TWO regions (R_QKV, R_Z).  A group is read
          -- every SUB cycles; its data arrives two edges later on bg_xdata / bg_edata and is
          -- written QGL qkv elements a cycle into both qkv memories (word wg*SUB+ws, the same
          -- word the element loop's element addresses land in), and on its first sub-write
          -- the z group whole into u_mz while z has groups left (ZG <= QG by the pin; the
          -- groups past z are read as the region file's pad and NOT written: Fable Q6.1).
          when S_WQZ =>
            if ig < QG and iss = 0 then
              bg_ren_l   <= '1';
              bg_rega_l  <= to_unsigned(R_QKV, 8);
              bg_regb_l  <= to_unsigned(R_Z, 8);
              bg_raddr_l <= to_unsigned(ig, GA_W);
            end if;
            if iss = SUB-1 then iss := 0; ig := ig + 1; else iss := iss + 1; end if;
            if k >= 2 then
              if ws = 0 then
                xv := bg_xdata;
                qh := bg_xdata;
                if wg < ZG then
                  mz_gwe   <= '1';
                  mz_gaddr <= std_logic_vector(to_unsigned(wg, 16));
                  mz_gdata <= bg_edata(ZGL*16-1 downto 0);
                  for i in 0 to ZGL-1 loop
                    if wg*LANES + i < NY then mz_gbe(i) <= '1'; else mz_gbe(i) <= '0'; end if;
                  end loop;
                end if;
              else
                xv := qh;
              end if;
              wd := wg*SUB + ws;
              if wd < QKVN / QGL then
                mq_gwe   <= '1';
                mq_gaddr <= std_logic_vector(to_unsigned(wd, 16));
                mq_gdata <= xv((ws+1)*QGL*16-1 downto ws*QGL*16);
              end if;
              if ws = SUB-1 then ws := 0; wg := wg + 1; else ws := ws + 1; end if;
            end if;
            if k = QG*SUB + 1 then
              z_exp_c <= resize(exp_rd_data, 8);
              k := 0; ig := 0; wg := 0; iss := 0; ws := 0;
              exp_reg_l <= to_unsigned(R_BETA, 8);
              st := S_WBA;
            else
              k := k + 1;
            end if;

          -- beta with alpha, ONE group address in R_BETA and R_ALPHA; each memory takes one
          -- element a cycle through its own group port (GL 1), so the two fill in parallel.
          when S_WBA =>
            if k < VH and iss = 0 then
              bg_ren_l   <= '1';
              bg_rega_l  <= to_unsigned(R_BETA, 8);
              bg_regb_l  <= to_unsigned(R_ALPHA, 8);
              bg_raddr_l <= to_unsigned(ig, GA_W);
              ig := ig + 1;
            end if;
            if iss = LANES-1 then iss := 0; else iss := iss + 1; end if;
            if k >= 2 then
              if ws = 0 then
                qh := bg_xdata; eh := bg_edata;
              end if;
              if ws = 0 then xv := bg_xdata; else xv := qh; end if;
              mb_gwe   <= '1';
              mb_gaddr <= std_logic_vector(to_unsigned(k-2, 16));
              mb_gdata <= xv((ws+1)*16-1 downto ws*16);
              if ws = 0 then xv := bg_edata; else xv := eh; end if;
              ma_gwe   <= '1';
              ma_gaddr <= std_logic_vector(to_unsigned(k-2, 16));
              ma_gdata <= xv((ws+1)*16-1 downto ws*16);
              if ws = LANES-1 then ws := 0; else ws := ws + 1; end if;
            end if;
            if k = VH+1 then
              assert exp_rd_valid = '1'
                report "gdn_bsplit: unit B read R_BETA's exponent before "
                     & "anything captured it."
                severity error;
              bet_e <= resize(exp_rd_data, 8);
              k := 0;
              exp_reg_l <= to_unsigned(R_ALPHA, 8);
              st := S_WAE;
            else
              k := k + 1;
            end if;

          -- alpha's exponent, one edge after the exponent region changed (the read is
          -- combinational from the registered region, as every phase boundary above)
          when S_WAE =>
            assert exp_rd_valid = '1'
              report "gdn_bsplit: unit B read R_ALPHA's exponent before "
                   & "anything captured it."
              severity error;
            alp_e <= resize(exp_rd_data, 8);
            st := S_XGO;

          -- y, a group of LANES rows a cycle from u_my's word k (prefetched two ahead, as
          -- S_DRAIN prefetches an element), lanes past j_rows masked
          when S_WDRAIN =>
            bg_we_l    <= '1';
            bg_wreg_l  <= to_unsigned(j_dst, 8);
            bg_waddr_l <= to_unsigned(k, GA_W);
            bg_wdata_l <= ygrp(yrd);
            for i in 0 to LANES-1 loop
              if k*LANES + i < j_rows then bg_wbe_l(i) <= '1'; else bg_wbe_l(i) <= '0'; end if;
            end loop;
            if k + 2 < YW then yra <= k + 2; end if;
            if k = j_ng-1 then st := S_DONE; else k := k + 1; end if;

          when S_DONE =>
            dn <= '1';
            if u_ack_b = '1' then
              dn  <= '0';
              rdy <= '1';
              st  := S_IDLE;
            end if;
        end case;
      end if;
    end if;
  end process;

  -- synthesis translate_off
  -- THE ADAPTER'S CYCLE MODEL, CHECKED PER JOB (plan 2026-12-02-jc-n1-levers Task 8).  From
  -- the issue edge to the start pulse (the prefetch) and from the crossed done to `dn` (the
  -- drain), against the state machine's own arithmetic, in BOTH configurations: narrow
  -- QKVN + 2*VH + NY + 9 and j_rows + 2 (the spec's 22,634 model at the 27B shape), wide
  -- QG*SUB + VH + 6 and ceil(j_rows/LANES) + 2.  A wide arm that falls back to fewer lanes,
  -- reads late or stalls fails the row here instead of passing slow.  B_SRC_REAL only (the
  -- stand-in arm reads z alone and is not modelled).  Simulation only.
  bcyc : process(clk) is
    variable cyc, t0, t1, pre, rows : integer := 0;
    variable inj, dr : boolean := false;
    variable wpre, wdr : integer;
  begin
    if rising_edge(clk) then
      cyc := cyc + 1;
      if rst = '1' then
        inj := false; dr := false;
      else
        if job_b = '1' then
          t0 := cyc; inj := true;
          rows := to_integer(job_n_rows(15 downto 0));
        end if;
        if inj and x_go_p = '1' then
          pre := cyc - t0;
        end if;
        if inj and x_dn = '1' then
          t1 := cyc; dr := true;
        end if;
        if inj and dr and dn = '1' then
          if GRP_WIDE then
            wpre := QG*SUB + VH + 6;
            wdr  := (rows + LANES - 1) / LANES + 2;
          else
            wpre := QKVN + 2*VH + NY + 9;
            wdr  := rows + 2;
          end if;
          report "gdn_bsplit: BW_CYC wide " & boolean'image(GRP_WIDE)
               & " pre " & integer'image(pre) & " want " & integer'image(wpre)
               & " drain " & integer'image(cyc - t1) & " want " & integer'image(wdr)
               & " rows " & integer'image(rows);
          assert not B_SRC_REAL or (pre = wpre and cyc - t1 = wdr)
            report "gdn_bsplit: the B adapter's prefetch or drain is not the cycle model's "
                 & "(BW_CYC above).  A lever that moves no number must still move the cycles "
                 & "it claims."
            severity failure;
          inj := false; dr := false;
        end if;
      end if;
    end if;
  end process;
  -- synthesis translate_on

  -- synthesis translate_off
  -- THE BACKGROUND MOVERS' ACCOUNT, PER JOB (plan 2026-12-02-jc-n2-b-movers Task 4).  On
  -- bclk, from the store's own start pulses (js_ld / js_sv), NOT from the tag: for every job
  -- (b_start to job_busy's fall) the number of loads and saves the store started inside the
  -- JOB window AFTER the sequencer took the start (`taken`; before it, a start held behind
  -- the background waits, and that wait is reported as bgwait), and the job's class as
  -- gdn_job_seq reported it.  BG_MOVE: a hit has NO load and no save after the take, a
  -- cold or miss job exactly ONE load and no save; off: one load and one save, as ever.  A lever that silently stopped skipping the load, or
  -- left the save in the foreground, fails here whatever the values do.  The running
  -- totals are the spec's B_PREFETCH_MISS count (R2), in simulation.  Simulation only.
  bgacct : process(b_bclk) is
    variable inj, tkn : boolean := false;
    variable nld, nsv, njob, nhit, nmiss, ncold : natural := 0;
    variable cyc, t0, tw : natural := 0;
    variable oc : std_logic_vector(1 downto 0);
  begin
    if rising_edge(b_bclk) then
      cyc := cyc + 1;
      if brst = '1' then
        inj := false;
      else
        if b_start = '1' then
          inj := true; tkn := false; nld := 0; nsv := 0; t0 := cyc; tw := 0;
        end if;
        if inj and js_take = '1' then
          tkn := true; tw := cyc - t0;
        end if;
        if inj and tkn and js_jbusy = '1' then
          if js_ld = '1' then nld := nld + 1; end if;
          if js_sv = '1' then nsv := nsv + 1; end if;
        end if;
        if inj and bdone_p = '1' then
          inj  := false;
          njob := njob + 1;
          oc   := js_oc;
          if not BG_MOVE then
            assert nld = 1 and nsv = 1
              report "gdn_bsplit: BG_MOVE off but the job window held " & integer'image(nld)
                   & " loads and " & integer'image(nsv) & " saves (want 1 and 1)"
              severity failure;
          elsif oc = "01" then
            nhit := nhit + 1;
            assert nld = 0 and nsv = 0
              report "gdn_bsplit: a prefetch HIT whose job window still held "
                   & integer'image(nld) & " loads and " & integer'image(nsv) & " saves"
              severity failure;
          else
            if oc = "10" then nmiss := nmiss + 1; else ncold := ncold + 1; end if;
            assert nld = 1 and nsv = 0
              report "gdn_bsplit: a cold/miss job whose window held " & integer'image(nld)
                   & " loads and " & integer'image(nsv) & " saves (want 1 and 0: the save "
                   & "is the background's)"
              severity failure;
          end if;
          report "gdn_bsplit: BG_JOB bg " & boolean'image(BG_MOVE)
               & " layer " & integer'image(bj_layer)
               & " class " & integer'image(to_integer(unsigned(oc)))
               & " fg_loads " & integer'image(nld) & " fg_saves " & integer'image(nsv)
               & " window_bclk " & integer'image(cyc - t0)
               & " bgwait_bclk " & integer'image(tw)
               & " jobs " & integer'image(njob) & " hits " & integer'image(nhit)
               & " misses " & integer'image(nmiss) & " colds " & integer'image(ncold);
        end if;
      end if;
    end if;
  end process;
  -- synthesis translate_on

  -- ==== b_bclk: the capture sequencer, the z handshake, the y sink (R27) ==============
  bq : process(b_bclk) is
    type cs_t is (C_IDLE, C_FLAG, C_CAPW, C_CAPR, C_GO, C_ARM, C_RUN, C_BGW);
    variable cs : cs_t := C_IDLE;
    variable seg, h, ycnt : natural := 0;
    variable zph : natural range 0 to 2 := 0;
  begin
    if rising_edge(b_bclk) then
      cap_req  <= '0';
      b_start  <= '0';
      b_srst_p <= '0';
      b_tadv_p <= '0';
      bdone_p  <= '0';
      js_inval <= '0';
      -- the registered window D's drain reads (a register, so the crossing has no logic
      -- before its first flop)
      if BG_MOVE then bgb_r <= js_busy; end if;
      if brst = '1' then
        cs := C_IDLE; z_valid <= '0'; zph := 0; ycnt := 0; ycnt_s <= 0;
        b_hz <= '0';
      else
        -- The un-refusable y stream, outside the sequencer (gb_real's order).
        if y_valid = '1' then
          if cs /= C_RUN then
            b_lost <= '1';
            report "gdn_bsplit: unit B emitted a y element outside its run "
                 & "window.  y_valid has no ready, so this element is LOST."
              severity error;
          end if;
          ycnt := ycnt + 1;
        end if;

        case cs is
          when C_IDLE =>
            if x_go = '1' then
              bj_layer <= j_layer;
              bj_tk0   <= j_tk0;
              bj_qexp  <= j_qexp;
              bj_zexp  <= j_zexp;
              bj_alpe  <= j_alpe;
              bj_bete  <= j_bete;
              seg := 0; h := 0; ycnt := 0; zph := 0;
              if BG_MOVE and (j_srst = '1' or j_tadv = '1') and js_busy = '1' then
                -- THE TOKEN-BOUNDARY REFUSAL.  A sequence reset or a token advance may only
                -- be applied with the store idle: D drains the background before it raises
                -- tok_done, so this start can only exist if that drain is broken.  It is
                -- NOT applied over the background (the tap rotation and the tag clear wait
                -- for it) and it is REPORTED (b_hz, sticky, into u_err_b).
                b_hz <= '1';
                -- synthesis translate_off
                report "gdn_bsplit: a start carrying a sequence reset or token advance "
                     & "arrived while the B background movers were still running; held "
                     & "until they finish, hazard flag set" severity error;
                -- synthesis translate_on
                cs := C_BGW;
              else
                b_srst_p <= j_srst;      -- applied first, before any capture
                b_tadv_p <= j_tadv;
                if BG_MOVE then js_inval <= j_srst or j_tadv; end if;
                cs := C_FLAG;
              end if;
            end if;

          -- BG_MOVE: the flags of a held start, applied once the background is idle
          when C_BGW =>
            if js_busy = '0' then
              b_srst_p <= j_srst;
              b_tadv_p <= j_tadv;
              js_inval <= j_srst or j_tadv;
              cs := C_FLAG;
            end if;

          -- one cycle between the flags and the first capture
          when C_FLAG => cs := C_CAPW;

          -- gb_real's S_CAPW / S_CAPR, verbatim in substance
          when C_CAPW =>
            if cap_ready = '1' and cap_req = '0' then
              cap_layer <= bj_layer;
              cap_seg   <= seg;
              cap_exp   <= bj_qexp(seg);
              cap_req   <= '1';
              cs        := C_CAPR;
            end if;

          when C_CAPR =>
            if cap_ready = '1' then
              if seg = 2 then cs := C_GO; else seg := seg + 1; cs := C_CAPW; end if;
            end if;

          when C_GO =>
            b_start <= '1';
            cs      := C_ARM;

          -- the JOB window (gdn_job_seq's job_busy: busy itself unless BG_MOVE), armed on
          -- its rise
          when C_ARM =>
            if js_jbusy = '1' then cs := C_RUN; end if;

          when C_RUN =>
            if js_jbusy = '0' then
              byexp <= b_yexp;
              assert ycnt = NY
                report "gdn_bsplit: unit B produced " & integer'image(ycnt)
                     & " y elements, expected " & integer'image(NY)
                     & ".  An un-stallable stream lost or gained beats."
                severity error;
              bdone_p <= '1';
              cs      := C_IDLE;
            end if;
        end case;

        -- The z handshake, one offer per value head in the chain's order (R20).  The word
        -- is read from the memory: address, one cycle, data.
        if cs = C_RUN or cs = C_ARM or cs = C_GO then
          if z_valid = '0' and h < VH then
            if zph = 0 then
              zra <= head_of(h, B_NB_ENG, VH);
              zph := 1;
            elsif zph = 1 then
              zph := 2;
            else
              z_mant  <= zrd;
              z_valid <= '1';
              zph     := 0;
            end if;
          elsif z_valid = '1' and z_ready = '1' then
            z_valid <= '0';
            h := h + 1;
          end if;
        else
          z_valid <= '0';
        end if;
        ycnt_s <= ycnt;
      end if;
    end if;
  end process;

  -- ==== b_bclk: gdn_block, gdn_job_seq, the store ======================================
  u_gdn : entity work.gdn_block
    generic map(
      KEY_HEADS => KH, VAL_HEADS => VH, DIM => DM, KCONV => KC,
      LAYERS => NLY, CONV_LANES => B_CONV_LANES,
      RECUR_LANES => B_RECUR_LANES, RECUR_SLOTS => B_RECUR_SLOTS,
      L2_LANES => B_L2_LANES, SILU_LANES => B_SILU_LANES,
      RMS_LANES => B_RMS_LANES, STRICT_PRODUCER => STRICT,
      NB_ENG => B_NB_ENG)
    port map(
      clk => b_bclk, rst => brst,
      start => gb_start, layer => bj_layer, tk0 => bj_tk0, busy => b_busy,
      seq_rst => b_srst_p,
      cap_req => cap_req, cap_layer => cap_layer, cap_seg => cap_seg,
      cap_exp => cap_exp, cap_ready => cap_ready,
      cv_seg => cv_seg, cv_ren => cv_ren, cv_grp => cv_grp,
      cv_x => cv_x, cv_w => cv_w, cv_cw_exp => cv_cw_exp,
      cv_taken => cv_taken, eseg_taken => eseg_taken,
      sc_head => sc_head,
      sc_al_m => sc_al_m, sc_al_e => sc_al_e,
      sc_dt_m => sc_dt_m, sc_dt_e => sc_dt_e,
      sc_a_m => sc_a_m, sc_a_e => sc_a_e,
      sc_b_m => sc_b_m, sc_b_e => sc_b_e, sc_taken => sc_taken,
      st_ren => st_ren, st_rhead => st_rhead, st_rcol => st_rcol,
      st_rgrp => st_rgrp, st_rdata => st_rdata,
      st_wen => st_wen, st_whead => st_whead, st_wcol => st_wcol,
      st_wgrp => st_wgrp, st_wdata => st_wdata,
      se_rhead => se_rhead, se_rcol => se_rcol, se_rdata => se_rdata,
      se_wen => se_wen, se_whead => se_whead, se_wcol => se_wcol,
      se_wdata => se_wdata,
      w_mant => w_mant, w_exp => w_exp, w_taken => w_taken,
      z_mant => z_mant, z_exp => bj_zexp,
      z_valid => z_valid, z_ready => z_ready,
      y_valid => y_valid, y_mant => y_mant, y_last => y_last,
      y_exp => b_yexp, done => b_done,
      err_conv => open, err_g => open, err_se => open, y_sat => open,
      dbg_col_ready => open, dbg_col_drop => open,
      stx_ren => stx_ren, stx_rhead => stx_rhead, stx_rcol => stx_rcol,
      stx_rgrp => stx_rgrp, stx_rdata => stx_rdata,
      stx_wen => stx_wen, stx_whead => stx_whead, stx_wcol => stx_wcol,
      stx_wgrp => stx_wgrp, stx_wdata => stx_wdata,
      sex_rhead => sex_rhead, sex_rcol => sex_rcol, sex_rdata => sex_rdata,
      sex_wen => sex_wen, sex_whead => sex_whead, sex_wcol => sex_wcol,
      sex_wdata => sex_wdata);

  -- gb_real's gen_st_tier store, with the movers on b_aclk (Task 14's CLK_SPLIT).
  u_state : entity work.gdn_state_store
    generic map(VAL_HEADS => VH, DIM => DM, RECUR_LANES => B_RECUR_LANES,
                LAYERS => NLY, KEY_HEADS => KH, KCONV => KC,
                CONV_LANES => B_CONV_LANES,
                MANT_BYTES   => BST_MANT_B,
                EXP_BYTES    => BST_EXP_B,
                CONV_BYTES   => BST_CONV_B,
                LAYER_STRIDE => BST_MANT_B + BST_EXP_B + BST_CONV_B,
                MAXB         => BST_MAXB,
                CONST_EN     => B_CONST_HBM,
                CONST_STRIDE => BST_CNST_B,
                CONST_BYTES  => BST_CNST_B,
                NWIDE        => B_NWIDE,
                NB_ENG       => B_NB_ENG,
                MAXOUT       => 8,
                PIPE         => true,
                WIDE         => true,
                CLK_SPLIT    => true)
    port map(
      clk => b_bclk, rst => brst, aclk => b_aclk,
      load_start => js_ld, save_start => js_sv,
      layer => js_layer, state_base => bst_state_base,
      const_base => bst_const_base,
      cw_seg => cv_seg, cw_grp => cv_grp, cw_w => st_cw_w,
      cw_exp => st_cw_exp,
      sc_dt_m => st_dt_m, sc_a_m => st_a_m, sn_w => st_sn_w,
      sc_dt_e => st_dt_e, sc_a_e => st_a_e, sn_exp => st_sn_e,
      busy => st_busy_b, done => js_done, err => js_err,
      st_ren => st_ren, st_rhead => st_rhead, st_rcol => st_rcol,
      st_rgrp => st_rgrp, st_rdata => st_rdata,
      st_wen => st_wen, st_whead => st_whead, st_wcol => st_wcol,
      st_wgrp => st_wgrp, st_wdata => st_wdata,
      se_rhead => se_rhead, se_rcol => se_rcol, se_rdata => se_rdata,
      se_wen => se_wen, se_whead => se_whead, se_wcol => se_wcol,
      se_wdata => se_wdata,
      cv_seg => cv_seg, cv_grp => cv_grp, cv_x => st_cv_x,
      cvw_en => js_cvw_en, cvw_seg => js_cvw_seg, cvw_grp => js_cvw_grp,
      cvw_data => js_cvw_data, tok_adv => b_tadv_p,
      ar_hold => st_ar_hold, aw_hold => st_aw_hold,
      r_arvalid => bst_arvalid_i, r_arready => sst_arready,
      r_araddr => bst_araddr_i, r_arlen => bst_arlen_i,
      r_arsize => bst_arsize_i, r_arburst => bst_arburst_i,
      r_rvalid => sst_rvalid, r_rready => bst_rready_i,
      r_rdata => bst_rdata, r_rlast => bst_rlast, r_rresp => bst_rresp,
      w_awvalid => bst_awvalid_i, w_awready => bst_awready,
      w_awaddr => bst_awaddr_i, w_awlen => bst_awlen_i,
      w_awsize => bst_awsize_i, w_awburst => bst_awburst_i,
      w_wvalid => bst_wvalid_i, w_wready => bst_wready,
      w_wdata => bst_wdata_i, w_wstrb => bst_wstrb_i,
      w_wlast => bst_wlast_i,
      w_bvalid => bst_bvalid, w_bready => bst_bready_i,
      w_bresp => bst_bresp,
      stx_ren => stx_ren, stx_rhead => stx_rhead, stx_rcol => stx_rcol,
      stx_rgrp => stx_rgrp, stx_rdata => stx_rdata,
      stx_wen => stx_wen, stx_whead => stx_whead, stx_wcol => stx_wcol,
      stx_wgrp => stx_wgrp, stx_wdata => stx_wdata,
      sex_rhead => sex_rhead, sex_rcol => sex_rcol, sex_rdata => sex_rdata,
      sex_wen => sex_wen, sex_whead => sex_whead, sex_wcol => sex_wcol,
      sex_wdata => sex_wdata);

  u_jobseq : entity work.gdn_job_seq
    generic map(VAL_HEADS => VH, DIM => DM, KEY_HEADS => KH,
                KCONV => KC, CONV_LANES => B_CONV_LANES, LAYERS => NLY,
                BG => BG_MOVE)
    port map(
      clk => b_bclk, rst => brst,
      start => b_start, layer => bj_layer,
      busy => js_busy, done => open, err => open,
      job_busy => js_jbusy, inval => js_inval, outcome => js_oc, taken => js_take,
      ss_load_start => js_ld, ss_save_start => js_sv,
      ss_layer => js_layer, ss_done => js_done, ss_err => js_err,
      cvw_en => js_cvw_en, cvw_seg => js_cvw_seg,
      cvw_grp => js_cvw_grp, cvw_data => js_cvw_data,
      b_start => js_b_start, b_busy => b_busy,
      q_seg => js_q_seg, q_grp => js_q_grp, q_data => js_q_data);

  gb_start <= js_b_start;

  -- the column refill's data: the memory's registered word, zero past the end
  js_q_data <= qrd_q when q_oob = '0' else (others => '0');

  -- ---- memory 3: conv taps and weights.  Registered ADDRESS, combinational DATA ------
  cvaddr_p : process(b_bclk) is
  begin
    if rising_edge(b_bclk) then
      cvq_seg <= cv_seg;
      cvq_grp <= cv_grp;
      cvq_oob <= cv_oob_n;
      q_oob   <= q_oob_n;
    end if;
  end process;

  cvdata_p : process(all) is
    variable xv, wv : std_logic_vector(KC*B_CONV_LANES*16-1 downto 0);
    variable b : integer;
  begin
    if B_CONST_HBM then
      wv := st_cw_w;
    else
      for t in 0 to KC-1 loop
        for ln in 0 to B_CONV_LANES-1 loop
          b := (t*B_CONV_LANES + ln)*16;
          wv(b+15 downto b) :=
            std_logic_vector(m12(cvq_seg*65537 + cvq_grp*13, t*101 + ln + 5));
        end loop;
      end loop;
    end if;

    if B_SRC_REAL then
      for t in 0 to KC-1 loop
        for ln in 0 to B_CONV_LANES-1 loop
          b := (t*B_CONV_LANES + ln)*16;
          if t = KC-1 then
            -- this token's column: lane ln of the qkv word at (cvq_seg, cvq_grp)
            if cvq_oob = '0' then
              xv(b+15 downto b) := qrd_cv((ln+1)*16-1 downto ln*16);
            else
              xv(b+15 downto b) := (others => '0');
            end if;
          else
            -- the stored history (the store's tap face), oldest first
            xv(b+15 downto b) := st_cv_x(b+15 downto b);
          end if;
        end loop;
      end loop;
    else
      for t in 0 to KC-1 loop
        for ln in 0 to B_CONV_LANES-1 loop
          b := (t*B_CONV_LANES + ln)*16;
          xv(b+15 downto b) :=
            std_logic_vector(m12(cvq_seg*104729 + cvq_grp*31, t*17 + ln));
        end loop;
      end loop;
    end if;
    cv_x <= xv;
    cv_w <= wv;
  end process;

  cvsq : process(b_bclk) is
  begin
    if rising_edge(b_bclk) then
      if B_CONST_HBM then
        cv_cw_exp <= signed(st_cw_exp(cv_seg*8+7 downto cv_seg*8));
      else
        cv_cw_exp <= to_signed(12 + cv_seg, 8);
      end if;
    end if;
  end process;

  -- ---- memory 4: the four scalars.  Registered, one cycle -----------------------------
  scq : process(b_bclk) is
  begin
    if rising_edge(b_bclk) then
      sc_head_q <= sc_head;
    end if;
  end process;

  scdrv : process(all) is
    variable ix : integer;
  begin
    ix := sc_head_q;
    if B_CONST_HBM then
      sc_dt_m <= signed(st_dt_m(ix*16+15 downto ix*16));
      sc_a_m  <= signed(st_a_m(ix*16+15 downto ix*16));
      sc_dt_e <= st_dt_e;
      sc_a_e  <= st_a_e;
    else
      sc_dt_m <= m12(ix*31 + 2, 3);
      sc_a_m  <= -abs(m12(ix*31 + 3, 4));
      sc_dt_e <= to_signed(12, 8);
      sc_a_e  <= to_signed(12, 8);
    end if;
    if B_SRC_REAL then
      -- alpha and beta of head sc_head_q: the memories read sc_head on the edge scq does
      sc_al_m <= signed(alrd);
      sc_b_m  <= signed(berd);
      sc_al_e <= bj_alpe;
      sc_b_e  <= bj_bete;
    else
      sc_al_m <= m12(ix*31 + 1, 2);
      sc_b_m  <= m12(ix*31 + 4, 5);
      sc_al_e <= to_signed(12, 8);
      sc_b_e  <= to_signed(12, 8);
    end if;
  end process;

  -- ---- memory 5: the ssm_norm weight.  A level --------------------------------------
  wdrv : process(all) is
  begin
    if B_CONST_HBM then
      w_mant <= st_sn_w;
      w_exp  <= to_integer(st_sn_e);
    else
      for j in 0 to DM-1 loop
        w_mant((j+1)*16-1 downto j*16) <= std_logic_vector(m12(4242, j));
      end loop;
      w_exp <= 12;
    end if;
  end process;
end architecture;
