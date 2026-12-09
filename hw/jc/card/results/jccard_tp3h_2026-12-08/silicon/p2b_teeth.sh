#!/bin/bash
# p2b_teeth.sh: does TXDIFFCTRL reach the GT? die B cores 0x3 at txdiff 0 (minimum swing), 30 s, then restore.
set -u
W=/mnt/storage/fk33_builds/jccard_tp3_silicon_prep; cd "$W"; source env_tp3.sh >/dev/null 2>&1
O=$W/p2; T=(python3 "$REPO/hw/jc/host/jc_tp3.py"); TXPOL=0x0
st(){ timeout 120 "${T[@]}" status --sock "$SOCK" --die "$DIE0" --die2 "$DIE1" --ab-mask 0xF --ba-mask 0xF > "$O/$1.txt" 2>&1; date +%s.%N > "$O/$1.t"; }
rate(){ python3 - "$O" "$1" <<'PY'
import re,sys
o,n=sys.argv[1],sys.argv[2]
def rd(t):
    d={}
    for l in open(f'{o}/{t}.txt'):
        m=re.match(r'JCTP3_RXDIAG die=(\w) core=(\d) ch=(\d+) hard_err=(\d+) lane_up_falls=(\d+) soft_err_cycles=(\d+)',l)
        if m: d[f'{m[1]}{m[3]}']=(int(m[5]),int(m[6]))
    return d
a,b=rd(n+'_0'),rd(n+'_1'); dt=float(open(f'{o}/{n}_1.t').read())-float(open(f'{o}/{n}_0.t').read())
print("P2B_ROW %-8s win=%.0fs "%(n,dt)+" ".join("%s=%.2f/%.0f"%(k,(b[k][0]-a[k][0])/dt,(b[k][1]-a[k][1])/dt) for k in ['A8','A10','A12','A14','B0','B2']))
PY
}
timeout 60 "${T[@]}" gt --sock "$SOCK" --die "$DIE1" --cores 0x3 --txdiff 0 | grep -E "core=[01] "
st d0_0; sleep 30; st d0_1; rate d0
grep -hE "^JCTP3_(LINK_OK|LINK_DOWN) die=A" "$O/d0_1.txt"
timeout 60 "${T[@]}" gt --sock "$SOCK" --die "$DIE1" --cores 0x3 --txdiff 24 | grep -E "core=[01] "
timeout 180 "${T[@]}" relink --sock "$SOCK" --die "$DIE0" --die2 "$DIE1" --ab-mask 0xF --ba-mask 0xF --all --txpol "$DIE0=$TXPOL" --txpol "$DIE1=$TXPOL" --wait-s 20 | grep -E "^JCTP3_RELINK"
st r_0; sleep 30; st r_1; rate r
echo P2B_DONE
