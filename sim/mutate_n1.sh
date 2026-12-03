#!/usr/bin/env bash
# TEETH FOR THE N1 LEVERS (plan docs/superpowers/plans/2026-12-02-jc-n1-levers.md Task 12):
# unit B's adapter on the region file's group ports (rtl/gdn_bsplit.vhd GRP_WIDE, llama_top's
# B_GRP_WIDE), unit C's (llama_top's `gcr` under C_GRP_WIDE), the wgmux / rgmux / rgreg arms and
# `greq`'s properties for both, the two cycle checks (`bcyc`, `ccyc`), and the A engine's
# descriptor shape search (rtl/shape_search.vhd, SHAPE_FAST).
# mutate_norm_wide.sh's machinery; the rows run B on three clocks, whose time generics GHDL
# cannot override from the command line, so every row runs a wrapper (`tb_n1_mut`, written
# into the scratch tree by this script) holding tb_llama_top_bsplit's configuration fixed and
# passing the levers and the landmarks through.
#
# EVERY ROW HAS ATTRIBUTION CONTROLS, because a kill proves nothing about WHO made it:
#   <tag>_N   the SAME mutation with the lever OFF.  If it bites, an existing narrow row
#             catches it and the lever's rows get no credit.
#   <tag>_X   the SAME mutation, lever on, landmarks UNSET: if it still bites, the kill is a
#             structural property's (greq, a cycle check, a range), not the value gate's.
#   <tag>_G   mux rows: lever on, landmarks pinned, greq DISABLED WHOLE: the value gate alone.
#   <tag>_C   cycle rows: lever on, landmarks pinned, the cycle check DISABLED.
# A row that does NOT bite is reported under its own name and kept.
#
# Usage:  bash sim/mutate_n1.sh            Env: SCRATCH=<dir>  ONLY="<tag> ..." (exact tags)
# The run ends `MUTANTS_OK <n>` when every row that ran got its EXPECT verdict.
#
# NO HARDWARE.  GHDL only.  Nothing here opens a device, a cable or Vivado.
set -uo pipefail

if [ -z "${MUTN1_REPO:-}" ]; then
  MUTN1_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 2
  export MUTN1_REPO
fi
if [ -z "${MUTN1_SELF:-}" ] && [ -z "${MUTN1_NO_REEXEC:-}" ]; then
  _self="$(mktemp -t mutn1-self.XXXXXXXX.sh)" || exit 2
  cat "${BASH_SOURCE[0]}" > "$_self" || { rm -f "$_self"; exit 2; }
  if ! "${BASH:-/bin/bash}" -n "$_self" 2>/dev/null; then
    rm -f "$_self"; echo "mutate_n1.sh: the private copy does not parse." >&2; exit 2
  fi
  chmod 0700 "$_self"; export MUTN1_SELF="$_self"
  exec "${BASH:-/bin/bash}" "$_self" "$@"
fi
trap 'rm -f "${MUTN1_SELF:-}"' EXIT

cd "$MUTN1_REPO"
SCRATCH="${SCRATCH:-$(mktemp -d)}"
ONLY="${ONLY:-}"
mkdir -p "$SCRATCH"
VERD="$SCRATCH/verdicts.txt"
: > "$VERD"

FILES=$(sed -n '/^FILES="/,/"$/p' sim/mutate_llama_top_kv.sh | sed 's/FILES="//; s/"$//')
[ -n "$FILES" ] || { echo "could not read FILES from sim/mutate_llama_top_kv.sh"; exit 2; }
FILES=${FILES/rtl\/gdn_conv_tap_mem.vhd/rtl\/gdn_conv_tap_mem.vhd rtl\/gdn_conv_w_mem.vhd}

# THE WRAPPER.  tb_llama_top_bsplit's generics, fixed, with the time generics it needs; the
# levers and the landmarks are this entity's, so every row and control is one command line.
WRAP="$SCRATCH/tb_n1_mut.vhd"
cat > "$WRAP" <<'VHD'
library ieee; use ieee.std_logic_1164.all;
entity tb_n1_mut is
  generic(BW, CW, JCX : boolean := false;
          X0 : integer := integer'low;            -- tb_llama_top's own "unset" values
          XSUM, XALL, STEPH : integer := -1);
