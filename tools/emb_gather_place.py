#!/usr/bin/env python3
"""tools/emb_gather_place.py -- put token_embd.weight into a packed die's HBM for the on-card
gather (spec docs/superpowers/specs/2026-12-02-jc-embedding-in-hbm-design.md, option E2;
plan docs/superpowers/plans/2026-12-02-jc-embedding-in-hbm.md, task 1).

    tools/emb_gather_place.py --manifest SRC/manifest.json --mv4i token_embd.weight.mv4i \\
        --dtbl DIE_PROGRAM/token.dtbl --out NEW_DIR [--sample 4096] [--seed N] [--all-rows]
    tools/emb_gather_place.py side NEW_DIR/manifest.json OUT.json   # the table alone, for
        coe_load.py load --append onto a die already holding SRC's weight image

A POST-PASS over an already packed die image: every placed tensor keeps its address, so the
weight image a card already holds is unchanged. SRC is only read; NEW_DIR must not exist (or
be empty) and receives symlinks to SRC's files, the rewritten 4 KB header and a new manifest.

WHY IT FITS (spec section 1). The arena is sized for every attention layer of the model, but
a split die runs only its own: `tools/gen_layer_program.py` stamps a C job's ordinal as the
GLOBAL attention index, and `rtl/attn_kv_axi.vhd` addresses
`base + ((layer*N_KVH + head)*MAXCTX + pos)*REC_B`. Die A's ordinals are 0..7, so with
`kv_bytes_per_token` = 8 layers, `server/pl_backend.c`'s `vb = kb + MAXPOS*bpt/2` puts V right
after K's 8 layers and the top of the KV extent is free. The ordinals are READ from the die's
own token program and refused outside [0, n): a program whose ordinals start above 0 (die B)
would put K over V under this sizing.

THE PAGE TABLE ALREADY EXISTS. `rtl/embed_gather.vhd` reads the 27 sub-region offsets from the
header at `emb_base` and adds them modulo 2^33. Each of the 27 sub-regions (24 weight, 3 scale)
is placed on its own and the header is rewritten with `(addr - base) mod 2^33`.

CHECKS (each refuses; `EMBPLACE_OK` only when all pass):
  P1 the RTL's header rules (embed_gather G_HCHK) on the rewritten header;
  P2 every new extent 4 KB aligned, inside HBM, not across the 4 GiB stack line;
  P3 no new extent overlaps any manifest object, the GDN state, the GDN constants, the
     descriptor arena, the host windows or the die's KV at card_c_maxpos (an interval check
     independent of the allocator);
  P4 the 27 equalities: base + offset_k = piece_k address (mod 2^33), and piece_k's file range is
     sub-region k of the file;
  P5 a value oracle: a decoder that follows the RTL's address arithmetic over an HBM view built
     from the loader's own entries (fk33_load_weights.const_entries) equals PackedTensor on the
     file, raw nibbles and scales on every row (--all-rows) or on the boundary rows plus a seeded
     sample, and the BFP row on the boundary rows and the sample;
  P6 the KV ceiling is at or above kv_base + card_c_maxpos * kv_bytes_per_token.
Host only. No hardware.
"""
import argparse, copy, hashlib, json, os, random, sys, time

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, ".."))
sys.path[:0] = [HERE, os.path.join(REPO, "hw", "fk33", "host")]
import embed_gather as EG          # noqa: E402
import hbm_map as HM               # noqa: E402
import dprog_oracle as DO          # noqa: E402

A4 = 4096
HDR_BYTES = 4096
STACK_LINE = 1 << 32
ADDR_MOD = 1 << 33
N_SUB = 27
TABLE = "token_embd.weight"
HDR_FILE = "token_embd.gather_hdr.bin"
# rtl/embed_gather.vhd G_HCHK, by byte offset: (offset, width, value)
HCHK = ((0x18, 2, 48), (0x1A, 2, 24), (0x1C, 2, 32), (0x1E, 2, 256), (0x34, 4, 3))
MAGIC = 0x4D563449


class PlaceError(Exception):
    pass


