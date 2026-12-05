-- sim/tb_jc_tok_top_sysmon.vhd -- rtl/jc_tok_top.vhd with HAS_SYSMON => true (2026-12-03): the
-- fabric SYSMON page at s_ctl 0xF000 through the module-reference top, with the behavioural
-- SYSMONE4 model (sim/jc_sysmon_prim_model.vhd; GHDL has no UNISIM). Checks the wiring, not
-- the register logic (sim/tb_jc_sysmon_win.vhd does that against counted codes): the loop's own
-- registers still answer through the splitter (ID magic, a config register written and read
-- back), the page answers its ID/VERSION/CAPS (ADC divider from SM_CLK_MHZ), both SLRs leave
-- their POR wait and fill every CUR/MAX/MIN/HWMAX/HWMIN word with a valid code in the model's
-- range for that SLR and channel, and the keyed CLEAR reaches the page.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.axil_bfm_pkg.all;
use work.tok_loop_pkg.all;
use work.jc_sysmon_model_pkg.all;

entity tb_jc_tok_top_sysmon is
end entity;

architecture sim of tb_jc_tok_top_sysmon is
  signal clk, iclk, uclk : std_logic := '0';
  signal rst : std_logic := '1';
  signal m : axil_m2s_t := AXIL_M2S_IDLE;
  signal s : axil_s2m_t;
  signal done : boolean := false;
  constant PG : natural := 16#F000#;
