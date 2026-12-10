# 2026-12-10: why the TP link's RX lanes fall together and take 0.1-10 ms to return (code, simulation and recorded data only)

## The question

Verbatim from the brief, 2026-12-10: "Investigate why the Jungle Cat TP link's RX lanes fall
together and take 0.1-10 ms to come back, and propose an RTL or core-configuration change that
shortens or prevents whole-direction outages." Questions: (1) what in the Aurora simplex core (or
our wrapper's reset logic) sets the 0.1-10 ms RX recovery time, with file:line, and is there a
supported setting or wrapper change that brings it to tens of microseconds; (2) why several RX lanes
of one die drop within 10 us of each other, separating what the RTL couples from what it cannot;
(3) the smallest change that turns a whole-direction outage into a single-lane fall or shortens
recovery. Also: is JCTP3_RESEND `unattributed` (~99.6% of `resent`) a units mismatch or a real
uncounted resend path.

Build and symptom: jccard_x1 (x1 0d811a06: c-levers + link-diag counters v3 + norm-fuse), Jungle
Cat, both VU35P dies, 4 TX + 4 RX Aurora 64B66B TX/RX_Simplex 1-lane cores per die at 10.3125 Gb/s
(RX user clock 161.13 MHz), clk_core 125 MHz, T_RTO 20 us, T_HB 2 us. Silicon runs s7x1_r{1,2,3}
(positions 1..500, three repeats), compared with s7clev1, s7clev1b, s7clev1c. p500 per die: 2,031 to
2,380 whole-direction RX outages (`rxdn_n`), mean 1.25-1.47 ms, max 1.96-2.56 ms; 1.7-3.6
exchanges over 1 ms per GO. No hardware and no Vivado were used: generated IP sources and logs
read from disk, GHDL, tclsh, Python, and the recorded counter pages.

## The answer

