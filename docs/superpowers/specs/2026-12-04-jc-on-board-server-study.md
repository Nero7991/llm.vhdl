# Study: an on-board UI/API server for the Jungle Cat, and a faster weight path

Oren, 2026-12-04: "Do we have a way for the UI/API server to run on the board itself?" (chose:
explore the on-board options first) and "could the JTAG pins support normal comms from the BMC?
Could we then load the weights faster possibly?" Design study only; nothing here changes hardware.

## 0. Answer up front

- **The JTAG path is already the "normal comms" path, and it is at its ceiling.** Every weight
  load goes BMC -> JTAG -> USER4 -> HBM at 2.50-2.68 MB/s (MEASURED); the BMC's shift engine
  tops out near 2.75 MB/s (DERIVED, board README section 6). A 27B pair load is ~1 h 50 min.
- **There is a second BMC-to-FPGA link we have never used: the UART** (`uart_rx` E10,
  `uart_tx` E11 on every module), which `sqrl_bridge` exposes as a TCP serial port (2000). It is
  far too slow for weights but plenty for a chat API (a few hundred bytes per token). Its rate is
  not measured.
- **No network reaches the FPGA without hardware work.** The only GTY lanes with power go die to
  die; the BMC is a 10/100 STM32F765 running closed firmware with one open port (CoE, 21363).
- **Recommended order:** (1) measure the UART (no hardware, low risk); (2) if it works, an
  on-die tokenizer + request FSM that serves a line protocol on the UART, so a dumb TCP relay is
  the whole host; (3) for faster weights, an RMII Ethernet PHY on the seven LED pins (hardware
  rework, Oren's call), ~11.5 MB/s, 4.3x today; (4) never reflash the BMC.

## 1. What can reach the FPGA today (board README section 11, vendor XDC)

| path | from | rate | state |
|---|---|---|---|
| JTAG chain (USER3/USER4 BSCAN) | BMC, CoE TCP 21363 | 2.68 MB/s best (MEASURED) | in use: loader, broker, control |
| UART E10/E11 | BMC, bridge TCP 2000 | unknown | never used by our designs |
| I2C PMIC E9/F9, global B9/B10 | BMC/PMIC | ~100-400 kbit/s | do not drive (shared) |
| `jcm_sync` H12 | BMC chain | GPIO | do not drive |
| GTY 124-127 | the other die only | 10.3 Gb/s x 4 each way (MEASURED 2026-12-04) | die-to-die |
| LED pins x7 (bank 67, 1.8 V), dead clock inputs G10/F10, F13/F12 (LVDS-capable) | carrier pads | ~100-250 MHz per pin class | candidates for bodge wires |

## 2. Options

### 2a. UART API (no hardware)

The FPGA serves a line protocol on the BMC UART; the host side is `sqrl_bridge` (or our CoE
client, if the UART rides the same CoE socket; to be checked) plus a TCP-to-HTTP relay of a few
lines. Needs on the die: a request FSM (or a small soft CPU, e.g. MicroBlaze-V) owning the token
loop, the tokenizer (BPE encode: merges table ~248k entries in HBM; decode is a table lookup),
the chat template, and a KV/prompt-cache policy (the CONTINUE mode under review is the
primitive). Risk: low (read the UART rate first). Value: the host shrinks to a relay; the
"self-contained" goal is met except for the TCP endpoint, which on this carrier only the BMC
side can provide.

### 2b. RMII Ethernet on the LED pins (hardware rework)

RMII needs exactly seven signals without MDIO (REF_CLK, TX_EN, TXD0, TXD1, CRS_DV, RXD0, RXD1),
and the module has seven LED pins in bank 67. A LAN8720-class module bodged onto the LED pads
(LED or series resistor removed) gives a 100 Mbit/s port owned by the FPGA. Weight loading over a
UDP stream into HBM is simple RTL (no CPU): ~11.5 MB/s, 4.3x today (DERIVED from 100 Mbit/s
minus framing). An HTTP server needs TCP: a soft CPU with lwIP, or a hardware TCP offload core.
Open: the LED pins' carrier routing (series resistors, whether pads are reachable, trace
lengths), 1.8 V I/O versus the PHY's 3.3 V (needs a PHY with 1.8 V VDDIO or level shifting),
and per-module wiring (two PHYs, or one die forwarding to the other over the lanes).
Gigabit (RGMII) needs 12 signals: does not fit the LED pins alone.

### 2c. Custom BMC firmware (not recommended)

