-- sim/tb_matvec_fk33_desc.vhd -- subsystem A at the FK33 geometry, driven
-- through the DESCRIPTOR-IN-MEMORY control plane, from a REAL .mv4i file,
-- checked bit-exactly against ref/matvec_int4.c -- and then MUTATED.
--
-- WHAT THIS ADDS OVER sim/tb_matvec_fk33.vhd.  That file proves the DATAPATH
-- is bit-exact at ROWS_IF=48 / AXI_DW=256 over 27 AXI masters, but it drives
-- `matvec_int4` directly: it hands the bases, the beat counts, the codebook and
-- the shape to the core as ports, from the trace.  Nothing between the trace
-- and the core is under test.  This file replaces all of that with the real
-- control path:
--
--   * it BUILDS the 39-word descriptor image (docs/2026-08-28_matvec-
--     descriptor-format.md) and serves it over a 28th AXI4 read master,
--   * the DUT fetches it, checks it, loads the codebook out of it and starts
--     itself,
--   * the result comes back through the AXI-Lite map, row by row.
--
-- So the claim it supports is "the same bit-exact answer, through the control
-- plane that will exist on the card", not "the datapath is right".
--
-- THE MUTATION MATRIX IS HALF THE POINT.  A control plane whose only test is
-- the happy path is a control plane with no teeth: every check in
-- matvec_int4_desc_axi's S_CHECK could be deleted and the clean run would
-- still pass.  So the bench runs a TABLE of cases in one simulation, resetting
-- between them, and each case declares what must happen:
--
--   EXP_OK    the reference answer, bit for bit, every row
--   EXP_ERR c the design must REFUSE: err set, err_code = c, done NOT set,
--             and no result produced
--   EXP_WRONG the design is EXPECTED not to detect this, so it must produce
--             something that is NOT the reference answer (or hang).  A case
--             that lands here and returns the CORRECT answer is a bench bug,
--             not a pass, and is reported as such -- a mutation that changes
--             nothing observable is not evidence about anything.
--
-- The EXP_WRONG rows are the honest part: they name, in executable form, the
-- two things this design cannot see -- a base that is well formed but points
-- at the wrong sub-region, and a beat count that does not match the shape.
--
-- THE SHAPE SWEEP IS THE OTHER HALF OF THE TEETH.  Case 20 (w_beats halved)
-- used to HANG and is now refused with EC_SHAPE, which is only half a result:
-- a shape check that is too strict is WORSE than the hang, because it refuses
-- work that is legal.  So BEFORE the case table (case 21 leaves the descriptor
-- slave holding an AR it was told to ignore, so the two must not be adjacent)
-- this bench sweeps a table of
-- LEGAL (n_rows, n_cols) shapes -- including n_rows that are not multiples of
-- ROWS_IF, an n_cols that is not a multiple of BLK, and the single-tile and
-- single-block corners -- computes w_beats and s_beats for each by an
-- INDEPENDENT divide (the bench divides; the RTL is forbidden to, which is
-- the whole point of the identity), and requires every one to be ACCEPTED.
-- Each legal shape is then mutated four ways -- w_beats +/- 1, s_beats +/- 1
-- -- and every mutant must be REFUSED with EC_SHAPE.
--
-- A SECOND DUT AT THE AXU3EG GEOMETRY IS INSTANTIATED FOR ONE REASON: GRP.
-- GRP = NPORTS_S*AXI_DW/(ROWS_IF*16) is 1 at the FK33 shape, where
-- s_beats = w_beats and the ceil in s_beats = ceil(w_beats/GRP) is invisible.
-- At ROWS_IF=4 / AXI_DW=128 / NPORTS_S=1 -- the AXU3EG build -- GRP is 2 and
-- the ceil is load-bearing.  That DUT has NO weight slaves: its masters are
-- tied off, so an ACCEPTED descriptor leaves it busy forever and a REFUSED
-- one raises err.  That is exactly the property under test and it needs no
-- weight data to observe.
--
-- DUAL CLOCK.  With -gDUAL=true the 27 weight masters, the descriptor master
-- and the whole AXI side run on a SEPARATE, FASTER clock, and axi_rd_port's
-- CDC (rtl/async_fifo.vhd) carries every weight word across.  The arithmetic
-- claim is then the same claim about the same bytes with a real clock domain
-- crossing in the path, which is the only way to know the CDC did not drop,
-- duplicate or reorder a beat.  Both clocks are driven from generate-selected
-- processes rather than from a `sclk <= aclk when DUAL else clk` signal: that
-- costs a delta, and a delta-skewed clock is exactly what silently broke
-- sim/tb_matvec_int4_ip when axi_rd_port was first written that way.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use work.util_pkg.all;
use work.matvec_int4_desc_pkg.all;

entity tb_matvec_fk33_desc is
  generic(
    TRACE   : string   := "mv_fk33_tr.txt";
    RI      : positive := 48;
    NPW     : positive := 24;
    NPS     : positive := 3;
    AXI_DW  : positive := 256;
    BLK     : positive := 32;
    MAXBEAT : positive := 384;
    MAXROWS : positive := 192;
    MAXCOLS : positive := 4096;
    STALL   : natural  := 3;
    -- LEVER C, forwarded to BOTH DUTs.  Default "regs" is the shipping design,
    -- so this bench's default behaviour and its gate row do not move.  With
    -- -gCB_STYLE=distributed the SAME element-exact comparison against
    -- ref/matvec_int4.c runs through matvec_int4_desc_axi -> matvec_int4 ->
    -- matvec_core with the codebook in LUTRAM: this is the value oracle at the
    -- level of the WRAPPER, which is where the generic threading it tests
    -- lives.  matvec_core prints "LEVER C ACTIVE" when, and only when, the
    -- generic actually arrives -- a wrapper that declares it and forgets to
    -- forward it passes every check here in silence otherwise.
    CB_STYLE : string  := "regs";
    -- 40, not 64.  A base above 4 GB must still be representable (the FK33 has
    -- 8 GB of HBM and BASE_HI puts every sub-region past the 4 GB line), but
    -- ADDR_W must be BELOW 64 or the ERR_ADDR check is vacuous: at 64 no bit
    -- is out of range and the mutation that tests it cannot be built.
    ADDR_W  : positive := 40;
    BASE_HI : natural  := 1;
    -- Run the AXI side on its own faster clock, through axi_rd_port's CDC.
    DUAL    : boolean  := false;
    -- Take x_exp from the WRAPPER PORT rather than from extension word 2 of
    -- the descriptor (matvec_int4_desc_axi.vhd:547,
    --   v_xexp <= x_exp_in when USE_XEXP_PORT else lo32(dw(EXT0 + 2))).
    --
    -- HOW IT IS TESTED, because "set the generic and see it still pass" tests
    -- nothing: when XEXP_PORT is true the descriptor's OWN x_exp word is
    -- written DELIBERATELY WRONG (t_xexp + 7) and the port carries the right
    -- value.  A correct mux therefore still produces the reference answer, and
    -- a mux wired the other way produces a y_exp seven too large, which the
    -- AXI-Lite readback check at the end of the case loop reports as an error.
    -- So this configuration FAILS if the port is ignored -- MEASURED: running
    -- the same stimulus with XEXP_PORT's descriptor sabotage but the generic
    -- left false gives "y_exp got 13 want 6".
    --
    -- The whole 22-case matrix and the shape sweep run underneath it, so this
    -- is not a bespoke one-shot: everything else the bench proves is proved
    -- again with the exponent arriving by the other route.
    XEXP_PORT : boolean := false;
    -- AXI half-period when DUAL, in PICOSECONDS.  An integer, not a `time`:
    -- ghdl -r refuses a generic override of a physical type ("unhandled type
    -- for generic override"), so a `time` generic here could not be swept.
    -- 3000 ps against the core's 5000 ps is 1.67x, the direction the FK33 has
    -- (HBM AXI faster than f_core) and the direction that makes the CDC
    -- load-bearing rather than decorative.
    ACLK_HALF_PS : positive := 3000;
    -- ------------------------------------------------------------- FAST_POP
    -- Forwarded to BOTH DUTs' FAST_POP, which is the generic the FK33 build
    -- sets and which reaches TWO distinct sites inside
    -- rtl/matvec_int4_desc_axi.vhd: the DESCRIPTOR read master at :628 and
    -- the core at :690.  Default false, so the two pre-existing instances of
    -- this architecture (sim:tb_matvec_fk33_desc and
    -- sim:tb_matvec_fk33_desc_xexp) are unchanged to the byte.
    --
    -- A VALUE ORACLE CANNOT PROVE THE LEVER PRESENT, only harmless, because
    -- FAST_POP changes no value by construction.  That is what PROBE is for.
    FASTP   : boolean := false;
    -- ---------------------------------------------------------------- PROBE
    -- Time the descriptor fetch's FIFO drain, which is the one window in this
    -- design where the consumer is open flat out: matvec_int4_desc_axi.vhd:640
    -- holds q_ready high for the whole of S_R.  DBEATS is 10 at this geometry
    -- (DESC_BASE0 8 + NPW 24 + NPS 3 + DESC_EXT_WORDS 4 = 39 words, 4 words
    -- per 256-bit beat, ceil = 10), which is exactly the 10-beat drain TRACK
    -- POPCOVER measured at 10 read cycles fast against 15 slow.
    --
    -- The window is AR-handshake to first weight AR, measured in TIME rather
    -- than in sampled cycle counts: `now` is exact and a counter sampled
    -- across two clock domains is not.  Everything in it except the drain is
    -- identical between the two arms -- same descriptor, same slave, same
    -- S_CHECK/S_SHAPE/S_CB path -- so the difference is the drain.
    PROBE   : boolean := false;
    -- Print the canonical pass marker (`every checked mutation is refused`,
    -- which sim/regress.sh greps for).  A wrapper running TWO instances sets
    -- this false on both and prints the marker itself only once BOTH have
    -- finished; otherwise one arm completing while the other hung would put
    -- the marker in the log and the row would pass on half a run.
    MARK    : boolean := true;
    -- THE a450 SUBSYSTEM A, forwarded as matvec_int4_desc_axi's A_TILED / A_CLK_SPLIT.
    -- Defaults false: every existing row of this architecture is unchanged.
    -- sim/tb_matvec_fk33_desc_tiled.vhd sets both (with DUAL, so the tiles run on mclk):
    -- the same 22 cases, the same element-exact comparison with ref/matvec_int4.c, the
    -- same register and UTIL checks, through the tiled array.
    -- a450 Task 9b: under TILED and SPLIT the DUT's descriptor fetch is single-clock on
    -- clk (so the descriptor slave below serves it on clk, and a check refuses any d-port
    -- transition off a clk edge), and its per-port UTIL beat counters are not built (so
    -- the UTIL section checks UTIL_SEL[31] = 1 and 0 OKAY at those indices); the job-cycle
    -- counter is (a450 final review I1), on clk, and must equal sum(CYCLES) exactly,
    -- answer with mclk stopped and clear on UTIL_CLR.
    TILED   : boolean := false;
    SPLIT   : boolean := false;
    -- plan 2026-11-17-a-job-overhead F3: load x through the DUT's group port (A_X_WIDE,
    -- 8 elements a write, every third group split into two writes with complementary
    -- lane enables and x"DEAD" in the disabled lanes, idle gaps between groups)
    -- instead of the element port.  Needs TILED.  The values every case checks are the
    -- same, so a group load that lands one element wrong fails the element-exact oracle.
    XG      : boolean := false;
    -- plan 2026-12-02-jc-n1-levers Task 10: matvec_int4_desc_axi's SHAPE_FAST on BOTH DUTs
    -- (the card geometry and the GRP = 2 arm the shape sweep drives).  Every case's verdict,
    -- refusal code and value is the same; only S_SHAPE's dwell moves.
    SHF     : boolean := false
  );
  port(
    -- Unconnected when this entity is the simulation top, which is how
    -- sim:tb_matvec_fk33_desc and sim:tb_matvec_fk33_desc_xexp run it.  A
    -- wrapper instantiating it more than once reads them.
    done_o  : out boolean := false;
    -- The drain window and the supply window that CONTROLS it, both in whole
    -- nanoseconds so that no division truncates a difference (the first cut
    -- of this probe reported core cycles and turned a 42 ns difference into
    -- 4 by truncating 48.6 and 52.8 separately).
    probe_o : out integer := -1;
    supply_o : out integer := -1;
    -- The WEIGHT-PATH window and its own control.  `probe_o` above stops at
    -- the job's first weight AR, so it contains the descriptor master's copy
    -- of the lever (matvec_int4_desc_axi:628) and NOT the core's (:690).
    -- MEASURED 2026-09-20: with only the first window, a mutation dropping
    -- FAST_POP at :690 survived every column of sim/mutate_desc_fastpop.sh.
    weight_o : out integer := -1;
    beats_o  : out integer := -1
  );
end entity;

