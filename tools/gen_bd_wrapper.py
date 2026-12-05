#!/usr/bin/env python3
"""Emit a BLOCK-DESIGN-LEGAL wrapper around an entity the IP packager refuses.

WHY THIS EXISTS.  `compose4_top --wire --mem` is the design the card needs, and
`sim/check_bd_ports.py` refuses **35** of its 1,310 ports:

    22  [IP_Flow 19-734]  `integer` / `natural` are not port types
    13  [IP_Flow 19-627]  a port width may not call a function (`clog2`)

Neither is reachable by any bench -- they are packager rules, not language
rules, so the RTL elaborates, simulates and passes every row while the block
design cannot instantiate it. The measured cost of finding that out the other
way is a `--bd-only` build: 3 minutes and 3.4 GB, and nothing schedules it.

WHAT IT DOES NOT DO.  It does not change the design. It emits a wrapper whose
ports are the same signals in legal types, and converts at the boundary. A
wrapper is the right tool BECAUSE the offending ports are mostly internal seams
that a real card top will terminate rather than export -- rewriting 22 entity
ports across B, C and D to please a packager would be changing verified RTL for
a tooling constraint.

THE TWO CONVERSIONS.

  `integer range 0 to N-1`   ->  std_logic_vector(W-1 downto 0), W = clog2(N)
      out: std_logic_vector(to_unsigned(inner, W))
      in : to_integer(unsigned(outer))
      W is computed HERE and emitted as a LITERAL, because a width that calls
      a function is the very thing 19-627 refuses.

  `unsigned(clog2(X)-1 downto 0)`  ->  unsigned(K-1 downto 0), K = clog2(X)
      No conversion: the type is already accepted (MEASURED -- 19-734's
      wording says otherwise and is wrong; see check_bd_ports.py:68). Only the
      function call in the WIDTH has to go, so the width is evaluated here.

`clog2` is evaluated the way `rtl/util_pkg.vhd` defines it: the smallest n with
2**n >= x, and 0 for x <= 1.
"""

import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(REPO, "sim"))
import check_bd_ports as C


def clog2(x):
    """rtl/util_pkg.vhd's clog2: smallest n with 2**n >= x, 0 for x <= 1."""
    if x <= 1:
        return 0
    n = 0
    while (1 << n) < x:
        n += 1
    return n


SAFE = re.compile(r"^[0-9\s()+\-*/]+$")

# Textual substitutions for names a port range mentions that this tool cannot
# evaluate: package constants and functions of a generic.  DELIBERATELY
# EXPLICIT and supplied on the command line, never inferred, because a wrong
# width here is a silently wrong wrapper rather than an error -- and the
# project has a recorded case of a generic that had to agree with a derived
# value being pinned two-sided for exactly this reason.
#
# Get the values FROM THE VHDL, not from a comment.  A three-line GHDL probe
# reporting `NREGION` and `region_max(mk_shape(MODEL, NCARDS))` is the source;
# MEASURED 2026-09-07 they are 14 and 12288.
CONSTS = {}


