# Audit device recommendation

Measured 2026-12-08 on the dev container. Costs are wall time, not estimates. The numbers
come from the commands in `harness/audit/README.md`.

## What each device bought

| Device | Evidence | Found | Cost |
| --- | --- | --- | --- |
| A corpus | Prism 962 files / 7,623 mutants; stdlib 150 / 69,560; gems 120 / 59,850; held-out rake 94 / 31,972 and sinatra 100 / 46,243 | BUG-001 and BUG-002 before the fixes; 0 violations after | 3 s pinned, 23-110 s per real-code sample |
| A manifest | per-file mutant count and id digest | the blind spot that let F1 drop mutants unseen | included in A |
| B native oracle | calc 35, grading 38, selection 40, held-out minitest 26 samples | 0 status disagreements | 5-25 s per project, held-out unit minutes |
| B coverage | 61 tests / 16 targets on three projects, plus the 8-test edge fixture | 160 + 30 differing lines, all load-time, 0 unclassified | seconds per project |
| C mutant | 258 mutations, 25 shared rewrites | 0 disagreements, 0 SABAKU WRONG | about 25 s including the scratch install |
| D metamorphic | comment, blank line, rename, method move, begin/end | 4 HOLDS, 1 documented BOUNDARY | under 1 s |
| self-test | 8 injected faults | F1 exposed the missing manifest; F8 exposed a lost `RUBYOPT` | about 25 s |
| E gap oracle | 2 clean fixtures, 3 injected faults | 14/14 checks, 3/3 faults detected, 0 false red | about 1.3 s |
| F revert benchmark | 3 real micromachine reverts | recall 1/3, precision 2/4 lower bound; the two misses are contract-only | about 4.8 s |

## Recommended split

**Every commit**

```sh
./bin/check
./bin/practical
```

These are the existing product gates (86-141 s). Do not put the oracle network installs on
this path.

**Every change to `harness/audit/` or `lib/`**

```sh
./bin/audit self-test
./bin/audit corpus
./bin/audit metamorphic
./bin/audit gap
```

The self-test is the guard that keeps the oracle honest; the corpus is 3 s and catches
structural regressions. A missed fault is a harness bug and blocks the harness change.

**Nightly**

```sh
./bin/audit corpus --corpus=/usr/local/lib/ruby/3.4.0 --limit=150
./bin/audit corpus --corpus=/usr/local/lib/ruby/gems/3.4.0/gems --glob='**/*.rb' --limit=120
./bin/audit coverage fixture/minitest_calc
./bin/audit coverage harness/audit/fixtures/coverage_edges
./bin/audit oracle fixture/minitest_calc 6
./bin/audit oracle harness/cases/selection/project 4
./bin/audit mutant
./bin/audit revert
./bin/formal
./bin/check-rails
```

The real-code samples are the external-validity signal; the fixed fixtures are the
regression signal. `mutant` is nightly because it needs a network install in the Rails image.

**Release candidate or weekly**

```sh
./bin/audit corpus --corpus=/app/tmp/oss/rake --glob='**/*.rb' --limit=100
./bin/audit corpus --corpus=/app/tmp/oss/sinatra --glob='**/*.rb' --limit=100
./bin/audit oracle tmp/oss/minitest 2 --target=lib/minitest/path_expander.rb \
  --tests=test/minitest/test_path_expander.rb \
  --test-glob=test/minitest/test_path_expander.rb --skip-oracle
```

The held-out repositories must stay out of the development corpus. Re-clone by SHA when the
release candidate is cut; do not tune the engine against them.

## What is still not covered

- **Fork and eval child work.** Ruby Coverage does not return it in either the sampler or the
  isolated measurement. The edge fixture shows the two agree; it does not show the child work
  is measured. A behavioral TracePoint oracle is the missing device.
- **Kill-level held-out breadth.** One minitest unit is measured. A full held-out kill
  campaign needs a project whose suite is fast enough for the expensive path.
- **Non-overlapping operators.** Mutant and sabaku share 25 rewrites on the calc fixture.
  Sabaku-only operators are checked by the native oracle, not by the gem.
- **Load-time lines.** Documented limit, not measured as covered.
- **Contract-only reverts.** F misses a revert whose only gap is a return type or an
  exception class, because no behavioral mutant survives the remaining assertions. This is
  a mutation-detector limit, not a witness bug.
- **Branch coverage.** Measured on three suites: 0, 1 and 3 missed branches on covered lines,
  with 0.9-3% wall overhead. The increment is small; branch data stays out of v1.
- **P2.** Out of scope by the product decision.

## Recommendation

Keep A, B, the self-test and the gap oracle as the core. They are cheap, they have
demonstrated a real detection path, and they found both known defects. Keep C and F nightly;
C is the only independent implementation check, and F is the only recall measurement, but
both are too slow or too narrow for every commit. Keep D as a pre-commit identity check. Add
the held-out runs to the release checklist, not to every commit.

The product choices still open are CI wiring, whether a missed fault blocks a release, and
the 1.0 threshold. The measurements above do not decide those.
