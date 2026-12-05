# hw/jc/card/jccard_idlepwr.tcl -- the idle-power clock gate of a Jungle Cat card netlist
# (2026-12-03, JC_IDLE_PWR=1 in gen_jc_card.py; spec docs/superpowers/specs/
# 2026-12-03-jc-idle-power-design.md section 3 item 2). Sourced by build_card.tcl.
#
# jccard_idlepwr_stamp <bd tcl text>  -> {idle gt sr}: the three knobs from jc_card_bd.tcl's
#   GENSTAMP (stamped only when set: an absent line is 0; any value but 0/1 is refused).
# jccard_idlepwr_check <stage> <want>: the CENSUS. A knob that was stamped is not a gate that
#   exists: this counts the BUFGCE cells whose CE pin is driven from the controller cell
#   (*/pwr/*) and refuses anything but
#     want 1: exactly three, one twin of clk_wiz_0 and two of clk_wiz_a, each fed by an MMCM
#             CLKOUT whose divider equals its always-on twin's (the pairs below);
#     want 0: none, and no cell named */jcc_i/pwr.
#   With want 1 it also checks (review 2026-12-04):
#     LOADS (every stage): every leaf input pin on each gated BUFGCE's output net belongs to the
#       gated set, and the twin's expected modules are all there (pair 0 clk_core: eng card;
#       pair 1 aclk_a: eng card bcgrant; pair 2 bclk: card). No HBM, reset, ctl, tok, loader,
#       seam or IP clock pin may sit on a gated net (the "HBM switch clock must not stop" ruling,
#       checked on the netlist rather than by the generator's six-line rewrite);
#     CE FORM (post_opt_design, pre_write_bitstream): each gated BUFGCE is CE_TYPE SYNC and its
#       CE pin is timed as a PLAIN single-cycle path: one setup and one hold path, setup
#       requirement = one period of the clock at BUFGCE/I, hold requirement 0, no timing
#       exception on either. That is the form under which no edge of the gated clock is left
#       unchecked; at pre_write_bitstream (routed) both slacks must be >= 0, and each is
#       printed as JCCARD_IDLEPWR_CE.
#   Prints JCCARD_IDLEPWR_CELL lines and, on success, the anchored
#     JCCARD_IDLEPWR_OK stage=<stage> want=<0|1> n=<n>
#   that run_card.sh gates on (stage pre_write_bitstream).
# jccard_idlepwr_constrain: want 1 only, after synthesis and before placement. Per twin pair
#   (Fable review 2026-12-03, P1): CLOCK_DELAY_GROUP on the always-on and the gated net (same
#   MMCM, so placement balances their skew). NO exception on the BUFGCE CE pin (review
#   2026-12-04, I1): a CE_TYPE SYNC BUFGCE samples CE against EVERY edge of I, so the CE path
#   must meet setup and hold at the one edge where it changes. The earlier -setup 4 / -hold 3
#   multicycle accepted any arrival across four edges and left edges 1-3 unchecked (a runt
#   pulse on the gated global clock). CE_TYPE HARDSYNC is refused by Vivado 2023.2 on the
#   VU35P (MEASURED 2026-12-04, scratch idlepwr_fix/hs_probe: "Invalid attribute value:
#   HARDSYNC", placement then fails); -setup 2 alone made the router pad the CE net to 5.1 ns
#   to meet hold at edge 1 and miss setup (-1.159 ns); the plain single-cycle form routed at
#   setup +1.156 / hold +0.240 (same probe). Prints JCCARD_IDLEPWR_CONSTRAINED.
# jccard_idlepwr_mon_check: want 1 only, on the synthesized netlist with build_card.tcl's
#   module-reference input census (review 2026-12-04, I2): every handshake input of the pwr
#   cell's 34 monitors (VALID, READY, RLAST, WLAST) must carry a non-constant net whose leaf
#   driver sits in the watched master's module (master-driven pins) or outside pwr (slave-
#   driven pins), except the ties BY DESIGN in JCC_IDLEPWR_MON_CONST (polarity checked). A
#   constant VALID or LAST anywhere else makes that monitor vacuous (idle forever: the HBM
#   guard for its port is gone) or blocks sleep forever. Prints JCCARD_IDLEPWR_MON_OK.
# The pure procs (jccard_idlepwr_eval, _ce_eval, _load_eval, _mon_eval) are run under plain
#   tclsh by hw/jc/card/test_jccard_idlepwr.py.

