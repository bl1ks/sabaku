# frozen_string_literal: true

module Probe
  # No test calls either method, so every mutant is uncovered. The campaign has
  # no denominator: this is the fixture that tells "0.0%" from "not measured".
  class Thing
    def value
      41
    end

    def label
      "x"
    end
  end
end
