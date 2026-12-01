-- rtl/l2norm_rs.vhd
-- The per-head L2 norm of subsystem B 2.1.3, both output paths, pipelined.
--
-- WHY A SEPARATE UNIT FROM rmsnorm_rs.  They look alike and are not the same
-- function.  B 2.1.3: this divides by sqrt(ssq), NOT sqrt(mean); it produces
-- TWO differently-quantized outputs per element; it has no weight multiply;
-- its output exponents are FIXED (15 and 18) rather than derived from
-- max|raw|, so there is no magnitude scan and no shift_total; and it carries a
-- deliberate divergence from ggml at ssq = 0.  Folding it into rmsnorm_rs as a
-- mode would put a scan it never needs in series with a path it does.
--
-- THE RECIPE, pinned here because 2.1.3 defers it to section 3 and section 3
-- had not pinned it.
--
-- CORRECTED 2026-08-25, the same night it was first written.  The first
-- version collapsed the rsqrt to a Q-scaled INTEGER, `inv = rsqrt_q(ssq<<Q,Q)
-- = round(2^Q/sqrt(ssq))`, and that is numerically broken at this unit's own
-- operating point.  2.1.3's segment requantizer normalises amax to msb 14, so
-- post-silu head mantissas sit near 2^13-2^14 BY DESIGN and ssq lands around
-- 2^33-2^37.  There `2^18/sqrt(ssq)` rounds to 1, and `2^18/sqrt(128*ssq)`
-- rounds to ZERO:
--
--     |x|     ssq      inv_k  inv_q   k_n got/true      q_s got/true
--     32768   2^37       1      0     4096/2896  +41%     0/2048  -100%
--     16384   2^35       1      0     2048/2896  -29%     0/2048  -100%
--      8192   2^33       3      0     3072/2896   +6%     0/2048  -100%
--
-- The whole q path emitted zeros over the normal input range, and the first
-- testbench CERTIFIED it, because its golden was computed from the same
-- recipe: golden and DUT rounded the same scalar to the same 0 and agreed
-- perfectly.  Bit-exactness against a twice-transcribed recipe proves
-- transcription, not adequacy.  sim/tb_l2norm_rs.vhd now carries an
-- INDEPENDENT real-valued accuracy assertion for exactly this reason.
--
-- The corrected recipe never collapses the rsqrt.  It keeps the Newton
-- engine's Q30 mantissa and applies its exponent as a per-invocation SCALAR
-- SHIFT at emit -- which is the shift_total/emit_bias machinery rmsnorm_rs
-- already closes at 300.8 MHz:
--
--   ssq  = sum xm[i]^2                                u38, |xm| <= 32768
--   -- k path: rsqrt argument is ssq itself
--   m_k  = msb(ssq)          he_k = m_k / 2      (floor; sqrt2 fold if odd)
--   y_k  = Q30 Newton rsqrt of ssq normalised to [1,2)
--   k_n[i] = sat16( round_shift( xm[i] * y_k, 15 + he_k ) )      -- exp 15
--   -- q path: the 1/sqrt(128) fold is a SHIFT OF THE ARGUMENT
--   m_q  = msb(ssq << 7)     he_q = m_q / 2      (same rule)
--   y_q  = Q30 Newton rsqrt of (ssq << 7) normalised to [1,2)
--   q_s[i] = sat16( round_shift( xm[i] * y_q, 12 + he_q ) )      -- exp 18
--
-- because 1/sqrt(v) = (y/2^30) * 2^-he exactly, so
-- xm * 2^OUT / sqrt(v) = xm * y >> (30 - OUT + he).
--
-- **Q CANCELS OUT ENTIRELY**, and the previous version's "Q = 18 is forced by
-- s64 and the <<7 fold" derivation was an artifact of the broken form, not a
-- constraint on the problem.  The generic is gone.  Measured against the real
-- ratio this is exact to 0.0% at every magnitude above, where the old form
-- was between -100% and +41%.
--
-- The exponent CANCELS and that is why none appears here: xm has exponent e,
-- so x_real = xm*2^-e and sqrt(ssq_real) = sqrt(ssq)*2^-e, and the ratio is
-- xm/sqrt(ssq) with no e in it.  rmsnorm needs x_exp because its mean is not
-- scale-free; this does not.
--
-- THE 1/sqrt(128) FOLD IS A SHIFT OF THE ARGUMENT, NOT OF THE OUTPUT, and
-- 2.1.3 is specific about that.  sqrt(128) = 8*sqrt(2) is not a power of two,
-- so it cannot be folded as an output shift; folding it into the rsqrt's
-- argument as <<7 costs one extra rsqrt evaluation and no multiply.
--
-- ssq = 0 EMITS ZEROS ON BOTH PATHS.  This is B 2.1.3's deliberate,
-- documented divergence from ggml_l2_norm, which computes 1/max(sqrt(ssq),eps)
-- and therefore emits amplified dust from an all-zero input.  The case is
-- reachable, not theoretical: at position 0 every conv tap but one is masked
-- (1.6), so a single zero projection output produces ssq = 0 for a whole head.
--
-- STRUCTURE.  One operation per state -- never two of {barrel shift, 64-bit
-- add, wide compare, bus mux, multiply} in series.  That rule is not taste; it
-- is what took rmsnorm_rs from 117.2 MHz to 300.8, measured seven times.  See
-- docs/debugging/2026-08-25_rmsnorm-rs-300mhz.md.
library ieee; use ieee.std_logic_1164.all; use ieee.numeric_std.all;
use ieee.math_real.all;
use work.fixed_pkg.all;
use work.fixed_luts_pkg.all;
use work.util_pkg.all;