# (MMCM cell pattern, always-on CLKOUT, gated CLKOUT): gen_jc_card.py GCORE / GACLK_A / GBCLK
set ::JCC_IDLEPWR_PAIRS {
  {*clk_wiz_0/inst/mmcme4_adv_inst 2 3}
  {*clk_wiz_a/inst/mmcme4_adv_inst 0 2}
  {*clk_wiz_a/inst/mmcme4_adv_inst 1 3}
}
set ::JCC_IDLEPWR_SYNC_NS 2.5      ;# aclk_a's period at 400 MHz, the fastest clock crossed
# the modules each twin's gated net must drive, and only those (gen_jc_card.py gated_pins())
set ::JCC_IDLEPWR_LOADS {{eng card} {eng card bcgrant} {card}}
# the monitors: 34 interfaces (tools/gen_jc_pwr_top.py MONITORS), 383 handshake input pins
set ::JCC_IDLEPWR_NMON 34
set ::JCC_IDLEPWR_NHS 383
# the module of the watched master, by monitor name (MONITORS' 4th column)
set ::JCC_IDLEPWR_MON_MASTER {{^mon_e[0-9]+$} eng {^mon_d$} eng {^mon_g[01]$} bcgrant
                              {^mon_kv[01]?$} card {^mon_a$} card}
# handshake inputs constant BY DESIGN: {pin regexp, GROUND|POWER, reason}. Anything else
# constant is refused, and so is the other polarity.
set ::JCC_IDLEPWR_MON_CONST {
  {{^mon_(e[0-9]+|d)_(awvalid|wvalid|wlast)$} GROUND
   "A's ports m00..m27 are read-only: m*_axi_awvalid/wvalid/wlast <= '0' (hw/fk33/rtl/fk33_engine.vhd:1501-1510, 2149-2158)"}
  {{^mon_(e[0-9]+|d)_bready$} POWER
   "m*_axi_bready <= '1' (hw/fk33/rtl/fk33_engine.vhd:1511, 2159)"}
  {{^mon_e[0-9]+_rready$} POWER
   "A's weight/scale read ports accept every R beat: mv_rdport rready <= '1' (rtl/mv_rdport.vhd:125; flow control is at AR issue, credit-based); census jccard_ip1 2026-12-05"}
  {{^mon_a_bready$} POWER
   "card A-control master: a_desc_adapter m_bready <= '1' (rtl/a_desc_adapter.vhd:155); census jccard_ip1 2026-12-05"}
  {{^mon_kv[01]_rready$} POWER
   "KV r_rready tied high by design (rtl/attn_kv_axi.vhd:569; jccard_const_allow.tcl bcgrant/c0_rready, c1_rready)"}
  {{^mon_kv_bready$} POWER
   "KV w_bready tied high by design (rtl/attn_kv_axi.vhd:570; jccard_const_allow.tcl bcgrant/c_bready)"}
}
set ::JCC_IDLEPWR_HS_RE {^(mon_[a-z0-9]+)_(arvalid|arready|rvalid|rready|rlast|awvalid|awready|wvalid|wready|wlast|bvalid|bready)$}
# master-driven handshakes (the rest are slave-driven)
set ::JCC_IDLEPWR_HS_MASTER {arvalid rready awvalid wvalid wlast bready}

proc jccard_idlepwr_stamp {txt} {
  set r {}
  foreach k {JC_IDLE_PWR JC_GT_PD JC_HBM_SR} {
    set v 0
    if {[regexp -line "^#\\s+env\\s+${k}\\s*=\\s*(\\S+)" $txt -> t]} {
      if {$t ni {0 1 (unset)}} { error "jc_card_bd.tcl stamps $k='$t', not 0/1" }
      set v [expr {$t eq "1"}]
    }
    lappend r $v
  }
  return $r
}

