# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"

RSpec.describe "Impact recording" do
  around do |example|
    original_load_path = $LOAD_PATH.dup
    Dir.mktmpdir do |dir|
      @dir = File.realpath(dir)
      Dir.chdir(@dir) { example.run }
    ensure
      $LOAD_PATH.replace(original_load_path)
      %i[CalcMt ImpactMtAddTest ImpactMtMulTest].each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
      Minitest::Runnable.runnables.delete_if { |klass| klass.name.to_s.start_with?("ImpactMt") } if defined?(Minitest::Runnable)
    end
  end

  let(:map_path) { File.join(@dir, "binpacker.impact") }
  let(:dynamic) { { "algorithm" => "lpt", "steal_enabled" => true } }
  let(:static) { { "algorithm" => "lpt", "steal_enabled" => false } }

  def config(runner:, workers: 1, scheduler: static, record: true, with_impact: true)
    double("config").tap do |config|
      allow(config).to receive(:test_runner).and_return(runner)
      allow(config).to receive(:test_pattern).and_return(runner == "rspec" ? "spec/**/*_spec.rb" : "test/**/*_test.rb")
      allow(config).to receive(:test_exclude).and_return([])
      allow(config).to receive(:timing_file).and_return("binpacker.timings")
      allow(config).to receive(:worker_count).and_return(workers)
      allow(config).to receive(:scheduler).and_return(scheduler)
      allow(config).to receive(:normalize_speed).and_return(false)
      next unless with_impact

      allow(config).to receive(:impact).and_return({ "record" => record, "map_file" => "binpacker.impact" })
    end
  end

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def read_map
    JSON.parse(File.read(map_path))["tests"].to_h { |t| [[t["file"], t["name"]], t["reached"]] }
  end

  def write_calc(const)
    write("lib/calc.rb", <<~RUBY)
      module #{const}
        def self.add(a, b)
          a + b
        end

        def self.mul(a, b)
          a * b
        end

        def self.boot
          :booted
        end

        def self.never
          :never
        end
      end
    RUBY
  end

  def write_rspec_project
    write_calc("Calc")
    write("lib/other.rb", <<~RUBY)
      module Other
        def self.unused
          1
        end
      end
    RUBY
    write(".rspec", "--require spec_helper\n")
    write("spec/spec_helper.rb", <<~RUBY)
      require_relative "../lib/calc"
      require_relative "../lib/other"
      Calc.boot
    RUBY
    write("spec/add_spec.rb", <<~RUBY)
      RSpec.describe "add" do
        it("adds") { expect(Calc.add(1, 2)).to eq(3) }
      end
    RUBY
    write("spec/mul_spec.rb", <<~RUBY)
      RSpec.describe "mul" do
        it("muls") { expect(Calc.mul(2, 3)).to eq(6) }
      end
    RUBY
  end

  def ids(reached, file)
    (reached[file] || []).map { |id| id.split("@").first }
  end

  shared_examples "an RSpec impact map" do
    it "attributes methods to the spec file that called them" do
      write_rspec_project

      result = Binpacker::Orchestrator.new(config(runner: "rspec", workers: workers, scheduler: scheduler)).run

      expect(result[:passed]).to be true
      map = read_map
      expect(map.keys).to contain_exactly(%w[spec/add_spec.rb spec/add_spec.rb], %w[spec/mul_spec.rb spec/mul_spec.rb])

      add = map.fetch(%w[spec/add_spec.rb spec/add_spec.rb])
      mul = map.fetch(%w[spec/mul_spec.rb spec/mul_spec.rb])
      expect(ids(add, "lib/calc.rb")).to include("add", "boot")
      expect(ids(add, "lib/calc.rb")).not_to include("mul", "never")
      expect(ids(mul, "lib/calc.rb")).to include("mul", "boot")
      expect(ids(mul, "lib/calc.rb")).not_to include("add", "never")
      expect(add).not_to have_key("lib/other.rb")
    end

    it "keeps only project-relative paths outside vendor and gem directories" do
      write_rspec_project

      Binpacker::Orchestrator.new(config(runner: "rspec", workers: workers, scheduler: scheduler)).run

      paths = read_map.values.flat_map(&:keys).uniq
      expect(paths).to include("lib/calc.rb")
      expect(paths).to all(satisfy { |path| !path.start_with?("/", "vendor/", ".bundle/") && !path.include?("binpacker/impact") })
      expect(paths).to all(satisfy { |path| File.exist?(File.join(@dir, path)) })
    end
  end

  describe "RSpec, one worker, static" do
    let(:workers) { 1 }
    let(:scheduler) { static }

    it_behaves_like "an RSpec impact map"
  end

  describe "RSpec, two workers, static" do
    let(:workers) { 2 }
    let(:scheduler) { static }

    it_behaves_like "an RSpec impact map"
  end

  describe "RSpec, two workers, dynamic" do
    let(:workers) { 2 }
    let(:scheduler) { dynamic }

    it_behaves_like "an RSpec impact map"
  end

  it "stamps the map with a format and a null revision outside a git repository" do
    write_rspec_project

    Binpacker::Orchestrator.new(config(runner: "rspec")).run

    data = JSON.parse(File.read(map_path))
    expect(data["format"]).to eq(1)
    expect(data).to have_key("revision")
  end

  it "does not record in subprocesses a test spawns, and still records the test" do
    write_rspec_project
    write("spec/proc_spec.rb", <<~RUBY)
      RSpec.describe "subprocess" do
        it "does not leak recording variables" do
          out = IO.popen(["ruby", "-e", 'print ENV.key?("BINPACKER_IMPACT_OUT"), ENV["RUBYOPT"].to_s.include?("coverage_start")'], &:read)
          expect(out).to eq("falsefalse")
          expect(ENV.key?("BINPACKER_IMPACT_OUT")).to be false
          expect(ENV["RUBYOPT"].to_s).not_to include("coverage_start")
          Calc.add(1, 1)
        end
      end
    RUBY

    result = Binpacker::Orchestrator.new(config(runner: "rspec")).run

    expect(result[:passed]).to be true
    expect(ids(read_map.fetch(%w[spec/proc_spec.rb spec/proc_spec.rb]), "lib/calc.rb")).to include("add")
  end

  it "records a failing test" do
    write_rspec_project
    write("spec/fail_spec.rb", <<~RUBY)
      RSpec.describe "fail" do
        it("fails") { expect(Calc.mul(1, 1)).to eq(2) }
      end
    RUBY

    result = Binpacker::Orchestrator.new(config(runner: "rspec")).run

    expect(result[:passed]).to be false
    expect(ids(read_map.fetch(%w[spec/fail_spec.rb spec/fail_spec.rb]), "lib/calc.rb")).to include("mul")
  end

  it "writes nothing impact-related when record is off" do
    write_rspec_project
    messages = []
    allow_any_instance_of(Binpacker::Worker).to receive(:impacts).and_wrap_original do |m|
      messages.concat(m.call)
      m.call
    end

    result = Binpacker::Orchestrator.new(config(runner: "rspec", record: false)).run

    expect(result[:passed]).to be true
    expect(File).not_to exist(map_path)
    expect(messages).to be_empty
    expect(Dir.children(@dir).grep(/impact/)).to be_empty
  end

  it "does not pass --impact to the worker when record is off" do
    write_rspec_project
    spawned = []
    allow(Process).to receive(:spawn).and_wrap_original do |m, *args, **kw|
      spawned << args
      m.call(*args, **kw)
    end

    Binpacker::Orchestrator.new(config(runner: "rspec", record: false)).run
    expect(spawned.flatten).not_to include("--impact")

    spawned.clear
    Binpacker::Orchestrator.new(config(runner: "rspec", record: true)).run
    expect(spawned.flatten).to include("--impact")
  end

  it "runs with a config that does not know about impact" do
    write_rspec_project
    plain = config(runner: "rspec", with_impact: false)

    result = Binpacker::Orchestrator.new(plain).run

    expect(result[:passed]).to be true
    expect(File).not_to exist(map_path)
  end

  describe "map maintenance" do
    let(:old_entries) do
      {
        %w[spec/add_spec.rb spec/add_spec.rb] => { "lib/old.rb" => ["old@1-2"] },
        %w[spec/gone_spec.rb spec/gone_spec.rb] => { "lib/gone.rb" => ["gone@1-2"] },
        %w[spec/skipped_spec.rb spec/skipped_spec.rb] => { "lib/kept.rb" => ["kept@1-2"] }
      }
    end

    def init_git
      system("git", "init", "-q", out: File::NULL, err: File::NULL) || skip("git unavailable")
      system("git", "-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x",
             out: File::NULL, err: File::NULL)
    end

    it "replaces a map recorded at another revision" do
      write_rspec_project
      init_git
      Binpacker::ImpactMap.new(map_path).save(old_entries, revision: "0" * 40)

      Binpacker::Orchestrator.new(config(runner: "rspec")).run

      expect(read_map.keys).to contain_exactly(%w[spec/add_spec.rb spec/add_spec.rb], %w[spec/mul_spec.rb spec/mul_spec.rb])
      expect(ids(read_map.fetch(%w[spec/add_spec.rb spec/add_spec.rb]), "lib/old.rb")).to be_empty
      expect(JSON.parse(File.read(map_path))["revision"]).to eq(Binpacker::ImpactMap.current_revision)
    end

    it "keeps same-revision entries for discovered Tests that did not run, overwrites fresh ones, drops undiscovered ones" do
      write_rspec_project
      write("spec/skipped_spec.rb", "RSpec.describe('skipped') { it('x') { } }\n")
      init_git
      revision = Binpacker::ImpactMap.current_revision
      Binpacker::ImpactMap.new(map_path).save(old_entries, revision: revision)

      # Narrow this run to one Test: the others stay discovered but are not executed.
      shard = double("shard")
      allow(shard).to receive(:select) { |tests:, **| tests.select { |t| t.file == "spec/add_spec.rb" } }
      Binpacker::Orchestrator.new(config(runner: "rspec"), shard: shard).run

      map = read_map
      expect(map.keys).to contain_exactly(%w[spec/add_spec.rb spec/add_spec.rb], %w[spec/skipped_spec.rb spec/skipped_spec.rb])
      expect(map.fetch(%w[spec/skipped_spec.rb spec/skipped_spec.rb])).to eq({ "lib/kept.rb" => ["kept@1-2"] })
      expect(ids(map.fetch(%w[spec/add_spec.rb spec/add_spec.rb]), "lib/calc.rb")).to include("add")
      expect(map.fetch(%w[spec/add_spec.rb spec/add_spec.rb])).not_to have_key("lib/old.rb")
    end

    it "treats a corrupt existing map as empty" do
      write_rspec_project
      write(map_path, "garbage")

      result = nil
      expect { result = Binpacker::Orchestrator.new(config(runner: "rspec")).run }.to output(/ignoring unreadable/).to_stderr_from_any_process
      expect(result[:passed]).to be true
      expect(read_map.size).to eq(2)
    end
  end

  describe "Minitest" do
    def write_minitest_project
      write_calc("CalcMt")
      write("test/test_helper.rb", "require \"minitest/autorun\"\nrequire \"calc\"\nCalcMt.boot\n")
      write("test/add_test.rb", <<~RUBY)
        require "test_helper"

        class ImpactMtAddTest < Minitest::Test
          def test_add
            assert_equal 3, CalcMt.add(1, 2)
          end
        end
      RUBY
      write("test/mul_test.rb", <<~RUBY)
        require "test_helper"

        class ImpactMtMulTest < Minitest::Test
          def test_mul
            assert_equal 6, CalcMt.mul(2, 3)
          end

          def test_mul_again
            assert_equal 4, CalcMt.mul(2, 2)
          end
        end
      RUBY
    end

    [[1, :static], [2, :static], [2, :dynamic]].each do |workers, strategy|
      it "attributes methods per Test with #{workers} worker(s), #{strategy}" do
        write_minitest_project

        result = Binpacker::Orchestrator.new(
          config(runner: "minitest", workers: workers, scheduler: strategy == :dynamic ? dynamic : static)
        ).run

        expect(result[:passed]).to be true
        map = read_map
        expect(map.keys).to contain_exactly(
          ["test/add_test.rb", "ImpactMtAddTest#test_add"],
          ["test/mul_test.rb", "ImpactMtMulTest#test_mul"],
          ["test/mul_test.rb", "ImpactMtMulTest#test_mul_again"]
        )
        add = ids(map.fetch(["test/add_test.rb", "ImpactMtAddTest#test_add"]), "lib/calc.rb")
        mul = ids(map.fetch(["test/mul_test.rb", "ImpactMtMulTest#test_mul"]), "lib/calc.rb")
        expect(add).to include("add", "boot")
        expect(add).not_to include("mul")
        expect(mul).to include("mul", "boot")
        expect(mul).not_to include("add")
        paths = map.values.flat_map(&:keys).uniq
        expect(paths).to all(satisfy { |path| !path.start_with?("/", "vendor/", ".bundle/") })
      end
    end

    it "writes no map when record is off" do
      write_minitest_project

      Binpacker::Orchestrator.new(config(runner: "minitest", record: false)).run

      expect(File).not_to exist(map_path)
    end
  end
end
