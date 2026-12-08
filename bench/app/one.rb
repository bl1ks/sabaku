# frozen_string_literal: true

# One measured campaign against a Rails app, printed as one JSON line.
#
# Run inside the app's bundle, from the app root, with this repository's lib on
# the load path:
#
#   ruby -I/sabaku/lib /sabaku/bench/app/one.rb \
#     --setup=/sabaku/bench/app/redmine.rb --paths=app/models --limit=10 --jobs=1
#
# The probe wraps the library's own seams, like bench/one.rb does for the
# synthetic minitest project, so the measured code is the code users run.
#
# Timings measured in a fork child (mutant test runs) are not visible to the
# parent. The per-mutant duration in the JSON report is the child-side number;
# `test_s` below is the parent-side coverage pass, which is where the timeout
# calibration comes from.
require "json"
require "optparse"
require "stringio"
require "tmpdir"

repo = File.expand_path("../..", __dir__)
$LOAD_PATH.unshift(File.join(repo, "lib")) unless $LOAD_PATH.include?(File.join(repo, "lib"))
require "sabaku"

module AppBench
  # Wall-clock accumulators keyed by phase. A fork child gets its own copy;
  # only the parent's values are printed.
  module Probe
    T = Hash.new(0.0)
    N = Hash.new(0)
    TEST_TIMES = []
    SELECTIONS = []
    @test_ids = nil

    class << self
      attr_accessor :test_ids
    end

    def self.clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def self.wrap(owner, method, key, singleton: false)
      target = singleton ? owner.singleton_class : owner
      target.prepend(Module.new do
        define_method(method) do |*args, **kwargs, &block|
          started = AppBench::Probe.clock
          begin
            super(*args, **kwargs, &block)
          ensure
            AppBench::Probe::T[key] += AppBench::Probe.clock - started
            AppBench::Probe::N[key] += 1
          end
        end
      end)
    end

    def self.stats(values)
      return nil if values.empty?

      sorted = values.sort
      pick = lambda do |fraction|
        sorted[[(sorted.size * fraction).ceil - 1, 0].max]
      end
      {
        n: sorted.size,
        sum: sorted.sum.round(3),
        median: pick.call(0.5).round(4),
        p95: pick.call(0.95).round(4),
        p99: pick.call(0.99).round(4),
        max: sorted.last.round(4)
      }
    end
  end
end

options = {
  paths: "app",
  jobs: 1,
  limit: nil,
  timeout: 30.0,
  setup: "sabaku.rb",
  label: "unlabeled",
  output: nil,
  diff: nil,
  exclude: []
}

parser = OptionParser.new do |o|
  o.banner = "usage: one.rb [options]  (run from the app root)"
  o.on("--paths=PATHS", "comma separated target paths (default app)") { |v| options[:paths] = v }
  o.on("--jobs=N", Integer, "mutants in flight at once") { |v| options[:jobs] = v }
  o.on("--limit=N", Integer, "cap the number of mutants") { |v| options[:limit] = v }
  o.on("--timeout=SEC", Float, "per-mutant deadline") { |v| options[:timeout] = v }
  o.on("--setup=PATH", "sabaku setup file") { |v| options[:setup] = v }
  o.on("--label=LABEL", "label for the output line") { |v| options[:label] = v }
  o.on("--output=PATH", "write the raw JSON report here") { |v| options[:output] = v }
  o.on("--diff=PATH", "JSON {path => [[first,last]]} to restrict mutation") { |v| options[:diff] = v }
  o.on("--exclude=GLOB", "skip files (repeatable)") { |v| options[:exclude] << v }
end
parser.parse!

abort parser.to_s unless ARGV.empty?

ENV["SABAKU_NO_CACHE"] = "1"
ENV["RUBYOPT"] = ""
# Match `bin/rails test` for Redmine: every test directory except test/system.
# Rails' runner skips system tests, and they need a browser this image does not have.
ENV["SABAKU_TEST_GLOB"] ||= "test/{autoload,controllers,extra,functional,generators," \
                           "helpers,integration,mailers,models,unit}/**/*_test.rb"

Probe = AppBench::Probe
Probe.wrap(Sabaku::CLI, :collect_coverage, :coverage_outer)
Probe.wrap(Sabaku::Adapters::CoverageSampler, :call, :coverage)
Probe.wrap(Sabaku::Adapters::CoverageSampler, :snapshot, :snapshot)
Probe.wrap(Sabaku::Adapters::CoverageSampler, :diff_hits, :diff)
Probe.wrap(Sabaku::Adapters::MinitestAdapter, :preload!, :test_load)
Probe.wrap(Sabaku::Runner, :call, :runner)
Probe.wrap(Sabaku::Runner, :boot_parent, :boot_parent)
Probe.wrap(Sabaku::Boot, :require_paths, :boot_require, singleton: true)

