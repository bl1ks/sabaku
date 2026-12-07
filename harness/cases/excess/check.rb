# frozen_string_literal: true

require_relative "../../lib/support"

# Pre-registered before the deletion verifier existed:
#
#   1. The duplicate, the subsumed test and the zero-kill test are all removable,
#      and each row is accepted only after a delete-and-rerun says the score and
#      the remaining kill sets are unchanged.
#   2. Deleting either shared-state setup test makes the reader fail, so both are
#      refuted as order dependent and never appear as removable.
#   3. No prediction survives as a mismatch, and the gap score equals a separate
#      campaign's score.
practical_case("excess") do |kase|
  kase.copy_project do |root|
    out, err, code = kase.run(root, "gap", "--witness=search", "--verify-excess=all",
                              "--report=json", env: { "SABAKU_NO_CACHE" => "1" },
                              timeout: 120)
    kase.assert_equal("gap exits 0", 0, code, err)
    payload = kase.parse_report(out)
    kase.assert("gap emits a JSON report", !payload.nil?, out.lines.last.to_s)
    next unless payload

    rows = payload.fetch("excess", [])
    by_test = rows.to_h { |row| [row["test"], row] }

    duplicate = rows.find { |row| row["kind"] == "duplicate" }
    kase.assert("a duplicate was found", !duplicate.nil?, rows.map { |r| [r["test"], r["kind"]] }.inspect)
    kase.assert_equal("the duplicate is removal-verified", "verified", duplicate && duplicate["verification"])
    kase.assert_operator("the duplicate killed something", 0, :<, duplicate["kills"]) if duplicate

    subsumed = by_test["LedgerTest#test_multiply_only"]
    kase.assert_equal("multiply-only is classified subsumed", "subsumed", subsumed && subsumed["kind"])
    kase.assert_equal("multiply-only is removal-verified", "verified", subsumed && subsumed["verification"])

    zero = by_test["LedgerTest#test_label_ignores"]
    kase.assert_equal("the ignores test is classified zero", "zero", zero && zero["kind"])
    kase.assert_equal("the zero test is removal-verified", "verified", zero && zero["verification"])

    %w[LedgerTest#test_a_reset LedgerTest#test_b_bump].each do |id|
      row = by_test[id]
      kase.assert_equal("#{id} is refuted", "refuted", row && row["verification"])
      kase.assert_equal("#{id} is order dependent", "order_dependent", row && row["reason"])
    end

    verified = rows.select { |row| row["verification"] == "verified" }
    kase.assert_equal("every verified row names an unchanged score", true,
                      verified.all? { |row| row["details"].to_s.include?("unchanged") })
    kase.assert_equal("no prediction mismatched", 0, payload.dig("summary", "mismatches"))
    kase.assert_equal("no order-dependent test is removable", true,
                      verified.none? { |row| row["test"].to_s.start_with?("LedgerTest#test_a_", "LedgerTest#test_b_bump") })

    run_out, run_err, run_code = kase.run(root, "run", "--report=json",
                                          env: { "SABAKU_NO_CACHE" => "1" }, timeout: 120)
    kase.assert_equal("the comparison campaign exits 0", 0, run_code, run_err)
    separate = kase.parse_report(run_out)
    kase.assert_equal("the gap score is the campaign score", separate && separate["score"], payload["score"])

    kase.note("verified=#{verified.size} refuted=#{rows.count { |r| r["verification"] == "refuted" }} " \
              "score=#{payload["score"]} wall=#{payload["wall_ms"]}ms")
  end
end
