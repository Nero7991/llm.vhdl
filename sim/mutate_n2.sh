#!/usr/bin/env bash
# TEETH FOR THE N2 LEVER (plan docs/superpowers/plans/2026-12-02-jc-n2-b-movers.md Task 8): unit
# B's background state movers (rtl/gdn_job_seq.vhd BG, rtl/gdn_bsplit.vhd BG_MOVE), D's token-end
# drain (rtl/seq_desc_fetch.vhd bg_busy / bg_err), and the movers' yield (rtl/gdn_state_axi.vhd
# ar_hold).  Three families, each a mutated copy of ONE rtl file analysed into a private library:
#
#   U*  the sequencer against sim/tb_gdn_job_seq_bg.vhd (the versioned state model; -g rows:
#       default, WRONG (order 0,2,1,3), ERR_PF=6 (a store error on a prefetch))
#   D*  the drain against sim/tb_seq_desc_fetch.vhd's background rows (every token-end path)
#   T*  the whole top, tb_llama_top_bgmove's configuration (wrapper tb_n2_mut, written here),
#       landmarks pinned, the fast-job count (BG_EXP_FAST 4) on
#
# ATTRIBUTION CONTROLS on the top rows, because a kill proves nothing about WHO made it:
#   <tag>_N   the same mutation with the lever OFF (EXP_FAST 0): an existing row's credit?
#   <tag>_X   the same mutation, landmarks UNSET: does the value gate alone make the kill?
#   <tag>_C   the same mutation, the fast-job count DISABLED (EXP_FAST -1): the count's kill?
# Unit rows print the first FAIL line, which names the check that fired.
#
# Usage:  bash sim/mutate_n2.sh       Env: SCRATCH=<dir>  ONLY="<tag> ..." (exact tags)
# Ends `MUTANTS_OK <n>` when every row that ran got its EXPECT verdict.
# NO HARDWARE.  GHDL only.
set -uo pipefail

if [ -z "${MUTN2_REPO:-}" ]; then
  MUTN2_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 2
  export MUTN2_REPO
fi
if [ -z "${MUTN2_SELF:-}" ] && [ -z "${MUTN2_NO_REEXEC:-}" ]; then
  _self="$(mktemp -t mutn2-self.XXXXXXXX.sh)" || exit 2
  cat "${BASH_SOURCE[0]}" > "$_self" || { rm -f "$_self"; exit 2; }
  if ! "${BASH:-/bin/bash}" -n "$_self" 2>/dev/null; then
    rm -f "$_self"; echo "mutate_n2.sh: the private copy does not parse." >&2; exit 2
  fi
  chmod 0700 "$_self"; export MUTN2_SELF="$_self"
  exec "${BASH:-/bin/bash}" "$_self" "$@"
fi
trap 'rm -f "${MUTN2_SELF:-}"' EXIT

cd "$MUTN2_REPO"
SCRATCH="${SCRATCH:-$(mktemp -d)}"
ONLY="${ONLY:-}"
mkdir -p "$SCRATCH"
VERD="$SCRATCH/verdicts.txt"
: > "$VERD"

memwait() {
  local avail
  avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  while [ "$avail" -lt 6 ]; do
    echo "        (MemAvailable ${avail} GiB < 6, waiting 60 s before $1)"
    sleep 60
    avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  done
}
want() { [ -z "$ONLY" ] && return 0; case " $ONLY " in *" $1 "*) return 0;; esac; return 1; }

# mutate <dir> <file> <old> <new> [<old> <new> ...]: a copy of <file> in <dir>, each <old> once
mutate() {
  local dir="$1" f="$2"; shift 2
  mkdir -p "$dir"
  python3 - "$f" "$dir/$(basename "$f")" "$@" <<'PY'
import sys
src, dst, rest = sys.argv[1], sys.argv[2], sys.argv[3:]
s = open(src).read()
while rest:
    old, new = rest[0], rest[1]; rest = rest[2:]
    n = s.count(old)
    if n != 1:
        sys.stderr.write("ANCHOR MATCHED %d TIMES IN %s, REQUIRED 1\n" % (n, src)); sys.exit(2)
    s = s.replace(old, new)
open(dst, "w").write(s)
PY
}

