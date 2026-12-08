# sabaku

Mutation testing for minitest suites. It rewrites one AST node of your source at a time, runs
**only the tests that cover that line**, and reports the mutants your suite failed to notice.

The engine borrows the shape of Google's mutation service (Petrovic & Ivankovic, *"State of
Mutation Testing at Google"*, ICSE-SEIP 2018) and drops the parts that cost more than they pay:

| Idea | This library |
| --- | --- |
| Mutate only the lines a change touches | `--diff=FILE.json` restricts mutants to listed lines |
| Never mutate a line without coverage | a mutant with no covering test is `uncovered`, never run, never scored |
| Suppress *arid* nodes | `Sabaku::Aridity`, Ruby rules, recursive over compound nodes |
| Spend the line on the best operator, not a random one | `Registry::PRODUCTIVITY`, earliest offset as the tie break |
| A mutant is a place in the code, not a byte range | id hashes path, scope, AST path, operator and replacement |
| A survivor no test ever saw is not the same as one a test missed | the dry-run probe pass splits `not_infected` from `not_detected` |

## Install

```ruby
# Gemfile
gem "sabaku", require: false
```

Requires Ruby 3.3 or newer, because Prism (the parser) ships with Ruby from 3.3 and the
gem keeps zero runtime dependencies. Ruby 3.2 is not supported. Verified against
minitest 5.25 and 6.1 on Ruby 3.4.12.

## Run

```sh
# from your project root: minitest suite in test/, sources in lib/
sabaku run

# only mutate the lines in a diff
sabaku run --diff=changed_lines.json

# attach witnesses to survivors and verify redundant tests by deletion
sabaku gap

# what would run, without running it
sabaku list

# environment check
sabaku doctor
```

```
sabaku 0.1.0  files=1  mutants=11  jobs=1

  killed         8   72.7%
  survived       2   18.2%  <- your tests did not notice these
    not detected 1, not infected 1
  timeout        0    0.0%  <- killed by the clock, not by a test
  uncovered      1    9.1%  (no test covers the line; not scored)

  mutation score   80.0%  (killed / killed+survived+timeout)

survivors:
  lib/pricing.rb:25  ROR: volume >= 5 -> volume == 5
  lib/pricing.rb:26  AOR: subtotal * 0.05 -> subtotal % 0.05
```

Exit codes are `0` ok, `1` when the reported score is below `--min-score`, `2` error,
so CI can gate on the score. A campaign that loses a mutant for a reason it cannot explain
exits `2`: the score is computed over the mutants that ran, so a run with errors is not a
measurement of the suite. A mutant no child could measure (a mutation that does not load on
either surface) is reported as `skipped` with the reason, stays out of the score, and does not
fail the run. A first-load child that cannot replace its target, for example a file loaded with
`require_relative` under `--isolation=process`, is an `error` instead: the child never tested the
mutation. That run exits `2`.

```sh
sabaku run --min-score=70 --report=json --output=mutation.json
```

The reported score is printed at one decimal and `--min-score` compares that same value, so the
number in the output and the exit code cannot disagree.

A survivor names a line and the rewrite that survived. Line 25 above says the five-item volume
tier has no test at all: the suite only exercises the ten-item tier.

### Agent report

`--report=agent` is a machine contract for a coding agent that has to decide three things:
whether this run can be trusted, which test to add next, and what changed since the last run.
It is opt-in. The terminal summary and the historical `--report=json` shape do not change.

```sh
sabaku run --report=agent --output=mutation.agent.json
```

One command emits one JSON document. The same envelope covers `list` and `gap`; `command`
names which one. Every list is an object with `items`, `total`, and `truncated`, and arrays
are sorted, so a consumer never has to guess whether a short list is complete. The schema is
[schema/agent.schema.json](schema/agent.schema.json).