architecture sim of tb_matvec_fk33_desc is
  constant NP_ALL : positive := NPW + NPS;
  constant PORT_B : positive := AXI_DW / 8;
  constant BSEL   : positive := clog2(MAXBEAT);
  constant LSB    : positive := clog2(PORT_B);
  constant MAXB   : positive := 16;         -- AXI3 ARLEN is 4 bits
  constant WPB    : positive := AXI_DW / 64;
  constant DWORDS : positive := desc_words(NPW, NPS);
  constant DBEATS : positive := desc_beats(NPW, NPS, AXI_DW);
  constant EXT0   : natural  := desc_ext0(NPW, NPS);

  -- Where the descriptor lives.  A multiple of DESC_MAXB*AXI_DW/8 (512 bytes
  -- here), which is what matvec_int4_desc_axi's DESC_ALIGN requires, and well
  -- past the 2.4 MB tensor so a stray fetch into the weight image is
  -- impossible by address rather than by luck.
  constant DESC_OFF : natural := 16#300000#;

  -- GRP of spec 6.5a for THIS geometry: how many scale groups one superword
  -- carries, and therefore the divisor in s_beats = ceil(w_beats / GRP).
  -- 1 at the FK33 shape.  Computed here rather than read from the trace's
  -- GEOM line so the sweep's expectation is independent of the trace.
  constant GRP_A : positive := (NPS * AXI_DW) / (RI * 16);

  -- ------------------------------------------------- the AXU3EG arm (GRP=2)
  -- ROWS_IF=4 / AXI_DW=128 / NPORTS_S=1 is spec 14.4's AXU3EG pinning, and it
  -- is the geometry at which GRP is 2.  Only the shape gate is exercised here,
  -- so the weight masters are tied off and MAXROWS_BFP is kept small.
  constant B_RI     : positive := 4;
  constant B_NPW    : positive := 4;
  constant B_NPS    : positive := 1;
  constant B_DW     : positive := 128;
  constant B_ROWS   : positive := 64;      -- MAXROWS_BFP: TILES = 16
  constant B_COLS   : positive := 4096;    -- MAXCOLS
  constant B_NPALL  : positive := B_NPW + B_NPS;
  constant B_WORDS  : positive := desc_words(B_NPW, B_NPS);
  constant B_BEATS  : positive := desc_beats(B_NPW, B_NPS, B_DW);
  constant B_EXT0   : natural  := desc_ext0(B_NPW, B_NPS);
  constant B_WPB    : positive := B_DW / 64;
  constant B_PORTB  : positive := B_DW / 8;
  constant B_GRP    : positive := (B_NPS * B_DW) / (B_RI * 16);
  -- DESC_MAXB * AXI_DW/8 = 16 * 16 = 256, so the pointer must be 256-aligned.
  constant B_DOFF   : natural  := 16#400000#;

  -- ------------------------------------------------------ the shape sweep
  -- LEGAL shapes.  Chosen, not arbitrary: rows that are and are not multiples
  -- of ROWS_IF, the one-row and one-block corners, an n_cols that is not a
  -- multiple of BLK, and the largest shape the served image can back.  For
  -- the FK33 arm w_beats = tiles*nblk must stay within MAXBEAT, because the
  -- weight slaves police it and only MAXBEAT beats of image exist; the
  -- AXU3EG arm serves no weights at all and is unconstrained.
  --
  -- THE TOP OF THE ROW RANGE IS REACHED, AND UNTIL `cbb0457` IT COULD NOT BE.
  -- rtl/matvec_core.vhd read `ybuf(rd_t)` unconditionally while S_EMIT let
  -- rd_t reach tiles_r, and ybuf is indexed `0 to TILES-1`, so index TILES was
  -- an out-of-bounds read whenever ceil(n_rows/ROWS_IF) = TILES -- i.e. for
  -- every n_rows in the top ROWS_IF rows of MAXROWS_BFP.  MEASURED then:
  -- n_rows = 145 and n_rows = 192 each aborted this bench with
  --   index (4) out of bounds (0 to 3) at rtl/matvec_core.vhd:835
  -- at MAXROWS_BFP = 192 / ROWS_IF = 48.  Harmless in synthesis (rd_v is '0'
  -- in that cycle) and fatal in simulation, so the sweep had to stay below it,
  -- which left the top corner of the row range unverified -- and that corner is
  -- exactly where an off-by-one in `tiles` would show.  Worklog OI-8, fixed by
  -- clamping the read address; the ceiling is lifted here as the second half of
  -- that fix.
  --
  -- BOTH TOP-CORNER SHAPES ARE PRESENT, not just the round one: 192 is an exact
  -- multiple of ROWS_IF and 145 is not, and they are the two the finder
  -- measured aborting.  A ceil/floor error in `tiles` separates them.
  -- w_beats = tiles*nblk must still stay within MAXBEAT on this arm, because
  -- the weight slaves police it and only MAXBEAT beats of image exist: at
  -- tiles = 4 that caps n_cols at 96*BLK = 3072, which both new pairings
  -- respect (128 beats and 4 beats).
  constant NSHAPE : integer := 10;
  type shp_t is array(0 to NSHAPE-1) of integer;
  --                       six of the ten have an n_rows that is NOT a multiple
  --                       of ROWS_IF (1, 47, 49, 97, 145, 49), which is the
  --                       case a floor-instead-of-ceil check gets wrong.
  constant SH_ROWS : shp_t := (  1,  47,  48,  49,  96,  97, 100, 192, 145,  49);
  constant SH_COLS : shp_t := ( 32, 128, 4095, 33, 1024, 64, 4096, 1024, 32, 4096);

  -- The AXU3EG arm's shapes.  THREE of the nine give an ODD w_beats -- 1, 1
  -- and 3 -- and those are the only ones where ceil(w_beats/2) differs from
  -- floor(w_beats/2), so they are what pins the ceil rather than the divide.
  -- At the FK33 arm's GRP = 1 s_beats and w_beats are equal and neither is
  -- observable.  The top two entries reach B_ROWS itself, 64 = 16*B_RI and
  -- 61 = 15*B_RI + 1, for the same reason the FK33 arm carries 192 and 145.
  -- This arm ties off the weight masters and never reaches the emit pass, so
  -- what it lifts is the SHAPE CHECK's top corner, not OI-8's.
  constant NSHAPB : integer := 9;
  type shpb_t is array(0 to NSHAPB-1) of integer;
  constant BS_ROWS : shpb_t := (   1,  3,    4,  5,  8,  9,   33, 61,   64);
  constant BS_COLS : shpb_t := (  32, 32, 4096, 96, 33, 32, 1024, 64, 4095);

  -- ------------------------------------------------------------ the cases
  constant EXP_OK    : integer := -1;
  constant EXP_WRONG : integer := -2;
  -- Case 21 added 2026-08-29 (TRACK ASURV, board row N7).  It is the ONLY
  -- case in this table refused by the CORE rather than by the descriptor
  -- engine, and it is what makes EC_CORE (0xE) reachable at all.  It is
  -- INSERTED BEFORE the watchdog case rather than appended; see the note in
  -- CASE_NAME for the measurement that forced that.
  constant NCASE     : integer := 22;

  type name_t is array(0 to NCASE) of string(1 to 34);
  constant CASE_NAME : name_t := (
    0  => "clean descriptor                  ",
    1  => "ext magic corrupted               ",
    2  => "ext version = 3 (unknown)         ",
    3  => "nsub_w = 23 (build has 24)        ",
    4  => "nsub_s = 2 (build has 3)          ",
    5  => "opcode = 4 (VEC_NORM, not A_JOB)  ",
    6  => "word 3 pad byte nonzero           ",
    7  => "word 7 (D reserved) nonzero       ",
    8  => "out_mode = 3                      ",
    9  => "n_rows = 0                        ",
    10 => "n_cols = MAXCOLS+1                ",
    11 => "w_beats = 0                       ",
    12 => "ext word 2 pad half nonzero       ",
    13 => "ext_flags nonzero                 ",
    14 => "cb_load clear, no codebook loaded ",
    15 => "w_base[7] misaligned by 64 B      ",
    16 => "s_base[1] bit at/above ADDR_W     ",
    17 => "DESC_PTR misaligned by 8 B        ",
    18 => "DESC_PTR_HI above ADDR_W          ",
    19 => "w_base[7] aims at sub-region 8    ",
    20 => "w_beats halved to 192             ",
    -- 21 AND 22 ARE IN THIS ORDER DELIBERATELY, AND SWAPPING THEM BREAKS
    -- THE RUN.  The watchdog case leaves an AR outstanding at the descriptor
    -- slave (which is deaf for the whole case), and this bench's per-case
    -- recovery is `aresetn` -- i.e. it resets the MASTER while a read is
    -- outstanding at the SLAVE, which AXI gives no way to cancel.  Any case
    -- that runs after it therefore starts a job into a slave that is still
    -- delivering the previous burst.  MEASURED 2026-08-29 (TRACK ASURV): with
    -- a case after it -- MUTATED OR CLEAN, both were tried -- the descriptor
    -- fetch port dies with `bound check failure at rtl/axi_rd_fsm.vhd:231`,
    -- which is `promised <= pr` leaving `-1 to DEPTH + MAXB`.  The watchdog
    -- case was the LAST case until now, so nothing had ever asked.  Whether
    -- the DESIGN can be re-armed after a descriptor watchdog is a real and
    -- still OPEN question; this ordering does not answer it, it avoids it.
    21 => "out_shift = 41, above 7.4's cap   ",
    22 => "descriptor slave never answers    ");

  type exp_t is array(0 to NCASE) of integer;
  -- The expected err_code, or EXP_OK / EXP_WRONG.  Codes are the constants in
  -- rtl/matvec_int4_desc_pkg.vhd.
  constant CASE_EXP : exp_t := (
    0  => EXP_OK,
    1  => 16#A#,   -- EC_MAGIC
    2  => 16#B#,   -- EC_VER
    3  => 16#9#,   -- EC_GEOM
    4  => 16#9#,   -- EC_GEOM
    5  => 16#3#,   -- EC_DESC
    6  => 16#3#,
    7  => 16#3#,
    8  => 16#3#,
    9  => 16#3#,
    10 => 16#3#,
    11 => 16#3#,
    12 => 16#3#,
    13 => 16#3#,
    14 => 16#3#,
    15 => 16#C#,   -- EC_ALIGN
    16 => 16#D#,   -- EC_ADDR
    17 => 16#C#,   -- EC_ALIGN, on the pointer
    18 => 16#D#,   -- EC_ADDR, on the pointer
    19 => EXP_WRONG,
    20 => 16#F#,   -- EC_SHAPE.  Was EXP_WRONG, and specifically was the one
                   -- EXP_WRONG row that HUNG: the array starved and the job
                   -- never completed and never errored.  The shape gate in
                   -- matvec_int4_desc_axi's S_SHAPE now refuses it before
                   -- `start`, so the hang is unreachable rather than merely
                   -- observable.  Case 19 is still EXP_WRONG and still is
                   -- not this track's: nothing in the descriptor says what a
                   -- sub-region should CONTAIN.
    -- THE ONLY ROW REFUSED BY THE CORE, NOT BY THE DESCRIPTOR ENGINE.
    -- rtl/matvec_int4_desc_axi.vhd passes out_shift straight through
    -- (`v_osh <= hi32(dw(2))`, line 543) with no validation of its own,
    -- while rtl/matvec_core.vhd:946 rejects `out_shift < 0 or out_shift > 40`.
    -- That gap is the entire reachable set of EC_CORE: every other guard the
    -- core applies (n_rows <= 0, n_cols <= 0, n_cols > MAXCOLS,
    -- n_rows > MAXROWS_BFP in BFP) is ALSO applied by the engine, earlier and
    -- with its own code, so no descriptor can reach the core carrying one.
    -- 41 is deliberately ONE over the cap, so what the row pins is the cap and
    -- not merely "a large out_shift".
    21 => 16#E#,   -- EC_CORE
    22 => 16#4#);  -- EC_WDOG

  -- ------------------------------------------------- the expected ERR_INFO
  -- ADDED 2026-08-29 (TRACK ERRINFO, OI-9).  This bench PRINTED ERR_INFO on
  -- every refusal and CHECKED it on none, so ten of its twenty cases were
  -- pinned to err_code 0x3 and nothing else: any two of them could have swapped
  -- verdicts and every one would still have passed.  "Refused" and "refused for
  -- the right reason" are different claims and only the first was being made.
  --
  -- Each entry is the (sub-case, word index) pair rtl/matvec_int4_desc_pkg.vhd
  -- defines, evaluated here rather than written as a magic integer, so a build
  -- whose EI_WORD_W moved recomputes both sides.  -1 means the case is not an
  -- EXP_ERR row and there is nothing to pin.
  --
  -- THE CROSS-CASE CHECK BELOW IS THE POINT, not this table: every EXP_ERR row
  -- must produce a (err_code, ERR_INFO) pair no OTHER EXP_ERR row produces.
  -- Before OI-9 that was false for three pairs in this table alone -- (5,14),
  -- (6,8) and (3,4) -- so the strongest statement it could make was "some check
  -- fired".
  function eic(sub, word : natural) return integer is
  begin
    return to_integer(unsigned(ei(sub, word)));
  end function;

  constant CASE_INFO : exp_t := (
    0  => -1,                              -- EXP_OK, nothing to pin
    1  => eic(EI_SUB_NONE,   EXT0),        -- EC_MAGIC
    2  => eic(EI_SUB_NONE,   EXT0),        -- EC_VER
    3  => eic(EG_NSUB_W,     3),
    4  => eic(EG_NSUB_S,     3),
    5  => eic(ED_OPCODE,     0),
    6  => eic(ED_PAD_W3,     3),
    7  => eic(ED_PAD_W7,     7),
    8  => eic(ED_OUT_MODE,   3),
    9  => eic(ED_ROWS_ZERO,  1),
    10 => eic(ED_COLS_MAX,   1),
    11 => eic(ED_WBEATS_ZERO, EXT0 + 1),
    12 => eic(ED_PAD_EXT,    EXT0 + 2),
    13 => eic(ED_EXT_FLAGS,  EXT0),
    14 => eic(ED_CB_UNLOADED, 0),
    15 => eic(EI_SUB_NONE,   DESC_BASE0 + 7),        -- the misaligned w_base
    16 => eic(EI_SUB_NONE,   DESC_BASE0 + NPW + 1),  -- the out-of-range s_base
    17 => EI_PTR,                                    -- the pointer itself
    18 => EI_PTR,
    19 => -1,                              -- EXP_WRONG, no refusal expected
    20 => eic(ES_WBEATS,     EXT0 + 1),    -- EC_SHAPE
    21 => EI_PTR,                          -- EC_CORE: EI_PTR_V, no word index
    22 => EI_PTR);                         -- EC_WDOG, on the fetch

  -- ------------------------------------------------------------- clocking
  signal clk, mclk : std_logic := '0';
  signal aresetn   : std_logic := '0';
  signal finished  : boolean   := false;

  -- ------------------------------------------------------------- AXI-Lite
  signal awaddr, araddr_l : std_logic_vector(7 downto 0) := (others => '0');
  signal wdata, rdata_l   : std_logic_vector(31 downto 0) := (others => '0');
  signal wstrb  : std_logic_vector(3 downto 0) := "1111";
  signal awvalid, awready, wvalid, wready, bvalid, bready : std_logic := '0';
  signal arvalid_l, arready_l, rvalid_l, rready_l : std_logic := '0';
  signal bresp, rresp : std_logic_vector(1 downto 0);

  -- --------------------------------------------------- descriptor master
  signal d_arvalid, d_arready, d_rvalid, d_rready, d_rlast : std_logic := '0';
  signal d_araddr  : std_logic_vector(ADDR_W-1 downto 0);
  signal d_arlen   : std_logic_vector(7 downto 0);
  signal d_arsize  : std_logic_vector(2 downto 0);
  signal d_arburst : std_logic_vector(1 downto 0);
  signal d_rdata   : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');
  -- case 21: the descriptor slave refuses to answer AR, so the fetch must
  -- time out rather than wait forever
  signal d_deaf    : std_logic := '0';

  -- ------------------------------------------------- weight/scale masters
  signal m_arvalid, m_arready, m_rvalid, m_rready, m_rlast :
    std_logic_vector(NP_ALL-1 downto 0) := (others => '0');
  signal m_araddr  : std_logic_vector(NP_ALL*ADDR_W-1 downto 0);
  signal m_arlen   : std_logic_vector(NP_ALL*8-1 downto 0);
  signal m_arsize  : std_logic_vector(NP_ALL*3-1 downto 0);
  signal m_arburst : std_logic_vector(NP_ALL*2-1 downto 0);
  signal m_rdata   : std_logic_vector(NP_ALL*AXI_DW-1 downto 0)
                     := (others => '0');

  -- --------------------------------------------------------- activations
  signal x_we    : std_logic := '0';
  signal x_waddr : std_logic_vector(15 downto 0) := (others => '0');
  signal x_wdata : std_logic_vector(15 downto 0) := (others => '0');
  signal x_gwe   : std_logic := '0';
  signal x_gaddr : std_logic_vector(15 downto 0) := (others => '0');
  signal x_gdata : std_logic_vector(127 downto 0) := (others => '0');
  signal x_gbe   : std_logic_vector(7 downto 0) := (others => '0');
  -- the first write's lane enables for a split group (XG); the second write takes the
  -- complement.  Halves, alternate lanes, pairs, one lane.
  type xg_split_t is array (0 to 3) of std_logic_vector(7 downto 0);
  constant xg_split : xg_split_t := ("00001111", "01010101", "00110011", "10000000");

  -- -------------------------------------------------------------- result
  signal y_we   : std_logic;
  signal y_addr : std_logic_vector(15 downto 0);
  signal y_data : std_logic_vector(RI*64-1 downto 0);
  signal y_mask : std_logic_vector(RI-1 downto 0);
  signal y_exp_o : std_logic_vector(31 downto 0);
  signal job_done, job_err : std_logic;

  -- --------------------------------------------- the trace, as loaded data
  type beat_v is array(0 to MAXBEAT-1) of std_logic_vector(AXI_DW-1 downto 0);
  type beat_a is array(0 to NP_ALL-1) of beat_v;
  shared variable img : beat_a := (others => (others => (others => '0')));

  type xm_t is array(0 to MAXCOLS-1) of std_logic_vector(15 downto 0);
  shared variable xv : xm_t := (others => (others => '0'));

  type row_t is array(0 to MAXROWS-1) of std_logic_vector(63 downto 0);
  shared variable e_ymant : row_t := (others => (others => '0'));

  type cb_t is array(0 to 15) of std_logic_vector(7 downto 0);
  shared variable cbv : cb_t := (others => (others => '0'));

  type off_t is array(0 to NP_ALL-1) of integer;
  shared variable suboff : off_t := (others => 0);

  signal t_rows, t_cols, t_osh, t_wexp, t_xexp : integer := 0;
  signal t_wbeats, t_sbeats : integer := 0;
  signal e_yexp  : integer := 0;

  -- ---------------------------------------------- THE SEQUENCE DISCRIMINATOR
  -- An offset added to x_exp, by BOTH routes, so the sequence section below
  -- can run two jobs that are identical in every way a counter can see and
  -- different in exactly one register.
  --
  -- WHY x_exp AND NOT SOMETHING EASIER.  rtl/matvec_core.vhd:1031-1033 is the
  -- only place x_exp is read: y_exp = w_exp + x_exp - os_r - ns_r, in every
  -- out_mode.  The datapath never sees it.  So x_exp + 1 gives a job with
  --   * the SAME n_rows and n_cols, therefore the same tiles*nblk, therefore
  --     the same BEATS -- the quantity hw/fk33/host/fk33_run_layer.py's
  --     stale_done_check() uses, which is why that check is blind here;
  --   * BIT-IDENTICAL mantissas, so the element comparison is blind too;
  --   * y_exp differing by exactly one.
  -- One register apart is the hardest case a sequence can be asked about, and
  -- it is the real one: ffn_gate followed by ffn_up in a 9B layer is a
  -- same-shape adjacency, and stale_done_check cannot see it either.
  signal xbump : integer := 0;

  -- ------------------------------------- the stale-done window, in CYCLES
  -- Driven by the monitor process below; see its header.  mon_stale is the
  -- count of consecutive cycles, starting at the first edge AFTER a CTRL/GO
  -- write handshake, on which the DUT still asserts job_done.  The invariant
  -- is that it is zero: a completion reported after a GO must belong to that
  -- GO.  mon_worst is the largest value seen anywhere in the run, over every
  -- GO this bench writes, and mon_gos counts them so a monitor that silently
  -- observed nothing cannot pass.
  signal mon_stale : integer := 0;
  signal mon_worst : integer := 0;
  signal mon_gos   : integer := 0;

  -- The x_exp the FK33 arm is handed on its wrapper port.  Always the value
  -- the trace says is right; see the XEXP_PORT generic's comment.
  signal x_exp_port : std_logic_vector(31 downto 0) := (others => '0');
  signal e_satev : integer := 0;
  signal loaded  : boolean := false;

  -- ---------------------------------------- the descriptor image, per case
  type dword_arr is array(0 to DWORDS-1) of std_logic_vector(63 downto 0);
  signal dimg : dword_arr := (others => (others => '0'));
  -- Where each master's data actually comes from, so a "wrong base" mutation
  -- can be SERVED rather than tripping the slave's own region assert.  Without
  -- this the bench would abort on its own check instead of letting the design
  -- compute the wrong answer the mutation is asking about.
  type src_t is array(0 to NP_ALL-1) of integer;
  signal psrc  : src_t := (others => 0);
  type pb_t is array(0 to NP_ALL-1) of unsigned(ADDR_W-1 downto 0);
  signal pbase : pb_t := (others => (others => '0'));
  signal p_wbeats, p_sbeats : integer := 0;

  -- ----------------------------------------------------- per-case results
  signal nchk, nbad : integer := 0;

  -- UTILISATION COUNTER ORACLE (JC engine composition Task 1, 2026-10-07).
  -- Every R handshake per port since the last reset, counted by the bench on
  -- the clock the slaves run on.  Independent of the DUT's S_WAIT window, so
  -- equality also says no beat fell outside the window the DUT counts in.
  type ucnt_arr is array (natural range <>) of integer;
  signal mon_rb : ucnt_arr(0 to NPW + NPS - 1) := (others => 0);
  signal mclk_run : boolean := true;
  -- a450 Task 9b: the DUT's D_DUAL / U_BEATS / U_DUAL, restated (rtl/matvec_int4_desc_axi.vhd)
  constant D_CORE  : boolean := TILED and SPLIT;
  constant U_BEATS : boolean := not (TILED and SPLIT);
  constant U_DUAL  : boolean := DUAL and U_BEATS;
  function util_built return std_logic is
  begin
    if U_BEATS then return '1'; else return '0'; end if;
  end function;
  -- The counters have exactly ONE driver, the capture process.  The driver
  -- process asks for a clear with `cap_clr` rather than assigning them: two
  -- processes driving one unresolved signal does not merely misbehave, GHDL
  -- refuses to elaborate it.
  signal cap_clr    : std_logic := '0';
  signal cap_en     : std_logic := '0';
  signal nfail      : integer := 0;
  signal ncase_run  : integer := 0;

  function lift (off : integer) return unsigned is
  begin
    return to_unsigned(off, ADDR_W)
         + shift_left(to_unsigned(BASE_HI, ADDR_W), 32);
  end function;

  function tokis (t : string; s : string) return boolean is
  begin
    if s'length > t'length then return false; end if;
    if t(t'low to t'low + s'length - 1) /= s then return false; end if;
    if t'length = s'length then return true; end if;
    return t(t'low + s'length) = ' ';
  end function;

  function u32(v : integer) return std_logic_vector is
  begin
    return std_logic_vector(to_signed(v, 32));
  end function;

  -- ------------------------------------------------- the AXU3EG arm's wires
  signal b_awaddr, b_araddr : std_logic_vector(7 downto 0) := (others => '0');
  signal b_wdata, b_rdata   : std_logic_vector(31 downto 0) := (others => '0');
  signal b_awvalid, b_awready, b_wvalid, b_wready : std_logic := '0';
  signal b_bvalid, b_bready : std_logic := '0';
  signal b_arvalid, b_arready, b_rvalid, b_rready : std_logic := '0';
  signal b_bresp, b_rresp : std_logic_vector(1 downto 0);

  signal bd_arvalid, bd_arready, bd_rvalid, bd_rready, bd_rlast : std_logic := '0';
  signal bd_araddr  : std_logic_vector(ADDR_W-1 downto 0);
  signal bd_arlen   : std_logic_vector(7 downto 0);
  signal bd_arsize  : std_logic_vector(2 downto 0);
  signal bd_arburst : std_logic_vector(1 downto 0);
  signal bd_rdata   : std_logic_vector(B_DW-1 downto 0) := (others => '0');

  -- Weight/scale masters, TIED OFF.  An accepted descriptor therefore leaves
  -- this DUT busy for ever and a refused one raises err, which is precisely
  -- the distinction the shape sweep is asking about.
  signal bm_arvalid, bm_rready : std_logic_vector(B_NPALL-1 downto 0);
  signal bm_araddr  : std_logic_vector(B_NPALL*ADDR_W-1 downto 0);
  signal bm_arlen   : std_logic_vector(B_NPALL*8-1 downto 0);
  signal bm_arsize  : std_logic_vector(B_NPALL*3-1 downto 0);
  signal bm_arburst : std_logic_vector(B_NPALL*2-1 downto 0);
  signal b_ywe      : std_logic;
  signal b_yaddr    : std_logic_vector(15 downto 0);
  signal b_ydata    : std_logic_vector(B_RI*64-1 downto 0);
  signal b_ymask    : std_logic_vector(B_RI-1 downto 0);
  signal b_yexp     : std_logic_vector(31 downto 0);
  signal b_done, b_err : std_logic;

  type bword_arr is array(0 to B_WORDS-1) of std_logic_vector(63 downto 0);
  signal bimg : bword_arr := (others => (others => '0'));
begin
  -- =====================================================================
  -- Clocks.  Two generate arms, never a clock through a signal assignment.
  -- =====================================================================
  g_one_clk : if not DUAL generate
    ck : process
    begin
      while not finished loop
        clk <= '0'; mclk <= '0'; wait for 5 ns;
        clk <= '1'; mclk <= '1'; wait for 5 ns;
      end loop;
      wait;
    end process;
  end generate;

  g_two_clk : if DUAL generate
    ckc : process
    begin
      while not finished loop
        clk <= '0'; wait for 5 ns; clk <= '1'; wait for 5 ns;
      end loop;
      wait;
    end process;
    ckm : process
    begin
      while not finished loop
        -- mclk_run: the UTIL_DATA timeout case stops the AXI clock
        if not mclk_run then wait until mclk_run or finished; end if;
        mclk <= '0'; wait for ACLK_HALF_PS * 1 ps;
        mclk <= '1'; wait for ACLK_HALF_PS * 1 ps;
      end loop;
      wait;
    end process;
  end generate;

  -- The wrapper-port x_exp.  Always the trace's own value; the descriptor
  -- word is what changes under XEXP_PORT, not this.
  x_exp_port <= u32(t_xexp + xbump);

  -- =====================================================================
  dut : entity work.matvec_int4_desc_axi
    generic map(BLK => BLK, ROWS_IF => RI, NPORTS_W => NPW, NPORTS_S => NPS,
                AXI_DW => AXI_DW, ADDR_W => ADDR_W,
                MAXCOLS => MAXCOLS, MAXROWS_BFP => MAXROWS,
                FIFO_DEPTH => 256, MAXB => MAXB, MAXOUT => 16,
                DESC_MAXB => 16, WDOG_LIMIT => 4096,
                USE_XEXP_PORT => XEXP_PORT,
                DUAL_CLK => DUAL, CB_STYLE => CB_STYLE, FAST_POP => FASTP,
                A_TILED => TILED, A_CLK_SPLIT => SPLIT, A_X_WIDE => XG,
                SHAPE_FAST => SHF,
                C_S_AXI_ADDR_WIDTH => 8)
    port map(
      s_axi_aclk => clk, s_axi_aresetn => aresetn, m_aclk => mclk,
      s_axi_awaddr => awaddr, s_axi_awprot => "000",
      s_axi_awvalid => awvalid, s_axi_awready => awready,
      s_axi_wdata => wdata, s_axi_wstrb => wstrb,
      s_axi_wvalid => wvalid, s_axi_wready => wready,
      s_axi_bresp => bresp, s_axi_bvalid => bvalid, s_axi_bready => bready,
      s_axi_araddr => araddr_l, s_axi_arprot => "000",
      s_axi_arvalid => arvalid_l, s_axi_arready => arready_l,
      s_axi_rdata => rdata_l, s_axi_rresp => rresp,
      s_axi_rvalid => rvalid_l, s_axi_rready => rready_l,

      d_arvalid => d_arvalid, d_arready => d_arready, d_araddr => d_araddr,
      d_arlen => d_arlen, d_arsize => d_arsize, d_arburst => d_arburst,
      d_rvalid => d_rvalid, d_rready => d_rready, d_rdata => d_rdata,
      d_rlast => d_rlast,

      m_arvalid => m_arvalid, m_arready => m_arready,
      m_araddr => m_araddr, m_arlen => m_arlen,
      m_arsize => m_arsize, m_arburst => m_arburst,
      m_rvalid => m_rvalid, m_rready => m_rready,
      m_rdata => m_rdata, m_rlast => m_rlast,

      x_we => x_we, x_waddr => x_waddr, x_wdata => x_wdata,
      x_gwe => x_gwe, x_gaddr => x_gaddr, x_gdata => x_gdata, x_gbe => x_gbe,
      -- Driven unconditionally.  At USE_XEXP_PORT = false the design ignores
      -- it, so there is nothing to guard; at true it is the ONLY correct
      -- source, because the descriptor word is sabotaged in that case.
      x_exp_in => x_exp_port,

      y_we => y_we, y_addr => y_addr, y_data => y_data, y_mask => y_mask,
      y_exp_o => y_exp_o, job_done => job_done, job_err => job_err);

  -- =====================================================================
  -- The descriptor slave.  One contiguous DBEATS-beat region at DESC_OFF.
  -- It checks the high address half and the offset, so a truncated or
  -- wandering pointer is caught here rather than being served silently.
  -- =====================================================================
  dslv : process
    variable a  : unsigned(ADDR_W-1 downto 0);
    variable n, idx : integer;
    variable b  : std_logic_vector(AXI_DW-1 downto 0);
    -- the descriptor port's clock: clk under D_CORE, mclk otherwise
    procedure wait_d is
    begin
      if D_CORE then wait until rising_edge(clk); else wait until rising_edge(mclk); end if;
    end procedure;
  begin
    d_arready <= '0'; d_rvalid <= '0'; d_rlast <= '0';
    wait until aresetn = '1';
    loop
      d_arready <= '0';
      while d_arvalid = '0' or d_deaf = '1' loop
        wait_d;
      end loop;
      a := unsigned(d_araddr);
      n := to_integer(unsigned(d_arlen)) + 1;

      assert d_arburst = "01"
        report "descriptor master: burst IS NOT INCR" severity failure;
      assert to_integer(shift_right(a, 32)) = BASE_HI
        report "descriptor master: address high half is " &
               integer'image(to_integer(shift_right(a, 32))) &
               ", expected " & integer'image(BASE_HI) &
               " -- DESC_PTR was truncated" severity failure;
      assert a(LSB-1 downto 0) = to_unsigned(0, LSB)
        report "descriptor master: address IS NOT beat aligned"
        severity failure;
      idx := to_integer(a - lift(DESC_OFF)) / PORT_B;
      assert idx >= 0 and idx + n <= DBEATS
        report "descriptor master: burst of " & integer'image(n) &
               " from beat " & integer'image(idx) &
               " runs outside the " & integer'image(DBEATS) &
               "-beat descriptor -- MISMATCH" severity failure;

      d_arready <= '1'; wait_d; d_arready <= '0';
      for i in 0 to n-1 loop
        b := (others => '0');
        for j in 0 to WPB-1 loop
          if (idx + i) * WPB + j < DWORDS then
            b((j+1)*64-1 downto j*64) := dimg((idx + i) * WPB + j);
          end if;
        end loop;
        d_rdata  <= b;
        d_rvalid <= '1';
        if i = n-1 then d_rlast <= '1'; else d_rlast <= '0'; end if;
        loop
          wait_d;
          exit when d_rready = '1';
        end loop;
      end loop;
      d_rvalid <= '0'; d_rlast <= '0';
    end loop;
  end process;

  -- THE DESCRIPTOR PORT'S CLOCK (a450 Task 9b).  Under D_CORE every transition of the
  -- DUT's descriptor-port outputs must land on a rising edge of clk: a fetch still on
  -- mclk (D_DUAL left true) moves them on mclk edges, two thirds of which are not clk
  -- edges at ACLK_HALF_PS = 3000, and the slave above, now on clk, would hide that.
  g_dclk : if D_CORE generate
    dchk : process(d_arvalid, d_rready, d_araddr, d_arlen)
    begin
      if now > 0 ns and not (rising_edge(clk) or (clk = '1' and clk'last_event = 0 ns)) then
        report "descriptor port moved off a clk edge at " & time'image(now) &
               ": the fetch is not single-clock on clk (D_DUAL) MISMATCH" severity failure;
      end if;
    end process;
  end generate;

  -- =====================================================================
  -- THE DRAIN PROBE.  Only elaborated under PROBE, so the two pre-existing
  -- instances of this architecture are untouched.
  --
  -- WHY THIS WINDOW AND NOT ANOTHER.  TRACK POPPORT declined to measure a
  -- cadence through matvec_core because the array's acceptance pattern, not
  -- the FIFO's read-issue condition, decides when a word moves.  The
  -- DESCRIPTOR fetch has no such problem: matvec_int4_desc_axi.vhd:640 is
  --   d_qr <= '1' when st = S_R else '0';
  -- so for the whole of the capture the consumer is unconditionally open and
  -- the only thing between the beats and `dw` is the read-issue condition
  -- FAST_POP selects.  It is the same 10-beat drain TRACK POPCOVER timed in
  -- isolation, reached here through the real descriptor plane.
  --
  -- The supply side cannot be the bottleneck and that is arithmetic, not
  -- hope: the descriptor slave above serves back-to-back with no stall in the
  -- mclk domain, and at DUAL the mclk period is 6 ns against the core's 10,
  -- so a beat arrives every 0.6 core cycles against a pop every 1.0 (fast) or
  -- 1.5 (shipping).
  --
  -- MEASURED IN TIME, NOT IN SAMPLED CYCLES.  `now` is exact; a counter
  -- incremented on clk and sampled on mclk is a race in a simulator that
  -- samples atomically, and would read one cycle either way depending on
  -- delta order.  The reported number is the window divided by the core
  -- period, so it is quotable as core cycles without ever having been
  -- sampled across a domain.
  -- =====================================================================
  g_probe : if PROBE generate
    pr : process
      variable t_ar, t_r, t_w : time;
      variable nb : integer := 0;
    begin
      probe_o <= -1; supply_o <= -1; weight_o <= -1; beats_o <= -1;
      wait until aresetn = '1';
      -- The FIRST descriptor fetch of the run, so both arms measure the same
      -- descriptor, and only that one: ARMED ONCE, then the process parks.
      loop
        if D_CORE then wait until rising_edge(clk); else wait until rising_edge(mclk); end if;
        exit when d_arvalid = '1' and d_arready = '1';
      end loop;
      t_ar := now;
      -- THE CONTROL, and it is the reason the drain number is attributable at
      -- all: the last descriptor R handshake.  The slave serves back to back
      -- and the descriptor FIFO is DESC_FIFO = 64 deep against DBEATS = 10, so
      -- it never fills and `rready` never drops -- the supply is flat out and
      -- must land at the SAME nanosecond in both arms.  If it does not, the
      -- difference below is not the drain and the bench says so.
      while nb < DBEATS loop
        if D_CORE then wait until rising_edge(clk); else wait until rising_edge(mclk); end if;
        if d_rvalid = '1' and d_rready = '1' then nb := nb + 1; end if;
      end loop;
      t_r := now;
      supply_o <= (now - t_ar) / 1 ns;
      -- The first weight AR of the job.  Everything between the last captured
      -- beat and this edge is a fixed walk through S_CHECK, S_SHAPE, S_SHAPE_C
      -- and S_CB, identical in both arms, so the whole window differs by the
      -- drain and by nothing else.
      loop
        wait until rising_edge(mclk);
        exit when m_arvalid /= (m_arvalid'range => '0');
      end loop;
      probe_o <= (now - t_ar) / 1 ns;
      t_w := now;

      -- ------------------------------------------------ THE WEIGHT WINDOW
      -- From the job's first weight AR to its `job_done`.  This is where the
      -- CORE's copy of the lever lives, and the first window cannot see it:
      -- `probe_o` closes before a single weight beat has moved.
      --
      -- IT IS A DETECTOR, NOT A DRAIN MEASUREMENT, AND THE DIFFERENCE MATTERS.
      -- The weight slaves stall on an LFSR, and the LFSR advances once per
      -- `tick`, so the moment the two arms' timing diverges their stall
      -- REALISATIONS diverge too.  The elapsed time is therefore a composite
      -- of the pop cadence and a different stall pattern, and no number taken
      -- from it is attributable to the read-issue condition alone.  What it
      -- CAN say, two-sided and robustly, is that the arms differ and in which
      -- direction -- which is exactly the question "did the lever reach
      -- :690", and is why the wrapper checks an ORDER and not a magnitude.
      --
      -- `beats_o` is the control that keeps even that honest: the same number
      -- of weight and scale beats must cross in both arms.  A faster arm that
      -- moved FEWER beats has not gone faster, it has gone wrong.
      while job_done = '0' loop
        wait until rising_edge(mclk);
        for p in 0 to NP_ALL-1 loop
          if m_rvalid(p) = '1' and m_rready(p) = '1' then nb := nb + 1; end if;
        end loop;
      end loop;
      weight_o <= (now - t_w) / 1 ns;
      beats_o  <= nb - DBEATS;

      report "DRAIN PROBE [FASTP=" & boolean'image(FASTP) &
             "]: descriptor AR to last descriptor R = " &
             integer'image((t_r - t_ar) / 1 ns) &
             " ns (supply control), to first weight AR = " &
             integer'image((t_w - t_ar) / 1 ns) &
             " ns (drain), first weight AR to job_done = " &
             integer'image((now - t_w) / 1 ns) & " ns over " &
             integer'image(nb - DBEATS) & " weight beats, DBEATS=" &
             integer'image(DBEATS) severity note;
      wait;
    end process;
  end generate;

  -- =====================================================================
  -- One AXI slave per weight/scale master.  Same structure and the same
  -- three structural checks as sim/tb_matvec_fk33.vhd, with `psrc` added so
  -- that a deliberately wrong base can be SERVED instead of aborting the run.
  -- =====================================================================
  rbmon : process(mclk)
    variable c : ucnt_arr(0 to NP_ALL-1) := (others => 0);
  begin
    if rising_edge(mclk) then
      if aresetn = '0' then
        c := (others => 0);
      else
        for p in 0 to NP_ALL-1 loop
          if m_rvalid(p) = '1' and m_rready(p) = '1' then c(p) := c(p) + 1; end if;
        end loop;
      end if;
      mon_rb <= c;
    end if;
  end process;

  slaves : for p in 0 to NP_ALL-1 generate
    slv : process
      variable lf : unsigned(15 downto 0) := to_unsigned(4919 + p*277, 16);
      variable a  : unsigned(ADDR_W-1 downto 0);
      variable d  : unsigned(ADDR_W-1 downto 0);
      variable n, idx, lim : integer;
      procedure tick is
      begin
        wait until rising_edge(mclk);
        lf := lf(14 downto 0) & (lf(15) xor lf(13) xor lf(12) xor lf(10));
      end procedure;
    begin
      m_arready(p) <= '0'; m_rvalid(p) <= '0'; m_rlast(p) <= '0';
      wait until aresetn = '1';
      loop
        m_arready(p) <= '0';
        while m_arvalid(p) = '0' loop tick; end loop;
        if STALL > 1 then
          while (to_integer(lf) mod STALL) = 0 loop tick; end loop;
        end if;
        a := unsigned(m_araddr((p+1)*ADDR_W-1 downto p*ADDR_W));
        n := to_integer(unsigned(m_arlen((p+1)*8-1 downto p*8))) + 1;
        if p < NPW then lim := p_wbeats; else lim := p_sbeats; end if;

        assert m_arburst((p+1)*2-1 downto p*2) = "01"
          report "port " & integer'image(p) & ": burst IS NOT INCR"
          severity failure;
        assert to_integer(shift_right(a, 32)) = BASE_HI
          report "port " & integer'image(p) & ": address high half is " &
                 integer'image(to_integer(shift_right(a, 32))) &
                 ", expected " & integer'image(BASE_HI) &
                 " -- the base was truncated" severity failure;

        d := a - pbase(p);
        assert d(LSB-1 downto 0) = to_unsigned(0, LSB)
          report "port " & integer'image(p) &
                 ": address IS NOT beat aligned" severity failure;
        assert to_integer(shift_right(d, LSB + BSEL)) = 0
          report "port " & integer'image(p) &
                 ": read address is outside its own sub-region -- MISMATCH"
          severity failure;
        idx := to_integer(d(LSB + BSEL - 1 downto LSB));
        assert idx + n <= lim
          report "port " & integer'image(p) & ": burst of " &
                 integer'image(n) & " from beat " & integer'image(idx) &
                 " runs past the " & integer'image(lim) &
                 " beats programmed -- MISMATCH" severity failure;

        m_arready(p) <= '1'; tick; m_arready(p) <= '0';
        for i in 0 to n-1 loop
          if STALL > 1 then
            m_rvalid(p) <= '0';
            while (to_integer(lf) mod STALL) = 0 loop tick; end loop;
          end if;
          m_rdata((p+1)*AXI_DW-1 downto p*AXI_DW) <= img(psrc(p))(idx + i);
          m_rvalid(p) <= '1';
          if i = n-1 then m_rlast(p) <= '1'; else m_rlast(p) <= '0'; end if;
          loop
            tick;
            exit when m_rready(p) = '1';
          end loop;
        end loop;
        m_rvalid(p) <= '0'; m_rlast(p) <= '0';
      end loop;
    end process;
  end generate;

  -- =====================================================================
  -- THE AXU3EG ARM.  Same entity, ROWS_IF=4 / AXI_DW=128 / NPORTS_S=1, which
  -- is the geometry where GRP = 2.  It exists ONLY so the shape sweep can
  -- exercise the ceil in s_beats = ceil(w_beats/GRP); it is never given a
  -- weight byte and never expected to compute anything.
  -- =====================================================================
  dutb : entity work.matvec_int4_desc_axi
    generic map(BLK => BLK, ROWS_IF => B_RI, NPORTS_W => B_NPW,
                NPORTS_S => B_NPS, AXI_DW => B_DW, ADDR_W => ADDR_W,
                MAXCOLS => B_COLS, MAXROWS_BFP => B_ROWS,
                FIFO_DEPTH => 64, MAXB => MAXB, MAXOUT => 2,
                DESC_MAXB => 16, WDOG_LIMIT => 4096,
                DUAL_CLK => false, CB_STYLE => CB_STYLE, FAST_POP => FASTP,
                SHAPE_FAST => SHF,
                C_S_AXI_ADDR_WIDTH => 8)
    port map(
      s_axi_aclk => clk, s_axi_aresetn => aresetn, m_aclk => clk,
      s_axi_awaddr => b_awaddr, s_axi_awprot => "000",
      s_axi_awvalid => b_awvalid, s_axi_awready => b_awready,
      s_axi_wdata => b_wdata, s_axi_wstrb => "1111",
      s_axi_wvalid => b_wvalid, s_axi_wready => b_wready,
      s_axi_bresp => b_bresp, s_axi_bvalid => b_bvalid, s_axi_bready => b_bready,
      s_axi_araddr => b_araddr, s_axi_arprot => "000",
      s_axi_arvalid => b_arvalid, s_axi_arready => b_arready,
      s_axi_rdata => b_rdata, s_axi_rresp => b_rresp,
      s_axi_rvalid => b_rvalid, s_axi_rready => b_rready,

      d_arvalid => bd_arvalid, d_arready => bd_arready, d_araddr => bd_araddr,
      d_arlen => bd_arlen, d_arsize => bd_arsize, d_arburst => bd_arburst,
      d_rvalid => bd_rvalid, d_rready => bd_rready, d_rdata => bd_rdata,
      d_rlast => bd_rlast,

      m_arvalid => bm_arvalid, m_arready => (others => '0'),
      m_araddr => bm_araddr, m_arlen => bm_arlen,
      m_arsize => bm_arsize, m_arburst => bm_arburst,
      m_rvalid => (others => '0'), m_rready => bm_rready,
      m_rdata => (others => '0'), m_rlast => (others => '0'),

      x_we => '0', x_waddr => (others => '0'), x_wdata => (others => '0'),
      x_exp_in => (others => '0'),

      y_we => b_ywe, y_addr => b_yaddr, y_data => b_ydata, y_mask => b_ymask,
      y_exp_o => b_yexp, job_done => b_done, job_err => b_err);

  -- The AXU3EG arm's descriptor slave.  Same structure and the same three
  -- structural checks as the FK33 one above, at B_DW and B_BEATS.
  bdslv : process
    variable a  : unsigned(ADDR_W-1 downto 0);
    variable n, idx : integer;
    variable b  : std_logic_vector(B_DW-1 downto 0);
  begin
    bd_arready <= '0'; bd_rvalid <= '0'; bd_rlast <= '0';
    wait until aresetn = '1';
    loop
      bd_arready <= '0';
      while bd_arvalid = '0' loop wait until rising_edge(clk); end loop;
      a := unsigned(bd_araddr);
      n := to_integer(unsigned(bd_arlen)) + 1;
      assert bd_arburst = "01"
        report "AXU3EG arm descriptor master: burst IS NOT INCR"
        severity failure;
      assert to_integer(shift_right(a, 32)) = BASE_HI
        report "AXU3EG arm descriptor master: address high half IS WRONG"
        severity failure;
      idx := to_integer(a - lift(B_DOFF)) / B_PORTB;
      assert idx >= 0 and idx + n <= B_BEATS
        report "AXU3EG arm descriptor master: burst of " & integer'image(n) &
               " from beat " & integer'image(idx) & " runs outside the " &
               integer'image(B_BEATS) & "-beat descriptor -- MISMATCH"
        severity failure;
      bd_arready <= '1'; wait until rising_edge(clk); bd_arready <= '0';
      for i in 0 to n-1 loop
        b := (others => '0');
        for j in 0 to B_WPB-1 loop
          if (idx + i) * B_WPB + j < B_WORDS then
            b((j+1)*64-1 downto j*64) := bimg((idx + i) * B_WPB + j);
          end if;
        end loop;
        bd_rdata  <= b;
        bd_rvalid <= '1';
        if i = n-1 then bd_rlast <= '1'; else bd_rlast <= '0'; end if;
        loop
          wait until rising_edge(clk);
          exit when bd_rready = '1';
        end loop;
      end loop;
      bd_rvalid <= '0'; bd_rlast <= '0';
    end loop;
  end process;

  -- =====================================================================
  -- The trace loader.  Identical parse to sim/tb_matvec_fk33.vhd, except the
  -- codebook and the sub-region offsets are STORED rather than driven: they
  -- are descriptor fields now, not ports.
  -- =====================================================================
  load : process
    file     tf : text open read_mode is TRACE;
    variable l  : line;
    variable tok : string(1 to 12);
    variable c  : character;
    variable slen, a, b, v : integer;
    variable h16 : std_logic_vector(15 downto 0);
    variable h64 : std_logic_vector(63 downto 0);
    variable hbe : std_logic_vector(AXI_DW-1 downto 0);
    variable good, saw_end : boolean;
    variable gRI, gNPW, gNPS, gDW, gBLK, gGRP : integer;
    variable M, K, NB, osh, wev, xev : integer;
    variable nimg : integer := 0;
  begin
    saw_end := false;
    while not endfile(tf) loop
      readline(tf, l);
      if l'length = 0 then next; end if;
      read(l, c, good);
      if not good or c = '#' then next; end if;
      tok := (others => ' '); slen := 1; tok(1) := c;
      loop
        read(l, c, good);
        exit when not good or c = ' ';
        slen := slen + 1; tok(slen) := c;
      end loop;

      if tokis(tok, "GEOM") then
        read(l, gRI); read(l, gNPW); read(l, gNPS);
        read(l, gDW); read(l, gBLK); read(l, gGRP);
        assert gRI = RI and gNPW = NPW and gNPS = NPS
               and gDW = AXI_DW and gBLK = BLK
          report "trace GEOMETRY IS WRONG for this testbench"
          severity failure;
      elsif tokis(tok, "DIMS") then
        read(l, M); read(l, K); read(l, NB);
        read(l, osh); read(l, wev); read(l, xev);
        assert M <= MAXROWS and K <= MAXCOLS
          report "trace shape does not fit this testbench's arrays"
          severity failure;
        t_rows <= M; t_cols <= K;
        t_osh <= osh; t_wexp <= wev; t_xexp <= xev;
      elsif tokis(tok, "CB") then
        read(l, a); read(l, v);
        cbv(a) := std_logic_vector(to_signed(v, 8));
      elsif tokis(tok, "X") then
        read(l, a); hread(l, h16); xv(a) := h16;
      elsif tokis(tok, "WSUB") then
        read(l, a); read(l, v); suboff(a) := v;
      elsif tokis(tok, "SSUB") then
        read(l, a); read(l, v); suboff(NPW + a) := v;
      elsif tokis(tok, "WBEATS") then
        read(l, v);
        assert v <= MAXBEAT report "WBEATS exceeds MAXBEAT" severity failure;
        t_wbeats <= v;
      elsif tokis(tok, "SBEATS") then
        read(l, v);
        assert v <= MAXBEAT report "SBEATS exceeds MAXBEAT" severity failure;
        t_sbeats <= v;
      elsif tokis(tok, "IMG") then
        read(l, a); read(l, b); hread(l, hbe);
        img(a)(b) := hbe;
        nimg := nimg + 1;
      elsif tokis(tok, "YMANT") then
        read(l, a); hread(l, h64); e_ymant(a) := h64;
      elsif tokis(tok, "YEXP") then
        read(l, a); e_yexp <= a;
      elsif tokis(tok, "SATEV") then
        read(l, a); e_satev <= a;
      elsif tokis(tok, "END") then
        saw_end := true;
      end if;
    end loop;
    assert saw_end
      report "the trace has no END line: it IS NOT complete, so nothing " &
             "below this point means anything"
      severity failure;
    report "loaded " & integer'image(nimg) & " sub-region beats from " & TRACE
      severity note;
    wait for 1 ns;
    loaded <= true;
    wait;
  end process;

  -- =====================================================================
  -- Result capture off the core's own y bus.  Enabled per case so a mutation
  -- that is supposed to produce nothing is caught producing something.
  -- =====================================================================
  ycap : process(clk)
    variable r  : integer;
    variable nc, nb : integer;
    variable got, want : std_logic_vector(63 downto 0);
  begin
    if rising_edge(clk) then
      nc := nchk; nb := nbad;
      if cap_clr = '1' then
        nc := 0; nb := 0;
      end if;
      if y_we = '1' and cap_en = '1' then
        for rr in 0 to RI-1 loop
          if y_mask(rr) = '1' then
            r    := to_integer(unsigned(y_addr)) + rr;
            got  := y_data(rr*64+63 downto rr*64);
            if r < MAXROWS then want := e_ymant(r);
            else want := (others => '0'); end if;
            nc := nc + 1;
            if got /= want then nb := nb + 1; end if;
          end if;
        end loop;
      end if;
      nchk <= nc; nbad <= nb;
    end if;
  end process;

  -- =====================================================================
  -- THE STALE-DONE MONITOR.  Cycle-accurate, and independent of how fast this
  -- bench's AXI-Lite procedures happen to be.
  --
  -- WHY IT IS NOT ENOUGH TO READ STATUS AFTER THE GO AND LOOK.  The bench's
  -- own awr/ard pair puts the AR handshake three cycles after the AW/W
  -- handshake, and the pre-fix window was three cycles wide, so the register
  -- read landed on the LAST stale cycle with one cycle to spare.  A check that
  -- narrow is measuring the testbench, not the design: one extra `wait until
  -- rising_edge(clk)` anywhere in awr would have hidden the defect completely
  -- and the row would still have said PASS.  So the window is measured
  -- DIRECTLY, off the job_done port, in clock cycles, and the register read is
  -- kept as the separate statement about what a host actually sees.
  --
  -- The GO is detected on the AW/W handshake rather than on any DUT internal:
  -- awready and wready are the DUT's own outputs and are high together for
  -- exactly one cycle, so this fires once per GO write and observes only
  -- ports.  The AXU3EG arm has its own handshake signals and is not seen here.
  --
  -- Counting stops at the first cycle job_done is low, so a later legitimate
  -- completion of the job that GO started is never counted; STALE_CAP bounds
  -- it anyway, against a design that leaves done_l set for ever.
  -- =====================================================================
  stale_mon : process(clk)
    constant STALE_CAP : integer := 16;
    variable arm : boolean := false;
  begin
    if rising_edge(clk) then
      if awready = '1' and wready = '1'
         and awaddr = x"08" and wdata(0) = '1' then
        arm := true;
        mon_stale <= 0;
        mon_gos   <= mon_gos + 1;
      elsif arm then
        if job_done = '1' and mon_stale < STALE_CAP then
          mon_stale <= mon_stale + 1;
          if mon_stale + 1 > mon_worst then mon_worst <= mon_stale + 1; end if;
        else
          arm := false;
        end if;
      end if;
    end if;
  end process;

  -- =====================================================================
  -- The driver: build, program, run, judge -- once per case.
  -- =====================================================================
  drv : process
    -- the XG load's own accounting (enabled lanes, disabled lanes, writes)
    variable xg_nlane, xg_noff, xg_nwr : natural := 0;
    variable rd : std_logic_vector(31 downto 0);
    variable ec : integer;
    variable st : std_logic_vector(31 downto 0);
    variable tmo : integer;
    variable nerr : integer := 0;
    variable ok  : boolean;
    variable ptr : unsigned(63 downto 0);
    variable lo, hi : std_logic_vector(31 downto 0);
    variable got, want : std_logic_vector(63 downto 0);
    variable nrb, nrbad : integer;
    -- What each case ACTUALLY reported, kept so the cross-case distinctness
    -- check below can run on observations rather than on expectations.  A
    -- distinctness check over CASE_INFO would be a statement about this file
    -- and would pass with the gateware ripped out.
    variable obs_code : exp_t := (others => -1);
    variable obs_info : exp_t := (others => -1);
    variable ndup : integer := 0;
    -- the shape sweep
    variable rw, cl, wbx, sbx, wbm, sbm : integer;
    variable n_legal, n_teeth : integer := 0;
    variable bst : std_logic_vector(31 downto 0);
    -- the back-to-back sequence section
    variable q_beats : exp_t := (others => -1);   -- BEATS, per sequence job
    variable q_yexp  : exp_t := (others => -1);   -- Y_EXP, per sequence job
    variable q_stale : integer := 0;              -- stale STATUS reads seen
    variable q_want  : integer;
    -- the utilisation counter check, after the sequence section
    variable u_cyc_sum, u_beat_sum, u_wsum, u_nbad, u_tol : integer := 0;
    variable u_v : ucnt_arr(0 to NP_ALL) := (others => 0);
    variable u_lo, u_hi : std_logic_vector(31 downto 0);
    variable u_wd, u_rd, u_to : boolean;
    variable u_n : integer;
    variable u_rr : std_logic_vector(1 downto 0);

    procedure awr(addr : natural; d : std_logic_vector(31 downto 0)) is
    begin
      wait until rising_edge(clk);
      awaddr <= std_logic_vector(to_unsigned(addr, 8));
      wdata  <= d; awvalid <= '1'; wvalid <= '1'; bready <= '1';
      loop
        wait until rising_edge(clk);
        exit when awready = '1' and wready = '1';
      end loop;
      awvalid <= '0'; wvalid <= '0';
      loop
        wait until rising_edge(clk);
        exit when bvalid = '1';
      end loop;
      bready <= '0';
    end procedure;

    procedure ard(addr : natural; d : out std_logic_vector(31 downto 0)) is
    begin
      wait until rising_edge(clk);
      araddr_l <= std_logic_vector(to_unsigned(addr, 8));
      arvalid_l <= '1'; rready_l <= '1';
      loop
        wait until rising_edge(clk);
        exit when rvalid_l = '1';
      end loop;
      d := rdata_l;
      arvalid_l <= '0'; rready_l <= '0';
      wait until rising_edge(clk);
    end procedure;

    -- Build the descriptor image for case `mut`, and set up whatever the
    -- SLAVE side of that mutation needs.  Everything the DUT is told comes
    -- from here; nothing is passed to it any other way.
    -- AXI-Lite to the AXU3EG arm.  A second pair rather than a parameterised
    -- one: the two DUTs have separate signal sets and VHDL has no signal
    -- parameters, so this is the honest way to write it.
    procedure bawr(addr : natural; d : std_logic_vector(31 downto 0)) is
    begin
      wait until rising_edge(clk);
      b_awaddr <= std_logic_vector(to_unsigned(addr, 8));
      b_wdata  <= d; b_awvalid <= '1'; b_wvalid <= '1'; b_bready <= '1';
      loop
        wait until rising_edge(clk);
        exit when b_awready = '1' and b_wready = '1';
      end loop;
      b_awvalid <= '0'; b_wvalid <= '0';
      loop
        wait until rising_edge(clk);
        exit when b_bvalid = '1';
      end loop;
      b_bready <= '0';
    end procedure;

    procedure bard(addr : natural; d : out std_logic_vector(31 downto 0)) is
    begin
      wait until rising_edge(clk);
      b_araddr  <= std_logic_vector(to_unsigned(addr, 8));
      b_arvalid <= '1'; b_rready <= '1';
      loop
        wait until rising_edge(clk);
        exit when b_rvalid = '1';
      end loop;
      d := b_rdata;
      b_arvalid <= '0'; b_rready <= '0';
      wait until rising_edge(clk);
    end procedure;

    -- The AXU3EG arm's descriptor.  Clean in every respect except the shape
    -- and the beat counts, which are what the sweep varies.
    procedure bbuild(o_rows, o_cols, o_wb, o_sb : integer) is
      variable w : std_logic_vector(63 downto 0);
    begin
      for i in 0 to B_WORDS-1 loop bimg(i) <= (others => '0'); end loop;

      w := (others => '0');
      w(7 downto 0)   := x"00";                       -- OP_A_JOB
      w(15 downto 8)  := x"04";                       -- flags bit 2 = cb_load
      w(23 downto 16) := x"FF";
      bimg(0) <= w;
      bimg(1) <= u32(o_cols) & u32(o_rows);
      bimg(2) <= u32(t_osh) & u32(t_wexp);

      w := (others => '0');
      w(7 downto 0)   := x"00";                       -- out_mode BFP
      w(31 downto 16) := std_logic_vector(to_unsigned(B_NPW, 16));
      w(47 downto 32) := std_logic_vector(to_unsigned(B_NPS, 16));
      w(55 downto 48) := x"FF";
      bimg(3) <= w;

      for j in 0 to 7 loop
        bimg(5)(8*j+7 downto 8*j) <= cbv(j);
        bimg(6)(8*j+7 downto 8*j) <= cbv(j+8);
      end loop;

      for p in 0 to B_NPALL-1 loop
        bimg(DESC_BASE0 + p)
          <= std_logic_vector(resize(lift(16#800000# + p*16#10000#), 64));
      end loop;

      w := (others => '0');
      w(31 downto 0)  := MV4I_MAGIC;
      w(47 downto 32) := x"0001";
      bimg(B_EXT0)     <= w;
      bimg(B_EXT0 + 1) <= u32(o_sb) & u32(o_wb);
      w := (others => '0');
      w(31 downto 0) := u32(t_xexp);
      bimg(B_EXT0 + 2) <= w;
      bimg(B_EXT0 + 3) <= (others => '0');
    end procedure;

    -- `ovr` replaces the trace's shape and beat counts, for the shape sweep.
    -- Everything else -- bases, codebook, magic, pads -- stays exactly as the
    -- clean case builds it, so a refusal during the sweep can only be about
    -- the shape.
    procedure build(mut : integer;
                    ovr : boolean := false;
                    o_rows : integer := 0; o_cols : integer := 0;
                    o_wb   : integer := 0; o_sb   : integer := 0) is
      variable w : std_logic_vector(63 downto 0);
      variable flags : std_logic_vector(7 downto 0);
      variable nw, ns : integer;
      variable om : integer;
      variable osh : integer;
      variable rows, cols, wb, sb : integer;
      variable bse : unsigned(63 downto 0);
    begin
      for i in 0 to DWORDS-1 loop
        dimg(i) <= (others => '0');
      end loop;

      flags := x"04";                                  -- bit 2 = cb_load
      if mut = 14 then flags := x"00"; end if;
      if mut = 13 then null; end if;

      nw := NPW; ns := NPS;
      if mut = 3 then nw := NPW - 1; end if;
      if mut = 4 then ns := NPS - 1; end if;

      om := 0;                                          -- BFP
      if mut = 8 then om := 3; end if;

      rows := t_rows; cols := t_cols;
      if mut = 9  then rows := 0; end if;
      if mut = 10 then cols := MAXCOLS + 1; end if;

      wb := t_wbeats; sb := t_sbeats;
      if mut = 11 then wb := 0; end if;
      if mut = 20 then wb := t_wbeats / 2; end if;

      if ovr then
        rows := o_rows; cols := o_cols; wb := o_wb; sb := o_sb;
      end if;

      -- word 0: opcode, flags, src/dst regions, dst_offset
      w := (others => '0');
      if mut = 5 then w(7 downto 0) := x"04";           -- OP_VEC_NORM
      else            w(7 downto 0) := x"00"; end if;   -- OP_A_JOB
      w(15 downto 8)  := flags;
      w(23 downto 16) := x"FF";                         -- src_region  = none
      w(31 downto 24) := x"00";                         -- dst_region  = 0
      dimg(0) <= w;

      -- word 1: n_rows, n_cols
      dimg(1) <= u32(cols) & u32(rows);

      -- word 2: w_exp, out_shift.  41 is one above spec 7.4's cap of 40 and
      -- the descriptor engine does not look at this field at all, so it is the
      -- one descriptor that reaches the core and is refused there (EC_CORE).
      osh := t_osh;
      if mut = 21 then osh := 41; end if;
      dimg(2) <= u32(osh) & u32(t_wexp);

      -- word 3: out_mode, ordinal, nsub_w, nsub_s, src_region2, pad
      w := (others => '0');
      w(7 downto 0)   := std_logic_vector(to_unsigned(om, 8));
      w(31 downto 16) := std_logic_vector(to_unsigned(nw, 16));
      w(47 downto 32) := std_logic_vector(to_unsigned(ns, 16));
      w(55 downto 48) := x"FF";                         -- src_region2 = none
      if mut = 6 then w(63 downto 56) := x"01"; end if; -- D's pad byte
      dimg(3) <= w;

      -- word 4: const_base / const_exp -- D's, unused by A
      dimg(4) <= (others => '0');

      -- words 5, 6: the codebook, entry j at bits 8j+7:8j
      for j in 0 to 7 loop
        dimg(5)(8*j+7 downto 8*j) <= cbv(j);
        dimg(6)(8*j+7 downto 8*j) <= cbv(j+8);
      end loop;

      -- word 7: D's reserved word
      if mut = 7 then dimg(7) <= x"0000000000000001";
      else            dimg(7) <= (others => '0'); end if;

      -- the base array at 0x40
      for p in 0 to NP_ALL-1 loop
        bse := resize(lift(suboff(p)), 64);
        if mut = 15 and p = 7 then
          bse := bse + 64;                             -- not 4 KB aligned
        end if;
        if mut = 16 and p = NPW + 1 then
          bse(ADDR_W) := '1';                          -- a bit ADDR_W cannot reach
        end if;
        if mut = 19 and p = 7 then
          bse := resize(lift(suboff(8)), 64);          -- another sub-region
        end if;
        dimg(DESC_BASE0 + p) <= std_logic_vector(bse);
      end loop;

      -- the A extension
      w := (others => '0');
      if mut = 1 then w(31 downto 0) := x"4D563448";    -- magic off by one
      else            w(31 downto 0) := MV4I_MAGIC; end if;
      -- VERSION 3, NOT 2.  Version 2 became LEGAL on 2026-09-03 -- it is
      -- version 1 plus the A-job index in extension word 3, and the RTL
      -- accepts both.  This case must mutate to a version that is still
      -- unknown, or it stops testing the version check and starts testing
      -- nothing.  This bench CAUGHT the format change by failing here, which
      -- is the check doing its job; leaving it at 2 would have been the
      -- silent-decoration outcome.
      if mut = 2 then w(47 downto 32) := x"0003";
      else            w(47 downto 32) := x"0001"; end if;
      if mut = 13 then w(63 downto 48) := x"0001"; end if;
      dimg(EXT0) <= w;

      dimg(EXT0 + 1) <= u32(sb) & u32(wb);

      w := (others => '0');
      -- THE SABOTAGE.  Under XEXP_PORT the descriptor's own x_exp is written
      -- SEVEN TOO LARGE, so the run can only produce the reference y_exp if
      -- the design really is reading x_exp_in instead.  Seven is arbitrary and
      -- only has to be non-zero; it lands in y_exp, which the AXI-Lite
      -- readback below compares against the trace.
      if XEXP_PORT then w(31 downto 0) := u32(t_xexp + 7);
      else              w(31 downto 0) := u32(t_xexp + xbump);
      end if;
      if mut = 12 then w(63 downto 32) := x"00000001"; end if;
      dimg(EXT0 + 2) <= w;

      dimg(EXT0 + 3) <= (others => '0');

      -- ------------------------------------------------ slave-side setup
      for p in 0 to NP_ALL-1 loop
        psrc(p)  <= p;
        pbase(p) <= lift(suboff(p));
      end loop;
      if mut = 19 then
        psrc(7)  <= 8;
        pbase(7) <= lift(suboff(8));
      end if;
      -- the beat counts the SLAVE polices, which must follow the descriptor
      p_wbeats <= wb; p_sbeats <= sb;
      if mut = 11 then p_wbeats <= t_wbeats; end if;   -- 0 is rejected anyway

      d_deaf <= '0';
      if mut = 22 then d_deaf <= '1'; end if;
    end procedure;

  begin
    wait until loaded;

    -- ------------------------------------------------- one reset, one load
    aresetn <= '0';
    for i in 0 to 7 loop wait until rising_edge(clk); end loop;
    aresetn <= '1';
    wait until rising_edge(clk);

    -- Activations go in once: act_mem_striped is a RAM and is not cleared by
    -- reset, so every case below runs against the same x vector.
    if XG then
      -- One group of 8 per write, with 0..2 idle cycles between groups.  Every third
      -- group (g mod 3 = 1) goes in as TWO writes with complementary lane enables,
      -- the first under xg_split(g/3 mod 4) and the second under its complement, and
      -- x"DEAD" in each write's DISABLED lanes.  So a group port that ignores x_gbe
      -- (or ties it high anywhere between here and act_mem_dp) leaves x"DEAD" in the
      -- first write's lanes and fails the element-exact oracle.  This matters because
      -- the trace this row reads has t_cols = 4096: every group is full, and without
      -- the split no write would ever carry a disabled lane.  Lanes past t_cols are
      -- disabled as well (no such lane at 4096; kept for other shapes).
      for g in 0 to (t_cols + 7) / 8 - 1 loop
        for wr in 0 to 1 loop
          if wr = 0 or g mod 3 = 1 then
            x_gwe   <= '1';
            x_gaddr <= std_logic_vector(to_unsigned(g, 16));
            for l in 0 to 7 loop
              -- lane l is enabled in this write when it is a real element and, for a
              -- split group, belongs to this write's half of the mask
              if g*8 + l < t_cols and
                 (g mod 3 /= 1 or ((xg_split((g/3) mod 4)(l) = '1') = (wr = 0))) then
                x_gbe(l) <= '1';
                x_gdata(l*16+15 downto l*16) <= xv(g*8 + l);
                xg_nlane := xg_nlane + 1;
              else
                x_gbe(l) <= '0';
                x_gdata(l*16+15 downto l*16) <= x"DEAD";
                xg_noff := xg_noff + 1;
              end if;
            end loop;
            wait until rising_edge(clk);
            x_gwe <= '0';
            xg_nwr := xg_nwr + 1;
          end if;
        end loop;
        for i in 1 to g mod 3 loop wait until rising_edge(clk); end loop;
      end loop;
      x_gwe <= '0';
      -- the load must have written every element exactly once and carried disabled
      -- lanes, or the claim above is not what ran
      assert xg_nlane = t_cols and xg_noff > 0
        report "XG load: " & integer'image(xg_nlane) & " lanes enabled for " &
               integer'image(t_cols) & " columns, " & integer'image(xg_noff) &
               " disabled -- MISMATCH" severity failure;
      report "XG load: " & integer'image(xg_nwr) & " group writes, " &
             integer'image(xg_nlane) & " lanes enabled, " & integer'image(xg_noff) &
             " lanes disabled (x""DEAD"")" severity note;
    else
      for k in 0 to t_cols-1 loop
        x_we    <= '1';
        x_waddr <= std_logic_vector(to_unsigned(k, 16));
        x_wdata <= xv(k);
        wait until rising_edge(clk);
      end loop;
    end if;
    x_we <= '0';
    wait until rising_edge(clk);

    -- --------------------------------------------- identity of the build
    ard(16#14#, rd);
    assert rd = MV4I_MAGIC
      report "ID register IS WRONG" severity failure;
    ard(16#18#, rd);
    assert to_integer(unsigned(rd)) = ADDR_W
      report "ADDR_CAP reports " & integer'image(to_integer(unsigned(rd))) &
             ", build is " & integer'image(ADDR_W) severity failure;
    ard(16#1C#, rd);
    assert to_integer(unsigned(rd(7 downto 0)))   = NPW
       and to_integer(unsigned(rd(15 downto 8)))  = NPS
       and to_integer(unsigned(rd(23 downto 16))) = RI
       and to_integer(unsigned(rd(31 downto 24))) = AXI_DW/8
      report "CAPS IS WRONG" severity failure;
    ard(16#20#, rd);
    assert to_integer(unsigned(rd)) = DWORDS
      report "DESC_WORDS reports " & integer'image(to_integer(unsigned(rd))) &
             ", package says " & integer'image(DWORDS) severity failure;

    -- ==================================================== the shape sweep
    -- It runs FIRST, and not for a stylistic reason: case 21 leaves the
    -- descriptor slave holding an AR it was told to ignore, and restarting
    -- the fetch port on top of that dangling burst is a testbench artefact,
    -- not a design property.  Sweeping before the case table keeps them apart.
    --
    -- The teeth on the OTHER side of case 20.  Refusing a bad w_beats is only
    -- half a result; a check that also refuses LEGAL work is worse than the
    -- hang it replaced.  Every legal shape here must be ACCEPTED, and every
    -- one-off mutation of its beat counts must be REFUSED with EC_SHAPE.
    --
    -- The expectation is computed by DIVIDING -- ceil(rows/RI)*ceil(cols/BLK)
    -- -- which is exactly what the RTL is forbidden to do.  That asymmetry is
    -- the point: the bench divides down, the design multiplies up, and the
    -- sweep is the statement that the two agree.
    for i in 0 to NSHAPE-1 loop
      rw  := SH_ROWS(i); cl := SH_COLS(i);
      wbx := ((rw + RI - 1) / RI) * ((cl + BLK - 1) / BLK);
      sbx := (wbx + GRP_A - 1) / GRP_A;

      for k in 0 to 4 loop
        wbm := wbx; sbm := sbx;
        if    k = 1 then wbm := wbx - 1;
        elsif k = 2 then wbm := wbx + 1;
        elsif k = 3 then sbm := sbx - 1;
        elsif k = 4 then sbm := sbx + 1; end if;
        -- w_beats/s_beats = 0 is a DIFFERENT check (EC_DESC) and is already
        -- case 11, so a one-off that lands on zero is skipped rather than
        -- being judged against the wrong code.
        next when wbm = 0 or sbm = 0;

        aresetn <= '0';
        for j in 0 to 7 loop wait until rising_edge(clk); end loop;
        aresetn <= '1';
        wait until rising_edge(clk);
        cap_en <= '0'; cap_clr <= '1';
        build(0, true, rw, cl, wbm, sbm);
        wait until rising_edge(clk);
        cap_clr <= '0';
        wait until rising_edge(clk);

        ptr := resize(lift(DESC_OFF), 64);
        awr(16#00#, std_logic_vector(ptr(31 downto 0)));
        awr(16#04#, std_logic_vector(ptr(63 downto 32)));
        cap_en <= '1';
        awr(16#08#, x"00000001");

        tmo := 0;
        loop
          ard(16#0C#, st);
          exit when st(0) = '1' or st(2) = '1';
          tmo := tmo + 1;
          exit when tmo > 40000;
        end loop;
        ec := to_integer(unsigned(st(11 downto 8)));

        if k = 0 then
          n_legal := n_legal + 1;
          if st(2) = '1' then
            nerr := nerr + 1;
            report "SHAPE n_rows=" & integer'image(rw) & " n_cols=" &
                   integer'image(cl) & " w_beats=" & integer'image(wbx) &
                   " s_beats=" & integer'image(sbx) &
                   " is LEGAL and was REFUSED, err_code = " &
                   integer'image(ec) severity error;
          elsif st(0) /= '1' then
            nerr := nerr + 1;
            report "SHAPE n_rows=" & integer'image(rw) & " n_cols=" &
                   integer'image(cl) &
                   " is LEGAL and never completed (timeout " &
                   integer'image(tmo) & ")" severity error;
          end if;
        else
          n_teeth := n_teeth + 1;
          if st(2) /= '1' or ec /= 16#F# then
            nerr := nerr + 1;
            report "SHAPE n_rows=" & integer'image(rw) & " n_cols=" &
                   integer'image(cl) & " with w_beats=" &
                   integer'image(wbm) & " s_beats=" & integer'image(sbm) &
                   " (correct is " & integer'image(wbx) & "/" &
                   integer'image(sbx) & ") was NOT refused with EC_SHAPE: " &
                   "err=" & std_logic'image(st(2)) & " code=" &
                   integer'image(ec) severity error;
          end if;
        end if;
        cap_en <= '0';
        wait until rising_edge(clk);
      end loop;
    end loop;
    report "shape sweep, FK33 arm (ROWS_IF=" & integer'image(RI) &
           ", GRP=" & integer'image(GRP_A) & "): " &
           integer'image(n_legal) & " legal shapes accepted, " &
           integer'image(n_teeth) & " one-off beat-count mutations refused"
      severity note;

    -- ------------------------------------------- the same sweep at GRP = 2
    -- The FK33 arm cannot see the ceil in s_beats = ceil(w_beats/GRP),
    -- because GRP is 1 there and the two are equal.  This arm has GRP = 2, so
    -- a check that dropped the ceil refuses every shape with w_beats > 1, and
    -- one that used floor refuses the three shapes whose w_beats is odd.
    n_legal := 0; n_teeth := 0;
    for i in 0 to NSHAPB-1 loop
      rw  := BS_ROWS(i); cl := BS_COLS(i);
      wbx := ((rw + B_RI - 1) / B_RI) * ((cl + BLK - 1) / BLK);
      sbx := (wbx + B_GRP - 1) / B_GRP;

      for k in 0 to 4 loop
        wbm := wbx; sbm := sbx;
        if    k = 1 then wbm := wbx - 1;
        elsif k = 2 then wbm := wbx + 1;
        elsif k = 3 then sbm := sbx - 1;
        elsif k = 4 then sbm := sbx + 1; end if;
        next when wbm = 0 or sbm = 0;
        -- Belt and braces.  A one-off on s_beats provably leaves the
        -- bracket at any GRP >= 1 -- (sb-1)*GRP <= w-1 < w kills sb-1, and
        -- sb*GRP >= w kills sb+1 -- so this guard is not expected to fire.
        -- It is here so that a future GRP cannot turn a NON-error into an
        -- expected error and be scored as a pass.
        next when k = 3 and (sbm * B_GRP >= wbx) and ((sbm-1) * B_GRP < wbx);
        next when k = 4 and (sbm * B_GRP >= wbx) and ((sbm-1) * B_GRP < wbx);

        aresetn <= '0';
        for j in 0 to 7 loop wait until rising_edge(clk); end loop;
        aresetn <= '1';
        wait until rising_edge(clk);
        bbuild(rw, cl, wbm, sbm);
        wait until rising_edge(clk);

        ptr := resize(lift(B_DOFF), 64);
        bawr(16#00#, std_logic_vector(ptr(31 downto 0)));
        bawr(16#04#, std_logic_vector(ptr(63 downto 32)));
        bawr(16#08#, x"00000001");
        -- An ACCEPTED descriptor starts a core with no weight slaves, so it
        -- stays busy for ever: the verdict is read after a fixed, generous
        -- window rather than by polling for done.  The window covers the
        -- 9-beat fetch, the shape loop's max(TILES, NBMAX) = 128 cycles and
        -- the 16-cycle codebook load -- about 180 cycles in all -- four times
        -- over.
        for j in 0 to 800 loop wait until rising_edge(clk); end loop;
        bard(16#0C#, bst);
        ec := to_integer(unsigned(bst(11 downto 8)));

        if k = 0 then
          n_legal := n_legal + 1;
          if bst(2) = '1' then
            nerr := nerr + 1;
            report "AXU3EG SHAPE n_rows=" & integer'image(rw) & " n_cols=" &
                   integer'image(cl) & " w_beats=" & integer'image(wbx) &
                   " s_beats=" & integer'image(sbx) &
                   " is LEGAL and was REFUSED, err_code = " &
                   integer'image(ec) severity error;
          -- ACCEPTED IS NOT THE SAME AS `err` STAYED LOW.  Worklog OI-11.
          --
          -- This arm ties off the weight masters, so an accepted descriptor
          -- can NEVER complete -- see the window comment above -- and the
          -- FK33 arm's `st(0) /= '1'` completion check has no counterpart
          -- here.  So a design that silently did NOTHING at all, never
          -- started and never errored, scored as an acceptance, which is the
          -- same silent-success shape as OI-3 and case 19.
          --
          -- The one completion-class statement available on an arm where
          -- completion cannot happen is that the job is RUNNING: STATUS bit 1
          -- (busy) set and bit 0 (done) clear, after a window four times the
          -- ~180 cycles the accepted path needs to reach the core.  It cannot
          -- be done: the core is stalled on weight words that never arrive.
          elsif bst(1) /= '1' or bst(0) = '1' then
            nerr := nerr + 1;
            report "AXU3EG SHAPE n_rows=" & integer'image(rw) & " n_cols=" &
                   integer'image(cl) & " w_beats=" & integer'image(wbx) &
                   " s_beats=" & integer'image(sbx) &
                   " was neither refused nor left RUNNING: busy=" &
                   std_logic'image(bst(1)) & " done=" &
                   std_logic'image(bst(0)) &
                   " -- an inert design scores as an acceptance here unless " &
                   "this is checked, because this arm cannot poll for done"
              severity error;
          end if;
        else
          n_teeth := n_teeth + 1;
          if bst(2) /= '1' or ec /= 16#F# then
            nerr := nerr + 1;
            report "AXU3EG SHAPE n_rows=" & integer'image(rw) & " n_cols=" &
                   integer'image(cl) & " with w_beats=" &
                   integer'image(wbm) & " s_beats=" & integer'image(sbm) &
                   " (correct is " & integer'image(wbx) & "/" &
                   integer'image(sbx) & ") was NOT refused with EC_SHAPE: " &
                   "err=" & std_logic'image(bst(2)) & " code=" &
                   integer'image(ec) severity error;
          end if;
        end if;
      end loop;
    end loop;
    report "shape sweep, AXU3EG arm (ROWS_IF=" & integer'image(B_RI) &
           ", GRP=" & integer'image(B_GRP) & "): " &
           integer'image(n_legal) & " legal shapes accepted, " &
           integer'image(n_teeth) & " one-off beat-count mutations refused"
      severity note;

    -- =====================================================================
    -- THREE JOBS BACK TO BACK, WITH NO RESET BETWEEN THEM.
    --
    -- Everything above this line, and everything below it, runs ONE job per
    -- arming: the shape sweep resets between shapes and the case loop resets
    -- between cases, because err/err_code are sticky by design.  So no check
    -- in this file, and no tool in this repository before 2026-08-29, could
    -- observe any state that survives a job boundary.  The defect this section
    -- exists for is exactly that class:
    --
    --   rtl/matvec_int4_desc_axi.vhd used to clear done_l when S_IDLE consumed
    --   the next GO, four clocks after the CTRL write handshake.  A host that
    --   wrote GO and read STATUS therefore saw the PREVIOUS job's completion
    --   and would then read the PREVIOUS job's Y registers -- a wrong number
    --   with no error anywhere.  Found by reading, by TRACK LAYERRUN, once a
    --   tool existed that ran jobs in sequence at all.
    --
    -- THE THREE JOBS ARE THE SAME SHAPE ON PURPOSE, and that is the whole
    -- difficulty.  Same n_rows and n_cols means same tiles*nblk means same
    -- BEATS, so the host-side mitigation in fk33_run_layer.py's
    -- stale_done_check() -- "BEATS must equal tiles*nblk for THIS job" -- is
    -- blind to the swap; and x_exp does not touch the datapath, so the
    -- mantissas are bit-identical too and the element comparison is blind as
    -- well.  Job 1 differs from jobs 0 and 2 in ONE register, Y_EXP, by one.
    -- Both blindnesses are ASSERTED below rather than described, because a
    -- quantity that cannot distinguish two jobs is an invariant, and an
    -- invariant that is only written down in a comment is not a check.
    --
    -- Job 2 returns x_exp to the trace's value, so the discriminator is shown
    -- to move in both directions: a design that latched y_exp on the first job
    -- and never updated it would pass a two-job version of this.
    --
    -- Placed AFTER the shape sweeps and BEFORE the case loop deliberately.
    -- Cases 21 and 22 leave AXI reads outstanding at slaves that are not
    -- reset-aware, and running anything after them is a separate open question
    -- (TRACK ASURV); this section must not be the thing that meets it.
    -- =====================================================================
    aresetn <= '0';
    for i in 0 to 511 loop wait until rising_edge(clk); end loop;
    aresetn <= '1';
    wait until rising_edge(clk);

    for j in 0 to 2 loop
      if j = 1 then xbump <= 1; else xbump <= 0; end if;
      wait until rising_edge(clk);
      cap_en <= '0'; cap_clr <= '1';
      build(0);
      wait until rising_edge(clk);
      cap_clr <= '0';
      wait until rising_edge(clk);

      -- A real host reprograms the pointer for every job even when it does not
      -- move, so this does too: what is being measured is the GO-to-STATUS
      -- seam, and shortening the write burst would flatter it.
      ptr := resize(lift(DESC_OFF), 64);
      awr(16#00#, std_logic_vector(ptr(31 downto 0)));
      awr(16#04#, std_logic_vector(ptr(63 downto 32)));
      cap_en <= '1';
      awr(16#08#, x"00000001");                        -- GO

      -- ------------------------------- THE FIRST STATUS READ AFTER THE GO
      -- Issued with nothing between it and the write, which is what a driver
      -- that polls for done does.  j = 0 is the CONTROL: nothing has completed
      -- yet, so a done here would be a different defect entirely.
      ard(16#0C#, st);
      if st(0) = '1' then
        nerr := nerr + 1;
        q_stale := q_stale + 1;
        ard(16#30#, rd);
        report "SEQUENCE job " & integer'image(j) &
               ": STATUS reported DONE on the first read after its own GO. " &
               "The job cannot have finished -- Y_EXP reads " &
               integer'image(to_integer(signed(rd))) & " and this job's " &
               "answer is " & integer'image(e_yexp + xbump) &
               ". A host polling for done takes the PREVIOUS job's result " &
               "here, and every counter it could cross-check against is the " &
               "previous job's too" severity error;
      end if;

      -- ------------------------------------------------------- wait it out
      tmo := 0;
      loop
        ard(16#0C#, st);
        exit when st(0) = '1' or st(2) = '1';
        tmo := tmo + 1;
        exit when tmo > 40000;
      end loop;
      ec := to_integer(unsigned(st(11 downto 8)));

      ok := true;
      if st(2) = '1' then
        ok := false;
        report "SEQUENCE job " & integer'image(j) & ": REJECTED, err_code = " &
               integer'image(ec) severity error;
      elsif st(0) /= '1' then
        ok := false;
        report "SEQUENCE job " & integer'image(j) &
               ": never reported done (timeout " & integer'image(tmo) & ")"
          severity error;
      end if;

      -- The mantissas, off the core bus and again through the AXI-Lite map.
      -- IDENTICAL for all three jobs by construction: this is the check that
      -- CANNOT tell them apart, and it is run so that the claim is measured.
      if nchk /= t_rows or nbad /= 0 then
        ok := false;
        report "SEQUENCE job " & integer'image(j) & ": " &
               integer'image(nbad) & " of " & integer'image(nchk) &
               " elements differ from ref/matvec_int4.c (expected " &
               integer'image(t_rows) & " elements)" severity error;
      end if;
      nrbad := 0;
      for r in 0 to t_rows-1 loop
        awr(16#24#, std_logic_vector(to_unsigned(r, 32)));
        ard(16#28#, lo);
        ard(16#2C#, hi);
        if (hi & lo) /= e_ymant(r) then nrbad := nrbad + 1; end if;
      end loop;
      if nrbad /= 0 then
        ok := false;
        report "SEQUENCE job " & integer'image(j) & ": " &
               integer'image(nrbad) &
               " rows read back through AXI-Lite MISMATCH" severity error;
      end if;

      -- Y_EXP: the ONE quantity that separates job 1 from jobs 0 and 2.
      ard(16#30#, rd);
      q_yexp(j) := to_integer(signed(rd));
      q_want    := e_yexp + xbump;
      if q_yexp(j) /= q_want then
        ok := false;
        report "SEQUENCE job " & integer'image(j) & ": Y_EXP got " &
               integer'image(q_yexp(j)) & " want " & integer'image(q_want) &
               " -- this is the only register that distinguishes the jobs " &
               "in this sequence, so a wrong value here is a job boundary " &
               "that did not hold" severity error;
      end if;

      ard(16#38#, rd);
      q_beats(j) := to_integer(unsigned(rd));
      u_beat_sum := u_beat_sum + q_beats(j);
      ard(16#34#, rd);
      u_cyc_sum := u_cyc_sum + to_integer(unsigned(rd));

      -- The cycle-accurate window, off the job_done port.  Zero is the
      -- invariant; see the monitor's header for why the register read above
      -- is not on its own a sufficient statement of it.
      if mon_stale /= 0 then
        nerr := nerr + 1;
        report "SEQUENCE job " & integer'image(j) &
               ": job_done stayed asserted for " & integer'image(mon_stale) &
               " cycle(s) after this job's CTRL/GO write handshake. " &
               "STATUS.done in that window belongs to the PREVIOUS job"
          severity error;
      end if;

      if ok then
        report "SEQUENCE job " & integer'image(j) & " (x_exp" &
               integer'image(xbump) & " offset): " & integer'image(nchk) &
               " elements bit-exact, " & integer'image(t_rows) &
               " rows bit-exact through AXI-Lite, Y_EXP=" &
               integer'image(q_yexp(j)) & ", BEATS=" &
               integer'image(q_beats(j)) & ", stale-done window " &
               integer'image(mon_stale) & " cycles" severity note;
      else
        nerr := nerr + 1;
      end if;

      cap_en <= '0';
      wait until rising_edge(clk);
    end loop;
    xbump <= 0;
    wait until rising_edge(clk);

    -- ------------------------------------------- UTILISATION COUNTERS
    -- Three jobs have run since the reset above.  Read every counter through
    -- UTIL_SEL / UTIL_DATA (low then high), then compare against:
    --   per port      mon_rb, the bench's own count of every R handshake;
    --   weight ports  their sum against NPW * sum(BEATS): BEATS counts
    --                 weight words, one beat from each weight port;
    --   job cycles    sum(CYCLES) exactly with one clock; under DUAL the
    --                 counter is in m_aclk cycles, so the core-time window
    --                 rescaled to m_aclk, within 2 cycles per job.
    -- Then UTIL_CLR must zero all of them.
    -- a450 Task 9b: under TILED and SPLIT the per-port beat counters are not built
    -- (U_BEATS false): UTIL_SEL[31] reads 1 and their indices read 0 with OKAY.  a450 final
    -- review I1: the job-cycle counter IS built there, on clk, and must equal sum(CYCLES)
    -- exactly, clear on UTIL_CLR, and answer with mclk stopped (nothing crosses to mclk).
    u_nbad := 0; u_wsum := 0;
    for i in 0 to NP_ALL loop
      awr(16#40#, std_logic_vector(to_unsigned(2*i, 32)));
      ard(16#40#, rd);
      if rd /= (not util_built) & std_logic_vector(to_unsigned(2*i, 31)) then
        u_nbad := u_nbad + 1;
        report "UTIL_SEL read back " & to_hstring(rd) & " after writing " &
               integer'image(2*i) & ", want bit 31 = " & std_logic'image(not util_built) &
               " MISMATCH" severity error;
      end if;
      ard(16#44#, u_lo);
      u_rr := rresp;
      awr(16#40#, std_logic_vector(to_unsigned(2*i + 1, 32)));
      ard(16#44#, u_hi);
      if u_rr /= "00" or rresp /= "00" then
        u_nbad := u_nbad + 1;
        report "UTIL_DATA index " & integer'image(i) & " answered resp " &
               integer'image(to_integer(unsigned(u_rr))) & "/" &
               integer'image(to_integer(unsigned(rresp))) & ", want OKAY MISMATCH" severity error;
      end if;
      if u_hi /= x"00000000" or u_lo(31) = '1' then
        u_nbad := u_nbad + 1;
        report "UTIL counter " & integer'image(i) & " out of range: hi=" &
               integer'image(to_integer(unsigned(u_hi(15 downto 0)))) &
               " MISMATCH" severity error;
        u_v(i) := -1;
      else
        u_v(i) := to_integer(unsigned(u_lo(30 downto 0)));
      end if;
    end loop;
    for p in 0 to NP_ALL-1 loop
      if U_BEATS and u_v(p) /= mon_rb(p) then
        u_nbad := u_nbad + 1;
        report "UTIL port " & integer'image(p) & ": counter " &
               integer'image(u_v(p)) & " bench saw " &
               integer'image(mon_rb(p)) & " R beats MISMATCH" severity error;
      elsif not U_BEATS and u_v(p) /= 0 then
        u_nbad := u_nbad + 1;
        report "UTIL port " & integer'image(p) & " (not built) read " &
               integer'image(u_v(p)) & ", want 0 MISMATCH" severity error;
      end if;
      if p < NPW then u_wsum := u_wsum + u_v(p); end if;
    end loop;
    if U_BEATS and u_wsum /= NPW * u_beat_sum then
      u_nbad := u_nbad + 1;
      report "UTIL weight-port beat sum " & integer'image(u_wsum) &
             " /= NPORTS_W * sum(BEATS) = " & integer'image(NPW) & " * " &
             integer'image(u_beat_sum) & " MISMATCH" severity error;
    end if;
    if not U_DUAL then
      -- one clock, or the split's core-clock job counter: cycle-exact with CYCLES
      if u_v(NP_ALL) /= u_cyc_sum or u_cyc_sum = 0 then
        u_nbad := u_nbad + 1;
        report "UTIL job cycles " & integer'image(u_v(NP_ALL)) &
               " /= sum(CYCLES) " & integer'image(u_cyc_sum) & " (or no job ran) MISMATCH"
          severity error;
      end if;
    else
      -- core period 10,000 ps, m_aclk period 2*ACLK_HALF_PS
      u_tol := 2 * 3 * 2 * ACLK_HALF_PS;
      if abs(u_v(NP_ALL) * 2 * ACLK_HALF_PS - u_cyc_sum * 10000) > u_tol then
        u_nbad := u_nbad + 1;
        report "UTIL job cycles " & integer'image(u_v(NP_ALL)) &
               " m_aclk cycles inconsistent with sum(CYCLES) " &
               integer'image(u_cyc_sum) & " core cycles MISMATCH"
          severity error;
      end if;
    end if;
    -- ---- S (fix round 1): AW/W to UTIL_SEL and AR to UTIL_DATA presented
    -- in the SAME cycle.  The read must answer for the index selected when
    -- the read was REQUESTED (the old one, 0), not for the index the
    -- concurrent write installs (NP_ALL, the job-cycle counter); then a
    -- separate read answers for the new one.  u_v(0) /= u_v(NP_ALL) here.
    awr(16#40#, std_logic_vector(to_unsigned(0, 32)));
    wait until rising_edge(clk);
    awaddr <= x"40"; wdata <= std_logic_vector(to_unsigned(2*NP_ALL, 32));
    awvalid <= '1'; wvalid <= '1'; bready <= '1';
    araddr_l <= x"44"; arvalid_l <= '1'; rready_l <= '1';
    u_wd := false; u_rd := false; u_n := 0;
    loop
      wait until rising_edge(clk);
      if awvalid = '1' and awready = '1' and wready = '1' then
        awvalid <= '0'; wvalid <= '0';
      end if;
      if bvalid = '1' and not u_wd then bready <= '0'; u_wd := true; end if;
      if rvalid_l = '1' and not u_rd then
        u_lo := rdata_l; u_rr := rresp;
        arvalid_l <= '0'; rready_l <= '0'; u_rd := true;
      end if;
      u_n := u_n + 1;
      exit when (u_wd and u_rd) or u_n > 5000;
    end loop;
    wait until rising_edge(clk);
    if not (u_wd and u_rd) then
      u_nbad := u_nbad + 1;
      report "UTIL same-cycle AW+AR did not complete MISMATCH" severity error;
    elsif u_rr /= "00" or to_integer(unsigned(u_lo)) /= u_v(0) then
      u_nbad := u_nbad + 1;
      report "UTIL same-cycle AW+AR read " &
             integer'image(to_integer(unsigned(u_lo))) & " (resp " &
             integer'image(to_integer(unsigned(u_rr))) & "), want the " &
             "index at request time, counter 0 = " & integer'image(u_v(0)) &
             " (the new index would give " & integer'image(u_v(NP_ALL)) &
             ") MISMATCH" severity error;
    end if;
    ard(16#44#, u_lo);
    if to_integer(unsigned(u_lo)) /= u_v(NP_ALL) then
      u_nbad := u_nbad + 1;
      report "UTIL read after the same-cycle write got " &
             integer'image(to_integer(unsigned(u_lo))) & " want " &
             integer'image(u_v(NP_ALL)) & " MISMATCH" severity error;
    end if;

    -- ---- H (fix round 1, DUAL only): the AXI clock STOPS.  A UTIL_DATA
    -- read must still answer, within the bench's bound, with SLVERR and
    -- 0xDEADDEAD, rather than hold arready low forever; and once the clock
    -- runs again the next read answers normally.
    if U_DUAL then
      awr(16#40#, std_logic_vector(to_unsigned(0, 32)));
      mclk_run <= false;
      for k in 0 to 31 loop wait until rising_edge(clk); end loop;
      wait until rising_edge(clk);
      araddr_l <= x"44"; arvalid_l <= '1'; rready_l <= '1';
      u_to := true; u_n := 0;
      loop
        wait until rising_edge(clk);
        if rvalid_l = '1' then
          u_lo := rdata_l; u_rr := rresp; u_to := false; exit;
        end if;
        u_n := u_n + 1;
        exit when u_n > 5000;
      end loop;
      arvalid_l <= '0'; rready_l <= '0';
      wait until rising_edge(clk);
      if u_to then
        u_nbad := u_nbad + 1;
        report "UTIL_DATA with the AXI clock stopped: no answer in 5000 " &
               "core cycles MISMATCH" severity error;
        -- release the master so the rest of the bench is not wedged
        mclk_run <= true;
        for k in 0 to 199 loop wait until rising_edge(clk); end loop;
      elsif u_rr /= "10" or u_lo /= x"DEADDEAD" then
        u_nbad := u_nbad + 1;
        report "UTIL_DATA with the AXI clock stopped answered resp " &
               integer'image(to_integer(unsigned(u_rr))) &
               ", want SLVERR with 0xDEADDEAD MISMATCH" severity error;
      else
        report "UTIL_DATA timeout: SLVERR 0xDEADDEAD after " &
               integer'image(u_n) & " core cycles" severity note;
      end if;
      mclk_run <= true;
      for k in 0 to 63 loop wait until rising_edge(clk); end loop;
      ard(16#44#, u_lo);
      if to_integer(unsigned(u_lo)) /= u_v(0) then
        u_nbad := u_nbad + 1;
        report "UTIL read after the AXI clock restarted got " &
               integer'image(to_integer(unsigned(u_lo))) & " want " &
               integer'image(u_v(0)) & " MISMATCH" severity error;
      end if;
    end if;

    if not U_BEATS then
      -- SPLIT: with mclk STOPPED the job-cycle counter still answers at once with its
      -- value and OKAY (it is on clk; nothing crosses to mclk), never 0xDEADDEAD
      awr(16#40#, std_logic_vector(to_unsigned(2*NP_ALL, 32)));
      mclk_run <= false;
      for k in 0 to 31 loop wait until rising_edge(clk); end loop;
      wait until rising_edge(clk);
      araddr_l <= x"44"; arvalid_l <= '1'; rready_l <= '1';
      u_to := true; u_n := 0;
      loop
        wait until rising_edge(clk);
        if rvalid_l = '1' then u_lo := rdata_l; u_rr := rresp; u_to := false; exit; end if;
        u_n := u_n + 1;
        exit when u_n > 5000;
      end loop;
      arvalid_l <= '0'; rready_l <= '0';
      mclk_run <= true;
      for k in 0 to 63 loop wait until rising_edge(clk); end loop;
      if u_to or u_n > 16 or u_rr /= "00" or to_integer(unsigned(u_lo)) /= u_v(NP_ALL) then
        u_nbad := u_nbad + 1;
        report "UTIL job cycles (split) with mclk stopped: answered " &
               boolean'image(not u_to) & " after " & integer'image(u_n) & " core cycles, " &
               "read " & to_hstring(u_lo) & ", want " & integer'image(u_v(NP_ALL)) &
               " OKAY within 16 MISMATCH" severity error;
      end if;
    end if;

    awr(16#48#, x"00000001");                          -- UTIL_CLR
    for k in 0 to 15 loop wait until rising_edge(clk); end loop;
    for i in 0 to NP_ALL loop
      awr(16#40#, std_logic_vector(to_unsigned(2*i, 32)));
      ard(16#44#, u_lo);
      awr(16#40#, std_logic_vector(to_unsigned(2*i + 1, 32)));
      ard(16#44#, u_hi);
      if u_lo /= x"00000000" or u_hi /= x"00000000" then
        u_nbad := u_nbad + 1;
        report "UTIL counter " & integer'image(i) &
               " not zero after UTIL_CLR MISMATCH" severity error;
      end if;
    end loop;
    if u_nbad = 0 and not U_BEATS then
      report "UTIL split: UTIL_SEL[31] = 1, " & integer'image(NP_ALL) & " port indices read 0 " &
             "OKAY, job cycles " & integer'image(u_v(NP_ALL)) & " = sum(CYCLES) " &
             integer'image(u_cyc_sum) & " on clk, answered with mclk stopped, UTIL_CLR " &
             "zeroes all " & integer'image(NP_ALL + 1) severity note;
    elsif u_nbad = 0 then
      report "UTIL counters: " & integer'image(NP_ALL) & " ports match the " &
             "bench's R-beat count, weight sum = " & integer'image(NPW) &
             " * BEATS " & integer'image(u_beat_sum) & ", job cycles " &
             integer'image(u_v(NP_ALL)) & " vs sum(CYCLES) " &
             integer'image(u_cyc_sum) & ", UTIL_CLR zeroes all " &
             integer'image(NP_ALL + 1) severity note;
    else
      nerr := nerr + 1;
    end if;

    -- ------------------------- THE TWO BLINDNESSES, ASSERTED NOT DESCRIBED
    -- A quantity that cannot tell the jobs apart is an invariant of this
    -- sequence, and stating it as an assert is what turns "the BEATS check is
    -- blind here" from a caveat in a write-up into something this row fails on
    -- if it ever stops being true.  If BEATS ever DID differ between these
    -- three jobs, the same-shape adjacency would no longer be the hard case
    -- and this whole section would be testing something easier than it claims.
    if q_beats(0) /= q_beats(1) or q_beats(1) /= q_beats(2) then
      nerr := nerr + 1;
      report "SEQUENCE: BEATS differs across three same-shape jobs (" &
             integer'image(q_beats(0)) & ", " & integer'image(q_beats(1)) &
             ", " & integer'image(q_beats(2)) &
             ") -- the adjacency this section is built on is not same-shape " &
             "any more, and the claim that a BEATS check is blind to it no " &
             "longer holds" severity error;
    end if;
    if q_yexp(0) /= q_yexp(2) or q_yexp(1) /= q_yexp(0) + 1 then
      nerr := nerr + 1;
      report "SEQUENCE: the discriminator did not move as designed: Y_EXP " &
             integer'image(q_yexp(0)) & ", " & integer'image(q_yexp(1)) &
             ", " & integer'image(q_yexp(2)) &
             " -- expected n, n+1, n" severity error;
    end if;
    report "sequence: 3 jobs back to back with no reset, same shape, BEATS " &
           integer'image(q_beats(0)) &
           " on all three and mantissas bit-identical on all three, so " &
           "neither can distinguish them; Y_EXP " & integer'image(q_yexp(0)) &
           "/" & integer'image(q_yexp(1)) & "/" & integer'image(q_yexp(2)) &
           "; " & integer'image(q_stale) &
           " stale STATUS reads after a GO" severity note;

    -- ======================================================= the case loop
    for mut in 0 to NCASE loop
      -- a fresh reset per case: err / err_code / err_addr are sticky by
      -- design, so a case that inherited them would judge the previous one.
      --
      -- 512 CYCLES, NOT 8, AND THE LENGTH IS LOAD-BEARING (TRACK ASURV,
      -- 2026-08-29).  AXI HAS NO WAY TO CANCEL AN OUTSTANDING READ.  A case
      -- that leaves reads in flight -- the watchdog case, whose slave is deaf
      -- for its whole duration, and the new EC_CORE case, where the core
      -- refuses AFTER `start` and so leaves the weight streamer mid-fetch --
      -- hands the next case a set of slaves still delivering the previous
      -- burst, and none of the slave models in this file is reset-aware.
      -- With the old 8 cycles the NEXT case died on
      --     bound check failure at rtl/axi_rd_fsm.vhd:231
      -- i.e. `promised <= pr` leaving its range `-1 to DEPTH + MAXB`.
      -- MEASURED with a mutated case AND with a clean one, both, so it is a
      -- property of running anything after those two and not of what is run.
      -- Holding reset long enough works because `rready_i` is forced high
      -- outside S_RUN, so the port accepts and discards every stale beat and
      -- the slaves run themselves dry.  512 is chosen against the worst case
      -- a port can have queued, MAXOUT*MAXB = 16*16 = 256 beats, doubled for
      -- the slaves' stall margin.  MEASURED: 64 is already enough on these
      -- seeds and 512 costs 1.5 s of the row's 50 s.
      --
      -- THIS IS NOT AN ANSWER TO "CAN THE DESIGN BE RE-ARMED AFTER AN ERROR".
      -- It makes the BENCH able to run another case; the design's own recovery
      -- from EC_CORE is a reset with reads outstanding, which on hardware is a
      -- real hazard and is recorded as open in
      -- docs/debugging/2026-08-29_asurv-subsystem-a-mutation-survivors.md.
      aresetn <= '0';
      for i in 0 to 511 loop wait until rising_edge(clk); end loop;
      aresetn <= '1';
      wait until rising_edge(clk);

      cap_en <= '0'; cap_clr <= '1';
      build(mut);
      wait until rising_edge(clk);
      cap_clr <= '0';
      wait until rising_edge(clk);

      ptr := resize(lift(DESC_OFF), 64);
      if mut = 17 then ptr := ptr + 8; end if;         -- not 64 B aligned
      if mut = 18 then ptr(ADDR_W) := '1'; end if;     -- above ADDR_W

      awr(16#00#, std_logic_vector(ptr(31 downto 0)));
      awr(16#04#, std_logic_vector(ptr(63 downto 32)));

      -- ERR_ADDR is checked at WRITE time, so it must already be set here for
      -- case 18 and clear for every other case.  That is the tooth the old
      -- register map had and the one this map had to keep.
      ard(16#0C#, st);
      if mut = 18 then
        if st(4) /= '1' then
          nerr := nerr + 1;
          report "CASE 18: ERR_ADDR did NOT latch at DESC_PTR_HI write time"
            severity error;
        end if;
      else
        if st(4) /= '0' then
          nerr := nerr + 1;
          report "CASE " & integer'image(mut) &
                 ": ERR_ADDR latched on a legal pointer" severity error;
        end if;
      end if;

      cap_en <= '1';
      awr(16#08#, x"00000001");                        -- GO

      -- ------------------------------------------------------- wait it out
      tmo := 0;
      loop
        ard(16#0C#, st);
        exit when st(0) = '1' or st(2) = '1';
        tmo := tmo + 1;
        exit when tmo > 40000;
      end loop;
      ec := to_integer(unsigned(st(11 downto 8)));
      ncase_run <= mut + 1;

      -- ----------------------------------------------------------- judge
      if CASE_EXP(mut) = EXP_OK then
        ok := true;
        if st(2) = '1' then
          ok := false;
          report "CASE 0 (" & CASE_NAME(mut) & "): REJECTED, err_code = " &
                 integer'image(ec) severity error;
        end if;
        if st(0) /= '1' then
          ok := false;
          report "CASE 0: never reported done (timeout " &
                 integer'image(tmo) & ")" severity error;
        end if;
        -- every element, as a full 64-bit vector, off the core's own bus
        if nchk /= t_rows then
          ok := false;
          report "CASE 0: expected " & integer'image(t_rows) &
                 " rows, saw " & integer'image(nchk) &
                 " -- the row count IS WRONG" severity error;
        end if;
        if nbad /= 0 then
          ok := false;
          report "CASE 0: " & integer'image(nbad) &
                 " element MISMATCHes against ref/matvec_int4.c"
            severity error;
        end if;
        -- and again through the AXI-Lite map, which is the path a driver uses
        nrb := 0; nrbad := 0;
        for r in 0 to t_rows-1 loop
          awr(16#24#, std_logic_vector(to_unsigned(r, 32)));
          ard(16#28#, lo);
          ard(16#2C#, hi);
          got  := hi & lo;
          want := e_ymant(r);
          nrb := nrb + 1;
          if got /= want then nrbad := nrbad + 1; end if;
        end loop;
        if nrbad /= 0 then
          ok := false;
          report "CASE 0: " & integer'image(nrbad) & " of " &
                 integer'image(nrb) &
                 " rows read back through the AXI-Lite map MISMATCH"
            severity error;
        end if;
        ard(16#30#, rd);
        if to_integer(signed(rd)) /= e_yexp then
          ok := false;
          report "CASE 0: Y_EXP MISMATCH got " &
                 integer'image(to_integer(signed(rd))) & " want " &
                 integer'image(e_yexp) severity error;
        end if;
        if (st(3) = '1') /= (e_satev = 1) then
          ok := false;
          report "CASE 0: SAT_EVENT MISMATCH" severity error;
        end if;
        if ok then
          report "CASE  0 " & CASE_NAME(mut) & " OK -- " &
                 integer'image(nchk) & " elements bit-exact on the core bus, " &
                 integer'image(nrb) & " rows bit-exact through AXI-Lite, y_exp=" &
                 integer'image(e_yexp) severity note;
        else
          nerr := nerr + 1;
        end if;

      elsif CASE_EXP(mut) = EXP_WRONG then
        -- The design is not expected to see this.  What it must NOT do is
        -- produce the right answer, because then the mutation proved nothing.
        if st(2) = '1' then
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> DETECTED, err_code = " & integer'image(ec) severity note;
        elsif st(0) /= '1' then
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> NO COMPLETION (stalled; " & integer'image(nchk) &
                 " elements emitted). Not silently wrong, but not an error " &
                 "either -- this is a liveness gap" severity note;
        elsif nbad = 0 and nchk = t_rows then
          nerr := nerr + 1;
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> SILENT PASS: the mutated descriptor produced the " &
                 "REFERENCE answer, so this mutation tests NOTHING"
            severity error;
        else
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> UNDETECTED but wrong: " & integer'image(nbad) &
                 " of " & integer'image(nchk) &
                 " elements differ from the reference" severity note;
        end if;

      else
        -- must refuse, with exactly this code, and must not compute
        ok := true;
        if st(2) /= '1' then
          ok := false;
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> NOT DETECTED: no err after " & integer'image(tmo) &
                 " polls (done=" & std_logic'image(st(0)) & ")" severity error;
        elsif ec /= CASE_EXP(mut) then
          ok := false;
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> wrong err_code: got " & integer'image(ec) &
                 " want " & integer'image(CASE_EXP(mut)) severity error;
        end if;
        -- ERR_INFO, read from the same map a driver reads.  Read
        -- UNCONDITIONALLY, not inside the `ok` arm: a case that already failed
        -- its err_code still has to record its pair, or the cross-case
        -- distinctness check below silently loses a row.
        ard(16#10#, rd);
        obs_info(mut) := to_integer(unsigned(rd(15 downto 0)));
        obs_code(mut) := ec;
        if CASE_INFO(mut) >= 0 and obs_info(mut) /= CASE_INFO(mut) then
          ok := false;
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> refused with the right err_code and the WRONG ERR_INFO: "
                 & "got " & integer'image(obs_info(mut)) & " want " &
                 integer'image(CASE_INFO(mut)) &
                 " -- the refusal does not name the check that raised it"
            severity error;
        end if;
        if st(0) = '1' then
          ok := false;
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> reported DONE as well as err" severity error;
        end if;
        if nchk /= 0 then
          ok := false;
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> emitted " & integer'image(nchk) &
                 " result elements despite being rejected" severity error;
        end if;
        if ok then
          report "CASE " & integer'image(mut) & " " & CASE_NAME(mut) &
                 " -> refused, err_code = " & integer'image(ec) &
                 ", ERR_INFO = " & integer'image(obs_info(mut)) &
                 " (sub-case " & integer'image(obs_info(mut) / 2**EI_WORD_W) &
                 ", word " & integer'image(obs_info(mut) mod 2**EI_WORD_W) & ")"
            severity note;
        else
          nerr := nerr + 1;
        end if;
      end if;

      cap_en <= '0';
      d_deaf <= '0';
      wait until rising_edge(clk);
    end loop;

    -- =================================================================
    -- EVERY REFUSAL MUST BE ATTRIBUTABLE.  OI-9, 2026-08-29.
    --
    -- The per-case pins above say each refusal matched the pair this file
    -- expected.  They do NOT say the pairs are distinct: a table that expected
    -- the same pair twice would satisfy every one of them.  This does, over
    -- what was OBSERVED, and it is the check that fails on the pre-OI-9 design
    -- rather than on a mistake in the table.
    --
    -- MEASURED before the change, by re-running this bench against a copy of
    -- rtl/matvec_int4_desc_axi.vhd with every sub-case collapsed to
    -- EI_SUB_NONE: 17 of the 22 cases fail and this check fires FOUR times --
    -- cases 3 and 4 both (9,3), 5 and 14 both (3,0), 6 and 8 both (3,3), and
    -- 9 and 10 both (3,1).  Four, not the two OI-9 had on record: the pairs
    -- that get written down are the ones somebody went looking for.
    -- =================================================================
    for a in 0 to NCASE loop
      for b in a + 1 to NCASE loop
        if obs_code(a) >= 0 and obs_code(b) >= 0
           and obs_code(a) = obs_code(b) and obs_info(a) = obs_info(b) then
          ndup := ndup + 1;
          nerr := nerr + 1;
          report "CASES " & integer'image(a) & " (" & CASE_NAME(a) & ") and " &
                 integer'image(b) & " (" & CASE_NAME(b) &
                 ") BOTH refuse with err_code " & integer'image(obs_code(a)) &
                 " ERR_INFO " & integer'image(obs_info(a)) &
                 " -- two different checks, one report: a refusal here cannot " &
                 "be attributed to the check that raised it" severity error;
        end if;
      end loop;
    end loop;
    -- ------------------------------------------------- THE GLOBAL INVARIANT
    -- Over EVERY GO this bench writes -- both shape sweeps, the three-job
    -- sequence and all 23 cases -- job_done was never asserted after a GO
    -- write handshake.  mon_gos is checked too: a monitor that observed
    -- nothing at all would otherwise report a perfect zero.
    if mon_gos < 3 then
      nerr := nerr + 1;
      report "the stale-done monitor saw " & integer'image(mon_gos) &
             " GO writes, which cannot be right -- it is not watching the " &
             "signals it thinks it is, and its zero means nothing"
        severity error;
    end if;
    if mon_worst /= 0 then
      nerr := nerr + 1;
      report "stale-done: the WORST window over " & integer'image(mon_gos) &
             " GO writes was " & integer'image(mon_worst) &
             " cycle(s).  STATUS.done must belong to the most recent GO"
        severity error;
    end if;
    report "stale-done: " & integer'image(mon_gos) &
           " GO writes observed, worst window " & integer'image(mon_worst) &
           " cycles" severity note;

    report "attribution: " & integer'image(NCASE + 1) &
           " cases, " & integer'image(ndup) &
           " pairs of DIFFERENT checks sharing one (err_code, ERR_INFO)"
      severity note;

    nfail <= nerr;
    wait until rising_edge(clk);

    -- The configuration is printed with the verdict, not only at the top,
    -- because three entities now run this same architecture and a log that
    -- does not say which one it is cannot be told apart from the others.
    report "tb_matvec_fk33_desc: " & integer'image(NCASE + 1) &
           " cases run, " & integer'image(nerr) & " failures" &
           " [DUAL=" & boolean'image(DUAL) &
           " XEXP_PORT=" & boolean'image(XEXP_PORT) &
           " FASTP=" & boolean'image(FASTP) & "]" severity note;
    assert nerr = 0
      report "SUBSYSTEM A'S DESCRIPTOR CONTROL PLANE FAILED " &
             integer'image(nerr) & " CASES" severity failure;
    -- The marker sim/regress.sh greps for.  Suppressed under MARK = false so
    -- that a wrapper running two arms owns the verdict; see the generic's
    -- comment.  The arm still says it finished, in different words, because a
    -- log that goes quiet is indistinguishable from one that hung.
    if MARK then
      report "subsystem A is bit-exact with ref/matvec_int4.c through the " &
             "descriptor control plane, and every checked mutation is refused"
        severity note;
    else
      report "ARM COMPLETE [FASTP=" & boolean'image(FASTP) &
             "]: subsystem A is bit-exact with ref/matvec_int4.c through the " &
             "descriptor control plane on this arm" severity note;
    end if;
    done_o   <= true;
    finished <= true;
    wait;
  end process;
end architecture;
