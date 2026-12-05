-- rtl/jc_sysmon_win.vhd -- fabric SYSMON readout for the Jungle Cat card (2026-12-03, Oren:
-- "include die temperatures in tests, during runs"). Two parts in one entity:
--
-- 1. An AXI-Lite splitter in front of the token loop's control slave (s_ctl, BD base 0x20000).
--    Page PAGE (s_*addr(15:8) = 0xF0: loop offsets 0xF000..0xF0FF, host offsets
--    0x2F000..0x2F0FF) is served HERE; every other transaction is passed to m_* unchanged.
--    One transaction per channel at a time; the route is latched when AWVALID / ARVALID is
--    first seen, so no address decode sits on a READY path. tok_loop_regs answers 0 for every
--    offset it does not decode, so on a bitstream WITHOUT this block the ID word reads 0 and
--    the host falls back (tools/jc/jc_temps.py FABRIC_*).
-- 2. One DRP read loop per SLR on the SYSMONE4 DRP (rtl/jc_tok_top.vhd wires it to
--    jc_sysmon_prim: hw/jc/sysmon/rtl/ in a build, sim/jc_sysmon_prim_model.vhd in GHDL).
--    After POR_WAIT cycles it reads, in turn, 0x00 temperature, 0x01 VCCINT, 0x02 VCCAUX,
--    0x06 VCCBRAM and the SYSMON's own max/min registers 0x20..0x23 / 0x24..0x27 (since
--    configuration: an independent check of this block's MAX/MIN, Fable review 2026-12-03):
--    DEN for one cycle, but only while the SYSMON's JTAGBUSY and JTAGLOCKED are low (a JTAG
--    DRP access has priority; a request is deferred, and counted, while one runs), then wait
--    for DRDY (TMO cycles; a timeout is counted and the loop then waits up to DRAIN cycles
--    for the late DRDY, discarding it, so a late answer is never filed under the next
--    channel), then GAP cycles, next channel.
--
-- REGISTER MAP (byte offsets inside the page; host offset = 0x2F000 + this):
--   0x00 ID       0x534D4F4E ("SMON")
--   0x04 VERSION  1
--   0x08 CAPS     [3:0] NSLR, [7:4] channels (4), [15:8] ADC clock divider, [23:16] CLK_MHZ
--   0x0C CTRL     write 0x434C52xx ("CLR" key in [31:8]) with bit 0 set = CLEAR (MAX, MIN
--                 and the sticky flags); any other value is ignored (a stray write of 1 is
--                 not a CLEAR). Reads 0. The SYSMON's own max/min are never cleared here.
--   0x10 FLAGS    bit s: OT live; 4+s: ALM[0] (temperature upper alarm) live;
--                 8+s: OT sticky; 12+s: ALM[0] sticky; 16+s: SLR s past its POR wait;
--                 20+s: JTAGBUSY or JTAGLOCKED live; 24+s: the same, sticky
--   0x14+4s HB    SLR s: completed DRP reads (wraps)
--   0x20+4s TMO   SLR s: DRP reads that timed out (wraps)
--   0x30+4s JDEF  SLR s: DRP reads deferred for a JTAG access (wraps)
--   0x40+0x40*s + 4c         CUR    channel c of SLR s (c: 0 temp, 1 VCCINT, 2 VCCAUX, 3 VCCBRAM)
--   0x40+0x40*s + 0x10 + 4c  MAX    since reset or CLEAR (this block's)
--   0x40+0x40*s + 0x20 + 4c  MIN    since reset or CLEAR (this block's)
--   0x40+0x40*s + 0x30 + 4c  HWMAX  the SYSMON's max register 0x20+c (since configuration)
--   0xC0+0x10*s + 4c         HWMIN  the SYSMON's min register 0x24+c (since configuration)
--   each value word: [15:0] the DRP code, [31] valid; the whole word is 0 until the first
--   reading since reset (or since CLEAR, for MAX/MIN): a stale code is never shown. Codes are UG580's: T = code*509.3140064/65536 -
--   280.23087870 C, supplies code*3/65536 V. Nothing here acts on any value.
-- vcc_code / vcc_new (2026-12-03, the idle-power controller's VCCINT interlock, rtl/jc_pwr_ctl.vhd):
-- every VCCINT reading (channel 1) as it is filed, with a one-cycle strobe per SLR. Outputs only.
-- Everything else in the page reads 0 and ignores writes.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity jc_sysmon_win is
  generic(NSLR     : positive := 2;          -- 1..2 (the map has room for two)
          CLK_MHZ  : positive := 200;        -- reported in CAPS only
          ADC_DIV  : natural  := 50;         -- reported in CAPS only (jc_sysmon_prim's INIT_42)
          POR_WAIT : positive := 1048576;    -- cycles before the first read (5.2 ms at 200 MHz)
          GAP      : positive := 1024;
          TMO      : positive := 65535;
          DRAIN    : positive := 1048576;
          PAGE     : natural  := 16#F0#);
  port(
    clk, rst  : in  std_logic;
    s_awaddr  : in  std_logic_vector(15 downto 0);
    s_awvalid : in  std_logic;
    s_awready : out std_logic;
    s_wdata   : in  std_logic_vector(31 downto 0);
    s_wstrb   : in  std_logic_vector(3 downto 0);
    s_wvalid  : in  std_logic;
    s_wready  : out std_logic;
    s_bresp   : out std_logic_vector(1 downto 0);
    s_bvalid  : out std_logic;
    s_bready  : in  std_logic;
    s_araddr  : in  std_logic_vector(15 downto 0);
    s_arvalid : in  std_logic;
    s_arready : out std_logic;
    s_rdata   : out std_logic_vector(31 downto 0);
    s_rresp   : out std_logic_vector(1 downto 0);
    s_rvalid  : out std_logic;
    s_rready  : in  std_logic;
    m_awaddr  : out std_logic_vector(15 downto 0);
    m_awvalid : out std_logic;
    m_awready : in  std_logic;
    m_wdata   : out std_logic_vector(31 downto 0);
    m_wstrb   : out std_logic_vector(3 downto 0);
    m_wvalid  : out std_logic;
    m_wready  : in  std_logic;
    m_bresp   : in  std_logic_vector(1 downto 0);
    m_bvalid  : in  std_logic;
    m_bready  : out std_logic;
    m_araddr  : out std_logic_vector(15 downto 0);
    m_arvalid : out std_logic;
    m_arready : in  std_logic;
    m_rdata   : in  std_logic_vector(31 downto 0);
    m_rresp   : in  std_logic_vector(1 downto 0);
    m_rvalid  : in  std_logic;
    m_rready  : out std_logic;
    drp_daddr : out std_logic_vector(8*NSLR-1 downto 0);
    drp_den   : out std_logic_vector(NSLR-1 downto 0);
    drp_drdy  : in  std_logic_vector(NSLR-1 downto 0);
    drp_do    : in  std_logic_vector(16*NSLR-1 downto 0);
    sm_ot     : in  std_logic_vector(NSLR-1 downto 0);     -- asynchronous to clk: synchronised here
    sm_alm0   : in  std_logic_vector(NSLR-1 downto 0);
    sm_jtag   : in  std_logic_vector(NSLR-1 downto 0);     -- JTAGBUSY or JTAGLOCKED, on clk (DCLK)
    vcc_code  : out std_logic_vector(16*NSLR-1 downto 0);  -- the latest VCCINT code per SLR
    vcc_new   : out std_logic_vector(NSLR-1 downto 0));    -- one-cycle strobe: vcc_code(s) is new
end entity;

architecture rtl of jc_sysmon_win is
  constant ID_MAGIC : std_logic_vector(31 downto 0) := x"534D4F4E";
  constant VERSION  : std_logic_vector(31 downto 0) := x"00000001";
  constant NCH : positive := 4;              -- the fabric channels (MAX/MIN kept for these)
  constant NRD : positive := 12;             -- DRP reads per loop: NCH + 8 hardware max/min
  type addr_t is array (0 to NRD-1) of std_logic_vector(7 downto 0);
  constant ADDRS : addr_t := (x"00", x"01", x"02", x"06", x"20", x"21", x"22", x"23",
                              x"24", x"25", x"26", x"27");
  constant CLR_KEY : std_logic_vector(23 downto 0) := x"434C52";
  -- NSLR above 2 does not fit the page: an out-of-range constant fails elaboration
  constant NSLR_OK : natural range 1 to 2 := NSLR;

  type code_t  is array (0 to NSLR-1, 0 to NCH-1) of unsigned(15 downto 0);
  type vld_t   is array (0 to NSLR-1, 0 to NCH-1) of std_logic;
  type rcode_t is array (0 to NSLR-1, 0 to NRD-1) of unsigned(15 downto 0);
  type rvld_t  is array (0 to NSLR-1, 0 to NRD-1) of std_logic;
  type st_t    is (S_POR, S_REQ, S_WAIT, S_DRAIN, S_GAP);
  type st_arr  is array (0 to NSLR-1) of st_t;
  type cnt_arr is array (0 to NSLR-1) of unsigned(20 downto 0);
  type idx_arr is array (0 to NSLR-1) of natural range 0 to NRD-1;
  type u32_arr is array (0 to NSLR-1) of unsigned(31 downto 0);

  signal cur : rcode_t := (others => (others => (others => '0')));
  signal cur_v : rvld_t := (others => (others => '0'));
  signal mx, mn : code_t := (others => (others => (others => '0')));
  signal mx_v, mn_v : vld_t := (others => (others => '0'));
  signal st   : st_arr  := (others => S_POR);
  signal cnt  : cnt_arr := (others => (others => '0'));
  signal idx  : idx_arr := (others => 0);
  signal hb, tmo_n, jdef : u32_arr := (others => (others => '0'));
  signal jdef_c : std_logic_vector(NSLR-1 downto 0) := (others => '0');   -- this request counted
  signal den_r : std_logic_vector(NSLR-1 downto 0) := (others => '0');
  signal vnew_r : std_logic_vector(NSLR-1 downto 0) := (others => '0');
  signal vcode_r : std_logic_vector(16*NSLR-1 downto 0) := (others => '0');
  signal daddr_r : std_logic_vector(8*NSLR-1 downto 0) := (others => '0');
  signal ot_s1, ot_s2, al_s1, al_s2 : std_logic_vector(NSLR-1 downto 0) := (others => '0');
  signal ot_k, al_k, por_done, jt_k, jt_r : std_logic_vector(NSLR-1 downto 0) := (others => '0');
  attribute ASYNC_REG : string;
  attribute ASYNC_REG of ot_s1, ot_s2, al_s1, al_s2 : signal is "TRUE";

  -- the splitter
  type wst_t is (W_IDLE, W_LOC, W_FWD, W_LRESP, W_FRESP);
  type rst_t is (R_IDLE, R_LOC, R_LDATA, R_LRESP, R_FWD, R_FRESP);
  signal wst : wst_t := W_IDLE;
  signal rst_s : rst_t := R_IDLE;
  signal aw_done, w_done : std_logic := '0';
  signal lra : natural range 0 to 63 := 0;
  signal lrdata : std_logic_vector(31 downto 0) := (others => '0');
  signal clear : std_logic := '0';

  function hit(a : std_logic_vector(15 downto 0)) return boolean is
  begin
    return to_integer(unsigned(a(15 downto 8))) = PAGE;
  end function;
  function vword(v : std_logic; c : unsigned(15 downto 0)) return std_logic_vector is
    variable r : std_logic_vector(31 downto 0) := (others => '0');
  begin
    if v = '1' then r(31) := '1'; r(15 downto 0) := std_logic_vector(c); end if;   -- invalid: 0
    return r;
  end function;
begin
  drp_den <= den_r;
  vcc_new <= vnew_r;
  vcc_code <= vcode_r;
  drp_daddr <= daddr_r;

  -- ---- write channel --------------------------------------------------------------------
  m_awaddr <= s_awaddr;  m_wdata <= s_wdata;  m_wstrb <= s_wstrb;
  m_awvalid <= s_awvalid and not aw_done when wst = W_FWD else '0';
  m_wvalid  <= s_wvalid and not w_done   when wst = W_FWD else '0';
  s_awready <= (m_awready and not aw_done) when wst = W_FWD else
               (s_wvalid) when wst = W_LOC else '0';
  s_wready  <= (m_wready and not w_done) when wst = W_FWD else
               (s_wvalid) when wst = W_LOC else '0';
  s_bvalid  <= '1' when wst = W_LRESP else m_bvalid when wst = W_FRESP else '0';
  s_bresp   <= m_bresp when wst = W_FRESP else "00";
  m_bready  <= s_bready when wst = W_FRESP else '0';

  -- ---- read channel ---------------------------------------------------------------------
  m_araddr  <= s_araddr;
  m_arvalid <= s_arvalid when rst_s = R_FWD else '0';
  s_arready <= m_arready when rst_s = R_FWD else '1' when rst_s = R_LOC else '0';
  s_rvalid  <= '1' when rst_s = R_LRESP else m_rvalid when rst_s = R_FRESP else '0';
  s_rdata   <= m_rdata when rst_s = R_FRESP else lrdata;
  s_rresp   <= m_rresp when rst_s = R_FRESP else "00";
  m_rready  <= s_rready when rst_s = R_FRESP else '0';

  bus_p : process(clk)
    variable rv : std_logic_vector(31 downto 0);
    variable s, c : natural;
  begin
    if rising_edge(clk) then
      clear <= '0';
      if rst = '1' then
        wst <= W_IDLE; rst_s <= R_IDLE; aw_done <= '0'; w_done <= '0';
      else
        case wst is
          when W_IDLE =>
            aw_done <= '0'; w_done <= '0';
            if s_awvalid = '1' then
              if hit(s_awaddr) then wst <= W_LOC; else wst <= W_FWD; end if;
            end if;
          when W_LOC =>                       -- AW and W taken together, once W is there
            if s_wvalid = '1' then
              if to_integer(unsigned(s_awaddr(7 downto 2))) = 3 and s_wstrb = "1111"
                 and s_wdata(31 downto 8) = CLR_KEY then
                clear <= s_wdata(0);
              end if;
              wst <= W_LRESP;
            end if;
          when W_FWD =>
            if s_awvalid = '1' and m_awready = '1' and aw_done = '0' then aw_done <= '1'; end if;
            if s_wvalid = '1' and m_wready = '1' and w_done = '0' then w_done <= '1'; end if;
            if (aw_done = '1' or (s_awvalid = '1' and m_awready = '1'))
               and (w_done = '1' or (s_wvalid = '1' and m_wready = '1')) then
              wst <= W_FRESP;
            end if;
          when W_LRESP =>
            if s_bready = '1' then wst <= W_IDLE; end if;
          when W_FRESP =>
            if m_bvalid = '1' and s_bready = '1' then wst <= W_IDLE; end if;
        end case;

        case rst_s is
          when R_IDLE =>
            if s_arvalid = '1' then
              if hit(s_araddr) then rst_s <= R_LOC; else rst_s <= R_FWD; end if;
            end if;
          when R_LOC =>                       -- s_arready is high here
            lra <= to_integer(unsigned(s_araddr(7 downto 2)));
            rst_s <= R_LDATA;
          when R_LDATA =>
            rv := (others => '0');
            case lra is
              when 0 => rv := ID_MAGIC;
              when 1 => rv := VERSION;
              when 2 =>
                rv(3 downto 0) := std_logic_vector(to_unsigned(NSLR, 4));
                rv(7 downto 4) := std_logic_vector(to_unsigned(NCH, 4));
                rv(15 downto 8) := std_logic_vector(to_unsigned(ADC_DIV mod 256, 8));
                rv(23 downto 16) := std_logic_vector(to_unsigned(CLK_MHZ mod 256, 8));
              when 4 =>
                for k in 0 to NSLR-1 loop
                  rv(k) := ot_s2(k);  rv(4 + k) := al_s2(k);
                  rv(8 + k) := ot_k(k);  rv(12 + k) := al_k(k);
                  rv(16 + k) := por_done(k);
                  rv(20 + k) := jt_r(k);  rv(24 + k) := jt_k(k);
                end loop;
              when 5 to 6 =>
                if lra - 5 < NSLR then rv := std_logic_vector(hb(lra - 5)); end if;
              when 8 to 9 =>
                if lra - 8 < NSLR then rv := std_logic_vector(tmo_n(lra - 8)); end if;
              when 12 to 13 =>
                if lra - 12 < NSLR then rv := std_logic_vector(jdef(lra - 12)); end if;
              when 16 to 47 =>
                s := (lra - 16) / 16;  c := (lra - 16) mod 16;
                if s < NSLR then
                  if c < 4 then rv := vword(cur_v(s, c), cur(s, c));
                  elsif c < 8 then rv := vword(mx_v(s, c - 4), mx(s, c - 4));
                  elsif c < 12 then rv := vword(mn_v(s, c - 8), mn(s, c - 8));
                  else rv := vword(cur_v(s, c - 8), cur(s, c - 8));          -- HWMAX: reads 4..7
                  end if;
                end if;
              when 48 to 55 =>
                s := (lra - 48) / 4;  c := (lra - 48) mod 4;
                if s < NSLR then rv := vword(cur_v(s, 8 + c), cur(s, 8 + c)); end if;   -- HWMIN
              when others => null;
            end case;
            lrdata <= rv;
            rst_s <= R_LRESP;
          when R_LRESP =>
            if s_rready = '1' then rst_s <= R_IDLE; end if;
          when R_FWD =>
            if s_arvalid = '1' and m_arready = '1' then rst_s <= R_FRESP; end if;
          when R_FRESP =>
            if m_rvalid = '1' and s_rready = '1' then rst_s <= R_IDLE; end if;
        end case;
      end if;
    end if;
  end process;

  -- ---- the DRP loops, the values, the flags ----------------------------------------------
  drp_p : process(clk)
    variable k : natural range 0 to NRD-1;
    variable f : natural range 0 to NCH-1;
    variable code : unsigned(15 downto 0);
  begin
    if rising_edge(clk) then
      ot_s1 <= sm_ot;  ot_s2 <= ot_s1;
      al_s1 <= sm_alm0; al_s2 <= al_s1;
      den_r <= (others => '0');
      vnew_r <= (others => '0');
      jt_r <= sm_jtag;
      if rst = '1' then
        st <= (others => S_POR); cnt <= (others => (others => '0')); idx <= (others => 0);
        cur_v <= (others => (others => '0')); mx_v <= (others => (others => '0'));
        mn_v <= (others => (others => '0'));
        hb <= (others => (others => '0')); tmo_n <= (others => (others => '0'));
        jdef <= (others => (others => '0')); jdef_c <= (others => '0');
        ot_k <= (others => '0'); al_k <= (others => '0'); por_done <= (others => '0');
        jt_k <= (others => '0');
      else
        if clear = '1' then
          mx_v <= (others => (others => '0')); mn_v <= (others => (others => '0'));
          ot_k <= ot_s2; al_k <= al_s2; jt_k <= jt_r;
        else
          ot_k <= ot_k or ot_s2; al_k <= al_k or al_s2; jt_k <= jt_k or jt_r;
        end if;
        for s in 0 to NSLR-1 loop
          k := idx(s);
          case st(s) is
            when S_POR =>
              cnt(s) <= cnt(s) + 1;
              if cnt(s) >= POR_WAIT - 1 then
                cnt(s) <= (others => '0'); por_done(s) <= '1'; st(s) <= S_REQ;
              end if;
            when S_REQ =>
              -- JTAG has the DRP: wait, and count this request once as deferred
              if sm_jtag(s) = '1' or jt_r(s) = '1' then
                if jdef_c(s) = '0' then jdef(s) <= jdef(s) + 1; jdef_c(s) <= '1'; end if;
              else
                daddr_r(8*s+7 downto 8*s) <= ADDRS(k);
                den_r(s) <= '1';
                jdef_c(s) <= '0';
                cnt(s) <= (others => '0');
                st(s) <= S_WAIT;
              end if;
            when S_WAIT =>
              cnt(s) <= cnt(s) + 1;
              if drp_drdy(s) = '1' then
                code := unsigned(drp_do(16*s+15 downto 16*s));
                cur(s, k) <= code;  cur_v(s, k) <= '1';
                if k = 1 then vcode_r(16*s+15 downto 16*s) <= std_logic_vector(code); vnew_r(s) <= '1'; end if;
                -- a CLEAR in this same cycle wins over the sample: the next one restarts them
                if clear = '0' and k < NCH then
                  f := k mod NCH;                     -- = k here; keeps the index in range
                  if mx_v(s, f) = '0' or code > mx(s, f) then mx(s, f) <= code; mx_v(s, f) <= '1'; end if;
                  if mn_v(s, f) = '0' or code < mn(s, f) then mn(s, f) <= code; mn_v(s, f) <= '1'; end if;
                end if;
                hb(s) <= hb(s) + 1;
                cnt(s) <= (others => '0');
                st(s) <= S_GAP;
              elsif cnt(s) >= TMO - 1 then
                tmo_n(s) <= tmo_n(s) + 1;
                cnt(s) <= (others => '0');
                st(s) <= S_DRAIN;
              end if;
            when S_DRAIN =>                   -- a late DRDY is discarded, never mis-filed
              cnt(s) <= cnt(s) + 1;
              if drp_drdy(s) = '1' or cnt(s) >= DRAIN - 1 then
                cnt(s) <= (others => '0');
                st(s) <= S_GAP;
              end if;
            when S_GAP =>
              cnt(s) <= cnt(s) + 1;
              if cnt(s) >= GAP - 1 then
                if k = NRD - 1 then idx(s) <= 0; else idx(s) <= k + 1; end if;
                cnt(s) <= (others => '0');
                st(s) <= S_REQ;
              end if;
          end case;
        end loop;
      end if;
    end if;
  end process;
end architecture;
