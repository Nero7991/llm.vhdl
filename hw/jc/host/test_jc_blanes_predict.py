"""hw/jc/host/test_jc_blanes_predict.py -- plan 2026-11-23-b-lanes-nwide Task 22.

The prediction's arithmetic on a hand-written bphase file whose answer is computed here by
hand, the band check in both directions, and the refusal of a file without the two rows the
model needs.  Host only.

    python3 -m pytest hw/jc/host/test_jc_blanes_predict.py -q
"""
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "jc_blanes_predict.py")
BPHASE = """\
BPHASE_BLOCK_VALUES lanes=4 PASS cycles=240000
BPHASE L4_N0_lat40 run 240000
BPHASE_TOTAL L4_N0_lat0 455000
BPHASE_TOTAL L4_N0_lat40 456000
BPHASE_TOTAL L4_N0_lat80 457000
BPHASE_TOTAL L16_N0_lat40 350000
BPHASE_TOTAL L4_N1_lat40 348000
BPHASE_TOTAL L16_N1_lat0 199000
BPHASE_TOTAL L16_N1_lat40 200000
BPHASE_TOTAL L16_N1_lat80 202000
"""


def _run(tmp_path, text, *args):
    p = tmp_path / "bphase.txt"
    p.write_text(text)
    r = subprocess.run([sys.executable, TOOL, str(p)] + list(args), capture_output=True, text=True)
    return r.returncode, r.stdout


def test_savings_and_predictions_by_hand(tmp_path):
    rc, out = _run(tmp_path, BPHASE, "--base-a", "1000000", "--base-b", "900000",
                   "--jobs-a", "2", "--jobs-b", "1", "--aclk-to", "450")
    assert rc == 0, out
    assert "PREDICT_JOB lat 0 from 455000 to 199000 saving 256000" in out
    assert "PREDICT_JOB lat 40 from 456000 to 200000 saving 256000" in out
    assert "PREDICT_JOB lat 80 from 457000 to 202000 saving 255000" in out
    assert "PREDICT_LEVER lanes lat 40 saving 106000" in out
    assert "PREDICT_LEVER nwide lat 40 saving 108000" in out
    assert "PREDICT_CONSIST lat 40 card_job 459417 bench_job 456000 residual 3417" in out
    # 1,000,000 - 2 x 256,000 = 488,000;  900,000 - 256,000 = 644,000
    assert "PREDICT die A lat 40 predicted 488000 pair_tok_s %.3f" % (125e6 / (488000 + 644000)) in out
    assert "PREDICT die B lat 80 predicted 645000" in out
    assert out.rstrip().endswith("PREDICT_DONE off 0")


def test_band_check_both_ways(tmp_path):
    # die A band: 488,000 (lat 0, 40) .. 490,000 (lat 80); tol 2,000
    rc, out = _run(tmp_path, BPHASE, "--base-a", "1000000", "--base-b", "900000",
                   "--jobs-a", "2", "--jobs-b", "1", "--aclk-to", "450", "--measured-a", "491900", "--measured-b", "640000")
    assert "PREDICT_CHECK die A measured 491900 band 488000..490000 outside 1900 OK" in out
    assert "PREDICT_CHECK die B measured 640000 band 644000..645000 outside 4000 OFF" in out
    assert "PREDICT_DONE off 1" in out


def test_missing_rows_refused(tmp_path):
    rc, out = _run(tmp_path, "BPHASE_TOTAL L4_N0_lat40 456000\n")
    assert rc != 0 and out.startswith("PREDICT_FAIL"), out


BPHASE_X = """\
BPHASE_TOTAL_NS X3_lat0ns 640000
BPHASE_TOTAL_NS X3_lat320ns 648000
BPHASE_TOTAL_NS X3_lat640ns 656000.5
"""


