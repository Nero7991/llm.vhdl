"""TP phase 1 die images (2026-12-05): the TP_EMU arena sizing, the manifest's model
disambiguation, the per-die A job count, and the refusals of the image tools.  The value and
addressing oracles run on real images (ref/tp27b/tp1_pack_check.py --tp-dir,
tp1_const_check.py --tp, tp1_arena_check.py, tp1_interp.py --tpset); this file pins the
arithmetic and the guards."""
import json
import os
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hbm_map as HM                     # noqa: E402
import gen_layer_program as G            # noqa: E402


def _sz(name, tp=False):
    cfg = HM.scrape_model_cfg(name)
    return HM.arena_sizes(dict(cfg, tp_emu=True) if tp else cfg)


def test_tp_emu_doubles_ordinals_keeps_state_and_kv_totals_and_norm_rows():
    pp, tp = _sz("QWEN38_27B"), _sz("QWEN38_27B_TP2", tp=True)
    assert (tp["gdn_layers"], tp["attn_layers"]) == (96, 32)
    assert tp["gdn_state_bytes_per_layer"] * 2 == pp["gdn_state_bytes_per_layer"]
    assert tp["gdn_state_bytes"] == pp["gdn_state_bytes"] == 78741504
    assert tp["kv_bytes_per_token"] == pp["kv_bytes_per_token"] == 34816
    assert tp["norm_const_rows"] == pp["norm_const_rows"] == 129
    # the constant records are half-shape records, twice as many: NOT the PP image's size
    assert tp["gdn_const_layers"] == 96 and tp["gdn_const_bytes_per_layer"] == 41472
    assert (tp["norm_const_offset"], tp["gdn_const_image_bytes"]) == (3981312, 5302272)
    # without tp_emu the TP2 record alone is ONE half of every block (phase 3's sizing)
    half = _sz("QWEN38_27B_TP2")
    assert (half["gdn_layers"], half["attn_layers"]) == (48, 16)
    assert half["gdn_state_bytes"] * 2 == pp["gdn_state_bytes"]


