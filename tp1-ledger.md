# tp1 ledger: TP phase 1 (single-die emulation), 2026-12-03

Plan: `docs/superpowers/plans/2026-12-03-jc-tp-phase1.md`. Spec:
`docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md`. Branch `tp1` from `jc-card`
568de9bb. Every decision taken under the autonomy instruction is a `Ruling:` line with its reason.
Labels: MEASURED (tool named), DERIVED (arithmetic shown), ESTIMATE (assumption named).

## Declared before any phase 1 data (2026-12-03 ~19:30 EST)

- Ruling: the numerics gate for phase 1 is the spec section 14 amendment exactly ((a) dither
  control beyond the two-seed spread, (b) zero flips at PP margin > 0.25, (c) llama.cpp 4 x 500
  beyond the dither spread). Leg (c) is reported NOT RUN until the capture exists (it needs
  llama-server stopped: Oren's / the main session's call). Why: the spec binds phase 1 to it.
- Ruling: the shape is a model record QWEN38_27B_TP2 bound through FK33_MODEL, plus a
  `TP_EMU` generic that doubles B's and C's ordinal ranges (ordinal 2g+h). Why: B and C are
  already generic in their head counts and index every arena by the descriptor ordinal, so the
  half-head calls need no change inside B or C; phase 3 is the same record without TP_EMU.
  Cost if wrong: a B or C internal that assumes the 27B head ratio would fail elaboration or a
  value check at the TP2 shape (elaboration rows and the gdn ratio row exist for that).
- Ruling: the RX buffer is a memory outside the region file and outside the lock, reached by
  A jobs carrying FLG_TP with dst = R_NONE (+FLG_TO_E); Y0 stays in R_ER and is presented on a
  TX tap. Why: the lock refuses a second producer into R_ER without a consumer, and phase 3's
  RX buffer is written by tp_link, not by the region write port; spec 5.3 puts Y0 in the region
  file and the TX buffer in parallel. Cost if wrong: the A route touches both A arms.

## Fable consult 1 (2026-12-03 ~19:45 EST): the phase 1 design, before any RTL

Brief: D1 half-shape record + doubled ordinals; D2 RX buffer outside the lock via FLG_TP A jobs
with dst = NO_REGION (region code 127 steered); D3 TX tap ports; D4 VEC_RES3 with rx_valid
barrier cleared at accept; D5 byte-slicing packer, per-half constants with re-chosen exponents;
D6 slot k mod 2; verification V1-V6. Advice, condensed, and the ruling on each:

1. D1 sound; guard TP_EMU with an elaboration check that the ordinal ranges are doubled; make
   the interpreter take the ordinal map as a parameter (phase 3 reuses it). Ruling: adopted.
2. Keep D2, but key the RX steer on the committed job's latched FLG_TP and the full 8-bit
   NO_REGION, never on the 7-bit 127 alias; add error latches (RX write to a valid slot,
   VEC_RES3 accept on an invalid slot, FLG_TP on a job whose dst is neither NO_REGION nor R_ER);
   descriptor legality for FLG_TP (with NO_REGION needs bit 0, forbids bit 1; with a dst needs
   R_ER). Bit 7 is the last free flag bit. Ruling: adopted; the legality refusals are made in
   llama_top's TP logic under TP_RES3 (an error on the offending unit), not in seq_desc_fetch,
   so seq_desc_fetch stays byte-identical with the lever off.
3. The zero-half oracle is a composition oracle for the datapath but a structure check for
   routing (an ordinal swap, a slot swap or a KV-head label swap is symmetric under a zero
   half). Add a both-halves-non-zero arm and require the swap-halves program mutant to fail it.
   Ruling: adopted.
4. Biggest confidently-wrong risk: per-half B constants with re-chosen exponents make B differ
   from PP in the last bits and nothing checks them. Ruling: CHANGED THE DESIGN: a half's
   constant record is a byte slice of the PP record with the PP exponents (conv channels, dt and
   a per head, ssm_norm replicated; QK-norm replicated), so B on half h is exactly PP's B on
   those heads for the same inputs, and the packer check is bit for bit on the decoded records,
   with the mutant "re-chosen exponents" and "contiguous heads" required to fail it.
5. Clearing rx_valid at accept is wrong: seq_vec_res is two-pass and reads the slot until done.
   Ruling: adopted: the slot is freed at VEC_RES3's done; rx_exp is latched at A's done and read
   by value at the accept; a write to a valid slot latches an error (checked in GHDL).
6. TX ports with nothing behind them are swept by synthesis. Ruling: adopted: the GHDL llama_top
   rows capture the TX tap and compare it with R_ER's contents and exponent.
7. Two exchanges per block make k mod 2 a constant per exchange kind. Ruling: adopted: the slot
   policy is a generator parameter (default mixer 0, FFN 1) and the interpreter asserts it.
