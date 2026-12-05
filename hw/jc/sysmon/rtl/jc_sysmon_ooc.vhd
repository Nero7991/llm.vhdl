-- hw/jc/sysmon/rtl/jc_sysmon_ooc.vhd -- OOC harness top for the fabric SYSMON readout
-- (2026-12-03): rtl/jc_sysmon_win.vhd + jc_sysmon_prim.vhd exactly as rtl/jc_tok_top.vhd's
-- g_sm wires them, with the splitter's downstream side brought out as ports (in the card it
-- is the token loop's s_ctl). Used by hw/jc/sysmon/ooc_sysmon.tcl only.
library ieee;
use ieee.std_logic_1164.all;

entity jc_sysmon_ooc is
  generic(CLK_MHZ : positive := 200);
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
    m_rready  : out std_logic);
end entity;

architecture rtl of jc_sysmon_ooc is
  constant ADC_DIV : positive := (CLK_MHZ + 3) / 4;      -- as rtl/jc_tok_top.vhd
  signal daddr : std_logic_vector(15 downto 0);
  signal den, drdy, ot, alm0, jtag : std_logic_vector(1 downto 0);
  signal dout : std_logic_vector(31 downto 0);
begin
  win : entity work.jc_sysmon_win
    generic map(NSLR => 2, CLK_MHZ => CLK_MHZ, ADC_DIV => ADC_DIV)
    port map(clk => clk, rst => rst,
             s_awaddr => s_awaddr, s_awvalid => s_awvalid, s_awready => s_awready,
             s_wdata => s_wdata, s_wstrb => s_wstrb, s_wvalid => s_wvalid, s_wready => s_wready,
             s_bresp => s_bresp, s_bvalid => s_bvalid, s_bready => s_bready,
             s_araddr => s_araddr, s_arvalid => s_arvalid, s_arready => s_arready,
             s_rdata => s_rdata, s_rresp => s_rresp, s_rvalid => s_rvalid, s_rready => s_rready,
             m_awaddr => m_awaddr, m_awvalid => m_awvalid, m_awready => m_awready,
             m_wdata => m_wdata, m_wstrb => m_wstrb, m_wvalid => m_wvalid, m_wready => m_wready,
             m_bresp => m_bresp, m_bvalid => m_bvalid, m_bready => m_bready,
             m_araddr => m_araddr, m_arvalid => m_arvalid, m_arready => m_arready,
             m_rdata => m_rdata, m_rresp => m_rresp, m_rvalid => m_rvalid, m_rready => m_rready,
             drp_daddr => daddr, drp_den => den, drp_drdy => drdy, drp_do => dout,
             sm_ot => ot, sm_alm0 => alm0, sm_jtag => jtag);
  prim : entity work.jc_sysmon_prim
    generic map(NSLR => 2, ADC_DIV => ADC_DIV)
    port map(dclk => clk, drp_daddr => daddr, drp_den => den, drp_drdy => drdy,
             drp_do => dout, sm_ot => ot, sm_alm0 => alm0, sm_jtag => jtag);
end architecture;
