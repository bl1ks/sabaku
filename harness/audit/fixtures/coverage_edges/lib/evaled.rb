# frozen_string_literal: true

module CoverageEdges
  class Evaled
    def run
      eval("1 + 1")
    end
  end
end
