#!/usr/bin/env python3
"""sim/mutate_rows.py -- anchored source mutants against one GHDL bench.

    python3 sim/mutate_rows.py sim/mutants/<unit>.json

The JSON names the bench (`tb`), its analysis closure in order (`deps`), committed vector
files to link into the run directory (`vectors`), extra run arguments (`generics`), a
`stop_time`, and `rows`. Each row patches ONE anchor (`old` must occur exactly once in
`file`) in a scratch copy, analyzes the closure into a fresh directory and runs the bench.
PASS = exit 0 and the line `(report note): PASS: <tb> checks=`; anything else is KILLED,
unless the row names the oracle that must kill it (`kill_re`, a regex searched in the run's
output) and the output does not match: that is KILLED_ELSEWHERE (a range error, an
assertion or a timeout did the killing), which a row expecting KILLED does not accept.
A row whose anchor does not match once, or whose patched file does not analyze, is BADMUT.
Row Z0 (no patch) must PASS. Prints `MUTROW <tag> <expect> <got> <why>` per row and ends
`MUTANTS_OK <n>` when every row got what it expected, `MUTANTS_FAIL <n bad>` otherwise.
Scratch: a new directory per run under /mnt/storage/fk33_builds/scratch; nothing is deleted.

Two optional keys (plan 2026-11-23-b-lanes-nwide Task 4): `pass_re`, a regex for a bench
whose success line is not `PASS: <tb> checks=` (searched in the run's output, exit 0 still
required); and `vectorgen`, a list of {"c": "ref/<x>.c", "out": <file>, "args": [..]}:
each C reference is compiled once per run (cc -O2 -w -I ref, -lm), run in the run's root
as `<gen> <out> <args>`, and its output linked into every row's run directory.
"""
import json, os, re, subprocess, sys, time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GHDL = os.environ.get("GHDL", "ghdl")
ROOT = os.environ.get("MUTATE_ROOT", "/mnt/storage/fk33_builds/scratch")


def run_row(cfg, row, base):
    d = os.path.join(base, row["tag"])
    work, run = os.path.join(d, "work"), os.path.join(d, "run")
    os.makedirs(work)
    os.makedirs(run)
    for v in cfg.get("vectors", []):
        os.symlink(os.path.join(REPO, v), os.path.join(run, os.path.basename(v)))
    for g in cfg.get("vectorgen", []):
        os.symlink(os.path.join(base, g["out"]), os.path.join(run, g["out"]))
    files = []
    if row.get("file") and row["file"] not in cfg["deps"]:
        return "BADMUT(file not in deps)"
    for f in cfg["deps"]:
        src = os.path.join(REPO, f)
        if row.get("file") == f:
            s = open(src).read()
            n = s.count(row["old"])
            if n != 1:
                return "BADMUT(anchor x%d)" % n
            src = os.path.join(d, os.path.basename(f))
            open(src, "w").write(s.replace(row["old"], row["new"]))
        files.append(src)
    with open(os.path.join(d, "log"), "w") as log:
        for f in files:
            r = subprocess.run([GHDL, "-a", "--std=08", "-frelaxed", "--workdir=" + work, f],
                               stdout=log, stderr=subprocess.STDOUT)
            if r.returncode != 0:
                return "BADMUT(analysis)" if row.get("file") else "DID_NOT_ANALYZE"
        cmd = ([GHDL, "-r", "--std=08", "-frelaxed", "--workdir=" + work, cfg["tb"]]
               + cfg.get("generics", []) + ["--max-stack-alloc=0",
                                            "--stop-time=" + cfg.get("stop_time", "100ms")])
        try:
            r = subprocess.run(cmd, cwd=run, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               timeout=cfg.get("timeout_s", 1800))
            out, rc = r.stdout.decode(errors="replace"), r.returncode
        except subprocess.TimeoutExpired:
            out, rc = "TIMEOUT\n", -1
        log.write(out)
    pat = cfg.get("pass_re") or (r"\(report note\): PASS: %s checks=" % re.escape(cfg["tb"]))
    ok = rc == 0 and re.search(pat, out)
    if ok:
        return "PASS"
    # a row may name the oracle that must do the killing: a kill by anything else (a range
    # error, an assertion, a timeout) is reported as KILLED_ELSEWHERE, not as KILLED
    if row.get("kill_re") and not re.search(row["kill_re"], out):
        return "KILLED_ELSEWHERE"
    return "KILLED"


def main(argv):
    cfg = json.load(open(argv[1]))
    base = os.path.join(ROOT, "mutate_%s_%s_%d" % (cfg["tb"], time.strftime("%Y%m%d_%H%M%S"), os.getpid()))
    os.makedirs(base)
    print("MUTATE_ROOT %s" % base)
    for i, g in enumerate(cfg.get("vectorgen", [])):
        exe = os.path.join(base, "vecgen%d" % i)
        r = subprocess.run(["cc", "-O2", "-w", "-I", os.path.join(REPO, "ref"), "-o", exe,
                            os.path.join(REPO, g["c"]), "-lm"])
        r2 = r.returncode == 0 and subprocess.run([exe, g["out"]] + list(g.get("args", [])), cwd=base,
                                                  stdout=subprocess.DEVNULL).returncode == 0
        if not r2 or not os.path.isfile(os.path.join(base, g["out"])):
            print("MUTATE_VECTORGEN_FAIL %s -> %s" % (g["c"], g["out"]))
            return 1
        print("MUTATE_VECTORGEN %s -> %s %s" % (g["c"], g["out"], " ".join(g.get("args", []))))
    bad, z0 = 0, False
    for row in cfg["rows"]:
        got = run_row(cfg, row, base)
        if row["tag"] == "Z0":
            z0 = got == "PASS"
        good = got == row["expect"]
        bad += 0 if good else 1
        print("MUTROW %s %s %s %s" % (row["tag"], row["expect"], got, row.get("why", "control")), flush=True)
    if not z0:
        bad += 1
        print("MUTROW Z0 missing or not PASS: no kill above means anything")
    print(("MUTANTS_OK %d" % len(cfg["rows"])) if bad == 0 else ("MUTANTS_FAIL %d" % bad))
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
