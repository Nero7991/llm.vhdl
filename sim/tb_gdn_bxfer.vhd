-- sim/tb_gdn_bxfer.vhd -- rtl/gdn_bxfer.vhd with two INDEPENDENT clocks (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 3.3, Review Focus 1).
-- APS/BPS are the aclk_a and bclk periods in ps, each clock from its own `after` (never a
-- divided clock, which lags a delta); BOFF delays bclk's first edge.  The wrappers sweep
-- 450/225 phase-aligned, 450/200, a 450/224.97 drift, and bclk faster than aclk.
--   LOAD: a mover model offers beats of tags 0..3 (counts NB0..NB3, odd ones end in a half
--         word), RREADY registered from mw_room exactly as gdn_state_axi's WIDE load
--         registers rrd_q; a store model takes words with lw_ready stalls and checks every
--         beat's tag, index and value.
--   SAVE: a store model pushes the same tags' words while sw_room; a mover model requests
--         beats while mr_avail with gdn_state_axi's WIDE save cadence (mr_en registered, the
--         beat sampled two edges after it was raised) and checks every beat.
-- FULL FILL (pre-flight ruling P11).  Each FIFO is driven to its guard and HELD there: the
-- reader stalls for long windows (load: 160 of every 512 bclk cycles; save: 300 of every
-- 1024 aclk cycles) while the writer runs at its full rate (the load mover sends a beat on
-- every RREADY edge in the first half of each 512 aclk cycles, 7 in 8 in the second half).
-- Coverage is ASSERTED: mw_room and sw_room must each stay low for at least 16 consecutive
-- writer cycles (the FIFO sat at the guard's plateau, the worst case the guard allows), and
-- mr_avail must fall AFTER IT WAS FIRST SEEN HIGH AND WHILE SAVE BEATS STILL REMAIN (fix
-- round 1, I1): counting from reset, as the first cut did, only proves reset happened --
-- avail is '0' before the queue has ever been fed, at every ratio, so that count alone
-- cannot fail.  AVAIL_FALLS (default true) turns this assertion off for a ratio where the
-- aclk mover genuinely drains the queue no faster than bclk can refill it, so it is never
-- seen empty; tb_gdn_bxfer_rfast.vhd sets it false and the PASS line says why.  The PASS
-- line reports the most beats ever inside each crossing.
-- RELAXED (the attribution control of sim/mutants/b_bxfer_attr.json): neither reader stalls,
-- the load mover sends on every other edge only, the save store pushes 1 word in 3, and the
-- save mover never requests on two consecutive edges, so neither FIFO reaches its guard and
-- no request is ever in flight unseen; the bench then ASSERTS that mw_room and sw_room never
-- fell (after reset), so a guard mutant cannot act and must PASS.
-- RESETS (ruling P5): each FIFO's read side leaves reset after its write side.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;

entity tb_gdn_bxfer is
  generic(APS : natural := 2222; BPS : natural := 4444; BOFF : natural := 0;
          NB0 : positive := 400; NB1 : positive := 7; NB2 : positive := 33; NB3 : positive := 20;
          DEPTH : positive := 16; RELAXED : boolean := false;
          AVAIL_FALLS : boolean := true);  -- false: this ratio never empties the save queue
end entity;

architecture sim of tb_gdn_bxfer is
  constant DW : positive := 256;
  type nb_t is array (0 to 3) of natural;
  constant NBS : nb_t := (NB0, NB1, NB2, NB3);
  signal aclk, bclk : std_logic := '0';
  signal load_wrst, load_rrst, save_wrst, save_rrst : std_logic := '1';
  signal running : boolean := true;
  signal mw_en, mw_last, mw_room, mr_avail, mr_en : std_logic := '0';
  signal mw_tag : natural range 0 to 3 := 0;
  signal mw_data, mr_data : std_logic_vector(DW-1 downto 0) := (others => '0');
  signal lw_valid, lw_half, lw_ready, sw_valid, sw_half, sw_room : std_logic := '0';
  signal lw_tag, sw_tag : natural range 0 to 3 := 0;
  signal lw_data, sw_data : std_logic_vector(2*DW-1 downto 0) := (others => '0');
  signal ld_done, sv_done : boolean := false;
  signal room_low, avail_low, sroom_low : natural := 0;
  signal room_run, sroom_run : natural := 0;          -- longest run of the guard held low
  signal ld_n, sv_n : natural := 0;
  -- beats inside each crossing: sent by its writer model minus taken by its reader model
  signal ld_sent, sv_sent : natural := 0;
  signal ld_occ, sv_occ : natural := 0;               -- the most ever

  function beat(t, i : natural) return std_logic_vector is
    variable v : std_logic_vector(DW-1 downto 0);
  begin
    for k in 0 to DW/32-1 loop
      v(k*32+31 downto k*32) := std_logic_vector(to_unsigned((t*65536 + i*97 + k*7919) mod 2**30, 32));
    end loop;
    return v;
  end function;
  -- a small LCG for stall patterns, one per process
  function lcg(x : natural) return natural is
  begin return (x * 1103 + 12345) mod 65536; end function;
  -- the reason the avail-fall check is skipped (I1), or empty when it is not
  function avnote(skip : boolean) return string is
  begin
    if skip then
      return " (avail-fall check skipped: AVAIL_FALLS false, this ratio cannot empty "
           & "the save queue)";
    else
      return "";
    end if;
  end function;
begin
  aclk <= not aclk after (APS/2) * 1 ps when running else '0';
  bclkg : process
  begin
    wait for BOFF * 1 ps;
    while running loop
      bclk <= '1'; wait for (BPS/2) * 1 ps;
      bclk <= '0'; wait for (BPS - BPS/2) * 1 ps;
    end loop;
    wait;
  end process;
  -- each FIFO's read side leaves reset after its write side (ruling P5, R29)
  load_wrst <= '0' after 20 ns;
  load_rrst <= '0' after 40 ns;
  save_wrst <= '0' after 20 ns;
  save_rrst <= '0' after 40 ns;

  dut : entity work.gdn_bxfer
    generic map(AXI_DW => DW, DEPTH => DEPTH, REPORT_LVL => true)
    port map(aclk => aclk, load_wrst => load_wrst, save_rrst => save_rrst,
             mw_en => mw_en, mw_tag => mw_tag, mw_last => mw_last,
             mw_data => mw_data, mw_room => mw_room, mr_avail => mr_avail, mr_en => mr_en,
             mr_data => mr_data, bclk => bclk, load_rrst => load_rrst, save_wrst => save_wrst,
             lw_valid => lw_valid,
             lw_tag => lw_tag, lw_half => lw_half, lw_data => lw_data, lw_ready => lw_ready,
             sw_valid => sw_valid, sw_tag => sw_tag, sw_half => sw_half, sw_data => sw_data,
             sw_room => sw_room);

  -- ---- LOAD: the mover (aclk) -------------------------------------------
  mover_ld : process(aclk)
    variable t, i, cyc, run, sent : natural := 0;
    variable rrd : std_logic := '0';
    variable r : natural := 7;
    variable done_v : boolean := false;
    variable gap : boolean;
    variable armed : boolean := false;     -- room has been seen high once (after reset)
  begin
    if rising_edge(aclk) then
      mw_en <= '0'; mw_last <= '0';
      if load_wrst = '0' and not done_v then
        cyc := cyc + 1;
        if mw_room = '1' then armed := true; end if;
        if mw_room = '0' and armed then
          room_low <= room_low + 1;
          run := run + 1;
          if run > room_run then room_run <= run; end if;
        else
          run := 0;
        end if;
        r := lcg(r);
        -- full rate in the first half of every 512 cycles (the worst overshoot past the
        -- guard), 7 in 8 in the second; RELAXED: every other edge only
        if RELAXED then
          gap := (cyc mod 2) = 0;
        else
          gap := (cyc mod 512) >= 256 and (r mod 8) = 0;
        end if;
        if rrd = '1' and not gap then               -- an R beat this edge
          mw_en <= '1'; mw_tag <= t; mw_data <= beat(t, i);
          sent := sent + 1; ld_sent <= sent;
          if i = NBS(t) - 1 then mw_last <= '1'; end if;
          if i = NBS(t) - 1 then
            i := 0;
            if t = 3 then done_v := true; else t := t + 1; end if;
          else
            i := i + 1;
          end if;
        end if;
        rrd := mw_room;                             -- RREADY, registered as gdn_state_axi's
      end if;
    end if;
  end process;

  -- ---- LOAD: the store (bclk) -------------------------------------------
  store_ld : process(bclk)
    variable t, i, n, cyc : natural := 0;
    variable r : natural := 99;
    variable nb : natural;
  begin
    if rising_edge(bclk) then
      if load_rrst = '0' then
        r := lcg(r);
        cyc := cyc + 1;
        -- 1 in 4 random stalls, a 24-cycle stall in every 64, and a 160-cycle hold in every
        -- 512 that fills the FIFO to its guard and keeps it there (full fill, P11)
        if not RELAXED and ((r mod 4) = 0 or (cyc mod 64) < 24 or (cyc mod 512) < 160) then
          lw_ready <= '0';
        else
          lw_ready <= '1';
        end if;
        if lw_valid = '1' and lw_ready = '1' then
          assert lw_tag = t report "tb_gdn_bxfer: LOAD tag " & integer'image(lw_tag)
               & " expected " & integer'image(t) severity failure;
          if lw_half = '1' then nb := 1; else nb := 2; end if;
          for k in 0 to 1 loop
            if k < nb then
              assert lw_data((k+1)*DW-1 downto k*DW) = beat(t, i)
                report "tb_gdn_bxfer: LOAD MISMATCH tag " & integer'image(t) & " beat "
                     & integer'image(i) severity failure;
              n := n + 1;
              if i = NBS(t) - 1 then
                i := 0;
                if t = 3 then ld_done <= true; else t := t + 1; end if;
              else
                i := i + 1;
              end if;
            end if;
          end loop;
          ld_n <= n;
        end if;
      end if;
    end if;
  end process;

  -- ---- SAVE: the store (bclk) pushes tags 0..2 --------------------------
  store_sv : process(bclk)
    variable t, i, cyc, run, sent : natural := 0;
    variable done_v : boolean := false;
    variable r : natural := 31;
    variable armed : boolean := false;     -- sw_room has been seen high once (after reset)
  begin
    if rising_edge(bclk) then
      sw_valid <= '0';
      r := lcg(r);
      cyc := cyc + 1;
      if sw_room = '1' then armed := true; end if;
      if save_wrst = '0' and sw_room = '0' and armed then
        sroom_low <= sroom_low + 1;
        run := run + 1;
        if run > sroom_run then sroom_run <= run; end if;
      else
        run := 0;
      end if;
      -- a word in 1 of 3 cycles (the queue runs near empty, so mr_avail's rule is
      -- exercised), and every cycle in the first half of each 128 (so, with the mover's
      -- holds below, the save FIFO fills to its guard and stays there)
      if save_wrst = '0' and not done_v and sw_room = '1'
         and ((r mod 3) = 0 or (not RELAXED and (cyc mod 128) < 64)) then
        sw_valid <= '1'; sw_tag <= t;
        sw_data(DW-1 downto 0) <= beat(t, i);
        if i + 1 < NBS(t) then
          sw_data(2*DW-1 downto DW) <= beat(t, i + 1); sw_half <= '0';
          sent := sent + 2;
        else
          sw_data(2*DW-1 downto DW) <= (others => '0'); sw_half <= '1';
          sent := sent + 1;
        end if;
        sv_sent <= sent;
        if i + 2 >= NBS(t) then
          i := 0;
          if t = 2 then done_v := true; else t := t + 1; end if;
        else
          i := i + 2;
        end if;
      end if;
    end if;
  end process;

  -- ---- SAVE: the mover (aclk), gdn_state_axi's WIDE save cadence --------
  mover_sv : process(aclk)
    variable t, i, n : natural := 0;
    variable q1, q2 : std_logic := '0';
    variable r : natural := 5;
    variable issue : std_logic;
    variable left : natural := NB0 + NB1 + NB2;
    variable cyc : natural := 0;
    variable armed : boolean := false;     -- mr_avail has been seen '1' once (after reset)
  begin
    if rising_edge(aclk) then
      if save_rrst = '0' then
        cyc := cyc + 1;
        if mr_avail = '1' then armed := true; end if;
        -- I1 (fix round 1): a cycle counts only once mr_avail has been seen high (so the
        -- pre-fill window right after reset, which is low at every ratio, does not count)
        -- and only while a beat is still left to request (so the tail after the last
        -- request, which also drains to empty, does not count either).
        if mr_avail = '0' and armed and left > 0 then avail_low <= avail_low + 1; end if;
        if q2 = '1' then
          assert mr_data = beat(t, i)
            report "tb_gdn_bxfer: SAVE MISMATCH tag " & integer'image(t) & " beat "
                 & integer'image(i) severity failure;
          n := n + 1; sv_n <= n;
          if i = NBS(t) - 1 then
            i := 0;
            if t = 2 then sv_done <= true; else t := t + 1; end if;
          else
            i := i + 1;
          end if;
        end if;
        r := lcg(r);
        issue := '0';
        if RELAXED then
          -- never on two consecutive edges: no request is ever in flight unseen
          if mr_avail = '1' and left > 0 and q1 = '0' then
            issue := '1'; left := left - 1;
          end if;
        -- every cycle it may, except 40 of every 96 (gdn_state_axi's credit runs out while
        -- HBM's W channel stalls) and a 300-cycle hold in every 1024 (full fill, P11)
        elsif mr_avail = '1' and left > 0 and (cyc mod 96) >= 40 and (cyc mod 1024) >= 300 then
          issue := '1'; left := left - 1;
        end if;
        q2 := q1; q1 := issue;
        mr_en <= issue;
      end if;
    end if;
  end process;

  -- ---- the most beats ever inside each crossing --------------------------
  occ : process(ld_sent, ld_n, sv_sent, sv_n)
  begin
    if ld_sent - ld_n > ld_occ then ld_occ <= ld_sent - ld_n; end if;
    if sv_sent > sv_n and sv_sent - sv_n > sv_occ then sv_occ <= sv_sent - sv_n; end if;
  end process;

  fin : process
  begin
    wait until ld_done and sv_done for 4 ms;
    assert ld_done and sv_done
      report "tb_gdn_bxfer: TIMEOUT load " & integer'image(ld_n) & " save "
           & integer'image(sv_n) severity failure;
    if RELAXED then
      assert room_low = 0 and sroom_low = 0
        report "tb_gdn_bxfer: RELAXED run reached a guard (room_low "
             & integer'image(room_low) & ", sroom_low " & integer'image(sroom_low)
             & "): the attribution control is not one" severity failure;
    else
      assert room_run >= 16
        report "tb_gdn_bxfer: mw_room never held low 16 cycles: the load FIFO was not filled "
             & "to its guard" severity failure;
      if AVAIL_FALLS then
        assert avail_low > 0
          report "tb_gdn_bxfer: mr_avail never fell while save beats remained: the save "
               & "flow control was not exercised" severity failure;
      end if;
      assert sroom_run >= 16
        report "tb_gdn_bxfer: sw_room never held low 16 cycles: the save FIFO was not filled "
             & "to its guard" severity failure;
    end if;
    report "tb_gdn_bxfer: PASS, load " & integer'image(ld_n) & " beats, save "
         & integer'image(sv_n) & " beats, room_low " & integer'image(room_low)
         & " (run " & integer'image(room_run) & "), avail_low " & integer'image(avail_low)
         & avnote(not AVAIL_FALLS)
         & ", sroom_low " & integer'image(sroom_low) & " (run " & integer'image(sroom_run)
         & "), occupancy max load " & integer'image(ld_occ) & " save "
         & integer'image(sv_occ) & " beats, aclk " & integer'image(APS)
         & " ps, bclk " & integer'image(BPS) & " ps";
    running <= false;
    wait;
  end process;
end architecture;
