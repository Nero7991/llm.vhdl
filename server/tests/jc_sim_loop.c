/* server/tests/jc_sim_loop.c -- see jc_sim_loop.h. Register offsets and reasons are
 * rtl/tok_loop_pkg.vhd's; the per-position sequence is tok_loop_fsm's state list. */
#include <stdlib.h>
#include <string.h>
#include "jc_sim_loop.h"
#include "../fk33_seam.h"
#include "../embed_mv4i.h"

enum { S_IDLE, S_RUN, S_STOPPED };
enum { W_NONE, W_ROW, W_LINK, W_CREDIT, W_TOKEN, W_OUT, W_ARGX };
enum { R_NONE, R_MAX_NEW, R_STOP_ID, R_MAXPOS, R_ABORT, R_ENGINE_ERR, R_ENGINE_TIMEOUT,
       R_SEAM_ERR, R_LINK_TIMEOUT, R_RETRY_EXH, R_BAD_CONFIG, R_SEQ_RESET_FAIL, R_GATHER_ERR,
       R_CONT_REFUSED };
#define SB FK33_SEAM_BASE          /* 0xE000, server/fk33_seam.h:227 */
#define OUT_DEPTH 1024u
#define MAXP 4096u

typedef struct { uint32_t pos, exp, seq; int bad; uint16_t *m; } frame;
struct jc_loop {
  fk33_transport *t;
  unsigned n;
  int state, wait, owns;
  uint32_t reason, pos, n_gen, plen, max_new, row_src, role, resend_cap, stop[8];
  uint32_t c_plen, c_max_new, c_row_src, c_role;   /* as written; latched into the run's at START */
  uint32_t next_tok, next_v, row_exp, row_addr, prompt_addr, out_ack, out_addr, credit;
  uint32_t kvmax, g, row_ready, consumed, frames_sent, frames_good, crc_fails, resends, cleared;
  uint32_t seqpos_bad, overruns;
  uint32_t prompt[MAXP], out[OUT_DEPTH];
  uint16_t *hrow;
  jc_loop *peer;                   /* a -> b */
  frame q[2]; int qn;              /* RXDEPTH 2 */
  frame held; int has_held;
  unsigned long drop_nth, sent_total;
  unsigned long drop_every, sent_all;   /* jc_loop_drop_every: corrupt every Kth frame, resends included */
  uint32_t last_arg, link_downs;        /* TL_LAST_ARGMAX (0x070), TL_LINK_DOWNS (0x094) */
  /* link-downs (2026-12-02, docs/debugging/2026-12-02_jc-lane-linkdown-analysis.md). `down` is
   * jc_link_rx's sticky down flag: set by a chan_up fall, cleared by the next good frame, and
   * (with bad) it is LS_PAUSED whatever the FSM waits for. jc_loop_down_every (on B): a
   * chan_up fall right after every Kth good frame B commits, nothing lost (the silicon case:
   * the lane drops between frames). jc_loop_swallow_every (on A): every Kth frame A sends,
   * resends included, is lost to a chan_up fall (B counts the down, no CRC fail).
   * jc_loop_lose_silent (on A): A's Nth frame (1-based, resends included) is lost with NO
   * counter moving, as a frame that lands while B's RX is still down from a fall already counted. */
  int down;
  unsigned long down_every, swallow_every, lose_nth;
  uint32_t tmo_link;               /* TL_TMO_LINK (0x030): stored, read back; the model never times out */
  uint32_t fail_pos, fail_reason;  /* jc_loop_fail_at: stop with fail_reason on reaching fail_pos */
  int fail_on;                     /* reason 0: drop to IDLE there instead (a die reset mid-run) */
  /* the gather (2026-12-02): rows from pl_embed_mv4i, served only when the host-written
   * EMB_BASE equals the base the table was "placed" at (jc_loop_gather) */
  pl_embed_mv4i_t *emb; uint64_t emb_want, emb_base; uint32_t gathers;
  /* the lane's own state (2026-12-03, docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md).
   * LINK_STATUS bits 3..0 read 0xD on a pair's sender (no RX lane) and 0xF on the receiver,
   * as on silicon. jc_loop_link_dead: the GT PLL is unlocked (TX_UP|GTG_LOCK only, the
   * receiver's RX down with PAUSED|BAD|DOWN set) and every frame is lost with no counter
   * moving, until an Aurora reset: a LINK_CTRL write with pma_init (bit 1) set, then one with
   * bits 1 and 0 both clear. While bit 0 or 1 is set the die reads GTG_LOCK only. After the
   * release the lane reads down for `slow` more LINK_STATUS reads; `stuck` never returns.
   * The receiver's sticky 0x700 survives the reset and clears on START, as on silicon
   * (A 0xD, B 0x70F after the 2026-12-03 reset). */
  uint32_t link_ctrl, lnk_sticky;
  int no_rx, lnk_dead, lnk_stuck, lnk_pma;
  unsigned long lnk_slow, lnk_slow_left;
  jc_loop *src;                    /* b -> a: the sender whose TX feeds this die's RX */
  /* CONTINUE (2026-12-03; rtl/tok_loop's CONTINUE generic, jc_loop_continue_cap): START_POS
   * (0x0B0) and CTRL bit 5, VERSION 2, CAPS bit 18, RUN_COUNT (0x0B4). p0 is the run's first
   * position, latched at START (0 unless CONTINUE); every prompt index, the prompt/generation
   * boundary, die A's credit wait and die B's expected frame position are relative to it, as
   * in tok_loop_fsm and jc_link_rx. */
  int cont_cap;
  uint32_t c_start_pos, p0, run_count;
  /* pcont review fixes (2026-12-04), CONTINUE only: RUN_TAG (0x0B8; tag_w the written tag a START
   * latches into tag_l and consumes) and STATUS bit 19 HOST_WROTE (set by a host-path seam write,
   * jc_loop_host_wrote, and at creation; cleared when a START's SEQ_RESET read-backs pass; a
   * CONTINUE refuses while it is set), as rtl/tok_loop_fsm.vhd and tok_loop_regs.vhd */
  uint32_t tag_w, tag_l;
  int host_wrote;
  /* TP phase 3's ARGX gather (2026-12-06, jc_loop_tp3; rtl/llama_top.vhd's END_TOKEN hold, tp1-ledger
   * "phase 3 Task 3/6"): at each token end the die sends (best raw value, GLOBAL index = local
   * ARGMAX + ROW_BASE, exponent) to its peer, waits for the peer's of the same position, and takes
   * the larger value, a tie to the lower global index; exponents that differ stop it (err_tp on the
   * card, ENGINE_ERR here). ROW_BASE and the inbox's reset come from the TP page's START
   * (jc_loop_tp_start, the broker's sim_tp_start op); a die whose TP link was never started holds
   * at its first token end, as the card's hold does. Inbox: 4 positions (the peer can be at most
   * one token ahead: it needs this die's ARGX to pass its own). */
  jc_loop *tp_peer;
  int tp_started, ax_posted;
  uint32_t tp_row_base, argx_merges, argx_peer_wins;
  struct { uint32_t pos, gidx, exp; int32_t val; int v; } ax_in[4], ax_own;
};

