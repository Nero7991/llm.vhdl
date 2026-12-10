"""hw/jc/card/test_run_card.py -- Task 9, including fix round 1. Dry-run assertions
on run_card.sh (the orchestration) and static assertions on build_card.tcl (the
Vivado flow it calls). No Vivado, no git side effects, no hardware: `run_card.sh
--dry-run` only prints the commands and parameter bindings it would use, and the
real-run-only refusals (another Vivado, llama-server) are never enforced under
--dry-run (the header comment in run_card.sh explains why: a dry run's exit code
must not depend on what else happens to be running on the box).

    python3 -m pytest hw/jc/card/test_run_card.py -q
"""
import hashlib
import os
import re
import subprocess

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
RUN_CARD = os.path.join(HERE, "run_card.sh")
BUILD_CARD = os.path.join(HERE, "build_card.tcl")
PATCH = os.path.join(REPO, "hw", "jc", "card", "levers_off.patch")


def _dry_run(root, extra=(), flags=()):
    """--dry-run always needs --allow-scratch-root here: every test root is under
    pytest's tmp_path, never under /mnt/storage/fk33_builds/ (I4)."""
    args = ["bash", RUN_CARD, "--dry-run", "--allow-scratch-root", *flags, root, *extra]
    return subprocess.run(args, cwd=REPO, capture_output=True, text=True)


def _run_raw(args):
    """No automatic flags, for tests of the flags themselves."""
    return subprocess.run(["bash", RUN_CARD, *args], cwd=REPO, capture_output=True, text=True)


def _build_card_text():
    with open(BUILD_CARD) as f:
        return f.read()


def _run_card_text():
    with open(RUN_CARD) as f:
        return f.read()


# ---- run_card.sh --dry-run: the basics ---------------------------------------------

