# frozen_string_literal: true

module Ledger
  # Two pure methods for the duplicate/subsumed rows and one string method whose
  # mutant one test checks and another merely calls.
  class Counter
    def add(a, b)
      a + b
    end

    def multiply(a, b)
      a * b
    end

    def label
      "ok"
    end
  end

  # The shared-state pair the order-dependent rows use. reset establishes 10,
  # bump makes it 11, and the reader asserts 11. Deleting either setup test makes
  # the reader fail before a mutant ever runs.
  class Shared
    def self.reset
      @total = 10
    end

    def self.bump
      @total = (@total || 0) + 1
    end

    def self.total
      @total
    end
  end
end