static int sw(jc_loop *L, uint32_t off, uint32_t v) { return L->t->reg_write32(L->t->ctx, SB + off, v); }
static int sr(jc_loop *L, uint32_t off, uint32_t *v) { return L->t->reg_read32(L->t->ctx, SB + off, v); }
static void stop_(jc_loop *L, uint32_t r) { L->reason = r; L->state = S_STOPPED; L->owns = 0; L->wait = W_NONE; }

jc_loop *jc_loop_new(fk33_transport *t, unsigned n_embd)
{
  jc_loop *L = calloc(1, sizeof *L);
  int k;
  if (!L) return NULL;
  L->t = t; L->n = n_embd; L->resend_cap = 3;
  L->tmo_link = 0xFFFFFFFFu;       /* rtl/tok_loop_pkg.vhd TMO_LINK_DEFAULT (final review I2) */
  L->fail_pos = 0xFFFFFFFFu;
  L->host_wrote = 1;               /* reset sets HOST_WROTE (rtl/tok_loop_fsm.vhd) */
  for (k = 0; k < 8; k++) L->stop[k] = 0xFFFFFFFFu;
  L->hrow = calloc(n_embd, sizeof *L->hrow);
  L->held.m = calloc(n_embd, sizeof(uint16_t));
  for (k = 0; k < 2; k++) L->q[k].m = calloc(n_embd, sizeof(uint16_t));
  return L;
}
void jc_loop_pair(jc_loop *a, jc_loop *b) { a->peer = b; b->src = a; a->no_rx = 1; }
void jc_loop_link_dead(jc_loop *L, int stuck, unsigned long slow)
{
  L->lnk_dead = 1; L->lnk_stuck = stuck; L->lnk_slow = slow;
  if (L->src) L->lnk_sticky = 0x700u;   /* the receiver: PAUSED, BAD, DOWN (B 0x705, 2026-12-03) */
}
/* the lane carries frames: neither end dead nor held in reset */
static int lnk_ok(const jc_loop *L) { return L && !L->lnk_dead && !(L->link_ctrl & 3u); }
void jc_loop_drop(jc_loop *a, unsigned long nth) { a->drop_nth = nth; }
void jc_loop_drop_every(jc_loop *a, unsigned long k) { a->drop_every = k; }
void jc_loop_down_every(jc_loop *b, unsigned long k) { b->down_every = k; }
void jc_loop_swallow_every(jc_loop *a, unsigned long k) { a->swallow_every = k; }
void jc_loop_lose_silent(jc_loop *a, unsigned long nth) { a->lose_nth = nth; }
void jc_loop_fail_at(jc_loop *L, uint32_t pos, uint32_t reason) { L->fail_pos = pos; L->fail_reason = reason; L->fail_on = 1; }
int jc_loop_owns_seam(const jc_loop *L) { return L->owns; }
void jc_loop_continue_cap(jc_loop *L, int on) { L->cont_cap = on; }
void jc_loop_host_wrote(jc_loop *L) { L->host_wrote = 1; }
void jc_loop_tp3(jc_loop *a, jc_loop *b) { a->tp_peer = b; b->tp_peer = a; }
int jc_loop_tp_start(jc_loop *L, uint32_t row_base)
{
  if (!L->tp_peer) return -1;
  L->tp_row_base = row_base; L->tp_started = 1;
  memset(L->ax_in, 0, sizeof L->ax_in);
  L->argx_merges = L->argx_peer_wins = 0;
  return 0;
}
void jc_loop_argx_counts(const jc_loop *L, uint32_t *merges, uint32_t *peer_wins)
{ *merges = L->argx_merges; *peer_wins = L->argx_peer_wins; }