```json
{
  "schema_version": "sabaku.agent/v1",
  "command": "run",
  "sabaku_version": "0.1.0",
  "exit_code": 0,
  "status": "partial",
  "score": { "value_pct": 75.0, "killed": 3, "denominator": 4, "measured": true },
  "summary": {
    "mutants": 5, "mutants_total": 5, "measured": 4, "killed": 3,
    "survived": 1, "timeout": 0, "uncovered": 1, "error": 0,
    "skipped": 0, "not_measured": 1, "truncated": false
  },
  "measurement": { "executed": 4, "cached": 0, "probe": 0, "not_run": 1, "errored": 0 },
  "gaps": {
    "items": [
      {
        "id": "c6e54324b8d09f97",
        "status": "survived",
        "measurement": "executed",
        "path": "lib/pricing.rb",
        "line": 22,
        "column": 6,
        "operator": "aor",
        "node": "CallNode",
        "original": "subtotal - discount",
        "replacement": "subtotal % discount",
        "reason": "not_detected",
        "failed_test": null,
        "tests_run": ["PricingTest#test_total_above_the_bulk_threshold_is_cheaper"],
        "tests_passed": ["PricingTest#test_total_above_the_bulk_threshold_is_cheaper"]
      },
      {
        "id": "e276097b8b0aa10b",
        "status": "uncovered",
        "measurement": "not_run",
        "path": "lib/pricing.rb",
        "line": 30,
        "column": 6,
        "operator": "ror",
        "node": "CallNode",
        "original": "total < FREE_SHIPPING",
        "replacement": "false",
        "reason": null,
        "failed_test": null,
        "tests_run": [],
        "tests_passed": []
      }
    ],
    "total": 2,
    "truncated": false
  },
  "previous": { "available": false, "reason": "no_previous_run" }
}
```

What the fields settle:

- `status` is `measured`, `partial`, `not_measured`, or `failed`. `partial` means the campaign
  ran but at least one mutant was not measured; `failed` means a mutant produced no result.
- `score.value_pct` is `null` and `score.measured` is `false` when the denominator is zero.
  A measured zero stays `0.0`, because an empty score and a zero score are different answers.
- `measurement` distinguishes `executed`, `cached`, `probe`, `not_run`, and `errored`. A cached
  verdict did not run a test in this process, and `tests_run` stays empty for it.
- Each survivor carries `original`, `replacement`, the tests that ran and passed, and `reason`
  (`not_detected` or `not_infected`). `diagnostic` is free text and appears only on `error` and
  `skipped` items.
- `exit_code` is the same code the process returns, so a parser does not need the shell.
- `previous` diffs against the last agent run of the same project. The state lives in
  `.sabaku-agent-state.json` beside `--output` (or in the working directory), is gitignored,
  and is only written by `--report=agent`. Delete it to forget the previous run.

`next_actions` is deliberately off by default. Pass `--agent-hints` to add it. It is an
opinion (`strengthen_assertion`, `cover_line`, and so on), and the experiment behind this
contract found no success or turn improvement from carrying it by default.

Useful recipes, all run against the real payload:

```sh
# the gaps, one row each
sabaku run --report=agent | jq -r '.gaps.items[] | [.status, .path, .line, .reason] | @tsv'

# a score that cannot be confused with "not measured"
sabaku run --report=agent | jq -r 'if .score.measured then "\(.score.value_pct)%" else "not measured" end'

# was this run served from cache?
sabaku run --report=agent | jq '.measurement'

# what moved since the last agent run
sabaku run --report=agent | jq '.previous.status_changed[]?'

# the survivors and the tests that passed under them
sabaku run --report=agent | jq -r '.gaps.items[] | select(.status == "survived") |
  [.path, .line, .reason, (.tests_passed | join(","))] | @tsv'
```

The payload carries no wall-clock or per-mutant duration, so two cold runs over the same tree
with no previous state are byte-identical. Run twice with a warm cache and `measurement`
changes on purpose: that is the cache answer, not a different verdict.

### Options