# cells: a list of {name ce_driver mmcm_pattern_index} triples: a BUFGCE, the cell driving its
# CE pin, and the index of the twin pair its I pin comes from (-1: none). has_pwr: a */jcc_i/pwr
# cell exists. Returns {ok summary}.
proc jccard_idlepwr_eval {want cells has_pwr} {
  set g {}
  foreach c $cells {
    lassign $c name drv pair
    if {[string match "*/pwr/*" $drv]} { lappend g $c }
  }
  set n [llength $g]
  if {!$want} {
    if {$n == 0 && !$has_pwr} { return [list 1 "want=0 n=0"] }
    return [list 0 "JC_IDLE_PWR off but $n BUFGCE(s) gated by pwr, pwr cell present=$has_pwr"]
  }
  if {!$has_pwr} { return [list 0 "JC_IDLE_PWR=1 but no pwr cell"] }
  if {$n != 3} { return [list 0 "JC_IDLE_PWR=1 needs exactly 3 BUFGCE gated by pwr, the netlist has $n"] }
  set seen {}
  foreach c $g {
    set p [lindex $c 2]
    if {$p < 0} { return [list 0 "[lindex $c 0] is gated by pwr but fed by no twin CLKOUT"] }
    if {$p in $seen} { return [list 0 "two gated BUFGCEs on twin pair $p"] }
    lappend seen $p
  }
  return [list 1 "want=1 n=3 pairs=[lsort -integer $seen]"]
}

# rows: {bufgce ce_type period nsetup nhold setup_req hold_req setup_slack hold_slack exc_setup
# exc_hold}. routed: slacks count. Returns {ok summary}.
proc jccard_idlepwr_ce_eval {routed rows} {
  if {[llength $rows] != 3} { return [list 0 "CE form: [llength $rows] gated BUFGCEs, not 3"] }
  set s {}
  foreach r $rows {
    lassign $r b ty T ns nh sr hr ss hs es eh
    if {$ty ne "SYNC"} { return [list 0 "CE form: $b is CE_TYPE $ty, not SYNC"] }
    if {$ns != 1 || $nh != 1} { return [list 0 "CE form: $b/CE has $ns setup and $nh hold paths, not one each (untimed CE)"] }
    if {[string trim $es] ne "" || [string trim $eh] ne ""} {
      return [list 0 "CE form: $b/CE carries a timing exception (setup {$es} hold {$eh}); it must be a plain single-cycle path"]
    }
    if {abs($sr - $T) > 0.001 || abs($hr) > 0.001} {
      return [list 0 "CE form: $b/CE setup requirement $sr hold requirement $hr, not one period ($T) and 0"]
    }
    if {$routed && ($ss < 0 || $hs < 0)} { return [list 0 "CE form: $b/CE routed setup slack $ss hold slack $hs"] }
    lappend s "$b:$ss/$hs"
  }
  return [list 1 "ce=single_cycle slack=[join $s { }]"]
}

# pairs: {pair {cell ...}} per gated BUFGCE: the leaf cells on its output net (each a full
# cell name). Returns {ok summary}.
proc jccard_idlepwr_load_eval {pairs} {
  if {[llength $pairs] != 3} { return [list 0 "loads: [llength $pairs] gated nets, not 3"] }
  set s {}
  foreach pc $pairs {
    lassign $pc p cells
    if {$p < 0 || $p > 2} { return [list 0 "loads: pair $p"] }
    set want [lindex $::JCC_IDLEPWR_LOADS $p]
    array unset cnt
    foreach m $want { set cnt($m) 0 }
    foreach c $cells {
      if {![regexp {(?:^|/)jcc_i/([a-z0-9_]+)/} $c -> m] || $m ni $want} {
        return [list 0 "loads: the gated net of pair $p drives $c, outside the gated set {$want}"]
      }
      incr cnt($m)
    }
    foreach m $want {
      if {$cnt($m) == 0} { return [list 0 "loads: the gated net of pair $p drives nothing in $m"] }
    }
    lappend s "$p:[llength $cells]"
  }
  return [list 1 "loads=[join $s { }]"]
}

