# frozen_string_literal: true

require "test_helper"

class MoneyTest < ActiveSupport::TestCase
  test "format uses the default currency" do
    assert_equal "100 JPY", Money.new(cents: 100).format
  end
end
