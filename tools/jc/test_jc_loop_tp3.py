"""tools/jc/test_jc_loop_tp3.py -- jc_loop.py --tp3 (TP phase 3, plan Task 9) over server/jc_sim_broker
--loop behind hw/jc/host/tp3_sim.Proxy (the TP page model; every address from the RTL).

Both dies are opened with the same single-die program (run_prompt --open-only) and run ROLE_SINGLE,
as phase 3's dies do, so each must produce run_prompt's own single-die ids (the oracle: run_prompt
without the loop). The refusals each have a case: a cross-die id mismatch, every latched TP error,
no CAP_TP3, a lane down, a latched overflow, and the argument checks.

THE ARGX GATHER (2026-12-06): with the broker's --tp3-split A,B:SPLIT each die's card holds only its
LM head rows (A [0, SPLIT), B [SPLIT, n_vocab)), its own argmax is a half answer with a LOCAL index,
and the loop models exchange (value, local + ROW_BASE, exponent) at every token end and take the
merge (rtl/llama_top.vhd's END_TOKEN hold). The ROW_BASE each model adds is the one jc_loop wrote to
that die's TP page (tp3_sim.Proxy tp_split=True forwards it at the page's START). Oracle: run_prompt
on ONE unsplit card (every row, first max), which shares none of the split, the exchange or the
merge. NO HARDWARE."""
import json, os, re, subprocess, sys, tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(REPO, "hw", "jc", "host"))
import gen_tok_loop_vec as GV  # noqa: E402
import tp3_sim as S  # noqa: E402
import test_jc_loop as TL  # noqa: E402

PROMPT = [11, 22, 33, 44, 55]
MAX_NEW = 6
TP = 0x30000


