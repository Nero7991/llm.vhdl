/* seq_vec_res3_vec -- reference model for VEC_RES3, the three-operand residual
 * add of the two-die tensor-parallel design
 * (docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md section 4.1):
 *
 *      out * 2^-oexp  ~=  x * 2^-ex  +  y0 * 2^-e0  +  y1 * 2^-e1
 *
 * x is the residual, y0 and y1 the two dies' BFP16 row-parallel partials.
 *
 * IT IS ref/seq_vec_res_vec.c's CONTRACT WITH ONE MORE OPERAND, and it includes
 * that file as a library (SEQ_VEC_RES_AS_LIB), so the rounding primitives
 * (round_half_up, msb_pos_u) and the two-operand recipe are the SAME code, not
 * a copy.  What changes, each for a stated reason:
 *
 *  1. HEADROOM.  The clamp is SHMAX3 = ACC_W - MANT_W - 2 = 14, one less than
 *     the two-operand SHMAX = 15: three full-scale mantissas each shifted up
 *     by the clamp must still sum inside the 32-bit accumulator
 *     (3 * 2^15 * 2^14 < 2^31; at 2^15 shift it does not fit).  Spec 4.1 and
 *     Fable item 7.
 *  2. ONE ROUNDING OF THE SUM.  All three operands are aligned to the common
 *     grid q = min(max(e), min(e) + SHMAX3), summed EXACTLY in 64 bits, and
 *     the sum is rounded and packed ONCE, exactly as the two-operand unit does
 *     with two.  An operand finer than q (only when the exponent spread
 *     exceeds SHMAX3) is rounded to q on alignment, as in the two-operand
 *     unit.
 *  3. ORDER.  The operand order is fixed (x, y0, y1) on both dies.  Because
 *     the sum is exact before the one rounding, any order gives the same bits;
 *     oracle O8 checks that, so a future non-exact variant is caught.
 *
 * ORACLES (in addition to the two-operand file's, which this does not rerun):
 *   O1  real-valued bound from the ORIGINAL inputs, long double, exact.
 *   O2  normalisation range; sh = 0 means exact.
 *   O3  single rounding: when at most one operand is right-shifted on
 *       alignment, acc equals round_half_up(exact sum at the unclamped grid).
 *   O4  exponent-shift invariance (all three exponents + k).
 *   O5  clamp pinned: exactness whenever the spread <= SHMAX3, and SHMAX3
 *       statically the largest safe shift for THREE operands.
 *   O6  rounding direction of the final requantise.
 *   O7  agreement with the TWO-operand recipe (seq_vec_res_vec.c) when the
 *       third operand is all zero and the two exponents are within SHMAX3.
 *   O8  operand-order invariance (all six permutations bit-identical).
 *
 * Build: cc -O2 -Wall -Wextra -o seq_vec_res3_vec seq_vec_res3_vec.c
 * Usage: ./seq_vec_res3_vec [ncase] [seed]      (exit 0 = all oracles clean)
 * Library: -DSEQ_VEC_RES3_AS_LIB suppresses main (ref/tp27b/tp_res.c uses it).
 * Mutants (teeth, ref/tp27b/mutants.sh): -DRES3_MUT=1 SHMAX3=15, 2 drop y1,
 *   3 truncate the final requantise, 4 round each operand separately to the
 *   output grid before summing (the per-operand-rounding design P16 rejected).
 */
#define SEQ_VEC_RES_AS_LIB
#define NMAX 8192                /* HIDDEN = 5120 on the 27B */
#include "seq_vec_res_vec.c"

#ifndef RES3_MUT
#define RES3_MUT 0
#endif

#if RES3_MUT == 1
#define SHMAX3 (ACC_W - MANT_W - 1)
#else
#define SHMAX3 (ACC_W - MANT_W - 2)      /* 14 */
#endif

typedef struct {
    int      n, e[3];
    int16_t  v[3][NMAX];
    int16_t  out[NMAX];
    int32_t  acc[NMAX];
    int      q, s[3], p, sh, oexp, sat;
} job3_t;

static int64_t align3(int16_t m, int s)
{
    return (s >= 0) ? ((int64_t)m << s) : round_half_up((int64_t)m, -s);
}

