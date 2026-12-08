# App benchmark: Redmine

`bench/app/` measures one campaign against Redmine, a large Rails app with a
Minitest suite. The synthetic project in `bench/project` and the ActiveSupport
comparison in `docs/PERF-ACTIVESUPPORT.md` both miss what a web app adds: Rails
boot with eager loading, a coverage pass over thousands of tests whose fixtures
are committed to a database, a database in every fork child, and test selection
over controller and integration tests rather than unit tests alone.

The measured number is in `docs/PERF-APP.md`.

## Target

| | |
| --- | --- |
| Repository | `redmine/redmine` at `47fea98` (2026-12-07) |
| Framework | Rails 8.1.4.1, Ruby 3.4.12, Minitest |
| Size | 167k lines under `app/`, `lib/` and `test/` |
| Suite | `bin/rails test`: 6,523 runs, 792s, 0 failures, 11 skips |
| Database | SQLite, the `sqlite3` leg of Redmine's own CI matrix |
| Scope | `test/**/*_test.rb` except `test/system`, matching `bin/rails test` |

Redmine's tests use `fixtures :all` and transactional tests, with a handful of
transaction and nested-set tests that opt out of transactions. That mix is the
reason the child database is a copy of the parent's file rather than a shared
file: see `redmine.rb`.

## Run

Build the workspace once. The script clones the pinned commit, builds the image,
migrates the test database and creates the SCM fixtures the suite expects.

```sh
bench/app/setup.sh /tmp/redmine
```

One campaign:

```sh
docker run --rm \
  -v /tmp/redmine:/app -v "$PWD:/sabaku:ro" -v /tmp/out:/out \
  -w /app --user "$(id -u):$(id -g)" -e HOME=/tmp \
  sabaku:redmine bundle exec ruby /sabaku/bench/app/one.rb \
  --setup=/sabaku/bench/app/redmine.rb --paths=app/models --limit=100 \
  --jobs=8 --timeout=60 --output=/out/report.json
```

Repeated campaigns with the verdict gate and the summary table:

```sh
ruby bench/app/run.rb --app=/tmp/redmine --reps=3 --jobs=1,2,4,8 \
  --test-glob='test/unit/issue_test.rb' --paths=app/models/issue.rb \
  --diff=/tmp/issue-visible.json --limit=25
```

`run.rb` resets `db/test.sqlite3` before every rep, runs `one.rb` in a fresh
container, and aborts when two reps disagree about any mutant's status. A faster
run that measured different verdicts is not a result.

## What `one.rb` reports

Wall and counts come from the library's own seams, wrapped by prepending, so
the measured code is the code users run:

| Field | Meaning |
| --- | --- |
| `boot_require` | `require ./config/environment`, the Rails boot |
| `boot_after_boot` | `Rails.application.eager_load!` |
| `test_load` | loading the test files and discovering test ids |
| `coverage` | the serial coverage pass, one run per test |
| `runner` | the mutant pool: forks, selected tests, verdicts |
| `test_s` | parent-side duration of each test during the coverage pass |
| `selected_tests` | how many tests test selection picked per mutant |
| `result_s` | per-mutant duration from the JSON report (child side) |

The coverage pass runs in the parent, so `test_s` and `coverage` are complete.
The child-side test times are not visible to the parent; `result_s` is the
parent's view of each child's lifetime.

## Two choices the harness makes

- **Prism 1.9.** Redmine's lock resolves Prism 2.1, where `Prism::MissingNode`
  no longer exists and sabaku's call operator raises. `setup.sh` writes a
  `Gemfile.local` that pins `prism ~> 1.9`, the line the engine is tested
  against. This is a harness workaround, not a claim that the engine supports
  Prism 2.
- **A database per child, copied at fork time.** Redmine commits fixtures into
  the parent database during the coverage pass; Rails only memoizes the load
  per process. A child must therefore see the parent's `db/test.sqlite3`, not a
  clean schema, or every fixture-dependent test fails. The copy also keeps the
  non-transactional tests from writing a file another child is using. The
  parent checkpoints WAL in `before_fork` so the copy is complete.

## Limits

- The numbers are one host (20 cores, shared) with the load recorded in
  `docs/PERF-APP.md`. Absolute walls move with the host; the phase shares and
  the per-mutant cost are the portable part.
- The coverage pass instruments everything loaded after `Coverage.start`,
  including Rails gems loaded by `config/environment`. That is what sabaku does
  on a Rails app, but it is more instrumentation than the app's own files need.
- SQLite is Redmine's CI configuration for one matrix leg, not its production
  database. A MySQL or PostgreSQL leg would move the per-test cost.
- System tests are out of scope for both the reference suite and the campaign.

## Driving from a container

`run.rb` only needs Ruby and a docker CLI. When the host has no Ruby, run the
driver in a container that mounts the socket and the same absolute paths, so
the nested `docker run -v` arguments still name host paths:

```sh
docker run --rm --user "$(id -u):$(id -g)" \
  --group-add "$(stat -c '%g' /var/run/docker.sock)" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v /usr/bin/docker:/usr/bin/docker:ro \
  -v "$PWD:$PWD" -v /tmp/redmine:/tmp/redmine -v /tmp/out:/tmp/out \
  -e HOME=/tmp -w "$PWD" ruby:3.4-slim \
  ruby bench/app/run.rb --app=/tmp/redmine --reps=2 --jobs=1,2,4,8 \
  --test-glob='test/unit/attachment_test.rb' --limit=65 \
  --out=/tmp/out
```

## Recommended scope

The naive command is misleading twice, and both tails are measured rather than
guessed.

**Webhook tests.** `test/unit/webhook_test.rb`, `test/unit/webhook_payload_test.rb`,
`test/unit/lib/webhook_endpoint_validator_test.rb` and
`test/functional/webhooks_controller_test.rb` validate endpoints over the
network. In the verbose suite, 44 tests took 5s or more and accounted for 531s
of the 780s total; the slowest was 80.8s. A benchmark can quarantine them and
report the suite both ways:

```sh
docker run --rm ... -e SABAKU_APP_SKIP_FILES=webhook \
  sabaku:redmine bundle exec ruby /sabaku/bench/app/one.rb ...
```

**Alias-then-redefine files.** Eight models do `alias :base_reload :reload`
(or `destroy_without_reassign`) and then redefine the aliased method. Fork
isolation re-evaluates the file in the child, so the alias points at the new
definition and the method recurses. Exclude them from a fork campaign:

```text
--exclude='app/models/{issue,member,project,user,version,custom_field_enumeration,enumeration,issue_category}.rb'
```

Those eight files are out of scope for the fork campaign. Process isolation
applies the mutation on the file's first load and avoids the recursion, but it
was tried here and does not boot Redmine's `Issue`: the first load runs before
the app's `acts_as_attachable` is defined, so the class body raises. The
subset that process isolation covered is reported in `docs/PERF-APP.md`; the
rest needs an engine or app-level fix rather than a harness flag.
