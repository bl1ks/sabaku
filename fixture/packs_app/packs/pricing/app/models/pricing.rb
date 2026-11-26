# typed: strict
# frozen_string_literal: true

# The package's application code: packs/pricing/app/models is a Zeitwerk root,
# so this file defines the top-level Pricing constant exactly like app/models.
class Pricing
  extend T::Sig

  BULK_THRESHOLD = T.let(5, Integer)

  sig { params(volume: Integer).returns(Symbol) }
  def tier(volume)
    if volume >= BULK_THRESHOLD
      :bulk
    else
      :single
    end
  end

  sig { params(volume: Integer).returns(String) }
  def label(volume)
    suffix = T.let("single", String)
    volume >= BULK_THRESHOLD ? "#{suffix}!" : suffix
  end

  sig { params(name: T.nilable(String)).returns(String) }
  def display_name(name)
    T.must(name).upcase
  end
end
