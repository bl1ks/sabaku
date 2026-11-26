# frozen_string_literal: true

require "minitest/autorun"
require_relative "../app/models/pricing"

class PackwerkPricingTest < Minitest::Test
  def test_bulk
    assert_equal :bulk, PackwerkPricing.tier(10)
  end
end
