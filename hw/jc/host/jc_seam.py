#!/usr/bin/env python3
"""Read a Jungle Cat die's seam and A's utilisation counters through the broker.

    jc_seam.py status    --sock SOCK
    jc_seam.py seam      --sock SOCK --die A|B [--manifest M]
    jc_seam.py util      --sock SOCK --die A|B [--tokens N] [--core-mhz F] [--aclk-mhz F]
    jc_seam.py util-clear --sock SOCK --die A|B
    jc_seam.py brk       --sock SOCK --die A|B --n N

A client of tools/jc/jc_broker.py's Unix socket (one JSON object per line each way). The
broker serves ONE client at a time, so run this only while no run_prompt holds the socket.

  status      the broker's own view ({"op":"status"}); never touches the board. Prints
              `JCSEAM_STATUS ok {...}`, or `JCSEAM_STATUS halted ...` when it has halted.
  seam        hw/fk33/host/fk33ctl.py's `seam` report, unchanged, with its register reads
              sent as broker rd32 ops and its image-record read as a broker memrd (the
              broker allows the record even when it fences the image). Writes nothing.
              Lines to gate on are fk33ctl's: `seam id`, `caps`, `cap flags`, `status`,
              `image`. NOTE: fk33ctl compares CAPS against the 9B shape, so a 27B die
              prints `MISMATCH n_embd`/`n_layer` lines and a `SEAM n problem(s)` tail;
              those are expected for the 27B and are not the error bit.
  util        A's per-port read-beat counters and the A-job cycle counter
              (rtl/a_util_ctr.vhd), at the engine's AXI-Lite map 0x12000
              (hw/fk33/host/fk33_regs.h: UTIL_SEL 0x40, UTIL_DATA 0x44; CAPS 0x1C gives
              NPORTS_W and NPORTS_S; counter NPORTS_W+NPORTS_S is the job cycles). Writes
              UTIL_SEL only (a selector, it moves no data). On the JC card hbm_aclk and
              clk_core are one net (hw/jc/card/gen_jc_card.py), so job cycles are clk_core
              cycles and beats/jobcyc is the port's fraction of one 32-byte beat a cycle.
              A split-on card (JC_A_TILED=1 JC_A_CLK_SPLIT=1, a450 Task 9b) does not build
              the per-port beat counters: UTIL_SEL bit 31 (UTIL_NONE) reads 1.  It does
              build the job-cycle counter (a450 final review I1), counted in clk_core
              cycles in A's job window, so this reads that one counter only and prints
              `JCUTIL_SPLIT die X ... jobcyc_core N seam_cycles_last_go M` and
              `JCUTIL_CADENCE die X ... aclk_c_per_word R DERIVED`, where
              R = jobcyc_core * (aclk_mhz / core_mhz) / (port_beats_per_token * tokens).
              port_beats_per_token is NOT measured on such a card: it is the unchanged 27B
              layout's per-port beats per token (die A 8,192,096, die B 8,520,192; MEASURED
              by the util counters on the split-off card, docs/debugging/
              2026-11-15_a450-silicon.md), and --tokens (default 1) must be the number of
              tokens run since the last util-clear.  --core-mhz (125) and --aclk-mhz (450)
              must be the card's clk_core and aclk_a.  R includes the clk_core side of
              every job (the start and result crossings).
  brk         one row of the per-step token breakdown sweep (truncated-program replay,
              /mnt/storage/fk33_builds/breakdown_plan_2026-11-15.md): after ONE GO of a
              token program cut after N steps (gen_layer_program.py --upto N --close-token),
              reads seam CYCLES 0x40, TBL_LEN 0x50, STEPS_ISS 0x7C, ISSUE_CYC 0x80, STATUS
              0x18, ERR_INFO 0x1C and the engine's last-A-job CYCLES window 0x12034. Prints
                `BRK die D n N cycles C issue_cyc I steps_iss S tbl_len T eng_cyc E status X err_info Y`
              and exits 0 when the row is this N's (TBL_LEN == N+1, STEPS_ISS == N, STATUS
              done without err); otherwise prints `BRK_REJECT die D n N <why>` after it and
              exits 3. The gate is what keeps a stale seam (a refused or failed open leaves
              the previous program's numbers) from reading as a result. Seven reads, no
              writes.
  chang       the C hang word (2026-12-08, c-levers; a card built with JC_C_LEVERS=1, whose
              card top has C_DBG_WIN): subsystem C's sweep and KV read state, sampled every
              cycle, for reading after a sequencer watchdog (docs/debugging/
              2026-12-02_c-pos32-hang.md).  It sits in the seam's region window at R_X
              addresses CAPS_EMBD .. CAPS_EMBD + 9 (never data: R_X holds CAPS_EMBD elements).
              Reads CAPS_EMBD (0x0C), saves WIN_SEL / WIN_ADDR, writes WIN_SEL 3 (W_XOUT) and
              WIN_ADDR CAPS_EMBD, reads WIN_DATA (0x60) ten times (it auto-increments; halfword 0
              freezes the snapshot the other nine come from), restores WIN_SEL / WIN_ADDR.  No
              data is written.  Prints
                `CHANG die D magic ok quiet Q a 0x... k 0x...`, one `CHANG_F die D <field> <v>`
                per field of the layout, and `CHANG_PHASE die D <P_name> sweep <SWPH name>`
              and exits 0; a missing magic (a card without the hang word, or a wrong base)
              prints `CHANG_FAIL die D ...` and exits 3.  --halfwords H0,...,H9 decodes ten
              halfwords given on the command line instead (no broker).
  util-clear  writes UTIL_CLR (0x48): zeroes every counter. Counters ACCUMULATE across
              jobs until this or reset (rtl/matvec_int4_desc_axi.vhd, register map).  On a
              split-on card it clears the job-cycle counter (the only one built).

Drives the board through the broker: the main session or Oren runs it, never a subagent.
"""
import argparse, json, os, socket, sys

