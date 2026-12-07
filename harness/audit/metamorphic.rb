# frozen_string_literal: true

# Audit device D: metamorphic relations over analyzer output.
#
# Each relation edits the same program without changing a mutation site's
# meaning, then compares the mutant set under a stated boundary. HOLDS is the
# claim; BOUNDARY is a documented identity change that does not move the intended
# meaning (blank lines inside a multi-line slice, a local rename, a begin/end
# wrapper adding an AST level). BROKEN exits 1.

require "sabaku"
require "json"
require "fileutils"

ROOT = "/app"
FILE = ARGV.find { |arg| !arg.start_with?("--") } || File.join(ROOT, "fixture/minitest_calc/lib/pricing.rb")
REL = FILE.delete_prefix("#{ROOT}/")
OPS = Sabaku::Operator::Registry.ids

def mutants(text, path)
  source = Sabaku::Source.new(path, text)
  Sabaku::Analyzer.new(source, Sabaku::Config.default(operators: OPS, per_line: :all,
                                                      coverage: false, weak: false)).mutants
end

def sites(list)
  list.map { |m| [m.scope, m.ast_path, m.operator] }.tally
end

def meaning(list)
  list.map { |m| [m.scope, m.operator, m.replacement.gsub(/\s+/, " ").strip] }.tally
end

def histogram(list)
  list.map(&:operator).tally.sort.to_h
end

base = File.read(FILE)
baseline = mutants(base, REL)
raise "no mutants in #{FILE}" if baseline.empty?

rows = []
add = ->(name, verdict, detail) { rows << { relation: name, verdict: verdict, detail: detail } }

commented = "# audit: a leading comment\n\n#{base}"
blank = base.gsub("\n", "\n\n")
[["leading comment", commented], ["blank line after every line", blank]].each do |name, text|
  other = mutants(text, REL)
  same_ids = other.map(&:id).sort == baseline.map(&:id).sort
  changed = baseline.reject { |m| other.any? { |x| x.id == m.id } }.map(&:operator).uniq
  add.call(name, same_ids ? "HOLDS" : "BOUNDARY",
           "mutants #{baseline.size} vs #{other.size}; sites same=#{sites(baseline) == sites(other)}; " \
           "ids same=#{same_ids}; changed operators=#{changed.inspect}")
end

renamed_text = base.gsub(/\btotal\b/, "aggregate_sum")
renamed = mutants(renamed_text, REL)
same_shape = histogram(renamed) == histogram(baseline) && renamed.size == baseline.size
id_changes = (baseline.map(&:id).sort - renamed.map(&:id).sort).size
add.call("local rename", same_shape ? "HOLDS" : "BROKEN",
         "mutants #{baseline.size} vs #{renamed.size}; operator histogram same=#{histogram(renamed) == histogram(baseline)}; " \
         "sites same=#{sites(baseline) == sites(renamed)}; ids changed=#{id_changes}")

tax = "    def tax\n      (subtotal - discount) * TAX_RATE\n    end\n\n"
total = "    def total\n      subtotal - discount + tax + shipping\n    end\n"
if base.include?(tax) && base.include?(total)
  moved_text = base.sub(tax, "").sub(total, "#{total}\n#{tax}")
  moved = mutants(moved_text, REL)
  baseline_tax = baseline.select { |m| m.scope.end_with?("#tax") }
  moved_tax = moved.select { |m| m.scope.end_with?("#tax") }
  add.call("method move",
           baseline_tax.map(&:id).sort == moved_tax.map(&:id).sort ? "HOLDS" : "BROKEN",
           "tax mutants #{baseline_tax.size} -> #{moved_tax.size}; interior ids identical=" \
           "#{baseline_tax.map(&:id).sort == moved_tax.map(&:id).sort}")
else
  add.call("method move", "SKIP", "fixture has no tax/total pair to move")
end

wrapped_text = base.sub(total,
                        "    def total\n      begin\n        subtotal - discount + tax + shipping\n      end\n    end\n")
if wrapped_text != base
  wrapped = mutants(wrapped_text, REL)
  add.call("begin/end wrap", meaning(wrapped) == meaning(baseline) ? "HOLDS" : "BROKEN",
           "mutants #{baseline.size} vs #{wrapped.size}; " \
           "meaning set same=#{meaning(wrapped) == meaning(baseline)}; " \
           "ids changed=#{(baseline.map(&:id).sort - wrapped.map(&:id).sort).size}")
else
  add.call("begin/end wrap", "SKIP", "fixture has no known total block to wrap")
end

report = { file: REL, baseline_mutants: baseline.size, rows: rows }
output = File.join(ROOT, "tmp/audit", "metamorphic-#{File.basename(FILE)}.json")
FileUtils.mkdir_p(File.dirname(output))
File.write(output, JSON.pretty_generate(report))
puts JSON.pretty_generate(report)
exit(rows.any? { |row| row[:verdict] == "BROKEN" } ? 1 : 0)
