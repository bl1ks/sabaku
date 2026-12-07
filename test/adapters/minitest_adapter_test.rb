# frozen_string_literal: true

require_relative "../test_helper"
require_relative "support/adapter_test_helpers"

class MinitestAdapterTest < Minitest::Test
  include AdapterTestHelpers

  def test_preload_fixture_and_run_subsets
    in_project("minitest_calc") do
      adapter = Sabaku::Adapters::MinitestAdapter.new

      adapter.preload!

      ids = adapter.test_ids
      assert_equal 6, ids.size
      assert_equal ids.sort, ids
      assert ids.all? { |id| id.match?(/\APricingTest#test_\w+\z/) },
             "unexpected ids: #{ids.inspect}"

      assert adapter.run(ids).ok, "the whole fixture suite should pass"
      assert adapter.run([ids.first]).ok, "one test at a time should pass"
      assert adapter.run(ids).ok, "a second full run in the same process should pass"
    end
  end

  def test_failing_test_returns_failed_outcome_without_raising
    in_project("failing_minitest", glob: "test/*_case.rb") do
      adapter = Sabaku::Adapters::MinitestAdapter.new
      adapter.preload!

      ids = adapter.test_ids
      assert_equal %w[ThingTest#test_broken ThingTest#test_value], ids

      outcome = adapter.run(ids)
      refute outcome.ok
      assert_equal "ThingTest#test_broken", outcome.failed_id
      # An assertion failure is an ordinary result, not a raised exception.
      assert_nil outcome.error

      # A failing run must not poison the next subset run.
      passing = adapter.run(["ThingTest#test_value"])
      assert passing.ok
      assert_nil passing.failed_id
    end
  end

  def test_run_reports_a_forked_assertion_failure
    in_project("forked_minitest", glob: "test/*_case.rb") do
      adapter = Sabaku::Adapters::MinitestAdapter.new.preload!
      id = "ForkedResultTest#test_assertion_failure"

      outcome = adapter.run([id])
      refute outcome.ok
      assert_equal id, outcome.failed_id
      assert_nil outcome.error
    end
  end

  def test_run_reports_a_forked_unexpected_error
    in_project("forked_minitest", glob: "test/*_case.rb") do
      adapter = Sabaku::Adapters::MinitestAdapter.new.preload!
      id = "ForkedResultTest#test_unexpected_error"

      outcome = adapter.run([id])
      refute outcome.ok
      assert_equal id, outcome.failed_id
      assert_instance_of RuntimeError, outcome.error
      assert_equal "unexpected child error", outcome.error.message
    end
  end

  def test_sweep_uses_forked_results_and_excludes_passes_and_skips
    in_project("forked_minitest", glob: "test/*_case.rb") do
      adapter = Sabaku::Adapters::MinitestAdapter.new.preload!
      non_failures = %w[ForkedResultTest#test_pass ForkedResultTest#test_skip]

      assert adapter.run(non_failures).ok
      assert_equal %w[ForkedResultTest#test_assertion_failure ForkedResultTest#test_unexpected_error],
                   adapter.sweep(adapter.test_ids).failed_ids
    end
  end

  def test_unknown_id_is_an_error_outcome_not_an_exception
    in_project("minitest_calc") do
      adapter = Sabaku::Adapters::MinitestAdapter.new
      adapter.preload!

      outcome = adapter.run(["Nope#test_missing"])
      refute outcome.ok
      assert_equal "Nope#test_missing", outcome.failed_id
      assert_kind_of Sabaku::Error, outcome.error
    end
  end

  # Assertion counts were available on Minitest::Result and thrown away. The gap
  # audit uses them to tell a zero-kill test that asserts nothing from one that
  # asserts an unrelated contract, so the count has to survive the outcome.
  def test_outcome_carries_assertion_counts
    in_project("minitest_calc") do
      adapter = Sabaku::Adapters::MinitestAdapter.new.preload!

      one = adapter.run(["PricingTest#test_subtotal"])
      assert one.ok
      assert_equal 1, one.assertions

      all = adapter.run(adapter.test_ids)
      assert all.ok
      assert_operator all.assertions, :>, 1
    end
  end

  def test_test_location_names_the_method_that_backs_an_id
    in_project("minitest_calc") do
      adapter = Sabaku::Adapters::MinitestAdapter.new.preload!

      path, line = adapter.test_location("PricingTest#test_subtotal")
      assert_equal File.expand_path("test/pricing_test.rb"), path
      assert_equal 13, line
      assert_nil adapter.test_location("Nope#test_missing")
    end
  end

  def with_matrix_add(body)
    in_project("matrix_minitest", glob: "test/*_case.rb") do
      adapter = Sabaku::Adapters::MinitestAdapter.new
      adapter.preload!
      original = MatrixCalc.method(:add)
      MatrixCalc.define_singleton_method(:add, &body)
      yield adapter
    ensure
      MatrixCalc.define_singleton_method(:add, original) if original
    end
  end

  def test_sweep_reports_every_failing_id_in_order_and_run_still_stops_at_the_first
    with_matrix_add(->(a, b) { a * b }) do |adapter|
      ids = %w[MatrixTest#test_add_weak MatrixTest#test_sub_only MatrixTest#test_add_strong]

      assert_equal %w[MatrixTest#test_add_weak MatrixTest#test_add_strong],
                   adapter.sweep(ids).failed_ids
      assert_equal "MatrixTest#test_add_weak", adapter.run(ids).failed_id
      assert_empty adapter.sweep(["MatrixTest#test_sub_only"]).failed_ids
    end
  end

  def test_sweep_counts_an_unknown_id_as_failed_like_run
    with_matrix_add(->(a, b) { a + b }) do |adapter|
      swept = adapter.sweep(%w[Nope#test_missing MatrixTest#test_add_strong])

      assert_equal %w[Nope#test_missing], swept.failed_ids
      assert_predicate swept, :killed?
      refute adapter.run(%w[Nope#test_missing]).ok
    end
  end

  def test_sweep_counts_a_run_override_that_returns_garbage_as_failed
    in_project("odd_run_minitest", glob: "test/*_case.rb") do
      adapter = Sabaku::Adapters::MinitestAdapter.new
      adapter.preload!
      original = Odd.method(:value)
      Odd.define_singleton_method(:value) { 0 }

      ids = %w[OddRunTest#test_value]
      assert_equal ids, adapter.sweep(ids).failed_ids
      outcome = adapter.run(ids)
      refute outcome.ok
      assert_equal ids.first, outcome.failed_id
      assert_kind_of StandardError, outcome.error
    ensure
      Odd.define_singleton_method(:value, original) if original
    end
  end

  def test_custom_test_glob
    in_project("minitest_calc") do
      ENV["SABAKU_TEST_GLOB"] = "test/*_test.rb"
      adapter = Sabaku::Adapters::MinitestAdapter.new
      adapter.preload!

      assert_equal 6, adapter.test_ids.size
    ensure
      ENV.delete("SABAKU_TEST_GLOB")
    end
  end

  def test_packwerk_pack_tests_are_discovered_by_default
    in_project("pack_project") do
      adapter = Sabaku::Adapters::MinitestAdapter.new
      adapter.preload!

      assert_equal ["PackwerkPricingTest#test_bulk"], adapter.test_ids
      assert adapter.run(adapter.test_ids).ok
    end
  end

  def test_nested_packwerk_tests_are_discovered_alongside_root_tests
    Dir.mktmpdir do |root|
      root_test = "test/sanity_test.rb"
      nested_test = "packs/commerce/pricing/test/pricing_test.rb"
      [root_test, nested_test].each do |relative|
        path = File.join(root, relative)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "# discovery only\n")
      end

      Dir.chdir(root) do
        expected = [nested_test, root_test].map { |path| File.expand_path(path) }
        assert_equal expected, Sabaku::Adapters::MinitestAdapter.new.test_files
      end
    end
  end

  # `describe` builds an anonymous class whose Module#name is nil and whose own
  # #name is the description it prints. Rejecting a nil name dropped every spec
  # test from discovery: a spec suite matched no runnable tests at all.
  def test_minitest_spec_describe_blocks_are_discovered
    in_project("spec_minitest", glob: "test/*.rb") do
      adapter = Sabaku::Adapters::MinitestAdapter.new

      adapter.preload!

      assert_equal ["LegacyTest#test_base", "RateTable#test_0001_returns the base rate"],
                   adapter.test_ids
      assert adapter.run(adapter.test_ids).ok, "both tests should run and pass"
    end
  end

  def test_preload_survives_classes_that_override_name_and_raise
    shadow = Class.new do
      def self.name(*)
        raise ArgumentError, "missing keywords: :size, :region"
      end
    end

    in_project("minitest_calc") do
      adapter = Sabaku::Adapters::MinitestAdapter.new
      adapter.preload!
      assert_equal 6, adapter.test_ids.size
      assert_raises(ArgumentError) { shadow.name }
    end
  end
end

class MinitestAdapterTest < Minitest::Test
  # A Rails test_helper requires minitest but not minitest/spec, so the
  # adapter must not name Minitest::Spec while discovering test classes.
  def test_preload_succeeds_when_minitest_spec_is_not_loaded
    spec = Minitest::Spec
    Minitest.send(:remove_const, :Spec)

    in_project("no_spec_minitest", glob: "test/*_case.rb") do
      adapter = Sabaku::Adapters::MinitestAdapter.new
      adapter.preload!
      assert_equal ["HiddenCaseTest#test_value"], adapter.test_ids
    end
  ensure
    Minitest.const_set(:Spec, spec) unless Minitest.const_defined?(:Spec, false)
  end
end