HERE = os.path.dirname(os.path.abspath(__file__))
FK33_HOST = os.path.join(HERE, "..", "..", "fk33", "host")

ENG_CTL_BASE = 0x12000        # hw/fk33/host/fk33_regs.h FK33_ENG_CTL_BASE
ENG_ID = ENG_CTL_BASE + 0x14
ENG_CAPS = ENG_CTL_BASE + 0x1C
ENG_UTIL_SEL = ENG_CTL_BASE + 0x40
ENG_UTIL_DATA = ENG_CTL_BASE + 0x44
ENG_UTIL_CLR = ENG_CTL_BASE + 0x48
UTIL_NONE = 1 << 31           # UTIL_SEL bit 31: per-port counters not built (rtl/matvec_int4_desc_axi.vhd)
# A split-on card's per-port beats per token: the unchanged 27B layout's, MEASURED on the
# split-off card (docs/debugging/2026-11-15_a450-silicon.md, JCTOKEN port_beats); not
# measurable on a split-on card, whose per-port counters are not built.
LAYOUT_PORT_BEATS = {"A": 8192096, "B": 8520192}
ENG_ID_MAGIC = 0x4D563449     # "MV4I"
UTIL_DEAD = 0xDEADDEAD
SEAM_CYCLES = 0xE000 + 0x40   # server/fk33_seam.h FK33_SEAM_CYCLES (GO to done, core cycles)
SEAM_STATUS = 0xE000 + 0x18   # FK33_SEAM_STATUS: bit 0 done, bit 1 busy, bit 2 err
SEAM_ERR_INFO = 0xE000 + 0x1C
SEAM_TBL_LEN = 0xE000 + 0x50  # descriptors, END_TOKEN included
SEAM_STEPS_ISS = 0xE000 + 0x7C  # job issues since GO; a clean token reads TBL_LEN - 1
SEAM_ISSUE_CYC = 0xE000 + 0x80  # CYCLES at the most recent issue
ENG_CYCLES = ENG_CTL_BASE + 0x34  # the last A job's S_WAIT window, clk_core, cleared per A GO
SEAM_CAPS_EMBD = 0xE000 + 0x0C  # CAPS_EMBD in [15:0] (rtl/fk33_seam.vhd A_CAPS_EMBD)
SEAM_WIN_SEL = 0xE000 + 0x58
SEAM_WIN_ADDR = 0xE000 + 0x5C
SEAM_WIN_DATA = 0xE000 + 0x60
W_XOUT = 3                      # rtl/fk33_seam.vhd: window 3 reads R_X through hr_*

