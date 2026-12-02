#!/usr/bin/env bash
# TEETH FOR THE NORM ON THE REGION FILE'S GROUP PORTS -- rtl/llama_top.vhd's NORM_WIDE arm
# (`gvr`'s wide S_RD / S_WR, the wide HBM gain drain in `gwh`, the fourth client of `wgmux` /
# `rgmux`, `greq`'s norm properties and the `ncyc` cycle check).  Plan
# docs/superpowers/plans/2026-12-02-jc-norm-wide.md Task 12, spec 2026-12-02-jc-norm-wide-design.
# mutate_swg_wide.sh's machinery, unchanged in shape.
#
# EVERY ROW HAS ATTRIBUTION CONTROLS, because a kill proves nothing about WHO made it:
#   <tag>_N   the SAME mutation with NORM_WIDE FALSE and NORM_LANES STILL 8 (one axis).  If
#             it bites, an existing narrow row catches it and the new rows get no credit.
#   <tag>_X   the SAME mutation, wide, with the four landmarks UNSET.  If it still bites, the
#             kill belongs to a structural property (greq, the cycle check, a range), not to
#             the value gate.
#   <tag>_Q   NORM_LANES 4 (sub-group geometry) where the mutant is a no-op at 8.
#   <tag>_G   for the mux rows: wide, landmarks unset, greq DISABLED WHOLE -- the control for
#             the new greq properties.
#   <tag>_L   for the drain rows: wide with the bench's bst slave at a 40-cycle read latency,
#             where only the cycle check (`ncyc`) can see a slower drain.
#
# A row that does NOT bite is reported under its own name and kept.
#
# Usage:  bash sim/mutate_norm_wide.sh
# Env:    SCRATCH=<dir>   ONLY="<tag> <tag> ..."   (EXACT tags, space separated)
#
# THE VERDICT TABLE.  Every row's verdict is compared with EXPECT below, MEASURED 2026-12-02
# by this script's first full run (recorded in the plan ledger).  The run ends `MUTANTS_OK <n>`
# when every row that ran got its expected verdict, else `MUTANTS_FAIL <n bad>`.
#
# NO HARDWARE.  GHDL only.  Nothing here opens a device, a cable or Vivado.
set -uo pipefail

# SELF-ISOLATION.  bash reads a script by BYTE OFFSET as it executes, so an
# edit under a running instance resumes it mid-token.  Same guard, same
# reason, as sim/mutate_a_drain_wide.sh and sim/regress.sh.
if [ -z "${MUTNW_REPO:-}" ]; then
  MUTNW_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 2
  export MUTNW_REPO
fi
if [ -z "${MUTNW_SELF:-}" ] && [ -z "${MUTNW_NO_REEXEC:-}" ]; then
  _self="$(mktemp -t mutnw-self.XXXXXXXX.sh)" || exit 2
  cat "${BASH_SOURCE[0]}" > "$_self" || { rm -f "$_self"; exit 2; }
  if ! "${BASH:-/bin/bash}" -n "$_self" 2>/dev/null; then
    rm -f "$_self"
    echo "mutate_norm_wide.sh: the private copy does not parse." >&2
    exit 2
  fi
  chmod 0700 "$_self"; export MUTNW_SELF="$_self"
  exec "${BASH:-/bin/bash}" "$_self" "$@"
fi
trap 'rm -f "${MUTNW_SELF:-}"' EXIT

cd "$MUTNW_REPO"
SCRATCH="${SCRATCH:-$(mktemp -d)}"
ONLY="${ONLY:-}"
mkdir -p "$SCRATCH"
VERD="$SCRATCH/verdicts.txt"
: > "$VERD"

FILES=$(sed -n '/^FILES="/,/"$/p' sim/mutate_llama_top_kv.sh | sed 's/FILES="//; s/"$//')
[ -n "$FILES" ] || { echo "could not read FILES from sim/mutate_llama_top_kv.sh"; exit 2; }
# The same stale-list workaround sim/mutate_a_drain_wide.sh documents: the
# shared list predates subsystem B's constants path and omits gdn_conv_w_mem,
# so reading it verbatim gives `unit "gdn_conv_w_mem" not found` and every row
# reports DID NOT ANALYZE, which looks like a mutation result and is not.
# INSERTED, not appended: GHDL analyses in order.
FILES=${FILES/rtl\/gdn_conv_tap_mem.vhd/rtl\/gdn_conv_tap_mem.vhd rtl\/gdn_conv_w_mem.vhd}

