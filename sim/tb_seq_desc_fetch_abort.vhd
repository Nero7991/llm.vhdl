-- sim/tb_seq_desc_fetch_abort.vhd -- gate row for rtl/seq_desc_fetch.vhd's abort recovery and its TP
-- watchdog (jccard_tp3h, 2026-12-07; docs/superpowers/specs/2026-12-07-jc-tp3h-link-diagnostics.md
-- section 5).  SILICON: after a sequencer WDOG during a TP exchange plus a host ABORT, neither die
-- issued step 0 again until a reprogram: the abort path never acked the unit in flight, which held
-- its `done` (until-ack) forever, and S_ISSUE waits for that unit's done to drop.
--
-- One walker over sim/seq_tbl_pkg's table, WDOG_LIMIT = 300, WDOG_TP = 3000, five unit models whose
-- `done` is a level held until `u_ack` (the required discipline) and that refuse to be started while
-- they hold a job.  Tokens, in order; every token marked CLEAN must end with err 0 and steps_done =
-- the table length (the recovery's oracle: the walker's own counting identity):
--   T0 clean
--   T1 the unit of step 7 finishes 1000 cycles after its start (past S_WAIT's and S_ABORT's windows,
--      300 + 300) and the host ABORTs 100 cycles into the hang: ERR_WDOG at step 7; then CLEAN T2
--   T3 step 7 finishes 450 cycles after its start (inside S_ABORT's window): ERR_WDOG; then CLEAN T4
--   T5 step 11 never finishes on its own: ERR_WDOG at 11; the bench then releases it (the stand-in
--      for llama_top's TP flush); then CLEAN T6
--   T7 step 9 waits on the peer (wait_tp high while it is live) for 1500 cycles, > WDOG_LIMIT and
--      < WDOG_TP: CLEAN (no WDOG)
--   T8 step 9 waits on the peer for 5000 cycles, > WDOG_TP: ERR_WDOG at 9 (the bound still exists);
--      then CLEAN T9
-- Always: no u_ack reaches a unit that is not holding done, no start reaches a unit holding a job.
-- Verdict: `TB_SEQ_DESC_FETCH_ABORT PASS checks=<n>`.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.model_cfg_pkg.all;
use work.seq_tbl_pkg.all;

entity tb_seq_desc_fetch_abort is
end entity;

architecture sim of tb_seq_desc_fetch_abort is
  constant EPOCH_W : positive := 4;
  constant NUNIT   : positive := 5;
  constant STEP_W  : positive := 11;
  constant WDL     : positive := 300;
  constant WDT     : positive := 3000;
  constant TBL     : tbl_t := build_table;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal running : boolean := true;

  signal go, abort, busy, tok_done, tok_ack, err : std_logic := '0';
  signal tbl_len_s : unsigned(STEP_W-1 downto 0) := to_unsigned(TBL_STEPS, STEP_W);
  signal err_code  : std_logic_vector(3 downto 0);
  signal err_step, steps_done : unsigned(STEP_W-1 downto 0);
  signal d_raddr  : unsigned(15 downto 0);
  signal d_ren    : std_logic;
  signal d_rdata  : std_logic_vector(63 downto 0) := (others => '0');
  signal d_rvalid : std_logic := '0';
  signal job_valid, job_issue : std_logic;
  signal job_epoch : unsigned(EPOCH_W-1 downto 0);
  signal job_unit  : unsigned(2 downto 0);
  signal job_step  : unsigned(STEP_W-1 downto 0);
  signal chk_req   : std_logic;
  signal u_start, u_ready, u_done, u_ack, u_err : std_logic_vector(NUNIT-1 downto 0);
  signal u_done_epoch : std_logic_vector(NUNIT*EPOCH_W-1 downto 0);
  signal wait_tp : std_logic := '0';

  -- the scenario of the token being run (set by `main` before each go)
  signal sc_step : integer := -1;          -- the special step
  signal sc_lat  : integer := 0;           -- its latency; -1 = until `release`
  signal sc_tp   : boolean := false;       -- wait_tp while it is live
  signal rel_n : std_logic := '0';
  type nat_arr is array (0 to NUNIT-1) of natural;
  signal n_badack, n_badstart : nat_arr := (others => 0);
begin
  clk <= not clk after 0.5 ns when running else '0';

  dut : entity work.seq_desc_fetch
    generic map(NREG => NREGION, EPOCH_W => EPOCH_W, NUNIT => NUNIT, NSUB_MAX => 64, STEP_W => STEP_W,
                WDOG_LIMIT => WDL, WDOG_TP => WDT, STRICT_PROTO => false)
    port map(
      clk => clk, rst => rst, go => go, tbl_len => tbl_len_s, abort => abort,
      busy => busy, tok_done => tok_done, tok_ack => tok_ack,
      err => err, err_code => err_code, err_step => err_step, steps_done => steps_done,
      d_raddr => d_raddr, d_ren => d_ren, d_rdata => d_rdata, d_rvalid => d_rvalid,
      job_valid => job_valid, job_issue => job_issue, job_cmp => open,
      job_epoch => job_epoch, job_unit => job_unit, job_opcode => open,
      job_flags => open, job_src => open, job_src2 => open, job_dst => open, job_dst_off => open,
      job_n_rows => open, job_n_cols => open, job_w_exp => open, job_out_shift => open,
      job_out_mode => open, job_ordinal => open, job_const_base => open, job_const_exp => open,
      job_step => job_step,
      chk_req => chk_req, chk_bad => '0', chk_code => x"0",
      chk_opcode => open, chk_src => open, chk_dst => open, chk_dst_off => open, chk_n_rows => open,
      u_start => u_start, u_ready => u_ready, u_done => u_done, u_ack => u_ack, u_err => u_err,
      u_done_epoch => u_done_epoch, end_req => open, wait_tp => wait_tp);

  -- the TP wait: high while the special step is live in a TP scenario
  wait_tp <= '1' when sc_tp and job_valid = '1' and to_integer(job_step) = sc_step else '0';

  -- descriptor memory, one cycle
  uram : process(clk) is
  begin
    if rising_edge(clk) then
      d_rvalid <= d_ren;
      if d_ren = '1' and to_integer(d_raddr) < TBL_WORDS then
        d_rdata <= TBL(to_integer(d_raddr));
      end if;
    end if;
  end process;

  gu : for u in 0 to NUNIT-1 generate
    signal have, dn, rdy : std_logic := '0';
    signal lat : integer := 0;
    signal ep : unsigned(EPOCH_W-1 downto 0) := (others => '0');
    signal gap : natural := 0;
  begin
    u_ready(u) <= rdy and not have;
    u_done(u) <= dn;
    u_err(u) <= '0';
    u_done_epoch((u+1)*EPOCH_W-1 downto u*EPOCH_W) <= std_logic_vector(ep);
    p : process(clk) is
    begin
      if rising_edge(clk) then
        if rst = '1' then
          have <= '0'; dn <= '0'; rdy <= '1'; lat <= 0; gap <= 0;
        else
          if u_ack(u) = '1' and dn = '0' then
            n_badack(u) <= n_badack(u) + 1;
            report "tb_seq_desc_fetch_abort: u_ack to unit " & integer'image(u) & " which holds no done"
              severity error;
          end if;
          if job_issue = '1' and to_integer(job_unit) = u then
            if have = '1' or dn = '1' then
              n_badstart(u) <= n_badstart(u) + 1;
              report "tb_seq_desc_fetch_abort: unit " & integer'image(u) & " started while it holds a job"
                severity error;
            end if;
            have <= '1'; ep <= job_epoch;
            if to_integer(job_step) = sc_step then lat <= sc_lat; else lat <= 20 + 3 * u; end if;
          elsif have = '1' and dn = '0' then
            if lat > 0 then
              lat <= lat - 1;
            elsif lat = 0 or rel_n = '1' then
              dn <= '1';
            end if;
          end if;
          if dn = '1' and u_ack(u) = '1' then
            dn <= '0'; have <= '0'; rdy <= '0'; gap <= 2;
          end if;
          if rdy = '0' and have = '0' and dn = '0' then
            if gap > 0 then gap <= gap - 1; else rdy <= '1'; end if;
          end if;
        end if;
      end if;
    end process;
  end generate;

  main : process is
    variable nchk, nfail : natural := 0;
    variable t0 : natural;
    procedure chk(ok : boolean; msg : string) is
    begin
      nchk := nchk + 1;
      if not ok then
        nfail := nfail + 1;
        report "TB_SEQ_DESC_FETCH_ABORT CHECK FAILED: " & msg severity error;
      end if;
    end procedure;
    procedure tick(n : natural) is
    begin
      for i in 1 to n loop wait until rising_edge(clk); end loop;
    end procedure;
    -- one token; abort_after >= 0: a host ABORT that many cycles after the special step goes live
    procedure token(name : string; step, lat : integer; tp : boolean; abort_after : integer;
                    want_err : boolean; want_step : integer) is
      variable k : natural := 0;
    begin
      sc_step <= step; sc_lat <= lat; sc_tp <= tp;
      tick(1);
      go <= '1'; tick(1); go <= '0';
      if abort_after >= 0 then
        while not (job_valid = '1' and to_integer(job_step) = step) loop tick(1); end loop;
        tick(abort_after);
        abort <= '1'; tick(1); abort <= '0';
      end if;
      while tok_done = '0' and k < 4000000 loop tick(1); k := k + 1; end loop;
      chk(tok_done = '1', name & ": the token ended (not wedged)");
      if want_err then
        chk(err = '1' and err_code = x"4" and to_integer(err_step) = want_step,
            name & ": ERR_WDOG at step " & integer'image(want_step) & " (err " & std_logic'image(err)
            & " code " & integer'image(to_integer(unsigned(err_code))) & " step "
            & integer'image(to_integer(err_step)) & ")");
      else
        chk(err = '0' and to_integer(steps_done) = TBL_STEPS,
            name & ": CLEAN (err " & std_logic'image(err) & " code "
            & integer'image(to_integer(unsigned(err_code))) & " steps_done "
            & integer'image(to_integer(steps_done)) & " of " & integer'image(TBL_STEPS) & ")");
      end if;
      tok_ack <= '1'; tick(1); tok_ack <= '0'; tick(2);
      sc_step <= -1; sc_tp <= false;
    end procedure;
  begin
    tick(10); rst <= '0'; tick(2);

    token("T0", -1, 0, false, -1, false, 0);
    token("T1 late past both windows, host ABORT in the hang", 7, 1000, false, 100, true, 7);
    tick(1200);                                 -- the late completion lands, the orphan is acked
    chk(u_done = "00000", "T1: no unit still holds done after the late completion");
    token("T2 after T1", -1, 0, false, -1, false, 0);
    token("T3 late inside S_ABORT's window", 7, 450, false, -1, true, 7);
    tick(10);
    chk(u_done = "00000", "T3: the done that ended S_ABORT was acked");
    token("T4 after T3", -1, 0, false, -1, false, 0);
    token("T5 never on its own", 11, -1, false, -1, true, 11);
    tick(50);
    chk(u_done = "00000", "T5: nothing holds done before the release");
    rel_n <= '1'; tick(1); rel_n <= '0'; tick(20);
    chk(u_done = "00000", "T5: the released unit's done was acked");
    token("T6 after T5", -1, 0, false, -1, false, 0);
    token("T7 TP wait 1500 > WDOG_LIMIT, < WDOG_TP", 9, 1500, true, -1, false, 0);
    token("T8 TP wait 5000 > WDOG_TP", 9, 5000, true, -1, true, 9);
    tick(5200);
    token("T9 after T8", -1, 0, false, -1, false, 0);

    chk(n_badack = (n_badack'range => 0), "no u_ack to a unit holding no done");
    chk(n_badstart = (n_badstart'range => 0), "no start into a unit holding a job");
    if nfail = 0 and nchk >= 18 then
      report "TB_SEQ_DESC_FETCH_ABORT PASS checks=" & integer'image(nchk) severity note;
    else
      report "TB_SEQ_DESC_FETCH_ABORT FAIL checks=" & integer'image(nchk) & " failed=" & integer'image(nfail)
        severity failure;
    end if;
    running <= false;
    wait;
  end process;
end architecture;
