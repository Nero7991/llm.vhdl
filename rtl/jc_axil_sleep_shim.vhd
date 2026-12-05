-- rtl/jc_axil_sleep_shim.vhd -- the host-path AXI-Lite shim of the Jungle Cat idle-power
-- controller (spec docs/superpowers/specs/2026-12-03-jc-idle-power-design.md section 2a,
-- "While asleep"). It sits between the USER3 control core's AXI-Lite master (ctl/m_axil) and the
-- control interconnect (axil2eng), so it sees every host register access, and:
--   * serves a LOCAL page (the power controller's registers) itself: (addr and LMASK) = LBASE;
--   * GUARDS two address sets: G1 (reads and writes; the engine windows) and G2 (writes only;
--     the token loop's CTRL register, so no START reaches a loop whose seam is asleep).
--     While `closed` a guarded access is answered SLVERR ("10") WITHOUT being forwarded, and
--     `hit` pulses (the controller's ACCESS_WHILE_ASLEEP). While `hold` (the sleep-entry
--     window) a guarded access is NOT accepted (AXI allows the slave to wait) and `pend` is
--     high, so the controller refuses the entry and drops `hold`, and the access then proceeds.
--     closed has priority over hold.
--   * forwards everything else unchanged, in either state.
-- Only addresses whose bits above DW-1 are zero are decoded; any other address is forwarded.
-- One transaction per channel at a time; the route is latched when AWVALID / ARVALID is first
-- seen (rtl/jc_sysmon_win.vhd's splitter shape), so no address decode sits on a READY path.
-- `busy` is high while a GUARDED transaction is being forwarded (local page accesses and
-- unguarded forwards do not count: the host polls the controller's STATUS during the window).
-- The PROBE (for jc_pwr_ctl's sleep entry): on a rising prb_req the shim issues ONE read of
-- PRB_ADDR (the token loop's STATUS) on its own master read channel when that channel is idle;
-- host reads wait (ARREADY low) meanwhile. prb_done pulses with the word and its RRESP, unless
-- prb_req fell while the read was in flight (a stale answer is dropped; a request that rises
-- again after that gets a fresh read). The probe is not host traffic: busy, pend and hit ignore it.
-- Local page port: lwe pulses for one cycle with law (word index in the page) and lwd/lws; a
-- local read registers lrd (combinational from the owner of the page, indexed by lra) one cycle
-- after lra is presented, in the cycle lre pulses (the owner may latch read side effects on it).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity jc_axil_sleep_shim is
  generic(AW    : positive := 32;
          DW    : positive := 18;          -- decoded address bits (the rest must be 0)
          LBASE : natural := 16#21000#;  LMASK : natural := 16#3FF00#;
          G1BASE : natural := 16#12000#; G1MASK : natural := 16#3E000#;
          G2BASE : natural := 16#2000C#; G2MASK : natural := 16#3FFFC#;
          PRB_ADDR : natural := 16#20010#;  -- the token loop's STATUS (rtl/tok_loop_pkg TL_STATUS)
          LW_BITS : positive := 6);        -- local page word-index width
  port(
    clk, rst  : in  std_logic;
    hold      : in  std_logic;
    closed    : in  std_logic;
    pend      : out std_logic;
    busy      : out std_logic;
    hit       : out std_logic;
    prb_req   : in  std_logic;
    prb_done  : out std_logic;
    prb_data  : out std_logic_vector(31 downto 0);
    prb_resp  : out std_logic_vector(1 downto 0);
    s_awaddr  : in  std_logic_vector(AW-1 downto 0);
    s_awprot  : in  std_logic_vector(2 downto 0);
    s_awvalid : in  std_logic;
    s_awready : out std_logic;
    s_wdata   : in  std_logic_vector(31 downto 0);
    s_wstrb   : in  std_logic_vector(3 downto 0);
    s_wvalid  : in  std_logic;
    s_wready  : out std_logic;
    s_bresp   : out std_logic_vector(1 downto 0);
    s_bvalid  : out std_logic;
    s_bready  : in  std_logic;
    s_araddr  : in  std_logic_vector(AW-1 downto 0);
    s_arprot  : in  std_logic_vector(2 downto 0);
    s_arvalid : in  std_logic;
    s_arready : out std_logic;
    s_rdata   : out std_logic_vector(31 downto 0);
    s_rresp   : out std_logic_vector(1 downto 0);
    s_rvalid  : out std_logic;
    s_rready  : in  std_logic;
    m_awaddr  : out std_logic_vector(AW-1 downto 0);
    m_awprot  : out std_logic_vector(2 downto 0);
    m_awvalid : out std_logic;
    m_awready : in  std_logic;
    m_wdata   : out std_logic_vector(31 downto 0);
    m_wstrb   : out std_logic_vector(3 downto 0);
    m_wvalid  : out std_logic;
    m_wready  : in  std_logic;
    m_bresp   : in  std_logic_vector(1 downto 0);
    m_bvalid  : in  std_logic;
    m_bready  : out std_logic;
    m_araddr  : out std_logic_vector(AW-1 downto 0);
    m_arprot  : out std_logic_vector(2 downto 0);
    m_arvalid : out std_logic;
    m_arready : in  std_logic;
    m_rdata   : in  std_logic_vector(31 downto 0);
    m_rresp   : in  std_logic_vector(1 downto 0);
    m_rvalid  : in  std_logic;
    m_rready  : out std_logic;
    lwe       : out std_logic;
    law       : out std_logic_vector(LW_BITS-1 downto 0);
    lwd       : out std_logic_vector(31 downto 0);
    lws       : out std_logic_vector(3 downto 0);
    lra       : out std_logic_vector(LW_BITS-1 downto 0);
    lre       : out std_logic;
    lrd       : in  std_logic_vector(31 downto 0));
end entity;

architecture rtl of jc_axil_sleep_shim is
  type wst_t is (W_IDLE, W_LOC, W_ERR, W_FWD, W_LRESP, W_ERESP, W_FRESP);
  type rst_t is (R_IDLE, R_LOC, R_LDATA, R_LRESP, R_ERR, R_ERESP, R_FWD, R_FRESP, R_PFWD, R_PRESP);
  signal wst : wst_t := W_IDLE;
  signal rs : rst_t := R_IDLE;
  signal aw_done, w_done : std_logic := '0';
  signal lra_r : std_logic_vector(LW_BITS-1 downto 0) := (others => '0');
  signal lrdata : std_logic_vector(31 downto 0) := (others => '0');
  signal hit_w, hit_r, lwe_r : std_logic := '0';
  signal gw, gr : std_logic := '0';          -- the forwarded write / read is a guarded one
  signal law_r : std_logic_vector(LW_BITS-1 downto 0) := (others => '0');
  signal lwd_r : std_logic_vector(31 downto 0) := (others => '0');
  signal lws_r : std_logic_vector(3 downto 0) := (others => '0');
  signal p_served, p_stale, p_done : std_logic := '0';
  signal p_data : std_logic_vector(31 downto 0) := (others => '0');
  signal p_resp : std_logic_vector(1 downto 0) := (others => '0');

  function dec_ok(a : std_logic_vector(AW-1 downto 0)) return boolean is
  begin
    if AW > DW then
      return unsigned(a(AW-1 downto DW)) = 0;
    end if;
    return true;
  end function;
  function m(a : std_logic_vector(AW-1 downto 0); base, mask : natural) return boolean is
    variable lo : unsigned(DW-1 downto 0);
  begin
    lo := unsigned(a(DW-1 downto 0));
    return dec_ok(a) and (lo and to_unsigned(mask, DW)) = to_unsigned(base, DW);
  end function;
  function is_loc(a : std_logic_vector(AW-1 downto 0)) return boolean is
  begin return m(a, LBASE, LMASK); end function;
  function guard_w(a : std_logic_vector(AW-1 downto 0)) return boolean is
  begin return m(a, G1BASE, G1MASK) or m(a, G2BASE, G2MASK); end function;
  function guard_r(a : std_logic_vector(AW-1 downto 0)) return boolean is
  begin return m(a, G1BASE, G1MASK); end function;
begin
  hit <= hit_w or hit_r;
  prb_done <= p_done;  prb_data <= p_data;  prb_resp <= p_resp;
  lwe <= lwe_r;  law <= law_r;  lwd <= lwd_r;  lws <= lws_r;
  lra <= lra_r;
  lre <= '1' when rs = R_LDATA else '0';
  pend <= '1' when (wst = W_IDLE and s_awvalid = '1' and not is_loc(s_awaddr)
                    and guard_w(s_awaddr) and closed = '0' and hold = '1')
               or  (rs = R_IDLE and s_arvalid = '1' and not is_loc(s_araddr)
                    and guard_r(s_araddr) and closed = '0' and hold = '1') else '0';
  busy <= '1' when (gw = '1' and (wst = W_FWD or wst = W_FRESP))
               or (gr = '1' and (rs = R_FWD or rs = R_FRESP)) else '0';

  -- ---- write channel --------------------------------------------------------------------
  m_awaddr <= s_awaddr;  m_awprot <= s_awprot;  m_wdata <= s_wdata;  m_wstrb <= s_wstrb;
  m_awvalid <= s_awvalid and not aw_done when wst = W_FWD else '0';
  m_wvalid  <= s_wvalid and not w_done   when wst = W_FWD else '0';
  s_awready <= (m_awready and not aw_done) when wst = W_FWD else
               s_wvalid when wst = W_LOC or wst = W_ERR else '0';
  s_wready  <= (m_wready and not w_done) when wst = W_FWD else
               s_wvalid when wst = W_LOC or wst = W_ERR else '0';
  s_bvalid  <= '1' when wst = W_LRESP or wst = W_ERESP else m_bvalid when wst = W_FRESP else '0';
  s_bresp   <= m_bresp when wst = W_FRESP else "10" when wst = W_ERESP else "00";
  m_bready  <= s_bready when wst = W_FRESP else '0';

  -- ---- read channel ---------------------------------------------------------------------
  m_araddr  <= std_logic_vector(to_unsigned(PRB_ADDR, AW)) when rs = R_PFWD else s_araddr;
  m_arprot  <= "000" when rs = R_PFWD else s_arprot;
  m_arvalid <= s_arvalid when rs = R_FWD else '1' when rs = R_PFWD else '0';
  s_arready <= m_arready when rs = R_FWD else '1' when rs = R_LOC or rs = R_ERR else '0';
  s_rvalid  <= '1' when rs = R_LRESP or rs = R_ERESP else m_rvalid when rs = R_FRESP else '0';
  s_rdata   <= m_rdata when rs = R_FRESP else lrdata when rs = R_LRESP else (others => '0');
  s_rresp   <= m_rresp when rs = R_FRESP else "10" when rs = R_ERESP else "00";
  m_rready  <= s_rready when rs = R_FRESP else '1' when rs = R_PRESP else '0';

  process(clk)
  begin
    if rising_edge(clk) then
      hit_w <= '0'; hit_r <= '0'; lwe_r <= '0'; p_done <= '0';
      if rst = '1' then
        wst <= W_IDLE; rs <= R_IDLE; aw_done <= '0'; w_done <= '0';
        p_served <= '0'; p_stale <= '0';
      else
        if prb_req = '0' then
          p_served <= '0';
          if rs = R_PFWD or rs = R_PRESP then p_stale <= '1'; end if;
        end if;
        case wst is
          when W_IDLE =>
            aw_done <= '0'; w_done <= '0';
            if s_awvalid = '1' then
              if is_loc(s_awaddr) then wst <= W_LOC;
              elsif guard_w(s_awaddr) and closed = '1' then wst <= W_ERR;
              -- PRECONDITION (review 2026-12-04): this wait (and the read side's) is not
              -- load-bearing TODAY: every jc_pwr_ctl state with hold = 1 and closed = 0 (DRAIN,
              -- PROBE) checks pend every cycle and refuses in the same edge, so a request that
              -- skipped the wait would be forwarded in AWAKE anyway (mutants shim_no_hold and
              -- shim_no_hold_w survive as EQUIVALENT for this reason). A future state with hold
              -- = 1, closed = 0 that does NOT refuse on pend makes this wait the only thing
              -- between a guarded request and a clock about to stop: bench that state first.
              elsif guard_w(s_awaddr) and hold = '1' then null;      -- wait: pend is high
              else
                wst <= W_FWD;
                if guard_w(s_awaddr) then gw <= '1'; else gw <= '0'; end if;
              end if;
            end if;
          when W_LOC =>                       -- AW and W taken together, once W is there
            if s_wvalid = '1' then
              lwe_r <= '1';
              law_r <= s_awaddr(LW_BITS+1 downto 2);
              lwd_r <= s_wdata;  lws_r <= s_wstrb;
              wst <= W_LRESP;
            end if;
          when W_ERR =>
            if s_wvalid = '1' then hit_w <= '1'; wst <= W_ERESP; end if;
          when W_FWD =>
            if s_awvalid = '1' and m_awready = '1' and aw_done = '0' then aw_done <= '1'; end if;
            if s_wvalid = '1' and m_wready = '1' and w_done = '0' then w_done <= '1'; end if;
            if (aw_done = '1' or (s_awvalid = '1' and m_awready = '1'))
               and (w_done = '1' or (s_wvalid = '1' and m_wready = '1')) then
              wst <= W_FRESP;
            end if;
          when W_LRESP | W_ERESP =>
            if s_bready = '1' then wst <= W_IDLE; end if;
          when W_FRESP =>
            if m_bvalid = '1' and s_bready = '1' then wst <= W_IDLE; end if;
        end case;

        case rs is
          when R_IDLE =>
            if prb_req = '1' and p_served = '0' then
              rs <= R_PFWD; p_served <= '1'; p_stale <= '0';
            elsif s_arvalid = '1' then
              if is_loc(s_araddr) then rs <= R_LOC;
              elsif guard_r(s_araddr) and closed = '1' then rs <= R_ERR;
              elsif guard_r(s_araddr) and hold = '1' then null;      -- PRECONDITION: see W_IDLE
              else
                rs <= R_FWD;
                if guard_r(s_araddr) then gr <= '1'; else gr <= '0'; end if;
              end if;
            end if;
          when R_LOC =>                       -- s_arready is high here
            lra_r <= s_araddr(LW_BITS+1 downto 2);
            rs <= R_LDATA;
          when R_LDATA =>                     -- lrd is the owner's word at lra_r
            lrdata <= lrd;
            rs <= R_LRESP;
          when R_ERR =>
            hit_r <= '1';
            rs <= R_ERESP;
          when R_LRESP | R_ERESP =>
            if s_rready = '1' then rs <= R_IDLE; end if;
          when R_FWD =>
            if s_arvalid = '1' and m_arready = '1' then rs <= R_FRESP; end if;
          when R_FRESP =>
            if m_rvalid = '1' and s_rready = '1' then rs <= R_IDLE; end if;
          when R_PFWD =>
            if m_arready = '1' then rs <= R_PRESP; end if;
          when R_PRESP =>
            if m_rvalid = '1' then
              p_data <= m_rdata; p_resp <= m_rresp;
              if p_stale = '0' and prb_req = '1' then p_done <= '1'; end if;
              rs <= R_IDLE;
            end if;
        end case;
      end if;
    end if;
  end process;
end architecture;