end entity;
architecture tb of tb_n1_mut is
  function sel(c : boolean; a, b : positive) return positive is
  begin if c then return a; end if; return b; end function;
begin
  u : entity work.tb_llama_top
    generic map(
      BLOCKS => 4, ATTN_INT => 4, NRUNS => 1, NTOK => 3, C_REAL => true, ATTN_HD => 16,
      NORM_REAL => true, NORM_ANCHOR => false, W_IMAGE => "llama_top_w_b4_pool.hex",
      MAXPOS => 8, B_STATE_AXI => true, B_SRC_REAL => true, B_CONST_HBM => true,
      B_CONST_IMAGE => "llama_top_const_b4.hex", NORM_W_IMAGE => "llama_top_nw_b4_ramp.hex",
      NORM_HBM => true, B_NWIDE => true, B_RECUR_LANES => 4, B_NB_ENG => 2,
      B_CLK_SPLIT => true, ACLK_HALF => 0.139 ns, BCLK_HALF => 0.278 ns,
      SWG_REAL => JCX, SWG_LANES => sel(JCX, 8, 1), SWG_WIDE => JCX,
      NORM_WIDE => JCX, NORM_LANES => sel(JCX, 8, 4), A_DRAIN_WIDE => JCX,
      B_GRP_WIDE => BW, C_GRP_WIDE => CW,
      EXP_X0 => X0, EXP_XSUM => XSUM, EXP_XALL => XALL, EXP_STEPH => STEPH);
end architecture;
VHD

# tb_llama_top_bsplit's landmarks (MEASURED 2026-11-29, Task 15 of the B lanes plan),
# duplicated here deliberately so a row cannot move with the wrapper; and the JC combination's
# (tb_llama_top_n1_jc0, MEASURED 2026-12-02).
LAND="-gX0=10278 -gXSUM=68620 -gXALL=18522 -gSTEPH=61131"
JCLAND="-gX0=9948 -gXSUM=83169 -gXALL=48981 -gSTEPH=71249"
STOP=900ms

TAIL_FILES="rtl/gdn_bsplit.vhd rtl/llama_top.vhd sim/tb_llama_top.vhd"
BASE_FILES=$(printf '%s\n' $FILES | grep -vx -e rtl/gdn_bsplit.vhd -e rtl/llama_top.vhd \
             -e sim/tb_llama_top.vhd)
BASE="$SCRATCH/_base"
build_base() {
  rm -rf "$BASE"; mkdir -p "$BASE"
  local f
  for f in $BASE_FILES; do
    if ! ghdl -a --std=08 -frelaxed --workdir="$BASE" "$f" >> "$BASE/analyze.log" 2>&1; then
      echo "BASE LIBRARY DID NOT ANALYSE at $f"; sed -n 1,6p "$BASE/analyze.log"; exit 2
    fi
  done
}

# mutate_n <tag> <file> <old> <new> <count> [<file> <old> <new> <count> ...]
mutate_n() {
  local tag="$1"; shift
  local dir="$SCRATCH/${tag}_src"
  rm -rf "$dir"; mkdir -p "$dir"
  python3 - "$dir" "$@" <<'PY'
import os, shutil, sys
dst = sys.argv[1]; rest = sys.argv[2:]
for f in ("rtl/gdn_bsplit.vhd", "rtl/llama_top.vhd"):
    shutil.copy(f, os.path.join(dst, os.path.basename(f)))
while rest:
    f, old, new, want = rest[0], rest[1], rest[2], int(rest[3]); rest = rest[4:]
    p = os.path.join(dst, os.path.basename(f))
    s = open(p).read()
    n = s.count(old)
    if n != want:
        sys.stderr.write("ANCHOR MATCHED %d TIMES IN %s, REQUIRED %d\n" % (n, f, want))
        sys.exit(2)
    open(p, "w").write(s.replace(old, new))
PY
  [ $? -ne 0 ] && { echo ""; return; }
  echo "$dir"
}

