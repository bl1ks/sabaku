# sabaku design contract

Every subagent codes against this file. Deviations are surfaced, not absorbed.

The paper this engine started from is Petrovic & Ivankovic, "State of Mutation Testing at Google"
(ICSE-SEIP 2018). It is provenance now, not a constraint. The engine keeps what pays for itself
(diff filtering, coverage selection, aridity) and replaces what does not: the random per-line
pick, offset-derived identity, and the assumption that a survivor needs a child process.

## What survives from the paper

| Paper | This library | Where |
| --- | --- | --- |
| Mutants on changed lines only (diff-based) | `--diff` / `Config#diff_ranges` filters mutants by line | `Analyzer` |
| Lines without statement coverage are not mutated | mutant without a covering test is `:uncovered`, never run | `Runner` |
| Arid nodes are suppressed (expert() on simple nodes, recursive AND on compound) | `Aridity#arid?(node, ancestors)` with Ruby rules | `lib/sabaku/aridity.rb` |
| At most one mutant per line | the line spends its budget on the most productive operator first, with no random draw | `Analyzer`, `Registry::PRODUCTIVITY` |
| Operators AOR, LCR, ROR, SBR, UOI | same ids, Ruby semantics, plus nine Ruby-shaped operators | `lib/sabaku/operators/` |
| Mutant killed / living, test target per file | `:killed` / `:survived`, `CoverageMap#tests_for` | `Runner`, `adapters/` |

## What replaces the paper

| Idea | This library | Where |
| --- | --- | --- |
| A mutant's identity outlives its position | id = sha1(path, scope, AST path, operator, replacement) | `Mutant#id` |
| A line's budget goes to the operators that survive most | fixed productivity order, earliest offset as the tie break | `Registry::PRODUCTIVITY` |
| A survivor is only as strong as what a test observed | the weak pass records `:not_infected` without running a child | `Weak`, `CoverageSampler`, `Runner` |

## Data shapes

These are the core types. Every value object is frozen and `#to_h`-able so the report and the
JSON cache never need a second conversion path.

```ruby
# lib/sabaku/config.rb
Config = Data.define(
  :paths,        # Array[String] files or globs to mutate
  :exclude,      # Array[String] globs
  :operators,    # Array[Symbol] enabled operator ids
  :jobs,         # Integer >= 1
  :timeout,      # Float seconds per mutant
  :per_line,     # Integer (default 1) or Float::INFINITY for `--per-line=all`
  :diff_ranges,  # Hash[String => Array[Range]], nil when mutating whole files
  :coverage,     # Boolean, test selection on/off
  :isolation,    # Symbol, :fork | :process
  :report,       # Symbol, :terminal | :json | :agent | :quiet
  :output,       # String path | nil
  :env,          # Hash[String => String], set before the suite loads
  :requires,     # Array[String], required after Coverage.start, before the tests
  :setup,        # Sabaku::Setup | nil, the --setup hooks
  :setup_path,   # String | nil, the file the setup came from (process isolation)
  :fail_fast,    # Boolean, stop at the first survivor
  :baseline,     # Boolean, refuse to score a suite that is not green and re-check kills
  :weak,         # Boolean, run the dry-run probe pass
  :agent_hints   # Boolean, add the opinionated next_actions to --report=agent
)
Config.default(**overrides) -> Config

# lib/sabaku/source.rb
Source.new(rel_path, text)
  #rel_path    -> String, path relative to the project root
  #text        -> String (frozen)
  #ast         -> Prism::Node (root, parsed once)
  #line_of(offset) -> Integer
  #slice(node) -> String, exactly node.location.slice
  flat_nodes  -> Enumerator[Prism::Node] (preorder, excluding the root)

# lib/sabaku/mutant.rb
Mutant = Data.define(:id, :path, :operator, :line, :column, :node_kind, :original,
                     :replacement, :start_offset, :end_offset, :scope, :ast_path, :weak)
  #id          String, stable: sha1("path\0scope\0ast_path\0operator\0replacement")[0, 16]
  #scope       String, e.g. "top::Shop::Pricing#total"; the nearest def with its owners
  #ast_path    String, child-index path inside the scope, e.g. "1/0/2"
  #weak        Boolean, the analyzer found the rewrite safe to probe
  #line        1-based line number of node start
  #column      0-based byte column of node start
  #node_kind   String, Prism node type, e.g. "CallNode"
  #original    String, exact source slice being replaced
  #replacement String, replacement source text
  #description String, e.g. "AOR: 4 + 5 -> 4 - 5"
  #to_h        Hash
Mutant#splice(text) -> String   # text with [start_offset, end_offset) replaced
Mutant#key -> Array             # [path, scope, ast_path, operator, replacement]
Mutant#start_offset, #end_offset  Integers into the source
```

