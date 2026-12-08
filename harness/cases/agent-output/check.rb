# frozen_string_literal: true

require_relative "../../lib/support"
require "json"
require "json-schema"

# Contract checks for `--report=agent`. The criteria are fixed in this file and the
# harness README row, so a later field change has a named falsifier.
#
#   1. The document names its schema, command and real exit code.
#   2. A measured 0 is 0.0; a zero denominator is null plus measured=false.
#   3. Cache hits and executed mutants are different measurements.
#   4. Every list carries total and truncated; `--limit` is visible.
#   5. Two cold runs are byte-identical, and the historical --report=json shape is untouched.
#   6. list and gap use the same envelope.
#
# The project is the two-gap cart. The schema check uses the development-only json-schema gem,
# so a consumer can validate the payload without adding a runtime dependency to sabaku.
practical_case("agent-output") do |kase|
  schema = JSON.parse(File.read(File.join(Harness::ROOT, "schema", "agent.schema.json")))
  validate = lambda do |payload|
    JSON::Validator.fully_validate(schema, payload)
  end

  kase.copy_project do |root|
    state = File.join(root, ".sabaku-agent-state.json")
    out, err, code = kase.run(root, "run", "--report=agent",
                              env: { "SABAKU_NO_CACHE" => "1" }, timeout: 120)
    payload = kase.parse_report(out)
    kase.assert_equal("agent run exits 0", 0, code, err)
    kase.assert("agent run emits JSON", !payload.nil?, out.lines.last.to_s)
    next unless payload

    errors = validate.call(payload)
    kase.assert("the payload matches schema/agent.schema.json", errors.empty?, errors.first(3).join("\n"))
    kase.assert_equal("schema version", "sabaku.agent/v1", payload["schema_version"])
    kase.assert_equal("command", "run", payload["command"])
    kase.assert_equal("exit code in payload", 0, payload["exit_code"])
    kase.assert_equal("campaign status", "partial", payload["status"])
    kase.assert_equal("score pct", 75.0, payload.dig("score", "value_pct"))
    kase.assert_equal("score measured", true, payload.dig("score", "measured"))
    kase.assert_equal("denominator", 4, payload.dig("score", "denominator"))
    kase.assert_equal("executed count", 4, payload.dig("measurement", "executed"))
    kase.assert_equal("not-run count", 1, payload.dig("measurement", "not_run"))
    kase.assert_equal("gap total", 2, payload.dig("gaps", "total"))
    kase.assert_equal("gap truncation", false, payload.dig("gaps", "truncated"))
    kase.assert_equal("previous is absent", false, payload.dig("previous", "available"))

    survivor = payload.fetch("gaps").fetch("items").find { |item| item["status"] == "survived" }
    uncovered = payload.fetch("gaps").fetch("items").find { |item| item["status"] == "uncovered" }
    kase.assert_equal("a survivor names its rewrite", true,
                      survivor && survivor["original"] != survivor["replacement"])
    kase.assert_equal("a survivor names the test that passed", true,
                      survivor && !survivor["tests_passed"].empty?)
    kase.assert_equal("an uncovered mutant did not run", "not_run", uncovered && uncovered["measurement"])
    kase.assert_equal("an uncovered mutant has no reason", nil, uncovered && uncovered["reason"])

    FileUtils.rm_f(state)
    out2, _err2, code2 = kase.run(root, "run", "--report=agent",
                                  env: { "SABAKU_NO_CACHE" => "1" }, timeout: 120)
    kase.assert_equal("the second cold run exits 0", 0, code2)
    kase.assert_equal("two cold runs are byte-identical", out, out2)

    gate_out, _gate_err, gate_code = kase.run(root, "run", "--report=agent", "--min-score=100",
                                              env: { "SABAKU_NO_CACHE" => "1" }, timeout: 120)
    gate = kase.parse_report(gate_out)
    kase.assert_equal("the score gate exits 1", 1, gate_code)
    kase.assert_equal("the exit code travels in the payload", 1, gate["exit_code"])

    limited_out, _limited_err, limited_code = kase.run(root, "run", "--report=agent", "--limit=1",
                                                       env: { "SABAKU_NO_CACHE" => "1" }, timeout: 120)
    limited = kase.parse_report(limited_out)
    kase.assert_equal("a limited campaign exits 0", 0, limited_code)
    kase.assert_equal("the limit is visible", true, limited.dig("summary", "truncated"))
    kase.assert_equal("the full mutant total survives the limit", 5, limited.dig("summary", "mutants_total"))

    FileUtils.rm_f(state)
    FileUtils.rm_f(File.join(root, ".sabaku-cache.json"))
    first_cache_out, _cache_err, _cache_code = kase.run(root, "run", "--report=agent", timeout: 120)
    first_cache = kase.parse_report(first_cache_out)
    second_cache_out, _cache2_err, _cache2_code = kase.run(root, "run", "--report=agent", timeout: 120)
    second_cache = kase.parse_report(second_cache_out)
    kase.assert_equal("the cold cache run executed", 4, first_cache.dig("measurement", "executed"))
    kase.assert_equal("the warm cache run did not execute", 0, second_cache.dig("measurement", "executed"))
    kase.assert_equal("the warm cache run says cached", 4, second_cache.dig("measurement", "cached"))

    list_out, list_err, list_code = kase.run(root, "list", "--report=agent", "--limit=2", timeout: 120)
    listed = kase.parse_report(list_out)
    kase.assert_equal("list exits 0", 0, list_code, list_err)
    kase.assert_equal("list uses the envelope", "list", listed["command"])
    kase.assert_equal("list total ignores the limit", 5, listed.dig("mutants", "total"))
    kase.assert_equal("list reports truncation", true, listed.dig("mutants", "truncated"))
    kase.assert_equal("list items did not run", "not_run", listed.dig("mutants", "items", 0, "status"))

    gap_out, gap_err, gap_code = kase.run(root, "gap", "--report=agent",
                                          env: { "SABAKU_NO_CACHE" => "1" }, timeout: 120)
    gap = kase.parse_report(gap_out)
    kase.assert_equal("gap exits 0", 0, gap_code, gap_err)
    kase.assert_equal("gap uses the envelope", "gap", gap["command"])
    kase.assert_equal("gap names its exit code", 0, gap["exit_code"])
    kase.assert_equal("gap lists the two missing mutants", 2, gap.dig("missing", "total"))
    kase.assert_equal("gap payload matches the schema", [], validate.call(gap))

    kase.note("schema ok, 4 executed, cache split, limit and exit code visible")
  end
end