@pytest.fixture(scope="module")
def ref():
    r = subprocess.run(["make", "-C", os.path.join(REPO, "server"), "run_prompt", "jc_sim_broker"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    os.makedirs(TL.SCRATCH, exist_ok=True)
    return TL.ref_ids(PROMPT, MAX_NEW, False)


class Out:
    pass


def tp3_run(extra=(), pages_kw=None, proxy_kw=None, prompt=PROMPT, max_new=MAX_NEW, setup=None,
            broker_extra=()):
    """One jc_loop --tp3 run; returns Out with rc, stdout, last line, ids, the json record, the
    pages, the proxy's call list and the C broker's log (log_end: the log once the broker exited,
    with its client-close lines)."""
    with tempfile.TemporaryDirectory(dir=TL.SCRATCH, prefix="tp3loop_") as work:
        GV.write_programs(work)
        up = os.path.join(work, "up.sock")
        b, _ = None, None
        b = subprocess.Popen([GV.BROKER, up, os.path.join(work, "b.log"), "--kv-maxpos", "16384",
                              "--dies", "A,B", "--loop"] + list(broker_extra),
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        assert b.stdout.readline().startswith("JCSIMBROKER_READY")
        m = S.rtl_map()
        pages = {n: S.TpPage(m, n, 125, page=S.load_fixture("page_infer_d%d.json" % i)) for i, n in enumerate("AB")}
        px = S.Proxy(os.path.join(work, "s.sock"), up, pages, **(proxy_kw or {}))
        try:
            with open(os.path.join(work, "p.txt"), "w") as f:
                f.write(" ".join(map(str, prompt)) + "\n")
            for die in ("A", "B"):        # the same single-die program on both dies
                r = subprocess.run([GV.RUN_PROMPT, "--jc", up, "--jc-die", die, "--prompt", "p.txt", "--v2",
                                    "--seq-reset", "--dtbl", "a.dtbl", "--rel", "a.rel", "--manifest", GV.MAN_A,
                                    "--max-new", "1", "--stop", "-1", "--ids-out", "open_%s.txt" % die,
                                    "--open-only"], cwd=work, capture_output=True, text=True, timeout=300)
                assert r.returncode == 0, r.stdout + r.stderr
            if setup:
                setup(pages, px)
            ids_out = os.path.join(work, "ids.txt")
            cmd = [sys.executable, os.path.join(HERE, "jc_loop.py"), "--sock", px.path, "--die", "A", "--die2", "B",
                   "--prompt", os.path.join(work, "p.txt"), "--max-new", str(max_new),
                   "--ids-out", ids_out, "--timeout-s", "120", "--tp3"] + list(extra)
            if "--mv4i" not in extra:            # host rows from the real table, else synthetic
                cmd += ["--synthetic"]
            if "--tp-row-base" not in extra and "--no-row-base" not in extra:
                cmd += ["--tp-row-base", "0,120960"]
            cmd = [c for c in cmd if c != "--no-row-base"]
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
            o = Out()
            o.rc, o.stdout = r.returncode, r.stdout + r.stderr
            ls = r.stdout.strip().splitlines()
            o.last = ls[-1] if ls else ""
            o.ids = [int(x) for x in open(ids_out).read().split()] if os.path.exists(ids_out) else None
            js = ids_out + ".tp3.json"
            o.json = json.load(open(js)) if os.path.exists(js) else None
            o.pages, o.calls = pages, list(px.calls)
            o.log = open(os.path.join(work, "b.log")).read()
            px.close()
            b.terminate(); b.wait(timeout=10)
            o.log_end = open(os.path.join(work, "b.log")).read()
            return o
        finally:
            px.close()
            if b.poll() is None:
                b.terminate(); b.wait(timeout=10)


def tp_writes(o, die):
    return [(n, v) for op, n, v in o.pages[die].log if op == "wr"]


def test_tp3_pair_ids_equal_run_prompt_on_both_dies(ref):
    o = tp3_run(["--tp-ab-mask", "0x3", "--tp-ba-mask", "0x1"])
    assert o.rc == 0 and o.last.startswith("JCLOOP_DONE ids=%d " % MAX_NEW) and "tp3=ok" in o.last, o.stdout
    assert o.ids == ref, (o.ids, ref)
    # the page as each die holds it after the run (the model's own state, addresses from the RTL)
    for n, role, tx, rx, rb in (("A", 0, 0x3, 0x1, 0), ("B", 1, 0x1, 0x3, 120960)):
        p = o.pages[n]
        assert (p.role, p.tx_en, p.rx_en, p.row_base, p.core_rst, p.soak, p.starts) == (role, tx, rx, rb, 0, 0, 1), n
        assert p.t == dict(hb=250, rto=2500, fatal=12500000)
    assert o.pages["A"].ep_l == o.pages["B"].ep_l != 0
    # both tok_loops ROLE_SINGLE (0x028 = 0), and every TP START before either tok_loop START
    assert re.search(r"^A loop wr32 0x20028 val=0x0$", o.log, re.M) and re.search(r"^B loop wr32 0x20028 val=0x0$", o.log, re.M)
    seq = [(c[0], "tp" if c[2] == TP + 8 else "tok") for c in o.calls
           if c[1] == "wr32" and c[2] in (TP + 8, 0x2000C) and c[3] & 1]
    assert seq == [("B", "tp"), ("A", "tp"), ("B", "tok"), ("A", "tok")], seq
    # the two tok_loop STARTs are adjacent broker calls (start_pair: one round trip between them,
    # 2026-12-07 START-skew wedge); with start(B); start(A) die A's STATUS read sat in between
    toks = [i for i, c in enumerate(o.calls) if c[1] == "wr32" and c[2] == 0x2000C and c[3] & 1]
    assert len(toks) == 2 and toks[1] == toks[0] + 1, [o.calls[i] for i in range(toks[0], toks[-1] + 1)]
    # the counter dump
    j = o.json
    assert j["verdict"].startswith("JCLOOP_DONE") and j["epoch"] == o.pages["A"].ep_l
    assert j["ids"] == {"A": MAX_NEW, "B": MAX_NEW}
    for i, n in enumerate("AB"):
        c = j["counters"][n]
        w = S.load_fixture("page_infer_d%d.json" % i)
        assert c["regs"]["ROW_BASE"] == (0, 120960)[i] and c["page"]["msg_tx"] == w[8] and c["page"]["epoch"] == j["epoch"]
        assert c["page"]["rx_lanes"][2]["commit"] == w[96 + 16 + 2]
    assert "temps" in j and set(j["temps"]) == {"A", "B"}
    assert re.search(r"^JCLOOP_TEMP run=loop die=A ", o.stdout, re.M), o.stdout     # --tp3 implies --temps


def test_tp3_with_the_gather_on_both_dies():
    """--row-src gather: each die's EMB_BASE written (die 1 from --emb-base2) and no NEED_ROW."""
    o = tp3_run(["--row-src", "gather", "--emb-base", "0x1000", "--emb-base2", "0x2000"])
    # the sim's loop model has no gather unless --loop-gather: CAPS has no HAS_GATHER, refused by name
    assert o.rc == 1 and "has no HAS_GATHER" in o.last, o.stdout


def test_cross_die_id_mismatch_fails_and_aborts(ref):
    o = tp3_run(proxy_kw=dict(corrupt=("B", 2)))
    assert o.rc == 1 and re.search(r"^JCLOOP_FAIL tp3: ids differ across dies at index 2: A=%d B=%d$"
                                   % (ref[2], ref[2] ^ 1), o.last), o.stdout
    assert o.ids is None
    assert "ABORT sent to die A" in o.stdout and "ABORT sent to die B" in o.stdout
    assert o.json["first_mismatch"] == 2 and o.json["verdict"] == o.last


@pytest.mark.parametrize("bits,werr,key,want", [
    (["tpl_diverge"], 0, (3 << 9) | (7 << 2) | 1, "die B diverge,div_key=0x0000061d(pos=3,blk=7,slot=1)"),
    (["fatal"], 0, None, "die B fatal"),
    (["peer_abort"], 0, None, "die B peer_abort"),
    (["proto_err"], 0, None, "die B proto_err"),
    (["ord_err"], 0, None, "die B ord_err"),
    (["err_tp"], 0, None, "die B err_tp"),
    ([], 1 << 6, None, "die B wrap_err(rx_fifo_overflow)"),
])
def test_each_latched_link_error_fails_the_run(bits, werr, key, want):
    def setup(pages, px):
        pages["B"].sched.append((2, bits, werr, key))
    o = tp3_run(setup=setup)
    assert o.rc == 1 and o.last.startswith("JCLOOP_FAIL tp3: link latched ") and want in o.last, o.stdout
    assert "ABORT sent to die A" in o.stdout and o.json["verdict"] == o.last
    assert o.json["ids"]["A"] < MAX_NEW, "the latch was seen only after the run, not while it ran"
    assert o.json["counters"]["B"]["status"][{"tpl_diverge": "diverge"}.get(bits[0], bits[0]) if bits else "wrap_err"] == 1


def test_no_cap_tp3_refuses_before_any_write():
    o = tp3_run(proxy_kw=dict(cap_tp3=False))
    assert o.rc == 1 and re.search(r"^JCLOOP_FAIL tp3: die A seam CAPS_FLAGS 0x[0-9a-f]+ has no CAP_TP3 \(bit 9\)", o.last), o.stdout
    assert tp_writes(o, "A") == [] and tp_writes(o, "B") == []
    assert not re.search(r"loop wr32", o.log), "the token loop was written"
    assert o.json is None


def test_a_dead_lane_refuses_before_any_write():
    def setup(pages, px):
        pages["B"].dead = 1 << 1                    # role 1 RX lane 1 = channel 2 = core 1
    o = tp3_run(setup=setup)
    assert o.rc == 1 and "die B lanes not up: rx1(ch2,core1)" in o.last and "run jc_tp3.py relink" in o.last, o.stdout
    assert all(n == "CP_ADDR" for n, v in tp_writes(o, "A") + tp_writes(o, "B"))
    assert not re.search(r"loop wr32", o.log)


def test_a_transient_lane_fall_at_preflight_runs(ref):
    # silicon 2026-12-08 S5 input_r2: die A ch12/ch14 were down at the one LINK read and up again
    # at the next; the run must ride out a fall that clears within the preflight's sample window
    def setup(pages, px):
        pages["A"].blip, pages["A"].blip_reads = (1 << 6) | (1 << 7), 3   # role 0 RX lanes 0/1
    o = tp3_run(setup=setup)
    assert o.rc == 0, o.stdout
    assert "lanes not up" not in o.stdout


def test_a_dead_but_masked_lane_runs(ref):
    def setup(pages, px):
        pages["B"].dead = 1 << 1
    o = tp3_run(["--tp-ab-mask", "0xD"], setup=setup)
    assert o.rc == 0 and o.ids == ref, o.stdout


def test_a_latched_overflow_refuses_before_any_write():
    def setup(pages, px):
        pages["A"].ovf = 0x40
    o = tp3_run(setup=setup)
    assert o.rc == 1 and "RX lane FIFO overflow latched on cores 0x40" in o.last, o.stdout
    assert not re.search(r"loop wr32", o.log)


def test_tp_start_window_unknown_lost_fails_without_a_retry():
    def setup(pages, px):
        pages["B"].ctrl_fail = "lost"
    o = tp3_run(setup=setup)
    assert o.rc == 1 and "does not show it landed" in o.last, o.stdout
    starts = [c for c in o.calls if c[0] == "B" and c[1] == "wr32" and c[2] == TP + 8 and c[3] & 1]
    assert len(starts) == 1
    assert not re.search(r"^[AB] loop wr32 0x2000c val=0x1$", o.log, re.M), "a tok_loop was STARTed"
    assert o.json is not None and o.json["verdict"] == o.last


def test_tp_start_window_unknown_that_ran_is_proved_by_the_epoch(ref):
    def setup(pages, px):
        pages["A"].ctrl_fail = "ran"
    o = tp3_run(setup=setup)
    assert o.rc == 0 and o.ids == ref and "read-back shows it landed" in o.stdout, o.stdout


def test_a_stale_epoch_is_never_reused():
    """--tp-epoch equal to the epoch a die already latched is refused (it would prove nothing)."""
    def setup(pages, px):
        pages["B"].ep_l = 9
    o = tp3_run(["--tp-epoch", "9"], setup=setup)
    assert o.rc == 1 and "already latched" in o.last, o.stdout


@pytest.mark.parametrize("args,msg", [
    ([], "--tp3 needs --die2"),
    (["--die2", "B", "--relay", "fast"], "--tp3 has no --relay fast"),
    (["--die2", "B", "--continue-at", "3"], "--tp3 has no --continue-at"),
    (["--die2", "B", "--no-row-base"], "--tp3 needs --tp-row-base"),
    (["--die2", "B", "--tp-row-base", "5,5"], "0 <= R0 < R1"),
    (["--die2", "B", "--tp-ab-mask", "0"], "--tp-ab-mask must enable"),
])
def test_argument_refusals(args, msg, tmp_path):
    p = tmp_path / "p.txt"; p.write_text("1 2\n")
    cmd = [sys.executable, os.path.join(HERE, "jc_loop.py"), "--sock", "/nonexistent", "--die", "A",
           "--prompt", str(p), "--max-new", "1", "--synthetic", "--ids-out", str(tmp_path / "i"), "--tp3"]
    cmd += [a for a in args if a != "--no-row-base"]
    if "--no-row-base" not in args and "--tp-row-base" not in args:
        cmd += ["--tp-row-base", "0,1"]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    assert r.returncode == 2 and msg in r.stderr, r.stderr


def test_tp_options_belong_to_tp3(tmp_path):
    p = tmp_path / "p.txt"; p.write_text("1\n")
    r = subprocess.run([sys.executable, os.path.join(HERE, "jc_loop.py"), "--sock", "/x", "--die", "A", "--prompt",
                        str(p), "--max-new", "1", "--synthetic", "--ids-out", "/x/i", "--tp-row-base", "0,1"],
                       capture_output=True, text=True, timeout=60)
    assert r.returncode == 2 and "belong to --tp3" in r.stderr


# ---------------------------------------------------------------- the ARGX gather (2026-12-06)
SPLIT = 120960                     # the programs' LM split (tp1-ledger: die 0 windows 0..6, die 1 7..14)
GMAX = 16


@pytest.fixture(scope="module")
def ref_g(ref):
    """run_prompt's ids on ONE unsplit card (every row, first max): the oracle's left side."""
    r = TL.ref_ids(PROMPT, GMAX, False)
    lo, hi = sum(1 for x in r if x < SPLIT), sum(1 for x in r if x >= SPLIT)
    assert lo and hi, "the reference never crosses the split: a merge that drops a half could pass (%r)" % r
    return r


def gather_run(row_base=(0, SPLIT), split=SPLIT, **kw):
    return tp3_run(["--tp-row-base", "%d,%d" % row_base], proxy_kw=dict(tp_split=True),
                   broker_extra=["--tp3-split", "A,B:%d" % split], max_new=GMAX, **kw)


def argx_counts(log):
    """{die: (merges, peer_wins)} from the broker's last client-close lines."""
    return {d: (int(m), int(w)) for d, m, w in re.findall(r"^(\w+) argx merges=(\d+) peer_wins=(\d+)$", log, re.M)}


def test_tp3_argx_gather_equals_the_unsplit_card(ref_g):
    """Both dies hold half the LM head; the ids after the exchange equal one unsplit card's."""
    o = gather_run()
    assert o.rc == 0 and o.last.startswith("JCLOOP_DONE ids=%d " % GMAX) and "tp3=ok" in o.last, o.stdout
    assert o.ids == ref_g, (o.ids, ref_g)
    # the ROW_BASE each die's model added is the one jc_loop wrote to that die's page, sent at START
    assert re.findall(r"^([AB]) sim_tp_start row_base=(\d+)$", o.log, re.M) == [("B", str(SPLIT)), ("A", "0")], o.log
    # every token went through the merge on both dies, and each die took the PEER's half exactly when
    # the answer is in the peer's rows: the exchange decided every one of those tokens
    c = argx_counts(o.log_end)
    assert c["A"] == (GMAX, sum(1 for x in ref_g if x >= SPLIT)), c
    assert c["B"] == (GMAX, sum(1 for x in ref_g if x < SPLIT)), c


def test_tp3_argx_wrong_row_base_finishes_clean_with_wrong_ids(ref_g):
    """A --tp-row-base that is not the programs' split: both dies label die 1's half the same wrong
    way, agree with each other, and jc_loop reports JCLOOP_DONE tp3=ok. Only an id reference (as
    jc_ctxtest --tp3 --ref-ids has) sees it. Pinned so that a host-side check, if one is added,
    changes this test on purpose."""
    o = gather_run(row_base=(0, SPLIT - 64))
    assert o.rc == 0 and o.last.startswith("JCLOOP_DONE") and "tp3=ok" in o.last, o.stdout
    # every id up to the first one in die 1's rows is right; that one is labelled 64 low (the wrong
    # base), and from there the token fed back differs
    k = next(i for i, x in enumerate(ref_g) if x >= SPLIT)
    assert o.ids[:k] == ref_g[:k] and o.ids[k] == ref_g[k] - 64, (o.ids, ref_g, k)


def _rowbase_cmd(tmp_path, row_base, lm0=(0, 120960), lm1=(120960, 248320)):
    p = tmp_path / "p.txt"; p.write_text("1 2\n")
    ms = []
    for i, lr in enumerate((lm0, lm1)):
        m = tmp_path / ("m%d.json" % i)
        m.write_text(json.dumps({"tp3": {"die": i, "lm_rows": list(lr)},
                                 "hbm": {"emb_gather": {"base": 0x1000}}}))
        ms.append(str(m))
    return [sys.executable, os.path.join(HERE, "jc_loop.py"), "--sock", "/nonexistent", "--die", "A",
            "--die2", "B", "--prompt", str(p), "--max-new", "1", "--synthetic", "--ids-out",
            str(tmp_path / "i"), "--tp3", "--tp-row-base", row_base, "--row-src", "gather",
            "--emb-manifest", ms[0], "--emb-manifest2", ms[1]]


@pytest.mark.parametrize("rb,die", [("0,120896", 1), ("64,120960", 0)])
def test_row_base_refused_against_the_images_split(rb, die, tmp_path):
    # the wrong base test_tp3_argx_wrong_row_base_finishes_clean_with_wrong_ids pins (die 1 64 low)
    # is refused before anything touches a die when the image manifests are given
    r = subprocess.run(_rowbase_cmd(tmp_path, rb), capture_output=True, text=True, timeout=60)
    assert r.returncode == 2 and ("R%d=" % die) in r.stderr and "lm_rows" in r.stderr, r.stderr


def test_row_base_matching_the_split_passes_the_check(tmp_path):
    # positive control: the right base gets past argument checking (it then fails on the socket)
    r = subprocess.run(_rowbase_cmd(tmp_path, "0,120960"), capture_output=True, text=True, timeout=60)
    assert "lm_rows" not in r.stderr and r.returncode != 2, r.stderr


def test_real_tp3_images_record_the_split_jc_loop_checks():
    # the silicon images' manifests carry tp3.lm_rows (s4/s5 pass both as --emb-manifest/2)
    for d, r0 in ((0, 0), (1, 120960)):
        m = "/mnt/storage/llama-models/qwen38-27b-tp3-die%d-emb-r2/manifest.json" % d
        if not os.path.exists(m):
            pytest.skip("no tp3 images on this box")
        assert json.load(open(m))["tp3"]["lm_rows"][0] == r0


# ------------------------------------------- the on-card EMBEDDING gather on both dies (2026-12-06)
# s4_first_tokens.sh / s5_ctxtest.sh run `jc_loop --tp3 --row-src gather --emb-manifest <die 0>
# --emb-manifest2 <die 1>`: each die's embed_gather reads its token's row from the table that
# tools/emb_gather_place.py placed in THAT die's HBM, at that image's hbm.emb_gather.base (the r2
# images' bases differ). The broker's --loop-gather, once per die, gives each die's loop model the
# table and the base it was placed at; a die whose host-written EMB_BASE is not its own base stops
# with GATHER_ERR. ORACLE: the ids must equal (1) run_prompt on ONE unsplit card with host rows
# from server/embed_mv4i.c (no split, no exchange, no loop, no gather) and (2) the same --tp3 rig
# with --row-src host --mv4i (rows from tools/embed_gather.py, Python, a second implementation of
# the row lookup). Needs the real 9B table (the sim's n_embd 4096). NO HARDWARE.
MV4I9 = "/mnt/storage/llama-models/qwen35-9b-mv4i/token_embd.weight.mv4i"
EMB_B0, EMB_B1 = 4549820416, 4558077952     # the r2 images' hbm.emb_gather.base, die 0 and die 1
GPROMPT = [9707, 11, 1879, 0, 248319]       # includes the table's first and last rows
need_mv4i = pytest.mark.skipif(not os.path.exists(MV4I9), reason="no 9B mv4i table on this host")


def emb_manifests(d, b0=EMB_B0, b1=EMB_B1):
    ms = []
    for i, (lr, b) in enumerate((((0, SPLIT), b0), ((SPLIT, 248320), b1))):
        m = os.path.join(str(d), "emb_m%d.json" % i)
        with open(m, "w") as f:
            json.dump({"tp3": {"die": i, "lm_rows": list(lr)}, "hbm": {"emb_gather": {"base": b}}}, f)
        ms.append(m)
    return ms


def emb_gather_run(ms, extra=(), gathers=((("A", EMB_B0)), ("B", EMB_B1))):
    bx = ["--tp3-split", "A,B:%d" % SPLIT]
    for die, b in gathers:
        bx += ["--loop-gather", "%s:%s:%#x" % (die, MV4I9, b)]
    return tp3_run(["--tp-row-base", "0,%d" % SPLIT, "--row-src", "gather", "--emb-manifest", ms[0],
                    "--emb-manifest2", ms[1]] + list(extra), proxy_kw=dict(tp_split=True),
                   broker_extra=bx, prompt=GPROMPT, max_new=GMAX)


def gather_lines(log):
    """{die: (rows, emb_base, want)} from the broker's last client-close lines."""
    return {d: (int(r), int(b, 16), int(w, 16))
            for d, r, b, w in re.findall(r"^(\w+) gather rows=(\d+) emb_base=(0x[0-9a-f]+|0) want=(0x[0-9a-f]+|0)$",
                                         log, re.M)}


def row_data_writes(log):
    return sum(1 for l in log.splitlines() if " wrn " in l and "0x20054" in l.lower())


@pytest.fixture(scope="module")
def ref_emb(ref):
    """run_prompt on ONE unsplit card, rows from the real table (host side, server/embed_mv4i.c)."""
    with tempfile.TemporaryDirectory(dir=TL.SCRATCH) as work:
        GV.write_programs(work)
        r, _ = GV.run_case(work, GPROMPT, GMAX, -1, False, MV4I9)
    assert len(r) == GMAX
    lo, hi = sum(1 for x in r if x < SPLIT), sum(1 for x in r if x >= SPLIT)
    assert lo and hi, "the reference never crosses the split (%r)" % r
    return r


@need_mv4i
def test_tp3_emb_gather_on_both_dies_equals_the_references(ref_emb, tmp_path):
    ms = emb_manifests(tmp_path)
    g = emb_gather_run(ms)
    assert g.rc == 0 and g.last.startswith("JCLOOP_DONE ids=%d " % GMAX) and "tp3=ok" in g.last, g.stdout
    # the output oracle, reference 1: one unsplit card, host rows, no loop
    assert g.ids == ref_emb, (g.ids, ref_emb)
    # reference 2: the same tp3 rig, rows pushed by the host from tools/embed_gather.py
    h = tp3_run(["--tp-row-base", "0,%d" % SPLIT, "--row-src", "host", "--mv4i", MV4I9],
                proxy_kw=dict(tp_split=True), broker_extra=["--tp3-split", "A,B:%d" % SPLIT],
                prompt=GPROMPT, max_new=GMAX)
    assert h.rc == 0 and h.ids == ref_emb, h.stdout
    assert row_data_writes(h.log) > 0, "the host-row control pushed no row: the comparison is empty"
    # every row on both dies came from the gather (none pushed), each die from ITS OWN base
    assert row_data_writes(g.log) == 0, "the gather run pushed rows"
    rows = len(GPROMPT) + GMAX - 1
    assert gather_lines(g.log_end) == {"A": (rows, EMB_B0, EMB_B0), "B": (rows, EMB_B1, EMB_B1)}, g.log_end
    assert "die A row source gather, EMB_BASE %#x" % EMB_B0 in g.stdout, g.stdout
    assert "die B row source gather, EMB_BASE %#x" % EMB_B1 in g.stdout, g.stdout
    # the exchange decided tokens on both dies (the split is live, not bypassed)
    c = argx_counts(g.log_end)
    assert c["A"] == (GMAX, sum(1 for x in ref_emb if x >= SPLIT)), c
    assert c["B"] == (GMAX, sum(1 for x in ref_emb if x < SPLIT)), c


@need_mv4i
def test_tp3_emb_gather_die1_on_die0s_base_stops_with_gather_err(tmp_path):
    """Die 1's manifest naming die 0's base: die B's gather reads the wrong place and stops."""
    ms = emb_manifests(tmp_path, b1=EMB_B0)
    g = emb_gather_run(ms)
    assert g.rc == 1 and g.last.startswith("JCLOOP_FAIL") and "GATHER_ERR" in g.last, g.stdout
    assert g.ids is None


def test_tp3_emb_manifest_without_die1s_is_refused(tmp_path):
    """--emb-manifest is die 0's image record; die 1's table sits at ITS image's base (the r2 bases
    differ). Without --emb-manifest2 jc_loop used to write die 0's base to die 1 as well."""
    cmd = [c for c in _rowbase_cmd(tmp_path, "0,%d" % SPLIT)]
    i = cmd.index("--emb-manifest2")
    del cmd[i:i + 2]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    assert r.returncode == 2 and "--emb-manifest2" in r.stderr and "die 1" in r.stderr, r.stderr


@need_mv4i
def test_tp3_emb_gather_old_fallback_puts_die0s_base_on_die1(tmp_path):
    """What the refusal above prevents, on the rig: --emb-base alone (the fallback still allowed for
    an explicit address) writes die 0's base to both dies; with the r2 images' per-die bases die B's
    gather stops with GATHER_ERR (on silicon it would read die 1's HBM at die 0's offset)."""
    ms = emb_manifests(tmp_path)
    g = tp3_run(["--tp-row-base", "0,%d" % SPLIT, "--row-src", "gather", "--emb-base", hex(EMB_B0)],
                proxy_kw=dict(tp_split=True), prompt=GPROMPT, max_new=GMAX,
                broker_extra=["--tp3-split", "A,B:%d" % SPLIT, "--loop-gather", "A:%s:%#x" % (MV4I9, EMB_B0),
                              "--loop-gather", "B:%s:%#x" % (MV4I9, EMB_B1)])
    assert g.rc == 1 and "GATHER_ERR" in g.last, g.stdout
    assert "die B row source gather, EMB_BASE %#x" % EMB_B0 in g.stdout, g.stdout