# ---- THE C HANG WORD (entity c_hang_tap, rtl/attn_block.vhd) -------------------------------------
# A COPY of the `@layout` table in rtl/attn_block.vhd's c_hang_tap header, which is the one
# definition; hw/jc/host/test_jc_seam.py parses that table and refuses this copy if it differs.
# (word, bit_hi, bit_lo, name).  Halfword 0 is the magic, 1 the quiet count, 2..5 word A, 6..9 K.
C_HANG_MAGIC = 0xC0DB
C_HANG_N = 10
C_HANG_FIELDS = [
    ("A", 3, 0, "sw_code"), ("A", 4, 4, "is_byp"), ("A", 5, 5, "ar_prdy"), ("A", 6, 6, "ar_scv"),
    ("A", 7, 7, "sq_busy"), ("A", 8, 8, "ar_pvv"), ("A", 14, 9, "ph"), ("A", 15, 15, "sq_hdrv"),
    ("A", 16, 16, "pk_en"), ("A", 17, 17, "pk_got"), ("A", 18, 18, "pk_pend"),
    ("A", 19, 19, "pk_act"), ("A", 20, 20, "pv_en"), ("A", 21, 21, "pv_got"),
    ("A", 22, 22, "se_rdy"), ("A", 23, 23, "se_sent"), ("A", 24, 24, "last_p"),
    ("A", 25, 25, "kr_rdy"), ("A", 26, 26, "vr_rdy"), ("A", 27, 27, "kv_wr_idle"),
    ("A", 30, 28, "kvh"), ("A", 47, 32, "pos_i"), ("A", 52, 48, "pk_cnt"), ("A", 57, 53, "pv_cnt"),
    ("K", 0, 0, "flushing"), ("K", 1, 1, "err_cfg"), ("K", 2, 2, "err_w"), ("K", 8, 3, "w_outst"),
    ("K", 13, 10, "k_outst"), ("K", 14, 14, "k_arv"), ("K", 15, 15, "k_run_v"),
    ("K", 16, 16, "k_halted"), ("K", 17, 17, "k_arready"), ("K", 18, 18, "k_rvalid"),
    ("K", 19, 19, "k_err"), ("K", 20, 20, "k_hit"), ("K", 36, 21, "k_c_max"),
    ("K", 40, 37, "v_outst"), ("K", 41, 41, "v_arv"), ("K", 42, 42, "v_run_v"),
    ("K", 43, 43, "v_halted"), ("K", 44, 44, "v_arready"), ("K", 45, 45, "v_rvalid"),
    ("K", 46, 46, "v_err"), ("K", 47, 47, "v_hit"), ("K", 63, 48, "v_c_max"),
]
# attn_block's ph_t, in declaration order (the `ph` field is ph_t'pos); checked against the RTL
# by hw/jc/host/test_jc_seam.py
C_PH_NAMES = ["P_IDLE", "P_KLOAD", "P_NORMGO", "P_NORMW", "P_ROPEGO", "P_ROPEW", "P_KQGO",
              "P_KQW", "P_VQGO", "P_VQW", "P_WREC", "P_QN", "P_SWGO", "P_RECK", "P_HDR",
              "P_SCORE", "P_SCW", "P_EPW", "P_RSPASS", "P_RSACK", "P_RECV", "P_PV", "P_POSN",
              "P_SFW", "P_RCP", "P_RCW", "P_GATEGO", "P_GAT1", "P_GAT2", "P_GAT3", "P_GAT4",
              "P_GATEW", "P_GN", "P_HN", "P_EMITGO", "P_EMITW", "P_DONE"]
# attn_block's SWPH_* codes (the sw_code field)
C_SWPH = {0: "NONE", 1: "RECK", 2: "HDR", 3: "SCORE", 4: "SCW", 5: "EPW", 6: "RSPASS",
          7: "RSACK", 8: "RECV", 9: "PV", 10: "POSN"}


def decode_chang(hws):
    """Ten 16-bit halfwords (any int; masked) -> (ok, quiet, a, k, {field: value}).  ok is
    False when halfword 0 is not the magic: the caller must not trust the rest."""
    if len(hws) != C_HANG_N:
        raise ValueError("the C hang word is %d halfwords, got %d" % (C_HANG_N, len(hws)))
    h = [x & 0xFFFF for x in hws]
    a = sum(h[2 + i] << (16 * i) for i in range(4))
    k = sum(h[6 + i] << (16 * i) for i in range(4))
    words = {"A": a, "K": k}
    f = {n: (words[w] >> lo) & ((1 << (hi - lo + 1)) - 1) for w, hi, lo, n in C_HANG_FIELDS}
    return h[0] == C_HANG_MAGIC, h[1], a, k, f