The STM32F765 (2 MB flash, 512 KB RAM, LAN8742 PHY) could run lwIP and an HTTP server, and its
SD card could even stream weights. But replacing SQRL's firmware loses CoE/JTAG loading unless
reimplemented from the reverse-engineered protocol, the DFU path is unexplored, and a failure
leaves no way to configure the FPGAs. This touches flash: Oren's decision, and the risk is not
worth a 100 Mbit/s ceiling that 2b reaches without touching the BMC.

### 2d. Keep the weights resident (complements everything)

HBM keeps its contents while powered. With the idle-power levers (engine clock gating + HBM
self-refresh, spec 2026-12-03-jc-idle-power-design.md, ~9-11 W saved per pair, ESTIMATE) the
board can stay powered and loaded; the load becomes a once-per-power-loss cost.

## 3. First step (no hardware change)

Measure the UART: a tiny bitstream that loops back E10 -> E11 and counts bytes, opened through
the bridge's TCP 2000; record the BMC-side baud and whether it shares the CoE socket. Main
session only (it loads a bitstream). If the rate is at least ~10 kB/s, 2a is viable.

## 4. Open, not determined

- The UART's rate and framing, and whether the BMC exposes it without `sqrl_bridge`.
- LED pin routing on the module/carrier (needed for 2b).
- Whether the secondary SPI flash on the module (AV28 ...) could hold a small boot image (it
  cannot hold weights).

## 5. Addendum 2026-12-04: a small companion board on the lanes (Oren: "much less powerful, like a
RaspPi, but that can connect to the FPGA lanes"; "a board with PCIe should be able to do that?")

**PCIe hard blocks next to the powered quads (MEASURED, Vivado 2023.2 get_sites on
xcvu35p-fsvh2104-2L-e, run on the BC-250):** PCIE4CE4_X0Y0 in clock region X0Y0 (beside
GTYE4_COMMON_X0Y0 = quad 124) and PCIE4CE4_X0Y3 in X0Y3 (beside quad 127), both SLR0. The other
three (PCIE4CE4_X1Y0, X1Y1, PCIE40E4_X0Y0) sit by the X1 column / SLR1, whose GT rails are off.

So the die can be a PCIe endpoint on an empty cap pair, with a Pi 5 / CM5 / RK3588 board as root
complex, reusing the FK33 XDMA host path. Needed: (1) a 100 MHz MGTREFCLK (from the companion's
PCIe REFCLK into the X1/X2 site pads; GTGREFCLK is not an option for the PCIe IP); (2) the PCIe IP's
lane-0 channel in quad 124/127 must be an EMPTY pair (not yet checked); (3) series AC caps in the
JC-TX wire, not on the original pads (stub to the other die); (4) PERST# to a free pin or a rescan.
Rates (DERIVED): Pi 5 Gen2 x1 ~400 MB/s, Gen3 (unofficial) ~800 MB/s. The Pi's single lane then
cannot also serve its NVMe HAT (USB3 SSD or a PCIe switch instead). The other die is fed over the
die-to-die lanes. Gigabit Ethernet (1000BASE-X/SGMII on a copper SFP) needs no refclk bodge, but is
110 MB/s and needs a new UDP protocol; PCIe reuses the existing host stack.

