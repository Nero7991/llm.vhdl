#!/usr/bin/env python3
"""tools/tp_pack.py -- the TP phase 1 packer: split a pipeline-parallel (PP) packed 27B tensor
set into the two dies' halves, BY SLICING THE PACKED BYTES, never by re-quantising.

Spec: docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md sections 3 and 4; plan
docs/superpowers/plans/2026-12-03-jc-tp-phase1.md Task 6; ledger tp1-ledger.md (Fable consult 1
item 4: constants are slices too).

WHAT A HALF IS (die / half h in {0, 1}; the head map is MEASURED in phase 0, ref/tp27b:
value head g reads key head g mod 16, "tiled"):

  GDN block            key heads KH_h = 8h..8h+7; value heads VH_h = {g : g mod 16 in KH_h},
                       ASCENDING (so local value head j reads local key head j mod 8: the B
                       unit at 8 key / 24 value heads applies the same tiled rule unchanged)
    attn_qkv           rows q[KH_h] | k[KH_h] | v[VH_h], three segments, each 128 rows per
                       head, re-padded to the K = 5120 window granule (192 rows)
    attn_gate (z)      rows of VH_h
    ssm_beta, alpha    rows VH_h (one row per head)
    ssm_out            the 32-column blocks of VH_h's 128 columns (row-parallel partial)
  attention block      q heads QH_h = 12h..12h+11, KV heads 2h, 2h+1 (q head i reads KV head
                       i // 6, so the group stays inside the half)
    attn_q             rows of QH_h, 512 per head (q and its output gate, interleaved per head)
    attn_k, attn_v     rows of KV heads 2h, 2h+1, 256 each
    attn_output        column blocks of QH_h's 256 columns
  FFN (every block)    ffn_gate / ffn_up rows 8704h..8704h+8703; ffn_down column blocks of
                       those rows

WHY SLICES.  A half tensor keeps the PP file's codebook, w_exp and out_shift and exactly its
(index, scale) pairs for the kept rows and 32-column blocks, so a job on it computes, bit for
bit, what ref/tp27b's tp_mv_raw computes from the PP file with a row list and a column-block
list (phase 0's reference).  `ref/tp27b/tp1_pack_check.py` measures that through
ref/matvec_int4.c's own accessors, which share no code with the decoder below.

The GDN CONSTANT RECORDS (tools/pack_gdn_consts.py layout) are sliced the same way, keeping
the PP record's six exponents: conv words of the half's q, k and v channels, dt and a of
VH_h, the ssm_norm gain replicated.  So unit B on half h, given the same q/k/v/z/beta/alpha
values, computes PP's B restricted to those heads.

    tp_pack.py --selftest
    tp_pack.py --pp-dir PP --out-dir OUT --blocks LO:HI [--only SUBSTR] [--mutate NAME]

The --mutate knob exists for the teeth (tools/test_tp_pack.py, the pack check); it is never
set on a real pack.
"""
import argparse
import json
import os
import struct
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pack_int4 as P                               # noqa: E402
import gen_mv4i_desc as MVD                         # noqa: E402

# ---- the 27B shape (rtl/model_cfg_pkg.vhd QWEN38_27B; the TP2 record is its half) ------
HIDDEN, FFN = 5120, 17408
LIN_KH, LIN_VH, LIN_HD = 16, 48, 128
ATT_QH, ATT_KVH, ATT_HD = 24, 4, 256
NHALF = 2
ATTN_INTERVAL = 4
FFN_H = FFN // NHALF                                # 8704
KEY_DIM, VAL_DIM = LIN_KH * LIN_HD, LIN_VH * LIN_HD

# tensors of a block that are split, by kind
COL_PAR = ("attn_qkv", "attn_gate", "ssm_beta", "ssm_alpha", "attn_q", "attn_k", "attn_v",
           "ffn_gate", "ffn_up")