1. **Recovery time: the core's RX block-sync window, SH_CNT_MAX = 60000 sync headers.** A lane
   that has lost block lock is down until it sees one whole window of 60000 sampled sync headers
   with NO invalid header (any invalid header while acquiring slips the gearbox and restarts the
   count). The FSM samples one header every other RX user clock, so one window is >= 2 x 60000
   cycles = **0.745 ms at 161.13 MHz (MEASURED in a model of the FSM: 777 us from a burst to
   relock)**, and an error during re-acquisition restarts it. That is the floor and the 1-10 ms
   tail of the silicon fall durations (no fall under 100 us in any dn_hist; outages 1.25-1.47 ms
   mean). It is a `localparam` in the generated wrapper, not an IP parameter: no supported setting
   reaches it without side effects (C_EXAMPLE_SIMULATION also shortens the hot-plug timer, the TX
   lane-init count and the periodic channel-bond interval to 6080 user clocks, about 10% of TX
   bandwidth). Our wrapper's reset logic plays no part during a run (it only asserts on host
   writes or an MMCM unlock, and the lock counters show none). Confidence: high on the mechanism
   (code + the floor in the data), medium on the share of the 1-10 ms tail (needs a fall-duration
   histogram finer than the page's bins).
2. **Why lanes fall together: nothing in the RTL couples them during a run; the coupling is
   physical and common to a die.** pma_init, reset_pb and per-core resets come only from host
   register writes or gtg_locked (gtg_fell = 0, qpll_fell = 0, hard_err = 0, rxbuf_err = 0, CORE_RST
   = 0 on every x1 page). The per-fall soft-error count (28-36 RX user-clock cycles per lane-up fall,
   just under 2 x 16) says a fall is a DENSE burst of invalid headers (~31 blocks in a row, the
   16-sample threshold reached at once), not a slow accumulation. Bursts that hit several lanes of
   one die within 10 us, at rates that rise with fabric activity (per bitstream) and temperature,
   point at a shared analog cause: every quad's QPLL is fed from a fabric MMCM through GTGREFCLK
   (UG578: internal testing only), and the SLR0 GT quads 124-127 share their MGTAVCC/MGTAVTT
   supplies (rails read in docs/debugging/2026-11-03_jc-gty-slr1-unpowered-qpll-control.md). The
   recorded data cannot separate refclk jitter from supply noise. Confidence: high that the RTL
   does not couple them, medium on "shared analog", low on which.
3. **Proposed change: JC_AUR_SHCNT=1024, a card-build lever that rewrites the generated
   SH_CNT_MAX literal from 60000 to 1024 in the eight TP cores** (no RTL change, no IP
   regeneration). In the model, the same 1.2 us burst costs 22 us (1024) or 9.5 us (64) instead of
   777 us, and a noisy tail after the burst (one error every 248 us) keeps the 60000 window down
   for the whole tail but does not touch 1024 or 64. A whole-direction outage would then be shorter
   than T_RTO (20 us) plus a hunt, i.e. about the cost of a single-lane fall today. Built and tested
   behind the lever (default off: byte-identical generator output, no file touched in the build);
   it can go into the next card build. Silicon confirmation: `rxdn_max_us` and `rxdn_cyc/rxdn_n`
   falling from ~2 ms / ~1.3 ms to tens of microseconds, the per-lane dn_hist moving into the
   lt100us / lt16us bins, ex_hist lt10000us per GO falling toward 0, with crc and rs_rto watched
   (the shorter window also lets a marginal lane stay up; see the risks).
4. **`unattributed` is not a units mismatch.** Both `resent` and the cause counters count frames,
   incremented at the same trailer (rtl/tp_link.vhd:733-734). The 256x near-fit on die A r1 is a
   coincidence: die B r1 gives (2744+2353+1740) x 256 = 1.750M against 1.457M, and p1 gives
   (7+7+5) x 256 = 4,864 against 10,494. In simulation the identity holds on EVERY cycle in every
   fault case (new per-cycle check, below). On silicon ~5 resends per chunk carry no cause,
   regularly (25.8 per message at p125 and p500, 41 at p1), and about half of them reach the peer
   as duplicates. So the silicon link resends without a cause that the VHDL can produce: a
   simulation/silicon divergence, NOT determined (open list). No host formula or counter change
   was made; a per-cycle identity check was added to the tp_link gate benches.

## The procedure

1. **Read the generated core** (jccard_x1, `/mnt/storage/fk33_builds/jccard_x1/proj/jc_card.gen/
   sources_1/bd/jcc/ip/jcc_aurtp6_0/`; the eight cores differ only in names). What each file decides:
   - `jcc_aurtp6_0/example_design/gt/jcc_aurtp6_0_wrapper.v:362`
     `localparam SH_CNT_MAX = EXAMPLE_SIMULATION ? 16'd64 : (BACKWARD_COMP_MODE2) ? 16'd64 : 16'd60000;`
     and `:364` `SH_INVALID_CNT_MAX = 16'd16`, passed to the block sync at `:1300-1304`.
   - `jcc_aurtp6_0/src/jcc_aurtp6_0_block_sync_sm.v` (the FSM, 6 one-hot states): SH_VALID at
     count = max goes to SYNC_DONE only with the invalid count zero, else (unlocked) SLIP;
     SH_INVALID slips at once when BLOCKSYNC_OUT is low; BLOCKSYNC_OUT is set in SYNC_DONE and
     cleared in SLIP. Each sample is TEST_SH then SH_VALID/INVALID: two cycles minimum.
   - `jcc_aurtp6_0_core.v:216` `localparam BACKWARD_COMP_MODE2 = 1'b0` ("reduce RXCDR lock time,
     Block Sync SH max count, disable CDR FSM in wrapper"); `:73` `PERIODIC_CB_COUNT = 163839`.
   - `src/jcc_aurtp6_0_rx_lane_init_sm_simplex.v:214-263`: READY -> BEGIN on RX_LOSSOFSYNC
     (= not BLOCKSYNC_OUT), RST for 8 cycles (`count_8d_done_r`, :334) which resets the block sync
     through `new_gtx_rx_pcsreset_comb` (wrapper.v:873, fabric logic only, no GT reset), ALIGN
     until block lock, POLARITY, READY. Microseconds.
   - `src/jcc_aurtp6_0_rx_channel_init_sm_simplex.v:199-205`: channel up after REMOTE_READY, which
     `src/jcc_aurtp6_0_sym_dec.v` raises after 7 received IDLE blocks. Microseconds on our lanes
     (heartbeats every 2 us leave idles).
   - `src/jcc_aurtp6_0_cbcc_gtx_6466.v:560-578`: the hot-plug counter, a link reset after 2^24
     init_clk cycles (134 ms at 125 MHz) without a received CC. Far above every recorded fall;
     not the timer.
   - wrapper.v:1430-1462, the CDR-reset FSM: one RX datapath reset after the first block lock
     following pma_init or a hot-plug reset, then DONE for good. Not in the steady-state path.
   - `src/jcc_aurtp6_0_reset_logic.v`: LINK_RESET reaches RX_SYSTEM_RESET only; a hard error
     (RXBUFERR) resets the RX GT datapath through `hard_err_rst_int` (wrapper.v:689-707). The
     pages show hard_err = 0 and rxbuf_err = 0 on every core.
2. **Read our side**: rtl/jc_tp_top.vhd:585-597, 643-755 (reset_pb per core = host LINK_RST bit
   or tp_card_link's cfg_core_rst or not gtg_locked; pma_init = host PMA_INIT bit or not
   gtg_locked); hw/jc/card/gen_jc_card.py:1433-1488 (tx_reset_pb and rx_reset_pb both from
   aur<k>_reset_pb; pma_init shared; the SupportLevel-0 core takes its quad partner's COMMON and
   TX user clock). Nothing asserts during a run unless the host writes it or the MMCM unlocks.
3. **Compare with C_EXAMPLE_SIMULATION**: diffed a sim-mode and a card-mode generation of the same
   core on disk (`/mnt/storage/fk33_builds/jc_link_t5/l1` vs `l1card`, both 10.3125 Gb/s): the sim
   core sets EXAMPLE_SIMULATION = 1 in core/cbcc/tx lane files, PERIODIC_CB_COUNT 6080 (vs
   163839), support DLY_FACTOR 10 (vs 16). Controls for: which side effects the only supported
   knob brings.
4. **Model the FSM and measure re-lock time** (sim/aurora_bsync_model.vhd, my own behavioural
   model of the rules in step 1, not a copy; sim/tb_aurora_bsync.vhd, a gate row). Three models
   (SH_CNT_MAX 60000, 1024, 64) on one line, RX user clock 161.13 MHz, header valid 32 of 33
   cycles, wrong alignments valid with probability 1/2, 1-bit gearbox slip with a 16-cycle wait.
   Cases: C0 cold lock, C1 a 200-cycle dense burst, C2 sparse single errors every 5,000 cycles,
   C3 the burst then single errors every 40,000 cycles for 400,000 cycles. Controls for: the error
   pattern (all three windows see the same line).
5. **Teeth**: model mutants MUT 1 ("an invalid header while acquiring does not slip at once") and
   MUT 2 ("a locked lane falls only on 16 invalid headers in a row"), each with its attribution
   control (the killing CHECK_MASK bit off).
6. **Silicon data**: every s7x1_r* and s7clev1* `4x4_p*.tp3.json` and `.status_after.txt`
   (JCTP3_OUTAGE / RESEND / DNEDGE / LOCKS / RXDIAG lines). Per run: ex_hist >= 1 ms per GO,
   per-lane falls and dn_coinc, rxdn mean and max, lock and hard-error counters, soft-error cycles
   per lane-up fall.
7. **Resend identity**: read rtl/tp_link.vhd's every write of ck_pend, ck_sent, ck_why, ln_why,
   k_txr and k_rs (lines 507, 528-529, 566-567, 646-657, 686-696, 728-736, 797-800, 1136-1137).
   Then a per-cycle monitor of sum(c_tx_resent) = sum(c_rs_*) per die: in scratch on tb_tp_link
   (15 fault cases) and on tb_tp_card_link (C1-C5 through the real wrapper, page words read back),
   also with periodic TX stalls (a 3.8 us hold every ~1 ms and 20 ns holds every 31 us, the shape
   of Aurora's channel-bond and CC insertion) and at the card shape (BKLOG=1, 125 MHz). The monitor
   is now in sim/tp_link_bench.vhd (generic RSID, default on), with mutant D8 and its control.
8. **The build lever** (hw/jc/link/aurora_shcnt.tcl; hw/jc/card/gen_jc_card.py JC_AUR_SHCNT;
   build_card.tcl; run_card.sh), checked against the real x1 wrappers read-only (one-line diff)
   and by hw/jc/card/test_aurora_shcnt.py under tclsh with stubbed Vivado commands.

## The evidence

### Re-lock time, model (MEASURED, GHDL 1.0 mcode, `regress.sh --only aurora_bsync --jobs 1`: PASS 1)

```
C0 cold lock SH_CNT_MAX=60000: 124750 cyc (774 us) slips 49
C0 cold lock SH_CNT_MAX=1024:    3143 cyc (20 us)  slips 49
C0 cold lock SH_CNT_MAX=64:      1138 cyc (7 us)   slips 49
C1 burst 200 cyc SH_CNT_MAX=60000: falls 1, down 125140 cyc (777 us)
C1 burst 200 cyc SH_CNT_MAX=1024:  falls 1, down   3519 cyc (22 us)
C1 burst 200 cyc SH_CNT_MAX=64:    falls 1, down   1529 cyc (9 us)
C2 sparse 1/5000 SH_CNT_MAX=60000: falls 1, down 509998 cyc (3165 us)   (never relocks while errors last)
C2 sparse 1/5000 SH_CNT_MAX=1024:  falls 0
C2 sparse 1/5000 SH_CNT_MAX=64:    falls 0
C3 burst + tail SH_CNT_MAX=60000 (tail part): falls 1, down 399964 cyc (2482 us of 2482)
C3 burst + tail SH_CNT_MAX=1024 (tail part):  falls 1, down 3477 cyc (22 us)
C3 burst + tail SH_CNT_MAX=64 (tail part):    falls 1, down 1506 cyc (9 us)
C3 after the tail SH_CNT_MAX=60000: relocked 125155 cyc (777 us) after the last tail error
PASS: tb_aurora_bsync checks=29 MUT=0 CHECK_MASK=15
```

A burst slips the gearbox one bit off the block boundary, so every re-lock includes a hunt of 65
alignments (~1,000-1,500 cycles); the rest is one clean window.

Mutants (MEASURED, same bench):

```
MUT=1 MASK=15: FAIL, 5 checks (C0 60000 and 64 bounds, C1 64 bound, C3 64 and 60000-after-tail)
MUT=1 MASK=0:  PASS (attribution control: the kills are the bound checks)
MUT=2 MASK=15: FAIL, 1 check (C2: SH 60000 falls and never relocks while the sparse errors last)
MUT=2 MASK=11: PASS (attribution control: bit 2, C2, is the only check that sees MUT 2)
MUT=1 MASK=4:  PASS (C2 alone does not see MUT 1: reported, not hidden)
```

### Silicon (MEASURED counter pages; per-GO and per-fall ratios DERIVED)

```
run                 die  ex>1ms/GO  RX falls per lane            coinc/falls  rxdn_n  rxdn mean
s7clev1   p500       A    1.91      [5078, 5799, 2074, 1880]     0.80         -       -
s7clev1   p500       B    1.91      [2066, 2040, 1930, 1814]     0.91         -       -
s7clev1b  p500       A    1.70      [4264, 4834, 1738, 1643]     0.81
s7clev1c  p500       A    2.46      [5658, 6220, 2640, 2493]     0.82
s7x1_r1   p500       A    3.56      [6341, 7062, 3261, 3086]     0.82         2091    1267 us
s7x1_r1   p500       B    3.58      [2985, 2904, 2847, 2731]     0.92         2035    1277 us
s7x1_r2   p500       A    3.21      [6387, 7105, 3283, 3105]     0.82         2091    1245 us
s7x1_r3   p500       A    3.11      [6671, 7445, 3655, 3430]     0.81         2380    1262 us
s7x1_r1   p1 (2 GO)  A    3.50      [54, 65, 10, 14]             0.54         8       1312 us
s7x1_r1   p1 (2 GO)  B    4.00      [11, 10, 14, 14]             0.86         8       1260 us
```

rxdn_max_us, p500: r1 1961.9 / 2027.5, r2 2341.6 / 2290.5, r3 2489.1 / 2559.3 (A / B).
Every x1 page: `JCTP3_LOCKS qpll_fell=0x0 gtg_fell=0`, `core_rst=0x0`, every core `hard_err=0
rxbuf_err=0`. Fall durations, x1 r1 p500 die A ch12 dn_hist: lt100us 0, lt1000us 1179, lt10000us
5148, above 0 (the other lanes the same shape; no fall below 100 us anywhere).

Soft-error cycles per lane-up fall (RXDIAG, x1 r1 p500): die A ch8 95933/3334 = 28.8, ch10 28.5,
ch12 258231/7101 = 36.4, ch14 35.2; die B ch0 87454/3064 = 28.5, ch2 28.7, ch4 28.7, ch6 28.3.

DNEDGE (TX lane lane_dn rising edges) mirrors the peer's RX falls: die B TX lanes 0/1 6,677 /
7,045 against die A ch12/ch14 RX falls 6,426 / 7,187 (tp_link) and 7,101 / 8,049 (core lane-up);
die B lanes 2/3 3,005 / 2,648 against die A ch8/ch10 3,270 / 3,093. Die B's lanes 0,1 fall more
because they feed die A's two weakest receivers (the 2026-12-08 record's idle 15-20/s lanes).

### Resends (MEASURED)

```
s7x1_r1 p500 A  resent=1655293 rto=3770 failover=1427 reup=1245 txdrop=0 unattributed=1648851
s7x1_r1 p500 B  resent=1457231 rto=2744 failover=2353 reup=1740 txdrop=0 unattributed=1450394
s7x1_r1 p125 A  resent=416658  (16128 messages: 25.8 per message)
s7x1_r1 p1   A  resent=10494   rto=7 failover=7 reup=5 (256 messages: 41 per message)
x1 r1 p500 TX data per die = 320,640 = 64,128 messages x 5 chunks exactly; peer RX dup:
  A receives 675,544 dup (B resent 1,457,231), B receives 823,893 dup (A resent 1,655,293)
```

GHDL identity monitor (scratch, then sim/tp_link_bench.vhd):

```
tb_tp_link (15 cases, 4010 faults): 0 mismatching cycles, PASS checks=195
tb_tp_card_link C1-C4 page words (data / resent / rto,fo,reup,drop):
  C1 64/0/0,0,0,0   C2 64/5/5,0,0,0 and 64/3/3,0,0,0   C3 64/0   C4 192/1/0,1,0,0
  with periodic TX stalls: identical;  BKLOG=1 (card shape, 125 MHz) C7: 80/0/0,0,0,0
mutant D8 (RTO cause not tagged), RSID=1: FAIL, 124477 die-cycles differ
mutant D8, RSID=0 (attribution control): PASS checks=194
```

## Measured and REJECTED (do not retry)

- **"The hot-plug link reset sets the recovery time."** 2^24 init_clk cycles = 134 ms
  (cbcc_gtx_6466.v:576); every recorded fall is under 100 ms (dn_hist lt100000us and above are 0).
- **"Our reset or relink logic resets the lanes together."** No reset source asserts during a run:
  gtg_fell 0, qpll_fell 0 (pma_init or a QPLL loss would show), CORE_RST 0, LINK_RST and PMA_INIT
  only on host writes (rtl/jc_tp_top.vhd:585-597).
- **"A hard error resets the GT RX datapath and couples lanes."** hard_err 0 and rxbuf_err 0 on
  every core of every x1 page.
- **"The lane or channel init FSMs, the polarity check or REMOTE_READY take milliseconds."** They
  take cycles to microseconds (step 1); the periodic channel-bond interval (163839 user clocks,
  1.02 ms) could only matter if a lane carried no idle runs, and our lanes carry heartbeats every
  2 us.
- **C_EXAMPLE_SIMULATION = true as the vehicle for a short window.** It does give SH_CNT_MAX 64,
  but also PERIODIC_CB_COUNT 6080: a 38-block channel-bond sequence (~608 user clocks, TX tready
  low) every 6080 clocks is ~10% of each lane's TX bandwidth (DERIVED from tx_ch_bond_code_gen:
  TOTAL_CB_COUNT 38, INTER_CB_GAP 15), plus a 2^20-cycle hot-plug timer and shortened reset delays
  meant for simulation.
- **"resent counts beats, the causes count chunks."** Both count frames at the same trailer
  (tp_link.vhd:733-734); die B r1 (1.750M predicted vs 1.457M) and p1 (4,864 vs 10,494) reject the
  256x fit.
- **"The real Aurora's tready stalls (CC, channel bond) cause the uncaused resends."** tb_tp_card_link
  with periodic stalls and at the card shape: resent 0 in clean cases, identity exact.

## Measurement traps hit

- **tclsh on stdin exits 0 after an uncaught error and keeps going**; the first version of
  test_aurora_shcnt.py read the return code and passed refusals as successes. The tests now wrap
  the script in `catch` and require an explicit OK line.
- **regress.sh's PASS pattern is `\bPASS\b`**: a verdict line `TB_AURORA_BSYNC_PASS` is a word
  with underscores and reads as NOVERDICT. The bench prints `PASS: tb_aurora_bsync`.
- **A first C3 check measured the 60000 re-lock from the end of the tail run, not from the last
  error**; the last tail error was 39,800 cycles before the end, so the model relocked "85k cycles
  after the tail", which looked short. The check now measures from the last injected error (777 us).
- **`dn_coinc` within 10 us does not say all four lanes fell**; `rxdn_n` does (a whole direction
  down). Per-lane falls and rxdn_n differ by about 3x on die A.
- **soft_err_cycles counts only while the lane is up** (RX_ENABLE_ERR_DETECT), so errors during
  re-acquisition are invisible to it; 28-36 per fall is the burst that took the lane down, not the
  tail that keeps it down.

## Risks of the proposed change (JC_AUR_SHCNT)

- **Unsupported edit of a generated output product.** The build refuses unless exactly one line of
  the expected form holds 60000 in each of the eight wrappers, rewrites only the digits, reads the
  file back, and after the IP synthesis runs refuses unless each run's .vds synthesized
  `jcc_aurtp<k>_0_WRAPPER` from the patched path and the file still holds the new value. An IP
  version change that moves the line makes the build refuse, not silently skip.
- **A weaker lane-quality gate.** With 1024, lock needs 1024 clean sampled headers (~13 us) and a
  locked lane falls only on 16 invalid samples within 1024 (~1.6%), so a marginal lane stays up
  more often and shows CRC failures and RTO resends (each RTO resend avoids that lane once) instead
  of a fall and a failover. Watch per-lane crc and rs_rto against x1. A sweep value (64, 1024,
  4096) is a rebuild each, so 1024 is the first ask.
- **False lock**: at a wrong alignment a sampled header is valid with probability 1/2, so 1024 (or
  even 64) consecutive valid samples has probability 2^-1024 (2^-64): negligible (DERIVED).
- **The CDR-reset FSM is kept** (BACKWARD_COMP_MODE2 stays 0); only the literal changes. Timing:
  the comparator is the same 16-bit compare against a different constant.
- **Benefit ESTIMATE**: x1 shows 3.1-3.6 exchanges over 1 ms per GO, ~1.3 ms each; if each became
  a ~25 us outage, about 4 ms per GO comes back (assumes the falls themselves do not change in
  number; the model suggests some falls disappear as well, since a noisy tail no longer keeps a
  lane down, but that is not measured).

## Open, not yet answered

- **Which shared analog source makes the bursts**: GTGREFCLK jitter from the fabric MMCM, or
  MGTAVCC/AVTT noise. Discriminators that need the main session: (a) the board refclk (option R in
  docs/superpowers/specs/2026-12-02-jc-tensor-parallel-design.md); (b) whether a burst on die A's
  RX coincides with one on die B's RX (a cross-die timestamp: a free-running cycle count latched
  at each rxdn entry, readable by the host); (c) falls vs fabric activity at fixed temperature.
