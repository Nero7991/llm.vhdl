-- sim/tb_gdn_job_seq_bg.vhd -- rtl/gdn_job_seq.vhd with BG (the B background state movers,
-- plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 1; addendum
-- docs/superpowers/specs/2026-12-02-jc-n2-b-movers-design.md sections 2-4).
--
-- THE ORACLE IS A VERSIONED MODEL OF THE STATE, NOT THE DUT'S TAG.  Each layer's HBM image
-- carries a version; the resident buffer carries (layer, version, loaded-without-error).  A
-- run of layer L must find the resident buffer holding L at the image's LATEST version, loaded
-- without error; the run then bumps the resident version (it computed a new state), the save
-- writes it back.  So a prefetch of the wrong layer that the DUT believed (a tag lie), a run on
-- a buffer a failed load filled, a save to the wrong address, a load that overwrote the buffer
-- before its save, all fail the RUN CHECK, whatever the DUT's own bookkeeping says.  The DUT's
-- outcome port is only counted (hits, misses, colds) and checked against the schedule's
-- expectation, which is what catches a lever that silently stopped prefetching.
--
-- WHAT ELSE IS CHECKED, each against the model:
--   * every start gets exactly one `done`, coincident with job_busy's fall, and only after the
--     job's whole conv refill (QKVN/CONV_LANES writes) has been written: the adapter overwrites
--     the qkv column the refill reads as soon as it sees the done;
--   * `busy` is high whenever a save is OWED (a job finished, its save not yet done by the
--     model store) or the model store is busy: D's token-end drain reads it, so a one-cycle hole
--     at the job-to-save seam is a token released with a save in flight;
--   * `ss_layer` is constant from a transfer's start to its done (the store forms the address
--     from it on the far side of a clock crossing);
--   * the conv refill writes only while the model store is idle (gdn_state_store's guard);
--   * nothing starts a store transfer while the model store is busy.
--
-- THE SCHEDULE.  NTOK tokens of LAYERS layers, `inval` pulsed before each token's first start
-- once `busy` is low (what gdn_bsplit's bq does when it applies the token advance, after D's
-- drain), random gaps between jobs including gaps SHORTER than the background (so starts are
-- held behind a save and behind a prefetch), random store latencies.  Clean schedule: no
-- prefetch in token 0 (`seen` is empty), then every layer but the first of each token hits:
-- (NTOK-1)*(LAYERS-1) hits.  WRONG: the order 0,2,1,3 (misses or skipped prefetches, values
-- right).  ERR_PF = n: the n-th load the model performs (counting from 1) returns an error with
-- a corrupt buffer; the error is sticky as in the real store, so no tag may be set from then on
-- and no run may see that buffer.
--
-- BGM false runs the same schedule on the sequencer without BG: no hits, a load and a save in
-- every job window (the control).
--
-- COUNTED IN VARIABLES.  NO HARDWARE.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_gdn_job_seq_bg is
  generic(
    BGM    : boolean := true;
    WRONG  : boolean := false;
    ERR_PF : integer := -1;
    NTOK   : positive := 4;
    SEED   : positive := 4321
  );
end entity;

architecture sim of tb_gdn_job_seq_bg is
  constant VAL_HEADS  : positive := 4;
  constant DIM        : positive := 8;
  constant KEY_HEADS  : positive := 2;
  constant KCONV      : positive := 4;
  constant CONV_LANES : positive := 2;
  constant LAYERS     : positive := 4;
  constant NG_V       : positive := (VAL_HEADS*DIM)/CONV_LANES;
  constant NG         : positive := (2*KEY_HEADS*DIM + VAL_HEADS*DIM)/CONV_LANES;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';

  signal start : std_logic := '0';
  signal layer : integer range 0 to LAYERS-1 := 0;
  signal busy, done, err, job_busy, taken : std_logic;
  signal inval : std_logic := '0';
  signal outcome : std_logic_vector(1 downto 0);

  signal ss_load_start, ss_save_start : std_logic;
  signal ss_layer : integer range 0 to LAYERS-1;
  signal ss_done  : std_logic := '0';
  signal ss_err   : std_logic := '0';

  signal cvw_en   : std_logic;
  signal cvw_seg  : integer range 0 to 2;
  signal cvw_grp  : natural range 0 to NG_V-1;
  signal cvw_data : std_logic_vector(CONV_LANES*16-1 downto 0);

  signal b_start : std_logic;
  signal b_busy  : std_logic := '0';

  signal q_seg  : integer range 0 to 2;
  signal q_grp  : natural range 0 to NG_V-1;
  signal q_data : std_logic_vector(CONV_LANES*16-1 downto 0) := (others => '0');

  -- the model's state, written by the store and block processes only (one driver each)
  type nat_arr is array (0 to LAYERS-1) of natural;
  signal m_busy   : std_logic := '0';
  signal m_sv_done_n : natural := 0;    -- saves the model completed
  signal m_runs_n    : natural := 0;    -- runs the block model completed
  signal m_fail_s, m_fail_b : natural := 0;
  -- the resident buffer, owned by the store process; the block process asks it to bump the
  -- version through a request toggle (one driver per signal)
  signal r_layer : integer := -1;
  signal r_ver   : natural := 0;
  signal r_bad   : boolean := false;
  signal hbm_ver : nat_arr := (others => 0);
  signal bump_req : std_logic := '0';

  signal done_n, start_n : natural := 0;
  signal n_cvw : natural := 0;          -- refill writes since the last start (counter process)
  signal fail_d : natural := 0;
  signal fin    : boolean := false;
  signal cyc : natural := 0;

  -- the ZX81 generator (st*75 + 74 mod 65537), one state per process (no shared variables)
  procedure rnd(variable st : inout natural; lo, hi : natural; variable r : out natural) is
  begin
    st := (st * 75 + 74) mod 65537;
    r  := lo + st mod (hi - lo + 1);
  end procedure;
begin
  clk <= not clk after 5 ns;

  dut : entity work.gdn_job_seq
    generic map(VAL_HEADS => VAL_HEADS, DIM => DIM, KEY_HEADS => KEY_HEADS,
                KCONV => KCONV, CONV_LANES => CONV_LANES, LAYERS => LAYERS, BG => BGM)
    port map(clk => clk, rst => rst,
             start => start, layer => layer,
             busy => busy, done => done, err => err,
             job_busy => job_busy, inval => inval, outcome => outcome, taken => taken,
             ss_load_start => ss_load_start, ss_save_start => ss_save_start,
             ss_layer => ss_layer, ss_done => ss_done, ss_err => ss_err,
             cvw_en => cvw_en, cvw_seg => cvw_seg, cvw_grp => cvw_grp,
             cvw_data => cvw_data,
             b_start => b_start, b_busy => b_busy,
             q_seg => q_seg, q_grp => q_grp, q_data => q_data);

  qsrc : process(clk) is
  begin
    if rising_edge(clk) then
      q_data <= std_logic_vector(to_unsigned(q_seg*1000 + q_grp, CONV_LANES*16));
    end if;
  end process;

  -- ---- the versioned store model ----------------------------------------------------
  store : process(clk) is
    variable cnt : natural := 0;
    variable op_load : boolean := false;
    variable lay : integer := 0;
    variable sd : natural := SEED;
    variable r : natural;
    variable nld : natural := 0;
    variable f : natural := 0;
    variable bump_seen : std_logic := '0';
    variable rv : natural;
  begin
    if rising_edge(clk) then
      cyc <= cyc + 1;
      ss_done <= '0';
      if rst = '1' then
        m_busy <= '0'; cnt := 0; ss_err <= '0';
      else
        -- the block's version bump (a run computed a new state into the buffer)
        if bump_req /= bump_seen then
          bump_seen := bump_req;
          r_ver <= r_ver + 1;
        end if;
        if ss_load_start = '1' or ss_save_start = '1' then
          if m_busy = '1' or cnt > 0 then
            f := f + 1;
            report "FAIL: a store transfer started while the model store was busy" severity error;
          end if;
          op_load := ss_load_start = '1';
          lay := ss_layer;
          rnd(sd, 3, 45, r);
          cnt := r;
          m_busy <= '1';
        elsif cnt > 0 then
          -- H9: the transfer's address is held from its start to its done
          if ss_layer /= lay then
            f := f + 1;
            report "FAIL: ss_layer moved from " & integer'image(lay) & " to "
                 & integer'image(ss_layer) & " during a transfer" severity error;
          end if;
          cnt := cnt - 1;
          if cnt = 0 then
            m_busy  <= '0';
            ss_done <= '1';
            if op_load then
              nld := nld + 1;
              r_layer <= lay;
              r_ver   <= hbm_ver(lay);
              r_bad   <= false;
              if ERR_PF > 0 and nld = ERR_PF then
                ss_err <= '1';           -- sticky, as gdn_state_store's
                r_bad  <= true;
              end if;
            else
              if r_layer /= lay then
                f := f + 1;
                report "FAIL: a save of layer " & integer'image(lay)
                     & " while the buffer holds layer " & integer'image(r_layer) severity error;
              end if;
              rv := r_ver;
              if bump_req /= bump_seen then rv := rv + 1; end if;
              hbm_ver(lay) <= rv;
              m_sv_done_n <= m_sv_done_n + 1;
            end if;
          end if;
        end if;
      end if;
      m_fail_s <= f;
    end if;
  end process;

  -- ---- the block model: the RUN CHECK ---------------------------------------------------
  blk : process(clk) is
    variable ph : natural := 0;     -- 0 idle, 1 armed, 2 running
    variable cnt : natural := 0;
    variable f : natural := 0;
    variable sd : natural := SEED + 99;
    variable r : natural;
    variable nr : natural := 0;
  begin
    if rising_edge(clk) then
      if rst = '1' then
        ph := 0; b_busy <= '0';
      else
        if b_start = '1' then
          -- the run starts: the buffer must hold THIS job's layer, at the latest version, from
          -- a load that did not fail, and the store must be idle
          if r_layer /= layer or r_ver /= hbm_ver(layer) or r_bad or m_busy = '1' then
            f := f + 1;
            report "FAIL: RUN CHECK layer " & integer'image(layer) & " found buffer layer "
                 & integer'image(r_layer) & " ver " & integer'image(r_ver) & " (image "
                 & integer'image(hbm_ver(layer)) & ") bad " & boolean'image(r_bad)
                 & " store busy " & std_logic'image(m_busy) severity error;
          end if;
          rnd(sd, 0, 4, r);
          cnt := r; ph := 1;
        elsif ph = 1 then
          if cnt = 0 then b_busy <= '1'; rnd(sd, 5, 30, r); cnt := r; ph := 2;
          else cnt := cnt - 1; end if;
        elsif ph = 2 then
          if cnt = 0 then
            b_busy <= '0'; ph := 0; nr := nr + 1;
            bump_req <= not bump_req;
          else cnt := cnt - 1; end if;
        end if;
        if cvw_en = '1' and m_busy = '1' then
          f := f + 1;
          report "FAIL: a conv refill write while the store is busy" severity error;
        end if;
      end if;
      m_fail_b <= f;
      m_runs_n <= nr;
    end if;
  end process;

  -- ---- refill writes per job ---------------------------------------------------------------
  cvwc : process(clk) is
    variable n : natural := 0;
  begin
    if rising_edge(clk) then
      if start = '1' then n := 0; end if;
      if cvw_en = '1' then n := n + 1; end if;
      n_cvw <= n;
    end if;
  end process;

  -- ---- the drain invariant: busy covers every owed save and every store transfer ------
  drain : process(clk) is
    variable owed : integer := 0;
    variable f : natural := 0;
    variable prev_sv : natural := 0;
  begin
    if rising_edge(clk) then
      if rst = '0' then
        if done = '1' then owed := owed + 1; end if;
        if m_sv_done_n /= prev_sv then owed := owed - 1; prev_sv := m_sv_done_n; end if;
        if (owed > 0 or m_busy = '1') and busy = '0' then
          f := f + 1;
          report "FAIL: busy low with a save owed (" & integer'image(owed)
               & ") or the store busy (" & std_logic'image(m_busy) & ")" severity error;
        end if;
      end if;
      fail_d <= f;
    end if;
  end process;

  -- ---- the driver ------------------------------------------------------------------------
  drv : process is
    variable sd : natural := SEED + 7;
    variable r, gap : natural;
    variable fl : natural := 0;
    variable nd, ns : natural := 0;
    variable h, m, c : natural := 0;
    variable lay : integer;
    variable chk_n : natural := 0;
    type ord_t is array (0 to LAYERS-1) of integer;
    constant ORD_A : ord_t := (0, 1, 2, 3);
    constant ORD_W : ord_t := (0, 2, 1, 3);
    variable wait_n : natural;
  begin
    rst <= '1';
    for i in 0 to 9 loop wait until rising_edge(clk); end loop;
    rst <= '0';
    for i in 0 to 9 loop wait until rising_edge(clk); end loop;
    for t in 0 to NTOK-1 loop
      -- the token boundary: D drained (busy low), then the advance clears the tag
      wait_n := 0;
      while busy = '1' loop wait until rising_edge(clk); wait_n := wait_n + 1; end loop;
      if t > 0 then
        inval <= '1'; wait until rising_edge(clk); inval <= '0';
      end if;
      for li in 0 to LAYERS-1 loop
        if WRONG then lay := ORD_W(li); else lay := ORD_A(li); end if;
        rnd(sd, 0, 90, gap);
        for i in 1 to gap loop wait until rising_edge(clk); end loop;
        layer <= lay;
        start <= '1'; wait until rising_edge(clk); start <= '0';
        ns := ns + 1;
        -- job_busy rises the cycle after the start
        wait until rising_edge(clk);
        chk_n := chk_n + 1;
        if job_busy /= '1' then
          fl := fl + 1; report "FAIL: job_busy did not rise after start" severity error;
        end if;
        -- the class is registered with `taken`, which comes once the background is idle (it
        -- may already be up: a start into an idle sequencer is taken on its own edge)
        while taken /= '1' loop
          wait until rising_edge(clk);
        end loop;
        case outcome is
          when "01" => h := h + 1;
          when "10" => m := m + 1;
          when others => c := c + 1;
        end case;
        -- the job's done: one pulse, with job_busy falling
        loop
          wait until rising_edge(clk);
          exit when done = '1';
        end loop;
        nd := nd + 1;
        chk_n := chk_n + 1;
        if job_busy /= '0' then
          fl := fl + 1; report "FAIL: done without job_busy's fall" severity error;
        end if;
        chk_n := chk_n + 1;
        if n_cvw /= NG then
          fl := fl + 1;
          report "FAIL: done after " & integer'image(n_cvw) & " of " & integer'image(NG)
               & " refill writes" severity error;
        end if;
        layer <= (lay + 3) mod LAYERS;   -- the live input moves at once (H9's bait)
      end loop;
    end loop;
    while busy = '1' loop wait until rising_edge(clk); end loop;
    for i in 0 to 20 loop wait until rising_edge(clk); end loop;

    -- the account
    report "tb_gdn_job_seq_bg: BG " & boolean'image(BGM) & " WRONG " & boolean'image(WRONG)
         & " ERR_PF " & integer'image(ERR_PF)
         & " starts " & integer'image(ns) & " dones " & integer'image(nd)
         & " runs " & integer'image(m_runs_n) & " saves " & integer'image(m_sv_done_n)
         & " hits " & integer'image(h) & " misses " & integer'image(m) & " colds " & integer'image(c)
         & " fails store/block/drain/driver " & integer'image(m_fail_s) & "/"
         & integer'image(m_fail_b) & "/" & integer'image(fail_d) & "/" & integer'image(fl);
    chk_n := chk_n + 1;
    if nd /= ns or m_runs_n /= ns or m_sv_done_n /= ns then
      fl := fl + 1; report "FAIL: starts, dones, runs and saves disagree" severity error;
    end if;
    chk_n := chk_n + 1;
    if not BGM then
      if h /= 0 or m /= 0 then fl := fl + 1; report "FAIL: hits or misses without BG" severity error; end if;
    elsif ERR_PF > 0 then
      null;   -- after a sticky error no tag may be set; the run check is the oracle
    elsif not WRONG then
      if h /= (NTOK-1)*(LAYERS-1) or m /= 0 then
        fl := fl + 1;
        report "FAIL: hits " & integer'image(h) & " misses " & integer'image(m) & ", want "
             & integer'image((NTOK-1)*(LAYERS-1)) & " and 0" severity error;
      end if;
    else
      if h + m + c /= ns then fl := fl + 1; report "FAIL: class count" severity error; end if;
    end if;
    if ERR_PF > 0 then
      chk_n := chk_n + 1;
      if err /= '1' and ss_err /= '1' then
        fl := fl + 1; report "FAIL: the injected store error vanished" severity error;
      end if;
    end if;
    if fl = 0 and m_fail_s = 0 and m_fail_b = 0 and fail_d = 0 then
      report "tb_gdn_job_seq_bg RESULT: PASS (" & integer'image(chk_n) & " schedule checks, "
           & integer'image(ns) & " run checks)";
    else
      report "tb_gdn_job_seq_bg RESULT: FAIL" severity failure;
    end if;
    fin <= true;
    wait;
  end process;
end architecture;
