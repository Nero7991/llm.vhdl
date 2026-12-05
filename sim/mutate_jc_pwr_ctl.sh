#!/bin/bash
# mutation teeth for sim/tb_jc_pwr_ctl.vhd (spec docs/superpowers/specs/2026-12-03-jc-idle-power-
# design.md acceptance 5): every mutant must FAIL the bench. Expect every line KILLED, except the
# mutants named in EXPECTED_SURVIVORS below, each with the reason it cannot fail this bench.
# usage: MUT_SCRATCH=/mnt/storage/fk33_builds/scratch/<run> bash sim/mutate_jc_pwr_ctl.sh [name...]
# A fresh mktemp directory per mutant (nothing is deleted). Each mutant edits ONE rtl file by one
# or more exact replacements (each pattern must be present once); the bench is the committed one.
# BENCH=<file> runs the mutants against another bench (the attribution control). The quiet
# detector's mutants (the q_* rows, review M2) run against QBENCH (default
# sim/tb_jc_pwr_quiet.vhd: NMON_A 29, where the grouping can be wrong) unless BENCH is set.
R=$(cd "$(dirname "$0")/.." && pwd)
M=${MUT_SCRATCH:?set MUT_SCRATCH to a scratch directory (not /tmp)}
B=${BENCH:-$R/sim/tb_jc_pwr_ctl.vhd}
QB=${BENCH:-${QBENCH:-$R/sim/tb_jc_pwr_quiet.vhd}}
ONLY=" $* "
ulimit -s unlimited
FILES="jc_axi_ost_mon jc_axil_sleep_shim jc_axil_sleep_guard jc_pwr_ctl"
# named survivors (review 2026-12-04; MEASURED with this bench, scratch idlepwr_fix):
#   shim_no_hold, shim_no_hold_w  EQUIVALENT while every hold=1/closed=0 state refuses on pend
#                                 in the same edge (the PRECONDITION comment in the shim)
#   stop_no_ack_a                 EQUIVALENT at every ratio where bclk is no faster than aclk_a
#                                 (card 400/200 MHz, bench 400/10): kb falls after ka, so the
#                                 S_STOP wait on kb covers ka
#   mon_no_aw, mon_no_wl          REDUNDANT here: the bench's masters issue AW and W together, so
#                                 either count alone describes the port; a W-before-AW or a
#                                 late-W master would separate them (not modelled)
EXPECTED_SURVIVORS=" shim_no_hold shim_no_hold_w stop_no_ack_a mon_no_aw mon_no_wl "
run() {
  name=$1; file=$2; shift 2
  local bench=${MB:-$B}; local top; top=$(basename "$bench" .vhd)
  if [ "$ONLY" != "  " ] && [[ "$ONLY" != *" $name "* ]]; then return; fi
  d=$(mktemp -d "$M/m_${name}_XXXX")
  for f in $FILES; do cp $R/rtl/$f.vhd $d/$f.vhd; done
  python3 - "$d/$file.vhd" "$@" <<'PY'
import sys
p, pairs = sys.argv[1], sys.argv[2:]
t = open(p).read()
for a, b in zip(pairs[0::2], pairs[1::2]):
    if t.count(a) != 1:
        sys.exit("pattern found %d times: %r" % (t.count(a), a))
    t = t.replace(a, b)
open(p, "w").write(t)
PY
  [ $? = 0 ] || { echo "MUT $name PATTERN-MISSING"; return; }
  ( cd $d && for f in $R/sim/axil_bfm_pkg.vhd $d/jc_axi_ost_mon.vhd $d/jc_axil_sleep_shim.vhd \
                      $d/jc_axil_sleep_guard.vhd $d/jc_pwr_ctl.vhd $bench; do
      ghdl -a --std=08 -frelaxed $f || exit 3; done
    timeout 900 ghdl -r --std=08 -frelaxed $top > run.log 2>&1; echo "rc=$?" >> run.log )
  if grep -q "^.*PASS: $top" $d/run.log && [[ "$EXPECTED_SURVIVORS" == *" $name "* ]]; then
    echo "MUT $name SURVIVED-EXPECTED (named in EXPECTED_SURVIVORS; $top; $d)"
  elif grep -q "^.*PASS: $top" $d/run.log; then echo "MUT $name SURVIVED ($top; $d)"
  else echo "MUT $name KILLED ($top; $(grep -c 'report error' $d/run.log) errors; first: $(grep -m1 'report error' $d/run.log | grep -o "$top: .*" | head -c 110))"; fi
}
runq() { MB=$QB run "$@"; }
# the two the spec names (acceptance 5)
run ce_with_hbm_read_outstanding jc_pwr_ctl "if sq(1) = '0' then c(3) := '1'; end if;" "null;"
run skip_fifo_empty_check jc_pwr_ctl "if not all1(mon_c_idle) then c(4) := '1'; end if;" "null;"
# the monitor's counts
run mon_no_read_count jc_axi_ost_mon \
  "step(rd, ar_v = '1' and ar_r = '1', r_v = '1' and r_r = '1' and r_l = '1', nrd, e);" "step(rd, false, false, nrd, e);"
