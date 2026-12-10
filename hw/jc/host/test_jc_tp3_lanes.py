"""hw/jc/host/test_jc_tp3_lanes.py -- jc_tp3_lanes.py (TP phase 3 S6) on records with the real
shape, and s7_throughput.sh's dry-run command list. NO HARDWARE.

THE RECORDS. fixtures/tp3/loop_record_sim.json was written by jc_loop.py --tp3 itself on the
simulated rig (its keys are the schema). Each test record keeps those keys and replaces the masks
and the counters with jc_tp3.snapshot() of a tp3_sim.TpPage holding a hand-built counter page: the
page words are placed by tp3_sim.rtl_map() (parsed from rtl/tp_card_link.vhd and rtl/tp_link.vhd,
never from jc_tp3's or the tool's tables), so `page` and `page_raw` are what a card run would write.

THE ORACLE. Every expected number is computed here from the scenario's per-lane values (SCEN),
not from the tool's code or the records: downs = the receiving die's RX falls, tx_falls, the
receiving lane's histogram, open = downs - binned, dn_coinc per side and per die, downs/s over
the stated durations, and the sums over files.

TEETH. Each tool mutant (a lane dropped, TX falls counted as downs, the histogram shifted one
bin, dn_coinc taken from the wrong die, the B->A direction read from die 0, the rate over the
wrong duration, the disabled-lane filter removed) must make the oracle check FAIL; the unmutated
tool must pass it (the attribution control). s7's command-list check has the same: a script
whose 2x2 row carries the 1x1 mask, and one that drops the util read of die B, must fail it.

    python3 -m pytest -q hw/jc/host/test_jc_tp3_lanes.py
"""
import copy, json, os, re, subprocess, sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "jc_tp3_lanes.py")
sys.path.insert(0, HERE)
import jc_tp3 as T  # noqa: E402
import tp3_sim as S  # noqa: E402

TEMPLATE = os.path.join(S.FIXTURES, "loop_record_sim.json")
NB = 8
M = S.rtl_map()
BINS = ["lt%dus" % e for e in M["edges"]["DN_EDGES"]] + ["ge%dus" % M["edges"]["DN_EDGES"][-1]]


def rng(sig):
    """(lo, stride, field index) of the counter-page range holding `sig`, from the RTL."""
    for (lo, _hi), r in M["cp_ranges"].items():
        for f, s in r["fields"].items():
            if s == sig:
                return lo, r["stride"], f
    raise KeyError(sig)


def dnh_lo():
    return next((lo, r["stride"]) for (lo, _), r in M["cp_ranges"].items() if r["dnh"])


# ---------------------------------------------------------------- scenarios
# Per run: masks, then per die {"tx": {lane: (falls, dn_coinc)}, "rx": {lane: (falls, dn_coinc,
# [8 bins])}}. Die A is role 0 (die0), B role 1. A->B lane i = A tx i / B rx i; B->A = B tx / A rx.
def H(*v):
    return list(v) + [0] * (NB - len(v))


SCEN = {
    "input_r1": dict(ab=0x3, ba=0x3, dur=50,
                     A=dict(tx={0: (5, 2), 1: (0, 0)}, rx={0: (3, 2, H(0, 0, 0, 0, 1, 1, 0, 1)), 1: (9, 1, H(9))}),
                     B=dict(tx={0: (2, 1), 1: (1, 1)}, rx={0: (7, 3, H(1, 2, 0, 3)), 1: (4, 0, H(0, 0, 4))})),
    "input_r2": dict(ab=0xF, ba=0xF, dur=100,
                     A=dict(tx={0: (1, 0), 1: (2, 1), 2: (3, 0), 3: (4, 2)},
                            rx={0: (2, 0, H(2)), 1: (0, 0, H()), 2: (6, 3, H(0, 1, 5)), 3: (11, 4, H(0, 0, 0, 0, 0, 0, 10))}),
                     B=dict(tx={0: (0, 0), 1: (5, 2), 2: (1, 1), 3: (8, 3)},
                            rx={0: (3, 1, H(3)), 1: (1, 0, H(0, 1)), 2: (2, 2, H(0, 0, 1, 1)), 3: (13, 6, H(0, 0, 0, 12))})),
}


