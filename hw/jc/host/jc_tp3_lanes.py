#!/usr/bin/env python3
"""hw/jc/host/jc_tp3_lanes.py -- TP phase 3 silicon step S6 (phase 2c): per-lane link-downs with
both dies computing, from the counter pages that `jc_loop.py --tp3` writes (`<tag>.tp3.json`,
S5's jc_ctxtest runs and S4's prompts). Offline: reads files, touches no hardware.

    jc_tp3_lanes.py FILE.tp3.json [FILE ...] [--ctxtest-log LOG ...] [--duration-s TAG=S ...]
                    [--json OUT]

WHAT THE RECORD HOLDS (tools/jc/jc_loop.py run_tp3 / decode_tp3; per die `counters[D]` is
jc_tp3.snapshot: `page` decoded from `page_raw` by jc_tp3.decode_page). Fields this tool reads:
  mode ("tp3"), started, dies [die0, die1], roles {D: 0|1}, masks {D: {tx_en, rx_en}}, verdict,
  ids {D: n}, prompt_len, counters[D].role, counters[D].page.magic_ok,
  counters[D].page.tx_lanes[i].{falls, dn_coinc}, counters[D].page.rx_lanes[i].{falls, dn_coinc,
  dn_hist}, counters[D].page_raw (checked word for word against the decoded fields used).
The counters reset at the TP START (rtl/tp_card_link.vhd "Counters reset at `start`"), so each
record covers exactly one run.

A LANE is one direction and one lane index: A->B lane i is die0's TX lane i and die1's RX lane i
(enabled by masks[die0].tx_en == masks[die1].rx_en, jc_loop's --tp-ab-mask); B->A lane i is die1's
TX lane i and die0's RX lane i (--tp-ba-mask).  Per enabled lane:
  downs      = the RX side's `falls` (tp_link k_rxf: falls of the RX core's channel_up; the down
               histogram counts the same downs when they END), also tx_falls (the TX core's).
  downs/s    = downs / duration.  THE RECORD HAS NO DURATION (no start / end time, no cycle count):
               it comes from --duration-s TAG=S (stated by the caller) or --ctxtest-log (jc_ctxtest's
               `CTXTEST_RUN <tag> end ...: ..., <n> s` wall span, which also covers run_prompt
               --open-only before the TP START: an UPPER bound on the counted interval, so downs/s
               from it is a LOWER bound).  Without either, downs/s prints NA.
  histogram  = the RX lane's dn_hist (rtl/tp_link.vhd DN_EDGES bins, a down is binned when it
               ends); open = downs - binned (a down still in progress at the snapshot; a lane down
               at START binned without a fall makes it -1).  |open| > 1 is a WARN.
  dn_coinc   = per die, per enabled lane (TX lanes then RX lanes of THAT die's wrapper): falls that
               start within DN_WIN_US of a fall on another lane of the same die (either order).
               coinc_frac = dn_coinc / that side's falls.  Cross-die coincidence is not measured.
Sums over files are per lane (and per die for dn_coinc); downs/s over all files needs a duration
for every file.

Lines (anchored): ^JCTP3_LANES_FILE, ^JCTP3_LANES_LANE, ^JCTP3_LANES_HIST, ^JCTP3_LANES_COINC,
^JCTP3_LANES_MISSING (what the record does not hold), ^JCTP3_LANES_WARN, and last ^JCTP3_LANES_DONE
or ^JCTP3_LANES_FAIL <why> (exit 1: an unreadable record, not a --tp3 record, no counters, masks
that disagree across the dies, a decoded field that differs from page_raw).
"""
import argparse, json, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, HERE)
import jc_tp3 as T  # noqa: E402  (the counter page map; test_jc_tp3 checks it against the RTL)

DIRS = (("AB", 0), ("BA", 1))        # direction, index in `dies` of its TX die
BINS = T.bin_names(T.DN_EDGES)     # the current RTL's bins; a record's own bins come from its pages


