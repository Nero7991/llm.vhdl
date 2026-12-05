-- sim/tb_jc_pwr_quiet.vhd -- rtl/jc_pwr_ctl.vhd's aclk_a quiet detector at the card's width
-- (NMON_A = 29), alone. sim/tb_jc_pwr_ctl.vhd composes the whole controller with NMON_A = 2, so
-- every monitor falls in one group of the registered two-level idle reduction (review
-- 2026-12-04, M2) and a defect in the grouping (a slice bound, the partial last group, the
-- second level) cannot show there. This bench drives mon_a_idle directly.
--
-- THE ORACLES ARE THE BENCH'S OWN:
--   Q0  with every monitor idle, SLEEP reaches ASLEEP and nothing is refused (the reduction
--       does not read "busy" forever), and WAKE returns to AWAKE;
--   Q1  for EVERY monitor i in 0..28: a single aclk_a cycle of activity on monitor i alone,
--       inside the DRAIN window, refuses the entry with cause HBM (STATUS[19]) and nothing else.
--       This is the value check: no input bit and no single cycle is lost by the pipeline;
--   Q2  the quiet detector's timing (entity jc_pwr_quiet, the one jc_pwr_ctl instantiates,
--       alone on the same inputs), counted in aclk_a edges by the bench: a one-cycle drop on monitor i clears quiet_a exactly QLAT
--       edges after the edge that launched it, and quiet_a returns exactly QUIET_N + QLAT edges
--       after the last non-idle cycle. QLAT = 3 (two reduction registers, then quiet_a). The
--       extra two cycles are DESIGNED; they do not open the entry window (DRAIN refuses on
--       any cycle of quiet_a low, and QUIET_N = 16 aclk_a cycles is already longer than the
--       clk_core sampling period), so this check pins the structure, not a safety property;
--   Q3  while ASLEEP, a one-cycle drop on the last monitor (the partial group) sets DIRTY;
--   Q4  arstn_a low clears quiet_a at the next edge, and the count restarts from it.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_jc_pwr_quiet is
end entity;

architecture sim of tb_jc_pwr_quiet is
  constant NA      : positive := 29;          -- the card's NMON_A
  constant WIN     : positive := 64;
  constant QUIET_N : positive := 16;
  constant QLAT    : positive := 3;
  constant KEY : std_logic_vector(15 downto 0) := x"5057";
  type nat4 is array (0 to 3) of natural;
  constant Q2_MON : nat4 := (0, 5, 6, NA - 1);   -- group edges and the partial last group

  signal clk, aclk, bclk, iclk : std_logic := '0';
  signal rst : std_logic := '1';
  signal arstn_a : std_logic := '0';
  signal done : boolean := false;
  signal lwe : std_logic := '0';
  signal law : std_logic_vector(5 downto 0) := (others => '0');
  signal lwd : std_logic_vector(31 downto 0) := (others => '0');
  signal lws : std_logic_vector(3 downto 0) := (others => '0');
  signal lrd : std_logic_vector(31 downto 0);
  signal a_idle : std_logic_vector(NA-1 downto 0) := (others => '1');
  signal quiet_a : std_logic;
  signal ce_core, ce_a, ce_b, gt_pd, ext_rstn, asleep, hold, closed, prb_req, mon_clr, mon_clr_a : std_logic;
