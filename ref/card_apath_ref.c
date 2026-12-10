/* ref/card_apath_ref.c -- tensor synthesis and the VALUE ORACLE for the card A path bench
 * (sim/capath/tb_card_apath.vhd, docs/2026-12-10_card-apath-bench.md).
 *
 * Two modes, both over ref/matvec_int4.c, the project's bit-exact reference for subsystem A:
 *
 *   pack OUT.mv4i M K W_EXP OUT_SHIFT SEED [CB]
 *        Writes one tensor at the card geometry (ROWS_IF 48, AXI_DW 256: 24 weight and 3
 *        scale sub-regions) with the IQ4_NL codebook (CB 0, the default) or IQ4_NL negated
 *        entry by entry (CB 1: a second legal codebook, so a bench can run jobs whose
 *        codebooks differ; docs/2026-12-10_a-prefetch.md), codebook indices and block scales
 *        from an LCG seeded by SEED.  The bytes are pack_geom()'s, the packer the reference's own
 *        self-test uses, so the file is the 6.4/6.5a layout the RTL reads.
 *
 *   mv JOBS.txt OUT.txt
 *        One job per line:  PATH X_EXP N_ROWS N_COLS OUT_MODE x0 x1 ... x(N_COLS-1)
 *        One result per line: N_ROWS Y_EXP SAT v0 v1 ... v(N_ROWS-1)
 *        where v is the BFP mantissa (out_mode 0), the s32 (1) or the s48 accumulator (2),
 *        computed by mv4i_matvec() reading the file through get_widx()/get_scale(), i.e. the
 *        reference's own path through the bytes and not the sub-region dump the bench serves.
 *
 * The x vectors and the program come from sim/capath/gen_capath.py; nothing here knows the
 * program.  No -DNDEBUG: matvec_int4.c #errors under it (every width bound is an assert).
 *
 *   cc -O2 -w -I ref -o card_apath_ref ref/card_apath_ref.c -lm
 */
#define main mv4i_selftest_main
#include "matvec_int4.c"
#undef main

static uint32_t lcg;
static uint32_t lrnd(void) { lcg = lcg * 1103515245u + 12345u; return lcg >> 8; }

static uint8_t *slurp_file(const char *path, size_t *len_out)
{
    FILE *fp = fopen(path, "rb");
    if (!fp) return NULL;
    fseek(fp, 0, SEEK_END);
    long n = ftell(fp);
    rewind(fp);
    uint8_t *buf = malloc((size_t)n);
    if (!buf || fread(buf, 1, (size_t)n, fp) != (size_t)n) { fclose(fp); free(buf); return NULL; }
    fclose(fp);
    *len_out = (size_t)n;
    return buf;
}

static int do_pack(int argc, char **argv)
{
    if (argc != 8 && argc != 9) { fprintf(stderr, "pack OUT M K W_EXP OUT_SHIFT SEED [CB]\n"); return 2; }
    int8_t cbt[16];
    int alt = argc == 9 ? atoi(argv[8]) : 0;
    for (int i = 0; i < 16; i++) cbt[i] = alt ? (int8_t)(-IQ4_NL[i]) : IQ4_NL[i];
    const char *out = argv[2];
    int M = atoi(argv[3]), K = atoi(argv[4]), w_exp = atoi(argv[5]), osh = atoi(argv[6]);
    lcg = (uint32_t)strtoul(argv[7], NULL, 0);
    int NB = (K + MV4I_BLOCK - 1) / MV4I_BLOCK;
    uint8_t *idx = malloc((size_t)M * K);
    uint16_t *scl = malloc(sizeof(uint16_t) * (size_t)M * NB);
    for (size_t i = 0; i < (size_t)M * K; i++) idx[i] = (uint8_t)(lrnd() & 15);
    /* scales 1..32767: uint15, MSB clear (7.4) */
    for (size_t i = 0; i < (size_t)M * NB; i++) scl[i] = (uint16_t)(1 + lrnd() % 32767);
    size_t len;
    uint8_t *img = pack_geom(M, K, 48, 256, w_exp, osh, cbt, idx, scl, &len);
    mv4i_file f;
    if (mv4i_parse(&f, img, len) != 0) { fprintf(stderr, "pack: own file does not parse\n"); return 3; }
    FILE *fp = fopen(out, "wb");
    if (!fp || fwrite(img, 1, len, fp) != len) { fprintf(stderr, "pack: write %s\n", out); return 3; }
    fclose(fp);
    return 0;
}

static int do_mv(int argc, char **argv)
{
    if (argc != 4) { fprintf(stderr, "mv JOBS OUT\n"); return 2; }
    FILE *in = fopen(argv[2], "r"), *out = fopen(argv[3], "w");
    if (!in || !out) { fprintf(stderr, "mv: open\n"); return 2; }
    char path[4096];
    int x_exp, n_rows, n_cols, mode, njob = 0;
    while (fscanf(in, "%4095s %d %d %d %d", path, &x_exp, &n_rows, &n_cols, &mode) == 5) {
        int16_t *x = malloc(sizeof(int16_t) * (size_t)n_cols);
        for (int k = 0; k < n_cols; k++) {
            int v;
            if (fscanf(in, "%d", &v) != 1) { fprintf(stderr, "mv: short x, job %d\n", njob); return 4; }
            x[k] = (int16_t)v;
        }
        size_t len;
        uint8_t *img = slurp_file(path, &len);
        mv4i_file f;
        if (!img || mv4i_parse(&f, img, len) != 0) { fprintf(stderr, "mv: %s\n", path); return 4; }
        mv4i_result r = { malloc(4 * (size_t)n_rows), malloc(8 * (size_t)n_rows),
                          malloc(2 * (size_t)n_rows), 0, 0, 0, 0 };
        int rc = mv4i_matvec(&f, x, x_exp, n_rows, n_cols, mode, &r);
        if (rc) { fprintf(stderr, "mv: job %d refused %d\n", njob, rc); return 5; }
        fprintf(out, "%d %d %d", n_rows, r.y_exp, r.sat_event);
        for (int i = 0; i < n_rows; i++) {
            long long v = mode == MV4I_MODE_BFP ? r.y_mant[i]
                        : mode == MV4I_MODE_RAW ? r.y_data[i] : r.y_acc[i];
            fprintf(out, " %lld", v);
        }
        fprintf(out, "\n");
        free(x); free(img); free(r.y_data); free(r.y_acc); free(r.y_mant);
        njob++;
    }
    fclose(in); fclose(out);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc >= 2 && !strcmp(argv[1], "pack")) return do_pack(argc, argv);
    if (argc >= 2 && !strcmp(argv[1], "mv")) return do_mv(argc, argv);
    fprintf(stderr, "usage: card_apath_ref pack|mv ...\n");
    return 2;
}
