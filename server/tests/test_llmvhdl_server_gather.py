"""server/llmvhdl_server.py --jc-loop-row-src gather (2026-12-02, plan
docs/superpowers/plans/2026-12-02-jc-embedding-in-hbm.md task 4): the loop-mode script passes
`--row-src gather --emb-base <manifest base>` to tools/jc/jc_loop.py only when asked, and the
default script is unchanged. The jc_loop side is tested end to end by
tools/jc/test_jc_loop_gather.py. NO HARDWARE."""
import argparse, importlib.util, os

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("llmvhdl_server", os.path.join(os.path.dirname(HERE),
                                                                              "llmvhdl_server.py"))
S = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(S)


def ns(**kw):
    a = argparse.Namespace(jc_loop_dir="/r/d", jc_loop_python="python3", jc_loop_sock="/r/s.sock",
                           jc_die0="A", jc_die1="B", jc_loop_emb="/r/emb.mv4i")
    for k, v in kw.items():
        setattr(a, k, v)
    return a


def test_default_script_has_no_gather():
    s = S.jc_loop_script(ns(jc_loop_row_src="host", jc_emb_base=None), [1, 2], 5, 7)
    assert "--row-src" not in s and "--emb-base" not in s
    assert "--mv4i /r/emb.mv4i" in s


def test_a_namespace_without_the_option_is_the_default():
    assert "--row-src" not in S.jc_loop_script(ns(), [1], 1, -1)


def test_gather_script_passes_the_manifest_base():
    s = S.jc_loop_script(ns(jc_loop_row_src="gather", jc_emb_base=0x10FCA8000), [1, 2], 5, 7)
    assert "--ids-stream /dev/fd/3 --row-src gather --emb-base 0x10fca8000\n" in s, s


def test_default_script_has_no_fast_relay_or_phase_log():
    s = S.jc_loop_script(ns(), [1], 1, -1)
    assert "--relay" not in s and "--phase-log" not in s


def test_fast_relay_and_phase_log_are_passed_when_asked():
    s = S.jc_loop_script(ns(jc_loop_row_src="gather", jc_emb_base=0x10FCA8000, jc_loop_relay="fast",
                            jc_loop_phase_log=True), [1, 2], 5, 7)
    assert ('--ids-stream /dev/fd/3 --row-src gather --emb-base 0x10fca8000 --relay fast '
            '--phase-log "$DIR/ui_phase.jsonl"\n') in s, s


def test_resend_policy_is_passed_only_when_needed():
    """2026-12-02 (docs/debugging/2026-12-02_jc-lane-linkdown-analysis.md)."""
    assert "--resend-policy" not in S.jc_loop_script(ns(jc_loop_relay="fast"), [1], 1, -1)
    assert "--resend-policy" not in S.jc_loop_script(ns(jc_loop_relay="fast", jc_loop_resend_policy="always"),
                                                     [1], 1, -1)
    s = S.jc_loop_script(ns(jc_loop_relay="fast", jc_loop_resend_policy="needed"), [1], 1, -1)
    assert "--ids-stream /dev/fd/3 --relay fast --resend-policy needed\n" in s, s


def test_loop_temps_is_passed_only_when_asked():
    """--jc-loop-temps (2026-12-03): jc_loop.py --temps, its JCLOOP_TEMP lines land in ui_loop.log."""
    assert "--temps" not in S.jc_loop_script(ns(), [1], 1, -1)
    s = S.jc_loop_script(ns(jc_loop_temps=True), [1], 1, -1)
    assert "--ids-stream /dev/fd/3 --temps --temps-run ui\n" in s, s


def test_pwr_wake_is_passed_only_when_asked():
    """--jc-pwr-wake (2026-12-04, idle power): jc_loop.py --pwr-wake wakes a cleanly ASLEEP die
    before the run; without it jc_loop's guard refuses the run (hw/jc/host/test_jc_pwr.py)."""
    assert "--pwr-wake" not in S.jc_loop_script(ns(), [1], 1, -1)
    s = S.jc_loop_script(ns(jc_pwr_wake=True), [1], 1, -1)
    assert "--ids-stream /dev/fd/3 --pwr-wake\n" in s, s
    s = S.jc_loop_script(ns(jc_pwr_wake=True), [1], 1, -1, cont_at=4)
    assert "--ids-stream /dev/fd/3 --pwr-wake --continue-at 4\n" in s, s