def al4(n):
    return (n + A4 - 1) // A4 * A4


def blake(path):
    d = hashlib.blake2b(digest_size=16)
    with open(path, "rb") as f:
        for c in iter(lambda: f.read(1 << 24), b""):
            d.update(c)
    return d.hexdigest()


# ------------------------------------------------------------------ the program's KV layers
def attn_ordinals(dtbl_path):
    w = [int(x, 16) for x in open(dtbl_path) if x.strip()]
    return sorted({d.ordinal for d in DO.decode_d_table(w) if d.opcode == DO.OP_C_JOB})


def local_kv(mani, ordinals):
    """(n_local, bytes per token) for a die whose C jobs carry `ordinals`. Refuses any set
    that is not exactly 0..n-1 with n the manifest's own attention block count."""
    h = mani["hbm"]
    try:
        n_attn = HM.attn_ordinal_count(mani)      # one per block (PP), one per half (TP, 2g+h)
    except ValueError as e:
        raise PlaceError("the manifest's attention ordinals cannot be counted: %s" % e)
    if not ordinals:
        raise PlaceError("the program has no C job: nothing to size the KV by")
    if ordinals != list(range(len(ordinals))):
        raise PlaceError("the program's attention ordinals are %s, not 0..n-1: under a local KV "
                         "sizing an ordinal at or above n puts K over V (die B's program is 8..15)"
                         % ordinals)
    if len(ordinals) != n_attn:
        raise PlaceError("the program has %d attention ordinals, the manifest holds %d attention "
                         "ordinals" % (len(ordinals), n_attn))
    if len(ordinals) > int(h["kv_layers"]):
        raise PlaceError("more attention ordinals than the arena's kv_layers")
    return len(ordinals), len(ordinals) * int(h["kv_bytes_per_layer_per_token"])


# ------------------------------------------------------------------ what the die already uses
def used_extents(mani, kv_used_bytes):
    """Every byte range the die owns: (lo, hi, label). Read from the manifest, never derived."""
    h = mani["hbm"]
    out = []
    for e in mani["files"]:
        for p in HM.file_pieces(e):
            out.append((p["hbm_offset"], p["hbm_offset"] + p["nbytes"], "file " + e["file"]))
    out.append((int(h["gdn_state_base"]), int(h["gdn_state_base"]) + int(h["gdn_state_bytes"]), "gdn_state"))
    if h.get("gdn_const_bytes"):
        out.append((int(h["gdn_const_base"]), int(h["gdn_const_base"]) + int(h["gdn_const_bytes"]), "gdn_const"))
    out.append((int(h["desc_arena_base"]), int(h["desc_arena_base"]) + int(h["desc_arena_bytes"]), "desc_arena"))
    out.append((int(h["host_x_base"]), int(h["size"]), "host windows"))
    out.append((int(h["kv_base"]), int(h["kv_base"]) + kv_used_bytes, "kv (local, card_c_maxpos)"))
    return sorted(out)


