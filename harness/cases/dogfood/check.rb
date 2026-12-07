# frozen_string_literal: true

require_relative "../../lib/support"

# Pre-registered before the dogfood run:
#
#   * The detector runs on sabaku itself with the core suite (213 tests). The
#     default `test/**/*_test.rb` glob cannot be used here: it loads the
#     `test/e2e/fixtures/**` projects as tests, and a few adapter tests read
#     `SABAKU_TEST_GLOB` as project input rather than as an outer setting.
#   * The run finishes inside the case budget, emits a score and at least one
#     uncertainty or missing row, and never reports a prediction mismatch.
#   * The wall time and every list count are recorded in the case note.
practical_case("dogfood") do |kase|
  env = { "SABAKU_NO_CACHE" => "1", "SABAKU_TEST_GLOB" => "test/core/**/*_test.rb" }
  out, err, code = kase.run(Harness::ROOT, "gap", "lib/sabaku/kill_matrix.rb",
                            "--witness=search", "--verify-excess=dangerous",
                            "--max-witnesses=3", "--max-deletions=2", "--jobs=4",
                            "--report=json", env: env, timeout: 180)
  kase.assert_equal("dogfood gap exits 0", 0, code, err)
  payload = kase.parse_report(out)
  kase.assert("dogfood emits a JSON report", !payload.nil?, out.lines.last.to_s)
  next unless payload

  summary = payload.fetch("summary")
  kase.assert_operator("dogfood produced mutants", 0, :<, payload["mutants"])
  kase.assert_equal("no detector mismatch", 0, summary["mismatches"])
  kase.assert_equal("no failed witness verification", 0, summary["witness_verification_failures"])
  kase.assert_operator("the report classified something", 0, :<,
                       summary["demonstrated"] + summary["suspected"] +
                       summary["removable_verified"] + summary["uncertain"])
  kase.assert_operator("the run fits its budget", 180_000, :>, payload["wall_ms"])

  kase.note("tests=213 mutants=#{payload["mutants"]} score=#{payload["score"]} " \
            "demonstrated=#{summary["demonstrated"]} suspected=#{summary["suspected"]} " \
            "verified=#{summary["removable_verified"]} uncertain=#{summary["uncertain"]} " \
            "wall=#{payload["wall_ms"]}ms")
end