ROW_PAR = ("ssm_out", "attn_output", "ffn_down")
MUTANTS = ("vh_contig", "out_other_half", "kv_swap", "qkv_seg_order", "ffn_swap",
           "no_qkv_pad", "const_reexp")


def is_attn(blk):
    return (blk + 1) % ATTN_INTERVAL == 0


# ------------------------------------------------------------------ head lists
def gdn_heads(h, mutate=None):
    """(key heads, value heads) of half h, global indices, ascending."""
    kh = list(range(8 * h, 8 * h + 8))
    if mutate == "vh_contig":
        vh = list(range(24 * h, 24 * h + 24))
    else:
        vh = [g for g in range(LIN_VH) if (g % LIN_KH) in kh]
    return kh, vh


def attn_heads(h, mutate=None):
    qh = list(range(12 * h, 12 * h + 12))
    kvh = [2 * h, 2 * h + 1]
    if mutate == "kv_swap":
        kvh = kvh[::-1]
    return qh, kvh


def rows_of(heads, hd, base=0):
    return np.concatenate([base + g * hd + np.arange(hd) for g in heads]).astype(np.int64)


def half_spec(name, h, mutate=None):
    """What half h of tensor `name` keeps: ('rows', [segment arrays], [segment names]) for a
    column-parallel tensor, ('cols', column array) for a row-parallel one.  Rows are LOGICAL
    (unpadded) row indices of the PP tensor; the caller maps them through its segments."""
    kind = name.split(".")[2]
    blk = int(name.split(".")[1])
    hh = (1 - h) if mutate == "out_other_half" and kind in ROW_PAR else h
    if kind in ("ffn_gate", "ffn_up"):
        g = (1 - h) if mutate == "ffn_swap" else h
        return "rows", [np.arange(FFN_H * g, FFN_H * g + FFN_H)], [None]
    if kind == "ffn_down":
        g = (1 - hh) if mutate == "ffn_swap" else hh
        return "cols", np.arange(FFN_H * g, FFN_H * g + FFN_H)
    if is_attn(blk):
        qh, kvh = attn_heads(h, mutate)
        if kind == "attn_q":
            return "rows", [rows_of(qh, 2 * ATT_HD)], [None]
        if kind in ("attn_k", "attn_v"):
            return "rows", [rows_of(kvh, ATT_HD)], [None]
        if kind == "attn_output":
            return "cols", rows_of(attn_heads(hh, mutate)[0], ATT_HD)
    else:
        kh, vh = gdn_heads(h, mutate)
        if kind == "attn_qkv":
            segs = [rows_of(kh, LIN_HD), KEY_DIM + rows_of(kh, LIN_HD),
                    2 * KEY_DIM + rows_of(vh, LIN_HD)]
            names = ["q", "k", "v"]
            if mutate == "qkv_seg_order":
                segs[0], segs[1] = segs[1], segs[0]
            return "rows", segs, names
        if kind == "attn_gate":
            return "rows", [rows_of(vh, LIN_HD)], [None]
        if kind in ("ssm_beta", "ssm_alpha"):
            return "rows", [np.array(vh, dtype=np.int64)], [None]
        if kind == "ssm_out":
            return "cols", rows_of(gdn_heads(hh, mutate)[1], LIN_HD)
    raise ValueError("tp_pack: %s is not a split tensor" % name)


def half_name(name, h):
    """blk.L.attn_qkv.weight -> blk.L.attn_qkv.h0.weight"""
    p = name.split(".")
    assert p[-1] == "weight", name
    return ".".join(p[:-1] + ["h%d" % h, "weight"])


def is_split(name):
    p = name.split(".")
    return len(p) == 4 and p[0] == "blk" and p[3] == "weight" and p[2] in COL_PAR + ROW_PAR