# row <tag> <desc> <mutdir|""> <generics...>.  Three-way verdict, as mutate_norm_wide.sh.
row() {
  local tag="$1" desc="$2" mutdir="$3"; shift 3
  if [ -n "$ONLY" ]; then
    case " $ONLY " in *" $tag "*) ;; *) return ;; esac
  fi
  local avail
  avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  while [ "$avail" -lt 6 ]; do
    echo "        (MemAvailable ${avail} GiB < 6, waiting 60 s before $tag)"
    sleep 60
    avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
  done
  local dir="$SCRATCH/$tag"
  rm -rf "$dir"; mkdir -p "$dir/run"
  cp -a "$BASE"/. "$dir"/ 2>/dev/null
  local f src
  for f in $TAIL_FILES "$WRAP"; do
    src="$f"
    [ -n "$mutdir" ] && [ -r "$mutdir/$(basename "$f")" ] && src="$mutdir/$(basename "$f")"
    if ! ghdl -a --std=08 -frelaxed --workdir="$dir" "$src" >> "$dir/analyze.log" 2>&1; then
      echo "$tag  DID NOT ANALYZE (a mutation that will not compile has tested nothing)  -- $desc"
      echo "$tag DID_NOT_ANALYZE" >> "$VERD"
      sed -n 1,4p "$dir/analyze.log"; return
    fi
  done
  local h
  for h in llama_top_w_b4_pool.hex llama_top_nw_b4_ramp.hex llama_top_const_b4.hex; do
    ln -sfn "$PWD/sim/$h" "$dir/run/" 2>/dev/null
  done
  ( cd "$dir/run" && ulimit -s unlimited && timeout -k 5 3600 ghdl -r --std=08 -frelaxed \
      --workdir=.. tb_n1_mut "$@" --max-stack-alloc=0 --stop-time="$STOP" > run.log 2>&1 )
  if grep -aq "tb_llama_top RESULT: PASS" "$dir/run/run.log"; then
    echo "$tag  SURVIVED   -- $desc"; echo "$tag SURVIVED" >> "$VERD"
  elif ! grep -aq "tb_llama_top RESULT" "$dir/run/run.log"; then
    echo "$tag  KILLED(ABORT) -- no RESULT line: the SIMULATOR noticed, not the gate -- $desc"
    echo "$tag KILLED(ABORT)" >> "$VERD"
  else
    echo "$tag  KILLED     -- $desc"; echo "$tag KILLED" >> "$VERD"
  fi
  grep -a "P14 landmarks measured" "$dir/run/run.log" | head -1 | sed 's/^/        /' | cut -c1-200
  grep -a "group WRITE port\|group READ port\|group port\|cycle model" "$dir/run/run.log" \
    | head -1 | sed 's/^.*report note): //; s/^.*failure): /        GUARD: /' | cut -c1-170
  grep -a "BW_CYC\|CW_CYC" "$dir/run/run.log" | head -2 | sed 's/^.*\(.W_CYC\)/        \1/' | cut -c1-120
}

B=rtl/gdn_bsplit.vhd
L=rtl/llama_top.vhd
BWON="-gBW=true"; BWOFF="-gBW=false"
CWON="-gCW=true"; CWOFF="-gCW=false"

# ---- anchors ----------------------------------------------------------------------------
B_ZSRC_OLD="                  mz_gdata <= bg_edata(ZGL*16-1 downto 0);"
B_ZSRC_NEW="                  mz_gdata <= bg_xdata(ZGL*16-1 downto 0);"
B_ZGATE_OLD="                if wg < ZG then
                  mz_gwe   <= '1';"
B_ZGATE_NEW="                if true then
                  mz_gwe   <= '1';"
