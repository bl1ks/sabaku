# frozen_string_literal: true

# One measured campaign in a fresh process, printed as one JSON line.
#
#   ruby bench/one.rb <project-dir> <jobs> [label]
require "json"
require "stringio"
require "tmpdir"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "sabaku"

module Bench
  module Probe
    T = Hash.new(0.0)
    N = Hash.new(0)

    def self.clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def self.wrap(owner, method, key)
      owner.prepend(Module.new do
        define_method(method) do |*args, **kwargs, &block|
          started = Bench::Probe.clock
          begin
            super(*args, **kwargs, &block)
          ensure
            Bench::Probe::T[key] += Bench::Probe.clock - started
            Bench::Probe::N[key] += 1
          end
        end
      end)
    end
  end
end

project, jobs, label = ARGV
abort "usage: ruby bench/one.rb <project> <jobs> [label]" if project.nil? || jobs.nil?

Dir.chdir(File.expand_path(project))
ENV["SABAKU_NO_CACHE"] = "1"
ENV["RUBYOPT"] = ""

Probe = Bench::Probe
Probe.wrap(Sabaku::CLI, :collect_coverage, :coverage)
Probe.wrap(Sabaku::Adapters::CoverageSampler, :call, :sampler)
Probe.wrap(Sabaku::Adapters::CoverageSampler, :snapshot, :snapshot)
Probe.wrap(Sabaku::Adapters::CoverageSampler, :diff_hits, :diff)
Probe.wrap(Sabaku::Adapters::CoverageSampler, :collect_weak, :weak)
Probe.wrap(Sabaku::Adapters::MinitestAdapter, :run, :test_run)
Probe.wrap(Sabaku::Runner, :call, :runner)
Probe.wrap(Sabaku::Runner, :run_pool, :pool)
Probe.wrap(Sabaku::Runner, :prepare_entry, :prepare)
Probe.wrap(Sabaku::Runner, :boot_parent, :boot)
Probe.wrap(Sabaku::Runner, :verify_baseline!, :verify_baseline)
Probe.wrap(Sabaku::Runner, :verify_kills, :verify_kills)
Probe.wrap(Sabaku::Runner, :attribute_unmeasured, :attribute)
Probe.wrap(Sabaku::Runner, :start_fork_job, :fork_start)

report_path = File.join(Dir.tmpdir, "sabaku-bench-#{Process.pid}.json")
argv = ["run", "lib", "--jobs=#{jobs}", "--report=json", "--output=#{report_path}"]
started = Probe.clock
# The CLI prints the JSON report to its `out`; the file is what we read, so keep
# stdout quiet and let stderr through for a real failure.
status = begin
  Sabaku::CLI.start(argv, out: StringIO.new, err: $stderr)
rescue SystemExit => e
  e.status
end
wall = Probe.clock - started

report = File.exist?(report_path) ? JSON.parse(File.read(report_path)) : {}
File.unlink(report_path) if File.exist?(report_path)
results = report["results"] || []
statuses = results.map { |row| row["status"] }.tally.sort.to_h

puts JSON.generate(
  label: label,
  jobs: jobs.to_i,
  wall: wall.round(3),
  exit: status,
  mutants: results.size,
  score: report["score"],
  statuses: statuses,
  timings: Probe::T.transform_values { |value| value.round(3) },
  counts: Probe::N.sort.to_h
)
