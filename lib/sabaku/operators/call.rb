# frozen_string_literal: true

require_relative "replacement"
require_relative "support"

module Sabaku
  module Operator
    # Call-shape mutations: drop the receiver, drop the receiver and message so
    # the call goes to self, or drop arguments. These are the mutations that
    # turn "this helper is wired up wrong" into a failure, and they are what a
    # reviewer asks about a call site.
    #
    # Calls are rebuilt from source slices instead of patched in place. A
    # trailing comma, a block argument, or a multi-line argument list makes an
    # in-place span replacement emit broken Ruby, and a mutation that does not
    # parse is not a mutation.
    #
    # Sorbet's runtime helpers and the `T::Struct` declaration DSL are read by
    # the type layer, not by the program. Their call shape is not a fault site;
    # their argument values still are.
    module Call
      IDENTIFIER = /\A[A-Za-z_][A-Za-z0-9_]*[?!]?\z/.freeze

      # `T.let`, `T.must`, `T.cast`, `T.nilable`, `T::Configuration...`: every
      # Sorbet runtime call sits under the root `T` constant.
      SORBET_NAMESPACE = /\A(?:::)?T(?:\s*::|\z)/.freeze
      SORBET_STRUCT = /\A(?:::)?T\s*::\s*(?:Struct|ImmutableStruct|InexactStruct)\z/.freeze
      # `prop` and `const` declare a `T::Struct` field. Dropping an argument
      # changes the field list, which the class cannot re-evaluate, or leaves
      # a declaration that no test can observe; the default value beside them
      # is still a real site.
      SORBET_DECLARATIONS = %i[prop const].freeze

      # Ruby keywords that can never stand as a naked message. `x.class` is the
      # common one in real code.
      KEYWORDS = %w[
        alias and begin break case class def defined? do else elsif end ensure
        false for if in module next nil not or redo rescue retry return self
        super then true undef unless until when while yield
      ].freeze

      def self.id
        :call
      end

      def self.node_types
        [Prism::CallNode]
      end

      def self.mutations(node, source)
        return [] unless safe?(node, source)

        arguments = node.arguments ? node.arguments.arguments : []
        return [] if arguments.any?(Prism::MissingNode)
        # `private def m` is a declaration, not a call site: the call shape carries
        # no fault, and the definition it wraps is measured on its own.
        return [] if arguments.any?(Prism::DefNode)

        original = source.slice(node)
        mutations = []
        mutations.concat(receiver_removal(node, source, original))
        mutations.concat(naked_selector(node, source, arguments))
        mutations.concat(argument_removals(node, source, arguments, original))
        mutations.concat(argument_propagation(node, source, arguments))
        mutations
      end

      # `a&.b` rewrites into a different control flow when the receiver is
      # dropped, and a naked `b` would lose the safe navigation entirely.
      def self.safe?(node, source)
        return false unless node.call_operator_loc.nil? || node.call_operator_loc.slice == "."
        return false if sorbet_declaration?(node, source) || sorbet_type_receiver?(node.receiver)

        true
      end

      def self.sorbet_declaration?(node, source)
        return false unless node.receiver.nil? && SORBET_DECLARATIONS.include?(node.name)

        # Descend only through nodes spanning the call, and require it to be a
        # direct class-body statement rather than an ordinary method call.
        location = node.location
        cursor = source.ast
        while cursor && !cursor.equal?(node)
          if cursor.is_a?(Prism::ClassNode) && cursor.superclass.is_a?(Prism::ConstantPathNode) &&
             SORBET_STRUCT.match?(cursor.superclass.slice) && cursor.body&.body&.include?(node)
            return true
          end
          cursor = cursor.compact_child_nodes.find do |child|
            child.location.start_offset <= location.start_offset && child.location.end_offset >= location.end_offset
          end
        end
        false
      end

      def self.sorbet_type_receiver?(receiver)
        (receiver.is_a?(Prism::ConstantReadNode) || receiver.is_a?(Prism::ConstantPathNode)) &&
          SORBET_NAMESPACE.match?(receiver.slice)
      end

      def self.receiver_removal(node, source, original)
        return [] if node.receiver.nil?

        # The block is dropped with the message: `x` with a block attached is
        # not Ruby.
        [Replacement.new(original: original, replacement: source.slice(node.receiver))]
      end

      def self.naked_selector(node, source, arguments)
        name = node.name.to_s
        return [] unless IDENTIFIER.match?(name)
        return [] if KEYWORDS.include?(name)
        # Dropping the receiver of a receiverless call rewrites `exec a, b` into
        # `exec(a, b)`: the same call, parsed the same way, so no test can kill
        # it. Only a call with a receiver has a receiver to drop.
        return [] if node.receiver.nil?

        original = source.slice(node)
        text = rebuild(node, source, arguments.map { |a| source.slice(a) }, receiver: false)
        return [] if text == original

        [Replacement.new(original: original, replacement: text)]
      end

      def self.argument_removals(node, source, arguments, original)
        name = node.name.to_s
        return [] unless IDENTIFIER.match?(name)
        return [] if arguments.empty?
        return [] unless arguments.all? { |argument| simple?(argument) }

        slices = arguments.map { |argument| source.slice(argument) }
        removals = [Replacement.new(original: original,
                                    replacement: rebuild(node, source, [], receiver: true))]
        if block_pass?(node)
          removals << Replacement.new(
            original: original,
            replacement: rebuild(node, source, slices, receiver: true, keep_block_pass: false)
          )
        end
        arguments.each_index do |index|
          allocatable = slices.each_with_index.map { |slice, i| i == index ? "nil" : slice }
          removals << Replacement.new(
            original: original,
            replacement: rebuild(node, source, allocatable, receiver: true)
          )
        end
        if arguments.length > 1
          arguments.each_index do |index|
            kept = slices.each_with_index.filter_map { |slice, i| slice unless i == index }
            removals << Replacement.new(
              original: original,
              replacement: rebuild(node, source, kept, receiver: true)
            )
          end
        end
        removals
      end

      # `foo(value)` becomes `value`: the call is dropped and its single argument
      # takes its place. Mutant calls this argument propagation, and it is what
      # catches a helper that changes its argument instead of returning it.
      def self.argument_propagation(node, source, arguments)
        return [] unless arguments.length == 1
        return [] if node.block

        argument = arguments.first
        # A bare keyword hash (`a: 1`), a splat, or a block pass is only valid
        # inside an argument list, so it cannot stand where the call stood.
        return [] if argument.is_a?(Prism::KeywordHashNode) ||
                     argument.is_a?(Prism::SplatNode) ||
                     argument.is_a?(Prism::BlockArgumentNode)
        return [] unless simple?(argument)

        [Replacement.new(original: source.slice(node),
                         replacement: source.slice(argument))]
      end

      # A heredoc's node location covers only the opening marker, so splicing
      # its slice would leave the body behind.
      def self.simple?(argument)
        opening = argument.respond_to?(:opening_loc) ? argument.opening_loc : nil
        return true if opening.nil?

        !opening.slice.start_with?("<<")
      end

      # Appends the block back after the call. `node.block` covers `{ ... }`,
      # `do ... end`, and the block-pass form `&:sym` alike. A block-pass has to
      # stay inside the parentheses (`map(&:to_s)`), while a literal block goes
      # after them with a space.
      #
      # +arguments+ are already-rendered source strings, so a caller can pass
      # `"nil"` in place of one of them.
      def self.rebuild(node, source, arguments, receiver:, keep_block_pass: true)
        head = if receiver && node.receiver
                 "#{source.slice(node.receiver)}#{node.call_operator_loc.slice}"
               else
                 ""
               end
        if block_pass?(node)
          passed = keep_block_pass ? [*arguments, source.slice(node.block)] : arguments
          return "#{head}#{node.name}(#{passed.join(", ")})"
        end

        call = if arguments.empty?
                 node.name.to_s
               else
                 "#{node.name}(#{arguments.join(", ")})"
               end
        block = node.block ? " #{source.slice(node.block)}" : ""
        "#{head}#{call}#{block}"
      end

      def self.block_pass?(node)
        node.block.is_a?(Prism::BlockArgumentNode)
      end

      private_class_method :safe?, :sorbet_declaration?, :sorbet_type_receiver?,
                           :receiver_removal, :naked_selector, :argument_removals,
                           :argument_propagation, :simple?, :rebuild, :block_pass?
    end
  end
end
