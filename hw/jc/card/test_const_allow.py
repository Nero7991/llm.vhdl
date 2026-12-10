"""jccard_const_allow.tcl: every jccard2 constant input bit is allowed, and nothing else."""
import os
import subprocess
import re

HERE = os.path.dirname(os.path.abspath(__file__))
ALLOW = os.path.join(HERE, "jccard_const_allow.tcl")
CAPTURE = os.path.join(HERE, "results", "jccard2_netlist_const_2026-10-07.txt")


def _check(pins):
    """pins: [(pin, type)] -> [0/1] via tclsh."""
    script = "source {%s}\n" % ALLOW + "".join(
        "puts [jcc_const_allowed {%s} %s]\n" % (p, t) for p, t in pins)
    r = subprocess.run(["tclsh"], input=script, capture_output=True, text=True, check=True)
    return [int(x) for x in r.stdout.split()]


def _captured():
    out = []
    with open(CAPTURE) as f:
        for line in f:
            body = line.split(None, 1)[1].strip()
            pin, typ = body.rsplit(":", 1)
            out.append((pin, typ))
    return out


def test_all_729_captured_bits_are_allowed():
    pins = _captured()
    assert len(pins) == 729
    assert _check(pins) == [1] * 729


def test_other_bits_polarity_ports_and_cells_are_refused():
    cases = [
        ("u_bd/jcc_i/eng/job_index[8]", "GROUND"),      # job counter uses bits 0..8
        ("u_bd/jcc_i/bcgrant/b_awlen[0]", "GROUND"),    # wrong polarity (entry is POWER)
        ("u_bd/jcc_i/card/hw_data[0]", "GROUND"),       # port not on the list
        ("u_bd/jcc_i/card/m_rdata", "GROUND"),          # vector entry must not match a scalar
        ("u_bd/jcc_i/fk33_seam_0/f_unit_stub[0]", "GROUND"),  # scalar entry, indexed pin
        ("u_bd/jcc_i/ctl/m_axi_rdata[0]", "GROUND"),    # cell with no entries
    ]
    assert _check(cases) == [0] * len(cases)


def test_kv_write_address_beat_alignment_bits_are_allowed():
    # jccard9 (2026-10-10): attn_kv_axi aligns every KV write burst to a 32-byte beat, so
    # c_awaddr[4:0] is 0 by construction; bit 5 is a real address bit and must still refuse.
    ok = [("u_bd/jcc_i/bcgrant/c_awaddr[%d]" % b, "GROUND") for b in range(5)]
    assert _check(ok) == [1] * 5
    bad = [("u_bd/jcc_i/bcgrant/c_awaddr[5]", "GROUND"),
           ("u_bd/jcc_i/bcgrant/c_awaddr[0]", "POWER"),
           ("u_bd/jcc_i/bcgrant/c0_araddr[0]", "GROUND")]
    assert _check(bad) == [0] * 3


def test_tok_seam_response_bits_are_allowed_and_nothing_near_them():
    # jccard_loop1 (2026-11-11): fk33_seam drives s_axi_bresp/rresp "00" (fk33_seam.vhd:763,771),
    # so tok/m_seam_{b,r}resp[1:0] are GROUND by design. Only those bits, only GROUND.
    ok = [("u_bd/jcc_i/tok/m_seam_%s[%d]" % (p, b), "GROUND") for p in ("bresp", "rresp") for b in (0, 1)]
    assert _check(ok) == [1] * 4
    bad = [("u_bd/jcc_i/tok/m_seam_bresp[2]", "GROUND"),
           ("u_bd/jcc_i/tok/m_seam_bresp[0]", "POWER"),
           ("u_bd/jcc_i/tok/m_seam_rresp", "GROUND"),
           ("u_bd/jcc_i/tok/m_hbm_rresp[0]", "GROUND"),
           ("u_bd/jcc_i/tok/m_seam_rdata[0]", "GROUND"),
           ("u_bd/jcc_i/fk33_seam_0/m_seam_bresp[0]", "GROUND")]
    assert _check(bad) == [0] * len(bad)


