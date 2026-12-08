-- sim/tb_tp_rx_diag.vhd -- gate row for rtl/tp_rx_diag.vhd (tp_rx_diag and tp_lock_flag; jccard_tp3h,
-- docs/superpowers/specs/2026-12-07-jc-tp3h-link-diagnostics.md).  Three unrelated clocks: the core's
-- user clock uclk (6.2 ns, faster than clk, so the Gray counters may move twice per clk cycle), the
-- GT RX clock rclk that drives rbuf (6.3 ns), and clk (8 ns).  W = 8, so the soft-error count wraps.
-- Oracle: the bench counts the events it drives (in variables, in the driving process), independently
-- of the DUT; the DUT's clk-side counts must equal them mod 2**W after settling.
--   1. after reset (no start): counts since reset; herr rises, lane_up falls, serr cycles (> 256: a
--      wrap), rbuf rises (each held 3 rclk cycles).
--   2. start re-bases every count to 0; a second, different batch reads exactly its own counts; a lane
--      held down counts its fall at once and nothing when it returns.
--   3. while serr runs continuously, every clk sample of c_serr advances by 0..2 (no conversion
--      glitch; a simulator has no metastability, so this does not test the Gray property itself).
--   4. tp_lock_flag: lvl follows lck; a 30 ns low pulse sets fell; start clears it; a fall after
--      start sets it again; rst clears it.
-- Verdict: `TB_TP_RX_DIAG PASS checks=<n>`.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_tp_rx_diag is
end entity;

architecture sim of tb_tp_rx_diag is
  constant W : positive := 8;
  signal uclk, rclk, clk : std_logic := '0';
  signal running : boolean := true;
  signal urst, rst, start : std_logic := '1';
  signal herr, serr, rbuf, lck : std_logic := '0';
  signal lup : std_logic := '1';
  signal c_herr, c_lupf, c_serr, c_rbuf : unsigned(W-1 downto 0);
  signal fell, lvl : std_logic;
  -- the driver's requests and acknowledgements (toggles)
  signal u_req, u_ack, r_req, r_ack : boolean := false;
  signal n_h, n_l, n_s, n_r : natural := 0;          -- the batch to drive
  signal serr_c, serr_in, lup_c, lup_in : std_logic := '0';         -- the stim process's own serr drive (case 3)
