# 2026-12-03: prompt caching in JC loop mode needs an RTL change

## The question

Oren, 2026-12-03: "are we prompt caching?" Task given to the pcache track (branch `pcache`
from `jc-card` 52666ef0): add exact-prefix prompt caching to `server/llmvhdl_server.py` in
JC LOOP MODE (`--jc-loop-host`, `tools/jc/jc_loop.py` on the BC-250 driving the on-fabric
token loop), so a multi-turn chat prefills only the new tokens. "Do not change RTL. If
continuing is impossible without RTL changes, stop and report exactly why."

Hardware/build: Jungle Cat, both dies on `jccard_swgw1` (tok_loop VERSION 1). No hardware
was touched for this record; every finding is from reading the RTL and host code.

## The answer

Not possible without RTL. Every START of the on-fabric loop forces position 0 and a seam
SEQ_RESET (and refuses to run unless TOK_POS and SEQ_POS read back 0), indexes prompt RAM by
absolute position, and resets the die-B link receiver's expected position to 0. There is no
register or CTRL bit that selects a start position or skips the reset. The host can only
start a sequence from scratch.

Separately, and true for ANY implementation: the Qwen template renders an assistant turn that
precedes the last user message WITHOUT its `<think>...</think>` block, while the tokens that
were on the card when that turn was generated include `<think>\n\n</think>\n\n` (thinking
off) or the full reasoning (thinking on). So under the official template the held sequence is
never a prefix of the next turn's rendering; a cache needs the server to render past turns
"as generated", which is a deliberate departure from the official template (see Design).

## The procedure

1. `rtl/tok_loop_fsm.vhd` F_CHECK: `p <= (others => '0')` unconditionally on START.
2. F_TAKE: unconditional `txn('1', SM_CTRL, CTRL_SEQ_RESET, F_RS1)`; F_RS2..F_RS4 stop with
   `R_SEQ_RESET_FAIL` unless the seam's TOK_POS and SEQ_POS both read 0.
3. F_TOP: `if p < plen then pr_addr <= p(11 downto 0)` -- the prompt is indexed by absolute
   position, and `PROMPT_MAX` (4096) caps a single run's prompt.
4. `rtl/tok_loop_regs.vhd`: CTRL decodes only START(0), ABORT(1), RESEND(2), ROW_READY(3),
   CLEAR(4); the register map (tok_loop_pkg 0x000..0x0C0) has no start-position register.
5. `rtl/jc_link_rx.vhd` lines 91-96: on `run_start`, `exp_seq` and `exp_pos` go to 0 and a
   frame whose header pos differs is refused (SEQPOS_BAD). `c_cons` (LINK_CONSUMED) also
   resets, while die A's F_XW gates on `cfg.link_credit >= p` with p absolute.
6. The seam itself (`rtl/fk33_seam.vhd` ~219, 257-265) does allow continuation: SEQ_POS is
   checked against the card's own next position and the engine state persists unless
   SEQ_RESET is pulsed. `server/tests/run_prompt.c --resume` uses that, single card only;
   pairs are refused in software (`--resume is not supported across two cards`).
7. The sim (`server/tests/jc_sim_loop.c` lines 121-135) mirrors 1 and 2 exactly, so the sim
   cannot be "extended to continue" without departing from the RTL it models.

## Evidence

```
rtl/tok_loop_fsm.vhd  F_CHECK:  p <= (others => '0'); n_gen <= (others => '0'); ...
rtl/tok_loop_fsm.vhd  F_TAKE:   txn('1', SM_CTRL, tl_u32(CTRL_SEQ_RESET), F_RS1);
rtl/tok_loop_fsm.vhd  F_RS4:    if unsigned(tp_r) /= 0 or unsigned(rd_r) /= 0 then ... stop(R_SEQ_RESET_FAIL);
rtl/tok_loop_fsm.vhd  F_TOP:    elsif p < plen then pr_addr <= p(11 downto 0); fs <= F_TOK1;
rtl/tok_loop_regs.vhd:107       c.start <= d(0); c.abort <= d(1); c.resend <= d(2); c.row_ready <= d(3); c.clear <= d(4);
rtl/jc_link_rx.vhd:91-94        elsif run_start = '1' then ... exp_seq <= 0; exp_pos <= 0;
server/tests/jc_sim_loop.c:121  L->pos = 0; L->n_gen = 0; ...
server/tests/jc_sim_loop.c:135  ... || tp || sp) { stop_(L, R_SEQ_RESET_FAIL); ...
server/qwen35_chat.c:~303       if (i > last_query_index) { "<think>\n" reason "\n</think>\n\n" }  -- else no think block
```

