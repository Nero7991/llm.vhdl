# A tiles whose HBM port sits on a clock-region column border fail the 0.80 in-column test (B gate, 2026-11-26 to 2026-11-28)

## The question

Asked 2026-11-28 (coordinator, plan docs/superpowers/plans/2026-11-23-b-lanes-nwide.md
Task 20): why does the B gate design (hw/jc/b225, A's 24 tiles at 450 MHz plus the 27B
split B at 225 MHz, xcvu35p-fsvh2104-2L-e, Vivado 2023.2, explore directives, the card's
floorplan with pb_b_slr0 over all of SLR0 and A's pblocks nested) keep being refused by the
placed-floorplan checks, and is it congestion?

Symptoms, the four refused runs (MEASURED, each run's own build.log):

| run | NB_ENG | IP pblocks | refusal |
|---|---|---|---|
| b225_3_2026-11-26/full | 3 | soft | `ip b225_i/d_cdc in_column 0.657 outside {X5Y3:1 X7Y0:105}`, `ip b225_i/d_rs in_column 0.473 outside {X7Y0:58}` (24/24 tiles, 10/12 IP) |
| b225_3_2026-11-26/full_iphard2 | 3 | X6, X7 hard | A floorplan passed (`ip_inside 12 min_in_column 0.841 failures 0`); refused by `non-B card in SLR0 0.0844` (fixed separately: gnmx and hoisted B cells, d0eb5447) |
| b225_3_2026-11-26/full_iphard3 | 3 | X6, X7 hard | `tile 22: in_column 0.704 (min 0.80) outside {X6Y3:4 X6Y2:24 X6Y1:113 X6Y0:83}` |
| b225_1_2026-11-28/full | 1 | X6, X7 hard | `tile 17: in_column 0.784 (min 0.80) outside {X5Y3:28 X5Y2:44 X5Y1:29 X5Y0:54}` |

## The answer

Not congestion. The HBM ports of tile 17 (SAXI_19) and tile 22 (SAXI_24) sit physically
past the last slice column of the clock region Vivado assigns them (X4Y0 and X5Y0), next to
the first slice column of the neighbouring region; their port-side logic follows the port
into the neighbour, and a share test against one column fails on those two tiles at random
(the share sits near 0.80 and moves between runs). The fix (Oren, 2026-11-28): such tiles
get a pblock over their region's column AND the adjacent column on the port's side, and the
in-column test counts both columns. Derived at run time from the port site's RPM_X against
the region's slice RPM_X span (hw/jc/a450/a450_pblocks.tcl, A450PB_BORDER lines).

## The procedure

1. Read each refused run's A450PB_PLACED lines (the per-item shares, and where the outside
   sites are). Isolates which item fails and toward which column.
2. Read-only Vivado on full_iphard3's placed_refused.dcp (diag_tile22.tcl): the RPM_X of
   every BLI_HBM_AXI_INTF site SAXI_20..29 and the slice RPM_X span of regions X5Y0 and
   X6Y0; tile 22's cells outside X5, grouped by sub-hierarchy and region. Isolates the
   port's physical position from the region label.
3. The NB_ENG 1 run (Oren's decision tree) as the CONGESTION control: the same floorplan,
   SLR0 CLB sites 95.58 % -> 87.11 %. If the failure were congestion, it would go away.
4. Read-only Vivado on the NB_ENG 1 placed_refused.dcp (diag_tile.tcl): SAXI_14..25 site
   positions, X3Y0..X6Y0 slice spans, tile 17's cells outside X4.
5. Read-only probe (pbprobe.tcl) on the same checkpoint: a two-column pblock pb_a450_x4_5,
   child of pb_b_slr0, overlapping its single-column siblings, takes tile 17 and its link
   (`PBP now pb_a450_x4_5 parent pb_b_slr0 range CLOCKREGION_X4Y0:CLOCKREGION_X5Y3`): the
   overlap is accepted by Vivado.

## The evidence (raw)

    D3_SITE SAXI_20 region X5Y0 RPM_X 3344      DT_SITE SAXI_14 region X3Y0 RPM_X 2344
    D3_SITE SAXI_21 region X5Y0 RPM_X 3520      DT_SITE SAXI_15 region X3Y0 RPM_X 2520
    D3_SITE SAXI_22 region X5Y0 RPM_X 3616      DT_SITE SAXI_17 region X4Y0 RPM_X 2904
    D3_SITE SAXI_23 region X5Y0 RPM_X 3720      DT_SITE SAXI_18 region X4Y0 RPM_X 3136
    D3_SITE SAXI_24 region X5Y0 RPM_X 3880      DT_SITE SAXI_19 region X4Y0 RPM_X 3240
    D3_SITE SAXI_25 region X6Y0 RPM_X 3984      DT_REGION X3Y0 RPM_X 2080..2544
    D3_SITE SAXI_26 region X6Y0 RPM_X 4160      DT_REGION X4Y0 RPM_X 2608..3216
    D3_SITE SAXI_27 region X6Y0 RPM_X 4256      DT_REGION X5Y0 RPM_X 3248..3856
    D3_SITE SAXI_28 region X6Y0 RPM_X 4360      DT_REGION X6Y0 RPM_X 3888..4496
    D3_SITE SAXI_29 region X6Y0 RPM_X 4520

SAXI_19 at 3240 > X4Y0's last slice 3216 (X5Y0 starts 3248). SAXI_24 at 3880 > X5Y0's last
slice 3856 (X6Y0 starts 3888). SAXI_29 at 4520 > X6Y0's last slice 4496: the d_cdc/d_rs
IP chain on SAXI_29 is the same case, and it was the first run's refusal (drifted into
X7Y0). Every other port measured lies inside its region's span.

Tile 22's sites outside X5 (full_iphard3), primitives: flitq 1,893, tap 812, cbl 128, td
72, resq 51, wport 46, ...; X6Y0 1,577, X6Y1 1,302, X6Y2 271, X6Y3 26.
Tile 17's outside X4 (NB 1), primitives: wport 416, tap 262, cbl 208, e3_w 205, e4_rs 172.

SLR0 at NB 3: CLB 52,529 (95.58 %); at NB 1: 47,876 (87.11 %).

## Measured and REJECTED, do not retry

- **IS_SOFT 0 on the X6 and X7 IP pblocks alone** (full_iphard2, full_iphard3, NB 1): it
  pins the SAXI_29..31 IP in its column (ip_inside 12 every time), but does nothing for the
  tiles of a soft column whose port is on the border: tile 22 0.704, tile 17 0.784.
- **NB_ENG 1 as a congestion fix**: SLR0 CLB 95.58 % -> 87.11 %, and a tile still failed
  (tile 17 0.784). Density does not cause this refusal.

## Measurement traps hit

- A clock region's NAME (X5Y0) is not where its HBM port's logic wants to be: the BLI site
  is assigned to the region by Vivado but lies outside that region's slice span. Compare
  RPM_X, not the region label.
- The failing tile moved between runs (tile 22 0.841 -> 0.704 -> 0.814; tile 17 passed,
  then 0.784): with the share near 0.80, one passing run proves nothing.
- Two units: the refusal's `outside {...}` figures are SITES (A450PB_PLACED counts slice
  sites), the diagnosis tables are PRIMITIVES (diag_iphard3.txt D3_TILE22_OUT_GROUP,
  diag_tile17.txt DT_TILE_CELLS, summed by hand here). Do not compare them as one number.

