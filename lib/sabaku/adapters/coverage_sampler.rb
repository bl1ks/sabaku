# frozen_string_literal: true

require "tempfile"

require_relative "../boot"
require_relative "../coverage_map"
require_relative "../test_selection"
require_relative "../source"
require_relative "../weak"

module Sabaku
  module Adapters
    # Runs every test once with Ruby's stdlib Coverage enabled and records which
    # mutated source lines each test executed.
    #
    # Correctness notes (this feeds test selection, so they matter):
    #
    #   * Coverage must be started *before* `adapter.preload!`, because Ruby
    #     instruments files when they are loaded. The sampler owns that order.
    #   * `Coverage.peek_result` does not reset counters, so each test is
    #     measured as a delta against the snapshot taken immediately before it.
    #     A line hit by two tests therefore records both tests.
    #   * Only files handed in as `sources` are recorded, keyed by the source's
    #     repo-relative path so `CoverageMap#tests_for(mutant.path, ...)` lines
    #     up with `Mutant#path`.
    class CoverageSampler
      # What the probe pass learned, or nil when probes were off or none could run.
      attr_reader :weak_report, :probe_failures

      def initialize(config, adapter, sources, mutants: nil)
        @config = config
        @adapter = adapter
        @sources = Array(sources)
        @mutants = mutants.nil? ? nil : Array(mutants)
        @weak_enabled = !config.respond_to?(:weak) || config.weak
        @weak_report = nil
        @probe_failures = []
      end

      # -> CoverageMap
      def call
        require "coverage"
        Boot.env(@config)

        targets = target_files
        @wanted_lines = @mutants && wanted_lines
        started_here = false
        unless ::Coverage.running?
          if @adapter.respond_to?(:preloaded?) && @adapter.preloaded?
            raise Sabaku::Error,
                  "coverage must be started before the adapter preloads the project; " \
                  "create the adapter, then sample, then run"
          end

          ::Coverage.start(lines: true)
          started_here = true
        end

        # The application has to boot under coverage, or its files are compiled
        # before counters exist and report no hits. `--require` is the seam.
        Boot.require_paths(@config)
        @adapter.preload!
        Boot.fire(@config, :after_boot)
        # In an embedded process the project may already have required the
        # mutated files before we started Coverage; Ruby only instruments files
        # when they are compiled, so those files would silently report no hits.
        # Reload exactly those targets now, while Coverage is on.
        ensure_targets_instrumented!(targets)
        previous = snapshot
        map = CoverageMap.empty

        failures = []
        @adapter.test_ids.each do |test_id|
          outcome = begin
            @adapter.run([test_id])
          rescue StandardError => e
            MinitestAdapter::Outcome.new(ok: false, failed_id: test_id, error: e)
          end
          # A failing test still has valid coverage; keep sampling so the report
          # can name every test that has to be fixed.
          failures << [test_id, outcome] unless outcome.ok?
          current = snapshot
          hits = diff_hits(previous, current, targets)
          map.record(test_id, hits) unless hits.empty?
          previous = current
        end

        verify_baseline!(failures)
        @weak_report = collect_weak(map)
        map
      ensure
        ::Coverage.result if started_here && ::Coverage.running?
      end

      private

      def collect_weak(map)
        @probe_failures = []
        return nil unless @weak_enabled && @mutants && Process.respond_to?(:fork)
        # A fresh process applies the mutant on first load, not a reload.
        return nil if @config.respond_to?(:isolation) && @config.isolation.to_sym != :fork
        return nil if other_live_threads?

        # Runner owns these hooks and their order. A separate probe child cannot
        # safely use resources that require that setup, such as DB connections.
        hooks = Boot.setup_for(@config)&.hooks
        return nil if hooks && %i[before_fork child_start before_test_run].any? { |event| !hooks.fetch(event).empty? }

        seen = {}
        infected = {}
        weak_cohorts(map).each do |(source, ids), mutants|
          evaluations, infections, failure = collect_weak_in_child(source, mutants, ids)
          @probe_failures << "#{source.rel_path}: #{failure}" if failure
          next unless evaluations

          seen.merge!(evaluations)
          infected.merge!(infections)
        end
        Weak::Report.new(seen: seen, infected: infected) unless seen.empty?
      end

      # Match a strong run: reload only its target file and run the same ordered
      # tests. Unrelated reloads or tests can change the values a probe sees.
      def weak_cohorts(map)
        selection = TestSelection.new(map)
        by_path = @sources.to_h { |source| [source.rel_path, source] }
        cohorts = {}
        Weak.eligible(@mutants).each do |mutant|
          source = by_path[mutant.path]
          next unless source

          ids = selection.tests_for(mutant, source)
          next if ids.empty?

          (cohorts[[source, ids]] ||= []) << mutant
        end
        cohorts
      end

      def other_live_threads?
        Thread.list.any? { |thread| thread != Thread.current && thread.alive? }
      end

      def collect_weak_in_child(source, mutants, ids)
        Tempfile.create("sabaku-weak") do |result|
          # Other Ruby threads do not survive fork. A test that waits for one
          # can block in the child even if it passed baseline in the parent.
          return [] if other_live_threads?

          pid = Process.fork do
            lead_own_group
            written = false
            begin
              Marshal.dump(run_probes(source, mutants, ids), result)
              result.flush
              written = true
            ensure
              exit!(written ? 0 : 1)
            end
          end
          status = wait_for_probe(pid)
          return [nil, nil, "weak probe exceeded #{@config.timeout}s deadline"] unless status

          pid = nil
          return [nil, nil, "weak probe child failed (#{status})"] unless status.success?

          result.rewind
          Marshal.load(result, freeze: true)
        ensure
          stop_probe(pid) if pid
        end
      rescue StandardError, NotImplementedError => e
        [nil, nil, "weak probe child (#{e.class}: #{e.message})"]
      end

      def wait_for_probe(pid)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @config.timeout
        loop do
          finished = Process.wait2(pid, Process::WNOHANG)
          return finished.last if finished

          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return nil if remaining <= 0

          sleep([remaining, 0.01].min)
        end
      end

      # A probe runs the suite's own test, and a test may start processes. The
      # child leads a new process group so the deadline takes those with it, the
      # way the runner does for its mutant children.
      def lead_own_group
        Process.setpgid(0, 0)
      rescue SystemCallError, NotImplementedError
        nil
      end

      def stop_probe(pid)
        return if Process.waitpid(pid, Process::WNOHANG)

        kill_probe(pid)
        Process.waitpid(pid)
      rescue Errno::ECHILD
        # An interrupt may arrive after wait2 reaped the child.
      end

      def kill_probe(pid)
        begin
          Process.kill(:KILL, -pid)
        rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
          nil
        end
        begin
          Process.kill(:KILL, pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end

      def run_probes(source, mutants, ids)
        root = (@adapter.respond_to?(:root) && @adapter.root) || Dir.pwd
        absolute = File.expand_path(source.rel_path, root)
        return [] unless File.file?(absolute) && loaded_feature?(absolute)

        instrumented = Weak.instrument(source, mutants)
        return [] unless instrumented

        Weak.reset!
        begin
          quietly { TOPLEVEL_BINDING.eval(instrumented.first, absolute, 1) }
        rescue StandardError, ScriptError => e
          return [nil, nil, "#{e.class}: #{e.message}"]
        end

        ids.each do |test_id|
          Weak.test_id = test_id
          outcome = @adapter.run([test_id])
          next if outcome.ok?

          detail = outcome.error ? "#{outcome.error.class}: #{outcome.error.message}" : "assertion failed"
          return [nil, nil, "#{test_id} (#{detail})"]
        end
        [Weak.evaluations, Weak.infections]
      end

      # The neutral mutation, without a second suite run: the coverage pass has
      # already executed every test once. A test that fails with no mutation
      # applied kills every mutant it covers, so the score would be a lie.
      def verify_baseline!(failures)
        return if failures.empty?
        return unless @config.respond_to?(:baseline) && @config.baseline

        total = @adapter.test_ids.size
        shown = failures.first(10).map do |test_id, outcome|
          detail = outcome.error ? "#{outcome.error.class}: #{outcome.error.message}" : "assertion failed"
          "#{test_id} (#{detail})"
        end
        more = failures.size > shown.size ? " and #{failures.size - shown.size} more" : ""
        raise BaselineError,
              "#{failures.size} of #{total} tests fail with no mutation applied: " \
              "#{shown.join(", ")}#{more}. Every mutant those tests cover would be reported " \
              "as killed. Fix the suite, or pass --no-baseline to score it anyway."
      end

      # absolute path => repo-relative path from the Source objects.
      def target_files
        root = (@adapter.respond_to?(:root) && @adapter.root) || Dir.pwd
        targets = {}
        @sources.each do |source|
          path = if source.respond_to?(:path)
                   source.path.to_s
                 elsif source.respond_to?(:rel_path)
                   source.rel_path.to_s
                 else
                   source.to_s
                 end
          next if path.empty?

          relative = path.sub(%r{\A\./}, "")
          absolute = File.expand_path(relative, root)
          targets[absolute] = relative
          begin
            real = File.realpath(absolute)
            targets[real] = relative if real != absolute
          rescue StandardError
            nil
          end
        end
        targets
      end

      # The lines the runner can ask about: every mutant's own span plus the
      # statement span it falls back to when line coverage is coarse. Recording
      # only these lines keeps every selection query identical while skipping
      # the rest of each source.
      def wanted_lines
        by_path = @sources.to_h { |source| [source.rel_path, source] }
        spans = {}
        wanted = @sources.to_h { |source| [source.rel_path, {}] }
        @mutants.each do |mutant|
          source = by_path[mutant.path]
          next unless source

          lines = wanted[mutant.path]
          add_lines(lines, source.line_of(mutant.start_offset), source.line_of(mutant.end_offset - 1))
          span = (spans[mutant.path] ||= Source.statement_spans(source.ast))[
            [mutant.start_offset, mutant.end_offset]
          ]
          next unless span

          add_lines(lines, source.line_of(span[0]), source.line_of(span[1] - 1))
        end
        wanted.transform_values { |lines| lines.keys.sort }
      end

      def add_lines(lines, first, last)
        (first..last).each { |line| lines[line - 1] = true }
      end

      def snapshot
        raw = ::Coverage.peek_result
        result = {}
        raw.each do |file, data|
          lines = if data.is_a?(Hash)
                    data[:lines] || data["lines"]
                  else
                    data
                  end
          result[coverage_path(file)] = lines if lines
        end
        result
      end

      # Ruby keys coverage by the string a file was loaded with: an absolute path
      # for `require`, the literal argument for `load "lib/x.rb"`. Targets are
      # absolute, so a relatively loaded file would match nothing and every hit on
      # it would be dropped, reporting its lines as covered by no test.
      def coverage_path(file)
        root = (@adapter.respond_to?(:root) && @adapter.root) || Dir.pwd
        File.expand_path(file, root)
      end

      # A target that was loaded before Coverage.start has no counters at all
      # (it is absent from peek_result). Re-load it under coverage once. This
      # only applies to files already in $LOADED_FEATURES: a source the tests
      # never load must stay unloaded (its mutants are legitimately uncovered,
      # and loading it here could run side effects).
      def ensure_targets_instrumented!(targets)
        current = snapshot
        reloaded = {}
        targets.each do |absolute, relative|
          next if current.key?(absolute)
          next if reloaded[relative]
          next unless File.file?(absolute)
          next unless loaded_feature?(absolute)

          begin
            quietly { load absolute }
            reloaded[relative] = true
          rescue StandardError, ScriptError => e
            raise Sabaku::Error,
                  "failed to reload #{relative} for coverage: #{e.class}: #{e.message}"
          end
        end
      end

      def loaded_feature?(absolute)
        return true if $LOADED_FEATURES.include?(absolute)

        begin
          $LOADED_FEATURES.include?(File.realpath(absolute))
        rescue SystemCallError
          false
        end
      end

      def quietly
        previous = $VERBOSE
        $VERBOSE = nil
        yield
      ensure
        $VERBOSE = previous
      end

      def diff_hits(before, after, targets)
        hits = {}
        after.each do |file, lines|
          relative = targets[file]
          next unless relative

          previous = before[file]
          indices = @wanted_lines && @wanted_lines[relative]
          fresh = changed_lines(lines, previous, indices)
          hits[relative] = fresh unless fresh.empty?
        end
        hits
      end

      def changed_lines(lines, previous, indices)
        fresh = []
        (indices || lines.each_index).each do |index|
          count = lines[index]
          next unless count.is_a?(Integer) && count.positive?

          old = previous && previous[index]
          next if old.is_a?(Integer) && old >= count

          fresh << index + 1
        end
        fresh
      end
    end
  end
end
