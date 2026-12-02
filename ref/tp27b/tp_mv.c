/* ref/tp27b/tp_mv.c -- subsystem A for the TP reference, batched over positions.
 *
 * WHAT IT IS.  The arithmetic of ref/matvec_int4.c's mv4i_matvec (spec 7.4),
 * applied to many input vectors per weight decode, on a ROW LIST and a COLUMN
 * BLOCK LIST.  The two lists are what a TP die sees: a column-parallel job
 * keeps a subset of the rows (its heads), a row-parallel job keeps a subset of
 * the 32-column scale blocks (the K half its input region holds).  The packed
 * bytes are the card's own (.mv4i), read through matvec_int4.c's own
 * accessors get_widx/get_scale, so the byte layout has one reader.
 *
 * WHY NOT CALL mv4i_matvec DIRECTLY.  It computes rows 0..n-1 over columns
 * 0..n_cols-1 for ONE vector, re-decoding every weight per vector; 2,000
 * teacher-forced positions x 27G MACs would take days.  So the loop below is a
 * second statement of the 7.4 accumulate, and it is NOT trusted on its own:
 * tp_ref_raw() exposes mv4i_matvec itself, and ref/tp27b/model.py --selftest
 * compares the two bit for bit on every tensor class, including a column-block
 * subset (mv4i_matvec on x with the other blocks zeroed: a zero block has
 * partial 0, contrib floor(0) = 0, so the subset sum is exact).  A mismatch is
 * a refusal, not a warning.
 *
 * Build: ref/tp27b/build.sh (gcc -O3 -fopenmp -shared; assertions stay ON).
 */
#define MV4I_LIB
#include "../matvec_int4.c"
#include <omp.h>
#include <math.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>

typedef struct { mv4i_file f; const uint8_t *img; size_t len; } tp_h;

int tp_open(const char *path, tp_h **out)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -100;
    struct stat st;
    if (fstat(fd, &st)) { close(fd); return -101; }
    void *p = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return -102;
    tp_h *h = calloc(1, sizeof *h);
    h->img = p; h->len = (size_t)st.st_size;
    int rc = mv4i_parse(&h->f, h->img, h->len);
    if (rc) { munmap(p, h->len); free(h); return rc; }
    *out = h;
    return 0;
}

void tp_close(tp_h *h)
{
    if (!h) return;
    munmap((void *)h->img, h->len);
    free(h);
}

/* Tell the kernel the pages are no longer needed (keeps page cache small
 * under the cgroup cap; MADV_DONTNEED on a private read-only map just drops). */
void tp_drop(tp_h *h) { if (h) madvise((void *)h->img, h->len, MADV_DONTNEED); }

void tp_hdr(const tp_h *h, int *M, int *K, int *w_exp, int *out_shift)
{
    *M = (int)h->f.h.M; *K = (int)h->f.h.K;
    *w_exp = h->f.h.w_exp; *out_shift = h->f.h.out_shift;
}

/* Y[p*nrows + i] = sat32(round_shift(acc(rows[i]), out_shift)) for input
 * X[p*(ncb*32) ...], where acc runs over the column blocks cblk[0..ncb-1] only
 * and X holds those blocks' columns compacted, in cblk order.
 * Returns 0, or a negative count of width-discipline violations (s28/s29/s48),
 * which matvec_int4.c would have asserted on. */
int tp_mv_raw(const tp_h *h, const int32_t *rows, int nrows,
              const int32_t *cblk, int ncb, const int16_t *X, int P,
              int32_t *Y, int nthreads, int64_t *sat_count)
{
    const mv4i_file *f = &h->f;
    const int KC = ncb * MV4I_BLOCK;
    const int nb_all = f->nb;
    for (int b = 0; b < ncb; b++) if (cblk[b] < 0 || cblk[b] >= nb_all) return -1000;
    for (int i = 0; i < nrows; i++) if (rows[i] < 0 || (uint32_t)rows[i] >= f->h.M) return -1001;
    if ((int64_t)ncb * MV4I_BLOCK > (int64_t)f->h.K) return -1002;
    int64_t bad = 0, sats = 0;
    if (nthreads > 0) omp_set_num_threads(nthreads);
#pragma omp parallel reduction(+:bad,sats)
    {
        int8_t   *cb = malloc((size_t)KC);
        uint16_t *sc = malloc(sizeof(uint16_t) * (size_t)ncb);
#pragma omp for schedule(dynamic, 16)
        for (int i = 0; i < nrows; i++) {
            int r = rows[i];
            for (int b = 0; b < ncb; b++) {
                int k0 = cblk[b] * MV4I_BLOCK;
                for (int j = 0; j < MV4I_BLOCK; j++) {
                    int k = k0 + j;
                    /* COLUMN MASK (6.2): IQ4_NL index 0 is -127, not zero */
                    cb[b * MV4I_BLOCK + j] = (k < (int)f->h.K)
                        ? f->h.codebook[get_widx(f, r, k)] : 0;
                }
                sc[b] = get_scale(f, r, cblk[b]);
                if (sc[b] > 32767) bad++;
            }
            for (int p = 0; p < P; p++) {
                const int16_t *x = X + (size_t)p * KC;
                int64_t acc = 0;
                for (int b = 0; b < ncb; b++) {
                    const int8_t  *w  = cb + b * MV4I_BLOCK;
                    const int16_t *xx = x  + b * MV4I_BLOCK;
                    int32_t partial = 0;
                    for (int j = 0; j < MV4I_BLOCK; j++)
                        partial += (int32_t)w[j] * (int32_t)xx[j];
                    if (partial >= (1 << 27) || partial <= -(1 << 27)) bad++;   /* s28 */
                    int64_t contrib = mv4i_floor_shr((int64_t)partial * (int64_t)sc[b], 15);
                    if (contrib >= (1LL << 27) || contrib <= -(1LL << 27)) bad++; /* s29 */
                    acc += contrib;
                }
                if (acc >= (1LL << 47) || acc <= -(1LL << 47)) bad++;          /* s48 */
                int se = 0;
                Y[(size_t)p * nrows + i] =
                    mv4i_sat32(mv4i_round_shift(acc, f->h.out_shift), &se);
                sats += se;
            }
        }
        free(cb); free(sc);
    }
    if (sat_count) *sat_count = sats;
    return bad ? (int)(-bad > -999 ? -bad : -999) : 0;
}

/* The trusted path: mv4i_matvec itself, RAW mode, rows 0..n_rows-1, all K
 * columns, one vector.  Used only by the self-test. */
int tp_ref_raw(const tp_h *h, const int16_t *x, int n_rows, int32_t *y)
{
    mv4i_result r; memset(&r, 0, sizeof r);
    r.y_data = y;
    return mv4i_matvec(&h->f, x, 0, n_rows, (int)h->f.h.K, MV4I_MODE_RAW, &r);
}

/* Dequantised weight row (rung-2 w_deq of ref/run9b.c), for the embedding. */
void tp_deq_row(const tp_h *h, int r, double *out)
{
    const mv4i_file *f = &h->f;
    for (int k = 0; k < (int)f->h.K; k++) {
        int8_t cb = f->h.codebook[get_widx(f, r, k)];
        uint16_t sc = get_scale(f, r, k / MV4I_BLOCK);
        out[k] = ldexp((double)cb * (double)sc / 32768.0, -f->h.w_exp);
    }
}