# `sim/tb_llama_top_normhbm.vhd`'s generic set, spelled as that wrapper and as
# `sim/tb_llama_top_normwide*.vhd` spell it.  The wide rows differ from it in NORM_WIDE,
# NORM_LANES and BST_RD_LAT and in nothing else.
G_NRM="-gBLOCKS=4 -gATTN_INT=4 -gNRUNS=2 -gC_REAL=true -gATTN_HD=16
       -gNORM_REAL=true -gNORM_ANCHOR=false -gNORM_HBM=true
       -gW_IMAGE=llama_top_w_b4_pool.hex -gNORM_W_IMAGE=llama_top_nw_b4_mean.hex"
WIDE="-gNORM_LANES=8 -gNORM_WIDE=true"
# `_N`: the SAME mutation with NORM_WIDE FALSE and NORM_LANES STILL 8 -- one axis.
NARROW="-gNORM_LANES=8 -gNORM_WIDE=false"
# NORM_LANES 4 with LANES 8: the SUB-GROUP geometry, where `lane0` is not identically zero
# and `nrw_be` masks half the group.  Several mutants are unreachable at 8 and reachable here.
QUART="-gNORM_LANES=4 -gNORM_WIDE=true"
# the bench's bst slave at a pipelined 40-cycle read latency: the gain drain's starving case
LAT="-gBST_RD_LAT=40"
# The JC levers card's group-port clients together (sim/tb_llama_top_normw_jc.vhd): the
# SwiGLU wide at 8 lanes and A's wide drain beside the norm.  Its own landmarks.
JCX="-gSWG_REAL=true -gSWG_LANES=8 -gSWG_WIDE=true -gA_DRAIN_WIDE=true"
JCLAND="-gEXP_X0=-32675 -gEXP_XSUM=91472 -gEXP_XALL=91472 -gEXP_STEPH=47801"
# tb_llama_top_normhbm's landmarks, MEASURED 2026-09-23 on the narrow tree; duplicated from
# the wrapper deliberately, so a row cannot move with the wrapper.
LAND="-gEXP_X0=-16350 -gEXP_XSUM=90889 -gEXP_XALL=90889 -gEXP_STEPH=18618"
STOP=900ms

TAIL_FILES="rtl/llama_top.vhd sim/tb_llama_top.vhd"
BASE_FILES=$(printf '%s\n' $FILES | grep -vx -e rtl/llama_top.vhd -e sim/tb_llama_top.vhd)
BASE="$SCRATCH/_base"
build_base() {
  rm -rf "$BASE"; mkdir -p "$BASE"
  local f
  for f in $BASE_FILES; do
    if ! ghdl -a --std=08 -frelaxed --workdir="$BASE" "$f" \
         >> "$BASE/analyze.log" 2>&1; then
      echo "BASE LIBRARY DID NOT ANALYSE at $f -- every row below would be a"
      echo "DID NOT ANALYZE, which looks like a mutation result and is not."
      sed -n 1,6p "$BASE/analyze.log"; exit 2
    fi
  done
}

# ---------------------------------------------------------------------------
# mutate_n <tag> <old> <new> <count> [<old2> <new2> <count2>]
# REQUIRED occurrence count, so a partial edit is an error and not a verdict.
# ---------------------------------------------------------------------------
mutate_n() {
  local tag="$1"; shift
  local dir="$SCRATCH/${tag}_src"
  rm -rf "$dir"; mkdir -p "$dir"
  python3 - rtl/llama_top.vhd "$dir/llama_top.vhd" "$@" <<'PY'
import sys
src, dst = sys.argv[1:3]
rest = sys.argv[3:]
s = open(src).read()
while rest:
    old, new, want = rest[0], rest[1], int(rest[2]); rest = rest[3:]
    n = s.count(old)
    if n != want:
        sys.stderr.write("ANCHOR MATCHED %d TIMES, REQUIRED %d\n" % (n, want))
        sys.exit(2)
    s = s.replace(old, new)
open(dst, "w").write(s)
PY
  [ $? -ne 0 ] && { echo ""; return; }
  echo "$dir"
}

