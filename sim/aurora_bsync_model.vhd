-- sim/aurora_bsync_model.vhd -- behavioural model of the Aurora 64B66B v12.0 RX block-sync state
-- machine and its RX gearbox, for sim/tb_aurora_bsync.vhd (docs/debugging/2026-12-10_tp-rx-reinit.md).
-- Written from the rules of the generated core the Jungle Cat card builds (jccard_x1:
-- jc_card.gen/sources_1/bd/jcc/ip/jcc_aurtp<k>_0/jcc_aurtp<k>_0/src/jcc_aurtp<k>_0_block_sync_sm.v
-- and example_design/gt/jcc_aurtp<k>_0_wrapper.v:362-364, SH_CNT_MAX = 60000 on hardware,
-- SH_INVALID_CNT_MAX = 16); not a copy of that source.  The rules modelled:
--   * one sync header is SAMPLED per visit of TEST (when RXHEADERVALID is high) and judged in the
--     next state (VALID or INVALID), so a sample takes at least two user clocks;
--   * a window is SH_CNT_MAX samples (BEGIN clears both counters);
--   * locked (bs = 1): the invalid sample after SH_INV_MAX earlier ones in the window slips the
--     gearbox and drops bs (the generated FSM compares the count before the increment);
--     a window with some but fewer invalid samples starts a new window, bs stays 1;
--   * acquiring (bs = 0): ANY invalid sample slips at once; bs rises only after a full window
--     of SH_CNT_MAX valid samples (VALID at count = max with the invalid count zero);
--   * a slip shifts the gearbox by one bit and waits 16 cycles before BEGIN.
-- The line: alignment `al` in 0..65 (0 = the true block boundary).  At al = 0 a header is valid
-- unless the bench's error input `err` is high that cycle; at any other alignment it is valid with
-- probability 1/2 (scrambled payload bits).  RXHEADERVALID is low one cycle in 33 (the GTY
-- 64B/66B gearbox at 161.13 MHz user clock, 32 of 33 cycles carry a block).
-- Outputs: bs (BLOCKSYNC_OUT), n_slip (slips so far), n_samp (samples so far), up (rx_channel_up).
-- 2026-12-10 CORRECTION (the record's dated section): rx_channel_up also waits for a channel-bond
-- sequence.  Every lane reset (the lane-init FSM's RST after a fall) resets the CBCC FIFO through
-- new_gtx_rx_pcsreset_comb (wrapper.v:873, 1158, 1371); in single-lane mode (CH_BOND_MODE 2'b00)
-- the FIFO write enable needs CB characters after the reset (cbcc_gtx_6466.v:786-795 ANY_VLD_BTF,
-- 872-890 START_CB_WRITES / FINAL_GATER, 892-904 do_wr_en), which can only be decoded after block
-- lock (the descrambler is held until then, wrapper.v:1296), and the symbol decoder behind the FIFO
-- raises REMOTE_READY.  The peer TX sends a 38-CB sequence (~608 user clocks) at the start of every
-- PERIODIC_CB_COUNT + 1 user clocks (core.v:73, 163839; tx_ch_bond_code_gen_simplex.v:180-193).
-- Modelled: a free-running TX CB counter (CB_PERIOD + 1 cycles, sequence in its first CB_SEQ
-- cycles, phase CB_PH0, not reset with the receiver), and `up` = bs and fifo_ok, where fifo_ok
-- rises after CB_LAT cycles of an in-progress sequence seen with bs high (three CBs 16 cycles apart
-- plus the FIFO) and falls with bs.  CB_PERIOD = 0 leaves the CB term out (up = bs).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity aurora_bsync_model is
  generic(
    SH_CNT_MAX : positive := 60000;
    SH_INV_MAX : positive := 16;
    AL0        : natural := 17;            -- the gearbox alignment at reset
    SEED       : positive := 12345;
    -- MODEL MUTANT (bench teeth, sim/tb_aurora_bsync.vhd CHECK_MASK): 1 = while acquiring, an
    -- invalid sample does NOT slip at once (only the locked-window rule applies); 2 = while locked,
    -- a valid sample clears the invalid count (lock is lost only on SH_INV_MAX invalid samples in
    -- a row, not SH_INV_MAX in a window); 3 = no CB term (rx_channel_up follows block lock at once,
    -- the model the first version of the record used)
    MUT        : natural := 0;
    CB_PERIOD  : natural := 0;             -- PERIODIC_CB_COUNT; 0 = no CB term
    CB_PH0     : natural := 0;             -- the TX CB counter at time 0
    CB_SEQ     : positive := 608;          -- 38 CBs x (1 + INTER_CB_GAP 15)
    CB_LAT     : positive := 64);
  port(
    clk    : in  std_logic;
    rst    : in  std_logic;
    err    : in  std_logic;                -- force the header sampled this cycle invalid
    bs     : out std_logic;
    n_slip : out natural;
    n_samp : out natural;
    up     : out std_logic);
end entity;

architecture beh of aurora_bsync_model is
  type st_t is (S_BEGIN, S_TEST, S_VALID, S_INVALID, S_SLIP, S_DONE);
begin
  process(clk)
    variable st     : st_t := S_BEGIN;
    variable cnt    : natural := 0;
    variable inv    : natural := 0;
    variable slipc  : natural := 0;
    variable bsv    : std_logic := '0';
    variable al     : natural := AL0;
    variable ph     : natural := 0;            -- 33-cycle gearbox phase
    variable lfsr   : unsigned(30 downto 0) := to_unsigned(SEED, 31);
    variable hv     : boolean;
    variable good   : boolean;
    variable ns, nm : natural := 0;
    variable cbc    : natural := CB_PH0;       -- the peer TX's periodic-CB counter (free-running)
    variable cbs    : natural := 0;
    variable fok    : std_logic := '0';
  begin
    if rising_edge(clk) then
      if CB_PERIOD > 0 then
        if cbc >= CB_PERIOD then cbc := 0; else cbc := cbc + 1; end if;
      end if;
      if rst = '1' then
        st := S_BEGIN; cnt := 0; inv := 0; slipc := 0; bsv := '0'; al := AL0; ph := 0;
        ns := 0; nm := 0;
      else
        -- the line this cycle
        ph := (ph + 1) mod 33;
        hv := ph /= 0;
        lfsr := lfsr(29 downto 0) & (lfsr(30) xor lfsr(27));
        if al = 0 then good := err = '0';
        else good := lfsr(0) = '1';
        end if;
        case st is
          when S_BEGIN =>
            cnt := 0; inv := 0; st := S_TEST;
          when S_TEST =>
            if hv then
              nm := nm + 1;
              if good then st := S_VALID; else st := S_INVALID; end if;
            end if;
          when S_VALID =>
            if cnt = SH_CNT_MAX then
              if inv = 0 then st := S_DONE;
              elsif inv >= SH_INV_MAX or bsv = '0' then st := S_SLIP; slipc := 0;
              else st := S_BEGIN;
              end if;
            else
              cnt := cnt + 1; st := S_TEST;
              if MUT = 2 and bsv = '1' then inv := 0; end if;
            end if;
          when S_INVALID =>
            if inv >= SH_INV_MAX then st := S_SLIP; slipc := 0;   -- the count BEFORE this sample
            elsif bsv = '0' and MUT /= 1 then st := S_SLIP; slipc := 0;
            elsif cnt = SH_CNT_MAX then st := S_BEGIN;
            else st := S_TEST;
            end if;
            inv := inv + 1; cnt := cnt + 1;
          when S_SLIP =>
            if slipc = 0 then al := (al + 1) mod 66; ns := ns + 1; bsv := '0'; end if;
            slipc := slipc + 1;
            if slipc >= 16 then st := S_BEGIN; end if;
          when S_DONE =>
            bsv := '1'; st := S_BEGIN;
        end case;
      end if;
      -- the CBCC FIFO gate (CB term)
      if CB_PERIOD = 0 or MUT = 3 then
        fok := bsv;
      elsif bsv = '0' or rst = '1' then
        fok := '0'; cbs := 0;
      elsif fok = '0' then
        if cbc < CB_SEQ then
          cbs := cbs + 1;
          if cbs >= CB_LAT then fok := '1'; end if;
        else
          cbs := 0;
        end if;
      end if;
      bs <= bsv; n_slip <= ns; n_samp <= nm; up <= bsv and fok;
    end if;
  end process;
end architecture;