| Option | Default | Meaning |
| --- | --- | --- |
| `--jobs=N` | `1` | mutants in flight at once; also the number of weak-probe children |
| `--timeout=SEC` | `5` | per-mutant deadline |
| `--operators=aor,ror,...` | all | restrict mutation operators |
| `--per-line=N\|all` | `1` | mutants kept per line; `all` keeps every candidate |
| `--diff=PATH` | off | JSON `{"path" => [lines]}` allowlist |
| `--since=REV` | off | only mutate the lines that changed since a git revision |
| `--fail-fast` | off | stop at the first surviving mutant, probe-pass survivors included; the rest are `skipped` |
| `--[no-]baseline` | on | refuse to score a suite that is not green, and re-check each kill against a second load of the file |
| `--env=KEY=VALUE` | none | set an ENV entry before the suite loads (repeatable) |
| `--require=PATH` | none | require after coverage starts, before the tests (repeatable) |
| `--setup=PATH` | none | Ruby file with boot hooks for Rails and friends |
| `--[no-]coverage` | on | test selection; `--no-coverage` runs the whole suite per mutant |
| `--[no-]weak` | on | probe mutants that share a file and selected tests to decide uninfected survivors |
| `--[no-]kill-matrix` | off | run every selected test against each killed mutant and report redundant tests; the score does not change |
| `--witness=MODE` | `search` | gap: attach a survivor's witness from the dry run, a method trace, or generated inputs |
| `--verify-excess=MODE` | `all` | gap: delete every redundant test, only risky zero-kill tests, or none |
| `--max-witnesses=N` | `25` | gap: cap the witness searches |
| `--max-deletions=N` | `12` | gap: cap the deletion campaigns |
| `--isolation=fork\|process` | `fork` | reload a preloaded suite, or boot a fresh process |
| `--report=terminal\|json\|agent\|quiet` | `terminal` | output; `agent` is the machine contract below |
| `--agent-hints` | off | agent: add the opinionated `next_actions` list |
| `--output=PATH` | none | write the JSON report |
| `--min-score=PCT` | none | exit 1 when the reported score is below this |
| `--exclude=GLOB` | none | skip files |
| `--limit=N` | none | cap the mutant count |

Run it from the project root. `lib` and `test` are put on `$LOAD_PATH`, and test files are
discovered with `{test,packs/**/test}/**/*_test.rb`: the app's own suite and the suite a packwerk
package keeps beside its code. A `describe` block from `minitest/spec` is a test class like any
other; its tests are named by the description Minitest prints, because the class itself is
anonymous. Set `SABAKU_TEST_GLOB` to override the pattern. If no files match
or the matched files register no tests, `run` exits `2` rather than reporting the mutants as
uncovered. Set `SABAKU_NO_CACHE=1` to ignore the result cache.

If a test forks internally, Sabaku uses the Minitest result returned by the test, but Ruby
line coverage does not include work done only in that child. To measure those tests, set
`SABAKU_TEST_GLOB` to the relevant test files and run with `--no-coverage`. Lines executed
only during suite boot also have no per-test line coverage. To test boot-only changes,
run with `--no-coverage` so the mutation is in place when the suite loads. Use
`--isolation=process` for that. If the target is loaded with `require_relative`, the first-load
surface cannot replace it, so use `--isolation=fork` when the file can be loaded twice, or
replay the mutation in a disposable copy. `--isolation=fork` reloads the target after the suite
has loaded, which reaches boot-time code only when the file can be evaluated again.

Weak probes run only in fork isolation. When the parent already has a background Ruby thread,
the setup file defines `before_fork`, `child_start`, or `before_test_run`, or a probe group
fails, that group's mutants go through the normal run against the mutated code. A probe group is
an independent fork, so up to `--jobs` of them are in flight at once; the answers are merged in
group order, so the decisions are the same at any width. With the default `--jobs=1` the pass is
serial. Small groups used to make the pass cost more wall than the mutants it decided, because it
ran one group at a time and slept in 10ms steps for each child. It now wakes on the child's exit
and runs `--jobs` groups at once, so the pass costs roughly its own work divided by `--jobs`.

### Local runs for decisions

1. Use a checkout you trust and a disposable test database. Sabaku runs your project's code
   and tests with your local permissions. Process isolation is not a sandbox.
2. Run the project's normal Minitest command first. Keep Sabaku's baseline check enabled too.
3. Start with the file you changed. For a reference run, disable the cache and test selection,
   and apply each mutation in a fresh Ruby process:

   ```sh
   SABAKU_NO_CACHE=1 bundle exec sabaku run lib/pricing.rb \
     --no-coverage --isolation=process --jobs=1 \
     --report=quiet --output=mutation-reference.json
   ```

   Use `bundle exec` if Sabaku is in your bundle. Process isolation cannot replace the target
   when `require_relative` loads it. For a target that can be loaded twice, try fork isolation.
   Otherwise replay the mutation in a disposable copy with the native test command.
