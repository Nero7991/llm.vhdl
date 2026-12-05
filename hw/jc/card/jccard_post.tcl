# hw/jc/card/jccard_post.tcl -- the PURE (no Vivado object) halves of build_card.tcl's
# post-synthesis and post-route gates, so each can be tested stand-alone in tclsh against
# real captured data (test_jccard_post.py). build_card.tcl gathers the objects/reports
# and calls these; nothing here queries a design.
#
# Fix round of 2026-10-07 (.superpowers/sdd/2026-10-07-jc-engine-composition/
# post-synth-audit.md): WILL-FAIL 2 (BSCAN/debug-core census), PASS-WRONGLY 4 (bus skew
# never gated) and PASS-WRONGLY 6 (CDC report whitelist matched anywhere in the row).

# ---- BSCAN / debug-core census ------------------------------------------------------
# bscans: list of {cell_name JTAG_CHAIN}.
# cores:  list of {core_name chain}, chain = C_USER_SCAN_CHAIN, or "" when the core has no
#         such property. MEASURED (jc_loader full4 vivado.log:1987-1989, and re-read on
#         jcl_routed.dcp in this fix round): get_debug_cores returns the debug HUB
#         (dbg_hub, the only core carrying C_USER_SCAN_CHAIN) AND every JTAG-AXI core
#         (jtag_axi_0, jtag_hbm: no C_USER_SCAN_CHAIN). The old census counted every core
#         as a hub, so the card's {dbg_hub, u_bd/jcc_i/jtag_hbm} read as two hubs and was
#         refused. Hubs and JTAG-AXI cores are now counted apart.
# The expected set, exactly: one BSCANE2 on chain 1 (the hub's), one on chain 3
# (*u_jc_ctl_rx/u_jc_ctl_bscan), one on chain 4 (*u_jc_frx/u_jc_bscan), none elsewhere;
# one hub, named dbg_hub, on user chain 1; one JTAG-AXI core, */jcc_i/jtag_hbm.
# Returns {ok summary}: ok 1 or 0, summary the k=v line build_card.tcl prints.
proc jccard_census_eval {bscans cores} {
  set n1 0; set n3 0; set n3ours 0; set n4 0; set n4ours 0; set nall 0
  foreach b $bscans {
    lassign $b c ch
    incr nall
    if {$ch == 1} { incr n1 }
    if {$ch == 3} { incr n3; if {[string match "*u_jc_ctl_rx/u_jc_ctl_bscan" $c]} { incr n3ours } }
    if {$ch == 4} { incr n4; if {[string match "*u_jc_frx/u_jc_bscan" $c]} { incr n4ours } }
  }
  set nhub 0; set nhub_chain1 0; set nhub_named 0; set njtagaxi 0; set njtag_hbm 0
  foreach d $cores {
    lassign $d name chv
    if {$chv ne ""} {
      incr nhub
      if {$chv == 1} { incr nhub_chain1 }
      if {$name eq "dbg_hub"} { incr nhub_named }
    } else {
      incr njtagaxi
      if {[string match "*/jcc_i/jtag_hbm" $name]} { incr njtag_hbm }
    }
  }
  set summary "total=$nall chain1=$n1 chain3=$n3 chain3_ctl=$n3ours chain4=$n4 chain4_loader=$n4ours debug_hub=$nhub debug_hub_chain1=$nhub_chain1 debug_hub_named=$nhub_named jtag_axi=$njtagaxi jtag_axi_hbm=$njtag_hbm"
  set ok [expr {$nall == 3 && $n1 == 1 && $n3 == 1 && $n3ours == 1 && $n4 == 1 && $n4ours == 1
                && $nhub == 1 && $nhub_chain1 == 1 && $nhub_named == 1
                && $njtagaxi == 1 && $njtag_hbm == 1}]
  return [list $ok $summary]
}