B_SUBORD_OLD="                mq_gdata <= xv((ws+1)*QGL*16-1 downto ws*QGL*16);"
B_SUBORD_NEW="                mq_gdata <= xv((SUB-ws)*QGL*16-1 downto (SUB-1-ws)*QGL*16);"
B_QWA_OLD="              wd := wg*SUB + ws;"
B_QWA_NEW="              wd := wg*SUB;"
B_TAIL_OLD="              if k*LANES + i < j_rows then bg_wbe_l(i) <= '1'; else bg_wbe_l(i) <= '0'; end if;"
B_TAIL_NEW="              bg_wbe_l(i) <= '1';"
B_YADDR_OLD="            bg_waddr_l <= to_unsigned(k, GA_W);"
B_YADDR_NEW="            bg_waddr_l <= to_unsigned((k + 1) mod YW, GA_W);"
B_EXPSW_OLD="              bet_e <= resize(exp_rd_data, 8);
              k := 0;
              exp_reg_l <= to_unsigned(R_ALPHA, 8);
              st := S_WAE;"
B_EXPSW_NEW="              alp_e <= resize(exp_rd_data, 8);
              k := 0;
              exp_reg_l <= to_unsigned(R_ALPHA, 8);
              st := S_WAE;"
B_EXPSW2_OLD="            alp_e <= resize(exp_rd_data, 8);
            st := S_XGO;"
B_EXPSW2_NEW="            bet_e <= resize(exp_rd_data, 8);
            st := S_XGO;"
B_BALANE_OLD="              ma_gdata <= xv((ws+1)*16-1 downto ws*16);"
B_BALANE_NEW="              ma_gdata <= xv((LANES-ws)*16-1 downto (LANES-1-ws)*16);"
B_STALL_OLD="            if k = QG*SUB + 1 then"
B_STALL_NEW="            if k = QG*SUB + 2 then"
B_BCYC_OLD="  bcyc : process(clk) is
    variable cyc, t0, t1, pre, rows : integer := 0;
    variable inj, dr : boolean := false;
    variable wpre, wdr : integer;
  begin
    if rising_edge(clk) then"
B_BCYC_NEW="  bcyc : process(clk) is
    variable cyc, t0, t1, pre, rows : integer := 0;
    variable inj, dr : boolean := false;
    variable wpre, wdr : integer;
  begin
    if false then"
L_BW_OLD="    elsif B_GRP_WIDE and act_unit = U_B then
      w_we   <= bgw_we;"
L_BW_NEW="    elsif B_GRP_WIDE and act_unit = U_C then
      w_we   <= bgw_we;"
L_BRG_OLD="    if B_GRP_WIDE and act_unit = U_B then
      rg_rega <= bgr_rega;"
L_BRG_NEW="    if B_GRP_WIDE and act_unit = U_C then
      rg_rega <= bgr_rega;"
# (Vivado row 2, 2026-12-02: the planes are word memories under C_GRP_WIDE, written a word a
# cycle; M12 writes V's word from K's operand, M13 reverses the lanes at the word read, M22
# breaks the read's hold by updating the lane index when re = '0'.)
C_KVSW_OLD="kvw_we <= '1'; kvw_wa <= k-2; kiw_wd <= x_rdata; viw_wd <= e_rdata;"
C_KVSW_NEW="kvw_we <= '1'; kvw_wa <= k-2; kiw_wd <= x_rdata; viw_wd <= x_rdata;"
C_QLANE_OLD="      qg_rdata  <= signed(qgw_rw((qgw_ln+1)*MANT_W-1 downto qgw_ln*MANT_W));"
C_QLANE_NEW="      qg_rdata  <= signed(qgw_rw((LANES-qgw_ln)*MANT_W-1 downto (LANES-1-qgw_ln)*MANT_W));"
C_HOLD_OLD="            qgw_ln <= to_integer(qg_raddr) mod LANES;
          end if;"
C_HOLD_NEW="          end if;
          qgw_ln <= to_integer(qg_raddr) mod LANES;"
