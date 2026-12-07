# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"

# The gap command end to end on the weak calc fixture: one demonstrated witness
# and one removal-verified test are the minimum that makes the report useful.
class GapTest < Minitest::Test
  include FixtureHelper

  BIN = File.expand_path("../../bin/sabaku", __dir__)

  def run_gap(*args)
    out, err, status = Open3.capture3(
      { "SABAKU_NO_CACHE" => "1" },
      RbConfig.ruby, BIN, "gap", "lib", "--report=json", *args,
      chdir: fixture_path("minitest_calc")
    )
    [status.exitstatus, out, err]
  end

  def test_gap_demonstrates_a_witness_and_verifies_a_deletion
    code, out, err = run_gap("--witness=search", "--verify-excess=all")

    assert_equal 0, code, err
    payload = JSON.parse(out.lines.last)
    assert_operator payload.dig("summary", "demonstrated"), :>, 0
    assert_operator payload.dig("summary", "removable_verified"), :>, 0
    assert_equal 0, payload.dig("summary", "mismatches")

    witness = payload["missing"].find { |row| row["status"] == "demonstrated" }["witness"]
    refute_equal witness["original"], witness["mutated"]
    assert_includes %w[weak trace generated], witness["kind"]

    verified = payload["excess"].select { |row| row["verification"] == "verified" }
    assert verified.all? { |row| row["details"].to_s.include?("unchanged") }
  end

  def test_gap_help_names_the_new_flags
    out, err, status = Open3.capture3(RbConfig.ruby, BIN, "gap", "--help",
                                      chdir: fixture_path("minitest_calc"))

    assert_equal 0, status.exitstatus, err
    assert_includes out, "--witness=MODE"
    assert_includes out, "--verify-excess=MODE"
  end
end
