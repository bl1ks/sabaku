# frozen_string_literal: true

require "prism"

require_relative "../aridity"
require_relative "../operators/registry"

module Sabaku
  module Gap
    # The sites the analyzer never asked an operator about because aridity pruned
    # them. They are not missing tests: a line that no mutant can reach makes no
    # claim about the suite. Counting them keeps the uncertainty list honest
    # instead of letting the reader infer "no survivor means no gap".
    class AridityAudit
      def initialize(sources, config)
        @sources = Array(sources)
        @operators = Array(config.operators).map { |id| Operator::Registry.fetch(id) }
        @aridity = Aridity.new
      end

      # -> {count: Integer, samples: Array[Hash]}
      def call(limit: 10)
        state = { count: 0, samples: [] }
        @sources.each do |source|
          source.ast.compact_child_nodes.each do |child|
            walk(child, [source.ast], source, state, limit)
          end
        end
        state
      end

      private

      def walk(node, ancestors, source, state, limit)
        if @aridity.arid?(node, ancestors)
          return unless applicable?(node)

          state[:count] += 1
          if state[:samples].size < limit
            state[:samples] << {
              path: source.rel_path,
              line: node.location.start_line,
              node: node.class.name.split("::").last
            }
          end
          return
        end

        node.compact_child_nodes.each do |child|
          walk(child, ancestors + [node], source, state, limit)
        end
      end

      def applicable?(node)
        @operators.any? do |operator|
          operator.node_types.any? { |node_class| node.is_a?(node_class) }
        end
      end
    end
  end
end
