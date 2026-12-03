# Rails

sabaku drives a minitest suite; it has no Rails adapter and no Rails dependency. What a
Rails app needs is a boot sequence and a database that survives a fork, and both are the project's
job. The `--setup` file is where a project states them.

`fixture/rails_app` is a working example. `test/e2e/rails_test.rb` runs a campaign against it on
SQLite, and `test/e2e/mysql_test.rb` runs the same app on MySQL. Build the image they use with
`docker build -f docker/rails.Dockerfile -t sabaku:rails .`, then run `bin/check-rails` to
execute every Rails campaign against a throwaway `mysql:8.4` container.

`fixture/packs_app` is the Sorbet and Packwerk example. It has no database, because the two
things it adds are not database work: its models use `sig`, `T.let`, `T.must` and `T::Struct`, and
its tests live under `packs/pricing/test`. `test/e2e/packs_test.rb` runs `bin/packwerk validate`
and then a campaign against the package; `bin/check-rails` runs it too.

## The setup file

```ruby
# sabaku.rb
env "RAILS_ENV" => "test"
require_path "./config/environment"

after_boot do
  Rails.application.eager_load!
end

before_fork do
  ActiveRecord::Base.connection_handler.clear_all_connections!
end

child_start do |index|
  # optional, see the database recipes below
end
```

Run it with:

```sh
bundle exec sabaku run app --setup=sabaku.rb --jobs=4 --timeout=5
```

The CLI applies the hooks at fixed points:

| Hook | Process | When |
| --- | --- | --- |
| `env` | parent | before anything loads, so `RAILS_ENV=test` is set for the boot |
| `require_path` | parent | after `Coverage.start`, before the test files load, so `app/` is instrumented from its first parse |
| `after_boot` | parent | after the test framework and the application have loaded |
| `before_fork` | parent | once, after the coverage pass, before the first child exists |
| `child_start` | each child | before the mutated file is evaluated |
| `before_test_run` | each child | after the mutation is applied, before the tests run |
| `after_campaign` | parent | after the last child, before the process exits |

In process isolation `child_start` fires before the application boots, so `ActiveRecord` is not
defined yet; application-level database work belongs in `before_test_run`, which fires after boot
in both modes.

A hook that raises stops the campaign with exit 2, except `after_campaign`: it runs after the
verdict, so its failure is printed to stderr and the campaign keeps its exit status. A red suite
stops it too, unless you pass `--no-baseline`: a test that fails with no mutation applied would
kill every mutant it covers and produce a fake score. The coverage pass already runs every test
once and reports what failed; with `--no-coverage` a forked or spawned child runs the whole suite
with no mutation applied before the campaign starts.

Two neutral children use the same hooks as a mutant: the baseline above, and the kill check that
re-runs one failing test with the file loaded a second time and no mutation. Their `child_start`
index is the mutant's index, or `-1` for the baseline, so a hook that clones a database per index
gives the baseline its own copy.

If `before_fork`, `child_start`, or `before_test_run` is configured, Sabaku skips the optional
weak probe. The probe runs before the mutation pool and cannot use the pool's database setup.

## Why eager load

A mutation is applied by re-evaluating one file in the child. If the constant it defines has not
been loaded yet, the first reference inside the child triggers Zeitwerk, which loads the original
file and replaces the mutated one. `Rails.application.eager_load!` in `after_boot` prevents that.

`config.enable_reloading = false` is the test environment default in Rails 8 and is assumed here.
A reloading app can drop the mutated constant on the next request.

## Why disconnect before forking

The coverage pass runs the whole suite in the parent, so the connection pool is populated. Forking
copies the file descriptors, and two children would then share one SQLite handle or one PostgreSQL
socket. `clear_all_connections!` in `before_fork` makes each child open its own connection on first
use, which is what the `child_start` recipes below rely on.

## Database recipes

The coverage pass runs in the parent, before any child. Whatever you do in `child_start` therefore
sees the database after the whole suite has already run once.

### Transactional fixtures (default)

Rails' transactional tests wrap each test in a transaction and roll it back. Nothing to do: the
shared test database is safe because no test leaves a row behind. This is what
`fixture/rails_app` uses, and it works with `--jobs=N` for any N.

### SQLite, non-transactional

Each child gets its own copy of the test database file:

```ruby
child_start do |index|
  source = Rails.root.join("storage/test.sqlite3")
  target = Rails.root.join("storage/test-#{Process.pid}.sqlite3")
  FileUtils.cp(source, target)
  ActiveRecord::Base.establish_connection(
    ActiveRecord::Base.connection_db_config.configuration_hash.merge(database: target.to_s)
  )
end
```

