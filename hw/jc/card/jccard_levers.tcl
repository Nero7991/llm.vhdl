# hw/jc/card/jccard_levers.tcl -- pure string parsing of Vivado's synthesis trace
# `Parameter <NAME> bound to: <value>` lines. No Vivado command, no package beyond
# the base Tcl interpreter, so Task 9's test can run it under plain `tclsh` against
# real log excerpts, with no project, no license and no Vivado process.
#
# Task 9 fix round 1, C1. CRITICAL, MEASURED on three real builds (bd_wrapper.vds
# inside each build's synth_1 run directory; EVIDENCE is the excerpt fixtures this
# proc's test reads verbatim):
#   build20     (levers off): Parameter NWIDE       bound to: 0 - type: bool
#               Parameter SWEEP_PIPE  bound to: 0 - type: bool
#               Parameter SCORE_EARLY bound to: 0 - type: bool
#   build21     (C's levers on, NWIDE untouched): Parameter NWIDE bound to: 0
#               Parameter SWEEP_PIPE bound to: 1 ; Parameter SCORE_EARLY bound to: 1
#   build27b_1  (every lever on): NWIDE/SWEEP_PIPE/SCORE_EARLY/FAST_POP all `1`.
# Vivado spells a `boolean` generic's bound value as the NUMBER 0/1, never the word
# "false"/"true" -- the original build_card.tcl compared against the word and so
# refused build20 itself, the one build its own levers patch is supposed to match.
# "false"/"true" are still accepted (a future lever might not be type bool; a
# string-typed parameter such as CB_STYLE is never 0/1), but a bare word that is
# neither is reported, never silently coerced.
#
# ALSO C1: the line does not live in Vivado's own `runme.log` for a project-mode
# synth_1 run. runme.log is the project launcher's own log; the synthesis ENGINE's
# full elaboration trace -- every module's own `Parameter ... bound to` line, which
# is what carries NWIDE/SWEEP_PIPE/SCORE_EARLY (deep inside fk33_llama_top, never at
# a module-reference boundary) -- is logged only to `<top>.vds` in the same run
# directory (MEASURED: runme.log had 782 unrelated `bound to` lines, zero for NWIDE,
# in build20; bd_wrapper.vds had exactly one). build_card.tcl now reads `<top>.vds`
# where `<top>` is `[get_property top [current_fileset]]` (`jc_card_top` for this
# design), never `runme.log`, for exactly this check.

# True (1), false (0), or -1 if the token is neither -- a token is never guessed.
proc jccard_lever_bool {tok} {
  switch -- [string tolower $tok] {
    0 - false { return 0 }
    1 - true  { return 1 }
    default   { return -1 }
  }
}

# Every `Parameter $name bound to: <value>` token found in $text, in the order
# found. $name is a literal generic name (NWIDE, SWEEP_PIPE, ...), never a pattern.
proc jccard_lever_tokens {name text} {
  set out {}
  foreach {whole v} [regexp -all -inline -- "Parameter $name bound to: (\\S+)" $text] {
    lappend out $v
  }
  return $out
}

# {status detail}. status is one of:
#   off      every occurrence parses as boolean false (0 or "false"), >=1 found
#   on       every occurrence parses as boolean true (1 or "true"), >=1 found
#   missing  no occurrence at all -- an absence proves nothing (hw/fk33/CLAUDE.md:
#            "a lever's absence from the log proves nothing"), so this is refused
#            by the caller exactly like a wrong value, never read as a silent pass
#   mixed    more than one distinct boolean value, or a token that parses as
#            neither 0/false nor 1/true (a stray format change, refused rather than
#            guessed at)
proc jccard_lever_status {name text} {
  set toks [jccard_lever_tokens $name $text]
  if {[llength $toks] == 0} { return [list missing "no bind line found"] }
  set bools {}
  foreach t $toks {
    set b [jccard_lever_bool $t]
    if {$b < 0} { return [list mixed "unrecognised value '$t' among {$toks}"] }
    lappend bools $b
  }
  set uniq [lsort -unique $bools]
  if {[llength $uniq] != 1} {
    return [list mixed "inconsistent values {$toks} ([llength $toks] occurrence(s))"]
  }
  if {[lindex $uniq 0] == 0} {
    return [list off "[llength $toks] occurrence(s), all bound to 0/false"]
  }
  return [list on "[llength $toks] occurrence(s), all bound to 1/true"]
}

# {ok|bad detail}: every `Parameter $name bound to: <v>` token equals $want, at least one
# found (plan 2026-11-23-b-lanes-nwide: RECUR_LANES, an integer generic).  A missing line
# is bad, exactly as for a boolean lever: an absence proves nothing.
proc jccard_param_check {name want text} {
  set toks [jccard_lever_tokens $name $text]
  if {[llength $toks] == 0} { return [list bad "no bind line found"] }
  set uniq [lsort -unique $toks]
  if {[llength $uniq] != 1 || [lindex $uniq 0] ne $want} {
    return [list bad "bound {$toks}, expected every occurrence $want"]
  }
  return [list ok "[llength $toks] occurrence(s), all bound to $want"]
}

