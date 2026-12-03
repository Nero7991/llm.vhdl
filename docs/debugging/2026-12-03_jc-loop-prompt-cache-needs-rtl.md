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
