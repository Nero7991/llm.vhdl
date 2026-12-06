# hw/jc/b225/b225_cdc.tcl -- the clk_core <-> bclk crossings of the split B
# (rtl/gdn_bsplit.vhd) and the B gate design's report_cdc allowed list (plan
# docs/superpowers/plans/2026-11-23-b-lanes-nwide.md Task 20; rulings R17, R26 to R29).
# For an OPENED design; used by build_b225.tcl and meant for the levers card (Task 21).
#
# THE BOUNDS (R17).  aclk_a and bclk come from one MMCM (clk_wiz_a's clk_out1 and
# clk_out2), so they are RELATED: Vivado times every aclk_a <-> bclk path synchronously at
# the 2:1 ratio, EXCEPT the quasi-static per-layer base paths bclk -> aclk_a, which since
# Task 24c are bounded datapath-only at one bclk period (b225_cdc_lbase, below; endpoints
# checked to be the movers' base_q and nothing else).  clk_core <-> bclk is bounded datapath
# only, exactly as hw/jc/a450/a450_cdc.tcl bounds clk_core <-> aclk_a:
#   clk_core -> bclk  2 bclk periods  (clock-wide)
#   bclk -> clk_core  1 bclk period   (clock-wide: the act_mem_dp y memory's read side and
#                                       every level synchroniser)
# and, tighter than the clock-wide bound, at ONE bclk period each:
#   the start toggle  u_tgo/tog -> u_tgo/s1 (rtl/mv_tsync.vhd)
#   the job values    j_* -> bclk (R26: layer, tk0, the qkv exponents, z_exp, the alpha
#                     and beta exponents, the sticky seq-reset and token-advance flags; held
#                     on clk from S_XGO to the next start, sampled on bclk only after the
#                     start toggle has crossed, three bclk edges after it lands)
# Each at one period keeps the skew between a job value and the toggle that announces it
# under one bclk period; the clock-wide 2-period bound alone would not (the a450 reasoning
# for rst -> ar1 and tog -> s1).  The two done toggles (u_tdn, u_tsd) and the quasi-static
# y exponent byexp go bclk -> clk_core, where the clock-wide bound is already one bclk
# period, tighter than one destination (clk_core) period; they are READ BACK at that bound
# rather than re-constrained.  b225_cdc_readback proves each class on the ROUTED design by
# REQUIREMENT, so a bound that lost to another constraint shows.
#
# The procs:
#   b225_cdc <bs> <cc> <ca> : bs = the gdn_bsplit cell, cc = clk_core's clock, ca = aclk_a's.
#       Finds bclk from <bs>/br1_reg/C (exactly one pin), applies the bounds above and the
#       quasi-static base bound below (b225_cdc_lbase), returns bclk's clock.
#   b225_cdc_lbase <bs> <cb> <ca> : the bclk -> aclk_a bound on the per-layer base registers
#       (Task 24c), applied and read back; also called alone on a routed checkpoint.
#   b225_cdc_readback <bs> <cc> <cb> <ca> [absent_ok] : {lines fails} on the routed design.
#   b225_cdc_rules <bs> <bd> : the allowed list ({label src_re dst_re}, ANCHORED regexps,
#       a450_cdc_rules' conventions); a450_cdc_scan reads report_cdc against it.
#   b225_cdc_need : the labels a routed run must hit (a vacuous-pass refusal, as
#       a450_cdc_verdict's fifo_wp_gray / fifo_rp_gray).
#   b225_ip_chains <bd_re> : the aclk_a-side IP the gate floorplans (see below).
# Prints B225CDC lines; every query counts its matches and errors on a wrong count.

proc b225_one {what pat {want 1}} {
  set r [get_pins -quiet -hierarchical -filter "NAME =~ $pat"]
  if {[llength $r] != $want} { error "B225CDC FAIL: $what '$pat' matches [llength $r] pins, not $want" }
  return $r
}

# the job-value registers of R26 on clk (gdn_bsplit's j_* signals), by name
set B225_JOBREGS {j_layer j_tk0 j_qexp j_zexp j_alpe j_bete j_srst j_tadv}