# ---- report_bus_skew ------------------------------------------------------------------
# Parses section 1 ("Bus Skew Report Summary") of a report_bus_skew text. Each constraint
# is an Id row (`<Id>  <Position>  <From...>`), and its numbers are on that row or on a
# continuation row ending `<Corner>  <Requirement>  <Actual>  <Slack>` (long From/To names
# wrap: MEASURED, hw/jc/loader/results/2026-10-05/full/bus_skew.rpt). A constraint with
# no paths reads `NA  <Requirement>  NA  NA` ("No bus skew paths found": MEASURED on
# jccard5's synthesized design, where the jtag_hbm XPM FIFOs' TCK does not exist until
# opt_design inserts dbg_hub; testdata/bus_skew_jccard5_synth.rpt). Returns
# {nids nrows nneg worst nna}: constraint rows, number rows, rows with negative slack,
# the worst slack seen ("" if none) and the NA rows. The caller requires nids >= its
# floor, nrows == nids (an Id whose numbers did not parse, or an NA, is a refusal: a
# constraint with no paths checks nothing) and nneg == 0.
proc jccard_bus_skew_parse {txt} {
  set in 0; set nids 0; set nrows 0; set nneg 0; set worst ""; set nna 0
  foreach l [split $txt "\n"] {
    if {!$in} {
      if {[regexp {^Id\s+Position\s+From\s} $l]} { set in 1 }
      continue
    }
    if {[regexp {^2\.\s+Bus Skew Report Per Constraint} $l]} { break }
    if {[regexp {^\d+\s+\d+\s+\S} $l]} { incr nids }
    if {[regexp {(Slow|Fast)\s+(-?[0-9.]+)\s+(-?[0-9.]+)\s+(-?[0-9.]+)\s*$} $l -> c req act s]} {
      incr nrows
      if {$s < 0} { incr nneg }
      if {$worst eq "" || $s < $worst} { set worst $s }
    }
    if {[regexp {\sNA\s+[0-9.]+\s+NA\s+NA\s*$} $l]} { incr nna }
  }
  return [list $nids $nrows $nneg $worst $nna]
}

# ---- report_cdc -details --------------------------------------------------------------
# A Critical crossing is allowed ONLY by its DESTINATION (the last column of a detail row,
# `Row ID Severity Description Depth Exception Source(From) Destination(To)`, columns
# separated by two or more spaces: MEASURED, hw/jc/loader/results/2026-10-05/full/cdc.rpt).
# The old scan whitelisted a LINE when a known name appeared anywhere in it, Source column
# included. (MEASURED in this fix round: on a real report it also tripped over the
# report's own summary-table row, `CDC-1  Critical  <n>  ...`, which names no
# synchroniser, so in practice it refused EVERY Critical crossing, named or not; the
# Source-column hole was real for a detail row but masked by that.)
# dst_ok: glob patterns a destination pin must match. refuse_ids: the CDC rule IDs refused
# even at a named synchroniser (default CDC-10, "Combinational logic detected before a
# synchronizer": the synchroniser is right and its INPUT is wrong, a glitch it can capture;
# MEASURED jccard_loop3, two of them into tok's s_pll/s_tx). Returns {nsum nrows bad named}:
# the Critical count the report's own summary table claims, the Critical detail rows parsed,
# the rows whose destination matched nothing, and the rows at a named synchroniser, each
# {verdict id pattern row} with verdict "allowed" or "refused". The caller requires nrows ==
# nsum (a row the parse missed is a refusal), bad empty and no "refused" entry in named.
proc jccard_cdc_scan {txt dst_ok {refuse_ids {CDC-10}}} {
  set nsum 0; set nrows 0; set bad {}; set named {}
  foreach l [split $txt "\n"] {
    if {[regexp {^(CDC-\d+)\s+Critical\s+(\d+)\s} $l -> id cnt]} { incr nsum $cnt; continue }
    if {![regexp {^\s*\d+\s+(CDC-\d+)\s+Critical\s} $l -> id]} { continue }
    incr nrows
    set f [regexp -all -inline {\S+(?: \S+)*} [string trim $l]]
    set dst [lindex $f end]
    set hit ""
    foreach p $dst_ok { if {[string match $p $dst]} { set hit $p; break } }
    if {$hit eq ""} { lappend bad $l; continue }
    set v [expr {[lsearch -exact $refuse_ids $id] >= 0 ? "refused" : "allowed"}]
    lappend named [list $v $id $hit [string trim $l]]
  }
  return [list $nsum $nrows $bad $named]
}

