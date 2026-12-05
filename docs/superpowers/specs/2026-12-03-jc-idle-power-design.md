# Jungle Cat idle power: where it goes, the levers, and what goes into the next card build

2026-12-03. Status: **DESIGN SPIKE, no RTL written.** Requested by Oren: "I'd like this to be as
low power as possible when not inferencing, any ideas there?", then (same day) "a 1-2 s startup
time after a prompt is acceptable", which opens MMCM power-down, GTY power-down with relink, HBM
retention modes and an idle VCCINT reduction (design only, his call) in addition to clock gating.

Predecessor: `docs/superpowers/specs/2026-09-24-idle-power.md` (FK33; P1 core clock gating parked
by Oren at 0.9 W for the pair; its idle numbers were a model). The Jungle Cat differs in the
one way that matters: it has a regulator current reading through the broker
(`tools/jc/jc_temps.py`, PMBus READ_IOUT at 0x4d after a PAGE=0 write,
`docs/debugging/2026-12-03_jc-bridge-scan-drops-gt-pll.md`), so the model below can be checked
against silicon, and the levers' acceptance can be in amperes.

Evidence classes: **MEASURED** (tool named), **DERIVED** (arithmetic shown), **ESTIMATE**
(assumption stated). Every Vivado number is the `report_power` model of the n2a routed checkpoint,
which is MEASURED as a model output and is NOT card power until the silicon calibration in
section 5 has run.

## 0. Answer up front

- **Idle VCCINT is mostly clocks still running plus leakage.** Model, idle (data nets at zero
  toggle, clocks running), 0.85 V: VCCINT 6.73 A at 38 C = 5.38 A dynamic + 1.35 A static. The
  dynamic part is clock trees (2.0 W), BRAM/URAM read with enables high (1.23 W) and DSP clock pins
  (0.73 W), almost all in the engine (`eng` 2.24 W, `card` 1.55 W). Leakage at the silicon's
  temperatures is 2.5 A (56 C) to 5.3 A (79 C) on VCCINT alone.
- **The model agrees with the regulator to about 18%.** Die A measured 11.75 A at ~75 C against
  10.0 A modelled; die B 9.25 A at ~56 C against 7.86 A (DERIVED, section 1.4). The die A/B gap
  (2.5 A) is essentially all temperature-driven leakage (model: 2.1 A of it).
- **Ranked levers** (per die, at 0.848 V; savings ESTIMATE from the model scaled by the 1.18
  silicon/model ratio):

| rank | lever | saving per die | wake cost | risk | in next build |
|---|---|---|---|---|---|
| 1 | Gate engine clocks (BUFGCE on eng/card/B; always-on HBM SAXI branch) | **4.4-5.2 A, 3.8-4.4 W** | < 10 us of CE handshake | moderate (CDC, quiescence) | YES |
| 2 | HBM self-refresh by idle timer (IP parameter only) | 0.3-0.8 W, unknown until measured | SR exit on first command, ~us | low | YES |
| 3 | Cooling die A to die B's temperature | ~2.1 A, ~1.8 W on die A | none | none (mechanical) | Oren |
| 4 | Idle VCCINT 0.85 -> 0.72 V (after rank 1) | ~1.2-1.9 W | regulator slew + SYSMON confirm, ~ms to 100s of ms | high (spec, HBM switch untimed) | NO, design only, Oren's call |
| 5 | GTY / Aurora power_down | ~0.4 W | 0.6 s relink (MEASURED) | low-moderate (link history) | YES, register-controlled, default off |
| 6 | MMCM PWRDWN (clk_wiz_a, gtgclk) | ~0.1 W each | <= 100 us lock (DS923) | breaks the reset tree / Aurora init_clk | NO |

- **Pair total for ranks 1, 2, 5: about 9-11 W** off an idle VCCINT+HBM of about 20 W for the
  two dies' measured rails (ESTIMATE). Rank 3 adds ~1.8 W for free if it is airflow.

## 1. Where idle power goes

### 1.1 Procedure (MEASURED, Vivado 2023.2 report_power, no hardware)

Routed checkpoint `/mnt/storage/fk33_builds/jccard_n2a/proj/jc_card_routed.dcp` (sha256 in
`PROVENANCE.txt`, `736195f0...`; bit `0bcd7d34...` written from it). Run on the workstation
alone (no other Vivado present by the `/proc/PID/exe` RSS sum), `systemd-run --user
MemoryHigh=11G`, 10 minutes. Script, logs and every report:
`hw/jc/card/results/power_n2a_2026-12-03/` (`pwr.tcl`, `parse.py`, `summary.txt`, `p_*.rpt`).

Stages, in order: `default` (vectorless 12.5%); `idle` (every non-GLOBAL_CLOCK net
`set_switching_activity -toggle_rate 0 -static_probability 0`, 4,731,477 nets, the FK33 method);
then each clock redefined at 1/1,000,000 of its frequency with `create_generated_clock` on its
MMCM output (`PWR_PERIOD` sentinels read back): `stop_aclka` (clk_wiz_a CLKOUT0, 400 MHz),
`stop_bclk` (clk_wiz_a CLKOUT1, 200 MHz), `stop_core` (clk_wiz_0 CLKOUT2, 125 MHz), `stop_all3`;
then junction temperature forced to 56 and 79 C (die B's and die A's hottest SLR) with all three
stopped and with all running; then the HBM primitive's 66 power-model attributes
(`READ_PERCENT_nn`, `WRITE_PERCENT_nn`, `PAGEHIT_PERCENT_nn`) set to 0 (`PWR_HBM_SET_OK 66`).

