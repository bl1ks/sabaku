# frozen_string_literal: true

module Gap
  # Two sites with deliberately different outcomes:
  #
  #   fee        a test calls it and never checks the value, so a changed product
  #              is observable but not detected
  #   unchanged  `to_i + 0` and `to_i - 0` agree for every value `to_i` returns
  class Account
    def initialize(balance)
      @balance = balance
    end

    def fee(rate)
      @balance * rate
    end

    def unchanged(value)
      value.to_i + 0
    end
  end
end
