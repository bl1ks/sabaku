# frozen_string_literal: true

require "optparse"
require "json"

module Sabaku
  # Argument parsing and the three verbs. The CLI is the only place that touches a project's
  # filesystem layout: everything below takes paths and a frozen Config.
  class CLI
    EXIT_OK = 0
    EXIT_BELOW_SCORE = 1
    EXIT_ERROR = 2

    def self.start(argv, out: $stdout, err: $stderr)
      new(argv, out: out, err: err).run
    end

    def initialize(argv, out: $stdout, err: $stderr)
      @argv = argv.dup
      @out = out
      @err = err
    end

    def run
      command = @argv.shift
      case command
      when nil, "-h", "--help", "help"
        @out.puts(help)
        EXIT_OK
      when "-v", "--version", "version"
        @out.puts("sabaku #{VERSION}")
        EXIT_OK
      when "run" then run_command
      when "gap" then gap_command
      when "list" then list_command
      when "doctor" then doctor_command
      else
        @err.puts("unknown command #{command.inspect}, try `sabaku help`")
        EXIT_ERROR
      end
    rescue Sabaku::Error, OptionParser::ParseError => e
      @err.puts("mutation: #{e.message}")
      EXIT_ERROR
    rescue LoadError => e
      # LoadError is a ScriptError, not a StandardError, so it would otherwise escape the
      # CLI and exit 1 with a raw backtrace, which reads like a test failure.
      @err.puts("mutation: #{e.message}")
      @err.puts("mutation: a gem the suite needs is not installed; add it to your bundle")
      EXIT_ERROR
    rescue StandardError => e
      @err.puts("mutation: #{e.class}: #{e.message}")
      @err.puts(e.backtrace.first(8).join("\n")) if ENV["SABAKU_DEBUG"]
      EXIT_ERROR
    end

    private

    def run_command
      options = parse
      return EXIT_OK unless options

      cfg = build_config(options)
      Boot.env(cfg)
      sources = load_sources(cfg)
      analyzer = Analyzer.new(sources, cfg)
      all_mutants = analyzer.mutants
      mutants = all_mutants
      mutants = mutants.first(options[:limit]) if options[:limit]
      if mutants.empty?
        @err.puts("mutation: no mutants to run (check the paths and --diff)")
        return EXIT_OK
      end

      adapter = start_adapter
      coverage = collect_coverage(cfg, adapter, sources, mutants)
      if coverage.nil?
        # Selection failed. Running every test for every mutant is slow but correct;
        # an empty map would instead mark every mutant uncovered and score the run 0.
        @err.puts("mutation: continuing without coverage-based selection")
        cfg = cfg.with(coverage: false)
        coverage_map = CoverageMap.empty
        weak = nil
      else
        coverage_map, weak = coverage
      end
      runner = Runner.new(cfg, analyzer: analyzer, adapter: adapter,
                               coverage_map: coverage_map, weak: weak)
      results = runner.call(mutants)

      matrix = kill_matrix(cfg, results, runner, coverage_map, adapter)
      report = Report.new(results, cfg, kill_matrix: matrix)
      errored = report.counts[:error]
      status = if errored.positive?
                 EXIT_ERROR
               elsif options[:min_score] && report.score_pct < options[:min_score]
                 EXIT_BELOW_SCORE
               else
                 EXIT_OK
               end
      emit(report, cfg, exit_code: status, selected_tests: runner.selections,
                       cached_ids: runner.cached_ids, mutants_total: all_mutants.size)
      if errored.positive?
        @err.puts("mutation: #{errored} of #{report.results.size} mutants produced no " \
                  "result, so the score excludes them and does not measure the suite")
        first = report.results.find { |result| result.status == :error }
        @err.puts("mutation: first error at #{first.mutant.path}:#{first.mutant.line} " \
                  "#{first.message}") if first
      end

      status
    ensure
      finish_campaign(cfg) if cfg
    end

    # The missing/excess audit. It runs the same campaign as `run` with the kill
    # matrix on, then attaches a witness to every survivor it can and deletes the
    # tests the matrix calls redundant. A mismatch between the dominance
    # prediction and the deletion run is a detector bug, so it exits 2.
    def gap_command
      options = parse
      return EXIT_OK unless options

      cfg = build_config(options).with(kill_matrix: true)
      Boot.env(cfg)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sources = load_sources(cfg)
      analyzer = Analyzer.new(sources, cfg)
      mutants = analyzer.mutants
      mutants = mutants.first(options[:limit]) if options[:limit]
      if mutants.empty?
        @err.puts("mutation: no mutants to audit (check the paths and --diff)")
        return EXIT_OK
      end

      adapter = start_adapter
      previous_cache = ENV["SABAKU_NO_CACHE"]
      coverage = collect_coverage(cfg, adapter, sources, mutants)
      if coverage.nil?
        @err.puts("mutation: gap needs coverage-based test selection")
        return EXIT_ERROR
      end

      coverage_map, weak = coverage
      # The coverage pass runs the project's own tests. A test that exercises the
      # cache must see the environment the project gave it, so the audit only
      # disables the cache for the campaigns it owns.
      ENV["SABAKU_NO_CACHE"] = "1"
      runner = Runner.new(cfg, analyzer: analyzer, adapter: adapter,
                               coverage_map: coverage_map, weak: weak)
      results = runner.call(mutants)
      matrix = KillMatrix.from(results, universe: coverage_map.test_ids | adapter.test_ids,
                                        selected: runner.selections)
      report = Gap::Detector.new(
        config: cfg, results: results, matrix: matrix, runner: runner,
        coverage_map: coverage_map, weak: weak, adapter: adapter, analyzer: analyzer,
        sources: sources, mutants: mutants, assertions: @assertion_counts || {},
        witness_mode: options[:witness] || :search,
        verify_mode: options[:verify_excess] || :all,
        max_witnesses: options[:max_witnesses] || 25,
        max_deletions: options[:max_deletions] || 12,
        started_at: started_at
      ).call
      status = if report.summary[:errors].positive? || report.summary[:mismatches].positive?
                 EXIT_ERROR
               else
                 EXIT_OK
               end
      emit_gap(report, cfg, exit_code: status)

      if report.summary[:errors].positive?
        @err.puts("mutation: #{report.summary[:errors]} mutants produced no result; " \
                  "the gap report excludes them")
      end
      if report.summary[:mismatches].positive?
        @err.puts("mutation: #{report.summary[:mismatches]} excess predictions did not " \
                  "survive deletion; treat the detector as buggy")
      end
      status
    ensure
      if defined?(previous_cache)
        previous_cache.nil? ? ENV.delete("SABAKU_NO_CACHE") : ENV["SABAKU_NO_CACHE"] = previous_cache
      end
      finish_campaign(cfg) if cfg
    end

    # The coverage pass ran every test, so its ids name the tests no mutant selected. The
    # matrix is advice, so it never changes the exit code.
    def kill_matrix(cfg, results, runner, coverage_map, adapter)
      return nil unless cfg.kill_matrix

      universe = coverage_map.test_ids | (adapter.preloaded? ? adapter.test_ids : [])
      KillMatrix.from(results, universe: universe, selected: runner.selections)
    end

    # after_campaign runs once, after the last child, before the process exits.
    # A cleanup hook that raises is reported without changing the campaign's
    # verdict: the campaign already happened, and bin/sabaku's exit! is what
    # makes this hook the only place a setup file can clean up.
    def finish_campaign(cfg)
      Boot.fire(cfg, :after_campaign)
    rescue BootError => e
      @err.puts("mutation: #{e.message}")
    end

    def list_command
      options = parse
      return EXIT_OK unless options

      cfg = build_config(options)
      all_mutants = Analyzer.new(load_sources(cfg), cfg).mutants
      mutants = options[:limit] ? all_mutants.first(options[:limit]) : all_mutants
      if %i[json agent].include?(cfg.report)
        payload = AgentReport.list(mutants, total: all_mutants.size, exit_code: EXIT_OK)
        @out.puts(JSON.generate(payload))
        File.write(cfg.output, JSON.pretty_generate(payload)) if cfg.output
        return EXIT_OK
      end
      return EXIT_OK if cfg.report == :quiet

      mutants.group_by(&:path).each do |path, list|
        @out.puts("#{path}  (#{list.size})")
        list.each { |m| @out.puts(format("  %5d  %-16s %s", m.line, m.operator, m.description)) }
      end
      @out.puts("\n#{mutants.size} mutants")
      EXIT_OK
    end

    def doctor_command
      @out.puts("sabaku #{VERSION}")
      @out.puts("  ruby       #{RUBY_VERSION}")
      @out.puts("  prism      #{defined?(Prism::VERSION) ? Prism::VERSION : "missing"}")
      @out.puts("  minitest   #{framework_version("minitest", "Minitest::VERSION")}")
      @out.puts("  data       #{defined?(Data) ? "ok" : "missing"}")
      @out.puts("  coverage   #{require_coverage}")
      @out.puts("  cpus       #{cpu_count}")
      @out.puts("  operators  #{Operator::Registry.ids.join(", ")}")
      EXIT_OK
    end

    # Doctor has to answer "will the suite work here", which means trying the require
    # rather than reporting whether somebody else already loaded it.
    def framework_version(gem_name, constant)
      require gem_name
      value = constant.split("::").reduce(Object) { |scope, name| scope.const_get(name) }
      value.to_s
    rescue LoadError
      "missing (#{gem_name} is not installed)"
    end

    def require_coverage
      require "coverage"
      "ok"
    rescue LoadError
      "missing"
    end

    def parse
      options = {}
      parser = OptionParser.new do |o|
        o.banner = "usage: mutation <run|list|doctor> [paths] [options]"
        o.on("--jobs=N", Integer, "mutants in flight at once") { |v| options[:jobs] = v }
        o.on("--timeout=SEC", Float, "per-mutant deadline") { |v| options[:timeout] = v }
        o.on("--operators=LIST", "comma separated operator ids") do |v|
          options[:operators] = v.split(",").map(&:strip).reject(&:empty?).map(&:to_sym)
        end
        o.on("--per-line=N|all", "mutants kept per line (default 1, all = mutant depth)") do |v|
          options[:per_line] = v
        end
        o.on("--diff=PATH", "JSON {path => [lines]} to restrict mutation") do |v|
          raw = JSON.parse(File.read(v))
          options[:diff_ranges] = raw.to_h do |path, lines|
            [relative(path), lines.map { |l| Array(l).first..Array(l).last }]
          end
        end
        o.on("--since=REV", "only mutate lines that changed since REV") { |v| options[:since] = v }
        o.on("--fail-fast", "stop at the first surviving mutant") { options[:fail_fast] = true }
        o.on("--[no-]baseline", "refuse to score a suite that is already red") { |v| options[:baseline] = v }
        o.on("--env=KEY=VALUE", "ENV entry set before the suite loads (repeatable)") do |v|
          key, value = v.split("=", 2)
          raise OptionParser::InvalidArgument, "--env needs KEY=VALUE" if value.nil?

          (options[:env] ||= {})[key] = value
        end
        o.on("--require=PATH", "require after coverage starts, before the tests (repeatable)") do |v|
          (options[:requires] ||= []) << v
        end
        o.on("--setup=PATH", "Ruby file with boot hooks (env, require_path, after_boot, ...)") do |v|
          options[:setup_path] = v
        end
        o.on("--[no-]coverage", "select tests by line coverage") { |v| options[:coverage] = v }
        o.on("--[no-]weak", "skip the dry-run probes that decide uninfected survivors") { |v| options[:weak] = v }
        o.on("--[no-]kill-matrix", "run every selected test against each killed mutant and report redundant tests") do |v|
          options[:kill_matrix] = v
        end
        o.on("--witness=MODE", %w[off observed search],
             "gap: attach witnesses from the dry run, a method trace, or generated inputs") do |v|
          options[:witness] = v.to_sym
        end
        o.on("--verify-excess=MODE", %w[all dangerous none],
             "gap: delete every redundant test, only risky ones, or none") do |v|
          options[:verify_excess] = v.to_sym
        end
        o.on("--max-witnesses=N", Integer, "gap: cap the witness searches") do |v|
          options[:max_witnesses] = v
        end
        o.on("--max-deletions=N", Integer, "gap: cap the deletion campaigns") do |v|
          options[:max_deletions] = v
        end
        o.on("--isolation=MODE", "fork or process") { |v| options[:isolation] = v.to_sym }
        o.on("--report=FORMAT", "terminal, json, agent, quiet") { |v| options[:report] = v.to_sym }
        o.on("--agent-hints", "agent report: add next_actions") { options[:agent_hints] = true }
        o.on("--output=PATH", "write the JSON report here") { |v| options[:output] = v }
        o.on("--min-score=PCT", Float, "exit 1 when the reported score is below this") do |v|
          options[:min_score] = v
        end
        o.on("--exclude=GLOB", "skip files") { |v| (options[:exclude] ||= []) << v }
        o.on("--limit=N", Integer, "cap the number of mutants") { |v| options[:limit] = v }
        o.on("-h", "--help", "this") do
          @out.puts(o.to_s)
          throw(:help, :help)
        end
      end
      caught = catch(:help) do
        parser.parse!(@argv)
        :none
      end
      return nil if caught == :help

      options[:paths] = @argv.dup unless @argv.empty?
      options
    end

    def build_config(options)
      overrides = options.dup
      if (path = overrides.delete(:setup_path))
        overrides[:setup] = load_setup(path)
        overrides[:setup_path] = path
      end
      if (revision = overrides.delete(:since))
        changed = Diff.git_ranges(revision)
        overrides[:diff_ranges] = Diff.intersect(overrides[:diff_ranges], changed)
      end
      keys = %i[paths exclude operators jobs timeout per_line diff_ranges
                coverage isolation report output env requires setup setup_path fail_fast baseline weak
                kill_matrix agent_hints]
      Config.default(**overrides.slice(*keys))
    end

    # A setup file is configuration, not a test. A syntax error in it is a sabaku
    # error that names the file, not a Ruby backtrace that reads like a red suite
    # and exits 1.
    def load_setup(path)
      Sabaku.setup(path)
    rescue ScriptError => e
      raise Sabaku::Error, "setup file #{path} could not be loaded: #{e.class}: #{e.message}"
    end

    def load_sources(cfg)
      patterns = cfg.paths.empty? ? ["lib/**/*.rb"] : cfg.paths
      files = patterns.flat_map do |pattern|
        File.directory?(pattern) ? Dir.glob(File.join(pattern, "**/*.rb")) : Dir.glob(pattern)
      end
      files = files.uniq.reject { |f| File.directory?(f) }.reject { |f| excluded?(f, cfg.exclude) }
      raise Sabaku::Error, "no Ruby files matched #{patterns.inspect}" if files.empty?

      files.sort.map { |file| Source.new(relative(file), File.read(file)) }
    end

    def excluded?(file, globs)
      globs.any? { |glob| File.fnmatch?(glob, relative(file), File::FNM_PATHNAME | File::FNM_EXTGLOB) }
    end

    # The analyzer keys a file by its project-relative path, and `git diff` and a
    # --diff JSON hand out keys in that same shape. A path the user types may
    # carry a `./` or be absolute, so normalize before either side is compared.
    def relative(file)
      absolute = File.expand_path(file)
      prefix = Dir.pwd.end_with?("/") ? Dir.pwd : "#{Dir.pwd}/"
      absolute.delete_prefix(prefix)
    end

    def start_adapter
      Adapters::MinitestAdapter.new
    rescue LoadError => e
      raise Sabaku::Error,
            "the minitest adapter cannot be loaded (#{e.message}). " \
            "Add minitest to your bundle."
    end

    # -> [CoverageMap, Weak::Report | nil], or nil when selection is unavailable and the
    # caller turns it into --no-coverage.
    def collect_coverage(cfg, adapter, sources, mutants = nil)
      return [CoverageMap.empty, nil] unless cfg.coverage
      return [CoverageMap.empty, nil] unless defined?(Adapters::CoverageSampler)

      sampler = Adapters::CoverageSampler.new(cfg, adapter, sources, mutants: mutants)
      map = sampler.call
      @assertion_counts = sampler.assertion_counts
      [map, sampler.weak_report]
    rescue BaselineError, BootError, TestDiscoveryError
      # Disabling selection cannot fix a broken or missing suite or a failed boot.
      raise
    rescue StandardError, LoadError => e
      @err.puts("mutation: coverage collection failed (#{e.class}: #{e.message})")
      nil
    end

    def emit(report, cfg, exit_code: EXIT_OK, selected_tests: {}, cached_ids: [],
             mutants_total: nil)
      payload = nil
      case cfg.report
      when :quiet then nil
      when :json then @out.puts(report.to_json)
      when :agent
        agent = AgentReport.new(report, cfg, exit_code: exit_code,
                                            selected_tests: selected_tests,
                                            cached_ids: cached_ids,
                                            mutants_total: mutants_total,
                                            next_actions: cfg.agent_hints)
        payload = agent.to_h
        @out.puts(JSON.generate(payload))
        agent.record!
      else @out.print(report.to_terminal)
      end
      return unless cfg.output

      File.write(cfg.output, JSON.pretty_generate(payload || report.to_h))
      @out.puts("wrote #{cfg.output}") if cfg.report == :terminal
    end

    def emit_gap(report, cfg, exit_code: EXIT_OK)
      payload = nil
      case cfg.report
      when :quiet then nil
      when :json then @out.puts(report.to_json)
      when :agent
        payload = AgentReport.gap(report, exit_code: exit_code)
        @out.puts(JSON.generate(payload))
      else @out.print(report.to_terminal)
      end
      return unless cfg.output

      File.write(cfg.output, JSON.pretty_generate(payload || report.to_h))
      @out.puts("wrote #{cfg.output}") if cfg.report == :terminal
    end

    def cpu_count
      File.read("/proc/cpuinfo").scan(/^processor/).size
    rescue StandardError
      Integer(ENV.fetch("NUMBER_OF_PROCESSORS", 1))
    end

    def help
      <<~HELP
        sabaku #{VERSION} - mutation testing for minitest

          sabaku run [paths]     mutate, run the covering tests, report
          sabaku gap [paths]     attach witnesses to survivors and verify redundant tests
          sabaku list [paths]    show the mutants without running them
          sabaku doctor          report the environment

        Common options:
          --jobs=N                   mutants in flight at once
          --timeout=SEC              per-mutant deadline (default 5)
          --operators=aor,ror,...    enabled operators
          --per-line=N|all           mutants kept per line (default 1; all = mutant depth)
          --diff=PATH                only mutate the lines in {"path" => [lines]}
          --since=REV                only mutate lines changed since a git revision
          --fail-fast                stop at the first surviving mutant
          --[no-]baseline            refuse to score a suite that is already red (default on)
          --[no-]weak                dry-run probes that decide uninfected survivors
          --kill-matrix              run every selected test against each killed mutant and
                                     report redundant tests (the score does not change)
          --witness=off|observed|search
                                     gap: how far to search for a survivor's witness
          --verify-excess=all|dangerous|none
                                     gap: delete redundant tests and rerun the campaign
          --max-witnesses=N          gap: cap witness searches (default 25)
          --max-deletions=N          gap: cap deletion campaigns (default 12)
          --env=KEY=VALUE            ENV set before the suite loads (repeatable)
          --require=PATH             require after coverage starts, before the tests
          --setup=PATH               Ruby file with boot hooks for Rails and friends
          --isolation=fork|process   fork from a preloaded suite, or a fresh process
          --report=terminal|json|agent|quiet
                                     output format (agent = machine contract)
          --agent-hints              agent report: add next_actions
          --output=PATH              write the JSON report
          --min-score=PCT            exit 1 when the reported score is below this

        Exit codes: 0 ok, 1 when the reported score is below --min-score,
                    2 error, or any mutant that produced no result.
      HELP
    end
  end
end