# ---------------------------------------------------------------------------
# row <tag> <desc> <mutdir|""> <generics...>
# THE VERDICT IS THREE-WAY.  A run that DIED printed no RESULT line, and
# folding that into KILLED credits the value gate with a detection the
# SIMULATOR made.
# ---------------------------------------------------------------------------
row() {
  local tag="$1" desc="$2" mutdir="$3"; shift 3
  if [ -n "$ONLY" ]; then
    case " $ONLY " in *" $tag "*) ;; *) return ;; esac
  fi
  local dir="$SCRATCH/$tag"
  rm -rf "$dir"; mkdir -p "$dir/run"
  cp -a "$BASE"/. "$dir"/ 2>/dev/null
  local f src
  for f in $TAIL_FILES; do
    src="$f"
    [ -n "$mutdir" ] && [ -r "$mutdir/$(basename "$f")" ] \
        && src="$mutdir/$(basename "$f")"
    if ! ghdl -a --std=08 -frelaxed --workdir="$dir" "$src" \
         >> "$dir/analyze.log" 2>&1; then
      echo "$tag  DID NOT ANALYZE (a mutation that will not compile has tested nothing)  -- $desc"
      sed -n 1,4p "$dir/analyze.log"; return
    fi
  done
  ln -sfn "$PWD/sim/llama_top_w_b4_pool.hex"  "$dir/run/" 2>/dev/null
  ln -sfn "$PWD/sim/llama_top_nw_b4_mean.hex" "$dir/run/" 2>/dev/null
  ( cd "$dir/run" && timeout -k 5 3600 ghdl -r --std=08 -frelaxed \
      --workdir=.. tb_llama_top "$@" --max-stack-alloc=0 \
      --stop-time="$STOP" > run.log 2>&1 )
  if grep -aq "tb_llama_top RESULT: PASS" "$dir/run/run.log"; then
    echo "$tag  SURVIVED   -- $desc"; echo "$tag SURVIVED" >> "$VERD"
  elif ! grep -aq "tb_llama_top RESULT" "$dir/run/run.log"; then
    echo "$tag  KILLED(ABORT) -- no RESULT line: the SIMULATOR noticed, not the gate -- $desc"
    echo "$tag KILLED(ABORT)" >> "$VERD"
  else
    echo "$tag  KILLED     -- $desc"; echo "$tag KILLED" >> "$VERD"
  fi
  grep -a "P14 landmarks measured" "$dir/run/run.log" \
    | head -1 | sed 's/^/        /' | cut -c1-200
  grep -a "group WRITE port\|group READ port\|region lock" "$dir/run/run.log" \
    | head -1 | sed 's/^/        GUARD: /' | cut -c1-160
  grep -a "descriptor latency" "$dir/run/run.log" | tail -1 \
    | sed 's/^.*completions, /        cycles(last run) /' | cut -c1-80
  grep -a "NORMW_CYC" "$dir/run/run.log" | head -1 | sed 's/^.*NORMW_CYC/        NORMW_CYC/' | cut -c1-160
  grep -a "norm's read phase\|norm's write-back\|norm's HBM gain drain" "$dir/run/run.log" \
    | head -1 | sed 's/^/        CYCLE: /' | cut -c1-160
}

# ---- the anchors, each written once so a row and its controls cannot drift.
N_RDA_OLD="                    nrr_addr <= to_unsigned((k*NORM_LANES)/LANES, GA_W);"
N_RDA_NEW="                    nrr_addr <= to_unsigned(k, GA_W);"
N_WRA_OLD="                    nrw_addr <= to_unsigned((kw*NORM_LANES)/LANES, GA_W);"
N_WRA_NEW="                    nrw_addr <= to_unsigned(kw, GA_W);"
N_LANE0_OLD="                    lane0 := ((k-2)*NORM_LANES) mod LANES;"
N_LANE0_NEW="                    lane0 := ((k-1)*NORM_LANES) mod LANES;"
N_SKEW_OLD="                      xs := signed(x_rdata((lane0+i+1)*MANT_W-1 downto (lane0+i)*MANT_W));"
N_SKEW_NEW="                      xs := signed(x_rdata((lane0+NORM_LANES-i)*MANT_W-1 downto (lane0+NORM_LANES-1-i)*MANT_W));"
N_BEALL_OLD="                      if i >= lane0 and i < lane0 + NORM_LANES then
                        nrw_be(i) <= '1';"
N_BEALL_NEW="                      if i >= lane0 then
                        nrw_be(i) <= '1';"
