# frozen_string_literal: true

require "set"
require "json"

require_relative "coverage_map"
require_relative "kills"
require_relative "kill_matrix"
require_relative "runner"
require_relative "gap/faults"
require_relative "gap/aridity"
require_relative "gap/witness"
require_relative "gap/excess"

module Sabaku
  # The missing/excess audit. A survivor is a claim that the suite left a gap, so
  # the claim carries a witness or it is only suspected. A redundant test is a
  # claim that the suite can lose it, so the claim is accepted only after the test
  # is deleted and the campaign reproduces the same score and kill sets.
  #
  # The audit never writes a verdict into a Result and never changes the score.
  module Gap
    Witness = Data.define(:kind, :test, :input, :original, :mutated) do
      def initialize(kind:, test: nil, input: nil, original:, mutated:)
        super(kind: kind.to_sym, test: test&.to_s, input: input,
              original: original.to_s, mutated: mutated.to_s)
      end

      def to_h
        { kind: kind, test: test, input: input, original: original, mutated: mutated }
      end
    end

    Missing = Data.define(:mutant, :witness, :reason, :witness_verified) do
      def demonstrated? = !witness.nil?

      def to_h
        {
          status: demonstrated? ? "demonstrated" : "suspected",
          mutant: mutant.to_h,
          witness: witness&.to_h,
          witness_verified: witness_verified,
          reason: reason
        }
      end
    end

    Excess = Data.define(:test, :kind, :kills, :tested, :by, :assertions, :broad_raise,
                         :prediction, :verification, :reason, :details) do
      def verified? = verification == :verified

      def refuted? = verification == :refuted

      def to_h
        {
          test: test, kind: kind, kills: kills, tested: tested, by: by,
          assertions: assertions, broad_raise: broad_raise,
          prediction: prediction, verification: verification,
          reason: reason, details: details
        }
      end
    end

    Uncertain = Data.define(:kind, :subject, :reason, :detail) do
      def to_h
        { kind: kind, subject: subject, reason: reason, detail: detail }
      end
    end

    Report = Data.define(:score, :measured, :mutants, :missing, :excess, :uncertain, :summary,
                         :wall_ms) do
      def demonstrated = missing.select(&:demonstrated?)
      def suspected = missing.reject(&:demonstrated?)
      def removable = excess.select(&:verified?)
      def refuted = excess.select(&:refuted?)
      def mismatches = refuted.reject { |row| row.reason == :order_dependent }

      def to_terminal
        out = +"gap: #{mutants} mutants, score #{format('%.1f', score * 100)}%, " \
               "wall #{(wall_ms / 1000.0).round(1)}s\n\n"
        out << missing_block
        out << excess_block
        out << uncertain_block
        out << mismatch_block
        out << "summary: #{summary_line}\n"
        out
      end

      def to_h
        {
          score: score.round(4),
          score_measured: measured,
          mutants: mutants,
          missing: missing.map(&:to_h),
          excess: excess.map(&:to_h),
          uncertain: uncertain.map(&:to_h),
          summary: summary,
          wall_ms: wall_ms
        }
      end

      def to_json(*args) = to_h.to_json(*args)

      private

      LIMIT = 20

      def missing_block
        out = +"missing demonstrated: #{demonstrated.size}\n"
        demonstrated.first(LIMIT).each do |row|
          mutant = row.mutant
          witness = row.witness
          origin = row.reason == :uncovered_gap ? "  [uncovered]" : ""
          out << format("  %s:%d  %s%s\n", mutant.path, mutant.line, one_line(mutant), origin)
          out << format("    witness %s%s: original %s, mutant %s%s\n",
                        witness.test || "(generated input)",
                        witness.test ? "" : " #{witness.input}",
                        witness.original, witness.mutated,
                        row.witness_verified ? "" : "  [UNVERIFIED]")
        end
        out << format("  ... and %d more\n", demonstrated.size - LIMIT) if demonstrated.size > LIMIT

        out << "\nmissing suspected (no witness): #{suspected.size}\n"
        suspected.first(LIMIT).each do |row|
          mutant = row.mutant
          out << format("  %s:%d  %s  (%s)\n", mutant.path, mutant.line, one_line(mutant), row.reason)
        end
        out << format("  ... and %d more\n", suspected.size - LIMIT) if suspected.size > LIMIT
        out << "\n"
      end

      def excess_block
        out = +"excess removable-verified: #{removable.size}\n"
        removable.first(LIMIT).each do |row|
          out << format("  %-10s %s  %s\n", row.kind, row.test, excess_detail(row))
        end
        out << format("  ... and %d more\n", removable.size - LIMIT) if removable.size > LIMIT

        unless refuted.empty?
          out << "\nexcess refuted (not removable): #{refuted.size}\n"
          refuted.first(LIMIT).each do |row|
            out << format("  %-10s %s  %s (%s)\n", row.kind, row.test, row.details, row.reason)
          end
        end
        out << "\n"
      end

      def uncertain_block
        out = +"uncertain: #{uncertain.size}\n"
        uncertain.first(LIMIT * 2).each do |row|
          out << format("  %-18s %s  %s%s\n", row.kind, row.subject, row.reason,
                        row.detail ? " (#{row.detail})" : "")
        end
        out << format("  ... and %d more\n", uncertain.size - (LIMIT * 2)) if uncertain.size > LIMIT * 2
        out << "\n"
      end

      def mismatch_block
        return "" if mismatches.empty?

        out = +"detector mismatch: #{mismatches.size}\n"
        mismatches.first(LIMIT).each do |row|
          out << format("  %s was predicted removable, deletion said %s (%s)\n",
                        row.test, row.reason, row.details)
        end
        out << "\n"
      end

      def excess_detail(row)
        case row.kind
        when :duplicate then "same #{row.kills} kills as #{row.by}; assertions #{row.assertions}"
        when :subsumed then "#{row.kills} kills, all also killed by #{row.by}; assertions #{row.assertions}"
        else
          "#{row.kills} kills; assertions #{row.assertions}#{row.broad_raise ? ", broad assert_raises" : ""}"
        end
      end

      def summary_line
        summary.map { |key, value| "#{key}=#{value}" }.join(" ")
      end

      def one_line(mutant, limit: 72)
        text = mutant.description.gsub(/\s+/, " ").strip
        text.length > limit ? "#{text[0, limit - 1]}..." : text
      end
    end

    # Builds the report from a finished campaign. It is deliberately separate from
    # Sabaku::Report: the gap report has its own JSON shape and the run report
    # keeps the shape users already parse.
    class Detector
      Candidate = Struct.new(:test, :kind, :kills, :tested, :by, keyword_init: true)

      def initialize(config:, results:, matrix:, runner:, coverage_map:, weak:, adapter:,
                     analyzer:, sources:, mutants:, assertions: {}, witness_mode: :search,
                     verify_mode: :all, max_witnesses: 25, max_deletions: 12,
                     started_at: nil)
        @config = config
        @results = results
        @matrix = matrix
        @runner = runner
        @coverage_map = coverage_map
        @weak = weak
        @adapter = adapter
        @analyzer = analyzer
        @sources = Array(sources)
        @by_path = @sources.to_h { |source| [source.rel_path, source] }
        @mutants = mutants
        @assertions = assertions || {}
        @witness_mode = witness_mode.to_sym
        @verify_mode = verify_mode.to_sym
        @max_witnesses = Integer(max_witnesses)
        @max_deletions = Integer(max_deletions)
        @broad_cache = {}
        @started_at = started_at || clock
      end

      def call
        missing = missing_entries
        excess = excess_entries
        uncertain = uncertain_entries(excess, missing)
        summary = summarize(missing, excess, uncertain)
        Report.new(score: score(@results), measured: @results.count(&:counted?).positive?,
                   mutants: @results.size, missing: missing,
                   excess: excess, uncertain: uncertain, summary: summary,
                   wall_ms: ((clock - @started_at) * 1000).round)
      end

      private

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def score(results)
        counts = results.group_by(&:status).transform_values(&:size)
        denominator = counts[:killed].to_i + counts[:survived].to_i + counts[:timeout].to_i
        denominator.zero? ? 0.0 : counts[:killed].to_f / denominator
      end

      def missing_entries
        fingers = 0
        rows = []
        @results.select { |result| result.survived? || result.uncovered? }.each do |result|
          fingers += 1
          witness = witness_for(result, fingers)
          witness = wrong_witness(witness) if witness && Faults.active?("wrong-witness")
          if witness.nil? && Faults.active?("ignore-branch")
            witness = Witness.new(kind: :fault, test: selected_for(result).first,
                                  input: "(fault: branch ignored)", original: "0", mutated: "1")
            verified = false
          else
            verified = !witness.nil? && !Faults.active?("wrong-witness")
          end
          next if result.uncovered? && witness.nil?

          rows << Missing.new(mutant: result.mutant, witness: witness,
                              reason: missing_reason(result), witness_verified: verified)
        end
        rows
      end

      def selected_for(result)
        Array(@runner.selections[result.mutant.id])
      end

      def witness_for(result, finger)
        return nil if @witness_mode == :off || finger > @max_witnesses

        source = @by_path[result.mutant.path]
        return nil if source.nil?

        WitnessFinder.new(mode: @witness_mode, adapter: @adapter, source: source,
                          mutant: result.mutant, selected: selected_for(result),
                          weak: @weak, timeout: @config.timeout).call
      end

      def wrong_witness(witness)
        Witness.new(kind: witness.kind, test: witness.test, input: witness.input,
                    original: witness.mutated, mutated: witness.original)
      end

      def missing_reason(result)
        return :uncovered_gap if result.uncovered?

        result.reason == :not_infected ? :equivalent_suspect : :no_witness
      end

      def excess_entries
        candidates = @matrix.verdicts.select do |verdict|
          %i[duplicate subsumed zero].include?(verdict.kind)
        end.map do |verdict|
          Candidate.new(test: verdict.test, kind: verdict.kind, kills: verdict.kills,
                        tested: verdict.tested, by: verdict.by)
        end
        candidates << dropped_killer_candidate if Faults.active?("drop-killer")
        candidates.compact.sort_by { |row| [kind_rank(row.kind), row.test] }
                  .each_with_index.map { |row, index| excess_for(row, index) }
      end

      def kind_rank(kind)
        { duplicate: 0, subsumed: 1, zero: 2 }[kind] || 3
      end

      # A detector that lost one test's kills would call that test zero-kill. The
      # fault picks the first kept test that actually killed something, so the
      # deletion verifier has a real kill to find and must refute the claim.
      def dropped_killer_candidate
        verdict = @matrix.verdicts.find { |row| row.kind == :kept && row.unique.positive? } ||
                  @matrix.verdicts.find { |row| row.kind == :kept && row.kills.positive? }
        return nil if verdict.nil?

        Candidate.new(test: verdict.test, kind: :zero, kills: 0, tested: verdict.tested, by: nil)
      end

      def excess_for(row, index)
        assertions = (@assertions[row.test] || 0).to_i
        broad = TestFacts.broad_raise?(@adapter, row.test, @broad_cache)
        risky = row.kind == :zero && (assertions.positive? || broad)
        prediction = risky ? :risky : :removable
        status, reason, details = verify(row, index, prediction)
        Excess.new(test: row.test, kind: row.kind, kills: row.kills, tested: row.tested,
                   by: row.by, assertions: assertions, broad_raise: broad,
                   prediction: prediction, verification: status, reason: reason, details: details)
      end

      def verify(row, index, prediction)
        return [:skipped, :not_verified, nil] if @verify_mode == :none
        return [:skipped, :not_verified, nil] if index >= @max_deletions
        return [:skipped, :not_verified, nil] if @verify_mode == :dangerous && prediction != :risky

        verifier = DeletionVerifier.new(config: @config, adapter: @adapter,
                                        coverage_map: @coverage_map, analyzer: @analyzer,
                                        mutants: @mutants, results: @results, weak: @weak)
        outcome = verifier.verify(row.test)
        [outcome.status, outcome.reason, outcome.details]
      rescue StandardError => e
        [:skipped, :error, "#{e.class}: #{e.message}"]
      end

      def uncertain_entries(excess, missing)
        rows = []
        demonstrated = missing.select(&:demonstrated?).map { |row| row.mutant.id }.to_set
        @results.select(&:uncovered?).each do |result|
          next if demonstrated.include?(result.mutant.id)

          rows << Uncertain.new(kind: :uncovered, subject: location(result.mutant),
                                reason: "no covering test", detail: result.mutant.operator)
        end
        @results.select { |result| %i[error skipped].include?(result.status) }.each do |result|
          rows << Uncertain.new(kind: :unmeasured, subject: location(result.mutant),
                                reason: result.status, detail: result.message)
        end
        @matrix.incomplete.each do |row|
          rows << Uncertain.new(kind: :incomplete, subject: row.mutant.id, reason: row.status,
                                detail: "#{row.tested.size} tests touched it")
        end
        excess.select { |row| row.refuted? && row.reason == :order_dependent }.each do |row|
          rows << Uncertain.new(kind: :order_dependent, subject: row.test,
                                reason: "deleting it changes the suite", detail: row.details)
        end
        @results.select(&:survived?).select do |result|
          result.reason == :not_infected && !demonstrated.include?(result.mutant.id)
        end.each do |result|
          rows << Uncertain.new(kind: :equivalent_suspect, subject: location(result.mutant),
                                reason: "no test saw a changed value",
                                detail: result.mutant.operator)
        end
        aridity = aridity_audit
        aridity[:samples].each do |sample|
          rows << Uncertain.new(kind: :aridity, subject: "#{sample[:path]}:#{sample[:line]}",
                                reason: "aridity pruned the site", detail: sample[:node])
        end
        rows << Uncertain.new(kind: :aridity_count, subject: "#{aridity[:count]} sites",
                              reason: "aridity pruned them", detail: "not missing tests") if
          aridity[:count].positive? && aridity[:samples].empty?
        rows
      end

      def location(mutant)
        "#{mutant.path}:#{mutant.line}"
      end

      def summarize(missing, excess, uncertain)
        {
          demonstrated: missing.count(&:demonstrated?),
          demonstrated_uncovered: missing.count do |row|
            row.demonstrated? && row.reason == :uncovered_gap
          end,
          suspected: missing.count { |row| !row.demonstrated? },
          witness_verification_failures: missing.count do |row|
            row.demonstrated? && !row.witness_verified
          end,
          removable_verified: excess.count(&:verified?),
          removable_refuted: excess.count(&:refuted?),
          removable_skipped: excess.count { |row| row.verification == :skipped },
          mismatches: excess.count do |row|
            row.refuted? && row.reason != :order_dependent
          end,
          uncertain: uncertain.size,
          uncovered: @results.count(&:uncovered?),
          errors: @results.count { |result| result.status == :error },
          aridity: aridity_audit[:count],
          incomplete: @matrix.incomplete.size
        }
      end

      def aridity_audit
        @aridity_audit ||= AridityAudit.new(@sources, @config).call
      end
    end
  end
end
