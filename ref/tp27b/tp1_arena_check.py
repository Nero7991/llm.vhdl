#!/usr/bin/env python3
"""ref/tp27b/tp1_arena_check.py -- the ADDRESSING oracle of a TP die image (2026-12-05).

The question: when the TP card runs this die's program, does A job n fetch, from the HBM the
loader filled, exactly the bytes of the half tensor and row window that the program's step n
names?  It composes with the two value oracles: ref/tp27b/tp1_pack_check.py (each half file
equals the PP tensor's slice through ref/matvec_int4.c) and ref/tp27b/tp1_interp.py (the
program over those half files equals the reference TP stream).  Together: what the card
fetches computes the reference's numbers.

WHAT IT READS, AND WHAT IT DOES NOT SHARE WITH THE PRODUCER:
  * the HBM as the loader writes it: every manifest piece (file, file_offset, nbytes) at its
    hbm_offset -- this file's own piece walk, not hbm_map.file_pieces;
  * the arena image (gen_layer_program --arena-image) decoded by this file's own reading of
    the descriptor layout (word 3 for the sub-region counts, the bases from word 8, the
    extension words after them);
  * the half .mv4i files' own header offset tables (0x38), parsed here with struct;
  * the D table file, which must equal gen_layer_program's encoding of build_plan(TP2,
    tp_emu) for the die's range: the step list the bytes are compared against.
  It does NOT call gen_mv4i_desc.build_descriptor, piece_extents or sub_base (the producer).

For every A step n: the descriptor in slot n stamps job index n; its n_rows, K, src, dst,
dst_off, ordinal equal the step's; w_exp, out_shift and the codebook equal the half file's;
w_beats / s_beats equal ceil(rows/48) * K/32 and its ceil over GRP; and for every weight and
scale sub-region the bytes at the descriptor's base, read out of the HBM, equal the half
file's bytes at that sub-region's offset advanced by the window's first tile (the logical
row window mapped through the file's segments).

    python3 ref/tp27b/tp1_arena_check.py --dir TP_DIR --dtbl D --arena A --blocks LO:HI
            [--mutate NAME]
    python3 ref/tp27b/tp1_arena_check.py --dir TP3_DIR --dtbl D --arena A --tp-die d

TP PHASE 3 (--tp-die d, 2026-12-05): the step list is build_plan(TP2, tp_die=d) over all 64
blocks with the die's lm_head windows, and each job's bytes are compared with the SOURCE the
die image was made from, not with the die image's own file: a half tensor with the TP phase 1
image's file (tp_halves.json tp1_dir; the half file must be that file's inode, a hard link), the
lm_head with the PP output.weight (tp_halves.json source_file, hash-checked) at the GLOBAL row
window, so the row slice and its segment table are checked against bytes they did not produce.
Prints TP1_ARENA_PASS / TP1_ARENA_FAIL, or TP1_ARENA_MUTANT name KILLED|SURVIVED.
"""
import argparse, bisect, json, os, struct, sys
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "tools"))
import gen_layer_program as G        # noqa: E402  the program (step list) only

MUTANTS = ("swap_slots", "base_plus_beat", "qkv_k_window", "other_half", "job_index")
ROWS_IF, PORT_B, BLOCK = 48, 32, 32
HDR_WORDS = 8                         # descriptor word 8 is the first sub-region base
EXT_WORDS = 4
MAGIC = 0x4D563449


class HBM(object):
    """The HBM as the loader fills it: sorted (hbm_offset, nbytes, path, file_offset)."""
    def __init__(self, mani, root):
        ps = []
        for f in mani["files"]:
            path = os.path.join(root, f["file"])
            if f.get("pieces"):
                for p in f["pieces"]:
                    ps.append((int(p["hbm_offset"]), int(p["nbytes"]), path, int(p["file_offset"])))
            else:
                ps.append((int(f["hbm_offset"]), int(f["nbytes"]), path, 0))
        ps.sort()
        for (a0, n0, _, _), (a1, _, _, _) in zip(ps, ps[1:]):
            if a0 + n0 > a1:
                raise SystemExit("tp1_arena_check: pieces overlap at 0x%X" % a1)
        self.ps = ps
        self.keys = [p[0] for p in ps]
        self.fh = {}

    def read(self, addr, n):
        i = bisect.bisect_right(self.keys, addr) - 1
        if i < 0:
            return None
        a0, n0, path, fo = self.ps[i]
        if addr + n > a0 + n0:
            return None                       # not inside one piece: nothing the loader wrote
        f = self.fh.get(path) or open(path, "rb")
        self.fh[path] = f
        f.seek(fo + addr - a0)
        return f.read(n)