/* the merge (gen_layer_program.tp3_argmax_merge): larger value, a tie to the lower global index */
static int argx_take_peer(int32_t own_val, uint32_t own_idx, int32_t peer_val, uint32_t peer_idx)
{
  return peer_val > own_val || (peer_val == own_val && peer_idx < own_idx);
}

/* 1 when the merged token is in L->g, 0 while held (no TP START yet, or the peer's ARGX for this
 * position not in). Sends this die's ARGX once, when the link is started. */
static int argx_try(jc_loop *L)
{
  int i = (int)(L->pos & 3u);
  if (!L->tp_started) return 0;
  if (!L->ax_posted) {             /* GLOBAL index = local + tpl_row_base (llama_top's ARGX) */
    L->ax_own.gidx += L->tp_row_base;
    L->tp_peer->ax_in[i] = L->ax_own; L->tp_peer->ax_in[i].v = 1; L->ax_posted = 1;
  }
  if (!L->ax_in[i].v || L->ax_in[i].pos != L->pos) return 0;
  L->ax_in[i].v = 0;
  if (L->ax_in[i].exp != L->ax_own.exp) { stop_(L, R_ENGINE_ERR); return 0; }
  L->argx_merges++;
  if (argx_take_peer(L->ax_own.val, L->ax_own.gidx, L->ax_in[i].val, L->ax_in[i].gidx)) {
    L->g = L->ax_in[i].gidx; L->argx_peer_wins++;
  } else
    L->g = L->ax_own.gidx;
  return 1;
}

