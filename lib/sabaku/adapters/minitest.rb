# frozen_string_literal: true

require_relative "../errors"

module Sabaku
  module Adapters
    # Runs a minitest project: loads its test files once, then runs exact test
    # ids in this process.
    #
    # Contract:
    #
    #   MinitestAdapter.new -> adapter
    #   adapter.preload!    -> loads the framework + project tests once
    #   adapter.test_ids    -> Array[String], stable native ids
    #   adapter.run(ids)    -> Outcome(ok:, failed_id:, error:)
    #   adapter.sweep(ids)  -> Sweep(failed_ids:)
    #
    # `preload!` followed by repeated `run(ids)` in forked children is the fast
    # path. `run` must never raise for an ordinary test failure and must never
    # call `exit`; it runs exactly the ids it is given, in the current process.
    #
    # Verified against the container's minitest 6.1.0, which differs from
    # minitest 5 in ways this file depends on:
    #
    #   * Minitest::Runnable.run_one_method no longer exists
    #   * Minitest::Runnable.run(klass, method, reporter) still exists, but a
    #     direct `klass.new(method).run` already returns a Minitest::Result,
    #     so no raising reporter plumbing is needed.
    #   * Minitest::Test#run takes no arguments (minitest 5 took a reporter).
    #   * Reporter classes are Minitest::AbstractReporter / CompositeReporter /
    #     SummaryReporter / ProgressReporter; Minitest::Test has no `reporter=`.
    #
    # `klass.new(method).run` is silent and returns the Result, so the subset
    # runner is just: run each instance, inspect `failures`.
    class MinitestAdapter
      Outcome = Data.define(:ok, :failed_id, :error, :assertions) do
        def initialize(ok:, failed_id: nil, error: nil, assertions: 0)
          super(ok: ok ? true : false, failed_id: failed_id, error: error,
                assertions: Integer(assertions))
        end

        def ok?
          ok
        end

        def failed?
          !ok
        end
      end

      Sweep = Data.define(:failed_ids) do
        def killed? = !failed_ids.empty?
      end

      TestRun = Data.define(:failed, :error, :assertions) do
        def initialize(failed:, error: nil, assertions: 0)
          super(failed: failed ? true : false, error: error, assertions: Integer(assertions))
        end

        def failed? = failed
      end
      private_constant :TestRun

      # The default suite shape: the app's own tests, plus the tests a packwerk
      # package keeps beside its code, including nested packages. Rails' runner walks
      # `test/**/*_test.rb` unless it is given paths, so a project whose suites
      # live in packages would otherwise load no tests and every mutant would be
      # reported uncovered.
      MINITEST_GLOB = "{test,packs/**/test}/**/*_test.rb"

      attr_reader :root

      def initialize
        # The project root is the current working directory; the adapter never
        # assumes the library checkout is the project.
        @root = Dir.pwd
        @preloaded = false
      end

      def preload!
        return self if @preloaded
        raise @discovery_error if @discovery_error

        @root = Dir.pwd
        setup_load_path!
        require "minitest"
        ::Minitest.seed ||= 0

        files = test_files
        registry_before = ::Minitest::Runnable.runnables.dup
        load_without_autorun(files)

        classes = discover_test_classes(files, registry_before)
        @id_to_pair = {}
        @test_ids = []
        labels = Hash.new(0)
        classes.each do |klass|
          base = safe_class_name(klass)
          # Two describes can carry one description; the second needs its own
          # label or the later class would overwrite the earlier class's ids.
          labels[base] += 1
          label = labels[base] == 1 ? base : "#{base}~#{labels[base]}"
          test_methods_for(klass).each do |method_name|
            id = "#{label}##{method_name}"
            @test_ids << id
            @id_to_pair[id] = [klass, method_name]
          end
        end
        @test_ids.sort!
        @test_ids.uniq!

        if @test_ids.empty?
          # Minitest registers classes even if they have no runnable methods.
          unregister_test_classes(classes | (::Minitest::Runnable.runnables - registry_before))
          raise TestDiscoveryError,
                "no runnable minitest tests found in matched files under #{root}; " \
                "check your test definitions and SABAKU_TEST_GLOB"
        end

        # A preloaded minitest project must not leak its test classes into the
        # embedding process: minitest/autorun installs an at_exit hook which
        # would otherwise run the whole suite again (and again) at exit. The
        # adapter owns these classes now; `run` uses @id_to_pair.
        unregister_test_classes(classes)

        @preloaded = true
        self
      rescue TestDiscoveryError => e
        # Preparing the next mutant can ask for test IDs again. Do not rerun the suite's load hooks.
        @discovery_error = e
        raise
      end

      def test_ids
        ensure_preloaded!
        @test_ids.dup
      end

      def run(ids)
        ensure_preloaded!

        total = 0
        Array(ids).each do |raw_id|
          id = raw_id.to_s
          ran = run_one(id)
          total += ran.assertions
          if ran.failed?
            return Outcome.new(ok: false, failed_id: id, error: ran.error, assertions: total)
          end
        end

        Outcome.new(ok: true, failed_id: nil, error: nil, assertions: total)
      end

      # Every id runs, whatever the earlier ones did. `run` and `sweep` share `run_one`, so the
      # two never disagree about which ids fail.
      def sweep(ids)
        ensure_preloaded!

        Sweep.new(failed_ids: Array(ids).map(&:to_s).select { |id| run_one(id).failed? })
      end

      def preloaded?
        @preloaded
      end

      # [absolute path, line] of the method that backs a test id. The gap audit reads
      # the method's source to tell a narrow `assert_raises(Error, /message/)` from a
      # broad one; an unknown id has no location.
      def test_location(id)
        pair = @id_to_pair && @id_to_pair[id.to_s]
        return nil unless pair

        klass, method_name = pair
        klass.instance_method(method_name).source_location
      rescue NameError
        nil
      end

      # The files this adapter will load, discovered without loading anything. The
      # runner fingerprints them for the result cache, so a test that changed
      # invalidates the verdicts it produced.
      def test_files
        @test_files ||= discover_test_files(MINITEST_GLOB)
      end

      def inspect
        "#<#{self.class} root=#{root.inspect} ids=#{@test_ids&.size.inspect}>"
      end

      protected

      # `<project>/lib` and `<project>/test` are the load-path roots the fixtures
      # and real projects expect. Only existing directories are added, and only
      # once, so repeated preloads do not grow $LOAD_PATH.
      def setup_load_path!
        %w[lib test].each do |dir|
          path = File.join(root, dir)
          next unless File.directory?(path)
          next if $LOAD_PATH.include?(path)

          $LOAD_PATH.unshift(path)
        end
      end

      # ENV["SABAKU_TEST_GLOB"] overrides the framework default.
      def discover_test_files(default_glob)
        pattern = ENV["SABAKU_TEST_GLOB"]
        pattern = default_glob if pattern.nil? || pattern.empty?
        files = Dir.glob(File.expand_path(pattern, root)).select { |file| File.file?(file) }.sort
        raise TestDiscoveryError, "no minitest files matched #{pattern.inspect} under #{root}" if files.empty?

        files
      end

      def repo_relative(path)
        absolute = File.expand_path(path)
        prefix = root.end_with?("/") ? root : "#{root}/"
        absolute.start_with?(prefix) ? absolute[prefix.length..] : absolute
      end

      private

      def ensure_preloaded!
        return if @preloaded

        raise Sabaku::Error, "minitest adapter used before #preload!"
      end

      # -> TestRun. The error is set only for an unexpected exception; an assertion
      # failure leaves it nil. Assertions are counted whether the test passed or not.
      def run_one(id)
        pair = @id_to_pair[id]
        unless pair
          return TestRun.new(failed: true,
                             error: Sabaku::Error.new("unknown minitest test id #{id.inspect}"))
        end

        klass, method_name = pair
        # Active Support's isolation runs the test in a fork. The returned
        # result records failures that the parent instance never sees.
        begin
          result = klass.new(method_name).run
          assertions = result.respond_to?(:assertions) ? result.assertions : 0
          return TestRun.new(failed: false, assertions: assertions) if result.passed? || result.skipped?

          failure = result.failures.first
          # An assertion failure is identified by failed_id; only an unexpected
          # exception carries an Exception worth reporting separately.
          TestRun.new(failed: true,
                      error: failure.is_a?(::Minitest::UnexpectedError) ? failure.error : nil,
                      assertions: assertions)
        rescue Exception => e # rubocop:disable Lint/RescueException
          TestRun.new(failed: true, error: e)
        end
      end

      # Load the project's test files while making `require "minitest/autorun"`
      # a no-op for the duration. In a fresh CLI process this keeps minitest's
      # global at_exit suite-runner from being installed at all. In our own test
      # process autorun is already installed, and unregistering the loaded
      # classes (below) keeps that existing at_exit from running the fixture.
      def load_without_autorun(files)
        # minitest 5.25 (Ruby 3.4's bundled version) has no `installed_at_exit?`, so the
        # guard is feature-detected rather than version-sniffed. Without it, preloading a
        # project under 5.x crashed before a single mutant ran.
        suppress = !::Minitest.installed_at_exit? if ::Minitest.respond_to?(:installed_at_exit?)
        singleton = ::Minitest.singleton_class
        if suppress
          singleton.send(:alias_method, :__mutation_saved_autorun, :autorun)
          singleton.send(:define_method, :autorun) { nil }
        end

        files.each do |file|
          load file
        rescue Exception => e # rubocop:disable Lint/RescueException
          raise e if e.is_a?(Interrupt)

          raise Sabaku::Error,
                "failed to load #{repo_relative(file)}: #{e.class}: #{e.message}"
        end
      ensure
        if suppress
          singleton.send(:alias_method, :autorun, :__mutation_saved_autorun)
          singleton.send(:remove_method, :__mutation_saved_autorun)
        end
      end

      def test_methods_for(klass)
        klass.runnable_methods.map(&:to_s).sort.uniq
      rescue StandardError, NotImplementedError
        klass.methods_matching(/^test_/).map(&:to_s).sort.uniq
      end

      # Find every test class whose test methods live in the files we just
      # loaded. The ObjectSpace pass makes a second preload of an
      # already-defined test file work even though re-opening a class does not
      # fire Minitest::Runnable.inherited again.
      def discover_test_classes(test_files, registry_before)
        file_set = test_files.map { |file| File.expand_path(file) }
        candidates = ::Minitest::Runnable.runnables - registry_before

        ::ObjectSpace.each_object(Class) do |klass|
          next unless klass < ::Minitest::Test
          next if safe_class_name(klass).nil?

          methods = test_methods_for(klass)
          next if methods.empty?
          next unless methods.any? { |method| defined_in?(klass, method, file_set) }

          candidates << klass
        end

        # Minitest::Spec only exists once minitest/spec is loaded; a Rails
        # test_helper requires minitest but not minitest/spec, so naming the
        # constant unconditionally raises NameError during preload.
        spec = defined?(::Minitest::Spec) ? ::Minitest::Spec : nil

        candidates
          .select { |klass| klass.is_a?(Class) && klass < ::Minitest::Test }
          .reject { |klass| klass == ::Minitest::Test || klass == spec }
          .reject { |klass| safe_class_name(klass).nil? || test_methods_for(klass).empty? }
          .uniq
          .sort_by { |klass| class_sort_key(klass) }
      end

      # Module#name, not Class#name: generators like Faker::Travel::Airport.name raise.
      # `describe` builds an anonymous class whose own #name is the description
      # Minitest prints, and that description is the only identity it has.
      def safe_class_name(klass)
        Module.instance_method(:name).bind_call(klass) || described_name(klass)
      end

      def described_name(klass)
        name = klass.name
        name.is_a?(String) && !name.empty? ? name : nil
      rescue StandardError, NotImplementedError
        nil
      end

      # Two describes may share a description, so the name alone does not order
      # them. The first test method's definition site does, and it is stable.
      def class_sort_key(klass)
        [safe_class_name(klass).to_s, first_test_location(klass)]
      end

      def first_test_location(klass)
        test_methods_for(klass).filter_map do |method_name|
          location = klass.instance_method(method_name).source_location
          "#{location[0]}:#{location[1]}" if location
        rescue NameError
          nil
        end.min.to_s
      end

      def defined_in?(klass, method_name, file_set)
        location = klass.instance_method(method_name).source_location
        return false unless location

        file_set.include?(File.expand_path(location.first))
      rescue NameError
        false
      end

      def unregister_test_classes(classes)
        registry = ::Minitest::Runnable.runnables
        registry.delete_if { |klass| classes.include?(klass) }
      end
    end
  end
end

# The CLI reaches the optional coverage helper through
# `defined?(Adapters::CoverageSampler)` behind a guard, so loading it here makes
# the helper part of the adapter namespace whenever the adapter layer is loaded.
require_relative "coverage_sampler"