run mon_no_write_count jc_axi_ost_mon \
  "step(aw, aw_v = '1' and aw_r = '1', b_v = '1' and b_r = '1', naw, e);" "step(aw, false, false, naw, e);" \
  "step(wl, w_v = '1' and w_r = '1' and w_l = '1', b_v = '1' and b_r = '1', nwl, e);" "step(wl, false, false, nwl, e);"
run mon_no_underflow jc_axi_ost_mon "if c = 0 then bad := '1'; else n := c - 1; end if;" "if c /= 0 then n := c - 1; end if;"
# the entry conditions
run no_card_busy jc_pwr_ctl "if card_busy = '1' then c(2) := '1'; end if;" "null;"
run no_host_check jc_pwr_ctl "if host_busy = '1' or host_pend = '1' then c(5) := '1'; end if;" "null;"
run no_seam_check jc_pwr_ctl "if seam_busy = '1' or seam_pend = '1' then c(6) := '1'; end if;" "null;"
run no_mon_err_check jc_pwr_ctl "if se(1) = '1' or mon_c_err = '1' then c(7) := '1'; end if;" "null;"
run no_window jc_pwr_ctl "elsif cnt = WIN - 1 then" "elsif true then"
run never_sleep_reset0 jc_pwr_ctl "never_sleep <= '1'; gt_pd_en <= '0'; ilock_en <= '0';" "never_sleep <= '0'; gt_pd_en <= '0'; ilock_en <= '0';"
run no_key jc_pwr_ctl "if lwe = '1' and lwd(31 downto 16) = KEY and lws = \"1111\" then" "if lwe = '1' then"
# the enables and the order of wake
run asleep_before_acks jc_pwr_ctl "if ce_c_r = '0' and ka(1) = '0' and kb(1) = '0' then" "if true then"
run clocks_before_gt_release jc_pwr_ctl "if kg(1) = '0' then st <= S_RUN; run_req <= '1'; end if;" "st <= S_RUN; run_req <= '1';"
run no_dirty jc_pwr_ctl "if sq(1) = '0' or not all1(mon_c_idle) then dirty <= '1'; end if;" "null;"
# VCCINT
run vok_no_freshness jc_pwr_ctl "if fresh(s) < VCC_NFRESH then all_fresh := false; end if;" "null;"
run ov_no_debounce jc_pwr_ctl "if ovc(s) >= OV_DEB - 1 then over := true;" "if true then over := true;"
run ilock_always_on jc_pwr_ctl "if ilock_en = '1' and (vok = '0' or ov_fault = '1') then" "if (vok = '0' or ov_fault = '1') then"
# WAKE_RESET
run wake_reset_no_delay jc_pwr_ctl "if rst_cnt = RST_DELAY - 1 then ext_rstn_r <= '0'; end if;" "if rst_cnt = 0 then ext_rstn_r <= '0'; end if;"
run wake_reset_while_asleep jc_pwr_ctl \
  "if cmd_rst and rst_pend = '0' then rst_pend <= '1'; rst_cnt <= (others => '0'); end if;" "null;" \
  "        if cmd_sleep and st /= S_AWAKE then" "        if cmd_rst and rst_pend = '0' then rst_pend <= '1'; rst_cnt <= (others => '0'); end if;
        if cmd_sleep and st /= S_AWAKE then"