def test_tp_card_narrows_job_index_to_bits_10_up():
    # 2026-12-05: the TP card binds A_N_JOBS 612, so job_index bit 9 carries the count; under
    # jcc_const_allow_tp bit 9 grounded is refused and 10..31 stay allowed.  Without the call,
    # bit 9 is allowed (the levers-off reason, 311 < 512): the attribution control.
    pins = [("u_bd/jcc_i/eng/job_index[%d]" % b, "GROUND") for b in (8, 9, 10, 31)]
    assert _check(pins) == [0, 1, 1, 1]
    script = "source {%s}\njcc_const_allow_tp\n" % ALLOW + "".join(
        "puts [jcc_const_allowed {%s} %s]\n" % (p, t) for p, t in pins)
    r = subprocess.run(["tclsh"], input=script, capture_output=True, text=True, check=True)
    assert [int(x) for x in r.stdout.split()] == [0, 0, 1, 1]
    # every other captured bit is still allowed after narrowing
    other = [p for p in _captured() if "/eng/job_index" not in p[0]]
    script = "source {%s}\njcc_const_allow_tp\n" % ALLOW + "".join(
        "puts [jcc_const_allowed {%s} %s]\n" % (p, t) for p, t in other)
    r = subprocess.run(["tclsh"], input=script, capture_output=True, text=True, check=True)
    assert [int(x) for x in r.stdout.split()] == [1] * len(other)


TP3B = os.path.join(HERE, "testdata", "jccard_tp3b_netlist_const.txt")


def _tplink(pins, call=True):
    script = "source {%s}\n" % ALLOW + ("jcc_const_allow_tplink\n" if call else "") + "".join(
        "puts [jcc_const_allowed {%s} %s]\n" % (p, t) for p, t in pins)
    r = subprocess.run(["tclsh"], input=script, capture_output=True, text=True, check=True)
    return [int(x) for x in r.stdout.split()]


def test_tplink_allows_exactly_jccard_tp3b_measured_constants():
    # MEASURED: jccard_tp3b's synthesized netlist refused these 90 inputs (JCCARD_NETLIST_CONST).
    rows = [l.strip().rsplit(":", 1) for l in open(TP3B) if l.strip()]
    assert len(rows) == 90
    assert _tplink(rows) == [1] * 90
    # attribution control: without jcc_const_allow_tplink every one of them is refused
    assert _tplink(rows, call=False) == [0] * 90


def test_tplink_refuses_near_misses():
    bad = [("u_bd/jcc_i/card/tpl_rxm_wa[10]", "GROUND"),        # bit 10 carries 1024..1279
           ("u_bd/jcc_i/card/tpl_ax_rx_key[24]", "GROUND"),     # inside KEY_W
           ("u_bd/jcc_i/card/tpl_ax_rx_key[31]", "POWER"),      # wrong polarity
           ("u_bd/jcc_i/tok/s_axis_rx_tdata[64]", "GROUND"),    # outside the port
           ("u_bd/jcc_i/tok/s_axis_rx_tvalid", "POWER"),
           ("u_bd/jcc_i/card/tpl_rxm_we", "GROUND"),            # a live tpl port
           ("u_bd/jcc_i/tok/m_seam_rdata[0]", "GROUND")]
    assert _tplink(bad) == [0] * len(bad)


def test_tplink_is_called_only_under_the_tp_link_stamp():
    t = open(os.path.join(HERE, "build_card.tcl")).read()
    m = re.search(r"if \{\[regexp -line \{\^#\\s\+env\\s\+JC_TP_LINK\\s\*=\\s\*1\$\} \$_cabt\]\} \{\n  jcc_const_allow_tplink\n", t)
    assert m, "jcc_const_allow_tplink must be called only under the JC_TP_LINK=1 GENSTAMP line"
    assert t.count("jcc_const_allow_tplink") == 1



def _tcl(script, check=True):
    return subprocess.run(["tclsh"], input=script, capture_output=True, text=True, check=check)


def test_xgaddr_allow_only_bits_14_15_and_only_when_called():
    # 2026-12-10 (jccard_x2): eng/d_x_gaddr[14..15] GROUND allowed by jcc_const_allow_xgaddr only
    pins = [("u_bd/jcc_i/eng/d_x_gaddr[%d]" % b, t) for b in (13, 14, 15) for t in ("GROUND", "POWER")]
    for call in (False, True):
        script = "source {%s}\n" % ALLOW + ("jcc_const_allow_xgaddr\n" if call else "") + "".join(
            "puts [jcc_const_allowed {%s} %s]\n" % p for p in pins)
        got = _tcl(script).stdout.split()
        want = ["0"] * 6 if not call else ["0", "0", "1", "0", "1", "0"]
        assert got == want, (call, got)


def test_xgaddr_allow_refuses_a_second_call_and_is_called_under_tp_link():
    r = _tcl("source {%s}\njcc_const_allow_xgaddr\njcc_const_allow_xgaddr\n" % ALLOW, check=False)
    assert "already on the list" in r.stderr  # tclsh on stdin reports the error but exits 0
    t = open(os.path.join(os.path.dirname(ALLOW), "build_card.tcl")).read()
    i, j = t.index("  jcc_const_allow_tplink\n"), t.index("  jcc_const_allow_xgaddr\n")
    assert 0 < j - i < 300