N_SB_OLD="                hcnt <= SB;"
N_SB_NEW="                hcnt <= 16;"
N_WBE_OLD="            if gwe_r = '1' and gwa_r = NN-NORM_LANES then"
# FOUR groups early, not one: one group early is EQUIVALENT (MEASURED 2026-12-02, it survived
# every arm even with the gain-write count in ncyc): wbusy -> S_GO -> r_go is two edges, so the
# last group still lands before r_go.  Four is inside the bench's reach (8 groups a row at L 8).
N_WBE_NEW="            if gwe_r = '1' and gwa_r = NN-4*NORM_LANES then"
N_NFO_OLD="          if w then return 4; end if;
          return 2;"
N_NFO_NEW="          if w then return 1; end if;
          return 2;"
N_LAT_OLD="                  if k >= 2 then
                    lane0 := ((k-2)*NORM_LANES) mod LANES;"
N_LAT_NEW="                  if k >= 1 then
                    lane0 := ((k-2+1)*NORM_LANES) mod LANES;"
N_SSQ_OLD="                      sqp := xs * xs;
                      ssq := ssq + unsigned(resize(sqp, 64));"
N_SSQ_NEW="                      sqp := xs * xs;"
N_WSEL_OLD="    elsif NORM_WIDE and act_unit = U_V and act_vop = V_NORM then
      w_we   <= nrw_we;"
N_WSEL_NEW="    elsif NORM_WIDE and act_unit = U_V then
      w_we   <= nrw_we;"
N_RSEL_OLD="    elsif NORM_WIDE and act_unit = U_V and act_vop = V_NORM then
      r_en   <= nrr_en;"
N_RSEL_NEW="    elsif NORM_WIDE and act_unit = U_V then
      r_en   <= nrr_en;"
N_SWGARM_OLD="    elsif SWG_WIDE and act_unit = U_V and act_vop = V_SWG then
      w_we   <= sw_we;"
N_SWGARM_NEW="    elsif SWG_WIDE and act_unit = U_V and (act_vop = V_SWG or act_vop = V_NORM) then
      w_we   <= sw_we;"
N_LAST_OLD="                        nrw_data((i+1)*MANT_W-1 downto i*MANT_W) <= (others => '0');
                      end if;
                    end loop;
                    if kw = ng-1 then kw := 0; st := S_DONE;"
N_LAST_NEW="                        nrw_data((i+1)*MANT_W-1 downto i*MANT_W) <= (others => '0');
                      end if;
                    end loop;
                    if kw = ng-2 then kw := 0; st := S_DONE;"
N_ORA_OLD="                    o_ra <= std_logic_vector(to_unsigned(k*NORM_LANES, LOG2N));"
N_ORA_NEW="                    o_ra <= std_logic_vector(to_unsigned(k, LOG2N));"
N_XGA_OLD="                    xg_wa <= std_logic_vector(to_unsigned((k-2)*NORM_LANES, LOG2N));"
N_XGA_NEW="                    xg_wa <= std_logic_vector(to_unsigned(k-2, LOG2N));"
N_DRN_OLD="              if hcnt > 0 and NORM_WIDE then"
N_DRN_NEW="              if hcnt > 0 and false then"
# `greq` DISABLED WHOLE, for the _G control only (mutate_swg_wide.sh's reason).
S_GREQ_OLD="  greq : process(clk) is
    variable nw : natural;
    variable a_sel, s_sel, ar_sel, n_sel : boolean;
  begin
    if rising_edge(clk) then"
S_GREQ_NEW="  greq : process(clk) is
    variable nw : natural;
    variable a_sel, s_sel, ar_sel, n_sel : boolean;
  begin
    if false then"
# the cycle check (ncyc) DISABLED WHOLE, for the _LC / _C attribution controls: its clock
# edge replaced, so neither the dn-time phase checks nor the r_go gain-count check run.
N_NCYC_OLD="        if rising_edge(clk) then
          cyc := cyc + 1;
          if rst = '1' then
            seen_f := false; wb_d := '0'; dn_d := '0';"
N_NCYC_NEW="        if false then
          cyc := cyc + 1;
          if rst = '1' then
            seen_f := false; wb_d := '0'; dn_d := '0';"