entity l2norm_rs is
  generic(
    N     : positive := 128;
    LANES : positive := 4
  );
  -- LOG2N and the u38 bound below are DERIVED from N, not hardcoded to 128.
  -- The q path's fold is 1/sqrt(N), applied as a left shift of the rsqrt
  -- argument by log2(N); writing that as a literal 7 makes the unit silently
  -- compute 1/sqrt(128) at any other N, which is precisely the kind of latent
  -- generic that produced rmsnorm_rs's LANES=16 max-reduce bug.  N must be a
  -- power of two for the fold to be a shift at all, so that is asserted rather
  -- than assumed.
  --   ssq <= N * 32768^2 = N * 2^30, so the bound is 2^(30 + log2 N).

  port(
    clk    : in  std_logic;
    rst    : in  std_logic;
    start  : in  std_logic;
    x_mant : in  std_logic_vector(N*16-1 downto 0);
    done   : out std_logic;
    k_mant : out std_logic_vector(N*16-1 downto 0);   -- k path, exponent 15
    q_mant : out std_logic_vector(N*16-1 downto 0)    -- q path, exponent 18
  );
end entity;

architecture rtl of l2norm_rs is
  constant NB : natural := N / LANES;

  constant THREE_Q30   : signed(33 downto 0) := shift_left(to_signed(3, 34), 30);
  constant INV_SQRT2_C : signed(31 downto 0) := to_signed(759250125, 32);

  type state_t is (S_IDLE, S_ACC,
                   S_ARG,                      -- pick this pass's rsqrt argument
                   S_SEED1, S_SEED2, S_RQ, S_RQ_FOLD, S_RQ_FOLD2,
                   S_NEXT,                     -- second rsqrt pass, or emit
                   S_EMIT, S_ZERO);
  signal state : state_t := S_IDLE;

  signal ssq   : signed(63 downto 0) := (others => '0');
  signal pass  : natural range 0 to 1 := 0;    -- 0 = k path, 1 = q path
  -- The rsqrt result is carried as a Q30 MANTISSA plus a scalar shift, never
  -- collapsed to an integer.  That collapse is what broke the first version.
  constant LOG2N    : integer := integer(ceil(log2(real(N))));
  -- SSQ_BITS is the EXPONENT of the exact maximum, not a width: ssq reaches
  -- N * 32768^2 = N * 2^30 = 2^(30 + log2 N), so the bound at S_ARG is
  -- INCLUSIVE and the compare there is <=, matching the statement at :97.
  -- Written as a strict < it rejected x[i] = -32768 for all i -- the largest
  -- legal int16 input -- at severity failure.  Widening the constant to
  -- 31 + LOG2N would also have admitted that vector, but it would have
  -- admitted everything up to 2^38 - 1 with it, i.e. thrown away a factor of
  -- two of overflow detection to fix an off-by-one.  Representing the
  -- inclusive bound does take SSQ_BITS + 1 bits, which is what :90 calls the
  -- u38 bound at N = 128, so the report below names that width and not this
  -- exponent.
  constant SSQ_BITS : integer := 30 + LOG2N;
  -- 2.1.3's fold is 1/sqrt(N) and this unit applies it as a shift, which is
  -- only exact when N is a power of two.
  constant N_POW2_OK : boolean := (2**LOG2N = N);
  signal y_k, y_q   : signed(31 downto 0) := (others => '0');
  -- The 1/sqrt(2) fold product, REGISTERED before it reaches y_k/y_q.  y_k is
  -- absorbed into the lane multiplier's DSP B-input register, so any logic
  -- feeding it lands between two multiplies: with the fold done in the same
  -- cycle the path ran arg -> multiply -> ALU -> 3x CARRY8 -> B, 12 levels, and
  -- the unit closed at 272.3 MHz instead of 300.  Splitting the fold across two
  -- states costs 2 cycles of 319 and buys the 300 MHz back.
  signal fold_p     : signed(63 downto 0) := (others => '0');
  signal fold_odd   : std_logic := '0';
  signal sh_k, sh_q : integer := 15;
  signal bias_k, bias_q : signed(63 downto 0) := (others => '0');

  -- rsqrt, narrowed exactly as rmsnorm_rs narrows it
  signal rq_y, rq_smant, rq_y2 : signed(31 downto 0) := (others => '0');
  signal rq_diff  : signed(33 downto 0) := (others => '0');
  signal rq_yfin  : signed(31 downto 0) := (others => '0');
  signal rq_p, rq_E, rq_sh_r : integer := 0;
  signal rq_up_r  : boolean := false;
  -- mr_m = MREG, mr_m2 = the cascade hop between the two DSPs a 34x32
  -- multiply spans, mr_p = PREG.  See the note at S_RQ.
  signal mr_m, mr_m2, mr_p : signed(65 downto 0) := (others => '0');
  signal rq_step  : natural range 0 to 25 := 0;
  signal arg_r, msq_r, rq_bias_r, rq_sum_r, rq_shifted : signed(63 downto 0)
       := (others => '0');
  signal msb_p : integer := 0;
  signal mant_hold : unsigned(63 downto 0) := (others => '0');

  -- element pipeline
  type s16a is array(0 to LANES-1) of signed(15 downto 0);
  type s32a is array(0 to LANES-1) of signed(31 downto 0);
  type s64a is array(0 to LANES-1) of signed(63 downto 0);
  signal xa, xf : s16a := (others => (others => '0'));
  signal sq     : s32a := (others => (others => '0'));
  signal pk, pq : s64a := (others => (others => '0'));
  -- Task 20c (spec 2.8 item 2, 2026-11-30): the rounding sum is REGISTERED and the
  -- shift and saturate run on the next cycle.  At 225 MHz the one-cycle form ran
  -- bias -> 64-bit add -> variable shift -> sat16 -> k_reg/q_reg, 15 to 19 levels, and
  -- was bclk's worst path (b225_3 full_nb1, -0.217).  ss_k/ss_q are pk+bias_k and
  -- pq+bias_q, the same 64-bit sums; v2/idx2 are v1/idx1 one stage later.  Values and
  -- the done cycle are unchanged (see S_EMIT).
  signal ss_k, ss_q : s64a := (others => (others => '0'));
  signal va, vb, vf, v1, v2 : std_logic := '0';
  signal idx, idxf, idx1, idx2 : natural range 0 to NB := 0;

  signal k_reg, q_reg : std_logic_vector(N*16-1 downto 0) := (others => '0');

  -- sat16 of a 64-bit value, used on both paths.  HOISTED out of the FSM
  -- process 2026-08-29 so the write-decode generate below can call it; the
  -- body is byte-for-byte what the process declared.
  function sat16(v : signed) return signed is
  begin
    if    v >  32767 then return to_signed( 32767, 16);
    elsif v < -32768 then return to_signed(-32768, 16);
    else                  return resize(v, 16);
    end if;
  end function;

  -- ---- the output registers' WRITE DECODE --------------------------------
  -- TRACK READCONV, 2026-08-29.  S_EMIT and S_ZERO used to write k_reg and
  -- q_reg through a slice whose base is a runtime variable:
  --     base := idx1 * LANES;
  --     k_reg((base+k+1)*16-1 downto (base+k)*16) <= ...
  -- MEASURED (TRACK LUTDIET's census, hw/fk33/results/lutdiet_2026-08-29/
  -- census_l2_ctrl.txt): Vivado infers that as an NB-way 16-bit demux per
  -- lane, and at N = 128 / LANES = 4 the two roots `q` and `k` are 8,354 and
  -- 6,710 LUT primitives against a whole-unit CLB LUT count of 14,931.  The
  -- write decode IS this unit, and it carries zero MUXF7 and zero MUXF8, so
  -- the read-mux signature never found it.
  --
  -- This is TRACK WRITEDEC's fix (`51323ca`, rmsnorm_rs 169,746 -> 40,934)
  -- applied to the one unit on B's norm path that WRITEDEC did not own.  Same
  -- shape: a COMBINATIONAL write datum plus a per-word generate carrying a
  -- CONSTANT slice index and a comparator that becomes a clock enable.  No
  -- port moves, no arithmetic moves, no BRAM, no pipeline stage, and `done`
  -- fires on exactly the cycle it always did.
  --
  -- TRAP, recorded by WRITEDEC and honoured here: the slice target must be
  -- fully static in the generate index.  A process creates its driver over the
  -- longest STATIC prefix of the target, so a per-word generate whose bounds
  -- contain the inner loop variable drives the WHOLE register from every one
  -- of the NB processes, they resolve against each other, and the output
  -- simulates as 'X'.  That form SYNTHESISES CLEANLY; only simulation catches
  -- it.  kq_wd_k / kq_wd_q are therefore ONE flat LANES*16 vector each and the
  -- slice below contains no loop variable.
  signal kq_wd_k, kq_wd_q : std_logic_vector(LANES*16-1 downto 0)
       := (others => '0');