static void deliver(jc_loop *a, const frame *f)
{
  jc_loop *b = a->peer;
  a->frames_sent++; a->sent_total++; a->sent_all++;
  if (!b) return;
  if (!lnk_ok(a) || !lnk_ok(b)) return;  /* a dead lane: lost, no counter moves (B FRAMES_GOOD 0) */
  if (a->drop_nth && a->sent_total == a->drop_nth) { b->crc_fails++; return; }   /* corrupted */
  if (a->drop_every && a->sent_all % a->drop_every == 0) { b->crc_fails++; return; }
  if (a->swallow_every && a->sent_all % a->swallow_every == 0) { b->link_downs++; b->down = 1; return; }
  if (a->lose_nth && a->frames_sent == a->lose_nth) { a->lose_nth = 0; return; }        /* silent */
  if (f->pos != b->p0 + b->consumed + (uint32_t)b->qn) { b->seqpos_bad++; return; }   /* stale (rx verdict order) */
  if (b->qn >= 2) { b->overruns++; return; }
  b->q[b->qn].pos = f->pos; b->q[b->qn].exp = f->exp;
  memcpy(b->q[b->qn].m, f->m, b->n * sizeof(uint16_t));
  b->qn++; b->frames_good++; b->down = 0;
  if (b->down_every && b->frames_good % b->down_every == 0) { b->link_downs++; b->down = 1; }
}

static int start(jc_loop *L, int cont)
{
  uint32_t st, tp, sp;
  cont = cont && L->cont_cap;      /* tok_loop_regs: CTRL bit 5 is decoded only under CONTINUE */
  if (L->cont_cap) { L->run_count++; L->tag_l = L->tag_w; L->tag_w = 0; }
  L->p0 = cont ? L->c_start_pos : 0;
  L->pos = L->p0; L->n_gen = 0; L->reason = 0; L->out_ack = 0; L->next_v = 0; L->qn = 0;
  L->has_held = 0; L->consumed = 0; L->frames_sent = L->frames_good = L->crc_fails = L->resends = 0;
  L->cleared = 0; L->seqpos_bad = 0; L->overruns = 0; L->last_arg = 0; L->link_downs = 0; L->sent_all = 0;
  L->down = 0; L->lnk_sticky = 0; L->gathers = 0;
  L->credit = 0;                   /* tok_loop_regs.vhd:111 clears LINK_CREDIT on a START that takes */
  /* tok_loop_fsm latches the configuration at START; a write mid-run is not used until the
   * next one (tb_tok_loop_faults F12), so a running die ignores a new client's setup */
  L->plen = L->c_plen; L->max_new = L->c_max_new; L->row_src = L->c_row_src; L->role = L->c_role;
  L->sent_total = 0; L->state = S_RUN;
  if (!L->plen || L->plen > MAXP || !L->max_new || L->role > 2 || L->row_src > 2
      || ((L->row_src == 2) != (L->role == 2)) || (L->row_src == 0 && !L->emb)) { stop_(L, R_BAD_CONFIG); return 0; }
  L->owns = 1;
  if (cont) {                      /* tok_loop_fsm F_TAKE..F_RS4 under CONTINUE: check, never reset */
    if (sr(L, FK33_SEAM_STATUS, &st)) { stop_(L, R_SEAM_ERR); return 0; }
    if (L->host_wrote) { stop_(L, R_CONT_REFUSED); return 0; }   /* HOST_WROTE (F_RS2, first) */
    if (st & 6) { stop_(L, R_CONT_REFUSED); return 0; }          /* ERR or a GO running */
    if (sr(L, FK33_SEAM_TOK_POS, &tp) || sr(L, FK33_SEAM_SEQ_POS, &sp)) { stop_(L, R_SEAM_ERR); return 0; }
    if (tp != (L->p0 & 0xFFFFu) || sp != L->p0) { stop_(L, R_CONT_REFUSED); return 0; }
    if (sr(L, FK33_SEAM_KV_MAXPOS, &L->kvmax)) { stop_(L, R_SEAM_ERR); return 0; }
    return 0;
  }
  if (sw(L, FK33_SEAM_CTRL, 2) || sr(L, FK33_SEAM_STATUS, &st)) { stop_(L, R_SEAM_ERR); return 0; }
  if (st & 4) { stop_(L, R_SEQ_RESET_FAIL); return 0; }
  if (sr(L, FK33_SEAM_TOK_POS, &tp) || sr(L, FK33_SEAM_SEQ_POS, &sp) || tp || sp) { stop_(L, R_SEQ_RESET_FAIL); return 0; }
  L->host_wrote = 0;               /* the loop defined the seam: position 0, no error */
  if (sr(L, FK33_SEAM_KV_MAXPOS, &L->kvmax)) { stop_(L, R_SEAM_ERR); return 0; }
  return 0;
}

