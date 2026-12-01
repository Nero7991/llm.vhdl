# hw/jc/card/jccard_bplace.tcl -- subsystem B's own pblock, all of SLR0, with A's
# pblocks nested inside it (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md
# Task 6b, spec section 2.6 rev 3).  Sourced by build_card.tcl; jcc_b_region_and_children
# and jcc_b_cell_names are pure Tcl and are tested under plain tclsh by
# hw/jc/card/test_jccard_bplace.py.  Used only with run_card.sh --b-place slr0 (build_card
# -bplace slr0), on a split build (the A tile pblocks are what pb_b_slr0 nests).
#
# WHY ALL OF SLR0, NOT A COLUMN.  Rev 1/2 tried pb_b_slr0 over column X7 only (B's HBM
# port's column).  The 27B census (docs/debugging/2026-11-26_b-census-27b.md) MEASURED
# that X7 holds 0 URAM sites, so no B arm fits there.  Rev 3 (Oren) instead gives B all of
# SLR0 and nests every A pblock inside it (PARENT, MEASURED as working by the Task 18
# census's PBPROBE): A's pblocks stay soft and keep their columns; B's cells are confined
# to SLR0 and the placer chooses their columns, including the URAM-bearing ones.

# jcc_b_region_and_children <names> <ncols>: pb_b_slr0's range (all of SLR0: columns
# 0..ncols-1, rows Y0..Y3) and the sorted list of A pblock names (tile or IP) that become
# its children.  <names> is the pb_a450_* pblocks that exist (both pb_a450_x<x> and
# pb_a450_ip_x<x> match "pb_a450_*"; a name that matches neither shape is refused, as is
# two A pblocks naming the same column).  A BORDER tile's two-column pblock
# pb_a450_x<x>_<x+1> (hw/jc/a450/a450_pblocks.tcl, docs/debugging/
# 2026-11-28_a450-border-port-tiles.md) is a third shape: it overlaps its columns' pblocks by
# design, so it is outside the one-per-column rule, but its columns must be adjacent, inside
# 0..ncols-1, and no two-column name may repeat.  Rev 3 does not require every column to hold one
# (Task 6b review M2): a column the A floorplan left free is legal, so that is not checked
# here.  Pure Tcl: no Vivado object is touched, so tclsh tests this directly (as
# jcc_b_walk, retired by this task, once tested the rev 1/2 column walk).
proc jcc_b_region_and_children {names ncols} {
  if {$ncols <= 0} { error "JCCB ncols must be positive" }
  array set col {}
  array set two {}
  foreach n $names {
    if {[regexp {^pb_a450_x(\d+)_(\d+)$} $n -> a b]} {
      if {$b != $a + 1 || $b >= $ncols} { error "JCCB '$n' is not two adjacent columns inside 0..[expr {$ncols - 1}]" }
      if {[info exists two($a)]} { error "JCCB two-column pblock $n named twice" }
      set two($a) $n
      continue
    }
    if {![regexp {^pb_a450_(ip_)?x(\d+)$} $n -> _ x]} { error "JCCB '$n' is not an A pblock name" }
    if {[info exists col($x)]} { error "JCCB column $x has two A pblocks: $col($x) and $n" }
    set col($x) $n
  }
  set region "CLOCKREGION_X0Y0:CLOCKREGION_X[expr {$ncols - 1}]Y3"
  return [list $region [lsort $names]]
}

# jcc_b_pblock_names <raw>: the names jcc_b_pblock hands to jcc_b_region_and_children, from
# <raw> (every `get_pblocks -quiet pb_a450_*` name), UNFILTERED (Task 6b review I1: the
# first cut of this file matched <raw> against the helper's own name regexp before calling
# it, so the helper's "is not an A pblock name" refusal could never fire from Vivado, and
# an oddly named pb_a450_* pblock would be silently left un-nested, overlapping pb_b_slr0).
# Pure identity, but named and tested so the glue cannot regain a filter unnoticed.
proc jcc_b_pblock_names {raw} { return $raw }

