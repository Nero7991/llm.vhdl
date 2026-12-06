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
