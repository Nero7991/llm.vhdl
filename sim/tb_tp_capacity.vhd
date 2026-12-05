-- sim/tb_tp_capacity.vhd -- TP phase 1 (2026-12-05): the TP card's program capacities.
--
-- THE QUESTION.  Can the TP card hold and run die A's TP program?  It has 877 D steps and 612
-- A jobs per token (tools/gen_layer_program.py --shape 27b_tp2 --tp-emu --blocks-range 0:32
-- --no-lmhead --no-a; the committed sim/tp_cap_dtbl_a.hex and sim/tp_cap_rel_a.txt are pinned to
-- the generator byte for byte by tools/test_tp_program.py; the program generated against the TP
-- manifest differs only in the per-tensor w_exp / out_shift stamps of word 2, which are
-- manifest values and not capacity), against the seam's default windows of
-- 576 steps (REL_ENT 576, DESC_WORDS 4608) and the card top's default A_N_JOBS 311.  The TP
-- card binds DESC_WORDS 8192, REL_ENT 1024, CAP_TP 1 on the seam (hw/jc/card/gen_jc_card.py
-- seam_tp_lines) and A_N_JOBS 612 on the card top (hw/fk33/gen_fk33_card.py TP_A_N_JOBS).
--
-- THE ORACLES, and what each one is NOT:
--   1. GO acceptance.  The seam refuses a table longer than its windows at GO with EC_NSTEP
--      (rtl/fk33_seam.vhd).  dut_tp (TP generics) must ACCEPT the 877-step GO (d_go pulses, no
--      error) and dut_off (defaults) must REFUSE it with code 2: the default arm is the
--      attribution control that the check can fail.
--   2. Every descriptor word D will fetch, read through d_raddr / d_ren exactly as
--      seq_desc_fetch reads it, against the generator's file.  This is a storage round trip
--      and only answers CAPACITY (a window too small drops or zeroes the words past it);
--      dut_off must show mismatches (words 4608.. read zero), so the comparison has teeth.
--   3. The release mask D sees at each of the 877 issues (obs_issue), against the file.
--   4. CAPS_FLAGS: bit 8 = CAP_TP (1 on dut_tp, 0 on dut_off), bits 7..0 the static 0x7D.
--   5. a_job_counter at N_JOBS 612 indexes 612 jobs (0..611, u_index = job_index) without
--      error and raises on the 613th; at the default 311 it raises on the 312th (control).
-- NOT answered here: whether the TP program computes the right numbers (the interpreter
-- oracle ref/tp27b/tp1_interp.py and sim/tb_llama_top_tp.vhd), or the BRAM it costs (Vivado).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use ieee.std_logic_textio.all;

entity tb_tp_capacity is
  generic(
    DTBL_FILE : string := "tp_cap_dtbl_a.hex";
    REL_FILE  : string := "tp_cap_rel_a.txt";
    NSTEP     : positive := 877;     -- die A's TP program
    NJOBS_TP  : positive := 612;
    -- the TP card's seam windows (gen_jc_card.TP_SEAM_STEPS)
    TP_STEPS  : positive := 1024);
end entity;

