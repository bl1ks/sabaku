# frozen_string_literal: true

# Audit device B, coverage half: the sampler's per-test line deltas vs Ruby's
# Coverage.result for each test run alone in a fresh process.
#
# A mismatch is classified as `load_time` when the line is hit while the test
# files load and no test's own run adds it; those lines have no per-test owner by
# design (README Limits, docs/DESIGN.md). Any other mismatch exits 1.

require "sabaku"
require "json"
require "open3"
require "fileutils"
require "tmpdir"

ROOT = "/app"
PROJECT = ARGV[0] || File.join(ROOT, "fixture/minitest_calc")
TARGET = "lib/pricing.rb"
WORK = Dir.mktmpdir("sabaku-cov-")
copy = File.join(WORK, "project")
FileUtils.cp_r(PROJECT, copy)
FileUtils.rm_f(Dir[File.join(copy, ".sabaku-cache.json"), File.join(copy, ".mutation-cache.json")])

begin
Dir.chdir(copy) do
  config = Sabaku::Config.default(paths: ["lib"], coverage: true, weak: false)
  adapter = Sabaku::Adapters::MinitestAdapter.new
  source = Sabaku::Source.new(TARGET, File.read(TARGET))
  sampler = Sabaku::Adapters::CoverageSampler.new(config, adapter, [source])
  map = sampler.call
  ids = adapter.test_ids
  puts JSON.generate(step: "sampler", tests: ids.size)

  script = <<~RUBY
    require "coverage"
    Coverage.start(lines: true)
    require "./test/pricing_test"
    Minitest.after_run { File.binwrite(ENV.fetch("OUT"), Marshal.dump(Coverage.result)) }
    ARGV.replace(["--name", ENV.fetch("TID")])
  RUBY

  load_script = <<~RUBY
    require "coverage"
    Coverage.start(lines: true)
    require "./test/pricing_test"
    data = Coverage.result.fetch(File.expand_path(ENV.fetch("TARGET")), {})
    lines = data.is_a?(Hash) ? data[:lines] : data
    $stdout.write(lines.each_index.select { |i| lines[i].to_i.positive? }.map { |i| i + 1 }.inspect)
    $stdout.flush
    exit!(0)
  RUBY
  load_out, load_err, load_status = Open3.capture3(
    { "TARGET" => TARGET, "RUBYOPT" => "" }, "ruby", "-Ilib", "-Itest", "-e", load_script,
    chdir: copy
  )
  abort "load-time coverage failed: #{load_err}" unless load_status&.success?
  load_lines = JSON.parse(load_out)

  per_test = {}
  ids.each do |id|
    out = File.join(WORK, "cov-#{id.gsub(/[^a-z0-9]/i, "_")}.bin")
    _, err, status = Open3.capture3(
      { "TID" => id, "OUT" => out, "RUBYOPT" => "", "SABAKU_NO_CACHE" => "1" },
      "ruby", "-Ilib", "-Itest", "-e", script, chdir: copy
    )
    abort "coverage child failed for #{id}: #{err}" unless status&.success? && File.exist?(out)

    result = Marshal.load(File.binread(out))
    data = result.fetch(File.expand_path(TARGET), {})
    lines = data.is_a?(Hash) ? (data[:lines] || data["lines"] || []) : data
    per_test[id] = lines.each_with_index.filter_map { |hits, index| index + 1 if hits.to_i.positive? }
  end

  total_lines = File.readlines(TARGET).length
  mismatches = (1..total_lines).filter_map do |line|
    sampler_ids = map.tests_for(TARGET, line).sort
    oracle_ids = per_test.select { |_id, lines| lines.include?(line) }.keys.sort
    next if sampler_ids == oracle_ids

    { line: line, sampler: sampler_ids, coverage: oracle_ids,
      kind: load_lines.include?(line) ? "load_time" : "UNCLASSIFIED" }
  end

  report = {
    project: PROJECT, target: TARGET, tests: ids.size,
    lines: total_lines, load_lines: load_lines, mismatches: mismatches,
    unclassified: mismatches.count { |row| row[:kind] == "UNCLASSIFIED" },
    per_test: per_test.transform_values(&:size)
  }
  File.write(File.join(ROOT, "tmp/audit/coverage-oracle.json"), JSON.pretty_generate(report))
  puts JSON.generate(tests: ids.size, lines: total_lines, mismatches: mismatches.size,
                     load_time: mismatches.count { |row| row[:kind] == "load_time" },
                     unclassified: report[:unclassified])
  puts JSON.pretty_generate(mismatches.first(10)) unless report[:unclassified].zero?
  exit(report[:unclassified].zero? ? 0 : 1)
end
ensure
  FileUtils.rm_rf(WORK)
end
