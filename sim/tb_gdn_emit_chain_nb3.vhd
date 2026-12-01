-- sim/tb_gdn_emit_chain_nb3.vhd
-- Lever H deadline row (plan 2026-11-23-b-lanes-nwide Task 8b, spec 2.3 and section 5
-- risk 4): gdn_emit_chain at NB_ENG = 3, the shared chain in front of three 16-lane
-- recurrence engines, driven at the REAL arrival rate by producers that CANNOT STALL.
--
-- WHY THIS ROW EXISTS.  Task 8's review (finding P1) measured that at NB_ENG = 3 with
-- lockstep engines at 1,024 cycles per head the chain refuses engine 2's columns: 268,
-- 763 and 1815 refused-offer cycles at 1, 2 and 4 blocks.  Its bench used ELASTIC
-- producers, so the values stayed exact and only a side counter showed the defect.
-- gdn_recur_pipe is not elastic: `o_res_valid` free-runs and it has no ready input, so a
-- refused column is a LOST column.  This bench models that: each engine offers column j
-- of its k-th head on a fixed schedule, one column every COL_GAP cycles, all engines on
-- the same edges, and never waits for col_ready.  A refusal is counted, in a VARIABLE,
-- and the column is dropped exactly as the real producer would drop it.
--
-- THE CAUSE (named, not guessed): gdn_head_emit's RESULT register is single.  The chain
-- used to ack it at rn_done, so the last-served of three lockstep engines held its result
-- through two whole services plus its own gate and norm, and its column store's other
-- bank filled before the ack released the first.  RESULT_LATCH (gdn_emit_chain) copies
-- the result at pickup and acks there.
--
-- WHAT IS CHECKED, and every check fails the row:
--   * refused offers, summed over all engines: must be 0;
--   * every y element (NBLK x HEADS x DIM) against the vector file's expected y, and
--     every element's y_exp against the block's expected y_exp;
--   * the y count must reach NBLK x HEADS x DIM before the cycle budget.
-- The vector file is the one sim/regress.sh regenerates for tb_gdn_emit_chain (3 blocks);
-- block b of this run reuses file block (b mod nfile), which is valid because nothing in
-- the chain carries across blocks except the double-buffered y_emit, and the w latch is
-- exercised by the change of w at every block boundary.
--
-- Defaults are the gate row: gdn_block's SILU_LANES 8 and RMS_LANES 4, COL_GAP 8 (the
-- 16-lane rate, 128 columns x 8 = 1,024 cycles per head), NBLK 4.
--
-- THE LATCH MODE (ELASTIC true, Z_DELAY > 0), run as sim/tb_gdn_emit_chain_nb3_latch.vhd.
-- The deadline row above cannot see the result LATCH, only the ack at pickup: with the ack
-- at pickup and the latch bypassed (rmsnorm_bf reading the served head_emit's live o_mant)
-- it still passes at RMS_LANES 4, because the next reduce overwrites o_mant only after the
-- norm's last read.  At RMS_LANES 1 the norm is long enough that the overwrite lands inside
-- it (MEASURED by the Task 8b review: 1850 of 3072 y wrong).  That needs a head_emit that
-- has its NEXT head ready at pickup, which elastic producers plus a late z give: the
-- columns run ahead, z gates the pickup.  In this mode a refusal is a legal stall, so it is
-- reported and not counted as a failure; the values are the check.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;
use std.textio.all;
use work.gdn_eng_pkg.all;

entity tb_gdn_emit_chain_nb3 is
  generic(
    NBE          : positive := 3;
    NBLK         : positive := 4;
    COL_GAP      : positive := 8;
    SILU_LANES   : positive := 8;
    RMS_LANES    : positive := 4;
    EMIT_PAD     : natural  := 0;
    -- passed to the DUT; false is the teeth control (the pre-fix chain at NB_ENG 3)
    RESULT_LATCH : boolean  := true;
    -- latch mode (see the header): producers wait for col_ready; every z waits Z_DELAY cycles
    ELASTIC      : boolean  := false;
    Z_DELAY      : natural  := 0
  );
end entity;

architecture sim of tb_gdn_emit_chain_nb3 is
  constant DIM : integer := 128;
  constant H   : integer := 24;
  constant G   : integer := H / NBE;
  constant NY  : integer := NBLK*H*DIM;
  constant MAXF : integer := 8;                -- file blocks held
  constant BUDGET : integer := NBLK*G*DIM*COL_GAP + 50000 + NBLK*H*(Z_DELAY+200)*2;

  type acc_t is array (0 to MAXF*H*DIM-1) of signed(39 downto 0);
  type int_t is array (0 to MAXF*H*DIM-1) of integer;
  type w_t   is array (0 to MAXF*DIM-1) of integer;
  type b_t   is array (0 to MAXF-1) of integer;
  type y_t   is array (0 to NY-1) of integer;
  shared variable acc_a : acc_t;
  shared variable eo_a, z_a, yx_a : int_t;
  shared variable w_a : w_t;
  shared variable we_a, ze_a, yex_a : b_t;
  shared variable y_got, e_got : y_t;
  signal nfile  : integer := 1;
  signal loaded : boolean := false;

  procedure rd64(variable ln : inout line; variable v : out signed(63 downto 0)) is
    variable c : character; variable good : boolean; variable neg : boolean := false;
    variable acc : signed(63 downto 0) := (others => '0'); variable started : boolean := false;
  begin
    loop
      read(ln, c, good); exit when not good;
      if c = ' ' or c = HT then if started then exit; end if;
      elsif c = '-' then neg := true; started := true;
      elsif c >= '0' and c <= '9' then started := true;
        acc := resize(acc * 10 + character'pos(c) - character'pos('0'), 64);
      else exit; end if;
    end loop;
    assert started report "tb_gdn_emit_chain_nb3: expected a number" severity failure;
    if neg then v := -acc; else v := acc; end if;
  end procedure;
  procedure rdi(variable ln : inout line; variable v : out integer) is
    variable t : signed(63 downto 0);
  begin rd64(ln, t); v := to_integer(t); end procedure;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal running : boolean := true;
  signal go : std_logic := '0';                -- the one edge every engine starts on

  type sa40 is array (0 to NBE-1) of signed(39 downto 0);
  type sa8  is array (0 to NBE-1) of signed(7 downto 0);
  type iarr is array (0 to NBE-1) of integer;
  signal w_mant : std_logic_vector(DIM*16-1 downto 0) := (others => '0');
  signal w_exp  : integer := 0;
  signal cv : std_logic_vector(NBE-1 downto 0) := (others => '0');
  signal cr : std_logic_vector(NBE-1 downto 0);
  signal ca : sa40 := (others => (others => '0'));
  signal ce : sa8  := (others => (others => '0'));
  signal x_v : std_logic_vector(eng_nx(NBE)-1 downto 0) := (others => '0');
  signal x_a : std_logic_vector(eng_nx(NBE)*40-1 downto 0) := (others => '0');
  signal x_e : std_logic_vector(eng_nx(NBE)*8-1 downto 0) := (others => '0');
  signal x_r : std_logic_vector(eng_nx(NBE)-1 downto 0);
  signal z_mant : std_logic_vector(DIM*16-1 downto 0) := (others => '0');
  signal z_exp  : signed(7 downto 0) := (others => '0');
  signal z_valid : std_logic := '0';
  signal z_ready : std_logic;
  signal y_valid, y_last, done, y_sat, w_taken : std_logic;
  signal y_mant : signed(15 downto 0);
  signal y_exp  : signed(7 downto 0);

  -- per-engine refused-offer counts, each element driven by its own engine's process
  signal refused_s : iarr := (others => 0);
  signal first_ref : iarr := (others => -1);
  signal y_n : integer := 0;
begin
  clk <= (not clk) after 0.5 ns when running else '0';

  gx : if NBE > 1 generate
    gs : for k in 0 to NBE-2 generate
      x_v(k) <= cv(k+1);
      x_a((k+1)*40-1 downto k*40) <= std_logic_vector(ca(k+1));
      x_e((k+1)*8-1 downto k*8) <= std_logic_vector(ce(k+1));
      cr(k+1) <= x_r(k);
    end generate;
  end generate;

  dut : entity work.gdn_emit_chain
    generic map ( HEADS => H, DIM => DIM, SILU_LANES => SILU_LANES, RMS_LANES => RMS_LANES,
                  NB_ENG => NBE, EMIT_PAD => EMIT_PAD, RESULT_LATCH => RESULT_LATCH )
    port map ( clk => clk, rst => rst, w_mant => w_mant, w_exp => w_exp,
               col_valid => cv(0), col_acc => ca(0), col_e_o => ce(0), col_ready => cr(0),
               colx_valid => x_v, colx_acc => x_a, colx_e_o => x_e, colx_ready => x_r,
               z_mant => z_mant, z_exp => z_exp, z_valid => z_valid, z_ready => z_ready,
               y_valid => y_valid, y_mant => y_mant, y_last => y_last, y_exp => y_exp,
               done => done, y_sat => y_sat, w_taken => w_taken );

  load : process
    file vf : text; variable l : line; variable ok : file_open_status;
    variable nb, hh, dd, t : integer; variable v64 : signed(63 downto 0);
  begin
    file_open(ok, vf, "gdn_emit_chain_vec.txt", read_mode);
    assert ok = open_ok report "tb_gdn_emit_chain_nb3: cannot open gdn_emit_chain_vec.txt"
      severity failure;
    readline(vf, l); rdi(l, nb); rdi(l, hh); rdi(l, dd);
    assert nb >= 1 and hh = H and dd = DIM
      report "tb_gdn_emit_chain_nb3: vector shape IS NOT 24 heads x 128" severity failure;
    if nb > MAXF then nb := MAXF; end if;
    for b in 0 to nb-1 loop
      readline(vf, l); rdi(l, t); rdi(l, yex_a(b)); rdi(l, t); rdi(l, we_a(b)); rdi(l, ze_a(b));
      readline(vf, l); for i in 0 to DIM-1 loop rdi(l, w_a(b*DIM+i)); end loop;
      for h0 in 0 to H-1 loop
        readline(vf, l);
        for j in 0 to DIM-1 loop rd64(l, v64); acc_a((b*H+h0)*DIM+j) := resize(v64, 40); end loop;
        readline(vf, l); for j in 0 to DIM-1 loop rdi(l, eo_a((b*H+h0)*DIM+j)); end loop;
        readline(vf, l); for j in 0 to DIM-1 loop rdi(l, z_a((b*H+h0)*DIM+j)); end loop;
      end loop;
      readline(vf, l); for i in 0 to H*DIM-1 loop rdi(l, yx_a(b*H*DIM+i)); end loop;
    end loop;
    nfile  <= nb;
    loaded <= true;
    wait;
  end process;

  rstp : process
  begin
    rst <= '1';
    for i in 0 to 9 loop wait until rising_edge(clk); end loop;
    rst <= '0';
    -- a LEVEL test: `wait until loaded` alone waits for an event that the loader may
    -- already have produced at time 0, and the bench would then idle forever
    if not loaded then wait until loaded; end if;
    wait until rising_edge(clk);
    go <= '1';
    wait;
  end process;

  -- ---- the engines: fixed schedule, never stalled, lockstep ----------------------
  -- Engine e serves value heads e*G .. e*G+G-1 (head_of's fold, rtl/gdn_eng_pkg.vhd).
  gp : for e in 0 to NBE-1 generate
    eng : process
      variable hh, fb, nref : integer := 0;
      variable cyc : integer := 0;
    begin
      wait until go = '1';
      for b in 0 to NBLK-1 loop
        fb := b mod nfile;
        for k in 0 to G-1 loop
          hh := e*G + k;
          for j in 0 to DIM-1 loop
            cv(e) <= '1';
            ca(e) <= acc_a((fb*H+hh)*DIM+j);
            ce(e) <= to_signed(eo_a((fb*H+hh)*DIM+j), 8);
            wait until rising_edge(clk); cyc := cyc + 1;
            -- latch mode: an elastic producer holds the column until it is taken
            if ELASTIC then
              while cr(e) = '0' loop wait until rising_edge(clk); cyc := cyc + 1; end loop;
            end if;
            -- the value col_ready held BEFORE this edge: the DUT's acceptance condition
            if not ELASTIC and cr(e) = '0' then
              nref := nref + 1;
              refused_s(e) <= nref;
              if nref = 1 then first_ref(e) <= cyc; end if;
            end if;
            cv(e) <= '0';
            for gg in 1 to COL_GAP-1 loop wait until rising_edge(clk); cyc := cyc + 1; end loop;
          end loop;
        end loop;
      end loop;
      wait;
    end process;
  end generate;

  -- w: block b's weight held until the chain's w_taken for block b (w is latched at head 0)
  wp : process
    variable fb : integer;
  begin
    if not loaded then wait until loaded; end if;
    for b in 0 to NBLK-1 loop
      fb := b mod nfile;
      for i in 0 to DIM-1 loop
        w_mant((i+1)*16-1 downto i*16) <= std_logic_vector(to_signed(w_a(fb*DIM+i), 16));
      end loop;
      w_exp <= we_a(fb);
      loop wait until rising_edge(clk); exit when w_taken = '1'; end loop;
    end loop;
    wait;
  end process;

  -- z: elastic (it comes from a buffer, not from the recurrence), in head_of order
  zp : process
    variable hh, fb : integer;
  begin
    wait until go = '1';
    for b in 0 to NBLK-1 loop
      fb := b mod nfile;
      for n in 0 to H-1 loop
        hh := head_of(n, NBE, H);
        for j in 0 to DIM-1 loop
          z_mant((j+1)*16-1 downto j*16) <= std_logic_vector(to_signed(z_a((fb*H+hh)*DIM+j), 16));
        end loop;
        for q in 1 to Z_DELAY loop wait until rising_edge(clk); end loop;
        z_exp <= to_signed(ze_a(fb), 8); z_valid <= '1';
        loop wait until rising_edge(clk); exit when z_ready = '1'; end loop;
        z_valid <= '0'; wait until rising_edge(clk);
      end loop;
    end loop;
    wait;
  end process;

  coll : process(clk)
  begin
    if rising_edge(clk) then
      if y_valid = '1' and y_n < NY then
        y_got(y_n) := to_integer(y_mant);
        e_got(y_n) := to_integer(y_exp);
        y_n <= y_n + 1;
      end if;
    end if;
  end process;

  chk : process
    variable cyc, nref, neq, bad_y, bad_e, fb, nz : integer := 0;
    variable worst_e : integer := 0;
    variable l : line;
  begin
    wait until go = '1';
    loop
      wait until rising_edge(clk); cyc := cyc + 1;
      exit when y_n = NY or cyc > BUDGET;
    end loop;
    -- let any engine finish its schedule so every offer is counted
    for i in 0 to 2*COL_GAP loop wait until rising_edge(clk); end loop;
    nref := 0;
    for e in 0 to NBE-1 loop
      nref := nref + refused_s(e);
      if refused_s(e) > refused_s(worst_e) then worst_e := e; end if;
    end loop;
    for i in 0 to y_n-1 loop
      fb := (i / (H*DIM)) mod nfile;
      if y_got(i) = yx_a(fb*H*DIM + (i mod (H*DIM))) then neq := neq + 1;
      else bad_y := bad_y + 1; end if;
      if e_got(i) /= yex_a(fb) then bad_e := bad_e + 1; end if;
      if y_got(i) /= 0 then nz := nz + 1; end if;
    end loop;
    for e in 0 to NBE-1 loop
      write(l, string'("tb_gdn_emit_chain_nb3: engine ") & integer'image(e)
            & " refused " & integer'image(refused_s(e))
            & " first at cycle " & integer'image(first_ref(e)));
      writeline(output, l);
    end loop;
    if nref = 0 and y_n = NY and bad_y = 0 and bad_e = 0 and nz > 0 then
      report "tb_gdn_emit_chain_nb3: PASS, " & integer'image(neq) & " y equal, refused 0, NB_ENG "
           & integer'image(NBE) & ", NBLK " & integer'image(NBLK) & ", COL_GAP "
           & integer'image(COL_GAP) & ", SILU_LANES " & integer'image(SILU_LANES)
           & ", RMS_LANES " & integer'image(RMS_LANES) & ", EMIT_PAD " & integer'image(EMIT_PAD)
           & ", RESULT_LATCH " & boolean'image(RESULT_LATCH) & ", ELASTIC "
           & boolean'image(ELASTIC) & ", Z_DELAY " & integer'image(Z_DELAY)
           & ", cycles " & integer'image(cyc);
    else
      report "tb_gdn_emit_chain_nb3: FAIL, refused " & integer'image(nref)
           & " (worst engine " & integer'image(worst_e) & "), y " & integer'image(y_n)
           & " of " & integer'image(NY) & ", y mismatches " & integer'image(bad_y)
           & ", y_exp mismatches " & integer'image(bad_e) & ", nonzero " & integer'image(nz)
           & ", EMIT_PAD " & integer'image(EMIT_PAD) & ", RESULT_LATCH "
           & boolean'image(RESULT_LATCH) & ", ELASTIC " & boolean'image(ELASTIC)
           & ", Z_DELAY " & integer'image(Z_DELAY) & ", cycles " & integer'image(cyc)
        severity failure;
    end if;
    running <= false;
    wait;
  end process;
end architecture;
