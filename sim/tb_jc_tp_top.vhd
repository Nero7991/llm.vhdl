-- sim/tb_jc_tp_top.vhd -- gate row for rtl/jc_tp_top.vhd (TP phase 3 plan
-- docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 7): the card's link cell's host registers
-- and the cores' reset tree, at a small tp_card_link shape (TPNG 8, CHUNK_BEATS 4).  The link
-- itself is tb_tp_card_link's (two wrappers over the channel model); this bench checks what the
-- cell adds around it, against the register map written in rtl/jc_tp_top.vhd's header (the
-- oracle: the documented map and reset values, typed here independently, not read from the RTL):
--   1. ID and GEN read their constants; every RW register reads its documented reset value.
--   2. Every RW register takes a pattern and reads it back, masked to its width; a byte-strobed
--      write changes only its lane; a write to a RO register (ID) changes nothing; unmapped reads 0.
--   3. CTRL bit 0 (START) reads 0 and starts the wrapper (STATUS.running 0 -> 1); SOAK / LINK_RST /
--      PMA_INIT read back.
--   4. The cores' resets: every aur<k>_reset_pb and aur_pma_init high while gtg_locked is low, all
--      low after it locks; CORE_RST bit k raises exactly aur<k>_reset_pb; LINK_RST raises all eight;
--      PMA_INIT raises aur_pma_init only.
--   5. ROW_BASE drives tpl_row_base; LINK reads the per-core tx_up / rx_up inputs and core_rst_o;
--      STATUS bit 8 / 9 / 10 and DIV_KEY read tpl_diverge, err_tp, gtg_locked and tpl_div_key.
--   5b. (2026-12-06, jccard_tp3d link CDC refusal) LINK's tx_up / rx_up are the SYNCHRONISED copies
--      (registered in core k's own user clock, then two aclk registers), never the raw inputs:
--      with quad 2's clock (cores 4 and 5) stopped, raising every core's channel_up reaches LINK
--      for the six running cores and not for 4 / 5 (the raw sampling the card refused shows all
--      eight); restarting the clock brings them in.  STATUS bit 10 is gtg_locked through a two-aclk
--      synchroniser: a read issued on the edge after the input changes still sees the old value
--      (the raw read saw the new one), and a later read the new one.
--   6. TXPOL (0x048, reset 0): bit k reaches exactly aur<k>_txpol (one-hot walk), through a
--      synchroniser in core k's OWN user clock: with quad 2's clock (cores 4 and 5) stopped, a write
--      of all ones moves every other core's pin and not those two; restarting it moves them.  The
--      cores of each quad share one clock here as on the card (four clocks, distinct periods).
-- Checks are counted in a variable; the verdict line is `TB_JC_TP_TOP PASS checks=<n>`.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_jc_tp_top is
end entity;

architecture sim of tb_jc_tp_top is
  constant CLK_MHZ : positive := 200;
  signal aclk, init_clk : std_logic := '0';
  signal arst : std_logic := '1';
  signal gtg_locked : std_logic := '0';
  signal running : boolean := true;

  signal awaddr, araddr : std_logic_vector(11 downto 0) := (others => '0');
  signal awvalid, wvalid, bready, arvalid, rready : std_logic := '0';
  signal awready, wready, bvalid, arready, rvalid : std_logic;
  signal wdata, rdata : std_logic_vector(31 downto 0) := (others => '0');
  signal wstrb : std_logic_vector(3 downto 0) := "1111";
  signal bresp, rresp : std_logic_vector(1 downto 0);

  signal tx_up, rx_up : std_logic_vector(7 downto 0) := (others => '0');
  signal rpb : std_logic_vector(7 downto 0);
  signal pma : std_logic;
  signal diverge, err_tp : std_logic := '0';
  signal div_key : std_logic_vector(31 downto 0) := x"00000000";
  signal row_base : std_logic_vector(31 downto 0);
  signal z1 : std_logic := '0';
  signal z64 : std_logic_vector(63 downto 0) := (others => '0');
  signal z8 : std_logic_vector(7 downto 0) := (others => '0');
  signal tpol : std_logic_vector(7 downto 0);
  type qb_t is array (0 to 3) of boolean;
  signal qrun : qb_t := (others => true);
  signal qclk : std_logic_vector(3 downto 0) := (others => '0');
begin
  aclk <= not aclk after 2.5 ns when running else '0';
  init_clk <= not init_clk after 4 ns when running else '0';
  gq : for q in 0 to 3 generate
    qclk(q) <= not qclk(q) after (3100 + 200 * q) * 1 ps when running and qrun(q) else '0';
  end generate;

  dut : entity work.jc_tp_top
    generic map(CLK_MHZ => CLK_MHZ, GADDR_W => 11, EXP_W => 16, TPNG => 8, CHUNK_BEATS => 4,
                N_EXCH => 8, LFIFO_DEPTH => 16)
    port map(
      aclk => aclk, arst => arst, init_clk => init_clk, gtg_locked => gtg_locked,
      s_ctl_awaddr => awaddr, s_ctl_awvalid => awvalid, s_ctl_awready => awready,
      s_ctl_wdata => wdata, s_ctl_wstrb => wstrb, s_ctl_wvalid => wvalid, s_ctl_wready => wready,
      s_ctl_bresp => bresp, s_ctl_bvalid => bvalid, s_ctl_bready => bready,
      s_ctl_araddr => araddr, s_ctl_arvalid => arvalid, s_ctl_arready => arready,
      s_ctl_rdata => rdata, s_ctl_rresp => rresp, s_ctl_rvalid => rvalid, s_ctl_rready => rready,
      tp_tx_we => '0', tp_tx_slot => '0', tp_tx_gaddr => (others => '0'), tp_tx_be => (others => '0'),
      tp_tx_data => (others => '0'), tp_tx_done => '0', tp_tx_exp => (others => '0'),
      err_tp => err_tp,
      tpl_rxm_we => open, tpl_rxm_wa => open, tpl_rxm_wd => open, tpl_rx_set => open,
      tpl_rx_set_exp => open, tpl_rx_set_rcrc => open, tpl_rx_free => "00",
      tpl_rx_arm => '0', tpl_rx_arm_slot => '0', tpl_rx_arm_key => (others => '0'),
      tpl_rx_arm_rdy => open, tpl_tx_free => open, tpl_tx_key => (others => '0'),
      tpl_tx_rcrc => (others => '0'), tpl_ax_send => '0', tpl_ax_key => (others => '0'),
      tpl_ax_val => (others => '0'), tpl_ax_idx => (others => '0'), tpl_ax_exp => (others => '0'),
      tpl_ax_rx_valid => open, tpl_ax_rx_key => open, tpl_ax_rx_val => open,
      tpl_ax_rx_idx => open, tpl_ax_rx_exp => open, tpl_row_base => row_base, tpl_fatal => open,
      tpl_diverge => diverge, tpl_div_key => div_key,
      aur0_user_clk => qclk(0), m_axis_tx0_tdata => open, m_axis_tx0_tkeep => open,
      m_axis_tx0_tlast => open, m_axis_tx0_tvalid => open, m_axis_tx0_tready => z1,
      s_axis_rx0_tdata => z64, s_axis_rx0_tkeep => z8, s_axis_rx0_tlast => z1, s_axis_rx0_tvalid => z1,
      aur0_tx_up => tx_up(0), aur0_rx_up => rx_up(0), aur0_reset_pb => rpb(0), aur0_txpol => tpol(0),
      aur1_user_clk => qclk(0), m_axis_tx1_tdata => open, m_axis_tx1_tkeep => open,
      m_axis_tx1_tlast => open, m_axis_tx1_tvalid => open, m_axis_tx1_tready => z1,
      s_axis_rx1_tdata => z64, s_axis_rx1_tkeep => z8, s_axis_rx1_tlast => z1, s_axis_rx1_tvalid => z1,
      aur1_tx_up => tx_up(1), aur1_rx_up => rx_up(1), aur1_reset_pb => rpb(1), aur1_txpol => tpol(1),
      aur2_user_clk => qclk(1), m_axis_tx2_tdata => open, m_axis_tx2_tkeep => open,
      m_axis_tx2_tlast => open, m_axis_tx2_tvalid => open, m_axis_tx2_tready => z1,
      s_axis_rx2_tdata => z64, s_axis_rx2_tkeep => z8, s_axis_rx2_tlast => z1, s_axis_rx2_tvalid => z1,
      aur2_tx_up => tx_up(2), aur2_rx_up => rx_up(2), aur2_reset_pb => rpb(2), aur2_txpol => tpol(2),
      aur3_user_clk => qclk(1), m_axis_tx3_tdata => open, m_axis_tx3_tkeep => open,
      m_axis_tx3_tlast => open, m_axis_tx3_tvalid => open, m_axis_tx3_tready => z1,
      s_axis_rx3_tdata => z64, s_axis_rx3_tkeep => z8, s_axis_rx3_tlast => z1, s_axis_rx3_tvalid => z1,
      aur3_tx_up => tx_up(3), aur3_rx_up => rx_up(3), aur3_reset_pb => rpb(3), aur3_txpol => tpol(3),
      aur4_user_clk => qclk(2), m_axis_tx4_tdata => open, m_axis_tx4_tkeep => open,
      m_axis_tx4_tlast => open, m_axis_tx4_tvalid => open, m_axis_tx4_tready => z1,
      s_axis_rx4_tdata => z64, s_axis_rx4_tkeep => z8, s_axis_rx4_tlast => z1, s_axis_rx4_tvalid => z1,
      aur4_tx_up => tx_up(4), aur4_rx_up => rx_up(4), aur4_reset_pb => rpb(4), aur4_txpol => tpol(4),
      aur5_user_clk => qclk(2), m_axis_tx5_tdata => open, m_axis_tx5_tkeep => open,
      m_axis_tx5_tlast => open, m_axis_tx5_tvalid => open, m_axis_tx5_tready => z1,
      s_axis_rx5_tdata => z64, s_axis_rx5_tkeep => z8, s_axis_rx5_tlast => z1, s_axis_rx5_tvalid => z1,
      aur5_tx_up => tx_up(5), aur5_rx_up => rx_up(5), aur5_reset_pb => rpb(5), aur5_txpol => tpol(5),
      aur6_user_clk => qclk(3), m_axis_tx6_tdata => open, m_axis_tx6_tkeep => open,
      m_axis_tx6_tlast => open, m_axis_tx6_tvalid => open, m_axis_tx6_tready => z1,
      s_axis_rx6_tdata => z64, s_axis_rx6_tkeep => z8, s_axis_rx6_tlast => z1, s_axis_rx6_tvalid => z1,
      aur6_tx_up => tx_up(6), aur6_rx_up => rx_up(6), aur6_reset_pb => rpb(6), aur6_txpol => tpol(6),
      aur7_user_clk => qclk(3), m_axis_tx7_tdata => open, m_axis_tx7_tkeep => open,
      m_axis_tx7_tlast => open, m_axis_tx7_tvalid => open, m_axis_tx7_tready => z1,
      s_axis_rx7_tdata => z64, s_axis_rx7_tkeep => z8, s_axis_rx7_tlast => z1, s_axis_rx7_tvalid => z1,
      aur7_tx_up => tx_up(7), aur7_rx_up => rx_up(7), aur7_reset_pb => rpb(7), aur7_txpol => tpol(7),
      aur_pma_init => pma);

  stim : process is
    variable nchk, nfail : natural := 0;
    variable v : std_logic_vector(31 downto 0);

    procedure chk(ok : boolean; msg : string) is
    begin
      nchk := nchk + 1;
      if not ok then
        nfail := nfail + 1;
        report "TB_JC_TP_TOP CHECK FAILED: " & msg severity error;
      end if;
    end procedure;

    procedure wr(a : natural; d : std_logic_vector(31 downto 0);
                 s : std_logic_vector(3 downto 0) := "1111") is
    begin
      awaddr <= std_logic_vector(to_unsigned(a, 12)); wdata <= d; wstrb <= s;
      awvalid <= '1'; wvalid <= '1'; bready <= '1';
      loop
        wait until rising_edge(aclk);
        if awready = '1' then awvalid <= '0'; end if;
        if wready = '1' then wvalid <= '0'; end if;
        exit when bvalid = '1';
      end loop;
      awvalid <= '0'; wvalid <= '0';
      wait until rising_edge(aclk);
      bready <= '0';
    end procedure;

    procedure rd(a : natural; d : out std_logic_vector(31 downto 0)) is
    begin
      araddr <= std_logic_vector(to_unsigned(a, 12)); arvalid <= '1'; rready <= '1';
      loop
        wait until rising_edge(aclk);
        if arready = '1' then arvalid <= '0'; end if;
        exit when rvalid = '1';
      end loop;
      d := rdata;
      arvalid <= '0';
      wait until rising_edge(aclk);
      rready <= '0';
    end procedure;

    procedure expect(a : natural; want : std_logic_vector(31 downto 0); what : string) is
      variable got : std_logic_vector(31 downto 0);
    begin
      rd(a, got);
      chk(got = want, what & " read 0x" & to_hstring(got) & ", want 0x" & to_hstring(want));
    end procedure;

    procedure settle is
    begin
      for i in 0 to 5 loop wait until rising_edge(init_clk); end loop;
      wait until rising_edge(aclk);
    end procedure;

    type rw_t is record a : natural; mask : std_logic_vector(31 downto 0); rst : std_logic_vector(31 downto 0); end record;
    type rw_arr is array (natural range <>) of rw_t;
    -- the documented RW registers: offset, implemented bits, reset value (rtl/jc_tp_top.vhd header)
    constant RW : rw_arr := (
      (16#00C#, x"00000001", x"00000000"),                                  -- ROLE
      (16#010#, x"000000FF", x"00000000"),                                  -- EPOCH
      (16#014#, x"0000000F", x"0000000F"),                                  -- TX_EN
      (16#018#, x"0000000F", x"0000000F"),                                  -- RX_EN
      (16#01C#, x"000000FF", x"00000000"),                                  -- CORE_RST
      (16#020#, x"FFFFFFFF", std_logic_vector(to_unsigned(2 * CLK_MHZ, 32))),       -- T_HB 2 us
      (16#024#, x"FFFFFFFF", std_logic_vector(to_unsigned(20 * CLK_MHZ, 32))),      -- T_RTO 20 us
      (16#028#, x"FFFFFFFF", std_logic_vector(to_unsigned(100000 * CLK_MHZ, 32))),  -- T_FATAL 100 ms
      (16#02C#, x"0001FFFF", x"00000000"),                                  -- SOAK_N
      (16#030#, x"FFFFFFFF", x"00000000"),                                  -- ROW_BASE
      (16#03C#, x"000000FF", x"00000000"),                                  -- CP_ADDR
      (16#048#, x"000000FF", x"00000000"));                                 -- TXPOL
  begin
    for i in 0 to 9 loop wait until rising_edge(aclk); end loop;
    arst <= '0';
    for i in 0 to 3 loop wait until rising_edge(aclk); end loop;

    -- 1. constants and reset values
    expect(16#000#, x"54503301", "ID");
    expect(16#004#, std_logic_vector(to_unsigned(CLK_MHZ, 16)) & x"0844", "GEN");
    expect(16#008#, x"00000000", "CTRL at reset");
    for i in RW'range loop
      expect(RW(i).a, RW(i).rst, "reset value at 0x" & to_hstring(to_unsigned(RW(i).a, 12)));
    end loop;
    -- 4a. resets held while the GTG MMCM is unlocked
    settle;
    chk(rpb = x"FF" and pma = '1', "resets while gtg unlocked: rpb " & to_hstring(rpb) & " pma " & std_logic'image(pma));
    chk(tpol = x"00", "aur<k>_txpol at reset: " & to_hstring(tpol));
    expect(16#034#, x"00000000", "STATUS before START, gtg unlocked");
    gtg_locked <= '1';
    settle;
    chk(rpb = x"00" and pma = '0', "resets after gtg lock: rpb " & to_hstring(rpb) & " pma " & std_logic'image(pma));
    expect(16#034#, x"00000400", "STATUS bit 10 gtg_locked");

    -- 2. pattern write / readback, masked
    for i in RW'range loop
      if RW(i).a /= 16#01C# then
        wr(RW(i).a, x"A5C3965A");
        expect(RW(i).a, x"A5C3965A" and RW(i).mask, "pattern at 0x" & to_hstring(to_unsigned(RW(i).a, 12)));
        wr(RW(i).a, x"5A3C69A5");
        expect(RW(i).a, x"5A3C69A5" and RW(i).mask, "pattern 2 at 0x" & to_hstring(to_unsigned(RW(i).a, 12)));
      end if;
    end loop;
    wr(16#024#, x"11223344");
    wr(16#024#, x"AABBCCDD", "0010");                 -- byte lane 1 only
    expect(16#024#, x"1122CC44", "byte-strobed T_RTO");
    wr(16#000#, x"FFFFFFFF");
    expect(16#000#, x"54503301", "ID after a write");
    expect(16#04C#, x"00000000", "unmapped 0x04C");
    expect(16#FFC#, x"00000000", "unmapped 0xFFC");
    -- 5. ROW_BASE drives tpl_row_base
    wr(16#030#, x"0001D880");                          -- 120,960 (die 1's first LM row)
    wait until rising_edge(aclk);
    chk(row_base = x"0001D880", "tpl_row_base " & to_hstring(row_base));

    -- 4b. per-core reset, LINK_RST, PMA_INIT
    for k in 0 to 7 loop
      v := (others => '0'); v(k) := '1';
      wr(16#01C#, v);
      settle;
      chk(rpb = v(7 downto 0), "CORE_RST bit " & integer'image(k) & ": rpb " & to_hstring(rpb));
      expect(16#044#, x"00" & v(7 downto 0) & x"0000", "LINK core_rst_o for core " & integer'image(k));
    end loop;
    wr(16#01C#, x"00000000");
    settle;
    chk(rpb = x"00", "CORE_RST cleared: rpb " & to_hstring(rpb));
    wr(16#008#, x"00000004");                          -- LINK_RST
    settle;
    chk(rpb = x"FF" and pma = '0', "LINK_RST: rpb " & to_hstring(rpb) & " pma " & std_logic'image(pma));
    expect(16#008#, x"00000004", "CTRL LINK_RST readback");
    wr(16#008#, x"00000008");                          -- PMA_INIT only
    settle;
    chk(rpb = x"00" and pma = '1', "PMA_INIT: rpb " & to_hstring(rpb) & " pma " & std_logic'image(pma));
    wr(16#008#, x"00000002");                          -- SOAK only
    expect(16#008#, x"00000002", "CTRL SOAK readback");
    wr(16#008#, x"00000000");
    settle;
    chk(rpb = x"00" and pma = '0', "CTRL cleared");

    -- 5. LINK reads the cores' channel_up inputs; STATUS / DIV_KEY the card's lines
    tx_up <= x"5A"; rx_up <= x"C3";
    settle;
    expect(16#044#, x"0000C35A", "LINK tx_up / rx_up");
    -- 5b. through each core's synchroniser: quad 2's clock stopped holds cores 4 / 5 at their last value
    tx_up <= x"00"; rx_up <= x"00";
    settle;
    expect(16#044#, x"00000000", "LINK cleared");
    qrun(2) <= false;
    settle;
    tx_up <= x"FF"; rx_up <= x"FF";
    settle;
    expect(16#044#, x"0000CFCF", "LINK with quad 2 clock stopped (cores 4, 5 not yet synchronised)");
    qrun(2) <= true;
    settle;
    expect(16#044#, x"0000FFFF", "LINK with quad 2 clock restarted");
    tx_up <= x"00"; rx_up <= x"00";
    settle;
    -- 5c. STATUS bit 10 through the aclk synchroniser (gtg_locked is 1 here)
    gtg_locked <= '0';
    wait until rising_edge(aclk);
    expect(16#034#, x"00000400", "STATUS bit 10 one aclk edge after gtg_locked falls (synchroniser)");
    settle;
    expect(16#034#, x"00000000", "STATUS bit 10 after the synchroniser");
    gtg_locked <= '1';
    settle;
    expect(16#034#, x"00000400", "STATUS bit 10 relocked");
    diverge <= '1'; err_tp <= '1'; div_key <= x"00012345";
    wait until rising_edge(aclk);
    expect(16#034#, x"00000700", "STATUS diverge / err_tp / gtg_locked");
    expect(16#038#, x"00012345", "DIV_KEY");
    diverge <= '0'; err_tp <= '0';

    -- 6. TXPOL: bit k -> aur<k>_txpol only, synchronised in core k's own (quad) user clock
    wr(16#048#, x"00000000");
    settle;
    chk(tpol = x"00", "TXPOL 0: tpol " & to_hstring(tpol));
    for k in 0 to 7 loop
      v := (others => '0'); v(k) := '1';
      wr(16#048#, v);
      settle;
      chk(tpol = v(7 downto 0), "TXPOL bit " & integer'image(k) & ": tpol " & to_hstring(tpol));
    end loop;
    wr(16#048#, x"00000000");
    settle;
    qrun(2) <= false;                                  -- cores 4 and 5's clock stops
    settle;
    wr(16#048#, x"000000FF");
    settle;
    chk(tpol = x"CF", "TXPOL all ones, quad 2 clock stopped: tpol " & to_hstring(tpol));
    qrun(2) <= true;
    settle;
    chk(tpol = x"FF", "TXPOL all ones, quad 2 clock restarted: tpol " & to_hstring(tpol));
    expect(16#048#, x"000000FF", "TXPOL readback");
    wr(16#048#, x"00000000");
    settle;
    chk(tpol = x"00", "TXPOL cleared: tpol " & to_hstring(tpol));

    -- 3. START: reads 0, starts the wrapper (running 0 -> 1)
    v := (others => '0');
    rd(16#034#, v);
    chk(v(0) = '0', "running before START");
    wr(16#008#, x"00000001");
    for i in 0 to 3 loop wait until rising_edge(aclk); end loop;
    expect(16#008#, x"00000000", "CTRL after START (self-clearing)");
    rd(16#034#, v);
    chk(v(0) = '1', "running after START (STATUS 0x" & to_hstring(v) & ")");

    if nfail = 0 and nchk >= 60 then
      report "TB_JC_TP_TOP PASS checks=" & integer'image(nchk) severity note;
    else
      report "TB_JC_TP_TOP FAIL checks=" & integer'image(nchk) & " failed=" & integer'image(nfail)
        severity failure;
    end if;
    running <= false;
    wait;
  end process;
end architecture;
