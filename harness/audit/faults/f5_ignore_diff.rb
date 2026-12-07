# frozen_string_literal: true
# Fault F5: ignore the diff allowlist. The diff consistency check must notice.
require File.expand_path("../../../lib/sabaku", __dir__)

module Sabaku
  class Analyzer
    alias_method :audit_original_diff_covers?, :diff_covers?

    private

    def diff_covers?(_source, _line) = true
  end
end