def const_eval(expr):
    """Evaluate a width expression that contains only literals and clog2().

    Returns None if anything else appears.  Deliberately NOT a general
    evaluator: a width that depends on a generic must stay symbolic, and one
    that calls something other than clog2 is not understood and must be
    reported rather than guessed at.
    """
    e = expr.strip()
    # Apply the caller's explicit substitutions first, longest name first so
    # that `region_max(RG_SHAPE)` is consumed before any shorter overlapping
    # key could bite into it.
    for k in sorted(CONSTS, key=len, reverse=True):
        e = e.replace(k, str(CONSTS[k]))
    # Fold innermost parenthesised ARITHMETIC first.  Without this,
    # `clog2(2*(256)*(16))` never matches a clog2 pattern that forbids nested
    # parentheses, and the port is reported unhandled -- which is what the
    # first draft did on all 11 of C's ports.
    for _ in range(16):
        # The negative lookbehind is load-bearing: without it this folder
        # eats the FUNCTION'S OWN parentheses -- `clog2(2*256*16)` becomes
        # `clog28192` -- and the clog2 pass then matches nothing, so every
        # port is reported unhandled for a reason that looks like the
        # opposite of the one that applies.
        m = re.search(r"(?<![A-Za-z_0-9])\(\s*([0-9][0-9\s+\-*/]*)\s*\)", e)
        if not m:
            break
        try:
            e = e[:m.start()] + str(int(eval(m.group(1),
                                             {"__builtins__": {}}, {}))) + e[m.end():]
        except Exception:
            return None
    # then resolve clog2(...) calls, whose arguments are now literal
    for _ in range(8):
        m = re.search(r"clog2\s*\(([^()]*)\)", e)
        if not m:
            break
        inner = m.group(1)
        if not SAFE.match(inner):
            return None
        try:
            v = clog2(int(eval(inner, {"__builtins__": {}}, {})))
        except Exception:
            return None
        e = e[:m.start()] + str(v) + e[m.end():]
    if "(" in e and not SAFE.match(e):
        return None
    if not SAFE.match(e):
        return None
    try:
        return int(eval(e, {"__builtins__": {}}, {}))
    except Exception:
        return None


INT_RANGE = re.compile(
    r"^(integer|natural|positive)\s+range\s+(.+?)\s+to\s+(.+)$", re.I)


def classify(typ):
    """Return (kind, info) for one port type string."""
    t = re.split(r":=", typ.strip().rstrip(";"))[0].strip()
    low = t.lower()

    m = INT_RANGE.match(t)
    if m:
        lo, hi = const_eval(m.group(2)), const_eval(m.group(3))
        if lo is None or hi is None or lo != 0:
            return ("unhandled", t)
        return ("int", (hi + 1, max(1, clog2(hi + 1))))

    if low in ("integer", "natural", "positive"):
        # An unconstrained integer port.  32 bits is the VHDL integer width and
        # is the only defensible choice, but it is a JUDGEMENT and is reported.
        return ("int32", t)

    for v in C.ALLOWED_VECTOR:
        if low.startswith(v) and (len(low) == len(v)
                                  or not low[len(v)].isalnum()):
            rng = t[len(v):].strip()
            if not rng.startswith("("):
                return ("ok", t)
            inner = rng[1:rng.rfind(")")]
            # A LITERAL width passes through.  Anything else must be FOLDED,
            # not passed through: the wrapper declares no generics, so a width
            # naming `STEP_W` is simply undeclared in it.  The first draft only
            # folded widths that CALLED a function and let generic-valued ones
            # through, which produced a wrapper that generated cleanly and then
            # failed elaboration with six `[Synth 8-36] not declared` errors
            # naming signals that look like they should exist.
            if re.fullmatch(r"[-0-9\s+*/()]*(downto|to)[-0-9\s+*/()]*", inner,
                            re.I):
                return ("ok", t)
            m2 = re.match(r"^(.*?)\s+downto\s+(.*)$", inner, re.I)
            if not m2:
                return ("unhandled", t)
            hi, lo = const_eval(m2.group(1)), const_eval(m2.group(2))
            if hi is None or lo is None:
                return ("unhandled", t)
            return ("fold", (v, hi, lo))

    if low in C.ALLOWED_SCALAR:
        return ("ok", t)
    return ("unhandled", t)


def seed_consts_from_generics(path, name):
    """Take NAME := <integer literal> from the entity's generic clause.

    These are the values the wrapper PINS, since it declares no generics of its
    own and instantiates with the defaults unless --generic says otherwise. A
    generic whose default is an expression (VN_W, REGMAX) is deliberately NOT
    guessed; supply it with --const and the tool will say so if you have not.
    """
    src = open(path, errors="replace").read()
    m = re.search(r"\bentity\s+%s\s+is\b(.*?)\bport\s*\("
                  % re.escape(name), src, re.S | re.I)
    if not m:
        return {}
    found = {}
    for gm in re.finditer(r"^\s*([A-Za-z_]\w*)\s*:\s*\w+\s*:=\s*(-?\d+)\s*[;)]",
                          C.strip_comments(m.group(1)), re.M):
        found[gm.group(1)] = int(gm.group(2))
    return found