verdict() {   # verdict <tag> <desc> <log> <pass-regex> <result-regex>
  local tag="$1" desc="$2" log="$3" pass="$4" res="$5"
  if grep -aqE "$pass" "$log"; then
    echo "$tag  SURVIVED   -- $desc"; echo "$tag SURVIVED" >> "$VERD"
  elif ! grep -aqE "$res" "$log"; then
    echo "$tag  KILLED(ABORT) -- no RESULT line: the SIMULATOR noticed -- $desc"
    echo "$tag KILLED(ABORT)" >> "$VERD"
  else
    echo "$tag  KILLED     -- $desc"; echo "$tag KILLED" >> "$VERD"
  fi
  grep -a "FAIL\|failure\|error)" "$log" | grep -av "RESULT" | head -1 \
    | sed 's/^.*(report [a-z]*): /        FIRST: /; s/^.*error: /        FIRST: /' | cut -c1-170
}

# ---- U: the sequencer -----------------------------------------------------------------------
# urow <tag> <desc> <mutdir|""> <generics...>
urow() {
  local tag="$1" desc="$2" mut="$3"; shift 3
  want "$tag" || return 0
  memwait "$tag"
  local dir="$SCRATCH/$tag"; [ -e "$dir" ] && mv "$dir" "$dir.prev.$$"; mkdir -p "$dir/lib"
  local js=rtl/gdn_job_seq.vhd
  [ -n "$mut" ] && js="$mut/gdn_job_seq.vhd"
  if ! ghdl -a --std=08 -frelaxed --workdir="$dir/lib" "$js" sim/tb_gdn_job_seq_bg.vhd \
       > "$dir/analyze.log" 2>&1; then
    echo "$tag  DID NOT ANALYZE -- $desc"; echo "$tag DID_NOT_ANALYZE" >> "$VERD"
    sed -n 1,4p "$dir/analyze.log"; return 0
  fi
  ( cd "$dir" && timeout 600 ghdl -r --std=08 -frelaxed --workdir=lib tb_gdn_job_seq_bg "$@" \
      --stop-time=10ms > run.log 2>&1 )
  verdict "$tag" "$desc" "$dir/run.log" "tb_gdn_job_seq_bg RESULT: PASS" "tb_gdn_job_seq_bg RESULT"
}

# ---- D: the drain ---------------------------------------------------------------------------
# drow <tag> <desc> <mutdir|""> <wrapper entity>
drow() {
  local tag="$1" desc="$2" mut="$3" ent="$4"
  want "$tag" || return 0
  memwait "$tag"
  local dir="$SCRATCH/$tag"; [ -e "$dir" ] && mv "$dir" "$dir.prev.$$"; mkdir -p "$dir/lib"
  local sd=rtl/seq_desc_fetch.vhd
  [ -n "$mut" ] && sd="$mut/seq_desc_fetch.vhd"
  if ! ghdl -a --std=08 -frelaxed --workdir="$dir/lib" rtl/model_cfg_pkg.vhd "$sd" \
       sim/seq_tbl_pkg.vhd sim/tb_seq_desc_fetch.vhd "sim/$ent.vhd" > "$dir/analyze.log" 2>&1; then
    echo "$tag  DID NOT ANALYZE -- $desc"; echo "$tag DID_NOT_ANALYZE" >> "$VERD"
    sed -n 1,4p "$dir/analyze.log"; return 0
  fi
  ( cd "$dir" && ulimit -s unlimited && timeout 900 ghdl -r --std=08 -frelaxed --workdir=lib \
      "$ent" --max-stack-alloc=0 --stop-time=200ms > run.log 2>&1 )
  verdict "$tag" "$desc" "$dir/run.log" "tb_seq_desc_fetch: PASS" "tb_seq_desc_fetch: (PASS|FAIL)"
}

