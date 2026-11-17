# JC: a deliberate wrong-program run left die B refusing every token until reconfiguration

## 1. The question

2026-11-16/17, Jungle Cat on `jccard_a450s1` (A tiled at 450 MHz), die B on the pad-free token
program (`/mnt/storage/fk33_builds/jc_nopad_2026-11-16`). The first K1 run with the pad-free
program passed (id 8678, x-out A and B byte-identical, die B 21,692,149 cycles). Then, as a
negative control, the OLD padded die B program was run against the NEW pad-free arena; it failed
as intended (`prefill returned -3`). After that, every run, including the correct pad-free program,
failed the same way, die B STATUS `0x00000604` (err, code 6 DESC), and the pair context test
refused to start ("a die already holds a sticky error"). Why?

## 2. The answer

The negative run made die B's A engine reject its first descriptor (engine STATUS `0x00000A04`:
err, code `0xA` MAGIC; ERR_INFO word 35; DESC_PTR at the arena base). The engine's `err_l` is
cleared ONLY by reset (`rtl/matvec_int4_desc_axi.vhd:932`); a new GO clears `done_l`, never `err_l`,
and the seam's `CTRL.CLR_ERR` (bit 5 of 0xE014) clears only the seam's own sticky error. So every
later A job "failed", and the sequencer reported D code 1 (UNIT) at step 1, the first A job. On this
card the host has no reset that reaches A: reconfiguring the die is the only recovery.

## 3. Procedure

1. Seam report on die B after a failing correct-program run: `ERR_INFO=0x00010011` = D code 1
   (UNIT), error step 1, steps_done 1 (`server/fk33_seam.h` FK33_EI_*). Step 1 of the pad-free
   die B program is its first A_JOB (`gen_layer_program.py --json`), step 0 a VEC_NORM.
2. `CTRL.CLR_ERR` on die B: seam STATUS read 0, the next correct run failed again identically
   (isolates the seam's sticky bit from the unit's).
3. Die B's side image (arena) reloaded and verified (`JCVERIFY_PASS 3 pieces, 0 bad`): still
   failing (rules out an arena corrupted by the negative run).
4. Engine register block 0x12000..0x120FC dumped on both dies and diffed
   (`/mnt/storage/fk33_builds/jc_nopad_2026-11-16/engine_regs_AB.txt`).
5. RTL read: where `err_l` is set and cleared.

## 4. Evidence

    die B seam: status 0x00000604 done=0 busy=0 err=1 err_code=6 (DESC); ERR_INFO=0x00010011
                "D's own code 1 (UNIT) at step 1, 1 descriptor(s) completed before it"
    engine regs (A vs B): 0x12000 DESC_PTR_LO A=0xff9de200 B=0xff9b8000
                          0x1200c STATUS      A=0x00000001 B=0x00000a04
                          0x12010 ERR_INFO    A=0x00000000 B=0x00000023
    rtl/matvec_int4_desc_axi.vhd:931-932: if rst = '1' then ... err_l <= '0';  (the only clear)
    rtl/matvec_int4_desc_axi.vhd: if go_now = '1' then go_p <= '1'; done_l <= '0'; end if;

## 5. Measured and REJECTED (do not retry)

- Arena corrupted by the wrong program's relocations: reloading and verifying die B's side image
  did not change the failure.
- `CTRL.CLR_ERR` as the recovery: it clears the seam's STATUS err only; the engine's stays.

## 6. Measurement traps hit

- A negative control that drives A into an error is not free on this card: it costs a reprogram
  and a full reload (about 1.7 h) of that die. Run such a control last, or on a die that is about to
  be reloaded anyway. The useful part of this control did hold: the wrong program was refused.
- Stale verify checkpoints were suspected and removed before the reload; `coe_load`'s checkpoint
  only binds `--resume` to a plan and never skips work (`tools/jc/coe_load.py:1139-1170`), so the
  earlier passes were not vacuous.

## 7. Open

- A host-reachable way to clear the A engine's sticky error (or to reset A) without reconfiguration
  does not exist on this card. Whether to add one (an engine CTRL clear bit) is a design question.
