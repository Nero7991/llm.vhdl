/* server/tests/jc_sim_loop.h -- a C model of rtl/tok_loop.vhd's host-visible behaviour, for
 * jc_sim_broker --loop (plan 2026-11-04 Task 7). It drives the simulated seam through the
 * same transport the broker serves, with the write sequence of tok_loop_fsm (which Task 2
 * pinned to run_prompt's), so tools/jc/jc_loop.py can be tested against run_prompt's ids
 * without hardware. Not an oracle for the RTL: the GHDL benches are. NO HARDWARE. */
#ifndef JC_SIM_LOOP_H
#define JC_SIM_LOOP_H
#include <stdint.h>
#include "../fk33_transport.h"

#define JC_LOOP_BASE 0x20000u
#define JC_LOOP_SPAN 0x10000u

typedef struct jc_loop jc_loop;
jc_loop *jc_loop_new(fk33_transport *t, unsigned n_embd);
int  jc_loop_rd(jc_loop *L, uint32_t off, uint32_t *v);    /* off inside the loop window */
int  jc_loop_wr(jc_loop *L, uint32_t off, uint32_t v);
int  jc_loop_owns_seam(const jc_loop *L);                   /* host seam access is refused */
void jc_loop_tick(jc_loop *L);                              /* run until blocked */
void jc_loop_pair(jc_loop *a, jc_loop *b);                  /* a's frames go to b */
void jc_loop_drop(jc_loop *a, unsigned long nth);           /* corrupt a's nth frame (1-based) */
void jc_loop_drop_every(jc_loop *a, unsigned long k);       /* corrupt every kth frame a sends, resends included */
void jc_loop_down_every(jc_loop *b, unsigned long k);       /* b: a link-down after every kth good frame, nothing lost */
void jc_loop_swallow_every(jc_loop *a, unsigned long k);    /* every kth frame a sends is lost to a link-down */
void jc_loop_lose_silent(jc_loop *a, unsigned long nth);    /* a's nth frame is lost, no counter moves */
void jc_loop_fail_at(jc_loop *L, uint32_t pos, uint32_t reason); /* stop with reason at pos */
/* the lane's GT PLL is unlocked (2026-12-03) until an Aurora reset through LINK_CTRL; `stuck`:
 * the reset never brings it back; `slow`: LINK_STATUS reads down that many more times after it */
void jc_loop_link_dead(jc_loop *L, int stuck, unsigned long slow);
/* the gather (2026-12-02): CAPS shows HAS_GATHER; ROW_SRC 0 serves pl_embed_mv4i rows from MV4I,
 * but only while EMB_BASE (0x0A0/0x0A4) equals BASE, else GATHER_ERR. Returns 0 or -1. */
int  jc_loop_gather(jc_loop *L, const char *mv4i, uint64_t base);
#endif
