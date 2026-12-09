# 2026-12-08: tb_llama_top's TP rows failed on branch c-levers. An extra delta on hr_data

## The question

Branch c-levers (90ff1b95, the C hang word and C's levers as llama_top generics), GHDL 1.0.0
mcode, `sim/regress.sh --only llama_top --jobs 2`: PASS 40, FAIL 3. The three:

```
FAIL sim:tb_llama_top_pair3   272s  tb_llama_top.vhd:4782 TP check: at the VEC_RES3 of step 9 (slot 0) the TX tap disagrees with R_ER ...
FAIL sim:tb_llama_top_rxrace  485s  ... step 17 (slot 0) ...
FAIL sim:tb_llama_top_tp      403s  ... step 17 (slot 0) ...
```

## The answer

The bench, not the design: tb_llama_top's TP check (`snapr` and the RES_META_CHK scan,
sim/tb_llama_top.vhd ~4627 and ~4744) moves `tp_haddr` and reads `hr_data` exactly three
`wait for 0 ns` later. 90ff1b95 split llama_top's `hr_data <= mem(...)` into
`hr_data_w <= mem(...)` plus `hr_data <= ... else hr_data_w`, which is a FOURTH delta, so the
check read the previous address's element and saw a TX tap / R_ER mismatch. Fixed by making
`hr_data` one assignment again in both tops (llama_top, and gen_cardtop.py's card form), with
the C_DBG_WIN arm first in the same statement.

## The procedure

1. Control on the base branch (tp3h-diag 47be5366, which c-levers branched from at 971c9d4e
   plus ledger-only commits): the same three rows, `--jobs 1`: all PASS (412 s, 280 s, 487 s).
   So the failure belongs to the branch.
2. Read the failing check: the comparison reads R_ER through the host window; the read
   procedure waits a fixed three deltas. The branch added a signal between `mem` and
   `hr_data`. Nothing else on the branch touches the TP path.
3. Fix, then the three rows on the fix: PASS (413 s, 280 s, 485 s); tb_llama_top_chang and
   tb_fk33_cardtop_ident PASS; the composition bench's teeth (the card top's overlay removed)
   still KILLED.

## Evidence

Base control: `/mnt/storage/fk33_builds/scratch/clev_base_{tb_llama_top_tp,pair3,rxrace}.log`.
Fix: `/mnt/storage/fk33_builds/scratch/clev_fix_*.log`.

## Measured and REJECTED, do not retry

- "The failure is pre-existing." Rejected by the base control above (all three PASS there).

## Traps hit

- 40 of 44 llama_top rows passed with the extra delta: only a bench that counts deltas sees it.
  A combinational read port's delta depth is part of its contract with tb_llama_top.
- The same session first called the `sim:cardtop` failure pre-existing without a base run; the
  base run then showed the same STALE (tb_fk33_cardtop_ident.vhd behind tb_llama_top.vhd's
  RES_META_CHK edits), but the claim should have waited for it.

## Open

- tb_llama_top's three-delta read is fragile against any future intermediate signal on the
  host read path; not changed here (another track's bench).
