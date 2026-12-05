-- hw/jc/sysmon/rtl/jc_sysmon_prim.vhd -- the Jungle Cat's two SYSMONE4s for the card's fabric
-- readout (rtl/jc_sysmon_win.vhd, 2026-12-03). Plain VHDL (it sits under the module-reference
-- top rtl/jc_tok_top.vhd). NOT in rtl/: GHDL has no UNISIM, so the GHDL gate resolves this
-- entity to the behavioural model sim/jc_sysmon_prim_model.vhd (same entity, same ports);
-- a Vivado build adds THIS file (hw/jc/card/build_card.tcl, sim/elab_check_run.sh).
--
-- SITES (MEASURED, hw/jc/census/jc_sysmon_probe.vhd header): SYSMONE4_X0Y0 = SLR0 (master),
-- SYSMONE4_X0Y1 = SLR1 (SSIT slave 0). The card XDC LOCs u_sm0 / u_sm1 there under JC_SYSMON=1
-- (gen_jc_card.py), so DRP lane s is SLR s by construction, and build_card.tcl refuses a build
-- whose SYSMONE4 census is not exactly these two at these sites.
--
-- GENERICS: the silicon-proven probe's (jc_sysmon_probe.vhd, wizard system_management_wiz
-- v1.3 generation; both SLRs' VCCINT/VCCAUX/VCCBRAM read right on silicon, 2026-11-03) with
-- two changes (Fable review 2026-12-03, ruling (c)):
--   * INIT_42[15:8], the ADC clock divider, is ADC_DIV: DCLK here is clk_core
--     (JC_CLK_CORE_MHZ, 200 by default), not CFGMCLK. ADC_DIV = ceil(CLK_MHZ / 4) keeps
--     ADCCLK <= 4 MHz (UG580 limit 5.2 MHz; the wizard targets 5).
--   * NO VUSER channels: INIT_46 = 0 (none sequenced), INIT_45 and the SYSMON_VUSERn_*
--     generics at their defaults. The probe's eight VUSERs lengthened every sequence and SM1's
--     bank assignment is an open question (docs/debugging/2026-11-03_jc-gty-slr1-...); none is
--     read here.
-- SM1's INIT_48 = 0x4701 (VCCINT/AUX/BRAM sequenced on the SSIT slave) is NOT the wizard's
-- (its slave panel offers temperature only, 0x0100); it is the probe's deviation, which read
-- right on silicon. Wizard-unsupported, kept because silicon beats the panel.
-- INIT_53 = 0xCBA3 is the wizard's: OT upper 0xCBA3 (124.9 C) with bits [3:0] = 0011, the
-- device's own automatic over-temperature shutdown, the default with or without this block.
-- No other automatic action anywhere: the readout only reports.
--
-- DRP: one register stage on every DRP signal in and out of each primitive (SLR1's site is
-- across an SLR boundary from the readout FSM; the FSM waits for DRDY, so latency is free).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
library unisim;
use unisim.vcomponents.all;

entity jc_sysmon_prim is
  generic(NSLR : positive := 2; ADC_DIV : natural := 50);
  port(
    dclk      : in  std_logic;
    drp_daddr : in  std_logic_vector(8*NSLR-1 downto 0);
    drp_den   : in  std_logic_vector(NSLR-1 downto 0);
    drp_drdy  : out std_logic_vector(NSLR-1 downto 0);
    drp_do    : out std_logic_vector(16*NSLR-1 downto 0);
    sm_ot     : out std_logic_vector(NSLR-1 downto 0);
    sm_alm0   : out std_logic_vector(NSLR-1 downto 0);
    sm_jtag   : out std_logic_vector(NSLR-1 downto 0));   -- JTAGBUSY or JTAGLOCKED, registered
end entity;

architecture rtl of jc_sysmon_prim is
  -- the VU35P has exactly two SLRs; anything else is an out-of-range constant
  constant NSLR_IS_2 : natural range 2 to 2 := NSLR;
  -- ADCCLK = DCLK / ADC_DIV must stay <= 5.2 MHz: 8..255 covers 32..250 MHz DCLK
  constant DIV_OK : natural range 8 to 255 := ADC_DIV;
  constant INIT42 : std_logic_vector(15 downto 0) :=
    std_logic_vector(to_unsigned(ADC_DIV, 8)) & x"00";
  signal daddr_q : std_logic_vector(15 downto 0) := (others => '0');
  signal den_q, drdy_i, drdy_q, ot_i, jb_i, jl_i, jt_q : std_logic_vector(1 downto 0) := (others => '0');
  signal do_i, do_q : std_logic_vector(31 downto 0) := (others => '0');
  signal alm0_i, alm1_i : std_logic_vector(15 downto 0);
