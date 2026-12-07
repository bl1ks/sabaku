# Defect ledger

Every defect the audit finds is an item here. An item names the observed behaviour, the
smallest reproduction, the root cause, the fix, and the regression test that fails on the
parent commit and passes after it. Work that has no item is not in scope.

Severity follows the audit brief:

- **P0** wrong killed/survived, a crash, a score or exit code that lies, a leaked child
  process or file descriptor.
- **P1** a deviation from a user-visible claim in `README.md` or `docs/DESIGN.md`.
- **P2** performance, UX, documentation.

## Baseline

Measured 2026-12-07 on the audit host, all commands through `./bin/rt` (Ruby 3.4.12,
Prism 1.5.3, minitest 6.1.0 and 5.25.4). `./bin/formal` runs on the host.

| Gate | Result | Counts | Wall |
| --- | --- | --- | --- |
| `./bin/check` | green | minitest 6: 325 unit, 15 e2e; minitest 5: 325 unit, 15 e2e; packaged gem campaign ok; 4 formal regressions FIXED | 86 s |
| `./bin/practical` | green | 8/8 cases, 279 assertions | 141 s |
| `./bin/formal` | green | Lean build, replay 329 ok / 0 mismatch, Quint typecheck, runner and matrix at 6 steps, every fault variant violates | 803 s |
| `./bin/check-rails` | not run at baseline; final run green | SQLite, Sorbet+Packwerk, MySQL | 15 s |

## Open

None. No unresolved P0 or P1 remains at the end of the campaign.

## Fixed

| Item | Severity | Area | Summary | Commit |
| --- | --- | --- | --- | --- |
| BUG-001 | P0 | analyzer | Repeated lexical scopes now carry an occurrence suffix, so their mutant ids stay distinct | 9398cda |
| BUG-002 | P0 | source | The parse-error line count works on bytes, so invalid comment bytes cannot raise during error reporting | 8ab7ab1 |

## BUG-001: repeated scopes make two sites share a mutant id

**Status:** fixed.

**Observation.** `fixture` corpus file `classes.txt` (Prism v1.5.2 fixtures) contains two
singleton classes:

```ruby
class << not foo
end

class << foo.bar
end
```

An unfiltered `--per-line=all` analysis reports one mutant for `foo.bar` and none for the
line-18 singleton body. A `--diff` run limited to line 18 reports a mutant with id
`b884d7ee7621d61d`, the same id the unfiltered run gives to the line-11 site.

**Smallest reproduction.** Two `class <<` blocks whose expression children produce the same
call rewrite:

```ruby
class << first
  value.foo
end

class << second
  value.foo
end
```

With `--per-line=all` the second site is missing, and both sites, when analysed alone, produce
the same id.

**Root cause.** `Analyzer#descend_scope` gives every `SingletonClassNode` the same scope name
`top::<singleton>` (and every reopening of a class or module the same name). `ast_path` is
relative to the scope, so identically shaped sites in two such scopes have the same
`(path, scope, ast_path, operator, replacement)` tuple. `Mutant#id` hashes that tuple, and
`Analyzer#select_per_line` drops the duplicate with `candidates.uniq(&:id)`. The same happens
for a reopened module or class whose body sites have the same shape.

**Impact.** A real mutation site silently disappears from the campaign. The report claims a
smaller mutant set than the file has, so the score is measured over fewer sites. `--diff` can
report the id at a different line than the unfiltered run. The kill matrix keys rows by mutant
id, so two sites would also overwrite each other when they both run. The verdict cache is not
corrupted because its key includes the mutated source hash, but the id is no longer an
identity.

**Fix.** Give a repeated lexical scope an occurrence suffix (`~2`, `~3`) in the same way
`def` already does. The first occurrence keeps its old name, so existing cache entries for
non-reopened files stay valid. The suffix is computed in `Analyzer#ordinal_scope`.

**Regression test.** `test/core/analyzer_test.rb`, added with the fix: two singleton-class
sites and a reopened module each keep their own id and mutant count.

**Verified.** The new test ran on the parent commit before the fix and failed with
`Expected: [2, 6] / Actual: [2]`. After the fix it passes. `./bin/check` is green with 326
unit tests on minitest 6 and 5, and the Prism v1.5.2 fixture sweep reports 962 files, 7623
mutants, 0 invariant violations.