def words(spec):
    w = dict(S.load_fixture("page_infer_d0.json"))   # magic, shape and the non-lane words
    for a in list(w):
        if a >= 32:
            del w[a]                                     # every lane word from the scenario only
    tl, ts, tf = rng("k_txfl"); _, _, tc = rng("c_coinc")
    rl, rs, rf = rng("k_rxf"); _, _, rc = rng("c_coinc(N_TX+i)")
    hl, hs = dnh_lo()
    for i, (f, c) in spec["tx"].items():
        w[tl + ts * i + tf] = f; w[tl + ts * i + tc] = c
    for i, (f, c, h) in spec["rx"].items():
        w[rl + rs * i + rf] = f; w[rl + rs * i + rc] = c
        for b, v in enumerate(h):
            w[hl + hs * i + b] = v
    return w


class Br:
    """A broker stand-in for jc_tp3.Tp: rd32/wr32 straight to a TpPage."""
    def __init__(s, pages):
        s.pages = pages

    def call(s, req, retry_write=False):
        pg = s.pages[req["die"]]
        if req["op"] == "rd32":
            return {"ok": True, "val": pg.rd(req["off"] - T.TP_BASE)}
        pg.wr(req["off"] - T.TP_BASE, req["val"])
        return {"ok": True}


def snapshot(name, role, tx_en, rx_en, spec):
    off = S.offsets(M)
    pg = S.TpPage(M, name, 125, page=words(spec))
    pg.wr(off["ROLE"], role); pg.wr(off["TX_EN"], tx_en); pg.wr(off["RX_EN"], rx_en)
    pg.wr(off["CTRL"], 1 << M["ctrl_bits"]["START"])
    return T.snapshot(T.Tp(Br({name: pg}), name), role)


def record(tag, sc=None, verdict=None):
    sc = sc or SCEN[tag]
    r = json.load(open(TEMPLATE))
    r.pop("_note", None)
    r["masks"] = {"A": dict(tx_en=sc["ab"], rx_en=sc["ba"]), "B": dict(tx_en=sc["ba"], rx_en=sc["ab"])}
    r["counters"] = {"A": snapshot("A", 0, sc["ab"], sc["ba"], sc["A"]),
                     "B": snapshot("B", 1, sc["ba"], sc["ab"], sc["B"])}
    if verdict:
        r["verdict"] = verdict
    return r


def write(tmp, tag, r):
    p = os.path.join(str(tmp), tag + ".tp3.json")
    with open(p, "w") as f:
        json.dump(r, f, indent=1, sort_keys=True)
    return p


def ctxlog(tmp, durs):
    p = os.path.join(str(tmp), "ctx_n500.log")
    with open(p, "w") as f:
        for tag, d in durs.items():
            f.write("CTXTEST_RUN %s start 11:19:43: prompt 500 ids, max-new 1, want 500 GOs\n" % tag)
            f.write("CTXTEST_RUN %s end 11:20:30: rc 0, 500 GOs, %d s, seam error 0\n" % (tag, d))
    return p


def run(args, tool=TOOL):
    env = dict(os.environ, PYTHONPATH=HERE)
    r = subprocess.run([sys.executable, tool] + list(args), capture_output=True, text=True, env=env, timeout=120)
    return r.returncode, r.stdout + r.stderr


def kv(line):
    return dict(re.findall(r"(\w+)=(\S+)", line))


# ---------------------------------------------------------------- the oracle
def expected(tags):
    """{scope: {"lanes": {(dir, lane): fields}, "coinc": {die: (c, f)}, "sum": {dir: (downs, hist)}}}"""
    out, tot, totdur = {}, {}, 0
    for tag in tags:
        sc = SCEN[tag]
        lanes = {}
        for d, txd, rxd, mask in (("AB", "A", "B", sc["ab"]), ("BA", "B", "A", sc["ba"])):
            for i in range(4):
                if not mask >> i & 1:
                    continue
                tf, tc = sc[txd]["tx"].get(i, (0, 0))
                rf, rc, h = sc[rxd]["rx"].get(i, (0, 0, H()))
                lanes[(d, i)] = dict(downs=rf, tx_falls=tf, dn_coinc_tx=tc, dn_coinc_rx=rc, hist=list(h),
                                     txd=txd, rxd=rxd)
                t = tot.setdefault((d, i), dict(downs=0, tx_falls=0, dn_coinc_tx=0, dn_coinc_rx=0, hist=[0] * NB,
                                                txd=txd, rxd=rxd))
                for k in ("downs", "tx_falls", "dn_coinc_tx", "dn_coinc_rx"):
                    t[k] += lanes[(d, i)][k]
                t["hist"] = [a + b for a, b in zip(t["hist"], h)]
        out[tag] = dict(lanes=lanes, dur=sc["dur"])
        totdur += sc["dur"]
    if len(tags) > 1:
        out["ALL"] = dict(lanes=tot, dur=totdur)
    for sc in out.values():
        co = {}
        for e in sc["lanes"].values():
            co.setdefault(e["txd"], [0, 0]); co[e["txd"]][0] += e["dn_coinc_tx"]; co[e["txd"]][1] += e["tx_falls"]
            co.setdefault(e["rxd"], [0, 0]); co[e["rxd"]][0] += e["dn_coinc_rx"]; co[e["rxd"]][1] += e["downs"]
        sc["coinc"] = co
    return out


