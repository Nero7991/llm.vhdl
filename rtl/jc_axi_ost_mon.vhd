-- rtl/jc_axi_ost_mon.vhd -- outstanding-transaction monitor for one AXI port (Jungle Cat idle
-- power, spec docs/superpowers/specs/2026-12-03-jc-idle-power-design.md section 2a). It only
-- WATCHES the handshakes of a port (in the card it is joined to an existing interface net as a
-- block-design "monitor" interface, rtl/jc_pwr_top.vhd), and counts:
--   rd_out = AR handshakes - R handshakes with RLAST       (reads in flight)
--   aw_out = AW handshakes - B handshakes                  (writes whose address is in)
--   wl_out = W handshakes with WLAST - B handshakes        (writes whose data is in)
-- Every B ends one write that has both its AW and its last W, so aw_out and wl_out are each
-- >= 0 on a legal port, whichever of AW and W comes first (W before AW is legal AXI).
-- idle = all three counts 0 AND no VALID on any channel this cycle (a request that has not been
-- accepted yet, or a response the master is not taking, is activity too). Registered: idle
-- describes the previous cycle. An unused channel's inputs are tied '0' by the instantiator
-- (an AXI-Lite port ties WLAST '1': every W beat is the last).
-- err (sticky until clr): a response with nothing outstanding (underflow) or a count at its
-- maximum taking one more (overflow). Either means the counts no longer describe the port, so
-- jc_pwr_ctl refuses sleep while it is set. Counts saturate; they never wrap.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity jc_axi_ost_mon is
  generic(CW : positive := 8);                  -- count width (255 outstanding per kind)
  port(
    clk, rst : in  std_logic;                   -- rst: synchronous, active high
    clr      : in  std_logic;                   -- clears err only
    ar_v, ar_r, r_v, r_r, r_l : in std_logic;
    aw_v, aw_r, w_v, w_r, w_l, b_v, b_r : in std_logic;
    idle     : out std_logic;
    err      : out std_logic;
    rd_out   : out std_logic_vector(CW-1 downto 0);
    wr_out   : out std_logic_vector(CW-1 downto 0));   -- aw_out
end entity;

architecture rtl of jc_axi_ost_mon is
  constant MAXC : unsigned(CW-1 downto 0) := (others => '1');
  signal rd, aw, wl : unsigned(CW-1 downto 0) := (others => '0');
  signal idle_r : std_logic := '0';
  signal err_r : std_logic := '0';
begin
  idle <= idle_r;
  err <= err_r;
  rd_out <= std_logic_vector(rd);
  wr_out <= std_logic_vector(aw);

  process(clk)
    variable inc, dec : boolean;
    variable e : std_logic;
    variable nrd, naw, nwl : unsigned(CW-1 downto 0);
    -- one counter step: +1 on inc, -1 on dec, both = no change; saturating, flags misuse
    procedure step(c : in unsigned(CW-1 downto 0); i, d : in boolean;
                   n : out unsigned(CW-1 downto 0); bad : inout std_logic) is
    begin
      n := c;
      if i and not d then
        if c = MAXC then bad := '1'; else n := c + 1; end if;
      elsif d and not i then
        if c = 0 then bad := '1'; else n := c - 1; end if;
      end if;
    end procedure;
  begin
    if rising_edge(clk) then
      if rst = '1' then
        rd <= (others => '0'); aw <= (others => '0'); wl <= (others => '0');
        idle_r <= '0'; err_r <= '0';
      else
        e := '0';
        step(rd, ar_v = '1' and ar_r = '1', r_v = '1' and r_r = '1' and r_l = '1', nrd, e);
        step(aw, aw_v = '1' and aw_r = '1', b_v = '1' and b_r = '1', naw, e);
        step(wl, w_v = '1' and w_r = '1' and w_l = '1', b_v = '1' and b_r = '1', nwl, e);
        rd <= nrd; aw <= naw; wl <= nwl;
        if rd = 0 and aw = 0 and wl = 0
           and ar_v = '0' and r_v = '0' and aw_v = '0' and w_v = '0' and b_v = '0' then
          idle_r <= '1';
        else
          idle_r <= '0';
        end if;
        if clr = '1' then err_r <= e; else err_r <= err_r or e; end if;
      end if;
    end if;
  end process;
end architecture;
