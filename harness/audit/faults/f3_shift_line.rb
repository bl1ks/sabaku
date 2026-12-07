# frozen_string_literal: true
# Fault F3: report the mutant far outside its node span. The line-span check must notice.
require File.expand_path("../../../lib/sabaku", __dir__)

module Sabaku
  class Analyzer
    alias_method :audit_original_build_mutant, :build_mutant

    private

    def build_mutant(source, node, operator, replacement, line, scope:, path:, in_def:)
      mutant = audit_original_build_mutant(source, node, operator, replacement, line,
                                           scope: scope, path: path, in_def: in_def)
      mutant.with(line: mutant.line + 1000)
    end
  end
end
