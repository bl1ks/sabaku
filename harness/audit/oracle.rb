# frozen_string_literal: true

# Audit device B: independent re-execution oracle.
#
# Runs sabaku's cheap path (coverage selection + weak probes) and its expensive
# path (--no-coverage --no-weak), then applies a stratified sample of mutants
# directly to a disposable copy and runs the project's native minitest command
# with no sabaku in the loop. The native verdict is the oracle. Every
# disagreement is written to the JSON report; the runner exits 1 if any remains.

require "json"
require "fileutils"
require "open3"
require "tmpdir"

ROOT = "/app"
project_arg = ARGV.find { |arg| !arg.start_with?("--") } || File.join(ROOT, "fixture/minitest_calc")
sample_arg = ARGV.find { |arg| arg.match?(/\A\d+\z/) }
SAMPLE_PER_OPERATOR = (sample_arg || "6").to_i
TIMEOUT = 10

def capture(*cmd, chdir:, env: {})
  out, err, status = Open3.capture3(env, *cmd, chdir: chdir)
  [out, err, status]
rescue StandardError => e
  ["", "#{e.class}: #{e.message}", nil]
end

def native(project)
  capture("ruby", "-Ilib", "-Itest", "-e",
          'Dir["test/**/*_test.rb"].sort.each { |f| require File.expand_path(f) }',
          chdir: project)
end

def run_sabaku(project, extra, timeout)
  output = File.join(project, "audit-report-#{extra.join.gsub(/[^a-z0-9]/i, "")}.json")
  _, err, status = capture(
    "ruby", File.join(ROOT, "bin/sabaku"), "run", "lib", "--per-line=all",
    "--timeout=#{timeout}", "--report=json", "--output=#{output}", *extra,
    chdir: project, env: { "SABAKU_NO_CACHE" => "1", "RUBYOPT" => ENV["RUBYOPT"].to_s }
  )
  report = File.exist?(output) ? JSON.parse(File.read(output)) : nil
  [report, err, status]
end

def matrix(rows, left, right)
  rows.group_by { |row| [row[left], row[right]] }.transform_values(&:size)
end

work = Dir.mktmpdir("sabaku-oracle-")
project = File.join(work, "project")
FileUtils.cp_r(project_arg, project)
FileUtils.rm_f(Dir[File.join(project, ".sabaku-cache.json"), File.join(project, ".mutation-cache.json")])

begin
  base_out, base_err, base_status = native(project)
  unless base_status&.success?
    warn "baseline suite is red:\n#{base_out}\n#{base_err}"
    exit 2
  end
  puts JSON.generate(step: "baseline", runs: base_out[/^\d+ runs,/], status: base_status.exitstatus)

  cheap, cheap_err, cheap_status = run_sabaku(project, [], TIMEOUT)
  oracle, oracle_err, oracle_status = run_sabaku(project, ["--no-coverage", "--no-weak"], TIMEOUT)
  [[cheap, cheap_err, cheap_status, "cheap"], [oracle, oracle_err, oracle_status, "oracle"]].each do |report, err, status, name|
    next if report

    warn "#{name} path produced no report (exit #{status&.exitstatus}): #{err}"
    exit 2
  end
  puts JSON.generate(step: "campaign", cheap_exit: cheap_status.exitstatus,
                     oracle_exit: oracle_status.exitstatus,
                     cheap_mutants: cheap["mutants"], oracle_mutants: oracle["mutants"])

  cheap_by_id = cheap["results"].to_h { |row| [row["mutant"]["id"], row] }
  oracle_by_id = oracle["results"].to_h { |row| [row["mutant"]["id"], row] }
  comparable = cheap["results"].select { |row| %w[killed survived].include?(row["status"]) }
  sample = comparable.group_by { |row| row["mutant"]["operator"] }.sort.flat_map do |_op, rows|
    rows.sort_by { |row| [row["mutant"]["path"], row["mutant"]["start_offset"]] }
        .first(SAMPLE_PER_OPERATOR)
  end

  results = sample.map do |row|
    mutant = row["mutant"]
    path = File.join(project, mutant["path"])
    original = File.read(path)
    mutated = original.dup
    mutated.bytesplice(mutant["start_offset"], mutant["end_offset"] - mutant["start_offset"],
                       mutant["replacement"])
    File.binwrite(path, mutated)
    begin
      out, err, status = native(project)
    ensure
      File.binwrite(path, original)
    end

    ran = out.match?(/\d+ runs,/)
    native_status =
      if status.nil?
        "timeout"
      elsif status.success?
        "survived"
      elsif ran
        "killed"
      else
        "error"
      end

    {
      id: mutant["id"], operator: mutant["operator"], path: mutant["path"],
      line: mutant["line"], original: mutant["original"], replacement: mutant["replacement"],
      cheap: row["status"], cheap_reason: row["reason"],
      oracle: oracle_by_id.dig(mutant["id"], "status"),
      native: native_status,
      native_exit: status&.exitstatus,
      native_tail: (status&.success? ? "" : "#{out.lines.last(2).join}#{err.lines.last(2).join}")[0, 300]
    }
  end

  report = {
    project: project_arg,
    sample: results.size,
    confusion_cheap_native: matrix(results, :cheap, :native),
    confusion_oracle_native: matrix(results, :oracle, :native),
    confusion_cheap_oracle: matrix(results, :cheap, :oracle),
    disagreements: results.reject { |row| row[:cheap] == row[:native] && row[:oracle] == row[:native] },
    results: results
  }
  output = File.join(ROOT, "tmp/audit", "oracle-#{File.basename(project_arg)}.json")
  FileUtils.mkdir_p(File.dirname(output))
  File.write(output, JSON.pretty_generate(report))

  puts JSON.generate(project: project_arg, sample: results.size,
                     cheap_vs_native: report[:confusion_cheap_native],
                     oracle_vs_native: report[:confusion_oracle_native],
                     cheap_vs_oracle: report[:confusion_cheap_oracle],
                     disagreements: report[:disagreements].size, output: output)
  exit(report[:disagreements].empty? ? 0 : 1)
ensure
  FileUtils.rm_rf(work)
end
