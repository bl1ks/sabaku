# frozen_string_literal: true

require "digest"

module Sabaku
  # Campaign inputs beyond the mutated source that can change a verdict:
  #
  #   * a test whose body gained an assertion keeps its id, so the id alone says
  #     nothing about whether the test would notice the mutant now
  #   * a setup file decides which application boots and which hooks run
  #   * ENV and --require change what the child loads
  #   * fork and process isolation disagree about the same mutant
  #   * a deadline turns a hang into a timeout instead of a survivor
  #
  # The test digest covers every `.rb` under the test directories, not only the
  # `*_test.rb` files: a test helper is part of the suite and changes it just as
  # often. Ruby files under app/, config/, lib/, and packs/ can also affect a
  # verdict without a change to the mutated file; packs/ is application code in
  # a packwerk project. This is not a runtime dependency trace.
  Fingerprint = Data.define(:digest) do
    def self.for(config, adapter)
      baseline = config.respond_to?(:baseline) ? config.baseline : true
      parts = [
        # Older runners could report kills caused by the first-load hook itself.
        # Invalidate those verdicts without changing the cache storage format.
        "schema=2",
        "tests=#{test_digest(adapter)}",
        "project=#{project_digest(adapter.root.to_s)}",
        "setup=#{setup_digest(config)}",
        "env=#{stable(config.env)}",
        "requires=#{stable(config.requires)}",
        "isolation=#{config.isolation}",
        "baseline=#{!!baseline}",
        "weak=#{config.respond_to?(:weak) ? config.weak : false}",
        "timeout=#{format("%.6f", config.timeout)}"
      ]
      new(digest: Digest::SHA256.hexdigest(parts.join("\u0000")))
    end

    def self.test_digest(adapter)
      root = adapter.root.to_s
      prefix = root.end_with?("/") ? root : "#{root}/"
      files = adapter.test_files.flat_map { |file| Dir.glob(File.join(File.dirname(file), "**/*.rb")) }
      # A packwerk package's tests live under packs/<name>/test, and they
      # require the app's own test helper from the root test/ directory, which
      # is not beside them.
      files.concat(Dir.glob(File.join(root, "test", "**/*.rb")))
      digest = Digest::SHA256.new
      files.uniq.sort.each do |file|
        next unless File.file?(file)

        digest << file.delete_prefix(prefix) << "\u0000" << Digest::SHA256.file(file).hexdigest
      end
      digest.hexdigest
    end

    def self.project_digest(root)
      digest = Digest::SHA256.new
      Dir.glob("{app,config,lib,packs}/**/*.rb", base: root).sort.each do |relative|
        file = File.join(root, relative)
        next unless File.file?(file)

        digest << relative << "\u0000" << Digest::SHA256.file(file).hexdigest
      end
      digest.hexdigest
    end

    def self.setup_digest(config)
      path = config.respond_to?(:setup_path) ? config.setup_path : nil
      return Digest::SHA256.file(path.to_s).hexdigest if path && File.file?(path.to_s)

      setup = config.respond_to?(:setup) ? config.setup : nil
      return "none" unless setup.is_a?(Setup)

      hooks = setup.hooks.flat_map do |event, list|
        list.map { |hook| "#{event}:#{Array(hook.source_location).join(":")}:#{hook.arity}" }
      end
      Digest::SHA256.hexdigest([setup.env_vars.sort, setup.require_paths, hooks.sort].inspect)
    end

    # Hash order in a config hash must not change the key.
    def self.stable(value)
      case value
      when Hash then value.sort.map { |key, item| "#{key}=#{item}" }.join(",")
      when Array then value.join(",")
      else value.to_s
      end
    end
  end
end
