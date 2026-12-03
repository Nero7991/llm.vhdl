"""hw/jc/host/jc_bc_lane.sh --dry-run: the BC-250 broker lane and the between-sequence GDN
re-zero, checked without a board, a BMC, a broker or ssh.

    python3 -m pytest -q hw/jc/host/test_jc_bc_lane.py

The dry run prints the remote script (prefixed `DRYRUN| `) and runs nothing.  The remote
script is also run for real here, under bash, against FAKE python3/coe_load/broker
stand-ins on PATH, to check the gating logic (a failed zero must stop before the broker is
restarted, and the verdict is the anchored sentinel).
"""
import os, re, shutil, stat, subprocess, sys, tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "jc_bc_lane.sh")

ENV = dict(JC_BC="user@bc250.invalid", JC_BMC="192.0.2.1", JC_BCW="/home/user/jc27b_run",
           JC_BC_MAN0="/home/user/jc_models/qwen38-27b-card0-b0-32/manifest.json",
           JC_BC_MAN1="/home/user/jc_models/qwen38-27b-card1-b33-63/manifest.json")


def run(args, **over):
    env = {k: v for k, v in os.environ.items() if not k.startswith("JC_")}
    env.update(ENV)
    env.update(over)
    env = {k: v for k, v in env.items() if v is not None}
    return subprocess.run(["bash", SCRIPT] + args, env=env, capture_output=True, text=True,
                          timeout=60)


def remote_of(out):
    return "\n".join(l[len("DRYRUN| "):] for l in out.splitlines() if l.startswith("DRYRUN| "))


def test_rezero_dry_run_order_and_flags():
    p = run(["rezero", "--dry-run"])
    assert p.returncode == 0, p.stderr
    assert p.stdout.splitlines()[0] == "DRYRUN ssh user@bc250.invalid bash -s <<REMOTE"
    r = remote_of(p.stdout)
    tail = [l for l in r.splitlines() if re.match(r"^(stop_broker|zero_die|start_broker)$|^zero_die ", l)]
    assert tail == ["stop_broker", "zero_die 0 A", "zero_die 1 B", "start_broker"], tail
    assert 'tools/jc/coe_load.py load "$s"' in r and 'tools/jc/coe_load.py verify "$s"' in r
    assert '$W/card$1/side_gdn.json' in r
    # the die already holds the image: the zero is an append, and the default checkpoint
    # dir does not exist on the BC-250 (both MEASURED 2026-10-09)
    load = re.search(r'coe_load\.py load "\$s".*?\n.*?\n', r).group(0)
    assert "--append" in load and '--ckpt "$W/ckpt/' in load, load
    ver = re.search(r'coe_load\.py verify "\$s".*?\n.*?\n', r).group(0)
    assert "--append" not in ver and '--ckpt "$W/ckpt/' in ver, ver
    assert "--manifest A=/home/user/jc_models/qwen38-27b-card0-b0-32/manifest.json" in r
    assert "--manifest B=/home/user/jc_models/qwen38-27b-card1-b33-63/manifest.json" in r
    assert "--allow-image-read" not in r
    assert "kill -INT" in r
    for bad in ("pkill", "pgrep", "rm ", "/proc/$p/cmdline"):
        assert bad not in r, bad
    assert "readlink /proc/$p/exe" in r and "readlink /proc/$p/cwd" in r
    assert not re.search(r"^JCLANE_", p.stdout, re.M), "a dry run printed a sentinel"


def test_swapped_dies_and_start_stop():
    p = run(["rezero", "--dry-run"], JC_DIE0="B", JC_DIE1="A")
    r = remote_of(p.stdout)
    assert "zero_die 0 B" in r and "zero_die 1 A" in r
    assert "--manifest B=/home/user/jc_models/qwen38-27b-card0-b0-32/manifest.json" in r
    s = remote_of(run(["start", "--dry-run"]).stdout).splitlines()
    assert s[-2:] == ["start_broker", 'echo "JCLANE_DONE start"'], s[-2:]
    t = run(["stop", "--dry-run"], JC_BC_MAN0=None, JC_BC_MAN1=None)
    assert t.returncode == 0, t.stderr
    assert remote_of(t.stdout).splitlines()[-2:] == ["stop_broker", 'echo "JCLANE_DONE stop"']


