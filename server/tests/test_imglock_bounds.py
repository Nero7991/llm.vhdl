"""Range checks on the image record (server/fk33_imglock.c, fk33_imglock_check).

The record's integrity checks (magic, version, length word, FNV, tail) prove the
512 bytes are the ones a writer meant.  They say nothing about whether the
values inside are possible: a writer with a bug checksums its own garbage.  This
file packs a VALID record, then rewrites one field at a time to an impossible
value, re-checksums it so the integrity checks pass, and requires the C probe
(`-DFK33_IMGLOCK_MAIN ... check <rec> <manifest>`) to refuse each one with rc 1,
a REFUSE line on stdout, and a stderr line naming the field and its limit.

TEETH.  The same cases run against the probe built from the source before the
range check (OLD_REV).  OLD_OUTCOME records what that build did with each one:
"accepted" (MATCH, rc 0) or "refused-other" (refused, but by the manifest
comparison or the partial-load rule, never naming a range).  The table is
asserted, so a change in the old behaviour, or a case that no longer
distinguishes the two builds, fails here rather than going unnoticed.

Valid input: the valid records (synthetic, and every real imglock.bin found
under /mnt/storage/fk33_builds whose manifest still exists) must produce
byte-identical stdout and the same rc from the old and the new probe, and the
`pack` direction must produce byte-identical records.

    python3 -m pytest -q server/tests/test_imglock_bounds.py

NO HARDWARE.  Builds and scratch under /mnt/storage/fk33_builds/scratch/tp1/imglock_bounds/.
Real model data is only read, never written.
"""
import glob
import os
import shutil
import struct
import subprocess
import tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.dirname(HERE)
REPO = os.path.dirname(SERVER)
SCRATCH = "/mnt/storage/fk33_builds/scratch/tp1/imglock_bounds"
FIXTURE = os.path.join(HERE, "fixtures", "jc27b_die_a_hbm.json")
OLD_REV = "cb0961a4"          # the last tree without fk33_imglock_check
# The flags hw/fk33/host/fk33_imgfp.py::_c_crosscheck builds the probe with.
CFLAGS = ["-O1", "-Wall", "-Wextra", "-Werror", "-DFK33_IMGLOCK_MAIN"]

# Record layout, server/fk33_imglock.c (offsets) and fk33_imglock.h (order).
OFF_REGION, OFF_OBJS_LOADED, OFF_OBJS_TOTAL = 0x020, 0x080, 0x084
OFF_BYTES_LOADED, OFF_PATH, OFF_FNV = 0x088, 0x090, 0x1F0
REGION = ["size", "weights_end", "gdn_state_base", "gdn_state_bytes", "kv_base",
          "kv_bytes_per_token", "gdn_const_base", "gdn_const_bytes",
          "desc_arena_base", "desc_arena_bytes", "host_max_chunk"]
U64 = (1 << 64) - 1


def fnv1a64(b):
    h = 0xCBF29CE484222325
    for x in b:
        h = ((h ^ x) * 0x100000001B3) & U64
    return h


def reseal(buf):
    buf = bytearray(buf)
    struct.pack_into("<Q", buf, OFF_FNV, fnv1a64(bytes(buf[:OFF_FNV])))
    return bytes(buf)


def region_get(buf, name):
    return struct.unpack_from("<Q", buf, OFF_REGION + 8 * REGION.index(name))[0]


def set_region(buf, name, v):
    b = bytearray(buf)
    struct.pack_into("<Q", b, OFF_REGION + 8 * REGION.index(name), v & U64)
    return reseal(b)


def set_u32(buf, off, v):
    b = bytearray(buf)
    struct.pack_into("<I", b, off, v)
    return reseal(b)


def set_u64(buf, off, v):
    b = bytearray(buf)
    struct.pack_into("<Q", b, off, v)
    return reseal(b)


def no_nul_path(buf):
    b = bytearray(buf)
    b[OFF_PATH:OFF_PATH + 240] = b"p" * 240
    return reseal(b)


