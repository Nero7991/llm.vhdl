#!/usr/bin/env python3
"""sim/capath/mutate_capath.py -- anchored mutants against the card A path bench.

    python3 sim/capath/mutate_capath.py sim/capath/mutants.json [TAG ...]

The JSON has `rows`; each row: `tag`, `expect` (PASS or KILLED), `configs` (CAPATH_CONFIGS for
sim/capath/run_capath.sh: "name:ghdl generics;..."), optional `file`/`old`/`new` (ONE anchored
patch: `old` must occur exactly once in the repo file, the patched copy is analysed in its
place through CAPATH_OVR) or `file`/`patches` (several such patches to the same file, in order), optional `kill_re` (a regex that must match a run log for a KILLED
row to count as killed BY THAT ORACLE; otherwise KILLED_ELSEWHERE).  A row with no `file` runs
the RTL as it is (controls, and stimulus-only teeth such as BAD_STEP).
Prints `MUTROW <tag> <expect> <got> <why>` per row and `MUTANTS_OK <n>` or `MUTANTS_FAIL <n>`.
Scratch: /mnt/storage/fk33_builds/scratch/cardapath/mut_<time>/<tag>; nothing is deleted.
"""
import glob, json, os, re, subprocess, sys, time

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ROOT = os.environ.get("MUTATE_ROOT", "/mnt/storage/fk33_builds/scratch/cardapath")
# MUTATE_REPO: run against a snapshot (git archive) instead of this checkout (long runs)
REPO = os.environ.get("MUTATE_REPO", REPO)


def run_row(row, base):
    d = os.path.join(base, row["tag"])
    os.makedirs(d)
    env = dict(os.environ)
    env["CAPATH_WORK"] = os.path.join(d, "w")
    env["CAPATH_CONFIGS"] = row["configs"]
    if row.get("file"):
        src = open(os.path.join(REPO, row["file"])).read()
        # one anchored patch (`old`/`new`), or several in the same file (`patches`: a list of
        # [old, new], applied in order, each anchor exactly once in the text it is applied to)
        pats = row.get("patches") or [[row["old"], row["new"]]]
        for old, new in pats:
            n = src.count(old)
            if n != 1:
                return "BADMUT(anchor x%d)" % n
            src = src.replace(old, new)
        mf = os.path.join(d, os.path.basename(row["file"]))
        open(mf, "w").write(src)
        env["CAPATH_OVR"] = "%s=%s" % (row["file"], mf)
    with open(os.path.join(d, "log"), "w") as log:
        r = subprocess.run(["bash", os.path.join(REPO, "sim/capath/run_capath.sh")],
                           stdout=log, stderr=subprocess.STDOUT, env=env)
    out = open(os.path.join(d, "log")).read()
    if "CAPATH_ROW FAIL: analysis" in out:
        return "BADMUT(analysis)" if row.get("file") else "DID_NOT_ANALYZE"
    if re.search(r"^CAPATH_ROW PASS", out, re.M) and r.returncode == 0:
        return "PASS"
    if row.get("kill_re"):
        logs = "".join(open(f, errors="replace").read()
                       for f in glob.glob(os.path.join(d, "w", "run_*.log")))
        if not re.search(row["kill_re"], logs, re.M):
            return "KILLED_ELSEWHERE"
    return "KILLED"


def main():
    cfg = json.load(open(sys.argv[1]))
    only = set(sys.argv[2:])
    base = os.path.join(ROOT, "mut_%d" % int(time.time()))
    os.makedirs(base)
    print("MUTATE_BASE %s" % base, flush=True)
    bad = 0
    n = 0
    for row in cfg["rows"]:
        if only and row["tag"] not in only:
            continue
        t0 = time.time()
        got = run_row(row, base)
        n += 1
        ok = got == row["expect"]
        bad += not ok
        print("MUTROW %s %s %s %ds %s" % (row["tag"], row["expect"], got, time.time() - t0,
                                          row.get("why", "")), flush=True)
    print(("MUTANTS_OK %d" % n) if bad == 0 else ("MUTANTS_FAIL %d" % bad))
    sys.exit(0 if bad == 0 else 1)


if __name__ == "__main__":
    main()