proc b225_jobcells {bs} {
  set out {}
  foreach n $::B225_JOBREGS {
    set c [get_cells -quiet -filter {IS_SEQUENTIAL} "$bs/${n}_reg*"]
    if {[llength $c] < 1} { error "B225CDC FAIL: no register $bs/${n}_reg*" }
    lappend out {*}$c
  }
  return $out
}

# THE QUASI-STATIC BASE BOUND (Task 24c; ruling after jccard_blanes2, ledger 2026-11-30).
# Since Task 20c the per-layer bases `base + layer*stride` are summed and registered on bclk
# in gdn_state_store (gsplit1.lbase_k/m/m1/e/c, fabric registers or DSP48E2 registers) and
# the movers on aclk_a copy them.  They are loaded before the mover's start crosses and held
# for the whole job (20c review item 2), so the bclk -> aclk_a paths out of them need not
# close in one aclk_a period.  jccard_blanes2 MEASURED them at -0.139 (31 of 146 endpoints,
# ~3 levels, 1.8 ns data, -0.67 ns skew; sources lbase_e_reg, lbase_c_reg and phys_opt's
# j_layer_reg[5]_psdsp_* replicas on bclk; destinations the movers' bst_araddr/awaddr).
# They are bounded datapath-only at one bclk period, the shape of the job-value bound.
# Sources: every sequential leaf cell named gsplit1.lbase_* or j_layer_reg* under <bs>
# (a glob, so phys_opt's _psdsp / _replica names stay matched) that is clocked by bclk
# (j_layer_reg itself is on clk_core and is left out).
#
# ENDPOINTS (24b/24c review): every endpoint of the bounded paths must be one of the four
# movers' base_q (gdn_state_axi's per-job base, latched only in S_IDLE on the start), as a
# register, as the base_q DSP's own internal pins, or as phys_opt's DSP register push-out of
# it, which phys_opt names after the address output it feeds (MEASURED jccard_blanes2:
# gsplit1.gk1.u_kdma/bst_awaddr[5]_INST_0_i_1_psdsp_1/D, gsplit1.u_edma/bst_araddr[14]_INST_0_i_5_psdsp_9/D).
# b225_lbase_dst_re is that set as an anchored regexp on endpoint pins; the bound's read-back
# refuses any other endpoint, and report_cdc's rule lbase_base_q uses the same regexp.
proc b225_lbase_dst_re {bs} {
  set b [a450_re_quote $bs]
  set IX {\[\d+(?::\d+)?\]}
  set M "$b/u_state/gsplit1\\.(u_dma|u_edma|u_cdma|gk\\d+\\.u_kdma)"
  return "^$M/(base_q_reg($IX)?(_psdsp(_\\d+)?|_replica(_\\d+)?)?(/DSP_\[A-Z_\]+_INST/\[A-Z_\]+($IX)?|/D)|bst_a\[rw\]addr$IX\[A-Za-z0-9_\]*_psdsp(_\\d+)?($IX)?/D)\$"
}
# b225_lbase_src_re: the same sources as b225_lbase_srcs, as an anchored regexp on report_cdc
# source (clock) pins: the lbase registers (fabric, replica, push-out or DSP), and the bclk
# copies of j_layer that phys_opt pushed out of the lbase DSPs (j_layer_reg*_psdsp*: the plain
# j_layer_reg is on clk_core and must NOT match).
proc b225_lbase_src_re {bs} {
  set b [a450_re_quote $bs]
  set IX {\[\d+(?::\d+)?\]}
  return "^$b/(u_state/gsplit1\\.lbase_\[a-z0-9\]+(_reg)?($IX)?(_psdsp(_\\d+)?|_replica(_\\d+)?)?(/DSP_\[A-Z_\]+_INST)?|j_layer_reg($IX)?_psdsp(_\\d+)?($IX)?)/(C|CLK)\$"
}

proc b225_lbase_srcs {bs cb} {
  set out {}
  foreach c [get_cells -quiet -hierarchical -filter \
               "IS_SEQUENTIAL && (NAME =~ \"$bs/u_state/gsplit1.lbase_*\" || NAME =~ \"$bs/j_layer_reg*\")"] {
    if {[get_clocks -quiet -of_objects [get_pins -quiet -of_objects $c -filter {IS_CLOCK}]] eq $cb} { lappend out $c }
  }
  return $out
}