def test_dry_run_exits_zero(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert r.returncode == 0, r.stderr


def test_dry_run_touches_nothing(tmp_path):
    root = tmp_path / "root"
    _dry_run(str(root))
    assert not root.exists(), "dry-run must not create <root> or anything under it"


def test_dry_run_applies_the_levers_patch(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert re.search(r"git\s+-C\s+\S+\s+apply\s+--check\s+" + re.escape(PATCH), r.stdout), (
        "a clean --check must be proven before the real apply")
    assert re.search(r"git\s+-C\s+\S+\s+apply\s+" + re.escape(PATCH), r.stdout)
    assert PATCH in r.stdout, "the exact build12_levers_off.patch path must be printed"


def test_dry_run_part_string(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert "xcvu35p-fsvh2104-2L-e" in r.stdout


def test_dry_run_clk_core_mhz_200(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert "clk_core_mhz=200" in r.stdout
    assert "JC_CLK_CORE_MHZ=200" in r.stdout


def test_dry_run_memory_cap_24g(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert "mem_high=24G" in r.stdout
    assert re.search(r"run_capped\.sh\b.*\b24G\b", r.stdout)


def test_dry_run_swap_guard_30gib(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    # 30 GiB in bytes, the project's standing card-build swap-guard constant.
    assert "32212254720" in r.stdout
    assert re.search(r"run_capped\.sh\b.*\b32212254720\b", r.stdout)


def test_dry_run_runs_vivado_under_run_capped(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert "hw/jc/loader/run_capped.sh" in r.stdout
    assert "vivado" in r.stdout
    assert "-mode batch" in r.stdout
    assert "build_card.tcl" in r.stdout


def test_dry_run_allow_neg_reaches_tclargs(tmp_path):
    r = _dry_run(str(tmp_path / "root"), extra=["xcvu35p-fsvh2104-2L-e", "allow_neg"])
    assert re.search(r"-tclargs\b.*\ballow_neg\b", r.stdout)


def test_dry_run_rejects_bad_third_argument(tmp_path):
    r = _dry_run(str(tmp_path / "root"), extra=["xcvu35p-fsvh2104-2L-e", "garbage"])
    assert r.returncode != 0


# ---- IMPORTANT I4: the root must be under /mnt/storage/fk33_builds/ ----------------

def test_root_outside_build_tree_is_refused_by_default(tmp_path):
    r = _run_raw(["--dry-run", str(tmp_path / "root")])
    assert r.returncode != 0
    assert "JCCARD_FAIL" in r.stdout
    assert "/mnt/storage/fk33_builds/" in r.stdout


def test_allow_scratch_root_overrides_the_location_check(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert r.returncode == 0, r.stdout + r.stderr


def test_dry_run_build_tree_root_needs_no_override(tmp_path):
    # a root that DOES start with the real build tree never needs the override; this
    # only proves the match is a prefix check, not that anything is written there
    # (--dry-run touches nothing regardless).
    root = "/mnt/storage/fk33_builds/__test_run_card_py_" + tmp_path.name
    r = _run_raw(["--dry-run", root])
    assert r.returncode == 0, r.stdout + r.stderr
    assert not os.path.exists(root)


# ---- IMPORTANT I3: a stale, non-empty root is refused before anything runs --------

def test_stale_nonempty_root_is_refused(tmp_path):
    root = tmp_path / "stale"
    root.mkdir()
    (root / "build.log").write_text("JCCARD_DONE\n")  # a stale sentinel from "before"
    r = _dry_run(str(root))
    assert r.returncode != 0
    assert "JCCARD_FAIL" in r.stdout
    assert "not empty" in r.stdout


def test_empty_existing_root_is_accepted(tmp_path):
    root = tmp_path / "empty"
    root.mkdir()
    r = _dry_run(str(root))
    assert r.returncode == 0, r.stdout + r.stderr


def test_build_log_rotated_before_launch():
    text = _run_card_text()
    assert re.search(r"rm\s+-f\s+\"\$BUILD_LOG\"", text)


# ---- IMPORTANT I3: the DONE gate needs THIS run's nonce, in order, not just any
#      JCCARD_DONE line in the log --------------------------------------------------

def test_dry_run_prints_a_nonce(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    m = re.search(r"\bnonce=(\S+)", r.stdout)
    assert m, r.stdout
    assert m.group(1) != ""


def test_nonce_reaches_tclargs(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert re.search(r"-tclargs\b.*-nonce\s+\S+", r.stdout)


def test_done_gate_requires_nonce_before_done_line():
    text = _run_card_text()
    assert "NONCE_LINE" in text and "DONE_LINE" in text
    assert re.search(r"grep\s+-nE\s+\"\^JCCARD_NONCE\s+\$\{?NONCE\}?", text)
    assert re.search(r"\"\$DONE_LINE\"\s*-gt\s*\"\$NONCE_LINE\"", text)


def test_build_card_prints_nonce_first_and_refuses_without_one():
    text = _build_card_text()
    assert 'puts "JCCARD_NONCE $nonce"' in text
    assert "no -nonce given" in text
    # the nonce line must precede JCCARD_PART in the script's own text, so it is
    # also first in the log Vivado writes (after Vivado's own startup banner).
    assert text.index('puts "JCCARD_NONCE $nonce"') < text.index('puts "JCCARD_PART $part"')


# ---- minor 7: the part string is pinned unless explicitly overridden --------------

def test_other_part_refused_without_override(tmp_path):
    r = _dry_run(str(tmp_path / "root"), extra=["xcvu35p-fsvh2104-1-e"])
    assert r.returncode != 0
    assert "JCCARD_FAIL" in r.stdout
    assert "--allow-other-part" in r.stdout


def test_other_part_accepted_with_override(tmp_path):
    r = _dry_run(str(tmp_path / "root"), extra=["xcvu35p-fsvh2104-1-e"],
                 flags=["--allow-other-part"])
    assert r.returncode == 0, r.stdout + r.stderr
    assert "xcvu35p-fsvh2104-1-e" in r.stdout
    assert "-tclargs" in r.stdout


# ---- IMPORTANT I5: process-presence refusals are static+documented, and are
#      skipped (not silently always-pass, SKIPPED) under --dry-run --------------------

def test_dry_run_never_enforces_process_presence_checks(tmp_path):
    # whatever is actually running on the box this test executes on, a dry run's
    # exit code must not depend on it.
    r = _dry_run(str(tmp_path / "root"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert "llama-server is running" not in r.stdout
    assert "another Vivado is already running" not in r.stdout


def test_vivado_presence_check_uses_proc_exe_not_pgrep():
    text = _run_card_text()
    assert "/proc/" in text
    assert "unwrapped/lnx64.o/vivado" in text
    assert "readlink" in text and "/exe" in text
    # "pgrep -f" and "cmdline" are named only in the explanatory comment (why NOT to
    # use them); there must be no actual `pgrep -f` INVOCATION.
    assert not re.search(r"^\s*pgrep\s+-f\b", text, re.M)
    assert not re.search(r"\bpgrep\s+-f\b.*vivado", text, re.I)


def test_llama_server_presence_check_and_override_flag():
    text = _run_card_text()
    assert "llama-server" in text
    assert "--allow-llama-server" in text
    assert "ALLOW_LLAMA_SERVER" in text


def test_memory_budget_printed_at_launch(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert re.search(r"JCCARD_MEMORY_BUDGET\b.*MemAvailable=", r.stdout)
    assert "SwapFree=" in r.stdout


# ---- run_card.sh: the sentinel is anchored, read from Vivado's own log -------------

def test_sentinel_grep_is_anchored():
    text = _run_card_text()
    assert re.search(r"grep\s+-nE\s+\"\^JCCARD_NONCE", text)
    assert re.search(r"grep\s+-nE\s+'\^JCCARD_DONE'", text)
    assert re.search(r"grep\s+-E\s+'\^JCCARD_FAIL'", text)


def test_sentinel_not_gated_on_exit_code_alone():
    text = _run_card_text()
    # the log line, not $RC, decides SENTINEL_OK
    assert "SENTINEL_OK" in text
    assert "$BUILD_LOG" in text


def test_pipefail_is_set():
    text = _run_card_text()
    assert re.search(r"^set\s+-\S*o\s+pipefail\S*$", text, re.M) or "pipefail" in text.splitlines()[0:40][0] or \
        any("pipefail" in l and l.strip().startswith("set") for l in text.splitlines())


# ---- minor 8: provenance records the regenerated files' own sha256 ----------------

def test_provenance_records_regenerated_file_hashes():
    text = _run_card_text()
    for f in ("jc_card_bd.tcl", "jc_card.xdc", "jc_card_top.vhd", "fk33_card.vhd"):
        assert f in text
    assert re.search(r"sha256sum\s+\"\$SRC/\$f\"", text) or "sha256sum" in text
    assert "PROVENANCE.txt" in text


# ---- minor 9: a dry run must never print a line starting with JCCARD_DONE --------

def test_dry_run_never_prints_a_line_starting_with_jccard_done(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert not re.search(r"^JCCARD_DONE", r.stdout, re.M), r.stdout
    assert "JCCARD_DONE" in r.stdout  # it is still mentioned, just not as that line


# ---- build_card.tcl: source list ---------------------------------------------------

def test_source_list_has_a_util_ctr():
    text = _build_card_text()
    assert "a_util_ctr.vhd" in text


def test_source_list_has_jc_ctl_core():
    text = _build_card_text()
    assert "jc_ctl_core.vhd" in text
    # jc_ctl_core.vhd itself must stay VHDL-93 (module-reference top); only the
    # units under it (jc_ctl_pkg, jc_ctl_frame_core, jc_ctl_exec) are 2008.
    assert "rtl/jc_ctl_core.vhd" in text
    assert "CTL_2008" in text and "jc_ctl_frame_core.vhd" in text


def test_source_list_has_27b_package():
    text = _build_card_text()
    assert "model_cfg_pkg_QWEN38_27B.vhd" in text


def test_source_list_excludes_the_9b_package():
    text = _build_card_text()
    # the 9B model_cfg_pkg.vhd must never be added directly: jc_card_bd.tcl refuses
    # the build if it is present in sources_1.
    assert "add_files -norecurse $repo/rtl/model_cfg_pkg.vhd" not in text


def test_part_default_is_2l():
    text = _build_card_text()
    assert "xcvu35p-fsvh2104-2L-e" in text


def test_vhdl2008_readback_loop_present():
    text = _build_card_text()
    assert "FILE_TYPE {VHDL 2008}" in text
    assert "VHDL 2008" in text and "jcc_fail" in text


# ---- build_card.tcl: CRITICAL C1, the lever check ----------------------------------

def test_lever_check_present():
    text = _build_card_text()
    for lever in ("NWIDE", "SWEEP_PIPE", "SCORE_EARLY"):
        assert lever in text
    assert "bound to" in text
    assert "JCCARD_LEVERS_OK" in text


def test_lever_check_refuses_on_missing_bind_line():
    # build_card.tcl's own "missing" branch is dynamic ($detail comes from the
    # shared proc); the literal message lives in jccard_levers.tcl, tested here
    # since that is what actually produces it (test_jccard_levers.py exercises the
    # proc itself against real log excerpts).
    with open(os.path.join(HERE, "jccard_levers.tcl")) as f:
        levers_text = f.read()
    assert "no bind line found" in levers_text
    text = _build_card_text()
    assert "missing" in text and "not applied, or the log moved" in text


def test_lever_check_uses_the_shared_parsing_proc():
    text = _build_card_text()
    assert "source $here/jccard_levers.tcl" in text
    assert "jccard_lever_status" in text


def test_lever_check_reads_the_synthesis_vds_not_runme_log():
    # CRITICAL C1 (second half): the deep elaboration trace carrying
    # NWIDE/SWEEP_PIPE/SCORE_EARLY lives only in <top>.vds, never in runme.log
    # (MEASURED on three real builds: see jccard_levers.tcl's header and
    # test_jccard_levers.py's fixtures). "runme.log" is still named in the
    # explanatory comment (why NOT to read it); the actual log-path ASSIGNMENT
    # must build a `.vds` path and must not reference runme.log.
    # (2026-10-07: gathered from every synthesis run's *.vds; see the test below.)
    text = _build_card_text()
    i = text.index("source $here/jccard_levers.tcl")
    j = text.index("JCCARD_LEVERS_OK", i)
    assert re.search(r"glob -nocomplain -directory .* \*\.vds", text[i:j])
    for line in text[i:j].splitlines():
        if not line.strip().startswith("#"):
            assert "runme.log" not in line


# ---- build_card.tcl: CRITICAL C2, the BSCAN check ----------------------------------

def _census_text():
    """build_card.tcl gathers the census; jccard_post.tcl's jccard_census_eval judges it
    (post-synth-audit fix round, 2026-10-07)."""
    with open(os.path.join(HERE, "jccard_post.tcl")) as f:
        return _build_card_text() + f.read()


def test_bscan_check_present():
    text = _census_text()
    assert "BSCANE2" in text
    assert "chain3" in text and "chain4" in text
    assert "get_debug_cores" in text
    assert "JCCARD_BSCAN_SUMMARY" in text
    assert "source $here/jccard_post.tcl" in _build_card_text()


def test_bscan_check_allows_exactly_one_hub_on_chain_1_only():
    # Revised 2026-10-07 (post-synth-audit.md WILL-FAIL 2): the debug cores are the hub
    # AND the JTAG-AXI cores, counted apart; the set is exact (one dbg_hub on chain 1,
    # one jtag_hbm). The behaviour is tested by test_jccard_post.py's census test, which
    # runs build_card.tcl's own census procs; this only pins the shape of the rule.
    text = _census_text()
    assert re.search(r"\$nhub\s*==\s*1\s*&&\s*\$nhub_chain1\s*==\s*1", text)
    assert re.search(r"\$njtagaxi\s*==\s*1\s*&&\s*\$njtag_hbm\s*==\s*1", text)
    # the old all-or-nothing refusal must be gone from the actual CHECK (it may
    # still be named in an explanatory comment about what was wrong with it)
    for line in text.splitlines():
        if "||" in line or "jcc_fail" in line:
            assert not re.search(r"\$nhub\s*!=\s*0\b", line)


def test_bscan_census_runs_after_opt_design_and_before_bitstream():
    text = _build_card_text()
    assert "jccard_bscan_check post_opt_design" in text
    assert "jccard_bscan_check pre_write_bitstream" in text
    assert text.index("jccard_bscan_check post_opt_design") < text.index("place_design")
    assert text.index("jccard_bscan_check pre_write_bitstream") < text.index("write_bitstream -force")


def test_readme_no_longer_claims_no_debug_hub():
    with open(os.path.join(HERE, "README.md")) as f:
        readme = f.read()
    assert "no debug hub on either chain" not in readme
    assert "chain 1" in readme


# ---- build_card.tcl: WNS / WHS gate --------------------------------------------------

def test_wns_refusal_unless_allow_neg():
    text = _build_card_text()
    assert "allow_neg" in text
    assert re.search(r"wns\s*<\s*0", text)


def test_whs_never_waived():
    text = _build_card_text()
    assert re.search(r"whs\s*<\s*0", text)
    assert "never waived by allow_neg" in text


# ---- build_card.tcl: documented concerns this task cannot close --------------------

def test_cattrip_treated_as_asynchronous():
    text = _build_card_text()
    assert "set_false_path" in text
    assert "halt_or" in text


# ---- 2026-10-07: --clk-mhz (the 27B composition routes at 134.6 MHz, jcooc27_2) ----

def test_dry_run_default_clock_reaches_tclargs_as_200(tmp_path):
    r = _dry_run(str(tmp_path / "root"))
    assert re.search(r"-tclargs\b.*\s-clk_mhz 200\b", r.stdout), r.stdout


def test_dry_run_clk_mhz_option_sets_every_consumer(tmp_path):
    r = _dry_run(str(tmp_path / "root"), flags=["--clk-mhz", "125"])
    assert r.returncode == 0, r.stdout + r.stderr
    assert "clk_core_mhz=125" in r.stdout
    assert "JC_CLK_CORE_MHZ=125" in r.stdout
    assert "JC_CLK_CORE_MHZ=200" not in r.stdout
    assert re.search(r"-tclargs\b.*\s-clk_mhz 125\b", r.stdout), r.stdout


def test_clk_mhz_outside_range_or_non_integer_is_refused(tmp_path):
    for bad in ("49", "251", "12.5", "abc", ""):
        r = _dry_run(str(tmp_path / ("root_" + (bad or "empty"))), flags=["--clk-mhz", bad])
        assert r.returncode != 0, bad
        assert not os.path.exists(str(tmp_path / ("root_" + (bad or "empty"))))


def test_build_card_takes_the_clock_from_tclargs_not_a_constant():
    t = _build_card_text()
    assert re.search(r"lsearch -exact \$argv -clk_mhz", t)
    assert 'puts "JCCARD_CLK_CORE_MHZ $clk_mhz"' in t
    assert 'puts "JCCARD_CLK_CORE_MHZ 200"' not in t
    assert "abs($aclk_p - 5.0)" not in t
    assert re.search(r"1000\.0\s*/\s*\$clk_mhz", t)


def test_netlist_cell_check_is_anchored_on_the_bd_ip_ref_name():
    # jccard1 (2026-10-07) failed "cell eng not found (2)": fk33_engine.vhd has its own
    # inner instance named `eng` (matvec_int4_desc_axi), so NAME =~ "*/eng" alone matches
    # the BD cell AND A's matvec. The BD's module-reference cells are IPs named
    # jcc_<cell>_0; anchor on that REF_NAME.
    t = _build_card_text()
    line = [l for l in t.splitlines() if "set c [get_cells" in l and "EXPECT" not in l and "$cname" in l]
    assert len(line) == 1, line
    assert 'REF_NAME == jcc_${cname}_0' in line[0], line[0]


def test_netlist_const_check_consults_the_exact_allowlist():
    t = _build_card_text()
    assert "source $repo/hw/jc/card/jccard_const_allow.tcl" in t
    assert re.search(r"if \{\(\$t eq \"GROUND\" \|\| \$t eq \"POWER\"\) && !\[jcc_const_allowed \$pin \$t\]\}", t), \
        "a constant input must be refused unless jcc_const_allowed accepts that exact pin and polarity"
    assert "JCCARD_NETLIST_INPUTS checked=$total_nin allowed_const=$total_allowed constant_or_open=[llength $total_bad]" in t


def test_ip_synthesis_runs_at_most_two_jobs():
    # jccard3 (2026-10-07): -jobs 4 overlapped the heavy IP syntheses and drove the box to
    # 0.44 GB SwapFree before the system guard stopped it; jccard1/2 peaked at ~19 GB unit swap.
    t = _build_card_text()
    assert re.findall(r"launch_runs synth_1 -jobs (\d+)", t) == ["2"]


def test_every_synth_run_gets_the_helper_cap_and_it_is_verified():
    # jccard4 (2026-10-07): each IP synthesis forked up to 8 helper vivados ("Multithreading
    # enabled for synth_design using a maximum of 8 processes"); set_param in this process
    # does not reach launch_runs' children. Cap them through STEPS.SYNTH_DESIGN.TCL.PRE and
    # refuse if any run's log does not show the cap.
    t = _build_card_text()
    hook = os.path.join(HERE, "synth_threads_pre.tcl")
    assert os.path.exists(hook)
    with open(hook) as f:
        h = f.read()
    assert "set_param synth.maxThreads 2" in h and "set_param general.maxThreads 2" in h
    i_gen, i_hook, i_launch = (t.index("generate_target all [get_files jcc.bd]"),
                               t.index("STEPS.SYNTH_DESIGN.TCL.PRE"),
                               t.index("launch_runs synth_1"))
    assert i_gen < i_hook < i_launch
    assert "create_ip_run [get_files jcc.bd]" in t
    assert "maximum of 2 processes" in t[i_launch:]
    assert "JCCARD_SYNTH_HOOK" in t


def test_lever_trace_is_gathered_from_every_synthesis_runs_vds():
    # jccard5 (2026-10-07): with module-reference cells synthesized out of context, the
    # card's bind lines are in jcc_card_0_synth_1/jcc_card_0.vds, not synth_1/<top>.vds.
    t = _build_card_text()
    i = t.index("source $here/jccard_levers.tcl")
    seg = t[i:i + 1500]
    assert "get_runs -filter {IS_SYNTHESIS}" in seg
    assert "*.vds" in seg
    assert "jcc_fail \"levers: no synthesis .vds" in seg


# ---- 2026-10-09: --impl congestion (jccard7 failed 125 MHz on routing congestion) ----

def test_dry_run_default_impl_reaches_tclargs():
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        r = _dry_run(os.path.join(d, "root"))
        assert re.search(r"-tclargs\b.*\s-impl default\b", r.stdout), r.stdout


def test_dry_run_impl_congestion_reaches_tclargs(tmp_path):
    r = _dry_run(str(tmp_path / "root"), flags=["--impl", "congestion"])
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-tclargs\b.*\s-impl congestion\b", r.stdout), r.stdout


def test_unknown_impl_is_refused(tmp_path):
    r = _dry_run(str(tmp_path / "root"), flags=["--impl", "fast"])
    assert r.returncode != 0
    assert not os.path.exists(str(tmp_path / "root"))


def test_build_card_congestion_strategy_directives():
    t = _build_card_text()
    assert re.search(r"lsearch -exact \$argv -impl", t)
    assert 'puts "JCCARD_IMPL $impl"' in t
    for line in ("opt_design -directive ExploreWithRemap",
                 "place_design -directive AltSpreadLogic_high",
                 "phys_opt_design -directive AggressiveExplore",
                 "route_design -directive AggressiveExplore"):
        assert line in t, line
    # a450 Task 9b: explore always runs the post-route phys_opt; congestion only when negative
    assert re.search(r"if \{\$impl eq \"explore\" \|\| \(\$impl eq \"congestion\" && \$post_wns < 0\)\} \{"
                     r"\s*phys_opt_design -directive AggressiveExplore", t)


def test_build_card_lists_the_tiled_a_sources_and_its_cdc():
    """a450 plan Task 8: every file of the tiled A closure is in ENG_SRCS (else the
    A_TILED=1 elaboration finds no mv4i_tiled), and the split-on CDC is sourced."""
    with open(os.path.join(HERE, "build_card.tcl")) as f:
        t = f.read()
    m = re.search(r"^set ENG_SRCS \{(.*?)^\}", t, re.M | re.S)
    srcs = m.group(1).split()
    want = ["rtl/mv_rdfsm.vhd", "rtl/mv_rdport.vhd",
            "rtl/mv_lfifo.vhd", "rtl/mv_tile.vhd", "rtl/mv_xbcast.vhd",
            "rtl/act_mem_dp.vhd", "rtl/mv_dist.vhd", "rtl/mv_rlink.vhd",
            "rtl/mv_rchain.vhd", "rtl/mv_rcross.vhd", "rtl/mv_tsync.vhd",
            "rtl/mv_afast.vhd", "rtl/mv_back.vhd", "rtl/mv4i_tcore.vhd",
            "rtl/mv4i_tiled.vhd"]
    for f in want:
        assert f in srcs, f
    assert srcs.index("rtl/mv4i_tiled.vhd") < srcs.index("rtl/matvec_int4_desc_axi.vhd")
    assert "async_fifo.vhd" in t
    assert re.search(r"^\s*source .*a450_cdc\.tcl", t, re.M)
    assert "JCCARD_A450_SPLIT" in t


def test_dry_run_echoes_the_a450_generator_inputs(tmp_path):
    r = subprocess.run(["bash", RUN_CARD, "--dry-run", "--allow-scratch-root", str(tmp_path / "r")],
                       cwd=REPO, capture_output=True, text=True,
                       env=dict(os.environ, JC_A_TILED="1", JC_A_CLK_SPLIT="1"))
    assert re.search(r"^JCCARD_A_ENV JC_A_TILED=1 JC_A_CLK_SPLIT=1$", r.stdout, re.M), r.stdout
    t = _run_card_text()
    assert "jc_a_tiled=" in t and "jc_a_clk_split=" in t


# ---- every tiled-A file a Vivado script reads is VHDL 2008 (Task 8 review I1) ---------
# rtl/mv_tile.vhd and rtl/mv_dist.vhd read their own `out` ports (legal in 2008, an error
# in 93: GHDL --std=93c "port ... cannot be read"), and Vivado reads an added .vhd as 93
# unless told otherwise.  A script that lists a tiled file must set VHDL 2008 on the list
# that holds it AND read it back.
_TILED = ["rtl/mv_rdfsm.vhd", "rtl/mv_rdport.vhd", "rtl/mv_lfifo.vhd", "rtl/mv_tile.vhd",
          "rtl/mv_xbcast.vhd", "rtl/act_mem_dp.vhd", "rtl/mv_dist.vhd", "rtl/mv_rlink.vhd",
          "rtl/mv_rchain.vhd", "rtl/mv_rcross.vhd", "rtl/mv_tsync.vhd", "rtl/mv_afast.vhd",
          "rtl/mv_back.vhd", "rtl/mv4i_tcore.vhd", "rtl/mv4i_tiled.vhd"]


def _tcl_lists(t):
    return {m.group(1): m.group(2).split()
            for m in re.finditer(r"^set (\w+) \{(.*?)\}", t, re.M | re.S)}


def _card_tiled_2008_problems(t):
    """build_card.tcl: each tiled file is in a list concatenated into VHDL2008, which is
    set and read back."""
    bad = []
    lists = _tcl_lists(t)
    m = re.search(r"^set VHDL2008 \[concat ([^\]]*)\]", t, re.M)
    in2008 = set()
    for name in (m.group(1).split() if m else []):
        in2008 |= set(lists.get(name.lstrip("$"), []))
    for f in _TILED:
        if f not in in2008:
            bad.append("%s is not in a VHDL2008 list" % f)
    if not re.search(r"foreach f \$VHDL2008 \{\s*set_property FILE_TYPE \{VHDL 2008\}", t):
        bad.append("no set_property FILE_TYPE {VHDL 2008} over $VHDL2008")
    if not re.search(r"if \{\$t ne \"VHDL 2008\"\} \{ jcc_fail", t):
        bad.append("no FILE_TYPE readback over $VHDL2008")
    return bad


def test_build_card_reads_every_tiled_file_as_vhdl2008():
    with open(os.path.join(HERE, "build_card.tcl")) as f:
        t = f.read()
    assert _card_tiled_2008_problems(t) == []
    # teeth: the same script with ENG_SRCS dropped from the 2008 list must be refused
    mut = re.sub(r"(^set VHDL2008 \[concat [^\]]*)\$ENG_SRCS ", r"\1", t, flags=re.M)
    assert mut != t
    assert any("mv_tile.vhd" in p for p in _card_tiled_2008_problems(mut))


def test_a450_build_reads_every_tiled_file_as_vhdl2008():
    p = os.path.join(REPO, "hw", "jc", "a450", "build_a450.tcl")
    t = open(p).read()
    lists = _tcl_lists(t)
    assert set(_TILED) <= set(lists["RTL08"])
    assert re.search(r"foreach f \$RTL08 \{\n(?:  [^\n]*\n)*?  set_property file_type \{VHDL 2008\}", t)


# ---- a450 Task 9b: split builds use the gate's explore directives ----------------------
def _dry_env(root, env, flags=()):
    e = dict(os.environ)
    for k in ("JC_A_TILED", "JC_A_CLK_SPLIT", "JC_A_LEVERS", "JC_B_LEVERS"):
        e.pop(k, None)
    e.update(env)
    args = ["bash", RUN_CARD, "--dry-run", "--allow-scratch-root", *flags, root]
    return subprocess.run(args, cwd=REPO, capture_output=True, text=True, env=e)


_EXPLORE = ("opt=ExploreWithRemap place=ExtraTimingOpt phys_opt=AggressiveExplore "
            "route=AggressiveExplore post_route_phys_opt=AggressiveExplore")


def test_split_dry_run_prints_explore_directives_and_the_a450_plan(tmp_path):
    r = _dry_env(str(tmp_path / "root"), {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_IMPL_DIRECTIVES impl=explore %s$" % _EXPLORE, r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_A450_PLAN floorplan=a450_pblocks\(24 tiles\)\+a450_ip_pblocks\(10 IP cells\) "
                     r"verify=post_place\(refuse\) cdc=a450_cdc_rules\+jccard_a450_rules\(CDC-10 refused\) "
                     r"uctr=job_cycles_only_on_clk_core dfetch=clk_core\+d_cdc "
                     r"start_readback=a450_start_readback\(refuse\)$", r.stdout, re.M), r.stdout
    assert re.search(r"-impl explore -nonce ", r.stdout)
    t = _run_card_text()
    assert 'echo "impl_directives=$IMPL_DIRECTIVES"' in t and 'echo "impl=$IMPL"' in t


# ---- plan 2026-11-17 Task 1: the aclk_a over-constraint on the card --------------------
def test_overconstrain_reaches_tclargs_and_defaults_to_none(tmp_path):
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    r = _dry_env(str(tmp_path / "a"), split, flags=("--overconstrain-ns", "2.15"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-impl explore -nonce \S+ -overconstrain 2\.15\b", r.stdout), r.stdout
    assert re.search(r"^JCCARD_OVERCONSTRAIN ns=2\.15$", r.stdout, re.M), r.stdout
    r = _dry_env(str(tmp_path / "b"), split)
    assert r.returncode == 0 and re.search(r"-nonce \S+ -overconstrain none\b", r.stdout), r.stdout
    assert 'echo "overconstrain_ns=$OC"' in _run_card_text()


def test_overconstrain_refuses_a_non_number_and_a_split_off_build(tmp_path):
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    r = _dry_env(str(tmp_path / "a"), split, flags=("--overconstrain-ns", "fast"))
    assert r.returncode != 0 and "JCCARD_FAIL --overconstrain-ns takes a period" in r.stdout
    r = _dry_env(str(tmp_path / "b"), {"JC_A_TILED": "1"}, flags=("--overconstrain-ns", "2.15"))
    assert r.returncode != 0 and "needs JC_A_CLK_SPLIT=1" in r.stdout


def test_overconstrain_refuses_non_positive_before_launching_vivado(tmp_path):
    # m4 (fix round 1): "0.0" matches the N.N format regex but is not a usable period --
    # refuse it at the shell layer (before any Vivado launch), same as build_card.tcl's
    # own $ocns <= 0 check does inside Vivado after launch.
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    r = _dry_env(str(tmp_path / "a"), split, flags=("--overconstrain-ns", "0.0"))
    assert r.returncode != 0, r.stdout + r.stderr
    assert "JCCARD_FAIL --overconstrain-ns must be a positive period" in r.stdout
    assert "-overconstrain 0.0" not in r.stdout  # no Vivado tclargs line was built
    assert 'awk -v v="$OC"' in _run_card_text()


def test_build_card_applies_the_overconstraint_like_the_gate_and_releases_it():
    t = _build_card_text()
    # parsed and validated
    assert re.search(r"lsearch -exact \$argv -overconstrain", t)
    assert 'puts "JCCARD_OVERCONSTRAIN_ARG $ocns"' in t
    # applied exactly as hw/jc/a450/build_a450.tcl applies it, on the clock a450_cdc returns
    assert "lassign [a450_cdc " in t and "::a450_ca" in t
    assert "set_clock_uncertainty -setup $::jcc_oc_extra -from $::a450_ca -to $::a450_ca" in t
    g = open(os.path.join(REPO, "hw", "jc", "a450", "build_a450.tcl")).read()
    assert "set_clock_uncertainty -setup $extra -from $ca -to $ca" in g
    # released BEFORE the routed checkpoint, the reports, JCCARD_WNS and the bitstream,
    # and the release is refused unless the slack moved by the amount removed
    rel = t.index("set_clock_uncertainty -setup 0 -from $oc_c -to $oc_c")
    assert rel < t.index("write_checkpoint -force $bd/jc_card_routed.dcp")
    assert rel < t.index('puts "JCCARD_WNS $wns"') < t.index("write_bitstream -force")
    assert rel > t.index("route_design -directive AggressiveExplore")
    assert "abs(($oc_w1 - $oc_w0) - $::jcc_oc_extra) > 0.002" in t
    # Task 1 fix round 1 (I1): JCCARD_POST_ROUTE_WNS and JCCARD_POST_ROUTE_PHYSOPT_WNS
    # are captured before the release above, so while an over-constraint is active they
    # are timed at the tightened period -- get an _OC-suffixed name in that case instead
    # of the ordinary one, so no tool reads either as a real-period result.
    assert re.search(
        r'if \{\[info exists ::jcc_oc_clk\]\} \{\n\s*puts "JCCARD_POST_ROUTE_WNS_OC \$post_wns"\n'
        r'\s*\} else \{\n\s*puts "JCCARD_POST_ROUTE_WNS \$post_wns"\n\s*\}', t)
    assert re.search(
        r'if \{\[info exists ::jcc_oc_clk\]\} \{\n\s*puts "JCCARD_POST_ROUTE_PHYSOPT_WNS_OC \$post_physopt_wns"\n'
        r'\s*\} else \{\n\s*puts "JCCARD_POST_ROUTE_PHYSOPT_WNS \$post_physopt_wns"\n\s*\}', t)
    assert t.index('puts "JCCARD_POST_ROUTE_WNS_OC $post_wns"') < rel
    assert t.index('puts "JCCARD_POST_ROUTE_PHYSOPT_WNS_OC $post_physopt_wns"') < rel
    # I2 (fix round 1, controller-rejected the "restore true default" fix): the release
    # comment states why -setup 0 is not a looser override than Vivado's own default.
    assert "is Vivado's own default user clock uncertainty, not a new, more lenient" in t
    # a split-off BD refuses the option rather than ignoring it
    assert re.search(r'puts "JCCARD_A450_SPLIT off"\s*\n\s*if \{\$ocns ne "none"\} \{ error', t)


# ---- plan 2026-11-17 Task 8: JC_A_LEVERS ---------------------------------------------
def test_levers_reach_gen_fk33_card_and_need_tiled(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_A_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "a"), lv)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_A_LEVERS JC_A_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_MODEL=QWEN38_27B FK33_A_LEVERS=1 python3 hw/fk33/gen_fk33_card\.py",
                     r.stdout), r.stdout
    r = _dry_env(str(tmp_path / "b"), {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"})
    assert r.returncode == 0 and "FK33_A_LEVERS=1" not in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "c"), {"JC_A_LEVERS": "1"})
    assert r.returncode != 0 and "JC_A_LEVERS=1 needs JC_A_TILED=1" in r.stdout, r.stdout
    assert 'echo "jc_a_levers=${JC_A_LEVERS:-(unset)}"' in _run_card_text()


def test_both_generator_commands_unset_the_callers_fk33_a_levers(tmp_path):
    """review M3: both GEN_FK33_CARD_CMD and GEN_JC_CARD_CMD must carry `-u FK33_A_LEVERS`
    unconditionally (levers off here), or a stray FK33_A_LEVERS in the caller's own
    environment leaks into the generator instead of being pinned by this script."""
    r = _dry_env(str(tmp_path / "d"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_A_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout
    assert re.search(r"-u FK33_A_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout), r.stdout


def test_bad_levers_value_refused_before_any_generator_command_is_built(tmp_path):
    """review M3: JC_A_LEVERS=2 must be refused by the early 0|1 case check, before the
    script ever reaches GEN_FK33_CARD_CMD / GEN_JC_CARD_CMD, not caught later (or not at
    all) by gen_jc_card.py's own _flag check."""
    r = _dry_env(str(tmp_path / "e"), {"JC_A_LEVERS": "2"})
    assert r.returncode != 0, r.stdout + r.stderr
    assert "JC_A_LEVERS=2 is 0 or 1" in (r.stdout + r.stderr), r.stdout + r.stderr
    assert "gen_fk33_card.py" not in r.stdout, r.stdout
    assert "gen_jc_card.py" not in r.stdout, r.stdout


def test_card_sources_carry_a_io_in_both_lists():
    """rtl/a_io.vhd is instantiated by fk33_llama_top (Task 4): the JC build's CARD_2008
    list and gen_pcieep's CARD_SRCS must both carry it (they are kept in step by hand)."""
    assert re.search(r"rtl/a_job_counter\.vhd rtl/a_io\.vhd", _build_card_text())
    g = open(os.path.join(REPO, "hw", "fk33", "gen_pcieep.py")).read()
    assert '"a_io.vhd",' in g


def test_split_refuses_any_other_impl_and_split_off_keeps_default(tmp_path):
    root = str(tmp_path / "root")
    for impl in ("congestion", "default"):
        r = _dry_env(root, {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}, flags=("--impl", impl))
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL --impl '%s' with JC_A_CLK_SPLIT=1" % impl,
                                               r.stdout, re.M), (impl, r.stdout)
    r = _dry_env(root, {"JC_A_TILED": "1"})
    assert r.returncode == 0 and "-impl default -nonce" in r.stdout
    assert "JCCARD_A450_PLAN" not in r.stdout
    r = _dry_env(root, {}, flags=("--impl", "congestion"))
    assert r.returncode == 0 and "-impl congestion -nonce" in r.stdout
    b = _build_card_text()
    assert 'if {$impl ni {default congestion explore}}' in b
    assert "puts \"JCCARD_DIRECTIVES %s\"" % _EXPLORE in b


# ---- plan 2026-11-23-b-lanes-nwide Task 1: the successor levers patch -------------------
def test_levers_patch_turns_every_lever_off_on_head(tmp_path):
    """hw/jc/card/levers_off.patch applies to HEAD's four files and leaves FAST_POP,
    SWEEP_PIPE, SCORE_EARLY and B_NWIDE false, PIPE/WIDE/MAXOUT 8 untouched, and the
    gdn_state_store instance reading B_NWIDE (so the default is what a card binds)."""
    files = ["hw/fk33/gen_fk33_engine.py", "hw/fk33/rtl/fk33_engine.vhd",
             "rtl/fk33_llama_top.vhd", "rtl/llama_top.vhd"]
    for f in files:
        (tmp_path / os.path.dirname(f)).mkdir(parents=True, exist_ok=True)
        with open(os.path.join(REPO, f)) as src:
            (tmp_path / f).write_text(src.read())
    r = subprocess.run(["git", "apply", PATCH], cwd=str(tmp_path), capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    eng = (tmp_path / "hw/fk33/rtl/fk33_engine.vhd").read_text()
    assert re.search(r"^\s*FAST_POP : boolean := false\s*$", eng, re.M)
    assert "FAST_POP_DEFAULT = False" in (tmp_path / "hw/fk33/gen_fk33_engine.py").read_text()
    for top in ("rtl/fk33_llama_top.vhd", "rtl/llama_top.vhd"):
        t = (tmp_path / top).read_text()
        assert re.search(r"^\s*B_NWIDE\s*:\s*boolean\s*:=\s*false;", t, re.M), top
        # 2026-12-08 (c-levers): the u_attn map reads C_SWEEP_PIPE / C_SCORE_EARLY /
        # C_SCORE_HDR_TREE, and the patch turns the two boolean defaults false
        assert re.search(r"^\s*C_SWEEP_PIPE\s*:\s*boolean\s*:=\s*false;", t, re.M), top
        assert re.search(r"^\s*C_SCORE_EARLY\s*:\s*boolean\s*:=\s*false;", t, re.M), top
        assert re.search(r"^\s*C_SCORE_HDR_TREE\s*:\s*natural\s*:=\s*0;", t, re.M), top
        assert t.count("SWEEP_PIPE => C_SWEEP_PIPE, SCORE_EARLY => C_SCORE_EARLY,") == 1, top
        assert t.count("SCORE_HDR_TREE => C_SCORE_HDR_TREE)") == 1, top
        code = "\n".join(l.split("--")[0] for l in t.splitlines())
        assert "SWEEP_PIPE => true" not in code and "SCORE_EARLY => true" not in code, top
        assert t.count("NWIDE        => B_NWIDE,") == 1, top
        for keep in ("MAXOUT       => 8,", "PIPE         => true,", "WIDE         => true)"):
            assert keep in t, (top, keep)


# ---- plan 2026-11-23-b-lanes-nwide Task 5: JC_B_LEVERS ------------------------------------
def test_b_levers_reach_gen_fk33_card_and_need_tiled(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "a"), lv)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_B_LEVERS JC_B_LEVERS=1$", r.stdout, re.M), r.stdout
    # Task 21 (spec rev 4 section 2.8): NB_ENG defaults to 1 under the levers
    assert re.search(r"FK33_MODEL=QWEN38_27B FK33_B_LEVERS=1 FK33_B_NB_ENG=1 python3 hw/fk33/gen_fk33_card\.py",
                     r.stdout), r.stdout
    assert re.search(r"^JCCARD_B_NB_ENG 1$", r.stdout, re.M), r.stdout
    r = _dry_env(str(tmp_path / "b"), {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"})
    assert r.returncode == 0 and "FK33_B_LEVERS=1" not in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "c"), {"JC_B_LEVERS": "1"})
    assert r.returncode != 0 and "JC_B_LEVERS=1 needs JC_A_TILED=1" in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "d"), {"JC_A_TILED": "1", "JC_B_LEVERS": "2"})
    assert r.returncode != 0 and "JC_B_LEVERS=2 is 0 or 1" in r.stdout, r.stdout
    assert "gen_fk33_card.py" not in r.stdout, r.stdout
    # Task 16 (R31): the split is required, checked after the two above
    r = _dry_env(str(tmp_path / "g"), {"JC_A_TILED": "1", "JC_B_LEVERS": "1"})
    assert r.returncode != 0 and "JC_B_LEVERS=1 needs JC_A_CLK_SPLIT=1" in r.stdout, r.stdout
    assert "gen_fk33_card.py" not in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "h"), dict(lv, JC_B_NB_ENG="1"))
    assert r.returncode == 0 and re.search(r"FK33_B_NB_ENG=1 python3 hw/fk33/gen_fk33_card\.py",
                                           r.stdout), r.stdout
    assert re.search(r"^JCCARD_B_NB_ENG 1$", r.stdout, re.M), r.stdout
    r = _dry_env(str(tmp_path / "i"), dict(lv, JC_B_NB_ENG="2"))
    assert r.returncode != 0 and "JC_B_NB_ENG=2 is not 1" in r.stdout, r.stdout
    # Task 21: an explicit 3 is refused by name, before any generator command
    r = _dry_env(str(tmp_path / "k"), dict(lv, JC_B_NB_ENG="3"))
    assert r.returncode != 0 and re.search(
        r"^JCCARD_FAIL JC_B_NB_ENG=3 is retired on the levers card \(spec rev 4 section 2\.8\)", r.stdout, re.M), r.stdout
    assert "gen_fk33_card.py" not in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "j"), {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_NB_ENG": "3"})
    assert r.returncode != 0 and "JC_B_NB_ENG=3 needs JC_B_LEVERS=1" in r.stdout, r.stdout
    assert 'echo "jc_b_levers=${JC_B_LEVERS:-(unset)}"' in _run_card_text()
    assert 'echo "jc_b_nb_eng=' in _run_card_text()


def test_both_generator_commands_unset_the_callers_fk33_b_levers(tmp_path):
    r = _dry_env(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_B_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout
    assert re.search(r"-u FK33_B_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout), r.stdout
    assert re.search(r"-u FK33_B_NB_ENG\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout
    assert re.search(r"-u FK33_B_NB_ENG\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout), r.stdout


def test_a_and_b_levers_together_reach_gen_fk33_card(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_A_LEVERS": "1", "JC_B_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "f"), lv)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"FK33_A_LEVERS=1 FK33_B_LEVERS=1 FK33_B_NB_ENG=1 python3 hw/fk33/gen_fk33_card\.py",
                     r.stdout), r.stdout


# ---- plan 2026-11-23-b-lanes-nwide Task 6: B's placement and the B lever read-back --------
def test_b_place_reaches_tclargs_defaults_to_slr1_and_needs_the_split(tmp_path):
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    r = _dry_env(str(tmp_path / "a"), split, flags=("--b-place", "slr0"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-overconstrain \S+ -bplace slr0\b", r.stdout), r.stdout
    assert re.search(r"^JCCARD_B_PLACE b_place=slr0$", r.stdout, re.M), r.stdout
    r = _dry_env(str(tmp_path / "b"), split)
    assert r.returncode == 0 and re.search(r"-bplace slr1\b", r.stdout), r.stdout
    r = _dry_env(str(tmp_path / "c"), split, flags=("--b-place", "x7"))
    assert r.returncode != 0 and "--b-place takes slr1 or slr0" in r.stdout, r.stdout
    r = _dry_env(str(tmp_path / "d"), {"JC_A_TILED": "1"}, flags=("--b-place", "slr0"))
    assert r.returncode != 0 and "--b-place slr0 needs JC_A_CLK_SPLIT=1" in r.stdout, r.stdout
    assert 'echo "b_place=$BPLACE"' in _run_card_text()


def test_build_card_reads_b_levers_from_the_bd_stamp_and_checks_both_generics():
    t = _build_card_text()
    assert re.search(r"regexp -line \{\^#\\s\+env\\s\+JC_B_LEVERS", t)
    assert "set rl_want [expr {$::jcc_b_levers ? 16 : 4}]" in t
    assert 'set nw_want [expr {$::jcc_b_levers ? "on" : "off"}]' in t
    assert "jccard_param_check RECUR_LANES $rl_want $logtxt" in t
    i = t.index("jccard_param_check RECUR_LANES")
    assert i < t.index('puts "JCCARD_LEVERS_OK NWIDE=$nw_want RECUR_LANES=$rl_want')


def test_build_card_b_pblock_after_the_card_pblock_and_checked_before_route():
    t = _build_card_text()
    assert "source $here/jccard_bplace.tcl" in t
    card = t.index('puts "JCCARD_CARD_PBLOCK pb_card_slr1')
    bp = t.index('if {$bplace eq "slr0"} { jcc_b_pblock }')
    assert card < bp < t.index('puts "JCCARD_A450_SPLIT off"')
    assert re.search(r'puts "JCCARD_A450_SPLIT off"\s*\n(?:[^\n]*\n){1}\s*if \{\$bplace ne "slr1"\} \{ error', t)
    ex = t.index("place_design -directive ExtraTimingOpt")
    assert ex < t.index("jcc_b_placed", ex) < t.index("route_design -directive AggressiveExplore", ex)
    assert t.index("jcc_a450_placed", ex) < t.index("jcc_b_placed", ex)


# ---- Task 20d: the card's clocks, stated and recorded (spec rev 4 section 2.8) ----------
def test_20d_dry_run_states_400_200_on_the_levers_card_and_450_otherwise(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1", "JC_B_NB_ENG": "1"}
    r = _dry_env(str(tmp_path / "a"), lv)
    assert re.search(r"^JCCARD_CLOCKS aclk_a_mhz=400 bclk_mhz=200$", r.stdout, re.M), r.stdout + r.stderr
    r = _dry_env(str(tmp_path / "b"), {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"})
    assert re.search(r"^JCCARD_CLOCKS aclk_a_mhz=450 bclk_mhz=none$", r.stdout, re.M), r.stdout + r.stderr
    r = _dry_env(str(tmp_path / "c"), {})
    assert "JCCARD_CLOCKS" not in r.stdout


# ---- Task 21: the levers card's defaults (spec rev 4 section 2.8) --------------------------
def test_21_levers_default_b_place_slr0_and_refuse_slr1(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "a"), lv)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_B_PLACE b_place=slr0$", r.stdout, re.M), r.stdout
    assert re.search(r"-bplace slr0\b", r.stdout), r.stdout
    r = _dry_env(str(tmp_path / "b"), lv, flags=("--b-place", "slr0"))
    assert r.returncode == 0 and re.search(r"-bplace slr0\b", r.stdout), r.stdout
    r = _dry_env(str(tmp_path / "c"), lv, flags=("--b-place", "slr1"))
    assert r.returncode != 0 and re.search(
        r"^JCCARD_FAIL --b-place slr1 with JC_B_LEVERS=1: the levers card places B in SLR0", r.stdout, re.M), r.stdout
    assert "gen_fk33_card.py" not in r.stdout, r.stdout
    # levers off: unchanged, slr1 by default and slr1 accepted
    split = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}
    r = _dry_env(str(tmp_path / "d"), split, flags=("--b-place", "slr1"))
    assert r.returncode == 0 and re.search(r"-bplace slr1\b", r.stdout), r.stdout
    # the levers without the split still refuse by their own names, not on --b-place
    r = _dry_env(str(tmp_path / "e"), {"JC_A_TILED": "1", "JC_B_LEVERS": "1"})
    assert r.returncode != 0 and "JC_B_LEVERS=1 needs JC_A_CLK_SPLIT=1" in r.stdout, r.stdout


def test_21_levers_dry_run_states_the_b_plan(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "a"), lv)
    assert re.search(r"^JCCARD_A450_PLAN .*a450_ip_chains_bsplit, 12 IP cells.*b225_cdc_rules", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_B_PLAN generics=NWIDE:on,RECUR_LANES:16,NB_ENG:1,CLK_SPLIT:on "
                     r"clocks=aclk_a:2\.500ns,bclk:5\.000ns\(refuse\) .*JCCARD_B_CDC_UNEXPECTED.*"
                     r"wns=JCCARD_WNS_CLK\(clk_core,aclk_a,bclk;refuse<0\) b_place=slr0$", r.stdout, re.M), r.stdout
    r = _dry_env(str(tmp_path / "b"), {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"})
    assert re.search(r"^JCCARD_A450_PLAN .*a450_ip_pblocks\(10 IP cells\)", r.stdout, re.M), r.stdout
    assert "JCCARD_B_PLAN" not in r.stdout


def test_21_build_card_checks_nb_eng_and_clk_split_by_inner_name():
    t = _build_card_text()
    assert re.search(r"regexp -line \{\^#\\s\+env\\s\+JC_B_NB_ENG", t)
    assert "jccard_b_nb_eng_want $::jcc_b_levers $_bnb" in t
    assert "jccard_b_lever_checks $::jcc_b_levers $nb_want $logtxt" in t
    i = t.index("jccard_b_lever_checks $::jcc_b_levers")
    assert i < t.index('puts "JCCARD_LEVERS_OK NWIDE=$nw_want RECUR_LANES=$rl_want SWEEP_PIPE=$sp_want '
                       'SCORE_EARLY=off SCORE_HDR_TREE=$ht_want NB_ENG=$nb_want CLK_SPLIT=$cs_want"')


def test_21_build_card_clock_periods_b_bounds_ip12_and_wns_per_clock():
    t = _build_card_text()
    # clock periods read back after synthesis (M10): aclk_a 400 under the levers, bclk 5.000
    assert "set ::jcc_aclk_a_mhz [expr {$::jcc_b_levers ? 400 : 450}]" in t
    assert "if {abs($pa_got - 1000.0 / $::jcc_aclk_a_mhz) > 0.001} {" in t
    assert "if {abs($pb_got - 5.000) > 0.001} { error" in t
    # the gate's procs, sourced, not copied
    assert "source $repo/hw/jc/b225/b225_cdc.tcl" in t
    assert "set ::jcc_cb [b225_cdc $::jcc_bs $::a450_cc $::a450_ca]" in t
    assert "b225_cdc_readback $::jcc_bs $::a450_cc $::jcc_cb $::a450_ca {{done_tsd bst_done_i}}" in t
    assert "proc b225_cdc" not in t and "proc a450_ip_chains_bsplit" not in t
    # the 12 IP cells under the levers, 10 otherwise, before and after placement
    assert "set nip [a450_ip_pblocks [a450_ip_chains_bsplit [a450_re_quote $::a450_bd]]]" in t
    assert "$nip != $::jcc_nip_want" in t and "$ni != $::jcc_nip_want" in t
    assert re.search(r"if \{\$::jcc_b_levers\} \{\n\s*set ::jcc_nip_want 12\n\s*set nip \[a450_ip_pblocks "
                     r"\[a450_ip_chains_bsplit \[a450_re_quote \$::a450_bd\]\]\]\n\s*\} else \{\n"
                     r"\s*set ::jcc_nip_want 10\n\s*set nip \[a450_ip_pblocks \[a450_ip_chains ", t)
    assert "!= 10" not in t
    # the B report_cdc scan, refused when non-zero, and the vacuous-pass refusal
    assert 'puts "JCCARD_B_CDC_UNEXPECTED [llength $b_unexp]"' in t
    assert re.search(r'if \{\[llength \$b_unexp\] > 0\} \{ jcc_fail', t)
    assert re.search(r'if \{\[llength \$b_miss\] > 0\} \{ jcc_fail', t)
    # per-clock WNS after the over-constraint release, refused when negative unless allow_neg
    rel = t.index("set_clock_uncertainty -setup 0 -from $oc_c -to $oc_c")
    w = t.index('puts "JCCARD_WNS_CLK $tag')
    assert rel < w < t.index("write_bitstream -force")
    assert "-group [get_property NAME $ck]" in t
    # the same clocks' path groups checked to exist before placement (in the constraints block)
    g = t.index("if {[llength [get_path_groups -quiet [get_property NAME $ck]]] != 1} {")
    assert g < t.index('jcc_fail "constraints: $err"') < t.index("place_design -directive ExtraTimingOpt")
    assert "foreach {tag ck} $::jcc_wclk {" in t[w - 400:w]
    assert "if {[info exists ::jcc_cb]} { lappend ::jcc_wclk bclk $::jcc_cb }" in t
    assert re.search(r'if \{\[llength \$wclk_neg\] > 0\} \{\n\s*if \{!\$allow_neg\} \{ jcc_fail', t)


# ---- Task 24b: the levers card's ip-hard, stated by the dry run ----------------------------
def test_24b_dry_run_states_ip_hard_for_the_levers_card_only(tmp_path):
    lv = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1"}
    r = _dry_env(str(tmp_path / "a"), lv)
    assert r.returncode == 0 and re.search(r"^JCCARD_IP_HARD_PLAN ip_hard=x6,x7 ", r.stdout, re.M), r.stdout
    for env in ({"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1"}, {}):
        r = _dry_env(str(tmp_path / ("b%d" % len(env))), env)
        assert r.returncode == 0 and "IP_HARD" not in r.stdout, r.stdout


# ---- Task 24c: --resume-routed ---------------------------------------------------------
def _resume_root(tmp_path, dcp=True, stamp=True, prov=True):
    root = tmp_path / "root"
    (root / "proj").mkdir(parents=True)
    (root / "src" / "hw" / "jc" / "card").mkdir(parents=True)
    if dcp:
        (root / "proj" / "jc_card_routed.dcp").write_text("routed")
    if stamp:
        (root / "src" / "hw" / "jc" / "card" / "jc_card_bd.tcl").write_text("#     env  JC_B_LEVERS     = 1\n")
    if prov:
        (root / "PROVENANCE.txt").write_text(
            "head=x\nclk_core_mhz=125\njc_b_levers=1\njc_b_nb_eng=1\nimpl=explore\n"
            "impl_directives=opt=ExploreWithRemap place=ExtraTimingOpt\noverconstrain_ns=2.15\nb_place=slr0\n"
            + ("jc_card_bd.tcl_sha256=%s\n" % hashlib.sha256(b"#     env  JC_B_LEVERS     = 1\n").hexdigest() if stamp else ""))
    return root


def _ls(root):
    return sorted(str(p.relative_to(root)) for p in root.rglob("*"))


def test_24c_resume_dry_run_states_the_plan_and_touches_nothing(tmp_path):
    root = _resume_root(tmp_path)
    before = _ls(root)
    r = _dry_env(str(root), {}, flags=("--resume-routed",))
    assert r.returncode == 0, r.stdout + r.stderr
    sha = hashlib.sha256(b"routed").hexdigest()
    assert re.search(r"^JCCARD_RESUMED_FROM %s/proj/jc_card_routed\.dcp %s$" % (re.escape(str(root)), sha), r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_RESUME_PLAN dcp=\S+ stamp=\S+jc_card_bd\.tcl jc_b_levers=1 clk_core_mhz=125 "
                     r"src=\S+/resume_src_jccard_resume_\d+_\d+ \(git archive HEAD\) log=\S+/resume_jccard_resume_\d+_\d+\.log ",
                     r.stdout, re.M), r.stdout
    m = re.search(r"-tclargs (.*)$", r.stdout, re.M)
    assert m and re.search(r"-clk_mhz 125 .*-nonce jccard_resume_\d+_\d+ .*-resume_routed %s/proj/jc_card_routed\.dcp "
                           r"-bdstamp %s/src/hw/jc/card/jc_card_bd\.tcl$" % (re.escape(str(root)), re.escape(str(root))), m.group(1)), r.stdout
    assert "levers_off.patch" not in r.stdout and "gen_fk33_card.py" not in r.stdout and "gen_jc_card.py" not in r.stdout
    assert re.search(r"-source \S+/resume_src_jccard_resume_\d+_\d+/hw/jc/card/build_card\.tcl", r.stdout), r.stdout
    assert "run_capped.sh jccard_resume_" in r.stdout and "24G 32212254720" in r.stdout
    assert _ls(root) == before


def test_24c_resume_refusals_and_the_build_root_rule_unchanged(tmp_path):
    for kw, msg in (("dcp", "no routed checkpoint"), ("stamp", "no generated BD stamp"), ("prov", "no " )):
        root = _resume_root(tmp_path / kw, **{kw: False})
        r = _dry_env(str(root), {}, flags=("--resume-routed",))
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL --resume-routed: %s" % msg, r.stdout, re.M), (kw, r.stdout)
    # without --resume-routed a non-empty root is still refused
    root = _resume_root(tmp_path / "plain")
    r = _dry_env(str(root), {})
    assert r.returncode != 0 and "already exists and is not empty" in r.stdout, r.stdout


# ---- Task 24c follow-up: the resume takes the build's options from its own record ---------
def test_24cf_resume_header_from_provenance_not_the_environment(tmp_path):
    root = _resume_root(tmp_path)
    r = _dry_env(str(root), {}, flags=("--resume-routed",))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_RESUME_BUILD head=x .*jc_b_levers=1 jc_b_nb_eng=1 b_place=slr0 impl=explore "
                     r"overconstrain_ns=2\.15 clk_core_mhz=125 .*\(PROVENANCE\.txt\)$", r.stdout, re.M), r.stdout
    for env_line in ("JCCARD_LINK_ENV", "JCCARD_A_ENV", "JCCARD_A_LEVERS", "JCCARD_B_LEVERS"):
        assert not re.search(r"^%s " % env_line, r.stdout, re.M), env_line
    assert re.search(r"^JCCARD_B_PLACE b_place=slr0$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_OVERCONSTRAIN ns=2\.15$", r.stdout, re.M), r.stdout
    assert re.search(r"-impl explore .*-overconstrain 2\.15 -bplace slr0 -resume_routed ", r.stdout), r.stdout
    assert re.search(r"^\+ append to \S+/PROVENANCE\.txt: resumed_from=\S+jc_card_routed\.dcp dcp_sha256=[0-9a-f]{64} nonce=jccard_resume_", r.stdout, re.M), r.stdout
    assert "PROVENANCE" in r.stdout and (root / "PROVENANCE.txt").read_text().count("resumed_from") == 0   # dry: nothing written


def test_24cf_resume_refuses_build_options_and_generator_env(tmp_path):
    root = _resume_root(tmp_path)
    for flags in (("--impl", "explore"), ("--clk-mhz", "125"), ("--overconstrain-ns", "2.15")):
        r = _dry_env(str(root), {}, flags=flags + ("--resume-routed",))
        assert r.returncode != 0 and "--resume-routed takes no --clk-mhz/--impl/--overconstrain-ns/--b-place" in r.stdout, (flags, r.stdout)
    for v in ("JC_B_NB_ENG", "JC_LINK_RATE", "JC_A_LEVERS"):
        r = _dry_env(str(root), {v: "1"}, flags=("--resume-routed",))
        assert r.returncode != 0 and "--resume-routed with %s set" % v in r.stdout, (v, r.stdout)
    # a stamp that is not the one the build recorded
    (root / "src" / "hw" / "jc" / "card" / "jc_card_bd.tcl").write_text("#     env  JC_B_LEVERS     = (unset)\n")
    r = _dry_env(str(root), {}, flags=("--resume-routed",))
    assert r.returncode != 0 and "is not PROVENANCE.txt's" in r.stdout, r.stdout


# ---- spec 2026-12-01-jc-swiglu-wide-design section 2 item 1: JC_SWG_LEVERS ---------------
_SWG_BLV = {"JC_A_TILED": "1", "JC_A_CLK_SPLIT": "1", "JC_B_LEVERS": "1"}


def _dry_swg(root, env):
    e = dict(env)
    e.setdefault("JC_SWG_LEVERS", "")
    return _dry_env(root, e)


def test_swg_levers_reach_gen_fk33_card_with_their_plan_line(tmp_path):
    r = _dry_swg(str(tmp_path / "a"), dict(_SWG_BLV, JC_SWG_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_SWG_LEVERS JC_SWG_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_SWG_PLAN generics=SWG_WIDE:1,SWG_LANES:8 check=every_occurrence\(refuse\) "
                     r"swiglu_mem=LANES:8,WIDE_IO:1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_MODEL=QWEN38_27B FK33_B_LEVERS=1 FK33_B_NB_ENG=1 FK33_SWG_LEVERS=1 "
                     r"python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout
    # the control: B's levers alone pass nothing for the SwiGLU and print no plan
    r = _dry_swg(str(tmp_path / "b"), _SWG_BLV)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_SWG_LEVERS JC_SWG_LEVERS=\(unset\)$", r.stdout, re.M), r.stdout
    assert "FK33_SWG_LEVERS=1" not in r.stdout and "JCCARD_SWG_PLAN" not in r.stdout, r.stdout
    assert re.search(r"FK33_B_NB_ENG=1 python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout


def test_swg_levers_refusals(tmp_path):
    for i, (env, msg) in enumerate((
            (dict(JC_A_TILED="1", JC_A_CLK_SPLIT="1", JC_SWG_LEVERS="1"),
             "JC_SWG_LEVERS=1 needs JC_B_LEVERS=1"),
            ({"JC_SWG_LEVERS": "1"}, "JC_SWG_LEVERS=1 needs JC_B_LEVERS=1"),
            (dict(_SWG_BLV, JC_SWG_LEVERS="2"), "JC_SWG_LEVERS=2 is 0 or 1"))):
        r = _dry_swg(str(tmp_path / ("r%d" % i)), env)
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL " + re.escape(msg), r.stdout, re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout


def test_swg_levers_unset_in_both_generator_commands_and_recorded(tmp_path):
    r = _dry_swg(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_SWG_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout
    assert re.search(r"-u FK33_SWG_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout), r.stdout
    t = _run_card_text()
    assert 'echo "jc_swg_levers=${JC_SWG_LEVERS:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_SWG_LEVERS\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t), "resume must refuse it"


def test_swg_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    assert re.search(r"regexp -line \{\^#\\s\+env\\s\+JC_SWG_LEVERS", t)
    i = t.index("jccard_swg_lever_checks $_slv $logtxt")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert i < j < t.index('puts "JCCARD_SWG_LEVERS_OK JC_SWG_LEVERS=$_slv')


# ---- spec 2026-12-02-jc-norm-wide-design section 2 item 7: JC_NORM_LEVERS ---------------
_NORM_SWG = dict(_SWG_BLV, JC_SWG_LEVERS="1")


def _dry_norm(root, env):
    e = dict(env)
    e.setdefault("JC_SWG_LEVERS", "")
    e.setdefault("JC_NORM_LEVERS", "")
    return _dry_env(root, e)


def test_norm_levers_reach_gen_fk33_card_with_their_plan_line(tmp_path):
    r = _dry_norm(str(tmp_path / "a"), dict(_NORM_SWG, JC_NORM_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_NORM_LEVERS JC_NORM_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_NORM_PLAN generics=NORM_WIDE:1,NORM_LANES:8 "
                     r"check=every_occurrence\(refuse\) rmsnorm_bf_mem=LANES:8,WIDE_IO:1$",
                     r.stdout, re.M), r.stdout
    assert re.search(r"FK33_MODEL=QWEN38_27B FK33_B_LEVERS=1 FK33_B_NB_ENG=1 FK33_SWG_LEVERS=1 "
                     r"FK33_NORM_LEVERS=1 python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout
    # the control: the SwiGLU lever alone passes nothing for the norm and prints no plan
    r = _dry_norm(str(tmp_path / "b"), _NORM_SWG)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_NORM_LEVERS JC_NORM_LEVERS=\(unset\)$", r.stdout, re.M), r.stdout
    assert "FK33_NORM_LEVERS=1" not in r.stdout and "JCCARD_NORM_PLAN" not in r.stdout, r.stdout
    assert re.search(r"FK33_SWG_LEVERS=1 python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout


def test_norm_levers_refusals(tmp_path):
    for i, (env, msg) in enumerate((
            (dict(_SWG_BLV, JC_NORM_LEVERS="1"), "JC_NORM_LEVERS=1 needs JC_SWG_LEVERS=1"),
            ({"JC_NORM_LEVERS": "1"}, "JC_NORM_LEVERS=1 needs JC_SWG_LEVERS=1"),
            (dict(_NORM_SWG, JC_NORM_LEVERS="2"), "JC_NORM_LEVERS=2 is 0 or 1"))):
        r = _dry_norm(str(tmp_path / ("r%d" % i)), env)
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL " + re.escape(msg), r.stdout, re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout


def test_norm_levers_unset_in_both_generator_commands_and_recorded(tmp_path):
    r = _dry_norm(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_NORM_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout
    assert re.search(r"-u FK33_NORM_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout), r.stdout
    t = _run_card_text()
    assert 'echo "jc_norm_levers=${JC_NORM_LEVERS:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_NORM_LEVERS\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t), "resume must refuse it"


def test_norm_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    assert re.search(r"regexp -line \{\^#\\s\+env\\s\+JC_NORM_LEVERS", t)
    i = t.index("jccard_norm_lever_checks $_nlv $logtxt")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert i < j < t.index('puts "JCCARD_NORM_LEVERS_OK JC_NORM_LEVERS=$_nlv')


# ---- plan 2026-12-02-jc-n1-levers Task 16: JC_BW_LEVERS / JC_CW_LEVERS / JC_AH_LEVERS -------
_N1_NORM = dict(_NORM_SWG, JC_NORM_LEVERS="1")
_N1_KNOBS = ("JC_BW_LEVERS", "JC_CW_LEVERS", "JC_AH_LEVERS")


def _dry_n1(root, env):
    e = dict(env)
    for k in ("JC_SWG_LEVERS", "JC_NORM_LEVERS") + _N1_KNOBS:
        e.setdefault(k, "")
    return _dry_env(root, e)


def test_n1_levers_reach_the_generators_with_their_plan_lines(tmp_path):
    r = _dry_n1(str(tmp_path / "a"), dict(_N1_NORM, JC_BW_LEVERS="1", JC_CW_LEVERS="1",
                                          JC_AH_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    for k in ("BW", "CW", "AH"):
        assert re.search(r"^JCCARD_%s_LEVERS JC_%s_LEVERS=1$" % (k, k), r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_BW_PLAN generics=B_GRP_WIDE:1 check=every_occurrence\(refuse\) "
                     r"gdn_bsplit=GRP_WIDE:1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_CW_PLAN generics=C_GRP_WIDE:1 check=every_occurrence\(refuse\)$",
                     r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_AH_PLAN bd=SHAPE_FAST:true check=every_occurrence\(refuse\) "
                     r"matvec_int4_desc_axi=SHAPE_FAST:1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_NORM_LEVERS=1 FK33_BW_LEVERS=1 FK33_CW_LEVERS=1 "
                     r"python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout


def test_n1_levers_each_alone_and_the_control(tmp_path):
    for i, k in enumerate(_N1_KNOBS):
        r = _dry_n1(str(tmp_path / ("s%d" % i)), dict(_N1_NORM, **{k: "1"}))
        assert r.returncode == 0, r.stdout + r.stderr
        short = k.split("_")[1]
        assert "JCCARD_%s_PLAN" % short in r.stdout
        others = [o.split("_")[1] for o in _N1_KNOBS if o != k]
        assert all("JCCARD_%s_PLAN" % o not in r.stdout for o in others), r.stdout
        fk = {"BW": "FK33_BW_LEVERS=1", "CW": "FK33_CW_LEVERS=1", "AH": None}[short]
        for o in ("FK33_BW_LEVERS=1", "FK33_CW_LEVERS=1"):
            assert (o in r.stdout) == (o == fk), (k, o, r.stdout)
    # the control: the norm lever alone passes no N1 lever and prints no N1 plan
    r = _dry_n1(str(tmp_path / "c"), _N1_NORM)
    assert r.returncode == 0, r.stdout + r.stderr
    for k in ("BW", "CW", "AH"):
        assert re.search(r"^JCCARD_%s_LEVERS JC_%s_LEVERS=\(unset\)$" % (k, k), r.stdout, re.M)
        assert "JCCARD_%s_PLAN" % k not in r.stdout
    assert "FK33_BW_LEVERS=1" not in r.stdout and "FK33_CW_LEVERS=1" not in r.stdout


def test_n1_levers_refusals(tmp_path):
    n = 0
    for k in _N1_KNOBS:
        for env, msg in ((dict(_NORM_SWG, **{k: "1"}), "%s=1 needs JC_NORM_LEVERS=1" % k),
                         ({k: "1"}, "%s=1 needs JC_NORM_LEVERS=1" % k),
                         (dict(_N1_NORM, **{k: "2"}), "%s=2 is 0 or 1" % k)):
            r = _dry_n1(str(tmp_path / ("r%d" % n)), env)
            n += 1
            assert r.returncode != 0 and re.search(r"^JCCARD_FAIL " + re.escape(msg), r.stdout,
                                                   re.M), r.stdout
            assert "gen_fk33_card.py" not in r.stdout, r.stdout


def test_n1_levers_unset_in_both_generator_commands_and_recorded(tmp_path):
    r = _dry_n1(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    for v in ("FK33_BW_LEVERS", "FK33_CW_LEVERS"):
        assert re.search(r"-u %s\b.*python3 hw/fk33/gen_fk33_card\.py" % v, r.stdout), r.stdout
        assert re.search(r"-u %s\b.*python3 hw/jc/card/gen_jc_card\.py" % v, r.stdout), r.stdout
    t = _run_card_text()
    for k in ("bw", "cw", "ah"):
        assert 'echo "jc_%s_levers=${JC_%s_LEVERS:-(unset)}"' % (k, k.upper()) in t
    for k in _N1_KNOBS:
        assert re.search(r"for v in [^\n]*\b%s\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                         r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set" % k, t), k


def test_n1_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    assert 'regexp -line "^#\\\\s+env\\\\s+JC_${_k}_LEVERS' in t
    assert "rtl/shape_search.vhd rtl/matvec_int4_desc_axi.vhd" in t
    i = t.index("jccard_n1_lever_checks $_n1(BW) $_n1(CW) $_n1(AH) $logtxt")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert i < j < t.index('puts "JCCARD_N1_LEVERS_OK JC_BW_LEVERS=$_n1(BW)')


# ---- plan 2026-12-02-jc-n2-b-movers Task 12: JC_BG_LEVERS -------------------------------------
def _dry_n2(root, env):
    e = dict(env)
    for k in ("JC_SWG_LEVERS", "JC_NORM_LEVERS", "JC_BG_LEVERS") + _N1_KNOBS:
        e.setdefault(k, "")
    return _dry_env(root, e)


def test_n2_lever_reaches_the_generators_with_its_plan_line(tmp_path):
    r = _dry_n2(str(tmp_path / "a"), dict(_N1_NORM, JC_BW_LEVERS="1", JC_CW_LEVERS="1",
                                          JC_AH_LEVERS="1", JC_BG_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_BG_LEVERS JC_BG_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_BG_PLAN generics=B_BG_MOVE:1 check=every_occurrence\(refuse\) "
                     r"gdn_bsplit=BG_MOVE:1 gdn_job_seq=BG:1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_NORM_LEVERS=1 FK33_BW_LEVERS=1 FK33_CW_LEVERS=1 FK33_BG_LEVERS=1 "
                     r"python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout


def test_n2_lever_alone_on_the_norm_lever_and_the_control(tmp_path):
    r = _dry_n2(str(tmp_path / "s"), dict(_N1_NORM, JC_BG_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert "JCCARD_BG_PLAN" in r.stdout and "FK33_BG_LEVERS=1 python3" in r.stdout
    assert all("JCCARD_%s_PLAN" % k not in r.stdout for k in ("BW", "CW", "AH")), r.stdout
    r = _dry_n2(str(tmp_path / "c"), dict(_N1_NORM, JC_BW_LEVERS="1", JC_CW_LEVERS="1",
                                          JC_AH_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_BG_LEVERS JC_BG_LEVERS=\(unset\)$", r.stdout, re.M)
    assert "JCCARD_BG_PLAN" not in r.stdout and "FK33_BG_LEVERS=1" not in r.stdout


def test_n2_lever_refusals(tmp_path):
    for n, (env, msg) in enumerate((
            (dict(_NORM_SWG, JC_BG_LEVERS="1"), "JC_BG_LEVERS=1 needs JC_NORM_LEVERS=1"),
            ({"JC_BG_LEVERS": "1"}, "JC_BG_LEVERS=1 needs JC_NORM_LEVERS=1"),
            (dict(_N1_NORM, JC_BG_LEVERS="2"), "JC_BG_LEVERS=2 is 0 or 1"))):
        r = _dry_n2(str(tmp_path / ("r%d" % n)), env)
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL " + re.escape(msg), r.stdout,
                                               re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout


def test_n2_lever_unset_in_both_generator_commands_and_recorded(tmp_path):
    r = _dry_n2(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_BG_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout)
    assert re.search(r"-u FK33_BG_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout)
    t = _run_card_text()
    assert 'echo "jc_bg_levers=${JC_BG_LEVERS:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_BG_LEVERS\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)


def test_n2_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    assert 'regexp -line "^#\\\\s+env\\\\s+JC_BG_LEVERS' in t
    i = t.index("jccard_n2_lever_checks $_n2bg $logtxt")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert i < j < t.index('puts "JCCARD_N2_LEVERS_OK JC_BG_LEVERS=$_n2bg')


# ---- 2026-12-03: JC_TOK_CONT, the token loop's CONTINUE mode ---------------------------------
def _dry_tc(root, env):
    e = dict(env)
    for k in ("JC_SWG_LEVERS", "JC_NORM_LEVERS", "JC_BG_LEVERS", "JC_TOK_CONT") + _N1_KNOBS:
        e.setdefault(k, "")
    return _dry_env(root, e)


def test_tok_cont_knob_plan_line_and_environment(tmp_path):
    r = _dry_tc(str(tmp_path / "a"), {"JC_TOK_CONT": "1"})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_TOK_CONT JC_TOK_CONT=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_TC_PLAN bd=TOK_CONTINUE:true check=every_occurrence\(refuse\) "
                     r"jc_tok_top=TOK_CONTINUE:1 tok_loop_fsm=CONTINUE:1 tok_loop_regs=CONTINUE:1$",
                     r.stdout, re.M), r.stdout
    # it reaches gen_jc_card.py through the environment, never gen_fk33_card.py's
    assert "FK33_TOK" not in r.stdout
    r = _dry_tc(str(tmp_path / "c"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_TOK_CONT JC_TOK_CONT=\(unset\)$", r.stdout, re.M)
    assert "JCCARD_TC_PLAN" not in r.stdout


def test_tok_cont_refusals_and_record(tmp_path):
    r = _dry_tc(str(tmp_path / "r"), {"JC_TOK_CONT": "2"})
    assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_TOK_CONT=2 is 0 or 1", r.stdout, re.M), r.stdout
    t = _run_card_text()
    assert 'echo "jc_tok_cont=${JC_TOK_CONT:-(unset)}"' in t
    assert re.search(r"for v in [^;]* JC_TOK_CONT [^;]*; do", t)          # refused on a resume


def test_tok_cont_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    assert 'regexp -line "^#\\\\s+env\\\\s+JC_TOK_CONT' in t
    i = t.index("jccard_tc_lever_checks $_tc $logtxt")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert i < j < t.index('puts "JCCARD_TOK_CONT_OK JC_TOK_CONT=$_tc')


# ---- pcont review M8 (2026-12-04): the post-build TOK_CONT gate, executed ------------------
def _tc_gate(tmp_path, log_lines, prov, resume="0"):
    """Run run_card.sh's own jccard_tok_cont_gate (extracted from the script text) on a crafted
    build log and PROVENANCE.txt (resume: run_card's RESUME). Returns (rc, stdout)."""
    t = _run_card_text()
    m = re.search(r"^jccard_tok_cont_gate\(\) \{\n.*?^\}\n", t, re.M | re.S)
    assert m, "run_card.sh defines no jccard_tok_cont_gate"
    log = tmp_path / "build.log"; log.write_text("\n".join(log_lines) + "\n")
    pv = tmp_path / "PROVENANCE.txt"; pv.write_text(prov)
    nl = next(i + 1 for i, l in enumerate(log_lines) if l.startswith("JCCARD_NONCE "))
    r = subprocess.run(["bash", "-c", m.group(0) + 'jccard_tok_cont_gate "$1" "$2" "$3" "$4"', "x",
                        str(log), str(nl), str(pv), resume], capture_output=True, text=True)
    return r.returncode, r.stdout


ON = "JCCARD_TOK_CONT_OK JC_TOK_CONT=1 jc_tok_top.TOK_CONTINUE=1 tok_loop_fsm.CONTINUE=1 tok_loop_regs.CONTINUE=1"
OFF = "JCCARD_TOK_CONT_OK JC_TOK_CONT=0 jc_tok_top.TOK_CONTINUE=0"


def test_tok_cont_post_gate_passes_the_right_line_after_the_nonce(tmp_path):
    rc, out = _tc_gate(tmp_path, ["x", "JCCARD_NONCE n1", ON, "JCCARD_DONE"], "jc_tok_cont=1\n")
    assert rc == 0 and out == "JCCARD_TOK_CONT_CHECKED %s\n" % ON, out
    rc, out = _tc_gate(tmp_path, ["JCCARD_NONCE n1", OFF, "JCCARD_DONE"], "jc_tok_cont=(unset)\n")
    assert rc == 0 and out.startswith("JCCARD_TOK_CONT_CHECKED " + OFF), out


@pytest.mark.parametrize("lines,prov", [
    (["JCCARD_NONCE n1", "JCCARD_DONE"], "jc_tok_cont=1\n"),                   # absent
    ([ON, "JCCARD_NONCE n1", "JCCARD_DONE"], "jc_tok_cont=1\n"),               # before the nonce
    (["JCCARD_NONCE n1", OFF, "JCCARD_DONE"], "jc_tok_cont=1\n"),              # want 1, built 0
    (["JCCARD_NONCE n1", ON, "JCCARD_DONE"], "jc_tok_cont=0\n"),               # want 0, built 1
    (["JCCARD_NONCE n1", "  " + ON, "JCCARD_DONE"], "jc_tok_cont=1\n"),        # not anchored
    (["JCCARD_NONCE n1", ON.replace("tok_loop_regs.CONTINUE=1", "tok_loop_regs.CONTINUE=0"),
      "JCCARD_DONE"], "jc_tok_cont=1\n"),                                     # one module off
    (["JCCARD_NONCE n1", "JCCARD_TOK_CONT_OK JC_TOK_CONT=0 jc_tok_top.TOK_CONTINUE=1"], "\n"),
], ids=["absent", "before_nonce", "want1_got0", "want0_got1", "unanchored", "one_off", "off_mixed"])
def test_tok_cont_post_gate_refuses(tmp_path, lines, prov):
    rc, out = _tc_gate(tmp_path, lines, prov)
    assert rc == 1 and re.match(r"^JCCARD_FAIL no JCCARD_TOK_CONT_OK JC_TOK_CONT=[01] after this run's nonce", out), out


def test_tok_cont_post_gate_runs_after_the_sentinel_gate():
    t = _run_card_text()
    i = t.index('echo "JCCARD_SYSMON_CHECKED')
    j = t.index('jccard_tok_cont_gate "$BUILD_LOG" "$NONCE_LINE" "$ROOT/PROVENANCE.txt" "$RESUME" || exit 1')
    assert t.index("SENTINEL_OK=1") < j and i < j < t.index("# ---- 6. harvest")


# A resumed build (--resume-routed) never runs build_card.tcl's lever block, so it never prints
# JCCARD_TOK_CONT_OK; its resume branch prints JCCARD_TOK_CONT_RESUMED from the stamp instead.
# Before 2026-12-04 (second fix pass) the gate demanded the OK line and failed every resume.
RES1 = "JCCARD_TOK_CONT_RESUMED JC_TOK_CONT=1 (resume: /x/jc_card_bd.tcl)"
RES0 = "JCCARD_TOK_CONT_RESUMED JC_TOK_CONT=0 (resume: /x/jc_card_bd.tcl)"


def test_tok_cont_post_gate_passes_a_resumed_build(tmp_path):
    rc, out = _tc_gate(tmp_path, ["JCCARD_NONCE n1", RES1, "JCCARD_DONE"], "jc_tok_cont=1\n", "1")
    assert rc == 0 and out == "JCCARD_TOK_CONT_CHECKED %s\n" % RES1, out
    rc, out = _tc_gate(tmp_path, ["JCCARD_NONCE n1", RES0, "JCCARD_DONE"], "jc_tok_cont=(unset)\n", "1")
    assert rc == 0 and out == "JCCARD_TOK_CONT_CHECKED %s\n" % RES0, out


@pytest.mark.parametrize("lines,prov", [
    (["JCCARD_NONCE n1", "JCCARD_DONE"], "jc_tok_cont=1\n"),                   # absent
    ([RES1, "JCCARD_NONCE n1", "JCCARD_DONE"], "jc_tok_cont=1\n"),             # before the nonce
    (["JCCARD_NONCE n1", RES0, "JCCARD_DONE"], "jc_tok_cont=1\n"),             # stamp 0, want 1
    (["JCCARD_NONCE n1", RES1, "JCCARD_DONE"], "jc_tok_cont=0\n"),             # stamp 1, want 0
    (["JCCARD_NONCE n1", ON, "JCCARD_DONE"], "jc_tok_cont=1\n"),               # the full flow's line
], ids=["absent", "before_nonce", "want1_got0", "want0_got1", "full_flow_line"])
def test_tok_cont_post_gate_refuses_a_resumed_build(tmp_path, lines, prov):
    rc, out = _tc_gate(tmp_path, lines, prov, "1")
    assert rc == 1 and re.match(r"^JCCARD_FAIL no JCCARD_TOK_CONT_RESUMED JC_TOK_CONT=[01] after this run's nonce", out), out


def test_build_card_resume_branch_prints_the_tok_cont_stamp():
    t = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "build_card.tcl")).read()
    i = t.index('puts "JCCARD_RESUMED_FROM $resume $_rsha"')
    j = t.index('puts "JCCARD_TOK_CONT_RESUMED JC_TOK_CONT=$_tcr (resume: $bdstamp)"')
    assert i < j < t.index('} err]} { jcc_fail "resume: $err" }')


# ---- plan 2026-12-03-jc-tp-phase1 Task 14: JC_TP_LEVERS ---------------------------------------
_N2_ON = dict(_N1_NORM, JC_BW_LEVERS="1", JC_CW_LEVERS="1", JC_AH_LEVERS="1", JC_BG_LEVERS="1")


def _dry_tp(root, env):
    e = dict(env)
    for k in ("JC_SWG_LEVERS", "JC_NORM_LEVERS", "JC_BG_LEVERS", "JC_TP_LEVERS") + _N1_KNOBS:
        e.setdefault(k, "")
    return _dry_env(root, e)


def test_tp_lever_reaches_the_generators_with_its_plan_line_and_the_half_model(tmp_path):
    r = _dry_tp(str(tmp_path / "a"), dict(_N2_ON, JC_TP_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_TP_LEVERS JC_TP_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_TP_PLAN model=QWEN38_27B_TP2 generics=TP_RES3:1,TP_EMU:1,A_N_JOBS:612 "
                     r"seam=DESC_WORDS:8192,REL_ENT:1024,CAP_TP:1 "
                     r"check=every_occurrence\(refuse\) seq_vec_res=RES3:1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_MODEL=QWEN38_27B_TP2 .*FK33_BG_LEVERS=1 FK33_TP_LEVERS=1 "
                     r"python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout


def test_tp_lever_off_keeps_the_27b_model_and_no_plan(tmp_path):
    r = _dry_tp(str(tmp_path / "c"), _N2_ON)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_TP_LEVERS JC_TP_LEVERS=\(unset\)$", r.stdout, re.M)
    assert "JCCARD_TP_PLAN" not in r.stdout and "FK33_TP_LEVERS=1" not in r.stdout
    assert re.search(r"FK33_MODEL=QWEN38_27B .*python3 hw/fk33/gen_fk33_card\.py", r.stdout)
    assert "QWEN38_27B_TP2" not in r.stdout


def test_tp_lever_refusals(tmp_path):
    for n, (env, msg) in enumerate((
            (dict(_N1_NORM, JC_TP_LEVERS="1"), "JC_TP_LEVERS=1 needs JC_BG_LEVERS=1"),
            ({"JC_TP_LEVERS": "1"}, "JC_TP_LEVERS=1 needs JC_BG_LEVERS=1"),
            (dict(_N2_ON, JC_TP_LEVERS="2"), "JC_TP_LEVERS=2 is 0 or 1"))):
        r = _dry_tp(str(tmp_path / ("r%d" % n)), env)
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL " + re.escape(msg), r.stdout,
                                               re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout


def test_tp_lever_unset_in_both_generator_commands_and_recorded(tmp_path):
    r = _dry_tp(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_TP_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout)
    assert re.search(r"-u FK33_TP_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout)
    t = _run_card_text()
    assert 'echo "jc_tp_levers=${JC_TP_LEVERS:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_TP_LEVERS\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)


def test_tp_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    i = t.index("foreach chk [jccard_tp_lever_checks $_tp $logtxt] {")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert i < j < t.index('puts "JCCARD_TP_LEVERS_OK JC_TP_LEVERS=$_tp')



def test_tp_lever_real_build_is_no_longer_refused_and_names_the_capacities():
    # 2026-12-05: the refusal of a real TP build (2026-12-03, until the image plumbing landed) is
    # gone; the plan line names the capacities the TP program needs (A_N_JOBS 612, the seam's
    # 1024-step windows, CAP_TP).  Structural: a non-dry run_card.sh would start a real build.
    t = _run_card_text()
    assert 'jccard_fail "JC_TP_LEVERS=1: the TP image plumbing' not in t
    assert ("JCCARD_TP_PLAN model=QWEN38_27B_TP2 generics=TP_RES3:1,TP_EMU:1,A_N_JOBS:612 "
            "seam=DESC_WORDS:8192,REL_ENT:1024,CAP_TP:1") in t


# ---- plan 2026-12-05-jc-tp-phase3 Task 7: JC_TP_LINK ------------------------------------------
_TP1_ON = dict(_N2_ON, JC_TP_LEVERS="1")


def _dry_tpl(root, env, flags=()):
    e = dict(env)
    for k in ("JC_SWG_LEVERS", "JC_NORM_LEVERS", "JC_BG_LEVERS", "JC_TP_LEVERS", "JC_TP_LINK") + _N1_KNOBS:
        e.setdefault(k, "")
    return _dry_env(root, e, flags)


def test_tp_link_reaches_the_generators_with_its_plan_line(tmp_path):
    r = _dry_tpl(str(tmp_path / "a"), dict(_TP1_ON, JC_TP_LINK="1"), flags=("--clk-mhz", "200"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_TP_LINK JC_TP_LINK=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_TP_LINK_PLAN model=QWEN38_27B_TP2 generics=TP_RES3:1,TP_LINK:1,"
                     r"TP_EMU:absent,A_N_JOBS:612 seam=DESC_WORDS:8192,REL_ENT:1024,CAP_TP:1,CAP_TP3:1 "
                     r"aurora=8 channels=0,2,4,6,8,10,12,14 tok=HAS_LINK:false "
                     r"check=every_occurrence\(refuse\)$", r.stdout, re.M), r.stdout
    # phase 1's plan line (TP_EMU:1) is not printed for a phase 3 card
    assert "JCCARD_TP_PLAN " not in r.stdout
    assert re.search(r"FK33_MODEL=QWEN38_27B_TP2 .*FK33_TP_LEVERS=1 FK33_TP_LINK=1 "
                     r"python3 hw/fk33/gen_fk33_card\.py", r.stdout), r.stdout


def test_tp_link_off_keeps_phase1s_plan_line(tmp_path):
    r = _dry_tpl(str(tmp_path / "c"), _TP1_ON)
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_TP_LINK JC_TP_LINK=\(unset\)$", r.stdout, re.M)
    assert "JCCARD_TP_LINK_PLAN" not in r.stdout and "FK33_TP_LINK=1" not in r.stdout
    assert re.search(r"^JCCARD_TP_PLAN model=QWEN38_27B_TP2 generics=TP_RES3:1,TP_EMU:1", r.stdout, re.M)


def test_tp_link_refusals(tmp_path):
    for n, (env, flags, msg) in enumerate((
            (dict(_N2_ON, JC_TP_LINK="1"), ("--clk-mhz", "200"), "JC_TP_LINK=1 needs JC_TP_LEVERS=1"),
            (dict(_TP1_ON, JC_TP_LINK="1"), ("--clk-mhz", "49"), "--clk-mhz '49' must be an integer in 50..250"),
            (dict(_TP1_ON, JC_TP_LINK="2"), ("--clk-mhz", "200"), "JC_TP_LINK=2 is 0 or 1"))):
        r = _dry_tpl(str(tmp_path / ("r%d" % n)), env, flags)
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL " + re.escape(msg), r.stdout,
                                               re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout
    # controls: the card's 125 MHz and the floor, 50 MHz, are accepted (2026-12-05 floor ruling)
    for mhz in ("125", "50"):
        r = _dry_tpl(str(tmp_path / ("ok" + mhz)), dict(_TP1_ON, JC_TP_LINK="1"), ("--clk-mhz", mhz))
        assert r.returncode == 0, r.stdout + r.stderr
    # the TP floor line itself, executed with its threshold raised above 125: it refuses with its
    # own message (it coincides with the 50..250 range today, so the range would fire first)
    t = _run_card_text()
    line = [l for l in t.split("\n") if l.startswith('  [ "$CLK_CORE_MHZ" -ge 50 ] || jccard_fail "JC_TP_LINK=1')]
    assert len(line) == 1, line
    for thr, mhz, rc in (("126", "125", 1), ("50", "125", 0), ("50", "50", 0), ("50", "49", 1)):
        sh = ('jccard_fail() { echo "JCCARD_FAIL $*"; exit 1; }\nCLK_CORE_MHZ=%s\n%s\n'
              % (mhz, line[0].replace("-ge 50 ]", "-ge %s ]" % thr).replace(">= 50 MHz", ">= %s MHz" % thr)))
        r = subprocess.run(["bash", "-c", sh], capture_output=True, text=True)
        assert r.returncode == rc, (thr, mhz, r.stdout)
        if rc:
            assert ("JCCARD_FAIL JC_TP_LINK=1 needs clk_core >= %s MHz (got %s)" % (thr, mhz)) in r.stdout


def test_tp_link_unset_in_both_generator_commands_and_recorded(tmp_path):
    r = _dry_tpl(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_TP_LINK\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout)
    assert re.search(r"-u FK33_TP_LINK\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout)
    t = _run_card_text()
    assert 'echo "jc_tp_link=${JC_TP_LINK:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_TP_LINK\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)


def test_tp_link_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    i = t.index("foreach chk [jccard_tp_link_checks $_tpl $clk_mhz $logtxt] {")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert i < j < t.index('puts "JCCARD_TP_LINK_LOG_OK JC_TP_LINK=$_tpl')
    # phase 1's TP_EMU row is skipped only under the phase 3 stamp
    assert 'if {$_tpl && $g eq "fk33_llama_top.TP_EMU"} { continue }' in t
    assert 'if {$_tpl && $clk_mhz < 50} { jcc_fail' in t


def test_tp_link_build_card_floor_line_executes_in_tclsh():
    # the floor line run in tclsh (2026-12-05 floor ruling): 125 and 50 pass, 49 refused; teeth:
    # the same line with its threshold raised to 126 refuses 125; with the stamp off it never fires
    t = _build_card_text()
    line = [l for l in t.split("\n") if l.startswith("if {$_tpl && $clk_mhz < 50} { jcc_fail")]
    assert len(line) == 1, line
    for thr, tpl, mhz, refused in (("50", 1, 125, False), ("50", 1, 50, False), ("50", 1, 49, True),
                                   ("126", 1, 125, True), ("50", 0, 49, False)):
        src = ('proc jcc_fail {m} { puts "JCCARD_FAIL $m"; exit 1 }\nset _tpl %d\nset clk_mhz %d\n%s\n'
               'puts FLOOR_OK\n' % (tpl, mhz, line[0].replace("< 50}", "< %s}" % thr)))
        r = subprocess.run(["tclsh"], input=src, capture_output=True, text=True)
        assert (r.returncode != 0) == refused, (thr, tpl, mhz, r.stdout, r.stderr)
        assert ("FLOOR_OK" in r.stdout) == (not refused), r.stdout


def test_tp_link_build_card_switches_every_link_timing_step_and_prints_its_verdict_last():
    # structural (no Vivado here): under the phase 3 stamp every tok-link timing step has its TP
    # counterpart, the ECO takes the four SupportLevel-1 cores, and JCCARD_TP_LINK_OK follows the
    # post-route audit's refusal
    t = _build_card_text()
    assert t.count("if {!$::tplink} {") + t.count("if {!([info exists ::tplink] && $::tplink)} {") >= 3
    for s in ("jlk_tp_cdc_audit $CORE_TPL", "jlk_tp_cdc $CORE_TPL", "jlk_tp_exc_audit $aclk_clk",
              "set ::JC_AUR_CELLS $_ac", "set ::JC_AUR_NCOMMON 4",
              "jccard_gt_loc_verdict $::tplink", "foreach k [jlk_tp_allowed $CORE_TPL]",
              "set TP_TOPS { rtl/jc_tp_top.vhd }"):
        assert s in t, s
    i = t.index('if {$lk_exc != 0} { jcc_fail "link cdc bounds not in force after route')
    assert i < t.index('puts "JCCARD_TP_LINK_OK cores=8')
    # the stamp regex is anchored at both ends of the line
    assert "regexp -line {^#\\s+env\\s+JC_TP_LINK\\s*=\\s*1\\s*$} $t" in t


# ---- 2026-12-08 (c-levers): JC_C_LEVERS -----------------------------------------------------
_TPL_ON = dict(_TP1_ON, JC_TP_LINK="1")


def _dry_c(root, env, flags=("--clk-mhz", "125")):
    e = dict(env)
    e.setdefault("JC_C_LEVERS", "")
    return _dry_tpl(root, e, flags)


def test_c_levers_reach_gen_fk33_card_with_their_plan_line(tmp_path):
    r = _dry_c(str(tmp_path / "a"), dict(_TPL_ON, JC_C_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_C_LEVERS JC_C_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_C_PLAN generics=C_SWEEP_PIPE:1,C_SCORE_EARLY:0,C_SCORE_HDR_TREE:1,"
                     r"C_DBG_WIN:1 check=every_occurrence\(refuse\) attn_block=SWEEP_PIPE:1,"
                     r"SCORE_EARLY:0,SCORE_HDR_TREE:1 attn_score_q12=HDR_TREE:1 "
                     r"hang_word=R_X@CAPS_EMBD\(10 halfwords\)$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_TP_LEVERS=1 FK33_TP_LINK=1 FK33_C_LEVERS=1 python3 hw/fk33/gen_fk33_card\.py",
                     r.stdout), r.stdout
    # the tp3h card's own line otherwise unchanged
    assert "JCCARD_TP_LINK_PLAN " in r.stdout


def test_c_levers_off_adds_nothing_but_the_knob_line(tmp_path):
    for n, v in enumerate(("", "0")):
        r = _dry_c(str(tmp_path / ("o%d" % n)), dict(_TPL_ON, JC_C_LEVERS=v))
        assert r.returncode == 0, r.stdout + r.stderr
        assert "JCCARD_C_PLAN" not in r.stdout and "FK33_C_LEVERS=1" not in r.stdout
    # independent of every other lever: the plain card takes it too
    r = _dry_c(str(tmp_path / "plain"), {"JC_C_LEVERS": "1"}, flags=())
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"FK33_MODEL=QWEN38_27B FK33_C_LEVERS=1 python3 hw/fk33/gen_fk33_card\.py",
                     r.stdout), r.stdout


def test_c_levers_refusals(tmp_path):
    for n, v in enumerate(("2", "yes")):
        r = _dry_c(str(tmp_path / ("r%d" % n)), dict(_TPL_ON, JC_C_LEVERS=v))
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_C_LEVERS=%s is 0 or 1" % v,
                                               r.stdout, re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout


def test_c_levers_unset_in_both_generator_commands_recorded_and_refused_on_resume(tmp_path):
    r = _dry_c(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_C_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout)
    assert re.search(r"-u FK33_C_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout)
    t = _run_card_text()
    assert 'echo "jc_c_levers=${JC_C_LEVERS:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_C_LEVERS\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)


def test_c_levers_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    i = t.index("foreach chk [jccard_c_lever_checks $_c $logtxt] {")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert t.index('puts "JCCARD_C_LEVERS_STAMP $_c"') < i < j < t.index('puts "JCCARD_C_LEVERS_OK')
    # the stamp is read before the shared SWEEP_PIPE/SCORE_EARLY token check that uses it
    assert t.index("set sp_want") < t.index("foreach {lv want} [list NWIDE $nw_want SWEEP_PIPE $sp_want")


# ---- 2026-12-09 (norm-fuse): JC_NFUSE_LEVERS ------------------------------------------------
def _dry_nf(root, env, flags=("--clk-mhz", "125")):
    e = dict(env)
    e.setdefault("JC_C_LEVERS", "")
    e.setdefault("JC_NFUSE_LEVERS", "")
    return _dry_tpl(root, e, flags)


def test_nfuse_reaches_gen_fk33_card_with_its_plan_line(tmp_path):
    r = _dry_nf(str(tmp_path / "a"), dict(_TPL_ON, JC_C_LEVERS="1", JC_NFUSE_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_NFUSE_LEVERS JC_NFUSE_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_NFUSE_PLAN generics=NORM_FUSE:1 check=every_occurrence\(refuse\) "
                     r"rmsnorm_bf_mem=FUSE_SSQ:1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_C_LEVERS=1 FK33_NFUSE_LEVERS=1 python3 hw/fk33/gen_fk33_card\.py",
                     r.stdout), r.stdout


def test_nfuse_off_adds_nothing_but_the_knob_line(tmp_path):
    for n, v in enumerate(("", "0")):
        r = _dry_nf(str(tmp_path / ("o%d" % n)), dict(_TPL_ON, JC_NFUSE_LEVERS=v))
        assert r.returncode == 0, r.stdout + r.stderr
        assert "JCCARD_NFUSE_PLAN" not in r.stdout and "FK33_NFUSE_LEVERS=1" not in r.stdout


def test_nfuse_refusals(tmp_path):
    for n, v in enumerate(("2", "yes")):
        r = _dry_nf(str(tmp_path / ("r%d" % n)), dict(_TPL_ON, JC_NFUSE_LEVERS=v))
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_NFUSE_LEVERS=%s is 0 or 1" % v,
                                               r.stdout, re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout
    # the norm lever is a prerequisite
    r = _dry_nf(str(tmp_path / "plain"), {"JC_NFUSE_LEVERS": "1"}, flags=())
    assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_NFUSE_LEVERS=1 needs JC_NORM_LEVERS=1",
                                           r.stdout, re.M), r.stdout


def test_nfuse_unset_in_both_generator_commands_recorded_and_refused_on_resume(tmp_path):
    r = _dry_nf(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_NFUSE_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout)
    assert re.search(r"-u FK33_NFUSE_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout)
    t = _run_card_text()
    assert 'echo "jc_nfuse_levers=${JC_NFUSE_LEVERS:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_NFUSE_LEVERS\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)


def test_nfuse_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    i = t.index("foreach chk [jccard_nfuse_lever_checks $_nfu $logtxt] {")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert (t.index('puts "JCCARD_NFUSE_LEVERS_STAMP $_nfu"') < i < j
            < t.index('puts "JCCARD_NFUSE_LEVERS_OK'))
    assert t.index("set _nlv 0") < t.index("set _nfu 0")


# ---- 2026-12-09 (xdirect): JC_XDIRECT_LEVERS ------------------------------------------------
_XD_ON = dict(_TPL_ON, JC_A_LEVERS="1")


def _dry_xd(root, env, flags=("--clk-mhz", "125")):
    e = dict(env)
    e.setdefault("JC_C_LEVERS", "")
    e.setdefault("JC_NFUSE_LEVERS", "")
    e.setdefault("JC_XDIRECT_LEVERS", "")
    return _dry_tpl(root, e, flags)


def test_xdirect_reaches_gen_fk33_card_with_its_plan_line(tmp_path):
    r = _dry_xd(str(tmp_path / "a"), dict(_XD_ON, JC_C_LEVERS="1", JC_XDIRECT_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_XDIRECT_LEVERS JC_XDIRECT_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_XDIRECT_PLAN generics=A_X_TAP:1 check=every_occurrence\(refuse\) "
                     r"a_io=A_X_TAP:1 we_census=regmem,xmem\(refuse\) ", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_C_LEVERS=1 FK33_XDIRECT_LEVERS=1 python3 hw/fk33/gen_fk33_card\.py",
                     r.stdout), r.stdout


def test_xdirect_off_adds_nothing_but_the_knob_line(tmp_path):
    for n, v in enumerate(("", "0")):
        r = _dry_xd(str(tmp_path / ("o%d" % n)), dict(_XD_ON, JC_XDIRECT_LEVERS=v))
        assert r.returncode == 0, r.stdout + r.stderr
        assert "JCCARD_XDIRECT_PLAN" not in r.stdout and "FK33_XDIRECT_LEVERS=1" not in r.stdout


def test_xdirect_refusals(tmp_path):
    for n, v in enumerate(("2", "yes")):
        r = _dry_xd(str(tmp_path / ("r%d" % n)), dict(_XD_ON, JC_XDIRECT_LEVERS=v))
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_XDIRECT_LEVERS=%s is 0 or 1" % v,
                                               r.stdout, re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout
    r = _dry_xd(str(tmp_path / "plain"), dict(_TPL_ON, JC_XDIRECT_LEVERS="1"))
    assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_XDIRECT_LEVERS=1 needs JC_A_LEVERS=1",
                                           r.stdout, re.M), r.stdout


def test_xdirect_unset_in_both_generator_commands_recorded_and_refused_on_resume(tmp_path):
    r = _dry_xd(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_XDIRECT_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout)
    assert re.search(r"-u FK33_XDIRECT_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout)
    t = _run_card_text()
    assert 'echo "jc_xdirect_levers=${JC_XDIRECT_LEVERS:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_XDIRECT_LEVERS\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)


def test_xdirect_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    i = t.index("foreach chk [jccard_xdirect_lever_checks $_xd $logtxt] {")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert (t.index('puts "JCCARD_XDIRECT_LEVERS_STAMP $_xd"') < i < j
            < t.index('puts "JCCARD_XDIRECT_LEVERS_OK'))


# ---- 2026-12-10 (a-prefetch): JC_APREF_LEVERS ------------------------------------------------
_APF_ON = dict(_TPL_ON, JC_A_LEVERS="1")


def _dry_apf(root, env, flags=("--clk-mhz", "125")):
    e = dict(env)
    e.setdefault("JC_C_LEVERS", "")
    e.setdefault("JC_NFUSE_LEVERS", "")
    e.setdefault("JC_XDIRECT_LEVERS", "")
    e.setdefault("JC_APREF_LEVERS", "")
    return _dry_tpl(root, e, flags)


def test_apref_reaches_gen_fk33_card_with_its_plan_line(tmp_path):
    r = _dry_apf(str(tmp_path / "a"), dict(_APF_ON, JC_C_LEVERS="1", JC_XDIRECT_LEVERS="1",
                                           JC_APREF_LEVERS="1"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"^JCCARD_APREF_LEVERS JC_APREF_LEVERS=1$", r.stdout, re.M), r.stdout
    assert re.search(r"^JCCARD_APREF_PLAN bd=DESC_PREFETCH:true generics=A_PREFETCH:1 "
                     r"check=every_occurrence\(refuse\) a_desc_adapter=PTR_SKIP:1 "
                     r"matvec_int4_desc_axi=DESC_PREFETCH:1$", r.stdout, re.M), r.stdout
    assert re.search(r"FK33_XDIRECT_LEVERS=1 FK33_APREF_LEVERS=1 python3 hw/fk33/gen_fk33_card\.py",
                     r.stdout), r.stdout


def test_apref_off_adds_nothing_but_the_knob_line(tmp_path):
    for n, v in enumerate(("", "0")):
        r = _dry_apf(str(tmp_path / ("o%d" % n)), dict(_APF_ON, JC_APREF_LEVERS=v))
        assert r.returncode == 0, r.stdout + r.stderr
        assert "JCCARD_APREF_PLAN" not in r.stdout and "FK33_APREF_LEVERS=1" not in r.stdout


def test_apref_refusals(tmp_path):
    for n, v in enumerate(("2", "yes")):
        r = _dry_apf(str(tmp_path / ("r%d" % n)), dict(_APF_ON, JC_APREF_LEVERS=v))
        assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_APREF_LEVERS=%s is 0 or 1" % v,
                                               r.stdout, re.M), r.stdout
        assert "gen_fk33_card.py" not in r.stdout, r.stdout
    r = _dry_apf(str(tmp_path / "plain"), dict(_TPL_ON, JC_APREF_LEVERS="1"))
    assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_APREF_LEVERS=1 needs JC_A_LEVERS=1",
                                           r.stdout, re.M), r.stdout
    r = _dry_apf(str(tmp_path / "noah"), dict(_APF_ON, JC_AH_LEVERS="", JC_APREF_LEVERS="1"))
    assert r.returncode != 0 and re.search(r"^JCCARD_FAIL JC_APREF_LEVERS=1 needs JC_AH_LEVERS=1",
                                           r.stdout, re.M), r.stdout


def test_apref_unset_in_both_generator_commands_recorded_and_refused_on_resume(tmp_path):
    r = _dry_apf(str(tmp_path / "e"), {})
    assert r.returncode == 0, r.stdout + r.stderr
    assert re.search(r"-u FK33_APREF_LEVERS\b.*python3 hw/fk33/gen_fk33_card\.py", r.stdout)
    assert re.search(r"-u FK33_APREF_LEVERS\b.*python3 hw/jc/card/gen_jc_card\.py", r.stdout)
    t = _run_card_text()
    assert 'echo "jc_apref_levers=${JC_APREF_LEVERS:-(unset)}"' in t
    assert re.search(r"for v in [^\n]*\bJC_APREF_LEVERS\b[^\n]*; do\n\s+\[ -z \"\$\{!v:-\}\" \] \|\| "
                     r"\{ echo \"JCCARD_FAIL --resume-routed with \$v set", t)


def test_apref_build_card_checks_the_trace_before_levers_ok():
    t = _build_card_text()
    i = t.index("foreach chk [jccard_apref_lever_checks $_apf $logtxt] {")
    j = t.index('if {[llength $lever_bad] > 0} { jcc_fail "levers: [join $lever_bad {; }]" }')
    assert (t.index('puts "JCCARD_APREF_LEVERS_STAMP $_apf"') < i < j
            < t.index('puts "JCCARD_APREF_LEVERS_OK'))
