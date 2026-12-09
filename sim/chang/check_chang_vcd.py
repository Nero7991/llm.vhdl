#!/usr/bin/env python3
"""sim/chang/check_chang_vcd.py -- the C hang word's two sources against the units' own signals.

    check_chang_vcd.py <vcd> <attn_block.vhd> <config-name> [--need f1,f2,...]

The VCD is sim/tb_attn_kv_seam's, dumped by sim/chang/run_chang.sh with the wave-option file it
writes: the bench's dbg_hang_s / dbg_kv_s (attn_block's dbg_hang, attn_kv_axi's dbg_kv) and,
for every field, the signal it claims to publish, read by GHDL's own waveform writer.  That is
the oracle: the simulator's dump of u_blk.pk_en, u_kv.gen_rd(0).outst and so on, not the RTL's
assignment of them (GHDL 1.0 has no VHDL-2008 external names; MEASURED 2026-12-08, the
analyser crashes on `<< signal ... >>`).

THE LAYOUT IS READ FROM rtl/attn_block.vhd's `@layout` table (entity c_hang_tap's header), the
one definition.  Every field of the table must have a source here, every bit not in the table
must read 0, and at every settled timestamp each field must equal its source.  Fields whose
source is not dumpable (the `ph` enumeration: GHDL's VCD writer does not handle enumerations)
are checked against an INDEPENDENT port instead: the sweep code against dbg_sw_ph, the four
handshakes against dbg_sw_aux, and `ph` against dbg_sw_ph through ph_t's own declaration (a
sweep code names exactly one phase position; SWPH_NONE excludes all ten).

--need: fields that must take at least two values in this run (a field that never moves has
not been compared against anything).  Prints CHANG_FIELD lines, then CHANG_VCD PASS or FAIL.
"""
import re
import sys

SWPH = {1: "P_RECK", 2: "P_HDR", 3: "P_SCORE", 4: "P_SCW", 5: "P_EPW", 6: "P_RSPASS",
        7: "P_RSACK", 8: "P_RECV", 9: "P_PV", 10: "P_POSN"}

TB = "tb_attn_kv_seam"
# field -> (vcd path, bit or None, transform).  bit: index into a vector signal.
SRC = {
    "sw_code": ((TB, "dbg_ph"), None, lambda v: v & 0xF),
    "is_byp": ((TB, "u_blk", "is_byp"), None, None),
    "ar_prdy": ((TB, "dbg_aux"), 0, None),
    "ar_scv": ((TB, "dbg_aux"), 1, None),
    "sq_busy": ((TB, "dbg_aux"), 2, None),
    "ar_pvv": ((TB, "dbg_aux"), 3, None),
    "sq_hdrv": ((TB, "u_blk", "sq_hdrv"), None, None),
    "pk_en": ((TB, "u_blk", "pk_en"), None, None),
    "pk_got": ((TB, "u_blk", "pk_got"), None, None),
    "pk_pend": ((TB, "u_blk", "pk_pend"), None, None),
    "pk_act": ((TB, "u_blk", "pk_act"), None, None),
    "pv_en": ((TB, "u_blk", "pv_en"), None, None),
    "pv_got": ((TB, "u_blk", "pv_got"), None, None),
    "se_rdy": ((TB, "u_blk", "se_rdy"), None, None),
    "se_sent": ((TB, "u_blk", "se_sent"), None, None),
    "last_p": ((TB, "u_blk", "last_p"), None, None),
    "kr_rdy": ((TB, "u_blk", "kr_rdy"), None, None),
    "vr_rdy": ((TB, "u_blk", "vr_rdy"), None, None),
    "kv_wr_idle": ((TB, "u_blk", "kv_wr_idle"), None, None),
    "kvh": ((TB, "u_blk", "kvh"), None, lambda v: v % 8),
    "pos_i": ((TB, "u_blk", "pos_i"), None, lambda v: v % 65536),
    "pk_cnt": ((TB, "u_blk", "pk_cnt"), None, lambda v: v % 32),
    "pv_cnt": ((TB, "u_blk", "pv_cnt"), None, lambda v: v % 32),
    "flushing": ((TB, "u_kv", "flushing"), None, None),
    "err_cfg": ((TB, "u_kv", "err_cfg"), None, None),
    "err_w": ((TB, "u_kv", "err_w"), None, None),
    "w_outst": ((TB, "u_kv", "w_outst"), None, lambda v: v % 64),
}
for s, p in ((0, "k"), (1, "v")):
    g = "gen_rd(%d)" % s
    SRC.update({
        p + "_outst": ((TB, "u_kv", g, "outst"), None, lambda v: min(v, 15)),
        p + "_arv": ((TB, "u_kv", g, "arv"), None, None),
        p + "_run_v": ((TB, "u_kv", g, "run_v"), None, None),
        p + "_halted": ((TB, "u_kv", g, "halted"), None, None),
        p + "_arready": ((TB, "u_kv", "r_arready"), s, None),
        p + "_rvalid": ((TB, "u_kv", "r_rvalid"), s, None),
        p + "_err": ((TB, "u_kv", "err_rd"), s, None),
        p + "_hit": ((TB, "u_kv", g, "hit"), None, None),
        p + "_c_max": ((TB, "u_kv", g, "c_max"), None, lambda v: v % 65536),
    })
