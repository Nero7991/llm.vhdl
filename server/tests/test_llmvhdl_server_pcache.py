"""server/llmvhdl_server.py loop mode with the prompt cache (--jc-loop-cache, --jc-loop-render
as-generated; docs/debugging/2026-12-03_jc-loop-prompt-cache-needs-rtl.md).

    make -C server run_prompt jc_sim_broker libqwen35chat.so
    python3 -m pytest -q server/tests/test_llmvhdl_server_pcache.py

EVERYTHING ON THE CARD SIDE IS REAL SOFTWARE: the server runs the real tools/jc/jc_loop.py
(--synthetic rows) through the real ssh script, with only ssh replaced by a local `bash -s`,
against server/jc_sim_broker --loop --loop-continue --loop-pair A,B (tests/jc_sim_loop.c, the C
model of rtl/tok_loop's CONTINUE generic, over the fk33_sim seam whose argmax chains over every
position since SEQ_RESET). NO HARDWARE, no real ssh or broker; scratch under ~/regress_scratch.

THE ORACLE. For every request the server answered, its own record of the full rendered sequence
(prompt.ids) is prefilled IN FULL by jc_loop.py on a FRESH broker (same token programs, same
max_new, same stop id); the ids must equal what the server streamed (out.ids), whether that
request was a cache HIT (only the delta fed), a MISS, or a retry after a refusal. Plus the
accounting: each request's `cache HIT` / `cache MISS <reason>` line is the one the scenario
expects, and a cache-off server (same as-generated rendering) renders the same sequences and
streams the same ids. Mutants (MUTANTS below: wrong position, a delta without its leading
last-generated id and template newline, reuse after invalidation) must fail the scenarios.
"""
import http.client
import json
import os
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.dirname(HERE)
REPO = os.path.dirname(SERVER)
sys.path.insert(0, os.path.join(REPO, "tools", "jc"))
RUN_PROMPT = os.path.join(SERVER, "run_prompt")
BROKER_BIN = os.path.join(SERVER, "jc_sim_broker")
LIB = os.path.join(SERVER, "libqwen35chat.so")
LLMVHDL = os.environ.get("LLMVHDL_SERVER_UNDER_TEST", os.path.join(SERVER, "llmvhdl_server.py"))
UI_DIR = os.path.join(REPO, "ui", "dist")
FIX = os.path.join(HERE, "fixtures")
MAN_A = os.path.join(FIX, "jc27b_die_a_hbm.json")
MAN_B = os.path.join(FIX, "jc27b_die_b_hbm.json")
EOS = 248046
MAXTOK = 4

_QTK = [os.environ.get("LLMVHDL_TEST_QTK", ""), os.path.join(REPO, "build_artifacts_tok", "qwen35_9b.qtk"),
        "/home/orencollaco/GitHub/llama.vhdl/build_artifacts_tok/qwen35_9b.qtk"]
QTK_PATH = next((p for p in _QTK if p and os.path.isfile(p)), None)
pytestmark = pytest.mark.skipif(QTK_PATH is None, reason="no qwen35_9b.qtk found; set LLMVHDL_TEST_QTK")

FAKE_SSH = """#!/bin/bash
shift
exec "$@"
"""


@pytest.fixture(scope="module", autouse=True)
def built():
    r = subprocess.run(["make", "-C", SERVER, "run_prompt", "jc_sim_broker", "libqwen35chat.so"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr


def _free_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def _programs(work):
    """The token programs both the server and the reference open (test_llmvhdl_server_jcloop's)."""
    dirs = []
    for name, n_desc, base in (("run0", 4, 0x1000), ("run1", 3, 0x2000)):
        d = os.path.join(work, name)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "token.dtbl"), "w") as f:
            for k in range(n_desc):
                for w in range(8):
                    f.write("%016x\n" % (base * k + w + 1))
        with open(os.path.join(d, "token.rel"), "w") as f:
            for k in range(n_desc):
                f.write(format(k + 1, "032b") + "\n")
        dirs.append(d)
    return dirs


