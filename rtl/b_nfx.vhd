-- rtl/b_nfx.vhd -- the norm gain fetch's crossing to the store's read master (plan
-- 2026-11-23-b-lanes-nwide Task 15, R18).
--
-- WHY.  Under B_CLK_SPLIT the state store's AXI master (`bst_*`) runs on aclk_a (b_aclk),
-- while the norm gain fetch (`llama_top`'s `gvr.gwh`, NORM_HBM) stays on clk_core.  The two
-- share the read channel through `gnm`'s mux; under the split that mux and its owed-burst
-- counter move to b_aclk (`llama_top`'s `gnmx`) and this entity carries the fetch's AR and R
-- channels and its want/own handshake across.  The fetch's own text is unchanged: it sees
-- `nf_arready`, `nf_rvalid`, `nf_rdata`, `nf_rlast`, `nf_rresp` and `nf_own` with the same
-- meaning as before (an AXI-like ready/valid pair each, `own` a level).
--
-- THE CROSSINGS.
--   AR  clk -> aclk  async_fifo, 33 + 8 bits (araddr, arlen).  The fetch's ARVALID is a push
--       when the FIFO has room (`nf_arready` is the FIFO's registered w_ready); the aclk side
--       presents the head as `x_arvalid`/`x_araddr`/`x_arlen`, held until `x_arready`.
--   R   aclk -> clk  async_fifo, 256 + 2 + 1 bits (rdata, rresp, rlast).  `x_rready` is the
--       FIFO's w_ready; the clk side presents the head as `nf_rvalid` and pops on `nf_rready`.
--       DEPTH 32: the fetch keeps at most 2 bursts of 16 beats outstanding (`outst < 2`).
--   want  clk -> aclk, two flops (a level).   own  aclk -> clk, two flops (a level).
--
-- RESETS (R29, gdn_bxfer's rule: each FIFO's reader is asserted before its writer and
-- released after it).  One source, `rst` (clk).
--   aclk: ar1..ar3 synchronise it; `arst` is ar3 stretched 8 aclk cycles.  `arst` resets the
--     R FIFO's writer and is exported for `gnmx`.
--   clk:  cr1..cr3 synchronise it into clk again; `cwr` is cr3 stretched 8 clk cycles: the AR
--     FIFO's writer.  Delaying it in its own domain is what lets the aclk reader (below) be
--     asserted first.
--   AR reader (aclk) `arr`: set from ar2 (rst two aclk edges late) and cleared only once
--     `cwr`, synchronised into aclk (cs1, cs2), has been seen high and then low.  Asserted
--     before the writer as long as two aclk periods are shorter than three clk periods (true
--     at every ratio this design runs: aclk is the faster clock).
--   R reader (clk) `rrr` = rst or a hold set by rst and cleared once `arst`, synchronised
--     into clk (as1, as2), has been seen high and then low (rtl/mv4i_tcore.vhd's rrst_x).
--   A sim-only check (`nck`) fails on either reader released while its writer is asserted.
--
-- NO HARDWARE.  RTL only.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity b_nfx is
  port(
    -- clk_core: the norm gain fetch's master
    clk, rst   : in  std_logic;
    nf_arvalid : in  std_logic;
    nf_araddr  : in  std_logic_vector(32 downto 0);
    nf_arlen   : in  std_logic_vector(7 downto 0);
    nf_arready : out std_logic;
    nf_rvalid  : out std_logic;
    nf_rready  : in  std_logic;
    nf_rdata   : out std_logic_vector(255 downto 0);
    nf_rlast   : out std_logic;
    nf_rresp   : out std_logic_vector(1 downto 0);
    nf_want    : in  std_logic;
    nf_own     : out std_logic;
    -- b_aclk: toward `gnmx`
    aclk       : in  std_logic;
    arst       : out std_logic;
    x_arvalid  : out std_logic;
    x_araddr   : out std_logic_vector(32 downto 0);
    x_arlen    : out std_logic_vector(7 downto 0);
    x_arready  : in  std_logic;
    x_rvalid   : in  std_logic;
    x_rready   : out std_logic;
    x_rdata    : in  std_logic_vector(255 downto 0);
    x_rlast    : in  std_logic;
    x_rresp    : in  std_logic_vector(1 downto 0);
    x_want     : out std_logic;
    x_own      : in  std_logic
  );
end entity;

architecture rtl of b_nfx is
  constant ARW : positive := 33 + 8;
  constant RW  : positive := 256 + 2 + 1;

  -- resets
  signal ar1, ar2, ar3 : std_logic := '1';
  signal arst_i : std_logic := '1';
  signal acnt : natural range 0 to 8 := 8;
  signal cr1, cr2, cr3 : std_logic := '1';
  signal cwr : std_logic := '1';
  signal ccnt : natural range 0 to 8 := 8;
  signal cs1, cs2 : std_logic := '1';
  signal arr : std_logic := '1';
  signal aseen : std_logic := '0';
  signal as1, as2 : std_logic := '1';
  signal rhold : std_logic := '1';
  signal rseen : std_logic := '0';
  signal rrr : std_logic;
  -- level synchronisers
  signal w1, w2 : std_logic := '0';
  signal o1, o2 : std_logic := '0';
  -- the FIFOs
  signal ar_wv, ar_wr, ar_qv : std_logic;
  signal ar_wd, ar_qd : std_logic_vector(ARW-1 downto 0);
  signal r_wv, r_wr, r_qv : std_logic;
  signal r_wd, r_qd : std_logic_vector(RW-1 downto 0);

  attribute async_reg : string;
  attribute async_reg of ar1 : signal is "TRUE";
  attribute async_reg of ar2 : signal is "TRUE";
  attribute async_reg of cs1 : signal is "TRUE";
  attribute async_reg of cs2 : signal is "TRUE";
  attribute async_reg of as1 : signal is "TRUE";
  attribute async_reg of as2 : signal is "TRUE";
  attribute async_reg of w1 : signal is "TRUE";
  attribute async_reg of w2 : signal is "TRUE";
  attribute async_reg of o1 : signal is "TRUE";
  attribute async_reg of o2 : signal is "TRUE";
begin
  arst <= arst_i;

  -- ---- resets, aclk --------------------------------------------------------------------
  arp : process(aclk) is
  begin
    if rising_edge(aclk) then
      ar1 <= rst; ar2 <= ar1; ar3 <= ar2;
      if ar3 = '1' then
        acnt <= 8; arst_i <= '1';
      elsif acnt > 0 then
        acnt <= acnt - 1; arst_i <= '1';
      else
        arst_i <= '0';
      end if;
      cs1 <= cwr; cs2 <= cs1;
      if ar2 = '1' then
        arr <= '1'; aseen <= '0';
      elsif arr = '1' then
        if cs2 = '1' then
          aseen <= '1';
        elsif aseen = '1' then
          arr <= '0';
        end if;
      end if;
      w1 <= nf_want; w2 <= w1;
    end if;
  end process;

  -- ---- resets, clk ---------------------------------------------------------------------
  crp : process(clk) is
  begin
    if rising_edge(clk) then
      cr1 <= rst; cr2 <= cr1; cr3 <= cr2;
      if cr3 = '1' then
        ccnt <= 8; cwr <= '1';
      elsif ccnt > 0 then
        ccnt <= ccnt - 1; cwr <= '1';
      else
        cwr <= '0';
      end if;
      as1 <= arst_i; as2 <= as1;
      if rst = '1' then
        rhold <= '1'; rseen <= '0';
      elsif rhold = '1' then
        if as2 = '1' then
          rseen <= '1';
        elsif rseen = '1' then
          rhold <= '0';
        end if;
      end if;
      o1 <= x_own; o2 <= o1;
    end if;
  end process;
  rrr <= rst or rhold;

  x_want <= w2;
  nf_own <= o2;

  -- ---- AR: clk -> aclk -----------------------------------------------------------------
  ar_wv <= nf_arvalid and ar_wr;
  ar_wd <= nf_araddr & nf_arlen;
  nf_arready <= ar_wr;
  u_ar : entity work.async_fifo
    generic map(W => ARW, DEPTH => 4, OUT_MARGIN => 3, FAST_POP => false)
    port map(wclk => clk, wrst => cwr, w_valid => ar_wv, w_data => ar_wd, w_ready => ar_wr,
             w_level => open, clr => '0', clr_done => open,
             rclk => aclk, rrst => arr, q_valid => ar_qv, q_data => ar_qd, q_ready => x_arready);
  x_arvalid <= ar_qv;
  x_araddr  <= ar_qd(ARW-1 downto 8);
  x_arlen   <= ar_qd(7 downto 0);

  -- ---- R: aclk -> clk ------------------------------------------------------------------
  r_wv <= x_rvalid and r_wr;
  r_wd <= x_rdata & x_rresp & x_rlast;
  x_rready <= r_wr;
  u_r : entity work.async_fifo
    generic map(W => RW, DEPTH => 32, OUT_MARGIN => 3, FAST_POP => true)
    port map(wclk => aclk, wrst => arst_i, w_valid => r_wv, w_data => r_wd, w_ready => r_wr,
             w_level => open, clr => '0', clr_done => open,
             rclk => clk, rrst => rrr, q_valid => r_qv, q_data => r_qd, q_ready => nf_rready);
  nf_rvalid <= r_qv;
  nf_rdata  <= r_qd(RW-1 downto 3);
  nf_rresp  <= r_qd(2 downto 1);
  nf_rlast  <= r_qd(0);

  -- synthesis translate_off
  nck : process(cwr, arr, arst_i, rrr)
  begin
    assert not (arr = '0' and cwr = '1')
      report "b_nfx: the AR FIFO's read reset released while its write reset is still "
           & "asserted (R29: a reader must not leave reset before its writer has)"
      severity failure;
    assert not (rrr = '0' and arst_i = '1')
      report "b_nfx: the R FIFO's read reset released while its write reset is still "
           & "asserted (R29: a reader must not leave reset before its writer has)"
      severity failure;
  end process;
  -- synthesis translate_on
end architecture;
