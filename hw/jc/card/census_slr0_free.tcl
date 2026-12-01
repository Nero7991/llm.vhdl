# hw/jc/card/census_slr0_free.tcl -- SLR0's FREE sites on a routed card, and the NB_ENG
# decision of spec section 2.6 rev 3 (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md
# Task 18b).  Opens a routed checkpoint (Vivado non-hardware: open_checkpoint and property
# queries only; nothing is placed, routed or written), counts SLR0's sites per resource and
# the sites the card already occupies there, and applies the rule:
#   a resource fits when need <= FREE / 1.15 (15 % headroom);
#   NB_ENG 3 if every on3 resource fits; else NB_ENG 1 in SLR0 if every on1 resource fits;
#   else SLR1.
#
#   vivado -mode batch -nojournal -notrace -log <dir>/slr0free.log \
#     -source hw/jc/card/census_slr0_free.tcl -tclargs <routed.dcp> -nonce <value>
#
# SITES ARE CLASSIFIED BY NAME (SLICE_X*Y*, RAMB36_X*Y*, RAMB18_X*Y*, URAM288_X*Y*,
# DSP48E2_X*Y*), NOT BY SITE_TYPE.  MEASURED 2026-11-26 on jccard_ajob1d's routed checkpoint
# (this script's first run): a PLACED site reports the type of what occupies it.  SLR0's 672
# 36 Kb block RAM sites read RAMBFIFO36 421 + RAMB36 250 + FIFO36 1, and its lower RAMB18
# halves RAMBFIFO18 666 + RAMB180 6, so a SITE_TYPE == RAMBFIFO36 filter counts only the
# EMPTY sites and finds none of the used ones (that run printed RAMB36 sites 421 used 0.5).
# Task 18's 672 was right only because it read an unplaced synthesis checkpoint.
#
# WHAT IS COUNTED (site occupancy, not cell count, where the two differ):
#   LUT     8 per slice site.  Used = distinct (slice, letter) LUT positions holding a placed
#           cell on the 5LUT or the 6LUT BEL (a LUT5 and a LUT6 packed into one position, or
#           a LUTRAM/SRL there, is ONE position), from each cell's LOC and BEL.  LUT
#           route-throughs are not cells and are not counted.  (`get_bels -filter
#           IS_OCCUPIED` was tried first and silently matched 0 BELs: do not use it.)
#   FF      16 per slice site.  Used = placed cells on [A-H]FF and [A-H]FF2 BELs.
#   RAMB36  RAMB36_X*Y* sites.  Used = placed RAMB36E2/FIFO36E2 cells + half of the placed
#           RAMB18E2/FIFO18E2 cells (a RAMB18 counts as half a RAMB36 site).
#   URAM    URAM288_X*Y* sites; used = occupied (IS_USED) sites.
#   DSP     DSP48E2_X*Y* sites; used = occupied (IS_USED) sites (a DSP48E2 cell is a macro,
#           so counted by its site, not by its leaf cells).
# Each used figure is also counted a second way and printed as SLR0USED_XCHECK.
#
# THE NEEDS are the UNSCALED out-of-context totals of the whole split B synthesised as ONE
# context (census_b27_bsplit.tcl, gdn_bsplit: the engine block, the state store and its
# gdn_bxfer movers, the job sequencer and the split's own buffers), copied from
# hw/jc/card/results/census_b27_2026-11-26.txt (BSCENSUS on1/on3 gdn_bsplit) and pinned to
# that file by test_census_slr0_free.py.  RAMB36 need = RAMB36 + RAMB18 / 2.
#
# Sentinels (anchored, every line prefixed):
#   ^SLR0FREE_NONCE <v>                                       first line
#   ^SLR0FREE_REGIONS <clock regions of SLR0>
#   ^SLR0FREE_SITETYPES <SITE_TYPE histogram, for the record only>
#   ^SLR0FREE <res> sites <n> used <n> free <n>
#   ^SLR0USED_XCHECK <res> ...
#   ^SLR0FIT <arm> <res> need <n> free <n> pct <p> ok|no      pct = need / (free/1.15), in %
#   ^SLR0_DECISION JC_B_NB_ENG <3|1> --b-place <slr0|slr1> [PROVISIONAL <res list>]
#   ^SLR0FREE_DONE                                            last line
# A Tcl error ends the run without SLR0FREE_DONE; gate on that, never on the exit code.

set SLR0_HEADROOM 1.15
# PROVISIONAL when an on3 resource uses at least this share of its limit (FREE / 1.15)
set SLR0_NEAR 0.90
set SLR0_RES {LUT FF RAMB36 URAM DSP}
# census_b27_2026-11-26.txt: BSCENSUS on1/on3 gdn_bsplit (RAMB36 here is RAMB36 + RAMB18/2)
#   on1 LUT 103399 FF 152924 RAMB36 90 RAMB18 130 URAM 50 DSP 193
#   on3 LUT 144733 FF 186679 RAMB36 116 RAMB18 132 URAM 50 DSP 323
set SLR0_NEED [dict create \
  on1 [dict create LUT 103399 FF 152924 RAMB36 [expr {90 + 130 / 2.0}] URAM 50 DSP 193] \
  on3 [dict create LUT 144733 FF 186679 RAMB36 [expr {116 + 132 / 2.0}] URAM 50 DSP 323]]

