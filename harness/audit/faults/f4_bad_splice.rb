# frozen_string_literal: true
# Fault F4: drop one byte from every replacement and disable the parse gate, so the
# mutant is emitted and the reparse check has to catch the broken splice.
require File.expand_path("../../../lib/sabaku", __dir__)

module Sabaku
  class Analyzer
    private

    def candidate_parses?(_mutant, _source) = true
  end

  class Mutant
    def splice(text)
      copy = text.dup
      corrupted = replacement.empty? ? "!" : replacement[1..]
      copy.bytesplice(start_offset, end_offset - start_offset, corrupted)
      copy
    end
  end
end