# jcc_b_cell_names <split>: the exact hierarchical cell names (relative to
# $::a450_bd/card/inst/u) that make up B, by shape.  split true: the split B under
# B_CLK_SPLIT, one cell (rtl/gdn_bsplit.vhd's entity, instantiated as gb_split.u_bsplit,
# rtl/llama_top.vhd:6687).  split false: today's unsplit gb_real, three cells (MEASURED,
# jccard_ajob1d utilization_hier.rpt).  Pure Tcl, tested under tclsh for both shapes.
# <split> is 0 or 1 exactly (Task 21): any other value (a "true", a 2, an empty string) is an
# error, not a Tcl boolean coerced to a shape.
proc jcc_b_cell_names {split} {
  if {$split eq "1"} { return {gb_split.u_bsplit} }
  if {$split eq "0"} { return {gb_real.u_gdn gb_real.gen_st_tier.u_state gb_real.gen_st_tier.u_jobseq} }
  error "JCCB jcc_b_cell_names: split '$split' is not 0 or 1"
}

# jcc_b_hoisted_classify <cand> <nbrs> <bprefix>: the rule for B cells that out-of-context
# synthesis names OUTSIDE B's hierarchical cell (plan 2026-11-23-b-lanes-nwide Task 20,
# full_iphard2 diagnosis: 30 CARRY8 of gdn_block's u_conv / u_scal / u_silu_conv appeared
# at <bd>/card/ level, outside card/inst, so pb_b_slr0 did not hold them and 30 were placed
# in SLR1).  <cand> is the candidate primitive names (every primitive under the card cell
# outside card/inst, GND/VCC excluded); <nbrs> a dict cand -> the leaf cells on its SIGNAL
# nets (constant GND/VCC nets excluded: MEASURED, they join every hoisted carry to unrelated
# IP).  A candidate is B iff it has at least one neighbour under <bprefix> (B's cell) and
# EVERY neighbour is under <bprefix> or is itself a candidate (a carry chain's links).  By
# connectivity, not by name: a name rule (u_conv, u_scal, ...) is only as good as those
# instance names being unique to B across the whole card, which nothing checks.  A cell
# touching A, C or anything else is refused, and so is a cell touching only other
# candidates.  Pure Tcl.  Returns {accepted refused}.
proc jcc_b_hoisted_classify {cand nbrs bprefix} {
  set isc [dict create]
  foreach c $cand { dict set isc $c 1 }
  set acc {}; set rej {}
  foreach c $cand {
    set nb [expr {[dict exists $nbrs $c] ? [dict get $nbrs $c] : {}}]
    set hasb 0; set bad 0
    foreach o $nb {
      if {[string first "$bprefix/" $o] == 0} { set hasb 1 } elseif {![dict exists $isc $o]} { set bad 1 }
    }
    if {$hasb && !$bad} { lappend acc $c } else { lappend rej $c }
  }
  return [list $acc $rej]
}