class Broker:
    def __init__(s, work, sock=None):
        s.sock = sock or os.path.join(work, "b.sock")
        s.log = os.path.join(work, "broker_%d.log" % time.monotonic_ns())
        s.p = subprocess.Popen([BROKER_BIN, s.sock, s.log, "--kv-maxpos", "16384", "--dies", "A,B",
                                "--loop", "--loop-continue", "--loop-pair", "A,B"],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        line = s.p.stdout.readline()
        assert line.startswith("JCSIMBROKER_READY"), line + s.p.stderr.read()

    def open_only(s, run0, run1, work):
        pf = os.path.join(work, "open.ids")
        open(pf, "w").write("0\n")
        cmd = [RUN_PROMPT, "--jc", s.sock, "--jc-die", "A", "--jc-die2", "B", "--seq-reset", "--v2",
               "--dtbl", os.path.join(run0, "token.dtbl"), "--rel", os.path.join(run0, "token.rel"),
               "--dtbl2", os.path.join(run1, "token.dtbl"), "--rel2", os.path.join(run1, "token.rel"),
               "--manifest", MAN_A, "--manifest2", MAN_B, "--prompt", pf, "--max-new", "1",
               "--stop", "-1", "--ids-out", os.path.join(work, "open_out.txt"), "--open-only"]
        r = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True, timeout=120)
        assert r.returncode == 0, r.stdout + r.stderr

    def rezero(s, restart=True):
        """hw/jc/host/jc_bc_lane.sh rezero's USER4 zero as the card sees it (pcont review C1):
        each die's state chain reset with NO seam write and no position moved, and a new broker
        process (`sim_restart`: a new broker_id, the dies keep their state). restart=False is
        the zero alone (which a real rezero never does: the zero needs the broker stopped)."""
        import jc_loop as L
        br = L.Broker(s.sock)
        for d in ("A", "B"):
            assert br.raw({"die": d, "op": "sim_zero"}).get("ok")
        if restart:
            assert br.raw({"op": "sim_restart"}).get("ok")
        br.f.close(); br.k.close()

    def restart_keep(s):
        """A broker restart that keeps the card (jc_bc_lane.sh stop/start, or scan)."""
        import jc_loop as L
        br = L.Broker(s.sock)
        assert br.raw({"op": "sim_restart"}).get("ok")
        br.f.close(); br.k.close()

    def host_write(s):
        """A host-path client (run_prompt) writes both seams and moves no position (N_STEP 1)."""
        import jc_loop as L
        br = L.Broker(s.sock)
        for d in ("A", "B"):
            br.call({"die": d, "op": "wr32", "off": 0xE024, "val": 1})
        br.f.close(); br.k.close()

    def stop(s):
        s.p.send_signal(signal.SIGTERM)
        s.p.wait(timeout=10)


def reference(work, prompt_ids, max_new):
    """A FULL prefill of prompt_ids by the real jc_loop.py on a fresh broker: the oracle."""
    d = tempfile.mkdtemp(prefix="ref", dir=work)
    run0, run1 = _programs(d)
    b = Broker(d)
    try:
        b.open_only(run0, run1, d)
        pf = os.path.join(d, "p.ids")
        open(pf, "w").write("".join("%d\n" % i for i in prompt_ids))
        idf = os.path.join(d, "ids.txt")
        r = subprocess.run([sys.executable, os.path.join(REPO, "tools", "jc", "jc_loop.py"), "--sock", b.sock,
                            "--die", "A", "--die2", "B", "--prompt", pf, "--max-new", str(max_new),
                            "--stop", str(EOS), "--synthetic", "--ids-out", idf, "--resend-max", "1000"],
                           capture_output=True, text=True, timeout=300)
        assert "JCLOOP_DONE" in r.stdout, r.stdout + r.stderr
        return [int(x) for x in open(idf).read().split()]
    finally:
        b.stop()