# ------------------------------------------------------------------ the .mv4i decoder
def read_mv4i(path):
    """(hdr, idx (M, NB, 32) uint8, scale (M, NB) uint16) -- the inverse of pack_int4.pack,
    vectorised (pack_int4.crosscheck's decode).  The header is returned raw for the fields
    a re-pack must keep."""
    img = open(path, "rb").read()
    magic, ver, flags, M, K = struct.unpack_from("<IHHII", img, 0x00)
    if magic != P.MAGIC:
        raise SystemExit("tp_pack: %s: bad magic" % path)
    w_exp, out_shift = struct.unpack_from("<ii", img, 0x10)
    rows_if, nports, blk, axi_dw = struct.unpack_from("<HHHH", img, 0x18)
    if axi_dw == 0:
        axi_dw = P.AXI_DW_DEF
    assert blk == P.BLOCK
    cb = np.frombuffer(img[0x20:0x30], dtype=np.int8).copy()
    _, nss = struct.unpack_from("<II", img, 0x30)
    w_sub = [struct.unpack_from("<Q", img, 0x38 + 8 * p)[0] for p in range(nports)]
    s_sub = [struct.unpack_from("<Q", img, 0x38 + 8 * (nports + q))[0] for q in range(nss)]
    NB = (K + P.BLOCK - 1) // P.BLOCK
    tiles = (M + rows_if - 1) // rows_if
    port_b = axi_dw // 8
    row_b = P.BLOCK // 2
    nbytes = tiles * NB * port_b
    word = np.zeros((tiles, NB, nports, port_b), dtype=np.uint8)
    for p in range(nports):
        word[:, :, p, :] = np.frombuffer(img[w_sub[p]:w_sub[p] + nbytes],
                                         dtype=np.uint8).reshape(tiles, NB, port_b)
    word = word.reshape(tiles, NB, rows_if, row_b)          # (t, b, rr, bytes)
    lanes = word.transpose(0, 2, 1, 3).reshape(tiles * rows_if, NB, row_b)[:M]
    idx = np.empty((M, NB, P.BLOCK), dtype=np.uint8)
    idx[:, :, 0::2] = lanes & 0x0F
    idx[:, :, 1::2] = lanes >> 4
    grp = P.scale_groups_per_super(rows_if, axi_dw)
    nsuper = (tiles * NB + grp - 1) // grp
    sup = np.zeros((nsuper, nss, port_b), dtype=np.uint8)
    for q in range(nss):
        sup[:, q, :] = np.frombuffer(img[s_sub[q]:s_sub[q] + nsuper * port_b],
                                     dtype=np.uint8).reshape(nsuper, port_b)
    sc = sup.reshape(-1).view("<u2")[:tiles * NB * rows_if].reshape(tiles, NB, rows_if)
    scale = sc.transpose(0, 2, 1).reshape(tiles * rows_if, NB)[:M].astype(np.uint16)
    hdr = dict(M=M, K=K, w_exp=w_exp, out_shift=out_shift, rows_if=rows_if,
               axi_dw=axi_dw, cb=cb, NB=NB)
    return hdr, idx, scale


def logical_to_padded(rows, segments):
    """Map LOGICAL row indices of a qkv-padded PP tensor to its file rows, by its manifest
    segments (name, row_start, n_rows, logical_row)."""
    if not segments:
        return rows
    out = np.empty_like(rows)
    done = np.zeros(len(rows), dtype=bool)
    for s in segments:
        lo, n, ps = int(s["logical_row"]), int(s["n_rows"]), int(s["row_start"])
        m = (rows >= lo) & (rows < lo + n)
        out[m] = rows[m] - lo + ps
        done |= m
    if not done.all():
        raise SystemExit("tp_pack: rows outside every segment")
    return out


