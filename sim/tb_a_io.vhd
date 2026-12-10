-- sim/tb_a_io.vhd -- rtl/a_io.vhd against a REAL rtl/region_mem.vhd and rtl/act_mem_dp.vhd
-- at the 27B card's geometry (plan docs/superpowers/plans/2026-11-17-a-job-overhead.md,
-- spec section 5.1).
--
-- THE ORACLES, none computed from a run of the DUT:
--   x      at the edge x_done is first seen, every write of this copy has been sampled by
--          the activation memory (a landed-write count), and act_mem element c equals
--          region src element c for every c < n_cols (read back through act_mem's own read
--          port and region_mem's host window).  Sees a stale x whatever the flag and the
--          record did.  The count is taken again after the value readback, so a write that
--          lands after x_done is caught.  Tags: x_count (early or late writes), x_value
--          (a stale or wrong element), x_live (no x_done), x_err (x_err wrong, or a
--          refused copy that read or wrote).
--   refuse j_cols > MAXCOLS: x_done with x_err, no read, no write, the record untouched.
--   y      tags y (a wrong element), y_live (no d_done); j_rows = 0 drains nothing.
--   y      after the drain, region dst equals the bench's own model of the whole region:
--          rows off..off+rows-1 hold the y beats the bench wrote, every other element
--          still holds what the bench last put there (poison prefill or a host write).
--   fault  f_xkeep_ref is set exactly when the bench flagged a job its own model of the
--          rule does not allow (and A_X_KEEP is on).
--   cycles AIO_CYCLES <case> copy <c> drain <d> against the contract's formulas.
-- Every failure prints `AIO_FAIL <oracle> ...` (note), so a mutation run can tell an
-- oracle kill from a range error (sim/mutate_rows.py `kill_re`).
--
--   tap    (A_X_TAP, docs/2026-12-09_xdirect.md) every A job is preceded by a step issue
--          (s_issue), and the "producer" cases issue a non-A step with FLG_X_TAP on a region
--          and then write it through the region file's ports, as a norm or SwiGLU does.  The
--          bench's model of the record follows the tap rule (cursor from element 0, a write
--          past it or a group write without XWIDE breaks it, the close at the next issue
--          sets (region, cursor)), so `fault` and the skip count are checked against it, and
--          `x_value` compares every element of a skipped job's x with the region: a tap that
--          mirrored a wrong value, missed a write, or let a stale x through fails there.
--          Without TAP the same cases run and every keep after a producer must copy and fault.
-- Generics select the DUT's levers; the defaults are the card's.  The attribution
-- controls of sim/mutants/a_io_attr*.json run the same mutations with a lever off.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;

entity tb_a_io is
  generic(
    WIDE  : boolean := true;    -- A_DRAIN_WIDE
    KEEP  : boolean := true;    -- A_X_KEEP
    XWIDE : boolean := true;    -- A_X_WIDE
    XPIPE : natural := 1;       -- X_PIPE: register stages the card puts on the group port
    TAP   : boolean := false    -- A_X_TAP (x direct); needs KEEP
  );
end entity;

