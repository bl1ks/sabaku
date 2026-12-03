# frozen_string_literal: true

# Generates the benchmark project: the same shape and bytes on every run, so two
# checkouts measure the same workload.
require "fileutils"

module Bench
  module Gen
    DEFAULTS = {
      dir: File.expand_path("project", __dir__),
      files: 40,
      methods: 8,
      tests: 15,
      setup_work: 300
    }.freeze

    module_function

    def call(**overrides)
      opts = DEFAULTS.merge(overrides)
      dir = opts[:dir]
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(File.join(dir, "lib", "app"))
      FileUtils.mkdir_p(File.join(dir, "test"))

      opts[:files].times do |f|
        File.write(File.join(dir, "lib", "app", "mod_#{format("%02d", f)}.rb"), lib_source(f, opts))
        File.write(File.join(dir, "test", "mod_#{format("%02d", f)}_test.rb"), test_source(f, opts))
      end
      File.write(File.join(dir, "test", "helper.rb"), helper_source)
      dir
    end

    def lib_source(f, opts)
      methods = Array.new(opts[:methods]) do |m|
        <<~RUBY
          def self.calc_#{m}(a, b)
            sum = a + #{m} + b
            doubled = sum * 2
            return sum if doubled > #{m * 10}
            return b if sum.negative?

            doubled - #{m}
          end
        RUBY
      end
      "module App\n  module Mod#{format("%02d", f)}\n#{methods.join.gsub(/^/, "    ")}  end\nend\n"
    end

    def helper_source
      <<~RUBY
        require "minitest/autorun"
        $LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
        Dir[File.expand_path("../lib/app/*.rb", __dir__)].sort.each { |file| require file }

        # The expected value, written independently of lib/app so a mutant that
        # changes the arithmetic fails an assertion instead of being killed by
        # nothing.
        module Oracle
          module_function

          def calc(index, a, b)
            sum = a + index + b
            doubled = sum * 2
            return sum if doubled > index * 10
            return b if sum.negative?

            doubled - index
          end
        end
      RUBY
    end

    def test_source(f, opts)
      tests = Array.new(opts[:tests]) do |t|
        m = t % opts[:methods]
        <<~RUBY
          def test_#{t}
            a = #{t} + 1
            b = #{f} + #{t}
            assert_equal Oracle.calc(#{m}, a, b), App::Mod#{format("%02d", f)}.calc_#{m}(a, b)
          end
        RUBY
      end
      # Setup work stands in for the fixtures a real suite carries: it costs the
      # same whether the test is sampled serially or run for one mutant.
      <<~RUBY
        require_relative "helper"

        class Mod#{format("%02d", f)}Test < Minitest::Test
          def setup
            @payload = Array.new(#{opts[:setup_work]}) { |i| (i * 7).to_s }
          end

        #{tests.join.gsub(/^/, "  ")}end
      RUBY
    end
  end
end
