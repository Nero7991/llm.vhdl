# N2: B background state movers, design addendum (2026-12-02)

Status: addendum to `docs/superpowers/specs/2026-12-02-jc-next-fabric-lever-design.md` section 3.1
(lever 1) and section 6 (R1, R2), for card build N2 on top of N1 (branch `n1`, built as
jccard_n1a). Autonomous rulings (CLAUDE.md AUTONOMY) after a Fable consult (section 7). Labels:
**MEASURED** (source named), **DERIVED** (arithmetic shown), **ESTIMATE** (assumption named).
Cycles are 125 MHz `clk_core` cycles unless marked.

## 1. Where B's state save and load happen today (branch n1)

One B job is one GDN layer for one token. Serially, inside the job:

| step | where | clock |
|---|---|---|
| D issues the job, the adapter prefetches q/k/v, z, beta, alpha into its memories | `rtl/gdn_bsplit.vhd` `bp` (S_WQZ..S_WAE under B_GRP_WIDE) | clk_core |
| start crosses (`u_tgo`), exponent captures, `b_start` | `bq` C_IDLE..C_GO | bclk |
| LOAD layer L: mantissas, exponents, conv taps, then the layer's constants (CONST_EN) | `rtl/gdn_job_seq.vhd:207` S_LOAD -> `rtl/gdn_state_store.vhd` sequencer `seq` (Q_MANT, Q_EXP, Q_CONV, Q_CONST) -> four `gdn_state_axi` movers | job_seq bclk, movers aclk_a |
| run gdn_block | job_seq S_GO..S_RUN | bclk |
| refill the conv taps from this token's qkv column (reads `u_mq_q`) | job_seq S_TAP | bclk |
| SAVE layer L: mantissas, exponents, conv taps | job_seq:274 S_SAVE | aclk_a movers |
| done: `busy` falls (`gdn_job_seq.vhd:171`), `bq` C_RUN (`gdn_bsplit.vhd:1178`) sends `bdone_p`, the adapter (S_XW, :918) drains y and raises `dn` | | bclk -> clk_core |

The store holds ONE resident layer. Its read master is shared with the norm gain fetch through
`gnmx` (`rtl/llama_top.vhd:1914`, on b_aclk: the norm takes the channel only when the store has no
read burst outstanding and ARVALID low). Its two masters reach HBM through `bc_port_grant` (the BD,
on aclk_a), which gives the port pair to B or C and switches only when the owner is quiet.
`u_err(U_B)` is tied '0' (`gdn_bsplit.vhd:576`): a store error never reaches D (only `bst_err`).
D (`rtl/seq_desc_fetch.vhd`) runs one job at a time; every token end funnels through S_TOKDONE
(:887; entered from END_TOKEN :794, desc_bad :781, chk_bad :786, epoch/unit error :858/:863,
abort :872, S_ABORT :884, S_WAITPF abort :767).