# ---- a450 Task 9b: the split-on card's report_cdc allowed list --------------------------
# jccard_a450_rules <bd> <tc>: the card's own rows under JC_A_CLK_SPLIT beyond a450_cdc_rules
# (hw/jc/a450/a450_cdc.tcl), as {label src_re dst_re}, ANCHORED regexps on the report's pin
# names.  One today: the CDC-11 reset fan-out (docs/debugging/2026-11-15_a450-card-split-
# timing.md, The 49 CDC rows): core_reset's peripheral_aresetn flop (or its replica) into
# mv4i_tcore's ar1 synchroniser.  The diagnosis's other two fan-out destinations,
# dfetch/g_dc.rst_s1 and gu.gdc.rst_s, do not exist under the split (the descriptor fetch is
# single-clock, and the utilisation counter block, only the job-cycle counter since the final
# review's I1, runs on clk_core: rtl/matvec_int4_desc_axi.vhd D_DUAL / U_DUAL), so no rule
# names them and a row into either is refused (a regression).
proc jccard_a450_rules {bd tc} {
  set b [a450_re_quote $bd]
  set t [a450_re_quote $tc]
  return [list [list core_reset_fanout_ar1 \
    "^$b/core_reset/U0/ACTIVE_LOW_PR_OUT_DFF\\\[0\\\]\\.FDRE_PER_N(_replica(_\\d+)?)?/C\$" \
    "^$t/ar1_reg/D\$"]]
}

# jccard_a450_cdc_split <rows> <rules> [refuse_ids]: the Critical rows jccard_cdc_scan found
# at no named synchroniser (its `bad` list, whole report lines), read against the split-on
# allowed list.  A row whose rule id is in refuse_ids (CDC-10: combinational logic before a
# synchroniser) is refused BEFORE any rule is tried, so no rule can allow one.  Returns
# {hits refused unknown}: a dict label -> count, and the refused and unmatched lines.
proc jccard_a450_cdc_split {rows rules {refuse_ids {CDC-10}}} {
  set hits [dict create]; set refused {}; set unknown {}
  foreach l $rows {
    set f [regexp -all -inline {\S+(?: \S+)*} [string trim $l]]
    set id [lindex $f 1]
    if {[lsearch -exact $refuse_ids $id] >= 0} { lappend refused $l; continue }
    set src [lindex $f end-1]; set dst [lindex $f end]
    set hit ""
    foreach rule $rules {
      lassign $rule lab sp dp
      if {[regexp -- $sp $src] && [regexp -- $dp $dst]} { set hit $lab; break }
    }
    if {$hit eq ""} { lappend unknown $l } else { dict incr hits $hit }
  }
  return [list $hits $refused $unknown]
}

# ---- the CATTRIP halt's report_cdc rows (2026-12-05, jccard_ip5) -------------------------
# CATTRIP -> halt_or -> eng/compute_halt is RULED asynchronous and false-pathed -through the
# halt_or output (build_card.tcl, JCCARD_CATTRIP_FALSE_PATH). jccard_n1a/n2a's report_cdc
# listed none of its 13 paths; jccard_ip5 (idle power, the engine on the gated clk_core
# twin) listed all 13, 6 of them Critical CDC-1, and the scan refused them.
# jccard_cattrip_cdc_split <rows> <src_re> <dst_pins>: a row is the halt's when its source
# matches src_re (the HBM APB PCLK, anchored), its exception column is "False Path", its id
# is CDC-1 (a single-bit level; a CDC-10 or any other kind stays unknown) and its
# destination is exactly one of dst_pins (the halt output's timing endpoints). Returns
# {allowed unknown}: the matched lines and the rest. build_card.tcl also requires each
# allowed row to have a setup path from its source through the halt_or output.
proc jccard_cattrip_cdc_split {rows src_re dst_pins} {
  set ok {}; set unknown {}
  foreach l $rows {
    set f [regexp -all -inline {\S+(?: \S+)*} [string trim $l]]
    set id [lindex $f 1]
    set src [lindex $f end-1]; set dst [lindex $f end]
    if {$id eq "CDC-1" && [lsearch -exact $f "False Path"] >= 0
        && [regexp -- $src_re $src] && [lsearch -exact $dst_pins $dst] >= 0} {
      lappend ok $l
    } else { lappend unknown $l }
  }
  return [list $ok $unknown]
}