`Process.pid` rather than `index`: one child per mutant, so the index repeats across campaigns and
a stale file would hide the copy.

### PostgreSQL, non-transactional

The parent must not hold a connection to the template database. `before_fork` already disconnects;
connect the parent to the `postgres` database, then create one copy per child:

```ruby
child_start do |_index|
  name = "sabaku_#{Process.pid}"
  ActiveRecord::Base.establish_connection(ActiveRecord::Base.connection_db_config.configuration_hash
    .merge(database: "postgres"))
  ActiveRecord::Base.connection.execute("CREATE DATABASE #{name} TEMPLATE #{template_name}")
  ActiveRecord::Base.establish_connection(
    ActiveRecord::Base.connection_db_config.configuration_hash.merge(database: name)
  )
end
```

Drop the copies from the parent's `after_campaign`, as the MySQL recipe below does. A
`before_test_run`-time `at_exit` never runs, because children end with `Kernel#exit!`.

### MySQL, non-transactional

MySQL has no `CREATE DATABASE ... TEMPLATE`, so each child creates an empty database, matches the
source database's character set and collation, and loads `db/schema.rb` into it.
`fixture/rails_app/sabaku_mysql.rb` is the same file, and `test/e2e/mysql_test.rb` runs it.

```ruby
# sabaku_mysql.rb
env "RAILS_ENV" => "test"
require_path "./config/environment"

after_boot do
  Rails.application.eager_load!
end

before_fork do
  ActiveRecord::Base.connection_handler.clear_all_connections!
end

prefix = ENV.fetch("SABAKU_DB_PREFIX") { "sabaku_#{Process.pid}" }

settings = lambda do
  ActiveRecord::Base.connection_db_config.configuration_hash.dup
end

maintenance = lambda do
  ActiveRecord::Base.establish_connection(settings.call.except(:database))
  ActiveRecord::Base.connection
end

after_campaign do
  connection = maintenance.call
  names = connection.select_values("SELECT SCHEMA_NAME FROM information_schema.SCHEMATA")
  names.select { |name| name.start_with?("#{prefix}_") }
       .each { |name| connection.drop_database(name) }
end

before_test_run do
  source = settings.call
  name = "#{prefix}_#{Process.pid}"

  connection = maintenance.call
  connection.drop_database(name)
  charset, collation = connection.select_rows(
    "SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME " \
    "FROM information_schema.SCHEMATA " \
    "WHERE SCHEMA_NAME = #{connection.quote(source.fetch(:database))}"
  ).first
  connection.create_database(name, source.merge(encoding: charset, collation: collation))

  ActiveRecord::Base.establish_connection(source.merge(database: name))
  load Rails.root.join("db/schema.rb")
end
```

`SABAKU_DB_PREFIX` is read once in the parent, so every child shares it, and the child database
adds the child's pid. A child drops its own name before use, because a reused pid must not inherit
a stale copy. The cleanup selects the names and filters with `start_with?` in Ruby rather than a
`LIKE` pattern, where `_` is a wildcard and would match the main test database too.

Transactional fixtures hide the clone: they roll back every test, so a shared database would pass
as well. The fixture's `test_helper.rb` sets `use_transactional_tests = false` and truncates in a
`setup` block when `SABAKU_DB=mysql`, and its `config/database.yml` selects the mysql2 branch for
the test environment.

### Cleanup runs in the parent

Both isolation modes end a child with `Kernel#exit!`, and `bin/sabaku` ends the parent the same
way, so an `at_exit` registered by a `--setup` file never runs: not in a child, not after the
campaign. Teardown belongs in `after_campaign`, which the CLI fires once after the last child; a
hook that raises is reported on stderr without changing the campaign's exit status. A child killed
on a timeout cannot clean up after itself, and a campaign that dies before `after_campaign` leaves
its `<prefix>_*` databases behind. `after_campaign` drops by prefix, so a later run with the same
`SABAKU_DB_PREFIX` reclaims them, and a child that reuses a pid drops that name before copying.
With the default pid-based prefix the next run uses a new namespace, so an orphaned set needs a
manual `DROP DATABASE`.

## Sorbet

Nothing to hook. A signature is an ordinary Ruby call that sorbet-runtime evaluates when the class
is defined, so the file reloads in a child the same way any other file does. Three things matter
for a campaign.

A `sig { ... }` block following an explicit `extend T::Sig` in the same scope is type-level and
carries no mutants. The analyzer uses that lexical marker to distinguish Sorbet from executable
DSLs also named `sig`; it does not infer indirect mixins. Mutating a Sorbet signature would spend
the line on a mutant no assertion can kill for the right reason.

