# frozen_string_literal: true

# Runs N cold campaigns and reports the median and range of every phase.
#
#   ./bin/rt ruby bench/run.rb --reps=5 --jobs=8
require "json"
require "optparse"
require "rbconfig"

require_relative "gen"

options = { reps: 3, jobs: 8, files: 40, methods: 8, tests: 15, setup_work: 300, label: "run" }
OptionParser.new do |o|
  o.on("--reps=N", Integer) { |v| options[:reps] = v }
  o.on("--jobs=N", Integer) { |v| options[:jobs] = v }
  o.on("--files=N", Integer) { |v| options[:files] = v }
  o.on("--methods=N", Integer) { |v| options[:methods] = v }
  o.on("--tests=N", Integer) { |v| options[:tests] = v }
  o.on("--setup-work=N", Integer) { |v| options[:setup_work] = v }
  o.on("--label=S") { |v| options[:label] = v }
end.parse!(ARGV)

project = Bench::Gen.call(files: options[:files], methods: options[:methods],
                          tests: options[:tests], setup_work: options[:setup_work])
runner = File.expand_path("one.rb", __dir__)

runs = Array.new(options[:reps]) do |index|
  out = IO.popen([RbConfig.ruby, runner, project, options[:jobs].to_s, "#{options[:label]}-#{index}"],
                 err: %i[child out], &:read)
  line = out.lines.reverse.find { |candidate| candidate.start_with?("{") }
  abort "bench run #{index} produced no result:\n#{out}" if line.nil?

  JSON.parse(line)
end

def median(values)
  sorted = values.sort
  middle = sorted.size / 2
  sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
end

phases = %w[wall coverage sampler test_run runner pool prepare weak snapshot diff]
puts "label=#{options[:label]} jobs=#{options[:jobs]} mutants=#{runs.first["mutants"]} " \
     "score=#{runs.first["score"]} reps=#{options[:reps]}"
puts format("%-12s %10s %10s %10s", "phase", "median", "min", "max")
phases.each do |phase|
  values = runs.map do |run|
    phase == "wall" ? run["wall"] : run.dig("timings", phase) || 0.0
  end
  puts format("%-12s %10.3f %10.3f %10.3f", phase, median(values), values.min, values.max)
end
first = runs.first["statuses"]
mixed = runs.map { |run| run["statuses"] } .uniq
if mixed.size == 1
  puts "statuses=#{first} (identical across reps)"
else
  warn "statuses differ across reps: #{mixed.inspect}"
end
puts "counts=#{runs.first["counts"]}"