def bins_of(h):
    """The bin names of one histogram in page order (page versions 1-3 and 4 have different edges;
    a JSON record may hold the keys sorted by name): lt<e>us by e, then the one ge<e>us."""
    def key(b):
        m = re.match(r"^(lt|ge)(\d+)us$", b)
        if not m:
            raise Bad("down-histogram bin %r is not lt<N>us / ge<N>us" % b)
        return (m.group(1) == "ge", int(m.group(2)))
    return sorted(h, key=key)
CTX_END = re.compile(r"^CTXTEST_RUN (\S+) end \S+: rc -?\d+, [^,]*, (\d+) s,", re.M)


class Bad(Exception):
    pass


def dn_win_us():
    """DN_WIN_US's default from the RTL source on disk (not recorded in the json, not read from
    the card; gen_jc_card does not override it)."""
    try:
        t = open(os.path.join(REPO, "rtl", "tp_card_link.vhd")).read()
        m = re.search(r"DN_WIN_US\s*:\s*natural\s*:=\s*(\d+)", t)
        return int(m.group(1)) if m else None
    except OSError:
        return None


def tag_of(path):
    b = os.path.basename(path)
    return b[:-len(".tp3.json")] if b.endswith(".tp3.json") else os.path.splitext(b)[0]


def check_raw(snap, die):
    """The decoded fields used here against page_raw (jc_tp3's word addresses)."""
    raw = {int(k): v for k, v in snap.get("page_raw", {}).items()}
    if not raw:
        raise Bad("die %s: no page_raw" % die)
    p = snap["page"]
    for e in p["tx_lanes"]:
        i = e["lane"]
        for f in ("falls", "dn_coinc"):
            a = T.CP_TX + T.CP_STRIDE * i + T.TX_FIELDS.index(f)
            if raw.get(a, 0) != e[f]:
                raise Bad("die %s tx lane %d %s %d != page_raw[%d] %d" % (die, i, f, e[f], a, raw.get(a, 0)))
    for e in p["rx_lanes"]:
        i = e["lane"]
        for f in ("falls", "dn_coinc"):
            a = T.CP_RX + T.CP_STRIDE * i + T.RX_FIELDS.index(f)
            if raw.get(a, 0) != e[f]:
                raise Bad("die %s rx lane %d %s %d != page_raw[%d] %d" % (die, i, f, e[f], a, raw.get(a, 0)))
        for b, name in enumerate(bins_of(e["dn_hist"])):
            a = T.CP_DNH + T.CP_STRIDE * i + b
            if raw.get(a, 0) != e["dn_hist"].get(name):
                raise Bad("die %s rx lane %d dn_hist %s %s != page_raw[%d] %d"
                          % (die, i, name, e["dn_hist"].get(name), a, raw.get(a, 0)))


def load(path):
    try:
        with open(path) as f:
            r = json.load(f)
    except (OSError, ValueError) as e:
        raise Bad("%s: unreadable (%s)" % (path, e))
    if r.get("mode") != "tp3":
        raise Bad("%s: mode %r, not a jc_loop --tp3 record" % (path, r.get("mode")))
    if not r.get("started"):
        raise Bad("%s: the run never wrote a TP START (no counters)" % path)
    if "counters" not in r:
        raise Bad("%s: no counters (%s)" % (path, r.get("counters_error", "missing")))
    dies = r.get("dies")
    if not isinstance(dies, list) or len(dies) != 2:
        raise Bad("%s: dies %r" % (path, dies))
    for d in dies:
        s = r["counters"].get(d)
        if s is None or "page" not in s:
            raise Bad("%s: die %s has no counter page" % (path, d))
        if not s["page"].get("magic_ok"):
            raise Bad("%s: die %s counter page magic %s" % (path, d, s["page"].get("magic")))
        if s.get("role") != r["roles"][d]:
            raise Bad("%s: die %s snapshot role %r, run role %r" % (path, d, s.get("role"), r["roles"][d]))
        try:
            check_raw(s, d)
        except Bad as e:
            raise Bad("%s: %s" % (path, e))
    d0, d1 = dies
    m = r["masks"]
    if m[d0]["tx_en"] != m[d1]["rx_en"] or m[d1]["tx_en"] != m[d0]["rx_en"]:
        raise Bad("%s: masks disagree: %s tx %#x / %s rx %#x, %s tx %#x / %s rx %#x"
                  % (path, d0, m[d0]["tx_en"], d1, m[d1]["rx_en"], d1, m[d1]["tx_en"], d0, m[d0]["rx_en"]))
    return r