`Mutant` carries its own offsets because the offsets must survive a round trip through the JSON
cache, but they are not part of the id: a method that moves keeps its cache entries. `splice`
never re-parses.

```ruby
# lib/sabaku/operators/registry.rb
# An operator is a module with three methods.
Operator.id           -> Symbol                 # see Registry.ids above
Operator.node_types   -> Array[Class]           # Prism node classes it applies to
Operator.mutations(node, source) -> Array[Replacement]
Replacement = Data.define(:original, :replacement)
# `original` must be `source.slice(node)` exactly; the Analyzer verifies this before emitting
# a Mutant and raises on mismatch, so a bad operator fails loudly instead of producing a no-op.

Operator::Registry.ids -> Array[Symbol]         # :aor :ror :lcr :sbr :uoi :bool :str
                                                # :literal :selector :call :cond :assign
                                                # :return :control
Operator::Registry.fetch(id) -> Operator
Operator::Registry.defaults -> Array[Symbol]    # every id above; depth is --per-line
Operator::Registry.rank(id) -> Integer          # index in PRODUCTIVITY; unknown ids sort last
```

```ruby
# lib/sabaku/aridity.rb
Aridity.new #arid?(node, ancestors) -> Boolean
# simple node: expert(node, ancestors)
# compound node: all children arid (recursive, per paper equation 1)
```

```ruby
# lib/sabaku/analyzer.rb
Analyzer.new(sources, config) #each -> Enumerator[Mutant]
Analyzer.new(...).mutants     -> Array[Mutant]  # deterministic order: path, offset, operator
```

