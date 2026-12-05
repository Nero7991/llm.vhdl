-- rtl/tp_link_pkg.vhd -- tp_link chunk format (TP spec 2026-12-02 section 5.3; ledger
-- tplink-plan.md R1). A chunk is HDR (8 words) + payload (DATA only) + one trailer beat whose
-- word 0 is the CRC-32 (jc_link_pkg lk_crc_beat / lk_crc_final, zlib, little-endian words)
-- over the header and payload beats, as in the die-to-die frame of rtl/jc_link_pkg.vhd.
--   w0 [31:24] type (TP_T_DATA / TP_T_ACK / TP_T_ABORT), [23:16] epoch,
--      [15:8] chunk index, [7:0] chunk count
--   w1 DATA key (XID without the epoch: position, block, slot; KEY_W bits, zero-extended)
--   w2 ACK field: done key (highest XID the sender's consumer released)
--   w3 ACK field: entry 0 key       w4 ACK field: entry 1 key
--   w5 [31:24] TP_MAGIC8, [23] sender's RX lane 6 channel_up (2026-12-04: 7-lane links),
--      [22] done valid, [21:16] sender's RX lanes 0-5 channel_up mask (tp_upbit),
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

  -- THE LANE SET (2026-12-04, tp1-ledger.md ruling; Oren via the coordinator).  A link has 1..7
  -- simplex lanes each way.  TX_CH / RX_CH name the GT channel of each logical lane.  MEASURED on
  -- silicon 2026-12-04 (docs/debugging/2026-12-04_jc-lane-map-after-cap-rework.md, main tree):
  -- TX channel n on one die lands on RX channel n on the other; die 0's channels 0-7 are TX-only
  -- toward die 1 and 8-15 RX-only from it; die 1 mirrors that.  Channels 7 and 15 are RESERVED
  -- for a future host port.  Defaults: what is fitted and measured today, 4 each way.
  constant TP_MAX_LANES : positive := 7;
  type tp_chan_arr is array (0 to TP_MAX_LANES-1) of natural;
  constant TP_D0_TX_CH : tp_chan_arr := (0, 2, 4, 6, 1, 3, 5);
  constant TP_D0_RX_CH : tp_chan_arr := (8, 10, 12, 14, 9, 11, 13);
  constant TP_D1_TX_CH : tp_chan_arr := (8, 10, 12, 14, 9, 11, 13);
  constant TP_D1_RX_CH : tp_chan_arr := (0, 2, 4, 6, 1, 3, 5);
  constant TP_N_LANES_DEFAULT : positive := 4;
  -- the w5 bit that carries RX lane i's channel_up (lanes 0-5: 16+i; lane 6: 23)
  function tp_upbit(i : natural) return natural;
  -- true when the first n entries of ch are a legal lane set for die `die` in direction `tx`:
  -- 1 <= n <= 7, every channel in the die's half for that direction (die 0 TX / die 1 RX: 0-6,
  -- die 0 RX / die 1 TX: 8-14), none reserved (7, 15), all distinct
  function tp_lanes_ok(n : natural; ch : tp_chan_arr; die : natural; tx : boolean) return boolean;
end package;

package body tp_link_pkg is
  function tp_key(pos : natural; blk : natural; slot : natural) return unsigned is
    variable k : unsigned(31 downto 0);
  begin
    k := shift_left(to_unsigned(pos, 32), 9) or shift_left(to_unsigned(blk, 32), 2)
         or to_unsigned(slot, 32);
    return k;
  end function;

  function tp_upbit(i : natural) return natural is
  begin
    if i < 6 then return 16 + i; else return 23; end if;
  end function;

  function tp_lanes_ok(n : natural; ch : tp_chan_arr; die : natural; tx : boolean) return boolean is
    variable lo : natural;
  begin
    if n < 1 or n > TP_MAX_LANES or die > 1 then return false; end if;
    -- die 0 transmits on 0-6 and receives on 8-14; die 1 the other way round
    if (die = 0) = tx then lo := 0; else lo := 8; end if;
    for i in 0 to n-1 loop
      if ch(i) < lo or ch(i) > lo + 6 then return false; end if;   -- also refuses 7 and 15
      for j in 0 to i-1 loop
        if ch(j) = ch(i) then return false; end if;
      end loop;
    end loop;
    return true;
  end function;
end package body;
