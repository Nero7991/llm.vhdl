#!/usr/bin/env python3
"""hw/jc/host/jc_blanes_predict.py -- expected seam cycles per token with B at 16 lanes and
the narrow movers a beat wide (plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md
Task 22, spec 3.6).  HOST ONLY: reads text, touches no board.

    python3 hw/jc/host/jc_blanes_predict.py <bphase.txt> [--measured-a N --measured-b N]

<bphase.txt> is sim/bphase27.sh's output.  The model, stated so it can be wrong out loud:
a token's seam cycles change by the B jobs' change and by nothing else (the levers touch
no other unit's RTL), so

    predicted(die, lat) = base(die) - jobs(die) * (T[from @ lat] - T[to @ lat])

with T the bench's whole-job cycles (BPHASE_TOTAL: the mover phases plus the block's own
run, gdn_job_seq running them in series), `from` today's card (L4_N0) and `to` the levered
card (L16_N1), at the same HBM read latency `lat`.  The JC's read latency through its clock
converters is unmeasured (spec 5), so every swept latency (0, 40, 80) is printed and the
band they span is the prediction.  base and jobs default to jccard_ajob1d's MEASURED p3
token (docs/debugging/2026-11-20_jc-a-job-overhead-silicon.md: 19,285,763 and 18,217,913
seam cycles; the 2026-11-20 breakdown: 25 and 23 B_JOB steps).

THE A TERM (spec rev 4 section 2.8; plan Task 22 ruling 2026-11-30).  "Only B's jobs
change" stopped being true when the levers card moved aclk_a from 450 to 400 MHz: A's
aclk_a-bound cycles stretch by --aclk-from / --aclk-to.  So

    predicted(die, lat) = base(die) - jobs(die) * saving(lat) + aterm(die)
    aterm(die) = round(awin(die) * (aclk_from / aclk_to - 1))      (0 when the clocks match)

ASSUMPTION, stated so it can be wrong: an A job's ENGINE WINDOW (the breakdown's `A.win`:
engine register 0x12034, the S_WAIT window from the job's start to its done, counted on
clk_core) is the part that runs on aclk_a and scales with it: the weight stream from A's
HBM ports and the MACs behind them (A's width sits at the port ceiling, which scales with
clock).  A's per-job CONTROL (`A.ctl` = the job's duration minus its window: the x copy-in,
the drain, descriptor fetch and issue) runs on clk_core and does not scale; nor does any
other unit (B's adapter, C, the VEC_* jobs).  The window also holds a few clk_core cycles of
crossing handshake per job, which do not scale, so the term is an UPPER bound by at most
jobs x that overhead x 0.125: the smallest window measured is 136 cycles, so at most
306 x 136 x 0.125 = 5,202 cycles on die A (DERIVED, a bound, not a measurement).
awin defaults are MEASURED (the 2026-11-20 breakdown sweep on jccard_ajob1d, p3,
/mnt/storage/fk33_builds/breakdown_ajob_2026-11-20/runs/analysis.txt): die A A.win
2,553,281 (306 jobs); die B A.win 2,397,924 (286 jobs) + A_lmhead.win 251,660 (15 windows)
= 2,649,584.  The term is DERIVED.

CLOCKS TAG.  sim/bphase27x.sh writes `BPHASE_TOTAL_NS <row>_lat<ns>ns <ns> clocks=<tag>`
(a2500_b5000 for the rev 4 card).  --clocks <tag> refuses any NS row whose tag differs or is
missing, so a 450/225 profile cannot stand in for the 400/200 one.

Prints (anchored):
  PREDICT_JOB lat <L> from <T> to <T> saving <S>
  PREDICT_LEVER <lanes|nwide> lat 40 saving <S>      (each lever alone, for the record)
  PREDICT_CONSIST lat <L> card_job <J> bench_job <T> residual <J-T>
                                     (today's card job, MEASURED by the 2026-11-20 breakdown,
                                      minus the bench's L4_N0 job: the adapter's copy-in and
                                      drain plus any bench-to-card difference; a record)
  PREDICT_CLOCKS to <row> clocks <tag|none>
  PREDICT_ATERM die <D> cycles <n> source <awin> x (<from>/<to> - 1)
  PREDICT die <D> lat <L> predicted <P> pair_tok_s <x.xxx>
  PREDICT_CHECK die <D> measured <M> band <lo>..<hi> outside <d> OK|OFF   (with --measured-*)
  PREDICT_DONE off <n>
A measured value is OK when it lies within --tol (default 2000, spec 3.4's "about 2k") of
the band [min, max] over the swept latencies.
"""
import argparse
import re
import sys

LATS = (0, 40, 80)