def print_chang(die, hws):
    ok, quiet, a, k, f = decode_chang(hws)
    if not ok:
        print("CHANG_FAIL die %s halfword 0 reads 0x%04x, not the magic 0x%04x: no C hang word "
              "at CAPS_EMBD (a card built without JC_C_LEVERS=1, or a different base)"
              % (die, hws[0] & 0xFFFF, C_HANG_MAGIC))
        return 3
    print("CHANG die %s magic ok quiet %d%s a 0x%016x k 0x%016x"
          % (die, quiet, " (saturated)" if quiet == 0xFFFF else "", a, k))
    for _, _, _, n in C_HANG_FIELDS:
        print("CHANG_F die %s %s %d" % (die, n, f[n]))
    ph = f["ph"]
    print("CHANG_PHASE die %s %s sweep %s kr_pos %d"
          % (die, C_PH_NAMES[ph] if ph < len(C_PH_NAMES) else "INVALID_%d" % ph,
             C_SWPH.get(f["sw_code"], "INVALID_%d" % f["sw_code"]),
             f["pos_i"] + f["pk_act"]))
    return 0
IMGLOCK_BYTES = 512


class BrokerError(Exception):
    pass


class Broker:
    def __init__(s, path, timeout=120.0):
        s.sock = socket.socket(socket.AF_UNIX)
        s.sock.settimeout(timeout)
        s.sock.connect(path)
        s.buf = b""

    def req(s, obj):
        # compact separators: fk33_transport_jc.c's form, which server/jc_sim_broker's parser
        # expects (as tools/jc/jc_loop.py); the real broker parses either
        s.sock.sendall((json.dumps(obj, separators=(",", ":")) + "\n").encode())
        while b"\n" not in s.buf:
            chunk = s.sock.recv(1 << 16)
            if not chunk:
                raise BrokerError("the broker closed the connection")
            s.buf += chunk
        line, s.buf = s.buf.split(b"\n", 1)
        rsp = json.loads(line)
        if not rsp.get("ok"):
            raise BrokerError(rsp.get("err", "no error text"))
        return rsp

    def rd32(s, die, off):
        return int(s.req({"die": die, "op": "rd32", "off": off})["val"])

    def wr32(s, die, off, val):
        s.req({"die": die, "op": "wr32", "off": off, "val": val & 0xFFFFFFFF})

    def memrd(s, die, addr, n):
        return bytes.fromhex(s.req({"die": die, "op": "memrd", "addr": addr, "n": n})["hex"])

    def close(s):
        s.sock.close()


def cmd_status(a):
    b = Broker(a.sock)
    try:
        st = b.req({"op": "status"})
    finally:
        b.close()
    if st.get("halted"):
        print("JCSEAM_STATUS halted %s" % json.dumps(st, sort_keys=True))
        return 1
    print("JCSEAM_STATUS ok %s" % json.dumps(st, sort_keys=True))
    return 0


def cmd_seam(a):
    sys.path.insert(0, FK33_HOST)
    import fk33ctl
    import fk33_imgfp as IMGFP
    b = Broker(a.sock)

    class BrokerMmio:
        def __init__(self, *_):
            pass

        def rd(self, off):
            return b.rd32(a.die, off)

        def wr(self, off, val):            # cmd_seam writes nothing; refuse if it ever does
            raise BrokerError("jc_seam.py seam is read-only (write to %#x refused)" % off)

        def close(self):
            pass

    def read_record(mani, fd=None):
        addr = IMGFP.record_addr(mani)
        return IMGFP.unpack_record(b.memrd(a.die, addr, IMGFP.RECORD_BYTES))

    fk33ctl.Mmio = BrokerMmio
    IMGFP.read_record = read_record
    print("die        %s via broker %s" % (a.die, a.sock))
    try:
        rc = fk33ctl.cmd_seam(argparse.Namespace(manifest=a.manifest))
    finally:
        b.close()
    print("JCSEAM_DONE die %s rc %d" % (a.die, rc))
    return rc


def read_util(b, die):
    """[(index, 48-bit value)] for every counter, the job-cycle counter last."""
    caps = b.rd32(die, ENG_CAPS)
    npw, nps = caps & 0xFF, (caps >> 8) & 0xFF
    out = []
    for i in range(npw + nps + 1):
        b.wr32(die, ENG_UTIL_SEL, i << 1)
        lo = b.rd32(die, ENG_UTIL_DATA)
        b.wr32(die, ENG_UTIL_SEL, (i << 1) | 1)
        hi = b.rd32(die, ENG_UTIL_DATA)
        if UTIL_DEAD in (lo, hi):
            raise BrokerError("counter %d read 0xDEADDEAD: the counter domain did not answer" % i)
        out.append((i, ((hi & 0xFFFF) << 32) | lo))
    return npw, nps, out


