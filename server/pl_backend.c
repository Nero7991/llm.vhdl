/* server/pl_backend.c -- v2 of the host seam.  See pl_backend.h, then
 * fk33_seam.h.  Nothing here has ever run against the card.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <time.h>

#include "pl_backend.h"
#include "fk33_transport.h"
#include "fk33_seam.h"
#include "fk33_manifest.h"
#include "fk33_imglock.h"

/* How long to wait for a GO.  The token budget is 38.27 ms
 * (docs/2026-08-28_token-io-path.md); a prefill chunk of 512 is 512 of those,
 * so 60 s covers the largest legal chunk with two orders of margin and still
 * fails in a human-noticeable time rather than hanging a server thread. */
#define PL_GO_TIMEOUT_MS 60000

struct pl_ctx {
    fk33_transport *t;
    uint32_t base;

    int n_vocab, n_embd, n_layer, max_ctx, max_chunk;
    int version;                 /* 1 or 2, from the card's own register */
    uint64_t a_arena, bst_base;  /* v2: what was written to the seam */
    uint64_t bcb_base;           /* v2: B's constant image base, or 0 */
    uint64_t kv_k_base, kv_v_base; /* v2 + CAP_ENG_KV_BASE: C's KV pair */
    uint32_t kv_maxpos;          /* the card's C_MAXPOS, 0 without the cap */
    uint32_t caps;               /* CAPS_FLAGS, 0 on a v1 card */
    uint64_t x_base, l_base, desc_ptr;
    uint64_t x_stride, l_stride;

    pl_embed_fn embed;
    void       *embed_user;

    int next_pos;

    unsigned last_err;
    uint32_t last_err_info;

    uint64_t to_card, from_card, gos;
    int go_timeout_ms;

    /* A GO issued by pl_go_async and not yet collected by pl_wait: the
     * number of steps it covers, 0 when nothing is outstanding.  Every
     * verb that touches the windows or issues a GO refuses with -7 while
     * this is non-zero, because the card is reading those windows. */
    int pending;
    double t_go0;

    /* One activation staging buffer, reused.  x_stride bytes. */
    unsigned char *xbuf;
    /* One logits staging buffer, l_stride bytes, allocated lazily because a
     * greedy-only server never needs it and it is ~1 MB. */
    unsigned char *lbuf;

    char desc[320];
};

/* ------------------------------------------------------------- synthetic */

int pl_embed_synthetic(void *user, int token_id,
                       int16_t *mant, int n_embd, int32_t *exp)
{
    int i;
    uint32_t h = 2166136261u ^ (uint32_t)token_id;
    (void)user;
    for (i = 0; i < n_embd; i++) {
        h ^= (uint32_t)i; h *= 16777619u;
        mant[i] = (int16_t)((int32_t)(h >> 16) - 32768);
    }
    *exp = -8;
    return 0;
}

/* ------------------------------------------------------------- register IO */

/* A READ THE TRANSPORT COULD NOT CONFIRM IS READ AGAIN (2026-10-09).  On the
 * Jungle Cat, a BMC link drop with a read frame in flight can leave the broker
 * unable to tell whether the frame reached the die; it answers ok:false
 * (WindowUnknown) and the transport returns -EIO (silicon 2026-10-09: two 27B
 * prefills ended "prefill returned -2" on op 3 at 0xe060).  Reading again is
 * safe for every seam register except WIN_DATA: in rtl/fk33_seam.vhd's READ
 * CHANNEL the only state a read changes is r_win_addr (and xr_addr with it),
 * and only on a WIN_DATA read.  So rd() retries any other offset as it is,
 * and WIN_DATA reads go through rd_win_n(), which writes WIN_SEL and WIN_ADDR
 * again (absolute, whatever the lost read did) before each retry.  Only -EIO
 * is retried: a timeout or a broken connection is not a lost answer.  Writes
 * are NEVER retried here: a GO or a window write is not idempotent. */
#define PL_RD_RETRIES 2

static int rd_once(pl_ctx *c, uint32_t off, uint32_t *v)
{ return c->t->reg_read32(c->t->ctx, c->base + off, v); }

static int rd(pl_ctx *c, uint32_t off, uint32_t *v)
{
    int k, rc = rd_once(c, off, v);
    for (k = 1; rc == -EIO && off != FK33_SEAM_WIN_DATA && k <= PL_RD_RETRIES; k++) {
        fprintf(stderr, "[pl_backend] read of seam +0x%02X was not confirmed; "
                "retrying (%d of %d): a read there has no side effect\n",
                off, k, PL_RD_RETRIES);
        rc = rd_once(c, off, v);
    }
    return rc;
}

static int wr(pl_ctx *c, uint32_t off, uint32_t v)
{ return c->t->reg_write32(c->t->ctx, c->base + off, v); }

/* WIN_DATA elements idx..idx+n-1 of window `sel`, the window already
 * seeked to `idx`, as ONE transport bulk read (fk33_reg_read32n: on the JC
 * transport one broker `rdn` with "fix":true, elsewhere n reg_read32 calls).
 *
 * 2026-10-16: this replaces rd_win(), which read one element per call.  On
 * the Jungle Cat each call was a CoE round trip (~10 ms), and a 23-position
 * 27B prefill spent 1235 s of 1255 s in "hop read R_X" (silicon 2026-10-09/10).
 *
 * The retry rule of 2026-10-09 is unchanged in kind: a bulk read that was not
 * confirmed (-EIO) may have advanced WIN_ADDR by any amount from 0 to n (the
 * broker's done_items counts only frames it PROVED done, and their values
 * are not in the reply), so before every retry WIN_SEL and WIN_ADDR are
 * written again, ABSOLUTE, back to `idx`, and the WHOLE range is read again.
 * XOUT is a plain register-file read (region_mem's host port), so reading an
 * element twice changes nothing on the card.  Writes are never retried: a
 * failed re-seek ends the call. */
static int rd_win_n(pl_ctx *c, uint32_t sel, uint32_t idx, uint32_t *v, uint32_t n)
{
    int k, rc = fk33_reg_read32n(c->t, c->base + FK33_SEAM_WIN_DATA, v, n);
    for (k = 1; rc == -EIO && k <= PL_RD_RETRIES; k++) {
        fprintf(stderr, "[pl_backend] read of window %u elements %u..%u was not "
                "confirmed; re-seeking WIN_ADDR to %u and retrying (%d of %d)\n",
                sel, idx, idx + n - 1, idx, k, PL_RD_RETRIES);
        if (wr(c, FK33_SEAM_WIN_SEL, sel) || wr(c, FK33_SEAM_WIN_ADDR, idx))
            return rc;
        rc = fk33_reg_read32n(c->t, c->base + FK33_SEAM_WIN_DATA, v, n);
    }
    return rc;
}

static int wr64(pl_ctx *c, uint32_t lo, uint32_t hi, uint64_t v)
{
    int rc = wr(c, lo, (uint32_t)(v & 0xFFFFFFFFu));
    if (rc) return rc;
    return wr(c, hi, (uint32_t)(v >> 32));
}

static double pl_now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

/* Where the host's time goes, per process.  Read with pl_host_timing(). */
static double g_t_push = 0, g_t_wait = 0, g_t_go = 0;
static unsigned long g_polls = 0;
void pl_host_timing(double *push_s, double *wait_s, double *go_s, unsigned long *polls)
{
    if (push_s) *push_s = g_t_push;
    if (wait_s) *wait_s = g_t_wait;
    if (go_s)   *go_s   = g_t_go;
    if (polls)  *polls  = g_polls;
}

/* THE ONLY CORRECT WAIT.  `done` is latched and is NEVER set on an error, so a
 * done-only poller hangs forever -- the descriptor-format document states this
 * for subsystem A and the simulated card reproduces it under
 * fault_never_done.  Poll (done | err). */
static int seam_wait(pl_ctx *c, uint32_t *status_out)
{
    uint32_t st = 0;
    double t0 = pl_now_s();

    for (;;) {
        if (rd(c, FK33_SEAM_STATUS, &st)) return -2;
        g_polls++;
        if (st & (FK33_ST_DONE | FK33_ST_ERR)) { g_t_wait += pl_now_s() - t0; break; }
        /* A token is ~0.8 s on this card and a STATUS pread is ~1.7 us, so
         * a bare spin is ~600k polls per token and a whole core in the
         * kernel.  MEASURED 2026-09-20: 37.8 M polls over 76 GOs, 63 s of
         * sys time, zero effect on wall time (wall = the card's cycles).
         * 50 us between polls bounds the wasted CPU at ~6% of a core and
         * adds at most 50 us to a token. */
        { struct timespec ts = {0, 50000}; nanosleep(&ts, NULL); }
        if ((pl_now_s() - t0) * 1000.0 > (double)c->go_timeout_ms) {
            if (status_out) *status_out = st;
            fprintf(stderr,
                "[pl_backend] TIMEOUT after %d ms with STATUS=0x%08X.\n"
                "  Neither done nor err is set.  If busy is high the card is\n"
                "  still working; if it is not, the GO was never taken.\n",
                c->go_timeout_ms, st);
            return -4;
        }
    }
    if (st & FK33_ST_ERR) {
        uint32_t info = 0;
        /* AN ERROR CAN BE REPORTED WHILE THE CARD IS STILL BUSY.  A D
         * watchdog raises `err` and then drains the in-flight unit for up
         * to another WDOG_LIMIT cycles before `tok_done`; the seam publishes
         * the error at once (so a host sees it) and stays BUSY until the
         * drain ends, and it refuses a GO while busy.  So after an error,
         * wait for busy to drop before returning, or the next GO is refused
         * with SEQ for a reason that has nothing to do with the sequence.
         * MEASURED on silicon 2026-09-18 (STATUS 0x606 on the first poll
         * after the WDOG in sim:tb_fk33_seam_wdog: err AND busy). */
        while (st & FK33_ST_BUSY) {
            if (rd(c, FK33_SEAM_STATUS, &st)) return -2;
            if ((pl_now_s() - t0) * 1000.0 > (double)c->go_timeout_ms) {
                fprintf(stderr,
                    "[pl_backend] TIMEOUT after %d ms: err reported, but busy "
                    "never dropped (STATUS=0x%08X).  The unit D is draining "
                    "did not finish.\n", c->go_timeout_ms, st);
                break;
            }
        }
        if (status_out) *status_out = st;
        c->last_err = FK33_ST_ERRCODE(st);
        rd(c, FK33_SEAM_ERR_INFO, &info);
        c->last_err_info = info;
        return -3;
    }
    if (status_out) *status_out = st;
    if (!(st & FK33_ST_DONE)) return -4;
    c->last_err = FK33_SEAM_ERR_NONE;
    c->last_err_info = 0;
    return 0;
}

