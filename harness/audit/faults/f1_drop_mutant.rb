# frozen_string_literal: true
# Fault F1: drop every tenth emitted mutant. The corpus manifest must notice.
require File.expand_path("../../../lib/sabaku", __dir__)

module Sabaku
  class Analyzer
    alias_method :audit_original_select_per_line, :select_per_line

    private

    def select_per_line(source, candidates)
      audit_original_select_per_line(source, candidates)
        .each_with_index.reject { |_mutant, index| (index % 10) == 9 }
        .map(&:first)
    end
  end
end
