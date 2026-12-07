# frozen_string_literal: true

require "prism"

require_relative "../source"

module Sabaku
  module Gap
    # Finds one concrete input that makes the original and the mutant disagree.
    #
    # Three sources, cheapest first:
    #
    #   weak       the dry run already evaluated the original and the replacement
    #              with a real test's values; Record#witness carries the first pair
    #   trace      the selected tests run twice, once as loaded and once with the
    #              mutant applied, and every call to the enclosing method records
    #              its arguments and return value
    #   generated  a bounded search over literals the project's tests already use,
    #              used for a branch no selected test reaches
    #
    # A witness is only returned after both sides ran. The caller never guesses one.
    class WitnessFinder
      def initialize(mode:, adapter:, source:, mutant:, selected:, weak:, timeout:)
        @mode = mode.to_sym
        @adapter = adapter
        @source = source
        @mutant = mutant
        @selected = Array(selected)
        @weak = weak
        @timeout = Float(timeout)
      end

      def call
        return nil if @mode == :off

        if (pair = @weak&.witness(@mutant))
          return Witness.new(kind: :weak, test: pair[:test], input: "(dry run)",
                             original: pair[:original], mutated: pair[:mutated])
        end
        return nil unless %i[observed search].include?(@mode)

        witness = TraceProbe.new(adapter: @adapter, source: @source, mutant: @mutant,
                                 selected: @selected, timeout: @timeout).call
        return witness if witness

        return nil unless @mode == :search

        GeneratedProbe.new(adapter: @adapter, source: @source, mutant: @mutant,
                           timeout: @timeout).call
      end
    end

    # Runs the selected tests against the original file and against a spliced copy
    # in two forked children, then compares the calls to the method that contains
    # the mutant. The compare is on the method boundary, so a test that calls the
    # method but never asserts its value still produces a witness.
    class TraceProbe
      def initialize(adapter:, source:, mutant:, selected:, timeout:)
        @adapter = adapter
        @source = source
        @mutant = mutant
        @selected = Array(selected)
        @timeout = Float(timeout)
      end

      def call
        return nil if @selected.empty?
        return nil unless Process.respond_to?(:fork)

        node = enclosing_def
        return nil if node.nil?

        @method_name = node.name.to_s
        @absolute = File.expand_path(@source.rel_path)
        original = run_trace(mutated: false)
        return nil if original.nil?

        changed = run_trace(mutated: true)
        return nil if changed.nil?

        difference(original, changed)
      rescue StandardError, NotImplementedError
        nil
      end

      private

      def enclosing_def
        found = nil
        found_span = nil
        stack = [@source.ast]
        until stack.empty?
          node = stack.pop
          if node.is_a?(Prism::DefNode) &&
             node.location.start_offset <= @mutant.start_offset &&
             @mutant.end_offset <= node.location.end_offset
            span = node.location.end_offset - node.location.start_offset
            if found_span.nil? || span < found_span
              found = node
              found_span = span
            end
          end
          stack.concat(node.compact_child_nodes)
        end
        found
      end

      def run_trace(mutated:)
        reader, writer = IO.pipe
        pid = fork do
          reader.close
          lead_own_group
          quietly do
            TOPLEVEL_BINDING.eval(@mutant.splice(@source.text), @absolute, 1) if mutated
            events = []
            current = nil
            test = nil
            trace = TracePoint.new(:call, :return) do |tp|
              next unless tp.path == @absolute && tp.method_id == @method_name.to_sym

              if tp.event == :call
                current = { "test" => test, "args" => arguments(tp), "return" => nil }
                events << current
              elsif current
                current["return"] = safe_inspect(tp.return_value)
              end
            end
            trace.enable do
              @selected.each do |id|
                test = id
                @adapter.run([id])
              end
            end
            Marshal.dump(events, writer)
          end
          writer.close
          exit!(0)
        end

        writer.close
        events = read_with_deadline(reader, pid)
        events
      rescue StandardError, NotImplementedError
        close_quietly(reader)
        close_quietly(writer)
        nil
      end

      def read_with_deadline(reader, pid)
        ready = IO.select([reader], nil, nil, @timeout)
        return nil if ready.nil?

        Marshal.load(reader)
      rescue EOFError, ArgumentError, TypeError
        nil
      ensure
        kill_process(pid)
        reap(pid)
        close_quietly(reader)
      end

      def arguments(tp)
        tp.binding.local_variables.filter_map do |name|
          next if name == :block

          value = tp.binding.local_variable_get(name)
          "#{name}=#{safe_inspect(value)}"
        rescue StandardError
          nil
        end.join(", ")
      rescue StandardError
        "arguments unavailable"
      end

      def difference(original, changed)
        @selected.each do |id|
          before = original.select { |event| event["test"] == id }
          after = changed.select { |event| event["test"] == id }
          if before.size != after.size
            return Witness.new(kind: :trace, test: id,
                               input: before.empty? ? "the method was not called" : before.first["args"],
                               original: before.empty? ? "not called" : before.first["return"].to_s,
                               mutated: after.empty? ? "not called" : after.first["return"].to_s)
          end

          before.each_with_index do |event, index|
            other = after[index]
            next if event["args"] == other["args"] && event["return"] == other["return"]

            return Witness.new(kind: :trace, test: id, input: event["args"],
                               original: event["return"].to_s, mutated: other["return"].to_s)
          end
        end
        nil
      end

      def safe_inspect(value)
        text = value.inspect
        text = text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        text.length > 160 ? "#{text[0, 157]}..." : text
      rescue StandardError
        "#<#{value.class}>"
      end

      def quietly
        previous = $VERBOSE
        $VERBOSE = nil
        yield
      ensure
        $VERBOSE = previous
      end

      def lead_own_group
        Process.setpgid(0, 0)
      rescue SystemCallError, NotImplementedError
        nil
      end

      def kill_process(pid)
        return if pid.nil?

        begin
          Process.kill(:KILL, -pid)
        rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
          nil
        end
        begin
          Process.kill(:KILL, pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end

      def reap(pid)
        return if pid.nil?

        Process.waitpid(pid)
      rescue Errno::ECHILD
        nil
      end

      def close_quietly(io)
        io.close if io && !io.closed?
      rescue IOError
        nil
      end
    end

    # Bounded generated search. It only composes values the project's own tests
    # already use, and runs in a forked child under the campaign deadline. The
    # result is a candidate witness, never a verdict: the child compared both
    # sides before returning it.
    class GeneratedProbe
      MAX_ATTEMPTS = 240

      def initialize(adapter:, source:, mutant:, timeout:)
        @adapter = adapter
        @source = source
        @mutant = mutant
        @timeout = Float(timeout)
      end

      def call
        return nil unless Process.respond_to?(:fork)

        node = enclosing_def
        return nil if node.nil?

        owner, owner_node = owner_for(node)
        return nil if owner.nil?

        method_name = node.name
        params = params_of(node)
        ctor = constructor_of(owner_node)
        seeds = SeedSet.new(@source, @adapter.test_files)
        ctor_combinations = combinations(ctor, seeds, collection: true)
        arg_combinations = combinations(params, seeds, collection: false)
        return nil if ctor_combinations.empty?

        run_child(owner, method_name, ctor_combinations, arg_combinations)
      rescue StandardError, NotImplementedError
        nil
      end

      private

      def enclosing_def
        found = nil
        found_span = nil
        stack = [@source.ast]
        until stack.empty?
          node = stack.pop
          if node.is_a?(Prism::DefNode) &&
             node.location.start_offset <= @mutant.start_offset &&
             @mutant.end_offset <= node.location.end_offset
            span = node.location.end_offset - node.location.start_offset
            if found_span.nil? || span < found_span
              found = node
              found_span = span
            end
          end
          stack.concat(node.compact_child_nodes)
        end
        found
      end

      def owner_for(target)
        stack = [[@source.ast, []]]
        until stack.empty?
          node, owners = stack.pop
          if node.equal?(target)
            return [resolve_owner(owners), owners.last]
          end

          next_owners = owners
          if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode) ||
             node.is_a?(Prism::SingletonClassNode)
            next_owners = owners + [node]
          end
          node.compact_child_nodes.each { |child| stack.push([child, next_owners]) }
        end
        [nil, nil]
      end

      # `owners` is the lexical chain, outermost first. Joining the path is what
      # makes `Shop::Pricing` resolve; a single constant_path is only the last
      # segment of a nested class.
      def resolve_owner(owners)
        return nil if owners.empty?

        names = owners.map do |node|
          return nil if node.is_a?(Prism::SingletonClassNode)

          @source.slice(node.constant_path).to_s.sub(/\A::/, "")
        end
        name = names.reject(&:empty?).join("::")
        return nil if name.empty? || name == "self"

        name.split("::").reduce(Object) { |scope, part| scope.const_get(part) }
      rescue NameError
        nil
      end

      def constructor_of(owner_node)
        return { positional: [], keywords: [] } if owner_node.nil?

        stack = [owner_node]
        until stack.empty?
          node = stack.pop
          if node.is_a?(Prism::DefNode) && node.name == :initialize
            return params_of(node)
          end
          stack.concat(node.compact_child_nodes)
        end
        { positional: [], keywords: [] }
      end

      def params_of(node)
        parameters = node.parameters
        return { positional: [], keywords: [] } if parameters.nil?

        positional = []
        positional.concat(parameters.requireds.map(&:name)) if parameters.respond_to?(:requireds)
        positional.concat(parameters.optionals.map(&:name)) if parameters.respond_to?(:optionals)
        positional.concat(parameters.posts.map(&:name)) if parameters.respond_to?(:posts)
        keywords = parameters.respond_to?(:keywords) ? parameters.keywords.map(&:name) : []
        { positional: positional.compact, keywords: keywords.compact }
      end

      def combinations(params, seeds, collection:)
        positional = Array(params[:positional])
        keywords = Array(params[:keywords])
        lists = positional.map { |name| values_for(name, seeds, collection: collection) }
        return [[[], {}]] if lists.empty? && keywords.empty?
        return [] if lists.any?(&:empty?)

        combos = lists.reduce([[]]) do |prefixes, values|
          prefixes.flat_map { |prefix| values.map { |value| prefix + [value] } }.first(MAX_ATTEMPTS)
        end
        return combos.map { |args| [args, {}] } if keywords.empty?

        keyword_seed = seeds.scalars.first(2)
        combos.flat_map do |args|
          keyword_seed.map { |value| [args, keywords.to_h { |name| [name, value] }] }
        end.first(MAX_ATTEMPTS)
      end

      def values_for(name, seeds, collection:)
        if collection && name.to_s.match?(/items|list|rows|values|entries|records|args|pairs|elements/)
          seeds.collections + [[]]
        else
          seeds.scalars
        end
      end

      def run_child(owner, method_name, ctor_combinations, arg_combinations)
        reader, writer = IO.pipe
        pid = fork do
          reader.close
          lead_own_group
          result = attempt(owner, method_name, ctor_combinations, arg_combinations)
          Marshal.dump(result, writer)
          writer.close
          exit!(0)
        end

        writer.close
        ready = IO.select([reader], nil, nil, @timeout)
        return nil if ready.nil?

        Marshal.load(reader)
      rescue EOFError, ArgumentError, TypeError
        nil
      ensure
        kill_process(pid) if defined?(pid) && pid
        reap(pid) if defined?(pid) && pid
        close_quietly(reader)
      end

      def attempt(owner, method_name, ctor_combinations, arg_combinations)
        previous = $VERBOSE
        $VERBOSE = nil
        singleton = false
        if owner.is_a?(Module) && !owner.is_a?(Class)
          begin
            original_method = owner.method(method_name)
            singleton = true
          rescue NameError
            return nil
          end
        else
          begin
            original_method = owner.instance_method(method_name)
          rescue NameError
            begin
              original_method = owner.method(method_name)
              singleton = true
            rescue NameError
              return nil
            end
          end
        end
        original_init = begin
          owner.instance_method(:initialize)
        rescue NameError
          nil
        end

        absolute = File.expand_path(@source.rel_path)
        TOPLEVEL_BINDING.eval(@mutant.splice(@source.text), absolute, 1)

        changed_method = if singleton
                           owner.method(method_name)
                         else
                           owner.instance_method(method_name)
                         end
        changed_init = begin
          owner.instance_method(:initialize)
        rescue NameError
          nil
        end

        ctor_combinations.each do |ctor_args, ctor_keywords|
          arg_combinations.each do |args, keywords|
            call_args = args + (keywords.empty? ? [] : [keywords])
            before = invoke(owner, original_method, original_init, singleton,
                            ctor_args, ctor_keywords, call_args)
            after = invoke(owner, changed_method, changed_init, singleton,
                           ctor_args, ctor_keywords, call_args)
            next if before == after

            input = describe_input(ctor_args, ctor_keywords, call_args)
            return Witness.new(kind: :generated, test: nil, input: input,
                               original: describe_result(before), mutated: describe_result(after))
          end
        end
        nil
      rescue StandardError
        nil
      ensure
        $VERBOSE = previous if defined?(previous)
      end

      def invoke(owner, method, init, singleton, ctor_args, ctor_keywords, args)
        if singleton || owner.is_a?(Module) && !owner.is_a?(Class)
          return capture { method.call(*args) }
        end

        object = owner.allocate
        if init.nil?
          return [:skip, "no constructor"] unless ctor_args.empty? && ctor_keywords.empty?
        elsif init.owner == BasicObject
          return [:skip, "no custom constructor"] unless ctor_args.empty? && ctor_keywords.empty?
        else
          init.bind(object).call(*ctor_args, **ctor_keywords)
        end
        capture { method.bind(object).call(*args) }
      rescue StandardError => e
        [:raise, "#{e.class}: #{e.message}"]
      end

      def capture
        [:ok, safe_inspect(yield)]
      rescue StandardError => e
        [:raise, "#{e.class}: #{e.message}"]
      end

      def describe_input(ctor_args, ctor_keywords, args)
        parts = []
        parts << "new(#{ctor_args.map(&:inspect).join(", ")})" unless ctor_args.empty?
        parts << "new(**#{ctor_keywords.inspect})" unless ctor_keywords.empty?
        parts << "call(#{args.map(&:inspect).join(", ")})" unless args.empty?
        parts.empty? ? "(no input)" : parts.join(".")
      end

      def describe_result(result)
        status, value = result
        status == :ok ? value.to_s : value.to_s
      end

      def safe_inspect(value)
        text = value.inspect
        text.length > 160 ? "#{text[0, 157]}..." : text
      rescue StandardError
        "#<#{value.class}>"
      end

      def lead_own_group
        Process.setpgid(0, 0)
      rescue SystemCallError, NotImplementedError
        nil
      end

      def kill_process(pid)
        Process.kill(:KILL, -pid)
      rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
        nil
      ensure
        begin
          Process.kill(:KILL, pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end

      def reap(pid)
        Process.waitpid(pid)
      rescue Errno::ECHILD
        nil
      end

      def close_quietly(io)
        io.close if io && !io.closed?
      rescue IOError
        nil
      end
    end

    # Values the project's own tests and source already name. The search never
    # invents a domain; it tries the literals that are on disk.
    class SeedSet
      NUMERIC = [0, 1, 2, 3, 5, 9, 10, 50].freeze
      # Values a boundary test would try even when no test file names them.
      # They are the difference between "the suite never named this case" and
      # "the search only replayed the suite's own literals".
      BOUNDARY = [:unknown, :invalid, :missing, "unknown", nil, true, false].freeze

      attr_reader :scalars, :collections

      def initialize(source, test_files)
        @scalars = []
        @collections = []
        ([source] + Array(test_files).filter_map { |path| read_source(path) }).each do |item|
          collect(item)
        end
        @scalars = (BOUNDARY + @scalars + NUMERIC).uniq.first(40)
        @collections = expand_collections(@collections).first(24)
      end

      private

      def read_source(path)
        Source.new(path.to_s, File.read(path))
      rescue StandardError
        nil
      end

      def collect(source)
        stack = [source.ast]
        until stack.empty?
          node = stack.pop
          case node
          when Prism::IntegerNode, Prism::FloatNode
            @scalars << node.value
          when Prism::StringNode, Prism::SymbolNode
            @scalars << node.unescaped
          when Prism::TrueNode then @scalars << true
          when Prism::FalseNode then @scalars << false
          when Prism::NilNode then @scalars << nil
          when Prism::ArrayNode, Prism::HashNode
            value = literal_value(node)
            @collections << value unless value.nil?
          end
          stack.concat(node.compact_child_nodes)
        end
      end

      # A test's own array is one point in the domain. The interesting neighbours
      # are the array concatenated with itself and the same hashes with one
      # numeric value stepped, which is how a branch just outside the test's
      # input gets reached without inventing a value nobody wrote down.
      def expand_collections(values)
        expanded = []
        values.uniq.each do |value|
          expanded << value
          next unless value.is_a?(Array)

          expanded << value + value
          value.each do |item|
            next unless item.is_a?(Hash)

            item.each do |key, number|
              next unless number.is_a?(Numeric)

              [number - 1, number + 1, 5, 9, 10].uniq.each do |replacement|
                expanded << value.map { |row| row.equal?(item) ? row.merge(key => replacement) : row }
              end
            end
          end
        end
        expanded.uniq
      end

      def literal_value(node)
        return nil unless literal_container?(node)

        eval(node.slice)
      rescue StandardError
        nil
      end

      def literal_container?(node)
        case node
        when Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::SymbolNode,
             Prism::TrueNode, Prism::FalseNode, Prism::NilNode
          true
        when Prism::ArrayNode
          node.elements.all? { |child| literal_container?(child) }
        when Prism::HashNode
          node.elements.all? do |element|
            element.is_a?(Prism::AssocNode) && literal_container?(element.key) &&
              literal_container?(element.value)
          end
        else
          false
        end
      end
    end
  end
end
