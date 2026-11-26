# typed: strict
# frozen_string_literal: true

# A T::Struct: sorbet-runtime refuses to define a prop twice, so this file
# cannot be re-evaluated in a forked child. The runner falls back to a fresh
# process per mutant and applies the mutation when Rails autoloads the file.
class Money < T::Struct
  extend T::Sig

  const :cents, Integer
  prop :currency, String, default: "JPY"

  sig { returns(String) }
  def format
    "#{cents} #{currency}"
  end
end