architecture sim of tb_tp_capacity is
  constant NREG    : positive := 14;
  constant NWORDS  : positive := 8 * NSTEP;
  constant A_CAPS_FLAGS : natural := 16#4C#;
  constant A_CTRL       : natural := 16#14#;
  constant A_STATUS     : natural := 16#18#;
  constant A_N_STEP     : natural := 16#24#;
  constant A_TBL_LEN    : natural := 16#50#;
  constant A_WIN_SEL    : natural := 16#58#;
  constant A_WIN_ADDR   : natural := 16#5C#;
  constant A_WIN_DATA   : natural := 16#60#;
  constant A_ARENA_LO   : natural := 16#6C#;
  constant A_BST_LO     : natural := 16#74#;
  constant A_KVK_LO     : natural := 16#90#;
  constant A_KVV_LO     : natural := 16#98#;

  type words_t is array (0 to NWORDS-1) of std_logic_vector(63 downto 0);
  type rels_t  is array (0 to NSTEP-1) of std_logic_vector(NREG-1 downto 0);

  impure function load_words return words_t is
    file f : text;
    variable st : file_open_status;
    variable l  : line;
    variable w  : std_logic_vector(63 downto 0);
    variable r  : words_t := (others => (others => '0'));
  begin
    file_open(st, f, DTBL_FILE, read_mode);
    assert st = open_ok report "tb_tp_capacity: cannot open " & DTBL_FILE severity failure;
    for i in 0 to NWORDS-1 loop
      assert not endfile(f) report "tb_tp_capacity: " & DTBL_FILE & " is short" severity failure;
      readline(f, l);
      hread(l, w);
      r(i) := w;
    end loop;
    assert endfile(f) report "tb_tp_capacity: " & DTBL_FILE & " is long" severity failure;
    file_close(f);
    return r;
  end function;

  impure function load_rels return rels_t is
    file f : text;
    variable st : file_open_status;
    variable l  : line;
    variable s  : string(1 to NREG);
    variable r  : rels_t := (others => (others => '0'));
  begin
    file_open(st, f, REL_FILE, read_mode);
    assert st = open_ok report "tb_tp_capacity: cannot open " & REL_FILE severity failure;
    for i in 0 to NSTEP-1 loop
      assert not endfile(f) report "tb_tp_capacity: " & REL_FILE & " is short" severity failure;
      readline(f, l);
      read(l, s);
      for b in 0 to NREG-1 loop
        if s(NREG - b) = '1' then r(i)(b) := '1'; end if;
      end loop;
    end loop;
    assert endfile(f) report "tb_tp_capacity: " & REL_FILE & " is long" severity failure;
    file_close(f);
    return r;
  end function;

  constant WORDS : words_t := load_words;
  constant RELS  : rels_t  := load_rels;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';

  -- one AXI-Lite master per DUT (index 0 = dut_tp, 1 = dut_off)
  type sl2  is array (0 to 1) of std_logic;
  type a12  is array (0 to 1) of std_logic_vector(11 downto 0);
  type d32  is array (0 to 1) of std_logic_vector(31 downto 0);
  type r2   is array (0 to 1) of std_logic_vector(1 downto 0);
  type u16  is array (0 to 1) of unsigned(15 downto 0);
  type d64  is array (0 to 1) of std_logic_vector(63 downto 0);
  type rl   is array (0 to 1) of std_logic_vector(NREG-1 downto 0);
  signal awvalid, awready, wvalid, wready, bvalid, bready : sl2 := (others => '0');
  signal arvalid, arready, rvalid, rready : sl2 := (others => '0');
  signal awaddr, araddr : a12 := (others => (others => '0'));
  signal wdata, rdata : d32 := (others => (others => '0'));
  signal bresp, rresp : r2;
  signal d_go, d_ren, d_rvalid, obs_issue : sl2 := (others => '0');
  signal d_raddr : u16 := (others => (others => '0'));
  signal d_rdata : d64;
  signal d_rel   : rl;

  -- the job counters
  signal tok_start, retire : std_logic := '0';
  signal ix_tp, ix_off : std_logic_vector(15 downto 0);
  signal jx_tp, jx_off : std_logic_vector(31 downto 0);
  signal err_tp, err_off : std_logic;

  signal go_seen : sl2 := (others => '0');
