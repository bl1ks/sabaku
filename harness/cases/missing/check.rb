# frozen_string_literal: true

require_relative "../../lib/support"

# Pre-registered before the detector existed:
#
#   1. The call-only gap is demonstrated with a witness that names the test and
#      two different observed values.
#   2. `to_i + 0 -> to_i - 0` is not demonstrated. It is equivalent for every
#      value `to_i` returns, so it may be suspected or uncertain, never a missing
#      test.
#   3. The gap report leaves the campaign score alone and does not attach an
#      unverified witness.
practical_case("missing") do |kase|
  kase.copy_project do |root|
    out, err, code = kase.run(root, "gap", "--per-line=all", "--witness=search",
                              "--verify-excess=none", "--report=json",
                              env: { "SABAKU_NO_CACHE" => "1" }, timeout: 120)
    kase.assert_equal("gap exits 0", 0, code, err)
    payload = kase.parse_report(out)
    kase.assert("gap emits a JSON report", !payload.nil?, out.lines.last.to_s)
    next unless payload

    missing = payload.fetch("missing", [])
    fee = missing.find do |row|
      row.dig("mutant", "line") == 15 && row["status"] == "demonstrated"
    end
    kase.assert("the call-only gap is demonstrated", !fee.nil?,
                "rows: #{missing.map { |row| [row.dig("mutant", "line"), row["status"]] }.inspect}")
    if fee
      witness = fee.fetch("witness")
      kase.assert_equal("the witness names the calling test",
                        "AccountTest#test_fee_is_called_but_not_checked", witness["test"])
      kase.assert_equal("the witness is a real pair", true,
                        !witness["original"].to_s.empty? && witness["original"] != witness["mutated"])
      kase.assert_equal("the witness is verified", true, fee["witness_verified"])
    end

    equivalent = missing.find do |row|
      row.dig("mutant", "operator") == "aor" &&
        row.dig("mutant", "replacement") == "value.to_i - 0"
    end
    kase.assert("the equivalent mutant is present", !equivalent.nil?)
    kase.assert_equal("the equivalent mutant is not a missing claim", true,
                      equivalent && equivalent["status"] != "demonstrated",
                      equivalent&.dig("status").inspect)
    kase.assert_equal("no witness failed verification", 0,
                      payload.dig("summary", "witness_verification_failures"))
    kase.assert_operator("the score is a campaign score", 0, :<, payload["score"])

    kase.note("demonstrated=#{payload.dig("summary", "demonstrated")} " \
              "suspected=#{payload.dig("summary", "suspected")} " \
              "score=#{payload["score"]} wall=#{payload["wall_ms"]}ms")
  end
end