At 27B (DERIVED from MEASURED bench phases, spec 2.2): save 16,693, load 18,304, together 34,997 of
B_JOB 105,837 (N1: ~86,586 after B wide's -19,251).

## 2. What overlaps what (the design)

```
job L   : [adapter prefetch][captures][LOAD L only if no valid tag][run L][refill] done
bg      :                                                                   [SAVE L][LOAD L+1]
D       : ... B(L) done -> A ssm_out, VEC_RES, norm, FFN, ... -> B(L+1) issue
job L+1 : [adapter prefetch][captures][wait for bg idle][tag hit: skip load][run L+1][refill] done
```

- **The job ends at the refill.** `gdn_job_seq` (generic BG) drops `job_busy` and pulses `done`
  after S_TAPD; `bq` arms on `job_busy`'s rise and sends `bdone_p` on its fall. `busy` keeps its
  meaning (anything in flight, background included).
- **Background**: S_SAVE L, then, if a target exists, S_PLOAD L+1 into the same resident buffer.
  One buffer suffices because the save of L reads it before the load of L+1 writes it, and the
  store runs them strictly in sequence (one sequencer, one start at a time).
- **The tag** `res_valid`/`res_layer` records a prefetch that COMPLETED WITHOUT ERROR and was not
  invalidated while running. A start for that layer skips the load (hit); any other start loads
  synchronously (miss if a tag existed, cold if not). The tag is consumed by every start.
- **Prefetch target**: L+1 only if L+1 < NLY and layer L+1 has started on this die since reset
  (`seen` mask). Die A (B ordinals 0..24) never prefetches 25; die B stops at 47 by the bound; the
  first token after configuration prefetches nothing (~6 ms once, DERIVED: 856,621 cycles at 125
  MHz).
- **A start that arrives during the background is held** (`pend`) and taken only when the
  background is idle; if the held start is for a layer other than L+1 the prefetch is skipped.
- **The refill stays in the foreground**: it reads `u_mq_q` (this token's qkv), which the adapter
  overwrites for the next job as soon as this one is done.

## 3. Hazards, and what guards each

| # | hazard | guard (mechanism, not schedule) | check |
|---|---|---|---|
| H1 | state for L+1 loaded while L runs | impossible: the prefetch is issued only from S_SAVEW of L, after run and refill; the block's next start is held until the background is idle | `bgacct` (sim): a hit's job window contains no load and no save |
| H2 | save of L vs load of L+1 on the shared read channel | the save is write-only; save and load are sequential in the store. The norm gain fetch shares AR/R: the movers yield (`ar_hold`) at a burst boundary while the norm wants the channel | `gnmx`'s existing owed-burst assert; jitter bench rows |
| H3 | token done with a save (or prefetch) in flight | D's S_TOKDONE holds `tok_done` low and `busy` high while `bg_busy`; its own watchdog releases with ERR_WDOG | `tb_seq_desc_fetch_bg*` (each token-end path with the background held high); `tb_llama_top` token-release check: store idle and no bst burst (AR, W or B) outstanding at every `tok_done` rise |
| H4 | abort mid-transfer | S_ABORT ends in S_TOKDONE, which drains | as H3, with ABORT_AT |
| H5 | reset mid-transfer | not changed in kind (a reset inside a job always had bursts in flight); the window grows only to "until the drain", and D's `busy`/`tok_done` already tell the host when it is safe. Host rule unchanged: reset only when D is idle | none new; stated |
| H6 | a token advance or sequence reset applied over background traffic (tap rotation pointer is store-global) | `bq`: a start carrying either flag while `js_busy` WAITS (C_BGW) and sets the sticky hazard flag into `u_err(U_B)`; the flags also clear the tag (`inval`), before the start reaches the sequencer | unit bench; mutant "flags applied without the wait" |
| H7 | a prefetch consumed across a token boundary (taps saved under one rotation, read under the next) | the tag is cleared by `inval` when the advance is applied, which precedes the next token's first start; `seen` keeps real programs from prefetching past their last layer | sim warning BG_TAG_DISCARD, required absent in every real-shaped row |
| H8 | a prefetch that failed (DECERR / SLVERR) used as valid | the tag is set only when `ss_done` arrives with `ss_err` = '0'; the store's error is sticky (until reset) and now reaches D: ERR_UNIT at the next B done, ERR_BG at the drain | unit bench with an injected error on a prefetch; mutant "tag set despite the error" |
| H9 | the address of a transfer changing mid-transfer | `ss_layer` is `ssl_q`, set one edge before the load or save starts and held to its done; a held start never writes it while the background runs | mutant "ss_layer from the live input" |
| H10 | the exponent captures of job L+1 overlapping the background | captures write `gdn_block`'s exponent store, not the state store; the block does not run until the start is taken | none needed; stated |
| H11 | the constants of L+1 loaded by the prefetch | read by the block only during run L+1; the save writes no constants | covered by the value rows (tokens 1+ use prefetched constants) |
| H12 | host reads of x-out or the state arena gated on anything but D's `tok_done` | D's drain is the only gate; a host tool waiting on another signal bypasses it (no GHDL row can see this) | silicon procedure: ctxtest and K1 read after `tok_done` only (open item) |

The equivalence argument: a prefetch loads exactly the bytes a synchronous load at the job's
start would have loaded, because between the prefetch and the job (a) nothing writes layer L+1's
HBM image (only save(L+1), after its own run; host writes happen between tokens, after the drain
and before the advance clears the tag), (b) nothing writes the resident buffer (movers idle,
block idle, refill done, constants only rewritten by the prefetch itself), (c) the transfer's
address is held, and (d) the tap rotation pointer does not move (H6/H7).

## 4. The refusal checks

1. **Tag**: hit only on (valid, same layer, completed without error, not invalidated). Anything
   else reloads synchronously; values never depend on the guess (R2).
2. **Interlock**: the next job's start is held until the background is idle (not "the gap is 136k").
3. **Drain**: D releases no token while `bg_busy`; one place, S_TOKDONE, every path.
4. **Boundary flags**: applied only with the store idle, and reported if they had to wait.
5. **Errors**: the store's error and the hazard flag reach D (ERR_UNIT at a B done, ERR_BG = x"9"
   at the drain). Sticky until reset: one failed transfer fails every later token until reset
   (state in HBM is no longer trustworthy).

## 5. The shared read channel

`gdn_state_axi` gets `ar_hold`/`aw_hold` (default '0'): no new AR/AW while high; an address
already up is never withdrawn (it falls only on an accept edge); bursts in flight complete. Under
B_BG_MOVE, `ar_hold` = `gnmx`'s `x_want` (already on b_aclk, falls when the norm's fetch is done,
no hysteresis needed). `aw_hold` stays '0': the save is write-only and does not block the norm.
The C half (yield the port pair to unit C on its request) is deferred to N3 (ruling N2-R4).