# ---- plan 2026-11-23-b-lanes-nwide Task 21: B's NB_ENG and CLK_SPLIT -----------------------
# jccard_b_nb_eng_want <levers> <stamp>: the NB_ENG every bind line must carry.  <stamp> is
# jc_card_bd.tcl's GENSTAMP value of JC_B_NB_ENG ("(unset)" when unset).  Under JC_B_LEVERS=1
# the card is NB_ENG 1 (spec rev 4 section 2.8; gen_jc_card.py's default, 3 refused there),
# so an unset stamp means 1 and a stamped 3 is an error here too (a BD generated before the
# retirement).  With the levers off the unsplit B has one engine (the RTL default, 1).
proc jccard_b_nb_eng_want {levers stamp} {
  if {!$levers} { return 1 }
  if {$stamp in {"" "(unset)" 1}} { return 1 }
  error "JC_B_NB_ENG stamp '$stamp' on a levers card: NB_ENG 1 only (3 is retired, spec rev 4 section 2.8)"
}

# jccard_b_lever_checks <levers> <nb_want> <text>: {{name value ok detail} ...} for NB_ENG and
# CLK_SPLIT, read from the synthesis trace by their INNER names, every occurrence (R3's
# method: gdn_block / gdn_emit_chain / gdn_state_store carry NB_ENG, gdn_state_store
# CLK_SPLIT; the card top's B_* generics have no bind line).  Under the levers both must be
# present: NB_ENG equal to <nb_want> everywhere, CLK_SPLIT on everywhere.  With the levers
# off a missing line is allowed (the unsplit B's store may bind none), but a line that is
# there must read NB_ENG <nb_want> / CLK_SPLIT off.  `ok` is 1 or 0.
proc jccard_b_lever_checks {levers nb_want text} {
  set out {}
  set toks [jccard_lever_tokens NB_ENG $text]
  if {!$levers && [llength $toks] == 0} {
    lappend out [list NB_ENG $nb_want 1 "no bind line (levers off: allowed)"]
  } else {
    lassign [jccard_param_check NB_ENG $nb_want $text] st det
    lappend out [list NB_ENG $nb_want [expr {$st eq "ok"}] $det]
  }
  lassign [jccard_lever_status CLK_SPLIT $text] st det
  if {$levers} {
    lappend out [list CLK_SPLIT $st [expr {$st eq "on"}] $det]
  } elseif {$st eq "missing"} {
    lappend out [list CLK_SPLIT off 1 "no bind line (levers off: allowed)"]
  } else {
    lappend out [list CLK_SPLIT $st [expr {$st eq "off"}] $det]
  }
  return $out
}

# ---- spec 2026-12-01-jc-swiglu-wide-design section 2 item 2: the SwiGLU on the group ports ----
# jccard_module_params <re> <text>: one dict per elaboration of a module whose name matches
# the anchored regexp <re> (`swiglu_mem` or `swiglu_mem__parameterized3`), holding the
# `Parameter <N> bound to: <v>` lines that follow its `synthesizing module '<name>'` line up
# to the next non-Parameter line.  Vivado prints a module's bind lines right under that
# line (MEASURED, jccard_blanes2 jcc_card_0.vds: swiglu_mem N/Q/LANES/WIDE_IO at 150-154),
# so the generic LANES -- which a dozen other modules also bind -- is read as swiglu_mem's.
proc jccard_module_params {re text} {
  set out {}
  set cur -1
  foreach line [split $text "\n"] {
    if {[regexp {\] synthesizing module '([^']+)'} $line -> m]} {
      if {[regexp "^(?:$re)\$" $m]} {
        lappend out [dict create]
        set cur [expr {[llength $out] - 1}]
      } else {
        set cur -1
      }
      continue
    }
    if {[regexp {^\s*Parameter (\S+) bound to: (\S+)} $line -> n v]} {
      if {$cur >= 0} {
        set d [lindex $out $cur]
        dict lappend d $n $v
        lset out $cur $d
      }
      continue
    }
    set cur -1
  }
  return $out
}

# jccard_swg_lever_checks <levers> <text>: {{name value ok detail} ...}.  Under
# JC_SWG_LEVERS=1: every `Parameter SWG_WIDE bound to` is 1 and every `SWG_LANES bound to`
# is 8 (fk33_llama_top's own bind lines, which the card wrapper's explicit generics produce),
# AND every swiglu_mem elaboration binds LANES 8 and WIDE_IO 1 -- the instance itself, so a
# top that took the generics but a unit that did not is refused too.  A missing line is
# refused (an absence proves nothing).  With the lever off: SWG_WIDE / SWG_LANES absent
# (the wrapper does not name them; MEASURED on jccard_blanes2) or 0 / 1, and every
# swiglu_mem LANES 1, WIDE_IO 0, at least one elaboration.
proc jccard_swg_lever_checks {levers text} {
  set out {}
  set want [expr {$levers ? {SWG_WIDE 1 SWG_LANES 8} : {SWG_WIDE 0 SWG_LANES 1}}]
  foreach {g w} $want {
    set toks [jccard_lever_tokens $g $text]
    if {!$levers && [llength $toks] == 0} {
      lappend out [list $g $w 1 "no bind line (lever off: allowed)"]
      continue
    }
    if {$g eq "SWG_WIDE"} {
      lassign [jccard_lever_status $g $text] st det
      set ok [expr {$st eq ($levers ? "on" : "off")}]
      lappend out [list $g $st $ok $det]
    } else {
      lassign [jccard_param_check $g $w $text] st det
      lappend out [list $g $w [expr {$st eq "ok"}] $det]
    }
  }
  set mods [jccard_module_params {swiglu_mem(?:__parameterized[0-9]+)?} $text]
  set uw [expr {$levers ? {LANES 8 WIDE_IO 1} : {LANES 1 WIDE_IO 0}}]
  if {[llength $mods] == 0} {
    lappend out [list swiglu_mem none 0 "no swiglu_mem elaboration in the trace"]
  } else {
    set bad {}
    foreach d $mods {
      foreach {g w} $uw {
        set v [expr {[dict exists $d $g] ? [dict get $d $g] : "(missing)"}]
        if {$v ne [list $w]} { lappend bad "$g={$v}" }
      }
    }
    # no lmap / string cat: Vivado 2023.2 embeds Tcl 8.5 (sim/ooc_lutdiet_ports.tcl, MEASURED)
    set lbl {}
    foreach {g w} $uw { lappend lbl "$g:$w" }
    set lbl [join $lbl ,]
    if {[llength $bad]} {
      lappend out [list swiglu_mem $lbl 0 "[llength $mods] elaboration(s), expected $lbl in every one, got [join $bad { }]"]
    } else {
      lappend out [list swiglu_mem $lbl 1 "[llength $mods] elaboration(s), all $lbl"]
    }
  }
  return $out
}