### 1.2 Evidence (W at 0.850 V unless marked; MEASURED model)

| component | default | idle | stop aclk_a | stop bclk | stop clk_core | stop all 3 | idle, HBM 0% |
|---|---|---|---|---|---|---|---|
| Clocks | 2.096 | 2.005 | 0.716 | 1.793 | 1.539 | 0.039 | 2.005 |
| Block RAM | 1.907 | 1.163 | 0.961 | 0.711 | 0.656 | 0.002 | 1.163 |
| DSPs | 0.873 | 0.728 | 0.088 | 0.689 | 0.678 | <0.001 | 0.728 |
| URAM | 0.106 | 0.071 | 0.071 | 0.005 | 0.066 | <0.001 | 0.071 |
| CLB + signals | 3.394 | 0.083 | 0.003 | 0.082 | 0.081 | <0.001 | 0.083 |
| MMCM | 0.288 | 0.288 | 0.286 | 0.288 | 0.288 | 0.285 | 0.288 |
| GTY | 0.390 | 0.390 | 0.390 | 0.390 | 0.390 | 0.390 | 0.390 |
| HBM (IP model) | 17.780 | 17.780 | 17.780 | 17.780 | 17.780 | 17.780 | 5.827 |
| static (device + HBM) | 2.911 | 2.791 | 2.735 | 2.771 | 2.765 | 2.690 | 2.507 |
| **total** | 29.874 | **25.309** | 23.040 | 24.520 | 24.252 | **21.196** | 13.072 |
| Tj (C, model's own) | 40.7 | 38.3 | 37.1 | 37.9 | 37.8 | 36.1 | 31.9 |
| **VCCINT A (total / static)** | 11.98 / 1.47 | **6.73 / 1.35** | 4.08 / 1.29 | 5.84 / 1.33 | 5.52 / 1.32 | **1.98 / 1.25** | 6.45 / 1.07 |
| VCCINT_IO A | 7.08 | 7.06 | 7.05 | 7.06 | 7.06 | 7.05 | 4.13 |
| VCC_IO_HBM A | 4.53 | 4.53 | 4.53 | 4.53 | 4.53 | 4.52 | 1.24 |
| VCC_HBM A | 4.85 | 4.84 | 4.84 | 4.84 | 4.84 | 4.84 | 0.37 |

Single-clock savings from idle: aclk_a 2.269 W, bclk 0.789 W, clk_core 1.057 W; sum 4.115 W
against 4.113 W for all three together (DERIVED), so the domains are additive in the model.

Idle by hierarchy (W): `hbm` 17.785, `eng` 2.237, `card` 1.550, `aur` 0.423 (includes the GTY),
`gtgclk` 0.102, `clk_wiz_a` 0.099, `clk_wiz_0` 0.090, `tok` 0.048, `hbm_sc` 0.042, `ctl` 0.025,
`loader` 0.017, `fk33_seam_0` 0.011, the ten converters and register slices 0.072 together,
everything else under 0.01. **Always-on set in the proposed design (control core, loader, tok,
seam, hbm_sc, axil2eng, jtag_hbm, converters, register slices): about 0.22 W** (DERIVED, sum).

### 1.3 Temperature (MEASURED model)

| Tj | VCCINT static A | device static W | idle total VCCINT A | all-3-stopped VCCINT A |
|---|---|---|---|---|
| 38 (model's own) | 1.35 | 2.52 | 6.73 | 1.98 |
| 56 (die B) | 2.48 | 3.60 | 7.86 | 3.21 |
| 79 (die A hottest SLR) | 5.27 | 6.31 | 10.65 | 6.00 |

VCCINT leakage grows by exp(0.0328 per C) between 56 and 79 C: ln(5.269/2.477)/23 = 0.0328
(DERIVED), a doubling every 21 C.

### 1.4 Model against silicon (DERIVED; silicon values from the brief, MEASURED by the broker's
regulator telemetry 2026-12-03)

- Die A, ~75 C (SLR temps 72-79): model = 5.38 A dynamic + 2.477 x exp(0.0328 x 19) = 5.38 +
  4.62 = **10.0 A**; measured **11.75 A**; ratio 1.18.
- Die B, ~56 C: model = 5.38 + 2.48 = **7.86 A**; measured **9.25 A**; ratio 1.18.
- Same ratio on both dies at different temperatures suggests a constant scale (regulator
  READ_IOUT gain, process corner, or a rail the model files under another name), not a missing
  temperature term. It is a two-point coincidence until section 5's blank run measures the
  intercept. Do not treat 1.18 as calibrated.
- **The A/B gap (2.5 A) is leakage**: the model's static difference between 75 and 56 C is
  4.62 - 2.48 = 2.14 A, 2.5 A with the 1.18 ratio (DERIVED). The design is the same bitstream
  on both dies (only the HBM contents and role differ), so dynamic is the same.
- **Die A is hotter because it is cooled worse, not because it burns more**: the 2.1 W extra
  that leakage costs could only raise die A by 20 C with a junction-to-coolant resistance near
  10 C/W, far above any heatsinked package (ESTIMATE). The FK33 had the same signature (card 2
  15 C hotter in the riser slot). So the cheapest single watt here is mechanical.

### 1.5 How far to trust the model

- **HBM row: not at all as an idle figure.** The IP is configured `USER_MCn_TRAFFIC_OPTION
  User_Defined`, 40% read and 40% write on all 32 ports (MEASURED from `jcc_hbm_0.xci`); it does
  not move with net activity (17.780 W in every stage, as on the FK33). Zeroing the primitive's
  percent attributes moves it (17.78 -> 5.83 W), so the knob exists, but 0% is also not idle:
  measured HBM regulator (0x4f) idle is 0.88 / 1.12 A at 1.23 V, between the model's 0% VCC_HBM
  (0.37 A) and 40/40 (4.84 A). Which HBM rails 0x4f supplies (VCC_HBM alone, or VCC_HBM plus
  VCC_IO_HBM) is a board fact (section 6).
- **Fabric dynamic at idle: credible in shape.** The FK33 offset test found the model's
  dynamic/leakage split consistent with a zero-offset sense channel (FK33 spec). Here the 1.18
  ratio on two dies at two temperatures is the first JC check.
- **Static: credible in slope, uncertain in level.** `report_power` uses the typical process
  corner; die-to-die leakage spread is not in it.
- **MMCM power does not fall when an output clock is redefined slow** (0.288 -> 0.285 W): the VCO
  still runs in the model. The PWRDWN saving (~0.1 W per MMCM) is the per-MMCM share of that row
  (ESTIMATE), not a modelled state.
- **Trap hit:** `-static_probability 0` on every net drives active-low resets to "asserted"
  (`Power 33-332` warning). Harmless for an idle model (it lowers activity further), but it means
  the idle row is a floor for the running-clock state, not an exact value.

## 2. The levers

### 2a. Stop the engine's clocks (BUFGCE), keep a small always-on island

**What stays on (always-on, AON):** clk_wiz_0 (all three outputs: HBM_REF_CLK must run, PG276
below; APB_PCLK; clk_core for the host path), the USER3 control core `ctl`, the USER4 `loader`,
`axil2eng`, `tok` (its registers and its seam front), `fk33_seam_0`, `hbm_sc`, `jtag_hbm`, and on
aclk_a **a separate always-running BUFG branch** feeding all 32 HBM `AXI_nn_ACLK` pins, the
register slices in front of them, the master sides of `ld_cdc`, `hbm_sc`, `d_cdc` and the bc
converters, and `aclk_reset/slowest_sync_clk`.

**What is gated (BUFGCE, CE_TYPE SYNC):** a second branch of clk_core for `eng/core_clk`,
`card`, `bcgrant`; a branch of aclk_a for `eng/hbm_aclk` loads inside A's 24 tiles; bclk for
`gdn_bsplit`. clk_wiz_a's MMCM stays powered.

Why the HBM ports keep a clock (Fable ruling, below): PG276 (Clocking) "The global routing switch
does not have a separate clock input, but rather shares one of the AXI_xx_ACLKs"; the switch's
behaviour with that clock stopped while the controllers run is undocumented, and the card holds
1 h 45 min of weights. Also `core_reset` hangs off `aclk_reset` (gen_jc_card.py: `ACLK_A_RSTN ->
core_reset/ext_reset_in`) and `clk_wiz_a/locked` is in `lock_and`, so stopping or powering down
aclk_a's MMCM would freeze or fire the whole reset tree, including the control core.

**Control: a new `jc_pwr_ctl` on AON clk_core**, its own AXI-Lite window on axil2eng (proposed
0x21000; not inside tok's 0x20000 window, so no tok_loop edit):

- `PWR_CTRL`: SLEEP (request), WAKE (request), GT_PD_EN (lever 2c), NEVER_SLEEP, WAKE_RESET
  (escape hatch: pulse `aclk_reset/ext_reset_in` after the clocks are back; host re-initialises).
- `PWR_STATUS`: AWAKE, ASLEEP, ENTRY_REFUSED (with cause bits), ACCESS_WHILE_ASLEEP (sticky),
  VCCINT_OK (SYSMON interlock, 2d), GT_DOWN.
- `PWR_COUNT`: sleep entries, cycles asleep (AON clock), refused entries.

**Entry** (host writes SLEEP; no autonomous idle timer in the first build, so nothing changes
behind a running host): commit only when, for a 1 ms window on clk_core, tok_loop STATUS is
idle/stopped with no START pending, the seam's D is idle, the engine reports not busy, zero
outstanding AXI on the engine's 28 HBM ports and the grant's two (counted AR/AW against R-last/B
in a small monitor on the AON side of each converter, or the converters' own idle where exposed),
hbm_sc S01/S02 idle, and the clk_core <-> aclk_a/bclk async FIFOs empty with no write for 16
cycles. Then CE low on all three gated branches. Refused entry sets ENTRY_REFUSED with the cause.

**While asleep:** an AXI-Lite shim on axil2eng's paths to 0x12000 (engine control), 0x13000
(activation writer) and 0xE000 (seam through tok's s_host) answers **SLVERR without forwarding**
and sets ACCESS_WHILE_ASLEEP. Not a stall: the control core's host path is single-outstanding and
a stalled read would hang USER3 until the BMC drops the connection. Not auto-wake: broker scans
read engine windows, and the transition must not depend on arbitrary traffic. tok's own registers
(0x20000), the loader (HBM through the always-on SAXI_00) and the ctl HBM read master keep working.

**Wake** (host writes WAKE, then polls AWAKE): if GT_DOWN, release Aurora power_down and pulse
pma_init/reset_pb (the existing `jc_relink.py` sequence); if VCCINT was lowered, refuse until
VCCINT_OK; then CE high on all branches together, AWAKE after 16 cycles. The host sends START only
after AWAKE. Wake latency: CE path under 10 us (ESTIMATE, a few JTAG frames dominate), or 0.6 s
with the relink (MEASURED relink time, debugging record of 2026-12-03).

**Hazards and their guards** (Fable consult, rulings below):
- CDC FIFOs (gray pointers) between clk_core and aclk_a/bclk: stop only when empty on both sides
  with no pending write; the shim prevents new writes while asleep.
- Toggle synchronisers into a stopped domain: a toggle sent while the destination is stopped is
  delivered on wake; safe only for request toggles. The shim and the quiescence rule mean none is
  sent; a bench mutant must prove it (acceptance).
- Restart: never raise CE before the source MMCM is locked; here it never unlocks.
- Engine state: BRAM/URAM survive either a stop or a reset; flop state survives the stop. No reset
  on wake by default; WAKE_RESET only after a refused or dirty entry.
- The other die: it must sleep and wake with this one. A die asleep with its peer awake sees link
  loss if GT_PD_EN is set; the host sequences both, and jc_loop's existing link preflight (A 0xD,
  B 0xF in LINK_STATUS bits 3..0) gates START.

**Saving:** eng + card = 2.237 + 1.550 = 3.79 W at 0.85 V, 38 C (DERIVED from the hierarchy); the
AON island keeps ~0.22 W. In VCCINT current: idle dynamic 5.38 A falls to ~1.0 A (DERIVED:
5.38 - 3.79/0.85 = 0.92 A, rounded up for the AON branches), i.e. **~4.4 A model, ~5.2 A with
the 1.18 ratio, 3.8-4.4 W per die at 0.848 V**. Predicted silicon idle after: die A ~6.6 A
(11.75 - 5.2), die B ~4.1 A (9.25 - 5.2); both fall a little further as the dies cool (ESTIMATE).

**Effort:** `jc_pwr_ctl.vhd`, `jc_axil_sleep_shim.vhd`, an outstanding-transaction monitor,
GHDL benches; `gen_jc_card.py` emits the BUFGCE branches (clk_wiz `CLKOUTn_DRIVES BUFGCE` plus a
plain BUFG copy, or explicit BUFGCE cells in the top) and the shim; `build_card.tcl` timing for
the gated branches (same clock, two buffers: skew only). One card build. **Risk:** moderate;
every hazard above is the CDC/quiescence kind this project has benches for.

### 2b. HBM retention: self-refresh by idle timer

The IP exposes it (MEASURED, `/tools/Xilinx/2023.2/Vivado/2023.2/data/ip/xilinx/hbm_v1_0`):
per-controller `USER_MCn_IDLE_ENTR_SELF_REFRESH_MODE` and `USER_MCn_IDLE_ENTR_PWR_DOWN_MODE`
(32-bit, default `0x00000000` = disabled; written into MC registers 0x...4324 and 0x...4328 by the
IP's init file, `ttcl/xpm_init_file_0.ttcl:662-671`) and `USER_MCn_TEMP_CTRL_SELF_REF_INTVL`
(default false). n2a has all three at their defaults (MEASURED, `jcc_hbm_0.xci`).

PG276, "Reorder, Refresh, and Power Savings Options Tab" (fetched 2026-12-03):
"Idle Time to enter Self Refresh Mode: After this number of idle cycles, the controller places
all memory ranks in self-refresh. This feature is disabled when configured as '0'."
"Idle Time to enter Power Down Mode: ... The controller still generates refresh commands at the
expected refresh interval."
"Enable Temperature Controlled Self-Refresh Intervals: When in Self-Refresh, adjust the refresh
rate as needed based on the memory temperature. This only applies when 'Idle Time to enter Self
Refresh Mode' has non-zero value."

DRAM self-refresh retains contents by definition; it is the lever that fits "contents must
survive". Power-down mode keeps the controller issuing refreshes and saves less; self-refresh
subsumes it (Fable ruling). Needs: HBM_REF_CLK running (PG276 Clocking: "The HBM_REF_CLK_x drives
a PLL which then generates a clock for the eight memory controllers, as well as the memory clock
for the HBM stack"), which the AON set keeps.

**Timer value:** the counter is in controller cycles; set it large enough that no gap inside a
token triggers entry (B, C and norm phases leave MCs idle for hundreds of cycles). Proposal:
`0x00100000` (~1.05 M cycles, ~1.2 ms at a 900 MHz memory clock, ESTIMATE of the unit), with
TEMP_CTRL_SELF_REF_INTVL true. The register's real width is not documented; read the value back
from the elaborated IP and check K1 per-token cycles are unchanged (acceptance). No RTL, one IP
parameter per controller, so it can ship even if 2a slips.

**Saving:** unknown until measured. Bounds: the HBM regulator reads 1.1-1.4 W per die at idle
(MEASURED, 0x4f); the model's zero-traffic floor for VCC_HBM is 0.37 A, so up to ~0.6-0.9 A x 1.23
V is attributable to activity plus refresh (DERIVED); self-refresh removes the controller's
refresh traffic and the PHY's activity on whichever rail carries it. **ESTIMATE 0.3-0.8 W per
die.** Wake: automatic exit on the first command, microseconds (ESTIMATE); throughput unaffected
if the timer never fires inside a token.

### 2c. GTY power-down versus the relink

Aurora 64B66B `power_down` (PG074, Status, Control, and Transceiver Ports): input, `init_clk`
domain, "Drives the Aurora 64B/66B core to reset." It is tied 0 today
(`hw/jc/link/aurora_ties.py`, ZERO_OK). Proposal: drive it from `jc_pwr_ctl` when GT_PD_EN is set
and the die is asleep; wake = release, pulse pma_init/reset_pb, wait LINK_STATUS (the 0.6 s
`jc_relink` path, MEASURED). Keep `jc_gtg_clk` running: it supplies init_clk, which the Aurora
reset logic needs during wake (Fable ruling), and its MMCM saves only ~0.1 W.

**Saving:** GTY 0.39 W in the model (`aur` 0.42 W including its fabric), ESTIMATE ~0.4 W per die.
Detail of TXPD/RXPD/QPLL power states in UG578 could not be quoted from the online document in
this spike (fetches 404'd); verify that `power_down` actually lowers the GT rails on the
regulator before relying on the figure. **Risk:** the link's recovery path already exists and is
exercised (bridge scans drop the PLL), but every relink is a chance to land in the 2026-12-02
link-down history; default GT_PD_EN off, enable after the acceptance soak.

### 2d. Idle VCCINT reduction (design only; Oren decides whether it is ever enabled)

**There is no per-block voltage domain.** VCCINT is one rail per die; the documented power-down
primitives are MMCM/PLL PWRDWN, GT power-down and BRAM/URAM SLEEP (UG573, "Power Gating Enable
Input (SLEEP)": URAM "the SRAM peripheral logic is powered down to save energy. The data in the
SRAM array is retained"; block RAM "The SLEEP pin provides a dynamic power gating capability ...
The data content of the memory is preserved during this mode", two-cycle wake). No AMD statement
was found that asserts the absence of regional voltage domains in words; the claim rests on the
DS923 supply table listing one VCCINT per device and the absence of any such primitive.

**What the datasheet allows** (DS923, Recommended Operating Conditions, fetched 2026-12-03):
VCCINT 0.825 / 0.850 / 0.876 V; "For -2LE (VCCINT = 0.72V) devices: internal supply voltage"
0.698 / 0.720 / 0.742 V. The part is `xcvu35p-fsvh2104-2L-e` (a -2LE device); the 0.72 V
operating point is a separate timing characterisation (the -2LV part name in Vivado) that this
design has never been timed against. VDRINT (data-retention minimum) is quoted in search results
as 0.68 V but was NOT fetched from the document: UNVERIFIED.

**What is known on this board:**
- Default VCCINT 0.850 V, the vendor's (README section 3); the regulator is PMBus 0x4d on the
  BMC's bus (`tools/jc/coe.py:101`), set today only by `sqrl_bridge C<bmc> skip <V>`.
- 2026-10-07 (Oren's call): both dies stepped 0.85 -> 0.72 V, then 0.71 -> 0.65 V in 10 mV steps
  with the **loader** bitstream; both 27B HBM images verified intact at every step down to 0.65 V
  (`docs/debugging/2026-10-05_jc-jtag-axi-host-path-is-latency-bound.md` section 17 and addendum).
  **That is where the October 0.648 V reading comes from**: the probe ended at a 0.65 V setpoint
  and the regulator delivers 3-7 mV under setpoint (same record). By 2026-10-09 the card was back
  at 0.85 V (`docs/debugging/2026-10-09_jc-27b-first-token-residual-gain.md` line 6); how it was
  restored (bridge command or a power cycle back to the vendor default) is not recorded. Today's
  0.848 V is the 0.85 V setpoint less the same regulator droop.
- The October BMC "VRM A" readings (1-2 A) were taken without the PAGE write and were judged not
  to be VCCINT output current; today's 9-12 A readings follow a PAGE=0 write. What PAGE 0 selects
  on this PMIC is a board fact (section 6).
- The FPGA has pins on the PMIC's I2C bus (vendor XDC: "I2C to PMIC SCL E9, SDA F9"), but the
  BMC owns that bus and the README rules it off-limits. **No RTL path to the regulator is
  proposed**: multi-master arbitration with the BMC is unknown and a stuck bus could take the
  BMC's regulator control with it.

**Saving (ESTIMATE):** after 2a, idle VCCINT is leakage-dominated (die A ~6.6 A at 0.848 V).
With the FK33's measured idle current exponent (I ~ V^1.58, a different die and design),
0.72 V gives 6.6 x (0.72/0.848)^1.58 = 5.1 A and 3.7 W against 5.6 W: **~1.9 W on die A, ~1.2 W on
die B**, more as the dies cool. **Risk: high.** The AON island (clk_core 125 MHz control path, the
HBM switch on the 400 MHz always-on aclk_a branch, the HBM controllers) is timed only at 0.85 V;
the October survival test ran the lightly clocked loader, not this design.

**If Oren enables it, the interlocks (all required):**
1. Order: entry = clocks gated (2a) and AWAKE=0 confirmed, THEN the host lowers VCCINT; wake =
   host raises VCCINT, THEN the RTL ungates only when SYSMONE4 VCCINT (the next build carries
   one) has read >= V_RUN_MIN (0.835 V proposed) continuously for 1 ms. The RTL refuses WAKE
   otherwise (VCCINT_OK=0); the core never runs at the idle voltage.
2. Max-voltage interlock: in the host sequencer as a constant (never above 0.876 V, DS923 max),
   refusing any setpoint above it, plus an RTL alarm: SYSMON VCCINT above 0.876 V sets a sticky
   fault and refuses WAKE. The FPGA cannot clamp the regulator; it can only refuse to run.
3. Floor: V_IDLE never below 0.72 V (the DS923 -2LE operating minimum is 0.698 V; 0.72 V is the
   typical) for normal use, despite the 0.65 V October survival; that was a probe, not a margin.
4. Host crash while lowered: the card stays gated at V_IDLE, which is safe by construction
   (nothing runs, HBM in self-refresh, contents held at 0.65 V in October). The next START fails
   with ACCESS_WHILE_ASLEEP / VCCINT_OK=0 until a host raises the voltage. A broker restart must
   read PWR_STATUS and the regulator before anything else.
5. Power cycle: the vendor default returns VCCINT to 0.85 V (to be confirmed by Oren, section 6).

### 2e. Thermal

Leakage doubles every ~21 C (1.3); die A at ~75 C pays ~2.1 A (model) / 2.5 A (scaled) more
VCCINT than die B at 56 C for the same design (1.4). Bringing die A to die B's temperature is worth
~1.8 W with no wake cost and no build (ESTIMATE). Gating (2a) also lowers both dies' temperature,
which lowers leakage further: a positive feedback the savings above do not include. `fan_ctl` is
driven high by every project bitstream (README H9); whether a lower fan speed at idle would cost
more in leakage than it saves at 12 V depends on the fan's power and the coolant arrangement,
both board facts.

### 2f. Host side

- The broker's telemetry samples the BMC's regulators every 5 s over the BMC's PMBus tunnel; it
  does not touch the FPGA, so it does not keep the fabric busy. It must stay that way: a host poll
  of an engine window while asleep returns SLVERR by design (2a), and sleep entry is refused if
  any engine transaction is in flight.
- `jc_telemetry.py` / sqrl_bridge scans drop the GT PLL (2026-12-03 record); with GT_PD_EN the
  link is down anyway while asleep, and the wake path already relinks.
- The BC-250 is the loop host. Its own idle power is not measured in the repo; suspending it cannot
  meet a 1-2 s wake (WoL from power-off measured at 36 s in `~/GitHub/DevOps/docs/notes/bc250.md`).
  Out of scope.

### 2g. MMCM PWRDWN (not proposed)

DS923 (MMCM Switching Characteristics): "MMCM_TLOCKMAX | MMCM maximum lock time for
MMCM_FPFDMIN | 100 | ... µs". The 1-2 s budget would absorb it. Rejected anyway: clk_wiz_a feeds the
HBM ports and the reset tree (2a); jc_gtg_clk feeds init_clk (2c); clk_wiz_0 feeds HBM_REF_CLK and
the host path. Saving ~0.1 W per MMCM (ESTIMATE). Revisit only if 2a's AON aclk_a branch is later
moved to a dedicated slow MMCM.

## 3. Recommendation: the next card build

The next build already carries the token-loop CONTINUE mode and a SYSMONE4. Add, without editing
`rtl/tok_loop*.vhd` or `rtl/jc_link_rx.vhd` (owned elsewhere):

1. **HBM self-refresh timer** (2b): `gen_jc_card.py` sets `USER_MC0..15_IDLE_ENTR_SELF_REFRESH_MODE`
   and `USER_MC0..15_TEMP_CTRL_SELF_REF_INTVL true` with a `jcc_want` read-back. Lowest risk,
   no RTL.
2. **Engine clock gating with an always-on island** (2a): `jc_pwr_ctl`, the SLVERR shim, the
   outstanding-transaction monitor, the BUFGCE branches and the always-on aclk_a branch for the
   HBM ports. NEVER_SLEEP=1 after configuration until the acceptance passes, so the build is
   behaviour-identical by default.
3. **Aurora power_down under GT_PD_EN** (2c), default off.
4. **SYSMON VCCINT interlock bits** (VCCINT_OK, over-voltage fault) in `jc_pwr_ctl` from the
   SYSMONE4 that the build already has, even though 2d stays disabled: it costs nothing and is the
   precondition for ever enabling 2d.

Not in the build: MMCM PWRDWN, any VCCINT change, BRAM/URAM SLEEP (needs edits in engine RTL owned
by other tracks; the clock stop already removes their dynamic power).

### Acceptance, pre-registered

1. **Regulator current at idle, before/after** (broker telemetry, 0x4d and 0x4f, both dies, 10
   minutes each, same coolant state): VCCINT must FALL by at least 3.0 A per die with the gate
   closed versus NEVER_SLEEP=1 on the same bitstream (the control arm); predicted 4.4-5.2 A.
   Record the HBM regulator with the self-refresh timer on versus a build or IP setting with it 0
   if one exists; otherwise record the value as found (no pre-registered size).
2. **Wake latency**: WAKE to AWAKE, and WAKE to first token, with and without GT_PD_EN; budget
   1-2 s; predicted under 10 ms without the relink and ~0.7 s with it.
3. **Bit-exact after wake**: K1 through `jc_loop` (bit-exact tokens and per-token cycle counts
   equal to the pre-sleep K1 on the same bitstream; equal cycles is also the self-refresh timer's
   "never fires inside a token" test), then `fk33_ctxtest.sh pair` and `single` at N=500 after a
   sleep/wake cycle, gated on `^CTXTEST_PASS`.
4. **Sleep while busy is refused**: SLEEP during a run must set ENTRY_REFUSED and leave the run
   bit-exact; an engine-window access while asleep must return SLVERR and set
   ACCESS_WHILE_ASLEEP, with the host path still alive afterwards.
5. **Teeth (GHDL)**: a mutant that drops CE with one HBM read outstanding, and a mutant that skips
   the FIFO-empty check, must both fail a bench; report any that survive by name.
6. **Soak**: 100 sleep/wake cycles on both dies with K1 after each 10th; zero LINK_DOWNS beyond the
   GT_PD_EN relinks, zero CRC failures.

## 4. Fable consult (2026-12-03): advice and rulings

| question | Fable's advice | ruling (this spike) |
|---|---|---|
| Stop the clock at the HBM SAXI pins? | No. The stack's switch shares an AXI_xx_ACLK; behaviour with it stopped and MCs running is undocumented; aclk_reset is the reset tree's root and `core_reset` descends from it. Keep a running branch for all 32 ACLKs, register slices, converter master sides and aclk_reset; do not hold ports in ARESET_N (the STRAY-NEXTJOB shape `check_reset_topology` refuses). | Adopted. PG276 confirms the shared switch clock; ARESET_N "only needs to be used prior to the start of data traffic". |
| Retention or reset on wake? | Retention, with strict quiescence so both sides are parked empty; reset of only the gated side is forbidden by the reset tree; keep a whole-tree WAKE_RESET escape hatch. | Adopted. |
| Access while asleep? | SLVERR, not stall (single-outstanding USER3 path hangs) and not auto-wake (broker scans touch engine windows). Explicit WAKE. | Adopted; the 1-2 s budget makes the explicit handshake free. |
| MMCM PWRDWN on clk_wiz_a? | Skip; if ever done, mask `locked` into lock_and with a self-clearing mask. | Skipped (2g). |
| HBM self-refresh timer? | Highest saving per risk; pick the largest timer that never fires inside a token; power-down mode adds nothing over self-refresh. | Adopted. Fable recalled a 16-bit field "uncertain"; the IP parameter is 32-bit, the hardware field is unverified: read back and check cycles. |
| GTY power-down? | Both dies together; keep jc_gtg_clk (init_clk); wake GT first. | Adopted, default off. |
| VCCINT at idle? | Refuse with weights resident: the HBM controllers and switch are on VCCINT, below spec is no margin. | **Partly overruled on the facts, not adopted as a feature**: the HBM images survived 0.65 V on silicon in October and DS923 lists 0.72 V for -2LE, so 0.72 V retention is not unsafe in principle; it stays a design only, behind the four interlocks, for Oren. Fable's "0.85 V is the -2L minimum" is wrong (DS923: 0.825 V minimum). |
| Missed items | Peer-asleep check (a die must not START while its peer sleeps), a sleep notification so the host can lower fan speed, BRAM/URAM SLEEP not worth the cross-branch edits. | Peer check folded into the host sequence and jc_loop's existing link preflight; fan is a board question (2e). |

## 5. Silicon measurement plan (main session only; no subagent touches hardware)

Calibrates the model and splits idle current into blank, configured-idle and loaded, per die, on
both regulators (0x4d VCCINT, 0x4f HBM), from the broker's telemetry (PAGE=0 setup, 5 s samples,
10 minutes per state, record SLR temperatures from the bridge scan between states, then
`jc_bc_lane.sh relink`).

| state | what it isolates |
|---|---|
| S0 blank: both dies unprogrammed, right after Oren's lane rework (main session will capture) | leakage + HBM stack idle with no controller init; the intercept. With the model's static at the measured temperature it fixes the regulator's scale/offset (the 1.18). |
| S1 n2a programmed, idle, HBM loaded | S1 - S0 = configured idle (clocks + HBM controller + refresh). Compare with the model's 5.38 A dynamic. |
| S2 n2a under a UI chat / K1 loop | loaded; die A peaked 19.75 A in the brief's chat. |
| S3 (next build) asleep (gated + self-refresh) vs NEVER_SLEEP | acceptance 1. |
| S4 (next build) asleep + GT_PD_EN | the GT share. |
| S5 (only if Oren enables 2d) asleep at 0.80 and 0.72 V | the voltage exponent on this die; restore and confirm before any wake. |

Controls: same coolant/fan state for every pair; temperature recorded for each, because 1 C on
die A is ~0.15 A of VCCINT leakage (DERIVED from 0.0328/C x 4.6 A); the HBM regulator is the
control channel for VCCINT-only levers and vice versa. S0 and S1 back-to-back on the same day.

## 6. Board facts only Oren (or SQRL) can supply

1. The 0x4d PMIC's part number, its PAGE map (what PAGE 0 selects; whether READ_IOUT is output
   current of the whole VCCINT rail), and its VOUT_COMMAND/VOUT_MAX/OV-fault limits and slew rate.
2. Rail sharing: whether VCCINT_IO and VCCBRAM are on 0x4d or their own regulator (the model puts
   7.06 A on VCCINT_IO at 40/40 HBM traffic); whether 0x4f carries VCC_HBM alone or VCC_HBM plus
   VCC_IO_HBM; where VCCAUX_HBM and the GTY rails come from.
3. Whether a power cycle returns VCCINT to 0.850 V (the October addendum left this open), and how
   the card was restored to 0.85 V after the 2026-10-07 0.65 V probe.
4. Whether the BMC tolerates another master on the PMIC I2C (E9/F9); this spike proposes none.
5. The fan's power and what `fan_ctl` high means (full speed or enable); the coolant arrangement
   that makes die A ~20 C hotter than die B.

## 7. Open, not determined

- The HBM self-refresh saving on this card, and the idle-timer field's real width and unit.
- Whether Aurora `power_down` lowers the GT rails (UG578 power-state text not fetched).
- Whether tok_loop issues any seam access while F_IDLE/F_STOPPED (it must not, or the shim's
  SLVERR becomes a seam error); a bench read of `rtl/tok_loop.vhd` / `tok_loop_fsm.vhd` before
  the plan is written.
- The 1.18 silicon/model ratio's cause (S0 decides).
- VDRINT from DS923 (search result says 0.68 V; not fetched).
- UG572's exact PWRDWN/BUFGCE wording (search summaries only; not relied on for any ruling).

## CORRECTION 2026-12-04 (track idlepwr2): the entry's token-loop condition is a probe

Section 2a's entry list says "tok_loop STATUS is idle/stopped with no START pending". The first
implementation had no input for it (tok_loop exposes no running port, and `rtl/tok_loop*.vhd`
may not be edited); it relied on the seam guard, which sees only seam traffic. A live run waits
with no seam traffic and the engine idle in F_TOKW (die A waits tens of ms for the peer's
token), F_ROWEXP with SRC_LINK (die B on the link) and F_PUSH (output FIFO full), so SLEEP could
have stopped the clocks under a run and the loop's next seam access would have ended it with
R_SEAM_ERR (acceptance 4). Fixed in `rtl/jc_pwr_ctl.vhd` / `rtl/jc_axil_sleep_shim.vhd`: after
the quiet window a PROBE state has the host shim read the loop's STATUS (0x20010) on its own
master port; running (`[1:0] = 01`), a non-OKAY answer or no answer in PRB_TMO cycles refuses
the entry with cause bit 8 LOOP (STATUS[28]). The loop can leave idle/stopped only by a CTRL
write, which the shim holds through DRAIN and PROBE and refuses while asleep (Fable review
2026-12-04, idlepwr2 ledger). The probe is per die: with two dies the host must SLEEP a die only
after BOTH loops read stopped or idle, since this die cannot see the peer's run.

## CORRECTION 2026-12-04 (final review fixes): CE timing form, census, WAKE_RESET, host tool

- The BUFGCE CE pins carry NO timing exception (the first implementation's `-setup 4 / -hold 3`
  multicycle, ruled in the idlepwr2 ledger, is WITHDRAWN): a CE_TYPE SYNC BUFGCE samples CE at
  every edge, so the multicycle left three edges unchecked. CE_TYPE HARDSYNC is refused by
  Vivado on the VU35P (MEASURED). The card census asserts the single-cycle form and the routed
  slacks; the gated nets' loads are censused; the pwr cell's monitor handshake inputs get a
  post-synthesis census of their own. Record: docs/debugging/2026-12-04_jc-idlepwr-bufgce-ce-timing.md.
- WAKE_RESET is NOT for first silicon: it resets the USER3 control core 33 us after its B while
  the host reads the frame back over CoE for milliseconds. Unchanged in RTL; documented in
  rtl/jc_pwr_ctl.vhd and not offered by the host tool.
- The two-die host sequence is hw/jc/host/jc_pwr.py (status / clear / cfg / sleep / wake /
  monitors-sample). SLEEP is refused unless BOTH dies' token loops read not running; jc_loop and
  llmvhdl_server do not yet check the page before a START (open).
