# frozen_string_literal: true

# Audit device A: invariant sweep over the parser corpus.
#
# Pre-registered invariants live in harness/audit/README.md. This runner turns
# every file into mutants under every operator at --per-line=all and checks the
# invariants that do not need a test suite. It never skips a violation to make a
# red run green.

require "sabaku"
require "json"
require "digest"
require "fileutils"

ROOT = File.expand_path("../..", __dir__)
CORPUS_ROOT = File.join(ROOT, "harness/corpus/prism-v1.5.2")
OUT_DIR = File.join(ROOT, "tmp/audit")

options = {
  corpus: File.join(CORPUS_ROOT, "fixtures"),
  errors: File.join(CORPUS_ROOT, "errors"),
  limit: 0,
  error_limit: 0,
  max_diff: 400,
  max_bytes: 120_000,
  reparse: 300,
  output: File.join(OUT_DIR, "corpus.jsonl"),
  glob: "**/*.{rb,txt}",
  manifest: nil,
  write_manifest: false,
  allow_unparseable: false
}

ARGV.each do |arg|
  key, value = arg.split("=", 2)
  case key
  when "--corpus" then options[:corpus] = value
  when "--errors" then options[:errors] = value
  when "--limit" then options[:limit] = Integer(value)
  when "--error-limit" then options[:error_limit] = Integer(value)
  when "--max-diff" then options[:max_diff] = Integer(value)
  when "--max-bytes" then options[:max_bytes] = Integer(value)
  when "--reparse" then options[:reparse] = Integer(value)
  when "--glob" then options[:glob] = value
  when "--output" then options[:output] = value
  when "--manifest" then options[:manifest] = value
  when "--write-manifest" then options[:write_manifest] = true
  when "--allow-unparseable" then options[:allow_unparseable] = true
  else
    warn "unknown option #{arg}"
    exit 2
  end
end

if options[:manifest].nil? && options[:corpus] == File.join(CORPUS_ROOT, "fixtures")
  options[:manifest] = File.join(CORPUS_ROOT, "EXPECTED.json")
end
manifest = if options[:manifest] && !options[:write_manifest] && File.exist?(options[:manifest])
             JSON.parse(File.read(options[:manifest]))
           end

OPS = Sabaku::Operator::Registry.ids

def config(per_line: :all, diff: nil)
  Sabaku::Config.default(operators: OPS, per_line: per_line, coverage: false,
                         weak: false, diff_ranges: diff)
end

def analyze(src, **kwargs)
  Sabaku::Analyzer.new(src, config(**kwargs)).mutants
end

def node_spans(ast)
  spans = {}
  stack = [ast]
  until stack.empty?
    node = stack.pop
    spans[[node.location.start_offset, node.location.end_offset]] ||= node
    node.compact_child_nodes.each { |child| stack << child }
  end
  spans
end

def line_range(text, start_offset, end_offset)
  first = text.byteslice(0, start_offset).to_s.b.count("\n") + 1
  last = text.byteslice(0, [end_offset - 1, 0].max).to_s.b.count("\n") + 1
  [first, [last, first].max]
end

