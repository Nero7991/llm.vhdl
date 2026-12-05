#!/usr/bin/env python3
"""ref/tp27b/tp1_ownpc_check.py -- the LAYOUT oracle of an own-PC TP die image (2026-12-05).

Companion to ref/tp27b/tp1_arena_check.py, which proves that every A descriptor's sub-regions,
read out of the HBM the manifest's pieces describe, equal the half file's bytes.  That oracle is
indifferent to WHERE the bytes sit: a lane read from another lane's pseudo-channel (PC) passes it
as long as the bytes are right.  This file checks the placement properties the own-PC images
exist for, and the objects a TP die image shares with its PP silicon image.

WHAT IT READS, AND WHAT IT DOES NOT SHARE WITH THE PRODUCER (tools/pack_model_fk33.py
lane_stripe_plan / check_lane_stripe, tools/emb_gather_place.py):
  * the master -> HBM SAXI wiring, parsed here out of hw/fk33/gen_pcieep.py's ENG_PORT_MAP
    with its own regex (not the packer's scrape, not the manifest's eng_port_map copy, which
    must merely agree);
  * the arena image's descriptors, decoded here (word 3 counts, bases from word 8, beats in the
    extension words), as tp1_arena_check does;
  * the HBM as the loader fills it: manifest file pieces, hbm.emb_gather pieces and header,
    the GDN constant image; this file's own piece walk;
  * the token table's and the constant image's own headers / layout fields.

CHECKS
  L1  every lane read (base, beats x 32 B) is 4 KB aligned, below 2^33 and inside ONE 256 MiB PC;
  L2  --mode own:   every lane of every A job reads only its own master's PC;
      --mode spill: a lane reads its own PC or its stack's lane-free PC (the lowest PC of the
                    stack that no engine master is wired to), at most ONE off-own lane per stack
                    per job, and no two lanes of a job on one PC;
  L3  capacity: the bytes the loader writes per PC (every manifest object, the emb table, the
      constants) plus the arenas the card writes (GDN state, KV at card_c_maxpos under the
      manifest's kv_bytes_per_token, descriptor arena, host windows) fit 256 MiB per PC and 8 GiB
      per die, with no two objects overlapping;
  E1  (an image with hbm.emb_gather) the header at emb_base, read OUT OF THE HBM VIEW, names 27
      offsets; (emb_base + offset_k) mod 2^33 holds exactly sub-region k of the token table file
      (the file's own header table at 0x38), for all 27;
  S1  --pp-dir: objects shared with the PP silicon image are byte-identical as each image's HBM
      holds them: nonmatvec_f32.bin, the token table's 27 sub-regions and header (die A, -emb),
      output.weight (die B), and the GDN constant image's norm rows (at each image's
      gdn_const_base + norm_const_offset); and gdn_state_base / kv_base / host windows coincide.
      Where the two layouts put a shared object at the same address, that is reported.

    python3 ref/tp27b/tp1_ownpc_check.py --dir TP_DIR --arena ARENA --mode own|spill
            [--pp-dir PP_DIR] [--mutate NAME] [--no-l2]
Prints TP1_OWNPC_PASS / TP1_OWNPC_FAIL, or TP1_OWNPC_MUTANT name KILLED|SURVIVED.
--no-l2 is the attribution control: the same run with the placement check off.
--write-mutant DIR writes the mutated manifest (+ symlinks) and arena for tp1_arena_check.
"""
import argparse, bisect, copy, json, os, re, struct, sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
GEN_PCIEEP = os.path.join(REPO, "hw", "fk33", "gen_pcieep.py")

PC_BYTES = 1 << 28
HBM_BYTES = 1 << 33
STACK_PCS = 16
PCS_PER_SWITCH = 4
PORT_B = 32
HDR_WORDS = 8
A4 = 4096
N_SUB = 27

MUTANTS = ("lane_other_pc", "lane_swap_pc", "spill_other_stack", "spill_two_lanes",
           "portmap_swap", "emb_hdr_off", "emb_pages_swap", "norm_offset", "nonmatvec_byte",
           "pc_straddle")


class Fail(Exception):
    pass


def port_map():
    src = open(GEN_PCIEEP).read()
    m = re.search(r"^ENG_PORT_MAP\s*=\s*\[([^\]]*)\]", src, re.M | re.S)
    if not m:
        raise SystemExit("tp1_ownpc_check: no ENG_PORT_MAP in %s" % GEN_PCIEEP)
    return [int(x) for x in re.findall(r"\d+", m.group(1))]