- **Whether the 1-10 ms tail is all block-sync restarts**: a dn_hist with bins at 0.75 / 1.5 /
  2.25 ms would show the window quantisation if it is.
- **The hot-plug reset on the unused RX cores.** Die A's cores 0-3 and die B's cores 4-7 never
  have rx_up (LINK 0xf0ff / 0x0fff), so their hot-plug counters reset those RX datapaths every
  ~134 ms, four channels at once. 7.4 events/s cannot account for ~49 outages/s, but it is a
  periodic disturbance in the same column. A separate rx_reset_pb held high on the role's unused
  RX cores would stop it (support.v: rx_reset_pb reaches RX_SYSTEM_RESET only, which holds the
  hot-plug counter in reset through HPCNT_RESET_IN). Not built.
- **The uncaused resends (~5 per chunk on silicon, 0 in simulation).** Every VHDL path to a resend
  passes through a pend event that sets a cause, and the GHDL benches agree on every cycle; the
  silicon does not. Candidates: an implementation/simulation divergence in tp_link's large
  variable process (needs a post-synthesis functional simulation, i.e. Vivado), or a stimulus no
  bench has. Next measurement: a latch on the page capturing the first resend trailer with
  ln_why = 0 (chunk, key, lane, cycle, ck_pend / ck_infl / ck_ack of that chunk at its start).
  Costs a card build; not built.