# ---- T: the whole top -----------------------------------------------------------------------
FILES=$(sed -n '/^FILES="/,/"$/p' sim/mutate_llama_top_kv.sh | sed 's/FILES="//; s/"$//')
[ -n "$FILES" ] || { echo "could not read FILES from sim/mutate_llama_top_kv.sh"; exit 2; }
FILES=${FILES/rtl\/gdn_conv_tap_mem.vhd/rtl\/gdn_conv_tap_mem.vhd rtl\/gdn_conv_w_mem.vhd}
TAIL_FILES="rtl/seq_desc_fetch.vhd rtl/gdn_state_axi.vhd rtl/gdn_state_store.vhd rtl/gdn_job_seq.vhd rtl/gdn_bsplit.vhd rtl/llama_top.vhd sim/tb_llama_top.vhd"
BASE_FILES=$(printf '%s\n' $FILES | grep -vx $(printf -- '-e %s ' $TAIL_FILES))
WRAP="$SCRATCH/tb_n2_mut.vhd"
cat > "$WRAP" <<'VHD'
library ieee; use ieee.std_logic_1164.all;
entity tb_n2_mut is
  generic(BG : boolean := true;
          JIT : natural := 0;
          LAT : natural := 40;                   -- per-burst read latency when JIT > 0
          FAST : integer := 4;
          X0 : integer := integer'low;            -- tb_llama_top's own "unset" values
          XSUM, XALL, STEPH : integer := -1);
end entity;
architecture tb of tb_n2_mut is
  function rdlat(j : natural) return natural is
  begin if j > 0 then return LAT; end if; return 0; end function;
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS => 4, ATTN_INT => 4, NRUNS => 1, NTOK => 3, C_REAL => true, ATTN_HD => 16,
      NORM_REAL => true, NORM_ANCHOR => false, W_IMAGE => "llama_top_w_b4_pool.hex",
      MAXPOS => 8, B_STATE_AXI => true, B_SRC_REAL => true, B_CONST_HBM => true,
      B_CONST_IMAGE => "llama_top_const_b4.hex", NORM_W_IMAGE => "llama_top_nw_b4_ramp.hex",
      NORM_HBM => true, B_NWIDE => true, B_RECUR_LANES => 4, B_NB_ENG => 2,
      B_CLK_SPLIT => true, ACLK_HALF => 0.139 ns, BCLK_HALF => 0.278 ns,
      B_BG_MOVE => BG, BST_RD_LAT => rdlat(JIT), BST_JIT => JIT,
      BG_EXP_FAST => FAST, BG_SHED_MIN => 107,
      EXP_X0 => X0, EXP_XSUM => XSUM, EXP_XALL => XALL, EXP_STEPH => STEPH);