# Boot.fire carries the event name. Split after_boot (eager load) from
# before_fork (disconnect) instead of lumping both into one bucket.
Sabaku::Boot.singleton_class.prepend(Module.new do
  def fire(config, event, *args)
    started = AppBench::Probe.clock
    begin
      super
    ensure
      key = :"boot_#{event}"
      AppBench::Probe::T[key] += AppBench::Probe.clock - started
      AppBench::Probe::N[key] += 1
    end
  end
end)

# Capture how many tests each mutant selected. This is the variable that makes
# a web app's per-mutant cost different from a library's: a selected test is a
# Rails test with fixtures, not a 10ms unit test.
Sabaku::Runner.prepend(Module.new do
  def call(mutants)
    result = super
    AppBench::Probe::SELECTIONS << selections.transform_values(&:size)
    result
  end
end)

# SABAKU_APP_SKIP_FILES is a comma separated list of path fragments. Test files
# whose path contains one are not loaded. Redmine's webhook tests drive live
# network validation and take 10-80s each; a benchmark can quarantine them and
# report the suite with and without that tail.
Sabaku::Adapters::MinitestAdapter.prepend(Module.new do
  def test_files
    files = super
    skip = ENV.fetch("SABAKU_APP_SKIP_FILES", "").split(",").reject(&:empty?)
    return files if skip.empty?

    files.reject { |file| skip.any? { |needle| file.include?(needle) } }
  end
end)

# The coverage pass calls run([test_id]) once per test. Record those parent-side
# durations for timeout calibration; child-side calls land in a fork and are
# not visible here.
Sabaku::Adapters::MinitestAdapter.prepend(Module.new do
  def preload!
    result = super
    AppBench::Probe.test_ids = test_ids.size
    result
  end

  def run(ids)
    single = Array(ids).size == 1
    trace = ENV["SABAKU_APP_TRACE"]
    if single && trace
      File.open(trace, "a") { |file| file.puts(ids.first) }
    end
    started = AppBench::Probe.clock
    begin
      super
    ensure
      AppBench::Probe::TEST_TIMES << (AppBench::Probe.clock - started) if single
    end
  end
end)

raw_report = options[:output] || File.join(Dir.tmpdir, "sabaku-app-#{Process.pid}.json")
argv = ["run", *options[:paths].split(","), "--jobs=#{options[:jobs]}",
        "--timeout=#{options[:timeout]}", "--setup=#{options[:setup]}",
        "--report=json", "--output=#{raw_report}", "--no-weak"]
argv << "--diff=#{options[:diff]}" if options[:diff]
options[:exclude].each { |glob| argv << "--exclude=#{glob}" }
argv << "--limit=#{options[:limit]}" if options[:limit]

started = Probe.clock
status = begin
  Sabaku::CLI.start(argv, out: StringIO.new, err: $stderr)
rescue SystemExit => e
  e.status
end
wall = Probe.clock - started

report = File.exist?(raw_report) ? JSON.parse(File.read(raw_report)) : {}
results = report["results"] || []
statuses = results.map { |row| row["status"] }.tally.sort.to_h
durations = results.map { |row| row["duration"] }.compact.map(&:to_f)

line = {
  label: options[:label],
  jobs: options[:jobs],
  paths: options[:paths],
  limit: options[:limit],
  timeout: options[:timeout],
  wall: wall.round(3),
  exit: status,
  mutants: results.size,
  test_ids: Probe.test_ids,
  skip_files: ENV.fetch("SABAKU_APP_SKIP_FILES", ""),
  score: report["score"],
  statuses: statuses,
  result_s: Probe.stats(durations),
  selected_tests: Probe.stats(Probe::SELECTIONS.flat_map(&:values)),
  selected_total: Probe::SELECTIONS.flat_map(&:values).sum,
  test_s: Probe.stats(Probe::TEST_TIMES),
  timings: Probe::T.transform_values { |value| value.round(3) },
  counts: Probe::N.sort.to_h,
  report: raw_report
}
$stdout.puts(JSON.generate(line))
$stdout.flush
$stderr.flush
exit!(status.to_i)
