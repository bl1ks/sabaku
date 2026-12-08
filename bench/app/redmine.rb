# frozen_string_literal: true

# The boot recipe for Redmine, the large web app the app benchmark measures.
# docs/rails.md explains each hook and the database choices behind them.
#
# The campaign runs with a per-child copy of the parent's test database. Redmine
# keeps a handful of tests non-transactional (transaction and nested-set tests),
# so two children must never write the same SQLite file. The copy is taken at
# fork time, not from a pre-campaign snapshot: Rails commits fixtures into the
# parent database during the coverage pass and only the memoized load is per
# process, so a clean template would leave every fixture-dependent test without
# its rows.
require "fileutils"

env "RAILS_ENV" => "test"
require_path "./config/environment"

after_boot do
  # Every constant has to exist before the fork, or Zeitwerk loads the original
  # file inside the child on first reference and the mutation is overwritten.
  Rails.application.eager_load!
end

before_fork do
  # The coverage pass ran the whole suite in this process, so the pool is
  # populated. A child must not inherit the parent's SQLite handle.
  ActiveRecord::Base.connection_handler.clear_all_connections!
  # Rails runs SQLite in WAL mode; the child copies the main file, so the
  # parent's committed fixture rows have to be in that file, not in test.sqlite3-wal.
  database = Rails.root.join("db/test.sqlite3")
  system("sqlite3", database.to_s, "PRAGMA wal_checkpoint(TRUNCATE);", out: File::NULL, err: File::NULL)
end

child_start do |_index|
  source = Rails.root.join("db/test.sqlite3")
  target = Rails.root.join("db/test-#{Process.pid}.sqlite3")
  [target, "#{target}-wal", "#{target}-shm"].each { |file| FileUtils.rm_f(file) }
  FileUtils.cp(source, target)
  ActiveRecord::Base.establish_connection(
    ActiveRecord::Base.connection_db_config.configuration_hash.merge(database: target.to_s)
  )
end

after_campaign do
  Dir[Rails.root.join("db/test-*.sqlite3")].each { |file| FileUtils.rm_f(file) }
end