begin
  clk <= not clk after 5 ns;

  dut_tp : entity work.fk33_seam
    generic map(NREG => NREG, HREG_W => 4, HADDR_W => 12, REGMAX => 4096, STEP_W => 11,
                DESC_WORDS => 8 * TP_STEPS, REL_ENT => TP_STEPS, CAP_TP => 1,
                CAPS_VOCAB => 248320, CAPS_EMBD => 5120, CAPS_LAYER => 64, CAPS_CTX => 16384,
                MAXPOS => 16384)
    port map(clk => clk, rst => rst,
      s_axi_awvalid => awvalid(0), s_axi_awready => awready(0), s_axi_awaddr => awaddr(0),
      s_axi_wvalid => wvalid(0), s_axi_wready => wready(0), s_axi_wdata => wdata(0),
      s_axi_bvalid => bvalid(0), s_axi_bready => bready(0), s_axi_bresp => bresp(0),
      s_axi_arvalid => arvalid(0), s_axi_arready => arready(0), s_axi_araddr => araddr(0),
      s_axi_rvalid => rvalid(0), s_axi_rready => rready(0), s_axi_rdata => rdata(0),
      s_axi_rresp => rresp(0),
      d_go => d_go(0), d_abort => open, d_tbl_len => open, d_host_x_exp => open,
      d_rel_mask => d_rel(0), d_tok_ack => open, d_seq_rst => open, d_a_arena => open,
      d_bst_base => open, d_bcb_base => open, d_kv_k_base => open, d_kv_v_base => open,
      d_busy => '0', d_tok_done => '0', d_err => '0', d_err_code => (others => '0'),
      d_err_step => (others => '0'), d_steps_done => (others => '0'),
      d_raddr => d_raddr(0), d_ren => d_ren(0), d_rdata => d_rdata(0), d_rvalid => d_rvalid(0),
      hw_we => open, hw_reg => open, hw_addr => open, hw_data => open,
      hr_reg => open, hr_addr => open, hr_data => (others => '0'),
      obs_issue => obs_issue(0));

  dut_off : entity work.fk33_seam
    generic map(NREG => NREG, HREG_W => 4, HADDR_W => 12, REGMAX => 4096, STEP_W => 11,
                CAPS_VOCAB => 248320, CAPS_EMBD => 5120, CAPS_LAYER => 64, CAPS_CTX => 16384,
                MAXPOS => 16384)
    port map(clk => clk, rst => rst,
      s_axi_awvalid => awvalid(1), s_axi_awready => awready(1), s_axi_awaddr => awaddr(1),
      s_axi_wvalid => wvalid(1), s_axi_wready => wready(1), s_axi_wdata => wdata(1),
      s_axi_bvalid => bvalid(1), s_axi_bready => bready(1), s_axi_bresp => bresp(1),
      s_axi_arvalid => arvalid(1), s_axi_arready => arready(1), s_axi_araddr => araddr(1),
      s_axi_rvalid => rvalid(1), s_axi_rready => rready(1), s_axi_rdata => rdata(1),
      s_axi_rresp => rresp(1),
      d_go => d_go(1), d_abort => open, d_tbl_len => open, d_host_x_exp => open,
      d_rel_mask => d_rel(1), d_tok_ack => open, d_seq_rst => open, d_a_arena => open,
      d_bst_base => open, d_bcb_base => open, d_kv_k_base => open, d_kv_v_base => open,
      d_busy => '0', d_tok_done => '0', d_err => '0', d_err_code => (others => '0'),
      d_err_step => (others => '0'), d_steps_done => (others => '0'),
      d_raddr => d_raddr(1), d_ren => d_ren(1), d_rdata => d_rdata(1), d_rvalid => d_rvalid(1),
      hw_we => open, hw_reg => open, hw_addr => open, hw_data => open,
      hr_reg => open, hr_addr => open, hr_data => (others => '0'),
      obs_issue => obs_issue(1));

  jc_tp : entity work.a_job_counter
    generic map(N_JOBS => NJOBS_TP)
    port map(clk => clk, rst => rst, tok_start => tok_start, job_retire => retire,
             u_index => ix_tp, job_index => jx_tp, err => err_tp);
  jc_off : entity work.a_job_counter
    port map(clk => clk, rst => rst, tok_start => tok_start, job_retire => retire,
             u_index => ix_off, job_index => jx_off, err => err_off);

  -- d_go is a one-cycle pulse: latch it
  gol : process(clk) is
  begin
    if rising_edge(clk) then
      for k in 0 to 1 loop
        if d_go(k) = '1' then go_seen(k) <= '1'; end if;
      end loop;
    end if;
  end process;

  stim : process is
    variable checks, fails : natural := 0;
    variable v : std_logic_vector(31 downto 0);
    variable nbad : natural;
    variable nbad_off : natural;

    procedure chk(c : boolean; msg : string) is
    begin
      checks := checks + 1;
      if not c then
        fails := fails + 1;
        report "FAIL: " & msg severity error;
      end if;
    end procedure;

    procedure axi_w(k : natural; off : natural; d : std_logic_vector(31 downto 0)) is
    begin
      wait until rising_edge(clk);
      awaddr(k) <= std_logic_vector(to_unsigned(off, 12)); awvalid(k) <= '1';
      wdata(k) <= d; wvalid(k) <= '1'; bready(k) <= '1';
      loop
        wait until rising_edge(clk);
        if awready(k) = '1' then awvalid(k) <= '0'; end if;
        if wready(k) = '1' then wvalid(k) <= '0'; end if;
        exit when bvalid(k) = '1';
      end loop;
      wait until rising_edge(clk);
      awvalid(k) <= '0'; wvalid(k) <= '0'; bready(k) <= '0';
    end procedure;

    procedure axi_wi(k : natural; off : natural; x : natural) is
    begin
      axi_w(k, off, std_logic_vector(to_unsigned(x, 32)));
    end procedure;

    procedure axi_r(k : natural; off : natural; d : out std_logic_vector(31 downto 0)) is
    begin
      wait until rising_edge(clk);
      araddr(k) <= std_logic_vector(to_unsigned(off, 12)); arvalid(k) <= '1'; rready(k) <= '1';
      loop
        wait until rising_edge(clk);
        if arready(k) = '1' then arvalid(k) <= '0'; end if;
        exit when rvalid(k) = '1';
      end loop;
      d := rdata(k);
      wait until rising_edge(clk);
      arvalid(k) <= '0'; rready(k) <= '0';
    end procedure;

    procedure load_and_go(k : natural) is
    begin
      axi_wi(k, A_WIN_SEL, 0);
      axi_wi(k, A_WIN_ADDR, 0);
      for i in 0 to NWORDS-1 loop
        axi_w(k, A_WIN_DATA, WORDS(i)(31 downto 0));
        axi_w(k, A_WIN_DATA, WORDS(i)(63 downto 32));
      end loop;
      axi_wi(k, A_WIN_SEL, 1);
      axi_wi(k, A_WIN_ADDR, 0);
      for i in 0 to NSTEP-1 loop
        axi_w(k, A_WIN_DATA, std_logic_vector(resize(unsigned(RELS(i)), 32)));
      end loop;
      axi_wi(k, A_TBL_LEN, NSTEP);
      axi_wi(k, A_N_STEP, 1);
      axi_wi(k, A_ARENA_LO, 16#1000#);
      axi_wi(k, A_BST_LO, 16#2000#);
      axi_wi(k, A_KVK_LO, 16#3000#);
      axi_wi(k, A_KVV_LO, 16#4000#);
      axi_wi(k, A_CTRL, 1);                         -- GO
    end procedure;

    -- every descriptor word through D's read port, against the file
    procedure read_all(k : natural; bad : out natural) is
      variable n : natural := 0;
    begin
      for i in 0 to NWORDS-1 loop
        wait until rising_edge(clk);
        d_raddr(k) <= to_unsigned(i, 16); d_ren(k) <= '1';
        wait until rising_edge(clk);
        d_ren(k) <= '0';
        wait until rising_edge(clk);
        if d_rvalid(k) /= '1' or d_rdata(k) /= WORDS(i) then
          n := n + 1;
        end if;
      end loop;
      bad := n;
    end procedure;

    -- the release mask D sees at each issue, against the file
    procedure rel_all(k : natural; bad : out natural) is
      variable n : natural := 0;
    begin
      for i in 0 to NSTEP-1 loop
        wait until rising_edge(clk);
        if d_rel(k) /= RELS(i) then n := n + 1; end if;
        obs_issue(k) <= '1';
        wait until rising_edge(clk);
        obs_issue(k) <= '0';
      end loop;
      bad := n;
    end procedure;

    variable nz : natural;
  begin
    -- the fixture is the program it claims to be: 877 steps, 612 A jobs, the TP
    -- flag on some of them (a PP table here would make the rest of the bench prove nothing);
    -- opcodes: A_JOB 0, END_TOKEN 7 (tools/gen_layer_program.py)
    nz := 0;
    for i in 0 to NSTEP-1 loop
      if unsigned(WORDS(8*i)(7 downto 0)) = 0 then nz := nz + 1; end if;
    end loop;
    chk(nz = NJOBS_TP, "fixture has " & integer'image(nz) & " A jobs, want " & integer'image(NJOBS_TP));
    nz := 0;
    for i in 0 to NSTEP-1 loop
      if WORDS(8*i)(15) = '1' then nz := nz + 1; end if;
    end loop;
    chk(nz > 0, "fixture carries no FLG_TP step");
    chk(unsigned(WORDS(8*(NSTEP-1))(7 downto 0)) = 7, "the last step is not END_TOKEN (7)");

    rst <= '1';
    wait for 50 ns;
    wait until rising_edge(clk);
    rst <= '0';
    wait until rising_edge(clk);

    -- 4. CAPS_FLAGS
    axi_r(0, A_CAPS_FLAGS, v);
    chk(v = x"0000017D", "dut_tp CAPS_FLAGS 0x" & to_hstring(v) & ", want 0x17D (bit 8 CAP_TP)");
    axi_r(1, A_CAPS_FLAGS, v);
    chk(v = x"0000007D", "dut_off CAPS_FLAGS 0x" & to_hstring(v) & ", want 0x7D");

    -- 1. GO acceptance
    load_and_go(0);
    load_and_go(1);
    wait until rising_edge(clk);
    wait until rising_edge(clk);
    axi_r(0, A_STATUS, v);
    chk(v(2) = '0' and go_seen(0) = '1',
        "dut_tp refused the " & integer'image(NSTEP) & "-step GO: STATUS 0x" & to_hstring(v));
    axi_r(1, A_STATUS, v);
    chk(v(2) = '1' and unsigned(v(11 downto 8)) = 2 and go_seen(1) = '0',
        "dut_off did not refuse with EC_NSTEP (2): STATUS 0x" & to_hstring(v));

    -- 2. every descriptor word
    read_all(0, nbad);
    chk(nbad = 0, "dut_tp: " & integer'image(nbad) & " of " & integer'image(NWORDS)
        & " descriptor words differ from the generator's");
    read_all(1, nbad_off);
    chk(nbad_off > 0, "teeth: dut_off served all " & integer'image(NWORDS)
        & " words, so the comparison cannot see a short window");
    report "TB_TP_CAPACITY words: dut_tp " & integer'image(nbad) & " bad, dut_off "
         & integer'image(nbad_off) & " bad of " & integer'image(NWORDS);

    -- 3. the release masks at each issue (dut_tp only went; its rel_idx restarted at GO)
    rel_all(0, nbad);
    chk(nbad = 0, "dut_tp: " & integer'image(nbad) & " of " & integer'image(NSTEP)
        & " release masks differ");

    -- 5. the A job counters
    wait until rising_edge(clk);
    tok_start <= '1';
    wait until rising_edge(clk);
    tok_start <= '0';
    wait until rising_edge(clk);
    nbad := 0;
    for j in 0 to NJOBS_TP-1 loop
      if to_integer(unsigned(ix_tp)) /= j or unsigned(jx_tp) /= to_unsigned(j, 32)
         or err_tp = '1' then
        nbad := nbad + 1;
      end if;
      if j = 311 then
        chk(err_off = '0', "the default counter raised before its 312th retire");
      end if;
      retire <= '1';
      wait until rising_edge(clk);
      retire <= '0';
      wait until rising_edge(clk);
      if j = 311 then
        chk(err_off = '1', "control: the default counter (311) did not raise on its 312th retire");
      end if;
    end loop;
    chk(nbad = 0, integer'image(nbad) & " of " & integer'image(NJOBS_TP)
        & " TP job indices wrong (or err raised early)");
    chk(to_integer(unsigned(ix_tp)) = NJOBS_TP and err_tp = '0',
        "after " & integer'image(NJOBS_TP) & " retires: index " & integer'image(to_integer(unsigned(ix_tp))));
    retire <= '1';
    wait until rising_edge(clk);
    retire <= '0';
    wait until rising_edge(clk);
    chk(err_tp = '1', "the TP counter did not raise on retire " & integer'image(NJOBS_TP + 1));

    report "TB_TP_CAPACITY checks=" & integer'image(checks) & " fails=" & integer'image(fails);
    if fails = 0 and checks >= 14 then
      report "TB_TP_CAPACITY PASS" severity note;
    else
      report "TB_TP_CAPACITY FAIL" severity failure;
    end if;
    std.env.finish;
  end process;
end architecture;
