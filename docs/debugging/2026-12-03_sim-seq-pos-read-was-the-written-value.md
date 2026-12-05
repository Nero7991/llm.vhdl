# 2026-12-03: both seam models read SEQ_POS back as the last WRITTEN value; the card reads its own position

## The question

pcont track (branch `pcont` from `jc-card` 568de9bb), 2026-12-03, while adding the token loop's
CONTINUE refusal (a CONTINUE at START_POS runs only if the die's seam reads SEQ_POS = START_POS
and TOK_POS = START_POS). First draft of the GHDL bench, before running it: would the
behavioural seam (`sim/seam_beh_model.vhd`) and the C sim seam (`server/fk33_sim.c`) answer
SEQ_POS the way the card does after a run of positions 0..6?

## The answer

No. Both models returned the last value WRITTEN to SEQ_POS (6), while `rtl/fk33_seam.vhd` reads
A_SEQ_POS as `cur_pos`, the card's own next position (7), and SEQ_RESET clears both. A check
written against the models would have refused every correct continuation (or, if written to
pass on them, been off by one on silicon). Both models now read the position counter
(`cur_pos` / `next_pos`).

## The procedure

1. Read the RTL read mux: `rtl/fk33_seam.vhd` ~1119 `when A_SEQ_POS => rv := cur_pos`; the
   write at ~1000 goes to `r_seq_pos`, which is compared at GO and never read back; SEQ_RESET
   (~944) clears `cur_pos` and `r_seq_pos`.
2. Read `sim/seam_beh_model.vhd`'s read mux: `16#20# => seq_pos` (the written variable).
3. Read `server/fk33_sim.c` sim_reg_read32: no SEQ_POS case, so `default: *v = s->reg[o/4]`,
   the written value; SEQ_RESET clears `next_pos` but not `reg[SEQ_POS]`.
4. Probe the C model over a live jc_sim_broker (no hardware): write SEQ_POS 5, read, SEQ_RESET,
   read.

## Evidence

```
after write 5
after reset 5
```
(step 4: the RTL would read 0 then 0 -- nothing was run, so cur_pos stayed 0.)

## Measured and REJECTED, do not retry

- "Compare START_POS with SEQ_POS - 1 (the last position written)": that is the models'
  semantics, not the card's; the RTL reads `cur_pos`.

## Traps

- The existing host code (`pl_backend.c` pl_seq_reset's read-back, pl_resume_pos) already
  assumed the card's semantics; nothing on the models' side ever read SEQ_POS after a run that
  was not preceded by a fresh broker, so the divergence was invisible: a second
  `run_prompt --seq-reset` on one sim broker would have read the previous run's last position
  and refused (-5), but every test starts a fresh broker per run.

## Open, not answered

- Whether any other seam register has the same written-versus-state split in the models
  (not audited).
