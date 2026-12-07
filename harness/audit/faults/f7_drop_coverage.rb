# frozen_string_literal: true
# Fault F7: drop one test's coverage. The coverage oracle must find an unclassified line.
require File.expand_path("../../../lib/sabaku", __dir__)

module Sabaku
  class CoverageMap
    alias_method :audit_original_record, :record

    def record(test_id, hits)
      return if test_id.to_s.end_with?("test_total")

      audit_original_record(test_id, hits)
    end
  end
end