4. Check the exit code and the per-mutant results. Do not use a score from a run that exits `2`
   or measures no mutants. Review `error`, `uncovered`, `skipped`, and `timeout` before
   comparing scores. Re-run decisions that matter by applying the exact mutation in a disposable
   copy and running the normal Minitest command.

Use the default coverage selection for faster feedback after validating it against a reference run
for your project. A line can be `uncovered` because the sampler could not attribute its execution
to any test. The cache fingerprints the test tree and Ruby files under `app/`, `config/`, and
`lib/`. Leave it off when changing inputs it does not fingerprint, such as database contents,
`db/schema.rb`, migrations, fixture data, installed gems, or environment variables not passed
with `--env`.

### Kill matrix

A result names the first test that killed a mutant. `--kill-matrix` finds every test that kills
it, and from that, which tests add nothing. After the normal run, each killed mutant gets a second
child that runs the selected tests the first child never reached. The first failure plus that
tail is the mutant's full row. A survivor's row is already known: every selected test passed.
Each test gets one verdict:

| Verdict | Meaning |
| --- | --- |
| `kept` | no other test kills a superset of its kills |
| `subsumed` | another test kills everything it kills, and more; `by` names the strongest such test |
| `duplicate` | another test kills exactly the same mutants and sorts first; one test per such group is `kept` |
| `zero` | selected for a scored mutant and killed none: it runs the code and asserts too little |
| `idle` | never selected for a killed or survived mutant; a `--fail-fast` stop or an errored mutant can leave a covering test here |

Removing every `subsumed` and `duplicate` test keeps every kill, so the score would not move.
The kept tests are a cover, not a minimum one. The terminal lists zero-kill tests, redundant
tests and the tests with the most unique kills. The JSON report adds a `kill_matrix` section,
with tests sorted by id, and a `kills` row on each result.

The flag never changes a status, the score or the exit code. A sweep that times out, crashes,
or names a killer that also fails with the file reloaded and no mutation leaves the mutant's
status alone and gives it no row. The report counts these incomplete rows and marks every test
one of them selected with `?`; completing that row can still change that test's verdict. A
`?` test can also become the dominator of a kept test, so while any row is incomplete, read the
kept list and the unique counts as advice, not a settled answer. Rows are cached, and a cache
warmed without the flag only pays for the tails. Runs with `--baseline` and `--no-baseline`
use separate cache entries, so a verified run does not reuse unverified kills.

A mutant id is `sha1(path, scope, AST path, operator, replacement)`. It can remain unchanged
when a method moves. A stable id does not imply a cache hit. The verdict also depends on the
mutated file contents, the suite, and other campaign inputs.

### Gap report

`--kill-matrix` answers "which tests are redundant?" with a dominance argument over the kill
graph. `sabaku gap` turns that argument into evidence and adds the other half of the audit:

```sh
sabaku gap lib/pricing.rb
sabaku gap --witness=observed --verify-excess=dangerous
```

The command runs a campaign with the kill matrix on, then:

- For every survivor, it looks for a witness that makes the original and the mutant disagree.
  The dry run supplies one when a selected test evaluated a changed value. A forked trace
  supplies the method arguments and return values when a test calls the method but never
  asserts. A bounded search over the literals the tests already use supplies one for a branch
  no test reaches. A survivor with a verified witness is `demonstrated`. A survivor without
  one is `suspected`; when the weak pass saw no changed value it is an `equivalent_suspect`.
- For every `duplicate`, `subsumed`, or `zero` test, it deletes the test, reruns the same
  campaign, and compares the score and every remaining test's kill set. Only an unchanged
  result is `removable-verified`. A deletion that makes the suite fail is `order_dependent`
  and is never called removable.
- The report has `demonstrated`, `suspected`, `removable-verified`, and `uncertain` lists.
  Uncovered lines, aridity-pruned sites, incomplete kill rows, equivalent suspects and
  order-dependent tests live in `uncertain`; none of them enters the score.

