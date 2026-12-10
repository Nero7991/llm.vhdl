# hw/jc/link/aurora_shcnt.tcl -- the two Aurora patch levers of the TP card
# (docs/debugging/2026-12-10_tp-rx-reinit.md):
#
#   JC_AUR_SHCNT=<n>    the RX block-sync window.  example_design/gt/<core>_wrapper.v declares
#     localparam SH_CNT_MAX   = EXAMPLE_SIMULATION ? 16'd64 : (BACKWARD_COMP_MODE2) ? 16'd64 : 16'd60000;
#     A lane that lost block lock is down for at least one whole clean window, 2 x 60000 RX user
#     clocks = 0.745 ms at 161.13 MHz, and an error inside it restarts it.  64 <= n < 60000.
#   JC_AUR_CBPERIOD=<n> the TX periodic channel-bond interval.  <core>_core.v declares
#     parameter   PERIODIC_CB_COUNT =   20'd163839,
#     After every lane reset the RX CBCC FIFO accepts nothing until the peer's next CB sequence
#     (single-lane CH_BOND_MODE 2'b00: cbcc_gtx_6466.v ANY_VLD_BTF / START_CB_WRITES /
#     FINAL_GATER all wait for CB characters), so rx_channel_up waits up to one period, 1.02 ms
#     (U(0, 1.02 ms) after block lock).  A sequence is 38 CBs x 16 user clocks = ~608 clocks of TX
#     tready low, so the TX bandwidth cost is ~608 / (n + 1): 0.37% at 163839, 3.7% at 16383.
#     6080 <= n < 163839 (6080 is the value the IP itself uses under C_EXAMPLE_SIMULATION, the
#     shortest the vendor ships).
#
# Neither line is reachable through an IP parameter without side effects (C_EXAMPLE_SIMULATION
# changes both plus the hot-plug timer, the TX lane-init count and reset delays; BACKWARD_COMP_MODE2
# is a localparam and also disables the CDR-reset FSM).  build_card.tcl rewrites the one literal
# per core after the BD's generate_target and before the IP synthesis runs (with the IP cache
# disabled), and after synthesis checks, per core, that the run's .vds synthesized the module from
# the patched path, that the .vds is newer than the patch, and that the file still holds the value
# (a regenerated output product would revert it).
#
# Pure Tcl (no Vivado commands): tested under tclsh by hw/jc/card/test_aurora_shcnt.py.
# Errors start AURORA_SHCNT_FAIL.

# lever specs: name -> {regexp hw lo hi file-suffix module-suffix}.  Each regexp's group 2 is the
# digits of the hardware literal; group 1 everything before them.
set JC_AUR_LEVERS [dict create \
  shcnt [list {(localparam[ \t]+SH_CNT_MAX[ \t]*=[ \t]*EXAMPLE_SIMULATION[ \t]*\?[ \t]*16'd64[ \t]*:[ \t]*\(BACKWARD_COMP_MODE2\)[ \t]*\?[ \t]*16'd64[ \t]*:[ \t]*16'd)([0-9]+);} \
              60000 64 59999 wrapper _WRAPPER] \
  cbp   [list {(parameter[ \t]+PERIODIC_CB_COUNT[ \t]*=[ \t]*20'd)([0-9]+),} \
              163839 6080 163838 core _core]]
set JC_SHCNT_HW 60000
set JC_SHCNT_RE [lindex [dict get $JC_AUR_LEVERS shcnt] 0]

proc jc_lever_spec {lv} {
  if {![dict exists $::JC_AUR_LEVERS $lv]} { error "AURORA_SHCNT_FAIL no lever '$lv'" }
  return [dict get $::JC_AUR_LEVERS $lv]
}

# jc_lever_check_value lv v -> v, or an error (the lever off is "no stamp", never the hw value)
proc jc_lever_check_value {lv v} {
  lassign [jc_lever_spec $lv] re hw lo hi
  if {![string is integer -strict $v] || ![regexp {^[1-9][0-9]*$} $v]} {
    error "AURORA_SHCNT_FAIL $lv value '$v' is not an integer"
  }
  if {$v < $lo || $v > $hi} { error "AURORA_SHCNT_FAIL $lv value $v outside $lo..$hi" }
  return $v
}

# jc_lever_literal lv txt -> the literal in txt; error unless exactly one line of the expected form
proc jc_lever_literal {lv txt} {
  set re [lindex [jc_lever_spec $lv] 0]
  set n [regexp -all -- $re $txt]
  if {$n != 1} { error "AURORA_SHCNT_FAIL $n $lv lines of the expected form (want 1)" }
  regexp -- $re $txt -> pre lit
  return $lit
}