Counters: simulation only (`bgacct`'s running totals are the spec's B_PREFETCH_MISS), plus the
silicon breakdown sweep's per-step cycles: a hit B_JOB reads ~51.6k, a cold or miss ~69.9k, a
norm starved by a load shows in VEC_NORM, a C held by the grant in C_JOB (ruling N2-R5).

## 6. Prediction (DERIVED)

- B_JOB on a hit: 86,586 - 34,997 = **51,589** (N1 B_JOB from spec section 8 minus save + load).
- Die A: 6,545,340 - (25 x 16,693 + 24 x 18,304) = 6,545,340 - 856,621 = **5,688,719**.
- Die B: 6,416,552 - (23 x 16,693 + 22 x 18,304) = 6,416,552 - 786,627 = **5,629,925**.
- Pair: 125e6 / 11,318,644 = **11.04 tok/s** at position 0, from N1's 9.64 (the spec's 11.45
  included lever 3's dropped upper bounds). Token 0 after configuration: no prefetch (+856,621 /
  +786,627, once).

## 7. Fable consult (2026-12-02) and rulings

Advice (Fable, summarised):
1. The equivalence argument needs two more clauses: nothing writes the resident buffer between
   prefetch and run, and the transfer address is held. The tap rotation pointer is store-global,
   so a cross-token prefetch is a value hazard; make the token boundary explicit (a per-die
   last-layer generic or D's knowledge), keep `seen` as the address guard.
2. The last B job of a token now leaves ~17k of save traffic behind the tail; the randomized slave
   must delay BRESP past the adapter's done, or the token-release check is decoration.
3. `bq` must arm on `job_busy`; assert B_JOB cycles directly, not only the zero-load window.
4. Reset with background outstanding: pre-existing class, larger window; host rule "never reset
   while busy".
5. State the error stickiness: the store's error is sticky until reset.
6. Policy: L+1 plus `seen` plus an explicit boundary; no successor table; 6 ms once is nothing.
7. Drain in S_TOKDONE is right; keep `busy_r` high and `tok_r` low, ignore `abort_r`; release on
   watchdog; do NOT gate `go` on `bg_busy` (pend and the S_ISSUE watchdog already cover it).
8. Hold: unconditional is right; no `aw_hold` from the norm; defer the C half to N3 with a
   measured trigger (C_JOB in the breakdown).
9. Counters: sim plus breakdown; add ERR_BG to the host decoder table.
10. Mutants to add: busy = job_busy or store busy (the one-cycle seam hole); tag set despite a
    store error (with a slave error arm); BRESP delayed past done; `ss_layer` from the live input;
    `bq` arming on busy. Expect "tag set at load start" to survive (the interlock covers it).
11. Most likely silicon-only failures: a host tool reading x-out or the state arena on a signal
    other than `tok_done`; SLR0 timing; background HBM traffic slowing A's streams (blamed on A).

Rulings:
- **N2-R1 (adopted)**: build exactly lever 1 on the N1 card (spec R1). Knob `JC_BG_LEVERS`, needing
  `JC_NORM_LEVERS=1` like the N1 knobs; generic `B_BG_MOVE` (llama_top), `BG_MOVE` (gdn_bsplit),
  `BG` (gdn_job_seq), all default false.
- **N2-R2 (partly adopted, advice 1 and 6)**: target = L+1 with `seen` and `inval`. No per-die
  last-layer generic: both dies run one bitstream, so a per-die generic means two card builds; and
  D's lookahead is one descriptor, too short to see the next B job. The boundary is made a CHECKED
  property instead: the tag is cleared before the next token's first start can be taken (H6/H7),
  and a discarded valid tag is reported (BG_TAG_DISCARD) and required absent in every real-shaped
  row. Values are safe either way; only time is at stake.
- **N2-R3 (adopted, advice 7)**: drain in S_TOKDONE only, own watchdog, release with ERR_WDOG; no
  `go` gate.
- **N2-R4 (adopted, advice 8)**: the yield is the norm half only (`ar_hold` = `x_want`); the C half
  and its new crossing wait for N3, triggered if silicon C_JOB on N2 exceeds N1's.
- **N2-R5 (adopted, advice 9)**: no new seam registers; the R2 "sticky B_PREFETCH_MISS count" is
  the simulation account plus the breakdown's per-step cycles. ERR_BG joins the host decoder.
- **N2-R6 (adopted, advice 2 and 10)**: the randomized bst slave delays AR acceptance, R beats,
  AW/W acceptance and BRESP; the unit bench injects a store error on a prefetch; the five extra
  mutants are in the harness.
- **N2-R7 (adopted, advice 4 and 5)**: no host status bit for `bg_busy`: D's `busy` stays high
  through the drain, so it already says "not safe to reset"; stickiness stated in section 4.
- **N2-R8 (recorded, advice 11)**: the silicon procedure must read x-out only after `tok_done`,
  and compare A.win on N2 with N1 to catch background traffic slowing A (open item).

## 8. Open, not determined

- Whether background state traffic slows A's weight streams through the HBM switch (different
  ports; not modelled in any bench).