# jccard_cattrip_cdc_check <rows>: build_card.tcl's use of the split on the open design. Only
# when a row starts at an HBM APB PCLK (no Vivado query otherwise): finds halt_or's one output
# pin and its timing endpoints, splits, and requires each allowed row to have a setup path
# from its source through that pin with EXCEPTION False Path (jcc_fail otherwise).
# Returns {allowed endpoints unknown}.
proc jccard_cattrip_cdc_check {rows} {
  if {[llength [lsearch -all -regexp $rows {/HBM_SNGLBLI_INTF_APB_INST/PCLK\s}]] == 0} {
    return [list {} {} $rows]
  }
  set c [get_cells -quiet -hierarchical -filter {NAME =~ "*/jcc_i/halt_or" && IS_PRIMITIVE == 0}]
  if {[llength $c] != 1} { jcc_fail "cattrip cdc: expected one halt_or cell, got [llength $c]"; return [list {} {} $rows] }
  set o [get_pins -quiet -of_objects $c -filter {DIRECTION == OUT}]
  if {[llength $o] != 1} { jcc_fail "cattrip cdc: expected one halt_or output pin, got [llength $o]"; return [list {} {} $rows] }
  set dst [lsort -unique [get_property NAME [all_fanout -quiet -flat -endpoints_only $o]]]
  set bd [regsub -all {[\[\].*+?^$(){}|\\]} [file dirname [get_property NAME $c]] {\\&}]
  lassign [jccard_cattrip_cdc_split $rows "^$bd/hbm/inst/\\S+/HBM_SNGLBLI_INTF_APB_INST/PCLK\$" $dst] ok un
  foreach l $ok {
    set f [regexp -all -inline {\S+(?: \S+)*} [string trim $l]]
    set p [get_timing_paths -quiet -setup -from [get_pins -quiet [lindex $f end-1]] -through $o -to [get_pins -quiet [lindex $f end]]]
    if {[llength $p] == 0} { jcc_fail "cattrip cdc: no setup path through $o for: $l"; continue }
    set ex [get_property EXCEPTION $p]
    if {$ex ne "False Path"} { jcc_fail "cattrip cdc: path not false-pathed ($ex): $l" }
  }
  return [list $ok $dst $un]
}

# ---- plan 2026-11-23-b-lanes-nwide Task 21: the B levers card's report_cdc scan ----------
# The allowed list is the B gate's own (hw/jc/b225/b225_cdc.tcl b225_cdc_rules, sourced, not
# copied), called with the card's cells.  The card and the gate share B's cell shape
# (<bd>/card/inst/u/gb_split.u_bsplit and <bd>/card/inst/u/gnmx.u_nfx; the gate's bd is
# b225_i, the card's u_bd/jcc_i), so the gdn_bsplit cell is the prefix parameter.  The one
# source that differs is the static base registers' (static_state_base,
# static_state_base_lb): the gate's stand-in sequencer bstub drives bst_state_base, while
# on the card the host writes it, and bst_const_base, into the seam's r_bst_base and
# r_bcb_base (rtl/fk33_seam.vhd A_BST_*, A_BCB_*).  NOT MEASURED on a card report yet (no
# levers card has been built): the first card build re-reads these rows by name.
#
# jccard_b_base_src <bd>: that source register's regexp, for b225_cdc_rules' <base_src>.
proc jccard_b_base_src {bd} {
  return "[a450_re_quote $bd]/fk33_seam_0/inst/r_(bst|bcb)_base_reg"
}