def lanes_of(r, warn):
    """Per enabled lane: dict(dir, lane, tx_die, rx_die, ch/core both sides, tx_falls, downs,
    dn_coinc_tx, dn_coinc_rx, hist). Disabled lanes with nonzero counters go to `warn`."""
    dies = r["dies"]
    out = []
    for dname, k in DIRS:
        txd, rxd = dies[k], dies[1 - k]
        mask = r["masks"][txd]["tx_en"]
        tx = {e["lane"]: e for e in r["counters"][txd]["page"]["tx_lanes"]}
        rx = {e["lane"]: e for e in r["counters"][rxd]["page"]["rx_lanes"]}
        for i in sorted(set(tx) | set(rx)):
            t, x = tx.get(i), rx.get(i)
            if not mask >> i & 1:
                nz = [("tx.falls", t and t["falls"]), ("rx.falls", x and x["falls"]),
                      ("rx.dn_hist", x and sum(x["dn_hist"].values()))]
                nz = ["%s=%d" % (n, v) for n, v in nz if v]
                if nz:
                    warn.append("dir=%s lane=%d is masked off but counted %s" % (dname, i, ",".join(nz)))
                continue
            if t is None or x is None:
                raise Bad("dir=%s lane=%d enabled but %s has no entry" % (dname, i, "TX" if t is None else "RX"))
            out.append(dict(dir=dname, lane=i, tx_die=txd, rx_die=rxd, tx_ch=t.get("ch"), tx_core=t.get("core"),
                            rx_ch=x.get("ch"), rx_core=x.get("core"), tx_falls=t["falls"], downs=x["falls"],
                            dn_coinc_tx=t["dn_coinc"], dn_coinc_rx=x["dn_coinc"],
                            hist=dict(x["dn_hist"])))
    return out


def rate(n, dur):
    return None if dur is None or dur <= 0 else n / dur


def fmt(v, p="%.4g"):
    return "NA" if v is None else p % v


def frac(a, b):
    return None if not b else a / b


def tail(h):
    occ = [b for b in bins_of(h) if h[b]]
    return occ[-1] if occ else "none"


def hist_s(h):
    return " ".join("%s=%d" % (b, h[b]) for b in bins_of(h))


def durations(a):
    out = {}
    for log in a.ctxtest_log or ():
        try:
            txt = open(log).read()
        except OSError as e:
            raise Bad("--ctxtest-log %s: %s" % (log, e))
        for tag, s in CTX_END.findall(txt):
            out[tag] = (float(s), "ctxtest_wall_upper_bound")
    for item in a.duration_s or ():
        tag, _, s = item.partition("=")
        try:
            v = float(s)
        except ValueError:
            raise Bad("--duration-s %r: want TAG=SECONDS" % item)
        if not tag or v <= 0:
            raise Bad("--duration-s %r: want TAG=SECONDS > 0" % item)
        out[tag] = (v, "given")
    return out


def lane_line(scope, e, dur):
    return ("JCTP3_LANES_LANE scope=%s dir=%s lane=%d tx=%s:ch%s:core%s rx=%s:ch%s:core%s downs=%d "
            "downs_per_s=%s tx_falls=%d tx_falls_per_s=%s open=%d dn_coinc_tx=%d coinc_frac_tx=%s "
            "dn_coinc_rx=%d coinc_frac_rx=%s tail=%s"
            % (scope, e["dir"], e["lane"], e["tx_die"], e["tx_ch"], e["tx_core"], e["rx_die"], e["rx_ch"],
               e["rx_core"], e["downs"], fmt(rate(e["downs"], dur)), e["tx_falls"],
               fmt(rate(e["tx_falls"], dur)), e["downs"] - sum(e["hist"].values()), e["dn_coinc_tx"],
               fmt(frac(e["dn_coinc_tx"], e["tx_falls"]), "%.3f"), e["dn_coinc_rx"],
               fmt(frac(e["dn_coinc_rx"], e["downs"]), "%.3f"), tail(e["hist"])))