**PCIe lane 0 (MEASURED, Vivado 2023.2 pcie4c_uscale_plus x1, 8.0 GT/s, generate_target on the
BC-250, pcie_blk_locn X0Y0 and X0Y1):** the IP's default quad is GTY_Quad_127 and its GT XDC places
the single lane on GTYE4_CHANNEL_X0Y15 (quad 127, channel 3 = lane 15). Lane 15 is an odd lane with
EMPTY cap pads on both dies (the die-to-die links use 12 and 14). Each die's x1 link therefore uses
its own lane-15 TX pair (the pads of the 15 -> 15 lane it drives) and its lane-15 RX pair (the pads
of the lane driven by the other die's 15). Whether the IP accepts another quad (124) was not tried.

**Companion candidates (from Oren, 2026-12-04):** Jetson Orin Nano Super 8 GB (M.2 Key-M x4 and x2,
Key-E x1, from memory, to confirm on his carrier: one link per die plus NVMe; Ampere GPU for speech)
is preferred over the Arduino VENTUNO Q (product page read 2026-12-04: Dragonwing IQ-8275, 16 GB,
64 GB eMMC, 2.5 GbE, one M.2 NVMe slot PCIe Gen4, lane count not stated: one die direct, the other
fed over the die-to-die lanes). A bodge will not carry Gen4; expect Gen2/Gen3.

## CORRECTION 2026-12-04 (later the same day): PCIe on the cap pads is NOT possible

Withdrawn: "each die's x1 link uses its own lane-15 TX pair and lane-15 RX pair". The 16 carrier
pairs are each one direction only (MEASURED, 2026-12-04_jc-lane-map-after-cap-rework.md: die A TX
on 0-7 -> die B RX 0-7, die B TX on 8-15 -> die A RX 8-15; 16 pairs = 32 pads, no other
die-to-die routing). So on die A, channels 0-7 have a carrier trace on TX only and channels 8-15
on RX only; die B mirrors it. PCIe ties a lane's TX and RX to ONE GT channel (lane 0 = channel
X0Y15), so no channel has both directions on the pads. A custom protocol can use TX on one channel
and RX on another, as the die-to-die link already does: Ethernet (1000BASE-X/SGMII or 10GBASE-R
with a hand-configured GT pair instead of the stock one-channel IP) or Aurora. Proposed host port:
lane 7 (TX) and lane 15 (RX) on each die, each die using its own side of those two pairs; the TP
set stays within lanes 0-6 and 8-14 (Oren 2026-12-04: up to 7 lanes each way). The companion
(Jetson Orin Nano Super preferred) connects over Ethernet (RJ45 to a copper SFP, or a 10G NIC in an
M.2 slot), not PCIe. Open: whether lanes 7/15 are the hard-to-reach pairs near the connector.

## CORRECTION 2026-12-04 (second): PCIe with split channels is plausible, not impossible

Withdrawn: "PCIe on the cap pads is NOT possible" (the first correction). It is impossible with the
stock IP's GT placement (one channel for TX and RX), not in principle. Oren asked: wire RX and TX
to different channels and do the necessary logic in fabric. The protocol stays in the hard
PCIE4CE4; its PIPE interface runs through fabric to soft-instantiated GTs, and the IP can put the
GT wizard in the example design. So die A could use channel 7 TX-only and channel 15 RX-only (die B
15 TX / 7 RX), with the PIPE rate controls fanned to both channels, the TX channel's user clock
driving the RX channel across quads (125 -> 127), and RX detect / electrical idle / Gen3 EQ split
along TX/RX lines. Refclk: the companion's 100 MHz into a fabric pin (dead carrier clock inputs
G10/F10) -> MMCM -> GTGREFCLK, out of spec (UG578 "internal testing only") but the path the
die-to-die link already uses; aim at Gen1/Gen2. Expected Gen2 x1 ~400 MB/s (DERIVED).
First check, no hardware: generate the IP with GTs in the example design, re-LOC them to split
channels 7/15, and run implementation (place, route, timing). Not run yet.

## CORRECTION 2026-12-04 (third): every lane is wired in both directions

Withdrawn: the first correction's premise that "the 16 carrier pairs are each one direction only"
and "16 pairs = 32 pads, no other die-to-die routing". The carrier routes all 16 GT lanes of each
module in BOTH directions, module 1 TX n -> module 2 RX n and module 2 TX n -> module 1 RX n, each
through a pair of 0.22 uF series caps: 32 pairs, 64 cap sites. The 8 fitted on 2026-12-03 are 4 from
each direction group (one group sits under each die). 0.22 uF is the PCIe TX coupling value.

Consequences:
- PCIe x1 needs no split channels: on die A, lane 15's TX pads (A -> B group, die A side of the
  caps) and lane 15's RX pads (B -> A group, die A side of the caps) are the same GT channel
  (X0Y15), so the stock pcie4c IP placement (locn X0Y1, quad 127, channel X0Y15) applies as is.
  The split-channel feasibility build is replaced by a stock x1 build on lane 15. The companion's
  100 MHz must still reach a refclk input (PCIe uses the host's clock).
- TP: up to 16 lanes each way exist physically; how many to fit is a soldering choice (Oren:
  up to 7 each way, lane 15 kept for the host port).
- The X1 site is a 156.25 MHz oscillator feeding a 1:4 LVDS clock buffer whose four AC-coupled
  outputs reach both modules' GT refclk inputs. Fitting it replaces the out-of-spec GTGREFCLK
  path for the die-to-die link: the first thing to try for the six lanes near 1e-6 and for the
  link-downs (2026-12-02_jc-lane-linkdown-analysis.md).
