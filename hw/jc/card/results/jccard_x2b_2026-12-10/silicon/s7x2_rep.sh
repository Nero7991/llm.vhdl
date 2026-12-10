#!/bin/bash
# three S7 repeats on jccard_x2b (tap program), sequential
cd /mnt/storage/fk33_builds/jccard_tp3_silicon_prep
S=$PWD/s7h_src
for r in 1 2 3; do
  S7_OUT=$PWD/s7x2_r$r S7_POS="p1 p125 p250 p375 p500" S7_EXTRA_POS="p1|1|$S/p1.txt|2|NOREF p125|125|$S/p125.txt|2|NOREF p250|250|$S/p250.txt|2|NOREF p375|375|$S/p375.txt|2|NOREF" S7_CONFIGS="4x4|0xF|0xF" bash s7_throughput.sh > s7x2_r$r.out 2>&1 < /dev/null
  echo "S7X2_REP_DONE r$r $(date -Is)"
done
echo "S7X2_ALL_DONE $(date -Is)"
