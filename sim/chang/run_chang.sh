#!/usr/bin/env bash
# sim/chang/run_chang.sh -- gate row sim:chang (a self-check row in sim/regress.sh), 2026-12-08.
# The C hang word's two sources (attn_block's dbg_hang, attn_kv_axi's dbg_kv; the layout is
# entity c_hang_tap's `@layout` table in rtl/attn_block.vhd) checked FIELD BY FIELD against the
# signals they publish, as GHDL's own VCD writer dumps them (sim/chang/check_chang_vcd.py says why
# a VCD: GHDL 1.0 has no external names).  sim/tb_attn_kv_seam is the vehicle, run three ways:
#   off   the levers off (the gate row's configuration)
#   spse  SWEEP_PIPE + SCORE_EARLY (build 21's pair: every pk_* and se_* field moves)
#   card  SWEEP_PIPE + SCORE_HDR_TREE=1 (the JC_C_LEVERS=1 set)
# each with the pipelined random-latency read slave, so the read engines hold several bursts.
# Each run must also print the bench's own bit-exact PASS line.
#
# Env: CHANG_ATTN_BLOCK=<file> / CHANG_KV_AXI=<file>  the RTL to test (a mutation run points one
#        at a mutated copy; the checker always reads the layout from CHANG_ATTN_BLOCK)
#      CHANG_WORK=<dir>  an EMPTY directory to build in (default: mktemp -d under
#        $REGRESS_SCRATCH, else $TMPDIR).  Nothing is ever removed by this script.
#      CHANG_CFGS="off spse card"  the subset to run
# Prints CHANG_ROW PASS on success and exits 0; anything else exits non-zero.
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BLK="${CHANG_ATTN_BLOCK:-$REPO/rtl/attn_block.vhd}"
KV="${CHANG_KV_AXI:-$REPO/rtl/attn_kv_axi.vhd}"
if [ -n "${CHANG_WORK:-}" ]; then
  W="$CHANG_WORK"; mkdir -p "$W"
else
  W="$(mktemp -d "${REGRESS_SCRATCH:-${TMPDIR:-/tmp}}/chang.XXXXXX")" || exit 2
fi
mkdir -p "$W/work" "$W/run"
G="ghdl"; O="--std=08 -frelaxed"

cc -O2 -w -I "$REPO/ref" -o "$W/gen_seq" "$REPO/ref/attn_block_seq_vec.c" -lm || { echo "CHANG_ROW FAIL vector generator build"; exit 3; }
# the gate row's own shape (sim/regress.sh vector table: attn_block_seq_vec.txt)
( cd "$W/run" && "$W/gen_seq" attn_block_seq_vec.txt 64 4 2 16 16 4 2 2 ) >/dev/null 2>&1 \
  || { echo "CHANG_ROW FAIL vector generator run"; exit 3; }

for f in rtl/util_pkg.vhd rtl/fixed_luts_pkg.vhd rtl/fixed_pkg.vhd rtl/imrope_pkg.vhd \
         rtl/divider_rs.vhd rtl/rmsnorm_rs.vhd rtl/attn_twiddle.vhd rtl/attn_rope.vhd \
         rtl/attn_kv_quant.vhd rtl/attn_mac_array.vhd rtl/attn_score_q12.vhd rtl/attn_softmax.vhd \
         rtl/attn_recip.vhd rtl/attn_gate.vhd rtl/attn_emit.vhd KV BLK sim/tb_attn_kv_seam.vhd; do
  case "$f" in KV) p="$KV";; BLK) p="$BLK";; *) p="$REPO/$f";; esac
  "$G" -a $O --workdir="$W/work" "$p" > "$W/analyse.log" 2>&1 || { cat "$W/analyse.log"; echo "CHANG_ROW FAIL analysis $p"; exit 4; }
done