begin
  clk  <= not clk  after 4 ns    when not done;   -- clk_core 125 MHz
  aclk <= not aclk after 1.25 ns when not done;   -- aclk_a 400 MHz
  bclk <= not bclk after 2.5 ns  when not done;
  iclk <= not iclk after 5 ns    when not done;

  dut : entity work.jc_pwr_ctl
    generic map(NMON_A => NA, NMON_C => 1, NSLR => 1, WIN => WIN, QUIET_N => QUIET_N,
                SETTLE => 4, VOK_WIN => 100, PRB_TMO => 64, HAS_PRB => false, HAS_GT => false)
    port map(clk => clk, rst => rst, aclk_a => aclk, arstn_a => arstn_a, bclk => bclk,
             init_clk => iclk,
             lwe => lwe, law => law, lwd => lwd, lws => lws, lra => "000101", lre => '0',
             lrd => lrd,
             mon_a_idle => a_idle, mon_a_err => '0', mon_c_idle => "1", mon_c_err => '0',
             mon_clr => mon_clr, mon_clr_a => mon_clr_a, card_busy => '0',
             host_busy => '0', host_pend => '0', host_hit => '0',
             seam_busy => '0', seam_pend => '0', seam_hit => '0',
             prb_req => prb_req, prb_done => '0', prb_data => (others => '0'), prb_resp => "00",
             vcc_code => (others => '0'), vcc_new => "0",
             gate_hold => hold, gate_closed => closed, ce_core => ce_core, ce_a => ce_a,
             ce_b => ce_b, gt_pd => gt_pd, ext_rstn => ext_rstn, asleep => asleep);

  -- the controller's own detector entity, alone, on the same inputs (Q2 watches its output:
  -- GHDL 1.0 mcode has no external names)
  qd : entity work.jc_pwr_quiet
    generic map(NMON => NA, QUIET_N => QUIET_N)
    port map(aclk => aclk, arstn => arstn_a, idle => a_idle, quiet => quiet_a);

  stim : process
    variable checks, errors : natural := 0;
    variable n : natural;

    procedure chk(c : boolean; msg : string) is
    begin
      checks := checks + 1;
      if not c then errors := errors + 1; report "tb_jc_pwr_quiet: " & msg severity error; end if;
    end procedure;
    procedure cyc(k : natural) is
    begin
      for j in 1 to k loop wait until rising_edge(clk); end loop;
    end procedure;
    procedure wr(w : natural; v : std_logic_vector(15 downto 0)) is
    begin
      wait until falling_edge(clk);
      lwe <= '1'; law <= std_logic_vector(to_unsigned(w, 6)); lwd <= KEY & v; lws <= "1111";
      wait until falling_edge(clk);
      lwe <= '0';
    end procedure;
    -- STATUS[15:12]: the state (st_t'pos)
    function stc(d : std_logic_vector) return natural is
    begin
      return to_integer(unsigned(d(15 downto 12)));
    end function;
    procedure wait_state(s : natural; lim : natural; what : string) is
    begin
      for j in 1 to lim loop
        wait until rising_edge(clk);
        if stc(lrd) = s then return; end if;
      end loop;
      chk(false, "timeout waiting for " & what & ", STATUS=" & to_hstring(lrd));
    end procedure;
    -- one aclk_a cycle of activity on monitor i, launched just after an aclk_a edge
    procedure blip(i : natural) is
    begin
      wait until rising_edge(aclk);
      a_idle(i) <= '0';
      wait until rising_edge(aclk);
      a_idle(i) <= '1';
    end procedure;
  begin
    cyc(5); rst <= '0'; arstn_a <= '1'; cyc(5);
    wr(4, x"0000");                                    -- CFG: NEVER_SLEEP off
    cyc(4);

    -- Q0: a clean entry and wake with every monitor idle
    wr(3, x"0001");
    wait_state(3, 4 * WIN, "ASLEEP (Q0)");
    chk(lrd(1) = '1' and lrd(2) = '0' and lrd(10) = '0', "Q0: ASLEEP, no refusal, not dirty, STATUS=" & to_hstring(lrd));
    wr(3, x"0002");
    wait_state(0, 200, "AWAKE (Q0)");
    chk(lrd(0) = '1' and lrd(2) = '0', "Q0: AWAKE after WAKE, STATUS=" & to_hstring(lrd));

    -- Q1: every monitor, one cycle, inside the window: refused (HBM) and nothing else
    for i in 0 to NA-1 loop
      wr(3, x"0008"); cyc(4);                          -- CLEAR
      wr(3, x"0001");
      cyc(WIN / 4);
      chk(stc(lrd) = 1, "Q1 monitor " & integer'image(i) & ": in DRAIN at the blip, STATUS=" & to_hstring(lrd));
      blip(i);
      n := 0;
      while stc(lrd) /= 0 and n < 4 * WIN loop wait until rising_edge(clk); n := n + 1; end loop;
      cyc(2);
      chk(lrd(0) = '1' and lrd(2) = '1' and lrd(23 downto 16) = x"08" and lrd(28) = '0',
          "Q1 monitor " & integer'image(i) & ": a one-cycle drop refuses the entry (HBM only), STATUS=" & to_hstring(lrd));
      if stc(lrd) = 3 then wr(3, x"0002"); wait_state(0, 200, "AWAKE (Q1)"); end if;
    end loop;
    wr(3, x"0008"); cyc(4);

    -- Q2: the detector's timing (structure: see the header). Edges are counted from edge 0,
    -- the edge after which the drop is launched; the DUT samples the drop at edge 1 and quiet_a
    -- is read 100 ps after each edge (after the DUT's registers have updated).
    for k in 0 to 3 loop
      wait until rising_edge(aclk) and quiet_a = '1';
      a_idle(Q2_MON(k)) <= '0';
      n := 0;
      loop
        wait until rising_edge(aclk); n := n + 1;
        wait for 100 ps;
        if n = 1 then a_idle(Q2_MON(k)) <= '1'; end if;
        exit when quiet_a = '0' or n > 64;
      end loop;
      chk(n = QLAT, "Q2 monitor " & integer'image(Q2_MON(k)) & ": quiet_a fell " &
          integer'image(n) & " aclk_a edges after the drop, expected " & integer'image(QLAT));
      loop
        wait until rising_edge(aclk); n := n + 1;
        wait for 100 ps;
        exit when quiet_a = '1' or n > 256;
      end loop;
      -- the last busy sample is edge 1: quiet_a must rise QUIET_N + QLAT - 1 edges after it
      chk(n - 1 = QUIET_N + QLAT - 1, "Q2 monitor " & integer'image(Q2_MON(k)) &
          ": quiet_a rose " & integer'image(n - 1) & " aclk_a edges after the last busy sample, expected " &
          integer'image(QUIET_N + QLAT - 1));
    end loop;

    -- Q3: activity while asleep on the partial group's monitor sets DIRTY
    wr(3, x"0008"); cyc(4);
    wr(3, x"0001");
    wait_state(3, 4 * WIN, "ASLEEP (Q3)");
    chk(lrd(10) = '0', "Q3: not dirty on entry, STATUS=" & to_hstring(lrd));
    blip(NA-1);
    cyc(8);
    chk(lrd(10) = '1', "Q3: a one-cycle drop on monitor " & integer'image(NA-1) & " while asleep sets DIRTY, STATUS=" & to_hstring(lrd));
    wr(3, x"0002");
    wait_state(0, 200, "AWAKE (Q3)");

    -- Q4: arstn_a clears quiet at the next edge, whatever the inputs say
    wait until rising_edge(aclk) and quiet_a = '1';
    arstn_a <= '0';
    wait until rising_edge(aclk); wait for 100 ps;
    chk(quiet_a = '0', "Q4: arstn_a low clears quiet_a at the next aclk_a edge");
    arstn_a <= '1';
    n := 0;
    loop
      wait until rising_edge(aclk); n := n + 1; wait for 100 ps;
      exit when quiet_a = '1' or n > 256;
    end loop;
    -- the edge that sampled arstn_a low is edge 0 here; QUIET_N counts follow it
    chk(n = QUIET_N, "Q4: quiet_a rose " & integer'image(n) & " aclk_a edges after the reset edge, expected " &
        integer'image(QUIET_N));

    if errors = 0 then
      report "PASS: tb_jc_pwr_quiet checks=" & integer'image(checks) severity note;
    else
      report "FAIL: tb_jc_pwr_quiet errors=" & integer'image(errors) & " checks=" & integer'image(checks) severity error;
    end if;
    done <= true;
    wait;
  end process;
end architecture;