## Regression (2026-12-10)

`REGRESS_SCRATCH=... bash sim/regress.sh --only tp_ --keep --jobs 1` (MEASURED, after the RSID
monitor went into sim/tp_link_bench.vhd): OVERALL PASS 10 FAIL 0 (tb_jc_tp_top, tb_tp_capacity,
tb_tp_card_link, tb_tp_lanes, tb_tp_link, _2l, _7l, _fallstall, _full, tb_tp_rx_diag). `--only
aurora_bsync --jobs 1`: PASS 1. `python3 -m pytest hw/jc/card/ hw/jc/link/ -q`: 686 passed
(test_aurora_shcnt.py 21, test_gen_jc_card.py aur_shcnt 3). No RTL file changed.

## CORRECTION 2026-12-10 (later): the channel-bond wait, and what it does to the proposal

Prompted by a review of c548f6dc. Same session, no hardware, no Vivado.

**Withdrawn:**
- "The answer" item 1, as the WHOLE recovery time: the block-sync window is one of two terms.
- "The answer" item 3's figures "the same 1.2 us burst costs 22 us (1024) or 9.5 us (64)" and "a
  whole-direction outage would then be shorter than T_RTO": those were block-lock times, not
  channel-up times. With JC_AUR_SHCNT alone the mean outage is ~0.5 ms, not tens of us.
