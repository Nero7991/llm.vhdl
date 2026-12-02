"""hbm.kv_ceiling (2026-12-02, plan docs/superpowers/plans/2026-12-02-jc-embedding-in-hbm.md
task 3): the embedding table at the top of die A's KV extent lowers the ceiling pl_open checks
the KV pair against. run_prompt opens the simulated card (CAP_ENG_KV_BASE, KV_MAXPOS 16384)
with a die-A manifest whose KV is sized for its own 8 attention layers.

    make -C server run_prompt && python3 -m pytest -q server/tests/test_kv_ceiling.py

NO HARDWARE. Scratch under ~/regress_scratch.
"""
import json, os, re, shutil, subprocess, tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.dirname(HERE)
RUN_PROMPT = os.path.join(SERVER, "run_prompt")
MAN_A = os.path.join(HERE, "fixtures", "jc27b_die_a_hbm.json")
MAXPOS = 16384
BPT8 = 8 * 2176                     # die A's 8 attention layers x kv_bytes_per_layer_per_token
NEW_MAN = "/mnt/storage/llama-models/qwen38-27b-card0-b0-32-ownpc-emb/manifest.json"


@pytest.fixture(scope="module", autouse=True)
def built():
    r = subprocess.run(["make", "-C", SERVER, "run_prompt"], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr


@pytest.fixture
def work():
    base = os.path.expanduser("~/regress_scratch")
    os.makedirs(base, exist_ok=True)
    d = tempfile.mkdtemp(prefix="kvc", dir=base)
    with open(os.path.join(d, "a.dtbl"), "w") as f:
        for k in range(4):
            for w in range(8):
                f.write("%016x\n" % (0x1000 * k + w + 1))
    with open(os.path.join(d, "a.rel"), "w") as f:
        for k in range(4):
            f.write(format(k + 1, "032b") + "\n")
    with open(os.path.join(d, "p.txt"), "w") as f:
        f.write("1 2 3\n")
    yield d
    shutil.rmtree(d, ignore_errors=True)


def manifest(d, **hbm):
    m = json.load(open(MAN_A))
    for k, v in hbm.items():
        if v is None:
            m["hbm"].pop(k, None)
        else:
            m["hbm"][k] = v
    p = os.path.join(d, "m.json")
    json.dump(m, open(p, "w"), indent=1)
    return p, m["hbm"]


def open_card(d, man):
    return subprocess.run([RUN_PROMPT, "--prompt", "p.txt", "--v2", "--seq-reset", "--dtbl", "a.dtbl",
                           "--rel", "a.rel", "--manifest", man, "--max-new", "2", "--stop", "-1",
                           "--ids-out", "x.ids", "--sim-kv-maxpos", str(MAXPOS)],
                          capture_output=True, text=True, timeout=120, cwd=d)


def kv_bases(stderr):
    m = re.search(r"KV base programmed: K 0x([0-9A-F]+) V 0x([0-9A-F]+)", stderr)
    return (int(m.group(1), 16), int(m.group(2), 16)) if m else None


def test_exact_fit_opens_and_lays_v_after_eight_layers(work):
    h = json.load(open(MAN_A))["hbm"]
    man, _ = manifest(work, kv_bytes_per_token=BPT8, kv_ceiling=h["kv_base"] + MAXPOS * BPT8)
    p = open_card(work, man)
    assert p.returncode == 0, p.stderr
    assert kv_bases(p.stderr) == (h["kv_base"], h["kv_base"] + MAXPOS * BPT8 // 2), p.stderr


def test_one_page_short_is_refused_and_names_the_ceiling(work):
    h = json.load(open(MAN_A))["hbm"]
    man, _ = manifest(work, kv_bytes_per_token=BPT8, kv_ceiling=h["kv_base"] + MAXPOS * BPT8 - 4096)
    p = open_card(work, man)
    assert p.returncode != 0, p.stderr
    assert "THE IMAGE CANNOT HOLD THIS CARD'S KV CACHE" in p.stderr, p.stderr
    assert "hbm.kv_ceiling" in p.stderr and "the embedding table" in p.stderr, p.stderr
    assert kv_bases(p.stderr) is None


def test_attribution_the_same_manifest_without_the_ceiling_opens(work):
    """The control for the refusal above: drop only kv_ceiling and the open succeeds, so the
    refusal is the ceiling's and not the 8-layer sizing's."""
    man, _ = manifest(work, kv_bytes_per_token=BPT8, kv_ceiling=None)
    p = open_card(work, man)
    assert p.returncode == 0, p.stderr
    assert kv_bases(p.stderr) is not None


@pytest.mark.parametrize("delta,why", [(+16, "not 4 KB aligned"), ("kv_base", "not above kv_base"),
                                       ("over", "above the GDN constant image")])
def test_parser_refuses_an_impossible_ceiling(work, delta, why):
    h = json.load(open(MAN_A))["hbm"]
    c = {"kv_base": h["kv_base"], "over": h["gdn_const_base"] + 4096}.get(delta)
    if c is None:
        c = h["kv_base"] + MAXPOS * BPT8 + delta
    man, _ = manifest(work, kv_bytes_per_token=BPT8, kv_ceiling=c)
    p = open_card(work, man)
    assert p.returncode != 0
    assert "hbm.kv_ceiling is " + why in p.stderr, p.stderr


@pytest.mark.skipif(not os.path.exists(NEW_MAN), reason="the -emb image is not on this host")
def test_the_emb_image_manifest_opens(work):
    m = json.load(open(NEW_MAN))
    h = m["hbm"]
    p = open_card(work, NEW_MAN)
    assert p.returncode == 0, p.stderr
    kb, vb = kv_bases(p.stderr)
    assert (kb, vb) == (h["kv_base"], h["kv_base"] + MAXPOS * h["kv_bytes_per_token"] // 2)
    assert vb + MAXPOS * h["kv_bytes_per_token"] // 2 <= h["kv_ceiling"] == \
        min(p["hbm_offset"] for p in h["emb_gather"]["pieces"] if p["hbm_offset"] >= kb)