proc b225_cdc_lbase {bs cb ca} {
  set src [b225_lbase_srcs $bs $cb]
  if {[llength $src] < 1} { error "B225CDC FAIL: no bclk-clocked gsplit1.lbase_* / j_layer_reg* cell under $bs" }
  set pb [get_property PERIOD $cb]
  set_max_delay -datapath_only -from $src -to $ca $pb
  set p [get_timing_paths -quiet -setup -max_paths 1 -from $src -to $ca]
  if {[llength $p] != 1} { error "B225CDC FAIL: the lbase bound matches [llength $p] paths ([llength $src] source cells -> $ca)" }
  set req [get_property REQUIREMENT $p]
  puts "B225CDC bound lbase [llength $src] cells (gsplit1.lbase_*, j_layer_reg* on bclk) -> $ca $pb REQ $req SLACK [get_property SLACK $p] START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
  if {abs($req - $pb) > 0.001} { error "B225CDC FAIL: the lbase bound reads back REQUIREMENT $req, not one bclk period $pb" }
  # the endpoint census (24b/24c review): EVERY endpoint of the bounded paths, each its worst
  # path, must be a movers' base_q (b225_lbase_dst_re) at REQUIREMENT one bclk period
  set dre [b225_lbase_dst_re $bs]
  set ne 0; set bad {}
  foreach q [get_timing_paths -quiet -setup -max_paths 100000 -nworst 1 -from $src -to $ca] {
    incr ne
    set ep [get_property ENDPOINT_PIN $q]
    if {![regexp -- $dre $ep]} { lappend bad "endpoint $ep is not a movers' base_q" ; continue }
    set rq [get_property REQUIREMENT $q]
    if {abs($rq - $pb) > 0.001} { lappend bad "endpoint $ep REQUIREMENT $rq, not $pb" }
  }
  puts "B225CDC bound lbase endpoints $ne base_q_only [expr {[llength $bad] == 0}]"
  foreach x [lrange $bad 0 19] { puts "B225CDC FAIL_ENDPOINT $x" }
  if {$ne < 1 || [llength $bad] > 0} { error "B225CDC FAIL: the lbase bound reaches [llength $bad] endpoint(s) outside the movers' base_q (of $ne)" }
  return $src
}

proc b225_cdc {bs cc ca} {
  set bp [b225_one "bclk pin" "$bs/br1_reg/C"]
  set cb [get_clocks -quiet -of_objects $bp]
  if {[llength $cb] != 1 || $cb eq $cc} { error "B225CDC FAIL: bclk '$cb' is not one clock distinct from $cc" }
  set pb [get_property PERIOD $cb]
  # the configured bclk (b225_bd.tcl ::b225_bclk_mhz, build_b225.tcl -clocks), not a constant
  if {![info exists ::b225_bclk_mhz]} { error "B225CDC FAIL: ::b225_bclk_mhz is not set (b225_bd.tcl sets it)" }
  set pw [expr {1000.0 / $::b225_bclk_mhz}]
  if {abs($pb - $pw) > 0.01} { error "B225CDC FAIL: bclk period $pb is not [format %.3f $pw] ns ($::b225_bclk_mhz MHz)" }
  # clock-wide, across the idle-power twin families (jcc_clk_family, hw/jc/a450/a450_cdc.tcl)
  set nb [jcc_bound_families $cc $cb [expr {2.0 * $pb}]]
  incr nb [jcc_bound_families $cb $cc $pb]
  puts "B225CDC core $cc period [get_property PERIOD $cc] bclk $cb period $pb clock_pairs $nb"
  set tog [get_cells -quiet "$bs/u_tgo/tog_reg"]
  if {[llength $tog] != 1} { error "B225CDC FAIL: $bs/u_tgo/tog_reg matches [llength $tog] cells" }
  set s1d [b225_one "u_tgo s1 D" "$bs/u_tgo/s1_reg/D"]
  set_max_delay -datapath_only -from $tog -to $s1d $pb
  puts "B225CDC bound start tog->s1 $pb"
  set jc [b225_jobcells $bs]
  set_max_delay -datapath_only -from $jc -to $cb $pb
  puts "B225CDC bound job values [llength $jc] registers ([join $::B225_JOBREGS ,]) -> bclk $pb"
  b225_cdc_lbase $bs $cb $ca
  return $cb
}