def check(out, tags, with_dur=True):
    """Every number in the tool's output against expected(); returns the list of differences."""
    bad = []
    exp = expected(tags)
    got_l, got_h, got_c, got_s = {}, {}, {}, {}
    for ln in out.splitlines():
        if ln.startswith("JCTP3_LANES_LANE "):
            k = kv(ln); got_l[(k["scope"], k["dir"], int(k["lane"]))] = k
        elif ln.startswith("JCTP3_LANES_HIST ") and "lane=sum" not in ln:
            k = kv(ln); got_h[(k["scope"], k["dir"], int(k["lane"]))] = [int(k[b]) for b in BINS]
        elif ln.startswith("JCTP3_LANES_HIST "):
            k = kv(ln); got_s[(k["scope"], k["dir"])] = k
        elif ln.startswith("JCTP3_LANES_COINC "):
            k = kv(ln); got_c[(k["scope"], k["die"])] = k
    want_keys = {(s, d, i) for s, sc in exp.items() for (d, i) in sc["lanes"]}
    if set(got_l) != want_keys:
        bad.append("lane set %s != %s" % (sorted(set(got_l) ^ want_keys), "expected"))
    for s, sc in exp.items():
        dur = sc["dur"] if with_dur else None
        for (d, i), e in sc["lanes"].items():
            g = got_l.get((s, d, i))
            if g is None:
                continue
            for f in ("downs", "tx_falls", "dn_coinc_tx", "dn_coinc_rx"):
                if int(g[f]) != e[f]:
                    bad.append("%s %s%d %s %s != %d" % (s, d, i, f, g[f], e[f]))
            if int(g["open"]) != e["downs"] - sum(e["hist"]):
                bad.append("%s %s%d open %s != %d" % (s, d, i, g["open"], e["downs"] - sum(e["hist"])))
            occ = [b for b, v in zip(BINS, e["hist"]) if v]
            if g["tail"] != (occ[-1] if occ else "none"):
                bad.append("%s %s%d tail %s" % (s, d, i, g["tail"]))
            for f, n in (("downs_per_s", e["downs"]), ("tx_falls_per_s", e["tx_falls"])):
                if dur is None:
                    if g[f] != "NA":
                        bad.append("%s %s%d %s %s without a duration" % (s, d, i, f, g[f]))
                elif abs(float(g[f]) - n / dur) > 1e-3 * max(1.0, n / dur):
                    bad.append("%s %s%d %s %s != %g" % (s, d, i, f, g[f], n / dur))
            if got_h.get((s, d, i)) != e["hist"]:
                bad.append("%s %s%d hist %s != %s" % (s, d, i, got_h.get((s, d, i)), e["hist"]))
        for dd in ("AB", "BA", "all"):
            ls = [e for (d, _), e in sc["lanes"].items() if dd == "all" or d == dd]
            if not ls:
                continue
            g = got_s.get((s, dd))
            hs = [sum(e["hist"][b] for e in ls) for b in range(NB)]
            n = sum(e["downs"] for e in ls)
            if g is None or int(g["downs"]) != n or [int(g[b]) for b in BINS] != hs:
                bad.append("%s sum %s %s != downs %d hist %s" % (s, dd, g, n, hs))
        for die, (c, f) in sc["coinc"].items():
            g = got_c.get((s, die))
            if g is None or int(g["dn_coinc"]) != c or int(g["falls"]) != f:
                bad.append("%s coinc die %s %s != (%d, %d)" % (s, die, g, c, f))
    return bad


@pytest.fixture
def two(tmp_path):
    ps = [write(tmp_path, t, record(t)) for t in ("input_r1", "input_r2")]
    log = ctxlog(tmp_path, {t: SCEN[t]["dur"] for t in SCEN})
    return ps, log