/* one position from row-in-hand to token; returns 1 when it blocked */
static int position(jc_loop *L, const uint16_t *row, uint32_t exp)
{
  uint32_t st, v, k;
  sw(L, FK33_SEAM_X_EXP, exp); sw(L, FK33_SEAM_WIN_SEL, 2); sw(L, FK33_SEAM_WIN_ADDR, 0);
  for (k = 0; k < L->n; k++) sw(L, FK33_SEAM_WIN_DATA, row[k]);
  sw(L, FK33_SEAM_SEQ_POS, L->pos); sw(L, FK33_SEAM_N_STEP, 1); sw(L, FK33_SEAM_CTRL, 1);
  do { if (sr(L, FK33_SEAM_STATUS, &st)) { stop_(L, R_SEAM_ERR); return 1; } } while (!(st & 5));
  if (st & 4) { stop_(L, R_ENGINE_ERR); return 1; }
  if (L->role == 1) {
    sw(L, FK33_SEAM_WIN_SEL, 3); sw(L, FK33_SEAM_WIN_ADDR, 0);
    for (k = 0; k < L->n; k++) { sr(L, FK33_SEAM_WIN_DATA, &v); L->held.m[k] = (uint16_t)v; }
    sr(L, FK33_SEAM_XEXP_OUT, &L->held.exp);
    L->held.pos = L->pos; L->has_held = 1;
    deliver(L, &L->held);
  }
  return 0;
}

void jc_loop_tick(jc_loop *L)
{
  int guard;
  for (guard = 0; guard < 4 && L->state == S_RUN; guard++) {
    uint32_t k;
    if (L->wait == W_OUT) { if (L->n_gen - L->out_ack >= OUT_DEPTH) return; L->wait = W_NONE; goto push; }
    if (L->wait == W_TOKEN) { if (!L->next_v) return; L->g = L->next_tok; L->next_v = 0; L->wait = W_NONE; goto push; }
    if (L->wait == W_ARGX) { if (!argx_try(L)) return; L->wait = W_NONE; goto argx_done; }
    if (L->wait == W_CREDIT) { if (L->credit < L->pos - L->p0) return; L->wait = W_NONE; }
    if (L->fail_on && L->pos == L->fail_pos) {
      L->fail_on = 0;
      if (L->fail_reason) { stop_(L, L->fail_reason); return; }
      L->state = S_IDLE; L->owns = 0; L->wait = W_NONE; return;   /* as after a reset or reload */
    }
    if (L->pos >= L->kvmax) { stop_(L, R_MAXPOS); return; }
    /* plan D3. The RTL waits after GO, before reading R_X; waiting before the position
     * delivers the same frames in the same order, which is all the host can observe. */
    if (L->role == 1 && L->credit < L->pos - L->p0) { L->wait = W_CREDIT; return; }
    if (L->row_src == 1) {
      if (!L->row_ready) { L->wait = W_ROW; return; }
      L->row_ready = 0; L->wait = W_NONE;
      if (position(L, L->hrow, L->row_exp)) return;
    } else if (L->row_src == 0) {   /* the gather: embed_gather reads the table at EMB_BASE */
      int32_t ex = 0;
      uint32_t tok = L->pos - L->p0 < L->plen ? L->prompt[L->pos - L->p0] : L->g;
      if (L->emb_base != L->emb_want
          || pl_embed_mv4i(L->emb, (int)tok, (int16_t *)L->hrow, (int)L->n, &ex)) {
        stop_(L, R_GATHER_ERR); return;
      }
      L->gathers++;
      if (position(L, L->hrow, (uint32_t)ex)) return;
    } else {
      if (!L->qn) { L->wait = W_LINK; return; }
      L->wait = W_NONE;
      if (position(L, L->q[0].m, L->q[0].exp)) return;
      { uint16_t *m0 = L->q[0].m; L->q[0] = L->q[1]; L->q[1].m = m0; }
      L->qn--; L->consumed++;
    }
    if (L->pos + 1 - L->p0 < L->plen) { L->pos++; continue; }
    if (L->role == 1) { L->wait = W_TOKEN; return; }
    sr(L, FK33_SEAM_ARGMAX, &L->g);
    if (L->tp_peer) {              /* TP phase 3: the END_TOKEN hold and the ARGX merge */
      uint32_t ex = 0;
      sr(L, FK33_SEAM_LOGIT_EXP, &ex);
      L->ax_own.pos = L->pos; L->ax_own.gidx = L->g; L->ax_own.exp = ex;   /* local until sent */
      L->ax_own.val = fk33_sim_argx_val(L->t); L->ax_posted = 0;
      if (!argx_try(L)) { if (L->state == S_RUN) L->wait = W_ARGX; return; }
    }
argx_done:
    L->last_arg = L->g;            /* tok_loop_fsm F_ARG: last_arg is set before F_PUSH bumps n_gen */
push:
    if (L->n_gen - L->out_ack >= OUT_DEPTH) { L->wait = W_OUT; return; }
    L->out[L->n_gen % OUT_DEPTH] = L->g; L->n_gen++;
    for (k = 0; k < 8; k++) if (L->stop[k] == L->g) { stop_(L, R_STOP_ID); return; }
    if (L->n_gen >= L->max_new) { stop_(L, R_MAX_NEW); return; }
    L->pos++;
  }
}