# jcc_b_cells: resolve B's cells by exact name under the card's llama_top instance,
# choosing the shape by which root cell the netlist actually elaborated (the two
# generate branches, gb_split and gb_real, are mutually exclusive on B_CLK_SPLIT, so
# this is the same fact the generic would report).  Cross-checked against ::jcc_b_levers
# (build_card.tcl's JC_B_LEVERS stamp read, which implies the split B when set: Task 6b
# review M1): a mismatch refuses with both shapes named, rather than failing later on a
# misleading "0 cells named ..." from the wrong shape's cell list.  Each name must resolve
# to exactly one cell; a count of 0 (neither shape present, e.g. B_BEHAV) refuses at the
# first name.  Leaves ::jcc_b_split and prints JCCARD_B_CELLS.
proc jcc_b_cells {} {
  set splitcell "$::a450_bd/card/inst/u/gb_split.u_bsplit"
  set split [expr {[llength [get_cells -quiet -hierarchical -filter "NAME == \"$splitcell\""]] == 1}]
  if {[info exists ::jcc_b_levers] && $split != $::jcc_b_levers} {
    set got [expr {$split ? "the split B (gb_split.u_bsplit)" : "gb_real"}]
    set want [expr {$::jcc_b_levers ? "the split B (gb_split.u_bsplit)" : "gb_real"}]
    error "JCCB shape mismatch: the netlist elaborated $got, but JC_B_LEVERS implies $want"
  }
  set out {}
  foreach n [jcc_b_cell_names $split] {
    set full "$::a450_bd/card/inst/u/$n"
    set c [get_cells -quiet -hierarchical -filter "NAME == \"$full\""]
    if {[llength $c] != 1} { error "JCCB [llength $c] cells named $full" }
    lappend out $c
  }
  set ::jcc_b_split $split
  puts "JCCARD_B_CELLS shape [expr {$split ? "split" : "unsplit"}] cells {$out}"
  # Under the split (Task 20 rulings (a) and (c), 2026-11-28), two more groups:
  # (a) gnmx, llama_top's read mux on B's aclk_a master and rtl/b_nfx.vhd: not in
  #     gb_split's hierarchy, so by name: the hierarchical cell u/gnmx.u_nfx and gnmx's
  #     flattened leaf cells u/gnmx.* (own, sout, nout, the bst_ar*/rready mux).  It feeds
  #     the grant beside the HBM port; left in pb_card_slr1 it crossed SLR0 -> SLR1 -> SLR0
  #     on the 450 MHz read path (MEASURED full_iphard2: 27 of the card's 32 SLR0 sites).
  # (c) B's cells that out-of-context synthesis named outside the card instance, by the
  #     connectivity rule jcc_b_hoisted_classify.
  if {$split} {
    set u "$::a450_bd/card/inst/u"
    set gh [get_cells -quiet "$u/gnmx.u_nfx"]
    set gl [get_cells -quiet -filter {IS_PRIMITIVE} "$u/gnmx.*"]
    if {[llength $gh] != 1} { error "JCCB [llength $gh] cells named $u/gnmx.u_nfx (NORM_HBM gnmx expected under the split)" }
    puts "JCCARD_B_CELLS gnmx hier 1 leaves [llength $gl]"
    set card "$::a450_bd/card"
    set cand [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ \"$card/*\" && NAME !~ \"$card/inst/*\" && REF_NAME != GND && REF_NAME != VCC"]
    set nbrs [dict create]
    foreach c $cand {
      set nb {}
      foreach n [get_nets -quiet -of_objects [get_pins -quiet -of_objects $c] -filter {TYPE == SIGNAL}] {
        foreach o [get_cells -quiet -of_objects [get_pins -quiet -leaf -of_objects $n]] {
          if {$o ne $c} { lappend nb [get_property NAME $o] }
        }
      }
      dict set nbrs [get_property NAME $c] [lsort -unique $nb]
    }
    set cn [expr {[llength $cand] > 0 ? [get_property NAME $cand] : {}}]
    lassign [jcc_b_hoisted_classify $cn $nbrs [lindex $out 0]] acc rej
    puts "JCCARD_B_CELLS hoisted candidates [llength $cand] accepted [llength $acc] refused [llength $rej]"
    foreach r $rej { puts "JCCARD_B_CELLS_HOISTED_REFUSED $r" }
    set ::jcc_b_leaves [concat $gl [get_cells -quiet $acc]]
    lappend out $gh
  } else {
    set ::jcc_b_leaves {}
  }
  return $out
}

