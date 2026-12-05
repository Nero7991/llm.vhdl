#!/usr/bin/env python3
"""tools/jc/jc_temps.py -- temperatures and regulator telemetry DURING a Jungle Cat run.

The broker (tools/jc/jc_broker.py) holds the board BMC's only CoE connection for the whole
run, so sqrl_bridge/jc_telemetry.py cannot scan then. The broker therefore samples the BMC's
regulator telemetry itself, between requests, over the connection it already holds
(coe.CoE.bmc_read, CMD_BMC_I2C), every --telemetry-secs (default 5 s), and keeps the samples
in a ring this tool reads with the broker's `telemetry` op:

    {"op":"telemetry"}                       -> {"ok":true,"next":K,...}       (no board traffic)
    {"op":"telemetry","now":true}            -> as above, then one fresh sample, whose seq is K
    {"op":"telemetry","since":K}             -> also "samples": every kept sample with seq >= K

WHAT A SAMPLE HOLDS, per BMC slot (A, B): vrm_temp (VCCINT regulator, deg C, integer),
vrm_v / vrm_a (VCCINT volts / amps), hbm_v / hbm_a (HBM regulator); and per die, from its own
SYSMON (Oren's ruling 2026-12-03: the bridge's read scans under IR 0xde4/0x937, replayed byte
for byte): slr0/slr1 temp, vccint, vccaux, vccbram. With SYSMON values in the run's samples,
max_slr0/max_slr1 are their maxima DURING the run (slr_from=run(<n samples>)); only without
them (a broker run with --no-telemetry-sysmon, or an older broker) do they fall back to the
`JCTEL_DIE` lines of a jc_telemetry.py scan taken with the broker stopped (slr_from=pre(-Ns)).

FABRIC SYSMON (2026-12-03). A card built with JC_SYSMON=1 reads both SLRs' SYSMONs in fabric
(rtl/jc_sysmon_win.vhd) and serves them at host offset FABRIC_BASE (0x2F000, the token loop's
window + 0xF000): current, max and min since the last CLEAR, and the SYSMON's own max/min since
configuration, per SLR, for temperature, VCCINT, VCCAUX and VCCBRAM. The broker reads that page
with ONE plain RD_INC per die per sample (no BMC command, no JTAG beyond the USER3 frame it
already uses), unless --no-telemetry-fabric. A die whose ID word is not FABRIC_ID (an older
bitstream reads 0 there) is `absent`, never an error and never a zero. In a sample, "fabric"
holds parse_fabric()'s dict per die and the per-die SYSMON fields fall back to the fabric's
current values where the JTAG replay gave none ("dies_src": jtag | fabric). The summary line
then reads slr_from=fabric(n) and adds fab=<n> fab_max_slr0/1 (the fabric MAX registers: peaks
between samples) fab_vccint_min fab_ot fab_alarm. `mark` and `wrap` first CLEAR the fabric
max/min on each die that has the page (a keyed write, FABRIC_CLEAR; --no-fabric-clear skips it),
so fab_max_* is the peak since the run's mark.

A missing value is never a zero: a failed sample is kept with ok=false and its error, its
fields are empty in the CSV, and the summary counts it under `missing`.

    jc_temps.py mark    --sock S [--no-now] [--no-fabric-clear] [--die D ...]
                                                            -> ^JCTEMP_MARK next=K | ^JCTEMP_MARK none err=...
    jc_temps.py collect --sock S --since K|none --csv OUT --run R [--die A --die B]
                        [--prefix CTXTEST] [--scan FILE ...] [--no-now]
    jc_temps.py wrap    --sock S --csv OUT --run R [--die ...] [--prefix P] [--scan FILE ...] -- CMD ...
    jc_temps.py post    --run R --end-epoch T [--die ...] [--prefix P] --scan FILE ...

collect prints one line per die (line-anchored):
    <PREFIX>_TEMP run=R die=D max_slr0=X max_slr1=X slr_from=run(n)|pre(-Ns)|na vrm_max=X
                  vrm_a_max=X vccint_min=X sysmon_vccint_min=X hbm_a_max=X samples=N missing=M
                  span_s=S [fab=N fab_max_slr0=X fab_max_slr1=X fab_vccint_min=X fab_ot=0|1
                  fab_alarm=0|1, only when the die has the fabric page] [telemetry=...]
with `na` for anything not measured. `post` prints <PREFIX>_TEMP_POST run=R die=D slr0=X
slr1=X delay_s=S from the first JCTEL_DIE scan after the run ended. wrap exits with the
command's own status: telemetry never changes a test's verdict.

Die D's regulator rows are BMC slot D's (bus 0x00 = slot A = JTAG device 0 = module A on
chain AB, MEASURED 2026-10-06 for the chain; the slot-to-bus mapping is the bridge's).
NO hardware access of its own: it is a broker client like jc_seam.py; a real run is the main
session's or Oren's.
"""
import argparse, datetime, json, os, re, socket, subprocess, sys, time