int jc_loop_rd(jc_loop *L, uint32_t off, uint32_t *v)
{
  uint32_t s;
  switch (off) {
  case 0x000: *v = 0x544C5031u; break;
  case 0x004: *v = L->cont_cap ? 2u : 1u; break;
  case 0x008: *v = (2u << 24) | (1u << 20) | (L->cont_cap ? 1u << 18 : 0u) | (1u << 17)
                   | (L->emb ? 1u << 16 : 0u) | (L->n & 0xFFFF); break;
  case 0x010:
    s = (uint32_t)L->state | (L->reason << 8) | ((uint32_t)L->owns << 16);
    if (L->wait == W_ROW) s |= 1u << 2;
    if (L->wait == W_TOKEN) s |= 1u << 3;
    if (L->crc_fails > L->cleared && L->wait == W_LINK) s |= (1u << 4) | (1u << 5);
    if (L->down) s |= 1u << 4;
    if (L->wait == W_OUT) s |= 1u << 7;
    if (L->cont_cap && L->host_wrote) s |= 1u << 19;
    if (L->wait == W_CREDIT) s |= 1u << 17;
    if (L->wait == W_LINK) s |= 1u << 18;
    *v = s; break;
  case 0x014: *v = L->pos; break;
  case 0x018: case 0x060: *v = L->n_gen; break;
  case 0x01C: *v = L->c_plen; break;
  case 0x020: *v = L->c_max_new; break;
  case 0x024: *v = L->c_row_src; break;
  case 0x028: *v = L->c_role; break;
  case 0x030: *v = L->tmo_link; break;
  case 0x034: *v = L->resend_cap; break;
  case 0x044: *v = L->pos - L->p0 < L->plen ? L->prompt[L->pos - L->p0] : L->g; break;
  case 0x048: *v = L->next_tok; break;
  case 0x064: *v = L->out_ack; break;
  case 0x068: *v = L->out_addr; break;
  case 0x06C: *v = L->out[L->out_addr % OUT_DEPTH]; L->out_addr++; break;
  case 0x070: *v = L->last_arg; break;
  case 0x074: *v = L->credit; break;
  case 0x078: *v = L->consumed; break;
  case 0x07C: *v = L->link_ctrl; break;
  case 0x080:                      /* LS_TX_UP, LS_RX_UP, locks; LS_PAUSED (8) and LS_BAD (9) as STATUS 4, 5 */
    if (L->link_ctrl & 3u) *v = 1u << 2;                                  /* held in reset: GTG only */
    else if (L->lnk_dead) *v = 1u | (1u << 2);                            /* PLL unlocked: TX_UP, GTG */
    else if (L->lnk_slow_left) { L->lnk_slow_left--; *v = 1u | (1u << 2); }   /* not up yet */
    else *v = 1u | (1u << 2) | (1u << 3) | (L->no_rx || !(L->src ? lnk_ok(L->src) : 1) ? 0u : 2u);
    *v |= L->lnk_sticky;
    if (L->crc_fails > L->cleared && L->wait == W_LINK) *v |= (1u << 8) | (1u << 9);
    if (L->down) *v |= (1u << 8) | (1u << 10);                        /* LS_PAUSED, LS_DOWN */
    break;
  case 0x094: *v = L->link_downs; break;
  case 0x0A0: *v = (uint32_t)L->emb_base; break;
  case 0x0A4: *v = (uint32_t)(L->emb_base >> 32) & 1u; break;
  case 0x084: *v = L->frames_sent; break;
  case 0x088: *v = L->frames_good; break;
  case 0x08C: *v = L->crc_fails; break;
  case 0x090: *v = L->seqpos_bad; break;
  case 0x09C: *v = L->overruns; break;
  case 0x098: *v = L->resends; break;
  case 0x0AC: *v = L->kvmax; break;
  case 0x0B0: *v = L->cont_cap ? L->c_start_pos : 0u; break;
  case 0x0B4: *v = L->cont_cap ? L->run_count : 0u; break;
  case 0x0B8: *v = L->cont_cap ? L->tag_l : 0u; break;
  default:
    if (off >= 0x0C0 && off <= 0x0DC) { *v = L->stop[(off - 0x0C0) / 4]; break; }
    *v = 0;
  }
  return 0;
}

