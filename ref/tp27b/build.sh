#!/usr/bin/env bash
# Build the TP reference's C library.  Output: $TP27B_LIB (default
# ~/regress_scratch/tp0/libtp27b.so).  Assertions stay ON (matvec_int4.c refuses
# -DNDEBUG).  RES3_MUT=n builds a VEC_RES3 mutant library (teeth).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${TP27B_LIB:-$HOME/regress_scratch/tp0/libtp27b.so}
mkdir -p "$(dirname "$out")"
gcc -O3 -march=native -fopenmp -fPIC -shared -Wall -Wno-unused-function \
    -DRES3_MUT="${RES3_MUT:-0}" -I "$here/.." \
    -o "$out" "$here/tp_mv.c" "$here/tp_res.c" -lm
echo "built $out"
