# frozen_string_literal: true

# Meta-mutation self-test: inject the faults named in ORACLE.md and check that
# the device that claims to cover the defect turns red. A clean run must stay
# green; an injected fault must produce the expected check. A miss is a harness
# gap, not a passing result.

require "json"
require "open3"
require "fileutils"

ROOT = "/app"
OUT = File.join(ROOT, "tmp/audit/self-test.json")
FAULTS = [
  { id: "F1", file: "f1_drop_mutant.rb", device: "corpus", args: [],
    expect: "\"check\":\"manifest\"" },
  { id: "F2", file: "f2_corrupt_id.rb", device: "corpus", args: [],
    expect: "\"check\":\"id\"" },
  { id: "F3", file: "f3_shift_line.rb", device: "corpus", args: [],
    expect: "\"check\":\"line_span\"" },
  { id: "F4", file: "f4_bad_splice.rb", device: "corpus", args: [],
    expect: "\"check\":\"reparse\"" },
  { id: "F5", file: "f5_ignore_diff.rb", device: "corpus", args: [],
    expect: "\"check\":\"diff\"" },
  { id: "F6", file: "f6_noop.rb", device: "corpus", args: [],
    expect: "\"check\":\"noop\"" },
  { id: "F7", file: "f7_drop_coverage.rb", device: "coverage", args: [],
    expect: "unclassified" },
  { id: "F8", file: "f8_swap_status.rb", device: "oracle",
    args: ["fixture/minitest_calc", "2"], expect: "disagreements" }
].freeze

def command(device, args)
  case device
  when "corpus" then ["ruby", "-Ilib", "harness/audit/corpus.rb"]
  when "coverage" then ["ruby", "-Ilib", "harness/audit/coverage.rb"]
  when "oracle" then ["ruby", "-Ilib", "harness/audit/oracle.rb", *args]
  else raise "unknown device #{device}"
  end
end

def run(device, args, fault: nil)
  env = { "RUBYOPT" => "" }
  env["RUBYOPT"] = "-r#{fault}" if fault
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  out, err, status = Open3.capture3(env, *command(device, args), chdir: ROOT)
  [out, err, status, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
end

def detected?(fault, out)
  case fault[:device]
  when "coverage"
    line = out.lines.reverse.find { |candidate| candidate.start_with?("{") }
    line && JSON.parse(line)["unclassified"].to_i.positive?
  when "oracle"
    line = out.lines.reverse.find { |candidate| candidate.start_with?("{") }
    line && JSON.parse(line)["disagreements"].to_i.positive?
  else
    out.include?(fault[:expect])
  end
rescue JSON::ParserError
  false
end

rows = []
clean = [
  ["corpus", []],
  ["coverage", []],
  ["oracle", ["fixture/minitest_calc", "2"]]
]
clean.each do |device, args|
  out, err, status, wall = run(device, args)
  rows << { id: "clean-#{device}", fault: nil, device: device, exit: status&.exitstatus,
            detected: status&.success? ? true : false, expected_green: true,
            wall: wall.round(2), detail: status&.success? ? "green" : err.lines.last(3).join }
end

FAULTS.each do |fault|
  path = File.join(ROOT, "harness/audit/faults", fault[:file])
  out, err, status, wall = run(fault[:device], fault[:args], fault: path)
  detected = !status.nil? && !status.success? && detected?(fault, out)
  rows << { id: fault[:id], fault: fault[:file], device: fault[:device],
            exit: status&.exitstatus, detected: detected, expected_green: false,
            wall: wall.round(2),
            detail: detected ? "red with #{fault[:expect]}" : (out.lines.last(4) + err.lines.last(4)).join }
end

clean_rows = rows.select { |row| row[:expected_green] }
fault_rows = rows.reject { |row| row[:expected_green] }
false_red = clean_rows.reject { |row| row[:detected] }
missed = fault_rows.reject { |row| row[:detected] }
report = {
  clean_green: clean_rows.size - false_red.size,
  faults: fault_rows.size,
  detected: fault_rows.size - missed.size,
  false_red: false_red.map { |row| row[:id] },
  missed: missed.map { |row| row[:id] },
  rows: rows
}
FileUtils.mkdir_p(File.dirname(OUT))
File.write(OUT, JSON.pretty_generate(report))

rows.each do |row|
  mark = row[:detected] ? "ok" : "MISS"
  puts format("  %-4s %-14s %-9s %6.1fs  %s", row[:id], row[:fault] || "(clean)", mark,
              row[:wall], row[:detail].to_s.lines.first.to_s.chomp)
end
puts JSON.generate(clean_green: report[:clean_green], faults: report[:faults],
                   detected: report[:detected], false_red: report[:false_red].size,
                   missed: report[:missed], output: "tmp/audit/self-test.json")
exit(false_red.empty? && missed.empty? ? 0 : 1)
