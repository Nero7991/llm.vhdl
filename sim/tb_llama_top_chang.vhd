-- sim/tb_llama_top_chang.vhd -- the C hang word's place in the host region window, through both
-- tops (2026-12-08, c-levers).  rtl/llama_top.vhd and rtl/fk33_llama_top.vhd (the card top, at
-- HOST_WINDOW false as the card builds it, where hr_data comes from the element read port a cycle
-- late) each with C_DBG_WIN true and false, at the scaled simulation shape, idle (no GO).
--
--   W1 C_DBG_WIN true: R_X at SHAPE.hidden reads the magic 0xC0DB; SHAPE.hidden + 2 .. + 9 read
--      the two words (zero here: the C stub drives no hang source); SHAPE.hidden - 1 and
--      SHAPE.hidden + 10 read the region (values written through hw_* first); R_H (FFN-wide) at
--      SHAPE.hidden reads the region; SHAPE.hidden + 1 reads a quiet count that climbs
--   W2 C_DBG_WIN false: every one of those addresses reads what it read before: the value
--      written, in llama_top's flat region array, and ZERO in the card top, whose region_mem banks
--      are sized per region and read zero past R_X's SHAPE.hidden elements (MEASURED here: on the
--      card these addresses are not data, which is what the window relies on)
-- What the two words CONTAIN is sim/chang/run_chang.sh's and tb_c_hang_tap's; this bench is the
-- composition: the generate, the R_X / address decode and the hr_data mux in each top.
-- Prints `CHECKS <n>`; any mismatch is `severity failure`.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.model_cfg_pkg.all;
use work.llama_map_pkg.all;

entity tb_llama_top_chang is
end entity;

architecture tb of tb_llama_top_chang is
  constant SHAPE  : shape_t := mk_shape_scaled(4, 4, 32);
  constant REGMAX : positive := region_max(SHAPE);
  constant HID    : natural := SHAPE.hidden;
  constant NDUT   : natural := 4;   -- 0 llama_top on, 1 llama_top off, 2 card on, 3 card off
  constant TCK    : time := 10 ns;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal done_sim : boolean := false;
  signal hw_we   : std_logic := '0';
  signal hw_reg  : natural range 0 to NREGION-1 := 0;
  signal hw_addr : natural range 0 to REGMAX-1 := 0;
  signal hw_data : signed(15 downto 0) := (others => '0');
  signal hr_reg  : natural range 0 to NREGION-1 := 0;
  signal hr_addr : natural range 0 to REGMAX-1 := 0;
  type hd_arr is array (0 to NDUT-1) of signed(15 downto 0);
  signal hr_data : hd_arr;
  constant Z64 : std_logic_vector(63 downto 0) := (others => '0');
