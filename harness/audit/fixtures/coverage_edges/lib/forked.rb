# frozen_string_literal: true

module CoverageEdges
  class Forked
    def run
      pid = fork { work }
      Process.wait(pid)
      $?
    end

    def work = 9
  end
end
