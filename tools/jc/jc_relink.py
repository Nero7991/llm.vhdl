#!/usr/bin/env python3
"""tools/jc/jc_relink.py -- check, or bring back, the Jungle Cat die-to-die Aurora lane through
the broker (docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md).

    jc_relink.py check  --sock S [--die A] [--die2 B] [--base 0x20000]
    jc_relink.py relink --sock S [--die A] [--die2 B] [--base 0x20000] [--wait-s 10] [--force]
    jc_relink.py seqreset --sock S [--die A] [--die2 B] [--base 0x20000]

--die is the sending die (jc_loop.py's --die, role A, no RX lane), --die2 the receiving one.
A good lane reads LINK_STATUS bits 3..0 = 0xD on the sender and 0xF on the receiver
(rtl/tok_loop_pkg.vhd:87-88: TX_UP 0, RX_UP 1, GTG_LOCK 2, PLL_LOCK 3; jc_loop.link_verdict).

check   read-only: prints ^JCLINK_OK A=0x.. B=0x.., ^JCLINK_DOWN A=0x.. B=0x.. (<bits>), or
        ^JCLINK_ERR <why> when the broker could not be read; exit 0 / 1 / 1.
relink  the Aurora reset that brought the lane back on 2026-12-03 (rtl/jc_tok_top.vhd:218-232:
        LINK_CTRL bit 0 reset_pb, bit 1 pma_init, both into init_clk through 2-flop
        synchronisers): read LINK_CTRL on both dies and keep every bit but 0 and 1 (bit 2 is
        die A's TX polarity, plan D5), write keep|3 on both, wait 2 s, keep|1, wait 1 s, keep,
        then poll LINK_STATUS on both (every 0.2 s, up to --wait-s, default 10) until the
        verdict is good. Prints ^JCRELINK_DONE A=0x.. B=0x.. after=<s> or
        ^JCRELINK_FAIL <why> [A=0x.. B=0x..], exit 0 / 1. Refused (nothing written) if a die
        has no tok_loop at --base (ID) or its loop is RUNNING (a reset mid-run drops it): pass
        --force for the second only. LINK_CTRL is an absolute register, so a WindowUnknown
        write is simply written again (jc_loop.Broker.call retry_write).

seqreset (2026-12-04, pcont review C1) SEQ_RESET|CLR_ERR (seam CTRL 0x22, rtl/fk33_seam.vhd: bit 1
        clears cur_pos and the engine's tok_pos, bit 5 the sticky error) on both dies' seams over
        the broker's host path, then reads STATUS, TOK_POS and SEQ_POS back: no ERR and 0/0 on
        both, else ^JCSEQRESET_FAIL <why>. Prints ^JCSEQRESET_DONE A=0/0 B=0/0, exit 0 / 1.
        Refused (nothing written) if a die has no tok_loop or its loop is RUNNING (the seam is
        the loop's). jc_bc_lane.sh rezero ends with it: a rezero zeroes the GDN state in HBM and
        moves no position, so without it the dies would stand at the held position over a
        zeroed state and a CONTINUE there would be accepted; after it they stand at 0, which is
        what a zeroed state is, and every CONTINUE at P >= 1 is refused by position. On a
        CONTINUE bitstream the host-path writes also set HOST_WROTE. SEQ_RESET is idempotent, so
        a WindowUnknown write is simply written again.

A broker client like jc_loop.py (one client at a time). NO direct hardware access; a real run
drives the card and is the main session's or Oren's (CLAUDE.md), through
`hw/jc/host/jc_bc_lane.sh relink` on the BC-250.
"""
import argparse, os, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import jc_loop as L  # noqa: E402

RESET_BOTH, RESET_PB = 3, 1               # LINK_CTRL: pma_init|reset_pb, then reset_pb alone
HOLD_BOTH_S, HOLD_PB_S = 2.0, 1.0         # the 2026-12-03 sequence (link up 0.6 s after release)
POLL_S = 0.2


def read_status(A, B):
    return A.rd("LINK_STATUS"), B.rd("LINK_STATUS")


def check(A, B):
    sa, sb = read_status(A, B)
    good, text = L.link_verdict(A.name, sa, B.name, sb)
    return good, ("JCLINK_OK %s" % text) if good else ("JCLINK_DOWN %s" % text)


