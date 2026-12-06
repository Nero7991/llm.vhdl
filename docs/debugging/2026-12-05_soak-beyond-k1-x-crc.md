# 2026-12-05: tb_tp_card_link A4 "beyond k+1" in C5 SOAK was a GHDL 'U' CRC artefact, not SOAK pacing

## The question (verbatim, from the brief, 2026-12-05)

"SOAK has no back-pressure (Task 8 finding, MEASURED on an intermediate tree: mutant W4 with value
checks off hit tp_link's "beyond k+1" protocol error in the SOAK case because one die's SOAK source
ran a message ahead of the receiver). An unmutated SOAK with one slow die could do the same on
silicon step S1."

Build: GHDL 1.0.0 mcode, `--std=08 -frelaxed`. Tree: the Task 8 snapshot of 9a736a23
(`scratch/tp1/t8/snap_9a736a23`), mutant W4 (`null;` on the odd-beat fill write), row A4
(`-gCHECK_MASK=94`). Symptom: `C5 SOAK: die 0 no fatal / protocol / ordinal / wrapper error`,
FAIL errors=1 checks=109. A4 SURVIVED on a68b7d71, c97605c5, 8dcabded, 58d7d20f, b4e4748e.

## The answer

The proto_err was tp_link's "beyond k+1" on die 0, but its cause was a bogus key (983044 =
0x000F0004, real key 4 with header word 1 bits 16-19 flipped by a channel burst) that passed the
trailer CRC and took an RX buffer forever. It passed because W4 leaves the odd payload beats of
tp_link's TX RAM 'U', and `crc32_bit` (rtl/jc_loader_pkg.vhd) evaluates `(crc(0) xor 'U') = '1'`
as false, so every 'U' data bit erases one bit of CRC state: after the first X beat the trailer no
longer depends on the header. A simulator artefact of the mutant; the SOAK source was already
paced (it waited for the copy of the peer's message k before tapping k+1).

## Procedure

1. Re-ran the exact A4 row (that tree's snapshot, that mutant file) with a bench copy that reports
   fatal / proto / ord / wrap / peer_abort and page words 6 (c_proto), 7 (c_third_cu), 11, 22 in
   C5. Isolates which flag the bench's combined check saw.
2. Instrumented a copy of that tp_link: a report at each `perr := true` site. Isolates which
   protocol rule fired.
3. At the "beyond k+1" site, reported the incoming key, chunk, lane and both RX buffers' keys and
   bitmaps. Isolates what occupied the buffers.
4. Reported every DATA header built on the TX side (make_hdr) and every RX buffer allocation.
   Controls for "the sender really sent that key".
5. Traced die 0's RX lane 2 beats around the allocation. Shows the corrupted header beat and the
   'U' payload beats of the accepted frame.
6. Read rtl/tp_card_link.vhd's SOAK source (c82f9de3) for the pacing.

## Evidence (raw, scratch/tp1/soakbp/repro9a)

```
DIAG C5 die 0 fatal '0' proto '1' ord '0' wrap '0' pab '0'
DIAG c_proto 4
DIAG c_third_cu 0
DIAG C5 die 1 fatal '0' proto '0' ord '0' wrap '0' pab '0'
218117500ps ALLOC :tb_tp_card_link:gen_die(0):dut:tl:clk key 983044 c 2 lane 2 buf 0
219147500ps PROTOSITE 714 kk 5 c 2 lane 2 b0 983044 bm0 4 b1 4 bm1 11 done 1
219167500ps PROTOSITE 714 kk 5 c 3 lane 3 b0 983044 bm0 4 b1 4 bm1 11 done 1
219187500ps PROTOSITE 714 kk 5 c 0 lane 0 b0 983044 bm0 4 b1 4 bm1 11 done 1
219202500ps PROTOSITE 714 kk 5 c 1 lane 1 b0 983044 bm0 4 b1 4 bm1 11 done 1
```

No TXHDR line carries 983044 (grep count 0 across both dies). Die 0 RX lane 2, the accepted frame:

```
217992500ps BEAT rs 0 rbi 0 last '0' up '1' v '1' bt 000F0004D1050204
218002500ps BEAT rs 0 rbi 1 last '0' up '1' v '1' bt 0000000000000001
218007500ps BEAT rs 0 rbi 2 last '0' up '1' v '1' bt 544F000000000000
218012500ps BEAT rs 0 rbi 3 last '0' up '1' v '1' bt 50549C9C63635054
218017500ps BEAT rs 1 rbi 0 last '0' up '1' v '1' bt 5DCD03998AC24EEE
218027500ps BEAT rs 1 rbi 1 last '0' up '1' v '1' bt XXXXXXXXXXXXXXXX
...
218112500ps BEAT rs 1 rbi 15 last '0' up '1' v '1' bt XXXXXXXXXXXXXXXX
218117500ps BEAT rs 2 rbi 15 last '1' up '1' v '1' bt 00000000FFFFFFFF
```

```vhdl
-- rtl/jc_loader_pkg.vhd
c := '0' & crc(31 downto 1);
if (crc(0) xor b) = '1' then c := c xor x"EDB88320"; end if;
```

## Measured and REJECTED (do not retry)

- "SOAK has no back-pressure; one die ran a message ahead": REJECTED. The source waited in state 3
  for `rx_ev(s_slot)` (the copy of the peer's message with its own ordinal) before freeing it and
  tapping the next ordinal. The buffer that blocked key 5 held a key nobody sent.
- "An unmutated SOAK with one slow die could do the same on silicon": REJECTED for the RTL as it
  stands. tb_tp_card_link C8 (die 1 at 1/3 clock): 0 protocol errors at SLOWF 2, 3, 5 and at
  CLK_MHZ 125 (SLOWF 2, 3). With the pacing removed (mutant W10) die 1 records 8 "beyond k+1".

## Measurement traps hit

- The bench's combined check (`no fatal / protocol / ordinal / wrapper error`) does not name the
  flag; the Task 8 note inferred "beyond k+1" and a cause from it. The C5/C8 check now prints the
  four flags.
- Inserting a report after a one-line `if not found then ... perr := true; end if;` reports
  unconditionally (my first instrumented run counted the release site on every release).
- GHDL 1.0 cannot slice `'path_name` (internal error); print it whole and filter the log.
- A mutant that leaves RAM words 'U' can defeat the CRC in simulation. Any row whose mutant leaves
  uninitialised data on a CRC-protected path depends on where the channel model's bursts land.

## What changed because of this

- sim/mutate_tp_card_link.sh W4 zeroes the odd beat instead of skipping it (a defined wrong value).
- rtl/tp_card_link.vhd: the free of a copied peer message is independent of the source, and the
  pacing is one tagged condition (`s_out = 0`, MUT:W10), so it can be removed alone and tested.
- sim/tb_tp_card_link.vhd C8 (die 1 slow under SOAK).

## Open, not answered

- Other benches whose mutants leave 'U' on a CRC path (tb_tp_link's M rows) were not audited.
- X200 (old exact ARGX count at 200 MHz, PASS) still rests on a fault-dependent count in C2.

## Addendum 2026-12-05 (the 'U' audit): X200, every mutant, a guard on the lanes

Answer: no mutant in sim/mutate_tp_link.sh or sim/mutate_tp_card_link.sh other than the old W4
puts a metavalue on a CRC input; this is now enforced, not argued.  sim/tp_link_chan_model.vhd
reports at severity error ("CRC input metavalue") any accepted lane beat with a bit that is not
'0'/'1' (`is_x`).  Every accepted beat is a CRC input of tp_link (header and payload beats; the
trailer beat is the CRC), and the receiving end gets only what the sender presented (bursts flip
bits, replay copies), so one check at the channel input covers both ends in every bench that uses
the model (tb_tp_link, _2l, _7l, _full, tb_tp_card_link, tb_llama_top_pair3).  Both mutation
scripts print `meta=N` per row and make any row other than a declared tooth with N > 0 a MISMATCH.

Procedure:
1. Read every substitution (both scripts).  Only conditions, constants and defined assignments; M9
   and M12 change tp_link's RX read port (downstream of the RX CRC, not fed back to a TX lane); W2
   copies possibly-unwritten tp_link RX RAM words into the card's rxm (not a CRC input).  Reading
   cannot exclude a control mutant that makes the TX read never-filled RAM, hence step 3.
2. Teeth for the guard: MU (tp_link M11's anchor with ACK header word 6 := 'U') and U4 (W4's old
   `null;` form).  Both carry NEED="CRC input metavalue": the guard must be the row's FIRST error.
3. Ran both tables in full from git-archive snapshots, guard on in every row.
4. X200: same class as the old X125 (a resend count from C2's random faults).  Now X125's forced
   loss at 200 MHz (`-gARGX_EXACT=1 -gARGX_LOSE=1`, KILLED) with L200 (bound, PASS); both X rows
   carry NEED="C1 clean 4x4: die 1 page c_argx_tx" so a C2 random kill cannot stand in.

Evidence (snapshot of f0923d86, scratch/tp1/uaudit/mut2/mutate_20261205_211052_75095 and
mutate_20261205_215337_215299; tp_link / tp_card_link RTL identical to 7b7e5e61):

```
mutate_tp_link.sh       rows=39 mismatches=0   meta=0 on every row but MU (meta=6)
MU   KILLED  first kill: tp_link_chan_model: CRC input metavalue: accepted lane beat 00000000XXXXXXXX (beat 3 of frame 7618, metavalue beats 1)
mutate_tp_card_link.sh  rows=33 mismatches=0   meta=0 on every row but U4 (meta=24)
U4   KILLED  first kill: tp_link_chan_model: CRC input metavalue: accepted lane beat XXXXXXXXXXXXXXXX (beat 5 of frame 3, metavalue beats 1)
X125 KILLED  first kill: tb_tp_card_link: C1 clean 4x4: die 1 page c_argx_tx 6 = 4
X200 KILLED  first kill: tb_tp_card_link: C1 clean 4x4: die 1 page c_argx_tx 6 = 4
L125 PASS    L200 PASS
```

Same brief, second part (tp_link_bench): A1's C9 cut sentinel was timing-dependent (the stall
record's addendum); C9's cut is now forced (B's RX-only down raised inside one of A's DATA frames,
SENTINEL "the forced cut fired").  A1 SURVIVED (dev run: C9 cut=16, hb=0).  New case D6 (2l / 7l):
bench-built ARGX frames on 2-3 of B's RX lanes, trailers in one cycle, against the old lane-ordered
rule; M17 (lower-lane comparison removed) KILLED by "D6 S1 ... frames taken 2 = the lane-ordered
rule's 1", M17e (strict) KILLED by "D6 S2 equal keys frames taken 2 = ... 1".  The D6 sentinel's
teeth (bench copies only): lane 1's CRC flipped -> "(1 decided, 1 cycles with a change, crc 1)";
lane 1 one cycle late -> "(2 decided, 2 cycles with a change, crc 0)".

Measured and REJECTED (do not retry):
- "Some other mutant also feeds 'U' into a CRC": REJECTED for all 37 non-tooth mutant/bench rows
  run (meta=0 on each).  Rows that are KILLED stop at their kill; the guard covers them only up to
  it.

Traps hit:
- The guard prints 'U' as X (to_hstring); the count line is the reliable signal, not the hex.
- A killed row's log is the evidence only up to the kill; a metavalue after a failure severity
  stop is not seen.

Open, not answered:
- The guard sees lane beats only.  A metavalue that enters tp_link's TX CRC accumulator and is then
  dropped with its frame (TX lane down mid-frame) is not checked; it never reaches a receiver.
- mutate_tp1.sh and other benches' mutation scripts were not audited (out of scope).

## Addendum 2026-12-06 (uaudit1): mutate_tp1.sh, and llama_top's residual CRC (D5)

Answer: no mutant in sim/mutate_tp1.sh parts 1-3 sets a metavalue directly (read), and none of
the 15 existing part 3 rows puts one on a CRC input (MEASURED, meta=0 each).  llama_top's residual
CRC (crc16_step, same `(r(0) xor d(i)) = '1'` form) has the same GHDL hazard and the lane guard
cannot see it: a new tooth U1 (lane 0 of every residual write 'U' while crc_on) leaves the
divergence latch silent on both dies (0 "residual CRC mismatch") and the lanes clean (0 guard
reports).  It is now caught by a bench-side check in sim/tb_llama_top.vhd (tpchk, TP_LINK,
three-operand adds, RES_META_CHK): every R_X element read raw plus obs_cmp_exp at the add's
completion, "tb_llama_top: residual CRC input metavalue", folded into the verdict.

Procedure:
1. Tried VHDL-2008 external names to sample vw_data at the write strobe: GHDL 1.0 mcode
   "translate_name: cannot handle IIR_KIND_EXTERNAL_SIGNAL_NAME" (GHDL bug report; scratch
   tp1/uaudit1/xn).  So the check reads what the add wrote, through the host read port.
2. mutate_tp1.sh part 3 prints meta=N (both report kinds, every log the row made), NEED field.
3. Tooth U1 (NEED: the check must be the first error) and its attribution control U1a
   (RES_META_CHK=false; NEED `!`: the first error must not be the check).
4. All three parts, the tb_llama_top_tp gate and the pair gate from a git-archive snapshot of
   625dd37a, expectations declared in tp1-ledger.md before the runs.

Evidence (scratch/tp1/uaudit1/run):
```
MUT U1_res_word_U first error: error): tb_llama_top: residual CRC input metavalue: the VEC_RES3 at step 9 (slot 0) wrote 8 of 64 R_X elements with a bit not '0'/'1' (first: element 0 = UUUUUUUUUUUUUUUU), exponent 0000000000000011
MUT U1_res_word_U GATE FAIL VALUE FAIL KILLED_GATE AS_DECLARED meta=32
MUT U1a_res_word_U_check_off first error: error): tb_llama_top: RX_REF token 0 id 108, the reference has 123
MUTATE_TP1 part3 rows 17 mismatches 0
MUTATE_TP1 part1: killed 11 killed_struct 1 survived 0 harness_errors 0
MUTATE_TP1 part2: killed_value 0 killed_gate 8 survived 3 harness_errors 0     (5 MISMATCHES, below)
MUTATE_TP1 part2: killed_value 1 killed_gate 2 survived 0 harness_errors 0     (race, as declared)
tb_llama_top: TP_LINK die 0: ... diverge '0', RX_REF differences 0, residual CRC input metavalues 0
tb_llama_top: TP_LINK die 1: ... diverge '0', RX_REF differences 0, residual CRC input metavalues 0
TP1_PAIR_PASS
```

Measured and REJECTED (do not retry):
- External names in a GHDL 1.0 bench (crash, above).
- "Some part 3 mutant feeds 'U' into a CRC": REJECTED for all 15 existing rows (meta=0).

Traps hit:
- An unanchored count of "residual CRC input metavalue" also matches the summary note
  ("residual CRC input metavalues 32"): 33 vs 32.  The script counts only error reports.
- My part 2 declarations were copied from the 2026-12-04 table; tb_llama_top_tp gained RX_REF on
  2026-12-05, so P1, P2, P3, P9, P10 are now KILLED_GATE by RX_REF (5 mismatches against the
  declaration).  Part 2's GATE is therefore no longer a structural-only attribution control.

Open, not answered:
- The check reads R_X after the add: a 'U' write later overwritten in the same add is not seen.
- Part 2 needs an RX_REF-off variant to restore its KILLED_VALUE attribution.
- Part 2 / part 1 do not count meta (no CRC on those benches).