def free_ranges(used, size):
    cur, out = 0, []
    for a, b, _ in used:
        if a > cur:
            out.append((cur, a))
        cur = max(cur, b)
    if cur < size:
        out.append((cur, size))
    split = []
    for a, b in out:                      # never across the stack line (coe_load refuses it)
        if a < STACK_LINE < b:
            split += [(a, STACK_LINE), (STACK_LINE, b)]
        else:
            split.append((a, b))
    return [(al4(a), b // A4 * A4) for a, b in split if b // A4 * A4 - al4(a) > 0]


def place(free, kv_lo, kv_hi, sizes):
    """First fit. Ranges outside the KV extent first, largest first, bottom-up; then the KV
    extent top-down, so the KV keeps the lowest addresses above kv_base. Returns addresses in
    `sizes` order."""
    rng = []
    for a, b in free:
        in_kv = a >= kv_lo and b <= kv_hi
        rng.append([a, b, in_kv])
    rng.sort(key=lambda r: (r[2], -(r[1] - r[0])))
    out = []
    for n in sizes:
        for r in rng:
            if r[1] - r[0] >= al4(n):
                if r[2]:
                    r[1] -= al4(n); out.append(r[1])
                else:
                    out.append(r[0]); r[0] += al4(n)
                break
        else:
            raise PlaceError("no free range holds %d more bytes (placed %d of %d)" % (n, len(out), len(sizes)))
    return out


# ------------------------------------------------------------------ the header
def rewrite_header(hdr, pt, base, addrs):
    """The file's 4 KB header with offset k = (addrs[k] - base) mod 2^33."""
    h = bytearray(hdr)
    for k in range(N_SUB):
        off = (addrs[k] - base) % ADDR_MOD
        if off % 512:
            raise PlaceError("offset %d is not 512-byte aligned" % k)
        h[0x38 + 8 * k:0x40 + 8 * k] = off.to_bytes(8, "little")
    return bytes(h)


def check_header(h, K, M):
    """P1: rtl/embed_gather.vhd G_HCHK, field by field."""
    u = lambda o, n: int.from_bytes(h[o:o + n], "little")
    bad = []
    if u(0, 4) != MAGIC: bad.append("magic")
    if u(0x0C, 4) != K: bad.append("n_embd %d" % u(0x0C, 4))
    for o, n, v in HCHK:
        if u(o, n) != v: bad.append("0x%02X=%d want %d" % (o, u(o, n), v))
    if not (0 < u(0x08, 4) < 262144) or u(0x08, 4) != M: bad.append("M %d" % u(0x08, 4))
    offs = []
    for k in range(N_SUB):
        lo, hi = u(0x38 + 8 * k, 4), u(0x3C + 8 * k, 4)
        if hi >> 1 or lo & 0x1FF: bad.append("offset %d" % k)
        offs.append(((hi & 1) << 32) | lo)
    if bad:
        raise PlaceError("P1 header refused by embed_gather's rules: " + ", ".join(bad))
    return offs


# ------------------------------------------------------------------ the HBM view and the decoder
class HbmView(object):
    """Bytes at HBM addresses, from loader entries (file, pieces). Reads that are not inside
    exactly one piece are refused: a decoder that wandered off the table fails loudly."""

    def __init__(self, entries, root):
        self.ext = []
        for e in entries:
            mm = np.memmap(os.path.join(root, e["file"]), dtype=np.uint8, mode="r")
            for p in HM.file_pieces(e):
                self.ext.append((p["hbm_offset"], p["nbytes"], mm, p["file_offset"]))
        self.ext.sort(key=lambda x: x[0])
        self.starts = [x[0] for x in self.ext]

    def read(self, addr, n):
        import bisect
        i = bisect.bisect_right(self.starts, addr) - 1
        if i < 0:
            raise PlaceError("read at %#x below every extent" % addr)
        a, nb, mm, fo = self.ext[i]
        if not (a <= addr and addr + n <= a + nb):
            raise PlaceError("read %#x+%d is not inside one loaded extent" % (addr, n))
        return np.asarray(mm[fo + addr - a:fo + addr - a + n])


def rtl_row_raw(view, base, tok, offs, nb):
    """embed_gather's G_DIV / G_ADDR / G_R: (nibble chunk (NB,16), scales (NB,))."""
    q, rr = divmod(tok, 48)
    rowb = nb * 32
    wa = (base + offs[rr // 2] + q * rowb) % ADDR_MOD
    sa = (base + offs[24 + rr // 16] + q * rowb) % ADDR_MOD
    wb = view.read(wa, rowb).reshape(nb, 32)
    sb = view.read(sa, rowb).reshape(nb, 32)
    half, kk = rr % 2, rr % 16
    return wb[:, 16 * half:16 * half + 16], sb[:, 2 * kk:2 * kk + 2].copy().view("<u2").reshape(nb)


def rtl_row_bfp(view, base, tok, offs, nb, cb, w_exp, K):
    chunk, sc = rtl_row_raw(view, base, tok, offs, nb)
    lo, hi = (chunk & 15).astype(np.int64), (chunk >> 4).astype(np.int64)
    idx = np.empty((nb, 32), dtype=np.int64); idx[:, 0::2] = lo; idx[:, 1::2] = hi
    vals = (np.array(cb, dtype=np.int64)[idx] * sc.astype(np.int64)[:, None]).reshape(-1)[:K]
    return EG.bfp_pack([int(v) for v in vals], w_exp + 15)


def boundary_rows(T, M):
    """Every row at the first and the last row group of every page: q in {0, T-1}, all 48 rr."""
    return sorted({q * 48 + rr for q in (0, T - 1) for rr in range(48) if q * 48 + rr < M}
                  | {0, M - 1})


def oracle(view, base, pt, toks_bfp, all_rows):
    """P5. Returns (rows checked raw, rows checked bfp)."""
    h = pt.h
    offs = check_header(view.read(base, HDR_BYTES).tobytes(), h.K, h.M)
    nraw = 0
    raw_rows = range(h.M) if all_rows else toks_bfp
    for t in raw_rows:
        chunk, sc = rtl_row_raw(view, base, t, offs, pt.nb)
        q, rr = divmod(t, 48)
        st = pt.w_off[rr // 2] + q * pt.nb * 32
        want_c = np.asarray(pt.mm[st:st + pt.nb * 32]).reshape(pt.nb, 32)[:, 16 * (rr % 2):16 * (rr % 2) + 16]
        if not np.array_equal(chunk, want_c) or not np.array_equal(sc.astype(np.int64), pt.scales_direct(t)):
            raise PlaceError("P5 row %d: relocated nibbles/scales differ from the file's" % t)
        nraw += 1
    for t in toks_bfp:
        got = rtl_row_bfp(view, base, t, offs, pt.nb, h.codebook, h.w_exp, h.K)
        want = pt.row_bfp(t, recipe=EG.RECIPE_WIDE)
        if (list(got[0]), got[1]) != (list(want[0]), want[1]):
            raise PlaceError("P5 row %d: relocated BFP row differs from the file's" % t)
    return nraw, len(toks_bfp)


# ------------------------------------------------------------------ the plan
def plan(mani, pt, ordinals, mv4i_name="token_embd.weight.mv4i"):
    """Pure: the new manifest (a deep copy) and the header bytes. No I/O but the header read."""
    h = mani["hbm"]
    if h.get("emb_gather"):
        raise PlaceError("the source manifest already places the embedding table")
    if not any(d["name"] == TABLE for d in mani.get("dropped_tensors", [])):
        raise PlaceError("%s is not in dropped_tensors: this image does not leave it to the host" % TABLE)
    hd = pt.h
    if (hd.K, hd.rows_if, hd.nports_w, hd.n_scale_sub, hd.block, hd.axi_dw, hd.grp) != \
            (int(h["host_n_embd"]), 48, 24, 3, 32, 256, 1):
        raise PlaceError("the table's geometry is not embed_gather's (K %d, rows_if %d, nports_w %d)"
                         % (hd.K, hd.rows_if, hd.nports_w))
    if hd.M != int(h["host_n_vocab"]):
        raise PlaceError("the table has %d rows, the manifest's vocabulary is %d" % (hd.M, h["host_n_vocab"]))
    n_local, bpt = local_kv(mani, ordinals)
    maxpos = int(h["card_c_maxpos"])
    kv_lo = int(h["kv_base"])
    kv_old_top = int(h["gdn_const_base"]) if h.get("gdn_const_bytes") else int(h["desc_arena_base"])
    used = used_extents(mani, maxpos * bpt)
    free = free_ranges(used, int(h["size"]))
    sub = pt.sub_bytes
    sub_off = list(pt.w_off) + list(pt.s_off)
    addrs = place(free, kv_lo, kv_old_top, [sub] * N_SUB + [HDR_BYTES])
    base, addrs = addrs[-1], addrs[:-1]
    ceiling = min([a for a in addrs + [base] if a >= kv_lo] + [kv_old_top])
    # P2, P3: independent of place()
    new = [(a, a + sub, "sub %d" % k) for k, a in enumerate(addrs)] + [(base, base + HDR_BYTES, "header")]
    for a, b, lab in new:
        if a % A4 or b > int(h["size"]) or a < STACK_LINE < b:
            raise PlaceError("P2 %s at %#x: misaligned, outside HBM or across the stack line" % (lab, a))
    for a, b, lab in new:
        for c, d, lab2 in used + [x for x in new if x[2] != lab]:
            if a < d and c < b:
                raise PlaceError("P3 %s %#x..%#x overlaps %s %#x..%#x" % (lab, a, b, lab2, c, d))
    if ceiling < kv_lo + maxpos * bpt:
        raise PlaceError("P6 the KV ceiling %#x is below the die's KV end %#x" % (ceiling, kv_lo + maxpos * bpt))
    with open(pt.h.path, "rb") as f:
        hdr0 = f.read(HDR_BYTES)
    hdr = rewrite_header(hdr0, pt, base, addrs)
    offs = check_header(hdr, hd.K, hd.M)
    for k in range(N_SUB):              # P4
        if (base + offs[k]) % ADDR_MOD != addrs[k]:
            raise PlaceError("P4 header offset %d does not land on its piece" % k)
    m2 = copy.deepcopy(mani)
    h2 = m2["hbm"]
    tokens = (ceiling - kv_lo) // bpt
    h2.update(kv_bytes_per_token=bpt, kv_layers_used=n_local, kv_ordinal_lo=0,
              kv_bytes_per_token_whole_model=int(h["kv_bytes_per_token"]),
              kv_ceiling=ceiling, max_context_tokens=tokens, card_kv_tokens_available=tokens,
              card_kv_fits=tokens >= maxpos,
              kv_extents=[dict(base=kv_lo, nbytes=ceiling - kv_lo, stack=kv_lo // STACK_LINE,
                               tokens=tokens)])
    h2["emb_gather"] = dict(
        base=base, header_file=HDR_FILE, table_file=mv4i_name, tensor=TABLE,
        sub_bytes=sub, n_sub=N_SUB, M=hd.M, K=hd.K,
        pieces=[dict(index=k, kind="w" if k < 24 else "s", file_offset=sub_off[k], nbytes=sub,
                     hbm_offset=addrs[k]) for k in range(N_SUB)],
        placement="tools/emb_gather_place.py: first fit, non-KV ranges largest first bottom-up, "
                  "then the KV extent top-down; KV sized for this die's %d attention layers" % n_local,
        attn_ordinals=ordinals)
    m2["dropped_tensors"] = [d for d in m2["dropped_tensors"] if d["name"] != TABLE]
    m2["counts"]["dropped"] = len(m2["dropped_tensors"])
    return m2, hdr


def write_side(manifest, out_json):
    """The table alone as a coe_load.py manifest (`load --append` onto a die that already holds
    the weight image the -emb manifest was derived from): the header and the 27 sub-regions,
    file paths absolute, entries exactly as fk33_load_weights.const_entries makes them."""
    import fk33_load_weights as FLW
    m = json.load(open(manifest))
    root = os.path.dirname(os.path.realpath(manifest))
    ents = FLW.emb_gather_entries(m.get("hbm") or {})
    if len(ents) != 2:
        raise PlaceError("%s declares no hbm.emb_gather" % manifest)
    for e in ents:
        e["file"] = os.path.realpath(os.path.join(root, e["file"]))
    json.dump({"format": "llama.vhdl JC side image (embed_gather table: header + 27 sub-regions)",
               "source_manifest": os.path.realpath(manifest), "files": ents}, open(out_json, "w"), indent=1)
    return ents


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["side"]:
        sp = argparse.ArgumentParser(prog="emb_gather_place.py side")
        sp.add_argument("manifest"); sp.add_argument("out_json")
        x = sp.parse_args(argv[1:])
        try:
            ents = write_side(x.manifest, x.out_json)
        except PlaceError as e:
            sys.exit("EMBPLACE_FAIL %s" % e)
        print("EMBSIDE_OK %s %d objects, %d pieces" % (x.out_json, len(ents),
                                                     sum(len(e.get("pieces") or [0]) for e in ents)))
        return
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--mv4i", required=True)
    ap.add_argument("--dtbl", required=True, help="the die's token program (attention ordinals)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--sample", type=int, default=4096)
    ap.add_argument("--seed", type=int, default=20261202)
    ap.add_argument("--all-rows", action="store_true", help="P5 raw check on every row")
    a = ap.parse_args(argv)
    t0 = time.time()
    src = os.path.dirname(os.path.realpath(a.manifest))
    out = os.path.realpath(a.out)
    if out == src:
        sys.exit("EMBPLACE_FAIL --out is the source image directory; the source is never written")
    if os.path.exists(out) and os.listdir(out):
        sys.exit("EMBPLACE_FAIL %s exists and is not empty" % out)
    try:
        mani = json.load(open(a.manifest))
        pt = EG.PackedTensor(a.mv4i)
        ords = attn_ordinals(a.dtbl)
        m2, hdr = plan(mani, pt, ords)
        os.makedirs(out, exist_ok=True)
        names = [e["file"] for e in mani["files"]]
        if mani["hbm"].get("gdn_const_file"):
            names.append(mani["hbm"]["gdn_const_file"])
        for n in names:
            os.symlink(os.path.realpath(os.path.join(src, n)), os.path.join(out, n))
        os.symlink(os.path.realpath(a.mv4i), os.path.join(out, m2["hbm"]["emb_gather"]["table_file"]))
        with open(os.path.join(out, HDR_FILE), "wb") as f:
            f.write(hdr)
        g = m2["hbm"]["emb_gather"]
        g["header_blake2b_128"] = blake(os.path.join(out, HDR_FILE))
        g["table_blake2b_128"] = blake(a.mv4i)
        m2["derived_from"] = dict(manifest=os.path.realpath(a.manifest), blake2b_128=blake(a.manifest),
                                  dtbl=os.path.realpath(a.dtbl), tool="tools/emb_gather_place.py",
                                  generated=time.strftime("%Y-%m-%dT%H:%M:%S"))
        # P5, over the loader's own entries
        import fk33_load_weights as FLW
        view = HbmView([e for e in FLW.const_entries(m2) if e["kind"].startswith("emb")], out)
        rng = random.Random(a.seed)
        toks = sorted(set(boundary_rows(pt.tiles, pt.h.M)) | set(rng.sample(range(pt.h.M), a.sample)))
        nraw, nbfp = oracle(view, g["base"], pt, toks, a.all_rows)
        g["checks"] = dict(P5_raw_rows=nraw, P5_bfp_rows=nbfp, P5_seed=a.seed,
                           P5_boundary_rows=len(boundary_rows(pt.tiles, pt.h.M)), all_rows=a.all_rows)
        with open(os.path.join(out, "manifest.json"), "w") as f:
            json.dump(m2, f, indent=1)
    except (PlaceError, EG.DescError, KeyError) as e:
        sys.exit("EMBPLACE_FAIL %s" % e)
    h2 = m2["hbm"]
    for p in g["pieces"]:
        print("piece %2d %s file +%#x -> HBM %#011x seg %d" % (p["index"], p["kind"], p["file_offset"],
                                                               p["hbm_offset"], p["hbm_offset"] >> 28))
    print("header %s at %#011x (emb_base)" % (HDR_FILE, g["base"]))
    print("kv %d layers (ordinals %s), %d B/token, V at kv_base + %d, ceiling %#x, max_context_tokens %d"
          % (h2["kv_layers_used"], ords, h2["kv_bytes_per_token"],
             int(h2["card_c_maxpos"]) * h2["kv_bytes_per_token"] // 2, h2["kv_ceiling"], h2["max_context_tokens"]))
    print("P5 raw rows %d, bfp rows %d (boundary %d, sample %d, seed %d)"
          % (nraw, nbfp, g["checks"]["P5_boundary_rows"], a.sample, a.seed))
    print("EMBPLACE_OK %s %.1f s" % (os.path.join(out, "manifest.json"), time.time() - t0))


if __name__ == "__main__":
    main()