/* --------------------------------------------------------------- lifecycle */

/* --------------------------------------------------- where the blocks go
 *
 * The three bases used to be typed in: 0x00E0000000 / 0x00E1000000 /
 * 0x00E2000000.  0xE0000000 is 3.5 GiB and the weight image ends at
 * 0x12F203000 (shipped) or 0x10C006000 (post-drop), so all three were INSIDE
 * the weights in both sets.  The comment that stood here said they were "below
 * the stack line at 0x1_0000_0000", which was true and was not the binding
 * constraint.
 *
 * What replaces them is a derivation, not a bigger number.  Top-down from the
 * top of HBM: desc (one 4 KB page), then the logits block, then the activation
 * block for max_chunk steps, each 4 KB-aligned.  Every term comes from the
 * shape the card itself reported in CAPS, so the addresses move when the model
 * moves; and when a manifest says where the card's own bytes end, the result is
 * checked against it and an overlap is REFUSED.
 *
 * Why top-down.  The image grows from 0 and the KV cache grows from `kv_base`;
 * coming down from the top makes the host's blocks the first thing either
 * growth meets, and that meeting is a refusal at open time rather than a
 * silently overwritten weight. */

static uint64_t align_down(uint64_t v, uint64_t a) { return v / a * a; }

/* GEOMETRY ONLY: is every region that IS declared aligned, in range, in one
 * stack, and disjoint from its neighbours and from the card's own bytes?
 *
 * This is deliberately NOT the public gate.  `pl_derive_bases()` produces the
 * three host blocks and has not placed a descriptor arena yet -- that is the
 * manifest's job, one call later -- so it needs a predicate that does not
 * demand an arena.  Every arithmetic rule lives here exactly once; the public
 * `pl_check_bases()` below is this plus the completeness requirement. */
static int check_geometry(const pl_hbm_bases *b)
{
    uint64_t top;
    if (!b) return FK33_SEAM_ERR_POS;
    top = b->hbm_top ? b->hbm_top : FK33_HBM_TOP;

    if ((b->x_base % FK33_BLOCK_ALIGN) || (b->l_base % FK33_BLOCK_ALIGN))
        return FK33_SEAM_ERR_ALIGN;
    if (b->desc_ptr % 512ull) return FK33_SEAM_ERR_ALIGN;

    if (b->x_base + b->x_span > top ||
        b->l_base + b->l_span > top ||
        b->desc_ptr + b->desc_span > top)
        return FK33_SEAM_ERR_POS;

    /* The stack rule, applied to all THREE blocks.  fk33_seam_check_blocks
     * covers x and l; the descriptor is read by an engine port too. */
    {
        int e = fk33_seam_check_blocks(b->x_base, b->x_span,
                                       b->l_base, b->l_span);
        if (e) return e;
    }
    if (b->desc_ptr < FK33_HBM_STACK_LINE &&
        b->desc_ptr + b->desc_span > FK33_HBM_STACK_LINE)
        return FK33_SEAM_ERR_STACK;

    /* The descriptor against the other two.  fk33_seam_check_blocks knows
     * nothing about it, and a D program landing under the logits row is a wrong
     * answer rather than a fault. */
    if (b->desc_ptr < b->x_base + b->x_span && b->x_base < b->desc_ptr + b->desc_span)
        return FK33_SEAM_ERR_POS;
    if (b->desc_ptr < b->l_base + b->l_span && b->l_base < b->desc_ptr + b->desc_span)
        return FK33_SEAM_ERR_POS;

    /* THE FOURTH REGION.  `tools/gen_layer_program.py` places subsystem A's
     * descriptor arena, top-down from the same end of the device, and until
     * 2026-08-29 this function had no concept of it.  MEASURED at the 9B
     * shape: 153,664 B of the logits row and 3,584 B of the D program page,
     * under the arena.  A span of zero means the caller declared no arena,
     * and pl_open says so out loud rather than leaving the silence to read as
     * "checked".  It is checked here on exactly the same terms as the other
     * three, because there is no version of this where one region gets a
     * weaker rule than its neighbours. */
    if (b->arena_span) {
        if (b->arena_base % 4096ull) return FK33_SEAM_ERR_ALIGN;
        if (b->arena_base + b->arena_span > top) return FK33_SEAM_ERR_POS;
        if (b->arena_base < FK33_HBM_STACK_LINE &&
            b->arena_base + b->arena_span > FK33_HBM_STACK_LINE)
            return FK33_SEAM_ERR_STACK;
        if (b->arena_base < b->x_base + b->x_span &&
            b->x_base < b->arena_base + b->arena_span)
            return FK33_SEAM_ERR_POS;
        if (b->arena_base < b->l_base + b->l_span &&
            b->l_base < b->arena_base + b->arena_span)
            return FK33_SEAM_ERR_POS;
        if (b->arena_base < b->desc_ptr + b->desc_span &&
            b->desc_ptr < b->arena_base + b->arena_span)
            return FK33_SEAM_ERR_POS;
    }

    /* THE CHECK THIS WHOLE FILE EXISTS FOR.  Anything below `reserved_end`
     * belongs to the card: the weight image, the GDN state, the KV cache. */
    if (b->reserved_end) {
        if (b->x_base    < b->reserved_end) return FK33_SEAM_ERR_POS;
        if (b->l_base    < b->reserved_end) return FK33_SEAM_ERR_POS;
        if (b->desc_ptr  < b->reserved_end) return FK33_SEAM_ERR_POS;
        if (b->arena_span && b->arena_base < b->reserved_end)
            return FK33_SEAM_ERR_POS;
    }
    return 0;
}

/* THE PUBLIC GATE: geometry, PLUS the layout must be complete.
 *
 * `arena_span == 0` used to PASS here, protected by a warning printed at
 * pl_open time.  TRACK ADDRARENA recorded that as the live hazard and could
 * not close it, because making a declared arena mandatory would have broken
 * every caller of a function whose owning decision was still open.
 *
 * The decision is made: the manifest's `hbm` region block is the authority,
 * `server/fk33_manifest.c` REQUIRES `hbm.desc_arena_base` /
 * `hbm.desc_arena_bytes`, and `tools/pack_model_fk33.py` writes them.  So
 * there is no longer a legitimate state in which a layout that is about to be
 * used has no arena: an undeclared arena means the descriptors are somewhere
 * nobody checked, which is exactly the 153,664 B of logits row this whole
 * mechanism exists to stop being overwritten.  A warning that reads as
 * "checked" is how that defect survived; this is a refusal. */
/* ------------------------------------------------------------------ loader
 * tools/gen_layer_program.py writes one unsigned hex integer per line with no
 * prefix.  A .dtbl line is a 64-bit word; the WIN_DESC window takes 32-bit
 * halves low half first, so `halves` splits each line into two.  A .rel line
 * is one 32-bit entry.
 *
 * Deliberately strict: a line that is not hex, or a 64-bit line in a file read
 * as 32-bit, is a REFUSAL.  A program silently truncated at the first bad line
 * is a card running a different program, which is the failure this whole seam
 * version exists to make impossible to reach by accident. */
int pl_load_hex_words(const char *path, int fmt, uint32_t **out)
{
    FILE *f;
    uint32_t *v = NULL;
    int n = 0, cap = 0, line = 0;
    char buf[256];

    if (!path || !out) return -1;
    *out = NULL;
    f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "pl_load_hex_words: cannot open %s\n", path);
        return -1;
    }
    while (fgets(buf, sizeof buf, f)) {
        unsigned long long w = 0;
        char *p = buf, *end = NULL;
        line++;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '\n' || *p == '\r' || *p == '\0' || *p == '#') continue;
        errno = 0;
        if (fmt == PL_FMT_BIN) {
            /* A digit string, MSB first, and ONLY 0/1 -- strtoull base 2 would
             * stop at the first other character and return a short value
             * rather than complain, which is the silent truncation this
             * loader exists to refuse. */
            char *q = p;
            int nb = 0;
            while (*q == '0' || *q == '1') { w = (w << 1) | (unsigned)(*q - '0');
                                             q++; nb++; }
            if (nb == 0 || nb > 32) {
                fprintf(stderr, "pl_load_hex_words: %s:%d is %d binary digits, "
                                "expected 1..32\n", path, line, nb);
                free(v); fclose(f); return -1;
            }
            end = q;
        } else {
            w = strtoull(p, &end, 16);
            if (end == p || errno) {
                fprintf(stderr, "pl_load_hex_words: %s:%d is not a hex word\n",
                        path, line);
                free(v); fclose(f); return -1;
            }
        }
        while (*end == ' ' || *end == '\t' || *end == '\r') end++;
        if (*end != '\n' && *end != '\0') {
            fprintf(stderr, "pl_load_hex_words: %s:%d has trailing junk\n",
                    path, line);
            free(v); fclose(f); return -1;
        }
        if (fmt != PL_FMT_HEX64 && (w >> 32)) {
            fprintf(stderr, "pl_load_hex_words: %s:%d does not fit 32 bits.  "
                            "Is this a .dtbl being read as 32-bit entries, or "
                            "a .rel being read as hex?\n", path, line);
            free(v); fclose(f); return -1;
        }
        if (n + 2 > cap) {
            int nc = cap ? cap * 2 : 1024;
            uint32_t *nv = (uint32_t *)realloc(v, (size_t)nc * sizeof *nv);
            if (!nv) { free(v); fclose(f); return -1; }
            v = nv; cap = nc;
        }
        v[n++] = (uint32_t)(w & 0xFFFFFFFFu);
        if (fmt == PL_FMT_HEX64) v[n++] = (uint32_t)(w >> 32);
    }
    fclose(f);
    if (n == 0) {
        fprintf(stderr, "pl_load_hex_words: %s holds no words\n", path);
        free(v); return -1;
    }
    *out = v;
    return n;
}

int pl_check_bases(const pl_hbm_bases *b)
{
    int e = check_geometry(b);
    if (e) return e;
    if (!b->arena_span) return FK33_SEAM_ERR_POS;
    return 0;
}

int pl_place_desc_arena(pl_hbm_bases *b, uint64_t arena_bytes)
{
    uint64_t need;
    if (!b) return FK33_SEAM_ERR_POS;
    /* Zero used to mean "clear the arena", and clearing it is precisely the
     * state that is no longer legal.  Refuse rather than produce one. */
    if (!arena_bytes) return FK33_SEAM_ERR_POS;
    need = (arena_bytes + 4095ull) / 4096ull * 4096ull;
    if (b->x_base < need) return FK33_SEAM_ERR_POS;
    b->arena_base = align_down(b->x_base - need, 4096ull);
    b->arena_span = need;
    return pl_check_bases(b);
}

