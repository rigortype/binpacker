# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "support/git_repo"

RSpec.describe Binpacker::ImpactSelection do
  around do |example|
    Dir.mktmpdir do |dir|
      @repo = GitRepo.new(File.realpath(dir))
      example.run
    end
  end

  let(:repo) { @repo }
  let(:calc) do
    <<~RUBY
      # frozen_string_literal: true

      class Calc
        LIMIT = 10

        def add(a, b)
          a + b
        end

        def mul(a, b)
          a * b
        end
      end
    RUBY
  end
  let(:impact) { {} }
  let(:files) { %w[spec/add_spec.rb spec/mul_spec.rb spec/other_spec.rb] }
  let(:tests) { files.map { |file| Binpacker::Test.new(file: file, name: file) } }
  # The recorded line numbers are deliberately stale for some specs below: matching is by method name.
  let(:map) do
    {
      %w[spec/add_spec.rb spec/add_spec.rb] => { "lib/calc.rb" => ["add@6-8"] },
      %w[spec/mul_spec.rb spec/mul_spec.rb] => { "lib/calc.rb" => ["mul@10-12"] },
      %w[spec/other_spec.rb spec/other_spec.rb] => { "lib/other.rb" => ["run@1-3"] }
    }
  end

  def base_commit
    files.each { |file| repo.write(file, "# spec\n") }
    repo.write("lib/calc.rb", calc)
    repo.write("lib/other.rb", "def run\n  1\nend\n")
    repo.write("README.md", "docs\n")
    repo.commit("base")
  end

  def select_after(base: base_commit, test_pattern: nil, &change)
    change.call
    head = repo.commit("change")
    described_class.new(
      map: map, tests: tests, impact: impact, dir: repo.dir, test_pattern: test_pattern
    ).select(base: base, head: head)
  end

  def selected_files(result) = result.selected.map(&:first)

  it "selects exactly the Tests that call the changed method" do
    result = select_after { repo.write("lib/calc.rb", calc.sub("a + b", "a + b + 0")) }

    expect(result.full_run).to be(false)
    expect(selected_files(result)).to eq(["spec/add_spec.rb"])
    expect(result.skipped.map(&:first)).to eq(%w[spec/mul_spec.rb spec/other_spec.rb])
    expect(result.classification["lib/calc.rb"]).to include("methods add")
  end

  it "ignores comment-only and blank-line hunks" do
    result = select_after do
      repo.write("lib/calc.rb", calc.sub("    a * b\n", "    # why\n    a * b\n\n").sub("  def add", "  # adds\n  def add"))
    end

    expect(result.full_run).to be(false)
    expect(result.selected).to eq([])
  end

  it "treats a magic comment change as load-time code" do
    result = select_after { repo.write("lib/calc.rb", calc.sub("frozen_string_literal: true", "frozen_string_literal: false")) }

    expect(selected_files(result)).to eq(%w[spec/add_spec.rb spec/mul_spec.rb])
  end

  it "selects every reacher of the file for a constant or class-body change" do
    result = select_after { repo.write("lib/calc.rb", calc.sub("LIMIT = 10", "LIMIT = 11")) }

    expect(selected_files(result)).to eq(%w[spec/add_spec.rb spec/mul_spec.rb])
    expect(result.classification["lib/calc.rb"]).to include("load-time")
  end

  it "does not make a new method with a blank separator load-time" do
    result = select_after { repo.write("lib/calc.rb", calc.sub("  def mul", "  def sub(a, b)\n    a - b\n  end\n\n  def mul")) }

    expect(result.full_run).to be(false)
    expect(result.selected).to eq([])
  end

  it "selects the reachers of a deleted source file" do
    result = select_after { repo.remove("lib/calc.rb") }

    expect(selected_files(result)).to eq(%w[spec/add_spec.rb spec/mul_spec.rb])
    expect(result.classification["lib/calc.rb"]).to include("deleted")
  end

  it "runs everything for a new source file no Test has reached" do
    result = select_after { repo.write("lib/fresh.rb", "def fresh\nend\n") }

    expect(result.full_run).to be(true)
    expect(result.reasons).to eq(["unmapped source: lib/fresh.rb"])
    expect(result.selected).to eq(tests.map(&:key))
    expect(result.skipped).to eq([])
  end

  it "treats a rename as delete plus add" do
    result = select_after do
      repo.git("mv", "lib/calc.rb", "lib/calculator.rb")
    end

    expect(result.full_run).to be(true)
    expect(result.reasons).to eq(["unmapped source: lib/calculator.rb"])
    expect(result.classification["lib/calc.rb"]).to include("deleted")
  end

  it "selects the Tests of a changed Test file, which the map need not know" do
    result = select_after { repo.write("spec/other_spec.rb", "# spec\nputs 1\n") }

    expect(selected_files(result)).to eq(["spec/other_spec.rb"])
    expect(result.classification["spec/other_spec.rb"]).to include("test file")
  end

  it "counts a changed spec file that is no longer discovered as a Test file via test_pattern" do
    result = select_after(test_pattern: "spec/**/*_spec.rb") { repo.write("spec/gone_spec.rb", "x\n") }

    expect(result.full_run).to be(false)
    expect(result.selected).to eq([])
  end

  it "always selects always_run Tests" do
    impact["always_run"] = ["spec/other_*.rb"]
    result = select_after { repo.write("lib/calc.rb", calc.sub("a * b", "a * b * 1")) }

    expect(selected_files(result)).to eq(%w[spec/mul_spec.rb spec/other_spec.rb])
  end

  it "selects Tests the map has no entry for" do
    map.delete(%w[spec/other_spec.rb spec/other_spec.rb])
    result = select_after { repo.write("lib/calc.rb", calc.sub("a * b", "a * b * 1")) }

    expect(selected_files(result)).to eq(%w[spec/mul_spec.rb spec/other_spec.rb])
    expect(result.unmapped).to eq([%w[spec/other_spec.rb spec/other_spec.rb]])
  end

  it "runs everything when a changed path matches full_run_on" do
    impact["full_run_on"] = ["data/**"]
    result = select_after { repo.write("data/deep/table.yml", "a: 1\n") }

    expect(result.full_run).to be(true)
    expect(result.reasons).to eq(["full_run_on: data/deep/table.yml"])
  end

  it "skips paths matching ignore" do
    impact["ignore"] = ["docs/**", "*.md"]
    result = select_after do
      repo.write("README.md", "new\n")
      repo.write("docs/guide/a.txt", "x\n")
    end

    expect(result.full_run).to be(false)
    expect(result.selected).to eq([])
    expect(result.classification.values.uniq).to eq(["ignored"])
  end

  it "checks ignore before full_run_on" do
    impact["ignore"] = ["data/notes.md"]
    impact["full_run_on"] = ["data/**"]
    result = select_after { repo.write("data/notes.md", "x\n") }

    expect(result.full_run).to be(false)
  end

  it "runs everything for an unclassified path and reports every reason" do
    result = select_after do
      repo.write("README.md", "changed\n")
      repo.write("config/app.yml", "a: 1\n")
      repo.write("lib/fresh.rb", "def f\nend\n")
    end

    expect(result.full_run).to be(true)
    expect(result.reasons).to contain_exactly(
      "unclassified: README.md", "unclassified: config/app.yml", "unmapped source: lib/fresh.rb"
    )
  end

  it "honours source_roots" do
    impact["source_roots"] = ["src"]
    map[%w[spec/add_spec.rb spec/add_spec.rb]]["src/thing.rb"] = ["go@1-3"]
    base_commit
    repo.write("src/thing.rb", "def go\n  1\nend\n")
    base = repo.commit("add src")
    result = select_after(base: base) { repo.write("src/thing.rb", "def go\n  2\nend\n") }

    expect(selected_files(result)).to eq(["spec/add_spec.rb"])
    # lib is no longer a source root, so it is unclassified.
    other = select_after(base: result_head(repo)) { repo.write("lib/calc.rb", calc.sub("a * b", "a * b * 1")) }
    expect(other.reasons).to eq(["unclassified: lib/calc.rb"])
  end

  def result_head(repo) = repo.git("rev-parse", "HEAD").strip

  it "matches a moved method by name when lines shifted above it" do
    shifted = calc.sub("class Calc\n", "class Calc\n  # one\n  # two\n  # three\n  # four\n  # five\n")
                  .sub("a * b", "a * b * 1")
    result = select_after { repo.write("lib/calc.rb", shifted) }

    expect(selected_files(result)).to eq(["spec/mul_spec.rb"])
  end

  it "uses the merge base, not the tip of BASE" do
    base = base_commit
    repo.git("checkout", "-q", "-b", "feature")
    repo.write("lib/calc.rb", calc.sub("a + b", "a + b + 0"))
    head = repo.commit("feature")
    repo.git("checkout", "-q", "main")
    repo.write("lib/calc.rb", calc.sub("a * b", "a * b * 9"))
    main_tip = repo.commit("main moves on")

    result = described_class.new(map: map, tests: tests, impact: impact, dir: repo.dir)
                            .select(base: main_tip, head: head)

    expect(base).not_to eq(main_tip)
    expect(selected_files(result)).to eq(["spec/add_spec.rb"])
  end

  it "selects every reacher when a side does not parse" do
    result = select_after { repo.write("lib/calc.rb", "#{calc}\ndef broken(\n") }

    expect(selected_files(result)).to eq(%w[spec/add_spec.rb spec/mul_spec.rb])
  end

  it "raises a clear error when git fails" do
    base_commit
    selection = described_class.new(map: map, tests: tests, impact: impact, dir: repo.dir)

    expect { selection.select(base: "nope", head: "HEAD") }
      .to raise_error(Binpacker::ImpactError, /git merge-base nope HEAD failed/)
  end

  describe Binpacker::ImpactSelection::Glob do
    it "spans directories with ** and treats a trailing /** as everything below" do
      expect(described_class.match?(["data/**"], "data/a/b.yml")).to be(true)
      expect(described_class.match?(["**/*.yml"], "a/b/c.yml")).to be(true)
      expect(described_class.match?(["**/*.yml"], "c.yml")).to be(true)
      expect(described_class.match?(["*.gemspec"], "lib/x.gemspec")).to be(false)
      expect(described_class.match?(["spec/{a,b}_spec.rb"], "spec/b_spec.rb")).to be(true)
    end
  end

  describe Binpacker::ImpactSelection::MethodRanges do
    let(:source) { "class A\n  def x\n    1\n  end\n\n  def self.y\n    def z\n    end\n  end\nend\n" }
    let(:expected) { [["x", 2, 4], ["y", 6, 9], ["z", 7, 8]] }

    backends = [:ast]
    backends << :prism if defined?(::Prism)

    backends.each do |backend|
      it "finds method ranges with the #{backend} backend" do
        expect(described_class.parse(source, backend: backend).sort).to eq(expected)
      end

      it "returns nil for a syntax error with the #{backend} backend" do
        expect(described_class.parse("def broken(\n", backend: backend)).to be_nil
      end
    end
  end
end