def test_rev2_ns_rows_convert_at_125(tmp_path):
    # X3 at 125 MHz: 640,000 ns = 80,000; 648,000 = 81,000; 656,000.5 = 82,000.06 -> 82,000
    p1 = tmp_path / "bphase.txt"
    p1.write_text(BPHASE)
    p2 = tmp_path / "bphase27x.txt"
    p2.write_text(BPHASE_X)
    r = subprocess.run([sys.executable, TOOL, str(p1), str(p2), "--to", "X3",
                        "--base-a", "1000000", "--base-b", "900000", "--jobs-a", "2", "--jobs-b", "1", "--aclk-to", "450"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "PREDICT_JOB lat 0 from 455000 to 80000 saving 375000" in r.stdout
    assert "PREDICT_JOB lat 40 from 456000 to 81000 saving 375000" in r.stdout
    assert "PREDICT_JOB lat 80 from 457000 to 82000 saving 375000" in r.stdout
    # 1,000,000 - 2 x 375,000 = 250,000
    assert "PREDICT die A lat 40 predicted 250000" in r.stdout


def test_rev2_latency_not_a_whole_cycle_refused(tmp_path):
    p = tmp_path / "x.txt"
    p.write_text("BPHASE_TOTAL_NS X3_lat321ns 640000\n")
    r = subprocess.run([sys.executable, TOOL, str(p), "--to", "X3"], capture_output=True, text=True)
    assert r.returncode != 0 and "PREDICT_FAIL" in (r.stdout + r.stderr)


def test_aterm_adds_a_stretch(tmp_path):
    # 800,000 window cycles at 450 -> 400: 800,000 x 50 / 400 = 100,000 (A);
    # 1,000,003 x 50 / 400 = 125,000.375 -> 125,000 (B).  Same rows as the rev 2 test:
    # saving 375,000; A 1,000,000 - 2 x 375,000 + 100,000 = 350,000;
    # B 900,000 - 375,000 + 125,000 = 650,000.
    p1 = tmp_path / "bphase.txt"
    p1.write_text(BPHASE)
    p2 = tmp_path / "bphase27x.txt"
    p2.write_text(BPHASE_X.replace("\n", " clocks=a2500_b5000\n"))
    r = subprocess.run([sys.executable, TOOL, str(p1), str(p2), "--to", "X3",
                        "--clocks", "a2500_b5000",
                        "--base-a", "1000000", "--base-b", "900000", "--jobs-a", "2", "--jobs-b", "1",
                        "--awin-a", "800000", "--awin-b", "1000003"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "PREDICT_CLOCKS to X3 clocks a2500_b5000" in r.stdout
    assert "PREDICT_ATERM die A cycles 100000 source A.win 800000 x (450/400 - 1)" in r.stdout
    assert "PREDICT_ATERM die B cycles 125000 source A.win 1000003 x (450/400 - 1)" in r.stdout
    assert "PREDICT die A lat 40 predicted 350000 pair_tok_s %.3f" % (125e6 / (350000 + 650000)) in r.stdout
    assert "PREDICT die B lat 40 predicted 650000" in r.stdout


def test_aterm_defaults_are_the_breakdown(tmp_path):
    # MEASURED defaults (2026-11-20 breakdown): A 2,553,281 x 50/400 = 319,160.125 -> 319,160;
    # B (2,397,924 + 251,660) = 2,649,584 x 50/400 = 331,198 exactly.
    p1 = tmp_path / "bphase.txt"
    p1.write_text(BPHASE)
    r = subprocess.run([sys.executable, TOOL, str(p1)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "PREDICT_ATERM die A cycles 319160 source A.win 2553281 x (450/400 - 1)" in r.stdout
    assert "PREDICT_ATERM die B cycles 331198 source A.win 2649584 x (450/400 - 1)" in r.stdout
    # 19,285,763 - 25 x 256,000 + 319,160
    assert "PREDICT die A lat 40 predicted %d " % (19285763 - 25 * 256000 + 319160) in r.stdout


def test_clocks_tag_refused_when_wrong_or_missing(tmp_path):
    p1 = tmp_path / "bphase.txt"
    p1.write_text(BPHASE)
    for text in (BPHASE_X.replace("\n", " clocks=a2222_b4444\n"), BPHASE_X):
        p2 = tmp_path / "bphase27x.txt"
        p2.write_text(text)
        r = subprocess.run([sys.executable, TOOL, str(p1), str(p2), "--to", "X3",
                            "--clocks", "a2500_b5000"], capture_output=True, text=True)
        assert r.returncode != 0 and "PREDICT_FAIL" in (r.stdout + r.stderr), r.stdout