# slr0_site_class <site name>: SLICE, RAMB36, RAMB18, URAM or DSP by the site's NAME
# (placement-independent; see the header), else "".  Exact prefixes: RAMB18_ is a half
# site, never a RAMB36 site.
proc slr0_site_class {n} {
  if {[regexp {^(SLICE|RAMB36|RAMB18|URAM288|DSP48E2)_X\d+Y\d+$} $n -> p]} {
    return [string map {URAM288 URAM DSP48E2 DSP} $p]
  }
  return ""
}

# slr0_sites <names>: site names; returns the dict {SLICE n RAMB36 n URAM n DSP n LUT n FF n}
# of sites per resource (RAMB18 halves are not a resource of their own).
proc slr0_sites {names} {
  set d [dict create SLICE 0 RAMB36 0 URAM 0 DSP 0]
  foreach n $names {
    set c [slr0_site_class $n]
    if {$c ne "" && $c ne "RAMB18"} { dict incr d $c }
  }
  dict set d LUT [expr {8 * [dict get $d SLICE]}]
  dict set d FF  [expr {16 * [dict get $d SLICE]}]
  return $d
}

# slr0_bel_kind <bel>: for a slice BEL name (bare "A6LUT", or "SLICE_X1Y2/A6LUT", or a
# cell's BEL property "SLICEL.A6LUT"), {LUT <letter>} for a 5LUT or 6LUT (one position
# per letter), {FF <bel>} for a flip-flop BEL, else "".
proc slr0_bel_kind {bel} {
  set b [lindex [split [lindex [split $bel /] end] .] end]
  if {[regexp {^([A-H])[56]LUT$} $b -> l]} { return [list LUT $l] }
  if {[regexp {^[A-H]FF2?$} $b]} { return [list FF $b] }
  return ""
}

# slr0_ram_used <n36> <n18>: RAMB36 sites used, a RAMB18 counting half.
proc slr0_ram_used {n36 n18} { return [expr {$n36 + $n18 / 2.0}] }

# slr0_fit <need> <free>: {pct ok}; pct = need as a percentage of FREE / 1.15.
proc slr0_fit {need free} {
  set lim [expr {$free / $::SLR0_HEADROOM}]
  if {$lim <= 0} { return [list inf 0] }
  set pct [expr {100.0 * $need / $lim}]
  return [list [format %.1f $pct] [expr {$need <= $lim}]]
}

# slr0_decide <free>: free is a dict {res n}; returns {lines decision}, the SLR0FIT lines
# and the SLR0_DECISION text.
proc slr0_decide {free} {
  set lines {}
  array set allok {on1 1 on3 1}
  set near {}
  foreach arm {on3 on1} {
    foreach r $::SLR0_RES {
      set need [dict get $::SLR0_NEED $arm $r]
      set f [dict get $free $r]
      lassign [slr0_fit $need $f] pct ok
      if {!$ok} { set allok($arm) 0 }
      if {$arm eq "on3" && $ok && $need >= $::SLR0_NEAR * $f / $::SLR0_HEADROOM} { lappend near $r }
      lappend lines "SLR0FIT $arm $r need [slr0_num $need] free [slr0_num $f] pct $pct [expr {$ok ? "ok" : "no"}]"
    }
  }
  if {$allok(on3)} {
    set dec "JC_B_NB_ENG 3 --b-place slr0"
    if {[llength $near] > 0} { append dec " PROVISIONAL $near" }
  } elseif {$allok(on1)} {
    set dec "JC_B_NB_ENG 1 --b-place slr0"
  } else {
    set dec "JC_B_NB_ENG 1 --b-place slr1"
  }
  return [list $lines "SLR0_DECISION $dec"]
}

# integers print as integers, halves (block RAM) with one decimal
proc slr0_num {x} {
  if {$x == int($x)} { return [expr {int($x)}] }
  return [format %.1f $x]
}

# ---- the Vivado run ---------------------------------------------------------------------
proc slr0_fail {m} { puts "SLR0FREE_FAIL $m"; exit 1 }

