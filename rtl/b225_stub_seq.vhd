-- rtl/b225_stub_seq.vhd -- the clk_core job source of the B gate design (plan
-- docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 20; hw/jc/b225/).  It stands in
-- for everything of llama_top that talks to rtl/gdn_bsplit.vhd on clk_core, so the split B
-- is kept, placed and timed as the card has it without a host or a sequencer:
--   * the job source: issues unit-B jobs (fields from an LFSR, the unit mostly U_B, the
--     ordinal below the 27B shape's 48 GDN layers), waits for u_done_b and acknowledges it;
--   * the region file: a dual-port RAM written by B's uw_* port and read by its ur_* port
--     with llama_top's two-cycle read (address registered, data registered: "address
--     issued at k, consumed at k-2", gdn_bsplit's S_QRD), so B's y really comes back;
--   * the exponent table read (b_exp_region/b_exp_seg -> exp_rd_data, one cycle);
--   * the token handshake (tok_done_i/tok_ack), b_seq_rst, tok_pos and the qkv exponents;
--   * the static state and constant bases (bst_state_base, bst_const_base: written once
--     after reset, as the host writes them before the first token);
--   * the norm gain fetch's master (nf_*, llama_top's `gvr.gwh` side of rtl/b_nfx.vhd):
--     asks for the shared read channel (nf_want), waits for nf_own, reads one 16-beat
--     burst, gives it back.
-- Everything B and the fetch return is folded into `obs` through registers, so synthesis
-- can trim nothing.  It computes nothing anyone checks: it is timing harness.  No
-- hardware access of any kind.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity b225_stub_seq is
  generic(
    NLY      : positive := 48;      -- GDN layers of the shape (27B: 48)
    C_MAXPOS : positive := 16384;
    U_B      : natural  := 1        -- llama_map_pkg's unit number of B
  );
  port(
    clk, rst : in std_logic;
    -- D's job fields and the unit handshake
    job_issue   : out std_logic;
    job_unit    : out unsigned(2 downto 0);
    job_dst     : out unsigned(7 downto 0);
    job_n_rows  : out unsigned(31 downto 0);
    job_epoch   : out unsigned(3 downto 0);
    job_ordinal : out unsigned(7 downto 0);
    u_ack_b     : out std_logic;
    u_ready_b   : in  std_logic;
    u_done_b    : in  std_logic;
    u_err_b     : in  std_logic;
    u_done_epoch_b : in std_logic_vector(3 downto 0);
    u_y_exp_b      : in std_logic_vector(15 downto 0);
    -- the region file, B's slot
    el_rdata  : out signed(15 downto 0);
    ur_en_b   : in  std_logic;
    ur_reg_b  : in  std_logic_vector(7 downto 0);
    ur_addr_b : in  std_logic_vector(15 downto 0);
    uw_en_b   : in  std_logic;
    uw_reg_b  : in  std_logic_vector(7 downto 0);
    uw_addr_b : in  std_logic_vector(15 downto 0);
    uw_data_b : in  std_logic_vector(15 downto 0);
    -- token, bases, exponents
    tok_done_i : out std_logic;
    tok_ack    : out std_logic;
    bst_done_i : in  std_logic;
    bst_err_i  : in  std_logic;
    bst_busy_i : in  std_logic;
    bst_state_base : out std_logic_vector(32 downto 0);
    bst_const_base : out std_logic_vector(32 downto 0);
    b_seq_rst    : out std_logic;
    exp_rd_data  : out signed(15 downto 0);
    exp_rd_valid : out std_logic;
    qkv_exp_0    : out signed(7 downto 0);
    qkv_exp_1    : out signed(7 downto 0);
    qkv_exp_2    : out signed(7 downto 0);
    tok_pos      : out natural range 0 to C_MAXPOS-1;
    b_exp_region : in  unsigned(7 downto 0);
    b_exp_seg    : in  unsigned(1 downto 0);
    f_lost_b     : in  std_logic;
    -- the norm gain fetch's master (clk side of rtl/b_nfx.vhd)
    nf_arvalid : out std_logic;
    nf_araddr  : out std_logic_vector(32 downto 0);
    nf_arlen   : out std_logic_vector(7 downto 0);
    nf_arready : in  std_logic;
    nf_rvalid  : in  std_logic;
    nf_rready  : out std_logic;
    nf_rdata   : in  std_logic_vector(255 downto 0);
    nf_rlast   : in  std_logic;
    nf_rresp   : in  std_logic_vector(1 downto 0);
    nf_want    : out std_logic;
    nf_own     : in  std_logic;
    obs        : out std_logic
  );
end entity;

architecture rtl of b225_stub_seq is
  signal lf : unsigned(31 downto 0) := x"B225C0DE";
  -- the region file: 4096 x 16, write port from uw_*, read port from ur_*
  type ram_t is array(0 to 4095) of std_logic_vector(15 downto 0);
  signal ram : ram_t := (others => (others => '0'));
  signal ra_r : unsigned(11 downto 0) := (others => '0');
  signal rd_r : std_logic_vector(15 downto 0) := (others => '0');
  type jst_t is (J_INIT, J_IDLE, J_WAIT, J_ACK);
  signal jst : jst_t := J_INIT;
  signal gap : unsigned(3 downto 0) := (others => '0');
  type nst_t is (N_IDLE, N_OWN, N_AR, N_R, N_REL);
  signal nst : nst_t := N_IDLE;
  signal nacc : std_logic_vector(255 downto 0) := (others => '0');
  signal acc  : std_logic_vector(31 downto 0) := (others => '0');
  signal o    : std_logic := '0';
  signal ex_r : signed(15 downto 0) := (others => '0');
  signal ex_v : std_logic := '0';

  function xr (v : std_logic_vector) return std_logic is
    variable r : std_logic := '0';
  begin
    for i in v'range loop r := r xor v(i); end loop;
    return r;
  end function;
