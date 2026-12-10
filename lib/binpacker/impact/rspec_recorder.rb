# frozen_string_literal: true

require "json"
require_relative "coverage_delta"

# Required into the rspec child (--require) after coverage_start.rb has started Coverage. Attributes the method
# counters to the spec file of the top-level example group that was running, and writes a sidecar JSON file at
# exit: { "files" => { spec_file => reached }, "shared" => reached }.
#
# "shared" is everything that ran while no top-level group did (file loading, before(:suite), after(:suite)); the
# worker adds it to every Test of the batch, so attribution can over-select but never under-select.
module Binpacker
  module Impact
    class RSpecRecorder
      def initialize(sidecar_path, delta)
        @sidecar_path = sidecar_path
        @delta = delta
        @owner = :shared
        @files = Hash.new { |hash, key| hash[key] = [] }
        @shared = []
      end

      def example_group_started(notification)
        return unless top_level?(notification.group)

        flush
        @owner = spec_file(notification.group)
      end

      def example_group_finished(notification)
        return unless top_level?(notification.group)

        flush
        @owner = :shared
      end

      def write
        flush
        @owner = :shared
        files = @files.keys.sort.to_h { |file| [file, CoverageDelta.union(*@files[file])] }
        File.write(@sidecar_path, JSON.generate({ "files" => files, "shared" => CoverageDelta.union(*@shared) }))
      rescue StandardError => e
        warn "binpacker impact: could not write #{@sidecar_path}: #{e.class}: #{e.message}"
      end

      private

      def flush
        delta = @delta.take
        (@owner == :shared ? @shared : @files[@owner]) << delta unless delta.empty?
      end

      def top_level?(group)
        group.parent_groups.size == 1
      end

      def spec_file(group)
        group.metadata[:file_path].to_s.sub(%r{\A\./}, "")
      end
    end
  end
end

if defined?(Binpacker::Impact::SIDECAR_PATH) && defined?(RSpec) && Coverage.running?
  recorder = Binpacker::Impact::RSpecRecorder.new(
    Binpacker::Impact::SIDECAR_PATH,
    Binpacker::Impact::CoverageDelta.new(root: Binpacker::Impact::ROOT)
  )
  RSpec.configuration.reporter.register_listener(recorder, :example_group_started, :example_group_finished)
  at_exit { recorder.write }
end