# ---- spec 2026-12-02-jc-norm-wide-design section 2 item 7: the norm on the group ports ------
# jccard_norm_lever_checks <levers> <text>: {{name value ok detail} ...}.  NORM_WIDE and
# NORM_LANES are read from fk33_llama_top's OWN elaborations (jccard_module_params), not from
# every bind line in the trace: attn_block binds a generic also named NORM_LANES, at 1
# (MEASURED, jccard_swgw1 jcc_card_0.vds line 578), so a global "every NORM_LANES is 8" would
# refuse every real log.  Under JC_NORM_LEVERS=1 every fk33_llama_top elaboration binds
# NORM_WIDE 1 and NORM_LANES 8, and every rmsnorm_bf_mem elaboration LANES 8 and WIDE_IO 1;
# a missing line is refused.  With the lever off: the top's NORM_WIDE absent or 0 and
# NORM_LANES absent or 4 (the wrapper does not name them), and every rmsnorm_bf_mem LANES 4
# with WIDE_IO 0 or absent (absent: a tree before the generic existed, jccard_swgw1).
proc jccard_norm_lever_checks {levers text} {
  set out {}
  set tops [jccard_module_params {fk33_llama_top(?:__parameterized[0-9]+)?} $text]
  set tw [expr {$levers ? {NORM_WIDE 1 NORM_LANES 8} : {NORM_WIDE 0 NORM_LANES 4}}]
  if {[llength $tops] == 0} {
    lappend out [list fk33_llama_top none 0 "no fk33_llama_top elaboration in the trace"]
  }
  foreach {g w} $tw {
    if {[llength $tops] == 0} { continue }
    set vals {}
    foreach d $tops {
      lappend vals [expr {[dict exists $d $g] ? [dict get $d $g] : "(missing)"}]
    }
    set bad 0
    foreach v $vals {
      if {$v eq [list $w]} { continue }
      if {!$levers && $v eq "(missing)"} { continue }
      set bad 1
    }
    lappend out [list $g $w [expr {!$bad}] "fk33_llama_top x[llength $tops]: {[join $vals { }]}"]
  }
  set mods [jccard_module_params {rmsnorm_bf_mem(?:__parameterized[0-9]+)?} $text]
  set uw [expr {$levers ? {LANES 8 WIDE_IO 1} : {LANES 4 WIDE_IO 0}}]
  set lbl {}
  foreach {g w} $uw { lappend lbl "$g:$w" }
  set lbl [join $lbl ,]
  if {[llength $mods] == 0} {
    lappend out [list rmsnorm_bf_mem none 0 "no rmsnorm_bf_mem elaboration in the trace"]
  } else {
    set bad {}
    foreach d $mods {
      foreach {g w} $uw {
        set v [expr {[dict exists $d $g] ? [dict get $d $g] : "(missing)"}]
        if {$v eq [list $w]} { continue }
        if {!$levers && $g eq "WIDE_IO" && $v eq "(missing)"} { continue }
        lappend bad "$g={$v}"
      }
    }
    if {[llength $bad]} {
      lappend out [list rmsnorm_bf_mem $lbl 0 "[llength $mods] elaboration(s), expected $lbl in every one, got [join $bad { }]"]
    } else {
      lappend out [list rmsnorm_bf_mem $lbl 1 "[llength $mods] elaboration(s), all $lbl"]
    }
  }
  return $out
}

