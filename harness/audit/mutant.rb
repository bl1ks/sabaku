# frozen_string_literal: true

# Audit device C: differential check against the mutant gem, both directions.
#
# Mutant writes every mutation and its verdict to `.mutant/results/*.json.gz`.
# This runner reads that store instead of the CLI's alive-only display, matches
# each mutated method with sabaku's analyzer output, compares killed/survived,
# and adjudicates a disagreement by applying sabaku's mutant to a disposable
# copy and running the project's native minitest command.
#
# Runs in the sabaku:rails image with mutant and mutant-minitest installed in a
# throwaway GEM_HOME (the dev image has no make for racc). The fixture is pinned
# to fixture/minitest_calc.

require "sabaku"
require "json"
require "zlib"
require "open3"
require "fileutils"

ROOT = "/app"
SOURCE = File.join(ROOT, "fixture/minitest_calc")
WORK = "/tmp/mutant-audit"
GEM_ENV = {
  "PATH" => "/tmp/gems/bin:#{ENV.fetch('PATH')}",
  "GEM_HOME" => "/tmp/gems",
  "GEM_PATH" => "/tmp/gems:/usr/local/lib/ruby/gems/3.4.0",
  "RUBYLIB" => "/tmp/gems/gems/mutant-minitest-0.17.1/lib",
  "RUBYOPT" => "",
  "HOME" => "/tmp"
}.freeze
SUBJECT = "Shop::Pricing"
METHODS = %w[subtotal discount tax shipping total eligible_for_free_gift?].freeze

def sh(*cmd, chdir:, env: {})
  out, err, status = Open3.capture3(env, *cmd, chdir: chdir)
  [out, err, status]
end

def canonical(text)
  text.to_s.strip.gsub(/\s+/, " ")
end

def native(project)
  out, err, status = sh("ruby", "-Ilib", "-Itest", "-e",
                        'Dir["test/**/*_test.rb"].sort.each { |f| require File.expand_path(f) }',
                        chdir: project)
  ran = out.match?(/\d+ runs,/)
  if status.nil? then "timeout"
  elsif status.success? then "survived"
  elsif ran then "killed"
  else "error"
  end.tap { @native_tail = "#{out.lines.last(2).join}#{err.lines.last(2).join}" }
end

FileUtils.rm_rf(WORK)
FileUtils.mkdir_p(WORK)

# Mutant's project: cover declarations and the full operator set.
copy = File.join(WORK, "project")
FileUtils.cp_r(SOURCE, copy)
FileUtils.rm_f(Dir[File.join(copy, ".sabaku-cache.json"), File.join(copy, ".mutation-cache.json")])
test = File.join(copy, "test/pricing_test.rb")
body = File.read(test)
body = "require \"mutant/minitest/coverage\"\n#{body}"
body = body.sub("class PricingTest < Minitest::Test",
                "class PricingTest < Minitest::Test\n  cover \"#{SUBJECT}#\"")
File.write(test, body)
File.write(File.join(copy, ".mutant.yml"), "usage: opensource\nmutation:\n  operators: full\n")

METHODS.each do |name|
  _, err, status = sh("mutant", "run", "--include", "lib", "--require", "pricing",
                      "--integration", "minitest", "--", "#{SUBJECT}##{name}",
                      chdir: copy, env: GEM_ENV)
  abort "mutant failed for #{name}: #{err}" unless status
end

mutations = {}
Dir[File.join(copy, ".mutant/results/*.json.gz")].sort.each do |path|
  session = JSON.parse(Zlib::GzipReader.open(path, &:read))
  session["subject_results"].each do |subject|
    identification = subject.fetch("identification").sub(/:\/.*\z/, "")
    subject.fetch("coverage_results").each do |row|
      result = row.fetch("mutation_result")
      source = result.fetch("mutation_source")
      status =
        if result.dig("isolation_result", "exception") then "error"
        elsif row.dig("criteria_result", "timeout") then "timeout"
        elsif result.dig("isolation_result", "value", "passed") == true
          result["mutation_type"] == "neutral" ? "neutral" : "survived"
        else
          "killed"
        end
      key = [identification, canonical(source)]
      mutations[key] = { subject: identification, source: source, status: status }
    end
  end
end