C_YADDR_OLD="              cgw_addr <= to_unsigned(r, GA_W);"
C_YADDR_NEW="              cgw_addr <= to_unsigned((r + 1) mod C_GY, GA_W);"
C_NOWAIT_OLD="                if C_GRP_WIDE then st := S_WDW; else st := S_DRAIN; end if;"
C_NOWAIT_NEW="                if C_GRP_WIDE then st := S_WDRAIN; if C_GY > 1 then cyb_ra <= 1; end if; else st := S_DRAIN; end if;"
C_STALL_OLD="              if k = C_GQ+1 then"
C_STALL_NEW="              if k = C_GQ+2 then"
C_CCYC_OLD="    ccyc : process(clk) is
      variable cyc, t0, t1, pre, rows : integer := 0;
      variable inj, ran, dr : boolean := false;
      variable wpre, wdr : integer;
    begin
      if rising_edge(clk) then"
C_CCYC_NEW="    ccyc : process(clk) is
      variable cyc, t0, t1, pre, rows : integer := 0;
      variable inj, ran, dr : boolean := false;
      variable wpre, wdr : integer;
    begin
      if false then"
L_CW_OLD="    elsif C_GRP_WIDE and act_unit = U_C then
      w_we   <= cgw_we;"
L_CW_NEW="    elsif C_GRP_WIDE and act_unit = U_B then
      w_we   <= cgw_we;"
L_CRG_OLD="    elsif C_GRP_WIDE and act_unit = U_C then
      rg_rega <= cgr_rega;"
L_CRG_NEW="    elsif C_GRP_WIDE and act_unit = U_B then
      rg_rega <= cgr_rega;"
S_GREQ_OLD="  greq : process(clk) is
    variable nw : natural;
    variable a_sel, s_sel, ar_sel, n_sel, b_sel, c_sel : boolean;
  begin
    if rising_edge(clk) then"
S_GREQ_NEW="  greq : process(clk) is
    variable nw : natural;
    variable a_sel, s_sel, ar_sel, n_sel, b_sel, c_sel : boolean;
  begin
    if false then"

# trio <tag> <desc> <on> <off> <land> <file> <old> <new> <count>
trio() {
  local tag="$1" desc="$2" on="$3" off="$4" land="$5"; shift 5
  local D
  D=$(mutate_n "$tag" "$@")
  [ -n "$D" ] || { echo "$tag  ANCHOR FAILED -- $desc"; echo "$tag ANCHOR_FAILED" >> "$VERD"; return; }
  row "$tag"     "$desc"                                         "$D" $on  $land
  row "${tag}_N" "  control: same mutation, lever OFF"           "$D" $off $land
  row "${tag}_X" "  control: same mutation, lever on, landmarks UNSET" "$D" $on
}
# cyc <tag> <desc> <on> <land> <ctl-old> <ctl-new> <file> <old> <new> <count>: + the _C control
cyc() {
  local tag="$1" desc="$2" on="$3" land="$4" cold="$5" cnew="$6" cf="$7"; shift 7
  local D
  D=$(mutate_n "$tag" "$cf" "$@")
  [ -n "$D" ] || { echo "$tag  ANCHOR FAILED"; echo "$tag ANCHOR_FAILED" >> "$VERD"; return; }
  row "$tag" "$desc" "$D" $on $land
  D=$(mutate_n "${tag}c" "$cf" "$@" "$cf" "$cold" "$cnew" 1)
  [ -n "$D" ] || { echo "${tag}_C  ANCHOR FAILED"; echo "${tag}_C ANCHOR_FAILED" >> "$VERD"; return; }
  row "${tag}_C" "  control: same mutation, the cycle check DISABLED" "$D" $on $land
}
# mux <tag> <desc> <on> <off> <land> <file> <old> <new>: + _N, _G
mux() {
  local tag="$1" desc="$2" on="$3" off="$4" land="$5" f="$6" old="$7" new="$8"
  local D
  D=$(mutate_n "$tag" "$f" "$old" "$new" 1)
  [ -n "$D" ] || { echo "$tag  ANCHOR FAILED"; echo "$tag ANCHOR_FAILED" >> "$VERD"; return; }
  row "$tag"     "$desc" "$D" $on $land
  row "${tag}_N" "  control: same mutation, lever OFF" "$D" $off $land
  D=$(mutate_n "${tag}g" "$f" "$old" "$new" 1 "$L" "$S_GREQ_OLD" "$S_GREQ_NEW" 1)
  [ -n "$D" ] || { echo "${tag}_G  ANCHOR FAILED"; echo "${tag}_G ANCHOR_FAILED" >> "$VERD"; return; }
  row "${tag}_G" "  control: same mutation, landmarks PINNED, greq DISABLED WHOLE" "$D" $on $land
}