# the host shim
run shim_fwd_read_closed jc_axil_sleep_shim "elsif guard_r(s_araddr) and closed = '1' then rs <= R_ERR;" "elsif false then rs <= R_ERR;"
run shim_fwd_write_closed jc_axil_sleep_shim "elsif guard_w(s_awaddr) and closed = '1' then wst <= W_ERR;" "elsif false then wst <= W_ERR;"
run shim_no_g2 jc_axil_sleep_shim "begin return m(a, G1BASE, G1MASK) or m(a, G2BASE, G2MASK); end function;" "begin return m(a, G1BASE, G1MASK); end function;"
# shim_no_hold (the read path not WAITING during hold) is EQUIVALENT: pend is combinational on
# the same request, so the controller refuses in the very edge the mutant would forward, and the
# forward then lands in AWAKE (MEASURED 2026-12-03, mut2, T10c sweep; again 2026-12-04 with its
# write-side twin: both survive, as expected). What the hold buys is pend's refusal; the two
# after them take it away.
run shim_no_hold jc_axil_sleep_shim "elsif guard_r(s_araddr) and hold = '1' then null;" "elsif false then null;"
run shim_no_hold_w jc_axil_sleep_shim "elsif guard_w(s_awaddr) and hold = '1' then null;      -- wait: pend is high" "elsif false then null;"
run shim_no_pend jc_axil_sleep_shim "  pend <= '1' when (wst = W_IDLE" "  pend <= '0' when (wst = W_IDLE"
run shim_no_hold_no_pend jc_axil_sleep_shim "  pend <= '1' when (wst = W_IDLE" "  pend <= '0' when (wst = W_IDLE" \
  "elsif guard_r(s_araddr) and hold = '1' then null;" "elsif false then null;"
run shim_okay_not_slverr jc_axil_sleep_shim "s_rresp   <= m_rresp when rs = R_FRESP else \"10\" when rs = R_ERESP else \"00\";" "s_rresp   <= m_rresp when rs = R_FRESP else \"00\";"
# the token-loop probe (a live run with no seam traffic must refuse the entry)
run probe_ignores_running jc_pwr_ctl "and prb_data(1 downto 0) /= TL_RUNNING then" " then"
run probe_ignores_resp jc_pwr_ctl "if prb_done = '1' and prb_resp = \"00\" and prb_data" "if prb_done = '1' and prb_data"
run probe_no_timeout jc_pwr_ctl "elsif prb_done = '1' or cnt = PRB_TMO - 1 then" "elsif prb_done = '1' then"
run probe_skipped jc_pwr_ctl "              if HAS_PRB then" "              if false then"
run probe_no_quiet_check jc_pwr_ctl "            if c /= \"000000000\" then
              refused <= '1'; cause <= c; n_ref <= n_ref + 1; st <= S_AWAKE; prb_r <= '0';" "            if c(8) = '1' then
              refused <= '1'; cause <= c; n_ref <= n_ref + 1; st <= S_AWAKE; prb_r <= '0';"
run shim_probe_stale_used jc_axil_sleep_shim "if p_stale = '0' and prb_req = '1' then p_done <= '1'; end if;" "p_done <= '1';"
run shim_probe_wrong_addr jc_axil_sleep_shim "PRB_ADDR : natural := 16#20010#;" "PRB_ADDR : natural := 16#20014#;"
run shim_probe_beat_to_host jc_axil_sleep_shim "else m_rvalid when rs = R_FRESP else '0';" "else m_rvalid when rs = R_FRESP or rs = R_PRESP else '0';"
# the seam guard
run guard_never_closes jc_axil_sleep_guard "open_r <= not (hold or closed);" "open_r <= '1';"
run guard_okay_not_slverr jc_axil_sleep_guard "s_rresp   <= m_rresp when rpass = '1' else \"10\";" "s_rresp   <= m_rresp when rpass = '1' else \"00\";"
run guard_ar_latency jc_axil_sleep_guard \
  "  signal hit_w, hit_r : std_logic := '0';" "  signal hit_w, hit_r : std_logic := '0';
  signal arv_d : std_logic := '0';" \
  "m_arvalid <= s_arvalid and rpass;" "m_arvalid <= s_arvalid and rpass and arv_d;" \
  "      hit_w <= '0'; hit_r <= '0';" "      hit_w <= '0'; hit_r <= '0'; arv_d <= s_arvalid;"