# ---- plan 2026-12-02-jc-n1-levers Task 17: the N1 levers ---------------------------------
# jccard_n1_mod_check <modre> <generic> <want 0|1> <text>: {name value ok detail} for one
# generic of every elaboration of a module (anchored on `] synthesizing module`, never the
# unanchored form that also matches Vivado's `done synthesizing module` line, 0c6646b6).
# want 1: at least one elaboration, and every one binds the generic to 1 (a missing line is
# refused: an absence proves nothing).  want 0: every elaboration binds it 0 or does not name
# it (a tree from before the generic existed); zero elaborations is not refused here, because
# the module's presence is the B/A checks' business, not the lever's.
proc jccard_n1_mod_check {modre gen want text} {
  set mods [jccard_module_params $modre $text]
  set vals {}
  set bad 0
  foreach d $mods {
    set v [expr {[dict exists $d $gen] ? [lindex [dict get $d $gen] 0] : "(missing)"}]
    lappend vals $v
    if {$want} {
      if {[jccard_lever_bool $v] != 1} { set bad 1 }
    } else {
      if {$v ne "(missing)" && [jccard_lever_bool $v] != 0} { set bad 1 }
    }
  }
  if {$want && [llength $mods] == 0} { set bad 1 }
  set name [lindex [split $modre "("] 0]
  return [list "$name.$gen" $want [expr {!$bad}] "$name x[llength $mods]: {[join $vals { }]}"]
}

# jccard_n1_lever_checks <bw> <cw> <ah> <text>: JC_BW_LEVERS (fk33_llama_top's B_GRP_WIDE and
# every gdn_bsplit's GRP_WIDE), JC_CW_LEVERS (fk33_llama_top's C_GRP_WIDE) and JC_AH_LEVERS
# (every matvec_int4_desc_axi's SHAPE_FAST, the engine's own .vds).  The top's own lines, the
# norm check's reason.
proc jccard_n1_lever_checks {bw cw ah text} {
  set top {fk33_llama_top(?:__parameterized[0-9]+)?}
  return [list \
    [jccard_n1_mod_check $top B_GRP_WIDE $bw $text] \
    [jccard_n1_mod_check {gdn_bsplit(?:__parameterized[0-9]+)?} GRP_WIDE $bw $text] \
    [jccard_n1_mod_check $top C_GRP_WIDE $cw $text] \
    [jccard_n1_mod_check {matvec_int4_desc_axi(?:__parameterized[0-9]+)?} SHAPE_FAST $ah $text]]
}

# ---- plan 2026-12-02-jc-n2-b-movers Task 13: the N2 lever -------------------------------------
# jccard_n2_lever_checks <bg> <text>: JC_BG_LEVERS: fk33_llama_top's own B_BG_MOVE, every
# gdn_bsplit's BG_MOVE and every gdn_job_seq's BG (jccard_n1_mod_check's rules: want 1 needs at
# least one elaboration and every one bound to 1; want 0 refuses only a 1).
proc jccard_n2_lever_checks {bg text} {
  set top {fk33_llama_top(?:__parameterized[0-9]+)?}
  return [list \
    [jccard_n1_mod_check $top B_BG_MOVE $bg $text] \
    [jccard_n1_mod_check {gdn_bsplit(?:__parameterized[0-9]+)?} BG_MOVE $bg $text] \
    [jccard_n1_mod_check {gdn_job_seq(?:__parameterized[0-9]+)?} BG $bg $text]]
}

# ---- plan 2026-12-03-jc-tp-phase1 Task 15: the TP phase 1 lever -------------------------------
# jccard_tp_lever_checks <tp> <text>: JC_TP_LEVERS: fk33_llama_top's own TP_RES3 and TP_EMU, and
# every seq_vec_res's RES3 (the VEC_RES3 datapath reached the unit), with jccard_n1_mod_check's
# rules (want 1 needs at least one elaboration and every one bound to 1; want 0 refuses only a
# 1).  The module regex is anchored on `] synthesizing module` (jccard_module_params), so the
# `done synthesizing module` line cannot open a second, empty elaboration.
proc jccard_tp_lever_checks {tp text} {
  set top {fk33_llama_top(?:__parameterized[0-9]+)?}
  return [list \
    [jccard_n1_mod_check $top TP_RES3 $tp $text] \
    [jccard_n1_mod_check $top TP_EMU $tp $text] \
    [jccard_n1_mod_check {seq_vec_res(?:__parameterized[0-9]+)?} RES3 $tp $text]]
}

# ---- 2026-12-03: JC_TOK_CONT, the token loop's CONTINUE mode ---------------------------------
# jccard_tc_lever_checks <tc> <text>: jc_tok_top's TOK_CONTINUE and every tok_loop_fsm's and
# tok_loop_regs's CONTINUE (jccard_n1_mod_check's rules: want 1 needs at least one elaboration
# and every one bound to 1; want 0 refuses only a 1).
proc jccard_tc_lever_checks {tc text} {
  return [list \
    [jccard_n1_mod_check {jc_tok_top(?:__parameterized[0-9]+)?} TOK_CONTINUE $tc $text] \
    [jccard_n1_mod_check {tok_loop_fsm(?:__parameterized[0-9]+)?} CONTINUE $tc $text] \
    [jccard_n1_mod_check {tok_loop_regs(?:__parameterized[0-9]+)?} CONTINUE $tc $text]]
}

