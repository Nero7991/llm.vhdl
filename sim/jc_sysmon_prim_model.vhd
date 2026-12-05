-- sim/jc_sysmon_prim_model.vhd -- BEHAVIOURAL MODEL of hw/jc/sysmon/rtl/jc_sysmon_prim.vhd
-- for GHDL (2026-12-03). GHDL has no UNISIM, so the GHDL gate (sim/regress.sh scans rtl/,
-- sim/, tb/) resolves the entity jc_sysmon_prim to THIS file; a Vivado build adds the real
-- one and never this. Same entity name, generics and ports; the same one-register stage on
-- every DRP signal. A DEN read of 0x00/0x01/0x02/0x06 returns, LAT cycles later, the code
-- jc_sysmon_model_pkg.sm_model_code(slr, channel, k) for the k-th read of that channel; 0x20..
-- 0x23 / 0x24..0x27 return the max / min of the codes it has returned for those four (0x0000 /
-- 0xFFFF before any), as the SYSMON's own max/min registers would; any other address 0. ALM[0] is high while the last temperature code read is above
-- 0xB794 (INIT_50, 85 C); OT and the JTAG busy flag stay low. It models the DRP handshake, not the ADC.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.jc_sysmon_model_pkg.all;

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
    sm_jtag   : out std_logic_vector(NSLR-1 downto 0));
end entity;

architecture model of jc_sysmon_prim is
  constant LAT : positive := 6;
begin
  sm_ot <= (others => '0');
  sm_jtag <= (others => '0');
  g : for s in 0 to NSLR-1 generate
    process(dclk)
      type karr is array (0 to SM_NCH-1) of natural;
      type carr is array (0 to SM_NCH-1) of unsigned(15 downto 0);
      variable k : karr := (others => 0);
      variable hmax : carr := (others => x"0000");
      variable hmin : carr := (others => x"FFFF");
      variable busy : natural := 0;
      variable a : std_logic_vector(7 downto 0);
      variable ch : integer;
      variable code : unsigned(15 downto 0) := (others => '0');
      variable den_q : std_logic := '0';
      variable daddr_q : std_logic_vector(7 downto 0) := (others => '0');
    begin
      if rising_edge(dclk) then
        drp_drdy(s) <= '0';
        if busy > 0 then
          busy := busy - 1;
          if busy = 0 then
            ch := sm_channel(a);
            if ch >= 2 * SM_NCH then
              code := hmin(ch - 2 * SM_NCH);
            elsif ch >= SM_NCH then
              code := hmax(ch - SM_NCH);
            elsif ch >= 0 then
              code := sm_model_code(s, ch, k(ch));
              k(ch) := k(ch) + 1;
              if code > hmax(ch) then hmax(ch) := code; end if;
              if code < hmin(ch) then hmin(ch) := code; end if;
              if ch = 0 then
                if code > x"B794" then sm_alm0(s) <= '1'; else sm_alm0(s) <= '0'; end if;
              end if;
            else
              code := (others => '0');
            end if;
            drp_do(16*s+15 downto 16*s) <= std_logic_vector(code);
            drp_drdy(s) <= '1';
          end if;
        elsif den_q = '1' then
          a := daddr_q;
          busy := LAT;
        end if;
        den_q := drp_den(s);
        daddr_q := drp_daddr(8*s+7 downto 8*s);
      end if;
    end process;
  end generate;
end architecture;
