# frozen_string_literal: true

# Real-bug revert benchmark. Each row is a behavioral revert of a real upstream
# fix in the pinned micromachine snapshot under
# harness/audit/fixtures/revert/micromachine/. The benchmark removes only the
# regression test the revert makes false, confirms the remaining suite is green,
# then asks the gap detector to demonstrate a missing test on the reverted method.
#
# Recall is the fraction of reverted bugs with at least one demonstrated claim on
# the reverted method. Precision is the fraction of demonstrated claims that land
# on the reverted method; claims outside it may be real gaps too, so this number
# is a lower bound.

require "fileutils"
require "json"
require "open3"
require "prism"
require "rbconfig"
require "tmpdir"

ROOT = File.expand_path("../..", __dir__)
BIN = File.join(ROOT, "bin", "sabaku")
FIXTURE = File.join(ROOT, "harness", "audit", "fixtures", "revert", "micromachine")
GLOB = "test/{callbacks,introspection,transitions}.rb"

Bug = Struct.new(:id, :commit, :description, :patch, :remove_test, :note, keyword_init: true)

def method_range(text, name)
  ast = Prism.parse(text).value
  found = nil
  stack = [ast]
  until stack.empty?
    node = stack.pop
    if node.is_a?(Prism::DefNode) && node.name.to_s == name.to_s
      range = node.location.start_line..node.location.end_line
      found = range if found.nil? || range.first < found.first
    end
    stack.concat(node.compact_child_nodes)
  end
  found
end

def remove_test(text, name)
  pattern = /^test #{Regexp.escape(name.inspect)} do \|machine\|.*?^end\n/m
  text.sub!(pattern, "") || raise("regression test not found: #{name.inspect}")
end

