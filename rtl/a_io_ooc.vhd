-- rtl/a_io_ooc.vhd -- the out-of-context timing top for rtl/a_io.vhd (plan
-- docs/superpowers/plans/2026-11-17-a-job-overhead.md Task 9, spec section 6 T1).
-- NOT instantiated by any design.  a_io with the card's region file (rtl/region_mem.vhd,
-- 27B region sizes, HOST_WINDOW false as on the card) and A's activation memory
-- (rtl/act_mem_dp.vhd, GL 8) wired as ga_desc wires them, so the rating flow
-- (tools/rate/rate.py) times region file -> a_io -> activation memory and ybw -> region
-- file.  Only scalar generics: the rating flow passes generics as strings and cannot pass
-- region_mem's integer_vector SZ, so it is computed here from the model package.
-- The X_PIPE stages stand for the engine-boundary registers (hw/fk33/gen_fk33_engine.py).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;

entity a_io_ooc is
  generic(
    A_DRAIN_WIDE : boolean := true;
    A_X_KEEP     : boolean := true;
    A_X_WIDE     : boolean := true;
    X_PIPE       : natural := 1
  );
  port(
    clk, rst  : in  std_logic;
    tok_go    : in  std_logic;
    j_src, j_dst : in natural range 0 to 255;
    j_off, j_rows, j_cols : in natural range 0 to 65535;
    j_xkeep, j_ynarrow, j_xnarrow : in std_logic;
    x_go, d_go : in std_logic;
    x_done, d_done : out std_logic;
    yw_we     : in  std_logic;
    yw_word   : in  natural range 0 to 362;
    yw_data   : in  std_logic_vector(48*16-1 downto 0);
    f_xkeep_ref : out std_logic;
    fault_clr : in  std_logic;
    -- A's side of the activation memory (the tiles' read port)
    rbaddr    : in  std_logic_vector(9 downto 0);
    rdata     : out std_logic_vector(32*16-1 downto 0)
  );
end entity;

architecture rtl of a_io_ooc is
  constant SH     : shape_t        := mk_shape(QWEN38_27B, 1);
  constant SZ     : integer_vector := region_sizes(SH);
  constant NREG   : positive := SZ'length;
  constant RMAX   : positive := region_max(SH);
  constant LANES  : positive := 8;
  constant MANT_W : positive := 16;
  constant GA_W   : positive := 12;
  -- yw_word's fixed range above is the 27B y buffer: (RMAX + 47) / 48 - 1
  constant CHK_YW : natural := 0 - abs ((RMAX + 47) / 48 - 1 - 362);

  signal er_en, ew_en, gr_en, gw_we, xw_we, xg_we : std_logic;
  signal er_reg, er_addr, ew_reg, ew_addr : natural;
  signal el_rdata, ew_data, hr_data : signed(MANT_W-1 downto 0);
  signal gr_reg, gw_reg : unsigned(7 downto 0);
  signal gr_addr, gw_addr : unsigned(GA_W-1 downto 0);
  signal gw_be, xg_be : std_logic_vector(LANES-1 downto 0);
  signal gw_data, xg_data, x_rdata, e_rdata : std_logic_vector(LANES*MANT_W-1 downto 0);
  signal xw_addr, xw_data, xg_addr : std_logic_vector(15 downto 0);
  signal el_reg, el_wreg : natural range 0 to NREG-1;
  signal el_addr, el_waddr : natural range 0 to RMAX-1;

  type gp_t is record
    we : std_logic; a : std_logic_vector(15 downto 0);
    d : std_logic_vector(LANES*MANT_W-1 downto 0); be : std_logic_vector(LANES-1 downto 0);
  end record;
  type gpa_t is array (0 to X_PIPE) of gp_t;
  signal gp : gpa_t := (others => ('0', (others => '0'), (others => '0'), (others => '0')));
begin
  u : entity work.a_io
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, ROWS_IF => 48, MAXROWS => RMAX, MAXCOLS => RMAX,
                A_DRAIN_WIDE => A_DRAIN_WIDE, A_X_KEEP => A_X_KEEP, A_X_WIDE => A_X_WIDE,
                X_PIPE => X_PIPE)
    port map(clk => clk, rst => rst, tok_go => tok_go,
             j_src => j_src, j_dst => j_dst, j_off => j_off, j_rows => j_rows,
             j_cols => j_cols, j_xkeep => j_xkeep, j_ynarrow => j_ynarrow,
             j_xnarrow => j_xnarrow,
             x_go => x_go, x_done => x_done, d_go => d_go, d_done => d_done,
             yw_we => yw_we, yw_word => yw_word, yw_data => yw_data,
             er_en => er_en, er_reg => er_reg, er_addr => er_addr, el_rdata => el_rdata,
             ew_en => ew_en, ew_reg => ew_reg, ew_addr => ew_addr, ew_data => ew_data,
             gr_en => gr_en, gr_reg => gr_reg, gr_addr => gr_addr, x_rdata => x_rdata,
             gw_we => gw_we, gw_reg => gw_reg, gw_addr => gw_addr, gw_be => gw_be,
             gw_data => gw_data,
             t_el_we => ew_en, t_el_wreg => el_wreg, t_g_we => gw_we, t_g_wreg => gw_reg,
             xw_we => xw_we, xw_addr => xw_addr, xw_data => xw_data,
             xg_we => xg_we, xg_addr => xg_addr, xg_data => xg_data, xg_be => xg_be,
             f_xkeep_ref => f_xkeep_ref, fault_clr => fault_clr);

  el_reg   <= er_reg mod NREG;
  el_addr  <= er_addr mod RMAX;
  el_wreg  <= ew_reg mod NREG;
  el_waddr <= ew_addr mod RMAX;

  rm : entity work.region_mem
    generic map(NREGION => NREG, REGMAX => RMAX, LANES => LANES, MANT_W => MANT_W,
                GA_W => GA_W, SZ => SZ, HOST_WINDOW => false)
    port map(clk => clk,
             el_ren => er_en, el_reg => el_reg, el_addr => el_addr, el_rdata => el_rdata,
             el_we => ew_en, el_wreg => el_wreg, el_waddr => el_waddr, el_wdata => ew_data,
             r_en => gr_en, r_rega => gr_reg, r_regb => (others => '0'), r_addr => gr_addr,
             x_rdata => x_rdata, e_rdata => e_rdata,
             w_we => gw_we, w_regd => gw_reg, w_addr => gw_addr, w_be => gw_be,
             w_data => gw_data,
             hr_reg => 0, hr_addr => 0, hr_data => hr_data);

  gp(0) <= (xg_we, xg_addr, xg_data, xg_be);
  gpipe : for i in 1 to X_PIPE generate
    process(clk) begin
      if rising_edge(clk) then gp(i) <= gp(i-1); end if;
    end process;
  end generate;

  am : entity work.act_mem_dp
    generic map(ELEMS => RMAX, BLK => 32, W => 16, GL => LANES)
    port map(wclk => clk, we => xw_we, waddr => xw_addr(14 downto 0), wdata => xw_data,
             gwe => gp(X_PIPE).we, gaddr => gp(X_PIPE).a, gdata => gp(X_PIPE).d,
             gbe => gp(X_PIPE).be,
             rclk => clk, rbaddr => rbaddr, rdata => rdata);
end architecture;