echo "=== teeth for the N1 levers (B_GRP_WIDE, C_GRP_WIDE, SHAPE_FAST) ==="
echo "scratch: $SCRATCH"
build_base
echo "base library analysed"
echo
echo "--- controls: the clean design must PASS on every configuration ---"
row S0b  "CONTROL: clean, B_GRP_WIDE on, bsplit landmarks"          "" $BWON  $LAND
row S0c  "CONTROL: clean, C_GRP_WIDE on, bsplit landmarks"          "" $CWON  $LAND
row S0n  "CONTROL: clean, both off, bsplit landmarks"               "" $BWOFF $LAND
row S0j  "CONTROL: clean, the JC combination with both on"          "" $BWON $CWON -gJCX=true $JCLAND

echo
echo "--- unit B's adapter (rtl/gdn_bsplit.vhd GRP_WIDE) ---"
trio M1_z_from_q "z written from the q/k/v operand (x) instead of z's (e)" "$BWON" "$BWOFF" "$LAND" \
     "$B" "$B_ZSRC_OLD" "$B_ZSRC_NEW" 1
trio M2_z_ungated "z written for every paired group, past z's end (Fable Q6.1)" "$BWON" "$BWOFF" "$LAND" \
     "$B" "$B_ZGATE_OLD" "$B_ZGATE_NEW" 1
trio M3_sub_order "a group's two qkv sub-writes in reverse lane order" "$BWON" "$BWOFF" "$LAND" \
     "$B" "$B_SUBORD_OLD" "$B_SUBORD_NEW" 1
trio M4_qkv_word "the qkv word address drops the sub-write (both halves to one word)" "$BWON" "$BWOFF" "$LAND" \
     "$B" "$B_QWA_OLD" "$B_QWA_NEW" 1
trio M5_alpha_lane "alpha's lane taken in reverse inside its group" "$BWON" "$BWOFF" "$LAND" \
     "$B" "$B_BALANE_OLD" "$B_BALANE_NEW" 1
trio M6_exp_swap "beta's and alpha's exponents swapped" "$BWON" "$BWOFF" "$LAND" \
     "$B" "$B_EXPSW_OLD" "$B_EXPSW_NEW" 1 "$B" "$B_EXPSW2_OLD" "$B_EXPSW2_NEW" 1
trio M7_y_tail "y's lane enables all on (the tail mask dropped)" "$BWON" "$BWOFF" "$LAND" \
     "$B" "$B_TAIL_OLD" "$B_TAIL_NEW" 1
trio M8_y_addr "y's group address one group ahead (rotated)" "$BWON" "$BWOFF" "$LAND" \
     "$B" "$B_YADDR_OLD" "$B_YADDR_NEW" 1
cyc  M9_b_stall "one idle cycle at the end of the paired read (values unchanged)" "$BWON" "$LAND" \
     "$B_BCYC_OLD" "$B_BCYC_NEW" "$B" "$B_STALL_OLD" "$B_STALL_NEW" 1
mux  M10_b_wmux "the group WRITE mux's B arm selects on U_C" "$BWON" "$BWOFF" "$LAND" "$L" "$L_BW_OLD" "$L_BW_NEW"
mux  M11_b_rgreg "the read-region mux's B arm selects on U_C (B reads the D-vec operands)" "$BWON" "$BWOFF" "$LAND" "$L" "$L_BRG_OLD" "$L_BRG_NEW"

echo
echo "--- unit C's adapter (gcr under C_GRP_WIDE) ---"
trio M12_kv_swap "V written from K's operand (x) instead of V's (e)" "$CWON" "$CWOFF" "$LAND" \
     "$L" "$C_KVSW_OLD" "$C_KVSW_NEW" 1