/* returns 0, or 2 if the accumulator overflowed (a clamp defect) */
static int recipe3(job3_t *j)
{
    int qmax = j->e[0], qmin = j->e[0];
    for (int o = 1; o < 3; o++) {
        if (j->e[o] > qmax) qmax = j->e[o];
        if (j->e[o] < qmin) qmin = j->e[o];
    }
    j->q = (qmax - qmin > SHMAX3) ? (qmin + SHMAX3) : qmax;
    for (int o = 0; o < 3; o++) j->s[o] = j->q - j->e[o];

    uint64_t orv = 0;
    for (int i = 0; i < j->n; i++) {
        int64_t s = 0;
        for (int o = 0; o < 3; o++) {
#if RES3_MUT == 2
            if (o == 2) continue;
#endif
            s += align3(j->v[o][i], j->s[o]);
        }
        if (s > INT32_MAX || s < INT32_MIN) return 2;
        j->acc[i] = (int32_t)s;
        orv |= (uint64_t)iabs64(s);
    }
    j->p    = msb_pos_u(orv);
    j->sh   = j->p - KEEP; if (j->sh < 0) j->sh = 0;
    j->oexp = j->q - j->sh;
    j->sat  = 0;
    for (int i = 0; i < j->n; i++) {
#if RES3_MUT == 3
        int64_t r = floor_shr((int64_t)j->acc[i], j->sh);
#elif RES3_MUT == 4
        int64_t r = 0;
        for (int o = 0; o < 3; o++)
            r += round_half_up(align3(j->v[o][i], j->s[o]), j->sh);
#else
        int64_t r = round_half_up((int64_t)j->acc[i], j->sh);
#endif
        if (r >  32767) { r =  32767; j->sat = 1; }
        if (r < -32768) { r = -32768; j->sat = 1; }
        j->out[i] = (int16_t)r;
    }
    return 0;
}

/* Library entry: out = VEC_RES3(x, y0, y1).  Returns 0 or 2 (overflow). */
int vec_res3(int n, const int16_t *x, int ex, const int16_t *y0, int e0,
             const int16_t *y1, int e1, int16_t *out, int *oexp, int *sat)
{
    static __thread job3_t j;
    if (n > NMAX) return 3;
    j.n = n; j.e[0] = ex; j.e[1] = e0; j.e[2] = e1;
    memcpy(j.v[0], x,  sizeof(int16_t) * (size_t)n);
    memcpy(j.v[1], y0, sizeof(int16_t) * (size_t)n);
    memcpy(j.v[2], y1, sizeof(int16_t) * (size_t)n);
    int rc = recipe3(&j);
    if (rc) return rc;
    memcpy(out, j.out, sizeof(int16_t) * (size_t)n);
    *oexp = j.oexp; *sat = j.sat;
    return 0;
}

/* Library entry: the existing two-operand OP_VEC_RES (seq_vec_res_vec.c's
 * recipe, unmodified), for the PP side of the comparison. */
int vec_res2(int n, const int16_t *x, int ex, const int16_t *e, int ee,
             int16_t *out, int *oexp, int *sat)
{
    static __thread job_t j;
    if (n > NMAX) return 3;
    j.n = n; j.ex = ex; j.ee = ee;
    memcpy(j.x, x, sizeof(int16_t) * (size_t)n);
    memcpy(j.e, e, sizeof(int16_t) * (size_t)n);
    recipe(&j);
    memcpy(out, j.out, sizeof(int16_t) * (size_t)n);
    *oexp = j.oexp; *sat = j.sat;
    return 0;
}

#ifndef SEQ_VEC_RES3_AS_LIB
static int nfail3 = 0;
static void bad3(const job3_t *j, const char *what, int i)
{
    fprintf(stderr, "ORACLE FAIL (%s) n=%d e=%d,%d,%d q=%d sh=%d oexp=%d elem %d\n",
            what, j->n, j->e[0], j->e[1], j->e[2], j->q, j->sh, j->oexp, i);
    nfail3++;
}

static void o1_real(const job3_t *j)
{
    int nclamped = 0;
    for (int o = 0; o < 3; o++) if (j->s[o] < 0) nclamped++;
    for (int i = 0; i < j->n; i++) {
        long double want = 0;
        for (int o = 0; o < 3; o++) want += ldexp2((long double)j->v[o][i], -j->e[o]);
        long double got = ldexp2((long double)j->out[i], -j->oexp);
        long double err = got - want; if (err < 0) err = -err;
        long double bound = nclamped * ldexp2(0.5L, -j->q) + ldexp2(0.5L, -j->oexp);
        if (j->sat) bound += ldexp2(1.0L, -j->oexp);
        if (err > bound) { bad3(j, "O1 real-valued", i); return; }
    }
}

