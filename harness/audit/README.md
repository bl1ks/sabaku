# Audit harness

The four discovery devices from the audit brief. They exist to find defects, not to
re-run the same accepted fixtures. `bin/audit` is the entry point; each subcommand runs
inside `sabaku:dev`, like every other gate.

```sh
./bin/audit corpus                       # invariant sweep over the pinned Prism corpus
./bin/audit corpus --corpus=/usr/local/lib/ruby/3.4.0 --limit=150
./bin/audit oracle fixture/minitest_calc 6
./bin/audit metamorphic
```

## A. Corpus invariant sweep

The corpus is pinned under `harness/corpus/prism-v1.5.2/` by tag and commit SHA, with a
SHA-256 per file in `MANIFEST.json`. The valid fixtures run by default; the error
fixtures are a separate check that `Source` raises `Sabaku::Error`.

Pre-registered invariants, fixed before the sweep first ran:

1. No crash for a valid file.
2. `mutant.original` equals the exact source bytes at `[start_offset, end_offset)`.
3. The spliced text parses with the same Prism version.
4. `mutant.id` equals SHA-1 of `path, scope, ast_path, operator, replacement`.
5. `mutant.line` is inside the AST node's line span.
6. No replacement equals its original (no-op).
7. Two analyses of the same source return the same sequence.
8. A `--diff` range for line L selects exactly the mutants reported on L.
9. With `--per-line=N`, no line keeps more than N mutants, and every kept id was in the
   full candidate set.
10. No two mutants in one file share an id.

`harness/corpus/prism-v1.5.2/EXPECTED.json` is the golden manifest: per file, the
mutant count and a SHA-256 of the sorted ids. `--write-manifest` regenerates it; a
deliberate operator change updates it in the same commit. Without the manifest a
dropped mutant is invisible to every per-mutant check.

BOM, CRLF, an invalid-UTF-8 comment and three heredoc variants run as in-memory files.
Cost is bounded, not hidden: files above `--max-bytes=120000` are counted as skipped, the
determinism run is capped at 800 mutants per file, and the reparse check samples 300
mutants per file. `--limit=N` stratifies by file size, not filename.

Measured 2026-12-07 on the dev container (Ruby 3.4.12, Prism 1.5.3):

| Corpus | Files | Mutants | Violations | Wall |
| --- | --- | --- | --- | --- |
| Prism v1.5.2 fixtures | 962 | 7,623 | 0 | 3 s |
| Ruby stdlib, 150 size-stratified files | 150 | 69,560 | 0 | 110 s |
| Installed gems, 120 size-stratified files | 120 | 59,850 | 0 | 79 s |
| `example/` | 2 | 97 | 0 | <1 s |
| Held-out `ruby/rake` v13.2.1 (`d84f6ef`), 100-file sample | 94 | 31,972 | 0 | 23 s |
| Held-out `sinatra/sinatra` v4.1.1 (`7b50a1b`), 100-file sample | 100 | 46,243 | 0 | 53 s |

The first corpus found two defects (BUG-001 and BUG-002 in `docs/BUGS.md`) before it was
pinned. They are now regression tests, not corpus exceptions. The two held-out repositories
were cloned at the named tag after the harness was frozen and were not used to design it.
They cover the analyzer only; a kill-level held-out run is still pending.

## B. Independent re-execution oracle

Copies the project to a temporary directory, runs sabaku's cheap path and its expensive
path (`--no-coverage --no-weak`), then applies a per-operator sample of mutants directly
to the copy and runs the project's native `ruby -Ilib -Itest` suite. No sabaku process,
no coverage sampler and no weak probe is in that step. A mutated run that exits nonzero
without a minitest summary is `error`, not `killed`.

The matrix is per mutant id: cheap vs native, oracle vs native, cheap vs oracle. Every
disagreement is written to `tmp/audit/oracle-<project>.json`; the command exits 1 while
one remains. `uncovered`, `timeout`, `error` and `skipped` rows are outside the sample
because they are not a killed/survived claim.

Measured: `fixture/minitest_calc` 35 sampled, `harness/cases/grading/project` 38 sampled,
`harness/cases/selection/project` 40 sampled, 113 total, 0 disagreements.