# b225_cdc_readback: the worst routed setup path of each class.  Refusals: not exactly one
# path; a REQUIREMENT other than one bclk period; negative slack.  Class lbase (Task 24c) is
# the quasi-static base bound.  <absent_ok> (Task 24c, the card): {class port} pairs that may
# be ABSENT, reported by name and not refused, only when the crossing has NO cell at either
# end AND its output port has no load (pruned whole: on the card nothing uses bst_done, so
# u_tsd's tog_reg and s1_reg are gone, MEASURED jccard_blanes2).  One end without the other,
# a loaded port, or any other class empty, refuses.
proc b225_cdc_readback {bs cc cb ca {absent_ok {}}} {
  # absent_ok entries are {class output_port}: ABSENT also needs no leaf load on <bs>/<port>
  # (24b/24c review: the ruling's "nothing loads bst_done"), so a renamed crossing whose
  # output is still used cannot read as ABSENT
  set aok [dict create]
  foreach e $absent_ok { dict set aok [lindex $e 0] [lindex $e 1] }
  set pb [get_property PERIOD $cb]
  set lines {}; set fails {}
  set cls {}
  lappend cls start [get_cells -quiet "$bs/u_tgo/tog_reg"] [get_pins -quiet "$bs/u_tgo/s1_reg/D"]
  lappend cls done_tdn [get_cells -quiet "$bs/u_tdn/tog_reg"] [get_pins -quiet "$bs/u_tdn/s1_reg/D"]
  lappend cls done_tsd [get_cells -quiet "$bs/u_tsd/tog_reg"] [get_pins -quiet "$bs/u_tsd/s1_reg/D"]
  lappend cls jobvals [b225_jobcells $bs] $cb
  lappend cls byexp [get_cells -quiet -filter {IS_SEQUENTIAL} "$bs/byexp_reg*"] $cc
  lappend cls lbase [b225_lbase_srcs $bs $cb] $ca
  foreach {nm f t} $cls {
    if {[llength $f] == 0 && [llength $t] == 0 && [dict exists $aok $nm]} {
      set port [dict get $aok $nm]
      set nl 0
      set pp [get_pins -quiet "$bs/$port"]
      if {[llength $pp] > 0} {
        set nn [get_nets -quiet -of_objects $pp]
        if {[llength $nn] > 0} { set nl [llength [get_pins -quiet -leaf -of_objects $nn -filter {DIRECTION == IN}]] }
      }
      if {$nl == 0} {
        lappend lines "$nm ABSENT (no cell at either end and no load on $port: the crossing was pruned)"
      } else {
        lappend fails "$nm: no cell at either end, but $port has $nl load(s): renamed, not pruned"
      }
      continue
    }
    if {[llength $f] < 1 || [llength $t] < 1} { lappend fails "$nm: [llength $f] source(s), [llength $t] destination(s)"; continue }
    set p [get_timing_paths -quiet -setup -max_paths 1 -from $f -to $t]
    if {[llength $p] != 1} { lappend fails "$nm: [llength $p] paths"; continue }
    set req [get_property REQUIREMENT $p]; set sl [get_property SLACK $p]
    lappend lines "$nm REQ $req SLACK $sl DELAY [get_property DATAPATH_DELAY $p] START [get_property STARTPOINT_PIN $p] END [get_property ENDPOINT_PIN $p]"
    if {abs($req - $pb) > 0.001} { lappend fails "$nm requirement $req is not one bclk period $pb" }
    if {$sl < 0} { lappend fails "$nm misses its bound (slack $sl)" }
  }
  return [list $lines $fails]
}