class HBM(object):
    """(hbm_offset, nbytes, path, file_offset, label) runs, as the loader writes them."""
    def __init__(self, runs):
        self.ps = sorted(runs)
        self.keys = [p[0] for p in self.ps]
        self.fh = {}
        self.patch = {}                                # addr -> bytes (mutants only)

    def overlaps(self):
        out = []
        for a, b in zip(self.ps, self.ps[1:]):
            if a[0] + a[1] > b[0]:
                out.append("%s 0x%X+%d overlaps %s 0x%X" % (a[4], a[0], a[1], b[4], b[0]))
        return out

    def read(self, addr, n):
        i = bisect.bisect_right(self.keys, addr) - 1
        if i < 0:
            return None
        a0, n0, path, fo, _ = self.ps[i]
        if addr + n > a0 + n0:
            return None
        f = self.fh.get(path) or open(path, "rb")
        self.fh[path] = f
        f.seek(fo + addr - a0)
        b = bytearray(f.read(n))
        for pa, pb in self.patch.items():
            if addr <= pa < addr + n:
                b[pa - addr] = pb
        return bytes(b)


def loader_runs(mani, root):
    """Every byte the loader writes: file pieces, the GDN constant image, the emb table+header."""
    runs = []
    for f in mani["files"]:
        path = os.path.join(root, f["file"])
        if f.get("pieces"):
            for p in f["pieces"]:
                runs.append((int(p["hbm_offset"]), int(p["nbytes"]), path, int(p["file_offset"]),
                             f["file"]))
        else:
            runs.append((int(f["hbm_offset"]), int(f["nbytes"]), path, 0, f["file"]))
    h = mani["hbm"]
    if h.get("gdn_const_file"):
        runs.append((int(h["gdn_const_base"]), int(h["gdn_const_bytes"]),
                     os.path.join(root, h["gdn_const_file"]), 0, "gdn_const"))
    g = h.get("emb_gather")
    if g:
        tbl = os.path.join(root, g["table_file"])
        runs.append((int(g["base"]), A4, os.path.join(root, g["header_file"]), 0, "emb header"))
        for p in g["pieces"]:
            runs.append((int(p["hbm_offset"]), int(p["nbytes"]), tbl, int(p["file_offset"]),
                         "emb %d" % p["index"]))
    return runs


def card_regions(mani):
    """What the card / host writes at run time (not loaded): (lo, nbytes, label)."""
    h = mani["hbm"]
    kv = int(h["card_c_maxpos"]) * int(h["kv_bytes_per_token"])
    return [(int(h["gdn_state_base"]), int(h["gdn_state_bytes"]), "gdn_state"),
            (int(h["kv_base"]), kv, "kv at card_c_maxpos"),
            (int(h["desc_arena_base"]), int(h["desc_arena_bytes"]), "desc arena"),
            (int(h["host_x_base"]), HBM_BYTES - int(h["host_x_base"]), "host windows")]


