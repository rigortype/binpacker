# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'timeout'
require 'tmpdir'

RSpec.describe Binpacker::Orchestrator do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      Dir.chdir(dir) { example.run }
    end
  end

  describe 'dynamic scheduling' do
    it 'persists timing records for batches completed through the active loop' do
      FileUtils.mkdir_p('spec')
      File.write('spec/a_spec.rb', <<~RUBY)
        RSpec.describe "a" do
          it "passes" do
            expect(1 + 1).to eq(2)
          end
        end
      RUBY

      result = described_class.new(config).run

      expect(result[:passed]).to be true
      expect(result[:timings]).not_to be_empty
      expect(result[:timings].map { |t| t[:file] }).to include(a_string_including('a_spec.rb'))

      expect(File.exist?('binpacker.timings')).to be true
      recorded = File.readlines('binpacker.timings').map { |line| JSON.parse(line) }
      expect(recorded.map { |r| r['file'] }).to include(a_string_including('a_spec.rb'))
    end
  end

  describe 'worker crashes' do
    it 'accepts a result when test code writes without a newline' do
      FileUtils.mkdir_p('spec')
      File.write('spec/a_spec.rb', "print 'loading'; RSpec.describe('filtered') { it('passes') {} }\n")
      cfg = config
      allow(cfg).to receive(:scheduler).and_return({ 'algorithm' => 'lpt', 'steal_enabled' => false })

      result = nil
      expect {
        result = described_class.new(cfg, quiet: true, passthrough: ['--tag', 'foo']).run
      }.not_to output(/loading/).to_stdout

      expect(result[:passed]).to be true
    end

    it 'reports selected tests when a worker fails to start' do
      FileUtils.mkdir_p('spec')
      File.write('spec/a_spec.rb', "RSpec.describe('pending') { it('passes') {} }\n")
      allow_any_instance_of(Binpacker::Worker).to receive(:start).and_raise(Binpacker::WorkerError, 'failed to start')

      result = nil
      expect { result = described_class.new(config, quiet: true).run }
        .to output(/worker 0 crashed.*a_spec\.rb/i).to_stderr
      expect(result[:passed]).to be false
    end

    [false, true].each do |steal_enabled|
      it "fails promptly and identifies unfinished files with stealing #{steal_enabled}" do
        FileUtils.mkdir_p('spec')
        File.write('spec/a_spec.rb', <<~RUBY)
          RSpec.describe 'crash' do
            it('kills its worker') do
              Process.kill(:KILL, Process.ppid)
              sleep 5
            end
          end
        RUBY
        File.write('spec/b_spec.rb', "RSpec.describe('pending') { it('passes') {} }\n")
        cfg = config
        allow(cfg).to receive(:scheduler).and_return({ 'algorithm' => 'lpt', 'steal_enabled' => steal_enabled })

        result = nil
        expect {
          result = Timeout.timeout(4) { described_class.new(cfg, quiet: true).run }
        }.to output(/worker 0 crashed.*a_spec\.rb.*b_spec\.rb/i).to_stderr
        expect(result[:passed]).to be false
      end

      it "reports a worker that dies before dispatch with stealing #{steal_enabled}" do
        FileUtils.mkdir_p('spec')
        File.write('spec/a_spec.rb', "RSpec.describe('pending') { it('passes') {} }\n")
        cfg = config
        allow(cfg).to receive(:scheduler).and_return({ 'algorithm' => 'lpt', 'steal_enabled' => steal_enabled })
        allow_any_instance_of(Binpacker::Worker).to receive(:start).and_wrap_original do |start, *args|
          start.call(*args).tap do |worker|
            Process.kill(:KILL, worker.instance_variable_get(:@pid))
            Process.wait(worker.instance_variable_get(:@pid))
          end
        end

        result = nil
        expect { result = described_class.new(cfg, quiet: true).run }
          .to output(/worker 0 crashed.*a_spec\.rb/i).to_stderr
        expect(result[:passed]).to be false
      end
    end
  end

  describe 'sharding' do
    # Four files of one example each. Sharding is a property of the run as a whole, so the assertion that
    # matters is over the SET of shards: each runs a strict subset, and together they run everything once.
    def write_suite
      FileUtils.mkdir_p('spec')
      %w[a b c d].each do |name|
        File.write("spec/#{name}_spec.rb", <<~RUBY)
          RSpec.describe "#{name}" do
            it "passes" do
              expect(1 + 1).to eq(2)
            end
          end
        RUBY
      end
    end

    # Shards agree on the partition only while they agree on the timing data. Running them in sequence in
    # one directory does not reproduce a CI matrix, where each job restores the same cached timing file and
    # writes back after its siblings have already partitioned: here the first shard's run appends its own
    # measurements, so the second would cut against timings the first never saw. Freezing the file for the
    # duration is what makes this an honest stand-in for the matrix — and the requirement it stands for is
    # exactly what `binpacker shards-check` exists to enforce.
    def files_run_by(shard)
      described_class.new(config, shard: shard).run[:timings].map { |t| File.basename(t[:file]) }.uniq
    end

    # Restores the frozen snapshot before running, so this shard partitions against exactly what its
    # siblings did rather than against their measurements.
    def shard_files(index, total, frozen_timings)
      FileUtils.cp(frozen_timings, 'binpacker.timings')
      files_run_by(Binpacker::Shard.new(index: index, total: total))
    end

    it 'runs each file in exactly one shard, and every file in some shard' do
      write_suite
      # Every shard partitions from this one snapshot, as a CI matrix does.
      File.write('frozen.timings', '')

      shards = (1..2).map { |i| shard_files(i, 2, 'frozen.timings') }

      expect(shards.flatten).to match_array(%w[a_spec.rb b_spec.rb c_spec.rb d_spec.rb])
      expect(shards[0] & shards[1]).to be_empty
    end

    it 'records the whole-suite and slice counts so a matrix can be audited afterwards' do
      write_suite

      described_class.new(
        config, shard: Binpacker::Shard.new(index: 1, total: 2), report_path: 'report.json'
      ).run

      shard = JSON.parse(File.read('report.json'))['shard']
      expect(shard).to include('index' => 1, 'total' => 2, 'discovered_tests' => 4)
      expect(shard['selected_tests']).to be_between(1, 3)
    end

    it 'writes no shard section for an unsharded run' do
      write_suite

      described_class.new(config, report_path: 'report.json').run

      expect(JSON.parse(File.read('report.json'))['shard']).to be_nil
    end

    it 'reports only its own slice as the run total' do
      write_suite

      result = described_class.new(config, shard: Binpacker::Shard.new(index: 1, total: 4)).run

      expect(result[:passed]).to be true
      expect(result[:total]).to eq(1)
    end

    it "lists drift only for its own slice's files" do
      write_suite

      result = described_class.new(
        config, shard: Binpacker::Shard.new(index: 1, total: 2), report_path: 'report.json'
      ).run

      ran = result[:timings].map { |t| t[:file].delete_prefix('./') }.uniq
      expect(JSON.parse(File.read('report.json'))['drift'].map { |d| d['file'] }).to match_array(ran)
    end

    it 'runs the whole suite when given no shard' do
      write_suite

      expect(files_run_by(nil).size).to eq(4)
    end
  end

  describe 'run report' do
    it 'writes a JSON report to report_path' do
      FileUtils.mkdir_p('spec')
      File.write('spec/a_spec.rb', <<~RUBY)
        RSpec.describe "a" do
          it "passes" do
            expect(1 + 1).to eq(2)
          end
        end
      RUBY

      described_class.new(config, report_path: 'report.json').run

      expect(File.exist?('report.json')).to be true
      report = JSON.parse(File.read('report.json'))
      expect(report['schema']).to eq(Binpacker::Report::SCHEMA)
      expect(report['algorithm']).to eq('lpt')
      expect(report['workers']).not_to be_empty
    end

    it 'writes no report when report_path is nil' do
      FileUtils.mkdir_p('spec')
      File.write('spec/a_spec.rb', <<~RUBY)
        RSpec.describe "a" do
          it "passes" do
            expect(1 + 1).to eq(2)
          end
        end
      RUBY

      described_class.new(config).run

      expect(Dir.glob('*.json')).to be_empty
    end
  end

  describe 'speed normalization' do
    # Five files whose history says 10s each, on a machine that runs them in milliseconds: the run's speed
    # factor is tiny, and a normalized run records its samples back on the history's 10s scale.
    def write_slow_history
      FileUtils.mkdir_p('spec')
      %w[a b c d e].each do |name|
        File.write("spec/#{name}_spec.rb", <<~RUBY)
          RSpec.describe "#{name}" do
            it "passes" do
              expect(1 + 1).to eq(2)
            end
          end
        RUBY
      end
      timing = Binpacker::Timing.new('binpacker.timings')
      %w[a b c d e].each do |name|
        timing.append(file: "spec/#{name}_spec.rb", name: "#{name} passes", time: 10.0)
      end
    end

    def latest_samples
      Binpacker::Timing.new('binpacker.timings').samples.transform_values(&:last)
    end

    def normalizing_config(enabled)
      config.tap { |c| allow(c).to receive(:normalize_speed).and_return(enabled) }
    end

    it "records samples divided by the run's speed factor when normalize_speed is set" do
      write_slow_history

      described_class.new(normalizing_config(true), report_path: 'report.json').run

      speed = JSON.parse(File.read('report.json'))['speed']
      expect(speed['factor']).to be < 0.1
      expect(speed['normalized']).to be true
      # The factor is the median file's ratio, so that file lands back on its 10s history exactly.
      expect(latest_samples.values.sort[2]).to be_within(0.001).of(10.0)
    end

    it 'records wall-clock samples and only reports the factor by default' do
      write_slow_history

      described_class.new(normalizing_config(false), report_path: 'report.json').run

      speed = JSON.parse(File.read('report.json'))['speed']
      expect(speed['factor']).to be < 0.1
      expect(speed['normalized']).to be false
      expect(latest_samples.values).to all(be < 1.0)
    end
  end

  describe 'control-pipe isolation' do
    it "does not hand the orchestrator's control pipe to test code that reads stdin" do
      FileUtils.mkdir_p('spec')
      # Under dynamic scheduling the orchestrator keeps the worker's
      # stdin pipe open between batches. A test reading $stdin used to
      # inherit that pipe and block forever; it must see EOF instead.
      File.write('spec/stdin_reader_spec.rb', <<~RUBY)
        RSpec.describe "stdin reader" do
          it "sees EOF immediately" do
            expect($stdin.read).to eq("")
          end
        end
      RUBY

      result = Timeout.timeout(60) { described_class.new(config).run }

      expect(result[:passed]).to be true
      expect(result[:total]).to eq(1)
    end
  end

  describe 'dynamic batch accounting' do
    it 'counts each example once across multiple batches' do
      FileUtils.mkdir_p('spec')
      %w[a b].each do |n|
        File.write("spec/#{n}_spec.rb", <<~RUBY)
          RSpec.describe "#{n}" do
            it "passes" do
              expect(1).to eq(1)
            end
          end
        RUBY
      end
      # Two heavy measured weights force two one-file batches: the
      # worker's cumulative example count must not be re-added per batch.
      timing = Binpacker::Timing.new('binpacker.timings')
      timing.append(file: 'spec/a_spec.rb', name: nil, time: 100.0)
      timing.append(file: 'spec/b_spec.rb', name: nil, time: 100.0)

      result = described_class.new(config).run

      expect(result[:total]).to eq(2)
      expect(result[:passed_count]).to eq(2)
    end
  end

  describe '#drain_batch' do
    let(:orchestrator) { described_class.new(config) }

    def queue_with(weights)
      queue = Binpacker::WorkerQueue.new(0)
      timings = {}
      weights.each_with_index do |w, i|
        test = Binpacker::Test.new(file: "spec/#{i}_spec.rb", name: nil)
        queue.push(test)
        timings[test.key] = w
      end
      orchestrator.instance_variable_set(:@timings, timings)
      queue
    end

    def drain(queue, floor = described_class::MIN_BATCH_WEIGHT)
      orchestrator.send(:drain_batch, queue, floor)
    end

    it 'halves the remaining predicted weight per batch' do
      queue = queue_with(Array.new(10, 20.0)) # 200s total

      batch = drain(queue)

      # target = 200/2 = 100s -> 5 files of 20s
      expect(batch.size).to eq(5)
    end

    it 'keeps draining small tails in MIN_BATCH_WEIGHT chunks' do
      queue = queue_with(Array.new(8, 5.0)) # 40s total

      batch = drain(queue)

      # target = max(40/2, 30) = 30s -> 6 files of 5s
      expect(batch.size).to eq(6)
    end

    it 'always drains at least one test regardless of weight' do
      queue = queue_with([500.0])

      expect(drain(queue).size).to eq(1)
    end

    it 'returns an empty batch for an empty queue' do
      queue = queue_with([])

      expect(drain(queue)).to be_empty
    end

    it 'honors a scale-free cold-start floor instead of MIN_BATCH_WEIGHT' do
      # cold-start floor of 10 (not 30): target = max(40/2, 10) = 20 -> 4 files
      queue = queue_with(Array.new(8, 5.0))

      expect(drain(queue, 10.0).size).to eq(4)
    end
  end

  describe '#min_batch_weight' do
    def orchestrator_with(worker_count)
      cfg = config
      allow(cfg).to receive(:worker_count).and_return(worker_count)
      described_class.new(cfg)
    end

    it 'uses the fixed MIN_BATCH_WEIGHT when the project is calibrated' do
      orchestrator = orchestrator_with(4)
      timing = instance_double(Binpacker::Timing, calibrated?: true)

      weight = orchestrator.send(:min_batch_weight, timing, { 'a' => 200.0 })
      expect(weight).to eq(described_class::MIN_BATCH_WEIGHT)
    end

    it 'targets COLD_START_BATCHES_PER_WORKER batches per worker on a cold start' do
      orchestrator = orchestrator_with(4)
      timing = instance_double(Binpacker::Timing, calibrated?: false)
      timings = { 'a' => 120.0, 'b' => 80.0 } # total 200

      # 200 / (4 workers * 5 batches) = 10.0
      weight = orchestrator.send(:min_batch_weight, timing, timings)
      expect(weight).to be_within(0.001).of(10.0)
    end

    it 'falls back to MIN_BATCH_WEIGHT when total predicted weight is zero' do
      orchestrator = orchestrator_with(4)
      timing = instance_double(Binpacker::Timing, calibrated?: false)

      weight = orchestrator.send(:min_batch_weight, timing, { 'a' => 0.0 })
      expect(weight).to eq(described_class::MIN_BATCH_WEIGHT)
    end

    it 'falls back to MIN_BATCH_WEIGHT when there are no workers' do
      orchestrator = orchestrator_with(0)
      timing = instance_double(Binpacker::Timing, calibrated?: false)

      weight = orchestrator.send(:min_batch_weight, timing, { 'a' => 200.0 })
      expect(weight).to eq(described_class::MIN_BATCH_WEIGHT)
    end
  end

  def config
    double('config').tap do |config|
      allow(config).to receive(:test_runner).and_return('rspec')
      allow(config).to receive(:test_pattern).and_return('spec/**/*_spec.rb')
      allow(config).to receive(:test_exclude).and_return([])
      allow(config).to receive(:timing_file).and_return('binpacker.timings')
      allow(config).to receive(:worker_count).and_return(1)
      allow(config).to receive(:profile).and_return('default')
      allow(config).to receive(:scheduler).and_return({ 'algorithm' => 'lpt', 'steal_enabled' => true })
      allow(config).to receive(:normalize_speed).and_return(false)
    end
  end
end