int pl_derive_bases(int n_embd, int n_vocab, int max_chunk,
                    uint64_t hbm_top, uint64_t reserved_end,
                    uint64_t kv_bytes_per_token, pl_hbm_bases *out)
{
    uint64_t cur;
    if (!out || n_embd <= 0 || n_vocab <= 0 || max_chunk <= 0)
        return FK33_SEAM_ERR_POS;
    memset(out, 0, sizeof *out);
    out->hbm_top = hbm_top ? hbm_top : FK33_HBM_TOP;
    out->reserved_end = reserved_end;

    out->x_span    = fk33_x_stride(n_embd) * (uint64_t)max_chunk;
    out->l_span    = fk33_l_stride(n_vocab);
    out->desc_span = 4096ull;     /* the D program is <= DESC_MAXB*AXI_DW/8 =
                                   * 512 B; a page keeps the whole run aligned */

    cur = align_down(out->hbm_top, 4096ull);
    if (cur < out->desc_span) return FK33_SEAM_ERR_POS;
    out->desc_ptr = align_down(cur - out->desc_span, 4096ull);
    if (out->desc_ptr < out->l_span) return FK33_SEAM_ERR_POS;
    out->l_base = align_down(out->desc_ptr - out->l_span, 4096ull);
    if (out->l_base < out->x_span) return FK33_SEAM_ERR_POS;
    out->x_base = align_down(out->l_base - out->x_span, 4096ull);

    if (kv_bytes_per_token && out->hbm_top > out->x_base)
        out->kv_tokens_cost = (out->hbm_top - out->x_base) / kv_bytes_per_token;

    /* GEOMETRY ONLY.  This function places the three HOST blocks; the fourth
     * region comes from the manifest, one call later.  Returning the full
     * pl_check_bases() here would make deriving the host blocks impossible
     * without first knowing the arena, which is backwards: the arena is placed
     * BELOW x_base and therefore after it. */
    return check_geometry(out);
}

void pl_open_opts_default(pl_open_opts *o)
{
    memset(o, 0, sizeof *o);
    o->transport = PL_TRANSPORT_SIM;
    o->seam_base = FK33_SEAM_BASE;
    /* ZERO MEANS DERIVE.  See pl_derive_bases above and the note in
     * pl_backend.h about the three constants this replaces. */
    o->x_base   = 0;
    o->l_base   = 0;
    o->desc_ptr = 0;
    o->embed    = pl_embed_synthetic;
    o->max_chunk = 0;
}

