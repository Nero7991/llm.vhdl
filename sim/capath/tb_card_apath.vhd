-- sim/capath/tb_card_apath.vhd -- THE CARD'S UNIT A PATH THROUGH A TOKEN (2026-12-10,
-- docs/2026-12-10_card-apath-bench.md).  Run by sim/capath/run_capath.sh (gate row sim:capath),
-- never by the sim/tb_*.vhd glob: its closure includes hw/fk33/rtl/fk33_engine.vhd and two
-- files generated at run time, which the planner does not scan.
--
-- WHAT IS REAL (the card's text, the card's generics, JC 27B TP3 build jccard_clev1):
--   * card_ga_desc: rtl/fk33_llama_top.vhd's `ga_desc` arm, cut verbatim at run time
--     (sim/capath/gen_capath.py): the ga_desc FSM, rtl/a_io.vhd (copy-in, x keep, x direct tap,
--     wide drain), rtl/a_job_counter.vhd, rtl/a_desc_adapter.vhd (the three AXI-Lite writes).
--     A_DRAIN_WIDE, A_X_KEEP, A_X_WIDE (JC_A_LEVERS), A_X_TAP (JC_XDIRECT_LEVERS; generic XTAP
--     here), A_X_PIPE 1, A_ROWS_IF 48, A_N_JOBS 612, SMP_EN, TP_RES3.
--   * capath_eng: hw/fk33/rtl/fk33_engine.vhd (the card's engine cell) with the card's BD
--     values: A_TILED, A_CLK_SPLIT, A_X_WIDE, SHAPE_FAST (JC_AH_LEVERS), USE_XEXP_PORT, CB_STYLE
--     distributed, FAST_POP false (levers_off.patch), CHECK_JOB_INDEX false (not set in the BD),
--     X_PIPE 1: rtl/matvec_int4_desc_axi.vhd and the tiled array rtl/mv4i_tiled.vhd behind it.
--   * LEVER 2 (docs/2026-12-10_a-prefetch.md), generic APREF: the card top's A_PREFETCH (the
--     adapter's GO-only issue) and the engine's DESC_PREFETCH (sequential DESC_PTR, the shadow
--     fetch and search, codebook reuse), both off by default as on the card today.
--     CHKIDX sets the engine's CHECK_JOB_INDEX (the descriptor's stamped index against
--     a_job_counter), TOKENS runs the (cut) program that many times with a token start
--     between, so a token's first job meets a shadow left by the last token's last job.
--   * rtl/region_mem.vhd, the region file, at the scaled shape's sizes.
--   * clocks at the card ratio: clk_core 125 MHz, aclk_a 400 MHz (jccard_clev1 PROVENANCE).
--   * the program: the TP3 die-0 token of sim/llama_top_dtbl_tp3_d0_xd_b4a2h64.hex, and real
--     descriptors (tools/gen_mv4i_desc.build_descriptor) for every A job.
-- WHAT IS MODELLED (and why it cannot be the card's own):
--   * D (seq core): the bench replays the program's steps on the issue interface (job_issue,
--     job_issue_oh, the job fields, u_ack) with D_GAP cycles from a unit's done to the next
--     issue (5, MEASURED by docs/2026-12-09_desc-prefetch.md).
--   * every non-A step: a producer that writes its destination through the region file's
--     group write port, 8 lanes, ascending, one group a cycle (the wide norm/SwiGLU order the
--     xdirect record's card-cursor replay accepted).  Values from the vector file, not computed.
--   * engctl: the Xilinx SmartConnect between the adapter and eng/s_axi (encrypted IP, no
--     GHDL model): LITE_LAT core cycles each way.  ESTIMATE.
--   * HBM, d_cdc (axi_clock_converter) and d_rs (axi_register_slice) on the descriptor master:
--     one slave per AXI port, HBM_LAT cycles from AR accept to the first R beat of every burst,
--     bursts pipelined, one beat a cycle.  The descriptor port (m27, core_clk under
--     A_CLK_SPLIT) adds D_EXTRA core cycles for the converter and the slice.  ESTIMATE.
--   * the exponent store: a per-region exponent the producers and A's done set.
-- THE ORACLES (none computed from a run of the DUT):
--   y     every element A's drain writes to the region file (either write port) is in
--         dst_off .. dst_off+n_rows-1 of its job's destination and equals ref/matvec_int4.c's
--         answer for the x the model holds (sim/capath/gen_capath.py); every row is written;
--         the sampler beats of the lm_head job equal its raw s32 rows; y_exp at done equals the
--         reference's.  Tags: CAPATH_FAIL y / y_miss / y_exp / smp.
--   skip  the number of A jobs that read no x from the region file equals the program's
--         FLG_X_KEEP count (tap program with the lever, or keep-only program): the lever really
--         skipped the copies it claims.  Tag: CAPATH_FAIL skips.
--   fault err_xkeep_ref at the end equals EXP_XREF (1 only where the program flags a keep the
--         RTL must refuse: the rogue variant, or a tap program without the lever).  u_err,
--         a_job_err and f_lost_a stay clear.
-- TIMING: per A job, every boundary of the job as the card sees it, in clk_core cycles from
-- the issue (CAPATH_T lines), and the engine's CYCLES register (0x34) read after each job, which
-- is the window the silicon census (breakdown_n1a) subtracts.  sim/capath/capath_summary.py
-- turns them into the per-job constant table.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package capath_mem_pkg is
  type slv_arr is array (natural range <>) of std_logic_vector(255 downto 0);
  type slv_ptr is access slv_arr;
  type int_arr is array (natural range <>) of integer;
  type int_ptr is access int_arr;
  type mem_t is protected
    procedure init(n : natural);
    procedure put(i : natural; a : integer; d : std_logic_vector(255 downto 0));
    impure function get(a : integer) return std_logic_vector;
  end protected;
  shared variable hbm : mem_t;
end package;

package body capath_mem_pkg is
  type mem_t is protected body
    variable adr : int_ptr;
    variable dat : slv_ptr;
    variable cnt : natural := 0;
    procedure init(n : natural) is
    begin
      adr := new int_arr(0 to n - 1);
      dat := new slv_arr(0 to n - 1);
      cnt := n;
    end procedure;
    procedure put(i : natural; a : integer; d : std_logic_vector(255 downto 0)) is
    begin
      adr(i) := a; dat(i) := d;
      assert i = 0 or adr(i - 1) < a report "capath_mem: image not sorted" severity failure;
    end procedure;
    -- the beat at beat address a; zero where the image holds nothing (pad)
    impure function get(a : integer) return std_logic_vector is
      variable lo, hi, mid : integer;
    begin
      lo := 0; hi := cnt - 1;
      while lo <= hi loop
        mid := (lo + hi) / 2;
        if adr(mid) = a then return dat(mid);
        elsif adr(mid) < a then lo := mid + 1;
        else hi := mid - 1; end if;
      end loop;
      return (255 downto 0 => '0');
    end function;
  end protected body;
end package body;

-- ---------------------------------------------------------------- one AXI3 read slave
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.capath_mem_pkg.all;

entity capath_hbm_port is
  generic(LAT : positive; QD : positive := 32);
  port(clk, rstn : in std_logic;
       arvalid : in std_logic; arready : out std_logic := '0';
       araddr : in std_logic_vector(32 downto 0); arlen : in std_logic_vector(3 downto 0);
       rvalid : out std_logic := '0'; rready : in std_logic;
       rdata : out std_logic_vector(255 downto 0) := (others => '0');
       rlast : out std_logic := '0');
end entity;

architecture model of capath_hbm_port is
begin
  process(clk) is
    type q_t is array (0 to QD - 1) of integer;
    variable qa, ql, qr : q_t;
    variable head, tail, n, beat, c : integer := 0;
    variable rv, ar : std_logic := '0';
  begin
    if rising_edge(clk) then
      c := c + 1;
      if rstn = '0' then
        head := 0; tail := 0; n := 0; beat := 0; rv := '0'; ar := '0';
        arready <= '0'; rvalid <= '0'; rlast <= '0';
      else
        -- R: the beat on the bus was taken at this edge
        if rv = '1' and rready = '1' then
          if beat = ql(head) - 1 then
            head := (head + 1) mod QD; n := n - 1; beat := 0;
          else
            beat := beat + 1;
          end if;
        end if;
        -- AR taken at this edge: its first beat can be taken LAT edges later
        if arvalid = '1' and ar = '1' then
          qa(tail) := to_integer(unsigned(araddr(32 downto 5)));
          ql(tail) := to_integer(unsigned(arlen)) + 1;
          qr(tail) := c + LAT - 1;
          tail := (tail + 1) mod QD; n := n + 1;
        end if;
        if n > 0 and c >= qr(head) then
          rv := '1';
          rdata <= hbm.get(qa(head) + beat);
          if beat = ql(head) - 1 then rlast <= '1'; else rlast <= '0'; end if;
        else
          rv := '0'; rlast <= '0';
        end if;
        rvalid <= rv;
        if n < QD - 1 then ar := '1'; else ar := '0'; end if;
        arready <= ar;
      end if;
    end if;
  end process;
end architecture;

-- ================================================================ the bench
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;
use work.util_pkg.clog2;
use work.capath_mem_pkg.all;

entity tb_card_apath is
  generic(
    VEC       : string  := "capath_vec.txt";
    XTAP      : boolean := true;    -- A_X_TAP built (JC_XDIRECT_LEVERS)
    PROG_TAP  : boolean := true;    -- the program's flags: --x-keep --x-tap norm_swg, else --x-keep
    EXP_XREF  : integer := -1;      -- err_xkeep_ref at the end; -1 derives it (see `xref_want`)
    EXP_SKIP  : integer := -1;      -- A jobs that read no x; -1 derives it, -2 does not check
    HBM_LAT   : positive := 40;     -- aclk_a cycles, AR accept to first R beat, every burst
    D_EXTRA   : natural := 6;       -- core cycles d_cdc + d_rs add to a descriptor fetch
    LITE_LAT  : positive := 4;      -- engctl: core cycles each way (request, response)
    D_GAP     : positive := 5;      -- D: unit done seen -> next issue
    P_LAT     : positive := 6;      -- producer: issue -> first region write
    BAD_STEP  : integer := -2;      -- teeth: this producer step writes element BAD_ELEM + 1
    BAD_ELEM  : natural := 5;
    CORE_HALF_PS : positive := 4000;   -- 125 MHz
    ACLK_HALF_PS : positive := 1250;   -- 400 MHz
    TIMING    : boolean := true;
    STEPS     : natural := 0;       -- run only the first STEPS steps (0: the whole token)
    APREF     : boolean := false;   -- lever 2: A_PREFETCH (top) and DESC_PREFETCH (engine)
    CHKIDX    : boolean := false;   -- the engine's CHECK_JOB_INDEX
    TOKENS    : positive := 1       -- the program this many times, a token start before each
  );
end entity;

architecture sim of tb_card_apath is
  constant SH      : shape_t        := mk_shape_scaled(4, 2, 64);
  constant SZ      : integer_vector := region_sizes(SH);
  constant NREG    : positive := SZ'length;
  constant RMAX    : positive := region_max(SH);
  constant LANES   : positive := 8;
  constant MANT_W  : positive := 16;
  constant EXP_W   : positive := 16;
  -- the card top's own expressions (gen_capath.py refuses a top whose text moved)
  constant VN_W    : positive := maximum(13, clog2(RMAX + 1));
  constant GA_W    : natural  := VN_W - clog2(LANES);
  constant A_MAXROWS : positive := RMAX;
  constant ARENA   : natural := 16#10000#;
  constant MAXS    : positive := 256;
  constant MAXV    : positive := 65536;

  signal cclk, aclk : std_logic := '0';
  signal rst : std_logic := '1';
  signal rstn : std_logic := '0';
  signal fin : boolean := false;

  -- D's issue interface
  signal go : std_logic := '0';
  signal job_issue : std_logic := '0';
  signal job_issue_oh : std_logic_vector(NUNIT-1 downto 0) := (others => '0');
  signal job_opcode : unsigned(3 downto 0) := (others => '0');
  signal job_src, job_dst : unsigned(7 downto 0) := (others => '0');
  signal job_dst_off, job_n_rows, job_n_cols : unsigned(31 downto 0) := (others => '0');
  signal job_flags : std_logic_vector(7 downto 0) := (others => '0');
  signal job_epoch : unsigned(3 downto 0) := (others => '0');
  signal u_ack : std_logic_vector(NUNIT-1 downto 0) := (others => '0');

  -- region file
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
  -- the producer model's group write
  signal pg_we : std_logic := '0';
  signal pg_reg : unsigned(7 downto 0) := (others => '0');
  signal pg_addr : unsigned(GA_W-1 downto 0) := (others => '0');
  signal pg_be : std_logic_vector(LANES-1 downto 0) := (others => '0');
  signal pg_data : std_logic_vector(LANES*MANT_W-1 downto 0) := (others => '0');

  -- the exponent store
  type exp_arr is array (0 to 255) of integer;
  signal rexp : exp_arr := (others => 0);
  signal exp_rd : signed(EXP_W-1 downto 0);

  -- ga_desc outputs
  signal ar_en, aw_we, smp_be_we, smp_run, f_lost_a : std_logic;
  signal ar_reg, aw_reg, a_exp_region : unsigned(7 downto 0);
  signal ar_addr, aw_addr : unsigned(GA_W-1 downto 0);
  signal aw_be : std_logic_vector(LANES-1 downto 0);
  signal aw_data : std_logic_vector(LANES*MANT_W-1 downto 0);
  signal a_exp_seg : unsigned(1 downto 0);
  signal smp_be_msk : std_logic_vector(47 downto 0);
  signal smp_yexp_i : signed(EXP_W-1 downto 0);
  signal smp_be_idx : unsigned(31 downto 0);
  signal smp_be_dat : std_logic_vector(48*32-1 downto 0);
  signal u_ready, u_done, u_err, u_start, ur_en, uw_en : std_logic;
  signal ur_reg, ur_addr, uw_reg, uw_addr : natural;
  signal uw_data : signed(MANT_W-1 downto 0);
  signal u_done_epoch : std_logic_vector(3 downto 0);
  signal u_y_exp : std_logic_vector(EXP_W-1 downto 0);
  signal m_xgo, m_xdone, m_dgo, m_ddone, m_adstart, m_adready, m_addone, m_adack, m_jcret
    : std_logic;
  signal err_xkeep_ref : std_logic;

  -- adapter <-> engctl <-> engine
  signal a_awaddr : std_logic_vector(11 downto 0);
  signal a_awvalid, a_awready, a_wvalid, a_wready, a_bvalid, a_bready : std_logic;
  signal a_wdata : std_logic_vector(31 downto 0);
  signal a_wstrb : std_logic_vector(3 downto 0);
  signal a_bresp : std_logic_vector(1 downto 0) := "00";
  signal e_awvalid, e_awready, e_wvalid, e_wready, e_bvalid, e_bready : std_logic := '0';
  signal e_awaddr : std_logic_vector(11 downto 0) := (others => '0');
  signal e_wdata : std_logic_vector(31 downto 0) := (others => '0');
  signal e_bresp : std_logic_vector(1 downto 0);
  signal h_arvalid, h_arready, h_rvalid, h_rready : std_logic := '0';
  signal h_araddr : std_logic_vector(11 downto 0) := (others => '0');
  signal h_rdata : std_logic_vector(31 downto 0);
  signal a_job_index, a_jobs_issued, a_x_exp, a_y_exp : std_logic_vector(31 downto 0);
  signal a_x_we, a_x_gwe, a_y_we, a_job_done, a_job_err : std_logic;
  signal a_x_waddr, a_x_wdata, a_x_gaddr, a_y_addr : std_logic_vector(15 downto 0);
  signal a_x_gdata : std_logic_vector(127 downto 0);
  signal a_x_gbe : std_logic_vector(7 downto 0);
  signal a_y_data : std_logic_vector(48*64-1 downto 0);
  signal a_y_mask : std_logic_vector(47 downto 0);

  -- HBM
  signal m_arvalid, m_arready, m_rvalid, m_rready, m_rlast : std_logic_vector(27 downto 0);
  signal m_araddr : std_logic_vector(28*33-1 downto 0);
  signal m_arlen : std_logic_vector(28*4-1 downto 0);
  signal m_rdata : std_logic_vector(28*256-1 downto 0);

  -- the program and the reference, loaded at time 0
  type step_t is record
    idx, op, src, dst, off, rows, cols, foff, fon, aj, rogue : integer;
    wbase, woff, wn, wexp : integer;          -- producer writes (wbase into wv)
    ybase, yrows, yexp, ymode : integer;      -- A job reference (ybase into yv)
  end record;
  type step_arr is array (0 to MAXS-1) of step_t;
  type vals_t is array (0 to MAXV-1) of integer;
  type ajs_t is array (0 to MAXS-1) of integer;

  shared variable prog : step_arr;
  shared variable wv, yv : vals_t;
  shared variable nstep, naj, kon, koff, ntap, is_rogue : integer := 0;
  signal loaded : boolean := false;

  -- the A job in flight, for the y monitor
  signal cur_aj : integer := -1;
  signal cur_step : integer := 0;
  shared variable ywr : vals_t;               -- per row of the current job: times written
  shared variable nfail : integer := 0;
  shared variable n_ychk : integer := 0;
  shared variable n_skip : integer := 0;
  shared variable n_done : integer := 0;
  shared variable naj_run, kon_run, koff_run : integer := 0;   -- within the STEPS cut

  -- timing
  type tarr is array (0 to 31) of time;
  shared variable ev : tarr;
  constant T_ISS : natural := 0;  constant T_XDONE : natural := 1;
  constant T_AW1 : natural := 2;  constant T_B1 : natural := 3;
  constant T_AW2 : natural := 4;  constant T_B2 : natural := 5;
  constant T_AW3 : natural := 6;  constant T_B3 : natural := 7;
  constant T_GO : natural := 8;   constant T_DAR : natural := 9;
  constant T_DR0 : natural := 10; constant T_DRL : natural := 11;
  constant T_WAR : natural := 12; constant T_WR0 : natural := 13;
  constant T_WRL : natural := 14; constant T_Y0 : natural := 15;
  constant T_YL : natural := 16;  constant T_JD : natural := 17;
  constant T_ADD : natural := 18; constant T_DGO : natural := 19;
  constant T_DW0 : natural := 20; constant T_DWL : natural := 21;
  constant T_DDN : natural := 22; constant T_UDN : natural := 23;
  constant T_NXT : natural := 24; constant T_XR0 : natural := 25;
  constant T_XRL : natural := 26;
  constant NEV : natural := 27;
  shared variable cycles_q : integer := -1;
  signal in_a : boolean := false;
  signal ended : boolean := false;

  function fl_keep(p : step_t) return boolean is
    variable f : integer;
  begin
    if PROG_TAP then f := p.fon; else f := p.foff; end if;
    return p.op = OP_A_JOB and (f / FLG_X_KEEP) mod 2 = 1;
  end function;

  procedure fail(msg : string) is
  begin
    nfail := nfail + 1;
    report "CAPATH_FAIL " & msg severity note;
  end procedure;

  function cc(t, t0 : time; half : positive) return string is
    variable v : integer;
  begin
    if t < t0 then return "-"; end if;
    v := (t - t0) / 1 ps;
    -- core cycles, two decimals
    return integer'image(v / (2 * half)) & "." &
           integer'image(((v mod (2 * half)) * 100) / (2 * half) / 10) &
           integer'image((((v mod (2 * half)) * 100) / (2 * half)) mod 10);
  end function;
begin
  -- the two clocks, each from its own process (no delta-skewed derived clock)
  pc : process begin
    while not fin loop
      cclk <= '0'; wait for CORE_HALF_PS * 1 ps; cclk <= '1'; wait for CORE_HALF_PS * 1 ps;
    end loop;
    wait;
  end process;
  pa : process begin
    while not fin loop
      aclk <= '0'; wait for ACLK_HALF_PS * 1 ps; aclk <= '1'; wait for ACLK_HALF_PS * 1 ps;
    end loop;
    wait;
  end process;
  rstn <= not rst;

  -- ---------------------------------------------------------------- the DUT
  ga : entity work.card_ga_desc
    generic map(LANES => LANES, MANT_W => MANT_W, EXP_W => EXP_W, EPOCH_W => 4,
                REGMAX => RMAX, SMP_EN => true, A_ROWS_IF => 48, A_DRAIN_WIDE => true,
                A_X_WIDE => true, A_X_TAP => XTAP, TP_RES3 => true, A_DESC => true,
                A_N_JOBS => 612, A_X_KEEP => true, A_X_PIPE => 1, A_PREFETCH => APREF,
                GA_W => GA_W,
                A_MAXROWS => A_MAXROWS)
    port map(clk => cclk, rst => rst, go => go, seq_rst => '0',
             a_arena_base => std_logic_vector(to_unsigned(ARENA, 40)),
             a_awaddr => a_awaddr, a_awvalid => a_awvalid, a_awready => a_awready,
             a_wdata => a_wdata, a_wstrb => a_wstrb, a_wvalid => a_wvalid,
             a_wready => a_wready, a_bresp => a_bresp, a_bvalid => a_bvalid,
             a_bready => a_bready, a_job_index => a_job_index,
             a_jobs_issued => a_jobs_issued,
             a_x_we => a_x_we, a_x_waddr => a_x_waddr, a_x_wdata => a_x_wdata,
             a_x_gwe => a_x_gwe, a_x_gaddr => a_x_gaddr, a_x_gdata => a_x_gdata,
             a_x_gbe => a_x_gbe, a_x_exp => a_x_exp, err_xkeep_ref => err_xkeep_ref,
             a_y_we => a_y_we, a_y_addr => a_y_addr, a_y_data => a_y_data,
             a_y_mask => a_y_mask, a_y_exp => a_y_exp, a_job_done => a_job_done,
             a_job_err => a_job_err,
             p_job_issue => job_issue, p_job_issue_oh => job_issue_oh,
             p_job_opcode => job_opcode, p_job_src => job_src, p_job_dst => job_dst,
             p_job_dst_off => job_dst_off, p_job_n_rows => job_n_rows,
             p_job_n_cols => job_n_cols, p_job_flags => job_flags, p_job_epoch => job_epoch,
             p_u_ack => u_ack, p_el_rdata => el_rdata, p_x_rdata => x_rdata,
             p_el_we => el_we, p_el_wreg => el_wreg, p_el_waddr => el_waddr,
             p_el_wdata => el_wdata, p_w_we => w_we, p_cm_regd => w_regd,
             p_w_addr => w_addr, p_w_be => w_be, p_w_data => w_data,
             p_exp_rd_data => exp_rd, p_exp_rd_valid => '1', p_smp_empty => '1',
             p_tp_a_err => '0',
             p_ar_en => ar_en, p_ar_reg => ar_reg, p_ar_addr => ar_addr,
             p_aw_we => aw_we, p_aw_reg => aw_reg, p_aw_addr => aw_addr, p_aw_be => aw_be,
             p_aw_data => aw_data, p_a_exp_region => a_exp_region, p_a_exp_seg => a_exp_seg,
             p_smp_be_we => smp_be_we, p_smp_be_msk => smp_be_msk,
             p_smp_yexp_i => smp_yexp_i, p_smp_be_idx => smp_be_idx,
             p_smp_be_dat => smp_be_dat, p_smp_run => smp_run, p_f_lost_a => f_lost_a,
             p_u_ready => u_ready, p_u_done => u_done, p_u_err => u_err,
             p_u_start => u_start, p_ur_en => ur_en, p_ur_reg => ur_reg,
             p_ur_addr => ur_addr, p_uw_en => uw_en, p_uw_reg => uw_reg,
             p_uw_addr => uw_addr, p_uw_data => uw_data, p_u_done_epoch => u_done_epoch,
             p_u_y_exp => u_y_exp,
             mon_io_xgo => m_xgo, mon_io_xdone => m_xdone, mon_io_dgo => m_dgo,
             mon_io_ddone => m_ddone, mon_ad_start => m_adstart, mon_ad_ready => m_adready,
             mon_ad_done => m_addone, mon_ad_ack => m_adack, mon_jc_retire => m_jcret);

  eng : entity work.capath_eng
    generic map(CB_STYLE => "distributed", USE_XEXP_PORT => true, CHECK_JOB_INDEX => CHKIDX,
                A_TILED => true, A_CLK_SPLIT => true, A_X_WIDE => true, X_PIPE => 1,
                SHAPE_FAST => true, FAST_POP => false, DESC_PREFETCH => APREF)
    port map(core_clk => cclk, core_aresetn => rstn, hbm_aclk => aclk, hbm_aresetn => rstn,
             s_axi_awvalid => e_awvalid, s_axi_awready => e_awready, s_axi_awaddr => e_awaddr,
             s_axi_wvalid => e_wvalid, s_axi_wready => e_wready, s_axi_wdata => e_wdata,
             s_axi_wstrb => "1111", s_axi_bvalid => e_bvalid, s_axi_bready => e_bready,
             s_axi_bresp => e_bresp,
             s_axi_arvalid => h_arvalid, s_axi_arready => h_arready, s_axi_araddr => h_araddr,
             s_axi_rvalid => h_rvalid, s_axi_rready => h_rready, s_axi_rdata => h_rdata,
             d_job_done => a_job_done, d_job_err => a_job_err, job_index => a_job_index,
             d_x_we => a_x_we, d_x_waddr => a_x_waddr, d_x_wdata => a_x_wdata,
             d_x_gwe => a_x_gwe, d_x_gaddr => a_x_gaddr, d_x_gdata => a_x_gdata,
             d_x_gbe => a_x_gbe, d_x_exp => a_x_exp,
             d_y_we => a_y_we, d_y_addr => a_y_addr, d_y_data => a_y_data,
             d_y_mask => a_y_mask, d_y_exp => a_y_exp,
             m_arvalid => m_arvalid, m_arready => m_arready, m_araddr => m_araddr,
             m_arlen => m_arlen, m_rvalid => m_rvalid, m_rready => m_rready,
             m_rdata => m_rdata, m_rlast => m_rlast);

  -- 27 weight and scale ports on aclk_a; the descriptor port on clk_core (A_CLK_SPLIT)
  gw : for p in 0 to 26 generate
    hp : entity work.capath_hbm_port
      generic map(LAT => HBM_LAT)
      port map(clk => aclk, rstn => rstn, arvalid => m_arvalid(p), arready => m_arready(p),
               araddr => m_araddr(33*p+32 downto 33*p), arlen => m_arlen(4*p+3 downto 4*p),
               rvalid => m_rvalid(p), rready => m_rready(p),
               rdata => m_rdata(256*p+255 downto 256*p), rlast => m_rlast(p));
  end generate;
  hd : entity work.capath_hbm_port
    generic map(LAT => (HBM_LAT * 2 * ACLK_HALF_PS + 2 * CORE_HALF_PS - 1) / (2 * CORE_HALF_PS)
                       + D_EXTRA)
    port map(clk => cclk, rstn => rstn, arvalid => m_arvalid(27), arready => m_arready(27),
             araddr => m_araddr(33*27+32 downto 33*27), arlen => m_arlen(4*27+3 downto 4*27),
             rvalid => m_rvalid(27), rready => m_rready(27),
             rdata => m_rdata(256*27+255 downto 256*27), rlast => m_rlast(27));

  -- ---------------------------------------------------------------- engctl (modelled)
  -- Request: AW and W taken together from the adapter, held LITE_LAT cycles, then offered
  -- to the engine until it takes them.  Response: the engine's B, LITE_LAT cycles later.
  ctl : process(cclk) is
    variable st, cnt : integer := 0;
    variable bst, bcnt : integer := 0;
  begin
    if rising_edge(cclk) then
      a_awready <= '0'; a_wready <= '0';
      if rst = '1' then
        st := 0; bst := 0; e_awvalid <= '0'; e_wvalid <= '0'; a_bvalid <= '0';
        e_bready <= '0';
      else
        case st is
          when 0 =>
            if a_awvalid = '1' and a_wvalid = '1' and a_awready = '0' then
              a_awready <= '1'; a_wready <= '1';
              e_awaddr <= a_awaddr; e_wdata <= a_wdata;
              cnt := 1; st := 1;
            end if;
          when 1 =>
            if cnt >= LITE_LAT then
              e_awvalid <= '1'; e_wvalid <= '1'; st := 2;
            else
              cnt := cnt + 1;
            end if;
          when others =>
            if e_awready = '1' and e_wready = '1' then
              e_awvalid <= '0'; e_wvalid <= '0'; st := 0;
            end if;
        end case;
        e_bready <= '1';
        case bst is
          when 0 =>
            if e_bvalid = '1' and e_bready = '1' then bcnt := 1; bst := 1; end if;
          when 1 =>
            if bcnt >= LITE_LAT then a_bvalid <= '1'; bst := 2; else bcnt := bcnt + 1; end if;
          when others =>
            if a_bvalid = '1' and a_bready = '1' then a_bvalid <= '0'; bst := 0; end if;
        end case;
      end if;
    end if;
  end process;

  -- ---------------------------------------------------------------- region file
  el_ren  <= ur_en;
  el_reg  <= ur_reg mod NREG when ur_en = '1' else 0;
  el_addr <= ur_addr mod RMAX when ur_en = '1' else 0;
  el_we    <= uw_en;
  el_wreg  <= uw_reg mod NREG;
  el_waddr <= uw_addr mod RMAX;
  el_wdata <= uw_data;
  w_we   <= '1' when pg_we = '1' else aw_we;
  w_regd <= pg_reg when pg_we = '1' else aw_reg;
  w_addr <= pg_addr when pg_we = '1' else aw_addr;
  w_be   <= pg_be when pg_we = '1' else aw_be;
  w_data <= pg_data when pg_we = '1' else aw_data;
  r_en <= ar_en; r_rega <= ar_reg; r_addr <= ar_addr;

  rm : entity work.region_mem
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, SZ => SZ, HOST_WINDOW => true)
    port map(clk => cclk,
             el_ren => el_ren, el_reg => el_reg, el_addr => el_addr, el_rdata => el_rdata,
             el_we => el_we, el_wreg => el_wreg, el_waddr => el_waddr, el_wdata => el_wdata,
             r_en => r_en, r_rega => r_rega, r_regb => (others => '0'), r_addr => r_addr,
             x_rdata => x_rdata, e_rdata => e_rdata,
             w_we => w_we, w_regd => w_regd, w_addr => w_addr, w_be => w_be, w_data => w_data,
             hr_reg => hr_reg, hr_addr => hr_addr, hr_data => hr_data);

  exp_rd <= to_signed(rexp(to_integer(a_exp_region)), EXP_W);

  -- ---------------------------------------------------------------- load
  ld : process is
    file f : text;
    variable st : file_open_status;
    variable l : line;
    variable tag : string(1 to 1);
    variable c : character;
    variable i, k, a, n, nmem, span, wbase, ybase, aj : integer;
    variable d : std_logic_vector(255 downto 0);
    variable s : step_t;
  begin
    file_open(st, f, VEC, read_mode);
    assert st = open_ok report "CAPATH: cannot open " & VEC severity failure;
    readline(f, l); read(l, tag); assert tag = "H" report "CAPATH: no HDR" severity failure;
    read(l, c); read(l, c); read(l, c); -- "DR "
    read(l, nstep); read(l, naj); read(l, nmem); read(l, span); read(l, a);
    read(l, kon); read(l, koff); read(l, ntap); read(l, is_rogue);
    assert a = ARENA report "CAPATH: arena base differs" severity failure;
    hbm.init(nmem);
    for m in 0 to nmem - 1 loop
      readline(f, l); read(l, tag); assert tag = "M" severity failure;
      read(l, a); hread(l, d);
      hbm.put(m, a, d);
    end loop;
    wbase := 0; ybase := 0; i := 0;
    while not endfile(f) loop
      readline(f, l);
      read(l, tag);
      if tag = "S" then
        if i > 0 then prog(i - 1) := s; end if;
        s := (others => 0);
        read(l, s.idx); read(l, s.op); read(l, s.src); read(l, s.dst); read(l, s.off);
        read(l, s.rows); read(l, s.cols); read(l, s.foff); read(l, s.fon); read(l, s.aj);
        read(l, s.rogue);
        s.wn := 0; s.yrows := 0;
        i := i + 1;
      elsif tag = "W" then
        read(l, s.woff); read(l, n); read(l, s.wexp);
        s.wn := n; s.wbase := wbase;
        for e in 0 to n - 1 loop read(l, k); wv(wbase + e) := k; end loop;
        wbase := wbase + n;
      elsif tag = "Y" then
        read(l, n); read(l, s.yexp); read(l, k); read(l, s.ymode);
        s.yrows := n; s.ybase := ybase;
        for e in 0 to n - 1 loop read(l, k); yv(ybase + e) := k; end loop;
        ybase := ybase + n;
      end if;
    end loop;
    prog(i - 1) := s;
    assert i = nstep report "CAPATH: step count" severity failure;
    for k in 0 to nstep - 1 loop
      exit when STEPS > 0 and k >= STEPS;
      if prog(k).op = OP_A_JOB then
        naj_run := naj_run + 1;
        if (prog(k).fon / FLG_X_KEEP) mod 2 = 1 then kon_run := kon_run + 1; end if;
        if (prog(k).foff / FLG_X_KEEP) mod 2 = 1 then koff_run := koff_run + 1; end if;
      end if;
    end loop;
    file_close(f);
    report "CAPATH_LOAD steps " & integer'image(nstep) & " A_jobs " & integer'image(naj)
         & " beats " & integer'image(nmem) & " taps " & integer'image(ntap)
         & " keeps_on " & integer'image(kon) & " keeps_off " & integer'image(koff)
         & " rogue " & integer'image(is_rogue);
    loaded <= true;
    wait;
  end process;

  -- ---------------------------------------------------------------- D, and the producers
  drv : process is
    variable s : step_t;
    variable fl, ng, el, v, k0 : integer;
    variable d : std_logic_vector(LANES*MANT_W-1 downto 0);
    variable be : std_logic_vector(LANES-1 downto 0);
    variable first_a : boolean := true;
    procedure tick is begin wait until rising_edge(cclk); end procedure;
    procedure report_job(aj, k : integer) is
      variable p : step_t;
      variable l : line;
    begin
      p := prog(k);
      write(l, string'("CAPATH_T aj ") & integer'image(aj) & " step " & integer'image(p.idx)
             & " rows " & integer'image(p.rows) & " cols " & integer'image(p.cols)
             & " flag_keep " & integer'image(boolean'pos(fl_keep(p)))
             & " cyc " & integer'image(cycles_q));
      write(l, string'(" iss 0.00 xdone ") & cc(ev(T_XDONE), ev(T_ISS), CORE_HALF_PS)
             & " xr0 " & cc(ev(T_XR0), ev(T_ISS), CORE_HALF_PS)
             & " xrl " & cc(ev(T_XRL), ev(T_ISS), CORE_HALF_PS)
             & " aw1 " & cc(ev(T_AW1), ev(T_ISS), CORE_HALF_PS)
             & " b1 " & cc(ev(T_B1), ev(T_ISS), CORE_HALF_PS)
             & " aw2 " & cc(ev(T_AW2), ev(T_ISS), CORE_HALF_PS)
             & " b2 " & cc(ev(T_B2), ev(T_ISS), CORE_HALF_PS)
             & " aw3 " & cc(ev(T_AW3), ev(T_ISS), CORE_HALF_PS)
             & " go " & cc(ev(T_GO), ev(T_ISS), CORE_HALF_PS)
             & " b3 " & cc(ev(T_B3), ev(T_ISS), CORE_HALF_PS)
             & " dar " & cc(ev(T_DAR), ev(T_ISS), CORE_HALF_PS)
             & " dr0 " & cc(ev(T_DR0), ev(T_ISS), CORE_HALF_PS)
             & " drl " & cc(ev(T_DRL), ev(T_ISS), CORE_HALF_PS)
             & " war " & cc(ev(T_WAR), ev(T_ISS), CORE_HALF_PS)
             & " wr0 " & cc(ev(T_WR0), ev(T_ISS), CORE_HALF_PS)
             & " wrl " & cc(ev(T_WRL), ev(T_ISS), CORE_HALF_PS)
             & " y0 " & cc(ev(T_Y0), ev(T_ISS), CORE_HALF_PS)
             & " yl " & cc(ev(T_YL), ev(T_ISS), CORE_HALF_PS)
             & " jd " & cc(ev(T_JD), ev(T_ISS), CORE_HALF_PS)
             & " add " & cc(ev(T_ADD), ev(T_ISS), CORE_HALF_PS)
             & " dgo " & cc(ev(T_DGO), ev(T_ISS), CORE_HALF_PS)
             & " dw0 " & cc(ev(T_DW0), ev(T_ISS), CORE_HALF_PS)
             & " dwl " & cc(ev(T_DWL), ev(T_ISS), CORE_HALF_PS)
             & " ddn " & cc(ev(T_DDN), ev(T_ISS), CORE_HALF_PS)
             & " udn " & cc(ev(T_UDN), ev(T_ISS), CORE_HALF_PS)
             & " nxt " & cc(ev(T_NXT), ev(T_ISS), CORE_HALF_PS));
      writeline(output, l);
    end procedure;
    variable last_aj, last_k : integer := -1;
    variable pre : integer := 0;
  begin
    rst <= '1';
    for i in 1 to 20 loop tick; end loop;
    rst <= '0';
    if not loaded then wait until loaded; end if;
    for i in 1 to 10 loop tick; end loop;
    for tok in 1 to TOKENS loop
    go <= '1'; tick; go <= '0';
    for i in 1 to 4 loop tick; end loop;
    pre := 0;
    for k in 0 to nstep - 1 loop
      s := prog(k);
      if STEPS > 0 and k >= STEPS then
        -- a cut program: close it with an END_TOKEN issue so the last A job is reported
        s.op := OP_END_TOKEN; s.src := 255; s.dst := 255; s.foff := 0; s.fon := 0;
      end if;
      if PROG_TAP then fl := s.fon; else fl := s.foff; end if;
      for i in 1 to pre loop tick; end loop;
      job_opcode  <= to_unsigned(s.op, 4);
      job_src     <= to_unsigned(s.src mod 256, 8);
      job_dst     <= to_unsigned(s.dst mod 256, 8);
      job_dst_off <= to_unsigned(s.off, 32);
      job_n_rows  <= to_unsigned(s.rows, 32);
      job_n_cols  <= to_unsigned(s.cols, 32);
      job_flags   <= std_logic_vector(to_unsigned(fl, 8));
      job_epoch   <= to_unsigned(k mod 16, 4);
      job_issue   <= '1';
      if s.op = OP_A_JOB then job_issue_oh(U_A) <= '1'; end if;
      tick;                                   -- the edge the DUT samples the issue
      job_issue <= '0'; job_issue_oh <= (others => '0');
      if last_aj >= 0 then
        ev(T_NXT) := now;
        if TIMING then report_job(last_aj, last_k); end if;
        last_aj := -1;
      end if;
      if s.op = OP_END_TOKEN then
        exit;
      elsif s.op = OP_A_JOB then
        for e in 0 to NEV - 1 loop ev(e) := 0 ps; end loop;
        ev(T_ISS) := now;
        cycles_q := -1;
        cur_aj <= s.aj; cur_step <= k; in_a <= true;
        loop
          tick;
          exit when u_done = '1';
        end loop;
        u_ack(U_A) <= '1';
        if s.dst < NREG then rexp(s.dst) <= to_integer(signed(u_y_exp)); end if;
        tick;
        u_ack(U_A) <= '0';
        in_a <= false;
        last_aj := s.aj; last_k := k;
        pre := D_GAP - 2;           -- done seen D_GAP edges before the next issue is sampled
      else
        -- a producer: its destination's elements woff .. woff+wn-1, one group a cycle
        rexp(s.dst) <= s.wexp;
        for i in 1 to P_LAT - 1 loop tick; end loop;
        ng := (s.wn + LANES - 1) / LANES;
        for g in 0 to ng - 1 loop
          d := (others => '0'); be := (others => '0');
          for ln in 0 to LANES - 1 loop
            el := g * LANES + ln;
            if el < s.wn then
              v := wv(s.wbase + el);
              if s.idx = BAD_STEP and s.woff + el = BAD_ELEM then v := v + 1; end if;
              d((ln + 1) * MANT_W - 1 downto ln * MANT_W) := std_logic_vector(to_signed(v, MANT_W));
              be(ln) := '1';
            end if;
          end loop;
          pg_we <= '1'; pg_reg <= to_unsigned(s.dst, 8);
          pg_addr <= to_unsigned(s.woff / LANES + g, GA_W); pg_be <= be; pg_data <= d;
          tick;
        end loop;
        pg_we <= '0';
        tick;
        pre := D_GAP - 1;
      end if;
    end loop;
    for i in 1 to 20 loop tick; end loop;
    end loop;   -- tok
    for i in 1 to 30 loop tick; end loop;
    ended <= true;
    wait;
  end process;

  -- ---------------------------------------------------------------- core-domain monitor
  -- Every event is the EDGE at which the handshake or level is sampled.
  monc : process(cclk) is
    variable naw, nb, ngo, nrd : integer := 0;
    variable s : step_t;
    variable el, r, lane : integer;
    variable got : integer;
    variable prev_done, prev_jd, prev_add, prev_xd, prev_dd : std_logic := '0';
    variable seen_err : boolean := false;
    procedure first(k : natural) is begin if ev(k) = 0 ps then ev(k) := now; end if; end procedure;
    procedure chk_el(reg, e : integer; val : integer) is
    begin
      if cur_aj < 0 then
        fail("y write outside an A job: region " & integer'image(reg) & " element " & integer'image(e));
        return;
      end if;
      s := prog(cur_step);
      if reg /= s.dst then
        fail("y job " & integer'image(s.aj) & " wrote region " & integer'image(reg)
             & ", its destination is " & integer'image(s.dst));
      elsif e < s.off or e >= s.off + s.rows then
        fail("y job " & integer'image(s.aj) & " wrote element " & integer'image(e)
             & " outside " & integer'image(s.off) & " .. " & integer'image(s.off + s.rows - 1));
      else
        r := e - s.off;
        n_ychk := n_ychk + 1;
        ywr(r) := ywr(r) + 1;
        if val /= yv(s.ybase + r) then
          fail("y job " & integer'image(s.aj) & " step " & integer'image(s.idx) & " row "
               & integer'image(r) & " got " & integer'image(val) & " want "
               & integer'image(yv(s.ybase + r)));
        end if;
      end if;
    end procedure;
  begin
    if rising_edge(cclk) then
      if u_err = '1' or a_job_err = '1' or f_lost_a = '1' then
        if not seen_err then
          fail("error raised: u_err " & std_logic'image(u_err) & " a_job_err "
               & std_logic'image(a_job_err) & " f_lost_a " & std_logic'image(f_lost_a));
        end if;
        seen_err := true;
      end if;
      if not in_a then
        naw := 0; nb := 0; ngo := 0; nrd := 0;
        prev_done := '0'; prev_add := '0'; prev_xd := '0'; prev_dd := '0';
      else
        if m_xdone = '1' and prev_xd = '0' then first(T_XDONE); end if;
        prev_xd := m_xdone;
        if ar_en = '1' or ur_en = '1' then
          first(T_XR0); ev(T_XRL) := now; nrd := nrd + 1;
        end if;
        if a_awvalid = '1' and a_awready = '1' then
          naw := naw + 1;
          if naw = 1 then ev(T_AW1) := now; elsif naw = 2 then ev(T_AW2) := now;
          elsif naw = 3 then ev(T_AW3) := now; end if;
        end if;
        if a_bvalid = '1' and a_bready = '1' then
          nb := nb + 1;
          if nb = 1 then ev(T_B1) := now; elsif nb = 2 then ev(T_B2) := now;
          elsif nb = 3 then ev(T_B3) := now; end if;
        end if;
        -- the GO write (CTRL, 0x08) as the engine takes it: the third write without lever 2,
        -- the only one on a job whose pointer write lever 2 skipped
        if e_awvalid = '1' and e_awready = '1' then
          ngo := ngo + 1;
          if e_awaddr(7 downto 2) = "000010" then ev(T_GO) := now; end if;
        end if;
        if m_arvalid(27) = '1' and m_arready(27) = '1' then first(T_DAR); end if;
        if m_rvalid(27) = '1' and m_rready(27) = '1' then first(T_DR0); ev(T_DRL) := now; end if;
        if a_y_we = '1' then first(T_Y0); ev(T_YL) := now; end if;
        -- job_done is a level from the previous job until this job's GO clears it
        if a_job_done = '1' and prev_jd = '0' and ev(T_GO) /= 0 ps then first(T_JD); end if;
        prev_jd := a_job_done;
        if m_addone = '1' and prev_add = '0' then first(T_ADD); end if;
        prev_add := m_addone;
        if m_dgo = '1' then first(T_DGO); end if;
        if aw_we = '1' or uw_en = '1' then first(T_DW0); ev(T_DWL) := now; end if;
        if m_ddone = '1' and prev_dd = '0' then first(T_DDN); end if;
        prev_dd := m_ddone;
        -- the y oracle, on the region file's write ports
        if aw_we = '1' then
          for ln in 0 to LANES - 1 loop
            if aw_be(ln) = '1' then
              chk_el(to_integer(aw_reg), to_integer(aw_addr) * LANES + ln,
                     to_integer(signed(aw_data((ln + 1) * MANT_W - 1 downto ln * MANT_W))));
            end if;
          end loop;
        end if;
        if uw_en = '1' then
          chk_el(uw_reg, uw_addr, to_integer(uw_data));
        end if;
        -- the sampler beats of a FLG_TO_SMP job: raw s32 rows
        if smp_be_we = '1' then
          s := prog(cur_step);
          for ln in 0 to 47 loop
            if smp_be_msk(ln) = '1' then
              r := to_integer(smp_be_idx) + ln;
              got := to_integer(signed(smp_be_dat(ln * 32 + 31 downto ln * 32)));
              if r >= s.rows then
                fail("smp job " & integer'image(s.aj) & " row " & integer'image(r) & " past n_rows");
              else
                ywr(r) := ywr(r) + 1; n_ychk := n_ychk + 1;
                if got /= yv(s.ybase + r) then
                  fail("smp job " & integer'image(s.aj) & " row " & integer'image(r) & " got "
                       & integer'image(got) & " want " & integer'image(yv(s.ybase + r)));
                end if;
              end if;
            end if;
          end loop;
        end if;
        if u_done = '1' and prev_done = '0' then
          first(T_UDN);
          s := prog(cur_step);
          for rr in 0 to s.rows - 1 loop
            if ywr(rr) = 0 then
              fail("y_miss job " & integer'image(s.aj) & " row " & integer'image(rr) & " never written");
            end if;
            ywr(rr) := 0;
          end loop;
          if s.ymode = 0 and to_integer(signed(u_y_exp)) /= s.yexp then
            fail("y_exp job " & integer'image(s.aj) & " got " & integer'image(to_integer(signed(u_y_exp)))
                 & " want " & integer'image(s.yexp));
          end if;
          if nrd = 0 then n_skip := n_skip + 1; end if;
          if nrd = 0 and not fl_keep(s) then
            fail("job " & integer'image(s.aj) & " read no x but the program did not flag a keep");
          end if;
          n_done := n_done + 1;
        end if;
        prev_done := u_done;
      end if;
    end if;
  end process;

  -- ---------------------------------------------------------------- aclk-domain monitor
  mona : process(aclk) is
  begin
    if rising_edge(aclk) and in_a then
      for p in 0 to 26 loop
        if m_arvalid(p) = '1' and m_arready(p) = '1' and ev(T_WAR) = 0 ps then
          ev(T_WAR) := now;
        end if;
        if m_rvalid(p) = '1' and m_rready(p) = '1' then
          if ev(T_WR0) = 0 ps then ev(T_WR0) := now; end if;
          ev(T_WRL) := now;
        end if;
      end loop;
    end if;
  end process;

  -- ---------------------------------------------------------------- CYCLES (0x34) per job
  -- The window the silicon census subtracts (breakdown_n1a analyze_sweep.py a_win = engine
  -- 0x12034).  Read on the engine's AR/R channel, which the adapter never uses.
  host : process is
  begin
    h_arvalid <= '0'; h_rready <= '1';
    loop
      wait until rising_edge(cclk) and in_a and ev(T_JD) /= 0 ps;
      h_araddr <= x"034"; h_arvalid <= '1';
      -- the engine raises arready and rvalid on the same edge, each for one cycle
      loop wait until rising_edge(cclk); exit when h_arready = '1'; end loop;
      h_arvalid <= '0';
      while h_rvalid /= '1' loop wait until rising_edge(cclk); end loop;
      cycles_q := to_integer(unsigned(h_rdata));
      wait until rising_edge(cclk) and not in_a;
    end loop;
  end process;

  -- ---------------------------------------------------------------- the verdict
  verdict : process is
    variable xw, sw : integer;
    variable l : line;
  begin
    wait until ended;
    if EXP_XREF >= 0 then xw := EXP_XREF;
    elsif is_rogue = 1 or (PROG_TAP and not XTAP) then xw := 1;
    else xw := 0; end if;
    if EXP_SKIP /= -1 then sw := EXP_SKIP;
    elsif is_rogue = 1 and PROG_TAP and XTAP then sw := kon_run - 1;
    elsif PROG_TAP and XTAP then sw := kon_run;
    elsif not PROG_TAP then sw := koff_run;
    else sw := -2; end if;
    if sw >= 0 then sw := sw * TOKENS; end if;
    if n_done /= naj_run * TOKENS then
      fail("jobs: " & integer'image(n_done) & " of " & integer'image(naj_run * TOKENS)
           & " A jobs completed");
    end if;
    if (err_xkeep_ref = '1') /= (xw = 1) then
      fail("err_xkeep_ref " & std_logic'image(err_xkeep_ref) & ", want " & integer'image(xw));
    end if;
    if sw >= 0 and n_skip /= sw then
      fail("skips " & integer'image(n_skip) & " A jobs read no x, want " & integer'image(sw));
    end if;
    if n_ychk = 0 then fail("no y element was checked"); end if;
    write(l, string'("CAPATH_RESULT "));
    if nfail = 0 then write(l, string'("PASS")); else write(l, string'("FAIL")); end if;
    write(l, string'(" xtap ") & boolean'image(XTAP) & " prog_tap " & boolean'image(PROG_TAP)
           & " rogue " & integer'image(is_rogue) & " jobs " & integer'image(n_done)
           & " y_checked " & integer'image(n_ychk) & " skips " & integer'image(n_skip)
           & " err_xkeep_ref " & std_logic'image(err_xkeep_ref) & " fails " & integer'image(nfail)
           & " hbm_lat " & integer'image(HBM_LAT) & " lite_lat " & integer'image(LITE_LAT)
           & " d_extra " & integer'image(D_EXTRA) & " apref " & boolean'image(APREF)
           & " chkidx " & boolean'image(CHKIDX) & " tokens " & integer'image(TOKENS)
           & " end " & time'image(now));
    writeline(output, l);
    fin <= true;
    wait;
  end process;
end architecture;
