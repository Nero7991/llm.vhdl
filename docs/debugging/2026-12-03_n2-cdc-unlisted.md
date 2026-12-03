# 2026-12-03: jccard_n2a refused 92 B report_cdc rows (j_srst / j_tadv into bq)

## The question

Card build jccard_n2a (branch n2, N2 lever B_BG_MOVE on the N1 card; JC card, B at bclk
200 MHz, the sequencer at clk_core 125 MHz, CLK_SPLIT on; build root
/mnt/storage/fk33_builds/jccard_n2a, routed checkpoint proj/jc_card_routed.dcp sha256
736195f0...a56) ended:

    JCCARD_B_CDC_UNEXPECTED 92
    JCCARD_FAIL B report_cdc: 92 crossing(s) on B not on the allowed list (JCCARD_B_CDC_UNLISTED)

All 92 start at gb_split.u_bsplit/j_srst_reg/C (91) or j_tadv_reg/C (1) and end at bclk logic
in gdn_bsplit that N1 did not have on that path: u_mz/mem_reg_N/REGCEAREGCE (32, CDC-13),
bq.h_reg (31, CDC-15), zra_reg / zra_reg_rep D, CE, R (22), bq.zph_reg (2), bq.cs_reg (2),
z_valid_reg, js_inval_reg, b_hz_reg (CDC-1). The existing rules job_srst / job_tadv admit
those sources only into b_srst_p / b_tadv_p. Question: for each destination, is j_* stable for
every bclk cycle in which the logic can sample it, including after the job's done while the
background save/load runs, or can the core latch the next job's flags while something still
reads the old ones?

## The answer

Safe by construction, every destination. bq reads j_srst / j_tadv only in C_IDLE on the
crossed start (x_go) and in C_BGW; between those cycles and the done that bq sends from C_RUN,
the clk side sits in S_XW and cannot reach S_XGO, the only writer of j_*. The background movers
never read j_*: they see bclk pulses (b_srst_p, b_tadv_p, js_inval) and bj_layer. In the routed
netlist (MEASURED) the flags enter the new cone at exactly one LUT, bq.cs[2]_i_3, whose output
is independent of both flags whenever x_go = 0 (so it cannot glitch, the LUT is a mux tree over
equal cells), and at js_inval_i_1, whose sampling condition is bit-for-bit the one of the
already-allowed b_srst_p_i_1. Rule job_flags_bq (hw/jc/b225/b225_cdc.tcl) lists them,
source-scoped to the two flags and to exactly these destination registers. No RTL change; the
build can be finished from its routed checkpoint.

## Procedure

1. Grouped the 92 lines by source and normalised destination (awk over n2a-cdc-unlisted.txt).
   Isolates: one class or several.
2. Read rtl/gdn_bsplit.vhd for every reader and writer of j_srst / j_tadv (grep): writers
   bp S_XGO lines 945-946 only; readers bq lines 1258 (C_IDLE, x_go), 1272-1274 (C_IDLE, x_go),
   1282-1284 (C_BGW). Isolates: when the bclk side can sample.
3. Followed the done path: bdone_p is set only in C_RUN (line 1323), C_RUN follows C_FLAG,
   which follows C_BGW; the clk side leaves S_XW only on x_dn (u_tdn of bdone_p). Isolates: can
   S_XGO run while bq samples. It cannot.
4. Checked the reset path: clk rst -> br1..br3 -> brst forces bq to C_IDLE; S_XGO needs xrr = 0,
   which needs xhold cleared after bs2 saw brst high then low. Isolates: a reset that could
   rewrite j_* mid-C_BGW. It cannot.
5. Checked the background's inputs (u_jobseq port map, lines ~1437-1470): tok_adv => b_tadv_p,
   inval => js_inval, layer => bj_layer, start => b_start; u_gdn seq_rst => b_srst_p. Isolates:
   anything reading j_* after done. Nothing does.
6. Timing: the report's own Exception column for every one of the 92 rows reads
   "Max Delay Datapath Only"; b225_cdc bounds -from the j_* cells -to bclk at one bclk period.
   Read back on the checkpoint (probe below). Isolates: whether the new paths are under the
   R26 job-value bound. They are.
