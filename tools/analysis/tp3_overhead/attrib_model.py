# Per-class attribution, TP phase 3 die vs PP N2, at a given position.
# Constants: docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md section 2 and appendix A
# (N2 lever state: norm wide 3,309; no y drain; N1 adapters B 2,070 / C 2,440; B movers hide ld/sv).
# Step counts: tools/gen_layer_program.build_plan (count_steps.py, this dir).
import math, sys
POS = int(sys.argv[1]) if len(sys.argv) > 1 else 500
A_FIX, A_RATE = 153.7, 4818.6
H, FF = 5120, 17408
NORM, RES, SWG_FULL = 3309, 1317, 8747
def a_win(R, C): return A_FIX + R * C / A_RATE
def a_ctl(R, C, xkeep): return (2 if xkeep else math.ceil(C / 8) + 4) + max(math.ceil(R / 48), math.ceil(C / 32)) + 129
def bjob(k):   # N2: movers hide load and save; run, seq, adapter, remainder
    return 45724 / k + 1609 + 2070 / k + 870
def cjob(k, pos):
    base = (105324 - 18050) if k == 1 else (84827 + 2440) / 2
    return base + pos * (547.5 if k == 1 else 274)
def blocks(k, gdn, att, pos, lm_rows, lm_jobs, norms, res, swg):
    t = dict(A_win=0.0, A_ctl=0.0, norm=0.0, res=0.0, swg=0.0, B=0.0, C_fixed=0.0, C_pos=0.0)
    def job(R, C, xk):
        t['A_win'] += a_win(R, C); t['A_ctl'] += a_ctl(R, C, xk)
    for _ in range(gdn):
        job(2048 // k, H, False); job(2048 // k, H, True); job(6144 // k, H, True); job(6144 // k, H, True)
        job(48 // k, H, True); job(48 // k, H, True)
        t['B'] += bjob(k); job(H, 6144 // k, False)
        job(FF // k, H, False); job(FF // k, H, True); job(H, FF // k, False)
    for _ in range(att):
        job(12288 // k, H, False); job(1024 // k, H, True); job(1024 // k, H, True)
        c = cjob(k, 0); t['C_fixed'] += c; t['C_pos'] += cjob(k, POS) - c
        job(H, 6144 // k, False)
        job(FF // k, H, False); job(FF // k, H, True); job(H, FF // k, False)
    for _ in range(lm_jobs):
        job(lm_rows / lm_jobs, H, True)
    t['norm'] = norms * NORM; t['res'] = res * RES; t['swg'] = swg * SWG_FULL / k
    return t
ppA = blocks(1, 25, 8, POS, 0, 0, 66, 66, 33)
ppB = blocks(1, 23, 8, POS, 248320, 15, 63, 62, 31)
tp0 = blocks(2, 48, 16, POS, 120960, 7, 129, 128, 64)
tp1 = blocks(2, 48, 16, POS, 127360, 8, 129, 128, 64)
keys = list(ppA)
print("position", POS)
print("%-9s %10s %10s %10s %10s %10s %10s" % ("class", "PP_A", "PP_B", "PP_sum/2", "TP_die0", "TP_die1", "TP0-PP/2"))
for kk in keys:
    s = (ppA[kk] + ppB[kk]) / 2
    print("%-9s %10.0f %10.0f %10.0f %10.0f %10.0f %10.0f" % (kk, ppA[kk], ppB[kk], s, tp0[kk], tp1[kk], tp0[kk] - s))
SA, SB, S0, S1 = (sum(d.values()) for d in (ppA, ppB, tp0, tp1))
print("%-9s %10.0f %10.0f %10.0f %10.0f %10.0f %10.0f" % ("total", SA, SB, (SA + SB) / 2, S0, S1, S0 - (SA + SB) / 2))
