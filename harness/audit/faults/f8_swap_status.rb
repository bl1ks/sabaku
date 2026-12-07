# frozen_string_literal: true
# Fault F8: swap killed and survived in every result hash. The native oracle must notice.
require File.expand_path("../../../lib/sabaku", __dir__)

module Sabaku
  class Result
    alias_method :audit_original_to_h, :to_h

    def to_h
      hash = audit_original_to_h
      hash[:status] = case hash[:status]
                      when :killed then :survived
                      when :survived then :killed
                      else hash[:status]
                      end
      hash
    end
  end
end
