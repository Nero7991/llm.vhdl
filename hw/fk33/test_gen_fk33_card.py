"""tools/gen_bd_wrapper.py --omit and hw/fk33/gen_fk33_card.py's B levers knobs
(plan 2026-11-23-b-lanes-nwide Task 16: R34 and R19).

Nothing here writes a committed file: the wrapper is rendered to tmp_path through
gen_fk33_card.render(), and the generator's refusals fire at import, before any write.
The two attribution controls run gen_fk33_card.py --check, which renders beside the
committed file as <out>.check and removes it.
"""
import os
import re
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
GEN = os.path.join(HERE, "gen_fk33_card.py")
WRAP = os.path.join(REPO, "tools", "gen_bd_wrapper.py")
# the card wrapper before Task 15 added b_aclk/b_bclk to fk33_llama_top (Task 5's regenerate)
PRE_SPLIT_REV = "16cc766b"


def _clean_env(**kv):
    env = {k: v for k, v in os.environ.items() if not k.startswith("FK33_")}
    env.update(kv)
    return env


def _render(tmp_path, name, extra_args=None, **kv):
    """gen_fk33_card's ARGS (as its environment makes them) through render(), to tmp."""
    out = str(tmp_path / name)
    code = ("import sys; sys.argv=['gen_fk33_card.py']; sys.path.insert(0, %r)\n"
            "import gen_fk33_card as g\n"
            # extra_args: drop these tokens, and an --omit that precedes a dropped one (2026-12-05:
            # the TP face adds other --omit pairs, which must stay)
            "drop = %r or []\n"
            "args = [a for i, a in enumerate(g.ARGS) if a not in drop and not (a == '--omit' and "
            "i + 1 < len(g.ARGS) and g.ARGS[i + 1] in drop)]\n"
            "t = g.render(%r, args)\n"
            "sys.exit(0 if t is not None else 1)\n"
            % (HERE, [x for x in (extra_args or []) if x != "--omit"], out))
    r = subprocess.run([sys.executable, "-c", code], cwd=REPO, env=_clean_env(**kv),
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    return open(out).read()


def _strip_stamp(text):
    """The wrapper without gen_fk33_card's GENSTAMP block (render() output has none)."""
    lines = text.split("\n")
    i = next(k for k, l in enumerate(lines) if l.startswith("-- GENSTAMP"))
    j = next(k for k in range(i, len(lines)) if lines[k] == "--")
    return "\n".join(lines[:i] + lines[j:])


def test_omit_drops_b_clocks_and_equals_the_pre_split_wrapper(tmp_path):
    """R34: with the B levers off the wrapper omits b_aclk and b_bclk, and equals the card
    wrapper from before Task 15 added them, byte for byte (outside the stamp)."""
    got = _render(tmp_path, "omit.vhd")
    assert not re.search(r"\bb_[ab]clk\b", got)
    old = subprocess.run(["git", "show", "%s:hw/fk33/rtl/fk33_card.vhd" % PRE_SPLIT_REV],
                         cwd=REPO, capture_output=True, text=True, check=True).stdout
    # modulo the image paths' repo prefix only (gen_fk33_card.HEXPATH_RE, its own --check
    # rule, R11; copied, so this test does not import the generator under pytest's env)
    hexpath = re.compile(r'"(/[^"]*?)(/hw/fk33/gen/[^"]*\.hex)"')
    assert hexpath.search(got)
    assert hexpath.sub(r'"@REPO@\2"', got) == hexpath.sub(r'"@REPO@\2"', _strip_stamp(old))


def test_without_omit_the_b_clocks_are_exported(tmp_path):
    """The control: the same ARGS without the two --omit pairs export both clocks, and
    that is the only difference (two ports, two port-map lines, the passthrough count)."""
    full = _render(tmp_path, "full.vhd", extra_args=["--omit", "b_aclk", "b_bclk"])
    omit = _render(tmp_path, "omit.vhd")
    assert re.search(r"^\s+b_aclk\s+: in\s+std_logic;$", full, re.M)
    a, b = full.split("\n"), omit.split("\n")
    extra = [l for l in a if l not in b]
    assert len(a) - len(b) == 4
    assert sorted(l.split()[0] for l in extra if "ports passed through" not in l) == \
        ["b_aclk", "b_aclk", "b_bclk", "b_bclk"]


@pytest.mark.parametrize("port,why", [("clk", "no default"), ("b_gnt", "not an input"),
                                      ("no_such_port", "no such port")])
def test_omit_refusals(tmp_path, port, why):
    """--omit refuses an input without a default, an output and an unknown name."""
    src = os.path.join(REPO, "rtl", "bc_port_grant.vhd")
    if port == "clk":
        src = os.path.join(REPO, "rtl", "fk33_llama_top.vhd")
        ent = "fk33_llama_top"
    else:
        ent = "bc_port_grant"
    r = subprocess.run([sys.executable, WRAP, "--src", src, "--entity", ent,
                        "--out", str(tmp_path / "x.vhd"), "--omit", port],
                       cwd=REPO, capture_output=True, text=True)
    assert r.returncode != 0
    assert ("GEN_BD_WRAPPER_FAIL --omit %s:" % port) in r.stdout + r.stderr
    assert why in r.stdout + r.stderr
    assert not os.path.exists(str(tmp_path / "x.vhd"))


def test_b_levers_bind_the_split_and_one_engine_by_default(tmp_path):
    t = _render(tmp_path, "lv.vhd", FK33_B_LEVERS="1", FK33_MODEL="QWEN38_27B")
    for g in ("B_RECUR_LANES", "B_NWIDE", "B_CLK_SPLIT", "B_NB_ENG"):
        assert re.search(r"^\s+%s\s+=> " % g, t, re.M), g
    assert re.search(r"^\s+B_CLK_SPLIT\s+=> true", t, re.M)
    assert re.search(r"^\s+B_NB_ENG\s+=> 1\b", t, re.M)
    assert re.search(r"^\s+b_aclk\s+: in\s+std_logic;$", t, re.M)
    t3 = _render(tmp_path, "lv3.vhd", FK33_B_LEVERS="1", FK33_B_NB_ENG="3",
                 FK33_MODEL="QWEN38_27B")
    assert re.search(r"^\s+B_NB_ENG\s+=> 3\b", t3, re.M)


def _gen(*args, **kv):
    return subprocess.run([sys.executable, GEN] + list(args), cwd=REPO,
                          env=_clean_env(**kv), capture_output=True, text=True)


@pytest.mark.parametrize("kv", [
    dict(FK33_B_LEVERS="1", FK33_B_NB_ENG="2", FK33_MODEL="QWEN38_27B"),   # 48/2 = 24, not 16k
    dict(FK33_B_LEVERS="1", FK33_B_NB_ENG="3"),                            # 9B: 32 mod 3
    dict(FK33_B_LEVERS="1", FK33_B_NB_ENG="0"),
    dict(FK33_B_NB_ENG="1"),                                               # without the levers
], ids=["2_at_27b", "3_at_9b", "0", "no_levers"])
def test_b_nb_eng_teeth(kv):
    """R19, the generator's own refusal: a bad engine count dies before any file is
    rendered (no FK33_CARD_CHECK line: the refusal is at import)."""
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0, out
    assert "FK33_B_NB_ENG" in out and "FK33_CARD_CHECK" not in out, out


@pytest.mark.parametrize("kv", [
    dict(FK33_B_LEVERS="1", FK33_B_NB_ENG="3", FK33_MODEL="QWEN38_27B"),
    dict(FK33_B_LEVERS="1"),                                               # 9B, unset = 1
], ids=["3_at_27b", "unset_at_9b"])
def test_b_nb_eng_attribution_controls(kv):
    """The controls: a legal count renders (--check compares, STALE against the committed
    levers-off file, which is the point: it got as far as rendering)."""
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out
    assert "refused" not in out, out


# ---- spec 2026-12-01-jc-swiglu-wide-design section 2 item 1: FK33_SWG_LEVERS -------------
# The card wrapper as gen_fk33_card.one() writes it (render, then the GENSTAMP block), with the
# image paths' repo prefix canonicalised (its own --check rule), hashed.  `extra` is inserted
# after SWG_REAL=true in ARGS: the teeth use it to plant a generic in a levers-off render.
_STAMPED = r'''
import hashlib, os, sys, tempfile
sys.argv = ["gen_fk33_card.py"]
sys.path.insert(0, %(here)r); sys.path.insert(0, os.path.join(%(repo)r, "tools"))
import gen_fk33_card as g, genstamp
args = list(g.ARGS)
extra = %(extra)r
if extra:
    i = args.index("SWG_REAL=true")
    args[i + 1:i + 1] = extra
t = g.render(os.path.join(tempfile.mkdtemp(dir=%(tmp)r), "c.vhd"), args)
t = genstamp.insert_after(t, "DO NOT HAND-EDIT",
                          genstamp.stamp(g.stamp_cmd(g.STAMP_INPUTS), g.STAMP_INPUTS, comment="--"))
t = g._canon_hexpaths(t)[0]
open(os.path.join(%(tmp)r, "out.vhd"), "w").write(t)
print(hashlib.sha256(t.encode()).hexdigest()[:16])
'''

_JC27 = dict(FK33_MODEL="QWEN38_27B", FK33_C_KV_BLOCK="16", FK33_C_MAXPOS="16384")
_JC27_AB = dict(_JC27, FK33_A_LEVERS="1", FK33_B_LEVERS="1", FK33_B_NB_ENG="1")
# sha256[:16] of the stamped wrapper, taken from the generator BEFORE this change (35a8ed5f /
# fafbdbf2's gen_fk33_card.py, the same helper): FK33_SWG_LEVERS unset must not move a byte.
_SWG_OFF_SHA = {"plain": ("d50b01c899d6fbee", {}),
                "jc27": ("4743685af9f409f9", _JC27),
                "jc27_ab": ("2f7c7d5ddda2a13f", _JC27_AB)}


def _stamped(tmp_path, extra=None, **kv):
    code = _STAMPED % dict(here=HERE, repo=REPO, tmp=str(tmp_path), extra=extra or [])
    r = subprocess.run([sys.executable, "-c", code], cwd=REPO, env=_clean_env(**kv),
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout.strip(), open(str(tmp_path / "out.vhd")).read()


@pytest.mark.parametrize("name", sorted(_SWG_OFF_SHA))
def test_swg_levers_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _SWG_OFF_SHA[name]
    got, text = _stamped(tmp_path, **kv)
    assert got == want, name
    assert "SWG_WIDE" not in text and "FK33_SWG_LEVERS" not in text


def test_swg_levers_off_identity_teeth_one_planted_generic_moves_the_hash(tmp_path):
    # attribution control: a levers-off render that bound SWG_WIDE alone fails the pin
    got, text = _stamped(tmp_path, extra=["--generic", "SWG_WIDE=true"], **_JC27_AB)
    assert got != _SWG_OFF_SHA["jc27_ab"][0]
    assert re.search(r"^\s+SWG_WIDE\s+=> true,$", text, re.M)


def test_swg_levers_on_binds_wide_and_8_lanes_and_stamps_only_then(tmp_path):
    (tmp_path / "on").mkdir()
    got, on = _stamped(tmp_path / "on", **dict(_JC27_AB, FK33_SWG_LEVERS="1"))
    _, off = _stamped(tmp_path, **_JC27_AB)
    assert got != _SWG_OFF_SHA["jc27_ab"][0]
    assert re.search(r"^\s+SWG_WIDE\s+=> true,$", on, re.M)
    assert re.search(r"^\s+SWG_LANES\s+=> 8,$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_SWG_LEVERS\s*=\s*1$", on, re.M)
    # the whole difference: two generic lines, the stamp row, and the stamp's command line
    a, b = off.split("\n"), on.split("\n")
    added = [l for l in b if l not in a]
    removed = [l for l in a if l not in b]
    assert len(added) == 4 and len(removed) == 1, (added, removed)
    assert sum("SWG_WIDE" in l for l in added) == 1 and sum("SWG_LANES" in l for l in added) == 1
    assert any("FK33_SWG_LEVERS=1" in l and "gen_fk33_card.py" in l for l in added)
    assert "gen_fk33_card.py" in removed[0] and "FK33_SWG_LEVERS" not in removed[0]


@pytest.mark.parametrize("kv,msg", [
    (dict(FK33_SWG_LEVERS="1"), "FK33_SWG_LEVERS=1 needs FK33_B_LEVERS=1"),
    (dict(_JC27, FK33_SWG_LEVERS="1"), "FK33_SWG_LEVERS=1 needs FK33_B_LEVERS=1"),
    (dict(FK33_B_LEVERS="1", FK33_SWG_LEVERS="2"), "FK33_SWG_LEVERS must be unset or 1"),
], ids=["alone_9b", "alone_27b", "value_2"])
def test_swg_levers_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out


def test_swg_levers_attribution_control_renders(tmp_path):
    # the control: with B's levers it renders (STALE against the committed levers-off file)
    r = _gen("--check", **dict(_JC27_AB, FK33_SWG_LEVERS="1"))
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out


# ---- spec 2026-12-02-jc-norm-wide-design section 2 item 7: FK33_NORM_LEVERS -------------
# The norm lever sits on top of the SwiGLU lever.  Levers-off pins: the four renders above
# plus the JC card with A, B and SwiGLU levers, all with FK33_NORM_LEVERS unset, hashed from
# the generator BEFORE this change (cf1eacfc's gen_fk33_card.py, the same helper, MEASURED
# 2026-12-02: plain d50b01c899d6fbee reproduced, jc27_abs d0e3dad6deee75ec).
_JC27_ABS = dict(_JC27_AB, FK33_SWG_LEVERS="1")
_NORM_OFF_SHA = dict(_SWG_OFF_SHA, jc27_abs=("d0e3dad6deee75ec", _JC27_ABS))


def _stamped_norm(tmp_path, extra=None, **kv):
    """_stamped, with `extra` planted after NORM_HBM=true (the norm lever's own site)."""
    code = (_STAMPED % dict(here=HERE, repo=REPO, tmp=str(tmp_path), extra=extra or [])
            ).replace('args.index("SWG_REAL=true")', 'args.index("NORM_HBM=true")')
    r = subprocess.run([sys.executable, "-c", code], cwd=REPO, env=_clean_env(**kv),
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout.strip().split("\n")[-1], open(str(tmp_path / "out.vhd")).read()


@pytest.mark.parametrize("name", sorted(_NORM_OFF_SHA))
def test_norm_levers_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _NORM_OFF_SHA[name]
    got, text = _stamped_norm(tmp_path, **kv)
    assert got == want, name
    assert "NORM_WIDE" not in text and "FK33_NORM_LEVERS" not in text


def test_norm_levers_off_identity_teeth_one_planted_generic_moves_the_hash(tmp_path):
    # attribution control: a levers-off render that bound NORM_WIDE alone fails the pin
    got, text = _stamped_norm(tmp_path, extra=["--generic", "NORM_WIDE=true"], **_JC27_ABS)
    assert got != _NORM_OFF_SHA["jc27_abs"][0]
    assert re.search(r"^\s+NORM_WIDE\s+=> true,$", text, re.M)


def test_norm_levers_on_binds_wide_and_8_lanes_and_stamps_only_then(tmp_path):
    (tmp_path / "on").mkdir()
    got, on = _stamped_norm(tmp_path / "on", **dict(_JC27_ABS, FK33_NORM_LEVERS="1"))
    _, off = _stamped_norm(tmp_path, **_JC27_ABS)
    assert got != _NORM_OFF_SHA["jc27_abs"][0]
    assert re.search(r"^\s+NORM_WIDE\s+=> true,$", on, re.M)
    assert re.search(r"^\s+NORM_LANES\s+=> 8,$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_NORM_LEVERS\s*=\s*1$", on, re.M)
    # the whole difference: two generic lines; everything else is the GENSTAMP comment block
    # (the row, the reproduce line, and the stamp's column realigned to the longer name)
    a, b = off.split("\n"), on.split("\n")
    added = [l for l in b if l not in a]
    removed = [l for l in a if l not in b]
    code_added = [l for l in added if not l.startswith("--")]
    assert [l for l in removed if not l.startswith("--")] == [], removed
    assert len(code_added) == 2, code_added
    assert sum("NORM_WIDE" in l for l in code_added) == 1
    assert sum("NORM_LANES" in l for l in code_added) == 1
    assert any("FK33_NORM_LEVERS=1" in l for l in added)


@pytest.mark.parametrize("kv,msg", [
    (dict(FK33_NORM_LEVERS="1"), "FK33_NORM_LEVERS=1 needs FK33_SWG_LEVERS=1"),
    (dict(_JC27_AB, FK33_NORM_LEVERS="1"), "FK33_NORM_LEVERS=1 needs FK33_SWG_LEVERS=1"),
    (dict(_JC27_ABS, FK33_NORM_LEVERS="2"), "FK33_NORM_LEVERS must be unset or 1"),
], ids=["alone_9b", "without_swg", "value_2"])
def test_norm_levers_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out


def test_norm_levers_attribution_control_renders():
    # the control: on top of the SwiGLU lever it renders (STALE against the committed file)
    r = _gen("--check", **dict(_JC27_ABS, FK33_NORM_LEVERS="1"))
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out


# ---- plan 2026-12-02-jc-n1-levers Task 13: FK33_BW_LEVERS / FK33_CW_LEVERS -----------------
# Each lever sits on top of the norm lever.  Levers-off pins: every render above plus the JC
# card with A, B, SwiGLU and norm levers, all with both N1 knobs unset, hashed from the
# generator BEFORE this change (e7e1fc7e's gen_fk33_card.py, the merge base of branch n1, the
# same helper; MEASURED 2026-12-02: jc27_absn below, and the five above reproduced).
_JC27_ABSN = dict(_JC27_ABS, FK33_NORM_LEVERS="1")
_N1_OFF_SHA = dict(_NORM_OFF_SHA, jc27_absn=("39b329b9c4269fa7", _JC27_ABSN))
_N1 = {"bw": ("FK33_BW_LEVERS", "B_GRP_WIDE", "B_CONST_HBM=true"),
       "cw": ("FK33_CW_LEVERS", "C_GRP_WIDE", "C_REAL=true")}


def _stamped_at(tmp_path, site, extra=None, **kv):
    """_stamped, with `extra` planted after `site` in ARGS."""
    code = (_STAMPED % dict(here=HERE, repo=REPO, tmp=str(tmp_path), extra=extra or [])
            ).replace('args.index("SWG_REAL=true")', 'args.index(%r)' % site)
    r = subprocess.run([sys.executable, "-c", code], cwd=REPO, env=_clean_env(**kv),
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout.strip().split("\n")[-1], open(str(tmp_path / "out.vhd")).read()


@pytest.mark.parametrize("name", sorted(_N1_OFF_SHA))
def test_n1_levers_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _N1_OFF_SHA[name]
    got, text = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got == want, name
    for lv in _N1.values():
        assert lv[0] not in text and lv[1] not in text


@pytest.mark.parametrize("lv", sorted(_N1))
def test_n1_levers_off_identity_teeth_one_planted_generic_moves_the_hash(tmp_path, lv):
    # attribution control: a levers-off render that bound the generic alone fails the pin
    env, gen, site = _N1[lv]
    got, text = _stamped_at(tmp_path, site, extra=["--generic", gen + "=true"], **_JC27_ABSN)
    assert got != _N1_OFF_SHA["jc27_absn"][0]
    assert re.search(r"^\s+%s\s+=> true,$" % gen, text, re.M)


@pytest.mark.parametrize("lv", sorted(_N1))
def test_n1_lever_on_binds_its_generic_and_stamps_only_then(tmp_path, lv):
    env, gen, site = _N1[lv]
    (tmp_path / "on").mkdir()
    got, on = _stamped_at(tmp_path / "on", site, **dict(_JC27_ABSN, **{env: "1"}))
    _, off = _stamped_at(tmp_path, site, **_JC27_ABSN)
    assert got != _N1_OFF_SHA["jc27_absn"][0]
    assert re.search(r"^\s+%s\s+=> true,$" % gen, on, re.M)
    assert re.search(r"^--\s+env\s+%s\s*=\s*1$" % env, on, re.M)
    a, b = off.split("\n"), on.split("\n")
    added = [l for l in b if l not in a]
    removed = [l for l in a if l not in b]
    code_added = [l for l in added if not l.startswith("--")]
    assert [l for l in removed if not l.startswith("--")] == [], removed
    assert len(code_added) == 1 and gen in code_added[0], code_added
    other = [v for k, v in _N1.items() if k != lv][0]
    assert other[1] not in on and other[0] not in on


def test_n1_levers_both_on_bind_both(tmp_path):
    got, on = _stamped_at(tmp_path, "SWG_REAL=true",
                          **dict(_JC27_ABSN, FK33_BW_LEVERS="1", FK33_CW_LEVERS="1"))
    for env, gen, _ in _N1.values():
        assert re.search(r"^\s+%s\s+=> true,$" % gen, on, re.M)
        assert re.search(r"^--\s+env\s+%s\s*=\s*1$" % env, on, re.M)


@pytest.mark.parametrize("kv,msg", [
    (dict(FK33_BW_LEVERS="1"), "FK33_BW_LEVERS=1 needs FK33_NORM_LEVERS=1"),
    (dict(_JC27_ABS, FK33_BW_LEVERS="1"), "FK33_BW_LEVERS=1 needs FK33_NORM_LEVERS=1"),
    (dict(_JC27_ABSN, FK33_BW_LEVERS="2"), "FK33_BW_LEVERS must be unset or 1"),
    (dict(FK33_CW_LEVERS="1"), "FK33_CW_LEVERS=1 needs FK33_NORM_LEVERS=1"),
    (dict(_JC27_ABS, FK33_CW_LEVERS="1"), "FK33_CW_LEVERS=1 needs FK33_NORM_LEVERS=1"),
    (dict(_JC27_ABSN, FK33_CW_LEVERS="yes"), "FK33_CW_LEVERS must be unset or 1"),
], ids=["bw_alone", "bw_without_norm", "bw_value_2", "cw_alone", "cw_without_norm",
        "cw_value_yes"])
def test_n1_levers_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out


def test_n1_levers_attribution_control_renders():
    # the control: on top of the norm lever both render (STALE against the committed file)
    r = _gen("--check", **dict(_JC27_ABSN, FK33_BW_LEVERS="1", FK33_CW_LEVERS="1"))
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out


# ---- plan 2026-12-02-jc-n2-b-movers Task 9: FK33_BG_LEVERS ----------------------------------
# The N2 lever sits on top of the norm lever (the N1 card).  Levers-off pins: every N1 render
# above plus the N1 card itself (A, B, SwiGLU, norm, B wide and C wide), all with FK33_BG_LEVERS
# unset, hashed from the generator BEFORE this change (n2's base eca7c473 = n1's
# gen_fk33_card.py, the same helper; MEASURED 2026-12-02: jc27_absn_bc 976a68b0c0f53aa0, and
# jc27_absn reproduced 39b329b9c4269fa7).
_JC27_ABSN_BC = dict(_JC27_ABSN, FK33_BW_LEVERS="1", FK33_CW_LEVERS="1")
_N2_OFF_SHA = dict(_N1_OFF_SHA, jc27_absn_bc=("976a68b0c0f53aa0", _JC27_ABSN_BC))


@pytest.mark.parametrize("name", sorted(_N2_OFF_SHA))
def test_n2_lever_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _N2_OFF_SHA[name]
    got, text = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got == want, name
    assert "B_BG_MOVE" not in text and "FK33_BG_LEVERS" not in text


def test_n2_lever_off_identity_teeth_one_planted_generic_moves_the_hash(tmp_path):
    # attribution control: a levers-off render that bound B_BG_MOVE alone fails the pin
    got, text = _stamped_at(tmp_path, "B_GRP_WIDE=true", extra=["--generic", "B_BG_MOVE=true"],
                            **_JC27_ABSN_BC)
    assert got != _N2_OFF_SHA["jc27_absn_bc"][0]
    assert re.search(r"^\s+B_BG_MOVE\s+=> true,$", text, re.M)


@pytest.mark.parametrize("base", ["absn", "absn_bc"])
def test_n2_lever_on_binds_its_generic_and_stamps_only_then(tmp_path, base):
    kv0 = _JC27_ABSN if base == "absn" else _JC27_ABSN_BC
    (tmp_path / "on").mkdir()
    got, on = _stamped_at(tmp_path / "on", "SWG_REAL=true", **dict(kv0, FK33_BG_LEVERS="1"))
    _, off = _stamped_at(tmp_path, "SWG_REAL=true", **kv0)
    assert re.search(r"^\s+B_BG_MOVE\s+=> true,$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_BG_LEVERS\s*=\s*1$", on, re.M)
    a, b = off.split("\n"), on.split("\n")
    added = [l for l in b if l not in a]
    removed = [l for l in a if l not in b]
    code_added = [l for l in added if not l.startswith("--")]
    assert [l for l in removed if not l.startswith("--")] == [], removed
    assert len(code_added) == 1 and "B_BG_MOVE" in code_added[0], code_added


@pytest.mark.parametrize("kv,msg", [
    (dict(FK33_BG_LEVERS="1"), "FK33_BG_LEVERS=1 needs FK33_NORM_LEVERS=1"),
    (dict(_JC27_ABS, FK33_BG_LEVERS="1"), "FK33_BG_LEVERS=1 needs FK33_NORM_LEVERS=1"),
    (dict(_JC27_ABSN, FK33_BG_LEVERS="0"), "FK33_BG_LEVERS must be unset or 1"),
], ids=["alone", "without_norm", "value_0"])
def test_n2_lever_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out


def test_n2_lever_attribution_control_renders():
    # the control: on top of the N1 card it renders (STALE against the committed file)
    r = _gen("--check", **dict(_JC27_ABSN_BC, FK33_BG_LEVERS="1"))
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out


# ---- plan 2026-12-03-jc-tp-phase1 Task 11: FK33_TP_LEVERS ------------------------------------
# The TP phase 1 lever sits on top of the N2 card at the TP die's half shape.  Levers-off pins:
# every N2 render above plus the N2 card itself (N1 card + FK33_BG_LEVERS=1), all with
# FK33_TP_LEVERS unset, hashed from the generator BEFORE this change (tp1's base 568de9bb, in a
# detached worktree of that commit, through its own helper; MEASURED 2026-12-03:
# jc27_n2on 1aa4b336c3d6f538).
_JC27_N2ON = dict(_JC27_ABSN_BC, FK33_BG_LEVERS="1")
_TP_OFF_SHA = dict(_N2_OFF_SHA, jc27_n2on=("1aa4b336c3d6f538", _JC27_N2ON))
_JC27_TP = dict(_JC27_N2ON, FK33_TP_LEVERS="1", FK33_MODEL="QWEN38_27B_TP2")


@pytest.mark.parametrize("name", sorted(_TP_OFF_SHA))
def test_tp_lever_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _TP_OFF_SHA[name]
    got, text = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got == want, name
    assert "TP_RES3" not in text and "TP_EMU" not in text and "FK33_TP_LEVERS" not in text


def test_tp_lever_off_identity_teeth_one_planted_generic_moves_the_hash(tmp_path):
    # attribution control: a levers-off render that bound TP_RES3 alone fails the pin
    got, text = _stamped_at(tmp_path, "B_BG_MOVE=true", extra=["--generic", "TP_RES3=true"],
                            **_JC27_N2ON)
    assert got != _TP_OFF_SHA["jc27_n2on"][0]
    assert re.search(r"^\s+TP_RES3\s+=> true,$", text, re.M)


def test_tp_lever_on_binds_both_generics_at_the_half_shape_and_stamps_only_then(tmp_path):
    (tmp_path / "on").mkdir()
    _, on = _stamped_at(tmp_path / "on", "SWG_REAL=true", **_JC27_TP)
    assert re.search(r"^\s+TP_RES3\s+=> true,$", on, re.M)
    assert re.search(r"^\s+TP_EMU\s+=> true,$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_TP_LEVERS\s*=\s*1$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_MODEL\s*=\s*QWEN38_27B_TP2$", on, re.M)
    # the half shape's region size reaches the wrapper (REGMAX 8704 for QWEN38_27B_TP2)
    _, off = _stamped_at(tmp_path, "SWG_REAL=true", **_JC27_N2ON)
    assert off != on
    # 2026-12-05: the TP program's 612 A jobs per token (A_N_JOBS, default 311), lever on only
    assert re.search(r"^\s+A_N_JOBS\s+=> 612,$", on, re.M), "A_N_JOBS 612 not bound"
    assert not re.search(r"^\s+A_N_JOBS\s+=>", off, re.M), "A_N_JOBS bound with the lever off"


@pytest.mark.parametrize("kv,msg", [
    (dict(FK33_TP_LEVERS="1"), "FK33_TP_LEVERS=1 needs FK33_BG_LEVERS=1"),
    (dict(_JC27_ABSN_BC, FK33_TP_LEVERS="1", FK33_MODEL="QWEN38_27B_TP2"),
     "FK33_TP_LEVERS=1 needs FK33_BG_LEVERS=1"),
    (dict(_JC27_N2ON, FK33_TP_LEVERS="1"), "FK33_TP_LEVERS=1 needs FK33_MODEL=QWEN38_27B_TP2"),
    (dict(_JC27_N2ON, FK33_MODEL="QWEN38_27B_TP2"),
     "FK33_MODEL=QWEN38_27B_TP2 without FK33_TP_LEVERS=1"),
    (dict(_JC27_N2ON, FK33_TP_LEVERS="0"), "FK33_TP_LEVERS must be unset or 1"),
], ids=["alone", "without_bg", "whole_model", "half_model_without_lever", "value_0"])
def test_tp_lever_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out


def test_tp_lever_attribution_control_renders():
    r = _gen("--check", **_JC27_TP)
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out


# ---- plan 2026-12-05-jc-tp-phase3 Task 7: FK33_TP_LINK ----------------------------------------
# The phase 3 lever sits on top of FK33_TP_LEVERS (the half shape).  Identity pins: every TP-off
# render above plus the TP phase 1 card itself (FK33_TP_LEVERS=1, FK33_TP_LINK unset), hashed from
# the generator BEFORE this change (tp1 efcabcaf, a detached worktree of that commit, through its
# own helper; MEASURED 2026-12-05: jc27_tp 64930de9394fc6df).
_TPL_OFF_SHA = dict(_TP_OFF_SHA, jc27_tp=("64930de9394fc6df", _JC27_TP))
_JC27_TPL = dict(_JC27_TP, FK33_TP_LINK="1")


@pytest.mark.parametrize("name", sorted(_TPL_OFF_SHA))
def test_tp_link_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _TPL_OFF_SHA[name]
    got, text = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got == want, name
    assert "TP_LINK" not in text and "tpl_" not in text and "tp_tx_" not in text


def test_tp_link_off_identity_teeth_one_planted_generic_moves_the_hash(tmp_path):
    # attribution control: the phase 1 render with TP_LINK planted fails the jc27_tp pin
    got, text = _stamped_at(tmp_path, "TP_RES3=true", extra=["--generic", "TP_LINK=true"],
                            **_JC27_TP)
    assert got != _TPL_OFF_SHA["jc27_tp"][0]
    assert re.search(r"^\s+TP_LINK\s+=> true,$", text, re.M)


def test_tp_link_on_binds_tp_link_instead_of_tp_emu_and_stamps_only_then(tmp_path):
    (tmp_path / "on").mkdir()
    _, on = _stamped_at(tmp_path / "on", "SWG_REAL=true", **_JC27_TPL)
    _, off = _stamped_at(tmp_path, "SWG_REAL=true", **_JC27_TP)
    assert re.search(r"^\s+TP_LINK\s+=> true,$", on, re.M)
    assert re.search(r"^\s+TP_RES3\s+=> true,$", on, re.M)
    assert not re.search(r"^\s+TP_EMU\s+=>", on, re.M), "TP_EMU bound under TP_LINK"
    assert re.search(r"^\s+A_N_JOBS\s+=> 612,$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_TP_LINK\s*=\s*1$", on, re.M)
    assert not re.search(r"FK33_TP_LINK", off)


@pytest.mark.parametrize("kv,msg", [
    (dict(FK33_TP_LINK="1"), "FK33_TP_LINK=1 needs FK33_TP_LEVERS=1"),
    (dict(_JC27_N2ON, FK33_TP_LINK="1"), "FK33_TP_LINK=1 needs FK33_TP_LEVERS=1"),
    (dict(_JC27_TP, FK33_TP_LINK="0"), "FK33_TP_LINK must be unset or 1"),
], ids=["alone", "without_tp_levers", "value_0"])
def test_tp_link_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out


def test_tp_link_attribution_control_renders():
    r = _gen("--check", **_JC27_TPL)
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out


# the TP face (Task 7): exported only under FK33_TP_LINK, at the widths rtl/jc_tp_top.vhd takes
_FACE_W = {"tp_tx_gaddr": 11, "tp_tx_be": 8, "tp_tx_data": 128, "tp_tx_exp": 16, "tpl_rxm_wa": 16,
           "tpl_rxm_wd": 128, "tpl_rx_set": 2, "tpl_rx_free": 2, "tpl_tx_free": 2, "tpl_ax_exp": 16,
           "tpl_ax_rx_exp": 16}


def test_tp_link_wrapper_exports_the_36_face_ports_at_jc_tp_tops_widths(tmp_path):
    _, on = _stamped_at(tmp_path, "SWG_REAL=true", **_JC27_TPL)
    face = re.findall(r"^\s+((?:tp_tx_\w+)|err_tp|(?:tpl_\w+))\s+:\s+(in|out)\s+(\S.*);$", on, re.M)
    assert len(face) == 36, face
    for n, d, ty in face:
        m = re.search(r"\((\d+) downto 0\)", ty)
        w = int(m.group(1)) + 1 if m else 1
        if n in _FACE_W:
            assert w == _FACE_W[n], (n, ty)
        elif n.endswith(("_key", "_rcrc", "_val", "_idx", "row_base", "_set_exp")):
            assert w == 32, (n, ty)
        else:
            assert w == 1, (n, ty)
    jct = open(os.path.join(REPO, "rtl", "jc_tp_top.vhd")).read()
    for n, d, ty in face:
        # the cell takes each face port in the opposite direction
        assert re.search(r"^\s+%s\s*:\s*%s\b" % (n, "in" if d == "out" else "out"), jct, re.M), n
    assert re.search(r"GADDR_W\s*:\s*positive\s*:=\s*11;", jct)


@pytest.mark.parametrize("port,why", [("tpl_rxm_we", "not an output"), ("nosuch", "no such port")])
def test_omit_out_refusals(tmp_path, port, why):
    r = subprocess.run([sys.executable, WRAP, "--src", os.path.join(REPO, "rtl", "fk33_llama_top.vhd"),
                        "--entity", "fk33_llama_top", "--out", str(tmp_path / "x.vhd"),
                        "--omit-out", port], cwd=REPO, capture_output=True, text=True)
    assert r.returncode != 0 and "GEN_BD_WRAPPER_FAIL --omit-out %s" % port in r.stdout + r.stderr
    assert why in r.stdout + r.stderr


# ---- 2026-12-08 (c-levers): FK33_C_LEVERS ---------------------------------------------------
# C's own generics, independent of every other lever.  Identity pins: every TP_LINK-off render
# above plus the TP phase 3 card itself (jccard_tp3h's FK33_* set), hashed from the generator
# BEFORE this change (HEAD 971c9d4e's gen_fk33_card.py through the same helper; MEASURED
# 2026-12-08: jc27_tpl 10e5add91cab2c72, and it is unchanged after).
_C_OFF_SHA = dict(_TPL_OFF_SHA, jc27_tpl=("10e5add91cab2c72", _JC27_TPL))
_C_GENS = [("C_SWEEP_PIPE", "true"), ("C_SCORE_EARLY", "false"), ("C_SCORE_HDR_TREE", "1"),
           ("C_DBG_WIN", "true")]


@pytest.mark.parametrize("name", sorted(_C_OFF_SHA))
def test_c_levers_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _C_OFF_SHA[name]
    got, text = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got == want, name
    assert "FK33_C_LEVERS" not in text
    for g, _ in _C_GENS:
        assert not re.search(r"^\s+%s\s+=>" % g, text, re.M), g


def test_c_levers_off_identity_teeth_one_planted_generic_moves_the_hash(tmp_path):
    # attribution control: the tp3 render with ONE of the four planted fails the jc27_tpl pin
    got, text = _stamped_at(tmp_path, "C_REAL=true", extra=["--generic", "C_SCORE_HDR_TREE=1"],
                            **_JC27_TPL)
    assert got != _C_OFF_SHA["jc27_tpl"][0]
    assert re.search(r"^\s+C_SCORE_HDR_TREE\s+=> 1,$", text, re.M)


@pytest.mark.parametrize("base", ["jc27_tpl", "plain"])
def test_c_levers_on_bind_the_four_generics_and_stamp_only_then(tmp_path, base):
    kv = _C_OFF_SHA[base][1]
    (tmp_path / "on").mkdir()
    got, on = _stamped_at(tmp_path / "on", "SWG_REAL=true", **dict(kv, FK33_C_LEVERS="1"))
    _, off = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got != _C_OFF_SHA[base][0]
    for g, v in _C_GENS:
        assert re.search(r"^\s+%s\s+=> %s,$" % (g, v), on, re.M), g
    assert re.search(r"^--\s+env\s+FK33_C_LEVERS\s*=\s*1$", on, re.M)
    a, b = off.split("\n"), on.split("\n")
    removed = [l for l in a if l not in b and not l.startswith("--")]
    code_added = [l for l in b if l not in a and not l.startswith("--")]
    assert removed == [], removed
    assert sorted(code_added) == sorted(
        l for l in code_added if any(re.search(r"^\s+%s\s+=> " % g, l) for g, _ in _C_GENS)), code_added
    assert len(code_added) == 4, code_added


def test_c_levers_follow_c_grp_wide_when_bound(tmp_path):
    # with C_GRP_WIDE bound (the N1 card and every card on it) the four follow it, else C_REAL
    _, on = _stamped_at(tmp_path, "SWG_REAL=true", **dict(_JC27_TPL, FK33_C_LEVERS="1"))
    i = on.index("C_GRP_WIDE")
    assert i < on.index("C_SWEEP_PIPE") < on.index("C_SCORE_EARLY") < on.index("C_DBG_WIN")


@pytest.mark.parametrize("v", ["0", "yes", "2"])
def test_c_levers_refusals(v):
    r = _gen("--check", **dict(_JC27_TPL, FK33_C_LEVERS=v))
    out = r.stdout + r.stderr
    assert r.returncode != 0 and "FK33_C_LEVERS must be unset or 1" in out, out
    assert "FK33_CARD_CHECK" not in out, out


def test_c_levers_attribution_control_renders():
    r = _gen("--check", **dict(_JC27_TPL, FK33_C_LEVERS="1"))
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out


# ---- 2026-12-09 (norm-fuse): FK33_NFUSE_LEVERS ---------------------------------------------
# NORM_FUSE on the card top, after NORM_LANES=8 (the norm lever).  Off: every pin above holds
# unchanged (this file's identity tests run against the same generator), and a levers-off render
# names neither the generic nor the stamp row.
@pytest.mark.parametrize("name", sorted(_C_OFF_SHA))
def test_nfuse_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _C_OFF_SHA[name]
    got, text = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got == want, name
    assert "FK33_NFUSE_LEVERS" not in text
    assert not re.search(r"^\s+NORM_FUSE\s+=>", text, re.M)


def test_nfuse_on_binds_norm_fuse_after_norm_lanes_and_stamps_only_then(tmp_path):
    (tmp_path / "on").mkdir()
    got, on = _stamped_at(tmp_path / "on", "SWG_REAL=true", **dict(_JC27_TPL, FK33_NFUSE_LEVERS="1"))
    _, off = _stamped_at(tmp_path, "SWG_REAL=true", **_JC27_TPL)
    assert got != _C_OFF_SHA["jc27_tpl"][0]
    assert re.search(r"^\s+NORM_FUSE\s+=> true,$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_NFUSE_LEVERS\s*=\s*1$", on, re.M)
    assert on.index("NORM_LANES") < on.index("NORM_FUSE")
    a, b = off.split("\n"), on.split("\n")
    removed = [l for l in a if l not in b and not l.startswith("--")]
    code_added = [l for l in b if l not in a and not l.startswith("--")]
    assert removed == [] and len(code_added) == 1 and "NORM_FUSE" in code_added[0], code_added


@pytest.mark.parametrize("kv,msg", [
    (dict(_JC27_TPL, FK33_NFUSE_LEVERS="0"), "FK33_NFUSE_LEVERS must be unset or 1"),
    (dict(FK33_NFUSE_LEVERS="1"), "FK33_NFUSE_LEVERS=1 needs FK33_NORM_LEVERS=1"),
], ids=["value_0", "without_norm_lever"])
def test_nfuse_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out


def test_nfuse_attribution_control_renders():
    r = _gen("--check", **dict(_JC27_TPL, FK33_NFUSE_LEVERS="1"))
    out = r.stdout + r.stderr
    assert re.search(r"^FK33_CARD_CHECK: (STALE|OK) .*fk33_card\.vhd", out, re.M), out


# ---- 2026-12-09 (xdirect): FK33_XDIRECT_LEVERS ---------------------------------------------
# A_X_TAP on the card top, after A_X_WIDE=true (the A levers).  Off: every pin above holds
# unchanged, and a levers-off render names neither the generic nor the stamp row.
@pytest.mark.parametrize("name", sorted(_C_OFF_SHA))
def test_xdirect_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _C_OFF_SHA[name]
    got, text = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got == want, name
    assert "FK33_XDIRECT_LEVERS" not in text
    assert not re.search(r"^\s+A_X_TAP\s+=>", text, re.M)


def test_xdirect_on_binds_a_x_tap_after_a_x_wide_and_stamps_only_then(tmp_path):
    (tmp_path / "on").mkdir()
    got, on = _stamped_at(tmp_path / "on", "SWG_REAL=true",
                          **dict(_JC27_TPL, FK33_XDIRECT_LEVERS="1"))
    _, off = _stamped_at(tmp_path, "SWG_REAL=true", **_JC27_TPL)
    assert got != _C_OFF_SHA["jc27_tpl"][0]
    # A_X_TAP is the wrapper's LAST generic, so A_X_WIDE gains the comma it lost
    assert re.search(r"^\s+A_X_TAP\s+=> true$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_XDIRECT_LEVERS\s*=\s*1$", on, re.M)
    assert on.index("A_X_WIDE") < on.index("A_X_TAP")
    a, b = off.split("\n"), on.split("\n")
    removed = [l for l in a if l not in b and not l.startswith("--")]
    code_added = [l for l in b if l not in a and not l.startswith("--")]
    assert [l.split() for l in removed] == [["A_X_WIDE", "=>", "true"]], removed
    assert [l.split() for l in code_added] == [["A_X_WIDE", "=>", "true,"],
                                               ["A_X_TAP", "=>", "true"]], code_added


@pytest.mark.parametrize("kv,msg", [
    (dict(_JC27_TPL, FK33_XDIRECT_LEVERS="0"), "FK33_XDIRECT_LEVERS must be unset or 1"),
    (dict(FK33_XDIRECT_LEVERS="1"), "FK33_XDIRECT_LEVERS=1 needs FK33_A_LEVERS=1"),
], ids=["value_0", "without_a_levers"])
def test_xdirect_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out


# ---- 2026-12-10 (a-prefetch): FK33_APREF_LEVERS ----------------------------------------------
# A_PREFETCH on the card top (lever 2, docs/2026-12-10_a-prefetch.md), after A_X_TAP when x direct
# is bound, else after A_X_WIDE.  Off: every pin above holds unchanged, and a levers-off render
# names neither the generic nor the stamp row.
@pytest.mark.parametrize("name", sorted(_C_OFF_SHA))
def test_apref_off_wrapper_is_byte_identical_to_before(tmp_path, name):
    want, kv = _C_OFF_SHA[name]
    got, text = _stamped_at(tmp_path, "SWG_REAL=true", **kv)
    assert got == want, name
    assert "FK33_APREF_LEVERS" not in text
    assert not re.search(r"^\s+A_PREFETCH\s+=>", text, re.M)


@pytest.mark.parametrize("xd", [False, True], ids=["after_a_x_wide", "after_a_x_tap"])
def test_apref_on_binds_a_prefetch_and_stamps_only_then(tmp_path, xd):
    base = dict(_JC27_TPL, FK33_XDIRECT_LEVERS="1") if xd else dict(_JC27_TPL)
    (tmp_path / "on").mkdir()
    _, on = _stamped_at(tmp_path / "on", "SWG_REAL=true", **dict(base, FK33_APREF_LEVERS="1"))
    _, off = _stamped_at(tmp_path, "SWG_REAL=true", **base)
    assert re.search(r"^\s+A_PREFETCH\s+=> true$", on, re.M)
    assert re.search(r"^--\s+env\s+FK33_APREF_LEVERS\s*=\s*1$", on, re.M)
    prev = "A_X_TAP" if xd else "A_X_WIDE"
    assert on.index(prev) < on.index("A_PREFETCH")
    a, b = off.split("\n"), on.split("\n")
    removed = [l for l in a if l not in b and not l.startswith("--")]
    code_added = [l for l in b if l not in a and not l.startswith("--")]
    assert [l.split() for l in removed] == [[prev, "=>", "true"]], removed
    assert [l.split() for l in code_added] == [[prev, "=>", "true,"],
                                               ["A_PREFETCH", "=>", "true"]], code_added


@pytest.mark.parametrize("kv,msg", [
    (dict(_JC27_TPL, FK33_APREF_LEVERS="0"), "FK33_APREF_LEVERS must be unset or 1"),
    (dict(FK33_APREF_LEVERS="1"), "FK33_APREF_LEVERS=1 needs FK33_A_LEVERS=1"),
], ids=["value_0", "without_a_levers"])
def test_apref_refusals(kv, msg):
    r = _gen("--check", **kv)
    out = r.stdout + r.stderr
    assert r.returncode != 0 and msg in out and "FK33_CARD_CHECK" not in out, out