static void o2_range(const job3_t *j)
{
    int64_t mx = 0;
    for (int i = 0; i < j->n; i++) { int64_t a = iabs64(j->out[i]); if (a > mx) mx = a; }
    if (j->sh == 0) {
        for (int i = 0; i < j->n; i++)
            if ((int64_t)j->out[i] != (int64_t)j->acc[i]) { bad3(j, "O2 sh=0 exact", i); return; }
    } else if (mx < ((int64_t)1 << KEEP) || mx > ((int64_t)1 << (MANT_W - 1))) {
        bad3(j, "O2 normalisation range", -1);
    }
}

static void o3_single_rounding(const job3_t *j)
{
    int nr = 0, qmax = j->e[0];
    for (int o = 0; o < 3; o++) { if (j->s[o] < 0) nr++; if (j->e[o] > qmax) qmax = j->e[o]; }
    if (nr > 1) return;                 /* two rounded operands: no single-rounding theorem */
    int qmin = j->e[0]; for (int o = 1; o < 3; o++) if (j->e[o] < qmin) qmin = j->e[o];
    if (qmax - qmin > 45) return;       /* exact sum does not fit int64 */
    for (int i = 0; i < j->n; i++) {
        int64_t full = 0;
        for (int o = 0; o < 3; o++) full += (int64_t)j->v[o][i] << (qmax - j->e[o]);
        if (round_half_up(full, qmax - j->q) != (int64_t)j->acc[i]) {
            bad3(j, "O3 single rounding", i); return;
        }
    }
}

static void o4_shift(const job3_t *j)
{
    static job3_t t;
    for (int k = -7; k <= 7; k += 14) {
        t = *j;
        for (int o = 0; o < 3; o++) t.e[o] = j->e[o] + k;
        if (recipe3(&t)) { bad3(j, "O4 overflow", -1); return; }
        if (t.oexp != j->oexp + k) { bad3(j, "O4 oexp", -1); return; }
        for (int i = 0; i < j->n; i++) if (t.out[i] != j->out[i]) { bad3(j, "O4 mantissa", i); return; }
    }
}

static void o5_clamp(const job3_t *j)
{
    int qmax = j->e[0], qmin = j->e[0];
    for (int o = 1; o < 3; o++) { if (j->e[o] > qmax) qmax = j->e[o]; if (j->e[o] < qmin) qmin = j->e[o]; }
    if (qmax - qmin <= 14) {   /* literal, not SHMAX3: the affordable spread for 3 operands */
        for (int i = 0; i < j->n; i++) {
            int64_t full = 0;
            for (int o = 0; o < 3; o++) full += (int64_t)j->v[o][i] << (qmax - j->e[o]);
            if (full != (int64_t)j->acc[i]) { bad3(j, "O5 exactness affordable, not taken", i); return; }
        }
    }
    int64_t fs = (int64_t)1 << (MANT_W - 1);
    if (3 * (fs << SHMAX3) > (int64_t)INT32_MAX + 1 || 3 * (fs << (SHMAX3 + 1)) <= INT32_MAX)
        bad3(j, "O5 SHMAX3 is not the largest safe 3-operand shift", -1);
}

static void o6_round_dir(const job3_t *j)
{
    if (j->sh == 0) return;
    int64_t half = (int64_t)1 << (j->sh - 1);
    for (int i = 0; i < j->n; i++) {
        if (j->out[i] == 32767 || j->out[i] == -32768) continue;
        int64_t d = (int64_t)j->acc[i] - ((int64_t)j->out[i] << j->sh);
        if (d < -half || d >= half) { bad3(j, "O6 rounding direction", i); return; }
    }
}

static void o7_vs_two_operand(const job3_t *j)
{
    if (j->e[0] - j->e[1] > 14 || j->e[1] - j->e[0] > 14) return;
    static job3_t t; static job_t u;
    t = *j;
    for (int i = 0; i < j->n; i++) t.v[2][i] = 0;
    t.e[2] = j->e[0];
    if (recipe3(&t)) { bad3(j, "O7 overflow", -1); return; }
    u.n = j->n; u.ex = j->e[0]; u.ee = j->e[1];
    memcpy(u.x, j->v[0], sizeof(int16_t) * (size_t)j->n);
    memcpy(u.e, j->v[1], sizeof(int16_t) * (size_t)j->n);
    recipe(&u);
    if (u.oexp != t.oexp) { bad3(j, "O7 oexp vs VEC_RES", -1); return; }
    for (int i = 0; i < j->n; i++) if (u.out[i] != t.out[i]) { bad3(j, "O7 vs VEC_RES", i); return; }
}