# ---------------------------------------------------------------- tests
def test_template_is_a_real_jc_loop_record():
    r = json.load(open(TEMPLATE))
    for k in ("mode", "started", "dies", "roles", "masks", "counters", "verdict", "ids", "prompt_len"):
        assert k in r, k
    assert r["mode"] == "tp3" and r["dies"] == ["A", "B"]
    rc, out = run([TEMPLATE])
    assert rc == 0 and re.search(r"^JCTP3_LANES_DONE files=1 lanes=4 duration=none", out, re.M), out


def test_built_record_round_trips_through_jc_tp3_decode():
    """The hand-built page reaches the decoded fields through the real snapshot path."""
    r = record("input_r1")
    assert r["counters"]["B"]["page"]["rx_lanes"][0]["falls"] == 7
    assert r["counters"]["B"]["page"]["rx_lanes"][0]["dn_hist"][BINS[3]] == 3
    assert r["counters"]["A"]["page"]["tx_lanes"][0]["dn_coinc"] == 2
    assert r["counters"]["A"]["page"]["rx_lanes"][3]["falls"] == 0


def test_two_runs_with_ctxtest_durations(two, tmp_path):
    ps, log = two
    js = os.path.join(str(tmp_path), "out.json")
    rc, out = run(ps + ["--ctxtest-log", log, "--json", js])
    assert rc == 0, out
    assert check(out, ["input_r1", "input_r2"]) == []
    assert re.search(r"^JCTP3_LANES_DONE files=2 lanes=8 duration=all", out, re.M), out
    assert re.search(r"^JCTP3_LANES_FILE tag=input_r1 .*duration_s=50 duration_src=ctxtest_wall_upper_bound", out, re.M)
    j = json.load(open(js))
    assert [s["scope"] for s in j["scopes"]] == ["input_r1", "input_r2", "ALL"]
    assert j["dn_win_us_rtl"] == 10
    # input_r1 enables lanes 0,1 only; lanes 2,3 appear in input_r2 only: flagged for ALL's rate
    assert re.search(r"^JCTP3_LANES_WARN lanes enabled in only some files .*AB2,AB3,BA2,BA3", out, re.M), out


def test_missing_fields_are_reported_not_invented(two):
    ps, _ = two
    rc, out = run(ps)
    assert rc == 0, out
    assert check(out, ["input_r1", "input_r2"], with_dur=False) == []
    for what in ("run_duration", "down_durations", "tx_down_histogram", "down_times", "dn_coinc_window"):
        assert re.search(r"^JCTP3_LANES_MISSING %s: " % what, out, re.M), what
    assert re.search(r"^JCTP3_LANES_DONE .*duration=none", out, re.M)


def test_given_duration_and_partial(tmp_path):
    p1 = write(tmp_path, "input_r1", record("input_r1"))
    p2 = write(tmp_path, "input_r2", record("input_r2"))
    rc, out = run([p1, p2, "--duration-s", "input_r1=50"])
    assert rc == 0, out
    assert re.search(r"^JCTP3_LANES_FILE tag=input_r1 .*duration_s=50 duration_src=given", out, re.M)
    assert re.search(r"^JCTP3_LANES_DONE .*duration=partial", out, re.M)
    assert re.search(r"^JCTP3_LANES_LANE scope=ALL .*downs_per_s=NA", out, re.M)
    assert re.search(r"^JCTP3_LANES_LANE scope=input_r1 dir=AB lane=0 .*downs=7 downs_per_s=0.14 ", out, re.M), out


def test_masked_lane_with_counts_warns_and_is_excluded(tmp_path):
    sc = copy.deepcopy(SCEN["input_r1"])
    sc["B"]["rx"][2] = (5, 0, H(5))                      # A->B lane 2 is masked off (ab 0x3)
    rc, out = run([write(tmp_path, "input_r1", record("input_r1", sc))])
    assert rc == 0, out
    assert re.search(r"^JCTP3_LANES_WARN dir=AB lane=2 is masked off but counted rx.falls=5", out, re.M), out
    assert not re.search(r"^JCTP3_LANES_LANE .*dir=AB lane=2 ", out, re.M)


