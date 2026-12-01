"""hw/jc/card/test_census_b27.py -- plan 2026-11-23-b-lanes-nwide Task 18.

census_b27.tcl synthesises B's cells at generics written out by hand.  These tests pin
them: every shape and mover generic equals sim/elab_check_run.sh's s_nw27 row (the
elaborated 27B store), and the mover sizes equal rtl/llama_top.vhd's gb_real arithmetic
(BST_MANT_B = VH*DM*DM*2, BST_EXP_B = VH*DM, BST_CONV_B = (KC-1)*qkv*2, BST_CNST_B =
KC*qkv*2 + 512, qkv = 2*KH*DM + VH*DM) at the 27B shape.  Host only, no Vivado.
"""
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
TCL = os.path.join(HERE, "census_b27.tcl")
GENERICS = os.path.join(HERE, "b27_generics.tcl")


def _census():
    # Task 19: SHAPE/STORE/BLOCK moved out of census_b27.tcl into b27_generics.tcl, which
    # census_b27.tcl now sources; read the same regex off the file that now holds them.
    s = open(GENERICS).read()
    return dict(re.findall(r"-generic ([A-Z_]+)=([A-Za-z0-9]+)", s))


def _elab():
    s = open(os.path.join(REPO, "sim", "elab_check_run.sh")).read()
    m = re.search(r'^\s*s_nw27\)\s+echo "([^"]+)";;', s, re.M)
    assert m, "no s_nw27 row in sim/elab_check_run.sh"
    return dict(kv.split("=") for kv in m.group(1).split())


def test_census_matches_elab_row():
    c, e = _census(), _elab()
    shared = set(c) & set(e) - {"RECUR_LANES", "NWIDE"}
    assert len(shared) >= 16, sorted(shared)
    for k in sorted(shared):
        assert c[k] == e[k], (k, c[k], e[k])


def test_mover_sizes_are_gb_real_arithmetic():
    c = _census()
    kh, vh, dm, kc = (int(c[k]) for k in ("KEY_HEADS", "VAL_HEADS", "DIM", "KCONV"))
    qkv = 2 * kh * dm + vh * dm
    mant, exp, conv = vh * dm * dm * 2, vh * dm, (kc - 1) * qkv * 2
    assert int(c["MANT_BYTES"]) == mant
    assert int(c["EXP_BYTES"]) == exp
    assert int(c["CONV_BYTES"]) == conv
    assert int(c["LAYER_STRIDE"]) == mant + exp + conv
    assert int(c["CONST_STRIDE"]) == int(c["CONST_BYTES"]) == kc * qkv * 2 + 512


def test_site_filters_name_real_site_types():
    # MEASURED 2026-11-26 (Task 18, sites.tcl on the census checkpoint): the VU35P's 36 Kb
    # block RAM sites are SITE_TYPE RAMBFIFO36 (with RAMB181 / RAMBFIFO18 halves); the
    # filter `SITE_TYPE =~ RAMB36*` matched nothing and printed RAMB36 0 for every region.
    for name in ("census_b27.tcl", "census_b27_bsplit.tcl"):
        s = open(os.path.join(HERE, name)).read()
        assert "SITE_TYPE =~ RAMB36" not in s, name
        assert "SITE_TYPE == RAMBFIFO36" in s, name


def test_bsplit_census_top_is_the_levered_27b_b():
    s = open(os.path.join(HERE, "census", "gdn_bsplit_census.vhd")).read()
    assert "mk_shape(QWEN38_27B, 1)" in s
    for g in ("B_RECUR_LANES => 16", "B_NWIDE => true", "B_NB_ENG => NB_ENG",
              "B_SRC_REAL => true", "B_STATE_AXI => true", "B_CONST_HBM => true"):
        assert g in s, g
    # every gdn_bsplit port is a port of the census top: no constant inputs, no open outputs
    body = s.split("port map(")[1]
    assert "=> '0'" not in body and "=> '1'" not in body and "others" not in body
    assert "=> open" not in body
    rtl = open(os.path.join(REPO, "rtl", "gdn_bsplit.vhd")).read()
    ent = rtl.split("entity gdn_bsplit is")[1].split("end entity")[0].split("port(")[1]
    ports = re.findall(r"^\s*(\w+)\s*:\s*(?:in|out)\b", ent, re.M)
    assert len(ports) > 60, len(ports)
    for p in ports:
        assert re.search(r"\b%s => %s\b" % (p, p), body), p