run guard_drops_valid jc_axil_sleep_guard "if rpass = '1' and s_arvalid = '1' then rfw <= '1'; end if;" "null;"
# review 2026-12-04: the seam guard's write tracking (T10d), the monitor's overflow (T17b) and
# idle term, the quiet debounce (T17c), wake acknowledges and SETTLE (the gate-open oracle, bclk
# at 10 MHz), the probe's running code, and the named survivors above
run guard_wfw_no_track jc_axil_sleep_guard "if wpass = '1' and (s_awvalid = '1' or s_wvalid = '1') then wfw <= '1'; end if;" "null;"
run mon_no_overflow jc_axi_ost_mon "if c = MAXC then bad := '1'; else n := c + 1; end if;" "n := c + 1;"
run mon_idle_ignores_valid jc_axi_ost_mon "if rd = 0 and aw = 0 and wl = 0
           and ar_v = '0' and r_v = '0' and aw_v = '0' and w_v = '0' and b_v = '0' then" "if rd = 0 and aw = 0 and wl = 0 then"
run quiet_n_1 jc_pwr_ctl "elsif qa_cnt = QUIET_N - 1 then" "elsif true then"
run run_no_ack_b jc_pwr_ctl "if ce_c_r = '1' and ka(1) = '1' and kb(1) = '1' then" "if ce_c_r = '1' and ka(1) = '1' then"
run no_settle jc_pwr_ctl "if cnt = SETTLE - 1 then st <= S_AWAKE;" "if true then st <= S_AWAKE;"
run probe_running_bit_wrong jc_pwr_ctl "constant TL_RUNNING : std_logic_vector(1 downto 0) := \"01\";" "constant TL_RUNNING : std_logic_vector(1 downto 0) := \"10\";"
run stop_no_ack_a jc_pwr_ctl "if ce_c_r = '0' and ka(1) = '0' and kb(1) = '0' then" "if ce_c_r = '0' and kb(1) = '0' then"
run mon_no_aw jc_axi_ost_mon "step(aw, aw_v = '1' and aw_r = '1', b_v = '1' and b_r = '1', naw, e);" "step(aw, false, false, naw, e);"
run mon_no_wl jc_axi_ost_mon "step(wl, w_v = '1' and w_r = '1' and w_l = '1', b_v = '1' and b_r = '1', nwl, e);" "step(wl, false, false, nwl, e);"
# review M2: the quiet detector's registered two-level reduction (jc_pwr_quiet), against
# tb_jc_pwr_quiet at the card's 29 monitors. q_no_pipeline is the pre-M2 one-level AND: the same
# behaviour two aclk_a cycles earlier, so only Q2's latency pin can kill it (structure, by
# design). Against tb_jc_pwr_ctl (QBENCH=sim/tb_jc_pwr_ctl.vhd, NMON_A 2: one group) q_no_pipeline,
# q_level2_or (one group: OR = AND) and q_no_reset (no arstn_a pulse there) SURVIVE and the other
# four are KILLED (MEASURED 2026-12-05, scratch idlepwr3/mut1ctl): that is why these rows run here.
runq q_no_pipeline jc_pwr_ctl "if arstn = '0' or idle_r = '0' then" "if arstn = '0' or not all1(idle) then"
runq q_level2_drops_last_group jc_pwr_ctl "if all1(idl_g) then idle_r <= '1';" "if all1(idl_g(NG-2 downto 0)) then idle_r <= '1';"
runq q_level2_or jc_pwr_ctl "if all1(idl_g) then idle_r <= '1';" "if idl_g /= (idl_g'range => '0') then idle_r <= '1';"
runq q_group_skips_first jc_pwr_ctl "-1 downto GS*g)) then idl_g(g) <= '1';" "-1 downto GS*g+1)) then idl_g(g) <= '1';"
runq q_group_skips_last jc_pwr_ctl "if all1(idle(minimum(NMON, GS*(g+1))-1 downto" "if all1(idle(minimum(NMON, GS*(g+1))-2 downto"
runq q_last_group_never_computed jc_pwr_ctl "for g in 0 to NG-1 loop" "for g in 0 to NG-2 loop"
runq q_no_reset jc_pwr_ctl "if arstn = '0' or idle_r = '0' then" "if idle_r = '0' then"