- "The answer" item 2's "a fall is a DENSE burst" inference from 28-36 soft-error cycles per fall:
  the lane falls on the 17th invalid SAMPLED header (the FSM compares the count before the
  increment), and samples are every other block, so ~2 x 17 = 34 invalid blocks precede a fall
  whether they come in one burst or spread over a window. The ratio does not discriminate. The
  "shared analog" reading rests on the coincidence and the activity/temperature dependence only.

**The second term, verified by code read (wrapper.v and cbcc_gtx_6466.v of jcc_aurtp6_0, jccard_x1):**
1. After a fall the lane-init FSM passes through RST; rx_lane_init_sm's RX_RESET is the wrapper's
   RXRESET_IN, which drives `new_gtx_rx_pcsreset_comb` (wrapper.v:851-875). That signal resets the
   block sync (wrapper.v:1315), the CBCC (wrapper.v:1371 `.RESET`) and `common_reset_cbcc`
   (wrapper.v:1158), whose CBCC_FIFO_RESET_WR_CLK clears ANY_VLD_BTF_FLAG, START_CB_WRITES_OUT,
   FINAL_GATER_FOR_FIFO_DIN and do_wr_en (cbcc_gtx_6466.v:786-904). CONFIRMED.
2. The wrapper passes CHAN_BOND_MODE_0 = 2'b00 (single lane). In that mode (cbcc_gtx_6466.v:872-890)
   START_CB_WRITES_OUT needs ALL_VLD_BTF_FLAG_IN and a CB character, FINAL_GATER needs
   ALL_START_CB_WRITES_IN and a CB character, and ANY_VLD_BTF_FLAG itself is set only by a CB
   character (`any_vld_btf_fifo_din_detect` compares against CB_CHARACTER, :786). do_wr_en
   (:892-904) is FINAL_GATER or the same CB condition. So the FIFO writes nothing until CB
   characters arrive after the reset. CONFIRMED.
