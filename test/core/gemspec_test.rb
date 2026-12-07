# frozen_string_literal: true

require_relative "../test_helper"

# The packaging contract: Prism is only bundled from Ruby 3.3, and the gem
# promises no runtime dependencies, so 3.3 is the floor. A future edit that
# lowers the floor would make a 3.2 install fail at `require "prism"`.
class GemspecTest < Minitest::Test
  SPEC = Gem::Specification.load(File.expand_path("../../sabaku.gemspec", __dir__))

  def test_requires_ruby_33_or_newer
    refute_nil SPEC
    assert_equal Gem::Requirement.new(">= 3.3"), SPEC.required_ruby_version
  end

  def test_has_no_runtime_dependencies
    assert_empty SPEC.runtime_dependencies
  end
end