architecture sim of tb_a_io is
  constant SH      : shape_t        := mk_shape(QWEN38_27B, 1);
  constant SZ      : integer_vector := region_sizes(SH);
  constant NREG    : positive := SZ'length;
  constant RMAX    : positive := region_max(SH);
  constant LANES   : positive := 8;
  constant MANT_W  : positive := 16;
  constant GA_W    : positive := 12;
  constant ROWS_IF : positive := 48;
  constant YWORDS  : positive := (RMAX + ROWS_IF - 1) / ROWS_IF;
  constant NONE    : natural  := 255;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal done_sim : boolean := false;

  -- DUT
  signal tok_go, x_go, d_go, x_done, d_done, x_err : std_logic := '0';
  signal j_src, j_dst : natural range 0 to 255 := 0;
  signal j_off, j_rows, j_cols : natural range 0 to 65535 := 0;
  signal j_xkeep, j_ynar, j_xnar : std_logic := '0';
  signal yw_we : std_logic := '0';
  signal yw_word : natural range 0 to YWORDS-1 := 0;
  signal yw_data : std_logic_vector(ROWS_IF*MANT_W-1 downto 0) := (others => '0');
  signal er_en, ew_en, gr_en, gw_we, xw_we, xg_we : std_logic;
  signal er_reg, er_addr, ew_reg, ew_addr : natural;
  signal ew_data : signed(MANT_W-1 downto 0);
  signal gr_reg, gw_reg : unsigned(7 downto 0);
  signal gr_addr, gw_addr : unsigned(GA_W-1 downto 0);
  signal gw_be, xg_be : std_logic_vector(LANES-1 downto 0);
  signal gw_data, xg_data : std_logic_vector(LANES*MANT_W-1 downto 0);
  signal xw_addr, xw_data, xg_addr : std_logic_vector(15 downto 0);
  signal f_xkeep_ref : std_logic;
  signal fault_clr : std_logic := '0';
  signal s_issue, s_tap : std_logic := '0';
  signal s_dst : natural range 0 to 255 := 0;

  -- region file, as region_mem sees it (the muxes below are the top's elmux/wgmux)
  signal el_ren, el_we, w_we, r_en : std_logic := '0';
  signal el_reg, el_wreg : natural range 0 to NREG-1 := 0;
  signal el_addr, el_waddr : natural range 0 to RMAX-1 := 0;
  signal el_rdata, el_wdata, hr_data : signed(MANT_W-1 downto 0);
  signal r_rega, w_regd : unsigned(7 downto 0) := (others => '0');
  signal r_addr, w_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal x_rdata, e_rdata, w_data : std_logic_vector(LANES*MANT_W-1 downto 0);
  signal w_be : std_logic_vector(LANES-1 downto 0);
  signal hr_reg : natural range 0 to NREG-1 := 0;
  signal hr_addr : natural range 0 to RMAX-1 := 0;
  -- the bench's own writers: a host element write (priority, as elmux gives hw_we) and a
  -- group write (never while the DUT drains)
  signal bw_we, bg_we : std_logic := '0';
  signal bw_reg : natural range 0 to NREG-1 := 0;
  signal bw_addr : natural range 0 to RMAX-1 := 0;
  signal bw_data : signed(MANT_W-1 downto 0) := (others => '0');
  signal bg_reg : unsigned(7 downto 0) := (others => '0');
  signal bg_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal bg_be : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal bg_data : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');

  -- activation memory: the DUT's element write or the bench's "host x load", and the
  -- group write through XPIPE register stages (the card's engine boundary)
  type gp_t is record
    we : std_logic; a : std_logic_vector(15 downto 0);
    d : std_logic_vector(LANES*MANT_W-1 downto 0); be : std_logic_vector(LANES-1 downto 0);
  end record;
  type gpa_t is array (0 to XPIPE) of gp_t;
  signal gp : gpa_t := (others => ('0', (others => '0'), (others => '0'), (others => '0')));
  signal bx_we : std_logic := '0';
  signal bx_addr, bx_data : std_logic_vector(15 downto 0) := (others => '0');
  signal am_we : std_logic;
  signal am_waddr, am_wdata : std_logic_vector(15 downto 0);
  signal am_rb : std_logic_vector(9 downto 0) := (others => '0');
  signal am_rd : std_logic_vector(32*16-1 downto 0);
  signal nland : natural := 0;
begin
  clk <= not clk after 5 ns when not done_sim else '0';

  dut : entity work.a_io
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, ROWS_IF => ROWS_IF, MAXROWS => RMAX, MAXCOLS => RMAX,
                A_DRAIN_WIDE => WIDE, A_X_KEEP => KEEP, A_X_WIDE => XWIDE, A_X_TAP => TAP,
                X_PIPE => XPIPE)
    port map(clk => clk, rst => rst, tok_go => tok_go,
             j_src => j_src, j_dst => j_dst, j_off => j_off, j_rows => j_rows,
             j_cols => j_cols, j_xkeep => j_xkeep, j_ynarrow => j_ynar, j_xnarrow => j_xnar,
             x_go => x_go, x_done => x_done, x_err => x_err, d_go => d_go, d_done => d_done,
             yw_we => yw_we, yw_word => yw_word, yw_data => yw_data,
             er_en => er_en, er_reg => er_reg, er_addr => er_addr, el_rdata => el_rdata,
             ew_en => ew_en, ew_reg => ew_reg, ew_addr => ew_addr, ew_data => ew_data,
             gr_en => gr_en, gr_reg => gr_reg, gr_addr => gr_addr, x_rdata => x_rdata,
             gw_we => gw_we, gw_reg => gw_reg, gw_addr => gw_addr, gw_be => gw_be,
             gw_data => gw_data,
             t_el_we => el_we, t_el_wreg => el_wreg, t_g_we => w_we, t_g_wreg => w_regd,
             t_el_waddr => el_waddr, t_el_wdata => el_wdata, t_g_waddr => w_addr,
             t_g_wbe => w_be, t_g_wdata => w_data,
             s_issue => s_issue, s_tap => s_tap, s_dst => s_dst,
             xw_we => xw_we, xw_addr => xw_addr, xw_data => xw_data,
             xg_we => xg_we, xg_addr => xg_addr, xg_data => xg_data, xg_be => xg_be,
             f_xkeep_ref => f_xkeep_ref, fault_clr => fault_clr);

  -- the top's muxes, as the card wires them
  el_ren  <= er_en;
  el_reg  <= er_reg when er_en = '1' else 0;
  el_addr <= er_addr when er_en = '1' else 0;
  el_we    <= '1' when bw_we = '1' else ew_en;
  el_wreg  <= bw_reg when bw_we = '1' else (ew_reg mod NREG);
  el_waddr <= bw_addr when bw_we = '1' else (ew_addr mod RMAX);
  el_wdata <= bw_data when bw_we = '1' else ew_data;
  w_we   <= '1' when bg_we = '1' else gw_we;
  w_regd <= bg_reg when bg_we = '1' else gw_reg;
  w_addr <= bg_addr when bg_we = '1' else gw_addr;
  w_be   <= bg_be when bg_we = '1' else gw_be;
  w_data <= bg_data when bg_we = '1' else gw_data;
  r_en <= gr_en; r_rega <= gr_reg; r_addr <= gr_addr;

  rm : entity work.region_mem
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, SZ => SZ, HOST_WINDOW => true)
    port map(clk => clk,
             el_ren => el_ren, el_reg => el_reg, el_addr => el_addr, el_rdata => el_rdata,
             el_we => el_we, el_wreg => el_wreg, el_waddr => el_waddr, el_wdata => el_wdata,
             r_en => r_en, r_rega => r_rega, r_regb => (others => '0'), r_addr => r_addr,
             x_rdata => x_rdata, e_rdata => e_rdata,
             w_we => w_we, w_regd => w_regd, w_addr => w_addr, w_be => w_be, w_data => w_data,
             hr_reg => hr_reg, hr_addr => hr_addr, hr_data => hr_data);

  gp(0) <= (xg_we, xg_addr, xg_data, xg_be);
  gpipe : for i in 1 to XPIPE generate
    process(clk) begin
      if rising_edge(clk) then gp(i) <= gp(i-1); end if;
    end process;
  end generate;
  am_we    <= '1' when bx_we = '1' else xw_we;
  am_waddr <= bx_addr when bx_we = '1' else xw_addr;
  am_wdata <= bx_data when bx_we = '1' else xw_data;

  am : entity work.act_mem_dp
    generic map(ELEMS => RMAX, BLK => 32, W => 16, GL => LANES)
    port map(wclk => clk, we => am_we, waddr => am_waddr(14 downto 0), wdata => am_wdata,
             gwe => gp(XPIPE).we, gaddr => gp(XPIPE).a, gdata => gp(XPIPE).d,
             gbe => gp(XPIPE).be,
             rclk => clk, rbaddr => am_rb, rdata => am_rd);

  -- writes sampled by the activation memory, counted at the edge that samples them
  landed : process(clk) is
  begin
    if rising_edge(clk) then
      if (am_we = '1' and bx_we = '0') or gp(XPIPE).we = '1' then
        nland <= nland + 1;
      end if;
    end if;
  end process;

  drive : process is
    type rmod_t is array (0 to NREG-1) of integer_vector(0 to RMAX-1);
    variable mdl : rmod_t;
    type ymod_t is array (0 to YWORDS-1) of std_logic_vector(ROWS_IF*MANT_W-1 downto 0);
    variable ym : ymod_t;
    -- the bench's own model of F2's rule
    variable b_valid : boolean := false;
    variable b_src, b_cols : natural := 0;
    variable b_dirty : std_logic_vector(NREG-1 downto 0) := (others => '1');
    -- ... and of the tap (A_X_TAP)
    variable m_on, m_bad : boolean := false;
    variable m_reg, m_cur : natural := 0;
    variable n_skip, n_tapkeep : natural := 0;
    variable b_tap : boolean := false;     -- the record came from a tap, not a copy
    variable s1, s2 : positive := 7;
    variable lo, hi : natural;
    variable gap : boolean;
    variable checks, fails : natural := 0;
    variable cs : natural := 0;

    impure function rnd(n : positive) return natural is
      variable u : real;
    begin
      uniform(s1, s2, u);
      return natural(floor(u * real(n))) mod n;
    end function;

    procedure fail(tag, msg : string) is
    begin
      fails := fails + 1;
      report "AIO_FAIL " & tag & " case " & integer'image(cs) & ": " & msg severity note;
    end procedure;

    procedure tick is
    begin
      wait until rising_edge(clk);
    end procedure;

    impure function region_at(r, a : natural) return integer is
    begin
      return mdl(r)(a);
    end function;

    -- the host window is combinational in region_mem.  1 ps, not delta cycles: a whole
    -- region read at one instant would exceed GHDL's per-instant delta limit.
    procedure hread(r, a : natural; v : out integer) is
    begin
      hr_reg <= r; hr_addr <= a;
      wait for 1 ps;
      v := to_integer(hr_data);
    end procedure;

    procedure host_el(r, a : natural; v : integer) is
    begin
      bw_we <= '1'; bw_reg <= r; bw_addr <= a; bw_data <= to_signed(v, MANT_W);
      tick; bw_we <= '0';
      mdl(r)(a) := v;
      b_dirty(r) := '1';
      if m_on and r = m_reg then
        if a = m_cur then m_cur := m_cur + 1; elsif a > m_cur then m_bad := true; end if;
      end if;
    end procedure;

    procedure host_grp(r, g : natural; be : std_logic_vector(LANES-1 downto 0); base : integer) is
      variable d : std_logic_vector(LANES*MANT_W-1 downto 0);
    begin
      for i in 0 to LANES-1 loop
        d((i+1)*MANT_W-1 downto i*MANT_W) := std_logic_vector(to_signed(base + i, MANT_W));
      end loop;
      bg_we <= '1'; bg_reg <= to_unsigned(r, 8); bg_addr <= to_unsigned(g, GA_W);
      bg_be <= be; bg_data <= d;
      tick; bg_we <= '0';
      for i in 0 to LANES-1 loop
        if be(i) = '1' and g*LANES + i < SZ(r) then
          mdl(r)(g*LANES + i) := to_integer(to_signed(base + i, MANT_W));
        end if;
      end loop;
      b_dirty(r) := '1';
      if m_on and r = m_reg then
        lo := LANES; hi := 0; gap := false;
        for i in 0 to LANES-1 loop
          if be(i) = '1' then
            if lo = LANES then lo := i; end if;
            if hi /= 0 and hi /= i then gap := true; end if;
            hi := i + 1;
          end if;
        end loop;
        if not XWIDE then m_bad := true;
        elsif lo = LANES then null;
        elsif gap or g*LANES + lo > m_cur then m_bad := true;
        elsif g*LANES + hi > m_cur then m_cur := g*LANES + hi;
        end if;
      end if;
    end procedure;

    -- D issues a step: closes an open tap (the record takes it if it is whole), and with
    -- tap = true (a non-A step carrying FLG_X_TAP) opens one on dst
    procedure issue(istap : boolean; dst : natural) is
    begin
      s_issue <= '1'; if istap then s_tap <= '1'; else s_tap <= '0'; end if; s_dst <= dst;
      tick;
      s_issue <= '0'; s_tap <= '0';
      if TAP then
        if m_on and not m_bad then
          b_valid := true; b_src := m_reg; b_cols := m_cur; b_dirty(m_reg) := '0';
          b_tap := true;
        end if;
        m_on := false;
        if istap and dst < NREG then
          m_on := true; m_reg := dst; m_cur := 0; m_bad := false; b_valid := false;
        end if;
      end if;
    end procedure;

    -- a producer step: issue with the tap flag, then write `n` elements of region r from 0
    -- upward (group writes when grp, element writes otherwise), values from `seed`
    procedure producer(r, n : natural; grp : boolean; seed : integer) is
      variable be : std_logic_vector(LANES-1 downto 0);
    begin
      issue(true, r);
      if grp then
        for g in 0 to (n + LANES - 1) / LANES - 1 loop
          for i in 0 to LANES-1 loop
            if g*LANES + i < n then be(i) := '1'; else be(i) := '0'; end if;
          end loop;
          host_grp(r, g, be, (seed + g * 131) mod 30000 - 15000);
        end loop;
      else
        for a in 0 to n-1 loop
          host_el(r, a, (seed + a * 97) mod 30000 - 15000);
        end loop;
      end if;
    end procedure;

    procedure go_token is
    begin
      tok_go <= '1'; tick; tok_go <= '0';
      b_valid := false;
      m_on := false;
    end procedure;

    -- one A job: copy (or skip), the engine's y beats, drain; every oracle
    procedure job(src, cols, dst, off, rows : natural; xk, yn, xn : std_logic) is
      variable allowed, skip, wide_c, wide_d : boolean;
      variable c, n0, nexp, cexp, v, e : integer;
      variable w : std_logic_vector(ROWS_IF*MANT_W-1 downto 0);
      variable dexp : integer;
    begin
      cs := cs + 1;
      issue(false, 0);
      allowed := b_valid and b_src = src and b_cols = cols and b_dirty(src) = '0';
      skip    := KEEP and xk = '1' and allowed;
      if skip and b_tap then n_skip := n_skip + 1; end if;
      wide_c  := XWIDE and xn = '0';
      wide_d  := WIDE and yn = '0' and (off mod LANES) = 0;
      fault_clr <= '1'; tick; fault_clr <= '0';
      j_src <= src; j_cols <= cols; j_dst <= dst; j_off <= off; j_rows <= rows;
      j_xkeep <= xk; j_ynar <= yn; j_xnar <= xn;
      tick;
      n0 := nland;
      x_go <= '1'; tick; x_go <= '0';
      c := 0;
      loop
        tick; c := c + 1;
        exit when x_done = '1';
        if c > 3 * RMAX then fail("x_live", "no x_done"); exit; end if;
      end loop;
      checks := checks + 1;
      if x_err /= '0' then
        fail("x_err", "x_err " & std_logic'image(x_err) & " on a copy of "
             & integer'image(cols) & " cols");
      end if;
      -- x: every write of this copy landed before x_done
      if skip then nexp := 0;
      elsif wide_c then nexp := (cols + LANES - 1) / LANES;
      else nexp := cols; end if;
      checks := checks + 1;
      if nland - n0 /= nexp then
        fail("x_count", "early: " & integer'image(nland - n0) & " of " & integer'image(nexp)
             & " writes landed when x_done was seen");
      end if;
      if skip then cexp := 2;
      elsif wide_c then cexp := (cols + LANES - 1) / LANES + 3 + XPIPE;
      else cexp := cols + 3; end if;
      -- fault
      checks := checks + 1;
      if (f_xkeep_ref = '1') /= (KEEP and xk = '1' and not allowed) then
        fail("fault", "f_xkeep_ref " & std_logic'image(f_xkeep_ref) & ", flag "
             & std_logic'image(xk) & ", rule allows " & boolean'image(allowed));
      end if;
      -- x values, through act_mem's own read port
      for wd in 0 to (cols + 31) / 32 - 1 loop
        am_rb <= std_logic_vector(to_unsigned(wd, 10));
        tick; tick;
        for l in 0 to 31 loop
          if wd*32 + l < cols then
            e := to_integer(signed(am_rd((l+1)*16-1 downto l*16)));
            hread(src, wd*32 + l, v);
            checks := checks + 1;
            if e /= v then
              fail("x_value", "act_mem(" & integer'image(wd*32 + l) & ") = " & integer'image(e)
                   & ", region " & integer'image(src) & " holds " & integer'image(v));
              exit;
            end if;
          end if;
        end loop;
      end loop;
      -- x again: nothing of this copy (or after it) landed once x_done was out
      checks := checks + 1;
      if nland - n0 /= nexp then
        fail("x_count", "late: " & integer'image(nland - n0) & " writes landed by the end of"
             & " the readback, " & integer'image(nexp) & " expected");
      end if;
      if not skip then
        b_valid := true; b_src := src; b_cols := cols; b_dirty(src) := '0';
        b_tap := false;
      end if;
      -- the engine's y beats
      dexp := 0;
      if dst /= NONE then
        for wd in 0 to (rows + ROWS_IF - 1) / ROWS_IF - 1 loop
          for i in 0 to ROWS_IF-1 loop
            w((i+1)*MANT_W-1 downto i*MANT_W) :=
              std_logic_vector(to_signed(rnd(65536) - 32768, MANT_W));
          end loop;
          ym(wd) := w;
          yw_we <= '1'; yw_word <= wd; yw_data <= w;
          tick;
        end loop;
        yw_we <= '0';
        tick;
        d_go <= '1'; tick; d_go <= '0';
        dexp := 0;
        loop
          tick; dexp := dexp + 1;
          exit when d_done = '1';
          if dexp > 3 * RMAX then fail("y_live", "no d_done"); exit; end if;
        end loop;
        tick; tick;   -- the last write lands
        for i in 0 to rows-1 loop
          mdl(dst)(off + i) := to_integer(signed(ym(i / ROWS_IF)(((i mod ROWS_IF)+1)*MANT_W-1
                                                                 downto (i mod ROWS_IF)*MANT_W)));
        end loop;
        b_dirty(dst) := '1';
        for a in 0 to SZ(dst)-1 loop
          hread(dst, a, v);
          checks := checks + 1;
          if v /= mdl(dst)(a) then
            fail("y", "region " & integer'image(dst) & "(" & integer'image(a) & ") = "
                 & integer'image(v) & ", model " & integer'image(mdl(dst)(a)));
            exit;
          end if;
        end loop;
        report "AIO_CYCLES case " & integer'image(cs) & " copy " & integer'image(c)
               & " drain " & integer'image(dexp) severity note;
        if rows = 0 then e := 1;
        elsif wide_d then e := (rows + LANES - 1) / LANES + 1; else e := rows; end if;
        checks := checks + 1;
        if dexp /= e then
          fail("cycles", "drain " & integer'image(dexp) & ", want " & integer'image(e));
        end if;
      else
        report "AIO_CYCLES case " & integer'image(cs) & " copy " & integer'image(c)
               & " drain 0" severity note;
      end if;
      checks := checks + 1;
      if c /= cexp then
        fail("cycles", "copy " & integer'image(c) & ", want " & integer'image(cexp));
      end if;
    end procedure;

    -- a copy past MAXCOLS: refused (x_done with x_err), nothing read or written, no F2
    -- fault, the record untouched (the bench's model b_* is not changed either)
    procedure job_refused(src, cols : natural; xk : std_logic) is
      variable c, n0 : integer;
      variable touched : boolean := false;
    begin
      cs := cs + 1;
      issue(false, 0);
      fault_clr <= '1'; tick; fault_clr <= '0';
      j_src <= src; j_cols <= cols; j_dst <= NONE; j_off <= 0; j_rows <= 0;
      j_xkeep <= xk; j_ynar <= '0'; j_xnar <= '0';
      tick;
      n0 := nland;
      x_go <= '1'; tick; x_go <= '0';
      c := 0;
      loop
        tick; c := c + 1;
        if not touched and (er_en = '1' or gr_en = '1' or xw_we = '1' or xg_we = '1') then
          touched := true;
          fail("x_err", "refused copy of " & integer'image(cols) & " cols read or wrote");
        end if;
        exit when x_done = '1';
        if c > 64 then fail("x_live", "no x_done on a refused copy"); exit; end if;
      end loop;
      checks := checks + 1;
      if x_err /= '1' then
        fail("x_err", "x_err " & std_logic'image(x_err) & " with x_done on a copy of "
             & integer'image(cols) & " cols");
      end if;
      checks := checks + 1;
      if f_xkeep_ref /= '0' then
        fail("fault", "f_xkeep_ref set by a refused copy");
      end if;
      tick; tick; tick;
      checks := checks + 1;
      if nland /= n0 then
        fail("x_count", "refused copy landed " & integer'image(nland - n0) & " writes");
      end if;
      report "AIO_CYCLES case " & integer'image(cs) & " copy " & integer'image(c)
             & " drain 0 (refused)" severity note;
      checks := checks + 1;
      if c /= 1 then
        fail("cycles", "refused copy " & integer'image(c) & ", want 1");
      end if;
    end procedure;

    constant R_X : natural := 0;  constant R_XN : natural := 1; constant R_QKV : natural := 2;
    constant R_Z : natural := 3;  constant R_BETA : natural := 4; constant R_KIN : natural := 7;
    constant R_QG : natural := 6; constant R_Y : natural := 9; constant R_G : natural := 10;
    constant R_U : natural := 11; constant R_H : natural := 12; constant R_ER : natural := 13;
    variable ones : std_logic_vector(LANES-1 downto 0) := (others => '1');
    variable bev : std_logic_vector(LANES-1 downto 0);
    variable sh_src, sh_cols, sh_dst, sh_rows : natural;
    variable fl : std_logic;
  begin
    -- reset, then the poison prefill of every region through the group port
    for i in 0 to 9 loop tick; end loop;
    rst <= '0';
    tick;
    for r in 0 to NREG-1 loop
      for g in 0 to (SZ(r) + LANES - 1) / LANES - 1 loop
        host_grp(r, g, ones, (r * 4099 + g * 37) mod 30000 - 15000);
      end loop;
    end loop;
    b_dirty := (others => '1');
    go_token;

    -- ---- the 27B A shapes, in a block's order (every flag a real program would set)
    job(R_XN, 5120, R_QKV, 0,    2048,  '0', '0', '0');
    job(R_XN, 5120, R_QKV, 2048, 2048,  '1', '0', '0');
    job(R_XN, 5120, R_QKV, 4096, 6144,  '1', '0', '0');
    job(R_XN, 5120, R_Z,   0,    6144,  '1', '0', '0');
    job(R_XN, 5120, R_BETA, 0,   48,    '1', '0', '0');
    job(R_XN, 5120, R_KIN, 0,    1024,  '1', '0', '0');
    job(R_XN, 5120, R_QG,  0,    12288, '1', '0', '0');
    job(R_Y,  6144, R_ER,  0,    5120,  '0', '0', '0');
    job(R_XN, 5120, R_G,   0,    17408, '1', '0', '0');
    job(R_XN, 5120, R_U,   0,    17408, '1', '0', '0');
    job(R_H, 17408, R_ER,  0,    5120,  '0', '0', '0');
    -- lm_head windows: copy only (FLG_TO_SMP, no region destination)
    job(R_XN, 5120, NONE,  0,    17280, '1', '0', '0');
    job(R_XN, 5120, NONE,  0,    6400,  '1', '0', '0');
    -- ---- the fallbacks and the odd shapes
    job(R_XN, 5120, R_X,   4,    44,    '0', '0', '0');   -- misaligned: narrow drain
    job(R_XN, 5120, R_X,   8,    44,    '1', '0', '0');   -- rows not a multiple of 8
    job(R_U, 5117,  R_ER,  0,    5120,  '0', '0', '0');   -- cols not a multiple of 8
    job(R_U, 5117,  R_ER,  0,    5120,  '1', '1', '1');   -- both narrow flags
    job(R_XN, 5120, R_KIN, 0,    1024,  '0', '1', '0');   -- y narrow only
    job(R_XN, 5120, R_KIN, 0,    1024,  '0', '0', '1');   -- x narrow only
    -- ---- wrong flags, each a different way for the record to be stale (M9..M14)
    job(R_XN, 5120, R_KIN, 0, 1024, '0', '0', '0');
    host_el(R_XN, 17, region_at(R_XN, 17) + 1);                    -- element write (M9)
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    host_grp(R_XN, 3, "00100000", 1234);                            -- group write (M10)
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    bx_we <= '1'; bx_addr <= x"0000"; bx_data <= x"7ABC"; tick; bx_we <= '0';
    go_token;                                                       -- host x load + go (M11)
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    job(R_U, 5120, R_KIN, 0, 1024, '0', '0', '0');                  -- U copied, clean
    job(R_XN, 5120, R_KIN, 0, 1024, '0', '0', '0');                 -- now XN in act_mem
    job(R_U, 5120, R_KIN, 0, 1024, '1', '0', '0');                  -- other src (M12)
    job(R_H, 17408, R_ER, 0, 5120, '0', '0', '0');                  -- 17408 cols of H
    job(R_G, 5120, R_KIN, 0, 1024, '0', '0', '0');                  -- 5120 cols of G
    job(R_G, 17408, R_ER, 0, 5120, '1', '0', '0');                  -- more cols (M13)
    go_token;
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');                 -- first after go (M14)
    -- ---- the previous A job drained into its own source region (plan Review Focus 1):
    -- the second job's keep is right, its drain dirties U, the third's flag is wrong
    job(R_U, 5120, R_KIN, 0, 1024, '0', '0', '0');
    job(R_U, 5120, R_U,   0, 5120, '1', '0', '0');
    job(R_U, 5120, R_KIN, 0, 1024, '1', '0', '0');
    -- ---- tail masks and the misaligned fallback (plan Review Focus 4)
    job(R_XN, 5120, R_X,  8,  1,    '0', '0', '0');
    job(R_XN, 5120, R_X,  16, 7,    '1', '0', '0');
    job(R_XN, 5120, R_X,  24, 9,    '1', '0', '0');
    job(R_XN, 5120, R_U,  0,  4097, '1', '0', '0');
    job(R_XN, 5120, R_X,  3,  9,    '1', '0', '0');
    -- ---- empty drains (fix round 1, m3): wide arm, then the narrow fallback
    job(R_XN, 5120, R_X,  0,  0,    '1', '0', '0');
    job(R_XN, 5120, R_X,  3,  0,    '1', '0', '0');
    -- ---- copies past MAXCOLS are refused (fix round 1, m2).  The keep job after them
    -- is allowed by the model only if the refusals left the record alone.
    job_refused(R_XN, RMAX + 1, '0');
    job_refused(R_XN, 65535,    '1');
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');

    -- ---- A_X_TAP (x direct): producers write the region, the next A job keeps.  Run
    -- with and without TAP; without it every keep below is refused (copy + fault).
    n_tapkeep := n_skip;
    producer(R_XN, 5120, true, 101);                                -- T1 a wide norm
    job(R_XN, 5120, R_KIN, 0, 1024,  '1', '0', '0');
    job(R_XN, 5120, R_G,   0, 17408, '1', '0', '0');                -- still kept
    producer(R_H, 17408, false, 202);                               -- T2 element writes
    job(R_H, 17408, R_ER, 0, 5120, '1', '0', '0');
    producer(R_U, 5117, true, 303);                                 -- T3 tail lanes
    job(R_U, 5117, R_ER, 0, 5120, '1', '0', '0');
    issue(true, R_XN);                                              -- T4 out of order
    host_grp(R_XN, 1, ones, 11);
    for g in 0 to 639 loop
      if g /= 1 then host_grp(R_XN, g, ones, 13 + g); end if;
    end loop;
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_U, 5117, true, 313);                                 -- T4b a broken tap
    host_grp(R_U, 700, ones, 5);                                    --    leaves the record
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');                 --    invalid (not XN's)
    issue(true, R_XN);                                              -- T4c a hole: group 1
    for g in 0 to 639 loop                                          --    never written
      if g /= 1 then host_grp(R_XN, g, ones, 19 + g); end if;
    end loop;
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_XN, 5000, true, 404);                                -- T5 short
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_XN, 5120, true, 505);                                -- T13 long
    job(R_XN, 5117, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_XN, 5120, true, 606);                                -- T6 written after
    issue(false, 0);                                                --    the close
    host_el(R_XN, 5, region_at(R_XN, 5) + 3);
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_XN, 5120, true, 707);                                -- T7 rewritten inside
    host_el(R_XN, 7, region_at(R_XN, 7) - 9);                       --    the tap: mirrored
    host_grp(R_XN, 2, "00011100", 4321);
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_XN, 5120, true, 808);                                -- T8 a second tap
    producer(R_G, 5120, true, 909);                                 --    replaces the first
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_G, 5120, true, 111);
    job(R_G, 5120, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_XN, 5120, true, 222);                                -- T9 token boundary
    go_token;
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    issue(true, R_XN);                                              -- T10 other regions
    for g in 0 to 639 loop                                          --    written between
      host_grp(R_XN, g, ones, 17 * g);
      if g mod 100 = 0 then host_el(R_U, g, g); end if;
    end loop;
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    issue(true, R_XN);                                              -- T11 a non-region tap
    issue(true, NONE);                                              --    closes it
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    producer(R_XN, 5120, false, 333);                               -- T12 element producer,
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');                 --    then a copy job
    job(R_U, 5120, R_KIN, 0, 1024, '0', '0', '0');
    job(R_XN, 5120, R_KIN, 0, 1024, '1', '0', '0');
    n_tapkeep := n_skip - n_tapkeep;
    report "AIO_TAP skips " & integer'image(n_tapkeep) severity note;
    checks := checks + 1;
    if TAP and n_tapkeep < 8 then
      fail("tap_vacuous", integer'image(n_tapkeep) & " skips in the tap cases, want >= 8");
    elsif not TAP and n_tapkeep /= 0 then
      fail("tap_vacuous", integer'image(n_tapkeep) & " skips in the tap cases with TAP off");
    end if;

    -- ---- random interleavings: shapes, host writes and flags right or wrong
    for n in 1 to 30 loop
      case rnd(4) is
        when 0      => sh_src := R_XN; sh_cols := 5120;  sh_dst := R_G;  sh_rows := 17408;
        when 1      => sh_src := R_XN; sh_cols := 5120;  sh_dst := R_KIN; sh_rows := 1024;
        when 2      => sh_src := R_H;  sh_cols := 17408; sh_dst := R_ER; sh_rows := 5120;
        when others => sh_src := R_Y;  sh_cols := 6144;  sh_dst := R_ER; sh_rows := 5120;
      end case;
      case rnd(6) is
        when 0 => host_el(sh_src, rnd(sh_cols), rnd(30000));
        when 1 =>
          for i in 0 to LANES-1 loop
            if rnd(2) = 1 then bev(i) := '1'; else bev(i) := '0'; end if;
          end loop;
          host_grp(sh_src, rnd(sh_cols / LANES), bev, rnd(30000));
        when 2 => go_token;
        when others => null;
      end case;
      if rnd(3) /= 0 then fl := '1'; else fl := '0'; end if;
      job(sh_src, sh_cols, sh_dst, 0, sh_rows, fl, '0', '0');
    end loop;
    -- ... and with producers (whole, short, or broken by a write past the cursor)
    for n in 1 to 20 loop
      case rnd(3) is
        when 0      => sh_src := R_XN; sh_cols := 5120;  sh_dst := R_KIN; sh_rows := 1024;
        when 1      => sh_src := R_H;  sh_cols := 17408; sh_dst := R_ER; sh_rows := 5120;
        when others => sh_src := R_Y;  sh_cols := 6144;  sh_dst := R_ER; sh_rows := 5120;
      end case;
      case rnd(6) is
        when 0 | 1 | 2 => producer(sh_src, sh_cols, rnd(2) = 1, rnd(30000));
        when 3 => producer(sh_src, sh_cols - 8 * rnd(3), true, rnd(30000));
        when 4 =>
          producer(sh_src, sh_cols, true, rnd(30000));
          issue(false, 0);                                    -- a step between: closed
          host_el(sh_src, rnd(sh_cols), rnd(30000));
        when others => null;
      end case;
      if rnd(4) = 0 then host_el(sh_src, rnd(sh_cols), rnd(30000)); end if;
      if rnd(3) /= 0 then fl := '1'; else fl := '0'; end if;
      job(sh_src, sh_cols, sh_dst, 0, sh_rows, fl, '0', '0');
    end loop;

    if fails = 0 then
      report "PASS: tb_a_io checks=" & integer'image(checks) severity note;
    else
      report "tb_a_io: FAIL " & integer'image(fails) severity failure;
    end if;
    done_sim <= true;
    wait;
  end process;
end architecture;