end architecture;
VHD
LAND="-gX0=10278 -gXSUM=68620 -gXALL=18522 -gSTEPH=61131"
BASE="$SCRATCH/_base"
build_base() {
  [ -d "$BASE" ] && return 0
  mkdir -p "$BASE"
  local f
  for f in $BASE_FILES; do
    if ! ghdl -a --std=08 -frelaxed --workdir="$BASE" "$f" >> "$BASE/analyze.log" 2>&1; then
      echo "BASE LIBRARY DID NOT ANALYSE at $f"; sed -n 1,6p "$BASE/analyze.log"; mv "$BASE" "$BASE.bad.$$"; exit 2
    fi
  done
}
# trow <tag> <desc> <mutdir|""> <generics...>
trow() {
  local tag="$1" desc="$2" mut="$3"; shift 3
  want "$tag" || return 0
  build_base
  memwait "$tag"
  local dir="$SCRATCH/$tag"
  [ -e "$dir" ] && mv "$dir" "$dir.prev.$$"; mkdir -p "$dir/lib" "$dir/run"
  cp -a "$BASE"/. "$dir/lib"/
  local f src
  for f in $TAIL_FILES "$WRAP"; do
    src="$f"
    [ -n "$mut" ] && [ -r "$mut/$(basename "$f")" ] && src="$mut/$(basename "$f")"
    if ! ghdl -a --std=08 -frelaxed --workdir="$dir/lib" "$src" >> "$dir/analyze.log" 2>&1; then
      echo "$tag  DID NOT ANALYZE -- $desc"; echo "$tag DID_NOT_ANALYZE" >> "$VERD"
      sed -n 1,4p "$dir/analyze.log"; return 0
    fi
  done
  local h
  for h in llama_top_w_b4_pool.hex llama_top_nw_b4_ramp.hex llama_top_const_b4.hex; do
    ln -sfn "$PWD/sim/$h" "$dir/run/" 2>/dev/null
  done
  ( cd "$dir/run" && ulimit -s unlimited && timeout -k 5 3600 ghdl -r --std=08 -frelaxed \
      --workdir=../lib tb_n2_mut "$@" --max-stack-alloc=0 --stop-time=900ms > run.log 2>&1 )
  verdict "$tag" "$desc" "$dir/run/run.log" "tb_llama_top RESULT: PASS" "tb_llama_top RESULT"
  grep -a "P14 landmarks measured\|BG -- \|TOKEN RELEASE\|AXI -- " "$dir/run/run.log" | head -2 \
    | sed 's/^.*(report [a-z]*): /        /' | cut -c1-170
}
# ttrio <tag> <desc> <mutdir> [extra generics]: main, _N (lever off), _X (landmarks unset),
# _C (fast count off)
ttrio() {
  local tag="$1" desc="$2" mut="$3"; shift 3
  trow "$tag"    "$desc"                                   "$mut" $LAND "$@"
  trow "${tag}_N" "  control: same mutation, lever OFF"   "$mut" -gBG=false -gFAST=0 $LAND "$@"
  trow "${tag}_X" "  control: same mutation, landmarks UNSET" "$mut" "$@"
  trow "${tag}_C" "  control: same mutation, fast count OFF" "$mut" -gFAST=-1 $LAND "$@"
}

J=rtl/gdn_job_seq.vhd; B=rtl/gdn_bsplit.vhd; S=rtl/seq_desc_fetch.vhd; A=rtl/gdn_state_axi.vhd
M="$SCRATCH/_mut"; mkdir -p "$M"

# ---- anchors ----------------------------------------------------------------------------
J_PF_OLD="                    ssl_q   <= lay_q + 1;"
J_PF2_NEW="                    ssl_q   <= (lay_q + 2) mod LAYERS;"
J_TAG_OLD="                res_layer <= ssl_q;"
J_TAG_LIE="                res_layer <= lay_q + 1;"
J_CMP_OLD="                if res_valid = '1' and res_layer = sl and inval = '0' then"
J_CMP_NEW="                if res_valid = '1' and inval = '0' then"
J_DONE_OLD="            if b_busy = '0' then st <= S_TAP; end if;"
J_DONE_NEW="            if b_busy = '0' then st <= S_TAP; if BG then jb_q <= '0'; done_q <= '1'; end if; end if;"
J_DONE2_OLD="            if BG then
              jb_q   <= '0';
              done_q <= '1';
            end if;"
J_DONE2_NEW="            null;"
J_BUSY_OLD="  busy <= '0' when st = S_IDLE and (not BG or pend = '0') else '1';"
J_BUSY_NEW="  busy <= '0' when (st = S_IDLE or (BG and st = S_SAVE)) and (not BG or pend = '0') else '1';"
J_ERR_OLD="              if ss_err = '0' and pf_live = '1' and inval = '0' then"
J_ERR_NEW="              if pf_live = '1' and inval = '0' then"
J_SSL_OLD="  ss_layer <= ssl_q when BG else lay_q;"
J_SSL_NEW="  ss_layer <= layer when BG else lay_q;"
J_EARLY_OLD="          when S_PLOAD =>
            ss_load_start <= '1';"
J_EARLY_NEW="          when S_PLOAD =>
            ss_load_start <= '1';
            res_valid <= '1'; res_layer <= ssl_q;"
