-- rtl/a_io.vhd -- subsystem A's x copy-in and y drain on the card, as one entity.
-- Plan docs/superpowers/plans/2026-11-17-a-job-overhead.md; spec
-- docs/superpowers/specs/2026-11-16-a-job-overhead-design.md (ruling R1).
--
-- WHY AN ENTITY.  The copy-in and the drain used to be inline in `ga_desc`
-- (tools/cardtop/ga_desc.vhd.in, generated into rtl/fk33_llama_top.vhd), which no
-- value bench and no out-of-context timing run can reach.  Here they are benched by
-- sim/tb_a_io.vhd against a real region_mem and act_mem_dp, rated out of context, and
-- instantiated by ga_desc: one text, three users.
--
-- THE CONTRACT.  The caller holds j_* stable from the cycle it pulses x_go until d_done.
--   x_go   one-cycle pulse: copy region j_src, elements 0..j_cols-1, into A's activation
--          memory.  x_done pulses on the clock edge at which the activation memory
--          samples the LAST write (the element port reaches it with no register between,
--          the group port through X_PIPE stages), so a reader that starts on seeing
--          x_done reads all of x.  "A must not be started until every x element of this
--          job has been written" (ga_desc's one ordering rule) is this pulse.
--   d_go   one-cycle pulse: write y rows 0..j_rows-1 to region j_dst from element j_off,
--          then pulse d_done together with the last write.
--   yw_*   one y beat (ROWS_IF rows) into word yw_word of the y buffer; written by the
--          caller while A runs, never between d_go and d_done.
-- Cycles, from the edge that samples x_go/d_go to the edge that raises x_done/d_done,
-- both counted:
--   narrow copy  j_cols + 3              wide copy (A_X_WIDE)    ceil(j_cols/LANES) + 3 + X_PIPE
--   skip (A_X_KEEP, confirmed) 2
--   narrow drain j_rows                  wide drain (A_DRAIN_WIDE) ceil(j_rows/LANES) + 1
--   refused copy 1                       empty drain (j_rows = 0)  1
--
-- REFUSALS.  j_cols > MAXCOLS is not copied: x_done and x_err pulse together on the edge
-- that samples x_go, with no read, no write and the F2 record untouched.  The caller
-- turns x_err into A's ED_COLS_MAX-style refusal (today the inline copy ran to the end and
-- A refused the descriptor; a copy past MAXCOLS here would overrun k and the y buffer and
-- hang).  j_rows = 0 drains nothing: d_done pulses on the edge that samples d_go.
--
-- THE THREE LEVERS, each behind its own generic (default false) and each with a per-job
-- program fallback (FLG_X_NARROW, FLG_Y_NARROW; FLG_X_KEEP is the skip request itself):
--   A_DRAIN_WIDE  F1: LANES rows per cycle through the region file's group write port,
--                 when j_off is a multiple of LANES and j_ynarrow = '0'.
--   A_X_KEEP      F2: skip the copy when the program asks (j_xkeep) AND this entity's own
--                 record of the activation memory confirms it holds region j_src's first
--                 j_cols elements, unchanged since they were copied.  A request the record
--                 does not confirm is copied anyway and sets the sticky f_xkeep_ref.
--   A_X_WIDE      F3: LANES elements per cycle through the region file's group read port
--                 into the activation memory's group write port, when j_xnarrow = '0'.
--   A_X_TAP       x DIRECT (docs/2026-12-09_xdirect.md; lever 1 of
--                 docs/2026-12-09_job-fixed-cost.md).  Needs A_X_KEEP.  A step that is NOT an
--                 A job and carries FLG_X_TAP (llama_map_pkg) opens a TAP on its destination
--                 region at its issue (s_issue with s_tap): from then until the next issue of
--                 any step, every write the region file takes for that region (element port
--                 or group port, any writer) is ALSO written, same address, same mantissa,
--                 into A's activation memory, by this entity's own x write ports.  So the
--                 producer (norm, SwiGLU, ...) writes x as it writes the region, and the next
--                 A job's FLG_X_KEEP is confirmed by the record instead of copying.
--                 THE RECORD IS STILL THE ONLY AUTHORITY.  The tap tracks a cursor: element 0
--                 upward, each write at or below the cursor (a group: contiguous lanes whose
--                 lowest is at or below it).  A write past the cursor, an element and a group
--                 write to the region in one cycle, or a group write on a card without the
--                 group x port (A_X_WIDE false) BREAKS the tap.  At the closing issue an
--                 unbroken tap sets the record to (region, cursor) and clears the region's
--                 dirty bit; a broken one leaves the record invalid (it was invalidated at the
--                 opening issue, when A's memory started to change).  So a skip still needs
--                 t_src = j_src, t_cols = j_cols (every element 0..j_cols-1 was mirrored and
--                 none beyond) and no write to the region since the close.  Anything else
--                 copies, and a flagged job that copies raises f_xkeep_ref as before.
--                 NOT A MIRROR OF THE REGION FILE (CLAUDE.md "never mirror a region from the
--                 same write port"): the region file's write ports are only READ here, the
--                 activation memory is a separate memory with one writer (this entity), and
--                 its contents are whatever the last copy or tap left, not a copy of any one
--                 region.  The card build checks both memories' write enables in the netlist
--                 (hw/jc/card/jccard_levers.tcl jccard_xdirect_we_census).
--                 Timing: a tap write goes out on the edge after the region write, through the
--                 group port (X_PIPE stages) when A_X_WIDE, else the element port; XS_KEEP
--                 holds x_done until the last one has landed, so the x_done contract holds.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity a_io is
  generic(
    NREGION      : positive := 14;
    REGMAX       : positive := 17408;
    LANES        : positive := 8;
    MANT_W       : positive := 16;
    GA_W         : positive := 12;
    ROWS_IF      : positive := 48;
    MAXROWS      : positive := 17408;
    MAXCOLS      : positive := 17408;
    A_DRAIN_WIDE : boolean  := false;
    A_X_KEEP     : boolean  := false;
    A_X_WIDE     : boolean  := false;
    A_X_TAP      : boolean  := false;
    X_PIPE       : natural  := 1
  );
  -- every output has an initial value, so an arm that is not built (a lever off) presents
  -- a constant on its port rather than 'U' (sim/tb_fk33_cardtop_adesc.vhd checks this)
  port(
    clk, rst  : in  std_logic;
    tok_go    : in  std_logic;
    j_src, j_dst : in natural range 0 to 255;
    j_off     : in  natural range 0 to 65535;
    j_rows    : in  natural range 0 to 65535;
    j_cols    : in  natural range 0 to 65535;
    j_xkeep, j_ynarrow, j_xnarrow : in std_logic;
    x_go      : in  std_logic;
    x_done    : out std_logic := '0';
    x_err     : out std_logic := '0';    -- with x_done: j_cols > MAXCOLS, nothing copied
    d_go      : in  std_logic;
    d_done    : out std_logic := '0';
    yw_we     : in  std_logic;
    yw_word   : in  natural range 0 to (MAXROWS + ROWS_IF - 1) / ROWS_IF - 1;
    yw_data   : in  std_logic_vector(ROWS_IF*MANT_W-1 downto 0);
    -- region file, element read and write (the narrow arms)
    er_en     : out std_logic := '0';
    er_reg    : out natural := 0;
    er_addr   : out natural := 0;
    el_rdata  : in  signed(MANT_W-1 downto 0);
    ew_en     : out std_logic := '0';
    ew_reg    : out natural := 0;
    ew_addr   : out natural := 0;
    ew_data   : out signed(MANT_W-1 downto 0) := (others => '0');
    -- region file, group read and write (the wide arms)
    gr_en     : out std_logic := '0';
    gr_reg    : out unsigned(7 downto 0) := (others => '0');
    gr_addr   : out unsigned(GA_W-1 downto 0) := (others => '0');
    x_rdata   : in  std_logic_vector(LANES*MANT_W-1 downto 0);
    gw_we     : out std_logic := '0';
    gw_reg    : out unsigned(7 downto 0) := (others => '0');
    gw_addr   : out unsigned(GA_W-1 downto 0) := (others => '0');
    gw_be     : out std_logic_vector(LANES-1 downto 0) := (others => '0');
    gw_data   : out std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    -- the region file's only two write ports, as the region file sees them (F2's taps)
    t_el_we   : in  std_logic;
    t_el_wreg : in  natural range 0 to NREGION-1;
    t_g_we    : in  std_logic;
    t_g_wreg  : in  unsigned(7 downto 0);
    -- A_X_TAP: the rest of the two write ports (address and data), and D's step issue.
    -- Defaults so an instantiation that predates the lever is unchanged.
    t_el_waddr : in natural range 0 to REGMAX-1 := 0;
    t_el_wdata : in signed(MANT_W-1 downto 0) := (others => '0');
    t_g_waddr  : in unsigned(GA_W-1 downto 0) := (others => '0');
    t_g_wbe    : in std_logic_vector(LANES-1 downto 0) := (others => '0');
    t_g_wdata  : in std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    s_issue    : in std_logic := '0';     -- D issued a step (any unit): job_issue
    s_tap      : in std_logic := '0';     -- ... a non-A step carrying FLG_X_TAP
    s_dst      : in natural range 0 to 255 := 0;   -- ... and its destination region
    -- A's activation memory: element write and group write
    xw_we     : out std_logic := '0';
    xw_addr   : out std_logic_vector(15 downto 0) := (others => '0');
    xw_data   : out std_logic_vector(15 downto 0) := (others => '0');
    xg_we     : out std_logic := '0';
    xg_addr   : out std_logic_vector(15 downto 0) := (others => '0');
    xg_data   : out std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');
    xg_be     : out std_logic_vector(LANES-1 downto 0) := (others => '0');
    -- F2: a skip request the record did not confirm (sticky until fault_clr)
    f_xkeep_ref : out std_logic := '0';
    fault_clr   : in  std_logic
  );
end entity;

architecture rtl of a_io is
  constant YWORDS : positive := (MAXROWS + ROWS_IF - 1) / ROWS_IF;
  -- groups per y word (6 on the card); 1 where ROWS_IF < LANES (llama_top's default 4),
  -- which only the narrow drain serves (CHK_NEST refuses the wide one there)
  constant GPW    : positive := maximum(1, ROWS_IF / LANES);
  -- the wide drain takes a whole group out of one y word: LANES must divide ROWS_IF.
  -- A negative natural is an elaboration error in GHDL and in Vivado (synthesis ignores
  -- `assert`).
  constant CHK_NEST : natural := 0 - boolean'pos(A_DRAIN_WIDE) * (ROWS_IF mod LANES);

  type ybw_t is array (0 to YWORDS-1) of std_logic_vector(ROWS_IF*MANT_W-1 downto 0);
  signal ybw : ybw_t;
  attribute ram_style : string;
  attribute ram_style of ybw : signal is "block";
  signal yreg : std_logic_vector(ROWS_IF*MANT_W-1 downto 0) := (others => '0');
  signal yq   : natural range 0 to GPW-1 := 0;

  -- F2's record of the activation memory
  signal t_valid : std_logic := '0';
  signal t_src   : natural range 0 to 255 := 0;
  signal t_cols  : natural range 0 to 65535 := 0;
  signal dirty   : std_logic_vector(NREGION-1 downto 0) := (others => '1');
  signal t_ok    : std_logic;
  signal cp_beg, cp_end : std_logic := '0';
  signal f_ref   : std_logic := '0';
  -- A_X_TAP: the open tap (region, cursor, broken) and this cycle's mirrored writes
  constant CHK_TAP : natural := 0 - boolean'pos(A_X_TAP and not A_X_KEEP);
  signal tp_on   : std_logic := '0';
  signal tp_reg  : natural range 0 to NREGION-1 := 0;
  signal tp_cur  : natural range 0 to 65535 := 0;
  signal tp_bad  : std_logic := '0';
  signal tap_el, tap_g : std_logic;
  -- tap writes still in flight to the activation memory (XS_KEEP waits for them)
  signal tp_fly  : natural range 0 to X_PIPE + 1 := 0;
begin
  f_xkeep_ref <= f_ref;

  -- ---------------------------------------------------------------- the y buffer
  yb : process(clk) is
  begin
    if rising_edge(clk) then
      if yw_we = '1' then
        ybw(yw_word) <= yw_data;
      end if;
    end if;
  end process;

  -- ---------------------------------------------------------------- F2's record
  t_ok <= '1' when t_valid = '1' and t_src = j_src and t_cols = j_cols
                   and j_src < NREGION and dirty(j_src mod NREGION) = '0'
          else '0';

  tg : process(clk) is
    variable cur, base : natural range 0 to 65535 + LANES;
    variable lo, hi    : natural range 0 to LANES;
    variable gap       : boolean;
    variable bad       : std_logic;
  begin
    if rising_edge(clk) then
      if rst = '1' or tok_go = '1' then
        t_valid <= '0';
      elsif cp_beg = '1' then
        t_valid <= '0';
      elsif cp_end = '1' then
        t_valid <= '1';
      end if;
      if cp_beg = '1' then
        t_src  <= j_src;
        t_cols <= j_cols;
      end if;
      for r in 0 to NREGION-1 loop
        if cp_beg = '1' and j_src = r then
          dirty(r) <= '0';
        end if;
        -- a write on the edge the copy starts is already in what the copy reads, so
        -- clearing after it is exact; any later write wins over the clear
        if (t_el_we = '1' and t_el_wreg = r) or (t_g_we = '1' and to_integer(t_g_wreg) = r) then
          dirty(r) <= '1';
        end if;
      end loop;
      -- A_X_TAP.  After the loop: the close's clear of the tapped region wins over a write
      -- on the closing edge, which the tap mirrored (tp_on is still '1' in that cycle).
      if A_X_TAP then
        cur := tp_cur;
        bad := tp_bad;
        if tap_el = '1' and tap_g = '1' then
          bad := '1';
        elsif tap_el = '1' then
          if t_el_waddr = cur then
            cur := cur + 1;
          elsif t_el_waddr > cur then
            bad := '1';
          end if;
        elsif tap_g = '1' then
          lo := LANES; hi := 0; gap := false;
          for i in 0 to LANES-1 loop
            if t_g_wbe(i) = '1' then
              if lo = LANES then lo := i; end if;
              if hi /= 0 and hi /= i then gap := true; end if;
              hi := i + 1;
            end if;
          end loop;
          base := to_integer(t_g_waddr) * LANES;
          if not A_X_WIDE then
            bad := '1';                           -- no group x port to mirror it into
          elsif lo = LANES then
            null;                                 -- no lane written
          elsif gap or base + lo > cur then
            bad := '1';
          elsif base + hi > cur then
            cur := base + hi;
          end if;
        end if;
        tp_cur <= cur;
        tp_bad <= bad;
        if tok_go = '1' or rst = '1' then      -- (operand order keeps M11's anchor unique)
          tp_on <= '0';
        elsif s_issue = '1' then
          if tp_on = '1' and bad = '0' then
            t_valid <= '1';
            t_src   <= tp_reg;
            t_cols  <= cur;
            dirty(tp_reg) <= '0';
          end if;
          tp_on <= '0';
          if s_tap = '1' and s_dst < NREGION then
            tp_on  <= '1';
            tp_reg <= s_dst;
            tp_cur <= 0;
            tp_bad <= '0';
            t_valid <= '0';                       -- A's memory starts to change now
          end if;
        end if;
      end if;
    end if;
  end process;

  tap_el <= '1' when A_X_TAP and tp_on = '1' and t_el_we = '1' and t_el_wreg = tp_reg else '0';
  tap_g  <= '1' when A_X_TAP and tp_on = '1' and t_g_we = '1'
                     and to_integer(t_g_wreg) = tp_reg else '0';

  -- ---------------------------------------------------------------- copy-in
  cp : process(clk) is
    type xs_t is (XS_IDLE, XS_RD, XS_GRD, XS_KEEP, XS_FLUSH);
    variable xs   : xs_t := XS_IDLE;
    variable k    : natural range 0 to MAXCOLS + 2 := 0;
    variable ng   : natural range 0 to MAXCOLS / LANES + 1 := 0;
    variable fl   : natural range 0 to X_PIPE := 0;
    variable fl_n : natural range 0 to X_PIPE := 0;
    variable tgd  : std_logic_vector(LANES*MANT_W-1 downto 0);
    variable tgbe : std_logic_vector(LANES-1 downto 0);
  begin
    if rising_edge(clk) then
      er_en  <= '0';
      gr_en  <= '0';
      xw_we  <= '0';
      xg_we  <= '0';
      x_done <= '0';
      x_err  <= '0';
      cp_beg <= '0';
      cp_end <= '0';
      if fault_clr = '1' then
        f_ref <= '0';
      end if;
      if tp_fly > 0 then
        tp_fly <= tp_fly - 1;
      end if;
      -- A_X_TAP: mirror this cycle's write to the tapped region into the activation memory.
      -- A tap is open only between a non-A step's issue and the next issue, and a copy runs
      -- only after an A job's issue, so the x write ports are free here (asserted).
      if A_X_TAP and (tap_el = '1' or tap_g = '1') then
        assert xs = XS_IDLE
          report "a_io: a tap write while a copy runs (the tap must close at every issue)"
          severity failure;
        if tap_el = '1' and not A_X_WIDE then
          xw_we   <= '1';
          xw_addr <= std_logic_vector(to_unsigned(t_el_waddr, 16));
          xw_data <= std_logic_vector(t_el_wdata);
          tp_fly  <= 1;
        elsif A_X_WIDE then
          if tap_el = '1' then
            -- one element through the group port: its group, its lane, the value replicated
            for i in 0 to LANES-1 loop
              tgd((i+1)*MANT_W-1 downto i*MANT_W) := std_logic_vector(t_el_wdata);
              if t_el_waddr mod LANES = i then tgbe(i) := '1'; else tgbe(i) := '0'; end if;
            end loop;
            xg_addr <= std_logic_vector(to_unsigned(t_el_waddr / LANES, 16));
          else
            tgd  := t_g_wdata;
            tgbe := t_g_wbe;
            xg_addr <= std_logic_vector(resize(t_g_waddr, 16));
          end if;
          xg_we   <= '1';
          xg_data <= tgd;
          xg_be   <= tgbe;
          tp_fly  <= X_PIPE + 1;
        end if;
      end if;
      if rst = '1' then
        xs := XS_IDLE;
      else
        if xs = XS_IDLE and x_go = '1' then
          k := 0;
          if j_cols > MAXCOLS then
            -- refused before the keep rule: no copy, no record change, no F2 fault
            x_done <= '1';
            x_err  <= '1';
          elsif A_X_KEEP and j_xkeep = '1' and t_ok = '1' then
            xs := XS_KEEP;
          else
            if A_X_KEEP and j_xkeep = '1' then
              f_ref <= '1';
            end if;
            cp_beg <= '1';
            if A_X_WIDE and j_xnarrow = '0' then
              ng := (j_cols + LANES - 1) / LANES;
              xs := XS_GRD;
            else
              xs := XS_RD;
            end if;
          end if;
        end if;

        case xs is
          when XS_IDLE => null;

          when XS_KEEP =>
            -- tp_fly <= 1: no tap write is still on its way (it lands on this edge at the
            -- latest); always 0 without A_X_TAP, so the skip is 2 cycles as before
            if k >= 1 and tp_fly <= 1 then
              x_done <= '1';
              xs := XS_IDLE;
            elsif k = 0 then
              k := 1;
            end if;

          when XS_RD =>
            -- one element per cycle through the element port, two edges of read latency
            if k < j_cols then
              er_en   <= '1';
              er_reg  <= j_src;
              er_addr <= k;
            end if;
            if k >= 2 then
              xw_we   <= '1';
              xw_addr <= std_logic_vector(to_unsigned(k - 2, 16));
              xw_data <= std_logic_vector(el_rdata);
            end if;
            if k = j_cols + 1 then
              fl := 0; fl_n := 0;
              xs := XS_FLUSH;
            else
              k := k + 1;
            end if;

          when XS_GRD =>
            -- LANES elements per cycle through the group port, the same two edges
            if k < ng then
              gr_en   <= '1';
              gr_reg  <= to_unsigned(j_src, 8);
              gr_addr <= to_unsigned(k, GA_W);
            end if;
            if k >= 2 then
              xg_we   <= '1';
              xg_addr <= std_logic_vector(to_unsigned(k - 2, 16));
              xg_data <= x_rdata;
              for i in 0 to LANES-1 loop
                if (k - 2) * LANES + i < j_cols then
                  xg_be(i) <= '1';
                else
                  xg_be(i) <= '0';
                end if;
              end loop;
            end if;
            if k = ng + 1 then
              fl := 0; fl_n := X_PIPE;
              xs := XS_FLUSH;
            else
              k := k + 1;
            end if;

          when XS_FLUSH =>
            -- until the activation memory samples the last write
            if fl = fl_n then
              x_done <= '1';
              cp_end <= '1';
              xs := XS_IDLE;
            else
              fl := fl + 1;
            end if;
        end case;
      end if;
    end if;
  end process;

  -- ---------------------------------------------------------------- drain
  dr : process(clk) is
    type ds_t is (DS_IDLE, DS_N, DS_W);
    variable ds    : ds_t := DS_IDLE;
    variable r     : natural range 0 to 65535 := 0;
    variable rword : natural range 0 to YWORDS-1 := 0;
    variable rlane : natural range 0 to ROWS_IF-1 := 0;
    variable wword : natural range 0 to YWORDS-1 := 0;
    variable wq    : natural range 0 to GPW-1 := 0;
    variable g, rg, ng : natural range 0 to MAXROWS / LANES + 1 := 0;
    variable gbase : natural range 0 to 65535 := 0;
    variable tail  : std_logic_vector(LANES-1 downto 0) := (others => '1');
    variable have  : boolean := false;
  begin
    if rising_edge(clk) then
      ew_en  <= '0';
      gw_we  <= '0';
      d_done <= '0';
      if rst = '1' then
        ds := DS_IDLE;
        have := false;
      else
        if ds = DS_IDLE and d_go = '1' then
          r := 0; rword := 0; rlane := 0;
          if j_rows = 0 then
            d_done <= '1';
          elsif A_DRAIN_WIDE and j_ynarrow = '0' and (j_off mod LANES) = 0 then
            g := 0; rg := 0; wword := 0; wq := 0; have := false;
            ng := (j_rows + LANES - 1) / LANES;
            gbase := j_off / LANES;
            for i in 0 to LANES-1 loop
              if (j_rows mod LANES) = 0 or i < (j_rows mod LANES) then
                tail(i) := '1';
              else
                tail(i) := '0';
              end if;
            end loop;
            ds := DS_W;
          else
            ds := DS_N;
          end if;
        end if;

        case ds is
          when DS_IDLE => null;

          when DS_N =>
            ew_en   <= '1';
            ew_reg  <= j_dst;
            ew_addr <= j_off + r;
            ew_data <= signed(ybw(rword)((rlane+1)*MANT_W-1 downto rlane*MANT_W));
            if rlane = ROWS_IF-1 then
              rlane := 0;
              if rword /= YWORDS-1 then rword := rword + 1; end if;
            else
              rlane := rlane + 1;
            end if;
            if r = j_rows - 1 then
              d_done <= '1';
              ds := DS_IDLE;
            else
              r := r + 1;
            end if;

          when DS_W =>
            -- write the group read on the previous edge (registered y read), then read the
            -- next.  The group's lane offset in the region is 0: j_off and every row step
            -- are multiples of LANES, so the mux is GPW-to-1 on yq, not a barrel shift.
            if have then
              gw_we   <= '1';
              gw_reg  <= to_unsigned(j_dst, 8);
              gw_addr <= to_unsigned(gbase + g, GA_W);
              for qq in 0 to GPW-1 loop
                if yq = qq then
                  gw_data <= yreg((qq+1)*LANES*MANT_W-1 downto qq*LANES*MANT_W);
                end if;
              end loop;
              if g = ng - 1 then
                gw_be  <= tail;
                d_done <= '1';
                have := false;
                ds := DS_IDLE;
              else
                gw_be <= (others => '1');
                g := g + 1;
              end if;
            end if;
            if ds = DS_W and rg < ng then
              yreg <= ybw(wword);
              yq   <= wq;
              if wq = GPW-1 then
                wq := 0; if wword /= YWORDS-1 then wword := wword + 1; end if;
              else
                wq := wq + 1;
              end if;
              rg := rg + 1;
              have := true;
            end if;
        end case;
      end if;
    end if;
  end process;
end architecture;
