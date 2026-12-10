#!/usr/bin/env ruby
# frozen_string_literal: true

require 'optparse'

module Binpacker
  class CLI
    def self.start(args)
      new(args).run
    end

    def initialize(args)
      @args = args.dup
      @command = nil
      @profile = nil
      @passthrough = []
      @quiet = false
      @incremental = false
      @report_path = nil
      @base_path = nil
      @output_path = nil
      @skill_list = false
      @skill_path = false
      @skill_describe = false
      @skill_name = nil
      @map_path = nil
      @timings_path = nil
      @json_path = nil
      @ranges_file = nil
      # A CI matrix sets env vars far more easily than it rewrites the command a Makefile target runs, so
      # BINPACKER_SHARD is a first-class way in; an explicit --shard still wins over it.
      @shard_spec = ENV.fetch('BINPACKER_SHARD', nil)
      parse!
    end

    def run
      case @command
      when 'calibrate'
        cmd_calibrate
      when 'run'
        cmd_run
      when 'shards-check'
        cmd_shards_check
      when 'shards-merge'
        cmd_shards_merge
      when 'impact'
        cmd_impact
      when 'init'
        cmd_init
      when 'skill'
        cmd_skill
      when 'describe'
        cmd_describe
      when '--version', '-v'
        puts "binpacker #{Binpacker::VERSION}"
      when '--help', '-h', nil
        print_help
      else
        warn "unknown command: #{@command}"
        print_help
        exit 1
      end
    end

    private

    def parse!
      parser = OptionParser.new do |opts|
        opts.banner = 'Usage: binpacker <command> [options]'

        opts.on('--profile PROFILE', 'Profile name from binpacker.yml') do |v|
          @profile = v
        end

        opts.on('--version', 'Show version') do
          @command ||= '--version'
        end

        opts.on('--help', 'Show help') do
          @command ||= '--help'
        end

        opts.on('--quiet', 'Suppress worker output') do
          @quiet = true
        end

        opts.on('--incremental', 'Calibrate only tests without timing data') do
          @incremental = true
        end

        opts.on('--report PATH', '(run) Write a JSON run report to PATH') do |v|
          @report_path = v
        end

        opts.on('--shard K/N', '(run) Run only shard K of N (1-based)') do |v|
          @shard_spec = v
        end

        opts.on('--base PATH', '(shards-merge) The timing file every shard started from') do |v|
          @base_path = v
        end

        opts.on('--output PATH', '(shards-merge) Where to write the merged timing file') do |v|
          @output_path = v
        end

        opts.on('--map PATH', '(impact replay) The impact map to replay against') do |v|
          @map_path = v
        end

        opts.on('--timings PATH', '(impact replay) The timing file to weigh Tests with') do |v|
          @timings_path = v
        end

        opts.on('--json PATH', '(impact replay) Write the per-range results and summary as JSON') do |v|
          @json_path = v
        end

        opts.on('--ranges-file PATH', '(impact replay) Read BASE..HEAD ranges from PATH, one per line') do |v|
          @ranges_file = v
        end

        opts.on('--list', '(skill) List bundled skills') do
          @skill_list = true
        end

        opts.on('--path', '(skill) Print the SKILL.md path for <name>') do
          @skill_path = true
        end

        opts.on('--describe', '(skill) Report project state and next skill') do
          @skill_describe = true
        end
      end

      # Extract passthrough arguments after "--"
      if (split_idx = @args.index('--'))
        @passthrough = @args[(split_idx + 1)..] || []
        @args = @args[0...split_idx]
      end

      remaining = parser.parse(@args)
      # A positional command wins; otherwise keep any command an option set
      # (e.g. --version), so `binpacker --version` isn't clobbered to nil.
      @command = remaining.shift || @command
      @skill_name = remaining.first
      # `shards-check` and `shards-merge` take a list of paths, so the positionals stay available in full rather
      # than being consumed into the single-name slot `skill` uses.
      @shard_reports = remaining
    end

    def cmd_init
      config_path = Pathname.pwd.join('binpacker.yml')
      if config_path.exist?
        puts "binpacker.yml already exists at #{config_path}"
        exit 1
      end

      framework = detect_framework
      unless ProjectState::SUPPORTED_FRAMEWORKS.include?(framework)
        warn "Detected #{framework} — binpacker supports rspec and minitest only."
        warn 'No binpacker.yml was created.'
        exit 1
      end
      pattern = framework == 'minitest' ? 'test/**/*_test.rb' : 'spec/**/*_spec.rb'
      runner = framework

      yaml = <<~YAML
        profiles:
          default:
            test_runner: #{runner}
            workers: auto
            timing_file: binpacker.timings
            test_pattern: "#{pattern}"
            scheduler:
              algorithm: multifit
              steal_enabled: true
          ci:
            extends: default
            workers: 4
      YAML

      config_path.write(yaml)
      puts "Created #{config_path}"
      puts "Detected test framework: #{framework}"
      puts ''
      puts 'Next steps:'
      puts '  1. binpacker calibrate   (seed timing data)'
      puts '  2. binpacker run          (run in parallel)'
    end

    def cmd_calibrate
      config = Config.new(profile: @profile)
      discovery_klass = config.test_runner == 'rspec' ? RSpecDiscovery : MinitestDiscovery
      tests = discovery_klass.new(config).enumerate

      cal = Calibration.new(config)

      if @incremental
        puts "Calibrating (incremental) #{tests.size} tests..."
      else
        puts "Calibrating #{tests.size} tests..."
      end

      timings = cal.run(tests, incremental: @incremental)

      total = timings.sum { |t| t[:time] }
      measured = timings.size
      skipped = tests.size - measured
      summary = "Calibration complete: #{measured} #{pluralize(measured, 'test')} in #{total.round(2)}s"
      summary += " (#{skipped} skipped, already measured)" if @incremental && skipped.positive?
      puts summary
      puts "Timing data written to #{config.timing_file}"
    end

    def cmd_skill
      return cmd_describe if @skill_describe

      if @skill_path
        path = Skills.path(@skill_name)
        if path
          puts path
        else
          warn "unknown skill: #{@skill_name}"
          exit 1
        end
      elsif @skill_name && !@skill_list
        print_skill(@skill_name)
      else
        list_skills
      end
    end

    def cmd_describe
      state = ProjectState.new
      puts 'binpacker project state:'
      puts "  config (binpacker.yml): #{state.config_present? ? 'present' : 'missing'}"
      puts "  timing data:            #{state.timing_present? ? 'present' : 'missing'}"
      puts "  test framework:         #{state.framework || 'not detected'}"
      puts "  CI wired for binpacker: #{state.ci_wired? ? 'yes' : 'no'}"
      puts ''

      unless state.supported_framework?
        puts "binpacker supports rspec and minitest; #{state.framework} is not supported yet."
        puts "Setup cannot proceed against a #{state.framework} suite."
        return
      end

      rec = state.recommendation
      puts "Recommended next skill: #{rec}"
      puts "Run `binpacker skill #{rec}` to load its instructions."
    end

    def list_skills
      skills = Skills.list
      if skills.empty?
        puts 'No bundled skills found.'
        return
      end
      puts 'Bundled skills:'
      skills.each { |s| puts "  #{s[:name]}" }
      puts ''
      puts "Print a skill's instructions with `binpacker skill <name>`."
    end

    def print_skill(name)
      unless Skills.exist?(name)
        warn "unknown skill: #{name}"
        warn 'Run `binpacker skill` to list bundled skills.'
        exit 1
      end

      puts "# Skill: #{name}"
      puts "# Source: #{Skills.path(name)}"
      puts ''
      puts Skills.body(name)
    end

    def cmd_run
      config = Config.new(profile: @profile)
      report_path = @report_path || config.report_file
      shard = Shard.parse(@shard_spec)
      orchestrator = Orchestrator.new(
        config, passthrough: @passthrough, quiet: @quiet, report_path: report_path, shard: shard
      )

      start_line = "binpacker starting (#{config.worker_count} workers, profile: #{config.profile}"
      start_line += ", shard: #{shard}" if shard
      puts "#{start_line})"
      result = orchestrator.run
      puts "Run report written to #{report_path}" if report_path
      unit = test_unit_label(config)
      # Named in the summary because a sharded run's totals are its slice's, not the suite's — a reader
      # comparing "10203 examples" with "3401 examples" needs to see which of the two this was.
      scope = shard ? " (shard #{shard})" : ''

      if result[:passed]
        puts "All #{result[:total]} #{pluralize(result[:total], unit)} passed across " \
             "#{config.worker_count} workers#{scope}."
        exit 0
      elsif result[:empty_filter]
        puts 'No tests matched the Minitest filter.'
        exit 1
      else
        failed = result[:total] - result[:passed_count]
        puts "#{failed}/#{result[:total]} #{pluralize(failed, unit)} failed."
        exit 1
      end
    end

    # Run after a sharded matrix, over every shard's `--report`. A shard cannot tell "not mine" from "does
    # not exist", so this is the only place a partition that dropped tests can be caught.
    def cmd_shards_check
      result = ShardCheck.call(@shard_reports)

      if result.ok?
        puts result.summary
        exit 0
      end

      warn result.summary
      result.problems.each { |problem| warn "  #{problem}" }
      exit 1
    end

    # Run after a sharded matrix, over the timing file each shard wrote back. Each shard measured only its
    # own slice, so keeping any one of their files throws the other slices' measurements away.
    def cmd_shards_merge
      problems = []
      problems << '--output PATH is required' unless @output_path
      problems << 'no shard timing files given' if @shard_reports.empty?
      missing = @shard_reports.reject { |path| File.exist?(path) }
      problems.concat(missing.map { |path| "shard timing file not found: #{path}" })
      if @base_path && !File.exist?(@base_path)
        problems << "base timing file not found: #{@base_path} (omit --base on a cold start)"
      end
      unless problems.empty?
        problems.each { |problem| warn problem }
        exit 1
      end

      result = ShardMerge.call(base: @base_path, shards: @shard_reports, output: @output_path)
      puts "Merged #{@shard_reports.size} shard timing #{pluralize(@shard_reports.size, 'file')} into " \
           "#{@output_path}: #{result.updated} of #{result.tests} #{pluralize(result.tests, 'test')} re-measured."
      return if result.conflicts.zero?

      warn "#{result.conflicts} #{pluralize(result.conflicts, 'test')} re-measured by more than one shard " \
           '(the later file won): an overlapping split, which `binpacker shards-check` reports, or a shared ' \
           'example group run by several shards.'
    end

    # `binpacker impact <subcommand>`; only `replay` exists. Positional arguments after the subcommand are the
    # BASE..HEAD ranges.
    def cmd_impact
      subcommand, *ranges = @shard_reports
      unless subcommand == 'replay'
        warn(subcommand ? "unknown impact subcommand: #{subcommand}" : 'impact needs a subcommand: replay')
        exit 1
      end

      cmd_impact_replay(ranges)
    rescue Error => e
      warn "binpacker impact replay: #{e.message}"
      exit 1
    end

    def cmd_impact_replay(ranges)
      ranges += ImpactReplay.read_ranges_file(@ranges_file) if @ranges_file
      raise ImpactError, 'no ranges given: pass BASE..HEAD arguments or --ranges-file PATH' if ranges.empty?

      ranges.each { |range| ImpactReplay.parse_range(range) }
      config = Config.new(profile: @profile)
      map_path = @map_path || config.impact['map_file']
      stored = ImpactMap.new(map_path).load_any_revision
      raise ImpactError, "no usable impact map at #{map_path} (record one with impact.record: true)" unless stored

      discovery_klass = config.test_runner == 'rspec' ? RSpecDiscovery : MinitestDiscovery
      tests = discovery_klass.new(config).enumerate
      weights = Timing.new(@timings_path || config.timing_file).load_with_fallback(tests)
      selection = ImpactSelection.new(
        map: stored.last, tests: tests, impact: config.impact,
        test_pattern: config.test_pattern, test_exclude: config.test_exclude
      )
      rows, summary = ImpactReplay.new(selection: selection, weights: weights).call(ranges)

      rows.each { |row| puts ImpactReplay.format_row(row) }
      puts ''
      ImpactReplay.format_summary(summary).each { |line| puts line }
      return unless @json_path

      data = ImpactReplay.to_h(rows, summary).merge('map_revision' => stored.first, 'tests' => tests.size)
      File.write(@json_path, JSON.pretty_generate(data))
      puts "Replay written to #{@json_path}"
    end

    def test_unit_label(config)
      config.test_runner == 'rspec' ? 'example' : 'test'
    end

    def pluralize(count, word)
      count == 1 ? word : "#{word}s"
    end

    def print_help
      puts <<~HELP
        binpacker #{Binpacker::VERSION}

        Commands:
          run          Execute tests across worker processes
          shards-check Verify a sharded matrix's run reports cover the whole suite
          shards-merge Fold the timing files a sharded matrix wrote into one
          impact       `impact replay RANGE...`: estimate what change-based selection would have saved
          calibrate    Run tests serially to generate timing data
          init         Create binpacker.yml with auto-detected settings
          describe     Report project state and recommend the next skill
          skill        List or print bundled agent skills

        Options:
          --profile NAME   Select profile from binpacker.yml
          --incremental    (calibrate) Measure only tests without timing data
          --report PATH    (run) Write a JSON run report to PATH
          --shard K/N      (run) Run only shard K of N (1-based; env: BINPACKER_SHARD)
          --base PATH      (shards-merge) The timing file every shard started from
          --output PATH    (shards-merge) Where to write the merged timing file
          --map PATH       (impact replay) The impact map (default: impact.map_file)
          --timings PATH   (impact replay) The timing file (default: timing_file)
          --json PATH      (impact replay) Write per-range results and the summary as JSON
          --ranges-file P  (impact replay) Read BASE..HEAD ranges from P, one per line
          --list           (skill) List bundled skills
          --path           (skill) Print the SKILL.md path for <name>
          --describe       (skill) Report project state and next skill
          --help           Show this message

        Examples:
          binpacker init
          binpacker run --profile ci
          binpacker run -- --tag ~slow
          binpacker run --shard 2/3 --report shard-2.json
          binpacker shards-check shard-*.json
          binpacker shards-merge --base base.timings --output merged.timings shard-*.timings
          binpacker impact replay --map tmp/binpacker.impact abc123..def456 --json replay.json
          binpacker calibrate --incremental
          binpacker describe
          binpacker skill binpacker-setup
      HELP
    end

    def detect_framework
      ProjectState.new.framework || 'rspec'
    end
  end
end
