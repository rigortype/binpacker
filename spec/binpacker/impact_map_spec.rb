# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Binpacker::ImpactMap do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  let(:path) { File.join(@dir, "nested", "deeper", "binpacker.impact") }
  let(:entries) do
    {
      ["spec/b_spec.rb", "spec/b_spec.rb"] => { "lib/b.rb" => ["b@1-3"] },
      ["spec/a_spec.rb", "spec/a_spec.rb"] => { "lib/a.rb" => ["a@2-4", "z@6-8"] }
    }
  end

  it "round-trips entries and saves into a missing directory" do
    described_class.new(path).save(entries, revision: "abc123")

    expect(described_class.new(path).load(revision: "abc123")).to eq(entries)
    expect(Dir.children(File.dirname(path))).to eq(["binpacker.impact"])
  end

  it "writes format, revision and tests sorted by file and name" do
    described_class.new(path).save(entries, revision: "abc123")

    data = JSON.parse(File.read(path))
    expect(data["format"]).to eq(1)
    expect(data["revision"]).to eq("abc123")
    expect(data["tests"].map { |t| t["file"] }).to eq(%w[spec/a_spec.rb spec/b_spec.rb])
  end

  it "loads as empty when the revision differs" do
    described_class.new(path).save(entries, revision: "abc123")

    expect(described_class.new(path).load(revision: "def456")).to eq({})
  end

  it "loads as empty when the format differs" do
    described_class.new(path).save(entries, revision: "abc123")
    data = JSON.parse(File.read(path)).merge("format" => 99)
    File.write(path, JSON.generate(data))

    expect(described_class.new(path).load(revision: "abc123")).to eq({})
  end

  it "loads as empty when the file is missing" do
    expect(described_class.new(path).load(revision: nil)).to eq({})
  end

  it "treats a corrupt file as empty and warns" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "{ not json")

    expect { @loaded = described_class.new(path).load(revision: "abc123") }
      .to output(/ignoring unreadable/).to_stderr
    expect(@loaded).to eq({})
  end

  it "treats a structurally wrong file as empty and warns" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate({ "format" => 1, "revision" => "abc123", "tests" => [{ "file" => "x" }] }))

    expect { @loaded = described_class.new(path).load(revision: "abc123") }
      .to output(/ignoring unreadable/).to_stderr
    expect(@loaded).to eq({})
  end
end
