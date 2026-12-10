-- rtl/llama_map_pkg.vhd
-- The build-time map that `rtl/llama_top.vhd` is wired against: opcode
-- numbering, unit numbering, region numbering, the per-opcode extra-consume
-- mask, and the model shape reduced to the handful of derived widths the top
-- level actually instantiates against.
--
-- WHY THIS EXISTS, AND WHY IT IS IN rtl/ RATHER THAN sim/.
--
-- `sim/seq_tbl_pkg.vhd` already carries a copy of the opcode and region
-- numbering, because it is the host-side table generator and the table is
-- DATA.  `rtl/seq_opdec.vhd` says in its own header, finding (1), that the
-- region map nevertheless "leaks out of the table and into the build": the
-- consume mask `OPC_CONS` is a GENERIC, so the gateware knows which regions a
-- B job or a C job reads.  That leak is real and it is not this file's to fix.
-- What this file fixes is the SECOND-ORDER hazard it creates: with the map in
-- sim/ only, an rtl/ top level that needs it either duplicates it silently or
-- makes rtl/ depend on sim/.  Both are worse than one named copy with an
-- equality assertion pointing at it.
--
-- `sim/tb_llama_top.vhd` asserts, at elaboration, that every constant here
-- equals the `seq_tbl_pkg` constant of the same name.  If somebody renumbers a
-- region on one side the run stops with a named mismatch rather than
-- addressing the wrong BRAM for a token.
--
-- NOTHING HERE IS HARDCODED TO 9B.  `shape_t` is derived from
-- `model_cfg_pkg.MODEL` by `mk_shape`, and every width the top level needs is
-- a function of it.  A scaled-down shape for simulation is built with
-- `mk_shape_scaled`, which keeps every RATIO the schedule depends on and
-- shrinks only the counts -- so a 4-block sim exercises the same descriptor
-- sequence per block that a 32-block token does.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.model_cfg_pkg.all;