J_INV_OLD="          if inval = '1' then
            -- synthesis translate_off"
J_INV_NEW="          if false then
            -- synthesis translate_off"
B_ARM_OLD="            if js_jbusy = '1' then cs := C_RUN; end if;"
B_ARM_NEW="            if js_busy = '1' then cs := C_RUN; end if;"
B_RUN_OLD="            if js_jbusy = '0' then"
B_RUN_NEW="            if js_busy = '0' then"
S_DR_OLD="            if bg_busy = '1' and bgw < WDOG_LIMIT then"
S_DR_NONE="            if false and bgw < WDOG_LIMIT then"
S_DR_ERR="            if bg_busy = '1' and err_r = '0' and bgw < WDOG_LIMIT then"
S_DR_WDOG="            if bg_busy = '1' then"
S_BGE_OLD="              elsif err_r = '0' and bg_err = '1' then"
S_BGE_NEW="              elsif false then"
A_HOLD_OLD="            if arv_q = '1' and r_arready = '1' then
              ar_i  <= ar_i + 1;"
A_HOLD_NEW="            if arv_q = '1' and ar_hold = '1' and r_arready = '0' then
              arv_q <= '0';
            elsif arv_q = '1' and r_arready = '1' then
              ar_i  <= ar_i + 1;"

A_NH1_OLD="st <= S_LOAD; arv_q <= not ar_hold; rrd_q <= '1';"
A_NH1_NEW="st <= S_LOAD; arv_q <= '1'; rrd_q <= '1';"
A_NH2_OLD="outst + 1 >= MAXOUT or ar_hold = '1' then"
A_NH2_NEW="outst + 1 >= MAXOUT then"
A_NH3_OLD="outst < MAXOUT and ar_hold = '0' then"
A_NH3_NEW="outst < MAXOUT then"
L=rtl/llama_top.vhd
L_BLIND_OLD="      bg_busy => b_bg_busy, bg_err => b_bg_err);"
L_BLIND_NEW="      bg_busy => '0', bg_err => b_bg_err);"

mk() { mutate "$M/$1" "${@:2}" || { echo "$1  ANCHOR FAILED" >&2; echo "$1 ANCHOR_FAILED" >> "$VERD"; return 1; }; echo "$M/$1"; }

echo "=== teeth for the N2 lever (B background state movers, D's drain, the movers' yield) ==="
echo "scratch: $SCRATCH"

echo
echo "--- U: the sequencer (sim/tb_gdn_job_seq_bg.vhd) ---"
urow U0      "CONTROL: clean, BG on"                                ""
urow U0w     "CONTROL: clean, WRONG order"                          "" -gWRONG=true
urow U0e     "CONTROL: clean, a store error on prefetch load 6"     "" -gERR_PF=6
urow U0o     "CONTROL: clean, BG off"                               "" -gBGM=false
D_=$(mk U1 $J "$J_PF_OLD" "$J_PF2_NEW") && urow U1_pf_l2 "prefetch L+2, tag honest" "$D_"
D_=$(mk U2 $J "$J_PF_OLD" "$J_PF2_NEW" "$J_TAG_OLD" "$J_TAG_LIE") && urow U2_tag_lie "prefetch L+2, tag says L+1" "$D_"
D_=$(mk U3 $J "$J_CMP_OLD" "$J_CMP_NEW") && { urow U3_no_cmp "the tag's layer compare dropped" "$D_"; urow U3_no_cmp_w "  the same, WRONG order" "$D_" -gWRONG=true; }
D_=$(mk U6 $J "$J_DONE_OLD" "$J_DONE_NEW" "$J_DONE2_OLD" "$J_DONE2_NEW") && urow U6_done_early "done at the run's end, before the refill" "$D_"
D_=$(mk U8 $J "$J_BUSY_OLD" "$J_BUSY_NEW") && urow U8_busy_hole "busy low for the S_SAVE cycle (the job-to-save seam)" "$D_"
D_=$(mk U9 $J "$J_ERR_OLD" "$J_ERR_NEW") && { urow U9_tag_err "the tag set despite a store error" "$D_"; urow U9_tag_err_e "  the same, store error on prefetch load 6" "$D_" -gERR_PF=6; }
D_=$(mk U10 $J "$J_SSL_OLD" "$J_SSL_NEW") && urow U10_ssl_live "ss_layer from the live layer input" "$D_"
D_=$(mk U12 $J "$J_EARLY_OLD" "$J_EARLY_NEW") && { urow U12_tag_early "the tag set at the prefetch's START" "$D_"; urow U12_tag_early_e "  the same, store error on prefetch load 6" "$D_" -gERR_PF=6; }
D_=$(mk U13 $J "$J_INV_OLD" "$J_INV_NEW") && urow U13_no_inval "inval ignored (the token boundary keeps the tag)" "$D_"