def check_source(rel, text, violations, options)
  src = Sabaku::Source.new(rel, text)
  spans = node_spans(src.ast)
  all = analyze(src)

  if all.size <= 800
    again = analyze(src)
    shape = ->(list) { list.map { |m| [m.id, m.line, m.column, m.scope, m.ast_path, m.operator, m.replacement, m.start_offset, m.end_offset] } }
    if shape.call(all) != shape.call(again)
      violations << { check: "determinism", file: rel, detail: "two analyses differ" }
    end
  end

  all.group_by(&:id).each do |id, list|
    next if list.size == 1

    violations << { check: "duplicate_id", file: rel, id: id,
                    detail: "lines #{list.map(&:line).sort.inspect}" }
  end

  expected_ids = all.map(&:id).sort
  if all.size <= options[:max_diff]
    [1, 2].each do |budget|
      picked = analyze(src, per_line: budget)
      picked.group_by(&:line).each do |line, list|
        next if list.size <= budget

        violations << { check: "per_line", file: rel,
                        detail: "line #{line}: #{list.size} > #{budget}" }
      end
      extra = picked.reject { |m| expected_ids.include?(m.id) }
      extra.first(3).each do |m|
        violations << { check: "per_line_subset", file: rel,
                        detail: "line #{m.line} #{m.operator} #{m.replacement.inspect}" }
      end
    end
  end

  all.each do |m|
    actual = text.byteslice(m.start_offset, m.end_offset - m.start_offset)
    if m.original.b != actual.b
      violations << { check: "slice", file: rel, line: m.line, operator: m.operator,
                      detail: "original #{m.original.inspect} != source slice" }
    end
    if m.replacement == m.original
      violations << { check: "noop", file: rel, line: m.line, operator: m.operator,
                      detail: m.replacement.inspect }
    end

    node = spans[[m.start_offset, m.end_offset]]
    if node.nil?
      violations << { check: "span", file: rel, line: m.line, operator: m.operator,
                      detail: "no node at [#{m.start_offset},#{m.end_offset})" }
    else
      lo, hi = line_range(text, m.start_offset, m.end_offset)
      unless m.line.between?(lo, hi)
        violations << { check: "line_span", file: rel, line: m.line, operator: m.operator,
                        detail: "reported line outside node lines #{lo}..#{hi}" }
      end
    end

    recomputed = Digest::SHA1.hexdigest(
      "#{m.path}\0#{m.scope}\0#{m.ast_path}\0#{m.operator}\0#{m.replacement}"
    )[0, 16]
    next if recomputed == m.id

    violations << { check: "id", file: rel, line: m.line, operator: m.operator,
                    detail: "#{m.id} != #{recomputed}" }
  end

  reparse_sample =
    if all.size <= options[:reparse]
      all
    else
      half = options[:reparse] / 2
      (all.first(half) + all.sample(options[:reparse] - half,
                                    random: Random.new(rel.hash & 0xffff))).uniq(&:id)
    end
  reparse_sample.each do |m|
    spliced = m.splice(text)
    errors = Prism.parse(spliced).errors
    next if errors.empty?

    violations << { check: "reparse", file: rel, line: m.line, operator: m.operator,
                    detail: errors.first.message }
  end

  if all.size <= options[:max_diff]
    lines = all.map(&:line).uniq
    sample = (lines.first(3) + lines.sample(2, random: Random.new(rel.hash & 0xffff))).uniq
    sample.each do |line|
      filtered = analyze(src, diff: { rel => [line..line] })
      got = filtered.map(&:id).sort
      want = all.select { |m| m.line == line }.map(&:id).sort
      next if got == want

      violations << { check: "diff", file: rel, line: line,
                      detail: "filtered #{got.size} ids, want #{want.size}" }
    end
  end

  all
rescue Sabaku::Error => e
  if options[:allow_unparseable]
    violations << { check: "unparseable", file: rel, detail: e.message.lines.first.strip }
  else
    violations << { check: "parse", file: rel, detail: e.message.lines.first.strip }
  end
  0
rescue StandardError => e
  violations << { check: "crash", file: rel, detail: "#{e.class}: #{e.message}",
                  backtrace: e.backtrace&.first(3) }
  begin
    src = Sabaku::Source.new(rel, text)
    OPS.each do |op|
      Sabaku::Analyzer.new(src, Sabaku::Config.default(operators: [op], per_line: :all,
                                                       coverage: false, weak: false)).mutants
    rescue StandardError => inner
      violations << { check: "crash_operator", file: rel,
                      detail: "#{op}: #{inner.class}: #{inner.message}" }
    end
  rescue StandardError
    nil
  end
  []
end

def id_digest(list)
  Digest::SHA256.hexdigest(list.map(&:id).sort.join("\n"))
end

def record_manifest(key, list, violations, manifest, options, manifest_files)
  entry = { "mutants" => list.size, "ids" => id_digest(list) }
  manifest_files[key] = entry
  return if options[:write_manifest] || manifest.nil?

  expected = manifest.dig("files", key)
  if expected.nil?
    violations << { check: "manifest_missing", file: key, detail: "no manifest entry" }
  elsif expected["mutants"] != entry["mutants"] || expected["ids"] != entry["ids"]
    violations << { check: "manifest", file: key,
                    detail: "mutants #{expected["mutants"]} => #{entry["mutants"]}" }
  end