begin
  k_mant <= k_reg;
  q_mant <= q_reg;

  -- S_EMIT's stage-2 saturate-and-place, verbatim, as combinational logic.
  -- Same expression and operands; only where the result is deposited
  -- has changed (and, since Task 20c, the sum is one cycle earlier, below).
  -- Since Task 20c the sum is the registered ss_k/ss_q (stage 2a in S_EMIT); only the
  -- shift and the saturate are here (stage 2b).
  p_kqwd : process(ss_k, ss_q, sh_k, sh_q)
    variable ok, oq : signed(63 downto 0);
  begin
    for k in 0 to LANES-1 loop
      ok := shift_right(ss_k(k), sh_k);
      oq := shift_right(ss_q(k), sh_q);
      kq_wd_k((k+1)*16-1 downto k*16) <= std_logic_vector(sat16(ok));
      kq_wd_q((k+1)*16-1 downto k*16) <= std_logic_vector(sat16(oq));
    end loop;
  end process;

  -- The write decode.  The two guards are exactly the two the original writes
  -- sat under, including the `rst = '0'` term that was the FSM process's outer
  -- if/else: rst does not clear v1, and `state` still reads S_EMIT on the
  -- cycle rst is taken.  S_ZERO wrote unconditionally on every cycle of that
  -- state, so it has no valid term.
  gkq : for wi in 0 to NB-1 generate
    process(clk) begin
      if rising_edge(clk) then
        if rst = '0' and state = S_EMIT and v2 = '1' and idx2 = wi then
          k_reg((wi+1)*LANES*16-1 downto wi*LANES*16) <= kq_wd_k;
          q_reg((wi+1)*LANES*16-1 downto wi*LANES*16) <= kq_wd_q;
        elsif rst = '0' and state = S_ZERO and idx = wi then
          k_reg((wi+1)*LANES*16-1 downto wi*LANES*16) <= (others => '0');
          q_reg((wi+1)*LANES*16-1 downto wi*LANES*16) <= (others => '0');
        end if;
      end if;
    end process;
  end generate;

  assert N mod LANES = 0
    report "l2norm_rs: LANES must divide N" severity failure;

  process(clk)
    variable sq_sum : signed(63 downto 0);
    variable base   : natural;
    variable p      : integer;
    variable A, mant : unsigned(63 downto 0);
    variable rq_d, rq_he : integer;
    -- `ok`, `oq` and sat16 have moved to the architecture level with the
    -- write decode; nothing in this process places a value any more.
  begin
    if rising_edge(clk) then
      if rst = '1' then
        state <= S_IDLE; done <= '0';
        va <= '0'; vb <= '0'; vf <= '0'; v1 <= '0'; v2 <= '0';
      else
        done <= '0';
        case state is

          when S_IDLE =>
            if start = '1' then
              ssq <= (others => '0');
              idx <= 0; va <= '0'; vb <= '0';
              state <= S_ACC;
            end if;

          -- ---- sum of squares, three stages, LANES per cycle --------------
          when S_ACC =>
            if idx < NB then
              base := idx * LANES;
              for k in 0 to LANES-1 loop
                xa(k) <= signed(x_mant((base+k+1)*16-1 downto (base+k)*16));
              end loop;
              va <= '1'; idx <= idx + 1;
            else
              va <= '0';
            end if;
            vb <= va;
            for k in 0 to LANES-1 loop
              sq(k) <= resize(xa(k) * xa(k), 32);
            end loop;
            if vb = '1' then
              sq_sum := (others => '0');
              for k in 0 to LANES-1 loop
                sq_sum := sq_sum + resize(sq(k), 64);
              end loop;
              ssq <= ssq + sq_sum;
            end if;
            if idx = NB and va = '0' and vb = '0' then
              pass <= 0;
              state <= S_ARG;
            end if;

          -- ---- pick the argument for this rsqrt pass ----------------------
          -- pass 0 (k path): the argument is ssq itself
          -- pass 1 (q path): ssq << LOG2N -- the 1/sqrt(N) fold, a SHIFT of
          --                                    the ARGUMENT, no multiply, 2.1.3
          when S_ARG =>
            assert N_POW2_OK
              report "l2norm_rs: N must be a power of two -- the 1/sqrt(N) "
                     & "fold is applied as a shift of the rsqrt argument"
              severity failure;
            assert ssq >= 0 and ssq <= shift_left(to_signed(1, 64), SSQ_BITS)
              report "l2norm_rs: ssq outside the u"
                     & integer'image(SSQ_BITS + 1)
                     & " bound implied by N"
              severity failure;
            if ssq = 0 then
              -- 2.1.3's deliberate divergence from ggml: zeros, not dust
              idx <= 0;
              state <= S_ZERO;
            elsif pass = 0 then
              arg_r <= ssq;
              state <= S_SEED1;
            else
              arg_r <= shift_left(ssq, LOG2N);
              state <= S_SEED1;
            end if;

          when S_SEED1 =>                              -- 63-bit MSB scan alone
            p := 0;
            for i in 0 to 62 loop
              if arg_r(i) = '1' then p := i; end if;
            end loop;
            msb_p <= p; rq_p <= p;
            state <= S_SEED2;

          when S_SEED2 =>                              -- barrel normalise + ROM
            A := unsigned(arg_r);
            if msb_p <= 30 then mant := shift_left(A, 30 - msb_p);
            else                mant := shift_right(A, msb_p - 30);
            end if;
            rq_y     <= to_signed(RSQRT_ROM(to_integer(mant(29 downto 24))), 32);
            rq_smant <= signed(mant(31 downto 0));
            assert mant(30) = '1'
              report "l2norm_rs: rsqrt mantissa not normalised to Q30"
              severity failure;
            rq_step <= 0;
            state <= S_RQ;

          -- ---- Newton, three steps per multiply (MREG + PREG) -------------
          when S_RQ =>
            -- THE CASCADE HOP.  Measured at 0.717 V, a 14-configuration
            -- synthesis sweep: l2norm_rs, rmsnorm_rs, micro_rmsn_lanes and
            -- gdn_emit_chain are ALL bound by the same path, a
            -- DSP48E2-internal multiply in this Newton rsqrt,
            -- ARG__N/DSP_A_B_DATA_INST, at 4.35 to 4.69 ns and 84 to 88%
            -- LOGIC.  l2norm_rs N=128 measures 224.57 MHz at LANES 1 and 2 and
            -- 214.18 at LANES 4, against a 237.8 MHz target, and no norm unit
            -- closes at any lane count until it moves.
            --
            -- THE MREG AND THE PREG WERE ALREADY HERE and have been since this
            -- file was written; `mr_m` is the MREG and `mr_p` the PREG, and
            -- the three-step cadence exists precisely to buy them.  So the
            -- residual is NOT a missing MREG.  It is the thing the cadence
            -- note above already named and only half fixed: a 34x32 multiply
            -- SPANS TWO DSP48E2s -- the primitive is 27x18 -- and registering
            -- the operands fixed the logic in FRONT of the first DSP while
            -- leaving the hop BETWEEN the two with nothing in it.  That hop is
            -- what a path starting at DSP_A_B_DATA_INST and costing 87% logic
            -- is made of.
            --
            -- mr_m2 is a third level so the tool has a register to put in that
            -- span.  Narrowing is not an alternative here: both operands are
            -- Q30 quantities of 31 to 34 bits and neither can be cut to the
            -- 27x18 a single DSP takes, so the two-DSP span is structural.
            --
            -- Cost is one more step per multiply, 4 instead of 3, so 24 steps
            -- instead of 18: +6 cycles per rsqrt.
            mr_m2   <= mr_m;
            mr_p    <= mr_m2;
            rq_step <= rq_step + 1;
            -- Issue at N, consume at N+3: one more than before, because the
            -- product now crosses three registers (MREG, cascade, PREG) rather
            -- than two.  A consumer left at N+2 reads the PREVIOUS multiply's
            -- result, which is the fault the cadence note above records this
            -- file already having shipped once.
            case rq_step is
              when 1  => mr_m <= resize(rq_y * rq_y, 66);
              when 4  => rq_y2 <= resize(shift_right(mr_p, 30), 32);
              when 5  => mr_m  <= resize(rq_smant * rq_y2, 66);
              when 8  => rq_diff <= THREE_Q30 - resize(shift_right(mr_p, 30), 34);
              when 9  => mr_m    <= resize(rq_diff * rq_y, 66);
              when 12 => rq_y <= resize(shift_right(mr_p, 31), 32);
              when 13 => mr_m <= resize(rq_y * rq_y, 66);
              when 16 => rq_y2 <= resize(shift_right(mr_p, 30), 32);
              when 17 => mr_m  <= resize(rq_smant * rq_y2, 66);
              when 20 => rq_diff <= THREE_Q30 - resize(shift_right(mr_p, 30), 34);
              when 21 => mr_m    <= resize(rq_diff * rq_y, 66);
              when 24 => rq_y <= resize(shift_right(mr_p, 31), 32);
                         state <= S_RQ_FOLD;
              when others => null;
            end case;

          when S_RQ_FOLD =>
            -- rq_d is the MSB position itself, NOT p - Q: the exponent of
            -- 1/sqrt(v) is -m/2 where m = msb(v), and the odd case folds
            -- 1/sqrt(2) exactly as rmsnorm's rsqrt does.
            rq_d := rq_p;
            -- INV_SQRT2_C is s32 and rq_y is s32; multiplying at 32x32 rather
            -- than resizing to 64 first declares the multiplier the value
            -- actually needs.  Issued here, CONSUMED in S_RQ_FOLD2.
            fold_p <= resize(rq_y * INV_SQRT2_C, 64);
            if (rq_d mod 2) /= 0 then
              fold_odd <= '1';
              rq_he    := (rq_d - 1) / 2;
            else
              fold_odd <= '0';
              rq_he    := rq_d / 2;
            end if;
            -- 1/sqrt(v) = (yfin / 2^30) * 2^-he, so
            --   out = xm * 2^OUT / sqrt(v) = xm * yfin >> (30 - OUT + he)
            -- with OUT = 15 on the k path and 18 on the q path.
            if pass = 0 then
              sh_k <= 15 + rq_he;
              if 15 + rq_he > 0 then
                bias_k <= shift_left(to_signed(1, 64), 15 + rq_he - 1);
              else
                bias_k <= (others => '0');
              end if;
            else
              sh_q <= 12 + rq_he;
              if 12 + rq_he > 0 then
                bias_q <= shift_left(to_signed(1, 64), 12 + rq_he - 1);
              else
                bias_q <= (others => '0');
              end if;
            end if;
            state <= S_RQ_FOLD2;

          when S_RQ_FOLD2 =>
            -- y comes from a REGISTER through a constant shift and a 2:1 mux
            -- and nothing else, so the DSP B-input path is a register hop.
            if pass = 0 then
              if fold_odd = '1' then y_k <= resize(shift_right(fold_p, 30), 32);
              else                   y_k <= rq_y; end if;
            else
              if fold_odd = '1' then y_q <= resize(shift_right(fold_p, 30), 32);
              else                   y_q <= rq_y; end if;
            end if;
            state <= S_NEXT;

          when S_NEXT =>
            if pass = 0 then
              pass  <= 1;
              state <= S_ARG;                 -- second rsqrt, q path
            else
              idx <= 0; idxf <= 0; idx1 <= 0; idx2 <= 0;
              vf <= '0'; v1 <= '0'; v2 <= '0';
              state <= S_EMIT;
            end if;

          -- ---- both outputs, LANES per cycle, four stages -----------------
          -- No magnitude scan and no shift_total: 2.1.3 FIXES the output
          -- exponents at 15 and 18, so unlike rmsnorm there is nothing to
          -- normalise against and the emit pass is a straight multiply.
          when S_EMIT =>
            if idx < NB then                                  -- stage F: mux
              base := idx * LANES;
              for k in 0 to LANES-1 loop
                xf(k) <= signed(x_mant((base+k+1)*16-1 downto (base+k)*16));
              end loop;
              vf <= '1'; idxf <= idx; idx <= idx + 1;
            else
              vf <= '0';
            end if;
            v1 <= vf; idx1 <= idxf;                           -- stage 1: mults
            for k in 0 to LANES-1 loop
              pk(k) <= resize(xf(k) * y_k, 64);
              pq(k) <= resize(xf(k) * y_q, 64);
            end loop;
            -- stage 2: place.  Before Task 20c this was gated on v1/idx1, NOT
            -- v2/idx2 (now v2/idx2 is right: see the Task 20c note below, which
            -- adds stage 2a); the alignment rule is what matters, one stage per
            -- register between the products and the write.  The history:  rmsnorm_rs has TWO multiply
            -- stages (xm*inv, then *wm) so its products lag the index by two
            -- and match idx2; this unit has ONE (there is no weight multiply),
            -- so pk/pq lag by one and match idx1.  Copying the deeper unit's
            -- gating wrote every block with the index of the block four
            -- elements later.  Uniform-magnitude test vectors cannot see that
            -- -- it was caught only by varying |x| per element.
            -- Both paths: a per-INVOCATION scalar shift, its rounding bias
            -- precomputed once in S_RQ_FOLD, exactly as rmsnorm_rs precomputes
            -- emit_bias.  Never a per-element shift amount.  The saturate-and-
            -- place itself has moved OUT of this process, to the combinational
            -- kq_wd_k / kq_wd_q and the gkq generate above.  Nothing else about
            -- this state changed.
            --
            -- Task 20c: stage 2a registers the rounding sums and delays v1/idx1 to
            -- v2/idx2; the write decode is gated on v2/idx2, so each place happens
            -- one cycle later than before.  The completion condition is UNCHANGED:
            -- on the edge that raises done, state is still S_EMIT and v2 holds the
            -- last block, so the last place lands on that same edge, and the caller
            -- reads k_mant/q_mant only after it sees done.  done therefore fires on
            -- the cycle it always did (tb_l2norm_rs's cycle count is unchanged).
            v2 <= v1; idx2 <= idx1;
            for k in 0 to LANES-1 loop
              ss_k(k) <= pk(k) + bias_k;
              ss_q(k) <= pq(k) + bias_q;
            end loop;
            if idx = NB and vf = '0' and v1 = '0' then
              done  <= '1';
              state <= S_IDLE;
            end if;

          -- ---- ssq = 0: zeros on both paths ------------------------------
          when S_ZERO =>
            -- the zero write has moved to the gkq generate above, under
            -- `state = S_ZERO and idx = wi`, which is this state's own
            -- unconditional write expressed as a clock enable.
            if idx = NB-1 then
              idx <= 0; done <= '1'; state <= S_IDLE;
            else
              idx <= idx + 1;
            end if;

          when others => state <= S_IDLE;
        end case;
      end if;
    end if;
  end process;
end architecture;