- Timing in SLR0 at bclk +0.090 (normw1) with the new state and the hold path: only the card
  build answers.
- C's grant wait under background traffic (N2-R4's trigger).
- Whether every host tool reads results strictly after `tok_done` (H12).

## 9. Measured after implementation (2026-12-03, appended; nothing above is edited)

- Bench B job (tb_llama_top bsplit shape, core cycles, MEASURED GHDL): lever off 1942; lever on,
  cold 1817 (save gone, -125), hit 1627 (save and load gone, -315). The hit is the off job minus
  both phases with nothing added (the background never delayed a start: bgwait 1 bclk), which
  is the structure section 6 assumes. The 27B figures themselves are not measured in GHDL.
- The yield (section 5) NEVER ENGAGED on any bench row, including a slow slave (read latency
  600 per burst, jitter 600): 0 events from gdn_state_axi's simulation-only YIELD account. In
  this schedule the norm fetch after a B job lands in the background's save (write-only) and the
  next layer's first norm after the background. Correctness does not rest on it (gnmx's
  ownership rule); whether it engages on the card is open (H2 row stands as a guard, not as a
  measured effect).
- D's drain (H5) is reached at the top only with the slow slave: there the bench's TOKEN RELEASE
  check kills a D that cannot see bg_busy. At the bench's normal latency the background ends
  before the token's tail.
- H6 / `inval` (U13): equivalent under D's schedule; kept as defence in depth.
