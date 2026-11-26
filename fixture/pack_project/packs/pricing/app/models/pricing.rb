# frozen_string_literal: true

module PackwerkPricing
  module_function

  def tier(volume)
    volume >= 5 ? :bulk : :single
  end
end
