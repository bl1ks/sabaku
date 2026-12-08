# frozen_string_literal: true

# Run one campaign per rep for several --jobs values against the app workspace,
# and print the median and range of the wall by phase.
#
#   ruby bench/app/run.rb --app=/tmp/redmine --reps=3 --jobs=1,2,4,8 \
#     --test-glob=test/unit/issue_test.rb --limit=40
#
# The driver resets the test database before every rep, runs one.rb in a fresh
# container, and fails when two reps disagree about any mutant's status: a faster
# run that measured different verdicts is not a result. This is the same gate
# bench/run.rb applies to the synthetic project.
require "json"
require "optparse"
require "open3"
require "timeout"
require "fileutils"

ROOT = File.expand_path("../..", __dir__)

options = {
  app: nil,
  image: "sabaku:redmine",
  reps: 3,
  jobs: [1],
  paths: "app/models",
  limit: nil,
  timeout: 60.0,
  test_glob: nil,
  out: File.join(ROOT, "tmp", "app-bench"),
  label: "app",
  wall_timeout: 3600,
  diff: nil,
  exclude: [],
  skip_files: nil
}

OptionParser.new do |o|
  o.banner = "usage: run.rb --app=DIR [options]"
  o.on("--app=DIR", "the app checkout made by setup.sh") { |v| options[:app] = File.expand_path(v) }
  o.on("--image=NAME", "campaign image (default sabaku:redmine)") { |v| options[:image] = v }
  o.on("--reps=N", Integer, "reps per jobs value") { |v| options[:reps] = v }
  o.on("--jobs=LIST", "comma separated jobs values") { |v| options[:jobs] = v.split(",").map(&:to_i) }
  o.on("--paths=PATHS", "target paths, comma separated") { |v| options[:paths] = v }
  o.on("--limit=N", Integer, "cap the number of mutants") { |v| options[:limit] = v }
  o.on("--timeout=SEC", Float, "per-mutant deadline") { |v| options[:timeout] = v }
  o.on("--test-glob=GLOB", "SABAKU_TEST_GLOB for a scoped suite") { |v| options[:test_glob] = v }
  o.on("--out=DIR", "where raw reports land") { |v| options[:out] = File.expand_path(v) }
  o.on("--label=LABEL", "report label") { |v| options[:label] = v }
  o.on("--diff=PATH", "JSON {path => [[first,last]]} to restrict mutation") { |v| options[:diff] = File.expand_path(v) }
  o.on("--exclude=GLOB", "skip files (repeatable)") { |v| options[:exclude] << v }
  o.on("--skip-files=LIST", "SABAKU_APP_SKIP_FILES for the run") { |v| options[:skip_files] = v }
  o.on("--wall-timeout=SEC", Integer, "give up on one rep after this") { |v| options[:wall_timeout] = v }
end.parse!

abort "run.rb: --app is required" if options[:app].nil?

FileUtils.mkdir_p(options[:out])

def run!(command, timeout:)
  out, err, status = Timeout.timeout(timeout) { Open3.capture3(*command) }
  [out, err, status]
rescue Timeout::Error
  abort "run.rb: timeout after #{timeout}s: #{command.join(' ')}"
end

def docker(app, image, out_dir, env: [])
  ["docker", "run", "--rm",
   "-v", "#{app}:/app",
   "-v", "#{ROOT}:/sabaku:ro",
   "-v", "#{out_dir}:/out",
   "-w", "/app",
   "--user", "#{Process.uid}:#{Process.gid}",
   "-e", "HOME=/tmp",
   "-e", "RAILS_ENV=test",
   *env,
   image]
end

def verdicts(report_path)
  rows = JSON.parse(File.read(report_path)).fetch("results")
  rows.to_h { |row| [row.fetch("mutant").fetch("id"), row.fetch("status")] }
end

def median(values)
  sorted = values.sort
  mid = sorted.size / 2
  sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
end

runs = {}

