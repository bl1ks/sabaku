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
| `./bin/check-rails` | pending | | |

## Open

| Item | Severity | Area | Summary |
| --- | --- | --- | --- |
| BUG-001 | P0 | analyzer | Two mutation sites with the same coordinate tuple collapse to one id, so the second site is silently dropped (fixed) |
| BUG-002 | P0 | source | A syntax error after an invalid UTF-8 byte in a comment raised `ArgumentError` instead of `Sabaku::Error` (fixed) |

## Fixed

| Item | Severity | Area | Summary | Commit |
| --- | --- | --- | --- | --- |
| BUG-001 | P0 | analyzer | Repeated lexical scopes now carry an occurrence suffix, so their mutant ids stay distinct | 9398cda |
| BUG-002 | P0 | source | The parse-error line count works on bytes, so invalid comment bytes cannot raise during error reporting | this commit |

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
