# frozen_string_literal: true

require "test_helper"

class PricingTest < ActiveSupport::TestCase
  test "tier splits at the bulk threshold" do
    assert_equal :bulk, Pricing.new.tier(10)
    assert_equal :single, Pricing.new.tier(1)
  end

  test "label follows the tier" do
    assert_equal "single", Pricing.new.label(1)
    assert_equal "single!", Pricing.new.label(10)
  end

  test "display_name upcases the name" do
    assert_equal "A", Pricing.new.display_name("a")
  end
end
