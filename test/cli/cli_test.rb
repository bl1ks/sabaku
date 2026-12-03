# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "stringio"
require "json"
require "open3"

class CLITest < Minitest::Test
  def in_project
    Dir.mktmpdir("sabaku-cli") do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      File.write(File.join(dir, "lib", "subject.rb"), "def add(a, b)\n  a + b\nend\n")
      Dir.chdir(dir) { yield }
    end
  end

  def start(argv)
    out = StringIO.new
    err = StringIO.new
    code = Sabaku::CLI.start(argv, out: out, err: err)
    [code, out.string, err.string]
  end

  def run_executable(*args)
    bin = File.expand_path("../../bin/sabaku", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, bin, *args)
    [status.exitstatus, out, err]
  end

  def test_list_help_prints_the_options_and_lists_nothing
    in_project do
      code, out, = start(["list", "--help"])

      assert_equal 0, code
      assert_includes out, "usage: mutation"
      refute_match(/^\d+ mutants$/, out)
    end
  end

  def test_run_help_prints_the_options_and_runs_nothing
    in_project do
      code, out, err = start(["run", "--limit=0", "--help"])

      assert_equal 0, code
      assert_includes out, "usage: mutation"
      refute_includes err, "no mutants to run"
    end
  end

  def test_the_removed_adapter_flag_is_rejected
    in_project do
      code, _out, err = start(["list", "--adapter=rspec"])

      assert_equal 2, code
      assert_includes err, "invalid option: --adapter=rspec"
    end
  end

  def test_doctor_reports_minitest_only
    in_project do
      code, out, err = start(["doctor"])

      assert_equal 0, code, err
      assert_includes out, "minitest"
      refute_includes out, "rspec"
    end
  end

  def test_since_restricts_the_mutants_to_the_lines_a_revision_changed
    Dir.mktmpdir("sabaku-cli-git") do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/subject.rb", "def one(a, b)\n  a + b\nend\n\ndef two(a, b)\n  a * b\nend\n")
        git("init", "-q")
        git("config", "user.email", "test@example.com")
        git("config", "user.name", "Test")
        git("add", "-A")
        git("-c", "maintenance.auto=false", "-c", "gc.auto=0", "commit", "-qm", "one")

        File.write("lib/subject.rb", "def one(a, b)\n  a + b\nend\n\ndef two(a, b)\n  a / b\nend\n")
        code, out, err = start(["list", "--since=HEAD"])

        assert_equal 0, code, err
        lines = out.scan(/^[ \t]+(\d+)[ \t]+[a-z]+/).flatten.map(&:to_i).uniq
        refute_empty lines
        assert_equal [6], lines, "only the changed line should be mutated:\n#{out}"
      end
    ensure
      reap_stragglers
    end
  end

  def test_a_dot_path_still_applies_the_since_filter
    Dir.mktmpdir("sabaku-cli-git-dot") do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/subject.rb", "def one(a, b)\n  a + b\nend\n\ndef two(a, b)\n  a * b\nend\n")
        git("init", "-q")
        git("config", "user.email", "test@example.com")
        git("config", "user.name", "Test")
        git("add", "-A")
        git("-c", "maintenance.auto=false", "-c", "gc.auto=0", "commit", "-qm", "one")
        File.write("lib/subject.rb", "def one(a, b)\n  a + b\nend\n\ndef two(a, b)\n  a / b\nend\n")

        _code, plain, = start(["list", "lib", "--since=HEAD"])
        code, dot, err = start(["list", ".", "--since=HEAD"])

        assert_equal 0, code, err
        assert_equal total(plain), total(dot), "`list .` and `list lib` disagree:\n#{dot}"
        refute_equal 0, total(dot), "a changed line must not vanish when the path is spelled `.`"
      end
    ensure
      reap_stragglers
    end
  end

  def test_a_dot_slash_diff_key_names_the_same_file
    in_project do
      File.write("diff.json", JSON.generate("./lib/subject.rb" => [2]))

      code, out, err = start(["list", ".", "--diff=diff.json"])

      assert_equal 0, code, err
      assert_equal 1, total(out), "the ./ key should narrow to the same file:\n#{out}"
    end
  end

  def test_a_setup_file_that_does_not_parse_exits_2_without_a_backtrace
    in_project do
      File.write("setup_broken.rb", "def oops(\n")

      code, _out, err = start(["run", "--report=quiet", "--setup=setup_broken.rb"])

      assert_equal 2, code
      assert_includes err, "setup_broken.rb"
      refute_includes err, "sabaku/cli.rb", "a config error must not print a backtrace:\n#{err}"
    end
  end

  def test_a_json_report_keeps_stdout_parseable_when_it_writes_a_file
    in_project do
      File.write("lib/pairing.rb", "def combine(a, b)\n  a + b\nend\n")
      FileUtils.mkdir_p("test")
      File.write("test/pairing_test.rb", <<~RUBY)
        require "minitest/autorun"
        require "pairing"

        class PairingTest < Minitest::Test
          def test_combine
            assert_equal 5, combine(2, 3)
          end
        end
      RUBY

      code, out, err = start(["run", "lib/pairing.rb", "--report=json", "--output=report.json"])

      assert_equal 0, code, err
      parsed = JSON.parse(out)
      assert_operator parsed["mutants"].to_i, :>, 0
      refute_includes out, "wrote", "the JSON stream must not gain a prose line:\n#{out}"
      assert File.file?("report.json")
    end
  end

  def test_per_line_all_keeps_every_candidate
    in_project do
      File.write("lib/subject.rb", "def add(a, b)\n  a + b\nend\n")
      File.write("lib/more.rb", "x = [1, 2]\nxs = [3]\n")

      _code, one, = start(["list", "--per-line=1"])
      _code, all, = start(["list", "--per-line=all"])

      assert_operator total(all), :>, total(one)
    end
  end

  def test_env_requires_a_value
    in_project do
      code, _out, err = start(["list", "--env=NOPE"])

      assert_equal 2, code
      assert_includes err, "--env"
    end
  end

  def test_fail_fast_reports_the_rest_as_skipped
    in_project do
      File.write("lib/subject.rb", <<~RUBY)
        class Subject
          def add(a, b)
            a + b
          end

          def mul(a, b)
            a * b
          end
        end
      RUBY
      FileUtils.mkdir_p("test")
      File.write("test/subject_test.rb", <<~RUBY)
        require "minitest/autorun"
        require "subject"

        class SubjectTest < Minitest::Test
          def test_add_is_truthy
            assert Subject.new.add(2, 3)
          end

          def test_mul_is_truthy
            assert Subject.new.mul(2, 3)
          end
        end
      RUBY

      code, out, err = start(["run", "lib", "--fail-fast", "--jobs=1", "--limit=3",
                              "--report=json"])
      payload = JSON.parse(out.lines.last)

      assert_equal 0, code, err
      assert_equal 1, payload["survived"]
      assert_equal 1, payload["skipped"]
      assert_equal 0, payload["killed"]
    end
  end

  # A survivor the probe pass proved costs no child, so --fail-fast has to stop before the
  # first fork. Before this, a not_infected survivor was known before execution started and
  # the campaign still ran every remaining mutant, which made the flag a no-op on exactly
  # the suites the weak pass is good at.
  def test_fail_fast_stops_at_a_survivor_the_probe_pass_proved
    in_project do
      # Its own file and class: two campaigns in one process share $LOADED_FEATURES, so a
      # second test reusing "subject" would silently keep the previous project's class.
      File.write("lib/tier_gate.rb", <<~RUBY)
        class TierGate
          def tier(weight)
            weight > 10 ? 50 : 20
          end

          def add(a, b)
            a + b
          end
        end
      RUBY
      FileUtils.mkdir_p("test")
      File.write("test/tier_gate_test.rb", <<~RUBY)
        require "minitest/autorun"
        require "tier_gate"

        class TierGateTest < Minitest::Test
          def test_the_light_tier
            assert_equal 20, TierGate.new.tier(2)
          end

          def test_add
            assert_equal 5, TierGate.new.add(2, 3)
          end
        end
      RUBY

      code, out, err = run_executable("run", "lib/tier_gate.rb", "--fail-fast", "--jobs=1", "--report=json")
      payload = JSON.parse(out.lines.last)

      assert_equal 0, code, err
      assert_equal 1, payload["survived"], "the tier boundary is the survivor"
      assert_equal({ "not_infected" => 1 }, payload["survived_reasons"])
      assert_equal 0, payload["killed"], "the killable mutants must not run after the halt"
      assert_operator payload["skipped"], :>=, 1
      halted = payload["results"].find { |result| result["status"] == "skipped" }
      assert_match(/--fail-fast/, halted["message"].to_s)
    end
  end

  # Ruby's line coverage marks an endless method's line while the class body runs and never
  # increments it on a call, so a per-test diff attributes it to no test. That used to make
  # the mutant `uncovered`, which drops it from the score without ever running it. The line
  # cannot be attributed, so the runner must run the suite for it instead of grading itself
  # on nothing.
  def test_an_endless_method_line_is_measured_instead_of_uncovered
    in_project do
      File.write("lib/endless.rb", <<~RUBY)
        class Endless
          def value = 7
        end

        class Plain
          def unused
            41
          end
        end
      RUBY
      FileUtils.mkdir_p("test")
      File.write("test/endless_test.rb", <<~RUBY)
        require "minitest/autorun"
        require "endless"

        class EndlessTest < Minitest::Test
          def test_value
            assert_equal 7, Endless.new.value
          end
        end
      RUBY

      code, out, err = start(["run", "lib/endless.rb", "--per-line=all", "--report=json"])
      payload = JSON.parse(out.lines.last)
      by_line = payload["results"].group_by { |result| result["mutant"]["line"] }

      assert_equal 0, code, err
      endless = by_line.fetch(2, [])
      plain = by_line.fetch(7, [])
      refute_empty endless, "the endless method must still yield mutants"
      assert_equal ["killed"], endless.map { |result| result["status"] }.uniq
      refute_empty plain, "the untested method must still yield a mutant"
      assert_equal ["uncovered"], plain.map { |result| result["status"] }.uniq
    end
  end

  def test_run_rejects_minitest_files_without_runnable_tests
    code, out, err = run_empty_suite

    assert_equal 2, code, "#{err}\n#{out}"
    assert_includes err, "no runnable minitest tests found"
    assert_empty out
    refute_includes err, "continuing without coverage-based selection"
  end

  def test_process_run_without_coverage_rejects_minitest_files_without_runnable_tests
    code, out, err = run_empty_suite("--no-coverage", "--isolation=process")

    assert_equal 2, code, "#{err}\n#{out}"
    assert_includes err, "no runnable minitest tests found"
  end

  def test_empty_suite_is_loaded_only_once_with_multiple_mutants
    in_project do
      FileUtils.mkdir_p("test")
      File.write("test/subject_test.rb", <<~RUBY)
        require "minitest/autorun"
        File.open("test_loads", "a") { |file| file.puts "loaded" }
      RUBY

      code, out, err = run_executable("run", "lib", "--report=json", "--per-line=all",
                                      "--no-coverage", "--isolation=process", "--env=SABAKU_TEST_GLOB=",
                                      "--env=SABAKU_NO_CACHE=1")

      assert_equal 2, code, "#{err}\n#{out}"
      assert_operator JSON.parse(out).fetch("mutants"), :>, 1
      assert_equal ["loaded"], File.readlines("test_loads", chomp: true)
    end
  end

  def test_run_reports_the_effective_glob_when_no_minitest_files_match
    in_project do
      glob = "spec/**/*_case.rb"
      code, out, err = run_executable("run", "lib", "--report=json",
                                      "--env=SABAKU_TEST_GLOB=#{glob}", "--env=SABAKU_NO_CACHE=1")

      assert_equal 2, code, err
      assert_includes err, "no minitest files matched #{glob.inspect}"
      assert_empty out
      refute_includes err, "continuing without coverage-based selection"
    end
  end

  def test_a_campaign_where_no_mutant_can_run_exits_2
    in_project do
      FileUtils.mkdir_p("test")
      File.write("test/subject_test.rb", "require \"missing_gem_xyz\"\n")

      code, out, err = start(["run", "lib", "--no-coverage", "--report=json"])
      payload = JSON.parse(out.lines.last)

      assert_equal 2, code
      assert_operator payload["error"], :>, 0
      assert_equal 0, payload["killed"]
      assert_includes err, "produced no result"
      assert_includes err, "first error at"
    end
  ensure
    reap_stragglers
  end

  # A basename of its own: `require` resolves by feature name, so a second
  # project with lib/subject.rb in the same process would silently reuse the
  # first project's copy and this test would pass for the wrong reason.
  def test_strengthening_a_test_invalidates_the_cached_verdict
    in_project do
      File.write("lib/counter.rb", "class Counter\n  def mul(a, b)\n    a * b\n  end\nend\n")
      FileUtils.mkdir_p("test")
      write_test("assert Counter.new.mul(2, 3)\n")

      _code, out, = start(["run", "lib", "--operators=aor", "--report=json"])
      weak = JSON.parse(out.lines.last)

      write_test("assert_equal 6, Counter.new.mul(2, 3)\n")
      _code, out, = start(["run", "lib", "--operators=aor", "--report=json"])
      strong = JSON.parse(out.lines.last)

      assert_operator weak["survived"], :>, 0, "the weak suite should have survivors"
      assert_equal 0, strong["survived"], "a cached verdict outlived the test that produced it"
      assert_operator strong["killed"], :>, 0
    end
  end

  # A probe decides this survivor from the dry run, so its duration proves no child ran.
  def test_weak_probes_decide_a_survivor_without_running_it
    in_project do
      File.write("lib/spin.rb", "class Spin\n  def sub(a, b)\n    a - b\n  end\nend\n")
      FileUtils.mkdir_p("test")
      write_test("assert_equal 5, Spin.new.sub(5, 0)\n", basename: "spin", klass: "SpinTest")

      code, out, err = run_executable("run", "lib", "--operators=aor", "--per-line=all", "--report=json")
      payload = JSON.parse(out.lines.last)

      assert_equal 0, code, err
      infected = payload["results"].select { |result| result["reason"] == "not_infected" }
      assert_equal 1, infected.size
      assert_equal "a + b", infected.first["mutant"]["replacement"]
      assert_equal 0.0, infected.first["duration"]
      assert_equal({ "not_infected" => 1 }, payload["survived_reasons"])
    end
  end

  def test_no_weak_runs_the_mutant_and_records_not_detected
    in_project do
      File.write("lib/spinner.rb", "class Spinner\n  def sub(a, b)\n    a - b\n  end\nend\n")
      FileUtils.mkdir_p("test")
      write_test("assert_equal 5, Spinner.new.sub(5, 0)\n", basename: "spinner", klass: "SpinnerTest")

      code, out, err = start(["run", "lib", "--operators=aor", "--per-line=all",
                              "--no-weak", "--report=json"])
      payload = JSON.parse(out.lines.last)

      assert_equal 0, code, err
      assert_equal({ "not_detected" => 1 }, payload["survived_reasons"])
    end
  end

  def test_kill_matrix_adds_rows_and_keeps_the_exit_code
    in_project do
      File.write("lib/tally.rb", "class Tally\n  def self.sum(a, b)\n    a + b\n  end\nend\n")
      FileUtils.mkdir_p("test")
      File.write("test/tally_test.rb", <<~RUBY)
        require "minitest/autorun"
        require "tally"

        class TallyTest < Minitest::Test
          def test_a_sum
            assert_equal 5, Tally.sum(2, 3)
          end

          def test_b_again
            assert_equal 4, Tally.sum(2, 2)
          end
        end
      RUBY
      argv = ["run", "lib/tally.rb", "--operators=aor", "--report=json", "--min-score=100"]

      off_code, off_out, off_err = with_env("SABAKU_NO_CACHE" => "1") { start(argv) }
      on_code, on_out, on_err = with_env("SABAKU_NO_CACHE" => "1") { start(argv + ["--kill-matrix"]) }

      assert_equal 0, off_code, off_err
      assert_equal off_code, on_code, on_err
      off = JSON.parse(off_out.lines.last)
      on = JSON.parse(on_out.lines.last)
      assert_equal off["score"], on["score"]
      assert(off["results"].none? { |result| result.key?("kills") })
      killed = on["results"].select { |result| result["status"] == "killed" }
      refute_empty killed
      killed.each do |result|
        assert_includes result["kills"]["killers"], result["failed_test"]
      end
    end
  end

  def test_help_lists_the_kill_matrix_flag
    code, out, = start(["help"])

    assert_equal 0, code
    assert_includes out, "--kill-matrix"
  end

  private

  def run_empty_suite(*options)
    in_project do
      FileUtils.mkdir_p("test")
      File.write("test/subject_test.rb", "require \"minitest/autorun\"\n")

      run_executable("run", "lib", "--report=json", "--env=SABAKU_TEST_GLOB=",
                     "--env=SABAKU_NO_CACHE=1", *options)
    end
  end

  def with_env(values)
    previous = values.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def write_test(assertion, basename: "counter", klass: "CounterTest")
    File.write("test/#{basename}_test.rb", <<~RUBY)
      require "minitest/autorun"
      require "#{basename}"

      class #{klass} < Minitest::Test
        def test_mul
          #{assertion.strip}
        end
      end
    RUBY
  end

  def total(list_output)
    list_output[/^(\d+) mutants$/, 1].to_i
  end

  def git(*args)
    system("git", *args, out: File::NULL, err: File::NULL) || raise("git #{args.join(" ")} failed")
  end

  def reap_stragglers
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    loop do
      pid = begin
        Process.waitpid(-1, Process::WNOHANG)
      rescue Errno::ECHILD
        return
      end
      return if pid.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(0.01) if pid.nil?
    end
  end
end
