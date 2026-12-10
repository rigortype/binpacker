# frozen_string_literal: true

require "coverage"
require "rbconfig"

module Binpacker
  module Impact
    # Turns Coverage's method counters into the "reached" shape the impact map stores:
    # { "lib/a.rb" => ["name@first-last", ...] }, only methods called at least once, only files of the
    # project (not vendor/, .bundle/, the gem path, the Ruby stdlib or binpacker's own recorders).
    #
    # Shared by the RSpec child recorder and the in-process Minitest recorder. Loaded into the test process,
    # so it requires nothing but Ruby's own libraries.
    class CoverageDelta
      PROJECT_EXCLUDED = %w[vendor/ .bundle/].freeze

      # Union of several reached hashes, with sorted paths and sorted unique method ids.
      def self.union(*reacheds)
        merged = Hash.new { |hash, key| hash[key] = {} }
        reacheds.each do |reached|
          next unless reached

          reached.each { |path, ids| ids.each { |id| merged[path][id] = true } }
        end
        merged.keys.sort.to_h { |path| [path, merged[path].keys.sort] }
      end

      def initialize(root: Dir.pwd)
        resolved = real(root)
        @roots = (resolved ? [root, resolved] : [root]).uniq.map { |dir| dir.end_with?("/") ? dir : "#{dir}/" }
        @excluded = excluded_dirs
        @relative = {}
      end

      # Counters accumulated since the previous call (or since Coverage started), then cleared.
      def take
        reached(Coverage.result(stop: false, clear: true))
      end

      def reached(raw)
        out = {}
        raw.each do |path, data|
          methods = data.is_a?(Hash) ? data[:methods] : nil
          next if methods.nil? || methods.empty?

          relative = relative_path(path)
          next unless relative

          ids = methods.filter_map do |(_klass, name, first, _fc, last, _lc), count|
            "#{name}@#{first}-#{last}" if count.positive?
          end
          out[relative] = ids.uniq.sort unless ids.empty?
        end
        out.keys.sort.to_h { |path| [path, out[path]] }
      end

      private

      def relative_path(path)
        return @relative[path] if @relative.key?(path)

        @relative[path] = compute_relative(path)
      end

      def compute_relative(path)
        return nil if @excluded.any? { |dir| path.start_with?(dir) }

        root = @roots.find { |dir| path.start_with?(dir) }
        return nil unless root

        relative = path.delete_prefix(root)
        return nil if PROJECT_EXCLUDED.any? { |prefix| relative.start_with?(prefix) }

        relative
      end

      def excluded_dirs
        dirs = Gem.path + [Gem.default_dir, Gem.dir, __dir__]
        %w[rubylibdir rubyarchdir sitelibdir sitearchdir vendorlibdir vendorarchdir].each do |key|
          dirs << RbConfig::CONFIG[key]
        end
        dirs.compact.flat_map { |dir| [dir, real(dir)] }.compact.uniq.map { |dir| dir.end_with?("/") ? dir : "#{dir}/" }
      end

      def real(path)
        File.realpath(path)
      rescue SystemCallError
        nil
      end
    end
  end
end
