# frozen_string_literal: true

require "prism"
require "set"

require_relative "../coverage_map"
require_relative "../kill_matrix"
require_relative "../runner"

module Sabaku
  module Gap
    # The adapter with one test removed. It inherits the preloaded suite, so a
    # deletion pass costs a campaign, not a second boot. `test_ids` is the only
    # surface that changes; run and sweep still use the parent's classes.
    class FilteredAdapter
      def initialize(adapter, excluded)
        @adapter = adapter
        @excluded = Array(excluded).map(&:to_s).to_set
      end

      def preload! = @adapter.preload!
      def preloaded? = @adapter.preloaded?
      def root = @adapter.root
      def test_files = @adapter.test_files
      def test_location(id) = @adapter.test_location(id)
      def test_ids = @adapter.test_ids.reject { |id| @excluded.include?(id.to_s) }
      def run(ids) = @adapter.run(ids)
      def sweep(ids) = @adapter.sweep(ids)
    end

    # Runs the filtered suite with no mutation in a child, so a test that is only
    # passing because another test ran first is named as order dependent before
    # the deletion campaign spends a single mutant.
    module SuiteProbe
      def self.run(adapter, ids, timeout: 60.0)
        return { ok: true, failed_id: nil, error: nil } if Array(ids).empty?
        return { ok: false, failed_id: nil, error: "fork is unavailable" } unless Process.respond_to?(:fork)

        reader, writer = IO.pipe
        pid = fork do
          reader.close
          lead_own_group
          outcome = adapter.run(ids)
          Marshal.dump({ ok: outcome.ok, failed_id: outcome.failed_id,
                         error: outcome.error&.message }, writer)
          writer.close
          exit!(0)
        end
        writer.close

        payload = if IO.select([reader], nil, nil, timeout)
                    Marshal.load(reader)
                  else
                    { ok: false, failed_id: nil, error: "suite probe exceeded #{timeout}s" }
                  end
        payload
      rescue EOFError, ArgumentError, TypeError => e
        { ok: false, failed_id: nil, error: "#{e.class}: #{e.message}" }
      ensure
        kill_group(pid) if defined?(pid) && pid
        reap(pid) if defined?(pid) && pid
        close_quietly(reader)
      end

      def self.lead_own_group
        Process.setpgid(0, 0)
      rescue SystemCallError, NotImplementedError
        nil
      end

      def self.kill_group(pid)
        Process.kill(:KILL, -pid)
      rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
        nil
      ensure
        begin
          Process.kill(:KILL, pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end

      def self.reap(pid)
        Process.waitpid(pid)
      rescue Errno::ECHILD
        nil
      end

      def self.close_quietly(io)
        io.close if io && !io.closed?
      rescue IOError
        nil
      end
    end

    # Deletes one test and reruns the same campaign. The prediction is only
    # accepted when the score and every remaining test's kill set are byte-for-
    # byte the same. An order-dependent test is refuted as such, not called
    # removable.
    class DeletionVerifier
      Outcome = Data.define(:status, :reason, :details) do
        def verified? = status == :verified
        def refuted? = status == :refuted
      end

      def initialize(config:, adapter:, coverage_map:, analyzer:, mutants:, results:, weak: nil)
        @config = config
        @adapter = adapter
        @coverage_map = coverage_map
        @analyzer = analyzer
        @mutants = mutants
        @results = results
        @weak = weak
      end

      def verify(test_id)
        test = test_id.to_s
        unless Process.respond_to?(:fork)
          return Outcome.new(status: :skipped, reason: :unsupported,
                             details: "deletion verification needs fork")
        end

        filtered_adapter = FilteredAdapter.new(@adapter, [test])
        filtered_map = without_test(test)
        ids = filtered_adapter.test_ids

        baseline = SuiteProbe.run(@adapter, ids, timeout: baseline_timeout)
        unless baseline[:ok]
          return Outcome.new(
            status: :refuted, reason: :order_dependent,
            details: "the suite fails without #{test}" \
                     "#{baseline[:failed_id] ? " (#{baseline[:failed_id]})" : ""}"
          )
        end

        config = @config.with(kill_matrix: true, report: :quiet, output: nil, fail_fast: false)
        runner = Runner.new(config, analyzer: @analyzer, adapter: filtered_adapter,
                            coverage_map: filtered_map, weak: @weak)
        results = runner.call(@mutants)

        compare(results, test)
      rescue BaselineError => e
        Outcome.new(status: :refuted, reason: :order_dependent, details: e.message)
      rescue StandardError => e
        Outcome.new(status: :skipped, reason: :error, details: "#{e.class}: #{e.message}")
      end

      private

      def baseline_timeout
        [60.0, Float(@config.timeout) * 2].max
      end

      def without_test(test)
        hash = @coverage_map.to_h
        hash["tests"].delete(test)
        CoverageMap.from_h(hash)
      end

      def compare(results, deleted)
        old_score = score(@results)
        new_score = score(results)
        unless (old_score - new_score).abs < 1e-9
          return refuted(:score_changed,
                         "score moved #{format('%.1f', old_score * 100)} -> " \
                         "#{format('%.1f', new_score * 100)}")
        end

        old_statuses = statuses(@results)
        new_statuses = statuses(results)
        moved = old_statuses.keys.select do |id|
          counted?(old_statuses[id]) && old_statuses[id] != new_statuses[id]
        end
        unless moved.empty?
          id = moved.first
          return refuted(:status_changed, "#{id} moved #{old_statuses[id]} -> #{new_statuses[id].inspect}")
        end

        old_kills = kill_sets(@results)
        new_kills = kill_sets(results)
        old_kills.delete(deleted)
        changed = old_kills.keys.find { |test| old_kills[test] != new_kills[test] }
        return refuted(:kill_set_changed, "the kill set of #{changed} changed") if changed

        Outcome.new(status: :verified, reason: nil,
                    details: "score #{format('%.1f', old_score * 100)} unchanged; " \
                             "#{old_kills.size} remaining kill sets unchanged")
      end

      def refuted(reason, details)
        Outcome.new(status: :refuted, reason: reason, details: details)
      end

      def score(results)
        counts = results.group_by(&:status).transform_values(&:size)
        denominator = counts[:killed].to_i + counts[:survived].to_i + counts[:timeout].to_i
        denominator.zero? ? 0.0 : counts[:killed].to_f / denominator
      end

      def statuses(results)
        results.to_h { |result| [result.mutant.id, result.status] }
      end

      def counted?(status)
        %i[killed survived timeout].include?(status)
      end

      # {test id => Set[mutant id]}. Only complete rows are evidence; a survivor's
      # row has no killers and contributes nothing.
      def kill_sets(results)
        sets = Hash.new { |hash, key| hash[key] = Set.new }
        results.each do |result|
          next unless result.kills

          result.kills.killers.each { |test| sets[test] << result.mutant.id }
        end
        sets
      end
    end

    # Facts about a test method that the raw kill row cannot carry. Assertions
    # make a zero-kill test cheap to classify; a broad assert_raises is a reason
    # to keep it even when it kills no mutant.
    module TestFacts
      ASSERT_RAISES = %i[assert_raises assert_raises_message must_raise].freeze

      def self.broad_raise?(adapter, test_id, cache = {})
        key = test_id.to_s
        return cache[key] if cache.key?(key)

        cache[key] = compute_broad_raise(adapter, key)
      end

      def self.compute_broad_raise(adapter, test_id)
        location = adapter.respond_to?(:test_location) ? adapter.test_location(test_id) : nil
        return false if location.nil?

        path, line = location
        return false unless File.file?(path)

        ast = Prism.parse(File.read(path)).value
        definition = find_definition(ast, line)
        return false if definition.nil?

        stack = [definition]
        until stack.empty?
          node = stack.pop
          if node.is_a?(Prism::CallNode) && ASSERT_RAISES.include?(node.name)
            arguments = node.arguments ? node.arguments.arguments : []
            return true if arguments.length < 2
          end
          stack.concat(node.compact_child_nodes)
        end
        false
      rescue StandardError
        false
      end

      def self.find_definition(node, line)
        stack = [node]
        until stack.empty?
          current = stack.pop
          if current.is_a?(Prism::DefNode) && current.location.start_line == line
            return current
          end
          stack.concat(current.compact_child_nodes)
        end
        nil
      end
    end
  end
end
