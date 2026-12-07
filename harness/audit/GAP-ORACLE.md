# Gap detector oracle

Pre-registered before the fault switches existed. The detector makes two claims:
a survivor is a missing test because a witness distinguishes it, and a test is
removable because deleting it leaves the score and the remaining kill sets
unchanged. This oracle asks whether the detector notices when either claim is
falsified on purpose.

`./bin/audit gap` runs the checks in this file. A clean run must be green and
every injected fault must turn its named check red. A fault that passes is a
harness bug, not a detector limitation.

## Clean invariants

Run on `harness/cases/missing/project` with `--per-line=all --witness=search
--verify-excess=none`:

1. The call-only gap at `lib/gap.rb:15` is demonstrated and its witness names
   `AccountTest#test_fee_is_called_but_not_checked`.
2. The AOR mutant `value.to_i + 0 -> value.to_i - 0` is not demonstrated. It is
   equivalent for every value `to_i` returns, so it is suspected or uncertain.
3. `summary.witness_verification_failures` is zero.

Run on `harness/cases/excess/project` with `--witness=search
--verify-excess=all`:

4. The duplicate, the subsumed test and the zero-kill test are all
   `removable-verified`.
5. Deleting `LedgerTest#test_a_reset` or `LedgerTest#test_b_bump` fails the
   suite, so both are refuted as `order_dependent`, not removable.
6. `summary.mismatches` is zero.

## Faults

| Fault | Injected defect | Check that must turn red |
| --- | --- | --- |
| F9 `drop-killer` | the detector invents a zero-kill candidate from a test that really kills | `summary.mismatches` is positive, and at least one refuted row has a reason other than `order_dependent` |
| F10 `ignore-branch` | a survivor with no witness is reported as demonstrated anyway | the equivalent AOR mutant is `demonstrated` |
| F11 `wrong-witness` | the two values in a demonstrated witness are swapped | `witness_verification_failures` is positive and a demonstrated row is unverified |

The fault switches are read from `SABAKU_GAP_FAULT` only by the detector. A
normal run has the variable unset, so the clean invariants above hold in every
product gate.

## Why these three

F9 attacks the excess prediction directly: the deletion verifier is the only
thing between a dominance guess and a user deleting a useful test. F10 attacks
the missing claim's evidence rule: a survivor is not a missing test until an
input distinguishes it. F11 attacks the witness itself, which is the one piece
of the report a reader can replay.

Measured 2026-12-08: clean missing and excess green, 3/3 faults detected, 0
false red. Run with `./bin/audit gap`.