## Open, not yet answered

- Whether ports in X0..X3 beyond SAXI_14/15 sit on borders: not measured by hand; the
  run-time rule prints every tile it widens (A450PB_BORDER) and that list is the answer.
- Whether the two-column pblocks change 450 MHz timing: no run has routed yet.
- SAXI_29's IP chain is a border port too; it is held by IS_SOFT 0 on pb_a450_x6, not by a
  two-column pblock (the ruling covers tiles only).

## CORRECTION 2026-11-28 (the run-time rule, first use: b225_3_2026-11-28/full)

The run-time rule, on all 24 tiles' ports (MEASURED, that run's build.log A450PB_BORDER),
finds FIVE border tiles, not two:

    A450PB_BORDER tile 2 SAXI_3 site BLI_HBM_AXI_INTF_X3Y0 RPM_X 736 region X0Y0 slices 48..712 adjacent X1 pblock pb_a450_x0_1 columns {0 1}
    A450PB_BORDER tile 6 SAXI_7 site BLI_HBM_AXI_INTF_X7Y0 RPM_X 1312 region X1Y0 slices 744..1288 adjacent X2 pblock pb_a450_x1_2 columns {1 2}
    A450PB_BORDER tile 11 SAXI_12 site BLI_HBM_AXI_INTF_X12Y0 RPM_X 2072 region X2Y0 slices 1320..2048 adjacent X3 pblock pb_a450_x2_3 columns {2 3}
    A450PB_BORDER tile 17 SAXI_19 site BLI_HBM_AXI_INTF_X19Y0 RPM_X 3240 region X4Y0 slices 2608..3216 adjacent X5 pblock pb_a450_x4_5 columns {4 5}
    A450PB_BORDER tile 22 SAXI_24 site BLI_HBM_AXI_INTF_X24Y0 RPM_X 3880 region X5Y0 slices 3248..3856 adjacent X6 pblock pb_a450_x5_6 columns {5 6}
    A450PB_BORDER tiles 5 pblocks 5