trio() {   # trio <tag> <desc> <old> <new> <count>
  local tag="$1" desc="$2" old="$3" new="$4" want="$5"
  local D
  D=$(mutate_n "$tag" "$old" "$new" "$want")
  [ -n "$D" ] || { echo "$tag  ANCHOR FAILED -- $desc"; echo "$tag ANCHOR_FAILED" >> "$VERD"; return; }
  row "$tag"     "$desc"                                        "$D" $G_NRM $WIDE   $LAND
  row "${tag}_N" "  control: same mutation, NORM_WIDE FALSE, NORM_LANES still 8" "$D" $G_NRM $NARROW $LAND
  row "${tag}_X" "  control: same mutation, wide, landmarks UNSET" "$D" $G_NRM $WIDE
}

quart() {  # quart <tag> <desc> <old> <new> <count> -- the NORM_LANES = 4 arm
  local tag="$1" desc="$2" old="$3" new="$4" want="$5"
  local D
  D=$(mutate_n "${tag}_q" "$old" "$new" "$want")
  [ -n "$D" ] || { echo "${tag}_Q  ANCHOR FAILED -- $desc"; echo "${tag}_Q ANCHOR_FAILED" >> "$VERD"; return; }
  row "${tag}_Q" "  NORM_LANES = 4 (sub-group): $desc" "$D" $G_NRM $QUART $LAND
}

latrow() { # latrow <tag> <desc> <old> <new> <count> -- the 40-cycle bst latency arm + its control
  local tag="$1" desc="$2" old="$3" new="$4" want="$5"
  local D
  D=$(mutate_n "${tag}_l" "$old" "$new" "$want")
  [ -n "$D" ] || { echo "${tag}_L  ANCHOR FAILED -- $desc"; echo "${tag}_L ANCHOR_FAILED" >> "$VERD"; return; }
  row "${tag}_L" "  bst read latency 40: $desc" "$D" $G_NRM $WIDE $LAT $LAND
  D=$(mutate_n "${tag}_lc" "$old" "$new" "$want" "$N_NCYC_OLD" "$N_NCYC_NEW" 1)
  [ -n "$D" ] || { echo "${tag}_LC  ANCHOR FAILED"; echo "${tag}_LC ANCHOR_FAILED" >> "$VERD"; return; }
  row "${tag}_LC" "  control: latency 40, the cycle check (ncyc) DISABLED" "$D" $G_NRM $WIDE $LAT $LAND
}

muxrow() { # muxrow <tag> <desc> <old> <new> <cfg-extra> <land>
  local tag="$1" desc="$2" old="$3" new="$4" extra="$5" land="$6"
  local D
  D=$(mutate_n "$tag" "$old" "$new" 1)
  if [ -n "$D" ]; then
    row "$tag"   "$desc" "$D" $G_NRM $WIDE $extra $land
    row "${tag}_N" "  control: same mutation, NORM_WIDE FALSE" "$D" $G_NRM $NARROW $extra $land
    row "${tag}_X" "  control: same mutation, wide, landmarks UNSET" "$D" $G_NRM $WIDE $extra
  else echo "$tag  ANCHOR FAILED"; echo "$tag ANCHOR_FAILED" >> "$VERD"; fi
  D=$(mutate_n "${tag}g" "$old" "$new" 1 "$S_GREQ_OLD" "$S_GREQ_NEW" 1)
  if [ -n "$D" ]; then
    row "${tag}_G"  "  control: same mutation, wide, landmarks UNSET, greq DISABLED WHOLE" "$D" $G_NRM $WIDE $extra
    row "${tag}_GL" "  control: same mutation, wide, landmarks PINNED, greq DISABLED WHOLE: the value gate alone" "$D" $G_NRM $WIDE $extra $land
  else echo "${tag}_G  ANCHOR FAILED"; echo "${tag}_G ANCHOR_FAILED" >> "$VERD"; fi
}

echo "=== teeth for the norm on the group ports (NORM_WIDE) ==="
echo "scratch: $SCRATCH"
build_base
echo "base library analysed"
echo
echo "--- controls: the clean design must PASS on every configuration ---"
row S0w "CONTROL: clean, NORM_LANES 8 NORM_WIDE true,  landmarks pinned" "" $G_NRM $WIDE   $LAND
row S0n "CONTROL: clean, NORM_LANES 8 NORM_WIDE false, landmarks pinned" "" $G_NRM $NARROW $LAND
row S0q "CONTROL: clean, NORM_LANES 4 NORM_WIDE true,  landmarks pinned" "" $G_NRM $QUART  $LAND
row S0l "CONTROL: clean, NORM_LANES 8 NORM_WIDE true, bst latency 40, landmarks pinned" "" $G_NRM $WIDE $LAT $LAND
row S0j "CONTROL: clean, the JC combination (SwiGLU wide, A drain wide), NORM_WIDE true" "" $G_NRM $WIDE $JCX $JCLAND

