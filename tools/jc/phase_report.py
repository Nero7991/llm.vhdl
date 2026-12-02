#!/usr/bin/env python3
"""tools/jc/phase_report.py -- the per-token host breakdown from a jc_loop.py --phase-log file
(spec docs/superpowers/specs/2026-12-02-jc-host-relay-design.md, section 1).

    phase_report.py PHASE.jsonl [--fabric-ms MS] [--skip N]

The phase log has one JSON line per broker call ({"t","dt","die","op","off",...}: t is the
monotonic time the request was sent, dt its round trip) and one per loop event ({"t","ev",...}:
tok_seen, next_tok, pause_seen, resend, housekeep). Printed, one line-anchored sentinel each:

  PHASE_CALLS        calls, their total time, and the mean round trip by kind (rd32, wr32, rdn,
                     each split by whether it followed a call to the other die)
  PHASE_TOKENS       relayed tokens counted (next_tok events), after --skip N
  PHASE_MS_PER_TOKEN median and mean next_tok-to-next_tok interval: the host-visible token time
  PHASE_RELAY_MS     per token, the time from the END of the read that saw the new id (tok_seen)
                     to the end of the NEXT_TOKEN write (next_tok), plus that read's own round
                     trip: the measured part of the relay. The id became visible somewhere
                     between the previous count read and this one: half that gap is printed as
                     PHASE_DETECT_MS (an ESTIMATE of the mean unseen wait, uniform phase)
  PHASE_RESEND_MS    per RESEND, pause_seen to the end of the RESEND pulse, plus the detecting
                     read; and RESENDs per token
  PHASE_HOST_MS      (with --fabric-ms) PHASE_MS_PER_TOKEN's median minus the fabric time

The tool reports what the log measured; it does not model anything. NO HARDWARE.
"""
import argparse, json, statistics, sys

COUNT_OFFS = {0x20060, 0x20018}       # OUT_COUNT and N_GEN (same register), rd32 or a block from 0x060


def load(path):
    calls, evs = [], []
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        e = json.loads(line)
        (evs if "ev" in e else calls).append(e)
    return calls, evs


def kind(c, prev):
    sw = prev is not None and prev.get("die") != c.get("die")
    return "%s%s" % (c.get("op"), " after-switch" if sw else "")


def med(xs):
    return statistics.median(xs) if xs else float("nan")


def mean(xs):
    return statistics.fmean(xs) if xs else float("nan")


def report(calls, evs, fabric_ms=None, skip=0, out=sys.stdout):
    by = {}
    prev = None
    for c in calls:
        by.setdefault(kind(c, prev), []).append(c["dt"] * 1e3)
        prev = c
    tot = sum(c["dt"] for c in calls)
    parts = ", ".join("%s %d x %.2f ms" % (k, len(v), mean(v)) for k, v in sorted(by.items()))
    print("PHASE_CALLS %d calls, %.3f s: %s" % (len(calls), tot, parts), file=out)

    call_at = {c["call"]: c for c in calls}
    count_reads = [c for c in calls if c.get("off") in COUNT_OFFS and c.get("op") in ("rd32", "rdn")]
    nt = [e for e in evs if e["ev"] == "next_tok"][skip:]
    seen = {}
    for e in evs:
        if e["ev"] == "tok_seen":
            seen.setdefault(e["n"], e)
    relay, detect = [], []
    for e in nt:
        s = seen.get(e["n"])
        if s is None:
            continue
        rd = call_at.get(s["call"])              # the read that saw it: the call just before the event
        wr = call_at.get(e["call"])
        if rd is None or wr is None:
            continue
        relay.append((wr["t"] + wr["dt"] - rd["t"]) * 1e3)
        before = [c for c in count_reads if c["call"] < rd["call"] and c.get("die") == rd.get("die")]
        if before:
            detect.append((rd["t"] - before[-1]["t"]) * 1e3 / 2)
    gaps = [(b["t"] - a["t"]) * 1e3 for a, b in zip(nt, nt[1:])]
    print("PHASE_TOKENS %d" % len(nt), file=out)
    print("PHASE_MS_PER_TOKEN median %.1f mean %.1f" % (med(gaps), mean(gaps)), file=out)
    print("PHASE_RELAY_MS median %.1f mean %.1f (n %d)" % (med(relay), mean(relay), len(relay)), file=out)
    print("PHASE_DETECT_MS median %.1f mean %.1f (ESTIMATE: half the gap between count reads)"
          % (med(detect), mean(detect)), file=out)
    ps = [e for e in evs if e["ev"] == "pause_seen"]
    rs = [e for e in evs if e["ev"] == "resend"]
    rms = []
    for p in ps:
        r = next((x for x in rs if x["call"] >= p["call"]), None)
        rd, wr = call_at.get(p["call"]), (call_at.get(r["call"]) if r else None)
        if rd and wr:
            rms.append((wr["t"] + wr["dt"] - rd["t"]) * 1e3)
    print("PHASE_RESEND_MS median %.1f mean %.1f (n %d, %.2f per token)"
          % (med(rms), mean(rms), len(rms), len(rs) / max(1, len(nt))), file=out)
    if fabric_ms is not None:
        print("PHASE_HOST_MS %.1f (median token %.1f - fabric %.1f)" % (med(gaps) - fabric_ms, med(gaps), fabric_ms),
              file=out)
    return dict(tokens=len(nt), ms_per_token=med(gaps), relay=relay, resend=rms)


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("log")
    ap.add_argument("--fabric-ms", type=float)
    ap.add_argument("--skip", type=int, default=0, help="ignore the first N tokens (prefill edge)")
    a = ap.parse_args(argv)
    calls, evs = load(a.log)
    report(calls, evs, a.fabric_ms, a.skip)
    return 0


if __name__ == "__main__":
    sys.exit(main())