3. CB characters are decoded from the descrambled data, and the descrambler is held while block
   sync is low (`SYSTEM_RESET(!rxlossofsync_out_q)`, wrapper.v:1296). So the CB wait starts at
   block lock. CONFIRMED.
4. The symbol decoder sits behind the FIFO (core.v: RXDATA_OUT is the CBCC's CC_RX_DATA_OUT), so
   REMOTE_READY (7 received IDLE blocks) and rx_channel_up wait for the FIFO. CONFIRMED.
5. The peer's TX starts a 38-CB sequence (each CB followed by INTER_CB_GAP 15 idle cycles, ~608
   user clocks, TX LL held off: tx_ll_control_sm pdu_ok_c excludes cb_seq_progress) every
   PERIODIC_CB_COUNT + 1 = 163,840 user clocks = 1.017 ms (core.v:73, tx_ch_bond_code_gen
   :180-193; the start is held while a CC is due, countCC > 4384). TOTAL_CB_COUNT 38 is a
   default of tx_ch_bond_code_gen (:76), not overridden. CONFIRMED.

So an outage is hunt + one clean block-sync window + the wait to the next CB sequence,
U(0, 1.017 ms). DERIVED prediction for today's hardware: mean ~0.78 + 0.51 = ~1.29 ms, and the
share under 1 ms = P(U < ~0.22 ms) ~ 22%.

**Model extended** (sim/aurora_bsync_model.vhd: a free-running peer CB counter and a FIFO gate,
output `up`; sim/tb_aurora_bsync.vhd C4: 40 isolated 200-cycle bursts at pseudo-random times, six
models). MEASURED, GHDL:

```
C4 SH_CNT_MAX=60000 CB_PERIOD=163839: 40 outages, mean 1330 us, min 781 us, max 1789 us, under 1 ms 6/40
C4 SH_CNT_MAX=1024  CB_PERIOD=163839: 40 outages, mean  518 us, min  22 us, max 1035 us, under 1 ms 36/40
C4 SH_CNT_MAX=64    CB_PERIOD=163839: 40 outages, mean  493 us, min  25 us, max  961 us, under 1 ms 40/40
C4 SH_CNT_MAX=1024  CB_PERIOD=16383:  40 outages, mean   73 us, min  22 us, max  113 us
C4 SH_CNT_MAX=60000 CB_PERIOD=16383:  40 outages, mean  828 us, min 777 us, max  875 us
C4 SH_CNT_MAX=64    CB_PERIOD=16383:  40 outages, mean   54 us, min  13 us, max  108 us
PASS: tb_aurora_bsync checks=67 MUT=0 CHECK_MASK=31
MUT=3 (no CB term) MASK=31: FAIL (C4 hardware bounds, C4 SH 1024 alone)   MUT=3 MASK=15: PASS (control)
MUT=1 MASK=31: FAIL 5 / MASK=0: PASS;  MUT=2 MASK=31: FAIL 1 / MASK=27: PASS
```

