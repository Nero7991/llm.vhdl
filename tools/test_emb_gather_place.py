"""tools/test_emb_gather_place.py -- tools/emb_gather_place.py against the live die-A image
(read only) and its token program, with a mutant for every refusal (plan
docs/superpowers/plans/2026-12-02-jc-embedding-in-hbm.md task 1).

    python3 -m pytest -q tools/test_emb_gather_place.py

Skipped where the 27B image or programs are absent. Writes only under ~/regress_scratch.
NO HARDWARE.
"""
import copy, json, os, pathlib, random, shutil, sys, tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.join(HERE, "..", "hw", "fk33", "host")]
import emb_gather_place as P   # noqa: E402
import embed_gather as EG      # noqa: E402
import hbm_map as HM           # noqa: E402

MAN = "/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc/manifest.json"
MV4I = "/mnt/storage/llama-models/qwen38-27b-mv4i/token_embd.weight.mv4i"
PROG = "/mnt/storage/fk33_builds/jc_ajob_progs_2026-11-20b"
DTBL_A, DTBL_B = PROG + "/card0/token.dtbl", PROG + "/card1/token.dtbl"
pytestmark = pytest.mark.skipif(not all(os.path.exists(p) for p in (MAN, MV4I, DTBL_A, DTBL_B)),
                                reason="the 27B die-A image or programs are not on this host")


@pytest.fixture(scope="module")
def base():
    return json.load(open(MAN)), EG.PackedTensor(MV4I)


@pytest.fixture
def scratch():
    root = os.path.expanduser("~/regress_scratch"); os.makedirs(root, exist_ok=True)
    d = tempfile.mkdtemp(prefix="embplace", dir=root)
    yield pathlib.Path(d)
    shutil.rmtree(d, ignore_errors=True)


def plan(base, ords=None):
    mani, pt = base
    return P.plan(copy.deepcopy(mani), pt, P.attn_ordinals(DTBL_A) if ords is None else ords)


def test_the_live_programs_ordinals():
    """MEASURED: die A's C jobs carry 0..7, die B's 8..15 (global numbering)."""
    assert P.attn_ordinals(DTBL_A) == list(range(8))
    assert P.attn_ordinals(DTBL_B) == list(range(8, 16))


def test_placement_and_kv(base):
    m2, hdr = plan(base)
    h, g = m2["hbm"], m2["hbm"]["emb_gather"]
    assert h["kv_bytes_per_token"] == 17408 and h["kv_layers_used"] == 8
    assert h["kv_ceiling"] == min(p["hbm_offset"] for p in g["pieces"] if p["hbm_offset"] >= h["kv_base"])
    assert h["max_context_tokens"] == (h["kv_ceiling"] - h["kv_base"]) // 17408 >= h["card_c_maxpos"]
    assert all(p["hbm_offset"] % 4096 == 0 for p in g["pieces"]) and g["base"] % 4096 == 0
    assert "token_embd.weight" not in [d["name"] for d in m2["dropped_tensors"]]
    # the source manifest object was not touched
    assert "emb_gather" not in base[0]["hbm"] and base[0]["hbm"]["kv_bytes_per_token"] == 34816
    offs = P.check_header(hdr, 5120, 248320)
    assert [(g["base"] + o) % (1 << 33) for o in offs] == [p["hbm_offset"] for p in g["pieces"]]


def test_die_b_program_is_refused(base):
    with pytest.raises(P.PlaceError, match="not 0..n-1"):
        plan(base, P.attn_ordinals(DTBL_B))


def test_an_ordinal_gap_is_refused(base):
    with pytest.raises(P.PlaceError, match="not 0..n-1"):
        plan(base, [0, 1, 2, 3, 4, 5, 6, 8])


def test_too_few_ordinals_for_the_manifest_is_refused(base):
    with pytest.raises(P.PlaceError, match="attention ordinals, the manifest holds 8"):
        plan(base, list(range(7)))


def test_p3_catches_an_allocator_that_lands_on_the_kv(base, monkeypatch):
    real = P.place

    def bad(free, kv_lo, kv_hi, sizes):
        out = real(free, kv_lo, kv_hi, sizes)
        out[0] = kv_lo + 4096                       # inside the die's own KV
        return out
    monkeypatch.setattr(P, "place", bad)
    with pytest.raises(P.PlaceError, match="P3"):
        plan(base)


