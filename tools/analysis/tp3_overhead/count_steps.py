# Count the per-token program steps per die: TP phase 3 die 0/1 vs PP blocks 0-32 / 33-63.
# Offline: calls tools/gen_layer_program.build_plan only (no files written).
import sys, collections
sys.path.insert(0, sys.argv[1] + "/tools")
import gen_layer_program as G
def summary(name, steps):
    c = collections.Counter(); rows = collections.Counter(); cols = collections.Counter()
    tp = 0
    for st in steps:
        op = {G.OP_A_JOB:'A', G.OP_B_JOB:'B', G.OP_C_JOB:'C', G.OP_END_TOKEN:'END'}.get(st.opcode, None)
        if op is None:
            op = [k for k in dir(G) if k.startswith('OP_') and getattr(G,k)==st.opcode][0]
        if op == 'A':
            t = (st.tensor or '?').split('.')
            t = t[2] if len(t) > 2 and t[0]=='blk' else t[0]
            op = 'A:' + t
            rows[op] += st.n_rows; cols[op] = st.n_cols
        if st.flags & G.FLG_TP: tp += 1
        c[op] += 1
    print("==", name, "steps", len(steps), "FLG_TP steps", tp)
    for k in sorted(c): print("  %-28s %5d  rows_sum %9d  cols %6s" % (k, c[k], rows.get(k,0), cols.get(k,'')))
s27 = G.QWEN38_27B; s2 = G.QWEN38_27B_TP2
lmw = G.lmhead_windows(s27); lmw2 = G.lmhead_windows(s2)
summary("PP die A blocks 0-32", G.build_plan(s27, lm_windows=lmw, blocks=(0,32), lmhead=False))
summary("PP die B blocks 33-63 + LM", G.build_plan(s27, lm_windows=lmw, blocks=(33,63), lmhead=True))
for d in (0,1):
    summary("TP3 die %d" % d, G.build_plan(s2, lm_windows=lmw2, tp_die=d))
