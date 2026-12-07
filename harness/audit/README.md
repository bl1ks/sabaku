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

The first corpus found two defects (BUG-001 and BUG-002 in `docs/BUGS.md`) before it was
pinned. They are now regression tests, not corpus exceptions.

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

Measured: `fixture/minitest_calc` 18 sampled, `harness/cases/grading/project` 38 sampled,
`harness/cases/selection/project` 40 sampled, 0 disagreements.

## C. Differential oracle against the mutant gem

`mutant` 0.17.1 is installed in a throwaway `/tmp/gems` inside `sabaku:rails` (the dev
image has no `make`, so the native `racc` extension cannot build there). `mutant util
mutation -e CODE` emits its mutation set for a snippet, which can be aligned with
sabaku's replacements for the overlapping operator families.

The set comparison is not part of `bin/audit` yet. The kill comparison needs
`mutant-minitest`; the scratch image loads the integration but the first campaign was not
finished inside the prototype's time box. Both are behind the dev-dependency decision in
the audit report. This is recorded as a limitation, not a passing oracle.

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

## Rules

- An invariant may be tightened at any time. Loosening one needs an entry here naming the
  invariant that turned out to be wrong, not the run that was inconvenient.
- A violation is never made green by skipping the file that produced it. Unsupported
  syntax is reported as a limit in `README.md`, not hidden.
- The corpus is not edited. A minimal reproduction goes under `test/fixtures` or
  `harness/cases`, with a regression test that fails on the parent commit.