# jc_lever_patch_text lv txt v -> txt with the hardware literal replaced by v; refuses a text whose
# literal is not the hardware value (another IP version, or already patched)
proc jc_lever_patch_text {lv txt v} {
  lassign [jc_lever_spec $lv] re hw
  jc_lever_check_value $lv $v
  set lit [jc_lever_literal $lv $txt]
  if {$lit != $hw} { error "AURORA_SHCNT_FAIL $lv: the generated literal is $lit, not $hw" }
  # replace the digits (match group 2) by index: no regsub escaping of `'` or `\`
  regexp -indices -- $re $txt -> pre dig
  set out [string replace $txt [lindex $dig 0] [lindex $dig 1] [format %d $v]]
  if {[jc_lever_literal $lv $out] != $v} { error "AURORA_SHCNT_FAIL $lv patch read back [jc_lever_literal $lv $out], not $v" }
  if {[string length $out] - [string length $txt] != [string length $v] - [string length $hw]} {
    error "AURORA_SHCNT_FAIL $lv patch changed more than the literal"
  }
  return $out
}

proc jc_lever_path {lv gen k} {
  set suf [lindex [jc_lever_spec $lv] 4]
  set ip [file join $gen sources_1 bd jcc ip jcc_aurtp${k}_0]
  if {$suf eq "wrapper"} {
    return [file join $ip jcc_aurtp${k}_0 example_design gt jcc_aurtp${k}_0_wrapper.v]
  }
  return [file join $ip jcc_aurtp${k}_0_core.v]
}

# jc_lever_patch_files lv gen ncore v: patch, write and read back the ncore files; returns the paths
proc jc_lever_patch_files {lv gen ncore v} {
  jc_lever_check_value $lv $v
  set paths {}
  for {set k 0} {$k < $ncore} {incr k} {
    set p [jc_lever_path $lv $gen $k]
    if {![file exists $p]} { error "AURORA_SHCNT_FAIL $lv core $k: no $p" }
    set fh [open $p]; set t [read $fh]; close $fh
    set t2 [jc_lever_patch_text $lv $t $v]
    set fh [open $p w]; puts -nonewline $fh $t2; close $fh
    set fh [open $p]; set t3 [read $fh]; close $fh
    if {[jc_lever_literal $lv $t3] != $v} { error "AURORA_SHCNT_FAIL $lv core $k: read back [jc_lever_literal $lv $t3], wrote $v" }
    puts "AURORA_SHCNT_PATCHED lever=$lv core=$k value=$v $p"
    lappend paths $p
  }
  return $paths
}

# jc_lever_verify lv gen ncore v vds_texts vds_mtimes: after the IP synthesis runs.  vds_texts:
# dict k -> the text of core k's OOC synthesis log; vds_mtimes: dict k -> its mtime (seconds).
# Each log must synthesize module jcc_aurtp<k>_0<module-suffix> from the patched path, be no older
# than the patched file, and the file must still hold v.  Returns ncore.
proc jc_lever_verify {lv gen ncore v vds_texts vds_mtimes} {
  jc_lever_check_value $lv $v
  set msuf [lindex [jc_lever_spec $lv] 5]
  for {set k 0} {$k < $ncore} {incr k} {
    set p [jc_lever_path $lv $gen $k]
    set fh [open $p]; set t [read $fh]; close $fh
    set lit [jc_lever_literal $lv $t]
    if {$lit != $v} { error "AURORA_SHCNT_FAIL $lv core $k: $p holds $lit after synthesis, not $v (regenerated?)" }
    if {![dict exists $vds_texts $k] || ![dict exists $vds_mtimes $k]} { error "AURORA_SHCNT_FAIL $lv core $k: no synthesis log" }
    set want "synthesizing module 'jcc_aurtp${k}_0${msuf}' \[$p:"
    if {[string first $want [dict get $vds_texts $k]] < 0} {
      error "AURORA_SHCNT_FAIL $lv core $k: its synthesis log does not synthesize jcc_aurtp${k}_0${msuf} from $p"
    }
    if {[dict get $vds_mtimes $k] < [file mtime $p]} {
      error "AURORA_SHCNT_FAIL $lv core $k: its synthesis log is older than the patch (a cached or stale run)"
    }
    puts "AURORA_SHCNT_VERIFIED lever=$lv core=$k value=$v"
  }
  return $ncore
}

# ---- the JC_AUR_SHCNT names the first version used (kept: the tests and the record name them) --
proc jc_shcnt_check_value {v} { return [jc_lever_check_value shcnt $v] }
proc jc_shcnt_literal {txt} { return [jc_lever_literal shcnt $txt] }
proc jc_shcnt_patch_text {txt v} { return [jc_lever_patch_text shcnt $txt $v] }
proc jc_shcnt_wrapper_path {gen k} { return [jc_lever_path shcnt $gen $k] }
