# frozen_string_literal: true

# Audit device B, coverage half: the sampler's per-test line deltas vs Ruby's
# Coverage.result for each test run alone in a fresh process.
#
# A mismatch is classified as `load_time` when the line is hit while the test
# files load and no test's own run adds it; those lines have no per-test owner by
# design (README Limits, docs/DESIGN.md). Any other mismatch exits 1.
#
# The project is the first argument; every lib/**/*.rb file is a target. The
# child runs require every test/**/*_test.rb file, so a multi-file suite works.

require "sabaku"
require "json"
require "open3"
require "fileutils"
require "tmpdir"

ROOT = "/app"
PROJECT = ARGV[0] || File.join(ROOT, "fixture/minitest_calc")
WORK = Dir.mktmpdir("sabaku-cov-")
copy = File.join(WORK, "project")
FileUtils.cp_r(PROJECT, copy)
FileUtils.rm_f(Dir[File.join(copy, ".sabaku-cache.json"), File.join(copy, ".mutation-cache.json")])

begin
  Dir.chdir(copy) do
    targets = Dir["lib/**/*.rb"].sort
    raise "no lib/**/*.rb under #{PROJECT}" if targets.empty?

    config = Sabaku::Config.default(paths: ["lib"], coverage: true, weak: false)
    adapter = Sabaku::Adapters::MinitestAdapter.new
    sources = targets.map { |target| Sabaku::Source.new(target, File.read(target)) }
    sampler = Sabaku::Adapters::CoverageSampler.new(config, adapter, sources)
    map = sampler.call
    ids = adapter.test_ids
    puts JSON.generate(step: "sampler", tests: ids.size, targets: targets.size)

    load_script = <<~RUBY
      require "coverage"
      require "json"
      Coverage.start(lines: true)
      Dir["test/**/*_test.rb"].sort.each { |f| require File.expand_path(f) }
      wanted = JSON.parse(ENV.fetch("TARGETS"))
      result = Coverage.result
      lines = wanted.to_h do |target|
        data = result.fetch(File.expand_path(target), {})
        values = data.is_a?(Hash) ? (data[:lines] || data["lines"] || []) : data
        [target, values.each_index.select { |i| values[i].to_i.positive? }.map { |i| i + 1 }]
      end
      $stdout.write(JSON.generate(lines))
      $stdout.flush
      exit!(0)
    RUBY
    load_out, load_err, load_status = Open3.capture3(
      { "TARGETS" => JSON.generate(targets), "RUBYOPT" => "" },
      "ruby", "-Ilib", "-Itest", "-e", load_script, chdir: copy
    )
    abort "load-time coverage failed: #{load_err}" unless load_status&.success?
    load_lines = JSON.parse(load_out)

    test_script = <<~RUBY
      require "coverage"
      Coverage.start(lines: true)
      Dir["test/**/*_test.rb"].sort.each { |f| require File.expand_path(f) }
      Minitest.after_run { File.binwrite(ENV.fetch("OUT"), Marshal.dump(Coverage.result)) }
      ARGV.replace(["--name", ENV.fetch("TID")])
    RUBY

    per_test = {}
    ids.each do |id|
      out = File.join(WORK, "cov-#{id.gsub(/[^a-z0-9]/i, "_")}.bin")
      _, err, status = Open3.capture3(
        { "TID" => id, "OUT" => out, "RUBYOPT" => "", "SABAKU_NO_CACHE" => "1" },
        "ruby", "-Ilib", "-Itest", "-e", test_script, chdir: copy
      )
      abort "coverage child failed for #{id}: #{err}" unless status&.success? && File.exist?(out)

      result = Marshal.load(File.binread(out))
      per_test[id] = targets.to_h do |target|
        data = result.fetch(File.expand_path(target), {})
        values = data.is_a?(Hash) ? (data[:lines] || data["lines"] || []) : data
        lines = values.each_index.select { |i| values[i].to_i.positive? }.map { |i| i + 1 }
        [target, lines]
      end
    end

    mismatches = []
    targets.each do |target|
      total_lines = File.readlines(target).length
      (1..total_lines).each do |line|
        sampler_ids = map.tests_for(target, line).sort
        oracle_ids = per_test.select { |_id, lines| lines[target].include?(line) }.keys.sort
        next if sampler_ids == oracle_ids

        mismatches << { target: target, line: line, sampler: sampler_ids, coverage: oracle_ids,
                        kind: load_lines[target].include?(line) ? "load_time" : "UNCLASSIFIED" }
      end
    end

    unclassified = mismatches.count { |row| row[:kind] == "UNCLASSIFIED" }
    report = {
      project: PROJECT.delete_prefix("#{ROOT}/"), targets: targets, tests: ids.size,
      mismatches: mismatches, unclassified: unclassified,
      load_time: mismatches.count { |row| row[:kind] == "load_time" },
      per_test: per_test.transform_values { |lines| lines.transform_values(&:size) }
    }
    slug = PROJECT.delete_prefix("#{ROOT}/").gsub(/[^a-z0-9]+/i, "-")
    output = File.join(ROOT, "tmp/audit", "coverage-#{slug}.json")
    File.write(output, JSON.pretty_generate(report))
    puts JSON.generate(project: report[:project], tests: ids.size, targets: targets.size,
                       mismatches: mismatches.size, load_time: report[:load_time],
                       unclassified: unclassified, output: output)
    puts JSON.pretty_generate(mismatches.first(10)) unless unclassified.zero?
    exit(unclassified.zero? ? 0 : 1)
  end
ensure
  FileUtils.rm_rf(WORK)
end