def relink(A, B, wait_s=10.0, force=False, sleep=time.sleep, now=time.monotonic, say=print):
    """Returns (ok, line). Writes nothing unless both dies hold a tok_loop and (without force)
    neither is running."""
    dies = (A, B)
    for d in dies:
        idv = d.rd("ID")
        if idv != L.ID_MAGIC:
            return False, "JCRELINK_FAIL die %s: no tok_loop at %#x (ID %#x); nothing written" % (d.name, d.base, idv)
    if not force:
        for d in dies:
            st = d.rd("STATUS")
            if st & 3 == L.S_RUN:
                return False, ("JCRELINK_FAIL die %s is running a loop (STATUS %#x): a lane reset "
                               "would drop it; nothing written (--force to reset anyway)" % (d.name, st))
    sa, sb = read_status(A, B)
    keep = {}
    for d in dies:
        v = d.rd("LINK_CTRL")
        keep[d.name] = v & ~3 & 0xFFFFFFFF
        say("jc_relink: die %s LINK_CTRL %#x (kept %#x)" % (d.name, v, keep[d.name]))
    say("jc_relink: before %s=%#x %s=%#x" % (A.name, sa, B.name, sb))
    try:
        for val, hold in ((RESET_BOTH, HOLD_BOTH_S), (RESET_PB, HOLD_PB_S), (0, 0.0)):
            for d in dies:
                d.wr("LINK_CTRL", keep[d.name] | val)
            say("jc_relink: LINK_CTRL low bits %d on %s and %s" % (val, A.name, B.name))
            if hold:
                sleep(hold)
    except BaseException:
        for d in dies:                    # never leave a lane held in reset: release, best effort
            try:
                d.wr("LINK_CTRL", keep[d.name])
            except Exception as e:
                say("jc_relink: release of die %s failed: %s" % (d.name, e))
        raise
    for d in dies:                        # the release must read back: else the lane stays held
        v = d.rd("LINK_CTRL")
        if v != keep[d.name]:
            return False, ("JCRELINK_FAIL die %s LINK_CTRL reads %#x after the release, wrote %#x"
                           % (d.name, v, keep[d.name]))
    t0 = now()
    while True:
        sa, sb = read_status(A, B)
        good, text = L.link_verdict(A.name, sa, B.name, sb)
        el = now() - t0
        if good:
            return True, "JCRELINK_DONE %s after=%.1fs" % (text, el)
        if el >= wait_s:
            return False, "JCRELINK_FAIL link did not return in %.0f s: %s" % (wait_s, text)
        sleep(POLL_S)


SEQ_RESET_CLR_ERR = 0x22                  # seam CTRL: SEQ_RESET (bit 1) | CLR_ERR (bit 5)
S_CTRL, S_STATUS, S_SEQ_POS, S_TOK_POS = 0x14, 0x18, 0x20, 0x8C


def seqreset(dies):
    """Returns (ok, line). Writes nothing unless every die holds a tok_loop that is not running."""
    for d in dies:
        idv = d.rd("ID")
        if idv != L.ID_MAGIC:
            return False, "JCSEQRESET_FAIL die %s: no tok_loop at %#x (ID %#x); nothing written" % (d.name, d.base, idv)
    for d in dies:
        st = d.rd("STATUS")
        if st & 3 == L.S_RUN:
            return False, ("JCSEQRESET_FAIL die %s is running a loop (STATUS %#x): the seam is the "
                           "loop's; nothing written" % (d.name, st))
    for d in dies:
        d.br.call({"die": d.name, "op": "wr32", "off": L.SEAM + S_CTRL, "val": SEQ_RESET_CLR_ERR},
                  retry_write=True)
    got = []
    for d in dies:
        rd = lambda off: d.br.call({"die": d.name, "op": "rd32", "off": L.SEAM + off})["val"]
        st, tp, sp = rd(S_STATUS), rd(S_TOK_POS), rd(S_SEQ_POS)
        if st & 4 or tp or sp:
            return False, ("JCSEQRESET_FAIL die %s STATUS %#x TOK_POS %d SEQ_POS %d after SEQ_RESET (a GO "
                           "still running?)" % (d.name, st, tp, sp))
        got.append("%s=%d/%d" % (d.name, tp, sp))
    return True, "JCSEQRESET_DONE " + " ".join(got)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("cmd", choices=("check", "relink", "seqreset"))
    ap.add_argument("--sock", required=True)
    ap.add_argument("--die", default="A", help="the sending die (jc_loop --die)")
    ap.add_argument("--die2", default="B", help="the receiving die (jc_loop --die2)")
    ap.add_argument("--base", type=lambda s: int(s, 0), default=0x20000)
    ap.add_argument("--wait-s", type=float, default=10.0)
    ap.add_argument("--force", action="store_true", help="relink even with a loop running")
    a = ap.parse_args(argv)
    if a.die == a.die2:
        ap.error("--die and --die2 must differ")
    if a.wait_s <= 0:
        ap.error("--wait-s must be > 0")
    fail = {"check": "JCLINK_ERR", "relink": "JCRELINK_FAIL", "seqreset": "JCSEQRESET_FAIL"}[a.cmd]
    try:
        br = L.Broker(a.sock)
        A, B = L.Die(br, a.die, a.base), L.Die(br, a.die2, a.base)
        if a.cmd == "check":
            ok, line = check(A, B)
        elif a.cmd == "seqreset":
            ok, line = seqreset([A, B])
        else:
            ok, line = relink(A, B, wait_s=a.wait_s, force=a.force)
    except (RuntimeError, OSError, ValueError, KeyError) as e:
        ok, line = False, "%s %s: %s" % (fail, type(e).__name__, e)
    print(line, flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
