# Oracle hardening: pre-registered criteria

This file is written before the fault injection runner exists. It fixes what "the oracle
covers X" means, so a later result cannot move the bar.

## The question

The current devices agree with sabaku. Agreement is only evidence if the device can fail.
Measure the **detection power** of each device by injecting a known defect into sabaku and
checking that the device turns red. A green run means nothing until the red path is
demonstrated.

## Inventory and blind spots

| Device | Claim | Known blind spot before this work |
| --- | --- | --- |
| `corpus` | structural invariants of every emitted mutant | a mutant that is silently dropped still satisfies every per-mutant check |
| `oracle` | cheap and expensive sabaku verdicts match a native rerun | samples only killed/survived rows; a status swap in a sampled row is visible, a global lie may not be |
| `coverage` | sampler test attribution matches isolated `Coverage.result` | one fixture; load-time lines are excluded by design |
| `mutant` | sabaku agrees with mutant's alive set | one direction only; the gem's killed set is not read |
| `metamorphic` | ids and meaning sets survive edits | relations are on one fixture |
| `matrix` | jobs/isolation/cache do not change status | a deterministic wrong status is identical in every run, so it is invisible |
| formal | algebra, score, cache, pool protocol | bounded; untrusted surfaces exist |

## Injected faults and the detector that must catch them

Each fault is a Ruby file under `harness/audit/faults/` loaded with `RUBYOPT=-r...`. It
patches one load-bearing method. A fault is **detected** when the named device exits
nonzero and its output names the expected check. A fault is **missed** when the device stays
green or fails for an unrelated reason.

| Id | Injected behaviour | Must be caught by | Expected signal |
| --- | --- | --- | --- |
| F1 | analyzer drops every 10th emitted mutant | corpus (golden manifest) | `manifest` count/digest mismatch |
| F2 | mutant id is corrupted after construction | corpus | `id` recomputation |
| F3 | reported line moves one past the node span | corpus | `line_span` |
| F4 | `Mutant#splice` drops one byte of the replacement | corpus | `reparse` or `slice` |
| F5 | diff filter ignores its range | corpus | `diff` |
| F6 | analyzer emits a replacement equal to the original | corpus | `noop` |
| F7 | coverage map drops one test's hits | coverage | unclassified line mismatch |
| F8 | runner swaps killed and survived in the JSON report | oracle | cheap/native disagreement |

F1 is the reason the corpus needs a golden manifest. F8 is the reason the native oracle
exists even when the matrix is stable.

## Acceptance

1. A clean run of every device exits 0. No fault is loaded.
2. Every fault in the table is detected by its named device. Detection rate 8/8 is the
   target; a miss is a harness bug, not a result.
3. A fault that cannot be detected is not quietly dropped. It is recorded here with the
   reason, the affected claim, and a product decision for the maintainer.
4. Costs are recorded: wall per device with and without the fault.
5. The criteria are not loosened to make a run green. Tightening is free; loosening needs a
   new entry here naming the invariant that turned out to be wrong.

## Non-goals

- Finding product defects. A fault is synthetic and lives only in `harness/audit/faults/`.
- Measuring whether the product is fast, pretty, or compatible. P2 is out of scope.
- Proving the formal model. This work checks the runtime devices only.