# jcc_b_pblock: create pb_b_slr0 over all of SLR0, put B's cells in it, and nest every
# existing pb_a450_* pblock (tile and IP) inside it as a child (PARENT), read back.
# Leaves ::jcc_b_region, ::jcc_b_children and ::jcc_b_cells.  Prints JCCARD_B_PBLOCK.
proc jcc_b_pblock {} {
  set ncols 0
  foreach r [get_clock_regions] {
    if {[regexp {^X(\d+)Y\d+$} [get_property NAME $r] -> x] && $x + 1 > $ncols} { set ncols [expr {$x + 1}] }
  }
  set raw {}
  foreach pb [get_pblocks -quiet pb_a450_*] { lappend raw [get_property NAME $pb] }
  if {[llength $raw] == 0} { error "JCCB no A pblock exists (a450_pblocks has not run)" }
  lassign [jcc_b_region_and_children [jcc_b_pblock_names $raw] $ncols] ::jcc_b_region ::jcc_b_children
  set ::jcc_b_cells [jcc_b_cells]
  set pb [create_pblock pb_b_slr0]
  add_cells_to_pblock $pb $::jcc_b_cells
  if {[llength $::jcc_b_leaves] > 0} { add_cells_to_pblock $pb $::jcc_b_leaves }
  resize_pblock $pb -add $::jcc_b_region
  foreach n $::jcc_b_children {
    set ip [get_pblocks $n]
    set_property PARENT pb_b_slr0 $ip
    if {[get_property PARENT $ip] ne "pb_b_slr0"} { error "JCCB $n did not take pb_b_slr0 as its parent" }
  }
  set got [get_property GRID_RANGES $pb]
  if {$got ne $::jcc_b_region} { error "JCCB pb_b_slr0 range '$got' is not all of SLR0 ('$::jcc_b_region')" }
  foreach c [concat $::jcc_b_cells $::jcc_b_leaves] {
    if {[get_pblocks -of_objects $c] ne "pb_b_slr0"} { error "JCCB $c is in pblock '[get_pblocks -of_objects $c]', not pb_b_slr0" }
  }
  puts "JCCARD_B_PBLOCK pb_b_slr0 range $::jcc_b_region children {$::jcc_b_children}"
}

# jcc_ip_hard <cols> <tag>: make the A pblock of each listed SLR0 column (x<N>: the tile
# pblock pb_a450_x<N> if the column has one, else pb_a450_ip_x<N>) HARD, IS_SOFT 0, after
# jcc_b_pblock has nested it under pb_b_slr0, so the cells assigned to it (A's tiles and the
# SAXI 29..31 IP chains) cannot be placed outside its column.  IS_SOFT 0, not
# EXCLUDE_PLACEMENT: EXCLUDE_PLACEMENT would keep B's own cells out of the whole column.
# The B gate's -ip-hard (Oren, 2026-11-28; hw/jc/b225/build_b225.tcl), shared with the card
# (Task 24b: jccard_blanes1 placed bcgrant 0.688 and bc_rs1 0.737 in X7, spilling into X6Y0
# and X6Y1, refused 10/12 IP cells; the gate passed the same layout with -ip-hard x6,x7).
# Read back and refused unless IS_SOFT 0, EXCLUDE_PLACEMENT 0, PARENT pb_b_slr0 and the cell
# count unchanged and non-zero.  Prints one <tag> line per pblock.  Returns the pblock names.
proc jcc_ip_hard {cols tag} {
  set out {}
  foreach col $cols {
    if {![regexp {^x([0-7])$} $col -> x]} { error "ip-hard: '$col' is not a column x0..x7" }
    set pb [get_pblocks -quiet pb_a450_x$x]
    if {[llength $pb] != 1} { set pb [get_pblocks -quiet pb_a450_ip_x$x] }
    if {[llength $pb] != 1} { error "ip-hard $col: no A pblock in column X$x" }
    set n0 [llength [get_cells -quiet -of_objects $pb]]
    set_property IS_SOFT FALSE $pb
    set nm [get_property NAME $pb]
    set ipc {}
    if {[info exists ::a450_pb_ip]} {
      foreach e $::a450_pb_ip { lassign $e c n ix ipb; if {$ipb eq $nm} { lappend ipc "[file tail $c]:SAXI_$n" } }
    }
    set soft [get_property IS_SOFT $pb]
    set excl [get_property EXCLUDE_PLACEMENT $pb]
    set par  [get_property PARENT $pb]
    set n1 [llength [get_cells -quiet -of_objects $pb]]
    puts "$tag $nm IS_SOFT $soft EXCLUDE_PLACEMENT $excl PARENT $par range [get_property GRID_RANGES $pb] cells $n1 ip {$ipc}"
    if {$soft ne "0"} { error "ip-hard: $nm IS_SOFT reads back '$soft', not 0" }
    if {$excl ne "0"} { error "ip-hard: $nm EXCLUDE_PLACEMENT reads back '$excl', not 0" }
    if {$par ne "pb_b_slr0"} { error "ip-hard: $nm PARENT is '$par', not pb_b_slr0 (jcc_b_pblock must nest it first)" }
    if {$n1 == 0 || $n1 != $n0} { error "ip-hard: $nm holds $n1 cells (was $n0 before IS_SOFT)" }
    lappend out $nm
  }
  return $out
}

