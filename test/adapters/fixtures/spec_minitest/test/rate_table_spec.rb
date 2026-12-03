# frozen_string_literal: true

require "minitest/autorun"
require "minitest/spec"
require "rate_table"

describe "RateTable" do
  it "returns the base rate" do
    assert_equal 1, RateTable.base
  end
end