int jc_loop_wr(jc_loop *L, uint32_t off, uint32_t v)
{
  switch (off) {
  case 0x00C:
    if ((v & 1) && L->state != S_RUN) start(L, (v >> 5) & 1);
    if ((v & 2) && L->state == S_RUN) stop_(L, R_ABORT);
    if ((v & 4) && L->has_held) {
      if (L->resends >= L->resend_cap) { stop_(L, R_RETRY_EXH); break; }
      L->resends++; L->sent_total = 0; L->drop_nth = 0; deliver(L, &L->held);
      if (L->peer) L->peer->cleared = L->peer->crc_fails;   /* B's pause clears on the good frame */
    }
    if ((v & 8) && L->wait == W_ROW) L->row_ready = 1;
    break;
  case 0x01C: L->c_plen = v; break;
  case 0x020: L->c_max_new = v; break;
  case 0x024: L->c_row_src = v & 3; break;
  case 0x028: L->c_role = v & 3; break;
  case 0x030: L->tmo_link = v; break;
  case 0x034: L->resend_cap = v; break;
  case 0x048: L->next_tok = v; L->next_v = 1; break;
  case 0x04C: L->row_exp = v; break;
  case 0x050: L->row_addr = v; break;
  case 0x054: if (L->row_addr < L->n) L->hrow[L->row_addr] = (uint16_t)v; L->row_addr++; break;
  case 0x058: L->prompt_addr = v; break;
  case 0x05C: if (L->prompt_addr < MAXP) L->prompt[L->prompt_addr] = v; L->prompt_addr++; break;
  case 0x064: L->out_ack = v; break;
  case 0x068: L->out_addr = v; break;
  case 0x074: L->credit = v; break;
  case 0x07C:                      /* LINK_CTRL: bit 0 reset_pb, bit 1 pma_init, bit 2 TX polarity */
    L->link_ctrl = v;
    if (v & 2u) L->lnk_pma = 1;
    if (!(v & 3u) && L->lnk_pma) {
      L->lnk_pma = 0;
      if (!L->lnk_stuck) { L->lnk_dead = 0; L->lnk_slow_left = L->lnk_slow; }
    }
    break;
  case 0x0A0: L->emb_base = (L->emb_base & ~0xFFFFFFFFull) | v; break;
  case 0x0A4: L->emb_base = (L->emb_base & 0xFFFFFFFFull) | ((uint64_t)(v & 1u) << 32); break;
  case 0x0B0: if (L->cont_cap) L->c_start_pos = v; break;
  case 0x0B8: if (L->cont_cap) L->tag_w = v; break;
  default:
    if (off >= 0x0C0 && off <= 0x0DC) L->stop[(off - 0x0C0) / 4] = v;
  }
  return 0;
}

int jc_loop_gather(jc_loop *L, const char *mv4i, uint64_t base)
{
  if (pl_embed_mv4i_open(mv4i, PL_EMBED_RECIPE_WIDE, &L->emb)) return -1;
  if (pl_embed_mv4i_n_embd(L->emb) != (int)L->n) return -1;
  L->emb_want = base;
  return 0;
}

int jc_loop_gather_counts(const jc_loop *L, uint32_t *rows, uint64_t *emb_base, uint64_t *want)
{
  if (!L->emb) return -1;
  *rows = L->gathers; *emb_base = L->emb_base; *want = L->emb_want;
  return 0;
}