trio M13_q_lanes "q|gate's lanes reversed inside each group (at the word read)" "$CWON" "$CWOFF" "$LAND" \
     "$L" "$C_QLANE_OLD" "$C_QLANE_NEW" 1
trio M14_cy_addr "C's y group address one group ahead (rotated)" "$CWON" "$CWOFF" "$LAND" \
     "$L" "$C_YADDR_OLD" "$C_YADDR_NEW" 1
trio M15_cy_nowait "C's drain without the one-edge wait for the last y write" "$CWON" "$CWOFF" "$LAND" \
     "$L" "$C_NOWAIT_OLD" "$C_NOWAIT_NEW" 1
cyc  M16_c_stall "one idle cycle at the end of C's q|gate read (values unchanged)" "$CWON" "$LAND" \
     "$C_CCYC_OLD" "$C_CCYC_NEW" "$L" "$C_STALL_OLD" "$C_STALL_NEW" 1
mux  M17_c_wmux "the group WRITE mux's C arm selects on U_B" "$CWON" "$CWOFF" "$LAND" "$L" "$L_CW_OLD" "$L_CW_NEW"
mux  M18_c_rgreg "the read-region mux's C arm selects on U_B" "$CWON" "$CWOFF" "$LAND" "$L" "$L_CRG_OLD" "$L_CRG_NEW"
trio M22_c_hold "q|gate's lane index updated when re = '0' (the read's hold broken)" "$CWON" "$CWOFF" "$LAND" \
     "$L" "$C_HOLD_OLD" "$C_HOLD_NEW" 1

echo
echo "--- the A engine's shape search (rtl/shape_search.vhd), against tb_shape_search ---"
ss_row() {   # ss_row <tag> <desc> <old> <new>: tb_shape_search on a mutated copy
  local tag="$1" desc="$2" old="$3" new="$4"
  if [ -n "$ONLY" ]; then case " $ONLY " in *" $tag "*) ;; *) return ;; esac; fi
  local dir="$SCRATCH/$tag"; rm -rf "$dir"; mkdir -p "$dir"
  python3 - rtl/shape_search.vhd "$dir/shape_search.vhd" "$old" "$new" <<'PY' || { echo "$tag ANCHOR_FAILED" >> "$VERD"; echo "$tag  ANCHOR FAILED"; return; }
import sys
s = open(sys.argv[1]).read()
if sys.argv[3] and s.count(sys.argv[3]) != 1:
    sys.exit(2)
open(sys.argv[2], "w").write(s.replace(sys.argv[3], sys.argv[4]) if sys.argv[3] else s)
PY
  ghdl -a --std=08 -frelaxed --workdir="$dir" "$dir/shape_search.vhd" sim/tb_shape_search.vhd \
    > "$dir/analyze.log" 2>&1 || { echo "$tag DID_NOT_ANALYZE" >> "$VERD"; return; }
  ( cd "$dir" && timeout 600 ghdl -r --std=08 -frelaxed tb_shape_search > run.log 2>&1 )
  if grep -aq "tb_shape_search RESULT: PASS" "$dir/run.log"; then
    echo "$tag  SURVIVED   -- $desc"; echo "$tag SURVIVED" >> "$VERD"
  elif grep -aq "tb_shape_search RESULT" "$dir/run.log"; then
    echo "$tag  KILLED     -- $desc"; echo "$tag KILLED" >> "$VERD"
  else
    echo "$tag  KILLED(ABORT) -- $desc"; echo "$tag KILLED(ABORT)" >> "$VERD"
  fi
}
ss_row S0s "CONTROL: clean shape_search" "" ""
ss_row M19_ss_le "the search accepts t*D = n (<= for <): ceil off by one on exact multiples" \
       "        if cand < nn then" "        if cand <= nn then"
ss_row M20_ss_nb "the search stops one bit early (b = 1 ends it)" \
       "        if b = 0 then" "        if b = 1 then"
