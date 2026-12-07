# frozen_string_literal: true

module CoverageEdges
  # Evaluated while the file loads, never during a test call.
  BOOT_SUM = [1, 2].sum

  def self.boot_sum = BOOT_SUM
end