class Env:
    """A broker with the CONTINUE loop model and llmvhdl_server in loop mode, as-generated
    rendering, cache on or off, the remote side being this repo's tools/ run locally."""

    def __init__(s, work, cache=True, server=LLMVHDL, broker=None):
        s.work, s.cache, s.server = work, cache, server
        s.run0, s.run1 = _programs(work)
        s.broker = broker or Broker(work)              # the server's startup --open-only programs it
        s.loop_dir = os.path.join(work, "loopdir")
        if not os.path.isdir(s.loop_dir):
            os.makedirs(s.loop_dir)
            os.symlink(os.path.join(REPO, "tools"), os.path.join(s.loop_dir, "tools"))
        s.fake_ssh = os.path.join(work, "fake_ssh.sh")
        open(s.fake_ssh, "w").write(FAKE_SSH)
        os.chmod(s.fake_ssh, os.stat(s.fake_ssh).st_mode | stat.S_IEXEC)
        s.run_dir = os.path.join(work, "runs")
        s.start()

    def start(s):
        s.port = _free_port()
        s.err_path = os.path.join(s.work, "server_%d.err" % time.monotonic_ns())
        s.err = open(s.err_path, "wb")
        cmd = [sys.executable, s.server, "--host", "127.0.0.1", "--port", str(s.port), "--mode", "jc",
               "--jc-sock", s.broker.sock, "--jc-run0", s.run0, "--jc-run1", s.run1,
               "--jc-man0", MAN_A, "--jc-man1", MAN_B, "--qtk", QTK_PATH, "--lib", LIB,
               "--ui-dir", UI_DIR, "--run-dir", s.run_dir,
               "--jc-loop-host", "user@bc250.example", "--jc-loop-dir", s.loop_dir,
               "--jc-loop-sock", s.broker.sock, "--jc-loop-emb", "/nonexistent.mv4i",
               "--jc-loop-python", sys.executable, "--jc-loop-ssh-cmd", s.fake_ssh,
               "--jc-loop-synthetic", "--jc-loop-render", "as-generated"] + (["--jc-loop-cache"] if s.cache else [])
        s.proc = subprocess.Popen(cmd, cwd=REPO, stdout=subprocess.DEVNULL, stderr=s.err, start_new_session=True)
        t0 = time.time()
        while time.time() - t0 < 30:
            assert s.proc.poll() is None, open(s.err_path).read()
            try:
                c = http.client.HTTPConnection("127.0.0.1", s.port, timeout=1.0)
                c.request("GET", "/health")
                ok = c.getresponse().status == 200
                c.close()
                if ok:
                    return
            except OSError:
                pass
            time.sleep(0.1)
        raise AssertionError("server not ready: " + open(s.err_path).read())

    def stop_server(s):
        try:
            os.killpg(s.proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        s.proc.wait(timeout=10)
        s.err.close()

    def chat(s, msgs, max_tokens=MAXTOK):
        c = http.client.HTTPConnection("127.0.0.1", s.port, timeout=300)
        c.request("POST", "/v1/chat/completions", json.dumps(
            {"model": "x", "stream": False, "max_tokens": max_tokens,
             "messages": [{"role": r, "content": t} for r, t in msgs]}),
            {"Content-Type": "application/json"})
        r = c.getresponse()
        body = json.loads(r.read())
        c.close()
        assert r.status == 200, body
        return body["choices"][0]["message"]["content"], body["timings"]

    def chat_stop(s, msgs, after=2):
        """A streamed request the client walks away from after `after` content frames (Stop)."""
        body = json.dumps({"model": "x", "stream": True, "max_tokens": 200,
                           "messages": [{"role": r, "content": t} for r, t in msgs]}).encode()
        k = socket.create_connection(("127.0.0.1", s.port), timeout=60)
        k.sendall(b"POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n"
                  b"Content-Length: " + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body)
        buf, n = b"", 0
        while n < after + 2:
            ch = k.recv(1)
            if not ch:
                break
            buf += ch
            if buf.endswith(b"\n\n"):
                n += 1
        k.close()
        n0 = s.n_reqs()
        t0 = time.time()
        while time.time() - t0 < 30:          # wait for the server to finish the stopped run
            fs = s.facts(n0 - 1) if n0 else None
            if fs is not None:
                return
            time.sleep(0.2)
        raise AssertionError("the stopped request never finished")

    def reqs(s):
        return sorted(d for d in os.listdir(s.run_dir) if d.startswith("req_")) if os.path.isdir(s.run_dir) else []

    def n_reqs(s):
        return len(s.reqs())

    def facts(s, k):
        p = os.path.join(s.run_dir, s.reqs()[k])
        for sub in ("full", ""):
            f = os.path.join(p, sub, "facts.json")
            if os.path.exists(f):
                return json.load(open(f))
        return None

    def record(s, k):
        """(rendered prompt ids, streamed ids) of request k from the server's own files."""
        p = os.path.join(s.run_dir, s.reqs()[k])
        out = os.path.join(p, "full", "out.ids") if os.path.isdir(os.path.join(p, "full")) else os.path.join(p, "out.ids")
        return ([int(x) for x in open(os.path.join(p, "prompt.ids")).read().split()],
                [int(x) for x in open(out).read().split()])

    def cache_lines(s):
        s.err.flush()
        return [l.split(" ", 1)[1] for l in open(s.err_path).read().splitlines()
                if re.match(r"^\d\d:\d\d:\d\d cache (HIT|MISS)", l)]

    def close(s):
        s.stop_server()
        s.broker.stop()


@pytest.fixture
def work():
    base = os.path.expanduser("~/regress_scratch")
    os.makedirs(base, exist_ok=True)
    d = tempfile.mkdtemp(prefix="pcache", dir=base)
    yield d
    shutil.rmtree(d, ignore_errors=True)


def check_oracle(env, work, first=0):
    """Every request from `first` on: streamed ids == a full prefill of its rendered sequence."""
    for k in range(first, env.n_reqs()):
        prompt, got = env.record(k)
        if not got:
            continue
        f = env.facts(k)
        if f and f.get("termed"):
            continue                 # a stopped run is a prefix: compare what it streamed
        want = reference(work, prompt, MAXTOK)
        assert got == want, "request %d (%d rendered ids): streamed %s, full prefill %s" % (k, len(prompt), got, want)


def conversation(env):
    """S1: three turns. Returns the per-request (rendered ids, ids)."""
    m = [("user", "Hello there")]
    a1, t1 = env.chat(m)
    m += [("assistant", a1), ("user", "Tell me more")]
    a2, t2 = env.chat(m)
    m += [("assistant", a2), ("user", "And once more")]
    a3, t3 = env.chat(m)
    return m, [t1, t2, t3]


def scenario_multiturn(work, server=LLMVHDL):
    env = Env(work, server=server)
    try:
        m, t = conversation(env)
        check_oracle(env, work)          # values first: a silently wrong continuation fails here
        lines = env.cache_lines()
        assert lines[0].startswith("cache MISS nothing held (server start)"), lines
        assert lines[1].startswith("cache HIT") and lines[2].startswith("cache HIT"), lines
        held = [int(x.split("n=")[1].split()[0]) for x in lines[1:3]]
        assert t[1]["cache_n"] == held[0] and t[2]["cache_n"] == held[1], (t, held)
        assert t[0]["cache_n"] == 0
        # the delta leads with the last generated id and the template newline: n = rendered - delta
        for k in (1, 2):
            prompt, _ = env.record(k)
            prev_prompt, prev_ids = env.record(k - 1)
            assert prompt[:held[k - 1]] == prev_prompt + prev_ids[:-1]
            if prev_ids[-1] != EOS:
                assert prompt[held[k - 1]] == prev_ids[-1]
        # edit an earlier user turn: diverges, full prefill, then the branch is cached again
        m2 = m[:2] + [("user", "Something else")]
        a2b, _ = env.chat(m2)
        a3b, _ = env.chat(m2 + [("assistant", a2b), ("user", "go on")])
        lines = env.cache_lines()
        assert lines[3].startswith("cache MISS diverges at position"), lines
        assert lines[4].startswith("cache HIT"), lines
        # regenerate the last reply: the same rendering again is not an extension
        env.chat(m2 + [("assistant", a2b), ("user", "go on")])
        assert env.cache_lines()[5].startswith("cache MISS not an extension"), env.cache_lines()
        check_oracle(env, work)
        return m, env.cache_lines()
    finally:
        env.close()


def test_multiturn_edit_regenerate_hits_and_matches_a_full_prefill(work):
    scenario_multiturn(work)


def at(lines, k):
    """lines[k], or "" when the server logged fewer cache lines (a failed assertion, not an
    IndexError, so a host mutant that drops a refusal is reported as killed)."""
    return lines[k] if k < len(lines) else ""


def scenario_invalidation(work, server=LLMVHDL):
    """Stop mid-reply, broker restart (fresh dies), a real rezero, a broker restart that keeps
    the card, a host-path client, server restart."""
    env = Env(work, server=server)
    try:
        m = [("user", "Hello there")]
        a1, _ = env.chat(m)
        m += [("assistant", a1), ("user", "a long one please")]
        env.chat_stop(m)                                         # Stop: the client walks away
        env.chat(m)                                              # same request again, now complete
        lines = env.cache_lines()
        assert lines[1].startswith("cache HIT"), lines           # the Stop run itself was a HIT
        assert lines[2].startswith("cache MISS the previous run was stopped"), lines
        a2, _ = env.chat(m)                                      # regenerate: not an extension
        m += [("assistant", a2), ("user", "next")]
        a3, _ = env.chat(m)
        assert env.cache_lines()[4].startswith("cache HIT"), env.cache_lines()
        # broker restart: fresh dies (RUN_COUNT 0, positions 0); the operator re-opens the programs
        sock = env.broker.sock
        env.broker.stop()
        env.broker = Broker(work, sock)
        env.broker.open_only(env.run0, env.run1, work)
        m += [("assistant", a3), ("user", "after the broker restart")]
        a4, _ = env.chat(m)
        lines = env.cache_lines()
        assert lines[5].startswith("cache HIT") and lines[6].startswith("cache MISS card refused continue"), lines
        assert "RUN_COUNT" in lines[6], lines
        m += [("assistant", a4), ("user", "and again")]
        a5, _ = env.chat(m)
        assert env.cache_lines()[7].startswith("cache HIT"), env.cache_lines()
        # a REAL rezero (C1): the state zeroed, no seam write, positions/RUN_COUNT/RUN_TAG/
        # HOST_WROTE all unchanged, a new broker. Only the broker identity tells.
        env.broker.rezero()
        m += [("assistant", a5), ("user", "after a rezero")]
        a6, _ = env.chat(m)
        lines = env.cache_lines()
        assert at(lines, 8).startswith("cache HIT") and at(lines, 9).startswith("cache MISS card refused continue"), lines
        assert "broker changed" in at(lines, 9), lines
        check_oracle(env, work)                  # values: the retry was a full prefill
        m += [("assistant", a6), ("user", "and on")]
        a6b, _ = env.chat(m)
        assert at(env.cache_lines(), 10).startswith("cache HIT"), env.cache_lines()
        # a broker restart that keeps the card: refused the same way (conservative)
        env.broker.restart_keep()
        m += [("assistant", a6b), ("user", "after a broker restart that kept the card")]
        a6c, _ = env.chat(m)
        lines = env.cache_lines()
        assert at(lines, 11).startswith("cache HIT") and at(lines, 12).startswith("cache MISS card refused continue"), lines
        assert "broker changed" in at(lines, 12), lines
        # a host-path client (run_prompt) at exactly the held position: the dies refuse (HOST_WROTE)
        env.broker.host_write()
        m += [("assistant", a6c), ("user", "after a run_prompt client")]
        a6d, _ = env.chat(m)
        lines = env.cache_lines()
        assert at(lines, 13).startswith("cache HIT") and at(lines, 14).startswith("cache MISS card refused continue"), lines
        assert "CONT_REFUSED" in at(lines, 14), lines
        check_oracle(env, work)
        a6 = a6d
        # server restart: nothing held, and the turn store is gone too (official rendering)
        n0 = env.n_reqs()
        env.stop_server()
        env.start()
        m += [("assistant", a6), ("user", "after a server restart")]
        env.chat(m)
        assert env.cache_lines()[0].startswith("cache MISS nothing held (server start)"), env.cache_lines()
        check_oracle(env, work, n0)
        return env.cache_lines()
    finally:
        env.close()


def test_stop_broker_restart_rezero_server_restart_invalidate_and_match(work):
    scenario_invalidation(work)


def test_cache_off_arm_renders_the_same_sequences_and_streams_the_same_ids(work):
    on_dir, off_dir = os.path.join(work, "on"), os.path.join(work, "off")
    os.makedirs(on_dir); os.makedirs(off_dir)
    runs = []
    for d, cache in ((on_dir, True), (off_dir, False)):
        env = Env(d, cache=cache)
        try:
            conversation(env)
            runs.append([env.record(k) for k in range(env.n_reqs())])
            if not cache:
                assert env.cache_lines() == [], env.cache_lines()
        finally:
            env.close()
    assert runs[0] == runs[1]
    assert len(runs[0]) == 3


def test_render_as_generated_is_the_official_template_plus_the_think_blocks():
    sys.path.insert(0, SERVER)
    import llmvhdl_server as S
    tok = S.Tok(LIB, QTK_PATH)
    store = S.TurnStore()
    u1, u2 = (1, "Hello there", None), (1, "Tell me a joke", None)
    p1 = tok.chat_ids([u1], False)
    content = tok.chat_ids([(1, "Hi! How can I help?", None)], False, add_generation_prompt=False)[3:-2]
    store.put(p1, "Hi! How can I help?", content + [tok.eos])
    ids, why = S.render_as_generated(tok, [u1, (2, "Hi! How can I help?", None), u2], False, store)
    assert why is None
    official = tok.chat_ids([u1, (2, "Hi! How can I help?", None), u2], False)
    think = p1[-4:]                                   # <think> \n\n </think> \n\n
    k = len(p1) - 4
    assert official[:k] == ids[:k] and ids[k:k + 4] == think and official[k:] == ids[k + 4:]
    # an unknown reply falls back to the official template, named
    ids2, why2 = S.render_as_generated(tok, [u1, (2, "edited", None), u2], False, store)
    assert ids2 == tok.chat_ids([u1, (2, "edited", None), u2], False)
    assert why2 == "unknown assistant turn at message 1"


# ---- host mutants: each must make a scenario fail ---------------------------------------
MUTANTS = [
    ("H1", "wrong position: continue one past the held sequence",
     "        return len(h), None\n", "        return len(h) + 1, None\n", scenario_multiturn),
    ("H2", "the delta skips its leading last-generated id and the template newline",
     "facts = self._run_jc_loop(d, ids[cont_at:], max_new, on_id, should_stop,",
     "facts = self._run_jc_loop(d, ids[cont_at + 2:], max_new, on_id, should_stop,", scenario_multiturn),
    ("H3", "reuse after invalidation: held is not cleared when a run starts",
     "        self.held, self.held_runs = None, None\n", "        pass\n", scenario_invalidation),
    ("H4", "the broker identity is not passed back: a rezero is continued over a zeroed state",
     '            cont += " --expect-broker %s" % shlex.quote(held["broker"])\n', "", scenario_invalidation),
]


@pytest.mark.parametrize("tag,why,old,new,scen", MUTANTS, ids=[m[0] for m in MUTANTS])
def test_host_mutant_is_killed(work, tag, why, old, new, scen):
    src = open(os.path.join(SERVER, "llmvhdl_server.py")).read()
    assert src.count(old) == 1, (tag, "anchor")
    mdir = os.path.join(work, "mut", "server")
    os.makedirs(mdir)
    mut = src.replace(old, new).replace(
        "REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))", "REPO = %r" % REPO)
    path = os.path.join(mdir, "llmvhdl_server.py")
    open(path, "w").write(mut)
    sdir = os.path.join(work, "s")
    os.makedirs(sdir)
    with pytest.raises(AssertionError):
        scen(sdir, server=path)


# ---- pcont review M5 (2026-12-04): loop mode's context is the loop's PROMPT_MAX ----------
def test_loop_mode_refuses_an_n_ctx_above_prompt_max():
    r = subprocess.run([sys.executable, LLMVHDL, "--mode", "jc", "--jc-loop-host", "user@bc250.example",
                        "--n-ctx", "8192"], capture_output=True, text=True, timeout=60)
    assert r.returncode != 0 and "--n-ctx 8192 is above the loop's PROMPT_MAX (4096 ids" in r.stderr, r.stderr


def test_loop_mode_reports_and_enforces_n_ctx_4096(work):
    env = Env(work)
    try:
        c = http.client.HTTPConnection("127.0.0.1", env.port, timeout=30)
        c.request("GET", "/props")
        props = json.loads(c.getresponse().read())
        c.close()
        assert props["default_generation_settings"]["n_ctx"] == 4096, props["default_generation_settings"]
        # a conversation longer than one START can take is refused up front, not after a MISS
        c = http.client.HTTPConnection("127.0.0.1", env.port, timeout=60)
        c.request("POST", "/v1/chat/completions", json.dumps(
            {"model": "x", "stream": False, "max_tokens": 4,
             "messages": [{"role": "user", "content": "word " * 5000}]}), {"Content-Type": "application/json"})
        r = c.getresponse()
        body = json.loads(r.read())
        c.close()
        assert r.status == 400 and "context is 4096" in json.dumps(body), (r.status, body)
        assert env.n_reqs() == 0
    finally:
        env.close()


# ---- pcont review M6 (2026-12-04): the remote log is fetched from this request's marker ----
def test_remote_log_is_fetched_from_the_request_marker(work):
    sys.path.insert(0, SERVER)
    import types
    import llmvhdl_server as S
    loop_dir = os.path.join(work, "loopdir"); os.makedirs(loop_dir)
    fake_ssh = os.path.join(work, "fake_ssh.sh")
    open(fake_ssh, "w").write(FAKE_SSH)
    os.chmod(fake_ssh, 0o755)
    runs = "JCLOOP_RUNS A=3 B=3 tag=0x0000abcd broker=11-0123456789abcdef"
    with open(os.path.join(loop_dir, "ui_loop.log"), "w") as f:
        f.write("UI_REQ req_0001\nJCLOOP_RUNS A=1 B=1 tag=0x00000001 broker=11-0123456789abcdef\n")
        f.write("UI_REQ req_0002\njc_loop: start\n")
        f.write("".join("jc_loop: die B link down at position %d; RESEND\n" % k for k in range(400)))
        f.write(runs + "\nJCLOOP_DONE ids=4 reason=MAX_NEW\n")
    eng = S.Engine.__new__(S.Engine)
    eng.a = types.SimpleNamespace(jc_loop_dir=loop_dir, jc_loop_ssh_cmd=fake_ssh, jc_loop_host="h",
                                  jc_die0="A", jc_die1="B")
    d = os.path.join(work, "req_0002"); os.makedirs(d)
    tail = eng._fetch_remote_log_tail(d)
    this = S.this_request(tail, "req_0002")
    assert runs in this and "JCLOOP_RUNS A=1 " not in this, this[-300:]
    assert eng._runs_of(tail, "req_0002") == {"runs": [3, 3], "tag": "0x0000abcd",
                                              "broker": "11-0123456789abcdef"}