What the card holds after a clean loop run: positions 0 .. plen + n_gen - 2. The last
generated id (STOP_ID or the MAX_NEW-th) is pushed to OUT at F_PUSH and the run stops at
F_SCHK before it is fed, so it is never on the card.

## The minimal RTL change (for whoever takes it; not done here)

- tok_loop_regs: a `START_POS` register (e.g. 0x0B0) and a CTRL bit `CONTINUE` (bit 5), or
  "START_POS /= 0 means continue". VERSION -> 2 so the host can gate on it.
- tok_loop_fsm F_CHECK: `p <= start_pos`. F_TAKE: when continuing, skip CTRL_SEQ_RESET and
  instead require seam SEQ_POS = start_pos (and TOK_POS = start_pos), else R_SEQ_RESET_FAIL
  (a host that lost count is refused, the seam's own rule). F_TOP / F_GEN: prompt index
  `p - start_pos`, compare `p < start_pos + plen`.
- jc_link_rx: `exp_pos <= start_pos` on run_start (exp_seq stays 0; die A's tx_pos is
  already the absolute p).
- Host side only: LINK_CREDIT is compared with absolute p while LINK_CONSUMED counts from 0
  per run, so jc_loop writes `credit + start_pos` (or the RTL compares `p - start_pos`).
- KV (HBM) and GDN state (HBM) persist across runs already; nothing to change there.

## Design the host side needs once that lands (not implemented)

- Held state: `(ids_on_card, pos)` where `pos = len(ids_on_card)`, set only after
  `JCLOOP_DONE` with both dies MAX_NEW/STOP_ID: `ids_on_card = prompt_fed + generated[:-1]`.
  Cleared before every run starts (so a crash mid-run leaves it empty), on any Stop/SIGTERM,
  JCLOOP_FAIL, CardError, ssh failure, server restart (it is memory-only), and whenever the
  broker or dies were touched outside the server (broker restart, relink, rezero, reload:
  the server cannot see these, so jc_loop must also check the card, e.g. seam SEQ_POS ==
  held pos, and the new RTL refuses a mismatch).
- Rendering "as generated": the server renders each past assistant turn from the exact ids
  it produced (map keyed by the UI's returned content text and reasoning, per conversation
  prefix), including the generation prompt's `<think>\n\n</think>\n\n`, followed by
  `<|im_end|>` (id = eos, which was generated but never fed) and `\n`; those two go at the
  head of the delta. Any mismatch (edited turn, unknown turn) falls back to a full prefill
  of the same as-generated rendering where possible, else the official template.
- The cache-off arm of any comparison must use the same as-generated rendering, or the two
  arms are not the same sequence and cannot be token-identical.

## Measured and REJECTED, do not retry

- "jc_loop can continue at P with host-only changes": rejected, F_CHECK/F_TAKE above.
- "skip --seq-reset in the server": loop mode never passes it; the RESET is inside the FSM.
- "extend jc_sim_loop to continue": it would then model RTL that does not exist; any oracle
  passing on it says nothing about the card.

## Traps

- The server docstring blames GDN "cannot be rewound". That is true but not the blocker for
  APPEND-only continuation (append needs no rewind). The blockers are the FSM's forced reset
  and the template's think-block drop.

## Open, not answered

- Host-driven hybrid (cache hits via `run_prompt --resume` extended to the pair in
  pl_pipeline.c): software-only, but ~2x slower per position than the loop; breakeven and
  safety of mixing two drivers on one card state not evaluated on silicon.
- Whether the loop's run_start pulses anything into the engine besides the seam writes the
  FSM makes (not found in tok_loop.vhd; to be checked when the RTL change is made).

## Rulings

Fable consult, 2026-12-03 (options: (a) stop and report with an RTL spec; (b) a software-only
hybrid serving cache hits through `run_prompt --resume` extended to pairs; (c) host-side
pieces behind a flag that stays off until RTL lands). Advice, condensed: (a). The brief's
halt clause covers exactly this case. The hybrid wins only when the held history H exceeds
roughly delta + generated tokens (ESTIMATE: loop ~0.31 s/position, host path ~0.63), needs
new pair-resume C code no subagent can run on the card, and splices two drivers onto one
card state (the unfed last id, link exp_pos, LINK_CREDIT), each a silent-wrong-logits
failure that only a logit-level oracle would catch. (c) would be code written against a
register that does not exist and would drift from whatever RTL lands.

Ruling (pcache track): (a). No server or jc_loop code changed. The hybrid is recorded as
REJECTED for now on the ESTIMATE above (not measured on silicon). The RTL change and the
host design above are the hand-off; the RTL change is a card build, so it is the main
session's call.

## 2026-12-03 (later): IMPLEMENTED on branch pcont (not on silicon)

The record's "minimal RTL change" and "host design" above were built, behind a generic, with
these departures (each a ruling below):

- Refusal is its own stop reason, `R_CONT_REFUSED` (13), not R_SEQ_RESET_FAIL, and also covers a
  seam STATUS with ERR or BUSY (a GO still running after an ENGINE_TIMEOUT). ERR_STATUS/ERR_INFO
  hold TOK_POS/SEQ_POS (position refusal) or STATUS (error refusal). Nothing is written to the
  seam on a refusal.
- LINK_CREDIT is compared with `p - p0` in the RTL (the host relays LINK_CONSUMED unchanged), not
  `credit + start_pos` on the host.
- `RUN_COUNT` (0x0B4, RO): STARTs taken since reset. jc_loop prints it after a clean finish
  (`JCLOOP_RUNS`), the server passes it back as `--expect-runs`, and jc_loop refuses before any
  write if it moved (another client's START, a reload, a fresh broker's dies).
- The record's open question "does run_start pulse anything into the engine besides the seam
  writes": ANSWERED by reading rtl/tok_loop.vhd: run_start reaches the gather (invalidate and a
  reset), the host row source, the link row source, jc_link_tx (seq restarts at 0) and
  jc_link_rx (now: exp_pos <= START_POS). Nothing reaches the engine; only the FSM's seam
  writes do.