def coinc_by_die(lanes):
    """{die: [dn_coinc, falls]} over each die's enabled lanes (its TX lanes and its RX lanes)."""
    c = {}
    for e in lanes:
        t = c.setdefault(e["tx_die"], [0, 0]); t[0] += e["dn_coinc_tx"]; t[1] += e["tx_falls"]
        x = c.setdefault(e["rx_die"], [0, 0]); x[0] += e["dn_coinc_rx"]; x[1] += e["downs"]
    return c


def emit_scope(scope, lanes, dur, warn, res):
    hs = {}
    for e in lanes:
        print(lane_line(scope, e, dur))
        print("JCTP3_LANES_HIST scope=%s dir=%s lane=%d %s" % (scope, e["dir"], e["lane"], hist_s(e["hist"])))
        o = e["downs"] - sum(e["hist"].values())
        if abs(o) > 1:
            warn.append("scope=%s dir=%s lane=%d downs %d but %d binned (open %d; at most one down can be "
                        "open at the snapshot)" % (scope, e["dir"], e["lane"], e["downs"], sum(e["hist"].values()), o))
        for d in ("AB", "BA", "all"):
            if d == "all" or e["dir"] == d:
                h = hs.setdefault(d, {b: 0 for b in bins_of(e["hist"])})
                if bins_of(h) != bins_of(e["hist"]):
                    raise Bad("scope=%s mixes down-histogram edges (page versions)" % scope)
                for b in bins_of(h):
                    h[b] += e["hist"][b]
    for d in ("AB", "BA", "all"):
        if d in hs:
            n = sum(e["downs"] for e in lanes if d == "all" or e["dir"] == d)
            print("JCTP3_LANES_HIST scope=%s dir=%s lane=sum downs=%d downs_per_s=%s %s tail=%s"
                  % (scope, d, n, fmt(rate(n, dur)), hist_s(hs[d]), tail(hs[d])))
    cd = coinc_by_die(lanes)
    for die in sorted(cd):
        print("JCTP3_LANES_COINC scope=%s die=%s dn_coinc=%d falls=%d coinc_frac=%s"
              % (scope, die, cd[die][0], cd[die][1], fmt(frac(*cd[die]), "%.3f")))
    res.append(dict(scope=scope, duration_s=dur, lanes=lanes, hist_sum=hs,
                    coinc={d: dict(dn_coinc=v[0], falls=v[1]) for d, v in cd.items()}))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("files", nargs="+")
    ap.add_argument("--ctxtest-log", action="append", help="jc_ctxtest log: CTXTEST_RUN <tag> end ... <n> s")
    ap.add_argument("--duration-s", action="append", help="TAG=SECONDS of the run's TP START to snapshot")
    ap.add_argument("--json", default=None)
    a = ap.parse_args(argv)
    warn = []
    try:
        durs = durations(a)
        recs = [(p, tag_of(p), load(p)) for p in a.files]
        tags = [t for _, t, _ in recs]
        if len(set(tags)) != len(tags):
            raise Bad("two files share a tag (%s): durations would be ambiguous" % ",".join(tags))
        files, total, res = [], {}, []
        all_dur = 0.0
        for p, tag, r in recs:
            lanes = lanes_of(r, warn)
            dur, src = durs.get(tag, (None, "none"))
            if dur is None:
                all_dur = None
            elif all_dur is not None:
                all_dur += dur
            d0, d1 = r["dies"]
            clean = r.get("verdict", "").startswith("JCLOOP_DONE")
            print("JCTP3_LANES_FILE tag=%s file=%s verdict_clean=%d ids=%s prompt_len=%s ab=%#x ba=%#x "
                  "duration_s=%s duration_src=%s verdict=%r"
                  % (tag, p, clean, (r.get("ids") or {}).get(d0, "NA"), r.get("prompt_len", "NA"),
                     r["masks"][d0]["tx_en"], r["masks"][d1]["tx_en"], fmt(dur, "%g"), src, r.get("verdict")))
            if not clean:
                warn.append("tag=%s did not finish clean (%s): its counters are included" % (tag, r.get("verdict")))
            emit_scope(tag, lanes, dur, warn, res)
            files.append(dict(tag=tag, file=p, verdict=r.get("verdict"), clean=clean, duration_s=dur,
                              duration_src=src, ab=r["masks"][d0]["tx_en"], ba=r["masks"][d1]["tx_en"]))
            for e in lanes:
                k = (e["dir"], e["lane"])
                if k not in total:
                    total[k] = dict(e, tx_falls=0, downs=0, dn_coinc_tx=0, dn_coinc_rx=0,
                                    hist={b: 0 for b in bins_of(e["hist"])}, files=0)
                t = total[k]
                if (t["tx_die"], t["rx_die"], t["tx_core"], t["rx_core"]) != (e["tx_die"], e["rx_die"], e["tx_core"], e["rx_core"]):
                    raise Bad("dir=%s lane=%d maps to different dies/cores across files" % k)
                for f in ("tx_falls", "downs", "dn_coinc_tx", "dn_coinc_rx"):
                    t[f] += e[f]
                if bins_of(t["hist"]) != bins_of(e["hist"]):
                    raise Bad("dir=%s lane=%d: files with different down-histogram edges (page versions)" % k)
                for b in bins_of(t["hist"]):
                    t["hist"][b] += e["hist"][b]
                t["files"] += 1
        if len(recs) > 1:
            part = [k for k, t in total.items() if t["files"] != len(recs)]
            if part:
                warn.append("lanes enabled in only some files (their ALL downs/s uses the summed duration "
                            "of every file): %s" % ",".join("%s%d" % k for k in sorted(part)))
            emit_scope("ALL", [total[k] for k in sorted(total)], all_dur, warn, res)
        win = dn_win_us()
        print("JCTP3_LANES_MISSING run_duration: the record has no start/end time or cycle count; downs/s "
              "uses --duration-s or --ctxtest-log (wall span incl. run_prompt --open-only: downs/s a LOWER bound)")
        print("JCTP3_LANES_MISSING down_durations: only the RX lane's 8-bin histogram (edges %s us, binned when "
              "the down ends); no individual durations, no maximum, nothing resolved beyond %d us"
              % (",".join(map(str, T.DN_EDGES)), T.DN_EDGES[-1]))
        print("JCTP3_LANES_MISSING tx_down_histogram: TX lanes record falls and dn_coinc only")
        print("JCTP3_LANES_MISSING down_times: no timestamps per down: no rate over the run and no cross-die "
              "coincidence (dn_coinc compares the lanes of one die)")
        print("JCTP3_LANES_MISSING dn_coinc_window: not in the record; DN_WIN_US default %s us read from "
              "rtl/tp_card_link.vhd on disk, not from the card" % ("NA" if win is None else win))
        for w in warn:
            print("JCTP3_LANES_WARN %s" % w)
        if a.json:
            with open(a.json, "w") as f:
                json.dump(dict(files=files, scopes=res, warnings=warn, dn_win_us_rtl=win,
                               bins=(bins_of(next(iter(total.values()))["hist"]) if total else BINS)),
                          f, indent=1, sort_keys=True)
        print("JCTP3_LANES_DONE files=%d lanes=%d duration=%s warnings=%d"
              % (len(recs), len(total), "all" if all_dur is not None else
                 ("partial" if any(f["duration_s"] is not None for f in files) else "none"), len(warn)))
        return 0
    except Bad as e:
        print("JCTP3_LANES_FAIL %s" % e)
        return 1


if __name__ == "__main__":
    sys.exit(main())
