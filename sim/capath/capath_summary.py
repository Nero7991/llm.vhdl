#!/usr/bin/env python3
"""sim/capath/capath_summary.py -- the per-job anatomy of unit A on the card path, from the
CAPATH_T lines of sim/capath/tb_card_apath.vhd (docs/2026-12-10_card-apath-bench.md).

    python3 sim/capath/capath_summary.py RUN.log [RUN2.log ...]

Every number is in clk_core cycles (125 MHz) from the job's issue, as the bench MEASURED it.
The silicon census (breakdown_n1a, analyze_sweep.py) defines, per A step,
    dur   = issue to the next issue            a_win = the engine's CYCLES (0x34)
    a_ctl = dur - a_win,   CTL_CONST = a_ctl - (ceil(R/8)+2) - (2 if FLG_X_KEEP else ceil(C/8)+4)
and its mean CTL_CONST over 306 die-A jobs was 135.7.  `const` below is the same arithmetic on
the bench's own dur and CYCLES.  The segments split dur at every boundary the bench sees; the
ones inside CYCLES (cs..jd) are the window, the rest is the constant plus copy and drain.
cs (core_start as the array sees it) = jd - CYCLES (matvec_int4_desc_axi counts S_WAIT edges).
"""
import math, re, statistics, sys

SEG = [("issue->x_done", "iss", "xdone", "ctl"),
       ("x_done->AW1 (ga_desc S_GO, adapter, engctl accept)", "xdone", "aw1", "ctl"),
       ("AW1->GO taken by engine (3 AXI-Lite writes)", "aw1", "go", "ctl"),
       ("GO->descriptor AR", "go", "dar", "ctl"),
       ("descriptor AR->first beat", "dar", "dr0", "ctl"),
       ("descriptor beats (10)", "dr0", "drl", "ctl"),
       ("last desc beat->core_start (check, shape, codebook, start)", "drl", "cs", "ctl"),
       ("core_start->first weight AR (clk->aclk_a, tiles)", "cs", "war", "win"),
       ("first weight AR->first beat (HBM)", "war", "wr0", "win"),
       ("weight stream", "wr0", "wrl", "win"),
       ("last weight beat->first y beat (back end)", "wrl", "y0", "win"),
       ("y beats->job_done", "y0", "jd", "win"),
       ("job_done->drain start (adapter, ga_desc)", "jd", "dgo", "ctl"),
       ("drain", "dgo", "ddn", "ctl"),
       ("drain done->u_done", "ddn", "udn", "ctl"),
       ("u_done->next issue (D)", "udn", "nxt", "ctl")]


def parse(paths):
    jobs = []
    for p in paths:
        for line in open(p, errors="replace"):
            if not line.startswith("CAPATH_T "):
                continue
            t = line.split()
            d = {}
            i = 1
            while i + 1 < len(t):
                k, v = t[i], t[i + 1]
                try:
                    d[k] = float(v)
                except ValueError:
                    d[k] = None
                i += 2
            d["cs"] = d["jd"] - d["cyc"] if d.get("jd") is not None and d.get("cyc", -1) >= 0 else None
            d["file"] = p
            jobs.append(d)
    return jobs


def seg(d, a, b):
    if d.get(a) is None or d.get(b) is None:
        return None
    return d[b] - d[a]


def main():
    jobs = parse(sys.argv[1:])
    if not jobs:
        sys.exit("no CAPATH_T lines")
    print("%-4s %-4s %5s %5s %4s %6s %6s %6s %6s %7s" % ("aj", "step", "rows", "cols", "keep",
                                                         "dur", "cyc", "copyF", "drainF", "const"))
    consts = []
    for d in jobs:
        R, C, k = int(d["rows"]), int(d["cols"]), int(d["flag_keep"])
        copy_f = 2 if k else math.ceil(C / 8) + 4
        drain_f = math.ceil(R / 8) + 2
        smp = d.get("dgo") is None          # the lm_head (FLG_TO_SMP): no drain
        const = d["nxt"] - d["cyc"] - copy_f - drain_f
        d["const"] = const
        if not smp:
            consts.append(const)
        print("%-4d %-4d %5d %5d %4d %6.0f %6.0f %6d %6d %7.1f%s" % (
            d["aj"], d["step"], R, C, k, d["nxt"], d["cyc"], copy_f, drain_f, const,
            "  (lm_head: no drain, excluded)" if smp else ""))
    print()
    print("const (silicon definition): mean %.1f median %.1f min %.1f max %.1f over %d jobs"
          % (statistics.mean(consts), statistics.median(consts), min(consts), max(consts),
             len(consts)))
    print()
    print("%-62s %8s %8s %8s  %s" % ("segment", "mean", "min", "max", "in"))
    tot = 0
    for name, a, b, cls in SEG:
        v = [seg(d, a, b) for d in jobs if d.get("dgo") is not None]
        v = [x for x in v if x is not None]
        if not v:
            print("%-62s %8s" % (name, "-"))
            continue
        tot += statistics.mean(v)
        print("%-62s %8.2f %8.2f %8.2f  %s" % (name, statistics.mean(v), min(v), max(v), cls))
    print("%-62s %8.2f" % ("sum (= mean dur of the drained jobs)", tot))


if __name__ == "__main__":
    main()