The call shape of `T.let`, `T.must`, `T.cast`, `T.nilable`, `T.type_alias` and the `T::Struct`
field declarations (`prop`, `const`) is not a mutation site either. Dropping the receiver of
`T.let(value, String)` makes the method return `T`; removing an argument of `prop` rewrites the
field list. The values beside the helpers still mutate: `T.let("single", String)` keeps its `str`
mutant, and `prop :currency, String, default: "JPY"` keeps the one on the default.

A file that defines a `T::Struct` cannot be re-evaluated, because sorbet-runtime raises when a
field is defined a second time, even with no mutation. The runner sees the original file fail the
same way and falls back to a fresh process per mutant, where the mutated file is the first load.
Rails' autoload gets the mutation in at that first load, so those mutants are measured; each one
pays for a boot. A project that loads the file with `require_relative` cannot be intercepted on
that surface, so those mutants are `skipped` (the existing `require_relative` limit).

Leave sorbet-runtime's checks on. A mutation that changes a method's return type then raises
`TypeError` inside the method, and the test that called it is the killer; with the checked level
set to `:never` the same mutant usually survives. Either policy measures the suite, but changing
it between runs changes the score for a reason that has nothing to do with the tests.

## Packwerk

A package is a directory with a `package.yml`, and its code is ordinary autoloaded Ruby:
`packs/pricing/app/models/pricing.rb` defines `Pricing` exactly as `app/models/pricing.rb` would,
and the tests sit at `packs/pricing/test`. A campaign needs from the project only what Rails
needs.

- The package's `app/*` directories have to be autoload roots. `packs-rails` adds them; a project
  without it adds `Dir[Rails.root.join("packs", "*", "app", "*")]` to both
  `config.autoload_paths` and `config.eager_load_paths` in `config/application.rb`, which is what
  `fixture/packs_app` does. The setup's `after_boot { Rails.application.eager_load! }` then covers
  the packages too.
- The adapter discovers `packs/**/test/**/*_test.rb` by default, next to `test/**/*_test.rb`. That
  matters because Rails' own runner starts from `test/**/*_test.rb` unless it is given paths: a
  project whose suites live in packages would otherwise load no tests, and every mutant would be
  reported uncovered.

Point the campaign at the application code and keep the test files out of the target:

```sh
bundle exec sabaku run packs --exclude='packs/**/test/**/*' --setup=sabaku.rb --jobs=4
```

Sabaku does not run packwerk. A dependency or privacy violation is a static fact about constant
references, not behaviour a test can observe, so `bin/packwerk check` cannot kill a mutant and a
mutation cannot create a violation a test should catch. Run `bin/packwerk validate` and
`bin/packwerk check` as their own CI gate.

## What can be targeted

Models, service objects, jobs, mailers, helpers, and controllers reached through integration tests
all work: they are Ruby files loaded by the app. Packages under `packs/` are the same: their
`app/` tree is a set of Zeitwerk roots, so a campaign over `packs` measures them like `app/`.

Leave out of scope for now: ERB templates, system tests (a browser process per mutant), ActionCable,
initializers, routes, and `config/`. Constants redefined at boot, `define_method` bodies, and
`Struct`/`Data` field lists are not mutable in place; the analyzer skips what the operators do not
recognize rather than guessing.

## Cost

Rails boot is a fixed cost per campaign: about 0.44s for a minimal app in this repository's
measurement, plus 0.17s for `eager_load!`. A campaign over a handful of mutants is dominated by
that boot, so use `--since` (or `--diff`) to keep the mutant count up when iterating.

## Known limits

- A file that calls `undef` at class level cannot be re-evaluated in a forked child: the second
  `undef` raises `NameError` before the mutation is applied. The mutant is reported as `error`.
  Run that campaign with `--isolation=process`, where the mutated file is loaded once into a fresh
  process and the original is never evaluated.
- A file that runs code at load time can be observed twice by fork isolation, because the mutated
  file is re-evaluated over the parent's copy. A test that counts what the file registered then
  fails without the mutation having caused it. For those files the runner re-runs the failing test
  with the file loaded a second time and no mutation; if it fails there too, the kill is reported
  as `error` with `unverified kill` rather than as a kill. Registration in a Rails initializer is
  the common trigger. `--isolation=process` does not have this failure mode.
- `Bundler` has to be set up before the campaign: run `bundle exec mutation ...`, or point
  `BUNDLE_PATH` at the same bundle the tests use.