The score is the campaign's score. The gap command never changes a `Result`, never adds a
mutant, and never counts a witness as a kill. If a dominance prediction is refuted by a
deletion for a reason other than order dependence, the command exits `2`, because the
detector, not the suite, is wrong.

| Option | Default | Meaning |
| --- | --- | --- |
| `--witness=off\|observed\|search` | `search` | how far to look for a survivor witness |
| `--verify-excess=all\|dangerous\|none` | `all` | delete every redundant test, only risky zero-kill tests, or none |
| `--max-witnesses=N` | `25` | cap the witness searches |
| `--max-deletions=N` | `12` | cap the deletion campaigns |

The normal `run` default stays `--per-line=1`. A gap audit is worth the extra depth on a small
target: `--per-line=all` found 23 demonstrated and 20 suspected claims on
`fixture/minitest_calc` (183 mutants, 0.9s) against 4 demonstrated and 1 suspected at
`--per-line=1` (14 mutants, 0.13s). An existing `--kill-matrix` verdict keeps its meaning;
`gap` is a separate verb.

On `fixture/minitest_calc`, the three covered real gaps are demonstrated with generated
witnesses, the free-gift survivor on an uncovered line is demonstrated from that line, and
the empty-cart guard stays suspected. The measured fixtures are in `harness/README.md`. The
fault oracle and the real-bug revert benchmark are in `harness/audit/README.md`.

## What it does, in five stages

```
Source (Prism AST) --operators--> candidates --aridity--> --diff--> --per line--> Mutants
                                                                                 |
CoverageMap (which test hits which line) --- tests_for ---> selected test ids --->|
                                                                                 v
                                   weak pass: probe the value, decide not_infected |
                                                                                 v
                                              Runner: fork, reload mutated file, run ids
                                                                                 |
                 survived | killed | timeout | error | uncovered | skipped  <--------'
```

1. **Analyze.** Each file is parsed once with Prism. Every node the enabled operators claim
   produces candidate rewrites as byte-range splices. `Replacement#original` must equal the
   exact source slice or the run fails loudly rather than emitting a no-op mutant.
2. **Suppress aridity.** Nodes whose mutation no test can meaningfully assert on are dropped,
   along with the guarded debug-log lines that only serve logging.
3. **Select per line.** Candidates are grouped by `(path, line)` and sorted by operator
   productivity, then by offset. The line keeps the first `--per-line` that re-parse, with no
   random draw, so two runs on the same code keep the same mutants and the cache stays usable.
4. **Collect coverage.** The suite runs once, instrumented, and every test's newly-hit lines are
   recorded. A mutant with no covering test is `uncovered`: not run, not scored.
5. **Probe the values.** In fork isolation, one probe child reloads an instrumented file for
   each group of mutants with the same selected tests. A probe returns the original value and
   checks each replacement against it. When every selected test reaches the expression and sees
   no value change, the mutant is `survived` with reason `not_infected`, without a strong run.
6. **Execute.** For each remaining mutant the parent forks, the child re-evaluates the mutated
   file, runs the selected tests, and reports through a pipe. The parent enforces the deadline,
   kills and reaps, and classifies the exit. A survivor gets `reason: not_detected`.

### Operators

| id | What it does | Applicable to |
| --- | --- | --- |
| `aor` | arithmetic operator replacement (`a + b` -> `a - b`, ...) | `+ - * / %` calls |
| `ror` | relational replacement, plus `true` / `false` | `== != > >= < <=` |
| `lcr` | logical connector replacement (`a && b` -> `a`, `b`, `a \|\| b`, `true`, `false`) | `&&`, `\|\|`, `and`, `or` |
| `sbr` | statement block removal | multi-statement bodies |
| `uoi` | unary operator insertion (`if x` -> `if !(x)`) | `if`, `unless`, `while`, `until` |
| `bool` | boolean literal flip | `true` -> `false` |
| `str` | non-empty string literal -> `""` | string literals |
| `literal` | integer and float step by one, array and hash collapse to empty | integer, float, array, hash literals |
| `selector` | method name swap (`xs.map` -> `xs.each`, `a << 1` -> `a >> 1`) | the method replacement table |
| `call` | drop the receiver, drop the receiver and message, drop or nil an argument, lift a single argument into the call's place | call sites, except Sorbet's `T.*` helpers and the `prop` / `const` field declarations |
| `cond` | branch predicate becomes `true` and `false` | `if`, `unless` |
| `assign` | compound assignment becomes plain assignment (`x += 1` -> `x = 1`) | `+=`, `\|\|=`, `&&=`, ... |
| `return` | the method's last expression becomes `nil` (`def value; compute; end` -> `nil`) | method bodies |
| `control` | `break` and `next` swap | `break`, `next` |