proc slr0_run {dcp} {
  open_checkpoint $dcp
  set slr [get_slrs -quiet SLR0]
  if {[llength $slr] != 1} { slr0_fail "no SLR0" }
  set crs [lsort [get_property NAME [get_clock_regions -of_objects $slr]]]
  puts "SLR0FREE_REGIONS $crs"
  foreach c $crs {
    if {![regexp {^X\d+Y([0-3])$} $c]} { slr0_fail "SLR0 holds clock region $c, outside rows Y0..Y3" }
  }
  set sites [get_sites -quiet -of_objects [get_clock_regions $crs]]
  array set h {}
  foreach t [get_property SITE_TYPE $sites] { incr h($t) }
  set hist {}
  foreach t [lsort [array names h]] { lappend hist $t $h($t) }
  puts "SLR0FREE_SITETYPES $hist"
  set names [get_property NAME $sites]
  set tot [slr0_sites $names]
  array set byc {SLICE {} RAMB36 {} RAMB18 {} URAM {} DSP {}}
  foreach n $names {
    set c [slr0_site_class $n]
    if {$c ne ""} { lappend byc($c) $n }
  }
  foreach c {SLICE RAMB36 RAMB18 URAM DSP} {
    set so($c) [get_sites -quiet $byc($c)]
    if {[llength $so($c)] != [llength $byc($c)]} { slr0_fail "$c: [llength $byc($c)] names, [llength $so($c)] sites" }
  }

  # LUT and FF: the cells placed in SLR0's used slices, by LOC and BEL
  set us [filter $so(SLICE) {IS_USED}]
  array set lutpos {}; set nff 0; set nlutc 0
  set cl [get_cells -quiet -of_objects $us]
  foreach loc [get_property LOC $cl] bel [get_property BEL $cl] {
    set k [slr0_bel_kind $bel]
    if {$k eq ""} continue
    if {[lindex $k 0] eq "LUT"} { set lutpos($loc/[lindex $k 1]) 1; incr nlutc } else { incr nff }
  }
  set used [dict create LUT [array size lutpos] FF $nff]
  puts "SLR0USED_XCHECK LUT positions [array size lutpos] lut_bel_cells $nlutc"
  puts "SLR0USED_XCHECK FF cells_on_ff_bels $nff"
  puts "SLR0USED_XCHECK SLICE sites [dict get $tot SLICE] used [llength $us] empty [expr {[dict get $tot SLICE] - [llength $us]}]"

  # block RAM: the cells placed on SLR0's RAMB36 and RAMB18 sites, by REF_NAME
  set rc [get_cells -quiet -of_objects [concat $so(RAMB36) $so(RAMB18)]]
  set n36 0; set n18 0; set nother 0
  foreach r [get_property REF_NAME $rc] {
    switch -exact -- $r {
      RAMB36E2 - FIFO36E2 { incr n36 }
      RAMB18E2 - FIFO18E2 { incr n18 }
      default { incr nother }
    }
  }
  dict set used RAMB36 [slr0_ram_used $n36 $n18]
  puts "SLR0USED_XCHECK RAMB36 ramb36_cells $n36 ramb18_cells $n18 other_cells $nother used_ramb36_sites [llength [filter $so(RAMB36) {IS_USED}]] used_ramb18_sites [llength [filter $so(RAMB18) {IS_USED}]]"

  # URAM and DSP: occupied sites; second way, the distinct sites of the cells placed there
  foreach res {URAM DSP} {
    set u [llength [filter $so($res) {IS_USED}]]
    set c [get_cells -quiet -of_objects $so($res)]
    set locs [lsort -unique [get_property NAME [get_sites -quiet -of_objects $c]]]
    puts "SLR0USED_XCHECK $res used_sites $u distinct_cell_sites [llength $locs] cells [llength $c]"
    dict set used $res $u
  }

  set free [dict create]
  foreach r $::SLR0_RES {
    set s [dict get $tot $r]; set u [dict get $used $r]
    dict set free $r [expr {$s - $u}]
    puts "SLR0FREE $r sites [slr0_num $s] used [slr0_num $u] free [slr0_num [expr {$s - $u}]]"
  }
  lassign [slr0_decide $free] lines dec
  foreach l $lines { puts $l }
  puts $dec
  puts "SLR0FREE_DONE"
}

# Vivado: -tclargs <dcp> -nonce <v>.  tclsh (tests only): `tclsh census_slr0_free.tcl
# sites <names>` (or `sitesfile <file of names>`) prints "SITES <dict>"; `bel <name>` prints "BEL <kind>"; `decide <free
# dict>` prints the SLR0FIT lines and SLR0_DECISION; `ram <n36> <n18>` prints "RAM <n>".
if {[llength [info commands open_checkpoint]] > 0} {
  set ni [lsearch -exact $argv -nonce]
  if {$ni < 0} { slr0_fail "no -nonce" }
  puts "SLR0FREE_NONCE [lindex $argv [expr {$ni + 1}]]"
  slr0_run [file normalize [lindex $argv 0]]
} elseif {[info exists ::argv0] && [file normalize $::argv0] eq [file normalize [info script]]} {
  set _cmd [lindex $argv 0]
  switch -exact -- $_cmd {
    sites  { puts "SITES [slr0_sites [lindex $argv 1]]" }
    sitesfile { set _f [open [lindex $argv 1]]; puts "SITES [slr0_sites [read $_f]]"; close $_f }
    bel    { puts "BEL [slr0_bel_kind [lindex $argv 1]]" }
    ram    { puts "RAM [slr0_num [slr0_ram_used [lindex $argv 1] [lindex $argv 2]]]" }
    decide {
      lassign [slr0_decide [lindex $argv 1]] lines dec
      foreach l $lines { puts $l }
      puts $dec
    }
    default { puts "usage: tclsh census_slr0_free.tcl sites|bel|ram|decide ..."; exit 2 }
  }
}