int pl_open(const pl_open_opts *o, pl_ctx **out)
{
    pl_open_opts def;
    pl_ctx *c;
    uint32_t v = 0;
    int rc;

    if (!out) return -1;
    if (!o) { pl_open_opts_default(&def); o = &def; }
    if (!o->embed) {
        fprintf(stderr, "pl_open: opts.embed is NULL.  Pass pl_embed_synthetic\n"
                        "  explicitly if you meant the synthetic one; it is not\n"
                        "  a default, because a silently synthetic embedding is\n"
                        "  a confident wrong answer.\n");
        return -1;
    }

    c = (pl_ctx *)calloc(1, sizeof *c);
    if (!c) return -1;
    c->base = o->seam_base ? o->seam_base : FK33_SEAM_BASE;
    c->embed = o->embed;
    c->embed_user = o->embed_user;
    c->x_base = o->x_base; c->l_base = o->l_base; c->desc_ptr = o->desc_ptr;

    switch (o->transport) {
    case PL_TRANSPORT_SIM:
        c->t = fk33_transport_open_sim(o->sim_opts);
        break;
    case PL_TRANSPORT_FILE:
        c->t = fk33_transport_open_filedir(o->file_dir ? o->file_dir : "fk33_file_backend");
        break;
    case PL_TRANSPORT_CHARDEV:
        c->t = fk33_transport_open_chardev(
                   o->dev_user ? o->dev_user : "/dev/xdma0_user",
                   o->dev_h2c  ? o->dev_h2c  : "/dev/xdma0_h2c_0",
                   o->dev_c2h  ? o->dev_c2h  : "/dev/xdma0_c2h_0",
                   o->allow_hardware);
        break;
    case PL_TRANSPORT_JC:
        c->t = fk33_transport_open_jc(o->jc_sock, o->jc_die,
                                      c->base + FK33_SEAM_WIN_DATA);
        break;
    default:
        c->t = NULL;
    }
    if (!c->t) { free(c); return -2; }

    /* Identity first.  The bring-up procedure's argument applies unchanged:
     * 0xFFFFFFFF means the BAR is mapped with nothing answering and
     * 0x00000000 means the fabric is in reset, so both plausible wrong
     * answers are distinguishable from a correct one. */
    rc = rd(c, FK33_SEAM_ID, &v);
    if (rc) { pl_close(c); return -2; }
    if (v != FK33_SEAM_ID_MAGIC) {
        fprintf(stderr,
            "pl_open: seam ID at BAR+0x%X reads 0x%08X, expected 0x%08X.\n"
            "  0xFFFFFFFF = BAR mapped, nothing answering at this offset.\n"
            "  0x00000000 = the fabric is held in reset.\n"
            "  Anything else = a different bitstream, or the wrong seam_base.\n"
            "  NOTE the seam base is PROPOSED, not decided: hw/fk33/gen_pcieep.py\n"
            "  owns every BAR offset and no bitstream implements this block yet.\n",
            c->base + FK33_SEAM_ID, v, FK33_SEAM_ID_MAGIC);
        pl_close(c); return -3;
    }
    rd(c, FK33_SEAM_VERSION, &v);
    if (v != FK33_SEAM_VERSION_1 && v != FK33_SEAM_VERSION_2) {
        fprintf(stderr, "pl_open: seam contract version %u, this host speaks "
                        "%u and %u\n", v, FK33_SEAM_VERSION_1,
                        FK33_SEAM_VERSION_2);
        pl_close(c); return -3;
    }
    c->version = (int)v;
    rd(c, FK33_SEAM_CAPS_FLAGS, &v); c->caps = v;

    rd(c, FK33_SEAM_CAPS_VOCAB, &v); c->n_vocab = (int)v;
    rd(c, FK33_SEAM_CAPS_EMBD,  &v); c->n_embd = (int)(v & 0xFFFFu);
                                     c->n_layer = (int)(v >> 16);
    rd(c, FK33_SEAM_CAPS_CTX,   &v); c->max_ctx = (int)v;
    if (c->n_vocab <= 0 || c->n_embd <= 0 || c->max_ctx <= 0) {
        fprintf(stderr, "pl_open: implausible CAPS vocab=%d embd=%d ctx=%d\n",
                c->n_vocab, c->n_embd, c->max_ctx);
        pl_close(c); return -3;
    }
    c->max_chunk = o->max_chunk > 0 ? o->max_chunk : 512;
    if (c->version >= 2) {
        /* ONE POSITION PER GO.  `rtl/fk33_seam.vhd:746` refuses any other
         * N_STEP, with a comment on the line saying so.  There is no chunked
         * prefill on a v2 card and a caller's max_chunk cannot change that,
         * so it is OVERRIDDEN rather than validated: a host that thinks it
         * batches would otherwise discover it one EC_NSTEP at a time. */
        if (o->max_chunk > 1)
            fprintf(stderr, "[pl_backend] NOTE max_chunk %d -> 1: a v2 card "
                            "takes one position per GO\n", o->max_chunk);
        c->max_chunk = 1;
    }
    c->go_timeout_ms = o->go_timeout_ms > 0 ? o->go_timeout_ms : PL_GO_TIMEOUT_MS;

    c->x_stride = fk33_x_stride(c->n_embd);
    c->l_stride = fk33_l_stride(c->n_vocab);

    /* ------------------------------------------------- THE IMAGE INTERLOCK
     *
     * BEFORE ANY BASE IS PROGRAMMED AND BEFORE ANY GO.  MEASURED 2026-09-20:
     * this host was handed the FLAT manifest while the card held the
     * lane-striped image.  Both declare `desc_arena_base = 0x1ffadd000`, so
     * the flat descriptor table overwrote the striped one; and the block
     * below programmed the FLAT `kv_base = 0x10d93e000` into FK33_SEAM_KVK,
     * so subsystem C wrote 24 positions of KV records into the WEIGHT image.
     * Intersecting the flat KV slot grid at the card's C_MAXPOS = 65536
     * against the striped pieces predicts the 35 destroyed objects exactly:
     * 0 missed, 0 extra.
     *
     * Every check in this file was already correct and every one of them
     * passed, because they check the manifest against ITSELF and against the
     * card's CAPS.  Nothing checked the manifest against the IMAGE, because
     * until that morning nothing could: the card recorded no identity.  Now
     * `fk33_load_weights.py load` writes one into the descriptor arena's
     * reserved tail, and this reads it back.
     *
     * WHY HERE AND NOT LATER.  The refusal has to land before the first
     * register write of the base block, because a programmed KVK is enough on
     * its own -- one GO afterwards writes C's records at the wrong address.
     * There is no safe point after this one. */
    {
        fk33_manifest mi;
        fk33_imglock_rec ir;
        unsigned char rbuf[FK33_IMGLOCK_BYTES];
        char why[1536];
        int require = o->require_image_lock
                      || o->transport == PL_TRANSPORT_CHARDEV;
        int prc, n;
        uint64_t addr;

        if (!o->manifest_path) {
            if (require) {
                fprintf(stderr,
                    "pl_open: REFUSING -- no manifest was given, so there is\n"
                    "  nothing to check the resident image against.  On a real\n"
                    "  card subsystem C's KV base is a register this host\n"
                    "  programs, and programming it from the wrong image writes\n"
                    "  KV records over the weights (MEASURED 2026-09-20, 35\n"
                    "  objects).  Pass opts.manifest_path.\n");
                pl_close(c); return -1;
            }
        } else if (fk33_manifest_read(o->manifest_path, &mi)) {
            /* fk33_manifest_read already said why on stderr. */
            pl_close(c); return -1;
        } else if (!(addr = fk33_imglock_addr(&mi))) {
            fprintf(stderr,
                "pl_open: %s reserves %llu B of descriptor arena, too little to\n"
                "  hold the %u-byte image record, so nothing can say which image\n"
                "  is resident.%s\n", o->manifest_path,
                (unsigned long long)mi.desc_arena_bytes, FK33_IMGLOCK_BYTES,
                require ? "  REFUSING." : "");
            if (require) { pl_close(c); return -1; }
        } else if (c->t->mem_read(c->t->ctx, addr, rbuf, sizeof rbuf)) {
            fprintf(stderr, "pl_open: could not read the image record at "
                            "0x%llX\n", (unsigned long long)addr);
            pl_close(c); return -2;
        } else if ((prc = fk33_imglock_parse(rbuf, sizeof rbuf, &ir)) != 0) {
            fprintf(stderr,
                "[pl_backend] %s NO IMAGE RECORD at 0x%llX: %s.\n"
                "  Nothing on this card says which packed image is resident, so\n"
                "  %s does not mean anything yet.\n"
                "  Load the image with\n"
                "    python3 hw/fk33/host/fk33_load_weights.py load %s --verify\n"
                "  which writes the record as its last step.\n",
                require ? "REFUSING --" : "NOTE:",
                (unsigned long long)addr, fk33_imglock_why(prc),
                o->manifest_path, o->manifest_path);
            if (prc == -5) {
                char rwhy[256];
                fk33_imglock_check(rbuf, sizeof rbuf, rwhy, sizeof rwhy);
                fprintf(stderr, "  %s\n", rwhy);
            }
            if (require) { pl_close(c); return -1; }
        } else if ((n = fk33_imglock_compare(&ir, &mi, why, sizeof why)) > 0) {
            fprintf(stderr,
                "pl_open: REFUSING -- THE CARD IS NOT HOLDING THIS IMAGE.\n"
                "  resident : %s\n"
                "  requested: %s\n"
                "%s"
                "  %d field(s) disagree.  Driving this manifest would not merely\n"
                "  give a wrong answer: subsystem C's KV base is a register this\n"
                "  host programs, and one GO with the wrong one writes KV records\n"
                "  into the weight image (MEASURED 2026-09-20, 35 objects, 0\n"
                "  missed and 0 extra against the predicted slot grid).\n"
                "  Either load this image, or drive the resident manifest.\n"
                "  Nothing has been programmed and no GO has been issued.\n",
                ir.manifest_path[0] ? ir.manifest_path : "(the record carries no path)",
                o->manifest_path, why, n);
            pl_close(c); return -1;
        } else {
            fprintf(stderr,
                "[pl_backend] image lock OK: the card holds the image %s\n"
                "  describes (record at 0x%llX, %u of %u objects)\n",
                o->manifest_path, (unsigned long long)addr,
                (unsigned)ir.objs_loaded, (unsigned)ir.objs_total);
        }
    }

    /* ---------------------------------------------------------------- bases
     *
     * Derive whatever the caller left at zero, then check ALL THREE, including
     * against the loaded image's extent when we know it.  This is the check
     * that would have caught the shipped defect: x_base/l_base/desc_ptr at
     * 0x00E0000000..0x00E2000000 are 3.5 GiB, inside a weight image that ends
     * at 0x12F203000 (shipped set) or 0x10C006000 (post-drop set). */
    if (c->version >= 2) {
        /* ------------------------------------------------------ THE v2 SETUP
         * NO HOST BLOCKS EXIST.  `server/fk33_seam.h` marks
         * X_BASE/L_BASE/DESC_PTR "v3, must be 0 in v2" and
         * `rtl/fk33_seam.vhd:752-754` returns EC_RSVD for a non-zero one, so
         * the whole derivation below is not merely unnecessary here, it is
         * forbidden.  What replaces it is the program, written into the
         * windows ONCE.
         *
         * The caller supplies it because this file does not know the model:
         * `tools/gen_layer_program.py --token` emits the descriptor table and
         * the release mask, and pl_load_hex_words() reads its format.  The
         * same argument as the embedding provider -- an interface, not an
         * implementation. */
        int i;
        if (!o->desc_prog || o->desc_words <= 0 || !o->rel_tbl
            || o->rel_words <= 0 || o->tbl_len <= 0) {
            fprintf(stderr,
                "pl_open: this card reports seam version 2, which has NO HBM\n"
                "  master and therefore fetches nothing for itself.  It needs\n"
                "  subsystem D's program handed to it through the windows, and\n"
                "  opts.desc_prog / desc_words / rel_tbl / rel_words / tbl_len\n"
                "  were not all given.\n"
                "  Emit them with:\n"
                "    python3 tools/gen_layer_program.py --token --shape 9b \\\n"
                "        --manifest <m.json> --x-exp 0 \\\n"
                "        --d-table token.dtbl --rel-file token.rel\n"
                "  and load them with pl_load_hex_words(path, PL_FMT_HEX64, &p) for\n"
                "  the .dtbl and PL_FMT_BIN for the .rel.\n");
            pl_close(c); return -1;
        }
        /* The card's own bounds, checked HERE so the failure names the
         * program rather than arriving as EC_NSTEP on the first GO.  Both
         * come from rtl/fk33_seam.vhd:748-750 and the window generics at
         * :204-206; they are repeated rather than read because this host
         * cannot see the bitstream's generics. */
        if (o->tbl_len > o->rel_words) {
            fprintf(stderr, "pl_open: tbl_len %d descriptors but only %d "
                            "release-mask entries\n", o->tbl_len, o->rel_words);
            pl_close(c); return -1;
        }
        if (o->tbl_len * 16 > o->desc_words) {
            /* 8 sixty-four-bit words per descriptor = 16 32-bit halves. */
            fprintf(stderr, "pl_open: tbl_len %d descriptors needs %d 32-bit "
                            "halves of program, got %d\n",
                            o->tbl_len, o->tbl_len * 16, o->desc_words);
            pl_close(c); return -1;
        }
        c->x_base = c->l_base = c->desc_ptr = 0;
        if (wr64(c, FK33_SEAM_X_BASE_LO, FK33_SEAM_X_BASE_HI, 0)
            || wr64(c, FK33_SEAM_L_BASE_LO, FK33_SEAM_L_BASE_HI, 0)
            || wr64(c, FK33_SEAM_DESC_PTR_LO, FK33_SEAM_DESC_PTR_HI, 0)) {
            pl_close(c); return -2;
        }
        /* THE TWO BASES THE CARD CANNOT KNOW BY ITSELF.  From the manifest
         * and nothing else: the same hbm.desc_arena_base that
         * fk33_load_weights.py places the descriptors at, and the same
         * hbm.gdn_state_base that hbm_map.py sized.  A caller without a
         * manifest may state them in opts; a caller with neither is refused
         * here rather than at the first GO, and the card refuses too. */
        {
            fk33_manifest mv;
            uint64_t arena = o->desc_arena_base, bst = o->gdn_state_base;
            uint64_t bcb = o->gdn_const_base;
            if (o->manifest_path && !fk33_manifest_read(o->manifest_path, &mv)) {
                if (!arena) arena = mv.desc_arena_base;
                if (!bst)   bst   = mv.gdn_state_base;
                if (!bcb)   bcb   = mv.gdn_const_base;
            }
            if (!arena || !bst) {
                fprintf(stderr,
                    "pl_open: a v2 card needs subsystem A's descriptor arena base\n"
                    "  and subsystem B's recurrent-state base, and neither the\n"
                    "  manifest nor opts supplied %s.  Zero is HBM address 0 --\n"
                    "  the first weight tensor -- and the card refuses a GO with\n"
                    "  either unset, so this is refused here instead.\n",
                    !arena && !bst ? "either" : (!arena ? "the arena" : "the GDN base"));
                pl_close(c); return -1;
            }
            if (arena >> 40) {
                fprintf(stderr, "pl_open: desc_arena_base 0x%llX does not fit the "
                                "card's 40-bit port\n", (unsigned long long)arena);
                pl_close(c); return -1;
            }
            if (bst >> 33) {
                fprintf(stderr, "pl_open: gdn_state_base 0x%llX does not fit the "
                                "card's 33-bit port\n", (unsigned long long)bst);
                pl_close(c); return -1;
            }
            if (wr(c, FK33_SEAM_ARENA_LO, (uint32_t)arena)
                || wr(c, FK33_SEAM_ARENA_HI, (uint32_t)(arena >> 32))
                || wr(c, FK33_SEAM_BST_LO, (uint32_t)bst)
                || wr(c, FK33_SEAM_BST_HI, (uint32_t)(bst >> 32))) {
                pl_close(c); return -2;
            }
            c->a_arena = arena; c->bst_base = bst;
            /* THE THIRD BASE: subsystem B's learned-constant image
             * (docs/2026-09-18_b-constants-path.md), hbm.gdn_const_base,
             * placed by tools/hbm_map.py below the descriptor arena and
             * written by tools/pack_gdn_consts.py.  Same 33-bit port as the
             * state base.  It is OPTIONAL in the manifest (sets packed
             * before the image existed), so 0 is written rather than
             * refused -- and said out loud, because a B_CONST_HBM card
             * handed 0 fetches its conv weights from the first weight
             * tensor and computes garbage with no fault. */
            if (bcb >> 33) {
                fprintf(stderr, "pl_open: gdn_const_base 0x%llX does not fit the "
                                "card's 33-bit port\n", (unsigned long long)bcb);
                pl_close(c); return -1;
            }
            if (wr(c, FK33_SEAM_BCB_LO, (uint32_t)bcb)
                || wr(c, FK33_SEAM_BCB_HI, (uint32_t)(bcb >> 32))) {
                pl_close(c); return -2;
            }
            c->bcb_base = bcb;
            if (!bcb)
                fprintf(stderr,
                    "[pl_backend] WARNING: NO GDN CONSTANT IMAGE BASE.  Neither the\n"
                    "  manifest (hbm.gdn_const_base) nor opts supplied one, so\n"
                    "  FK33_SEAM_BCB_LO/HI were written 0.  A card built with\n"
                    "  B_CONST_HBM reads subsystem B's conv weights, dt bias, ssm_a\n"
                    "  and ssm_norm from that address: 0 is the first weight tensor.\n"
                    "  A card built without it ignores the register.  Pack the image\n"
                    "  with tools/pack_gdn_consts.py and load it with\n"
                    "  fk33_load_weights.py before trusting any B output.\n");

            /* THE FOURTH AND FIFTH BASES: subsystem C's KV cache regions
             * (2026-09-20, docs/debugging/2026-09-20_the-kv-cache-base-is-
             * compiled-into-the-bitstream.md).  K is the image's hbm.kv_base;
             * V is DERIVED from the CARD's own C_MAXPOS, read back from
             * FK33_SEAM_KV_MAXPOS, because that is the number C strides its
             * per-(layer, head) slots by and a host that computed V from any
             * other MAXPOS would lay the V region where C does not look.  The
             * pair's whole extent must fit the image's free KV space: an
             * image that cannot hold it is REFUSED HERE, before anything is
             * written, rather than discovered as 40 corrupted weight objects
             * after the first token, which is how the defect presented. */
            if (c->caps & FK33_CAP_ENG_KV_BASE) {
                int have_mv = o->manifest_path
                              && !fk33_manifest_read(o->manifest_path, &mv);
                uint64_t kb = o->kv_base, bpt = o->kv_bytes_per_token;
                uint64_t half, vb, kend, ktop;
                uint32_t mp = 0, r0 = 0, r1 = 0, r2 = 0, r3 = 0;
                const char *ktop_what;
                if (rd(c, FK33_SEAM_KV_MAXPOS, &mp)) { pl_close(c); return -2; }
                if (mp == 0 || mp == 0xFFFFFFFFu) {
                    fprintf(stderr,
                        "pl_open: the card advertises FK33_CAP_ENG_KV_BASE but\n"
                        "  FK33_SEAM_KV_MAXPOS reads 0x%08X, which is not a slot\n"
                        "  depth.  Refusing rather than guessing C's geometry.\n", mp);
                    pl_close(c); return -3;
                }
                if (have_mv) {
                    if (!kb)  kb  = mv.kv_base;
                    if (!bpt) bpt = mv.kv_bytes_per_token;
                }
                if (!kb || !bpt) {
                    fprintf(stderr,
                        "pl_open: this card takes subsystem C's KV base from the host\n"
                        "  (FK33_CAP_ENG_KV_BASE) and neither the manifest nor opts\n"
                        "  supplied %s.  Zero is HBM address 0, the first weight\n"
                        "  tensor, and the card refuses a GO with it unset, so this is\n"
                        "  refused here instead.\n",
                        !kb && !bpt ? "hbm.kv_base and kv_bytes_per_token"
                                    : (!kb ? "hbm.kv_base" : "kv_bytes_per_token"));
                    pl_close(c); return -1;
                }
                if (kb % 16u) {
                    fprintf(stderr, "pl_open: kv_base 0x%llX is not 16-byte aligned; "
                                    "attn_kv_axi refuses it (err_cfg)\n",
                            (unsigned long long)kb);
                    pl_close(c); return -1;
                }
                half = (uint64_t)mp * (bpt / 2u);
                vb   = kb + half;
                kend = vb + half;
                /* The ceiling: with a manifest, the first thing above
                 * kv_base (the GDN constant image if declared, else the
                 * descriptor arena; the parser guarantees both are above
                 * kv_base).  Without one, the stated arena if any, else the
                 * top of HBM. */
                if (have_mv) {
                    ktop = mv.gdn_const_base ? mv.gdn_const_base : mv.desc_arena_base;
                    ktop_what = mv.gdn_const_base ? "hbm.gdn_const_base"
                                                  : "hbm.desc_arena_base";
                    /* 2026-12-02: the embedding table at the top of the KV
                     * extent (tools/emb_gather_place.py) lowers the ceiling. */
                    if (mv.kv_ceiling && mv.kv_ceiling < ktop) {
                        ktop = mv.kv_ceiling;
                        ktop_what = "hbm.kv_ceiling (the embedding table's lowest page)";
                    }
                } else if (o->desc_arena_base) {
                    ktop = o->desc_arena_base; ktop_what = "opts.desc_arena_base";
                } else {
                    ktop = o->hbm_size ? o->hbm_size : FK33_HBM_TOP;
                    ktop_what = "the top of HBM";
                }
                if (kend > ktop || (kend - 1) >> 33) {
                    fprintf(stderr,
                        "pl_open: THE IMAGE CANNOT HOLD THIS CARD'S KV CACHE.\n"
                        "  The card's C_MAXPOS is %u positions, so its K and V regions\n"
                        "  are %llu bytes each (MAXPOS * %llu) and the pair laid at\n"
                        "  hbm.kv_base 0x%llX ends at 0x%llX; the image's free KV\n"
                        "  space ends at 0x%llX (%s), %llu bytes short.  Running would\n"
                        "  put C's records into %s.  Either load an image with at\n"
                        "  least %llu bytes free above its GDN state, or build the card\n"
                        "  with a smaller C_MAXPOS (hw/fk33/gen_fk33_card.py).\n",
                        mp, (unsigned long long)half, (unsigned long long)(bpt / 2u),
                        (unsigned long long)kb, (unsigned long long)kend,
                        (unsigned long long)ktop, ktop_what,
                        (unsigned long long)(kend - ktop),
                        have_mv && mv.kv_ceiling && ktop == mv.kv_ceiling
                            ? "the embedding table"
                            : have_mv && mv.gdn_const_base ? "B's constant image and the arena"
                                                     : "the descriptor arena",
                        (unsigned long long)(2u * half));
                    pl_close(c); return -1;
                }
                if (wr(c, FK33_SEAM_KVK_LO, (uint32_t)kb)
                    || wr(c, FK33_SEAM_KVK_HI, (uint32_t)(kb >> 32))
                    || wr(c, FK33_SEAM_KVV_LO, (uint32_t)vb)
                    || wr(c, FK33_SEAM_KVV_HI, (uint32_t)(vb >> 32))) {
                    pl_close(c); return -2;
                }
                /* PROVE THEY LANDED.  Four reads; a register that did not take
                 * the write is C writing at address 0. */
                if (rd(c, FK33_SEAM_KVK_LO, &r0) || rd(c, FK33_SEAM_KVK_HI, &r1)
                    || rd(c, FK33_SEAM_KVV_LO, &r2) || rd(c, FK33_SEAM_KVV_HI, &r3)) {
                    pl_close(c); return -2;
                }
                if (r0 != (uint32_t)kb || r1 != (uint32_t)(kb >> 32)
                    || r2 != (uint32_t)vb || r3 != (uint32_t)(vb >> 32)) {
                    fprintf(stderr,
                        "pl_open: the KV base registers did not read back what was\n"
                        "  written: K 0x%08X%08X (wrote 0x%llX), V 0x%08X%08X (wrote\n"
                        "  0x%llX).  The card would run C at the wrong address.\n",
                        r1, r0, (unsigned long long)kb, r3, r2,
                        (unsigned long long)vb);
                    pl_close(c); return -3;
                }
                c->kv_k_base = kb; c->kv_v_base = vb; c->kv_maxpos = mp;
                fprintf(stderr,
                    "[pl_backend] KV base programmed: K 0x%llX V 0x%llX "
                    "(C_MAXPOS %u, %llu B/token, extent ends 0x%llX under %s "
                    "0x%llX)\n",
                    (unsigned long long)kb, (unsigned long long)vb, mp,
                    (unsigned long long)bpt, (unsigned long long)kend,
                    ktop_what, (unsigned long long)ktop);
            } else {
                fprintf(stderr,
                    "[pl_backend] NOTE: this bitstream has NO KV BASE REGISTER (caps\n"
                    "  0x%X lacks FK33_CAP_ENG_KV_BASE): subsystem C's KV cache base is\n"
                    "  COMPILED IN from the manifest the card was built against\n"
                    "  (hw/fk33/gen_fk33_card.py C_K_BASE_CH/C_V_BASE_CH).  Loading\n"
                    "  any OTHER image on it makes C write its records over that\n"
                    "  image's weights with no fault raised -- MEASURED 2026-09-20,\n"
                    "  40 objects.  Continuing; make sure the loaded image is the\n"
                    "  one this bitstream was built for.\n", c->caps);
            }
        }
        /* THE TP PROGRAM / TP CARD AGREEMENT (2026-12-05, TP phase 1).  A TP
         * program (tools/gen_layer_program.py --tp-emu) carries FLG_TP (flag
         * bit 7, word 0 bits 15:8 of a descriptor) on its partials and its
         * VEC_RES3 steps; a card built without TP_RES3 IGNORES the bit, so it
         * would run two-operand adds, drop half 1's partial and return a wrong
         * token with no fault.  The other way round, a PP program on a TP card
         * runs at the half shape.  The card says which it is: CAPS_FLAGS bit 8
         * (FK33_CAP_TP, rtl/fk33_seam.vhd CAP_TP).  Both directions refused,
         * before anything is written. */
        {
            int k, tp_prog = 0, tp_step = -1;
            int tp_card = (c->caps & FK33_CAP_TP) ? 1 : 0;
            for (k = 0; k < o->tbl_len && 16 * k < o->desc_words; k++)
                if (o->desc_prog[16 * k] & (0x80u << 8)) {
                    tp_prog = 1; tp_step = k; break;
                }
            if (tp_prog != tp_card) {
                fprintf(stderr,
                    "pl_open: REFUSED: the program is %s (%s) but the card's CAPS_FLAGS\n"
                    "  0x%X %s FK33_CAP_TP (bit 8): this bitstream was built %s.\n"
                    "  A TP program runs only on a JC_TP_LEVERS=1 card and a PP program\n"
                    "  only on a card without it; nothing was written to the card.\n",
                    tp_prog ? "a TP program" : "a PP program",
                    tp_prog ? "FLG_TP on a descriptor" : "no FLG_TP on any descriptor",
                    c->caps, tp_card ? "has" : "lacks",
                    tp_card ? "for TP (TP_RES3, TP_EMU)" : "without TP");
                if (tp_prog)
                    fprintf(stderr, "  first FLG_TP descriptor: step %d\n", tp_step);
                pl_close(c); return -3;
            }
        }
        /* THE PHASE 3 PROGRAM / PHASE 3 CARD AGREEMENT (2026-12-05, TP phase 3,
         * plan 2026-12-05-jc-tp-phase3 Task 7).  A phase 3 program
         * (tools/gen_layer_program.py --tp-die d) holds its END_TOKEN for the
         * peer's argmax: that END_TOKEN (opcode 7) carries FLG_TP.  It has no RX
         * job (an A job, opcode 0, with FLG_TP and dst R_NONE 0xFF: phase 1's
         * stand-in for the link), and its FLG_TP jobs carry the ordinal stamp
         * 2*blk + slot that tp_link checks.  A phase 1 card would run it with no
         * peer (VEC_RES3 waits on an RX slot no job fills) and a phase 3 card
         * runs a phase 1 program's RX jobs into err_tp.  The card says which it
         * is: CAPS_FLAGS bit 9 (FK33_CAP_TP3).  Both directions refused, before
         * anything is written; on a phase 3 card an RX job is refused too. */
        {
            int k, tp3_prog = 0, tp3_step = -1, rx_step = -1;
            int tp3_card = (c->caps & FK33_CAP_TP3) ? 1 : 0;
            for (k = 0; k < o->tbl_len && 16 * k < o->desc_words; k++) {
                uint32_t w0 = o->desc_prog[16 * k];
                uint32_t op = w0 & 0xFFu, fl = (w0 >> 8) & 0xFFu, dst = (w0 >> 24) & 0xFFu;
                if (op == 7u && (fl & 0x80u) && tp3_step < 0) { tp3_prog = 1; tp3_step = k; }
                if (op == 0u && (fl & 0x80u) && dst == 0xFFu && rx_step < 0) rx_step = k;
            }
            if (tp3_prog != tp3_card || (tp3_card && rx_step >= 0)) {
                fprintf(stderr,
                    "pl_open: REFUSED: the program is %s (%s) but the card's CAPS_FLAGS\n"
                    "  0x%X %s FK33_CAP_TP3 (bit 9): this bitstream was built %s.\n"
                    "  A phase 3 program runs only on a JC_TP_LINK=1 card and every other\n"
                    "  program only on a card without it; nothing was written to the card.\n",
                    tp3_prog ? "a TP phase 3 program" : "not a TP phase 3 program",
                    tp3_prog ? "END_TOKEN with FLG_TP" : "no END_TOKEN with FLG_TP",
                    c->caps, tp3_card ? "has" : "lacks",
                    tp3_card ? "for TP phase 3 (TP_LINK)" : "without TP phase 3");
                if (tp3_prog)
                    fprintf(stderr, "  END_TOKEN with FLG_TP: step %d\n", tp3_step);
                if (rx_step >= 0)
                    fprintf(stderr, "  RX job (FLG_TP A job to R_NONE): step %d\n", rx_step);
                pl_close(c); return -3;
            }
        }
        /* The windows are written once per model, not per token. */
        if (wr(c, FK33_SEAM_WIN_SEL, FK33_WIN_DESC)
            || wr(c, FK33_SEAM_WIN_ADDR, 0)) { pl_close(c); return -2; }
        for (i = 0; i < o->desc_words; i++)
            if (wr(c, FK33_SEAM_WIN_DATA, o->desc_prog[i])) {
                pl_close(c); return -2;
            }
        if (wr(c, FK33_SEAM_WIN_SEL, FK33_WIN_REL)
            || wr(c, FK33_SEAM_WIN_ADDR, 0)) { pl_close(c); return -2; }
        for (i = 0; i < o->rel_words; i++)
            if (wr(c, FK33_SEAM_WIN_DATA, o->rel_tbl[i])) {
                pl_close(c); return -2;
            }
        /* PROVE THE STREAM LANDED.  WIN_ADDR auto-increments, so reading it
         * back is a cheap check that every write was accepted -- and a stuck
         * address is exactly the fault that leaves a truncated program the
         * card will happily run.  This costs two register reads. */
        {
            uint32_t a = 0;
            if (rd(c, FK33_SEAM_WIN_ADDR, &a)) { pl_close(c); return -2; }
            if (a != (uint32_t)o->rel_words) {
                fprintf(stderr,
                    "pl_open: after writing %d release entries the card's own\n"
                    "  WIN_ADDR reads %u.  The window did not take the whole\n"
                    "  table, so the program on the card is not the program\n"
                    "  that was sent.\n", o->rel_words, a);
                pl_close(c); return -3;
            }
        }
        if (wr(c, FK33_SEAM_TBL_LEN, (uint32_t)o->tbl_len)) {
            pl_close(c); return -2;
        }
        c->to_card += (uint64_t)(o->desc_words + o->rel_words) * 4u;
    } else {
        fk33_manifest man;
        pl_hbm_bases b, want;
        uint64_t hbm_top, reserved_end = 0, kv_bpt = 0;
        uint64_t arena_base = o->desc_arena_base;
        uint64_t arena_bytes = o->desc_arena_bytes;
        int have_manifest = 0, e;
        char mbuf[700];

        if (o->manifest_path) {
            if (fk33_manifest_read(o->manifest_path, &man)) {
                fprintf(stderr, "pl_open: the manifest was refused; refusing to "
                                "guess where the card's bytes end.\n");
                pl_close(c); return -3;
            }
            have_manifest = 1;
            reserved_end = man.reserved_end;
            kv_bpt = man.kv_bytes_per_token;
            /* THE DECIDED MECHANISM.  The arena is declared once, in the
             * manifest, and read by every consumer.  fk33_manifest_read()
             * requires the keys, so `man.desc_arena_bytes` is always set here.
             * An explicit option still wins, because a caller that knows where
             * it actually put the descriptors outranks a file -- and it is
             * CHECKED against the same map either way. */
            if (man.desc_arena_bytes && !arena_bytes) {
                arena_base  = man.desc_arena_base;
                arena_bytes = man.desc_arena_bytes;
            }
            /* THE CAP THE ARENA WAS PLACED UNDER.  max_chunk comes from the
             * card's CAPS, and a bigger one drags x_base DOWN through a fixed
             * arena.  ADDRARENA left this unconstrained -- nothing in the
             * manifest pinned it.  It is pinned now, so a card whose CAPS do
             * not match the cap the addresses were derived under is refused
             * here, by name, rather than discovered as an overlap five
             * regions later. */
            /* ONE DIRECTION ONLY, and the asymmetry is derived rather than
             * chosen: x_base = align_down(l_base - x_stride*max_chunk), which
             * is monotonically DECREASING in max_chunk.  A cap SMALLER than
             * the pinned one can therefore only move x_base UP, away from the
             * arena, leaving a gap and no overlap -- wasteful, never wrong.  A
             * cap LARGER than the pinned one moves x_base DOWN, through a
             * fixed arena, and that is the hazard ADDRARENA measured and could
             * not constrain.  Refusing the safe direction too would break
             * every caller that opens a small simulated card against a real
             * manifest, for no gain. */
            if (man.host_max_chunk &&
                (uint64_t)c->max_chunk > man.host_max_chunk) {
                fprintf(stderr,
                    "pl_open: this card reports max_chunk %d, but the packed "
                    "set's manifest pinned hbm.host_max_chunk = %llu.\n"
                    "  The host blocks and the A descriptor arena were placed "
                    "under THAT cap; a LARGER one drags x_base DOWN through "
                    "the arena and the map that was checked is not the map "
                    "this open would use.\n"
                    "  Repack, or re-run "
                    "`python3 tools/hbm_map.py <manifest> "
                    "--write-manifest-hbm --max-chunk %d`.\n",
                    c->max_chunk, (unsigned long long)man.host_max_chunk,
                    c->max_chunk);
                pl_close(c); return -3;
            }
            fprintf(stderr, "[pl_backend] %s\n",
                    fk33_manifest_describe(&man, mbuf, sizeof mbuf));
        } else if (o->hbm_reserved_end) {
            reserved_end = o->hbm_reserved_end;
        }
        hbm_top = o->hbm_size ? o->hbm_size
                              : (have_manifest ? man.size : FK33_HBM_TOP);

        e = pl_derive_bases(c->n_embd, c->n_vocab, c->max_chunk,
                            hbm_top, reserved_end, kv_bpt, &b);
        if (e) {
            fprintf(stderr, "pl_open: no derived layout fits: %s\n"
                            "  hbm_top=0x%llX reserved_end=0x%llX x_span=%llu "
                            "l_span=%llu\n",
                    fk33_seam_strerror((unsigned)e),
                    (unsigned long long)hbm_top,
                    (unsigned long long)reserved_end,
                    (unsigned long long)b.x_span,
                    (unsigned long long)b.l_span);
            pl_close(c); return -3;
        }

        /* A caller-supplied base overrides the derived one and is checked the
         * same way.  Zero means "use the derivation". */
        want = b;
        if (o->x_base)   want.x_base   = o->x_base;
        if (o->l_base)   want.l_base   = o->l_base;
        if (o->desc_ptr) want.desc_ptr = o->desc_ptr;

        /* The subsystem A descriptor arena.  An explicit base is CHECKED, not
         * trusted; with a size but no base we place it ourselves, below
         * x_base, which is `tools/hbm_map.py --policy below-host`. */
        if (arena_bytes && arena_base) {
            want.arena_base = arena_base;
            want.arena_span = (arena_bytes + 4095ull) / 4096ull * 4096ull;
        } else if (arena_bytes) {
            e = pl_place_desc_arena(&want, arena_bytes);
            if (e) {
                fprintf(stderr,
                    "pl_open: no room for a %llu B subsystem A descriptor "
                    "arena below x_base 0x%011llX: %s\n",
                    (unsigned long long)arena_bytes,
                    (unsigned long long)want.x_base,
                    fk33_seam_strerror((unsigned)e));
                pl_close(c); return -3;
            }
        }

        e = pl_check_bases(&want);
        if (e) {
            fprintf(stderr,
                "pl_open: block layout refused: %s\n"
                "  x_base   = 0x%011llX  span %llu\n"
                "  l_base   = 0x%011llX  span %llu\n"
                "  desc_ptr = 0x%011llX  span %llu\n"
                "  hbm_top  = 0x%011llX\n"
                "  the card owns everything below 0x%011llX%s\n"
                "  Leave x_base/l_base/desc_ptr at 0 to have them derived.\n",
                fk33_seam_strerror((unsigned)e),
                (unsigned long long)want.x_base, (unsigned long long)want.x_span,
                (unsigned long long)want.l_base, (unsigned long long)want.l_span,
                (unsigned long long)want.desc_ptr, (unsigned long long)want.desc_span,
                (unsigned long long)want.hbm_top,
                (unsigned long long)want.reserved_end,
                want.reserved_end ? "" : "  (UNKNOWN: no manifest, no "
                                         "hbm_reserved_end -- this half of the "
                                         "check did not run)");
            /* Name the offending block.  FK33_SEAM_ERR_POS's generic text talks
             * about KV capacity, which is one of its two senses and not this
             * one, and a reader should not have to compare six hex numbers by
             * eye to find out which base landed on the weights. */
            if (want.reserved_end) {
                if (want.x_base < want.reserved_end)
                    fprintf(stderr, "  -> x_base is INSIDE the loaded image\n");
                if (want.l_base < want.reserved_end)
                    fprintf(stderr, "  -> l_base is INSIDE the loaded image\n");
                if (want.desc_ptr < want.reserved_end)
                    fprintf(stderr, "  -> desc_ptr is INSIDE the loaded image\n");
                if (want.arena_span && want.arena_base < want.reserved_end)
                    fprintf(stderr, "  -> the A descriptor arena is INSIDE the "
                                    "loaded image\n");
            }
            if (want.arena_span)
                fprintf(stderr,
                    "  arena    = 0x%011llX  span %llu   "
                    "(subsystem A descriptors, tools/gen_layer_program.py)\n",
                    (unsigned long long)want.arena_base,
                    (unsigned long long)want.arena_span);
            else
                fprintf(stderr,
                "  -> NO subsystem A descriptor arena was declared, and that is\n"
                "     now a refusal rather than a note.  The manifest's\n"
                "     hbm.desc_arena_base / hbm.desc_arena_bytes are the authority\n"
                "     for where subsystem A's descriptors live and nothing\n"
                "     re-derives them.  A set packed before that block existed is\n"
                "     migrated with\n"
                "       python3 tools/hbm_map.py <manifest> --write-manifest-hbm\n"
                "     tools/gen_layer_program.py places 311 descriptors for the 9B\n"
                "     token program; its historic default put them at 0x1FFFD9000,\n"
                "     over 153,664 B of this logits row.\n");
            pl_close(c); return -3;
        }
        /* Reaching here means the layout is COMPLETE: all four regions
         * declared, aligned, in one stack, disjoint, and above the card's own
         * bytes.  An undeclared arena can no longer get this far -- it is
         * refused in the block above, with the migration command. */
        if (!want.reserved_end)
            fprintf(stderr,
                "[pl_backend] NOTE: neither manifest_path nor hbm_reserved_end was\n"
                "  given, so the blocks at 0x%llX / 0x%llX / 0x%llX were checked for\n"
                "  alignment, the stack line and overlap with each other, but NOT\n"
                "  against the loaded weight image.  That is the check that the old\n"
                "  hardcoded 0x00E0000000 needed and did not have.\n",
                (unsigned long long)want.x_base,
                (unsigned long long)want.l_base,
                (unsigned long long)want.desc_ptr);
        else if (have_manifest && b.kv_tokens_cost)
            fprintf(stderr,
                "[pl_backend] the host's three blocks take the top %llu B of HBM,\n"
                "  which is %llu tokens of KV at %llu B/token (max_context_tokens\n"
                "  %llu -> %llu).  That is the price of this placement, stated.\n",
                (unsigned long long)(want.hbm_top - b.x_base),
                (unsigned long long)b.kv_tokens_cost,
                (unsigned long long)kv_bpt,
                (unsigned long long)man.max_context_tokens,
                (unsigned long long)(man.max_context_tokens > b.kv_tokens_cost
                                     ? man.max_context_tokens - b.kv_tokens_cost
                                     : 0));

        c->x_base = want.x_base;
        c->l_base = want.l_base;
        c->desc_ptr = want.desc_ptr;
    }

    c->xbuf = (unsigned char *)calloc(1, (size_t)c->x_stride);
    if (!c->xbuf) { pl_close(c); return -1; }

    if (c->embed == pl_embed_synthetic)
        fprintf(stderr, "[pl_backend] WARNING: the SYNTHETIC embedding provider is in\n"
                        "  use.  It is not a model of anything.  Every token this\n"
                        "  backend produces is plumbing, not inference.\n");

    snprintf(c->desc, sizeof c->desc,
             "seam v%u @BAR+0x%X vocab=%d embd=%d layer=%d ctx=%d chunk=%d "
             "x_stride=%llu l_stride=%llu | %s",
             (unsigned)c->version, c->base, c->n_vocab, c->n_embd, c->n_layer,
             c->max_ctx, c->max_chunk,
             (unsigned long long)c->x_stride, (unsigned long long)c->l_stride,
             c->t->describe(c->t->ctx));

    *out = c;
    return 0;
}

