# frozen_string_literal: true

class ReloadRate
  def self.subscriptions
    @subscriptions ||= []
  end

  subscriptions << :shipping

  def scaled(quantity, unit)
    quantity * unit
  end

  def after_reserve(quantity, reserve)
    quantity - reserve
  end

  def total
    quantity = ReloadDepot.quantity
    quantity + 2
  end

  def order_total(seeded_quantity)
    seeded_quantity + 2
  end
end
