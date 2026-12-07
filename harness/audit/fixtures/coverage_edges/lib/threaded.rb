# frozen_string_literal: true

module CoverageEdges
  class Threaded
    def run
      Thread.new { work }.value
    end

    def work = 5
  end
end