FIELDS = ("vrm_temp", "vrm_v", "vrm_a", "hbm_v", "hbm_a")
SYSMON_FIELDS = tuple("slr%d_%s" % (slr, reg) for reg in ("temp", "vccint", "vccaux", "vccbram")
                      for slr in (0, 1))
# ---- the fabric SYSMON page (rtl/jc_sysmon_win.vhd's map; host offset = FABRIC_BASE + off)
FABRIC_BASE = 0x2F000          # hw/jc/card/gen_jc_card.py TOK_CTL_BASE 0x20000 + page 0xF000
FABRIC_ID = 0x534D4F4E         # "SMON"
FABRIC_VERSIONS = (1,)
FABRIC_WORDS = 56              # 0x00..0xDC: everything the map defines for two SLRs
FABRIC_CTRL = 0x0C
FABRIC_CLEAR = 0x434C5201      # "CLR" key in [31:8], bit 0: CLEAR (any other value is ignored)
FABRIC_REGS = ("temp", "vccint", "vccaux", "vccbram")
FABRIC_FIELDS = (["fab_src"]
                 + ["slr%d_%s_%s" % (s, r, k) for k in ("max", "min", "hwmax", "hwmin")
                    for r in FABRIC_REGS for s in (0, 1)]
                 + ["slr%d_%s" % (s, f) for f in ("flags", "hb", "tmo", "jdef") for s in (0, 1)])
CSV_HEADER = (["seq", "ts", "t", "ok", "slot"] + list(FIELDS) + list(SYSMON_FIELDS)
              + list(FABRIC_FIELDS) + ["cost_ms", "err"])


# ---------------------------------------------------------------- decoding (broker side)

def _s(v, bits):
    return v - (1 << bits) if v & (1 << (bits - 1)) else v


def linear11(v):
    """PMBus LINEAR11: 5-bit signed exponent [15:11], 11-bit signed mantissa [10:0]."""
    return _s(v & 0x7FF, 11) * 2.0 ** _s(v >> 11, 5)


def decode(field, raw):
    """Raw reply bytes of one coe.BMC_TELEMETRY_READS entry -> a float, by field name."""
    if field == "vrm_temp":
        if len(raw) != 1:
            raise ValueError("vrm_temp needs 1 byte, got %d" % len(raw))
        return float(_s(raw[0], 8))
    if len(raw) != 2:
        raise ValueError("%s needs 2 bytes, got %d" % (field, len(raw)))
    v = int.from_bytes(raw, "little")
    if field in ("vrm_v", "hbm_v"):
        return v / 256.0                 # LINEAR16, VOUT_MODE exponent -8 (bridge's reading)
    if field in ("vrm_a", "hbm_a"):
        return linear11(v)
    raise ValueError("unknown field %r" % field)


def decode_sysmon(reg, w):
    """A 16-bit SYSMON DRP reading (coe.CoE.sysmon_read) -> deg C or volts. UG580, on-chip
    reference: T = code x 509.3140064 / 2^16 - 280.23087870; supplies code x 3 / 2^16. The
    full 16-bit (averaged) code is used; sqrl_bridge prints the 10-bit code's value
    (code >> 6: its fixture temperatures are exact multiples of 64 codes), so it can read up
    to 0.5 C lower than this."""
    if not 0 <= w <= 0xFFFF:
        raise ValueError("SYSMON code %r is not 16 bits" % (w,))
    if reg == "temp":
        return w * 509.3140064 / 65536 - 280.23087870
    if reg in ("vccint", "vccaux", "vccbram"):
        return w * 3.0 / 65536
    raise ValueError("unknown SYSMON register %r" % (reg,))