void pl_close(pl_ctx *c)
{
    if (!c) return;
    if (c->t) { c->t->close(c->t->ctx); free(c->t); }
    free(c->xbuf); free(c->lbuf);
    free(c);
}

const char *pl_describe(const pl_ctx *c) { return c ? c->desc : "(none)"; }
uint64_t pl_kv_k_base(const pl_ctx *c) { return c ? c->kv_k_base : 0; }
uint64_t pl_kv_v_base(const pl_ctx *c) { return c ? c->kv_v_base : 0; }
uint32_t pl_kv_maxpos(const pl_ctx *c) { return c ? c->kv_maxpos : 0; }
int pl_n_vocab (const pl_ctx *c) { return c ? c->n_vocab : 0; }
int pl_n_embd  (const pl_ctx *c) { return c ? c->n_embd  : 0; }
int pl_n_layer (const pl_ctx *c) { return c ? c->n_layer : 0; }
int pl_max_ctx (const pl_ctx *c) { return c ? c->max_ctx : 0; }
int pl_max_chunk(const pl_ctx *c) { return c ? c->max_chunk : 0; }
int pl_version  (const pl_ctx *c) { return c ? c->version : 0; }
int pl_seq_pos (const pl_ctx *c) { return c ? c->next_pos : 0; }

