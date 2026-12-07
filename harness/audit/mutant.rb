# frozen_string_literal: true

# Audit device C: differential check against the mutant gem.
#
# Mutant lists the mutations its run could not kill (`mutant session subject`).
# This runner reproduces those exact method rewrites with sabaku's analyzer and
# checks that sabaku also reports them survived. That is the direction the two
# CLIs expose: mutant does not name its killed mutations, so the reverse
# direction is not claimed here.
#
# Runs in the sabaku:rails image with mutant and mutant-minitest installed in a
# throwaway GEM_HOME (the dev image has no make for racc). `bin/audit mutant`
# does that setup. The fixture is pinned to fixture/minitest_calc.

require "sabaku"
require "json"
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

def sh(*cmd, chdir:, env: {})
  out, err, status = Open3.capture3(env, *cmd, chdir: chdir)
  [out, err, status]
end

def canonical(text)
  text.to_s.strip.gsub(/\s+/, " ")
end

# Apply every unified diff in mutant's output to the original method and return
# the canonical mutated method. One block is one mutation.
def mutated_snippets(original, diff_text)
  lines = original.lines
  blocks = diff_text.split(/^(?=@@ )/)
  blocks.filter_map do |block|
    next unless block.start_with?("@@ ")

    result = []
    cursor = 0
    block.lines.each do |line|
      case line
      when /^@@ -(\d+)(?:,(\d+))? \+/
        start = Regexp.last_match(1).to_i - 1
        result.concat(lines[cursor...start]) if start > cursor
        cursor = start
      when /^ /
        result << lines[cursor]
        cursor += 1
      when /^-/
        cursor += 1
      when /^\+/
        result << line[1..]
      end
    end
    result.concat(lines[cursor..]) if cursor < lines.length
    canonical(result.join)
  end.uniq
end

FileUtils.rm_rf(WORK)
FileUtils.mkdir_p(WORK)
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

# Sabaku verdicts on a clean copy, so the cover require cannot change a verdict.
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

rows = []
alive_total = 0
%w[subtotal discount tax shipping total eligible_for_free_gift?].each do |name|
  node = defs[name]
  next unless node

  method_source = source.slice(node)
  run_out, _, run_status = sh("mutant", "run", "--include", "lib", "--require", "pricing",
                              "--integration", "minitest", "--", "#{SUBJECT}##{name}",
                              chdir: copy, env: GEM_ENV)
  session_out, = sh("mutant", "session", "subject", "#{SUBJECT}##{name}",
                    chdir: copy, env: GEM_ENV)
  alive = mutated_snippets(method_source, session_out)
  alive += mutated_snippets(method_source, run_out) if alive.empty?
  alive_total += alive.size

  span = [node.location.start_line, node.location.end_line]
  sabaku_mutants = sabaku["results"].select do |row|
    mutant = row["mutant"]
    mutant["line"].between?(*span) && %w[killed survived].include?(row["status"])
  end

  matches = sabaku_mutants.filter_map do |row|
    mutant = row["mutant"]
    mutated_method = method_source.dup
    mutated_method.bytesplice(mutant["start_offset"] - node.location.start_offset,
                              mutant["end_offset"] - mutant["start_offset"],
                              mutant["replacement"])
    changed = canonical(mutated_method)
    next unless alive.include?(changed)

    verdict = row["status"] == "survived" ? "agree" : "DISAGREE"
    { method: name, mutant_id: mutant["id"], rewritten: changed,
      sabaku: row["status"], mutant_gem: "survived", verdict: verdict,
      operator: mutant["operator"], replacement: mutant["replacement"] }
  end
  rows.concat(matches)
  puts JSON.generate(method: name, exit: run_status&.exitstatus, alive: alive.size,
                     sabaku: sabaku_mutants.size, matched: matches.size)
end

disagreements = rows.select { |row| row[:verdict] == "DISAGREE" }
report = {
  fixture: SOURCE.delete_prefix("#{ROOT}/"),
  scope: "mutant alive mutations reproduced by sabaku; the reverse direction is not exposed by mutant's CLI",
  alive_total: alive_total,
  matched: rows.size,
  agree: rows.size - disagreements.size,
  disagreements: disagreements,
  unmatched_alive: alive_total - rows.size,
  rows: rows
}
File.write(File.join(ROOT, "tmp/audit/mutant.json"), JSON.pretty_generate(report))
puts JSON.generate(alive: alive_total, matched: rows.size, agree: report[:agree],
                   disagreements: disagreements.size,
                   unmatched_alive: report[:unmatched_alive],
                   output: "tmp/audit/mutant.json")
FileUtils.rm_rf(WORK)
exit(disagreements.empty? ? 0 : 1)