echo
echo "--- the group addresses ---"
trio  M1_rd_stride "the group READ address drops the NORM_LANES/LANES stride" "$N_RDA_OLD" "$N_RDA_NEW" 1
quart M1_rd_stride "the group READ address drops the stride" "$N_RDA_OLD" "$N_RDA_NEW" 1
trio  M2_wr_stride "the group WRITE address drops the NORM_LANES/LANES stride" "$N_WRA_OLD" "$N_WRA_NEW" 1
quart M2_wr_stride "the group WRITE address drops the stride" "$N_WRA_OLD" "$N_WRA_NEW" 1

echo
echo "--- the lane slice out of the group read ---"
trio  M3_lane0 "lane0 computed one beat late: the slice is the next group's half" "$N_LANE0_OLD" "$N_LANE0_NEW" 1
quart M3_lane0 "lane0 one beat late" "$N_LANE0_OLD" "$N_LANE0_NEW" 1
trio  M4_lane_rev "the beat's lanes loaded in reverse order" "$N_SKEW_OLD" "$N_SKEW_NEW" 1

echo
echo "--- the write-back lane enables ---"
trio  M5_be_high "nrw_be enables every lane from lane0 up (upper bound dropped)" "$N_BEALL_OLD" "$N_BEALL_NEW" 1
quart M5_be_high "upper lane bound dropped" "$N_BEALL_OLD" "$N_BEALL_NEW" 1

echo
echo "--- the unit's bank offsets and the read-back ---"
trio  M6_xg_addr "xg_wa drops the NORM_LANES factor: every beat writes bank offset k-2" "$N_XGA_OLD" "$N_XGA_NEW" 1
trio  M7_ora "o_ra drops the NORM_LANES factor on the read-back" "$N_ORA_OLD" "$N_ORA_NEW" 1
trio  M8_last_beat "the write-back ends one beat early (kw = ng-2)" "$N_LAST_OLD" "$N_LAST_NEW" 1
trio  M9_rd_latency "the wide read consumes x_rdata one edge early (k >= 1)" "$N_LAT_OLD" "$N_LAT_NEW" 1

echo
echo "--- the HBM gain drain ---"
trio  M10_drain_sb "the drain counts 16 sub-beats per HBM beat instead of 16/NORM_LANES" "$N_SB_OLD" "$N_SB_NEW" 1
trio  M11_drain_narrow "the wide drain disabled: the narrow drain feeds the unit's unused narrow w port" "$N_DRN_OLD" "$N_DRN_NEW" 1
trio  M12_wbusy_early "wbusy falls four groups early" "$N_WBE_OLD" "$N_WBE_NEW" 1
D=$(mutate_n M12c_wbusy_early "$N_WBE_OLD" "$N_WBE_NEW" 1 "$N_NCYC_OLD" "$N_NCYC_NEW" 1)
if [ -n "$D" ]; then
  row M12_wbusy_early_C "  control: same mutation, wide, landmarks PINNED, the cycle check (ncyc) DISABLED" "$D" $G_NRM $WIDE $LAND
else echo "M12_wbusy_early_C  ANCHOR FAILED"; echo "M12_wbusy_early_C ANCHOR_FAILED" >> "$VERD"; fi
trio  M13_nf_out1 "one HBM burst outstanding under NORM_WIDE (NF_OUT 1)" "$N_NFO_OLD" "$N_NFO_NEW" 1
latrow M13_nf_out1 "one HBM burst outstanding under NORM_WIDE (NF_OUT 1)" "$N_NFO_OLD" "$N_NFO_NEW" 1

echo
echo "--- the magnitude tap (observation only) ---"
trio  M14_ssq "the wide arm's sum-of-squares tap dropped" "$N_SSQ_OLD" "$N_SSQ_NEW" 1