Every operator is on by default. An operator widens the candidate pool; `--per-line` decides how
much of that pool a campaign runs, so `--per-line=1` stays cheap while `--per-line=all` runs the
whole pool.

The per-line budget goes to `ror`, `lcr`, `aor`, `cond`, `uoi`, `bool`, `literal`, `str`, `sbr`,
`selector`, `call`, `assign`, `return`, `control`, in that order. Relational and conditional
rewrites survive the most often in practice, literal and structural ones the least, so a budget
of one spends it where it teaches the most.

A mutation is applied by re-evaluating the file, and re-evaluation redefines a method but never
undefines one. `sbr` therefore never removes a
statement from a file body, a class body or a module body: deleting a `def` there cannot change
behaviour, so the mutant would always survive and teach nothing.

### Aridity

Suppressed because a unit test asserting them is not testing behaviour:

- `puts`, `print`, `p`, `pp`, `warn`, `printf`, `$stdout.*`, `$stderr.*`
- calls on `logger`, `@logger`, `self.logger`, `Rails.logger`, `::Rails.logger`,
  `ActiveSupport::Logger`
- `require`, `require_relative`, `load`, `autoload`
- Sorbet `sig` blocks: sorbet-runtime reads them when the class is defined, so a test can only
  see the error a broken one raises, never the change it describes
- `attr_*`, `include`, `extend`, `prepend`, visibility methods, `alias_method`. A visibility call
  that wraps a definition (`private def m`) is not a call site, but the method it wraps is
  measured
- writes to an all-uppercase constant
- `initialize` bodies that only assign ivars (a default in the signature keeps the method live,
  because a test reads the value the default produced), and `to_s` / `inspect` / `hash` / `==` / `eql?` /
  `<=>` / `method_missing` / `respond_to_missing?`
- string and symbol literals passed to a suppressed call (a log message is not a fault site)
- `__FILE__`, `__dir__`, `__method__`, `freeze`, `frozen?`
- an `if` / `unless` / `while` / `until` whose whole body is a logging call, because mutating the
  guard on a debug log is not actionable

A compound node is arid when every child is arid, which is the paper's rule. The database,
network or filesystem call in an `if` body keeps that `if` live.

## Rails

`--setup` gives a Rails app the hooks it needs: `env`, `require_path`, `after_boot`
(`eager_load!`), `before_fork` (disconnect the pool), `child_start` and `before_test_run`
(per-child database). [`docs/rails.md`](docs/rails.md) has the recipes for transactional
fixtures, per-child SQLite copies, PostgreSQL templates, and MySQL clones, plus what can and
cannot be targeted. `bin/check-rails` runs both campaigns, with a throwaway MySQL server for the
MySQL half.

Sorbet and Packwerk need no hook of their own. A `sig` block following `extend T::Sig` in the
same scope is arid. The call shape of `T.let`, `T.must`, `T.cast`, `T.nilable` (also spelled `::T`)
and the `T::Struct` field declarations is not a mutation
site, so a campaign measures the method bodies instead of the type layer; the values beside those
helpers still mutate. A packwerk package is ordinary autoloaded code under `packs/<name>/app`, so
the setup's `eager_load!` covers it once the app puts those directories on `config.autoload_paths`
(or uses `packs-rails`), and its suite under `packs/<name>/test` is discovered by default.
`fixture/packs_app` is the working example and `test/e2e/packs_test.rb` is the campaign.

## Limits

These are real and deliberate; know them before trusting a score.

- **Mutations are applied by re-evaluating the file.** Method bodies, constants and class-level
  code re-execute correctly. Code behind `define_method` (the block is not re-run), `Struct` and
  `Data` field lists, and anything that would change a superclass cannot be redefined this way.