ABORT mid-continuation, MEASURED in tb_tok_loop_cont A1 (GHDL, behavioural seam): a CONTINUE at 7
ABORTed after its first id left BOTH dies' seams at position 10 (positions 0..9 held, the delta
7..9 included). A CONTINUE at the host's would-be position 13 was refused by both dies; a
CONTINUE at 10 would have been ACCEPTED: the card refuses only on a position mismatch, it cannot
know which ids were fed. So the host invalidates on every Stop/abort/error (it does), and the
card's check is the backstop for what the host cannot see.

Trap hit: both seam models read SEQ_POS back as the last WRITTEN value, the card reads its own
position. See docs/debugging/2026-12-03_sim-seq-pos-read-was-the-written-value.md.

### Rulings (pcont track)

Fable consult, 2026-12-03, on the design above. Advice, condensed: (1) the refusal is sound if
SEQ_POS is compared at full width (it is, 32 bits; TOK_POS is 16 and C_MAXPOS 16384); the real
hole is one-sided refusal in a pair (B refuses, A runs on and blocks on credit, or the reverse):
the host must treat the pair as a unit; a stale ERR bit would make every continue refuse
silently, so log which check failed. (2) Compare credit in the RTL against p - p0; LINK_CREDIT
is cleared by the START write already. (3) Retry a refusal once as a full prefill, logged, then
surface an error. (4) Key on ids, never on text; add a RUN_COUNT register to close the
"another client at the same position" hole.
Ruling: all four taken. (1) jc_loop reads die B's state right after its CONTINUE START and
does not start die A if B refused (both stay where they were); any other failure ABORTs both
(abort_all, unchanged); the server logs the refusal text. (2) as advised. (3) one retry; a
second failure is the request's error. (4) the prefix check is on ids; the text key only
selects stored ids, and an unknown turn falls back to the official template (then a MISS on
ids); RUN_COUNT added. MAXPOS needs no new START check: F_TOP's `p >= kvmax` stop (R_MAXPOS)
is position-absolute and applies to a continuation unchanged.

### Still open

- Silicon: nothing here has run on a card. The plan is in the pcont report.
- A host-path seam client (run_prompt) that leaves both dies at exactly the held position
  without a loop START is invisible to both checks.

## 2026-12-04: review fixes (branch pcont, not on silicon)

