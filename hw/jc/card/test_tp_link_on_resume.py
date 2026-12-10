"""build_card.tcl jcc_tp_link_on: a resume reads the ORIGINAL build's -bdstamp, not the
fresh tree's committed jc_card_bd.tcl (jccard_x2b resume, 2026-12-10: TP_LINK_ON 0 on a
TP-link checkpoint, refused by the single-link exception audit)."""
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
BUILD = os.path.join(HERE, "build_card.tcl")


def _proc_text():
    src = open(BUILD).read()
    m = re.search(r"^proc jcc_tp_link_on \{\} \{\n.*?^\}\n", src, re.S | re.M)
    assert m, "jcc_tp_link_on not found in build_card.tcl"
    return m.group(0)


def _run(tmp_path, resume, here_on, stamp_on):
    here = tmp_path / "here"
    here.mkdir()
    line = lambda on: "#     env  JC_TP_LINK        = %s\n" % ("1" if on else "(unset)")
    (here / "jc_card_bd.tcl").write_text("# GENSTAMP\n" + line(here_on))
    stamp = tmp_path / "stamp_bd.tcl"
    stamp.write_text("# GENSTAMP\n" + line(stamp_on))
    script = ("set ::here {%s}\nset ::resume {%s}\nset ::bdstamp {%s}\n%s"
              "puts [jcc_tp_link_on]\n") % (here, "x.dcp" if resume else "", stamp if resume else "",
                                            _proc_text())
    r = subprocess.run(["tclsh"], input=script, capture_output=True, text=True)
    assert r.stderr == "", r.stderr
    return int(r.stdout.strip())


def test_resume_reads_the_stamp(tmp_path):
    # the jccard_x2b case: committed BD has no TP link, the build's stamp does
    assert _run(tmp_path, resume=True, here_on=False, stamp_on=True) == 1


def test_resume_stamp_off_wins_over_here(tmp_path):
    assert _run(tmp_path, resume=True, here_on=True, stamp_on=False) == 0


def test_full_flow_reads_here(tmp_path):
    (tmp_path / "a").mkdir(); (tmp_path / "b").mkdir()
    assert _run(tmp_path / "a", resume=False, here_on=True, stamp_on=False) == 1
    assert _run(tmp_path / "b", resume=False, here_on=False, stamp_on=True) == 0