def decode_slots(arena, stride):
    out = []
    for n in range(len(arena) // stride):
        d = [struct.unpack_from("<Q", arena, n * stride + 8 * k)[0] for k in range(stride // 8)]
        npw, nps = (d[3] >> 16) & 0xFFFF, (d[3] >> 32) & 0xFFFF
        ext0 = HDR_WORDS + npw + nps
        wb, sb = d[ext0 + 1] & 0xFFFFFFFF, d[ext0 + 1] >> 32
        lanes = [(k, d[HDR_WORDS + k], (wb if k < npw else sb) * PORT_B) for k in range(npw + nps)]
        out.append(lanes)
    return out


def set_base(arena, stride, slot, lane, base):
    struct.pack_into("<Q", arena, slot * stride + 8 * (HDR_WORDS + lane), base)


def stack_free_pc(pmap, stack):
    used = set(pmap)
    return min(pc for pc in range(stack * STACK_PCS, (stack + 1) * STACK_PCS) if pc not in used)


def tensor_of_slot(mani):
    """slot -> (tensor) by matching lane 0's base to a manifest piece (for mutants only)."""
    runs = []
    for f in mani["files"]:
        for p in f.get("pieces") or []:
            runs.append((int(p["hbm_offset"]), int(p["nbytes"]), f["tensor"], p))
    runs.sort(key=lambda r: r[0])
    return runs


def check(mani, root, arena, mode, pmap, pp=None, no_l2=False, patch=None):
    """Returns (fails, info)."""
    h = mani["hbm"]
    stride = int(h["desc_arena_stride"])
    fails, info = [], {}
    ls = h.get("lane_stripe") or {}
    if ls.get("eng_port_map") is not None and list(ls["eng_port_map"]) != pmap:
        fails.append("manifest eng_port_map %r != gen_pcieep.py %r" % (ls["eng_port_map"], pmap))
    slots = decode_slots(arena, stride)
    nl1 = nl2 = 0
    own = offown = 0
    lateral = hops_b = 0
    free = {0: stack_free_pc(pmap, 0), 1: stack_free_pc(pmap, 1)}
    for n, lanes in enumerate(slots):
        pcs_here = {}
        off_by_stack = {0: [], 1: []}
        for k, base, span in lanes:
            pc, pc_end = base // PC_BYTES, (base + span - 1) // PC_BYTES
            if base % A4 or base + span > HBM_BYTES or pc != pc_end:
                nl1 += 1
                if nl1 <= 5:
                    fails.append("L1 slot %d lane %d base 0x%X span %d: misaligned, outside HBM or "
                                 "across a PC" % (n, k, base, span))
            ownpc = pmap[k]
            pcs_here.setdefault(pc, []).append(k)
            if pc == ownpc:
                own += 1
                continue
            offown += 1
            sw_a, sw_b = ownpc // PCS_PER_SWITCH, pc // PCS_PER_SWITCH
            if sw_a != sw_b:
                lateral += span
                hops_b += span * abs(sw_a - sw_b)
            stk = ownpc // STACK_PCS
            off_by_stack[stk].append(k)
            if no_l2:
                continue
            if mode == "own" or pc != free[stk]:
                nl2 += 1
                if nl2 <= 5:
                    fails.append("L2 slot %d lane %d (master m%02d -> SAXI_%02d) reads PC %d%s"
                                 % (n, k, k, ownpc, pc, "" if mode == "own"
                                    else ", not its stack's free PC %d" % free[stk]))
        if no_l2:
            continue
        for stk, ks in off_by_stack.items():
            if len(ks) > 1:
                nl2 += 1
                if nl2 <= 5:
                    fails.append("L2 slot %d: %d lanes of stack %d off their own PC (%s)"
                                 % (n, len(ks), stk, " ".join(map(str, ks))))
        for pc, ks in pcs_here.items():
            if len(ks) > 1:
                nl2 += 1
                if nl2 <= 5:
                    fails.append("L2 slot %d: PC %d read by lanes %s" % (n, pc, ks))
    info.update(slots=len(slots), lane_reads=own + offown, own=own, off_own=offown,
                lateral_bytes_per_token=lateral, lateral_byte_hops=hops_b, l1=nl1, l2=nl2,
                free_pcs=[free[0], free[1]])

    # L3 capacity and disjointness over loader runs + card regions
    runs = loader_runs(mani, root)
    hb = HBM(runs)
    hb.patch = dict(patch or {})                    # mutants: bytes the TP image's HBM holds instead
    allr = sorted([(a, n, lab) for a, n, _, _, lab in runs] + card_regions(mani))
    nov = 0
    for x, y in zip(allr, allr[1:]):
        if x[0] + x[1] > y[0]:
            nov += 1
            if nov <= 5:
                fails.append("L3 %s 0x%X+%d overlaps %s 0x%X" % (x[2], x[0], x[1], y[2], y[0]))
    per_pc = [0] * (HBM_BYTES // PC_BYTES)
    for a, n, _ in allr:
        if a + n > HBM_BYTES:
            fails.append("L3 %s ends above 8 GiB" % _)
        lo = a
        while lo < a + n:
            pc = lo // PC_BYTES
            hi = min(a + n, (pc + 1) * PC_BYTES)
            per_pc[pc] += hi - lo
            lo = hi
    if max(per_pc) > PC_BYTES:
        fails.append("L3 a PC holds %d B > %d" % (max(per_pc), PC_BYTES))
    info.update(per_pc=per_pc, die_bytes=sum(per_pc), overlaps=nov)

    # E1 the embedding table through the header the HBM holds
    g = h.get("emb_gather")
    if g:
        base = int(g["base"])
        hdr = hb.read(base, A4)
        tbl = os.path.join(root, g["table_file"])
        with open(tbl, "rb") as f:
            fh = f.read(A4)
        M, K = struct.unpack_from("<II", fh, 8)
        rows_if, npw, blk, axi_dw = struct.unpack_from("<HHHH", fh, 0x18)
        nss = struct.unpack_from("<II", fh, 0x30)[1]
        foffs = [struct.unpack_from("<Q", fh, 0x38 + 8 * k)[0] for k in range(npw + nss)]
        # a sub-region's length from the table's own geometry (the file pads each to 4 KB)
        tiles, nb = -(-M // rows_if), K // blk
        grp = nss * axi_dw // (rows_if * 16)
        sub_len = [tiles * nb * PORT_B] * npw + [-(-tiles * nb // grp) * PORT_B] * nss
        size = sum(sub_len)
        nbad = 0
        if hdr is None or npw + nss != N_SUB:
            fails.append("E1 no header at emb_base 0x%X or %d sub-regions" % (base, npw + nss))
        else:
            hoffs = [struct.unpack_from("<Q", hdr, 0x38 + 8 * k)[0] for k in range(N_SUB)]
            with open(tbl, "rb") as f:
                for k in range(N_SUB):
                    nb = sub_len[k]
                    f.seek(foffs[k])
                    want = f.read(nb)
                    got = hb.read((base + hoffs[k]) % HBM_BYTES, nb)
                    if got != want:
                        nbad += 1
                        if nbad <= 3:
                            fails.append("E1 sub-region %d at 0x%X: %s" % (
                                k, (base + hoffs[k]) % HBM_BYTES,
                                "not one loaded run" if got is None else "bytes differ"))
        info.update(emb_subregions_ok=N_SUB - nbad if hdr is not None else 0,
                    emb_bytes=size)

    # S1 shared objects against the PP image's own HBM view
    if pp is not None:
        pmani, proot = pp
        ph = pmani["hbm"]
        phb = HBM(loader_runs(pmani, proot))
        shared = []

        def obj(m, name):
            if name == "nonmatvec_f32.bin":
                e = next(f for f in m["files"] if f["file"] == name)
                return [(int(e["hbm_offset"]), int(e["nbytes"]))]
            if name == "output.weight":
                e = next((f for f in m["files"] if f.get("tensor") == name), None)
                return None if e is None else [(int(p["hbm_offset"]), int(p["nbytes"]))
                                               for p in sorted(e["pieces"], key=lambda p: p["file_offset"])]
            if name == "emb":                       # the 27 sub-regions (the header: below)
                gg = m["hbm"].get("emb_gather")
                return None if not gg else \
                    [(int(p["hbm_offset"]), int(p["nbytes"])) for p in gg["pieces"]]
            if name == "emb header outside its offsets":
                gg = m["hbm"].get("emb_gather")
                return None if not gg else [(int(gg["base"]), 0x38),
                                            (int(gg["base"]) + 0x38 + 8 * N_SUB, A4 - 0x38 - 8 * N_SUB)]
            if name == "norm rows":
                hh = m["hbm"]
                return [(int(hh["gdn_const_base"]) + int(hh["norm_const_offset"]),
                         int(hh["norm_const_rows"]) * int(hh["norm_const_row_bytes"]))]
        for name in ("nonmatvec_f32.bin", "output.weight", "emb", "emb header outside its offsets",
                     "norm rows"):
            a_ext, b_ext = obj(mani, name), obj(pmani, name)
            if a_ext is None and b_ext is None:
                continue
            if (a_ext is None) != (b_ext is None) or len(a_ext) != len(b_ext):
                fails.append("S1 %s: present in one image only, or %s vs %s extents"
                             % (name, None if a_ext is None else len(a_ext),
                                None if b_ext is None else len(b_ext)))
                continue
            same_addr = sum(1 for x, y in zip(a_ext, b_ext) if x[0] == y[0])
            nb, bad = 0, 0
            for (a0, n0), (b0, n1) in zip(a_ext, b_ext):
                if n0 != n1:
                    bad += 1; continue
                for off in range(0, n0, 1 << 24):
                    c = min(1 << 24, n0 - off)
                    x, y = hb.read(a0 + off, c), phb.read(b0 + off, c)
                    if x is None or x != y:
                        bad += 1; break
                    nb += c
            if bad:
                fails.append("S1 %s: %d of %d extents differ from the PP image" % (name, bad, len(a_ext)))
            shared.append((name, len(a_ext), same_addr, nb, bad))
        for k in ("gdn_state_base", "kv_base", "host_x_base", "host_l_base", "host_desc_ptr",
                  "gdn_state_bytes", "card_c_maxpos"):
            if int(h[k]) != int(ph[k]):
                fails.append("S1 hbm.%s 0x%X != PP 0x%X" % (k, int(h[k]), int(ph[k])))
        info["shared"] = shared
    return fails, info


def mutate(name, mani, arena, pmap, root):
    """Apply a mutant to copies.  Returns (mani, arena, pmap, patch) for the check."""
    mani = copy.deepcopy(mani)
    arena = bytearray(arena)
    stride = int(mani["hbm"]["desc_arena_stride"])
    slots = decode_slots(arena, stride)
    patch = {}
    runs = tensor_of_slot(mani)
    starts = [r[0] for r in runs]

    def piece_at(addr):
        i = bisect.bisect_right(starts, addr) - 1
        r = runs[i]
        assert r[0] <= addr < r[0] + r[1], hex(addr)
        return r

    def free_gap(pc, n):
        """A 4 KB-aligned free gap of n bytes in PC `pc` (nothing loaded, no card region)."""
        used = sorted([(a, a + m) for a, m, _, _, _ in loader_runs(mani, root)] +
                      [(a, a + m) for a, m, _ in card_regions(mani)])
        lo, hi = pc * PC_BYTES, (pc + 1) * PC_BYTES
        cur = lo
        for a, b in used:
            if b <= cur or a >= hi:
                continue
            if a - cur >= n:
                return cur
            cur = max(cur, (b + A4 - 1) // A4 * A4)
        if hi - cur >= n:
            return cur
        raise SystemExit("tp1_ownpc_check: no %d B gap in PC %d for the mutant" % (n, pc))

    def move_piece(r, new):
        """Move one manifest piece to `new` and rebase every lane read inside it (a placement
        the loader and the program generator would both accept)."""
        a, n, tensor, p = r
        p["hbm_offset"] = new
        moved = 0
        for s, lanes in enumerate(slots):
            for k, base, span in lanes:
                if a <= base < a + n:
                    set_base(arena, stride, s, k, base - a + new)
                    moved += 1
        return moved

    if name in ("lane_other_pc", "pc_straddle"):
        s = 17                                     # an ffn job, lane 7
        k, base, span = slots[s][7]
        r = piece_at(base)
        if name == "lane_other_pc":
            new = free_gap(pmap[0], r[1])          # lane 0's PC: a placement any loader accepts
        else:
            pc = pmap[7]                           # its own PC, but straddling into the next
            new = (pc + 1) * PC_BYTES - (r[1] // 2) // A4 * A4
        move_piece(r, new)
    elif name == "lane_swap_pc":                   # lanes 5 and 6 of one tensor exchange PCs
        s = 17
        r5, r6 = piece_at(slots[s][5][1]), piece_at(slots[s][6][1])
        if r5[1] != r6[1]:
            raise SystemExit("tp1_ownpc_check: lanes 5 and 6 pieces differ in size; pick another slot")
        a5, a6 = r5[0], r6[0]
        move_piece(r5, a6)                          # both rebased from the ORIGINAL bases
        move_piece(r6, a5)
    elif name in ("spill_other_stack", "spill_two_lanes"):
        # find a slot with a declared spill on stack 0's free PC
        f0, f1 = stack_free_pc(pmap, 0), stack_free_pc(pmap, 1)
        hit = None
        for s, lanes in enumerate(slots):
            offs = [(k, b, sp) for k, b, sp in lanes if b // PC_BYTES != pmap[k]]
            st0 = [x for x in offs if pmap[x[0]] < STACK_PCS]
            if st0:
                hit = (s, st0[0]); break
        if hit is None:
            raise SystemExit("tp1_ownpc_check: no spilled lane to mutate (not a spill image)")
        s, (k, b, sp) = hit
        if name == "spill_other_stack":
            move_piece(piece_at(b), free_gap(f1, piece_at(b)[1]))
        else:                                       # a second stack-0 lane of that job to PC 0
            k2 = next(kk for kk, bb, _ in slots[s] if pmap[kk] < STACK_PCS and kk != k
                      and bb // PC_BYTES == pmap[kk])
            r2 = piece_at(slots[s][k2][1])
            move_piece(r2, free_gap(f0, r2[1]))
    elif name == "portmap_swap":                    # the wiring as if m05/m06 were crossed
        pmap = list(pmap)
        pmap[5], pmap[6] = pmap[6], pmap[5]
    elif name == "emb_hdr_off":                     # header offset 3 one page off, in the HBM
        g = mani["hbm"]["emb_gather"]
        hdr = open(os.path.join(root, g["header_file"]), "rb").read(A4)
        o = 0x38 + 8 * 3
        v = struct.unpack_from("<Q", hdr, o)[0] + A4
        for i, byte in enumerate(struct.pack("<Q", v)):
            patch[int(g["base"]) + o + i] = byte
    elif name == "emb_pages_swap":                  # the loader writes pages 4 and 5 swapped
        ps = mani["hbm"]["emb_gather"]["pieces"]
        ps[4]["hbm_offset"], ps[5]["hbm_offset"] = ps[5]["hbm_offset"], ps[4]["hbm_offset"]
    elif name == "norm_offset":                     # norm rows read one row late
        mani["hbm"]["norm_const_offset"] = int(mani["hbm"]["norm_const_offset"]) + \
            int(mani["hbm"]["norm_const_row_bytes"])
    elif name == "nonmatvec_byte":                  # one byte of the shared blob differs
        e = next(f for f in mani["files"] if f["file"] == "nonmatvec_f32.bin")
        a0 = int(e["hbm_offset"]) + 4096
        with open(os.path.join(root, e["file"]), "rb") as f:
            f.seek(4096); patch[a0] = f.read(1)[0] ^ 0x01
    return mani, arena, pmap, patch


def write_mutant(d, mani, arena, root):
    os.makedirs(d, exist_ok=True)
    for f in mani["files"]:
        dst = os.path.join(d, f["file"])
        if not os.path.lexists(dst):
            os.symlink(os.path.realpath(os.path.join(root, f["file"])), dst)
    json.dump(mani, open(os.path.join(d, "manifest.json"), "w"))
    open(os.path.join(d, "token.arena"), "wb").write(arena)


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True)
    ap.add_argument("--arena", required=True)
    ap.add_argument("--mode", required=True, choices=("own", "spill"))
    ap.add_argument("--pp-dir", default=None)
    ap.add_argument("--mutate", default=None, choices=MUTANTS)
    ap.add_argument("--no-l2", action="store_true")
    ap.add_argument("--write-mutant", default=None, metavar="DIR")
    a = ap.parse_args(argv)
    root = a.dir
    mani = json.load(open(os.path.join(root, "manifest.json")))
    arena = open(a.arena, "rb").read()
    pmap = port_map()
    pp = None
    if a.pp_dir:
        pp = (json.load(open(os.path.join(a.pp_dir, "manifest.json"))), a.pp_dir)
    patch = {}
    if a.mutate:
        mani, arena, pmap, patch = mutate(a.mutate, mani, arena, pmap, root)
        if a.write_mutant:
            write_mutant(a.write_mutant, mani, arena, root)
    fails, info = check(mani, root, arena, a.mode, pmap, pp, a.no_l2, patch)
    for f in fails[:10]:
        print("TP1_OWNPC BAD " + f)
    if a.mutate:
        print("TP1_OWNPC_MUTANT %s%s %s (%d finding(s))" % (a.mutate, " (L2 off)" if a.no_l2 else "",
                                                          "KILLED" if fails else "SURVIVED", len(fails)))
        return 0
    pc = info["per_pc"]
    print("lanes      %d slots, %d lane reads: %d on their own PC, %d off (free PCs %s); L1 %d, L2 %d"
          % (info["slots"], info["lane_reads"], info["own"], info["off_own"], info["free_pcs"],
             info["l1"], info["l2"]))
    print("lateral    %d B per token cross a mini-switch boundary (%d byte-hops)"
          % (info["lateral_bytes_per_token"], info["lateral_byte_hops"]))
    print("capacity   die %d B of %d (%.2f%%); per PC max %d B of %d (%.2f%%, PC %d); min %d B (PC %d)"
          % (info["die_bytes"], HBM_BYTES, 100.0 * info["die_bytes"] / HBM_BYTES, max(pc), PC_BYTES,
             100.0 * max(pc) / PC_BYTES, pc.index(max(pc)), min(pc), pc.index(min(pc))))
    print("per_pc     " + " ".join("%d:%.1f" % (i, 100.0 * v / PC_BYTES) for i, v in enumerate(pc)))
    if "emb_subregions_ok" in info:
        print("emb        %d of %d sub-regions equal the table file through the HBM's own header (%d B)"
              % (info["emb_subregions_ok"], N_SUB, info["emb_bytes"]))
    for name, n, same, nb, bad in info.get("shared", []):
        print("shared     %-18s %2d extent(s), %2d at the PP address, %d B compared, %d differ"
              % (name, n, same, nb, bad))
    print("TP1_OWNPC_%s mode %s, %d finding(s)" % ("FAIL" if fails else "PASS", a.mode, len(fails)))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