unsigned    pl_last_error(const pl_ctx *c)      { return c ? c->last_err : 0; }
uint32_t    pl_last_error_info(const pl_ctx *c) { return c ? c->last_err_info : 0; }
const char *pl_last_error_str(const pl_ctx *c)
{ return fk33_seam_strerror(c ? c->last_err : 0); }
uint64_t pl_bytes_to_card(const pl_ctx *c)   { return c ? c->to_card : 0; }
uint64_t pl_bytes_from_card(const pl_ctx *c) { return c ? c->from_card : 0; }
uint64_t pl_go_count(const pl_ctx *c)        { return c ? c->gos : 0; }

int pl_check_vocab(const pl_ctx *c, int n)
{
    if (!c) return -1;
    if (c->n_vocab == n) return 0;
    fprintf(stderr,
        "pl_check_vocab: THE CARD AND THE TOKENIZER DISAGREE.  card=%d tokenizer=%d\n"
        "  The audit records this number as unverified (section 5.3):\n"
        "  rtl/model_cfg_pkg.vhd says 248320, the shipped Qwen3 tokenizer said\n"
        "  151936, and nothing in any spec derives it.  A disagreement here is\n"
        "  a wrong answer, not a warning.\n", c->n_vocab, n);
    return -1;
}

int pl_seq_reset(pl_ctx *c)
{
    uint32_t st = 0;
    if (!c) return -1;
    c->last_err = FK33_SEAM_ERR_NONE;
    c->last_err_info = 0;
    if (wr(c, FK33_SEAM_CTRL, FK33_CTRL_SEQ_RESET)) return -2;
    if (rd(c, FK33_SEAM_STATUS, &st)) return -2;
    if (st & FK33_ST_ERR) { c->last_err = FK33_ST_ERRCODE(st); return -3; }
    /* THE ENGINE'S POSITION, NOT ONLY THE SEAM'S.  Until 2026-09-19 this
     * call cleared the seam's counter and nothing else; llama_top's tok_pos
     * (B's tk0, C's position) was cleared only by the PCIe reset, so every
     * sequence after the first ran B as "not the first token" and no host
     * output said so.  A card that advertises the capability is READ BACK;
     * one that does not gets the seam-only reset it always got and a return
     * of 1, which the caller must not read as "the card is at position 0":
     * on that card only a reconfiguration is. */
    c->next_pos = 0;
    /* A v1 card has no CAPS register and no engine behind the seam; the
     * question does not arise there and the old verdict stands. */
    if (c->version < 2) return 0;
    if (!(c->caps & FK33_CAP_ENG_SEQ_RESET)) {
        fprintf(stderr, "pl_seq_reset: SEAM ONLY.  This bitstream lacks "
                        "FK33_CAP_ENG_SEQ_RESET (caps 0x%X): SEQ_RESET does "
                        "not reach the engine's tok_pos, so unless the card "
                        "was reconfigured since its last token, the next "
                        "token is NOT a first token.\n", c->caps);
        return 1;
    }
    {
        uint32_t tp = 0, sp = 0;
        if (rd(c, FK33_SEAM_TOK_POS, &tp)) return -2;
        if (rd(c, FK33_SEAM_SEQ_POS, &sp)) return -2;
        if (tp != 0 || sp != 0) {
            fprintf(stderr, "pl_seq_reset: after SEQ_RESET the card reads "
                            "TOK_POS %u SEQ_POS %u, not 0/0 (a token was "
                            "running, so the reset was ignored)\n", tp, sp);
            return -5;
        }
    }
    return 0;
}

