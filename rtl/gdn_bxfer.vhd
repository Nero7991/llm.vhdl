-- rtl/gdn_bxfer.vhd -- subsystem B's state mover (aclk_a) <-> resident store (bclk) crossing
-- (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 13, spec 2.4, rulings R24
-- and R25).
--
-- ONE PAIR OF ASYNC FIFOS FOR FOUR MOVERS.  gdn_state_store runs its movers strictly in
-- sequence (mantissas, exponents, conv taps, constants), so a 2-bit TAG naming the memory is
-- all a word needs; the store side counts beats per tag itself (each tag's beats arrive in
-- order from beat 0).
--
-- WIDTH.  The mover moves one 256-bit beat per aclk_a cycle at most; a word is TWO beats
-- (lo = the even beat), so the store side at bclk = aclk_a/2 takes one word per cycle:
-- 225 x 512 = 450 x 256.  A tag with an odd beat count ends in a HALF word (lo only).
--
-- LOAD (aclk -> bclk).  mw_en/mw_data is the mover's wide write port (gdn_state_axi
-- mw_en/mw_data, beats in order); mw_last marks the tag's last beat.  mw_room is REGISTERED
-- and conservative: '0' while the FIFO's write-side level (async_fifo w_level, itself an
-- over-estimate) is within 6 words of DEPTH, which covers the word the pairing register holds
-- and the beats the mover's registered RREADY still lets in.  A word written into a full FIFO
-- is a failure assertion, never a drop.  MEASURED SLACK (fix round 1, M2; pre-flight ruling
-- P11's sweep): a writer may still push 8 more words after mw_room falls before one is lost
-- (the guard survives DEPTH-6 up to DEPTH+2, breaks at DEPTH+3).
--
-- SAVE (bclk -> aclk).  The store side pushes words (sw_*) while sw_room (registered, the
-- same construction, 7 words of slack after it falls: DEPTH-6 survives to DEPTH+1, breaks at
-- DEPTH+2).  The aclk side unpacks them into an 8-beat queue.  The mover (gdn_state_axi WIDE
-- save) requests a beat with mr_en and samples mr_data two aclk edges after the edge at which
-- it raised mr_en: this side pops the queue on the edge that SEES mr_en into r1, which drives
-- mr_data.  mr_avail is REGISTERED and promises a beat for the next request even though the
-- request raised on the same edge is not yet visible here: `n >= 2` after a cycle in which
-- mr_avail was '1', `n >= 1` after one in which it was '0'.
--
-- RESETS are the caller's (gdn_state_store), one per FIFO per side (pre-flight ruling P5), so
-- rtl/mv4i_tcore.vhd's order holds for BOTH FIFOs: each side clears its own pointers and its
-- synchronised copy of the other's, and each FIFO's read side leaves reset after its write
-- side has (see that file's RESETS header for the measured failure).  load_wrst (aclk) and
-- load_rrst (bclk) reset the load FIFO's writer (and the pairing register) and reader;
-- save_wrst (bclk) and save_rrst (aclk) the save FIFO's writer (and sw_room) and reader
-- (and the beat queue).  Two reset ports, one per domain, cannot give both FIFOs that order:
-- the aclk port would be the load WRITER's and the save READER's at once.  THE RULE IS
-- OVERLAP, NOT ORDER ALONE (fix round 1, M1): each read reset must be asserted no later than
-- its write reset and must not release before it does, so the window where the writer is out
-- of reset and the reader is still held (the safe one: rp and its copy of wp both sit at 0
-- until release) is the only one ever open.  Checked below in simulation.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gdn_bxfer is
  generic(
    AXI_DW     : positive := 256;
    DEPTH      : positive := 16;      -- words of 2*AXI_DW; a power of two
    REPORT_LVL : boolean  := false    -- simulation: report the load FIFO's fill per tag
  );
  port(
    -- ---- mover side, aclk_a ----------------------------------------------
    aclk       : in  std_logic;
    load_wrst  : in  std_logic;       -- load FIFO write side (aclk); load_rrst must overlap
                                       -- this and not release before it does (R29/P5)
    save_rrst  : in  std_logic;       -- save FIFO read side and beat queue (aclk); must
                                       -- overlap save_wrst and not release before it (R29/P5)
    mw_en      : in  std_logic;
    mw_tag     : in  natural range 0 to 3;
    mw_last    : in  std_logic;
    mw_data    : in  std_logic_vector(AXI_DW-1 downto 0);
    mw_room    : out std_logic;
    mr_avail   : out std_logic;
    mr_en      : in  std_logic;
    mr_data    : out std_logic_vector(AXI_DW-1 downto 0);
    -- ---- store side, bclk ------------------------------------------------
    bclk       : in  std_logic;
    load_rrst  : in  std_logic;       -- load FIFO read side (bclk); must overlap load_wrst
                                       -- and not release before it does (R29/P5), checked below
    save_wrst  : in  std_logic;       -- save FIFO write side and sw_room (bclk); save_rrst
                                       -- must overlap this and not release before it (R29/P5)
    lw_valid   : out std_logic;
    lw_tag     : out natural range 0 to 3;
    lw_half    : out std_logic;
    lw_data    : out std_logic_vector(2*AXI_DW-1 downto 0);
    lw_ready   : in  std_logic;
    sw_valid   : in  std_logic;
    sw_tag     : in  natural range 0 to 3;
    sw_half    : in  std_logic;
    sw_data    : in  std_logic_vector(2*AXI_DW-1 downto 0);
    sw_room    : out std_logic
  );
end entity;

architecture rtl of gdn_bxfer is
  constant FW : positive := 2*AXI_DW + 3;    -- data, half, 2-bit tag

  function pack(t : natural; h : std_logic; d : std_logic_vector) return std_logic_vector is
    variable v : std_logic_vector(FW-1 downto 0);
  begin
    v(2*AXI_DW-1 downto 0) := d;
    v(2*AXI_DW) := h;
    v(FW-1 downto 2*AXI_DW+1) := std_logic_vector(to_unsigned(t, 2));
    return v;
  end function;

  -- load
  signal l_wv  : std_logic := '0';
  signal l_wd  : std_logic_vector(FW-1 downto 0) := (others => '0');
  signal l_wr  : std_logic;
  signal l_lvl : integer range 0 to 2*DEPTH + 3;
  signal l_qv  : std_logic;
  signal l_qd  : std_logic_vector(FW-1 downto 0);
  signal lo    : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');
  signal lo_v  : std_logic := '0';
  signal room  : std_logic := '0';
  -- synthesis translate_off
  signal lo_tag : natural range 0 to 3 := 0;  -- M4: the low beat's tag, checked against the
                                               -- high beat's when the pair closes
  -- synthesis translate_on
  -- save
  signal s_wd  : std_logic_vector(FW-1 downto 0);
  signal s_wr  : std_logic;
  signal s_lvl : integer range 0 to 2*DEPTH + 3;
  signal s_qv, s_qr : std_logic;
  signal s_qd  : std_logic_vector(FW-1 downto 0);
  signal sroom : std_logic := '0';
  type bq_t is array (0 to 7) of std_logic_vector(AXI_DW-1 downto 0);
  signal bq    : bq_t := (others => (others => '0'));
  signal bq_rp, bq_wp : natural range 0 to 7 := 0;
  signal bq_n  : natural range 0 to 8 := 0;
  signal avail : std_logic := '0';
  signal r1    : std_logic_vector(AXI_DW-1 downto 0) := (others => '0');
begin
  -- ================= LOAD, aclk: pair beats into words =================
  lpack : process(aclk)
  begin
    if rising_edge(aclk) then
      l_wv <= '0';
      if load_wrst = '1' then
        lo_v <= '0'; room <= '0';
      else
        if mw_en = '1' then
          if lo_v = '1' then
            -- synthesis translate_off
            assert lo_tag = mw_tag
              report "gdn_bxfer: the pairing register's high beat (tag "
                   & integer'image(mw_tag) & ") does not match its low beat's tag ("
                   & integer'image(lo_tag) & "): mw_last was missed on an odd-length tag"
              severity failure;
            -- synthesis translate_on
            l_wd <= pack(mw_tag, '0', mw_data & lo);
            l_wv <= '1';
            lo_v <= '0';
          elsif mw_last = '1' then
            l_wd <= pack(mw_tag, '1', (AXI_DW-1 downto 0 => '0') & mw_data);
            l_wv <= '1';
          else
            lo   <= mw_data;
            lo_v <= '1';
            -- synthesis translate_off
            lo_tag <= mw_tag;
            -- synthesis translate_on
          end if;
        end if;
        if l_lvl >= DEPTH - 6 then room <= '0'; else room <= '1'; end if;
        assert not (l_wv = '1' and l_wr = '0')
          report "gdn_bxfer: a load word reached a full FIFO" severity failure;
      end if;
    end if;
  end process;
  mw_room <= room;

  lq : entity work.async_fifo
    generic map(W => FW, DEPTH => DEPTH, OUT_MARGIN => 3, FAST_POP => true)
    port map(wclk => aclk, wrst => load_wrst, w_valid => l_wv, w_data => l_wd, w_ready => l_wr,
             w_level => l_lvl, clr => '0', clr_done => open,
             rclk => bclk, rrst => load_rrst, q_valid => l_qv, q_data => l_qd, q_ready => lw_ready);
  lw_valid <= l_qv;
  lw_data  <= l_qd(2*AXI_DW-1 downto 0);
  lw_half  <= l_qd(2*AXI_DW);
  lw_tag   <= to_integer(unsigned(l_qd(FW-1 downto 2*AXI_DW+1)));

  -- ================= SAVE, bclk side: room =============================
  s_wd <= pack(sw_tag, sw_half, sw_data);
  sq_room : process(bclk)
  begin
    if rising_edge(bclk) then
      if save_wrst = '1' then
        sroom <= '0';
      else
        if s_lvl >= DEPTH - 6 then sroom <= '0'; else sroom <= '1'; end if;
        assert not (sw_valid = '1' and s_wr = '0')
          report "gdn_bxfer: a save word reached a full FIFO" severity failure;
      end if;
    end if;
  end process;
  sw_room <= sroom;

  sq : entity work.async_fifo
    generic map(W => FW, DEPTH => DEPTH, OUT_MARGIN => 3, FAST_POP => true)
    port map(wclk => bclk, wrst => save_wrst, w_valid => sw_valid, w_data => s_wd, w_ready => s_wr,
             w_level => s_lvl, clr => '0', clr_done => open,
             rclk => aclk, rrst => save_rrst, q_valid => s_qv, q_data => s_qd, q_ready => s_qr);

  -- ================= SAVE, aclk side: unpack, queue, serve =============
  s_qr <= '1' when bq_n <= 5 else '0';
  sunp : process(aclk)
    variable n  : integer range -1 to 10;
    variable wp : natural range 0 to 7;
  begin
    if rising_edge(aclk) then
      if save_rrst = '1' then
        bq_rp <= 0; bq_wp <= 0; bq_n <= 0; avail <= '0';
      else
        n := bq_n; wp := bq_wp;
        if mr_en = '1' then
          assert bq_n > 0
            report "gdn_bxfer: a save beat was requested from an empty queue" severity failure;
          r1    <= bq(bq_rp);
          bq_rp <= (bq_rp + 1) mod 8;
          n := n - 1;
        end if;
        if s_qv = '1' and s_qr = '1' then
          bq(wp) <= s_qd(AXI_DW-1 downto 0);
          wp := (wp + 1) mod 8; n := n + 1;
          if s_qd(2*AXI_DW) = '0' then
            bq(wp) <= s_qd(2*AXI_DW-1 downto AXI_DW);
            wp := (wp + 1) mod 8; n := n + 1;
          end if;
        end if;
        bq_wp <= wp;
        bq_n  <= n;
        -- avail = '1' last edge may have let the mover raise a request this edge that is
        -- not visible here yet: then one beat is spoken for.  avail = '0' last edge
        -- means no request can be in flight, so one beat suffices (else the last beat
        -- of an odd save would never be served: MEASURED in planning, 135 of 136).
        if (avail = '1' and n >= 2) or (avail = '0' and n >= 1) then
          avail <= '1';
        else
          avail <= '0';
        end if;
      end if;
    end if;
  end process;
  mr_avail <= avail;
  mr_data  <= r1;

  -- ================= simulation: the load FIFO's fill ==================
  glvl : if REPORT_LVL generate
    process(aclk)
      variable mx, low : natural := 0;
    begin
      if rising_edge(aclk) then
        if load_wrst = '0' then
          if l_lvl > mx then mx := l_lvl; end if;
          if room = '0' then low := low + 1; end if;
          if mw_en = '1' and mw_last = '1' then
            report "BXFER_LVL tag=" & integer'image(mw_tag) & " load_max=" & integer'image(mx)
                 & " room_low_cycles=" & integer'image(low) & " depth=" & integer'image(DEPTH);
            mx := 0; low := 0;
          end if;
        end if;
      end if;
    end process;
  end generate;

  -- ================= simulation: reset overlap (fix round 1, M1) ======
  -- R29/P5 is OVERLAP, not order alone: each read reset must be asserted no later than its
  -- write reset and must not release before it does.  A VHDL severity is a width in
  -- synthesis and not a check (exactly like rtl/gdn_state_store.vhd's guard), so this catches
  -- the caller in a bench and not on the card; the violation it catches is silent otherwise
  -- (stale pointers on one side, a wrong word rather than a hang).
  -- synthesis translate_off
  rck : process(load_wrst, load_rrst, save_wrst, save_rrst)
  begin
    assert not (load_rrst = '0' and load_wrst = '1')
      report "gdn_bxfer: load_rrst released while load_wrst is still asserted (R29/P5: the "
           & "load FIFO's read reset must not leave reset before its write reset has)"
      severity failure;
    assert not (save_rrst = '0' and save_wrst = '1')
      report "gdn_bxfer: save_rrst released while save_wrst is still asserted (R29/P5: the "
           & "save FIFO's read reset must not leave reset before its write reset has)"
      severity failure;
  end process;
  -- synthesis translate_on
end architecture;