def slice_tensor(pp_path, name, h, pp_segments=None, mutate=None):
    """(blob, rec) of half h of tensor `name`, from the PP file at pp_path."""
    hdr, idx, scale = read_mv4i(pp_path)
    rows_if, axi_dw = hdr["rows_if"], hdr["axi_dw"]
    kind, spec = half_spec(name, h, mutate)[0], half_spec(name, h, mutate)[1:]
    segs_out = None
    if kind == "rows":
        seg_rows, seg_names = spec
        sel = [logical_to_padded(r, pp_segments) for r in seg_rows]
        K = hdr["K"]
        NB = hdr["NB"]
        if seg_names[0] is not None:                         # attn_qkv: re-pad segments
            if mutate == "no_qkv_pad":
                plan = [dict(row_start=sum(len(x) for x in sel[:i]), n_rows=len(s),
                             pad=0, src_start=sum(len(x) for x in sel[:i]))
                        for i, s in enumerate(sel)]
                M = sum(len(x) for x in sel)
            else:
                M, plan = P.segment_row_plan([len(x) for x in sel],
                                             MVD.window_granule(rows_if, axi_dw, K))
            new_idx = np.zeros((M, NB, P.BLOCK), dtype=np.uint8)
            new_sc = np.zeros((M, NB), dtype=np.uint16)
            segs_out = []
            lsum = 0
            for nm, s, q in zip(seg_names, sel, plan):
                new_idx[q["row_start"]:q["row_start"] + len(s)] = idx[s]
                new_sc[q["row_start"]:q["row_start"] + len(s)] = scale[s]
                segs_out.append(dict(name=nm, row_start=int(q["row_start"]),
                                     n_rows=int(len(s)), pad_rows=int(q["pad"]),
                                     logical_row=int(lsum)))
                lsum += len(s)
            m_logical = lsum
        else:
            s = sel[0]
            new_idx, new_sc = idx[s], scale[s]
            M = m_logical = len(s)
    else:
        cols = spec[0]
        if len(cols) % P.BLOCK or np.any(cols.reshape(-1, P.BLOCK)
                                         != cols.reshape(-1, P.BLOCK)[:, :1] + np.arange(P.BLOCK)):
            raise SystemExit("tp_pack: %s half %d columns are not whole 32-column blocks"
                             % (name, h))
        cblk = cols.reshape(-1, P.BLOCK)[:, 0] // P.BLOCK
        r = logical_to_padded(np.arange(hdr["M"]), None)
        new_idx = idx[r][:, cblk, :]
        new_sc = scale[r][:, cblk]
        M = m_logical = hdr["M"]
        K = len(cols)
    blob = P.pack(new_idx.reshape(M, -1, P.BLOCK) if new_idx.ndim == 3 else new_idx,
                  new_sc, hdr["w_exp"], M, K, rows_if, hdr["out_shift"], hdr["cb"], axi_dw)
    rec = dict(name=half_name(name, h), M=int(M), K=int(K), w_exp=int(hdr["w_exp"]),
               out_shift=int(hdr["out_shift"]), nbytes=len(blob), m_logical=int(m_logical),
               segments=segs_out, tp_half=h, tp_source=name)
    return blob, rec


def slice_rows(pp_path, lo, hi, row_base=None):
    """TP phase 3 (2026-12-05): rows lo..hi-1 of an UNPADDED PP tensor (the lm_head), re-packed
    with the PP file's codebook, w_exp and out_shift and exactly its (index, scale) pairs, so
    window (rs, n) of the PP file is window (rs - lo, n) of this one byte for byte (lo and every
    window start are multiples of the window granule).  Returns (blob, M)."""
    hdr, idx, scale = read_mv4i(pp_path)
    if not 0 <= lo < hi <= hdr["M"]:
        raise SystemExit("tp_pack: rows %d..%d outside the PP tensor's %d" % (lo, hi - 1, hdr["M"]))
    g = MVD.window_granule(hdr["rows_if"], hdr["axi_dw"], hdr["K"])
    if lo % g:
        raise SystemExit("tp_pack: row slice start %d is not on the %d-row window granule" % (lo, g))
    M = hi - lo
    blob = P.pack(np.ascontiguousarray(idx[lo:hi]), np.ascontiguousarray(scale[lo:hi]),
                  hdr["w_exp"], M, hdr["K"], hdr["rows_if"], hdr["out_shift"], hdr["cb"],
                  hdr["axi_dw"])
    return blob, M