BUGS = [
  Bug.new(
    id: "predicates-return-booleans",
    commit: "19e7d17",
    description: "trigger and trigger? return the state or nil instead of true/false",
    note: "contract-only: the remaining tests assert truthiness, so no behavioral mutant of the return survives on the reverted method",
    patch: lambda do |text|
      text.sub!(
        /  def trigger\(event, payload = nil\)\n    trigger\?\(event\) and change\(event, payload\)\n  end\n/,
        "  def trigger(event, payload = nil)\n    if trigger?(event)\n      change(event, payload)\n    end\n  end\n"
      ) || raise("trigger body not found")
      text.sub!(
        /  def trigger\?\(event\)\n    raise InvalidEvent unless transitions_for\.has_key\?\(event\)\n    transitions_for\[event\]\.has_key\?\(state\)\n  end\n/,
        "  def trigger?(event)\n    transitions_for[event][state]\n  rescue NoMethodError\n    raise InvalidEvent\n  end\n"
      ) || raise("trigger? body not found")
      text
    end,
    remove_test: nil
  ),
  Bug.new(
    id: "trigger-bang-raises",
    commit: "b792152",
    description: "trigger! returns false instead of raising InvalidState",
    note: "uncovered method: the removed regression test was its only caller; the generated witness reaches it",
    patch: lambda do |text|
      text.sub!(
        /  def trigger!\(event, payload = nil\)\n    trigger\(event, payload\) or\n      raise InvalidState\.new\("Event .*?\)\n  end\n/m,
        "  def trigger!(event, payload = nil)\n    trigger(event, payload)\n  end\n"
      ) || raise("trigger! body not found")
      text
    end,
    remove_test: "raises an error if event is triggered from/to a non complatible state"
  ),
  Bug.new(
    id: "invalid-event-error",
    commit: "589cc41",
    description: "an unknown event raises NoMethodError instead of InvalidEvent",
    note: "contract-only: the remaining tests use known events; the search demonstrates a caller-line gap, not this method",
    patch: lambda do |text|
      text.sub!(/  InvalidEvent = Class\.new\(NoMethodError\)\n/, "") || raise("InvalidEvent missing")
      text.sub!(
        /  def trigger\?\(event\)\n    raise InvalidEvent unless transitions_for\.has_key\?\(event\)\n    transitions_for\[event\]\.has_key\?\(state\)\n  end\n/,
        "  def trigger?(event)\n    transitions_for[event][state]\n  end\n"
      ) || raise("trigger? body not found")
      text
    end,
    remove_test: "raises an error if an invalid event is triggered"
  )
].freeze

def run_cli(dir, *args, env: {})
  out, err, status = Open3.capture3(env, RbConfig.ruby, BIN, *args, chdir: dir)
  [out, err, status.exitstatus]
end

def copy_fixture
  dir = Dir.mktmpdir("sabaku-revert")
  FileUtils.cp_r(File.join(FIXTURE, "."), dir)
  dir
end

def apply(bug, dir)
  path = File.join(dir, "lib", "micromachine.rb")
  text = bug.patch.call(File.read(path))
  File.write(path, text)
  if bug.remove_test
    test_path = File.join(dir, "test", "transitions.rb")
    File.write(test_path, remove_test(File.read(test_path), bug.remove_test))
  end
  text
end

def expected_ranges(bug, text)
  case bug.id
  when "predicates-return-booleans"
    [method_range(text, "trigger"), method_range(text, "trigger?")].compact
  when "trigger-bang-raises"
    [method_range(text, "trigger!")].compact
  else
    [method_range(text, "trigger?")].compact
  end
end

def run_bug(bug)
  dir = copy_fixture
  text = apply(bug, dir)
  ranges = expected_ranges(bug, text)
  env = { "SABAKU_NO_CACHE" => "1", "SABAKU_TEST_GLOB" => GLOB }

  _out, err, code = run_cli(dir, "run", "lib/micromachine.rb", "--no-coverage", "--no-weak",
                            "--report=quiet", env: env)
  unless code.zero?
    return { bug: bug, ok: false, error: "suite red after revert: #{err.lines.last.to_s.strip}" }
  end

  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  out, err, code = run_cli(dir, "gap", "lib/micromachine.rb", "--per-line=all", "--witness=search",
                           "--verify-excess=none", "--max-witnesses=20", "--report=json",
                           env: env)
  wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  unless code.zero?
    return { bug: bug, ok: false, error: "gap failed: #{err.lines.last.to_s.strip}" }
  end

  payload = JSON.parse(out.lines.reverse.find { |line| line.start_with?("{") })
  demonstrated = Array(payload["missing"]).select { |row| row["status"] == "demonstrated" }
  hits = demonstrated.select do |row|
    ranges.any? { |range| range.cover?(row.dig("mutant", "line")) }
  end
  {
    bug: bug, ok: true, hit: !hits.empty?, ranges: ranges,
    demonstrated: demonstrated.size, hits: hits.size,
    target: hits.map { |row| row.dig("mutant", "line") }.uniq,
    witness: hits.first && hits.first["witness"], wall: wall,
    score: payload["score"]
  }
ensure
  FileUtils.remove_entry(dir) if defined?(dir) && dir && File.directory?(dir)
end

results = BUGS.map { |bug| run_bug(bug) }
failed = results.reject { |row| row[:ok] }

puts "revert benchmark: #{results.size} real upstream fixes"
puts format("  %-28s %-10s %-7s %-6s %-12s %s",
            "bug", "commit", "lines", "hit", "demonstrated", "witness")
results.each do |row|
  bug = row[:bug]
  if row[:ok]
    witness = row[:witness]
    shown = witness ? "#{witness["test"] || witness["input"]}: #{witness["original"]} -> #{witness["mutated"]}" : "-"
    shown = "#{shown[0, 90]}..." if shown.length > 90
    puts format("  %-28s %-10s %-7s %-6s %-12d %s",
                bug.id, bug.commit, row[:ranges].map { |range| "#{range.first}-#{range.last}" }.join(","),
                row[:hit] ? "HIT" : "MISS", row[:demonstrated], shown)
    puts "    #{bug.note}" unless row[:hit]
  else
    puts format("  %-28s %-10s ERROR %s", bug.id, bug.commit, row[:error])
  end
end

if failed.empty?
  hits = results.count { |row| row[:hit] }
  demonstrated = results.sum { |row| row[:demonstrated] }
  precise = results.sum { |row| row[:hits] }
  recall = hits.fdiv(results.size)
  precision = demonstrated.zero? ? nil : precise.fdiv(demonstrated)
  puts
  puts format("  recall    %d/%d (%.1f%%)", hits, results.size, recall * 100)
  if precision.nil?
    puts "  precision n/a (no demonstrated claims)"
  else
    puts format("  precision %d/%d (%.1f%%), lower bound", precise, demonstrated, precision * 100)
  end
  puts format("  wall      %.1fs", results.sum { |row| row[:wall] })
  exit 0
else
  puts
  puts "revert benchmark: #{failed.size} benchmark setup failure(s)"
  exit 1
end
