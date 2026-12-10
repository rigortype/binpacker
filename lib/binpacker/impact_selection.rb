# frozen_string_literal: true

require "open3"
require "set"

# Prism is a default gem from Ruby 3.3; Ruby 3.2 falls back to RubyVM::AbstractSyntaxTree.
begin
  require "prism"
rescue LoadError
  nil
end

module Binpacker
  # Which Tests a change between two revisions can affect, judged from an impact map.
  #
  # Fail safe: whenever the change cannot be shown to leave a Test unaffected, the Test is selected, and a
  # path nothing knows about makes the whole run full. `binpacker impact replay` drives this over past
  # ranges. Issue 04 (`run --since`) will call it at run time and add the map freshness checks (format,
  # `max_age`, ancestry of the map's revision) that replay deliberately leaves out, because the map is
  # usually newer than the ranges replayed.
  #
  # Methods are matched by NAME, not by line range: the map may have been recorded at another revision than
  # the one being replayed, so its recorded line numbers are not comparable with the diff's.
  class ImpactSelection
    Result = Struct.new(:full_run, :reasons, :selected, :skipped, :changed, :classification, :unmapped,
                        keyword_init: true)

    Hunk = Struct.new(:removed, :added, keyword_init: true)

    MAGIC_COMMENT = /\A#\s*(?:frozen_string_literal|encoding|coding|warn_indent|shareable_constant_value)\s*:/i
    HUNK_HEADER = /\A@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/
    GLOB_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB

    # Glob matching for the config keys. `File.fnmatch?` with FNM_PATHNAME already lets `**/` span
    # directories, but a trailing `/**` would only match one segment, so it is widened to everything below.
    module Glob
      module_function

      def match?(patterns, path)
        patterns.any? { |pattern| match_one?(pattern.to_s, path) }
      end

      def match_one?(pattern, path)
        return true if File.fnmatch?(pattern, path, GLOB_FLAGS)

        pattern.end_with?("/**") && File.fnmatch?("#{pattern}/*", path, GLOB_FLAGS)
      end
    end

    # Method definitions with their line ranges, from a parse of one file.
    module MethodRanges
      module_function

      # [[name, first_line, last_line], ...], or nil when the source does not parse.
      def parse(source, backend: nil)
        backend ||= defined?(::Prism) ? :prism : :ast
        backend == :prism ? prism_defs(source) : ast_defs(source)
      end

      def prism_defs(source)
        result = Prism.parse(source)
        return nil unless result.success?

        defs = []
        # Breadth-first: Array#each visits the children appended while it runs.
        nodes = [result.value]
        nodes.each do |node|
          defs << [node.name.to_s, node.location.start_line, node.location.end_line] if node.is_a?(Prism::DefNode)
          nodes.concat(node.compact_child_nodes)
        end
        defs
      end

      def ast_defs(source)
        defs = []
        stack = [RubyVM::AbstractSyntaxTree.parse(source)]
        until stack.empty?
          node = stack.pop
          next unless node.is_a?(RubyVM::AbstractSyntaxTree::Node)

          case node.type
          when :DEFN then defs << [node.children[0].to_s, node.first_lineno, node.last_lineno]
          when :DEFS then defs << [node.children[1].to_s, node.first_lineno, node.last_lineno]
          end
          node.children.each { |child| child.is_a?(Array) ? stack.concat(child) : stack << child }
        end
        defs
      rescue SyntaxError
        nil
      end
    end

    # +map+ is {[file, name] => {source_file => ["method@a-b"]}}; +tests+ the discovered Tests; +impact+ the
    # profile's `impact` hash. +test_pattern+ / +test_exclude+ let a changed spec file that is no longer
    # discovered (a replayed range may delete one) still count as a Test file rather than as unclassified.
    def initialize(map:, tests:, impact:, dir: Dir.pwd, test_pattern: nil, test_exclude: [])
      @map = map
      @tests = tests
      @dir = dir
      @test_pattern = test_pattern
      @test_exclude = test_exclude || []
      @full_run_on = Array(impact["full_run_on"])
      @always_run = Array(impact["always_run"])
      @ignore = Array(impact["ignore"])
      @source_roots = Array(impact.fetch("source_roots", %w[lib app])).map { |root| root.to_s.chomp("/") }
      build_indexes
    end

    def select(base:, head:)
      merge_base = git("merge-base", base, head).strip
      changes = changed_files(merge_base, head)
      state = { keys: Set.new, reasons: [], classification: {} }
      changes.each { |status, path| classify(status, path, merge_base, head, state) }
      finish(changes.map(&:last), state)
    end

    private

    def build_indexes
      discovered = @tests.to_h { |test| [test.key, true] }
      @test_keys_by_file = @tests.group_by(&:file).transform_values { |list| list.map(&:key) }
      @mapped_files = Set.new
      @reachers = Hash.new { |hash, file| hash[file] = Set.new }
      @by_method = Hash.new { |hash, file| hash[file] = Hash.new { |inner, name| inner[name] = Set.new } }
      @map.each do |key, reached|
        reached.each do |file, methods|
          @mapped_files << file
          next unless discovered.key?(key)

          @reachers[file] << key
          methods.each { |id| @by_method[file][method_name(id)] << key }
        end
      end
      @unmapped_tests = @tests.reject { |test| @map.key?(test.key) }.map(&:key)
    end

    def method_name(id)
      at = id.rindex("@")
      at ? id[0...at] : id
    end

    def classify(status, path, merge_base, head, state)
      if Glob.match?(@ignore, path)
        state[:classification][path] = "ignored"
      elsif Glob.match?(@full_run_on, path)
        state[:reasons] << "full_run_on: #{path}"
        state[:classification][path] = "full run (full_run_on)"
      elsif test_file?(path)
        keys = @test_keys_by_file.fetch(path, [])
        state[:keys].merge(keys)
        state[:classification][path] = "test file (#{keys.size} tests)"
      elsif source_file?(path)
        classify_source(status, path, merge_base, head, state)
      else
        state[:reasons] << "unclassified: #{path}"
        state[:classification][path] = "full run (unclassified)"
      end
    end

    def test_file?(path)
      return true if @test_keys_by_file.key?(path)
      return false unless @test_pattern

      File.fnmatch?(@test_pattern, path, GLOB_FLAGS) && @test_exclude.none? { |ex| File.fnmatch?(ex, path) }
    end

    def source_file?(path)
      path.end_with?(".rb") && @source_roots.any? { |root| path.start_with?("#{root}/") }
    end

    def classify_source(status, path, merge_base, head, state)
      unless @mapped_files.include?(path)
        state[:reasons] << "unmapped source: #{path}"
        state[:classification][path] = "full run (unmapped source)"
        return
      end

      if status == "D"
        state[:keys].merge(@reachers[path])
        state[:classification][path] = "deleted source (#{@reachers[path].size} reachers)"
        return
      end

      names, load_time = changed_methods(status, path, merge_base, head)
      if load_time
        state[:keys].merge(@reachers[path])
        state[:classification][path] = "load-time change (#{@reachers[path].size} reachers)"
      else
        keys = names.each_with_object(Set.new) { |name, set| set.merge(@by_method[path].fetch(name, [])) }
        state[:keys].merge(keys)
        state[:classification][path] = "methods #{names.to_a.sort.join(', ')} (#{keys.size} tests)"
      end
    end

    # [Set of changed method names, whether any code outside every method changed].
    def changed_methods(status, path, merge_base, head)
      hunks = parse_hunks(git("diff", "--unified=0", "--no-renames", merge_base, head, "--", path))
      old_defs = status == "A" ? [] : defs_at(merge_base, path)
      new_defs = defs_at(head, path)
      names = Set.new
      load_time = false
      hunks.each do |hunk|
        [[hunk.removed, old_defs], [hunk.added, new_defs]].each do |lines, defs|
          lines.each do |number, text|
            next if ignorable?(text)

            owner = innermost(defs, number)
            if owner
              names << owner
            else
              load_time = true
            end
          end
        end
      end
      [names, load_time]
    end

    # Blank and comment-only lines run no code, except magic comments, which change how the file loads.
    # Judged per line rather than per hunk, so a blank line beside a new method does not make the hunk
    # load-time.
    def ignorable?(text)
      stripped = text.strip
      return true if stripped.empty?
      return false if MAGIC_COMMENT.match?(stripped)

      stripped.start_with?("#")
    end

    def innermost(defs, number)
      found = defs.select { |_, first, last| number.between?(first, last) }.min_by { |_, first, last| last - first }
      found&.first
    end

    # Method definitions of +path+ at +rev+; [] when the file does not parse, which leaves every changed code
    # line outside a method and so selects all reachers of the file.
    def defs_at(rev, path)
      MethodRanges.parse(git("show", "#{rev}:#{path}")) || []
    end

    def parse_hunks(diff)
      hunks = []
      current = nil
      old_no = new_no = 0
      diff.each_line(chomp: true) do |line|
        if (match = HUNK_HEADER.match(line))
          current = Hunk.new(removed: [], added: [])
          hunks << current
          old_no = match[1].to_i
          new_no = match[2].to_i
        elsif current
          case line[0]
          when "-"
            current.removed << [old_no, line[1..]]
            old_no += 1
          when "+"
            current.added << [new_no, line[1..]]
            new_no += 1
          end
        end
      end
      hunks
    end

    def changed_files(merge_base, head)
      tokens = git("diff", "--raw", "-z", "--no-renames", merge_base, head).split("\0")
      changes = []
      until tokens.empty?
        meta = tokens.shift
        path = tokens.shift
        next unless meta&.start_with?(":") && path

        changes << [meta.split.last[0], path]
      end
      changes
    end

    def finish(paths, state)
      reasons = state[:reasons]
      full = !reasons.empty?
      all_keys = @tests.map(&:key)
      chosen = state[:keys]
      unless full
        chosen.merge(@unmapped_tests)
        @tests.each { |test| chosen << test.key if Glob.match?(@always_run, test.file) }
      end
      selected = full ? all_keys : all_keys.select { |key| chosen.include?(key) }
      Result.new(
        full_run: full, reasons: reasons.dup, selected: selected, skipped: all_keys - selected,
        changed: paths, classification: state[:classification], unmapped: @unmapped_tests
      )
    end

    def git(*args)
      out, err, status = Open3.capture3("git", "-c", "core.quotepath=false", *args, chdir: @dir)
      unless status.success?
        raise ImpactError, "git #{args.join(' ')} failed (exit #{status.exitstatus}): #{err.strip}"
      end

      out.force_encoding(Encoding::UTF_8).scrub
    rescue SystemCallError => e
      raise ImpactError, "git #{args.join(' ')} could not run: #{e.message}"
    end
  end
end
