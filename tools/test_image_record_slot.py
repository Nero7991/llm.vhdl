"""The 512-byte image record at desc_arena_base + desc_arena_bytes - 512 (2026-12-05).

TP phase 3 die 1 (600 A jobs) was packed with desc_arena_bytes = align_up(600 * 512, 4096)
= 307,200, exactly the descriptors: fk33_imgfp.record_addr refused (NoRecordSlot) and
hw/jc/host/jc_side_image.py asserted, so the die could get no side.json and pl_open could
read no record.  Every earlier image (311, 587, 599, 607, 612 jobs) had a slot only because
page rounding happened to leave >= 512 B.  hbm_map.desc_arena_need now reserves the record
and check_arenas FAILs a manifest that does not.

These tests run the CONSUMERS (record_addr, jc_side_image's assert and the script itself)
on what the PRODUCER (hbm_map.desc_arena / derive_region_block's sizing) reserves, for every
TP manifest shape and for every job count up to 1024.  On the sizing before the fix
(git-archive snapshot of 625dd37a) test_record_slot_for_every_job_count and
test_record_slot_for_every_tp_shape fail at 600 jobs (and every multiple of 8).
See docs/debugging/2026-12-05_tp3-die1-no-image-record-slot.md."""
import json
import os
import re
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(REPO, "hw", "fk33", "host"))
import hbm_map as HM                     # noqa: E402
import fk33_imgfp as IMGFP               # noqa: E402

MODELS = "/mnt/storage/llama-models"
# Every TP manifest shape produced so far: (image, A jobs).  Phase 1 (TP_EMU) die A / die B,
# phase 3 die 0 / die 1; plus the PP 27B dies and the 9B token for the same rule.
TP_SHAPES = [("tp2-card0", 612), ("tp2-card1", 587), ("tp3-die0", 599), ("tp3-die1", 600),
             ("pp27b", 607), ("9b", 311)]
X_BASE = 0x1FFB04000          # any page-aligned host floor; the sizing does not depend on it


def _hbm_for(jobs):
    """The hbm block the producer writes for `jobs` descriptors (desc_arena is what
    derive_region_block and pack_model_fk33's KV-ceiling search both call)."""
    da, base = HM.desc_arena(jobs, None, "allocate-below-host", X_BASE, strict=True)
    return dict(desc_arena_base=base, desc_arena_bytes=da[0].nbytes,
                desc_arena_jobs=jobs, desc_arena_stride=HM.DESC_STRIDE)


def _side_assert(hbm):
    """jc_side_image.py's assert, on the token.arena gen_layer_program writes (jobs x stride)."""
    return hbm["desc_arena_jobs"] * hbm["desc_arena_stride"] <= \
        hbm["desc_arena_bytes"] - IMGFP.RECORD_BYTES


def test_the_three_record_sizes_agree():
    assert HM.IMAGE_RECORD_BYTES == IMGFP.RECORD_BYTES == 512
    hdr = open(os.path.join(REPO, "server", "fk33_imglock.h")).read()
    assert int(re.search(r"#define FK33_IMGLOCK_BYTES\s+(\d+)u", hdr).group(1)) == 512


@pytest.mark.parametrize("name,jobs", TP_SHAPES)
def test_record_slot_for_every_tp_shape(name, jobs):
    hbm = _hbm_for(jobs)
    addr = IMGFP.record_addr(dict(hbm=hbm))          # raises NoRecordSlot on the old sizing
    assert addr >= hbm["desc_arena_base"] + jobs * hbm["desc_arena_stride"]
    assert addr + IMGFP.RECORD_BYTES == hbm["desc_arena_base"] + hbm["desc_arena_bytes"]
    assert _side_assert(hbm)
    assert HM.record_slot_fail(hbm) is None


def test_record_slot_for_every_job_count():
    bad = []
    for jobs in range(1, 1025):
        hbm = _hbm_for(jobs)
        try:
            IMGFP.record_addr(dict(hbm=hbm))
        except IMGFP.NoRecordSlot:
            bad.append(jobs)
            continue
        if not _side_assert(hbm) or hbm["desc_arena_bytes"] % HM.PAGE:
            bad.append(jobs)
    assert bad == [], "no record slot at %d job counts, first %s" % (len(bad), bad[:8])