def test_open_down_beyond_one_warns(tmp_path):
    sc = copy.deepcopy(SCEN["input_r1"])
    sc["B"]["rx"][0] = (7, 3, H(1))                     # 7 downs, 1 binned
    rc, out = run([write(tmp_path, "input_r1", record("input_r1", sc))])
    assert rc == 0 and re.search(r"^JCTP3_LANES_WARN scope=input_r1 dir=AB lane=0 downs 7 but 1 binned", out, re.M), out


def test_failed_run_is_counted_and_flagged(tmp_path):
    r = record("input_r1", verdict="JCLOOP_FAIL tp3: link latched die B fatal; ids=3")
    rc, out = run([write(tmp_path, "input_r1", r)])
    assert rc == 0, out
    assert re.search(r"^JCTP3_LANES_FILE tag=input_r1 .*verdict_clean=0", out, re.M)
    assert re.search(r"^JCTP3_LANES_WARN tag=input_r1 did not finish clean", out, re.M)


@pytest.mark.parametrize("edit,msg", [
    (lambda r: r.update(mode="single"), "not a jc_loop --tp3 record"),
    (lambda r: r.pop("counters"), "no counters"),
    (lambda r: r.update(started=False), "never wrote a TP START"),
    (lambda r: r["masks"]["B"].update(rx_en=0x1), "masks disagree"),
    (lambda r: r["counters"]["B"]["page"]["rx_lanes"][0].update(falls=99), "!= page_raw"),
    (lambda r: r["counters"]["A"]["page"]["rx_lanes"][1]["dn_hist"].update(lt1us=0), "!= page_raw"),
    (lambda r: r["counters"]["A"].update(role=1), "snapshot role"),
])
def test_refusals(tmp_path, edit, msg):
    r = record("input_r1")
    edit(r)
    rc, out = run([write(tmp_path, "input_r1", r)])
    assert rc == 1 and re.search(r"^JCTP3_LANES_FAIL .*%s" % re.escape(msg), out, re.M), out


def test_unreadable_and_bad_duration(tmp_path):
    p = os.path.join(str(tmp_path), "x.tp3.json")
    open(p, "w").write("{not json")
    rc, out = run([p])
    assert rc == 1 and re.search(r"^JCTP3_LANES_FAIL .*unreadable", out, re.M)
    p2 = write(tmp_path, "input_r1", record("input_r1"))
    rc, out = run([p2, "--duration-s", "input_r1=abc"])
    assert rc == 1 and re.search(r"^JCTP3_LANES_FAIL --duration-s", out, re.M)


# ---------------------------------------------------------------- teeth
SRC = open(TOOL).read()
MUTANTS = {
    "drop_last_lane": ("for i in sorted(set(tx) | set(rx)):", "for i in sorted(set(tx) | set(rx))[:-1]:"),
    "tx_falls_as_downs": ('tx_falls=t["falls"], downs=x["falls"]', 'tx_falls=t["falls"], downs=t["falls"]'),
    "hist_shift": ('hist=dict(x["dn_hist"])',
                   'hist=dict(zip(bins_of(x["dn_hist"]), [0] + [x["dn_hist"][b] for b in bins_of(x["dn_hist"])][:-1]))'),
    "coinc_wrong_die": ('dn_coinc_rx=x["dn_coinc"]', 'dn_coinc_rx=t["dn_coinc"]'),
    "ba_from_die0": ('DIRS = (("AB", 0), ("BA", 1))', 'DIRS = (("AB", 0), ("BA", 0))'),
    "rate_wrong_duration": ("else n / dur", "else n / (dur + 1)"),
    "no_mask_filter": ("if not mask >> i & 1:", "if False:"),
}


@pytest.mark.parametrize("name", sorted(MUTANTS))
def test_mutant_fails_the_oracle(two, tmp_path, name):
    old, new = MUTANTS[name]
    assert SRC.count(old) == 1, "mutant %s no longer applies" % name
    mp = os.path.join(str(tmp_path), "jc_tp3_lanes_%s.py" % name)
    open(mp, "w").write(SRC.replace(old, new))
    ps, log = two
    rc, out = run(ps + ["--ctxtest-log", log], tool=mp)
    assert rc != 0 or check(out, ["input_r1", "input_r2"]) != [], "mutant %s survived" % name


# ---------------------------------------------------------------- S7 dry run
S7 = "/mnt/storage/fk33_builds/jccard_tp3_silicon_prep/s7_throughput.sh"
S7_ROWS = [(c, ab, p, mx) for c, ab in (("1x1", "0x1"), ("2x2", "0x3"), ("4x4", "0xF"))
           for p, mx in (("p0", "1"), ("p500", "2"))]