def build(dst, srcdir):
    exe = os.path.join(dst, "imglock_probe")
    r = subprocess.run(["cc"] + CFLAGS + ["-I", srcdir,
                        os.path.join(srcdir, "fk33_imglock.c"),
                        os.path.join(srcdir, "fk33_manifest.c"), "-o", exe],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return exe


@pytest.fixture(scope="module")
def env():
    os.makedirs(SCRATCH, exist_ok=True)
    d = tempfile.mkdtemp(prefix="run_", dir=SCRATCH)
    new = build(d, SERVER)
    old = None
    olddir = os.path.join(d, "old")
    os.makedirs(olddir)
    ok = True
    for f in ("fk33_imglock.c", "fk33_imglock.h", "fk33_manifest.c",
              "fk33_manifest.h"):
        r = subprocess.run(["git", "-C", REPO, "show", "%s:server/%s" % (OLD_REV, f)],
                           capture_output=True)
        if r.returncode:
            ok = False
            break
        with open(os.path.join(olddir, f), "wb") as fh:
            fh.write(r.stdout)
    if ok:
        old = build(olddir, olddir)
    yield {"dir": d, "new": new, "old": old}
    shutil.rmtree(d, ignore_errors=True)


def run(exe, *args):
    p = subprocess.run([exe] + list(args), capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


@pytest.fixture(scope="module")
def valid(env):
    """A record packed by the NEW probe from the die-A fixture manifest; the old
    probe must pack the same bytes."""
    out = []
    for tag, exe in (("new", env["new"]), ("old", env["old"])):
        if exe is None:
            continue
        rec = os.path.join(env["dir"], "valid_%s.bin" % tag)
        rc, so, se = run(exe, "pack", FIXTURE, rec, "a5" * 16, "1758300000",
                         "607", "607", "4487442432", FIXTURE)
        assert rc == 0, so + se
        with open(rec, "rb") as fh:
            out.append(fh.read())
    assert all(b == out[0] for b in out), "old and new pack disagree"
    return out[0]


def write(env, name, data):
    p = os.path.join(env["dir"], name + ".bin")
    with open(p, "wb") as fh:
        fh.write(data)
    return p


def test_valid_record_matches_and_is_unchanged(env, valid):
    p = write(env, "valid", valid)
    rc, so, se = run(env["new"], "check", p, FIXTURE)
    assert rc == 0 and so.startswith("MATCH"), so + se
    if env["old"]:
        assert run(env["old"], "check", p, FIXTURE) == (rc, so, se)


def test_real_records_unchanged(env):
    """Every real record on disk whose manifest still exists: the old and the
    new probe agree exactly (rc, stdout, stderr)."""
    if env["old"] is None:
        pytest.skip("old source not available from git")
    recs = sorted(glob.glob("/mnt/storage/fk33_builds/*/*/imglock.bin")
                  + glob.glob("/mnt/storage/fk33_builds/*/*/*/imglock.bin"))
    n = 0
    for r in recs:
        with open(r, "rb") as fh:
            b = fh.read()
        if len(b) != 512:
            continue
        man = b[OFF_PATH:OFF_PATH + 240].split(b"\0")[0].decode("utf-8", "replace")
        if not os.path.isfile(man):
            continue
        new = run(env["new"], "check", r, man)
        assert new == run(env["old"], "check", r, man), r
        assert new[0] == 0, (r, new)
        n += 1
    if n == 0:
        pytest.skip("no real record with a reachable manifest")


# name -> (mutate(valid_bytes) -> bytes, field named in the refusal, old outcome)
def _cases():
    def S(v):
        return region_get(v, "size")
    return {
        "size_zero": (lambda v: set_region(v, "size", 0), "hbm.size", "refused-other"),
        "weights_end_past_size": (lambda v: set_region(v, "weights_end", S(v) + 4096),
                                  "hbm.weights_end", "refused-other"),
        "gdn_state_base_past_size": (lambda v: set_region(v, "gdn_state_base", S(v) + 4096),
                                     "hbm.gdn_state_base", "refused-other"),
        "gdn_state_bytes_wraps": (lambda v: set_region(v, "gdn_state_bytes", U64 - 4095),
                                  "hbm.gdn_state_bytes", "refused-other"),
        "kv_base_past_size": (lambda v: set_region(v, "kv_base", S(v) + 4096),
                              "hbm.kv_base", "refused-other"),
        "kv_bytes_per_token_past_size": (lambda v: set_region(v, "kv_bytes_per_token", S(v) + 1),
                                         "hbm.kv_bytes_per_token", "refused-other"),
        "gdn_const_base_past_size": (lambda v: set_region(v, "gdn_const_base", S(v) + 4096),
                                     "hbm.gdn_const_base", "refused-other"),
        "gdn_const_bytes_wraps": (lambda v: set_region(v, "gdn_const_bytes", U64 - 4095),
                                  "hbm.gdn_const_bytes", "refused-other"),
        "desc_arena_base_past_size": (lambda v: set_region(v, "desc_arena_base", S(v) + 4096),
                                      "hbm.desc_arena_base", "refused-other"),
        "desc_arena_bytes_below_record": (lambda v: set_region(v, "desc_arena_bytes", 256),
                                          "hbm.desc_arena_bytes", "refused-other"),
        "desc_arena_bytes_wraps": (lambda v: set_region(v, "desc_arena_bytes", U64 - 4095),
                                   "hbm.desc_arena_bytes", "refused-other"),
        "host_max_chunk_zero": (lambda v: set_region(v, "host_max_chunk", 0),
                                "hbm.host_max_chunk", "refused-other"),
        "host_max_chunk_past_size": (lambda v: set_region(v, "host_max_chunk", S(v) + 1),
                                     "hbm.host_max_chunk", "refused-other"),
        "objs_total_zero": (lambda v: set_u32(set_u32(v, OFF_OBJS_LOADED, 0), OFF_OBJS_TOTAL, 0),
                            "objs_total", "accepted"),
        "objs_loaded_above_total": (lambda v: set_u32(v, OFF_OBJS_LOADED, 0xFFFFFFFF),
                                    "objs_loaded", "refused-other"),
        "bytes_loaded_past_size": (lambda v: set_u64(v, OFF_BYTES_LOADED, U64),
                                   "bytes_loaded", "accepted"),
        "manifest_path_no_nul": (no_nul_path, "manifest_path", "accepted"),
        "file_longer_than_record": (lambda v: v + b"\0", "longer than the 512-byte record",
                                    "accepted"),
    }


CASES = _cases()


@pytest.mark.parametrize("name", sorted(CASES))
def test_corrupt_field_refused(env, valid, name):
    mutate, needle, old_outcome = CASES[name]
    p = write(env, name, mutate(valid))
    rc, so, se = run(env["new"], "check", p, FIXTURE)
    assert rc == 1, (name, rc, so, se)
    assert so.startswith("REFUSE"), so
    assert needle in se, (name, se)
    if needle != "longer than the 512-byte record":
        assert "out of range" in se, se
    if env["old"] is None:
        return
    orc, oso, ose = run(env["old"], "check", p, FIXTURE)
    got = "accepted" if orc == 0 else "refused-other"
    assert got == old_outcome, (name, orc, oso, ose)
    assert "out of range" not in oso + ose
    print("TEETH %-32s old=%-13s new=REFUSED (%s)" % (name, got, se.strip()))