def test_tilde_manifests_expand_on_the_bc250():
    p = run(["start", "--dry-run"], JC_BC_MAN0="~/jc_models/qwen38-27b-card0-b0-32/manifest.json",
            JC_BC_MAN1="~/jc_models/qwen38-27b-card1-b33-63/manifest.json")
    r = remote_of(p.stdout)
    assert '--manifest A="$HOME"/jc_models/qwen38-27b-card0-b0-32/manifest.json' in r, r
    assert '--manifest B="$HOME"/jc_models/qwen38-27b-card1-b33-63/manifest.json' in r
    # and bash really expands it: echo the argument through the same quoting
    line = [l for l in r.splitlines() if "--manifest A=" in l][0]
    arg = line.split("--manifest A=")[1].split()[0]
    out = subprocess.run(["bash", "-c", "printf %s " + arg], env=dict(os.environ, HOME="/h"),
                         capture_output=True, text=True).stdout
    assert out == "/h/jc_models/qwen38-27b-card0-b0-32/manifest.json", out


def test_refusals():
    assert run(["bogus"]).returncode == 2
    assert run([]).returncode == 2
    p = run(["rezero", "--dry-run"], JC_BMC=None)
    assert p.returncode == 2 and "JC_BMC is not set" in p.stderr
    p = run(["start", "--dry-run"], JC_BC_MAN1=None)
    assert p.returncode == 2 and "JC_BC_MAN1" in p.stderr
    p = run(["rezero", "--dry-run"], JC_BCW="/tmp/x")
    assert p.returncode == 2 and "not under /tmp" in p.stderr
    p = run(["rezero", "--dry-run"], JC_DIE0="A", JC_DIE1="A")
    assert p.returncode == 2


def _fake_bin(d, name, body):
    p = os.path.join(d, name)
    with open(p, "w") as f:
        f.write("#!/usr/bin/env bash\n" + body)
    os.chmod(p, os.stat(p).st_mode | stat.S_IEXEC)


@pytest.fixture
def scratch():
    """Not pytest's tmp_path: that is under /tmp, which the script refuses for JC_BCW."""
    base = os.path.expanduser("~/regress_scratch")
    os.makedirs(base, exist_ok=True)
    d = tempfile.mkdtemp(prefix="jclane", dir=base)
    yield __import__("pathlib").Path(d)
    shutil.rmtree(d, ignore_errors=True)


def _exec_remote(tmp_path, verify_ok, load_body=None, verify_body=None):
    """Run the rezero remote script under bash with python3 replaced by a stub that logs its
    argv, so the ORDER and the GATES are exercised, not just printed."""
    repo = tmp_path / "repo"; (repo / "tools/jc").mkdir(parents=True)
    w = tmp_path / "w"
    for n in (0, 1):
        (w / ("card%d" % n)).mkdir(parents=True)
        (w / ("card%d" % n) / "side_gdn.json").write_text("{}")
    bindir = tmp_path / "bin"; bindir.mkdir()
    log = tmp_path / "calls.log"
    _fake_bin(str(bindir), "python3", """
echo "$*" >> %s
case "$1 $2" in
  "tools/jc/coe_load.py load") echo "JCLOAD_DONE last=1 committed=1" ;;
  "tools/jc/coe_load.py verify") %s ;;
  "tools/jc/jc_broker.py serve") echo "JCBROKER_READY sock" ;;
esac
""" % (log, verify_body or ('echo "JCVERIFY_PASS 2 pieces, 0 bad"' if verify_ok
                             else 'echo "JCVERIFY_FAIL 2 pieces, 1 bad"')))
    if load_body:
        txt = (bindir / "python3").read_text().replace('echo "JCLOAD_DONE last=1 committed=1"', load_body)
        (bindir / "python3").write_text(txt)
    p = run(["rezero", "--dry-run"], JC_BC_REPO=str(repo), JC_BCW=str(w))
    assert p.returncode == 0, p.stderr
    script = remote_of(p.stdout)
    env = dict(os.environ, PATH=str(bindir) + ":" + os.environ["PATH"], HOME=str(tmp_path))
    q = subprocess.run(["bash", "-s"], input=script, env=env, capture_output=True, text=True,
                       timeout=60)
    calls = log.read_text().splitlines() if log.exists() else []
    return q, calls


def test_remote_rezero_runs_in_order(scratch):
    q, calls = _exec_remote(scratch, True)
    assert re.search(r"^JCLANE_DONE rezero$", q.stdout, re.M), q.stdout + q.stderr
    kinds = [" ".join(c.split()[:2]) + " " + c.split()[c.split().index("--die") + 1]
             if "--die" in c.split() else " ".join(c.split()[:2]) for c in calls]
    assert kinds == ["tools/jc/coe_load.py load A", "tools/jc/coe_load.py verify A",
                     "tools/jc/coe_load.py load B", "tools/jc/coe_load.py verify B",
                     "tools/jc/jc_broker.py serve"], kinds