/* Continue from wherever the card is.  Reads SEQ_POS (the card's next
 * position) and adopts it, instead of assuming 0.  For a bench session where
 * the card has already run tokens and a reload is not wanted; the ids fed
 * after this are appended to whatever history the card holds. */
int pl_resume_pos(pl_ctx *c)
{
    uint32_t v = 0;
    if (!c) return -1;
    if (rd(c, FK33_SEAM_SEQ_POS, &v)) return -2;
    c->next_pos = (int)v;
    return (int)v;
}

/* ------------------------------------------------------------------ the run */

/* Stage one activation row into c->xbuf and DMA it to slot `k`. */
static int push_x_inner(pl_ctx *c, int k, int token_id);
static int push_x(pl_ctx *c, int k, int token_id)
{
    double t0 = pl_now_s();
    int rc = push_x_inner(c, k, token_id);
    g_t_push += pl_now_s() - t0;
    return rc;
}
static int push_x_inner(pl_ctx *c, int k, int token_id)
{
    int32_t exp = 0;
    int rc;
    if (c->pending) return -7;
    memset(c->xbuf, 0, (size_t)c->x_stride);
    rc = c->embed(c->embed_user, token_id,
                  (int16_t *)(c->xbuf + FK33_SEAM_HDR_BYTES), c->n_embd, &exp);
    if (rc) return -5;
    if (c->version >= 2) {
        /* THE ROW GOES THROUGH THE WINDOW AND THE EXPONENT THROUGH A
         * REGISTER.  No HBM block is written; `k` is always 0 because a v2
         * card takes one position per GO.
         *
         * n_embd register writes per token is the cost of having no HBM
         * master, and it is worth stating: at 4,096 for the 9B shape that is
         * 4,096 non-posted-free MMIO writes where v1 did one DMA.  Nothing
         * here can avoid it; the card has no other way in. */
        const int16_t *row = (const int16_t *)(c->xbuf + FK33_SEAM_HDR_BYTES);
        int i;
        (void)k;
        if (wr(c, FK33_SEAM_X_EXP, (uint32_t)exp)) return -2;
        if (wr(c, FK33_SEAM_WIN_SEL, FK33_WIN_XIN)) return -2;
        if (wr(c, FK33_SEAM_WIN_ADDR, 0)) return -2;
        for (i = 0; i < c->n_embd; i++)
            if (wr(c, FK33_SEAM_WIN_DATA, (uint32_t)(uint16_t)row[i])) return -2;
        c->to_card += (uint64_t)c->n_embd * 4u;
        return 0;
    }
    memcpy(c->xbuf + 0, &exp, 4);
    { uint32_t t = (uint32_t)token_id; memcpy(c->xbuf + 4, &t, 4); }
    /* bytes 8..15 stay zero: the card refuses a non-zero reserved field, and
     * the memset above is what guarantees it rather than a comment. */
    rc = c->t->mem_write(c->t->ctx, c->x_base + c->x_stride * (uint64_t)k,
                         c->xbuf, (size_t)c->x_stride);
    if (rc) return -2;
    c->to_card += c->x_stride;
    return 0;
}