begin
  clk <= not clk after TCK / 2 when not done_sim else '0';

  g_top : for d in 0 to 1 generate
    dut : entity work.llama_top
      generic map(SHAPE => SHAPE, REGMAX => REGMAX, C_DBG_WIN => (d = 0))
      port map(clk => clk, rst => rst, go => '0', abort => '0', tbl_len => (others => '0'),
               host_x_exp => (others => '0'), rel_mask => (others => '0'), tok_ack => '0',
               d_rdata => Z64, d_rvalid => '0',
               hw_we => hw_we, hw_reg => hw_reg, hw_addr => hw_addr, hw_data => hw_data,
               hr_reg => hr_reg, hr_addr => hr_addr, hr_data => hr_data(d));
  end generate;

  g_card : for d in 2 to 3 generate
    dut : entity work.fk33_llama_top
      generic map(SHAPE => SHAPE, REGMAX => REGMAX, HOST_WINDOW => false, C_DBG_WIN => (d = 2))
      port map(clk => clk, rst => rst, go => '0', abort => '0', tbl_len => (others => '0'),
               host_x_exp => (others => '0'), rel_mask => (others => '0'), tok_ack => '0',
               d_rdata => Z64, d_rvalid => '0',
               hw_we => hw_we, hw_reg => hw_reg, hw_addr => hw_addr, hw_data => hw_data,
               hr_reg => hr_reg, hr_addr => hr_addr, hr_data => hr_data(d));
  end generate;

  stim : process
    variable checks : natural := 0;
    variable q1, q2 : integer;

    procedure chk(cond : boolean; msg : string) is
    begin
      checks := checks + 1;
      assert cond report "tb_llama_top_chang: MISMATCH " & msg severity failure;
    end procedure;

    procedure cycles(n : natural) is
    begin
      for i in 1 to n loop
        wait until rising_edge(clk);
      end loop;
      wait until falling_edge(clk);
    end procedure;

    procedure wr(r, a : natural; v : integer) is
    begin
      hw_we <= '1'; hw_reg <= r; hw_addr <= a; hw_data <= to_signed(v, 16);
      cycles(1);
      hw_we <= '0';
      cycles(1);
    end procedure;

    -- the host window holds an address; the card top answers a cycle late, so read after 3
    procedure rd(r, a : natural) is
    begin
      hr_reg <= r; hr_addr <= a;
      cycles(3);
    end procedure;

    -- a region read past R_X's SHAPE.hidden elements: the value in llama_top's flat array, zero
    -- in the card top's per-region banks
    function past(d : natural; v : integer) return signed is
    begin
      if d >= 2 then return to_signed(0, 16); end if;
      return to_signed(v, 16);
    end function;

    function nm(d : natural) return string is
    begin
      case d is
        when 0 => return "llama_top C_DBG_WIN";
        when 1 => return "llama_top";
        when 2 => return "fk33_llama_top C_DBG_WIN";
        when others => return "fk33_llama_top";
      end case;
    end function;
  begin
    cycles(4);
    rst <= '0';
    cycles(2);
    -- the region values the window must leave alone (W1) or return (W2)
    wr(R_X, HID - 1, 4660);
    wr(R_X, HID, 9029);
    wr(R_X, HID + 1, 1111);
    wr(R_X, HID + 5, 2222);
    wr(R_X, HID + 9, 13398);
    wr(R_X, HID + 10, 17767);
    wr(R_H, HID, 30583);

    for d in 0 to NDUT - 1 loop
      rd(R_X, HID - 1);
      chk(hr_data(d) = 4660, nm(d) & " R_X(hidden - 1) is the region");
      rd(R_X, HID + 10);
      chk(hr_data(d) = past(d, 17767), nm(d) & " R_X(hidden + 10) is the region");
      rd(R_H, HID);
      chk(hr_data(d) = 30583, nm(d) & " R_H(hidden) is the region");
    end loop;

    -- W1 / W2 at the window's own addresses
    rd(R_X, HID);
    for d in 0 to NDUT - 1 loop
      if d = 0 or d = 2 then
        chk(hr_data(d) = signed'(x"C0DB"), nm(d) & " R_X(hidden) is the magic");
      else
        chk(hr_data(d) = past(d, 9029), nm(d) & " R_X(hidden) is the region");
      end if;
    end loop;
    rd(R_X, HID + 1);
    for d in 0 to NDUT - 1 loop
      if d = 0 or d = 2 then
        chk(hr_data(d) > 0, nm(d) & " R_X(hidden + 1) is a climbing quiet count");
      else
        chk(hr_data(d) = past(d, 1111), nm(d) & " R_X(hidden + 1) is the region");
      end if;
    end loop;
    q1 := to_integer(hr_data(0));
    rd(R_X, HID);
    cycles(20);
    rd(R_X, HID + 1);
    q2 := to_integer(hr_data(0));
    chk(q2 > q1, "llama_top C_DBG_WIN quiet climbs across a re-read of halfword 0: "
        & integer'image(q1) & " -> " & integer'image(q2));
    for a in 2 to 9 loop
      rd(R_X, HID + a);
      for d in 0 to NDUT - 1 loop
        if d = 0 or d = 2 then
          chk(hr_data(d) = 0, nm(d) & " R_X(hidden + " & integer'image(a)
              & ") is a hang-word halfword (zero: the C stub)");
        elsif a = 5 then
          chk(hr_data(d) = past(d, 2222), nm(d) & " R_X(hidden + 5) is the region");
        elsif a = 9 then
          chk(hr_data(d) = past(d, 13398), nm(d) & " R_X(hidden + 9) is the region");
        end if;
      end loop;
    end loop;

    report "CHECKS " & integer'image(checks);
    report "tb_llama_top_chang: PASS";
    done_sim <= true;
    wait;
  end process;
end architecture;