# jcc_b_placed: after placement, B's placed sites inside SLR0 (rows Y0..Y3, any column:
# the placer chooses) must be at least JCCB_MIN_IN of B's sites (the a450 tiles' measured-
# soft-pblock rule, A450PB_MIN_IN), with no unplaced primitive; and the rest of the card
# stays in SLR1 (at most JCCB_NONB_SLR0_MAX of its sites in SLR0; 0 on jccard_ajob1d,
# JCCARD_CARD_SLR).  The non-B count is every primitive under the card whose name is NOT
# under one of B's cells, counted directly (Task 6 review M1: counting it as the card-wide
# total minus B's per-cell sums double-subtracts any site shared by two B cells, or by B
# and non-B logic, biasing the guard lenient).  Refused before routing is paid for, keeping
# the placement for diagnosis.
set JCCB_MIN_IN 0.80
set JCCB_NONB_SLR0_MAX 0.01
# jcc_b_leaf_objects <names>: {objects removed} for jcc_b_cells' leaf names (gnmx's
# flattened cells and the accepted hoisted cells) in the CURRENT netlist, from the two
# queries that found them, matched by exact NAME.  A name with no cell now is counted as
# removed (opt_design); every name removed is an error (a naming fault, not an optimisation).
proc jcc_b_leaf_objects {names} {
  if {[llength $names] == 0} { return [list {} 0] }
  set want [dict create]
  foreach n $names { dict set want $n 1 }
  set card "$::a450_bd/card"
  # each query result kept in its own variable and walked with foreach, the form jcc_b_cells
  # itself uses on objects (a concat of the two would be names again)
  set q1 [get_cells -quiet -filter {IS_PRIMITIVE} "$card/inst/u/gnmx.*"]
  set q2 [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ \"$card/*\" && NAME !~ \"$card/inst/*\""]
  set out {}
  set seen [dict create]
  foreach o $q1 {
    set n [get_property NAME $o]
    if {[dict exists $want $n] && ![dict exists $seen $n]} { lappend out $o; dict set seen $n 1 }
  }
  foreach o $q2 {
    set n [get_property NAME $o]
    if {[dict exists $want $n] && ![dict exists $seen $n]} { lappend out $o; dict set seen $n 1 }
  }
  if {[dict size $seen] == 0} {
    error "JCCB none of [dict size $want] B leaf names resolves to a cell in this netlist"
  }
  return [list $out [expr {[dict size $want] - [dict size $seen]}]]
}

# jcc_b_nonb_excluded <name> <excl>: 1 if primitive <name> lies under one of the
# hierarchical cell names in <excl> (equal to it, or below "<it>/"), else 0.  Pure Tcl.
# Used by jcc_b_placed's OPTIONAL non-B exclusion, which only the B gate passes (its stand-in
# job source bstub, gate-only logic the card does not have; coordinator ruling 2026-11-29).
# With the default empty list nothing is excluded, so the card's check is unchanged.
proc jcc_b_nonb_excluded {name excl} {
  foreach p $excl {
    if {$name eq $p || [string first "$p/" $name] == 0} { return 1 }
  }
  return 0
}

