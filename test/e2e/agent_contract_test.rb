# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "json"
require "tmpdir"
require "fileutils"
require "timeout"

# The agent contract through the real binary: the JSON an agent reads, its
# determinism, its exit code, and the two ambiguity fixtures (cache and no
# denominator). The terminal golden is example/README.md, not a second copy.
class AgentContractTest < Minitest::Test
  include FixtureHelper

  BIN = File.expand_path("../../bin/sabaku", __dir__)
  GOLDEN = File.expand_path("../golden/example.agent.json", __dir__)

  def run_cli_at(root, *args, env: {}, timeout: 120)
    out, err, status = nil
    Timeout.timeout(timeout) do
      out, err, status = Open3.capture3(env, RbConfig.ruby, BIN, *args, chdir: root)
    end
    [out, err, status.exitstatus]
  end

  def with_example
    Dir.mktmpdir("sabaku-agent-e2e") do |dir|
      FileUtils.cp_r(File.join(ROOT, "example", "lib"), dir)
      FileUtils.cp_r(File.join(ROOT, "example", "test"), dir)
      yield dir
    end
  end

  def agent(root, *args, env: { "SABAKU_NO_CACHE" => "1" })
    out, err, code = run_cli_at(root, "run", "--report=agent", *args, env: env)
    [JSON.parse(out.lines.last), code, err]
  end

  def clear_state(dir)
    FileUtils.rm_f(File.join(dir, ".sabaku-agent-state.json"))
  end

  def test_the_example_contract_names_both_gaps
    with_example do |dir|
      payload, code, err = agent(dir)
      assert_equal 0, code, err
      assert_equal "sabaku.agent/v1", payload["schema_version"]
      assert_equal "run", payload["command"]
      assert_equal 0, payload["exit_code"]
      assert_equal "partial", payload["status"]
      assert_equal 75.0, payload.dig("score", "value_pct")
      assert_equal 4, payload.dig("score", "denominator")
      assert_equal 1, payload.dig("summary", "not_measured")

      survivor = payload["gaps"]["items"].find { |item| item["status"] == "survived" }
      uncovered = payload["gaps"]["items"].find { |item| item["status"] == "uncovered" }
      assert_equal "not_detected", survivor["reason"]
      assert_equal "executed", survivor["measurement"]
      assert_equal [survivor["tests_run"].first], survivor["tests_passed"]
      refute_empty survivor["tests_run"]
      assert_equal "aor", survivor["operator"]
      assert_equal "subtotal - discount", survivor["original"]
      assert_equal "subtotal % discount", survivor["replacement"]
      refute survivor.key?("message")

      assert_equal "not_run", uncovered["measurement"]
      assert_nil uncovered["reason"]
      assert_equal [], uncovered["tests_run"]
      assert_equal 2, payload.dig("gaps", "total")
      refute payload.dig("gaps", "truncated")
      assert_equal({ "available" => false, "reason" => "no_previous_run" },
                   payload["previous"])
      refute payload.key?("next_actions")
    end
  end

  def test_the_historical_json_shape_is_untouched
    with_example do |dir|
      out, err, code = run_cli_at(dir, "run", "--report=json",
                                  env: { "SABAKU_NO_CACHE" => "1" })
      payload = JSON.parse(out.lines.last)

      assert_equal 0, code, err
      assert_equal "0.1.0", payload["version"]
      assert_equal 0.75, payload["score"]
      assert_equal 5, payload["mutants"]
      assert payload.key?("results")
      refute payload.key?("schema_version")
      refute payload.key?("measurement")
    end
  end

  def test_two_cold_runs_are_byte_identical
    with_example do |dir|
      first, code, err = agent(dir)
      assert_equal 0, code, err
      clear_state(dir)
      second, code, err = agent(dir)
      assert_equal 0, code, err

      assert_equal JSON.generate(first), JSON.generate(second)
    end
  end

  def test_cache_hits_are_not_reported_as_execution
    with_example do |dir|
      first, code, err = agent(dir, env: {})
      assert_equal 0, code, err
      assert_equal 4, first.dig("measurement", "executed")
      assert_equal 0, first.dig("measurement", "cached")

      second, code, err = agent(dir, env: {})
      assert_equal 0, code, err
      assert_equal 0, second.dig("measurement", "executed")
      assert_equal 4, second.dig("measurement", "cached")
      assert second.dig("previous", "available")
      assert_equal 75.0, second.dig("previous", "score_pct", "from")
    end
  end

  def test_min_score_is_in_the_payload
    with_example do |dir|
      payload, code, err = agent(dir, "--min-score=100")

      assert_equal 1, code, err
      assert_equal 1, payload["exit_code"]
      assert_equal 75.0, payload.dig("score", "value_pct")
    end
  end

  def test_an_unmeasured_campaign_has_a_null_score
    Dir.mktmpdir("sabaku-agent-unmeasured") do |dir|
      FileUtils.cp_r(File.join(fixture_path("unmeasured"), "."), dir)
      payload, code, err = agent(dir)

      assert_equal 0, code, err
      assert_equal "not_measured", payload["status"]
      assert_nil payload.dig("score", "value_pct")
      refute payload.dig("score", "measured")
      assert_equal 0, payload.dig("summary", "measured")
      assert_equal 2, payload.dig("summary", "not_measured")
    end
  end

  def test_limit_reports_truncation_and_the_full_total
    with_example do |dir|
      payload, code, err = agent(dir, "--limit=1")

      assert_equal 0, code, err
      assert_equal 1, payload.dig("summary", "mutants")
      assert_equal 5, payload.dig("summary", "mutants_total")
      assert payload.dig("summary", "truncated")
    end
  end

  def test_list_uses_the_same_envelope
    with_example do |dir|
      out, err, code = run_cli_at(dir, "list", "--report=agent", "--limit=2")
      payload = JSON.parse(out.lines.last)

      assert_equal 0, code, err
      assert_equal "sabaku.agent/v1", payload["schema_version"]
      assert_equal "list", payload["command"]
      assert_equal "not_run", payload["status"]
      assert_equal 5, payload.dig("mutants", "total")
      assert_equal 2, payload.dig("mutants", "items").size
      assert payload.dig("mutants", "truncated")
      assert_equal "not_run", payload.dig("mutants", "items", 0, "status")
    end
  end

  def test_gap_uses_the_same_envelope
    with_example do |dir|
      out, err, code = run_cli_at(dir, "gap", "--report=agent", env: { "SABAKU_NO_CACHE" => "1" })
      payload = JSON.parse(out.lines.last)

      assert_equal 0, code, err
      assert_equal "sabaku.agent/v1", payload["schema_version"]
      assert_equal "gap", payload["command"]
      assert_equal "ok", payload["status"]
      assert_equal 0, payload["exit_code"]
      assert_equal 2, payload.dig("missing", "total")
      assert payload.dig("score", "measured")
    end
  end

  def test_terminal_output_still_matches_the_example_readme
    readme = File.read(File.join(ROOT, "example", "README.md"))
    golden = readme[/The output is the same\.\n\n```\n(.*?)```/m, 1]
    refute_nil golden, "example/README.md no longer has the campaign code block"

    with_example do |dir|
      out, err, code = run_cli_at(dir, "run", env: { "SABAKU_NO_CACHE" => "1" })
      assert_equal 0, code, err
      assert_equal golden.rstrip, out.rstrip
    end
  end

  def test_agent_output_writes_the_same_document_beside_the_state
    with_example do |dir|
      out, err, code = run_cli_at(dir, "run", "--report=agent", "--output=mutation.json",
                                  env: { "SABAKU_NO_CACHE" => "1" })
      assert_equal 0, code, err

      stdout = JSON.parse(out.lines.last)
      file = JSON.parse(File.read(File.join(dir, "mutation.json")))
      assert_equal stdout, file
      assert File.file?(File.join(dir, ".sabaku-agent-state.json"))
    end
  end

  def test_the_golden_agent_payload_is_stable
    golden = JSON.parse(File.read(GOLDEN))
    with_example do |dir|
      payload, code, err = agent(dir)

      assert_equal 0, code, err
      assert_equal golden, payload
    end
  end
end