def test_remote_rezero_stops_before_the_broker_on_a_bad_verify(scratch):
    q, calls = _exec_remote(scratch, False)
    assert re.search(r"^JCLANE_FAIL GDN zero verify on die A", q.stdout, re.M), q.stdout
    assert not re.search(r"^JCLANE_DONE", q.stdout, re.M)
    assert not any("jc_broker.py" in c for c in calls), calls


# The BMC drops CoE connections every ~290 s; a rezero that lost its link once must rerun the
# load (an append cannot --resume) or the verify, not fail the context test (2026-12-02)
_LOST = 'echo "JCLOAD_ABORT connection lost (TimeoutError: timed out)"'


def _once_then(n, tmp, first, then):
    """A stub body that prints `first` on the first call of counter `n`, `then` afterwards."""
    c = "%s/%s.count" % (tmp, n)
    return ('k=$(cat %s 2>/dev/null || echo 0); echo $((k+1)) > %s; '
            'if [ "$k" = 0 ]; then %s; else %s; fi' % (c, c, first, then))


def _kinds(calls):
    return [" ".join(c.split()[:2]) + " " + c.split()[c.split().index("--die") + 1]
            if "--die" in c.split() else " ".join(c.split()[:2]) for c in calls]


def test_remote_rezero_retries_a_lost_link(scratch):
    q, calls = _exec_remote(scratch, True,
                            load_body=_once_then("load", scratch, _LOST, 'echo "JCLOAD_DONE last=1 committed=1"'),
                            verify_body=_once_then("ver", scratch, _LOST, 'echo "JCVERIFY_PASS 2 pieces, 0 bad"'))
    assert re.search(r"^JCLANE_DONE rezero$", q.stdout, re.M), q.stdout + q.stderr
    assert _kinds(calls) == ["tools/jc/coe_load.py load A", "tools/jc/coe_load.py load A",
                             "tools/jc/coe_load.py verify A", "tools/jc/coe_load.py verify A",
                             "tools/jc/coe_load.py load B", "tools/jc/coe_load.py verify B",
                             "tools/jc/jc_broker.py serve"], _kinds(calls)


def test_remote_rezero_gives_up_after_three_lost_links(scratch):
    q, calls = _exec_remote(scratch, True, load_body=_LOST)
    assert re.search(r"^JCLANE_FAIL GDN zero load on die A", q.stdout, re.M), q.stdout
    assert _kinds(calls) == ["tools/jc/coe_load.py load A"] * 3, _kinds(calls)
    assert not any("jc_broker.py" in c for c in calls), calls


def test_remote_rezero_does_not_retry_other_aborts(scratch):
    q, calls = _exec_remote(scratch, True, load_body='echo "JCLOAD_ABORT the die is not responding"')
    assert re.search(r"^JCLANE_FAIL GDN zero load on die A", q.stdout, re.M), q.stdout
    assert _kinds(calls) == ["tools/jc/coe_load.py load A"], _kinds(calls)


# A broker started from another JC_BC_REPO is invisible to broker_pid (it checks the cwd), so
# `stop` used to say "none running" and the next start or load collided with it (2026-12-02).
def _stop_with_live_python(tmp_path, cwd_is_repo):
    repo = tmp_path / "repo"; repo.mkdir()
    other = tmp_path / "other"; other.mkdir()
    w = tmp_path / "w"; w.mkdir()
    # detached through a shell, like the real nohup'd broker, so init reaps it on exit and
    # /proc/PID goes away (a child of this test would linger as a zombie)
    ready = tmp_path / "ready"
    code = ("import signal, sys, time; "
            "signal.signal(signal.SIGINT, lambda *a: sys.exit(0)); "
            "open(%r, 'w').close(); time.sleep(60)" % str(ready))
    pid = int(subprocess.run(["bash", "-c", 'nohup "$0" -c "$1" > /dev/null 2>&1 & echo $!',
                              sys.executable, code], cwd=str(repo if cwd_is_repo else other),
                             capture_output=True, text=True, timeout=10).stdout)
    try:
        # a SIGINT before the handler is in would hit the background job's inherited SIG_IGN
        for _ in range(100):
            if ready.exists():
                break
            __import__("time").sleep(0.05)
        assert ready.exists()
        (w / "broker.pid").write_text("%d\n" % pid)
        p = run(["stop", "--dry-run"], JC_BC_REPO=str(repo), JC_BCW=str(w))
        assert p.returncode == 0, p.stderr
        q = subprocess.run(["bash", "-s"], input=remote_of(p.stdout), capture_output=True,
                           text=True, timeout=60)
        alive = os.path.isdir("/proc/%d" % pid)
    finally:
        try:
            os.kill(pid, 9)
        except ProcessLookupError:
            pass
    return q, alive