def test_p3_catches_two_pieces_on_one_address(base, monkeypatch):
    real = P.place

    def bad(free, kv_lo, kv_hi, sizes):
        out = real(free, kv_lo, kv_hi, sizes)
        out[1] = out[0]
        return out
    monkeypatch.setattr(P, "place", bad)
    with pytest.raises(P.PlaceError, match="P3"):
        plan(base)


def test_p2_catches_the_stack_line(base, monkeypatch):
    real = P.place

    def bad(free, kv_lo, kv_hi, sizes):
        out = real(free, kv_lo, kv_hi, sizes)
        out[0] = (1 << 32) - 4096
        return out
    monkeypatch.setattr(P, "place", bad)
    with pytest.raises(P.PlaceError, match="P2"):
        plan(base)


def test_p4_catches_a_header_that_does_not_land(base, monkeypatch):
    real = P.rewrite_header

    def bad(hdr, pt, b, addrs):
        a2 = list(addrs); a2[5] += 4096
        return real(hdr, pt, b, a2)
    monkeypatch.setattr(P, "rewrite_header", bad)
    with pytest.raises(P.PlaceError, match="P4"):
        plan(base)


def test_p1_refuses_a_header_embed_gather_would(base):
    _, hdr = plan(base)
    h = bytearray(hdr); h[0x1A] = 23                  # NPORTS_W
    with pytest.raises(P.PlaceError, match="P1"):
        P.check_header(bytes(h), 5120, 248320)
    h = bytearray(hdr); h[0x38 + 8 * 3] |= 0x40       # a 512-misaligned offset
    with pytest.raises(P.PlaceError, match="P1"):
        P.check_header(bytes(h), 5120, 248320)


def test_p6_refuses_a_ceiling_under_the_kv(base):
    mani, pt = base
    m = copy.deepcopy(mani)
    m["hbm"]["card_c_maxpos"] = 40000                  # more context than the extent leaves
    with pytest.raises(P.PlaceError, match="P6|no free range"):
        P.plan(m, pt, list(range(8)))


def _write(root, base):
    """The placed image in a scratch dir: symlinked table, the header, the manifest."""
    import fk33_load_weights as FLW
    m2, hdr = plan(base)
    d = root / "img"; d.mkdir()
    os.symlink(MV4I, d / "token_embd.weight.mv4i")
    (d / P.HDR_FILE).write_bytes(hdr)
    g = m2["hbm"]["emb_gather"]
    g["header_blake2b_128"] = P.blake(str(d / P.HDR_FILE)); g["table_blake2b_128"] = "x"
    return m2, str(d), [e for e in FLW.const_entries(m2) if e["kind"].startswith("emb")]


def test_p5_oracle_passes_on_the_placement(base, scratch):
    m2, d, ents = _write(scratch, base)
    pt = base[1]
    toks = P.boundary_rows(pt.tiles, pt.h.M) + random.Random(1).sample(range(pt.h.M), 64)
    assert P.oracle(P.HbmView(ents, d), m2["hbm"]["emb_gather"]["base"], pt, toks, False) == (len(toks), len(toks))


@pytest.mark.parametrize("mut", ["swap", "shift", "stride"])
def test_p5_oracle_has_teeth(base, scratch, mut, monkeypatch):
    """Two pages swapped in the loader's entries, one page loaded 4 KB off, and the decoder's row
    stride off by one beat: each must fail the oracle on the boundary rows."""
    m2, d, ents = _write(scratch, base)
    pt = base[1]
    t = ents[1]["pieces"]
    if mut == "swap":
        t[3]["hbm_offset"], t[4]["hbm_offset"] = t[4]["hbm_offset"], t[3]["hbm_offset"]
    elif mut == "shift":
        t[25]["hbm_offset"] += 4096
    else:
        real = P.rtl_row_raw
        monkeypatch.setattr(P, "rtl_row_raw",
                            lambda v, b, tok, offs, nb: _stride_mut(real, v, b, tok, offs, nb))
    with pytest.raises(P.PlaceError, match="P5|not inside one loaded extent"):
        P.oracle(P.HbmView(ents, d), m2["hbm"]["emb_gather"]["base"], pt,
                 P.boundary_rows(pt.tiles, pt.h.M), False)


