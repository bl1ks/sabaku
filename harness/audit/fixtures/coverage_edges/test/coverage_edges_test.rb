# frozen_string_literal: true

require "minitest/autorun"
require "boot"
require "endless"
require "autoload_boot"
require "prepended"
require "threaded"
require "forked"
require "ensured"
require "evaled"

class CoverageEdgesTest < Minitest::Test
  def test_boot_value
    assert_equal 3, CoverageEdges.boot_sum
  end

  def test_endless_method
    assert_equal 42, CoverageEdges::Endless.new.value
  end

  def test_autoloaded_file
    assert_equal 7, CoverageEdges::Autoloaded.new.value
  end

  def test_prepended_method
    assert_equal "hello", CoverageEdges::Child.new.greet
  end

  def test_threaded_work
    assert_equal 5, CoverageEdges::Threaded.new.run
  end

  def test_forked_work
    status = CoverageEdges::Forked.new.run
    assert_equal 0, status.exitstatus
  end

  def test_evaled_code
    assert_equal 2, CoverageEdges::Evaled.new.run
  end

  def test_ensure_runs
    subject = CoverageEdges::Ensured.new
    assert_equal :value, subject.run
    assert subject.cleaned
  end
end