options[:jobs].each do |jobs|
  options[:reps].times do |rep|
    label = "#{options[:label]}-j#{jobs}-r#{rep}"
    report = File.join(options[:out], "#{label}.json")

    _, err, status = run!(docker(options[:app], options[:image], options[:out]) +
                          ["bin/rails", "db:schema:load"], timeout: 300)
    abort "run.rb: db reset failed:\n#{err}" unless status.success?

    env = options[:test_glob] ? ["-e", "SABAKU_TEST_GLOB=#{options[:test_glob]}"] : []
    env += ["-e", "SABAKU_APP_SKIP_FILES=#{options[:skip_files]}"] if options[:skip_files]
    command = docker(options[:app], options[:image], options[:out], env: env)
    command += ["bundle", "exec", "ruby", "/sabaku/bench/app/one.rb",
                "--setup=/sabaku/bench/app/redmine.rb",
                "--paths=#{options[:paths]}",
                "--jobs=#{jobs}",
                "--timeout=#{options[:timeout]}",
                "--label=#{label}",
                "--output=/out/#{label}.json"]
    command << "--limit=#{options[:limit]}" if options[:limit]
    command << "--diff=/out/#{File.basename(options[:diff])}" if options[:diff]
    options[:exclude].each { |glob| command << "--exclude=#{glob}" }

    if options[:diff]
      FileUtils.cp(options[:diff], File.join(options[:out], File.basename(options[:diff])))
    end

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    out, err, status = run!(command, timeout: options[:wall_timeout])
    wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    line = out.lines.reverse.find { |candidate| candidate.start_with?("{") }
    abort "run.rb: no JSON line from #{label}\n#{err}" if line.nil?

    result = JSON.parse(line)
    result["container_wall"] = wall.round(3)
    abort "run.rb: #{label} exited #{status.exitstatus}\n#{err.lines.last(5).join}" unless status.success? && result["exit"].zero?

    (runs[jobs] ||= []) << result
    puts "ran #{label}: wall=#{result['wall']}s mutants=#{result['mutants']} " \
         "coverage=#{result.dig('timings', 'coverage')}s runner=#{result.dig('timings', 'runner')}s"
  end
end

# The verdict gate: every rep of one configuration has to agree, mutant by mutant.
runs.each do |jobs, results|
  next if results.size < 2

  baseline = verdicts(results.first.fetch("report"))
  results.drop(1).each do |other|
    current = verdicts(other.fetch("report"))
    next if current == baseline

    diff = (baseline.keys | current.keys).reject { |id| baseline[id] == current[id] }
    abort "run.rb: reps disagree at jobs=#{jobs} for #{diff.size} mutants, " \
          "first #{diff.first(3).inspect}"
  end
end

puts
puts format("%-6s %5s %10s %10s %10s %10s %12s", "jobs", "reps", "wall(s)", "coverage", "runner", "ms/mutant", "mutants")
runs.each do |jobs, results|
  walls = results.map { |r| r["wall"] }
  coverage = results.map { |r| r.dig("timings", "coverage").to_f }
  runner = results.map { |r| r.dig("timings", "runner").to_f }
  mutants = results.map { |r| r["mutants"] }.sum / results.size.to_f
  # The runner only forks for mutants that have a covering test.
  tested = results.map { |r| r["mutants"] - r["statuses"].fetch("uncovered", 0) }
  per_mutant = tested.sum.zero? ? 0.0 : runner.sum / tested.sum * 1000.0
  puts format("%-6d %5d %10s %10s %10s %10.1f %12.1f", jobs, results.size,
              format("%.1f [%.1f..%.1f]", median(walls), walls.min, walls.max),
              format("%.1f [%.1f..%.1f]", median(coverage), coverage.min, coverage.max),
              format("%.1f [%.1f..%.1f]", median(runner), runner.min, runner.max),
              per_mutant, mutants)
end
puts
puts "reports: #{options[:out]}"
