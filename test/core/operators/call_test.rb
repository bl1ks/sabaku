# frozen_string_literal: true

require_relative "../../test_helper"
require_relative "../support"

class CallTest < Minitest::Test
  include CoreTestSupport

  def replacements(text)
    built = source(text)
    mutants_for(built, :call).map { |mutant| mutant.splice(text) }
  end

  def test_receiver_removal_leaves_the_receiver_expression
    assert_includes replacements("x.first\n"), "x\n"
  end

  def test_naked_selector_sends_to_self
    assert_includes replacements("x.first\n"), "first\n"
  end

  # The parens do not change which call runs, so this rewrite is a guaranteed
  # survivor: it either wastes the line's budget or displaces a real mutant.
  def test_a_receiverless_call_is_not_rewritten_to_itself
    assert_empty replacements(<<~RUBY)
      exec <<~SQL
        select 1
      SQL
    RUBY
    refute_includes replacements("notify *rows\n"), "notify(*rows)\n"
    refute_includes replacements("render layout: false\n"), "render(layout: false)\n"
  end

  def test_argument_deletion_and_nil_substitution
    text = "f(a, b)\n"
    assert_includes replacements(text), "f\n"
    assert_includes replacements(text), "f(a)\n"
    assert_includes replacements(text), "f(b)\n"
    assert_includes replacements(text), "f(nil, b)\n"
    assert_includes replacements(text), "f(a, nil)\n"
  end

  def test_a_single_argument_takes_the_call_place
    assert_includes replacements("sanitize(value)\n"), "value\n"
    assert_empty replacements("sanitize(a, b)\n").select { |result| result == "a\n" }
  end

  def test_argument_propagation_is_skipped_when_a_block_is_attached
    refute_includes replacements("each(value) { |v| v }\n"), "value\n"
  end

  def test_keyword_messages_never_go_naked
    assert_empty replacements("x.class\n").select { |text| text.strip == "class" }
  end

  def test_heredoc_arguments_are_left_alone
    text = "f(<<~SQL, 1)\n  select 1\nSQL\n"

    assert_empty replacements(text).select { |result| result.include?("<<~SQL") }
  end

  def test_safe_navigation_and_unparsable_source
    assert_empty replacements("a&.foo\n")
    # A file that does not parse has no offsets to mutate, so Source refuses it
    # outright rather than letting the operators walk a repaired tree.
    error = assert_raises(Sabaku::Error) { source("f(\n") }
    assert_includes error.message, "test/subject.rb:1"
    assert_includes error.message, "does not parse"
  end

  def test_sorbet_runtime_calls_keep_their_shape
    sources = [
      "T.let(value, String)\n",
      "T.must(value)\n",
      "T.cast(value, Integer)\n",
      "::T.must(value)\n",
      "::T::Configuration.default_checked_level = :always\n",
      "T::Configuration.default_checked_level = :always\n"
    ]
    sources.each do |text|
      assert_empty replacements(text), "expected no call mutant for #{text.inspect}"
    end
  end

  def test_sorbet_struct_declarations_keep_their_shape
    assert_empty replacements(<<~RUBY)
      class Money < ::T::Struct
        prop :currency, String, default: "JPY"
        const :cents, Integer
      end
    RUBY
  end

  def test_ordinary_calls_named_like_struct_declarations_are_mutated
    refute_empty replacements("prop :currency, String, default: \"JPY\"\n")
    refute_empty replacements(<<~RUBY)
      class Money < T::Struct
        def currency
          const :currency, String
        end
      end
    RUBY
  end

  def test_a_call_on_a_domain_t_something_is_still_mutated
    refute_empty replacements("Tax.rate(income)\n")
    refute_empty replacements("Tee.size\n")
  end

  def test_every_replacement_parses
    sources = [
      "x.slice(1, 2) { |v| v }\n",
      "foo(bar)\n",
      "self.call(a: 1, b: 2)\n",
      "obj.method do |x|\n  x\nend\n"
    ]
    sources.each do |text|
      built = source(text)
      assert_mutants_parse(built, mutants_for(built, :call))
    end
  end
end
