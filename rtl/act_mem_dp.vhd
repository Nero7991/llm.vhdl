-- rtl/act_mem_dp.vhd -- subsystem A's activation memory with a write clock and a read
-- clock (a450 spec 2.2).  Same organisation and the same 1-cycle registered read as
-- rtl/act_mem_striped.vhd: word = BLK elements of W bits, element a lives in word a/BLK at
-- lane a mod BLK.  Written on the core clock by the existing load path, read on aclk_a by
-- rtl/mv_dist.vhd.  The sequencer loads x before it starts a job and does not write it
-- during one, so no address is ever read and written in the same cycle pair.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.util_pkg.all;

entity act_mem_dp is
  generic(
    ELEMS : positive := 17408;
    BLK   : positive := 32;
    W     : positive := 16;
    GL    : positive := 8           -- elements per group write (the region file's LANES)
  );
  port(
    wclk   : in  std_logic;
    we     : in  std_logic;
    waddr  : in  std_logic_vector(clog2(ELEMS)-1 downto 0);
    wdata  : in  std_logic_vector(W-1 downto 0);
    -- the group write (a-job-overhead plan, F3): GL elements of group `gaddr`, i.e.
    -- elements gaddr*GL .. gaddr*GL+GL-1, lane l written iff gbe(l).  Same clock and same
    -- word organisation as the element write; never in the same cycle as it.
    gwe    : in  std_logic := '0';
    gaddr  : in  std_logic_vector(15 downto 0) := (others => '0');
    gdata  : in  std_logic_vector(GL*W-1 downto 0) := (others => '0');
    gbe    : in  std_logic_vector(GL-1 downto 0) := (others => '0');
    rclk   : in  std_logic;
    rbaddr : in  std_logic_vector(clog2((ELEMS+BLK-1)/BLK)-1 downto 0);
    rdata  : out std_logic_vector(BLK*W-1 downto 0)
  );
end entity;

architecture rtl of act_mem_dp is
  constant WORDS : positive := (ELEMS + BLK - 1) / BLK;
  constant GPB   : positive := BLK / GL;                 -- groups per word (4 on the card)
  -- a group must not straddle two words
  constant CHK_GL : natural := 0 - (BLK mod GL);
  type mem_t is array(0 to WORDS-1) of std_logic_vector(BLK*W-1 downto 0);
  signal mem : mem_t := (others => (others => '0'));
  attribute ram_style : string;
  attribute ram_style of mem : signal is "block";
  signal rw : std_logic_vector(BLK*W-1 downto 0) := (others => '0');
begin
  -- One write port in the shape of UG901's byte-wide write enable RAM (simple dual port,
  -- two clocks): one word address, one enable per lane, one data word, all formed in the
  -- same cycle from whichever write is active, then a single per-lane write loop.  The
  -- group write used to be a second address and lane pattern in this process; Vivado
  -- cannot map two patterns onto one block RAM write port, reported Synth 8-6849 and built
  -- the memory from LUTRAM (docs/debugging/2026-11-19_a450-xg-xmem-lutram.md).  The write
  -- timing is unchanged: a write presented on edge k is in mem after edge k, as before.
  wr : process(wclk)
    variable a, g, gq, wa : integer;
    variable lwe : std_logic_vector(BLK-1 downto 0);
    variable wd  : std_logic_vector(BLK*W-1 downto 0);
  begin
    if rising_edge(wclk) then
      assert not (we = '1' and gwe = '1')
        report "act_mem_dp: an element write and a group write in one cycle" severity failure;
      if gwe = '1' then
        -- the group's word; lane j written iff it lies in group gq of that word and its
        -- element's gbe bit is set; gdata replicated across the GPB groups of the word
        g  := to_integer(unsigned(gaddr));
        wa := g / GPB;
        gq := g mod GPB;
        for j in 0 to BLK-1 loop
          if j / GL = gq then
            lwe(j) := gbe(j mod GL);
          else
            lwe(j) := '0';
          end if;
          wd((j+1)*W-1 downto j*W) := gdata(((j mod GL)+1)*W-1 downto (j mod GL)*W);
        end loop;
      else
        -- the element's word; lane a mod BLK written iff we; wdata replicated on all lanes
        a  := to_integer(unsigned(waddr));
        wa := a / BLK;
        for j in 0 to BLK-1 loop
          if a mod BLK = j then
            lwe(j) := we;
          else
            lwe(j) := '0';
          end if;
          wd((j+1)*W-1 downto j*W) := wdata;
        end loop;
      end if;
      for j in 0 to BLK-1 loop
        if lwe(j) = '1' then
          mem(wa)((j+1)*W-1 downto j*W) <= wd((j+1)*W-1 downto j*W);
        end if;
      end loop;
    end if;
  end process;

  rd : process(rclk)
  begin
    if rising_edge(rclk) then
      rw <= mem(to_integer(unsigned(rbaddr)));
    end if;
  end process;
  rdata <= rw;
end architecture;