begin
  serr_in <= serr or serr_c;
  lup_in <= lup and not lup_c;
  uclk <= not uclk after 3.1 ns when running else '0';
  rclk <= not rclk after 3.15 ns when running else '0';
  clk  <= not clk after 4 ns when running else '0';

  dut : entity work.tp_rx_diag
    generic map(W => W)
    port map(uclk => uclk, urst => urst, herr => herr, serr => serr_in, lup => lup_in, rbuf => rbuf,
             clk => clk, rst => rst, start => start,
             c_herr => c_herr, c_lupf => c_lupf, c_serr => c_serr, c_rbuf => c_rbuf);
  lf : entity work.tp_lock_flag
    port map(clk => clk, rst => rst, start => start, lck => lck, fell => fell, lvl => lvl);

  -- uclk driver: n_h hard-error pulses (1..3 cycles wide), n_l lane_up falls (low 2..9 cycles),
  -- n_s soft-error cycles (bursts of 1..40), in that order, gaps between
  udrv : process
    variable k, bw : natural;
  begin
    wait until u_req'event;
    for i in 0 to n_h - 1 loop
      herr <= '1';
      for c in 0 to i mod 3 loop wait until rising_edge(uclk); end loop;
      herr <= '0';
      for c in 0 to 4 loop wait until rising_edge(uclk); end loop;
    end loop;
    for i in 0 to n_l - 1 loop
      lup <= '0';
      for c in 0 to 1 + i mod 8 loop wait until rising_edge(uclk); end loop;
      lup <= '1';
      for c in 0 to 3 loop wait until rising_edge(uclk); end loop;
    end loop;
    k := 0;
    while k < n_s loop
      bw := 1 + (k * 7) mod 40;
      if bw > n_s - k then bw := n_s - k; end if;
      serr <= '1';
      for c in 1 to bw loop wait until rising_edge(uclk); end loop;
      serr <= '0';
      k := k + bw;
      for c in 0 to 2 loop wait until rising_edge(uclk); end loop;
    end loop;
    u_ack <= not u_ack;
  end process;

  rdrv : process
  begin
    wait until r_req'event;
    for i in 0 to n_r - 1 loop
      rbuf <= '1';
      for c in 0 to 2 loop wait until rising_edge(rclk); end loop;
      rbuf <= '0';
      for c in 0 to 5 loop wait until rising_edge(rclk); end loop;
    end loop;
    r_ack <= not r_ack;
  end process;

  stim : process
    variable nchk, nfail : natural := 0;
    variable prev, d : natural;
    variable bad_step : natural := 0;

    procedure chk(ok : boolean; msg : string) is
    begin
      nchk := nchk + 1;
      if not ok then
        nfail := nfail + 1;
        report "TB_TP_RX_DIAG CHECK FAILED: " & msg severity error;
      end if;
    end procedure;
    procedure tick(n : natural) is
    begin
      for i in 1 to n loop wait until rising_edge(clk); end loop;
    end procedure;
    procedure batch(h, l, s, r : natural; what : string) is
    begin
      n_h <= h; n_l <= l; n_s <= s; n_r <= r;
      wait for 1 ns;
      u_req <= not u_req; r_req <= not r_req;
      wait until u_ack'event;
      if r_ack = r_req then null; else wait until r_ack'event; end if;
      tick(10);
      chk(to_integer(c_herr) = h mod 2**W, what & " herr " & integer'image(to_integer(c_herr)) & " want " & integer'image(h mod 2**W));
      chk(to_integer(c_lupf) = l mod 2**W, what & " lupf " & integer'image(to_integer(c_lupf)) & " want " & integer'image(l mod 2**W));
      chk(to_integer(c_serr) = s mod 2**W, what & " serr " & integer'image(to_integer(c_serr)) & " want " & integer'image(s mod 2**W));
      chk(to_integer(c_rbuf) = r mod 2**W, what & " rbuf " & integer'image(to_integer(c_rbuf)) & " want " & integer'image(r mod 2**W));
    end procedure;
  begin
    tick(5);
    rst <= '0'; start <= '0';
    wait until rising_edge(uclk); urst <= '0';
    tick(5);
    chk(c_herr = 0 and c_lupf = 0 and c_serr = 0 and c_rbuf = 0, "all zero after reset");

    -- 1. counts since reset
    batch(5, 7, 300, 4, "batch 1 (since reset)");
    -- 2. start re-bases; a second batch reads its own counts
    wait until rising_edge(clk); start <= '1'; wait until rising_edge(clk); start <= '0';
    tick(6);
    chk(c_herr = 0 and c_lupf = 0 and c_serr = 0 and c_rbuf = 0, "all zero after start");
    batch(3, 11, 123, 6, "batch 2 (after start)");
    -- a fall is counted when the lane goes DOWN, not when it comes back
    lup_c <= '1'; tick(8);
    chk(to_integer(c_lupf) = 12, "lane held down: lupf " & integer'image(to_integer(c_lupf)) & " want 12 (counted at the fall)");
    lup_c <= '0'; tick(8);
    chk(to_integer(c_lupf) = 12, "lane back up: lupf " & integer'image(to_integer(c_lupf)) & " want 12 (no count at the rise)");
    -- a second start, then a batch that wraps serr from a non-zero base
    wait until rising_edge(clk); start <= '1'; wait until rising_edge(clk); start <= '0';
    tick(6);
    batch(1, 2, 517, 1, "batch 3 (after a second start, serr wraps twice)");

    -- 3. continuous serr: every clk sample steps by 0..2
    wait until rising_edge(uclk); serr_c <= '1';
    tick(4);
    prev := to_integer(c_serr);
    for i in 1 to 600 loop
      wait until rising_edge(clk);
      d := (to_integer(c_serr) - prev) mod 2**W;
      if d > 2 then bad_step := bad_step + 1; end if;
      prev := to_integer(c_serr);
    end loop;
    wait until rising_edge(uclk); serr_c <= '0';
    chk(bad_step = 0, "continuous soft errors: " & integer'image(bad_step) & " clk samples stepped by more than 2");

    -- 4. the lock flag
    lck <= '1'; tick(6);
    chk(lvl = '1' and fell = '0', "lock flag: locked, not fallen");
    lck <= '0'; wait for 30 ns; lck <= '1'; tick(6);
    chk(fell = '1' and lvl = '1', "lock flag: a 30 ns drop sets fell, level back to 1");
    wait until rising_edge(clk); start <= '1'; wait until rising_edge(clk); start <= '0';
    tick(2);
    chk(fell = '0', "lock flag: start clears fell");
    lck <= '0'; tick(6);
    chk(fell = '1' and lvl = '0', "lock flag: a fall after start sets it, level 0");
    wait until rising_edge(clk); rst <= '1'; wait until rising_edge(clk); rst <= '0';
    tick(1);
    chk(fell = '0', "lock flag: rst clears fell");

    if nfail = 0 and nchk >= 20 then
      report "TB_TP_RX_DIAG PASS checks=" & integer'image(nchk) severity note;
    else
      report "TB_TP_RX_DIAG FAIL checks=" & integer'image(nchk) & " failed=" & integer'image(nfail)
        severity failure;
    end if;
    running <= false;
    wait;
  end process;
end architecture;