def _stride_mut(real, view, base, tok, offs, nb):
    q, rr = divmod(tok, 48)
    o2 = list(offs)
    o2[rr // 2] += q * 32                                  # ROWB + 32: one beat per row group
    o2[24 + rr // 16] += q * 32
    return real(view, base, tok, o2, nb)


def test_hbm_map_accepts_only_a_declared_local_kv(base):
    m2, _ = plan(base)
    fails, notes = HM.check_arenas(m2)
    assert not fails and any("DIE-LOCAL" in n for n in notes), (fails, notes)
    m3 = copy.deepcopy(m2); m3["hbm"]["kv_ordinal_lo"] = 8
    assert any("kv_ordinal_lo" in f for f in HM.check_arenas(m3)[0])
    m4 = copy.deepcopy(m2); m4["hbm"]["kv_layers_used"] = 7
    assert any("kv_layers_used" in f for f in HM.check_arenas(m4)[0])
    m5 = copy.deepcopy(m2); del m5["hbm"]["kv_ordinal_lo"]     # undeclared: the shape's 34816 rules
    assert any("KV cache reservation" in f for f in HM.check_arenas(m5)[0])


def test_hbm_map_regions_cover_the_table_and_stay_disjoint(base):
    m2, _ = plan(base)
    rs = [r for r in HM.manifest_regions(m2) if r.owner == "emb_gather_place.py"]
    assert len(rs) == 28
    allr = sorted(HM.manifest_regions(m2), key=lambda r: r.base)
    for a, b in zip(allr, allr[1:]):
        assert a.end <= b.base, (a, b)


# ---- TP phase 1 own-PC die A image (2026-12-05, branch tpown) -------------------------------
# A TP image's C jobs carry ordinal 2g+h, one per HALF: die A's program has 16 (0..15) over its
# 8 attention blocks, at the half shape's 1088 B per ordinal per token, so the die-local KV is
# 16 x 1088 = 17408 B/token, the PP die A figure.  Counting `.attn_q.weight` files (the PP rule)
# finds 0 on a TP manifest and refused it (tp1 ledger 2026-12-05, EMBPLACE_FAIL on the TP image).
TP_MAN = "/mnt/storage/llama-models/qwen38-27b-tp2-ownpc-card0-b0-32/manifest.json"
TP_DTBL = "/mnt/storage/fk33_builds/scratch/tpown/prog/card0/token.dtbl"
tp_only = pytest.mark.skipif(not all(os.path.exists(p) for p in (TP_MAN, TP_DTBL)),
                             reason="the TP own-PC die A image or its program is not on this host")


@pytest.fixture(scope="module")
def tpbase():
    return json.load(open(TP_MAN)), EG.PackedTensor(MV4I)


def test_attn_ordinal_count_pp_and_tp(base):
    assert HM.attn_ordinal_count(base[0]) == 8


@tp_only
def test_tp_ordinals_and_count(tpbase):
    assert P.attn_ordinals(TP_DTBL) == list(range(16))
    assert HM.attn_ordinal_count(tpbase[0]) == 16


@tp_only
def test_tp_placement_sizes_the_kv_by_halves(tpbase):
    mani, pt = tpbase
    m2, _ = P.plan(copy.deepcopy(mani), pt, P.attn_ordinals(TP_DTBL))
    h = m2["hbm"]
    assert h["kv_layers_used"] == 16 and h["kv_bytes_per_layer_per_token"] == 1088
    assert h["kv_bytes_per_token"] == 17408
    assert h["max_context_tokens"] >= h["card_c_maxpos"]
    fails, notes = HM.check_arenas(m2)
    assert not fails and any("DIE-LOCAL: 16" in n for n in notes), (fails, notes)
    m3 = copy.deepcopy(m2); m3["hbm"]["kv_layers_used"] = 8     # a PP count on a TP image
    assert any("kv_layers_used" in f for f in HM.check_arenas(m3)[0])


@tp_only
def test_tp_program_with_pp_ordinals_is_refused(tpbase):
    mani, pt = tpbase
    with pytest.raises(P.PlaceError, match="attention ordinals, the manifest holds 16"):
        P.plan(copy.deepcopy(mani), pt, list(range(8)))


@tp_only
def test_tp_image_missing_a_half_is_refused(tpbase):
    mani, pt = tpbase
    m = copy.deepcopy(mani)
    m["files"] = [f for f in m["files"] if f.get("tensor") != "blk.3.attn_q.h1.weight"]
    with pytest.raises(P.PlaceError, match="blk.3 attn_q"):
        P.plan(m, pt, P.attn_ordinals(TP_DTBL))
    with pytest.raises(ValueError):
        HM.attn_ordinal_count(m)


@tp_only
def test_halves_on_a_manifest_without_tp_emu_are_refused(tpbase):
    m = copy.deepcopy(tpbase[0]); m["hbm"]["tp_emu"] = False
    with pytest.raises(ValueError, match="a PP image needs"):
        HM.attn_ordinal_count(m)
