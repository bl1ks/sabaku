# frozen_string_literal: true

require "minitest/autorun"
require "gap"

class AccountTest < Minitest::Test
  # The call is the point: it reaches the mutated expression with 100 and 0.1,
  # and the test never names the result.
  def test_fee_is_called_but_not_checked
    Gap::Account.new(100).fee(0.1)
  end

  def test_unchanged_is_the_identity
    assert_equal 5, Gap::Account.new(0).unchanged(5)
    assert_equal 0, Gap::Account.new(0).unchanged(0)
  end
end
