/* ref/tp27b/tp_res.c -- VEC_RES (two operands, ref/seq_vec_res_vec.c unmodified
 * recipe) and VEC_RES3 (ref/seq_vec_res3_vec.c) as library entries for the TP
 * reference.  A separate translation unit from tp_mv.c because matvec_int4.c
 * #defines floor_shr, which seq_vec_res_vec.c defines as a function. */
#define SEQ_VEC_RES3_AS_LIB
#include "../seq_vec_res3_vec.c"
