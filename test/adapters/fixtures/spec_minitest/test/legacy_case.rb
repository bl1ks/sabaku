# frozen_string_literal: true

require "minitest/autorun"
require "rate_table"

class LegacyTest < Minitest::Test
  def test_base
    assert_equal 1, RateTable.base
  end
end