def mv4i_header(path):
    with open(path, "rb") as f:
        img = f.read(4096)
    magic, ver, flags, M, K = struct.unpack_from("<IHHII", img, 0)
    w_exp, out_shift = struct.unpack_from("<ii", img, 0x10)
    rows_if, npw, blk, axi_dw = struct.unpack_from("<HHHH", img, 0x18)
    cb = img[0x20:0x30]
    _, nss = struct.unpack_from("<II", img, 0x30)
    w_sub = [struct.unpack_from("<Q", img, 0x38 + 8 * p)[0] for p in range(npw)]
    s_sub = [struct.unpack_from("<Q", img, 0x38 + 8 * (npw + q))[0] for q in range(nss)]
    return dict(M=M, K=K, w_exp=w_exp, out_shift=out_shift, rows_if=rows_if, npw=npw,
                nss=nss, axi_dw=axi_dw or 256, cb=cb, w_sub=w_sub, s_sub=s_sub)


def s32(v):
    v &= 0xFFFFFFFF
    return v - (1 << 32) if v & 0x80000000 else v


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True)
    ap.add_argument("--dtbl", required=True)
    ap.add_argument("--arena", required=True)
    ap.add_argument("--blocks", default=None)
    ap.add_argument("--tp-die", type=int, default=None, choices=(0, 1))
    ap.add_argument("--self-compare", action="store_true",
                    help="--tp-die ATTRIBUTION CONTROL: compare with the die image's own files "
                         "(phase 1's rule) instead of the sources")
    ap.add_argument("--mutate", default=None, choices=MUTANTS)
    a = ap.parse_args(argv)
    if a.tp_die is None and not a.blocks:
        ap.error("--blocks is required without --tp-die")
    lo, hi = (int(v) for v in (a.blocks or "0:63").split(":"))
    mani = json.load(open(os.path.join(a.dir, "manifest.json")))
    src = {}
    if a.tp_die is not None:
        if (lo, hi) != (0, 63) or (mani.get("hbm") or {}).get("tp_die") != a.tp_die:
            raise SystemExit("tp1_arena_check: --tp-die %d needs a phase 3 die image with "
                             "hbm.tp_die = %d and blocks 0:63" % (a.tp_die, a.tp_die))
        # the base image (an -emb image holds symlinks to its files)
        tdir = os.path.dirname(os.path.realpath(os.path.join(
            a.dir, next(f["file"] for f in mani["files"] if f.get("kind") == "mv4i"))))
        for r in json.load(open(os.path.join(tdir, "tp_halves.json")))["files"]:
            if r.get("tp_half") is not None:
                sp = os.path.join(r["tp1_dir"], r["file"])
                if not os.path.samefile(sp, os.path.join(a.dir, r["file"])):
                    raise SystemExit("tp1_arena_check: %s is not a hard link of %s" % (r["file"], sp))
                src[r["name"]] = (sp, None)              # the phase 1 file, its own segments
            else:
                import hashlib
                hsh = hashlib.blake2b(digest_size=16)
                with open(r["source_file"], "rb") as f:
                    for c in iter(lambda: f.read(1 << 24), b""):
                        hsh.update(c)
                if hsh.hexdigest() != r["source_blake2b_128"]:
                    raise SystemExit("tp1_arena_check: %s does not hash to its record"
                                     % r["source_file"])
                src[r["name"]] = (r["source_file"], "global")
    ents = {f["tensor"]: f for f in mani["files"] if f.get("kind") == "mv4i"}
    hbm = HBM(mani, a.dir)
    stride = int(mani["hbm"]["desc_arena_stride"])

    s = G.QWEN38_27B_TP2
    lm = hi == s.blocks - 1
    if a.tp_die is not None:
        steps = G.build_plan(s, lm_windows=G.lmhead_windows(s), tp_die=a.tp_die)
    else:
        steps = G.build_plan(s, lm_windows=G.lmhead_windows(s), blocks=(lo, hi), lmhead=lm,
                             tp_emu=True)
    words = [int(x, 16) for x in open(a.dtbl).read().split()]
    if len(words) != 8 * len(steps):
        raise SystemExit("tp1_arena_check: %s has %d words, the program %d steps"
                         % (a.dtbl, len(words), len(steps)))
    # the D table is the step list's encoding: opcode, flags, src, dst, dst_off, n_rows, n_cols
    for st in steps:
        w0, w1 = words[8 * st.idx], words[8 * st.idx + 1]
        got = (w0 & 0xFF, (w0 >> 8) & 0xFF, (w0 >> 16) & 0xFF, (w0 >> 24) & 0xFF, w0 >> 32,
               w1 & 0xFFFFFFFF, w1 >> 32)
        want = (st.opcode, st.flags, st.src, st.dst, st.dst_off, st.n_rows, st.n_cols)
        if got != want:
            raise SystemExit("tp1_arena_check: D table step %d is %r, the program's %r"
                             % (st.idx, got, want))
    ajobs = [st for st in steps if st.opcode == G.OP_A_JOB]
    arena = bytearray(open(a.arena, "rb").read())
    if len(arena) != len(ajobs) * stride:
        raise SystemExit("tp1_arena_check: arena %d B, want %d jobs x %d"
                         % (len(arena), len(ajobs), stride))

    # ---- mutants: applied to what the card would see (arena bytes) or to the expectation
    if a.mutate == "swap_slots":                     # two jobs' descriptors exchanged
        i, j = 1, 2
        arena[i * stride:(i + 1) * stride], arena[j * stride:(j + 1) * stride] = \
            arena[j * stride:(j + 1) * stride], arena[i * stride:(i + 1) * stride]
    elif a.mutate == "base_plus_beat":               # job 5's weight port 7 one beat late
        o = 5 * stride + 8 * (HDR_WORDS + 7)
        struct.pack_into("<Q", arena, o, struct.unpack_from("<Q", arena, o)[0] + PORT_B)
    elif a.mutate == "job_index":                    # job 9's stamp says 10
        w3 = struct.unpack_from("<Q", arena, 9 * stride + 24)[0]
        npw, nps = (w3 >> 16) & 0xFFFF, (w3 >> 32) & 0xFFFF
        o = 9 * stride + 8 * (HDR_WORDS + npw + nps + 3)
        struct.pack_into("<Q", arena, o, 10)

    nbad, why_all, nbytes, nsub = 0, [], 0, 0
    for n, st in enumerate(ajobs):
        tensor = st.tensor
        row_start = st.row_start
        if a.mutate == "other_half" and n == 3:
            tensor = tensor.replace(".h0.", ".h1.") if ".h0." in tensor else tensor.replace(".h1.", ".h0.")
        if a.mutate == "qkv_k_window" and "attn_qkv" in tensor and st.row_start == s.key_dim:
            row_start = 0                            # the k job expected at q's rows
        d = [struct.unpack_from("<Q", arena, n * stride + 8 * k)[0] for k in range(stride // 8)]
        why = []
        npw, nps = (d[3] >> 16) & 0xFFFF, (d[3] >> 32) & 0xFFFF
        ext0 = HDR_WORDS + npw + nps
        if ext0 + EXT_WORDS > len(d):
            nbad += 1; why_all.append("slot %d: %d+%d sub-regions overflow the slot" % (n, npw, nps)); continue
        if (d[ext0] & 0xFFFFFFFF) != MAGIC or (d[ext0] >> 32) & 0xFFFF != 2:
            why.append("magic/version")
        if d[ext0 + 3] & 0xFFFFFFFF != n:
            why.append("job index %d" % (d[ext0 + 3] & 0xFFFFFFFF))
        d0 = d[0]
        got = ((d0 >> 16) & 0xFF, (d0 >> 24) & 0xFF, d0 >> 32, d[1] & 0xFFFFFFFF, d[1] >> 32,
               (d[3] >> 8) & 0xFF)
        want = (st.src, st.dst, st.dst_off, st.n_rows, st.n_cols, st.ordinal & 0xFF)
        if got != want:
            why.append("fields %r != step %r" % (got, want))
        e = ents.get(tensor)
        if e is None:
            nbad += 1; why_all.append("job %d: %s not in the manifest" % (n, tensor)); continue
        path = os.path.join(a.dir, e["file"])
        segs = e.get("segments")
        if a.tp_die is not None and not a.self_compare:
            path, how = src[tensor]
            if how == "global":
                segs = None                           # the PP file: the window's global rows
        h = mv4i_header(path)
        if (s32(d[2]), s32(d[2] >> 32)) != (h["w_exp"], h["out_shift"]):
            why.append("w_exp/out_shift")
        cb = (d[5] | (d[6] << 64)).to_bytes(16, "little")
        if cb != h["cb"]:
            why.append("codebook")
        if (npw, nps) != (h["npw"], h["nss"]):
            why.append("sub-region counts %d/%d, file %d/%d" % (npw, nps, h["npw"], h["nss"]))
        # the logical window -> the file's rows (the manifest's segment table)
        prow = row_start
        if segs:
            hit = [q for q in segs if int(q["logical_row"]) == row_start and int(q["n_rows"]) == st.n_rows]
            prow = int(hit[0]["row_start"]) if len(hit) == 1 else -1
            if prow < 0:
                why.append("window (%d, %d) is no segment" % (row_start, st.n_rows))
        nb = h["K"] // BLOCK
        tiles = -(-st.n_rows // ROWS_IF)
        grp = h["nss"] * h["axi_dw"] // (ROWS_IF * 16)
        wb, sb = tiles * nb, -(-tiles * nb // grp)
        if (d[ext0 + 1] & 0xFFFFFFFF, d[ext0 + 1] >> 32) != (wb, sb):
            why.append("beats %r != %r" % ((d[ext0 + 1] & 0xFFFFFFFF, d[ext0 + 1] >> 32), (wb, sb)))
        if prow >= 0 and not why:
            sk = prow // ROWS_IF
            w_skip, s_skip = sk * nb * PORT_B, (sk * nb // grp) * PORT_B
            with open(path, "rb") as f:
                for kind, offs, bases, skip, nbeat in (
                        ("w", h["w_sub"], d[HDR_WORDS:HDR_WORDS + npw], w_skip, wb),
                        ("s", h["s_sub"], d[HDR_WORDS + npw:ext0], s_skip, sb)):
                    for p, (fo, base) in enumerate(zip(offs, bases)):
                        f.seek(fo + skip)
                        want_b = f.read(nbeat * PORT_B)
                        got_b = hbm.read(base, nbeat * PORT_B)
                        nbytes += len(want_b); nsub += 1
                        if got_b != want_b:
                            why.append("%s sub-region %d at 0x%X: %s" % (
                                kind, p, base, "not loaded" if got_b is None else "bytes differ"))
                            break
        if why:
            nbad += 1
            why_all.append("job %d step %d %s rows %d+%d: %s" % (n, st.idx, tensor, row_start,
                                                                  st.n_rows, "; ".join(why[:3])))
    for w in why_all[:8]:
        print("TP1_ARENA BAD " + w)
    if a.mutate:
        print("TP1_ARENA_MUTANT %s %s (%d of %d jobs wrong)"
              % (a.mutate, "KILLED" if nbad else "SURVIVED", nbad, len(ajobs)))
        return 0
    print("TP1_ARENA_%s blocks %d:%d, %d A jobs, %d steps, %d wrong; %d sub-regions, %d B "
          "compared" % ("PASS" if nbad == 0 and nbytes else "FAIL", lo, hi, len(ajobs),
                        len(steps), nbad, nsub, nbytes))
    return 0 if nbad == 0 and nbytes else 1


if __name__ == "__main__":
    sys.exit(main())
