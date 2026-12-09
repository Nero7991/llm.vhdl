-- sim/tb_c_hang_tap.vhd -- entity c_hang_tap (rtl/attn_block.vhd): the C hang word's window,
-- snapshot and quiet counter, against the properties its header states (2026-12-08, c-levers).
--
--   P1 hit is '1' exactly for win_on and BASE <= addr < BASE + 10
--   P2 halfword 0 is the magic 0xC0DB
--   P3 halfwords 2..9 are word A then word K, low halfword first, AS SAMPLED: the a_in / k_in
--      presented two edges before the last edge at which halfword 0 was addressed, and they do
--      not move while the host walks halfwords 1..9 with the inputs changing every cycle
--   P4 halfword 1 is the quiet count in that same snapshot: clk edges since an input last
--      differed from the sample, saturating at 0xFFFF
-- The field-by-field mapping of the two words onto C's signals is sim/chang/run_chang.sh's.
-- Prints `CHECKS <n>`; any mismatch is `severity failure`.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_c_hang_tap is
end entity;

architecture sim of tb_c_hang_tap is
  constant BASE : natural := 300;
  constant TCK  : time := 10 ns;
  signal clk    : std_logic := '0';
  signal done_sim : boolean := false;
  signal a_in, k_in : std_logic_vector(63 downto 0) := (others => '0');
  signal win_on : std_logic := '0';
  signal addr   : natural := 0;
  signal hit    : std_logic;
  signal data   : signed(15 downto 0);
begin
  clk <= not clk after TCK / 2 when not done_sim else '0';

  dut : entity work.c_hang_tap
    generic map(BASE => BASE)
    port map(clk => clk, a_in => a_in, k_in => k_in, win_on => win_on, addr => addr,
             hit => hit, data => data);

  stim : process
    variable checks : natural := 0;
    variable seed   : unsigned(31 downto 0) := x"2468ACE1";
    type hist_t is array (0 to 255) of std_logic_vector(63 downto 0);
    variable ha, hk : hist_t;
    variable cyc    : natural := 0;     -- edges seen
    variable a_s, k_s : std_logic_vector(63 downto 0);
    variable last0  : natural;

    procedure chk(cond : boolean; msg : string) is
    begin
      checks := checks + 1;
      assert cond report "tb_c_hang_tap: MISMATCH " & msg severity failure;
    end procedure;

    impure function rnd64 return std_logic_vector is
      variable r : std_logic_vector(63 downto 0);
    begin
      for i in 0 to 1 loop
        seed := seed xor shift_left(seed, 13);
        seed := seed xor shift_right(seed, 17);
        seed := seed xor shift_left(seed, 5);
        r(32*i+31 downto 32*i) := std_logic_vector(seed);
      end loop;
      return r;
    end function;

    -- one edge: inputs (already driven) are sampled; record what was presented at this edge
    procedure edge is
    begin
      wait for 1 ns;                       -- the inputs just assigned are now the signals' values
      ha(cyc mod 256) := a_in;
      hk(cyc mod 256) := k_in;
      wait until rising_edge(clk);
      cyc := cyc + 1;
      wait until falling_edge(clk);
    end procedure;

    function hw(v : std_logic_vector(63 downto 0); i : natural) return signed is
    begin
      return signed(v(16*i+15 downto 16*i));
    end function;
  begin
    wait until falling_edge(clk);

    -- P1: the window, both edges of it, and win_on
    for a in BASE - 2 to BASE + 12 loop
      for w in 0 to 1 loop
        addr <= a;
        win_on <= '1' when w = 1 else '0';
        wait for 1 ns;
        chk((hit = '1') = (w = 1 and a >= BASE and a < BASE + 10),
            "P1 hit at addr " & integer'image(a) & " win_on " & integer'image(w));
      end loop;
    end loop;

    -- P2 and P3/P4, three rounds: inputs move every cycle while halfword 0 is addressed, the
    -- host then walks 1..9 (one halfword per cycle, the inputs still moving)
    win_on <= '1';
    for round in 0 to 2 loop
      addr <= BASE;
      for i in 0 to 5 + round loop
        a_in <= rnd64; k_in <= rnd64;
        edge;
      end loop;
      chk(data = signed'(x"C0DB"), "P2 magic");
      -- the last edge with halfword 0 addressed is the one about to happen: present a new input
      a_in <= rnd64; k_in <= rnd64;
      edge;
      last0 := cyc;                       -- the shadow took the sample at edge cyc
      -- the sample the shadow holds: a_q at that edge = a_in presented at edge last0 - 1
      a_s := ha((last0 - 2) mod 256);
      k_s := hk((last0 - 2) mod 256);
      for h in 1 to 9 loop
        addr <= BASE + h;
        a_in <= rnd64; k_in <= rnd64;
        wait for 1 ns;
        if h = 1 then
          -- every cycle above changed the inputs, so the count is 0 at the sample
          chk(data = to_signed(0, 16), "P4 quiet 0 under moving inputs, got "
              & integer'image(to_integer(unsigned(data))));
        elsif h <= 5 then
          chk(data = hw(a_s, h - 2), "P3 round " & integer'image(round) & " halfword "
              & integer'image(h));
        else
          chk(data = hw(k_s, h - 6), "P3 round " & integer'image(round) & " halfword "
              & integer'image(h));
        end if;
        edge;
      end loop;
    end loop;

    -- P4: hold the inputs for 50 edges with halfword 0 addressed, then read halfword 1
    addr <= BASE;
    a_in <= rnd64; k_in <= rnd64;
    edge;                                  -- the change: quiet <= 0 at this edge
    for i in 1 to 50 loop
      edge;                                -- quiet = i after the i-th held edge
    end loop;
    -- the shadow at the last of those edges took quiet as it was before it: 49
    addr <= BASE + 1;
    wait for 1 ns;
    chk(data = to_signed(49, 16), "P4 quiet after 50 held edges, got "
        & integer'image(to_integer(unsigned(data))));
    -- a change in K alone resets it
    addr <= BASE;
    k_in <= rnd64;
    edge; edge; edge;
    addr <= BASE + 1;
    wait for 1 ns;
    chk(data = to_signed(1, 16), "P4 quiet after a K change, got "
        & integer'image(to_integer(unsigned(data))));
    -- saturation: hold past 65,535 edges
    addr <= BASE;
    for i in 1 to 65600 loop
      edge;
    end loop;
    addr <= BASE + 1;
    wait for 1 ns;
    chk(data = signed'(x"FFFF"), "P4 quiet saturates at 0xFFFF, got "
        & integer'image(to_integer(unsigned(data))));
    -- and it holds the frozen value while the inputs move after the host left halfword 0
    a_in <= rnd64;
    edge; edge;
    chk(data = signed'(x"FFFF"), "P3 the snapshot holds quiet while the host is past halfword 0");

    report "CHECKS " & integer'image(checks);
    report "tb_c_hang_tap: PASS";
    done_sim <= true;
    wait;
  end process;
end architecture;