7. Netlist cone on the routed checkpoint (Vivado batch, MemoryHigh 11G, probe.tcl): all_fanout
   of j_srst/Q and j_tadv/Q, every combinational cell with its INIT and which inputs come from
   the cone; then the truth tables evaluated (python) for dependence on the flags. Isolates:
   reconvergent-glitch risk, which the RTL argument alone does not cover.
8. Rule job_flags_bq added; report_cdc re-run on the checkpoint and read by the build's B scan
   (jccard_b_cdc_eval with b225_cdc_rules + a450_cdc_ip_rules), on the fresh report and on the
   build's own cdc.rpt; teeth: the same scan with job_flags_bq dropped. The card-wide Critical
   scan (build_card.tcl's jccard_cdc_scan + jccard_a450_cdc_split block) run in tclsh on the
   build's cdc.rpt, with and without the rule.
9. Tests: testdata cdc_jccard_n2a_brows.rpt (B rows of the build's report) and
   jccard_n2a_b_cdc_unlisted.txt (the build's 92 lines); four new tests in
   hw/jc/card/test_jccard_post.py (pass; teeth refuses exactly the build's 92; scope both ways;
   post-synthesis names check).

## Evidence

Groups (from n2a-cdc-unlisted.txt):

    32 CDC-13 j_srst -> u_mz/mem_reg_0..31/REGCEAREGCE
    31 CDC-15 j_srst -> bq.h_reg[N]/D
    10 CDC-15 j_srst -> zra_reg[N]/R, zra_reg[N]_rep/R
    10 CDC-1  j_srst -> zra_reg[N]/CE, zra_reg[N]_rep/CE
     2 CDC-1  j_srst -> zra_reg[5]/D, zra_reg[5]_rep/D
     2 CDC-1  j_srst -> bq.cs_reg[1]/D, bq.cs_reg[2]/D
     2 CDC-1  j_srst -> bq.zph_reg[N]/D
     1 CDC-1  j_srst -> b_hz_reg/D
     1 CDC-1  j_srst -> z_valid_reg/D
     1 CDC-1  j_tadv -> js_inval_reg/D

Bounds on the checkpoint (MEASURED, Vivado 2023.2, probe_run1.log):

    N2CDC_BCDC jobvals REQ 5.000 SLACK 1.315 DELAY 3.452 START .../j_srst_reg/C END .../u_mz/mem_reg_19/REGCEAREGCE
    N2CDC_FLAG j_srst REQ 5.000 SLACK 1.315 DELAY 3.452 LEVELS 4 END .../u_mz/mem_reg_19/REGCEAREGCE
    N2CDC_FLAG_EXC j_srst MaxDelay Path 5.000ns -datapath_only
    N2CDC_FLAG j_tadv REQ 5.000 SLACK 1.669 DELAY 3.098 LEVELS 4 END .../u_mz/mem_reg_19/REGCEAREGCE
    N2CDC_FLAG_EXC j_tadv MaxDelay Path 5.000ns -datapath_only

The cone (MEASURED, probe2.log; 23 combinational cells, 86 sequential). Cells taking a flag
directly:

    u_tgo/b_srst_p_i_1   LUT5 30202020          I2<-j_srst   (N1's allowed path)
    u_tgo/b_tadv_p_i_1   LUT5 30202020          I2<-j_tadv   (N1's allowed path)
    u_jobseq/js_inval_i_1 LUT6 0000FFF000008880 I2<-j_srst I3<-j_tadv
    u_jobseq/bq.cs[2]_i_3 LUT6 DFDDDFDDDFDDFFFF I4<-j_tadv I5<-j_srst, I0<-u_tgo/d_pulse_reg (x_go)

Every other cone cell (bq.cs[2]_i_1, bq.cs[1]_i_2, b_hz_i_1, zra[4]_i_2, z_valid_i_2,
mem_reg_0_i_76__0, bq.zph, bq.h carry chain, the u_mz REGCE LUTs) is downstream of
bq.cs[2]_i_3 only. Truth-table evaluation (DERIVED from the INITs):

    bq.cs[2]_i_3, x_go=0: output depends on (j_srst, j_tadv) in NO assignment of the other inputs
    bq.cs[2]_i_3, x_go=1: depends only with cs_reg[2]=0 (C_IDLE's encoding)
    js_inval_i_1 sampling set == b_srst_p_i_1 sampling set (equal: True), function OR(j_srst, j_tadv)

So with x_go low the downstream reconvergence points (zra[4]_i_2, z_valid_i_2,
mem_reg_0_i_76__0, each with two cone inputs) see no transition at all.

CDC re-check (MEASURED, probe2.log):

    N2CDC_recheck JCCARD_B_CDC_UNEXPECTED 0
    N2CDC_recheck TEETH_without_job_flags_bq UNEXPECTED 92
    N2CDC_build JCCARD_B_CDC_UNEXPECTED 0
    N2CDC_build TEETH_without_job_flags_bq UNEXPECTED 92

Card-wide Critical scan on the build's cdc.rpt (tclsh, build_card.tcl's own block):

    with the rule:    JCCARD_CDC_A450 allowed 181 refused 0 unknown 0   (job_flags_bq 51)
    without the rule: JCCARD_CDC_A450 allowed 130 refused 0 unknown 51

Routed timing per clock group (MEASURED on the checkpoint, report_timing_summary and
get_timing_paths -group; same numbers as the build's own reports/timing_summary.rpt):

    WNS 0.036  WHS 0.000
    clk_core clk_out3_jcc_clk_wiz_0_0 (8.000 ns)  setup +0.036  hold +0.007
    aclk_a   clk_out1_jcc_clk_wiz_a_0 (2.500 ns)  setup +0.161  hold +0.000
    bclk     clk_out2_jcc_clk_wiz_a_0 (5.000 ns)  setup +0.043  hold +0.010

Tests: hw/jc/card/test_jccard_post.py + hw/jc/b225/test_b225.py, 509 passed, 2 failed; the 2
(test_generated_files_are_current, test_core_copies_llama_tops_gnmx_and_write_wires_verbatim)
fail identically on 7a1d25e9 with this change stashed (pre-existing, not this change).

## Measured and REJECTED (do not retry)

- "The background reads the old j_srst after done": rejected. No background input is a j_*
  signal (step 5); the movers see b_srst_p / b_tadv_p / js_inval, bclk registers.
- "The core can latch the next job's flags while bq waits in C_BGW": rejected. C_BGW precedes
  C_RUN, the only source of bdone_p; the clk side cannot leave S_XW without it (step 3).
- A GHDL row driving the next job's fields early: not written. The RTL gives the clk side no
  way to write j_* before x_dn, so such a row would need a mutant of bp, not a stimulus; the
  hazard is not plausible.
- An RTL bclk copy of the flags at accept (bj_srst / bj_tadv, a C_CLS state): not needed; it
  would add a bclk cycle per job and a rebuild for no safety gain on this netlist.
- A wildcard rule (j_* -> any bclk register): rejected; the rule names the two flags and the
  exact destination registers, and the scope tests refuse j_layer / j_tk0 / j_qexp / f_srst /
  a seam register into them and the flags into bj_layer, bq.seg, bq.ycnt, u_my, u_mz WEA,
  zra _rep__0, b_hz CE, a job_seq register.

## Measurement traps hit

- The first probe died at the cone loop on a CARRY8 input with no driver (`get_property` on
  an empty list); parts 1 (timing) had already printed, so the second run skipped part 1.
- My own: the waiter for the first probe returned on its printed "Exiting Vivado" line while
  the process (pid 263041) was still exiting, and the second probe launched over it; the
  presence check after launch showed two Vivado processes for a few seconds. The second run was
  stopped at once (its log is discarded), presence waited to zero, and a third run produced
  probe2.log. Gate a relaunch on presence, not on a log line.
- bq.h is 31 bits (h is an unconstrained natural in RTL); that is why the h group is 31 rows.
- report_cdc names the zra replica `zra_reg[N]_rep`; a fresh synthesis has no _rep cell, so the
  rule carries its own cell regexps for the post-synthesis name check.

## Open, not yet answered

- Whether a different synthesis of the same RTL names the cs register FSM_sequential_bq.cs_reg
  (not matched by the rule); the names check passes regardless via z_valid / u_mz, and a
  routed row with that name would be refused, not passed.

Files: /mnt/storage/fk33_builds/scratch/n2cdc/{probe.tcl,probe_run1.log,probe2.log,
cdc_recheck.rpt,timing_summary_recheck.rpt,critscan.tcl,critscan_teeth.tcl}.
