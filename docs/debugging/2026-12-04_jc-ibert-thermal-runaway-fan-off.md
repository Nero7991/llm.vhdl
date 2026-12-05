# Jungle Cat: both dies ran away thermally under the IBERT image with the fan off (2026-12-04)

## The question

2026-12-04 18:55 EST, Jungle Cat (2x xcvu35p), IBERT G (jc_ibert_g.bit, 32 GTY at 10.3125 Gb/s,
PRBS31) loaded on both dies at ~20:30 EST 2026-12-03 for the lane map after Oren's cap rework, and
left loaded. A later TX scan failed with `No devices detected on target ...:2542`; the BMC
telemetry showed both dies at VCCINT 0.25-0.75 A and no SYSMON. Why were the dies unconfigured?

## Answer

The carrier fan was off after the rework (Oren, 2026-12-04: "I forgot to turn on the fan").
With no airflow both dies ran away thermally (leakage rising with temperature, current rising with
leakage) until each VCCINT regulator stopped answering PMBus (`Got NAK 0000000a`), most likely an
over-temperature shutdown of the regulator. The rail drop cleared the configuration; the regulators
came back later with the dies blank and cold. No damage is known; none was looked for beyond the
regulators reading normally again (0.848 V).

## Evidence (MEASURED, sqrl_bridge telemetry in its log, copied to
/mnt/storage/fk33_builds/jc_ibert/rework_2026-12-03/ibert_g103_thermal_2026-12-04.log)

Every ~820th log line (time scale not recorded; the bridge log has no timestamps):

| line | die A VRM temp, VCCINT A | die B VRM temp, VCCINT A |
|---|---|---|
| 74 | 37 C, 3.75 A | 32 C, 2.75 A |
| 1716 | 59 C, 5.00 A | 54 C, 5.00 A |
| 3354 | 75 C, 6.50 A | 72 C, 8.00 A |
| 4990 | 91 C, 9.25 A | 91 C, 14.75 A |
| 5809 | 99 C, 11.25 A | 105 C, 24.25 A |
| 7182 | 108 C, 14.25 A | NAK (regulator silent) |
| 9055 | 121 C, 21.00 A | NAK |
| 11784 | NAK | NAK |
| end (18:55 EST 12-04) | 38 C, 0.75 A, blank | 30 C, 0.25-0.50 A, blank |

The blank-die reading (both dies unconfigured, cold, VCCINT 0.848 V): die A 0.75 A, die B
0.25-0.50 A (MEASURED, regulator telemetry, 0.25 A resolution).

## Traps

- SYSMON reads -280.23 C over the bridge (the BMC refuses SYSMON_DRP); only the regulator's own
  temperature was visible, and nothing watched it. Any image left loaded needs a watcher on the
  VRM temperature (`jc_ibert/vrm_now.sh <bridge log>`), and the fan state is not visible to us.
- Nov 4 map_rate.sh reloaded a small census image ("qpll_b7_cool") after every IBERT run; the
  2026-12-03 rework_map.sh dropped that step and left IBERT running. Leave a known image
  (the card image) loaded after any IBERT session.

## Rule taken

After a rework or any physical change, check the regulator temperature within a minute of loading
any image, and keep a watcher (alert at 90 C) while an IBERT image is loaded.