def s7_problems(text):
    """The dry run's command list against the S7 plan: per (config, position), in this order:
    rezero, status at the masks, util-clear A and B, run_prompt --open-only, jc_loop --tp3 at the
    masks with the position's max-new and prompt, util A and B, status after.  [] if all there."""
    bad = []
    ls = [l for l in text.splitlines() if l.startswith("DRYRUN ")]
    for c, m, p, mx in S7_ROWS:
        n = "%s_%s" % (c, p)
        def idx(pat):
            for k, l in enumerate(ls):
                if re.search(pat, l):
                    return k
            return None
        seq = [
            ("rezero", r"jc_bc_lane\.sh rezero > \S*/s7/rezero_%s\.log" % n),
            ("status", r"jc_tp3\.py status .*--ab-mask %s --ba-mask %s --json \S*/s7/%s\.link\.json" % (m, m, n)),
            ("clrA", r"jc_seam\.py util-clear .*--die A > \S*/s7/%s_utilclr_A\.txt" % n),
            ("clrB", r"jc_seam\.py util-clear .*--die B > \S*/s7/%s_utilclr_B\.txt" % n),
            ("open", r"run_prompt .*--prompt \S*/s7/prompt_%s\.txt .*--max-new %s .*--ids-out \S*/s7/%s\.open\.ids "
                     r"--open-only" % (p, mx, n)),
            ("loop", r"jc_loop\.py .*--prompt \S*/s7/prompt_%s\.txt --max-new %s .*--tp3 .*--tp-ab-mask %s "
                     r"--tp-ba-mask %s --tp3-json \S*/s7/%s\.tp3\.json" % (p, mx, m, m, n)),
            ("utilA", r"jc_seam\.py util --sock \S+ --die A > \S*/s7/%s_util_A\.txt" % n),
            ("utilB", r"jc_seam\.py util --sock \S+ --die B > \S*/s7/%s_util_B\.txt" % n),
            ("after", r"jc_tp3\.py status .*--ab-mask %s --ba-mask %s --json \S*/s7/%s\.status_after\.json" % (m, m, n)),
        ]
        pos = [(name, idx(pat)) for name, pat in seq]
        miss = [name for name, k in pos if k is None]
        if miss:
            bad.append("%s: missing %s" % (n, ",".join(miss)))
        elif [k for _, k in pos] != sorted(k for _, k in pos):
            bad.append("%s: out of order %s" % (n, pos))
    if sum(1 for l in ls if "jc_loop.py" in l) != len(S7_ROWS):
        bad.append("jc_loop runs %d != %d" % (sum(1 for l in ls if "jc_loop.py" in l), len(S7_ROWS)))
    return bad


def s7_dry(script):
    r = subprocess.run(["bash", script, "--dry-run"], capture_output=True, text=True, timeout=60)
    return r.returncode, r.stdout + r.stderr


s7_here = pytest.mark.skipif(not os.path.exists(S7), reason="the silicon prep dir is not on this machine")


@s7_here
def test_s7_syntax_and_dry_run_command_list():
    assert subprocess.run(["bash", "-n", S7]).returncode == 0
    rc, out = s7_dry(S7)
    assert rc == 0, out
    assert s7_problems(out) == [], s7_problems(out)
    assert "S7_ROW" in out and not re.search(r"^S7_(DONE|FAIL)", out, re.M)


@s7_here
@pytest.mark.parametrize("old,new", [
    ('"2x2|0x3|0x3"', '"2x2|0x1|0x3"'),                                  # 2x2 runs with the 1x1 A->B mask
    ('for d in "$DIE0" "$DIE1"; do\n      xo "$O/${n}_util_$d.txt"', 'for d in "$DIE0"; do\n      xo "$O/${n}_util_$d.txt"'),
    ('|500|$T0/seq_ctxin.txt|2|', '|500|$T0/seq_ctxin.txt|1|'),           # p500 whose last GO is 499
])
def test_s7_command_list_check_has_teeth(tmp_path, old, new):
    src = open(S7).read()
    assert src.count(old) == 1, old
    mp = os.path.join(str(tmp_path), "s7_mutant.sh")
    open(mp, "w").write(src.replace(old, new))
    rc, out = s7_dry(mp)
    assert rc == 0, out
    assert s7_problems(out) != []
