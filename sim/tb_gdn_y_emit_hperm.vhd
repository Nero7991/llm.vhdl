-- sim/tb_gdn_y_emit_hperm.vhd -- gdn_y_emit with HEAD_ADDR: heads offered in the shared emit
-- chain's round-robin order (rtl/gdn_eng_pkg.vhd head_of, NB_ENG 3) must stream out exactly
-- what the same heads give when offered in head order (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 7, spec 2.3, ruling R21).
--   ref : HEAD_ADDR false, heads in order 0..H-1                (today's use)
--   dut : HEAD_ADDR true,  heads in order head_of(n), in_head    (lever H)
--   ctl : HEAD_ADDR false, heads in order head_of(n)             (must DIFFER: the bench's own
--         teeth, proving the permutation is not an identity at this shape)
-- Three blocks so both banks are written twice; every head of a block has its own exponent,
-- so the running minimum and the amax fold are exercised across the permutation.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;
use work.gdn_eng_pkg.all;

entity tb_gdn_y_emit_hperm is
  generic(HEADS : positive := 6; DIM : positive := 8; NB : positive := 3; BLOCKS : positive := 3);
end entity;

architecture sim of tb_gdn_y_emit_hperm is
  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal running : boolean := true;
  type drv_t is record
    v, hf : std_logic;
    o, z : signed(15 downto 0);
    e : signed(7 downto 0);
    h : integer range 0 to HEADS-1;
  end record;
  constant IDLE : drv_t := ('0', '0', (others => '0'), (others => '0'), (others => '0'), 0);
  type drv_arr is array (0 to 2) of drv_t;
  signal d : drv_arr := (others => IDLE);
  type sl3 is array (0 to 2) of std_logic;
  signal rdy, ov, ol, dn : sl3;
  type m3 is array (0 to 2) of signed(15 downto 0);
  signal om : m3;
  type e3 is array (0 to 2) of signed(7 downto 0);
  signal ye : e3;
  type flag_t is array (0 to 2) of boolean;
  -- element value: a function of (block, head, j) only, so every order offers the same data
  function vo(b, h, j : integer) return signed is
  begin return to_signed(((b*977 + h*131 + j*17) mod 2001) - 1000, 16); end function;
  function vz(b, h, j : integer) return signed is
  begin return to_signed(((b*389 + h*53 + j*29) mod 1501) - 750, 16); end function;
  function ve(b, h : integer) return signed is
  begin return to_signed(((b*7 + h*5) mod 11) - 5, 8); end function;
begin
  clk <= not clk after 0.5 ns when running else '0';

  g : for u in 0 to 2 generate
    du : entity work.gdn_y_emit
      generic map(HEADS => HEADS, DIM => DIM, HEAD_ADDR => (u = 1))
      port map(clk => clk, rst => rst, in_valid => d(u).v, in_ready => rdy(u),
               in_hfirst => d(u).hf, in_o => d(u).o, in_z => d(u).z, in_e => d(u).e,
               in_head => d(u).h, o_valid => ov(u), o_mant => om(u), o_last => ol(u),
               y_exp => ye(u), done => dn(u), o_sat => open);

    drv : process
      variable hh : integer;
      variable hf : std_logic;
    begin
      wait until rising_edge(clk) and rst = '0';
      for b in 0 to BLOCKS-1 loop
        for n in 0 to HEADS-1 loop
          if u = 0 then hh := n; else hh := head_of(n, NB, HEADS); end if;
          for j in 0 to DIM-1 loop
            if j = 0 then hf := '1'; else hf := '0'; end if;
            d(u) <= ('1', hf, vo(b, hh, j), vz(b, hh, j), ve(b, hh), hh);
            loop
              wait until rising_edge(clk);
              exit when rdy(u) = '1';
            end loop;
          end loop;
        end loop;
      end loop;
      d(u) <= IDLE;
      wait;
    end process;
  end generate;

  rst <= '0' after 5 ns;

  chk : process
    type buf_t is array (0 to BLOCKS*HEADS*DIM-1) of signed(15 downto 0);
    variable b0, b1, b2 : buf_t;
    variable n0, n1, n2, ndiff, first_diff : integer := 0;
    variable x0, x1 : signed(7 downto 0);
    variable ok : boolean := true;
  begin
    first_diff := -1;
    while n0 < BLOCKS*HEADS*DIM or n1 < BLOCKS*HEADS*DIM or n2 < BLOCKS*HEADS*DIM loop
      wait until rising_edge(clk);
      if ov(0) = '1' then b0(n0) := om(0); n0 := n0 + 1; end if;
      if ov(1) = '1' then b1(n1) := om(1); n1 := n1 + 1; end if;
      if ov(2) = '1' then b2(n2) := om(2); n2 := n2 + 1; end if;
      if dn(0) = '1' then x0 := ye(0); end if;
      if dn(1) = '1' then
        x1 := ye(1);
        if x1 /= x0 then
          report "tb_gdn_y_emit_hperm: y_exp " & integer'image(to_integer(x1)) & " /= "
               & integer'image(to_integer(x0)) severity error;
          ok := false;
        end if;
      end if;
      exit when now > 1 ms;
    end loop;
    for i in 0 to BLOCKS*HEADS*DIM-1 loop
      if b1(i) /= b0(i) then
        report "tb_gdn_y_emit_hperm: HEAD_ADDR y(" & integer'image(i) & ") = "
             & integer'image(to_integer(b1(i))) & ", in-order "
             & integer'image(to_integer(b0(i))) severity error;
        ok := false;
      end if;
      if b2(i) /= b0(i) then
        ndiff := ndiff + 1;
        if first_diff < 0 then first_diff := i; end if;
      end if;
    end loop;
    assert ndiff > 0
      report "tb_gdn_y_emit_hperm: the arrival-order control equals the reference, so the "
           & "permutation is an identity at this shape and the bench has no teeth" severity failure;
    assert ok report "tb_gdn_y_emit_hperm: FAIL" severity failure;
    report "tb_gdn_y_emit_hperm: PASS, " & integer'image(n1) & " elements equal in head order; "
         & "arrival-order control differs in " & integer'image(ndiff) & " (first at "
         & integer'image(first_diff) & ")";
    running <= false;
    wait;
  end process;
end architecture;