begin
  clk <= not clk after 2.5 ns when not done;
  iclk <= not iclk after 4.0 ns when not done;
  uclk <= not uclk after 3.1 ns when not done;

  dut : entity work.jc_tok_top
    generic map(N_EMBD => 64, NLANES => 1, HAS_GATHER => false, TXPOL_MASK => 0,
                HAS_SYSMON => true, SM_CLK_MHZ => 200, SM_POR_WAIT => 200)
    port map(aclk => clk, arst => rst,
             s_host_awaddr => (others => '0'), s_host_awvalid => '0', s_host_awready => open,
             s_host_wdata => (others => '0'), s_host_wstrb => "1111", s_host_wvalid => '0', s_host_wready => open,
             s_host_bresp => open, s_host_bvalid => open, s_host_bready => '1',
             s_host_araddr => (others => '0'), s_host_arvalid => '0', s_host_arready => open,
             s_host_rdata => open, s_host_rresp => open, s_host_rvalid => open, s_host_rready => '1',
             m_seam_awaddr => open, m_seam_awvalid => open, m_seam_awready => '1',
             m_seam_wdata => open, m_seam_wstrb => open, m_seam_wvalid => open, m_seam_wready => '1',
             m_seam_bresp => "00", m_seam_bvalid => '0', m_seam_bready => open,
             m_seam_araddr => open, m_seam_arvalid => open, m_seam_arready => '1',
             m_seam_rdata => (others => '0'), m_seam_rresp => "00", m_seam_rvalid => '0', m_seam_rready => open,
             s_ctl_awaddr => m.awaddr(15 downto 0), s_ctl_awvalid => m.awvalid, s_ctl_awready => s.awready,
             s_ctl_wdata => m.wdata, s_ctl_wstrb => m.wstrb, s_ctl_wvalid => m.wvalid, s_ctl_wready => s.wready,
             s_ctl_bresp => s.bresp, s_ctl_bvalid => s.bvalid, s_ctl_bready => m.bready,
             s_ctl_araddr => m.araddr(15 downto 0), s_ctl_arvalid => m.arvalid, s_ctl_arready => s.arready,
             s_ctl_rdata => s.rdata, s_ctl_rresp => s.rresp, s_ctl_rvalid => s.rvalid, s_ctl_rready => m.rready,
             m_hbm_araddr => open, m_hbm_arlen => open, m_hbm_arsize => open, m_hbm_arburst => open,
             m_hbm_arvalid => open, m_hbm_arready => '0', m_hbm_rdata => (others => '0'), m_hbm_rresp => "00",
             m_hbm_rlast => '0', m_hbm_rvalid => '0', m_hbm_rready => open,
             user_clk => uclk, m_axis_tx_tdata => open, m_axis_tx_tkeep => open, m_axis_tx_tlast => open,
             m_axis_tx_tvalid => open, m_axis_tx_tready => '1',
             s_axis_rx_tdata => (others => '0'), s_axis_rx_tkeep => (others => '1'), s_axis_rx_tlast => '0',
             s_axis_rx_tvalid => '0', tx_channel_up => '0', rx_channel_up => '0', gt_pll_lock => '0',
             gtg_locked => '0', init_clk => iclk, aur_reset_pb => open, aur_pma_init => open,
             aur_tx_polarity => open);

  main : process
    variable e, c : natural := 0;
    variable resp : std_logic_vector(1 downto 0);
    variable d : std_logic_vector(31 downto 0);
    variable lo, hi : integer;
    procedure chk(ok : boolean; msg : string) is
    begin
      c := c + 1;
      if not ok then e := e + 1; report "tb_jc_tok_top_sysmon: " & msg severity error; end if;
    end procedure;
    procedure rd(a : natural) is
    begin
      axil_rd(clk, m, s, a, d, resp); chk(resp = "00", "read OKAY at " & integer'image(a));
    end procedure;
    procedure wr(a : natural; v : std_logic_vector(31 downto 0)) is
    begin
      axil_wr(clk, m, s, a, v, resp); chk(resp = "00", "write OKAY at " & integer'image(a));
    end procedure;
    -- a valid word whose code is in the model's range for (slr, channel)
    procedure in_range(a : natural; sl, ch : natural; what : string) is
    begin
      rd(a);
      lo := to_integer(sm_model_code(sl, ch, 0)) - 200;  hi := lo + 400;
      chk(d(31) = '1' and d(30 downto 16) = (30 downto 16 => '0')
          and to_integer(unsigned(d(15 downto 0))) >= lo and to_integer(unsigned(d(15 downto 0))) <= hi,
          what & " SLR" & integer'image(sl) & " ch" & integer'image(ch) & " valid and in range, got 0x"
          & to_hstring(d));
    end procedure;
  begin
    for k in 1 to 5 loop wait until rising_edge(clk); end loop;
    rst <= '0';
    for k in 1 to 5 loop wait until rising_edge(clk); end loop;
    -- the loop behind the splitter
    rd(TL_ID); chk(d = TL_ID_MAGIC, "the loop's ID through the splitter");
    wr(TL_MAX_NEW, x"00000123");
    rd(TL_MAX_NEW); chk(d = x"00000123", "MAX_NEW written and read back through the splitter");
    rd(TL_TMO_LINK); chk(d = x"FFFFFFFF", "TMO_LINK reset value through the splitter");
    -- the page
    rd(PG + 0); chk(d = x"534D4F4E", "SMON ID, got 0x" & to_hstring(d));
    rd(PG + 4); chk(d = x"00000001", "VERSION 1");
    rd(PG + 8); chk(d = x"00C83242", "CAPS: 200 MHz, divider 50, 4 channels, 2 SLRs; got 0x" & to_hstring(d));
    rd(PG + 16#40#); chk(d = x"00000000", "CUR temp invalid (0) during the POR wait");
    -- POR 200 cycles, then 12 reads x (6 + 1024 gap) per loop: let three loops run
    for k in 1 to 40000 loop wait until rising_edge(clk); end loop;
    rd(PG + 16#10#); chk(d(17 downto 16) = "11", "FLAGS: both SLRs past the POR wait");
    chk(d(1 downto 0) = "00" and d(21 downto 20) = "00", "FLAGS: no OT, no JTAG");
    rd(PG + 16#14#); chk(unsigned(d) >= 24, "HB0 counts reads, got " & integer'image(to_integer(unsigned(d))));
    rd(PG + 16#18#); chk(unsigned(d) >= 24, "HB1 counts reads");
    rd(PG + 16#20#); chk(d = x"00000000", "TMO0 0: the model always answers");
    for sl in 0 to 1 loop
      for ch in 0 to SM_NCH-1 loop
        in_range(PG + 16#40# + 16#40# * sl + 4 * ch, sl, ch, "CUR");
        in_range(PG + 16#50# + 16#40# * sl + 4 * ch, sl, ch, "MAX");
        in_range(PG + 16#60# + 16#40# * sl + 4 * ch, sl, ch, "MIN");
        in_range(PG + 16#70# + 16#40# * sl + 4 * ch, sl, ch, "HWMAX");
        in_range(PG + 16#C0# + 16#10# * sl + 4 * ch, sl, ch, "HWMIN");
      end loop;
    end loop;
    wr(PG + 16#0C#, x"434C5201");
    rd(PG + 16#50#); chk(d = x"00000000", "MAX cleared by the keyed CLEAR");
    rd(PG + 16#70#); chk(d(31) = '1', "HWMAX is not cleared");
    rd(TL_MAX_NEW); chk(d = x"00000123", "the page's CLEAR did not reach the loop");
    if e = 0 then
      report "PASS: tb_jc_tok_top_sysmon checks=" & integer'image(c) severity note;
    else
      report "FAIL: tb_jc_tok_top_sysmon errors=" & integer'image(e) & " of " & integer'image(c) severity failure;
    end if;
    done <= true;
    std.env.finish;
  end process;
end architecture;
