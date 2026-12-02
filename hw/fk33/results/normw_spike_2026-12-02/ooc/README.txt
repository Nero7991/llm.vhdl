OOC area/timing of rtl/rmsnorm_bf_mem.vhd at N = 5120 (the 27B hidden), plan 2026-12-02-jc-norm-wide
Task 19.  Tree 0e6349ca.  Vivado 2023.2, xcvu35p-fsvh2104-2L-e, out_of_context, synth + opt + place +
route at a 4.0 ns clock (the card's core is 8.0 ns), under systemd-run --user MemoryHigh=24G, alone on
the box (no other Vivado by /proc/PID/exe).  report_utilization after route_design (not the log).

                 LANES 4 narrow (today)   LANES 8 WIDE_IO (the lever)   delta
  CLB LUT              4,991                    7,180                  +2,189
  CLB FF               2,446                    4,274                  +1,828
  DSP                     43                       67                     +24
  BRAM tile               12                       12                       0
  routed WNS @ 4.0 ns  +0.386                   -0.042   (fmax ~276 / ~247 MHz)

The card's own gvr.u_rms on jccard_swgw1 (LANES 4, in context) is 5,160 LUT / 43 DSP / 12 RAMB36,
so the OOC narrow point reproduces it to 3%.  The adapter, mux arm and drain are not in this number.
