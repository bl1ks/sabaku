# frozen_string_literal: true

require "prism"

module Sabaku
  # Implements the paper's aridity rules for Ruby. A simple node is arid when one expert rule
  # matches; a compound node is arid when every child is arid.
  class Aridity
    OUTPUT_METHODS = %i[puts print p pp warn printf].freeze
    REQUIRE_METHODS = %i[require require_relative load autoload].freeze
    DECLARATION_METHODS = %i[
      attr_accessor attr_reader attr_writer include extend prepend private protected public
      module_function alias_method using
    ].freeze
    SUPPRESSED_DEF_METHODS = %i[
      to_s inspect hash == eql? <=> method_missing respond_to_missing?
    ].freeze
    MAGIC_METHODS = %i[__method__ __dir__].freeze
    FROZEN_METHODS = %i[freeze frozen?].freeze
    SORBET_SIGNATURE = :sig
    IVAR_WRITE_NODES = [
      Prism::InstanceVariableWriteNode,
      Prism::InstanceVariableOperatorWriteNode,
      Prism::InstanceVariableOrWriteNode,
      Prism::InstanceVariableAndWriteNode
    ].freeze
    CONSTANT_WRITE_NODES = [
      Prism::ConstantWriteNode,
      Prism::ConstantOrWriteNode,
      Prism::ConstantAndWriteNode,
      Prism::ConstantOperatorWriteNode,
      Prism::ConstantPathWriteNode,
      Prism::ConstantPathOrWriteNode,
      Prism::ConstantPathAndWriteNode,
      Prism::ConstantPathOperatorWriteNode
    ].freeze
    # `::Rails.logger` is the same constant as `Rails.logger`, and `self.logger`
    # is the same receiver a reader names. Both are the log call the rule exists
    # to skip; the leading `::` is what a top-level constant path carries.
    LOGGER_RECEIVER = /\A(?:::)?(?:@?logger|self\.logger|Rails\.logger)(?:\.|\z)/.freeze
    UPPERCASE_CONSTANT = /\A[A-Z][A-Z0-9_]*\z/.freeze

    def arid?(node, ancestors = [])
      return true if suppressed_definition_ancestor?(ancestors)
      return true if expert_arid?(node, ancestors)

      children = node.compact_child_nodes
      return false if children.empty?

      children.all? { |child| arid?(child, ancestors + [node]) }
    end

    private

    def expert_arid?(node, ancestors)
      case node
      when Prism::IfNode, Prism::UnlessNode, Prism::WhileNode, Prism::UntilNode
        guarded_statement_arid?(node, ancestors)
      when Prism::CallNode
        sorbet_signature?(node, ancestors) || call_arid?(node)
      when Prism::SourceFileNode
        true
      when Prism::StringNode, Prism::SymbolNode, Prism::InterpolatedStringNode
        argument_of_arid_call?(node, ancestors)
      when Prism::DefNode
        suppressed_definition?(node)
      else
        constant_write_arid?(node)
      end
    end

    def guarded_statement_arid?(node, ancestors)
      return false if node.respond_to?(:subsequent) && !node.subsequent.nil?
      return false if node.respond_to?(:else_clause) && !node.else_clause.nil?

      statements = node.statements
      body = statements.is_a?(Prism::StatementsNode) ? statements.body : Array(statements)
      return false if body.empty?

      body.all? { |statement| arid?(statement, ancestors + [node]) }
    end

    # A Sorbet signature describes runtime checks, not the method's behavior.
    # Require lexical evidence: a project can have its own executable `sig` DSL.
    def sorbet_signature?(node, ancestors)
      return false unless node.receiver.nil? && node.name == SORBET_SIGNATURE && node.block.is_a?(Prism::BlockNode)

      owner, statements = ancestors.last(2)
      return false unless owner.is_a?(Prism::ProgramNode) || owner.is_a?(Prism::ClassNode) ||
                          owner.is_a?(Prism::ModuleNode) || owner.is_a?(Prism::SingletonClassNode)
      return false unless statements.is_a?(Prism::StatementsNode)

      statements.body.take_while { |statement| !statement.equal?(node) }.any? do |statement|
        statement.is_a?(Prism::CallNode) && statement.receiver.nil? && statement.name == :extend &&
          statement.arguments&.arguments&.any? do |argument|
            argument.is_a?(Prism::ConstantPathNode) && /\A(?:::)?T\s*::\s*Sig\z/.match?(argument.slice)
          end
      end
    end

    def call_arid?(node)
      return true if FROZEN_METHODS.include?(node.name)
      return true if MAGIC_METHODS.include?(node.name) && node.receiver.nil?
      return true if output_call?(node)
      return true if require_call?(node)
      return true if declaration_call?(node)

      logger_call?(node)
    end

    def output_call?(node)
      return true if node.receiver.nil? && OUTPUT_METHODS.include?(node.name)
      return true if kernel_receiver?(node.receiver) && OUTPUT_METHODS.include?(node.name)

      io_receiver?(node.receiver)
    end

    def require_call?(node)
      REQUIRE_METHODS.include?(node.name) &&
        (node.receiver.nil? || kernel_receiver?(node.receiver))
    end

    def declaration_call?(node)
      return false unless node.receiver.nil? && DECLARATION_METHODS.include?(node.name)

      # `private def m` and `module_function def m` are declarations that wrap a
      # definition. The call itself carries no mutant, but the method it wraps is
      # ordinary code; aridity would otherwise prune the whole def with it.
      !wraps_definition?(node)
    end

    def wraps_definition?(node)
      arguments = node.arguments ? node.arguments.arguments : []
      [*arguments, node.block].compact.any? { |child| definition_inside?(child) }
    end

    def definition_inside?(node)
      return true if node.is_a?(Prism::DefNode)

      node.compact_child_nodes.any? { |child| definition_inside?(child) }
    end

    def logger_call?(node)
      receiver = node.receiver
      return false if receiver.nil?

      LOGGER_RECEIVER.match?(receiver.slice) || receiver.slice.include?("ActiveSupport::Logger")
    end

    def kernel_receiver?(receiver)
      receiver.is_a?(Prism::ConstantReadNode) && receiver.name == :Kernel
    end

    def io_receiver?(receiver)
      receiver.is_a?(Prism::GlobalVariableReadNode) &&
        %i[$stdout $stderr].include?(receiver.name)
    end

    def argument_of_arid_call?(node, ancestors)
      ancestors.reverse_each do |ancestor|
        next unless ancestor.is_a?(Prism::CallNode) && call_arid?(ancestor)

        arguments = ancestor.arguments
        next if arguments.nil?

        if node.location.start_offset >= arguments.location.start_offset &&
           node.location.end_offset <= arguments.location.end_offset
          return true
        end
      end
      false
    end

    def suppressed_definition_ancestor?(ancestors)
      ancestors.any? do |ancestor|
        ancestor.is_a?(Prism::DefNode) && suppressed_definition?(ancestor)
      end
    end

    def suppressed_definition?(node)
      return true if SUPPRESSED_DEF_METHODS.include?(node.name)

      node.name == :initialize && ivar_only_body?(node.body) && !default_value_in_signature?(node)
    end

    # A default is evaluated at call time, and a test reads the result through an
    # accessor: `Ticket.new.kind` sees the string the default produced. Suppressing
    # the whole def for its ivar-only body would hide that fault site.
    def default_value_in_signature?(node)
      parameters = node.parameters
      return false if parameters.nil?

      [*parameters.requireds, *parameters.optionals, *parameters.keywords].compact.any? do |parameter|
        parameter.is_a?(Prism::OptionalParameterNode) ||
          parameter.is_a?(Prism::OptionalKeywordParameterNode)
      end
    end

    def ivar_only_body?(body)
      return false if body.nil?

      statements = body.is_a?(Prism::StatementsNode) ? body.body : [body]
      !statements.empty? && statements.all? do |statement|
        IVAR_WRITE_NODES.any? { |node_class| statement.is_a?(node_class) }
      end
    end

    def constant_write_arid?(node)
      CONSTANT_WRITE_NODES.any? do |node_class|
        next false unless node.is_a?(node_class)

        name = node.respond_to?(:name) ? node.name : node.target.name
        UPPERCASE_CONSTANT.match?(name.to_s)
      end
    end
  end
end