def util_split(b, a):
    """A split-on card: read the job-cycle counter only (index NPORTS_W + NPORTS_S) and
    derive A's aclk_a cadence from the layout's per-port beats."""
    caps = b.rd32(a.die, ENG_CAPS)
    npw, nps = caps & 0xFF, (caps >> 8) & 0xFF
    i = npw + nps
    b.wr32(a.die, ENG_UTIL_SEL, i << 1)
    lo = b.rd32(a.die, ENG_UTIL_DATA)
    b.wr32(a.die, ENG_UTIL_SEL, (i << 1) | 1)
    hi = b.rd32(a.die, ENG_UTIL_DATA)
    if UTIL_DEAD in (lo, hi):
        raise BrokerError("job-cycle counter read 0xDEADDEAD: the counter did not answer")
    jobcyc = ((hi & 0xFFFF) << 32) | lo
    cyc = b.rd32(a.die, SEAM_CYCLES)
    print("JCUTIL_SPLIT die %s nports_w %d nports_s %d jobcyc_core %d seam_cycles_last_go %d: "
          "the per-port beat counters are not built (UTIL_SEL[31]; A_TILED and A_CLK_SPLIT); "
          "jobcyc_core is clk_core cycles in A's job window since the last util-clear"
          % (a.die, npw, nps, jobcyc, cyc))
    beats = LAYOUT_PORT_BEATS[a.die]
    if jobcyc == 0:
        print("JCUTIL_CADENCE die %s jobcyc_core 0: no A job ran since the last clear/reset" % a.die)
    else:
        r = jobcyc * (a.aclk_mhz / a.core_mhz) / (beats * a.tokens)
        print("JCUTIL_CADENCE die %s aclk_c_per_word %.4f DERIVED = jobcyc_core %d * (%g / %g) / "
              "(port_beats_per_token %d * tokens %d); port_beats_per_token is the unchanged 27B "
              "layout's, not measured on this card" % (a.die, r, jobcyc, a.aclk_mhz, a.core_mhz,
                                                      beats, a.tokens))
    print("JCUTIL_DONE die %s" % a.die)
    return 0


def cmd_util(a):
    if a.tokens < 1 or a.core_mhz <= 0 or a.aclk_mhz <= 0:
        raise ValueError("--tokens must be >= 1 and both clocks > 0")
    b = Broker(a.sock)
    try:
        ident = b.rd32(a.die, ENG_ID)
        if ident != ENG_ID_MAGIC:
            print("JCUTIL_FAIL die %s engine ID reads 0x%08x, not 0x%08x (\"MV4I\")"
                  % (a.die, ident, ENG_ID_MAGIC))
            return 1
        if b.rd32(a.die, ENG_UTIL_SEL) & UTIL_NONE:
            return util_split(b, a)
        npw, nps, ctr = read_util(b, a.die)
        cyc = b.rd32(a.die, SEAM_CYCLES)
    finally:
        b.close()
    jobcyc = ctr[-1][1]
    print("JCUTIL die %s nports_w %d nports_s %d jobcyc %d seam_cycles_last_go %d"
          % (a.die, npw, nps, jobcyc, cyc))
    ratios = []
    for i, v in ctr[:-1]:
        kind = "w" if i < npw else "s"
        r = (v / jobcyc) if jobcyc else 0.0
        if kind == "w":
            ratios.append((r, i))
        print("JCUTIL die %s port %02d %s beats %d ratio %.4f" % (a.die, i, kind, v, r))
    if ratios and jobcyc:
        lo, hi = min(ratios), max(ratios)
        mean = sum(r for r, _ in ratios) / len(ratios)
        print("JCUTIL_SUMMARY die %s weight ports %d  min %.4f (port %d)  mean %.4f  max %.4f (port %d)"
              % (a.die, len(ratios), lo[0], lo[1], mean, hi[0], hi[1]))
    else:
        print("JCUTIL_SUMMARY die %s jobcyc 0: no A job ran since the last clear/reset" % a.die)
    print("JCUTIL_DONE die %s" % a.die)
    return 0


def cmd_util_clear(a):
    b = Broker(a.sock)
    try:
        split = bool(b.rd32(a.die, ENG_UTIL_SEL) & UTIL_NONE)
        b.wr32(a.die, ENG_UTIL_CLR, 1)
    finally:
        b.close()
    # a split-on card builds the job-cycle counter only (a450 final review I1)
    print("JCUTIL_CLEARED die %s%s" % (a.die, " (split: the job-cycle counter; the per-port "
                                       "counters are not built)" if split else ""))
    return 0