package llama_map_pkg is

  -- ---- opcodes.  MUST equal sim/seq_tbl_pkg.vhd -------------------------
  constant OP_A_JOB     : natural := 0;   -- INT4 matvec, subsystem A
  constant OP_B_JOB     : natural := 1;   -- Gated DeltaNet block, subsystem B
  constant OP_C_JOB     : natural := 2;   -- gated attention, subsystem C
  constant OP_E_COLL    : natural := 3;   -- tensor-parallel collective, N>1 only
  constant OP_VEC_NORM  : natural := 4;   -- D-vec: rmsnorm
  constant OP_VEC_RES   : natural := 5;   -- D-vec: residual add, IN PLACE
  constant OP_VEC_SWG   : natural := 6;   -- D-vec: swiglu
  constant OP_END_TOKEN : natural := 7;

  -- ---- units, as indexed by `job_unit` and the u_* vectors ---------------
  constant U_A    : natural := 0;
  constant U_B    : natural := 1;
  constant U_C    : natural := 2;
  constant U_E    : natural := 3;
  constant U_V    : natural := 4;
  constant NUNIT  : positive := 5;

  -- ---- the three engines behind the D-vec adapter ------------------------
  -- Index = opcode - OP_VEC_NORM, which is the contract `seq_vec_issue`
  -- implements with its OP_BASE generic.
  constant V_NORM : natural := 0;
  constant V_RES  : natural := 1;
  constant V_SWG  : natural := 2;
  constant NVOP   : positive := 3;

  -- Subsystem A's AXI master count: NPORTS_W weight ports plus one dedicated
  -- scale port.  A build-time constant rather than a generic because the port
  -- LIST of `llama_top` depends on it, and because `weight_streamer.vhd`
  -- pins NPORTS_W = ROWS_IF = 4 at BLK 32 / AXI_DW 128 anyway.
  constant A_NPORTS : positive := 5;

  -- ---- regions.  MUST equal sim/seq_tbl_pkg.vhd -------------------------
  constant R_X     : natural := 0;   -- residual stream.  THE SPINE.
  constant R_XN    : natural := 1;   -- post-norm activations
  constant R_QKV   : natural := 2;   -- GDN q | k | v, in that channel order
  constant R_Z     : natural := 3;   -- GDN gate
  constant R_BETA  : natural := 4;
  constant R_ALPHA : natural := 5;
  constant R_QG    : natural := 6;   -- attention Q + gate, interleaved
  constant R_KIN   : natural := 7;
  constant R_VIN   : natural := 8;
  constant R_Y     : natural := 9;   -- B's y or C's y
  constant R_G     : natural := 10;  -- FFN gate
  constant R_U     : natural := 11;  -- FFN up
  constant R_H     : natural := 12;  -- FFN hidden, post-swiglu
  constant R_ER    : natural := 13;  -- reduced collective result, or direct at N=1
  constant NREGION : natural := 14;
  constant R_NONE  : natural := 255;

  -- ---- the per-opcode EXTRA consume mask, `seq_opdec` generic OPC_CONS ---
  -- The descriptor has two region bytes; B reads four regions and C reads
  -- three, so the remainder is a build-time constant.  See seq_opdec finding
  -- (1).  Bit i = region i.
  --   OP_B_JOB  : Z | BETA | ALPHA          = 8 + 16 + 32   = 56
  --   OP_C_JOB  : KIN | VIN                 = 128 + 256     = 384
  --   OP_VEC_RES: ER                        = 8192
  --   OP_VEC_SWG: U                         = 2048
  constant OPC_CONS_MAP : integer_vector(0 to 7) :=
    (0, 56, 384, 0, 0, 8192, 2048, 0);

  -- ---- descriptor flag bits ---------------------------------------------
  constant FLG_TO_E   : natural := 1;
  constant FLG_TO_SMP : natural := 2;
  constant FLG_CB     : natural := 4;
  constant FLG_E_NEXT : natural := 8;
  -- A jobs only (plan 2026-11-17-a-job-overhead).  An A unit built without the matching
  -- lever ignores the bit; seq_desc_fetch does not refuse unknown bits, so an old
  -- program on a new bitstream never skips and a new program on an old one copies.
  --   FLG_X_KEEP    x is the previous A job's x: skip the copy if rtl/a_io.vhd's record
  --                 confirms it (F2); a flag it cannot confirm is copied and faulted
  --   FLG_Y_NARROW  drain y one row per cycle even on an A_DRAIN_WIDE card (F1 off)
  --   FLG_X_NARROW  copy x one element per cycle even on an A_X_WIDE card (F3 off)
  constant FLG_X_KEEP   : natural := 16;
  constant FLG_Y_NARROW : natural := 32;
  constant FLG_X_NARROW : natural := 64;
  -- x DIRECT (docs/2026-12-09_xdirect.md).  The SAME bit as FLG_X_KEEP, on a step that is NOT
  -- an A job (the meaning is per opcode, as FLG_TP's is): this step's writes to its destination
  -- region are also written into A's activation memory (rtl/a_io.vhd A_X_TAP; llama_top's
  -- `ga_real` A_X_TAP), so the next A job reading that region can keep x instead of copying.
  -- tools/gen_layer_program.py --x-tap sets it, tools/dprog_oracle.py C10/C11 checks it.  Read
  -- only by a top built with A_X_TAP; any other top ignores it (the consumer's FLG_X_KEEP is
  -- then not confirmed: it copies, and the card raises err_xkeep_ref).
  constant FLG_X_TAP    : natural := 16;
  -- TP phase 1 (plan docs/superpowers/plans/2026-12-03-jc-tp-phase1.md; spec
  -- docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md 4.1, 5.3).  THE LAST FREE
  -- FLAG BIT.  Read only by llama_top built with TP_RES3; a card built without it ignores the
  -- bit, so a TP program on such a card silently runs two-operand adds (an open host check).
  --   A job, dst = R_NONE (with FLG_TO_E, which seq_desc_fetch needs for a no-region job):
  --       the partial drains into the TP RX buffer, slot `ordinal(0)` (phase 1: written
  --       locally; phase 3: tp_link's RX write port)
  --   A job, dst = R_ER: the partial is ALSO presented on the TX tap, slot `ordinal(0)`
  --   OP_VEC_RES: VEC_RES3, the third operand is RX slot `ordinal(0)`
  --   anything else carrying the bit is refused (the A job errs)
  constant FLG_TP       : natural := 128;

  -- ======================================================================
  -- THE SHAPE
  -- ======================================================================
  type shape_t is record
    blocks        : positive;
    attn_interval : positive;
    hidden        : positive;
    ffn           : positive;
    key_heads     : positive;   -- GDN linear key heads, THIS card
    val_heads     : positive;   -- GDN linear value heads, THIS card
    head_dim      : positive;   -- GDN key head dim = value head dim
    conv_kernel   : positive;
    attn_q_heads  : positive;   -- THIS card
    attn_kv_heads : positive;
    attn_head_dim : positive;
    vocab_shard   : positive;
  end record;

  function mk_shape(m : model_cfg_t; ncards : positive) return shape_t;

  -- A shape for simulation.  Every RATIO the schedule depends on is preserved
  -- -- attention every `attn_interval` blocks, q|k|v contiguous in that order,
  -- FFN wider than hidden -- and only the counts shrink.  `blocks` is an
  -- explicit argument so a 4-block run and a 32-block run differ in ONE place.
  -- `attn_hd` exists ONLY because `rtl/attn_block.vhd` and `rtl/attn_emit.vhd`
  -- refuse to run at the 2 query heads / 1 KV head / head dim 32 this function
  -- used to hardcode.  Three separate constraints, each of which produces a
  -- failure rather than a wrong number:
  --   * attn_block folds `kq_scale = 1/sqrt(HEAD_DIM)` into an exponent, which
  --     is exact only for an EVEN power of two.  32 is 2**5.
  --   * attn_mac_array needs a GQA group of at least 2, which holds either way.
  --   * attn_emit assigns `grp <= 1` at S_IDLE with `grp` ranged 0 to NGRP-1,
  --     so NGRP = 1 -- one KV head -- is a bound check failure.  That is a
  --     latent defect in a verified unit and it is NOT fixed here; the shape
  --     avoids it.
  --
  -- THE ATTENTION REGION SIZES DO NOT MOVE, and that is the point.  Only the
  -- SPLIT changes: `attn_q_heads * attn_head_dim` stays 64 and
  -- `attn_kv_heads * attn_head_dim` stays 32 at every legal `attn_hd`, so
  -- att_q, att_qg and att_kv -- and therefore every descriptor, every region
  -- size and every published landmark -- are IDENTICAL at 32 and at 16.
  function mk_shape_scaled(blocks : positive; attn_interval : positive;
                           attn_hd : positive := 32)
    return shape_t;

  -- derived widths.  Every caller uses these; nobody re-derives them.
  function key_dim  (s : shape_t) return positive;  -- GDN key width
  function val_dim  (s : shape_t) return positive;  -- GDN value width
  function qkv_dim  (s : shape_t) return positive;  -- 2*key_dim + val_dim
  function att_q    (s : shape_t) return positive;
  function att_qg   (s : shape_t) return positive;  -- Q and gate interleaved
  function att_kv   (s : shape_t) return positive;

  function region_sizes (s : shape_t) return integer_vector;
  function region_max   (s : shape_t) return positive;

  function is_attn_block(s : shape_t; i : natural) return boolean;
  function n_gdn_blocks (s : shape_t) return natural;
  function n_attn_blocks(s : shape_t) return natural;

  -- Steps per block and steps per token, at NCARDS=1.  Stated as functions
  -- because every hand-derivation of these in this repo has been wrong once.
  constant NSTEP_GDN_N1  : natural := 16;
  constant NSTEP_ATTN_N1 : natural := 13;
  function n_steps(s : shape_t) return natural;

  -- TP phase 1, single-die emulation (llama_top generic TP_EMU): the shape units B and C are
  -- elaborated with.  Each block calls B (or C) once per half at ordinal 2*ord + h, so their
  -- per-kind ordinal ranges -- state, KV and constant arenas -- are DOUBLED; nothing else in
  -- the shape moves.  `blocks` doubled at the same attn_interval doubles both counts exactly.
  function tp_bc_shape(s : shape_t; emu : boolean) return shape_t;

end package;

package body llama_map_pkg is

  function mk_shape(m : model_cfg_t; ncards : positive) return shape_t is
  begin
    return (blocks        => m.blocks,
            attn_interval => m.attn_interval,
            hidden        => m.hidden,
            ffn           => m.ffn,
            key_heads     => key_heads_per_card(m, ncards),
            val_heads     => val_heads_per_card(m, ncards),
            head_dim      => m.lin_head_dim,
            conv_kernel   => m.conv_kernel,
            attn_q_heads  => m.attn_q_heads / ncards,
            attn_kv_heads => m.attn_kv_heads,
            attn_head_dim => m.attn_head_dim,
            vocab_shard   => m.vocab / ncards);
  end function;

  function mk_shape_scaled(blocks : positive; attn_interval : positive;
                           attn_hd : positive := 32)
    return shape_t is
  begin
    -- THE GDN NUMBERS ARE NOT ARBITRARY.  key_heads 2, val_heads 4,
    -- head_dim 32 is the exact shape `sim/tb_gdn_block.vhd` defaults to and
    -- `sim/run_gdn_block.sh` actually runs, so the real `gdn_block` can be
    -- dropped into this shape without inventing a generic set that merely
    -- passes the elaboration assertions.  `gdn_recur_pipe`'s SLOTS_MIN is
    -- shape-dependent, so a smaller DIM can silently need a larger
    -- RECUR_SLOTS -- the project's stated failure mode for exactly this kind
    -- of shortcut is a wrong number, not an elaboration error.
    --
    --   key_dim 64, val_dim 128, qkv_dim 256, hidden 64, ffn 128.
    --   attention: att_q 64, att_qg 128, att_kv 32, at EVERY legal attn_hd.
    --              attn_hd = 32 -> 2 q heads, 1 kv head (the default, and the
    --              shape every published landmark was measured at).
    --              attn_hd = 16 -> 4 q heads, 2 kv heads (what the real
    --              `attn_block` needs; see the declaration).
    --
    -- attn_hd = 64 IS A THIRD POINT AND IT IS NOT A CONTINUATION OF THE
    -- FORMULA.  64/attn_hd and 32/attn_hd give ONE q head and ZERO kv heads
    -- at attn_hd = 64, which is not a shape.  The reason 64 has to exist at
    -- all is `rtl/attn_kv_axi.vhd`: its record is a byte layout on a 16-byte
    -- granule, so `KV_BLOCK*CM_W/8` must be a multiple of 16 -- KV_BLOCK >= 16
    -- at the mandatory CM_W = 8 -- while `attn_block` needs
    -- HEAD_DIM/KV_BLOCK >= 2 and HEAD_DIM an EVEN power of two.  The smallest
    -- head dim satisfying all three is 64.  So above 32 the HEAD COUNTS are
    -- pinned at the minimum both blocks accept (4 q, 2 kv, GQA group 2) and
    -- the ATTENTION REGION WIDTHS grow with the head dim instead:
    -- att_q 256, att_qg 512, att_kv 128.  Every landmark measured at
    -- attn_hd 16 or 32 is at a DIFFERENT SHAPE from one measured at 64 and
    -- the two are not comparable.
    --
    -- DIVERGENCE, 2026-08-29, DELIBERATE AND NOT YET CLOSED.
    -- `tools/gen_layer_program.py`'s `mk_shape_scaled` is the Python mirror of
    -- THIS function and it has NO `attn_hd > 32` branch as of a781326.  It
    -- still evaluates the formula, and at `attn_hd = 64` that is not an error
    -- there: Python has no `positive` subtype, so `32 // 64` is 0 and the
    -- generator emits a plan with TWO ZERO-SIZED REGIONS instead of refusing.
    -- MEASURED on both sides, same call `mk_shape_scaled(4, 2, hd)`:
    --
    --      attn_hd   q_heads  kv_heads   att_q  att_qg  att_kv
    --   py    16        4         2        64     128      32
    --   vhd   16        4         2        64     128      32     agree
    --   py    32        2         1        64     128      32
    --   vhd   32        2         1        64     128      32     agree
    --   py    64        1         0        64     128       0
    --   vhd   64        4         2       256     512     128     DIVERGE
    --
    -- CORRECTION 2026-09-06: THE SILENT HALF OF THIS IS FIXED, AND HAS BEEN
    -- SINCE 36 MINUTES AFTER THIS COMMENT WAS WRITTEN.  `bb2230d` (08:38)
    -- recorded the trap; `51bf591` (09:14) gave the Python mirror an explicit
    -- refusal, and nobody came back to say so here.  `mk_shape_scaled` in
    -- `tools/gen_layer_program.py` now RAISES at `attn_hd = 64` rather than
    -- emitting two zero-sized regions, so the DIVERGENCE stands but the
    -- SILENCE does not: the table below is still the state of the two
    -- branches, and the "emits a plan with TWO ZERO-SIZED REGIONS instead of
    -- refusing" sentence above is WITHDRAWN.
    --
    -- WHY IT MATTERS NOW, and why this correction is not bookkeeping.  A
    -- caller has genuinely arrived that needs `attn_hd > 32`, but NOT the one
    -- first claimed here.
    --
    -- WITHDRAWN, same day: "C_KV_AXI demands HEAD_DIM 64, so subsystem C
    -- cannot reach HBM at any shape below it."  That reads as a blocker on the
    -- CARD and it is not one.  The card does not use this function at all --
    -- it takes `mk_shape(MODEL, NCARDS)`, and the real Qwen3.5-9B is
    -- `attn_head_dim => 256` with 16 q heads and 4 kv heads, which satisfies
    -- every one of `C_KV_AXI`'s six geometry constraints already.  MEASURED
    -- against the generated composed top, whose C instance is
    -- `HEAD_DIM => 256, N_QH => 16, N_KVH => 4`.  `mk_shape_scaled` is the
    -- SIMULATION shape helper (hidden 64, ffn 128) and nothing on the card
    -- path reaches it.
    --
    -- THE REAL REASON, which is narrower and still good: the KV cache is
    -- entirely UNCOVERED in simulation, and `sim/tb_llama_top_real.vhd` says
    -- so itself -- "WHAT THIS ROW DOES NOT COVER, and it is the whole KV
    -- cache: C_KV_AXI is false here because attn_kv_axi cannot elaborate at
    -- ATTN_HD = 16 ... and the real weight image is indexed by STEP, so it
    -- does not apply at the ATTN_HD = 64 shape either."  attn_hd 64 is the
    -- smallest shape that could cover it, so this branch is what a future
    -- C_KV_AXI bench stands on.  That is a verification enabler, not a build
    -- blocker, and the distinction is the correction.
    --
    -- The Python refusal's own docstring named the remedy -- "transcribe the
    -- VHDL branch and check it against the VHDL, then remove this raise".
    -- Done: `sim/tb_shape_mirror.vhd` compares 18 fields at attn_hd 16, 32 and
    -- 64 against the functions below.  The hand table further down is no
    -- longer the only record.
    --
    -- So the ten shapes anyone has measured (all at attn_hd 16 or 32) are
    -- byte-identical between the two, and the D-table byte-identity argument
    -- that rests on them is unaffected.  What is NOT safe is
    -- `gen_layer_program.py --shape sim --attn-hd 64`: it runs, emits the same
    -- 61 steps, and gets R_KIN and R_VIN wrong (0 instead of 128).  Nothing in
    -- the repository generates at attn_hd 64 today -- `sim/tb_llama_top_seq`
    -- builds its plan from THIS package, not from the generator -- so this is
    -- a trap laid for the next person rather than a live fault.  The fix
    -- belongs in the Python and is NOT made here; see
    -- docs/debugging/2026-08-29_llama-top-kv-seam-multitoken.md section 9.
    if attn_hd > 32 then
      return (blocks        => blocks,
              attn_interval => attn_interval,
              hidden        => 64,
              ffn           => 128,
              key_heads     => 2,
              val_heads     => 4,
              head_dim      => 32,
              conv_kernel   => 4,
              attn_q_heads  => 4,
              attn_kv_heads => 2,
              attn_head_dim => attn_hd,
              vocab_shard   => 128);
    end if;
    return (blocks        => blocks,
            attn_interval => attn_interval,
            hidden        => 64,
            ffn           => 128,
            key_heads     => 2,
            val_heads     => 4,
            head_dim      => 32,
            conv_kernel   => 4,
            attn_q_heads  => 64 / attn_hd,
            attn_kv_heads => 32 / attn_hd,
            attn_head_dim => attn_hd,
            vocab_shard   => 128);
  end function;

  function key_dim(s : shape_t) return positive is
  begin return s.key_heads * s.head_dim; end function;

  function val_dim(s : shape_t) return positive is
  begin return s.val_heads * s.head_dim; end function;

  function qkv_dim(s : shape_t) return positive is
  begin return 2*key_dim(s) + val_dim(s); end function;

  function att_q(s : shape_t) return positive is
  begin return s.attn_q_heads * s.attn_head_dim; end function;

  function att_qg(s : shape_t) return positive is
  begin return 2 * att_q(s); end function;

  function att_kv(s : shape_t) return positive is
  begin return s.attn_kv_heads * s.attn_head_dim; end function;

  function region_sizes(s : shape_t) return integer_vector is
    variable r : integer_vector(0 to NREGION-1);
  begin
    r(R_X)     := s.hidden;
    r(R_XN)    := s.hidden;
    r(R_QKV)   := qkv_dim(s);
    r(R_Z)     := val_dim(s);
    r(R_BETA)  := s.val_heads;
    r(R_ALPHA) := s.val_heads;
    r(R_QG)    := att_qg(s);
    r(R_KIN)   := att_kv(s);
    r(R_VIN)   := att_kv(s);
    if val_dim(s) > att_q(s) then r(R_Y) := val_dim(s);
    else                          r(R_Y) := att_q(s); end if;
    r(R_G)     := s.ffn;
    r(R_U)     := s.ffn;
    r(R_H)     := s.ffn;
    r(R_ER)    := s.hidden;
    return r;
  end function;

  function region_max(s : shape_t) return positive is
    constant r : integer_vector := region_sizes(s);
    variable m : positive := 1;
  begin
    for i in r'range loop
      if r(i) > m then m := r(i); end if;
    end loop;
    return m;
  end function;

  function is_attn_block(s : shape_t; i : natural) return boolean is
  begin
    return ((i + 1) mod s.attn_interval) = 0;
  end function;

  function n_attn_blocks(s : shape_t) return natural is
  begin
    return s.blocks / s.attn_interval;
  end function;

  function n_gdn_blocks(s : shape_t) return natural is
  begin
    return s.blocks - n_attn_blocks(s);
  end function;

  function tp_bc_shape(s : shape_t; emu : boolean) return shape_t is
    variable r : shape_t := s;
  begin
    if emu then r.blocks := 2 * s.blocks; end if;
    return r;
  end function;

  function n_steps(s : shape_t) return natural is
  begin
    return n_gdn_blocks(s)  * NSTEP_GDN_N1
         + n_attn_blocks(s) * NSTEP_ATTN_N1
         + 3;   -- final norm, lm_head, END_TOKEN
  end function;

end package body;