The walk threads two coordinates down the tree: `scope` (the nearest `def`, qualified by its
class and module owners) and `ast_path` (child indices from the scope's first child). A mutant
anchored on a `def` line belongs to the scope that contains the `def`, not to the new one.

Per line, candidates sort by `Registry.rank`, then `start_offset`, then operator name, then
replacement. The line keeps the first `per_line` candidates that re-parse. There is no draw and
no seed: the same code always keeps the same mutants.

```ruby
# lib/sabaku/weak.rb
Weak.reset!                       # clears the runtime state before a dry run
Weak.eligible?(operator, node)    # Boolean: pure operands, a rewritable value
Weak.instrument(source, mutants)  # -> [probed_text, Array[Probe]] | nil
Weak.apply(text, probes)          # splices the probe calls into text
Weak.report                       # -> Report(seen:, infected:)
Report#decision(mutant, selected_ids) -> :not_infected | :infected | :unknown
Report#witness(mutant, test = nil) -> {test:, original:, mutated:} | nil
```

A probe wraps one expression and every mutant of that expression:

```ruby
::Sabaku::Weak.evaluate((a - b), [["id1", -> { (a + b) }], ["id2", -> { (a * b) }]])
```

`evaluate` returns the original value, so the pass cannot change behaviour. It records `seen`
for every selected test that evaluated the expression and `infected` for every form whose value
differed or raised. `:unknown` means the probe is missing or a selected test never evaluated the
expression, and the mutant must run. `witness` keeps the first original/mutated pair a test
observed; the gap audit uses it as a `:weak` witness.

Only pure expressions are probed: literals, local and ivar reads, `self`, constants,
parenthesised pure expressions, and binary or logical nodes of those. A method call on a local
(`a.size`) stays off the list because nothing proves it is free of side effects.

```ruby
# lib/sabaku/coverage_map.rb
CoverageMap.empty
CoverageMap#record(test_id, hits)         # hits: Hash[path => Array[Integer] | Set[Integer]]
CoverageMap#tests_for(path, line)         -> Array[String] sorted
CoverageMap#merge(other)                  -> CoverageMap
CoverageMap#to_h / .from_h                # JSON round trip
```

The coverage sampler owns per-test coverage collection; `CoverageMap` is a plain value that only
answers "which tests execute this file and line".

```ruby
# lib/sabaku/test_selection.rb
TestSelection.new(coverage_map)
TestSelection#tests_for(mutant, source)   -> Array[String], ordered by reach then id
```

The runner and the coverage sampler both ask `TestSelection` which tests a mutant needs, so the
weak pass groups eligible mutants by path and the exact ordered list of selected tests. After
coverage and baseline verification, the sampler forks a child for each group. The child reloads
only that file, runs only those tests in that order, and returns observations and diagnostics.
Each probe starts from the same unprobed Ruby memory as a strong fork. Forking does not isolate
external files, sockets, or databases. Sabaku uses strong execution instead when the platform
cannot fork, process isolation is selected, the parent has background Ruby threads, or the
campaign uses isolation hooks. A failed probe provides no shortcut verdicts for its group.

```ruby
# lib/sabaku/adapters/minitest.rb
MinitestAdapter.new     -> adapter
adapter.preload!        -> void          # loads the project's tests into this process
adapter.test_ids        -> Array[String] # stable ids, minitest native
adapter.run(ids)        -> Outcome       # runs those ids only, in this process
adapter.sweep(ids)      -> Sweep         # runs every id, whatever the earlier ones did
adapter.test_location(id) -> [String, Integer] | nil  # [absolute path, line]
Outcome = Data.define(:ok, :failed_id, :error, :assertions)
# ok: Boolean, error: Exception | nil, assertions: Integer, summed over the ids that ran
Sweep = Data.define(:failed_ids)                 # every id that failed, in the given order
```

Discovery fails if no files match the test glob or the matched files expose no runnable test
methods. The CLI exits `2`; disabling coverage cannot fix a missing suite. The default glob is
`{test,packs/**/test}/**/*_test.rb`, so a packwerk package's suite is part of the suite the
adapter loads; `SABAKU_TEST_GLOB` replaces the pattern. A test class is any `Minitest::Test`
subclass with a runnable method defined in a matched file. `minitest/spec`'s `describe` makes an
anonymous subclass, so the test id uses the description it overrides `#name` with.

`preload!` then repeated `run(ids)` in forked children is the fast path. `MinitestAdapter#run` must never
raise for an ordinary test failure, and must never call `exit`. The result returned by a test's
`run` determines its verdict. A test that forks can return a failing result while its parent
instance still has an empty failure list. `run` and `sweep` use the same verdict. Cache
version 4 rejects verdicts produced before the forked-result and weak probe fixes.

Per-test line deltas exclude work done during suite boot or only in a test's own child
process. Bypass line-based selection with `--no-coverage` for these cases. For boot-only
changes, also use `--isolation=process` so the mutation is in place when the suite loads.

```ruby
# lib/sabaku/runner.rb
Runner.new(config, analyzer:, adapter:, coverage_map:, weak:) #call -> Array[Result]
Result = Data.define(:mutant, :status, :duration, :failed_test, :message, :reason, :kills)
# status: :killed | :survived | :timeout | :error | :uncovered | :skipped
# reason: :not_detected | :not_infected | nil. A survivor without a reason was not classified.
# :skipped means --fail-fast stopped before this mutant was scheduled, or no
# child could measure it (the mutation does not load, on either surface)
# kills: Kills | nil. Only under --kill-matrix, only on killed and survived results, and
# only when every selected test ran to a verdict. A killed row contains failed_test when
# the child named one; a child that died before reporting leaves failed_test nil.
Kills = Data.define(:tested, :killers)            # killers ⊆ tested, both sorted

# lib/sabaku/kill_matrix.rb
KillMatrix.from(results, universe:, selected:)     # selected: {mutant id => test ids}
KillMatrix#verdicts -> Array[Verdict]               # one per test, sorted by id
Verdict = Data.define(:test, :kind, :kills, :unique, :tested, :by, :provisional)
# kind: :kept | :subsumed | :duplicate | :zero | :idle
```

Mutant lifecycle, the whole state machine:

```
candidate --(arid)--> dropped
candidate --(diff filter)--> dropped
candidate --(no covering test)--> uncovered
candidate --(covering tests, weak said not_infected)--> survived(:not_infected), no child
candidate --(covering tests)--> queued --> running --(child exits 0)--> survived(:not_detected)
                                                 |--(child exits 1)--> killed
                                                 |--(child killed by signal / deadline)--> timeout
                                                 |--(child exits 1 with no summary)--> killed
                                                 |--(mutated file does not load)--> skipped
                                                 |--(file cannot be reloaded)--> first-load child
                                                 |     |--(measured)--> survived | killed | timeout
                                                 |     '--(does not load)--> skipped
                                                 '--(other child failure)--> error
candidate --(--fail-fast saw a survivor first)--> skipped
```

Under `--kill-matrix`, one pass follows the pool and the kill checks, and it never writes a
status:

```
killed (failed_test t, selected s) --(nothing after t in s)--> row {t}
killed --(sweep child runs s after t)--> clean payload --(swept killers pass the reload check)--> row {t} ∪ failed
                                    '--> timeout / crash / bad payload / a killer fails unmutated --> no row
survived --> row {} (every selected test already passed)
```

A kill whose child died before naming a test sweeps the whole selection. The pass runs even when
every mutant was a cache hit, and `--fail-fast` does not stop it, because it asks about kills
already counted.

The probe pass decides some survivors before any child runs, so `--fail-fast` has two halting
points, not one: a survivor the dry run proved stops the campaign before the first fork, and a
survivor a child produced stops it before the next fork. Both leave the mutants that were never
scheduled `skipped`, and both keep the verdicts the dry run already paid for: a cache hit or a
`not_infected` decision behind the first survivor is still reported, because dropping it would
throw away evidence already bought.

`score` = killed / (killed + survived + timeout). A survivor keeps its full weight whether a test
noticed the change (`:not_detected`) or no test ever saw one (`:not_infected`); the report splits
them so the number and the explanation cannot disagree. `uncovered`, `error` and `skipped` are
reported separately and never enter the denominator.

## The agent contract

`Report` is still the human and legacy JSON surface. `AgentReport` is a second, opt-in reading
of the same `Result` list for a consumer that must decide whether to trust the run, which test
to add, and what moved since the previous run. It never re-runs or re-parses anything. The CLI
computes the exit status first and hands it in, so the payload and the process cannot disagree.

```ruby
# lib/sabaku/agent_report.rb
AgentReport.new(report, config, exit_code:, selected_tests:, cached_ids:,
                mutants_total:, next_actions:)
AgentReport#to_h                  -> Hash, the machine contract
AgentReport#record!               -> Boolean, write the previous-run snapshot
AgentReport.list(mutants, total:, exit_code:)       -> Hash, the list envelope
AgentReport.gap(gap_report, exit_code:)             -> Hash, the gap envelope
```

The contract fixes four ambiguities the old JSON left open:

1. A zero denominator is `score.value_pct = null` with `score.measured = false`; a measured
   zero is `0.0` with `measured = true`. `Report#denominator` and `Report#measured?` are the
   single source for that split.
2. A cache hit is a fact only the runner knows. `Runner#cached_ids` reports the entries
   answered from `Cache#fetch`, and `AgentReport` turns each result into one of `executed`,
   `cached`, `probe`, `not_run`, or `errored`. A survivor answered from cache has an empty
   `tests_run`; it did not run a test in this process.
3. Every list is `{items, total, truncated}`. The terminal caps were prose; this is the
   machine shape.
4. The payload carries no wall-clock or per-mutant duration, and every array is sorted
   (`path`, `line`, `column`, `id` for gaps; test ids for tests). Two cold runs with the
   previous state removed are byte-identical. Cache state is the one legitimate byte change between runs.

`selected_tests` is `Runner#selections`, keyed by mutant id. A survivor's `tests_run` and
`tests_passed` are the selected tests that ran to a green child. `reason` is the existing
`:not_detected` / `:not_infected` enum, never a sentence. Free-text diagnostics survive only
on `error` and `skipped` items under `diagnostic`.

`previous` compares the current status map with `.sabaku-agent-state.json`, written beside
`--output` or in the working directory. It is gitignored and only `--report=agent` writes it.
The diff names `status_changed`, `gaps_opened`, `gaps_closed`, and the before/after score;
mutant ids are the join key, so a moved method still matches.

`next_actions` is deliberately opt-in (`--agent-hints`). It is a recommendation, not a fact;
the measured experiment found no success or turn benefit from carrying it by default.

The same envelope wraps `list` (`status: "not_run"`, one item per mutant) and `gap`
(`missing`/`excess`/`uncertain` as truncated blocks plus the audit summary). Each has
`schema_version`, `command`, `sabaku_version`, and `exit_code`.

## The gap audit

`sabaku gap` is a second reading of a finished campaign, not a second campaign shape. It runs
the same `Runner` with `kill_matrix: true`, then asks two questions the score cannot:

1. Is a survivor a missing test that can be demonstrated?
2. Is a redundant test safe to delete?

The command never writes a `Result`, never adds a mutant and never changes the score. It is a
separate verb, so an existing `--kill-matrix` verdict keeps its meaning.

```ruby
# lib/sabaku/gap.rb
Witness = Data.define(:kind, :test, :input, :original, :mutated)
# kind: :weak | :trace | :generated

Missing = Data.define(:mutant, :witness, :reason, :witness_verified)
# demonstrated? is !witness.nil?. reason: :no_witness | :equivalent_suspect | :uncovered_gap
# witness_verified is false only for an audit fault; a normal witness is true by construction.

Excess = Data.define(:test, :kind, :kills, :tested, :by, :assertions, :broad_raise,
                     :prediction, :verification, :reason, :details)
# kind: :duplicate | :subsumed | :zero
# prediction: :removable | :risky
# verification: :verified | :refuted | :skipped

Uncertain = Data.define(:kind, :subject, :reason, :detail)
# kind: :uncovered | :unmeasured | :incomplete | :order_dependent |
#       :equivalent_suspect | :aridity | :aridity_count

Report = Data.define(:score, :measured, :mutants, :missing, :excess, :uncertain, :summary,
                     :wall_ms)
```

`Gap::Detector` consumes the campaign's `results`, `KillMatrix`, `CoverageMap`,
`Weak::Report`, adapter, analyzer, sources and mutants. It returns the same `score` the
campaign computed. `wall_ms` starts before the coverage pass, so it is the command's cost,
not only the report-building time.

### Witnesses

A witness is only returned after both sides ran:

1. `weak` reuses the dry run's values. `Weak::Report#witness(mutant)` returns the first test
   that evaluated the changed expression and the original/mutated pair. This is the cheapest
   source and is available only for the pure expressions the dry run probes.
2. `trace` runs the selected tests twice in forked children, once as loaded and once with the
   mutation spliced in. A `TracePoint` records every call to the method that contains the
   mutant, its arguments and its return value. A difference is a witness. This is the source
   for a test that calls the code and never asserts on the value.
3. `generated` runs a bounded search over literals the project's own tests already use, plus
   a small boundary set (`:unknown`, `nil`, `true`, `false`). It constructs the receiver
   from the constructor's parameters, calls the enclosing method, and compares return values
   and exceptions. `GeneratedProbe::MAX_ATTEMPTS` and the campaign timeout bound it. This is
   the source for a branch no selected test reaches.

The witness search runs for survivors and for `uncovered` mutants. An uncovered mutant can
still be a demonstrated missing test; it stays out of the score either way. A survivor with
no witness is `suspected`. A survivor the weak pass classified `:not_infected` is an
`equivalent_suspect`. If no source distinguishes the two sides, the detector does not claim
the test is missing.

### Deletion verification

For each `duplicate`, `subsumed` or `zero` test, `Gap::DeletionVerifier`:

1. Removes the test from the adapter and from every `CoverageMap` entry.
2. Runs the remaining suite with no mutation in a child. If it fails, the test is
   `order_dependent` and the deletion campaign is not spent.
3. Otherwise reruns the campaign with the same weak report, analyzer, mutants and config,
   but with the test absent.
4. Compares the score, the status of every mutant that was counted before, and every
   remaining test's kill set. All three must be unchanged for `:verified`.

A `:refuted` row whose reason is not `order_dependent` is a detector mismatch. The command
reports it and exits `2`. An `:order_dependent` refutation is a property of the suite; it is
listed under `uncertain` and never under removable.

`--verify-excess=all` verifies every candidate up to `--max-deletions`. `dangerous` verifies
only zero-kill tests with a positive assertion count or a broad `assert_raises` (one argument,
no message or regexp). `none` predicts without deleting. The default is `all`; the terminal
report caps each list at 20 rows and the JSON carries every row.

Deletion verification runs the suite and the campaign in forked children. On a platform
without `fork` it reports `:skipped` with `:unsupported`; it never turns "could not check"
into "safe to delete".

### Detector faults

`SABAKU_GAP_FAULT` loads one of `drop-killer`, `ignore-branch` or `wrong-witness` into the
detector. A normal campaign leaves it unset. `./bin/audit gap` proves that each fault turns
its named check red; the pre-registration is `harness/audit/GAP-ORACLE.md`.

## The dry run (coverage, then probes)

`CoverageSampler#call` owns both passes, in this order, in the parent:

1. `Coverage.start` if it is not already running, then `Boot.require_paths`, `preload!`, and the
   `after_boot` hook. Coverage must start before the project loads.
2. Every test runs once, in process, and its newly-hit target lines are recorded in a
   `CoverageMap`. A red suite fails the run before any mutant is spent (unless `--no-baseline`).
   The same run records `CoverageSampler#assertion_counts`, one assertion total per test id;
   the gap audit reads it to tell a zero-kill test that asserts nothing from one that asserts
   an unrelated contract.
3. The weak pass reloads probe-instrumented copies of the target files over the originals, then
   runs only the tests the runner can select for a probe-eligible mutant. `Weak.test_id` is set
   to the running test so every probe attributes its evaluation. A probe that cannot be installed
   (a file whose reload raises, a mutant without pure operands, or a probe child that exceeds
   the configured timeout) leaves its mutant `:unknown`, which runs normally. The sampler
   terminates and reaps an unfinished probe child when it times out or unwinds.

   A probe group is one fork, and the groups are independent, so the sampler keeps up to `jobs`
   of them in flight. The parent learns a probe is over from a pipe that closes when the child
   exits, not from polling the process table, and the answers are merged in group order.
   Concurrency therefore changes only how long the pass takes. The same groups run, they return
   the same verdicts, and they merge in the same order at every width. With `jobs` at its
   default of 1 the pass is the serial one described above.

One line kind has no per-test owner. Ruby marks an endless method's line (`def m = expr`) when the
class body runs and never increments it on a call, so the delta after a test is zero even though
every call executed it. `TestSelection#unattributable?` recognises that line, and the runner runs
every test for mutants on it. Naming it `:uncovered` would be cheaper and would drop real mutants
from the score, which is the one lie this engine cannot tell.

The passes are separate because code compiled by `eval` is not instrumented: doing both at once
would erase the probed files' line counts. The price is one extra run of the tests that can reach
a probe, paid only when at least one mutant is probe-eligible. `--no-weak` skips the pass and the
classification.

The probe text is evaluated with the original absolute path, so `__FILE__` and `require_relative`
behave as they do in the file. The file body does re-execute, which is the same surface the cache
reload and first-load paths already assume.

## Mutation application (the one load-bearing trick)

Ruby has no supported API to replace a defined method body, so the child re-executes the source
file after the splice:

1. Parent: `preload!` loads the framework and the project tests once. Test code is now resident.
2. Per mutant: `fork`. The child leads its own process group, so the deadline also kills
   processes the test started itself.
3. Child: `eval(mutant.splice(source.text), absolute_path, 1)`. Re-executing the file re-opens the
   classes it declares and replaces their method bodies. The original path is kept so
   `require_relative` and `__FILE__` resolve as they do normally.
4. Child: `adapter.run(selected_ids)`, then `exit!(0)` or `exit!(1)`.
5. Parent: wait with deadline, classify.

A file that cannot be loaded twice is not a mutation that cannot be measured. After the pool
drains, one reload control per file re-evaluates the unmutated file in the same child shape. If it
raises, the file is the reason the fork child failed, so the mutant moves to the first-load
surface. If the unmutated file loads, the mutation is unloadable and the mutant is `:skipped` with
that error.

The first-load surface is `runtime/bootstrap.rb` in a fresh process. The project's suite loads in
its normal order, and `runtime/first_load.rb` substitutes the mutated source at the moment the
project loads the target: a `require` is answered with an `eval` of the spliced text, and an
`autoload` registered for the target is redirected to a generated shim that does the same. The
mutation is therefore the file's first load, with the rest of the project already loaded. A
pending autoload for the same constant is removed first; otherwise the file's own `module` line
would fire it and lose the constant.

The child's deadline carries the measured cost of a bare first-load child (one neutral boot), so
the preload is not charged to the mutant. A boot error on this surface means the suite cannot load
with the mutation, and the mutant is `:skipped` with that reason. A kill on either surface is kept
only when the same test passes with no mutation applied on that surface; a kill that only the
second load or only the first load caused becomes `:error` with `unverified kill`.

Limits, documented in the README and reported rather than silently passed:
`require_relative` and files something loaded before the loader was installed cannot be
intercepted. When the target was already loaded, the child names that instead of evaluating over
a copy. On the fork path the mutant is `:skipped`; under `--isolation=process` it is `:error`,
because a process child cannot tell that miss from a broken setup. Mutations inside
`define_method` blocks, inside `Struct`/`Data` field lists, or in a file whose reload redefines a
constant differently still raise, and land in the reload-control branch.

`isolation: :process` replaces steps 2 to 4 with a fresh `ruby` process per mutant running the
minitest adapter with the selected test ids in the environment; it uses the same first-load loader
for every mutant. Slower, and the fallback surface for a file that fork isolation cannot load twice.

## Cache

`Cache` stores one entry per `Runner#cache_key`, which hashes:

- the cache format version and the campaign fingerprint (test tree, Ruby files under `app/`,
  `config/`, `lib/`, and `packs/`, setup, configured ENV, `--require`, isolation, baseline
  policy, weak mode, timeout)
- `Mutant#id` (path, scope, AST path, operator, replacement)
- sha256 of the full mutated source that would be loaded
- Ruby version and the selected test ids

A hit skips the child and reports the stored status and reason with duration 0. Only killed and
survived rows are stored; `:uncovered`, `:error`, `:skipped`, `:timeout`, and first-load verdicts
are not. The project digest is not a runtime dependency trace. Database state, `db/schema.rb`,
migrations, fixture data, and installed gems can change a verdict without changing it. Use
`SABAKU_NO_CACHE=1` for runs that must not reuse earlier verdicts.

A killed entry may also carry `killers`, its kill-matrix row. The key is optional, so the format
version does not move. A malformed row is dropped and the status kept, and a store without
`killers` keeps the row already stored for the same status and failed test. `--kill-matrix` is
not in the fingerprint: it cannot change a status, so it must not split the cache.

## Aridity rules for Ruby (expert())

Suppressed because unit tests do not assert them, or because killing them teaches nothing:

- calls to `puts`, `print`, `p`, `pp`, `warn`, `$stdout.*`, `$stderr.*`, `Kernel#printf`
- calls on a receiver named `logger`, `@logger`, `self.logger`, `Rails.logger`,
  `::Rails.logger`, `ActiveSupport::Logger`
- `require`, `require_relative`, `load`, `autoload`
- Sorbet `sig` blocks after `extend T::Sig` in the same lexical scope: only declarations with
  this evidence are arid, since another DSL can use `sig` to run ordinary application code
- `attr_accessor`, `attr_reader`, `attr_writer`, `include`, `extend`, `prepend`, `private`,
  `protected`, `public`, `module_function`, `alias_method`, `using`. A visibility call that
  wraps a definition (`private def m`) is not a call site, and the definition it wraps is
  measured on its own
- assignment to an all-uppercase constant (`MAX_RETRIES = 3`)
- `def initialize` bodies that only assign ivars, and `def to_s`, `inspect`, `hash`, `==`, `eql?`,
  `<=>`, `method_missing`, `respond_to_missing?` bodies. A default in the signature keeps the def
  live: the default is evaluated at call time and a test reads it through an accessor
- string and symbol literals that are arguments of a suppressed call (a log message is not a fault
  site)
- `__FILE__`, `__dir__`, `__method__`, `freeze`, `.frozen?`, `# frozen_string_literal: true`
- compound node: arid iff every child is arid