Review findings (C1, M1-M8) closed on branch pcont, each with a test watched failing first. The
first "Still open" item above about a host-path client is CLOSED by HOST_WROTE below; the list
under "Still open (2026-12-04)" supersedes the one above.

- C1, a real rezero was accepted. `jc_bc_lane.sh rezero` zeroes the GDN state over USER4 and
  moves no position, so the dies stood at the held position over a zeroed state and both checks
  passed. The previous tests modelled a rezero as a seam SEQ_RESET and passed for that reason.
  Fixed two ways: (1) rezero ends with `jc_relink.py seqreset` (SEQ_RESET|CLR_ERR on both seams
  through the broker, read-back 0/0, ^JCLANE_FAIL if not), so a zeroed state stands at position
  0; (2) both brokers report a per-process `broker_id` in `status`, jc_loop prints it on
  JCLOOP_RUNS, the server passes it back (`--expect-broker`) and jc_loop refuses before any
  write when it changed. The tests now model the real rezero (jc_sim_broker `sim_zero`: state
  chain reset with no seam write and no position moved, plus `sim_restart`: new identity, card
  kept), and a teeth test shows the card alone continues over the zeroed state with ids that
  differ from a full prefill.
- M1, RUN_COUNT aliasing across a reset: RUN_TAG (0x0B8, CONTINUE only). jc_loop writes a fresh
  random non-zero tag before every START; the START latches it and consumes the written value
  (a START with no write latches 0); `--expect-tag` refuses on a mismatch.
  Trap hit: mutant M19 (a loop reset keeps the latched tag) first SURVIVED, because the last
  START before the bench's reset case latched tag 0, so "reads 0 after reset" could not tell a
  clear from a keep; the bench now latches a non-zero tag before the reset case.
- M2, host-path writes: STATUS bit 19 HOST_WROTE (CONTINUE only), set by reset and by every
  host write jc_seam_mux forwards to the seam, cleared only when a plain START's SEQ_RESET
  read-backs pass; a CONTINUE refuses (R_CONT_REFUSED) while it is set. Held in tok_loop_fsm,
  derived in tok_loop from the mux's host AW grant while the loop does not own the seam
  (jc_seam_mux unchanged).
- M3: bench case HG (a GO that never completes, ENGINE_TIMEOUT, seam BUSY at 2 with SEQ_POS =
  TOK_POS = 2, CONTINUE at 2) and mutant M18 (drops only `or rd_r(1) = '1'`), killed; the same
  mutant survives the bench without HG (the attribution control).
- M5: loop mode caps n_ctx at PROMPT_MAX (4096); an explicit `--n-ctx` above it is refused.
- M6: the server fetches the remote log from this request's UI_REQ marker, not a fixed tail.
- M8: run_card.sh gates on `^JCCARD_TOK_CONT_OK` after the nonce (full flow) and on
  `^JCCARD_TOK_CONT_RESUMED` (a resumed build, whose build_card.tcl branch never runs the lever
  block; the review's "including resume" was wrong on that point).
- M4, M7: notes only (the seam models keep one position counter where the card has two; the
  TurnStore keeps ids past a stop-string cut). Both are in llmvhdl_server.py's docstring.

VERSION stays 2: no VERSION 2 bitstream has been built, so VERSION 2 is defined to include
RUN_TAG and HOST_WROTE.

Named surviving mutant (by construction): tok_loop_cont.json M21, HOST_WROTE's power-up value
'0'. Every bench asserts the loop reset at t=0, which sets the bit, so no bench can see the init
value.

### Still open (2026-12-04)

- Silicon: nothing here has run on a card.
- A USER4 load (coe_load) into the GDN state or KV region while the SAME broker stays up is
  not caught: no position, count, tag, HOST_WROTE or broker identity moves. Not a routine path
  (the BMC carries one broker or coe_load at a time). The complete fix is a card-side USER4
  write counter in the tok cell that a CONTINUE refuses on; not built.
- The broker-identity check is conservative: any broker restart (a `scan`, a stop/start) is a
  cache MISS even when the card kept its state. Costs one full prefill, never a wrong value.
- M4: after ENGINE_ERR the card's TOK_POS runs one ahead of SEQ_POS; the models keep them equal,
  so no bench exercises the TOK_POS-on-error refusal path (silicon is stricter than the model).