Silicon to compare (MEASURED, x1 p500, per-lane dn_hist lt1000us over all binned falls, both dies):
r1 6248/31173 = 20.0%, r2 6729/31706 = 21.2%, r3 7242/33986 = 21.3%; whole-direction outages mean
1.245-1.297 ms. The model's 1.33 ms mean and 15% (6/40, +-6% at n = 40) under 1 ms, against the
DERIVED 22%, fit; the window-only model (MUT 3) does not (it puts every isolated fall at ~0.78 ms,
100% under 1 ms). This fit is of a two-parameter mechanism read from the source, not tuned.

**What changes in the proposal:** both terms must go. Two levers now, each default off:
- `JC_AUR_SHCNT=1024` (unchanged): the block-sync window.
- `JC_AUR_CBPERIOD=16383` (new): PERIODIC_CB_COUNT 163839 -> 16383 in each <core>_core.v:73
  (6080 <= n < 163839; 6080 is the value the IP itself uses under C_EXAMPLE_SIMULATION, the
  shortest the vendor ships). Coupled items checked: TOTAL_CB_COUNT (38) and INTER_CB_GAP (15) are
  independent of it; the CC-collision hold uses countCC only; the RX side has no timer tied to the
  CB period (rx_channel_init's chan_bond_timer is unused in simplex); the hot-plug counter is fed
  by CCs, not CBs. Cost: a sequence holds TX tready low ~608 user clocks per period, 608/16384 =
  3.7% of each lane (0.37% today). ESTIMATE for tp_link: a message streams ~2 us per lane; a
  3.8 us CB stall lands in a message's critical lane about 1 time in 4, so <= ~60 us per GO,
  against ~4 ms per GO of ms-scale stalls today (x1: 3.1-3.6 exchanges over 1 ms per GO, ~1.3 ms
  each). tp_link already absorbs a 5 us TX stall (tb_tp_card_link BKLOG, HOLD_US 5).
- Model: both levers give 73 us mean (1024) or 54 us (64), max ~110 us; either alone leaves
  ~0.5 ms (SH only) or ~0.83 ms (CB only).

**IP cache.** Each card build runs in a fresh, empty root (run_card.sh refuses a non-empty one), and
the IP cache sits inside the project (`<root>/proj/jc_card.cache/ip`), so a lever-off build cannot
reuse a lever-on build's cached DCPs through run_card.sh. The review's concern is still closed
in the build: with either lever stamped, build_card.tcl runs `config_ip_cache -disable_cache`
before create_ip_run, and the post-synthesis check now also refuses an IP .vds older than its
patched file (a cached or stale run) as well as one that synthesized another path or a file that
reverted. Tested under tclsh with stubs (hw/jc/card/test_aurora_shcnt.py, 34 tests, each refusal
against a good-tree control).

**Fall-duration bins.** Page version 4 (jc_tp_top ID 0x54503304): tp_link's DN_EDGES are now
50, 250, 500, 750, 1000, 1800, 2600 us (were 1, 4, 16, 100, 1000, 10000, 100000; no silicon fall
was ever binned under 100 us, and nothing distinguishes 1-10 ms now matters). Predicted per-lane
shape: today's hardware fills 750-1000 (~15-22%), 1000-1800 (most) and >= 1800 (retries); SHCNT
alone moves mass to 0-1000 roughly evenly; both levers put it in < 250 us. jc_tp3.py decodes each
page with its own version's edges (`dn_edges(version)`; versions 1-3 keep the old names);
jc_tp3_lanes.py takes the bins from each record and refuses mixing versions in one total. Not
built as a lever: it only re-labels a diagnostic histogram (no data path).

**Exact build env** (on top of the TP-link card's existing env, i.e. JC_TP_LINK=1 and its
dependencies, e.g. the x1 stamp): `JC_AUR_SHCNT=1024 JC_AUR_CBPERIOD=16383` for both;
`JC_AUR_SHCNT=1024` or `JC_AUR_CBPERIOD=16383` for either alone. Lines to gate on in build.log:
`^JCCARD_AUR_IP_CACHE disabled`, eight `^AURORA_SHCNT_PATCHED lever=<lv>` per lever, and after
synthesis `^JCCARD_AUR_LEVER_OK lever=shcnt value=1024 cores=8` /
`^JCCARD_AUR_LEVER_OK lever=cbp value=16383 cores=8`. Any refusal prints `^JCCARD_FAIL`.

**Silicon confirmation:** whole-direction outages (`rxdn_cyc/rxdn_n`, `rxdn_max_us`) from ~1.3 ms /
~2.3 ms to ~0.1 ms / ~0.2 ms with both levers (~0.5 ms / ~1.1 ms with SHCNT alone); the v4
dn_hist mass moving below 250 us; ex_hist lt10000us per GO toward 0; per-lane crc and rs_rto not
above x1 (the weaker lane-quality gate); tok/s at the same positions.

Still open (added): whether the 1-10 ms per-lane tail is all window restarts (the v4 bins at 1800
and 2600 us will show retries); and the RTL-side binning of the new edges is checked only by the
host map test (tp_link's bin_of is unchanged) and the LONGDN-only bench check, not by a gate oracle.

Regression after the correction (MEASURED, `--jobs 1`): `--only tp_` OVERALL PASS 10 FAIL 0
(includes tb_jc_tp_top with ID 0x54503304); `--only aurora_bsync` PASS 1 (C0-C4, 67 checks);
`python3 -m pytest hw/jc/host/ hw/jc/card/ hw/jc/link/ -q`: all pass (906).

## Silicon confirmation 2026-12-10 (jccard_x2b, both levers)

jccard_x2b (x2 111a8c29 + resume 12de8b2e, `JC_AUR_SHCNT=1024 JC_AUR_CBPERIOD=16383`, build.log
`JCCARD_AUR_LEVER_OK lever=shcnt value=1024 cores=8` and `lever=cbp value=16383 cores=8`), both dies,
tap program, S5 N500 input x2 PASS (ids equal tp1b). Counter pages from the S5 runs, compared to
x1 (plain) and x1 (keep program) S5 runs on the same board, same masks, same prompt (MEASURED,
`*.tp3.json` counters; mean = rxdn_cyc_us / rxdn_n):

```
build     run       d rxdn_n  rx_mean   rx_max txdn_n  tx_mean   tx_max  l1ms l10ms g10ms  exmax_us   rto    fo  reup   falls
x1        input_r1  A   6845   1310.5   3906.6   2605    200.5   2221.4  2990  3817     0    3626.4   664  4143  5297   22864
x1        input_r1  B   2694   1307.8   2537.7   5160   1202.0   3090.4  2959  3814     1   12454.6  7953   330   354   12133
x1        input_r2  A   7120   1305.2   3482.1    664   1069.3   2675.4  2996  4022     0    3437.5  8684   589   851   23631
x1        input_r2  B   2718   1322.7   2638.2   7729    847.7   3041.4  2905  4056     1   11192.0  1265  3062  4352   12478
x1keep    input_r1  A   7153   1301.9   3827.6   1680    589.9   2381.8  2502  4562     0    3245.5  4339  2172  3117   23607
x1keep    input_r1  B   2664   1288.0   2757.2   6598   1062.2   3825.6  2356  4620     0    9669.8  4479  1461  2361   12132
x1keep    input_r2  A   7317   1308.0   2854.5   2211    384.6   2405.2  2915  4366     0    2855.4  2778  3124  4368   24171
x1keep    input_r2  B   2802   1276.1   2232.7   6108   1149.0   2854.5  2734  4485     1   11126.6  6358  1019  1462   12753
x2b       input_r1  A   6698     68.7    197.6   1791     31.3    160.0     0     0     0     184.9   105   384   361   23030
x2b       input_r1  B   2329     69.3    191.5   5424     66.6    185.7     0     0     1   10788.6   697    74    89   10957
x2b       input_r2  A   7825     68.6    227.1   1509     55.0    191.8     0     0     0     168.8   668   238   207   27371
x2b       input_r2  B   3104     66.3    202.5   6973     59.5    229.1     0     0     1   11086.1   486   330   403   14354
```
(l1ms / l10ms / g10ms = ex_hist lt1024us / lt10000us / ge10000us; fo = rs_failover; falls = sum of
per-core lane_up_falls.)

Per-lane fall durations, summed over lanes per die (x1 pages are v3 bins, x2b v4):
```
x1     r1 A lt1000us 3628  lt10000us 12039   | x1keep r1 A lt1000us 3706  lt10000us 12560
x1     r1 B lt1000us 1458  lt10000us  4866   | x1keep r1 B lt1000us 1326  lt10000us  4905
x2b    r1 A lt50us   5331  lt250us   11366   (every bin >= 250 us: 0)
x2b    r1 B lt50us   1763  lt250us    3854
x2b    r2 A lt50us   6227  lt250us   13096
x2b    r2 B lt50us   2559  lt250us    4743
```

Reading:
- Whole-direction RX outage mean 1.28-1.32 ms -> 66-69 us (model 73 us). Max 2.2-3.9 ms ->
  191-227 us. The model's max (113 us) is below the measured 191-227 us; not explained (a fall that
  lands inside a recovery, i.e. two windows, would do it; not tested).
- Every lane fall now ends inside 250 us: no block-sync window retries (the 1800 / 2600 us bins are
  empty), which answers the open "is the 1-10 ms tail all window restarts" item for this build: with
  the window at 1024 headers there is no tail at all.
- The fall COUNT is unchanged (rxdn_n, falls), as expected: the levers shorten recovery, they do
  not remove the cause. The shared analog source is still open.
- Exchange stalls over 256 us (ex_hist lt1024us + lt10000us): ~6,800-7,400 per die per run -> 0.
  The single ge10000us exchange on die B (~11 ms) is present in 3 of 4 x1 runs and both x2b runs:
  a separate item, not a lane recovery.
- rs_rto down on both dies (x1: 664-8684, x2b: 105-697).
- S5 wall time 51-56 s on x1 vs 40 s / 52 s on x2b (one run each; includes host overhead).