# ---- plan 2026-12-05-jc-tp-phase3 Task 7: the TP phase 3 lever (JC_TP_LINK) -------------------
# jccard_mod_int <modre> <gen> <want> <text>: at least one elaboration of the module and EVERY one
# bound to the integer `want` (a missing bind line is refused: an absence proves nothing).
proc jccard_mod_int {modre gen want text} {
  set mods [jccard_module_params $modre $text]
  set vals {}
  set bad [expr {[llength $mods] == 0}]
  foreach d $mods {
    set v [expr {[dict exists $d $gen] ? [lindex [dict get $d $gen] 0] : "(missing)"}]
    lappend vals $v
    if {![string is integer -strict $v] || $v != $want} { set bad 1 }
  }
  set name [lindex [split $modre "("] 0]
  return [list "$name.$gen" $want [expr {!$bad}] "$name x[llength $mods]: {[join $vals { }]}"]
}

# jccard_tp_link_checks <tpl> <mhz> <text>: JC_TP_LINK.  Under the lever: fk33_llama_top's TP_LINK
# 1 and TP_EMU not 1 (llama_top refuses the pair; the wrapper does not bind TP_EMU), tok_loop's
# HAS_LINK 0 in every elaboration (at least one: the GT channel 0 belongs to the TP wrapper), and
# tp_card_link elaborated with NCORE 8, N_TX 4, N_RX 4 and CYC_PER_US = clk_core MHz.  Off:
# TP_LINK not 1, no tok_loop bound HAS_LINK 0, and NO tp_card_link elaboration.  Module regexes are
# anchored on `] synthesizing module` (jccard_module_params).
proc jccard_tp_link_checks {tpl mhz text} {
  set top {fk33_llama_top(?:__parameterized[0-9]+)?}
  set tok {tok_loop(?:__parameterized[0-9]+)?}
  set tcl {tp_card_link(?:__parameterized[0-9]+)?}
  set out [list [jccard_n1_mod_check $top TP_LINK $tpl $text]]
  if {$tpl} {
    lappend out [jccard_n1_mod_check $top TP_EMU 0 $text]
    # inverted: want every HAS_LINK 0 with at least one elaboration
    set mods [jccard_module_params $tok $text]
    set vals {}
    set bad [expr {[llength $mods] == 0}]
    foreach d $mods {
      set v [expr {[dict exists $d HAS_LINK] ? [lindex [dict get $d HAS_LINK] 0] : "(missing)"}]
      lappend vals $v
      if {[jccard_lever_bool $v] != 0} { set bad 1 }
    }
    lappend out [list "tok_loop.HAS_LINK" 0 [expr {!$bad}] "tok_loop x[llength $mods]: {[join $vals { }]}"]
    foreach {g w} [list NCORE 8 N_TX 4 N_RX 4 CYC_PER_US $mhz] {
      lappend out [jccard_mod_int $tcl $g $w $text]
    }
  } else {
    set mods [jccard_module_params $tok $text]
    set vals {}
    set bad 0
    foreach d $mods {
      set v [expr {[dict exists $d HAS_LINK] ? [lindex [dict get $d HAS_LINK] 0] : "(missing)"}]
      lappend vals $v
      if {$v ne "(missing)" && [jccard_lever_bool $v] == 0} { set bad 1 }
    }
    lappend out [list "tok_loop.HAS_LINK" 1 [expr {!$bad}] "tok_loop x[llength $mods]: {[join $vals { }]}"]
    set n [llength [jccard_module_params $tcl $text]]
    lappend out [list "tp_card_link.count" 0 [expr {$n == 0}] "tp_card_link x$n"]
  }
  return $out
}

# ---- 2026-12-08 (c-levers): JC_C_LEVERS ------------------------------------------------------
# jccard_mod_bool <modre> <gen> <want 0|1> <text>: {name want ok detail}: at least one elaboration of
# the module and EVERY one bound to boolean `want` (a missing bind line is refused in BOTH
# directions: an absence proves nothing, and llama_top's u_attn map names the generic either way).
proc jccard_mod_bool {modre gen want text} {
  set mods [jccard_module_params $modre $text]
  set vals {}
  set bad [expr {[llength $mods] == 0}]
  foreach d $mods {
    set v [expr {[dict exists $d $gen] ? [lindex [dict get $d $gen] 0] : "(missing)"}]
    lappend vals $v
    if {[jccard_lever_bool $v] != $want} { set bad 1 }
  }
  set name [lindex [split $modre "("] 0]
  return [list "$name.$gen" $want [expr {!$bad}] "$name x[llength $mods]: {[join $vals { }]}"]
}

