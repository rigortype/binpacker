# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"

module Binpacker
  # The impact map: for each Test key, the source files it reached and the methods it called there.
  #
  #   {"format":1,"revision":"<sha or null>","tests":[{"file":..,"name":..,"reached":{"lib/a.rb":["m@3-5"]}}]}
  #
  # Entries are Hash{[file, name] => reached}.
  class ImpactMap
    FORMAT = 1

    def self.current_revision(dir = Dir.pwd)
      out, status = Open3.capture2("git", "rev-parse", "HEAD", chdir: dir, err: File::NULL)
      status.success? ? out.strip : nil
    rescue SystemCallError
      nil
    end

    def initialize(path)
      @path = path
    end

    # Entries of the stored map, or {} when the file is missing, corrupt, of another format, or recorded at a
    # different revision than +revision+.
    def load(revision:)
      return {} unless File.exist?(@path)

      data = JSON.parse(File.read(@path, encoding: "UTF-8"))
      raise JSON::ParserError, "not an object" unless data.is_a?(Hash) && data["tests"].is_a?(Array)
      return {} unless data["format"] == FORMAT && data["revision"] == revision

      data["tests"].to_h { |t| [[t.fetch("file"), t.fetch("name")], t.fetch("reached")] }
    rescue JSON::ParserError, KeyError, TypeError, SystemCallError => e
      warn "binpacker impact: ignoring unreadable #{@path} (#{e.class}: #{e.message})"
      {}
    end

    # The stored map's [revision, entries] whatever revision it was recorded at, or nil when the file is
    # missing, corrupt or of another format. For `impact replay`, which prices old ranges against a newer map.
    def load_any_revision
      return nil unless File.exist?(@path)

      data = JSON.parse(File.read(@path, encoding: "UTF-8"))
      raise JSON::ParserError, "not an object" unless data.is_a?(Hash) && data["tests"].is_a?(Array)
      return nil unless data["format"] == FORMAT

      [data["revision"], data["tests"].to_h { |t| [[t.fetch("file"), t.fetch("name")], t.fetch("reached")] }]
    rescue JSON::ParserError, KeyError, TypeError, SystemCallError => e
      warn "binpacker impact: ignoring unreadable #{@path} (#{e.class}: #{e.message})"
      nil
    end

    def save(entries, revision:)
      tests = entries.keys.sort.map { |file, name| { "file" => file, "name" => name, "reached" => entries[[file, name]] } }
      FileUtils.mkdir_p(File.dirname(@path))
      tmp = "#{@path}.#{Process.pid}.tmp"
      File.write(tmp, JSON.generate({ "format" => FORMAT, "revision" => revision, "tests" => tests }))
      File.rename(tmp, @path)
    ensure
      FileUtils.rm_f(tmp) if tmp
    end
  end
end
