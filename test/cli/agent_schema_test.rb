# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "json-schema"
require "tmpdir"

class AgentSchemaTest < Minitest::Test
  SCHEMA = JSON.parse(File.read(File.expand_path("../../schema/agent.schema.json", __dir__)))

  FakeMutant = Struct.new(:id, :path, :line, :column, :operator, :node_kind,
                          :original, :replacement, keyword_init: true)

  def mutant(id, line: 10)
    FakeMutant.new(id: id, path: "lib/pricing.rb", line: line, column: 4, operator: :aor,
                   node_kind: "CallNode", original: "a + b", replacement: "a - b")
  end

  def result(status, id: "m1", **kwargs)
    Sabaku::Result.new(mutant: mutant(id), status: status, duration: 0.1, **kwargs)
  end

  def report(results)
    Sabaku::Report.new(results, Sabaku::Config.default)
  end

  def agent_payload(**kwargs)
    Sabaku::AgentReport.new(report([result(:survived), result(:uncovered, id: "m2")]),
                            Sabaku::Config.default, exit_code: 0, **kwargs).to_h
  end

  def assert_schema(payload)
    errors = JSON::Validator.fully_validate(SCHEMA, payload)
    assert_empty errors, "schema rejected payload: #{errors.first(5).join("\n")}"
  end

  def test_a_run_payload_conforms
    assert_schema(agent_payload)
    assert_schema(agent_payload(next_actions: true))
  end

  def test_a_cached_and_probe_payload_conforms
    results = [result(:survived, id: "s", reason: :not_detected),
               result(:survived, id: "p", reason: :not_infected)]
    payload = Sabaku::AgentReport.new(report(results), Sabaku::Config.default,
                                     exit_code: 1, cached_ids: ["s"]).to_h
    assert_schema(payload)
  end

  def test_a_not_measured_payload_conforms
    payload = Sabaku::AgentReport.new(report([result(:uncovered)]),
                                     Sabaku::Config.default, exit_code: 0).to_h
    assert_nil payload.dig("score", "value_pct")
    assert_schema(payload)
  end

  def test_a_previous_diff_payload_conforms
    Dir.mktmpdir("sabaku-schema") do |dir|
      config = Sabaku::Config.default(output: File.join(dir, "report.json"))
      first = Sabaku::AgentReport.new(report([result(:survived)]), config, exit_code: 0)
      first.record!
      second = Sabaku::AgentReport.new(report([result(:killed)]), config, exit_code: 0).to_h

      assert second.dig("previous", "available")
      assert_schema(second)
    end
  end

  def test_list_and_gap_payloads_conform
    listed = Sabaku::AgentReport.list([mutant("a")], total: 2, exit_code: 0)
    gap = Sabaku::Gap::Report.new(score: 0.5, measured: true, mutants: 2, missing: [],
                                  excess: [], uncertain: [], summary: { errors: 0 }, wall_ms: 1)
    assert_schema(listed)
    assert_schema(Sabaku::AgentReport.gap(gap, exit_code: 0))
  end

  def test_the_schema_rejects_a_payload_without_a_score
    bad = agent_payload
    bad.delete("score")

    refute_empty JSON::Validator.fully_validate(SCHEMA, bad)
  end

  def test_the_schema_rejects_a_numeric_null_score_mixup
    bad = agent_payload
    bad["score"]["value_pct"] = "unmeasured"

    refute_empty JSON::Validator.fully_validate(SCHEMA, bad)
  end
end