# jccard_b_touch_re <bd>: the pins a B row starts or ends on: the split B, gnmx (llama_top's
# read mux and b_nfx), the grant and C's three converters (the levers card's new crossings,
# gen_jc_card.py Task 16).  Anchored.
proc jccard_b_touch_re {bd} {
  set b [a450_re_quote $bd]
  return "^$b/(card/inst/u/(gb_split\\.u_bsplit|gnmx\\.)|bcgrant/|bc_(cc0|cc1|ccw)/)"
}

# jccard_b_cdc_eval <txt> <rules> <touch_re> <need>: report_cdc -details text read by the
# gate's scan (a450_cdc_scan: every Critical and Warning row against <rules>).  Of the rows
# no rule names, the ones whose source or destination matches <touch_re> are B's
# unexpected rows (rows elsewhere on the card are build_card.tcl's other scans' business).
# <need> is b225_cdc_need's labels: each must be hit, or the scan is vacuous (the gate's
# rule).  Returns {unexpected missing hits}: the unexpected B rows, the needed labels not
# hit, the dict label -> count, and the summary-count failure (Task 21 follow-up): the gate's
# own a450_cdc_verdict judges the Critical+Warning count the report's summary tables state
# against the rows parsed; only that line of its verdict is taken (its other lines are A's
# needs, judged by the split's own scan), so a report the parse misread is refused.
proc jccard_b_cdc_eval {txt rules touch_re need} {
  lassign [a450_cdc_scan $txt $rules] nsum nrows bad hits
  set cnt [lsearch -all -inline -glob [a450_cdc_verdict $nsum $nrows {} [dict create fifo_wp_gray 1 fifo_rp_gray 1]] \
           "report_cdc: summary counts *"]
  set unexp {}
  foreach l $bad {
    if {![regexp {^(\S+) (\S+) (\S+) -> (\S+)$} $l -> id sev src dst]} { lappend unexp $l; continue }
    if {[regexp -- $touch_re $src] || [regexp -- $touch_re $dst]} { lappend unexp $l }
  }
  set miss {}
  foreach n $need { if {![dict exists $hits $n]} { lappend miss $n } }
  return [list $unexp $miss $hits $cnt]
}

# ---- Task 21 follow-up: the B allowed list's NAMES, checked after synthesis ----------------
# The B rules are regexps on report_cdc PIN names, measured on the gate (b225_i).  A rule
# whose register is named differently on the card would only show after route, as an
# unlisted row.  So after synthesis, before placement, every rule's source and destination
# must name at least one CELL of the synthesised netlist, and each of the two seam base
# registers (r_bst_base, r_bcb_base) must exist; refused early as JCCARD_B_CDC_NAMES.
#
# jccard_b_base_regs <bd>: {label regexp} for each seam base register (cell names, anchored).
proc jccard_b_base_regs {bd} {
  set s "^[a450_re_quote $bd]/fk33_seam_0/inst"
  set IX {\[\d+(?::\d+)?\]}
  return [list r_bst_base "$s/r_bst_base_reg$IX\$" r_bcb_base "$s/r_bcb_base_reg$IX\$"]
}

# jccard_b_cell_re <pin_re>: a rule's pin regexp turned into the regexp of the cell that owns
# the pin, by removing the trailing pin.  The forms the B rules use, each MEASURED on the
# gate's report: a register pin /C or /D; a DSP48E2's internal output or input pin
# (/DSP_OUTPUT_INST/ALU_OUT[i], /DSP_A_B_DATA_INST/A|B[i]), where the cell may be the
# macro or its internal cell; the fabric-or-DSP alternation of static_state_base_lb; a
# LUTRAM's /DP/CLK, macro or internal cell.  Anything else is an error (a new rule shape
# must be added here by name, not guessed).
proc jccard_b_cell_re {re} {
  set IX {\[\d+(?::\d+)?\]}
  set forms [list \
    "($IX/D|/DSP_OUTPUT_INST/ALU_OUT$IX)\$" "($IX|(/DSP_OUTPUT_INST)?)\$" \
    "/DSP_OUTPUT_INST/ALU_OUT$IX\$"         "(/DSP_OUTPUT_INST)?\$" \
    "/DSP_A_B_DATA_INST/(A|B)$IX\$"         "(/DSP_A_B_DATA_INST)?\$" \
    "/DP/CLK\$"                             "(/DP)?\$" \
    "/C\$"                                  "\$" \
    "/D\$"                                  "\$"]
  foreach {suf rep} $forms {
    set n [string length $suf]
    if {[string range $re end-[expr {$n - 1}] end] eq $suf} {
      return "[string range $re 0 end-$n]$rep"
    }
  }
  error "jccard_b_cell_re: no known pin form at the end of '$re'"
}

