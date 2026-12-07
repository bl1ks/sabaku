# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"

ROOT = File.expand_path("../..", __dir__)
BIN = File.join(ROOT, "bin", "sabaku")
MISSING = File.join(ROOT, "harness", "cases", "missing", "project")
EXCESS = File.join(ROOT, "harness", "cases", "excess", "project")

EQUIVALENT = "value.to_i - 0"

class Check
  def initialize
    @passed = 0
    @failed = 0
  end

  def call(label, ok, detail = nil)
    if ok
      @passed += 1
      puts "  ok    #{label}"
    else
      @failed += 1
      puts "  RED   #{label}#{detail ? "  #{detail}" : ""}"
    end
  end

  def finish
    puts
    puts "gap self-test: #{@passed}/#{@passed + @failed} checks passed"
    exit(@failed.zero? ? 0 : 1)
  end
end

def run_gap(project, args, fault: nil)
  env = { "SABAKU_NO_CACHE" => "1" }
  env["SABAKU_GAP_FAULT"] = fault if fault
  out, err, status = Open3.capture3(env, RbConfig.ruby, BIN, "gap", *args, chdir: project)
  line = out.lines.reverse.find { |candidate| candidate.start_with?("{") }
  payload = line ? JSON.parse(line) : nil
  [status.exitstatus, payload, err]
end

def equivalent(payload)
  Array(payload && payload["missing"]).find do |row|
    row.dig("mutant", "operator") == "aor" &&
      row.dig("mutant", "replacement") == EQUIVALENT
  end
end

check = Check.new

code, missing, err = run_gap(MISSING, %w[--per-line=all --witness=search
                                         --verify-excess=none --report=json])
check.call("clean missing exits 0", code.zero?, err.lines.last.to_s.strip)
check.call("clean missing demonstrates the call-only gap",
           missing && missing.dig("summary", "demonstrated").to_i.positive?)
row = equivalent(missing)
check.call("clean equivalent is not demonstrated",
           row && row["status"] != "demonstrated", row && row["status"].inspect)
check.call("clean missing has no unverified witness",
           missing && missing.dig("summary", "witness_verification_failures").to_i.zero?)

code, excess, err = run_gap(EXCESS, %w[--witness=search --verify-excess=all --report=json])
check.call("clean excess exits 0", code.zero?, err.lines.last.to_s.strip)
check.call("clean excess verifies every removable class",
           excess && excess.dig("summary", "removable_verified").to_i >= 3)
check.call("clean excess has no mismatch",
           excess && excess.dig("summary", "mismatches").to_i.zero?)
order = Array(excess && excess["excess"]).select do |candidate|
  %w[LedgerTest#test_a_reset LedgerTest#test_b_bump].include?(candidate["test"])
end
check.call("clean excess refutes both order-dependent tests",
           order.size == 2 && order.all? { |row| row["reason"] == "order_dependent" })

code, faulted, err = run_gap(EXCESS, %w[--witness=off --verify-excess=all --report=json],
                             fault: "drop-killer")
mismatch = Array(faulted && faulted["excess"]).find do |row|
  row["verification"] == "refuted" && row["reason"] != "order_dependent"
end
check.call("F9 drop-killer exits 2", code == 2, err.lines.last.to_s.strip)
check.call("F9 drop-killer produces a non-order mismatch",
           mismatch && faulted.dig("summary", "mismatches").to_i.positive?,
           mismatch && mismatch["test"].to_s)

code, faulted, err = run_gap(MISSING, %w[--per-line=all --witness=off
                                         --verify-excess=none --report=json],
                             fault: "ignore-branch")
row = equivalent(faulted)
check.call("F10 ignore-branch exits 0", code.zero?, err.lines.last.to_s.strip)
check.call("F10 ignore-branch demonstrates the equivalent mutant",
           row && row["status"] == "demonstrated", row && row["status"].inspect)

code, faulted, err = run_gap(MISSING, %w[--per-line=all --witness=search
                                         --verify-excess=none --report=json],
                             fault: "wrong-witness")
unverified = Array(faulted && faulted["missing"]).any? do |candidate|
  candidate["status"] == "demonstrated" && candidate["witness_verified"] == false
end
check.call("F11 wrong-witness exits 0", code.zero?, err.lines.last.to_s.strip)
check.call("F11 wrong-witness leaves an unverified demonstrated row",
           unverified && faulted.dig("summary", "witness_verification_failures").to_i.positive?)

check.finish
