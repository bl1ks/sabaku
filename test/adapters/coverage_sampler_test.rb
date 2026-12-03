# frozen_string_literal: true

require "tempfile"

require_relative "../test_helper"
require_relative "support/adapter_test_helpers"

class CoverageSamplerTest < Minitest::Test
  include AdapterTestHelpers

  SHIPPING_TEST = "PricingTest#test_shipping_under_threshold"

  def setup
    # Our test harness starts workers even for serial tests. A standalone
    # campaign runs the adapter without that autorun thread pool.
    Minitest.parallel_executor.shutdown
  end

  def teardown
    Minitest.parallel_executor.start
  end

  def test_a_timed_out_weak_probe_is_reaped_without_evidence
    sampler_class = Class.new(Sabaku::Adapters::CoverageSampler) do
      private

      def run_probes(*)
        sleep 10
      end
    end
    sampler = sampler_class.new(config_for(timeout: 0.05), nil, [])

    result = sampler.send(:run_probe_pool, [[probe_source, [], []]]).first

    assert_equal ["lib/probe.rb", nil, nil, "weak probe exceeded 0.05s deadline"], result.deconstruct
    pid = $?.pid
    assert_equal Signal.list.fetch("KILL"), $?.termsig
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  end

  # A killed process stays visible as a zombie until its parent reaps it, and the
  # orphan is reaped by whatever init this container has.
  def process_state(pid)
    File.read("/proc/#{pid}/stat").split(") ").last.split(" ").first
  rescue Errno::ENOENT
    "gone"
  end

  # A test can start its own processes. The probe child leads its own process
  # group so the deadline takes those processes with it; the runner does the same
  # for its children, and a leftover from a timed-out probe would hold ports and
  # database locks past the campaign.
  def test_a_timed_out_probe_takes_the_processes_its_test_started_with_it
    pid_file = File.join(Dir.tmpdir, "sabaku-probe-group-#{Process.pid}-#{rand(1_000_000)}")
    grandchild = nil
    sampler_class = Class.new(Sabaku::Adapters::CoverageSampler) do
      define_method(:run_probes) do |*|
        child = Process.spawn("sleep", "30")
        File.write(pid_file, child.to_s)
        sleep 10
      end
    end
    sampler = sampler_class.new(config_for(timeout: 0.3), nil, [])

    result = sampler.send(:run_probe_pool, [[probe_source, [], []]]).first

    assert_equal ["lib/probe.rb", nil, nil, "weak probe exceeded 0.3s deadline"], result.deconstruct
    grandchild = Integer(File.read(pid_file))
    state = process_state(grandchild)
    # A killed process is a zombie until something reaps it; when the container's
    # init does that first, /proc is already gone. Both mean the signal reached it.
    refute_includes %w[R S D], state,
                    "the process the probe test started outlived the deadline"
  ensure
    File.unlink(pid_file) if pid_file && File.exist?(pid_file)
    begin
      Process.kill(:KILL, grandchild) if grandchild
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end
    begin
      # The orphan is reparented to this process when it is PID 1 in the
      # container; reaping it here keeps the zombie out of later tests.
      Process.waitpid(grandchild) if grandchild
    rescue Errno::ECHILD
      nil
    end
  end

  # `--require` is documented as applied after Coverage.start and before the
  # tests, and that seam is the only way to load a file the suite's own loader
  # cannot reach. Only the process-isolation child read it.
  def test_a_configured_require_is_applied_before_the_suite_loads
    Dir.mktmpdir("sabaku-require") do |root|
      FileUtils.mkdir_p(File.join(root, "lib"))
      FileUtils.mkdir_p(File.join(root, "test"))
      File.write(File.join(root, "boot_seam.rb"), "BOOTED_SEAM = :loaded\n")
      File.write(File.join(root, "lib", "seam.rb"), "def seam_value\n  BOOTED_SEAM\nend\n")
      File.write(File.join(root, "test", "seam_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "seam"

        class SeamTest < Minitest::Test
          def test_value
            assert_equal :loaded, seam_value
          end
        end
      RUBY

      Dir.chdir(root) do
        config = config_for(requires: [File.join(root, "boot_seam.rb")])
        source = Sabaku::Source.new("lib/seam.rb", File.read("lib/seam.rb"))
        adapter = Sabaku::Adapters::MinitestAdapter.new
        map = Sabaku::Adapters::CoverageSampler.new(config, adapter, [source]).call

        assert_includes map.tests_for("lib/seam.rb", 2), "SeamTest#test_value"
      end
    end
  end

  # Ruby keys coverage by the string the file was loaded with, so a suite that
  # does `load "lib/pricing.rb"` reports that literal path while the sampler keys
  # targets by absolute path. Every hit was dropped and the report said no test
  # covered the line.
  def test_a_file_loaded_by_a_relative_path_still_records_its_hits
    Dir.mktmpdir("sabaku-relative-load") do |root|
      FileUtils.mkdir_p(File.join(root, "lib"))
      FileUtils.mkdir_p(File.join(root, "test"))
      File.write(File.join(root, "lib", "pricing.rb"), "def price\n  40 + 2\nend\n")
      File.write(File.join(root, "test", "pricing_test.rb"), <<~RUBY)
        require "minitest/autorun"
        load "lib/pricing.rb"

        class RelativeLoadTest < Minitest::Test
          def test_price
            assert_equal 42, price
          end
        end
      RUBY

      Dir.chdir(root) do
        source = Sabaku::Source.new("lib/pricing.rb", File.read("lib/pricing.rb"))
        adapter = Sabaku::Adapters::MinitestAdapter.new
        map = Sabaku::Adapters::CoverageSampler.new(config_for, adapter, [source]).call

        assert_includes map.tests_for("lib/pricing.rb", 2), "RelativeLoadTest#test_price"
      end
    end
  end

  def test_shipping_test_covers_shipping_lines_and_not_unrelated_ones
    in_project("minitest_calc") do
      source = Sabaku::Source.new("lib/pricing.rb", File.read("lib/pricing.rb"))
      adapter = Sabaku::Adapters::MinitestAdapter.new
      map = Sabaku::Adapters::CoverageSampler.new(config_for, adapter, [source]).call

      # Both tests that call Pricing#shipping must be recorded on the lines of
      # the method body...
      assert_includes map.tests_for("lib/pricing.rb", 37), SHIPPING_TEST
      assert_includes map.tests_for("lib/pricing.rb", 39), SHIPPING_TEST
      assert_includes map.tests_for("lib/pricing.rb", 37), "PricingTest#test_total"
      assert_includes map.tests_for("lib/pricing.rb", 39), "PricingTest#test_total"

      # ...and the shipping test must not be credited with lines it never ran:
      # the tax expression and the bulk-discount tier.
      refute_includes map.tests_for("lib/pricing.rb", 33), SHIPPING_TEST
      refute_includes map.tests_for("lib/pricing.rb", 24), SHIPPING_TEST
      assert_includes map.tests_for("lib/pricing.rb", 33), "PricingTest#test_tax"
      assert_includes map.tests_for("lib/pricing.rb", 24), "PricingTest#test_discount_for_bulk_order"

      # Keys stay repo-relative so they line up with Mutant#path and the cache.
      paths = map.to_h.fetch("tests").values.flat_map(&:keys).uniq
      assert_equal ["lib/pricing.rb"], paths
      refute_includes map.test_ids, SHIPPING_TEST + "_not_a_test"
    end
  end

  # Selection only ever asks about a mutant's own span or the statement span it
  # falls back to. Recording just those lines must not change any answer.
  def test_mutant_scope_keeps_every_selection_query_identical
    in_project("minitest_calc") do
      source = Sabaku::Source.new("lib/pricing.rb", File.read("lib/pricing.rb"))
      config = config_for
      mutants = Sabaku::Analyzer.new([source], config).mutants

      full = Sabaku::Adapters::CoverageSampler.new(
        config, Sabaku::Adapters::MinitestAdapter.new, [source]
      ).call
      scoped = Sabaku::Adapters::CoverageSampler.new(
        config, Sabaku::Adapters::MinitestAdapter.new, [source], mutants: mutants
      ).call

      mutants.each do |mutant|
        last = source.line_of(mutant.end_offset - 1)
        assert_equal full.tests_for_span(mutant.path, mutant.line, last),
                     scoped.tests_for_span(mutant.path, mutant.line, last),
                     "selection changed for #{mutant.path}:#{mutant.line}"
      end
    end
  end

  # The weak pass runs after the coverage pass, so both answers come from one call.
  def test_the_weak_pass_answers_covered_mutants
    in_project("minitest_calc") do
      source = Sabaku::Source.new("lib/pricing.rb", File.read("lib/pricing.rb"))
      config = config_for
      mutants = Sabaku::Analyzer.new([source], config).mutants
      sampler = Sabaku::Adapters::CoverageSampler.new(
        config, Sabaku::Adapters::MinitestAdapter.new, [source], mutants: mutants
      )
      map = sampler.call
      weak = sampler.weak_report

      refute_nil weak
      assert_empty sampler.probe_failures
      answered = mutants.each_with_object([]) do |mutant, out|
        next unless mutant.weak

        selected = map.tests_for_span(mutant.path, mutant.line,
                                      source.line_of(mutant.end_offset - 1))
        next if selected.empty?

        out << weak.decision(mutant, selected)
      end
      refute_empty answered
      assert(answered.any? { |verdict| verdict != :unknown },
             "the probe should decide at least one covered mutant: #{answered.inspect}")
    end
  end

  def test_weak_probe_reload_leaves_the_parent_project_intact
    in_weak_reload_project do
      source = Sabaku::Source.new("lib/reload_rate.rb", File.read("lib/reload_rate.rb"))
      config = config_for
      mutant = Sabaku::Analyzer.new([source], config).mutants.find do |candidate|
        candidate.original == "quantity * unit" && candidate.replacement == "quantity % unit"
      end
      refute_nil mutant
      adapter = Sabaku::Adapters::MinitestAdapter.new
      sampler = Sabaku::Adapters::CoverageSampler.new(config, adapter, [source], mutants: [mutant])

      sampler.call

      assert adapter.run(["ReloadRateTest#test_shipping_subscription"]).ok?,
             "reloading the probed library must not register a second shipping subscription in the parent"
      assert_equal :infected, sampler.weak_report&.decision(mutant, ["ReloadRateTest#test_scaled"])
    end
  end

  def test_weak_probes_do_not_reload_another_mutants_file
    in_weak_reload_project do
      sources = %w[lib/reload_rate.rb lib/reload_depot.rb].map { |path| Sabaku::Source.new(path, File.read(path)) }
      config = config_for(per_line: :all)
      mutants = Sabaku::Analyzer.new(sources, config).mutants.select do |candidate|
        candidate.original == "quantity + 2" && candidate.replacement == "quantity * 2"
      end
      rate, depot = sources.map { |source| mutants.find { |mutant| mutant.path == source.rel_path } }
      refute_nil rate
      refute_nil depot
      adapter = Sabaku::Adapters::MinitestAdapter.new
      sampler = Sabaku::Adapters::CoverageSampler.new(config, adapter, sources, mutants: [rate, depot])
      map = sampler.call

      results = run_sampled_mutants(config, adapter, sampler, map, [rate, depot])

      assert_equal [:killed, :survived], results.map(&:status)
      assert_equal :not_infected, results.last.reason, "the other file should still supply weak evidence"
      assert_empty sampler.probe_failures
    end
  end

  def test_a_weak_probe_does_not_run_tests_selected_only_for_another_mutant
    in_weak_reload_project do
      source = Sabaku::Source.new("lib/reload_rate.rb", File.read("lib/reload_rate.rb"))
      config = config_for(per_line: :all)
      mutants = Sabaku::Analyzer.new([source], config).mutants
      total = mutants.find { |mutant| mutant.replacement == "seeded_quantity * 2" }
      scaled = mutants.find { |mutant| mutant.replacement == "quantity % unit" }
      refute_nil total
      refute_nil scaled
      adapter = Sabaku::Adapters::MinitestAdapter.new
      sampler = Sabaku::Adapters::CoverageSampler.new(config, adapter, [source], mutants: [total, scaled])
      map = sampler.call

      assert_equal [:killed, :killed], run_sampled_mutants(config, adapter, sampler, map, [total, scaled]).map(&:status)
      assert_empty sampler.probe_failures
    end
  end

  def test_process_isolation_ignores_weak_evidence_from_reloading
    in_weak_reload_project do
      source = Sabaku::Source.new("lib/reload_depot.rb", File.read("lib/reload_depot.rb"))
      config = config_for(isolation: :process, per_line: :all)
      mutant = Sabaku::Analyzer.new([source], config).mutants.find do |candidate|
        candidate.original == "quantity + 2" && candidate.replacement == "quantity * 2"
      end
      refute_nil mutant
      adapter = Sabaku::Adapters::MinitestAdapter.new
      sampler = Sabaku::Adapters::CoverageSampler.new(config, adapter, [source], mutants: [mutant])
      map = sampler.call

      result = run_sampled_mutants(config, adapter, sampler, map, [mutant]).first

      assert_equal :killed, result.status
      assert_nil sampler.weak_report
    end
  end

  def test_the_weak_pass_defers_when_boot_leaves_a_live_thread
    in_project("minitest_calc") do
      stop = Queue.new
      worker = nil
      setup = Sabaku.setup
      setup.after_boot { worker = Thread.new { stop.pop } }
      source = Sabaku::Source.new("lib/pricing.rb", File.read("lib/pricing.rb"))
      config = config_for(setup: setup)
      mutants = Sabaku::Analyzer.new([source], config).mutants
      sampler = Sabaku::Adapters::CoverageSampler.new(
        config, Sabaku::Adapters::MinitestAdapter.new, [source], mutants: mutants
      )

      map = sampler.call

      assert_includes map.tests_for("lib/pricing.rb", 39), SHIPPING_TEST
      assert_nil sampler.weak_report, "a probe child cannot use the boot thread"
      assert_empty sampler.probe_failures
    ensure
      stop << true
      worker&.join
    end
  end

  def test_a_failed_probe_test_cannot_count_as_evidence_of_survival
    in_weak_reload_project do
      sources = %w[lib/reload_rate.rb lib/reload_depot.rb].map { |path| Sabaku::Source.new(path, File.read(path)) }
      config = config_for(per_line: :all)
      mutants = Sabaku::Analyzer.new(sources, config).mutants
      failed = mutants.find { |mutant| mutant.replacement == "quantity % reserve" }
      depot = mutants.find do |mutant|
        mutant.path == "lib/reload_depot.rb" && mutant.replacement == "quantity * 2"
      end
      refute_nil failed
      refute_nil depot
      adapter = Sabaku::Adapters::MinitestAdapter.new
      sampler = Sabaku::Adapters::CoverageSampler.new(config, adapter, sources, mutants: [failed, depot])
      test_id = "ReloadRateTest#test_shipping_subscription"

      map = sampler.call

      assert_includes map.tests_for(failed.path, failed.line), test_id
      assert_equal :unknown, sampler.weak_report.decision(failed, [test_id]),
                   "a test failing only in the probe child cannot rule out a strong kill"
      assert_equal :not_infected, sampler.weak_report.decision(depot, ["ReloadRateTest#test_depot_total"])
      assert_equal ["#{failed.path}: #{test_id} (assertion failed)"], sampler.probe_failures
      assert adapter.run([test_id]).ok?
    end
  end

  def test_the_weak_pass_defers_to_strong_runs_when_runner_hooks_are_required
    in_project("minitest_calc") do
      source = Sabaku::Source.new("lib/pricing.rb", File.read("lib/pricing.rb"))

      %i[before_fork child_start before_test_run].each do |event|
        setup = Sabaku.setup
        setup.public_send(event) { raise "#{event} belongs to the runner" }
        config = config_for(setup: setup)
        mutants = Sabaku::Analyzer.new([source], config).mutants
        sampler = Sabaku::Adapters::CoverageSampler.new(
          config, Sabaku::Adapters::MinitestAdapter.new, [source], mutants: mutants
        )

        map = sampler.call

        assert_includes map.tests_for("lib/pricing.rb", 39), SHIPPING_TEST
        assert_nil sampler.weak_report, "the weak pass cannot run without #{event}"
        assert_empty sampler.probe_failures
      end
    end
  end

  # The job width decides how many probe children exist, not what they observe.
  def test_parallel_probes_decide_a_mutant_the_same_way_serial_probes_do
    in_project("minitest_calc") do
      source = Sabaku::Source.new("lib/pricing.rb", File.read("lib/pricing.rb"))
      mutants = Sabaku::Analyzer.new([source], config_for).mutants
      decisions = lambda do |jobs|
        config = config_for(jobs: jobs)
        sampler = Sabaku::Adapters::CoverageSampler.new(
          config, Sabaku::Adapters::MinitestAdapter.new, [source], mutants: mutants
        )
        map = sampler.call
        assert_empty sampler.probe_failures
        weak = sampler.weak_report
        mutants.to_h do |mutant|
          selected = map.tests_for_span(mutant.path, mutant.line, source.line_of(mutant.end_offset - 1))
          [mutant.id, weak ? weak.decision(mutant, selected) : :unknown]
        end
      end

      serial = decisions.call(1)
      refute(serial.values.all?(:unknown), "the fixture must exercise the probe pass")
      assert_equal serial, decisions.call(4)
    end
  end

  # The weak pass is only worth its cost for tests that can see a probe. A test
  # that never reaches a weak-eligible expression must not be run again: the
  # campaign already paid for the whole suite once. The expectation comes from
  # the coverage map (which tests execute a weak-eligible mutant's span), not
  # from TestSelection's own answer for the same mutants.
  def test_the_weak_pass_runs_only_the_tests_that_can_see_a_probe
    in_project("weak_scope_minitest", glob: "test/*_case.rb") do
      source = Sabaku::Source.new("lib/rates.rb", File.read("lib/rates.rb"))
      config = config_for
      mutants = Sabaku::Analyzer.new([source], config).mutants
      eligible = Sabaku::Weak.eligible(mutants)

      map, weak, suite, runs = Tempfile.create("sabaku-test-trace") do |trace|
        adapter_class = Class.new(Sabaku::Adapters::MinitestAdapter) do
          define_method(:run) do |ids|
            File.open(trace.path, "a") { |file| file.puts(ids) }
            super(ids)
          end
        end
        adapter = adapter_class.new
        sampler = Sabaku::Adapters::CoverageSampler.new(config, adapter, [source], mutants: mutants)
        [sampler.call, sampler.weak_report, adapter.test_ids, trace.readlines(chomp: true)]
      end

      refute_nil weak
      assert_equal suite, runs.first(suite.size), "the coverage pass measures every test once"
      weak_runs = runs.drop(suite.size)

      hits = map.to_h.fetch("tests")
      expected = suite.select do |test_id|
        eligible.any? do |mutant|
          span = mutant.line..source.line_of(mutant.end_offset - 1)
          (hits[test_id] || {}).fetch("lib/rates.rb", []).any? { |line| span.cover?(line) }
        end
      end

      # The fixture has to exercise the promise: `test_scaled` reaches the only
      # weak-eligible expression, and `test_label` covers a method with none.
      assert_equal ["RatesTest#test_scaled"], expected
      assert_equal expected, weak_runs

      covered = eligible.reject do |mutant|
        map.tests_for_span(mutant.path, mutant.line,
                           source.line_of(mutant.end_offset - 1)).empty?
      end
      refute_empty covered
      covered.each do |mutant|
        selected = map.tests_for_span(mutant.path, mutant.line,
                                      source.line_of(mutant.end_offset - 1))
        refute_equal :unknown, weak.decision(mutant, selected),
                     "the scoped weak pass must still decide #{mutant.path}:#{mutant.line}"
      end
    end
  end

  # Ruby instruments a file when it is compiled. If an embedding process (or an
  # earlier preload) already required the source before Coverage.start,
  # the sampler must re-load that target under coverage instead of returning an
  # empty map for it.
  def test_source_loaded_before_coverage_start_is_still_instrumented
    in_project("minitest_calc") do
      lib = File.expand_path("lib")
      $LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
      require "pricing"

      source = Sabaku::Source.new("lib/pricing.rb", File.read("lib/pricing.rb"))
      config = config_for
      adapter = Sabaku::Adapters::MinitestAdapter.new
      map = Sabaku::Adapters::CoverageSampler.new(config, adapter, [source]).call

      assert_includes map.tests_for("lib/pricing.rb", 39), SHIPPING_TEST
    end
  end

  def test_a_red_suite_stops_the_campaign_before_it_scores_anything
    in_project("failing_minitest", glob: "test/*_case.rb") do
      source = Sabaku::Source.new("lib/thing.rb", File.read("lib/thing.rb"))
      config = config_for
      adapter = Sabaku::Adapters::MinitestAdapter.new

      error = assert_raises(Sabaku::BaselineError) do
        Sabaku::Adapters::CoverageSampler.new(config, adapter, [source]).call
      end

      assert_match(/1 of 2 tests fail/, error.message)
      assert_match(/ThingTest#test_broken/, error.message)
      assert_match(/--no-baseline/, error.message)
    end
  end

  def test_no_baseline_keeps_sampling_a_red_suite
    in_project("failing_minitest", glob: "test/*_case.rb") do
      source = Sabaku::Source.new("lib/thing.rb", File.read("lib/thing.rb"))
      config = config_for(baseline: false)
      adapter = Sabaku::Adapters::MinitestAdapter.new

      map = Sabaku::Adapters::CoverageSampler.new(config, adapter, [source]).call

      assert_includes map.test_ids, "ThingTest#test_broken"
      assert_includes map.test_ids, "ThingTest#test_value"
    end
  end

  private

  def probe_source
    Sabaku::Source.new("lib/probe.rb", "def probe\n  1\nend\n")
  end

  def run_sampled_mutants(config, adapter, sampler, map, mutants)
    previous = ENV["SABAKU_NO_CACHE"]
    ENV["SABAKU_NO_CACHE"] = "1"
    Sabaku::Runner.new(config, adapter: adapter, coverage_map: map, weak: sampler.weak_report).call(mutants)
  ensure
    ENV["SABAKU_NO_CACHE"] = previous
  end

  def in_weak_reload_project
    in_project("weak_reload_minitest", glob: "test/*_case.rb") do
      yield
    ensure
      %w[lib/reload_depot.rb lib/reload_rate.rb].each do |path|
        $LOADED_FEATURES.delete(File.expand_path(path))
      end
      Object.send(:remove_const, :ReloadDepot) if defined?(ReloadDepot)
      Object.send(:remove_const, :ReloadRate) if defined?(ReloadRate)
    end
  end
end