def read_totals(paths, mhz=125.0, clocks=None, tags=None):
    """{(row, clk_core latency): clk_core-equivalent cycles}.  BPHASE_TOTAL lines are
    clk_core cycles already; BPHASE_TOTAL_NS lines (rev 2, three clocks) are converted at
    `mhz`, their latency from ns to the clk_core cycles it equals."""
    tot = {}
    tags = {} if tags is None else tags
    for path in paths:
        for line in open(path):
            m = re.match(r"^BPHASE_TOTAL (L\d+_N[01])_lat(\d+) (\d+)\s*$", line)
            if m:
                tot[(m.group(1), int(m.group(2)))] = int(m.group(3))
                continue
            m = re.match(r"^BPHASE_TOTAL_NS (\w+?)_lat(\d+)ns (\d+(?:\.\d+)?)"
                         r"(?: clocks=(\w+))?\s*$", line)
            if m:
                tag = m.group(4) or "none"
                if clocks is not None and tag != clocks:
                    raise SystemExit("PREDICT_FAIL %s: row %s_lat%sns has clocks %s, not %s"
                                     % (path, m.group(1), m.group(2), tag, clocks))
                tags[m.group(1)] = tag
                lat = int(m.group(2)) * mhz / 1000.0
                if abs(lat - round(lat)) > 1e-6:
                    raise SystemExit("PREDICT_FAIL %s: lat %s ns is not a whole clk_core cycle"
                                     % (path, m.group(2)))
                tot[(m.group(1), int(round(lat)))] = int(round(float(m.group(3)) * mhz / 1000.0))
    return tot


def aterm(awin, aclk_from, aclk_to):
    """A's aclk_a-bound window stretched by aclk_from/aclk_to, in clk_core cycles (rounded
    half up, integer arithmetic): awin * (aclk_from - aclk_to) / aclk_to."""
    num = awin * (aclk_from - aclk_to)
    return (2 * num + aclk_to) // (2 * aclk_to)


def predict(tot, base, jobs, src="L4_N0", dst="L16_N1", at=None):
    """{lat: (saving_per_job, {die: predicted})} for every latency both rows have."""
    at = at or {d: 0 for d in base}
    out = {}
    for lat in LATS:
        if (src, lat) in tot and (dst, lat) in tot:
            s = tot[(src, lat)] - tot[(dst, lat)]
            out[lat] = (s, {d: base[d] - jobs[d] * s + at[d] for d in base})
    return out


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("bphase", nargs="+")
    ap.add_argument("--to", default="L16_N1")
    ap.add_argument("--clocks")
    ap.add_argument("--awin-a", type=int, default=2553281)
    ap.add_argument("--awin-b", type=int, default=2397924 + 251660)
    ap.add_argument("--aclk-from", type=int, default=450)
    ap.add_argument("--aclk-to", type=int, default=400)
    ap.add_argument("--base-a", type=int, default=19285763)
    ap.add_argument("--base-b", type=int, default=18217913)
    ap.add_argument("--jobs-a", type=int, default=25)
    ap.add_argument("--jobs-b", type=int, default=23)
    ap.add_argument("--measured-a", type=int)
    ap.add_argument("--measured-b", type=int)
    ap.add_argument("--tol", type=int, default=2000)
    ap.add_argument("--mhz", type=float, default=125.0)
    ap.add_argument("--card-job", type=int, default=459417)
    a = ap.parse_args(argv[1:])
    tags = {}
    tot = read_totals(a.bphase, a.mhz, a.clocks, tags)
    base = {"A": a.base_a, "B": a.base_b}
    jobs = {"A": a.jobs_a, "B": a.jobs_b}
    awin = {"A": a.awin_a, "B": a.awin_b}
    at = {d: aterm(awin[d], a.aclk_from, a.aclk_to) for d in base}
    pr = predict(tot, base, jobs, dst=a.to, at=at)
    if 40 not in pr:
        print("PREDICT_FAIL %s has no L4_N0_lat40 and %s_lat40 pair" % (" ".join(a.bphase), a.to))
        return 1
    for lat in sorted(pr):
        print("PREDICT_JOB lat %d from %d to %d saving %d"
              % (lat, tot[("L4_N0", lat)], tot[(a.to, lat)], pr[lat][0]))
    for name, dst in (("lanes", "L16_N0"), ("nwide", "L4_N1")):
        if (dst, 40) in tot:
            print("PREDICT_LEVER %s lat 40 saving %d" % (name, tot[("L4_N0", 40)] - tot[(dst, 40)]))
    for lat in sorted(pr):
        t = tot[("L4_N0", lat)]
        print("PREDICT_CONSIST lat %d card_job %d bench_job %d residual %d"
              % (lat, a.card_job, t, a.card_job - t))
    print("PREDICT_CLOCKS to %s clocks %s" % (a.to, tags.get(a.to, "none")))
    for d in "AB":
        print("PREDICT_ATERM die %s cycles %d source A.win %d x (%d/%d - 1)"
              % (d, at[d], awin[d], a.aclk_from, a.aclk_to))
    for lat in sorted(pr):
        p = pr[lat][1]
        for d in "AB":
            print("PREDICT die %s lat %d predicted %d pair_tok_s %.3f"
                  % (d, lat, p[d], a.mhz * 1e6 / (p["A"] + p["B"])))
    off = 0
    meas = {"A": a.measured_a, "B": a.measured_b}
    for d in "AB":
        if meas[d] is None:
            continue
        vals = [pr[lat][1][d] for lat in pr]
        lo, hi = min(vals), max(vals)
        outside = max(lo - meas[d], meas[d] - hi, 0)
        ok = outside <= a.tol
        off += 0 if ok else 1
        print("PREDICT_CHECK die %s measured %d band %d..%d outside %d %s"
              % (d, meas[d], lo, hi, outside, "OK" if ok else "OFF"))
    print("PREDICT_DONE off %d" % off)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