echo
echo "--- D: the drain (sim/tb_seq_desc_fetch.vhd background rows) ---"
for e in bg bg_uerr bg_epoch bg_chk bg_pad bg_abort bg_hang bg_err bg_wdog; do
  drow "D0_$e" "CONTROL: clean, tb_seq_desc_fetch_$e" "" "tb_seq_desc_fetch_$e"
done
D_=$(mk D1 $S "$S_DR_OLD" "$S_DR_NONE") && for e in bg bg_uerr bg_abort; do
  drow "D1_nodrain_$e" "no drain at all ($e)" "$D_" "tb_seq_desc_fetch_$e"; done
D_=$(mk D2 $S "$S_DR_OLD" "$S_DR_ERR") && for e in bg bg_uerr bg_epoch bg_chk bg_pad bg_abort bg_hang; do
  drow "D2_errskip_$e" "no drain on the error paths ($e)" "$D_" "tb_seq_desc_fetch_$e"; done
D_=$(mk D3 $S "$S_BGE_OLD" "$S_BGE_NEW") && drow D3_no_errbg "bg_err never reported" "$D_" tb_seq_desc_fetch_bg_err
D_=$(mk D4 $S "$S_DR_OLD" "$S_DR_WDOG") && drow D4_no_bgwdog "the drain has no watchdog" "$D_" tb_seq_desc_fetch_bg_wdog

echo
echo "--- T: the top (tb_llama_top_bgmove's configuration) ---"
trow T0  "CONTROL: clean, lever on, landmarks, 4 fast"        "" $LAND
trow T0n "CONTROL: clean, lever off, landmarks, 0 fast"       "" -gBG=false -gFAST=0 $LAND
trow T0j "CONTROL: clean, lever on, jitter 24, 4 fast"        "" -gJIT=24 $LAND
# THE SLOW SLAVE (jitter 600, read latency 600 per burst): the background outlives the norm's
# gain fetch (the yield engages) and the token's tail after its last B job (D's drain engages).
# At jitter 24 neither happens on this bench (T4 and T11 SURVIVED, MEASURED mut1); the 27B card's
# 35k-cycle background overlaps both.  Fast count off: a held start may wait for the store.
trow T0L "CONTROL: clean, lever on, slow slave, count off"    "" -gJIT=600 -gLAT=600 -gFAST=-1 $LAND
trow T0Ln "CONTROL: clean, lever OFF, slow slave"             "" -gBG=false -gJIT=600 -gLAT=600 -gFAST=-1 $LAND
D_=$(mk T1 $J "$J_PF_OLD" "$J_PF2_NEW") && ttrio T1_pf_l2 "prefetch L+2, tag honest (values unchanged, misses)" "$D_"
D_=$(mk T2 $J "$J_PF_OLD" "$J_PF2_NEW" "$J_TAG_OLD" "$J_TAG_LIE") && ttrio T2_tag_lie "prefetch L+2, tag says L+1" "$D_"
D_=$(mk T6 $J "$J_DONE_OLD" "$J_DONE_NEW" "$J_DONE2_OLD" "$J_DONE2_NEW") && trow T6_done_early "done before the refill" "$D_" $LAND
D_=$(mk T7 $B "$B_ARM_OLD" "$B_ARM_NEW" "$B_RUN_OLD" "$B_RUN_NEW") && ttrio T7_arm_busy "bq arms and completes on busy, not job_busy" "$D_"
D_=$(mk T4 $S "$S_DR_OLD" "$S_DR_NONE") && { trow T4_nodrain "no D drain" "$D_" $LAND; trow T4_nodrain_j "  the same, jitter 24 (BRESP late)" "$D_" -gJIT=24 $LAND; trow T4_nodrain_L "  the same, slow slave" "$D_" -gJIT=600 -gLAT=600 -gFAST=-1 $LAND; }
D_=$(mk T11 $A "$A_HOLD_OLD" "$A_HOLD_NEW") && { trow T11_ar_withdraw "the yield withdraws an unaccepted ARVALID" "$D_" $LAND; trow T11_ar_withdraw_j "  the same, jitter 24 (ARREADY stalls)" "$D_" -gJIT=24 $LAND; trow T11_ar_withdraw_L "  the same, slow slave" "$D_" -gJIT=600 -gLAT=600 -gFAST=-1 $LAND; }