- **`require_relative` and `__FILE__` resolve against the original path**, because the child
  evaluates the mutated text with that path. Files that depend on load order or on `END` blocks
  may not reload cleanly.
- **A Sorbet `T::Struct` file is measured at its first load.** sorbet-runtime refuses to redefine
  a field on a struct that is already defined, so re-evaluating the file in a forked child raises
  even for a valid mutation. The runner sees the original file raise too and falls back to a fresh
  process per mutant, where the mutated file is the first load. Rails' autoload gets the mutation
  in there, so those mutants are measured, at the cost of a boot each. A project that loads the
  file with `require_relative` cannot be intercepted on that surface, and those mutants are
  `skipped`.
- **A file that cannot be reloaded is measured at its first load.** When a child cannot load its
  file, the runner evaluates the original file once more in the same child shape. If only the
  mutated file raises, the mutant does not load and is `skipped` with that error. If the original
  file also raises, the file cannot be loaded twice, so the mutant is retried in a fresh process
  where the suite loads in its normal order and the mutation is applied at the target's own
  `require` or `autoload`: the file's first load. A retry that still cannot load is `skipped`
  with the reason. Neither is scored. `--isolation=process` uses the same first-load loader for
  every mutant.
- **Per-test coverage runs the instrumented suite once.** A test can run again in each probe
  group that selects it. Neither pass is cached. `--no-weak` removes the probe pass.
- **Weak probes are a shortcut for restricted expression shapes.** They compare values of
  arithmetic, relational and logical expressions over literals, locals, ivars, `self` and
  constants. The comparison assumes evaluating the operators has no observable side effects.
  Use `--no-weak` when that assumption does not hold.
- **Lines executed only at load time** are not attributed to any test, so a mutant whose only
  execution is class-body code is `uncovered`.
- **An endless method (`def m = expr`) never reports a per-test hit** on its own line: Ruby marks
  that line while the class body runs, and a call does not increment it again. Those mutants are
  not `uncovered`; they run every test, because no counter can say which test called the method
  and calling one `uncovered` would score a mutant nobody measured.
- **The kill matrix assumes a test's verdict does not depend on the tests before it.** The sweep
  runs the tail without the prefix that already passed, so a suite with order-dependent tests
  can report a different killer set than one full run would. The status is never affected.
- **`uncovered`, `error`, and `skipped` never enter the score.** They are reported separately so a
  file with no coverage, or a file no child could measure, cannot inflate the number.

## Development

There is no Ruby on the host machine used for this work, so everything runs in the dev container:

```sh
./bin/check                                             # unit + e2e under minitest 5 and 6,
                                                        # packaged gem smoke test,
                                                        # formal regression probes
./bin/practical                                         # the acceptance harness: eight
                                                        # projects this engine was not
                                                        # developed against
./bin/audit corpus                                     # invariant sweep over the pinned
                                                        # Prism fixture corpus
./bin/rt ruby -Ilib -Itest test/e2e/campaign_test.rb   # end to end against the fixtures
./bin/rt sh -c 'cd /app && ruby -Ilib -Itest -e "Dir[\"test/{core,adapters,cli}/**/*_test.rb\"].sort.each { |f| require File.expand_path(f) }"'
```

`harness/` is the answer to "is this practical". Each case is a small project with a claim
written before the engine was allowed to see the result, and `harness/README.md` states the
criteria, the oracle rules and the rule that a criterion may be tightened but not loosened.

`example/` is a cart of 33 lines with a minitest suite, and it ships the campaign output that
suite produces, so a reader can see a report before reading the design. `AGENTS.md` is the working
agreement for changes to this repository.

`formal/` proves the engine's pure part in Lean and model-checks the runner's pool in Quint. Its
regression probes run at the end of `./bin/check`; the proofs need the Lean and Quint toolchain,
so `./bin/formal` runs them on their own. `formal/README.md` lists what is proven and what is
trusted.

`docs/DESIGN.md` is the contract the implementation was built against: value objects, operator
protocol, mutant lifecycle, aridity rules, and the minitest APIs that were verified by probing
rather than guessed. `fixture/` holds the small projects the tests run against: a minitest calc,
a load-time plugin, a source corpus, a Rails app, and a Sorbet + Packwerk Rails app.
