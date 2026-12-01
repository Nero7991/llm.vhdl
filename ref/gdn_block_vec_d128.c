/* ref/gdn_block_vec_d128.c -- ref/gdn_block_vec.c under the name sim/regress.sh's vector
 * machinery looks up for gdn_block_vec_d128.txt (stem -> ref/<stem>.c).  The same program,
 * the same argv; the shape is pinned by that file's tb_vector_args row (2 4 128 2 2 mod:
 * DIM 128, the card's head dim, so 16 recurrence lanes give the card's NB = 8).  Plan
 * docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 2. */
#include "gdn_block_vec.c"
