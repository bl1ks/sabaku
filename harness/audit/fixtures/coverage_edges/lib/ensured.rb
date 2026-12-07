# frozen_string_literal: true

module CoverageEdges
  class Ensured
    attr_reader :cleaned

    def run
      begin
        :value
      ensure
        @cleaned = true
      end
    end
  end
end