begin
  process(dclk)
  begin
    if rising_edge(dclk) then
      daddr_q <= drp_daddr;  den_q <= drp_den;
      drdy_q <= drdy_i;      do_q <= do_i;
      jt_q <= jb_i or jl_i;
    end if;
  end process;
  drp_drdy <= drdy_q;
  drp_do   <= do_q;
  sm_ot    <= ot_i;
  sm_alm0  <= alm1_i(0) & alm0_i(0);
  sm_jtag  <= jt_q;

  -- SLR0, master. Generics = jc_sysmon_probe.vhd u_sm0 (wizard inst_sysmon) but INIT_42 and
  -- the VUSERs.
  u_sm0 : SYSMONE4
    generic map (
      COMMON_N_SOURCE => X"FFFF",
      INIT_40 => X"0000", INIT_41 => X"2F90", INIT_42 => INIT42,  INIT_43 => X"200F",
      INIT_44 => X"0000", INIT_45 => X"0000", INIT_46 => X"0000", INIT_47 => X"0000",
      INIT_48 => X"4F01", INIT_49 => X"0000", INIT_4A => X"0000", INIT_4B => X"0000",
      INIT_4C => X"0000", INIT_4D => X"0000", INIT_4E => X"0000", INIT_4F => X"0000",
      INIT_50 => X"B794", INIT_51 => X"4E81", INIT_52 => X"A147", INIT_53 => X"CBA3",
      INIT_54 => X"AB02", INIT_55 => X"4963", INIT_56 => X"9555", INIT_57 => X"B00A",
      INIT_58 => X"4E81", INIT_59 => X"4963", INIT_5A => X"4963", INIT_5B => X"9A74",
      INIT_5C => X"4963", INIT_5D => X"451E", INIT_5E => X"451E", INIT_5F => X"91EB",
      INIT_60 => X"9A74", INIT_61 => X"9A74", INIT_62 => X"9A74", INIT_63 => X"9A74",
      INIT_68 => X"98BF", INIT_69 => X"98BF", INIT_6A => X"98BF", INIT_6B => X"98BF",
      INIT_7A => X"0000", INIT_7B => X"0000", INIT_7C => X"0000", INIT_7D => X"0000",
      SIM_DEVICE => "ULTRASCALE_PLUS", SIM_MONITOR_FILE => "design.dat" )
    port map (
      ADC_DATA => open, ALM => alm0_i, BUSY => open, CHANNEL => open,
      DO => do_i(15 downto 0), DRDY => drdy_i(0), EOC => open, EOS => open,
      I2C_SCLK_TS => open, I2C_SDA_TS => open, JTAGBUSY => jb_i(0),
      JTAGLOCKED => jl_i(0), JTAGMODIFIED => open, MUXADDR => open, OT => ot_i(0),
      SMBALERT_TS => open,
      CONVST => '0', CONVSTCLK => '0', DADDR => daddr_q(7 downto 0), DCLK => dclk,
      DEN => den_q(0), DI => (others => '0'), DWE => '0',
      I2C_SCLK => '0', I2C_SDA => '0', RESET => '0',
      VAUXN => (others => '0'), VAUXP => (others => '0'), VN => '0', VP => '0' );

  -- SLR1, SSIT slave 0. Generics = jc_sysmon_probe.vhd u_sm1 but INIT_42 and the VUSERs.
  u_sm1 : SYSMONE4
    generic map (
      COMMON_N_SOURCE => X"FFFF",
      INIT_40 => X"0000", INIT_41 => X"2F90", INIT_42 => INIT42,  INIT_43 => X"200F",
      INIT_44 => X"0000", INIT_45 => X"0000", INIT_46 => X"0000", INIT_47 => X"0000",
      INIT_48 => X"4701", INIT_49 => X"0000", INIT_4A => X"0000", INIT_4B => X"0000",
      INIT_4C => X"0000", INIT_4D => X"0000", INIT_4E => X"0000", INIT_4F => X"0000",
      INIT_50 => X"B794", INIT_51 => X"4E81", INIT_52 => X"A147", INIT_53 => X"CBA3",
      INIT_54 => X"AB02", INIT_55 => X"4963", INIT_56 => X"9555", INIT_57 => X"B00A",
      INIT_58 => X"4E81", INIT_59 => X"4963", INIT_5A => X"4963", INIT_5B => X"9A74",
      INIT_5C => X"4963", INIT_5D => X"451E", INIT_5E => X"451E", INIT_5F => X"91EB",
      INIT_60 => X"9A74", INIT_61 => X"4DA7", INIT_62 => X"9A74", INIT_63 => X"9A74",
      INIT_68 => X"98BF", INIT_69 => X"4BF2", INIT_6A => X"98BF", INIT_6B => X"98BF",
      INIT_7A => X"0000", INIT_7B => X"0000", INIT_7C => X"0000", INIT_7D => X"0000",
      SIM_DEVICE => "ULTRASCALE_PLUS", SIM_MONITOR_FILE => "design.dat" )
    port map (
      ADC_DATA => open, ALM => alm1_i, BUSY => open, CHANNEL => open,
      DO => do_i(31 downto 16), DRDY => drdy_i(1), EOC => open, EOS => open,
      I2C_SCLK_TS => open, I2C_SDA_TS => open, JTAGBUSY => jb_i(1),
      JTAGLOCKED => jl_i(1), JTAGMODIFIED => open, MUXADDR => open, OT => ot_i(1),
      SMBALERT_TS => open,
      CONVST => '0', CONVSTCLK => '0', DADDR => daddr_q(15 downto 8), DCLK => dclk,
      DEN => den_q(1), DI => (others => '0'), DWE => '0',
      I2C_SCLK => '0', I2C_SDA => '0', RESET => '0',
      VAUXN => (others => '0'), VAUXP => (others => '0'), VN => '0', VP => '0' );
end architecture;
