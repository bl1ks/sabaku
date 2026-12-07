# frozen_string_literal: true

module Sabaku
  module Gap
    # Faults the detector must survive. A fault is loaded only by the audit that
    # asks for it, through SABAKU_GAP_FAULT, so a normal campaign cannot turn one
    # on by accident. The audit's contract is in harness/audit/GAP-ORACLE.md.
    module Faults
      NAMES = %w[drop-killer ignore-branch wrong-witness].freeze

      def self.current
        ENV["SABAKU_GAP_FAULT"].to_s
      end

      def self.active?(name)
        current == name.to_s
      end
    end
  end
end
