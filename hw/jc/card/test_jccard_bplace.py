"""hw/jc/card/test_jccard_bplace.py -- plan 2026-11-23-b-lanes-nwide Task 6b.

Runs hw/jc/card/jccard_bplace.tcl's pure helpers under plain `tclsh`: pb_b_slr0's range
(all of SLR0) and child list (every A pblock), and B's cell-name list by shape (the split
B under B_CLK_SPLIT, or today's three gb_real cells).  No Vivado, no hardware.

    python3 -m pytest hw/jc/card/test_jccard_bplace.py -q
"""
import os
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
TCL = os.path.join(HERE, "jccard_bplace.tcl")

# the jccard_ajob1d floorplan: tiles in X0..X6, the HBM-port-only IP pblock in X7.
AJOB1D_NAMES = "pb_a450_x0 pb_a450_x1 pb_a450_x2 pb_a450_x3 pb_a450_x4 pb_a450_x5 pb_a450_x6 pb_a450_ip_x7"


def _region_children(names, ncols=8):
    r = subprocess.run(["tclsh", TCL, "region_children", names, str(ncols)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    line = r.stdout.strip().splitlines()[-1]
    kind, _, rest = line.partition(" ")
    return kind, rest


def _cell_names(split):
    r = subprocess.run(["tclsh", TCL, "cell_names", str(split)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    line = r.stdout.strip().splitlines()[-1]
    kind, _, rest = line.partition(" ")
    return kind, rest


def _glue(raw, ncols=8):
    # the full pipeline jcc_b_pblock runs on get_pblocks' raw output: jcc_b_pblock_names
    # (I1: must be an unfiltered pass-through) then jcc_b_region_and_children.
    r = subprocess.run(["tclsh", TCL, "glue", raw, str(ncols)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    line = r.stdout.strip().splitlines()[-1]
    kind, _, rest = line.partition(" ")
    return kind, rest


def test_ajob1d_floorplan_gives_all_of_slr0_and_every_a_pblock_as_a_child():
    kind, rest = _region_children(AJOB1D_NAMES)
    assert kind == "REGION"
    assert rest == ("CLOCKREGION_X0Y0:CLOCKREGION_X7Y3 CHILDREN "
                     "{pb_a450_ip_x7 pb_a450_x0 pb_a450_x1 pb_a450_x2 pb_a450_x3 "
                     "pb_a450_x4 pb_a450_x5 pb_a450_x6}")


def test_region_is_all_of_slr0_for_any_ncols():
    kind, rest = _region_children("pb_a450_x0 pb_a450_x1 pb_a450_x2", 3)
    assert kind == "REGION"
    assert rest.startswith("CLOCKREGION_X0Y0:CLOCKREGION_X2Y3 ")


def test_a_column_with_no_a_pblock_is_allowed_rev3_m2():
    # X6's pblock is dropped: column 6 has no A pblock among the names.  Rev 3 does not
    # need every column covered (Task 6b review M2), so this is accepted, not refused;
    # the region is still all of SLR0.
    names = "pb_a450_x0 pb_a450_x1 pb_a450_x2 pb_a450_x3 pb_a450_x4 pb_a450_x5 pb_a450_ip_x7"
    kind, rest = _region_children(names)
    assert kind == "REGION" and rest.startswith("CLOCKREGION_X0Y0:CLOCKREGION_X7Y3 ")
    assert "pb_a450_x6" not in rest


def test_a_name_that_is_not_an_a_pblock_is_refused():
    kind, msg = _region_children("pb_a450_x0 pb_card_slr1", 1)
    assert kind == "ERROR" and "is not an A pblock name" in msg


def test_two_a_pblocks_in_one_column_is_refused():
    kind, msg = _region_children("pb_a450_x0 pb_a450_ip_x0", 1)
    assert kind == "ERROR" and "column 0 has two A pblocks" in msg


# ---- border tiles' two-column pblocks (docs/debugging/2026-11-28_a450-border-port-tiles.md) --
BORDER_NAMES = AJOB1D_NAMES + " pb_a450_x4_5 pb_a450_x5_6"


def test_border_two_column_pblocks_are_children_beside_their_columns_pblocks():
    # overlap with pb_a450_x4/x5/x6 is by design, so the one-per-column rule must not fire
    kind, rest = _region_children(BORDER_NAMES)
    assert kind == "REGION", rest
    kids = rest.split("CHILDREN ", 1)[1].strip("{}").split()
    assert "pb_a450_x4_5" in kids and "pb_a450_x5_6" in kids and len(kids) == 10


def test_border_pblock_through_the_glue_is_nested_not_refused():
    kind, rest = _glue(BORDER_NAMES)
    assert kind == "REGION" and "pb_a450_x4_5" in rest and "pb_a450_x5_6" in rest


def test_border_pblock_columns_must_be_adjacent_and_on_the_device():
    kind, msg = _region_children("pb_a450_x0 pb_a450_x4_6")
    assert kind == "ERROR" and "is not two adjacent columns" in msg
    kind, msg = _region_children("pb_a450_x0 pb_a450_x7_8")
    assert kind == "ERROR" and "is not two adjacent columns" in msg


def test_border_pblock_named_twice_is_refused():
    kind, msg = _region_children("pb_a450_x4_5 pb_a450_x4_5")
    assert kind == "ERROR" and "named twice" in msg


def test_border_teeth_old_regexp_refuses_the_two_column_name(tmp_path):
    # attribution control: the helper with the two-column branch removed (the pre-border
    # rule) refuses the name, so the acceptance above is the new branch's doing
    src = open(TCL).read()
    i = src.index("    if {[regexp {^pb_a450_x(\\d+)_(\\d+)$} $n -> a b]} {")
    j = src.index("      continue\n    }\n", i) + len("      continue\n    }\n")
    mut = src[:i] + src[j:]
    assert mut != src
    f = tmp_path / "jccard_bplace_mut.tcl"
    f.write_text(mut)
    r = subprocess.run(["tclsh", str(f), "region_children", BORDER_NAMES, "8"],
                       capture_output=True, text=True)
    out = (r.stdout + r.stderr).strip().splitlines()
    assert out and out[-1].startswith("ERROR") and "pb_a450_x4_5' is not an A pblock name" in out[-1]


def test_cell_names_split_true_is_the_one_gdn_bsplit_cell():
    assert _cell_names(1) == ("NAMES", "gb_split.u_bsplit")


def test_cell_names_split_false_is_the_three_gb_real_cells():
    assert _cell_names(0) == ("NAMES",
                               "gb_real.u_gdn gb_real.gen_st_tier.u_state gb_real.gen_st_tier.u_jobseq")


def test_i1_an_oddly_named_a_pblock_reaches_the_helpers_refusal_through_the_glue():
    # Task 6b review I1: the glue (jcc_b_pblock_names) must hand the helper EVERY raw
    # name, unfiltered, so a pb_a450_* pblock that is not a real A pblock name is refused
    # by jcc_b_region_and_children itself, not silently dropped before it is ever seen.
    kind, msg = _glue("pb_a450_x0 pb_a450_x1 pb_a450_weird", 2)
    assert kind == "ERROR" and "'pb_a450_weird' is not an A pblock name" in msg


def test_jcc_b_pblock_names_is_a_named_pass_through_not_inlined():
    # I1's fix is that this seam exists and is a plain pass-through, so jcc_b_pblock has
    # no inline regexp of its own between get_pblocks and the helper (teeth demonstrated
    # by hand against the pre-fix inline filter: see task-6b-report.md Fix round 1).
    t = open(TCL).read()
    assert "proc jcc_b_pblock_names {raw} { return $raw }" in t
    i = t.index("foreach pb [get_pblocks -quiet pb_a450_*]")
    j = t.index("jcc_b_region_and_children [jcc_b_pblock_names $raw]", i)
    between = t[i:j]
    assert "regexp" not in between
    assert "lappend raw [get_property NAME $pb]" in between


def test_jcc_b_walk_is_retired():
    # the rev 1/2 column walk (X7-only) is gone by name: this spec rev 3 gives B all of
    # SLR0, not one column.
    t = open(TCL).read()
    assert "proc jcc_b_walk" not in t
    assert "proc jcc_b_region_and_children" in t
    assert "proc jcc_b_cell_names" in t


def test_no_column_is_written_in():
    t = "\n".join(l for l in open(TCL).read().splitlines() if not l.lstrip().startswith("#"))
    assert "CLOCKREGION_X7" not in t
    assert "pb_a450_ip_x7" not in t
    assert "get_pblocks -quiet pb_a450_*" in t
    assert "set_property PARENT pb_b_slr0 $ip" in t


# ---- Task 20 rulings (a) and (c): the hoisted-cell rule (jcc_b_hoisted_classify) -------

BP = "b225_i/card/inst/u/gb_split.u_bsplit"


def _hoisted(cand, nbrs, prefix=BP):
    d = " ".join("{%s} {%s}" % (c, " ".join(n)) for c, n in nbrs.items())
    r = subprocess.run(["tclsh", TCL, "hoisted", " ".join(cand), d, prefix],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    import re
    m = re.search(r"^ACCEPTED \{(.*)\} REFUSED \{(.*)\}$", r.stdout.strip().splitlines()[-1])
    assert m, r.stdout
    return m.group(1).split(), m.group(2).split()


def test_hoisted_carry_chain_touching_only_b_is_accepted():
    """The full_iphard2 shape: carries linked to each other and to cells inside B."""
    a, b = "b225_i/card/u_conv/c0", "b225_i/card/u_conv/c1"
    acc, rej = _hoisted([a, b], {a: [BP + "/u_gdn/x_reg", b], b: [a, BP + "/u_gdn/y_reg"]})
    assert acc == [a, b] and rej == []


def test_hoisted_cell_touching_a_or_c_is_refused():
    a, b = "b225_i/card/u_conv/c0", "b225_i/card/u_x/c1"
    acc, rej = _hoisted([a, b], {
        a: [BP + "/u_gdn/x_reg", "b225_i/card/inst/u/gc_attn/y_reg"],   # C
        b: [BP + "/u_gdn/x_reg", "b225_i/top/inst/a/g_split.u/z_reg"],  # A
    })
    assert acc == [] and rej == [a, b]


def test_hoisted_cell_with_no_b_neighbour_is_refused():
    """Teeth for the at-least-one-B-neighbour half: two candidates touching only each
    other are refused, and a prefix that is a mere string prefix of B is not B."""
    a, b = "b225_i/card/u_conv/c0", "b225_i/card/u_conv/c1"
    acc, rej = _hoisted([a, b], {a: [b], b: [a]})
    assert acc == [] and rej == [a, b]
    acc, rej = _hoisted([a], {a: [BP + "X/u_gdn/x_reg"]})
    assert acc == [] and rej == [a]


def test_jcc_b_cells_adds_gnmx_and_the_hoisted_cells_under_the_split():
    t = open(TCL).read()
    assert '"$u/gnmx.u_nfx"' in t and '-filter {IS_PRIMITIVE} "$u/gnmx.*"' in t
    assert "-filter {TYPE == SIGNAL}" in t
    assert "add_cells_to_pblock $pb $::jcc_b_leaves" in t
    assert "JCCARD_B_CELLS gnmx hier 1 leaves" in t and "JCCARD_B_CELLS hoisted candidates" in t


# ---- jcc_b_leaf_objects: leaf names resolved again after opt_design --------------------
def _leaf_objects(names, present):
    script = """
source %s
set ::a450_bd b
proc get_cells {args} {
  if {[lsearch $args -hierarchical] >= 0} { return [lrange $::PRESENT 2 end] }
  return [lrange $::PRESENT 0 1]
}
proc get_property {p o} { return $o }
set ::PRESENT {%s}
if {[catch {jcc_b_leaf_objects {%s}} r]} { puts "ERROR $r" } else { puts "GOT [llength [lindex $r 0]] REMOVED [lindex $r 1]" }
""" % (TCL, present, names)
    r = subprocess.run(["tclsh"], input=script, capture_output=True, text=True)
    return (r.stdout + r.stderr).strip().splitlines()[-1]


def test_leaf_objects_counts_names_opt_removed_and_keeps_the_rest():
    # b225_3_2026-11-28/full: two of gnmx's synthesised leaves were gone after opt_design
    present = "b/card/inst/u/gnmx.a b/card/inst/u/gnmx.b b/card/h1 b/card/h2"
    assert _leaf_objects("b/card/inst/u/gnmx.a b/card/inst/u/gnmx.gone b/card/h1",
                         present) == "GOT 2 REMOVED 1"
    assert _leaf_objects("b/card/inst/u/gnmx.a b/card/h2", present) == "GOT 2 REMOVED 0"


def test_leaf_objects_refuses_when_no_name_resolves():
    out = _leaf_objects("x/y z/w", "b/card/inst/u/gnmx.a b/card/inst/u/gnmx.b b/card/h1")
    assert out.startswith("ERROR") and "none of 2 B leaf names" in out


# ---- the gate-only non-B exclusion (coordinator ruling 2026-11-29) ---------------------
def _excluded(name, excl):
    r = subprocess.run(["tclsh", TCL, "nonb_excluded", name, excl], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip().splitlines()[-1]


BSTUB = "b225_i/card/inst/u/bstub"


def test_nonb_exclusion_default_excludes_nothing():
    for n in (BSTUB + "/bp.k_i_1", BSTUB, "b225_i/card/inst/u/gnmx.own_reg", "x"):
        assert _excluded(n, "") == "EXCLUDED 0"


def test_nonb_exclusion_takes_the_named_cell_and_below_only():
    assert _excluded(BSTUB + "/bp.k_i_1", BSTUB) == "EXCLUDED 1"
    assert _excluded(BSTUB, BSTUB) == "EXCLUDED 1"
    # a sibling whose name merely starts with the same text is not under it
    assert _excluded(BSTUB + "2/bp.k_i_1", BSTUB) == "EXCLUDED 0"
    assert _excluded("b225_i/card/inst/u/gnmx.own_reg", BSTUB) == "EXCLUDED 0"


def test_jcc_b_placed_exclusion_is_optional_and_the_card_passes_none():
    t = open(TCL).read()
    assert "proc jcc_b_placed {{nonb_excl {}}} {" in t
    assert "if {[llength $nonb_excl] > 0} {" in t
    card = open(os.path.join(HERE, "build_card.tcl")).read()
    calls = [l.strip() for l in card.splitlines() if "jcc_b_placed" in l and not l.strip().startswith("#")
             and not l.strip().startswith("proc")]
    assert calls == ["jcc_b_placed"], calls


# ---- plan 2026-11-23-b-lanes-nwide Task 21: jcc_b_cell_names is 0 or 1 exactly -----------
def test_21_cell_names_anything_but_0_or_1_is_an_error():
    for bad in ("2", "true", "yes", "", "01"):
        kind, msg = _cell_names(bad)
        assert kind == "ERROR" and "is not 0 or 1" in msg, (bad, kind, msg)


def test_21_teeth_split_test_fails_when_split_returns_the_unsplit_list(tmp_path):
    # the mutant: jcc_b_cell_names 1 returns gb_real's three cells
    src = open(TCL).read()
    old = 'if {$split eq "1"} { return {gb_split.u_bsplit} }'
    assert src.count(old) == 1
    f = tmp_path / "jccard_bplace.tcl"
    f.write_text(src.replace(old, 'if {$split eq "1"} { return {gb_real.u_gdn gb_real.gen_st_tier.u_state gb_real.gen_st_tier.u_jobseq} }'))
    r = subprocess.run(["tclsh", str(f), "cell_names", "1"], capture_output=True, text=True)
    assert r.stdout.strip() != "NAMES gb_split.u_bsplit"       # the split test would fail
    # attribution control: the unmutated copy passes the same comparison
    g = tmp_path / "ctl.tcl"
    g.write_text(src)
    r = subprocess.run(["tclsh", str(g), "cell_names", "1"], capture_output=True, text=True)
    assert r.stdout.strip() == "NAMES gb_split.u_bsplit"


def test_21_jcc_b_cells_takes_the_shape_from_the_netlist_cross_checked_with_the_stamp():
    t = open(TCL).read()
    body = t[t.index("proc jcc_b_cells {}"):t.index("proc jcc_b_pblock {}")]
    assert "set split [expr {[llength [get_cells -quiet -hierarchical" in body
    assert "if {[info exists ::jcc_b_levers] && $split != $::jcc_b_levers}" in body
    assert "foreach n [jcc_b_cell_names $split]" in body
    assert 'if {[llength $c] != 1} { error "JCCB [llength $c] cells named $full" }' in body


# ---- Task 24b: jcc_ip_hard, the gate's -ip-hard shared with the card --------------------
import re  # noqa: E402

# a stub Vivado: pblocks as Tcl dicts of properties, cells per pblock
_IPH_STUB = r'''
set ::PB [dict create \
  pb_a450_x6    [dict create NAME pb_a450_x6 IS_SOFT 1 EXCLUDE_PLACEMENT 0 PARENT pb_b_slr0 GRID_RANGES CLOCKREGION_X6Y0:CLOCKREGION_X6Y3] \
  pb_a450_ip_x7 [dict create NAME pb_a450_ip_x7 IS_SOFT 1 EXCLUDE_PLACEMENT 0 PARENT pb_b_slr0 GRID_RANGES CLOCKREGION_X7Y0:CLOCKREGION_X7Y3]]
set ::NC [dict create pb_a450_x6 4 pb_a450_ip_x7 6]
set ::SETS 0
proc get_pblocks {args} { set n [lindex $args end]; if {[dict exists $::PB $n]} { return [list $n] }; return {} }
proc get_cells {args} { set pb [lindex $args end]; return [lrepeat [dict get $::NC $pb] c] }
proc get_property {p o} { return [dict get $::PB $o $p] }
proc set_property {p v o} {
  incr ::SETS
  if {$p eq "IS_SOFT"} { set v [expr {$v eq "FALSE" ? 0 : 1}] }
  dict set ::PB $o $p $v
}
set ::a450_pb_ip {{u_bd/jcc_i/d_cdc 29 6 pb_a450_x6} {u_bd/jcc_i/d_rs 29 6 pb_a450_x6}
  {u_bd/jcc_i/bcgrant 30 7 pb_a450_ip_x7} {u_bd/jcc_i/bc_rs1 31 7 pb_a450_ip_x7}}
'''


def _iph(tmp_path, extra="", src=None, cols="x6 x7"):
    tcl = src if src is not None else open(TCL).read()
    f = tmp_path / "bplace.tcl"
    f.write_text(tcl)
    s = tmp_path / "iph.tcl"
    s.write_text("source {%s}\n%s\n%s\n"
                 "if {[catch {jcc_ip_hard {%s} JCCARD_IP_HARD} e]} { puts \"ERROR $e\" } else { puts \"OK $e\" }\n"
                 % (f, _IPH_STUB, extra, cols))
    r = subprocess.run(["tclsh", str(s)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


def test_24b_ip_hard_sets_and_reads_back_both_pblocks(tmp_path):
    out = _iph(tmp_path)
    lines = re.findall(r"^JCCARD_IP_HARD (.*)$", out, re.M)
    assert lines == [
        "pb_a450_x6 IS_SOFT 0 EXCLUDE_PLACEMENT 0 PARENT pb_b_slr0 range CLOCKREGION_X6Y0:CLOCKREGION_X6Y3 cells 4 ip {d_cdc:SAXI_29 d_rs:SAXI_29}",
        "pb_a450_ip_x7 IS_SOFT 0 EXCLUDE_PLACEMENT 0 PARENT pb_b_slr0 range CLOCKREGION_X7Y0:CLOCKREGION_X7Y3 cells 6 ip {bcgrant:SAXI_30 bc_rs1:SAXI_31}"], out
    assert re.search(r"^OK pb_a450_x6 pb_a450_ip_x7$", out, re.M), out


def test_24b_ip_hard_refusals(tmp_path):
    cases = [
        ("dict set ::PB pb_a450_x6 PARENT {}", "PARENT is '', not pb_b_slr0"),
        ("dict set ::PB pb_a450_ip_x7 EXCLUDE_PLACEMENT 1", "EXCLUDE_PLACEMENT reads back '1'"),
        ("dict unset ::PB pb_a450_ip_x7", "ip-hard x7: no A pblock in column X7"),
        ("dict set ::NC pb_a450_x6 0", "holds 0 cells"),
        # a setter that does not take (Vivado refusing the property silently)
        ("proc set_property {p v o} { }", "IS_SOFT reads back '1', not 0"),
    ]
    for extra, msg in cases:
        out = _iph(tmp_path, extra)
        assert re.search(r"^ERROR .*" + re.escape(msg), out, re.M), (extra, out)
    out = _iph(tmp_path, cols="6")
    assert "ERROR ip-hard: '6' is not a column" in out, out


def test_24b_teeth_skipping_the_is_soft_set_is_refused(tmp_path):
    src = open(TCL).read()
    old = "    set_property IS_SOFT FALSE $pb\n"
    assert src.count(old) == 1
    out = _iph(tmp_path, src=src.replace(old, ""))
    assert re.search(r"^ERROR ip-hard: pb_a450_x6 IS_SOFT reads back '1', not 0$", out, re.M), out
    # attribution control: the unmutated proc on the same stub passes
    assert re.search(r"^OK ", _iph(tmp_path, src=src), re.M)


def test_24b_card_and_gate_call_the_shared_proc_after_jcc_b_pblock():
    here = os.path.dirname(os.path.abspath(__file__))
    card = open(os.path.join(here, "build_card.tcl")).read()
    gate = open(os.path.join(here, "..", "b225", "build_b225.tcl")).read()
    c = card.index('    if {$bplace eq "slr0"} { jcc_b_pblock }\n')
    i = card.index("    if {$::jcc_b_levers} { jcc_ip_hard {x6 x7} JCCARD_IP_HARD }\n")
    assert c < i < card.index('puts "JCCARD_A450_SPLIT off"') < card.index("place_design -directive ExtraTimingOpt")
    code = lambda t: "\n".join(l for l in t.splitlines() if not l.lstrip().startswith("#"))
    assert code(card).count("jcc_ip_hard") == 1      # the call only, no copy of the proc
    assert "proc jcc_ip_hard" not in card and "proc jcc_ip_hard" not in gate
    assert "set_property IS_SOFT" not in code(card) and "set_property IS_SOFT" not in code(gate)
    g = gate.index("  jcc_b_pblock\n  if {$iph ne \"none\"} {")
    assert g < gate.index("jcc_ip_hard [split $iph ,] B225HBM_IP_HARD") < gate.index("place_design")
