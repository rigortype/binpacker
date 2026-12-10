# frozen_string_literal: true

require "spec_helper"
require "json"
require "binpacker/cli"
require "tmpdir"
require "support/git_repo"

RSpec.describe "binpacker impact replay" do
  around do |example|
    Dir.mktmpdir do |dir|
      @repo = GitRepo.new(File.realpath(dir))
      Dir.chdir(@repo.dir) { example.run }
    end
  end

  let(:repo) { @repo }

  def run_cli(*args)
    stdout = StringIO.new
    original = $stdout
    $stdout = stdout
    begin
      # Name the profile: under CI=1 the default would be "ci", which this project does not define.
      Binpacker::CLI.new(args.first(2) + ["--profile", "default"] + args.drop(2)).run
    ensure
      $stdout = original
    end
    stdout.string
  end

  # Weights: a 6s, b 3s, c 1s (10s in all).
  def project
    repo.write("binpacker.yml", <<~YAML)
      profiles:
        default:
          test_runner: rspec
          timing_file: binpacker.timings
          test_pattern: "spec/**/*_spec.rb"
          impact:
            map_file: tmp/binpacker.impact
            ignore: ["docs/**"]
    YAML
    %w[a b c].each { |name| repo.write("spec/#{name}_spec.rb", "# spec\n") }
    repo.write("lib/a.rb", "class A\n  def one\n    1\n  end\n\n  def two\n    2\n  end\nend\n")
    repo.write("lib/b.rb", "class B\n  def go\n    1\n  end\nend\n")
    repo.write(".gitignore", "tmp/\nbinpacker.timings\n")
    timing = Binpacker::Timing.new("binpacker.timings")
    timing.append_all([{ file: "spec/a_spec.rb", name: "spec/a_spec.rb", time: 6.0 },
                       { file: "spec/b_spec.rb", name: "spec/b_spec.rb", time: 3.0 },
                       { file: "spec/c_spec.rb", name: "spec/c_spec.rb", time: 1.0 }])
    Binpacker::ImpactMap.new("tmp/binpacker.impact").save(
      {
        %w[spec/a_spec.rb spec/a_spec.rb] => { "lib/a.rb" => ["one@2-4"] },
        %w[spec/b_spec.rb spec/b_spec.rb] => { "lib/a.rb" => ["two@6-8"], "lib/b.rb" => ["go@2-4"] },
        %w[spec/c_spec.rb spec/c_spec.rb] => { "lib/b.rb" => ["go@2-4"] }
      },
      revision: "recorded-elsewhere"
    )
  end

  it "prints a line per range, a summary and JSON" do
    project
    base = repo.commit("base")
    repo.write("lib/a.rb", File.read("lib/a.rb").sub("    1\n", "    11\n"))
    second = repo.commit("change one")
    repo.write("docs/x.md", "docs\n")
    repo.write("lib/b.rb", File.read("lib/b.rb").sub("    1\n", "    12\n"))
    third = repo.commit("change go and docs")
    repo.write("lib/new.rb", "def n\nend\n")
    fourth = repo.commit("new file")
    ranges_file = File.join(repo.dir, "ranges.txt")
    File.write(ranges_file, "# a comment\n#{second}..#{third}  # trailing\n\n")

    out = run_cli("impact", "replay", "--json", "replay.json", "#{base}..#{second}", "#{third}..#{fourth}",
                  "--ranges-file", ranges_file)

    lines = out.lines.map(&:chomp)
    expect(lines[0]).to eq("#{base}..#{second}  changed=1  selected=1/3  skipped_weight=4.0s/10.0s (40.0%)")
    expect(lines[1]).to eq(
      "#{third}..#{fourth}  changed=1  selected=3/3  skipped_weight=0.0s/10.0s (0.0%)  " \
      "[FULL: unmapped source: lib/new.rb]"
    )
    # `go` is reached by b and c; docs/x.md matches the profile's ignore.
    expect(lines[2]).to eq("#{second}..#{third}  changed=2  selected=2/3  skipped_weight=6.0s/10.0s (60.0%)")
    expect(lines).to include("ranges=3  full_runs=1 (33.3%)")
    expect(lines).to include("  unmapped source: 1")
    expect(lines).to include(
      "saving over all ranges (%): min=0.0 p25=20.0 median=40.0 p75=50.0 max=60.0 mean=33.3"
    )

    json = JSON.parse(File.read("replay.json"))
    expect(json["ranges"].map { |r| r["range"] }).to eq(["#{base}..#{second}", "#{third}..#{fourth}", "#{second}..#{third}"])
    first = json["ranges"].first
    expect(first["selected"]).to eq([%w[spec/a_spec.rb spec/a_spec.rb]])
    expect(first["skipped"].size).to eq(2)
    expect(json["ranges"][1]["reasons"]).to eq(["unmapped source: lib/new.rb"])
    expect(json["summary"]["full_runs"]).to eq(1)
    expect(json["summary"]["saving_percent"]["median"]).to eq(40.0)
    expect(json["map_revision"]).to eq("recorded-elsewhere")
  end

  it "takes the map and timings from options" do
    project
    base = repo.commit("base")
    FileUtils.mv("tmp/binpacker.impact", "tmp/other.impact")
    FileUtils.mv("binpacker.timings", "tmp/other.timings")
    repo.write("lib/a.rb", File.read("lib/a.rb").sub("    2\n", "    22\n"))
    head = repo.commit("change two")

    out = run_cli("impact", "replay", "--map", "tmp/other.impact", "--timings", "tmp/other.timings", "#{base}..#{head}")

    expect(out.lines.first).to include("selected=1/3").and include("skipped_weight=7.0s/10.0s (70.0%)")
  end

  it "exits 1 on an invalid range, a missing map, or a git failure" do
    project
    base = repo.commit("base")

    expect { run_cli("impact", "replay", "not-a-range") }.to raise_error(SystemExit).and output(/invalid range/).to_stderr
    expect { run_cli("impact", "replay") }.to raise_error(SystemExit).and output(/no ranges given/).to_stderr
    expect { run_cli("impact", "replay", "--map", "missing.impact", "#{base}..#{base}") }
      .to raise_error(SystemExit).and output(/no usable impact map/).to_stderr
    expect { run_cli("impact", "replay", "nope..#{base}") }
      .to raise_error(SystemExit).and output(/git merge-base nope/).to_stderr
    expect { run_cli("impact", "bogus") }.to raise_error(SystemExit).and output(/unknown impact subcommand/).to_stderr
  end
end
