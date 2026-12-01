/* ref/gdn_block_vec_h6.c -- ref/gdn_block_vec.c under the name sim/regress.sh's vector
 * machinery looks up for gdn_block_vec_h6.txt: 2 key heads, 6 value heads, DIM 128 (three
 * groups of two value heads: G = 2 is a multiple of KEY_HEADS, ruling R19), 2 tokens, 2
 * layers.  Plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 9. */
#include "gdn_block_vec.c"