def test_reservation_is_minimal():
    """The record costs a page only where the descriptors fill their last page exactly."""
    for jobs in (311, 587, 599, 600, 607, 612):
        old = HM.align_up(jobs * HM.DESC_STRIDE, HM.PAGE)
        new = HM.desc_arena_need(jobs)
        assert new == (old + HM.PAGE if (jobs * HM.DESC_STRIDE) % HM.PAGE == 0 else old)
    assert HM.desc_arena_need(600) == 311296 and HM.desc_arena_need(599) == 307200


def _old_die1_hbm():
    # MEASURED, /mnt/storage/llama-models/qwen38-27b-tp3-die1-emb/manifest.json (pre-fix)
    return dict(desc_arena_base=0x1FF9B9000, desc_arena_bytes=307200,
                desc_arena_jobs=600, desc_arena_stride=512)


def test_check_arenas_refuses_no_record_slot():
    hbm = _old_die1_hbm()
    with pytest.raises(IMGFP.NoRecordSlot):
        IMGFP.record_addr(dict(hbm=hbm))
    fails, _ = HM.check_arenas(dict(files=[], hbm=hbm))
    assert any("NO IMAGE RECORD SLOT" in f for f in fails), fails
    # control: one more page, and the same check is quiet
    ok = dict(hbm, desc_arena_bytes=307200 + HM.PAGE)
    assert not [f for f in HM.check_arenas(dict(files=[], hbm=ok))[0]
                if "RECORD SLOT" in f]
    # exactly 512 B over (die 0's 599 jobs in 307,200 B) is a slot
    assert HM.record_slot_fail(dict(hbm, desc_arena_jobs=599)) is None


# ------------------------------------------- the real manifests, through the real script

def _real(name):
    p = os.path.join(MODELS, name, "manifest.json")
    if not os.path.exists(p):
        pytest.skip("%s not on this machine" % p)
    return p


REAL_OK = ["qwen38-27b-tp2-ownpc-card0-b0-32-emb", "qwen38-27b-tp2-ownpc-card1-b33-63",
           "qwen38-27b-tp3-die0-r2", "qwen38-27b-tp3-die1-r2",
           "qwen38-27b-tp3-die0-emb-r2", "qwen38-27b-tp3-die1-emb-r2"]


def _run_side(man, tmp_path):
    mani = json.load(open(man))
    h = mani["hbm"]
    with open(tmp_path / "token.arena", "wb") as f:   # gen_layer_program's size: jobs x stride
        f.truncate(int(h["desc_arena_jobs"]) * int(h["desc_arena_stride"]))
    return subprocess.run([sys.executable, os.path.join(REPO, "hw/jc/host/jc_side_image.py"),
                           man, str(tmp_path)], capture_output=True, text=True, timeout=600)


@pytest.mark.parametrize("name", REAL_OK)
def test_real_tp_manifest_has_a_record_slot(name, tmp_path):
    man = _real(name)
    mani = json.load(open(man))
    IMGFP.record_addr(mani)
    assert HM.record_slot_fail(mani["hbm"]) is None
    r = _run_side(man, tmp_path)
    assert r.returncode == 0, r.stderr[-2000:]
    assert len(re.findall(r"^SIDE_OK ", r.stdout, re.M)) == 2, r.stdout


def test_old_tp3_die1_image_is_refused(tmp_path):
    """The pre-fix die 1 image: the consumers refuse it, and so does check_arenas now."""
    man = _real("qwen38-27b-tp3-die1-emb")
    mani = json.load(open(man))
    with pytest.raises(IMGFP.NoRecordSlot):
        IMGFP.record_addr(mani)
    assert HM.record_slot_fail(mani["hbm"])
    r = _run_side(man, tmp_path)
    assert r.returncode != 0 and not re.search(r"^SIDE_OK ", r.stdout, re.M)