# jccard_c_lever_checks <c 0|1> <text>: JC_C_LEVERS.  The unit's own bind lines, every elaboration:
#   attn_block.SWEEP_PIPE      c          (strict: >= 1 elaboration, every one bound)
#   attn_block.SCORE_EARLY     0          (strict; the card never binds it on)
#   attn_block.SCORE_HDR_TREE  c          (under the lever strict; off, 0 or absent: a tree before
#                                          the map named it, jccard_tp3h, has no line)
#   attn_score_q12.HDR_TREE    c          (strict integer: the tree the score units were BUILT with)
#   fk33_llama_top.C_DBG_WIN   c          (jccard_n1_mod_check: under the lever the wrapper's bind
#                                          line must say 1; off, 0 or absent)
#   c_hang_tap.count           c ? >=1 : 0  (the hang word is elaborated exactly when asked for)
proc jccard_c_lever_checks {c text} {
  set ab {attn_block(?:__parameterized[0-9]+)?}
  set out [list [jccard_mod_bool $ab SWEEP_PIPE $c $text] [jccard_mod_bool $ab SCORE_EARLY 0 $text]]
  if {$c} {
    lappend out [jccard_mod_int $ab SCORE_HDR_TREE 1 $text]
  } else {
    set mods [jccard_module_params $ab $text]
    set vals {}
    set bad 0
    foreach d $mods {
      set v [expr {[dict exists $d SCORE_HDR_TREE] ? [lindex [dict get $d SCORE_HDR_TREE] 0] : "(missing)"}]
      lappend vals $v
      if {$v ne "(missing)" && $v ne "0"} { set bad 1 }
    }
    lappend out [list "attn_block.SCORE_HDR_TREE" 0 [expr {!$bad}] "attn_block x[llength $mods]: {[join $vals { }]}"]
  }
  lappend out [jccard_mod_int {attn_score_q12(?:__parameterized[0-9]+)?} HDR_TREE $c $text]
  lappend out [jccard_n1_mod_check {fk33_llama_top(?:__parameterized[0-9]+)?} C_DBG_WIN $c $text]
  set n [llength [jccard_module_params {c_hang_tap(?:__parameterized[0-9]+)?} $text]]
  lappend out [list "c_hang_tap.count" [expr {$c ? ">=1" : 0}] \
                 [expr {$c ? $n >= 1 : $n == 0}] "c_hang_tap x$n"]
  return $out
}

# ---- 2026-12-09 (norm-fuse): JC_NFUSE_LEVERS ---------------------------------------------------
# jccard_nfuse_lever_checks <f 0|1> <text>: JC_NFUSE_LEVERS (docs/2026-12-09_norm-fuse.md).
#   fk33_llama_top.NORM_FUSE   f   (jccard_n1_mod_check: under the lever >= 1 elaboration and every
#                                   one bound 1; off, 0 or absent: a tree before the generic existed)
#   rmsnorm_bf_mem.FUSE_SSQ    f   (the same rule on the unit's own bind lines: the sum is taken at
#                                   load time exactly when asked for, in every norm unit built)
proc jccard_nfuse_lever_checks {f text} {
  return [list [jccard_n1_mod_check {fk33_llama_top(?:__parameterized[0-9]+)?} NORM_FUSE $f $text] \
               [jccard_n1_mod_check {rmsnorm_bf_mem(?:__parameterized[0-9]+)?} FUSE_SSQ $f $text]]
}

# ---- 2026-12-09 (xdirect): JC_XDIRECT_LEVERS -------------------------------------------------
# jccard_xdirect_lever_checks <x 0|1> <text>: JC_XDIRECT_LEVERS (docs/2026-12-09_xdirect.md).
#   fk33_llama_top.A_X_TAP   x   (jccard_n1_mod_check: under the lever >= 1 elaboration and every
#                                 one bound 1; off, 0 or absent: a tree before the generic existed)
#   a_io.A_X_TAP             x   (the same rule on the unit that implements the tap)
proc jccard_xdirect_lever_checks {x text} {
  return [list [jccard_n1_mod_check {fk33_llama_top(?:__parameterized[0-9]+)?} A_X_TAP $x $text] \
               [jccard_n1_mod_check {a_io(?:__parameterized[0-9]+)?} A_X_TAP $x $text]]
}

# ---- 2026-12-10 (a-prefetch): JC_APREF_LEVERS ------------------------------------------------
# jccard_apref_lever_checks <a 0|1> <text>: lever 2 (docs/2026-12-10_a-prefetch.md), one lever in
# two halves that must agree (the top alone runs the wrong descriptor; the engine alone saves
# nothing):
#   fk33_llama_top.A_PREFETCH            a   (the card top)
#   a_desc_adapter.PTR_SKIP              a   (the adapter that issues GO alone)
#   matvec_int4_desc_axi.DESC_PREFETCH   a   (the engine cell's own .vds, as SHAPE_FAST)
# jccard_n1_mod_check's rule each: under the lever >= 1 elaboration and every one bound 1; off,
# 0 or absent (a tree before the generic existed).
proc jccard_apref_lever_checks {a text} {
  return [list [jccard_n1_mod_check {fk33_llama_top(?:__parameterized[0-9]+)?} A_PREFETCH $a $text] \
               [jccard_n1_mod_check {a_desc_adapter(?:__parameterized[0-9]+)?} PTR_SKIP $a $text] \
               [jccard_n1_mod_check {matvec_int4_desc_axi(?:__parameterized[0-9]+)?} DESC_PREFETCH $a $text]]
}

# jccard_xdirect_we_verdict <class> <list of {cell live_pins}>: {ok detail} for one memory class
# of the x direct write-enable census.  CLAUDE.md "never mirror a region from the same write
# port": builds 15/17 grounded every write enable of the region's own BRAMs beside a second array
# written from the same port, and no bench could see it.  Under x direct A's x memory takes the
# region file's writes, so BOTH memories are censused in the synthesized netlist: refused when the
# class has no block RAM at all (unchecked) or any RAM has every write-enable pin on a constant.
proc jccard_xdirect_we_verdict {cls cells} {
  if {[llength $cells] == 0} { return [list 0 "$cls: no block RAM found (unchecked)"] }
  set dead {}
  foreach c $cells { lassign $c n live; if {$live == 0} { lappend dead $n } }
  if {[llength $dead] > 0} {
    return [list 0 "$cls: [llength $dead] of [llength $cells] block RAMs have every write enable on a constant ([join $dead { }])"]
  }
  return [list 1 "$cls: [llength $cells] block RAMs, every one with live write enables"]
}

