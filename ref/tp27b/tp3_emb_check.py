#!/usr/bin/env python3
"""ref/tp27b/tp3_emb_check.py -- the embedding oracle of a TP phase 3 die image (plan
docs/superpowers/plans/2026-12-05-jc-tp-phase3.md Task 2, 2026-12-05).

The question: when rtl/embed_gather.vhd on a phase 3 die gathers token t, does it read the
embedding row of token t, and the SAME bits phase 1's die A gathers for t (phase 3's ids must
equal phase 1's, plan section O)?

WHAT IT READS, AND WHAT IT DOES NOT SHARE WITH THE PRODUCER (tools/emb_gather_place.py):
  * each die's HBM as the loader writes it: the header and the 27 sub-region pieces from
    hw/fk33/host/fk33_load_weights.const_entries (the loader's own entries), walked by this
    file's own piece map;
  * the header's 27 offsets parsed here (0x38 + 8k, 33 bits) and the RTL's address rule
    (embed_gather G_DIV / G_ADDR: q, rr = divmod(t, 48); weight sub-region rr // 2, scale
    sub-region 24 + rr // 16, q * NB * 32 into each) written out again here;
  * the GGUF's own token_embd row (gguf.quants.dequantize), which never touches the packed
    file.
For each sampled token t (64, seeded, plus 0 and the last row):
  E1 the raw nibbles and scales the phase 3 die reads for t equal, bit for bit, what phase 1's
     die A image reads for t through ITS header (two independent placements, one table);
  E2 the decoded row (codebook x scale) is closer to the GGUF row of t than to the GGUF rows
     of t-1 and t+1 (Pearson correlation), and its correlation with row t is >= --min-corr:
     the gather reads token t's row and not a neighbour's (the quantisation is lossy, so this
     is an identity check, not a bit check).

    python3 ref/tp27b/tp3_emb_check.py --dir TP3_EMB_DIR --ref PHASE1_EMB_DIR [--n 64]
Prints TP3_EMB_PASS / TP3_EMB_FAIL.
"""
import argparse, bisect, json, os, random, sys
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path[:0] = [os.path.join(REPO, "hw", "fk33", "host")]
import fk33_load_weights as FLW            # noqa: E402  the loader's entries (what is written)

ROWS = 48
NSUB = 27
GGUF_DEFAULT = "/mnt/storage/llama-models/Qwen3.8-27B-Q4_K_M.gguf"