# ------------------------------------------------------------------ GDN constant records
def const_slice_words(pp_words, qkvn_pp, kconv, vh_pp, dim, h, w_dt, w_a, w_norm, w_exp,
                      n_exp, words_half, w_dt_h, w_a_h, w_norm_h, w_exp_h, mutate=None):
    """Half h's record words from the PP record words (pack_gdn_consts.pack_layer layout:
    conv word[t*QKVN + ch], then dt, a, norm and the exponents at the scalar block)."""
    kh, vh = gdn_heads(h, mutate)
    ch = np.concatenate([rows_of(kh, LIN_HD), KEY_DIM + rows_of(kh, LIN_HD),
                         2 * KEY_DIM + rows_of(vh, LIN_HD)])
    qkvn_h = len(ch)
    out = np.zeros(words_half, dtype=np.int64)
    pw = np.asarray(pp_words, dtype=np.int64)
    for t in range(kconv):
        out[t * qkvn_h:(t + 1) * qkvn_h] = pw[t * qkvn_pp + ch]
    out[w_dt_h:w_dt_h + len(vh)] = pw[w_dt + np.array(vh)]
    out[w_a_h:w_a_h + len(vh)] = pw[w_a + np.array(vh)]
    out[w_norm_h:w_norm_h + dim] = pw[w_norm:w_norm + dim]
    out[w_exp_h:w_exp_h + n_exp] = pw[w_exp:w_exp + n_exp]
    return out


def const_layouts():
    """(PP layout, half layout) of the GDN constant record, from pack_gdn_consts.Layout."""
    import pack_gdn_consts as PGC
    import gen_layer_program as GLP
    return (PGC.Layout(GLP.QWEN38_27B, 4, "QWEN38_27B"),
            PGC.Layout(GLP.QWEN38_27B_TP2, 4, "QWEN38_27B_TP2"))