# jccard_xdirect_we_census: in an OPEN synthesized design (build_card.tcl, after open_run
# synth_1).  Returns {{regmem ok detail} {xmem ok detail}}.  The cell patterns are the RTL
# instance names: rtl/region_mem.vhd's per-region `bank` (g_region[r]) and rtl/mv4i_tcore.vhd's
# `xmem` (rtl/act_mem_dp.vhd's `mem`).  NOT RUN ON A REAL NETLIST YET (2026-12-09): the first
# x direct build is its first use; a zero count refuses rather than passes.
proc jccard_xdirect_we_census {} {
  set out {}
  foreach {cls pat} {regmem {*u_regmem/g_region[*].bank_reg*} xmem {*/xmem/mem_reg*}} {
    set cells {}
    foreach c [get_cells -hier -quiet -filter "NAME =~ \"$pat\" && REF_NAME =~ RAMB*"] {
      set live 0
      foreach pin [get_pins -quiet -of $c -filter {REF_PIN_NAME =~ WEBWE* || REF_PIN_NAME =~ WEA*}] {
        set n [get_nets -of $pin -quiet]
        if {$n ne "" && [get_property TYPE $n] ne "GROUND" && [get_property TYPE $n] ne "POWER"} { incr live }
      }
      lappend cells [list [file tail $c] $live]
    }
    lappend out [concat $cls [jccard_xdirect_we_verdict $cls $cells]]
  }
  return $out
}

# jccard_gt_loc_verdict <tpl> <channel LOCs> <COMMON LOCs>: {ok detail}.  Without the TP link: one
# GTYE4_CHANNEL at GTYE4_CHANNEL_X0Y0 (the PP lane, spec 1b.2).  Under it: exactly the eight measured
# channels GTYE4_CHANNEL_X0Y0, Y2, .., Y14 and one GTYE4_COMMON per quad, X0Y0..X0Y3 (the four
# SupportLevel-1 cores' QPLLs; an SL0 core carrying its own would be a fifth).  Pure Tcl, so the
# test runs it under tclsh on the lists a placed netlist would give.
proc jccard_gt_loc_verdict {tpl chs cms} {
  set chs [lsort -dictionary $chs]; set cms [lsort -dictionary $cms]
  if {!$tpl} {
    set ok [expr {[llength $chs] == 1 && [lindex $chs 0] eq "GTYE4_CHANNEL_X0Y0"}]
    return [list $ok "channels {$chs}, want {GTYE4_CHANNEL_X0Y0}"]
  }
  set wch {}; set wcm {}
  for {set k 0} {$k < 8} {incr k} { lappend wch "GTYE4_CHANNEL_X0Y[expr {2 * $k}]" }
  for {set q 0} {$q < 4} {incr q} { lappend wcm "GTYE4_COMMON_X0Y$q" }
  set wch [lsort -dictionary $wch]
  set ok [expr {$chs eq $wch && $cms eq $wcm}]
  return [list $ok "channels {$chs} commons {$cms}, want {$wch} {$wcm}"]
}

