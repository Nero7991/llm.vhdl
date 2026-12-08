"""Every synchroniser first stage in the JC link cells takes ONE register (or one input port), never
combinational logic.  report_cdc refuses that as CDC-10 (combinational logic before a synchroniser),
but only after a ~5 h card build: jccard_tp3f (2026-12-06) routed and then failed on nine CDC-10 rows
at rtl/jc_tp_top.vhd's i_rpb1 / i_pma1, whose inputs ORed aclk registers with the unclocked
gtg_locked.  This reads the RTL instead, in seconds.

A first stage is an ASYNC_REG signal assigned from something that is not itself ASYNC_REG, in either
form the cells use: `x1 <= src;` or the shift form `x <= x(0) & src;`.  `src` must be a bare name
(an optional index allowed) that is an input port or is assigned only inside a rising_edge process.
"""
import re
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]
CELLS = ["rtl/jc_tp_top.vhd", "rtl/jc_tok_top.vhd", "rtl/tp_card_link.vhd", "rtl/tp_rx_diag.vhd"]
# sources that are registers inside a sub-instance (a port map hides that from this parse); each is
# checked below against the file that registers it
REGISTERED_IN = {"rtl/jc_tok_top.vhd": {"link_ctrl": ("rtl/tok_loop_regs.vhd", r"c\.link_ctrl\s*<=")}}


def _strip_comments(s):
    return re.sub(r"--[^\n]*", "", s)


def _async_regs(s):
    out = set()
    for m in re.finditer(r"attribute\s+ASYNC_REG\s+of\s+([\w\s,]+?)\s*:\s*signal\s+is", s, re.I):
        out.update(n.strip().lower() for n in m.group(1).split(","))
    return out


def _in_ports(s):
    # `a, b : in ...` declares both (rtl/tp_card_link.vhd's `clk, rst : in std_logic`)
    out = set()
    for m in re.finditer(r"^\s*(\w+(?:\s*,\s*\w+)*)\s*:\s*in\s", s, re.I | re.M):
        out.update(n.strip().lower() for n in m.group(1).split(","))
    return out


def _processes(s):
    return re.findall(r"process\b(.*?)end\s+process", s, re.I | re.S)


def _clocked_assigned(s):
    clocked, comb = set(), set()
    for body in _processes(s):
        names = {m.group(1).lower() for m in re.finditer(r"(\w+)\s*(?:\([^;\n]*?\))?\s*<=", body)}
        (clocked if re.search(r"rising_edge", body, re.I) else comb).update(names)
    # concurrent assignments: everything outside processes
    outside = re.sub(r"process\b.*?end\s+process", "", s, flags=re.I | re.S)
    for m in re.finditer(r"^\s*(\w+)\s*(?:\([^;\n]*?\))?\s*<=", outside, re.M):
        comb.add(m.group(1).lower())
    return clocked - comb


def first_stage_violations(text, extra_regs=()):
    s = _strip_comments(text)
    ar = _async_regs(s)
    ports = _in_ports(s)
    regs = _clocked_assigned(s) | set(extra_regs)
    bad, seen = [], []
    for body in _processes(s):
        for m in re.finditer(r"\b(\w+)\s*<=\s*([^;]+);", body):
            dst, rhs = m.group(1).lower(), m.group(2).strip()
            if dst not in ar:
                continue
            # shift form: x <= x(0) & src  -> src is the last operand
            ops = [o.strip() for o in rhs.split("&")]
            if len(ops) > 1 and ops[0].lower().startswith(dst):
                rhs = ops[-1]
            mm = re.fullmatch(r"(\w+)(\s*\([^()]*\))?", rhs)
            src = mm.group(1).lower() if mm else None
            if src in ar:
                continue  # a later stage
            seen.append(dst)
            if src is None:
                bad.append((dst, rhs))
            elif src not in ports and src not in regs:
                bad.append((dst, rhs))
    return bad, seen


@pytest.mark.parametrize("cell", CELLS)
def test_first_stages_take_one_register(cell):
    ext = REGISTERED_IN.get(cell, {})
    for name, (f, pat) in ext.items():
        body = [b for b in _processes(_strip_comments((ROOT / f).read_text())) if re.search(pat, b)]
        assert body and all(re.search(r"rising_edge", b, re.I) for b in body), (name, f)
    bad, seen = first_stage_violations((ROOT / cell).read_text(), ext.keys())
    assert seen, "found no synchroniser first stage: the parse is broken"
    assert bad == []


def test_tp_top_names_the_expected_first_stages():
    _, seen = first_stage_violations((ROOT / "rtl/jc_tp_top.vhd").read_text())
    for n in ("i_rpb1", "i_pma1", "i_lck1", "s_lck", "tpol_s", "ana_s1"):
        assert n in seen


def test_tp3h_diag_first_stages_are_named():
    # jccard_tp3h: the RX diagnostics' Gray copy, the rxbufstatus synchroniser and the lock flags
    _, seen = first_stage_violations((ROOT / "rtl/tp_rx_diag.vhd").read_text())
    for n in ("dg1", "rb_s", "lk_s1"):
        assert n in seen
    _, seen = first_stage_violations((ROOT / "rtl/tp_card_link.vhd").read_text())
    for n in ("ut_rst_s", "ur_rst_s", "s_t", "s_r", "s_o"):
        assert n in seen


def test_teeth_diag_gray_copy_from_logic_is_refused():
    # the mutant the Gray crossing must not be: dg1 taking the binary counters through logic
    t = (ROOT / "rtl/tp_rx_diag.vhd").read_text()
    mut = t.replace("      dg1 <= ug;", "      dg1 <= ug xor (ug'range => urst);", 1)
    assert mut != t
    bad, _ = first_stage_violations(mut)
    assert [d for d, _ in bad] == ["dg1"]


def test_teeth_tp3f_text_is_refused():
    # the RTL jccard_tp3f was built from (tp1 5c7fb72f): the parse must refuse i_rpb1 and i_pma1
    old = subprocess.run(["git", "show", "5c7fb72f:rtl/jc_tp_top.vhd"], cwd=ROOT,
                         capture_output=True, text=True, check=True).stdout
    bad, _ = first_stage_violations(old)
    assert sorted(d for d, _ in bad) == ["i_pma1", "i_rpb1"]


def test_teeth_inline_logic_is_refused():
    txt = """
    entity e is port ( clk : in std_logic; a : in std_logic; b : in std_logic ); end;
    architecture r of e is
      signal x1, x2 : std_logic;
      attribute ASYNC_REG of x1, x2 : signal is "TRUE";
    begin
      process(clk) is begin if rising_edge(clk) then x1 <= a or b; x2 <= x1; end if; end process;
    end;"""
    bad, _ = first_stage_violations(txt)
    assert [d for d, _ in bad] == ["x1"]
