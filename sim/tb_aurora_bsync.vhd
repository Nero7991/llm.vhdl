-- sim/tb_aurora_bsync.vhd -- how long the Aurora 64B66B RX block sync takes to re-lock, for the
-- hardware window (SH_CNT_MAX = 60000) and two shorter ones (1024, 64), under the same header-error
-- schedule (docs/debugging/2026-12-10_tp-rx-reinit.md).  Three sim/aurora_bsync_model.vhd instances
-- see one line; the clock is the core's RX user clock, 161.1328 MHz (6.206 ns).
--
-- Cases (each starts from reset, alignment 17 bits off):
--   C0 cold acquisition, clean line.
--   C1 a dense burst (every sampled header invalid for 200 cycles, 1.2 us) on a locked line.
--   C2 sparse single-header errors every 5,000 cycles (31 us) for 600,000 cycles (3.7 ms).
--   C3 the C1 burst, then single errors every 40,000 cycles (248 us) for 400,000 cycles (2.5 ms):
--      a burst followed by a noisy tail, the shape the silicon durations call for.
--   C4 (2026-12-10 CORRECTION: rx_channel_up, the `up` output, includes the wait for the peer's
--      next channel-bond sequence) MC_N isolated 200-cycle bursts at pseudo-random times (gaps
--      450,000-650,000 cycles); per model: mean, min, max channel-down time and the fraction under
--      1 ms (161,133 cycles), the silicon dn_hist's lt1000us share.  Models 0-2 use the hardware
--      PERIODIC_CB_COUNT 163839, models 3-5 use 16383.
-- An error pulse is 2 cycles wide so it always meets one sampled header.
-- CHECK_MASK (attribution controls with the model mutants: MUT = 1 "an invalid header while
-- acquiring does not slip at once", MUT = 2 "a locked lane falls only on SH_INV_MAX invalid
-- headers in a row", MUT = 3 "no CB term"): bit 0 C0's bounds, bit 1 C1's, bit 2 C2's, bit 3 C3's,
-- bit 4 C4's.  The SENTINELS (always on): every model was locked before each fault, and each
-- case's injector fired.
-- Prints "PASS: tb_aurora_bsync" or "FAIL: tb_aurora_bsync" (severity failure).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_aurora_bsync is
  generic(CHECK_MASK : natural := 31; MUT : natural := 0; MC_N : positive := 40);
end entity;

architecture sim of tb_aurora_bsync is
  -- models 0-2: SH_CNT_MAX 60000 / 1024 / 64 with the hardware CB period (163839); 3-5: 1024 /
  -- 60000 / 64 with PERIODIC_CB_COUNT 16383 (the JC_AUR_CBPERIOD lever's first value)
  constant NM : positive := 6;
  type nat_arr is array (0 to NM-1) of natural;
  constant WIN : nat_arr := (60000, 1024, 64, 1024, 60000, 64);
  constant CBP : nat_arr := (163839, 163839, 163839, 16383, 16383, 16383);
  constant CPH : nat_arr := (91234, 5017, 140001, 7000, 12001, 333);
  signal clk : std_logic := '0';
  signal rst : std_logic := '1';
  signal err : std_logic := '0';
  signal bs, up : std_logic_vector(0 to NM-1);
  type nat_sig is array (0 to NM-1) of natural;
  signal n_slip, n_samp : nat_sig;
  signal done : boolean := false;
  constant MHZ : real := 161.1328125;

  function bit_on(b : natural) return boolean is
  begin
    return (CHECK_MASK / 2**b) mod 2 = 1;
  end function;
  function us(c : natural) return string is
  begin
    return integer'image(c) & " cyc (" & integer'image(integer(real(c) / MHZ)) & " us)";
  end function;
begin
  clk <= not clk after 3103 ps when not done;

  gm : for m in 0 to NM-1 generate
    u : entity work.aurora_bsync_model
      generic map(SH_CNT_MAX => WIN(m), SH_INV_MAX => 16, AL0 => 17, SEED => 777 + 31 * m, MUT => MUT,
                  CB_PERIOD => CBP(m), CB_PH0 => CPH(m))
      port map(clk => clk, rst => rst, err => err, bs => bs(m), n_slip => n_slip(m), n_samp => n_samp(m),
               up => up(m));
  end generate;

  stim : process
    variable nchk, nerr : natural := 0;
    variable cyc, t0    : natural;
    variable pulses     : natural;
    variable last_pulse : natural;   -- run(): the step of the last error cycle, 0 = none

    procedure tick(n : natural) is
    begin
      for i in 1 to n loop
        wait until rising_edge(clk);
        cyc := cyc + 1;
      end loop;
    end procedure;
    procedure chk(c : boolean; s : string) is
    begin
      nchk := nchk + 1;
      if not c then nerr := nerr + 1; report "CHECK FAIL: " & s severity error; end if;
    end procedure;
    procedure chkb(b : natural; c : boolean; s : string) is
    begin
      if bit_on(b) then chk(c, s); end if;
    end procedure;
    -- reset all models and wait until every one is locked (sentinel bound 140,000 cycles)
    procedure cold(nm_s : string; t : out nat_arr) is
      variable got : nat_arr := (others => 0);
    begin
      rst <= '1'; err <= '0'; tick(4); rst <= '0'; cyc := 0;
      for i in 1 to 140000 loop
        tick(1);
        for m in 0 to NM-1 loop
          if bs(m) = '1' and got(m) = 0 then got(m) := cyc; end if;
        end loop;
      end loop;
      for m in 0 to NM-1 loop
        chk(got(m) > 0, nm_s & ": SENTINEL model " & integer'image(WIN(m)) & " locked from cold");
      end loop;
      t := got;
    end procedure;
    -- run n cycles with an error pulse (2 cycles) every `every` cycles (0 = none) and record, per
    -- model, the cycles spent with bs low and the falls; t_last_up: the cycle bs last rose
    procedure run(n, every, burst : natural; dn_cyc, falls, last_up : out nat_arr) is
      variable dc, fl, lu : nat_arr := (others => 0);
      variable prev : std_logic_vector(0 to NM-1);
      variable k : natural := 0;
    begin
      prev := bs;
      for i in 1 to n loop
        if i <= burst then err <= '1';
        elsif every > 0 and (i - burst) mod every < 2 and i > burst + 1 then
          err <= '1'; pulses := pulses + 1; last_pulse := i;
        else err <= '0';
        end if;
        tick(1);
        for m in 0 to NM-1 loop
          if bs(m) = '0' then dc(m) := dc(m) + 1; end if;
          if prev(m) = '1' and bs(m) = '0' then fl(m) := fl(m) + 1; end if;
          if prev(m) = '0' and bs(m) = '1' then lu(m) := i; end if;
        end loop;
        prev := bs;
      end loop;
      err <= '0';
      dn_cyc := dc; falls := fl; last_up := lu;
    end procedure;
    variable dc, fl, lu, tl : nat_arr;
    variable mc_cnt, mc_sum, mc_min, mc_max, mc_lt1 : nat_arr;
    -- MC_N bursts at pseudo-random times; per model the length of each `up`-low interval
    procedure mc_run is
      variable lcg : unsigned(31 downto 0) := x"2545F491";
      variable t_dn : nat_arr := (others => 0);
      variable prev : std_logic_vector(0 to NM-1);
      variable gap, d : natural;
    begin
      mc_cnt := (others => 0); mc_sum := (others => 0); mc_min := (others => natural'high);
      mc_max := (others => 0); mc_lt1 := (others => 0);
      prev := up;
      for it in 1 to MC_N loop
        lcg := resize(lcg * to_unsigned(1664525, 32) + to_unsigned(1013904223, 32), 32);
        gap := 450000 + to_integer(lcg(31 downto 14)) mod 200000;
        for i in 1 to gap + 200 loop
          if i > gap then err <= '1'; else err <= '0'; end if;
          tick(1);
          for m in 0 to NM-1 loop
            if prev(m) = '1' and up(m) = '0' then t_dn(m) := cyc; end if;
            if prev(m) = '0' and up(m) = '1' then
              d := cyc - t_dn(m);
              mc_cnt(m) := mc_cnt(m) + 1; mc_sum(m) := mc_sum(m) + d;
              if d < mc_min(m) then mc_min(m) := d; end if;
              if d > mc_max(m) then mc_max(m) := d; end if;
              if d < 161133 then mc_lt1(m) := mc_lt1(m) + 1; end if;
            end if;
          end loop;
          prev := up;
        end loop;
      end loop;
      err <= '0';
      -- let the last outage end (longest model: ~2 ms)
      for i in 1 to 400000 loop
        tick(1);
        for m in 0 to NM-1 loop
          if prev(m) = '0' and up(m) = '1' then
            d := cyc - t_dn(m);
            mc_cnt(m) := mc_cnt(m) + 1; mc_sum(m) := mc_sum(m) + d;
            if d < mc_min(m) then mc_min(m) := d; end if;
            if d > mc_max(m) then mc_max(m) := d; end if;
            if d < 161133 then mc_lt1(m) := mc_lt1(m) + 1; end if;
          end if;
        end loop;
        prev := up;
      end loop;
    end procedure;
  begin
    cyc := 0;
    pulses := 0;

    -- C0 cold acquisition
    cold("C0", tl);
    for m in 0 to NM-1 loop
      report "C0 cold lock SH_CNT_MAX=" & integer'image(WIN(m)) & ": " & us(tl(m)) & " slips "
           & integer'image(n_slip(m));
    end loop;
    chkb(0, tl(0) >= 2 * 60000 and tl(0) <= 2 * 60000 + 60000 / 16 + 4000,
         "C0: SH 60000 locks after 2 x 60000 cycles + the 1/33 gearbox gaps + the hunt (" & us(tl(0)) & ")");
    chkb(0, tl(1) >= 2 * 1024 and tl(1) <= 2 * 1024 + 1024 / 16 + 4000, "C0: SH 1024 lock bound (" & us(tl(1)) & ")");
    chkb(0, tl(2) < 4000, "C0: SH 64 locks within 4,000 cycles (" & us(tl(2)) & ")");

    -- C1 dense burst on a locked line, then clean
    cold("C1", tl);
    run(200000, 0, 200, dc, fl, lu);
    for m in 0 to NM-1 loop
      report "C1 burst 200 cyc SH_CNT_MAX=" & integer'image(WIN(m)) & ": falls " & integer'image(fl(m))
           & ", down " & us(dc(m)) & ", relocked at " & us(lu(m));
      chk(fl(m) >= 1, "C1: SENTINEL the burst dropped SH " & integer'image(WIN(m)));
    end loop;
    chkb(1, fl(0) = 1 and dc(0) >= 2 * 60000 and dc(0) <= 2 * 60000 + 60000 / 16 + 6000,
         "C1: SH 60000 is down one window after the burst (" & us(dc(0)) & ")");
    chkb(1, fl(1) = 1 and dc(1) >= 2 * 1024 and dc(1) <= 2 * 1024 + 6000, "C1: SH 1024 down bound (" & us(dc(1)) & ")");
    chkb(1, fl(2) = 1 and dc(2) < 3000, "C1: SH 64 relocks within 3,000 cycles of the burst start (" & us(dc(2)) & ")");

    -- C2 sparse errors on a locked line
    cold("C2", tl);
    pulses := 0;
    run(600000, 5000, 0, dc, fl, lu);
    chk(pulses > 200, "C2: SENTINEL the sparse injector fired (" & integer'image(pulses) & " pulse cycles)");
    for m in 0 to NM-1 loop
      report "C2 sparse 1/5000 SH_CNT_MAX=" & integer'image(WIN(m)) & ": falls " & integer'image(fl(m))
           & ", down " & us(dc(m));
    end loop;
    chkb(2, fl(0) = 1 and lu(0) = 0 and dc(0) > 300000,
         "C2: SH 60000 falls and never relocks while the sparse errors last (" & us(dc(0)) & ")");
    chkb(2, fl(1) = 0 and fl(2) = 0, "C2: SH 1024 and 64 never fall on sparse errors");

    -- C3 burst, then a noisy tail (one error every 40,000 cycles for 400,000), then clean
    cold("C3", tl);
    pulses := 0;
    run(400000, 40000, 200, dc, fl, lu);
    chk(pulses >= 16, "C3: SENTINEL the tail injector fired");
    for m in 0 to NM-1 loop
      report "C3 burst + tail SH_CNT_MAX=" & integer'image(WIN(m)) & " (tail part): falls " & integer'image(fl(m))
           & ", down " & us(dc(m));
    end loop;
    chkb(3, fl(0) = 1 and lu(0) = 0 and dc(0) > 400000 - 400,
         "C3: SH 60000 is down through the whole tail (" & us(dc(0)) & " of 400000)");
    chkb(3, fl(1) = 1 and dc(1) < 8000, "C3: SH 1024 relocks right after the burst and stays up (" & us(dc(1)) & ")");
    chkb(3, fl(2) = 1 and dc(2) < 3000, "C3: SH 64 relocks right after the burst and stays up (" & us(dc(2)) & ")");
    -- the tail's last error was at step last_pulse of 400,000: the clean stretch began there
    tl(0) := 400000 - last_pulse;
    run(200000, 0, 0, dc, fl, lu);
    report "C3 after the tail SH_CNT_MAX=60000: relocked " & us(lu(0) + tl(0)) & " after the last tail error";
    chkb(3, lu(0) + tl(0) >= 2 * 60000 and lu(0) + tl(0) <= 2 * 60000 + 60000 / 16 + 6000,
         "C3: SH 60000 relocks one clean window after the last tail error (" & us(lu(0) + tl(0)) & ")");


    -- C4 Monte Carlo of channel-down time (bs AND the CB-gated FIFO)
    cold("C4", tl);
    for i in 1 to 400000 loop tick(1); end loop;           -- every model's FIFO gate open (one CB period)
    for m in 0 to NM-1 loop chk(up(m) = '1', "C4: SENTINEL model " & integer'image(m) & " channel up before the bursts"); end loop;
    mc_run;
    for m in 0 to NM-1 loop
      report "C4 SH_CNT_MAX=" & integer'image(WIN(m)) & " CB_PERIOD=" & integer'image(CBP(m)) & ": "
           & integer'image(mc_cnt(m)) & " outages, mean " & us(mc_sum(m) / mc_cnt(m)) & ", min " & us(mc_min(m))
           & ", max " & us(mc_max(m)) & ", under 1 ms " & integer'image(mc_lt1(m)) & "/" & integer'image(mc_cnt(m));
      chk(mc_cnt(m) = MC_N, "C4: SENTINEL model " & integer'image(m) & " one outage per burst (" & integer'image(mc_cnt(m)) & ")");
    end loop;
    -- bounds (cycles at 161.13 MHz): 1 ms = 161133
    chkb(4, mc_sum(0) / MC_N >= 177000 and mc_sum(0) / MC_N <= 233000 and mc_min(0) >= 122000
            and mc_lt1(0) * 100 >= 8 * MC_N and mc_lt1(0) * 100 <= 38 * MC_N,
         "C4: hardware (60000, 163839): mean 1.10-1.45 ms, min >= 0.757 ms, 8-38% under 1 ms");
    chkb(4, mc_sum(1) / MC_N >= 48000 and mc_sum(1) / MC_N <= 129000,
         "C4: SH 1024 alone: mean 0.30-0.80 ms (the CB wait dominates)");
    chkb(4, mc_sum(3) / MC_N <= 16000 and mc_max(3) <= 24000,
         "C4: SH 1024 + CB 16383: mean <= 100 us, max <= 150 us");
    chkb(4, mc_sum(4) / MC_N >= 125000 and mc_sum(4) / MC_N <= 149000,
         "C4: CB 16383 alone: mean 0.78-0.92 ms (the window dominates)");
    chkb(4, mc_sum(5) / MC_N <= 14500, "C4: SH 64 + CB 16383: mean <= 90 us");

    if nerr = 0 and nchk > 0 then
      report "PASS: tb_aurora_bsync checks=" & integer'image(nchk) & " MUT=" & integer'image(MUT)
           & " CHECK_MASK=" & integer'image(CHECK_MASK);
    else
      report "FAIL: tb_aurora_bsync checks=" & integer'image(nchk) & " errors=" & integer'image(nerr)
           severity failure;
    end if;
    done <= true;
    wait;
  end process;
end architecture;
