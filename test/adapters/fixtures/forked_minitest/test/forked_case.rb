# frozen_string_literal: true

require "minitest/autorun"

class ForkedResultTest < Minitest::Test
  def run
    IO.pipe do |reader, writer|
      pid = fork do
        reader.close
        Marshal.dump(super, writer)
        exit!(0)
      end
      writer.close
      Marshal.load(reader)
    ensure
      Process.wait(pid) if pid
    end
  end

  def test_assertion_failure
    flunk "child assertion failed"
  end

  def test_unexpected_error
    raise RuntimeError, "unexpected child error"
  end

  def test_pass
    assert true
  end

  def test_skip
    skip "not run"
  end
end
