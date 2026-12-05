-- rtl/jc_pwr_ctl.vhd -- the Jungle Cat idle-power controller (spec
-- docs/superpowers/specs/2026-12-03-jc-idle-power-design.md sections 2a, 2c, 2d and 3; Fable
-- review 2026-12-03, recorded in the spec's section 4 and the idlepwr2 ledger). It runs on the
-- ALWAYS-ON clk_core twin and decides when the gated clock branches (BUFGCE twins of clk_core,
-- aclk_a and bclk, CE_TYPE SYNC) may stop:
--
--   AWAKE --SLEEP--> DRAIN (hold) --WIN quiet cycles--> PROBE (hold; the token loop's STATUS
--         read by the host shim) --loop not running--> STOP (closed, CE low) --acks--> ASLEEP
--   ASLEEP --WAKE--> [GTUP: release power_down] --> RUN (CE high) --acks--> SETTLE --> AWAKE
--
-- SLEEP is refused (ENTRY_REFUSED, the cause latched, back to AWAKE at once) when NEVER_SLEEP is
-- set (its reset value: the build is behaviour-identical until the host clears it), when not
-- AWAKE, or when, at ANY cycle of the DRAIN window: the card reports busy, an aclk_a-side
-- monitor (the HBM ports) is not quiet, a clk_core-side monitor (the converter S sides and the
-- card's engine-control port: the clk_core <-> aclk_a FIFOs) is not idle, the host shim or the
-- seam guard has a request in flight or one waiting (hold makes them wait), or a monitor has
-- flagged an inconsistent count. During DRAIN no new guarded request is accepted, so nothing can
-- start the engine behind the window. After the window, PROBE: the host shim reads the token
-- loop's STATUS (host 0x20010) on its own master port; the entry is refused (cause LOOP) if the
-- loop is running (STATUS[1:0] = 01: a live run can sit for tens of ms with no seam traffic and
-- the engine idle, in F_TOKW, F_ROWEXP on the link, or F_PUSH), if the read is not OKAY, or if
-- it does not complete in PRB_TMO cycles; the quiet conditions keep being checked meanwhile.
-- The loop can only leave idle/stopped by a CTRL write (START), which the shim holds through
-- DRAIN and PROBE and refuses while asleep, so the probe's answer stays true until wake. Then
-- CE falls on all three branches together.
--
-- WAKE is refused (WAKE_REFUSED) only when VCC_ILOCK_EN is set and VCCINT is not OK or the
-- over-voltage fault is set: the interlock is ADVISORY by default (Fable P4: a stale or noisy
-- SYSMON code must not make wake impossible on a card holding 1 h 45 min of weights). VCCINT_OK
-- = in the last complete VOK_WIN-cycle epoch every SLR delivered at least VCC_NFRESH fresh
-- VCCINT samples and every one was >= VCC_MIN. OV_FAULT (sticky, cleared by CMD CLEAR) = some
-- SLR delivered OV_DEB consecutive samples > VCC_MAX. Codes are UG580's: V = code * 3 / 65536.
--
-- GT_PD_EN (CFG): Aurora power_down is raised (in init_clk) only once ASLEEP; WAKE lowers it
-- first and waits for its acknowledge. The relink (pma_init / reset_pb, LINK_STATUS) is the
-- host's (jc_relink through the token loop's LINK_CTRL), after AWAKE.
--
-- WAKE_RESET (CMD, AWAKE only): RST_DELAY cycles later (so the write's B response gets home
-- through the control core first) ext_rstn is driven low for RST_WIDTH cycles. In the card it
-- replaces the constant on aclk_reset/ext_reset_in, so the whole reset tree, this block
-- included, restarts (and comes back NEVER_SLEEP = 1). The HBM's APB / controller reset is NOT
-- in that tree (apb_rst), so HBM contents survive it.
-- NOT FOR FIRST SILICON (review 2026-12-04, I4): that tree also holds the USER3 control core
-- (ctl), the loader, tok (loop, link control, Aurora resets) and all HBM AXI port resets. The
-- host reads the WAKE_RESET frame's response over JTAG behind the BMC's CoE link, which takes
-- MILLISECONDS, while RST_DELAY (4096 clk_core cycles) is 33 us: the control core is reset
-- mid-frame and the link drops. Do not issue WAKE_RESET until RST_DELAY covers the host's
-- round trip (of order 100 ms of clk_core) or the command becomes arm-then-fire on two keyed
-- writes. It is not an escape from a stuck sleep either (it acts only in AWAKE). T18's width
-- oracle does not model the reset loop (the pulse resets this block too).
--
-- REGISTER MAP (word index w = byte offset / 4; host page 0x21000, served by
-- rtl/jc_axil_sleep_shim.vhd). Writes to CMD and CFG need KEY (0x5057, "PW") in [31:16];
-- any other write is ignored.
--   0x00 ID        0x50575243 ("PWRC")
--   0x04 VERSION   1
--   0x08 CAPS      [7:0] NMON_A, [15:8] NMON_C, [16] HAS_GT, [19:17] NSLR, [31:20] WIN / 4096
--   0x0C CMD       W: bit 0 SLEEP, 1 WAKE, 2 WAKE_RESET, 3 CLEAR (sticky bits, cause, monitor
--                  errors). Reads 0.
--   0x10 CFG       RW: bit 0 NEVER_SLEEP (reset 1), 1 GT_PD_EN (0), 2 VCC_ILOCK_EN (0)
--   0x14 STATUS    0 AWAKE, 1 ASLEEP, 2 ENTRY_REFUSED*, 3 ACCESS_WHILE_ASLEEP*, 4 VCCINT_OK,
--                  5 GT_DOWN, 6 OV_FAULT*, 7 WAKE_REFUSED*, 8 MON_ERR (live), 9 RST_PENDING,
--                  10 DIRTY* (a monitor was not idle while asleep), [15:12] state,
--                  [23:16] last refuse cause [7:0], 24 CE core, 25 CE aclk_a ack, 26 CE bclk
--                  ack, 27 power_down ack, 28 last refuse cause bit 8 (LOOP)
--                                               (* sticky until CMD CLEAR)
--   0x18 N_ENTRIES  0x1C N_REFUSED  0x20 N_WAKES  0x24 N_ACCESS_ASLEEP  0x28 N_WAKE_REFUSED
--   0x2C ASLEEP_LO (latches ASLEEP_HI)  0x30 ASLEEP_HI   clk_core cycles spent ASLEEP
--   0x34 + 4s      VCCINT of SLR s: [15:0] the latest code, [31] valid
--   0x40 MON_A_IDLE (live, per monitor, synchronised)  0x44 MON_C_IDLE (live)
--   0x48 PROBE_DATA  the last token-loop STATUS word the probe read
--   0x4C PROBE_RESP  [1:0] its RRESP, [31] a probe has completed since reset
-- Refuse cause bits: 0 NEVER_SLEEP, 1 NOT_AWAKE, 2 CARD_BUSY, 3 HBM, 4 CDC, 5 HOST, 6 SEAM,
-- 7 MON_ERR, 8 LOOP (the token loop running, the probe not OKAY, or the probe timed out).
-- jc_pwr_quiet: the aclk_a quiet detector (review 2026-12-04, M2). The NMON-input AND over the
-- HBM-side monitors (29 along the HBM edge on the card) is a REGISTERED two-level reduction: one
-- combinational level into qa_cnt at 400 MHz was a likely post-route WNS item. Groups of GS
-- monitors are ANDed into idl_g, idl_g into idle_r, each level one LUT and one register; quiet
-- rises after QUIET_N consecutive idle_r cycles. Every aclk_a cycle of every input is still
-- sampled, so a one-cycle burst of activity on any monitor still clears the count; the cost is
-- two aclk_a cycles on both edges of quiet (fall 3 edges after the input, was 1; rise QUIET_N + 2
-- after the last busy sample, was QUIET_N). That does not open the entry window: DRAIN refuses
-- on any clk_core cycle that sees quiet low, and quiet is low for at least QUIET_N + 2 aclk_a
-- cycles per burst, still longer than one clk_core period whatever the phase
-- (sim/tb_jc_pwr_quiet.vhd pins both latencies and every input; tb_jc_pwr_ctl T17c the phases).
-- A separate entity only so a bench can watch quiet: GHDL 1.0 mcode has no external names.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity jc_pwr_quiet is
  generic(NMON    : natural  := 29;
          QUIET_N : positive := 16;
          GS      : positive := 6);         -- monitors per first-level group (one LUT6)
  port(
    aclk  : in  std_logic;
    arstn : in  std_logic;
    idle  : in  std_logic_vector(NMON-1 downto 0);
    quiet : out std_logic);
end entity;

architecture rtl of jc_pwr_quiet is
  constant NG : natural := (NMON + GS - 1) / GS;
  signal idl_g : std_logic_vector(NG-1 downto 0) := (others => '0');
  signal idle_r : std_logic := '0';
  signal qa_cnt : unsigned(7 downto 0) := (others => '0');
  signal quiet_a : std_logic := '0';

  function all1(v : std_logic_vector) return boolean is
  begin
    for i in v'range loop
      if v(i) /= '1' then return false; end if;
    end loop;
    return true;
  end function;
begin
  quiet <= quiet_a;

  p : process(aclk)
  begin
    if rising_edge(aclk) then
      for g in 0 to NG-1 loop
        if all1(idle(minimum(NMON, GS*(g+1))-1 downto GS*g)) then idl_g(g) <= '1';
        else idl_g(g) <= '0'; end if;
      end loop;
      if all1(idl_g) then idle_r <= '1'; else idle_r <= '0'; end if;
      if arstn = '0' or idle_r = '0' then
        qa_cnt <= (others => '0'); quiet_a <= '0';
      elsif qa_cnt = QUIET_N - 1 then
        quiet_a <= '1';
      else
        qa_cnt <= qa_cnt + 1;
      end if;
    end if;
  end process;
end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity jc_pwr_ctl is
  generic(NMON_A    : natural  := 29;       -- monitors on aclk_a (the HBM-side ports)
          NMON_C    : natural  := 5;        -- monitors on clk_core (converter S sides, card/a)
          NSLR      : positive := 2;
          WIN       : positive := 125000;   -- DRAIN window, clk_core cycles (1 ms at 125 MHz)
          QUIET_N   : positive := 16;       -- aclk_a cycles of no activity before "quiet"
          SETTLE    : positive := 16;
          VOK_WIN   : positive := 125000;
          VCC_MIN   : natural  := 18242;    -- 0.835 V
          VCC_MAX   : natural  := 19137;    -- 0.876 V (DS923 maximum)
          VCC_NFRESH: positive := 2;
          OV_DEB    : positive := 3;
          RST_DELAY : positive := 4096;
          RST_WIDTH : positive := 64;
          PRB_TMO   : positive := 4096;     -- clk_core cycles for the token-loop STATUS probe
          HAS_PRB   : boolean  := true;     -- false: no token loop behind the shim, no probe
          HAS_GT    : boolean  := true);
  port(
    clk, rst    : in  std_logic;            -- always-on clk_core; rst synchronous, active high
    aclk_a      : in  std_logic;            -- always-on aclk_a
    arstn_a     : in  std_logic;            -- aclk_a domain reset, active low
    bclk        : in  std_logic;            -- always-on bclk
    init_clk    : in  std_logic;            -- Aurora init_clk
    -- the register page (rtl/jc_axil_sleep_shim.vhd's local port)
    lwe         : in  std_logic;
    law         : in  std_logic_vector(5 downto 0);
    lwd         : in  std_logic_vector(31 downto 0);
    lws         : in  std_logic_vector(3 downto 0);
    lra         : in  std_logic_vector(5 downto 0);
    lre         : in  std_logic;                 -- the shim samples lrd this cycle
    lrd         : out std_logic_vector(31 downto 0);
    -- activity
    mon_a_idle  : in  std_logic_vector(NMON_A-1 downto 0);   -- aclk_a domain
    mon_a_err   : in  std_logic;                             -- aclk_a domain
    mon_c_idle  : in  std_logic_vector(NMON_C-1 downto 0);   -- clk domain
    mon_c_err   : in  std_logic;                             -- clk domain
    mon_clr     : out std_logic;                             -- clk domain pulse (C monitors)
    mon_clr_a   : out std_logic;                             -- aclk_a level-toggle (A monitors)
    card_busy   : in  std_logic;
    host_busy, host_pend, host_hit : in std_logic;
    seam_busy, seam_pend, seam_hit : in std_logic;
    -- the token-loop STATUS probe (rtl/jc_axil_sleep_shim.vhd prb_*)
    prb_req     : out std_logic;                 -- level: one read per rising edge
    prb_done    : in  std_logic;                 -- one-cycle pulse with the word and its RRESP
    prb_data    : in  std_logic_vector(31 downto 0);
    prb_resp    : in  std_logic_vector(1 downto 0);
    -- SYSMON (rtl/jc_sysmon_win.vhd vcc_code / vcc_new, clk domain)
    vcc_code    : in  std_logic_vector(16*NSLR-1 downto 0);
    vcc_new     : in  std_logic_vector(NSLR-1 downto 0);
    -- outputs
    gate_hold   : out std_logic;
    gate_closed : out std_logic;
    ce_core     : out std_logic;            -- clk domain register
    ce_a        : out std_logic;            -- aclk_a domain register
    ce_b        : out std_logic;            -- bclk domain register
    gt_pd       : out std_logic;            -- init_clk domain register
    ext_rstn    : out std_logic;            -- clk domain, active low
    asleep      : out std_logic);
end entity;

architecture rtl of jc_pwr_ctl is
  constant KEY : std_logic_vector(15 downto 0) := x"5057";
  constant ID_MAGIC : std_logic_vector(31 downto 0) := x"50575243";
  type st_t is (S_AWAKE, S_DRAIN, S_STOP, S_ASLEEP, S_GTUP, S_RUN, S_SETTLE, S_PROBE);
  signal st : st_t := S_AWAKE;

  -- configuration and sticky status
  signal never_sleep : std_logic := '1';
  signal gt_pd_en, ilock_en : std_logic := '0';
  signal refused, acc_asleep, ov_fault, wake_ref, dirty : std_logic := '0';
  signal cause : std_logic_vector(8 downto 0) := (others => '0');
  -- the token-loop probe
  constant TL_RUNNING : std_logic_vector(1 downto 0) := "01";
  signal prb_r : std_logic := '0';
  signal prb_seen : std_logic := '0';
  signal prb_last : std_logic_vector(31 downto 0) := (others => '0');
  signal prb_rlast : std_logic_vector(1 downto 0) := (others => '0');
  signal n_ent, n_ref, n_wake, n_acc, n_wref : unsigned(31 downto 0) := (others => '0');
  signal slp_cyc : unsigned(63 downto 0) := (others => '0');
  signal slp_hi_l : std_logic_vector(31 downto 0) := (others => '0');
  signal cnt : unsigned(20 downto 0) := (others => '0');

  -- the CE chains (init '1': the gated branches run from configuration)
  signal run_req : std_logic := '1';
  signal ce_c_r : std_logic := '1';
  signal sa, sb : std_logic_vector(1 downto 0) := "11";
  signal ce_a_r, ce_b_r : std_logic := '1';
  signal ka, kb : std_logic_vector(1 downto 0) := "11";       -- acks back in clk
  -- aclk_a quiet detector (entity jc_pwr_quiet above)
  signal quiet_a, err_a : std_logic := '0';
  signal sq, se : std_logic_vector(1 downto 0) := "00";
  signal clr_tog, ca : std_logic := '0';
  signal sca : std_logic_vector(2 downto 0) := "000";
  type idl_a_t is array (0 to 1) of std_logic_vector(NMON_A-1 downto 0);
  signal sidl : idl_a_t := (others => (others => '0'));
  -- Aurora power_down
  signal gt_req : std_logic := '0';
  signal sg : std_logic_vector(1 downto 0) := "00";
  signal gt_r : std_logic := '0';
  signal kg : std_logic_vector(1 downto 0) := "00";
  -- VCCINT
  type code_arr is array (0 to NSLR-1) of unsigned(15 downto 0);
  type nat_arr is array (0 to NSLR-1) of natural range 0 to 255;
  signal vcode : code_arr := (others => (others => '0'));
  signal vvalid : std_logic_vector(NSLR-1 downto 0) := (others => '0');
  signal fresh : nat_arr := (others => 0);
  signal ovc : nat_arr := (others => 0);
  signal ep_bad : std_logic := '0';
  signal ep_cnt : unsigned(20 downto 0) := (others => '0');
  signal vok : std_logic := '0';
  -- WAKE_RESET
  signal rst_pend : std_logic := '0';
  signal rst_cnt : unsigned(13 downto 0) := (others => '0');
  signal ext_rstn_r : std_logic := '1';
  signal mon_clr_r : std_logic := '0';

  attribute ASYNC_REG : string;
  attribute ASYNC_REG of sa, sb, ka, kb, sq, se, sg, kg, sca : signal is "TRUE";

  function st_code(s : st_t) return std_logic_vector is
  begin
    return std_logic_vector(to_unsigned(st_t'pos(s), 4));
  end function;
  function all1(v : std_logic_vector) return boolean is
  begin
    for i in v'range loop
      if v(i) /= '1' then return false; end if;
    end loop;
    return true;
  end function;
begin
  ce_core <= ce_c_r;  ce_a <= ce_a_r;  ce_b <= ce_b_r;  gt_pd <= gt_r;
  ext_rstn <= ext_rstn_r;
  asleep <= '1' when st = S_ASLEEP else '0';
  gate_hold <= '0' when st = S_AWAKE else '1';
  gate_closed <= '0' when st = S_AWAKE or st = S_DRAIN or st = S_PROBE else '1';
  prb_req <= prb_r;
  mon_clr <= mon_clr_r;
  mon_clr_a <= sca(2) xor sca(1);

  -- ---- aclk_a: the quiet detector, the CE register, the monitors' clear -------------------
  qd : entity work.jc_pwr_quiet
    generic map(NMON => NMON_A, QUIET_N => QUIET_N)
    port map(aclk => aclk_a, arstn => arstn_a, idle => mon_a_idle, quiet => quiet_a);

  pa : process(aclk_a)
  begin
    if rising_edge(aclk_a) then
      sa <= sa(0) & run_req;
      ce_a_r <= sa(1);
      sca <= sca(1 downto 0) & clr_tog;
      err_a <= mon_a_err;
    end if;
  end process;

  -- ---- bclk: the CE register ---------------------------------------------------------------
  pb : process(bclk)
  begin
    if rising_edge(bclk) then
      sb <= sb(0) & run_req;
      ce_b_r <= sb(1);
    end if;
  end process;

  -- ---- init_clk: Aurora power_down ---------------------------------------------------------
  pg : process(init_clk)
  begin
    if rising_edge(init_clk) then
      sg <= sg(0) & gt_req;
      if HAS_GT then gt_r <= sg(1); else gt_r <= '0'; end if;
    end if;
  end process;

  -- ---- clk_core: the controller -----------------------------------------------------------
  pc : process(clk)
    variable c : std_logic_vector(8 downto 0);
    variable cmd_sleep, cmd_wake, cmd_rst, cmd_clr : boolean;
    variable over : boolean;
    variable all_fresh : boolean;
  begin
    if rising_edge(clk) then
      -- synchronisers (no reset: they follow their sources)
      ka <= ka(0) & ce_a_r;  kb <= kb(0) & ce_b_r;  kg <= kg(0) & gt_r;
      sq <= sq(0) & quiet_a;  se <= se(0) & err_a;
      sidl(0) <= mon_a_idle;  sidl(1) <= sidl(0);
      mon_clr_r <= '0';

      cmd_sleep := false; cmd_wake := false; cmd_rst := false; cmd_clr := false;
      if lwe = '1' and lwd(31 downto 16) = KEY and lws = "1111" then
        case to_integer(unsigned(law)) is
          when 3 =>
            cmd_sleep := lwd(0) = '1'; cmd_wake := lwd(1) = '1';
            cmd_rst := lwd(2) = '1';   cmd_clr := lwd(3) = '1';
          when 4 =>
            never_sleep <= lwd(0); gt_pd_en <= lwd(1); ilock_en <= lwd(2);
          when others => null;
        end case;
      end if;

      if rst = '1' then
        st <= S_AWAKE; run_req <= '1'; ce_c_r <= '1'; gt_req <= '0'; prb_r <= '0';
        prb_seen <= '0'; prb_last <= (others => '0'); prb_rlast <= (others => '0');
        never_sleep <= '1'; gt_pd_en <= '0'; ilock_en <= '0';
        refused <= '0'; acc_asleep <= '0'; ov_fault <= '0'; wake_ref <= '0'; dirty <= '0';
        cause <= (others => '0');
        n_ent <= (others => '0'); n_ref <= (others => '0'); n_wake <= (others => '0');
        n_acc <= (others => '0'); n_wref <= (others => '0'); slp_cyc <= (others => '0');
        cnt <= (others => '0');
        vvalid <= (others => '0'); fresh <= (others => 0); ovc <= (others => 0);
        ep_bad <= '0'; ep_cnt <= (others => '0'); vok <= '0';
        rst_pend <= '0'; rst_cnt <= (others => '0'); ext_rstn_r <= '1';
      else
        ce_c_r <= run_req;

        -- CLEAR: sticky status, the cause, the monitors' error flags
        if cmd_clr then
          refused <= '0'; acc_asleep <= '0'; ov_fault <= '0'; wake_ref <= '0'; dirty <= '0';
          cause <= (others => '0');
          mon_clr_r <= '1'; clr_tog <= not clr_tog;
        end if;

        -- accesses answered SLVERR
        if host_hit = '1' or seam_hit = '1' then
          acc_asleep <= '1'; n_acc <= n_acc + 1;
        end if;

        -- VCCINT: latest code, debounced over-voltage, the freshness epoch
        over := false;
        for s in 0 to NSLR-1 loop
          if vcc_new(s) = '1' then
            vcode(s) <= unsigned(vcc_code(16*s+15 downto 16*s));
            vvalid(s) <= '1';
            if fresh(s) < 255 then fresh(s) <= fresh(s) + 1; end if;
            if unsigned(vcc_code(16*s+15 downto 16*s)) < VCC_MIN then ep_bad <= '1'; end if;
            if unsigned(vcc_code(16*s+15 downto 16*s)) > VCC_MAX then
              if ovc(s) >= OV_DEB - 1 then over := true; else ovc(s) <= ovc(s) + 1; end if;
            else
              ovc(s) <= 0;
            end if;
          end if;
        end loop;
        if over then ov_fault <= '1'; end if;
        if ep_cnt = VOK_WIN - 1 then
          all_fresh := true;
          for s in 0 to NSLR-1 loop
            if fresh(s) < VCC_NFRESH then all_fresh := false; end if;
          end loop;
          if all_fresh and ep_bad = '0' then vok <= '1'; else vok <= '0'; end if;
          ep_cnt <= (others => '0'); ep_bad <= '0'; fresh <= (others => 0);
          -- a sample landing on this very cycle starts the next epoch
          for s in 0 to NSLR-1 loop
            if vcc_new(s) = '1' then
              fresh(s) <= 1;
              if unsigned(vcc_code(16*s+15 downto 16*s)) < VCC_MIN then ep_bad <= '1'; end if;
            end if;
          end loop;
        else
          ep_cnt <= ep_cnt + 1;
        end if;

        -- the probe's answer, whenever one arrives (shown in PROBE_DATA / PROBE_RESP)
        if prb_done = '1' then prb_seen <= '1'; prb_last <= prb_data; prb_rlast <= prb_resp; end if;

        -- the quiet conditions (checked in DRAIN and PROBE)
        c := (others => '0');
        if card_busy = '1' then c(2) := '1'; end if;
        if sq(1) = '0' then c(3) := '1'; end if;
        if not all1(mon_c_idle) then c(4) := '1'; end if;
        if host_busy = '1' or host_pend = '1' then c(5) := '1'; end if;
        if seam_busy = '1' or seam_pend = '1' then c(6) := '1'; end if;
        if se(1) = '1' or mon_c_err = '1' then c(7) := '1'; end if;

        -- WAKE_RESET: delayed, bounded pulse
        if rst_pend = '1' then
          rst_cnt <= rst_cnt + 1;
          if rst_cnt = RST_DELAY - 1 then ext_rstn_r <= '0'; end if;
          if rst_cnt = RST_DELAY + RST_WIDTH - 1 then ext_rstn_r <= '1'; rst_pend <= '0'; end if;
        end if;

        -- the state machine
        case st is
          when S_AWAKE =>
            if cmd_rst and rst_pend = '0' then rst_pend <= '1'; rst_cnt <= (others => '0'); end if;
            if cmd_sleep then
              if never_sleep = '1' then
                refused <= '1'; cause <= '0' & x"01"; n_ref <= n_ref + 1;
              else
                st <= S_DRAIN; cnt <= (others => '0');
              end if;
            end if;
          when S_DRAIN =>
            if c /= "000000000" then
              refused <= '1'; cause <= c; n_ref <= n_ref + 1; st <= S_AWAKE;
            elsif cnt = WIN - 1 then
              if HAS_PRB then
                st <= S_PROBE; prb_r <= '1'; cnt <= (others => '0');
              else
                st <= S_STOP; run_req <= '0';
              end if;
            else
              cnt <= cnt + 1;
            end if;
          when S_PROBE =>
            if prb_done = '1' and prb_resp = "00" and prb_data(1 downto 0) /= TL_RUNNING then
              c(8) := '0';                        -- the loop is idle or stopped
            elsif prb_done = '1' or cnt = PRB_TMO - 1 then
              c(8) := '1';                        -- running, not OKAY, or no answer in time
            end if;
            if c /= "000000000" then
              refused <= '1'; cause <= c; n_ref <= n_ref + 1; st <= S_AWAKE; prb_r <= '0';
            elsif prb_done = '1' then
              st <= S_STOP; run_req <= '0'; prb_r <= '0';
            else
              cnt <= cnt + 1;
            end if;
          when S_STOP =>
            run_req <= '0';
            if ce_c_r = '0' and ka(1) = '0' and kb(1) = '0' then
              st <= S_ASLEEP; n_ent <= n_ent + 1;
            end if;
          when S_ASLEEP =>
            slp_cyc <= slp_cyc + 1;
            gt_req <= gt_pd_en;
            if sq(1) = '0' or not all1(mon_c_idle) then dirty <= '1'; end if;
            if cmd_wake then
              if ilock_en = '1' and (vok = '0' or ov_fault = '1') then
                wake_ref <= '1'; n_wref <= n_wref + 1;
              else
                st <= S_GTUP; gt_req <= '0';
              end if;
            end if;
          when S_GTUP =>
            gt_req <= '0';
            if kg(1) = '0' then st <= S_RUN; run_req <= '1'; end if;
          when S_RUN =>
            run_req <= '1';
            if ce_c_r = '1' and ka(1) = '1' and kb(1) = '1' then
              st <= S_SETTLE; cnt <= (others => '0');
            end if;
          when S_SETTLE =>
            if cnt = SETTLE - 1 then st <= S_AWAKE; n_wake <= n_wake + 1;
            else cnt <= cnt + 1; end if;
        end case;
        if cmd_sleep and st /= S_AWAKE then
          refused <= '1'; cause <= '0' & x"02"; n_ref <= n_ref + 1;
        end if;
      end if;

      -- the 64-bit asleep counter's high word, latched by a read of the low word
      if lre = '1' and to_integer(unsigned(lra)) = 11 then slp_hi_l <= std_logic_vector(slp_cyc(63 downto 32)); end if;
    end if;
  end process;

  -- ---- the register page (combinational; the shim registers it) ----------------------------
  pr : process(lra, never_sleep, gt_pd_en, ilock_en, st, refused, acc_asleep, vok, kg, ov_fault,
                wake_ref, se, mon_c_err, rst_pend, dirty, cause, ce_c_r, ka, kb, n_ent, n_ref,
                n_wake, n_acc, n_wref, slp_cyc, slp_hi_l, vvalid, vcode, sidl, mon_c_idle,
                prb_last, prb_rlast, prb_seen)
    variable r : std_logic_vector(31 downto 0);
    variable w : natural;
  begin
    r := (others => '0');
    w := to_integer(unsigned(lra));
    case w is
      when 0 => r := ID_MAGIC;
      when 1 => r := x"00000001";
      when 2 =>
        r(7 downto 0) := std_logic_vector(to_unsigned(NMON_A mod 256, 8));
        r(15 downto 8) := std_logic_vector(to_unsigned(NMON_C mod 256, 8));
        if HAS_GT then r(16) := '1'; end if;
        r(19 downto 17) := std_logic_vector(to_unsigned(NSLR mod 8, 3));
        r(31 downto 20) := std_logic_vector(to_unsigned((WIN / 4096) mod 4096, 12));
      when 4 => r(0) := never_sleep; r(1) := gt_pd_en; r(2) := ilock_en;
      when 5 =>
        if st = S_AWAKE then r(0) := '1'; end if;
        if st = S_ASLEEP then r(1) := '1'; end if;
        r(2) := refused; r(3) := acc_asleep; r(4) := vok; r(5) := kg(1);
        r(6) := ov_fault; r(7) := wake_ref; r(8) := se(1) or mon_c_err; r(9) := rst_pend;
        r(10) := dirty;
        r(15 downto 12) := st_code(st);
        r(23 downto 16) := cause(7 downto 0);
        r(24) := ce_c_r; r(25) := ka(1); r(26) := kb(1); r(27) := kg(1); r(28) := cause(8);
      when 6 => r := std_logic_vector(n_ent);
      when 7 => r := std_logic_vector(n_ref);
      when 8 => r := std_logic_vector(n_wake);
      when 9 => r := std_logic_vector(n_acc);
      when 10 => r := std_logic_vector(n_wref);
      when 11 => r := std_logic_vector(slp_cyc(31 downto 0));
      when 12 => r := slp_hi_l;
      when 13 to 15 =>
        if w - 13 < NSLR then
          if vvalid(w - 13) = '1' then
            r(31) := '1'; r(15 downto 0) := std_logic_vector(vcode(w - 13));
          end if;
        end if;
      when 16 =>
        for i in 0 to NMON_A - 1 loop
          if i < 32 then r(i) := sidl(1)(i); end if;
        end loop;
      when 17 =>
        for i in 0 to NMON_C - 1 loop
          if i < 32 then r(i) := mon_c_idle(i); end if;
        end loop;
      when 18 => r := prb_last;
      when 19 => r(1 downto 0) := prb_rlast; r(31) := prb_seen;
      when others => null;
    end case;
    lrd <= r;
  end process;
end architecture;