# rows: {pin type drvcell drvref}: every input pin of the pwr cell (short name), its net's TYPE
# (GROUND POWER SIGNAL ..., NONE: no net) and its leaf driver's cell name and REF_NAME ("" none).
# Returns {ok summary}; the summary lists every refused pin.
proc jccard_idlepwr_mon_eval {rows} {
  set bad {}; set mons {}; set nhs 0; set nconst 0
  foreach r $rows {
    lassign $r pin ty dc dref
    if {![regexp $::JCC_IDLEPWR_HS_RE $pin -> mon hs]} continue
    incr nhs
    if {$mon ni $mons} { lappend mons $mon }
    set master ""
    foreach {re m} $::JCC_IDLEPWR_MON_MASTER { if {[regexp $re $mon]} { set master $m; break } }
    if {$master eq ""} { lappend bad "$pin:unknown_monitor"; continue }
    if {$dref eq "VCC"} { set ty POWER } elseif {$dref eq "GND"} { set ty GROUND }
    if {$ty eq "NONE"} { lappend bad "$pin:no_net"; continue }
    if {$ty eq "GROUND" || $ty eq "POWER"} {
      set ok 0
      foreach e $::JCC_IDLEPWR_MON_CONST {
        lassign $e re ety
        if {[regexp $re $pin] && $ety eq $ty} { set ok 1; break }
      }
      if {$ok} { incr nconst } else { lappend bad "$pin:$ty" }
      continue
    }
    if {$dc eq ""} { lappend bad "$pin:no_driver"; continue }
    if {[regexp {(?:^|/)jcc_i/pwr/} $dc]} { lappend bad "$pin:driven_by_pwr($dc)"; continue }
    if {$hs in $::JCC_IDLEPWR_HS_MASTER && ![regexp "(?:^|/)jcc_i/${master}/" $dc]} {
      lappend bad "$pin:driver_not_in_${master}($dc)"
    }
  }
  if {[llength $mons] != $::JCC_IDLEPWR_NMON || $nhs != $::JCC_IDLEPWR_NHS} {
    lappend bad "count:[llength $mons]_monitors_${nhs}_handshakes(want_${::JCC_IDLEPWR_NMON}_${::JCC_IDLEPWR_NHS})"
  }
  if {[llength $bad] > 0} { return [list 0 "[llength $bad] monitor input(s) refused: [join $bad { }]"] }
  return [list 1 "monitors=[llength $mons] handshakes=$nhs const_by_design=$nconst"]
}

# Vivado side ----------------------------------------------------------------------------
proc jccard_idlepwr_pair_of {bufg} {
  set inet [get_nets -quiet -of_objects [get_pins -quiet $bufg/I]]
  set k 0
  foreach pr $::JCC_IDLEPWR_PAIRS {
    lassign $pr pat aon gated
    set m [get_cells -quiet -hierarchical -filter "NAME =~ \"$pat\" && IS_PRIMITIVE"]
    if {[llength $m] == 1} {
      set gn [get_nets -quiet -of_objects [get_pins -quiet $m/CLKOUT$gated]]
      if {$gn ne "" && $gn eq $inet} { return $k }
    }
    incr k
  }
  return -1
}

proc jccard_idlepwr_census {} {
  set cells {}
  foreach b [get_cells -quiet -hierarchical -filter {REF_NAME == BUFGCE && IS_PRIMITIVE}] {
    set cen [get_nets -quiet -of_objects [get_pins -quiet $b/CE]]
    set drv [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $cen -filter {DIRECTION == OUT}]]
    lappend cells [list [get_property NAME $b] [get_property NAME $drv] [jccard_idlepwr_pair_of $b]]
  }
  return $cells
}