# The rules the name check does NOT require (Task 21 review minor 1): static_state_base has
# matched 0 rows since Task 20c moved the static crossings to lbase_* (MEASURED, full_400:
# cdc_rescan_full_400.txt `CRS_with RULE static_state_base 0`), so requiring its cells could
# stop a build over a rule that guards nothing.  It stays on the allowed list itself.
set JCCARD_B_NAMES_SKIP {static_state_base}

# jccard_b_cdc_names <rules> <bd> <roots>: the cells under each of <roots> (hierarchical cell
# names: B, gnmx's b_nfx, the seam, the clock converters), gathered with get_cells (stubbed
# in the tests), against every rule's source and destination and the two base registers.
# Returns {fails lines}: one line per rule ("rule <lab> src <n> dst <n>") and per base
# register ("base <lab> <n>"), and the failures by name.
proc jccard_b_cdc_names {rules bd roots} {
  set names {}
  foreach r $roots {
    foreach c [get_cells -quiet $r] { lappend names $c }
    foreach c [get_cells -quiet -hierarchical -filter "NAME =~ \"$r/*\""] { lappend names $c }
  }
  set fails {}; set lines [list "cells [llength $names] roots [llength $roots]"]
  foreach rule $rules {
    lassign $rule lab sp dp csx cdx
    if {[lsearch -exact $::JCCARD_B_NAMES_SKIP $lab] >= 0} {
      lappend lines "rule $lab skipped (0 rows since Task 20c; still on the allowed list)"
      continue
    }
    set ns 0; set nd 0
    # a rule may carry its own cell regexps (4th and 5th elements: lbase_base_q, whose pin
    # forms include phys_opt push-outs that do not exist after synthesis)
    set cs [expr {$csx ne "" ? $csx : [jccard_b_cell_re $sp]}]
    set cd [expr {$cdx ne "" ? $cdx : [jccard_b_cell_re $dp]}]
    foreach n $names {
      if {$ns == 0 && [regexp -- $cs $n]} { incr ns }
      if {$nd == 0 && [regexp -- $cd $n]} { incr nd }
      if {$ns && $nd} break
    }
    lappend lines "rule $lab src $ns dst $nd"
    if {!$ns} { lappend fails "rule $lab: no cell matches the source $cs" }
    if {!$nd} { lappend fails "rule $lab: no cell matches the destination $cd" }
  }
  foreach {lab re} [jccard_b_base_regs $bd] {
    set k 0
    foreach n $names { if {[regexp -- $re $n]} { incr k } }
    lappend lines "base $lab $k"
    if {!$k} { lappend fails "base $lab: no cell matches $re" }
  }
  return [list $fails $lines]
}

# jccard_b_base_drivers <bs>: the cells actually driving B's static base inputs
# (bst_state_base*, bst_const_base*), compressed (bit indexes folded), so a refusal shows the
# real names.  Returns {port {cells...}} pairs.
proc jccard_b_base_drivers {bs} {
  set out {}
  foreach port {bst_state_base bst_const_base} {
    set pins [get_pins -quiet -of_objects $bs -filter "NAME =~ \"*/$port*\""]
    set drv {}
    if {[llength $pins] > 0} {
      set nets [get_nets -quiet -of_objects $pins]
      if {[llength $nets] > 0} {
        foreach p [get_pins -quiet -leaf -of_objects $nets -filter {DIRECTION == OUT}] {
          lappend drv [regsub -all {\[\d+\]} [regsub {/[^/]+$} $p {}] {[*]}]
        }
      }
    }
    lappend out $port [lsort -unique $drv]
  }
  return $out
}