static void o8_order(const job3_t *j)
{
    static const int perm[6][3] = {{0,1,2},{0,2,1},{1,0,2},{1,2,0},{2,0,1},{2,1,0}};
    static job3_t t;
    for (int p = 1; p < 6; p++) {
        t.n = j->n;
        for (int o = 0; o < 3; o++) {
            t.e[o] = j->e[perm[p][o]];
            memcpy(t.v[o], j->v[perm[p][o]], sizeof(int16_t) * (size_t)j->n);
        }
        if (recipe3(&t)) { bad3(j, "O8 overflow", -1); return; }
        if (t.oexp != j->oexp) { bad3(j, "O8 oexp order", -1); return; }
        for (int i = 0; i < j->n; i++) if (t.out[i] != j->out[i]) { bad3(j, "O8 order", i); return; }
    }
}

static int main_legacy(int argc, char **argv)
{
    int ncase = argc > 1 ? atoi(argv[1]) : 400;
    rs = (uint64_t)(argc > 2 ? atoi(argv[2]) : 12345) * 2654435761u + 1;
    static job3_t j;
    int cov_sh0 = 0, cov_shpos = 0, cov_clamp = 0, cov_two_rounded = 0, cov_sat = 0, cov_full = 0;
    for (int c = 0; c < ncase; c++) {
        memset(&j, 0, sizeof j);
        int mode = 3;
        switch (c) {
        case 0: j.n = 8;  j.e[0] = j.e[1] = j.e[2] = 12; mode = -1; break;             /* zero */
        case 1: j.n = 16; j.e[0] = j.e[1] = j.e[2] = 12; mode = 1; break;              /* sh = 0 */
        case 2: j.n = 64; j.e[0] = 12; j.e[1] = 12 - 14; j.e[2] = 12 - 14; mode = 2; break; /* full scale at the clamp */
        case 3: j.n = 64; j.e[0] = 12; j.e[1] = 12 - 15; j.e[2] = 12; break;           /* one clamped */
        case 4: j.n = 64; j.e[0] = 40; j.e[1] = 30; j.e[2] = 8; break;                 /* two clamped */
        case 5: j.n = 8;  j.e[0] = 12; j.e[1] = 11; j.e[2] = 11; mode = -1;            /* saturation */
                j.v[0][3] = 32767; j.v[1][3] = 8192; j.v[2][3] = 8192; break;
        case 6: j.n = 5120; j.e[0] = 6; j.e[1] = 9; j.e[2] = 9; break;                 /* the real job */
        default:
            j.n = (int)(rnd() % 300u) + 1;
            j.e[0] = (int)(rnd() % 41u);
            j.e[1] = j.e[0] + (int)(rnd() % 41u) - 20;
            j.e[2] = j.e[0] + (int)(rnd() % 41u) - 20;
            mode = (int)(rnd() % 4u);
            break;
        }
        if (mode >= 0) for (int o = 0; o < 3; o++) for (int i = 0; i < j.n; i++) j.v[o][i] = rnd_mant(mode);
        if (c == 5) { /* acc = 32767 + 2*16384 = 65535 at q 12: sh 1, rounds to 32768, clamps */ }
        if (recipe3(&j)) { fprintf(stderr, "case %d: accumulator overflow (clamp defect)\n", c); nfail3++; continue; }
        o1_real(&j); o2_range(&j); o3_single_rounding(&j); o4_shift(&j);
        o5_clamp(&j); o6_round_dir(&j); o7_vs_two_operand(&j); o8_order(&j);
        int nr = 0; for (int o = 0; o < 3; o++) nr += (j.s[o] < 0);
        cov_sh0 += (j.sh == 0); cov_shpos += (j.sh > 0); cov_sat += j.sat;
        cov_clamp += (nr > 0); cov_two_rounded += (nr > 1); cov_full += (c == 2);
    }
    fprintf(stderr, "seq_vec_res3_vec: %d cases; coverage sh=0 %d sh>0 %d sat %d clamp %d "
            "two-rounded %d full-scale-at-clamp %d\n",
            ncase, cov_sh0, cov_shpos, cov_sat, cov_clamp, cov_two_rounded, cov_full);
    if (nfail3) { fprintf(stderr, "seq_vec_res3_vec: %d ORACLE FAILURES\n", nfail3); return 1; }
    if (!cov_sh0 || !cov_shpos || !cov_sat || !cov_clamp || !cov_two_rounded || !cov_full) {
        fprintf(stderr, "seq_vec_res3_vec: COVERAGE HOLE\n"); return 1;
    }
    fprintf(stderr, "seq_vec_res3_vec: 8 oracles clean\n");
    printf("RES3_PASS\n");
    return 0;
}
/* ===================================================================== FILE MODE
 * `seq_vec_res3_vec <out.txt> [ncase] [seed]` writes the vector file
 * sim/tb_seq_vec_res3.vhd reads (TP phase 1, plan 2026-12-03-jc-tp-phase1 Task 1).
 * The numeric CLI above is unchanged (ref/tp27b/mutants.sh uses it).
 *
 * The file MIXES three-operand jobs (`three` = 1, golden = recipe3) and two-operand
 * jobs (`three` = 0, golden = seq_vec_res_vec.c's recipe, the unmodified VEC_RES), because
 * the RTL unit built with RES3 must run BOTH: every residual add of a TP program is
 * three-operand, and a two-operand job on a RES3 unit must stay bit-identical to the
 * old unit (SHMAX 15, not 14).  On a two-operand job the y1 line is JUNK, not zeros, so a
 * unit that reads y1 when it should not is caught.
 *
 *   header: ncase MANT_W ACC_W SHMAX3 KEEP
 *   case:   c three n ex e0 e1 oexp sat sh      (e1 = ex on a two-operand job)
 *           x line, y0 line, y1 line, out line
 *
 * Every oracle of both recipes runs on every case it applies to; a failure exits 1.
 * Deterministic corners come FIRST so a shrinking ncase keeps them; each is there because
 * a named RTL mutation survives without it (sim/mutate_tp1.sh). */