proc jccard_idlepwr_check {stage want} {
  set cells [jccard_idlepwr_census]
  set has [expr {[llength [get_cells -quiet -hierarchical -filter {NAME =~ "*/jcc_i/pwr"}]] > 0}]
  set gated {}
  foreach c $cells {
    if {[string match "*/pwr/*" [lindex $c 1]]} { puts "JCCARD_IDLEPWR_CELL stage=$stage $c"; lappend gated $c }
  }
  lassign [jccard_idlepwr_eval $want $cells $has] ok sum
  if {!$ok} { jcc_fail "idle power census ($stage): $sum" }
  if {$want} {
    # what each gated net drives (the gated set only)
    lassign [jccard_idlepwr_load_eval [jccard_idlepwr_load_pairs $gated]] ok ls
    if {!$ok} { jcc_fail "idle power census ($stage): $ls" }
    append sum " $ls"
    # the CE pins' timing form (after synthesis's constraints are in: post_opt_design on)
    if {$stage ne "synth"} {
      set rows [jccard_idlepwr_ce_rows $gated]
      foreach r $rows {
        lassign $r b ty T ns nh sr hr ss hs es eh
        puts "JCCARD_IDLEPWR_CE stage=$stage $b ce_type=$ty period=$T setup_req=$sr hold_req=$hr setup_slack=$ss hold_slack=$hs exception={$es}{$eh}"
      }
      lassign [jccard_idlepwr_ce_eval [expr {$stage eq "pre_write_bitstream"}] $rows] ok cs
      if {!$ok} { jcc_fail "idle power census ($stage): $cs" }
      append sum " $cs"
    }
  }
  puts "JCCARD_IDLEPWR_OK stage=$stage $sum"
}

# gated: {bufgce driver pair} triples -> {pair {leaf cell ...}} per BUFGCE, its output net's loads
proc jccard_idlepwr_load_pairs {gated} {
  set pairs {}
  foreach c $gated {
    lassign $c b drv p
    set n [get_nets -quiet -of_objects [get_pins -quiet $b/O]]
    set ld [get_pins -quiet -leaf -of_objects $n -filter {DIRECTION == IN}]
    set lc {}
    foreach l $ld { lappend lc [get_property NAME [get_cells -of_objects $l]] }
    lappend pairs [list $p $lc]
  }
  return $pairs
}

# gated: {bufgce driver pair} triples -> jccard_idlepwr_ce_eval's rows
proc jccard_idlepwr_ce_rows {gated} {
  set rows {}
  foreach c $gated {
    set b [lindex $c 0]
    set T [get_property PERIOD [get_clocks -of_objects [get_pins $b/I]]]
    set s [get_timing_paths -quiet -setup -to [get_pins $b/CE]]
    set h [get_timing_paths -quiet -hold -to [get_pins $b/CE]]
    set g {}
    foreach x [list $s $h] {
      if {[llength $x] == 1} {
        lappend g [get_property REQUIREMENT $x] [get_property SLACK $x] [get_property EXCEPTION $x]
      } else { lappend g 0 0 {} }
    }
    lassign $g sr ss es hr hs eh
    lappend rows [list $b [get_property CE_TYPE [get_cells $b]] $T [llength $s] [llength $h] $sr $hr $ss $hs $es $eh]
  }
  return $rows
}

proc jccard_idlepwr_mon_check {} {
  set c [get_cells -quiet -hierarchical -filter {NAME =~ "*/jcc_i/pwr" && IS_PRIMITIVE == 0}]
  if {[llength $c] != 1} { jcc_fail "idle power monitor census: [llength $c] cells match */jcc_i/pwr" }
  lassign [jccard_idlepwr_mon_eval [jccard_idlepwr_mon_rows $c]] ok sum
  if {!$ok} { jcc_fail "idle power monitor census: $sum" }
  puts "JCCARD_IDLEPWR_MON_OK $sum"
}

# the pwr cell -> jccard_idlepwr_mon_eval's rows (its handshake input pins)
proc jccard_idlepwr_mon_rows {c} {
  set rows {}
  foreach pin [get_pins -of_objects $c -filter {DIRECTION == IN}] {
    set pn [lindex [split [get_property NAME $pin] /] end]
    if {![regexp $::JCC_IDLEPWR_HS_RE $pn]} continue
    set n [get_nets -quiet -of_objects $pin]
    if {$n eq ""} { lappend rows [list $pn NONE "" ""]; continue }
    set d [get_pins -quiet -leaf -of_objects $n -filter {DIRECTION == OUT}]
    set dc ""; set dr ""
    if {[llength $d] > 0} {
      set dcell [get_cells -of_objects [lindex $d 0]]
      set dc [get_property NAME $dcell]; set dr [get_property REF_NAME $dcell]
    }
    lappend rows [list $pn [get_property TYPE $n] $dc $dr]
  }
  return $rows
}