def cmd_brk(a):
    b = Broker(a.sock)
    try:
        v = {k: b.rd32(a.die, o) for k, o in (
            ("cycles", SEAM_CYCLES), ("issue_cyc", SEAM_ISSUE_CYC), ("steps_iss", SEAM_STEPS_ISS),
            ("tbl_len", SEAM_TBL_LEN), ("eng_cyc", ENG_CYCLES), ("status", SEAM_STATUS),
            ("err_info", SEAM_ERR_INFO))}
    finally:
        b.close()
    print("BRK die %s n %d cycles %d issue_cyc %d steps_iss %d tbl_len %d eng_cyc %d "
          "status 0x%08x err_info 0x%08x" % (a.die, a.n, v["cycles"], v["issue_cyc"],
                                             v["steps_iss"], v["tbl_len"], v["eng_cyc"],
                                             v["status"], v["err_info"]))
    why = []
    if v["tbl_len"] != a.n + 1:
        why.append("tbl_len %d != n+1 %d" % (v["tbl_len"], a.n + 1))
    if v["steps_iss"] != a.n:
        why.append("steps_iss %d != n %d" % (v["steps_iss"], a.n))
    if not v["status"] & 1 or v["status"] & 4:
        why.append("status 0x%08x is not done-without-err" % v["status"])
    if v["issue_cyc"] >= v["cycles"]:
        why.append("issue_cyc %d >= cycles %d" % (v["issue_cyc"], v["cycles"]))
    if why:
        print("BRK_REJECT die %s n %d %s" % (a.die, a.n, "; ".join(why)))
        return 3
    return 0


def cmd_chang(a):
    if a.halfwords:
        return print_chang(a.die or "-", [int(x, 0) for x in a.halfwords.split(",")])
    if not a.sock or not a.die:
        raise ValueError("chang needs --sock and --die (or --halfwords)")
    b = Broker(a.sock)
    try:
        base = b.rd32(a.die, SEAM_CAPS_EMBD) & 0xFFFF
        sel0, addr0 = b.rd32(a.die, SEAM_WIN_SEL), b.rd32(a.die, SEAM_WIN_ADDR)
        b.wr32(a.die, SEAM_WIN_SEL, W_XOUT)
        b.wr32(a.die, SEAM_WIN_ADDR, base)
        try:
            hws = [b.rd32(a.die, SEAM_WIN_DATA) for _ in range(C_HANG_N)]
        finally:
            b.wr32(a.die, SEAM_WIN_SEL, sel0)
            b.wr32(a.die, SEAM_WIN_ADDR, addr0)
    finally:
        b.close()
    print("CHANG_BASE die %s caps_embd %d" % (a.die, base))
    return print_chang(a.die, hws)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("status"); p.add_argument("--sock", required=True)
    p.set_defaults(fn=cmd_status)
    p = sub.add_parser("chang")
    p.add_argument("--sock", default=None)
    p.add_argument("--die", default=None, choices=["A", "B"])
    p.add_argument("--halfwords", default=None, help="ten halfwords H0,..,H9 to decode offline")
    p.set_defaults(fn=cmd_chang)
    for name, fn in (("seam", cmd_seam), ("util", cmd_util), ("util-clear", cmd_util_clear),
                     ("brk", cmd_brk)):
        p = sub.add_parser(name)
        p.add_argument("--sock", required=True)
        p.add_argument("--die", required=True, choices=["A", "B"])
        if name == "seam":
            p.add_argument("--manifest", default=None)
        if name == "brk":
            p.add_argument("--n", type=int, required=True,
                           help="steps kept before the END_TOKEN (the table has N+1 descriptors)")
        if name == "util":
            p.add_argument("--tokens", type=int, default=1,
                           help="tokens run since the last util-clear (split-on cadence)")
            p.add_argument("--core-mhz", type=float, default=125.0)
            p.add_argument("--aclk-mhz", type=float, default=450.0)
        p.set_defaults(fn=fn)
    a = ap.parse_args(argv)
    try:
        return a.fn(a)
    except (OSError, BrokerError, ValueError) as e:
        print("JCSEAM_ERROR %s: %s" % (type(e).__name__, e))
        return 2


if __name__ == "__main__":
    sys.exit(main())