def test_tp_const_image_size_matches_the_sizing():
    import tp_pack as TP
    lp, lh = TP.const_layouts()
    tp = _sz("QWEN38_27B_TP2", tp=True)
    assert lh.bytes_per_layer == tp["gdn_const_bytes_per_layer"]
    assert -(-2 * lp.layers * lh.bytes_per_layer // 4096) * 4096 == tp["norm_const_offset"]


def _mani(tp_emu, model):
    hbm = dict(host_n_embd=5120, host_n_vocab=248320, model=model)
    if tp_emu:
        hbm["tp_emu"] = True
    return dict(files=[], hbm=hbm)


def test_shape_of_manifest_takes_the_declared_tp_record_only_under_tp_emu():
    assert HM.shape_of_manifest(_mani(False, "QWEN38_27B"))[0] == "QWEN38_27B"
    # (hidden, vocab) cannot tell the two apart: a plain manifest keeps the first record
    assert HM.shape_of_manifest(_mani(False, "QWEN38_27B_TP2"))[0] == "QWEN38_27B"
    n, cfg = HM.shape_of_manifest(_mani(True, "QWEN38_27B_TP2"))
    assert n == "QWEN38_27B_TP2" and cfg["tp_emu"] is True
    assert HM.arena_sizes(cfg)["gdn_layers"] == 96
    # a tp_emu manifest naming no record, or one of another shape, matches nothing
    assert HM.shape_of_manifest(_mani(True, "NOPE")) == (None, None)
    assert HM.shape_of_manifest(_mani(True, "QWEN35_9B")) == (None, None)


def test_tp_descriptor_jobs_per_die():
    import pack_model_fk33 as PM
    assert PM.tp_descriptor_jobs("0:32") == 612
    assert PM.tp_descriptor_jobs("33:63") == 587


@pytest.mark.parametrize("args,msg", [
    (["--model", "QWEN38_27B", "--tp-emu-from", "x", "--blocks", "0:32"],
     "--tp-emu-from needs --model QWEN38_27B_TP2 and --blocks"),
    (["--model", "QWEN38_27B_TP2", "--tp-emu-from", "x"],
     "--tp-emu-from needs --model QWEN38_27B_TP2 and --blocks"),
    (["--model", "QWEN38_27B_TP2", "--blocks", "0:32"],
     "is packed only from a PP image"),
])
def test_pack_model_tp_refusals(tmp_path, args, msg):
    r = subprocess.run([sys.executable, os.path.join(HERE, "pack_model_fk33.py"),
                        str(tmp_path / "no.gguf"), str(tmp_path / "out")] + args,
                       capture_output=True, text=True)
    assert r.returncode != 0 and msg in r.stderr, r.stderr
    assert not (tmp_path / "out").exists()


def test_gen_layer_program_refuses_a_pp_manifest_at_the_tp_shape(tmp_path):
    m = tmp_path / "manifest.json"
    m.write_text(json.dumps(dict(files=[], hbm=dict(model="QWEN38_27B"))))
    with pytest.raises(SystemExit) as e:
        G.main(["--token", "--shape", "27b_tp2", "--tp-emu", "--manifest", str(m),
                "--blocks-range", "0:32", "--no-lmhead", "--no-a"])
    assert "needs a TP_EMU die image" in str(e.value)


def test_tp_gdn_const_refuses_a_pp_image(tmp_path):
    import tp_pack as TP
    (tmp_path / "manifest.json").write_text(json.dumps(dict(files=[], hbm={})))
    with pytest.raises(SystemExit) as e:
        TP.gdn_const_for(str(tmp_path))
    assert "is not a TP_EMU die image" in str(e.value)


# ---------------------------------------------------------------- TP phase 3 die images (Task 2)
def _mani3(die, halves, lm_rows=None):
    files = [dict(tensor="blk.%d.attn_q.h%d.weight" % (b, h), kind="mv4i")
             for b in (3, 7) for h in halves]
    if lm_rows is not None:
        files.append(dict(tensor="output.weight", kind="mv4i", K=5120, M=lm_rows))
    return dict(files=files, hbm=dict(host_n_embd=5120, host_n_vocab=248320,
                                      model="QWEN38_27B_TP2", tp_die=die))


def test_tp3_shape_is_the_declared_tp2_record_without_doubling_even_with_a_sliced_lm_head():
    n, cfg = HM.shape_of_manifest(_mani3(1, (1,), lm_rows=127360))
    assert n == "QWEN38_27B_TP2" and not cfg.get("tp_emu")
    assert (HM.arena_sizes(cfg)["gdn_layers"], HM.arena_sizes(cfg)["attn_layers"]) == (48, 16)


def test_tp3_ordinals_one_per_block_own_half_only():
    assert HM.attn_ordinal_count(_mani3(0, (0,))) == 2
    assert HM.attn_ordinal_count(_mani3(1, (1,))) == 2
    with pytest.raises(ValueError, match="TP phase 3"):
        HM.attn_ordinal_count(_mani3(0, (1,)))            # the other die's half
    with pytest.raises(ValueError, match="TP phase 3"):
        HM.attn_ordinal_count(_mani3(0, (0, 1)))          # both halves (a phase 1 image)
    m = _mani3(0, (0,)); m["hbm"]["tp_emu"] = True
    with pytest.raises(ValueError, match="exclusive"):
        HM.attn_ordinal_count(m)


def test_tp3_descriptor_jobs_per_die():
    import pack_model_fk33 as PM
    assert PM.tp3_descriptor_jobs(0) == 599
    assert PM.tp3_descriptor_jobs(1) == 600


def test_tp3_const_image_is_the_tp2_sizing():
    import tp_pack as TP
    lp, lh = TP.const_layouts()
    half = _sz("QWEN38_27B_TP2")
    assert half["gdn_const_layers"] == lp.layers == 48
    assert half["gdn_const_bytes_per_layer"] == lh.bytes_per_layer
    assert -(-lp.layers * lh.bytes_per_layer // 4096) * 4096 == 1990656
    assert half["norm_const_offset"] == 1990656


def test_tp3_lm_row_slice_keeps_window_bytes(tmp_path):
    """slice_rows: window (rs, n) of the source is window (rs - lo, n) of the slice, every
    sub-region's bytes; an off-granule start is refused."""
    import numpy as np
    import pack_int4 as P
    import gen_mv4i_desc as MVD
    import tp_pack as TP
    K = 5120
    g = MVD.window_granule(48, 256, K)                    # 192 rows
    M = 3 * g
    rng = np.random.default_rng(5)
    idx = rng.integers(0, 16, size=(M, K // 32, 32)).astype(np.uint8)
    sc = rng.integers(0, 65536, size=(M, K // 32)).astype(np.uint16)
    blob = P.pack(idx, sc, 8, M, K, 48, 4, P.IQ4_NL, 256)
    src = tmp_path / "src.mv4i"
    src.write_bytes(blob)
    out, Ms = TP.slice_rows(str(src), g, 3 * g)
    assert Ms == 2 * g
    h0, i0, s0 = TP.read_mv4i(str(src))
    (tmp_path / "s.mv4i").write_bytes(out)
    h1, i1, s1 = TP.read_mv4i(str(tmp_path / "s.mv4i"))
    assert (h1["w_exp"], h1["out_shift"], h1["M"]) == (h0["w_exp"], h0["out_shift"], 2 * g)
    assert np.array_equal(i1, i0[g:]) and np.array_equal(s1, s0[g:])
    with pytest.raises(SystemExit, match="granule"):
        TP.slice_rows(str(src), 48, 3 * g)


@pytest.mark.parametrize("args,msg", [
    (["--model", "QWEN38_27B_TP2", "--tp3-die", "0"], "--tp3-die needs"),
    (["--model", "QWEN38_27B", "--tp3-die", "0", "--tp3-from", "a", "b"], "--tp3-die needs"),
    (["--model", "QWEN38_27B_TP2", "--tp3-die", "0", "--tp3-from", "a", "b", "--blocks", "0:63"],
     "excludes --tp-emu-from and --blocks"),
    (["--model", "QWEN38_27B_TP2", "--tp3-die", "1", "--tp3-from", "a", "b", "--tp-emu-from", "c"],
     "--tp-emu-from needs"),
    (["--model", "QWEN38_27B_TP2", "--tp3-from", "a", "b"], "--tp3-from needs --tp3-die"),
])
def test_pack_model_tp3_refusals(tmp_path, args, msg):
    r = subprocess.run([sys.executable, os.path.join(HERE, "pack_model_fk33.py"),
                        str(tmp_path / "no.gguf"), str(tmp_path / "out")] + args,
                       capture_output=True, text=True)
    assert r.returncode != 0 and msg in r.stderr, r.stderr
    assert not (tmp_path / "out").exists()


def test_gen_layer_program_tp3_refuses_a_phase1_image(tmp_path):
    m = tmp_path / "manifest.json"
    m.write_text(json.dumps(dict(files=[], hbm=dict(model="QWEN38_27B_TP2", tp_emu=True))))
    with pytest.raises(SystemExit) as e:
        G.main(["--token", "--shape", "27b_tp2", "--tp-die", "0", "--manifest", str(m), "--no-a"])
    assert "needs a TP phase 3 die image" in str(e.value)
