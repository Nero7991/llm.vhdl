#!/bin/bash
# p2_gt_probe.sh -- idle GT knob probe on jccard_tp3h (main session only; no START, no engine run).
# Die A RX ch12/ch14 (cores 6/7) are fed by die B TX cores 0/1. Each setting changes ONLY die B TX
# cores 0x3 or die A RX cores 0xC0; die A ch8/ch10 (fed by B cores 2/3, untouched) are the in-run
# control. Per setting: apply, relink when RXLPMEN changed, settle 5 s, two status reads WIN s apart,
# falls/s and soft_err cycles/s per lane. Ends by restoring reset values (0x18) and relinking.
# Sentinels: ^P2_ROW, ^P2_DONE, ^P2_FAIL.
set -u
W=/mnt/storage/fk33_builds/jccard_tp3_silicon_prep; cd "$W"; source env_tp3.sh >/dev/null 2>&1
O=$W/p2; mkdir -p "$O"; WIN=${P2_WIN:-60}; TXPOL=${TXPOL:-0x0}
T=(python3 "$REPO/hw/jc/host/jc_tp3.py")
fail(){ echo "P2_FAIL $*"; exit 1; }
gt(){ timeout 60 "${T[@]}" gt --sock "$SOCK" "$@" >> "$O/gt.log" 2>&1 || fail "gt $*"; }
relink(){ timeout 180 "${T[@]}" relink --sock "$SOCK" --die "$DIE0" --die2 "$DIE1" --ab-mask 0xF --ba-mask 0xF --all \
   --txpol "$DIE0=$TXPOL" --txpol "$DIE1=$TXPOL" --wait-s 20 > "$O/relink_$1.txt" 2>&1; grep -qE '^JCTP3_RELINK_DONE' "$O/relink_$1.txt" || fail "relink $1"; }
st(){ timeout 120 "${T[@]}" status --sock "$SOCK" --die "$DIE0" --die2 "$DIE1" --ab-mask 0xF --ba-mask 0xF > "$O/$1.txt" 2>&1; date +%s.%N > "$O/$1.t"; }
measure(){ sleep 5; st "$1_0"; sleep "$WIN"; st "$1_1"; python3 - "$O" "$1" <<'PY'
import re,sys
o,n=sys.argv[1],sys.argv[2]
def rd(t):
    d={}
    for l in open(f'{o}/{t}.txt'):
        m=re.match(r'JCTP3_RXDIAG die=(\w) core=(\d) ch=(\d+) hard_err=(\d+) lane_up_falls=(\d+) soft_err_cycles=(\d+)',l)
        if m: d[f'{m[1]}{m[3]}']=(int(m[5]),int(m[6]),int(m[4]))
    return d
a,b=rd(n+'_0'),rd(n+'_1'); dt=float(open(f'{o}/{n}_1.t').read())-float(open(f'{o}/{n}_0.t').read())
keys=['A8','A10','A12','A14','B0','B2','B4','B6']
print("P2_ROW %-12s win=%.0fs "%(n,dt)+" ".join("%s=%.2f/%.0f"%(k,(b[k][0]-a[k][0])/dt,(b[k][1]-a[k][1])/dt) for k in keys)
      +" hard=%d"%sum(b[k][2]-a[k][2] for k in keys))
PY
}
echo "P2 start $(date -Is) win=$WIN s (falls/s / soft_err cycles/s per lane)"
tp3_temps 2>/dev/null
measure base
for v in 4 8 12; do gt --die "$DIE1" --cores 0x3 --txpost $v; measure "post$v"; done
gt --die "$DIE1" --cores 0x3 --txpost 0
for v in 28 16; do gt --die "$DIE1" --cores 0x3 --txdiff $v; measure "diff$v"; done
gt --die "$DIE1" --cores 0x3 --txdiff 24
gt --die "$DIE0" --cores 0xC0 --rxlpmen 1; relink lpm; measure lpm
gt --die "$DIE0" --cores 0xC0 --rxlpmen 0; relink restore; measure base2
gt --die "$DIE0" ; gt --die "$DIE1"
tp3_temps 2>/dev/null
echo "P2_DONE $(date -Is)"