For a held-out repository the oracle accepts `--target=PATH`, `--tests=FILE[,FILE]` and
`--test-glob=GLOB`, so one unit can be checked without running the project's whole suite.
`--skip-oracle` drops sabaku's expensive path, which matters when the target has hundreds of
mutants; the native comparison is still the independent one.

Held-out kill run: `minitest/minitest` v6.1.0 (`224245d`), target
`lib/minitest/path_expander.rb`, native test `test/minitest/test_path_expander.rb`. 770
mutants, 26 sampled, 22 killed and 4 survived by native rerun, 0 disagreements.

`harness/audit/fixtures/coverage_edges/` covers boot, endless method, autoload, `prepend`,
thread, `fork`, `eval` and `ensure`. Measured: 8 tests, 9 targets, 30 differing lines, all
load-time, 0 unclassified. The fork and eval child work is not returned by Ruby Coverage in
either measurement, so this fixture shows that the two measurements agree, not that child
work is attributed to a test.

`./bin/audit coverage` checks the other half of B. It calls `CoverageSampler` once, then runs
each test alone in a fresh process with Ruby's stdlib `Coverage` and compares the test set for
every target line. The project is the argument; every `lib/**/*.rb` is a target.

Measured 2026-12-08 on three projects (calc, grading, selection): 61 tests, 16 target files,
160 differing lines, all 160 hit while the test files load (class, module, `def`, constant and
`attr_reader` lines) and therefore without a per-test owner by design; 0 unclassified. A line
that differs for any other reason exits 1.

## C. Differential oracle against the mutant gem

`bin/audit mutant` runs in the `sabaku:rails` image, installs `mutant` 0.17.1 and
`mutant-minitest` 0.17.1 into a throwaway `/tmp/gems`, and compares the two engines on
`fixture/minitest_calc`. The dev image has no `make`, so the native `racc` extension cannot
build there; the Rails image can. The declarations live in `harness/audit/Gemfile`; they are
harness dependencies, not runtime dependencies of the gem.

Mutant writes every mutation and its verdict to `.mutant/results/*.json.gz`. The runner reads
that store instead of the CLI's alive-only display, matches each mutated method with sabaku's
analyzer output, and compares killed/survived in both directions. A disagreement is
adjudicated by applying sabaku's mutant to a disposable copy and running the project's native
minitest command; a native verdict against sabaku is a `SABAKU WRONG` result and exits 1.
Neutral mutations are counted separately and not compared.

Measured 2026-12-08:

| Metric | Value |
| --- | --- |
| Mutant mutations across the six fixture methods | 258 |
| Killed / survived / neutral | 144 / 108 / 6 |
| Rewrites present in both engines | 25 |
| Agree (both killed or both survived) | 25 |
| Disagreements | 0 |
| Sabaku wrong per native adjudication | 0 |
| Mutant-only rewrites (operator table) | 233 |
| Sabaku-only rewrites | 98 |

The comparable set is limited by the operator tables: mutant emits `nil`, operand drops and
literal steps that sabaku does not define, and sabaku emits all arithmetic pairs where mutant
flips one operator. The 25 matched rewrites now cover both directions. The unmatched sabaku
rewrites are covered on the kill side by the native oracle in B.

## Self-test (meta-mutation)

`harness/audit/ORACLE.md` is the pre-registration: eight synthetic faults, the device
that must catch each, and the acceptance rule (8/8 detected, clean runs green, a miss
is a harness bug). `./bin/audit self-test` loads one fault with `RUBYOPT` and runs only
the named device. The faults live under `harness/audit/faults/` and are never loaded by
a normal run.

| Fault | Injected defect | Detector |
| --- | --- | --- |
| F1 | every tenth mutant dropped | corpus manifest |
| F2 | id corrupted | corpus id check |
| F3 | line moved 1000 past the span | corpus line_span |
| F4 | replacement loses a byte, parse gate off | corpus reparse |
| F5 | diff allowlist ignored | corpus diff |
| F6 | replacement equals original | corpus noop |
| F7 | one test's coverage dropped | coverage oracle |
| F8 | killed/survived swapped in the report | native oracle |

