# frozen_string_literal: true

module ReloadDepot
  @quantity = defined?(@quantity) ? 2 : 3

  def self.quantity
    @quantity
  end

  def self.total
    quantity = @quantity
    quantity + 2
  end
end