def _fab_word(w, reg):
    """A fabric value word: [31] valid, [30:16] zero, [15:0] the code. None when not valid;
    ValueError when the shape is wrong (a page that is not the map)."""
    if not w >> 31:
        if w:
            raise ValueError("fabric word %#010x: invalid but not zero" % w)
        return None
    if w & 0x7FFF0000:
        raise ValueError("fabric word %#010x: bits 30:16 set" % w)
    return decode_sysmon(reg, w & 0xFFFF)


def parse_fabric(words):
    """The page as FABRIC_WORDS words from FABRIC_BASE -> ({field: value}, None), or
    (None, why) when the die has no fabric SYSMON (ID not FABRIC_ID: an older bitstream reads
    0) or a VERSION this tool does not know. Fields: slr<s>_<reg> (current), slr<s>_<reg>_max
    / _min (since CLEAR), _hwmax / _hwmin (the SYSMON's own, since configuration), each in deg C
    or volts or None; slr<s>_ot, _ot_sticky, _alarm, _alarm_sticky, _jtag, _jtag_sticky, _por
    (0/1), slr<s>_flags (the raw FLAGS word), _hb, _tmo, _jdef (counters); nslr, adc_div,
    clk_mhz, version."""
    if len(words) < FABRIC_WORDS:
        return None, "short page: %d words" % len(words)
    if words[0] != FABRIC_ID:
        return None, "no fabric SYSMON (ID %#010x)" % words[0]
    if words[1] not in FABRIC_VERSIONS:
        return None, "fabric SYSMON VERSION %d unknown to this tool" % words[1]
    caps, flags = words[2], words[4]
    nslr = caps & 0xF
    if nslr not in (1, 2):
        raise ValueError("fabric CAPS %#010x: %d SLRs" % (caps, nslr))
    f = {"version": words[1], "nslr": nslr, "adc_div": (caps >> 8) & 0xFF,
         "clk_mhz": (caps >> 16) & 0xFF}
    w = lambda off: words[off // 4]
    for s in range(nslr):
        for c, reg in enumerate(FABRIC_REGS):
            f["slr%d_%s" % (s, reg)] = _fab_word(w(0x40 + 0x40 * s + 4 * c), reg)
            f["slr%d_%s_max" % (s, reg)] = _fab_word(w(0x50 + 0x40 * s + 4 * c), reg)
            f["slr%d_%s_min" % (s, reg)] = _fab_word(w(0x60 + 0x40 * s + 4 * c), reg)
            f["slr%d_%s_hwmax" % (s, reg)] = _fab_word(w(0x70 + 0x40 * s + 4 * c), reg)
            f["slr%d_%s_hwmin" % (s, reg)] = _fab_word(w(0xC0 + 0x10 * s + 4 * c), reg)
        for name, bit in (("ot", 0), ("alarm", 4), ("ot_sticky", 8), ("alarm_sticky", 12),
                          ("por", 16), ("jtag", 20), ("jtag_sticky", 24)):
            f["slr%d_%s" % (s, name)] = (flags >> (bit + s)) & 1
        f["slr%d_flags" % s] = flags
        f["slr%d_hb" % s] = w(0x14 + 4 * s)
        f["slr%d_tmo" % s] = w(0x20 + 4 * s)
        f["slr%d_jdef" % s] = w(0x30 + 4 * s)
    return f, None


# ---------------------------------------------------------------- the broker client

BUSY_TRIES, BUSY_SLEEP = 40, 0.05


def request(sock, req, timeout=30.0):
    """One request on its own connection. A "Busy:" refusal (the broker had not yet seen the
    previous client's close: back-to-back clients, e.g. fabric_clear then mark) executed
    nothing, so it is retried, BUSY_TRIES times BUSY_SLEEP apart."""
    for _ in range(BUSY_TRIES - 1):
        r = _request_once(sock, req, timeout)
        if not (r.get("ok") is False and str(r.get("err", "")).startswith("Busy:")):
            return r
        time.sleep(BUSY_SLEEP)
    return _request_once(sock, req, timeout)


def _request_once(sock, req, timeout=30.0):
    k = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    k.settimeout(timeout)
    try:
        k.connect(sock)
        k.sendall((json.dumps(req, separators=(",", ":")) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            c = k.recv(1 << 20)
            if not c:
                break
            buf += c
    finally:
        k.close()
    if not buf:
        raise ConnectionError("the broker closed the connection without a reply")
    return json.loads(buf)


def fabric_clear(sock, dies):
    """CLEAR the fabric max/min on every die whose page answers FABRIC_ID (plain rd32/wr32
    through the broker). Returns ["JCTEMP_FABRIC_CLEAR die=D cleared|absent|err=..."]. Never
    raises: a die that cannot be cleared is reported and the run goes on."""
    out = []
    for d in dies:
        try:
            r = request(sock, {"die": d, "op": "rd32", "off": FABRIC_BASE})
            if not r.get("ok"):
                raise RuntimeError(r.get("err", "rd32 failed"))
            if r.get("val") != FABRIC_ID:
                out.append("JCTEMP_FABRIC_CLEAR die=%s absent" % d)
                continue
            r = request(sock, {"die": d, "op": "wr32", "off": FABRIC_BASE + FABRIC_CTRL,
                               "val": FABRIC_CLEAR})
            if not r.get("ok"):
                raise RuntimeError(r.get("err", "wr32 failed"))
            out.append("JCTEMP_FABRIC_CLEAR die=%s cleared" % d)
        except Exception as e:
            out.append("JCTEMP_FABRIC_CLEAR die=%s err=%s"
                       % (d, re.sub(r"\s+", "_", "%s: %s" % (type(e).__name__, e))[:120]))
    return out


def mark(sock, now=True):
    """The broker's next sample seq (after a fresh sample when `now`). Raises on any
    failure; the caller records the run as having no telemetry mark."""
    r = request(sock, {"op": "telemetry", "now": bool(now)})
    if not r.get("ok"):
        raise RuntimeError(r.get("err", "telemetry op failed"))
    if "next" not in r:
        raise RuntimeError("the broker's telemetry reply carries no `next`")
    return int(r["next"])


def fetch(sock, since, now=True):
    """(samples with seq >= since, the reply). Raises on any failure."""
    r = request(sock, {"op": "telemetry", "since": int(since), "now": bool(now)})
    if not r.get("ok"):
        raise RuntimeError(r.get("err", "telemetry op failed"))
    return r.get("samples") or [], r


# ---------------------------------------------------------------- CSV and summary

def _fmt(v):
    return "" if v is None else ("%g" % v if isinstance(v, float) else str(v))


def csv_rows(samples):
    rows = []
    for smp in samples:
        slots = smp.get("slots") or {}
        names = sorted(slots) or ["-"]
        for slot in names:
            f = slots.get(slot) or {}
            g = (smp.get("dies") or {}).get(slot) or {}
            fb = (smp.get("fabric") or {}).get(slot) or {}
            fb = dict(fb, fab_src=("fabric" if "version" in fb else
                                   ("absent" if "absent" in fb else None)))
            rows.append([_fmt(smp.get("seq")), smp.get("ts", ""), _fmt(smp.get("t")),
                         "1" if smp.get("ok") else "0", slot]
                        + [_fmt(f.get(k)) for k in FIELDS]
                        + [_fmt(g.get(k)) for k in SYSMON_FIELDS]
                        + [_fmt(fb.get(k)) for k in FABRIC_FIELDS]
                        + [_fmt(smp.get("cost_ms")), (smp.get("err") or "").replace(",", ";")])
    return rows


def write_csv(path, samples):
    d = os.path.dirname(os.path.abspath(path))
    os.makedirs(d, exist_ok=True)
    with open(path, "w") as f:
        f.write(",".join(CSV_HEADER) + "\n")
        for r in csv_rows(samples):
            f.write(",".join(r) + "\n")


_DIE_LINE = re.compile(r"^JCTEL_DIE ts=(\S+) die=(\S+) (.*)$")


def parse_scans(paths):
    """Every `JCTEL_DIE ts=... die=D slr0_temp=X slr1_temp=Y ...` line (jc_telemetry.py
    --print-dies) in the files, as [(epoch, die, {key: float|None})]. Unreadable files and
    malformed lines are skipped (a scan that is not there is `na`, not an error)."""
    out = []
    for p in paths or ():
        try:
            text = open(p, errors="replace").read()
        except OSError:
            continue
        for line in text.splitlines():
            m = _DIE_LINE.match(line.strip())
            if not m:
                continue
            try:
                t = datetime.datetime.fromisoformat(m.group(1)).timestamp()
            except ValueError:
                continue
            kv = {}
            for tok in m.group(3).split():
                k, sep, v = tok.partition("=")
                if not sep:
                    continue
                try:
                    kv[k] = float(v)
                except ValueError:
                    kv[k] = None
            out.append((t, m.group(2), kv))
    return sorted(out, key=lambda x: x[0])


def _max(vals):
    vals = [v for v in vals if v is not None]
    return max(vals) if vals else None


def _min(vals):
    vals = [v for v in vals if v is not None]
    return min(vals) if vals else None


def _na(v, fmt="%.1f"):
    return "na" if v is None else fmt % v


def summary(prefix, run, die, samples, scans=(), start_epoch=None, unavailable=None):
    """One <prefix>_TEMP line for one die. A sample counts as present for the die only
    if it is ok and carries the die's vrm_temp; everything else is `missing`."""
    good = [s for s in samples if s.get("ok") and ((s.get("slots") or {}).get(die) or {}).get("vrm_temp") is not None]
    f = [(s.get("slots") or {}).get(die) or {} for s in good]
    g = [((s.get("dies") or {}).get(die) or {}) for s in samples if s.get("ok")]
    run0 = _max(x.get("slr0_temp") for x in g)
    run1 = _max(x.get("slr1_temp") for x in g)
    # the fabric page of this die in the ok samples (parse_fabric dicts; absent ones dropped)
    fab = [((s.get("fabric") or {}).get(die) or {}) for s in samples if s.get("ok")]
    fab = [x for x in fab if "version" in x]
    src_fab = [s for s in samples if s.get("ok") and (s.get("dies_src") or {}).get(die) == "fabric"]
    pre = [x for x in scans if x[1] == die and (start_epoch is None or x[0] <= start_epoch)]
    slr = pre[-1] if pre else None
    if (run0 is not None or run1 is not None) and src_fab and len(src_fab) == len(
            [x for x in g if x.get("slr0_temp") is not None or x.get("slr1_temp") is not None]):
        m0, m1, src = run0, run1, "fabric(%d)" % len(src_fab)
    elif run0 is not None or run1 is not None:
        m0, m1, src = run0, run1, "run(%d)" % sum(1 for x in g if x.get("slr0_temp") is not None)
    else:
        m0 = slr[2].get("slr0_temp") if slr else None
        m1 = slr[2].get("slr1_temp") if slr else None
        src = ("pre(-%ds)" % round(start_epoch - slr[0]) if slr and start_epoch is not None
               else ("pre" if slr else "na"))
    ts = [s.get("t") for s in samples if s.get("t") is not None]
    parts = ["%s_TEMP run=%s die=%s" % (prefix, run, die),
             "max_slr0=%s" % _na(m0),
             "max_slr1=%s" % _na(m1),
             "slr_from=%s" % src,
             "vrm_max=%s" % _na(_max(x.get("vrm_temp") for x in f), "%.0f"),
             "vrm_a_max=%s" % _na(_max(x.get("vrm_a") for x in f), "%.2f"),
             "vccint_min=%s" % _na(_min(x.get("vrm_v") for x in f), "%.3f"),
             "sysmon_vccint_min=%s" % _na(_min(x.get(k) for x in g for k in ("slr0_vccint", "slr1_vccint")), "%.3f"),
             "hbm_a_max=%s" % _na(_max(x.get("hbm_a") for x in f), "%.2f"),
             "samples=%d" % len(good),
             "missing=%d" % (len(samples) - len(good)),
             "span_s=%s" % (_na(max(ts) - min(ts), "%.0f") if len(ts) >= 2 else "na")]
    # the fabric group only when this die had the page: a card without JC_SYSMON=1 prints the
    # line exactly as before
    if fab:
        parts += [
             "fab=%d" % len(fab),
             "fab_max_slr0=%s" % _na(_max(x.get("slr0_temp_max") for x in fab)),
             "fab_max_slr1=%s" % _na(_max(x.get("slr1_temp_max") for x in fab)),
             "fab_vccint_min=%s" % _na(_min(x.get(k) for x in fab
                                            for k in ("slr0_vccint_min", "slr1_vccint_min")), "%.3f"),
             "fab_ot=%s" % ("1" if any(x.get("slr0_ot_sticky") or x.get("slr1_ot_sticky") for x in fab)
                            else "0"),
             "fab_alarm=%s" % ("1" if any(x.get("slr0_alarm_sticky") or x.get("slr1_alarm_sticky")
                                          for x in fab) else "0")]
    if unavailable:
        parts.append("telemetry=unavailable(%s)" % re.sub(r"\s+", "_", str(unavailable))[:120])
    return " ".join(parts)


def post_lines(prefix, run, dies, end_epoch, scans):
    out = []
    for d in dies:
        after = [x for x in scans if x[1] == d and x[0] >= end_epoch]
        if not after:
            out.append("%s_TEMP_POST run=%s die=%s slr0=na slr1=na delay_s=na" % (prefix, run, d))
            continue
        t, _, kv = after[0]
        out.append("%s_TEMP_POST run=%s die=%s slr0=%s slr1=%s delay_s=%d"
                   % (prefix, run, d, _na(kv.get("slr0_temp")), _na(kv.get("slr1_temp")),
                      round(t - end_epoch)))
    return out


def do_collect(a, start_epoch=None):
    samples, why = [], None
    if a.since in (None, "none", ""):
        why = "no mark before the run"
    else:
        try:
            samples, r = fetch(a.sock, int(a.since), now=not a.no_now)
            if r.get("dropped"):
                why = "ring overflow: samples before seq %s were dropped" % r.get("oldest")
            elif not r.get("enabled", True):
                why = "broker telemetry disabled: %s" % (r.get("disabled") or "off")
        except Exception as e:
            why = "%s: %s" % (type(e).__name__, e)
    if a.csv:
        try:
            write_csv(a.csv, samples)
        except OSError as e:
            why = (why + "; " if why else "") + "csv %s" % e
    scans = parse_scans(a.scan)
    reason = why or (None if samples else "no samples")
    lines = [summary(a.prefix, a.run, d, samples, scans, start_epoch, reason) for d in a.die]
    for l in lines:
        print(l, flush=True)
    return lines


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    pm = sub.add_parser("mark")
    pm.add_argument("--sock", required=True)
    pm.add_argument("--no-now", action="store_true")
    pm.add_argument("--no-fabric-clear", action="store_true")
    pm.add_argument("--die", action="append", default=[])
    for name in ("collect", "wrap", "post"):
        p = sub.add_parser(name)
        if name != "post":
            p.add_argument("--sock", required=True)
            p.add_argument("--csv")
            p.add_argument("--no-now", action="store_true")
        p.add_argument("--run", required=True)
        p.add_argument("--die", action="append", default=[])
        p.add_argument("--prefix", default="JC")
        p.add_argument("--scan", action="append", default=[])
        if name == "collect":
            p.add_argument("--since", required=True)
            p.add_argument("--start-epoch", type=float)
        if name == "post":
            p.add_argument("--end-epoch", type=float, required=True)
        if name == "wrap":
            p.add_argument("--no-fabric-clear", action="store_true")
            p.add_argument("argv", nargs=argparse.REMAINDER)
    a = ap.parse_args(argv)
    if a.cmd == "mark":
        if not a.no_fabric_clear:
            for l in fabric_clear(a.sock, a.die or ["A", "B"]):
                print(l, flush=True)
        try:
            print("JCTEMP_MARK next=%d" % mark(a.sock, now=not a.no_now), flush=True)
        except Exception as e:
            print("JCTEMP_MARK none err=%s" % re.sub(r"\s+", "_", "%s: %s" % (type(e).__name__, e))[:160],
                  flush=True)
        return 0
    a.die = a.die or ["A", "B"]
    if a.cmd == "post":
        for l in post_lines(a.prefix, a.run, a.die, a.end_epoch, parse_scans(a.scan)):
            print(l, flush=True)
        return 0
    if a.cmd == "collect":
        do_collect(a, a.start_epoch)
        return 0
    cmd = a.argv[1:] if a.argv[:1] == ["--"] else a.argv
    if not cmd:
        ap.error("wrap needs a command after --")
    if not a.no_fabric_clear:
        for l in fabric_clear(a.sock, a.die):
            print(l, flush=True)
    try:
        a.since = str(mark(a.sock, now=not a.no_now))
    except Exception as e:
        print("JCTEMP_MARK none err=%s" % re.sub(r"\s+", "_", "%s: %s" % (type(e).__name__, e))[:160],
              flush=True)
        a.since = None
    t0 = time.time()
    rc = subprocess.call(cmd)
    do_collect(a, t0)
    return rc


if __name__ == "__main__":
    sys.exit(main())