ss_row M21_ss_zero "n = 0 answers 1" "          if nn = 0 then q <= 0; else q <= t + 1; end if;" \
       "          q <= t + 1;"

# ---- the verdict table: MEASURED by this script's first full run (n1 ledger) -------------
declare -A EXPECT=(
  [S0b]=SURVIVED
  [S0c]=SURVIVED
  [S0n]=SURVIVED
  [S0j]=SURVIVED
  [M1_z_from_q]=KILLED
  [M1_z_from_q_N]=SURVIVED
  [M1_z_from_q_X]=SURVIVED
  [M2_z_ungated]=SURVIVED
  [M2_z_ungated_N]=SURVIVED
  [M2_z_ungated_X]=SURVIVED
  [M3_sub_order]=KILLED
  [M3_sub_order_N]=SURVIVED
  [M3_sub_order_X]=KILLED
  [M4_qkv_word]=KILLED
  [M4_qkv_word_N]=SURVIVED
  [M4_qkv_word_X]=KILLED
  [M5_alpha_lane]=KILLED
  [M5_alpha_lane_N]=SURVIVED
  [M5_alpha_lane_X]=SURVIVED
  [M6_exp_swap]=SURVIVED
  [M6_exp_swap_N]=SURVIVED
  [M6_exp_swap_X]=SURVIVED
  [M7_y_tail]=SURVIVED
  [M7_y_tail_N]=SURVIVED
  [M7_y_tail_X]=SURVIVED
  [M8_y_addr]=KILLED
  [M8_y_addr_N]=SURVIVED
  [M8_y_addr_X]=SURVIVED
  [M9_b_stall]="KILLED(ABORT)"
  [M9_b_stall_C]=SURVIVED
  [M10_b_wmux]="KILLED(ABORT)"
  [M10_b_wmux_N]=SURVIVED
  [M10_b_wmux_G]=KILLED
  [M11_b_rgreg]="KILLED(ABORT)"
  [M11_b_rgreg_N]=SURVIVED
  [M11_b_rgreg_G]=KILLED
  [M12_kv_swap]=KILLED
  [M12_kv_swap_N]=SURVIVED
  [M12_kv_swap_X]=SURVIVED
  [M13_q_lanes]=KILLED
  [M13_q_lanes_N]=SURVIVED
  [M13_q_lanes_X]=SURVIVED
  [M14_cy_addr]=KILLED
  [M14_cy_addr_N]=SURVIVED
  [M14_cy_addr_X]=SURVIVED
  [M15_cy_nowait]="KILLED(ABORT)"
  [M15_cy_nowait_N]=SURVIVED
  [M15_cy_nowait_X]="KILLED(ABORT)"
  [M16_c_stall]="KILLED(ABORT)"
  # 3bbabdc7: the extra S_WQG cycle now writes word k-2 = C_GQ, past qgw_wa's range, and GHDL
  # aborts on the bound (MEASURED 2026-12-02, llama_top.vhd qgw_wa <= k-2); the per-lane
  # `< QGN` guard that made it value-neutral went with the element loop.  The kill is still
  # the main row's; this control now also dies on a range, not on the cycle check alone.
  [M16_c_stall_C]="KILLED(ABORT)"
  [M17_c_wmux]="KILLED(ABORT)"
  [M17_c_wmux_N]=SURVIVED
  [M17_c_wmux_G]=KILLED
  [M18_c_rgreg]="KILLED(ABORT)"
  [M18_c_rgreg_N]=SURVIVED
  [M18_c_rgreg_G]=KILLED
  # EQUIVALENT by construction: attn_block writes qg_raddr only together with qg_re = '1'
  # (attn_block.vhd P_* loads and P_GAT1), so the lane index computed while re = '0' is the
  # one already held.  Kept as the record that the hold is not exercised (MEASURED 2026-12-02).
  [M22_c_hold]=SURVIVED
  [M22_c_hold_N]=SURVIVED
  [M22_c_hold_X]=SURVIVED
  [S0s]=SURVIVED
  [M19_ss_le]=KILLED
  [M20_ss_nb]=KILLED
  [M21_ss_zero]=KILLED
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