So the "Answer" above is narrowed, not withdrawn: the two tiles that failed are border
tiles, but being a border tile is NOT sufficient to fail. Tiles 2, 6 and 11 sit on borders
too and never failed (one-column shares, MEASURED in the committed sentinels: tile 6 0.846
on NB 1, tile 11 0.872 on full_iphard3), while non-border tile 7 reached 0.846 on the first
NB 3 run. The border position raises a tile's exposure; it does not decide the share alone.
The ruling ("tiles 17 and 22 ... every other tile unchanged") and the rule it asked for
("derived from MEASURED port positions, not a hand list") disagree on tiles 2, 6 and 11;
the run used the rule as written, so it widened five tiles. Open: whether Oren wants the
rule (five tiles) or the approved list (two).

## RESULT 2026-11-28 (b225_3_2026-11-28/full2, NB_ENG 3, --ip-hard x6,x7, five border pblocks)

The A floorplan PASSED for the first time on the B gate (MEASURED, full2.sentinels.txt):
`B225HBM_PLACED pblocks 13 tiles_inside 24 ip_inside 12 min_in_column 0.926 failures 0`.
The five two-column tiles read 1.000; the lowest single-column tiles were 21 (0.926), 18
(0.935) and 16 (0.943). The overlap of pb_a450_x5_6 with the hard pb_a450_x6 placed without
complaint. (The first attempt, full, placed identically, placement checksum 19447c09f in both,
and died in jcc_b_placed on removed leaf cells: fixed in 9c56f48e, not a floorplan matter.)
The gate was then refused by a different check, the non-B card share in SLR0 (0.0553, max
0.01): 33 primitives, all of them the gate's stand-in job source bstub (bp.k LUT6 31, bp.st
LUT6 2, all in X2Y3; diag_nonb_full2.txt). full_iphard3's checkpoint holds the same 33
(probe_bplaced2.txt), so it would have been refused there too. No route has run.

## CORRECTION 2026-11-29 (b225_3_2026-11-29/full: a non-border tile fails)

Same command as full2 (NB 3, --ip-hard x6,x7, five border pblocks; only the post-placement
bstub exclusion added, b1e6ea2d). Refused at the A floorplan (MEASURED, full.sentinels.txt):

    B225HBM_PLACED pblocks 13 tiles_inside 23 ip_inside 12 min_in_column 0.775 failures 1
    B225HBM_PLACED_BAD tile 21: primitives 8767 unplaced 0 in_column 0.775 (min 0.80) outside {X6Y3:17 X6Y2:69 X6Y1:62 X6Y0:27}

Tile 21's port SAXI_23 is RPM_X 3720, INSIDE X5Y0's span 3248..3856 (diag_tile21.txt): not
a border port. Its primitives outside X5 (all in X6): flitq 1,167, tap 778, cbl 480, td 71,
wport 56: the same port-side groups that left tiles 17 and 22. In full2 the same tile read
0.926. So the border-port answer above is WITHDRAWN as the explanation of the refusals:
border position widens exposure but the share of tiles next to a busy neighbouring column
(X5: tiles 18..21 plus the two-column pblocks of 17 and 22) moves by 0.15 between two runs of
the same design, across the 0.80 threshold.

Why two runs of one command placed differently (run_divergence.txt): the top-level synthesis
checksum matches (e2c4ac8e) and the floorplan sentinels are byte-identical, but the
out-of-context netlist of hbm_sc (the HBM smartconnect) differs (2276b12c vs d79e8b47), and
opt_design starts from a different netlist (21b6ce86d vs 216c033db). The cause of the
hbm_sc difference was not determined (IP cache use is a candidate, not measured).

Trap: one pass (full2, min 0.926) was taken as the fix working. It was one sample.

Open, not yet answered:
- whether the 0.80 per-tile share is the right gate for X5/X6 tiles at this density (SLR0
  CLB 93.29 % placed here), or whether the tiles need hard pblocks;
- why hbm_sc's OOC netlist is not reproducible between runs.