def test_stop_refuses_a_broker_from_another_tree(scratch):
    q, alive = _stop_with_live_python(scratch, False)
    assert re.search(r"^JCLANE_FAIL broker pid [0-9]+ .* runs from .*/other, not .*/repo", q.stdout, re.M), q.stdout
    assert not re.search(r"^JCLANE_DONE", q.stdout, re.M)
    assert alive


def test_stop_still_stops_a_broker_from_this_tree(scratch):
    q, alive = _stop_with_live_python(scratch, True)
    assert re.search(r"^broker: pid [0-9]+ stopped", q.stdout, re.M), q.stdout + q.stderr
    assert re.search(r"^JCLANE_DONE stop", q.stdout, re.M), q.stdout
    assert not alive


# ---- temperatures (2026-12-03): the broker's telemetry flags and the die scan

def test_broker_gets_telemetry_flags_and_rezero_scans_with_the_broker_stopped():
    p = run(["rezero", "--dry-run"], JC_BC_BRIDGE="~/sqrl/sqrl_bridge")
    assert p.returncode == 0, p.stderr
    r = remote_of(p.stdout)
    tail = [l for l in r.splitlines() if re.match(r"^(stop_broker|scan_dies|zero_die .*|start_broker)$", l)]
    assert tail == ["stop_broker", "scan_dies", "zero_die 0 A", "zero_die 1 B", "start_broker"], tail
    assert '--telemetry-secs 5 --telemetry-csv "$W/telemetry_broker.csv"' in r
    assert 'BRIDGE="$HOME"/sqrl/sqrl_bridge' in r
    assert "--once --print-dies" in r
    p = run(["scan", "--dry-run"])
    tail = [l for l in remote_of(p.stdout).splitlines() if re.match(r"^(stop_broker|scan_dies|start_broker)$", l)]
    assert tail == ["stop_broker", "scan_dies", "start_broker"], tail
    assert "--telemetry-secs 0 " in remote_of(run(["start", "--dry-run"], JC_TEMP_SECS="0").stdout)
    q = run(["start", "--dry-run"], JC_TEMP_SECS="5s")
    assert q.returncode == 2 and "JC_TEMP_SECS" in q.stderr


def _exec_scan(tmp_path, bridge, tel_body):
    tmp_path.mkdir(exist_ok=True)
    repo = tmp_path / "repo"; (repo / "tools/jc").mkdir(parents=True)
    w = tmp_path / "w"; w.mkdir()
    bindir = tmp_path / "bin"; bindir.mkdir()
    log = tmp_path / "calls.log"
    _fake_bin(str(bindir), "python3", """
echo "$*" >> %s
case "$1" in
  tools/jc/jc_telemetry.py) %s ;;
  tools/jc/jc_broker.py) echo "JCBROKER_READY sock" ;;
esac
""" % (log, tel_body))
    over = dict(JC_BC_REPO=str(repo), JC_BCW=str(w))
    if bridge:
        over["JC_BC_BRIDGE"] = bridge
    p = run(["scan", "--dry-run"], **over)
    env = dict(os.environ, PATH=str(bindir) + ":" + os.environ["PATH"], HOME=str(tmp_path))
    q = subprocess.run(["bash", "-s"], input=remote_of(p.stdout), env=env, capture_output=True,
                       text=True, timeout=60)
    return q, (log.read_text().splitlines() if log.exists() else [])


def test_remote_scan_echoes_the_die_lines_then_restarts_the_broker(scratch):
    line = "JCTEL_DIE ts=2026-12-03T10:00:00-05:00 die=A slr0_temp=55.0 slr1_temp=54.0 slr0_vccint=0.85 slr1_vccint=0.85"
    q, calls = _exec_scan(scratch, "/opt/sqrl_bridge", 'echo "%s"; echo "OK x"' % line)
    assert re.search(r"^JCLANE_DONE scan$", q.stdout, re.M), q.stdout + q.stderr
    assert line in q.stdout.splitlines()
    assert [c.split()[0] for c in calls] == ["tools/jc/jc_telemetry.py", "tools/jc/jc_broker.py"]


def test_remote_scan_failure_is_a_note_not_a_failure(scratch):
    q, calls = _exec_scan(scratch, "/opt/sqrl_bridge", 'echo "Connecting..."; exit 1')
    assert re.search(r"^JCLANE_NOTE die temperature scan gave no JCTEL_DIE line", q.stdout, re.M), q.stdout
    assert re.search(r"^JCLANE_DONE scan$", q.stdout, re.M)
    q, calls = _exec_scan(scratch / "second", None, "exit 1")
    assert re.search(r"^JCLANE_NOTE no JC_BC_BRIDGE", q.stdout, re.M), q.stdout
    assert [c.split()[0] for c in calls] == ["tools/jc/jc_broker.py"]