begin
  el_rdata     <= signed(rd_r);
  exp_rd_data  <= ex_r;
  exp_rd_valid <= ex_v;
  obs          <= o;

  -- the region file (llama_top's two-cycle element read)
  p_ram : process(clk)
  begin
    if rising_edge(clk) then
      if uw_en_b = '1' then
        ram(to_integer(unsigned(uw_addr_b(11 downto 0)) xor
                       (unsigned(uw_reg_b(3 downto 0)) & x"00"))) <= uw_data_b;
      end if;
      if ur_en_b = '1' then
        ra_r <= unsigned(ur_addr_b(11 downto 0)) xor (unsigned(ur_reg_b(3 downto 0)) & x"00");
      end if;
      rd_r <= ram(to_integer(ra_r));
    end if;
  end process;

  p_seq : process(clk)
    variable v : std_logic_vector(31 downto 0);
  begin
    if rising_edge(clk) then
      -- 32-bit Galois LFSR (a450_tg's taps)
      if lf(0) = '1' then lf <= ('0' & lf(31 downto 1)) xor x"80200003";
      else lf <= '0' & lf(31 downto 1); end if;
      job_issue <= '0'; u_ack_b <= '0'; tok_done_i <= '0'; tok_ack <= '0'; b_seq_rst <= '0';
      -- the exponent table read: one cycle, a function of the address and the LFSR
      ex_r <= signed(std_logic_vector(lf(15 downto 0)) xor
                     (x"00" & std_logic_vector(b_exp_region(5 downto 0)) & std_logic_vector(b_exp_seg)));
      ex_v <= lf(3);
      -- the token position and the qkv exponents: quasi-static on the card, LFSR here
      if jst = J_IDLE then
        tok_pos   <= to_integer(lf(13 downto 0)) mod C_MAXPOS;
        qkv_exp_0 <= signed(lf(7 downto 0));
        qkv_exp_1 <= signed(lf(15 downto 8));
        qkv_exp_2 <= signed(lf(23 downto 16));
      end if;
      case jst is
        when J_INIT =>
          -- the host's static bases, written once
          bst_state_base <= std_logic_vector(lf) & '0';
          bst_const_base <= '0' & std_logic_vector(lf(15 downto 0)) & std_logic_vector(lf(31 downto 16));
          jst <= J_IDLE;
        when J_IDLE =>
          if u_ready_b = '1' and lf(0) = '1' then
            job_issue <= '1';
            if lf(3 downto 2) /= "00" then job_unit <= to_unsigned(U_B, 3);
            else job_unit <= lf(6 downto 4); end if;
            job_dst     <= lf(11 downto 4);
            job_n_rows  <= x"0000" & "000" & lf(12 downto 0);
            job_epoch   <= lf(19 downto 16);
            job_ordinal <= to_unsigned(to_integer(lf(29 downto 24)) mod NLY, 8);
            jst <= J_WAIT;
          end if;
          -- a token advance and a sequence reset between jobs, as the sequencer issues them
          if lf(9 downto 6) = "1111" then tok_done_i <= '1'; tok_ack <= '1'; end if;
          if lf(14 downto 10) = "11111" then b_seq_rst <= '1'; end if;
        when J_WAIT =>
          if u_done_b = '1' then jst <= J_ACK; gap <= lf(3 downto 0); end if;
          if u_ready_b = '1' and u_done_b = '0' and lf(31 downto 28) = "1111" then jst <= J_IDLE; end if;
        when J_ACK =>
          if gap = 0 then u_ack_b <= '1'; jst <= J_IDLE; else gap <= gap - 1; end if;
      end case;

      -- the norm gain fetch: want, own, one 16-beat burst, release
      case nst is
        when N_IDLE =>
          nf_arvalid <= '0'; nf_rready <= '0';
          if lf(5 downto 0) = "101101" then nf_want <= '1'; nst <= N_OWN; end if;
        when N_OWN =>
          if nf_own = '1' then
            nf_arvalid <= '1';
            nf_araddr  <= std_logic_vector(lf(23 downto 0)) & "000000000";
            nf_arlen   <= x"0F";
            nst <= N_AR;
          end if;
        when N_AR =>
          if nf_arready = '1' then nf_arvalid <= '0'; nf_rready <= '1'; nst <= N_R; end if;
        when N_R =>
          if nf_rvalid = '1' then
            nacc <= nacc xor nf_rdata;
            if nf_rlast = '1' then nf_rready <= '0'; nf_want <= '0'; nst <= N_REL; end if;
          end if;
        when N_REL =>
          if nf_own = '0' then nst <= N_IDLE; end if;
      end case;

      -- observe everything B and the fetch emit
      v := acc;
      v(15 downto 0) := v(15 downto 0) xor u_y_exp_b xor rd_r;
      v(19 downto 16) := v(19 downto 16) xor u_done_epoch_b;
      v(27 downto 20) := v(27 downto 20) xor std_logic_vector(b_exp_region);
      v(29 downto 28) := v(29 downto 28) xor std_logic_vector(b_exp_seg) xor nf_rresp;
      v(30) := v(30) xor u_err_b xor bst_done_i xor bst_err_i xor bst_busy_i xor f_lost_b;
      v(31) := v(31) xor u_done_b xor nf_rlast xor xr(nacc);
      acc <= v(30 downto 0) & v(31);
      o <= xr(acc);

      if rst = '1' then
        jst <= J_INIT; nst <= N_IDLE; nf_want <= '0'; nf_arvalid <= '0'; nf_rready <= '0';
        acc <= (others => '0'); nacc <= (others => '0');
      end if;
    end if;
  end process;
end architecture;
