# frozen_string_literal: true

# A suite whose boot and test both cost real time, like a Rails app that loads
# the framework before the first test and then queries a database. The boot is
# the surface's fixed cost, not the mutant's, so a first-load child's deadline
# has to carry it.
sleep 0.25

require "minitest/autorun"
require "hostile"

class HostileTest < Minitest::Test
  def test_value
    sleep 0.3
    assert_equal 42, Hostile.value
  end
end