class Die(object):
    """One die's HBM, built from the loader's emb entries only."""
    def __init__(self, d):
        self.dir = d
        self.m = json.load(open(os.path.join(d, "manifest.json")))
        g = self.m["hbm"].get("emb_gather")
        if not g:
            raise SystemExit("tp3_emb_check: %s places no embedding (hbm.emb_gather)" % d)
        self.base = int(g["base"])
        ext = []
        for e in FLW.const_entries(self.m):
            if not e["kind"].startswith("emb"):
                continue
            path = os.path.join(d, e["file"])
            for p in (e.get("pieces") or [dict(hbm_offset=e["hbm_offset"], nbytes=e["nbytes"],
                                               file_offset=0)]):
                ext.append((int(p["hbm_offset"]), int(p["nbytes"]), path, int(p["file_offset"])))
        ext.sort()
        self.ext, self.keys, self.fh = ext, [x[0] for x in ext], {}
        hdr = self.read(self.base, 4096)
        self.M = int.from_bytes(hdr[0x08:0x0C], "little")
        self.K = int.from_bytes(hdr[0x0C:0x10], "little")
        self.cb = np.frombuffer(hdr[0x20:0x30], dtype=np.int8).astype(np.int64)
        self.offs = []
        for k in range(NSUB):
            lo = int.from_bytes(hdr[0x38 + 8 * k:0x3C + 8 * k], "little")
            hi = int.from_bytes(hdr[0x3C + 8 * k:0x40 + 8 * k], "little")
            self.offs.append(((hi & 1) << 32) | lo)
        self.nb = self.K // 32

    def read(self, addr, n):
        i = bisect.bisect_right(self.keys, addr) - 1
        if i < 0:
            raise SystemExit("tp3_emb_check: %s: read at 0x%X below every loaded piece" % (self.dir, addr))
        a0, n0, path, fo = self.ext[i]
        if addr + n > a0 + n0:
            raise SystemExit("tp3_emb_check: %s: read 0x%X+%d is not inside one loaded piece"
                             % (self.dir, addr, n))
        f = self.fh.get(path) or open(path, "rb")
        self.fh[path] = f
        f.seek(fo + addr - a0)
        return f.read(n)

    def row_raw(self, t):
        q, rr = divmod(t, ROWS)
        rowb = self.nb * 32
        w = np.frombuffer(self.read((self.base + self.offs[rr // 2] + q * rowb) % (1 << 33), rowb),
                          dtype=np.uint8).reshape(self.nb, 32)
        s = np.frombuffer(self.read((self.base + self.offs[24 + rr // 16] + q * rowb) % (1 << 33),
                                    rowb), dtype=np.uint8).reshape(self.nb, 32)
        half, kk = rr % 2, rr % 16
        nib = w[:, 16 * half:16 * half + 16]
        sc = s[:, 2 * kk:2 * kk + 2].copy().view("<u2").reshape(self.nb)
        return nib.copy(), sc

    def row_val(self, t):
        nib, sc = self.row_raw(t)
        idx = np.empty((self.nb, 32), dtype=np.int64)
        idx[:, 0::2] = nib & 15
        idx[:, 1::2] = nib >> 4
        return (self.cb[idx] * sc.astype(np.int64)[:, None]).reshape(-1)[:self.K].astype(np.float64)


def gguf_rows(path, toks):
    from gguf import GGUFReader
    from gguf.quants import dequantize
    rd = GGUFReader(path, "r")
    t = next(x for x in rd.tensors if x.name == "token_embd.weight")
    out = {}
    for r in sorted(set(toks)):
        out[r] = dequantize(t.data[r:r + 1], t.tensor_type).reshape(-1).astype(np.float64)
    return out


def corr(a, b):
    a = a - a.mean(); b = b - b.mean()
    return float((a * b).sum() / np.sqrt((a * a).sum() * (b * b).sum()))


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True, help="the phase 3 die image with the embedding (-emb)")
    ap.add_argument("--ref", required=True, help="phase 1's die A -emb image")
    ap.add_argument("--gguf", default=GGUF_DEFAULT)
    ap.add_argument("--n", type=int, default=64)
    ap.add_argument("--seed", type=int, default=20261205)
    ap.add_argument("--min-corr", type=float, default=0.95)
    a = ap.parse_args(argv)
    die, ref = Die(a.dir), Die(a.ref)
    if (die.M, die.K) != (ref.M, ref.K):
        print("TP3_EMB_FAIL table %dx%d, phase 1's %dx%d" % (die.M, die.K, ref.M, ref.K))
        return 1
    rng = random.Random(a.seed)
    toks = sorted(set(rng.sample(range(1, die.M - 1), a.n)) | {0, die.M - 1})
    G = gguf_rows(a.gguf, [x for t in toks for x in (t - 1, t, t + 1) if 0 <= x < die.M])
    bad, cmin = [], 1.0
    for t in toks:
        try:
            n3, s3 = die.row_raw(t)
        except SystemExit as e:
            bad.append("token %d: %s" % (t, e))
            continue
        n1, s1 = ref.row_raw(t)
        if not (np.array_equal(n3, n1) and np.array_equal(s3, s1)):
            bad.append("E1 token %d: nibbles/scales differ from phase 1's" % t)
        v = die.row_val(t)
        c = {x: corr(v, G[x]) for x in (t - 1, t, t + 1) if x in G}
        cmin = min(cmin, c[t])
        if max(c, key=c.get) != t or c[t] < a.min_corr:
            bad.append("E2 token %d: correlation %s" % (t, {k: round(w, 4) for k, w in c.items()}))
    for b in bad[:8]:
        print("TP3_EMB BAD " + b)
    print("TP3_EMB_%s %d tokens, %d wrong; E1 phase 1 bit-equal, E2 min corr with own GGUF row "
          "%.4f (band %.2f)" % ("PASS" if not bad else "FAIL", len(toks), len(bad), cmin, a.min_corr))
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