# CLI, for the test only: `tclsh jccard_levers.tcl <name> <file>` prints
# "STATUS <status>" and "DETAIL <detail>". Guarded so sourcing this file from
# build_card.tcl (inside Vivado, where argv0 is vivado's own) never runs it.
if {[info exists ::argv0] && [file normalize $::argv0] eq [file normalize [info script]]} {
  # `tclsh jccard_levers.tcl b_checks <levers 0|1> <nb_stamp> <file>`: one CHECK line per
  # generic ("CHECK <name> <value> <ok> <detail>"), or "ERROR <message>" for a bad stamp
  if {[llength $argv] == 4 && [lindex $argv 0] eq "b_checks"} {
    lassign $argv - lv stamp f
    if {[catch {jccard_b_nb_eng_want $lv $stamp} nw]} { puts "ERROR $nw"; exit 0 }
    set fh [open $f]; set text [read $fh]; close $fh
    foreach c [jccard_b_lever_checks $lv $nw $text] { puts "CHECK [join $c { }]" }
    exit 0
  }
  # `tclsh jccard_levers.tcl swg_checks <levers 0|1> <file>`: one CHECK line per check
  # `tclsh jccard_levers.tcl n1_checks <bw> <cw> <ah> <file>`: one CHECK line per check
  # `tclsh jccard_levers.tcl gt_loc <tpl> <channels> <commons>`: one VERDICT line
  if {[llength $argv] == 4 && [lindex $argv 0] eq "gt_loc"} {
    lassign $argv - tpl chs cms
    puts "VERDICT [join [jccard_gt_loc_verdict $tpl [split $chs ,] [split $cms ,]] { }]"
    exit 0
  }
  # `tclsh jccard_levers.tcl tp_link_checks <tpl> <mhz> <file>`: one CHECK line per check
  if {[llength $argv] == 4 && [lindex $argv 0] eq "tp_link_checks"} {
    lassign $argv - tpl mhz f
    set fh [open $f]; set text [read $fh]; close $fh
    foreach c [jccard_tp_link_checks $tpl $mhz $text] { puts "CHECK [join $c { }]" }
    exit 0
  }
  # `tclsh jccard_levers.tcl tp_checks <tp> <file>`: one CHECK line per check
  if {[llength $argv] == 3 && [lindex $argv 0] eq "tp_checks"} {
    lassign $argv - tp f
    set fh [open $f]; set text [read $fh]; close $fh
    foreach c [jccard_tp_lever_checks $tp $text] { puts "CHECK [join $c { }]" }
    exit 0
  }
  # `tclsh jccard_levers.tcl n2_checks <bg> <file>`: one CHECK line per check
  # `tclsh jccard_levers.tcl tc_checks <tc> <file>`: one CHECK line per check
  if {[llength $argv] == 3 && [lindex $argv 0] eq "tc_checks"} {
    lassign $argv - tc f
    set fh [open $f]; set text [read $fh]; close $fh
    foreach c [jccard_tc_lever_checks $tc $text] { puts "CHECK [join $c { }]" }
    exit 0
  }
  if {[llength $argv] == 3 && [lindex $argv 0] eq "n2_checks"} {
    lassign $argv - bg f
    set fh [open $f]; set text [read $fh]; close $fh
    foreach c [jccard_n2_lever_checks $bg $text] { puts "CHECK [join $c { }]" }
    exit 0
  }
  # `tclsh jccard_levers.tcl xdirect_checks <x 0|1> <file>`: one CHECK line per check (2026-12-09)
  if {[llength $argv] == 3 && [lindex $argv 0] eq "xdirect_checks"} {
    lassign $argv - x fn
    set fh [open $fn]; set text [read $fh]; close $fh
    foreach chk [jccard_xdirect_lever_checks $x $text] { puts "CHECK [join $chk { }]" }
    exit 0
  }
  # `tclsh jccard_levers.tcl apref_checks <a 0|1> <file>`: one CHECK line per check (2026-12-10)
  if {[llength $argv] == 3 && [lindex $argv 0] eq "apref_checks"} {
    lassign $argv - a fn
    set fh [open $fn]; set text [read $fh]; close $fh
    foreach chk [jccard_apref_lever_checks $a $text] { puts "CHECK [join $chk { }]" }
    exit 0
  }
  # `tclsh jccard_levers.tcl xdirect_we <class> <name:live ...>`: the census verdict (2026-12-09)
  if {[llength $argv] >= 2 && [lindex $argv 0] eq "xdirect_we"} {
    set cells {}
    foreach a [lrange $argv 2 end] { lappend cells [split $a :] }
    puts "VERDICT [join [jccard_xdirect_we_verdict [lindex $argv 1] $cells] { }]"
    exit 0
  }
  # `tclsh jccard_levers.tcl nfuse_checks <f 0|1> <file>`: one CHECK line per check (2026-12-09)
  if {[llength $argv] == 3 && [lindex $argv 0] eq "nfuse_checks"} {
    lassign $argv - f fn
    set fh [open $fn]; set text [read $fh]; close $fh
    foreach chk [jccard_nfuse_lever_checks $f $text] { puts "CHECK [join $chk { }]" }
    exit 0
  }
  # `tclsh jccard_levers.tcl c_checks <c 0|1> <file>`: one CHECK line per check (2026-12-08)
  if {[llength $argv] == 3 && [lindex $argv 0] eq "c_checks"} {
    lassign $argv - c f
    set fh [open $f]; set text [read $fh]; close $fh
    foreach chk [jccard_c_lever_checks $c $text] { puts "CHECK [join $chk { }]" }
    exit 0
  }
  if {[llength $argv] == 5 && [lindex $argv 0] eq "n1_checks"} {
    lassign $argv - bw cw ah f
    set fh [open $f]; set text [read $fh]; close $fh
    foreach c [jccard_n1_lever_checks $bw $cw $ah $text] { puts "CHECK [join $c { }]" }
    exit 0
  }
  # `tclsh jccard_levers.tcl norm_checks <levers 0|1> <file>`: one CHECK line per check
  if {[llength $argv] == 3 && [lindex $argv 0] eq "norm_checks"} {
    lassign $argv - lv f
    set fh [open $f]; set text [read $fh]; close $fh
    foreach c [jccard_norm_lever_checks $lv $text] { puts "CHECK [join $c { }]" }
    exit 0
  }
  if {[llength $argv] == 3 && [lindex $argv 0] eq "swg_checks"} {
    lassign $argv - lv f
    set fh [open $f]; set text [read $fh]; close $fh
    foreach c [jccard_swg_lever_checks $lv $text] { puts "CHECK [join $c { }]" }
    exit 0
  }
  if {[llength $argv] == 3} {
    set res [jccard_param_check [lindex $argv 0] [lindex $argv 2] [read [open [lindex $argv 1]]]]
    puts "STATUS [lindex $res 0]"
    puts "DETAIL [lindex $res 1]"
    exit 0
  }
  if {[llength $argv] != 2} {
    puts "usage: tclsh jccard_levers.tcl <parameter-name> <log-excerpt-file>"
    exit 2
  }
  set text [read [open [lindex $argv 1]]]
  set res [jccard_lever_status [lindex $argv 0] $text]
  puts "STATUS [lindex $res 0]"
  puts "DETAIL [lindex $res 1]"
}