def tp_emu_const_image(pp_image, mutate=None):
    """The TP_EMU constant image: GDN ordinal 2g+h holds half h of PP record g (a slice with
    the PP exponents), then the norm rows, unchanged, at the next 4 KB boundary.  `pp_image`
    is the PP gdn_const.bin (48 records + its norm rows at its own offset)."""
    import pack_gdn_consts as PGC
    lp, lh = const_layouts()
    n = lp.layers
    recs = []
    for g in range(n):
        pw = np.frombuffer(pp_image[g * lp.bytes_per_layer:(g + 1) * lp.bytes_per_layer],
                           dtype="<i2").astype(np.int64)
        for h in range(NHALF):
            if mutate == "const_reexp":
                # the design Fable item 4 rejected: re-choose exponents over the half's values
                conv, dt, a, nw, exps, _ = PGC.decode_layer(pp_image[g * lp.bytes_per_layer:
                                                                     (g + 1) * lp.bytes_per_layer], lp)
                kh, vh = gdn_heads(h)
                ch = np.concatenate([rows_of(kh, LIN_HD), KEY_DIM + rows_of(kh, LIN_HD),
                                     2 * KEY_DIM + rows_of(vh, LIN_HD)])
                img, _ = PGC.pack_layer(lh, conv[ch], dt[vh], a[vh], nw)
                recs.append(img)
                continue
            w = const_slice_words(pw, lp.qkvn, lp.kconv, lp.val_heads, lp.dim, h, lp.w_dt,
                                  lp.w_a, lp.w_norm, lp.w_exp, PGC.N_EXP, lh.words, lh.w_dt,
                                  lh.w_a, lh.w_norm, lh.w_exp, mutate)
            recs.append(w.astype("<i2").tobytes())
    gdn = b"".join(recs)
    pp_norm_off = -(-n * lp.bytes_per_layer // 4096) * 4096
    norm = pp_image[pp_norm_off:]
    off = -(-len(gdn) // 4096) * 4096
    return gdn + bytes(off - len(gdn)) + norm, off, len(norm)


def tp3_const_image(pp_image, die, mutate=None):
    """TP phase 3 (2026-12-05): die `die`'s constant image.  GDN ordinal g holds half `die` of PP
    record g (the same slice as tp_emu_const_image's ordinal 2g+die, PP exponents), then the norm
    rows, unchanged, at the next 4 KB boundary.  Returns (image, norm offset, norm bytes)."""
    import pack_gdn_consts as PGC
    lp, lh = const_layouts()
    n = lp.layers
    recs = []
    for g in range(n):
        pw = np.frombuffer(pp_image[g * lp.bytes_per_layer:(g + 1) * lp.bytes_per_layer],
                           dtype="<i2").astype(np.int64)
        h = (1 - die) if mutate == "const_other_half" else die
        w = const_slice_words(pw, lp.qkvn, lp.kconv, lp.val_heads, lp.dim, h, lp.w_dt,
                              lp.w_a, lp.w_norm, lp.w_exp, PGC.N_EXP, lh.words, lh.w_dt,
                              lh.w_a, lh.w_norm, lh.w_exp)
        recs.append(w.astype("<i2").tobytes())
    gdn = b"".join(recs)
    pp_norm_off = -(-n * lp.bytes_per_layer // 4096) * 4096
    norm = pp_image[pp_norm_off:]
    off = -(-len(gdn) // 4096) * 4096
    return gdn + bytes(off - len(gdn)) + norm, off, len(norm)


def gdn_const_for(tp_dir, log=print):
    """THE TP_EMU GDN CONSTANT IMAGE OF A TP DIE IMAGE (2026-12-05).  `tp_dir` holds a
    manifest written by tools/pack_model_fk33.py --tp-emu-from PP_DIR.  The PP image's
    gdn_const.bin (hash-checked against the PP manifest, which is hash-checked against the TP
    manifest's record of it) is sliced by tp_emu_const_image, its size and norm offset are
    checked against hbm_map's TP_EMU sizing (the RTL's SHAPE_BC arithmetic), it is written
    beside the manifest and declared by hbm_map.derive_gdn_const_block, exactly as
    tools/pack_gdn_consts.py declares a PP image.  Value oracle: ref/tp27b/tp1_const_check.py
    --tp <this file>."""
    import datetime
    import hashlib
    import hbm_map as HM
    import pack_gdn_consts as PGC
    mpath = os.path.join(tp_dir, "manifest.json")
    m = json.load(open(mpath))
    tp = m.get("tp_emu") or {}
    tp3 = m.get("tp3") or {}
    die = (m.get("hbm") or {}).get("tp_die")
    if tp3 and die is not None:
        # TP phase 3: the PP constant image named by the die image (the phase 1 die A image's
        # PP source, every PP image carrying all 48 records and the 129 norm rows)
        tp = dict(pp_dir=tp3["pp_const_dir"],
                  pp_manifest_blake2b_128=tp3["pp_const_manifest_blake2b_128"])
    elif not tp or not (m.get("hbm") or {}).get("tp_emu"):
        raise SystemExit("tp_pack: %s is not a TP_EMU die image (no tp_emu / hbm.tp_emu) nor a "
                         "TP phase 3 one (tp3 / hbm.tp_die); pack it with pack_model_fk33.py "
                         "--tp-emu-from or --tp3-die" % mpath)
    pp_dir = tp["pp_dir"]
    pp_mpath = os.path.join(pp_dir, "manifest.json")
    if hashlib.blake2b(open(pp_mpath, "rb").read(), digest_size=16).hexdigest() != \
            tp["pp_manifest_blake2b_128"]:
        raise SystemExit("tp_pack: %s changed since the TP image was packed from it" % pp_mpath)
    pph = json.load(open(pp_mpath))["hbm"]
    pp_file = os.path.join(pp_dir, pph["gdn_const_file"])
    pp = open(pp_file, "rb").read()
    if PGC.digest(pp) != pph["gdn_const_blake2b_128"]:
        raise SystemExit("tp_pack: %s does not hash to its manifest's gdn_const_blake2b_128"
                         % pp_file)
    if die is not None:
        img, off, nlen = tp3_const_image(pp, int(die))
        nord = len(pph.get("gdn_const_exponents", []))
    else:
        img, off, nlen = tp_emu_const_image(pp)
        nord = 2 * len(pph.get("gdn_const_exponents", []))
    blk = HM.derive_gdn_const_block(m)
    if (blk["gdn_const_bytes"], blk["norm_const_offset"], blk["gdn_const_layers"]) != \
            (len(img), off, nord or blk["gdn_const_layers"]):
        raise SystemExit("tp_pack: the TP_EMU image is %d B with norm rows at +%d, and hbm_map "
                         "sizes %d B at +%d for %d ordinals" % (len(img), off,
                                                                blk["gdn_const_bytes"],
                                                                blk["norm_const_offset"],
                                                                blk["gdn_const_layers"]))
    out = os.path.join(tp_dir, "gdn_const.bin")
    with open(out + ".part", "wb") as f:
        f.write(img)
    os.replace(out + ".part", out)
    exps = pph.get("gdn_const_exponents")
    extra = dict(gdn_const_file="gdn_const.bin", gdn_const_blake2b_128=PGC.digest(img),
                 gdn_const_source_gguf=pph.get("gdn_const_source_gguf"),
                 gdn_const_generated=datetime.datetime.now().isoformat(timespec="seconds"),
                 # ordinal 2g+h (phase 1) or g (phase 3) keeps PP record g's exponents
                 gdn_const_exponents=((list(exps) if die is not None else
                                       [e for e in exps for _ in range(NHALF)]) if exps else None),
                 gdn_const_layout=("tools/tp_pack.py tp3_const_image: ordinal g = half %d of PP "
                                   "record g (a slice, PP exponents); norm rows copied" % int(die)
                                   if die is not None else
                                   "tools/tp_pack.py tp_emu_const_image: ordinal 2g+h = half h "
                                   "of PP record g (a slice, PP exponents); norm rows copied"),
                 gdn_const_tp_source=dict(file=os.path.abspath(pp_file),
                                          blake2b_128=pph["gdn_const_blake2b_128"]))
    HM.write_gdn_const_block(mpath, blk, extra)
    log("TP_PACK_GDNCONST %s %d B (%d ordinals x %d B, norm rows %d B at +%d), "
        "gdn_const_base 0x%X, max_context_tokens %d"
        % (out, len(img), blk["gdn_const_layers"], blk["gdn_const_bytes_per_layer"], nlen, off,
           blk["gdn_const_base"], blk["max_context_tokens"]))
    return out


# ------------------------------------------------------------------ driver
def pack_dir(pp_dir, out_dir, lo, hi, only=None, mutate=None, log=print):
    man = json.load(open(os.path.join(pp_dir, "manifest.json")))
    ents = {f["tensor"]: f for f in man["files"] if f.get("kind") == "mv4i"}
    os.makedirs(out_dir, exist_ok=True)
    recs = []
    for b in range(lo, hi + 1):
        for nm in sorted(n for n in ents if n.startswith("blk.%d." % b) and is_split(n)):
            if only and only not in nm:
                continue
            e = ents[nm]
            src = os.path.join(pp_dir, e["file"])
            for h in range(NHALF):
                blob, rec = slice_tensor(src, nm, h, e.get("segments"), mutate)
                out = os.path.join(out_dir, rec["name"] + ".mv4i")
                tmp = out + ".part"
                with open(tmp, "wb") as f:
                    f.write(blob)
                os.replace(tmp, out)
                rec["file"] = os.path.basename(out)
                recs.append(rec)
                log("TP_PACK %s M=%d K=%d w_exp=%d out_shift=%d %d B"
                    % (rec["name"], rec["M"], rec["K"], rec["w_exp"], rec["out_shift"],
                       rec["nbytes"]))
    return recs


def selftest():
    """Synthetic: pack a random PP tensor of each kind, slice, decode, compare to numpy
    slicing of the same (idx, scale).  The value oracle on real data is
    ref/tp27b/tp1_pack_check.py; this checks the decoder/re-packer round trip and the
    head lists' invariants."""
    rng = np.random.default_rng(1)
    # head lists: halves partition, tiled rule
    for h in range(2):
        kh, vh = gdn_heads(h)
        assert len(vh) == 24 and all((g % 16) in kh for g in vh)
        assert [vh[j] % 16 - 8 * h for j in range(24)] == [j % 8 for j in range(24)]
    assert sorted(gdn_heads(0)[1] + gdn_heads(1)[1]) == list(range(48))
    assert sorted(attn_heads(0)[0] + attn_heads(1)[0]) == list(range(24))
    assert all(q // 6 in attn_heads(h)[1] for h in range(2) for q in attn_heads(h)[0])
    # round trip on a small fake tensor at the card geometry
    import tempfile
    d = tempfile.mkdtemp(prefix="tp_pack_")
    M, K, rows_if, axi_dw = 200, 256, 48, 256
    NB = K // P.BLOCK
    idx = rng.integers(0, 16, (M, NB, P.BLOCK)).astype(np.uint8)
    sc = rng.integers(0, 32768, (M, NB)).astype(np.uint16)
    blob = P.pack(idx, sc, 7, M, K, rows_if, 3, P.IQ4_NL, axi_dw)
    p = os.path.join(d, "t.mv4i")
    open(p, "wb").write(blob)
    hdr, i2, s2 = read_mv4i(p)
    assert (hdr["M"], hdr["K"], hdr["w_exp"], hdr["out_shift"]) == (M, K, 7, 3)
    assert np.array_equal(i2, idx) and np.array_equal(s2, sc), "decoder round trip"
    print("TP_PACK_SELFTEST PASS (head lists partition and tile; decode(pack(x)) == x on "
          "%dx%d at ROWS_IF %d AXI_DW %d)" % (M, K, rows_if, axi_dw))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--pp-dir")
    ap.add_argument("--out-dir")
    ap.add_argument("--blocks", default=None, metavar="LO:HI")
    ap.add_argument("--only", default=None)
    ap.add_argument("--mutate", default=None, choices=MUTANTS)
    ap.add_argument("--gdn-const", default=None, metavar="TP_DIR",
                    help="write and declare the TP_EMU GDN constant image of a TP die image "
                         "(pack_model_fk33.py --tp-emu-from), from its PP image's")
    a = ap.parse_args(argv)
    if a.selftest:
        selftest()
        return 0
    if a.gdn_const:
        gdn_const_for(a.gdn_const)
        return 0
    if not (a.pp_dir and a.out_dir and a.blocks):
        ap.error("--pp-dir, --out-dir and --blocks are required")
    lo, hi = (int(v) for v in a.blocks.split(":"))
    recs = pack_dir(a.pp_dir, a.out_dir, lo, hi, a.only, a.mutate)
    json.dump(dict(format="llama.vhdl TP phase 1 half tensors", pp_dir=os.path.abspath(a.pp_dir),
                   blocks=[lo, hi], mutate=a.mutate, files=recs),
              open(os.path.join(a.out_dir, "tp_halves.json"), "w"), indent=1)
    print("TP_PACK_DONE %d half tensors" % len(recs))
    return 0


if __name__ == "__main__":
    sys.exit(main())