echo
echo "--- the mux selectors: the DROPPED-REQUEST class greq was written for ---"
muxrow M15_wmux_sel "the group WRITE mux's norm arm selects on act_unit alone, dropping act_vop" "$N_WSEL_OLD" "$N_WSEL_NEW" "" "$LAND"
muxrow M16_rmux_sel "the group READ mux's norm arm selects on act_unit alone, dropping act_vop" "$N_RSEL_OLD" "$N_RSEL_NEW" "" "$LAND"
muxrow M17_swg_arm "the SwiGLU's WRITE arm also claims V_NORM: the norm write-back is dropped (JC combination)" "$N_SWGARM_OLD" "$N_SWGARM_NEW" "$JCX" "$JCLAND"

# ---- the verdict table ------------------------------------------------------------------
declare -A EXPECT=(
  [S0w]=SURVIVED [S0n]=SURVIVED [S0q]=SURVIVED [S0l]=SURVIVED [S0j]=SURVIVED
  [M1_rd_stride]=SURVIVED [M1_rd_stride_N]=SURVIVED [M1_rd_stride_X]=SURVIVED [M1_rd_stride_Q]=KILLED
  [M2_wr_stride]=SURVIVED [M2_wr_stride_N]=SURVIVED [M2_wr_stride_X]=SURVIVED [M2_wr_stride_Q]=KILLED
  [M3_lane0]=SURVIVED [M3_lane0_N]=SURVIVED [M3_lane0_X]=SURVIVED [M3_lane0_Q]=KILLED
  [M4_lane_rev]=KILLED [M4_lane_rev_N]=SURVIVED [M4_lane_rev_X]=SURVIVED
  [M5_be_high]=SURVIVED [M5_be_high_N]=SURVIVED [M5_be_high_X]=SURVIVED [M5_be_high_Q]="KILLED(ABORT)"
  [M6_xg_addr]=KILLED [M6_xg_addr_N]=SURVIVED [M6_xg_addr_X]=SURVIVED
  [M7_ora]=KILLED [M7_ora_N]=SURVIVED [M7_ora_X]=SURVIVED
  [M8_last_beat]="KILLED(ABORT)" [M8_last_beat_N]=SURVIVED [M8_last_beat_X]="KILLED(ABORT)"
  [M9_rd_latency]="KILLED(ABORT)" [M9_rd_latency_N]=SURVIVED [M9_rd_latency_X]="KILLED(ABORT)"
  [M10_drain_sb]="KILLED(ABORT)" [M10_drain_sb_N]=SURVIVED [M10_drain_sb_X]="KILLED(ABORT)"
  [M11_drain_narrow]="KILLED(ABORT)" [M11_drain_narrow_N]=SURVIVED [M11_drain_narrow_X]="KILLED(ABORT)"
  [M12_wbusy_early]="KILLED(ABORT)" [M12_wbusy_early_N]=SURVIVED [M12_wbusy_early_X]="KILLED(ABORT)" [M12_wbusy_early_C]=SURVIVED
  [M13_nf_out1]=SURVIVED [M13_nf_out1_N]=SURVIVED [M13_nf_out1_X]=SURVIVED [M13_nf_out1_L]=SURVIVED [M13_nf_out1_LC]=SURVIVED
  [M14_ssq]=SURVIVED [M14_ssq_N]=SURVIVED [M14_ssq_X]=SURVIVED
  [M15_wmux_sel]="KILLED(ABORT)" [M15_wmux_sel_N]=SURVIVED [M15_wmux_sel_X]="KILLED(ABORT)" [M15_wmux_sel_G]="KILLED(ABORT)" [M15_wmux_sel_GL]="KILLED(ABORT)"
  [M16_rmux_sel]="KILLED(ABORT)" [M16_rmux_sel_N]=SURVIVED [M16_rmux_sel_X]="KILLED(ABORT)" [M16_rmux_sel_G]=SURVIVED [M16_rmux_sel_GL]=KILLED
  [M17_swg_arm]="KILLED(ABORT)" [M17_swg_arm_N]=SURVIVED [M17_swg_arm_X]="KILLED(ABORT)" [M17_swg_arm_G]=KILLED [M17_swg_arm_GL]=KILLED
)
echo
echo "--- verdict table ---"
nok=0; nbad=0
for t in $(printf '%s\n' "${!EXPECT[@]}" | sort -V); do
  if [ -n "$ONLY" ]; then
    case " $ONLY " in *" $t "*) ;; *) continue ;; esac
  fi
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