# the twin clock map for jcc_clk_family (hw/jc/a450/a450_cdc.tcl): per pair in
# JCC_IDLEPWR_PAIRS, the clock on the always-on CLKOUT and the clock on the gated twin CLKOUT,
# each exactly one, distinct, with equal periods; a dict NAME -> twin NAME, both directions.
proc jccard_idlepwr_twins {} {
  set d [dict create]
  foreach pr $::JCC_IDLEPWR_PAIRS {
    lassign $pr pat aon gated
    set m [get_cells -quiet -hierarchical -filter "NAME =~ \"$pat\" && IS_PRIMITIVE"]
    if {[llength $m] != 1} { jcc_fail "idle power twins: [llength $m] MMCMs match $pat" }
    set ck {}
    foreach o [list $aon $gated] {
      set c [get_clocks -quiet -of_objects [get_pins -quiet $m/CLKOUT$o]]
      if {[llength $c] != 1} { jcc_fail "idle power twins: $m/CLKOUT$o carries [llength $c] clocks, not one" }
      lappend ck $c
    }
    lassign $ck ca cg
    set na [get_property NAME $ca]; set ng [get_property NAME $cg]
    if {$na eq $ng} { jcc_fail "idle power twins: $m CLKOUT$aon and CLKOUT$gated carry the same clock $na" }
    if {abs([get_property PERIOD $ca] - [get_property PERIOD $cg]) > 0.001} {
      jcc_fail "idle power twins: $na period [get_property PERIOD $ca] != $ng period [get_property PERIOD $cg]"
    }
    dict set d $na $ng; dict set d $ng $na
    puts "JCCARD_IDLEPWR_TWIN_CLOCKS $na <-> $ng period [get_property PERIOD $ca]"
  }
  return $d
}

# one synchroniser first stage's D pin: bound datapath-only from its sequential startpoints
# on OTHER clocks (set_max_delay -datapath_only needs a -from: jccard_ip4 2026-12-05,
# Constraints 18-540). A first stage with no cross-clock startpoint, or one also fed from its
# own clock, is refused: either the synchroniser is not one, or the bound would loosen a
# synchronous path.
proc jccard_idlepwr_sync_bound {d tag} {
  set dc [get_clocks -quiet -of_objects [get_pins -quiet -of_objects [get_cells -of_objects $d] -filter {IS_CLOCK}]]
  if {[llength $dc] != 1} { jcc_fail "idle power constraints: $tag first stage $d has [llength $dc] clocks" }
  set src [get_cells -quiet [all_fanin -quiet -flat -startpoints_only -only_cells $d] -filter {IS_SEQUENTIAL}]
  set x {}
  foreach c $src {
    set sc [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $c -filter {IS_CLOCK}]]
    if {$sc eq $dc} { jcc_fail "idle power constraints: $tag first stage $d is also fed from its own clock by $c" }
    lappend x $c
  }
  if {[llength $x] < 1} { jcc_fail "idle power constraints: $tag first stage $d has no cross-clock startpoint" }
  set_max_delay -datapath_only -from $x -to $d $::JCC_IDLEPWR_SYNC_NS
  puts "JCCARD_IDLEPWR_SYNC $tag [get_property NAME $d] from [llength $x] cell(s) [get_property NAME $dc] bound $::JCC_IDLEPWR_SYNC_NS"
}

