# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "open3"

require_relative "../test_helper"
require "sabaku/runtime/first_load"

# The loader that applies a mutation at the target's first load. These tests run
# in the suite's own process, so each one resets the current loader and the
# load path it touched.
class FirstLoadTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("sabaku-first-load")
    @lib = File.join(@dir, "lib")
    FileUtils.mkdir_p(@lib)
    @path = File.join(@lib, "first_load_probe.rb")
    File.write(@path, <<~RUBY)
      module FirstLoadProbe
        def self.value
          1
        end
      end
    RUBY
    @before_features = $LOADED_FEATURES.dup
    @before_path = $LOAD_PATH.dup
    $LOAD_PATH.unshift(@lib)
  end

  def teardown
    Sabaku::Runtime::FirstLoad.current = nil
    $LOADED_FEATURES.replace(@before_features)
    $LOAD_PATH.replace(@before_path)
    FileUtils.remove_entry(@dir) if File.exist?(@dir)
  end

  def loader(source = nil)
    source ||= File.read(@path).sub("1", "2")
    Sabaku::Runtime::FirstLoad.new(target: @path, source: source, root: @dir,
                                     shim_dir: @dir).install
  end

  def test_a_require_loads_the_mutated_source_once
    instance = loader

    assert require("first_load_probe")
    assert instance.applied?
    assert_equal 2, FirstLoadProbe.value
    assert_includes $LOADED_FEATURES, @path
  end

  def test_an_autoload_is_redirected_to_the_shim
    instance = loader
    holder = Module.new
    holder.autoload(:FirstLoadProbe, "first_load_probe")

    assert_equal 2, holder.const_get(:FirstLoadProbe).value
    assert instance.applied?
    refute_empty instance.redirected_autoloads
    assert_equal [:FirstLoadProbe], instance.redirected_autoloads.map(&:last)
  end

  def test_a_require_of_another_file_is_not_intercepted
    instance = loader
    File.write(File.join(@lib, "other_probe.rb"), "OTHER_PROBE = 1\n")

    assert require("other_probe")
    refute instance.applied?
    refute_includes $LOADED_FEATURES, @path
  end

  def test_a_file_loaded_before_install_is_named
    require "first_load_probe"
    instance = loader

    refute instance.applied?
    assert instance.loaded_without_apply?
  end

  # Ruby 3.4's Gem::BUNDLED_GEMS.replace_require aliases Kernel#require, and
  # Bundler runs it when it requires a bundled gem. The alias copies this hook
  # and the wrapper calls the copy with Kernel as the receiver, where a `super`
  # chain from a prepended module ends. Run it in a child: the aliasing would
  # poison this process for every later test.
  def test_the_require_hook_survives_bundled_gems_aliasing
    script = <<~RUBY
      require "tmpdir"
      require "sabaku/runtime/first_load"
      dir = Dir.mktmpdir
      File.write(File.join(dir, "hook_probe.rb"), "HOOK_PROBE = :loaded\n")
      $LOAD_PATH.unshift(dir)
      loader = Sabaku::Runtime::FirstLoad.new(target: File.join(dir, "missing.rb"),
                                              source: "", root: dir)
      loader.install
      Kernel.send(:alias_method, :sabaku_bundled_no_warning_require, :require)
      Kernel.send(:define_method, :require) do |name|
        Kernel.send(:sabaku_bundled_no_warning_require, name)
      end
      Kernel.send(:private, :require)
      Kernel.send(:sabaku_bundled_no_warning_require, "hook_probe")
      raise "the feature did not load" unless HOOK_PROBE == :loaded
      puts "ok"
    RUBY
    lib = File.expand_path("../../lib", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)

    assert status.success?, "the require hook broke when RubyGems aliased it: #{err}"
    assert_equal "ok\n", out
  end

  def test_require_runs_a_wrapper_installed_during_boot
    script = <<~RUBY
      require "sabaku/runtime/first_load"
      Sabaku::Runtime::FirstLoad.new(target: File.join(Dir.pwd, "missing.rb"),
                                     source: "", root: Dir.pwd).install
      module Kernel
        alias_method :original_require_for_probe, :require

        def require(feature)
          if feature == "implicit_namespace"
            Object.const_set(:ImplicitNamespace, Module.new)
            true
          else
            original_require_for_probe(feature)
          end
        end
        private :require
      end
      Object.autoload(:ImplicitNamespace, "implicit_namespace")
      raise "autoload bypassed the wrapper" unless ImplicitNamespace.is_a?(Module)
      require "ostruct"
      raise "ordinary require failed through alias" unless defined?(OpenStruct)
      puts "ok"
    RUBY
    lib = File.expand_path("../../lib", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)

    assert status.success?, "the require hook bypassed or broke the boot wrapper: #{err}"
    assert_equal "ok\n", out
  end

  def test_a_file_the_project_never_loads_is_applied_explicitly
    instance = loader

    refute instance.applied?
    refute instance.loaded_without_apply?
    assert instance.apply
    assert_equal 2, FirstLoadProbe.value
  end
end
