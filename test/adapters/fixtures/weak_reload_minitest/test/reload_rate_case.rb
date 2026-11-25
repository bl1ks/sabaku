# frozen_string_literal: true

require "minitest/autorun"
require "reload_depot"
require "reload_rate"

class ReloadRateTest < Minitest::Test
  @quantity = 2

  class << self
    attr_accessor :quantity
  end

  def test_order_seed
    self.class.quantity = self.class.quantity == 2 ? 3 : 2
    assert_equal 6, ReloadRate.new.scaled(2, 3)
  end

  def test_order_total
    assert_includes [4, 5], ReloadRate.new.order_total(self.class.quantity)
  end

  def test_scaled
    assert_equal 6, ReloadRate.new.scaled(2, 3)
  end

  def test_rate_total
    assert_includes [4, 5], ReloadRate.new.total
  end

  def test_depot_total
    assert_includes [4, 5], ReloadDepot.total
  end

  def test_shipping_subscription
    assert_equal 1, ReloadRate.new.after_reserve(4, 3)
    assert_equal [:shipping], ReloadRate.subscriptions
  end
end
