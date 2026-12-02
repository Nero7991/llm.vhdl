-- sim/tp_link_tb_pkg.vhd -- the tp_link benches' independent oracle (TP spec 2026-12-02 section 8,
-- phase 2a). Each message's payload is a PRBS-31 (x^31 + x^28 + 1) stream seeded from its XID
-- (epoch, key) and the sending die. The sender's bench fills its TX buffer from it; the
-- receiver's bench REGENERATES the stream from the XID it asked for and compares every word it
-- reads back from tp_link's RX port, so the check never consults the sender's buffer (not a round
-- trip). The exponent and residual CRC of a message are derived from the same seed.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package tp_link_tb_pkg is
  function tpb_seed(epoch : natural; key : unsigned(31 downto 0); die : natural) return std_logic_vector;
  procedure tpb_next(st : inout std_logic_vector(30 downto 0); w : out std_logic_vector(31 downto 0));
  function tpb_exp(epoch : natural; key : unsigned(31 downto 0); die : natural) return std_logic_vector;
  function tpb_rcrc(epoch : natural; key : unsigned(31 downto 0); die : natural) return std_logic_vector;
  -- the bench's exchange sequence: NBLK blocks x (mixer, FFN), then argmax, per position
  function tpb_key(m : natural; nblk : natural) return unsigned;
  function tpb_nchunk(m : natural; nblk : natural; nch : natural) return natural;
end package;

package body tp_link_tb_pkg is
  function mix(epoch : natural; key : unsigned(31 downto 0); die : natural) return unsigned is
    variable h : unsigned(63 downto 0);
    variable x : unsigned(31 downto 0);
  begin
    x := key xor shift_left(to_unsigned(epoch, 32), 24) xor to_unsigned(die * 16#9E37#, 32);
    h := x * unsigned'(x"9E3779B1");
    x := h(31 downto 0) xor h(63 downto 32);
    h := x * unsigned'(x"85EBCA6B");
    return h(31 downto 0) xor h(63 downto 32);
  end function;

  function tpb_seed(epoch : natural; key : unsigned(31 downto 0); die : natural) return std_logic_vector is
    variable s : std_logic_vector(30 downto 0);
  begin
    s := std_logic_vector(mix(epoch, key, die)(30 downto 0));
    if s = (s'range => '0') then s(0) := '1'; end if;
    return s;
  end function;

  procedure tpb_next(st : inout std_logic_vector(30 downto 0); w : out std_logic_vector(31 downto 0)) is
    variable b : std_logic;
  begin
    for i in 0 to 31 loop
      b := st(30) xor st(27);
      st := st(29 downto 0) & b;
      w(i) := b;
    end loop;
  end procedure;

  function tpb_exp(epoch : natural; key : unsigned(31 downto 0); die : natural) return std_logic_vector is
  begin
    return std_logic_vector(mix(epoch, key, die + 7));
  end function;

  function tpb_rcrc(epoch : natural; key : unsigned(31 downto 0); die : natural) return std_logic_vector is
  begin
    return std_logic_vector(mix(epoch, key, die + 13));
  end function;

  function tpb_key(m : natural; nblk : natural) return unsigned is
    variable per, pos, r : natural;
    variable k : unsigned(31 downto 0);
  begin
    per := 2 * nblk + 1; pos := m / per; r := m mod per;
    if r < 2 * nblk then
      k := shift_left(to_unsigned(pos, 32), 9) or shift_left(to_unsigned(r / 2, 32), 2) or to_unsigned(r mod 2, 32);
    else
      k := shift_left(to_unsigned(pos, 32), 9) or shift_left(to_unsigned(nblk - 1, 32), 2) or to_unsigned(2, 32);
    end if;
    return k;
  end function;

  function tpb_nchunk(m : natural; nblk : natural; nch : natural) return natural is
  begin
    if m mod (2 * nblk + 1) = 2 * nblk then return 1; else return nch; end if;
  end function;
end package body;