# Sabaku's verdicts on a clean copy, so the cover require cannot change them.
sabaku_copy = File.join(WORK, "sabaku")
FileUtils.cp_r(SOURCE, sabaku_copy)
FileUtils.rm_f(Dir[File.join(sabaku_copy, ".sabaku-cache.json"), File.join(sabaku_copy, ".mutation-cache.json")])
report_path = File.join(sabaku_copy, "report.json")
_, sabaku_err, sabaku_status = sh("ruby", File.join(ROOT, "bin/sabaku"), "run", "lib",
                                  "--per-line=all", "--timeout=10", "--report=json",
                                  "--output=#{report_path}",
                                  chdir: sabaku_copy,
                                  env: { "SABAKU_NO_CACHE" => "1", "RUBYOPT" => "" })
abort "sabaku failed: #{sabaku_err}" unless sabaku_status&.success?
sabaku = JSON.parse(File.read(report_path))

text = File.read(File.join(copy, "lib/pricing.rb"))
source = Sabaku::Source.new("lib/pricing.rb", text)
defs = source.flat_nodes.select { |node| node.is_a?(Prism::DefNode) }
                    .to_h { |node| [node.name.to_s, node] }
sabaku_rows = {}
sabaku["results"].each do |row|
  mutant = row["mutant"]
  next unless %w[killed survived].include?(row["status"])

  node = defs.values.find { |candidate| mutant["line"].between?(candidate.location.start_line, candidate.location.end_line) }
  next unless node

  method_source = source.slice(node)
  mutated = method_source.dup
  mutated.bytesplice(mutant["start_offset"] - node.location.start_offset,
                     mutant["end_offset"] - mutant["start_offset"], mutant["replacement"])
  key = ["#{SUBJECT}##{node.name}", canonical(mutated)]
  sabaku_rows[key] = { row: row, mutant: mutant, node: node, method_source: method_source }
end

def apply_and_run(copy, text, mutant)
  path = File.join(copy, mutant["path"])
  original = File.read(path)
  mutated = original.dup
  mutated.bytesplice(mutant["start_offset"], mutant["end_offset"] - mutant["start_offset"],
                     mutant["replacement"])
  File.binwrite(path, mutated)
  begin
    native(copy)
  ensure
    File.binwrite(path, original)
  end
end

rows = []
mutations.each do |key, entry|
  next if %w[neutral timeout].include?(entry[:status])

  sabaku_entry = sabaku_rows[key]
  next unless sabaku_entry

  sabaku_verdict = sabaku_entry[:row]["status"]
  native_verdict =
    if entry[:status] == sabaku_verdict
      sabaku_verdict
    else
      apply_and_run(copy, text, sabaku_entry[:mutant])
    end
  verdict =
    if entry[:status] == sabaku_verdict then "agree"
    elsif native_verdict == sabaku_verdict then "mutant disagrees"
    elsif native_verdict == entry[:status] then "SABAKU WRONG"
    else "unresolved"
    end
  rows << {
    subject: entry[:subject], mutated: key.last,
    sabaku: sabaku_verdict, mutant_gem: entry[:status], native: native_verdict,
    verdict: verdict, operator: sabaku_entry[:mutant]["operator"],
    replacement: sabaku_entry[:mutant]["replacement"]
  }
end

matched = rows.size
disagreements = rows.reject { |row| row[:verdict] == "agree" }
summary = {
  mutations: mutations.size,
  by_status: mutations.values.map { |entry| entry[:status] }.tally,
  matched: matched,
  agree: rows.count { |row| row[:verdict] == "agree" },
  disagreements: disagreements,
  sabaku_wrong: rows.count { |row| row[:verdict] == "SABAKU WRONG" },
  unmatched_mutant: mutations.size - matched,
  unmatched_sabaku: sabaku_rows.size - matched,
  rows: rows
}
File.write(File.join(ROOT, "tmp/audit/mutant.json"), JSON.pretty_generate(summary))
puts JSON.generate(mutations: summary[:mutations], by_status: summary[:by_status],
                   matched: matched, agree: summary[:agree],
                   disagreements: disagreements.size, sabaku_wrong: summary[:sabaku_wrong],
                   unmatched_mutant: summary[:unmatched_mutant],
                   unmatched_sabaku: summary[:unmatched_sabaku],
                   output: "tmp/audit/mutant.json")
puts JSON.pretty_generate(disagreements.first(5)) unless disagreements.empty?
FileUtils.rm_rf(WORK)
exit(summary[:sabaku_wrong].zero? && disagreements.none? { |row| row[:verdict] == "unresolved" } ? 0 : 1)