proc jccard_idlepwr_constrain {} {
  set k 0
  foreach pr $::JCC_IDLEPWR_PAIRS {
    lassign $pr pat aon gated
    set m [get_cells -quiet -hierarchical -filter "NAME =~ \"$pat\" && IS_PRIMITIVE"]
    if {[llength $m] != 1} { jcc_fail "idle power constraints: [llength $m] MMCMs match $pat" }
    set nets {}
    foreach o [list $aon $gated] {
      set n [get_nets -quiet -of_objects [get_pins -quiet $m/CLKOUT$o]]
      set b [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $n -filter {DIRECTION == IN}]]
      if {[llength $b] != 1} { jcc_fail "idle power constraints: $m/CLKOUT$o drives [llength $b] cells, not one buffer" }
      set bo [get_nets -quiet -of_objects [get_pins -quiet $b/O]]
      lappend nets $bo
      if {$o == $gated} {
        if {[get_property REF_NAME $b] ne "BUFGCE"} { jcc_fail "idle power constraints: $b is [get_property REF_NAME $b], not BUFGCE" }
        # no exception on $b/CE: a plain single-cycle path (see the header, review I1)
      }
    }
    set_property CLOCK_DELAY_GROUP jcc_idlepwr_twin$k [get_nets $nets]
    puts "JCCARD_IDLEPWR_TWIN_NETS pair=$k $nets"
    incr k
  }
  # the controller's own crossings (rtl/jc_pwr_ctl.vhd's ASYNC_REG first stages: clk_core <->
  # aclk_a, bclk, init_clk): datapath-only bounds of the fastest clock's period, as the card's
  # other synchronisers are bounded; a count of zero endpoints is refused (a pattern that
  # matches nothing would leave them timed as synchronous paths)
  set ne 0
  foreach r {sa sb sg ka kb kg sq se sca} {
    # ? for the brackets: a [ in a filter glob is a character class
    set d [get_pins -quiet -hierarchical -filter "NAME =~ \"*/pwr/*ctl/${r}_reg?0?/D\""]
    if {[llength $d] != 1} { jcc_fail "idle power constraints: [llength $d] D pins match */pwr/*ctl/${r}_reg?0?/D" }
    jccard_idlepwr_sync_bound $d $r
    incr ne
  }
  set d [get_pins -quiet -hierarchical -filter {NAME =~ "*/pwr/*ctl/sidl_reg?0?*/D"}]
  if {[llength $d] < 1} { jcc_fail "idle power constraints: no sidl first stage" }
  foreach x $d { jccard_idlepwr_sync_bound $x sidl }
  incr ne [llength $d]
  puts "JCCARD_IDLEPWR_CONSTRAINED pairs=$k ce=single_cycle sync_endpoints=$ne bound=$::JCC_IDLEPWR_SYNC_NS"
}

# CLI, for the test only: `tclsh jccard_idlepwr.tcl eval <want> <has_pwr> <name> <drv> <pair> ...`
# prints "RESULT <ok> <summary>"; `tclsh jccard_idlepwr.tcl stamp <file>` prints
# "STAMP <idle> <gt> <sr>" or "ERROR <message>"; `ce <routed> <file>`, `loads <file>` and
# `mon <file>` read the rows (a Tcl list) from <file> and print "RESULT <ok> <summary>".
# Guarded so build_card.tcl's source never runs it.
if {[info exists ::argv0] && [file normalize $::argv0] eq [file normalize [info script]]} {
  set cmd [lindex $argv 0]
  if {$cmd eq "eval"} {
    set cells {}
    foreach {nm dr pr} [lrange $argv 3 end] { lappend cells [list $nm $dr $pr] }
    lassign [jccard_idlepwr_eval [lindex $argv 1] $cells [lindex $argv 2]] ok s
    puts "RESULT $ok $s"
  } elseif {$cmd in {ce loads mon}} {
    set fh [open [lindex $argv end]]; set rows [read $fh]; close $fh
    switch -- $cmd {
      ce    { lassign [jccard_idlepwr_ce_eval [lindex $argv 1] $rows] ok s }
      loads { lassign [jccard_idlepwr_load_eval $rows] ok s }
      mon   { lassign [jccard_idlepwr_mon_eval $rows] ok s }
    }
    puts "RESULT $ok $s"
  } elseif {$cmd eq "stamp"} {
    set fh [open [lindex $argv 1]]; set t [read $fh]; close $fh
    if {[catch {jccard_idlepwr_stamp $t} v]} { puts "ERROR $v" } else { puts "STAMP $v" }
  }
  exit 0
}
