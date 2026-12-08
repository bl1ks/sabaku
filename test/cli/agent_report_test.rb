# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "json"

class AgentReportTest < Minitest::Test
  FakeMutant = Struct.new(:id, :path, :line, :column, :operator, :node_kind,
                          :original, :replacement, keyword_init: true)

  def mutant(id, line: 10, path: "lib/pricing.rb")
    FakeMutant.new(id: id, path: path, line: line, column: 4, operator: :aor,
                   node_kind: "CallNode", original: "a + b", replacement: "a - b")
  end

  def result(status, id: "m1", reason: nil, message: nil, failed_test: nil, line: 10)
    Sabaku::Result.new(mutant: mutant(id, line: line), status: status, duration: 0.1,
                       reason: reason, message: message, failed_test: failed_test)
  end

  def report(results, **overrides)
    Sabaku::Report.new(results, Sabaku::Config.default(**overrides))
  end

  def with_dir
    Dir.mktmpdir("sabaku-agent") do |dir|
      yield dir, Sabaku::Config.default(output: File.join(dir, "report.json"))
    end
  end

  def agent(report, config, **kwargs)
    Sabaku::AgentReport.new(report, config, exit_code: 0, **kwargs)
  end

  def test_the_payload_names_the_contract_and_the_exit_code
    payload = agent(report([result(:killed)]), Sabaku::Config.default).to_h

    assert_equal "sabaku.agent/v1", payload["schema_version"]
    assert_equal "run", payload["command"]
    assert_equal 0, payload["exit_code"]
    assert_equal "measured", payload["status"]
  end

  def test_a_zero_denominator_is_null_not_zero
    payload = agent(report([result(:uncovered), result(:uncovered, id: "m2")]),
                    Sabaku::Config.default).to_h

    assert_equal "not_measured", payload["status"]
    assert_nil payload.dig("score", "value_pct")
    refute payload.dig("score", "measured")
    assert_equal 0, payload.dig("summary", "measured")
    assert_equal 2, payload.dig("summary", "not_measured")
  end

  def test_an_error_is_a_failed_run_even_when_other_mutants_were_measured
    payload = Sabaku::AgentReport.new(
      report([result(:killed), result(:error, id: "e", message: "boom")]),
      Sabaku::Config.default, exit_code: 2
    ).to_h

    assert_equal "failed", payload["status"]
    assert_equal 2, payload["exit_code"]
    assert_equal 1, payload.dig("measurement", "errored")
    assert_equal "boom", payload["gaps"]["items"].first["diagnostic"]
  end

  def test_a_measured_zero_is_zero
    payload = agent(report([result(:survived)]), Sabaku::Config.default).to_h

    assert_equal "measured", payload["status"]
    assert_equal 0.0, payload.dig("score", "value_pct")
    assert payload.dig("score", "measured")
  end

  def test_measurement_separates_executed_cached_probe_not_run_and_error
    results = [
      result(:killed, id: "k"),
      result(:survived, id: "s", reason: :not_detected),
      result(:survived, id: "p", reason: :not_infected),
      result(:uncovered, id: "u"),
      result(:error, id: "e", message: "LoadError: nope")
    ]
    payload = agent(report(results), Sabaku::Config.default, cached_ids: ["k"]).to_h

    assert_equal({ "executed" => 1, "cached" => 1, "probe" => 1, "not_run" => 1, "errored" => 1 },
                 payload["measurement"])
    statuses = payload["gaps"]["items"].to_h { |item| [item["id"], item["measurement"]] }
    assert_equal "executed", statuses["s"]
    assert_equal "probe", statuses["p"]
    assert_equal "not_run", statuses["u"]
    assert_equal "errored", statuses["e"]
  end

  def test_a_survivor_names_the_tests_that_ran_and_passed
    survived = result(:survived, id: "s", reason: :not_detected)
    payload = agent(report([survived]), Sabaku::Config.default,
                    selected_tests: { "s" => %w[B#t A#t] }).to_h
    item = payload["gaps"]["items"].first

    assert_equal %w[A#t B#t], item["tests_run"]
    assert_equal %w[A#t B#t], item["tests_passed"]
    assert_equal "not_detected", item["reason"]
    assert_equal "a + b", item["original"]
    assert_equal "a - b", item["replacement"]
    refute item.key?("message"), "the machine path must not carry an English note"
  end

  def test_cached_survivors_did_not_run_tests_in_this_process
    survived = result(:survived, id: "s", reason: :not_detected)
    payload = agent(report([survived]), Sabaku::Config.default,
                    selected_tests: { "s" => %w[A#t] }, cached_ids: ["s"]).to_h
    item = payload["gaps"]["items"].first

    assert_equal "cached", item["measurement"]
    assert_empty item["tests_run"]
    assert_empty item["tests_passed"]
  end

  def test_diagnostic_text_is_limited_to_error_and_skipped
    results = [result(:error, id: "e", message: "LoadError: nope"),
               result(:skipped, id: "s", message: "not measured: cannot reload")]
    payload = agent(report(results), Sabaku::Config.default).to_h
    diagnostics = payload["gaps"]["items"].map { |item| item["diagnostic"] }

    assert_equal ["LoadError: nope", "not measured: cannot reload"], diagnostics
  end

  def test_gap_order_is_deterministic
    results = [result(:survived, id: "b", line: 20),
               result(:uncovered, id: "a", line: 10),
               result(:survived, id: "c", line: 20)]
    first = agent(report(results), Sabaku::Config.default).to_h
    second = agent(report(results.reverse), Sabaku::Config.default).to_h

    assert_equal first["gaps"], second["gaps"]
    assert_equal %w[a b c], first["gaps"]["items"].map { |item| item["id"] }
  end

  def test_large_gap_lists_carry_total_and_truncated
    results = Array.new(Sabaku::AgentReport::ITEM_LIMIT + 3) do |index|
      result(:uncovered, id: "m#{index}", line: index + 1)
    end
    block = agent(report(results), Sabaku::Config.default).to_h["gaps"]

    assert_equal Sabaku::AgentReport::ITEM_LIMIT, block["items"].size
    assert_equal results.size, block["total"]
    assert block["truncated"]
  end

  def test_next_actions_is_opt_in
    results = [result(:survived), result(:uncovered, id: "m2")]
    plain = agent(report(results), Sabaku::Config.default).to_h
    hinted = agent(report(results), Sabaku::Config.default, next_actions: true).to_h

    refute plain.key?("next_actions")
    assert_equal %w[strengthen_assertion cover_line],
                 hinted["next_actions"]["items"].map { |action| action["kind"] }
  end

  def test_previous_run_reports_status_changes_and_closed_gaps
    with_dir do |_dir, config|
      before = report([result(:survived, id: "s"), result(:uncovered, id: "u")])
      first = agent(before, config)
      assert_equal({ "available" => false, "reason" => "no_previous_run" },
                   first.to_h["previous"])
      assert first.record!

      after = report([result(:killed, id: "s"), result(:killed, id: "u")])
      second = agent(after, config).to_h

      assert second["previous"]["available"]
      assert_equal 100.0, second["previous"].dig("score_pct", "to")
      assert_equal %w[s u], second["previous"]["gaps_closed"]
      assert_empty second["previous"]["gaps_opened"]
      assert_equal [{ "id" => "s", "from" => "survived", "to" => "killed" },
                    { "id" => "u", "from" => "uncovered", "to" => "killed" }],
                   second["previous"]["status_changed"]
    end
  end

  def test_list_is_a_not_run_catalog_with_truncation
    payload = Sabaku::AgentReport.list([mutant("a"), mutant("b")], total: 3, exit_code: 0)

    assert_equal "list", payload["command"]
    assert_equal "not_run", payload["status"]
    assert_equal 3, payload["mutants"]["total"]
    assert payload["mutants"]["truncated"]
    assert_equal %w[a b], payload["mutants"]["items"].map { |item| item["id"] }
    assert_equal %w[not_run not_run], payload["mutants"]["items"].map { |item| item["status"] }
  end

  def test_gap_wraps_the_existing_audit_in_the_same_envelope
    gap = Sabaku::Gap::Report.new(
      score: 0.5, measured: true, mutants: 2, missing: [], excess: [], uncertain: [],
      summary: { errors: 0 }, wall_ms: 1
    )
    payload = Sabaku::AgentReport.gap(gap, exit_code: 0)

    assert_equal "sabaku.agent/v1", payload["schema_version"]
    assert_equal "gap", payload["command"]
    assert_equal "ok", payload["status"]
    assert_equal 50.0, payload.dig("score", "value_pct")
    assert_equal 0, payload.dig("missing", "total")
  end

  def test_two_payloads_from_the_same_results_are_byte_identical
    results = [result(:survived), result(:uncovered, id: "m2")]
    config = Sabaku::Config.default

    assert_equal JSON.generate(agent(report(results), config).to_h),
                 JSON.generate(agent(report(results.reverse), config).to_h)
  end
end
