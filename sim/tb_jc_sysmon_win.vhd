-- sim/tb_jc_sysmon_win.vhd -- rtl/jc_sysmon_win.vhd: the register path and the splitter
-- (2026-12-03). The DRP is driven by a bench responder that answers with
-- jc_sysmon_model_pkg.sm_model_code(slr, channel, k) and COUNTS what it delivered; the oracle
-- for CUR / MAX / MIN is computed from those counts (current = the last code delivered, max
-- and min over every code delivered since the last CLEAR), never read back from the DUT.
-- Reads are taken with the responder FROZEN (it ignores new requests), so nothing moves
-- between the oracle's snapshot and the AXI reads; frozen requests time out, which is the
-- timeout path's own check. A LATE answer (after TMO) carries 0xFFFF / 0x0001 codes: if the
-- DRAIN state ever filed it as a reading, MAX would read 0xFFFF or MIN 0x0001.
-- The downstream slave (the loop's place) stalls AWREADY, WREADY and ARREADY on a pattern,
-- accepts AW and W separately, and flags any transaction in the SYSMON page reaching it.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.axil_bfm_pkg.all;
use work.jc_sysmon_model_pkg.all;

entity tb_jc_sysmon_win is
end entity;

architecture sim of tb_jc_sysmon_win is
  constant NSLR : positive := 2;
  constant TMO : positive := 40;
  constant DRAIN : positive := 80;
  constant PG : natural := 16#F000#;
  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal done : boolean := false;
  signal m : axil_m2s_t := AXIL_M2S_IDLE;
  signal s : axil_s2m_t;
  -- downstream
  signal d_awaddr, d_araddr : std_logic_vector(15 downto 0);
  signal d_awvalid, d_awready, d_wvalid, d_wready, d_bvalid, d_bready : std_logic;
  signal d_arvalid, d_arready, d_rvalid, d_rready : std_logic;
  signal d_wdata, d_rdata : std_logic_vector(31 downto 0);
  signal d_wstrb : std_logic_vector(3 downto 0);
  signal d_bresp, d_rresp : std_logic_vector(1 downto 0);
  signal n_dw, n_dr, n_dbad : natural := 0;
  -- DRP
  signal daddr : std_logic_vector(8*NSLR-1 downto 0);
  signal den, drdy, ot, alm0, jtag : std_logic_vector(NSLR-1 downto 0) := (others => '0');
  type nat2 is array (0 to 1) of natural;
  signal n_den_jt : nat2 := (others => 0);           -- DEN while JTAG held the DRP 3+ cycles
  signal dout : std_logic_vector(16*NSLR-1 downto 0) := (others => '0');
  type row_t is array (0 to SM_NRD-1) of natural;
  type cnt_t is array (0 to NSLR-1) of row_t;              -- one driver per SLR's responder
  signal ndel : cnt_t := (others => (others => 0));          -- codes delivered per channel
  type nat_arr is array (0 to NSLR-1) of natural;
  signal nlate : nat_arr := (others => 0);
  signal freeze : boolean := false;
  type bool_arr is array (0 to NSLR-1) of boolean;
  signal late_req : bool_arr := (others => false);           -- answer the next request late
  signal late_ack : bool_arr := (others => false);
  -- vcc_code / vcc_new (the idle-power controller's VCCINT feed): every strobe checked against
  -- the code the responder last delivered for channel 1 (VCCINT) of that SLR
  signal vcc_code : std_logic_vector(16*NSLR-1 downto 0);
  signal vcc_new : std_logic_vector(NSLR-1 downto 0);
  signal n_vnew, n_vbad : nat_arr := (others => 0);
begin
  clk <= not clk after 2.5 ns when not done;

  dut : entity work.jc_sysmon_win
    generic map(NSLR => NSLR, CLK_MHZ => 200, ADC_DIV => 50, POR_WAIT => 600, GAP => 4,
                TMO => TMO, DRAIN => DRAIN)
    port map(clk => clk, rst => rst,
             s_awaddr => m.awaddr(15 downto 0), s_awvalid => m.awvalid, s_awready => s.awready,
             s_wdata => m.wdata, s_wstrb => m.wstrb, s_wvalid => m.wvalid, s_wready => s.wready,
             s_bresp => s.bresp, s_bvalid => s.bvalid, s_bready => m.bready,
             s_araddr => m.araddr(15 downto 0), s_arvalid => m.arvalid, s_arready => s.arready,
             s_rdata => s.rdata, s_rresp => s.rresp, s_rvalid => s.rvalid, s_rready => m.rready,
             m_awaddr => d_awaddr, m_awvalid => d_awvalid, m_awready => d_awready,
             m_wdata => d_wdata, m_wstrb => d_wstrb, m_wvalid => d_wvalid, m_wready => d_wready,
             m_bresp => d_bresp, m_bvalid => d_bvalid, m_bready => d_bready,
             m_araddr => d_araddr, m_arvalid => d_arvalid, m_arready => d_arready,
             m_rdata => d_rdata, m_rresp => d_rresp, m_rvalid => d_rvalid, m_rready => d_rready,
             drp_daddr => daddr, drp_den => den, drp_drdy => drdy, drp_do => dout,
             sm_ot => ot, sm_alm0 => alm0, sm_jtag => jtag,
             vcc_code => vcc_code, vcc_new => vcc_new);

  g_vchk : for sl in 0 to NSLR-1 generate
    process(clk)
    begin
      if rising_edge(clk) then
        if vcc_new(sl) = '1' then
          n_vnew(sl) <= n_vnew(sl) + 1;
          if ndel(sl)(1) = 0 or unsigned(vcc_code(16*sl+15 downto 16*sl))
                                 /= sm_model_code(sl, 1, ndel(sl)(1) - 1) then
            n_vbad(sl) <= n_vbad(sl) + 1;
          end if;
        end if;
      end if;
    end process;
  end generate;

  -- the downstream slave: 64 registers by addr(7:2) of any page; AW and W taken separately
  down : process(clk)
    type regs_t is array (0 to 63) of std_logic_vector(31 downto 0);
    variable regs : regs_t := (others => (others => '0'));
    variable ph : natural := 0;
    variable aw_have, w_have : boolean := false;
    variable awa : std_logic_vector(15 downto 0);
    variable wd : std_logic_vector(31 downto 0);
    variable bv, rv : std_logic := '0';
    variable rd : std_logic_vector(31 downto 0) := (others => '0');
  begin
    if rising_edge(clk) then
      ph := ph + 1;
      if d_bvalid = '1' and d_bready = '1' then bv := '0'; end if;
      if d_rvalid = '1' and d_rready = '1' then rv := '0'; end if;
      if d_awvalid = '1' and d_awready = '1' then
        aw_have := true; awa := d_awaddr;
        if d_awaddr(15 downto 8) = x"F0" then n_dbad <= n_dbad + 1; end if;
      end if;
      if d_wvalid = '1' and d_wready = '1' then w_have := true; wd := d_wdata; end if;
      if aw_have and w_have and bv = '0' then
        regs(to_integer(unsigned(awa(7 downto 2)))) := wd;
        aw_have := false; w_have := false; bv := '1'; n_dw <= n_dw + 1;
      end if;
      if d_arvalid = '1' and d_arready = '1' then
        rd := regs(to_integer(unsigned(d_araddr(7 downto 2)))) xor x"A5000000";
        rv := '1'; n_dr <= n_dr + 1;
        if d_araddr(15 downto 8) = x"F0" then n_dbad <= n_dbad + 1; end if;
      end if;
      d_awready <= '0'; d_wready <= '0'; d_arready <= '0';
      if not aw_have and ph mod 3 /= 0 then d_awready <= '1'; end if;
      if not w_have and ph mod 5 /= 1 then d_wready <= '1'; end if;
      if rv = '0' and ph mod 4 /= 2 then d_arready <= '1'; end if;
      -- a READY raised this edge must not stack a second transaction on one not yet answered
      if d_awvalid = '1' and d_awready = '1' then d_awready <= '0'; end if;
      if d_wvalid = '1' and d_wready = '1' then d_wready <= '0'; end if;
      if d_arvalid = '1' and d_arready = '1' then d_arready <= '0'; end if;
      d_bvalid <= bv; d_rvalid <= rv; d_rdata <= rd;
    end if;
  end process;
  d_bresp <= "00"; d_rresp <= "00";

  -- the DRP responders
  g_rsp : for sl in 0 to NSLR-1 generate
    process(clk)
      variable busy : natural := 0;
      variable ch : integer := -1;
      variable late : boolean := false;
      variable lat : natural;
      variable jt_age : natural := 0;
    begin
      if rising_edge(clk) then
        drdy(sl) <= '0';
        if jtag(sl) = '1' then jt_age := jt_age + 1; else jt_age := 0; end if;
        if den(sl) = '1' and jt_age >= 3 then n_den_jt(sl) <= n_den_jt(sl) + 1; end if;
        if busy > 0 then
          busy := busy - 1;
          if busy = 0 then
            if late then
              dout(16*sl+15 downto 16*sl) <= x"FFFF";
              if nlate(sl) mod 2 = 1 then dout(16*sl+15 downto 16*sl) <= x"0001"; end if;
              nlate(sl) <= nlate(sl) + 1;
            elsif ch >= 0 then
              dout(16*sl+15 downto 16*sl) <= std_logic_vector(sm_model_code(sl, ch, ndel(sl)(ch)));
              ndel(sl)(ch) <= ndel(sl)(ch) + 1;
            else
              dout(16*sl+15 downto 16*sl) <= x"0000";
            end if;
            drdy(sl) <= '1';
          end if;
        elsif den(sl) = '1' and not freeze then
          ch := sm_channel(daddr(8*sl+7 downto 8*sl));
          -- only a request whose NEXT channel is a fabric one (MAX/MIN kept), so a late
          -- answer mis-filed there would show in MAX or MIN (mutation no_drain, 2026-12-03)
          late := late_req(sl) and not late_ack(sl) and ch >= 0 and ch < SM_NCH - 1;
          if late then late_ack(sl) <= true; end if;
          lat := 3 + 6 * sl;
          if late then lat := TMO + 12; end if;
          busy := lat;
        end if;
      end if;
    end process;
  end generate;

  main : process
    variable e, c : natural := 0;
    variable resp : std_logic_vector(1 downto 0);
    variable d : std_logic_vector(31 downto 0);
    type k0_t is array (0 to NSLR-1, 0 to SM_NCH-1) of natural;
    variable k0 : k0_t := (others => (others => 0));        -- ndel at the last CLEAR
    variable hb0, tmo0 : nat_arr;
    procedure chk(ok : boolean; msg : string) is
    begin
      c := c + 1;
      if not ok then e := e + 1; report "tb_jc_sysmon_win: " & msg severity error; end if;
    end procedure;
    procedure tick(n : natural) is
    begin
      for k in 1 to n loop wait until rising_edge(clk); end loop;
    end procedure;
    function hx(v : std_logic_vector) return string is
    begin
      return "0x" & to_hstring(v);
    end function;
    procedure rd(a : natural; v : out std_logic_vector(31 downto 0)) is
    begin
      axil_rd(clk, m, s, a, v, resp);
      chk(resp = "00", "read resp OKAY at " & integer'image(a));
    end procedure;
    procedure wr(a : natural; v : std_logic_vector(31 downto 0); wd : natural := 0) is
    begin
      axil_wr(clk, m, s, a, v, resp, wd);
      chk(resp = "00", "write resp OKAY at " & integer'image(a));
    end procedure;
    function vw(code : unsigned(15 downto 0)) return std_logic_vector is
      variable r : std_logic_vector(31 downto 0) := (others => '0');
    begin
      r(31) := '1'; r(15 downto 0) := std_logic_vector(code);
      return r;
    end function;
    -- freeze the responders and let every in-flight answer land
    procedure settle is
    begin
      freeze <= true;
      tick(TMO + 60);
    end procedure;
    -- every CUR / MAX / MIN word against the counts
    procedure check_values(tag : string) is
      variable n, kmax, kmin : natural;
      variable cmax, cmin, cc : unsigned(15 downto 0);
    begin
      for sl in 0 to NSLR-1 loop
        for ch in 0 to SM_NCH-1 loop
          n := ndel(sl)(ch);
          chk(n > k0(sl, ch), tag & ": SLR " & integer'image(sl) & " ch " & integer'image(ch)
              & " was read at least once since the clear (" & integer'image(n) & ")");
          rd(PG + 16#40# + 16#40# * sl + 4 * ch, d);
          chk(d = vw(sm_model_code(sl, ch, n - 1)), tag & ": CUR s" & integer'image(sl) & " c"
              & integer'image(ch) & " = last code delivered, got " & hx(d));
          cmax := (others => '0'); cmin := (others => '1');
          for k in k0(sl, ch) to n - 1 loop
            cc := sm_model_code(sl, ch, k);
            if cc > cmax then cmax := cc; end if;
            if cc < cmin then cmin := cc; end if;
          end loop;
          rd(PG + 16#50# + 16#40# * sl + 4 * ch, d);
          chk(d = vw(cmax), tag & ": MAX s" & integer'image(sl) & " c" & integer'image(ch)
              & " want " & integer'image(to_integer(cmax)) & " got " & hx(d));
          rd(PG + 16#60# + 16#40# * sl + 4 * ch, d);
          chk(d = vw(cmin), tag & ": MIN s" & integer'image(sl) & " c" & integer'image(ch)
              & " want " & integer'image(to_integer(cmin)) & " got " & hx(d));
          -- the SYSMON's own max (DRP 0x20+ch) and min (0x24+ch): the last code delivered
          n := ndel(sl)(SM_NCH + ch);
          rd(PG + 16#70# + 16#40# * sl + 4 * ch, d);
          chk(n > 0 and d = vw(sm_model_code(sl, SM_NCH + ch, n - 1)), tag & ": HWMAX s"
              & integer'image(sl) & " c" & integer'image(ch) & " got " & hx(d));
          n := ndel(sl)(2 * SM_NCH + ch);
          rd(PG + 16#C0# + 16#10# * sl + 4 * ch, d);
          chk(n > 0 and d = vw(sm_model_code(sl, 2 * SM_NCH + ch, n - 1)), tag & ": HWMIN s"
              & integer'image(sl) & " c" & integer'image(ch) & " got " & hx(d));
        end loop;
      end loop;
    end procedure;
    variable tot : natural;
  begin
    tick(4);
    rst <= '0';
    tick(2);
    -- identity, before the POR wait ends: CUR not valid yet
    rd(PG + 0, d);  chk(d = x"534D4F4E", "ID = SMON, got " & hx(d));
    rd(PG + 4, d);  chk(d = x"00000001", "VERSION 1");
    rd(PG + 8, d);  chk(d = x"00C83242", "CAPS NSLR 2, 4 channels, div 50, 200 MHz; got " & hx(d));
    rd(PG + 16#40#, d); chk(d = x"00000000", "CUR temp before the first reading: not valid, 0");
    rd(PG + 16#10#, d); chk(d(17 downto 16) = "00", "FLAGS: no SLR past its POR wait yet");
    -- pass-through: the loop's page, AW with W, then AW ahead of W
    wr(16#0020#, x"12345678");
    wr(16#00FC#, x"0BADCAFE", 7);
    wr(16#F100#, x"00000F10");                 -- just above the page: the loop's
    rd(16#0020#, d); chk(d = (x"12345678" xor x"A5000000"), "pass-through read of 0x0020");
    rd(16#00FC#, d); chk(d = (x"0BADCAFE" xor x"A5000000"), "pass-through read of 0x00FC (W late)");
    rd(16#EFFC#, d); chk(d = (x"0BADCAFE" xor x"A5000000"), "0xEFFC is the loop's (aliases 0xFC there)");
    rd(16#F100#, d); chk(d = (x"00000F10" xor x"A5000000"), "0xF100 is the loop's");
    chk(n_dw = 3 and n_dr = 4, "the loop saw 3 writes and 4 reads, got " & integer'image(n_dw)
        & "/" & integer'image(n_dr));
    -- the page never reaches the loop
    wr(PG + 16#FC#, x"FFFFFFFF"); wr(PG + 16#40#, x"FFFFFFFF", 3);
    rd(PG + 16#FC#, d); chk(d = x"00000000", "an unmapped page word reads 0");
    chk(n_dw = 3 and n_dr = 4 and n_dbad = 0, "no page transaction reached the loop");
    rd(PG + 16#40#, d); chk(d(31) = '0', "a write to CUR does nothing");

    -- run, then compare every value
    tick(1500);
    rd(PG + 16#10#, d); chk(d(17 downto 16) = "11", "FLAGS: both SLRs past the POR wait");
    settle;
    check_values("run1");
    rd(PG + 16#14#, d);
    tot := 0; for ch in 0 to SM_NRD-1 loop tot := tot + ndel(0)(ch); end loop;
    chk(unsigned(d) = tot, "HB0 = codes delivered on SLR0 (" & integer'image(tot) & "), got " & hx(d));
    rd(PG + 16#18#, d);
    tot := 0; for ch in 0 to SM_NRD-1 loop tot := tot + ndel(1)(ch); end loop;
    chk(unsigned(d) = tot, "HB1 = codes delivered on SLR1, got " & hx(d));
    rd(PG + 16#20#, d); hb0(0) := to_integer(unsigned(d));
    rd(PG + 16#24#, d); hb0(1) := to_integer(unsigned(d));
    chk(hb0(0) >= 1 and hb0(1) >= 1, "frozen requests timed out on both SLRs (TMO counted)");
    -- frozen: the values hold, and timeouts keep counting
    tick(4 * (TMO + DRAIN + 20));
    check_values("frozen");
    rd(PG + 16#20#, d); chk(to_integer(unsigned(d)) > hb0(0), "TMO0 keeps counting while frozen");

    -- a CTRL write without the key is not a CLEAR
    wr(PG + 16#0C#, x"00000001");
    wr(PG + 16#0C#, x"434C5300");
    rd(PG + 16#50#, d); chk(d(31) = '1', "CTRL 0x00000001 (no key) is not a CLEAR");
    -- CLEAR: MAX and MIN invalid at once, then restart from the next reading
    wr(PG + 16#0C#, x"434C5201");
    for sl in 0 to NSLR-1 loop
      for ch in 0 to SM_NCH-1 loop
        k0(sl, ch) := ndel(sl)(ch);
        rd(PG + 16#50# + 16#40# * sl + 4 * ch, d); chk(d(31) = '0', "MAX invalid after CLEAR");
        rd(PG + 16#60# + 16#40# * sl + 4 * ch, d); chk(d(31) = '0', "MIN invalid after CLEAR");
        rd(PG + 16#40# + 16#40# * sl + 4 * ch, d); chk(d(31) = '1', "CUR stays valid after CLEAR");
      end loop;
    end loop;
    freeze <= false;
    tick(1200);
    settle;
    check_values("after-clear");

    -- a LATE answer on SLR1 is discarded, not filed under the next channel
    rd(PG + 16#24#, d); tmo0(1) := to_integer(unsigned(d));
    late_req(1) <= true;
    freeze <= false;
    tick(2000);
    settle;
    chk(nlate(1) = 1, "exactly one late answer was given on SLR1");
    rd(PG + 16#24#, d); chk(to_integer(unsigned(d)) > tmo0(1), "the late answer's request timed out");
    check_values("after-late");

    -- flags: live and sticky, CLEAR keeps a still-live flag
    rd(PG + 16#10#, d); chk(d(15 downto 0) = x"0000", "FLAGS: no OT, no alarm yet; got " & hx(d));
    ot(1) <= '1'; alm0(0) <= '1';
    tick(5);
    rd(PG + 16#10#, d);
    chk(d(1) = '1' and d(0) = '0' and d(4) = '1' and d(5) = '0', "FLAGS live: OT1, ALM0 of SLR0");
    chk(d(9) = '1' and d(12) = '1' and d(8) = '0' and d(13) = '0', "FLAGS sticky: OT1, ALM0 of SLR0");
    ot(1) <= '0'; alm0(0) <= '0';
    tick(5);
    rd(PG + 16#10#, d);
    chk(d(1) = '0' and d(4) = '0' and d(9) = '1' and d(12) = '1', "sticky flags outlive the live ones");
    ot(0) <= '1';
    tick(5);
    wr(PG + 16#0C#, x"434C5201");        -- frozen: the counts are the CLEAR point
    for sl in 0 to NSLR-1 loop
      for ch in 0 to SM_NCH-1 loop k0(sl, ch) := ndel(sl)(ch); end loop;
    end loop;
    tick(5);
    rd(PG + 16#10#, d);
    chk(d(9) = '0' and d(12) = '0' and d(8) = '1', "CLEAR drops the stale sticky flags, keeps a live one");
    ot(0) <= '0';
    -- a write to CTRL with bit 0 clear does not clear
    freeze <= false; tick(600); settle;
    wr(PG + 16#0C#, x"434C5202");
    rd(PG + 16#50#, d); chk(d(31) = '1', "CTRL key with bit 1 alone is not a CLEAR");
    -- JTAG holds the DRP: no DEN, requests deferred and counted, flags live and sticky
    freeze <= false;
    rd(PG + 16#30#, d); tmo0(0) := to_integer(unsigned(d));
    jtag(0) <= '1';
    tick(TMO + DRAIN + 200);
    rd(PG + 16#14#, d); hb0(0) := to_integer(unsigned(d));
    tick(500);
    rd(PG + 16#14#, d); chk(to_integer(unsigned(d)) = hb0(0), "HB0 stands still while JTAG holds the DRP");
    chk(n_den_jt(0) + n_den_jt(1) = 0, "no DEN while JTAG held the DRP");
    rd(PG + 16#30#, d); chk(to_integer(unsigned(d)) > tmo0(0), "JDEF0 counted the deferral");
    rd(PG + 16#10#, d); chk(d(20) = '1' and d(24) = '1' and d(21) = '0', "FLAGS JTAG live+sticky on SLR0 only");
    jtag(0) <= '0';
    tick(300);
    rd(PG + 16#14#, d); chk(to_integer(unsigned(d)) > hb0(0), "HB0 moves again after JTAG lets go");
    rd(PG + 16#10#, d); chk(d(20) = '0' and d(24) = '1', "FLAGS JTAG: live gone, sticky kept");
    settle;
    check_values("after-jtag");
    -- reset clears everything
    rst <= '1'; tick(3); rst <= '0'; tick(2);
    rd(PG + 16#50#, d); chk(d = x"00000000", "MAX invalid after reset, got " & hx(d));
    rd(PG + 16#40#, d); chk(d = x"00000000", "CUR invalid after reset, got " & hx(d));
    rd(PG + 16#14#, d); chk(d = x"00000000", "HB0 0 after reset");

    for sl in 0 to NSLR-1 loop
      chk(n_vnew(sl) > 2 and n_vbad(sl) = 0 and n_vnew(sl) <= ndel(sl)(1),
          "vcc_new strobes " & integer'image(n_vnew(sl)) & " (bad " & integer'image(n_vbad(sl))
          & ") for " & integer'image(ndel(sl)(1)) & " VCCINT codes delivered, SLR " & integer'image(sl));
    end loop;
    if e = 0 then
      report "PASS: tb_jc_sysmon_win checks=" & integer'image(c) severity note;
    else
      report "FAIL: tb_jc_sysmon_win errors=" & integer'image(e) & " of " & integer'image(c) severity failure;
    end if;
    done <= true;
    std.env.finish;
  end process;
end architecture;