cat > "$W/wave.opt" <<'OPT'
$ version 1.1
/tb_attn_kv_seam/dbg_hang_s
/tb_attn_kv_seam/dbg_kv_s
/tb_attn_kv_seam/dbg_ph
/tb_attn_kv_seam/dbg_aux
/tb_attn_kv_seam/u_blk/is_byp
/tb_attn_kv_seam/u_blk/sq_hdrv
/tb_attn_kv_seam/u_blk/pk_en
/tb_attn_kv_seam/u_blk/pk_got
/tb_attn_kv_seam/u_blk/pk_pend
/tb_attn_kv_seam/u_blk/pk_act
/tb_attn_kv_seam/u_blk/pv_en
/tb_attn_kv_seam/u_blk/pv_got
/tb_attn_kv_seam/u_blk/se_rdy
/tb_attn_kv_seam/u_blk/se_sent
/tb_attn_kv_seam/u_blk/last_p
/tb_attn_kv_seam/u_blk/kr_rdy
/tb_attn_kv_seam/u_blk/vr_rdy
/tb_attn_kv_seam/u_blk/kv_wr_idle
/tb_attn_kv_seam/u_blk/kvh
/tb_attn_kv_seam/u_blk/pos_i
/tb_attn_kv_seam/u_blk/pk_cnt
/tb_attn_kv_seam/u_blk/pv_cnt
/tb_attn_kv_seam/u_kv/flushing
/tb_attn_kv_seam/u_kv/err_cfg
/tb_attn_kv_seam/u_kv/err_w
/tb_attn_kv_seam/u_kv/w_outst
/tb_attn_kv_seam/u_kv/err_rd
/tb_attn_kv_seam/u_kv/r_arready
/tb_attn_kv_seam/u_kv/r_rvalid
/tb_attn_kv_seam/u_kv/gen_rd/outst
/tb_attn_kv_seam/u_kv/gen_rd/arv
/tb_attn_kv_seam/u_kv/gen_rd/run_v
/tb_attn_kv_seam/u_kv/gen_rd/halted
/tb_attn_kv_seam/u_kv/gen_rd/hit
/tb_attn_kv_seam/u_kv/gen_rd/c_max
OPT

SLV="-gSLV_RAND=true -gSEED=3 -gLAT_MIN=40 -gLAT_RND=200 -gRGAP=20 -gARGAP=20"
# fields that must move in each configuration (a field that never moves was compared to nothing)
NEED_ALL="sw_code,is_byp,ph,ar_prdy,ar_scv,sq_busy,ar_pvv,sq_hdrv,last_p,kr_rdy,vr_rdy,kv_wr_idle,kvh,pos_i,flushing,w_outst,k_outst,k_arv,k_run_v,k_arready,k_rvalid,k_hit,k_c_max,v_outst,v_arv,v_run_v,v_hit,v_c_max"
NEED_PIPE="$NEED_ALL,pk_en,pk_got,pk_pend,pk_act,pv_en,pv_got,pk_cnt,pv_cnt"
rc=0
for cfg in ${CHANG_CFGS:-off spse card}; do
  case "$cfg" in
    off)  gen="$SLV"; need="$NEED_ALL";;
    spse) gen="$SLV -gSWEEP_PIPE=true -gSCORE_EARLY=true"; need="$NEED_PIPE,se_rdy,se_sent";;
    card) gen="$SLV -gSWEEP_PIPE=true -gSCORE_EARLY=false -gSCORE_HDR_TREE=1"; need="$NEED_PIPE";;
    *) echo "CHANG_ROW FAIL unknown config $cfg"; exit 5;;
  esac
  # shellcheck disable=SC2086
  ( cd "$W/run" && timeout -k 5 3000 "$G" -r $O --workdir="$W/work" tb_attn_kv_seam $gen \
      --vcd="$W/$cfg.vcd" --read-wave-opt="$W/wave.opt" ) > "$W/$cfg.log" 2>&1
  if ! grep -qE "\(report note\): tb_attn_kv_seam: PASS -- " "$W/$cfg.log"; then
    grep -E "error|failure|FAIL" "$W/$cfg.log" | head -5
    echo "CHANG_CFG FAIL $cfg: the bench's own PASS line is missing ($W/$cfg.log)"; rc=1; continue
  fi
  python3 "$REPO/sim/chang/check_chang_vcd.py" "$W/$cfg.vcd" "$BLK" "$cfg" --need "$need" \
    > "$W/$cfg.check" 2>&1
  crc=$?
  grep -E "^CHANG_(MISMATCH|UNCHECKED|NEVER_MOVED|VCD)" "$W/$cfg.check"
  [ "$crc" = 0 ] || rc=1
done
if [ "$rc" = 0 ]; then echo "CHANG_ROW PASS"; else echo "CHANG_ROW FAIL (work: $W)"; fi
exit $rc
