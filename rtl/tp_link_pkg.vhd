-- rtl/tp_link_pkg.vhd -- tp_link chunk format (TP spec 2026-12-02 section 5.3; ledger
-- tplink-plan.md R1). A chunk is HDR (8 words) + payload (DATA only) + one trailer beat whose
-- word 0 is the CRC-32 (jc_link_pkg lk_crc_beat / lk_crc_final, zlib, little-endian words)
-- over the header and payload beats, as in the die-to-die frame of rtl/jc_link_pkg.vhd.
--   w0 [31:24] type (TP_T_DATA / TP_T_ACK / TP_T_ABORT), [23:16] epoch,
--      [15:8] chunk index, [7:0] chunk count
--   w1 DATA key (XID without the epoch: position, block, slot; KEY_W bits, zero-extended)
--   w2 ACK field: done key (highest XID the sender's consumer released)
--   w3 ACK field: entry 0 key       w4 ACK field: entry 1 key
--   w5 [31:24] TP_MAGIC8, [22] done valid, [21:16] sender's RX lane channel_up mask,
--      [15] entry 1 valid, [13:8] entry 1 bitmap, [7] entry 0 valid, [5:0] entry 0 bitmap
--   w6 message exponent             w7 residual CRC32 of the previous add
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package tp_link_pkg is
  constant TP_HDR_WORDS : natural := 8;
  constant TP_T_DATA    : std_logic_vector(7 downto 0) := x"D1";
  constant TP_T_ACK     : std_logic_vector(7 downto 0) := x"A2";
  constant TP_T_ABORT   : std_logic_vector(7 downto 0) := x"AB";
  constant TP_MAGIC8    : std_logic_vector(7 downto 0) := x"54";   -- "T"
  type tp_u32_arr is array (natural range <>) of unsigned(31 downto 0);
  -- XID ordering key of the spec's (position 16 b, block 7 b, slot 2 b)
  function tp_key(pos : natural; blk : natural; slot : natural) return unsigned;
end package;

package body tp_link_pkg is
  function tp_key(pos : natural; blk : natural; slot : natural) return unsigned is
    variable k : unsigned(31 downto 0);
  begin
    k := shift_left(to_unsigned(pos, 32), 9) or shift_left(to_unsigned(blk, 32), 2)
         or to_unsigned(slot, 32);
    return k;
  end function;
end package body;
