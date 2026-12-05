-- rtl/jc_axil_sleep_guard.vhd -- the seam guard of the Jungle Cat idle-power controller (spec
-- docs/superpowers/specs/2026-12-03-jc-idle-power-design.md section 2a). It sits on the token
-- loop's seam master (tok/m_seam -> fk33_seam_0/s_axi), which carries BOTH the host's 0xE000
-- window (tok/s_host -> jc_seam_mux) and the loop's own per-token seam accesses, and guards
-- every address on it:
--   open   (hold = 0, closed = 0): a ZERO-LATENCY pass-through. Every channel is wired straight
--          through; the only logic on a VALID is an AND with a registered enable, so the loop's
--          per-token cycle count cannot change (Fable review 2026-12-03, P3b).
--   hold   (the sleep-entry window): a request not yet forwarded is not accepted and `pend` is
--          high (the controller refuses the entry, drops hold, and the request proceeds).
--   closed (asleep, and on the way in and out): a request not yet forwarded is accepted here and
--          answered SLVERR ("10") without reaching the seam; `hit` pulses. tok_loop stops on it
--          with R_SEAM_ERR (rtl/tok_loop_fsm.vhd), so a loop never waits on a stopped card.
-- A request is "forwarded" from the cycle its VALID first reaches the slave until its response
-- handshake: once m_*valid has been raised it stays raised until READY whatever hold/closed do
-- (AXI: a VALID may not be withdrawn), and its response always comes back from the slave.
-- `busy`: a forwarded request in flight, or a local error response in progress.
library ieee;
use ieee.std_logic_1164.all;

entity jc_axil_sleep_guard is
  generic(AW : positive := 12);
  port(
    clk, rst  : in  std_logic;
    hold      : in  std_logic;
    closed    : in  std_logic;
    pend      : out std_logic;
    busy      : out std_logic;
    hit       : out std_logic;
    s_awaddr  : in  std_logic_vector(AW-1 downto 0);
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
    s_arvalid : in  std_logic;
    s_arready : out std_logic;
    s_rdata   : out std_logic_vector(31 downto 0);
    s_rresp   : out std_logic_vector(1 downto 0);
    s_rvalid  : out std_logic;
    s_rready  : in  std_logic;
    m_awaddr  : out std_logic_vector(AW-1 downto 0);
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
    m_arvalid : out std_logic;
    m_arready : in  std_logic;
    m_rdata   : in  std_logic_vector(31 downto 0);
    m_rresp   : in  std_logic_vector(1 downto 0);
    m_rvalid  : in  std_logic;
    m_rready  : out std_logic);
end entity;

architecture rtl of jc_axil_sleep_guard is
  signal open_r : std_logic := '1';         -- registered: not hold and not closed
  signal cl_r : std_logic := '0';           -- registered closed
  signal wfw, rfw : std_logic := '0';       -- a write / a read forwarded and not yet answered
  signal e_aw, e_w, e_b : std_logic := '0'; -- local error write: AW taken, W taken, B owed
  signal e_r : std_logic := '0';            -- local error read: R owed (AR taken)
  signal wpass, rpass : std_logic;
  signal hit_w, hit_r : std_logic := '0';
begin
  wpass <= open_r or wfw;
  rpass <= open_r or rfw;
  hit <= hit_w or hit_r;
  busy <= wfw or rfw or e_aw or e_w or e_b or e_r;
  pend <= ((s_awvalid or s_wvalid) and not wpass and not cl_r)
          or (s_arvalid and not rpass and not cl_r);

  -- ---- write: straight through while wpass; the local SLVERR responder otherwise ----------
  m_awaddr <= s_awaddr;  m_wdata <= s_wdata;  m_wstrb <= s_wstrb;
  m_awvalid <= s_awvalid and wpass;
  m_wvalid  <= s_wvalid and wpass;
  m_bready  <= s_bready and wfw when open_r = '0' else s_bready;
  s_awready <= m_awready when wpass = '1' else
               not e_aw when cl_r = '1' and e_b = '0' else '0';
  s_wready  <= m_wready when wpass = '1' else
               not e_w when cl_r = '1' and e_b = '0' else '0';
  s_bvalid  <= m_bvalid when wpass = '1' else e_b;
  s_bresp   <= m_bresp when wpass = '1' else "10";

  -- ---- read --------------------------------------------------------------------------------
  m_araddr  <= s_araddr;
  m_arvalid <= s_arvalid and rpass;
  m_rready  <= s_rready and rfw when open_r = '0' else s_rready;
  s_arready <= m_arready when rpass = '1' else
               not e_r when cl_r = '1' else '0';
  s_rvalid  <= m_rvalid when rpass = '1' else e_r;
  s_rdata   <= m_rdata when rpass = '1' else (others => '0');
  s_rresp   <= m_rresp when rpass = '1' else "10";

  process(clk)
  begin
    if rising_edge(clk) then
      hit_w <= '0'; hit_r <= '0';
      if rst = '1' then
        open_r <= '1'; cl_r <= '0'; wfw <= '0'; rfw <= '0';
        e_aw <= '0'; e_w <= '0'; e_b <= '0'; e_r <= '0';
      else
        -- forwarded-request tracking (only on the pass side)
        if wpass = '1' and (s_awvalid = '1' or s_wvalid = '1') then wfw <= '1'; end if;
        if wpass = '1' and m_bvalid = '1' and s_bready = '1' then wfw <= '0'; end if;
        if rpass = '1' and s_arvalid = '1' then rfw <= '1'; end if;
        if rpass = '1' and m_rvalid = '1' and s_rready = '1' then rfw <= '0'; end if;
        -- the local error responder (only when not passing, and closed)
        if wpass = '0' and cl_r = '1' and e_b = '0' then
          if s_awvalid = '1' and e_aw = '0' then e_aw <= '1'; end if;
          if s_wvalid = '1' and e_w = '0' then e_w <= '1'; end if;
          if (e_aw = '1' or s_awvalid = '1') and (e_w = '1' or s_wvalid = '1') then
            e_aw <= '0'; e_w <= '0'; e_b <= '1'; hit_w <= '1';
          end if;
        end if;
        if e_b = '1' and s_bready = '1' then e_b <= '0'; end if;
        if rpass = '0' and cl_r = '1' and e_r = '0' and s_arvalid = '1' then
          e_r <= '1'; hit_r <= '1';
        end if;
        if e_r = '1' and s_rready = '1' then e_r <= '0'; end if;
        -- the mode, registered; it never cuts a forwarded request (wfw / rfw keep it passing)
        -- and never re-opens over a local response in progress
        cl_r <= closed;
        if e_aw = '0' and e_w = '0' and e_b = '0' and e_r = '0' then
          open_r <= not (hold or closed);
        else
          open_r <= '0';
        end if;
      end if;
    end if;
  end process;
end architecture;