Measured 2026-12-08: clean corpus/coverage/oracle green, 8/8 faults detected, 0 false
red, about 25 s. F1 originally exposed that the corpus could not see a dropped mutant;
the manifest exists because of it.

## D. Metamorphic suite

| Relation | Claim | Result |
| --- | --- | --- |
| leading comment | ids do not move | HOLDS |
| blank line after every line | sites do not move; a replacement that embeds a multi-line slice may carry the blank line | BOUNDARY |
| local rename | mutant count and operator histogram do not move; ids move because the name is in the replacement | HOLDS |
| method move | mutants inside the moved method keep their ids | HOLDS |
| `begin`/`end` wrap | the meaning set (scope, operator, normalized replacement) does not move; ids move because the AST path grows | HOLDS |

A BROKEN row exits 1. A BOUNDARY row is the documented limit of the id, not a defect; it is
reported so a future change that turns the boundary into a count change is visible.

## E. Gap detector oracle

`./bin/audit gap` is the fault-injection device for the missing/excess detector. The
pre-registration is `harness/audit/GAP-ORACLE.md`: the clean missing and excess fixtures
must be green, and each injected fault must turn its named check red.

| Fault | Injected defect | Detector |
| --- | --- | --- |
| F9 | `drop-killer`: a test that really kills is predicted zero-kill | the deletion verifier refutes it with a non-order reason and the command exits 2 |
| F10 | `ignore-branch`: a survivor with no witness is demonstrated anyway | the equivalent AOR mutant appears in `demonstrated` |
| F11 | `wrong-witness`: the witness values are swapped | `witness_verification_failures` is positive |

Measured 2026-12-08: clean missing and excess green, 3/3 faults detected, 14/14 checks, 0
false red, about 1.3 s. This is the guard that keeps the detector's two claims honest.

## F. Real-bug revert benchmark

`./bin/audit revert` applies one behavioral revert at a time to the pinned micromachine
snapshot in `harness/audit/fixtures/revert/micromachine/`, deletes only the regression test
the revert makes false, confirms the remaining suite is green, and asks the gap detector for
a demonstrated claim on the reverted method.

The snapshot is upstream `soveran/micromachine` at
`9040d037f743b2f050e7d0d5498d88cc1b86478f`. The project's cutest tests are mapped to
minitest by `test/cutest_shim.rb`; the assertions and the library are unchanged. `SOURCE.md`
names the three upstream fixes.

Measured 2026-12-08 with `--per-line=all`:

| Revert | Upstream | Expected lines | Demonstrated | Hit |
| --- | --- | --- | --- | --- |
| predicates return booleans | `19e7d17` | 22-26, 33-37 | 1 (caller line) | miss |
| `trigger!` raises | `b792152` | 26-28 | 2 | hit |
| invalid event error | `589cc41` | 30-32 | 1 (caller line) | miss |

Recall 1/3, precision 2/4 as a lower bound, 4.8 s. The two misses are contract-only
reverts: the remaining tests assert truthiness, so no mutant of the reverted method changes
a covered input while keeping the suite green. The detector puts those claims on a caller
line, not on the contract method, and does not claim the type gap. This is a measured limit,
not a hidden pass.

The benchmark is a report, not a gate. Grow it to five to ten pinned fixes from two projects
before using recall as a release threshold.

## Where to run what

`harness/audit/RECOMMENDATION.md` maps the measured costs to a per-commit, nightly and
release-candidate split. The short version: A, B, the self-test and E are the core; C and F
are nightly; D is cheap enough to keep in the fast loop; held-out runs belong to the
release checklist.

## Rules

- An invariant may be tightened at any time. Loosening one needs an entry here naming the
  invariant that turned out to be wrong, not the run that was inconvenient.
- A violation is never made green by skipping the file that produced it. Unsupported
  syntax is reported as a limit in `README.md`, not hidden.
- The corpus is not edited. A minimal reproduction goes under `test/fixtures` or
  `harness/cases`, with a regression test that fails on the parent commit.
