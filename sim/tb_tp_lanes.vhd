-- sim/tb_tp_lanes.vhd -- unit row for the TP link's lane-set rules (rtl/tp_link_pkg.vhd
-- tp_lanes_ok / tp_upbit; 2026-12-04, tp1-ledger.md ruling).  The defaults (what is fitted and
-- measured on silicon: die 0 TX 0,2,4,6 / RX 8,10,12,14, die 1 mirrored) must pass at 1..7
-- lanes; any channel 0-14 may carry either direction (every channel is wired both ways,
-- schematic 2026-12-04); every illegal set must be refused: channel 15 (the PCIe host port), a
-- duplicate, 0 or 8 lanes, a die that does not exist.  tp_upbit must place
-- lanes 0-5 at w5 bits 16-21 and lane 6 at bit 23, never on bit 22 (done valid).
library ieee;
use ieee.std_logic_1164.all;
use work.tp_link_pkg.all;

entity tb_tp_lanes is
end entity;

architecture sim of tb_tp_lanes is
begin
  p : process
    variable e, c : natural := 0;
    variable a : tp_chan_arr;
    procedure chk(ok : boolean; what : string) is
    begin
      c := c + 1;
      if not ok then e := e + 1; report "tb_tp_lanes: FAILED: " & what severity error; end if;
    end procedure;
  begin
    for n in 1 to 7 loop
      chk(tp_lanes_ok(n, TP_D0_TX_CH, 0, true),  "die 0 TX default at n=" & integer'image(n));
      chk(tp_lanes_ok(n, TP_D0_RX_CH, 0, false), "die 0 RX default at n=" & integer'image(n));
      chk(tp_lanes_ok(n, TP_D1_TX_CH, 1, true),  "die 1 TX default at n=" & integer'image(n));
      chk(tp_lanes_ok(n, TP_D1_RX_CH, 1, false), "die 1 RX default at n=" & integer'image(n));
    end loop;
    -- the measured pairing: die 0's TX channel n is die 1's RX channel n, and the other way
    for i in 0 to TP_MAX_LANES-1 loop
      chk(TP_D0_TX_CH(i) = TP_D1_RX_CH(i) and TP_D1_TX_CH(i) = TP_D0_RX_CH(i),
          "TX channel n lands on RX channel n, lane " & integer'image(i));
    end loop;
    chk(TP_N_LANES_DEFAULT = 4, "first build at 4 lanes each way");
    for i in 0 to 3 loop
      chk(TP_D0_TX_CH(i) = 2*i and TP_D0_RX_CH(i) = 8 + 2*i,
          "the fitted lanes are the default four, lane " & integer'image(i));
    end loop;
    -- refusals
    chk(not tp_lanes_ok(0, TP_D0_TX_CH, 0, true), "0 lanes refused");
    chk(not tp_lanes_ok(8, TP_D0_TX_CH, 0, true), "8 lanes refused");
    chk(not tp_lanes_ok(4, TP_D0_TX_CH, 2, true), "die 2 refused");
    a := TP_D0_TX_CH; a(3) := 15;
    chk(not tp_lanes_ok(4, a, 0, true), "reserved channel 15 refused (die 0 TX)");
    a := TP_D0_RX_CH; a(1) := 15;
    chk(not tp_lanes_ok(4, a, 0, false), "reserved channel 15 refused (die 0 RX)");
    a := TP_D1_RX_CH; a(0) := 15;
    chk(not tp_lanes_ok(4, a, 1, false), "reserved channel 15 refused (die 1 RX)");
    a := TP_D0_TX_CH; a(3) := 7;
    chk(tp_lanes_ok(4, a, 0, true), "channel 7 is an ordinary lane (no reservation)");
    chk(tp_lanes_ok(4, TP_D0_RX_CH, 0, true), "die 0 may transmit on 8-14 (every channel is bidirectional)");
    chk(tp_lanes_ok(4, TP_D0_TX_CH, 1, true), "die 1 may transmit on 0-6");
    a := (14, 13, 12, 11, 10, 9, 8);
    chk(tp_lanes_ok(7, a, 0, true), "seven lanes up to channel 14");
    for i in 0 to 3 loop
      chk(TP_D0_TX_CH(i) /= 15 and TP_D0_RX_CH(i) /= 15 and TP_D1_TX_CH(i) /= 15
          and TP_D1_RX_CH(i) /= 15, "no default lane is 15");
    end loop;
    a := TP_D0_TX_CH; a(2) := a(0);
    chk(not tp_lanes_ok(4, a, 0, true), "duplicate channel refused");
    a := TP_D0_TX_CH; a(5) := a(0);
    chk(tp_lanes_ok(4, a, 0, true), "entries beyond n are not read");
    chk(not tp_lanes_ok(6, a, 0, true), "a duplicate inside n is refused");
    -- the header bits
    for i in 0 to 5 loop chk(tp_upbit(i) = 16 + i, "tp_upbit lane " & integer'image(i)); end loop;
    chk(tp_upbit(6) = 23, "lane 6's channel_up rides w5 bit 23 (bit 22 is done valid)");
    if e = 0 then
      report "PASS: tb_tp_lanes checks=" & integer'image(c) severity note;
    else
      report "FAIL: tb_tp_lanes errors=" & integer'image(e) & " checks=" & integer'image(c) severity failure;
    end if;
    wait;
  end process;
end architecture;
