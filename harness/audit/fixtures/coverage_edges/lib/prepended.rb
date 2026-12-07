# frozen_string_literal: true

module CoverageEdges
  module Greeting
    def greet = "hello"
  end

  class Base
    def greet = "base"
  end

  class Child < Base
    prepend Greeting
  end
end