## BUG-002: a parse error after invalid UTF-8 bytes crashed the error path

**Status:** fixed.

**Observation.** A UTF-8 Ruby file with an invalid byte in a comment and a syntax error
raised `ArgumentError: invalid byte sequence in UTF-8` from `Source#reject_parse_errors`
instead of the intended `Sabaku::Error`.

**Smallest reproduction.**

```ruby
text = "x = 1 # \xFF\nif\n".dup.force_encoding(Encoding::UTF_8)
Sabaku::Source.new("bad.rb", text)
```

**Root cause.** `Source#reject_parse_errors` counted newlines with
`byteslice(...).count("\n")`. `String#count` validates the string's encoding first, so the
invalid byte raised before the file and line could be reported.

**Impact.** A malformed file with a non-UTF-8 comment crashed the analyzer with a traceback
instead of the "does not parse, pass --exclude" error. The audit brief explicitly requires
non-UTF-8 comments in the corpus.

**Fix.** Count on the byte string (`.b`), which does not validate UTF-8.

**Regression test.** `test/core/source_test.rb#test_parse_error_after_invalid_utf8_comment_raises_sabaku_error`.
On the parent commit it fails with the `ArgumentError`; after the fix it asserts the
`Sabaku::Error` names `bad.rb:2`.

## Final verification

HEAD `420cd60` (the harness commits after it do not change `lib/`). Every gate was rerun
after both fixes.

| Gate | Result | Counts | Wall |
| --- | --- | --- | --- |
| `./bin/check` | green | minitest 6: 327 unit / 4,124 assertions, 15 e2e; minitest 5: 327 unit / 4,053 assertions, 15 e2e; packaged gem campaign ok; 4 formal regressions FIXED | 89 s |
| `./bin/practical` | green | 8/8 cases | 126 s |
| `./bin/formal` | green | replay 329 ok / 0 mismatch; Quint typecheck; runner and matrix at 6 steps; every fault variant violates | 804 s |
| `./bin/check-rails` | green | SQLite, Sorbet+Packwerk, MySQL e2e | 15 s |
| `./bin/audit corpus` | green | 962 files, 7,623 mutants, 0 violations | 3 s |
| `./bin/audit corpus --corpus=/usr/local/lib/ruby/3.4.0 --limit=150` | green | 150 files, 69,560 mutants, 0 violations | 110 s |
| `./bin/audit corpus --corpus=/usr/local/lib/ruby/gems/3.4.0/gems --glob='**/*.rb' --limit=120` | green | 120 files, 59,850 mutants, 0 violations | 79 s |
| `./bin/audit oracle` (three projects) | green | 113 sampled mutants, 0 disagreements | ~60 s each |
| `./bin/audit coverage` | green | 6 tests, 54 lines, 13 load-time differences, 0 unclassified | <5 s |
| `./bin/audit mutant` | green | 108 alive gem mutations, 6 sabaku equivalents, 6 agree, 0 disagreements | ~25 s |
| `./bin/audit metamorphic` | green | 5 relations, 4 HOLDS, 1 BOUNDARY | <1 s |
| campaign matrix | green | jobs 1/2/4/8, fork/process, minitest 5/6, cold/warm: 0 status differences, 0 leftover Ruby processes | 2.4 s to 30.3 s per run |

## Remaining unknowns

- The coverage oracle's 13 differing lines are load-time lines. `docs/DESIGN.md` and the
  README already exclude them from per-test attribution; no scored mutant anchors on one in
  the calc fixture. A file that puts a mutatable expression on a load-time line remains a
  documented limit, not a measured pass.
- The mutant differential checks only the direction the gem's CLI exposes: its alive set
  (6 matched, 6 agree). The gem does not name killed mutations, so a sabaku kill that the gem
  would leave alive is covered by the native oracle (device B), not by the gem comparison.
- `bin/audit` is manual. The CI decision is: `check` and `practical` per commit; `formal`,
  the audit corpus, the stdlib/gem samples and `check-rails` nightly.
- P2 (performance, UX, documentation) is out of scope by the product decision; it is not
  claimed green.