WORDS = {"A": (TB, "dbg_hang_s"), "K": (TB, "dbg_kv_s")}


def parse_layout(path):
    t = open(path).read()
    m = re.search(r"^-- @layout begin.*?\n(.*?)^-- @layout end", t, re.S | re.M)
    if not m:
        sys.exit("CHANG_VCD FAIL no @layout table in %s" % path)
    out = []
    for line in m.group(1).splitlines():
        f = line[2:].split()
        if len(f) < 4:
            continue
        out.append((f[0], int(f[1]), int(f[2]), f[3]))
    return out


def ph_positions(path):
    t = open(path).read()
    m = re.search(r"type ph_t is \((.*?)\);", t, re.S)
    names = [n.strip() for n in m.group(1).replace("\n", " ").split(",")]
    return {n: i for i, n in enumerate(names)}


def read_vcd(path):
    ids, scope = {}, []
    with open(path) as f:
        for line in f:
            tok = line.split()
            if not tok:
                continue
            if tok[0] == "$scope":
                scope.append(tok[2])
            elif tok[0] == "$upscope":
                scope.pop()
            elif tok[0] == "$var":
                name = tok[4].split("[")[0]
                ids.setdefault(tok[3], []).append(tuple(scope + [name]))
            elif tok[0] == "$enddefinitions":
                break
        cur, t = {}, None
        for line in f:
            line = line.strip()
            if not line:
                continue
            if line[0] == "#":
                if t is not None:
                    yield t, cur
                t = int(line[1:])
            elif line[0] in "01uxzUXZ-" and len(line) > 1 and not line.startswith("b"):
                for p in ids.get(line[1:], ()):
                    cur[p] = line[0]
            elif line[0] in "bB":
                v, i = line[1:].split()
                for p in ids.get(i, ()):
                    cur[p] = v
        if t is not None:
            yield t, cur


def ival(s):
    if s is None or any(c not in "01" for c in s):
        return None
    return int(s, 2)


def main():
    vcd, blk, cfg = sys.argv[1:4]
    need = []
    if "--need" in sys.argv:
        need = [x for x in sys.argv[sys.argv.index("--need") + 1].split(",") if x]
    lay = parse_layout(blk)
    pos = ph_positions(blk)
    names = {f[3] for f in lay}
    missing = sorted(n for n in names if n not in SRC and n != "ph")
    if missing:
        print("CHANG_VCD FAIL layout fields with no source in the checker: %s" % missing)
        return 1
    used = {"A": 0, "K": 0}
    for w, hi, lo, n in lay:
        used[w] |= ((1 << (hi - lo + 1)) - 1) << lo
    sweep_pos = {pos[v] for v in SWPH.values()}
    nchk, bad, seen, nts = {n: 0 for n in names}, [], {n: set() for n in names}, 0
    for t, cur in read_vcd(vcd):
        words = {k: ival(cur.get(p)) for k, p in WORDS.items()}
        if None in words.values():
            continue
        nts += 1
        for w in ("A", "K"):
            if words[w] & ~used[w]:
                bad.append((t, w + ".unused", hex(words[w] & ~used[w]), 0))
        for w, hi, lo, n in lay:
            got = (words[w] >> lo) & ((1 << (hi - lo + 1)) - 1)
            seen[n].add(got)
            if n == "ph":
                code = ival(cur.get((TB, "dbg_ph")))
                if code is None:
                    continue
                code &= 0xF
                ok = (got == pos[SWPH[code]]) if code in SWPH else (got not in sweep_pos)
                ok = ok and got < len(pos)
                nchk[n] += 1
                if not ok:
                    bad.append((t, n, got, "sw_code %d" % code))
                continue
            path, bit, tf = SRC[n]
            raw = cur.get(path)
            v = ival(raw)
            if v is None:
                continue
            if bit is not None:
                v = (v >> bit) & 1
            if tf:
                v = tf(v)
            nchk[n] += 1
            if v != got:
                bad.append((t, n, got, v))
    for n in sorted(names):
        print("CHANG_FIELD %s %s checks=%d values=%d" % (cfg, n, nchk[n], len(seen[n])))
    unchecked = sorted(n for n in names if nchk[n] == 0)
    still = sorted(n for n in need if len(seen.get(n, ())) < 2)
    if bad:
        for b in bad[:12]:
            print("CHANG_MISMATCH %s t=%d field=%s word=%s source=%s" % ((cfg,) + b))
    if unchecked:
        print("CHANG_UNCHECKED %s %s" % (cfg, ",".join(unchecked)))
    if still:
        print("CHANG_NEVER_MOVED %s %s" % (cfg, ",".join(still)))
    ok = not bad and not unchecked and not still and nts > 0
    print("CHANG_VCD %s %s timestamps=%d mismatches=%d" % ("PASS" if ok else "FAIL", cfg, nts, len(bad)))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