end

started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
violations = []
files = Dir[File.join(options[:corpus], options[:glob])].sort
if options[:limit].positive? && files.size > options[:limit]
  ordered = files.sort_by { |path| [File.size(path), path] }
  step = ordered.size.fdiv(options[:limit])
  files = options[:limit].times.map { |i| ordered[(i * step).floor] }
end

mutants = 0
skipped_large = []
timings = []
manifest_files = {}
files.each do |path|
  rel = path.delete_prefix("#{ROOT}/")
  if File.size(path) > options[:max_bytes]
    skipped_large << rel
    next
  end
  text = File.read(path)
  one = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  list = check_source(rel, text, violations, options)
  mutants += list.size
  record_manifest(path.delete_prefix("#{options[:corpus]}/"), list, violations, manifest, options,
                  manifest_files)
  timings << [Process.clock_gettime(Process::CLOCK_MONOTONIC) - one, rel]
  warn "audit: #{timings.size}/#{files.size} files, #{mutants} mutants" if (timings.size % 50).zero?
end

# The four shapes the brief calls out. They are in-memory because a fixture that
# is itself invalid would not survive a corpus checkout.
weird = {
  "bom" => "\xEF\xBB\xBFx = 1\nif x > 0 then x + 1 end\n".dup.force_encoding(Encoding::UTF_8),
  "crlf" => "x = 1\r\nif x > 0\r\n  x + 1\r\nend\r\n",
  "invalid_comment" => "# encoding: binary\nx = 1 # \xFF\xFE\nif x > 0 then x + 1 end\n".b,
  "heredoc_squiggly" => "sql = <<~SQL\n  SELECT 1\nSQL\nif sql.size > 0 then sql else '' end\n",
  "heredoc_dash_interp" => "name = 'x'\ntext = <<-EOS\n  hello \#{name}\nEOS\nif text.size > 1 then text else '' end\n",
  "heredoc_raw" => "text = <<'EOS'\n  \#{not_interpolated}\nEOS\ntext\n"
}
weird.each do |name, text|
  list = check_source("weird/#{name}.rb", text, violations, options)
  record_manifest("weird/#{name}.rb", list, violations, manifest, options, manifest_files)
end

drift = []
err_files = []
if !options[:errors].to_s.empty? && Dir.exist?(options[:errors])
  err_files = Dir[File.join(options[:errors], "**/*.txt")].sort
  if options[:error_limit].positive? && err_files.size > options[:error_limit]
    step = err_files.size.fdiv(options[:error_limit])
    err_files = options[:error_limit].times.map { |i| err_files[(i * step).floor] }
  end
  err_files.each do |path|
    rel = path.delete_prefix("#{ROOT}/")
    begin
      Sabaku::Source.new(rel, File.read(path))
      drift << { file: rel, detail: "runtime Prism accepts a fixture it marks invalid" }
    rescue Sabaku::Error
      nil
    rescue StandardError => e
      violations << { check: "error_fixture_crash", file: rel,
                      detail: "#{e.class}: #{e.message}" }
    end
  end
end

if options[:write_manifest]
  payload = {
    "corpus" => options[:corpus].delete_prefix("#{ROOT}/"),
    "operators" => OPS,
    "per_line" => "all",
    "files" => manifest_files.sort.to_h
  }
  FileUtils.mkdir_p(File.dirname(options[:manifest]))
  File.write(options[:manifest], JSON.pretty_generate(payload))
end

elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
FileUtils.mkdir_p(File.dirname(options[:output]))
File.open(options[:output], "w") do |io|
  violations.each { |v| io.puts(JSON.generate(v)) }
end

summary = violations.group_by { |v| v[:check] }.transform_values(&:size)
puts JSON.generate(files: files.size, error_files: err_files.size,
                   mutants: mutants, violations: violations.size, by_check: summary,
                   skipped_large: skipped_large.size, version_drift: drift.size,
                   elapsed_s: elapsed.round(1),
                   slowest: timings.sort.last(3).map { |s, f| [s.round(2), f] },
                   manifest: options[:manifest], output: options[:output])
puts JSON.generate(violations.first(10)) unless violations.empty?
exit(violations.empty? ? 0 : 1)
