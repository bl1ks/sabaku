# frozen_string_literal: true

require "minitest/autorun"
require "ledger"

class LedgerTest < Minitest::Test
  # Same kill set as test_add_two: duplicate.
  def test_add_one
    assert_equal 3, Ledger::Counter.new.add(1, 2)
  end

  # Same kill set as test_add_one: the later id is the duplicate.
  def test_add_two
    assert_equal 3, Ledger::Counter.new.add(1, 2)
  end

  # The multiply-only kill set is a subset of test_both's: subsumed.
  def test_multiply_only
    assert_equal 12, Ledger::Counter.new.multiply(3, 4)
  end

  def test_multiply_and_label
    assert_equal 12, Ledger::Counter.new.multiply(3, 4)
    assert_equal "ok", Ledger::Counter.new.label
  end

  # Covers the label site and kills nothing; test_label_reader kills its mutant.
  def test_label_ignores
    Ledger::Counter.new.label
    assert true
  end

  def test_label_reader
    assert_equal "ok", Ledger::Counter.new.label
  end

  # The alphabetically first tests: Minitest runs them in this order. Both cover
  # a mutated line, kill nothing, and another test needs their state.
  def test_a_reset
    Ledger::Shared.reset
  end

  def test_b_bump
    Ledger::Shared.bump
  end

  def test_c_reads_shared
    assert_equal 11, Ledger::Shared.total
  end
end