static int16_t junk_mant(void) { return (int16_t)((int32_t)(rnd() % 65536u) - 32768); }

static int main_file(const char *out, int ncase, unsigned seed)
{
    rs = (uint64_t)seed * 2654435761u + 1;
    FILE *f = fopen(out, "w");
    if (!f) { perror(out); return 2; }
    if (ncase < 24) ncase = 24;
    fprintf(f, "%d %d %d %d %d\n", ncase, MANT_W, ACC_W, SHMAX3, KEEP);
    static job3_t j;
    static job_t u;
    int cov_sh0 = 0, cov_shpos = 0, cov_sat = 0, cov_clamp = 0, cov_two_rounded = 0;
    int cov_ovf_corner = 0, cov_two = 0, cov_two_clamp15 = 0, cov_partial = 0, cov_zero = 0;
    int cov_align_vis[3] = {0, 0, 0}, cov_deep[3] = {0, 0, 0};
    for (int c = 0; c < ncase; c++) {
        memset(&j, 0, sizeof j);
        int mode = 3, three = 1, vis = -1, deep = -1;
        switch (c) {
        case 0:  j.n = 8;  j.e[0] = j.e[1] = j.e[2] = 12; mode = -1; break;          /* zero */
        case 1:  j.n = 16; j.e[0] = j.e[1] = j.e[2] = 12; mode = 1; break;           /* sh = 0 */
        case 2:  j.n = 64; j.e[0] = 12; j.e[1] = j.e[2] = 12 - 14; mode = 2; break;  /* full scale at the clamp */
        case 3:  j.n = 64; j.e[0] = 12; j.e[1] = 12 - 15; j.e[2] = 12; break;        /* one clamped */
        case 4:  j.n = 64; j.e[0] = 40; j.e[1] = 30; j.e[2] = 8; break;              /* two clamped */
        case 5:  j.n = 8;  j.e[0] = 12; j.e[1] = 11; j.e[2] = 11; mode = -1;         /* saturation */
                 j.v[0][3] = 32767; j.v[1][3] = 8192; j.v[2][3] = 8192; break;
        case 6:  j.n = 5120; j.e[0] = 6; j.e[1] = 9; j.e[2] = 9; break;              /* the real job */
        /* THE SHMAX 15 OVERFLOW.  Spread exactly 15 with BOTH low-exponent operands at full
         * scale and the same sign: SHMAX3 = 14 aligns them by 14 (2 * 32767 * 2^14 fits);
         * a unit clamped at 15 shifts them by 15 and the 32-bit sum wraps.  Without this
         * case the SHMAX 15 mutant SURVIVES: at spread 14 both clamps pick the same grid. */
        case 7:  j.n = 32; j.e[0] = 12; j.e[1] = j.e[2] = 12 - 15; mode = -1;
                 for (int i = 0; i < j.n; i++) { j.v[0][i] = rnd_mant(3); j.v[1][i] = 32767; j.v[2][i] = 32767; }
                 break;
        case 8:  j.n = 32; j.e[0] = 12 - 15; j.e[1] = 12; j.e[2] = 12 - 15; mode = -1;
                 for (int i = 0; i < j.n; i++) { j.v[1][i] = rnd_mant(3); j.v[0][i] = -32768; j.v[2][i] = -32768; }
                 break;
        /* ALIGNMENT ROUNDING MADE VISIBLE, once per operand position: the other two are
         * zero, the operand's exponent is 15 above theirs, so it is right-shifted by exactly
         * 1 (q = min + 14) and sh = 0: an odd mantissa rounds up where a floor would not.
         * (seq_vec_res_vec.c cases 9/10, the N2 lesson, per operand.) */
        case 9: case 10: case 11:
                 vis = c - 9; j.n = 16; mode = -1;
                 for (int o = 0; o < 3; o++) j.e[o] = 12;
                 j.e[vis] = 12 + 15;
                 for (int i = 0; i < 16; i++) j.v[vis][i] = (int16_t)((i & 1) ? -(2*i*37 + 1) : (2*i*37 + 1));
                 break;
        /* THE DEEP CLAMP'S ROUNDING MADE VISIBLE, per operand: exponent 31 above the
         * others (zero), right shift 17 where every int16 rounds to 0; a shifter clamped
         * one notch early returns +-1.  (seq_vec_res_vec.c cases 13/14, the N4 lesson.) */
        case 12: case 13: case 14:
                 deep = c - 12; j.n = 16; mode = -1;
                 for (int o = 0; o < 3; o++) j.e[o] = 12;
                 j.e[deep] = 12 + 31;
                 for (int i = 0; i < 16; i++)
                     j.v[deep][i] = (int16_t)((i & 1) ? -(16384 + i*97) : (16384 + i*97));
                 break;
        case 15: j.n = 64; j.e[0] = 20; j.e[1] = 18; j.e[2] = 4; break;              /* y1 dominant */
        case 16: j.n = 20; j.e[0] = 12; j.e[1] = 11; j.e[2] = 13; break;             /* n mod 8 */
        case 17: j.n = 1;  j.e[0] = 0; j.e[1] = 31; j.e[2] = 7; break;               /* n = 1 */
        /* TWO-OPERAND JOBS ON THE RES3 UNIT. */
        case 18: three = 0; j.n = 16; j.e[0] = j.e[1] = 12; mode = 1; break;
        /* spread 15 on a two-operand job: SHMAX 15 keeps it EXACT (q = max), x odd, e zero,
         * sh = 0, so a unit that applied SHMAX3 = 14 to a two-operand job would halve x. */
        case 19: three = 0; j.n = 16; j.e[0] = 12 + 15; j.e[1] = 12; mode = -1;
                 for (int i = 0; i < 16; i++) j.v[0][i] = (int16_t)((i & 1) ? -(2*i*41 + 1) : (2*i*41 + 1));
                 break;
        case 20: three = 0; j.n = 24; j.e[0] = 70; j.e[1] = 10; break;               /* deep clamp */
        case 21: three = 0; j.n = 5120; j.e[0] = 6; j.e[1] = 9; break;               /* the real PP job */
        case 22: three = 0; j.n = 8; j.e[0] = 12; j.e[1] = 11; mode = -1;            /* 2-op saturation */
                 j.v[0][3] = 32767; j.v[1][3] = 16384; break;
        case 23: j.n = 5120; j.e[0] = 7; j.e[1] = 7; j.e[2] = 8; mode = 0; break;    /* full-range wrap */
        default:
            j.n = (int)(rnd() % 300u) + 1;
            j.e[0] = (int)(rnd() % 41u);
            j.e[1] = j.e[0] + (int)(rnd() % 41u) - 20;
            j.e[2] = j.e[0] + (int)(rnd() % 41u) - 20;
            mode = (int)(rnd() % 4u);
            three = (c % 4) != 0;
            break;
        }
        if (mode >= 0) for (int o = 0; o < 3; o++) for (int i = 0; i < j.n; i++) j.v[o][i] = rnd_mant(mode);
        int oexp, sat, sh;
        int16_t *gold;
        if (three) {
            if (recipe3(&j)) { fprintf(stderr, "case %d: accumulator overflow (clamp defect)\n", c); nfail3++; continue; }
            o1_real(&j); o2_range(&j); o3_single_rounding(&j); o4_shift(&j);
            o5_clamp(&j); o6_round_dir(&j); o7_vs_two_operand(&j); o8_order(&j);
            oexp = j.oexp; sat = j.sat; sh = j.sh; gold = j.out;
            int nr = 0; for (int o = 0; o < 3; o++) nr += (j.s[o] < 0);
            cov_clamp += (nr > 0); cov_two_rounded += (nr > 1);
            cov_ovf_corner += (c == 7 || c == 8);
            cov_zero += (j.p == 0);
        } else {
            j.e[2] = j.e[0];
            for (int i = 0; i < j.n; i++) j.v[2][i] = junk_mant();   /* must be IGNORED */
            memset(&u, 0, sizeof u);
            u.n = j.n; u.ex = j.e[0]; u.ee = j.e[1];
            memcpy(u.x, j.v[0], sizeof(int16_t) * (size_t)j.n);
            memcpy(u.e, j.v[1], sizeof(int16_t) * (size_t)j.n);
            recipe(&u);
            oracle_real(&u); oracle_range(&u); oracle_wide(&u);
            oracle_clamp(&u); oracle_round_dir(&u); oracle_shift_invariant(&u);
            oexp = u.oexp; sat = u.sat; sh = u.sh; gold = u.out;
            cov_two++;
            cov_two_clamp15 += (c == 19 && u.sh == 0 && u.oexp == 12 + 15);
            cov_zero += (u.p == 0);
        }
        if (vis >= 0)  cov_align_vis[vis] += (sh == 0);
        if (deep >= 0) cov_deep[deep] += (sh == 0);
        cov_sh0 += (sh == 0); cov_shpos += (sh > 0); cov_sat += sat;
        cov_partial += ((j.n % 8) != 0);
        fprintf(f, "%d %d %d %d %d %d %d %d %d\n", c, three, j.n, j.e[0], j.e[1], j.e[2], oexp, sat, sh);
        for (int o = 0; o < 3; o++) {
            for (int i = 0; i < j.n; i++) fprintf(f, "%d ", j.v[o][i]);
            fputc('\n', f);
        }
        for (int i = 0; i < j.n; i++) fprintf(f, "%d ", gold[i]);
        fputc('\n', f);
    }
    fclose(f);
    fprintf(stderr, "seq_vec_res3_vec: %d cases to %s; coverage sh=0 %d sh>0 %d sat %d clamp %d "
            "two-rounded %d shmax15-corner %d two-operand %d two-op-spread15-exact %d n%%8 %d zero %d "
            "align-visible %d/%d/%d deep-clamp %d/%d/%d\n",
            ncase, out, cov_sh0, cov_shpos, cov_sat, cov_clamp, cov_two_rounded, cov_ovf_corner,
            cov_two, cov_two_clamp15, cov_partial, cov_zero, cov_align_vis[0], cov_align_vis[1],
            cov_align_vis[2], cov_deep[0], cov_deep[1], cov_deep[2]);
    if (nfail3 || nfail) {
        fprintf(stderr, "seq_vec_res3_vec: %d + %d ORACLE FAILURES\n", nfail3, nfail);
        return 1;
    }
    if (!cov_sh0 || !cov_shpos || !cov_sat || !cov_clamp || !cov_two_rounded || !cov_ovf_corner
        || !cov_two || !cov_two_clamp15 || !cov_partial || !cov_zero
        || !cov_align_vis[0] || !cov_align_vis[1] || !cov_align_vis[2]
        || !cov_deep[0] || !cov_deep[1] || !cov_deep[2]) {
        fprintf(stderr, "seq_vec_res3_vec: COVERAGE HOLE\n");
        return 1;
    }
    fprintf(stderr, "seq_vec_res3_vec: file mode, 8 + 6 oracles clean\n");
    return 0;
}

