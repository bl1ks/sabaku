# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "json"
require "tmpdir"
require "fileutils"
require "timeout"

# End to end against a Rails app that uses Sorbet and Packwerk. The campaign
# boots the app, eager loads a package, re-evaluates its model in a forked
# child, and kills mutants with a test that exists only under packs/*/test.
#
# Rails, sorbet-runtime and packwerk are not in the default image, so this test
# skips unless all three are loadable. `sabaku:rails` has them, and
# bin/check-rails runs this test in it.
class PacksCampaignTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  APP = File.join(ROOT, "fixture", "packs_app")
  BIN = File.join(ROOT, "bin", "sabaku")

  def setup
    skip "rails, sorbet-runtime and packwerk are not installed" unless packages_available?
  end

  def test_campaign_mutates_a_pack_and_kills_with_a_pack_test
    Dir.mktmpdir("sabaku-packs") do |dir|
      app = File.join(dir, "app")
      FileUtils.cp_r(APP, app)

      _out, err, status = run!(app, RbConfig.ruby, "-S", "bundle", "exec",
                               "packwerk", "validate", env: { "RAILS_ENV" => "test" })
      assert_equal 0, status.exitstatus, "packwerk validate failed: #{err}"

      out, err, status = run!(app, RbConfig.ruby, BIN, "run", "packs",
                              "--exclude=packs/*/test/**/*",
                              "--setup=sabaku.rb", "--jobs=2", "--timeout=5",
                              "--report=json")
      payload = JSON.parse(out.lines.last)

      assert_equal 0, status.exitstatus, err
      assert_operator payload["mutants"], :>, 3
      assert_operator payload["killed"], :>, 0, "no mutant was killed by the pack test"
      assert_equal 0, payload["error"], payload["results"].select { |r| r["status"] == "error" }.first(3).inspect
      assert_equal 0, payload["skipped"], "a Sorbet construct produced an unloadable mutant"
      assert_operator payload["score"], :>, 0.5

      assert_equal ["packs/pricing/app/models/money.rb", "packs/pricing/app/models/pricing.rb"],
                   payload["files"].map { |file| file["path"] }

      killed = payload["results"].select { |result| result["status"] == "killed" }
      assert killed.any? { |result| result["failed_test"].to_s.start_with?("PricingTest#") },
             "the pack test should be the killer: #{killed.map { |result| result["failed_test"] }}"
      assert killed.any? { |result| result["mutant"]["path"].end_with?("money.rb") &&
                                     result["failed_test"].to_s.start_with?("MoneyTest#") },
             "a T::Struct mutant should be measured on the first-load surface: " \
             "#{payload["results"].map { |result| [result["status"], result["mutant"]["path"]] }}"

      # Sorbet's type layer is not a fault site: no mutant rewrites a signature
      # or the shape of a T.* call.
      type_layer = payload["results"].select do |result|
        mutant = result["mutant"]
        mutant["original"].include?("params(") ||
          mutant["original"].include?("sig {") ||
          (mutant["original"].start_with?("T.") && mutant["replacement"] == "T")
      end
      assert_empty type_layer.map { |result| [result["mutant"]["line"], result["mutant"]["original"]] },
                   "a Sorbet type-layer mutant was emitted"
    end
  end

  private

  def packages_available?
    system(RbConfig.ruby, "-e", "require 'rails'; require 'sorbet-runtime'; require 'packwerk'",
           out: File::NULL, err: File::NULL)
  end

  def run!(dir, *command, env: {})
    out, err, status = nil
    Timeout.timeout(180) do
      out, err, status = Open3.capture3(env, *command, chdir: dir)
    end
    [out, err, status]
  end
end
