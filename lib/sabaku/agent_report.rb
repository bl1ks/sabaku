# frozen_string_literal: true

require "json"
require "fileutils"

module Sabaku
  # The machine contract for a coding agent. It answers three questions the
  # terminal summary cannot answer on its own:
  #
  #   * can this run be trusted: measured vs cached vs probed vs not run
  #   * which tests ran and passed for each survivor
  #   * what changed since the previous agent run
  #
  # It is opt-in (`--report=agent`). The terminal report and the historical
  # `--report=json` shape are untouched. Every list carries `total` and
  # `truncated`; arrays are sorted; no wall-clock value enters the payload, so
  # two runs over the same tree are byte-identical.
  class AgentReport
    SCHEMA_VERSION = "sabaku.agent/v1"
    STATE_FILE = ".sabaku-agent-state.json"
    ITEM_LIMIT = 50

    attr_reader :report, :config, :exit_code, :previous

    def initialize(report, config, exit_code:, selected_tests: {}, cached_ids: [],
                   mutants_total: nil, next_actions: false)
      @report = report
      @config = config
      @exit_code = Integer(exit_code)
      @selected_tests = selected_tests || {}
      @cached_ids = Array(cached_ids).map(&:to_s)
      @mutants_total = mutants_total.nil? ? report.results.size : Integer(mutants_total)
      @include_actions = next_actions ? true : false
      @previous = load_previous
    end

    def to_h
      {
        "schema_version" => SCHEMA_VERSION,
        "command" => "run",
        "sabaku_version" => VERSION,
        "exit_code" => exit_code,
        "status" => campaign_status,
        "score" => score_block,
        "summary" => summary_block,
        "measurement" => measurement_block,
        "gaps" => truncate(gap_items, gap_items.size),
        "previous" => previous_block
      }.tap do |payload|
        payload["next_actions"] = truncate(action_items, gap_items.size) if @include_actions
      end
    end

    # The next run reads this file to answer "what changed". A write failure
    # costs the diff, never the campaign, so it is reported as false.
    def record!
      statuses = report.results.to_h { |result| [result.mutant.id, result.status.to_s] }.sort.to_h
      state = {
        "schema_version" => SCHEMA_VERSION,
        "statuses" => statuses,
        "gap_ids" => gap_results.map(&:mutant).map(&:id).sort,
        "score_pct" => score_pct
      }
      temporary = "#{state_path}.#{Process.pid}.tmp"
      File.write(temporary, JSON.pretty_generate(state) + "\n")
      File.rename(temporary, state_path)
      true
    rescue SystemCallError, JSON::GeneratorError, TypeError
      false
    end

    def state_path
      self.class.state_path(config)
    end

    def self.state_path(config)
      directory = if config.respond_to?(:output) && config.output
                    File.dirname(File.expand_path(config.output.to_s))
                  else
                    Dir.pwd
                  end
      File.join(directory, STATE_FILE)
    end

    def self.list(mutants, total:, exit_code:)
      items = Array(mutants).map do |mutant|
        {
          "id" => mutant.id,
          "status" => "not_run",
          "measurement" => "not_run",
          "path" => mutant.path,
          "line" => mutant.line,
          "column" => mutant.column,
          "operator" => mutant.operator.to_s,
          "node" => mutant.node_kind,
          "original" => mutant.original,
          "replacement" => mutant.replacement
        }
      end
      {
        "schema_version" => SCHEMA_VERSION,
        "command" => "list",
        "sabaku_version" => VERSION,
        "exit_code" => Integer(exit_code),
        "status" => "not_run",
        "mutants" => truncate(items, Integer(total))
      }
    end

    def self.gap(report, exit_code:)
      {
        "schema_version" => SCHEMA_VERSION,
        "command" => "gap",
        "sabaku_version" => VERSION,
        "exit_code" => Integer(exit_code),
        "status" => Integer(exit_code).zero? ? "ok" : "failed",
        "score" => {
          "value_pct" => report.measured ? Report.pct(report.score) : nil,
          "measured" => report.measured
        },
        "mutants" => report.mutants,
        "missing" => truncate(report.missing.map(&:to_h), report.missing.size),
        "excess" => truncate(report.excess.map(&:to_h), report.excess.size),
        "uncertain" => truncate(report.uncertain.map(&:to_h), report.uncertain.size),
        "summary" => report.summary
      }
    end

    def self.truncate(items, total)
      items = Array(items)
      shown = items.first(ITEM_LIMIT)
      {
        "items" => shown,
        "total" => Integer(total),
        "truncated" => Integer(total) > shown.size
      }
    end

    private

    def truncate(items, total) = self.class.truncate(items, total)

    def campaign_status
      return "failed" if report.counts[:error].positive?
      return "not_measured" unless report.measured?
      return "partial" if report.counts[:uncovered].positive? || report.counts[:skipped].positive?

      "measured"
    end

    def score_pct
      report.measured? ? report.score_pct : nil
    end

    def score_block
      {
        "value_pct" => score_pct,
        "killed" => report.counts[:killed],
        "denominator" => report.denominator,
        "measured" => report.measured?
      }
    end

    def summary_block
      counts = report.counts
      {
        "mutants" => report.results.size,
        "mutants_total" => @mutants_total,
        "measured" => report.denominator,
        "killed" => counts[:killed],
        "survived" => counts[:survived],
        "timeout" => counts[:timeout],
        "uncovered" => counts[:uncovered],
        "error" => counts[:error],
        "skipped" => counts[:skipped],
        "not_measured" => counts[:uncovered] + counts[:skipped],
        "truncated" => @mutants_total > report.results.size
      }
    end

    def measurement_block
      counts = Hash.new(0)
      report.results.each { |result| counts[measurement_of(result)] += 1 }
      {
        "executed" => counts["executed"],
        "cached" => counts["cached"],
        "probe" => counts["probe"],
        "not_run" => counts["not_run"],
        "errored" => counts["errored"]
      }
    end

    def measurement_of(result)
      id = result.mutant.id
      return "errored" if result.status == :error
      return "cached" if @cached_ids.include?(id)

      case result.status
      when :error then "errored"
      when :uncovered, :skipped then "not_run"
      when :survived then result.reason == :not_infected ? "probe" : "executed"
      else "executed"
      end
    end

    def gap_results
      @gap_results ||= report.results.reject(&:killed?).sort_by do |result|
        mutant = result.mutant
        [mutant.path, mutant.line, mutant.column, mutant.id]
      end
    end

    def gap_items
      @gap_items ||= gap_results.map do |result|
        value = result.mutant
        measurement = measurement_of(result)
        run = passed = []
        if measurement == "executed" && result.survived?
          run = Array(@selected_tests[value.id]).map(&:to_s).sort
          passed = run
        end
        item = {
          "id" => value.id,
          "status" => result.status.to_s,
          "measurement" => measurement,
          "path" => value.path,
          "line" => value.line,
          "column" => value.column,
          "operator" => value.operator.to_s,
          "node" => value.node_kind,
          "original" => value.original,
          "replacement" => value.replacement,
          "reason" => result.survived? ? result.reason&.to_s : nil,
          "failed_test" => result.failed_test,
          "tests_run" => run,
          "tests_passed" => passed
        }
        item["diagnostic"] = result.message if result.message && %i[error skipped].include?(result.status)
        item
      end
    end

    def action_items
      gap_items.filter_map do |item|
        kind = case item["status"]
               when "uncovered" then "cover_line"
               when "timeout" then "inspect_timeout"
               when "error" then "inspect_error"
               when "skipped" then "inspect_skip"
               when "survived"
                 item["reason"] == "not_infected" ? "review_equivalence" : "strengthen_assertion"
               end
        next unless kind

        {
          "kind" => kind,
          "mutant_id" => item["id"],
          "path" => item["path"],
          "line" => item["line"],
          "original" => item["original"],
          "replacement" => item["replacement"],
          "reason" => item["reason"],
          "tests_run" => item["tests_run"],
          "tests_passed" => item["tests_passed"]
        }
      end
    end

    def previous_block
      return { "available" => false, "reason" => "no_previous_run" } unless previous

      before = previous.fetch("statuses", {})
      after = report.results.to_h { |result| [result.mutant.id, result.status.to_s] }
      changed = (before.keys & after.keys).select { |id| before[id] != after[id] }.sort.map do |id|
        { "id" => id, "from" => before[id], "to" => after[id] }
      end
      before_gaps = Array(previous["gap_ids"]).sort
      after_gaps = gap_results.map { |result| result.mutant.id }.sort
      {
        "available" => true,
        "score_pct" => { "from" => previous["score_pct"], "to" => score_pct },
        "mutants" => {
          "added" => (after.keys - before.keys).size,
          "removed" => (before.keys - after.keys).size
        },
        "status_changed" => changed,
        "gaps_opened" => (after_gaps - before_gaps).sort,
        "gaps_closed" => (before_gaps - after_gaps).sort
      }
    end

    def load_previous
      return nil unless File.file?(state_path)

      state = JSON.parse(File.read(state_path))
      return nil unless state.is_a?(Hash) && state["schema_version"] == SCHEMA_VERSION
      return nil unless state["statuses"].is_a?(Hash)

      state
    rescue JSON::ParserError, SystemCallError
      nil
    end
  end
end