/* CHECK MODE (TP phase 1 Task 10): `seq_vec_res3_vec --check <capture.txt> [min_three]`.
 * The capture is in the vector-file format above, written by a bench that observed every
 * residual add of a run (sim/tb_llama_top.vhd TP_CAPTURE): the operands and exponents as the
 * design saw them, and the design's output and output exponent in the "gold" slot.  sat and
 * sh are -1 when the bench could not observe them.  Each case is recomputed here (vec_res3
 * for three = 1, vec_res2 for three = 0) and compared bit for bit.  A capture with fewer than
 * `min_three` three-operand cases (default 1) FAILS, so an empty or two-operand-only capture
 * cannot pass as a VEC_RES3 check.  Exit 0 = every case matches. */
static int main_check(const char *fn, int min_three)
{
    FILE *f = fopen(fn, "r");
    if (!f) { fprintf(stderr, "RES3_CHECK cannot open %s\n", fn); return 2; }
    int ncase, mw, aw, sm, kp;
    if (fscanf(f, "%d %d %d %d %d", &ncase, &mw, &aw, &sm, &kp) != 5) {
        fprintf(stderr, "RES3_CHECK bad header\n"); return 2;
    }
    if (mw != MANT_W || aw != ACC_W || sm != SHMAX3 || kp != KEEP) {
        fprintf(stderr, "RES3_CHECK header %d %d %d %d disagrees with this build %d %d %d %d\n",
                mw, aw, sm, kp, MANT_W, ACC_W, SHMAX3, KEEP);
        return 2;
    }
    static int16_t v[3][NMAX], got[NMAX], want[NMAX];
    int nbad = 0, n3 = 0, n2 = 0;
    for (int k = 0; k < ncase; k++) {
        int c, three, n, e0, e1, e2, oexp, sat, sh;
        if (fscanf(f, "%d %d %d %d %d %d %d %d %d", &c, &three, &n, &e0, &e1, &e2, &oexp,
                   &sat, &sh) != 9 || n < 1 || n > NMAX) {
            fprintf(stderr, "RES3_CHECK case %d: bad record\n", k); fclose(f); return 2;
        }
        for (int o = 0; o < 3; o++)
            for (int i = 0; i < n; i++) { int t; if (fscanf(f, "%d", &t) != 1) return 2; v[o][i] = (int16_t)t; }
        for (int i = 0; i < n; i++) { int t; if (fscanf(f, "%d", &t) != 1) return 2; got[i] = (int16_t)t; }
        int woexp = 0, wsat = 0, rc;
        if (three) { rc = vec_res3(n, v[0], e0, v[1], e1, v[2], e2, want, &woexp, &wsat); n3++; }
        else       { rc = vec_res2(n, v[0], e0, v[1], e1, want, &woexp, &wsat); n2++; }
        int nd = 0, first = -1;
        for (int i = 0; i < n; i++) if (got[i] != want[i]) { if (first < 0) first = i; nd++; }
        int bad = rc || nd || woexp != oexp || (sat >= 0 && sat != wsat);
        if (bad) {
            nbad++;
            if (nbad <= 20)
                fprintf(stderr, "RES3_CHECK case %d (tag %d, three %d, n %d, e %d %d %d): oexp %d want %d, "
                        "%d elements differ (first %d: %d want %d), rc %d\n", k, c, three, n, e0, e1, e2,
                        oexp, woexp, nd, first, first >= 0 ? got[first] : 0,
                        first >= 0 ? want[first] : 0, rc);
        }
    }
    fclose(f);
    int ok = (nbad == 0 && n3 >= min_three);
    printf("RES3_CHECK_%s %d cases (%d three-operand, %d two-operand), %d wrong%s\n",
           ok ? "PASS" : "FAIL", ncase, n3, n2, nbad,
           n3 < min_three ? ", too few three-operand cases" : "");
    return ok ? 0 : 1;
}

int main(int argc, char **argv)
{
    if (argc > 2 && strcmp(argv[1], "--check") == 0)
        return main_check(argv[2], argc > 3 ? atoi(argv[3]) : 1);
    /* A first argument that is not a plain number is the vector file (file mode). */
    if (argc > 1 && strspn(argv[1], "0123456789") != strlen(argv[1]))
        return main_file(argv[1], argc > 2 ? atoi(argv[2]) : 64,
                         (unsigned)(argc > 3 ? atoi(argv[3]) : 20261203));
    return main_legacy(argc, argv);
}
#endif