static int push_row(pl_ctx *c, const int16_t *row, int32_t exp);

/* THE GO IN TWO HALVES (2026-09-21, for the two-card prefill overlap).
 * go_issue programs the position and step count and writes GO; go_finish
 * waits for done|err, advances the position and reads the argmax and the
 * logit exponent.  run_chunk is issue+finish+logits, exactly what it was
 * before the split; pl_go_async/pl_wait expose the halves so a caller can
 * run two cards at once.  `pending` is the outstanding step count. */
static int go_issue(pl_ctx *c, int n)
{
    if (n <= 0 || n > c->max_chunk) return -1;
    if (c->next_pos + n > c->max_ctx) return -1;
    if (c->pending) return -7;

    if (wr(c, FK33_SEAM_SEQ_POS, (uint32_t)c->next_pos)) return -2;
    if (wr(c, FK33_SEAM_N_STEP,  (uint32_t)n)) return -2;
    if (c->version < 2) {
        if (wr64(c, FK33_SEAM_X_BASE_LO, FK33_SEAM_X_BASE_HI, c->x_base)) return -2;
        if (wr64(c, FK33_SEAM_L_BASE_LO, FK33_SEAM_L_BASE_HI, c->l_base)) return -2;
        if (wr64(c, FK33_SEAM_DESC_PTR_LO, FK33_SEAM_DESC_PTR_HI, c->desc_ptr)) return -2;
    }
    /* On v2 the three pointers were written as zero once, at open, and must
     * STAY zero: rewriting them here is how a merge would reintroduce the
     * EC_RSVD.  They are not touched per GO on purpose. */

    c->gos++;
    c->pending = n;
    c->t_go0 = pl_now_s();
    if (wr(c, FK33_SEAM_CTRL, FK33_CTRL_GO)) { c->pending = 0; return -2; }
    return 0;
}

static int go_finish(pl_ctx *c, int32_t *logit_exp, int *argmax)
{
    uint32_t st = 0, v = 0;
    int rc, n = c->pending;
    if (!n) return -7;

    rc = seam_wait(c, &st);
    /* Whatever happened, the GO is no longer outstanding: on an error the
     * card has drained (seam_wait waits for busy to drop) and on a timeout
     * there is nothing more to collect. */
    c->pending = 0;
    if (rc) return rc;

    c->next_pos += n;

    if (argmax) {
        if (rd(c, FK33_SEAM_ARGMAX, &v)) return -2;
        *argmax = (int)v;
    }
    if (logit_exp) {
        if (rd(c, FK33_SEAM_LOGIT_EXP, &v)) return -2;
        *logit_exp = (int32_t)v;
    }
    return n;
}

int pl_go_async(pl_ctx *c, int n)
{
    if (!c) return -1;
    return go_issue(c, n);
}

int pl_wait(pl_ctx *c, int32_t *logit_exp, int *argmax)
{
    int rc;
    if (!c) return -1;
    rc = go_finish(c, logit_exp, argmax);
    if (rc >= 0) g_t_go += pl_now_s() - c->t_go0;
    return rc;
}

int pl_pending(const pl_ctx *c) { return c ? c->pending : 0; }

int pl_decode_async(pl_ctx *c, int id)
{
    int rc;
    if (!c) return -1;
    if (c->next_pos + 1 > c->max_ctx) return -1;
    rc = push_x(c, 0, id);
    if (rc) return rc;
    return go_issue(c, 1);
}

int pl_decode_row_async(pl_ctx *c, const int16_t *mant, int32_t exp)
{
    int rc;
    if (!c || !mant) return -1;
    if (c->next_pos + 1 > c->max_ctx) return -1;
    rc = push_row(c, mant, exp);
    if (rc) return rc;
    return go_issue(c, 1);
}

/* Run one GO covering `n` steps starting at c->next_pos.  `want_logits`
 * selects whether the ~1 MB C2H happens at all. */
static int run_chunk_inner(pl_ctx *c, int n, int want_logits,
                           int32_t *logits, int32_t *logit_exp, int *argmax);
static int run_chunk(pl_ctx *c, int n, int want_logits,
                     int32_t *logits, int32_t *logit_exp, int *argmax)
{
    double t0 = pl_now_s();
    int rc = run_chunk_inner(c, n, want_logits, logits, logit_exp, argmax);
    g_t_go += pl_now_s() - t0;
    return rc;
}
static int run_chunk_inner(pl_ctx *c, int n, int want_logits,
                           int32_t *logits, int32_t *logit_exp, int *argmax)
{
    uint32_t st = 0, v = 0;
    int rc;

    rc = go_issue(c, n);
    if (rc) return rc;
    rc = go_finish(c, logit_exp, argmax);
    if (rc < 0) return rc;
    (void)st; (void)v;

    if (want_logits && logits && c->version >= 2) {
        /* THERE IS NO LOGITS ROW ON v2 AND ASKING FOR ONE IS AN ERROR RATHER
         * THAN A SHORT READ.  `rtl/fk33_seam.vhd:91-94`: the block "returns
         * the sampler's ARGMAX and its shared exponent.  It does NOT return
         * 248,320 s32 logits [...] A host that needs real logits needs the
         * DMA."  L_BASE is required to be 0, so there is nowhere to read one
         * from; reading anyway would return whatever is at address 0, which
         * is exactly how a plausible wrong token gets produced.
         *
         * The consequence for a server is real and is stated here rather than
         * discovered: temperature, top_p and logit bias are NOT available on
         * this bitstream.  Greedy decoding through `argmax` is. */
        fprintf(stderr, "[pl_backend] a v2 card publishes no logits row; pass "
                        "logits = NULL and use the argmax\n");
        return -1;
    }
    if (want_logits && logits) {
        size_t nb = (size_t)c->n_vocab * 4;
        if (!c->lbuf) {
            c->lbuf = (unsigned char *)malloc((size_t)c->l_stride);
            if (!c->lbuf) return -1;
        }
        if (c->t->mem_read(c->t->ctx, c->l_base, c->lbuf, (size_t)c->l_stride))
            return -2;
        c->from_card += c->l_stride;
        /* The header is read back and CHECKED against the registers rather
         * than ignored.  A card whose DMA'd row and whose register disagree is
         * a card mid-update, and reading the row without noticing is exactly
         * how a stale logits vector becomes a plausible token. */
        {
            int32_t hexp = 0, hargmax = 0;
            memcpy(&hexp, c->lbuf + 0, 4);
            memcpy(&hargmax, c->lbuf + 4, 4);
            if (logit_exp && hexp != *logit_exp) return -3;
            if (argmax && hargmax != *argmax) return -3;
            if (logit_exp) *logit_exp = hexp;
            if (argmax) *argmax = hargmax;
        }
        memcpy(logits, c->lbuf + FK33_SEAM_HDR_BYTES, nb);
    }
    return n;
}

/* ---------------------------------------------------------------- the hop
 * 2026-09-21, two-card pipeline.  See pl_backend.h. */
int pl_read_xout(pl_ctx *c, int16_t *mant, int32_t *exp)
{
    uint32_t v = 0, *w; int i;
    if (!c || !mant || !exp) return -1;
    if (c->version < 2 || !(c->caps & FK33_CAP_XEXP_OUT)) return -1;
    if (c->pending) return -7;      /* R_X is not there until the GO ends */
    if (c->n_embd <= 0) return -1;
    w = (uint32_t *)malloc((size_t)c->n_embd * sizeof *w);
    if (!w) return -1;
    if (wr(c, FK33_SEAM_WIN_SEL, FK33_WIN_XOUT) || wr(c, FK33_SEAM_WIN_ADDR, 0)
        || rd_win_n(c, FK33_WIN_XOUT, 0, w, (uint32_t)c->n_embd)) {
        free(w);
        return -2;
    }
    for (i = 0; i < c->n_embd; i++)
        mant[i] = (int16_t)(uint16_t)(w[i] & 0xFFFFu);
    free(w);
    if (rd(c, FK33_SEAM_XEXP_OUT, &v)) return -2;
    *exp = (int32_t)v;
    c->from_card += (uint64_t)c->n_embd * 4u;
    return 0;
}

static int push_row(pl_ctx *c, const int16_t *row, int32_t exp)
{
    int i;
    if (c->version < 2) return -1;
    if (c->pending) return -7;
    if (wr(c, FK33_SEAM_X_EXP, (uint32_t)exp)) return -2;
    if (wr(c, FK33_SEAM_WIN_SEL, FK33_WIN_XIN)) return -2;
    if (wr(c, FK33_SEAM_WIN_ADDR, 0)) return -2;
    for (i = 0; i < c->n_embd; i++)
        if (wr(c, FK33_SEAM_WIN_DATA, (uint32_t)(uint16_t)row[i])) return -2;
    c->to_card += (uint64_t)c->n_embd * 4u;
    return 0;
}

int pl_decode_row(pl_ctx *c, const int16_t *mant, int32_t exp,
                  int32_t *logits, int32_t *logit_exp, int *argmax)
{
    int rc;
    if (!c || !mant) return -1;
    if (c->next_pos + 1 > c->max_ctx) return -1;
    rc = push_row(c, mant, exp);
    if (rc) return rc;
    return run_chunk(c, 1, logits != NULL, logits, logit_exp, argmax);
}

int pl_prefill(pl_ctx *c, const int *ids, int n,
               int32_t *logits, int32_t *logit_exp, int *argmax)
{
    int done = 0;
    if (!c || !ids || n <= 0) return -1;
    if (c->next_pos + n > c->max_ctx) return -1;

    while (done < n) {
        int k, chunk = n - done;
        int last;
        if (chunk > c->max_chunk) chunk = c->max_chunk;
        last = (done + chunk == n);
        for (k = 0; k < chunk; k++) {
            int rc = push_x(c, k, ids[done + k]);
            if (rc) return rc;
        }
        {
            int rc = run_chunk(c, chunk, last && logits != NULL,
                               last ? logits : NULL,
                               last ? logit_exp : NULL,
                               last ? argmax : NULL);
            if (rc < 0) return rc;
        }
        done += chunk;
    }
    return done;
}

int pl_decode(pl_ctx *c, int id,
              int32_t *logits, int32_t *logit_exp, int *argmax)
{
    int rc;
    if (!c) return -1;
    if (c->next_pos + 1 > c->max_ctx) return -1;
    rc = push_x(c, 0, id);
    if (rc) return rc;
    return run_chunk(c, 1, logits != NULL, logits, logit_exp, argmax);
}