# b225_ip_chains <bd_re>: the aclk_a-side IP cells and their HBM ports that the gate
# floorplans (a450_ip_pblocks).  hw/jc/a450/a450_pblocks.tcl's a450_ip_chains lists
# bc_cdc0/1, which the levers shape does not have; ruling R33's a450_ip_chains_bsplit is
# Task 21's to add (for the card).  This is the minimum the gate needs to build: R33's list
# verbatim (12 cells), local to the gate, a450_pblocks.tcl untouched.
proc b225_ip_chains {bd_re} {
  set r {}
  foreach {c n} {ld_cdc 0 ld_rs 0 d_cdc 29 d_rs 29 bcgrant 30 bc_rs0 30 bc_cc0 30 bc_cc1 30
                 bc_ccw 30 bc_rs1 31 hbm_sc 16 sc_rs 16} {
    lappend r "${bd_re}/$c" $n
  }
  return $r
}

# ---- THE ALLOWED LIST ------------------------------------------------------------------
# b225_cdc_rules <bs> <bd> [<base_src>]: every row report_cdc flags Critical or Warning in
# the B gate design that is not A's (a450_cdc_rules, a450_cdc_ip_rules), as
# {label src_re dst_re}, ANCHORED regexps on the report's pin names (a450_cdc_rules'
# conventions: no string-match `*`, each rule names its destination register; `IX` is one
# report index, a bit `[5]` or a bus `[3:0]`).  Every rule below was MEASURED as a row of
# the design's own report_cdc (2026-11-26, synthesis, cdc_explore; the routed run re-reads
# them), and each is justified by name:
#
#   R26, the job values, clk_core -> bclk (rtl/gdn_bsplit.vhd S_XGO -> bq's C_IDLE):
#     registered on clk at S_XGO, held until the next start, sampled on bclk only on the
#     crossed start toggle (x_go, three bclk edges after u_tgo's toggle lands).  Bounded at
#     one bclk period with the toggle (b225_cdc), read back after route.
#       job_layer  j_layer -> bj_layer        job_tk0   j_tk0 -> bj_tk0
#       job_qexp   j_qexp -> bj_qexp          job_zexp  j_zexp -> bj_zexp
#       job_alpe   j_alpe -> bj_alpe          job_bete  j_bete -> bj_bete
#       job_srst   j_srst -> b_srst_p         job_tadv  j_tadv -> b_tadv_p
#     (the last two are R27's sticky b_seq_rst / tok_adv flags, carried with the start;
#     report_cdc classes them CDC-1, a 1-bit crossing with no synchroniser: they are levels
#     read only on x_go, so none is needed)
#   R26, the done value, bclk -> clk_core:
#       done_yexp  byexp -> yexp   registered on bclk before the done toggle (u_tdn) is sent,
#                  read on clk only on the crossed done (S_XW).  Clock-wide bound one bclk
#                  period, read back after route.
#   STATIC CONFIGURATION, clk_core -> aclk_a:
#       static_state_base  bst_state_base -> the store's four DMA base registers (u_dma,
#                  u_edma, u_cdma, gk*.u_kdma base_q, absorbed into DSP48E2 output
#                  registers: CDC-13/CDC-14 "non-FD primitive").  MEASURED: the store reads
#                  bst_state_base on aclk_a directly (not on bclk as Task 15's report
#                  listed).  On the card it is a host register written before the first
#                  token and never during a B job; here it is b225_stub_seq's register,
#                  written once after reset.  Bounded by a450_cdc's clock-wide clk_core ->
#                  aclk_a datapath-only bound (2 aclk_a periods).  <base_src> is the source
#                  register's regexp: the gate's stub by default; the card names its own
#                  (Task 21).  bst_const_base raised no row.
#       job_layer_lbase_dsp  j_layer into the lbase_k/m/m1 DSP48E2 A/B input pins: job_layer's
#                  capture after synthesis folded bj_layer/js_layer into the DSP's input
#                  register (coordinator ruling 2026-11-30; full_400's 3 CDC-14 rows).
#       static_state_base_lb  the same source into gdn_state_store's per-layer base
#                  registers lbase_m/e/c/k (Task 20c, spec 2.8 item 3): since then the sums
#                  `base + layer*stride` are registered on bclk, where `layer` lives, and the
#                  movers' base_q copy them FF to FF.  clk_core -> bclk, bounded by b225_cdc's
#                  clock-wide 2 bclk periods.  lbase_k is listed because the stub's
#                  bst_const_base bits duplicate bst_state_base's and synthesis merges them.
#   rtl/b_nfx.vhd (gnmx, R18), clk_core <-> aclk_a: the two async_fifos' Gray pointers into
#     their first synchroniser stage, exactly as a450's fifo_wp_gray / fifo_rp_gray:
#       nfx_ar_wp_gray  nfx_ar_rp_gray  nfx_r_wp_gray  nfx_r_rp_gray
#   Xilinx IP, clk_core <-> aclk_a:
#       ip_cc_fifo  an axi_clock_converter's LUTRAM FIFO (write clock) read by its own
#                  output register gpr1.dout_i (read clock), inside one converter instance
#                  (ld_cdc, d_cdc, and C's bc_cc0, bc_cc1, bc_ccw: Task 16 M1).  The FIFO's
#                  Gray pointers order the two, inside the IP (a450_cdc_ip_rules' class).
#
# NOT on the list, because report_cdc lists no row for them (MEASURED before Task 24c: the
# report has no aclk_a <-> bclk section at all; the two clocks are related, R17) and Vivado
# times them as ordinary synchronous 2:1 paths:  gdn_bxfer's two FIFOs, and every other
# aclk_a <-> bclk path except the quasi-static base paths, which Task 24c bounds
# datapath-only and lists as lbase_base_q above (not yet seen as a report row: the first
# routed run with the bound decides).  The synchronisers (br1, bs1, sb1, se1, sl1, the three
# mv_tsync s1 stages, b_nfx's ar1/cs1/as1/w1/o1) are ASYNC_REG pairs that report_cdc
# classes Info; the start toggle is bounded and read back by b225_cdc / b225_cdc_readback.
proc b225_cdc_rules {bs bd {base_src {}}} {
  set b [a450_re_quote $bs]
  set d [a450_re_quote $bd]
  set u [a450_re_quote [regsub {/gb_split\.u_bsplit$} $bs {}]]
  if {$base_src eq ""} { set base_src "$u/bstub/bst_state_base_reg" }
  set IX {\[\d+(?::\d+)?\]}
  set r {}
  foreach {lab s t two} {job_layer j_layer bj_layer 0  job_qexp j_qexp bj_qexp 1
                         job_zexp j_zexp bj_zexp 0    job_alpe j_alpe bj_alpe 0
                         job_bete j_bete bj_bete 0} {
    set ix [expr {$two ? "$IX$IX" : $IX}]
    lappend r [list $lab "^$b/${s}_reg$ix/C\$" "^$b/${t}_reg$ix/D\$"]
  }
  lappend r [list job_tk0  "^$b/j_tk0_reg/C\$"  "^$b/bj_tk0_reg/D\$"]
  # job_srst's destination includes phys_opt's fanout replicas of b_srst_p (MEASURED
  # jccard_tp1b routed report_cdc, 2026-12-05: b_srst_p_reg_rep, _rep__0, _rep__1, each
  # j_srst_reg/C -> D, Max Delay Datapath Only).  A replica samples the same held j_srst on
  # the same enable as the original (bq's C_IDLE on x_go / C_BGW), so it is the same crossing.
  lappend r [list job_srst "^$b/j_srst_reg/C\$" "^$b/b_srst_p_reg(_rep(__\\d+)?)?/D\$"]
  lappend r [list job_tadv "^$b/j_tadv_reg/C\$" "^$b/b_tadv_p_reg/D\$"]
  # job_flags_bq (N2, B_BG_MOVE; ruling 2026-12-03, docs/debugging/2026-12-03_n2-cdc-unlisted.md):
  # under BG_MOVE the start's class decides bq's next state on the crossed start
  # (rtl/gdn_bsplit.vhd bq, C_IDLE on x_go: `(j_srst or j_tadv) and js_busy` picks C_BGW or
  # C_FLAG; C_BGW re-reads both flags until js_busy falls), so j_srst / j_tadv now also reach
  # bq's state and the logic synthesis hangs off it: bq.cs, b_hz, js_inval, and the z
  # handshake's z_valid, bq.h, bq.zph, zra (and its replica) and u_mz's output-register CE.
  # MEASURED jccard_n2a routed report_cdc: 92 rows, all "Max Delay Datapath Only" (b225_cdc's
  # job-value bound covers -from j_* -to bclk, so these paths are under it).  The same held
  # value class as job_srst: j_srst / j_tadv are written only in S_XGO and the clk side then
  # waits in S_XW for the crossed done, which bq sends only from C_RUN, after C_BGW; so the
  # two flags are constant over every bclk cycle in which bq's next state depends on them
  # (C_IDLE with x_go, C_BGW).  The background movers never read j_*: they see the bclk
  # pulses b_srst_p / b_tadv_p / js_inval.  SOURCE-SCOPED to the two flags and to exactly
  # these destination registers; any other job value into them, or the flags into anything
  # else, is not matched.  4th/5th: the cells, for the post-synthesis name check (zra's
  # _rep replica and the BRAM's REGCE pin are not cell names a fresh synthesis has).
  lappend r [list job_flags_bq "^$b/j_(srst|tadv)_reg/C\$" \
    "^$b/(b_hz_reg/D|js_inval_reg/D|z_valid_reg/D|bq\\.(cs|h|zph)_reg$IX/D|zra_reg${IX}(_rep)?/(D|CE|R)|u_mz/mem_reg_\\d+/REGCEAREGCE)\$" \
    "^$b/j_(srst|tadv)_reg\$" \
    "^$b/(b_hz_reg|js_inval_reg|z_valid_reg|bq\\.(cs|h|zph)_reg$IX|zra_reg${IX}(_rep)?|u_mz/mem_reg_\\d+)\$"]
  lappend r [list done_yexp "^$b/byexp_reg$IX/C\$" "^$b/yexp_reg$IX/D\$"]
  lappend r [list static_state_base "^$base_src$IX/C\$" \
    "^$b/u_state/gsplit1\\.(u_dma|u_edma|u_cdma|gk\\d+\\.u_kdma)/base_q_reg/DSP_OUTPUT_INST/ALU_OUT$IX\$"]
  # Task 20c: the bases are now summed and registered on bclk (gsplit1's lbase_m/e/c/k,
  # a fabric register or a DSP48E2 output register), so the static rows land there.
  lappend r [list static_state_base_lb "^$base_src$IX/C\$" \
    "^$b/u_state/gsplit1\\.lbase_(m|e|c|k)_reg($IX/D|/DSP_OUTPUT_INST/ALU_OUT$IX)\$"]
  # ... and into phys_opt's push-outs of those registers (Task 24d, ruling 2026-11-30): on
  # jccard_blanes2 phys_opt moved the lbase_k and lbase_m DSPs' P registers out to 66 fabric
  # FDREs on bclk and named them after j_layer (j_layer_reg[5]_psdsp, _psdsp_1 .. _psdsp_65).
  # MEASURED on its routed checkpoint (diag/t24d/probe.log): each D is driven by
  # gsplit1.lbase_k_reg or lbase_m_reg/DSP_OUTPUT_INST (33 each), each Q feeds a mover's
  # base_q DSP C input (gk1.u_kdma, u_dma; 33 each), and their D cones start at the seam's
  # r_bst_base / r_bcb_base and the lbase DSPs' A/B registers.  So the same static crossing,
  # under a phys_opt name.  SOURCE-SCOPED: only <base_src> into any *_psdsp*/D under the split
  # B; another source into a push-out, or the base into anything else, is not matched.  The
  # name check (4th/5th elements) needs the base source and the lbase register to exist, never
  # the push-out names, which a fresh synthesis does not have.
  lappend r [list static_state_base_lb "^$base_src$IX/C\$" "^$b/\\S*_psdsp(_\\d+)?/D\$" \
    "^$base_src$IX\$" "^$b/u_state/gsplit1\\.lbase_(m|e|c|k)_reg($IX|(/DSP_OUTPUT_INST)?)\$"]
  # job_layer_lbase_dsp (coordinator ruling 2026-11-30, after full_400): the per-layer base
  # adders' DSP48E2s absorbed the bclk layer registers (bj_layer, js_layer) into their A/B
  # input register stage (MEASURED, full_400 routed: lbase_k AREG 2, lbase_m and lbase_m1
  # BREG 2), so job_layer's capture now ends on the DSP input pin.  The same held-value
  # capture as job_layer (the layer is stable for the whole job), timed under b225_cdc's
  # job-value bound (5.000 ns at 200 MHz, slack 2.87..4.18).  Source j_layer only;
  # endpoints only the DSP_A_B_DATA_INST A/B pins of lbase_k, lbase_m and lbase_m1 (names
  # from the report); any bit index, any register stage.
  lappend r [list job_layer_lbase_dsp "^$b/j_layer_reg$IX/C\$" \
    "^$b/u_state/gsplit1\\.(lbase_k_reg|lbase_m_reg|lbase_m1)/DSP_A_B_DATA_INST/(A|B)$IX\$"]
  # lbase_base_q (Task 24c; 24b/24c review): since the quasi-static base paths carry a
  # -datapath_only bound, report_cdc may list them.  Scoped both ways: only the bclk lbase /
  # j_layer push-out sources (b225_lbase_src_re) and only into the movers' base_q
  # (b225_lbase_dst_re, the endpoints the bound's census admits).  Explicit cell regexps
  # (4th and 5th elements) for the post-synthesis name check, before phys_opt's _psdsp cells
  # exist: an lbase register and a movers' base_q register.
  lappend r [list lbase_base_q [b225_lbase_src_re $bs] [b225_lbase_dst_re $bs] \
    "^$b/u_state/gsplit1\\.lbase_\[a-z0-9\]+(_reg)?($IX)?(/DSP_\[A-Z_\]+_INST)?\$" \
    "^$b/u_state/gsplit1\\.(u_dma|u_edma|u_cdma|gk\\d+\\.u_kdma)/base_q_reg($IX)?(/DSP_\[A-Z_\]+_INST)?\$"]
  foreach f {ar r} {
    foreach g {wp rp} {
      lappend r [list nfx_${f}_${g}_gray "^$u/gnmx\\.u_nfx/u_$f/${g}_g_reg$IX/C\$" \
                                         "^$u/gnmx\\.u_nfx/u_$f/${g}_g_s1_reg$IX/D\$"]
    }
  }
  set F "($d/(ld_cdc|d_cdc|bc_cc0|bc_cc1|bc_ccw))/inst/gen_clock_conv\\.gen_async_conv\\.asyncfifo_axi/inst_fifo_gen/gaxi_full_lite\\.g(write|read)_ch\\.g\[a-z\]+ch2\\.axi_\[a-z\]+ch/grf\\.rf/gntv_or_sync_fifo\\.mem/gdm\\.dm_gen\\.dm"
  lappend r [list ip_cc_fifo "^$F/RAM_reg\[^/\]*/DP/CLK\$" "^$F/gpr1\\.dout_i_reg$IX/D\$"]
  return $r
}

# the labels every run must hit (a vacuous pass is refused, as a450_cdc_verdict refuses
# a report without A's two Gray pointers): b_nfx's four pointers and two job values
proc b225_cdc_need {} {
  return {nfx_ar_wp_gray nfx_ar_rp_gray nfx_r_wp_gray nfx_r_rp_gray job_qexp done_yexp}
}

# Named crossings that report_cdc does NOT list (related clocks, R17), recorded so the
# list is complete by name: each is timed synchronously at the 2:1 aclk_a:bclk ratio.
# (m6_lbase, the per-layer bases into the movers' base_q, left this list in Task 24c: it is
# bounded datapath-only by b225_cdc_lbase and listed as rule lbase_base_q.)
proc b225_cdc_timed {} {
  return {
    bxfer_fifos     "gdn_bxfer load/save async_fifos, aclk_a <-> bclk (R17: kept, timed)"
  }
}