def parse_entity(path, name):
    src = open(path, errors="replace").read()
    m = re.search(r"\bentity\s+%s\s+is\b(.*?)\bend\s+(entity|%s)\b"
                  % (re.escape(name), re.escape(name)), src, re.S | re.I)
    if not m:
        sys.exit("gen_bd_wrapper: no `entity %s is` in %s" % (name, path))
    body = m.group(1)
    clause = C.strip_comments(C.port_clause("entity x is" + body + "end entity"))
    ports = []
    for line in clause.split(";"):
        line = line.strip()
        if not line:
            continue
        mm = C.PORT_RE.match(line.replace("\n", " "))
        if not mm:
            continue
        for nm in [x.strip() for x in mm.group(1).split(",")]:
            ports.append((nm, mm.group(2).lower(), mm.group(3).strip()))
    return ports


def main():
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True, help="file holding the entity")
    ap.add_argument("--entity", required=True, help="entity to wrap")
    ap.add_argument("--out", required=True)
    ap.add_argument("--wrapper", default="")
    ap.add_argument("--split", action="append", default=[],
                    metavar="N:port,port,...",
                    help="un-flatten each named port into N interfaces. "
                         "A port of total width W becomes N ports of W/N, and "
                         "the leading `<prefix>_` becomes `<prefix><i>_`. "
                         "Vivado's block designer cannot see a flattened "
                         "std_logic_vector as AXI at all, so a master carried "
                         "as one wide vector cannot reach hbm/SAXI_nn. "
                         "The list is EXPLICIT rather than inferred: a width "
                         "being divisible by N does not mean the port is N "
                         "masters (kv_awaddr is 16 bits and is one).")
    ap.add_argument("--generic", action="append", default=[],
                    metavar="NAME=VALUE",
                    help="pin a generic on the wrapped instance. The wrapper "
                         "itself declares NO generics -- that is deliberate, "
                         "because it gives the packager a cell with nothing to "
                         "infer -- so the CONFIGURATION is chosen here and is "
                         "visible in the generated file. VALUE is emitted "
                         "verbatim, so pass VHDL: true, 256, \"block\".")
    ap.add_argument("--const", action="append", default=[],
                    metavar="NAME=VALUE",
                    help="substitute NAME with VALUE in port range "
                         "expressions. Required for any range naming a package "
                         "constant or a function of a generic; the tool "
                         "refuses rather than guessing. e.g. "
                         "--const NREGION=14 "
                         "--const 'region_max(RG_SHAPE)=12288'")
    ap.add_argument("--omit", action="append", default=[], metavar="PORT",
                    help="drop the named INPUT from the wrapper's port list and "
                         "leave the inner instance's port unmapped, so it takes "
                         "its VHDL default.  Only an input with a default can be "
                         "omitted; anything else is refused "
                         "(GEN_BD_WRAPPER_FAIL --omit <p>: ...).  For ports a "
                         "configuration does not use (fk33_llama_top's b_aclk and "
                         "b_bclk with B_CLK_SPLIT false), which the block design "
                         "would otherwise see as unconnected clocks (BD 41-758).")
    ap.add_argument("--omit-out", action="append", default=[], metavar="PORT",
                    help="drop the named OUTPUT from the wrapper's port list and leave the "
                         "inner instance's port unmapped (open).  Only an output can be "
                         "omitted this way (an input is --omit's, with its default).  For "
                         "ports a configuration deliberately does not export "
                         "(fk33_llama_top's TP face without FK33_TP_LINK, plan "
                         "2026-12-05-jc-tp-phase3 Task 7): the caller names each one, so "
                         "an output never stops being exported by accident.")
    a = ap.parse_args()
    wname = a.wrapper or (a.entity + "_bd")
    for kv in a.const:
        if "=" not in kv:
            sys.exit("gen_bd_wrapper: --const wants NAME=VALUE, got %r" % kv)
        k, v = kv.rsplit("=", 1)
        try:
            CONSTS[k.strip()] = int(v)
        except ValueError:
            sys.exit("gen_bd_wrapper: --const %r value is not an integer" % kv)

    # A --generic PIN MUST ALSO DRIVE WIDTH FOLDING, or the wrapper is
    # silently wrong.  Pinning C_KV_BLOCK=32 while folding widths with its
    # default of 4 produces an entity whose port widths do not match the
    # instance behind them -- and nothing errors, because both halves are
    # individually well-formed VHDL.  This is CLAUDE.md's recorded hazard,
    # "a generic that must agree with a derived value is a new way to be
    # silently wrong", arriving in a new place.
    pinned = {}
    for kv in a.generic:
        if "=" in kv:
            k, v = kv.split("=", 1)
            try:
                pinned[k.strip()] = int(v.strip())
            except ValueError:
                pass          # booleans and strings cannot appear in a width
    CONSTS.update(pinned)
    if pinned:
        print("BD_WRAPPER folding widths with the PINNED values: %s"
              % ", ".join("%s=%d" % (k, pinned[k]) for k in sorted(pinned)))

    seeded = seed_consts_from_generics(a.src, a.entity)
    for k, v in seeded.items():
        CONSTS.setdefault(k, v)   # --const wins over a seeded default
    if seeded:
        print("BD_WRAPPER pinned generics from the entity's own defaults: %s"
              % ", ".join("%s=%d" % (k, seeded[k]) for k in sorted(seeded)))
    split = {}
    for spec in a.split:
        if ":" not in spec:
            sys.exit("gen_bd_wrapper: --split wants N:port,port,..., got %r" % spec)
        n_s, plist = spec.split(":", 1)
        try:
            n = int(n_s)
        except ValueError:
            sys.exit("gen_bd_wrapper: --split count %r is not an integer" % n_s)
        if n < 2:
            sys.exit("gen_bd_wrapper: --split N must be >= 2")
        for nm in plist.split(","):
            nm = nm.strip()
            if nm:
                split[nm] = n

    ports = parse_entity(a.src, a.entity)
    # --omit (plan 2026-11-23-b-lanes-nwide Task 16, R34): refused unless the port
    # is an INPUT whose declaration carries a default, because an unmapped input
    # without one is an elaboration error, and an unmapped output is a signal the
    # wrapper silently stops exporting.
    omit = []
    pdict = dict((nm, (d, typ)) for nm, d, typ in ports)
    for nm in a.omit:
        nm = nm.strip()
        if nm not in pdict:
            sys.exit("GEN_BD_WRAPPER_FAIL --omit %s: no such port on %s" % (nm, a.entity))
        d, typ = pdict[nm]
        if d != "in":
            sys.exit("GEN_BD_WRAPPER_FAIL --omit %s: it is an %s port, not an input"
                     % (nm, d))
        if ":=" not in typ:
            sys.exit("GEN_BD_WRAPPER_FAIL --omit %s: no default" % nm)
        if nm in split:
            sys.exit("GEN_BD_WRAPPER_FAIL --omit %s: it is also named by --split" % nm)
        if nm in omit:
            continue
        omit.append(nm)
    if omit:
        print("BD_WRAPPER omitted input(s), left to their defaults: %s" % ", ".join(omit))
    omit_out = []
    for nm in a.omit_out:
        nm = nm.strip()
        if nm not in pdict:
            sys.exit("GEN_BD_WRAPPER_FAIL --omit-out %s: no such port on %s" % (nm, a.entity))
        if pdict[nm][0] != "out":
            sys.exit("GEN_BD_WRAPPER_FAIL --omit-out %s: it is an %s port, not an output"
                     % (nm, pdict[nm][0]))
        if nm in split:
            sys.exit("GEN_BD_WRAPPER_FAIL --omit-out %s: it is also named by --split" % nm)
        if nm not in omit_out:
            omit_out.append(nm)
    if omit_out:
        print("BD_WRAPPER omitted output(s), left open: %s" % ", ".join(omit_out))
    omit = omit + omit_out
    unknown = set(split) - set(p[0] for p in ports)
    if unknown:
        sys.exit("gen_bd_wrapper: --split names port(s) this entity does not "
                 "have: %s" % ", ".join(sorted(unknown)))
    decls, maps, sigs, pre_asg, post = [], [], [], [], []
    n_int = n_fold = n_ok = 0
    unhandled = []

    n_split = 0
    for nm, direction, typ in ports:
        if nm in omit:
            continue
        kind, info = classify(typ)

        if nm in split:
            n = split[nm]
            if kind not in ("ok", "fold"):
                sys.exit("gen_bd_wrapper: cannot split %s, whose type %r is "
                         "not a plain vector" % (nm, typ))
            if kind == "fold":
                v, hi, lo = info
                tot = hi - lo + 1
            else:
                mrng = re.search(r"\((.*?)\s+downto\s+(.*?)\)", info)
                if not mrng:
                    # a scalar cannot be split
                    sys.exit("gen_bd_wrapper: cannot split %s: %r is not a "
                             "vector" % (nm, info))
                v = info.split("(")[0].strip()
                hi = const_eval(mrng.group(1)); lo = const_eval(mrng.group(2))
                if hi is None or lo is None:
                    sys.exit("gen_bd_wrapper: cannot fold %s's width to split "
                             "it: %r" % (nm, info))
                tot = hi - lo + 1
            if tot % n:
                sys.exit("gen_bd_wrapper: %s is %d bits, which %d does not "
                         "divide -- so it is not %d equal interfaces and this "
                         "tool will not guess how to cut it"
                         % (nm, tot, n, n))
            each = tot // n
            # `kv_araddr` -> `kv0_araddr`: the index goes on the PREFIX, which
            # is what makes each slice look like its own interface to the
            # block designer.
            if "_" not in nm:
                sys.exit("gen_bd_wrapper: cannot index %s, it has no `_` to "
                         "split the prefix on" % nm)
            pre, rest = nm.split("_", 1)
            sig = "w_" + nm
            sigs.append("  signal %-22s : %s(%d downto 0);" % (sig, v, tot - 1))
            for i in range(n):
                sub = "%s%d_%s" % (pre, i, rest)
                if each == 1:
                    decls.append("    %-24s : %-6s std_logic" % (sub, direction))
                else:
                    decls.append("    %-24s : %-6s %s(%d downto 0)"
                                 % (sub, direction, v, each - 1))
                if direction == "in":
                    if each == 1:
                        pre_asg.append("  %s(%d) <= %s;" % (sig, i, sub))
                    else:
                        pre_asg.append("  %s(%d downto %d) <= %s;"
                                       % (sig, (i + 1) * each - 1, i * each, sub))
                else:
                    if each == 1:
                        post.append("  %s <= %s(%d);" % (sub, sig, i))
                    else:
                        post.append("  %s <= %s(%d downto %d);"
                                    % (sub, sig, (i + 1) * each - 1, i * each))
            maps.append("      %-24s => %s" % (nm, sig))
            n_split += 1
            continue

        if kind == "ok":
            decls.append("    %-24s : %-6s %s" % (nm, direction, info))
            maps.append("      %-24s => %s" % (nm, nm))
            n_ok += 1
        elif kind == "fold":
            v, hi, lo = info
            decls.append("    %-24s : %-6s %s(%d downto %d)"
                         % (nm, direction, v, hi, lo))
            maps.append("      %-24s => %s" % (nm, nm))
            n_fold += 1
        elif kind == "int32":
            # An unconstrained `integer`.  VHDL's integer is 32-bit SIGNED, so
            # `signed(31 downto 0)` is the faithful carrier -- and `signed` is
            # an accepted port type (MEASURED; 19-734's wording says otherwise
            # and is wrong).  No vector conversion is needed, only the
            # integer/signed conversion.
            sig = "w_" + nm
            sigs.append("  signal %-22s : integer;" % sig)
            decls.append("    %-24s : %-6s signed(31 downto 0)" % (nm, direction))
            maps.append("      %-24s => %s" % (nm, sig))
            if direction == "in":
                pre_asg.append("  %s <= to_integer(%s);" % (sig, nm))
            else:
                post.append("  %s <= to_signed(%s, 32);" % (nm, sig))
            n_int += 1
        elif kind == "int":
            n, w = info
            sig = "w_" + nm
            sigs.append("  signal %-22s : integer range 0 to %d;" % (sig, n - 1))
            decls.append("    %-24s : %-6s std_logic_vector(%d downto 0)"
                         % (nm, direction, w - 1))
            maps.append("      %-24s => %s" % (nm, sig))
            if direction == "in":
                pre_asg.append("  %s <= to_integer(unsigned(%s));" % (sig, nm))
            else:
                post.append("  %s <= std_logic_vector(to_unsigned(%s, %d));"
                            % (nm, sig, w))
            n_int += 1
        else:
            unhandled.append((nm, direction, typ))

    if unhandled:
        print("gen_bd_wrapper: %d port(s) this tool does not understand; it "
              "refuses rather than guessing:" % len(unhandled))
        for nm, d, t in unhandled[:12]:
            print("    %s : %s %s" % (nm, d, t))
        return 1

    out = []
    w = out.append
    # The banner names the WRAPPER and its SOURCE, never the output path.
    # A path-dependent banner makes any `--check` that renders to a temporary
    # file report STALE unconditionally -- a check that always fails is worse
    # than no check, because it trains you to ignore it.
    w("-- %s -- GENERATED by tools/gen_bd_wrapper.py from `%s`."
      % (wname, a.entity))
    w("-- DO NOT HAND-EDIT; edit the generator.")
    w("--")
    w("-- A BLOCK-DESIGN-LEGAL face for an entity the IP packager refuses.")
    w("-- It changes NO logic: every port is the same signal in a type the")
    w("-- packager accepts, converted at the boundary.")
    w("--   %4d ports passed through unchanged" % n_ok)
    w("--   %4d vector widths folded to literals   [IP_Flow 19-627]" % n_fold)
    w("--   %4d integer/natural ports re-typed      [IP_Flow 19-734]" % n_int)
    w("--   %4d flattened port(s) un-flattened into named interfaces" % n_split)
    w("library ieee;")
    w("use ieee.std_logic_1164.all;")
    w("use ieee.numeric_std.all;")
    w("")
    w("entity %s is" % wname)
    w("  port(")
    w(";\n".join(decls))
    w("  );")
    w("end entity;")
    w("")
    w("architecture wrap of %s is" % wname)
    for s in sigs:
        w(s)
    w("begin")
    for p in pre_asg:
        w(p)
    for p in post:
        w(p)
    w("  u : entity work.%s" % a.entity)
    if a.generic:
        gl = []
        for kv in a.generic:
            if "=" not in kv:
                sys.exit("gen_bd_wrapper: --generic wants NAME=VALUE, got %r" % kv)
            k, v = kv.split("=", 1)
            gl.append("      %-24s => %s" % (k.strip(), v.strip()))
        w("    generic map(")
        w(",\n".join(gl))
        w("    )")
    w("    port map(")
    w(",\n".join(maps))
    w("    );")
    w("end architecture;")
    open(a.out, "w").write("\n".join(out) + "\n")
    print("BD_WRAPPER wrote %s: %d ports (%d passthrough, %d folded, %d retyped)"
          % (a.out, len(ports), n_ok, n_fold, n_int))
    return 0


if __name__ == "__main__":
    sys.exit(main())
