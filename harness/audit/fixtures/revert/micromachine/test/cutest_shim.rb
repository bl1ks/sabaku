# frozen_string_literal: true

require "minitest"

class Minitest::Test
  alias assert_raise assert_raises unless method_defined?(:assert_raise)
end

# The benchmark's project is a real cutest suite. This shim maps cutest's
# `setup`/`test` pair onto one Minitest::Test subclass per setup block, so the
# detector's minitest adapter can run the original assertions unchanged.
module CutestShim
  @counter = 0
  class << self
    def scope_for(setup_block)
      klass = Class.new(Minitest::Test)
      @counter += 1
      Object.const_set("CutestScope#{@counter}", klass)
      klass.define_method(:setup) do
        @cutest_subject = instance_exec(&setup_block)
      end
      klass
    end
  end
end

def setup(&block)
  @cutest_scope = CutestShim.scope_for(block)
end

def test(name, &block)
  @cutest_scope ||= CutestShim.scope_for(proc {})
  method_name = "test_#{name.gsub(/[^a-zA-Z0-9]+/, "_").downcase}"
  @cutest_scope.define_method(method_name) do
    instance_exec(@cutest_subject, &block)
  end
end