# T4 removes the drain's wait but keeps its else branch, which still refuses a busy background
# with ERR_WDOG: T4_nodrain_L dies on that refusal (MEASURED mut3), not on the bench's token
# release check.  T4b hides bg_busy from D altogether, so only the bench can see the release.
D_=$(mk T4b $L "$L_BLIND_OLD" "$L_BLIND_NEW") && trow T4b_blind_L "D never sees bg_busy, slow slave" "$D_" -gJIT=600 -gLAT=600 -gFAST=-1 $LAND
# T12: the movers ignore the hold.  gnmx's ownership rule keeps the channel correct without it,
# so values cannot move; the hold is a priority (the norm does not wait out a whole load).
# Verdict expected SURVIVED; the run's end time against T0L's is the cycle evidence.
D_=$(mk T12 $A "$A_NH1_OLD" "$A_NH1_NEW" "$A_NH2_OLD" "$A_NH2_NEW" "$A_NH3_OLD" "$A_NH3_NEW") && trow T12_no_hold_L "the movers ignore ar_hold, slow slave" "$D_" -gJIT=600 -gLAT=600 -gFAST=-1 $LAND

# ---- the verdict table (EXPECT), MEASURED 2026-12-03 (scratch n2/mut1: U and T rows; n2/mut2:
# D rows after the drow stack fix; n2/mut3: the slow-slave rows; n2/mut4: T4b, T12).
# SURVIVORS, by name and why:
#   U0*, D0_*, T0*: controls.  U3_no_cmp, U9_tag_err, U12_tag_early: their default rows have no
#   wrong order / no store error; each dies in its _w / _e row.  U13_no_inval: equivalent under
#   the schedule (every token's first B job is the die's lowest layer, never a prefetch target,
#   and its start consumes any tag; bq applies the flags only with the background idle).
#   D2_errskip_bg: the END_TOKEN row has no error path (the mutation's control).
#   T6_done_early: the top never rewrites u_mq_q inside the refill window (the next B job is a
#   whole layer away); U6 kills it.  T4_nodrain / _j: on this bench the background ends before
#   the token's tail does; T4_nodrain_L dies on the drain's own residual refusal and T4b_blind_L
#   on the bench's TOKEN RELEASE check.  T11_ar_withdraw*, T12_no_hold_L: the yield never
#   engaged on this bench (see the ledger); gnmx's ownership rule keeps values right without it.
#   The _N controls survive: the kills belong to the lever's checks, not to existing rows.
declare -A EXPECT=(
  [U0]=SURVIVED
  [U0w]=SURVIVED
  [U0e]=SURVIVED
  [U0o]=SURVIVED
  [U1_pf_l2]=KILLED
  [U2_tag_lie]=KILLED
  [U3_no_cmp]=SURVIVED
  [U3_no_cmp_w]=KILLED
  [U6_done_early]=KILLED
  [U8_busy_hole]=KILLED
  [U9_tag_err]=SURVIVED
  [U9_tag_err_e]=KILLED
  [U10_ssl_live]=KILLED
  [U12_tag_early]=SURVIVED
  [U12_tag_early_e]=KILLED
  [U13_no_inval]=SURVIVED
  [D0_bg]=SURVIVED
  [D0_bg_uerr]=SURVIVED
  [D0_bg_epoch]=SURVIVED
  [D0_bg_chk]=SURVIVED
  [D0_bg_pad]=SURVIVED
  [D0_bg_abort]=SURVIVED
  [D0_bg_hang]=SURVIVED
  [D0_bg_err]=SURVIVED
  [D0_bg_wdog]=SURVIVED
  [D1_nodrain_bg]=KILLED
  [D1_nodrain_bg_uerr]=KILLED
  [D1_nodrain_bg_abort]=KILLED
  [D2_errskip_bg]=SURVIVED
  [D2_errskip_bg_uerr]=KILLED
  [D2_errskip_bg_epoch]=KILLED
  [D2_errskip_bg_chk]=KILLED
  [D2_errskip_bg_pad]=KILLED
  [D2_errskip_bg_abort]=KILLED
  [D2_errskip_bg_hang]=KILLED
  [D3_no_errbg]=KILLED
  [D4_no_bgwdog]=KILLED
  [T0]=SURVIVED
  [T0n]=SURVIVED
  [T0j]=SURVIVED
  [T0L]=SURVIVED
  [T0Ln]=SURVIVED
  [T1_pf_l2]=KILLED
  [T1_pf_l2_N]=SURVIVED
  [T1_pf_l2_X]=KILLED
  [T1_pf_l2_C]=SURVIVED
  [T2_tag_lie]=KILLED
  [T2_tag_lie_N]=SURVIVED
  [T2_tag_lie_X]=SURVIVED
  [T2_tag_lie_C]=KILLED
  [T6_done_early]=SURVIVED
  [T7_arm_busy]=KILLED
  [T7_arm_busy_N]=SURVIVED
  [T7_arm_busy_X]=KILLED
  [T7_arm_busy_C]=SURVIVED
  [T4_nodrain]=SURVIVED
  [T4_nodrain_j]=SURVIVED
  [T4_nodrain_L]="KILLED(ABORT)"
  [T4b_blind_L]="KILLED(ABORT)"
  [T11_ar_withdraw]=SURVIVED
  [T11_ar_withdraw_j]=SURVIVED
  [T11_ar_withdraw_L]=SURVIVED
  [T12_no_hold_L]=SURVIVED
)
echo
echo "--- verdict table ---"
nok=0; nbad=0
for t in $(printf '%s\n' "${!EXPECT[@]}" | sort -V); do
  if [ -n "$ONLY" ]; then case " $ONLY " in *" $t "*) ;; *) continue ;; esac; fi
  got=$(awk -v t="$t" '$1 == t {print $2}' "$VERD" | tail -1)
  [ -n "$got" ] || got=NOTRUN
  if [ "$got" = "${EXPECT[$t]}" ]; then
    echo "MUTROW $t ${EXPECT[$t]} $got ok"; nok=$((nok + 1))
  else
    echo "MUTROW $t ${EXPECT[$t]} $got BAD"; nbad=$((nbad + 1))
  fi
done
for t in $(awk '{print $1}' "$VERD"); do
  [ -n "${EXPECT[$t]+x}" ] || { echo "MUTROW $t (none) $(awk -v t="$t" '$1 == t {print $2}' "$VERD" | tail -1) BAD"; nbad=$((nbad + 1)); }
done
if [ "$nbad" = 0 ] && [ "$nok" -gt 0 ]; then echo "MUTANTS_OK $nok"; else echo "MUTANTS_FAIL $nbad"; fi
echo "done.  scratch: $SCRATCH"