proc jcc_b_placed {{nonb_excl {}}} {
  if {![info exists ::jcc_b_region]} { puts "JCCARD_B_PLACED skipped (B placed with the card, -bplace slr1)"; return }
  set tot 0; set in 0; set np 0; set nu 0
  foreach c $::jcc_b_cells {
    lassign [a450_pb_regions $c] h p u
    incr np $p; incr nu $u
    dict for {r k} $h {
      incr tot $k
      if {[regexp {^X\d+Y(\d+)$} $r -> ry] && $ry <= 3} { incr in $k }
    }
  }
  # B's leaf cells (gnmx's flattened cells and the hoisted ones, jcc_b_cells), site by site.
  # ::jcc_b_leaves was taken from the SYNTHESISED netlist, before opt_design, which removes
  # some of those cells: get_property on a removed one died on an empty object (MEASURED,
  # b225_3_2026-11-28/full: "ERROR: [Common 17-161] Invalid option value '' specified for
  # 'object'" right after B225HBM_PLACED, the first run to reach this code with leaves; that
  # run planned 31 + 30 leaves, and full_iphard3's placed checkpoint holds 59 of its 61).
  # So the names are resolved again here, in the placed netlist (jcc_b_leaf_objects), and
  # the removed ones are counted and printed, not looked at.
  set lv [expr {[info exists ::jcc_b_leaves] ? $::jcc_b_leaves : {}}]
  lassign [jcc_b_leaf_objects $lv] lvo nrm
  puts "JCCARD_B_LEAVES planned [llength $lv] present [llength $lvo] removed_by_opt $nrm"
  if {[llength $lvo] > 0} {
    set lp [filter -quiet $lvo {LOC != ""}]
    incr np [llength $lvo]; incr nu [expr {[llength $lvo] - [llength $lp]}]
    if {[llength $lp] > 0} {
      foreach r [get_property CLOCK_REGION [get_sites -quiet -of_objects $lp]] {
        incr tot
        if {[regexp {^X\d+Y(\d+)$} $r -> ry] && $ry <= 3} { incr in }
      }
    }
  }
  set share [expr {$tot > 0 ? double($in) / $tot : 0.0}]
  set excl ""
  foreach c $::jcc_b_cells { append excl " && NAME !~ \"$c/*\"" }
  set cl [get_cells -quiet -hierarchical -filter "IS_PRIMITIVE && NAME =~ \"$::a450_bd/card/*\"$excl"]
  if {[llength $lv] > 0} {
    set isl [dict create]
    foreach c $lvo { dict set isl [get_property NAME $c] 1 }
    set keep {}
    foreach c $cl { if {![dict exists $isl [get_property NAME $c]]} { lappend keep $c } }
    set cl $keep
  }
  if {[llength $nonb_excl] > 0} {
    set keep {}; set ex {}
    foreach c $cl {
      if {[jcc_b_nonb_excluded [get_property NAME $c] $nonb_excl]} { lappend ex $c } else { lappend keep $c }
    }
    set cl $keep
    set e0 0; set e1 0
    set es [expr {[llength $ex] > 0 ? [get_sites -quiet -of_objects $ex] : {}}]
    if {[llength $es] > 0} {
      foreach r [get_property CLOCK_REGION $es] {
        if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} { incr e0 } else { incr e1 }
      }
    }
    puts "JCCARD_CARD_SLR_NONB_EXCLUDED {$nonb_excl} primitives [llength $ex] sites_slr0 $e0 sites_slr1 $e1"
  }
  set n0 0; set n1 0
  set cs [expr {[llength $cl] > 0 ? [get_sites -quiet -of_objects $cl] : {}}]
  if {[llength $cs] > 0} {
    foreach r [get_property CLOCK_REGION $cs] {
      if {[regexp {^X\d+Y(\d+)$} $r -> y] && $y <= 3} { incr n0 } else { incr n1 }
    }
  }
  set nshare [expr {($n0 + $n1) > 0 ? double($n0) / ($n0 + $n1) : 0.0}]
  set ok [expr {$np > 0 && $nu == 0 && $share >= $::JCCB_MIN_IN && $nshare <= $::JCCB_NONB_SLR0_MAX}]
  puts "JCCARD_B_PLACED primitives $np unplaced $nu sites $tot in_pblock $in share [format %.3f $share] region $::jcc_b_region [expr {$ok ? "ok" : "BAD"}]"
  puts "JCCARD_CARD_SLR_NONB sites_slr0 $n0 sites_slr1 $n1 share_slr0 [format %.4f $nshare]"
  if {!$ok} {
    write_checkpoint -force $::bd/placed_refused.dcp
    puts "JCCARD_B_PLACED_DCP $::bd/placed_refused.dcp"
    jcc_fail "B placement: share [format %.3f $share] (min $::JCCB_MIN_IN), unplaced $nu, non-B card in SLR0 [format %.4f $nshare] (max $::JCCB_NONB_SLR0_MAX)"
  }
}

