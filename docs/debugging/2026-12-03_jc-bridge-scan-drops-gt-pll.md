# A sqrl_bridge telemetry scan drops the GT PLL lock on both Jungle Cat dies (2026-12-03)

## The question

2026-12-03, Jungle Cat, both dies on `jccard_n2a` (N2), die A `-ownpc-emb`, die B `-ownpc`. After
K1 (run_prompt) and ctxtest 500 pair and single had passed on this card, every web-UI request failed
at its first token:

```
JCLOOP_FAIL die B stopped LINK_TIMEOUT; reason A=none B=LINK_TIMEOUT ids=0
jc_loop: die B holds 0 frames of 1 with no counter moving for 1.0 s, RESEND on A   (x22)
```

Why does die B never receive die A's first frame, when the same card passed ctxtest an hour earlier?

## The answer

A `jc_telemetry.py --once` scan (which runs a sqrl_bridge session against the BMC, taken with the
broker stopped to read die temperatures) leaves the GT PLL **unlocked on both dies**
(`LINK_STATUS` bit 3 clear) and die B's Aurora RX down (bit 1 clear). The lane stays down until the
Aurora resets are pulsed (`LINK_CTRL` bits 1 then 0). MEASURED: link good before, one scan, link down
after; reset, link good, loop K1 passes. Which part of the bridge session does it (its per-connection
setup, the PMBus PAGE write, the unidentified 0x80001201/0x80001202 commands, the regulator reads or
the SYSMON DRP reads) is NOT determined.

## Procedure, in order

1. UI request on N2 fails (above). Same K1 through `jc_loop.py` from the workstation (through the ssh
   socket forward) and on the BC-250: both fail the same way, so "where the loop runs" is not it
   (rejected below).
2. K1 through `run_prompt` (step2.sh) passes with unchanged cycles: run_prompt does not use the lane,
   so it cannot see a dead lane. Isolates: card compute fine, lane suspect.
3. Lane registers through the broker (`jc_loop.Die(br, d, 0x20000).rd(...)`):
   ```
   A STATUS=0x402 LINK_STATUS=0x5 FRAMES_SENT=0x22 FRAMES_GOOD=0 CRC_FAILS=0 LINK_DOWNS=0 RESENDS=0x21
   B STATUS=0x802 LINK_STATUS=0x5 FRAMES_SENT=0    FRAMES_GOOD=0 CRC_FAILS=0 LINK_DOWNS=0
   ```
   LINK_STATUS bits (rtl/tok_loop_pkg.vhd:87-91): 0 TX_UP, 1 RX_UP, 2 GTG_LOCK, 3 PLL_LOCK. 0x5 =
   TX_UP and GTG_LOCK only: the fabric refclk MMCM is locked, the GT PLL is not, B's RX is down.
4. Aurora reset (rtl/jc_tok_top.vhd:223-232: LINK_CTRL bit 0 reset_pb, bit 1 pma_init): write 3 on
   both dies, 2 s, write 1, 1 s, write 0. LINK_STATUS A 0xD, B 0xF after 0.6 s. Loop K1 from the
   workstation and from the BC-250: both `JCLOOP_DONE ids=1`.
5. Controlled test: link good (step 4), broker stopped, one `jc_telemetry.py --once` (the bridge
   scan), broker started, LINK_STATUS: A 0x5, B 0x705 (PLL unlocked again; B also paused, bad, down).
   Reset as in step 4: A 0xD, B 0x70F.

## Evidence

Steps 3 to 5 above are the raw reads. The two scans taken for Oren's temperature request (08:40 and
08:56 MST) are the ones that dropped the lane before the UI run; between them only single-die sweep
runs ran, which do not use the lane, so nothing noticed until the UI.

## Measured and REJECTED (do not retry)

- **"The loop on the BC-250 is too fast for N2's token-done drain"** (the N2 open item about host
  reads before token done): the same K1 failed identically from the workstation, and passed from
  both after a link reset alone.
- **"N2 broke the lane"**: K1 x-outs and ctxtest on the same card passed before the scans; a link
  reset with no card change restores it.

## Measurement traps hit

- **run_prompt K1 passing does not prove the lane works**: it does not use the lane.
- **A dead lane looks like a stream of RESENDs**: jc_loop spent 22 s resending into a link with
  PLL_LOCK clear before B's timeout. A preflight read of LINK_STATUS would have named it in one read.
- My own lstat script failed on `import jc_loop` (no PYTHONPATH), so the "before" read of step 5 was
  lost; the before state rests on step 4's read and the two passing loop K1s just before.

## Rules from this

- Never run a sqrl_bridge session (jc_telemetry.py, the bridge's telemetry, any bridge scan) on a
  card whose lane is in use without an Aurora reset afterwards, and check LINK_STATUS (A 0xD, B 0xF
  in bits 3..0) before any loop run.
- The broker-side telemetry (branch temps: regulator reads plus SYSMON DRP reads, without the
  bridge's setup commands) must be shown NOT to drop the PLL before it is used during tests: run it
  for minutes on a good link and read LINK_STATUS throughout.

## Open, not determined

- Which part of the bridge session drops the GT PLL lock.
- Whether earlier unexplained lane trouble (the link-down history, 2026-11 and 2026-12-02) involved
  bridge sessions.

## Appended 2026-12-03: setup bisection on silicon (broker replay, branch relink)

Each step restarted the broker with one setting, waited 30 s idle, read LINK_STATUS and the broker
log (`dbg_loop/bisect.sh`, output `bisect.out`). MEASURED:

| step | broker telemetry setting | link after 30 s | telemetry |
|---|---|---|---|
| 1 | off | OK (A 0xd, B 0x50f) | none |
| 2 | regulators + SYSMON, no setup | OK | refused 0x8000000e x3, disabled |
| 3 | SYSMON only, no setup | OK | refused 0x8000000e x3, disabled |
| 4 | PAGE write (both slots), regulators | OK | 7/7 samples |
| 5 | 0x80001201 (both), regulators | OK | 7/7 (84-100 ms per command) |
| 6 | 0x80001202 (both), regulators | OK | 7/7 |
| 7 | all six setup commands, regulators | OK | 7/7 |
| 8 | PAGE + regulators + SYSMON, 5 min | OK at every 60 s read | refused 0x8000000e x3, disabled; a BMC connection reset every ~60 s |
| 9 | PAGE + regulators, 3 min | OK at every 60 s read | 37/37 samples, one ordinary reconnect |

Conclusions: none of the bridge's per-connection setup commands drops the GT PLL, so the drop comes
from the bridge-only scans (FUSE_DNA, FUSE_USER, FUSE_USER_128, SAMPLE/PRELOAD, USERCODE; outside the
JTAG allowlist, not tested). The regulator reads need a setup command first (PAGE alone suffices
after a refused session; whether 1201 or 1202 alone suffice on a fresh BMC is not separable from this
order). The SYSMON DRP replay is refused by the BMC even after PAGE, and its failures cost a
connection reset each. Defaults set accordingly in jc_bc_lane.sh (PAGE setup, SYSMON off).

Open: the SLR die temperatures during runs (the SYSMON replay is refused; the bridge scan works but
drops the PLL, so it can only run between runs followed by `jc_bc_lane.sh relink`).