# CLI, for the test only: `tclsh jccard_bplace.tcl region_children <names> <ncols>` prints
# "REGION <range> CHILDREN <list>" or "ERROR <message>"; `tclsh jccard_bplace.tcl
# cell_names <0|1>` prints "NAMES <list>"; `tclsh jccard_bplace.tcl glue <raw> <ncols>`
# runs jcc_b_pblock's own pipeline (jcc_b_pblock_names then jcc_b_region_and_children) on
# a raw name list, exactly as jcc_b_pblock would with Vivado's get_pblocks output (I1: this
# is what proves the glue adds no filter of its own).  Guarded so build_card.tcl's source
# never runs any of them.
if {[info exists ::argv0] && [file normalize $::argv0] eq [file normalize [info script]]} {
  set _cmd [lindex $argv 0]
  if {$_cmd eq "region_children" && [llength $argv] == 3} {
    if {[catch {jcc_b_region_and_children [lindex $argv 1] [lindex $argv 2]} r]} {
      puts "ERROR $r"
    } else {
      lassign $r _region _children
      puts "REGION $_region CHILDREN {$_children}"
    }
  } elseif {$_cmd eq "cell_names" && [llength $argv] == 2} {
    if {[catch {jcc_b_cell_names [lindex $argv 1]} r]} {
      puts "ERROR $r"
    } else {
      puts "NAMES $r"
    }
  } elseif {$_cmd eq "hoisted" && [llength $argv] == 4} {
    lassign [jcc_b_hoisted_classify [lindex $argv 1] [lindex $argv 2] [lindex $argv 3]] a r
    puts "ACCEPTED {$a} REFUSED {$r}"
  } elseif {$_cmd eq "nonb_excluded" && [llength $argv] == 3} {
    puts "EXCLUDED [jcc_b_nonb_excluded [lindex $argv 1] [lindex $argv 2]]"
  } elseif {$_cmd eq "glue" && [llength $argv] == 3} {
    if {[catch {jcc_b_region_and_children [jcc_b_pblock_names [lindex $argv 1]] [lindex $argv 2]} r]} {
      puts "ERROR $r"
    } else {
      lassign $r _region _children
      puts "REGION $_region CHILDREN {$_children}"
    }
  } else {
    puts "usage: tclsh jccard_bplace.tcl region_children <names> <ncols>"
    puts "   or: tclsh jccard_bplace.tcl hoisted <candidates> <cand->neighbours dict> <B prefix>"
    puts "   or: tclsh jccard_bplace.tcl cell_names <0|1>"
    puts "   or: tclsh jccard_bplace.tcl glue <raw-names> <ncols>"
    exit 2
  }
}
